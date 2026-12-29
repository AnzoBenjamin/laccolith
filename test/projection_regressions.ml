(* Exercise the SQLite and codec boundary. Timings are diagnostics, never
   thresholds; cardinality and exact agreement with full replay are gates. *)
module Store = Laccolith_store
let check name b = if not b then failwith name
let timed f =
  let start = Unix.gettimeofday () in
  let x = f () in
  x, (Unix.gettimeofday () -. start) *. 1000.

let turn i =
  let prompt = Printf.sprintf "prompt %d" i in
  let answer = Printf.sprintf "answer %d %s" i (String.make 256 'a') in
  [Recovery.event_row (User_prompt prompt); "disclosure_scope.v1", "scope";
   "user_prompt",prompt; "attempt_admitted",prompt; "attempt_settled",prompt;
   Recovery.event_row (Model_text_completed answer); "assistant_reply",answer]

let closed_ids (ctx:Laccolith_host.Workspace_tools.host_ctx) =
  let module Process = Laccolith_host.Process_record in
  let module Digest = Laccolith_core.Types.Content_digest in
  let hash value = Digest.to_hex (Digest.of_string value) in
  let duplicate session_id first again =
    let ctx = {ctx with session_id} in
    Store.create_session ctx.store ~workspace_root:ctx.workspace_root ~session_id;
    let append = Store.append_events ctx.store ~session_id in
    let cursor = Session_view.create () in
    let project cursor = Result.get_ok (Session_view.load cursor ctx) in
    append first;
    check (session_id ^ " prefix settled") (Session_view.stable (project cursor));
    append again;
    let warm = project cursor and cold = project (Session_view.create ()) in
    check (session_id ^ " warm replay missed reused identity")
      (warm.pending<>[] && warm.pending=cold.pending && not (Session_view.stable warm)) in
  let proc = Process.admission ~workspace:"fixture" ~session_id:"local-process" ~id:"same"
      ~origin:Local ~pty:false ~argv:["echo";"x"] ~timeout_ms:120 ~max_output_bytes:50 in
  let pair = [Process.encode proc Admitted; Process.encode proc (Observed
      {launch=Some Executed;exit_code=0;timed_out=false;truncated=false;cleanup_observed=true})] in
  duplicate "local-process" pair pair;
  let tx session id op =
    let row extra = Yojson.Basic.to_string (`Assoc
      (["transaction_id",`String id; "workspace_scope",`String (hash "fixture");
        "session_scope",`String (hash session)] @ extra)) in
    let link fields = row (("operation_id",`String op) :: fields) in
    ["tx_intent.v1",link ["index",`Int 0; "path",`String "a"; "mode",`Int 0o644;
       "preimage",`String (hash "before"); "postimage",`String (hash "after")];
     "tx_preflight_ok.v1",link ["file_count",`Int 1];
     "tx_not_applied.v1",row []] in
  let same = tx "tx-repeat" "a" "operation" in
  duplicate "tx-repeat" same same;
  duplicate "tx-link" (tx "tx-link" "a" "operation") (tx "tx-link" "b" "operation")

let run store ws_handle =
  let session_id = "long-session" in
  Store.create_session store ~workspace_root:"fixture" ~session_id;
  let append rows = Store.append_events store ~session_id rows in
  append (List.init 2000 turn |> List.concat);
  let full () =
    let rows = Store.read_journal store ~session_id in
    let state = Result.get_ok (Recovery.replay ~session_id rows) in
    check "no pending" (Recovery.pending rows = []);
    state, Session_history.project ~scope:"scope" rows, rows in
  let ((state,_,rows),cold) = timed full in
  let (drawer,hot) = timed (fun () -> Store.recent_journal store ~session_id ~limit:6) in
  check "drawer suffix" (drawer=List.drop (List.length rows-6) rows);
  check "negative limits" (Store.recent_journal store ~session_id ~limit:(-1)=[]);
  check "long replay" (state.turn_index=2000);
  let ctx : Laccolith_host.Workspace_tools.host_ctx = {
    workspace_id=Laccolith_core.Types.Id.workspace "fixture"; workspace_root="fixture"; ws_handle;
    store; session_id; generation=0} in
  closed_ids ctx;
  let cursor = Session_view.create () in
  let compare () =
    let p = Result.get_ok (Session_view.load cursor ctx) in
    let expected,history,entries = full () in
    check "complete incremental projection" (p.state=expected && p.count=List.length entries &&
      p.pending=[] && Session_history.items ~scope:"scope" p.history=history &&
      Session_history.items p.history=Session_history.project entries) in
  compare ();
  let seq = (List.hd (List.rev rows)).seq in
  append (turn 2001);
  let (delta,delta_ms) = timed (fun () -> Store.read_journal_after store ~session_id ~seq) in
  check "suffix only" (List.length delta=7 && List.for_all (fun (e:Store.journal_entry) -> e.seq>seq) delta);
  let (_,update) = timed (fun () -> ignore (Result.get_ok (Session_view.load cursor ctx))) in
  compare ();
  append ["rewind","conversation"];
  compare ();
  append (List.map (function "disclosure_scope.v1",_ -> "disclosure_scope.v1","other" | x -> x) (turn 2002));
  compare ();
  append ["rewind","conversation"];
  compare ();
  let _,prior,entries = full () in
  let previous_prompt = Session_history.last_prompt ~scope:"scope" entries in
  let cancel scope =
    let call_id = Laccolith_core.Types.Id.call "read" in
    let attempt = "cancel-" ^ scope in
    append [Recovery.event_row (User_prompt "interrupted"); "disclosure_scope.v1",scope;
      "user_prompt","interrupted";
      Recovery.event_row (Model_tool_batch [{call_id; name="read_file"; risk=Read_only; summary="read"}]);
      "assistant_reply","reading";
      Recovery.event_row (Tool_completed {call_id;outcome=Tool_ok "contents"});
      "tool_exchange",{|{"call_id":"read","tool":"read_file","args":"{}","result":"contents"}|};
      "attempt_admitted",attempt; Recovery.event_row (Turn_stopped Cancelled);
      "attempt_cancelled_local.v1",attempt; "turn_stopped","cancelled"];
    compare () in
  cancel "scope";
  let _,after,entries = full () in
  check "only the interrupted turn is omitted from provider context" (after=prior);
  check "local transcript retains prompt, reply and tool batch"
    (List.length (Session_history.project entries) = List.length prior + 4);
  check "no fallback to an earlier prompt for reexecution"
    (previous_prompt <> None && Session_history.last_prompt ~scope:"scope" entries = None);
  append ["rewind","conversation"];
  compare ();
  let _,after,entries = full () in
  check "rewind removes only the cancelled turn"
    (after=prior && Session_history.project entries = prior &&
     Session_history.last_prompt ~scope:"scope" entries = previous_prompt);
  cancel "other";
  let _,after,_ = full () in
  check "a cancelled prompt preserves the scope boundary" (after=[]);
  append ["rewind","conversation"];
  compare ();
  append ["attempt_admitted","unfinished"];
  append ["attempt_admitted","separate"; "attempt_cancelled_local.v1","separate"];
  check "open suffix is never checkpointed" ((Result.get_ok (Session_view.load cursor ctx)).pending=["unfinished"]);
  append ["attempt_settled","unfinished"];
  compare ();
  let child = "branch" in
  ignore (Store.fork_session store ~from_session_id:session_id ~new_session_id:child
            ~workspace_root:"fixture" ~max_seq:None);
  let branch = Result.get_ok (Session_view.load cursor {ctx with session_id=child}) in
  check "fork replays with its own run identity"
    (Laccolith_core.Types.Id.to_string branch.state.run_id=child &&
     branch.history=(Result.get_ok (Session_view.load cursor ctx)).history);
  (* Keep a settled checkpoint, then append a duplicate admission that only
     the earlier prefix can identify. Cold and incremental views must agree. *)
  let checkpoint = Result.get_ok (Session_view.load cursor ctx) in
  check "settled prefix" (Session_view.stable checkpoint);
  append ["attempt_admitted","unfinished"; "attempt_settled","unfinished"];
  let hot_view = Result.get_ok (Session_view.load cursor ctx) in
  let cold_view = Result.get_ok (Session_view.load (Session_view.create ()) ctx) in
  check "duplicate already closed ID rejected across suffix"
    (hot_view.pending<>[] && hot_view.pending=cold_view.pending && not (Session_view.stable hot_view));
  append ["run_event.v1","malformed"];
  check "invalid tail refused" (Result.is_error (Session_view.load cursor ctx));
  Printf.printf "Projection fixture: %d rows/full %.1f ms, %d rows/drawer %.2f ms, %d rows/delta %.2f ms, refresh %.2f ms\n%!"
    (List.length rows) cold (List.length drawer) hot (List.length delta) delta_ms update

let () = Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  let store = Store.open_store ~db_path:":memory:" in
  let ws = Result.get_ok (Laccolith_sys.open_workspace (Sys.getcwd ())) in
  Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws); Store.close_store store)
    (fun () -> run store ws)
