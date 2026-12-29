open Laccolith_core.Types
open Laccolith_host
module Store = Laccolith_store
module W = Laccolith_verify.Worktree
module Native = Laccolith_sys
module Json = Yojson.Basic

let ( / ) = Filename.concat
let checks = ref 0
let check label condition = incr checks; if not condition then failwith label
let ok = function Ok x -> x | Error msg -> failwith msg
let sys = function Ok x -> x | Error e -> failwith (Native.error_to_string e)
let read path = In_channel.with_open_bin path In_channel.input_all
let write path bytes = Out_channel.with_open_bin path (fun ch -> output_string ch bytes)
let digest s = Content_digest.to_hex (Content_digest.of_string s)
let sid = "publication-session"
let base dir = dir / "repo"
let tree dir = dir / "checkout"
let original = "original text\n"
let updated = "reviewed text\n"
let added = "\000binary\255"
let git cwd args =
  let argv = Array.of_list ("git" :: "-c" :: "core.hooksPath=/dev/null" :: args) in
  let r = sys (Native.Proc.run ~cwd ~argv ~timeout_ms:5000 ~max_output_bytes:65536) in
  if r.exit_code <> 0 || r.timed_out || r.truncated then failwith r.stderr

let rec clean path =
  if (Unix.lstat path).st_kind <> Unix.S_DIR then Unix.unlink path else (
    Array.iter (fun name -> clean (path / name)) (Sys.readdir path);
    Unix.rmdir path)

let fixture f =
  let dir = Filename.temp_dir "lac-publish-" "" |> Unix.realpath in
  Fun.protect ~finally:(fun () -> clean dir) @@ fun () ->
  Unix.putenv "XDG_STATE_HOME" (dir / "state");
  let repo = base dir in
  Unix.mkdir repo 0o700;
  git repo ["init"; "-q"];
  write (repo / "a") original;
  write (repo / "b") "removed\n";
  write (repo / "note") "not a target\n";
  git repo ["add"; "--all"];
  git repo ["-c"; "user.name=fixture"; "-c"; "user.email=test@local"; "commit"; "-qm"; "fixture"];
  write (repo / "note") "unrelated\n";
  git repo ["add"; "note"];
  f dir

let session ?(session_id=sid) dir f =
  let owner = Session_owner.open_session ~workspace_root:(base dir) ~session_id in
  Fun.protect ~finally:(fun () -> Session_owner.close owner) (fun () -> f owner.ctx)

let entries (ctx : Workspace_tools.host_ctx) = Store.read_journal ctx.store ~session_id:ctx.session_id
let pending ctx = Publication.pending (entries ctx)
let create dir = ok (W.create ~repo_root:(base dir) ~target_dir:(tree dir))
let edit (lease : W.lease) =
  write (lease.path / "a") updated;
  Unix.chmod (lease.path / "a") 0o755;
  git lease.path ["add"; "a"];
  Unix.unlink (lease.path / "b");
  write (lease.path / "new file") added;
  ok (W.diff lease)

let before dir = read (dir / "a") = original && (Unix.stat (dir / "a")).st_perm = 0o644 &&
  read (dir / "b") = "removed\n" && not (Sys.file_exists (dir / "new file"))
let after dir = read (dir / "a") = updated && (Unix.stat (dir / "a")).st_perm = 0o755 &&
  not (Sys.file_exists (dir / "b")) && read (dir / "new file") = added

let locked root f =
  let ws = sys (Native.open_workspace root) in
  Fun.protect ~finally:(fun () -> ignore (Native.close_workspace ws)) @@ fun () ->
  check ("fixture lock: " ^ root) (Native.with_workspace_lock ws ~unavailable:false (fun () -> f (); true))

let inspect_admission (e : Store.journal_entry) patch_digest =
  let open Json.Util in
  let plan = Json.from_string e.payload |> member "plan" in
  check "reviewed patch digest" (e.kind = "publication_admitted.v1" &&
    (plan |> member "patch_digest" |> to_string) = patch_digest);
  let targets = plan |> member "targets" |> to_list in
  let image bytes mode = `Assoc ["digest", `String (digest bytes); "mode", `Int mode] in
  let target name pre post = `Assoc ["path", `String name; "before", pre; "after", post] in
  check "complete reviewed bytes and ordinary modes, not file bodies" (targets = [
    target "a" (image original 0o644) (image updated 0o755);
    target "b" (image "removed\n" 0o644) `Null;
    target "new file" `Null (image added 0o644)] && not (String.contains e.payload '\000'))

let settled ctx state =
  check ("one settlement: " ^ state) (pending ctx = [] && match entries ctx with
    | [_; s] -> s.kind = "publication_settled.v1" &&
        Json.Util.member "state" (Json.from_string s.payload) = `String state
    | _ -> false);
  let journal = entries ctx in
  Publication.recover ctx;
  check "settlement is idempotent" (entries ctx = journal)

let normal dir = session dir @@ fun ctx ->
  let lease = create dir in
  check "empty plan has no admission" (not (ok (Publication.publish ctx lease ~approved_patch:"")).applied
    && entries ctx = []);
  let approved_patch = edit lease in
  let publish () = Publication.publish ctx lease ~approved_patch in
  check "stale approval" (Result.is_error (Publication.publish ctx lease ~approved_patch:""));
  session ~session_id:"foreign" dir (fun other ->
    check "wrong workspace identity" (Result.is_error (Publication.publish
      {other with workspace_id=Id.workspace "other"} lease ~approved_patch) && entries other = []));
  List.iter (fun root -> locked root (fun () -> check "busy" (Result.is_error (publish ()))))
    [base dir; tree dir];
  check "no durable effect on refusal" (before (base dir) && entries ctx = []);
  let r = ok (publish ()) in
  check "ordinary publish preserves dirty base and checkout" (r.applied && r.files_changed = 3 &&
    after (base dir) && after (tree dir) && read (base dir / "note") = "unrelated\n");
  inspect_admission (List.hd (entries ctx)) (digest approved_patch);
  settled ctx "installed";
  let rows = entries ctx in
  let prefix, pending = Recovery.extend Recovery.empty rows in
  let _,repeated = Recovery.extend prefix rows in
  check "publication ID reused across a checkpoint"
    (pending = [] && repeated<>[] && repeated=Recovery.pending (rows @ rows))

(* The fixture interposes only the real base installation. The publisher runs
   in a separate process with its own SQLite domain and is killed, not closed.
   Scratch files left by SIGKILL stay inside this disposable fixture. *)
let interrupt dir boundary =
  Filename.set_temp_dir_name dir;
  session dir @@ fun ctx ->
  let lease = create dir in
  let approved_patch = edit lease in
  write (dir / "digest") (digest approved_patch);
  let real = Filename.quote (Native.Proc.executable "git") in
  let script = dir / "git" in
  let action = match boundary with
    | "before" | "alive" -> ":"
    | "partial" -> real ^ " \"$@\" --include=a"
    | "after" -> real ^ " \"$@\""
    | _ -> failwith "invalid boundary" in
  (* Keep fd 3 open past the old 100 ms grace period even after release. *)
  let wait = if boundary <> "alive" then "" else Printf.sprintf
    "i=0; while [ ! -f %s ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i+1)); done\n\
     sleep 0.35\n"
    (Filename.quote (dir / "release")) in
  write script (Printf.sprintf {|#!/bin/sh
set -eu
if [ "$PWD" = %s ]; then
  case " $* " in
    *' apply --whitespace=nowarn /'*)
      %s
      kill -KILL %d
      %s
      exit 0;;
  esac
fi
exec %s "$@"
|} (Filename.quote (base dir)) action (Unix.getpid ()) wait real);
  Unix.chmod script 0o700;
  Unix.putenv "PATH" (dir ^ ":" ^ Sys.getenv "PATH");
  ignore (ok (Publication.publish ctx lease ~approved_patch));
  failwith "missed interruption"

let rec waitpid_retry pid =
  try Unix.waitpid [] pid
  with Unix.Unix_error (Unix.EINTR, _, _) -> waitpid_retry pid

(* waitpid observes the publisher, but its installer inherited the base lock.
   Wait on that lock before injecting independent contention or editing files.
   Never retry the publication or the recovery being tested. *)
let await_installer dir boundary =
  let ws = sys (Native.open_workspace (base dir)) in
  Fun.protect ~finally:(fun () -> ignore (Native.close_workspace ws)) @@ fun () ->
  let rec wait remaining =
    if Native.with_workspace_lock ws ~unavailable:false (fun () -> true) then ()
    else if remaining = 0 then failwith ("installer retained base lock: " ^ boundary)
    else (Unix.sleepf 0.01; wait (remaining - 1)) in
  wait 500

let crash boundary dir =
  let exe = Sys.executable_name in
  let pid = Unix.create_process exe [|exe; "--interrupt"; dir; boundary|] Unix.stdin Unix.stdout Unix.stderr in
  check ("SIGKILL: " ^ boundary) (snd (waitpid_retry pid) = Unix.WSIGNALED Sys.sigkill);
  if boundary <> "alive" then await_installer dir boundary;
  session dir (fun ctx ->
    check "admission committed before installation" (List.length (pending ctx) = 1);
    inspect_admission (List.hd (entries ctx)) (read (dir / "digest")))

let interrupted boundary dir =
  crash boundary dir;
  session dir @@ fun ctx ->
  let id = pending ctx in
  let unresolved () = Publication.recover ctx; check "busy recovery remains pending" (pending ctx = id) in
  if boundary = "alive" then (
    unresolved ();
    write (dir / "release") "go";
    await_installer dir boundary);
  List.iter (fun root -> locked root unresolved) [tree dir; base dir];
  Publication.recover ctx;
  let installed = boundary = "after" in
  settled ctx (if installed then "observed_after" else "observed_before");
  check "no reapply or cleanup" ((if installed then after else before) (base dir) && after (tree dir));
  check "observation grants no undo" (Store.list_edit_receipts ctx.store ~session_id:sid = [])

let ambiguous boundary change dir =
  crash boundary dir;
  change dir;
  session dir @@ fun ctx ->
  let ids = pending ctx in
  Publication.recover ctx;
  Publication.recover ctx;
  check "unresolved state survives restart" (ids <> [] && pending ctx = ids);
  check "checkout preserved" (Sys.file_exists (tree dir) || Sys.file_exists (dir / "retained"))

let corrupt dir =
  crash "before" dir;
  session dir @@ fun ctx ->
  let e = List.hd (entries ctx) in
  let alter payload = {e with payload} in
  let bad = alter "{}" in
  let forged = {e with kind="publication_settled.v1"} in
  let future = {e with kind="publication_admitted.v2"} in
  let changed = Json.from_string e.payload |> Json.Util.to_assoc
      |> List.map (function "plan", _ -> "plan", `Assoc [] | field -> field) in
  List.iter (fun rows -> check "malformed, duplicate and unmatched records do not settle"
    (Publication.pending rows <> [])) [[bad]; [future]; [e;e]; [e;forged]; [alter (Json.to_string (`Assoc changed))]];
  ignore (Store.fork_session ctx.store ~from_session_id:sid ~new_session_id:"fork"
            ~workspace_root:(base dir) ~max_seq:None);
  session ~session_id:"fork" dir (fun fork ->
    Publication.recover fork;
    check "no recovery against a fork" (pending fork <> [] && List.length (entries fork) = 1));
  Store.append_event ctx.store ~session_id:sid ~kind:e.kind ~payload:e.payload;
  Publication.recover ctx;
  check "duplicate admissions are ambiguous" (pending ctx <> [] && List.length (entries ctx) = 2);
  let next = ok (W.create ~repo_root:(base dir) ~target_dir:(dir / "next")) in
  let approved_patch = edit next in
  check "block a second publication in an unresolved session" (Result.is_error
    (Publication.publish ctx next ~approved_patch) && before (base dir) && List.length (entries ctx) = 2)

let storage_failure kind fault dir =
  let db_path = Workspace_state.db_path ~workspace_root:(base dir) in
  let sql query =
    let db = Native.Sqlite.open_db db_path in
    Fun.protect ~finally:(fun () -> Native.Sqlite.close_db db) (fun () ->
      Native.Sqlite.exec db ~sql:query ~params:[||]) in
  session dir (fun ctx ->
    let lease = create dir in
    let approved_patch = edit lease in
    sql (Printf.sprintf "CREATE TRIGGER refuse BEFORE INSERT ON journal_events WHEN NEW.kind='%s' BEGIN SELECT RAISE(%s); END" kind fault);
    check "journal failure is not success" (Result.is_error (Publication.publish ctx lease ~approved_patch));
    if kind = "publication_admitted.v1" then
      check "failed admission writes nothing" (entries ctx=[] && before (base dir))
    else check "lost settlement stays pending" (pending ctx <> [] && after (base dir));
    sql "DROP TRIGGER refuse");
  if kind = "publication_settled.v1" then session dir (fun ctx ->
    Publication.recover ctx; settled ctx "observed_after")

let run () =
  fixture normal;
  List.iter (fun boundary -> fixture (interrupted boundary)) ["before"; "after"; "alive"];
  fixture (ambiguous "partial" (fun d -> check "only the first target installed"
    (read (base d / "a") = updated && Sys.file_exists (base d / "b"))));
  List.iter (fun change -> fixture (ambiguous "after" change)) [
    (fun d -> Unix.chmod (base d / "a") 0o750);
    (fun d -> Unix.chmod (tree d / "a") 0o750);
    (fun d -> write (tree d / "extra") "not reviewed");
    (fun d -> write (tree d / "a") "drift");
    (fun d -> git (base d) ["add"; "a"]);
    (fun d -> write (tree d / "a") "staged"; git (tree d) ["add"; "a"]; write (tree d / "a") updated);
    (fun d -> Unix.rename (tree d) (d / "retained"));
    (fun d -> let marker = tree d / ".git" in Unix.rename marker (d / "old"); write marker (read (d / "old")))];
  fixture (ambiguous "before" (fun d -> write (base d / "b") "not the preimage"));
  fixture corrupt;
  List.iter (fun kind -> List.iter (fun fault -> fixture (storage_failure kind fault))
    ["ABORT,'refused'"; "IGNORE"]) ["publication_admitted.v1"; "publication_settled.v1"];
  Printf.printf "Publication regressions: %d checks passed\n" !checks

let () =
  ignore (Unix.umask 0o022);
  Eio_main.run @@ fun env ->
  Laccolith_host.Native_worker.with_pool ~capacity:4 @@ fun () -> Store.with_runtime env#domain_mgr @@ fun () ->
  match Sys.argv with
  | [|_; "--interrupt"; dir; boundary|] -> interrupt dir boundary
  | _ -> run ()
