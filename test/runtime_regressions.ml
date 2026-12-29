open Laccolith_core.Types
open Laccolith_core.State_machine
open Laccolith_host
module Store = Laccolith_store

let check name cond = if not cond then failwith name
let ok = Result.get_ok
let digest text = Content_digest.of_string text |> Content_digest.to_hex
let sid = "test-session"
let call_id = Id.call "call-1"
let request = {call_id; name="edit_file"; risk=Write_workspace; summary="change"}
let rec clean dir =
  Array.iter (fun name ->
    let path = Filename.concat dir name in
    if (Unix.lstat path).st_kind = Unix.S_DIR then clean path else Unix.unlink path)
    (Sys.readdir dir);
  Unix.rmdir dir

let session root f =
  let owner = Session_owner.open_session ~workspace_root:root ~session_id:sid in
  Fun.protect ~finally:(fun () -> Session_owner.close owner) (fun () -> f owner.ctx)

let fixture f =
  let home = Filename.temp_dir "lac-runtime-" "" in
  Fun.protect ~finally:(fun () -> clean home) @@ fun () ->
  Unix.putenv "XDG_STATE_HOME" (Filename.concat home "state");
  let root = Filename.concat home "repo" in
  Unix.mkdir root 0o700;
  f root

let recovery_codec () =
  let open Recovery_record in
  let call : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="c";name="edit_file";arguments_json="{}"} in
  let admitted = Effect_admitted {id="op";protocol=Write_intent;call} in
  check "effect admission preserves v1 wire bytes"
    (encode admitted = ("effect_admitted.v1",
      {|{"operation_id":"op","protocol":"write-intent-v1","call_id":"c","tool":"edit_file","arguments":"{}"}|}));
  check "effect settlement preserves v1 wire bytes"
    (encode (Effect_settled "op") = ("effect_settled.v1", {|{"operation_id":"op"}|}));
  let events = List.map (fun status -> Attempt (status,"op"))
    [Admitted; Uncertain; Cancelled_local; Acknowledged; Settled; Settled_v1] in
  List.iter (fun event -> check "recovery record round trip" (decode (encode event) = Ok (Dispatch event)))
    (admitted :: Effect_settled "op" :: events);
  List.iter (fun kind ->
    check "unsupported settlement cannot be mistaken for metadata" (decode (kind,"{}") = Error Unsupported))
    ["effect_settled"; "effect_admitted.v2"; "attempt_settled.v9"; "edit_admission.v2";
     "edit_undone.v2"; "move_settled.v2"; "undo_not_applied.v2"];
  List.iter (fun row -> check "malformed recovery record" (decode row = Error Malformed))
    ["effect_settled.v1", {|{"operation_id":"op","operation_id":"op"}|};
     "effect_settled.v1", {|{"operation_id":"op","extra":null}|};
     "effect_admitted.v1", {|{"operation_id":"op"}|};
     "effect_admitted.v1",
       {|{"operation_id":"op","protocol":"read","call_id":"c","tool":"edit_file","arguments":"{}"}|};
     "attempt_admitted", ""; "edit_settled.v1", {|{"operation_id":"op","id":"receipt"}|};
     "edit_admission.v1", "{"];
  let rows = List.mapi (fun seq (kind,payload) : Store.journal_entry ->
    {seq;session_id=sid;kind;payload;created_at=""}) in
  let pending events = Recovery.pending (rows events) in
  check "attempt and tool settlements have separate namespaces"
    (pending [encode admitted; encode (Attempt (Settled_v1,"op"))] =
       ["invalid_attempt_transition:1";"op"] &&
     pending [encode (Attempt (Admitted,"op")); encode (Effect_settled "op")] =
       ["invalid_effect_transition:1";"op"]);
  check "unknown and malformed settlements stay pending and distinguishable"
    (pending [encode admitted; "effect_settled.v2","{}"; "effect_settled.v1","{}"] =
      ["invalid_record:2"; "op"; "unsupported_effect:1"]);
  check "observations have no admission or settlement authority"
    (pending ["durability_uncertain.v1","{}"; "edit_reconcile_conflict.v1","{}"] = [] &&
     pending [encode admitted; "durability_uncertain.v1", {|{"operation_id":"op"}|}] = ["op"]);
  check "replay distinguishes malformed, unsupported and out-of-phase run events"
    (Recovery.replay ~session_id:sid (rows ["run_event.v1","?"]) = Error "invalid journal event" &&
     Recovery.replay ~session_id:sid (rows ["run_event.v2","?"]) = Error "unsupported journal version" &&
     Result.is_error (Recovery.replay ~session_id:sid (rows [Recovery.event_row (Approval_granted {call_id})])))

let ledger_properties () =
  let open Recovery_record in
  let rows = List.mapi (fun seq (kind,payload) : Store.journal_entry ->
      {seq;session_id=sid;kind;payload;created_at=""}) in
  (* Enumerate all histories up to four rows. The expected language includes
     interrupted prefixes as well as complete operations. At every split,
     extending the prefix must agree with replay from the beginning. *)
  let verify label alphabet valid =
    let rec visit depth history =
      let entries = rows history in
      let full,pending = Recovery.extend Recovery.empty entries in
      let expected = List.assoc_opt history valid in
      check (label ^ " checked transition")
        (match expected with
         | None -> full.problems<>[] && pending<>[]
         | Some ids -> full.problems=[] && pending=ids);
      for split = 0 to depth do
        let prefix = Recovery.project (List.take split entries) in
        let suffix = List.drop split entries in
        check (label ^ " replay across checkpoint")
          (Recovery.extend prefix suffix = (full,pending))
      done;
      if depth < 4 then List.iter (fun row -> visit (depth+1) (history @ [row])) alphabet
    in visit 0 [] in
  let op = "shared-id" in
  let attempt state = encode (Attempt (state,op)) in
  let start = attempt Admitted and unknown = attempt Uncertain and ack = attempt Acknowledged in
  let terminals = [ack;attempt Settled;attempt Settled_v1;attempt Cancelled_local] in
  verify "attempt" (start::unknown::terminals)
    ([[],[]; [start],[op]; [start;unknown],[op]; [start;unknown;ack],[]] @
     List.map (fun terminal -> [start;terminal],[]) terminals);
  let module V = Verification_record in
  let admission : V.admission = {id=op; workspace=digest "ws";session=digest sid;side=Single;
    comparison=None;source=digest "root";postimage=digest "before";argv=digest "true";
    timeout_ms=50;paths=[];sandbox=false} in
  let admit = V.encode (Admitted admission) in
  let settle cleanup = V.encode (Settled (op,V.fingerprint admission,cleanup)) in
  let acknowledged = V.encode (Acknowledged op) in
  verify "verification" [admit;settle true;settle false;acknowledged;V.encode (Settled (op,digest "other",true))]
    [[],[]; [admit],[op]; [admit;settle true],[]; [admit;settle false],[op];
     [admit;acknowledged],[]; [admit;settle false;acknowledged],[]];
  let call : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call";name="read_file";arguments_json="{}"} in
  let dispatch = Recovery.effect_admitted op call and finish = Recovery.effect_settled op in
  verify "effect" [dispatch;finish] [[],[]; [dispatch],[op]; [dispatch;finish],[]];
  let payload = Yojson.Basic.to_string (`Assoc ["id",`String op; "path",`String "a";
    "workspace_scope",`String (digest "ws");"session_scope",`String (digest sid)]) in
  let undo = "undo_admission.v1",payload and failed = "undo_not_applied.v1",payload
  and done_undo = "edit_undone.v1",Yojson.Basic.to_string (`Assoc ["id",`String op]) in
  verify "undo" [undo;failed;done_undo]
    [[],[]; [undo],[op]; [undo;failed],[]; [undo;done_undo],[]; [undo;failed;undo],[op];
     [undo;failed;undo;failed],[]; [undo;failed;undo;done_undo],[]];
  let interleaved = rows [start;dispatch;undo;unknown;finish;failed;undo;ack;done_undo] in
  check "equal IDs in independent protocols settle in any order" (Recovery.pending interleaved=[])

(* Four independent attempts, two protocols. Compare the owner with a small
   reference model, including a crash at a generated checkpoint. QCheck2
   shrinks the event list and the checkpoint on failure. *)
let generated_histories () =
  let module V = Verification_record in
  let open Recovery_record in
  let open QCheck2 in
  let seed = 618032 and count = 1000 in
  let rand = Random.State.make [|seed|] in
  let operation index = Printf.sprintf "op-%d" index in
  let journal seq (index,action) : Store.journal_entry =
    let id = operation index in
    let kind,payload = if index mod 2=0 then
      let a : V.admission = {id;workspace=digest "ws";session=digest sid;source=digest "root";
        side=Single;comparison=None;argv=digest "test";postimage=digest "tree";paths=[];sandbox=false;timeout_ms=70} in
      V.encode (match action with
        | 0 -> Admitted a | 1 -> Settled (id,V.fingerprint a,true)
        | 2 -> Settled (id,V.fingerprint a,false) | 3 -> Acknowledged id
        | _ -> Settled (id,digest "other",true))
    else encode (Attempt ((match action with 0 -> Admitted | 1 -> Settled_v1 | 2 -> Uncertain
      | 3 -> Acknowledged | _ -> Cancelled_local),id)) in
    {seq;session_id=sid;kind;payload;created_at=""} in
  let property (cut,history) =
    let stages = Array.make 4 `New and errors = ref 0 in
    List.iter (fun (index,action) ->
      let previous = stages.(index) in
      stages.(index) <- (match previous,action with
        | `New,0 -> `Started | `Started,2 -> `Unknown
        | `Started,1 | (`Started|`Unknown),3 -> `Closed
        | `Started,4 when index mod 2=1 -> `Closed
        | _ -> incr errors; previous)) history;
    let expected state = Array.to_list stages |> List.mapi (fun i s -> i,s)
      |> List.filter_map (fun (i,s) -> if s=state then Some (operation i) else None) in
    let rows = List.mapi journal history in
    let ledger,pending = Recovery.extend Recovery.empty rows in
    let prefix = Recovery.project (List.take cut rows) in
    let active = pending |> List.filter (String.starts_with ~prefix:"op-") in
    List.length ledger.problems = !errors &&
    active=List.sort String.compare (expected `Started @ expected `Unknown) &&
    Recovery.Closed.cardinal ledger.closed=List.length (expected `Closed) &&
    Recovery.extend prefix (List.drop cut rows)=(ledger,pending) in
  let gen = Gen.(pair (int_range 0 40) (list_size (int_range 0 40) (pair (int_range 0 3) (int_range 0 4)))) in
  Test.check_exn ~rand (Test.make ~count ~name:(Printf.sprintf "recovery seed=%d" seed)
    ~print:Print.(pair int (list (pair int int))) gen property);
  let run_id=Id.run "generated" in
  let call_id = Id.call "read" in
  let read={request with call_id;name="read_file";risk=Read_only} in
  let events = [|User_prompt "next";Model_tool_batch [read;request];Model_text_completed "done";
    Approval_granted {call_id=request.call_id};Approval_denied {call_id=request.call_id;feedback=None};
    Tool_completed {call_id;outcome=Tool_ok "contents"};
    Tool_completed {call_id=request.call_id;outcome=Tool_error "failed"};
    Cancel_requested;Turn_stopped Cancelled;Model_tool_batch [read;read];
    Tool_completed {call_id;outcome=Tool_uncertain "interrupted"}|] in
  let histories = Gen.(list_size (int_range 0 80) (int_range 0 (Array.length events-1))) in
  let property indices =
    let rec run state accepted = function
      | [] -> replay ~run_id (List.rev accepted)=Ok state
      | i::rest ->
          let event = events.(i) in
          let old = Id.attempt "generated/0/1" in
          step_for_attempt ~attempt_id:old state event=(state,[]) &&
          match checked_step state event with
          | Error _ -> step state event=(state,[]) && run state accepted rest
          | Ok (next,commands) ->
              (event<>Cancel_requested || (next.in_flight=[] && next.pending_approvals=[] &&
                List.for_all (function Record_uncertain _ -> true | _ -> false) commands)) &&
              run next (event::accepted) rest in
    run (init ~run_id) [] indices in
  Test.check_exn ~rand (Test.make ~count ~name:(Printf.sprintf "event replay seed=%d" seed)
    ~print:Print.(list int) histories property);
  Printf.printf "Generated histories: %d recovery and %d run traces passed (seed %d)\n%!" count count seed

let interrupted_arguments (arguments_json,valid) root = session root @@ fun ctx ->
  let tc : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call-1";name="read_file";arguments_json} in
  let read = {request with name=tc.name; risk=Read_only} in
  Store.append_events ctx.store ~session_id:sid [
    Recovery.event_row (User_prompt "read"); Recovery.event_row (Model_tool_batch [read]);
    Recovery.effect_admitted "op" tc];
  let before = Store.read_journal ctx.store ~session_id:sid in
  let state,entries = ok (Recovery.recover ctx) in
  let exchanges = List.filter (fun (e:Store.journal_entry) -> e.kind="tool_exchange") entries in
  if valid then (
    check "well-formed but rejected read arguments remain replayable"
      (Result.is_error (Tool_dispatch.decode ~name:tc.name arguments_json) &&
       state.in_flight=[] && Recovery.pending entries=[] &&
       match exchanges,state.settled_results with
       | [e], [_,Tool_error _] -> Tool_dispatch.extract_json_string "args" e.payload=Some arguments_json
       | _ -> false))
  else (
    check "malformed nested arguments cannot be published or settled"
      (entries=before && exchanges=[] && state.in_flight=[read] && state.settled_results=[] &&
       Recovery.pending entries<>[]);
    let view = ok (Session_view.load ~recover:true (Session_view.create ()) ctx) in
    check "subsequent request blocked by unresolved admission"
      (view.pending<>[] && Store.read_journal ctx.store ~session_id:sid=before);
    Store.append_events ctx.store ~session_id:sid [Recovery.exchange tc "legacy result"];
    check "malformed historical exchange never reaches request construction"
      (Session_view.load (Session_view.create ()) ctx = Error "invalid journal tool exchange"))

let unproven_settlement scenario root = session root @@ fun ctx ->
  let tc : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call-1";name="edit_file";arguments_json={|{"path":"a","old_text":"before","new_text":"after"}|}} in
  let edit ?(session=sid) post = Yojson.Basic.to_string (`Assoc [
    "operation_id",`String "op"; "id",`String "receipt"; "path",`String "a";
    "kind",`String "edit"; "mode",`Int 0o644;
    "workspace_scope",`String (digest (Id.to_string ctx.workspace_id));
    "session_scope",`String (digest session); "preimage",`String (digest "before");
    "postimage",`String (digest post)]) in
  let admission,settlement = match scenario with
    | `Missing_receipt -> edit "after", ("edit_settled.v1",edit "after")
    | `Different_postimage -> edit "after", ("edit_settled.v1",edit "unrelated")
    | `Foreign_settlement -> edit "after", ("edit_settled.v1",edit ~session:"other" "after")
    | `Foreign_pair ->
        let other = edit ~session:"other" "after" in other, ("edit_settled.v1",other)
    | `Unknown_version -> edit "after", ("edit_settled.v2",edit "after")
    | `Malformed -> edit "after", ("edit_settled.v1", {|{"id":"receipt","operation_id":"op"}|}) in
  Store.append_events ctx.store ~session_id:sid [
    Recovery.event_row (User_prompt "change"); Recovery.event_row (Model_tool_batch [request]);
    Recovery.event_row (Approval_granted {call_id}); Recovery.effect_admitted "op" tc;
    "edit_admission.v1",admission; settlement];
  let before = Store.read_journal ctx.store ~session_id:sid in
  let state,rows = ok (Recovery.recover ctx) in
  let pending = Recovery.pending rows in
  check "unproven receipts cannot reconcile a pending admission"
    (rows=before && List.mem "op" pending &&
     (List.mem scenario [`Foreign_pair; `Missing_receipt] || List.mem "receipt" pending) &&
     state.settled_results=[] && state.in_flight=[request]);
  check "malformed settlement cannot be acknowledged as a provider or command"
    (Result.is_error (Recovery.acknowledge ctx.store ~workspace:(Id.to_string ctx.workspace_id)
       ~session_id:sid "op") && Store.read_journal ctx.store ~session_id:sid=before)

let plan_context () =
  let scope = "a" in
  let row (kind,payload) : Store.journal_entry = {seq=0;session_id=sid;kind;payload;created_at=""} in
  let extend p rows = ok (Planning.extend p (List.map row rows)) in
  let start = extend Planning.empty ["user_prompt","request"] in
  let args = {|{"revision":"0","tasks":[{"id":"new","title":"Scoped work","status":"in_progress"}]}|} in
  let plan,event = ok (Planning.propose start ~scope args) in
  let transcript = [Laccolith_agents.Context_compiler.User_msg "next"] in
  let shared p scope = Planning.context p ~scope transcript <> transcript in
  check "incremental and replayed revisions agree" (extend start [event]=plan);
  check "plan titles follow disclosure scope" (shared plan scope && not (shared plan "other"));
  check "other model cannot amend private plan" (Result.is_error (Planning.propose plan ~scope:"other"
    {|{"revision":"1","tasks":[{"id":"1","title":"Scoped work","status":"completed"}]}|}));
  check "replay rejects stale or unknown plan events"
    (Result.is_error (Planning.extend plan [row event]) &&
     Result.is_error (Planning.extend plan [row ("plan_change.v2","")]));
  check "plan tool cannot change review mode" (Result.is_error (Planning.propose start ~scope
    {|{"revision":"0","review":false,"tasks":[{"id":"new","title":"Work","status":"pending"}]}|}));
  let cancel = Recovery.event_row (Turn_stopped Cancelled) in
  let later = extend plan ["user_prompt","other";cancel;"rewind",""] in
  check "unrelated cancellation retains an earlier plan" (shared later scope);
  List.iter (fun barrier ->
    let private_plan = extend plan [barrier] in
    check "withheld plan remains locally inspectable"
      (private_plan.plan=plan.plan && not (shared private_plan scope));
    let fresh,_ = ok (Planning.change private_plan ~scope ~revision:1 Clear) in
    check "reset retires old task IDs" (fresh.plan.next_id=2 && Planning.visible fresh scope))
    [cancel; "rewind",""; "context_reset.v1",""]

let check_attempts root =
  let open Verification_job in
  let module Plan = Laccolith_core.Plan in
  let profile = ok (Check.profile_of_args ["/usr/bin/true"]) in
  let request ctx id = ok (Attempt.request ctx ~side:Single ~comparison:None
    ~paths:[] ~receipt_id:(Id.receipt id) ~cwd:root ~profile ~require_sandbox:false
    ~postimage_digest:(Check.workspace_tree_digest ~root)) in
  let execute token = Attempt.execute ~worker:local ~should_cancel:(fun () -> false) ~on_progress:ignore token in
  let once label f = check label (match f () with exception Invalid_argument _ -> true | _ -> false) in
  let apply (ctx:Workspace_tools.host_ctx) change =
    let rows = Store.read_journal ctx.store ~session_id:sid in
    let state = ok (Planning.extend Planning.empty rows) in
    let _,row = ok (Planning.change state ~scope:"fixture" ~revision:state.plan.revision change) in
    Store.append_events ctx.store ~session_id:sid [row] in
  session root (fun ctx -> apply ctx Plan.Review);
  session root (fun ctx ->
    check "verification admitted in restored plan review" (Result.is_error (Attempt.admit (request ctx "review")));
    check "unadmitted check changed journal" (List.length (Store.read_journal ctx.store ~session_id:sid)=1);
    apply ctx Plan.Accept;
    check "admission ignored changed session tail" (try
      Store.append_if_current ctx.store ~session_id:sid ~seq:0 ("unexpected","unexpected"); false
      with Store.Storage_error -> true);
    let old = request ctx "old" in
    ctx.generation <- ctx.generation+1;
    check "old verification generation admitted" (Result.is_error (Attempt.admit old));
    let token = request ctx "first" in
    let grant = ok (Attempt.admit token) in
    once "admission alias accepted" (fun () -> Attempt.admit token);
    check "new check dispatched with a pending effect" (Result.is_error (Attempt.admit (request ctx "next")));
    profile.argv.(0) <- "/usr/bin/false";
    let execution,r = ok (execute grant) in
    check "execution arguments changed after admission" (r.exit_code=0);
    once "admitted check executed twice" (fun () -> execute grant);
    ignore (Attempt.settle execution r);
    once "check settled twice" (fun () -> Attempt.settle execution r));
  session root (fun ctx ->
    check "closed attempt admitted after restart" (Result.is_error (Attempt.admit (request ctx "first")));
    let next = ok (Attempt.admit (request ctx "next")) in
    ctx.generation <- ctx.generation+1;
    check "stale admission executed" (Result.is_error (execute next)));
  session root (fun ctx ->
    let _,rows = ok (Recovery.recover ctx) in
    check "abandoned intent revived on restart" (Recovery.pending rows=["next"] &&
      (Verification_log.report ctx.store rows).replayable ["first"]))

let cancelled_comparison side root =
  let open Verification_job in
  let profile = ok (Check.profile_of_args ["/usr/bin/true"]) in
  let stopped = Atomic.make false in
  let id = Check.new_receipt_id () in
  let result = session root (fun ctx ->
    let on_progress step = if step=side then Atomic.set stopped true in
    ok (run ~worker:local ~ctx ~id ~require_sandbox:false ~profile
       ~should_cancel:(fun () -> Atomic.get stopped) ~on_progress
       (Compare {baseline=root; candidate=root; paths=[]}))) in
  let ids = (result.baseline::Option.to_list result.candidate) |>
    List.map (fun (r:Check.run_result) -> Id.to_string r.receipt.id) in
  check "cancelled comparison had an invented candidate" (result.verdict=Cancelled &&
    (Option.is_some result.candidate = (side="Verifying candidate")));
  session root (fun ctx ->
    let _,rows = ok (Recovery.recover ctx) in
    let report = Verification_log.report ctx.store rows in
    check "comparison cancellation lost its linkage" (report.replayable ids && Recovery.pending rows=[] &&
      List.length report.evidence=List.length ids && List.length report.comparisons=1 &&
      Yojson.Basic.Util.member "verdict" (List.hd report.comparisons)=`String "cancelled");
    check "comparison replay used the wrong order" (List.length ids=1 || not (report.replayable (List.rev ids))))

let inspections root = session root @@ fun ctx ->
  let store = ctx.store in
  let append id content =
    Store.append_inspection store ~session_id:sid ~events:["fixture",id] ~id ~metadata:id
      ~content ~limits:{max_entries=3;max_bytes=6} in
  let lookup id text = Store.inspection_contents store ~id ~digest:(digest text) in
  let permanent = Store.put_cas store ~content:"one" in
  append "a" "one"; append "b" "one"; append "c" "two";
  check "storage counted once per digest" (lookup "a" "one"=Some "one");
  check "digest substitution refused" (lookup "a" "two"=None);
  let rows () = Store.read_journal store ~session_id:sid in
  let before = rows () in
  check "duplicate pin rejected" (try append "a" "dup"; false with Store.Storage_error -> true);
  check "settlement and observation rolled back together" (rows ()=before);
  append "d" "two";
  check "count eviction does not resurrect shared pins" (lookup "a" "one"=None && lookup "b" "one"<>None);
  append "e" "more";
  check "byte eviction drops both old pins" (lookup "d" "two"=None && lookup "e" "more"=Some "more");
  append "f" "oversize";
  check "oversize body unavailable without flushing history"
    (lookup "f" "oversize"=None && lookup "e" "more"<>None);
  Store.prune_inspections store {max_entries=0;max_bytes=0};
  check "disabled retention preserves settlement and audit metadata"
    (lookup "e" "more"=None && List.length (rows ())=List.length before+6);
  check "inspection eviction preserves evidence" (Store.get_cas store ~digest:permanent=Some "one")

let approvals root = session root @@ fun ctx ->
  let module Rules = Approval_rules in
  let route = Laccolith_provider.Request_builder.route_of_user_config
      ~name:"fixture" ~base_url:"http://127.0.0.1:11434/v1" ~dialect:"openai_chat_completions"
      ~model:"fixture" ~credential_ref:"none" in
  let rules = Rules.create () in
  let bind ctx = Rules.bind rules ctx route in
  check "opening a raw session does not mint trust" (bind ctx = None);
  let trust_on_launch () = Workspace_state.trust_on_launch ~workspace_root:root
      ~workspace_id:(Id.to_string ctx.workspace_id) in
  trust_on_launch ();
  let default_epoch = bind ctx in
  trust_on_launch ();
  check "launch pins a stable default grant" (Option.is_some default_epoch && bind ctx = default_epoch);
  Workspace_state.revoke ~workspace_root:root;
  trust_on_launch ();
  check "launch never replaces revocation" (bind ctx = None);
  let grant () = Workspace_state.grant ~workspace_root:root
      ~digest:(Workspace_state.policy_digest ~workspace_root:root) in
  let digest = Workspace_state.policy_digest ~workspace_root:root in
  let path = Workspace_state.trust_file ~workspace_root:root in
  List.iter (fun data ->
    Out_channel.with_open_text path (fun oc -> output_string oc data);
    check "trust needs a complete epoch" (bind ctx = None)) [digest; digest ^ "\ntrust-"];
  grant ();
  let epoch = bind ctx in
  check "current grant works" (Option.is_some epoch);
  let scope : Rules.scope = {key=Edit "a";before="1";after="2";label="a"} in
  let follow = {scope with before="2"; after="3"} in
  let g = Rules.start "digest" in
  let remember rule = Rules.finish rules scope rule ~ok:true in
  remember g;
  check "only last installed bytes match" (Rules.lookup rules follow <> None);
  check "stale removes the grant" (Rules.lookup rules scope = None && Rules.lookup rules follow = None);
  remember {g with issued=g.issued -. Rules.lifetime};
  check "expired grant" (Rules.lookup rules follow = None);
  remember {g with issued=g.issued +. 1000.};
  check "clock reversal" (Rules.lookup rules follow = None);
  remember g;
  grant ();
  check "regrant of identical policy changes authority" (bind ctx <> epoch && Rules.lookup rules follow = None);
  remember g;
  ignore (bind {ctx with session_id="fork"});
  check "fork cannot inherit authority" (Rules.lookup rules follow = None);
  remember g;
  ignore (Rules.bind rules {ctx with session_id="fork"} {route with model="another"});
  check "model switch clears approvals" (Rules.lookup rules follow = None)

(* Stop at each persisted state of a single approved tool, close the actual
   SQLite writer and recover using a fresh owner and workspace descriptor. *)
type boundary = Granted | Dispatched | Admitted | Installed | Receipted | Settled | Conflict

let interrupted boundary root =
  let file = Filename.concat root "a" in
  let write text = Out_channel.with_open_bin file (fun oc -> output_string oc text) in
  write "before";
  let tc : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call-1";name="edit_file";
     arguments_json={|{"path":"a","old_text":"before","new_text":"after"}|}} in
  let operation = "tool-1" and receipt = "edit-1" in
  session root (fun ctx ->
    let append rows = Store.append_events ctx.store ~session_id:sid rows in
    append [Recovery.event_row (User_prompt "change"); "user_prompt", "change";
            Recovery.event_row (Model_tool_batch [request]);
            Recovery.event_row (Approval_granted {call_id})];
    if boundary <> Granted then (
      append [Recovery.effect_admitted operation tc];
      if boundary <> Dispatched then (
        let payload = Yojson.Basic.to_string (`Assoc [
          "operation_id",`String operation; "id",`String receipt; "path",`String "a";
          "kind",`String "edit"; "mode", `Int (Unix.stat file).st_perm;
          "workspace_scope",`String (digest (Id.to_string ctx.workspace_id));
          "session_scope",`String (digest sid); "preimage",`String (digest "before");
          "postimage",`String (digest "after")]) in
        let pre = Content_digest.of_string "before" in
        Store.admit_edits ctx.store ~session_id:sid ~events:["edit_admission.v1",payload]
          [receipt,ok (Rel_path.of_string "a"),"before"];
        if boundary <> Admitted then write (if boundary = Conflict then "other" else "after");
        if boundary = Receipted || boundary = Settled then (
          Store.settle_edits ctx.store ~session_id:sid ~event:("edit_settled.v1",payload)
            [receipt,ok (Rel_path.of_string "a"),pre,Content_digest.of_string "after"];
          check "inner settlement cannot settle the outer model effect"
            (Recovery.pending (Store.read_journal ctx.store ~session_id:sid) = [operation]));
        if boundary = Settled then append [Recovery.event_row (Tool_completed {call_id;outcome=Tool_ok "ok"});
            Recovery.exchange tc "ok"; Recovery.effect_settled operation])));
  session root (fun ctx ->
    let state, entries = ok (Recovery.recover ctx) in
    let pending = Recovery.pending entries and content = In_channel.with_open_bin file In_channel.input_all in
    let receipts = Store.list_edit_receipts ctx.store ~session_id:sid in
    (match boundary with
     | Granted -> check "stale grant dropped" (state.phase = Stopped Cancelled && pending=[] && content="before")
     | Dispatched | Admitted -> check "pre-effect interruption"
         (state.phase=Streaming_model && pending=[] && receipts=[] && content="before" &&
          match state.settled_results with [_, Tool_error _] -> true | _ -> false)
     | Installed | Receipted | Settled -> check "settled exactly once"
         (state.phase=Streaming_model && pending=[] && List.length receipts=1 && content="after" &&
          match state.settled_results with [_, Tool_ok _] -> true | _ -> false)
     | Conflict -> check "do not invent a result" (pending<>[] && receipts=[] && content="other"));
    check "second recovery changes nothing" (ok (Recovery.recover ctx) = (state,entries)))

let interrupted_transaction damage root =
  let files = ["a";"b"] in
  List.iter (fun name -> Out_channel.with_open_bin (Filename.concat root name)
    (fun ch -> output_string ch "old")) files;
  let operation_id = "tx-operation" in
  let tc : Laccolith_provider.Providers.assembled_tool_call = {
    call_id="call-1"; name="edit_files_transaction";
    arguments_json={|{"edits":[{"path":"a","old_text":"old","new_text":"new"},{"path":"b","old_text":"old","new_text":"new"}]}|}} in
  session root (fun ctx ->
    Store.append_events ctx.store ~session_id:sid [
      Recovery.event_row (User_prompt "edit"); Recovery.event_row (Model_tool_batch [{request with name=tc.name}]);
      Recovery.event_row (Approval_granted {call_id}); Recovery.effect_admitted operation_id tc];
    let review = ok (Tool_dispatch.prepare ctx ~name:tc.name ~arguments_json:tc.arguments_json) in
    check "reviewed transaction member writes" (review.apply ~operation_id ()).ok);
  (* Reopen after the inner commit but before the model effect was settled. *)
  Option.iter (fun sql ->
    let module Db = Laccolith_sys.Sqlite in
    let db = Db.open_db (Workspace_state.db_path ~workspace_root:root) in
    Fun.protect ~finally:(fun () -> Db.close_db db)
      (fun () -> Db.exec db ~sql ~params:[||])) damage;
  session root (fun ctx ->
    let before = Store.read_journal ctx.store ~session_id:sid in
    let state,entries = ok (Recovery.recover ctx) in
    check "exact transaction receipts required to settle the model effect"
      (match damage,state.settled_results with
       | None,[_,Tool_ok _] -> Recovery.pending entries=[] &&
           List.length (List.filter (fun (e:Store.journal_entry) -> e.kind="effect_settled.v1") entries)=1
       | Some _,[] -> before=entries && List.mem operation_id (Recovery.pending entries)
       | _ -> false);
    check "transaction recovery never replays an install"
      (ok (Recovery.recover ctx)=(state,entries) &&
       List.for_all (fun name -> In_channel.with_open_bin (Filename.concat root name)
         In_channel.input_all="new") files))

let interrupt_process root boundary = session root (fun ctx ->
  let operation = "tool-1" in
  let cancelled = boundary="cancelled" || boundary="cancelled-batch" in
  let arguments_json = if cancelled then {|{"command":"sleep 5"}|} else {|{"command":"echo done"}|} in
  let tc : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call-1";name="run_command";arguments_json} in
  let req = {request with name=tc.name; risk=Process_exec} in
  let batch = if boundary="cancelled-batch" then
    [req; {req with call_id=Id.call "later"}] else [req] in
    Store.append_events ctx.store ~session_id:sid [Recovery.event_row (User_prompt "run");
      "disclosure_scope.v1","scope"; "user_prompt","run";
      Recovery.event_row (Model_tool_batch batch); Recovery.event_row (Approval_granted {call_id});
      Recovery.effect_admitted operation tc];
    if boundary = "admitted" then (
      let a = Process_record.admission ~workspace:(Id.to_string ctx.workspace_id)
          ~session_id:sid ~id:operation ~origin:Model ~pty:false ~argv:["echo";"done"]
          ~timeout_ms:30000 ~max_output_bytes:65536 in
      Store.append_events ctx.store ~session_id:sid [Process_record.encode a Admitted])
    else if cancelled then (
      let proposal = ok (Tool_dispatch.prepare ctx ~name:tc.name ~arguments_json:tc.arguments_json) in
      let result = proposal.apply ~operation_id:operation ~should_cancel:(fun () -> true) () in
      check "command cancellation boundary" (match result.display with
        | Captured {capture={cancelled=true;cleanup_observed=true;_};_} -> true | _ -> false);
      let rows = Store.read_journal ctx.store ~session_id:sid in
      check "cancel happened before outer settlement"
        ((List.hd (List.rev rows)).kind="process_cancelled.v1" && Recovery.pending rows=[operation]))
    else if boundary = "result" then (
      let proposal = ok (Tool_dispatch.prepare ctx ~name:tc.name ~arguments_json:tc.arguments_json) in
      check "command returned" (proposal.apply ~operation_id:operation ()).ok;
      let rows = Store.read_journal ctx.store ~session_id:sid in
      let result = List.find (fun (e:Store.journal_entry) -> e.kind="process_result.v1") rows in
      check "command and host effect share one ID"
        (Tool_dispatch.extract_json_string "operation_id" result.payload = Some operation);
      check "process cleanup retained" (Yojson.Basic.(Util.member "cleanup_observed" (from_string result.payload)) = `Bool true);
      check "outer settlement independent" (Recovery.pending rows = [operation]));
    Unix.kill (Unix.getpid ()) Sys.sigkill)

let rec waitpid_retry pid =
  try Unix.waitpid [] pid
  with Unix.Unix_error (Unix.EINTR, _, _) -> waitpid_retry pid

let process boundary root =
  let exe = Sys.executable_name in
  let pid = Unix.create_process exe [|exe;"--interrupt";root;boundary|] Unix.stdin Unix.stdout Unix.stderr in
  check "host killed at process boundary" (snd (waitpid_retry pid) = Unix.WSIGNALED Sys.sigkill);
  session root (fun ctx ->
    let state, rows = ok (Recovery.recover ctx) in
    check "process reconciliation is idempotent" (ok (Recovery.recover ctx)=(state,rows));
    check "no inferred process success" (match boundary,state.settled_results with
    | "before", [_,Tool_error _] | "result", [_,Tool_ok _] -> Recovery.pending rows=[]
    | "admitted", [] -> Recovery.pending rows=["tool-1"]
    | ("cancelled" | "cancelled-batch"), [_,Tool_error _] ->
        state.phase = Stopped Cancelled && state.pending_approvals=[] && state.in_flight=[] &&
        Recovery.pending rows=[] && Session_history.project ~scope:"scope" rows=[] &&
        (List.hd (List.rev rows)).kind="turn_stopped" &&
        (match checked_step state (User_prompt "fresh") with
         | Ok (_, [Dispatch_model {turn=2;note="fresh";_}]) -> true | _ -> false)
    | _ -> false))

let () = Eio_main.run @@ fun env ->
  Laccolith_host.Native_worker.with_pool ~capacity:4 @@ fun () ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  match Sys.argv with
  | [|_;"--interrupt";root;boundary|] -> interrupt_process root boundary
  | _ ->
  List.iter (fun b -> fixture (process b)) ["before"; "admitted"; "result"; "cancelled"; "cancelled-batch"];
  List.iter (fun damage -> fixture (interrupted_transaction damage))
    [None; Some "DELETE FROM edit_receipts";
     Some "DELETE FROM edit_receipts WHERE rel_path='b'";
     Some "UPDATE edit_receipts SET rel_path='other' WHERE rel_path='b'";
     Some "UPDATE edit_receipts SET postimage_digest=preimage_digest WHERE rel_path='a'"];
  recovery_codec ();
  ledger_properties ();
  generated_histories ();
  List.iter (fun case -> fixture (interrupted_arguments case))
    ["{",false; "null",false; "[]",false; {|{"a":{"x":1,"x":2}}|},false;
     "{unquoted:1}",false; "{}",true; {|{"path":false}|},true];
  List.iter (fun scenario -> fixture (unproven_settlement scenario))
    [`Missing_receipt; `Different_postimage; `Foreign_settlement; `Foreign_pair; `Unknown_version; `Malformed];
  plan_context ();
  fixture inspections;
  fixture approvals;
  fixture check_attempts;
  List.iter (fun side -> fixture (cancelled_comparison side)) ["Verifying baseline";"Verifying candidate"];
  List.iter (fun b -> fixture (interrupted b))
    [Granted; Dispatched; Admitted; Installed; Receipted; Settled; Conflict];
  print_endline "Runtime regressions: grant lifetime, scope changes and effect boundaries passed"
