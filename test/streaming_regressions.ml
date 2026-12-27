module Parser = Laccolith_provider.Sse_parser
let check msg condition = if not condition then failwith msg

let decode chunks =
  let state, rev = List.fold_left (fun (state, rev) chunk ->
    let state, events = Parser.feed state chunk in
    state, List.rev_append events rev) (Parser.create (), []) chunks in
  let tail, partial = Parser.finish state in
  List.rev_append rev tail, partial

let splits sample answer =
  let n = String.length sample in
  for i = 0 to n do
    let a = String.sub sample 0 i and b = String.sub sample i (n-i) in
    check (Printf.sprintf "split %d of %S" i sample) (decode [a;"";b] = answer)
  done;
  check "byte fragments" (decode (List.init n (fun i -> String.sub sample i 1)) = answer)

let measure size =
  let body = String.make (128 * 1024) 'a' in
  let wire = "data: " ^ body ^ "\n\n" in
  let len = String.length wire in
  let pieces = List.init ((len + size - 1) / size) (fun i ->
    String.sub wire (i*size) (min size (len - (i*size)))) in
  Gc.full_major ();
  let before = Gc.allocated_bytes () in
  let answer = decode pieces in
  let allocated = Gc.allocated_bytes () -. before in
  check "large event" (answer = ([Parser.{event_type=None;data=body}],false));
  Printf.printf "SSE 128 KiB, %d chunks, %.2f MiB allocated\n%!"
    (List.length pieces) (allocated /. 1048576.);
  allocated

let () =
  let data ?event_type data = Parser.{event_type; data} in
  splits ":ping\r\nevent: answer\r\ndata: λ\r\ndata: xyz\r\n\r\ndata: [DONE]\n\n"
    ([data ~event_type:"answer" "λ\nxyz";data "[DONE]"],false);
  splits "data: [DONE]" ([data "[DONE]"],false);
  splits "event: start\ndata: truncated" ([data ~event_type:"start" "truncated"],true);
  splits "event: orphan\n" ([],true);
  splits ":keepalive" ([],false);
  let prefix, _ = Parser.feed (Parser.create ()) "data: shared" in
  let branch suffix = snd (Parser.feed prefix (suffix ^ "\n\n")) in
  check "immutable decoder branches" (branch "a" = [data "shareda"] && branch "b" = [data "sharedb"]);
  let whole = measure (256*1024) in
  ignore (measure 16384);
  ignore (measure 1024);
  (* A ratio gate leaves room for compiler changes but catches copying the
     whole unterminated line for each fragment. *)
  check "fragment allocation growth" (measure 256 < whole *. 4.)
