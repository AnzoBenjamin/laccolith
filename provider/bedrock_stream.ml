(* ConverseStream uses the EventStream member name as :event-type. Text
   starts with a delta, tool calls with an indexed start carrying identity.
   https://docs.aws.amazon.com/bedrock/latest/userguide/conversation-inference.html *)
open Stream_json
open Provider_events

type block =
  | Text
  | Tool of { id : string; name : string; input : string list }

type ending = Success of string | Incomplete

type phase =
  | Await_start
  | Content of int * block option
  | Await_metadata of ending
  | Stopped of ending
  | Invalid

type t = {
  frames : Amazon_eventstream.t;
  bytes : int;
  phase : phase;
  ids : string list;
  usage : usage option;
}

let empty = {frames=Amazon_eventstream.empty; bytes=0; phase=Await_start; ids=[]; usage=None}

let required_count key obj = match count key obj with
  | Some n -> n
  | None -> raise Malformed

let metadata payload =
  let usage = field "usage" payload in
  ignore (required_count "latencyMs" (field "metrics" payload));
  ignore (required_count "totalTokens" usage);
  { input_tokens=Some (required_count "inputTokens" usage);
    output_tokens=Some (required_count "outputTokens" usage);
    cache_read_tokens=count "cacheReadInputTokens" usage;
    cache_write_tokens=count "cacheWriteInputTokens" usage }

let tool_identifier key payload =
  let name = identifier key payload in
  require (String.length name <= 64 && String.for_all (function
    | 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' -> true
    | '.' | ':' -> key = "toolUseId"
    | _ -> false) name);
  name

let step state emit event payload =
  let check index = require (required_count "contentBlockIndex" payload = index) in
  match state.phase, event with
  | Await_start, "messageStart" ->
      require (string "role" payload = "assistant");
      emit (Started {response_id=""; model=""});
      {state with phase=Content (0, None)}
  | Content (index, None), "contentBlockStart" ->
      check index;
      let tool = match field "start" payload with
        | `Assoc ["toolUse", tool] -> tool | _ -> raise Malformed in
      (* Server-side tools must never become client tool requests. *)
      require (field "type" tool = `Null);
      let id = tool_identifier "toolUseId" tool and name = tool_identifier "name" tool in
      require (List.length state.ids < 32 && not (List.mem id state.ids));
      {state with ids=id :: state.ids; phase=Content (index, Some (Tool {id; name; input=[]}))}
  | Content (index, block), "contentBlockDelta" ->
      check index;
      let block = match block, field "delta" payload with
        | (None | Some Text), `Assoc ["text", `String text] ->
            if text <> "" then emit (Text_delta text);
            Text
        | Some (Tool t), `Assoc ["toolUse", `Assoc ["input", `String fragment]] ->
            Tool {t with input=fragment :: t.input}
        | _ -> raise Malformed in
      {state with phase=Content (index, Some block)}
  | Content (index, Some block), "contentBlockStop" ->
      check index;
      (match block with
       | Text -> ()
       | Tool {id; name; input} ->
           let args_delta = String.concat "" (List.rev input) in
           ignore (parse args_delta);
           emit (Tool_call_delta {call_id=id; name=Some name; args_delta}));
      {state with phase=Content (index + 1, None)}
  | Content (_, None), "messageStop" ->
      (* A truncated or filtered generation can still be billable. Consume
         metadata, but never expose its tool batch as a complete answer. *)
      let ending = match string "stopReason" payload with
        | ("end_turn" | "stop_sequence") as reason when state.ids = [] -> Success reason
        | "tool_use" when state.ids <> [] -> Success "tool_use"
        | "max_tokens" | "guardrail_intervened" | "content_filtered"
        | "model_context_window_exceeded" | "malformed_model_output" | "malformed_tool_use" ->
            Incomplete
        | _ -> raise Malformed in
      {state with phase=Await_metadata ending}
  | Await_metadata ending, "metadata" ->
      {state with phase=Stopped ending; usage=Some (metadata payload)}
  | _ -> raise Malformed

exception Remote_error
let feed t chunk =
  if t.phase = Invalid then t, [] else
  let state = ref t and events = ref [] in
  let emit event = events := event :: !events in
  let fail msg =
    emit (Provider_error msg);
    {!state with frames=Amazon_eventstream.empty; phase=Invalid} in
  let next =
    try
      let bytes = t.bytes + String.length chunk in
      require (bytes <= Amazon_eventstream.max_bytes);
      let frames = Amazon_eventstream.feed t.frames chunk (function
        | Exception | Error -> raise Remote_error
        | Event (name, data) -> state := step !state emit name (parse data)) in
      {!state with frames; bytes}
    with
    | Malformed -> fail "invalid Bedrock ConverseStream response"
    | Remote_error -> fail "Bedrock stream error"
  in next, List.rev !events

let finish t =
  match t.phase, t.usage with
  | Invalid, _ -> []
  | Stopped ending, Some usage when not (Amazon_eventstream.partial t.frames) ->
      let terminal = match ending with
        | Success stop_reason -> Completed {stop_reason}
        | Incomplete -> Provider_error "Bedrock generation stopped without a complete answer" in
      [Usage usage; terminal]
  | _ -> [Uncertain_disconnect "incomplete Bedrock ConverseStream response"]
