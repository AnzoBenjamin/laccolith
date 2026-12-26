let version = "0.1.0-dev"

let print_capabilities_json (c : Laccolith_sys.capabilities) =
  Printf.printf
    {|{"version":"%s","sys_abi_version":%d,"has_openat_nofollow":%b,"has_pty":%b,"has_vt_mouse":%b,"is_tty":%b,"term_cols":%d,"term_rows":%d}|}
    version c.abi_version c.has_openat_nofollow c.has_pty c.has_vt_mouse
    c.is_tty c.term_cols c.term_rows;
  print_newline ()

let print_doctor (c : Laccolith_sys.capabilities) =
  let mark b = if b then "✓" else "✗" in
  let route = Laccolith_provider.Request_builder.resolve_default_route () in
  Printf.printf "◆ laccolith %s (OCaml 5 + Zig laccolith-sys ABI v%d)\n"
    version c.abi_version;
  Printf.printf "  %s POSIX openat/O_NOFOLLOW write fence\n"
    (mark c.has_openat_nofollow);
  Printf.printf "  %s PTY & process-group supervision\n" (mark c.has_pty);
  Printf.printf "  %s VT cell buffer & SGR mouse\n" (mark c.has_vt_mouse);
  Printf.printf "  · terminal: %s (%dx%d)\n"
    (if c.is_tty then "tty" else "non-tty")
    c.term_cols c.term_rows;
  Printf.printf "  · route: %s\n"
    (Laccolith_provider.Request_builder.redacted_summary route);
  Printf.printf "  · workspace: %s\n" (Sys.getcwd ())

let run_provider_show () =
  let route = Laccolith_provider.Request_builder.resolve_default_route () in
  Printf.printf "◆ effective BYOK provider configuration (redacted)\n  %s\n"
    (Laccolith_provider.Request_builder.redacted_summary route)

let run_provider_models () =
  let route = Laccolith_provider.Request_builder.resolve_default_route () in
  match Laccolith_provider.Request_builder.fetch_models route with
  | Error msg ->
      Printf.eprintf "✗ model discovery failed (%s): %s\n" route.name msg;
      exit 1
  | Ok [] ->
      Printf.printf "◆ %s (%s): 0 models returned\n" route.name route.base_url
  | Ok ids ->
      Printf.printf "◆ %s models (%d):\n" route.name (List.length ids);
      List.iter (fun id -> Printf.printf "  · %s\n" id) ids

let resolve_effective_model
    (route : Laccolith_provider.Request_builder.resolved_route) =
  if route.model <> "auto" then route
  else
    match Laccolith_provider.Request_builder.fetch_models route with
    | Ok (first :: _) -> { route with model = first }
    | _ -> route

let open_host_ctx ~session_id =
  let open Laccolith_core in
  let workspace_root = Sys.getcwd () in
  let state_dir = Filename.concat workspace_root ".laccolith" in
  let db_path =
    try
      if not (Sys.file_exists state_dir) then Unix.mkdir state_dir 0o700;
      Filename.concat state_dir "journal.db"
    with _ ->
      Printf.sprintf "/tmp/laccolith-journal-%d.db" (Unix.getpid ())
  in
  let store = Laccolith_store.open_store ~db_path in
  Laccolith_store.create_session store ~session_id ~workspace_root;
  let ws_handle =
    match Laccolith_sys.open_workspace workspace_root with
    | Ok h -> h
    | Error e ->
        Laccolith_store.close_store store;
        failwith ("open_workspace failed: " ^ Laccolith_sys.error_to_string e)
  in
  let ctx : Laccolith_host.Workspace_tools.host_ctx =
    {
      workspace_id = Types.Id.workspace (Filename.basename workspace_root);
      workspace_root;
      ws_handle;
      store;
      session_id;
      generation = 0;
    }
  in
  let cleanup () = Laccolith_store.close_store store in
  (ctx, cleanup)

let run_verify ~argv_list ~json =
  let open Laccolith_core in
  let argv =
    match argv_list with
    | [] -> [| "dune"; "runtest" |]
    | xs -> Array.of_list xs
  in
  let engine = argv.(0) in
  let profile : Laccolith_verify.profile =
    {
      name = String.concat " " (Array.to_list argv);
      engine;
      argv;
      timeout_ms = 60000;
      level = Evidence.Verified;
    }
  in
  let digest = Types.Content_digest.of_string (Sys.getcwd ()) in
  match
    Laccolith_verify.run_profile ~cwd:(Sys.getcwd ()) ~postimage_digest:digest
      ~profile
  with
  | Error e ->
      Printf.eprintf "verify error: %s\n" (Laccolith_sys.error_to_string e);
      exit 1
  | Ok res ->
      let status_str = Evidence.status_to_string res.decision.status in
      let level_str = Evidence.level_to_string res.decision.achieved_level in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_decision","status":"%s","achieved_level":"%s","exit_code":%d,"timed_out":%b,"cleanup_observed":%b,"receipt_id":"%s"}|}
          status_str level_str res.exit_code res.timed_out
          res.receipt.cleanup_observed
          (Types.Id.to_string res.receipt.id);
        print_newline ())
      else (
        let glyph =
          match res.decision.status with
          | Satisfied -> "✓"
          | Incomplete -> "!"
          | Unavailable -> "△"
          | Uncertain -> "?"
          | _ -> "✗"
        in
        Printf.printf "[%s %s] %s (exit=%d · cleanup=%b · receipt=%s)\n"
          glyph status_str profile.name res.exit_code
          res.receipt.cleanup_observed
          (Types.Id.to_string res.receipt.id));
      (match res.decision.status with
      | Satisfied -> exit 0
      | Uncertain -> exit 6
      | _ -> exit 4)

let default_prefix : Laccolith_agents.Context_compiler.session_prefix =
  {
    system_prompt =
      "You are Laccolith, an evidence-first local coding assistant. Use the \
       provided workspace tools (read_file, glob, grep, outline, edit_file, \
       run_command) to inspect files before answering or editing. Never claim \
       a check passed without running it.";
    role_name = "implementer";
    tool_schemas = [];
    trusted_instructions = [];
  }

let run_headless ~prompt ~json =
  let open Laccolith_core in
  let open Laccolith_agents in
  let open Laccolith_provider in
  let open Laccolith_host in
  let route =
    Request_builder.resolve_default_route () |> resolve_effective_model
  in
  let s0 = State_machine.init ~run_id:(Types.Id.run "headless-1") in
  let _s1, cmds = State_machine.step s0 (User_prompt prompt) in
  let transcript = ref [ Context_compiler.User_msg prompt ] in
  let initial_compiled =
    Context_compiler.compile ~prefix:default_prefix ~transcript:!transcript
      ~suffix:
        {
          dirty_paths = [];
          index_freshness = "baseline";
          evidence_note = None;
        }
      ~token_budget:128000
  in
  if json then (
    Printf.printf
      {|{"schema_version":1,"event":"turn_started","route":"%s","model":"%s","prefix_digest":"%s","estimated_tokens":%d,"commands":%d}|}
      route.name route.model
      (Types.Content_digest.to_hex initial_compiled.prefix_digest)
      initial_compiled.estimated_tokens (List.length cmds);
    print_newline ());

  match route.api_key with
  | None ->
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"turn_completed","status":"unconfigured","evidence_level":"unverified","exit_code":0}|};
        print_newline ())
      else
        Printf.printf
          "◆ laccolith headless · prefix=%s · est_tokens=%d · route=unconfigured\n  hint: set COMMANDCODE_API_KEY, ANTHROPIC_API_KEY, or OPENAI_API_KEY\n  queued prompt: %s\n"
          (String.sub
             (Types.Content_digest.to_hex initial_compiled.prefix_digest)
             0 12)
          initial_compiled.estimated_tokens prompt
  | Some _ ->
      let session_id = Printf.sprintf "headless-%d" (Unix.getpid ()) in
      let ctx, cleanup_ctx = open_host_ctx ~session_id in
      Fun.protect ~finally:cleanup_ctx (fun () ->
          let uncertain = ref false in
          let failed = ref false in
          let approval_blocked = ref false in
          let rec step_loop step_n =
            if step_n >= 8 || !failed || !uncertain || !approval_blocked then ()
            else
              let compiled =
                Context_compiler.compile ~prefix:default_prefix
                  ~transcript:!transcript
                  ~suffix:
                    {
                      dirty_paths = [];
                      index_freshness =
                        Printf.sprintf "gen-%d" ctx.generation;
                      evidence_note = None;
                    }
                  ~token_budget:128000
              in
              let body =
                Request_builder.build_request_body ~include_tools:true route
                  ~compiled
              in
              let headers = Request_builder.build_headers route in
              let step_events = ref [] in
              let step_text = Buffer.create 256 in
              let http_res =
                Providers.stream_live ~dialect:route.dialect ~url:route.url
                  ~headers ~body ~timeout_ms:60000 ~on_event:(fun ev ->
                    step_events := ev :: !step_events;
                    (match ev with
                    | Text_delta d ->
                        Buffer.add_string step_text d;
                        if json then (
                          Printf.printf
                            {|{"schema_version":1,"event":"text_delta","delta":"%s"}|}
                            (Request_builder.json_escape d);
                          print_newline ())
                        else (
                          print_string d;
                          flush stdout)
                    | Usage u ->
                        if json then (
                          Printf.printf
                            {|{"schema_version":1,"event":"usage","input_tokens":%d,"output_tokens":%d,"cache_read_tokens":%d,"cache_write_tokens":%d}|}
                            u.input_tokens u.output_tokens u.cache_read_tokens
                            u.cache_write_tokens;
                          print_newline ())
                    | Provider_error msg ->
                        failed := true;
                        if json then (
                          Printf.printf
                            {|{"schema_version":1,"event":"provider_error","message":"%s"}|}
                            (Request_builder.json_escape msg);
                          print_newline ())
                        else Printf.eprintf "\nprovider error: %s\n" msg
                    | Uncertain_disconnect msg ->
                        uncertain := true;
                        if json then (
                          Printf.printf
                            {|{"schema_version":1,"event":"uncertain_disconnect","reason":"%s"}|}
                            (Request_builder.json_escape msg);
                          print_newline ())
                        else Printf.eprintf "\nuncertain disconnect: %s\n" msg
                    | _ -> ());
                    true)
              in
              if http_res.curl_code <> 0 || http_res.http_status >= 400 then (
                failed := true;
                if not json then
                  Printf.eprintf "\nhttp=%d curl=%d: %s\n" http_res.http_status
                    http_res.curl_code http_res.error_message);
              let text_out = Buffer.contents step_text in
              if text_out <> "" then
                transcript :=
                  !transcript @ [ Context_compiler.Assistant_msg text_out ];
              let tool_calls =
                Providers.assemble_tool_calls (List.rev !step_events)
              in
              if tool_calls = [] || !failed || !uncertain then ()
              else (
                List.iter
                  (fun (tc : Providers.assembled_tool_call) ->
                    if not !approval_blocked then
                      match Tool_dispatch.classify_risk tc.name with
                      | Read_only ->
                          let out =
                            Tool_dispatch.execute ctx ~allow_rules:[]
                              ~name:tc.name ~arguments_json:tc.arguments_json
                          in
                          if json then (
                            Printf.printf
                              {|{"schema_version":1,"event":"tool_executed","tool":"%s","ok":%b,"summary":"%s"}|}
                              (Request_builder.json_escape tc.name)
                              out.ok
                              (Request_builder.json_escape out.summary);
                            print_newline ())
                          else
                            Printf.eprintf "\n  · %s\n%!" out.summary;
                          transcript :=
                            !transcript
                            @ [
                                Context_compiler.Tool_exchange
                                  {
                                    call_id = Types.Id.call tc.call_id;
                                    tool_name = tc.name;
                                    arguments = tc.arguments_json;
                                    result = out.output_for_model;
                                  };
                              ]
                      | Write_workspace | Process_exec ->
                          approval_blocked := true;
                          let title, _ =
                            Tool_dispatch.preview_for_approval ~name:tc.name
                              ~arguments_json:tc.arguments_json
                          in
                          if json then (
                            Printf.printf
                              {|{"schema_version":1,"event":"approval_required","tool":"%s","title":"%s","exit_code":3}|}
                              (Request_builder.json_escape tc.name)
                              (Request_builder.json_escape title);
                            print_newline ())
                          else
                            Printf.eprintf
                              "\napproval required in headless mode: %s (exit 3)\n"
                              title)
                  tool_calls;
                if not !approval_blocked then step_loop (step_n + 1))
          in
          step_loop 0;
          if not json then print_newline ();
          if !approval_blocked then exit 3
          else if !uncertain then exit 6
          else if !failed then exit 1
          else if json then (
            Printf.printf
              {|{"schema_version":1,"event":"turn_completed","evidence_level":"unverified","exit_code":0}|};
            print_newline ()))

let run_tui (caps : Laccolith_sys.capabilities) =
  match Laccolith_sys.Term.enter_raw () with
  | Error e ->
      Printf.eprintf "laccolith tui unavailable: %s (requires interactive TTY)\n"
        (Laccolith_sys.error_to_string e);
      exit 2
  | Ok () ->
      let session_id = Printf.sprintf "tui-%d" (Unix.getpid ()) in
      let ctx, cleanup_ctx = open_host_ctx ~session_id in
      let cleanup () =
        cleanup_ctx ();
        ignore (Laccolith_sys.Term.leave_raw ())
      in
      Fun.protect ~finally:cleanup (fun () ->
          let open Laccolith_tui in
          let open Laccolith_agents in
          let open Laccolith_provider in
          let open Laccolith_host in
          let base_route =
            Request_builder.resolve_default_route () |> resolve_effective_model
          in
          let m0 =
            {
              (Tui_model.create ~cols:caps.term_cols ~rows:caps.term_rows
                 ~workspace_label:(Filename.basename ctx.workspace_root)
                 ~model_label:base_route.model)
              with
              cards = [];
              evidence = None;
            }
          in
          let transcript = ref [] in
          let allow_rules = ref ([] : Laccolith_core.Shell_policy.allow_rule list) in
          let last_edited_path = ref (None : string option) in
          let card_seq = ref 0 in
          let next_card_id () =
            incr card_seq;
            Printf.sprintf "tool-%d" !card_seq
          in
          let file_uri_of_rel = function
            | None -> None
            | Some rel ->
                Some ("file://" ^ Filename.concat ctx.workspace_root rel)
          in
          let wait_for_approval (m : Tui_model.model) =
            let rec modal_loop cur =
              let rendered, frame = Tui_model.render cur in
              ignore (Laccolith_sys.Term.write_sync frame);
              if rendered.quit_requested then
                (rendered, Tui_model.Decision_deny "user quit")
              else
                match rendered.approval_decision with
                | Some dec ->
                    ({ rendered with approval_decision = None }, dec)
                | None ->
                    let raw = Laccolith_sys.Term.read_input ~timeout_ms:50 in
                    if raw = "" then modal_loop rendered
                    else
                      let evs = Input_parser.parse_bytes raw in
                      let next =
                        List.fold_left Tui_model.handle_event rendered evs
                      in
                      modal_loop next
            in
            modal_loop m
          in
          let run_agent_turn (m : Tui_model.model) prompt =
            let route = { base_route with model = m.model_label } in
            match route.api_key with
            | None ->
                {
                  m with
                  pending_prompt = None;
                  streaming_reply = None;
                  status_flash =
                    Some
                      "No API key configured (set COMMANDCODE_API_KEY / ANTHROPIC_API_KEY / OPENAI_API_KEY)";
                }
            | Some _ ->
                transcript := !transcript @ [ Context_compiler.User_msg prompt ];
                let rec step_loop cur_m step_n =
                  if step_n >= 8 || cur_m.Tui_model.quit_requested then
                    {
                      cur_m with
                      pending_prompt = None;
                      streaming_reply = None;
                    }
                  else
                    let compiled =
                      Context_compiler.compile ~prefix:default_prefix
                        ~transcript:!transcript
                        ~suffix:
                          {
                            dirty_paths = [];
                            index_freshness =
                              Printf.sprintf "gen-%d" ctx.generation;
                            evidence_note = None;
                          }
                        ~token_budget:128000
                    in
                    let body =
                      Request_builder.build_request_body ~include_tools:true
                        route ~compiled
                    in
                    let headers = Request_builder.build_headers route in
                    let acc_buf = Buffer.create 512 in
                    let step_events = ref [] in
                    let live_m = ref { cur_m with streaming_reply = Some "" } in
                    let err_msg = ref None in
                    let http_res =
                      Providers.stream_live ~dialect:route.dialect ~url:route.url
                        ~headers ~body ~timeout_ms:60000 ~on_event:(fun ev ->
                          step_events := ev :: !step_events;
                          (match ev with
                          | Text_delta d ->
                              Buffer.add_string acc_buf d;
                              let m_up, frame =
                                Tui_model.render
                                  {
                                    !live_m with
                                    streaming_reply =
                                      Some (Buffer.contents acc_buf);
                                    auto_scroll = true;
                                  }
                              in
                              live_m := m_up;
                              ignore (Laccolith_sys.Term.write_sync frame)
                          | Usage u ->
                              let total_k =
                                max 1
                                  ((u.input_tokens + u.output_tokens) / 1000)
                              in
                              let cache_pct =
                                if u.input_tokens > 0 then
                                  u.cache_read_tokens * 100 / u.input_tokens
                                else !live_m.cache_hit_pct
                              in
                              live_m :=
                                {
                                  !live_m with
                                  ctx_used_k = total_k;
                                  cache_hit_pct = cache_pct;
                                }
                          | Provider_error msg ->
                              err_msg := Some ("Provider error: " ^ msg)
                          | Uncertain_disconnect msg ->
                              err_msg := Some ("Uncertain disconnect: " ^ msg)
                          | _ -> ());
                          true)
                    in
                    let reply_text = Buffer.contents acc_buf in
                    if reply_text <> "" then
                      transcript :=
                        !transcript
                        @ [ Context_compiler.Assistant_msg reply_text ];
                    let next_msgs =
                      if reply_text = "" then !live_m.messages
                      else
                        !live_m.messages
                        @ [ Tui_model.Chat_assistant reply_text ]
                    in
                    let m_after_stream =
                      {
                        !live_m with
                        messages = next_msgs;
                        streaming_reply = None;
                        auto_scroll = true;
                      }
                    in
                    let has_err =
                      Option.is_some !err_msg || http_res.curl_code <> 0
                      || http_res.http_status >= 400
                    in
                    let tool_calls =
                      Providers.assemble_tool_calls (List.rev !step_events)
                    in
                    if has_err || tool_calls = [] then
                      let flash =
                        match !err_msg with
                        | Some e -> Some e
                        | None when http_res.curl_code <> 0 ->
                            Some ("Transport error: " ^ http_res.error_message)
                        | None when http_res.http_status >= 400 ->
                            Some (Printf.sprintf "HTTP %d" http_res.http_status)
                        | None -> Some ("Completed via " ^ route.name)
                      in
                      {
                        m_after_stream with
                        pending_prompt = None;
                        status_flash = flash;
                      }
                    else
                      let m_after_tools =
                        List.fold_left
                          (fun acc_m (tc : Providers.assembled_tool_call) ->
                            if acc_m.Tui_model.quit_requested then acc_m
                            else
                              let run_tool ~explicitly_approved =
                                let out =
                                  Tool_dispatch.execute ~explicitly_approved ctx
                                    ~allow_rules:!allow_rules ~name:tc.name
                                    ~arguments_json:tc.arguments_json
                                in
                                if tc.name = "edit_file" && out.ok then
                                  last_edited_path := out.target_rel_path;
                                transcript :=
                                  !transcript
                                  @ [
                                      Context_compiler.Tool_exchange
                                        {
                                          call_id =
                                            Laccolith_core.Types.Id.call
                                              tc.call_id;
                                          tool_name = tc.name;
                                          arguments = tc.arguments_json;
                                          result = out.output_for_model;
                                        };
                                    ];
                                let card : Tui_model.tool_card =
                                  {
                                    id = next_card_id ();
                                    kind = out.card_kind;
                                    summary = out.summary;
                                    detail = out.detail;
                                    file_uri =
                                      file_uri_of_rel out.target_rel_path;
                                    expanded = false;
                                  }
                                in
                                let m_up, frame =
                                  Tui_model.render
                                    {
                                      acc_m with
                                      cards = acc_m.cards @ [ card ];
                                      auto_scroll = true;
                                      status_flash =
                                        Some ("Tool: " ^ out.summary);
                                    }
                                in
                                ignore (Laccolith_sys.Term.write_sync frame);
                                m_up
                              in
                              match Tool_dispatch.classify_risk tc.name with
                              | Read_only ->
                                  run_tool ~explicitly_approved:false
                              | Write_workspace | Process_exec ->
                                  let title, preview_lines =
                                    Tool_dispatch.preview_for_approval
                                      ~name:tc.name
                                      ~arguments_json:tc.arguments_json
                                  in
                                  let m_prompt =
                                    {
                                      acc_m with
                                      approval =
                                        Some
                                          {
                                            call_id = tc.call_id;
                                            title;
                                            preview_lines;
                                            denying_with_feedback = false;
                                            feedback_buf = "";
                                          };
                                      approval_decision = None;
                                      auto_scroll = true;
                                    }
                                  in
                                  let m_decided, dec =
                                    wait_for_approval m_prompt
                                  in
                                  (match dec with
                                  | Decision_allow ->
                                      let m_r =
                                        { m_decided with approval = None }
                                      in
                                      ignore m_r;
                                      run_tool ~explicitly_approved:true
                                  | Decision_always ->
                                      (match
                                         Tool_dispatch.suggested_allow_rule
                                           ~name:tc.name
                                           ~arguments_json:tc.arguments_json
                                       with
                                      | Some rule ->
                                          allow_rules := rule :: !allow_rules
                                      | None -> ());
                                      run_tool ~explicitly_approved:true
                                  | Decision_deny reason ->
                                      let msg =
                                        if String.trim reason = "" then
                                          "User denied tool execution."
                                        else
                                          "User denied tool execution with feedback: "
                                          ^ reason
                                      in
                                      transcript :=
                                        !transcript
                                        @ [
                                            Context_compiler.Tool_exchange
                                              {
                                                call_id =
                                                  Laccolith_core.Types.Id.call
                                                    tc.call_id;
                                                tool_name = tc.name;
                                                arguments = tc.arguments_json;
                                                result = msg;
                                              };
                                          ];
                                      let card : Tui_model.tool_card =
                                        {
                                          id = next_card_id ();
                                          kind =
                                            (if tc.name = "edit_file" then `Edit
                                             else `Shell);
                                          summary = title ^ " (denied)";
                                          detail = "  " ^ msg;
                                          file_uri = None;
                                          expanded = false;
                                        }
                                      in
                                      {
                                        m_decided with
                                        cards = m_decided.cards @ [ card ];
                                        status_flash = Some msg;
                                      }))
                          m_after_stream tool_calls
                      in
                      step_loop m_after_tools (step_n + 1)
                in
                step_loop m 0
          in
          let handle_pending_action (m : Tui_model.model) = function
            | Tui_model.Action_open_models -> (
                match Request_builder.fetch_models base_route with
                | Ok ids ->
                    {
                      m with
                      pending_action = None;
                      available_models = ids;
                      models_picker_open = true;
                      models_selected = 0;
                      status_flash =
                        Some
                          (Printf.sprintf "Loaded %d models from %s"
                             (List.length ids) base_route.name);
                    }
                | Error msg ->
                    {
                      m with
                      pending_action = None;
                      models_picker_open = false;
                      status_flash = Some ("Model fetch failed: " ^ msg);
                    })
            | Tui_model.Action_undo -> (
                match !last_edited_path with
                | None ->
                    {
                      m with
                      pending_action = None;
                      status_flash = Some "Nothing to undo in this session";
                    }
                | Some rel -> (
                    match Workspace_tools.undo_last_edit ctx ~rel_path:rel with
                    | Ok digest ->
                        let hex =
                          String.sub
                            (Laccolith_core.Types.Content_digest.to_hex digest)
                            0 10
                        in
                        let card : Tui_model.tool_card =
                          {
                            id = next_card_id ();
                            kind = `Edit;
                            summary = Printf.sprintf "undo %s (restored %s)" rel hex;
                            detail = "  CAS preimage restored cleanly";
                            file_uri = file_uri_of_rel (Some rel);
                            expanded = false;
                          }
                        in
                        {
                          m with
                          pending_action = None;
                          cards = m.cards @ [ card ];
                          status_flash = Some ("Restored " ^ rel);
                        }
                    | Error _ ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some ("Undo failed or conflict on " ^ rel);
                        }))
            | Tui_model.Action_verify -> (
                let open Laccolith_core in
                let profile : Laccolith_verify.profile =
                  {
                    name = "dune runtest";
                    engine = "dune";
                    argv = [| "dune"; "runtest" |];
                    timeout_ms = 60000;
                    level = Evidence.Verified;
                  }
                in
                let digest =
                  Types.Content_digest.of_string ctx.workspace_root
                in
                match
                  Laccolith_verify.run_profile ~cwd:ctx.workspace_root
                    ~postimage_digest:digest ~profile
                with
                | Ok res ->
                    let status =
                      match res.decision.status with
                      | Satisfied -> `Verified
                      | Incomplete -> `Incomplete
                      | Uncertain -> `Uncertain
                      | _ -> `Stale
                    in
                    let badge : Tui_model.evidence_badge =
                      {
                        status;
                        label =
                          Printf.sprintf "%s · %s (exit=%d)"
                            (Evidence.status_to_string res.decision.status)
                            profile.name res.exit_code;
                        receipt_detail =
                          Printf.sprintf
                            "  engine=%s · cleanup=%b · receipt=%s"
                            profile.engine res.receipt.cleanup_observed
                            (Types.Id.to_string res.receipt.id);
                        expanded = false;
                      }
                    in
                    {
                      m with
                      pending_action = None;
                      evidence = Some badge;
                      status_flash = Some ("Verify: " ^ badge.label);
                    }
                | Error e ->
                    {
                      m with
                      pending_action = None;
                      status_flash =
                        Some ("Verify error: " ^ Laccolith_sys.error_to_string e);
                    })
          in
          let rec loop m =
            let m_rendered, frame = Tui_model.render m in
            ignore (Laccolith_sys.Term.write_sync frame);
            if m_rendered.quit_requested then ()
            else
              match m_rendered.pending_action with
              | Some act -> loop (handle_pending_action m_rendered act)
              | None -> (
                  match m_rendered.pending_prompt with
                  | Some prompt -> loop (run_agent_turn m_rendered prompt)
                  | None ->
                      let raw = Laccolith_sys.Term.read_input ~timeout_ms:50 in
                      if raw = "" then loop m_rendered
                      else
                        let evs = Input_parser.parse_bytes raw in
                        let m_next =
                          List.fold_left Tui_model.handle_event m_rendered evs
                        in
                        loop m_next)
          in
          loop m0)

let () =
  let args = Array.to_list Sys.argv |> List.tl in
  let caps = Laccolith_sys.capabilities () in
  match args with
  | [ "--version" ] | [ "-V" ] ->
      Printf.printf "laccolith %s (sys-abi %d)\n" version caps.abi_version
  | [ "--capabilities"; "--json" ] | [ "--json"; "--capabilities" ] ->
      print_capabilities_json caps
  | [ "--capabilities" ] | [ "doctor" ] | [] -> print_doctor caps
  | [ "provider"; "show" ] -> run_provider_show ()
  | [ "provider"; "models" ] -> run_provider_models ()
  | "verify" :: "--json" :: rest -> run_verify ~argv_list:rest ~json:true
  | "verify" :: rest -> run_verify ~argv_list:rest ~json:false
  | [ "tui" ] -> run_tui caps
  | [ "-p"; prompt ] -> run_headless ~prompt ~json:false
  | [ "-p"; prompt; "--json" ] | [ "--json"; "-p"; prompt ] ->
      run_headless ~prompt ~json:true
  | _ ->
      prerr_endline
        "usage: laccolith [tui | doctor | provider show | provider models | verify [--json] [cmd...] | -p <prompt> [--json] | --version | --capabilities [--json]]";
      exit 2
