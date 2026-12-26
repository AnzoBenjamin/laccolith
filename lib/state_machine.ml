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

let phase_to_string = function
  | Idle -> "idle"
  | Streaming_model -> "streaming_model"
  | Executing_tools -> "executing_tools"
  | Waiting_for_approval _ -> "waiting_for_approval"
  | Completed -> "completed"
  | Cancelled_uncertain -> "cancelled_uncertain"

let init ~run_id =
  {
    run_id;
    turn_index = 0;
    step_index = 0;
    phase = Idle;
    in_flight = [];
    pending_approvals = [];
    settled_results = [];
  }

let maybe_advance_to_model state =
  if state.in_flight = [] && state.pending_approvals = [] then
    let next_step = state.step_index + 1 in
    let st =
      { state with step_index = next_step; phase = Streaming_model }
    in
    ( st,
      [
        Dispatch_model
          { turn = st.turn_index; step = next_step; note = "tool_results_ready" };
      ] )
  else if state.pending_approvals <> [] then
    ( { state with phase = Waiting_for_approval { pending = state.pending_approvals } },
      [] )
  else ({ state with phase = Executing_tools }, [])

let step state event =
  match event with
  | User_prompt text ->
      let turn = state.turn_index + 1 in
      let st =
        {
          state with
          turn_index = turn;
          step_index = 1;
          phase = Streaming_model;
          in_flight = [];
          pending_approvals = [];
          settled_results = [];
        }
      in
      (st, [ Dispatch_model { turn; step = 1; note = text } ])
  | Model_text_completed text ->
      ({ state with phase = Completed }, [ Emit_final_response text ])
  | Model_tool_batch batch ->
      let reads, gated =
        List.partition (fun r -> r.risk = Read_only) batch
      in
      let read_cmds = List.map (fun r -> Execute_tool r) reads in
      let approval_cmds =
        if gated = [] then [] else [ Prompt_approval gated ]
      in
      let next_phase =
        if gated <> [] then Waiting_for_approval { pending = gated }
        else if reads <> [] then Executing_tools
        else Streaming_model
      in
      let st =
        {
          state with
          phase = next_phase;
          in_flight = reads;
          pending_approvals = gated;
        }
      in
      (st, read_cmds @ approval_cmds)
  | Tool_completed { call_id; outcome } ->
      let remaining =
        List.filter (fun r -> not (Id.equal r.call_id call_id)) state.in_flight
      in
      let settled = (call_id, outcome) :: state.settled_results in
      maybe_advance_to_model
        { state with in_flight = remaining; settled_results = settled }
  | Approval_granted { call_id } -> (
      let matched, rest =
        List.partition
          (fun r -> Id.equal r.call_id call_id)
          state.pending_approvals
      in
      match matched with
      | [] -> (state, [])
      | req :: _ ->
          let st =
            {
              state with
              in_flight = req :: state.in_flight;
              pending_approvals = rest;
              phase =
                (if rest <> [] then Waiting_for_approval { pending = rest }
                 else Executing_tools);
            }
          in
          (st, [ Execute_tool req ]))
  | Approval_denied { call_id; feedback } ->
      let rest =
        List.filter
          (fun r -> not (Id.equal r.call_id call_id))
          state.pending_approvals
      in
      let settled =
        (call_id, Tool_denied { feedback }) :: state.settled_results
      in
      maybe_advance_to_model
        { state with pending_approvals = rest; settled_results = settled }
  | Cancel_requested ->
      let uncertain_cmds =
        List.map
          (fun r ->
            Record_uncertain
              { call_id = r.call_id; reason = "cancelled_while_in_flight" })
          state.in_flight
      in
      let uncertain_settled =
        List.map
          (fun r -> (r.call_id, Tool_uncertain "cancelled_while_in_flight"))
          state.in_flight
      in
      ( {
          state with
          phase = Cancelled_uncertain;
          in_flight = [];
          pending_approvals = [];
          settled_results = uncertain_settled @ state.settled_results;
        },
        uncertain_cmds )
