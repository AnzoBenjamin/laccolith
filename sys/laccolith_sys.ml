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
  | Durability_uncertain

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
  int -> string -> int -> int * string * int
  = "caml_laccolith_sys_read_file_nofollow"

external raw_move_nofollow : int -> string -> string -> int
  = "caml_laccolith_sys_move_nofollow"

external raw_create_atomic_mode : int -> string -> string -> int -> int
  = "caml_laccolith_sys_create_atomic_mode"

external raw_write_atomic_nofollow :
  int -> string -> string -> int
  = "caml_laccolith_sys_write_atomic_nofollow"

external raw_create_atomic_nofollow :
  int -> string -> string -> int * int
  = "caml_laccolith_sys_create_atomic_nofollow"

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
  | 10 -> Durability_uncertain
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
  | Durability_uncertain -> "change visible, directory sync unconfirmed"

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
  if String.contains root '\000' then Error Invalid_path
  else
    let rc, dirfd = raw_open_workspace root in
    if rc = 0 then Ok dirfd else Error (decode_err rc)

let close_workspace dirfd =
  let rc = raw_close_workspace dirfd in
  if rc = 0 then Ok () else Error (decode_err rc)

let read_file_with_mode_nofollow dirfd ~rel_path ~max_bytes =
  if max_bytes < 0 || String.contains rel_path '\000' then Error Invalid_path
  else
    let rc, data, mode = raw_read_file_nofollow dirfd rel_path max_bytes in
    if rc = 0 then Ok (data, mode) else Error (decode_err rc)

let read_file_nofollow dirfd ~rel_path ~max_bytes =
  Result.map fst (read_file_with_mode_nofollow dirfd ~rel_path ~max_bytes)

external raw_sync_parent : workspace_handle -> string -> int = "caml_laccolith_sys_sync_parent"
let sync_parent dirfd ~rel_path =
  if String.contains rel_path '\000' then Error Invalid_path
  else match raw_sync_parent dirfd rel_path with
    | 0 -> Ok ()
    | code -> Error (decode_err code)

let move_nofollow dirfd ~src_rel ~dst_rel =
  if String.contains src_rel '\000' || String.contains dst_rel '\000' then Error Invalid_path
  else
    let rc = raw_move_nofollow dirfd src_rel dst_rel in
    if rc = 0 then Ok () else Error (decode_err rc)

let create_atomic_with_mode_nofollow dirfd ~rel_path ~data ~mode =
  if mode < 0 || mode > 0o777 || String.contains rel_path '\000' then Error Invalid_path
  else
    let rc = raw_create_atomic_mode dirfd rel_path data mode in
    if rc = 0 then Ok () else Error (decode_err rc)

external raw_try_lock : int -> int = "caml_laccolith_sys_try_lock"
external raw_unlink : int -> string -> int = "caml_laccolith_sys_unlink_nofollow"

type workspace_lock = int option ref

type worker = { run : 'a. (unit -> 'a) -> 'a; cleanup : (unit -> unit) -> unit }
let inline = {run=(fun f -> f ()); cleanup=(fun f -> f ())}

let with_install_lock ?(worker=inline) dirfd ~unavailable f =
  let lock = worker.run (fun () -> raw_try_lock dirfd) in
  if lock < 0 then unavailable else
  let live = ref (Some lock) in
  Fun.protect ~finally:(fun () ->
    live := None;
    worker.cleanup (fun () -> ignore (raw_close_workspace lock))) (fun () -> f live)

let with_workspace_lock ?worker dirfd ~unavailable f =
  with_install_lock ?worker dirfd ~unavailable (fun _ -> f ())

let mutate_path rel_path run =
  if String.contains rel_path '\000' then Error Invalid_path
  else match run () with 0 -> Ok () | rc -> Error (decode_err rc)

module Windows = struct
  external raw_private_dir : string -> int = "caml_laccolith_win_private_dir"
  external raw_check_owner : string -> bool -> int = "caml_laccolith_win_check_owner"
  external raw_identity : string -> int * string = "caml_laccolith_win_identity"
  external raw_random : bytes -> int = "caml_laccolith_win_random"

  let private_dir path = mutate_path path (fun () -> raw_private_dir path)
  let check_owner path ~is_dir = mutate_path path (fun () -> raw_check_owner path is_dir)
  let identity path =
    if String.contains path '\000' then Error Invalid_path
    else match raw_identity path with
      | 0, id -> Ok id
      | code, _ -> Error (decode_err code)
  let random n =
    if n < 1 || n > 65536 then Error Invalid_path else
    let data = Bytes.create n in
    match raw_random data with
    | 0 -> Ok (Bytes.unsafe_to_string data)
    | code -> Error (decode_err code)
end

let unlink_nofollow dirfd ~rel_path =
  mutate_path rel_path (fun () -> raw_unlink dirfd rel_path)

let write_atomic_nofollow dirfd ~rel_path ~data =
  mutate_path rel_path (fun () -> raw_write_atomic_nofollow dirfd rel_path data)

let create_observed_nofollow dirfd ~rel_path ~data =
  if String.contains rel_path '\000' then Error Invalid_path
  else match raw_create_atomic_nofollow dirfd rel_path data with
    | 0, mode -> Ok mode
    | rc, _ -> Error (decode_err rc)

let create_atomic_nofollow dirfd ~rel_path ~data =
  Result.map ignore (create_observed_nofollow dirfd ~rel_path ~data)

module Proc = struct
  type launch = Executed | Setup_failed | Exec_failed | Missing | Unknown
  let launch_name = function
    | Executed -> "executed" | Setup_failed -> "setup_failed" | Exec_failed -> "exec_failed"
    | Missing -> "missing" | Unknown -> "unknown"
  let launch_of_name name =
    List.find_opt (fun launch -> launch_name launch = name)
      [Executed; Setup_failed; Exec_failed; Missing; Unknown]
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

  external raw_run :
    string ->
    string array ->
    int ->
    int ->
    (bool * string array * int * (unit -> bool) option * Unix.file_descr option) ->
    int * int * bool * bool * bool * string * string * bool * int * int * int * bool
    = "caml_laccolith_sys_run_process"

  let separator = if Sys.win32 then ';' else ':'

  let search_path () =
    Option.value ~default:(if Sys.win32 then "" else "/usr/bin:/bin") (Sys.getenv_opt "PATH")
    |> String.split_on_char separator
    |> List.filter (fun p -> not (Filename.is_relative p) &&
       (not Sys.win32 || (String.length p >= 3 && p.[1] = ':' && List.mem p.[2] ['\\';'/'])))

  let system_path name =
    (* Remember a refused candidate, but allow a later executable to win. *)
    let rec search reason = function
      | [] -> Error reason
      | dir :: rest ->
          let path = Filename.concat dir name in
          let candidate =
            try
              if not Sys.win32 then Unix.access path [Unix.X_OK];
              if (Unix.stat path).st_kind = Unix.S_REG then Ok path else Error Exec_failed
            with
            | Unix.Unix_error ((ENOENT | ENOTDIR),_,_) -> Error reason
            | Unix.Unix_error _ -> Error Exec_failed in
          match candidate with Ok _ -> candidate | Error reason -> search reason rest in
    search Missing (search_path ())

  let resolve ~cwd name =
    if Sys.win32 then (
      let name = if Filename.extension name = "" then name ^ ".exe" else name in
      if String.lowercase_ascii (Filename.extension name) <> ".exe" then Error Exec_failed
      else if not (Filename.is_relative name) then Ok name
      else if String.contains name '/' || String.contains name '\\'
        then Ok (Filename.concat cwd name)
      else system_path name)
    else if String.contains name '/' then Ok name else system_path name

  let executable name =
    resolve ~cwd:(Sys.getcwd ()) name
    |> Result.value ~default:(if Sys.win32 then "" else "/dev/null/unavailable")

  let launch_failure launch =
    let exit_code,stderr = match launch with
      | Missing -> 127,"Executable not found"
      | Exec_failed -> 126,"Executable unavailable"
      | _ -> invalid_arg "expected a program lookup failure" in
    {launch;exit_code;stderr;timed_out=false;truncated=false;stdout_omitted=0;
     stderr_omitted=0;capture_error=false;cleanup_observed=true;stdout=""}

  let preflight ~cwd name =
    match resolve ~cwd name with
    | Error reason -> Error (launch_failure reason)
    | Ok program ->
        let path = if Filename.is_relative program then Filename.concat cwd program else program in
        try
          Unix.access path [Unix.X_OK];
          if (Unix.stat path).st_kind=Unix.S_REG then Ok program else Error (launch_failure Exec_failed)
        with
        | Unix.Unix_error ((ENOENT|ENOTDIR),_,_) -> Error (launch_failure Missing)
        | Unix.Unix_error _ -> Error (launch_failure Exec_failed)

  let environment () =
    let windows_base =
      if Sys.win32 then
        ["SystemRoot";"WINDIR";"TEMP";"TMP"] |> List.filter_map (fun key ->
          Option.map (fun value -> key ^ "=" ^ value) (Sys.getenv_opt key))
      else [] in
    Array.of_list (["PATH=" ^ String.concat (String.make 1 separator) (search_path ()); "LANG=C";
      "CI=1"; "NO_COLOR=1"; "GIT_PAGER=cat"; "GIT_TERMINAL_PROMPT=0"; "TERM=dumb"] @ windows_base)

  let run_mode ?report lock_fd pty should_cancel ~cwd ~argv ~timeout_ms ~max_output_bytes =
    if Array.length argv = 0 || max_output_bytes < 0 || timeout_ms <= 0 || timeout_ms > 0x7fffffff
       || String.contains cwd '\000' || Array.exists (fun s -> String.contains s '\000') argv
    then Error Invalid_path
    else
      match resolve ~cwd argv.(0) with
      | Error reason -> Ok (launch_failure reason,false)
      | Ok program ->
      let argv = Array.copy argv in
      argv.(0) <- program;
      let env = environment () in
      let rc, exit_code, timed_out, truncated, cleanup_observed, stdout, stderr, cancelled, launch,
          stdout_omitted, stderr_omitted, capture_error =
        raw_run cwd argv timeout_ms max_output_bytes (pty, env, lock_fd, should_cancel, report)
      in
      if rc = 0 then
        let launch = match launch with
          | 1 -> Executed | 2 -> Setup_failed | 3 -> Exec_failed | 4 -> Missing | _ -> Unknown in
        Ok ({launch; exit_code; timed_out; truncated; cleanup_observed; stdout; stderr;
             stdout_omitted; stderr_omitted; capture_error}, cancelled)
      else Error (decode_err rc)

  let run_cancellable ~should_cancel = run_mode (-1) false (Some should_cancel)

  let relay_image = Relay_image.contents

  (* The outer status pipe only observes the wrapper. A dedicated descriptor
     survives that exec but closes when the relay execs the checker. Read it
     after joining the wrapper, without ever waiting for a leaked writer. *)
  let run_relay ~should_cancel ~cwd ~argv ~timeout_ms ~max_output_bytes =
    if Option.is_none relay_image then Error Unavailable else
    match Unix.pipe ~cloexec:true () with
    | exception Unix.Unix_error _ -> Error Unavailable
    | reader,writer ->
      Fun.protect ~finally:(fun () -> Unix.close reader) @@ fun () ->
      let result = Fun.protect ~finally:(fun () -> Unix.close writer) (fun () ->
        run_mode ~report:writer (-1) false (Some should_cancel) ~cwd ~argv ~timeout_ms ~max_output_bytes) in
      match result with
      | Ok (({launch=Executed; _} as out),false) ->
          let launch =
            try
              Unix.set_nonblock reader;
              let bytes = Bytes.create 3 in
              let rec read n =
                if n=3 then Unknown else match Unix.read reader bytes n (3-n) with
                | 0 -> (match Bytes.sub_string bytes 0 n with
                    | "R" -> Executed | "RM" -> Missing | "RE" -> Exec_failed
                    | "" -> Setup_failed | _ -> Unknown)
                | count -> read (n+count) in
              read 0
            with Unix.Unix_error _ -> Unknown in
          Ok ({out with launch},false)
      | _ -> result

  let run_pty_cancellable ~should_cancel = run_mode (-1) true (Some should_cancel)
  let run_uninterrupted fd pty ~cwd ~argv ~timeout_ms ~max_output_bytes =
    Result.map fst (run_mode fd pty None ~cwd ~argv ~timeout_ms ~max_output_bytes)
  let run = run_uninterrupted (-1) false
  let run_pty = run_uninterrupted (-1) true
  let run_installer lock ~cwd ~argv ~timeout_ms ~max_output_bytes =
    match !lock with
    | None -> Error Unavailable
    | Some fd -> run_uninterrupted fd false ~cwd ~argv ~timeout_ms ~max_output_bytes
end

module Sqlite = struct
  type db
  type value = Null | Text of string | Blob of string | Integer of int64 | Real of float

  external raw_open : string -> db = "caml_laccolith_sqlite_open"
  external close_db : db -> unit = "caml_laccolith_sqlite_close"

  external raw_exec_many : db -> string -> value array array -> unit
    = "caml_laccolith_sqlite_exec_many"
  external raw_query : db -> string -> value array -> string array list
    = "caml_laccolith_sqlite_query"
  external raw_query_typed : db -> string -> value array -> value array list
    = "caml_laccolith_sqlite_query_typed"

  let statement sql =
    if String.contains sql '\000' then invalid_arg "invalid SQLite statement";
    sql

  let exec_many db ~sql ~rows = raw_exec_many db (statement sql) rows
  let exec_typed db ~sql ~params = exec_many db ~sql ~rows:[|params|]
  let query_typed db ~sql ~params = List.rev (raw_query_typed db (statement sql) params)
  let text params = Array.map (fun s -> Text s) params
  let exec db ~sql ~params = exec_typed db ~sql ~params:(text params)
  let query db ~sql ~params = List.rev (raw_query db (statement sql) (text params))

  let require db name allowed =
    match query db ~sql:("PRAGMA " ^ name) ~params:[||] with
    | [[|actual|]] when List.mem (String.lowercase_ascii actual) allowed -> ()
    | _ -> failwith ("SQLite setting unavailable: " ^ name)

  (* A successful PRAGMA can return the previous journal mode. *)
  let require_wal db =
    exec db ~sql:"PRAGMA journal_mode=WAL" ~params:[||];
    require db "journal_mode" ["wal"]

  let configure db path =
    let set setting = exec db ~sql:("PRAGMA " ^ setting) ~params:[||] in
    set "busy_timeout=5000";
    require db "busy_timeout" ["5000"];
    (match path with
     | ":memory:" -> require db "journal_mode" ["memory"]
     | "" -> require db "journal_mode" ["delete"; "memory"]
     | _ -> require_wal db);
    set "synchronous=FULL";
    require db "synchronous" ["2"];
    set "foreign_keys=ON";
    require db "foreign_keys" ["1"];
    set "secure_delete=ON";
    require db "secure_delete" ["1"]

  let open_db path =
    if String.contains path '\000' then invalid_arg "invalid SQLite path";
    let db = raw_open path in
    match configure db path with
    | () -> db
    | exception exn -> close_db db; raise exn
end

module Http = struct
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

  external raw_get :
    string -> string array -> int -> (unit -> bool) -> int * int * string * string * bool * string * string
    = "caml_laccolith_http_get"

  external raw_post_stream :
    string ->
    string array ->
    string ->
    int ->
    ((int -> string -> string -> bool) * (unit -> bool)) ->
    int * int * bool * string * string * string = "caml_laccolith_http_post_stream"

  let check_lines url headers =
    let invalid line = String.exists (function '\000' | '\r' | '\n' -> true | _ -> false) line in
    if invalid url || Array.exists invalid headers then invalid_arg "invalid HTTP URL or header"

  let nonempty = function "" -> None | value -> Some value
  let media_type raw =
    let base = match String.index_opt raw ';' with
      | None -> raw | Some n -> String.sub raw 0 n in
    let base = String.trim base |> String.lowercase_ascii in
    if String.for_all (function 'a'..'z' | '0'..'9' | '-' | '+' | '.' | '/' -> true | _ -> false) base
    then nonempty base else None

  let get_cancellable ~should_cancel ~url ~headers ~timeout_ms =
    check_lines url headers;
    let http_status, curl_code, body, error_message, cancelled, media, version =
      raw_get url headers timeout_ms should_cancel
    in
    { http_status; curl_code; body; error_message; content_type=media_type media; http_version=nonempty version }, cancelled

  let get ~url ~headers ~timeout_ms =
    fst (get_cancellable ~should_cancel:(fun () -> false) ~url ~headers ~timeout_ms)

  let post_observed ~should_cancel ~url ~headers ~body ~timeout_ms ~on_chunk =
    check_lines url headers;
    let deliver status media chunk = on_chunk ~status ~content_type:(media_type media) chunk in
    let http_status, curl_code, cancelled, error_message, media, version =
      raw_post_stream url headers body timeout_ms (deliver, should_cancel)
    in
    { http_status; curl_code; cancelled; error_message; content_type=media_type media; http_version=nonempty version }

  let post_stream_cancellable ~should_cancel ~url ~headers ~body ~timeout_ms ~on_chunk =
    post_observed ~should_cancel ~url ~headers ~body ~timeout_ms ~on_chunk:(fun ~status:_ ~content_type:_ -> on_chunk)

  let post_stream = post_stream_cancellable ~should_cancel:(fun () -> false)
end

module Term = struct
  external size : unit -> int * int = "caml_laccolith_sys_term_size"
  external raw_enter_raw : unit -> int = "caml_laccolith_term_enter_raw"
  external raw_leave_raw : unit -> int = "caml_laccolith_term_leave_raw"
  external raw_write_sync : string -> int = "caml_laccolith_term_write_sync"
  external raw_read_input : int -> int * string = "caml_laccolith_term_read_input"

  let enter_raw () =
    let rc = raw_enter_raw () in
    if rc = 0 then Ok () else Error (decode_err rc)

  let leave_raw () =
    let rc = raw_leave_raw () in
    if rc = 0 then Ok () else Error (decode_err rc)

  let write_sync data =
    let rc = raw_write_sync data in
    if rc = 0 then Ok () else Error (decode_err rc)

  let read_input ~timeout_ms =
    if timeout_ms < 0 || timeout_ms > 0x7fffffff then Error Invalid_path else
    match raw_read_input timeout_ms with
    | 0, bytes -> Ok bytes
    | code, _ -> Error (decode_err code)
end

type entry_kind = Other | Directory | Regular | Executable
external directory : workspace_handle -> string -> bool -> int * (string * int) list
  = "caml_laccolith_sys_directory"

let mkdirs_nofollow ws ~rel_path =
  match directory ws rel_path true with
  | 0, _ -> Ok ()
  | rc, _ -> Error (decode_err rc)

let list_nofollow ws ~rel_path =
  match directory ws rel_path false with
  | 0, entries ->
      let kind = function 1 -> Directory | 2 -> Regular | 3 -> Executable | _ -> Other in
      Ok (List.map (fun (name,k) -> name, kind k) entries |> List.sort compare)
  | rc, _ -> Error (decode_err rc)
