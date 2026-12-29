open Cli_common

let run_tui ~domain_mgr ~timeouts ?provider ?resume_session_id (caps : Laccolith_sys.capabilities) =
  let cwd = Sys.getcwd () in
  let initial_sid = match resume_session_id with
    | Some s -> s | None -> Workspace_state.fresh_session "tui" in
  let leave () = Eio.Cancel.protect (fun () -> Runtime_io.blocking Laccolith_sys.Term.leave_raw) in
  match Runtime_io.blocking Laccolith_sys.Term.enter_raw with
  | Error e ->
      Printf.eprintf "laccolith tui unavailable: %s (requires interactive TTY)\n"
        (Laccolith_sys.error_to_string e);
      exit 2
  | Ok () ->
      let base_workspace_root = cwd in
      let active_worktree = ref (None : Laccolith_verify.Worktree.lease option) in
      let base = try open_session ~session_id:initial_sid with exn ->
        ignore (leave ()); raise exn in
      let owner = ref base in
      let rules = Approval_rules.create () in
      let ctx_ref = ref base.ctx in
      let verification_job = ref None in
      let screen = ref Laccolith_tui.Frame_diff.empty in
      let cleanup () =
        screen := Laccolith_tui.Frame_diff.empty;
        (match leave () with
         | Ok () -> ()
         | Error _ ->
             (* stderr may be the disconnected PTY. A buffered write
                would attempt another flush at exit and mask the status. *)
             let message = "Terminal restoration could not be confirmed.\n" in
             (try ignore (Unix.write_substring Unix.stderr message 0 (String.length message))
              with Unix.Unix_error _ -> ()));
        Fun.protect ~finally:(fun () -> Session_owner.close base)
          (fun () -> if !owner != base then Session_owner.close !owner)
      in
      Fun.protect ~finally:cleanup (fun () ->
          Runtime_io.with_jobs domain_mgr @@ fun jobs ->
          let open Laccolith_tui in
          let open Laccolith_provider in
          let open Laccolith_host in
          Workspace_state.trust_on_launch ~workspace_root:cwd
            ~workspace_id:(Laccolith_core.Types.Id.to_string base.ctx.workspace_id);
          let view = Session_view.create () in
          let initial = match Session_view.load ~recover:true view !ctx_ref with
            | Ok p -> p
            | Error msg -> raise (Configuration_error msg) in
          let input = Input_parser.create () in
          let queued = ref [] in
          let read_input timeout_ms =
            let read () = Laccolith_sys.Term.read_input ~timeout_ms in
            let result =
              if timeout_ms = 0 then read ()
              else if Sys.win32 then Runtime_io.blocking read
              else (
                Eio.Fiber.first
                  (fun () -> Eio_unix.await_readable Unix.stdin)
                  (fun () -> Eio_unix.sleep (float_of_int timeout_ms /. 1000.));
                Laccolith_sys.Term.read_input ~timeout_ms:0) in
            match result with
            | Ok input -> input
            | Error _ -> exit 6 in
          let read_events timeout_ms =
            let bytes = read_input timeout_ms in
            let events = Input_parser.feed input bytes in
            if timeout_ms = 0 && Input_parser.waiting_for_escape input then
              events @ Input_parser.feed input (read_input 30)
            else events in
          (* A submit or cancel may share a terminal read with the next
             prompt. Never replay queued typing into an approval modal. *)
          let next_events timeout_ms = match !queued with
            | [] -> read_events timeout_ms
            | keys -> queued := []; keys in
          let resize (m:Tui_model.model) =
            let cols, rows = Laccolith_sys.Term.size () in
            if cols=m.cols && rows=m.rows then m
            else {m with cols; rows; hitboxes=[]} in
          let draw_frame m =
            let rendered, frame = Tui_model.render m in
            let next, bytes = Frame_diff.update !screen ~cols:rendered.cols ~rows:rendered.rows frame in
            if bytes <> "" then (
              match Runtime_io.blocking (fun () -> Laccolith_sys.Term.write_sync bytes) with
              | Ok () -> screen := next
              | Error _ ->
                  (* Never accept a decision against an unobserved screen. *)
                  screen := Frame_diff.empty;
                  exit 6);
            rendered in
          let fetch_catalog_ui (m:Tui_model.model) route =
            let job = Runtime_io.start_io jobs (fun ~should_cancel ->
              Request_builder.fetch_model_catalog ~should_cancel route) in
            (* Avoid flashing a progress screen on a fast metadata response.
               Keep the terminal responsive while a slow endpoint is silent.
               Only cancellation is interpreted here. Other input stays in
               the normal queue and can never answer an approval prompt. *)
            let wait () =
              let rec loop shown deferred =
                match Runtime_io.peek job with
                | Some _ ->
                    queued := !queued @ List.rev deferred;
                    Runtime_io.await job
                | None ->
                    let shown = draw_frame (resize shown) in
                    let events = read_events 40 in
                    let cancel, keys = List.partition (function
                      | Input_parser.Key_esc | Key_ctrl ('c' | 'q') -> true
                      | _ -> false) events in
                    let deferred = List.rev_append keys deferred in
                    if cancel=[] then loop shown deferred
                    else (
                      Runtime_io.cancel job;
                      ignore (Runtime_io.await job);
                      let quit = List.filter (function Input_parser.Key_ctrl 'q' -> true | _ -> false) cancel in
                      queued := quit @ !queued @ List.rev deferred;
                      Error "cancelled")
              in
              loop {m with pending_action=None;
                    status_flash=Some "Loading models · Esc or Ctrl+C cancels"} [] in
            match Eio.Fiber.first
                (fun () -> Some (Runtime_io.await job))
                (fun () -> Eio_unix.sleep 0.1; None) with
            | Some catalog -> catalog
            | None -> wait () in
          let configured = active_route ?name:provider () in
          let initial_screen = {(Tui_model.create ~cols:caps.term_cols ~rows:caps.term_rows
              ~workspace_label:(Filename.basename !ctx_ref.workspace_root)
              ~model_label:configured.model) with provider_label=configured.name} in
          let model_resolution = resolve_model ~fetch:(fetch_catalog_ui initial_screen) configured in
          let active = ref model_resolution.route in
          let current_route (m:Tui_model.model) = Request_builder.with_model !active m.model_label in
          let model_catalog = ref model_resolution.catalog in
          let model_limits catalog = List.filter_map (fun (m : Request_builder.model_metadata) ->
            let details = Request_builder.model_details m in
            match details.context, m.max_input_tokens with
            | Some n, _ when details.estimated -> Some (m.id, Tui_model.Estimated_window n)
            | Some n, _ -> Some (m.id, Tui_model.Context_window n)
            | None, Some n -> Some (m.id, Tui_model.Input_limit n)
            | None, None -> None) catalog in
          let model_details catalog = List.map (fun (m : Request_builder.model_metadata) ->
            let tokens = Option.fold ~none:"?" ~some:Tui_model.format_tokens in
            let d = Request_builder.model_details m in
            let mark missing = if d.estimated && missing then "~" else "" in
            let detail = "ctx " ^ mark true ^ tokens d.context ^
              Option.fold ~none:"" ~some:(fun n -> " · input " ^ Tui_model.format_tokens n) m.max_input_tokens ^
              " · out " ^ mark (m.max_output_tokens=None) ^ tokens d.output in
            let tools = match d.tools with
              | Some true -> "yes" | Some false -> "no" | None -> "?" in
            m.id, detail ^ " · tools " ^ mark (m.tool_calling=None) ^ tools) catalog in
          let with_catalog catalog (m:Tui_model.model) =
            {m with available_models=List.map (fun (entry:Request_builder.model_metadata) -> entry.id) catalog;
              model_limits=model_limits catalog; model_details=model_details catalog} in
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
          let refresh_plan_scope (m:Tui_model.model) =
            if m.streaming_reply<>None then m
            else match Session_view.load view !ctx_ref with
              | Error _ -> {m with plan_local=true}
              | Ok p ->
                  let plan_local = m.plan.tasks<>[] &&
                    let route = current_route m in
                    let scope = Disclosure_policy.scope ~workspace_root:!ctx_ref.workspace_root route in
                    not (Planning.visible p.planning scope) in
                  {m with plan_local;checklist_after=p.planning.cleared_turn} in
          (* Do not project messages and edit receipts during ordinary chat. *)
          let refresh_journal (m:Tui_model.model) =
            if m.panel<>Some Journal then m else
            let ctx = !ctx_ref in
            let _, instructions = build_session_prefix ~workspace_root:ctx.workspace_root in
            let files = Instruction_context.names instructions in
            let workspace = [
              "Folder",ctx.workspace_root;
              "Access",(if m.workspace_trusted then "Trusted" else "Workspace tools disabled");
              "Provider",m.provider_label;
              "Model",m.model_label;
              "Credentials",Request_builder.credential_kind !active;
              "Config",project_status ~workspace_root:ctx.workspace_root;
              "Instructions",(if files=[] then "None loaded" else String.concat ", " files);
              "Generation",string_of_int ctx.generation;
              "Session",ctx.session_id
            ] in
            {m with journal=Journal_view.sections ctx ~workspace m.cards} in
          let refresh_drawer (m:Tui_model.model) =
            {m with session_label= !ctx_ref.session_id;
              workspace_trusted=Workspace_state.trusted ~workspace_root:!ctx_ref.workspace_root}
            |> refresh_plan_scope |> refresh_journal in
          let handle_input (m:Tui_model.model) key =
            match !verification_job, key with
            | Some job, (Input_parser.Key_esc | Input_parser.Key_ctrl 'c') ->
                Verify_cli.cancel_job job;
                {m with status_flash=Some "Cancelling verification..."}
            | Some job, key ->
                let next = Tui_model.handle_event m key in
                let next = {next with pending_action=None; pending_prompt=None;
                  status_flash=Some ("Verify: " ^ Verify_cli.job_progress job
                    ^ " · Esc or Ctrl+C cancels")} in
                (match m.panel,next.panel with
                 | Some Journal,Some Journal -> next
                 | _,Some Journal -> refresh_journal next
                 | Some Journal,_ -> {next with journal=[]}
                 | _ -> next)
            | None, key ->
                let next = Tui_model.handle_event m key in
                match m.panel,next.panel with
                | Some Journal,Some Journal -> next
                | _,Some Journal -> refresh_journal next
                | Some Journal,_ -> {next with journal=[]}
                | _ -> next in
          let m0 =
            {
              (Tui_model.create ~cols:caps.term_cols ~rows:caps.term_rows
                 ~workspace_label:(Filename.basename !ctx_ref.workspace_root)
                 ~model_label:!active.model)
              with
              messages = init_ui_msgs;
              provider_label= !active.name;
              cards = Command_history.restore !ctx_ref; plan=initial.planning.plan;
              theme_mode = (if Sys.getenv_opt "NO_COLOR" <> None || Sys.getenv_opt "TERM" = Some "dumb"
                then No_color else Obsidian);
              glyph_tier = (if Sys.getenv_opt "TERM" = Some "dumb" then Ascii else Unicode);
              evidence = None;
              status_flash =
                (match resume_session_id with
                | _ when model_resolution.selection_error=Some "cancelled" ||
                         model_resolution.catalog_warning=Some "cancelled" ->
                    Some "Model discovery cancelled"
                | Some sid ->
                    let instructions = Instruction_context.capture ~workspace_root:cwd in
                    Some (Option.value ~default:(Printf.sprintf "Resumed session %s (%d entries)" sid initial.count)
                      (Instruction_context.notice !ctx_ref instructions))
                | None ->
                    (match model_resolution.selection_error, model_resolution.catalog_warning with
                     | Some msg, _ -> Some ("Model discovery failed: " ^ catalog_diagnostic configured msg)
                     | _, Some msg -> Some ("Model context metadata unavailable: " ^ catalog_diagnostic configured msg)
                     | _ when not (Workspace_state.trusted ~workspace_root:!ctx_ref.workspace_root) ->
                         Some "Workspace trust not granted; tools and project instructions withheld"
                     | _ -> None));
            }
            |> with_catalog !model_catalog |> refresh_drawer
          in
          let rec wait_input next m =
            let events = next 50 in
            let sized = resize m in
            if sized == m && !verification_job=None && List.for_all (function
              | Input_parser.Mouse {kind=(Move | Release);_} -> true | _ -> false) events
            then wait_input next m
            else sized,events in
          let wait_for_approval (m : Tui_model.model) =
            let rec modal_loop cur =
              let rendered = draw_frame (resize cur) in
              if rendered.quit_requested then
                (rendered, Tui_model.Decision_cancel)
              else
                match rendered.approval_decision with
                | Some dec -> ({ rendered with approval_decision = None }, dec)
                | None ->
                    let sized,evs = wait_input read_events rendered in
                    let rec decide m = function
                      | [] -> m
                      | key :: rest ->
                          let m = Tui_model.handle_event m key in
                          if m.approval_decision<>None then m else decide m rest in
                    modal_loop (decide sized evs)
            in
            modal_loop m
          in
          let base_view = Session_view.create () in
          let base_pending () = !owner != base && match Session_view.load base_view base.ctx with
            | Ok p -> not (Session_view.stable p)
            | Error _ -> true in
          let command_wait (live:Tui_model.model ref) () =
            let message = Some "Running command · Esc or Ctrl+C cancels" in
            let sized = resize !live in
            if sized != !live || sized.status_flash <> message then
              live := draw_frame {sized with status_flash=message};
            let stop, deferred = List.partition (function
              | Input_parser.Key_ctrl 'c' | Key_esc -> true | _ -> false) (read_events 0) in
            if deferred <> [] then queued := !queued @ deferred;
            stop <> [] in
          let run_agent_turn (m : Tui_model.model) prompt =
            if base_pending () then {m with pending_prompt=None; streaming_reply=None;
              status_flash=Some ("Unresolved publication; inspect " ^ base.ctx.session_id)} else
            let route = current_route m in
            let metadata = Request_builder.find_model_metadata !model_catalog route.model in
            let scope = Disclosure_policy.scope ~workspace_root:!ctx_ref.workspace_root route in
            let prefix, instructions = build_session_prefix ~workspace_root:!ctx_ref.workspace_root in
            let native_plan_available =
              Workspace_state.trusted ~workspace_root:!ctx_ref.workspace_root &&
              Request_builder.effective_tools route metadata <> Some false in
            let prefix = if native_plan_available then prefix else
              {prefix with system_prompt=prefix.system_prompt ^ Checklist.instruction} in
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
                    "Route unconfigured · use /providers or run laccolith init";
              }
            else (match Disclosure_policy.mentions !ctx_ref prompt with
              | Error reason -> {m with pending_prompt=None; streaming_reply=None; status_flash=Some reason}
              | Ok (expanded_prompt, attached_files) ->
                let m = List.fold_left (fun m (path,content) ->
                  Tui_model.add_card m (Command_history.local !ctx_ref m.plan {id=next_card_id (); task_id=None; kind=`Read; summary="attached " ^ path;
                    detail="Attached with the prompt"; file_uri=file_uri_of_rel (Some path);
                    failed=false; result=File content})) m attached_files in
                let live = ref m and text = Buffer.create 256 in
                let draw () = live := draw_frame (resize !live) in
                let filter = Laccolith_core.Disclosure.Stream.create () in
                let safe_end = ref 0 and displayed_end = ref 0 and last_draw = ref 0. in
                let preview ~redraw =
                  let before = !live in
                  if !safe_end > !displayed_end && !live.panel = None then (
                    let now = Unix.gettimeofday () in
                    if now < !last_draw || now -. !last_draw >= 1. /. 30. then (
                      let reply = Disclosure_policy.text (Buffer.sub text 0 !safe_end) in
                      live := { !live with streaming_reply=Some reply;
                        status_flash=Some "Streaming (Esc to cancel)" };
                      displayed_end := !safe_end;
                      last_draw := now));
                  if redraw || before != !live then draw ()
                in
                (* Only inspection and scroll keys reach the reducer while
                   waiting. Never queue inspector input for a later grant. *)
                let should_cancel () =
                  let before = !live in
                  let rec scan = function
                    | [] -> false
                    | (Input_parser.Key_ctrl 'c') :: rest ->
                        live := Tui_model.switch !live None; queued := rest; true
                    | Key_esc :: rest when !live.panel=None -> queued := rest; true
                    | (Key_ctrl ('o'|'t'|'b') | Mouse _ | Key_page_up | Key_page_down as key) :: rest ->
                        live := handle_input !live key; scan rest
                    | key :: rest ->
                        if !live.panel<>None && key<>Key_ctrl 'q' then
                          live := handle_input !live key;
                        scan rest in
                  let cancel = scan (next_events 0) in
                  live := resize !live;
                  if not cancel then preview ~redraw:(before != !live);
                  cancel in
                if attached_files<>[] then draw ();
                let interruption = ref "Outcome uncertain" in
                let stream (ev : Providers.normalized_event) =
                  match ev with
                  | Text_delta d ->
                      Buffer.add_string text (Laccolith_core.Disclosure.Stream.feed filter d);
                      safe_end := Buffer.length text;
                      preview ~redraw:false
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
                        | Some (Context_window _ | Estimated_window _) | None ->
                            Option.bind input (fun i -> Option.map ((+) i) u.output_tokens) in
                      live := { !live with used_tokens; cache_hit_pct=pct }
                  | Uncertain_disconnect message -> interruption := Disclosure_policy.text message
                  | _ -> ()
                in
                let reply s =
                  Buffer.clear text;
                  Laccolith_core.Disclosure.Stream.reset filter;
                  safe_end := 0;
                  displayed_end := 0;
                  last_draw := 0.;
                  let messages = if s="" then !live.messages
                    else !live.messages @ [Tui_model.Chat_assistant s] in
                  live := { !live with streaming_reply=Some ""; messages;
                    status_flash=Some "Working" };
                  if s<>"" then draw ()
                in
                let reused _digest _origin = () in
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
                let target = ref None in
                let tool _name (out:Tool_dispatch.dispatch_outcome) =
                  target := file_uri_of_rel out.target_rel_path in
                let on_plan plan =
                  live := refresh_journal { !live with plan; status_flash=Some "Plan updated" };
                  draw () in
                let on_card (card:Tui_model.tool_card) =
                  let card = {card with file_uri= !target} in
                  target := None;
                  live := refresh_drawer { (Tui_model.add_card !live card) with
                    evidence=(if card.kind=`Edit || card.kind=`Shell then None else !live.evidence);
                    status_flash=Some "Waiting for model (Esc to cancel)" };
                  draw () in
                let result = Engine.run ~command_wait:(command_wait live) ~on_card ~on_plan ~timeouts ~metadata ~view ~ctx:!ctx_ref ~route ~scope ~prefix ~rules
                  ~instructions ~attachments:(List.map fst attached_files)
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
            let history = Session_history.extend [] entries in
            let planning = match Planning.extend Planning.empty entries with
              | Ok p -> p | Error msg -> raise (Configuration_error msg) in
            let m = Tui_model.reset_history {m with plan=planning.plan} (Command_history.restore !ctx_ref) in
            refresh_drawer {m with mutation_mode=mode; pending_action=None; evidence=None;
              workspace_label=Filename.basename next.ctx.workspace_root;
              messages=Session_history.chat history; used_tokens=None;
              cache_hit_pct=None; status_flash=Some status}
          in
          let checkout : Terminal_worktree.t = {base;active_worktree;switch_session;wait_for_approval} in
          let provider_action (m:Tui_model.model) requested =
            let m = {(Tui_model.close_picker m) with pending_action=None} in
            let status message = {m with status_flash=Some message} in
            let failed message =
              (* Keep typeahead as a draft. A submit intended for the requested
                 provider must not go to the previous destination on failure. *)
              queued := List.filter ((<>) Input_parser.Key_enter) !queued;
              status message in
            let unchanged reason = failed ("Provider unchanged · " ^ reason) in
            try
              match requested with
              | None ->
                  let routes = saved_routes () in
                  if routes=[] then unchanged "No saved providers. Run laccolith init" else
                  let entries = List.mapi (fun i (r:Config_trust.user_route) ->
                    r.name, (if i=0 then "default · " else "") ^ r.model) routes in
                  let index = List.find_index (fun (id,_) -> id=m.provider_label) entries in
                  {m with picker=Some (Providers entries);
                    picker_selected=Option.value ~default:0 index;
                    status_flash=Some "Type to filter · Switch for this session only"}
              | Some query ->
                  let candidate = active_route ~name:query () in
                  let name = candidate.name in
                  if not (Request_builder.route_is_ready candidate) then
                    unchanged ("Credentials unavailable for " ^ name)
                  else if candidate=Request_builder.with_model !active candidate.model &&
                          m.model_label<>"auto" then
                    status ("Already using " ^ name ^ " · " ^ m.model_label)
                  else
                    let resolution = resolve_model ~fetch:(fetch_catalog_ui m) candidate in
                    match resolution.selection_error, resolution.catalog_warning with
                    | Some "cancelled", _ | _, Some "cancelled" -> failed "Provider switch cancelled"
                    | Some (("http_401" | "http_403") as reason), _
                    | _, Some (("http_401" | "http_403") as reason) ->
                        unchanged ("Access denied for " ^ name ^ " · " ^ catalog_diagnostic candidate reason)
                    | Some reason, _ -> unchanged ("Model discovery failed · " ^ catalog_diagnostic candidate reason)
                    | _ when resolution.route.model="auto" -> unchanged "No concrete model available"
                    | None, warning ->
                        let route = resolution.route in
                        let message = "Switched provider to " ^ name ^ " · " ^ route.model ^
                          (if warning=None then "" else " · metadata unavailable") in
                        let next = {(with_catalog resolution.catalog m) with provider_label=name;
                          model_label=route.model; used_tokens=None; cache_hit_pct=None; cost_usd=None;
                          status_flash=Some message} in
                        (* Until discovery succeeds, the previous route, catalog and
                           approvals remain intact even if both routes share a model ID. *)
                        Approval_rules.clear rules;
                        active := route;
                        model_catalog := resolution.catalog;
                        refresh_drawer next
            with Configuration_error reason -> unchanged reason in
          let handle_pending_action (m : Tui_model.model) action =
            let projection = Session_view.load view !ctx_ref in
            let paused = match projection with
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
            | Tui_model.Action_show panel ->
                Tui_model.switch {m with pending_action=None; status_flash=None} (Some panel)
                |> refresh_journal
            | _ when paused || base_pending () ->
                {m with pending_action=None;
                status_flash=Some "Session not settled; inspect before making changes"}
            | Tui_model.Action_plan (revision,change) ->
                let prior = (Result.get_ok projection).planning in
                let route = current_route m in
                let scope = Disclosure_policy.scope ~workspace_root:!ctx_ref.workspace_root route in
                let panel = Tui_model.switch {m with pending_action=None; status_flash=None} (Some Plan) in
                (match Planning.change prior ~revision ~scope change with
                 | Error msg -> {panel with plan_notice=Some msg}
                 | Ok (next,(kind,payload)) ->
                     Laccolith_store.append_event !ctx_ref.store ~session_id:!ctx_ref.session_id ~kind ~payload;
                     let task_index = match change with
                       | Add _ -> List.length next.plan.tasks-1
                       | Move (_,by) -> m.task_index+by
                       | Clear -> 0 | _ -> m.task_index in
                     let notice = match change with
                       | Review -> Approval_rules.clear rules; Some "Review active · return to chat to plan"
                       | Accept -> Some "Review ended · tool approvals still apply"
                       | _ -> None in
                     refresh_drawer {panel with plan=next.plan; task_index; plan_notice=notice})
            | (Action_verify _ | Action_shell_escape _ | Action_undo | Action_publish | Action_discard | Action_worktree)
                when not (Laccolith_core.Plan.permits (Result.get_ok projection).planning.plan
                  (match action with Action_verify _ -> Verify | Action_shell_escape _ -> Execute | _ -> Mutate)) ->
                {m with pending_action=None;status_flash=Some "Execution paused · Ctrl+T to review plan"}
            | Tui_model.Action_verify (_::_) when !active_worktree=None ->
                {m with pending_action=None; status_flash=Some "Implementation paths require an isolated worktree"}
            | Tui_model.Action_verify implementation_paths ->
                let candidate_root = Option.map (fun lease -> lease.Laccolith_verify.Worktree.path)
                  !active_worktree in
                let job = Verify_cli.start_job jobs ~ctx:!ctx_ref ~implementation_paths
                  ~base_workspace_root ~candidate_root in
                verification_job := Some job;
                {m with pending_action=None; evidence=None;
                  status_flash=Some "Verify: starting · Esc or Ctrl+C cancels"}
            | Tui_model.Action_open_providers -> provider_action m None
            | Tui_model.Action_switch_provider name -> provider_action m (Some name)
            | Tui_model.Action_open_models -> (
                match fetch_catalog_ui m (current_route m) with
                | Ok catalog ->
                    model_catalog := catalog;
                    {
                      (with_catalog catalog m) with
                      pending_action = None;
                      picker = Some Models;
                      picker_selected = 0;
                      status_flash = Some (Printf.sprintf "%d models · ~ estimated · ? unknown" (List.length catalog));
                    }
                | Error "cancelled" ->
                    {m with pending_action=None; picker=None;
                      status_flash=Some "Model refresh cancelled"}
                | Error msg ->
                    {
                      m with
                      pending_action = None;
                      picker = None;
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
                            task_id=None; kind = `Edit;
                            summary =
                              Printf.sprintf "undo %s (restored %s)" rel hex;
                            detail = "Private recovery image restored";
                            file_uri = file_uri_of_rel (Some rel);
                            failed=false; result=Text ("Restored revision " ^ hex);
                          }
                        in
                        {
                          (Tui_model.add_card m (Command_history.local !ctx_ref m.plan card)) with
                          pending_action = None;
                          status_flash = Some ("Restored " ^ rel);
                        }
                        |> refresh_drawer
                    | Error (Workspace_tools.Sys_error Laccolith_sys.Durability_uncertain) ->
                        {m with pending_action=None;
                          status_flash=Some ("Undo visible, pending directory sync and recovery for " ^ rel)}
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
                let history = match Session_view.load view !ctx_ref with
                  | Ok p -> p.history
                  | Error msg -> raise (Configuration_error msg) in
                {
                  (Tui_model.reset_history m (Command_history.restore !ctx_ref)) with
                  pending_action = None;
                  messages = Session_history.chat history;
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
                let live = ref m in
                let arguments_json = Yojson.Basic.to_string (`Assoc ["command", `String cmd]) in
                let out = match Tool_dispatch.prepare ~timeouts !ctx_ref ~name:"run_command" ~arguments_json with
                  | Error message -> {Tool_dispatch.ok=false; display=Model_result;
                      summary=message; detail="Command unavailable";
                      output_for_model=message; card_kind=`Shell; target_rel_path=None}
                  | Ok proposal -> proposal.apply ~should_cancel:(command_wait live) () in
                let m = !live in
                let card = Command_history.of_outcome ~task_id:None ~id:(next_card_id ()) ~prefix:""
                    ~file_uri:None out in
                let card = Command_history.local !ctx_ref m.plan card in
                refresh_drawer { (Tui_model.add_card m card) with pending_action=None;
                  status_flash=Some (match out.display with
                    | Captured {capture={cleanup_observed=false;_};_} -> "Command cleanup uncertain. Inspect the session."
                    | Captured {capture={cancelled=true;_};_} -> "Command cancelled. Earlier effects may remain."
                    | _ -> if card.failed then "Command failed" else "Command finished") }
            | Tui_model.Action_worktree -> Terminal_worktree.enter checkout m
            | Tui_model.Action_publish -> Terminal_worktree.publish checkout m
            | Tui_model.Action_discard -> Terminal_worktree.discard checkout m
          in
          let poll_verification (m:Tui_model.model) =
            match !verification_job with
            | None -> m
            | Some job ->
                match Verify_cli.take_job_result job with
                | None ->
                    {m with status_flash=Some ("Verify: " ^ Verify_cli.job_progress job
                      ^ " · Esc or Ctrl+C cancels")}
                | Some result ->
                    verification_job := None;
                    Verify_cli.finish_job ~ctx:!ctx_ref ~refresh_drawer m result
          in
          let rec loop m =
            let m_sized = poll_verification (resize m) in
            let m_rendered = draw_frame m_sized in
            if m_rendered.quit_requested then ()
            else
              match m_rendered.pending_action with
              | Some act -> loop (handle_pending_action m_rendered act)
              | None -> (
                  match m_rendered.pending_prompt with
                  | Some prompt -> loop (run_agent_turn m_rendered prompt)
                  | None ->
                      let sized, evs = wait_input next_events m_rendered in
                      let rec handle (prev : Tui_model.model) = function
                        | [] -> prev
                        | event :: rest ->
                            let next = handle_input prev event in
                            let next = if prev.model_label = next.model_label then next else (
                              Approval_rules.clear rules;
                              refresh_plan_scope next) in
                            if next.pending_prompt <> None || next.pending_action<>None then (queued := rest; next)
                            else handle next rest in
                      loop (handle sized evs))
          in
          loop m0)
