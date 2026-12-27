type row = { bytes : string; width : int }
type screen = { cols : int; lines : row array }
type t = screen option

let empty = None
let home = "\x1b[H"
let erase = "\x1b[2K"

exception Unsupported

let require condition = if not condition then raise Unsupported

(* A row can be repainted independently only when it does not wrap or leave
   attributes or a link open. Recognize the renderer's SGR and file links,
   falling back to the original frame for any other terminal commands. *)
let measure ~cols bytes =
  require (String.starts_with ~prefix:erase bytes && String.is_valid_utf_8 bytes);
  let len = String.length bytes in
  let rec sgr i =
    require (i < len);
    match bytes.[i] with
    | '0'..'9' | ';' -> sgr (i+1)
    | 'm' -> i
    | _ -> raise Unsupported
  in
  let rec scan i width styled linked =
    require (width < cols);
    if i = len then (
      require (not styled && not linked);
      { bytes; width })
    else if bytes.[i] = '\x1b' then (
      require (i+1 < len);
      match bytes.[i+1] with
      | '[' ->
          let stop = sgr (i+2) in
          let reset = stop = i+2 || (stop = i+3 && bytes.[i+2] = '0') in
          scan (stop+1) width (not reset) linked
      | ']' ->
          require (i+5 <= len && String.sub bytes (i+2) 3 = "8;;");
          let stop = match String.index_from_opt bytes (i+5) '\x1b' with
            | Some stop -> stop | None -> raise Unsupported in
          require (stop+1 < len && bytes.[stop+1] = '\\');
          let uri = String.sub bytes (i+5) (stop-i-5) in
          require (if linked then uri = "" else Terminal_text.safe_file_uri uri);
          scan (stop+2) width styled (not linked)
      | _ -> raise Unsupported)
    else (
      let u = Uchar.to_int (Uchar.utf_decode_uchar (String.get_utf_8_uchar bytes i)) in
      require (u >= 0x20 && (u < 0x7f || u > 0x9f));
      let next, cells = Cell_width.next bytes i in
      scan next (width+cells) styled linked)
  in
  scan (String.length erase) 0 false false

let update previous ~cols ~rows frame =
  let len = String.length frame in
  let prior = match previous with
    | Some s when s.cols = cols && Array.length s.lines = rows -> Some s
    | _ -> None in
  try
    require (rows > 0 && rows <= len / String.length erase && cols > 0
             && String.starts_with ~prefix:home frame);
    let offset = ref (String.length home) and changes = Buffer.create 128 in
    let lines = Array.init rows (fun i ->
      let start = !offset in
      let stop = match String.index_from_opt frame start '\n' with
        | Some j when i < rows-1 && j > start && frame.[j-1] = '\r' ->
            offset := j+1;
            j-1
        | None when i = rows-1 -> len
        | _ -> raise Unsupported in
      let bytes = String.sub frame start (stop-start) in
      match prior with
      | Some s when String.equal s.lines.(i).bytes bytes -> s.lines.(i)
      | _ ->
          let row = measure ~cols bytes in
          if Option.is_some prior then Printf.bprintf changes "\x1b[%d;1H%s" (i+1) bytes;
          row)
    in
    let output = match prior with
      | None -> frame
      | Some s ->
          (* A full frame leaves the cursor just after the last row. *)
          if Buffer.length changes > 0
             && String.equal lines.(rows-1).bytes s.lines.(rows-1).bytes then
            Printf.bprintf changes "\x1b[%d;%dH" rows (lines.(rows-1).width + 1);
          Buffer.contents changes
    in
    Some { cols; lines }, output
  with Unsupported -> empty, frame
