(* Durable transaction lifecycle. Intent rows and the preflight count are one
   SQLite batch. Commit receipts and their terminal event are another. Only the
   interval between those batches can contain unreceipted file installations. *)
open Laccolith_core.Types
open Mutation_support

type boundary = Before_write of int | After_write of int
              | Before_rollback of int | After_rollback of int

type intent = {
  index : int;
  path : Rel_path.t;
  pre : Content_digest.t;
  post : Content_digest.t;
  mode : int;
}

let intent index path mode (resolved : Laccolith_core.Edit_patch.resolved_edit) =
  {index; path; mode; pre=resolved.preimage_digest; post=resolved.postimage_digest}

(* The two roots are reproducible from the ordered tx_intent.v1 records.
   JSON arrays frame paths without reserving a delimiter in user input. *)
type manifest = { basis : Content_digest.t; result : Content_digest.t }

let manifest items =
  let root side digest =
    let row i = `List [`Int i.index; `String (Rel_path.to_string i.path);
                       `Int i.mode; digest_json (digest i)] in
    `List [`String "transaction-images-v1"; `String side; `List (List.map row items)]
    |> Yojson.Basic.to_string |> Content_digest.of_string in
  {basis=root "preimage" (fun i -> i.pre); result=root "postimage" (fun i -> i.post)}

type event =
  | Intent of intent
  | Prepared of int * (string * manifest) option
  | Rolling_back of int
  | Committed of int
  | Not_applied
  | Rolled_back of int
  | Recovered_rollback of int
  | Conflict of string list

let encode ?operation_id ctx id event =
  let count n = ["file_count", `Int n] in
  let kind, fields = match event with
    | Intent i -> "tx_intent.v1", ["index", `Int i.index; "path", `String (Rel_path.to_string i.path);
        "preimage", digest_json i.pre; "postimage", digest_json i.post; "mode", `Int i.mode]
    | Prepared (n, approval) ->
        let fields = match approval with
          | None -> []
          | Some (digest, images) ->
              ["approval_digest", `String digest; "basis_manifest", digest_json images.basis;
               "result_manifest", digest_json images.result] in
        "tx_preflight_ok.v1", count n @ fields
    | Rolling_back n -> "tx_rollback_started.v1", ["applied", `Int n]
    | Committed n -> "tx_committed.v1", count n
    | Not_applied -> "tx_not_applied.v1", []
    | Rolled_back n -> "tx_rolled_back.v1", count n
    | Recovered_rollback n -> "tx_recovered_rollback.v1", count n
    | Conflict paths -> "tx_recovery_conflict.v1",
        ["paths", `List (List.map (fun p -> `String p) paths)] in
  kind, Json.encode ([("transaction_id", `String id)] @
    Option.fold ~none:[] ~some:(fun operation_id -> ["operation_id", `String operation_id]) operation_id
    @ scope ctx @ fields)

let record ctx id event =
  let kind, payload = encode ctx id event in
  append ctx kind payload

let decode_intent fields =
  let ( let* ) = Option.bind in
  let* index = Json.int fields "index" in
  let* path = Json.path fields "path" in
  let* pre = Json.digest fields "preimage" in
  let* post = Json.digest fields "postimage" in
  let* mode = Json.int fields "mode" in
  if mode < 0 || mode > 0o777 then None else Some { index; path; pre; post; mode }

(* Unknown transaction records stay pending. No free-text record can
   settle a transaction or grant file authority. *)
module Transactions = Map.Make(String)

let outstanding entries =
  List.fold_left (fun acc (e : Store.journal_entry) ->
    if not (String.starts_with ~prefix:"tx_" e.kind) then acc
    else
      let id = match e.kind with
        | "tx_intent.v1" | "tx_preflight_ok.v1" | "tx_rollback_started.v1"
        | "tx_recovery_conflict.v1" | "tx_committed.v1" | "tx_not_applied.v1"
        | "tx_recovered_rollback.v1" | "tx_rolled_back.v1" ->
            Json.string (Json.parse e.payload) "transaction_id"
        | _ -> None in
      match id with
      | None | Some "" -> Transactions.add (Printf.sprintf "unknown-tx-%d" e.seq) [e] acc
      | Some id ->
          match e.kind with
          | "tx_committed.v1" | "tx_not_applied.v1" | "tx_recovered_rollback.v1"
          | "tx_rolled_back.v1" -> Transactions.remove id acc
          | _ -> Transactions.update id (fun prior -> Some (e :: Option.value ~default:[] prior)) acc)
    Transactions.empty entries

let transaction_effect_outcome entries operation_id =
  let ids = List.filter_map (fun (e : Store.journal_entry) ->
    if e.kind <> "tx_intent.v1" then None else
    let fields = Json.parse e.payload in
    if Json.string fields "operation_id" = Some operation_id then Json.string fields "transaction_id"
    else None) entries |> List.sort_uniq String.compare in
  let unscoped_intent = List.exists (fun (e : Store.journal_entry) ->
    e.kind="tx_intent.v1" && Json.string (Json.parse e.payload) "operation_id" = None) entries in
  match ids with
  | [] when not unscoped_intent -> Some false
  | [txid] ->
      let terminal = List.filter_map (fun (e : Store.journal_entry) ->
        let fields = Json.parse e.payload in
        if Json.string fields "transaction_id" <> Some txid then None else
        match e.kind with
        | "tx_committed.v1" -> Some `Committed
        | "tx_not_applied.v1" | "tx_rolled_back.v1" | "tx_recovered_rollback.v1" -> Some `Not_applied
        | "tx_recovery_conflict.v1" -> Some `Conflict
        | _ -> None) entries in
      (match terminal with
       | [`Committed] -> Some true
       | [`Not_applied] -> Some false
       | _ -> None)
  | _ -> None

let pending entries = Transactions.bindings (outstanding entries) |> List.map fst

(* Accept exactly the order, contiguous indexes, unique targets, scope and
   non-empty count written by run. Never infer missing intents or replay a
   fork's inherited admissions. A recorded conflict requires inspection. *)
let decode_pending ctx entries =
  let ( let* ) = Option.bind in
  let seen = Hashtbl.create 8 in
  let rec loop acc n = function
    | [] -> None
    | (e : Store.journal_entry) :: rest ->
        let fields = Json.parse e.payload in
        if not (Json.scoped ctx fields) then None
        else match e.kind with
        | "tx_intent.v1" ->
            let* item = decode_intent fields in
            if item.index <> n || Hashtbl.mem seen item.path then None
            else (Hashtbl.add seen item.path (); loop (item :: acc) (n + 1) rest)
        | "tx_preflight_ok.v1" when n > 0 && Json.int fields "file_count" = Some n ->
            (match rest with
             | [] -> Some (List.rev acc, None)
             | [r] when r.kind = "tx_rollback_started.v1" ->
                 let fields = Json.parse r.payload in
                 let* applied = Json.int fields "applied" in
                 if applied < 0 || applied > n || not (Json.scoped ctx fields) then None
                 else Some (List.rev acc, Some applied)
             | _ -> None)
        | _ -> None in
  loop [] 0 (List.rev entries)

let receipt_id id i = Printf.sprintf "%s-edit-%d" id i.index

(* Transactions have no direct edit_settled event. Bind undo to the exact
   typed intent instead of treating a receipt ID prefix as authorization. *)
let undo_mode ctx entries (r : Store.edit_receipt) =
  let ( let* ) = Option.bind in
  List.find_map (fun (entry : Store.journal_entry) ->
    match entry.kind with
    | "tx_intent.v1" ->
        let fields = Json.parse entry.payload in
        let* id = Json.string fields "transaction_id" in
        let* i = decode_intent fields in
        if Json.scoped ctx fields && r.id = receipt_id id i && r.rel_path = Rel_path.to_string i.path
           && Content_digest.equal i.pre r.preimage_digest && Content_digest.equal i.post r.postimage_digest
        then Some i.mode else None
    | _ -> None) entries

let settle ctx id items =
  let edits = List.map (fun i -> receipt_id id i, i.path, i.pre, i.post) items in
  changed ctx;
  Store.settle_edits ctx.store ~session_id:ctx.session_id
    ~event:(encode ctx id (Committed (List.length edits))) edits

let finish_rollback ctx id items event =
  Store.settle_unapplied ctx.store ~session_id:ctx.session_id ~event:(encode ctx id event)
    (List.map (receipt_id id) items)

let prepare_all ctx edits =
  let seen = Hashtbl.create 8 in
  let rec loop index acc = function
    | [] -> Ok (List.rev acc)
    | edit :: rest ->
        let rel_path = Rel_path.to_string (Capability.lease_path edit.lease) in
        if Hashtbl.mem seen rel_path then Error (Duplicate_target_path rel_path)
        else (
          Hashtbl.add seen rel_path ();
          match prepare ctx edit with
          | Error error -> Error (Preflight_failed {rel_path; error})
          | Ok p ->
              let i = intent index p.path p.mode p.resolved in
              loop (index + 1) ((i, p) :: acc) rest) in
  if edits = [] then Error Empty_transaction else loop 0 [] edits

let name item = Rel_path.to_string item.path

(* Also used by recovery. Applied members arrive in reverse installation
   order, and each replacement rechecks bytes and permissions immediately. *)
let rollback ~on_boundary ctx applied =
  let failures = List.filter_map (fun (i, undo) ->
    on_boundary (Before_rollback i.index);
    match undo () with
    | Error _ -> Some (name i)
    | Ok () -> on_boundary (After_rollback i.index); None) applied in
  let changed_paths = List.filter_map (fun (i, _) ->
    if matches ~mode:i.mode (read ctx i.path) i.pre then None else Some (name i)) applied in
  List.sort_uniq String.compare (failures @ changed_paths)

let run ?operation_id ?approval ~on_boundary ?inject_fail_at_index ctx edits =
  let* prepared = prepare_all ctx edits in
  let items = List.map fst prepared in
  (* Re-resolve under the workspace lock before recording any intent. Leases
     bind the bytes, but a chmod alone must also invalidate a review. *)
  let* () = match approval with
    | Some (_, reviewed) when manifest items <> reviewed -> Error Review_mismatch
    | Some _ | None -> Ok () in
  let id = Store.fresh_id ctx.store ~prefix:"tx" in
  let events = List.map (fun i -> encode ?operation_id ctx id (Intent i)) items
               @ [encode ?operation_id ctx id (Prepared (List.length items, approval))] in
  let images = List.map (fun (i, p) -> receipt_id id i, i.path, p.original) prepared in
  let* () = Result.map_error (fun (rel_path, error) -> Preflight_failed {rel_path; error})
      (admit ctx ~events images) in
  let rec commit applied = function
    | [] ->
        settle ctx id items;
        let receipts = List.map (fun (i, p) -> edit_result (receipt_id id i) p.resolved) prepared in
        Ok {tx_id=id; receipts}
    | (i, p) :: rest ->
        on_boundary (Before_write i.index);
        let result = if inject_fail_at_index = Some i.index then Error (Sys_error Native.Io_error)
                     else write_prepared ctx p in
        match result with
        | Ok () ->
            on_boundary (After_write i.index);
            let undo () = replace ctx i.path ~expected:(p.resolved.postimage, i.mode) ~data:p.original in
            commit ((i, undo) :: applied) rest
        | Error error ->
            let failed_path = name i and rolled_back = List.length applied in
            (* Record the rollback decision before the first compensating
               write. A restart may not commit or touch an unattempted suffix. *)
            record ctx id (Rolling_back rolled_back);
            let rollback_errors = rollback ~on_boundary ctx applied in
            if rollback_errors = [] then (
              finish_rollback ctx id items (Rolled_back rolled_back);
              Error (Commit_failed_rolled_back {failed_path; error; rolled_back}))
            else (
              changed ctx;
              record ctx id (Conflict rollback_errors);
              Error (Rollback_conflict {failed_path; rollback_errors})) in
  commit [] prepared

(* No mutation until every member and necessary private preimage has been checked.
   A normal commit or reverse rollback always leaves a prefix of postimages.
   Never roll back a postimage outside that prefix (e.g. an external edit). *)
let recover_one ~on_boundary ctx id items rolling_back =
  let applied = ref [] and conflicts = ref [] and prefix = ref true in
  let all_post = ref true in
  List.iter (fun i ->
    let conflict () = conflicts := name i :: !conflicts in
    let state = read ctx i.path in
    let before = matches ~mode:i.mode state i.pre and after = matches ~mode:i.mode state i.post in
    if not after then all_post := false;
    if before && not after then prefix := false
    else if not after || (not before && (not !prefix || Option.fold ~none:false
             ~some:(fun n -> i.index >= n) rolling_back)) then conflict ()
    else match state, preimage ctx (receipt_id id i) i.path i.pre with
      | Ok current, Some image ->
          if not before then applied := (i, (fun () -> restore ctx i.path ~expected:current image)) :: !applied
      | _ -> conflict ()) items;
  let recovered n =
    changed ctx;
    finish_rollback ctx id items (Recovered_rollback n) in
  match List.rev !conflicts, !applied, rolling_back with
  | (_ :: _ as paths), _, _ -> record ctx id (Conflict paths)
  | [], [], None -> finish_rollback ctx id items Not_applied
  | [], _, None when !all_post -> settle ctx id items
  | [], [], Some n -> recovered n
  | [], ((last, _) :: _ as applied), _ ->
      let n = match rolling_back with
        | Some n -> n
        | None -> let n = last.index + 1 in record ctx id (Rolling_back n); n in
      match rollback ~on_boundary ctx applied with
      | [] -> recovered n
      | paths -> changed ctx; record ctx id (Conflict paths)

let recover ~on_boundary ctx entries =
  Transactions.iter (fun id events ->
    match decode_pending ctx events with
    | None -> ()
    | Some (items, rolling_back) -> recover_one ~on_boundary ctx id items rolling_back)
    (outstanding entries)
