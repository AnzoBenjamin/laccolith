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

type capture_loss = {stdout_omitted:int; stderr_omitted:int; capture_error:bool}

type run_result = {
  capture : capture_loss option;
  launch : Laccolith_sys.Proc.launch option;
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

type comparison_verdict = Evidence.comparison_verdict =
  | Improved
  | Preserved_pass
  | Regressed
  | Both_failing
  | Cancelled
  | Inconclusive of string

type comparison_result = {
  scope : string;
  baseline : run_result;
  candidate : run_result option;
  verdict : comparison_verdict;
  same_scope : bool;
}

let profile_of_args args =
  let invalid = Error "expected test, build, compile, lint or format" in
  match (if args=[] then ["--profile";"test"] else args) with
  | ["--profile";name] ->
      (match Dune_profile.find name with
      | None -> invalid
      | Some p -> Ok {name;engine="dune";argv=Array.of_list (Dune_profile.request p);
                     timeout_ms=Dune_profile.timeout_ms;level=Evidence.Validated})
  | "--profile" :: _ | [] -> invalid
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

let new_receipt_id () =
  Laccolith_core.Types.Id.receipt ("verify-" ^ String.sub (Content_digest.of_string (
    if Sys.win32 then Result.get_ok (Laccolith_sys.Windows.random 32)
    else In_channel.with_open_bin "/dev/urandom" (fun ic -> really_input_string ic 32))
    |> Content_digest.to_hex) 0 32)

let make_result ~capture ~coverage ~launch ~receipt_id ~scope ~profile ~postimage_digest ~skipped_inputs ~verdict ~cleanup_observed
    ~exit_code ~timed_out ~stdout ~stderr ~sandbox_backend ~replay ~truncated =
  let binding = Replay.binding ~receipt_id ~name:profile.name ~level:profile.level in
  let receipt : Evidence.receipt =
    {
      id = receipt_id; binding=Some binding; coverage;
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
    Evidence.reduce_claim ~claim:(Option.get (Evidence.claim_of_receipt receipt))
      ~current_postimage_digest:postimage_digest ~receipts:[receipt]
  in
  {
    receipt; launch; capture;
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

let execute_profile ~selected ~should_cancel ~cwd ~backend ~profile ~runtime ~actual_argv =
  let max_output_bytes = Replay.output_limit in
  let argv = profile.argv and timeout_ms = profile.timeout_ms in
  let observation = Result.map (fun result -> result,`Null) in
  match backend,runtime with
  | Some (Sandbox.Bwrap bin),Some (Ok files) when profile.level=Validated ->
      let cleanup_failed _ = Error (`Cleanup_unconfirmed (Sandbox.scratch_failure ())) in
      Scratch.with_directory "laccolith-runtime-" ~cleanup_failed (fun dir ->
        let image = Filename.concat dir.path "image" and scratch = Filename.concat dir.path "build" in
        let ( let* ) = Result.bind in
        let* () = Runtime.materialize ~scratch image files |> Result.map_error (fun reason -> `Unavailable reason) in
        if should_cancel () then Error `Cancelled else
        let* result = Sandbox.run_dune ~should_cancel ~bin ~source:cwd ~image ~scratch
            ~argv:actual_argv ~timeout_ms ~max_output_bytes in
        let witness = if profile.name="test" then Dune_cases.trace ~scratch ~selected else `Null in
        Ok (result,witness))
  | _,Some (Error reason) -> Error (`Unavailable ("runtime identity unavailable: " ^ reason))
  | _ when profile.level = Evidence.Validated -> Error (`Unavailable "immutable check boundary unavailable")
  | Some backend,_ ->
      let policy : Sandbox.policy =
        { workspace_root = cwd; writable = true; allow_network = false } in
      Sandbox.run_sandboxed ~should_cancel ~backend ~policy ~argv ~timeout_ms
        ~max_output_bytes () |> observation
  | None,_ ->
      Laccolith_sys.Proc.run_cancellable ~should_cancel ~cwd ~argv
        ~timeout_ms ~max_output_bytes
      |> Result.map_error (fun e -> `Sys e) |> observation

(* Each command runs in a fresh disposable copy. The source and the copy
   must agree at admission. Only the Dune adapter requires a read-only mount. *)
let cleanup_failed = Result.map (fun result ->
  let invalid = invalidate "staging_cleanup_unconfirmed" result in
  { invalid with receipt = {invalid.receipt with cleanup_observed=false; verdict=Uncertain};
                 decision = {invalid.decision with status=Uncertain} })

let run_profile ?(implementation_paths=[]) ?receipt_id ?sandbox_backend ?(require_sandbox=false) ?should_cancel ?on_progress
    ~cwd ~postimage_digest ~profile () =
  if Array.length profile.argv = 0 then Error Laccolith_sys.Invalid_path else
  let should_cancel = Option.value ~default:(fun () -> false) should_cancel in
  let on_progress = Option.value ~default:(fun _ -> ()) on_progress in
  let profile = admitted_profile profile in
  let declared = implementation_paths in
  let receipt_id = match receipt_id with Some id -> id | None -> new_receipt_id () in
  on_progress "Checking sandbox availability";
  let backend = if require_sandbox || profile.level=Validated then
      Some (Sandbox.qualified sandbox_backend) else None in
  let sandbox_backend = Option.map Sandbox.backend_to_string backend in
  on_progress "Scanning workspace";
  let inputs = Manifest.read ~root:cwd in
  on_progress "Capturing verification scope";
  let testing = profile.level=Validated && profile.name="test" in
  let selected = if testing then
      Option.fold ~none:`Null ~some:Dune_cases.strings (Dune_cases.select ~root:cwd ~declared inputs.files)
    else `Null in
  let runtime = match profile.level,backend with
    | Validated,Some (Sandbox.Bwrap _) when not (should_cancel ()) ->
        let has extensions = List.exists (fun f -> List.mem (Filename.extension f.Manifest.path) extensions) inputs.files in
        Some (Runtime.capture ~native_build:(has [".ml";".mli";".c";".opam"])
          ~zig:(has [".zig"]) ~python:(has [".py"])
          ~checker:(Laccolith_sys.Proc.executable profile.argv.(0)) ~launcher:(Laccolith_sys.Proc.executable "ocamlc"))
    | Validated,_ -> Some (Error "immutable runtime unavailable")
    | _ -> None in
  let capture () = Replay.capture ~runtime ~selected ~cwd ~name:profile.name ~engine:profile.engine
      ~level:profile.level ~timeout_ms:profile.timeout_ms ~argv:profile.argv ~declared
      ~backend ~inputs:(Some inputs) in
  let scope,original,actual_argv = capture () in
  let make ~capture ~witness ~launch =
    let replay = Replay.with_witness original witness in
    let coverage = if testing then Dune_cases.coverage ~selected witness else Evidence.Not_applicable in
    make_result ~capture ~launch ~receipt_id ~profile ~postimage_digest ~sandbox_backend ~scope ~replay ~coverage in
  let make_unstarted ~verdict = make ~capture:None ~witness:`Null ~launch:None ~verdict in
  let uncertain (failure : Sandbox.cleanup_failure) =
    Ok (make_unstarted ~truncated:failure.truncated ~skipped_inputs:inputs.skipped ~verdict:Uncertain
          ~cleanup_observed:false ~exit_code:failure.exit_code ~timed_out:failure.timed_out
          ~stdout:"" ~stderr:failure.reason)
  in
  let unavailable reason =
    Ok (make_unstarted ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Unavailable
          ~cleanup_observed:true ~exit_code:126 ~timed_out:false ~stdout:"" ~stderr:reason)
  in
  let cancelled () =
    Ok (make_unstarted ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Cancelled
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
        Ok (make_unstarted ~truncated:false ~skipped_inputs:inputs.skipped ~verdict:Skipped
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
                match execute_profile ~selected ~should_cancel ~cwd:root ~backend ~profile ~runtime ~actual_argv with
                | Error `Cancelled -> cancelled ()
                | Error (`Cleanup_unconfirmed failure) -> uncertain failure
                | Error (`Sys e) -> unavailable (Laccolith_sys.error_to_string e)
                | Error (`Unavailable reason) -> unavailable reason
                | Ok ((out, cancelled),witness) ->
                    on_progress "Finalizing verification";
                    let verdict : Evidence.verdict =
                      if not out.cleanup_observed || out.timed_out then Uncertain
                      else if cancelled then Cancelled
                      else match out.launch with
                        | Missing | Exec_failed | Setup_failed | Unknown -> Unavailable
                        | Executed -> if out.exit_code = 0 then Passed else Failed in
                    let staged = if Scratch.owned dir then Manifest.read ~root else inputs in
                    let loss = {stdout_omitted=out.stdout_omitted; stderr_omitted=out.stderr_omitted;
                                   capture_error=out.capture_error} in
                    let result = make ~capture:(Some loss) ~witness ~launch:(Some out.launch) ~truncated:out.truncated ~verdict ~skipped_inputs:inputs.skipped
                      ~cleanup_observed:out.cleanup_observed ~exit_code:out.exit_code
                      ~timed_out:out.timed_out ~stdout:out.stdout ~stderr:out.stderr in
                    let replay = result.replay in
                    let result =
                      if not (Content_digest.equal staged.digest inputs.digest) then
                        invalidate "staged_inputs_changed_during_execution" result
                      else if capture () <> (scope,original,actual_argv) then
                        invalidate "checker_changed_during_execution" result
                      else if not (String.is_valid_utf_8 replay) || Disclosure.redact replay <> replay
                              || not (replay_matches result.receipt replay) then
                        invalidate "unreplayable_scope" result
                      else result in
                    Ok (recheck_source ~root:cwd result)))
         )

let compare_results ~baseline_cwd ~candidate_cwd ~baseline ~candidate =
  let baseline = recheck_source ~root:baseline_cwd baseline in
  let candidate = Option.map (recheck_source ~root:candidate_cwd) candidate in
  let same_scope, verdict = Evidence.compare_receipts ~baseline:baseline.receipt
    ~candidate:(Option.map (fun result -> result.receipt) candidate) in
  {scope=baseline.receipt.scope; baseline; candidate; verdict; same_scope}

let compare_baseline_candidate ?(implementation_paths=[]) ?sandbox_backend
    ?(require_sandbox = false) ?should_cancel ?on_progress
    ~baseline_cwd ~candidate_cwd ~profile () =
  let run_profile = run_profile ~implementation_paths in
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
  | Ok baseline when baseline.receipt.verdict = Cancelled || not baseline.receipt.cleanup_observed ->
      Ok (compare_results ~baseline_cwd ~candidate_cwd ~baseline ~candidate:None)
  | Ok baseline -> (
      on_progress "Verifying candidate";
      match
        run_profile ?sandbox_backend ~require_sandbox ~should_cancel ~on_progress
          ~cwd:candidate_cwd ~postimage_digest:cand_digest ~profile ()
      with
      | Error e -> Error e
      | Ok candidate ->
          Ok (compare_results ~baseline_cwd ~candidate_cwd ~baseline ~candidate:(Some candidate)))

module Worktree = Worktree
