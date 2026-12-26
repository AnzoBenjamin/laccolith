(* Plain, paged projection of the exact pending proposal. There are no
   approval hitboxes inside this view. Escape returns to the decision. *)
let printable = Terminal_text.printable
let rows ~cols lines = List.concat_map (Terminal_text.wrap ~words:false ~width:(cols - 3)) lines

let page ~cols ~height ~offset ~title lines =
  let lines = rows ~cols lines in
  let count = List.length lines and page_size = max 1 (height - 3) in
  let first = min (max 0 (count - page_size)) (max 0 offset) in
  let last = min count (first + page_size) in
  let buf = Buffer.create 1024 in
  Buffer.add_string buf "\x1b[H\x1b[2J";
  let line text = Buffer.add_string buf text; Buffer.add_string buf "\x1b[K\r\n" in
  line (List.hd (rows ~cols ["Proposal: " ^ title]));
  List.iteri (fun i text -> if i >= first && i < last then line text) lines;
  Printf.bprintf buf "%d-%d/%d  j/k scroll  Esc back\x1b[J" (min count (first+1)) last count;
  first, Buffer.contents buf
