(* Escape untrusted bytes before introducing *any* terminal formatting. Only
   the layout code may insert row breaks. Decode first: a UTF-8 continuation
   byte that happens to be in the C1 range is not by itself a control. *)
let printable s =
  let len = String.length s in
  let buf = Buffer.create len in
  let rec loop i =
    if i = len then Buffer.contents buf else
    let d = String.get_utf_8_uchar s i in
    let n = Uchar.utf_decode_length d in
    let u = Uchar.to_int (Uchar.utf_decode_uchar d) in
    (if not (Uchar.utf_decode_is_valid d) then
       for k = i to i + n - 1 do Printf.bprintf buf "\\x%02x" (Char.code s.[k]) done
     else if u < 0x20 || (u >= 0x7f && u <= 0x9f) then Printf.bprintf buf "\\x%02x" u
     else if u = 0x061c || u = 0x200e || u = 0x200f ||
             (u >= 0x2028 && u <= 0x202e) || (u >= 0x2066 && u <= 0x2069) then
       Printf.bprintf buf "\\u{%x}" u
     else Buffer.add_substring buf s i n);
    loop (i + n)
  in
  loop 0

(* Use a conservative byte budget, without splitting UTF-8. Unlike prose,
   proposal rows must preserve spaces even at wrap boundaries. *)
let wrap ~words ~width line =
  let line = printable line in
  let w = max 4 width and len = String.length line in
  let rec split start acc =
    if len - start <= w then List.rev (String.sub line start (len - start) :: acc)
    else
      let rec boundary i =
        if Char.code line.[i] land 0xc0 = 0x80 then boundary (i - 1) else i in
      let stop = boundary (start + w) in
      let rec space i =
        if i <= start then None
        else if line.[i] = ' ' then Some i else space (i - 1) in
      let stop, next = match (if words then space stop else None) with
        | None -> stop, stop
        | Some i -> i, i + 1 in
      let acc = String.sub line start (stop - start) :: acc in
      if next = len then List.rev acc else split next acc
  in
  split 0 []

let wrap_line ~width = wrap ~words:true ~width

(* The host passes raw file:// + local absolute path, not an arbitrary URL.
   Fall back to plain text for anything outside this conservative subset. *)
let safe_file_uri uri =
  let prefix = "file:///" in
  let n = String.length prefix in
  String.starts_with ~prefix uri && String.length uri > n && uri.[n] <> '/' &&
  String.for_all (function
    | '0'..'9' | 'a'..'z' | 'A'..'Z' | '/' | '-' | '_' | '.' | '~' -> true
    | _ -> false) (String.sub uri n (String.length uri - n))

let close_link = "\x1b]8;;\x1b\\"

let osc8_link ~mode ~uri ~label =
  let label = printable label in
  if mode = Theme.No_color || not (safe_file_uri uri) then label
  else Printf.sprintf "\x1b]8;;%s\x1b\\%s%s" uri label close_link

(* Clip generated rows, not user input. Theme SGR and our own OSC 8 are the
   only escapes here. Keep their terminators even if the label was clipped.
   Count non-ASCII conservatively until a display-cell backend is available. *)
let fit_row ~cols s =
  if String.length s <= cols then s else
  let buf = Buffer.create (String.length s) in
  let rec copy i left =
    if i = String.length s then Buffer.contents buf
    else if s.[i] = '\x1b' then (
      let next = if s.[i + 1] = '[' then String.index_from s (i + 2) 'm' + 1
                 else String.index_from s (i + 2) '\x1b' + 2 in
      Buffer.add_substring buf s i (next - i);
      copy next left)
    else
      let n = Uchar.utf_decode_length (String.get_utf_8_uchar s i) in
      let width = min n 2 in
      if left >= width then Buffer.add_substring buf s i n;
      copy (i + n) (max 0 (left - width))
  in
  copy 0 cols
