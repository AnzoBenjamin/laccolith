open Laccolith_agents.Context_compiler

type resolved_route = {
  name : string;
  dialect : Providers.dialect;
  base_url : string;
  url : string;
  model : string;
  credential_source : string;
  api_key : string option;
  requires_auth : bool;
  store_remote : bool;
}

type provider_preset = {
  preset_name : string;
  dialect : string;
  base_url : string;
  default_model : string;
  credential_ref : string;
  description : string;
}

type capability_report = {
  supports_prompt_caching : bool;
  supports_tool_calling : bool;
  supports_remote_store_off : bool;
  requires_auth : bool;
  feature_losses : string list;
}

let all_presets =
  [
    {
      preset_name = "commandcode";
      dialect = "openai_chat_completions";
      base_url = "https://api.commandcode.ai/provider/v1";
      default_model = "auto";
      credential_ref = "env:COMMANDCODE_API_KEY";
      description = "Command Code multi-model BYOK gateway";
    };
    {
      preset_name = "anthropic";
      dialect = "anthropic_messages";
      base_url = "https://api.anthropic.com/v1";
      default_model = "claude-sonnet-4-20250514";
      credential_ref = "env:ANTHROPIC_API_KEY";
      description = "Anthropic Messages native (explicit ephemeral prompt caching)";
    };
    {
      preset_name = "openai";
      dialect = "openai_responses";
      base_url = "https://api.openai.com/v1";
      default_model = "gpt-5";
      credential_ref = "env:OPENAI_API_KEY";
      description = "OpenAI Responses API native (store:false zero-retention)";
    };
    {
      preset_name = "gemini";
      dialect = "google_gemini";
      base_url = "https://generativelanguage.googleapis.com/v1beta";
      default_model = "gemini-2.5-pro";
      credential_ref = "env:GEMINI_API_KEY";
      description = "Google Gemini native streamGenerateContent SSE";
    };
    {
      preset_name = "openrouter";
      dialect = "openai_chat_completions";
      base_url = "https://openrouter.ai/api/v1";
      default_model = "anthropic/claude-sonnet-4";
      credential_ref = "env:OPENROUTER_API_KEY";
      description = "OpenRouter OpenAI-compatible gateway";
    };
    {
      preset_name = "azure";
      dialect = "openai_chat_completions";
      base_url = "https://YOUR-RESOURCE.openai.azure.com/openai/v1";
      default_model = "gpt-4o";
      credential_ref = "env:AZURE_OPENAI_API_KEY";
      description = "Azure OpenAI endpoint";
    };
    {
      preset_name = "anthropic-compat";
      dialect = "openai_chat_completions";
      base_url = "https://api.anthropic.com/v1";
      default_model = "claude-sonnet-4-20250514";
      credential_ref = "env:ANTHROPIC_API_KEY";
      description = "Anthropic OpenAI-compatibility endpoint (reports cache-control feature loss)";
    };
    {
      preset_name = "ollama";
      dialect = "openai_chat_completions";
      base_url = "http://127.0.0.1:11434/v1";
      default_model = "qwen2.5-coder:14b";
      credential_ref = "none";
      description = "Local Ollama server (keyless)";
    };
    {
      preset_name = "lmstudio";
      dialect = "openai_chat_completions";
      base_url = "http://127.0.0.1:1234/v1";
      default_model = "local-model";
      credential_ref = "none";
      description = "Local LM Studio OpenAI-compatible server (keyless)";
    };
    {
      preset_name = "vllm";
      dialect = "openai_chat_completions";
      base_url = "http://127.0.0.1:8000/v1";
      default_model = "default";
      credential_ref = "env:VLLM_API_KEY";
      description = "Local or self-hosted vLLM server";
    };
  ]

let find_preset name =
  let needle = String.lowercase_ascii (String.trim name) in
  List.find_opt (fun p -> p.preset_name = needle) all_presets

let render_user_config_toml ~name ~dialect ~base_url ~model ~credential_ref =
  Printf.sprintf
    "# Laccolith user-global BYOK provider route (never put raw API keys here)\n\
     name = \"%s\"\n\
     dialect = \"%s\"\n\
     base_url = \"%s\"\n\
     model = \"%s\"\n\
     credential_ref = \"%s\"\n\
     tls_verify = true\n"
    name dialect base_url model credential_ref

let json_escape s =
  let buf = Buffer.create (String.length s + 16) in
  String.iter
    (function
      | '"' -> Buffer.add_string buf "\\\""
      | '\\' -> Buffer.add_string buf "\\\\"
      | '\n' -> Buffer.add_string buf "\\n"
      | '\r' -> Buffer.add_string buf "\\r"
      | '\t' -> Buffer.add_string buf "\\t"
      | c when Char.code c < 0x20 ->
          Buffer.add_string buf (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char buf c)
    s;
  Buffer.contents buf

let strip_trailing_slash s =
  let len = String.length s in
  if len > 0 && s.[len - 1] = '/' then String.sub s 0 (len - 1) else s

let contains_ci ~needle hay =
  let n = String.lowercase_ascii needle in
  let h = String.lowercase_ascii hay in
  let nl = String.length n in
  let hl = String.length h in
  let rec loop i =
    if i + nl > hl then false
    else if String.sub h i nl = n then true
    else loop (i + 1)
  in
  nl > 0 && loop 0

let endpoint_url ~dialect ~base_url ~model =
  let clean = strip_trailing_slash base_url in
  match dialect with
  | Providers.Openai_responses -> clean ^ "/responses"
  | Providers.Openai_chat_completions -> clean ^ "/chat/completions"
  | Providers.Anthropic_messages -> clean ^ "/messages"
  | Providers.Google_gemini ->
      Printf.sprintf "%s/models/%s:streamGenerateContent?alt=sse" clean model

let route_of_user_config ~name ~dialect ~base_url ~model ~credential_ref =
  let dialect_t =
    match String.lowercase_ascii (String.trim dialect) with
    | "openai_chat_completions" | "openai-compatible" ->
        Providers.Openai_chat_completions
    | "anthropic_messages" | "anthropic" -> Providers.Anthropic_messages
    | "google_gemini" | "gemini" -> Providers.Google_gemini
    | _ -> Providers.Openai_responses
  in
  let clean_base = strip_trailing_slash (String.trim base_url) in
  let ref_s = String.trim credential_ref in
  let requires_auth =
    not (ref_s = "" || String.lowercase_ascii ref_s = "none")
  in
  let api_key =
    if not requires_auth then None
    else if String.length ref_s > 4 && String.sub ref_s 0 4 = "env:" then
      let env_name = String.sub ref_s 4 (String.length ref_s - 4) in
      match Sys.getenv_opt env_name with
      | Some v when String.trim v <> "" -> Some (String.trim v)
      | _ -> None
    else None
  in
  let eff_model =
    match Sys.getenv_opt "LACCOLITH_MODEL" with
    | Some m when String.trim m <> "" -> String.trim m
    | _ -> model
  in
  {
    name;
    dialect = dialect_t;
    base_url = clean_base;
    url = endpoint_url ~dialect:dialect_t ~base_url:clean_base ~model:eff_model;
    model = eff_model;
    credential_source = if requires_auth then ref_s else "none (local)";
    api_key;
    requires_auth;
    store_remote = false;
  }

let resolve_default_route () =
  match Sys.getenv_opt "COMMANDCODE_API_KEY" with
  | Some key when String.trim key <> "" ->
      let base_url =
        Option.value ~default:"https://api.commandcode.ai/provider/v1"
          (Sys.getenv_opt "LACCOLITH_BASE_URL")
        |> strip_trailing_slash
      in
      let model =
        match Sys.getenv_opt "LACCOLITH_MODEL" with
        | Some m when String.trim m <> "" -> String.trim m
        | _ -> (
            match Sys.getenv_opt "COMMANDCODE_MODEL" with
            | Some m when String.trim m <> "" -> String.trim m
            | _ -> "auto")
      in
      {
        name = "commandcode";
        dialect = Providers.Openai_chat_completions;
        base_url;
        url = base_url ^ "/chat/completions";
        model;
        credential_source = "env:COMMANDCODE_API_KEY";
        api_key = Some (String.trim key);
        requires_auth = true;
        store_remote = false;
      }
  | _ -> (
      match Sys.getenv_opt "ANTHROPIC_API_KEY" with
      | Some key when String.trim key <> "" ->
          let base_url = "https://api.anthropic.com/v1" in
          {
            name = "anthropic-native";
            dialect = Providers.Anthropic_messages;
            base_url;
            url = base_url ^ "/messages";
            model =
              Option.value ~default:"claude-sonnet-4-20250514"
                (Sys.getenv_opt "LACCOLITH_MODEL");
            credential_source = "env:ANTHROPIC_API_KEY";
            api_key = Some (String.trim key);
            requires_auth = true;
            store_remote = false;
          }
      | _ -> (
          match Sys.getenv_opt "OPENAI_API_KEY" with
          | Some key when String.trim key <> "" ->
              let base_url = "https://api.openai.com/v1" in
              {
                name = "openai-responses";
                dialect = Providers.Openai_responses;
                base_url;
                url = base_url ^ "/responses";
                model =
                  Option.value ~default:"gpt-5"
                    (Sys.getenv_opt "LACCOLITH_MODEL");
                credential_source = "env:OPENAI_API_KEY";
                api_key = Some (String.trim key);
                requires_auth = true;
                store_remote = false;
              }
          | _ -> (
              match Sys.getenv_opt "GEMINI_API_KEY" with
              | Some key when String.trim key <> "" ->
                  let base_url =
                    "https://generativelanguage.googleapis.com/v1beta"
                  in
                  let model =
                    Option.value ~default:"gemini-2.5-pro"
                      (Sys.getenv_opt "LACCOLITH_MODEL")
                  in
                  {
                    name = "gemini-native";
                    dialect = Providers.Google_gemini;
                    base_url;
                    url =
                      endpoint_url ~dialect:Providers.Google_gemini ~base_url
                        ~model;
                    model;
                    credential_source = "env:GEMINI_API_KEY";
                    api_key = Some (String.trim key);
                    requires_auth = true;
                    store_remote = false;
                  }
              | _ -> (
                  match Sys.getenv_opt "OPENROUTER_API_KEY" with
                  | Some key when String.trim key <> "" ->
                      let base_url = "https://openrouter.ai/api/v1" in
                      {
                        name = "openrouter";
                        dialect = Providers.Openai_chat_completions;
                        base_url;
                        url = base_url ^ "/chat/completions";
                        model =
                          Option.value ~default:"anthropic/claude-sonnet-4"
                            (Sys.getenv_opt "LACCOLITH_MODEL");
                        credential_source = "env:OPENROUTER_API_KEY";
                        api_key = Some (String.trim key);
                        requires_auth = true;
                        store_remote = false;
                      }
                  | _ -> (
                      match Sys.getenv_opt "OLLAMA_HOST" with
                      | Some host when String.trim host <> "" ->
                          let base_url =
                            strip_trailing_slash (String.trim host) ^ "/v1"
                          in
                          {
                            name = "ollama-local";
                            dialect = Providers.Openai_chat_completions;
                            base_url;
                            url = base_url ^ "/chat/completions";
                            model =
                              Option.value ~default:"qwen2.5-coder:14b"
                                (Sys.getenv_opt "LACCOLITH_MODEL");
                            credential_source = "none (local)";
                            api_key = None;
                            requires_auth = false;
                            store_remote = false;
                          }
                      | _ ->
                          {
                            name = "unconfigured";
                            dialect = Providers.Openai_responses;
                            base_url = "https://api.openai.com/v1";
                            url = "https://api.openai.com/v1/responses";
                            model = "none";
                            credential_source =
                              "none (set COMMANDCODE_API_KEY, ANTHROPIC_API_KEY, OPENAI_API_KEY, GEMINI_API_KEY, OPENROUTER_API_KEY, or OLLAMA_HOST)";
                            api_key = None;
                            requires_auth = true;
                            store_remote = false;
                          })))))

let route_is_ready (r : resolved_route) =
  (not r.requires_auth) || Option.is_some r.api_key

let capabilities_of_route (r : resolved_route) =
  let losses = ref [] in
  let is_local =
    contains_ci ~needle:"127.0.0.1" r.base_url
    || contains_ci ~needle:"localhost" r.base_url
  in
  let is_anthropic_compat =
    r.dialect = Providers.Openai_chat_completions
    && (contains_ci ~needle:"anthropic" r.base_url
       || contains_ci ~needle:"anthropic-compat" r.name)
  in
  if is_anthropic_compat then
    losses :=
      "Anthropic OpenAI-compat loses explicit cache_control ephemeral breakpoints (prefer dialect=anthropic_messages)"
      :: !losses;
  if is_local then
    losses :=
      "Local OpenAI-compatible runtime may omit server-side prompt cache accounting"
      :: !losses;
  if r.dialect = Providers.Openai_chat_completions then
    losses :=
      "Chat Completions dialect does not support Responses store:false flag"
      :: !losses;
  {
    supports_prompt_caching =
      r.dialect = Providers.Anthropic_messages
      || r.dialect = Providers.Openai_responses
      || r.dialect = Providers.Google_gemini;
    supports_tool_calling = true;
    supports_remote_store_off = r.dialect = Providers.Openai_responses;
    requires_auth = r.requires_auth;
    feature_losses = List.rev !losses;
  }

let dialect_to_string = function
  | Providers.Openai_responses -> "openai_responses"
  | Providers.Openai_chat_completions -> "openai_chat_completions"
  | Providers.Anthropic_messages -> "anthropic_messages"
  | Providers.Google_gemini -> "google_gemini"

let redacted_summary (r : resolved_route) =
  Printf.sprintf
    "route=%s dialect=%s model=%s endpoint=%s credential=%s configured=%b remote_store=%b"
    r.name (dialect_to_string r.dialect) r.model r.url r.credential_source
    (route_is_ready r) r.store_remote

let extract_field_strings ~key json =
  let pat = Printf.sprintf {|"%s"|} key in
  let plen = String.length pat in
  let jlen = String.length json in
  let rec find i acc =
    if i + plen > jlen then List.rev acc
    else if String.sub json i plen = pat then
      let rec skip j =
        if j < jlen && (json.[j] = ' ' || json.[j] = '\t' || json.[j] = ':')
        then skip (j + 1)
        else j
      in
      let start = skip (i + plen) in
      if start < jlen && json.[start] = '"' then
        match String.index_from_opt json (start + 1) '"' with
        | Some stop ->
            let id = String.sub json (start + 1) (stop - start - 1) in
            let acc =
              if id <> "" && not (List.mem id acc) then id :: acc else acc
            in
            find (stop + 1) acc
        | None -> List.rev acc
      else find (i + 1) acc
    else find (i + 1) acc
  in
  find 0 []

let extract_model_ids json =
  match extract_field_strings ~key:"id" json with
  | [] ->
      (* Google Gemini /models returns "name": "models/gemini-..." *)
      extract_field_strings ~key:"name" json
      |> List.filter_map (fun s ->
             if String.length s > 7 && String.sub s 0 7 = "models/" then
               Some (String.sub s 7 (String.length s - 7))
             else None)
  | ids -> ids

let build_headers (r : resolved_route) =
  let key = Option.value ~default:"" r.api_key in
  let base =
    [ "Content-Type: application/json"; "Accept: text/event-stream" ]
  in
  let auth =
    if not r.requires_auth then []
    else
      match r.dialect with
      | Providers.Openai_responses | Providers.Openai_chat_completions ->
          if contains_ci ~needle:"azure" r.base_url then [ "api-key: " ^ key ]
          else [ "Authorization: Bearer " ^ key ]
      | Providers.Anthropic_messages ->
          [ "anthropic-version: 2023-06-01"; "x-api-key: " ^ key ]
      | Providers.Google_gemini -> [ "x-goog-api-key: " ^ key ]
  in
  Array.of_list (base @ auth)

let fetch_models (r : resolved_route) =
  if not (route_is_ready r) then Error "route_unconfigured"
  else
    let key = Option.value ~default:"" r.api_key in
    let headers =
      if not r.requires_auth then [||]
      else
        match r.dialect with
        | Providers.Anthropic_messages ->
            [| "anthropic-version: 2023-06-01"; "x-api-key: " ^ key |]
        | Providers.Google_gemini -> [| "x-goog-api-key: " ^ key |]
        | Providers.Openai_responses | Providers.Openai_chat_completions ->
            if contains_ci ~needle:"azure" r.base_url then
              [| "api-key: " ^ key |]
            else [| "Authorization: Bearer " ^ key |]
    in
    let res =
      Laccolith_sys.Http.get ~url:(r.base_url ^ "/models") ~headers
        ~timeout_ms:15000
    in
    if res.curl_code <> 0 then
      Error (Printf.sprintf "transport_error(%s)" res.error_message)
    else if res.http_status < 200 || res.http_status >= 300 then
      Error (Printf.sprintf "http_%d: %s" res.http_status res.body)
    else Ok (extract_model_ids res.body)

let transcript_to_messages ~suffix_text transcript =
  let items =
    List.map
      (function
        | User_msg s -> ("user", s)
        | Assistant_msg s -> ("assistant", s)
        | Tool_exchange { tool_name; arguments; result; _ } ->
            ( "user",
              Printf.sprintf "[tool:%s args=%s]\n%s" tool_name arguments result
            ))
      transcript
  in
  if String.trim suffix_text = "" then items
  else
    match List.rev items with
    | ("user", last) :: rest ->
        List.rev (("user", last ^ "\n\n" ^ suffix_text) :: rest)
    | _ -> items @ [ ("user", suffix_text) ]

let build_openai_responses_body ~model ~store_remote ~compiled =
  let msgs =
    transcript_to_messages ~suffix_text:compiled.suffix_text compiled.transcript
  in
  let input_json =
    msgs
    |> List.map (fun (role, content) ->
           Printf.sprintf {|{"role":"%s","content":"%s"}|} role
             (json_escape content))
    |> String.concat ","
  in
  Printf.sprintf
    {|{"model":"%s","stream":true,"store":%b,"instructions":"%s","input":[%s]}|}
    (json_escape model) store_remote
    (json_escape compiled.prefix_text)
    input_json

let builtin_tools_json =
  {|[{"type":"function","function":{"name":"read_file","description":"Read a workspace file via openat/O_NOFOLLOW","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}},{"type":"function","function":{"name":"list_dir","description":"List entries in a workspace directory","parameters":{"type":"object","properties":{"path":{"type":"string"}}}}},{"type":"function","function":{"name":"edit_file","description":"Apply an exact search/replace edit to a workspace file","parameters":{"type":"object","properties":{"path":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"}},"required":["path","old_text","new_text"]}}},{"type":"function","function":{"name":"create_file","description":"Create or write a new workspace file atomically","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}},{"type":"function","function":{"name":"delete_file","description":"Delete a workspace file (archiving its preimage in CAS)","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}},{"type":"function","function":{"name":"move_file","description":"Move/rename a workspace file atomically","parameters":{"type":"object","properties":{"src":{"type":"string"},"dst":{"type":"string"}},"required":["src","dst"]}}},{"type":"function","function":{"name":"glob","description":"List workspace files respecting .gitignore","parameters":{"type":"object","properties":{"pattern":{"type":"string"}}}}},{"type":"function","function":{"name":"grep","description":"Search workspace files for a substring","parameters":{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}}},{"type":"function","function":{"name":"outline","description":"Extract structural symbols from a workspace file","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}},{"type":"function","function":{"name":"run_command","description":"Run a bounded command in the workspace","parameters":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}}}]|}

let build_openai_chat_body ?(include_tools = false) ~model ~compiled () =
  let msgs =
    ref
      [
        Printf.sprintf {|{"role":"system","content":"%s"}|}
          (json_escape compiled.prefix_text);
      ]
  in
  List.iter
    (function
      | User_msg s ->
          msgs :=
            Printf.sprintf {|{"role":"user","content":"%s"}|} (json_escape s)
            :: !msgs
      | Assistant_msg s ->
          msgs :=
            Printf.sprintf {|{"role":"assistant","content":"%s"}|}
              (json_escape s)
            :: !msgs
      | Tool_exchange { call_id; tool_name; arguments; result } ->
          let cid = Laccolith_core.Types.Id.to_string call_id in
          let assistant_tc =
            Printf.sprintf
              {|{"role":"assistant","content":null,"tool_calls":[{"id":"%s","type":"function","function":{"name":"%s","arguments":"%s"}}]}|}
              (json_escape cid) (json_escape tool_name) (json_escape arguments)
          in
          let tool_res =
            Printf.sprintf {|{"role":"tool","tool_call_id":"%s","content":"%s"}|}
              (json_escape cid) (json_escape result)
          in
          msgs := tool_res :: assistant_tc :: !msgs)
    compiled.transcript;
  let msgs_json = String.concat "," (List.rev !msgs) in
  if include_tools then
    Printf.sprintf {|{"model":"%s","stream":true,"tools":%s,"messages":[%s]}|}
      (json_escape model) builtin_tools_json msgs_json
  else
    Printf.sprintf {|{"model":"%s","stream":true,"messages":[%s]}|}
      (json_escape model) msgs_json

let build_anthropic_messages_body ~model ~max_tokens ~compiled =
  let msgs =
    transcript_to_messages ~suffix_text:compiled.suffix_text compiled.transcript
  in
  let msgs_json =
    msgs
    |> List.map (fun (role, content) ->
           Printf.sprintf {|{"role":"%s","content":"%s"}|} role
             (json_escape content))
    |> String.concat ","
  in
  Printf.sprintf
    {|{"model":"%s","max_tokens":%d,"stream":true,"system":[{"type":"text","text":"%s","cache_control":{"type":"ephemeral"}}],"messages":[%s]}|}
    (json_escape model) max_tokens
    (json_escape compiled.prefix_text)
    msgs_json

let build_gemini_body ~compiled =
  let msgs =
    transcript_to_messages ~suffix_text:compiled.suffix_text compiled.transcript
  in
  let contents_json =
    msgs
    |> List.map (fun (role, content) ->
           let g_role = if role = "assistant" then "model" else "user" in
           Printf.sprintf {|{"role":"%s","parts":[{"text":"%s"}]}|} g_role
             (json_escape content))
    |> String.concat ","
  in
  Printf.sprintf
    {|{"systemInstruction":{"parts":[{"text":"%s"}]},"contents":[%s]}|}
    (json_escape compiled.prefix_text)
    contents_json

let build_request_body ?(include_tools = false) (r : resolved_route) ~compiled =
  match r.dialect with
  | Providers.Openai_responses ->
      build_openai_responses_body ~model:r.model ~store_remote:r.store_remote
        ~compiled
  | Providers.Openai_chat_completions ->
      build_openai_chat_body ~include_tools ~model:r.model ~compiled ()
  | Providers.Anthropic_messages ->
      build_anthropic_messages_body ~model:r.model ~max_tokens:4096 ~compiled
  | Providers.Google_gemini -> build_gemini_body ~compiled
