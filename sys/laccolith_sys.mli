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
  | Durability_uncertain  (** The name changed before a directory sync failed. *)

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

(** Recheck durability of an already observed namespace change. The
    leaf may be absent. A sync never authorizes a mutation. *)
val sync_parent : workspace_handle -> rel_path:string -> (unit, sys_error) result

val close_workspace : workspace_handle -> (unit, sys_error) result

val read_file_nofollow :
  workspace_handle ->
  rel_path:string ->
  max_bytes:int ->
  (string, sys_error) result

(** Ordinary permission bits from the same descriptor as the file content. *)
val read_file_with_mode_nofollow :
  workspace_handle -> rel_path:string -> max_bytes:int -> (string * int, sys_error) result

(** Restore exact ordinary permissions (0o000..0o777), without replacing a file. *)
val create_atomic_with_mode_nofollow :
  workspace_handle -> rel_path:string -> data:string -> mode:int -> (unit, sys_error) result

(** Atomic no-replace rename. Unavailable on cross-device moves. *)
val move_nofollow :
  workspace_handle -> src_rel:string -> dst_rel:string -> (unit, sys_error) result

type workspace_lock

(** Joined native calls. [cleanup] must finish even on a cancelled owner.
    Only acquisition and release run there. The body always runs on the caller. *)
type worker = { run : 'a. (unit -> 'a) -> 'a; cleanup : (unit -> unit) -> unit }
val inline : worker
val with_install_lock : ?worker:worker -> workspace_handle -> unavailable:'a -> (workspace_lock -> 'a) -> 'a
val with_workspace_lock : ?worker:worker -> workspace_handle -> unavailable:'a -> (unit -> 'a) -> 'a
val unlink_nofollow : workspace_handle -> rel_path:string -> (unit, sys_error) result

val write_atomic_nofollow :
  workspace_handle ->
  rel_path:string ->
  data:string ->
  (unit, sys_error) result

(** Ordinary mode of the new file observed on its descriptor before rename. *)
val create_observed_nofollow :
  workspace_handle -> rel_path:string -> data:string -> (int, sys_error) result

val create_atomic_nofollow :
  workspace_handle ->
  rel_path:string ->
  data:string ->
  (unit, sys_error) result

(** Windows storage primitives. Other operating systems return Unavailable. *)
module Windows : sig
  val private_dir : string -> (unit, sys_error) result
  val check_owner : string -> is_dir:bool -> (unit, sys_error) result
  val identity : string -> (string, sys_error) result
  val random : int -> (string, sys_error) result
end

module Proc : sig
  type launch = Executed | Setup_failed | Exec_failed | Missing | Unknown
  val launch_name : launch -> string
  val launch_of_name : string -> launch option
  type outcome = {
    launch : launch;
    exit_code : int;
    timed_out : bool;
    truncated : bool;
    stdout_omitted : int;
    stderr_omitted : int;
    capture_error : bool;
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

  (** Returns the observed outcome and whether a local poll requested a stop.
      Check [cleanup_observed] independently before assuming the child is gone. *)
  val run_cancellable :
    should_cancel:(unit -> bool) -> cwd:string -> argv:string array ->
    timeout_ms:int -> max_output_bytes:int -> (outcome * bool, sys_error) result

  (** Linux only. Mount the embedded relay read-only inside the sandbox and
      run the wrapper with the relay preceding the exact checker argv. The
      one-use report pipe is independent of the checker's output and exit. *)
  val relay_image : string option
  val run_relay :
    should_cancel:(unit -> bool) -> cwd:string -> argv:string array ->
    timeout_ms:int -> max_output_bytes:int -> (outcome * bool, sys_error) result

  val run_pty_cancellable :
    should_cancel:(unit -> bool) -> cwd:string -> argv:string array ->
    timeout_ms:int -> max_output_bytes:int -> (outcome * bool, sys_error) result

  (** Trusted installer only. The child retains the directory lock across exec. *)
  val run_installer : workspace_lock -> cwd:string -> argv:string array ->
    timeout_ms:int -> max_output_bytes:int -> (outcome, sys_error) result

  val environment : unit -> string array
  val executable : string -> string

  (** Resolve the program before adding a sandbox wrapper. A lookup failure
      has no child. A successful lookup does not prove a later exec. *)
  val preflight : cwd:string -> string -> (string,outcome) result

  val run_pty :
    cwd:string ->
    argv:string array ->
    timeout_ms:int ->
    max_output_bytes:int ->
    (outcome, sys_error) result
end

module Sqlite : sig
  type db
  type value = Null | Text of string | Blob of string | Integer of int64 | Real of float

  val open_db : string -> db
  val close_db : db -> unit

  (** Request WAL and fail if the effective journal mode remains different.
      File databases already require this when opened. *)
  val require_wal : db -> unit

  (** Reuses one statement within this call. The owner supplies the surrounding
      transaction when the batch must commit or roll back together. *)
  val exec_many : db -> sql:string -> rows:value array array -> unit
  val exec_typed : db -> sql:string -> params:value array -> unit
  val query_typed : db -> sql:string -> params:value array -> value array list

  (** Compatibility interface. Results use SQLite text conversion, including
      the historical empty string for NULL. *)
  val exec : db -> sql:string -> params:string array -> unit
  val query : db -> sql:string -> params:string array -> string array list
end

module Http : sig
  type stream_result = {
    http_status : int;
    content_type : string option;
    http_version : string option;
    curl_code : int;
    cancelled : bool;
    error_message : string;
  }

  type get_result = {
    http_status : int;
    content_type : string option;
    http_version : string option;
    curl_code : int;
    body : string;
    error_message : string;
  }

  val get :
    url:string ->
    headers:string array ->
    timeout_ms:int ->
    get_result

  val get_cancellable :
    should_cancel:(unit -> bool) -> url:string -> headers:string array ->
    timeout_ms:int -> get_result * bool

  (** The callback receives response metadata before any body is decoded.
      The normalized media type excludes parameters and is absent on error. *)
  val post_observed : should_cancel:(unit -> bool) -> url:string -> headers:string array ->
    body:string -> timeout_ms:int -> on_chunk:(status:int -> content_type:string option -> string -> bool) -> stream_result

  val post_stream :
    url:string ->
    headers:string array ->
    body:string ->
    timeout_ms:int ->
    on_chunk:(string -> bool) ->
    stream_result

  (** Poll for cancellation even while waiting for response headers or data. *)
  val post_stream_cancellable :
    should_cancel:(unit -> bool) -> url:string -> headers:string array ->
    body:string -> timeout_ms:int -> on_chunk:(string -> bool) -> stream_result
end

module Term : sig
  val size : unit -> int * int
  val enter_raw : unit -> (unit, sys_error) result
  val leave_raw : unit -> (unit, sys_error) result
  val write_sync : string -> (unit, sys_error) result

  (** A timeout or interrupted poll yields [Ok ""]. A hung-up terminal is
      unavailable and must not keep the input loop spinning. *)
  val read_input : timeout_ms:int -> (string, sys_error) result
end

type entry_kind = Other | Directory | Regular | Executable
val mkdirs_nofollow : workspace_handle -> rel_path:string -> (unit, sys_error) result
val list_nofollow : workspace_handle -> rel_path:string -> ((string * entry_kind) list, sys_error) result
