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
