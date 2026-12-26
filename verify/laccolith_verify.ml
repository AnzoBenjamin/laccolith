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
}

type comparison_verdict =
  | Improved
  | Preserved_pass
  | Regressed
  | Both_failing
  | Inconclusive of string

type comparison_result = {
  scope : string;
  baseline : run_result;
  candidate : run_result;
  verdict : comparison_verdict;
  same_scope : bool;
}

let receipt_counter = Atomic.make 1

let comparison_verdict_to_string = function
  | Improved -> "improved"
  | Preserved_pass -> "preserved_pass"
  | Regressed -> "regressed"
  | Both_failing -> "both_failing"
  | Inconclusive reason -> "inconclusive:" ^ reason

let workspace_tree_digest ~root =
  let files, _ = Laccolith_index.list_files ~root ~max_files:2000 () in
  let buf = Buffer.create 4096 in
  List.iter
    (fun rel ->
      let full = Filename.concat root rel in
      try
        let ic = open_in_bin full in
        Fun.protect
          ~finally:(fun () -> close_in_noerr ic)
          (fun () ->
            let len = min (256 * 1024) (in_channel_length ic) in
            let data = really_input_string ic len in
            let d = Content_digest.of_string data in
            Buffer.add_string buf rel;
            Buffer.add_char buf ':';
            Buffer.add_string buf (Content_digest.to_hex d);
            Buffer.add_char buf '\n')
      with _ -> ())
    files;
  Content_digest.of_string (Buffer.contents buf)

let make_result ~profile ~postimage_digest ~verdict ~cleanup_observed
    ~exit_code ~timed_out ~stdout ~stderr ~sandbox_backend =
  let id_num = Atomic.fetch_and_add receipt_counter 1 in
  let receipt : Evidence.receipt =
    {
      id = Id.receipt (Printf.sprintf "verify-%s-%d" profile.name id_num);
      engine = profile.engine;
      level = profile.level;
      verdict;
      scope = profile.name;
      postimage_digest;
      skipped_inputs = 0;
      revoked = false;
      cleanup_observed;
    }
  in
  let decision =
    Evidence.reduce ~required_level:profile.level
      ~current_postimage_digest:postimage_digest ~receipts:[ receipt ]
  in
  {
    receipt;
    decision;
    exit_code;
    timed_out;
    stdout;
    stderr;
    sandbox_backend;
  }

let run_profile ?sandbox_backend ?(require_sandbox = false) ~cwd
    ~postimage_digest ~profile () =
  if require_sandbox then
    let policy : Sandbox.policy =
      { workspace_root = cwd; writable = true; allow_network = false }
    in
    let eff_backend =
      match sandbox_backend with Some b -> b | None -> Sandbox.detect ()
    in
    match
      Sandbox.run_sandboxed ~backend:eff_backend ~policy ~argv:profile.argv
        ~timeout_ms:profile.timeout_ms ~max_output_bytes:(1024 * 1024) ()
    with
    | Error (`Unavailable reason) ->
        Ok
          (make_result ~profile ~postimage_digest ~verdict:Unavailable
             ~cleanup_observed:true ~exit_code:126 ~timed_out:false ~stdout:""
             ~stderr:reason
             ~sandbox_backend:(Some (Sandbox.backend_to_string eff_backend)))
    | Error (`Sys e) -> Error e
    | Ok out ->
        let verdict : Evidence.verdict =
          if out.timed_out then Uncertain
          else if out.exit_code = 127 then Unavailable
          else if out.exit_code = 0 then Passed
          else Failed
        in
        Ok
          (make_result ~profile ~postimage_digest ~verdict
             ~cleanup_observed:out.cleanup_observed ~exit_code:out.exit_code
             ~timed_out:out.timed_out ~stdout:out.stdout ~stderr:out.stderr
             ~sandbox_backend:(Some (Sandbox.backend_to_string eff_backend)))
  else
    match
      Laccolith_sys.Proc.run ~cwd ~argv:profile.argv
        ~timeout_ms:profile.timeout_ms ~max_output_bytes:(1024 * 1024)
    with
    | Error e -> Error e
    | Ok out ->
        let verdict : Evidence.verdict =
          if out.timed_out then Uncertain
          else if out.exit_code = 127 then Unavailable
          else if out.exit_code = 0 then Passed
          else Failed
        in
        Ok
          (make_result ~profile ~postimage_digest ~verdict
             ~cleanup_observed:out.cleanup_observed ~exit_code:out.exit_code
             ~timed_out:out.timed_out ~stdout:out.stdout ~stderr:out.stderr
             ~sandbox_backend:None)

let compare_baseline_candidate ?sandbox_backend ?(require_sandbox = false)
    ~baseline_cwd ~candidate_cwd ~profile () =
  let base_digest = workspace_tree_digest ~root:baseline_cwd in
  let cand_digest = workspace_tree_digest ~root:candidate_cwd in
  match
    run_profile ?sandbox_backend ~require_sandbox ~cwd:baseline_cwd
      ~postimage_digest:base_digest ~profile ()
  with
  | Error e -> Error e
  | Ok baseline -> (
      match
        run_profile ?sandbox_backend ~require_sandbox ~cwd:candidate_cwd
          ~postimage_digest:cand_digest ~profile ()
      with
      | Error e -> Error e
      | Ok candidate ->
          let same_scope =
            String.equal baseline.receipt.scope candidate.receipt.scope
          in
          let verdict =
            if not same_scope then Inconclusive "scope_mismatch"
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
              scope = profile.name;
              baseline;
              candidate;
              verdict;
              same_scope;
            })

module Worktree = struct
  type lease = {
    path : string;
    base_repo : string;
  }

  type publish_result = {
    files_changed : int;
    diff_stat : string;
    applied : bool;
  }

  let run_git ~cwd args =
    match
      Laccolith_sys.Proc.run ~cwd ~argv:(Array.of_list ("git" :: args))
        ~timeout_ms:15000 ~max_output_bytes:(2 * 1024 * 1024)
    with
    | Error e -> Error (Laccolith_sys.error_to_string e)
    | Ok out ->
        if out.exit_code = 0 && not out.timed_out then Ok out.stdout
        else
          Error
            (Printf.sprintf "git %s failed (exit=%d): %s"
               (String.concat " " args) out.exit_code out.stderr)

  let create ~repo_root ~target_dir =
    match run_git ~cwd:repo_root [ "worktree"; "add"; "--detach"; target_dir ] with
    | Ok _ -> Ok { path = target_dir; base_repo = repo_root }
    | Error e -> Error e

  let status lease =
    match run_git ~cwd:lease.path [ "status"; "--porcelain" ] with
    | Error e -> Error e
    | Ok out ->
        let lines =
          String.split_on_char '\n' out
          |> List.map String.trim
          |> List.filter (fun s -> s <> "")
        in
        Ok lines

  let diff lease =
    (* Stage untracked files with intent-to-add so git diff captures new files too *)
    ignore (run_git ~cwd:lease.path [ "add"; "-N"; "." ]);
    run_git ~cwd:lease.path [ "diff" ]

  let publish lease =
    match diff lease with
    | Error e -> Error e
    | Ok patch ->
        if String.trim patch = "" then
          Ok { files_changed = 0; diff_stat = "0 files changed"; applied = false }
        else
          let patch_file =
            Printf.sprintf "/tmp/laccolith-publish-%d-%d.patch"
              (Unix.getpid ())
              (int_of_float (Unix.gettimeofday () *. 1000.0))
          in
          let oc = open_out_bin patch_file in
          output_string oc patch;
          close_out oc;
          let cleanup_patch () =
            if Sys.file_exists patch_file then Unix.unlink patch_file
          in
          Fun.protect ~finally:cleanup_patch (fun () ->
              match run_git ~cwd:lease.base_repo [ "apply"; "--check"; patch_file ] with
              | Error e -> Error ("publish preflight conflict: " ^ e)
              | Ok _ -> (
                  let stat =
                    match
                      run_git ~cwd:lease.base_repo
                        [ "apply"; "--stat"; patch_file ]
                    with
                    | Ok s -> String.trim s
                    | Error _ -> ""
                  in
                  match run_git ~cwd:lease.base_repo [ "apply"; patch_file ] with
                  | Error e -> Error ("publish apply failed: " ^ e)
                  | Ok _ ->
                      let changed =
                        match status lease with
                        | Ok xs -> List.length xs
                        | Error _ -> 1
                      in
                      Ok
                        {
                          files_changed = max 1 changed;
                          diff_stat = stat;
                          applied = true;
                        }))

  let remove lease =
    match
      run_git ~cwd:lease.base_repo
        [ "worktree"; "remove"; "--force"; lease.path ]
    with
    | Ok _ -> Ok ()
    | Error e -> Error e
end
