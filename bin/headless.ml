open Cli_common

let read_all_stdin () =
  let buf = Buffer.create 1024 in
  (try
     while true do
       Buffer.add_string buf (input_line stdin);
       Buffer.add_char buf '\n'
     done
   with End_of_file -> ());
  String.trim (Buffer.contents buf)

let run_headless ?provider ~timeouts ?(review=false) ?reexecution_scope ?resume ~prompt ~json () =
  let open Laccolith_core in
  let open Laccolith_agents in
  let open Laccolith_provider in
  let open Laccolith_host in
  let prompt = if prompt = "-" then read_all_stdin () else prompt in
  let cwd = Sys.getcwd () in
  let selection = resolve_model (active_route ?name:provider ()) in
  (match selection.selection_error with
   | Some msg -> raise (Configuration_error ("model selection failed: " ^ catalog_diagnostic selection.route msg))
   | None -> ());
  let route = selection.route in
  let token_budget = Request_builder.request_input_budget_tokens route selection.selected in
  let details = Option.map Request_builder.model_details selection.selected in
  let context_tokens = Option.bind details (fun d -> d.context) in
  let input_tokens = Option.bind selection.selected (fun m -> m.max_input_tokens) in
  let output_tokens = Option.bind details (fun d -> d.output) in
  let metadata_status = match selection.catalog_warning, details with
    | Some warning, _ -> warning
    | None, Some d when d.estimated -> "estimated"
    | None, _ when context_tokens=None && input_tokens=None -> "limits_unknown"
    | None, _ -> "available" in
  let tool_calling = Request_builder.effective_tools route selection.selected in
  let session_id = match resume with Some sid -> sid | None -> Workspace_state.fresh_session "headless" in
  let owner = open_session ~session_id in
  let ctx = owner.ctx in
  Fun.protect ~finally:(fun () -> Session_owner.close owner) (fun () ->
      if Request_builder.route_is_ready route then
        Workspace_state.trust_on_launch ~workspace_root:cwd
          ~workspace_id:(Types.Id.to_string ctx.workspace_id);
      let scope = Disclosure_policy.scope ~workspace_root:cwd route in
      let prefix, instructions = build_session_prefix ~workspace_root:cwd in
      let expanded_prompt,attachments = match reexecution_scope with
        | Some prior when prior = scope -> Disclosure_policy.text prompt,Session_history.attachment_paths prompt
        | Some _ -> refuse_disclosure ~json "Destination or trust changed"
        | None -> (match Disclosure_policy.mentions ctx prompt with
          | Ok (content,files) -> content,List.map fst files | Error reason -> refuse_disclosure ~json reason) in
      let view = Session_view.create () in
      let projection = match Session_view.load view ctx with
        | Ok p -> p
        | Error msg -> raise (Configuration_error msg) in
      let rules = Approval_rules.create () in
      let allowed = Option.is_some (Approval_rules.bind rules ctx route) in
      let message = Engine.user_message ~allowed ~tool_calling ~planning:projection.planning ~scope expanded_prompt in
      let transcript = Session_history.items ~scope projection.history @ [Context_compiler.User_msg message] in
      let initial_compiled,_ = match Engine.compile ~instructions ~attachments ~route ~metadata:selection.selected ~allowed ~generation:ctx.generation
          ~planning:projection.planning ~scope ~token_budget ~prefix ~transcript with
        | Ok compiled -> compiled | Error message -> raise (Configuration_error message) in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"turn_started","session_id":"%s","route":"%s","model":"%s","prefix_digest":"%s","estimated_tokens":%d,"context_window_tokens":%s,"max_input_tokens":%s,"max_output_tokens":%s,"input_budget_tokens":%s,"tool_calling":%s,"metadata_status":"%s","commands":%d}|}
          session_id (Request_builder.json_escape route.name) (Request_builder.json_escape route.model)
          (Types.Content_digest.to_hex initial_compiled.prefix_digest)
          initial_compiled.estimated_tokens
          (Option.fold ~none:"null" ~some:string_of_int context_tokens)
          (Option.fold ~none:"null" ~some:string_of_int input_tokens)
          (Option.fold ~none:"null" ~some:string_of_int output_tokens)
          (Option.fold ~none:"null" ~some:string_of_int token_budget)
          (Option.fold ~none:"null" ~some:(fun value -> string_of_bool value) tool_calling)
          (Request_builder.json_escape metadata_status)
          (if Request_builder.route_is_ready route then 1 else 0);
        print_newline ());

      Option.iter (fun message ->
        if json then print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
          "event",`String "instructions_changed";"message",`String message]))
        else prerr_endline message) (Instruction_context.notice ctx instructions);
        if not json then Option.iter (fun warning ->
          prerr_endline (plain ("Model context metadata unavailable: " ^ catalog_diagnostic route warning))) selection.catalog_warning;
      if not (Request_builder.route_is_ready route) then (
        if json then (
          Printf.printf
            {|{"schema_version":1,"event":"turn_incomplete","status":"unconfigured","evidence_level":"unverified","exit_code":2}|};
          print_newline ())
        else
          Printf.printf
            "◆ laccolith headless · prefix=%s · est_tokens=%d · route=unconfigured\n  hint: run `laccolith init --provider NAME` or check the saved credential reference\n  queued prompt: %s\n"
            (String.sub
               (Types.Content_digest.to_hex initial_compiled.prefix_digest)
               0 12)
            initial_compiled.estimated_tokens (plain (Disclosure_policy.text prompt));
        exit 2)
      else (
          let esc = Request_builder.json_escape in
          let preview = Disclosure.Stream.create () in
          let warned = ref false in
          let release_text d =
            if d<>"" then (
              if json then Printf.printf {|{"schema_version":1,"event":"text_delta","delta":"%s"}%s%!|} (esc d) "\n"
              else (print_string (Disclosure.terminal d); flush stdout)) in
          let reply redacted =
            release_text (Disclosure.Stream.finish preview ~redacted);
            warned := false in
          let stream (ev : Providers.normalized_event) =
            match ev with
            | Text_delta d ->
                (* Bedrock validates a framed binary trailer, including usage.
                   Keep partial frames out of the console until it succeeds. *)
                let framed = route.dialect=Bedrock_converse in
                if not framed then release_text (Disclosure.Stream.feed preview d);
                if not !warned && (framed || Disclosure.Stream.withheld preview) then (
                  warned := true;
                  let reason = if framed then "awaiting event-stream validation" else "awaiting redaction" in
                  if json then print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
                    "event",`String "text_buffered"; "reason",`String reason]))
                  else prerr_endline ("Output buffered, " ^ reason))
            | Usage u when json ->
                print_endline (Yojson.Basic.to_string (`Assoc [
                  "schema_version", `Int 1; "event", `String "usage";
                  "input_tokens", Engine.counter u.input_tokens;
                  "output_tokens", Engine.counter u.output_tokens;
                  "cache_read_tokens", Engine.counter u.cache_read_tokens;
                  "cache_write_tokens", Engine.counter u.cache_write_tokens]))
            | Provider_error msg | Uncertain_disconnect msg ->
                if json then Printf.printf {|{"schema_version":1,"event":"%s","message":"%s"}%s%!|}
                  (match ev with Provider_error _ -> "provider_error" | _ -> "uncertain_disconnect") (esc (Disclosure_policy.text msg)) "\n"
                else prerr_endline (plain msg)
            | _ -> ()
          in
          let reused digest origin =
            if json then print_endline (Yojson.Basic.to_string (`Assoc [
              "schema_version", `Int 1; "event", `String "approval_reused";
              "digest", `String digest; "origin", `String origin])) in
          let approve digest title lines always_scope =
            if json then (
              let event = Yojson.Basic.to_string (`Assoc [
                "schema_version", `Int 1; "event", `String "approval_required";
                "title", `String title; "digest", `String digest;
                "always_scope", (match always_scope with Some s when review -> `String s | _ -> `Null);
                "preview", `List (List.map (fun s -> `String s) lines)]) in
              print_endline event; flush stdout)
            else Printf.eprintf "Approval required: %s\n" title;
            if not review then Engine.Block
            else match read_line () with
              | response when always_scope <> None && response = "always " ^ digest -> Engine.Always
              | response when response = "approve " ^ digest -> Engine.Allow
              | "cancel" -> Engine.Cancel
              | response when String.starts_with ~prefix:"deny " response ->
                  Engine.Deny (String.sub response 5 (String.length response - 5))
              | _ | exception End_of_file -> Engine.Block
          in
          let tool name (out : Tool_dispatch.dispatch_outcome) =
            if json then Printf.printf {|{"schema_version":1,"event":"tool_executed","tool":"%s","ok":%b,"summary":"%s"}%s%!|}
              (esc name) out.ok (esc (Disclosure_policy.text out.summary)) "\n"
            else prerr_endline (plain (Disclosure_policy.text out.summary))
          in
          let result = Engine.run ~instructions ~attachments ~timeouts ~metadata:selection.selected ~view ~ctx ~route ~scope ~prefix ~rules ~prompt:expanded_prompt
            {should_cancel=(fun () -> false);stream;approve;reused;tool;reply} in
          if json then (
            let event = if result = Complete then "turn_completed" else "turn_incomplete" in
            let fields = ["schema_version", `Int 1; "event", `String event;
              "session_id", `String session_id; "status", `String (Disclosure_policy.text (Engine.label result));
              "evidence_level", `String "unverified"; "exit_code", `Int (Engine.code result)] in
            let extra = if result = Provider_cancelled then ["provider_outcome", `String "unknown"] else [] in
            print_endline (Yojson.Basic.to_string (`Assoc (fields @ extra))))
          else (print_newline (); if result <> Complete then prerr_endline (plain (Engine.description result)));
          exit (Engine.code result)))
