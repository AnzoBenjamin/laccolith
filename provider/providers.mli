type dialect =
  | Openai_responses
  | Openai_chat_completions
  | Anthropic_messages
  | Google_gemini

type normalized_event =
  | Started of { response_id : string; model : string }
  | Text_delta of string
  | Tool_call_delta of {
      call_id : string;
      name : string option;
      args_delta : string;
    }
  | Usage of {
      input_tokens : int;
      output_tokens : int;
      cache_read_tokens : int;
      cache_write_tokens : int;
    }
  | Completed of { stop_reason : string }
  | Provider_error of string
  | Uncertain_disconnect of string

type assembled_tool_call = {
  call_id : string;
  name : string;
  arguments_json : string;
}

type decoder

val create_decoder : dialect -> decoder
val feed_chunk : decoder -> string -> decoder * normalized_event list
val finish_stream : decoder -> normalized_event list
val assemble_tool_calls : normalized_event list -> assembled_tool_call list

val stream_live :
  dialect:dialect ->
  url:string ->
  headers:string array ->
  body:string ->
  timeout_ms:int ->
  on_event:(normalized_event -> bool) ->
  Laccolith_sys.Http.stream_result
