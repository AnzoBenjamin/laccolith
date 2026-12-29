open Laccolith_core
open Laccolith_core.Types
open Laccolith_host.Workspace_tools
module Store = Laccolith_store
module Native = Laccolith_sys

let check name condition = if not condition then failwith name
let path root name = Filename.concat root name
let write root name data =
  Out_channel.with_open_bin (path root name) (fun ch -> output_string ch data)
let read root name = In_channel.with_open_bin (path root name) In_channel.input_all
let mode root name = (Unix.stat (path root name)).st_perm
let exists root name = Sys.file_exists (path root name)

let rec cleanup dir =
  Array.iter (fun file ->
    let file = path dir file in
    if (Unix.lstat file).st_kind = Unix.S_DIR then cleanup file else Unix.unlink file)
    (Sys.readdir dir);
  Unix.rmdir dir

let fixture test =
  let dir = Filename.temp_dir "laccolith-mutation-" "" in
  Fun.protect ~finally:(fun () -> cleanup dir) @@ fun () ->
  let root = path dir "workspace" in
  Unix.mkdir root 0o700;
  test root

let session_id = "recovery"
let db_path root = path (Filename.dirname root) "journal.db"
let database root f =
  let db = Native.Sqlite.open_db (db_path root) in
  Fun.protect ~finally:(fun () -> Native.Sqlite.close_db db) (fun () -> f db)
let sql root sql = database root (fun db -> Native.Sqlite.exec db ~sql ~params:[||])
let private_count root = database root (fun db ->
  match Native.Sqlite.query db ~sql:"SELECT count(*) FROM recovery_preimages" ~params:[||] with
  | [[|n|]] -> int_of_string n | _ -> assert false)
let session root f =
  let store = Store.open_store ~db_path:(db_path root) in
  Fun.protect ~finally:(fun () -> Store.close_store store) @@ fun () ->
  Store.create_session store ~session_id ~workspace_root:root;
  let ws_handle = Result.get_ok (Native.open_workspace root) in
  Fun.protect ~finally:(fun () -> ignore (Native.close_workspace ws_handle)) @@ fun () ->
  f { workspace_id = Id.workspace root; workspace_root = root; ws_handle; store;
      session_id; generation = 0 }

let entries ctx = Store.read_journal ctx.store ~session_id
let receipts ctx = Store.list_edit_receipts ctx.store ~session_id
let append ctx kind payload = Store.append_event ctx.store ~session_id ~kind ~payload
let count ctx kind = entries ctx |> List.filter (fun (e : Store.journal_entry) -> e.kind = kind)
                     |> List.length
let pending ctx = pending_transactions (entries ctx)
let transaction_outcome ctx =
  transaction_effect_outcome ~workspace:(Id.to_string ctx.workspace_id) ~session_id
    ~receipts:(receipts ctx) ~after_seq:0 (entries ctx) "model-operation"
let hex text = Content_digest.to_hex (Content_digest.of_string text)
let scoped ctx json =
  let fields = match Yojson.Basic.from_string json with `Assoc fields -> fields | _ -> assert false in
  Yojson.Basic.to_string (`Assoc (["workspace_scope",`String (hex (Id.to_string ctx.workspace_id));
                                 "session_scope",`String (hex ctx.session_id)] @ fields))
let unchanged_on_retry ctx =
  let before = entries ctx in
  reconcile_interrupted_edits ctx;
  check "repeated reconciliation changed the journal" (before = entries ctx)
let locked ctx f =
  check "workspace lock" (Native.with_workspace_lock ctx.ws_handle ~unavailable:false
    (fun () -> f (); true))

let invalid_native_names root =
  write root "a" "original";
  check "truncated workspace name" (Native.open_workspace (root ^ "\000tail") = Error Invalid_path);
  session root (fun ctx ->
    let ws = ctx.ws_handle and rel_path = "a\000tail" in
    check "truncated mutation name" (
      Native.unlink_nofollow ws ~rel_path = Error Invalid_path &&
      Native.write_atomic_nofollow ws ~rel_path ~data:"oops" = Error Invalid_path &&
      Native.create_atomic_nofollow ws ~rel_path:"b\000tail" ~data:"oops" = Error Invalid_path &&
      Native.sync_parent ws ~rel_path = Error Invalid_path && not (exists root "b") &&
      read root "a" = "original"))

let failed_create root =
  session root (fun ctx ->
    write root "original" "hello";
    check "must refuse pre-existing file" (Result.is_error
      (create_file ctx ~rel_path:"original" ~content:"hello"));
    check "admission must establish absence" (count ctx "edit_admission.v1" = 0);
    let after_admission () = write root "collision" "hello" in
    check "native no-clobber race" (Result.is_error
      (For_testing.create_file ~after_admission ~operation_id:"op-create" ctx
        ~rel_path:"collision" ~content:"hello"));
    check "failed install settled" (count ctx "edit_not_applied.v1" = 1));
  check "failed installation retained recovery bytes" (private_count root = 0);
  session root (fun ctx ->
    unchanged_on_retry ctx;
    check "refused operations created receipts" (receipts ctx = []);
    List.iter (fun rel_path ->
      check "could undo someone else's file"
        (undo_last_edit ctx ~rel_path = Error No_edit_to_undo && read root rel_path = "hello"))
      ["original"; "collision"])

let ambiguous_create root =
  session root (fun ctx ->
    ignore (Store.put_cas ctx.store ~content:"");
    append ctx "edit_admission.v1" (scoped ctx (Printf.sprintf
      {|{"id":"create-new-interrupted","kind":"create","path":"original","preimage":"%s","postimage":"%s"}|}
      (hex "") (hex "hello")));
    write root "original" "hello");
  session root (fun ctx ->
    locked ctx (fun () -> unchanged_on_retry ctx);
    reconcile_interrupted_edits ctx;
    check "postimage equality is not proof of creation"
      (count ctx "edit_reconcile_conflict.v1" = 1 && receipts ctx = []
       && undo_last_edit ctx ~rel_path:"original" = Error No_edit_to_undo
       && read root "original" = "hello");
    unchanged_on_retry ctx)

let unproven_old_receipt root =
  write root "original" "hello";
  session root (fun ctx ->
    let pre = Store.put_cas ctx.store ~content:"" and post = Content_digest.of_string "hello" in
    let id = "create-new-old-recovery" in
    let payload = Printf.sprintf
      {|{"id":"%s","kind":"create","path":"original","preimage":"%s","postimage":"%s"}|}
      id (hex "") (hex "hello") in
    Store.settle_edits ctx.store ~session_id ~event:("edit_settled.v1", scoped ctx payload)
      [id, Result.get_ok (Rel_path.of_string "original"), pre, post]);
  session root (fun ctx ->
    check "old unverifiable receipt could delete original"
      (undo_last_edit ctx ~rel_path:"original" = Error External_modification_conflict
       && read root "original" = "hello" && count ctx "undo_admission.v1" = 0))

let create_mode root =
  let create name = session root (fun ctx ->
    let previous = Unix.umask 0o077 in
    Fun.protect ~finally:(fun () -> ignore (Unix.umask previous)) (fun () ->
      Result.get_ok (create_file ctx ~rel_path:name ~content:"sample"))) in
  let created = create "permissions" in
  let original = mode root "permissions" in
  check "creation honors umask" (original = 0o600);
  Unix.chmod (path root "permissions") (original lxor 0o100);
  session root (fun ctx ->
    check "chmod after create survived restart"
      (undo_last_edit ctx ~rel_path:"permissions" = Error External_modification_conflict &&
       read root "permissions" = "sample" && count ctx "undo_admission.v1" = 0);
    append ctx "undo_admission.v1" (scoped ctx (Printf.sprintf
      {|{"id":"%s","path":"permissions"}|} created.receipt_id));
    reconcile_interrupted_edits ctx;
    check "mode drift during interrupted undo stays unresolved"
      (count ctx "undo_conflict.v1" = 1 && count ctx "undo_not_applied.v1" = 0);
    unchanged_on_retry ctx);
  ignore (create "unchanged");
  session root (fun ctx -> check "unchanged creation can be undone after restart"
    (Result.is_ok (undo_last_edit ctx ~rel_path:"unchanged") && not (exists root "unchanged")));
  ignore (create "special");
  Unix.chmod (path root "special") 0o1600;
  if mode root "special" = 0o1600 then session root (fun ctx ->
    check "a new special permission bit cannot be silently masked during undo"
      (undo_last_edit ctx ~rel_path:"special" = Error External_modification_conflict &&
       mode root "special" = 0o1600 && read root "special" = "sample"));
  ignore (create "bytes");
  write root "bytes" "changed";
  session root (fun ctx -> check "byte change survives create undo"
    (undo_last_edit ctx ~rel_path:"bytes" = Error External_modification_conflict && read root "bytes" = "changed"));
  ignore (create "legacy");
  sql root "UPDATE journal_events SET payload=json_remove(payload,'$.installed_mode') WHERE kind='edit_settled.v1' AND json_extract(payload,'$.path')='legacy'";
  session root (fun ctx -> check "legacy create receipt lacks mode proof"
    (undo_last_edit ctx ~rel_path:"legacy" = Error External_modification_conflict && exists root "legacy"))

let modes root =
  let name = "tool" and dst = "nested/program" in
  write root name "executable";
  Unix.chmod (path root name) 0o751;
  let old_umask = Unix.umask 0o077 in
  Fun.protect ~finally:(fun () -> ignore (Unix.umask old_umask)) @@ fun () ->
  session root (fun ctx ->
    ignore (Result.get_ok (move_file ctx ~src_rel:name ~dst_rel:dst));
    check "move lost executable mode" (not (exists root name) && mode root dst = 0o751));
  session root (fun ctx ->
    Unix.chmod (path root dst) 0o700;
    check "undo ignored external chmod" (undo_last_edit ctx ~rel_path:name =
      Error External_modification_conflict && not (exists root name));
    Unix.chmod (path root dst) 0o751;
    ignore (Result.get_ok (undo_last_edit ctx ~rel_path:name));
    check "undo move lost executable mode" (not (exists root dst) && mode root name = 0o751);
    ignore (Result.get_ok (delete_file ctx ~rel_path:name)));
  session root (fun ctx ->
    ignore (Result.get_ok (undo_last_edit ctx ~rel_path:name));
    check "undo delete lost executable mode"
      (read root name = "executable" && mode root name = 0o751);
    check "special mode bits rejected" (Result.is_error
      (Native.create_atomic_with_mode_nofollow ctx.ws_handle ~rel_path:"special"
         ~data:"bad" ~mode:0o4755) && not (exists root "special")))

let undo_retry root =
  session root (fun ctx ->
    let created = Result.get_ok (create_file ctx ~rel_path:"retry" ~content:"x") in
    let admission = scoped ctx (Printf.sprintf {|{"id":"%s","path":"retry"}|} created.receipt_id) in
    append ctx "undo_admission.v1" admission;
    reconcile_interrupted_edits ctx;
    check "first undo attempt" (count ctx "undo_not_applied.v1" = 1);
    append ctx "undo_admission.v1" admission;
    append ctx "edit_undone" ("receipt=" ^ created.receipt_id ^ " path=retry");
    check "free text consumed receipt" (Option.is_some (Store.latest_undoable_receipt ctx.store ~session_id));
    Unix.unlink (path root "retry"));
  session root (fun ctx ->
    locked ctx (fun () -> unchanged_on_retry ctx);
    reconcile_interrupted_edits ctx;
    check "old outcome suppressed retry" (count ctx "edit_undone.v1" = 1
      && undo_last_edit ctx ~rel_path:"retry" = Error No_edit_to_undo);
    unchanged_on_retry ctx)

let member ctx rel_path new_text : tx_edit =
  let basis = Result.get_ok (read_file ctx ~rel_path ~max_bytes:100) in
  { lease = lease_from_read ctx basis.cap;
    patch = Edit_patch.Search_replace {old_text="old"; new_text; expected_occurrences=1} }
let files = ["a"; "b"; "c"]
let prepare root = List.iter (fun file -> write root file "old") files
let edits ctx = List.map (fun file -> member ctx file "new") files

let transaction_review root =
  let module Dispatch = Laccolith_host.Tool_dispatch in
  prepare root;
  session root (fun ctx ->
    let propose ?(replacement="new") paths =
      let member name = `Assoc ["path", `String name; "old_text", `String "old";
                               "new_text", `String replacement] in
      let arguments_json = Yojson.Basic.to_string (`Assoc ["edits", `List (List.map member paths)]) in
      Dispatch.prepare ctx ~name:"edit_files_transaction" ~arguments_json in
    let review ?replacement paths = Result.get_ok (propose ?replacement paths) in
    let targets = ["a"; "b"] in
    let original = review targets and again = review targets in
    check "manifest identity is stable across distinct one-use grants"
      (original.preimage = again.preimage && original.postimage = again.postimage
       && original.digest <> again.digest);
    let changed = review ~replacement:"different" targets in
    check "replacement affects the result but not the basis"
      (changed.preimage = original.preimage && changed.postimage <> original.postimage);
    List.iter (fun paths ->
      let other = review paths in
      check "manifest binds order, membership and paths even with identical bytes"
        (original.preimage <> other.preimage && original.postimage <> other.postimage))
      [["b"; "a"]; ["a"; "c"]; ["a"]];
    write root "b" "unmatched prefix old";
    let current = review targets in
    check "same request on different surrounding bytes changes both manifests"
      (original.preimage <> current.preimage && original.postimage <> current.postimage);
    check "a stale second file prevents the first write" (not (original.apply ()).ok);
    Unix.chmod (path root "b") (mode root "b" lxor 0o100);
    let fresh = review targets in
    check "mode-only drift changes the review and prevents admission"
      (fresh.preimage <> current.preimage && fresh.postimage <> current.postimage
       && not (current.apply ()).ok && count ctx "tx_intent.v1" = 0
       && read root "a" = "old" && read root "b" = "unmatched prefix old"
       && receipts ctx = [] && private_count root = 0);
    check "unavailable member cannot yield approval"
      (Result.is_error (propose ["a"; "missing"]));
    check "fresh approval commits only once"
      ((fresh.apply ()).ok && not (fresh.apply ()).ok && read root "a" = "new"
       && read root "b" = "unmatched prefix new" && count ctx "tx_intent.v1" = 2))

let transaction_stages root =
  prepare root;
  session root (fun ctx ->
    let patch = Edit_patch.Search_replace {old_text="old"; new_text="new"; expected_occurrences=1} in
    let stage () = Result.get_ok (review_transaction ctx ~max_bytes:100 ["a",patch; "b",patch]) in
    let a = stage () and b = stage () in
    let approval_digest = transaction_challenge a in
    let foreign = {ctx with session_id="different-owner"} in
    check "another review authorized identical images"
      (confirm_transaction ctx ~approval_digest b = Error Review_mismatch);
    check "another session confirmed the review"
      (confirm_transaction foreign ~approval_digest a = Error Review_mismatch);
    let grant = Result.get_ok (confirm_transaction ctx ~approval_digest a) in
    check "review confirmed twice or installed early"
      (confirm_transaction ctx ~approval_digest a = Error Review_mismatch &&
       count ctx "tx_intent.v1" = 0 && read root "a" = "old");
    ignore (Result.get_ok (apply_transaction ctx grant));
    check "approved transaction reused or stale review confirmed"
      (apply_transaction ctx grant = Error Review_mismatch && count ctx "tx_intent.v1" = 2 &&
       confirm_transaction ctx ~approval_digest:(transaction_challenge b) b = Error Review_mismatch);
    let staged = {ctx with generation=ctx.generation+1} in
    check "missing targets accepted"
      (Result.is_error (review_transaction staged ~max_bytes:100 ["missing",patch])))

let transaction_projection root =
  prepare root;
  session root (fun ctx ->
    let patch = Edit_patch.Search_replace {old_text="old";new_text="new";expected_occurrences=1} in
    let review = Result.get_ok (review_transaction ctx ~max_bytes:100 ["a",patch;"b",patch]) in
    let approval_digest = transaction_challenge review in
    let grant = Result.get_ok (confirm_transaction ctx ~approval_digest review) in
    let operation_id = "model-operation" in
    let tx = Result.get_ok (apply_transaction ~operation_id ctx grant) in
    let rows = List.filter (fun (e:Store.journal_entry) ->
      String.starts_with ~prefix:"tx_" e.kind) (entries ctx) in
    let outcome ?(after_seq=0) ?(workspace=root) rows =
      transaction_effect_outcome ~workspace ~session_id ~receipts:(receipts ctx)
        ~after_seq rows operation_id in
    let first,second,preflight,commit = match rows with
      | [a;b;p;c] -> a,b,p,c | _ -> failwith "unexpected transaction rows" in
    check "complete reviewed transaction" (pending_transactions rows=[] && outcome rows=Some true);
    check "wrong workspace or stale operation cannot inherit success"
      (outcome ~workspace:"other" rows=None && outcome ~after_seq:commit.seq rows=None);
    let change (entry:Store.journal_entry) f =
      let fields = Yojson.Basic.(Util.to_assoc (from_string entry.payload)) in
      {entry with payload=Yojson.Basic.to_string (`Assoc (f fields))} in
    let set entry k v = change entry (fun fields -> (k,v) :: List.remove_assoc k fields) in
    let reject label rows =
      check label (List.mem tx.tx_id (pending_transactions rows) && outcome rows=None) in
    let bad_terminal label e = reject label [first;second;preflight;e] in
    bad_terminal "wrong count" (set commit "file_count" (`Int 1));
    bad_terminal "foreign session" (set commit "session_scope" (`String (hex "other")));
    bad_terminal "foreign workspace" (set commit "workspace_scope" (`String (hex "foreign")));
    bad_terminal "foreign operation" (set commit "operation_id" (`String "other"));
    bad_terminal "duplicate key" (change commit (fun fs -> ("file_count",`Int 2)::fs));
    bad_terminal "unsupported record" {commit with kind="tx_committed.v2"};
    reject "commit before preflight" [first;second;commit;preflight];
    reject "second commit" (rows @ [commit]);
    reject "missing intent" [first;preflight;commit];
    reject "reordered intents" [second;first;preflight;commit];
    reject "duplicate path" [first;set second "path" (`String "a");preflight;commit];
    reject "different operation" [first;set second "operation_id" (`String "other");preflight;commit];
    List.iter (fun field ->
      reject ("missing manifest field " ^ field)
        [first;second;change preflight (List.remove_assoc field);commit];
      reject ("changed manifest field " ^ field)
        [first;second;set preflight field (`String (hex "unrelated"));commit])
      ["basis_manifest";"result_manifest"];
    let rolling = {commit with kind="tx_rollback_started.v1"} in
    let rolling = change rolling (fun fields -> ("applied",`Int 1)::List.remove_assoc "file_count" fields) in
    let failed = {commit with kind="tx_rolled_back.v1"} in
    bad_terminal "rollback without a decision" failed;
    reject "rollback count differs from applied prefix" [first;second;preflight;rolling;failed];
    reject "commit after rollback decision" [first;second;preflight;rolling;commit];
    let rolled = [first;second;preflight;rolling;set failed "file_count" (`Int 1)] in
    check "rollback with stored commit receipts is contradictory"
      (pending_transactions rolled=[] && outcome rolled=None));
  sql root "DELETE FROM edit_receipts WHERE rel_path='b'";
  session root (fun ctx ->
    check "incomplete siblings cannot establish commit or undo authority"
      (transaction_outcome ctx=None && undo_last_edit ctx ~rel_path:"a"=Error External_modification_conflict &&
       read root "a"="new" && count ctx "undo_admission.v1"=0))

let oversized root =
  prepare root;
  session root (fun ctx ->
    let large = String.make (16 * 1024 * 1024 + 1) 'x' in
    let first = member ctx "a" large in
    check "oversize accepted by preflight"
      (match For_testing.edit_files_transaction ~on_boundary:ignore ctx [first; member ctx "b" "new"] with
       | Error (Preflight_failed {rel_path="a"; error=Sys_error Native.Too_large}) -> true
       | _ -> false);
    check "oversize accepted by direct edit" (edit_file ctx ~lease:first.lease ~patch:first.patch
      = Error (Sys_error Native.Too_large));
    check "oversize accepted by create" (create_file ctx ~rel_path:"big" ~content:large
      = Error (Sys_error Native.Too_large));
    check "oversized edit should produce zero writes"
      (count ctx "tx_intent.v1" = 0 && receipts ctx = [] && read root "a" = "old"
       && not (exists root "big")))

let unsupported root =
  write root "a" "after";
  session root (fun ctx ->
    ignore (Store.put_cas ctx.store ~content:"before");
    append ctx "edit_admission.v1" (Printf.sprintf
      {|{"id":"edit-unscoped","kind":"edit","mode":%d,"path":"a","preimage":"%s","postimage":"%s"}|}
      (mode root "a") (hex "before") (hex "after"));
    reconcile_interrupted_edits ctx;
    check "unscoped record acquired authority" (receipts ctx = [] && read root "a" = "after"
      && count ctx "edit_reconcile_conflict.v1" = 1);
    append ctx "tx_intent.v1" {|{"transaction_id":"tx-legacy"}|};
    append ctx "tx_rolled_back" "tx=tx-legacy rolled_back=1";
    check "unsupported transaction cannot settle an intent" (List.mem "tx-legacy" (pending ctx));
    append ctx "tx_intent.v1" "not JSON";
    check "malformed transaction dropped" (pending ctx <> []);
    unchanged_on_retry ctx)

let boundary_name = function
  | For_testing.Before_write i -> "before-write-" ^ string_of_int i
  | For_testing.After_write i -> "after-write-" ^ string_of_int i
  | For_testing.Before_rollback i -> "before-rollback-" ^ string_of_int i
  | For_testing.After_rollback i -> "after-rollback-" ^ string_of_int i

(* Run against a real SQLite WAL and pin the process death to a specific native
   write boundary. No cleanup/finalizers in the interrupted process. *)
let child root target =
  let on_boundary point =
    if boundary_name point = target then Unix.kill (Unix.getpid ()) Sys.sigkill in
  session root (fun ctx ->
    if String.starts_with ~prefix:"recovery:" target then
      For_testing.reconcile_interrupted_edits ctx ~on_boundary:(fun point ->
        if "recovery:" ^ boundary_name point = target then Unix.kill (Unix.getpid ()) Sys.sigkill)
    else (
      if not (exists root "a") then prepare root;
      let inject_fail_at_index =
        if String.starts_with ~prefix:"before-rollback" target
           || String.starts_with ~prefix:"after-rollback" target then Some 2 else None in
      ignore (For_testing.edit_files_transaction ~operation_id:"model-operation"
        ~on_boundary ?inject_fail_at_index ctx (edits ctx))));
  failwith ("missed kill point: " ^ target)

let rec waitpid_retry pid =
  try Unix.waitpid [] pid
  with Unix.Unix_error (Unix.EINTR, _, _) -> waitpid_retry pid

let interrupt root target =
  let exe = Sys.executable_name in
  let pid = Unix.create_process exe [|exe; "--child"; root; target|] Unix.stdin Unix.stdout Unix.stderr in
  match snd (waitpid_retry pid) with
  | Unix.WSIGNALED signal when signal = Sys.sigkill -> ()
  | _ -> failwith ("expected SIGKILL at " ^ target)

let recover root ~committed =
  session root (fun ctx ->
    check "transaction not pending after crash" (List.length (pending ctx) = 1);
    let state () = List.map (read root) files in
    let before = state () in
    locked ctx (fun () ->
      unchanged_on_retry ctx;
      check "recovery bypassed lock" (state () = before));
    reconcile_interrupted_edits ctx;
    check "transaction still pending" (pending ctx = []);
    check "multi-file effect settles from transaction recovery"
      (transaction_outcome ctx = Some committed);
    check "partial transaction" (List.for_all ((=) (if committed then "new" else "old")) (state ()));
    check "wrong recovered receipt set" (List.length (receipts ctx) = (if committed then 3 else 0));
    unchanged_on_retry ctx);
  check "wrong restart retention" (private_count root = (if committed then 3 else 0));
  session root (fun ctx ->
    unchanged_on_retry ctx;
    if committed then (
      ignore (Result.get_ok (undo_last_edit ctx ~rel_path:"a"));
      check "recovered receipt did not undo" (read root "a" = "old")))

let conflict root =
  interrupt root "after-write-1";
  write root "a" "external";
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "conflicting transaction not pending" (pending ctx <> [] && receipts ctx = []);
    check "conflict changed unrelated work" (read root "a" = "external" && read root "b" = "new");
    check "conflict event missing" (count ctx "tx_recovery_conflict.v1" = 1);
    check "ambiguous transaction cannot settle its model effect"
      (transaction_outcome ctx = None);
    unchanged_on_retry ctx)

let transaction_mode root =
  prepare root;
  Unix.chmod (path root "a") 0o751;
  let old_umask = Unix.umask 0o077 in
  Fun.protect ~finally:(fun () -> ignore (Unix.umask old_umask)) @@ fun () ->
  session root (fun ctx ->
    ignore (Result.get_ok (For_testing.edit_files_transaction ~on_boundary:ignore ctx (edits ctx)));
    check "transaction changed ordinary permissions" (mode root "a" = 0o751 && pending ctx = []));
  session root (fun ctx ->
    Unix.chmod (path root "a") 0o700;
    check "transaction undo ignored external chmod" (undo_last_edit ctx ~rel_path:"a"
      = Error External_modification_conflict && read root "a" = "new");
    Unix.chmod (path root "a") 0o751;
    ignore (Result.get_ok (undo_last_edit ctx ~rel_path:"a"));
    check "undo transaction changed permissions" (mode root "a" = 0o751 && read root "a" = "old"))

let rollback_conflict root =
  prepare root;
  let on_boundary = function
    | For_testing.Before_rollback 1 -> write root "b" "external"
    | _ -> () in
  session root (fun ctx ->
    check "rollback conflict did not report path"
      (match For_testing.edit_files_transaction ~on_boundary ~inject_fail_at_index:2 ctx (edits ctx) with
       | Error (Rollback_conflict {failed_path="c"; rollback_errors=["b"]}) -> true
       | _ -> false));
  session root (fun ctx ->
    check "rollback conflict was silently settled"
      (pending ctx <> [] && receipts ctx = [] && read root "b" = "external");
    unchanged_on_retry ctx)

let damage = ["DELETE FROM recovery_preimages WHERE rel_path='a'";
              "UPDATE recovery_preimages SET content=CAST('bad' AS BLOB) WHERE rel_path='b'"]

let missing_preimage corrupt root =
  interrupt root "after-write-1";
  sql root corrupt;
  session root (fun ctx ->
    ignore (Store.put_cas ctx.store ~content:"old");
    reconcile_interrupted_edits ctx;
    check "recovery guessed a missing preimage"
      (pending ctx <> [] && receipts ctx = [] && read root "a" = "new" && read root "b" = "new"
       && count ctx "tx_recovery_conflict.v1" = 1);
    unchanged_on_retry ctx)

let secret = "sk-proj-planted-private-value"
let binary = "\255\000old\n" ^ secret ^ "\000\254"

let exact_recovery root =
  List.iter (fun name -> write root name binary) files;
  session root (fun ctx ->
    let e = member ctx "a" "new" in
    let r = Result.get_ok (edit_file ctx ~lease:e.lease ~patch:e.patch) in
    check "receipt is for exact bytes" (Content_digest.to_hex r.preimage_digest = hex binary);
    ignore (Result.get_ok (delete_file ctx ~rel_path:"b"));
    ignore (Result.get_ok (For_testing.edit_files_transaction ~on_boundary:ignore ctx [member ctx "c" "new"])));
  check "duplicate digest lost a private owner" (private_count root = 3);
  check "private state file accessible to others" (mode (Filename.dirname root) "journal.db" land 0o077 = 0);
  session root (fun ctx ->
    check "preimage in public CAS" (Store.get_cas ctx.store ~digest:(Content_digest.of_string binary) = None);
    List.iter (fun rel_path ->
      ignore (Result.get_ok (undo_last_edit ctx ~rel_path));
      check "inexact undo" (read root rel_path = binary)) files;
    check "typed undo did not consume all receipts" (Store.latest_undoable_receipt ctx.store ~session_id = None);
    let undone = entries ctx |> List.filter_map (fun (e : Store.journal_entry) ->
      if e.kind <> "edit_undone.v1" then None else
        Some Yojson.Basic.Util.(Yojson.Basic.from_string e.payload |> member "id" |> to_string)) in
    check "wrong undo ids" (List.rev undone = List.map (fun (r : Store.edit_receipt) -> r.id) (receipts ctx));
    Store.create_session ctx.store ~session_id:"other" ~workspace_root:root;
    Store.append_event ctx.store ~session_id:"other" ~kind:"other" ~payload:"other";
    let last = entries ctx |> List.rev |> List.take 2 |> List.rev in
    check "journal window order/scope" (Store.recent_journal ctx.store ~session_id ~limit:2 = last);
    check "journal cursor is exclusive" (Store.read_journal_after ctx.store ~session_id ~seq:(List.hd last).seq = List.tl last);
    check "receipt window order" (Store.recent_edit_receipts ctx.store ~session_id ~limit:2 = List.take 2 (receipts ctx));
    check "nonpositive limit should not mean unlimited" (Store.recent_journal ctx.store ~session_id ~limit:(-1) = []
      && Store.recent_edit_receipts ctx.store ~session_id ~limit:0 = []));
  check "undo retained private bytes" (private_count root = 0);
  database root (fun db ->
    check "secret escaped into journal or public CAS" (Native.Sqlite.query db ~sql:
      "SELECT 1 FROM journal_events WHERE instr(payload,?) UNION ALL SELECT 1 FROM cas_artifacts"
      ~params:[|secret|] = []))

let private_rollback root =
  List.iter (fun name -> write root name binary) files;
  interrupt root "after-write-1";
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "inexact crash rollback" (pending ctx = [] && List.for_all (fun p -> read root p = binary) files));
  check "rollback retained preimages" (private_count root = 0)

let damaged_undo root =
  prepare root;
  session root (fun ctx ->
    ignore (Result.get_ok (For_testing.edit_files_transaction ~on_boundary:ignore ctx (edits ctx)));
    ignore (Store.put_cas ctx.store ~content:"old"));
  List.iter (sql root) damage;
  session root (fun ctx ->
    List.iter (fun rel_path -> check "damaged undo used public CAS or another private owner"
      (undo_last_edit ctx ~rel_path = Error Missing_recovery_image && read root rel_path = "new")) ["a";"b"];
    check "admitted undo without preimage" (count ctx "undo_admission.v1" = 0))

let failed_admission root =
  prepare root;
  session root ignore;
  sql root {|CREATE TRIGGER corrupt AFTER INSERT ON recovery_preimages WHEN new.rel_path='b'
    BEGIN UPDATE recovery_preimages SET content=CAST('bad' AS BLOB) WHERE rel_path='b'; END|};
  session root (fun ctx ->
    check "corrupt private write admitted" (match For_testing.edit_files_transaction ~on_boundary:ignore ctx (edits ctx) with
      | Error (Preflight_failed {rel_path="b"; error=Sys_error Native.Io_error}) -> true | _ -> false);
    check "partial admission" (count ctx "tx_intent.v1" = 0 && receipts ctx = []
      && List.for_all (fun p -> read root p = "old") files));
  check "failed admission left orphan private data" (private_count root = 0)

let ignored_journal root =
  session root (fun ctx ->
    let ignoring kind f =
      sql root (Printf.sprintf "CREATE TRIGGER suppress BEFORE INSERT ON journal_events WHEN NEW.kind='%s' BEGIN SELECT RAISE(IGNORE); END" kind);
      Fun.protect ~finally:(fun () -> sql root "DROP TRIGGER suppress") f in
    let denied f = try Result.is_error (f ()) with Store.Storage_error -> true in
    ignoring "edit_admission.v1" (fun () ->
      check "ignored admission permitted a create"
        (denied (fun () -> create_file ctx ~rel_path:"new" ~content:"only after admission") &&
         not (exists root "new") && entries ctx=[] && private_count root=0));
    ignoring "process_admitted.v1" (fun () ->
      check "ignored admission permitted a process"
        (denied (fun () -> run_approved_argv ctx ~argv:["sh";"-c";"echo executed > marker"]
          ~timeout_ms:3000 ~inline_limit_bytes:1024 ~max_output_bytes:4096) &&
         not (exists root "marker") && entries ctx=[]));
    ignore (Result.get_ok (create_file ctx ~rel_path:"new" ~content:"installed"));
    ignoring "undo_admission.v1" (fun () ->
      check "ignored undo admission deleted a file"
        (denied (fun () -> undo_last_edit ctx ~rel_path:"new") && read root "new"="installed"));
    ignoring "edit_undone.v1" (fun () ->
      check "ignored undo result released its proof"
        (denied (fun () -> undo_last_edit ctx ~rel_path:"new") && not (exists root "new") &&
         count ctx "edit_undone.v1"=0 && private_count root=1)));
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "missing undo result cannot be reconciled" (count ctx "edit_undone.v1"=1 && private_count root=0);
    unchanged_on_retry ctx)

let typed_settlement root =
  write root "a" binary;
  session root (fun ctx ->
    ignore (Result.get_ok (delete_file ctx ~rel_path:"a"));
    let receipt = List.hd (receipts ctx) in
    let id = receipt.id in
    ignore (Store.fork_session ctx.store ~from_session_id:session_id ~new_session_id:"other"
      ~workspace_root:root ~max_seq:None);
    let image session_id file = Store.load_preimage ctx.store ~session_id ~id
      ~path:(Result.get_ok (Rel_path.of_string file)) ~digest:receipt.preimage_digest ~workspace:ctx.ws_handle in
    check "fork or path acquired foreign recovery bytes" (Option.is_none (image "other" "a")
      && Option.is_none (image session_id "b"));
    let refused session_id id =
      let before = Store.read_journal ctx.store ~session_id in
      check "invalid undo consumed receipt" (try Store.settle_undo ctx.store ~session_id ~id; false
        with Store.Storage_error -> before = Store.read_journal ctx.store ~session_id) in
    refused "other" id;
    refused session_id (id ^ "0");
    check "generic journal write bypassed settlement"
      (try append ctx "edit_undone.v1" (Printf.sprintf {|{"id":"%s"}|} id); false
       with Invalid_argument _ -> true);
    ignore (Result.get_ok (undo_last_edit ctx ~rel_path:"a"));
    refused session_id id;
    check "settled preimage still available" (Option.is_none (image session_id "a")))

let failed_settlement fault root =
  write root "a" binary;
  session root (fun ctx -> ignore (Result.get_ok (delete_file ctx ~rel_path:"a")));
  sql root (Printf.sprintf {|CREATE TRIGGER full BEFORE DELETE ON recovery_preimages
    BEGIN SELECT RAISE(%s); END|} fault);
  session root (fun ctx ->
    check "reported success despite failed undo settlement"
      (try ignore (undo_last_edit ctx ~rel_path:"a"); false with Store.Storage_error -> true);
    check "partial undo settlement" (read root "a" = binary && count ctx "edit_undone.v1" = 0
      && Option.is_some (Store.latest_undoable_receipt ctx.store ~session_id)));
  check "failed settlement released preimage" (private_count root = 1);
  sql root "DROP TRIGGER full";
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "undo settlement not recovered" (count ctx "edit_undone.v1" = 1
      && Store.latest_undoable_receipt ctx.store ~session_id = None);
    unchanged_on_retry ctx);
  check "recovered undo did not release preimage" (private_count root = 0)

(* Restrict only a child writer's file size. Force a real SQLite WAL growth
   failure without consuming all free space on a shared filesystem. *)
let full_disk root =
  session root ignore;
  let bytes = String.make (1024 * 1024) 'x' in
  write root "large" bytes;
  let cmd = {|trap '' XFSZ; ulimit -f 512 || exit 1; exec "$@"|} in
  let pid = Unix.create_process "/bin/sh" [|"sh"; "-c";cmd;"--";Sys.executable_name;"--limited";root|]
      Unix.stdin Unix.stdout Unix.stderr in
  check "limited SQLite writer did not refuse" (snd (waitpid_retry pid) = Unix.WEXITED 0);
  session root (fun ctx ->
    check "failed storage admitted delete" (entries ctx = [] && read root "large" = bytes));
  check "partial private write" (private_count root = 0)

let inherited root =
  interrupt root "after-write-0";
  session root (fun ctx ->
    ignore (Store.fork_session ctx.store ~from_session_id:session_id ~new_session_id:"fork"
      ~workspace_root:root ~max_seq:None);
    let fork = {ctx with session_id="fork"} in
    reconcile_interrupted_edits fork;
    check "fork recovered a parent's transaction"
      (pending_transactions (Store.read_journal ctx.store ~session_id:"fork") <> [] && read root "a" = "new");
    reconcile_interrupted_edits ctx;
    check "original session could not recover" (pending ctx = [] && read root "a" = "old"))

(* The executable alone wraps fsync on Linux. Exercise the actual bridge and
   settlement code with directory failures before and after opening a new
   store. The standalone Zig tests cover both supported operating systems. *)
external fail_sync : bool -> int -> bool = "test_fail_sync"

let fault ?(directory=true) ?(nth=1) f =
  check "sync injection unavailable" (fail_sync directory nth);
  Fun.protect ~finally:(fun () -> ignore (fail_sync directory 0)) f

let uncertain ctx =
  check "durability failure was silently settled"
    (count ctx "durability_uncertain.v1" > 0 && receipts ctx = [] &&
     count ctx "edit_not_applied.v1" = 0 && count ctx "tx_committed.v1" = 0 &&
     count ctx "tx_rolled_back.v1" = 0 && ctx.generation > 0)

let sync_edit root =
  write root "a" "old";
  session root (fun ctx ->
    let do_edit () =
      let e = member ctx "a" "new" in
      edit_file ctx ~lease:e.lease ~patch:e.patch in
    check "pre-install file sync" (fault ~directory:false do_edit = Error (Sys_error Native.Io_error)
      && count ctx "edit_not_applied.v1" = 1 && count ctx "durability_uncertain.v1" = 0 &&
      ctx.generation = 0 && read root "a" = "old" && private_count root = 0);
    check "visible edit sync" (fault do_edit = Error (Sys_error Native.Durability_uncertain)
      && count ctx "edit_not_applied.v1" = 1 && count ctx "durability_uncertain.v1" = 1 &&
      ctx.generation = 1 && read root "a" = "new" && receipts ctx = [] && private_count root = 1));
  session root (fun ctx ->
    fault (fun () -> reconcile_interrupted_edits ctx);
    check "unsynced recovery settled" (receipts ctx = [] && private_count root = 1);
    fault (fun () -> unchanged_on_retry ctx);
    reconcile_interrupted_edits ctx;
    check "did not recover visible edit" (List.length (receipts ctx) = 1);
    check "undo directory sync" (fault (fun () -> undo_last_edit ctx ~rel_path:"a")
      = Error (Sys_error Native.Durability_uncertain) && count ctx "undo_not_applied.v1" = 0 &&
      count ctx "edit_undone.v1" = 0 && read root "a" = "old" && private_count root = 1));
  session root (fun ctx ->
    fault (fun () -> reconcile_interrupted_edits ctx);
    check "undo recovery without directory sync" (count ctx "edit_undone.v1" = 0);
    reconcile_interrupted_edits ctx;
    check "undo unresolved" (count ctx "edit_undone.v1" = 1 && private_count root = 0);
    unchanged_on_retry ctx)

let sync_create root =
  session root (fun ctx ->
    let result = fault (fun () -> create_file ctx ~rel_path:"a" ~content:"mine") in
    check "uncertain no-replace create" (result = Error (Sys_error Native.Durability_uncertain));
    uncertain ctx);
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "matching bytes created undo authority"
      (receipts ctx = [] && read root "a" = "mine" &&
       count ctx "edit_reconcile_conflict.v1" = 1 && undo_last_edit ctx ~rel_path:"a" = Error No_edit_to_undo);
    unchanged_on_retry ctx)

let sync_remove_or_move destination nth root =
  Unix.mkdir (path root "dir") 0o700;
  write root "a" "original";
  session root (fun ctx ->
    (* The creation walk confirms the existing destination parent before
       the two syncs performed by move itself. *)
    let install_sync = if Option.is_some destination then nth+1 else nth in
    let result = fault ~nth:install_sync (fun () -> match destination with
      | Some dst_rel -> move_file ctx ~src_rel:"a" ~dst_rel
      | None -> delete_file ctx ~rel_path:"a") in
    check "delete/move directory sync" (result = Error (Sys_error Native.Durability_uncertain)
        && not (exists root "a"));
    uncertain ctx);
  session root (fun ctx ->
    fault ~nth (fun () -> reconcile_interrupted_edits ctx);
    check "recovery missed one of the move parents" (receipts ctx = []);
    reconcile_interrupted_edits ctx;
    check "durable removal did not settle" (List.length (receipts ctx) = 1);
    ignore (Result.get_ok (undo_last_edit ctx ~rel_path:"a"));
    check "move/delete undo" (read root "a" = "original" && not (exists root "dir/b"));
    unchanged_on_retry ctx)

let sync_ancestors nth root =
  session root (fun ctx ->
    let rel_path = "d1/d2/a" in
    let create () = create_file ctx ~rel_path ~content:"value" in
    for _retry = 0 to 1 do
      check "unconfirmed ancestor allowed installation on retry"
        (fault ~nth create = Error (Sys_error Native.Io_error) &&
         not (exists root rel_path) && receipts ctx = [] && private_count root = 0)
    done;
    check "failed directory sync lost ancestor"
      (exists root (if nth=1 then "d1" else "d1/d2"));
    check "parent walk failed after restoration" (Result.is_ok (create ()) &&
      read root rel_path = "value" && List.length (receipts ctx) = 1));
  session root unchanged_on_retry

let sync_transaction ~rolling_back nth root =
  prepare root;
  session root (fun ctx ->
    let result = fault ~nth (fun () ->
      For_testing.edit_files_transaction ~operation_id:"model-operation"
        ?inject_fail_at_index:(if rolling_back then Some 2 else None)
        ~on_boundary:ignore ctx (edits ctx)) in
    check "transaction sync failure misclassified"
      (match result with Error (Durability_unconfirmed _) -> true | _ -> false);
    uncertain ctx;
    check "premature transaction settlement" (List.length (pending ctx) = 1 && private_count root = 3 &&
      transaction_outcome ctx = None));
  session root (fun ctx ->
    fault (fun () -> reconcile_interrupted_edits ctx);
    check "tx recovery missed sync" (pending ctx <> [] && receipts ctx = []);
    fault (fun () -> unchanged_on_retry ctx));
  recover root ~committed:(not rolling_back && nth = 3)

external sync_gate : int -> int = "test_sync_gate"

let wait_for_gate armed =
  let rec poll = function
    | 0 -> failwith "native operation was never reached"
    | n -> match sync_gate 0 with
      | state when state=armed -> Eio_unix.sleep 0.002; poll (n-1)
      | 2 -> ()
      | _ -> failwith "native operation stalled the owner" in
  poll 1000

let slow_read scenario root =
  write root "a" "read-baseline";
  session root (fun ctx ->
    let observation = ref None in
    let read_once () = observation := Some (read_file ctx ~rel_path:"a" ~max_bytes:64) in
    let pause () =
      wait_for_gate 6;
      Gc.compact ();
      check "read was journaled before native return" (count ctx "read_file"=0);
      if scenario=`Drift then ctx.generation <- ctx.generation+1 in
    ignore (sync_gate 6);
    (match scenario with
     | `Cancel ->
         let release, signal = Eio.Promise.create () in
         Eio.Switch.run (fun sw ->
           Eio.Fiber.fork ~sw (fun () ->
             Eio.Promise.await release; Eio_unix.sleep 0.01; ignore (sync_gate 2));
           Eio.Fiber.first read_once (fun () -> pause (); Eio.Promise.resolve signal ()))
     | `Read | `Drift -> Eio.Fiber.both read_once (fun () -> pause (); ignore (sync_gate 2)));
    check "worker outlived owner" (sync_gate 0=4);
    ignore (sync_gate 3);
    check "cancelled or stale read issued a whole-file observation" (match scenario,!observation with
      | `Cancel,None | `Drift,Some (Error Stale_basis) -> count ctx "read_file"=0
      | `Read,Some (Ok r) -> r.content="read-baseline" && count ctx "read_file"=1
      | _ -> false);
    check "no read permit after cancellation" (Result.is_ok (read_file ctx ~rel_path:"a" ~max_bytes:64)))

(* An interrupt during a non-interruptible file or directory sync must not allow
   another writer in, strand the worker or lose its observed outcome. *)
let slow_sync ~directory ~failure root =
  let armed = if directory then 1 else 7 in
  write root "a" "old";
  session root (fun ctx ->
    let e = member ctx "a" "new" and observed = ref None in
    let release, signal = Eio.Promise.create () in
    let install () =
      observed := Some (edit_file ctx ~lease:e.lease ~patch:e.patch) in
    let pause () =
      wait_for_gate armed;
      check "lock dropped during fsync" (Native.with_workspace_lock ctx.ws_handle
        ~unavailable:true (fun () -> false));
      check "premature settlement" (read root "a" = (if directory then "new" else "old") && ctx.generation = 0 &&
        receipts ctx = [] && count ctx "edit_admission.v1" = 1 && private_count root = 1);
      Gc.compact ();
      Eio.Promise.resolve signal () in
    let run () =
      ignore (sync_gate armed);
      Eio.Switch.run (fun sw ->
        Eio.Fiber.fork ~sw (fun () ->
          Eio.Promise.await release;
          Eio_unix.sleep 0.01;
          check "lock dropped after cancellation" (Native.with_workspace_lock ctx.ws_handle
            ~unavailable:true (fun () -> false));
          ignore (sync_gate 2));
        Eio.Fiber.first install pause;
        check "cancellation escaped the in-flight fsync" (sync_gate 0=4));
      ignore (sync_gate 3) in
    if failure then fault ~directory run else run ();
    if failure && not directory then
      check "file sync failure must leave the original intact"
        (!observed=Some (Error (Sys_error Native.Io_error)) && count ctx "edit_not_applied.v1"=1)
    else if failure then (
      check "lost failed sync result" (!observed = Some (Error (Sys_error Native.Durability_uncertain)));
      uncertain ctx)
    else check "installed file was not settled" (Option.fold ~none:false ~some:Result.is_ok !observed &&
        ctx.generation = 1 && List.length (receipts ctx) = 1));
  session root (fun ctx ->
    reconcile_interrupted_edits ctx;
    check "delayed fsync recovery" (if failure && not directory then
      receipts ctx=[] && read root "a"="old" && private_count root=0
      else List.length (receipts ctx) = 1 && read root "a" = "new");
    unchanged_on_retry ctx)

let sync_faults () =
  if not (fail_sync true 0) then print_endline "Host fsync injection unavailable on this linker"
  else (
    List.iter (fun scenario -> fixture (slow_read scenario)) [`Read;`Drift;`Cancel];
    List.iter (fun directory -> List.iter (fun failure -> fixture (slow_sync ~directory ~failure))
      [false;true]) [false;true];
    List.iter fixture [sync_edit; sync_create; sync_ancestors 1; sync_ancestors 2; sync_remove_or_move None 1;
      sync_remove_or_move (Some "dir/b") 1; sync_remove_or_move (Some "dir/b") 2];
    List.iter (fun nth -> fixture (sync_transaction ~rolling_back:false nth)) [1; 2; 3];
    List.iter (fun nth -> fixture (sync_transaction ~rolling_back:true nth)) [3; 4];
    print_endline "Host fsync failure and restart cases passed")

let run () =
  sync_faults ();
  List.iter fixture [invalid_native_names; failed_create; ambiguous_create; unproven_old_receipt; create_mode; modes; undo_retry;
                     transaction_review; transaction_stages; transaction_projection; oversized; unsupported; conflict; transaction_mode; rollback_conflict; inherited;
                     exact_recovery; private_rollback; damaged_undo; failed_admission; typed_settlement;
                     ignored_journal; failed_settlement "ABORT, 'database or disk is full'";
                     failed_settlement "IGNORE"; full_disk];
  List.iter (fun fault -> fixture (missing_preimage fault)) damage;
  List.iter (fun point -> fixture (fun root ->
    interrupt root (boundary_name point);
    recover root ~committed:(point = For_testing.After_write 2)))
    For_testing.[Before_write 0; After_write 0; Before_write 1; After_write 1;
                 Before_write 2; After_write 2; Before_rollback 1; After_rollback 1;
                 Before_rollback 0; After_rollback 0];
  List.iter (fun point -> fixture (fun root ->
    interrupt root "after-write-1";
    interrupt root ("recovery:" ^ boundary_name point);
    recover root ~committed:false))
    For_testing.[Before_rollback 1; After_rollback 1; Before_rollback 0; After_rollback 0];
  print_endline "Mutation safety and transaction restart regressions passed"

let () = Eio_main.run @@ fun env ->
  Laccolith_host.Native_worker.with_pool ~capacity:4 @@ fun () ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  match Sys.argv with
  | [|_; "--child"; root; point|] -> child root point
  | [|_; "--limited"; root|] -> session root (fun ctx ->
      check "storage exhaustion did not fail closed" (delete_file ctx ~rel_path:"large" = Error (Sys_error Native.Io_error)))
  | _ -> run ()
