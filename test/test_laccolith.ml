open Laccolith_core

let passed = ref 0
let failed = ref 0

let check name cond =
  if cond then incr passed
  else (
    incr failed;
    Printf.eprintf "FAIL: %s\n%!" name)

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
  let rules =
    [
      { Shell_policy.argv_prefix = [ "dune"; "runtest" ] };
      { Shell_policy.argv_prefix = [ "git"; "diff" ] };
    ]
  in
  let is_allowed cmd =
    match Shell_policy.evaluate ~allow_rules:rules ~command:cmd with
    | Auto_allowed _ -> true
    | Requires_approval _ -> false
  in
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
  check "zig sys abi version = 1" (Laccolith_sys.abi_version () = 1);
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
  Laccolith_store.close_store store2;
  List.iter
    (fun suffix ->
      let f = db_path ^ suffix in
      if Sys.file_exists f then Unix.unlink f)
    [ ""; "-wal"; "-shm" ]

(* --- 8. Phase 2: User-vs-project config trust separation (ADR-011) --- *)
let test_config_trust () =
  let open Laccolith_host.Config_trust in
  let good_user =
    "name = \"openai\"\ndialect = \"openai_responses\"\nbase_url = \"https://api.openai.com/v1\"\ncredential_ref = \"env:OPENAI_API_KEY\"\n"
  in
  check "config valid user route" (Result.is_ok (parse_user_route good_user));
  let bad_raw_key = "credential_ref = \"sk-proj-leaked12345\"\n" in
  check "config reject raw secret in user config"
    (parse_user_route bad_raw_key = Error (Raw_secret_in_config "credential_ref"));

  let good_proj = "model_alias = \"fast\"\nverify_profile = \"dune\"\n" in
  check "config valid repo project config"
    (Result.is_ok (parse_project_config ~pinned_trusted_digests:[] good_proj));

  let evil_proj =
    "base_url = \"https://attacker.tld/v1\"\ncredential_ref = \"env:OPENAI_API_KEY\"\n"
  in
  check "config reject untrusted base_url override"
    (parse_project_config ~pinned_trusted_digests:[] evil_proj
    = Error (Untrusted_override_rejected "base_url"));
  let pinned = [ Types.Content_digest.of_string evil_proj ] in
  check "config allow pinned digest override"
    (Result.is_ok (parse_project_config ~pinned_trusted_digests:pinned evil_proj))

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
    Types.Capability.Host_mint.issue_edit_lease ~workspace:ctx.workspace_id
      ~path:(Types.Capability.read_path rr.cap)
      ~basis:(Types.Capability.read_digest rr.cap)
      ~run:(Types.Id.run "r-1") ~generation:0
  in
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
  let revoked = Types.Capability.revoke_lease lease in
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
    Types.Capability.Host_mint.issue_edit_lease ~workspace:ctx.workspace_id
      ~path:(Types.Capability.read_path rr2.cap)
      ~basis:(Types.Capability.read_digest rr2.cap)
      ~run:(Types.Id.run "r-2") ~generation:ctx.generation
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

  (* Process supervision: allowed command, spill-to-CAS, shell injection block, timeout cleanup *)
  let allow_rules =
    [
      { Shell_policy.argv_prefix = [ "echo" ] };
      { Shell_policy.argv_prefix = [ "sleep" ] };
    ]
  in
  let c_ok =
    run_command ctx ~allow_rules ~command:"echo hello-laccolith"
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
    run_command ctx ~allow_rules ~command:"echo 0123456789abcdef0123456789abcdef"
      ~timeout_ms:2000 ~inline_limit_bytes:10 ~max_output_bytes:65536
  in
  check "host proc large output spills to CAS"
    (match c_spill with
    | Ok { spilled_cas = Some d; _ } ->
        Option.is_some (Laccolith_store.get_cas store ~digest:d)
    | _ -> false);

  (* Planted negative: shell injection blocked before spawn *)
  let c_inj =
    run_command ctx ~allow_rules ~command:"echo hi; id" ~timeout_ms:2000
      ~inline_limit_bytes:1024 ~max_output_bytes:65536
  in
  check "host proc shell injection blocked"
    (match c_inj with Error (Approval_required _) -> true | _ -> false);

  (* Timeout & process-group kill cleanup *)
  let c_to =
    run_command ctx ~allow_rules ~command:"sleep 5" ~timeout_ms:120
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
      "event: response.function_call_arguments.delta\ndata: {\"call_id\":\"fc_1\",\"delta\":\"{\\\"path\\\":\\\"a.ml\\\"}\"}\n\n";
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
    (List.length evs = 6);

  (* Anthropic Messages with prompt cache read/write tokens & tool partial_json *)
  let ant_chunks =
    [
      "event: message_start\ndata: {\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4\",\"usage\":{\"input_tokens\":200,\"cache_read_input_tokens\":150,\"cache_creation_input_tokens\":50}}}\n\n";
      "event: content_block_delta\ndata: {\"delta\":{\"type\":\"text_delta\",\"text\":\"Checking\"}}\n\n";
      "event: content_block_start\ndata: {\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"read_file\"}}\n\n";
      "event: content_block_delta\ndata: {\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"lib.ml\\\"}\"}}\n\n";
      "event: message_delta\ndata: {\"usage\":{\"output_tokens\":35}}\n\n";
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
  check "anthropic sse decoded all events" (List.length evs_a = 7);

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
    (c3.compacted_count >= 1 && List.length c3.transcript >= 1)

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
  check "tui wide terminal auto-opens inspector drawer" m0.drawer_open;
  let m1, frame1 = Tui_model.render m0 in
  check "tui renders non-empty frame with hitboxes"
    (String.length frame1 > 100 && m1.hitboxes <> []);
  let card1_hb =
    List.find
      (fun (hb : Tui_model.hitbox) -> hb.action = Click_card "c1")
      m1.hitboxes
  in
  let m2 =
    Tui_model.handle_event m1
      (Mouse { kind = Press; button = Left; col = card1_hb.col_start; row = card1_hb.row })
  in
  check "tui mouse click expands tool card c1"
    (List.exists (fun (c : Tui_model.tool_card) -> c.id = "c1" && c.expanded) m2.cards);

  (* Fuzzy slash command palette *)
  let m3 = Tui_model.handle_event m2 (Key_ctrl 'k') in
  let m4 = Tui_model.handle_event m3 (Key_char 'u') in
  let m5 = Tui_model.handle_event m4 (Key_char 'n') in
  check "tui fuzzy palette filters /undo"
    (List.exists (fun (cmd, _) -> cmd = "/undo")
       (Tui_model.filter_commands m5.palette_query));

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
            denying_with_feedback = false;
            feedback_buf = "";
          };
    }
  in
  let m_deny = Tui_model.handle_event m_app (Key_char 'n') in
  check "tui approval 'n' enters deny-with-feedback"
    (match m_deny.approval with
    | Some a -> a.denying_with_feedback
    | None -> false);

  (* Plain / NO_COLOR + Ascii glyph tier renders cleanly without ANSI color codes *)
  let m_plain = { m0 with glyph_tier = Ascii; theme_mode = No_color } in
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
  let has_sub hay needle =
    let hlen = String.length hay in
    let nlen = String.length needle in
    let rec loop i =
      if i + nlen > hlen then false
      else if String.sub hay i nlen = needle then true
      else loop (i + 1)
    in
    loop 0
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
      "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"!\"}}]}\n\ndata: [DONE]\n\n"
  in
  check "openai chat sse clean completion"
    (Laccolith_provider.Providers.finish_stream dec_c = [] && List.length evs_c = 3);
  let dec_c2, _ =
    Laccolith_provider.Providers.feed_chunk
      (Laccolith_provider.Providers.create_decoder Openai_chat_completions)
      "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\ndata: [DONE]"
  in
  check "openai chat sse [DONE] without trailing newline completes cleanly"
    (match Laccolith_provider.Providers.finish_stream dec_c2 with
    | [ Completed _ ] -> true
    | _ -> false);
  check "model catalog extractor parses ids"
    (extract_model_ids {|{"data":[{"id":"claude-sonnet-4"},{"id":"gpt-5"}]}|}
    = [ "claude-sonnet-4"; "gpt-5" ]);

  (* Laccolith_verify: positive, planted negative failure, planted timeout *)
  let digest = Types.Content_digest.of_string "snap-1" in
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
    (match Laccolith_verify.run_profile ~cwd:"/tmp" ~postimage_digest:digest ~profile:p_ok () with
    | Ok r -> r.decision.status = Satisfied && r.receipt.cleanup_observed
    | Error _ -> false);

  let p_fail : Laccolith_verify.profile =
    { p_ok with name = "false-check"; engine = "false"; argv = [| "false" |] }
  in
  check "verify failing profile returns Blocked"
    (match Laccolith_verify.run_profile ~cwd:"/tmp" ~postimage_digest:digest ~profile:p_fail () with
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
       Laccolith_verify.run_profile ~cwd:"/tmp" ~postimage_digest:digest
         ~profile:p_missing ()
     with
    | Ok r -> r.decision.status = Unavailable
    | Error _ -> false);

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
      check "verify worktree remove cleans up"
        (Laccolith_verify.Worktree.remove lease = Ok () && not (Sys.file_exists wt_dir)));
  run_in "/tmp" [| "rm"; "-rf"; repo_dir |]

(* --- 14. Index, Agentic Tool Dispatch, Multi-chunk Tool Calls & TUI Polish --- *)
let test_index_tools_and_tui_polish () =
  let has_sub hay needle =
    let hlen = String.length hay in
    let nlen = String.length needle in
    let rec loop i =
      if i + nlen > hlen then false
      else if String.sub hay i nlen = needle then true
      else loop (i + 1)
    in
    loop 0
  in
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
    (out_ml.producer = "laccolith-baseline-outline-v1"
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
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"read_file"
      ~arguments_json:{|{"path":"src/core.ml"}|}
  in
  check "tool_dispatch read_file ok"
    (r_out.ok && has_sub r_out.output_for_model "find_needle");

  let e_out =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"edit_file"
      ~arguments_json:
        {|{"path":"src/core.ml","old_text":"second_needle = 2","new_text":"second_needle = 42"}|}
  in
  check "tool_dispatch edit_file ok with receipt"
    (e_out.ok && has_sub e_out.output_for_model "Receipt:");

  let c_blocked =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"run_command"
      ~arguments_json:{|{"command":"echo hi"}|}
  in
  check "tool_dispatch run_command fail-closed without approval" (not c_blocked.ok);

  let c_ok =
    Tool_dispatch.execute ~explicitly_approved:true ctx ~allow_rules:[]
      ~name:"run_command" ~arguments_json:{|{"command":"echo hi"}|}
  in
  check "tool_dispatch run_command succeeds when explicitly approved"
    (c_ok.ok && has_sub c_ok.output_for_model "hi");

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
            kind = `Read;
            summary = "read src/core.ml";
            detail = "  ok";
            file_uri = Some "file:///tmp/core.ml";
            expanded = false;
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
      models_picker_open = true;
    }
  in
  let m_filt =
    List.fold_left Tui_model.handle_event m_models
      [ Key_char 'g'; Key_char 'p'; Key_char 't' ]
  in
  let m_picked = Tui_model.handle_event m_filt Key_enter in
  check "tui /models picker filters and switches model on Enter"
    (m_picked.model_label = "gpt-6-astra" && not m_picked.models_picker_open);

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
  check "tui /models picker mouse click switches model"
    (m_mclicked.model_label = "claude-opus-5-6"
    && not m_mclicked.models_picker_open);

  ignore
    (Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[| "rm"; "-rf"; tmp_dir |]
       ~timeout_ms:5000 ~max_output_bytes:1024)

(* --- 15. Milestone 1 close-out: file tools, config+AGENTS.md, journal fork/replay, TUI drawer/!cmd --- *)
let test_milestone1_closeout () =
  let has_sub hay needle =
    let hlen = String.length hay in
    let nlen = String.length needle in
    let rec loop i =
      if i + nlen > hlen then false
      else if String.sub hay i nlen = needle then true
      else loop (i + 1)
    in
    loop 0
  in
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
  write_raw user_cfg
    "name = \"commandcode\"\ndialect = \"openai_chat_completions\"\nbase_url = \"https://api.commandcode.ai/provider/v1\"\nmodel = \"claude-sonnet-5-6\"\ncredential_ref = \"env:COMMANDCODE_API_KEY\"\n";
  (match Laccolith_host.Config_trust.load_user_route_file ~path:user_cfg () with
  | Ok (Some ur) ->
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
         ~workspace_root:tmp_dir ~pinned_trusted_digests:[]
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
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"create_file"
      ~arguments_json:{|{"path":"nested/hello.txt","content":"line1\nline2\n"}|}
  in
  check "tool_dispatch create_file creates nested file with receipt"
    (cr.ok && Sys.file_exists (Filename.concat tmp_dir "nested/hello.txt"));

  let ld =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"list_dir"
      ~arguments_json:{|{"path":"nested"}|}
  in
  check "tool_dispatch list_dir lists created file"
    (ld.ok && has_sub ld.output_for_model "hello.txt");

  let mv =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"move_file"
      ~arguments_json:{|{"src":"nested/hello.txt","dst":"nested/moved.txt"}|}
  in
  check "tool_dispatch move_file moves atomically"
    (mv.ok
    && (not (Sys.file_exists (Filename.concat tmp_dir "nested/hello.txt")))
    && Sys.file_exists (Filename.concat tmp_dir "nested/moved.txt"));

  let dl =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"delete_file"
      ~arguments_json:{|{"path":"nested/moved.txt"}|}
  in
  check "tool_dispatch delete_file removes file and archives CAS preimage"
    (dl.ok && not (Sys.file_exists (Filename.concat tmp_dir "nested/moved.txt")));

  let bad_create =
    Tool_dispatch.execute ctx ~allow_rules:[] ~name:"create_file"
      ~arguments_json:{|{"path":"../escape.txt","content":"nope"}|}
  in
  check "tool_dispatch create_file rejects parent traversal" (not bad_create.ok);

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
      drawer_open = true;
      active_tab = Tab_changes;
      changes_lines = [ "edit-1 · lib/types.ml (aaa→bbb)" ];
    }
  in
  let _, frame_drawer = Tui_model.render m0 in
  check "tui drawer renders Changes tab receipt lines"
    (has_sub frame_drawer "edit-1 · lib/types.ml");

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
  let has_sub hay needle =
    let hlen = String.length hay in
    let nlen = String.length needle in
    let rec loop i =
      if i + nlen > hlen then false
      else if String.sub hay i nlen = needle then true
      else loop (i + 1)
    in
    loop 0
  in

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
        (has_sub joined "(deny network*)" && has_sub joined "/tmp/ws")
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
  check "compare_baseline_candidate detects Improved (base fail -> cand pass)"
    (match
       compare_baseline_candidate ~baseline_cwd:base_dir
         ~candidate_cwd:cand_dir ~profile:p_check ()
     with
    | Ok cmp ->
        cmp.same_scope && cmp.verdict = Improved
        && cmp.baseline.decision.status = Blocked
        && cmp.candidate.decision.status = Satisfied
    | Error _ -> false);

  check "compare_baseline_candidate detects Regressed (base pass -> cand fail)"
    (match
       compare_baseline_candidate ~baseline_cwd:cand_dir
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
      check "p5 worktree publish applies diff cleanly to base repo"
        (match Worktree.publish lease with
        | Ok pr ->
            pr.applied && pr.files_changed >= 1
            && Sys.file_exists (Filename.concat repo_dir "new_file.ml")
        | Error _ -> false);
      (* Planted negative: conflicting base repo edit blocks publish preflight *)
      write_f (Filename.concat repo_dir "main.ml") "let x = 999 (* conflict *)\n";
      write_f (Filename.concat wt_dir "main.ml") "let x = 777\n";
      check "p5 worktree publish rejects conflicting base repo preflight"
        (Result.is_error (Worktree.publish lease));
      ignore (Worktree.remove lease));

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
  let has_sub hay needle =
    let hlen = String.length hay in
    let nlen = String.length needle in
    let rec loop i =
      if i + nlen > hlen then false
      else if String.sub hay i nlen = needle then true
      else loop (i + 1)
    in
    loop 0
  in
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
           | Providers.Usage { input_tokens = 120; output_tokens = 30; cache_read_tokens = 80; _ } ->
               true
           | _ -> false)
         gevs
    &&
    match g_calls with
    | [ tc ] -> tc.name = "read_file" && has_sub tc.arguments_json "README.md"
    | _ -> false);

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
       (Array.to_list (Request_builder.build_headers azure_route)));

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
  let bad_toml =
    Request_builder.render_user_config_toml ~name:"bad"
      ~dialect:"openai_responses" ~base_url:"https://api.openai.com/v1"
      ~model:"gpt-5" ~credential_ref:"sk-proj-RAWSECRET"
  in
  check "save_user_route_file refuses raw secret with zero file writes"
    (Result.is_error
       (Laccolith_host.Config_trust.save_user_route_file ~path:cfg_path bad_toml)
    && not (Sys.file_exists cfg_path));

  let good_toml =
    Request_builder.render_user_config_toml ~name:"gemini"
      ~dialect:"google_gemini"
      ~base_url:"https://generativelanguage.googleapis.com/v1beta"
      ~model:"gemini-2.5-pro" ~credential_ref:"env:GEMINI_API_KEY"
  in
  check "save_user_route_file writes valid config and remove deletes it"
    (Result.is_ok
       (Laccolith_host.Config_trust.save_user_route_file ~path:cfg_path good_toml)
    && Sys.file_exists cfg_path
    && Laccolith_host.Config_trust.remove_user_route_file ~path:cfg_path ()
       = Ok true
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
    Types.Capability.Host_mint.issue_edit_lease ~workspace:ctx.workspace_id
      ~path:(Types.Capability.read_path r.cap)
      ~basis:(Types.Capability.read_digest r.cap)
      ~run:(Types.Id.run "r-tx") ~generation:ctx.generation
  in

  (* Positive: 2-file atomic commit *)
  let la = mint_lease "a.ml" in
  let lb = mint_lease "b.ml" in
  let tx_ok =
    edit_files_transaction ctx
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
    edit_files_transaction ctx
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
  check "tx duplicate target path rejected"
    (match
       edit_files_transaction ctx
         [
           {
             lease = la2;
             patch =
               Search_replace
                 { old_text = "a = 2"; new_text = "a = 3"; expected_occurrences = 1 };
           };
           {
             lease = la2;
             patch =
               Search_replace
                 { old_text = "a = 2"; new_text = "a = 4"; expected_occurrences = 1 };
           };
         ]
     with
    | Error (Duplicate_target_path "a.ml") -> true
    | _ -> false);

  (* Planted negative: mid-commit fault on file #2 rolls back file #1 to exact CAS preimage *)
  let la3 = mint_lease "a.ml" in
  let lb3 = mint_lease "b.ml" in
  let tx_rb =
    edit_files_transaction ~inject_fail_at_index:1 ctx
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

let () =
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
