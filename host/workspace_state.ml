open Laccolith_core.Types

exception Unsafe_state of string

module Windows = Laccolith_sys.Windows

let require message = function
  | Ok value -> value
  | Error error -> raise (Unsafe_state (message ^ " (" ^ Laccolith_sys.error_to_string error ^ ")"))

let identity_sync root =
  let key =
    if Sys.win32 then
      "workspace-win32-v1\000" ^ require "cannot identify workspace" (Windows.identity root)
    else
      let root = Unix.realpath root in
      let stat = Unix.stat root in
      Printf.sprintf "workspace-v1\000%s\000%d:%d" root stat.st_dev stat.st_ino
  in
  Content_digest.to_hex (Content_digest.of_string key)

let identity root = Native_worker.run ~label:"workspace identity" (fun () -> identity_sync root)

let local_drive path =
  String.length path >= 3 &&
  (match path.[0] with 'A'..'Z' | 'a'..'z' -> true | _ -> false) &&
  path.[1] = ':' && (path.[2] = '/' || path.[2] = '\\')

let absolute var =
  match Sys.getenv_opt var with
  | Some path when (if Sys.win32 then local_drive path else not (Filename.is_relative path)) -> Some path
  | _ -> None

let windows_user_dir ~xdg ~subdir =
  let ( / ) = Filename.concat in
  match absolute xdg with
  | Some root -> Some (root / "laccolith")
  | None ->
      let local = match absolute "LOCALAPPDATA" with
        | Some _ as dir -> dir
        | None -> Option.map (fun home -> home / "AppData" / "Local") (absolute "USERPROFILE")
      in
      Option.map (fun dir -> dir / "Laccolith" / subdir) local

(* Compare directory identities, not Windows path spellings. An existing
   ancestor can have a different case, drive mapping or short DOS name. *)
let check_windows_location ~workspace_root path =
  if not (local_drive path) then raise (Unsafe_state "expected an absolute local drive path");
  let workspace = require "cannot identify workspace" (Windows.identity workspace_root) in
  let rec check dir =
    (match Windows.identity dir with
     | Ok id when id = workspace -> raise (Unsafe_state "keep user files outside the workspace")
     | Ok _ | Error Not_found -> ()
     | Error _ -> raise (Unsafe_state "cannot verify user directory"));
    let parent = Filename.dirname dir in
    if dir <> parent then check parent
  in
  check path

let rec mkdir dir =
  match Unix.lstat dir with
  | {st_kind = Unix.S_DIR; _} -> ()
  | _ -> raise (Unsafe_state "expected a state directory")
  | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
      mkdir (Filename.dirname dir);
      (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())

let private_dir dir =
  if Sys.win32 then require "unsafe state directory" (Windows.private_dir dir)
  else (
    mkdir dir;
    let st = Unix.lstat dir in
    if st.st_kind <> Unix.S_DIR || st.st_uid <> Unix.geteuid ()
       || st.st_perm land 0o077 <> 0 then
      raise (Unsafe_state "state directory must be private and owned by this user"));
  dir

let directory_sync ~workspace_root =
  let base =
    if Sys.win32 then (
      let parent = match windows_user_dir ~xdg:"XDG_STATE_HOME" ~subdir:"state" with
        | Some dir -> dir
        | None -> raise (Unsafe_state "no absolute Windows state directory") in
      check_windows_location ~workspace_root parent;
      private_dir parent)
    else (
      let root = match absolute "XDG_STATE_HOME", absolute "HOME" with
        | Some d, _ -> d
        | None, Some h -> Filename.concat h ".local/state"
        | _ -> raise (Unsafe_state "no absolute XDG_STATE_HOME or HOME")
      in
      let parent = private_dir (Filename.concat root "laccolith") in
      let base = Unix.realpath parent and workspace = Unix.realpath workspace_root in
      if base = workspace || String.starts_with ~prefix:(workspace ^ "/") base
         || workspace = "/" then
        raise (Unsafe_state "keep host state outside the workspace");
      base)
  in
  private_dir (Filename.concat base (identity_sync workspace_root))

let directory ~workspace_root =
  Native_worker.run ~label:"workspace state directory" (fun () -> directory_sync ~workspace_root)

let private_file_exists path =
  if Sys.win32 then
    match Windows.check_owner path ~is_dir:false with
    | Ok () -> true
    | Error Not_found -> false
    | Error _ -> raise (Unsafe_state "unsafe private file")
  else
    match Unix.lstat path with
    | {st_kind=Unix.S_REG; st_uid; st_nlink=1;_} when st_uid=Unix.geteuid () -> true
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> false
    | _ -> raise (Unsafe_state "unsafe private file")

let db_path ~workspace_root =
  Native_worker.run ~label:"journal location" @@ fun () ->
  let file = Filename.concat (directory_sync ~workspace_root) "journal.db" in
  List.iter (fun suffix ->
    try ignore (private_file_exists (file ^ suffix))
    with Unsafe_state _ -> raise (Unsafe_state "unsafe journal file"))
    [""; "-wal"; "-shm"; "-journal"];
  file

let fresh_session prefix =
  Native_worker.run ~label:"session identifier" @@ fun () ->
  let bytes =
    if Sys.win32 then require "system random generator unavailable" (Windows.random 32)
    else In_channel.with_open_bin "/dev/urandom" (fun ch -> really_input_string ch 32)
  in
  prefix ^ "-" ^ String.sub (Content_digest.to_hex (Content_digest.of_string bytes)) 0 32

let policy_files = Policy_snapshot.root_files
let is_policy_file = Policy_snapshot.is_policy

let snapshot ~workspace_root =
  try Native_worker.observe ~label:"instruction snapshot" (fun () ->
    let identity = identity_sync workspace_root in
    let files = Policy_snapshot.capture ~identity ~workspace_root in
    if identity <> identity_sync workspace_root then raise (Unsafe_state "workspace changed");
    files)
  with Policy_snapshot.Unavailable reason -> raise (Unsafe_state reason)

let policy_digest ~workspace_root = (snapshot ~workspace_root).digest

let trust_file ~workspace_root = Filename.concat (directory ~workspace_root) "trust"

let trust_record path =
  Native_worker.observe ~label:"trust record" @@ fun () ->
  let exists = try private_file_exists path
    with Unsafe_state _ -> raise (Unsafe_state "invalid trust record") in
  if not exists then None else
  let dir = require "trust directory unavailable" (Laccolith_sys.open_workspace (Filename.dirname path)) in
  Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace dir)) (fun () ->
    Some (require "invalid trust record" (Laccolith_sys.read_file_nofollow dir
      ~rel_path:(Filename.basename path) ~max_bytes:256)))

let approved_snapshot ~workspace_root =
  let path = trust_file ~workspace_root in
  match trust_record path with
  | None | Some "revoked\n" -> None
  | Some stored ->
      let snapshot = snapshot ~workspace_root in
      if trust_record path <> Some stored then None else
      (match String.split_on_char '\n' stored with
       | [d; nonce] when d = snapshot.digest && String.length nonce = 38 &&
           String.starts_with ~prefix:"trust-" nonce &&
           String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false)
             (String.sub nonce 6 32) -> Some (stored,snapshot)
       | _ -> None)

let trust_epoch ~workspace_root = Option.map fst (approved_snapshot ~workspace_root)
let instruction_set ~workspace_root =
  match approved_snapshot ~workspace_root with
  | None -> "withheld",[]
  | Some (_,snapshot) -> snapshot.instruction_digest,snapshot.instructions
let trusted ~workspace_root = Option.is_some (trust_epoch ~workspace_root)

let write_posix_trust_record path record =
  let tmp, oc = Filename.open_temp_file ~temp_dir:(Filename.dirname path) ~perms:0o600 "trust" ".tmp" in
  Fun.protect ~finally:(fun () ->
    close_out_noerr oc;
    try Unix.unlink tmp with Unix.Unix_error (Unix.ENOENT,_,_) -> ())
    (fun () ->
      output_string oc record;
      flush oc;
      Unix.fsync (Unix.descr_of_out_channel oc);
      close_out oc;
      Unix.rename tmp path)

let write_trust_record path record =
  Native_worker.run ~label:"write trust record" @@ fun () ->
  if not Sys.win32 then write_posix_trust_record path record
  else (
    let dir = require "cannot open trust directory"
        (Laccolith_sys.open_workspace (Filename.dirname path)) in
    Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace dir)) (fun () ->
      let install = if private_file_exists path then Laccolith_sys.write_atomic_nofollow
        else Laccolith_sys.create_atomic_nofollow in
      require "cannot install trust record" (install dir ~rel_path:(Filename.basename path) ~data:record)))

let open_lock path =
  if Sys.win32 then ignore (private_file_exists path);
  let fd = Unix.openfile path [O_CREAT; O_RDWR; O_CLOEXEC] 0o600 in
  try
    if Sys.win32 && not (private_file_exists path) then
      raise (Unsafe_state "private lock disappeared");
    fd
  with exn -> Unix.close fd; raise exn

(* OCaml maps lockf to LockFileEx on Windows. All writers acquire the first
   byte, including on a newly created empty file. *)
let lock_length = if Sys.win32 then 1 else 0

(* Only explicit CLI entry points use the first-launch default. Existing
   records, including revocations and stale grants, always take precedence. *)
let with_trust_writer path f =
  let fd = Native_worker.run ~label:"lock trust record" (fun () ->
    let fd = open_lock (path ^ ".lock") in
    let rec lock retries =
      try Unix.lockf fd F_TLOCK lock_length; fd
      with Unix.Unix_error ((EACCES | EAGAIN),_,_) ->
        if retries=0 then raise (Unsafe_state "trust record busy")
        else (Unix.sleepf 0.01; lock (retries-1)) in
    try lock 200 with exn -> Unix.close fd; raise exn) in
  Fun.protect ~finally:(fun () -> Native_worker.cleanup (fun () -> Unix.close fd)) f

let grant_record digest = digest ^ "\n" ^ fresh_session "trust"

let trust_on_launch ~workspace_root ~workspace_id =
  let path = trust_file ~workspace_root in
  with_trust_writer path (fun () ->
    match Native_worker.run (fun () -> Unix.lstat path) with
    | _ -> ()
    | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
        if identity workspace_root <> workspace_id then raise (Unsafe_state "workspace changed");
        let digest = policy_digest ~workspace_root in
        if identity workspace_root <> workspace_id then raise (Unsafe_state "workspace changed");
        write_trust_record path (grant_record digest))

let grant ~workspace_root ~digest =
  let path = trust_file ~workspace_root in
  with_trust_writer path (fun () ->
    if policy_digest ~workspace_root <> digest then raise (Unsafe_state "workspace policy changed");
    write_trust_record path (grant_record digest))

let revoke ~workspace_root =
  let path = trust_file ~workspace_root in
  with_trust_writer path (fun () -> write_trust_record path "revoked\n")
