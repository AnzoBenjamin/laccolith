type dialect =
  | Openai_responses
  | Openai_chat_completions
  | Anthropic_messages
  | Google_gemini

type normalized_event =
  | Started of { response_id : string; model : string }
  | Text_delta of string
  | Tool_call_delta of {
      call_id : string;
      name : string option;
      args_delta : string;
    }
  | Usage of {
      input_tokens : int;
      output_tokens : int;
      cache_read_tokens : int;
      cache_write_tokens : int;
    }
  | Completed of { stop_reason : string }
  | Provider_error of string
  | Uncertain_disconnect of string

(* Minimal JSON string/int field extractor for zero-dep SSE event decoding *)
let extract_json_string key json =
  let pat = Printf.sprintf {|"%s"|} key in
  let plen = String.length pat in
  let jlen = String.length json in
  let rec find i =
    if i + plen > jlen then None
    else if String.sub json i plen = pat then
      let rec skip_ws j =
        if j < jlen && (json.[j] = ' ' || json.[j] = '\t' || json.[j] = ':')
        then skip_ws (j + 1)
        else j
      in
      let start = skip_ws (i + plen) in
      if start < jlen && json.[start] = '"' then
        let buf = Buffer.create 32 in
        let rec read j =
          if j >= jlen then None
          else
            match json.[j] with
            | '"' -> Some (Buffer.contents buf)
            | '\\' when j + 1 < jlen -> (
                match json.[j + 1] with
                | 'n' ->
                    Buffer.add_char buf '\n';
                    read (j + 2)
                | 't' ->
                    Buffer.add_char buf '\t';
                    read (j + 2)
                | 'r' ->
                    Buffer.add_char buf '\r';
                    read (j + 2)
                | c ->
                    Buffer.add_char buf c;
                    read (j + 2))
            | c ->
                Buffer.add_char buf c;
                read (j + 1)
        in
        read (start + 1)
      else find (i + 1)
    else find (i + 1)
  in
  find 0

let extract_json_int key json =
  let pat = Printf.sprintf {|"%s"|} key in
  let plen = String.length pat in
  let jlen = String.length json in
  let rec find i =
    if i + plen > jlen then None
    else if String.sub json i plen = pat then
      let rec skip_ws j =
        if j < jlen && (json.[j] = ' ' || json.[j] = '\t' || json.[j] = ':')
        then skip_ws (j + 1)
        else j
      in
      let start = skip_ws (i + plen) in
      let rec read_digits j =
        if j < jlen && json.[j] >= '0' && json.[j] <= '9' then
          read_digits (j + 1)
        else j
      in
      let stop = read_digits start in
      if stop > start then int_of_string_opt (String.sub json start (stop - start))
      else find (i + 1)
    else find (i + 1)
  in
  find 0

type decoder = {
  dialect : dialect;
  sse : Sse_parser.t;
  saw_terminal : bool;
  last_call_id : string;
}

let create_decoder dialect =
  { dialect; sse = Sse_parser.create (); saw_terminal = false; last_call_id = "" }

let decode_openai_event dec (ev : Sse_parser.sse_event) =
  let ev_type =
    match ev.event_type with
    | Some t -> t
    | None -> Option.value ~default:"" (extract_json_string "type" ev.data)
  in
  match ev_type with
  | "response.created" ->
      let response_id = Option.value ~default:"" (extract_json_string "id" ev.data) in
      let model = Option.value ~default:"" (extract_json_string "model" ev.data) in
      (dec, [ Started { response_id; model } ])
  | "response.output_text.delta" -> (
      match extract_json_string "delta" ev.data with
      | Some d -> (dec, [ Text_delta d ])
      | None -> (dec, []))
  | "response.function_call_arguments.delta" ->
      let call_id =
        Option.value ~default:dec.last_call_id
          (extract_json_string "call_id" ev.data)
      in
      let delta = Option.value ~default:"" (extract_json_string "delta" ev.data) in
      ( { dec with last_call_id = call_id },
        [ Tool_call_delta { call_id; name = None; args_delta = delta } ] )
  | "response.completed" ->
      let input_tokens =
        Option.value ~default:0 (extract_json_int "input_tokens" ev.data)
      in
      let output_tokens =
        Option.value ~default:0 (extract_json_int "output_tokens" ev.data)
      in
      let cache_read_tokens =
        Option.value ~default:0 (extract_json_int "cached_tokens" ev.data)
      in
      ( { dec with saw_terminal = true },
        [
          Usage
            {
              input_tokens;
              output_tokens;
              cache_read_tokens;
              cache_write_tokens = 0;
            };
          Completed { stop_reason = "completed" };
        ] )
  | "error" ->
      let msg = Option.value ~default:ev.data (extract_json_string "message" ev.data) in
      ({ dec with saw_terminal = true }, [ Provider_error msg ])
  | _ -> (dec, [])

let decode_anthropic_event dec (ev : Sse_parser.sse_event) =
  let ev_type =
    match ev.event_type with
    | Some t -> t
    | None -> Option.value ~default:"" (extract_json_string "type" ev.data)
  in
  match ev_type with
  | "message_start" ->
      let response_id = Option.value ~default:"" (extract_json_string "id" ev.data) in
      let model = Option.value ~default:"" (extract_json_string "model" ev.data) in
      let input_tokens =
        Option.value ~default:0 (extract_json_int "input_tokens" ev.data)
      in
      let cache_read_tokens =
        Option.value ~default:0
          (extract_json_int "cache_read_input_tokens" ev.data)
      in
      let cache_write_tokens =
        Option.value ~default:0
          (extract_json_int "cache_creation_input_tokens" ev.data)
      in
      ( dec,
        [
          Started { response_id; model };
          Usage
            {
              input_tokens;
              output_tokens = 0;
              cache_read_tokens;
              cache_write_tokens;
            };
        ] )
  | "content_block_start" -> (
      match extract_json_string "type" ev.data with
      | _ -> (
          match extract_json_string "name" ev.data with
          | Some name ->
              let call_id =
                Option.value ~default:"" (extract_json_string "id" ev.data)
              in
              ( { dec with last_call_id = call_id },
                [ Tool_call_delta { call_id; name = Some name; args_delta = "" } ]
              )
          | None -> (dec, [])))
  | "content_block_delta" -> (
      match extract_json_string "text" ev.data with
      | Some txt -> (dec, [ Text_delta txt ])
      | None -> (
          match extract_json_string "partial_json" ev.data with
          | Some pj ->
              ( dec,
                [
                  Tool_call_delta
                    { call_id = dec.last_call_id; name = None; args_delta = pj };
                ] )
          | None -> (dec, [])))
  | "message_delta" ->
      let output_tokens =
        Option.value ~default:0 (extract_json_int "output_tokens" ev.data)
      in
      if output_tokens > 0 then
        ( dec,
          [
            Usage
              {
                input_tokens = 0;
                output_tokens;
                cache_read_tokens = 0;
                cache_write_tokens = 0;
              };
          ] )
      else (dec, [])
  | "message_stop" ->
      ({ dec with saw_terminal = true }, [ Completed { stop_reason = "message_stop" } ])
  | "error" ->
      let msg = Option.value ~default:ev.data (extract_json_string "message" ev.data) in
      ({ dec with saw_terminal = true }, [ Provider_error msg ])
  | _ -> (dec, [])

type assembled_tool_call = {
  call_id : string;
  name : string;
  arguments_json : string;
}

let find_substring needle hay =
  let nlen = String.length needle in
  let hlen = String.length hay in
  let rec loop i =
    if i + nlen > hlen then None
    else if String.sub hay i nlen = needle then Some i
    else loop (i + 1)
  in
  loop 0

let decode_openai_chat_event dec (ev : Sse_parser.sse_event) =
  let data = String.trim ev.data in
  if data = "[DONE]" then
    ({ dec with saw_terminal = true }, [ Completed { stop_reason = "stop" } ])
  else
    let out = ref [] in
    let dec = ref dec in
    (match extract_json_string "content" data with
    | Some txt when txt <> "" -> out := Text_delta txt :: !out
    | _ -> ());
    (match find_substring {|"tool_calls"|} data with
    | Some pos ->
        let tc_slice = String.sub data pos (String.length data - pos) in
        let call_id =
          match extract_json_string "id" tc_slice with
          | Some id when id <> "" -> id
          | _ -> !dec.last_call_id
        in
        let name =
          match extract_json_string "name" tc_slice with
          | Some n when n <> "" -> Some n
          | _ -> None
        in
        let args =
          Option.value ~default:"" (extract_json_string "arguments" tc_slice)
        in
        if Option.is_some name || args <> "" then (
          dec := { !dec with last_call_id = call_id };
          out := Tool_call_delta { call_id; name; args_delta = args } :: !out)
    | None -> (
        match extract_json_string "arguments" data with
        | Some args when args <> "" ->
            let call_id =
              Option.value ~default:!dec.last_call_id
                (extract_json_string "id" data)
            in
            let name = extract_json_string "name" data in
            dec := { !dec with last_call_id = call_id };
            out := Tool_call_delta { call_id; name; args_delta = args } :: !out
        | _ -> ()));
    (match extract_json_int "prompt_tokens" data with
    | Some input_tokens ->
        let output_tokens =
          Option.value ~default:0 (extract_json_int "completion_tokens" data)
        in
        let cache_read_tokens =
          Option.value ~default:0 (extract_json_int "cached_tokens" data)
        in
        out :=
          Usage
            {
              input_tokens;
              output_tokens;
              cache_read_tokens;
              cache_write_tokens = 0;
            }
          :: !out
    | None -> ());
    (match extract_json_string "finish_reason" data with
    | Some r when r <> "" && r <> "null" ->
        dec := { !dec with saw_terminal = true };
        out := Completed { stop_reason = r } :: !out
    | _ -> ());
    (if !out = [] then
       match extract_json_string "message" data with
       | Some msg when String.length data < 500 ->
           dec := { !dec with saw_terminal = true };
           out := [ Provider_error msg ]
       | _ -> ());
    (!dec, List.rev !out)

let assemble_tool_calls events =
  let tbl : (string, string ref * Buffer.t) Hashtbl.t = Hashtbl.create 8 in
  let order = ref [] in
  List.iter
    (function
      | Tool_call_delta { call_id; name; args_delta } ->
          let id = if call_id = "" then "call_0" else call_id in
          let name_ref, buf =
            match Hashtbl.find_opt tbl id with
            | Some pair -> pair
            | None ->
                let pair = (ref "", Buffer.create 128) in
                Hashtbl.add tbl id pair;
                order := id :: !order;
                pair
          in
          (match name with Some n when n <> "" -> name_ref := n | _ -> ());
          if args_delta <> "" then Buffer.add_string buf args_delta
      | _ -> ())
    events;
  List.rev !order
  |> List.filter_map (fun id ->
         match Hashtbl.find_opt tbl id with
         | Some (name_ref, buf) when !name_ref <> "" ->
             Some
               {
                 call_id = id;
                 name = !name_ref;
                 arguments_json = Buffer.contents buf;
               }
         | _ -> None)

let decode_gemini_event dec (ev : Sse_parser.sse_event) =
  let data = String.trim ev.data in
  if data = "" then (dec, [])
  else
    let out = ref [] in
    let dec = ref dec in
    (match extract_json_string "text" data with
    | Some txt when txt <> "" -> out := Text_delta txt :: !out
    | _ -> ());
    (match find_substring {|"functionCall"|} data with
    | Some pos ->
        let slice = String.sub data pos (String.length data - pos) in
        (match extract_json_string "name" slice with
        | Some name when name <> "" ->
            let call_id = "gemini_" ^ name in
            let args =
              match find_substring {|"args"|} slice with
              | Some apos ->
                  let rest = String.sub slice apos (String.length slice - apos) in
                  (match String.index_opt rest '{' with
                  | Some brace_start ->
                      let len = String.length rest in
                      let rec find_close i depth =
                        if i >= len then None
                        else
                          match rest.[i] with
                          | '{' -> find_close (i + 1) (depth + 1)
                          | '}' ->
                              if depth = 1 then Some i
                              else find_close (i + 1) (depth - 1)
                          | _ -> find_close (i + 1) depth
                      in
                      (match find_close brace_start 0 with
                      | Some brace_end ->
                          String.sub rest brace_start (brace_end - brace_start + 1)
                      | None -> "{}")
                  | None -> "{}")
              | None -> "{}"
            in
            dec := { !dec with last_call_id = call_id };
            out :=
              Tool_call_delta { call_id; name = Some name; args_delta = args }
              :: !out
        | _ -> ())
    | None -> ());
    (match extract_json_int "promptTokenCount" data with
    | Some input_tokens ->
        let output_tokens =
          Option.value ~default:0 (extract_json_int "candidatesTokenCount" data)
        in
        let cache_read_tokens =
          Option.value ~default:0
            (extract_json_int "cachedContentTokenCount" data)
        in
        out :=
          Usage
            {
              input_tokens;
              output_tokens;
              cache_read_tokens;
              cache_write_tokens = 0;
            }
          :: !out
    | None -> ());
    (match extract_json_string "finishReason" data with
    | Some r when r <> "" && r <> "null" ->
        dec := { !dec with saw_terminal = true };
        out := Completed { stop_reason = r } :: !out
    | _ -> ());
    (if !out = [] then
       match extract_json_string "message" data with
       | Some msg when String.length data < 500 ->
           dec := { !dec with saw_terminal = true };
           out := [ Provider_error msg ]
       | _ -> ());
    (!dec, List.rev !out)

let feed_chunk dec chunk =
  let sse', raw_events = Sse_parser.feed dec.sse chunk in
  let dec0 = { dec with sse = sse' } in
  let decode_one =
    match dec.dialect with
    | Openai_responses -> decode_openai_event
    | Openai_chat_completions -> decode_openai_chat_event
    | Anthropic_messages -> decode_anthropic_event
    | Google_gemini -> decode_gemini_event
  in
  let final_dec, rev_evs =
    List.fold_left
      (fun (d, acc) ev ->
        let d', nevs = decode_one d ev in
        (d', List.rev_append nevs acc))
      (dec0, []) raw_events
  in
  (final_dec, List.rev rev_evs)

let finish_stream dec =
  let final_raw, had_partial = Sse_parser.finish dec.sse in
  let decode_one =
    match dec.dialect with
    | Openai_responses -> decode_openai_event
    | Openai_chat_completions -> decode_openai_chat_event
    | Anthropic_messages -> decode_anthropic_event
    | Google_gemini -> decode_gemini_event
  in
  let dec, flushed_rev =
    List.fold_left
      (fun (d, acc) ev ->
        let d', nevs = decode_one d ev in
        (d', List.rev_append nevs acc))
      (dec, []) final_raw
  in
  let flushed = List.rev flushed_rev in
  if dec.saw_terminal then flushed
  else if had_partial then
    flushed @ [ Uncertain_disconnect "truncated_sse_stream_before_terminal_event" ]
  else flushed @ [ Uncertain_disconnect "eof_before_terminal_event" ]

let stream_live ~dialect ~url ~headers ~body ~timeout_ms ~on_event =
  let dec = ref (create_decoder dialect) in
  let raw_preview = Buffer.create 512 in
  let res =
    Laccolith_sys.Http.post_stream ~url ~headers ~body ~timeout_ms
      ~on_chunk:(fun chunk ->
        if Buffer.length raw_preview < 512 then (
          let rem = 512 - Buffer.length raw_preview in
          let n = min rem (String.length chunk) in
          Buffer.add_substring raw_preview chunk 0 n);
        let dec', events = feed_chunk !dec chunk in
        dec := dec';
        List.for_all on_event events)
  in
  if res.curl_code <> 0 then
    ignore
      (on_event
         (Provider_error
            (Printf.sprintf "transport error (curl=%d): %s" res.curl_code
               res.error_message)))
  else if res.http_status >= 400 then
    let snippet = String.trim (Buffer.contents raw_preview) in
    let msg =
      match extract_json_string "message" snippet with
      | Some m -> Printf.sprintf "HTTP %d: %s" res.http_status m
      | None -> Printf.sprintf "HTTP %d: %s" res.http_status snippet
    in
    ignore (on_event (Provider_error msg))
  else (
    let trailing = finish_stream !dec in
    List.iter (fun ev -> ignore (on_event ev)) trailing);
  res
