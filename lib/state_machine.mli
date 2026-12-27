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

type stop_reason = Cancelled | Approval_required | Runtime_error

type phase =
  | Idle
  | Streaming_model
  | Executing_tools
  | Waiting_for_approval of { pending : tool_request list }
  | Completed
  | Stopped of stop_reason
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
  | Turn_stopped of stop_reason

type command =
  | Dispatch_model of { turn : int; step : int; note : string }
  | Execute_tool of tool_request
  | Prompt_approval of tool_request list
  | Record_uncertain of { call_id : Id.call Id.t; reason : string }
  | Emit_final_response of string

type transition_error =
  | Out_of_phase of phase
  | Invalid_batch
  | Unknown_call of Id.call Id.t
  | Pending_effects

val transition_error_to_string : transition_error -> string
val checked_step : run_state -> event -> (run_state * command list, transition_error) result

val init : run_id:Id.run Id.t -> run_state
val accepts : run_state -> event -> bool
val step : run_state -> event -> run_state * command list
val phase_to_string : phase -> string

(** Attempt identities are unique per run, turn and model step. A retry
    after uncertainty must use a new run or turn. *)
val attempt_id : run_state -> Id.attempt Id.t

val step_for_attempt :
  attempt_id:Id.attempt Id.t -> run_state -> event -> run_state * command list

(** Replay validates event order and never returns executable commands. *)
val replay : run_id:Id.run Id.t -> event list -> (run_state, string) result
