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

val workspace_tree_digest : root:string -> Content_digest.t

val run_profile :
  ?sandbox_backend:Sandbox.backend ->
  ?require_sandbox:bool ->
  cwd:string ->
  postimage_digest:Content_digest.t ->
  profile:profile ->
  unit ->
  (run_result, Laccolith_sys.sys_error) result

val compare_baseline_candidate :
  ?sandbox_backend:Sandbox.backend ->
  ?require_sandbox:bool ->
  baseline_cwd:string ->
  candidate_cwd:string ->
  profile:profile ->
  unit ->
  (comparison_result, Laccolith_sys.sys_error) result

val comparison_verdict_to_string : comparison_verdict -> string

module Worktree : sig
  type lease = {
    path : string;
    base_repo : string;
  }

  type publish_result = {
    files_changed : int;
    diff_stat : string;
    applied : bool;
  }

  val create :
    repo_root:string -> target_dir:string -> (lease, string) result

  val status : lease -> (string list, string) result
  val diff : lease -> (string, string) result
  val publish : lease -> (publish_result, string) result
  val remove : lease -> (unit, string) result
end
