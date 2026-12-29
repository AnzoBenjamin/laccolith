open Laccolith_core
open Laccolith_core.Types
module Store = Laccolith_store
module Json = Yojson.Basic

let digest s = Content_digest.(to_hex (of_string s))
let receipt_row r = Journal_codec.encode_receipt ~redact:Store.redact_secrets r
let purpose (r:Evidence.receipt) =
  Option.fold ~none:"unbound" ~some:(fun (b:Evidence.binding) -> Evidence.purpose_name b.purpose) r.binding

let capture_json (r:Laccolith_verify.run_result) = match r.capture with
  | None -> `Null
  | Some loss -> `Assoc ["stdout_omitted",`Int loss.stdout_omitted;
      "stderr_omitted",`Int loss.stderr_omitted; "capture_error",`Bool loss.capture_error]

let streams (r:Laccolith_verify.run_result) = match r.capture with
  | None -> Disclosure.text r.stdout,Disclosure.text r.stderr
  | Some loss -> Disclosure.capture ~omitted:loss.stdout_omitted r.stdout,
                 Disclosure.capture ~omitted:loss.stderr_omitted r.stderr

let rows ~source ~admission (result : Laccolith_verify.run_result) artifacts =
  let stdout,stderr = match artifacts with
    | [out;err] -> `String (Content_digest.to_hex out), `String (Content_digest.to_hex err)
    | _ -> invalid_arg "verification streams" in
  let receipt = receipt_row result.receipt in
  (* Do not log a second, unbound copy of the argv, environment or checker.
     If exact scope data can't be retained safely, replay is incomplete. *)
  let scope = if String.is_valid_utf_8 result.replay && Store.redact_secrets result.replay = result.replay
    then Json.from_string result.replay else `Null in
  let metadata = `Assoc [
    "receipt", `String (Id.to_string result.receipt.id);
    "source", `String (Disclosure_policy.text source);
    "scope_evidence", scope;
    "truncated", `Bool result.truncated;
    "capture", capture_json result;
    "admission", `String admission;
    "stdout_redacted_cas", stdout;
    "stderr_redacted_cas", stderr;
    "launch", `String (Option.fold ~none:"not_started" ~some:Laccolith_sys.Proc.launch_name result.launch);
    "exit_code", `Int result.exit_code;
    "timed_out", `Bool result.timed_out;
    "decision", `String (Evidence.status_to_string result.decision.status)
  ] in
  let payload = Json.to_string metadata in
  [
    "verification_receipt.v2", receipt;
    "verification_execution.v1", payload;
    "verification_bundle.v1", digest (receipt ^ "\000" ^ payload)
  ]

(* Recompute the recorded claim against the recorded tree, never against a
   new checkout. This is consistency checking, not a signature or a fresh pass. *)
let validate store (a:Verification_record.admission) (r:Evidence.receipt) payload =
  let open Json.Util in
  let obj = Json.from_string payload in
  let get key = member key obj in
  let artifact k = match Content_digest.of_hex (get k |> to_string) with
    | Error _ -> false
    | Ok digest -> Option.is_some (Store.get_cas store ~digest) in
  let code = get "exit_code" |> to_int and timed_out = get "timed_out" |> to_bool in
  let launch = get "launch" |> to_string in
  let capture_valid = match get "capture" with
    | `Null -> launch="not_started" || not (List.mem_assoc "capture" (to_assoc obj))
    | info ->
        let out=member "stdout_omitted" info |> to_int and err=member "stderr_omitted" info |> to_int in
        let failed=member "capture_error" info |> to_bool in
        Option.is_some (Laccolith_sys.Proc.launch_of_name launch) && out>=0 && err>=0 &&
        (get "truncated" |> to_bool || (out=0 && err=0 && not failed)) in
  let scope = get "scope_evidence" |> member "scope_inputs" in
  let intent_matches =
    get "admission"=`String (Verification_record.fingerprint a) &&
    a.id=Id.to_string r.id && a.postimage=Content_digest.to_hex r.postimage_digest &&
    a.argv=digest (Json.to_string (member "requested_argv" scope)) &&
    member "implementation_paths" scope=Verification_record.strings a.paths &&
    member "timeout_ms" scope=`Int a.timeout_ms &&
    (member "sandbox" scope<>`Null)=a.sandbox in
  let consistent = match r.verdict with
    | Passed -> launch="executed" && code=0 && not timed_out
    | Failed -> launch="executed" && code<>0 && not timed_out
    | Uncertain -> timed_out || not r.cleanup_observed
    | Skipped -> code=125
    | Unavailable -> List.mem launch ["not_started";"missing";"setup_failed";"exec_failed";"unknown"]
                     && not timed_out && r.cleanup_observed
    (* Pre-execution cancellation uses shell status 130. Supervised
       cancellation returns the native interrupted-process sentinel. *)
    | Cancelled -> (code=130 || code=(-1)) && not timed_out && r.cleanup_observed in
  let claim = match Evidence.claim_of_receipt r with Some c -> c | None -> raise Exit in
  let decision = Evidence.reduce_claim ~claim
    ~current_postimage_digest:r.postimage_digest ~receipts:[r] in
  let status = if r.revoked then (if timed_out || not r.cleanup_observed then "uncertain" else "stale")
    else Evidence.status_to_string decision.status in
  if intent_matches && consistent && capture_valid && get "receipt" = `String (Id.to_string r.id) && get "decision" = `String status
     && Laccolith_verify.replay_matches r (Json.to_string (get "scope_evidence"))
     && artifact "stdout_redacted_cas" && artifact "stderr_redacted_cas"
  then Some status else None

(* The comparison may revoke an earlier side if its tree changed while the
   other checker was running. Preserve both original receipts. Bind the final
   eligibility decision to the exact pair, their order and the recheck. *)
let comparison_row ~(baseline:Evidence.receipt) ~candidate =
  let id (r:Evidence.receipt) = Id.to_string r.id in
  let candidate_field fn = Option.fold ~none:`Null ~some:fn candidate in
  let same_scope, verdict = Evidence.compare_receipts ~baseline ~candidate in
  let fields = ["comparison_id",`String (id baseline); "baseline",`String (id baseline);
    "candidate",candidate_field (fun r -> `String (id r));
    "baseline_revoked",`Bool baseline.revoked;
    "candidate_revoked",candidate_field (fun r -> `Bool r.revoked);
    "same_scope",`Bool same_scope;
    "verdict",`String (Laccolith_verify.comparison_verdict_to_string verdict)] in
  let proof = digest (String.concat "\000" (Json.to_string (`Assoc fields) ::
    List.map receipt_row (baseline::Option.to_list candidate))) in
  "verification_comparison.v1",Json.to_string (`Assoc (("digest",`String proof)::fields))

type verified = {
  first:int; last:int; admission:Verification_record.admission; receipt:Evidence.receipt;
}
type report = {evidence:Json.t list; comparisons:Json.t list; replayable:string list -> bool}

module V = Verification_record
module Keys = Set.Make(String)
let unique table key = match Hashtbl.find_all table key with [item] -> Some item | _ -> None

let check_pair attempts groups key (row:Store.journal_entry) =
  let open Json.Util in
  let fields = Json.from_string row.payload in
  let identifiers = Hashtbl.find_all groups key |> List.rev in
  let side name id =
    let r = match unique attempts id with Some (Some r) -> r | _ -> raise Exit in
    if r.admission.side<>name || r.admission.comparison<>Some key || row.seq<=r.last then raise Exit;
    let revoked = member (V.side_name name ^ "_revoked") fields |> to_bool in
    if r.receipt.revoked && not revoked then raise Exit;
    {r with receipt={r.receipt with revoked}} in
  let baseline = side Baseline key in
  let b = baseline.admission in
  let stopped = baseline.receipt.verdict=Cancelled || not baseline.receipt.cleanup_observed in
  let candidate = match identifiers with
    | [id] when id=key && stopped -> None
    | [id;other] when id=key && not stopped && other<>id ->
        let result = side Candidate other in
        let c = result.admission in
        if baseline.last>=result.first || b.session<>c.session || b.workspace<>c.workspace ||
           b.paths<>c.paths || b.argv<>c.argv || b.timeout_ms<>c.timeout_ms || b.sandbox<>c.sandbox then raise Exit;
        Some result.receipt
    | _ -> raise Exit in
  if comparison_row ~baseline:baseline.receipt ~candidate <> (row.kind,row.payload) then raise Exit;
  fields,baseline.receipt::Option.to_list candidate

let report store entries =
  let transitions = Hashtbl.create 4 and attempts = Hashtbl.create 4 in
  let groups = Hashtbl.create 4 and comparisons = Hashtbl.create 4 in
  let keys = ref Keys.empty in
  let group id = keys := Keys.add id !keys in
  let record (row:Store.journal_entry) =
    try match V.decode (row.kind,row.payload) with
      | Admitted a ->
          Hashtbl.add transitions a.id (row.seq,`Start a);
          Option.iter (fun id -> group id; Hashtbl.add groups id a.id) a.comparison
      | Settled (id,token,cleanup) -> Hashtbl.add transitions id (row.seq,`End (token,cleanup))
      | Acknowledged _ -> ()
    with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> () in
  List.iter (fun (row:Store.journal_entry) -> match row.kind with
    | "verification_admitted.v1" | "verification_settled.v1" -> record row
    | kind when String.starts_with ~prefix:"verification_comparison." kind ->
        let id = Option.value ~default:"unmatched" (Laccolith_host.Tool_dispatch.extract_json_string
          "comparison_id" row.payload) in
        group id; Hashtbl.add comparisons id row
    | _ -> ()) entries;
  let statuses = Hashtbl.create 4 in
  let rec loop acc = function
    | [] -> List.rev acc
    | (e:Store.journal_entry)::tail when e.kind="verification_receipt.v2" || e.kind="verification_receipt.v1" ->
        let receipt = Journal_codec.decode_receipt e.payload |> Result.get_ok in
        let id = Id.to_string receipt.id in
        let verified,rest = match tail with
          | execution::bundle::rest when execution.kind="verification_execution.v1" &&
              bundle.kind="verification_bundle.v1" ->
              let result = match Hashtbl.find_all transitions id,rest with
                | [(last,`End (token,cleanup));(first,`Start admission)],settlement::_
                    when first<e.seq && last=settlement.seq && token=V.fingerprint admission &&
                         cleanup=receipt.cleanup_observed && e.kind="verification_receipt.v2" &&
                         admission.session=V.hash e.session_id &&
                         digest (e.payload ^ "\000" ^ execution.payload)=bundle.payload ->
                    (try Option.map (fun status ->
                       Hashtbl.replace statuses id status; {first;last;admission;receipt})
                       (validate store admission receipt execution.payload)
                     with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> None)
                | _ -> None in
              result,rest
          | orphan::rest when orphan.kind="verification_bundle.v1" ||
                              orphan.kind="verification_execution.v1" -> None,rest
          | _ -> None,tail in
        Hashtbl.add attempts id verified;
        loop (id::acc) rest
    | e::rest when e.kind="verification_execution.v1" || e.kind="verification_bundle.v1" ->
        loop ("unmatched"::acc) rest
    | _::rest -> loop acc rest in
  let receipts = loop [] entries in
  let valid_groups = Hashtbl.create 4 in
  let comparisons = Keys.elements !keys |> List.map (fun key ->
    let result = try Option.map (check_pair attempts groups key) (unique comparisons key)
      with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> None in
    match result with
    | None -> `Assoc ["comparison_id",`String key; "replay",`String "incomplete"; "verdict",`Null]
    | Some (fields, sides) ->
        let ids = List.map (fun (r:Evidence.receipt) ->
          let id = Id.to_string r.id in
          if r.revoked && r.cleanup_observed && r.verdict<>Uncertain then Hashtbl.replace statuses id "stale";
          id) sides in
        Hashtbl.add valid_groups ids ();
        `Assoc (("replay",`String "consistent")::("purpose",`String (purpose (List.hd sides)))::Json.Util.to_assoc fields)) in
  let evidence = List.map (fun id ->
    let status = match unique attempts id with
      | Some (Some side) ->
          if side.admission.side=Single then Hashtbl.add valid_groups [id] ();
          Some (Hashtbl.find statuses id)
      | _ -> None in
    `Assoc ["receipt",`String id; "replay",`String (if Option.is_some status then "consistent" else "incomplete");
      "recorded_status",Option.fold ~none:`Null ~some:(fun s -> `String s) status]) receipts in
  {evidence; comparisons; replayable=Hashtbl.mem valid_groups}
