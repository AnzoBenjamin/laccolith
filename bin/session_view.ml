(* Session-owner-local optimization, never a persistent source of authority.
   Keep only settled checkpoints so no admission can cross the suffix boundary.
   A new owner or fork replays the original journal, including all receipts. *)
open Laccolith_core
open Laccolith_host
module Store = Laccolith_store

type projection = {
  state : State_machine.run_state;
  history : Session_history.history;
  planning : Planning.state;
  count : int;
  seq : int;
  pending : string list;
}

type t = (Store.t * string * projection * Recovery.ledger) option ref
let create () : t = ref None
let stable p = p.pending = [] && match p.state.phase with
  | Idle | Completed | Stopped _ | Cancelled_uncertain -> true
  | Streaming_model | Executing_tools | Waiting_for_approval _ -> false

let ( let* ) = Result.bind
let load ?(recover=false) (cursor:t) (ctx:Workspace_tools.host_ctx) =
  let store = ctx.store and session_id = ctx.session_id in
  let save initial history previous count seq state rows =
    let ledger,pending = Recovery.extend initial rows in
    let* planning = Planning.extend previous rows in
    let last = List.fold_left (fun _ (e:Store.journal_entry) -> e.seq) seq rows in
    let p = {state; planning; history=Session_history.extend history rows; pending;
             seq=last; count=count + List.length rows} in
    cursor := (if stable p then Some (store,session_id,p,ledger) else None);
    Ok p in
  let cold () =
    let* state,rows = if recover then Recovery.recover ctx else
      let rows = Store.read_journal store ~session_id in
      let* state = Recovery.replay ~session_id rows in Ok (state,rows) in
    save Recovery.empty [] Planning.empty 0 0 state rows in
  match !cursor with
  | Some (db,sid,p,ledger) when db == store && sid=session_id ->
      (match Store.read_journal_after store ~session_id ~seq:p.seq with
       | [] -> Ok p
       | rows ->
           let* state = Recovery.advance p.state rows in
           let* next = save ledger p.history p.planning p.count p.seq state rows in
           if recover && not (stable next) then cold () else Ok next)
  | _ -> cold ()
