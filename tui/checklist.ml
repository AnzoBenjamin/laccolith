(* Assistant checklist snapshots are presentation data only. The journal
   already stores the original replies, so replay needs no new event type. *)
type status = Pending | Active | Done | Blocked
type item = { status : status; label : string }

let instruction =
  " If update_plan is unavailable, use a Markdown checklist headed ## Plan for multi-step work. \
   Include all tasks in each update. Use [x] done, [-] active, [ ] pending and [!] blocked."

let parse_item line =
  let n = String.length line in
  if n < 7 || not (String.contains "-*+" line.[0]) ||
     line.[1] <> ' ' || line.[2] <> '[' || line.[4] <> ']' || line.[5] <> ' '
  then None else
  let label = String.trim (String.sub line 6 (n - 6)) in
  if label = "" then None else
  match line.[3] with
  | 'x' | 'X' -> Some {status=Done; label}
  | '-' | '>' -> Some {status=Active; label}
  | ' ' -> Some {status=Pending; label}
  | '!' -> Some {status=Blocked; label}
  | _ -> None

let parse text =
  if not (String.contains text '[') then [] else
  let fence = ref None in
  String.split_on_char '\n' text |> List.filter_map (fun raw ->
    let line = String.trim raw in
    let run c =
      let rec count i =
        if i < String.length line && line.[i] = c then count (i+1) else i in
      count 0 in
    match !fence with
    | Some (c,n) ->
        if run c >= n && run c = String.length line then fence := None;
        None
    | None when String.starts_with ~prefix:"    " raw || String.starts_with ~prefix:"\t" raw -> None
    | None when run '`' >= 3 || run '~' >= 3 ->
        fence := Some (line.[0],run line.[0]); None
    | None -> parse_item line)

let count items = List.length (List.filter (fun i -> i.status = Done) items)
let focus items =
  let first status = List.find_opt (fun i -> i.status = status) items in
  match first Active with
  | Some i -> Some i
  | None -> (match first Pending with Some i -> Some i | None -> first Blocked)

(* Fold only a leading protocol block. Free-form lists, explanations and
   examples remain ordinary conversation. Keep the original reply in history. *)
let compact text =
  if not (String.starts_with ~prefix:"## Plan" text) then text else
  match String.split_on_char '\n' text with
  | heading :: rest when String.trim heading = "## Plan" ->
      let rec skip = function
        | s :: tail when String.trim s="" -> skip tail
        | rest -> rest in
      let rec collect acc = function
        | s :: tail when parse_item s <> None -> collect (s::acc) tail
        | rest -> List.rev acc, skip rest in
      let lines,rest = collect [] (skip rest) in
      if lines=[] then text else
      let items = List.filter_map parse_item lines in
      let progress = Printf.sprintf "Plan · %d/%d" (count items) (List.length items) in
      let summary = match focus items with
        | None -> progress ^ " done"
        | Some i -> progress ^ " · " ^ i.label in
      String.concat "\n" (summary::rest)
  | _ -> text
