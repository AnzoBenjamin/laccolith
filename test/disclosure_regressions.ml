(* Boundary tests use synthetic markers only. No provider credentials or
   configuration are read, and these checks do not require a network. *)
open Laccolith_core
let contains s needle =
  let len = String.length needle in
  let rec loop i = i + len <= String.length s && (String.sub s i len = needle || loop (i+1)) in loop 0
let () =
  let marker = "PlantedMarker1234" in
  List.iter (fun s ->
    let result = Disclosure.redact s in
    if contains result marker || not (contains result "[REDACTED]") then failwith "redaction missed planted value";
    if Disclosure.redact result <> result then failwith ("redaction not stable: " ^ result))
    ["sk-proj-" ^ marker; "AIza" ^ marker; "Authorization: Bearer " ^ marker;
     "{\"token\":\"" ^ marker ^ "\"}";
     "x-api-key: " ^ marker; "cookie: session=" ^ marker ^ "; private=" ^ marker;
     "AWS_SECRET_ACCESS_KEY=" ^ marker; "API_TOKEN='" ^ marker ^ "'";
     "{\"password\": \"" ^ marker ^ "\",\"text\":\"ok\"}";
     "ghp_" ^ marker; "authorization: Basic " ^ marker ^ "==";
     "access_token=" ^ marker ^ "&mode=safe"; "token: " ^ marker;
     "-----BEGIN PRIVATE KEY-----\n" ^ marker ^ "\n-----END PRIVATE KEY-----"];
  List.iter (fun s -> assert (Disclosure.redact s = s))
    ["ordinary text"; "{\"cache_read_tokens\":3}"; "task-list.ml"; "edit-1"; "Bearer"; "" ];
  let escaped = Disclosure.terminal "safe\027]52;c;not-a-link\007\r\194\155\xff\nλ" in
  assert (not (String.contains escaped '\027' || String.contains escaped '\r' || String.contains escaped '\007'));
  assert (String.is_valid_utf_8 escaped && String.ends_with ~suffix:"\nλ" escaped);
  print_endline "Disclosure: planted secrets, stable redaction and terminal text passed"
