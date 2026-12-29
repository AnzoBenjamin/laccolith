open Cli_common

let coverage_json (coverage:Laccolith_core.Evidence.coverage) =
  let tag name fields = `Assoc (("status",`String name)::fields) in
  match coverage with
  | Complete {selected;executed;passed;selection} -> tag "complete" ["unit",`String "dune_action";
      "selected",`Int selected; "executed",`Int executed; "passed",`Int passed; "selection",`String selection]
  | Partial reasons -> tag "partial" ["reasons",Verification_record.strings reasons]
  | Empty -> tag "empty" [] | Unknown -> tag "unknown" [] | Not_applicable -> tag "not_applicable" []
  | Coverage_unavailable reason -> tag "unavailable" ["reason",`String reason]

let run_verify ~argv_list ~require_sandbox ~json =
  let open Laccolith_core in
  let profile = match Laccolith_verify.profile_of_args argv_list with
    | Ok p -> p | Error msg -> raise (Configuration_error msg) in
  let cwd = Sys.getcwd () in
  match Verification_job.standalone ~require_sandbox ~profile (Single cwd) with
  | Error e ->
      if json then json_failure ~status:"verification_error" ~reason:(Laccolith_sys.error_to_string e) ~code:1;
      Printf.eprintf "verify error: %s\n" (Laccolith_sys.error_to_string e);
      exit 1
  | Ok res ->
      let code = match res.decision.status with
        | Satisfied -> 0 | Cancelled -> 5 | Uncertain -> 6 | _ -> 4 in
      let digest = res.receipt.postimage_digest in
      let status_str = Evidence.status_to_string res.decision.status in
      let level_str = Evidence.level_to_string res.decision.achieved_level in
      let sb_str = Option.value ~default:"none" res.sandbox_backend in
      if json then (
        Printf.printf
          {|{"schema_version":1,"event":"verification_decision","cli_exit_code":%d,"coverage":%s,"capture":%s,"purpose":"%s","launch":"%s","status":"%s","achieved_level":"%s","exit_code":%d,"timed_out":%b,"truncated":%b,"cleanup_observed":%b,"skipped_inputs":%d,"sandbox":"%s","postimage_digest":"%s","receipt_id":"%s"}|}
          code (Yojson.Basic.to_string (coverage_json res.receipt.coverage))
          (Yojson.Basic.to_string (Verification_log.capture_json res))
          (Verification_log.purpose res.receipt)
          (Option.fold ~none:"not_started" ~some:Laccolith_sys.Proc.launch_name res.launch)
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
      exit code

let receipt_id (r:Laccolith_verify.run_result) = Laccolith_core.Types.Id.to_string r.receipt.id
let candidate_status = function
  | None -> "not_run"
  | Some (r:Laccolith_verify.run_result) -> Laccolith_core.Evidence.status_to_string r.decision.status

let run_verify_compare ~baseline_cwd ~candidate_cwd ~implementation_paths ~argv_list ~require_sandbox
    ~json =
  let open Laccolith_core in
  let profile = match Laccolith_verify.profile_of_args argv_list with
    | Ok p -> p | Error msg -> raise (Configuration_error msg) in
  match Verification_job.standalone ~require_sandbox ~profile
    (Compare {baseline=baseline_cwd; candidate=candidate_cwd;paths=implementation_paths}) with
  | Error e ->
      if json then json_failure ~status:"verification_error" ~reason:(Laccolith_sys.error_to_string e) ~code:1;
      Printf.eprintf "verify compare error: %s\n"
        (Laccolith_sys.error_to_string e);
      exit 1
  | Ok cmp ->
      let v_str = Laccolith_verify.comparison_verdict_to_string cmp.verdict in
      let b_str = Evidence.status_to_string cmp.baseline.decision.status in
      let c_str = candidate_status cmp.candidate in
      let session = Types.Id.to_string cmp.baseline.receipt.id in
      let purpose = Verification_log.purpose cmp.baseline.receipt in
      let candidate fn = Option.fold ~none:`Null ~some:fn cmp.candidate in
      let level (r:Laccolith_verify.run_result) = `String (Evidence.level_to_string r.decision.achieved_level) in
      let launch (r:Laccolith_verify.run_result) =
        `String (Option.fold ~none:"not_started" ~some:Laccolith_sys.Proc.launch_name r.launch) in
      let cleanup (r:Laccolith_verify.run_result) = `Bool r.receipt.cleanup_observed in
      let code = match cmp.verdict with
        | Improved | Preserved_pass -> 0
        | Cancelled -> 5
        | _ when List.exists (fun (r:Laccolith_verify.run_result) -> r.decision.status=Uncertain)
            (cmp.baseline :: Option.to_list cmp.candidate) -> 6
        | _ -> 4 in
      if json then
        print_endline (Yojson.Basic.to_string (`Assoc ["schema_version",`Int 1;
          "event",`String "verification_comparison"; "cli_exit_code",`Int code; "session_id",`String session;
          "scope",`String cmp.scope; "same_scope",`Bool cmp.same_scope;
          "purpose",`String purpose;
          "baseline_achieved_level",level cmp.baseline; "candidate_achieved_level",candidate level;
          "baseline_launch",launch cmp.baseline; "candidate_launch",candidate launch;
          "baseline_cleanup_observed",cleanup cmp.baseline; "candidate_cleanup_observed",candidate cleanup;
          "verdict",`String v_str; "baseline_status",`String b_str; "candidate_status",`String c_str;
          "baseline_coverage",coverage_json cmp.baseline.receipt.coverage;
          "baseline_capture",Verification_log.capture_json cmp.baseline;
          "candidate_capture",candidate Verification_log.capture_json;
          "candidate_coverage",candidate (fun r -> coverage_json r.receipt.coverage);
          "baseline_receipt",`String session;
          "candidate_receipt",candidate (fun r -> `String (receipt_id r))]))
      else
        Printf.printf
          "◆ verify compare [%s] purpose=%s · scope=%s · same_scope=%b · baseline=%s · candidate=%s\n"
          v_str purpose cmp.scope cmp.same_scope b_str c_str;
      exit code

type session_result =
  | Single_result of Laccolith_verify.profile * Laccolith_core.Types.Content_digest.t
      * Laccolith_verify.run_result
  | Comparison_result of Laccolith_verify.profile * Laccolith_verify.comparison_result
  | Session_error of Laccolith_sys.sys_error
  | Session_internal_error of string

type verification_job = {
  progress : string Atomic.t;
  worker : session_result Runtime_io.job;
}

let start_job jobs ~ctx ~base_workspace_root ~candidate_root ~implementation_paths =
  let progress = Atomic.make "Starting verification" in
  let worker = Runtime_io.start_owner jobs (fun ~should_cancel ->
    let on_progress message = Atomic.set progress message in
    let profile = Result.get_ok (Laccolith_verify.profile_of_args []) in
    let worker = Verification_job.{run=(fun f -> Runtime_io.compute jobs f)} in
    let run req = Verification_job.run ~ctx ~worker ~id:(Laccolith_verify.new_receipt_id ())
        ~should_cancel ~on_progress ~profile ~require_sandbox:true req in
    match candidate_root with
    | Some candidate ->
        (match run (Compare {baseline=base_workspace_root;candidate;paths=implementation_paths}) with
         | Ok result -> Comparison_result (profile,result)
         | Error e -> Session_error e)
    | None ->
        (match run (Single ctx.workspace_root) with
         | Ok r -> Single_result (profile,r.receipt.postimage_digest,r)
         | Error e -> Session_error e)) in
  {progress;worker}

let cancel_job job = Runtime_io.cancel job.worker
let job_progress job = Atomic.get job.progress

let take_job_result job =
  match Runtime_io.peek job.worker with
  | None -> None
  | Some (Ok result) -> Some result
  | Some (Error exn) -> Some (Session_internal_error (Printexc.to_string exn))

let one_line text =
  let text = Disclosure_policy.text text |> String.trim in
  let text = String.map (function '\n' | '\r' | '\t' -> ' ' | c -> c) text in
  Laccolith_core.Disclosure.abbreviate ~limit:160 text

let result_diagnostic (result:Laccolith_verify.run_result) =
  let stdout,stderr = Verification_log.streams result in
  let text = if String.trim stderr <> "" then stderr else stdout in
  match one_line text with
  | "" -> None
  | text -> Some text

let check_output label (result:Laccolith_verify.run_result) =
  let stdout,stderr = Verification_log.streams result in
  let stream name bytes = if bytes="" then name ^ "  (empty)" else name ^ "\n" ^ bytes in
  let launch = Option.fold ~none:"not_started" ~some:Laccolith_sys.Proc.launch_name result.launch in
  let loss = match result.capture with
    | Some info when result.truncated ->
        "\n" ^ Laccolith_core.Disclosure.omissions "native capture truncated" info.stdout_omitted info.stderr_omitted ^
        (if info.capture_error then "\nCapture error, additional missing bytes unknown" else "")
    | _ -> if result.truncated then " · capture truncated" else "" in
  Printf.sprintf "%s · exit=%d · launch=%s%s%s\n%s\n%s" label result.exit_code launch
    (if result.timed_out then " · timed out" else "") loss (stream "stdout" stdout) (stream "stderr" stderr)

let badge_status = function
  | Laccolith_core.Evidence.Satisfied -> `Validated
  | Laccolith_core.Evidence.Incomplete -> `Incomplete
  | Laccolith_core.Evidence.Unavailable -> `Unavailable
  | Laccolith_core.Evidence.Blocked -> `Blocked
  | Laccolith_core.Evidence.Contradicted -> `Contradicted
  | Laccolith_core.Evidence.Cancelled -> `Cancelled
  | Laccolith_core.Evidence.Stale -> `Stale
  | Laccolith_core.Evidence.Uncertain -> `Uncertain

let finish_job ~(ctx:Laccolith_host.Workspace_tools.host_ctx) ~refresh_drawer (m:Laccolith_tui.Tui_model.model) result =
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
      let report = badge.label ^ "\n" ^ check_output "Check" result in
      let card : Tui_model.tool_card =
        {id=Laccolith_store.fresh_id ctx.store ~prefix:"check"; kind=`Check;
         file_uri=None; task_id=Command_history.current_task m.plan;
         summary="Verification · " ^ profile.name;
         failed=status<>`Validated; result=Checks (ids,report);
         detail="Recorded check · " ^ profile.engine} in
      Command_history.record ctx ~events:["verify_receipt",badge.label ^ badge.receipt_detail] card;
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
        (comparison.baseline :: Option.to_list comparison.candidate)
        |> List.find_map result_diagnostic
        |> Option.map (fun text -> " · " ^ text)
        |> Option.value ~default:"" in
      let badge : Tui_model.evidence_badge =
        {status; label=Printf.sprintf "%s · %s (base=%s cand=%s)%s" label profile.name
           (Evidence.status_to_string comparison.baseline.decision.status)
           (candidate_status comparison.candidate)
           diagnostic;
         receipt_detail=Printf.sprintf "  base=%s · cand=%s · same_scope=%b"
           (Types.Id.to_string comparison.baseline.receipt.id)
           (Option.fold ~none:"not run" ~some:receipt_id comparison.candidate)
           comparison.same_scope;
         expanded=false} in
      let checks = comparison.baseline :: Option.to_list comparison.candidate in
      let ids = List.map receipt_id checks in
      let output index (result:Laccolith_verify.run_result) =
        let label = if index=0 then "Baseline" else "Candidate" in
        check_output label result in
      let report = String.concat "\n" (badge.label :: List.mapi output checks) in
      let card : Tui_model.tool_card =
        {id=Laccolith_store.fresh_id ctx.store ~prefix:"check"; kind=`Check;
         file_uri=None; task_id=Command_history.current_task m.plan;
         summary="Verification · " ^ profile.name;
         failed=status<>`Validated; result=Checks (ids,report);
         detail="Recorded comparison · " ^ profile.engine} in
      Command_history.record ctx ~events:["verify_comparison",badge.label ^ badge.receipt_detail] card;
      { (Tui_model.add_card m card) with pending_action=None; evidence=Some badge;
        status_flash=Some ("Compare: " ^ badge.label) } |> refresh_drawer
