open Types

type level =
  | Unverified
  | Observed
  | Validated
  | Reviewed
  | Verified

type comparison_verdict = Improved | Preserved_pass | Regressed | Both_failing
                        | Cancelled | Inconclusive of string

type verdict =
  | Passed
  | Failed
  | Skipped
  | Unavailable
  | Cancelled
  | Uncertain

type purpose = Build | Test | Compile | Lint | Format | Review | Command_observation

type coverage =
  | Not_applicable
  | Complete of { selected:int; executed:int; passed:int; selection:string }
  | Partial of string list
  | Empty
  | Unknown
  | Coverage_unavailable of string

type binding = {claim:Id.claim Id.t; purpose:purpose; covered:string list}

type claim = {
  claim_id : Id.claim Id.t;
  required_level : level;
  required_purpose : purpose;
  required_obligations : string list;
  required_engine : string;
  required_scope : string;
}

type receipt = {
  id : Id.receipt Id.t;
  binding : binding option;
  coverage : coverage;
  engine : string;
  level : level;
  verdict : verdict;
  scope : string;
  postimage_digest : Content_digest.t;
  skipped_inputs : int;
  revoked : bool;
  cleanup_observed : bool;
}

type status =
  | Satisfied
  | Incomplete
  | Blocked
  | Unavailable
  | Stale
  | Contradicted
  | Cancelled
  | Uncertain

type decision = {
  status : status;
  achieved_level : level;
  reasons : string list;
  supporting_receipts : Id.receipt Id.t list;
}

val purpose_name : purpose -> string
val purpose_of_string : string -> purpose option
val claim_of_receipt : receipt -> claim option
val complete_selection : receipt -> string option
val level_rank : level -> int
val level_to_string : level -> string
val status_to_string : status -> string

val reduce :
  required_level:level ->
  current_postimage_digest:Content_digest.t ->
  receipts:receipt list ->
  decision

(** Only host-authenticated receipts for the declared engine and scope
    may support a claim. A matching revoked ID invalidates its older rows. *)
val reduce_claim :
  claim:claim ->
  current_postimage_digest:Content_digest.t ->
  receipts:receipt list ->
  decision

(** Recompute scope equality and the verdict from independently bound
    receipts. The caller first marks any observed source drift as revoked.
    A missing candidate is distinct from a completed or cancelled one. *)
val compare_receipts : baseline:receipt -> candidate:receipt option -> bool * comparison_verdict
