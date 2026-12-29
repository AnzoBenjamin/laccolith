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

let redact_impl ~preserve_lines text =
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
  and mask start last =
    Buffer.add_string out marker;
    if preserve_lines then (
      for i = start to last-1 do if text.[i]='\n' then Buffer.add_char out '\n' done);
    loop last
  and copy i = Buffer.add_char out text.[i]; loop (i+1) in
  loop 0

let redact = redact_impl ~preserve_lines:false
let redact_lines = redact_impl ~preserve_lines:true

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

let binary s = String.contains s '\000' || not (String.is_valid_utf_8 s)
let text s = if binary s then "[binary content withheld]" else redact s

let clip ~limit text =
  let length = String.length text in
  let rec boundary i =
    if i>0 && i<length && Char.code text.[i] land 0xc0 = 0x80 then boundary (i-1) else i in
  if limit>=length then text,0 else
  let n = boundary (max 0 limit) in
  String.sub text 0 n,length-n

let abbreviate ~limit value =
  let s,n = clip ~limit (text value) in
  if n=0 then s else s ^ "…"

let omissions label stdout stderr =
  Printf.sprintf "[%s, %d stdout bytes omitted, %d stderr bytes omitted]" label stdout stderr

let captured_streams ~stdout ~stderr =
  Printf.sprintf "STDOUT:\n%s\nSTDERR:\n%s" stdout stderr

(* An incomplete final character may be discarded only when the native layer
   actually observed and discarded bytes. Invalid interior bytes stay binary. *)
let capture ~omitted bytes =
  let withheld = "[binary output withheld]" in
  if String.contains bytes '\000' then withheld
  else if String.is_valid_utf_8 bytes then redact bytes
  else if omitted<=0 then withheld
  else
    let len = String.length bytes in
    let rec last i =
      if i<0 || len-i>3 then withheld
      else if Char.code bytes.[i] land 0xc0 = 0x80 then last (i-1)
      else
        let d = String.get_utf_8_uchar bytes i in
        if Uchar.utf_decode_is_valid d || Uchar.utf_decode_length d <> len-i ||
           Char.code bytes.[i] < 0xc2 || Char.code bytes.[i] > 0xf4 then withheld
        else
          let prefix = String.sub bytes 0 i in
          if String.is_valid_utf_8 prefix then redact prefix ^ " [incomplete UTF-8 character omitted]"
          else withheld in
    last (len-1)

(* An append-only console cannot retract a partial credential. Release only
   bytes independent of any possible continuation. Keep a short unresolved
   suffix across chunks. After a credential introducer or assignment, let
   the normal whole-reply filter handle quoted and multiline fields. *)
module Stream = struct
  type t = {mutable suffix:string; mutable withheld:bool; mutable emitted:int; mutable invalid:bool}
  let create () = {suffix="";withheld=false;emitted=0;invalid=false}
  let reset t = t.suffix <- ""; t.withheld <- false; t.emitted <- 0; t.invalid <- false
  let withheld t = t.withheld
  let introducers = "-----begin " :: "bearer " :: "bearer\t" :: prefixes
  let candidates = Array.init 256 (fun code ->
    List.filter (fun s -> Char.code s.[0]=code) introducers)
  let feed t chunk =
    if binary chunk then (t.invalid <- true; t.withheld <- true; "")
    else if t.withheld then "" else
    let raw = t.suffix ^ chunk in
    let lower = String.lowercase_ascii raw and length = String.length raw in
    let rec prefix i pattern j =
      if j=String.length pattern then (t.withheld <- true; true)
      else if i+j=length then true
      else lower.[i+j]=pattern.[j] && prefix i pattern (j+1) in
    let rec scan i =
      if i=length then i else match lower.[i] with
      | ':' | '=' -> t.withheld <- true; i
      | ch ->
          let possible = candidates.(Char.code ch) in
          if possible<>[] && List.exists (fun p -> prefix i p 0) possible then i
          else scan (i+1) in
    let n = scan 0 in
    t.suffix <- (if t.withheld then "" else String.sub raw n (length-n));
    t.emitted <- t.emitted+n;
    String.sub raw 0 n

  let finish t ~redacted =
    let n = t.emitted and invalid = t.invalid in
    reset t;
    (* The marker itself is also valid literal provider text. A split inside
       a UTF-8 character can mark an individual chunk as invalid even if the
       reassembled reply is valid, so use the full filter's result too. *)
    if invalid && redacted="[binary content withheld]" then redacted
    else if n>String.length redacted then "[incomplete text withheld]"
    else String.sub redacted n (String.length redacted-n)
end
