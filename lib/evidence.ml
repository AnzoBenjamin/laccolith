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

let purpose_name = function
  | Build -> "build" | Test -> "test" | Compile -> "compile" | Lint -> "lint"
  | Format -> "format" | Review -> "review" | Command_observation -> "command_observation"

let purpose_of_string name =
  List.find_opt (fun p -> purpose_name p=name)
    [Build;Test;Compile;Lint;Format;Review;Command_observation]

let claim_of_receipt r = Option.map (fun b ->
  {claim_id=b.claim; required_level=r.level; required_purpose=b.purpose;
   required_engine=r.engine; required_scope=r.scope; required_obligations=b.covered}) r.binding

let complete_selection r = match r.coverage with
  | Complete {selected;executed;passed;selection} when selected>0 && executed=selected &&
      passed>=0 && passed<=executed && String.trim selection<>"" &&
      (match r.verdict with Passed -> passed=executed | Failed -> passed<executed | _ -> false) ->
      Some selection
  | _ -> None

(* Review and validation are independent. Only exact-purpose evidence with
   the requested strength may discharge an obligation. *)
let admissible ~required actual = match required,actual with
  | Unverified,_ | Observed,(Observed|Validated|Reviewed|Verified)
  | Validated,(Validated|Verified) | Reviewed,Reviewed | Verified,Verified -> true
  | _ -> false

let identified r =
  String.trim (Id.to_string r.id)<>"" && String.trim r.engine<>"" && String.trim r.scope<>""

let supports r = match r.binding with
  | None -> false
  | Some b -> String.trim (Id.to_string b.claim)<>"" && b.covered<>[] &&
      List.for_all (fun item -> String.trim item<>"") b.covered &&
      match b.purpose with
      | Test -> Option.is_some (complete_selection r) && r.level<>Reviewed
      | Review -> r.level=Reviewed || r.level=Observed
      | Command_observation -> r.level=Observed
      | Build | Compile | Lint | Format -> r.level<>Reviewed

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

(* Retrying the same row is idempotent. An ID with two different active
   bodies cannot unambiguously link a claim to its supporting evidence. *)
let conflicting_ids receipts =
  let seen = Hashtbl.create 8 in
  List.exists (fun r ->
    let id = Id.to_string r.id in
    match Hashtbl.find_opt seen id with
    | None -> Hashtbl.add seen id r; false
    | Some prior -> prior<>r) receipts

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
    else if conflicting_ids active then
      {status=Incomplete; achieved_level=Unverified; supporting_receipts=[];
       reasons=["conflicting_receipt_identity"]}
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
        else if not (List.for_all identified fresh) then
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
                && supports r && admissible ~required:required_level r.level)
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
  (* Select identities first. Keep every row for each selected ID so that a
     revocation or a conflicting body with a different binding cannot vanish
     during purpose filtering. Unrelated IDs remain independent. *)
  let relevant = List.fold_left (fun ids r ->
    match r.binding with
    | Some b when r.engine=claim.required_engine && r.scope=claim.required_scope &&
        Id.equal b.claim claim.claim_id && b.purpose=claim.required_purpose &&
        List.exists (fun item -> List.mem item claim.required_obligations) b.covered ->
        Receipt_ids.add (Id.to_string r.id) ids
    | _ -> ids) Receipt_ids.empty receipts in
  let matching = List.filter (fun r -> Receipt_ids.mem (Id.to_string r.id) relevant) receipts in
  let decision = reduce ~required_level:claim.required_level ~current_postimage_digest ~receipts:matching in
  if decision.status<>Satisfied || claim.required_level=Unverified then decision else
  let covered = List.concat_map (fun r ->
    if List.exists (Id.equal r.id) decision.supporting_receipts && r.verdict=Passed &&
       Content_digest.equal r.postimage_digest current_postimage_digest && supports r &&
       admissible ~required:claim.required_level r.level then
      Option.fold ~none:[] ~some:(fun b -> b.covered) r.binding
    else []) matching in
  let missing = List.filter (fun item -> not (List.mem item covered)) claim.required_obligations in
  if missing=[] && claim.required_obligations<>[] then decision
  else {decision with status=Incomplete; achieved_level=Observed; reasons=["missing_obligations"]}

let compare_receipts ~baseline ~candidate : bool * comparison_verdict =
  let status r = match claim_of_receipt r with
    | None -> Incomplete
    | Some claim -> (reduce_claim ~claim ~current_postimage_digest:r.postimage_digest ~receipts:[r]).status in
  match candidate with
  | None -> false,(if baseline.verdict=Cancelled then Cancelled else Inconclusive "candidate_not_run")
  | Some candidate ->
      let obligations r = Option.map (fun b -> b.purpose,List.sort_uniq String.compare b.covered) r.binding in
      let same_scope = baseline.scope=candidate.scope && baseline.engine=candidate.engine &&
        baseline.level=candidate.level && baseline.level<>Unverified &&
        identified baseline && identified candidate &&
        not (Id.equal baseline.id candidate.id || baseline.revoked || candidate.revoked) &&
        baseline.skipped_inputs=0 && candidate.skipped_inputs=0 &&
        Option.is_some baseline.binding && obligations baseline=obligations candidate in
      let testing = Option.fold ~none:false ~some:(fun b -> b.purpose=Test) baseline.binding in
      let cases r = match r.coverage,complete_selection r with
        | Complete {selected;_},Some selection -> Some (selected,selection)
        | _ -> None in
      let unsupported r = (r.verdict=Passed || r.verdict=Failed) && not (supports r) in
      let verdict : comparison_verdict =
        if not (baseline.cleanup_observed && candidate.cleanup_observed) then Inconclusive "cleanup_unconfirmed"
        else if baseline.verdict=Cancelled || candidate.verdict=Cancelled then Cancelled
        else if not same_scope then Inconclusive "scope_mismatch"
        else if testing && (cases baseline=None || cases baseline<>cases candidate) then Inconclusive "test_coverage"
        else if unsupported baseline || unsupported candidate then Inconclusive "unsupported_receipt"
        else match status baseline, status candidate with
          | Satisfied,Satisfied -> Preserved_pass
          | Blocked,Satisfied -> Improved
          | Satisfied,Blocked -> Regressed
          | Blocked,Blocked -> Both_failing
          | _,Unavailable -> Inconclusive "candidate_unavailable"
          | Unavailable,_ -> Inconclusive "baseline_unavailable"
          | _,Uncertain | Uncertain,_ -> Inconclusive "uncertain_run"
          | b,c -> Inconclusive (Printf.sprintf "base=%s cand=%s" (status_to_string b) (status_to_string c)) in
      same_scope,verdict
