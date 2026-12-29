(* The host owns durable transitions. Neither the CPU worker nor a provider
   callback can submit a settlement. A new owner can read the intent but
   cannot reconstruct the live token or automatically retry the command. *)
open Laccolith_core.Types
open Laccolith_host
module Store = Laccolith_store
module Record = Verification_record
module Check = Laccolith_verify
module Json = Yojson.Basic

type _ request =
  | Single : string -> Check.run_result request
  | Compare : {baseline:string; candidate:string; paths:string list} -> Check.comparison_result request

type worker = { run : 'a. (unit -> 'a) -> 'a }
let local = {run=Runtime_io.blocking}
let ( let* ) = Result.bind

module Attempt : sig
  type requested
  type admitted
  type executing
  type settled
  type _ t
  val request : Workspace_tools.host_ctx -> side:Record.side -> comparison:string option ->
    paths:string list -> receipt_id:Id.receipt Id.t -> cwd:string -> postimage_digest:Content_digest.t ->
    profile:Check.profile -> require_sandbox:bool -> (requested t,Laccolith_sys.sys_error) result
  val admit : requested t -> (admitted t,Laccolith_sys.sys_error) result
  val execute : worker:worker -> should_cancel:(unit -> bool) -> on_progress:(string -> unit) ->
    admitted t -> (executing t * Check.run_result,Laccolith_sys.sys_error) result
  val settle : executing t -> Check.run_result -> settled t
end = struct
  type requested
  type admitted
  type executing
  type settled
  type _ t = {
    ctx:Workspace_tools.host_ctx; generation:int; record:Record.admission;
    cwd:string; profile:Check.profile; postimage_digest:Content_digest.t; used:bool Atomic.t;
  }
  let request (ctx:Workspace_tools.host_ctx) ~side ~comparison ~paths ~receipt_id ~cwd
      ~postimage_digest ~(profile:Check.profile) ~require_sandbox =
    let profile = {profile with argv=Array.copy profile.argv} in
    let generation = ctx.generation in
    if Array.length profile.argv=0 || profile.timeout_ms<=0 || profile.timeout_ms>0x7fffffff ||
       List.exists (fun p -> Result.is_error (Rel_path.of_string p) || Disclosure_policy.text p<>p) paths
    then Error Laccolith_sys.Invalid_path else
    let* source = try Ok (Workspace_state.identity cwd) with
      | Unix.Unix_error (ENOENT,_,_) -> Error Laccolith_sys.Not_found
      | Unix.Unix_error _ | Sys_error _ -> Error Laccolith_sys.Unavailable in
    let record : Record.admission = {
      id=Id.to_string receipt_id; workspace=Id.to_string ctx.workspace_id;
      session=Record.hash ctx.session_id; source; comparison;side;paths;
      postimage=Content_digest.to_hex postimage_digest;
      argv=Record.hash (Json.to_string (Record.strings (Array.to_list profile.argv)));
      sandbox=require_sandbox || profile.level=Validated; timeout_ms=profile.timeout_ms} in
    Ok {ctx;generation;record;cwd;profile;postimage_digest;used=Atomic.make false}

  let advance t =
    if Atomic.exchange t.used true then invalid_arg "verification attempt consumed";
    {t with used=Atomic.make false}

  let current t = t.ctx.generation=t.generation &&
    Record.owned ~workspace:(Id.to_string t.ctx.workspace_id) ~session_id:t.ctx.session_id t.record

  let admit t =
    let next = advance t in
    let event = Record.encode (Admitted t.record) in
    let store = t.ctx.store and session_id = t.ctx.session_id in
    let rows = Store.read_journal store ~session_id in
    let ledger,pending = Recovery.extend Recovery.empty rows in
    let permitted = match Planning.extend Planning.empty rows, Recovery.replay ~session_id rows with
      | Ok planning, Ok {phase=(Idle | Completed | Stopped _ | Cancelled_uncertain);_} ->
          Laccolith_core.Plan.permits planning.plan Verify
      | _ -> false in
    if not permitted || not (current t) || pending<>[] ||
       Recovery.Closed.mem (Verification_id t.record.id) ledger.closed ||
       Store.redact_secrets (snd event)<>snd event ||
       (try Record.decode event<>Admitted t.record with Exit -> true)
    then Error Laccolith_sys.Unavailable else (
      let seq = List.fold_left (fun _ (e:Store.journal_entry) -> e.seq) 0 rows in
      Store.append_if_current store ~session_id ~seq event;
      Ok next)

  let execute ~worker ~should_cancel ~on_progress t =
    let next = advance t in
    let {record;profile;postimage_digest;cwd;_} = t in
    let receipt_id = Id.receipt record.id in
    if not (current t) then Error Laccolith_sys.Unavailable else
    (* The worker sees the frozen invocation, never the session context. *)
    let* result = worker.run (fun () ->
      Check.run_profile ~receipt_id ~implementation_paths:record.paths ~require_sandbox:record.sandbox
        ~cwd ~postimage_digest ~profile ~should_cancel ~on_progress ()) in
    Ok (next,result)

  let settle t (result:Check.run_result) =
    let next = advance t in
    let id = t.record.id in
    if Id.to_string result.receipt.id<>id || result.receipt.postimage_digest<>t.postimage_digest then
      invalid_arg "verification receipt mismatch";
    let admission = Record.fingerprint t.record in
    let settlement = Record.encode (Settled (id,admission,result.receipt.cleanup_observed)) in
    let stdout,stderr = Verification_log.streams result in
    let contents = [stdout; stderr] in
    Store.append_with_artifacts t.ctx.store ~session_id:t.ctx.session_id ~contents
      (fun refs -> Verification_log.rows ~source:t.cwd ~admission result refs @ [settlement]);
    next
end

let run : type a. worker:worker -> ctx:Workspace_tools.host_ctx -> id:Id.receipt Id.t ->
    require_sandbox:bool -> profile:Check.profile -> should_cancel:(unit -> bool) ->
    on_progress:(string -> unit) -> a request -> (a,Laccolith_sys.sys_error) result =
  fun ~worker ~ctx ~id ~require_sandbox ~profile ~should_cancel ~on_progress request ->
  let profile = {profile with argv=Array.copy profile.argv} in
  let paths,comparison = match request with
    | Single _ -> [],None
    | Compare {paths;_} -> List.sort_uniq String.compare paths,Some (Id.to_string id) in
  let scan root = worker.run (fun () -> Check.workspace_tree_digest ~root) in
  let side side receipt_id cwd postimage_digest =
    let* request = Attempt.request ctx ~side ~comparison ~paths ~receipt_id ~cwd
      ~postimage_digest ~profile ~require_sandbox in
    let* admitted = Attempt.admit request in
    let* execution,result = Attempt.execute ~worker ~should_cancel ~on_progress admitted in
    let (_ : Attempt.settled Attempt.t) = Attempt.settle execution result in
    Ok result in
  match request with
  | Single cwd -> side Record.Single id cwd (scan cwd)
  | Compare {baseline=baseline_cwd;candidate=candidate_cwd;_} ->
      let base = scan baseline_cwd in
      let cand = scan candidate_cwd in
      on_progress "Verifying baseline";
      let* baseline = side Baseline id baseline_cwd base in
      let* candidate =
        if baseline.receipt.verdict=Cancelled || not baseline.receipt.cleanup_observed then Ok None
        else (
          on_progress "Verifying candidate";
          Result.map Option.some (side Candidate (Check.new_receipt_id ()) candidate_cwd cand)) in
      let comparison = worker.run (fun () ->
        Check.compare_results ~baseline_cwd ~candidate_cwd ~baseline ~candidate) in
      let kind,payload = Verification_log.comparison_row ~baseline:comparison.baseline.receipt
        ~candidate:(Option.map (fun (r:Check.run_result) -> r.receipt) comparison.candidate) in
      Store.append_with_artifacts ctx.store ~session_id:ctx.session_id
        ~contents:[] (fun _ -> [kind,payload]);
      Ok comparison

let standalone ~require_sandbox ~profile request =
  let id = Check.new_receipt_id () in
  let owner = Session_owner.open_session ~workspace_root:(Sys.getcwd ())
      ~session_id:(Id.to_string id) in
  Fun.protect ~finally:(fun () -> Session_owner.close owner) @@ fun () ->
  Engine.with_interrupt (fun should_cancel ->
    run ~worker:local ~ctx:owner.ctx ~id ~require_sandbox ~profile ~should_cancel ~on_progress:ignore request)
