(* Shared, internal state and write fences for direct and multi-file mutations.
   Workspace_tools exposes only the abstract capability interface. *)
open Laccolith_core
open Laccolith_core.Types
module Native = Laccolith_sys
module Store = Laccolith_store
module Capability = Types.Make_capability ()

type tool_error =
  | Sys_error of Native.sys_error
  | Path_error of Rel_path.error
  | Edit_error of Edit_patch.error
  | Stale_basis
  | Revoked_lease
  | No_edit_to_undo
  | External_modification_conflict
  | Missing_recovery_image

type host_ctx = {
  workspace_id : Id.workspace Id.t;
  workspace_root : string;
  ws_handle : Native.workspace_handle;
  store : Store.t;
  session_id : string;
  mutable generation : int;
}

type read_result = { content : string; cap : Capability.read_cap }

type edit_result = {
  receipt_id : string;
  preimage_digest : Content_digest.t;
  postimage_digest : Content_digest.t;
  lines_added : int;
  lines_removed : int;
}

type tx_edit = { lease : Capability.edit_lease; patch : Edit_patch.patch }
type tx_result = { tx_id : string; receipts : edit_result list }
type tx_error =
  | Lock_unavailable
  | Review_mismatch
  | Empty_transaction
  | Duplicate_target_path of string
  | Preflight_failed of { rel_path : string; error : tool_error }
  | Commit_failed_rolled_back of {
      failed_path : string; error : tool_error; rolled_back : int;
    }
  | Rollback_conflict of { failed_path : string; rollback_errors : string list }

let ( let* ) = Result.bind
let native result = Result.map_error (fun e -> Sys_error e) result
let lease_from_read ctx cap =
  Capability.Host_mint.issue_edit_lease
    ~workspace:(Capability.read_workspace cap) ~path:(Capability.read_path cap)
    ~basis:(Capability.read_digest cap) ~run:(Id.run ctx.session_id)
    ~generation:(Capability.read_generation cap)

let valid_lease ctx lease =
  Id.equal (Capability.lease_workspace lease) ctx.workspace_id
  && Id.equal (Capability.lease_run lease) (Id.run ctx.session_id)
  && Capability.lease_generation lease = ctx.generation

let checked_path path =
  if Laccolith_index.protected_path path then Error (Path_error (Rel_path.Invalid_segment "protected path"))
  else Result.map_error (fun e -> Path_error e) (Rel_path.of_string path)

let mutation_path path =
  (* Never recover against a path rewritten by journal redaction. *)
  if Store.redact_secrets path <> path then Error (Path_error (Rel_path.Invalid_segment "redacted path"))
  else checked_path path

let journal ctx = Store.read_journal ctx.store ~session_id:ctx.session_id
let append ctx kind payload = Store.append_event ctx.store ~session_id:ctx.session_id ~kind ~payload
let changed ctx = ctx.generation <- ctx.generation + 1
let digest_json d = `String (Content_digest.to_hex d)
let scope ctx =
  (* Scope is stable even if an externally supplied identifier is redacted. *)
  ["workspace_scope", digest_json (Content_digest.of_string (Id.to_string ctx.workspace_id));
   "session_scope", digest_json (Content_digest.of_string ctx.session_id)]

module Json = struct
  let encode fields = Yojson.Basic.to_string (`Assoc fields)
  let parse s =
    try match Yojson.Basic.from_string s with `Assoc fields -> fields | _ -> []
    with Yojson.Json_error _ -> []
  let string fields k = match List.assoc_opt k fields with Some (`String s) -> Some s | _ -> None
  let int fields k = match List.assoc_opt k fields with
    | Some (`Int i) -> Some i
    | _ -> None
  let digest fields k = Option.bind (string fields k) (fun s -> Result.to_option (Content_digest.of_hex s))
  let path fields k = Option.bind (string fields k) (fun s -> Result.to_option (mutation_path s))
  let scoped ctx fields = List.for_all (fun (k, v) -> List.assoc_opt k fields = Some v) (scope ctx)
end

let max_bytes = 16 * 1024 * 1024
let check_size data =
  if String.length data > max_bytes then Error (Sys_error Native.Too_large) else Ok ()

let read ctx path =
  Native.read_file_with_mode_nofollow ctx.ws_handle ~rel_path:(Rel_path.to_string path) ~max_bytes

let require_absent ctx path =
  match Native.read_file_nofollow ctx.ws_handle ~rel_path:(Rel_path.to_string path) ~max_bytes:0 with
  | Error Native.Not_found -> Ok ()
  | Ok _ | Error Too_large -> Error External_modification_conflict
  | Error e -> Error (Sys_error e)

let ensure_parent_dirs ctx path =
  let rel_path = Filename.dirname (Rel_path.to_string path) in
  if rel_path = "." then Ok () else native (Native.mkdirs_nofollow ctx.ws_handle ~rel_path)

let matches ?mode result digest = match result with
  | Ok (bytes, bits) -> Option.fold ~none:true ~some:((=) bits) mode
      && Content_digest.equal (Content_digest.of_string bytes) digest
  | Error _ -> false

let check_current ctx path expected =
  let* actual = native (read ctx path) in
  if expected = actual then Ok () else Error External_modification_conflict

let replace ctx path ~expected ~data =
  let* () = check_current ctx path expected in
  native (Native.write_atomic_nofollow ctx.ws_handle ~rel_path:(Rel_path.to_string path) ~data)

let move ctx src dst ~expected =
  let* () = check_current ctx src expected in
  native (Native.move_nofollow ctx.ws_handle ~src_rel:(Rel_path.to_string src)
    ~dst_rel:(Rel_path.to_string dst))

let admit ctx ~events images =
  try
    Store.admit_edits ctx.store ~session_id:ctx.session_id ~events images;
    Ok ()
  with
  | Store.Preimage_error path -> Error (Rel_path.to_string path, Sys_error Native.Io_error)
  (* BEGIN, journal or COMMIT failure applies to the entire batch. *)
  | Failure _ -> Error ("", Sys_error Native.Io_error)

let preimage ctx id path digest =
  Store.load_preimage ctx.store ~session_id:ctx.session_id ~id ~path ~digest ~workspace:ctx.ws_handle

let restore ctx path ~expected image =
  let* () = check_current ctx path expected in
  native (Store.install_preimage image `Replace)

type prepared = {
  path : Rel_path.t;
  original : string;
  mode : int;
  resolved : Edit_patch.resolved_edit;
}

let prepare ctx { lease; patch } =
  if Capability.lease_is_revoked lease then Error Revoked_lease
  else if not (valid_lease ctx lease) then Error Stale_basis
  else
    let* path = mutation_path (Rel_path.to_string (Capability.lease_path lease)) in
    let* original, mode = native (read ctx path) in
    if not (Content_digest.equal (Content_digest.of_string original) (Capability.lease_basis lease))
    then Error Stale_basis
    else
      let* resolved = Result.map_error (fun e -> Edit_error e) (Edit_patch.apply ~snapshot:original ~patch) in
      (* Enforce the rollback read limit before the first target write. *)
      let* () = check_size resolved.postimage in
      Ok { path; original; mode; resolved }

let write_prepared ctx item =
  replace ctx item.path ~expected:(item.original, item.mode) ~data:item.resolved.postimage

let edit_result receipt_id (resolved : Edit_patch.resolved_edit) =
  { receipt_id; preimage_digest = resolved.preimage_digest; postimage_digest = resolved.postimage_digest;
    lines_added = resolved.lines_added; lines_removed = resolved.lines_removed }
