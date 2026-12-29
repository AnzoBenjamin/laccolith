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

let with_directory ?(worker=Laccolith_sys.inline) prefix ~cleanup_failed f =
  let dir,fd = worker.run (fun () ->
    let path = Filename.temp_dir ~perms:0o700 prefix "" |> Unix.realpath in
    let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
    try
      let st = Unix.fstat fd in
      {path; dev=st.st_dev; ino=st.st_ino}, fd
    with exn -> Unix.close fd; raise exn) in
  let cleaned = ref false in
  let finish () = worker.cleanup (fun () ->
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> cleaned := cleanup dir)) in
  let result = Fun.protect ~finally:finish (fun () -> f dir) in
  if !cleaned then result else cleanup_failed result
