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
  append ["attempt_admitted","unfinished"];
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
