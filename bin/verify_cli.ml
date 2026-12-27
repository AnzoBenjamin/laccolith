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

type session_result =
  | Single_result of Laccolith_verify.profile * Laccolith_core.Types.Content_digest.t
      * Laccolith_verify.run_result
  | Comparison_result of Laccolith_verify.profile * Laccolith_verify.comparison_result
  | Session_error of Laccolith_sys.sys_error
  | Session_internal_error of string

type verification_job = {
  cancel : bool Atomic.t;
  progress : string Atomic.t;
  result : session_result option Atomic.t;
  domain : unit Domain.t;
}

let run_in_session ?should_cancel ?on_progress ~workspace_root ~base_workspace_root
    ~candidate_root =
  let profile = Result.get_ok (Laccolith_verify.profile_of_args []) in
  match candidate_root with
  | Some candidate_root ->
      (match Laccolith_verify.compare_baseline_candidate
          ?should_cancel ?on_progress ~baseline_cwd:base_workspace_root
          ~candidate_cwd:candidate_root ~profile () with
       | Ok result -> Comparison_result (profile, result)
       | Error error -> Session_error error)
  | None ->
      let digest = Laccolith_verify.workspace_tree_digest ~root:workspace_root in
      (match Laccolith_verify.run_profile ?should_cancel ?on_progress
          ~cwd:workspace_root ~postimage_digest:digest ~profile () with
       | Ok result -> Single_result (profile, digest, result)
       | Error error -> Session_error error)

let start_job ~workspace_root ~base_workspace_root ~candidate_root =
  let cancel = Atomic.make false in
  let progress = Atomic.make "Starting verification" in
  let result = Atomic.make None in
  let domain = Domain.spawn (fun () ->
    let should_cancel () = Atomic.get cancel in
    let on_progress message = Atomic.set progress message in
    let value =
      try run_in_session ~should_cancel ~on_progress ~workspace_root
            ~base_workspace_root ~candidate_root
      with exn -> Session_internal_error (Printexc.to_string exn)
    in
    Atomic.set result (Some value)) in
  {cancel; progress; result; domain}

let cancel_job job = Atomic.set job.cancel true
let job_progress job = Atomic.get job.progress

let take_job_result job =
  match Atomic.get job.result with
  | None -> None
  | Some result ->
      ignore (Domain.join job.domain);
      Some result

let one_line text =
  let text = Disclosure_policy.text text |> String.trim in
  let text = String.map (function '\n' | '\r' | '\t' -> ' ' | c -> c) text in
  if String.length text > 160 then String.sub text 0 160 ^ "…" else text

let result_diagnostic (result:Laccolith_verify.run_result) =
  let text = if String.trim result.stderr <> "" then result.stderr else result.stdout in
  match one_line text with
  | "" -> None
  | text -> Some text

let badge_status = function
  | Laccolith_core.Evidence.Satisfied -> `Validated
  | Laccolith_core.Evidence.Incomplete -> `Incomplete
  | Laccolith_core.Evidence.Unavailable -> `Unavailable
  | Laccolith_core.Evidence.Blocked -> `Blocked
  | Laccolith_core.Evidence.Contradicted -> `Contradicted
  | Laccolith_core.Evidence.Cancelled -> `Cancelled
  | Laccolith_core.Evidence.Stale -> `Stale
  | Laccolith_core.Evidence.Uncertain -> `Uncertain

let finish_job ~(ctx:Laccolith_host.Workspace_tools.host_ctx) ~base_workspace_root
    ~candidate_root ~refresh_drawer (m:Laccolith_tui.Tui_model.model) result =
  let open Laccolith_tui in
  let open Laccolith_core in
  match result with
  | Session_error error ->
      {m with pending_action=None;
        status_flash=Some ("Verify error: " ^ Laccolith_sys.error_to_string error)}
  | Session_internal_error message ->
      {m with pending_action=None;
        status_flash=Some ("Verify error: " ^ Disclosure_policy.text message)}
  | Single_result (profile, digest, result) ->
      let status = badge_status result.decision.status in
      let suffix = match result_diagnostic result with
        | None -> ""
        | Some message -> " · " ^ message in
      let badge : Tui_model.evidence_badge =
        { status;
          label=Printf.sprintf "%s · %s (exit=%d)%s"
            (Evidence.status_to_string result.decision.status) profile.name
            result.exit_code suffix;
          receipt_detail=Printf.sprintf
            "  engine=%s · cleanup=%b · digest=%s · receipt=%s"
            profile.engine result.receipt.cleanup_observed
            (String.sub (Types.Content_digest.to_hex digest) 0 10)
            (Types.Id.to_string result.receipt.id);
          expanded=false } in
      let ids = [Types.Id.to_string result.receipt.id] in
      let stream name bytes = if bytes="" then name ^ "  (empty)"
        else name ^ "\n" ^ Disclosure_policy.text bytes in
      let report = String.concat "\n"
        [badge.label;
         Printf.sprintf "Check · exit=%d%s%s\n%s\n%s" result.exit_code
           (if result.timed_out then " · timed out" else "")
           (if result.truncated then " · capture truncated" else "")
           (stream "stdout" result.stdout) (stream "stderr" result.stderr)] in
      let card : Tui_model.tool_card =
        {id=Laccolith_store.fresh_id ctx.store ~prefix:"check"; kind=`Check;
         file_uri=None; task_id=Command_history.current_task m.plan;
         summary="Verification · " ^ profile.name;
         failed=status<>`Validated; result=Checks (ids,report);
         detail="Recorded check · " ^ profile.engine} in
      let events = Verification_log.rows ctx.store ~source:ctx.workspace_root result in
      Command_history.record ctx ~events:(events @ ["verify_receipt",badge.label ^ badge.receipt_detail]) card;
      { (Tui_model.add_card m card) with pending_action=None; evidence=Some badge;
        status_flash=Some ("Verify: " ^ badge.label) } |> refresh_drawer
  | Comparison_result (profile, comparison) ->
      let status, label = match comparison.verdict with
        | Laccolith_verify.Improved | Laccolith_verify.Preserved_pass ->
            `Validated, Laccolith_verify.comparison_verdict_to_string comparison.verdict
        | Laccolith_verify.Regressed -> `Stale, "regressed"
        | Laccolith_verify.Both_failing -> `Blocked, "both checks failed"
        | Laccolith_verify.Cancelled -> `Cancelled, "cancelled"
        | Laccolith_verify.Inconclusive reason -> `Incomplete, "inconclusive: " ^ reason in
      let diagnostic =
        [comparison.baseline; comparison.candidate]
        |> List.find_map result_diagnostic
        |> Option.map (fun text -> " · " ^ text)
        |> Option.value ~default:"" in
      let badge : Tui_model.evidence_badge =
        {status; label=Printf.sprintf "%s · %s (base=%s cand=%s)%s" label profile.name
           (Evidence.status_to_string comparison.baseline.decision.status)
           (Evidence.status_to_string comparison.candidate.decision.status)
           diagnostic;
         receipt_detail=Printf.sprintf "  base=%s · cand=%s · same_scope=%b"
           (Types.Id.to_string comparison.baseline.receipt.id)
           (Types.Id.to_string comparison.candidate.receipt.id)
           comparison.same_scope;
         expanded=false} in
      let candidate_source = Option.value ~default:base_workspace_root candidate_root in
      let checks = match comparison.verdict with
        | Laccolith_verify.Cancelled -> [base_workspace_root,comparison.baseline]
        | _ -> [base_workspace_root,comparison.baseline;
                candidate_source,comparison.candidate] in
      let ids = List.map (fun (_,(result:Laccolith_verify.run_result)) ->
        Types.Id.to_string result.receipt.id) checks in
      let output index (_,(result:Laccolith_verify.run_result)) =
        let label = if index=0 then "Baseline" else "Candidate" in
        let stream name bytes = if bytes="" then name ^ "  (empty)"
          else name ^ "\n" ^ Disclosure_policy.text bytes in
        Printf.sprintf "%s · exit=%d%s%s\n%s\n%s" label result.exit_code
          (if result.timed_out then " · timed out" else "")
          (if result.truncated then " · capture truncated" else "")
          (stream "stdout" result.stdout) (stream "stderr" result.stderr) in
      let report = String.concat "\n" (badge.label :: List.mapi output checks) in
      let card : Tui_model.tool_card =
        {id=Laccolith_store.fresh_id ctx.store ~prefix:"check"; kind=`Check;
         file_uri=None; task_id=Command_history.current_task m.plan;
         summary="Verification · " ^ profile.name;
         failed=status<>`Validated; result=Checks (ids,report);
         detail="Recorded comparison · " ^ profile.engine} in
      let events = List.concat_map (fun (source,result) ->
        Verification_log.rows ctx.store ~source result) checks in
      Command_history.record ctx ~events:(events @
        ["verify_comparison",badge.label ^ badge.receipt_detail]) card;
      { (Tui_model.add_card m card) with pending_action=None; evidence=Some badge;
        status_flash=Some ("Compare: " ^ badge.label) } |> refresh_drawer
