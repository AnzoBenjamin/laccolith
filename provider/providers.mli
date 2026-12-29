type dialect =
  | Openai_responses
  | Openai_chat_completions
  | Anthropic_messages
  | Google_gemini
  | Vertex_gemini
  | Lmstudio_native
  | Bedrock_converse
  | Supervised_cli

type usage = {
  input_tokens : int option;
  output_tokens : int option;
  cache_read_tokens : int option;
  cache_write_tokens : int option;
}

type normalized_event =
  | Started of { response_id : string; model : string }
  | Text_delta of string
  | Tool_call_delta of {
      call_id : string;
      name : string option;
      args_delta : string;
    }
  | Usage of usage
  | Completed of { stop_reason : string }
  | Provider_error of string
  | Uncertain_disconnect of string

type assembled_tool_call = {
  call_id : string;
  name : string;
  arguments_json : string;
}

type decoder

val bridge_path : string -> string
val create_decoder : dialect -> decoder
val feed_chunk : decoder -> string -> decoder * normalized_event list
val finish_stream : decoder -> normalized_event list
val assemble_tool_calls : normalized_event list -> assembled_tool_call list

val valid_arguments_json : string -> bool
val checked_tool_calls : normalized_event list -> (assembled_tool_call list, string) result

(** Emits one merged [Usage] per attempt, including on transport interruption
    and cancellation. Missing counters remain [None], distinct from [Some 0]. *)
val stream_live :
  dialect:dialect ->
  url:string ->
  headers:string array ->
  body:string ->
  timeout_ms:int ->
  on_event:(normalized_event -> bool) ->
  Laccolith_sys.Http.stream_result

(** As [stream_live], with a cancellation poll independent of decoded events. *)
val stream_live_cancellable :
  should_cancel:(unit -> bool) -> dialect:dialect -> url:string ->
  headers:string array -> body:string -> timeout_ms:int ->
  on_event:(normalized_event -> bool) -> Laccolith_sys.Http.stream_result
