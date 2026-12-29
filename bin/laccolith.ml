open Cli_common
open Provider_cli
open Session_cli
open Verify_cli
open Headless
open Terminal_session

(* Only parse agent flags for live runs and doctor. Leave other commands'
   argv (especially verify) and literal prompt text untouched. *)
let agent_arguments args =
  let module Timeouts = Laccolith_host.Agent_timeouts in
  let rec extract flags kept = function
    | ("--provider" | "--model-timeout-ms" | "--command-timeout-ms" as flag) :: rest ->
        (match rest with
         | value :: more when not (List.mem_assoc flag flags) ->
             extract ((flag,value)::flags) kept more
         | _ -> raise (Configuration_error ("missing value or repeated " ^ flag)))
    | "-p" :: prompt :: rest -> extract flags (prompt :: "-p" :: kept) rest
    | arg :: rest -> extract flags (arg::kept) rest
    | [] -> List.rev kept, flags in
  let args, flags = match args with
    | "doctor" :: "provider" :: _ -> args, []
    | ("tui" | "resume" | "reexecute" | "-p" | "--json" | "doctor" | "--capabilities"
      | "--provider" | "--model-timeout-ms" | "--command-timeout-ms") :: _ -> extract [] [] args
    | _ -> args, [] in
  let setting flag env = match List.assoc_opt flag flags with
    | Some _ as value -> value | None -> Sys.getenv_opt env in
  match args with
  | [] | ["doctor"] | ["--capabilities"] | ("tui" | "resume" | "reexecute" | "-p") :: _
  | "--json" :: "-p" :: _ ->
      (match Timeouts.resolve
          ~model_ms:(setting "--model-timeout-ms" "LACCOLITH_MODEL_TIMEOUT_MS")
          ~command_ms:(setting "--command-timeout-ms" "LACCOLITH_COMMAND_TIMEOUT_MS") with
       | Ok timeouts -> args,timeouts,List.assoc_opt "--provider" flags
       | Error msg -> raise (Configuration_error msg))
  | _ when flags = [] -> args,Timeouts.defaults,None
  | _ -> raise (Configuration_error "agent flags require an agent command or doctor")

let main domain_mgr () =
  let args, timeouts, provider = agent_arguments (Array.to_list Sys.argv |> List.tl) in
  let run_tui = run_tui ?provider ~domain_mgr ~timeouts
  and run_headless = run_headless ?provider ~timeouts in
  let caps = Laccolith_sys.capabilities () in
  match args with
  | [ "--version" ] | [ "-V" ] ->
      Printf.printf "laccolith %s (sys-abi %d)\n" version caps.abi_version
  | [ "--capabilities"; "--json" ] | [ "--json"; "--capabilities" ] ->
      print_capabilities_json caps
  | [] when caps.is_tty && Unix.isatty Unix.stdin -> run_tui caps
  | [ "--capabilities" ] | [ "doctor" ] | [] -> print_doctor ?provider ~timeouts caps
  | [ "--help" ] | [ "-h" ] ->
      print_endline "Laccolith · local coding assistant";
      print_endline "  laccolith                       Open the interactive terminal";
      print_endline "  laccolith init                  Configure a provider";
      print_endline "  laccolith --provider NAME       Use a saved provider for this session";
      print_endline "  laccolith provider list         List saved providers";
      print_endline "  laccolith provider models [NAME]  Show models and token limits";
      print_endline "  laccolith doctor                Inspect runtime capabilities";
      print_endline "  laccolith -p PROMPT --json      Run a headless turn";
      print_endline "  laccolith sessions              List recorded sessions";
      print_endline "  laccolith resume [ID]           Continue an earlier session";
      print_endline "  laccolith trust inspect         Check workspace access";
      print_endline "  laccolith --version             Print the installed version"
  | "init" :: rest -> run_init rest
  | [ "provider"; "show" ] | [ "provider"; "show"; "--effective" ] -> run_provider_show ()
  | [ "provider"; "show"; "--effective"; name ] -> run_provider_show ~name ()
  | [ "provider"; "list" ] ->
      List.iter (fun (r : Laccolith_host.Config_trust.user_route) -> print_endline r.name) (saved_routes ())
  | [ "provider"; "set-default"; name ] ->
      (match Laccolith_host.Config_trust.set_default name with
       | Ok _ -> print_endline "Updated default route"
       | Error e -> raise (Configuration_error (Laccolith_host.Config_trust.error_to_string e)))
  | [ "provider"; "capabilities"; name ] -> print_capability_report (active_route ~name ())
  | [ "provider"; "rotate"; name; "--credential-ref"; credential_ref ] ->
      run_provider_rotate name credential_ref
  | [ "doctor"; "provider"; name ] ->
      let route = active_route ~name () in
      run_provider_show ~name ();
      if not (Laccolith_provider.Request_builder.route_is_ready route) then
        raise (Configuration_error "credential unavailable; check the route reference");
      print_endline "Local configuration ready.";
      (match fetch_catalog route with
       | Ok models -> Printf.printf "Provider discovery available (%d model records).\n" (List.length models)
       | Error ("http_401" as reason) ->
           Printf.printf "Authentication failed at provider catalog. %s\n" (catalog_diagnostic route reason)
       | Error "http_403" -> print_endline "Access denied at provider catalog (http_403)."
       | Error ("http_429" | "http_402") -> print_endline "Provider quota or billing rejected catalog access."
       | Error reason -> Printf.printf "Local config ready; metadata discovery unavailable (%s).\n"
           (plain (catalog_diagnostic route reason)));
  | [ "provider"; "presets" ] -> run_provider_presets ()
  | [ "provider"; "models" ] -> run_provider_models ()
  | [ "provider"; "models"; name ] -> run_provider_models ~name ()
  | [ "provider"; "cache-probe"; name; "--model"; model; "--allow-billable"; "--json" ] ->
      Cache_probe.run name model
  | [ "provider"; "probe" ] -> run_provider_probe ~allow_billable:false ()
  | [ "provider"; "probe"; "--allow-billable" ] ->
      run_provider_probe ~allow_billable:true ()
  | [ "provider"; "probe"; name ] -> run_provider_probe ~name ~allow_billable:false ()
  | [ "provider"; "probe"; name; "--allow-billable" ] ->
      run_provider_probe ~name ~allow_billable:true ()
  | "provider" :: "add" :: name :: rest -> run_provider_add name rest
  | "provider" :: "remove" :: rest -> run_provider_remove rest
  | [ "trust" ] | [ "trust"; "inspect" ] ->
      let workspace_root = Sys.getcwd () in
      Printf.printf "workspace=%s trusted=%b policy_digest=%s\n" (plain workspace_root)
        (Workspace_state.trusted ~workspace_root) (Workspace_state.policy_digest ~workspace_root)
  | [ "trust"; "grant"; digest ] ->
      Workspace_state.grant ~workspace_root:(Sys.getcwd ()) ~digest;
      print_endline "Workspace reads and project instructions approved for this digest"
  | [ "trust"; "revoke" ] ->
      Workspace_state.revoke ~workspace_root:(Sys.getcwd ()); print_endline "Workspace trust revoked"
  | [ "inspect"; sid ] | [ "inspect"; sid; "--json" ] ->
      ignore (session_operation sid `Inspect)
  | [ "resolve"; sid; id; "--acknowledge-unknown"; "--json" ] ->
      ignore (session_operation sid (`Resolve id))
  | [ "recover"; sid; "--confirm"; "--json" ] ->
      ignore (resolve_resume_session (Some sid));
      let owner = open_session ~session_id:sid in
      Fun.protect ~finally:(fun () -> Session_owner.close owner) (fun () ->
        match Recovery.recover owner.ctx with
        | Error msg -> raise (Configuration_error msg)
        | Ok (_,entries) ->
            ignore (session_operation sid `Inspect);
            if Engine.pending entries <> [] then exit 6)
  | [ "reexecute"; sid; "--confirm"; "--json" ] ->
      let reexecution_scope,prompt = Option.get (session_operation ?provider sid `Reexecute) in
      run_headless ~reexecution_scope ~prompt ~json:true ()
  | [ "resume"; sid; "-p"; prompt; "--json" ] ->
      run_headless ?resume:(resolve_resume_session (Some sid)) ~prompt ~json:true ()
  | [ "resume"; sid; "-p"; prompt; "--json"; "--review" ] when prompt <> "-" ->
      run_headless ?resume:(resolve_resume_session (Some sid)) ~prompt ~json:true ~review:true ()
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
  | [ "resume"; sid ] -> run_tui ?resume_session_id:(resolve_resume_session (Some sid)) caps
  | "verify" :: "compare" :: base_dir :: cand_dir :: rest ->
      let rec parse_flags json sb paths = function
        | "--json" :: tl -> parse_flags true sb paths tl
        | "--sandbox" :: tl -> parse_flags json true paths tl
        | "--implementation" :: path :: tl ->
            (match Laccolith_core.Types.Rel_path.of_string path with
             | Ok _ -> parse_flags json sb (path :: paths) tl
             | Error _ -> raise (Configuration_error "expected a relative implementation path"))
        | ["--implementation"] -> raise (Configuration_error "missing implementation path")
        | cmd -> (json, sb, List.rev paths, cmd)
      in
      let json, require_sandbox, implementation_paths, cmd = parse_flags false false [] rest in
      run_verify_compare ~baseline_cwd:base_dir ~candidate_cwd:cand_dir ~implementation_paths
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
  | [ "-p"; prompt; "--json"; "--review" ] when prompt <> "-" ->
      run_headless ~prompt ~json:true ~review:true ()
  | [ "-p"; prompt ] -> run_headless ~prompt ~json:false ()
  | [ "-p"; prompt; "--json" ] | [ "--json"; "-p"; prompt ] ->
      run_headless ~prompt ~json:true ()
  | _ ->
      if List.mem "--json" args then json_failure ~status:"configuration_error" ~reason:"invalid command arguments" ~code:2;
      prerr_endline "agent options for tui, -p, resume and reexecute: [--provider NAME] [--model-timeout-ms N] [--command-timeout-ms N]";
      prerr_endline
        "usage: laccolith [tui | init --provider P [--model M] [--output F] | trust [inspect|grant DIGEST|revoke] | inspect ID | recover ID --confirm --json | resolve ID OP --acknowledge-unknown --json | reexecute ID --confirm --json | resume [id [-p PROMPT --json [--review]]] | sessions | replay [id] [--json] | doctor | provider <list|set-default|show|capabilities|presets|models [route]|cache-probe ROUTE --model MODEL --allow-billable --json|probe [route] [--allow-billable]|add|rotate|remove> | verify [compare BASE CAND [--implementation PATH]...] [--sandbox] [--json] [cmd...] | -p <prompt|-> [--json [--review]] | --version | --capabilities [--json]]";
      exit 2

let () =
  try Eio_main.run (fun env -> Laccolith_host.Native_worker.with_pool ~capacity:4 (fun () ->
    Laccolith_store.with_runtime env#domain_mgr (main env#domain_mgr)))
  with
  | Exit_status status -> Stdlib.exit status
  | (Laccolith_store.Initialization_error _ | Laccolith_store.Storage_error) as cause ->
    if Array.mem "--json" Sys.argv then
      print_endline {|{"schema_version":1,"event":"storage_unavailable","status":"incomplete","exit_code":6}|}
    else (match cause with
      | Laccolith_store.Initialization_error reason ->
          Printf.eprintf "Storage unavailable. SQLite initialization failed (%s).\n" (plain (Disclosure_policy.text reason))
      | _ -> prerr_endline "Storage unavailable. Journal operation could not be confirmed.");
    Stdlib.exit 6
  | Session_owner.Busy _ ->
    if Array.mem "--json" Sys.argv then
      print_endline {|{"schema_version":1,"event":"turn_incomplete","status":"session_busy","exit_code":6}|}
    else prerr_endline "Session already active in another process";
    Stdlib.exit 6
  | Configuration_error msg | Workspace_state.Unsafe_state msg ->
    if Array.mem "--json" Sys.argv then json_failure ~status:"configuration_error" ~reason:msg ~code:2;
    Printf.eprintf "configuration error: %s\n" (plain (Disclosure_policy.text msg));
    Stdlib.exit 2
