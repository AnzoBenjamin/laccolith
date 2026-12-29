open Laccolith_core
open Laccolith_core.Types
open Laccolith_verify

let checks = ref 0
let check name assertion =
  incr checks;
  if not assertion then failwith ("failed: " ^ name)

let ok = function Ok x -> x | Error msg -> failwith msg
let sys = function Ok x -> x | Error e -> failwith (Laccolith_sys.error_to_string e)
let ( / ) = Filename.concat
let write path data = Out_channel.with_open_bin path (fun oc -> output_string oc data)
let read path = In_channel.with_open_bin path In_channel.input_all
let mkdir path = Unix.mkdir path 0o700
let rec cleanup path =
  match Unix.lstat path with
  | {st_kind=Unix.S_DIR; _} ->
      Array.iter (fun f -> cleanup (path / f)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

let sandbox_checks root =
  let workspace_root = root / "sandbox-injection" in
  mkdir workspace_root;
  let policy : Sandbox.policy =
    { workspace_root; writable = true; allow_network = false }
  in
  let injected = Sandbox.Bwrap "/usr/bin/true" in
  check "an injected executable cannot impersonate a qualified sandbox"
    (match Sandbox.qualified (Some injected) with
     | Sandbox.Unavailable _ -> true
     | backend -> Printf.eprintf "Injected backend result: %s\n%!" (Sandbox.backend_to_string backend); false);
  check "run_sandboxed independently rejects an unqualified injected backend"
    (match Sandbox.run_sandboxed ~backend:injected ~policy ~argv:[| "/usr/bin/true" |]
             ~timeout_ms:1000 ~max_output_bytes:1024 () with
     | Error (`Unavailable _) -> true
     | Ok _ | Error (`Sys _) | Error `Cancelled | Error (`Cleanup_unconfirmed _) -> false);
  check "immutable execution rejects a substitute wrapper"
    (match Sandbox.run_dune ~should_cancel:(fun () -> false)
             ~bin:"/usr/bin/true" ~source:workspace_root ~image:workspace_root ~scratch:workspace_root
             ~argv:["/usr/bin/true"] ~timeout_ms:1000 ~max_output_bytes:1024 with
     | Error (`Unavailable _) -> true
     | Ok _ | Error (`Sys _) | Error `Cancelled | Error (`Cleanup_unconfirmed _) -> false);
  let backend = Sandbox.detect () in
  Printf.printf "Sandbox observation probe: %s\n%!" (Sandbox.backend_to_string backend);
  let observed = sys (run_profile ~require_sandbox:true ~cwd:workspace_root
      ~postimage_digest:(workspace_tree_digest ~root:workspace_root)
      ~profile:(ok (profile_of_args ["/bin/sh"; "-c"; "printf observed"])) ()) in
  match backend with
  | Cleanup_unconfirmed _ ->
      check "unconfirmed qualification blocks command execution"
        (observed.decision.status = Uncertain && not observed.receipt.cleanup_observed)
  | Unavailable _ ->
      check "unavailable backend cannot run the observation unsandboxed"
        (observed.decision.status = Unavailable && observed.stdout = "")
  | Bwrap bin | Seatbelt bin ->
      let sandboxed args = sys (run_profile ~require_sandbox:true ~cwd:workspace_root
        ~postimage_digest:(workspace_tree_digest ~root:workspace_root)
        ~profile:(ok (profile_of_args args)) ()) in
      let absent = sandboxed ["no-such-laccolith-observation"] in
      check "a missing checker is not a failing sandbox wrapper"
        (absent.launch=Some Missing && absent.decision.status=Unavailable &&
         replay_matches absent.receipt absent.replay);
      let ordinary = sandboxed ["sh";"-c";"exit 127"] in
      check "sandbox preserves an actual exit of 127"
        (ordinary.launch=Some Executed && ordinary.decision.status=Blocked && ordinary.exit_code=127);
      (match backend with
       | Bwrap _ ->
           let script = workspace_root / "script" in
           let check_script text =
             write script text;
             Unix.chmod script 0o700;
             sandboxed ["./script"] in
           let missing = check_script "#!/no-such-laccolith-interpreter\n" in
           check "the sandbox wrapper cannot stand in for a checker with an absent interpreter"
             (missing.launch=Some Exec_failed && missing.decision.status=Unavailable &&
              missing.receipt.cleanup_observed && replay_matches missing.receipt missing.replay);
           let invalid = check_script "printf 'unexpected fallback'\n" in
           check "a non-executable format never falls back to a shell inside the sandbox"
             (invalid.launch=Some Exec_failed && invalid.decision.status=Unavailable && invalid.stdout="");
           let denied = check_script "#!/bin/sh\n[ ! -e /proc/self/fd/3 ] || exit 10\nprintf 'exec failed' >&2\nexit 126\n" in
           check "the checker cannot inherit the launch channel or change status with stderr"
             (denied.launch=Some Executed && denied.decision.status=Blocked && denied.exit_code=126 &&
              denied.stderr="exec failed" && replay_matches denied.receipt denied.replay);
           let outside = root / "host-only" in
           write outside "#!/bin/sh\nexit 0\n"; Unix.chmod outside 0o700;
           let hidden = sandboxed [outside] in
           check "an executable missing inside the sandbox is unavailable even when visible to the host"
             (hidden.launch=Some Missing && hidden.decision.status=Unavailable)
       | _ -> ());
      let open Yojson.Basic.Util in
      let prefix = Yojson.Basic.from_string observed.replay |> member "scope_inputs"
        |> member "sandbox_prefix" |> to_list |> List.map to_string in
      let policy = {policy with workspace_root="{stage}"} in
      check "a qualified sandbox can observe a command without upgrading its evidence"
        (observed.stdout = "observed" && observed.decision.status = Satisfied
         && observed.receipt.level = Observed
         && observed.sandbox_backend = Some (Sandbox.backend_to_string backend)
         && List.mem bin prefix && Ok prefix = Sandbox.observation_prefix ~backend ~policy
         && replay_matches observed.receipt observed.replay)

let verification root =
  let run args =
    sys (run_profile ~cwd:root ~postimage_digest:(workspace_tree_digest ~root)
           ~profile:(ok (profile_of_args args)) ())
  in
  let restored_status (receipt : Evidence.receipt) =
    let r = Journal_codec.encode_receipt receipt |> Journal_codec.decode_receipt |> ok in
    (Evidence.reduce_claim ~claim:(Option.get (Evidence.claim_of_receipt r))
       ~current_postimage_digest:(workspace_tree_digest ~root) ~receipts:[r]).status
  in
  write (root / "input") "original\n";
  Unix.chmod (root / "input") 0o640;
  let basis = workspace_tree_digest ~root in
  Unix.chmod (root / "input") 0o600;
  check "manifest binds non-executable mode changes"
    (not (Content_digest.equal basis (workspace_tree_digest ~root)));
  let probe : Laccolith_sys.Proc.outcome =
    { launch=Executed; stdout_omitted=0; stderr_omitted=0; capture_error=false;
      exit_code=0; timed_out=false; truncated=false; cleanup_observed=true;
      stdout=""; stderr="" } in
  check "successful probe admits a check" (Sandbox.check_dune_probe probe ~cancelled:false = Ok ());
  check "clean cancellation stops before the check"
    (Sandbox.check_dune_probe probe ~cancelled:true = Error `Cancelled);
  List.iter (fun out ->
    check "a failed or timed out clean probe leaves the boundary unavailable"
      (match Sandbox.check_dune_probe out ~cancelled:false with
       | Error (`Unavailable _) -> true | _ -> false))
    [{probe with exit_code=3}; {probe with timed_out=true; exit_code=(-1)}];
  let check_unconfirmed (out : Laccolith_sys.Proc.outcome) cancelled =
    let out = {out with cleanup_observed=false} in
    match Sandbox.check_dune_probe out ~cancelled with
    | Error (`Cleanup_unconfirmed failure) ->
        let sandbox_backend = Sandbox.Cleanup_unconfirmed failure in
        let r = sys (run_profile ~sandbox_backend ~should_cancel:(fun () -> cancelled)
            ~cwd:root ~postimage_digest:(workspace_tree_digest ~root)
            ~profile:(ok (profile_of_args ["--profile"; "test"])) ()) in
        check "missing probe cleanup survives cancellation, timeout, exit status and replay"
          (r.receipt.verdict = Uncertain && r.decision.status = Uncertain &&
           not r.receipt.cleanup_observed && r.exit_code = out.exit_code &&
           r.timed_out = out.timed_out && r.truncated = out.truncated &&
           restored_status r.receipt = Uncertain && replay_matches r.receipt r.replay)
    | _ -> failwith "probe discarded unconfirmed cleanup" in
  check_unconfirmed probe false;
  check_unconfirmed {probe with exit_code=17; truncated=true} false;
  check_unconfirmed {probe with exit_code=(-1); timed_out=true} false;
  check_unconfirmed {probe with exit_code=(-1)} true;
  let cancel_test ~during_run =
    let running = ref false in
    let on_progress msg = if String.starts_with ~prefix:"Running " msg then running := true in
    let should_cancel () = not during_run || !running in
    let result = sys (run_profile ~should_cancel ~on_progress ~cwd:root
        ~postimage_digest:(workspace_tree_digest ~root)
        ~profile:(ok (profile_of_args ["/bin/sleep"; "4"])) ()) in
    check "cancellation gives a replayable non-passing receipt, distinct from timeout"
      (!running = during_run && result.receipt.verdict = Cancelled &&
       result.receipt.cleanup_observed && not result.timed_out &&
       restored_status result.receipt = Cancelled && replay_matches result.receipt result.replay)
  in
  cancel_test ~during_run:false;
  cancel_test ~during_run:true;
  let pass = run ["true"] in
  check "fresh observed success survives codec" (restored_status pass.receipt = Satisfied);
  let staged = run ["sh"; "-c"; "printf changed > input; printf observed"] in
  check "changing staged inputs preserves facts and makes result stale"
    (staged.decision.status = Stale && staged.exit_code = 0 && staged.stdout = "observed"
     && read (root / "input") = "original\n");
  check "staged input mutation cannot mint a reusable passing receipt"
    (restored_status staged.receipt <> Satisfied);
  let source = run ["sh"; "-c";
    {|printf changed > "$1"; printf kept; printf diagnostic >&2; exit 23|};
    "sh"; root / "input"] in
  check "source mutation does not replace a real process outcome with synthetic skipped"
    (source.decision.status = Stale && source.exit_code = 23 && not source.timed_out
     && source.receipt.cleanup_observed && source.stdout = "kept"
     && source.stderr = "diagnostic" && source.receipt.verdict = Failed);
  write (root / "input") "original\n";
  let success = run ["sh"; "-c"; {|printf changed > "$1"; exit 0|}; "sh"; root / "input"] in
  write (root / "input") "original\n";
  check "restoring the source cannot un-revoke the stale success"
    (success.decision.status = Stale && success.exit_code = 0
     && restored_status success.receipt <> Satisfied);
  let sandbox = Filename.temp_dir "laccolith-regression-stage-" "" |> Unix.realpath in
  let previous = Filename.get_temp_dir_name () in
  Fun.protect ~finally:(fun () -> Filename.set_temp_dir_name previous; cleanup sandbox) (fun () ->
    Filename.set_temp_dir_name sandbox;
    let replaced = run ["sh"; "-c"; {|dir=$PWD; mv "$dir" "$dir.old" && mkdir "$dir" && printf foreign > "$dir/foreign" && printf %s "$dir"|}] in
    check "cleanup preserves a substituted directory and reports incomplete cleanup"
      (Filename.dirname replaced.stdout = sandbox && read (replaced.stdout / "foreign") = "foreign"
       && not replaced.receipt.cleanup_observed && replaced.receipt.verdict = Uncertain
       && replaced.decision.status = Uncertain && replaced.receipt.revoked));
  check "missing command is unavailable"
    ((run ["nonexistent_laccolith_engine"]).decision.status = Unavailable);
  let arbitrary = { (ok (profile_of_args ["--profile";"test"])) with
    argv=[|"sh"; "-c"; "printf changed > input && printf 'original\\n' > input"|] } in
  let restored = sys (run_profile ~cwd:root ~postimage_digest:(workspace_tree_digest ~root)
                        ~profile:arbitrary ()) in
  let receipt = Journal_codec.encode_receipt restored.receipt |> Journal_codec.decode_receipt |> ok in
  check "a caller-supplied validation label cannot upgrade a transient rewrite"
    (restored.exit_code = 0 && receipt.level = Observed &&
     (Evidence.reduce_claim ~claim:{claim_id=Id.claim "validation"; required_level=Validated;
       required_purpose=Test;required_obligations=["@runtest"];
       required_engine=receipt.engine; required_scope=receipt.scope}
       ~current_postimage_digest:(workspace_tree_digest ~root) ~receipts:[receipt]).status <> Satisfied);
  let environment = run ["/usr/bin/env"] in
  check "replay binds the actual clean environment, not the parent environment"
    (String.split_on_char '\n' environment.stdout |> List.for_all (fun binding ->
      binding = "" || String.split_on_char '"' environment.replay |> List.mem binding));
  let previous_path = Sys.getenv "PATH" in
  Fun.protect ~finally:(fun () -> Unix.putenv "PATH" previous_path) (fun () ->
    Unix.putenv "PATH" ("/no-such-path:" ^ previous_path);
    check "a changed environment changes scope even with the same executable"
      ((run ["true"]).receipt.scope <> pass.receipt.scope))

(* Selection is frozen before dispatch. Supply an unavailable backend to
   exercise the selector on every platform without trusting shell output. *)
let selection_checks root =
  let cwd = root / "selection" in
  mkdir cwd;
  write (cwd / "dune-project") "(lang dune 3.16)\n";
  let profile = ok (profile_of_args []) in
  let select ?(implementation_paths=[]) text =
    write (cwd / "dune") text;
    let result = sys (run_profile ~cwd ~implementation_paths ~profile
      ~postimage_digest:(workspace_tree_digest ~root:cwd) ~sandbox_backend:(Unavailable "fixture") ()) in
    check "selection cannot upgrade missing execution"
      (result.decision.status=Unavailable && result.launch=None && replay_matches result.receipt result.replay);
    let open Yojson.Basic.Util in
    Yojson.Basic.from_string result.replay |> member "scope_inputs" |> member "case_selection" |> member "actions" in
  let direct = "(rule (alias runtest) (action (run true)))\n" in
  let selected count stanzas = match select stanzas with
    | `List actions -> List.length actions=count
    | _ -> false in
  check "test and tests expand to independent actions"
    (selected 4 (direct ^ "(test (name foo)) (tests (names bar baz))"));
  check "disabled actions are not selected"
    (selected 0 "(test (name foo) (enabled_if false)) (rule (alias runtest) (enabled_if false) (action (run true)))");
  check "implementation declarations cannot mask test modules"
    (select ~implementation_paths:["case_one.ml"] "(test (name case_one))" = `Null);
  List.iter (fun other -> check ("unsupported selection must not disappear: " ^ other)
    (select (direct ^ other)=`Null))
    ["(library (name demo) (inline_tests))"; "(rule (aliases runtest more) (action (run false)))";
     "(rule (alias runtest) (deps (alias second)) (action (run true)))";
     "(test (name extra) (deps (alias_rec nested)))";
     "(rule (alias runtest) (deps (:tests (alias extra))) (action (run true)))";
     "(alias (name runtest) (deps (alias more)))"; "(dynamic_include generated.inc)";
     "(include other.inc)"; "(subdir nested (test (name nested)))"; "(cram)";
     "(rule (alias runtest) (action (progn (run true) (run false))))";
     "(rule (alias runtest) (enabled_if (= %{profile} dev)) (action (run true)))";
     "(test (name custom) (action (run %{test} arg)))"; "(test (name unfinished)";
     "(dirs :standard \\ hidden)"; "(future_test_selector (name runtest))"];
  mkdir (cwd / "nested.t"); write (cwd / "nested.t" / "run.t") "  $ echo one\n";
  check "directory cram selection is unknown" (select direct=`Null)

let immutable_checks root =
  let cwd = root / "immutable" in
  mkdir cwd;
  write (cwd / "dune-project") "(lang dune 3.0)\n";
  write (cwd / "input") "pristine\n";
  write (cwd / "demo.opam.locked") "locked version\n";
  let rule script =
    write (cwd / "dune")
      "(rule (alias runtest) (deps check.sh input) (action (run sh check.sh)))\n";
    write (cwd / "check.sh") ("set -eu\n" ^ script ^ "\n") in
  let profile = ok (profile_of_args ["--profile"; "test"]) in
  let run ?sandbox_backend profile = sys (run_profile ?sandbox_backend ~cwd
    ~postimage_digest:(workspace_tree_digest ~root:cwd) ~profile ()) in
  rule "grep -qx pristine input && printf scratch > writable-output";
  let refused backend =
    let r = run ~sandbox_backend:backend profile in
    r.decision.status = Unavailable && r.receipt.verdict = Unavailable in
  check "missing immutable boundary refuses validation without a writable fallback"
    (refused (Unavailable "fixture"));
  check "a successful unrelated executable cannot impersonate a sandbox"
    (refused (Bwrap "/usr/bin/true"));
  let observed = run (ok (profile_of_args ["dune"; "runtest"])) in
  if observed.exit_code <> 0 then
    Printf.eprintf "Dune observation exited %d: %s\n%!" observed.exit_code observed.stderr;
  check "an arbitrary Dune command remains an unsandboxed observation, not built-in validation"
    (observed.exit_code = 0 && observed.receipt.level = Observed
     && observed.sandbox_backend = None);
  match Sandbox.detect () with
  | Cleanup_unconfirmed _ ->
      check "unfinished sandbox qualification cannot validate"
        ((run profile).decision.status = Uncertain)
  | Seatbelt _ | Unavailable _ ->
      check "no qualified immutable adapter, no successful validation"
        ((run profile).decision.status = Unavailable)
  | Bwrap _ ->
      let previous = Sys.getenv "PATH" in
      let tools = root / "only-dune" in
      mkdir tools;
      Unix.symlink (Laccolith_sys.Proc.executable "dune") (tools / "dune");
      let missing = Fun.protect ~finally:(fun () -> Unix.putenv "PATH" previous) (fun () ->
        Unix.putenv "PATH" tools;run profile) in
      check "unidentified runtime never validates, even on zero exit"
        (missing.decision.status=Unavailable && missing.decision.achieved_level<>Validated &&
         replay_matches missing.receipt missing.replay &&
         not (replay_matches {missing.receipt with verdict=Passed} missing.replay));
      let passed = run profile in
      if passed.decision.status <> Satisfied then failwith ("Dune sandbox: " ^ passed.stderr);
      check "real Dune writes outputs outside the read-only source"
        (passed.receipt.level = Validated && passed.receipt.cleanup_observed
          && not (Sys.file_exists (cwd / "_build")));
      check "coverage is a completed action, independent of stdout"
        (match passed.receipt.coverage with Complete {executed=1;passed=1;_} -> true | _ -> false);
      let original_rule = read (cwd / "dune") in
      write (cwd / "dune") ("(rule (alias second) (action (run sh -c \"echo second\")))\n" ^
        "(rule (alias runtest) (deps (alias second)) (action (run true)))\n");
      let indirect = run profile in
      check "a successful target with indirect alias actions cannot claim only its last action"
        (indirect.exit_code=0 && indirect.receipt.coverage=Unknown && indirect.decision.status=Incomplete &&
         replay_matches indirect.receipt indirect.replay);
      write (cwd / "dune") original_rule;
      let replace_actions actions = match Yojson.Basic.from_string passed.replay with
        | `Assoc fields -> Yojson.Basic.to_string (`Assoc (List.map (function
            | "actions",_ -> "actions",actions | field -> field) fields))
        | _ -> assert false in
      let partial = replace_actions (`List []) and absent = replace_actions `Null in
      let weakened coverage replay =
        let r = {passed.receipt with coverage} in
        not (replay_matches passed.receipt replay) && replay_matches r replay &&
        (Evidence.reduce_claim ~claim:(Option.get (Evidence.claim_of_receipt r))
          ~current_postimage_digest:r.postimage_digest ~receipts:[r]).status=Incomplete in
      check "missing action cannot replay complete selection"
        (weakened (Partial ["incomplete or different Dune actions"]) partial);
      check "missing trace cannot replay complete selection"
        (weakened (Coverage_unavailable "Dune action trace unavailable") absent);
      let receipt = Journal_codec.encode_receipt passed.receipt |> Journal_codec.decode_receipt |> ok in
      let runtime_identity = Yojson.Basic.from_string passed.replay
        |> Yojson.Basic.Util.member "scope_inputs"
        |> Yojson.Basic.Util.member "runtime_identity" in
      check "validated replay captures native runtime identity"
        (Yojson.Basic.Util.member "status" runtime_identity = `String "captured"
         && Yojson.Basic.Util.member "files" runtime_identity
            |> Yojson.Basic.Util.to_list |> List.length > 0);
      (* Recompute the scope over a structurally inconsistent record. This
         exercises the replay policy independently of a digest mismatch. *)
      let module J = Yojson.Basic in
      let set key value obj = `Assoc (List.map (fun (k,v) -> k,if k=key then value else v) (J.Util.to_assoc obj)) in
      let original = J.from_string passed.replay in
      let metadata = J.Util.member "scope_inputs" original in
      let changed key value =
        let fields = set "scope_inputs" (set key value metadata) original in
        let encoded = J.to_string (`Assoc (List.remove_assoc "actions" (J.Util.to_assoc fields))) in
        let scope = Content_digest.(to_hex (of_string encoded)) in
        replay_matches {receipt with scope} (J.to_string fields) in
      check "scope control must reproduce the original positive case" (changed "runtime_identity" runtime_identity);
      let files = J.Util.member "files" runtime_identity |> J.Util.to_list in
      let image files = changed "runtime_identity" (set "files" (`List files) runtime_identity) in
      let target f = J.Util.member "target" f in
      let alter_tool f = if target f = `String "/tools/dune" then
          set "dependencies" (`List [`String "/not/in/this/runtime"]) f else f in
      check "missing runtime dependency cannot replay as complete" (not (image (List.map alter_tool files)));
      check "a missing inner launch relay cannot support a validated receipt"
        (not (image (List.filter (fun f -> target f <> `String "/tools/laccolith-exec") files)));
      check "duplicate runtime targets invalidate the image" (not (image (List.hd files :: files)));
      check "an unidentified launcher cannot validate" (not (changed "runtime_dependencies" (`List [])));
      check "a different invocation cannot validate the same built-in purpose"
        (not (changed "argv" (`List [`String "/tools/dune"; `String "--version"])));
      check "a different request cannot validate the same built-in purpose"
        (not (changed "requested_argv" (`List [`String "true"])));
      check "missing test target cannot discharge the runtest obligation"
        (not (changed "case_selection" (set "target" `Null (J.Util.member "case_selection" metadata))));
      let fields = String.split_on_char '"' passed.replay in
      check "replay carries manifest, locks, checker, selection, environment and boundary"
        (List.for_all (fun field -> List.mem field fields)
          ["input"; "demo.opam.locked"; "dependency_lock"; "dune"; "check.sh"; "@runtest";
           "LANG=C"; "--build-dir"; "/src"; Content_digest.(to_hex (of_string "locked version\n"))]
         && replay_matches receipt passed.replay && not (replay_matches receipt "{}"));
      write (cwd / "demo.opam.locked") "different version\n";
      let changed = run profile in
      check "changed dependency is distinguishable; old receipt replays without the old tree"
        (changed.decision.status = Satisfied && changed.receipt.scope <> receipt.scope
         && replay_matches receipt passed.replay && not (replay_matches receipt changed.replay));
      rule "printf temporary > /src/input\nprintf 'pristine\\n' > /src/input";
      let blocked = run profile in
      check "a Dune action requiring a transient staged rewrite fails instead of validating"
        (blocked.decision.status = Blocked && blocked.exit_code <> 0
         && read (cwd / "input") = "pristine\n");
      rule "grep -qx pristine /src/input\nif (printf temporary > /src/input) 2>/dev/null; then exit 9; fi\nif (printf created > /src/new) 2>/dev/null; then exit 10; fi\nprintf scratch > /tmp/ok";
      check "readable source, denied rewrite and creation, writable private scratch"
        ((run profile).decision.status = Satisfied)

let comparison root =
  let baseline_cwd = root / "baseline" and candidate_cwd = root / "candidate" in
  let both f = List.iter f [baseline_cwd; candidate_cwd] in
  both mkdir;
  both (fun dir ->
      write (dir / "check.sh") "grep -qx pass main.ml\n";
      write (dir / "fixture.txt") "case\n");
  write (baseline_cwd / "main.ml") "fail\n";
  write (candidate_cwd / "main.ml") "pass\n";
  let cancellation trigger =
    let cancelled = ref false in
    let on_progress text = if text=trigger then cancelled := true in
    sys (compare_baseline_candidate ~on_progress ~should_cancel:(fun () -> !cancelled)
      ~baseline_cwd ~candidate_cwd ~profile:(ok (profile_of_args ["true"])) ()) in
  let early = cancellation "Verifying baseline" in
  check "a cancelled baseline cannot synthesize a candidate receipt"
    (early.verdict=Cancelled && early.baseline.receipt.verdict=Cancelled && early.candidate=None);
  let late = cancellation "Verifying candidate" in
  check "candidate cancellation has its own receipt"
    (late.verdict=Cancelled && late.baseline.decision.status=Satisfied &&
     match late.candidate with
     | Some r -> r.receipt.verdict=Cancelled && not (Id.equal r.receipt.id late.baseline.receipt.id)
     | None -> false);
  let compare ?(implementation_paths=["main.ml"]) args =
    sys (compare_baseline_candidate ~implementation_paths ~baseline_cwd ~candidate_cwd
           ~profile:(ok (profile_of_args args)) ())
  in
  let mismatch label cmp =
    check label (not cmp.same_scope && cmp.baseline.receipt.scope <> (Option.get cmp.candidate).receipt.scope
      && match cmp.verdict with Inconclusive _ -> true | _ -> false)
  in
  let shell = ["sh"; "./check.sh"] in
  let pass = compare shell in
  check "same checker and declared change can demonstrate improvement"
    (pass.same_scope && pass.verdict = Improved);
  mismatch "unknown changed input is not assumed to be implementation"
    (compare ~implementation_paths:[] shell);
  write (candidate_cwd / "check.sh") "exit 0\n";
  mismatch "changed script" (compare shell);
  mismatch "argv checker cannot be declared implementation"
    (compare ~implementation_paths:["main.ml";"check.sh"] shell);
  write (candidate_cwd / "check.sh") (read (baseline_cwd / "check.sh"));
  Unix.unlink (candidate_cwd / "fixture.txt");
  mismatch "removed case" (compare shell);
  both (fun dir ->
      write (dir / "dune-project") "(lang dune 3.0)\n";
      write (dir / "dune") "(rule (alias runtest) (deps check.sh main.ml) (action (run sh check.sh)))\n";
      write (dir / "fixture.txt") "case\n");
  let dune = ["--profile"; "test"] in
  both (fun dir -> Unix.unlink (dir / "dune"));
  let empty = compare dune in
  check "empty suites cannot preserve a pass"
    ((match empty.verdict with Inconclusive _ -> true | _ -> false) && empty.baseline.decision.status<>Satisfied);
  both (fun dir -> write (dir / "dune") "(rule (alias runtest) (enabled_if false) (action (run true)))\n");
  let disabled = compare dune in
  check "disabled aliases cannot preserve a pass" (match disabled.verdict with Inconclusive _ -> true | _ -> false);
  both (fun dir ->
      write (dir / "dune") "(rule (alias runtest) (deps check.sh main.ml) (action (run sh check.sh)))\n";
      write (dir / "check.sh") "ocamlmklib -version && grep -qx pass main.ml\n");
  let cmp = compare dune in
  (match Sandbox.detect () with
  | Cleanup_unconfirmed _ ->
      check "unfinished sandbox qualification cannot prove an improvement"
        (match cmp.verdict with Inconclusive _ -> true | _ -> false)
  | Bwrap _ ->
      if cmp.verdict <> Improved then (
        let report side result =
          Printf.eprintf "%s: %s (exit %d) %s\n%!" side
            (Evidence.status_to_string result.decision.status) result.exit_code result.stderr in
        Printf.eprintf "Dune comparison: %s\n%!" (comparison_verdict_to_string cmp.verdict);
        report "baseline" cmp.baseline;
        Option.iter (report "candidate") cmp.candidate);
      check "actual dune test run on declared implementation change"
        (cmp.same_scope && cmp.verdict = Improved
         && replay_matches cmp.baseline.receipt cmp.baseline.replay
         && replay_matches (Option.get cmp.candidate).receipt (Option.get cmp.candidate).replay
         && not (replay_matches (Option.get cmp.candidate).receipt cmp.baseline.replay))
  | Seatbelt _ | Unavailable _ ->
      check "an unavailable Dune check never implies improvement"
        (cmp.baseline.decision.status = Unavailable && (Option.get cmp.candidate).decision.status = Unavailable
         && match cmp.verdict with Inconclusive _ -> true | _ -> false));
  write (candidate_cwd / "dune") "(rule (alias runtest) (action (run true)))\n";
  mismatch "changed Dune action" (compare dune);
  write (candidate_cwd / "dune") (read (baseline_cwd / "dune"));
  write (baseline_cwd / "another.t") "  $ true\n";
  mismatch "changed Dune case set" (compare dune);
  write (candidate_cwd / "another.t") "  $ true\n";
  both (fun dir -> write (dir / "check.sh")
      (Printf.sprintf "if grep -qx pass main.ml; then printf changed > %s; fi\n"
         (Filename.quote (baseline_cwd / "fixture.txt"))));
  let cmp = compare shell in
  check "candidate changing baseline invalidates earlier observation"
    (not cmp.same_scope && cmp.baseline.decision.status = Stale && cmp.baseline.receipt.revoked)

let git cwd args =
  let out = sys (Laccolith_sys.Proc.run ~cwd ~argv:(Array.of_list ("git" :: args))
                   ~timeout_ms:5000 ~max_output_bytes:65536) in
  if out.exit_code <> 0 || out.truncated || out.timed_out then failwith out.stderr;
  out.stdout

let worktrees root =
  let repo = root / "repo" and wt = root / "isolated" in
  let commit dir =
    ignore (git dir ["add"; "--all"]);
    ignore (git dir ["-c"; "user.name=fixture"; "-c"; "user.email=test@local";
                     "commit"; "-qm"; "fixture"])
  in
  mkdir repo;
  ignore (git repo ["init"; "-q"]);
  mkdir (repo / "src");
  write (repo / ".gitignore") "*.private\n";
  let main dir = dir / "src/main" in
  let original = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\n" in
  write (main repo) original;
  write (repo / "README") "note\n";
  write (repo / "remove") "old\n";
  write (repo / "unrelated") "not a target";
  commit repo;
  let create () = ok (Worktree.create ~repo_root:repo ~target_dir:wt) in
  check "subdirectory workspace refused before creation"
    (Result.is_error (Worktree.create ~repo_root:(repo / "src") ~target_dir:wt)
     && not (Sys.file_exists wt));
  mkdir wt;
  check "never take over an existing directory"
    (Result.is_error (Worktree.create ~repo_root:repo ~target_dir:wt));
  Unix.rmdir wt;
  let lease = create () in
  check "private worktree root" ((Unix.stat wt).st_perm land 0o077 = 0);
  let changed = "replacement\n" ^ String.sub original 4 (String.length original - 4) in
  write (main wt) changed;
  write (wt / "README") "improved\n";
  Unix.chmod (wt / "README") 0o755;
  Unix.unlink (wt / "remove");
  ignore (git wt ["add"; "README"]);
  let new_file = "src/with space.bin" in
  write (wt / new_file) "\000bin\255";
  let index = git wt ["ls-files"; "--stage"] in
  let approved_patch = ok (Worktree.diff lease) in
  check "review did not alter user index" (git wt ["ls-files"; "--stage"] = index);
  let admit _ = Ok (fun () -> Ok ()) in
  let publish () = Worktree.publish ~admit lease ~approved_patch in
  let unchanged () = read (repo / "README") = "note\n" && read (repo / "remove") = "old\n"
                     && not (Sys.file_exists (repo / new_file)) in
  write (main repo) (original ^ "outside context\n");
  check "target changed outside patch context; no partial writes"
    (Result.is_error (publish ()) && unchanged () && read (main repo) = original ^ "outside context\n");
  write (main repo) original;
  let base_mode = (Unix.stat (main repo)).st_perm in
  Unix.chmod (main repo) 0o755;
  check "refuse executable-bit drift" (Result.is_error (publish ()) && unchanged ());
  Unix.chmod (main repo) base_mode;
  write (main repo) "user's staged version";
  ignore (git repo ["add"; "src/main"]);
  write (main repo) original;
  check "refuse staged target drift even with a restored working file"
    (Result.is_error (publish ()) && unchanged () && git repo ["show"; ":src/main"] = "user's staged version");
  ignore (git repo ["add"; "src/main"]);
  write (repo / new_file) "foreign";
  check "refuse unexpected destination"
    (Result.is_error (publish ()) && read (repo / new_file) = "foreign");
  Unix.unlink (repo / new_file);
  let ws = sys (Laccolith_sys.open_workspace repo) in
  Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws)) (fun () ->
    check "publish serializes with host writers"
      (Laccolith_sys.with_workspace_lock ws ~unavailable:false
         (fun () -> Result.is_error (publish ()) && unchanged ())));
  let old_path = Sys.getenv "PATH" in
  let real_git = Laccolith_sys.Proc.executable "git" in
  let fake_git = root / "git" in
  write fake_git (Printf.sprintf
      "#!/bin/sh\nif [ \"$PWD\" = %s ]; then\n  case \" $* \" in\n    *' apply --whitespace=nowarn /'*) exit 0;;\n  esac\nfi\nexec %s \"$@\"\n"
      (Filename.quote repo) (Filename.quote real_git));
  Unix.chmod fake_git 0o700;
  Unix.putenv "PATH" (root ^ ":" ^ old_path);
  Fun.protect ~finally:(fun () -> Unix.putenv "PATH" old_path) (fun () ->
    check "zero exit without installed postimages never reports success"
      (match publish () with
       | Error e -> String.starts_with ~prefix:"publication incomplete" e && unchanged ()
       | Ok _ -> false));
  write (repo / "unrelated") "must survive";
  ignore (git repo ["add"; "unrelated"]);
  let result = ok (publish ()) in
  check "entire reviewed patch applied including mode, staged, untracked binary, deletion"
    (result.applied && result.files_changed = 4 && read (main repo) = changed
     && read (repo / "README") = "improved\n" && (Unix.stat (repo / "README")).st_perm land 0o100 <> 0
     && not (Sys.file_exists (repo / "remove")) && read (repo / new_file) = "\000bin\255"
     && read (repo / "unrelated") = "must survive");
  check "dirty worktree cannot be silently removed" (Result.is_error (Worktree.remove lease));
  let discard () = Worktree.discard lease ~approved_patch in
  write (wt / "foreign") "not reviewed";
  check "discard cannot delete an unreviewed file"
    (Result.is_error (discard ()) && read (wt / "foreign") = "not reviewed");
  Unix.unlink (wt / "foreign");
  write (wt / "ignored.private") "ignored";
  check "discard cannot delete ignored work"
    (Result.is_error (discard ()) && read (wt / "ignored.private") = "ignored");
  Unix.unlink (wt / "ignored.private");
  ok (discard ());
  check "explicit discard removes only reviewed tree" (not (Sys.file_exists wt));
  let lease = create () in
  write (wt / "large") (String.make (2 * 1024 * 1024) 'x');
  check "truncated reviews fail and preserve the checkout"
    (Result.is_error (Worktree.diff lease) && Sys.file_exists (wt / "large"));
  Unix.unlink (wt / "large");
  Unix.symlink (repo / "unrelated") (wt / "link");
  check "unexpected symlink blocks cleanup without following it"
    (Result.is_error (Worktree.remove lease) && read (wt / "link") = "must survive");
  Unix.unlink (wt / "link");
  write (wt / "ignored.private") "secret";
  check "even clean removal rejects ignored work"
    (Result.is_error (Worktree.remove lease) && read (wt / "ignored.private") = "secret");
  Unix.unlink (wt / "ignored.private");
  write (main wt) "staged work";
  ignore (git wt ["add"; "src/main"]);
  write (main wt) original;
  check "hidden staged changes cannot be discarded"
    (Result.is_error (Worktree.discard lease ~approved_patch:"") && git wt ["show"; ":src/main"] = "staged work");
  ignore (git wt ["update-index"; "--assume-unchanged"; "src/main"]);
  check "index flags cannot hide staged work from discard"
    (Result.is_error (Worktree.discard lease ~approved_patch:"") && git wt ["show"; ":src/main"] = "staged work");
  ignore (git wt ["update-index"; "--no-assume-unchanged"; "src/main"]);
  ignore (git wt ["add"; "src/main"]);
  ok (Worktree.remove lease);
  let replacement = create () in
  check "stale lease cannot remove a replacement worktree"
    (Result.is_error (Worktree.remove lease) && Sys.file_exists wt);
  write (main wt) "local commit\n";
  commit wt;
  check "preserve local commits after HEAD changes"
    (Result.is_error (Worktree.remove replacement) && read (main wt) = "local commit\n");
  let other = root / "other" in
  let lease = ok (Worktree.create ~repo_root:repo ~target_dir:other) in
  write (other / "README") "pre-approval version\n";
  let approved_patch = ok (Worktree.diff lease) in
  commit repo;
  check "base revision changes block publication and cleanup"
    (Result.is_error (Worktree.publish ~admit lease ~approved_patch)
     && Result.is_error (Worktree.discard lease ~approved_patch)
     && read (other / "README") = "pre-approval version\n")

let () =
  let root = Filename.temp_dir "laccolith-verification-regressions-" "" |> Unix.realpath in
  let mask = Unix.umask 0o022 in
  Fun.protect ~finally:(fun () -> ignore (Unix.umask mask); cleanup root) (fun () ->
    sandbox_checks root;
    verification root;
    selection_checks root;
    immutable_checks root;
    comparison root;
    worktrees root);
  Printf.printf "Verification regressions: %d checks passed\n" !checks
