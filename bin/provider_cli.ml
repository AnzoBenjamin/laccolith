open Cli_common

let print_capabilities_json (c : Laccolith_sys.capabilities) =
  Printf.printf
    {|{"version":"%s","sys_abi_version":%d,"has_openat_nofollow":%b,"has_pty":%b,"has_vt_mouse":%b,"is_tty":%b,"term_cols":%d,"term_rows":%d}|}
    version c.abi_version c.has_openat_nofollow c.has_pty c.has_vt_mouse
    c.is_tty c.term_cols c.term_rows;
  print_newline ()

let print_doctor ?provider ~(timeouts : Laccolith_host.Agent_timeouts.t) (c : Laccolith_sys.capabilities) =
  let mark b = if b then "✓" else "✗" in
  let cwd = Sys.getcwd () in
  let route = active_route ?name:provider () and proj_status = project_status ~workspace_root:cwd in
  let _, instructions = build_session_prefix ~workspace_root:cwd in
  let instr_files = Instruction_context.names instructions in
  Printf.printf "◆ laccolith %s (OCaml 5 + %s laccolith-sys ABI v%d)\n"
    version (if Sys.win32 then "Win32" else "Zig") c.abi_version;
  if Sys.win32 then print_endline "  · Windows handle-relative workspace access · reparse points refused"
  else Printf.printf "  %s POSIX openat/O_NOFOLLOW write fence\n" (mark c.has_openat_nofollow);
  Printf.printf "  %s PTY (pipe mode available)\n" (mark c.has_pty);
  Printf.printf "  %s SGR mouse\n" (mark c.has_vt_mouse);
  Printf.printf "  · terminal: %s (%dx%d)\n"
    (if c.is_tty then "tty" else "non-tty")
    c.term_cols c.term_rows;
  Printf.printf "  · route: %s\n"
    (Laccolith_provider.Request_builder.redacted_summary route);
  Printf.printf "  · agent timeouts: model %d ms · command %d ms\n"
    timeouts.model_ms timeouts.command_ms;
  Printf.printf "  · workspace trust: %s\n"
    (if Workspace_state.trusted ~workspace_root:cwd then "granted"
     else "not granted (tools and project instructions withheld)");
  Printf.printf "  · project config: %s\n" (plain proj_status);
  Printf.printf "  · instructions: %s\n"
    (if instr_files = [] then "none" else String.concat ", " instr_files);
  Printf.printf "  · sandbox: %s\n"
    (Laccolith_verify.Sandbox.backend_to_string
       (Laccolith_verify.Sandbox.detect ()));
  Printf.printf "  · workspace: %s\n" (plain cwd)

let print_capability_report (route : Laccolith_provider.Request_builder.resolved_route) =
  let cap = Laccolith_provider.Request_builder.capabilities_of_route route in
  Printf.printf
    "  · declared adapter capabilities: prompt_caching=%b tool_calling=%b remote_store_off=%b requires_auth=%b\n"
    cap.supports_prompt_caching cap.supports_tool_calling
    cap.supports_remote_store_off cap.requires_auth;
  List.iter
    (fun loss -> Printf.printf "  ! feature loss: %s\n" loss)
    cap.feature_losses

let run_provider_show ?name () =
  let route = active_route ?name () in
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
    Laccolith_provider.Request_builder.all_presets;
  print_endline "  Implemented dialects: openai_responses, openai_chat_completions, anthropic_messages, google_gemini, vertex_gemini, lmstudio_native, bedrock_converse, supervised_cli";
  print_endline "  Shared dialect profiles: Azure OpenAI, OpenRouter, Anthropic compatibility, Ollama/vLLM compatibility, custom endpoints";
  print_endline "  Route-specific qualification requires explicit configuration and deterministic protocol fixtures"

let run_provider_probe ?name ~allow_billable () =
  let open Laccolith_provider in
  let route = active_route ?name () in
  Printf.printf "◆ probing provider %s (%s)\n" route.name route.base_url;
  print_capability_report route;
  let catalog = match Runtime_io.blocking (fun () -> Request_builder.discover route) with
    | Bridge_ready ->
        print_endline "  · Observed a local executable. Catalog discovery is unsupported for this bridge.";
        if allow_billable && route.model="auto" then (
          prerr_endline "A bridge requires an explicit model."; exit 1);
        []
    | Discovery_unavailable "bedrock_catalog_unavailable"
      when route.dialect = Bedrock_converse && allow_billable &&
           route.model <> "auto" && Request_builder.route_is_ready route ->
        Printf.printf "  · Bedrock discovery unavailable, using the explicit model\n";
        []
    | Discovery_unavailable msg ->
        let label = match msg with
          | "http_401" | "route_unconfigured" -> "catalog authentication"
          | "http_403" -> "catalog access"
          | "bridge_executable_unavailable" -> "executable check"
          | _ -> "metadata probe" in
        Printf.eprintf "  ✗ %s failed (%s)\n" label (plain (catalog_diagnostic route msg));
        exit 1
    | Catalog {models;media_type;version} ->
        Printf.printf "  ✓ Observed %d model(s) via %s (%s).\n"
          (List.length models) (Option.value ~default:"unknown HTTP version" version) media_type;
        models
  in
  let eff_route = match route.model, catalog with
    | "auto", first :: _ ->
        Printf.printf "  · auto selects the first listed model (%s)\n" (plain first.id);
        Request_builder.with_model route first.id
    | _ -> route in
  if not allow_billable then
    Printf.printf
      "  · billable probe skipped (pass --allow-billable to send a minimal live completion)\n"
  else
    let timeout_ms = match Laccolith_host.Agent_timeouts.resolve
        ~model_ms:(Sys.getenv_opt "LACCOLITH_MODEL_TIMEOUT_MS") ~command_ms:None with
      | Ok t -> t.model_ms
      | Error message -> raise (Configuration_error message) in
    Printf.printf "  · testing model %s (timeout %d ms)\n%!" (plain eff_route.model) timeout_ms;
    let metadata = Request_builder.find_model_metadata catalog eff_route.model in
    let token_budget = Request_builder.request_input_budget_tokens eff_route metadata in
    let compiled,body =
      Request_builder.compile_request eff_route ~metadata ~include_tools:false ~token_budget
        ~prefix:
          {
            system_prompt = "Reply with OK.";
            role_name = "probe";
            tool_schemas = [];
            trusted_instructions = [];
          }
        ~transcript:[ User_msg "Reply with exactly OK and nothing else." ]
        ~suffix:
          {
            dirty_paths = [];
            index_freshness = "probe";
            evidence_note = None;
          } |> Result.get_ok
    in
    if Option.fold ~none:false ~some:(fun n -> compiled.estimated_tokens > n) token_budget then (
      prerr_endline "billable probe skipped: selected model input budget exceeded";
      exit 1);
    let stream = Request_builder.prepare_stream eff_route ~body in
    let answer = Buffer.create 8 and completed = ref false and tool_call = ref false in
    let err = ref None in
    let res =
      Runtime_io.provider_stream stream ~should_cancel:(fun () -> false) ~timeout_ms ~on_event:(fun ev ->
          (match ev with
          | Text_delta s -> Buffer.add_string answer s
          | Tool_call_delta _ -> tool_call := true
          | Completed _ -> completed := true
          | Provider_error m -> err := Some m
          | Uncertain_disconnect m -> err := Some ("uncertain: " ^ m)
          | _ -> ());
          true)
    in
    Option.iter (fun version -> Printf.printf "  · Inference transport %s (%s)\n"
      version (Option.value ~default:"missing media type" res.content_type)) res.http_version;
    (match !err with
    | Some m ->
        Printf.eprintf "  ✗ billable probe failed: %s\n" (plain m);
        exit 1
    | None when res.curl_code <> 0 || res.http_status >= 400 ->
        Printf.eprintf "  ✗ billable probe HTTP %d (curl=%d)\n"
          res.http_status res.curl_code;
        exit 1
    | None when res.cancelled || not !completed ->
        prerr_endline "billable probe failed: incomplete response";
        exit 1
    | None when !tool_call ->
        prerr_endline "billable probe failed: unexpected tool call";
        exit 1
    | None when String.trim (Buffer.contents answer) <> "OK" ->
        prerr_endline "billable probe failed: stream completed but the reply did not match OK";
        exit 1
    | None ->
        Printf.printf "  ✓ billable probe succeeded (model=%s, text=OK)\n" eff_route.model)

let flags allowed args =
  let rec parse seen = function
    | [] -> seen
    | key :: value :: rest when List.mem key allowed && not (List.mem_assoc key seen)
        && not (String.starts_with ~prefix:"--" value) -> parse ((key,value)::seen) rest
    | _ -> raise (Configuration_error "unknown, duplicate or incomplete configuration flag") in
  let values = parse [] args in
  fun name -> List.assoc_opt name values

let required get key = match get key with
  | Some value -> value
  | None -> raise (Configuration_error (key ^ " is required"))

let run_init args =
  let open Laccolith_provider in
  let open Laccolith_host in
  let get = flags ["--provider";"--model";"--output"] args in
  let chosen_name = match get "--provider" with
    | Some name -> name
    | None when Unix.isatty Unix.stdin && Unix.isatty Unix.stdout ->
        print_endline "◆ BYOK setup · choose a route category (no keys are read by this wizard)";
        List.iter (fun (number,label) -> Printf.printf "  %d. %s\n" number label)
          [1,"Direct provider preset";2,"Local model preset";3,"Router or gateway preset";
           4,"Custom endpoint (any supported dialect)"];
        print_string "Category [1-4]: "; flush stdout;
        let category = match read_line () with "1" -> "direct" | "2" -> "local" | "3" -> "router"
          | "4" -> "custom" | _ -> raise (Configuration_error "choose category 1, 2, 3, or 4") in
        if category = "custom" then (
          let ask label = print_string (label ^ ": "); flush stdout; String.trim (read_line ()) in
          print_endline "Supported dialects: openai_responses, openai_chat_completions, anthropic_messages, google_gemini, vertex_gemini, lmstudio_native, bedrock_converse, supervised_cli";
          let name = ask "Route name" and dialect = ask "Dialect" and base_url = ask "Base URL" in
          let model = ask "Model ID" and credential_ref = ask "Credential reference (none or env:NAME)" in
          let route : Config_trust.user_route = {name;dialect;base_url;model;credential_ref} in
          (match Config_trust.add_route route with
           | Error e -> Printf.eprintf "Custom route refused: %s\n" (Config_trust.error_to_string e); exit 1
           | Ok path ->
               let resolved = Request_builder.route_of_user_config ~name ~dialect ~base_url ~model ~credential_ref in
               Printf.printf "Saved custom route in %s\n  %s\n" path
                 (Request_builder.redacted_summary resolved);
               print_capability_report resolved);
          exit 0);
        let choices = match category with
          | "direct" -> ["openai";"anthropic";"gemini";"azure"]
          | "local" -> ["ollama";"lmstudio";"lmstudio-native";"vllm"]
          | "router" -> ["commandcode";"openrouter"]
          | _ -> raise (Configuration_error "invalid setup category") in
        Printf.printf "Routes in this category: %s\n" (String.concat ", " choices);
        print_string "Provider name: "; flush stdout; read_line ()
    | None -> raise (Configuration_error "interactive setup requires a TTY; use init --provider NAME") in
  let chosen_name = String.lowercase_ascii (String.trim chosen_name) in
  let model_opt = get "--model" and output_opt = get "--output" in
  match Request_builder.find_preset chosen_name with
  | None ->
      Printf.eprintf "unknown provider preset: %s (run `laccolith provider presets`)\n"
        (plain chosen_name);
      exit 2
  | Some preset -> (
      let model = Option.value ~default:preset.default_model model_opt in
      let config : Config_trust.user_route = {name=preset.preset_name;
        dialect=preset.dialect; base_url=preset.base_url; model; credential_ref=preset.credential_ref} in
      match Config_trust.add_route ?path:output_opt config with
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
  let get = flags ["--dialect";"--base-url";"--model";"--credential-ref";"--output"] args in
  let dialect = Option.value (get "--dialect") ~default:"openai_chat_completions" in
  let base_url = required get "--base-url" and credential_ref = required get "--credential-ref" in
  let model = Option.value (get "--model") ~default:"auto" and output_opt = get "--output" in
  match Config_trust.add_route ?path:output_opt {name;dialect;base_url;model;credential_ref} with
  | Error e ->
      Printf.eprintf "✗ provider add rejected: %s\n"
        (Config_trust.error_to_string e);
      exit 1
  | Ok written_path ->
      let route =
        Request_builder.route_of_user_config ~name ~dialect ~base_url ~model ~credential_ref
      in
      Printf.printf "◆ saved BYOK route %s → %s\n  %s\n" name written_path
        (Request_builder.redacted_summary route);
      print_capability_report route

let run_provider_rotate name credential_ref =
  let r = saved_route name in
  match Laccolith_host.Config_trust.rotate_reference r ~credential_ref with
  | Ok _ -> print_endline "Updated credential reference"
  | Error e -> raise (Configuration_error (Laccolith_host.Config_trust.error_to_string e))

let run_provider_remove args =
  let path, name = match args with
    | [name] when not (String.starts_with ~prefix:"-" name) -> None, name
    | [name; "--output"; p] when not (String.starts_with ~prefix:"-" name) -> Some p, name
    | _ -> raise (Configuration_error "usage: provider remove ROUTE [--output FILE]") in
  match Laccolith_host.Config_trust.remove_route ?path name with
  | Ok _ -> print_endline "Removed saved route"
  | Error e -> raise (Configuration_error (Laccolith_host.Config_trust.error_to_string e))

let run_provider_models ?name () =
  let route = active_route ?name () in
  match fetch_catalog route with
  | Error msg ->
      Printf.eprintf "✗ model discovery failed (%s): %s\n" (plain route.name)
        (plain (catalog_diagnostic route msg));
      exit 1
  | Ok models ->
      let show = function None -> "unknown" | Some s -> s in
      let show_int = function None -> "unknown" | Some n -> Printf.sprintf "%d" n in
      let show_list = function None -> "unknown" | Some xs -> String.concat "," xs in
      Printf.printf "◆ %s models (%d) · ~ estimated from bundled model reference\n" route.name (List.length models);
      List.iter (fun (m : Laccolith_provider.Request_builder.model_metadata) ->
        let d = Laccolith_provider.Request_builder.model_details m in
        let mark missing value = if d.estimated && missing then "~" ^ value else value in
        Printf.printf
          "  · %s · context=%s tokens · max_input=%s tokens · max_output=%s tokens · input_price=%s · output_price=%s · tools=%s · input=%s · output=%s\n"
          (plain m.id) (mark true (show_int d.context)) (show_int m.max_input_tokens)
          (mark (m.max_output_tokens=None) (show_int d.output))
          (plain (show m.input_price)) (plain (show m.output_price))
          (mark (m.tool_calling=None) (match d.tools with None -> "unknown" | Some true -> "yes" | Some false -> "no"))
          (plain (show_list m.input_modalities)) (plain (show_list m.output_modalities))) models
