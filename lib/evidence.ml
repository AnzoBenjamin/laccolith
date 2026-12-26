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
  | Cancelled
  | Uncertain

type claim = {
  claim_id : Id.claim Id.t;
  required_level : level;
  required_engine : string;
  required_scope : string;
}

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
  | Cancelled
  | Uncertain

type decision = {
  status : status;
  achieved_level : level;
  reasons : string list;
  supporting_receipts : Id.receipt Id.t list;
}

let level_rank = function
  | Unverified -> 0
  | Observed -> 1
  | Validated -> 2
  | Reviewed -> 3
  | Verified -> 4

let level_to_string = function
  | Unverified -> "unverified"
  | Observed -> "observed"
  | Validated -> "validated"
  | Reviewed -> "reviewed"
  | Verified -> "verified"

let status_to_string = function
  | Satisfied -> "satisfied"
  | Incomplete -> "incomplete"
  | Blocked -> "blocked"
  | Unavailable -> "unavailable"
  | Stale -> "stale"
  | Contradicted -> "contradicted"
  | Cancelled -> "cancelled"
  | Uncertain -> "uncertain"

module Receipt_ids = Set.Make (String)

let reduce ~required_level ~current_postimage_digest ~receipts =
  if required_level = Unverified then
    {
      status = Satisfied;
      achieved_level = Unverified;
      reasons = [];
      supporting_receipts = [];
    }
  else
    let revoked =
      List.fold_left
        (fun ids r ->
          if r.revoked then Receipt_ids.add (Id.to_string r.id) ids else ids)
        Receipt_ids.empty receipts
    in
    let active =
      List.filter
        (fun r -> not (Receipt_ids.mem (Id.to_string r.id) revoked))
        receipts
    in
    if active = [] then
      {
        status = Incomplete;
        achieved_level = Unverified;
        reasons = [ "no_active_receipts" ];
        supporting_receipts = [];
      }
    else
      let fresh, stale =
        List.partition
          (fun r ->
            Content_digest.equal r.postimage_digest current_postimage_digest)
          active
      in
      if fresh = [] && stale <> [] then
        {
          status = Stale;
          achieved_level = Unverified;
          reasons = [ "all_receipts_stale_against_current_postimage" ];
          supporting_receipts = [];
        }
      else
        let has_uncertain =
          List.exists (fun r -> r.verdict = Uncertain) fresh
        in
        let has_unavailable =
          List.exists (fun r -> r.verdict = Unavailable) fresh
        in
        let has_failed = List.exists (fun r -> r.verdict = Failed) fresh in
        let has_passed = List.exists (fun r -> r.verdict = Passed) fresh in
        let has_skipped =
          List.exists
            (fun r -> r.verdict = Skipped || r.skipped_inputs <> 0)
            fresh
        in
        let has_missing_cleanup =
          List.exists
            (fun r -> r.verdict = Passed && not r.cleanup_observed)
            fresh
        in
        if has_passed && has_failed then
          {
            status = Contradicted;
            achieved_level = Observed;
            reasons = [ "conflicting_passed_and_failed_receipts" ];
            supporting_receipts = [];
          }
        else if has_failed then
          {
            status = Blocked;
            achieved_level = Observed;
            reasons = [ "verification_check_failed" ];
            supporting_receipts = [];
          }
        else if has_uncertain then
          {
            status = Uncertain;
            achieved_level = Observed;
            reasons = [ "unsettled_or_interrupted_check" ];
            supporting_receipts = [];
          }
        else if List.exists (fun r -> r.verdict = Cancelled) fresh then
          {
            status = Cancelled;
            achieved_level = Observed;
            reasons = [ "check_cancelled" ];
            supporting_receipts = [];
          }
        else if has_unavailable then
          {
            status = Unavailable;
            achieved_level = Observed;
            reasons = [ "required_engine_or_capability_unavailable" ];
            supporting_receipts = [];
          }
        else if List.exists (fun r ->
                  String.trim (Id.to_string r.id) = ""
                  || String.trim r.engine = "" || String.trim r.scope = "") fresh then
          {
            status = Incomplete;
            achieved_level = Observed;
            reasons = [ "missing_receipt_identity" ];
            supporting_receipts = [];
          }
        else if has_skipped then
          {
            status = Incomplete;
            achieved_level = Observed;
            reasons = [ "skipped_inputs_block_full_claim" ];
            supporting_receipts = [];
          }
        else if has_missing_cleanup then
          {
            status = Incomplete;
            achieved_level = Observed;
            reasons = [ "missing_process_cleanup_observation" ];
            supporting_receipts = [];
          }
        else
          let eligible =
            List.filter
              (fun r ->
                r.verdict = Passed
                && level_rank r.level >= level_rank required_level)
              fresh
          in
          if eligible = [] then
            {
              status = Incomplete;
              achieved_level = Observed;
              reasons = [ "no_receipt_meets_required_evidence_level" ];
              supporting_receipts = [];
            }
          else
            let max_level =
              List.fold_left
                (fun acc r ->
                  if level_rank r.level > level_rank acc then r.level else acc)
                Unverified eligible
            in
            {
              status = Satisfied;
              achieved_level = max_level;
              reasons = [];
              supporting_receipts =
                List.map (fun r -> r.id) eligible
                |> List.sort_uniq (fun a b ->
                       String.compare (Id.to_string a) (Id.to_string b));
            }

let reduce_claim ~claim ~current_postimage_digest ~receipts =
  let matching =
    List.filter
      (fun r ->
        r.revoked
        || (String.equal r.engine claim.required_engine
            && String.equal r.scope claim.required_scope))
      receipts
  in
  reduce ~required_level:claim.required_level ~current_postimage_digest
    ~receipts:matching
