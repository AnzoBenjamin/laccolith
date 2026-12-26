open Laccolith_core.Types

exception Unsafe_state of string

let identity root =
  let root = Unix.realpath root in
  let stat = Unix.stat root in
  Content_digest.of_string
    (Printf.sprintf "workspace-v1\000%s\000%d:%d" root stat.st_dev stat.st_ino)
  |> Content_digest.to_hex

let absolute var =
  match Sys.getenv_opt var with
  | Some path when not (Filename.is_relative path) -> Some path
  | _ -> None

let rec mkdir dir =
  match Unix.lstat dir with
  | {st_kind = Unix.S_DIR; _} -> ()
  | _ -> raise (Unsafe_state "expected a state directory")
  | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
      mkdir (Filename.dirname dir);
      (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())

let private_dir dir =
  mkdir dir;
  let st = Unix.lstat dir in
  if st.st_kind <> Unix.S_DIR || st.st_uid <> Unix.geteuid ()
     || st.st_perm land 0o077 <> 0 then
    raise (Unsafe_state "state directory must be private and owned by this user");
  dir

let directory ~workspace_root =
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
  private_dir (Filename.concat base (identity workspace_root))

let db_path ~workspace_root =
  let file = Filename.concat (directory ~workspace_root) "journal.db" in
  List.iter (fun suffix ->
    match Unix.lstat (file ^ suffix) with
    | { st_kind = Unix.S_REG; st_uid; st_nlink = 1; _ } when st_uid = Unix.geteuid () -> ()
    | _ -> raise (Unsafe_state "unsafe journal file")
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ())
    [""; "-wal"; "-shm"; "-journal"];
  file

let fresh_session prefix =
  let bytes = In_channel.with_open_bin "/dev/urandom" (fun ch -> really_input_string ch 32) in
  prefix ^ "-" ^ String.sub (Content_digest.to_hex (Content_digest.of_string bytes)) 0 32

let policy_files = ["laccolith.toml";"AGENTS.md";"CLAUDE.md";".laccolith/AGENTS.md"]

let policy_digest ~workspace_root =
  let ws = match Laccolith_sys.open_workspace workspace_root with
    | Error _ -> raise (Unsafe_state "unavailable workspace")
    | Ok ws -> ws in
  Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws))
    (fun () ->
      let digest rel_path =
        match Laccolith_sys.read_file_nofollow ws ~rel_path ~max_bytes:65536 with
        | Ok data -> Content_digest.to_hex (Content_digest.of_string data)
        | Error Not_found -> "missing"
        | Error _ -> raise (Unsafe_state ("cannot pin " ^ rel_path)) in
      Content_digest.of_string (String.concat ":" (identity workspace_root :: List.map digest policy_files))
      |> Content_digest.to_hex)

let trust_file ~workspace_root = Filename.concat (directory ~workspace_root) "trust"

let trust_epoch ~workspace_root =
  let path = trust_file ~workspace_root in
  match Unix.lstat path with
  | {st_kind=Unix.S_REG; st_uid; st_nlink=1;_} when st_uid=Unix.geteuid () ->
      let stored = In_channel.with_open_bin path In_channel.input_all in
      if stored = "revoked\n" then None else
      let digest = policy_digest ~workspace_root in
      (match String.split_on_char '\n' stored with
       | [d; nonce] when d = digest && String.length nonce = 38 &&
           String.starts_with ~prefix:"trust-" nonce &&
           String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false)
             (String.sub nonce 6 32) -> Some stored
       | _ -> None)
  | exception Unix.Unix_error (Unix.ENOENT,_,_) -> None
  | _ -> raise (Unsafe_state "invalid trust record")

let trusted ~workspace_root = Option.is_some (trust_epoch ~workspace_root)

let write_trust_record path record =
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

(* Only explicit CLI entry points use the first-launch default. Existing
   records, including revocations and stale grants, always take precedence. *)
let with_trust_writer path f =
  let fd = Unix.openfile (path ^ ".lock") [O_CREAT; O_RDWR; O_CLOEXEC] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    Unix.lockf fd F_LOCK 0;
    f ())

let grant_record digest = digest ^ "\n" ^ fresh_session "trust"

let trust_on_launch ~workspace_root ~workspace_id =
  let path = trust_file ~workspace_root in
  with_trust_writer path (fun () ->
    match Unix.lstat path with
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
