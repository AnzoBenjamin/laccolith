open Laccolith_core
open Laccolith_core.Types

type tool_error =
  | Sys_error of Laccolith_sys.sys_error
  | Path_error of Rel_path.error
  | Edit_error of Edit_patch.error
  | Stale_basis
  | Revoked_lease
  | No_edit_to_undo
  | External_modification_conflict
  | Missing_cas_preimage
  | Approval_required of string

type host_ctx = {
  workspace_id : Id.workspace Id.t;
  workspace_root : string;
  ws_handle : Laccolith_sys.workspace_handle;
  store : Laccolith_store.t;
  session_id : string;
  mutable generation : int;
}

type read_result = {
  content : string;
  cap : Capability.read_cap;
}

type edit_result = {
  receipt_id : string;
  preimage_digest : Content_digest.t;
  postimage_digest : Content_digest.t;
  lines_added : int;
  lines_removed : int;
}

type cmd_result = {
  exit_code : int;
  timed_out : bool;
  cleanup_observed : bool;
  inline_stdout : string;
  inline_stderr : string;
  spilled_cas : Content_digest.t option;
}

val read_file :
  host_ctx -> rel_path:string -> max_bytes:int -> (read_result, tool_error) result

val create_file :
  host_ctx ->
  rel_path:string ->
  content:string ->
  (edit_result, tool_error) result

val delete_file :
  host_ctx -> rel_path:string -> (Content_digest.t, tool_error) result

val move_file :
  host_ctx ->
  src_rel:string ->
  dst_rel:string ->
  (Content_digest.t, tool_error) result

type tx_edit = {
  lease : Capability.edit_lease;
  patch : Edit_patch.patch;
}

type tx_result = {
  tx_id : string;
  receipts : edit_result list;
}

type tx_error =
  | Empty_transaction
  | Duplicate_target_path of string
  | Preflight_failed of { rel_path : string; error : tool_error }
  | Commit_failed_rolled_back of {
      failed_path : string;
      error : tool_error;
      rolled_back : int;
    }
  | Rollback_conflict of { failed_path : string; rollback_errors : string list }

val edit_file :
  host_ctx ->
  lease:Capability.edit_lease ->
  patch:Edit_patch.patch ->
  (edit_result, tool_error) result

val edit_files_transaction :
  ?inject_fail_at_index:int ->
  host_ctx ->
  tx_edit list ->
  (tx_result, tx_error) result

val undo_last_edit :
  host_ctx -> rel_path:string -> (Content_digest.t, tool_error) result

val run_command :
  host_ctx ->
  allow_rules:Shell_policy.allow_rule list ->
  command:string ->
  timeout_ms:int ->
  inline_limit_bytes:int ->
  max_output_bytes:int ->
  (cmd_result, tool_error) result
