open Laccolith_core
open Laccolith_core.Types

module Sandbox = Sandbox

type profile = {
  name : string;
  engine : string;
  argv : string array;
  timeout_ms : int;
  level : Evidence.level;
}

type run_result = {
  receipt : Evidence.receipt;
  decision : Evidence.decision;
  exit_code : int;
  timed_out : bool;
  stdout : string;
  stderr : string;
  sandbox_backend : string option;
  truncated : bool;
  replay : string;
}

let replay_matches = Replay.matches

type comparison_verdict =
  | Improved
  | Preserved_pass
  | Regressed
  | Both_failing
  | Cancelled
  | Inconclusive of string

type comparison_result = {
  scope : string;
  baseline : run_result;
  candidate : run_result;
  verdict : comparison_verdict;
  same_scope : bool;
}

let profile_of_args = function
  | [] | ["--profile";"test"] ->
      Ok {name="test";engine="dune";argv=[|"dune";"runtest"|];
          timeout_ms=60000;level=Evidence.Validated}
  | ["--profile"; ("build" | "lint" | "format" | "compile" as name)] ->
      let target = match name with "lint" -> "@lint" | "format" -> "@fmt"
        | "compile" -> "@check" | _ -> "@all" in
      Ok {name;engine="dune";argv=[|"dune";"build";target|];
          timeout_ms=60000;level=Evidence.Validated}
  | "--profile" :: _ -> Error "expected test, build, compile, lint or format"
  | engine :: _ as args ->
      Ok {name=String.concat " " args; engine; argv=Array.of_list args;
          timeout_ms=60000; level=Evidence.Observed}

(* Only a complete built-in declaration can request validation. Freeze the
   vector before capture so a caller cannot mutate it between checks. *)
let admitted_profile p =
  let argv = Array.copy p.argv in
  match profile_of_args ["--profile";p.name] with
  | Ok builtin when builtin = {p with argv} -> builtin
  | _ -> {p with argv; engine=argv.(0); level=Evidence.Observed}

let comparison_verdict_to_string = function
  | Improved -> "improved"
  | Preserved_pass -> "preserved_pass"
  | Regressed -> "regressed"
  | Both_failing -> "both_failing"
  | Cancelled -> "cancelled"
  | Inconclusive reason -> "inconclusive:" ^ reason

let workspace_tree_digest ~root = (Manifest.read ~root).digest

let make_result ~scope ~profile ~postimage_digest ~skipped_inputs ~verdict ~cleanup_observed
    ~exit_code ~timed_out ~stdout ~stderr ~sandbox_backend ~replay ~truncated =
  let entropy =
    if Sys.win32 then (match Laccolith_sys.Windows.random 32 with
      | Ok bytes -> bytes
      | Error _ -> failwith "system random generator unavailable")
    else In_channel.with_open_bin "/dev/urandom" (fun ic -> really_input_string ic 32) in
  let id = Content_digest.of_string entropy |> Content_digest.to_hex in
  let receipt : Evidence.receipt =
    {
      id = Id.receipt ("verify-" ^ String.sub id 0 32);
      engine = profile.engine;
      level = profile.level;
      verdict;
      scope;
      postimage_digest;
      skipped_inputs;
      revoked = false;
      cleanup_observed;
    }
  in
  let decision =
    Evidence.reduce_claim ~claim:{claim_id=Id.claim id; required_level=profile.level;
      required_scope=scope; required_engine=profile.engine}
      ~current_postimage_digest:postimage_digest ~receipts:[receipt]
  in
  {
    receipt;
    decision;
    exit_code;
    timed_out;
    stdout;
    stderr;
    sandbox_backend; replay; truncated;
  }

(* Preserve process observations, but revoke the receipt itself. Merely changing
   the immediate decision would let a replay satisfy the original claim. *)
let invalidate reason result =
  let receipt = {result.receipt with revoked=true} in
  let decision : Evidence.decision =
    {status=(if result.timed_out || not receipt.cleanup_observed then Uncertain else Stale); achieved_level=Unverified;
     supporting_receipts=[]; reasons=reason :: result.decision.reasons} in
  {result with receipt; decision}

let recheck_source ~root result =
  if Content_digest.equal result.receipt.postimage_digest (workspace_tree_digest ~root)
  then result else invalidate "source_changed_during_verification" result

let execute_profile ~should_cancel ~cwd ~backend ~profile ~checker ~actual_argv =
  let max_output_bytes = Replay.output_limit in
  let argv = profile.argv and timeout_ms = profile.timeout_ms in
  match backend with
  | Some (Sandbox.Bwrap bin) when profile.level = Evidence.Validated ->
      Sandbox.run_dune ~should_cancel ~bin ~source:cwd ~checker ~argv:actual_argv
        ~timeout_ms ~max_output_bytes
  | _ when profile.level = Evidence.Validated -> Error (`Unavailable "immutable check boundary unavailable")
  | Some backend ->
      let policy : Sandbox.policy =
        { workspace_root = cwd; writable = true; allow_network = false } in
      Sandbox.run_sandboxed ~should_cancel ~backend ~policy ~argv ~timeout_ms
        ~max_output_bytes ()
  | None ->
      Laccolith_sys.Proc.run_cancellable ~should_cancel ~cwd ~argv
        ~timeout_ms ~max_output_bytes
      |> Result.map_error (fun e -> `Sys e)

(* Each command runs in a fresh disposable copy. The source and the copy
   must agree at admission. Only the Dune adapter requires a read-only mount. *)
let cleanup_failed = Result.map (fun result ->
  let invalid = invalidate "staging_cleanup_unconfirmed" result in
  { invalid with receipt = {invalid.receipt with cleanup_observed=false; verdict=Uncertain};
                 decision = {invalid.decision with status=Uncertain} })

let run ~declared ?sandbox_backend ?(require_sandbox=false) ?should_cancel ?on_progress
    ~cwd ~postimage_digest ~profile () =
  if Array.length profile.argv = 0 then Error Laccolith_sys.Invalid_path else
  let should_cancel = Option.value ~default:(fun () -> false) should_cancel in
  let on_progress = Option.value ~default:(fun _ -> ()) on_progress in
  let profile = admitted_profile profile in
  on_progress "Checking sandbox availability";
  let backend = if require_sandbox || profile.level=Validated then
      Some (Sandbox.qualified sandbox_backend) else None in
  let sandbox_backend = Option.map Sandbox.backend_to_string backend in
  on_progress "Scanning workspace";
  let inputs = Manifest.read ~root:cwd in
  on_progress "Capturing verification scope";
  let capture () = Replay.capture ~cwd ~name:profile.name ~engine:profile.engine
      ~level:profile.level ~timeout_ms:profile.timeout_ms ~argv:profile.argv ~declared
      ~backend ~inputs:(Some inputs) in
  let scope,replay,checker,actual_argv = capture () in
  let make = make_result ~profile ~postimage_digest ~sandbox_backend ~scope ~replay in
  let uncertain (failure : Sandbox.cleanup_failure) =
    Ok (make ~truncated:failure.truncated ~skipped_inputs:inputs.skipped ~verdict:Uncertain
          ~cleanup_observed:false ~exit_code:failure.exit_code ~timed_out:failure.timed_out
          ~stdout:"" ~stderr:failure.reason)
  in
  let unavailable reason =
    Ok (make ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Unavailable
          ~cleanup_observed:true ~exit_code:126 ~timed_out:false ~stdout:"" ~stderr:reason)
  in
  let cancelled () =
    Ok (make ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Cancelled
          ~cleanup_observed:true ~exit_code:130 ~timed_out:false ~stdout:""
          ~stderr:"verification cancelled")
  in
  match backend with
  | Some (Sandbox.Cleanup_unconfirmed failure) -> uncertain failure
  | _ when should_cancel () -> cancelled ()
  | Some (Sandbox.Unavailable reason) -> unavailable ("sandbox_unavailable: " ^ reason)
  | Some (Sandbox.Seatbelt _) when profile.level=Validated -> unavailable "immutable check boundary unavailable"
  | _ ->
      let incomplete reason =
        Ok (make ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Skipped
            ~cleanup_observed:true ~exit_code:125 ~timed_out:false ~stdout:""
            ~stderr:reason)
      in
      if inputs.skipped <> 0 || not (Content_digest.equal inputs.digest postimage_digest) then
        incomplete "source manifest incomplete or changed"
      else
        (on_progress "Preparing scratch workspace";
         Scratch.with_directory "laccolith-check-" ~cleanup_failed (fun dir ->
          let root = dir.path in
          match Manifest.stage ~cwd ~root inputs with
          | Error _ -> incomplete "staging failed"
          | Ok () when not (Content_digest.equal (workspace_tree_digest ~root) inputs.digest) ->
              incomplete "staging manifest mismatch"
          | Ok () ->
              if should_cancel () then cancelled () else (
                on_progress ("Running " ^ profile.name);
                match execute_profile ~should_cancel ~cwd:root ~backend ~profile ~checker ~actual_argv with
                | Error `Cancelled -> cancelled ()
                | Error (`Cleanup_unconfirmed failure) -> uncertain failure
                | Error (`Sys e) -> Error e
                | Error (`Unavailable reason) -> unavailable reason
                | Ok (out, cancelled) ->
                    on_progress "Finalizing verification";
                    let verdict : Evidence.verdict =
                      if not out.cleanup_observed || out.timed_out then Uncertain
                      else if cancelled then Cancelled
                      else if out.exit_code = 127 then Unavailable
                      else if out.exit_code = 0 then Passed
                      else Failed in
                    let staged = if Scratch.owned dir then Manifest.read ~root else inputs in
                    let result = make ~truncated:out.truncated ~verdict ~skipped_inputs:inputs.skipped
                      ~cleanup_observed:out.cleanup_observed ~exit_code:out.exit_code
                      ~timed_out:out.timed_out ~stdout:out.stdout ~stderr:out.stderr in
                    let result =
                      if not (Content_digest.equal staged.digest inputs.digest) then
                        invalidate "staged_inputs_changed_during_execution" result
                      else if capture () <> (scope,replay,checker,actual_argv) then
                        invalidate "checker_changed_during_execution" result
                      else if not (String.is_valid_utf_8 replay) || Disclosure.redact replay <> replay
                              || not (replay_matches result.receipt replay) then
                        invalidate "unreplayable_scope" result
                      else result in
                    Ok (recheck_source ~root:cwd result)))
         )

let run_profile = run ~declared:[]

let compare_baseline_candidate ?(implementation_paths=[]) ?sandbox_backend
    ?(require_sandbox = false) ?should_cancel ?on_progress
    ~baseline_cwd ~candidate_cwd ~profile () =
  let run_profile = run ~declared:implementation_paths in
  let should_cancel = Option.value ~default:(fun () -> false) should_cancel in
  let on_progress = Option.value ~default:(fun _ -> ()) on_progress in
  let base_digest = workspace_tree_digest ~root:baseline_cwd in
  let cand_digest = workspace_tree_digest ~root:candidate_cwd in
  on_progress "Verifying baseline";
  match
    run_profile ?sandbox_backend ~require_sandbox ~should_cancel ~on_progress
      ~cwd:baseline_cwd ~postimage_digest:base_digest ~profile ()
  with
  | Error e -> Error e
  | Ok baseline when baseline.receipt.verdict = Cancelled ->
      Ok {scope=baseline.receipt.scope; baseline; candidate=baseline;
          verdict=Cancelled; same_scope=false}
  | Ok baseline -> (
      on_progress "Verifying candidate";
      match
        run_profile ?sandbox_backend ~require_sandbox ~should_cancel ~on_progress
          ~cwd:candidate_cwd ~postimage_digest:cand_digest ~profile ()
      with
      | Error e -> Error e
      | Ok candidate ->
          let baseline = recheck_source ~root:baseline_cwd baseline in
          let candidate = recheck_source ~root:candidate_cwd candidate in
          let same_scope =
            String.equal baseline.receipt.scope candidate.receipt.scope
            && baseline.sandbox_backend = candidate.sandbox_backend
            && not (baseline.receipt.revoked || candidate.receipt.revoked)
            && baseline.receipt.skipped_inputs = 0 && candidate.receipt.skipped_inputs = 0
          in
          let verdict =
            if not (baseline.receipt.cleanup_observed && candidate.receipt.cleanup_observed) then
              Inconclusive "cleanup_unconfirmed"
            else if candidate.receipt.verdict = Cancelled then Cancelled
            else if not same_scope then Inconclusive "scope_mismatch"
            else
              match (baseline.decision.status, candidate.decision.status) with
              | Satisfied, Satisfied -> Preserved_pass
              | Blocked, Satisfied -> Improved
              | Satisfied, Blocked -> Regressed
              | Blocked, Blocked -> Both_failing
              | _, Unavailable -> Inconclusive "candidate_unavailable"
              | Unavailable, _ -> Inconclusive "baseline_unavailable"
              | _, Uncertain | Uncertain, _ -> Inconclusive "uncertain_run"
              | b, c ->
                  Inconclusive
                    (Printf.sprintf "base=%s cand=%s"
                       (Evidence.status_to_string b)
                       (Evidence.status_to_string c))
          in
          Ok
            {
              scope = baseline.receipt.scope;
              baseline;
              candidate;
              verdict;
              same_scope;
            })

module Worktree = Worktree
