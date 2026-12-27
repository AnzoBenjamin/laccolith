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

(* Preserve every byte of proposal text, including spaces at wrap points.
   Measure only printable text, before adding the renderer's SGR/OSC codes. *)
let wrap ~words ~width line =
  let line = printable line in
  let width = max 2 width and len = String.length line in
  let rec split start i left space acc =
    if i = len then List.rev (String.sub line start (len - start) :: acc)
    else
      let j,cells = Cell_width.next line i in
      let space = if words && line.[i] = ' ' && i > start && j = i + 1 then Some i else space in
      if cells <= left then split start j (left - cells) space acc
      else
        let stop,next = match space with Some n -> n,n+1 | None -> i,i in
        let acc = String.sub line start (stop - start) :: acc in
        if next = len then List.rev acc else split next next width None acc
  in
  split 0 0 width None []

let cells s =
  let rec count i width =
    if i=String.length s then width
    else let next,n = Cell_width.next s i in count next (width+n) in
  count 0 0

(* Keep the cursor and newest input visible on a long composer line. *)
let tail ~width s =
  if width <= 0 then ""
  else
    let len = String.length s in
    let cells = cells s in
    if cells <= width then s
    else
      let target = max 0 (width - 1) in
      let rec drop i remaining =
        if remaining <= target || i = len then i
        else
          let next,cells = Cell_width.next s i in
          drop next (remaining - cells)
      in
      let start = drop 0 cells in
      "…" ^ String.sub s start (len - start)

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
   Stop emitting text at the first cluster which does not fit. *)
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
      let next,width = Cell_width.next s i in
      if left >= width then Buffer.add_substring buf s i (next - i);
      copy next (left - width)
  in
  copy 0 cols

let shorten ~width s =
  if cells s <= width then s
  else if width <= 0 then ""
  else fit_row ~cols:(width-1) s ^ "…"
