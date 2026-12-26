let version = "0.1.0-dev"

let print_capabilities_json (c : Laccolith_sys.capabilities) =
  Printf.printf
    {|{"version":"%s","sys_abi_version":%d,"has_openat_nofollow":%b,"has_pty":%b,"has_vt_mouse":%b,"is_tty":%b,"term_cols":%d,"term_rows":%d}|}
    version c.abi_version c.has_openat_nofollow c.has_pty c.has_vt_mouse
    c.is_tty c.term_cols c.term_rows;
  print_newline ()

let resolve_route_with_config ~workspace_root =
  let open Laccolith_host in
  let open Laccolith_provider in
  let base =
    match Config_trust.load_user_route_file () with
    | Ok (Some ur) ->
        Request_builder.route_of_user_config ~name:ur.name ~dialect:ur.dialect
          ~base_url:ur.base_url ~model:ur.model
          ~credential_ref:ur.credential_ref
    | Ok None -> Request_builder.resolve_default_route ()
    | Error e ->
        Printf.eprintf "warning: user config rejected (%s); falling back to env\n%!"
          (Config_trust.error_to_string e);
        Request_builder.resolve_default_route ()
  in
  let project_status =
    match
      Config_trust.load_project_config_file ~workspace_root
        ~pinned_trusted_digests:[]
    with
    | Ok None -> "none"
    | Ok (Some cfg) ->
        Printf.sprintf "trusted-safe (verify=%s)"
          (Option.value ~default:"default" cfg.verify_profile)
    | Error e -> "blocked: " ^ Config_trust.error_to_string e
  in
  (base, project_status)

let build_session_prefix ~workspace_root :
    Laccolith_agents.Context_compiler.session_prefix * string list =
  let discovered =
    Laccolith_host.Config_trust.discover_instructions ~workspace_root
  in
  let files = List.map fst discovered in
  let instrs =
    List.map
      (fun (rel, body) -> Printf.sprintf "--- %s ---\n%s" rel body)
      discovered
  in
  ( {
      system_prompt =
        "You are Laccolith, an evidence-first local coding assistant. Use the \
         provided workspace tools (read_file, list_dir, glob, grep, outline, \
         edit_file, create_file, delete_file, move_file, run_command) to \
         inspect files before answering or editing. Never claim a check passed \
         without running it.";
      role_name = "implementer";
      tool_schemas = [];
      trusted_instructions = instrs;
    },
    files )

let print_doctor (c : Laccolith_sys.capabilities) =
  let mark b = if b then "✓" else "✗" in
  let cwd = Sys.getcwd () in
  let route, proj_status = resolve_route_with_config ~workspace_root:cwd in
  let _, instr_files = build_session_prefix ~workspace_root:cwd in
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
  Printf.printf "  · project config: %s\n" proj_status;
  Printf.printf "  · instructions: %s\n"
    (if instr_files = [] then "none" else String.concat ", " instr_files);
  Printf.printf "  · sandbox: %s\n"
    (Laccolith_verify.Sandbox.backend_to_string
       (Laccolith_verify.Sandbox.detect ()));
  Printf.printf "  · workspace: %s\n" cwd

let print_capability_report (route : Laccolith_provider.Request_builder.resolved_route) =
  let cap = Laccolith_provider.Request_builder.capabilities_of_route route in
  Printf.printf
    "  · capabilities: prompt_caching=%b tool_calling=%b remote_store_off=%b requires_auth=%b\n"
    cap.supports_prompt_caching cap.supports_tool_calling
    cap.supports_remote_store_off cap.requires_auth;
  List.iter
    (fun loss -> Printf.printf "  ! feature loss: %s\n" loss)
    cap.feature_losses

let run_provider_show () =
  let route, _ = resolve_route_with_config ~workspace_root:(Sys.getcwd ()) in
  Printf.printf "◆ effective BYOK provider configuration (redacted)\n  %s\n"
    (Laccolith_provider.Request_builder.redacted_summary route);
  print_capability_report route

let run_provider_presets () =
  Printf.printf "◆ available BYOK provider presets (%d):\n"
    (List.length Laccolith_provider.Request_builder.all_presets);
  List.iter
    (fun (p : Laccolith_provider.Request_builder.provider_preset) ->
      Printf.printf "  · %-16s dialect=%-24s cred=%-22s %s\n" p.preset_name
        p.dialect p.credential_ref p.description)
    Laccolith_provider.Request_builder.all_presets

let run_provider_probe ~allow_billable =
  let open Laccolith_provider in
  let route, _ = resolve_route_with_config ~workspace_root:(Sys.getcwd ()) in
  Printf.printf "◆ probing provider %s (%s)\n" route.name route.base_url;
  print_capability_report route;
  match Request_builder.fetch_models route with
  | Error msg ->
      Printf.eprintf "  ✗ metadata probe (GET /models) failed: %s\n" msg;
      exit 1
  | Ok ids ->
      Printf.printf "  ✓ metadata probe (non-billable): %d model(s) discovered\n"
        (List.length ids);
      if not allow_billable then
        Printf.printf
          "  · billable probe skipped (pass --allow-billable to send a minimal live completion)\n"
      else
        let eff_route =
          match (route.model, ids) with
          | "auto", first :: _ -> { route with model = first }
          | _ -> route
        in
        let compiled =
          Laccolith_agents.Context_compiler.compile
            ~prefix:
              {
                system_prompt = "Reply with OK.";
                role_name = "probe";
                tool_schemas = [];
                trusted_instructions = [];
              }
            ~transcript:[ User_msg "ping" ]
            ~suffix:
              {
                dirty_paths = [];
                index_freshness = "probe";
                evidence_note = None;
              }
            ~token_budget:4096
        in
        let body =
          Request_builder.build_request_body ~include_tools:false eff_route
            ~compiled
        in
        let headers = Request_builder.build_headers eff_route in
        let got_text = ref false in
        let err = ref None in
        let res =
          Providers.stream_live ~dialect:eff_route.dialect ~url:eff_route.url
            ~headers ~body ~timeout_ms:20000 ~on_event:(fun ev ->
              (match ev with
              | Text_delta s when s <> "" -> got_text := true
              | Provider_error m -> err := Some m
              | Uncertain_disconnect m -> err := Some ("uncertain: " ^ m)
              | _ -> ());
              true)
        in
        (match !err with
        | Some m ->
            Printf.eprintf "  ✗ billable probe failed: %s\n" m;
            exit 1
        | None when res.curl_code <> 0 || res.http_status >= 400 ->
            Printf.eprintf "  ✗ billable probe HTTP %d (curl=%d)\n"
              res.http_status res.curl_code;
            exit 1
        | None ->
            Printf.printf "  ✓ billable probe succeeded (model=%s, text=%b)\n"
              eff_route.model !got_text)

let run_init args =
  let open Laccolith_provider in
  let open Laccolith_host in
  let rec parse preset model output = function
    | "--provider" :: p :: rest -> parse (Some p) model output rest
    | "--model" :: m :: rest -> parse preset (Some m) output rest
    | "--output" :: o :: rest -> parse preset model (Some o) rest
    | [] -> (preset, model, output)
    | bad :: _ ->
        Printf.eprintf "unknown init flag: %s\n" bad;
        exit 2
  in
  let preset_opt, model_opt, output_opt = parse None None None args in
  let chosen_name =
    match preset_opt with
    | Some p -> p
    | None ->
        if Option.is_some (Sys.getenv_opt "COMMANDCODE_API_KEY") then "commandcode"
        else if Option.is_some (Sys.getenv_opt "ANTHROPIC_API_KEY") then "anthropic"
        else if Option.is_some (Sys.getenv_opt "OPENAI_API_KEY") then "openai"
        else if Option.is_some (Sys.getenv_opt "GEMINI_API_KEY") then "gemini"
        else if Option.is_some (Sys.getenv_opt "OPENROUTER_API_KEY") then "openrouter"
        else "commandcode"
  in
  match Request_builder.find_preset chosen_name with
  | None ->
      Printf.eprintf "unknown provider preset: %s (run `laccolith provider presets`)\n"
        chosen_name;
      exit 2
  | Some preset -> (
      let model = Option.value ~default:preset.default_model model_opt in
      let toml =
        Request_builder.render_user_config_toml ~name:preset.preset_name
          ~dialect:preset.dialect ~base_url:preset.base_url ~model
          ~credential_ref:preset.credential_ref
      in
      match Config_trust.save_user_route_file ?path:output_opt toml with
      | Error e ->
          Printf.eprintf "✗ init refused: %s\n" (Config_trust.error_to_string e);
          exit 1
      | Ok written_path ->
          let route =
            Request_builder.route_of_user_config ~name:preset.preset_name
              ~dialect:preset.dialect ~base_url:preset.base_url ~model
              ~credential_ref:preset.credential_ref
          in
          Printf.printf "◆ wrote user-global BYOK config (0600, no raw secrets): %s\n"
            written_path;
          Printf.printf "  %s\n" (Request_builder.redacted_summary route);
          print_capability_report route)

let run_provider_add name args =
  let open Laccolith_provider in
  let open Laccolith_host in
  let rec parse dialect base_url model cred output = function
    | "--dialect" :: d :: rest -> parse d base_url model cred output rest
    | "--base-url" :: u :: rest -> parse dialect u model cred output rest
    | "--model" :: m :: rest -> parse dialect base_url m cred output rest
    | "--credential-ref" :: c :: rest -> parse dialect base_url model c output rest
    | "--output" :: o :: rest -> parse dialect base_url model cred (Some o) rest
    | [] -> (dialect, base_url, model, cred, output)
    | bad :: _ ->
        Printf.eprintf "unknown provider add flag: %s\n" bad;
        exit 2
  in
  let dialect, base_url, model, cred, output_opt =
    parse "openai_chat_completions" "https://api.openai.com/v1" "auto"
      "env:OPENAI_API_KEY" None args
  in
  let toml =
    Request_builder.render_user_config_toml ~name ~dialect ~base_url ~model
      ~credential_ref:cred
  in
  match Config_trust.save_user_route_file ?path:output_opt toml with
  | Error e ->
      Printf.eprintf "✗ provider add rejected: %s\n"
        (Config_trust.error_to_string e);
      exit 1
  | Ok written_path ->
      let route =
        Request_builder.route_of_user_config ~name ~dialect ~base_url ~model
          ~credential_ref:cred
      in
      Printf.printf "◆ saved BYOK route %s → %s\n  %s\n" name written_path
        (Request_builder.redacted_summary route);
      print_capability_report route

let run_provider_remove args =
  let output_opt =
    match args with [ "--output"; p ] -> Some p | _ -> None
  in
  match Laccolith_host.Config_trust.remove_user_route_file ?path:output_opt () with
  | Ok true -> Printf.printf "◆ removed user BYOK config\n"
  | Ok false -> Printf.printf "◆ no user BYOK config file present\n"
  | Error msg ->
      Printf.eprintf "✗ remove failed: %s\n" msg;
      exit 1

let run_provider_models () =
  let route, _ = resolve_route_with_config ~workspace_root:(Sys.getcwd ()) in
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

let state_db_path ~workspace_root =
  let state_dir = Filename.concat workspace_root ".laccolith" in
  try
    if not (Sys.file_exists state_dir) then Unix.mkdir state_dir 0o700;
    Filename.concat state_dir "journal.db"
  with _ ->
    Printf.sprintf "/tmp/laccolith-journal-%d.db" (Unix.getpid ())

let open_host_ctx ~session_id =
  let open Laccolith_core in
  let workspace_root = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root in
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

let encode_tool_exchange_payload ~call_id ~tool_name ~arguments ~result =
  let esc = Laccolith_provider.Request_builder.json_escape in
  Printf.sprintf {|{"call_id":"%s","tool":"%s","args":"%s","result":"%s"}|}
    (esc call_id) (esc tool_name) (esc arguments) (esc result)

let reconstruct_from_journal (entries : Laccolith_store.journal_entry list) =
  let open Laccolith_agents in
  let open Laccolith_tui in
  let open Laccolith_core in
  let extract = Laccolith_host.Tool_dispatch.extract_json_string in
  let transcript = ref [] in
  let ui_msgs = ref [] in
  List.iter
    (fun (e : Laccolith_store.journal_entry) ->
      match e.kind with
      | "user_prompt" ->
          transcript := Context_compiler.User_msg e.payload :: !transcript;
          ui_msgs := Tui_model.Chat_user e.payload :: !ui_msgs
      | "assistant_reply" ->
          transcript := Context_compiler.Assistant_msg e.payload :: !transcript;
          ui_msgs := Tui_model.Chat_assistant e.payload :: !ui_msgs
      | "tool_exchange" ->
          let call_id =
            Option.value ~default:"call_replayed" (extract "call_id" e.payload)
          in
          let tool_name =
            Option.value ~default:"tool" (extract "tool" e.payload)
          in
          let arguments =
            Option.value ~default:"{}" (extract "args" e.payload)
          in
          let result =
            Option.value ~default:"" (extract "result" e.payload)
          in
          transcript :=
            Context_compiler.Tool_exchange
              {
                call_id = Types.Id.call call_id;
                tool_name;
                arguments;
                result;
              }
            :: !transcript
      | "rewind" ->
          (* Drop back to before the last User_msg *)
          let rec drop_last_turn = function
            | [] -> []
            | Context_compiler.User_msg _ :: rest -> rest
            | _ :: rest -> drop_last_turn rest
          in
          let rec drop_last_ui = function
            | [] -> []
            | Tui_model.Chat_user _ :: rest -> rest
            | _ :: rest -> drop_last_ui rest
          in
          transcript := drop_last_turn !transcript;
          ui_msgs := drop_last_ui !ui_msgs
      | _ -> ())
    entries;
  (List.rev !transcript, List.rev !ui_msgs)

let expand_at_mentions (ctx : Laccolith_host.Workspace_tools.host_ctx) prompt =
  let tokens = String.split_on_char ' ' prompt in
  let attached = ref [] in
  List.iter
    (fun tok ->
      let t = String.trim tok in
      if String.length t > 1 && t.[0] = '@' then
        let candidate =
          let raw = String.sub t 1 (String.length t - 1) in
          let len = String.length raw in
          if
            len > 0
            && (raw.[len - 1] = ',' || raw.[len - 1] = '.'
              || raw.[len - 1] = ';' || raw.[len - 1] = ':'
              || raw.[len - 1] = '?')
          then String.sub raw 0 (len - 1)
          else raw
        in
        match
          Laccolith_host.Workspace_tools.read_file ctx ~rel_path:candidate
            ~max_bytes:(64 * 1024)
        with
        | Ok r ->
            attached :=
              ( candidate,
                Printf.sprintf "\n\n--- @%s ---\n%s" candidate r.content )
              :: !attached
        | Error _ -> ())
    tokens;
  if !attached = [] then (prompt, [])
  else
    let ordered = List.rev !attached in
    let suffix = String.concat "" (List.map snd ordered) in
    (prompt ^ suffix, List.map fst ordered)

let run_sessions () =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      let sessions = Laccolith_store.list_sessions store in
      if sessions = [] then Printf.printf "◆ no recorded sessions in %s\n" db_path
      else (
        Printf.printf "◆ recorded sessions (%d):\n" (List.length sessions);
        List.iter
          (fun (s : Laccolith_store.session_summary) ->
            Printf.printf "  · %-22s  %s  [%s]  %s\n" s.session_id s.created_at
              s.status s.workspace_root)
          sessions))

let run_replay ~session_id_opt ~json =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      let sid =
        match session_id_opt with
        | Some s -> Some s
        | None -> Laccolith_store.latest_session_id store ~workspace_root:cwd
      in
      match sid with
      | None ->
          Printf.eprintf "no session found for workspace %s\n" cwd;
          exit 1
      | Some session_id ->
          let entries = Laccolith_store.read_journal store ~session_id in
          let transcript, _ = reconstruct_from_journal entries in
          if json then (
            List.iter
              (fun (e : Laccolith_store.journal_entry) ->
                Printf.printf
                  {|{"schema_version":1,"event":"replay_entry","seq":%d,"session_id":"%s","kind":"%s","created_at":"%s","payload":"%s"}|}
                  e.seq
                  (Laccolith_provider.Request_builder.json_escape e.session_id)
                  (Laccolith_provider.Request_builder.json_escape e.kind)
                  (Laccolith_provider.Request_builder.json_escape e.created_at)
                  (Laccolith_provider.Request_builder.json_escape e.payload);
                print_newline ())
              entries;
            Printf.printf
              {|{"schema_version":1,"event":"replay_completed","session_id":"%s","entries":%d,"transcript_items":%d}|}
              (Laccolith_provider.Request_builder.json_escape session_id)
              (List.length entries) (List.length transcript);
            print_newline ())
          else (
            Printf.printf
              "◆ replay session=%s (%d journal entries · %d transcript items · zero live effects)\n"
              session_id (List.length entries) (List.length transcript);
            List.iter
              (fun (e : Laccolith_store.journal_entry) ->
                let preview =
                  if String.length e.payload > 84 then
                    String.sub e.payload 0 84 ^ "…"
                  else e.payload
                in
                let clean =
                  String.map (function '\n' | '\r' -> ' ' | c -> c) preview
                in
                Printf.printf "  #%03d %-16s %s  %s\n" e.seq e.kind e.created_at
                  clean)
              entries))

let run_verify ~argv_list ~require_sandbox ~json =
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
  let cwd = Sys.getcwd () in
  let digest = Laccolith_verify.workspace_tree_digest ~root:cwd in
  match
    Laccolith_verify.run_profile ~require_sandbox ~cwd ~postimage_digest:digest
      ~profile ()
  with
  | Error e ->
      Printf.eprintf "verify error: %s\n" (Laccolith_sys.error_to_string e);
      exit 1
  | Ok res ->
      let status_str = Evidence.status_to_string res.decision.status in
      let level_str = Evidence.level_to_string res.decision.achieved_level in
      let sb_str = Option.value ~default:"none" res.sandbox_backend in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_decision","status":"%s","achieved_level":"%s","exit_code":%d,"timed_out":%b,"cleanup_observed":%b,"sandbox":"%s","postimage_digest":"%s","receipt_id":"%s"}|}
          status_str level_str res.exit_code res.timed_out
          res.receipt.cleanup_observed
          (Laccolith_provider.Request_builder.json_escape sb_str)
          (Types.Content_digest.to_hex digest)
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
        Printf.printf
          "[%s %s] %s (exit=%d · cleanup=%b · sandbox=%s · digest=%s · receipt=%s)\n"
          glyph status_str profile.name res.exit_code
          res.receipt.cleanup_observed sb_str
          (String.sub (Types.Content_digest.to_hex digest) 0 10)
          (Types.Id.to_string res.receipt.id));
      (match res.decision.status with
      | Satisfied -> exit 0
      | Uncertain -> exit 6
      | _ -> exit 4)

let run_verify_compare ~baseline_cwd ~candidate_cwd ~argv_list ~require_sandbox
    ~json =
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
  match
    Laccolith_verify.compare_baseline_candidate ~require_sandbox ~baseline_cwd
      ~candidate_cwd ~profile ()
  with
  | Error e ->
      Printf.eprintf "verify compare error: %s\n"
        (Laccolith_sys.error_to_string e);
      exit 1
  | Ok cmp ->
      let v_str = Laccolith_verify.comparison_verdict_to_string cmp.verdict in
      let b_str = Evidence.status_to_string cmp.baseline.decision.status in
      let c_str = Evidence.status_to_string cmp.candidate.decision.status in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_comparison","scope":"%s","same_scope":%b,"verdict":"%s","baseline_status":"%s","candidate_status":"%s","baseline_receipt":"%s","candidate_receipt":"%s"}|}
          (Laccolith_provider.Request_builder.json_escape cmp.scope)
          cmp.same_scope
          (Laccolith_provider.Request_builder.json_escape v_str)
          b_str c_str
          (Types.Id.to_string cmp.baseline.receipt.id)
          (Types.Id.to_string cmp.candidate.receipt.id);
        print_newline ())
      else
        Printf.printf
          "◆ verify compare [%s] scope=%s · same_scope=%b · baseline=%s · candidate=%s\n"
          v_str cmp.scope cmp.same_scope b_str c_str;
      (match cmp.verdict with
      | Improved | Preserved_pass -> exit 0
      | _ -> exit 4)

let read_all_stdin () =
  let buf = Buffer.create 1024 in
  (try
     while true do
       Buffer.add_string buf (input_line stdin);
       Buffer.add_char buf '\n'
     done
   with End_of_file -> ());
  String.trim (Buffer.contents buf)

let run_headless ~prompt ~json =
  let open Laccolith_core in
  let open Laccolith_agents in
  let open Laccolith_provider in
  let open Laccolith_host in
  let prompt = if prompt = "-" then read_all_stdin () else prompt in
  let cwd = Sys.getcwd () in
  let base_route, _ = resolve_route_with_config ~workspace_root:cwd in
  let route = resolve_effective_model base_route in
  let prefix, _ = build_session_prefix ~workspace_root:cwd in
  let s0 = State_machine.init ~run_id:(Types.Id.run "headless-1") in
  let _s1, cmds = State_machine.step s0 (User_prompt prompt) in
  let session_id = Printf.sprintf "headless-%d" (Unix.getpid ()) in
  let ctx, cleanup_ctx = open_host_ctx ~session_id in
  Fun.protect ~finally:cleanup_ctx (fun () ->
      let expanded_prompt, _ = expand_at_mentions ctx prompt in
      Laccolith_store.append_event ctx.store ~session_id ~kind:"user_prompt"
        ~payload:expanded_prompt;
      let transcript = ref [ Context_compiler.User_msg expanded_prompt ] in
      let initial_compiled =
        Context_compiler.compile ~prefix ~transcript:!transcript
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
          {|{"schema_version":1,"event":"turn_started","session_id":"%s","route":"%s","model":"%s","prefix_digest":"%s","estimated_tokens":%d,"commands":%d}|}
          session_id route.name route.model
          (Types.Content_digest.to_hex initial_compiled.prefix_digest)
          initial_compiled.estimated_tokens (List.length cmds);
        print_newline ());

      if not (Request_builder.route_is_ready route) then (
        if json then (
          Printf.printf
            {|{"schema_version":1,"event":"turn_completed","status":"unconfigured","evidence_level":"unverified","exit_code":0}|};
          print_newline ())
        else
          Printf.printf
            "◆ laccolith headless · prefix=%s · est_tokens=%d · route=unconfigured\n  hint: run `laccolith init` or set COMMANDCODE_API_KEY, ANTHROPIC_API_KEY, OPENAI_API_KEY, GEMINI_API_KEY, or OLLAMA_HOST\n  queued prompt: %s\n"
            (String.sub
               (Types.Content_digest.to_hex initial_compiled.prefix_digest)
               0 12)
            initial_compiled.estimated_tokens prompt)
      else (
          let uncertain = ref false in
          let failed = ref false in
          let approval_blocked = ref false in
          let rec step_loop step_n =
            if step_n >= 8 || !failed || !uncertain || !approval_blocked then ()
            else
              let compiled =
                Context_compiler.compile ~prefix ~transcript:!transcript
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
              if text_out <> "" then (
                Laccolith_store.append_event ctx.store ~session_id
                  ~kind:"assistant_reply" ~payload:text_out;
                transcript :=
                  !transcript @ [ Context_compiler.Assistant_msg text_out ]);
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
                          else Printf.eprintf "\n  · %s\n%!" out.summary;
                          Laccolith_store.append_event ctx.store ~session_id
                            ~kind:"tool_exchange"
                            ~payload:
                              (encode_tool_exchange_payload ~call_id:tc.call_id
                                 ~tool_name:tc.name ~arguments:tc.arguments_json
                                 ~result:out.output_for_model);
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
                          Laccolith_store.append_event ctx.store ~session_id
                            ~kind:"approval_blocked" ~payload:title;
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
              {|{"schema_version":1,"event":"turn_completed","session_id":"%s","evidence_level":"unverified","exit_code":0}|}
              session_id;
            print_newline ())))

let run_tui ?resume_session_id (caps : Laccolith_sys.capabilities) =
  match Laccolith_sys.Term.enter_raw () with
  | Error e ->
      Printf.eprintf "laccolith tui unavailable: %s (requires interactive TTY)\n"
        (Laccolith_sys.error_to_string e);
      exit 2
  | Ok () ->
      let cwd = Sys.getcwd () in
      let initial_sid =
        match resume_session_id with
        | Some s -> s
        | None -> Printf.sprintf "tui-%d" (Unix.getpid ())
      in
      let base_workspace_root = cwd in
      let active_worktree = ref (None : Laccolith_verify.Worktree.lease option) in
      let ctx_ref = ref (fst (open_host_ctx ~session_id:initial_sid)) in
      let cleanup () =
        Laccolith_store.close_store !ctx_ref.store;
        ignore (Laccolith_sys.Term.leave_raw ())
      in
      Fun.protect ~finally:cleanup (fun () ->
          let open Laccolith_tui in
          let open Laccolith_agents in
          let open Laccolith_provider in
          let open Laccolith_host in
          let raw_route, project_cfg_status =
            resolve_route_with_config ~workspace_root:cwd
          in
          let base_route = resolve_effective_model raw_route in
          let prefix, instr_files = build_session_prefix ~workspace_root:cwd in
          let initial_entries =
            Laccolith_store.read_journal !ctx_ref.store
              ~session_id:!ctx_ref.session_id
          in
          let init_transcript, init_ui_msgs =
            reconstruct_from_journal initial_entries
          in
          let transcript = ref init_transcript in
          let allow_rules =
            ref ([] : Laccolith_core.Shell_policy.allow_rule list)
          in
          let last_edited_path = ref (None : string option) in
          let card_seq = ref 0 in
          let next_card_id () =
            incr card_seq;
            Printf.sprintf "tool-%d" !card_seq
          in
          let file_uri_of_rel = function
            | None -> None
            | Some rel ->
                Some ("file://" ^ Filename.concat !ctx_ref.workspace_root rel)
          in
          let refresh_drawer (m : Tui_model.model) =
            let entries =
              Laccolith_store.read_journal !ctx_ref.store
                ~session_id:!ctx_ref.session_id
            in
            let tail_entries =
              let n = List.length entries in
              List.filteri (fun i _ -> i >= n - 6) entries
            in
            let timeline_lines =
              List.map
                (fun (e : Laccolith_store.journal_entry) ->
                  let p =
                    let s =
                      String.map (function '\n' | '\r' -> ' ' | c -> c)
                        e.payload
                    in
                    if String.length s > 56 then String.sub s 0 56 ^ "…" else s
                  in
                  Printf.sprintf "#%02d %-14s %s" e.seq e.kind p)
                tail_entries
            in
            let receipts =
              Laccolith_store.list_edit_receipts !ctx_ref.store
                ~session_id:!ctx_ref.session_id
            in
            let changes_lines =
              receipts
              |> List.filteri (fun i _ -> i < 6)
              |> List.map (fun (r : Laccolith_store.edit_receipt) ->
                     Printf.sprintf "%s · %s (%s→%s)" r.id r.rel_path
                       (String.sub
                          (Laccolith_core.Types.Content_digest.to_hex
                             r.preimage_digest)
                          0 8)
                       (String.sub
                          (Laccolith_core.Types.Content_digest.to_hex
                             r.postimage_digest)
                          0 8))
            in
            let workspace_lines =
              [
                Printf.sprintf "root=%s · session=%s" !ctx_ref.workspace_root
                  !ctx_ref.session_id;
                Printf.sprintf "project_config=%s · instructions=%s"
                  project_cfg_status
                  (if instr_files = [] then "none"
                   else String.concat "," instr_files);
                Printf.sprintf "route=%s (%s) · generation=%d" base_route.name
                  base_route.credential_source !ctx_ref.generation;
              ]
            in
            {
              m with
              session_label = !ctx_ref.session_id;
              timeline_lines;
              changes_lines;
              workspace_lines;
            }
          in
          let m0 =
            {
              (Tui_model.create ~cols:caps.term_cols ~rows:caps.term_rows
                 ~workspace_label:(Filename.basename !ctx_ref.workspace_root)
                 ~model_label:base_route.model)
              with
              messages = init_ui_msgs;
              cards = [];
              evidence = None;
              status_flash =
                (match resume_session_id with
                | Some sid ->
                    Some
                      (Printf.sprintf "Resumed session %s (%d entries)" sid
                         (List.length initial_entries))
                | None -> None);
            }
            |> refresh_drawer
          in
          let wait_for_approval (m : Tui_model.model) =
            let rec modal_loop cur =
              let rendered, frame = Tui_model.render cur in
              ignore (Laccolith_sys.Term.write_sync frame);
              if rendered.quit_requested then
                (rendered, Tui_model.Decision_deny "user quit")
              else
                match rendered.approval_decision with
                | Some dec -> ({ rendered with approval_decision = None }, dec)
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
            if not (Request_builder.route_is_ready route) then
              {
                m with
                pending_prompt = None;
                streaming_reply = None;
                status_flash =
                  Some
                    "Route unconfigured (run `laccolith init` or set provider API key)";
              }
            else (
                let expanded_prompt, attached_files =
                  expand_at_mentions !ctx_ref prompt
                in
                let m =
                  if attached_files = [] then m
                  else
                    let card : Tui_model.tool_card =
                      {
                        id = next_card_id ();
                        kind = `Read;
                        summary =
                          "attached " ^ String.concat ", " attached_files;
                        detail = "  expanded @file mention via openat/O_NOFOLLOW";
                        file_uri = file_uri_of_rel (List.nth_opt attached_files 0);
                        expanded = false;
                      }
                    in
                    { m with cards = m.cards @ [ card ] }
                in
                Laccolith_store.append_event !ctx_ref.store
                  ~session_id:!ctx_ref.session_id ~kind:"user_prompt"
                  ~payload:expanded_prompt;
                transcript :=
                  !transcript @ [ Context_compiler.User_msg expanded_prompt ];
                let rec step_loop cur_m step_n =
                  if step_n >= 8 || cur_m.Tui_model.quit_requested then
                    {
                      cur_m with
                      pending_prompt = None;
                      streaming_reply = None;
                    }
                    |> refresh_drawer
                  else
                    let compiled =
                      Context_compiler.compile ~prefix ~transcript:!transcript
                        ~suffix:
                          {
                            dirty_paths = [];
                            index_freshness =
                              Printf.sprintf "gen-%d" !ctx_ref.generation;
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
                    let user_cancelled = ref false in
                    let http_res =
                      Providers.stream_live ~dialect:route.dialect ~url:route.url
                        ~headers ~body ~timeout_ms:60000 ~on_event:(fun ev ->
                          step_events := ev :: !step_events;
                          (* Non-blocking check for Esc / Ctrl+C cancellation during streaming *)
                          let kraw = Laccolith_sys.Term.read_input ~timeout_ms:0 in
                          if kraw <> "" then (
                            let kevs = Input_parser.parse_bytes kraw in
                            if
                              List.exists
                                (function
                                  | Input_parser.Key_esc
                                  | Input_parser.Key_ctrl 'c' ->
                                      true
                                  | _ -> false)
                                kevs
                            then user_cancelled := true);
                          if !user_cancelled then false
                          else (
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
                                      status_flash =
                                        Some "Streaming... (press Esc to cancel)";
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
                            true))
                    in
                    let reply_text = Buffer.contents acc_buf in
                    if reply_text <> "" then (
                      Laccolith_store.append_event !ctx_ref.store
                        ~session_id:!ctx_ref.session_id ~kind:"assistant_reply"
                        ~payload:reply_text;
                      transcript :=
                        !transcript
                        @ [ Context_compiler.Assistant_msg reply_text ]);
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
                    if !user_cancelled then (
                      Laccolith_store.append_event !ctx_ref.store
                        ~session_id:!ctx_ref.session_id ~kind:"turn_cancelled"
                        ~payload:"cancelled_by_user_esc";
                      {
                        m_after_stream with
                        pending_prompt = None;
                        status_flash = Some "Cancelled mid-stream (Esc)";
                      }
                      |> refresh_drawer)
                    else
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
                        |> refresh_drawer
                      else
                        let m_after_tools =
                          List.fold_left
                            (fun acc_m (tc : Providers.assembled_tool_call) ->
                              if acc_m.Tui_model.quit_requested then acc_m
                              else
                                let run_tool ~explicitly_approved =
                                  let out =
                                    Tool_dispatch.execute ~explicitly_approved
                                      !ctx_ref ~allow_rules:!allow_rules
                                      ~name:tc.name
                                      ~arguments_json:tc.arguments_json
                                  in
                                  if
                                    (tc.name = "edit_file"
                                   || tc.name = "create_file"
                                   || tc.name = "delete_file"
                                   || tc.name = "move_file")
                                    && out.ok
                                  then last_edited_path := out.target_rel_path;
                                  let stale_evidence =
                                    if
                                      (tc.name = "edit_file"
                                     || tc.name = "create_file"
                                     || tc.name = "delete_file"
                                     || tc.name = "move_file")
                                      && out.ok
                                    then
                                      Option.map
                                        (fun (ev : Tui_model.evidence_badge) ->
                                          {
                                            ev with
                                            status = `Stale;
                                            label =
                                              "stale · workspace modified after receipt";
                                          })
                                        acc_m.evidence
                                    else acc_m.evidence
                                  in
                                  Laccolith_store.append_event !ctx_ref.store
                                    ~session_id:!ctx_ref.session_id
                                    ~kind:"tool_exchange"
                                    ~payload:
                                      (encode_tool_exchange_payload
                                         ~call_id:tc.call_id ~tool_name:tc.name
                                         ~arguments:tc.arguments_json
                                         ~result:out.output_for_model);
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
                                      ({
                                         acc_m with
                                         cards = acc_m.cards @ [ card ];
                                         evidence = stale_evidence;
                                         auto_scroll = true;
                                         status_flash =
                                           Some ("Tool: " ^ out.summary);
                                       }
                                      |> refresh_drawer)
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
                                        Laccolith_store.append_event
                                          !ctx_ref.store
                                          ~session_id:!ctx_ref.session_id
                                          ~kind:"tool_exchange"
                                          ~payload:
                                            (encode_tool_exchange_payload
                                               ~call_id:tc.call_id
                                               ~tool_name:tc.name
                                               ~arguments:tc.arguments_json
                                               ~result:msg);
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
                                              (if
                                                 tc.name = "edit_file"
                                                 || tc.name = "create_file"
                                                 || tc.name = "delete_file"
                                                 || tc.name = "move_file"
                                               then `Edit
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
                                        }
                                        |> refresh_drawer))
                            m_after_stream tool_calls
                        in
                        step_loop m_after_tools (step_n + 1)
                in
                step_loop m 0)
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
                    match
                      Workspace_tools.undo_last_edit !ctx_ref ~rel_path:rel
                    with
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
                            summary =
                              Printf.sprintf "undo %s (restored %s)" rel hex;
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
                        |> refresh_drawer
                    | Error _ ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some ("Undo failed or conflict on " ^ rel);
                        }))
            | Tui_model.Action_rewind ->
                Laccolith_store.append_event !ctx_ref.store
                  ~session_id:!ctx_ref.session_id ~kind:"rewind"
                  ~payload:"rewind_last_turn";
                let entries =
                  Laccolith_store.read_journal !ctx_ref.store
                    ~session_id:!ctx_ref.session_id
                in
                let tr, msgs = reconstruct_from_journal entries in
                transcript := tr;
                {
                  m with
                  pending_action = None;
                  messages = msgs;
                  status_flash = Some "Rewound to previous checkpoint";
                }
                |> refresh_drawer
            | Tui_model.Action_fork ->
                let new_sid =
                  Printf.sprintf "%s-fork-%d" !ctx_ref.session_id
                    (int_of_float (Unix.time ()) mod 10000)
                in
                let copied =
                  Laccolith_store.fork_session !ctx_ref.store
                    ~from_session_id:!ctx_ref.session_id ~new_session_id:new_sid
                    ~workspace_root:!ctx_ref.workspace_root ~max_seq:None
                in
                ctx_ref := { !ctx_ref with session_id = new_sid };
                {
                  m with
                  pending_action = None;
                  session_label = new_sid;
                  status_flash =
                    Some
                      (Printf.sprintf "Forked → %s (%d entries)" new_sid copied);
                }
                |> refresh_drawer
            | Tui_model.Action_shell_escape cmd ->
                let out =
                  Tool_dispatch.execute ~explicitly_approved:true !ctx_ref
                    ~allow_rules:!allow_rules ~name:"run_command"
                    ~arguments_json:
                      (Printf.sprintf {|{"command":"%s"}|}
                         (Request_builder.json_escape cmd))
                in
                let card : Tui_model.tool_card =
                  {
                    id = next_card_id ();
                    kind = `Shell;
                    summary = "! " ^ out.summary;
                    detail =
                      "  "
                      ^ String.map (function '\n' | '\r' -> ' ' | c -> c)
                          (if String.length out.output_for_model > 120 then
                             String.sub out.output_for_model 0 120 ^ "…"
                           else out.output_for_model);
                    file_uri = None;
                    expanded = true;
                  }
                in
                {
                  m with
                  pending_action = None;
                  cards = m.cards @ [ card ];
                  auto_scroll = true;
                  status_flash = Some ("Ran !" ^ cmd);
                }
                |> refresh_drawer
            | Tui_model.Action_worktree -> (
                match !active_worktree with
                | Some lease ->
                    let changed =
                      match Laccolith_verify.Worktree.status lease with
                      | Ok xs -> List.length xs
                      | Error _ -> 0
                    in
                    {
                      m with
                      pending_action = None;
                      status_flash =
                        Some
                          (Printf.sprintf
                             "Already in isolated worktree (%s · %d changed · /publish or /discard)"
                             lease.path changed);
                    }
                | None -> (
                    let target =
                      Printf.sprintf "/tmp/laccolith-wt-%d-%d" (Unix.getpid ())
                        (int_of_float (Unix.time ()) mod 10000)
                    in
                    match
                      Laccolith_verify.Worktree.create
                        ~repo_root:base_workspace_root ~target_dir:target
                    with
                    | Error msg ->
                        {
                          m with
                          pending_action = None;
                          status_flash = Some ("Worktree failed: " ^ msg);
                        }
                    | Ok lease -> (
                        match Laccolith_sys.open_workspace lease.path with
                        | Error e ->
                            ignore (Laccolith_verify.Worktree.remove lease);
                            {
                              m with
                              pending_action = None;
                              status_flash =
                                Some
                                  ("Worktree open failed: "
                                  ^ Laccolith_sys.error_to_string e);
                            }
                        | Ok wt_handle ->
                            active_worktree := Some lease;
                            ctx_ref :=
                              {
                                !ctx_ref with
                                workspace_root = lease.path;
                                ws_handle = wt_handle;
                                generation = !ctx_ref.generation + 1;
                              };
                            Laccolith_store.append_event !ctx_ref.store
                              ~session_id:!ctx_ref.session_id
                              ~kind:"worktree_entered" ~payload:lease.path;
                            {
                              m with
                              pending_action = None;
                              mutation_mode = "isolated-worktree";
                              status_flash =
                                Some
                                  ("Entered isolated worktree: " ^ lease.path
                                 ^ " (/publish or /discard)");
                            }
                            |> refresh_drawer)))
            | Tui_model.Action_publish -> (
                match !active_worktree with
                | None ->
                    {
                      m with
                      pending_action = None;
                      status_flash =
                        Some "Not in an isolated worktree (run /worktree first)";
                    }
                | Some lease -> (
                    match Laccolith_verify.Worktree.diff lease with
                    | Error msg ->
                        {
                          m with
                          pending_action = None;
                          status_flash = Some ("Diff failed: " ^ msg);
                        }
                    | Ok diff_txt when String.trim diff_txt = "" ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some
                              "Worktree has no changes to publish (use /discard to exit)";
                        }
                    | Ok diff_txt ->
                        let preview =
                          String.split_on_char '\n' diff_txt
                          |> List.filteri (fun i _ -> i < 8)
                        in
                        let m_prompt =
                          {
                            m with
                            pending_action = None;
                            approval =
                              Some
                                {
                                  call_id = "worktree-publish";
                                  title =
                                    "publish worktree → " ^ base_workspace_root;
                                  preview_lines = preview;
                                  denying_with_feedback = false;
                                  feedback_buf = "";
                                };
                            approval_decision = None;
                          }
                        in
                        let m_dec, dec = wait_for_approval m_prompt in
                        (match dec with
                        | Decision_allow | Decision_always -> (
                            match Laccolith_verify.Worktree.publish lease with
                            | Error msg ->
                                {
                                  m_dec with
                                  status_flash = Some ("Publish blocked: " ^ msg);
                                }
                            | Ok pr ->
                                ignore (Laccolith_verify.Worktree.remove lease);
                                active_worktree := None;
                                (match
                                   Laccolith_sys.open_workspace
                                     base_workspace_root
                                 with
                                | Ok h ->
                                    ctx_ref :=
                                      {
                                        !ctx_ref with
                                        workspace_root = base_workspace_root;
                                        ws_handle = h;
                                        generation = !ctx_ref.generation + 1;
                                      }
                                | Error _ -> ());
                                Laccolith_store.append_event !ctx_ref.store
                                  ~session_id:!ctx_ref.session_id
                                  ~kind:"worktree_published"
                                  ~payload:pr.diff_stat;
                                {
                                  m_dec with
                                  mutation_mode = "direct-guarded";
                                  status_flash =
                                    Some
                                      (Printf.sprintf
                                         "Published %d file(s) to base repo"
                                         pr.files_changed);
                                }
                                |> refresh_drawer)
                        | Decision_deny _ ->
                            {
                              m_dec with
                              status_flash =
                                Some
                                  "Publish cancelled; changes remain isolated in worktree";
                            })))
            | Tui_model.Action_discard -> (
                match !active_worktree with
                | None ->
                    {
                      m with
                      pending_action = None;
                      status_flash = Some "No active isolated worktree";
                    }
                | Some lease ->
                    ignore (Laccolith_verify.Worktree.remove lease);
                    active_worktree := None;
                    (match Laccolith_sys.open_workspace base_workspace_root with
                    | Ok h ->
                        ctx_ref :=
                          {
                            !ctx_ref with
                            workspace_root = base_workspace_root;
                            ws_handle = h;
                            generation = !ctx_ref.generation + 1;
                          }
                    | Error _ -> ());
                    Laccolith_store.append_event !ctx_ref.store
                      ~session_id:!ctx_ref.session_id
                      ~kind:"worktree_discarded" ~payload:lease.path;
                    {
                      m with
                      pending_action = None;
                      mutation_mode = "direct-guarded";
                      status_flash =
                        Some
                          "Discarded isolated worktree; returned to direct-guarded";
                    }
                    |> refresh_drawer)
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
                match !active_worktree with
                | Some lease -> (
                    match
                      Laccolith_verify.compare_baseline_candidate
                        ~baseline_cwd:base_workspace_root
                        ~candidate_cwd:lease.path ~profile ()
                    with
                    | Ok cmp ->
                        let v_str =
                          Laccolith_verify.comparison_verdict_to_string
                            cmp.verdict
                        in
                        let status =
                          match cmp.verdict with
                          | Improved | Preserved_pass -> `Verified
                          | Regressed | Both_failing -> `Stale
                          | Inconclusive _ -> `Incomplete
                        in
                        let badge : Tui_model.evidence_badge =
                          {
                            status;
                            label =
                              Printf.sprintf "%s · %s (base=%s cand=%s)" v_str
                                profile.name
                                (Evidence.status_to_string
                                   cmp.baseline.decision.status)
                                (Evidence.status_to_string
                                   cmp.candidate.decision.status);
                            receipt_detail =
                              Printf.sprintf "  base=%s · cand=%s · same_scope=%b"
                                (Types.Id.to_string cmp.baseline.receipt.id)
                                (Types.Id.to_string cmp.candidate.receipt.id)
                                cmp.same_scope;
                            expanded = false;
                          }
                        in
                        Laccolith_store.append_event !ctx_ref.store
                          ~session_id:!ctx_ref.session_id
                          ~kind:"verify_comparison" ~payload:badge.label;
                        {
                          m with
                          pending_action = None;
                          evidence = Some badge;
                          status_flash = Some ("Compare: " ^ badge.label);
                        }
                        |> refresh_drawer
                    | Error e ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some
                              ("Verify compare error: "
                              ^ Laccolith_sys.error_to_string e);
                        })
                | None -> (
                    let digest =
                      Laccolith_verify.workspace_tree_digest
                        ~root:!ctx_ref.workspace_root
                    in
                    match
                      Laccolith_verify.run_profile ~cwd:!ctx_ref.workspace_root
                        ~postimage_digest:digest ~profile ()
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
                                "  engine=%s · cleanup=%b · digest=%s · receipt=%s"
                                profile.engine res.receipt.cleanup_observed
                                (String.sub (Types.Content_digest.to_hex digest) 0 10)
                                (Types.Id.to_string res.receipt.id);
                            expanded = false;
                          }
                        in
                        Laccolith_store.append_event !ctx_ref.store
                          ~session_id:!ctx_ref.session_id ~kind:"verify_receipt"
                          ~payload:badge.label;
                        {
                          m with
                          pending_action = None;
                          evidence = Some badge;
                          status_flash = Some ("Verify: " ^ badge.label);
                        }
                        |> refresh_drawer
                    | Error e ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some
                              ("Verify error: " ^ Laccolith_sys.error_to_string e);
                        }))
          in
          let rec loop m =
            let live_caps = Laccolith_sys.capabilities () in
            let m_sized =
              if live_caps.term_cols <> m.Tui_model.cols
                 || live_caps.term_rows <> m.Tui_model.rows
              then
                { m with cols = live_caps.term_cols; rows = live_caps.term_rows }
              else m
            in
            let m_rendered, frame = Tui_model.render m_sized in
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

let resolve_resume_session session_opt =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      match session_opt with
      | Some sid -> Some sid
      | None -> Laccolith_store.latest_session_id store ~workspace_root:cwd)

let () =
  let args = Array.to_list Sys.argv |> List.tl in
  let caps = Laccolith_sys.capabilities () in
  match args with
  | [ "--version" ] | [ "-V" ] ->
      Printf.printf "laccolith %s (sys-abi %d)\n" version caps.abi_version
  | [ "--capabilities"; "--json" ] | [ "--json"; "--capabilities" ] ->
      print_capabilities_json caps
  | [ "--capabilities" ] | [ "doctor" ] | [] -> print_doctor caps
  | "init" :: rest -> run_init rest
  | [ "provider"; "show" ] -> run_provider_show ()
  | [ "provider"; "presets" ] -> run_provider_presets ()
  | [ "provider"; "models" ] -> run_provider_models ()
  | [ "provider"; "probe" ] -> run_provider_probe ~allow_billable:false
  | [ "provider"; "probe"; "--allow-billable" ] ->
      run_provider_probe ~allow_billable:true
  | "provider" :: "add" :: name :: rest -> run_provider_add name rest
  | "provider" :: "remove" :: rest -> run_provider_remove rest
  | [ "sessions" ] -> run_sessions ()
  | [ "replay" ] -> run_replay ~session_id_opt:None ~json:false
  | [ "replay"; "--json" ] -> run_replay ~session_id_opt:None ~json:true
  | [ "replay"; sid ] -> run_replay ~session_id_opt:(Some sid) ~json:false
  | [ "replay"; sid; "--json" ] | [ "replay"; "--json"; sid ] ->
      run_replay ~session_id_opt:(Some sid) ~json:true
  | [ "resume" ] -> (
      match resolve_resume_session None with
      | Some sid -> run_tui ~resume_session_id:sid caps
      | None ->
          prerr_endline "no prior session found for this workspace";
          exit 1)
  | [ "resume"; sid ] -> run_tui ~resume_session_id:sid caps
  | "verify" :: "compare" :: base_dir :: cand_dir :: rest ->
      let rec parse_flags json sb = function
        | "--json" :: tl -> parse_flags true sb tl
        | "--sandbox" :: tl -> parse_flags json true tl
        | cmd -> (json, sb, cmd)
      in
      let json, require_sandbox, cmd = parse_flags false false rest in
      run_verify_compare ~baseline_cwd:base_dir ~candidate_cwd:cand_dir
        ~argv_list:cmd ~require_sandbox ~json
  | "verify" :: rest ->
      let rec parse_flags json sb = function
        | "--json" :: tl -> parse_flags true sb tl
        | "--sandbox" :: tl -> parse_flags json true tl
        | cmd -> (json, sb, cmd)
      in
      let json, require_sandbox, cmd = parse_flags false false rest in
      run_verify ~argv_list:cmd ~require_sandbox ~json
  | [ "tui" ] -> run_tui caps
  | [ "-p"; prompt ] -> run_headless ~prompt ~json:false
  | [ "-p"; prompt; "--json" ] | [ "--json"; "-p"; prompt ] ->
      run_headless ~prompt ~json:true
  | _ ->
      prerr_endline
        "usage: laccolith [tui | init [--provider P] [--model M] [--output F] | resume [id] | sessions | replay [id] [--json] | doctor | provider <show|presets|models|probe [--allow-billable]|add|remove> | verify [compare BASE CAND] [--sandbox] [--json] [cmd...] | -p <prompt|-> [--json] | --version | --capabilities [--json]]";
      exit 2
