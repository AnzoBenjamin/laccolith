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

type model_metadata = {
  id : string;
  context_window_tokens : int option;  (** Shared input and output window. *)
  max_input_tokens : int option;       (** Independent input-only ceiling. *)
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

val json_escape : string -> string

val all_presets : provider_preset list
val find_preset : string -> provider_preset option

val with_model : resolved_route -> string -> resolved_route

val unconfigured : resolved_route

val route_of_user_config :
  name:string ->
  dialect:string ->
  base_url:string ->
  model:string ->
  credential_ref:string ->
  resolved_route

val capabilities_of_route : resolved_route -> capability_report
val route_is_ready : resolved_route -> bool
val credential_kind : resolved_route -> string
val redacted_summary : resolved_route -> string
val extract_model_catalog : ?dialect:Providers.dialect -> string -> model_metadata list
val extract_model_ids : string -> string list
type catalog_observation =
  | Catalog of {models:model_metadata list; media_type:string; version:string option}
  | Bridge_ready
  | Discovery_unavailable of string
val discover : ?should_cancel:(unit -> bool) -> resolved_route -> catalog_observation
val fetch_model_catalog : ?should_cancel:(unit -> bool) -> resolved_route -> (model_metadata list, string) result
val fetch_models : resolved_route -> (string list, string) result
val find_model_metadata : model_metadata list -> string -> model_metadata option

(** Display and local budgeting only. When [estimated], the context and any
    missing output or tool fields come from the bundled model reference. *)
type model_details = {
  context : int option;
  output : int option;
  tools : bool option;
  estimated : bool;
}
val model_details : model_metadata -> model_details
val model_input_budget_tokens : ?dialect:Providers.dialect -> model_metadata -> int option
val request_input_budget_tokens : resolved_route -> model_metadata option -> int option

val effective_tools : resolved_route -> model_metadata option -> bool option
val compile_request : resolved_route -> metadata:model_metadata option -> include_tools:bool ->
  prefix:session_prefix -> suffix:volatile_suffix -> transcript:transcript_item list ->
  token_budget:int option -> (compiled_prompt * string, string) result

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

val build_gemini_body :
  compiled:compiled_prompt ->
  string

(** [include_tools] renders the core registry in the selected native dialect.
    Omit tools for untrusted workspaces and metadata/generation probes. *)
val build_request_body :
  ?include_tools:bool ->
  ?metadata:model_metadata ->
  resolved_route ->
  compiled:compiled_prompt ->
  string

(** OpenAI dialects use Azure API-key auth only on a matching HTTPS
    resource endpoint at [<resource>.openai.azure.com/openai/v1]. *)
val build_headers : ?body:string -> resolved_route -> string array

(** Select the endpoint, auth headers and decoder together. Preparing a request
    signs the encoded body before admission. Running the closure performs I/O. *)
val prepare_stream :
  resolved_route -> body:string ->
  should_cancel:(unit -> bool) -> timeout_ms:int ->
  on_event:(Providers.normalized_event -> bool) -> Laccolith_sys.Http.stream_result
