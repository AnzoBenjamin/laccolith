open Laccolith_core
open Laccolith_core.Types
open Laccolith_core.State_machine
open Laccolith_host
open Laccolith_provider
module Store = Laccolith_store
module Ids = Set.Make (String)

let field = Tool_dispatch.extract_json_string
let event_row event =
  "run_event.v1", Journal_codec.encode_event ~redact:Store.redact_secrets event

let advance initial entries =
  let rec decode state = function
    | [] -> Ok state
    | (e : Store.journal_entry) :: rest when e.kind = "run_event.v1" ->
        (match Journal_codec.decode_event e.payload with
        | Error _ -> Error "invalid journal event"
        | Ok event when State_machine.accepts state event ->
            decode (fst (State_machine.step state event)) rest
        | Ok _ -> Error ("invalid journal transition in " ^ phase_to_string state.phase))
    | e :: rest when e.kind = "verification_receipt.v1" ->
        (match Journal_codec.decode_receipt e.payload with
        | Error _ -> Error "invalid verification receipt"
        | Ok _ -> decode state rest)
    | e :: _ when String.starts_with ~prefix:"run_event." e.kind ||
                  String.starts_with ~prefix:"verification_receipt." e.kind ->
        Error "unsupported journal version"
    | _ :: rest -> decode state rest
  in decode initial entries

let replay ~session_id = advance (State_machine.init ~run_id:(Id.run session_id))

(* An edit's receipt and the enclosing model call settle independently. Never
   let one of them erase the other's admission in the intervening crash window. *)
let pending entries =
  let ids = List.fold_left (fun ids (e : Store.journal_entry) ->
    let change op key = match field key e.payload with
      | Some id when id <> "" -> op id ids
      | _ -> Ids.add ("invalid_record:" ^ string_of_int e.seq) ids in
    match e.kind with
    | "attempt_admitted" | "attempt_uncertain" -> Ids.add e.payload ids
    | "attempt_settled" | "attempt_acknowledged.v1" | "attempt_cancelled_local.v1" ->
        Ids.remove e.payload ids
    | "effect_admitted" | "effect_settled" | "proc_admission" | "proc_settled" ->
        Ids.add ("unsupported_effect:" ^ string_of_int e.seq) ids
    | "effect_admitted.v1" -> change Ids.add "operation_id"
    | "attempt_settled.v1" | "effect_settled.v1" -> change Ids.remove "operation_id"
    | "edit_admission.v1" | "undo_admission.v1" -> change Ids.add "id"
    | "edit_settled.v1" | "edit_not_applied.v1" | "move_settled.v1"
    | "undo_not_applied.v1" | "edit_undone.v1" -> change Ids.remove "id"
    | _ -> ids) Ids.empty entries in
  let processes = Process_record.outstanding (Process_record.project entries) in
  List.sort_uniq String.compare (Ids.elements ids @ processes @ Publication.pending entries @
                                 Workspace_tools.pending_transactions entries)

let exchange ?observation (tc : Providers.assembled_tool_call) result =
  "tool_exchange", Yojson.Basic.to_string (`Assoc [
    "call_id", `String tc.call_id; "tool", `String tc.name;
    "args", `String tc.arguments_json; "result", `String result;
    "observation", Option.fold ~none:`Null ~some:(fun id -> `String id) observation])

(* The write-intent protocol has a second, mandatory durable admission in
   Direct_mutation before any filesystem effect. Do not infer this about
   legacy admissions, opaque commands or incomplete journal records. *)
let effect_admitted operation_id (tc : Providers.assembled_tool_call) =
  let protocol = match Tool_dispatch.classify_risk tc.name with
    | Read_only -> "read" | Process_exec -> "process-v1" | Write_workspace -> "write-intent-v1" in
  "effect_admitted.v1", Yojson.Basic.to_string (`Assoc [
    "operation_id", `String operation_id; "protocol", `String protocol;
    "call_id", `String tc.call_id; "tool", `String tc.name;
    "arguments", `String tc.arguments_json])

let effect_settled operation_id =
  "effect_settled.v1", Yojson.Basic.to_string (`Assoc ["operation_id", `String operation_id])

module Process = Process_record

type resolution = Provider | Command of Process.admission | Refuse

let classify ~workspace ~session_id state entries (records,errors) id =
  let outer = List.filter (fun (e:Store.journal_entry) ->
    e.kind="effect_admitted.v1" && field "operation_id" e.payload = Some id) entries in
  let matches (e:Store.journal_entry) =
    field "protocol" e.payload = Some "process-v1" && field "tool" e.payload = Some "run_command" &&
    List.exists (fun (r:tool_request) -> r.name = "run_command" && r.risk = Process_exec &&
      Some (Id.to_string r.call_id) = field "call_id" e.payload) state.in_flight in
  match Process.By_id.find_opt id records, outer with
  | Some (a,prior), _ when errors=[] && Process.owned ~workspace ~session_id a && Process.uncertain prior ->
      (match a.origin,outer with
       | Model,[e] when matches e -> Command a
       | Local,[] -> Command a
       | _ -> Refuse)
  | None,[] when id=Id.to_string (attempt_id state) &&
      (state.phase=Streaming_model || state.phase=Cancelled_uncertain) &&
      List.exists (fun (e:Store.journal_entry) -> e.kind="attempt_admitted" && e.payload=id) entries -> Provider
  | _ -> Refuse

let describe ~workspace ~session_id state entries ids =
  let records,errors = Process.project entries in
  List.map (fun id ->
    let action = classify ~workspace ~session_id state entries (records,errors) id in
    let kind,extra = match action, Process.By_id.find_opt id records with
    | Provider,_ -> "provider",[]
    | _,Some (a,prior) ->
        let cleanup = match prior with
          | Observed r -> `Bool r.cleanup_observed | Unavailable _ -> `Bool false
          | Admitted | Acknowledged -> `Null in
        "process",["origin",`String (Process.origin_name a.origin); "pty",`Bool a.pty;
                   "argv_digest",`String a.argv_digest; "cleanup_observed",cleanup]
    | _ when List.mem id (Publication.pending entries) -> "publication",[]
    | _ -> "recovery_required",[] in
    `Assoc (["operation_id",`String id; "kind",`String kind; "resolvable",`Bool (action<>Refuse)] @ extra)) ids

(* Caller holds exclusive session ownership. Acknowledgement records ignorance,
   not success or cleanup. Cancel the interrupted continuation atomically so a
   subsequent user turn cannot silently resend the interrupted request. *)
let acknowledge store ~workspace ~session_id id =
  let entries = Store.read_journal store ~session_id in
  let ( let* ) = Result.bind in
  let* state = replay ~session_id entries in
  let action = if List.mem id (pending entries) then
    classify ~workspace ~session_id state entries (Process.project entries) id else Refuse in
  let cancel = [event_row Cancel_requested; "turn_stopped","acknowledged_unknown"] in
  let barrier = "context_reset.v1", "external_outcome_unknown" in
  let* rows = match action with
    | Refuse -> Error "not an unresolved command or provider attempt in this session"
    | Provider -> Ok (("attempt_acknowledged.v1",id) :: barrier ::
        (if state.phase=Streaming_model then cancel else []))
    | Command a -> Ok (Process.encode a Acknowledged :: barrier ::
        (if a.origin=Model then effect_settled id :: cancel else [])) in
  Store.append_events store ~session_id rows; Ok ()

let reconcile_effects store ~workspace ~session_id entries state =
  let records, errors = Process.project entries in
  let settlements = Hashtbl.create 16 and edits = Hashtbl.create 16 in
  let intents = Hashtbl.create 16 and malformed = ref false in
  let admissions = List.filter_map (fun (e : Store.journal_entry) ->
    match e.kind with
    | "edit_admission.v1" ->
        (match field "operation_id" e.payload with
         | Some id -> Hashtbl.replace intents id ()
         | None -> malformed := true);
        None
    | "effect_settled.v1" ->
        Option.iter (fun id -> Hashtbl.replace settlements id ()) (field "operation_id" e.payload);
        None
    | "edit_settled.v1" | "edit_not_applied.v1" | "move_settled.v1" ->
        Option.iter (fun id -> Hashtbl.replace edits id e) (field "operation_id" e.payload);
        None
    | "effect_admitted.v1" ->
        (match field "operation_id" e.payload, field "call_id" e.payload,
               field "tool" e.payload, field "arguments" e.payload with
        | Some id, Some call_id, Some name, Some arguments_json ->
            Some (id, field "protocol" e.payload, {Providers.call_id; name; arguments_json})
        | _ -> None)
    | _ -> None) entries in
  let current = ref state in
  List.iter (fun (id, protocol, (tc : Providers.assembled_tool_call)) ->
    if not (Hashtbl.mem settlements id) then (
      let call_id = Id.call tc.call_id in
      let recovered = match Hashtbl.find_opt edits id with
        | _ when protocol=Some "process-v1" && tc.name="run_command" && errors=[] ->
            (match Process.By_id.find_opt id records with
             | None -> Some (false, "Interrupted before process admission; not dispatched.")
             | Some (a, Observed r) when a.origin=Model && r.cleanup_observed &&
                   Process.owned ~workspace ~session_id a ->
                 Some (r.exit_code=0 && not r.timed_out,
                   Printf.sprintf "Recorded process exit=%d timed_out=%b cleanup_observed=true; output unavailable."
                     r.exit_code r.timed_out)
             | _ -> None)
        | _ when protocol<>Some "write-intent-v1" && protocol<>Some "read" -> None
        | Some e when e.kind = "edit_not_applied.v1" ->
            Some (false, "Interrupted operation was not applied.")
        | Some e ->
            Option.map (fun receipt -> true, "Recovered edit with receipt " ^ receipt)
              (field "id" e.payload)
        | None when protocol = Some "write-intent-v1" && tc.name = "edit_files_transaction" ->
            Option.map (fun ok -> ok, (if ok then "Recovered committed multi-file transaction."
              else "Recovered rolled-back multi-file transaction."))
              (Workspace_tools.transaction_effect_outcome entries id)
        | None when protocol = Some "write-intent-v1" && not !malformed &&
                    Tool_dispatch.classify_risk tc.name = Write_workspace &&
                    not (Hashtbl.mem intents id) ->
            Some (false, "Interrupted before file admission; no operation applied.")
        | None when Tool_dispatch.classify_risk tc.name = Read_only ->
            Some (false, "Interrupted read; result unavailable.")
        | None -> None in
      match recovered with
      | Some (ok, result) when List.exists (fun (req : tool_request) ->
            Id.equal req.call_id call_id && req.name = tc.name) !current.in_flight ->
          let outcome = if ok then Tool_ok result else Tool_error result in
          let event = Tool_completed {call_id; outcome} in
          let next, _ = State_machine.step !current event in
          Store.append_events store ~session_id [event_row event; exchange tc result;
            effect_settled id];
          Hashtbl.replace settlements id ();
          current := next
      | _ -> ())) admissions

let recover (ctx : Workspace_tools.host_ctx) =
  let session_id = ctx.session_id and store = ctx.store in
  let read () = Store.read_journal store ~session_id in
  let ( let* ) = Result.bind in
  let entries = read () in
  let* state = replay ~session_id entries in
  let* state,entries = if pending entries=[] then Ok (state,entries) else (
    if Publication.pending entries <> [] then Publication.recover ctx;
    Workspace_tools.reconcile_interrupted_edits ctx;
    reconcile_effects store ~workspace:(Id.to_string ctx.workspace_id) ~session_id (read ()) state;
    let entries = read () in
    let* state = replay ~session_id entries in Ok (state,entries)) in
  (* The dispatcher is synchronous and owns the session. Calls left in a
     batch with no durable admission were never sent to the OS. Invalidate
     the old grant rather than executing it on restart. *)
  match state.phase with
  | (Waiting_for_approval _ | Executing_tools) when pending entries = [] ->
      let reason = "Interrupted before admission; no operation retried." in
      let rows = List.map (fun (r : tool_request) ->
        event_row (Tool_completed {call_id=r.call_id; outcome=Tool_error reason})) state.in_flight in
      let denied = List.map (fun (r : tool_request) ->
        event_row (Approval_denied {call_id=r.call_id; feedback=Some reason})) state.pending_approvals in
      Store.append_events store ~session_id (rows @ denied @ [event_row (Turn_stopped Cancelled);
        "turn_stopped", "cancelled"]);
      let entries = read () in
      let* state = replay ~session_id entries in Ok (state, entries)
  | _ -> Ok (state, entries)
