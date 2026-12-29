open Laccolith_core
open Laccolith_core.Types
open Laccolith_core.State_machine
open Laccolith_host
open Laccolith_provider
module Store = Laccolith_store

let event_row event =
  "run_event.v1", Journal_codec.encode_event ~redact:Store.redact_secrets event

let advance initial entries =
  let rec decode state = function
    | [] -> Ok state
    | (e : Store.journal_entry) :: rest when e.kind = "run_event.v1" ->
        (match Journal_codec.decode_event e.payload with
        | Error _ -> Error "invalid journal event"
        | Ok event ->
            match State_machine.checked_step state event with
            | Ok (next,_) -> decode next rest
            | Error reason -> Error ("invalid journal transition: " ^ transition_error_to_string reason))
    | e :: rest when e.kind = "tool_exchange" ->
        if Recovery_record.valid_exchange e.payload then decode state rest
        else Error "invalid journal tool exchange"
    | e :: rest when e.kind = "verification_receipt.v1" || e.kind="verification_receipt.v2" ->
        (match Journal_codec.decode_receipt e.payload with
        | Error _ -> Error "invalid verification receipt"
        | Ok _ -> decode state rest)
    | e :: _ when String.starts_with ~prefix:"run_event." e.kind ||
                  String.starts_with ~prefix:"verification_receipt." e.kind ->
        Error "unsupported journal version"
    | _ :: rest -> decode state rest
  in decode initial entries

let replay ~session_id = advance (State_machine.init ~run_id:(Id.run session_id))

(* Keep independent namespaces: settling an attempt or receipt can never
   settle a model effect, even if two wire identifiers happen to coincide. *)
module Record = Recovery_record
module By_id = Map.Make(String)
module Process = Process_record
type operation = Verification_id of string | Attempt_id of string | Effect_id of string | Edit_id of string | Undo_id of string
module Closed = Set.Make (struct type t = operation let compare = compare end)
type attempt_phase = Started | Outcome_unknown

type ledger = {
  checks : (Verification_record.admission * attempt_phase) By_id.t;
  attempts : attempt_phase By_id.t;
  effects : Record.admission By_id.t;
  order : (string * int) list;
  edits : Record.edit By_id.t;
  intents : (Record.edit_status * Record.edit) By_id.t;
  undos : Record.undo By_id.t;
  closed : Closed.t;
  processes : unit Process.By_id.t;
  publications : unit Publication.Ids.t;
  transactions : Workspace_tools.transaction_checkpoint;
  problems : string list;
}

let empty = {checks=By_id.empty; attempts=By_id.empty; effects=By_id.empty; order=[]; edits=By_id.empty;
             intents=By_id.empty; undos=By_id.empty; closed=Closed.empty;
             processes=Process.By_id.empty; publications=Publication.Ids.empty;
             transactions=Workspace_tools.empty_transactions; problems=[]}

(* A terminal event consumes only a live admission of its own family.
   Preserve closed IDs across checkpoints to detect a duplicate after the
   original operation has disappeared from the pending list. *)
let checked_record ~seq ledger (record : Record.record) =
  let fresh key = not (Closed.mem key ledger.closed) in
  let close key = Closed.add key ledger.closed in
  match record with
  | Metadata -> Ok ledger
  | Verification (Admitted a) ->
      let key = Verification_id a.id in
      if not (fresh key) || By_id.mem a.id ledger.checks then Error key
      else Ok {ledger with checks=By_id.add a.id (a,Started) ledger.checks}
  | Verification (Settled (id,token,cleanup)) ->
      let key = Verification_id id in
      (match By_id.find_opt id ledger.checks with
       | Some (a,Started) when token=Verification_record.fingerprint a ->
           if cleanup then Ok {ledger with checks=By_id.remove id ledger.checks;closed=close key}
           else Ok {ledger with checks=By_id.add id (a,Outcome_unknown) ledger.checks}
       | _ -> Error key)
  | Verification (Acknowledged id) ->
      let key = Verification_id id in
      if not (By_id.mem id ledger.checks) then Error key
      else Ok {ledger with checks=By_id.remove id ledger.checks;closed=close key}
  | Dispatch (Attempt (status,id)) ->
      let key = Attempt_id id in
      (match status, By_id.find_opt id ledger.attempts with
       | Admitted,None when fresh key ->
           Ok {ledger with attempts=By_id.add id Started ledger.attempts}
       | Uncertain,Some Started ->
           Ok {ledger with attempts=By_id.add id Outcome_unknown ledger.attempts}
       | (Settled | Settled_v1 | Cancelled_local),Some Started
       | Acknowledged,Some (Started | Outcome_unknown) ->
           Ok {ledger with attempts=By_id.remove id ledger.attempts; closed=close key}
       | _ -> Error key)
  | Dispatch (Effect_admitted admission) ->
      let key = Effect_id admission.id in
      if By_id.mem admission.id ledger.effects || not (fresh key) then Error key else
      Ok {ledger with effects=By_id.add admission.id admission ledger.effects;
                      order=(admission.id,seq) :: ledger.order}
  | Dispatch (Effect_settled id) ->
      let key = Effect_id id in
      (match By_id.find_opt id ledger.effects, By_id.find_opt id ledger.intents with
       | None,_ | _,Some (Intent,_) -> Error key
       | Some _,_ ->
           Ok {ledger with effects=By_id.remove id ledger.effects; intents=By_id.remove id ledger.intents;
                           order=List.remove_assoc id ledger.order; closed=close key})
  | Edit (status,edit) ->
      let key = Edit_id edit.receipt in
      let valid = match status, By_id.find_opt edit.receipt ledger.edits with
        | Intent,None -> fresh key
        | (Applied | Not_applied),Some prior -> prior=edit
        | _ -> false in
      if not valid then Error key else
      let next = match status with
        | Intent -> {ledger with edits=By_id.add edit.receipt edit ledger.edits}
        | Applied | Not_applied ->
            {ledger with edits=By_id.remove edit.receipt ledger.edits; closed=close key} in
      (match edit.operation_id with
       | None -> Ok next
       | Some id ->
           let linked = match status, By_id.find_opt id ledger.intents with
             | Intent,None -> true
             | (Applied | Not_applied),Some (Intent,admission) -> admission=edit
             | _ -> false in
           match By_id.find_opt id ledger.effects with
           | Some outer when linked && outer.protocol=Write_intent && outer.call.name=edit.tool ->
               Ok {next with intents=By_id.add id (status,edit) ledger.intents}
           | _ -> Error key)
  | Undo_admitted undo ->
      let key = Undo_id undo.id in
      if By_id.mem undo.id ledger.undos || not (fresh key) then Error key
      else Ok {ledger with undos=By_id.add undo.id undo ledger.undos}
  | Undo_not_applied undo ->
      (* Failed undo attempts may retry against the same receipt. *)
      if By_id.find_opt undo.id ledger.undos <> Some undo then Error (Undo_id undo.id)
      else Ok {ledger with undos=By_id.remove undo.id ledger.undos}
  | Undone id ->
      let key = Undo_id id in
      if not (By_id.mem id ledger.undos) then Error key
      else Ok {ledger with undos=By_id.remove id ledger.undos; closed=close key}

let project ?(initial=empty) entries =
  let add ledger (e:Store.journal_entry) =
    let invalid prefix = {ledger with problems=(prefix ^ string_of_int e.seq) :: ledger.problems} in
    match Record.decode (e.kind,e.payload) with
    | Error Malformed -> invalid "invalid_record:"
    | Error Unsupported -> invalid "unsupported_effect:"
    | Ok record ->
        match checked_record ~seq:e.seq ledger record with
        | Ok next -> next
        | Error (Verification_id _) -> invalid "invalid_verification_transition:"
        | Error (Attempt_id _) -> invalid "invalid_attempt_transition:"
        | Error (Effect_id _) -> invalid "invalid_effect_transition:"
        | Error (Edit_id _) -> invalid "invalid_edit_transition:"
        | Error (Undo_id _) -> invalid "invalid_undo_transition:"
  in
  List.fold_left add initial entries

let collect_pending ledger processes publications transactions =
  let ids map acc = By_id.fold (fun id _ acc -> id :: acc) map acc in
  let pending = ledger.problems |> ids ledger.checks |> ids ledger.attempts |> ids ledger.effects
      |> ids ledger.edits |> ids ledger.undos in
  List.sort_uniq String.compare (pending @ processes @ publications @ transactions)

let outstanding entries ledger processes =
  collect_pending ledger (Process.outstanding processes) (Publication.pending entries)
    (Workspace_tools.pending_transactions entries)

(* Session_view only retains this checkpoint when every family is settled.
   Retaining completed IDs prevents two complete but duplicate operation
   pairs straddling the checkpoint from looking like independent successes. *)
let extend initial entries =
  let ledger = project ~initial entries in
  let processes,p = Process.extend initial.processes entries in
  let publications,w = Publication.extend initial.publications entries in
  let transactions,t = Workspace_tools.extend_transactions initial.transactions entries in
  {ledger with processes;publications;transactions}, collect_pending ledger p w t

let pending entries = snd (extend empty entries)

let exchange ?observation (tc : Providers.assembled_tool_call) result =
  "tool_exchange", Yojson.Basic.to_string (`Assoc [
    "call_id", `String tc.call_id; "tool", `String tc.name;
    "args", `String tc.arguments_json; "result", `String result;
    "observation", Option.fold ~none:`Null ~some:(fun id -> `String id) observation])

(* The write-intent protocol has a second, mandatory durable admission in
   Direct_mutation before any filesystem effect. Do not infer this about
   legacy admissions, opaque commands or incomplete journal records. *)
let effect_admitted id (call : Providers.assembled_tool_call) =
  Record.encode (Effect_admitted {id; protocol=Record.protocol_for call.name; call})
let effect_settled id = Record.encode (Effect_settled id)

type resolution = Provider | Verification of Verification_record.admission | Command of Process.admission | Refuse

let matches state (admission : Record.admission) =
  List.exists (fun (req : tool_request) ->
    req.name = admission.call.name && req.risk = Tool_dispatch.classify_risk admission.call.name &&
    Id.to_string req.call_id = admission.call.call_id) state.in_flight

let classify ~workspace ~session_id state ledger (records,errors) id =
  if ledger.problems <> [] || errors <> [] then Refuse else
  match By_id.find_opt id ledger.checks with
  | Some (a,_) when Verification_record.owned ~workspace ~session_id a &&
                    not (Process.By_id.mem id records || By_id.mem id ledger.effects || By_id.mem id ledger.attempts) ->
      Verification a
  | Some _ -> Refuse
  | None ->
  match Process.By_id.find_opt id records, By_id.find_opt id ledger.effects with
  | Some (a,prior), outer when Process.owned ~workspace ~session_id a && Process.uncertain prior ->
      (match a.origin,outer with
       | Model,Some ({protocol=Process;_} as e) when matches state e -> Command a
       | Local,None -> Command a
       | _ -> Refuse)
  | None,None when id=Id.to_string (attempt_id state) &&
      (state.phase=Streaming_model || state.phase=Cancelled_uncertain) &&
      By_id.mem id ledger.attempts -> Provider
  | _ -> Refuse

let describe ~workspace ~session_id state entries ids =
  let records,errors = Process.project entries and ledger = project entries in
  let publications = Publication.pending entries in
  List.map (fun id ->
    let action = classify ~workspace ~session_id state ledger (records,errors) id in
    let kind,extra = match action, Process.By_id.find_opt id records with
    | Provider,_ -> "provider",[]
    | Verification a,_ -> "verification",["side",`String (Verification_record.side_name a.side);
        "argv_digest",`String a.argv; "postimage",`String a.postimage]
    | _,Some (a,prior) ->
        let cleanup = match prior with
          | Observed r | Cancelled r -> `Bool r.cleanup_observed | Unavailable _ -> `Bool false
          | Admitted | Acknowledged -> `Null in
        "process",["origin",`String (Process.origin_name a.origin); "pty",`Bool a.pty;
                   "argv_digest",`String a.argv_digest; "cleanup_observed",cleanup]
    | _ when List.mem id publications -> "publication",[]
    | _ -> "recovery_required",[] in
    `Assoc (["operation_id",`String id; "kind",`String kind; "resolvable",`Bool (action<>Refuse)] @ extra)) ids

(* Caller holds exclusive session ownership. Acknowledgement records ignorance,
   not success or cleanup. Cancel the interrupted continuation atomically so a
   subsequent user turn cannot silently resend the interrupted request. *)
let acknowledge store ~workspace ~session_id id =
  let entries = Store.read_journal store ~session_id in
  let ( let* ) = Result.bind in
  let* state = replay ~session_id entries in
  let ledger = project entries and processes = Process.project entries in
  let action = if List.mem id (outstanding entries ledger processes) then
    classify ~workspace ~session_id state ledger processes id else Refuse in
  let cancel = [event_row Cancel_requested; "turn_stopped","acknowledged_unknown"] in
  let barrier = "context_reset.v1", "external_outcome_unknown" in
  let* rows = match action with
    | Refuse -> Error "not an unresolved command, verification or provider attempt in this session"
    | Verification _ -> Ok [Verification_record.encode (Acknowledged id); barrier]
    | Provider -> Ok (Record.encode (Attempt (Acknowledged,id)) :: barrier ::
        (if state.phase=Streaming_model then cancel else []))
    | Command a -> Ok (Process.encode a Acknowledged :: barrier ::
        (if a.origin=Model then effect_settled id :: cancel else [])) in
  Store.append_events store ~session_id rows; Ok ()

(* A confirmed stop consumes the command and ends its turn. Both the live
   owner and a replacement owner must record this as one SQLite batch. *)
let cancelled_command ?observation state id (tc:Providers.assembled_tool_call) =
  let ( let* ) = Result.bind in
  let reason = "Command cancelled. Earlier effects may remain." in
  let event = Tool_completed {call_id=Id.call tc.call_id; outcome=Tool_error reason} in
  let* next,_ = checked_step state event in
  let stopped = Turn_stopped Cancelled in
  let* final,_ = checked_step next stopped in
  Ok (final, [event_row event; exchange ?observation tc reason; effect_settled id;
              event_row stopped; "turn_stopped","cancelled"])

type recovered = Returned of bool * string | Command_cancelled

let reconcile_effects store ~workspace ~session_id entries state ledger (records,errors) =
  let receipts = lazy (Store.list_edit_receipts store ~session_id) in
  let recover after_seq (admission : Record.admission) =
    let id = admission.id in
    match admission.protocol with
    | Process ->
        if errors <> [] then None else
        (match Process.By_id.find_opt id records with
         | None -> Some (Returned (false, "Interrupted before process admission; not dispatched."))
         | Some ((a : Process.admission), Process.Cancelled r) when a.origin=Model && r.cleanup_observed &&
               Process.owned ~workspace ~session_id a ->
             Some Command_cancelled
         | Some ((a : Process.admission), Process.Observed r) when a.origin=Model && r.cleanup_observed &&
               Process.owned ~workspace ~session_id a ->
             let launch = Option.value ~default:Laccolith_sys.Proc.Unknown r.launch in
             Some (Returned (launch=Executed && r.exit_code=0 && not r.timed_out,
               Printf.sprintf "Recorded process exit=%d timed_out=%b launch=%s cleanup_observed=true; output unavailable."
                 r.exit_code r.timed_out (Laccolith_sys.Proc.launch_name launch)))
         | _ -> None)
    | Read -> Some (Returned (false, "Interrupted read; result unavailable."))
    | Write_intent when admission.call.name = "edit_files_transaction" ->
        Option.map (fun ok -> Returned (ok, (if ok then "Recovered committed multi-file transaction."
          else "Recovered rolled-back multi-file transaction.")))
          (Workspace_tools.transaction_effect_outcome ~workspace ~session_id
             ~receipts:(Lazy.force receipts) ~after_seq entries id)
    | Write_intent ->
        match By_id.find_opt id ledger.intents with
        | None -> Some (Returned (false, "Interrupted before file admission; no operation applied."))
        | Some (_,edit) when not (Record.owned ~workspace ~session_id edit.scope) -> None
        | Some (Intent,_) -> None
        | Some (Not_applied,_) -> Some (Returned (false, "Interrupted operation was not applied."))
        | Some (Applied,edit) ->
            if List.exists (Record.matches_receipt edit) (Lazy.force receipts) then
              Some (Returned (true, "Recovered edit with receipt " ^ edit.receipt))
            else None
  in
  let settle current (id,after_seq) =
    match By_id.find_opt id ledger.effects with
    | Some admission when matches current admission ->
        (match recover after_seq admission with
         | None -> current
         | Some Command_cancelled ->
             (match cancelled_command current id admission.call with
              | Error _ -> current
              | Ok (next, events) -> Store.append_events store ~session_id events; next)
         | Some (Returned (ok,result)) ->
             let call_id = Id.call admission.call.call_id in
             let outcome = if ok then Tool_ok result else Tool_error result in
             let event = Tool_completed {call_id; outcome} in
             match State_machine.checked_step current event with
             | Error _ -> current
             | Ok (next,_) ->
                 Store.append_events store ~session_id [event_row event; exchange admission.call result;
                   effect_settled id];
                 next)
    | _ -> current
  in
  if ledger.problems=[] then ignore (List.fold_left settle state (List.rev ledger.order))

let recover (ctx : Workspace_tools.host_ctx) =
  let session_id = ctx.session_id and store = ctx.store in
  let read () = Store.read_journal store ~session_id in
  let ( let* ) = Result.bind in
  let entries = read () in
  let* state = replay ~session_id entries in
  let ledger = project entries and processes = Process.project entries in
  let unresolved = outstanding entries ledger processes in
  (* The exclusive session owner appends only workspace or settlement rows
     here. Extend the ledger with each suffix instead of decoding old rows
     again. No recovery step can launch or acknowledge a process. *)
  let refresh state entries ledger =
    let seq = List.fold_left (fun _ (e:Store.journal_entry) -> e.seq) 0 entries in
    let suffix = Store.read_journal_after store ~session_id ~seq in
    let* state = advance state suffix in
    Ok (state, (if suffix=[] then entries else entries @ suffix), project ~initial:ledger suffix) in
  let* state,entries,unresolved =
    if unresolved=[] || ledger.problems<>[] then Ok (state,entries,unresolved) else (
      if Publication.pending entries <> [] then Publication.recover ctx;
      Workspace_tools.reconcile_interrupted_edits ctx;
      let* state,entries,ledger = refresh state entries ledger in
      reconcile_effects store ~workspace:(Id.to_string ctx.workspace_id) ~session_id
        entries state ledger processes;
      let* state,entries,ledger = refresh state entries ledger in
      Ok (state,entries,outstanding entries ledger processes)) in
  (* The dispatcher is synchronous and owns the session. Calls left in a
     batch with no durable admission were never sent to the OS. Invalidate
     the old grant rather than executing it on restart. *)
  match state.phase with
  | (Waiting_for_approval _ | Executing_tools) when unresolved = [] ->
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
