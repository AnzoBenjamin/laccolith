(* A session writer owns an advisory lock for its entire live lifetime, not
   only while committing SQLite rows. Readers (inspect/replay) take no lock.
   Keep the file in private host storage and never unlink a live lock inode. *)
open Laccolith_host
module Store = Laccolith_store

exception Busy of string

type t = {
  mutable ctx : Workspace_tools.host_ctx;
  mutable lock : Unix.file_descr;
}

let lock_path ~workspace_root ~session_id =
  let module Digest = Laccolith_core.Types.Content_digest in
  let name = Digest.to_hex (Digest.of_string session_id) ^ ".lock" in
  Filename.concat (Workspace_state.directory ~workspace_root) name

(* Only called by the standalone listing, which owns no session locks. On
   POSIX closing another descriptor for the same file releases our own lock. *)
let ownership ~workspace_root ~session_id =
  let path = lock_path ~workspace_root ~session_id in
  Native_worker.run ~label:"session ownership" @@ fun () ->
  try
    let fd = Unix.openfile path [O_RDONLY; O_CLOEXEC] 0 in
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      try Unix.lockf fd F_TEST Workspace_state.lock_length; "unowned" with
      | Unix.Unix_error ((EACCES | EAGAIN),_,_) -> "owned")
  with Unix.Unix_error _ -> "ownership unknown"

let acquire ~workspace_root ~session_id =
  let path = lock_path ~workspace_root ~session_id in
  Native_worker.run ~label:"acquire session" @@ fun () ->
  let fd = Workspace_state.open_lock path in
  try
    Unix.lockf fd F_TLOCK Workspace_state.lock_length;
    fd
  with exn ->
    Unix.close fd;
    (match exn with
     | Unix.Unix_error ((EACCES | EAGAIN), _, _) -> raise (Busy session_id)
     | _ -> raise exn)

let release fd = Native_worker.cleanup (fun () -> Unix.close fd)
let close_workspace handle = Native_worker.cleanup (fun () -> ignore (Laccolith_sys.close_workspace handle))

let open_session ~workspace_root ~session_id =
  let id = Workspace_state.identity workspace_root in
  let ws_handle = match Native_worker.run ~label:"open workspace" (fun () ->
    Laccolith_sys.open_workspace workspace_root) with
    | Ok handle -> handle
    | Error e -> raise (Workspace_state.Unsafe_state (Laccolith_sys.error_to_string e)) in
  try
    let lock = acquire ~workspace_root ~session_id in
    try
      let db_path = Workspace_state.db_path ~workspace_root in
      if Workspace_state.identity workspace_root <> id then
        raise (Workspace_state.Unsafe_state "workspace identity changed");
      let store = Store.open_store ~db_path in
      try
        Store.create_session store ~session_id ~workspace_root;
        let ctx : Workspace_tools.host_ctx = {
          workspace_id = Laccolith_core.Types.Id.workspace id;
          workspace_root; ws_handle; store; session_id; generation = 0
        } in
        {ctx; lock}
      with exn -> Store.close_store store; raise exn
    with exn -> release lock; raise exn
  with exn -> close_workspace ws_handle; raise exn

let close owner =
  Fun.protect ~finally:(fun () -> release owner.lock) (fun () ->
    close_workspace owner.ctx.ws_handle;
    Store.close_store owner.ctx.store)

let fork owner =
  let ctx = owner.ctx in
  let workspace_root = ctx.workspace_root in
  let session_id = Workspace_state.fresh_session "fork" in
  let next = acquire ~workspace_root ~session_id in
  let copied =
    try Store.fork_session ctx.store ~from_session_id:ctx.session_id
        ~new_session_id:session_id ~workspace_root ~max_seq:None
    with exn -> release next; raise exn in
  let old = owner.lock in
  owner.lock <- next;
  owner.ctx <- {ctx with session_id; generation=ctx.generation + 1};
  release old;
  copied
