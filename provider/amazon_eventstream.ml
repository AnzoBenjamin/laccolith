(* https://smithy.io/2.0/aws/amazon-eventstream.html
   Validate the prelude before buffering a frame, and the frame before using
   any header or payload. Keep incomplete pieces once and join at each boundary. *)
open Stream_json

type message = Event of string * string | Exception | Error

let crc_table = Array.init 256 (fun i ->
  let rec bits left x =
    if left = 0 then x else
    let high = if x land 1 = 1 then 0xedb88320 else 0 in
    bits (left - 1) ((x lsr 1) lxor high)
  in bits 8 i)

let check_crc bytes offset =
  let crc = ref 0xffffffff in
  for i = 0 to offset - 1 do
    let byte = (!crc lxor String.get_uint8 bytes i) land 255 in
    crc := (!crc lsr 8) lxor crc_table.(byte)
  done;
  require (Int32.of_int (!crc lxor 0xffffffff) = String.get_int32_be bytes offset)

let decode frame =
  let limit = String.length frame - 4 in
  check_crc frame limit;
  let last = 12 + Int32.to_int (String.get_int32_be frame 4) in
  let headers = Hashtbl.create ~random:true 8 and pos = ref 12 in
  let take size =
    let start = !pos in
    pos := start + size;
    require (!pos <= last);
    start in
  let byte () = String.get_uint8 frame (take 1) in
  let length () = String.get_uint16_be frame (take 2) in
  let utf8 size =
    let s = String.sub frame (take size) size in
    require (String.is_valid_utf_8 s);
    s in
  while !pos < last do
    let name = utf8 (byte ()) in
    require (name <> "" && not (Hashtbl.mem headers name));
    let skip size = ignore (take size); None in
    let value = match byte () with
      | 0 | 1 -> None
      | 2 -> skip 1
      | 3 -> skip 2
      | 4 -> skip 4
      | 5 | 8 -> skip 8
      | 6 -> skip (length ())
      | 7 -> Some (utf8 (length ()))
      | 9 -> skip 16
      | _ -> raise Malformed in
    Hashtbl.add headers name value
  done;
  let get key = match Hashtbl.find_opt headers key with
    | Some (Some s) when s <> "" -> s
    | _ -> raise Malformed in
  let absent keys = List.for_all (fun k -> not (Hashtbl.mem headers k)) keys in
  let json () = require (get ":content-type" = "application/json") in
  match get ":message-type" with
  | "event" ->
      require (absent [":exception-type"; ":error-code"; ":error-message"]);
      json ();
      Event (get ":event-type", String.sub frame last (limit - last))
  | "exception" ->
      require (absent [":event-type"; ":error-code"; ":error-message"]);
      json ();
      ignore (get ":exception-type");
      Exception
  | "error" ->
      require (absent [":event-type"; ":exception-type"] && last = limit);
      ignore (get ":error-code"); ignore (get ":error-message");
      Error
  | _ -> raise Malformed

type t = { target : int; size : int; fragments : string list }
let empty = {target=12; size=0; fragments=[]}
let partial t = t.size <> 0
let max_bytes = 8 * 1024 * 1024

let feed t chunk emit =
  let rec loop t pos =
    let left = String.length chunk - pos in
    if left = 0 then t else
    let n = min (t.target - t.size) left in
    let size = t.size + n in
    let fragments = String.sub chunk pos n :: t.fragments in
    if size < t.target then {t with size; fragments} else
    let data = String.concat "" (List.rev fragments) in
    let next = if t.target = 12 then (
        check_crc data 8;
        let total = Int32.to_int (String.get_int32_be data 0) in
        let headers = Int32.to_int (String.get_int32_be data 4) in
        require (total >= 16 && total <= max_bytes && headers > 0 &&
                 headers <= total - 16 && headers <= 128 * 1024);
        {target=total; size; fragments=[data]})
      else (emit (decode data); empty) in
    loop next (pos + n)
  in loop t 0
