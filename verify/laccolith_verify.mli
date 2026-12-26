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

val run_profile :
  cwd:string ->
  postimage_digest:Content_digest.t ->
  profile:profile ->
  (run_result, Laccolith_sys.sys_error) result

module Worktree : sig
  type lease = {
    path : string;
    base_repo : string;
  }

  val create :
    repo_root:string -> target_dir:string -> (lease, string) result

  val diff : lease -> (string, string) result
  val remove : lease -> (unit, string) result
end
