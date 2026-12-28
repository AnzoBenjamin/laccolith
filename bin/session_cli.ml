open Cli_common

let run_sessions () =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      let sessions = Laccolith_store.list_sessions store in
      if sessions = [] then Printf.printf "◆ no recorded sessions in %s\n" (plain db_path)
      else (
        Printf.printf "◆ recorded sessions (%d):\n" (List.length sessions);
        List.iter
          (fun (s : Laccolith_store.session_summary) ->
            Printf.printf "  · %-22s  %s  [%s]  %s\n" s.session_id s.created_at
              s.status (plain s.workspace_root))
          sessions))

let session_plan entries =
  match Planning.extend Planning.empty entries with
  | Ok p -> Planning.snapshot_json p.plan
  | Error msg -> raise (Configuration_error msg)

let run_replay ~session_id_opt ~json =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      let sid =
        match session_id_opt with
        | Some s -> Some s
        | None -> Laccolith_store.latest_session_id store ~workspace_root:cwd
      in
      match sid with
      | None ->
          Printf.eprintf "no session found for workspace %s\n" (plain cwd);
          exit 1
      | Some session_id ->
          if not (Laccolith_store.session_exists store ~session_id ~workspace_root:cwd) then
            raise (Configuration_error "unknown session");
          let entries = Laccolith_store.read_journal store ~session_id in
          let state = match Engine.replay ~session_id entries with
            | Ok state -> state
            | Error msg -> raise (Configuration_error msg) in
          let plan = session_plan entries in
          let phase = Laccolith_core.State_machine.phase_to_string state.phase in
          let pending = List.length (Engine.pending entries) in
          let evidence = Verification_log.summaries store entries in
          if not json then (
            Printf.printf "phase=%s pending_effects=%d\n" phase pending;
            List.iter (fun item -> Printf.printf "evidence=%s\n" (Yojson.Basic.to_string item)) evidence);
          let transcript = Session_history.project entries in
          if json then (
            List.iter
              (fun (e : Laccolith_store.journal_entry) ->
                Printf.printf
                  {|{"schema_version":1,"event":"replay_entry","seq":%d,"session_id":"%s","kind":"%s","created_at":"%s","payload":"%s"}|}
                  e.seq
                  (Laccolith_provider.Request_builder.json_escape e.session_id)
                  (Laccolith_provider.Request_builder.json_escape e.kind)
                  (Laccolith_provider.Request_builder.json_escape e.created_at)
                  (Laccolith_provider.Request_builder.json_escape e.payload);
                print_newline ())
              entries;
            Printf.printf
              {|{"schema_version":1,"event":"replay_completed","session_id":"%s","entries":%d,"transcript_items":%d,"phase":"%s","pending_effects":%d,"plan":%s,"evidence":%s}|}
              (Laccolith_provider.Request_builder.json_escape session_id)
              (List.length entries) (List.length transcript) phase pending (Yojson.Basic.to_string plan) (Yojson.Basic.to_string (`List evidence));
            print_newline ())
          else (
            Printf.printf
              "◆ replay session=%s (%d journal entries · %d transcript items · zero live effects)\n"
              session_id (List.length entries) (List.length transcript);
            List.iter
              (fun (e : Laccolith_store.journal_entry) ->
                let preview =
                  if String.length e.payload > 84 then
                    String.sub e.payload 0 84 ^ "…"
                  else e.payload
                in
                let clean =
                  String.map (function '\n' | '\r' -> ' ' | c -> c) preview
                in
                Printf.printf "  #%03d %-16s %s  %s\n" e.seq e.kind e.created_at
                  (plain clean))
              entries))

let resolve_resume_session session_opt =
  let cwd = Sys.getcwd () in
  let db_path = state_db_path ~workspace_root:cwd in
  let store = Laccolith_store.open_store ~db_path in
  Fun.protect
    ~finally:(fun () -> Laccolith_store.close_store store)
    (fun () ->
      match session_opt with
      | Some sid ->
          if Laccolith_store.session_exists store ~session_id:sid ~workspace_root:cwd then Some sid
          else raise (Configuration_error "unknown session")
      | None -> Laccolith_store.latest_session_id store ~workspace_root:cwd)

let session_operation ?provider session_id action =
  let workspace_root = Sys.getcwd () in
  let store = Laccolith_store.open_store ~db_path:(state_db_path ~workspace_root) in
  Fun.protect ~finally:(fun () -> Laccolith_store.close_store store) (fun () ->
    if not (Laccolith_store.session_exists store ~session_id ~workspace_root) then
      raise (Configuration_error "unknown session");
    (* Re-read under exclusive ownership for settlement and live reexecution. *)
    match action with
    | `Inspect ->
        let entries = Laccolith_store.read_journal store ~session_id in
        let state = match Engine.replay ~session_id entries with
          | Ok state -> state | Error msg -> raise (Configuration_error msg) in
        let pending = Engine.pending entries in
        let pending = Recovery.describe ~workspace:(Workspace_state.identity workspace_root)
          ~session_id state entries pending in
        print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
          "phase",`String (Laccolith_core.State_machine.phase_to_string state.phase);
          "turn",`Int state.turn_index; "step",`Int state.step_index;
          "pending_effects",`Int (List.length pending); "pending",`List pending;
          "plan",session_plan entries;
          "evidence",`List (Verification_log.summaries store entries);
          "status",`String (if pending <> [] then "uncertain" else "no_pending_effect")])); None
    | `Resolve id ->
        let lock = Session_owner.acquire ~workspace_root ~session_id in
        Fun.protect ~finally:(fun () -> Unix.close lock) (fun () ->
          match Recovery.acknowledge store ~workspace:(Workspace_state.identity workspace_root) ~session_id id with
          | Error msg -> raise (Configuration_error msg)
          | Ok () -> print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
              "operation_id",`String id; "outcome",`String "unknown";
              "status",`String "acknowledged_not_retried"])); None)
    | `Reexecute ->
        let lock = Session_owner.acquire ~workspace_root ~session_id in
        Fun.protect ~finally:(fun () -> Unix.close lock) (fun () ->
          let entries = Laccolith_store.read_journal store ~session_id in
          (match Engine.replay ~session_id entries with
           | Error msg -> raise (Configuration_error msg) | Ok _ -> ());
          if Engine.pending entries <> [] then exit 6;
          let scope = Disclosure_policy.scope ~workspace_root (resolve_effective_model (active_route ?name:provider ())) in
          match Session_history.last_prompt ~scope entries with
          | Some text when text <> "-" -> Some (scope,text)
          | _ -> refuse_disclosure ~json:true "No retained prompt for the current destination and trust epoch"))
