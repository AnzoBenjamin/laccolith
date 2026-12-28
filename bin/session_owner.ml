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

let acquire ~workspace_root ~session_id =
  let module Digest = Laccolith_core.Types.Content_digest in
  let name = Digest.to_hex (Digest.of_string session_id) ^ ".lock" in
  let path = Filename.concat (Workspace_state.directory ~workspace_root) name in
  let fd = Workspace_state.open_lock path in
  try
    Unix.lockf fd F_TLOCK Workspace_state.lock_length;
    fd
  with exn ->
    Unix.close fd;
    (match exn with
     | Unix.Unix_error ((EACCES | EAGAIN), _, _) -> raise (Busy session_id)
     | _ -> raise exn)

let open_session ~workspace_root ~session_id =
  let id = Workspace_state.identity workspace_root in
  let ws_handle = match Laccolith_sys.open_workspace workspace_root with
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
    with exn -> Unix.close lock; raise exn
  with exn -> ignore (Laccolith_sys.close_workspace ws_handle); raise exn

let close owner =
  Fun.protect ~finally:(fun () -> Unix.close owner.lock) (fun () ->
    ignore (Laccolith_sys.close_workspace owner.ctx.ws_handle);
    Store.close_store owner.ctx.store)

let fork owner =
  let ctx = owner.ctx in
  let workspace_root = ctx.workspace_root in
  let session_id = Workspace_state.fresh_session "fork" in
  let next = acquire ~workspace_root ~session_id in
  let copied =
    try Store.fork_session ctx.store ~from_session_id:ctx.session_id
        ~new_session_id:session_id ~workspace_root ~max_seq:None
    with exn -> Unix.close next; raise exn in
  let old = owner.lock in
  owner.lock <- next;
  owner.ctx <- {ctx with session_id; generation=ctx.generation + 1};
  Unix.close old;
  copied
