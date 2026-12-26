open Cli_common

let run_verify ~argv_list ~require_sandbox ~json =
  let open Laccolith_core in
  let profile = match Laccolith_verify.profile_of_args argv_list with
    | Ok p -> p | Error msg -> raise (Configuration_error msg) in
  let cwd = Sys.getcwd () in
  let digest = Laccolith_verify.workspace_tree_digest ~root:cwd in
  match
    Laccolith_verify.run_profile ~require_sandbox ~cwd ~postimage_digest:digest
      ~profile ()
  with
  | Error e ->
      Printf.eprintf "verify error: %s\n" (Laccolith_sys.error_to_string e);
      exit 1
  | Ok res ->
      Verification_log.standalone ~db_path:(state_db_path ~workspace_root:cwd)
        ~source:cwd res;
      let status_str = Evidence.status_to_string res.decision.status in
      let level_str = Evidence.level_to_string res.decision.achieved_level in
      let sb_str = Option.value ~default:"none" res.sandbox_backend in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_decision","status":"%s","achieved_level":"%s","exit_code":%d,"timed_out":%b,"truncated":%b,"cleanup_observed":%b,"skipped_inputs":%d,"sandbox":"%s","postimage_digest":"%s","receipt_id":"%s"}|}
          status_str level_str res.exit_code res.timed_out res.truncated
          res.receipt.cleanup_observed res.receipt.skipped_inputs
          (Laccolith_provider.Request_builder.json_escape sb_str)
          (Types.Content_digest.to_hex digest)
          (Laccolith_provider.Request_builder.json_escape (Types.Id.to_string res.receipt.id));
        print_newline ())
      else (
        let glyph =
          match res.decision.status with
          | Satisfied -> "✓"
          | Incomplete -> "!"
          | Unavailable -> "△"
          | Uncertain -> "?"
          | _ -> "✗"
        in
        Printf.printf
          "[%s %s] %s (exit=%d · cleanup=%b · sandbox=%s · digest=%s · receipt=%s)\n"
          glyph status_str (plain (Disclosure_policy.text profile.name)) res.exit_code
          res.receipt.cleanup_observed (plain sb_str)
          (String.sub (Types.Content_digest.to_hex digest) 0 10)
          (Types.Id.to_string res.receipt.id));
      (match res.decision.status with
      | Satisfied -> exit 0
      | Uncertain -> exit 6
      | _ -> exit 4)

let run_verify_compare ~baseline_cwd ~candidate_cwd ~implementation_paths ~argv_list ~require_sandbox
    ~json =
  let open Laccolith_core in
  let profile = match Laccolith_verify.profile_of_args argv_list with
    | Ok p -> p | Error msg -> raise (Configuration_error msg) in
  match
    Laccolith_verify.compare_baseline_candidate ~implementation_paths ~require_sandbox ~baseline_cwd
      ~candidate_cwd ~profile ()
  with
  | Error e ->
      Printf.eprintf "verify compare error: %s\n"
        (Laccolith_sys.error_to_string e);
      exit 1
  | Ok cmp ->
      let save = Verification_log.standalone ~db_path:(state_db_path ~workspace_root:(Sys.getcwd ())) in
      save ~source:baseline_cwd cmp.baseline;
      save ~source:candidate_cwd cmp.candidate;
      let v_str = Laccolith_verify.comparison_verdict_to_string cmp.verdict in
      let b_str = Evidence.status_to_string cmp.baseline.decision.status in
      let c_str = Evidence.status_to_string cmp.candidate.decision.status in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_comparison","scope":"%s","same_scope":%b,"verdict":"%s","baseline_status":"%s","candidate_status":"%s","baseline_receipt":"%s","candidate_receipt":"%s"}|}
          (Laccolith_provider.Request_builder.json_escape cmp.scope)
          cmp.same_scope
          (Laccolith_provider.Request_builder.json_escape v_str)
          b_str c_str
          (Laccolith_provider.Request_builder.json_escape (Types.Id.to_string cmp.baseline.receipt.id))
          (Laccolith_provider.Request_builder.json_escape (Types.Id.to_string cmp.candidate.receipt.id));
        print_newline ())
      else
        Printf.printf
          "◆ verify compare [%s] scope=%s · same_scope=%b · baseline=%s · candidate=%s\n"
          v_str cmp.scope cmp.same_scope b_str c_str;
      (match cmp.verdict with
      | Improved | Preserved_pass -> exit 0
      | _ -> exit 4)

let in_session ~(ctx: Laccolith_host.Workspace_tools.host_ctx) ~base_workspace_root
    ~(lease:Laccolith_verify.Worktree.lease option) ~refresh_drawer (m:Laccolith_tui.Tui_model.model) =
  let open Laccolith_tui in
  let open Laccolith_core in
  let profile = Result.get_ok (Laccolith_verify.profile_of_args []) in
  match lease with
  | Some lease -> (
      match
        Laccolith_verify.compare_baseline_candidate
          ~baseline_cwd:base_workspace_root
          ~candidate_cwd:lease.path ~profile ()
      with
      | Ok cmp ->
          let save = Verification_log.record ctx.store ~session_id:ctx.session_id in
          save ~source:base_workspace_root cmp.baseline;
          save ~source:lease.path cmp.candidate;
          let v_str =
            Laccolith_verify.comparison_verdict_to_string
              cmp.verdict
          in
          let status =
            match cmp.verdict with
            | Improved | Preserved_pass -> `Validated
            | Regressed | Both_failing -> `Stale
            | Inconclusive _ -> `Incomplete
          in
          let badge : Tui_model.evidence_badge =
            {
              status;
              label =
                Printf.sprintf "%s · %s (base=%s cand=%s)" v_str
                  profile.name
                  (Evidence.status_to_string
                     cmp.baseline.decision.status)
                  (Evidence.status_to_string
                     cmp.candidate.decision.status);
              receipt_detail =
                Printf.sprintf "  base=%s · cand=%s · same_scope=%b"
                  (Types.Id.to_string cmp.baseline.receipt.id)
                  (Types.Id.to_string cmp.candidate.receipt.id)
                  cmp.same_scope;
              expanded = false;
            }
          in
          Laccolith_store.append_event ctx.store
            ~session_id:ctx.session_id
            ~kind:"verify_comparison" ~payload:(badge.label ^ badge.receipt_detail);
          {
            m with
            pending_action = None;
            evidence = Some badge;
            status_flash = Some ("Compare: " ^ badge.label);
          }
          |> refresh_drawer
      | Error e ->
          {
            m with
            pending_action = None;
            status_flash =
              Some
                ("Verify compare error: "
                ^ Laccolith_sys.error_to_string e);
          })
  | None -> (
      let digest =
        Laccolith_verify.workspace_tree_digest
          ~root:ctx.workspace_root
      in
      match
        Laccolith_verify.run_profile ~cwd:ctx.workspace_root
          ~postimage_digest:digest ~profile ()
      with
      | Ok res ->
          Verification_log.record ctx.store ~session_id:ctx.session_id
            ~source:ctx.workspace_root res;
          let status =
            match res.decision.status with
            | Satisfied -> `Validated
            | Incomplete | Unavailable | Blocked | Contradicted | Cancelled -> `Incomplete
            | Uncertain -> `Uncertain
            | Stale -> `Stale
          in
          let badge : Tui_model.evidence_badge =
            {
              status;
              label =
                Printf.sprintf "%s · %s (exit=%d)"
                  (Evidence.status_to_string res.decision.status)
                  profile.name res.exit_code;
              receipt_detail =
                Printf.sprintf
                  "  engine=%s · cleanup=%b · digest=%s · receipt=%s"
                  profile.engine res.receipt.cleanup_observed
                  (String.sub (Types.Content_digest.to_hex digest) 0 10)
                  (Types.Id.to_string res.receipt.id);
              expanded = false;
            }
          in
          Laccolith_store.append_event ctx.store
            ~session_id:ctx.session_id ~kind:"verify_receipt"
            ~payload:(badge.label ^ badge.receipt_detail);
          {
            m with
            pending_action = None;
            evidence = Some badge;
            status_flash = Some ("Verify: " ^ badge.label);
          }
          |> refresh_drawer
      | Error e ->
          {
            m with
            pending_action = None;
            status_flash =
              Some
                ("Verify error: " ^ Laccolith_sys.error_to_string e);
          })
