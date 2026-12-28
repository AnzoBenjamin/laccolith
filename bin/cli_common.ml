module Workspace_state = Laccolith_host.Workspace_state
exception Exit_status of int
let exit status = raise (Exit_status status)

let version = Build_version.value

exception Configuration_error of string

let saved_routes () =
  match Laccolith_host.Config_trust.load_routes () with
  | Ok routes -> routes
  | Error e -> raise (Configuration_error (Laccolith_host.Config_trust.error_to_string e))

let saved_route name =
  match List.find_opt (fun (r : Laccolith_host.Config_trust.user_route) -> r.name=name) (saved_routes ()) with
  | Some r -> r
  | None -> raise (Configuration_error "no matching saved route")

let active_route ?name () =
  let module Builder = Laccolith_provider.Request_builder in
  let resolve (r : Laccolith_host.Config_trust.user_route) =
    Builder.route_of_user_config ~name:r.name ~model:r.model
      ~base_url:r.base_url ~dialect:r.dialect ~credential_ref:r.credential_ref in
  match name with
  | Some name -> resolve (saved_route name)
  | None -> (match saved_routes () with r :: _ -> resolve r | [] -> Builder.unconfigured)

let project_status ~workspace_root =
    let open Laccolith_host in
    match Config_trust.load_project_config_file ~workspace_root with
    | Ok None -> "none"
    | Ok (Some cfg) ->
        Printf.sprintf "parsed (verify=%s)"
          (Option.value ~default:"default" cfg.verify_profile)
    | Error e -> "blocked: " ^ Config_trust.error_to_string e

let build_session_prefix ~workspace_root :
    Laccolith_agents.Context_compiler.session_prefix * string list =
  let trusted = Workspace_state.trusted ~workspace_root in
  let discovered = if trusted then
    Laccolith_host.Config_trust.discover_instructions ~workspace_root else [] in
  let files = List.map fst discovered in
  let instrs =
    List.map
      (fun (rel, body) -> Printf.sprintf "--- %s ---\n%s" rel (Disclosure_policy.text body))
      discovered
  in
  ( {
      system_prompt =
        if trusted then
          Printf.sprintf
            "You are Laccolith, an evidence-first local coding assistant. Use the smallest workspace tool needed. If the target path is known, read it directly. Use list_dir only when you need entries from an unknown directory; use glob for filename discovery and grep for content discovery. Read the target or establish its current basis before editing. Never claim a check passed without running it. Available tools: %s"
            (String.concat ", " Laccolith_core.Tool_registry.names)
        else
          "You are Laccolith, an evidence-first local coding assistant. Workspace tools are unavailable until the user reviews and grants trust for this workspace. Do not claim to have inspected or changed workspace files or run checks.";
      role_name = "implementer";
      tool_schemas = [];
      trusted_instructions = instrs;
    },
    files )

type model_resolution = {
  route : Laccolith_provider.Request_builder.resolved_route;
  catalog : Laccolith_provider.Request_builder.model_metadata list;
  selected : Laccolith_provider.Request_builder.model_metadata option;
  catalog_warning : string option;
  selection_error : string option;
}

let fetch_catalog route =
  Runtime_io.blocking (fun () -> Laccolith_provider.Request_builder.fetch_model_catalog route)

let resolve_model ?(fetch=fetch_catalog) (route : Laccolith_provider.Request_builder.resolved_route) =
  let open Laccolith_provider.Request_builder in
  if not (route_is_ready route) then
    {route; catalog=[]; selected=None; catalog_warning=None; selection_error=None}
  else match fetch route with
  | Error message when route.model = "auto" ->
      {route; catalog=[]; selected=None; catalog_warning=None; selection_error=Some message}
  | Error message ->
      {route; catalog=[]; selected=None; catalog_warning=Some message; selection_error=None}
  | Ok catalog ->
      let route, selection_error = match route.model, catalog with
        | "auto", first::_ -> with_model route first.id, None
        | "auto", [] -> route, Some "empty model catalog"
        | _, _ -> route, None in
      let selected = find_model_metadata catalog route.model in
      let catalog_warning = match route.model, selected with
        | "auto", _ -> None
        | _, None -> Some "selected model was not present in the provider catalog"
        | _, Some _ -> None in
      {route; catalog; selected; catalog_warning; selection_error}

let resolve_effective_model (route : Laccolith_provider.Request_builder.resolved_route) =
  if route.model <> "auto" then route else
    let open Laccolith_provider.Request_builder in
    match Runtime_io.blocking (fun () -> fetch_models route) with
    | Ok (first::_) -> with_model route first
    | _ -> route

let state_db_path = Workspace_state.db_path

let open_session ~session_id = Session_owner.open_session ~workspace_root:(Sys.getcwd ()) ~session_id

let plain s = Laccolith_core.Disclosure.terminal (Disclosure_policy.text s)

let refuse_disclosure ~json reason =
  if json then print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
    "event",`String "turn_incomplete"; "status",`String "disclosure_blocked";
    "reason",`String reason; "exit_code",`Int 3])) else prerr_endline reason;
  exit 3
