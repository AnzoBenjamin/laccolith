(* Redaction is a last line of defence, not an access check. Keep the
   grammar deliberately small. Apply before escaping, truncation or encoding. *)
let marker = "[REDACTED]"
let prefixes = ["sk-"; "aiza"; "ghp_"; "gho_"; "ghs_"; "github_pat_";
                "xoxb-"; "xoxp-"; "akia"; "asia"; "glpat-"]
let headers = ["authorization"; "proxy-authorization"; "cookie"; "set-cookie";
               "x-api-key"; "x-goog-api-key"; "api-key"]
let fields = ["password"; "passwd"; "token"; "secret"; "api_key"; "apikey";
              "access_token"; "refresh_token"; "client_secret"; "private_key";
              "aws_secret_access_key"; "session_token"; "id_token"]
let key = function 'a'..'z' | '0'..'9' | '_' | '-' -> true | _ -> false
let sensitive name = List.mem name fields || List.mem name headers ||
  List.exists (fun suffix -> String.ends_with ~suffix name) ["_password";"_token";"_secret";"_api_key"]

let redact text =
  let lower = String.lowercase_ascii text and len = String.length text in
  let out = Buffer.create (min len 4096) in
  let get i = if i < len then lower.[i] else '\000' in
  let starts i pattern =
    let n = String.length pattern in
    let rec same k = k = n || (lower.[i+k] = pattern.[k] && same (k+1)) in
    i + n <= len && same 0 in
  let rec scan f i = if i < len && f lower.[i] then scan f (i+1) else i in
  let blanks = scan (function ' ' | '\t' -> true | _ -> false) in
  let quote = function '\'' | '"' -> true | _ -> false in
  let add a b = Buffer.add_substring out text a (b-a) in
  let rec seek i pattern =
    if i >= len then len else if starts i pattern then i + String.length pattern else seek (i+1) pattern in
  let rec quoted q i =
    if i >= len || get i = q then i
    else if get i = '\\' && i+1 < len then quoted q (i+2) else quoted q (i+1) in
  let stop c = c <= ' ' || quote c || String.contains ",;}&]\\" c in
  let rec loop i =
    if i >= len then Buffer.contents out
    else if starts i "-----begin " then (
      let eol = scan (fun c -> c <> '\n' && c <> '\r') i in
      if String.ends_with ~suffix:"private key-----" (String.sub lower i (eol-i)) then (
        let finish = seek (seek eol "-----end ") "private key-----" in
        mask i finish)
      else copy i)
    else if not (key lower.[i]) then copy i
    else if List.exists (starts i) prefixes &&
      (not (starts i "asia" || starts i "akia") || (i+20<=len && text.[i] = 'A' &&
        String.for_all (function 'A'..'Z' | '0'..'9' -> true | _ -> false) (String.sub text i 20))) then
      mask i (scan (fun c -> not (stop c)) i)
    else (
      let end_key = scan key i in
      let name = String.sub lower i (end_key-i) in
      let sep = blanks (if quote (get end_key) then end_key+1 else end_key) in
      let bearer = name="bearer" && sep > end_key && not (quote (get end_key)) in
      if bearer || (sensitive name && (get sep = ':' || get sep = '=')) then (
        let v = if bearer then sep else blanks (sep+1) in
        let v = if starts v "bearer " then blanks (v+7) else if starts v "basic " then blanks (v+6) else v in
        let q = get v in
        let start = if quote q then v+1 else v in
        let last = if quote q then quoted q start
          else if List.mem name headers then scan (fun c -> c <> '\n' && c <> '\r' && c <> '"' && c <> '\\') start
          else scan (fun c -> not (stop c)) start in
        if start = last || starts start (String.lowercase_ascii marker) then (add i end_key; loop end_key)
        else (add i start; mask start last))
      else (add i end_key; loop end_key))
  and mask _start last = Buffer.add_string out marker; loop last
  and copy i = Buffer.add_char out text.[i]; loop (i+1) in
  loop 0

let terminal text =
  let out = Buffer.create (String.length text) in
  let rec loop i =
    if i = String.length text then Buffer.contents out else (
      let d = String.get_utf_8_uchar text i in
      let u = Uchar.utf_decode_uchar d in
      let n = Uchar.to_int u in
      if (n < 32 && n <> 10 && n <> 9) || (n >= 127 && n <= 159) then
        Printf.bprintf out "\\x%02x" n
      else Buffer.add_utf_8_uchar out u;
      loop (i+Uchar.utf_decode_length d)) in
  loop 0
