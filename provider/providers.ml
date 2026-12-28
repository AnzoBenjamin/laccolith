open Stream_json

type dialect =
  | Openai_responses
  | Openai_chat_completions
  | Anthropic_messages
  | Google_gemini
  | Vertex_gemini
  | Lmstudio_native
  | Bedrock_converse
  | Supervised_cli

include Provider_events

type assembled_tool_call = {
  call_id : string;
  name : string;
  arguments_json : string;
}

let unknown = {input_tokens=None; output_tokens=None; cache_read_tokens=None; cache_write_tokens=None}

(* Provider usage frames are cumulative snapshots, not increments. Keep
   counters from previous frames when only e.g. output_tokens is updated. *)
let merge_usage dialect prior u =
  if u = `Null then prior else
  let previous = Option.value ~default:unknown prior in
  let prefer newer older = if Option.is_some newer then newer else older in
  let cached details = match field details u with
    | `Null -> count "cached_tokens" u
    | obj -> prefer (count "cached_tokens" obj) (count "cached_tokens" u) in
  let input, output, read, write = match dialect with
    | Openai_responses -> "input_tokens", "output_tokens", cached "input_tokens_details", None
    | Openai_chat_completions -> "prompt_tokens", "completion_tokens", cached "prompt_tokens_details", None
    | Anthropic_messages -> "input_tokens", "output_tokens", count "cache_read_input_tokens" u,
        count "cache_creation_input_tokens" u
    | Google_gemini | Vertex_gemini -> "promptTokenCount", "candidatesTokenCount", count "cachedContentTokenCount" u, None
    | Lmstudio_native | Bedrock_converse | Supervised_cli ->
        "prompt_tokens", "completion_tokens", cached "prompt_tokens_details", None
  in
  Some {
    input_tokens=prefer (count input u) previous.input_tokens;
    output_tokens=prefer (count output u) previous.output_tokens;
    cache_read_tokens=prefer read previous.cache_read_tokens;
    cache_write_tokens=prefer write previous.cache_write_tokens;
  }

type response_item = {
  item_id : string;
  output_index : int option;
  kind : string;
  call_id : string;
  name : string;
  chunks : string list;
  final_arguments : string option;
  closed : bool;
}

type block = Text | Tool of { id : string; initial : Yojson.Basic.t; has_delta : bool }
type chat_call = { id : string; fn : string; fragments : string list }

type protocol =
  | Responses of string option * response_item list
  | Messages of { started : bool; index : int; block : block option; reason : string option }
  | Chat of (int * chat_call) list * string option
  | Gemini
  | Lmstudio of { response_id : string option; started : bool }

type terminal = Pending | Complete | Complete_with_done | Complete_with_trailer | Invalid

type sse_decoder = {
  dialect : dialect;
  sse : Sse_parser.t;
  terminal : terminal;
  protocol : protocol;
  ids : string list;
  usage : usage option;
}

type decoder = Sse of sse_decoder | Bedrock of Bedrock_stream.t

let create_decoder dialect =
  let sse protocol =
    Sse {dialect; sse=Sse_parser.create (); terminal=Pending; protocol; ids=[]; usage=None} in
  match dialect with
  | Openai_responses -> sse (Responses (None, []))
  | Anthropic_messages -> sse (Messages {started=false; index=0; block=None; reason=None})
  | Openai_chat_completions -> sse (Chat ([], None))
  | Google_gemini | Vertex_gemini -> sse Gemini
  | Lmstudio_native -> sse (Lmstudio {response_id=None; started=false})
  | Bedrock_converse -> Bedrock Bedrock_stream.empty
  | Supervised_cli -> invalid_arg "supervised bridges use the process transport"

let decoder_usage = function Sse d -> d.usage | Bedrock d -> d.usage

let validate_item (r : response_item) item =
  require (string "id" item = r.item_id && string "type" item = r.kind);
  require (List.mem (str "status" item) [""; "completed"]);
  if r.kind = "function_call" then (
    require (string "call_id" item = r.call_id && string "name" item = r.name);
    require (r.final_arguments = Some (string "arguments" item)))

(* Never display arbitrary error text, which may echo credentials or prompts. *)
let error_reason obj =
  let code = try str "code" obj with Malformed -> "" in
  match code with
  | "upstream_error" -> Some "upstream error"
  | "insufficient_quota" -> Some "insufficient quota"
  | "model_not_found" -> Some "model not found"
  | "invalid_request" | "invalid_request_error" -> Some "invalid request"
  | "rate_limit_exceeded" -> Some "rate limited"
  | _ -> None

exception Stream_error of string

(* A gateway can append one text-only chunk after the Chat [DONE] marker.
   Discard it outside the transcript. Never relax framing on a tool turn. *)
let chat_text_trailer dec (ev : Sse_parser.sse_event) =
  let only keys = function
    | `Assoc fields -> List.for_all (fun (key, _) -> List.mem key keys) fields
    | _ -> false in
  match dec.protocol with
  | Chat ([], Some "stop") when List.mem ev.event_type [None; Some "message"] ->
      (try
         let j = parse ev.data in
         only ["id"; "model"; "object"; "created"; "choices"] j &&
         string "object" j = "chat.completion.chunk" &&
         match items "choices" j with
         | [choice] ->
             only ["index"; "finish_reason"; "delta"] choice &&
             index choice = 0 && field "finish_reason" choice = `Null &&
             (match field "delta" choice with
              | `Assoc ["content", `String _] -> true
              | _ -> false)
         | _ -> false
       with Malformed -> false)
  | _ -> false

let decode_one dec (ev : Sse_parser.sse_event) =
  if dec.terminal = Invalid then dec, [] else
  let done_marker = String.trim ev.data = "[DONE]" in
  (* Some Responses gateways append the generic SSE sentinel after the
     structured completion. It cannot complete a response by itself. *)
  if dec.dialect = Openai_responses && dec.terminal = Complete && done_marker
     && List.mem ev.event_type [None; Some "message"] then
    {dec with terminal=Complete_with_done}, []
  else if dec.terminal = Complete && not done_marker && chat_text_trailer dec ev then
    {dec with terminal=Complete_with_trailer}, []
  else
  let state = ref dec in
  try
    require (dec.terminal = Pending);
    let events = ref [] in
    let emit event = events := event :: !events in
    let advance protocol = state := {!state with protocol} in
    let text s = if s <> "" then emit (Text_delta s) in
    let start x = emit (Started {response_id=str "id" x; model=str "model" x}) in
    let register id =
      require (List.length !state.ids < 32 && not (List.mem id !state.ids));
      state := {!state with ids=id :: !state.ids} in
    let tool ?name call_id args_delta = emit (Tool_call_delta {call_id;name;args_delta}) in
    let usage u = state := {!state with usage=merge_usage dec.dialect !state.usage u} in
    let complete stop_reason =
      state := {!state with terminal=Complete};
      Option.iter (fun u -> emit (Usage u)) !state.usage;
      emit (Completed {stop_reason}) in
    let j = if done_marker then `Assoc [] else parse ev.data in
    let error = field "error" j in
    if error <> `Null then
      raise (Stream_error (Option.value ~default:"provider reported an error" (error_reason error)));
    let kind = match ev.event_type, str "type" j with
      | (None | Some "message"), t -> t
      | Some k, t -> require (t = "" || k = t); k in
    require (kind <> "error");
    (match dec.protocol with
    | Chat (calls, reason) when done_marker ->
        let reason = match reason with None -> raise Malformed | Some s -> s in
        (* Fragments may interleave. Emit the assembled calls in provider index
           order, rather than ordering by the first or last fragment seen. *)
        List.sort (fun (a, _) (b, _) -> Int.compare a b) calls
        |> List.iteri (fun n (i, c) ->
          require (n = i);
          tool ~name:c.fn c.id (String.concat "" (List.rev c.fragments)));
        complete reason
    | Lmstudio {response_id; started} ->
        let response_id_value = match field "response_id" j, field "id" j with
          | `String id, _ | `Null, `String id -> id
          | _ -> Option.value ~default:"" response_id in
        (match kind with
        | "message.start" ->
            require (not started);
            let model = match field "model" j with `String s -> s | _ -> raise Malformed in
            emit (Started {response_id=response_id_value; model});
            advance (Lmstudio {response_id=Some response_id_value; started=true})
        | "message.delta" ->
            require started;
            text (match field "content" j, field "delta" j with
              | `String s, _ -> s | _, `String s -> s | _ -> raise Malformed)
        | "tool_call.start" ->
            require started;
            let call_id = identifier "tool_call_id" j in
            let name = match field "name" j with `String s -> s | _ -> raise Malformed in
            register call_id; tool ~name call_id ""
        | "tool_call.delta" ->
            require started;
            let call_id = identifier "tool_call_id" j in
            let args = match field "arguments" j, field "delta" j with
              | `String s, _ -> s | _, `String s -> s | _ -> raise Malformed in
            tool call_id args
        | "message.end" ->
            require started;
            usage (field "usage" j);
            complete (match field "stop_reason" j with `String s -> s | _ -> "stop");
            advance (Lmstudio {response_id; started})
        | _ -> ())
    | _ when done_marker -> raise Malformed
    | Responses (response_id, outputs) ->
        let response = match field "response" j with `Null -> j | r -> r in
        let output_index = count "output_index" j in
        let update id f =
          let r = match List.find_opt (fun r -> r.item_id = id) outputs with
            | Some r when not r.closed -> r | _ -> raise Malformed in
          require (output_index = None || r.output_index = output_index);
          require (field "call_id" j = `Null || string "call_id" j = r.call_id);
          let next = f r in
          advance (Responses (response_id, List.map (fun old -> if old == r then next else old) outputs)) in
        (match kind with
        | "response.created" ->
            require (response_id = None && outputs = []);
            start response;
            advance (Responses (Some (identifier "id" response), []))
        | "response.output_text.delta" -> text (string "delta" j)
        | "response.output_item.added" ->
            let item = field "item" j in
            let item_id = identifier "id" item and kind = identifier "type" item in
            require (not (List.exists (fun r -> r.item_id = item_id) outputs));
            require (output_index = None || output_index = Some (List.length outputs));
            let call_id, name, chunks = match kind with
              | "function_call" ->
                  let id = identifier "call_id" item and name = identifier "name" item in
                  let args = str "arguments" item in
                  register id; tool ~name id args; id, name, [args]
              | "message" | "reasoning" -> "", "", []
              | _ -> raise Malformed in
            let r = {item_id; output_index; kind; call_id; name; chunks;
                     final_arguments=None; closed=false} in
            advance (Responses (response_id, r :: outputs))
        | "response.function_call_arguments.delta" ->
            update (identifier "item_id" j) (fun r ->
              require (r.kind = "function_call" && r.final_arguments = None);
              let chunk = string "delta" j in
              tool r.call_id chunk; {r with chunks=chunk :: r.chunks})
        | "response.function_call_arguments.done" ->
            update (identifier "item_id" j) (fun r ->
              require (r.kind = "function_call" && r.final_arguments = None);
              let args = string "arguments" j in
              require (args = String.concat "" (List.rev r.chunks));
              require (field "name" j = `Null || string "name" j = r.name);
              {r with chunks=[]; final_arguments=Some args})
        | "response.output_item.done" ->
            let item = field "item" j in
            update (identifier "id" item) (fun r -> validate_item r item; {r with closed=true})
        | "response.completed" ->
            usage (field "usage" response);
            require (List.mem (str "status" response) [""; "completed"]);
            require (field "error" response = `Null && field "incomplete_details" response = `Null);
            require (response_id = None || field "id" response = `Null ||
                     response_id = Some (string "id" response));
            require (List.for_all (fun r -> r.closed) outputs);
            if field "output" response <> `Null then (
              let final = items "output" response in
              require (List.length outputs = List.length final);
              List.iter2 validate_item (List.rev outputs) final);
            complete "completed"
        | "response.failed" | "response.incomplete" -> usage (field "usage" response); raise Malformed
        | "response.refusal.delta" | "response.refusal.done" -> raise Malformed
        | _ -> ())
    | Messages m ->
        let in_message () = require (m.started && m.reason = None) in
        let in_block () = in_message (); require (index j = m.index) in
        (match kind with
        | "message_start" ->
            require (not m.started);
            let msg = field "message" j in
            start msg; usage (field "usage" msg);
            advance (Messages {m with started=true})
        | "content_block_start" ->
            in_block (); require (m.block = None);
            let block = field "content_block" j in
            let block = match string "type" block with
              | "text" -> text (str "text" block); Text
              | "tool_use" ->
                  let id = identifier "id" block and name = identifier "name" block in
                  let initial = match field "input" block with
                    | (`Null | `Assoc _) as obj -> obj | _ -> raise Malformed in
                  register id; tool ~name id ""; Tool {id; initial; has_delta=false}
              | _ -> raise Malformed in
            advance (Messages {m with block=Some block})
        | "content_block_delta" ->
            in_block ();
            let delta = field "delta" j in
            (match m.block, string "type" delta with
            | Some Text, "text_delta" -> text (string "text" delta)
            | Some Tool t, "input_json_delta" ->
                require (t.initial = `Null || t.initial = `Assoc []);
                tool t.id (string "partial_json" delta);
                advance (Messages {m with block=Some (Tool {t with has_delta=true})})
            | _ -> raise Malformed)
        | "content_block_stop" ->
            in_block ();
            (match m.block with
            | None -> raise Malformed
            | Some (Tool {id; initial; has_delta=false}) ->
                require (initial <> `Null);
                tool id (Yojson.Basic.to_string initial)
            | Some (Tool _ | Text) -> ());
            advance (Messages {m with index=m.index+1; block=None})
        | "message_delta" ->
            in_message (); require (m.block = None);
            usage (field "usage" j);
            let reason = match field "delta" j with `Null -> "" | delta -> str "stop_reason" delta in
            if reason <> "" then (
              require (if dec.ids = [] then List.mem reason ["end_turn"; "stop_sequence"]
                       else reason = "tool_use");
              advance (Messages {m with reason=Some reason}))
        | "message_stop" ->
            (match m.reason, m.block with Some reason, None -> complete reason | _ -> raise Malformed)
        | _ -> ())
    | Chat (calls, reason) ->
        usage (field "usage" j);
        (match items "choices" j with
        | [] -> require (field "usage" j <> `Null)
        | [choice] ->
            require (reason = None && Option.value ~default:0 (count "index" choice) = 0);
            let d = match field "delta" choice with `Null -> `Assoc [] | d -> d in
            require (field "refusal" d = `Null && field "function_call" d = `Null);
            text (str "content" d);
            let calls = List.fold_left (fun calls tc ->
              let index = index tc and fn = field "function" tc in
              require (List.mem (str "type" tc) [""; "function"]);
              let fragment = str "arguments" fn in
              let call = match List.assoc_opt index calls with
                | None ->
                    let id = identifier "id" tc and fn = identifier "name" fn in
                    register id; {id; fn; fragments=[fragment]}
                | Some c ->
                    require (field "id" tc = `Null || string "id" tc = c.id);
                    require (field "name" fn = `Null);
                    {c with fragments=fragment :: c.fragments} in
              (index, call) :: List.remove_assoc index calls) calls (items "tool_calls" d) in
            let reason = match str "finish_reason" choice with
              | "" -> None
              | "stop" when calls = [] -> Some "stop"
              | "tool_calls" when calls <> [] -> Some "tool_calls"
              | _ -> raise Malformed in
            advance (Chat (calls, reason))
        | _ -> raise Malformed)
    | Gemini ->
        usage (field "usageMetadata" j);
        (match field "promptFeedback" j with
        | `Null -> () | feedback -> require (field "blockReason" feedback = `Null));
        (match items "candidates" j with
        | [] -> require (field "usageMetadata" j <> `Null)
        | [candidate] ->
            require (Option.value ~default:0 (count "index" candidate) = 0);
            let parts = match field "content" candidate with
              | `Null -> [] | content -> items "parts" content in
            List.iter (fun part ->
              match field "text" part, field "functionCall" part with
              | `String s, `Null -> if field "thought" part <> `Bool true then text s
              | `Null, (`Assoc _ as fn) ->
                  require (field "thought" part <> `Bool true && field "thoughtSignature" part = `Null);
                  let id = match field "id" fn with
                    | `Null -> "gemini_" ^ string_of_int (List.length !state.ids)
                    | _ -> identifier "id" fn in
                  let args = match field "args" fn with `Assoc _ as args -> args | _ -> raise Malformed in
                  register id; tool ~name:(identifier "name" fn) id (Yojson.Basic.to_string args)
              | _ -> raise Malformed) parts;
            (match str "finishReason" candidate with
            | "" -> () | "STOP" -> complete "STOP" | _ -> raise Malformed)
        | _ -> raise Malformed));
    !state, List.rev !events
  with
  | Malformed -> {dec with terminal=Invalid; usage= !state.usage}, [Provider_error "invalid stream"]
  | Stream_error reason -> {dec with terminal=Invalid; usage= !state.usage}, [Provider_error reason]

let decode dec raw =
  let state, rev = List.fold_left (fun (d, acc) event ->
    let next, events = decode_one d event in
    next, List.rev_append events acc) (dec,[]) raw in
  state, List.rev rev

let feed_chunk dec chunk =
  match dec with
  | Bedrock d ->
      let d, events = Bedrock_stream.feed d chunk in Bedrock d, events
  | Sse d ->
      let sse, raw = Sse_parser.feed d.sse chunk in
      let d, events = decode {d with sse} raw in Sse d, events

let finish_stream = function
  | Bedrock d -> Bedrock_stream.finish d
  | Sse dec ->
      match Sse_parser.finish dec.sse with
      | _, true -> [Uncertain_disconnect "truncated_sse_stream"]
      | raw, false ->
          let final, evs = decode dec raw in
          if final.terminal <> Pending then evs else evs @ [Uncertain_disconnect "eof_before_terminal_event"]

let assemble_tool_calls events =
  let tbl = Hashtbl.create 8 and order = ref [] in
  List.iter (function
    | Tool_call_delta { call_id; name; args_delta } ->
        let name_ref, buf = match Hashtbl.find_opt tbl call_id with
          | Some pair -> pair
          | None ->
              let pair = ref "", Buffer.create 128 in
              Hashtbl.add tbl call_id pair;
              order := call_id :: !order;
              pair in
        Option.iter (fun n -> name_ref := n) name;
        Buffer.add_string buf args_delta
    | _ -> ()) events;
  List.rev_map (fun call_id ->
    let name, buf = Hashtbl.find tbl call_id in
    {call_id; name= !name; arguments_json=Buffer.contents buf}) !order

let valid_arguments_json data =
  try ignore (Stream_json.parse data); true with Stream_json.Malformed -> false

let checked_tool_calls events =
  let rec complete = function
    | [Completed _] -> true
    | (Started _ | Text_delta _ | Tool_call_delta _ | Usage _) :: rest -> complete rest
    | _ -> false in
  let valid (tc : assembled_tool_call) =
    let names = List.filter_map (function
      | Tool_call_delta d when d.call_id = tc.call_id -> d.name
      | _ -> None) events in
    String.trim tc.call_id <> "" && String.trim tc.name <> "" && names = [tc.name]
    && valid_arguments_json tc.arguments_json in
  if not (complete events) then Error "incomplete provider stream" else
  let calls = assemble_tool_calls events in
  if List.length calls > 32 || not (List.for_all valid calls) then Error "malformed tool calls"
  else Ok calls

let bridge_path url =
  if String.starts_with ~prefix:"cli:///" url then
    String.sub url 6 (String.length url - 6)
  else raise Stream_json.Malformed

let stream_bridge ~should_cancel ~url ~body ~timeout_ms ~on_event : Laccolith_sys.Http.stream_result =
  let path = bridge_path url in
  let request = Filename.temp_file "laccolith-bridge-" ".json" in
  Fun.protect ~finally:(fun () -> try Sys.remove request with Sys_error _ -> ()) (fun () ->
    Unix.chmod request 0o600;
    Out_channel.with_open_bin request (fun oc -> output_string oc body);
    match Laccolith_sys.Proc.run_cancellable ~should_cancel ~cwd:(Sys.getcwd ())
            ~argv:[|path; "--laccolith-request-file"; request|]
            ~timeout_ms ~max_output_bytes:(8 * 1024 * 1024) with
    | Error e ->
        ignore (on_event (Provider_error ("bridge unavailable: " ^ Laccolith_sys.error_to_string e)));
        {Laccolith_sys.Http.http_status=0; curl_code=1; cancelled=false; error_message="bridge unavailable"}
    | Ok (out, cancelled) ->
        let terminal = ref None and invalid = ref false and usage = ref None in
        let interrupted = cancelled || out.timed_out || out.truncated || not out.cleanup_observed in
        let emit ev =
          if not interrupted && not !invalid && not (on_event ev) then invalid := true in
        let () =
          try
            String.split_on_char '\n' out.stdout
            |> List.iter (fun line ->
                 if String.trim line <> "" then (
                   if !terminal <> None then raise Stream_json.Malformed;
                   let j = Stream_json.parse line in
                   match Stream_json.str "type" j with
                   | "started" -> emit (Started {response_id=Stream_json.str "response_id" j;
                                                  model=Stream_json.str "model" j})
                   | "text_delta" -> emit (Text_delta (Stream_json.str "text" j))
                   | "tool_call" -> emit (Tool_call_delta {call_id=Stream_json.str "call_id" j;
                       name=Some (Stream_json.str "name" j); args_delta=Stream_json.str "arguments" j})
                   | "usage" -> usage := merge_usage Supervised_cli !usage j
                   | "completed" -> terminal := Some (Completed {stop_reason=Stream_json.str "stop_reason" j})
                   | "error" -> terminal := Some (Provider_error (Stream_json.str "message" j))
                   | _ -> raise Stream_json.Malformed))
          with Stream_json.Malformed -> invalid := true in
        Option.iter (fun u -> ignore (on_event (Usage u))) !usage;
        if not out.cleanup_observed then ignore (on_event (Uncertain_disconnect "bridge cleanup unconfirmed"))
        else if out.truncated then ignore (on_event (Uncertain_disconnect "bridge capture truncated"))
        else if out.timed_out then ignore (on_event (Uncertain_disconnect
          (Printf.sprintf "bridge timed out after %d ms" timeout_ms)))
        else if cancelled then ()
        else if out.exit_code <> 0 then ignore (on_event (Provider_error (Printf.sprintf "bridge exited %d" out.exit_code)))
        else if !invalid then ignore (on_event (Provider_error "invalid bridge response"))
        else emit (Option.value ~default:(Uncertain_disconnect "bridge ended before completed event") !terminal);
        {Laccolith_sys.Http.http_status=(if out.exit_code = 0 then 200 else 502); curl_code=0;
         cancelled=cancelled && out.cleanup_observed; error_message=out.stderr})

let transport_interruption ~timeout_ms = function
  | 28 (* CURLE_OPERATION_TIMEDOUT *) ->
      Uncertain_disconnect (Printf.sprintf "model request timed out after %d ms (curl=28)" timeout_ms)
  | code -> Uncertain_disconnect (Printf.sprintf "transport interrupted (curl=%d)" code)

let http_failure status body =
  let reason =
    try error_reason (field "error" (parse body))
    with Malformed -> None in
  let reason = match reason with
    | Some message -> " · " ^ message
    | None when status = 429 -> " · rate limited"
    | None -> "" in
  let hint = if status = 429 then ". Retry later or choose another model" else "" in
  Printf.sprintf "HTTP %d%s%s" status reason hint

let stream_live_cancellable ~should_cancel ~dialect ~url ~headers ~body ~timeout_ms ~on_event =
  if dialect = Supervised_cli then stream_bridge ~should_cancel ~url ~body ~timeout_ms ~on_event
  else
  let dec = ref (create_decoder dialect) in
  let terminal = ref None in
  (* Never publish a successful terminal before the entire HTTP response has
     arrived. In particular, a valid-looking body can accompany a 4xx, and
     a second terminal or a trailing partial frame invalidates the first. *)
  let emit = function
    | Usage _ -> true
    | (Completed _ | Provider_error _ | Uncertain_disconnect _) as ev -> terminal := Some ev; true
    | event -> on_event event in
  let bytes = ref 0 and error_body = Buffer.create 256 in
  let res = Laccolith_sys.Http.post_stream_cancellable ~should_cancel ~url ~headers ~body ~timeout_ms
    ~on_chunk:(fun chunk ->
      bytes := !bytes + String.length chunk;
      if !bytes <= 8192 then Buffer.add_string error_body chunk;
      if !bytes > 8 * 1024 * 1024 then false else
      let dec', events = feed_chunk !dec chunk in
      dec := dec';
      List.for_all emit events) in
  if not res.cancelled && res.curl_code = 0 then
    List.iter (fun ev -> ignore (emit ev)) (finish_stream !dec);
  ignore (on_event (Usage (Option.value ~default:unknown (decoder_usage !dec))));
  if res.cancelled then ()
  else if res.curl_code <> 0 then
    ignore (on_event (transport_interruption ~timeout_ms res.curl_code))
  else if res.http_status < 200 || res.http_status >= 300 then
    let body = if !bytes <= 8192 then Buffer.contents error_body else "" in
    ignore (on_event (Provider_error (http_failure res.http_status body)))
  else Option.iter (fun event -> ignore (on_event event)) !terminal;
  res

let stream_live = stream_live_cancellable ~should_cancel:(fun () -> false)
