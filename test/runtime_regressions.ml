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
  check "duplicate pin rejected" (try append "a" "dup"; false with Failure _ -> true);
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

let interrupt_process root boundary = session root (fun ctx ->
  let operation = "tool-1" in
  let tc : Laccolith_provider.Providers.assembled_tool_call =
    {call_id="call-1";name="run_command";arguments_json={|{"command":"echo done"}|}} in
  let req = {request with name=tc.name; risk=Process_exec} in
    Store.append_events ctx.store ~session_id:sid [Recovery.event_row (User_prompt "run");
      Recovery.event_row (Model_tool_batch [req]); Recovery.event_row (Approval_granted {call_id});
      Recovery.effect_admitted operation tc];
    if boundary = "admitted" then (
      let a = Process_record.admission ~workspace:(Id.to_string ctx.workspace_id)
          ~session_id:sid ~id:operation ~origin:Model ~pty:false ~argv:["echo";"done"]
          ~timeout_ms:30000 ~max_output_bytes:65536 in
      Store.append_events ctx.store ~session_id:sid [Process_record.encode a Admitted])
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
    | _ -> false))

let () = Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  match Sys.argv with
  | [|_;"--interrupt";root;boundary|] -> interrupt_process root boundary
  | _ ->
  List.iter (fun b -> fixture (process b)) ["before"; "admitted"; "result"];
  plan_context ();
  fixture inspections;
  fixture approvals;
  List.iter (fun b -> fixture (interrupted b))
    [Granted; Dispatched; Admitted; Installed; Receipted; Settled; Conflict];
  print_endline "Runtime regressions: grant lifetime, scope changes and effect boundaries passed"
