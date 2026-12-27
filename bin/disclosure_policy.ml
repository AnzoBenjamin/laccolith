(* Workspace trust grants local reads, not permission to forward earlier
   turns to a different destination. Store only the fingerprint, not the key. *)
open Laccolith_core
open Laccolith_host
open Laccolith_provider

let scope ~workspace_root (route : Request_builder.resolved_route) =
  let trust = Workspace_state.trust_epoch ~workspace_root in
  let dialect = match route.dialect with
    | Openai_responses -> "responses" | Openai_chat_completions -> "chat"
    | Google_gemini -> "gemini" | Vertex_gemini -> "vertex"
    | Lmstudio_native -> "lmstudio-native" | Bedrock_converse -> "bedrock"
    | Supervised_cli -> "supervised-cli" | Anthropic_messages -> "messages" in
  let credential = Option.value ~default:"no-credential"
      (Option.map (fun key -> Types.Content_digest.(to_hex (of_string key))) route.api_key) in
  let components = [Workspace_state.identity workspace_root; Option.value trust ~default:"untrusted";
                    route.name; route.url; dialect; route.model; route.credential_source; credential] in
  let packed = Yojson.Basic.to_string (`List (List.map (fun s -> `String s) components)) in
  Types.Content_digest.(to_hex (of_string packed))

let text value =
  if String.contains value '\000' || not (String.is_valid_utf_8 value) then "[binary content withheld]"
  else Disclosure.redact value

let mentions (ctx : Workspace_tools.host_ctx) prompt =
  let paths = prompt |> String.map (function '\n' | '\t' | '\r' -> ' ' | c -> c)
    |> String.split_on_char ' ' |> List.filter_map (fun token ->
       let n = String.length token in
       if n < 2 || token.[0] <> '@' then None else
       let stop = if String.contains ",.;:?" token.[n-1] then n-1 else n in
       Some (String.sub token 1 (stop-1))) in
  let rec collect acc remaining = function
    | [] ->
        let files = List.rev acc in
        let suffix = String.concat "" (List.map (fun (name,content) ->
          Printf.sprintf "\n\n--- @%s ---\n%s" name (text content)) files) in
        Ok (text prompt ^ suffix, List.map fst files)
    | path :: tail ->
        if path <> text path then Error "Sensitive attachment name withheld" else
        match Workspace_tools.read_file ctx ~rel_path:path ~max_bytes:(min remaining 65536) with
        | Error _ -> Error "Attachment unavailable, protected or over budget"
        | Ok file -> collect ((path,file.content)::acc) (remaining - String.length file.content) tail in
  if paths <> [] && not (Workspace_state.trusted ~workspace_root:ctx.workspace_root) then
    Error "Workspace trust required for attachments"
  else if List.length paths > 16 then Error "Too many attachments"
  else collect [] (256*1024) paths

(* Never redact an action into a different action. Decline calls with
   credential-bearing names/arguments, including JSON escape sequences. *)
let safe_call (tc : Providers.assembled_tool_call) =
  let safe s = text s = s in
  let rec fields = function
    | `String s -> safe s
    | `Assoc kvs -> List.for_all (fun (k,v) -> safe k && fields v) kvs
    | `List vs -> List.for_all fields vs
    | _ -> true in
  safe tc.name && safe tc.call_id && safe tc.arguments_json &&
  try fields (Yojson.Basic.from_string tc.arguments_json) with Yojson.Json_error _ -> false
