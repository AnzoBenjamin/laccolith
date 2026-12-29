open Laccolith_agents.Context_compiler
open Providers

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

type model_metadata = {
  id : string;
  context_window_tokens : int option;
  max_input_tokens : int option;
  max_output_tokens : int option;
  input_price : string option;
  output_price : string option;
  input_modalities : string list option;
  output_modalities : string list option;
  tool_calling : bool option;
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
      description = "OpenAI Responses API native (store:false)";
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
      dialect = "openai_responses";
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
      preset_name = "lmstudio-native";
      dialect = "lmstudio_native";
      base_url = "http://127.0.0.1:1234";
      default_model = "local-model";
      credential_ref = "none";
      description = "LM Studio native REST adapter (keyless loopback)";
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

(* Recognize only known endpoints of validated routes. Neither the route's
   display name nor a word in its path determines its authentication scheme. *)
type endpoint = Azure_openai | Anthropic | Openrouter | Loopback | Other

let valid_resource label =
  let n = String.length label in
  n > 0 && n <= 63 && label.[0] <> '-' && label.[n-1] <> '-'
  && String.for_all (function 'a'..'z' | '0'..'9' | '-' -> true | _ -> false) label

let loopback authority =
  List.exists (fun host ->
    let prefix = host ^ ":" in
    authority = host || (String.starts_with ~prefix authority &&
      let n = String.length prefix in
      let port = String.sub authority n (String.length authority - n) in
      String.for_all (function '0'..'9' -> true | _ -> false) port &&
      match int_of_string_opt port with Some p -> p > 0 && p <= 65535 | None -> false))
    ["127.0.0.1"; "localhost"; "[::1]"]

let endpoint base_url =
  match String.split_on_char '/' base_url with
  | ("https:" | "http:" as scheme) :: "" :: authority :: path ->
      let authority = String.lowercase_ascii authority in
      if loopback authority then Loopback
      else if scheme <> "https:" then Other
      else
        let host = if String.ends_with ~suffix:":443" authority then
            String.sub authority 0 (String.length authority - 4) else authority in
        (match String.split_on_char '.' host, path with
         | [resource; "openai"; "azure"; "com"], ["openai"; "v1"]
             when valid_resource resource -> Azure_openai
         | ["api"; "anthropic"; "com"], ["v1"] -> Anthropic
         | ["openrouter"; "ai"], _ -> Openrouter
         | _ -> Other)
  | _ -> Other

(* A key in the environment supplies a selected route, not a destination.
   In particular, removing the final route must leave the client offline. *)
let unconfigured = {
  name="unconfigured"; dialect=Providers.Openai_responses;
  base_url=""; url=""; model="none"; credential_source="none";
  api_key=None; requires_auth=true; store_remote=false;
}

let route_is_ready (r : resolved_route) =
  if r.dialect = Providers.Bedrock_converse then
    (Option.is_some r.api_key && Option.fold ~none:false ~some:(fun s -> String.trim s <> "") (Sys.getenv_opt "AWS_SECRET_ACCESS_KEY"))
  else (not r.requires_auth) || Option.is_some r.api_key

let capabilities_of_route (r : resolved_route) =
  let losses = ref [] in
  let profile = endpoint r.base_url in
  if r.dialect = Providers.Openai_chat_completions && profile = Anthropic then
    losses :=
      "Anthropic OpenAI-compat loses explicit cache_control ephemeral breakpoints (prefer dialect=anthropic_messages)"
      :: !losses;
  if profile = Loopback && List.mem r.dialect [Providers.Openai_chat_completions; Openai_responses] then
    losses :=
      "Local OpenAI-compatible runtime may omit server-side prompt cache accounting"
      :: !losses;
  if r.dialect = Providers.Lmstudio_native then
    losses := "LM Studio REST v1 accepts a single user input. Custom tools and transcript history are unavailable." :: !losses;
  if r.dialect = Providers.Openai_chat_completions then
    losses :=
      "Chat Completions dialect does not support Responses store:false flag"
      :: !losses;
  {
    supports_prompt_caching =
      r.dialect = Providers.Anthropic_messages
      || r.dialect = Providers.Openai_responses
      || r.dialect = Providers.Google_gemini
      || r.dialect = Providers.Vertex_gemini;
    supports_tool_calling = r.dialect <> Providers.Lmstudio_native;
    supports_remote_store_off = r.dialect = Providers.Lmstudio_native ||
      (r.dialect = Providers.Openai_responses && profile <> Openrouter);
    requires_auth = r.requires_auth;
    feature_losses = List.rev !losses;
  }

let dialect_to_string = function
  | Providers.Openai_responses -> "openai_responses"
  | Providers.Openai_chat_completions -> "openai_chat_completions"
  | Providers.Anthropic_messages -> "anthropic_messages"
  | Providers.Google_gemini -> "google_gemini"
  | Providers.Vertex_gemini -> "vertex_gemini"
  | Providers.Lmstudio_native -> "lmstudio_native"
  | Providers.Bedrock_converse -> "bedrock_converse"
  | Providers.Supervised_cli -> "supervised_cli"

let credential_kind (r : resolved_route) =
  if not r.requires_auth then "none"
  else if String.starts_with ~prefix:"env:" r.credential_source then "env"
  else if String.starts_with ~prefix:"keychain:" r.credential_source then "keychain (unavailable)"
  else "unavailable"

let redacted_summary (r : resolved_route) =
  Printf.sprintf
    "route=%s dialect=%s model=%s endpoint=%s credential=%s configured=%b remote_store=%b"
    r.name (dialect_to_string r.dialect) r.model r.base_url (credential_kind r)
    (route_is_ready r) r.store_remote

let model_field key = function
  | `Assoc fields -> Option.value ~default:`Null (List.assoc_opt key fields)
  | _ -> `Null

let first_int fields =
  let rec find = function
    | [] -> None
    | `Int n :: _ when n > 0 && n <= 10_000_000 -> Some n
    | `String s :: rest when String.length s <= 8 &&
        String.for_all (function '0'..'9' -> true | _ -> false) s ->
        (match int_of_string_opt s with
         | Some n when n > 0 && n <= 10_000_000 -> Some n
         | _ -> find rest)
    | _ :: rest -> find rest in
  find fields

let optional_string keys obj =
  let rec find = function
    | [] -> None
    | `String s :: _ when String.trim s <> "" -> Some (String.trim s)
    | `Int n :: _ -> Some (string_of_int n)
    | `Float n :: _ when Float.is_finite n -> Some (Printf.sprintf "%.12g" n)
    | _ :: rest -> find rest in
  find (List.map (fun key -> model_field key obj) keys)

let optional_strings keys obj =
  let rec find = function
    | [] -> None
    | `List values :: _ ->
        let strings = List.filter_map (function `String s when s <> "" -> Some s | _ -> None) values in
        if strings = [] then None else Some strings
    | _ :: rest -> find rest in
  find (List.map (fun key -> model_field key obj) keys)

let model_id ~gemini_names obj =
  (* IDs are opaque. Only Gemini's resource name is relative to /models/. *)
  let id = match model_field "id" obj, model_field "name" obj with
    | `String id, _ -> id
    | `Null, `String name when gemini_names && String.starts_with ~prefix:"models/" name ->
        String.sub name 7 (String.length name - 7)
    | `Null, `String name -> name
    | _ -> "" in
  if String.trim id = "" || String.exists (fun c -> c < ' ') id then None else Some id

let metadata_of_model ~gemini_names obj =
  match model_id ~gemini_names obj with
  | None -> None
  | Some id ->
      let top = model_field "top_provider" obj in
      let limit = model_field "limit" obj in
      let pricing = model_field "pricing" obj in
      let architecture = model_field "architecture" obj in
      let supported = optional_strings ["supported_parameters"] obj in
      let tool_calling = match model_field "supports_tools" obj, model_field "tool_call" obj with
        | `Bool value, _ | _, `Bool value -> Some value
        | _ when Option.fold ~none:false ~some:(List.exists (fun s ->
            s = "tools" || s = "tool_choice" || s = "function_calling")) supported -> Some true
        | _ -> None in
      Some {
        id;
        context_window_tokens = first_int [
          model_field "context_length" obj; model_field "context_window" obj;
          model_field "context_window_tokens" obj; model_field "contextWindow" obj;
          model_field "max_context_length" obj; model_field "max_model_len" obj;
          model_field "context" limit;
          model_field "context_length" top];
        max_input_tokens = first_int [
          model_field "max_input_tokens" obj; model_field "input_token_limit" obj;
          model_field "inputTokenLimit" obj; model_field "maxInputTokens" obj;
          model_field "input" limit];
        max_output_tokens = first_int [
          model_field "max_output_tokens" obj; model_field "max_completion_tokens" obj;
          model_field "outputTokenLimit" obj; model_field "output_token_limit" obj;
          model_field "maxOutputTokens" obj; model_field "maxTokens" obj;
          model_field "output" limit; model_field "max_completion_tokens" top];
        input_price = optional_string ["prompt"] pricing;
        output_price = optional_string ["completion"] pricing;
        input_modalities = optional_strings ["input_modalities"] architecture;
        output_modalities = optional_strings ["output_modalities"] architecture;
        tool_calling;
      }

let lmstudio_model row =
  match model_field "type" row, model_field "key" row with
  | `String "llm", `String key ->
      let loaded = match model_field "loaded_instances" row with
        | `List instances -> List.map (fun entry ->
            model_field "config" entry |> model_field "context_length") instances
        | _ -> [] in
      let limits = List.filter_map (fun value -> first_int [value])
        (model_field "max_context_length" row :: loaded) in
      let limit = match limits with [] -> None | h::t -> Some (List.fold_left min h t) in
      Option.map (fun m -> {m with tool_calling=Some false; context_window_tokens=limit})
        (metadata_of_model ~gemini_names:false (`Assoc ["id",`String key]))
  | _ -> None

let extract_model_catalog ?dialect json =
  let open Yojson.Basic.Util in
  try
    let obj = Stream_json.parse json in
    if dialect=Some Lmstudio_native then List.filter_map lmstudio_model (member "models" obj |> to_list)
    else let gemini_names, rows = match member "data" obj with
      | `List rows -> false, rows
      | _ -> true, (member "models" obj |> to_list) in
    let gemini_names = match dialect with
      | Some d -> d = Providers.Google_gemini || d = Providers.Vertex_gemini
      | None -> gemini_names in
    List.filter_map (metadata_of_model ~gemini_names) rows
  with Stream_json.Malformed | Type_error _ -> []

let extract_model_ids json = List.map (fun m -> m.id) (extract_model_catalog json)

type model_details = {
  context : int option;
  output : int option;
  tools : bool option;
  estimated : bool;
}

(* Keep guesses out of request encoding and tool admission. An independent
   input ceiling already defines the budget, even without a shared window. *)
let model_details m =
  let reported = {context=m.context_window_tokens; output=m.max_output_tokens;
                  tools=m.tool_calling; estimated=false} in
  match m.context_window_tokens, m.max_input_tokens with
  | None, None ->
      (match Model_reference.find m.id with
       | None -> reported
       | Some r ->
           {context=Some r.context;
            output=Some (Option.value ~default:r.output m.max_output_tokens);
            tools=Some (Option.value ~default:r.tools m.tool_calling);
            estimated=true})
  | _ -> reported

let anthropic_default_output = 4096

(* Anthropic requires an explicit max_tokens. Use the same allowance when
   reserving a share of a combined window and when encoding that request.
   Other dialects retain their native defaults on the wire. *)
let output_allowance ?dialect metadata =
  let output = match dialect with
    | Some Providers.Anthropic_messages ->
        Some (min anthropic_default_output
                (Option.value ~default:anthropic_default_output metadata.max_output_tokens))
    | _ -> (match metadata.max_output_tokens, metadata.context_window_tokens with
        | None,Some _ -> Some 4096
        | explicit,_ -> explicit) in
  match output, metadata.context_window_tokens with
  | Some n, Some window -> Some (min n (max 1 (window / 2)))
  | _ -> output

let model_input_budget_tokens ?dialect metadata =
  let details = model_details metadata in
  let metadata = {metadata with context_window_tokens=details.context;
                                max_output_tokens=details.output} in
  let remaining = Option.map (fun window ->
    window - Option.value ~default:0 (output_allowance ?dialect metadata))
    metadata.context_window_tokens in
  (* A separate input ceiling already excludes output. Apply estimator
     headroom once, after choosing the tighter applicable constraint. *)
  let limit = match remaining, metadata.max_input_tokens with
    | Some a, Some b -> Some (min a b)
    | None, input -> input
    | combined, None -> combined in
  Option.map (fun n -> n * 9 / 10) limit

let request_input_budget_tokens (route : resolved_route) metadata =
  Option.bind metadata (model_input_budget_tokens ~dialect:route.dialect)

let find_model_metadata catalog id = List.find_opt (fun m -> m.id = id) catalog

let native_tools (dialect : Providers.dialect) =
  let open Laccolith_core.Tool_registry in
  let strings xs = `List (List.map (fun s -> `String s) xs) in
  let rec property_schema = function
    | String -> ["type", `String "string"]
    | Enum xs -> ["type", `String "string"; "enum", strings xs]
    | Object_array fields ->
        let required = List.filter_map (fun f -> if f.required then Some f.key else None) fields in
        ["type", `String "array"; "items", `Assoc (
          ["type", `String "object";
           "properties", `Assoc (List.map (fun f -> f.key, `Assoc (property_schema f.kind)) fields)]
          @ (if dialect = Google_gemini || dialect = Vertex_gemini then [] else ["additionalProperties", `Bool false])
          @ (if required=[] then [] else ["required", strings required]))] in
  let property field = field.key, `Assoc (property_schema field.kind) in
  let declaration schema =
    let required = List.filter_map (fun f -> if f.required then Some f.key else None) schema.fields in
    (* Gemini's parameters use a subset of OpenAPI, not full JSON Schema.
       The host enforces closed objects regardless of wire support. *)
    let closed = if dialect = Google_gemini || dialect = Vertex_gemini then [] else ["additionalProperties", `Bool false] in
    let params = `Assoc (["type", `String "object";
      "properties", `Assoc (List.map property schema.fields)] @ closed @
      (if required = [] then [] else ["required", strings required])) in
    let key = if dialect = Anthropic_messages then "input_schema" else "parameters" in
    let fn = ["name", `String schema.name; "description", `String schema.description; key, params] in
    match dialect with
    | Openai_responses -> `Assoc (("type", `String "function") :: fn)
    | Openai_chat_completions -> `Assoc ["type", `String "function"; "function", `Assoc fn]
    | Anthropic_messages | Google_gemini | Vertex_gemini -> `Assoc fn
    | Bedrock_converse ->
        `Assoc ["toolSpec", `Assoc ["name", `String schema.name; "description", `String schema.description;
          "inputSchema", `Assoc ["json", params]]]
    | Lmstudio_native | Supervised_cli -> `Assoc ["type",`String "function"; "function", `Assoc fn]
  in
  let declarations = `List (List.map declaration schemas) in
  match dialect with
  | Google_gemini | Vertex_gemini -> `List [`Assoc ["functionDeclarations", declarations]]
  | _ -> declarations

let native_history dialect compiled =
  let open Laccolith_core.Types in
  let message role content = `Assoc ["role",`String role;"content",content] in
  let parts role blocks = `Assoc ["role",`String role;"parts",`List blocks] in
  let plain role text = match dialect with
    | Google_gemini | Vertex_gemini -> parts (if role="assistant" then "model" else role)
        [`Assoc ["text",`String text]]
    | Bedrock_converse -> message role (`List [`Assoc ["text", `String text]])
    | _ -> message role (`String text)
  in
  (* Step_boundary is a journal projection marker, never provider content.
     Only the exchanges inside a single model step form one tool batch. *)
  let rec group text calls results = function
    | Tool_exchange {call_id;tool_name;arguments;result} :: tail ->
        let id = `String (Id.to_string call_id) and name = `String tool_name in
        let input = Yojson.Basic.from_string arguments in
        let output = `String result in
        let call, response = match dialect with
          | Anthropic_messages ->
              `Assoc ["type",`String "tool_use";"id",id;"name",name;"input",input],
              `Assoc ["type",`String "tool_result";"tool_use_id",id;"content",output]
          | Google_gemini | Vertex_gemini ->
              `Assoc ["functionCall",`Assoc ["id",id;"name",name;"args",input]],
              `Assoc ["functionResponse",`Assoc ["id",id;"name",name;"response",`Assoc ["result",output]]]
          | Openai_responses ->
              `Assoc ["type",`String "function_call";"call_id",id;"name",name;"arguments",`String arguments],
              `Assoc ["type",`String "function_call_output";"call_id",id;"output",output]
          | Bedrock_converse ->
              `Assoc ["toolUse", `Assoc ["toolUseId",id;"name",name;"input",input]],
              `Assoc ["toolResult", `Assoc ["toolUseId",id;"content",`List [`Assoc ["text",output]]]]
          | Openai_chat_completions | Lmstudio_native | Supervised_cli ->
              `Assoc ["id",id;"type",`String "function";"function",
                `Assoc ["name",name;"arguments",`String arguments]],
              `Assoc ["role",`String "tool";"tool_call_id",id;"content",output]
        in group text (call::calls) (response::results) tail
    | remaining ->
        let calls = List.rev calls and results = List.rev results in
        let prefix f = List.map f (Option.to_list text) in
        let batch = match dialect with
          | Anthropic_messages ->
              let content = prefix (fun t -> `Assoc ["type",`String "text";"text",`String t]) @ calls in
              [message "assistant" (`List content);message "user" (`List results)]
          | Google_gemini | Vertex_gemini ->
              let content = prefix (fun t -> `Assoc ["text",`String t]) @ calls in
              [parts "model" content;parts "user" results]
          | Openai_responses -> prefix (plain "assistant") @ calls @ results
          | Bedrock_converse ->
              let content = prefix (fun t -> `Assoc ["text",`String t]) @ calls in
              [message "assistant" (`List content);message "user" (`List results)]
          | Lmstudio_native | Supervised_cli | Openai_chat_completions ->
              let content = prefix (fun t -> "content",`String t) in
              `Assoc (["role",`String "assistant";"tool_calls",`List calls] @ content) :: results
        in batch @ history remaining
  and history = function
    | [] -> []
    | User_msg text :: tail -> plain "user" text :: history tail
    | Assistant_msg text :: Step_boundary :: (Tool_exchange _ :: _ as batch)
    | Assistant_msg text :: (Tool_exchange _ :: _ as batch) -> group (Some text) [] [] batch
    | Assistant_msg text :: tail -> plain "assistant" text :: history tail
    | Step_boundary :: tail -> history tail
    | Tool_exchange _ :: _ as all -> group None [] [] all
  in history compiled.transcript

let encode ?(include_tools=false) ?store_remote ?(max_tokens=anthropic_default_output)
    ?max_output_tokens ~model ~compiled dialect =
  let open Yojson.Basic in
  let history = native_history dialect compiled in
  let model = "model",`String model and stream = "stream",`Bool true in
  (* Ephemeral host metadata belongs after the stable system instructions.
     Appending it to the last user turn rewrites history on continuation. *)
  let system = `String (compiled.prefix_text ^ "\n" ^ compiled.suffix_text) in
  let fields = match dialect with
    | Openai_responses ->
        let fields = [model;stream;"instructions",system;"input",`List history] in
        let fields = Option.fold ~none:fields ~some:(fun n -> fields @ ["max_output_tokens",`Int n]) max_output_tokens in
        (match store_remote with None -> fields | Some store -> ("store",`Bool store)::fields)
    | Openai_chat_completions ->
        let sys = `Assoc ["role",`String "system";"content",system] in
        let fields = [model;stream;"messages",`List (sys::history)] in
        Option.fold ~none:fields ~some:(fun n -> fields @ ["max_completion_tokens",`Int n]) max_output_tokens
    | Anthropic_messages ->
        [model;stream;"max_tokens",`Int (Option.value ~default:max_tokens max_output_tokens);"messages",`List history;
         "system",`List [`Assoc ["type",`String "text";"text",system;
            "cache_control",`Assoc ["type",`String "ephemeral"]]]]
    | Google_gemini | Vertex_gemini ->
        let fields = ["systemInstruction",`Assoc ["parts",`List [`Assoc ["text",system]]];
         "contents",`List history] in
        Option.fold ~none:fields ~some:(fun n -> fields @ ["generationConfig",`Assoc ["maxOutputTokens",`Int n]]) max_output_tokens
    | Lmstudio_native ->
        let input = match compiled.transcript with
          | [User_msg text] -> `String text
          | _ -> invalid_arg "LM Studio native history unavailable" in
        let fields = [model;stream;"input",input;"system_prompt",system;"store",`Bool false] in
        Option.fold ~none:fields ~some:(fun n -> fields @ ["max_output_tokens",`Int n]) max_output_tokens
    | Bedrock_converse ->
        let fields = ["messages",`List history; "system",`List [`Assoc ["text",system]]] in
        Option.fold ~none:fields ~some:(fun n -> fields @ ["inferenceConfig",`Assoc ["maxTokens",`Int n]]) max_output_tokens
    | Supervised_cli ->
        let sys = `Assoc ["role",`String "system";"content",system] in
        let fields = [model;stream;"messages",`List (sys::history)] in
        Option.fold ~none:fields ~some:(fun n -> fields @ ["max_tokens",`Int n]) max_output_tokens
  in
  let fields = if not include_tools || dialect=Lmstudio_native then fields else
      let tools = "tools", native_tools dialect in
      match dialect with
      | Bedrock_converse -> ("toolConfig", `Assoc [tools]) :: fields
      | _ -> tools :: fields in
  to_string (`Assoc fields)

let build_openai_responses_body ~model ~store_remote ~compiled =
  encode ~model ~store_remote ~compiled Openai_responses

let build_openai_chat_body ?include_tools ~model ~compiled () =
  encode ?include_tools ~model ~compiled Openai_chat_completions

let build_anthropic_messages_body ~model ~max_tokens ~compiled =
  encode ~model ~max_tokens ~compiled Anthropic_messages

let build_gemini_body ~compiled = encode ~model:"" ~compiled Google_gemini

(* A single selection binds a dialect's endpoint, authentication, payload and
   transport decoder. Generation and discovery share authentication, but only
   generation signs a body and negotiates a stream. *)
type discovery = Http_catalog of string | Executable | No_catalog

type catalog_observation =
  | Catalog of {models:model_metadata list; media_type:string; version:string option}
  | Bridge_ready
  | Discovery_unavailable of string

module type Adapter = sig
  val discovery : discovery
  val url : base_url:string -> model:string -> string
  val headers : ?body:string -> resolved_route -> string array
  val catalog_headers : resolved_route -> string array
  val body : ?include_tools:bool -> ?metadata:model_metadata ->
    resolved_route -> compiled:compiled_prompt -> string
  val prepare : resolved_route -> body:string -> should_cancel:(unit -> bool) ->
    timeout_ms:int -> on_event:(normalized_event -> bool) -> Laccolith_sys.Http.stream_result
end

let bearer _ _ key = ["Authorization: Bearer " ^ key]
let openai_auth (route : resolved_route) body key =
  if endpoint route.base_url = Azure_openai then ["api-key: " ^ key]
  else bearer route body key

let bedrock_auth (route : resolved_route) body access_key =
  match body, Sys.getenv_opt "AWS_SECRET_ACCESS_KEY" with
  | Some body, Some secret when String.trim secret <> "" ->
      Sigv4.sign ~url:route.url ~body
        ~credentials:{Sigv4.access_key; secret_key=secret;
                      session_token=Sys.getenv_opt "AWS_SESSION_TOKEN"}
  | _ -> []

let adapter dialect =
  let bind ?(discovery=Http_catalog "/models") ?(extra=[]) ?(accept="text/event-stream") url auth =
    (module struct
      let discovery = discovery
      let url ~base_url ~model = url (strip_trailing_slash base_url) model
      let auth ?body (r : resolved_route) =
        match r.requires_auth, r.api_key with
        | true, Some key when r.url = url ~base_url:r.base_url ~model:r.model ->
            extra @ auth r body key
        | _ -> extra
      let headers ?body r =
        Array.of_list ("Content-Type: application/json" :: ("Accept: " ^ accept) :: auth ?body r)
      let catalog_headers r = Array.of_list ("Accept: application/json" :: auth r)
      let body ?include_tools ?metadata (r : resolved_route) ~compiled =
        let store_remote = if endpoint r.base_url = Openrouter then None else Some r.store_remote in
        let max_output_tokens = Option.bind metadata (output_allowance ~dialect) in
        encode ?include_tools ?store_remote ?max_output_tokens ~model:r.model ~compiled dialect
      let prepare (r : resolved_route) ~body =
        (* Sign and dispatch the same URL even after a model change. *)
        let url = url ~base_url:r.base_url ~model:r.model in
        let headers = headers ~body {r with url} in
        fun ~should_cancel ~timeout_ms ~on_event ->
          Providers.stream_live_cancellable ~should_cancel ~dialect ~url ~headers ~body ~timeout_ms ~on_event
    end : Adapter)
  in
  let suffix path base _ = base ^ path in
  let gemini base model = Printf.sprintf "%s/models/%s:streamGenerateContent?alt=sse" base model in
  match dialect with
  | Openai_responses -> bind (suffix "/responses") openai_auth
  | Openai_chat_completions -> bind (suffix "/chat/completions") openai_auth
  | Anthropic_messages -> bind ~extra:["anthropic-version: 2023-06-01"] (suffix "/messages")
      (fun _ _ key -> ["x-api-key: " ^ key])
  | Google_gemini -> bind gemini (fun _ _ key -> ["x-goog-api-key: " ^ key])
  | Vertex_gemini -> bind gemini bearer
  | Lmstudio_native -> bind ~discovery:(Http_catalog "/api/v1/models") (suffix "/api/v1/chat") bearer
  | Bedrock_converse ->
      bind ~discovery:No_catalog ~accept:"application/vnd.amazon.eventstream" (fun base model ->
        Printf.sprintf "%s/model/%s/converse-stream" base (Sigv4.encode_label model)) bedrock_auth
  | Supervised_cli -> bind ~discovery:Executable (suffix "") (fun _ _ _ -> [])

let endpoint_url ~dialect =
  let module A = (val adapter dialect) in A.url

let build_request_body ?include_tools ?metadata (r : resolved_route) ~compiled =
  let module A = (val adapter r.dialect) in A.body ?include_tools ?metadata r ~compiled

let effective_tools (r:resolved_route) metadata =
  if not (capabilities_of_route r).supports_tool_calling then Some false
  else Option.bind metadata (fun m -> m.tool_calling)

let compile_request (r:resolved_route) ~metadata ~include_tools ~prefix ~suffix ~transcript ~token_budget =
  if r.dialect=Lmstudio_native && (match transcript with [User_msg _] -> false | _ -> true)
  then Error "LM Studio native history unavailable. Start a new single-message session or explicitly select a compatible route."
  else if include_tools && effective_tools r metadata=Some false then Error "selected_model_tool_calling_unavailable"
  else
    let schemas = if include_tools then [Yojson.Basic.to_string (native_tools r.dialect)] else [] in
    let prefix = {prefix with tool_schemas=dialect_to_string r.dialect :: prefix.tool_schemas @ schemas} in
    let encode compiled = build_request_body ~include_tools ?metadata r ~compiled in
    Ok (fit_wire ~encode ~token_budget ~prefix ~suffix ~transcript)

let build_headers ?body (r : resolved_route) =
  let module A = (val adapter r.dialect) in A.headers ?body r

let prepare_stream (r : resolved_route) ~body =
  let module A = (val adapter r.dialect) in A.prepare r ~body

let with_model (route : resolved_route) model =
  let url = endpoint_url ~dialect:route.dialect ~base_url:route.base_url ~model in
  {route with model; url}

let route_of_user_config ~name ~dialect ~base_url ~model ~credential_ref =
  let dialect_t =
    match dialect with
    | "openai_responses" -> Providers.Openai_responses
    | "openai_chat_completions" -> Providers.Openai_chat_completions
    | "anthropic_messages" -> Providers.Anthropic_messages
    | "google_gemini" -> Providers.Google_gemini
    | "vertex_gemini" -> Providers.Vertex_gemini
    | "lmstudio_native" -> Providers.Lmstudio_native
    | "bedrock_converse" -> Providers.Bedrock_converse
    | "supervised_cli" -> Providers.Supervised_cli
    | _ -> invalid_arg "expected a validated provider dialect"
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

let discover ?(should_cancel=fun () -> false) (r : resolved_route) =
  let module A = (val adapter r.dialect) in
  if should_cancel () then Discovery_unavailable "cancelled"
  else if not (route_is_ready r) then Discovery_unavailable "route_unconfigured"
  else match A.discovery with
  | No_catalog -> Discovery_unavailable "bedrock_catalog_unavailable"
  | Executable ->
      (* Inspect the selected executable without launching it or issuing an
         HTTP request. A bridge has no implicit catalog protocol. *)
      (try
         let path = Providers.bridge_path r.url in
         Unix.access path [Unix.X_OK];
         if (Unix.stat path).st_kind = Unix.S_REG then Bridge_ready
         else Discovery_unavailable "bridge_executable_unavailable"
       with Unix.Unix_error _ | Stream_json.Malformed -> Discovery_unavailable "bridge_executable_unavailable")
  | Http_catalog path ->
    let headers = A.catalog_headers r in
    let res, cancelled = Laccolith_sys.Http.get_cancellable ~should_cancel
        ~url:(r.base_url ^ path) ~headers ~timeout_ms:15000 in
    if cancelled then Discovery_unavailable "cancelled"
    else if res.curl_code <> 0 then Discovery_unavailable (Printf.sprintf "transport_error(curl=%d)" res.curl_code)
    else if res.http_status < 200 || res.http_status >= 300 then
      Discovery_unavailable (Printf.sprintf "http_%d" res.http_status)
    else match res.content_type with
    | Some media_type when media_type="application/json" ||
        (String.starts_with ~prefix:"application/" media_type && String.ends_with ~suffix:"+json" media_type) ->
        (match extract_model_catalog ~dialect:r.dialect res.body with
         | [] -> Discovery_unavailable "empty_or_invalid_catalog"
         | models -> Catalog {models; media_type; version=res.http_version})
    | _ -> Discovery_unavailable "catalog_media_type_unavailable"

let fetch_model_catalog ?should_cancel r =
  match discover ?should_cancel r with
  | Catalog {models;_} -> Ok models
  | Bridge_ready -> Error "bridge_catalog_unsupported"
  | Discovery_unavailable reason -> Error reason

let fetch_models route = Result.map (List.map (fun m -> m.id)) (fetch_model_catalog route)
