open Laccolith_core
open Laccolith_core.Types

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
}

let receipt_counter = Atomic.make 1

let run_profile ~cwd ~postimage_digest ~profile =
  match
    Laccolith_sys.Proc.run ~cwd ~argv:profile.argv ~timeout_ms:profile.timeout_ms
      ~max_output_bytes:(1024 * 1024)
  with
  | Error e -> Error e
  | Ok out ->
      let verdict : Evidence.verdict =
        if out.timed_out then Uncertain
        else if out.exit_code = 127 then Unavailable
        else if out.exit_code = 0 then Passed
        else Failed
      in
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
          cleanup_observed = out.cleanup_observed;
        }
      in
      let decision =
        Evidence.reduce ~required_level:profile.level
          ~current_postimage_digest:postimage_digest ~receipts:[ receipt ]
      in
      Ok
        {
          receipt;
          decision;
          exit_code = out.exit_code;
          timed_out = out.timed_out;
          stdout = out.stdout;
          stderr = out.stderr;
        }

module Worktree = struct
  type lease = {
    path : string;
    base_repo : string;
  }

  let run_git ~cwd args =
    match
      Laccolith_sys.Proc.run ~cwd ~argv:(Array.of_list ("git" :: args))
        ~timeout_ms:15000 ~max_output_bytes:(1024 * 1024)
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

  let diff lease = run_git ~cwd:lease.path [ "diff" ]

  let remove lease =
    match
      run_git ~cwd:lease.base_repo
        [ "worktree"; "remove"; "--force"; lease.path ]
    with
    | Ok _ -> Ok ()
    | Error e -> Error e
end
