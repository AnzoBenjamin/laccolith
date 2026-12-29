module Workspace_state = Laccolith_host.Workspace_state
exception Exit_status of int
let exit status = raise (Exit_status status)

let version = Build_version.value

exception Configuration_error of string

let json_failure ~status ~reason ~code =
  print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
    "event",`String "turn_incomplete"; "status",`String status;
    "reason",`String (Disclosure_policy.text reason); "exit_code",`Int code]))

let saved_routes () =
  match Laccolith_host.Config_trust.load_routes () with
  | Ok routes -> routes
  | Error e -> raise (Configuration_error (Laccolith_host.Config_trust.error_to_string e))

(* Respect existing case-sensitive identities. A case-insensitive shorthand
   is safe only when it selects exactly one saved destination. *)
let find_route_name (routes : Laccolith_host.Config_trust.user_route list) name =
  let names = List.map (fun (r : Laccolith_host.Config_trust.user_route) -> r.name) routes in
  if List.mem name names then Ok name else
  let folded = String.lowercase_ascii name in
  match List.filter (fun n -> String.lowercase_ascii n = folded) names with
  | [exact] -> Ok exact
  | [] -> Error "no matching saved route"
  | _ -> Error "ambiguous provider name, use the exact spelling from provider list"

let saved_route name =
  let routes = saved_routes () in
  match find_route_name routes name with
  | Error reason -> raise (Configuration_error reason)
  | Ok exact -> List.find (fun (r : Laccolith_host.Config_trust.user_route) -> r.name=exact) routes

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

let build_session_prefix ~workspace_root =
  let instructions = Instruction_context.capture ~workspace_root in
  let trusted = Instruction_context.trusted instructions in
  let open Laccolith_agents.Context_compiler in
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
      trusted_instructions = [];
    },
    instructions )

type model_resolution = {
  route : Laccolith_provider.Request_builder.resolved_route;
  catalog : Laccolith_provider.Request_builder.model_metadata list;
  selected : Laccolith_provider.Request_builder.model_metadata option;
  catalog_warning : string option;
  selection_error : string option;
}

let fetch_catalog route =
  Runtime_io.blocking (fun () -> Laccolith_provider.Request_builder.fetch_model_catalog route)

(* Keep machine-readable discovery reasons stable. Render only local hints,
   never a gateway's free-form error body or libcurl's error buffer. *)
let catalog_diagnostic (route : Laccolith_provider.Request_builder.resolved_route) reason =
  let hint = match reason with
    | "transport_error(curl=7)" -> "Check that the service is running and the host and port are correct"
    | "http_401" when not route.requires_auth ->
        "No credential sent. Set a credential reference with provider rotate"
    | "http_401" -> "Check the configured credential"
    | _ -> "" in
  if hint = "" then reason else reason ^ " · " ^ hint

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
