open Types
open State_machine

type redactor = string -> string

(* The wire format uses ASCII tags, canonical decimal numbers, and hex for
   free text. A final delimiter makes even single-byte truncation detectable.
   Tool lists carry an explicit count. Do not serialize closures or leases. *)
exception Malformed

let text redact value =
  let value = redact value in
  let alphabet = "0123456789abcdef" in
  String.init (2 * String.length value) (fun i ->
      let byte = Char.code value.[i / 2] in
      alphabet.[if i mod 2 = 0 then byte lsr 4 else byte land 15])

let unhex field =
  let digit = function
    | '0' .. '9' as c -> Char.code c - Char.code '0'
    | 'a' .. 'f' as c -> Char.code c - Char.code 'a' + 10
    | _ -> raise Malformed
  in
  if String.length field mod 2 <> 0 then raise Malformed;
  String.init (String.length field / 2) (fun i ->
      Char.chr ((digit field.[2 * i] lsl 4) lor digit field.[2 * i + 1]))

let frame kind fields = String.concat "|" ("lc1" :: kind :: fields) ^ "|"

let decode kind parse input =
  let cursor = ref 0 in
  let next () =
    match String.index_from_opt input !cursor '|' with
    | None -> raise Malformed
    | Some stop ->
        let field = String.sub input !cursor (stop - !cursor) in
        cursor := stop + 1;
        field
  in
  try
    if next () <> "lc1" then Error "unsupported journal version"
    else if next () <> kind then Error "unexpected journal record kind"
    else
      let value = parse next in
      if !cursor = String.length input then Ok value
      else Error "trailing journal fields"
  with Malformed -> Error "malformed journal record"

let number next =
  let value = next () in
  match int_of_string_opt value with
  | Some n when n >= 0 && string_of_int n = value -> n
  | _ -> raise Malformed

let boolean next =
  match next () with
  | "true" -> true
  | "false" -> false
  | _ -> raise Malformed

let string next = unhex (next ())
let call next = Id.call (string next)

let option redact = function
  | None -> [ "none" ]
  | Some s -> [ "some"; text redact s ]

let read_option next =
  match next () with
  | "none" -> None
  | "some" -> Some (string next)
  | _ -> raise Malformed

let request_fields redact { call_id; name; risk; summary } =
  let tag =
    match risk with
    | Read_only -> "read"
    | Write_workspace -> "write"
    | Process_exec -> "exec"
  in
  [ tag; text redact (Id.to_string call_id); text redact name; text redact summary ]

let read_request next =
  let risk =
    match next () with
    | "read" -> Read_only
    | "write" -> Write_workspace
    | "exec" -> Process_exec
    | _ -> raise Malformed
  in
  let call_id = call next in
  let name = string next in
  let summary = string next in
  { call_id; name; risk; summary }

let requests redact batch =
  string_of_int (List.length batch) :: List.concat_map (request_fields redact) batch

let read_requests next =
  let rec loop left rev =
    if left = 0 then List.rev rev
    else loop (left - 1) (read_request next :: rev)
  in
  loop (number next) []

let encode_event ?(redact = Fun.id) event =
  let id call_id = text redact (Id.to_string call_id) in
  frame "event"
    (match event with
    | User_prompt s -> [ "prompt"; text redact s ]
    | Model_text_completed s -> [ "answer"; text redact s ]
    | Model_tool_batch batch -> "batch" :: requests redact batch
    | Tool_completed { call_id; outcome } ->
        "result" :: id call_id ::
        (match outcome with
        | Tool_ok s -> [ "ok"; text redact s ]
        | Tool_error s -> [ "error"; text redact s ]
        | Tool_denied { feedback } -> "denied" :: option redact feedback
        | Tool_uncertain s -> [ "uncertain"; text redact s ])
    | Approval_granted { call_id } -> [ "grant"; id call_id ]
    | Approval_denied { call_id; feedback } ->
        "deny" :: id call_id :: option redact feedback
    | Cancel_requested -> [ "cancel" ]
    | Turn_stopped reason -> [ "stopped"; (match reason with
        | Cancelled -> "cancelled" | Runtime_error -> "error"
        | Approval_required -> "approval_required") ])

let decode_event =
  decode "event" (fun next ->
      match next () with
      | "prompt" -> User_prompt (string next)
      | "answer" -> Model_text_completed (string next)
      | "batch" -> Model_tool_batch (read_requests next)
      | "result" ->
          let call_id = call next in
          let outcome =
            match next () with
            | "ok" -> Tool_ok (string next)
            | "error" -> Tool_error (string next)
            | "denied" -> Tool_denied { feedback = read_option next }
            | "uncertain" -> Tool_uncertain (string next)
            | _ -> raise Malformed
          in
          Tool_completed { call_id; outcome }
      | "grant" -> Approval_granted { call_id = call next }
      | "deny" ->
          let call_id = call next in
          Approval_denied { call_id; feedback = read_option next }
      | "cancel" -> Cancel_requested
      | "stopped" -> Turn_stopped (match next () with
          | "cancelled" -> Cancelled | "error" -> Runtime_error
          | "approval_required" -> Approval_required | _ -> raise Malformed)
      | _ -> raise Malformed)

let encode_command ?(redact = Fun.id) command =
  frame "command"
    (match command with
    | Dispatch_model { turn; step; note } ->
        [ "dispatch"; string_of_int turn; string_of_int step; text redact note ]
    | Execute_tool request -> "execute" :: request_fields redact request
    | Prompt_approval batch -> "approve" :: requests redact batch
    | Record_uncertain { call_id; reason } ->
        [ "uncertain"; text redact (Id.to_string call_id); text redact reason ]
    | Emit_final_response s -> [ "finish"; text redact s ])

let decode_command =
  decode "command" (fun next ->
      match next () with
      | "dispatch" ->
          let turn = number next in
          let step = number next in
          Dispatch_model { turn; step; note = string next }
      | "execute" -> Execute_tool (read_request next)
      | "approve" -> Prompt_approval (read_requests next)
      | "uncertain" ->
          let call_id = call next in
          Record_uncertain { call_id; reason = string next }
      | "finish" -> Emit_final_response (string next)
      | _ -> raise Malformed)

let encode_receipt ?(redact = Fun.id) (r : Evidence.receipt) =
  let verdict =
    match r.verdict with
    | Passed -> "passed"
    | Failed -> "failed"
    | Skipped -> "skipped"
    | Unavailable -> "unavailable"
    | Cancelled -> "cancelled"
    | Uncertain -> "uncertain"
  in
  let strings items = string_of_int (List.length items) :: List.map (text redact) items in
  let coverage = match r.coverage with
    | Not_applicable -> ["na"] | Unknown -> ["unknown"] | Empty -> ["empty"]
    | Partial reasons -> "partial" :: strings reasons
    | Coverage_unavailable reason -> ["unavailable";text redact reason]
    | Complete {selected;executed;passed;selection} ->
        ["complete";string_of_int selected;string_of_int executed;string_of_int passed;text redact selection] in
  let binding = match r.binding with
    | None -> []
    | Some b -> text redact (Id.to_string b.claim) :: Evidence.purpose_name b.purpose :: (strings b.covered @ coverage) in
  frame (if r.binding=None then "receipt" else "receipt.v2")
    ([ text redact (Id.to_string r.id); text redact r.engine;
      Evidence.level_to_string r.level; verdict; text redact r.scope;
      Content_digest.to_hex r.postimage_digest; string_of_int r.skipped_inputs;
      string_of_bool r.revoked ] @ binding @ [string_of_bool r.cleanup_observed])

let decode_receipt input =
  let legacy = String.starts_with ~prefix:"lc1|receipt|" input in
  decode (if legacy then "receipt" else "receipt.v2") (fun next ->
      let id = Id.receipt (string next) in
      let engine = string next in
      let level : Evidence.level =
        match next () with
        | "unverified" -> Unverified
        | "observed" -> Observed
        | "validated" -> Validated
        | "reviewed" -> Reviewed
        | "verified" -> Verified
        | _ -> raise Malformed
      in
      let verdict : Evidence.verdict =
        match next () with
        | "passed" -> Passed
        | "failed" -> Failed
        | "skipped" -> Skipped
        | "unavailable" -> Unavailable
        | "cancelled" -> Cancelled
        | "uncertain" -> Uncertain
        | _ -> raise Malformed
      in
      let scope = string next in
      let postimage_digest =
        match Content_digest.of_hex (next ()) with
        | Ok d -> d
        | Error _ -> raise Malformed
      in
      let skipped_inputs = number next in
      let revoked = boolean next in
      let strings () =
        let n = number next in
        if n>4096 then raise Malformed;
        List.init n (fun _ -> string next) in
      let binding,coverage = if legacy then None,Evidence.Not_applicable else
        let claim = Id.claim (string next) in
        let purpose = match Evidence.purpose_of_string (next ()) with
          | None -> raise Malformed | Some p -> p in
        let covered = strings () in
        let coverage : Evidence.coverage = match next () with
          | "na" -> Not_applicable | "unknown" -> Unknown | "empty" -> Empty
          | "unavailable" -> Coverage_unavailable (string next)
          | "partial" -> Partial (strings ())
          | "complete" ->
              let selected = number next in
              let executed = number next in
              let passed = number next in
              let selection = string next in
              Complete {selected;executed;passed;selection}
          | _ -> raise Malformed in
        Some Evidence.{claim;purpose;covered},coverage in
      let cleanup_observed = boolean next in
      { Evidence.id; binding; coverage; engine; level; verdict; scope; postimage_digest;
        skipped_inputs; revoked; cleanup_observed }) input
