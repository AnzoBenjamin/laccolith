open Laccolith_provider.Providers

(* Frozen ConverseStream messages from provider_fixture.py's struct/zlib
   encoder. Keep the independent CRCs alongside readable payloads. *)
let frame event prelude_crc message_crc body =
  let headers = "\x0b:event-type\x07\x00" ^ String.make 1 (Char.chr (String.length event))
    ^ event ^ "\x0d:content-type\x07\x00\x10application/json\x0d:message-type\x07\x00\x05event" in
  let total = 16 + String.length headers + String.length body in
  let b = Buffer.create total in
  Buffer.add_int32_be b (Int32.of_int total);
  Buffer.add_int32_be b (Int32.of_int (String.length headers));
  Buffer.add_int32_be b prelude_crc;
  Buffer.add_string b headers;
  Buffer.add_string b body;
  Buffer.add_int32_be b message_crc;
  Buffer.contents b

let wire = String.concat "" [
  frame "messageStart" 0xabb5d36el 0x5be0d2f5l
    {|{"role": "assistant"}|};
  frame "contentBlockDelta" 0xb9bbf89fl 0xfc19577bl
    {|{"contentBlockIndex": 0, "delta": {"text": "Read λ"}}|};
  frame "contentBlockStop" 0xa1c87506l 0x0b643034l
    {|{"contentBlockIndex": 0}|};
  frame "contentBlockStart" 0x03f8a085l 0xc25cbe3dl
    {|{"contentBlockIndex": 1, "start": {"toolUse": {"toolUseId": "abc.1", "name": "read_file"}}}|};
  frame "contentBlockDelta" 0x5f3a3ac9l 0xbed51fa9l
    {|{"contentBlockIndex": 1, "delta": {"toolUse": {"input": "{\"path\":"}}}|};
  frame "contentBlockDelta" 0x80ea132al 0x8c84315fl
    {|{"contentBlockIndex": 1, "delta": {"toolUse": {"input": " \"λ.txt\"}"}}}|};
  frame "contentBlockStop" 0xa1c87506l 0x127f0175l
    {|{"contentBlockIndex": 1}|};
  frame "contentBlockStart" 0x03f8a085l 0xdf372e57l
    {|{"contentBlockIndex": 2, "start": {"toolUse": {"toolUseId": "second", "name": "list_dir"}}}|};
  frame "contentBlockDelta" 0x6f4a7108l 0x2c350dc7l
    {|{"contentBlockIndex": 2, "delta": {"toolUse": {"input": "{}"}}}|};
  frame "contentBlockDelta" 0x158a2268l 0x99c986d1l
    {|{"contentBlockIndex": 2, "delta": {"toolUse": {"input": ""}}}|};
  frame "contentBlockStop" 0xa1c87506l 0x395252b6l
    {|{"contentBlockIndex": 2}|};
  frame "messageStop" 0xf74c6fd5l 0x257a6236l
    {|{"stopReason": "tool_use"}|};
  frame "metadata" 0x0e523fb3l 0xc906a172l
    {|{"usage": {"inputTokens": 20, "outputTokens": 7, "totalTokens": 27, "cacheReadInputTokens": 12, "cacheWriteInputTokens": 0}, "metrics": {"latencyMs": 8}}|};
]

let feed (decoder, rev) bytes =
  let next, events = feed_chunk decoder bytes in
  List.iter (function
    | Completed _ -> failwith "premature completion before EOF"
    | Provider_error msg | Uncertain_disconnect msg -> failwith msg
    | _ -> ()) events;
  next, List.rev_append events rev

let finish (decoder, rev) = List.rev_append rev (finish_stream decoder)

let () =
  let empty = create_decoder Bedrock_converse, [] in
  let expected = finish (feed empty wire) in
  (match expected, checked_tool_calls expected with
   | [Started _; Text_delta "Read λ"; Tool_call_delta _; Tool_call_delta _;
      Usage {input_tokens=Some 20; output_tokens=Some 7; cache_read_tokens=Some 12;
             cache_write_tokens=Some 0}; Completed {stop_reason="tool_use"}],
     Ok [{call_id="abc.1"; name="read_file"; arguments_json={|{"path": "λ.txt"}|}};
         {call_id="second"; name="list_dir"; arguments_json="{}"}] -> ()
   | _ -> failwith "unexpected Bedrock text, tool batch, usage or terminal");
  let n = String.length wire in
  for i = 0 to n do
    let prefix = feed empty (String.sub wire 0 i) in
    if i < n then (
      let incomplete = finish prefix in
      match List.rev incomplete, checked_tool_calls incomplete with
      | Uncertain_disconnect _ :: _, Error _ -> ()
      | _ -> failwith (Printf.sprintf "accepted incomplete Bedrock prefix of %d bytes" i));
    if finish (feed prefix (String.sub wire i (n - i))) <> expected then
      failwith (Printf.sprintf "Bedrock output changed at byte split %d" i)
  done;
  let bytewise = String.fold_left (fun state c -> feed state (String.make 1 c)) empty wire in
  if finish bytewise <> expected then failwith "bytewise Bedrock output changed";
  Printf.printf "Bedrock passed %d splits, %d incomplete prefixes and bytewise delivery\n" (n+1) n
