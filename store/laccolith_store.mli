open Laccolith_core.Types

exception Initialization_error of string

(** An accepted storage request failed or its write could not be confirmed.
    SQLite diagnostics are deliberately excluded from this public error. *)
exception Storage_error

type t

type journal_entry = {
  seq : int;
  session_id : string;
  kind : string;
  payload : string;
  created_at : string;
}

type edit_receipt = {
  id : string;
  session_id : string;
  rel_path : string;
  preimage_digest : Content_digest.t;
  postimage_digest : Content_digest.t;
  created_at : string;
}

type session_summary = {
  session_id : string;
  workspace_root : string;
  created_at : string;
}

val redact_secrets : string -> string

val with_runtime : _ Eio.Domain_manager.t -> (unit -> 'a) -> 'a

(** Return only after configuration readback and schema initialization.
    Raises [Initialization_error] if a usable database cannot be established. *)
val open_store : db_path:string -> t
val close_store : t -> unit

val create_session : t -> session_id:string -> workspace_root:string -> unit
val list_sessions : t -> session_summary list
val latest_session_id : t -> workspace_root:string -> string option
val append_event : t -> session_id:string -> kind:string -> payload:string -> unit

(** Commit exactly one lossless event only if the session tail still equals
    [seq] (zero when empty). Fail before dispatch if readback differs. *)
val append_if_current : t -> session_id:string -> seq:int -> (string * string) -> unit

val read_journal : t -> session_id:string -> journal_entry list

(** Chronological suffix, either at most [limit] entries or strictly after
    [seq]. Nonpositive limits yield an empty list. *)
val recent_journal : t -> session_id:string -> limit:int -> journal_entry list
val read_journal_after : t -> session_id:string -> seq:int -> journal_entry list

(** Newest first. Apply the kind filter before the limit. *)
val recent_activity : t -> session_id:string -> kinds:string list -> limit:int -> journal_entry list

val fork_session :
  t ->
  from_session_id:string ->
  new_session_id:string ->
  workspace_root:string ->
  max_seq:int option ->
  int
val list_edit_receipts : t -> session_id:string -> edit_receipt list

(** Newest first, including undone edits. Nonpositive limits yield []. *)
val recent_edit_receipts : t -> session_id:string -> limit:int -> edit_receipt list

val fresh_id : t -> prefix:string -> string

(** Commit a settlement and its verified, redacted CAS references together. *)
val append_with_artifacts : t -> session_id:string -> contents:string list ->
  (Content_digest.t list -> (string * string) list) -> unit
val put_cas : t -> content:string -> Content_digest.t
val get_cas : t -> digest:Content_digest.t -> string option

val latest_undoable_receipt : t -> session_id:string -> edit_receipt option

val latest_edit_receipt :
  t -> session_id:string -> rel_path:Rel_path.t -> edit_receipt option

val session_exists : t -> workspace_root:string -> session_id:string -> bool
val append_events : t -> session_id:string -> (string * string) list -> unit

exception Preimage_error of Rel_path.t

(** Atomically pin and verify exact (receipt id, path, bytes) preimages with
    their admissions. Host database only, never public CAS or forked history.
    Hold while pending, conflicted or undoable, without a time limit. Release
    on unapplied/rollback or successful undo in the settlement transaction.
    Logical deletion is not secure erasure of WAL, backups or disk blocks. *)
val admit_edits :
  t -> session_id:string -> events:(string * string) list ->
  (string * Rel_path.t * string) list -> unit

(** A verified, one-use native installation bound to the supplied workspace
    handle and recorded path, not a raw byte reader. The host must hold the
    workspace lock throughout and recheck the basis before use. *)
type preimage
val load_preimage :
  t -> session_id:string -> id:string -> path:Rel_path.t -> digest:Content_digest.t ->
  workspace:Laccolith_sys.workspace_handle -> preimage option
val install_preimage :
  preimage -> [ `Replace | `Create of int ] -> (unit, Laccolith_sys.sys_error) result

val settle_unapplied :
  t -> session_id:string -> event:(string * string) -> string list -> unit

(** The sole writer of [edit_undone.v1]. Rejects missing, cross-session and
    already consumed receipts. *)
val settle_undo : t -> session_id:string -> id:string -> unit

val settle_edits :
  t -> session_id:string -> event:(string * string) ->
  (string * Rel_path.t * Content_digest.t * Content_digest.t) list -> unit

type retention = { max_entries:int; max_bytes:int }
val prune_inspections : t -> retention -> unit
(* Commit the redacted inspection and its enclosing settlement together. *)
val append_inspection : t -> session_id:string -> events:(string * string) list ->
  id:string -> metadata:string -> content:string -> limits:retention -> unit
val inspection_contents : t -> (id:string -> digest:string -> string option)
