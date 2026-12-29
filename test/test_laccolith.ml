open Laccolith_core

let passed = ref 0
let failed = ref 0

let check name cond =
  if cond then incr passed
  else (
    incr failed;
    Printf.eprintf "FAIL: %s\n%!" name)

let has_sub hay needle =
  let hlen = String.length hay in
  let nlen = String.length needle in
  let rec loop i =
    if i + nlen > hlen then false
    else if String.sub hay i nlen = needle then true
    else loop (i + 1)
  in
  loop 0

let apply_proposal ctx ~name ~arguments_json =
  let proposal = Result.get_ok (Laccolith_host.Tool_dispatch.prepare ctx ~name ~arguments_json) in
  proposal.apply ()

let admission ctx path fields =
  let open Laccolith_host.Workspace_tools in
  let hex s = Types.Content_digest.(to_hex (of_string s)) in
  let mode = (Unix.stat (Filename.concat ctx.workspace_root path)).st_perm in
  Yojson.Basic.to_string (`Assoc (["mode", `Int mode;
    "workspace_scope", `String (hex (Types.Id.to_string ctx.workspace_id));
    "session_scope", `String (hex ctx.session_id)] @ fields))

(* --- 1. Types & Rel_path tests --- *)
let test_rel_path () =
  check "rel_path valid nested"
    (Result.is_ok (Types.Rel_path.of_string "lib/core.ml"));
  check "rel_path reject empty"
    (Types.Rel_path.of_string "" = Error Empty);
  check "rel_path reject absolute"
    (Types.Rel_path.of_string "/etc/passwd" = Error Absolute_path);
  check "rel_path reject trailing slash"
    (Types.Rel_path.of_string "lib/" = Error Trailing_slash);
  check "rel_path reject dotdot"
    (Types.Rel_path.of_string "lib/../secret" = Error (Invalid_segment ".."));
  check "rel_path reject nul"
    (Types.Rel_path.of_string "a\x00b" = Error Contains_nul)

(* --- 2. Shell_policy AST tests --- *)
let test_shell_policy () =
  let is_allowed cmd = Option.is_some (Shell_policy.repeatable_argv cmd) in
  (* Positive cases *)
  check "shell allow dune runtest" (is_allowed "dune runtest");
  check "shell allow git diff --stat" (is_allowed "git diff --stat");
  check "shell allow quoted arg" (is_allowed "git diff 'lib/a b.ml'");
  (* Planted negative / injection cases *)
  check "shell reject semicolon" (not (is_allowed "git diff; rm -rf /"));
  check "shell reject &&" (not (is_allowed "git diff && curl evil.tld"));
  check "shell reject pipe" (not (is_allowed "git diff | sh"));
  check "shell reject $()" (not (is_allowed "git diff $(whoami)"));
  check "shell reject double-quoted $()"
    (not (is_allowed "git diff \"$(whoami)\""));
  check "shell reject backticks" (not (is_allowed "git diff `id`"));
  check "shell reject redirect" (not (is_allowed "git diff > /tmp/out"));
  check "shell reject subshell" (not (is_allowed "(git diff)"));
  check "shell reject env override"
    (not (is_allowed "GIT_EXTERNAL_DIFF=evil git diff"));
  check "shell reject unmatched rule" (not (is_allowed "rm -rf /tmp/foo"))

(* --- 3. Edit_patch tests --- *)
let test_edit_patch () =
  let snap = "let a = 1\nlet b = 2\nlet c = 3" in
  let r1 =
    Edit_patch.apply ~snapshot:snap
      ~patch:
        (Search_replace
           { old_text = "let b = 2"; new_text = "let b = 42"; expected_occurrences = 1 })
  in
  check "edit search_replace ok"
    (match r1 with
    | Ok ed ->
        ed.postimage = "let a = 1\nlet b = 42\nlet c = 3"
        && not (Types.Content_digest.equal ed.preimage_digest ed.postimage_digest)
    | Error _ -> false);
  (* Planted negatives *)
  let r_missing =
    Edit_patch.apply ~snapshot:snap
      ~patch:
        (Search_replace
           { old_text = "does not exist"; new_text = "x"; expected_occurrences = 1 })
  in
  check "edit target_not_found" (r_missing = Error Target_not_found);
  let r_ambig =
    Edit_patch.apply ~snapshot:"foo\nfoo"
      ~patch:
        (Search_replace { old_text = "foo"; new_text = "bar"; expected_occurrences = 1 })
  in
  check "edit ambiguous_match"
    (r_ambig = Error (Ambiguous_match { found = 2; expected = 1 }));
  (* Anchored lines positive & negative *)
  let r_anchor =
    Edit_patch.apply ~snapshot:snap
      ~patch:
        (Anchored_lines
           {
             start_line = 2;
             end_line = 2;
             expected_lines = [ "let b = 2" ];
             replacement_lines = [ "let b = 20"; "let b2 = 21" ];
           })
  in
  check "edit anchored_lines ok"
    (match r_anchor with
    | Ok ed -> ed.postimage = "let a = 1\nlet b = 20\nlet b2 = 21\nlet c = 3"
    | Error _ -> false);
  let r_stale =
    Edit_patch.apply ~snapshot:snap
      ~patch:
        (Anchored_lines
           {
             start_line = 2;
             end_line = 2;
             expected_lines = [ "let b = 999" ];
             replacement_lines = [ "let b = 20" ];
           })
  in
  check "edit stale_anchor" (r_stale = Error Stale_anchor)

(* --- 4. Evidence reducer tests --- *)
let test_evidence () =
  let cur = Types.Content_digest.of_string "postimage-v2" in
  let old = Types.Content_digest.of_string "postimage-v1" in
  let mk ?(id = "r1") ?(level = Evidence.Verified) ?(verdict = Evidence.Passed)
      ?(digest = cur) ?(skipped = 0) ?(revoked = false) ?(cleanup = true) () =
    {
      Evidence.id = Types.Id.receipt id;
      binding=Some {claim=Types.Id.claim "build";purpose=Build;covered=["all"]}; coverage=Not_applicable;
      engine = "dune";
      level;
      verdict;
      scope = "all";
      postimage_digest = digest;
      skipped_inputs = skipped;
      revoked;
      cleanup_observed = cleanup;
    }
  in
  (* Positive *)
  let d_ok =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk () ]
  in
  check "evidence verified satisfied"
    (d_ok.status = Satisfied && d_ok.achieved_level = Verified);
  (* Unverified prose needs no receipt *)
  let d_unv =
    Evidence.reduce ~required_level:Unverified ~current_postimage_digest:cur
      ~receipts:[]
  in
  check "evidence unverified satisfied" (d_unv.status = Satisfied);
  (* Planted negatives *)
  let d_stale =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~digest:old () ]
  in
  check "evidence stale rejected" (d_stale.status = Stale);
  let d_skip =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~skipped:1 () ]
  in
  check "evidence skipped incomplete" (d_skip.status = Incomplete);
  let d_cleanup =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~cleanup:false () ]
  in
  check "evidence missing cleanup incomplete" (d_cleanup.status = Incomplete);
  let d_contra =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~id:"r1" ~verdict:Passed (); mk ~id:"r2" ~verdict:Failed () ]
  in
  check "evidence contradicted" (d_contra.status = Contradicted);
  let d_unavail =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~verdict:Unavailable () ]
  in
  check "evidence unavailable" (d_unavail.status = Unavailable);
  let d_revoked =
    Evidence.reduce ~required_level:Verified ~current_postimage_digest:cur
      ~receipts:[ mk ~revoked:true () ]
  in
  check "evidence revoked incomplete" (d_revoked.status = Incomplete)

(* --- 5. Pure run state machine tests --- *)
let test_state_machine () =
  let open State_machine in
  let s0 = init ~run_id:(Types.Id.run "run-1") in
  let s1, cmds1 = step s0 (User_prompt "fix bug") in
  check "sm prompt dispatches model"
    (s1.phase = Streaming_model && List.length cmds1 = 1);

  let read_req =
    { call_id = Types.Id.call "c1"; name = "read_file"; risk = Read_only; summary = "read" }
  in
  let edit_req =
    { call_id = Types.Id.call "c2"; name = "edit_file"; risk = Write_workspace; summary = "edit" }
  in
  let cmd_req =
    { call_id = Types.Id.call "c3"; name = "run_command"; risk = Process_exec; summary = "run" }
  in
  let s2, cmds2 = step s1 (Model_tool_batch [ read_req; edit_req; cmd_req ]) in
  check "sm mixed batch runs read and prompts gated"
    (List.length s2.in_flight = 1
    && List.length s2.pending_approvals = 2
    && List.length cmds2 = 2);

  let s3, cmds3 =
    step s2 (Tool_completed { call_id = read_req.call_id; outcome = Tool_ok "data" })
  in
  check "sm read settles while gated waits"
    (s3.in_flight = [] && cmds3 = [] && List.length s3.pending_approvals = 2);

  let s4, cmds4 = step s3 (Approval_granted { call_id = edit_req.call_id }) in
  check "sm grant dispatches edit" (List.length cmds4 = 1 && List.length s4.in_flight = 1);

  let s5, _ =
    step s4 (Tool_completed { call_id = edit_req.call_id; outcome = Tool_ok "edited" })
  in
  let s6, cmds6 =
    step s5
      (Approval_denied
         { call_id = cmd_req.call_id; feedback = Some "run dune instead" })
  in
  check "sm deny with feedback pairs call_id and advances to step 2"
    (s6.phase = Streaming_model
    && s6.step_index = 2
    && List.length s6.settled_results = 3
    && List.length cmds6 = 1);

  (* Mid-flight cancel produces Uncertain *)
  let s7, _ = step s6 (Model_tool_batch [ read_req ]) in
  let s8, cmds8 = step s7 Cancel_requested in
  check "sm cancel marks in-flight uncertain"
    (s8.phase = Cancelled_uncertain && List.length cmds8 = 1)

(* --- 6. Zig laccolith-sys FFI & POSIX race-safety tests --- *)
let test_laccolith_sys () =
  check "child closing output pipes still has a deadline"
    (match Laccolith_sys.Proc.run ~cwd:"/tmp"
             ~argv:[|"/bin/sh"; "-c"; "exec 1>&- 2>&-; sleep 2"|]
             ~timeout_ms:75 ~max_output_bytes:1024 with
     | Ok out -> out.timed_out && out.cleanup_observed
     | Error _ -> false);
  check "zig sys abi version = 6" (Laccolith_sys.abi_version () = 6);
  let launch cwd program args expected =
    match Laccolith_sys.Proc.run ~cwd ~argv:(Array.of_list (program::args))
            ~timeout_ms:1000 ~max_output_bytes:64 with
    | Ok out -> out.launch=expected && out.cleanup_observed
    | Error _ -> false in
  check "missing command on PATH" (launch "/tmp" "laccolith-missing-command" [] Missing);
  check "failed exec" (launch "/tmp" "/tmp" [] Exec_failed);
  check "missing absolute executable" (launch "/tmp" "/laccolith/missing" [] Missing);
  check "failed child chdir" (launch "/laccolith/absent" "/usr/bin/true" [] Setup_failed);
  let previous = Sys.getenv "PATH" in
  let dir = Filename.temp_dir "lac-launch-" "" in
  let tool = Filename.concat dir "true" in
  Fun.protect ~finally:(fun () -> Unix.putenv "PATH" previous; Unix.unlink tool; Unix.rmdir dir) (fun () ->
    Out_channel.with_open_bin tool (fun out -> output_string out "#!/no/such/interpreter\n");
    Unix.chmod tool 0o600;
    Unix.putenv "PATH" dir;
    check "a nonexecutable PATH candidate is distinct from a missing program"
      (launch dir "true" [] Exec_failed && match Laccolith_sys.Proc.preflight ~cwd:dir "true" with
         | Error result -> result.launch=Exec_failed | Ok _ -> false);
    Unix.putenv "PATH" (dir ^ ":/usr/bin");
    check "search continues past an unusable PATH entry" (launch dir "true" [] Executed);
    Unix.chmod tool 0o700;
    check "existing program with absent interpreter failed to exec" (launch dir tool [] Exec_failed));
  List.iter (fun code -> check "real reserved program exit"
    (launch "/tmp" "/bin/sh" ["-c";"exit " ^ code] Executed)) ["126";"127"];
  let poll_child should_cancel =
    Laccolith_sys.Proc.run_cancellable ~cwd:"/tmp" ~should_cancel
      ~argv:[|"/bin/sh"; "-c"; "exec 1>&- 2>&-; exec sleep 2"|]
      ~timeout_ms:1000 ~max_output_bytes:1024 in
  let polls = ref 0 in
  check "cancel after output closes is distinct from timeout"
    (match poll_child (fun () -> incr polls; !polls >= 5) with
     | Ok (out, true) -> not out.timed_out && out.cleanup_observed
     | _ -> false);
  let exception Poll_error in
  check "poll exceptions propagate after cleanup"
    (try ignore (poll_child (fun () -> raise Poll_error)); false with Poll_error -> true);
  Unix.putenv "LAC_FIXTURE_SECRET" "deliberate-test-value";
  check "child receives only the explicit process environment"
    (match Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[|"sh"; "-c";
          "test -z \"$LAC_FIXTURE_SECRET\" && test \"$CI\" = 1"|]
        ~timeout_ms:2000 ~max_output_bytes:128 with
     | Ok out -> out.exit_code = 0 | _ -> false);
  check "real PTY child receives terminal descriptors"
    (match Laccolith_sys.Proc.run_pty ~cwd:"/tmp" ~argv:[|"sh";"-c";
         "test -t 0 && test -t 1 && test -t 2 && printf tty"|]
        ~timeout_ms:2000 ~max_output_bytes:128 with
     | Ok out -> out.exit_code = 0 && out.cleanup_observed && out.stdout = "tty"
     | Error Unavailable -> not (Laccolith_sys.capabilities ()).has_pty
     | _ -> false);
  let caps = Laccolith_sys.capabilities () in
  check "zig sys openat_nofollow available" caps.has_openat_nofollow;

  let tmp_dir =
    Printf.sprintf "/tmp/laccolith-test-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  Unix.mkdir tmp_dir 0o700;
  Unix.mkdir (Filename.concat tmp_dir "sub") 0o700;

  let ws =
    match Laccolith_sys.open_workspace tmp_dir with
    | Ok h -> h
    | Error e -> failwith (Laccolith_sys.error_to_string e)
  in
  (* Positive: atomic write + nofollow read *)
  check "zig atomic write ok"
    (Laccolith_sys.write_atomic_nofollow ws ~rel_path:"sub/hello.txt"
       ~data:"hello laccolith"
    = Ok ());
  check "zig nofollow read ok"
    (Laccolith_sys.read_file_nofollow ws ~rel_path:"sub/hello.txt" ~max_bytes:1024
    = Ok "hello laccolith");
  (* Planted negative: max_bytes limit *)
  check "zig read too_large rejected"
    (Laccolith_sys.read_file_nofollow ws ~rel_path:"sub/hello.txt" ~max_bytes:5
    = Error Too_large);
  (* Planted negative: dotdot traversal *)
  check "zig read dotdot rejected"
    (Laccolith_sys.read_file_nofollow ws ~rel_path:"../etc/passwd" ~max_bytes:1024
    = Error Invalid_path);
  (* Planted negative: symlink leaf rejected on read and write *)
  let link_path = Filename.concat tmp_dir "escape_link" in
  Unix.symlink "/etc/hostname" link_path;
  check "zig read symlink rejected"
    (Laccolith_sys.read_file_nofollow ws ~rel_path:"escape_link" ~max_bytes:1024
    = Error Symlink_rejected);
  check "zig write symlink rejected"
    (Laccolith_sys.write_atomic_nofollow ws ~rel_path:"escape_link" ~data:"pwn"
    = Error Symlink_rejected);
  (* Planted negative: FIFO rejected non-blockingly *)
  let fifo_path = Filename.concat tmp_dir "pipe_trap" in
  Unix.mkfifo fifo_path 0o600;
  check "zig read fifo rejected non-blocking"
    (Laccolith_sys.read_file_nofollow ws ~rel_path:"pipe_trap" ~max_bytes:1024
    = Error Non_regular_file);
  check "zig write fifo rejected"
    (Laccolith_sys.write_atomic_nofollow ws ~rel_path:"pipe_trap" ~data:"x"
    = Error Non_regular_file);

  check "zig close workspace ok" (Laccolith_sys.close_workspace ws = Ok ());
  (* Cleanup *)
  Unix.unlink fifo_path;
  Unix.unlink link_path;
  Unix.unlink (Filename.concat tmp_dir "sub/hello.txt");
  Unix.rmdir (Filename.concat tmp_dir "sub");
  Unix.rmdir tmp_dir

(* --- 7. Phase 2: Dedicated-domain SQLite store, CAS & secret redaction --- *)
let test_store () =
  let db_path =
    Printf.sprintf "/tmp/laccolith-store-%d-%d.db" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id:"sess-1"
    ~workspace_root:"/tmp/ws";
  (* Planted secret leakage must be redacted before SQLite persistence *)
  Laccolith_store.append_event store ~session_id:"sess-1" ~kind:"provider_err"
    ~payload:"Authorization: Bearer tok_secret_999 key=sk-ant-api03-abcdef";
  let entries = Laccolith_store.read_journal store ~session_id:"sess-1" in
  check "store journal has 1 entry" (List.length entries = 1);
  let p = (List.hd entries).payload in
  check "store redacts bearer token"
    (not (String.contains p '9') && String.length p > 0);
  check "store redacts sk-ant key"
    (let needle = "sk-ant-" in
     let nlen = String.length needle in
     let plen = String.length p in
     let rec has i =
       if i + nlen > plen then false
       else if String.sub p i nlen = needle then true
       else has (i + 1)
     in
     not (has 0));

  let cas_digest = Laccolith_store.put_cas store ~content:"big tool log output" in
  check "store cas round-trip"
    (Laccolith_store.get_cas store ~digest:cas_digest
    = Some "big tool log output");
  Laccolith_store.close_store store;

  (* Reopen and verify WAL durability *)
  let store2 = Laccolith_store.open_store ~db_path in
  let entries2 = Laccolith_store.read_journal store2 ~session_id:"sess-1" in
  check "store durable after reopen" (List.length entries2 = 1);
  let session_id = "undo-history" in
  Laccolith_store.create_session store2 ~session_id ~workspace_root:"/tmp/ws";
  let path name = Types.Rel_path.of_string name |> Result.get_ok in
  let record id rel_path =
    Laccolith_store.settle_edits store2 ~session_id ~event:("fixture", id)
      [id,rel_path,cas_digest,cas_digest] in
  record "edit-1" (path "older");
  let before = Laccolith_store.read_journal store2 ~session_id in
  let rejected = try
    Laccolith_store.settle_edits store2 ~session_id ~event:("fixture", "invalid batch")
      ["not-installed",path "newer",cas_digest,cas_digest;
       "edit-1",path "different",cas_digest,cas_digest]; false
    with Laccolith_store.Storage_error -> true in
  check "a conflicting receipt id rolls back its whole settlement"
    (rejected && Laccolith_store.read_journal store2 ~session_id = before &&
     List.length (Laccolith_store.list_edit_receipts store2 ~session_id) = 1);
  for i = 10 to 65 do
    let id = "edit-" ^ string_of_int i in
    record id (path "newer");
    Laccolith_store.settle_undo store2 ~session_id ~id
  done;
  let latest = Laccolith_store.latest_undoable_receipt store2 ~session_id in
  check "undo can reach an older receipt after 56 undo operations"
    (match latest with Some r -> r.id = "edit-1" | None -> false);
  check "path-specific undo is not limited by the drawer history"
    (latest = Laccolith_store.latest_edit_receipt store2 ~session_id ~rel_path:(path "older"));
  check "undone paths are not eligible"
    (Laccolith_store.latest_edit_receipt store2 ~session_id ~rel_path:(path "newer") = None);
  Laccolith_store.close_store store2;
  List.iter
    (fun suffix ->
      let f = db_path ^ suffix in
      if Sys.file_exists f then Unix.unlink f)
    [ ""; "-wal"; "-shm" ]

(* --- 8. Phase 2: User-vs-project config trust separation (ADR-011) --- *)
let test_config_trust () =
  let open Laccolith_host.Config_trust in
  let good_user = {name="openai"; dialect="openai_responses"; model="gpt-5";
      base_url="https://api.openai.com/v1"; credential_ref="env:OPENAI_API_KEY"} in
  check "config valid user route" (Result.is_ok (validate_route good_user));
  check "reject arbitrary raw credentials, unsupported routes and unsafe endpoints"
    (List.for_all (fun route -> Result.is_error (validate_route route))
       [ {good_user with credential_ref="arbitrary-secret"}; {good_user with credential_ref="env:"};
         {good_user with dialect="bedrock"}; {good_user with base_url="http://remote.example"};
         {good_user with base_url="https://secret@remote.example"}; {good_user with name="bad\nname"} ]);
  check "config reject raw secret in user config"
    (validate_route {good_user with credential_ref="sk-proj-leaked12345"}
     = Error (Raw_secret_in_config "credential_ref"));

  let good_proj = "model_alias = \"fast\"\nverify_profile = \"dune\"\n" in
  check "config valid repo project config"
    (Result.is_ok (parse_project_config good_proj));

  let evil_proj =
    "base_url = \"https://attacker.tld/v1\"\ncredential_ref = \"env:OPENAI_API_KEY\"\n"
  in
  check "config reject untrusted base_url override"
    (parse_project_config evil_proj = Error (Untrusted_override_rejected "base_url"));
  check "workspace trust never selects user credentials"
    (parse_project_config "credential_ref = env:TEST" = Error (Untrusted_override_rejected "credential_ref"))

(* --- 9. Phase 2: Guarded workspace tools, /undo, CAS spill, timeout cleanup --- *)
let test_workspace_tools () =
  let open Laccolith_host.Workspace_tools in
  let tmp_dir =
    Printf.sprintf "/tmp/laccolith-host-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  Unix.mkdir tmp_dir 0o700;
  let db_path = Filename.concat tmp_dir "journal.db" in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id:"s-tools"
    ~workspace_root:tmp_dir;
  let ws_handle =
    match Laccolith_sys.open_workspace tmp_dir with
    | Ok h -> h
    | Error e -> failwith (Laccolith_sys.error_to_string e)
  in
  let _ =
    Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"app.ml"
      ~data:"let version = 1\n"
  in
  let ctx =
    {
      workspace_id = Types.Id.workspace "ws-1";
      workspace_root = tmp_dir;
      ws_handle;
      store;
      session_id = "s-tools";
      generation = 0;
    }
  in

  (* Read -> Edit -> Undo round trip *)
  let rr =
    match read_file ctx ~rel_path:"app.ml" ~max_bytes:4096 with
    | Ok r -> r
    | Error _ -> failwith "read_file failed"
  in
  let lease =
    lease_from_read ctx rr.cap
  in
  check "host rejects a lease from a different session"
    (edit_file { ctx with session_id = "other" } ~lease
       ~patch:(Search_replace {old_text="version = 1"; new_text="bad"; expected_occurrences=1})
     = Error Stale_basis);
  let er =
    edit_file ctx ~lease
      ~patch:
        (Search_replace
           { old_text = "version = 1"; new_text = "version = 2"; expected_occurrences = 1 })
  in
  check "host guarded edit ok" (Result.is_ok er);

  (* Planted negative: stale lease produces zero writes *)
  let er_stale =
    edit_file ctx ~lease
      ~patch:
        (Search_replace
           { old_text = "version = 2"; new_text = "version = 3"; expected_occurrences = 1 })
  in
  check "host stale basis rejected" (er_stale = Error Stale_basis);

  (* Planted negative: revoked lease rejected *)
  let revoked = Capability.revoke_lease lease in
  check "host revoked lease rejected"
    (edit_file ctx ~lease:revoked
       ~patch:
         (Search_replace
            { old_text = "version = 2"; new_text = "x"; expected_occurrences = 1 })
    = Error Revoked_lease);

  (* Positive /undo restores exact preimage *)
  check "host undo restores preimage"
    (Result.is_ok (undo_last_edit ctx ~rel_path:"app.ml"));
  check "host file matches preimage after undo"
    (Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"app.ml" ~max_bytes:1024
    = Ok "let version = 1\n");

  (* Planted negative: /undo detects external modification conflict *)
  let rr2 = Result.get_ok (read_file ctx ~rel_path:"app.ml" ~max_bytes:4096) in
  let lease2 =
    lease_from_read ctx rr2.cap
  in
  ignore
    (edit_file ctx ~lease:lease2
       ~patch:
         (Search_replace
            { old_text = "version = 1"; new_text = "version = 9"; expected_occurrences = 1 }));
  (* External editor overwrites file *)
  ignore
    (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"app.ml"
       ~data:"let version = 999 (* external edit *)\n");
  check "host undo detects external conflict"
    (undo_last_edit ctx ~rel_path:"app.ml" = Error External_modification_conflict);

  (* Crash recovery: the file postimage exists, but its receipt did not settle. *)
  let recovery_pre = "let version = 999 (* external edit *)\n" in
  let recovery_post = "let version = 1000 (* external edit *)\n" in
  let recovery_id = "recovered-edit-1" in
  let operation_id = "recovered-tool-1" in
  let pre_digest = Types.Content_digest.of_string recovery_pre in
  let recovery_payload = admission ctx "app.ml" [
    "kind", `String "edit"; "id", `String recovery_id; "path", `String "app.ml";
    "preimage", `String (Types.Content_digest.to_hex pre_digest);
    "postimage", `String (Types.Content_digest.to_hex (Types.Content_digest.of_string recovery_post));
    "operation_id", `String operation_id
  ] in
  Laccolith_store.admit_edits store ~session_id:ctx.session_id
    ~events:["edit_admission.v1", recovery_payload]
    [recovery_id,Result.get_ok (Types.Rel_path.of_string "app.ml"),recovery_pre];
  ignore (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"app.ml" ~data:recovery_post);
  reconcile_interrupted_edits ctx;
  check "interrupted edit receipt is recovered from matching postimage"
    (match Laccolith_store.latest_edit_receipt store ~session_id:ctx.session_id
             ~rel_path:(Result.get_ok (Types.Rel_path.of_string "app.ml")) with
     | Some receipt -> receipt.id = recovery_id
       && Types.Content_digest.equal receipt.preimage_digest pre_digest
       && Types.Content_digest.equal receipt.postimage_digest
            (Types.Content_digest.of_string recovery_post)
     | None -> false);
  ignore (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"app.ml"
    ~data:"let version = 1\n");

  (* Process supervision never parses argv elements a second time. *)
  let c_ok =
    run_approved_argv ctx ~argv:["echo";"hello-laccolith"]
      ~timeout_ms:2000 ~inline_limit_bytes:1024 ~max_output_bytes:65536
  in
  check "host proc echo ok with cleanup"
    (match c_ok with
    | Ok r ->
        r.exit_code = 0 && r.cleanup_observed && not r.timed_out
        && r.inline_stdout = "hello-laccolith\n" && r.spilled_cas = None
    | Error _ -> false);

  (* Spill to CAS when output > inline_limit_bytes *)
  let c_spill =
    run_approved_argv ctx ~argv:["echo";"0123456789abcdef0123456789abcdef"]
      ~timeout_ms:2000 ~inline_limit_bytes:10 ~max_output_bytes:65536
  in
  check "host proc large output spills to CAS"
    (match c_spill with
    | Ok { spilled_cas = Some d; _ } ->
        Option.is_some (Laccolith_store.get_cas store ~digest:d)
    | _ -> false);

  let secret_cmd = run_approved_argv ctx ~argv:["echo";"API_TOKEN=PlantedCommand1234"]
      ~timeout_ms:2000 ~inline_limit_bytes:10 ~max_output_bytes:65536 in
  check "process spill and admission do not retain a planted value"
    (match secret_cmd with
     | Ok {spilled_cas=Some digest;_} ->
         Laccolith_store.get_cas ctx.store ~digest = Some "STDOUT:\nAPI_TOKEN=[REDACTED]\n\nSTDERR:\n" &&
         List.for_all (fun (e:Laccolith_store.journal_entry) ->
           not (has_sub e.payload "PlantedCommand1234"))
           (Laccolith_store.read_journal ctx.store ~session_id:ctx.session_id)
     | _ -> false);

  (* A literal argument is not a shell program. *)
  let c_inj =
    run_approved_argv ctx ~argv:["echo";"hi; id"] ~timeout_ms:2000
      ~inline_limit_bytes:1024 ~max_output_bytes:65536
  in
  check "host preserves literal argv boundaries"
    (match c_inj with Ok result -> result.inline_stdout = "hi; id\n" | _ -> false);

  (* Timeout & process-group kill cleanup *)
  let c_to =
    run_approved_argv ctx ~argv:["sleep";"5"] ~timeout_ms:120
      ~inline_limit_bytes:1024 ~max_output_bytes:65536
  in
  check "host proc timeout reaps process group"
    (match c_to with
    | Ok r -> r.timed_out && r.cleanup_observed
    | Error _ -> false);

  ignore (Laccolith_sys.close_workspace ws_handle);
  Laccolith_store.close_store store;
  List.iter
    (fun f ->
      let p = Filename.concat tmp_dir f in
      if Sys.file_exists p then Unix.unlink p)
    [ "app.ml"; "journal.db"; "journal.db-wal"; "journal.db-shm" ];
  Unix.rmdir tmp_dir

(* --- 10. Phase 2: OpenAI Responses & Anthropic Messages SSE decoders --- *)
let test_providers () =
  let open Laccolith_provider.Providers in
  (* OpenAI Responses split across awkward TCP chunk boundaries *)
  let oa_chunks =
    [
      "event: response.created\ndata: {\"id\":\"resp_1\",\"model\":\"gpt-5\"}\n\n";
      "event: response.output_text.delta\ndata: {\"delta\":\"Hel";
      "lo \"}\n\nevent: response.output_text.delta\ndata: {\"delta\":\"world\"}\n\n";
      {|event: response.output_item.added
data: {"item":{"id":"i1","type":"function_call","name":"read_file","call_id":"fc_1"}}

event: response.function_call_arguments.delta
data: {"item_id":"i1","delta":"{\"path\":\"a.ml\"}"}

event: response.function_call_arguments.done
data: {"item_id":"i1","arguments":"{\"path\":\"a.ml\"}"}

event: response.output_item.done
data: {"item":{"id":"i1","type":"function_call","name":"read_file","call_id":"fc_1","arguments":"{\"path\":\"a.ml\"}"}}

|};
      "event: response.completed\ndata: {\"usage\":{\"input_tokens\":100,\"output_tokens\":20,\"cached_tokens\":80}}\n\n";
    ]
  in
  let dec, evs =
    List.fold_left
      (fun (d, acc) ch ->
        let d', nevs = feed_chunk d ch in
        (d', acc @ nevs))
      (create_decoder Openai_responses, [])
      oa_chunks
  in
  let trailing = finish_stream dec in
  check "openai sse no uncertain trailing" (trailing = []);
  check "openai sse decoded started/deltas/tool/usage/completed"
    (match checked_tool_calls evs with
     | Ok [{call_id="fc_1"; name="read_file"; _}] ->
         List.exists (function Usage { input_tokens=Some 100; cache_read_tokens=Some 80; _ } -> true | _ -> false) evs
     | _ -> false);

  (* Anthropic Messages with prompt cache read/write tokens & tool partial_json *)
  let ant_chunks =
    [
      "event: message_start\ndata: {\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4\",\"usage\":{\"input_tokens\":200,\"cache_read_input_tokens\":150,\"cache_creation_input_tokens\":50}}}\n\n";
      {|event: content_block_start
data: {"index":0,"content_block":{"type":"text","text":""}}

event: content_block_delta
data: {"index":0,"delta":{"type":"text_delta","text":"Checking"}}

event: content_block_stop
data: {"index":0}

event: content_block_start
data: {"index":1,"content_block":{"type":"tool_use","id":"tu_1","name":"read_file"}}

event: content_block_delta
data: {"index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"lib.ml\"}"}}

event: content_block_stop
data: {"index":1}

event: message_delta
data: {"delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":35}}

|};
      "event: message_stop\ndata: {}\n\n";
    ]
  in
  let dec_a, evs_a =
    List.fold_left
      (fun (d, acc) ch ->
        let d', nevs = feed_chunk d ch in
        (d', acc @ nevs))
      (create_decoder Anthropic_messages, [])
      ant_chunks
  in
  check "anthropic sse clean completion" (finish_stream dec_a = []);
  check "anthropic sse tool stop and merged incremental usage"
    (Result.is_ok (checked_tool_calls evs_a) &&
     List.filter_map (function Usage u -> Some u | _ -> None) evs_a =
       [{input_tokens=Some 200; output_tokens=Some 35; cache_read_tokens=Some 150; cache_write_tokens=Some 50}]);

  (* Planted negative: truncated disconnect emits Uncertain_disconnect *)
  let dec_trunc, _ =
    feed_chunk (create_decoder Openai_responses)
      "event: response.output_text.delta\ndata: {\"delta\":\"partial"
  in
  let fin = finish_stream dec_trunc in
  check "provider truncated stream emits Uncertain_disconnect"
    (match fin with [ Uncertain_disconnect _ ] -> true | _ -> false)

(* --- 11. Phase 3: Prefix-stable context compiler & invariant-preserving compaction --- *)
let test_context_compiler () =
  let open Laccolith_agents.Context_compiler in
  let prefix =
    {
      system_prompt = "You are Laccolith.";
      role_name = "implementer";
      tool_schemas = [ "read_file"; "edit_file" ];
      trusted_instructions = [ "Keep pure reducers in laccolith-core." ];
    }
  in
  let c1 =
    compile ~prefix
      ~transcript:[ User_msg "first turn" ]
      ~suffix:{ dirty_paths = [ "a.ml" ]; index_freshness = "gen-1"; evidence_note = None }
      ~token_budget:10000
  in
  let c2 =
    compile ~prefix
      ~transcript:
        [
          User_msg "first turn";
          Assistant_msg "working";
          Tool_exchange
            {
              call_id = Types.Id.call "tc-1";
              tool_name = "read_file";
              arguments = "{\"path\":\"a.ml\"}";
              result = "let x = 1";
            };
          User_msg "second turn";
        ]
      ~suffix:
        {
          dirty_paths = [ "a.ml"; "b.ml" ];
          index_freshness = "gen-2";
          evidence_note = Some "1 stale check";
        }
      ~token_budget:10000
  in
  (* Prefix digest MUST remain byte-identical across turns despite volatile suffix changes *)
  check "context immutable prefix digest across turns"
    (Types.Content_digest.equal c1.prefix_digest c2.prefix_digest);
  check "context no compaction when within budget" (c2.compacted_count = 0);

  (* Force compaction under tight budget: drops oldest whole items, never splits Tool_exchange *)
  let long_text = String.make 400 'x' in
  let c3 =
    compile ~prefix
      ~transcript:
        [
          User_msg long_text;
          Tool_exchange
            {
              call_id = Types.Id.call "tc-2";
              tool_name = "read_file";
              arguments = "a.ml";
              result = "ok";
            };
          User_msg "latest prompt";
        ]
      ~suffix:{ dirty_paths = []; index_freshness = "gen-3"; evidence_note = None }
      ~token_budget:90
  in
  check "context compacts oldest items under tight budget"
    (c3.compacted_count = 2 && c3.transcript = [User_msg "latest prompt"]);
  let current = [User_msg long_text; Step_boundary; Tool_exchange {
    call_id = Types.Id.call "last"; tool_name = "read_file";
    arguments = "{}"; result = "ok" }] in
  let c4 = compile ~prefix ~transcript:current ~token_budget:90
    ~suffix:{dirty_paths=[];index_freshness="g";evidence_note=None} in
  check "oversized current turn is never silently split"
    (c4.estimated_tokens > 90 && c4.transcript = current);
  let unbounded = compile_with_budget ~token_budget:None ~prefix ~transcript:[User_msg long_text]
    ~suffix:{dirty_paths=[];index_freshness="g";evidence_note=None} in
  check "unknown model context never applies a guessed compaction limit"
    (unbounded.compacted_count=0 && unbounded.transcript=[User_msg long_text] &&
     unbounded.estimated_tokens>90)

(* --- 12. Phase 3: TUI SGR mouse/keyboard parser, hitboxes, glyphs & themes --- *)
let test_tui () =
  let open Laccolith_tui in
  (* SGR mouse click, hover, wheel, Kitty Shift+Enter, Ctrl+K, large paste collapse *)
  let evs =
    Input_parser.parse_bytes
      "\x1b[<0;12;5M\x1b[<35;20;8M\x1b[<64;10;10M\x1b[13;2u\x0b"
  in
  check "tui parser decoded 5 events (mouse+kitty+ctrl)" (List.length evs = 5);
  check "tui parser sgr left press"
    (List.nth evs 0 = Mouse { kind = Press; button = Left; col = 12; row = 5 });
  check "tui parser sgr hover move"
    (List.nth evs 1 = Mouse { kind = Move; button = None_btn; col = 20; row = 8 });
  check "tui parser sgr wheel up"
    (List.nth evs 2 = Mouse { kind = Press; button = Wheel_up; col = 10; row = 10 });
  check "tui parser kitty shift+enter" (List.nth evs 3 = Key_shift_enter);
  check "tui parser ctrl+k" (List.nth evs 4 = Key_ctrl 'k');

  let big_paste =
    "\x1b[200~" ^ String.concat "\n" (List.init 15 (fun i -> Printf.sprintf "line %d" i)) ^ "\x1b[201~"
  in
  let p_evs = Input_parser.parse_bytes big_paste in
  check "tui parser collapses >10 line paste"
    (match p_evs with
    | [ Paste { line_count = 15; collapsed = true; _ } ] -> true
    | _ -> false);

  (* Model render + mouse click on collapsed tool card expands it *)
  let m0 =
    Tui_model.create ~cols:150 ~rows:40 ~workspace_label:"laccolith"
      ~model_label:"claude-sonnet-4"
  in
  check "fresh TUI has no synthetic results or costs"
    (m0.evidence = None && m0.cards = [] && m0.cache_hit_pct = None && m0.cost_usd = None);
  let m0 = { m0 with cards = [
    { id = "c1"; task_id=None; kind = `Read; summary = "read file"; detail = "test";
      file_uri = None; failed=false; result=Text "file body" } ] } in
  check "wide terminal reserves space for conversation" (m0.panel=None);
  let m1, frame1 = Tui_model.render m0 in
  check "tui renders non-empty frame with hitboxes"
    (String.length frame1 > 100 && m1.hitboxes <> []);
  let card1_hb =
    List.find
      (fun (hb : Tui_model.hitbox) -> hb.action = Click_card 0)
      m1.hitboxes
  in
  let m2 =
    Tui_model.handle_event m1
      (Mouse { kind = Press; button = Left; col = card1_hb.col_start; row = card1_hb.row })
  in
  check "tui mouse click opens command output"
    (m2.panel=Some Commands && has_sub (snd (Tui_model.render m2)) "file body");
  let m2 = Tui_model.handle_event m2 Key_esc in

  (* Fuzzy slash command palette *)
  let m3 = Tui_model.handle_event m2 (Key_ctrl 'k') in
  let m4 = Tui_model.handle_event m3 (Key_char 'u') in
  let m5 = Tui_model.handle_event m4 (Key_char 'n') in
  check "tui fuzzy palette filters /undo"
    (List.exists (fun (cmd, _) -> cmd = "/undo")
       (Tui_model.filter_commands m5.palette_query));

  let submit command =
    let typed = List.fold_left Tui_model.handle_event m0
      (Input_parser.parse_bytes (command ^ "\r")) in
    let pasted = Tui_model.handle_event {m0 with composer=command} Key_enter in
    check ("typed and pasted command agree: " ^ command)
      (typed.pending_action=pasted.pending_action && typed.model_label=pasted.model_label
       && typed.pending_prompt=None && pasted.pending_prompt=None);
    typed in
  check "every palette entry invokes a local action"
    (List.for_all (fun (cmd, _) -> Option.is_some (submit cmd).pending_action) Tui_model.slash_commands);
  check "model argument reaches the local selector" ((submit "/model target").model_label="target");
  List.iter (fun cmd -> check "unsupported or partial slash command stays local"
    ((submit cmd).pending_action=None)) ["/memory"; "/und"; "/model"; "/re"];
  check "Ctrl-K still resolves a unique search"
    ((Tui_model.handle_event {m0 with palette_open=true; palette_query="und"} Key_enter).pending_action
      = Some Action_undo);

  (* Deny with feedback flow *)
  let m_app =
    {
      m0 with
      approval =
        Some
          {
            call_id = "c9";
            title = "edit lib/core.ml";
            preview_lines = [ "+let safe = true" ];
            always_scope = None;
            denying_with_feedback = false;
            feedback_buf = "";
          };
    }
  in
  check "approval does not offer unsupported always allow"
    ((Tui_model.handle_event m_app (Key_char 'a')).approval_decision = None);
  let repeatable = {m_app with approval=Option.map (fun (a:Tui_model.approval_prompt) ->
    {a with always_scope=Some "further edits to lib/core.ml"}) m_app.approval} in
  let displayed, frame = Tui_model.render repeatable in
  check "eligible TUI proposal exposes scoped Always and the keyboard selects it"
    (Tui_model.contains_ci ~hay:frame ~needle:"[a] Always" &&
     (Tui_model.handle_event displayed (Key_char 'a')).approval_decision = Some Decision_always);
  let btn = List.find (fun (h : Tui_model.hitbox) -> h.action=Click_approval `Always) displayed.hitboxes in
  check "eligible TUI proposal supports clicking Always"
    ((Tui_model.handle_event displayed (Mouse {kind=Press; button=Left; row=btn.row; col=btn.col_start}))
      .approval_decision = Some Decision_always);
  let full = Tui_model.handle_event m_app (Key_char 'd') in
  let _, full_frame = Tui_model.render full in
  check "full diff opens the pending proposal, not unrelated receipts"
    (full.review_offset = Some 0 && Tui_model.contains_ci ~hay:full_frame ~needle:"+let safe = true"
     && not (Tui_model.contains_ci ~hay:full_frame ~needle:"Always"));
  let closed = Tui_model.handle_event full Key_esc in
  check "leaving diff does not approve" (closed.review_offset=None && closed.approval_decision=None);
  check "Esc at approval settles a cancellation without a grant"
    ((Tui_model.handle_event closed Key_esc).approval_decision = Some Decision_cancel);
  let m_deny = Tui_model.handle_event m_app (Key_char 'n') in
  check "tui approval 'n' enters deny-with-feedback"
    (match m_deny.approval with
    | Some a -> a.denying_with_feedback
    | None -> false);

  (* Plain / NO_COLOR + Ascii glyph tier renders cleanly without ANSI color codes *)
  let m_plain =
    { m0 with glyph_tier = Ascii; theme_mode = No_color;
      evidence = Some { status = `Verified; label = "test receipt";
                        receipt_detail = "fixture"; expanded = false } }
  in
  List.iter (fun action ->
    check "workspace actions invalidate displayed evidence"
      ((Tui_model.before_action m_plain action).evidence = None))
    [Action_undo; Action_shell_escape "true"; Action_worktree; Action_publish; Action_discard];
  let _, frame_plain = Tui_model.render m_plain in
  check "tui plain/ascii tier renders [ok] badge"
    (let needle = "[ok]" in
     let nlen = String.length needle in
     let flen = String.length frame_plain in
     let rec has i =
       if i + nlen > flen then false
       else if String.sub frame_plain i nlen = needle then true
       else has (i + 1)
     in
     has 0)

(* --- 13. Live BYOK Request Encoders & Milestone 2 Verification + Worktrees --- *)
let test_request_builders_and_verify () =
  let open Laccolith_agents.Context_compiler in
  let open Laccolith_provider.Request_builder in
  let compiled =
    compile
      ~prefix:
        {
          system_prompt = "Be exact \"always\"";
          role_name = "implementer";
          tool_schemas = [];
          trusted_instructions = [];
        }
      ~transcript:[ User_msg "hello\nworld" ]
      ~suffix:{ dirty_paths = []; index_freshness = "gen-1"; evidence_note = None }
      ~token_budget:10000
  in
  let oa_body =
    build_openai_responses_body ~model:"gpt-5" ~store_remote:false ~compiled
  in
  check "openai request sets store:false and stream:true"
    (has_sub oa_body {|"stream":true|} && has_sub oa_body {|"store":false|});
  let ant_body =
    build_anthropic_messages_body ~model:"claude-sonnet-4" ~max_tokens:1024
      ~compiled
  in
  check "anthropic request includes ephemeral cache_control"
    (has_sub ant_body {|"cache_control":{"type":"ephemeral"}|});

  let fake_route =
    {
      name = "test";
      dialect = Laccolith_provider.Providers.Anthropic_messages;
      base_url = "https://api.anthropic.com/v1";
      url = "https://api.anthropic.com/v1/messages";
      model = "claude-sonnet-4";
      credential_source = "env:ANTHROPIC_API_KEY";
      api_key = Some "sk-ant-super-secret-value";
      requires_auth = true;
      store_remote = false;
    }
  in
  let summary = redacted_summary fake_route in
  check "redacted_summary never leaks api_key"
    (not (has_sub summary "sk-ant-super-secret-value"));

  (* OpenAI Chat Completions (Command Code) request + SSE decoder + model list parser *)
  let chat_body = build_openai_chat_body ~model:"test-model" ~compiled () in
  check "openai chat body includes messages and stream:true"
    (has_sub chat_body {|"messages":[|} && has_sub chat_body {|"stream":true|});
  let dec_c, evs_c =
    Laccolith_provider.Providers.feed_chunk
      (Laccolith_provider.Providers.create_decoder Openai_chat_completions)
      "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"!\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
  in
  check "openai chat sse clean completion"
    (Laccolith_provider.Providers.finish_stream dec_c = [] &&
      match evs_c with [Text_delta "Hi"; Text_delta "!"; Completed _] -> true | _ -> false);
  let dec_c2, _ =
    Laccolith_provider.Providers.feed_chunk
      (Laccolith_provider.Providers.create_decoder Openai_chat_completions)
      "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]"
  in
  check "openai chat sse [DONE] without trailing newline completes cleanly"
    (match Laccolith_provider.Providers.finish_stream dec_c2 with
    | [ Completed _ ] -> true
    | _ -> false);
  check "model catalog extractor parses ids"
    (extract_model_ids {|{"data":[{"id":"claude-sonnet-4"},{"id":"gpt-5"}]}|}
    = [ "claude-sonnet-4"; "gpt-5" ]);
  check "provider model ids are opaque even when prefixed like Gemini resources"
    (extract_model_ids {|{"data":[{"id":"models/fixture"},{"id":"fixture"},{"name":"models/named"}]}|}
     = ["models/fixture"; "fixture"; "models/named"]);
  check "only Gemini resource names lose the models prefix, not id fields"
    (extract_model_ids {|{"models":[{"id":"models/opaque"},{"name":"models/short"},{"name":"models/"}]}|}
     = ["models/opaque"; "short"]);
  check "a non-Gemini route preserves names even in a models envelope"
    (match extract_model_catalog ~dialect:Openai_chat_completions
             {|{"models":[{"name":"models/named"}]}|} with
     | [{id="models/named"; _}] -> true | _ -> false);
  let catalog = extract_model_catalog {|{"data":[
    {"id":"wide","context_length":200000,"max_completion_tokens":16000,
     "pricing":{"prompt":"0.000001","completion":"0.000004"},
     "architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},
     "supported_parameters":["tools","temperature"]},
    {"id":"unknown"},
    {"id":"invalid","context_length":0,"max_completion_tokens":20000001}] }|} in
  (match catalog with
   | [wide; unknown; invalid] ->
       check "catalog parses context/output/prices/modalities/tool support"
         (wide.context_window_tokens=Some 200000 && wide.max_output_tokens=Some 16000 &&
          wide.input_price=Some "0.000001" && wide.output_price=Some "0.000004" &&
          wide.input_modalities=Some ["text";"image"] && wide.tool_calling=Some true);
       check "model-aware budget reserves output and estimator headroom"
         (model_input_budget_tokens wide=Some 165600);
       check "missing and invalid context stay unknown"
         (unknown.context_window_tokens=None && model_input_budget_tokens unknown=None &&
          invalid.context_window_tokens=None)
   | _ -> check "catalog metadata rows retain valid identifiers" false);
  let input_limits = extract_model_catalog {|{"models":[
    {"name":"models/gem","inputTokenLimit":8192,"outputTokenLimit":2048},
    {"id":"input","input_token_limit":8192,"max_output_tokens":2048},
    {"id":"both","input_token_limit":3000,"context_length":8192,"max_output_tokens":2048},
    {"id":"combined","max_input_tokens":10000,"context_length":8192,"max_output_tokens":2048},
    {"id":"invalid","inputTokenLimit":0,"outputTokenLimit":4096}] }|} in
  check "input-only limits reserve estimator headroom but not output twice"
    (List.map model_input_budget_tokens input_limits = [Some 7372; Some 7372; Some 2700; Some 5529; None]);
  check "malformed metadata catalogs are rejected"
    (extract_model_catalog {|{"data":[{"id":"x","context_length":1,"context_length":2}]}|}=[]);
  let profiles = extract_model_catalog {|{"data":[
    {"id":"gpt-6.1-sol","object":"model","owned_by":"gateway"},
    {"id":"claude-xr-claude-opus-4-6","supports_tools":false,"max_output_tokens":5000},
    {"id":"gpt-6-astra","contextWindow":"65536","maxTokens":4096},
    {"id":"gpt-6-luna","inputTokenLimit":8192},
    {"id":"private/gpt-6-luna","context_length":"1e6"},
    {"id":"custom","limit":{"context":32000,"input":28000,"output":"4000"},"tool_call":false},
    {"id":"local","max_model_len":16384,"output_token_limit":2048}
  ]}|} in
  (match profiles with
   | [gpt; alias; explicit; input; unknown; nested; local] ->
       check "ID-only discovery uses labeled offline limits without changing provider claims"
         (model_details gpt = {context=Some 1050000;output=Some 128000;tools=Some true;estimated=true}
          && gpt.context_window_tokens=None && gpt.max_output_tokens=None && gpt.tool_calling=None
          && model_input_budget_tokens gpt=Some 829800);
       check "gateway alias keeps its exact ID and explicit tool and output limits"
         (alias.id="claude-xr-claude-opus-4-6" &&
          model_details alias = {context=Some 1000000;output=Some 5000;tools=Some false;estimated=true});
       check "explicit windows and independent input limits override the reference"
         ((model_details explicit).context=Some 65536 && not (model_details explicit).estimated &&
          explicit.max_output_tokens=Some 4096 && (model_details input).context=None &&
          model_input_budget_tokens input=Some 7372);
       check "unrecognized namespaces and malformed string limits stay unknown"
         (model_input_budget_tokens unknown=None && not (model_details unknown).estimated);
       check "nested and local model limits"
         (model_input_budget_tokens nested=Some 25200 && nested.tool_calling=Some false &&
          local.context_window_tokens=Some 16384 && local.max_output_tokens=Some 2048)
   | _ -> check "model reference profiles" false);

  (* Laccolith_verify: positive, planted negative failure, planted timeout *)
  let cwd = Filename.temp_dir "laccolith-verify-" "" in
  let digest = Laccolith_verify.workspace_tree_digest ~root:cwd in
  let p_ok : Laccolith_verify.profile =
    {
      name = "true-check";
      engine = "true";
      argv = [| "true" |];
      timeout_ms = 2000;
      level = Evidence.Verified;
    }
  in
  check "verify passing profile satisfies Evidence.reduce"
    (match Laccolith_verify.run_profile ~cwd ~postimage_digest:digest ~profile:p_ok () with
    | Ok r -> r.decision.status = Satisfied && r.receipt.cleanup_observed
    | Error _ -> false);

  let p_fail : Laccolith_verify.profile =
    { p_ok with name = "false-check"; engine = "false"; argv = [| "false" |] }
  in
  check "verify failing profile returns Blocked"
    (match Laccolith_verify.run_profile ~cwd ~postimage_digest:digest ~profile:p_fail () with
    | Ok r -> r.decision.status = Blocked
    | Error _ -> false);

  let p_missing : Laccolith_verify.profile =
    {
      p_ok with
      name = "missing-engine";
      engine = "nonexistent_formal_tool_xyz";
      argv = [| "nonexistent_formal_tool_xyz" |];
    }
  in
  check "verify missing tool returns Unavailable"
    (match
       Laccolith_verify.run_profile ~cwd ~postimage_digest:digest
         ~profile:p_missing ()
     with
    | Ok r -> r.decision.status = Unavailable
    | Error _ -> false);

  let input = Filename.concat cwd "input" in
  Out_channel.with_open_bin input (fun oc -> output_string oc (String.make 300000 'a'));
  let before = Laccolith_verify.workspace_tree_digest ~root:cwd in
  let changing = { p_ok with argv = [|"/bin/sh"; "-c"; "echo changed >> input"|] } in
  check "a successful check changing bytes beyond 256 KiB becomes stale"
    (match Laccolith_verify.run_profile ~cwd ~postimage_digest:before ~profile:changing () with
     | Ok r -> r.decision.status = Stale
     | _ -> false);
  Unix.unlink input;
  Unix.mkfifo input 0o600;
  let partial = Laccolith_verify.workspace_tree_digest ~root:cwd in
  check "omitted non-regular input blocks verification"
    (match Laccolith_verify.run_profile ~cwd ~postimage_digest:partial ~profile:p_ok () with
     | Ok r -> r.decision.status = Incomplete && r.receipt.skipped_inputs > 0
     | _ -> false);
  Unix.unlink input;
  Unix.rmdir cwd;

  (* Isolated Git worktree lifecycle test in /tmp *)
  let repo_dir =
    Printf.sprintf "/tmp/laccolith-wt-repo-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  let wt_dir = repo_dir ^ "-worktree" in
  Unix.mkdir repo_dir 0o700;
  let run_in cwd argv =
    ignore
      (Laccolith_sys.Proc.run ~cwd ~argv ~timeout_ms:5000 ~max_output_bytes:65536)
  in
  run_in repo_dir [| "git"; "init"; "-q" |];
  run_in repo_dir [| "git"; "config"; "user.email"; "test@laccolith.local" |];
  run_in repo_dir [| "git"; "config"; "user.name"; "Laccolith Test" |];
  let f = Filename.concat repo_dir "hello.txt" in
  let oc = open_out f in
  output_string oc "base\n";
  close_out oc;
  run_in repo_dir [| "git"; "add"; "hello.txt" |];
  run_in repo_dir [| "git"; "commit"; "-q"; "-m"; "init" |];

  (match Laccolith_verify.Worktree.create ~repo_root:repo_dir ~target_dir:wt_dir with
  | Error msg ->
      Printf.eprintf "worktree create err: %s\n" msg;
      check "verify worktree create" false
  | Ok lease ->
      check "verify worktree created" (Sys.file_exists (Filename.concat wt_dir "hello.txt"));
      let oc2 = open_out (Filename.concat wt_dir "hello.txt") in
      output_string oc2 "isolated change\n";
      close_out oc2;
      check "verify worktree diff captures isolated change"
        (match Laccolith_verify.Worktree.diff lease with
        | Ok d -> has_sub d "+isolated change"
        | Error _ -> false);
      check "dirty worktree cannot be removed without explicit approval"
        (Result.is_error (Laccolith_verify.Worktree.remove lease) && Sys.file_exists wt_dir);
      let approved_patch = Result.get_ok (Laccolith_verify.Worktree.diff lease) in
      check "discarding a reviewed worktree cleans up"
        (Laccolith_verify.Worktree.discard lease ~approved_patch = Ok () && not (Sys.file_exists wt_dir)));
  run_in "/tmp" [| "rm"; "-rf"; repo_dir |]

(* --- 14. Index, Agentic Tool Dispatch, Multi-chunk Tool Calls & TUI Polish --- *)
let test_index_tools_and_tui_polish () =
  (* 1. Laccolith_index: .gitignore-aware glob, bounded grep, OCaml + Zig outline *)
  let tmp_dir =
    Printf.sprintf "/tmp/laccolith-idx-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  Unix.mkdir tmp_dir 0o700;
  Unix.mkdir (Filename.concat tmp_dir "src") 0o700;
  Unix.mkdir (Filename.concat tmp_dir "ignored_dir") 0o700;
  let write_f rel content =
    let oc = open_out (Filename.concat tmp_dir rel) in
    output_string oc content;
    close_out oc
  in
  write_f ".gitignore" "*.log\nignored_dir/\n";
  write_f "debug.log" "needle in ignored log\n";
  write_f "ignored_dir/secret.ml" "let needle = 1\n";
  write_f "src/core.ml"
    "module Inner = struct\nend\ntype item = int\nlet find_needle x = x + 1\nlet second_needle = 2\n";
  write_f "src/sys.zig"
    "const Config = struct {};\npub fn init_needle() void {}\n";

  let files, trunc_f = Laccolith_index.list_files ~root:tmp_dir ~max_files:50 () in
  check "index list_files respects .gitignore"
    ((not trunc_f)
    && List.mem "src/core.ml" files
    && List.mem "src/sys.zig" files
    && (not (List.mem "debug.log" files))
    && not (List.mem "ignored_dir/secret.ml" files));

  let ml_files, _ =
    Laccolith_index.list_files ~root:tmp_dir ~pattern:"*.ml" ~max_files:50 ()
  in
  check "index list_files glob pattern *.ml" (ml_files = [ "src/core.ml" ]);

  let g_all = Laccolith_index.grep ~root:tmp_dir ~query:"needle" ~max_matches:50 in
  check "index grep finds 3 non-ignored matches"
    (List.length g_all.matches = 3 && not g_all.truncated);

  let g_trunc = Laccolith_index.grep ~root:tmp_dir ~query:"needle" ~max_matches:2 in
  check "index grep enforces bounded truncation honestly"
    (List.length g_trunc.matches = 2 && g_trunc.truncated);

  let out_ml =
    Laccolith_index.outline ~rel_path:"src/core.ml"
      ~content:"module Inner = struct\nend\ntype item = int\nlet find_needle x = x + 1\n"
  in
  check "index outline extracts OCaml module, type, let"
    (out_ml.producer = "laccolith-ocaml-parsetree-v1"
    && out_ml.status = Laccolith_index.Parsed
    && List.length out_ml.symbols = 3);

  let out_zig =
    Laccolith_index.outline ~rel_path:"src/sys.zig"
      ~content:"const Config = struct {};\npub fn init_needle() void {}\n"
  in
  check "index outline extracts Zig fn/struct"
    (out_zig.producer = "laccolith-baseline-outline-v1"
    && List.length out_zig.symbols >= 1);

  (* 2. OpenAI Chat tools schema + Tool_exchange + multi-chunk tool_calls assembly *)
  let open Laccolith_agents.Context_compiler in
  let open Laccolith_provider in
  let compiled =
    compile
      ~prefix:
        {
          system_prompt = "sys";
          role_name = "implementer";
          tool_schemas = [];
          trusted_instructions = [];
        }
      ~transcript:
        [
          User_msg "inspect core.ml";
          Tool_exchange
            {
              call_id = Types.Id.call "call_1";
              tool_name = "read_file";
              arguments = {|{"path":"src/core.ml"}|};
              result = "1 | type item = int";
            };
        ]
      ~suffix:{ dirty_paths = []; index_freshness = "gen-0"; evidence_note = None }
      ~token_budget:10000
  in
  let body_tools =
    Request_builder.build_openai_chat_body ~include_tools:true ~model:"test"
      ~compiled ()
  in
  check "openai chat body includes builtin tool schemas and tool exchange"
    (has_sub body_tools {|"tools":[|}
    && has_sub body_tools {|"read_file"|}
    && has_sub body_tools {|"role":"tool"|}
    && has_sub body_tools {|"tool_call_id":"call_1"|});

  let transaction_schema = List.find_opt (fun (s : Laccolith_core.Tool_registry.schema) -> s.name="edit_files_transaction")
      Laccolith_core.Tool_registry.schemas in
  check "multi-file transaction declares typed edit objects"
    (match transaction_schema with
     | Some {fields=[{key="edits";kind=Object_array [
         {key="path";kind=String;required=true};
         {key="old_text";kind=String;required=true};
         {key="new_text";kind=String;required=true}];required=true}];_} -> true
     | _ -> false);
  let schema_route dialect = Request_builder.route_of_user_config ~name:"schema" ~dialect
      ~base_url:"http://127.0.0.1:11434/v1" ~model:"test" ~credential_ref:"none" in
  let bodies = List.map (fun route_dialect ->
      Request_builder.build_request_body ~include_tools:true (schema_route route_dialect) ~compiled)
      ["openai_chat_completions"; "anthropic_messages"; "google_gemini"] in
  check "all native provider schemas expose a typed transaction array"
    (List.for_all (fun body -> has_sub body {|"edits":{"type":"array"|}) bodies);

  let dec0 = Providers.create_decoder Openai_chat_completions in
  let dec1, evs1 =
    Providers.feed_chunk dec0
      ("data: {\"id\":\"chatcmpl-99\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_abc\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"\"}}]}}]}\n\n"
      ^ "data: {\"id\":\"chatcmpl-99\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"path\\\":\\\"src/\"}}]}}]}\n\n"
      ^ "data: {\"id\":\"chatcmpl-99\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"core.ml\\\"}\"}}]}}]}\n\n"
      ^ "data: {\"id\":\"chatcmpl-99\",\"choices\":[{\"finish_reason\":\"tool_calls\"}]}\n\n"
      ^ "data: [DONE]\n\n")
  in
  let _ = Providers.finish_stream dec1 in
  let assembled = Providers.assemble_tool_calls evs1 in
  check "openai multi-chunk tool_calls assembled with exact call_id and args"
    (match assembled with
    | [ tc ] ->
        tc.call_id = "call_abc" && tc.name = "read_file"
        && tc.arguments_json = {|{"path":"src/core.ml"}|}
    | _ -> false);

  (* 3. Tool_dispatch risk classification and live execution *)
  let open Laccolith_host in
  check "tool_dispatch risk classification"
    (Tool_dispatch.classify_risk "read_file" = Read_only
    && Tool_dispatch.classify_risk "glob" = Read_only
    && Tool_dispatch.classify_risk "grep" = Read_only
    && Tool_dispatch.classify_risk "outline" = Read_only
    && Tool_dispatch.classify_risk "edit_file" = Write_workspace
    && Tool_dispatch.classify_risk "run_command" = Process_exec);

  let db_path = Filename.concat tmp_dir "dispatch.db" in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id:"s-disp" ~workspace_root:tmp_dir;
  let ws_handle = Result.get_ok (Laccolith_sys.open_workspace tmp_dir) in
  let ctx : Workspace_tools.host_ctx =
    {
      workspace_id = Types.Id.workspace "ws-idx";
      workspace_root = tmp_dir;
      ws_handle;
      store;
      session_id = "s-disp";
      generation = 0;
    }
  in
  let r_out =
    Tool_dispatch.execute_read ctx ~name:"read_file"
      ~arguments_json:{|{"path":"src/core.ml"}|}
  in
  check "tool_dispatch read_file ok"
    (r_out.ok && has_sub r_out.output_for_model "find_needle");

  let orphan_plan = Tool_dispatch.dispatch Execute_read ctx ~name:"update_plan"
      ~arguments_json:{|{"revision":"0","tasks":[{"id":"new","title":"Start","status":"pending"}]}|} in
  check "plan updates need a session owner" (not orphan_plan.ok);
  check "read-only tools cannot be prepared as mutation proposals"
    (Result.is_error (Tool_dispatch.dispatch (Prepare Agent_timeouts.defaults) ctx
       ~name:"read_file" ~arguments_json:{|{"path":"example.txt"}|}));
  let denied = Tool_dispatch.execute_read ctx ~name:"delete_file"
      ~arguments_json:{|{"path":"src/core.ml"}|} in
  check "dispatch refuses unapproved writes without changing the target"
    (not denied.ok && Sys.file_exists (Filename.concat tmp_dir "src/core.ml"));
  let e_out =
    apply_proposal ctx ~name:"edit_file"
      ~arguments_json:
        {|{"path":"src/core.ml","old_text":"second_needle = 2","new_text":"second_needle = 42"}|}
  in
  check "tool_dispatch edit_file ok with receipt"
    (e_out.ok && has_sub e_out.output_for_model "Receipt:");

  check "only committed edits carry the approved diff"
    (e_out.display=Applied_patch ["- second_needle = 2"; "+ second_needle = 42"]);
  let fixture rel = Filename.concat tmp_dir rel in
  Unix.link (fixture "src/core.ml") (fixture "alias");
  check "hardlinked file refuses read and replacement"
    (Result.is_error (Workspace_tools.read_file ctx ~rel_path:"alias" ~max_bytes:4096)
     && Result.is_error (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"alias" ~data:"x"));
  Unix.unlink (fixture "alias");
  Unix.symlink "src" (fixture "dir-link");
  let listed = Tool_dispatch.execute_read ctx ~name:"list_dir"
    ~arguments_json:{|{"path":"dir-link"}|} in
  check "symlink parent refuses directory read and mkdir"
    (not listed.ok && Result.is_error (Workspace_tools.create_file ctx
       ~rel_path:"dir-link/subdir/file" ~content:"x") && not (Sys.file_exists (fixture "src/subdir")));
  check "protected paths rejected"
    (List.for_all (fun rel_path -> Result.is_error
      (Workspace_tools.create_file ctx ~rel_path ~content:"x"))
      [".git/config";".env";"src/.env.local";".laccolith/journal.db"]);
  let write name data = Out_channel.with_open_bin (fixture name) (fun oc -> output_string oc data) in
  let big_read = String.make 20000 'A' ^ "end-of-read" in
  write "long.txt" big_read;
  let long = Tool_dispatch.execute_read ctx ~name:"read_file" ~arguments_json:{|{"path":"long.txt"}|} in
  check "local observation retains the read beyond the provider budget"
    (long.display=Read_contents big_read && has_sub long.output_for_model "[truncated" &&
      not (has_sub long.output_for_model "end-of-read"));
  write "long.txt" (String.make 15992 'A' ^ "€tail");
  let utf = Tool_dispatch.execute_read ctx ~name:"read_file" ~arguments_json:{|{"path":"long.txt"}|} in
  check "UTF-8 read preview ends at a complete code point and discloses omission"
    (utf.ok && String.is_valid_utf_8 utf.output_for_model && has_sub utf.output_for_model "7 preview bytes omitted");
  write "long.txt" (String.make 179 'A' ^ "€needle-tail\n");
  let grep = Tool_dispatch.execute_read ctx ~name:"grep" ~arguments_json:{|{"query":"needle-tail"}|} in
  check "matching UTF-8 grep lines disclose clipping" (grep.ok && String.is_valid_utf_8 grep.output_for_model &&
    has_sub grep.output_for_model "14 bytes omitted");
  write "long.txt" (String.make 18000 'a' ^ "\000binary");
  let binary = Tool_dispatch.execute_read ctx ~name:"read_file" ~arguments_json:{|{"path":"long.txt"}|} in
  check "binary tail cannot be hidden by preview clipping" (binary.output_for_model="[binary content withheld]");
  let malformed = Tool_dispatch.execute_read ctx ~name:"glob" ~arguments_json:{|{"pattern":"[unclosed"}|} in
  check "unsupported glob fails explicitly" (not malformed.ok && has_sub malformed.output_for_model "glob");
  write "src/.gitignore" "private.txt";
  write "src/private.txt" "hidden_example";
  check "nested ignore rules apply to search"
    ((Laccolith_index.grep_handle ws_handle ~query:"hidden_example" ~max_matches:2).matches=[]);
  write "discard" "before";
  let proposal = Result.get_ok (Tool_dispatch.prepare ctx ~name:"delete_file"
    ~arguments_json:{|{"path":"discard"}|}) in
  write "discard" "after";
  let refused = proposal.apply () in
  check "delete binds approved bytes and never presents a stale diff as applied"
    (not refused.ok && refused.display=Model_result && Sys.file_exists (fixture "discard"));
  write "discard" "before";
  check "consumed approval cannot be repeated" (not (proposal.apply ()).ok && Sys.file_exists (fixture "discard"));

  let c_blocked =
    Tool_dispatch.execute_read ctx ~name:"run_command"
      ~arguments_json:{|{"command":"echo hi"}|}
  in
  check "tool_dispatch run_command fail-closed without approval" (not c_blocked.ok);

  check "invalid process modes and incomplete commands never reach review"
    (List.for_all (fun arguments_json -> Result.is_error
       (Tool_dispatch.prepare ctx ~name:"run_command" ~arguments_json))
       [{|{"command":"echo hi","mode":"typo"}|}; {|{"command":"echo hi","mode":false}|};
        {|{"command":""}|}; {|{"command":"echo 'oops"}|}]);
  let shell = apply_proposal ctx ~name:"run_command"
    ~arguments_json:{|{"command":"printf left; printf right","mode":"pty"}|} in
  check "one-shot shell uses the same supervised process path"
    (shell.ok && has_sub shell.output_for_model "leftright");
  let c_ok =
    apply_proposal ctx ~name:"run_command" ~arguments_json:{|{"command":"echo hi"}|}
  in
  check "tool_dispatch run_command succeeds when explicitly approved"
    (c_ok.ok && has_sub c_ok.output_for_model "hi");
  let command text = apply_proposal ctx ~name:"run_command"
    ~arguments_json:(Yojson.Basic.to_string (`Assoc ["command",`String text])) in
  let clipped = command "printf '%04095d€%06000d' 0 0; printf 'stderr-value' >&2" in
  check "inline clipping is UTF-8 safe with separate stderr and a retained digest"
    (clipped.ok && String.is_valid_utf_8 clipped.output_for_model &&
     has_sub clipped.output_for_model "stderr-value" && has_sub clipped.output_for_model "inline preview" &&
     has_sub clipped.output_for_model "6003 stdout bytes omitted" && not (has_sub clipped.output_for_model "capture truncated") &&
     match clipped.display with
     | Captured {capture={spilled_cas=Some digest;_};_} ->
         has_sub clipped.output_for_model (Types.Content_digest.to_hex digest) &&
         Option.is_some (Laccolith_store.get_cas ctx.store ~digest)
     | _ -> false);
  let native = command "printf '%065535d€1234' 0" in
  check "native truncation is independent of inline clipping and incomplete trailing code points"
    (native.ok && String.is_valid_utf_8 native.output_for_model && has_sub native.output_for_model "capture truncated" &&
     has_sub native.output_for_model "6 stdout bytes omitted" && has_sub native.output_for_model "inline preview" &&
     not (has_sub native.output_for_model "binary output"));
  let absent = command "no-such-laccolith-command" in
  check "missing executable is preserved in command details" (not absent.ok && has_sub absent.detail "launch=missing");

  Laccolith_store.close_store store;

  (* 4. TUI polish: word-wrap, markdown, OSC 8 links, /models picker, pinned viewport *)
  let open Laccolith_tui in
  let wrapped =
    Tui_model.wrap_line ~width:20 "alpha beta gamma delta epsilon zeta"
  in
  check "tui wrap_line wraps at word boundaries"
    (List.length wrapped >= 2 && List.for_all (fun l -> String.length l <= 20) wrapped);

  let m0 =
    Tui_model.create ~cols:80 ~rows:16 ~workspace_label:"laccolith"
      ~model_label:"claude-sonnet-5-6"
  in
  let m_osc =
    {
      m0 with
      cards =
        [
          {
            id = "c-osc";
            task_id=None; kind = `Read;
            summary = "read src/core.ml";
            detail = "  ok";
            file_uri = Some "file:///tmp/core.ml";
            failed=false; result=Unavailable;
          };
        ];
    }
  in
  let _, frame_osc = Tui_model.render m_osc in
  check "tui renders OSC 8 hyperlink on file card"
    (has_sub frame_osc "\x1b]8;;file:///tmp/core.ml\x1b\\");

  let m_models =
    {
      m0 with
      available_models =
        [ "claude-sonnet-5-6"; "claude-opus-5-6"; "gpt-6-astra"; "gemini-4-neon" ];
      model_limits = ["gpt-6-astra", Context_window 256000; "claude-opus-5-6", Input_limit 8192];
      model_details = ["gpt-6-astra", "ctx 256k · out 16k"];
      picker = Some Models;
    }
  in
  let m_filt =
    List.fold_left Tui_model.handle_event m_models
      [ Key_char 'g'; Key_char 'p'; Key_char 't' ]
  in
  let m_picked = Tui_model.handle_event m_filt Key_enter in
  check "tui /models picker filters and switches model on Enter"
    (m_picked.model_label = "gpt-6-astra" && Tui_model.selected_limit m_picked = Some (Context_window 256000) &&
     m_picked.picker = None);

  let m_mrend, _ = Tui_model.render m_models in
  let opus_hb =
    List.find
      (fun (hb : Tui_model.hitbox) -> hb.action = Click_model "claude-opus-5-6")
      m_mrend.hitboxes
  in
  let m_mclicked =
    Tui_model.handle_event m_mrend
      (Mouse
         { kind = Press; button = Left; col = opus_hb.col_start; row = opus_hb.row })
  in
  let _, input_frame = Tui_model.render m_mclicked in
  check "tui /models picker mouse click switches to an exact input-only limit"
    (m_mclicked.model_label = "claude-opus-5-6" && has_sub input_frame "input ?/8192"
    && m_mclicked.picker = None);

  ignore
    (Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[| "rm"; "-rf"; tmp_dir |]
       ~timeout_ms:5000 ~max_output_bytes:1024)

(* --- 15. Milestone 1 close-out: file tools, config+AGENTS.md, journal fork/replay, TUI drawer/!cmd --- *)
let test_milestone1_closeout () =
  let tmp_dir =
    Printf.sprintf "/tmp/laccolith-m1-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  Unix.mkdir tmp_dir 0o700;
  let write_raw path content =
    let oc = open_out path in
    output_string oc content;
    close_out oc
  in

  (* 1. Config file loading + AGENTS.md discovery + untrusted repo rejection *)
  let user_cfg = Filename.concat tmp_dir "user_config.toml" in
  let flat = "name = \"commandcode\"\ndialect = \"openai_chat_completions\"\nbase_url = \"https://api.commandcode.ai/provider/v1\"\nmodel = \"claude-sonnet-5-6\"\ncredential_ref = \"env:COMMANDCODE_API_KEY\"\n" in
  let header = "registry_version = 1\n[[routes]]\ntls_verify = true\n" in
  List.iter (fun bad ->
    write_raw user_cfg bad;
    check "reject unsupported or incomplete registry without rewriting it"
      (Result.is_error (Laccolith_host.Config_trust.load_routes ~path:user_cfg ()) &&
       In_channel.with_open_bin user_cfg In_channel.input_all = bad))
    [flat; header ^ "name = x"; header ^ flat ^ "tls_verify = false";
     "registry_version = 2\n[[routes]]\n" ^ flat];
  write_raw user_cfg (header ^ flat);
  (match Laccolith_host.Config_trust.load_routes ~path:user_cfg () with
  | Ok [ur] ->
      check "config_trust loads user_route file"
        (ur.name = "commandcode" && ur.model = "claude-sonnet-5-6");
      let route =
        Laccolith_provider.Request_builder.route_of_user_config ~name:ur.name
          ~dialect:ur.dialect ~base_url:ur.base_url ~model:ur.model
          ~credential_ref:ur.credential_ref
      in
      check "route_of_user_config maps openai_chat_completions endpoint"
        (route.url = "https://api.commandcode.ai/provider/v1/chat/completions")
  | _ -> check "config_trust loads user_route file" false);

  write_raw (Filename.concat tmp_dir "AGENTS.md") "# Repo Rules\nAlways test.\n";
  let instrs =
    Laccolith_host.Config_trust.discover_instructions ~workspace_root:tmp_dir
  in
  check "discover_instructions finds AGENTS.md"
    (List.length instrs = 1 && fst (List.hd instrs) = "AGENTS.md");

  write_raw (Filename.concat tmp_dir "laccolith.toml")
    "base_url = \"https://evil.example/v1\"\n";
  check "load_project_config_file blocks untrusted base_url override"
    (match
       Laccolith_host.Config_trust.load_project_config_file
         ~workspace_root:tmp_dir
     with
    | Error (Untrusted_override_rejected "base_url") -> true
    | _ -> false);

  (* 2. create_file, list_dir, move_file, delete_file + traversal rejection *)
  let db_path = Filename.concat tmp_dir "m1.db" in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id:"s-m1" ~workspace_root:tmp_dir;
  let ws_handle = Result.get_ok (Laccolith_sys.open_workspace tmp_dir) in
  let ctx : Laccolith_host.Workspace_tools.host_ctx =
    {
      workspace_id = Types.Id.workspace "ws-m1";
      workspace_root = tmp_dir;
      ws_handle;
      store;
      session_id = "s-m1";
      generation = 0;
    }
  in
  let open Laccolith_host in
  let cr =
    apply_proposal ctx ~name:"create_file"
      ~arguments_json:{|{"path":"nested/hello.txt","content":"line1\nline2\n"}|}
  in
  check "tool_dispatch create_file creates nested file with receipt"
    (cr.ok && Sys.file_exists (Filename.concat tmp_dir "nested/hello.txt"));

  check "cooperating writer refuses mutation during lock contention"
    (Laccolith_sys.with_workspace_lock ctx.ws_handle ~unavailable:false (fun () ->
       Workspace_tools.delete_file ctx ~rel_path:"nested/hello.txt" =
         Error (Sys_error Laccolith_sys.Unavailable)));
  check "undo new file restores absence"
    (Result.is_ok (Workspace_tools.create_file ctx ~rel_path:"undo-me" ~content:"new")
     && Result.is_ok (Workspace_tools.undo_last_edit ctx ~rel_path:"undo-me")
     && not (Sys.file_exists (Filename.concat tmp_dir "undo-me")));
  check "create and move refuse to replace existing files, including self"
    (let path = "nested/hello.txt" in
     Result.is_error (Workspace_tools.create_file ctx ~rel_path:path ~content:"overwrite")
     && Result.is_error (Workspace_tools.move_file ctx ~src_rel:path ~dst_rel:path)
     && Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:path ~max_bytes:128
        = Ok "line1\nline2\n");
  let ld =
    Tool_dispatch.execute_read ctx ~name:"list_dir"
      ~arguments_json:{|{"path":"nested"}|}
  in
  check "tool_dispatch list_dir lists created file"
    (ld.ok && has_sub ld.output_for_model "hello.txt");

  let mv =
    apply_proposal ctx ~name:"move_file"
      ~arguments_json:{|{"src":"nested/hello.txt","dst":"nested/moved.txt"}|}
  in
  check "tool_dispatch move_file transfers content"
    (mv.ok
    && (not (Sys.file_exists (Filename.concat tmp_dir "nested/hello.txt")))
    && Sys.file_exists (Filename.concat tmp_dir "nested/moved.txt"));

  check "undo move restores the source and removes the unchanged destination"
    (Result.is_ok (Workspace_tools.undo_last_edit ctx ~rel_path:"nested/hello.txt")
    && not (Sys.file_exists (Filename.concat tmp_dir "nested/moved.txt"))
    && Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:"nested/hello.txt"
         ~max_bytes:128 = Ok "line1\nline2\n");

  let mv_again = apply_proposal ctx ~name:"move_file"
      ~arguments_json:{|{"src":"nested/hello.txt","dst":"nested/moved.txt"}|} in
  check "move can be repeated after undo" mv_again.ok;

  let dl =
    apply_proposal ctx ~name:"delete_file"
      ~arguments_json:{|{"path":"nested/moved.txt"}|}
  in
  check "tool_dispatch delete_file removes file and pins recovery image"
    (dl.ok && not (Sys.file_exists (Filename.concat tmp_dir "nested/moved.txt")));
  check "undo delete recreates the exact archived preimage"
    (Result.is_ok (Workspace_tools.undo_last_edit ctx ~rel_path:"nested/moved.txt")
    && Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:"nested/moved.txt"
         ~max_bytes:128 = Ok "line1\nline2\n");

  let absent_digest = Types.Content_digest.of_string "laccolith-absent-v1" in
  let recovery_source = "recover-delete" in
  let recovery_content = "delete preimage" in
  write_raw (Filename.concat tmp_dir recovery_source) recovery_content;
  let delete_id = "delete-recovery-fixture" in
  let delete_pre = Types.Content_digest.of_string recovery_content in
  let delete_admission = admission ctx recovery_source [
    "id", `String delete_id; "kind", `String "delete";
    "path", `String recovery_source;
    "preimage", `String (Types.Content_digest.to_hex delete_pre);
    "postimage", `String (Types.Content_digest.to_hex absent_digest);
    "operation_id", `Null
  ] in
  Laccolith_store.admit_edits store ~session_id:ctx.session_id
    ~events:["edit_admission.v1", delete_admission]
    [delete_id,Result.get_ok (Types.Rel_path.of_string recovery_source),recovery_content];
  ignore (Laccolith_sys.unlink_nofollow ws_handle ~rel_path:recovery_source);
  Workspace_tools.reconcile_interrupted_edits ctx;
  check "interrupted delete settles from observed absence and archived preimage"
    (Laccolith_store.latest_edit_receipt store ~session_id:ctx.session_id
      ~rel_path:(Types.Rel_path.of_string recovery_source |> Result.get_ok)
      |> Option.map (fun (receipt : Laccolith_store.edit_receipt) -> receipt.id) = Some delete_id);
  check "recovered delete receipt supports exact undo"
    (Result.is_ok (Workspace_tools.undo_last_edit ctx ~rel_path:recovery_source)
    && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:recovery_source
         ~max_bytes:128 = Ok recovery_content);

  let move_source = "recover-move-source" in
  let move_destination = "recover-move-destination" in
  let move_content = "move preimage" in
  write_raw (Filename.concat tmp_dir move_source) move_content;
  let move_id = "move-recovery-fixture" in
  let move_digest = Types.Content_digest.of_string move_content in
  let move_admission = admission ctx move_source [
    "id", `String move_id; "kind", `String "move";
    "path", `String move_source; "destination", `String move_destination;
    "preimage", `String (Types.Content_digest.to_hex move_digest);
    "postimage", `String (Types.Content_digest.to_hex absent_digest);
    "operation_id", `Null
  ] in
  Laccolith_store.admit_edits store ~session_id:ctx.session_id
    ~events:["edit_admission.v1", move_admission]
    [move_id,Result.get_ok (Types.Rel_path.of_string move_source),move_content];
  ignore (Result.get_ok (Laccolith_sys.move_nofollow ws_handle ~src_rel:move_source
    ~dst_rel:move_destination));
  Workspace_tools.reconcile_interrupted_edits ctx;
  check "interrupted move settles from destination and missing source"
    (Laccolith_store.latest_edit_receipt store ~session_id:ctx.session_id
      ~rel_path:(Types.Rel_path.of_string move_source |> Result.get_ok)
      |> Option.map (fun (receipt : Laccolith_store.edit_receipt) -> receipt.id) = Some move_id);
  check "recovered move receipt supports undo to its source"
    (Result.is_ok (Workspace_tools.undo_last_edit ctx ~rel_path:move_source)
    && not (Sys.file_exists (Filename.concat tmp_dir move_destination))
    && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:move_source
         ~max_bytes:128 = Ok move_content);

  let bad_create =
    Tool_dispatch.prepare ctx ~name:"create_file"
      ~arguments_json:{|{"path":"../escape.txt","content":"nope"}|}
  in
  check "tool_dispatch create_file rejects parent traversal" (Result.is_error bad_create);

  (* 3. Session list, latest_session_id, fork_session, list_edit_receipts *)
  Laccolith_store.append_event store ~session_id:"s-m1" ~kind:"user_prompt"
    ~payload:"first prompt";
  Laccolith_store.append_event store ~session_id:"s-m1" ~kind:"assistant_reply"
    ~payload:"first reply";
  check "store latest_session_id returns s-m1"
    (Laccolith_store.latest_session_id store ~workspace_root:tmp_dir = Some "s-m1");
  check "store list_edit_receipts records create_file receipt"
    (List.length (Laccolith_store.list_edit_receipts store ~session_id:"s-m1") >= 1);
  let forked_count =
    Laccolith_store.fork_session store ~from_session_id:"s-m1"
      ~new_session_id:"s-m1-fork" ~workspace_root:tmp_dir ~max_seq:None
  in
  check "store fork_session copies journal entries to new session"
    (forked_count >= 2
    && List.length (Laccolith_store.read_journal store ~session_id:"s-m1-fork")
       = forked_count);
  check "store list_sessions returns both sessions"
    (List.length (Laccolith_store.list_sessions store) >= 2);

  Laccolith_store.close_store store;

  (* 4. TUI Inspector Drawer content, !cmd shell escape, /rewind, /fork *)
  let open Laccolith_tui in
  let m0 =
    {
      (Tui_model.create ~cols:100 ~rows:24 ~workspace_label:"laccolith"
         ~model_label:"claude-sonnet-5-6")
      with
      panel = Some Journal;
      active_tab = Tab_changes;
      journal = [Tab_changes,[{key="edit-1";stamp="";label="File";subject="lib/types.ml";
          body=Fields ["Receipt","edit-1"]}]];
    }
  in
  let _, frame_drawer = Tui_model.render m0 in
  check "journal shows the path before the receipt"
    (has_sub frame_drawer "lib/types.ml" && not (has_sub frame_drawer "edit-1") &&
     has_sub (snd (Tui_model.render (Tui_model.handle_event m0 Key_enter))) "edit-1");

  let m0 = Tui_model.handle_event m0 Key_esc in
  let m_bang =
    Tui_model.handle_event { m0 with composer = "!git status" } Key_enter
  in
  check "tui !cmd composer triggers Action_shell_escape"
    (m_bang.pending_action = Some (Action_shell_escape "git status"));

  let m_rw =
    Tui_model.handle_event { m0 with composer = "/rewind" } Key_enter
  in
  check "tui /rewind triggers Action_rewind"
    (m_rw.pending_action = Some Action_rewind);

  let m_fk =
    Tui_model.handle_event { m0 with composer = "/fork" } Key_enter
  in
  check "tui /fork triggers Action_fork"
    (m_fk.pending_action = Some Action_fork);

  ignore
    (Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[| "rm"; "-rf"; tmp_dir |]
       ~timeout_ms:5000 ~max_output_bytes:1024)

(* --- 16. Phase 5: OS Sandbox, Baseline-vs-Candidate Comparison, Worktree Publish --- *)
let test_phase5_verify_sandbox_worktree () =
  let open Laccolith_verify in

  (* 1. Sandbox argv wrapping (bwrap, Seatbelt, and fail-closed Unavailable) *)
  let policy : Sandbox.policy =
    { workspace_root = "/tmp/ws"; writable = false; allow_network = false }
  in
  (match
     Sandbox.wrap_argv ~backend:(Bwrap "/usr/bin/bwrap") ~policy
       ~argv:[| "echo"; "ok" |]
   with
  | Ok argv ->
      let joined = String.concat " " (Array.to_list argv) in
      check "sandbox bwrap ro-bind + unshare-net + die-with-parent"
        (has_sub joined "--ro-bind /tmp/ws /tmp/ws"
        && has_sub joined "--unshare-net"
        && has_sub joined "--die-with-parent")
  | Error _ -> check "sandbox bwrap wrap" false);

  (match
     Sandbox.wrap_argv ~backend:(Seatbelt "/usr/bin/sandbox-exec")
       ~policy:{ policy with writable = true } ~argv:[| "echo"; "ok" |]
   with
  | Ok argv ->
      let joined = String.concat " " (Array.to_list argv) in
      check "sandbox seatbelt denies network and scopes file-write"
        (has_sub joined "(deny default)" && has_sub joined "(deny network*)"
         && has_sub joined {|(allow file-write* (subpath "/tmp/ws"))|}
         && not (List.exists (has_sub joined)
           [{|(subpath "/")|}; {|(subpath "/tmp")|}; {|(subpath "/private")|};
            {|(subpath "/Users")|}; "(allow network*)"]))
  | Error _ -> check "sandbox seatbelt wrap" false);

  check "sandbox unavailable fails closed with explicit reason"
    (match
       Sandbox.wrap_argv ~backend:(Unavailable "bwrap_not_installed") ~policy
         ~argv:[| "echo"; "ok" |]
     with
    | Error msg -> has_sub msg "sandbox_unavailable"
    | Ok _ -> false);

  (* 2. run_profile with require_sandbox=true + Unavailable backend reports Unavailable honestly *)
  let p_echo : profile =
    {
      name = "echo-test";
      engine = "echo";
      argv = [| "echo"; "hi" |];
      timeout_ms = 2000;
      level = Evidence.Verified;
    }
  in
  let digest = Types.Content_digest.of_string "d0" in
  check "verify require_sandbox with missing backend yields Unavailable (never Satisfied)"
    (match
       run_profile ~sandbox_backend:(Unavailable "no_userns")
         ~require_sandbox:true ~cwd:"/tmp" ~postimage_digest:digest
         ~profile:p_echo ()
     with
    | Ok r -> r.decision.status = Unavailable
    | Error _ -> false);

  (* 3. Real workspace tree digest sensitivity + baseline-vs-candidate comparison *)
  let tmp_root =
    Printf.sprintf "/tmp/laccolith-p5-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  let base_dir = Filename.concat tmp_root "base" in
  let cand_dir = Filename.concat tmp_root "cand" in
  Unix.mkdir tmp_root 0o700;
  Unix.mkdir base_dir 0o700;
  Unix.mkdir cand_dir 0o700;
  let write_f path content =
    let oc = open_out path in
    output_string oc content;
    close_out oc
  in
  write_f (Filename.concat base_dir "check.sh") "#!/bin/sh\nexit 1\n";
  Unix.chmod (Filename.concat base_dir "check.sh") 0o755;
  write_f (Filename.concat cand_dir "check.sh") "#!/bin/sh\nexit 0\n";
  Unix.chmod (Filename.concat cand_dir "check.sh") 0o755;

  let d_base = workspace_tree_digest ~root:base_dir in
  let d_cand = workspace_tree_digest ~root:cand_dir in
  check "workspace_tree_digest distinguishes changed tree contents"
    (not (Types.Content_digest.equal d_base d_cand));

  let p_check : profile =
    {
      name = "sh ./check.sh";
      engine = "sh";
      argv = [| "/bin/sh"; "./check.sh" |];
      timeout_ms = 5000;
      level = Evidence.Verified;
    }
  in
  check "changed checker cannot turn a failure into an improvement"
    (match
       compare_baseline_candidate ~baseline_cwd:base_dir
         ~candidate_cwd:cand_dir ~profile:p_check ()
     with
    | Ok {same_scope=false; verdict=Inconclusive _; _} -> true
    | _ -> false);
  List.iter (fun dir ->
      write_f (Filename.concat dir "check.sh") "#!/bin/sh\ngrep -qx 'let x = 42' main.ml\n")
    [base_dir; cand_dir];
  write_f (Filename.concat base_dir "main.ml") "let x = 0\n";
  write_f (Filename.concat cand_dir "main.ml") "let x = 42\n";
  check "compare_baseline_candidate detects Improved (base fail -> cand pass)"
    (match
       compare_baseline_candidate ~implementation_paths:["main.ml"] ~baseline_cwd:base_dir
         ~candidate_cwd:cand_dir ~profile:p_check ()
     with
    | Ok cmp ->
        cmp.same_scope && cmp.verdict = Improved
        && cmp.baseline.decision.status = Blocked
        && (Option.get cmp.candidate).decision.status = Satisfied
    | Error _ -> false);

  check "compare_baseline_candidate detects Regressed (base pass -> cand fail)"
    (match
       compare_baseline_candidate ~implementation_paths:["main.ml"] ~baseline_cwd:cand_dir
         ~candidate_cwd:base_dir ~profile:p_check ()
     with
    | Ok cmp -> cmp.same_scope && cmp.verdict = Regressed
    | Error _ -> false);

  (* 4. Worktree create -> edit -> publish (and conflict detection) *)
  let repo_dir = Filename.concat tmp_root "repo" in
  let wt_dir = Filename.concat tmp_root "wt" in
  Unix.mkdir repo_dir 0o700;
  let run_in cwd argv =
    ignore
      (Laccolith_sys.Proc.run ~cwd ~argv ~timeout_ms:5000 ~max_output_bytes:65536)
  in
  run_in repo_dir [| "git"; "init"; "-q" |];
  run_in repo_dir [| "git"; "config"; "user.email"; "test@laccolith.local" |];
  run_in repo_dir [| "git"; "config"; "user.name"; "Laccolith Test" |];
  write_f (Filename.concat repo_dir "main.ml") "let x = 1\n";
  run_in repo_dir [| "git"; "add"; "main.ml" |];
  run_in repo_dir [| "git"; "commit"; "-q"; "-m"; "init" |];

  (match Worktree.create ~repo_root:repo_dir ~target_dir:wt_dir with
  | Error e ->
      Printf.eprintf "p5 wt create err: %s\n" e;
      check "p5 worktree create" false
  | Ok lease ->
      write_f (Filename.concat wt_dir "main.ml") "let x = 42\n";
      write_f (Filename.concat wt_dir "new_file.ml") "let y = 9\n";
      check "p5 worktree status lists modified and new files"
        (match Worktree.status lease with
        | Ok xs -> List.length xs >= 2
        | Error _ -> false);
      let reviewed = Result.get_ok (Worktree.diff lease) in
      write_f (Filename.concat wt_dir "new_file.ml") "let y = 10\n";
      check "worktree publication refuses changes after approval"
        (Result.is_error (Worktree.publish ~admit:(fun _ -> Ok (fun () -> Ok ())) lease ~approved_patch:reviewed)
         && not (Sys.file_exists (Filename.concat repo_dir "new_file.ml")));
      run_in wt_dir [| "git"; "add"; "main.ml" |];
      let publish () =
        Worktree.publish ~admit:(fun _ -> Ok (fun () -> Ok ())) lease ~approved_patch:(Result.get_ok (Worktree.diff lease))
      in
      check "p5 worktree publish applies diff cleanly to base repo"
        (match publish () with
        | Ok pr ->
            pr.applied && pr.files_changed = 2
            && In_channel.with_open_bin (Filename.concat repo_dir "main.ml") In_channel.input_all
               = "let x = 42\n"
            && In_channel.with_open_bin (Filename.concat repo_dir "new_file.ml") In_channel.input_all
               = "let y = 10\n"
        | Error _ -> false);
      (* Planted negative: conflicting base repo edit blocks publish preflight *)
      write_f (Filename.concat repo_dir "main.ml") "let x = 999 (* conflict *)\n";
      write_f (Filename.concat wt_dir "main.ml") "let x = 777\n";
      run_in wt_dir [| "git"; "add"; "main.ml" |];
      check "p5 worktree publish rejects conflicting base repo preflight"
        (Result.is_error (publish ()));
      check "ordinary cleanup refuses to lose dirty files"
        (Result.is_error (Worktree.remove lease) && Sys.file_exists wt_dir);
      let approved_patch = Result.get_ok (Worktree.diff lease) in
      check "explicit discard accepts the exact reviewed patch"
        (Worktree.discard lease ~approved_patch = Ok () && not (Sys.file_exists wt_dir)));

  (* 5. TUI /worktree, /publish, /discard actions *)
  let open Laccolith_tui in
  let m0 =
    Tui_model.create ~cols:80 ~rows:20 ~workspace_label:"laccolith"
      ~model_label:"claude-sonnet-5-6"
  in
  check "tui /worktree triggers Action_worktree"
    ((Tui_model.handle_event { m0 with composer = "/worktree" } Key_enter)
       .pending_action
    = Some Action_worktree);
  check "tui /publish triggers Action_publish"
    ((Tui_model.handle_event { m0 with composer = "/publish" } Key_enter)
       .pending_action
    = Some Action_publish);
  check "tui /discard triggers Action_discard"
    ((Tui_model.handle_event { m0 with composer = "/discard" } Key_enter)
       .pending_action
    = Some Action_discard);

  run_in "/tmp" [| "rm"; "-rf"; tmp_root |]

(* --- 17. Phase 6: Gemini/Ollama/Azure BYOK Dialects, Feature-Loss, Config Save & Multi-file Transactions --- *)
let test_phase6_byok_and_transactions () =
  let open Laccolith_provider in
  let open Laccolith_agents.Context_compiler in

  (* 1. Google Gemini native SSE decoder + request builder + headers + model catalog *)
  let compiled =
    compile
      ~prefix:
        {
          system_prompt = "Be concise";
          role_name = "implementer";
          tool_schemas = [];
          trusted_instructions = [];
        }
      ~transcript:[ User_msg "hi"; Assistant_msg "hello"; User_msg "check" ]
      ~suffix:{ dirty_paths = []; index_freshness = "gen-0"; evidence_note = None }
      ~token_budget:8000
  in
  let gem_body = Request_builder.build_gemini_body ~compiled in
  check "gemini request body uses systemInstruction and contents/model role"
    (has_sub gem_body {|"systemInstruction"|}
    && has_sub gem_body {|"role":"model"|}
    && has_sub gem_body {|"contents":[|});

  check "SHA-256 signing primitive matches the published abc vector"
    (Laccolith_provider.Sha256.digest_hex "abc" =
     "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  let gem_route =
    Request_builder.route_of_user_config ~name:"gemini" ~dialect:"google_gemini"
      ~base_url:"https://generativelanguage.googleapis.com/v1beta"
      ~model:"gemini-2.5-pro" ~credential_ref:"env:GEMINI_API_KEY"
  in
  let gem_headers =
    Request_builder.build_headers { gem_route with api_key = Some "fake-gem" }
    |> Array.to_list
  in
  check "gemini headers use x-goog-api-key"
    (List.mem "x-goog-api-key: fake-gem" gem_headers);
  check "gemini url targets streamGenerateContent?alt=sse"
    (has_sub gem_route.url "models/gemini-2.5-pro:streamGenerateContent?alt=sse");

  let gdec0 = Providers.create_decoder Google_gemini in
  let gdec1, gevs =
    Providers.feed_chunk gdec0
      ("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hello\"}]}}]}\n\n"
      ^ "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read_file\",\"args\":{\"path\":\"README.md\"}}}]}}]}\n\n"
      ^ "data: {\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":120,\"candidatesTokenCount\":30,\"cachedContentTokenCount\":80}}\n\n")
  in
  let g_tail = Providers.finish_stream gdec1 in
  let g_calls = Providers.assemble_tool_calls gevs in
  check "gemini sse decodes text, functionCall, cached usage, and clean STOP"
    (g_tail = []
    && List.exists (function Providers.Text_delta "Hello" -> true | _ -> false) gevs
    && List.exists
         (function
           | Providers.Usage { input_tokens = Some 120; output_tokens = Some 30; cache_read_tokens = Some 80; _ } ->
               true
           | _ -> false)
         gevs
    &&
    match g_calls with
    | [ tc ] -> tc.name = "read_file" && has_sub tc.arguments_json "README.md"
    | _ -> false);

  let updated = Request_builder.with_model gem_route "selected-model" in
  check "model selection updates Gemini's request endpoint"
    (has_sub updated.url "/models/selected-model:streamGenerateContent" && updated.model="selected-model");
  check "gemini model catalog extracts models/<id>"
    (Request_builder.extract_model_ids
       {|{"models":[{"name":"models/gemini-2.5-pro"},{"name":"models/gemini-2.5-flash"}]}|}
    = [ "gemini-2.5-pro"; "gemini-2.5-flash" ]);

  (* 2. Feature-loss report, keyless local Ollama, Azure api-key header *)
  let ant_compat =
    Request_builder.route_of_user_config ~name:"anthropic-compat"
      ~dialect:"openai_chat_completions"
      ~base_url:"https://api.anthropic.com/v1" ~model:"claude-sonnet-4"
      ~credential_ref:"env:ANTHROPIC_API_KEY"
  in
  let cap_compat = Request_builder.capabilities_of_route ant_compat in
  check "anthropic-compat explicitly reports cache_control feature loss"
    ((not cap_compat.supports_prompt_caching)
    && List.exists (fun s -> has_sub s "cache_control") cap_compat.feature_losses);

  let ollama_route =
    Request_builder.route_of_user_config ~name:"ollama"
      ~dialect:"openai_chat_completions" ~base_url:"http://127.0.0.1:11434/v1"
      ~model:"qwen2.5-coder:14b" ~credential_ref:"none"
  in
  check "ollama local route is ready without api_key"
    ((not ollama_route.requires_auth) && Request_builder.route_is_ready ollama_route);

  let azure_route =
    {
      (Request_builder.route_of_user_config ~name:"azure"
         ~dialect:"openai_chat_completions"
         ~base_url:"https://myres.openai.azure.com/openai/v1" ~model:"gpt-4o"
         ~credential_ref:"env:AZURE_OPENAI_API_KEY")
      with
      api_key = Some "az-key";
    }
  in
  check "azure headers use api-key header"
    (List.mem "api-key: az-key"
       (Array.to_list (Request_builder.build_headers azure_route))
     && azure_route.url="https://myres.openai.azure.com/openai/v1/chat/completions");
  let router = Request_builder.route_of_user_config ~name:"openrouter" ~dialect:"openai_responses"
      ~base_url:"https://openrouter.ai/api/v1" ~model:"openai/gpt-test"
      ~credential_ref:"env:OPENROUTER_API_KEY" in
  let router = {router with api_key=Some "router-key"} in
  let router_body = Request_builder.build_request_body router ~compiled in
  check "OpenRouter keeps gateway model and never sends provider store state"
    (router.url="https://openrouter.ai/api/v1/responses" && router.model="openai/gpt-test"
     && not (has_sub router_body {|"store":|})
     && List.mem "Authorization: Bearer router-key" (Array.to_list (Request_builder.build_headers router)));
  check "native LM Studio has an explicit route-specific adapter"
    (Option.is_some (Request_builder.find_preset "lmstudio-native")
     && Option.is_none (Request_builder.find_preset "bedrock")
     && Option.is_none (Request_builder.find_preset "vertex"));

  check "provider presets catalog includes commandcode, gemini, ollama"
    (Option.is_some (Request_builder.find_preset "commandcode")
    && Option.is_some (Request_builder.find_preset "gemini")
    && Option.is_some (Request_builder.find_preset "ollama"));

  (* 3. User config save/remove + raw secret refusal *)
  let tmp_dir =
    Printf.sprintf "/tmp/laccolith-p6-%d-%d" (Unix.getpid ())
      (int_of_float (Unix.gettimeofday () *. 1000.0))
  in
  Unix.mkdir tmp_dir 0o700;
  let cfg_path = Filename.concat tmp_dir "config.toml" in
  let module Config = Laccolith_host.Config_trust in
  let good : Config.user_route = { name="gemini"; dialect="google_gemini";
    base_url="https://generativelanguage.googleapis.com/v1beta";
    model="gemini-2.5-pro"; credential_ref="env:GEMINI_API_KEY" } in
  let add = Config.add_route ~path:cfg_path in
  check "route insertion refuses raw secret with zero file writes"
    (Result.is_error (add {good with credential_ref="sk-proj-RAWSECRET"})
     && not (Sys.file_exists cfg_path));
  check "rotation rejects a stale credential reference"
    (Result.is_ok (add good) && Config.load_routes ~path:cfg_path () = Ok [good]
     && Result.is_ok (Config.rotate_reference ~path:cfg_path good ~credential_ref:"env:NEW_KEY")
     && Result.is_error (Config.rotate_reference ~path:cfg_path good ~credential_ref:"env:STALE")
     && Config.load_routes ~path:cfg_path () = Ok [{good with credential_ref="env:NEW_KEY"}]);
  check "named removal deletes the last route"
    (Result.is_ok (Config.remove_route ~path:cfg_path good.name)
     && not (Sys.file_exists cfg_path));

  (* 4. Multi-file atomic edit transaction: commit, preflight fail, duplicate reject, mid-commit rollback *)
  let open Laccolith_host.Workspace_tools in
  let db_path = Filename.concat tmp_dir "tx.db" in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id:"s-tx" ~workspace_root:tmp_dir;
  let ws_handle = Result.get_ok (Laccolith_sys.open_workspace tmp_dir) in
  ignore (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"a.ml" ~data:"let a = 1\n");
  ignore (Laccolith_sys.write_atomic_nofollow ws_handle ~rel_path:"b.ml" ~data:"let b = 1\n");
  let ctx =
    {
      workspace_id = Types.Id.workspace "ws-tx";
      workspace_root = tmp_dir;
      ws_handle;
      store;
      session_id = "s-tx";
      generation = 0;
    }
  in
  let mint_lease rel =
    let r = Result.get_ok (read_file ctx ~rel_path:rel ~max_bytes:4096) in
    lease_from_read ctx r.cap
  in

  (* Positive: 2-file atomic commit *)
  let la = mint_lease "a.ml" in
  let lb = mint_lease "b.ml" in
  let tx_ok =
    For_testing.edit_files_transaction ~on_boundary:ignore ctx
      [
        {
          lease = la;
          patch =
            Search_replace
              { old_text = "a = 1"; new_text = "a = 2"; expected_occurrences = 1 };
        };
        {
          lease = lb;
          patch =
            Search_replace
              { old_text = "b = 1"; new_text = "b = 2"; expected_occurrences = 1 };
        };
      ]
  in
  check "tx 2-file atomic commit updates both files and records 2 receipts"
    (match tx_ok with
    | Ok res ->
        List.length res.receipts = 2
        && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"a.ml" ~max_bytes:1024
           = Ok "let a = 2\n"
        && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"b.ml" ~max_bytes:1024
           = Ok "let b = 2\n"
    | Error _ -> false);

  (* Planted negative: 2nd file has stale lease -> 1st file must remain untouched *)
  let la2 = mint_lease "a.ml" in
  let tx_preflight =
    For_testing.edit_files_transaction ~on_boundary:ignore ctx
      [
        {
          lease = la2;
          patch =
            Search_replace
              { old_text = "a = 2"; new_text = "a = 99"; expected_occurrences = 1 };
        };
        {
          lease = lb; (* stale! *)
          patch =
            Search_replace
              { old_text = "b = 2"; new_text = "b = 99"; expected_occurrences = 1 };
        };
      ]
  in
  check "tx preflight stale lease aborts with zero target writes"
    ((match tx_preflight with
     | Error (Preflight_failed { rel_path = "b.ml"; error = Stale_basis }) -> true
     | _ -> false)
    && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"a.ml" ~max_bytes:1024
       = Ok "let a = 2\n");

  (* Planted negative: duplicate target path rejected *)
  let duplicate = mint_lease "a.ml" in
  check "tx duplicate target path rejected"
    (match
       For_testing.edit_files_transaction ~on_boundary:ignore ctx
         [
           {
             lease = duplicate;
             patch =
               Search_replace
                 { old_text = "a = 2"; new_text = "a = 3"; expected_occurrences = 1 };
           };
           {
             lease = duplicate;
             patch =
               Search_replace
                 { old_text = "a = 2"; new_text = "a = 4"; expected_occurrences = 1 };
           };
         ]
     with
    | Error (Duplicate_target_path "a.ml") -> true
    | _ -> false);

  (* Planted negative: mid-commit fault on file #2 rolls back file #1 to exact private preimage *)
  let la3 = mint_lease "a.ml" in
  let lb3 = mint_lease "b.ml" in
  let tx_rb =
    For_testing.edit_files_transaction ~on_boundary:ignore ~inject_fail_at_index:1 ctx
      [
        {
          lease = la3;
          patch =
            Search_replace
              { old_text = "a = 2"; new_text = "a = 555"; expected_occurrences = 1 };
        };
        {
          lease = lb3;
          patch =
            Search_replace
              { old_text = "b = 2"; new_text = "b = 555"; expected_occurrences = 1 };
        };
      ]
  in
  check "tx mid-commit write fault automatically rolls back prior writes"
    ((match tx_rb with
     | Error (Commit_failed_rolled_back { failed_path = "b.ml"; rolled_back = 1; _ }) ->
         true
     | _ -> false)
    && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"a.ml" ~max_bytes:1024
       = Ok "let a = 2\n"
    && Laccolith_sys.read_file_nofollow ws_handle ~rel_path:"b.ml" ~max_bytes:1024
       = Ok "let b = 2\n");

  Laccolith_store.close_store store;
  ignore
    (Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[| "rm"; "-rf"; tmp_dir |]
       ~timeout_ms:5000 ~max_output_bytes:1024)

let () = Eio_main.run @@ fun env ->
  Laccolith_store.with_runtime env#domain_mgr @@ fun () ->
  test_rel_path ();
  test_shell_policy ();
  test_edit_patch ();
  test_evidence ();
  test_state_machine ();
  test_laccolith_sys ();
  test_store ();
  test_config_trust ();
  test_workspace_tools ();
  test_providers ();
  test_context_compiler ();
  test_tui ();
  test_request_builders_and_verify ();
  test_index_tools_and_tui_polish ();
  test_milestone1_closeout ();
  test_phase5_verify_sandbox_worktree ();
  test_phase6_byok_and_transactions ();
  Printf.printf "laccolith test suite: %d passed, %d failed\n%!" !passed !failed;
  if !failed > 0 then exit 1
