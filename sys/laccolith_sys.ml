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

type workspace_handle = int

external raw_abi_version : unit -> int = "caml_laccolith_sys_abi_version"

external raw_capabilities :
  unit -> int * bool * bool * bool * bool * int * int
  = "caml_laccolith_sys_capabilities"

external raw_open_workspace :
  string -> int * int = "caml_laccolith_sys_open_workspace"

external raw_close_workspace : int -> int = "caml_laccolith_sys_close_workspace"

external raw_read_file_nofollow :
  int -> string -> int -> int * string
  = "caml_laccolith_sys_read_file_nofollow"

external raw_write_atomic_nofollow :
  int -> string -> string -> int
  = "caml_laccolith_sys_write_atomic_nofollow"

let decode_err = function
  | 1 -> Invalid_path
  | 2 -> Symlink_rejected
  | 3 -> Non_regular_file
  | 4 -> Not_found
  | 5 -> Permission_denied
  | 6 -> Too_large
  | 7 -> Io_error
  | 8 -> Out_of_memory
  | 9 -> Unavailable
  | _ -> Io_error

let error_to_string = function
  | Invalid_path -> "invalid_path"
  | Symlink_rejected -> "symlink_rejected"
  | Non_regular_file -> "non_regular_file"
  | Not_found -> "not_found"
  | Permission_denied -> "permission_denied"
  | Too_large -> "too_large"
  | Io_error -> "io_error"
  | Out_of_memory -> "out_of_memory"
  | Unavailable -> "unavailable"

let abi_version () = raw_abi_version ()

let capabilities () =
  let ( abi_version,
        has_openat_nofollow,
        has_pty,
        has_vt_mouse,
        is_tty,
        term_cols,
        term_rows ) =
    raw_capabilities ()
  in
  {
    abi_version;
    has_openat_nofollow;
    has_pty;
    has_vt_mouse;
    is_tty;
    term_cols;
    term_rows;
  }

let open_workspace root =
  let rc, dirfd = raw_open_workspace root in
  if rc = 0 then Ok dirfd else Error (decode_err rc)

let close_workspace dirfd =
  let rc = raw_close_workspace dirfd in
  if rc = 0 then Ok () else Error (decode_err rc)

let read_file_nofollow dirfd ~rel_path ~max_bytes =
  if max_bytes < 0 then Error Invalid_path
  else
    let rc, data = raw_read_file_nofollow dirfd rel_path max_bytes in
    if rc = 0 then Ok data else Error (decode_err rc)

let write_atomic_nofollow dirfd ~rel_path ~data =
  let rc = raw_write_atomic_nofollow dirfd rel_path data in
  if rc = 0 then Ok () else Error (decode_err rc)

module Proc = struct
  type outcome = {
    exit_code : int;
    timed_out : bool;
    truncated : bool;
    cleanup_observed : bool;
    stdout : string;
    stderr : string;
  }

  external raw_run :
    string ->
    string array ->
    int ->
    int ->
    int * int * bool * bool * bool * string * string
    = "caml_laccolith_sys_run_process"

  let run ~cwd ~argv ~timeout_ms ~max_output_bytes =
    if Array.length argv = 0 || max_output_bytes < 0 then Error Invalid_path
    else
      let ( rc,
            exit_code,
            timed_out,
            truncated,
            cleanup_observed,
            stdout,
            stderr ) =
        raw_run cwd argv timeout_ms max_output_bytes
      in
      if rc = 0 then
        Ok
          {
            exit_code;
            timed_out;
            truncated;
            cleanup_observed;
            stdout;
            stderr;
          }
      else Error (decode_err rc)
end

module Sqlite = struct
  type db

  external open_db : string -> db = "caml_laccolith_sqlite_open"
  external close_db : db -> unit = "caml_laccolith_sqlite_close"

  external raw_exec :
    db -> string -> string array -> unit = "caml_laccolith_sqlite_exec"

  external raw_query :
    db -> string -> string array -> string array list
    = "caml_laccolith_sqlite_query"

  let exec db ~sql ~params = raw_exec db sql params
  let query db ~sql ~params = List.rev (raw_query db sql params)
end

module Http = struct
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

  external raw_get :
    string -> string array -> int -> int * int * string * string
    = "caml_laccolith_http_get"

  external raw_post_stream :
    string ->
    string array ->
    string ->
    int ->
    (string -> bool) ->
    int * int * bool * string = "caml_laccolith_http_post_stream"

  let get ~url ~headers ~timeout_ms =
    let http_status, curl_code, body, error_message =
      raw_get url headers timeout_ms
    in
    { http_status; curl_code; body; error_message }

  let post_stream ~url ~headers ~body ~timeout_ms ~on_chunk =
    let http_status, curl_code, cancelled, error_message =
      raw_post_stream url headers body timeout_ms on_chunk
    in
    { http_status; curl_code; cancelled; error_message }
end

module Term = struct
  external raw_enter_raw : unit -> int = "caml_laccolith_term_enter_raw"
  external raw_leave_raw : unit -> int = "caml_laccolith_term_leave_raw"
  external raw_write_sync : string -> int = "caml_laccolith_term_write_sync"
  external raw_read_input : int -> string = "caml_laccolith_term_read_input"

  let enter_raw () =
    let rc = raw_enter_raw () in
    if rc = 0 then Ok () else Error (decode_err rc)

  let leave_raw () =
    let rc = raw_leave_raw () in
    if rc = 0 then Ok () else Error (decode_err rc)

  let write_sync data =
    let rc = raw_write_sync data in
    if rc = 0 then Ok () else Error (decode_err rc)

  let read_input ~timeout_ms = raw_read_input timeout_ms
end
