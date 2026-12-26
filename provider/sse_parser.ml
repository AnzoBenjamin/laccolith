type sse_event = {
  event_type : string option;
  data : string;
}

type t = {
  line_buf : string;
  cur_event : string option;
  cur_data : string list;
}

let create () = { line_buf = ""; cur_event = None; cur_data = [] }

let strip_cr s =
  let len = String.length s in
  if len > 0 && s.[len - 1] = '\r' then String.sub s 0 (len - 1) else s

let process_line st raw_line =
  let line = strip_cr raw_line in
  if line = "" then
    match st.cur_data with
    | [] -> ({ st with cur_event = None }, None)
    | lines ->
        let ev =
          {
            event_type = st.cur_event;
            data = String.concat "\n" (List.rev lines);
          }
        in
        ({ st with cur_event = None; cur_data = [] }, Some ev)
  else if line.[0] = ':' then (st, None) (* SSE comment / keepalive *)
  else
    let field, value =
      match String.index_opt line ':' with
      | None -> (line, "")
      | Some idx ->
          let f = String.sub line 0 idx in
          let rest = String.sub line (idx + 1) (String.length line - idx - 1) in
          let v =
            if String.length rest > 0 && rest.[0] = ' ' then
              String.sub rest 1 (String.length rest - 1)
            else rest
          in
          (f, v)
    in
    match field with
    | "event" -> ({ st with cur_event = Some value }, None)
    | "data" -> ({ st with cur_data = value :: st.cur_data }, None)
    | _ -> (st, None)

let feed st chunk =
  let combined = st.line_buf ^ chunk in
  let len = String.length combined in
  let rec loop pos cur_st acc =
    match String.index_from_opt combined pos '\n' with
    | None ->
        let rem = String.sub combined pos (len - pos) in
        ({ cur_st with line_buf = rem }, List.rev acc)
    | Some nl ->
        let line = String.sub combined pos (nl - pos) in
        let next_st, ev_opt = process_line cur_st line in
        let acc = match ev_opt with Some e -> e :: acc | None -> acc in
        loop (nl + 1) next_st acc
  in
  loop 0 st []

let finish st =
  let st =
    if String.trim st.line_buf <> "" then
      let st', _ = process_line { st with line_buf = "" } st.line_buf in
      st'
    else st
  in
  match st.cur_data with
  | [] -> ([], st.cur_event <> None)
  | lines ->
      let data = String.concat "\n" (List.rev lines) in
      let ev = { event_type = st.cur_event; data } in
      (* If the final buffered frame is an explicit [DONE] sentinel, treat as clean EOF *)
      let is_done = String.trim data = "[DONE]" in
      ([ ev ], not is_done)
