open Tui_state
open Terminal_text
include Browser

let icon (g:Glyphs.pack) = function
  | `Check -> g.cap_lock | `Read -> g.tool_read | `Edit -> g.edit_direct
  | `Search -> g.tool_search | `Shell -> g.tool_shell

let summary m card =
  let verb,subject,status = card_face card in
  let approval = if String.starts_with ~prefix:"[Always] " card.summary then "[Always] " else "" in
  let result = if status="" then "" else " · " ^ String.lowercase_ascii status in
  let label = approval ^ verb ^ result ^ "  " ^ subject in
  match card.file_uri with
  | Some uri -> osc8_link ~mode:m.theme_mode ~uri ~label
  | None -> printable label

let commands_strip m =
  match List.rev m.cards with
  | [] -> []
  | card :: _ ->
      let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
      let count = List.length m.cards in
      let failed = List.length (List.filter (fun c -> c.failed) m.cards) in
      let errors = if failed=0 then "" else
        Printf.sprintf "  %s! %d%s" p.err failed p.reset in
      [target m (Click_card (count-1))
         (Printf.sprintf "  %s%s %d %s  Ctrl+O%s%s  %s%s %s%s" p.accent g.chevron_closed count
           (if count=1 then "command" else "commands") p.reset errors
           (if card.failed then p.err else p.muted) (icon g card.kind) (summary m card) p.reset)]

let plan_strip m =
  let native = m.plan.tasks<>[] in
  let items = if not native then current_plan m else
    List.map (fun (t:Tasks.task) ->
      let status : Checklist.status = match t.status with
        | Pending -> Pending | Active -> Active | Completed | Skipped -> Done | Blocked -> Blocked in
      {Checklist.status;label=t.title}) m.plan.tasks in
  match items with
  | [] when m.plan.review ->
      let p = Theme.of_mode m.theme_mode in
      [target m Click_plan ("  " ^ p.warn ^ "Review  ^T  · execution paused" ^ p.reset)]
  | [] -> []
  | items ->
      let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
      let skipped = List.length (List.filter (fun (t:Tasks.task) -> t.status=Skipped) m.plan.tasks) in
      let done_count = Checklist.count items - skipped and total = List.length items in
      let focus = Checklist.focus items in
      let color,label = match focus with
        | Some {status=Blocked;label} -> p.warn, "! " ^ label
        | Some item -> p.accent, g.chevron_closed ^ " " ^ item.label
        | None when skipped>0 -> p.warn, Printf.sprintf "%d skipped" skipped
        | None -> p.ok, "All tasks done" in
      let title = if m.plan.review then "Review ^T" else if m.plan_local then "Local ^T"
        else if m.cols < 46 then "^T" else "Plan  ^T" in
      let progress = Printf.sprintf "%s  %d/%d" title done_count total in
      let meter = if m.cols<70 then "" else
        let n = 8 * done_count / total in
        let part size c = String.concat "" (List.init size (fun _ -> c)) in
        "  " ^ p.ok ^ part n (if m.glyph_tier=Ascii then "=" else "━") ^
        p.border ^ rule m (8-n) in
      let gap = if m.cols<70 then 0 else 10 in
      let label = shorten ~width:(m.cols-8-cells progress-gap) (printable label) in
      let main = target m Click_plan (Printf.sprintf "  %s%s %s%s%s  %s%s%s"
          p.muted g.rail_active progress meter p.reset color label p.reset) in
      let last = if native then List.find_map (fun (t:Tasks.task) ->
          if t.status=Completed then Some t.title else None) (List.rev m.plan.tasks)
        else List.find_map (fun (i:Checklist.item) ->
          if i.status=Done then Some i.label else None) (List.rev items) in
      match last with
      | Some item when m.rows >= 18 ->
          let pad = String.make (max 1 (cells progress+gap-4)) ' ' in
          [main; target m Click_plan (Printf.sprintf "  %s%s %sDone%s  %s %s%s%s"
             p.border g.rail_settled p.ok pad (if m.glyph_tier=Ascii then "+" else "✓")
             p.muted (printable item) p.reset)]
      | _ -> [main]

let plan_rows m =
  let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
  let items = current_plan m in
  let header = Printf.sprintf "  %sPlan  %d/%d%s   %sAssistant checklist%s"
      p.accent (Checklist.count items) (List.length items) p.reset p.muted p.reset in
  let task (item:Checklist.item) =
    let color, marker = match item.status with
      | Active -> p.accent, "[-] Now"
      | Done -> p.ok, "[x] Done"
      | Pending -> p.muted, "[ ] Next"
      | Blocked -> p.warn, "[!] Wait" in
    let rail = if item.status=Active then g.rail_active else g.rail_settled in
    wrap_line ~width:(m.cols-15) item.label |> List.mapi (fun i text ->
      line (Printf.sprintf "  %s%s %-8s%s  %s" color rail (if i=0 then marker else "") p.reset text)) in
  [line header], (if items=[] then [line "  No assistant checklist yet"] else List.concat_map task items)

let render_checklist m =
  let p = Theme.of_mode m.theme_mode in
  let header,body = plan_rows m in
  let first,visible = viewport (page_size m Plan) m.plan_offset body in
  let hint = if m.cols<46 then "a Add  r Review" else "a Add   r Review   Up/Down scroll" in
  let close = target m Click_close
      (Printf.sprintf "  %sEsc back%s   %s%s%s" p.accent p.reset p.muted hint p.reset) in
  {m with plan_offset=first}, header @ [separator m] @ visible @ [close]

let render_tasks m =
  let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
  let tasks = m.plan.tasks in
  let index = max 0 (min (List.length tasks-1) m.task_index) in
  let wide = m.cols>=68 in
  let done_count = List.length (List.filter (fun (t:Tasks.task) -> t.status=Completed) tasks) in
  let mode = (if m.plan.review then p.warn ^ "  REVIEW" else "") ^
    (if m.plan_local then p.warn ^ "  Local only" else "") in
  let title = line (Printf.sprintf "  %s%sPlan%s  %d/%d done   %sr%d%s%s"
    p.bold p.accent p.reset done_count (List.length tasks) p.muted m.plan.revision
    mode p.reset) in
  let row (i,(t:Tasks.task)) =
    let color,status = match t.status with
      | Active -> p.accent,"Now" | Completed -> p.ok,"Done" | Pending -> p.muted,"Next"
      | Blocked -> p.warn,"Blocked" | Skipped -> p.muted,"Skipped" in
    let linked = List.filter (fun c -> c.task_id=Some t.id) m.cards in
    let checks = List.length (List.filter (fun c -> c.kind=`Check) linked) in
    let count = List.length linked in
    let suffix = if count=0 then "" else if not wide then Printf.sprintf "  %d" count
      else Printf.sprintf "  %d %s" count (if count=1 then "result" else "results") ^
           (if checks=0 then "" else Printf.sprintf " · %d %s" checks (if checks=1 then "check" else "checks")) in
    let prefix = Printf.sprintf "#%-3d %-7s " t.id status in
    let room = max 2 (m.cols-7-cells prefix-cells suffix) in
    let label = shorten ~width:room (printable t.title) in
    let pad = String.make (max 0 (room - cells label)) ' ' in
    let rail = if i=index then p.accent ^ g.rail_active else p.border ^ g.rail_settled in
    target m (Click_task i) (Printf.sprintf "  %s %s%s%s%s%s%s%s%s%s" rail color prefix p.reset
      (if i=index then p.bold else "") label pad p.muted suffix p.reset) in
  let hints = if m.streaming_reply<>None then ["Model active · read only"]
    else if wide then ["a Add   s Start   d Done   b Block   p Pending   x Cancel";
      "J/K Move   Enter Inspect   " ^ (if m.plan.review then "A Accept plan" else "r Review mode")]
    else ["a Add  s Start  d Done  x Skip";"b Block  p Pending  J/K Move";
      "Enter Inspect  " ^ (if m.plan.review then "A Accept" else "r Review")] in
  let selected = List.nth_opt tasks index in
  let space = m.rows-4-List.length hints in
  let notes = match m.task_input,m.plan_notice,selected with
    | Some text,_,_ -> [p.accent ^ "Add  " ^ tail ~width:(m.cols-10) (printable text) ^ "_"]
    | _,Some msg,_ -> [p.warn ^ printable msg]
    | _,_,Some _ when m.plan_local ->
        [p.warn ^ (if m.cols>=60 then "Local plan · /plan clear starts a new shared plan"
                   else "Local only · /plan clear")]
    | _,_,Some t ->
        let lines = wrap_line ~width:(m.cols-4) t.title in
        let limit = min (space-1) (max 1 (m.rows/4)) in
        List.take limit lines |> List.mapi (fun i text ->
          p.accent ^ text ^ (if i=limit-1 && List.length lines>limit then "…" else ""))
    | _ -> [p.muted ^ "No tasks yet"] in
  let height = space-List.length notes in
  let rows = window ~size:height ~index tasks |> List.map row in
  let pad = List.init (height-List.length rows) (fun _ -> line "") in
  let close = target m Click_close ("  " ^ p.accent ^ "Esc back" ^ p.reset ^
    (if m.plan.review then "   Execution paused" else "   Up/Down select")) in
  {m with task_index=index}, [title;line ("  " ^ p.border ^ rule m (m.cols-5) ^ p.reset)] @
    rows @ pad @ List.map (fun note -> line ("  " ^ note ^ p.reset)) notes @
    List.map (fun s -> line ("  " ^ p.muted ^ s ^ p.reset)) hints @ [close]

let render m = function
  | Plan when m.plan.tasks<>[] || m.plan.review || m.task_input<>None || m.plan_notice<>None ->
      render_tasks m
  | Plan -> render_checklist m
  | Commands | Journal when m.reader<>None -> render_reader m (Option.get m.reader)
  | Commands -> render_commands m
  | Journal -> render_journal m
