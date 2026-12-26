open Laccolith_core.Types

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
  status : string;
}

val redact_secrets : string -> string

val open_store : db_path:string -> t
val close_store : t -> unit

val create_session : t -> session_id:string -> workspace_root:string -> unit
val list_sessions : t -> session_summary list
val latest_session_id : t -> workspace_root:string -> string option
val append_event : t -> session_id:string -> kind:string -> payload:string -> unit
val read_journal : t -> session_id:string -> journal_entry list
val fork_session :
  t ->
  from_session_id:string ->
  new_session_id:string ->
  workspace_root:string ->
  max_seq:int option ->
  int
val list_edit_receipts : t -> session_id:string -> edit_receipt list

val put_cas : t -> content:string -> Content_digest.t
val get_cas : t -> digest:Content_digest.t -> string option

val record_edit_receipt :
  t ->
  id:string ->
  session_id:string ->
  rel_path:Rel_path.t ->
  preimage_digest:Content_digest.t ->
  postimage_digest:Content_digest.t ->
  unit

val latest_edit_receipt :
  t -> session_id:string -> rel_path:Rel_path.t -> edit_receipt option
