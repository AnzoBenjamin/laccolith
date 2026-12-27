open Cli_common

let run_tui ~timeouts ?resume_session_id (caps : Laccolith_sys.capabilities) =
  match Laccolith_sys.Term.enter_raw () with
  | Error e ->
      Printf.eprintf "laccolith tui unavailable: %s (requires interactive TTY)\n"
        (Laccolith_sys.error_to_string e);
      exit 2
  | Ok () ->
      let cwd = Sys.getcwd () in
      let initial_sid =
        match resume_session_id with
        | Some s -> s
        | None -> Workspace_state.fresh_session "tui"
      in
      let base_workspace_root = cwd in
      let active_worktree = ref (None : Laccolith_verify.Worktree.lease option) in
      let base = try open_session ~session_id:initial_sid with exn ->
        ignore (Laccolith_sys.Term.leave_raw ()); raise exn in
      let owner = ref base in
      let rules = Approval_rules.create () in
      let ctx_ref = ref base.ctx in
      let cleanup () =
        ignore (Laccolith_sys.Term.leave_raw ());
        Fun.protect ~finally:(fun () -> Session_owner.close base)
          (fun () -> if !owner != base then Session_owner.close !owner)
      in
      Fun.protect ~finally:cleanup (fun () ->
          let open Laccolith_tui in
          let open Laccolith_provider in
          let open Laccolith_host in
          Workspace_state.trust_on_launch ~workspace_root:cwd
            ~workspace_id:(Laccolith_core.Types.Id.to_string base.ctx.workspace_id);
          let view = Session_view.create () in
          let initial = match Session_view.load ~recover:true view !ctx_ref with
            | Ok p -> p
            | Error msg -> raise (Configuration_error msg) in
          let model_resolution = resolve_model (active_route ()) in
          let base_route = model_resolution.route in
          let model_catalog = ref model_resolution.catalog in
          let model_limits catalog = List.filter_map (fun (m : Request_builder.model_metadata) ->
            match m.context_window_tokens, m.max_input_tokens with
            | Some n, _ -> Some (m.id, Tui_model.Context_window n)
            | None, Some n -> Some (m.id, Tui_model.Input_limit n)
            | None, None -> None) catalog in
          let model_details catalog = List.map (fun (m : Request_builder.model_metadata) ->
            let tokens = Option.fold ~none:"?" ~some:Tui_model.format_tokens in
            let detail = "ctx " ^ tokens m.context_window_tokens ^
              Option.fold ~none:"" ~some:(fun n -> " · input " ^ Tui_model.format_tokens n) m.max_input_tokens ^
              " · out " ^ tokens m.max_output_tokens in
            let tools = match m.tool_calling with
              | Some true -> "tools yes" | Some false -> "tools no" | None -> "tools ?" in
            m.id, detail ^ " · " ^ tools) catalog in
          let init_ui_msgs = Session_history.chat initial.history in
          let latest_undoable_path () =
            Laccolith_store.latest_undoable_receipt !ctx_ref.store
              ~session_id:!ctx_ref.session_id
            |> Option.map (fun (receipt : Laccolith_store.edit_receipt) -> receipt.rel_path)
          in
          let card_seq = ref 0 in
          let next_card_id () =
            incr card_seq;
            Printf.sprintf "tool-%d" !card_seq
          in
          let file_uri_of_rel = function
            | None -> None
            | Some rel ->
                Some ("file://" ^ Filename.concat !ctx_ref.workspace_root rel)
          in
          let refresh_drawer (m : Tui_model.model) =
            let tail_entries = Laccolith_store.recent_journal !ctx_ref.store
                ~session_id:!ctx_ref.session_id ~limit:6
            in
            let timeline_lines =
              List.map
                (fun (e : Laccolith_store.journal_entry) ->
                  let p =
                    let s =
                      String.map (function '\n' | '\r' -> ' ' | c -> c)
                        e.payload
                    in
                    if String.length s > 56 then String.sub s 0 56 ^ "…" else s
                  in
                  Printf.sprintf "#%02d %-14s %s" e.seq e.kind p)
                tail_entries
            in
            let receipts =
              Laccolith_store.recent_edit_receipts !ctx_ref.store
                ~session_id:!ctx_ref.session_id ~limit:6
            in
            let changes_lines =
              receipts
              |> List.map (fun (r : Laccolith_store.edit_receipt) ->
                     Printf.sprintf "%s · %s (%s→%s)" r.id r.rel_path
                       (String.sub
                          (Laccolith_core.Types.Content_digest.to_hex
                             r.preimage_digest)
                          0 8)
                       (String.sub
                          (Laccolith_core.Types.Content_digest.to_hex
                             r.postimage_digest)
                          0 8))
            in
            let _, instr_files = build_session_prefix ~workspace_root:!ctx_ref.workspace_root in
            let workspace_lines =
              [
                Printf.sprintf "root=%s · session=%s" !ctx_ref.workspace_root
                  !ctx_ref.session_id;
                Printf.sprintf "project_config=%s · instructions=%s"
                  (project_status ~workspace_root:!ctx_ref.workspace_root)
                  (if instr_files = [] then "none"
                   else String.concat "," instr_files);
                Printf.sprintf "route=%s (%s) · generation=%d" base_route.name
                  (Request_builder.credential_kind base_route) !ctx_ref.generation;
              ]
            in
            {
              m with
              session_label = !ctx_ref.session_id;
              timeline_lines;
              changes_lines;
              workspace_lines;
              workspace_trusted = Workspace_state.trusted ~workspace_root:!ctx_ref.workspace_root;
            }
          in
          let m0 =
            {
              (Tui_model.create ~cols:caps.term_cols ~rows:caps.term_rows
                 ~workspace_label:(Filename.basename !ctx_ref.workspace_root)
                 ~model_label:base_route.model)
              with
              messages = init_ui_msgs;
              available_models = List.map (fun (m : Request_builder.model_metadata) -> m.id) !model_catalog;
              model_limits = model_limits !model_catalog;
              model_details = model_details !model_catalog;
              cards = [];
              evidence = None;
              status_flash =
                (match resume_session_id with
                | Some sid ->
                    Some
                      (Printf.sprintf "Resumed session %s (%d entries)" sid
                         initial.count)
                | None ->
                    (match model_resolution.selection_error, model_resolution.catalog_warning with
                     | Some msg, _ -> Some ("Model discovery failed: " ^ msg)
                     | _, Some msg -> Some ("Model context metadata unavailable: " ^ msg)
                     | _ when not (Workspace_state.trusted ~workspace_root:!ctx_ref.workspace_root) ->
                         Some "Workspace trust not granted; tools and project instructions withheld"
                     | _ -> None));
            }
            |> refresh_drawer
          in
          let input = Input_parser.create () in
          let queued = ref [] in
          let read_events timeout_ms =
            let bytes = Laccolith_sys.Term.read_input ~timeout_ms in
            let events = Input_parser.feed input bytes in
            if timeout_ms = 0 && Input_parser.waiting_for_escape input then
              events @ Input_parser.feed input (Laccolith_sys.Term.read_input ~timeout_ms:30)
            else events in
          (* A submit or cancel may share a terminal read with the next
             prompt. Never replay queued typing into an approval modal. *)
          let next_events timeout_ms = match !queued with
            | [] -> read_events timeout_ms
            | keys -> queued := []; keys in
          let should_cancel () =
            let rec scan = function
              | (Input_parser.Key_esc | Key_ctrl 'c') :: rest -> queued := rest; true
              | _ :: rest -> scan rest
              | [] -> false in
            scan (next_events 0) in
          let wait_for_approval (m : Tui_model.model) =
            let rec modal_loop cur =
              let rendered, frame = Tui_model.render cur in
              ignore (Laccolith_sys.Term.write_sync frame);
              if rendered.quit_requested then
                (rendered, Tui_model.Decision_cancel)
              else
                match rendered.approval_decision with
                | Some dec -> ({ rendered with approval_decision = None }, dec)
                | None ->
                    let evs = read_events 50 in
                    modal_loop (List.fold_left Tui_model.handle_event rendered evs)
            in
            modal_loop m
          in
          let base_view = Session_view.create () in
          let base_pending () = !owner != base && match Session_view.load base_view base.ctx with
            | Ok p -> not (Session_view.stable p)
            | Error _ -> true in
          let run_agent_turn (m : Tui_model.model) prompt =
            if base_pending () then {m with pending_prompt=None; streaming_reply=None;
              status_flash=Some ("Unresolved publication; inspect " ^ base.ctx.session_id)} else
            let route = Request_builder.with_model base_route m.model_label in
            let metadata = Request_builder.find_model_metadata !model_catalog route.model in
            let scope = Disclosure_policy.scope ~workspace_root:!ctx_ref.workspace_root route in
            let prefix, _ = build_session_prefix ~workspace_root:!ctx_ref.workspace_root in
            if route.model = "auto" then
              {m with pending_prompt=None; streaming_reply=None;
               status_flash=Some "No concrete model selected; open /models and choose one"}
            else if not (Request_builder.route_is_ready route) then
              {
                m with
                pending_prompt = None;
                streaming_reply = None;
                status_flash =
                  Some
                    "Route unconfigured (run `laccolith init --provider NAME` or check the saved reference)";
              }
            else (match Disclosure_policy.mentions !ctx_ref prompt with
              | Error reason -> {m with pending_prompt=None; streaming_reply=None; status_flash=Some reason}
              | Ok (expanded_prompt, attached_files) ->
                let m =
                  if attached_files = [] then m
                  else
                    let card : Tui_model.tool_card =
                      {
                        id = next_card_id ();
                        kind = `Read;
                        summary =
                          "attached " ^ String.concat ", " attached_files;
                        detail = "  expanded @file mention via openat/O_NOFOLLOW";
                        file_uri = file_uri_of_rel (List.nth_opt attached_files 0);
                        expanded = false;
                      }
                    in
                    { m with cards = m.cards @ [ card ] }
                in
                let live = ref m and text = Buffer.create 256 in
                let draw () =
                  let updated, frame = Tui_model.render !live in
                  live := updated;
                  ignore (Laccolith_sys.Term.write_sync frame)
                in
                let interruption = ref "Outcome uncertain" in
                let stream (ev : Providers.normalized_event) =
                  match ev with
                  | Text_delta d ->
                      Buffer.add_string text d;
                      live := { !live with streaming_reply=Some (Disclosure_policy.text (Buffer.contents text));
                        status_flash=Some "Streaming (Esc to cancel)" };
                      draw ()
                  | Usage u ->
                      let input = match route.dialect, u.input_tokens with
                        | Anthropic_messages, Some n ->
                            (match u.cache_read_tokens, u.cache_write_tokens with
                             | Some r, Some w -> Some (n + r + w) | _ -> None)
                        | _, input -> input in
                      let pct = match input, u.cache_read_tokens with
                        | Some n, Some cached when n > 0 -> Some (min 100 (100 * cached / n))
                        | _ -> None in
                      let used_tokens = match Tui_model.selected_limit !live with
                        | Some (Input_limit _) -> input
                        | Some (Context_window _) | None ->
                            Option.bind input (fun i -> Option.map ((+) i) u.output_tokens) in
                      live := { !live with used_tokens; cache_hit_pct=pct }
                  | Uncertain_disconnect message -> interruption := Disclosure_policy.text message
                  | _ -> ()
                in
                let reply s =
                  Buffer.clear text;
                  if s <> "" then live := { !live with streaming_reply=None;
                    messages = !live.messages @ [Tui_model.Chat_assistant s] }
                in
                let reused_rule = ref false in
                let reused _digest _origin = reused_rule := true in
                let approve _digest title preview_lines always_scope =
                  let updated, decision = wait_for_approval
                      { !live with approval=Some { call_id=next_card_id ();title;preview_lines;always_scope;
                          denying_with_feedback=false;feedback_buf="" };approval_decision=None } in
                  live := updated;
                  match decision with
                  | Decision_allow -> Engine.Allow
                  | Decision_always -> Engine.Always
                  | Decision_cancel -> Engine.Cancel
                  | Decision_deny reason -> Engine.Deny reason
                in
                let tool name (out : Tool_dispatch.dispatch_outcome) =
                  let write = Tool_dispatch.classify_risk name = Write_workspace in
                  let summary = if !reused_rule then "[Always] " ^ out.summary else out.summary in
                  reused_rule := false;
                  let card : Tui_model.tool_card = {
                    id=next_card_id (); kind=out.card_kind; summary;
                    detail=out.detail; file_uri=file_uri_of_rel out.target_rel_path; expanded=false } in
                  live := refresh_drawer { !live with cards= !live.cards @ [card];
                    evidence=(if write || name="run_command" then None else !live.evidence);
                    status_flash=Some out.summary };
                  draw ()
                in
                let result = Engine.run ~timeouts ~metadata ~view ~ctx:!ctx_ref ~route ~scope ~prefix ~rules
                  ~prompt:expanded_prompt {should_cancel;stream;reply;approve;reused;tool} in
                refresh_drawer { !live with streaming_reply=None;pending_prompt=None;
                  status_flash=Some (match result with
                    | Uncertain -> !interruption ^ " · run laccolith inspect " ^ !ctx_ref.session_id
                    | _ -> Engine.description result) })
          in
          let switch_session next mode (m : Tui_model.model) status =
            Approval_rules.clear rules;
            let prior = !owner in
            owner := next;
            ctx_ref := next.ctx;
            if prior != base then Session_owner.close prior;
            let entries = Laccolith_store.read_journal next.ctx.store ~session_id:next.ctx.session_id in
            refresh_drawer {m with mutation_mode=mode; pending_action=None; evidence=None;
              workspace_label=Filename.basename next.ctx.workspace_root;
              messages=Session_history.messages entries; cards=[]; used_tokens=None;
              cache_hit_pct=None; status_flash=Some status}
          in
          let checkout : Terminal_worktree.t = {base;active_worktree;switch_session;wait_for_approval} in
          let handle_pending_action (m : Tui_model.model) action =
            let paused = match Session_view.load view !ctx_ref with
              | Error _ -> true
              | Ok p -> not (Session_view.stable p) in
            let m = Tui_model.before_action m action in
            match action with
            | Tui_model.Action_revoke ->
                Approval_rules.clear rules;
                Laccolith_store.append_event !ctx_ref.store ~session_id:!ctx_ref.session_id
                  ~kind:"approvals_revoked.v1" ~payload:"live_session";
                {m with pending_action=None; status_flash=Some "Cleared all Always approvals"}
            | Tui_model.Action_untrust ->
                Workspace_state.revoke ~workspace_root:!ctx_ref.workspace_root;
                Approval_rules.clear rules;
                refresh_drawer {m with pending_action=None;
                  status_flash=Some "Workspace trust revoked; tools disabled"}
            | Tui_model.Action_trust ->
                let ctx = !ctx_ref in
                let workspace_root = ctx.workspace_root in
                let digest = Workspace_state.policy_digest ~workspace_root in
                let approval : Tui_model.approval_prompt = {
                  call_id=next_card_id (); title="Grant workspace trust";
                  preview_lines=["Workspace: " ^ workspace_root; "Policy digest: " ^ digest;
                    "Allows workspace reads and project instructions to be sent to the selected provider.";
                    "File changes and commands still require approval."];
                  always_scope=None; denying_with_feedback=false; feedback_buf="" } in
                let reviewed, decision = wait_for_approval
                  {m with pending_action=None; approval=Some approval; approval_decision=None;
                          review_offset=Some 0} in
                let status = match decision with
                  | Decision_allow when not reviewed.quit_requested ->
                      (try
                         if Workspace_state.identity workspace_root <>
                            Laccolith_core.Types.Id.to_string ctx.workspace_id then
                           raise (Workspace_state.Unsafe_state "workspace changed");
                         Workspace_state.grant ~workspace_root ~digest;
                         Approval_rules.clear rules;
                         "Workspace trusted; tools enabled for compatible models"
                       with Workspace_state.Unsafe_state _ -> "Trust refused: workspace or policy changed")
                  | _ -> "Workspace trust unchanged" in
                refresh_drawer {reviewed with approval=None; review_offset=None; status_flash=Some status}
            | _ when paused || base_pending () ->
                {m with pending_action=None;
                status_flash=Some "Session not settled; inspect before making changes"}
            | Tui_model.Action_open_models -> (
                match Request_builder.fetch_model_catalog base_route with
                | Ok catalog ->
                    model_catalog := catalog;
                    let models = List.map (fun (m : Request_builder.model_metadata) -> m.id) catalog in
                    {
                      m with
                      pending_action = None;
                      available_models = models;
                      model_limits = model_limits catalog;
                      model_details = model_details catalog;
                      used_tokens = None;
                      cache_hit_pct = None;
                      models_picker_open = true;
                      models_selected = 0;
                      status_flash = Some (Printf.sprintf "Loaded %d model records with provider metadata" (List.length catalog));
                    }
                | Error msg ->
                    {
                      m with
                      pending_action = None;
                      models_picker_open = false;
                      status_flash = Some ("Model fetch failed: " ^ msg);
                    })
            | Tui_model.Action_undo -> (
                Approval_rules.clear rules;
                match latest_undoable_path () with
                | None ->
                    {
                      m with
                      pending_action = None;
                      status_flash = Some "Nothing to undo in this session";
                    }
                | Some rel -> (
                    match
                      Workspace_tools.undo_last_edit !ctx_ref ~rel_path:rel
                    with
                    | Ok digest ->
                        let hex =
                          String.sub
                            (Laccolith_core.Types.Content_digest.to_hex digest)
                            0 10
                        in
                        let card : Tui_model.tool_card =
                          {
                            id = next_card_id ();
                            kind = `Edit;
                            summary =
                              Printf.sprintf "undo %s (restored %s)" rel hex;
                            detail = "  Private recovery image restored";
                            file_uri = file_uri_of_rel (Some rel);
                            expanded = false;
                          }
                        in
                        {
                          m with
                          pending_action = None;
                          cards = m.cards @ [ card ];
                          status_flash = Some ("Restored " ^ rel);
                        }
                        |> refresh_drawer
                    | Error _ ->
                        {
                          m with
                          pending_action = None;
                          status_flash =
                            Some ("Undo failed or conflict on " ^ rel);
                        }))
            | Tui_model.Action_rewind ->
                Approval_rules.clear rules;
                Laccolith_store.append_event !ctx_ref.store
                  ~session_id:!ctx_ref.session_id ~kind:"rewind"
                  ~payload:"rewind_last_turn";
                let msgs = match Session_view.load view !ctx_ref with
                  | Ok p -> Session_history.chat p.history
                  | Error msg -> raise (Configuration_error msg) in
                {
                  m with
                  pending_action = None;
                  messages = msgs;
                  cards = [];
                  status_flash = Some "Rewound conversation only; file changes retained";
                }
                |> refresh_drawer
            | Tui_model.Action_fork ->
                Approval_rules.clear rules;
                let copied = Session_owner.fork !owner in
                ctx_ref := !owner.ctx;
                let new_sid = !ctx_ref.session_id in
                {
                  m with
                  pending_action = None;
                  session_label = new_sid;
                  status_flash =
                    Some
                      (Printf.sprintf "Forked → %s (%d entries)" new_sid copied);
                }
                |> refresh_drawer
            | Tui_model.Action_shell_escape cmd ->
                Approval_rules.clear rules;
                let arguments_json = Yojson.Basic.to_string (`Assoc ["command", `String cmd]) in
                let out = match Tool_dispatch.prepare ~timeouts !ctx_ref ~name:"run_command" ~arguments_json with
                  | Error message -> {Tool_dispatch.ok=false; summary=message; detail=message;
                      output_for_model=message; card_kind=`Shell; target_rel_path=None}
                  | Ok proposal -> proposal.apply () in
                let card : Tui_model.tool_card =
                  {
                    id = next_card_id ();
                    kind = `Shell;
                    summary = "! " ^ out.summary;
                    detail =
                      "  "
                      ^ String.map (function '\n' | '\r' -> ' ' | c -> c)
                          (if String.length out.output_for_model > 120 then
                             String.sub out.output_for_model 0 120 ^ "…"
                           else out.output_for_model);
                    file_uri = None;
                    expanded = true;
                  }
                in
                {
                  m with
                  pending_action = None;
                  cards = m.cards @ [ card ];
                  auto_scroll = true;
                  status_flash = Some out.summary;
                }
                |> refresh_drawer
            | Tui_model.Action_worktree -> Terminal_worktree.enter checkout m
            | Tui_model.Action_publish -> Terminal_worktree.publish checkout m
            | Tui_model.Action_discard -> Terminal_worktree.discard checkout m
            | Tui_model.Action_verify -> Verify_cli.in_session ~ctx:!ctx_ref ~base_workspace_root
                ~lease:!active_worktree ~refresh_drawer m
          in
          let rec loop m =
            let live_caps = Laccolith_sys.capabilities () in
            let m_sized =
              if live_caps.term_cols <> m.Tui_model.cols
                 || live_caps.term_rows <> m.Tui_model.rows
              then
                { m with cols = live_caps.term_cols; rows = live_caps.term_rows }
              else m
            in
            let m_rendered, frame = Tui_model.render m_sized in
            ignore (Laccolith_sys.Term.write_sync frame);
            if m_rendered.quit_requested then ()
            else
              match m_rendered.pending_action with
              | Some act -> loop (handle_pending_action m_rendered act)
              | None -> (
                  match m_rendered.pending_prompt with
                  | Some prompt -> loop (run_agent_turn m_rendered prompt)
                  | None ->
                      let evs = next_events 50 in
                      if evs = [] then loop m_rendered
                      else
                        let rec handle (prev : Tui_model.model) = function
                          | [] -> prev
                          | event :: rest ->
                              let next = Tui_model.handle_event prev event in
                              if prev.model_label <> next.model_label then Approval_rules.clear rules;
                              if next.pending_prompt <> None then (queued := rest; next)
                              else handle next rest in
                        loop (handle m_rendered evs))
          in
          loop m0)
