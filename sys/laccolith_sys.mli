type sys_error =
  | Invalid_path
  | Symlink_rejected
  | Non_regular_file
  | Not_found
  | Permission_denied
  | Too_large
  | Io_error
  | Out_of_memory
  | Unavailable

type capabilities = {
  abi_version : int;
  has_openat_nofollow : bool;
  has_pty : bool;
  has_vt_mouse : bool;
  is_tty : bool;
  term_cols : int;
  term_rows : int;
}

type workspace_handle

val abi_version : unit -> int
val capabilities : unit -> capabilities
val error_to_string : sys_error -> string

val open_workspace : string -> (workspace_handle, sys_error) result
val close_workspace : workspace_handle -> (unit, sys_error) result

val read_file_nofollow :
  workspace_handle ->
  rel_path:string ->
  max_bytes:int ->
  (string, sys_error) result

val write_atomic_nofollow :
  workspace_handle ->
  rel_path:string ->
  data:string ->
  (unit, sys_error) result

module Proc : sig
  type outcome = {
    exit_code : int;
    timed_out : bool;
    truncated : bool;
    cleanup_observed : bool;
    stdout : string;
    stderr : string;
  }

  val run :
    cwd:string ->
    argv:string array ->
    timeout_ms:int ->
    max_output_bytes:int ->
    (outcome, sys_error) result
end

module Sqlite : sig
  type db

  val open_db : string -> db
  val close_db : db -> unit
  val exec : db -> sql:string -> params:string array -> unit
  val query : db -> sql:string -> params:string array -> string array list
end

module Http : sig
  type stream_result = {
    http_status : int;
    curl_code : int;
    cancelled : bool;
    error_message : string;
  }

  type get_result = {
    http_status : int;
    curl_code : int;
    body : string;
    error_message : string;
  }

  val get :
    url:string ->
    headers:string array ->
    timeout_ms:int ->
    get_result

  val post_stream :
    url:string ->
    headers:string array ->
    body:string ->
    timeout_ms:int ->
    on_chunk:(string -> bool) ->
    stream_result
end

module Term : sig
  val enter_raw : unit -> (unit, sys_error) result
  val leave_raw : unit -> (unit, sys_error) result
  val write_sync : string -> (unit, sys_error) result
  val read_input : timeout_ms:int -> string
end
