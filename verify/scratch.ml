(* Never recursively clean an untrusted command's replacement for our root.
   Holding the original directory open also prevents immediate inode reuse. *)
type t = { path : string; dev : int; ino : int }

let owned dir =
  match Unix.lstat dir.path with
  | st -> st.st_kind = Unix.S_DIR && st.st_dev = dir.dev && st.st_ino = dir.ino
  | exception Unix.Unix_error _ -> false

let cleanup dir =
  let rec remove path depth =
    let st = Unix.lstat path in
    if depth > 128 || st.st_dev <> dir.dev then false
    else if st.st_kind <> Unix.S_DIR then (Unix.unlink path; true)
    else if Array.for_all (fun name -> remove (Filename.concat path name) (depth+1))
              (Sys.readdir path) then (Unix.rmdir path; true)
    else false
  in
  try owned dir && remove dir.path 0
  with Unix.Unix_error _ | Sys_error _ -> false

let with_directory prefix ~cleanup_failed f =
  let path = Filename.temp_dir ~perms:0o700 prefix "" |> Unix.realpath in
  let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  let cleaned = ref false in
  let result = Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    let st = Unix.fstat fd in
    let dir = {path; dev=st.st_dev; ino=st.st_ino} in
    Fun.protect ~finally:(fun () -> cleaned := cleanup dir) (fun () -> f dir)) in
  if !cleaned then result else cleanup_failed result
