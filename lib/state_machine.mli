open Types

type risk_class =
  | Read_only
  | Write_workspace
  | Process_exec

type tool_request = {
  call_id : Id.call Id.t;
  name : string;
  risk : risk_class;
  summary : string;
}

type tool_outcome =
  | Tool_ok of string
  | Tool_error of string
  | Tool_denied of { feedback : string option }
  | Tool_uncertain of string

type phase =
  | Idle
  | Streaming_model
  | Executing_tools
  | Waiting_for_approval of { pending : tool_request list }
  | Completed
  | Cancelled_uncertain

type run_state = {
  run_id : Id.run Id.t;
  turn_index : int;
  step_index : int;
  phase : phase;
  in_flight : tool_request list;
  pending_approvals : tool_request list;
  settled_results : (Id.call Id.t * tool_outcome) list;
}

type event =
  | User_prompt of string
  | Model_text_completed of string
  | Model_tool_batch of tool_request list
  | Tool_completed of { call_id : Id.call Id.t; outcome : tool_outcome }
  | Approval_granted of { call_id : Id.call Id.t }
  | Approval_denied of { call_id : Id.call Id.t; feedback : string option }
  | Cancel_requested

type command =
  | Dispatch_model of { turn : int; step : int; note : string }
  | Execute_tool of tool_request
  | Prompt_approval of tool_request list
  | Record_uncertain of { call_id : Id.call Id.t; reason : string }
  | Emit_final_response of string

val init : run_id:Id.run Id.t -> run_state
val step : run_state -> event -> run_state * command list
val phase_to_string : phase -> string
