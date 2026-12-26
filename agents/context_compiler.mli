open Laccolith_core.Types

type session_prefix = {
  system_prompt : string;
  role_name : string;
  tool_schemas : string list;
  trusted_instructions : string list;
}

type transcript_item =
  | User_msg of string
  | Assistant_msg of string
  | Step_boundary
  | Tool_exchange of {
      call_id : Id.call Id.t;
      tool_name : string;
      arguments : string;
      result : string;
    }

type volatile_suffix = {
  dirty_paths : string list;
  index_freshness : string;
  evidence_note : string option;
}

type compiled_prompt = {
  prefix_digest : Content_digest.t;
  prefix_text : string;
  transcript : transcript_item list;
  suffix_text : string;
  estimated_tokens : int;
  compacted_count : int;
}

val estimate_tokens : string -> int

val compile_with_budget :
  token_budget:int option ->
  prefix:session_prefix ->
  transcript:transcript_item list ->
  suffix:volatile_suffix ->
  compiled_prompt

val compile :
  prefix:session_prefix -> transcript:transcript_item list -> suffix:volatile_suffix ->
  token_budget:int -> compiled_prompt
