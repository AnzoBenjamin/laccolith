open Laccolith_core
open Laccolith_core.Types
open Laccolith_core.State_machine
open Laccolith_agents
open Laccolith_host
open Laccolith_provider
module Store = Laccolith_store

type approval = Allow | Always | Deny of string | Block | Cancel
type result = Complete | Failed of string | Blocked | Cancelled | Provider_cancelled | Uncertain

let code = function
  | Complete -> 0 | Failed _ -> 1 | Blocked -> 3 | Cancelled | Provider_cancelled -> 5 | Uncertain -> 6

let label = function
  | Complete -> "completed" | Failed reason -> "incomplete: " ^ reason
  | Blocked -> "approval_required" | Cancelled | Provider_cancelled -> "cancelled" | Uncertain -> "uncertain"

let description = function
  | Provider_cancelled -> "cancelled locally · provider outcome unknown"
  | result -> label result

type hooks = {
  should_cancel : unit -> bool;
  stream : Providers.normalized_event -> unit;
  reply : string -> unit;
  approve : string -> string -> string list -> string option -> approval;
  reused : string -> string -> unit;
  tool : string -> Tool_dispatch.dispatch_outcome -> unit;
}

let replay = Recovery.replay
let pending = Recovery.pending

let permitted plan risk = Plan.permits plan (match risk with
  | Read_only -> Inspect | Write_workspace -> Mutate | Process_exec -> Execute)

let item (tc : Providers.assembled_tool_call) =
  let risk = Tool_dispatch.classify_risk tc.name in
  { call_id = Id.call tc.call_id; name = tc.name; risk; summary = tc.name }

let counter = function None -> `Null | Some n -> `Int n

let usage_row attempt (u : Providers.usage) =
  "usage.v1", Yojson.Basic.to_string (`Assoc [
    "attempt", `String attempt; "input", counter u.input_tokens;
    "output", counter u.output_tokens; "cache_read", counter u.cache_read_tokens;
    "cache_write", counter u.cache_write_tokens])

(* Ctrl+C arrives as a key in raw mode and as SIGINT in a headless run.
   Scope the signal handler to a model wait or supervised command. A
   command interruption must still follow its own settlement protocol. *)
let with_interrupt f =
  let interrupted = Atomic.make false in
  let previous = Sys.signal Sys.sigint (Sys.Signal_handle (fun _ -> Atomic.set interrupted true)) in
  Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigint previous)
    (fun () -> f (fun () -> Atomic.get interrupted))

(* Keep headless estimates and provider requests on the same scoped input. *)
let user_message ~allowed ~tool_calling ~planning ~scope prompt =
  if not allowed || tool_calling=Some false then prompt else
  match Planning.context planning ~scope [Context_compiler.User_msg prompt] with
  | [User_msg message] -> message | _ -> assert false

let compile ~instructions ~attachments ~route ~metadata ~allowed ~generation ~planning ~scope ~token_budget ~prefix ~transcript =
  let open Context_compiler in
  let tool_calling = Request_builder.effective_tools route metadata in
  let paths = Instruction_context.paths ~attachments transcript in
  let prefix = {prefix with trusted_instructions=Instruction_context.render instructions paths} in
  let prefix, transcript =
    if not allowed then {prefix with trusted_instructions=[]},transcript
    else if tool_calling=Some false then
      {prefix with system_prompt=prefix.system_prompt ^
        " The selected model does not support tool calling; do not claim workspace inspection or edits."}, transcript
    else {prefix with system_prompt=prefix.system_prompt ^ Planning.instruction planning ~scope},
         transcript in
  let index_freshness = if allowed then Printf.sprintf "gen-%d" generation else "untrusted" in
  Request_builder.compile_request route ~metadata ~include_tools:(allowed && tool_calling<>Some false)
    ~token_budget ~prefix ~transcript ~suffix:{dirty_paths=[]; index_freshness; evidence_note=None}

let run ?(command_wait=fun () -> false) ?(on_plan=ignore) ?(on_card=ignore) ~(timeouts : Agent_timeouts.t) ~metadata ~view ~(ctx : Workspace_tools.host_ctx) ~route ~scope ~prefix ~rules ~instructions ~attachments ~prompt hooks =
  ignore (Command_history.limits ());
  let token_budget = Request_builder.request_input_budget_tokens route metadata in
  let tool_calling = Request_builder.effective_tools route metadata in
  let session_id = ctx.session_id in
  let append = Store.append_events ctx.store ~session_id in
  match Session_view.load ~recover:true view ctx with
  | Error msg -> Failed msg
  | Ok p when p.pending <> [] -> Uncertain
  | Ok {state; history; planning; _} ->
    let planning = ref planning in
    let active_task () = if Planning.visible !planning scope then
        Command_history.current_task !planning.plan else None in
    let reused = ref false in
    let transcript = ref (Session_history.items ~scope history) in
    let selected_paths = ref (Session_history.latest_attachments history) in
    let current = ref state in
    let approved : (_, Tool_dispatch.proposal * (Approval_rules.scope * Approval_rules.grant) option) Hashtbl.t =
      Hashtbl.create 4 in
    let checked state event =
      match State_machine.checked_step state event with
      | Ok transition -> transition
      | Error reason -> failwith ("rejected run transition: " ^
          State_machine.transition_error_to_string reason) in
    let transition ?card ?(rows=[]) event =
      let next, commands = checked !current event in
      let events = Recovery.event_row event :: rows in
      (match card with
       | None -> append events
       | Some observation -> Command_history.record ctx ~events observation; on_card observation);
      current := next;
      commands
    in
    let stop ?(rows=[]) result =
      let event = match result with
        | Uncertain -> Cancel_requested
        | Blocked -> Turn_stopped Approval_required
        | Failed _ -> Turn_stopped Runtime_error
        | Cancelled | Provider_cancelled -> Turn_stopped Cancelled
        | Complete -> invalid_arg "cannot stop a completed run" in
      ignore (transition ~rows:(rows @ ["turn_stopped", label result]) event);
      result
    in
    let authority = Approval_rules.bind rules ctx route in
    let trusted () = authority <> None && Approval_rules.bind rules ctx route = authority in
    let push item = transcript := !transcript @ [item] in
    let rec dispatch = function
      | [Dispatch_model _] ->
          let allowed = trusted () in
          (match compile ~instructions ~attachments:!selected_paths ~route ~metadata ~allowed ~generation:ctx.generation ~planning:!planning
              ~scope ~token_budget ~prefix ~transcript:!transcript with
          | Error reason -> stop (Failed reason)
          | Ok (compiled,body) ->
          if Disclosure_policy.scope ~workspace_root:ctx.workspace_root route <> scope ||
             (authority <> None && not allowed) then stop Blocked
          else if Option.fold ~none:false ~some:(fun budget -> compiled.estimated_tokens > budget)
                    token_budget then
            stop (Failed "selected model input budget exceeded; shorten the current turn or choose a larger model")
          else if String.length body > 8 * 1024 * 1024 then
            stop (Failed "local request size limit exceeded")
          else if hooks.should_cancel () then stop Cancelled
          else
          let attempt = Id.to_string (State_machine.attempt_id !current) in
          let text = Buffer.create 256 and events = ref [] and usage = ref [] in
          let failure = ref None and cancelled = ref false in
          let stream = Request_builder.prepare_stream route ~body in
          let res = with_interrupt (fun interrupted ->
            let should_cancel () =
              if not !cancelled then cancelled := interrupted () || hooks.should_cancel ();
              !cancelled in
            append [Recovery_record.encode (Attempt (Admitted, attempt));
                    "request_digest",Content_digest.to_hex (Content_digest.of_string body);
                    "request_budget.v1",Yojson.Basic.to_string (`Assoc ["attempt",`String attempt;
                      "prefix",`String (Content_digest.to_hex compiled.prefix_digest);
                      "bytes",`Int (String.length body); "estimated_tokens",`Int compiled.estimated_tokens;
                      "input_budget",counter token_budget; "compacted_items",`Int compiled.compacted_count])];
            Runtime_io.provider_stream stream ~should_cancel ~timeout_ms:timeouts.model_ms ~on_event:(fun ev ->
                events := ev :: !events;
                (match ev with
                 | Text_delta d -> Buffer.add_string text d
                 | Usage u -> usage := [usage_row attempt u]
                 | Uncertain_disconnect _ -> failure := Some Uncertain
                 | Provider_error msg -> failure := Some (Failed msg)
                 | _ -> ());
                hooks.stream ev;
                true)) in
          (* Only an explicit local stop abandons this attempt. A transport
             error or decoder abort alone still requires reconciliation. *)
          if !cancelled && res.cancelled && !failure <> Some Uncertain then
            stop ~rows:(Recovery_record.encode (Attempt (Cancelled_local, attempt)) :: !usage) Provider_cancelled
          else
          let uncertain = res.cancelled || !failure = Some Uncertain || res.curl_code <> 0 in
          let status = if uncertain then Recovery_record.Uncertain else Settled in
          let observed = "transport.v1",Yojson.Basic.to_string (`Assoc [
            "attempt",`String attempt; "transport",`String (if route.dialect=Supervised_cli then "bridge" else "http");
            "http_status",(if route.dialect=Supervised_cli || res.http_status=0 then `Null else `Int res.http_status);
            "http_version",Option.fold ~none:`Null ~some:(fun s -> `String s) res.http_version;
            "content_type",Option.fold ~none:`Null ~some:(fun s -> `String s) res.content_type;
            "curl_code",(if route.dialect=Supervised_cli then `Null else `Int res.curl_code)]) in
          let rows = Recovery_record.encode (Attempt (status, attempt)) :: observed :: !usage in
          if uncertain then stop ~rows Uncertain
          else (match !failure with
          | Some error -> stop ~rows error
          | None ->
            match Providers.checked_tool_calls (List.rev !events) with
            | Error reason -> stop ~rows (Failed reason)
            | Ok (_::_) when not allowed || not (trusted ()) -> stop ~rows Blocked
            | Ok (_::_) when tool_calling = Some false ->
                stop ~rows (Failed "selected_model_tool_calling_unavailable")
            | Ok calls when not (List.for_all Disclosure_policy.safe_call calls) ->
                stop ~rows (Failed "sensitive_tool_arguments")
            | Ok calls ->
                let reply = Disclosure_policy.text (Buffer.contents text) in
                let rows = if reply = "" then rows else ("assistant_reply",reply) :: rows in
                if reply <> "" then push (Context_compiler.Assistant_msg reply);
                if calls = [] then (
                  let commands = transition ~rows (Model_text_completed reply) in
                  hooks.reply reply; dispatch commands)
                else
                  let batch = Model_tool_batch (List.map item calls) in
                  if not (State_machine.accepts !current batch) then
                    stop ~rows (Failed "malformed tool batch")
                  else (
                    let commands = transition ~rows batch in
                    hooks.reply reply;
                    execute calls [] commands)))
      | [Emit_final_response _] -> Complete
      | _ -> stop (Failed "invalid model command")
    and execute (calls : Providers.assembled_tool_call list) results = function
      | [] -> stop (Failed "missing continuation")
      | Dispatch_model _ :: _ as commands ->
          let order = List.map (fun (tc : Providers.assembled_tool_call) -> tc.call_id) calls in
          transcript := !transcript @ (Context_compiler.Step_boundary ::
            Session_history.ordered_batch order results);
          dispatch commands
      | cmd :: rest ->
          let find (req : tool_request) = List.find (fun (tc : Providers.assembled_tool_call) ->
            tc.call_id = Id.to_string req.call_id) calls in
          let settle ?card req (tc : Providers.assembled_tool_call) tail rows result outcome =
            let exchange = Context_compiler.Tool_exchange {call_id=req.call_id; tool_name=req.name;
                arguments=tc.arguments_json;result} in
            let observation = Option.map (fun (card:Laccolith_tui.Tui_model.tool_card) -> card.id) card in
            let commands = transition ?card ~rows:(Recovery.exchange ?observation tc result :: rows) outcome in
            execute calls (exchange :: results) (tail @ commands)
          in
          match cmd with
          | Execute_tool req ->
              let tc = find req in
              if not (trusted ()) then
                (* No OS call was made. Invalidate the batch and its grants. *)
                let rows = List.map (fun (r : tool_request) ->
                  Recovery.event_row (Tool_completed {call_id=r.call_id;
                    outcome=Tool_error "Workspace trust changed"})) !current.in_flight in
                let rows = rows @ List.map (fun (r : tool_request) ->
                  Recovery.event_row (Approval_denied {call_id=r.call_id;
                    feedback=Some "Workspace trust changed"})) !current.pending_approvals in
                append (rows @ [Recovery.event_row (Turn_stopped Approval_required);
                    "turn_stopped", label Blocked]);
                Blocked
              else if req.name="update_plan" then (
                let update = match Planning.propose !planning ~scope tc.arguments_json with
                  | Ok _ when List.length calls<>1 -> Error "Send plan changes separately from workspace operations"
                  | decision -> decision in
                let ok, result, rows = match update with
                  | Error message -> false, "update_plan failed: " ^ message, []
                  | Ok (next,row) -> true, Planning.snapshot next.plan, [row] in
                let outcome = if ok then Tool_ok result else Tool_error result in
                let exchange = Context_compiler.Tool_exchange {call_id=req.call_id; tool_name=req.name;
                    arguments=tc.arguments_json;result} in
                let commands = transition ~rows:(Recovery.exchange tc result :: rows)
                    (Tool_completed {call_id=req.call_id;outcome}) in
                (match update with Ok (next,_) -> planning := next; on_plan next.plan | Error _ -> ());
                hooks.tool req.name {ok;summary=(if ok then "Plan updated" else result);
                  detail="";output_for_model=result;card_kind=`Search;display=Model_result;target_rel_path=None};
                execute calls (exchange::results) (rest @ commands))
              else (
                let operation = Store.fresh_id ctx.store ~prefix:"tool" in
                append [Recovery.effect_admitted operation tc];
                let out =
                  if req.risk = Read_only then Tool_dispatch.dispatch Execute_read ctx
                    ~name:req.name ~arguments_json:tc.arguments_json
                  else
                    let proposal, repeat = Hashtbl.find approved req.call_id in
                    Hashtbl.remove approved req.call_id;
                    let valid = match repeat with
                      | None -> true
                      | Some (scope, grant) ->
                          Approval_rules.valid grant && Approval_rules.scope ctx proposal = Some scope in
                    let out = if valid && trusted () && permitted !planning.plan req.risk then (
                        if req.risk <> Process_exec then proposal.apply ~operation_id:operation ()
                        else with_interrupt (fun interrupted ->
                          proposal.apply ~operation_id:operation
                            ~should_cancel:(fun () -> interrupted () || command_wait ()) ()))
                      else {Tool_dispatch.ok=false;display=Model_result;summary="Approval expired or scope changed";
                            detail="Fresh approval required";output_for_model="Approval scope changed";
                            card_kind=`Edit;target_rel_path=None} in
                    Option.iter (fun (scope, grant) ->
                      Approval_rules.finish rules scope grant ~ok:(out.ok && trusted ())) repeat;
                    Approval_rules.invalidate_paths rules proposal;
                    out in
                let prefix = if !reused then "[Always] " else "" in
                reused := false;
                let card = Command_history.of_outcome ~task_id:(active_task ()) ~id:operation
                    ~file_uri:None ~prefix out in
                hooks.tool req.name out;
                let result = Disclosure_policy.text out.output_for_model in
                let outcome = if out.ok then Tool_ok result else Tool_error result in
                if not out.ok && req.risk = Process_exec &&
                   Process_record.outstanding (Process_record.project (Store.read_journal ctx.store ~session_id)) <> []
                then (Approval_rules.clear rules; Command_history.record ctx ~events:[] card; on_card card; Uncertain)
                else if not out.ok && req.risk = Write_workspace &&
                   List.exists ((<>) operation) (pending (Store.read_journal ctx.store ~session_id))
                then (Command_history.record ctx ~events:[] card; on_card card; Uncertain)
                else match out.display with
                | Captured {capture={cancelled=true;_};_} ->
                    (* The child is gone. Settle its observed cancellation and
                       stop this turn in the same batch. Never send its partial
                       output back to the model or run a later approved action. *)
                    Approval_rules.clear rules;
                    let final,events =
                      match Recovery.cancelled_command ~observation:operation !current operation tc with
                      | Ok result -> result
                      | Error error -> failwith (State_machine.transition_error_to_string error) in
                    Command_history.record ctx ~events card;
                    current := final; on_card card; Cancelled
                | _ -> settle ~card req tc rest [Recovery.effect_settled operation] result
                    (Tool_completed {call_id=req.call_id;outcome}))
          | Prompt_approval (req :: more) ->
              let tc = find req in
              let prepared = if not (permitted !planning.plan req.risk) then Error "Plan review active. No execution until user review."
                else if Instruction_context.unseen instructions
                    ~seen:(Instruction_context.paths ~attachments:!selected_paths !transcript)
                    ~targets:(Instruction_context.targets tc.name tc.arguments_json) then
                  Error "New path-specific instructions apply. Read them in the following request before proposing this operation again."
                else if trusted () then
                  Tool_dispatch.dispatch (Prepare timeouts) ctx ~name:req.name ~arguments_json:tc.arguments_json
                else Error "Workspace trust changed" in
              let scope = Option.bind (Result.to_option prepared) (Approval_rules.scope ctx) in
              let remembered = Option.bind scope (Approval_rules.lookup rules) in
              let decision = match prepared, remembered with
                | Error message, _ -> Deny message
                | Ok _, Some _ -> Always
                | Ok proposal, None ->
                    append ["approval_requested.v1",proposal.digest];
                    let description = Option.map Approval_rules.description scope in
                    hooks.approve proposal.digest (String.escaped proposal.title)
                      (List.map String.escaped proposal.lines) description in
              let tail = if more = [] then rest else Prompt_approval more :: rest in
              (match decision with
              | Always when scope = None -> stop Blocked
              | Allow | Always ->
                  let proposal = Result.get_ok prepared in
                  let repeat, rows = match decision, scope, remembered with
                    | Always, Some scope, Some grant ->
                        let link = Yojson.Basic.to_string (`Assoc ["origin", `String grant.origin;
                          "digest", `String proposal.digest]) in
                        Some (scope, grant), ["approval_reused.v1",link]
                    | Always, Some scope, None ->
                        Some (scope, Approval_rules.start proposal.digest),
                        ["approval_always.v1",proposal.digest]
                    | _ -> None, [] in
                  Hashtbl.replace approved req.call_id (proposal, repeat);
                  let commands = transition ~rows:(("approval_consumed.v1",proposal.digest) :: rows)
                      (Approval_granted {call_id=req.call_id}) in
                  reused := Option.is_some remembered;
                  Option.iter (fun (grant : Approval_rules.grant) ->
                    hooks.reused proposal.digest grant.origin) remembered;
                  execute calls results (commands @ tail)
              | Deny feedback ->
                  let feedback = Disclosure_policy.text feedback in
                  let target = Tool_dispatch.extract_json_string
                      (if req.name="run_command" then "command" else "path") tc.arguments_json in
                  let summary = req.name ^ " · denied" ^ Option.fold ~none:"" ~some:(fun t -> " · " ^ t) target in
                  let card : Laccolith_tui.Tui_model.tool_card = {
                    id=Store.fresh_id ctx.store ~prefix:"denied"; task_id=active_task ();
                    kind=(if req.name="run_command" then `Shell else `Edit);
                    summary=Disclosure_policy.text summary; detail="No operation performed";
                    result=Text feedback; file_uri=None; failed=true } in
                  settle ~card req tc tail [] ("Denied: " ^ feedback)
                    (Approval_denied {call_id=req.call_id;feedback=Some feedback})
              | Cancel -> stop Cancelled
              | Block -> stop ~rows:["approval_blocked",req.name] Blocked)
          | _ -> stop (Failed "invalid tool command")
    in
    let start_prompt () =
      selected_paths := attachments;
      let message = user_message ~allowed:(trusted ()) ~tool_calling ~planning:!planning ~scope prompt in
      let context = String.sub message (String.length prompt) (String.length message - String.length prompt) in
      let extra = if context="" then [] else ["prompt_context.v1",context] in
      push (Context_compiler.User_msg message);
      dispatch (transition ~rows:(["disclosure_scope.v1",scope;"instruction_set.v1",instructions.digest] @
        extra @ ["user_prompt",prompt]) (User_prompt prompt))
    in
    match state.phase with
    | Streaming_model when !transcript = [] -> stop Blocked
    | Streaming_model ->
        let resumed = dispatch [Dispatch_model {turn=state.turn_index;
          step=state.step_index; note="recovered_tool_result"}] in
        if resumed = Complete then start_prompt () else resumed
    | Idle | Completed | Stopped _ | Cancelled_uncertain -> start_prompt ()
    | Waiting_for_approval _ | Executing_tools -> Uncertain
