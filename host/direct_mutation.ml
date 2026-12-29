open Laccolith_core.Types
open Mutation_support

type action = Edit | Create | Delete | Move of Rel_path.t

type admission = {
  id : string;
  action : action;
  path : Rel_path.t;
  pre : Content_digest.t;
  post : Content_digest.t;
  mode : int option;
}

let kind = function Edit -> "edit" | Create -> "create" | Delete -> "delete" | Move _ -> "move"
let absent = Content_digest.of_string "laccolith-absent-v1"
let encode ctx ?operation_id a =
  [ "id", `String a.id; "kind", `String (kind a.action); "path", `String (Rel_path.to_string a.path);
    "preimage", digest_json a.pre; "postimage", digest_json a.post;
    "operation_id", Option.fold ~none:`Null ~some:(fun id -> `String id) operation_id ]
  @ scope ctx
  @ (match a.mode with None -> [] | Some mode -> ["mode", `Int mode])
  @ (match a.action with Move dst -> ["destination", `String (Rel_path.to_string dst)] | _ -> [])

let decode_fields fields =
  let ( let* ) = Option.bind in
  let* id = Json.string fields "id" in
  let* path = Json.path fields "path" in
  let* pre = Json.digest fields "preimage" in
  let* post = Json.digest fields "postimage" in
  let* action = match Json.string fields "kind" with
    | Some "edit" -> Some Edit
    | Some "create" -> Some Create
    | Some "delete" -> Some Delete
    | Some "move" -> Option.map (fun dst -> Move dst) (Json.path fields "destination")
    | _ -> None in
  let* mode = match action, List.assoc_opt "mode" fields with
    | Create, None -> Some None
    | (Edit | Delete | Move _), Some (`Int n) when n >= 0 && n <= 0o777 -> Some (Some n)
    | _ -> None in
  if id = "" then None
  else Some { id; path; pre; post; action; mode }

let decode ctx fields =
  if Json.scoped ctx fields then decode_fields fields else None

let settle ctx a payload =
  let event_kind = match a.action with Move _ -> "move_settled.v1" | _ -> "edit_settled.v1" in
  Store.settle_edits ctx.store ~session_id:ctx.session_id ~event:(event_kind, payload)
    [a.id, a.path, a.pre, a.post]

let not_applied ctx id payload =
  Store.settle_unapplied ctx.store ~session_id:ctx.session_id
    ~event:("edit_not_applied.v1", payload) [id]

(* A stopped process, failed directory sync or unobserved settlement leaves
   the admission pending. Never discard its only recovery image. *)
type installation = Installed | Created of int

let commit ?operation_id ctx a ~original install =
  let fields = encode ctx ?operation_id a in
  let payload = Json.encode fields in
  let* () = Result.map_error snd (admit ctx ~events:["edit_admission.v1", payload] [a.id, a.path, original]) in
  match install () with
  | Error (Sys_error Native.Durability_uncertain) as result ->
      changed ctx;
      durability_pending ctx ~id:a.id ~action:(kind a.action) a.path;
      result
  | Error error -> not_applied ctx a.id payload; Error error
  | Ok installation ->
      changed ctx;
      let proof = match installation with
        | Created mode -> Json.encode (("installed_no_replace", `Bool true) ::
                                       ("installed_mode", `Int mode) :: fields)
        | Installed -> payload in
      settle ctx a proof;
      Ok ()

let create ?operation_id ?(after_admission=Fun.id) ctx ~rel_path ~content =
  let* path = mutation_path rel_path in
  let* () = check_size content in
  let* () = require_absent ctx path in
  let id = Store.fresh_id ctx.store ~prefix:"create-new" in
  let pre = Content_digest.of_string "" and post = Content_digest.of_string content in
  let* () = commit ?operation_id ctx {id; action=Create; path; pre; post; mode=None} ~original:"" (fun () ->
    after_admission ();
    let* () = ensure_parent_dirs ctx path in
    let* mode = native (workspace_io ctx "create file" (fun ws ->
      Native.create_observed_nofollow ws ~rel_path ~data:content)) in
    Ok (Created mode)) in
  let lines_added = if content = "" then 0 else List.length (String.split_on_char '\n' content) in
  Ok { receipt_id=id; preimage_digest=pre; postimage_digest=post; lines_added; lines_removed=0 }

let remove_or_move ?expected ?operation_id ctx ~rel_path ~destination =
  let* path = mutation_path rel_path in
  let* bytes, mode = native (read ctx path) in
  if Option.fold ~none:false ~some:((<>) bytes) expected then Error Stale_basis
  else
    let* action, install = match destination with
      | None -> Ok (Delete, fun () -> unlink ctx path ~expected:(bytes, mode))
      | Some dst ->
          let* dst = mutation_path dst in
          let* () = require_absent ctx dst in
          Ok (Move dst, fun () ->
            let* () = ensure_parent_dirs ctx dst in
            move ctx path dst ~expected:(bytes, mode)) in
    let pre = Content_digest.of_string bytes in
    let id = Store.fresh_id ctx.store ~prefix:(kind action) in
    let* () = commit ?operation_id ctx {id; action; path; pre; post=absent; mode=Some mode}
        ~original:bytes (fun () -> let* () = install () in Ok Installed) in
    Ok pre

let edit ?operation_id ctx ~lease ~patch =
  let* item = prepare ctx {lease; patch} in
  let id = Store.fresh_id ctx.store ~prefix:"edit" in
  let a = { id; action=Edit; path=item.path; pre=item.resolved.preimage_digest;
            post=item.resolved.postimage_digest; mode=Some item.mode } in
  let* () = commit ?operation_id ctx a ~original:item.original (fun () -> let* () = write_prepared ctx item in Ok Installed) in
  Ok (edit_result id item.resolved)

(* The journal is an ordered stream, not two sets. An undo retry legitimately
   reuses a receipt ID that already has a prior undo_not_applied settlement. *)
module Ids = Map.Make(String)

let outstanding ~undo entries =
  List.fold_left (fun ids (e : Store.journal_entry) ->
    let by_id f = Option.fold ~none:ids ~some:f (Json.string (Json.parse e.payload) "id") in
    match undo, e.kind with
    | true, "undo_admission.v1" | false, "edit_admission.v1" ->
        by_id (fun id -> Ids.add id e ids)
    | true, ("edit_undone.v1" | "undo_not_applied.v1")
    | false, ("edit_settled.v1" | "move_settled.v1" | "edit_not_applied.v1") ->
        by_id (fun id -> Ids.remove id ids)
    | _ -> ids) Ids.empty entries

let receipt_admission ctx entries (r : Store.edit_receipt) =
  let settlement = List.find_map (fun (e : Store.journal_entry) ->
    match e.kind with
    | "edit_settled.v1" | "move_settled.v1" ->
        let fields = Json.parse e.payload in
        if Json.string fields "id" = Some r.id then Some fields else None
    | _ -> None) entries in
  let same a = Rel_path.to_string a.path = r.rel_path && Content_digest.equal a.pre r.preimage_digest
               && Content_digest.equal a.post r.postimage_digest in
  match settlement with
  | Some fields ->
      (match decode ctx fields with
       | Some ({action=Create;_} as a) when same a &&
           List.assoc_opt "installed_no_replace" fields = Some (`Bool true) ->
           (* Legacy settlements prove creation, but lack the basis for undo. *)
           (match Json.int fields "installed_mode" with
            | Some mode when mode >= 0 && mode <= 0o777 -> Some {a with mode=Some mode}
            | _ -> None)
       | Some a when same a && a.action <> Create -> Some a
       | _ -> None)
  | None ->
      let ( let* ) = Option.bind in
      let* mode = Edit_transaction.undo_mode ctx entries r in
      let* path = Result.to_option (mutation_path r.rel_path) in
      Some {id=r.id; action=Edit; path; pre=r.preimage_digest; post=r.postimage_digest; mode=Some mode}

let undone ctx a =
  Store.settle_undo ctx.store ~session_id:ctx.session_id ~id:a.id

let undo ctx ~rel_path =
  let* path = mutation_path rel_path in
  match Store.latest_edit_receipt ctx.store ~session_id:ctx.session_id ~rel_path:path with
  | None -> Error No_edit_to_undo
  | Some receipt ->
      let entries = journal ctx in
      let* a = Option.to_result ~none:External_modification_conflict (receipt_admission ctx entries receipt) in
      let* image = Option.to_result ~none:Missing_recovery_image (preimage ctx a.id path a.pre) in
      let source = read ctx path in
      let* install = match a.action, source, a.mode with
        | Create, Ok current, Some mode when matches ~mode source a.post ->
            Ok (fun () -> unlink ctx path ~expected:current)
        | Delete, Error Native.Not_found, Some mode -> Ok (fun () ->
            native (Native_worker.run ~label:"restore deleted file" (fun () ->
              Store.install_preimage image (`Create mode))))
        | Move dst, Error Native.Not_found, Some mode ->
            let target = read ctx dst in
            (match target with
             | Ok current when matches ~mode target a.pre ->
                 Ok (fun () -> move ctx dst path ~expected:current)
             | _ -> Error External_modification_conflict)
        | Edit, Ok current, Some mode when matches ~mode source a.post ->
            Ok (fun () -> restore ctx path ~expected:current image)
        | _ -> Error External_modification_conflict in
      if Ids.mem a.id (outstanding ~undo:true entries) then Error External_modification_conflict
      else (
        let payload = Json.encode (["id", `String a.id; "path", `String rel_path] @ scope ctx) in
        append ctx "undo_admission.v1" payload;
        match install () with
        | Error (Sys_error Native.Durability_uncertain as error) ->
            changed ctx;
            durability_pending ctx ~id:a.id ~action:"undo" path;
            Error error
        | Error error -> append ctx "undo_not_applied.v1" payload; Error error
        | Ok () -> changed ctx; undone ctx a; Ok a.pre)

type observation = Before | After | Conflict of string
let observe ctx a =
  let source = read ctx a.path in
  let same result digest = matches ?mode:a.mode result digest in
  let absent = Error Native.Not_found in
  match a.action with
  | Edit ->
      if same source a.post then After else if same source a.pre then Before
      else Conflict "basis_matches_neither_preimage_nor_postimage"
  | Create ->
      if source = absent then Before else if same source a.post then After
      else Conflict "created_path_has_unexpected_contents_or_mode"
  | Delete ->
      if source = absent then After else if same source a.pre then Before
      else Conflict "deleted_path_has_unexpected_contents"
  | Move dst ->
      let target = read ctx dst in
      if source = absent && same target a.pre then After
      else if same source a.pre && target = absent then Before
      else Conflict "move_state_is_ambiguous"

let conflict ctx entries (entry : Store.journal_entry) kind id reason =
  let payload = Json.encode ["id", `String id; "reason", `String reason;
                            "admission_seq", `Int entry.seq] in
  if not (List.exists (fun (e : Store.journal_entry) -> e.kind = kind && e.payload = payload) entries)
  then append ctx kind payload

(* An observed postimage alone cannot prove that a prior directory flush
   succeeded. A move must be durable at both ends. Recheck after syncing. *)
let confirm ctx a expected conflict settle =
  let paths = match a.action with Move dst -> [dst; a.path] | _ -> [a.path] in
  if not (List.for_all (sync_parent ctx) paths) then conflict "directory_sync_unconfirmed"
  else if observe ctx a <> expected then conflict "changed_during_reconciliation"
  else (changed ctx; settle ())

let recover ctx entries =
  Ids.iter (fun id (entry : Store.journal_entry) ->
    let conflict = conflict ctx entries entry "edit_reconcile_conflict.v1" id in
    match decode ctx (Json.parse entry.payload) with
    | None -> conflict "invalid_or_out_of_scope_admission"
    | Some a ->
        match observe ctx a with
        | Before -> not_applied ctx a.id entry.payload
        | Conflict reason -> conflict reason
        | After when a.action = Create ->
            (* Even a preflight absence check cannot prove we won a subsequent
               no-clobber race. Never mint an unlink capability from bytes. *)
            conflict "creation_ownership_unproven"
        | After ->
            match preimage ctx a.id a.path a.pre with
            | None -> conflict "missing_preimage"
            | Some _ -> confirm ctx a After conflict (fun () -> settle ctx a entry.payload))
    (outstanding ~undo:false entries);
  let pending = outstanding ~undo:true entries in
  if not (Ids.is_empty pending) then (
    let receipts = Store.list_edit_receipts ctx.store ~session_id:ctx.session_id in
    Ids.iter (fun id (entry : Store.journal_entry) ->
      let conflict = conflict ctx entries entry "undo_conflict.v1" id in
      let fields = Json.parse entry.payload in
      let receipt = List.find_opt (fun (r : Store.edit_receipt) -> r.id = id) receipts in
      match Option.bind receipt (receipt_admission ctx entries) with
      | Some a when Json.scoped ctx fields && Json.path fields "path" = Some a.path ->
          (match observe ctx a with
           | Before -> confirm ctx a Before conflict (fun () -> undone ctx a)
           | After -> append ctx "undo_not_applied.v1" entry.payload
           | Conflict reason -> conflict reason)
      | _ -> conflict "invalid_or_out_of_scope_receipt") pending)
