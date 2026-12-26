open Laccolith_agents.Context_compiler

type resolved_route = {
  name : string;
  dialect : Providers.dialect;
  base_url : string;
  url : string;
  model : string;
  credential_source : string;
  api_key : string option;
  store_remote : bool;
}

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

let route_of_user_config ~name ~dialect ~base_url ~model ~credential_ref =
  let dialect_t, path_suffix =
    match String.lowercase_ascii (String.trim dialect) with
    | "openai_chat_completions" | "openai-compatible" ->
        (Providers.Openai_chat_completions, "/chat/completions")
    | "anthropic_messages" | "anthropic" ->
        (Providers.Anthropic_messages, "/messages")
    | _ -> (Providers.Openai_responses, "/responses")
  in
  let clean_base = strip_trailing_slash (String.trim base_url) in
  let api_key =
    let ref_s = String.trim credential_ref in
    if String.length ref_s > 4 && String.sub ref_s 0 4 = "env:" then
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
    url = clean_base ^ path_suffix;
    model = eff_model;
    credential_source = credential_ref;
    api_key;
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
                  "none (set COMMANDCODE_API_KEY, ANTHROPIC_API_KEY, or OPENAI_API_KEY)";
                api_key = None;
                store_remote = false;
              }))

let dialect_to_string = function
  | Providers.Openai_responses -> "openai_responses"
  | Providers.Openai_chat_completions -> "openai_chat_completions"
  | Providers.Anthropic_messages -> "anthropic_messages"

let redacted_summary r =
  Printf.sprintf
    "route=%s dialect=%s model=%s endpoint=%s credential=%s configured=%b remote_store=%b"
    r.name (dialect_to_string r.dialect) r.model r.url r.credential_source
    (Option.is_some r.api_key) r.store_remote

let extract_model_ids json =
  let pat = {|"id"|} in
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
            let acc = if id <> "" && not (List.mem id acc) then id :: acc else acc in
            find (stop + 1) acc
        | None -> List.rev acc
      else find (i + 1) acc
    else find (i + 1) acc
  in
  find 0 []

let build_headers r =
  let key = Option.value ~default:"" r.api_key in
  match r.dialect with
  | Providers.Openai_responses | Providers.Openai_chat_completions ->
      [|
        "Content-Type: application/json";
        "Accept: text/event-stream";
        "Authorization: Bearer " ^ key;
      |]
  | Providers.Anthropic_messages ->
      [|
        "Content-Type: application/json";
        "Accept: text/event-stream";
        "anthropic-version: 2023-06-01";
        "x-api-key: " ^ key;
      |]

let fetch_models r =
  match r.api_key with
  | None -> Error "route_unconfigured"
  | Some key ->
      let headers =
        match r.dialect with
        | Providers.Anthropic_messages ->
            [| "anthropic-version: 2023-06-01"; "x-api-key: " ^ key |]
        | Providers.Openai_responses | Providers.Openai_chat_completions ->
            [| "Authorization: Bearer " ^ key |]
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
  let msgs = ref [ Printf.sprintf {|{"role":"system","content":"%s"}|} (json_escape compiled.prefix_text) ] in
  List.iter
    (function
      | User_msg s ->
          msgs := Printf.sprintf {|{"role":"user","content":"%s"}|} (json_escape s) :: !msgs
      | Assistant_msg s ->
          msgs := Printf.sprintf {|{"role":"assistant","content":"%s"}|} (json_escape s) :: !msgs
      | Tool_exchange { call_id; tool_name; arguments; result } ->
          let cid = Laccolith_core.Types.Id.to_string call_id in
          let assistant_tc =
            Printf.sprintf
              {|{"role":"assistant","content":null,"tool_calls":[{"id":"%s","type":"function","function":{"name":"%s","arguments":"%s"}}]}|}
              (json_escape cid) (json_escape tool_name) (json_escape arguments)
          in
          let tool_res =
            Printf.sprintf
              {|{"role":"tool","tool_call_id":"%s","content":"%s"}|}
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

let build_request_body ?(include_tools = false) r ~compiled =
  match r.dialect with
  | Providers.Openai_responses ->
      build_openai_responses_body ~model:r.model ~store_remote:r.store_remote
        ~compiled
  | Providers.Openai_chat_completions ->
      build_openai_chat_body ~include_tools ~model:r.model ~compiled ()
  | Providers.Anthropic_messages ->
      build_anthropic_messages_body ~model:r.model ~max_tokens:4096 ~compiled
