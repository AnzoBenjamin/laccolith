(* Boundary tests use synthetic markers only. No provider credentials or
   configuration are read, and these checks do not require a network. *)
open Laccolith_core
let contains s needle =
  let len = String.length needle in
  let rec loop i = i + len <= String.length s && (String.sub s i len = needle || loop (i+1)) in loop 0
let () =
  List.iter (fun sample ->
    for limit=0 to String.length sample+2 do
      let text,n = Disclosure.clip ~limit sample in
      assert (String.is_valid_utf_8 text && String.starts_with ~prefix:text sample &&
        String.length text <= limit && String.length text + n = String.length sample)
    done) ["a€";"∆🍃€a";"";"λπ"];
  assert (Disclosure.capture ~omitted:1 "valid\xff" = "[binary output withheld]");
  assert (Disclosure.capture ~omitted:0 "valid\xe2\x82" = "[binary output withheld]");
  assert (String.starts_with ~prefix:"valid " (Disclosure.capture ~omitted:1 "valid\xe2\x82"));
  let marker = "PlantedMarker1234" in
  List.iter (fun s ->
    let result = Disclosure.redact s in
    if contains result marker || not (contains result "[REDACTED]") then failwith "redaction missed planted value";
    let stream parts =
      let state = Disclosure.Stream.create () in
      let preview = List.map (Disclosure.Stream.feed state) parts |> String.concat "" in
      let combined = preview ^ Disclosure.Stream.finish state ~redacted:result in
      if combined<>result || contains preview marker then failwith "unsafe or duplicated stream output" in
    for i=0 to String.length s do stream [String.sub s 0 i;String.sub s i (String.length s-i)] done;
    stream (List.init (String.length s) (fun i -> String.sub s i 1));
    if Disclosure.redact result <> result then failwith ("redaction not stable: " ^ result))
    ["sk-proj-" ^ marker; "AIza" ^ marker; "Authorization: Bearer " ^ marker;
     "{\"token\":\"" ^ marker ^ "\"}";
     "x-api-key: " ^ marker; "cookie: session=" ^ marker ^ "; private=" ^ marker;
     "AWS_SECRET_ACCESS_KEY=" ^ marker; "API_TOKEN='" ^ marker ^ "'";
     "{\"password\": \"" ^ marker ^ "\",\"text\":\"ok\"}";
     "ghp_" ^ marker; "authorization: Basic " ^ marker ^ "==";
     "access_token=" ^ marker ^ "&mode=safe"; "token: " ^ marker;
     "-----BEGIN PRIVATE KEY-----\n" ^ marker ^ "\n-----END PRIVATE KEY-----";
     "Read λ 🍃\n  -----BEGIN RSA PRIVATE KEY-----\r\n" ^ marker ^ "\n-----END RSA PRIVATE KEY-----\nnext";
     "🌳 header\r\nPROXY-AUTHORIZATION:\tBearer\t" ^ marker ^ "\r\nmore";
     "before 問\npassword=\"hello\\\"\n" ^ marker ^ "\"\nend";
     "[x]\nBEARER\t" ^ marker ^ "\t[ok]";
     "\"refresh_token\": \"" ^ marker ^ "\"\n\"next\": true"];
  let split source =
    let n = String.length source in
    for i=0 to n do
      let state = Disclosure.Stream.create () in
      let first = Disclosure.Stream.feed state (String.sub source 0 i) in
      let second = Disclosure.Stream.feed state (String.sub source i (n-i)) in
      let last = Disclosure.Stream.finish state ~redacted:(Disclosure.text source) in
      if first ^ second ^ last <> source || not (List.for_all String.is_valid_utf_8 [first;second;last]) then
        failwith (Printf.sprintf "stream split changed text at %d" i)
    done in
  List.iter split ["[binary content withheld]"; "€ 🍃 λ"; "line one\r\nline two"; "just: a label"; "end sk"];
  List.iter (fun bytes ->
    let state = Disclosure.Stream.create () in
    assert (Disclosure.Stream.feed state bytes="" && Disclosure.Stream.withheld state);
    assert (Disclosure.Stream.finish state ~redacted:(Disclosure.text bytes)="[binary content withheld]");
    assert (Disclosure.Stream.feed state "next"="next"))
    ["abc\000def";"abc\xffdef"; "\xf0\x90"];
  List.iter (fun s -> assert (Disclosure.redact s = s))
    ["ordinary text"; "{\"cache_read_tokens\":3}"; "task-list.ml"; "edit-1"; "Bearer"; "" ];
  let escaped = Disclosure.terminal "safe\027]52;c;not-a-link\007\r\194\155\xff\nλ" in
  assert (not (String.contains escaped '\027' || String.contains escaped '\r' || String.contains escaped '\007'));
  assert (String.is_valid_utf_8 escaped && String.ends_with ~suffix:"\nλ" escaped);
  print_endline "Disclosure: planted secrets, stable redaction and terminal text passed"
