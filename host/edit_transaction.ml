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

(* Decode each row once. The lifecycle below never infers a missing intent,
   operation link or terminal event from a receipt ID or a free-text row. *)
module Transactions = Map.Make(String)
module Paths = Set.Make(String)

type owner = {workspace : Content_digest.t; session : Content_digest.t}
type row = {seq : int; owner : owner; operation : string option; event : event}
type phase = Ready | Reversing of int | Installed | Unapplied | Blocked
type transaction = {first : row; items : intent list; phase : phase}

let identifier id = String.trim id <> "" && not (String.contains id '\000')
let decode_row (e:Store.journal_entry) fields =
  let ( let* ) = Option.bind in
  let* workspace = Json.digest fields "workspace_scope" in
  let* session = Json.digest fields "session_scope" in
  let* operation = match List.assoc_opt "operation_id" fields with
    | None -> Some None
    | Some (`String id) when identifier id -> Some (Some id)
    | _ -> None in
  let keys = List.map fst fields in
  let exact extra =
    let required = "transaction_id" :: "workspace_scope" :: "session_scope" :: extra in
    let required = if Option.is_some operation then "operation_id" :: required else required in
    List.sort String.compare keys = List.sort String.compare required in
  let counted key make =
    if not (exact [key]) then None else Option.map make (Json.int fields key) in
  let* event = match e.kind with
    | "tx_intent.v1" when exact ["index";"path";"mode";"preimage";"postimage"] ->
        Option.map (fun item -> Intent item) (decode_intent fields)
    | "tx_preflight_ok.v1" ->
        let* n = Json.int fields "file_count" in
        if exact ["file_count"] then Some (Prepared (n,None))
        else if exact ["file_count";"approval_digest";"basis_manifest";"result_manifest"] then
          let* approval = Json.digest fields "approval_digest" in
          let* basis = Json.digest fields "basis_manifest" in
          let* result = Json.digest fields "result_manifest" in
          Some (Prepared (n,Some (Content_digest.to_hex approval,{basis;result})))
        else None
    | "tx_rollback_started.v1" -> counted "applied" (fun n -> Rolling_back n)
    | "tx_committed.v1" -> counted "file_count" (fun n -> Committed n)
    | "tx_not_applied.v1" when exact [] -> Some Not_applied
    | "tx_rolled_back.v1" -> counted "file_count" (fun n -> Rolled_back n)
    | "tx_recovered_rollback.v1" -> counted "file_count" (fun n -> Recovered_rollback n)
    | "tx_recovery_conflict.v1" when exact ["paths"] ->
        (match List.assoc_opt "paths" fields with
         | Some (`List paths) ->
             let names = List.filter_map (function `String p -> Some p | _ -> None) paths in
             if names<>[] && List.length names=List.length paths then Some (Conflict names) else None
         | _ -> None)
    | _ -> None in
  Some {seq=e.seq; owner={workspace;session}; operation;event}

(* v1 records the operation on intents and preflight. Subsequent rows
   normally omit it. Any repeated link must agree with that admission. *)
let lifecycle first rows =
  let terminal count = function
    | [] -> Some Ready
    | [Committed n] when n=count -> Some Installed
    | [Not_applied] -> Some Unapplied
    | [Conflict _] -> Some Blocked
    | Rolling_back n :: tail when n>=0 && n<=count ->
        (match tail with
         | [] -> Some (Reversing n)
         | [Rolled_back k] | [Recovered_rollback k] when k=n -> Some Unapplied
         | [Conflict _] -> Some Blocked
         | _ -> None)
    | _ -> None in
  let linked (r:row) =
    r.owner=first.owner && match r.event with
    | Intent _ | Prepared _ -> r.operation=first.operation
    | _ -> r.operation=None || r.operation=first.operation in
  let rec collect n seen acc = function
    | Intent i :: rest when i.index=n && not (Paths.mem (Rel_path.to_string i.path) seen) ->
        collect (n+1) (Paths.add (Rel_path.to_string i.path) seen) (i::acc) rest
    | Prepared (count,approval) :: rest when n>0 && count=n ->
        let items = List.rev acc in
        if Option.fold ~none:false ~some:(fun (_,images) -> images <> manifest items) approval
        then None
        else Option.map (fun phase -> {first;items;phase}) (terminal count rest)
    | _ -> None in
  if List.for_all linked rows then collect 0 Paths.empty [] (List.map (fun r -> r.event) rows)
  else None

(* [None] is an invalid or unsupported transaction, retained as pending.
   A second transaction claiming the same model operation invalidates both. *)
type checkpoint = { ids : Paths.t; operations : string Transactions.t }
let empty_checkpoint = {ids=Paths.empty; operations=Transactions.empty}

let project_from checkpoint entries =
  let add groups (e:Store.journal_entry) =
    if not (String.starts_with ~prefix:"tx_" e.kind) then groups else
    let fields = Json.parse e.payload in
    let id, row = match Json.string fields "transaction_id" with
      | Some id when identifier id -> id,decode_row e fields
      | _ -> Printf.sprintf "unknown-tx-%d" e.seq,None in
    Transactions.update id (fun prior ->
      Some (match row,prior with
        | Some r,None -> Some [r]
        | Some r,Some (Some rows) -> Some (r::rows)
        | _ -> None)) groups in
  let groups = List.fold_left add Transactions.empty entries in
  let operations = ref checkpoint.operations and ids = ref checkpoint.ids in
  let duplicates = ref Paths.empty in
  let transactions = Transactions.mapi (fun id group ->
    if Paths.mem id checkpoint.ids then None
    else (
      ids := Paths.add id !ids;
      match Option.map List.rev group with
      | None | Some [] -> None
      | Some (first::_ as rows) ->
          Option.iter (fun op -> match Transactions.find_opt op !operations with
            | None -> operations := Transactions.add op id !operations
            | Some other -> duplicates := Paths.add id (Paths.add other !duplicates)) first.operation;
          lifecycle first rows)) groups in
  let projected = Paths.fold (fun id -> Transactions.add id None) !duplicates transactions in
  {ids= !ids; operations= !operations}, projected

let project rows = snd (project_from empty_checkpoint rows)

let extend checkpoint rows =
  let checkpoint,transactions = project_from checkpoint rows in
  let pending = Transactions.bindings transactions |> List.filter_map (function
    | _,Some {phase=Installed | Unapplied;_} -> None
    | id,_ -> Some id) in
  checkpoint,pending

let pending rows = snd (extend empty_checkpoint rows)

let owned ~workspace ~session_id tx =
  Content_digest.equal tx.first.owner.workspace (Content_digest.of_string workspace) &&
  Content_digest.equal tx.first.owner.session (Content_digest.of_string session_id)

let receipt_id id i = Printf.sprintf "%s-edit-%d" id i.index

let matches_receipt ~session_id id i (r:Store.edit_receipt) =
  r.session_id=session_id && r.id=receipt_id id i && r.rel_path=Rel_path.to_string i.path &&
  Content_digest.equal i.pre r.preimage_digest && Content_digest.equal i.post r.postimage_digest

let transaction_receipts id receipts =
  List.filter (fun (r:Store.edit_receipt) ->
    String.starts_with ~prefix:(id ^ "-edit-") r.id) receipts

let complete ~session_id id items receipts =
  List.length items=List.length receipts &&
  List.for_all (fun i -> List.exists (matches_receipt ~session_id id i) receipts) items

let transaction_effect_outcome ~workspace ~session_id ~receipts ~after_seq entries operation_id =
  let transactions = project entries in
  if Transactions.exists (fun _ tx -> Option.is_none tx) transactions then None else
  let candidates = Transactions.bindings transactions |> List.filter_map (function
    | id,Some tx when tx.first.operation=Some operation_id || tx.first.seq>after_seq -> Some (id,tx)
    | _ -> None) in
  match candidates with
  | [] -> Some false (* interrupted before the atomic intent/preflight batch *)
  | [id,tx] when tx.first.operation=Some operation_id && tx.first.seq>after_seq &&
                 owned ~workspace ~session_id tx ->
      let receipts = transaction_receipts id receipts in
      (match tx.phase with
       | Installed when complete ~session_id id tx.items receipts -> Some true
       | Unapplied when receipts=[] -> Some false
       | _ -> None)
  | _ -> None

(* A receipt alone cannot authorize an undo. Require the scoped commit,
   all ordered member receipts and the exact target and images. *)
let undo_mode ctx entries (r:Store.edit_receipt) =
  let session_id = ctx.session_id and workspace = Id.to_string ctx.workspace_id in
  Transactions.bindings (project entries) |> List.find_map (function
    | id,Some ({phase=Installed;_} as tx) when owned ~workspace ~session_id tx ->
        (match List.find_opt (fun i -> matches_receipt ~session_id id i r) tx.items with
         | None -> None
         | Some i ->
             let receipts = Store.list_edit_receipts ctx.store ~session_id |> transaction_receipts id in
             if complete ~session_id id tx.items receipts then Some i.mode else None)
    | _ -> None)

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
type rollback_result = Restored | Unsynced of Rel_path.t | Conflicted of string list

let rollback ~on_boundary ctx applied =
  let unsynced = ref None in
  let failures = List.filter_map (fun (i, undo) ->
    on_boundary (Before_rollback i.index);
    match undo () with
    | Error (Sys_error Native.Durability_uncertain) -> unsynced := Some i.path; None
    | Error _ -> Some (name i)
    | Ok () -> on_boundary (After_rollback i.index); None) applied in
  let changed_paths = List.filter_map (fun (i, _) ->
    if matches ~mode:i.mode (read ctx i.path) i.pre then None else Some (name i)) applied in
  match List.sort_uniq String.compare (failures @ changed_paths), !unsynced with
  | [], None -> Restored
  | [], Some path -> Unsynced path
  | paths, _ -> Conflicted paths

let unconfirmed ctx id action path =
  changed ctx;
  durability_pending ctx ~id ~action path;
  Error (Durability_unconfirmed (Rel_path.to_string path))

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
        | Error (Sys_error Native.Durability_uncertain) ->
            (* This member is already visible. Reconcile the entire installed
               prefix under the lock before deciding commit or rollback. *)
            unconfirmed ctx id "transaction" i.path
        | Error error ->
            let failed_path = name i and rolled_back = List.length applied in
            (* Record the rollback decision before the first compensating
               write. A restart may not commit or touch an unattempted suffix. *)
            record ctx id (Rolling_back rolled_back);
            match rollback ~on_boundary ctx applied with
            | Restored ->
                finish_rollback ctx id items (Rolled_back rolled_back);
                Error (Commit_failed_rolled_back {failed_path; error; rolled_back})
            | Unsynced path -> unconfirmed ctx id "rollback" path
            | Conflicted rollback_errors ->
                changed ctx;
                record ctx id (Conflict rollback_errors);
                Error (Rollback_conflict {failed_path; rollback_errors}) in
  commit [] prepared

(* No mutation until every member and necessary private preimage has been checked.
   A normal commit or reverse rollback always leaves a prefix of postimages.
   Never roll back a postimage outside that prefix (e.g. an external edit). *)
let recover_one ~on_boundary ~entries ctx id items rolling_back =
  let applied = ref [] and conflicts = ref [] and prefix = ref true in
  let unsynced = ref None in
  let all_post = ref true in
  List.iter (fun i ->
    let conflict () = conflicts := name i :: !conflicts in
    (* This also covers a crash after a compensating rename but before
       recording its completion. A failed flush is retryable. *)
    if not (sync_parent ctx i.path) then unsynced := Some i.path;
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
  let retry path = durability_pending ~entries ctx ~id ~action:"recovery" path in
  match !unsynced with
  | Some path -> retry path
  | None ->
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
      | Restored -> recovered n
      | Unsynced path -> changed ctx; retry path
      | Conflicted paths -> changed ctx; record ctx id (Conflict paths)

let recover ~on_boundary ctx entries =
  let workspace = Id.to_string ctx.workspace_id and session_id = ctx.session_id in
  let transactions = project entries in
  if not (Transactions.exists (fun _ tx -> Option.is_none tx) transactions) then
    Transactions.iter (fun id -> function
      | Some ({phase=(Ready | Reversing _);_} as tx) when owned ~workspace ~session_id tx ->
          let rolling_back = match tx.phase with Reversing n -> Some n | _ -> None in
          recover_one ~on_boundary ~entries ctx id tx.items rolling_back
      | _ -> ()) transactions
