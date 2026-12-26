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

val json_escape : string -> string

val resolve_default_route : unit -> resolved_route

val route_of_user_config :
  name:string ->
  dialect:string ->
  base_url:string ->
  model:string ->
  credential_ref:string ->
  resolved_route
val redacted_summary : resolved_route -> string
val extract_model_ids : string -> string list
val fetch_models : resolved_route -> (string list, string) result

val build_openai_responses_body :
  model:string ->
  store_remote:bool ->
  compiled:compiled_prompt ->
  string

val build_openai_chat_body :
  ?include_tools:bool ->
  model:string ->
  compiled:compiled_prompt ->
  unit ->
  string

val build_anthropic_messages_body :
  model:string ->
  max_tokens:int ->
  compiled:compiled_prompt ->
  string

val build_request_body :
  ?include_tools:bool ->
  resolved_route ->
  compiled:compiled_prompt ->
  string
val build_headers : resolved_route -> string array
