open Laccolith_core
open Laccolith_core.Types
module Store = Laccolith_store
module Json = Yojson.Basic

let digest s = Content_digest.(to_hex (of_string s))
let receipt_row r = Journal_codec.encode_receipt ~redact:Store.redact_secrets r
let rows store ~source (result : Laccolith_verify.run_result) =
  let artifact bytes =
    let content = Disclosure_policy.text bytes in
    `String (Content_digest.to_hex (Store.put_cas store ~content)) in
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
    "stdout_redacted_cas", artifact result.stdout;
    "stderr_redacted_cas", artifact result.stderr;
    "exit_code", `Int result.exit_code;
    "timed_out", `Bool result.timed_out;
    "decision", `String (Evidence.status_to_string result.decision.status)
  ] in
  let payload = Json.to_string metadata in
  [
    "verification_receipt.v1", receipt;
    "verification_execution.v1", payload;
    "verification_bundle.v1", digest (receipt ^ "\000" ^ payload)
  ]

let standalone ~db_path ~source (result : Laccolith_verify.run_result) =
  let store = Store.open_store ~db_path in
  Fun.protect ~finally:(fun () -> Store.close_store store) (fun () ->
    let session_id = Id.to_string result.receipt.id in
    Store.create_session store ~session_id ~workspace_root:(Sys.getcwd ());
    Store.append_events store ~session_id (rows store ~source result))

(* Recompute the recorded claim against the recorded tree, never against a
   new checkout. This is consistency checking, not a signature or a fresh pass. *)
let validate store (r:Evidence.receipt) payload =
  let open Json.Util in
  let obj = Json.from_string payload in
  let get key = member key obj in
  let artifact k = match Content_digest.of_hex (get k |> to_string) with
    | Error _ -> false
    | Ok digest -> Option.is_some (Store.get_cas store ~digest) in
  let code = get "exit_code" |> to_int and timed_out = get "timed_out" |> to_bool in
  let consistent = match r.verdict with
    | Passed -> code=0 && not timed_out
    | Failed -> code<>0 && not timed_out
    | Uncertain -> timed_out || not r.cleanup_observed
    | Skipped -> code=125
    | Unavailable -> code=126 || code=127
    (* Pre-execution cancellation uses shell status 130. Supervised
       cancellation returns the native interrupted-process sentinel. *)
    | Cancelled -> (code=130 || code=(-1)) && not timed_out && r.cleanup_observed in
  let decision = Evidence.reduce_claim ~claim:{claim_id=Id.claim "offline";
    required_level=r.level; required_engine=r.engine; required_scope=r.scope}
    ~current_postimage_digest:r.postimage_digest ~receipts:[r] in
  let status = if r.revoked then (if timed_out || not r.cleanup_observed then "uncertain" else "stale")
    else Evidence.status_to_string decision.status in
  if consistent && get "receipt" = `String (Id.to_string r.id) && get "decision" = `String status
     && Laccolith_verify.replay_matches r (Json.to_string (get "scope_evidence"))
     && artifact "stdout_redacted_cas" && artifact "stderr_redacted_cas"
  then Some status else None

let summaries store entries =
  let seen = Hashtbl.create 4 in
  let summary id status = `Assoc ["receipt",`String id;
    "replay", `String (if Option.is_some status then "consistent" else "incomplete");
    "recorded_status", (match status with Some s -> `String s | None -> `Null)] in
  let rec loop acc = function
    | [] -> List.rev acc
    | (e:Store.journal_entry)::tail when e.kind="verification_receipt.v1" ->
        let receipt = Journal_codec.decode_receipt e.payload |> Result.get_ok in
        let id = Id.to_string receipt.id in
        let status,rest = match tail with
          | execution::bundle::rest when execution.kind="verification_execution.v1" &&
              bundle.kind="verification_bundle.v1" ->
              let result = if Hashtbl.mem seen id ||
                  digest (e.payload ^ "\000" ^ execution.payload) <> bundle.payload then None
                else try validate store receipt execution.payload
                     with Yojson.Json_error _ | Json.Util.Type_error _ -> None in
              result,rest
          | orphan::rest when orphan.kind="verification_bundle.v1" ||
                              orphan.kind="verification_execution.v1" -> None,rest
          | _ -> None,tail in
        Hashtbl.replace seen id ();
        loop (summary id status::acc) rest
    | e::rest when e.kind="verification_execution.v1" || e.kind="verification_bundle.v1" ->
        loop (summary "unmatched" None::acc) rest
    | _::rest -> loop acc rest in
  loop [] entries
