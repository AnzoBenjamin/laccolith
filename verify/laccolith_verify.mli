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
  capture : capture_loss option; (** Native byte accounting when a process observation was returned. *)
  launch : Laccolith_sys.Proc.launch option;
  receipt : Evidence.receipt;
  decision : Evidence.decision;
  exit_code : int;
  timed_out : bool;
  stdout : string;
  stderr : string;
  sandbox_backend : string option;
  truncated : bool;
  replay : string;  (** JSON scope evidence captured at admission, not a command to run. *)
}

(** Recompute scope and postimage from retained evidence, without touching
    the current tree or resolving tools again. Does not authorize execution. *)
val replay_matches : Evidence.receipt -> string -> bool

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

val profile_of_args : string list -> (profile, string) result
val workspace_tree_digest : root:string -> Content_digest.t

val new_receipt_id : unit -> Id.receipt Id.t

(** Recheck both inputs before deriving the comparison. None records a side
    that never started and never acquired a receipt. *)
val compare_results : baseline_cwd:string -> candidate_cwd:string ->
  baseline:run_result -> candidate:run_result option -> comparison_result

val run_profile :
  ?implementation_paths:string list ->
  ?receipt_id:Id.receipt Id.t ->
  ?sandbox_backend:Sandbox.backend ->
  ?require_sandbox:bool ->
  ?should_cancel:(unit -> bool) ->
  ?on_progress:(string -> unit) ->
  cwd:string ->
  postimage_digest:Content_digest.t ->
  profile:profile ->
  unit ->
  (run_result, Laccolith_sys.sys_error) result

(** By default every admitted input contributes to comparison scope. The host
    can declare existing implementation files whose contents may differ. Other
    inputs (including case membership, modes and checker scripts) remain bound. *)
val compare_baseline_candidate :
  ?implementation_paths:string list ->
  ?sandbox_backend:Sandbox.backend ->
  ?require_sandbox:bool ->
  ?should_cancel:(unit -> bool) ->
  ?on_progress:(string -> unit) ->
  baseline_cwd:string ->
  candidate_cwd:string ->
  profile:profile ->
  unit ->
  (comparison_result, Laccolith_sys.sys_error) result

val comparison_verdict_to_string : comparison_verdict -> string

module Worktree : sig
  type ownership
  type lease = private {
    path : string;
    base_repo : string;
    base_revision : string;
    ownership : ownership;
  }

  type publish_result = {
    files_changed : int;
    diff_stat : string;
    applied : bool;
  }

  type plan
  module Default : sig
    (** Creation requires the repository root and a previously absent sibling
        or external target. Unsupported entries leave existing user data intact. *)
    val create :
      repo_root:string -> target_dir:string -> (lease, string) result

    val status : lease -> (string list, string) result

    (** The complete working result relative to the leased revision. Fails
        rather than omitting ignored files or distinct staged-only versions. *)
    val diff : lease -> (string, string) result

    val encode_plan : plan -> Yojson.Basic.t
    val decode_plan : Yojson.Basic.t -> plan option

    (** Observe both trees under lock. No installation or cleanup. *)
    val observe : base_repo:string -> plan ->
      ([ `Before | `After ] -> (unit,string) result) -> (unit,string) result

    (** The host must persist the complete plan before returning the settlement
        callback. Both callbacks run under the same cooperative locks. *)
    val publish : admit:(plan -> (unit -> (unit,string) result,string) result) ->
      lease -> approved_patch:string -> (publish_result, string) result

    (** Remove only a clean, owned, detached checkout. *)
    val remove : lease -> (unit, string) result

    (** Require separate, explicit confirmation of the entire current [diff].
        Ignored files, hidden staged changes and new commits block removal. *)
    val discard : lease -> approved_patch:string -> (unit, string) result
  end
  module Make (_ : sig val worker : Laccolith_sys.worker end) : module type of Default
  include module type of Default
end
