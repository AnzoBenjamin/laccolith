open Types

type level =
  | Unverified
  | Observed
  | Validated
  | Reviewed
  | Verified

type verdict =
  | Passed
  | Failed
  | Skipped
  | Unavailable
  | Uncertain

type receipt = {
  id : Id.receipt Id.t;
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
  | Uncertain

type decision = {
  status : status;
  achieved_level : level;
  reasons : string list;
  supporting_receipts : Id.receipt Id.t list;
}

val level_rank : level -> int
val level_to_string : level -> string
val status_to_string : status -> string

val reduce :
  required_level:level ->
  current_postimage_digest:Content_digest.t ->
  receipts:receipt list ->
  decision
