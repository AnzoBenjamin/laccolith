open Laccolith_core.Types
open Laccolith_host.Workspace_tools
module Native = Laccolith_sys
module Store = Laccolith_store

let check message ok = if not ok then failwith message
let rel_path = "sample"
let bytes = "first\r\n\nthird\nlast"
let patch = Laccolith_core.Edit_patch.Search_replace
    {old_text="first"; new_text="changed"; expected_occurrences=1}

let check_lines ctx =
  let lines ?(path=rel_path) ?(max_bytes=1024) start_line end_line =
    read_lines ctx ~rel_path:path ~max_bytes ~start_line ~end_line in
  let r = Result.get_ok (lines 2 3) in
  check "line content and digest"
    (r.content = "\nthird\n" &&
     Content_digest.equal (Capability.read_digest r.cap) (Content_digest.of_string r.content));
  check "scope retains the exact line interval"
    (match Capability.read_scope r.cap with
     | Lines {start_line; end_line} -> start_line = 2 && end_line = 3
     | Whole -> false);
  check "line endings preserved" ((Result.get_ok (lines 1 1)).content = "first\r\n");
  check "unterminated final line" ((Result.get_ok (lines 4 4)).content = "last");
  check "full range retains bytes" ((Result.get_ok (lines 1 4)).content = bytes);
  let entries () = Store.read_journal ctx.store ~session_id:ctx.session_id in
  let before = entries () in
  List.iter (fun (start, stop) ->
    check "invalid interval accepted" (lines start stop = Error Invalid_range))
    [0,1; 3,2; 1,5; 5,5];
  check "trailing newline added a phantom line" (lines ~path:"other" 2 2 = Error Invalid_range);
  check "partial reads require a bounded snapshot"
    (lines ~max_bytes:7 1 1 = Error (Read_error (Sys_error Native.Too_large)));
  check "missing file" (lines ~path:"missing" 1 1 = Error (Read_error (Sys_error Native.Not_found)));
  check "protected file" (match lines ~path:".git/config" 1 1 with
    | Error (Read_error (Path_error _)) -> true | _ -> false);
  check "rejected reads journaled as observations" (entries () = before)

let check_leases ctx =
  let whole path = (Result.get_ok (read_file ctx ~rel_path:path ~max_bytes:1024)).cap in
  let cap = whole rel_path in
  let lease = lease_from_read ctx cap in
  let edit ctx lease = edit_file ctx ~lease ~patch in
  List.iter (fun foreign ->
    let invalid = lease_from_read foreign cap in
    check "foreign read promoted into a local lease" (edit foreign invalid = Error Stale_basis);
    check "foreign issuance valid in original session" (edit ctx invalid = Error Stale_basis);
    check "foreign lease accepted" (edit foreign lease = Error Stale_basis))
    [{ctx with session_id="other"}; {ctx with workspace_id=Id.workspace "foreign"};
     {ctx with generation=ctx.generation+1}];
  let alias = lease_from_read ctx cap in
  ignore (Capability.revoke_lease alias);
  List.iter (fun l -> check "revocation bypassed" (edit ctx l = Error Revoked_lease))
    [lease; alias; lease_from_read ctx cap];
  let fresh = whole rel_path in
  let first = lease_from_read ctx fresh in
  let second = lease_from_read ctx (whole "other") in
  ignore (Capability.revoke_lease second);
  check "transaction accepted revoked member"
    (match For_testing.edit_files_transaction ~on_boundary:ignore ctx [{lease=first; patch}; {lease=second; patch}] with
     | Error (Preflight_failed {rel_path="other"; error=Revoked_lease}) -> true | _ -> false);
  check "consumed preflight replayed with unchanged generation and bytes"
    (edit ctx first = Error Revoked_lease &&
     edit ctx (lease_from_read ctx fresh) = Error Revoked_lease);
  let current () = Native.read_file_nofollow ctx.ws_handle ~rel_path ~max_bytes:1024 in
  check "rejected lease wrote or settled"
    (current () = Ok bytes && Store.list_edit_receipts ctx.store ~session_id:ctx.session_id = []);
  let accepted = lease_from_read ctx (whole rel_path) in
  let stale = whole "other" in
  check "fresh whole read failed" (Result.is_ok (edit ctx accepted) &&
    current () = Ok "changed\r\n\nthird\nlast");
  check "generation drift on unchanged file" (edit ctx (lease_from_read ctx stale) = Error Stale_basis);
  let external_lease = lease_from_read ctx (whole "other") in
  Result.get_ok (Native.write_atomic_nofollow ctx.ws_handle ~rel_path:"other" ~data:"first external");
  check "external change lost" (edit ctx external_lease = Error Stale_basis &&
    Native.read_file_nofollow ctx.ws_handle ~rel_path:"other" ~max_bytes:1024 = Ok "first external")

let () = Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  let root = Filename.temp_dir "laccolith-caps-" "" in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun name -> Unix.unlink (Filename.concat root name)) (Sys.readdir root);
    Unix.rmdir root) @@ fun () ->
  let store = Store.open_store ~db_path:":memory:" in
  Fun.protect ~finally:(fun () -> Store.close_store store) @@ fun () ->
  let ws_handle = Result.get_ok (Native.open_workspace root) in
  Fun.protect ~finally:(fun () -> ignore (Native.close_workspace ws_handle)) @@ fun () ->
  let session_id = "capability" in
  Store.create_session store ~session_id ~workspace_root:root;
  Result.get_ok (Native.write_atomic_nofollow ws_handle ~rel_path ~data:bytes);
  Result.get_ok (Native.write_atomic_nofollow ws_handle ~rel_path:"other" ~data:"first\n");
  let ctx = {workspace_id=Id.workspace root; workspace_root=root; ws_handle; store;
             session_id; generation=0} in
  check_lines ctx;
  check_leases ctx;
  print_endline "Scoped reads and edit lease checks passed"
