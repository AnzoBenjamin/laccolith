open Laccolith_core
open Laccolith_core.Types

module Capability : sig
  type read_cap
  type edit_lease
  val read_digest : read_cap -> Content_digest.t
  val revoke_lease : edit_lease -> edit_lease
end

type tool_error =
  | Sys_error of Laccolith_sys.sys_error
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
  duration_ms : int;
  exit_code : int;
  timed_out : bool;
  cleanup_observed : bool;
  stdout : string;
  stderr : string;
  truncated : bool;
  inline_stdout : string;
  inline_stderr : string;
  spilled_cas : Content_digest.t option;
}

val lease_from_read : host_ctx -> Capability.read_cap -> Capability.edit_lease

val read_file :
  host_ctx -> rel_path:string -> max_bytes:int -> (read_result, tool_error) result

val create_file :
  ?operation_id:string ->
  host_ctx ->
  rel_path:string ->
  content:string ->
  (edit_result, tool_error) result

val delete_file : ?expected:string ->
  ?operation_id:string ->
  host_ctx -> rel_path:string -> (Content_digest.t, tool_error) result

val move_file : ?expected:string ->
  ?operation_id:string ->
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
  | Lock_unavailable
  | Review_mismatch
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
  ?operation_id:string ->
  host_ctx ->
  lease:Capability.edit_lease ->
  patch:Edit_patch.patch ->
  (edit_result, tool_error) result

(** Includes unrecognized unsettled transactions. The result is
    suitable for the session pending-operation projection. *)
val pending_transactions : Laccolith_store.journal_entry list -> string list
val transaction_effect_outcome : Laccolith_store.journal_entry list -> string -> bool option

(** Reconcile direct edits, undo attempts and transactions under one exclusive
    workspace lock. Contention leaves the admissions pending for a later retry. *)
val reconcile_interrupted_edits : host_ctx -> unit

(** In-process fault boundaries for the native crash/restart regression suite.
    The callbacks cannot be enabled by workspace configuration or tool input. *)
module For_testing : sig
  type boundary = Before_write of int | After_write of int
                | Before_rollback of int | After_rollback of int
  val edit_files_transaction :
    ?operation_id:string ->
    on_boundary:(boundary -> unit) -> ?inject_fail_at_index:int -> host_ctx ->
    tx_edit list -> (tx_result, tx_error) result
  val reconcile_interrupted_edits : host_ctx -> on_boundary:(boundary -> unit) -> unit
  val create_file :
    after_admission:(unit -> unit) -> ?operation_id:string -> host_ctx ->
    rel_path:string -> content:string -> (edit_result, tool_error) result
end

val edit_files_transaction :
  ?operation_id:string ->
  host_ctx ->
  tx_edit list ->
  (tx_result, tx_error) result

(** Review captures ordered file identities and leases, never authority.
    Applying a proposal rechecks the same manifest under the workspace lock. *)
type transaction_review
val review_transaction :
  host_ctx -> max_bytes:int -> (string * Edit_patch.patch) list ->
  (transaction_review, tx_error) result
val transaction_images : transaction_review -> Content_digest.t * Content_digest.t
val apply_transaction :
  ?operation_id:string -> approval_digest:string -> host_ctx -> transaction_review ->
  (tx_result, tx_error) result

val undo_last_edit :
  host_ctx -> rel_path:string -> (Content_digest.t, tool_error) result

(** Host process primitive for a reviewed, fully resolved vector. Never
    interprets shell syntax or grants permission to additional commands. *)
val run_approved_argv :
  ?operation_id:string ->
  ?pty:bool ->
  host_ctx ->
  argv:string list ->
  timeout_ms:int ->
  inline_limit_bytes:int ->
  max_output_bytes:int ->
  (cmd_result, tool_error) result
