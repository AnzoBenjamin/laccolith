open Tui_state
open Terminal_text

let line ?(mk_hitboxes=fun _ -> []) text = {text; mk_hitboxes}
let target m action text =
  line ~mk_hitboxes:(fun row -> [{row; col_start=2; col_end=m.cols-1; action}]) text

let window ~size ~index xs =
  let start = max 0 (min (index - size / 2) (List.length xs - size)) in
  List.filter_mapi (fun i x ->
    if i >= start && i < start+size then Some (i,x) else None) xs

let rule m n =
  if m.glyph_tier=Ascii then String.make n '-'
  else String.concat "" (List.init n (fun _ -> "─"))

(* Every detail is wrapped as literal text before styling. In particular a
   line printed by a process cannot become a diff, a link or a control. *)
let details m ~full card =
  let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
  let rows color text =
    wrap ~words:false ~width:(m.cols-5) text |> List.map (fun l ->
      line (Printf.sprintf "  %s%s%s %s%s%s" p.border g.rail_settled p.reset color l p.reset)) in
  let literal text =
    let text = if String.ends_with ~suffix:"\n" text then String.sub text 0 (String.length text-1)
      else text in
    String.split_on_char '\n' text |> List.concat_map (rows "") in
  let stream name color text =
    rows color (if text="" then name ^ "  (empty)" else name) @
    (if text="" then [] else literal text) in
  let capture_details truncated = function
    | None -> rows p.muted "Launch details unavailable" @
        (if truncated then rows p.warn "Capture truncated" else [])
    | Some info ->
        let omissions label out err = rows p.warn (Laccolith_core.Disclosure.omissions label out err) in
        let digest = Laccolith_core.Types.Content_digest.to_hex in
        rows p.muted ("launch=" ^ info.launch ^ if info.cancelled then " · cancelled" else "") @
        (if truncated then omissions "native capture truncated" info.stdout_omitted info.stderr_omitted else []) @
        (if info.capture_error then rows p.warn "Capture error, additional missing bytes unknown" else []) @
        (match info.spill with
         | Inline -> []
         | Retained d | Lost d ->
             omissions "inline preview" info.preview_stdout_omitted info.preview_stderr_omitted @
             if info.spill=Lost d then rows p.warn ("Stored output unavailable  " ^ digest d)
             else if full then rows p.muted ("Stored output  " ^ digest d) else []) in
  let body = match card.result with
    | Unavailable -> rows p.warn "Output unavailable"
    | File "" -> rows p.muted "(empty file)"
    | File text ->
        let lines = String.split_on_char '\n' text in
        let digits = max 4 (String.length (string_of_int (List.length lines))) in
        let numbered i raw =
          wrap ~words:false ~width:(m.cols-digits-6) raw |> List.mapi (fun j segment ->
            let number = if j=0 then string_of_int (i+1) else "" in
            line (Printf.sprintf "  %s%*s | %s%s" p.muted digits number p.reset segment)) in
        List.concat (List.mapi numbered lines)
    | Text "" -> rows p.muted "(empty result)"
    | Text text -> literal text
    | Checks (ids,report) ->
        let origin = if full then List.concat_map (fun id -> rows p.muted ("Receipt " ^ id)) ids
          else if String.starts_with ~prefix:"Historical receipts" card.detail then
            rows p.muted "Receipt replay consistent" else [] in
        origin @ literal report
    | Process {stdout; stderr; pty; truncated; exit_code; duration_ms; timed_out; cleanup; metadata} ->
        rows (if card.failed then p.err else p.muted)
          (Printf.sprintf "exit=%d · %d ms%s%s" exit_code duration_ms
            (if timed_out then " · timed out" else "") (if cleanup then "" else " · cleanup uncertain")) @
        capture_details truncated metadata @
        stream (if pty then "PTY · merged output" else "stdout") p.accent stdout @
        (if pty && stderr="" then [] else stream "stderr" p.warn stderr)
    | Patch lines ->
        List.concat_map (fun s ->
          let color = if String.starts_with ~prefix:"+ " s then p.diff_add
            else if String.starts_with ~prefix:"- " s then p.diff_del else p.accent in
          rows color s) lines in
  let meta =
    if card.detail="" || card.detail=card.summary then []
    else if full || card.result=Unavailable || String.starts_with ~prefix:"Legacy" card.detail then
      String.split_on_char '\n' card.detail |> List.concat_map (rows p.muted)
    else [] in
  let title = if full then rows p.bold card.summary else [] in
  title @ (if title=[] then [] else [line ""]) @ body @
    (if meta=[] then [] else line "" :: meta)

let separator m =
  let p = Theme.of_mode m.theme_mode in
  line ("  " ^ p.border ^ rule m (m.cols-5) ^ p.reset)

(* Render only as many controls as fit. Hitboxes use display cells, not
   escape sequence lengths, and the space between actions is inert. *)
let controls m ~gap parts =
  let p = Theme.of_mode m.theme_mode in
  let rec layout col text boxes = function
    | [] -> text,boxes
    | (action,color,label)::rest ->
        let last = col+cells label-1 in
        if last>m.cols-1 then layout col text boxes rest else
        let box row = {row;col_start=col;col_end=last;action} in
        let spacing = if col=3 then "" else String.make gap ' ' in
        layout (last+gap+1) (text ^ spacing ^ color ^ label ^ p.reset) (box::boxes) rest in
  let text,boxes = layout 3 "  " [] parts in
  line ~mk_hitboxes:(fun row -> List.map (fun box -> box row) boxes) text

let footer m ~count =
  let p = Theme.of_mode m.theme_mode in
  let compact = m.cols<46 in
  let back = if m.searching || (m.history_query<>"" && m.reader=None) then "Esc clear"
    else "Esc back" in
  let action = if m.searching then "Enter filter" else "Enter open" in
  let up,down = if m.glyph_tier=Ascii then "Up","Down" else "↑","↓" in
  let nav = if m.searching || count<2 then [] else
      [Click_pick Previous,p.muted,up;
       Click_pick Next,p.muted,down ^ (if m.reader<>None then " scroll"
         else if compact && m.glyph_tier=Ascii then "" else " select")] in
  let enter = if m.reader<>None || (count=0 && not m.searching) then []
    else [Click_open,p.accent,action] in
  let tab = if m.panel=Some Journal && m.reader=None && (m.cols>=62 || count<2) then
      [Click_tab (next_tab m.active_tab Next),p.muted,"Tab next"] else [] in
  controls m ~gap:(if compact then 1 else 3)
    (nav @ enter @ tab @ [Click_close,p.muted,back])

let heading m title suffix =
  let p = Theme.of_mode m.theme_mode in
  let suffix = if m.streaming_reply<>None && m.cols>60 then "Model active    " ^ suffix else suffix in
  let room = m.cols-5-cells suffix in
  let title = shorten ~width:(room-1) title in
  line ("  " ^ p.accent ^ p.bold ^ title ^ p.reset ^ String.make (max 1 (room-cells title)) ' ' ^
        p.muted ^ suffix ^ p.reset)

let history_size m = if m.rows<14 then 1 else if m.rows<30 then 3 else 5
let page_size m panel =
  let reserved = if m.reader<>None then 4 else match panel with
    | Commands -> 4 + min (List.length (visible_cards m)) (history_size m)
    | Journal -> 5
    | Plan -> 4 in
  max 1 (m.rows-reserved)

let viewport height offset body =
  let length = List.length body in
  let first = max 0 (min offset (length-height)) in
  let visible = List.drop first body |> List.take height in
  first,visible @ List.init (height-List.length visible) (fun _ -> line "")

let position total i = if total=0 then "" else Printf.sprintf "%d of %d" (i+1) total

let strip_prefix prefix s =
  if String.starts_with ~prefix s then
    String.sub s (String.length prefix) (String.length s-String.length prefix)
  else s

(* Shorten host summaries for the index only. The complete escaped wording,
   identifiers and hashes remain available in the reader. *)
let card_face card =
  let label = match card.kind with
    | `Read -> "Read" | `Search -> "Search" | `Edit -> "Edit"
    | `Shell -> "Run" | `Check -> "Check" in
  let text = strip_prefix "[Always] " card.summary in
  let text = strip_prefix (String.lowercase_ascii label ^ " ") text in
  let text = strip_prefix "Verification · " text in
  let denied = card.failed && String.ends_with ~suffix:"No operation performed" card.detail in
  let text = if denied then match String.split_on_char ' ' text with
    | _::"·"::"denied"::"·"::target -> String.concat " " target
    | _ -> text
    else text in
  let text = match card.result with
    | File _ | Process _ | Patch _ when String.ends_with ~suffix:")" text ->
        (match String.rindex_opt text '(' with
         | Some i when i>0 && text.[i-1]=' ' ->
             let tail = String.sub text i (String.length text-i) in
             if String.starts_with ~prefix:"(exit=" tail || String.starts_with ~prefix:"(+" tail ||
                contains_ci ~needle:" line" ~hay:tail then String.sub text 0 (i-1) else text
         | _ -> text)
    | _ -> text in
  let status = match card.result with
    | Unavailable -> "Unavailable"
    | Process r when r.timed_out -> "Timed out"
    | _ when denied -> "Denied"
    | Checks (_,report) ->
        let outcome = match String.index_opt report ' ' with
          | None -> report | Some i -> String.sub report 0 i in
        (match outcome with
         | "satisfied" | "unavailable" | "incomplete" | "stale" | "uncertain" | "blocked"
         | "contradicted" | "cancelled" | "improved" | "regressed" -> String.capitalize_ascii outcome
         | _ -> "Recorded")
    | _ when card.failed -> "Failed"
    | _ -> "" in
  label,text,status

let index_row m ~action ~selected ~stamp ~label_width (label,subject,status) =
  let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
  let stamp = if m.cols>=64 && String.length stamp=20 then
      printable (String.sub stamp 11 5) ^ " UTC" else "" in
  let suffix = if status<>"" then status else stamp in
  let label = shorten ~width:label_width (printable label) in
  let label = label ^ String.make (label_width-cells label) ' ' in
  let room = max 2 (m.cols-10-label_width-cells suffix) in
  let subject = shorten ~width:room (printable subject) in
  let marker = if selected then p.accent ^ g.chevron_closed else " " in
  let color = if selected then p.accent else p.muted in
  let end_color = match status with
    | "" | "Recorded" -> p.muted
    | "Failed" | "Contradicted" | "Regressed" -> p.err
    | "Satisfied" | "Improved" -> p.ok
    | _ -> p.warn in
  target m action ("  " ^ marker ^ " " ^ color ^ label ^ p.reset ^ "  " ^
    (if selected then p.bold else "") ^ subject ^ p.reset ^
    String.make (room-cells subject+1) ' ' ^ end_color ^ suffix ^ p.reset)

let output_label card = match card.result with
  | File _ -> "File contents" | Patch _ -> "Applied diff"
  | Process _ -> "Process output" | Checks _ -> "Check output"
  | Unavailable -> "Result"
  | Text _ -> if card.failed then "Details" else "Result"

let output_bar m label note =
  let p = Theme.of_mode m.theme_mode in
  let note = if cells label+cells note+10>m.cols then "" else note in
  let width = max 0 (m.cols-9-cells label-cells note) in
  target m Click_open ("  " ^ p.muted ^ label ^ "  " ^ p.border ^ rule m width ^
    "  " ^ p.muted ^ note ^ p.reset)

let empty_state m title hint =
  let p = Theme.of_mode m.theme_mode in
  let lines = wrap_line ~width:(m.cols-5) hint in
  line ("  " ^ p.bold ^ title ^ p.reset) ::
    List.map (fun s -> line ("  " ^ p.muted ^ s ^ p.reset)) lines

let render_commands m =
  let cards = visible_cards m and index = card_index m in
  let count = List.length cards in
  let task = match m.task_filter with
    | Some _ as task -> task
    | None -> Option.bind (List.nth_opt cards index) (fun c -> c.task_id) in
  let title = match task with
    | None -> "Commands"
    | Some id when m.cols<48 -> if m.task_filter=None then "Commands" else Printf.sprintf "Task #%d" id
    | Some id -> Printf.sprintf "Commands · Task #%d" id in
  let header =
    if m.searching || m.history_query<>"" then
      heading m ("Find  " ^ tail ~width:(m.cols-26) (printable m.history_query) ^
         if m.searching then "_" else "") (Printf.sprintf "%d %s" count (if count=1 then "match" else "matches"))
    else
      let marker = if m.cols<48 then "/ Find" else "/ Search" in
      let pos = if m.cols<48 && count>0 then Printf.sprintf "%d/%d  " (index+1) count
        else position count index ^ "    " in
      let h = heading m title (pos ^ marker) in
      {h with mk_hitboxes=(fun row -> [{row;col_start=m.cols-2-cells marker;
        col_end=m.cols-3;action=Click_search}])} in
  let entries = window ~size:(history_size m) ~index cards |> List.map (fun (i,c) ->
      index_row m ~action:(Click_card i) ~selected:(i=index) ~stamp:"" ~label_width:6 (card_face c)) in
  let label,note,body = match List.nth_opt cards index with
    | None when m.history_query<>"" ->
        "Search","",empty_state m "No matching commands" "Try a shorter name or path. Esc clears your search."
    | None when m.task_filter<>None ->
        "Task history","",empty_state m "No commands for this task" "Commands appear here while this task is active."
    | None -> "History","",empty_state m "No commands yet" "File reads, edits and command output will appear here."
    | Some card ->
        let note = if String.starts_with ~prefix:"Recorded result" card.detail then "Recorded result" else "" in
        output_label card,note,details m ~full:false card in
  let height = page_size m Commands in
  let first,visible = viewport height m.output_offset body in
  let note = if List.length body>height then
      Printf.sprintf "%d–%d of %d" (first+1) (first+height) (List.length body) else note in
  let m = {m with selected_card=Some index;output_offset=first} in
  m,header :: entries @ [output_bar m label note] @ visible @ [footer m ~count]

let tabs m =
  let p = Theme.of_mode m.theme_mode in
  let narrow = m.cols<47 in
  let names = if narrow then ["Log";"Edits";"Checks";"Setup"]
              else ["Activity";"Changes";"Checks";"Workspace"] in
  let parts = List.map2 (fun tab name ->
    if m.active_tab=tab then Click_tab tab,p.accent ^ p.bold,"[" ^ name ^ "]"
    else Click_tab tab,p.muted," " ^ name ^ " ") journal_tabs names in
  controls m ~gap:(if narrow then 0 else if m.cols<54 then 1 else 3) parts

let render_journal m =
  let items = journal_items m and index = journal_index m in
  let count = List.length items in
  let title = if m.cols>=47 then "Journal" else match m.active_tab with
    | Tab_timeline -> "Journal · Activity" | Tab_changes -> "Journal · Files"
    | Tab_evidence -> "Journal · Checks" | Tab_workspace -> "Journal · Setup" in
  let header = heading m title (position count index) in
  let size = page_size m Journal in
  let body = if items=[] then
      let title,hint = match m.active_tab with
        | Tab_timeline -> "No activity yet","Messages and commands will appear here."
        | Tab_changes -> "No edits recorded","This session has no recorded file changes."
        | Tab_evidence -> "No checks recorded","Run /verify from the conversation to record a check."
        | Tab_workspace -> "Workspace unavailable","No workspace details were supplied." in
      empty_state m title hint
    else window ~size ~index items |> List.fold_left_map (fun previous (i,item) ->
      let face = match item.body with
        | Capture card -> card_face card
        | Fields _ when m.active_tab=Tab_workspace && item.label="Session" ->
            item.label,shorten ~width:18 (printable item.subject),""
        | Fields _ -> item.label,item.subject,"" in
      let width = if m.active_tab=Tab_workspace then 12 else 7 in
      let minute = if String.length item.stamp=20 then String.sub item.stamp 0 16 else "" in
      let stamp = if previous=minute then "" else item.stamp in
      let _,_,status = face in
      (if status="" then minute else previous),
      index_row m ~action:(Click_record item.key) ~selected:(i=index) ~stamp ~label_width:width face) ""
      |> snd in
  let _,body = viewport size 0 body in
  m, [header;tabs m;separator m] @ body @ [footer m ~count]

let render_reader m item =
  let p = Theme.of_mode m.theme_mode in
  let height = max 1 (m.rows-4) in
  let label,body = match item.body with
    | Capture card -> output_label card,details m ~full:true card
    | Fields fields ->
        let field (label,text) =
          let rows = String.split_on_char '\n' text |> List.concat_map (wrap ~words:false ~width:(m.cols-5)) in
          line ("  " ^ p.muted ^ printable label ^ p.reset) ::
          List.map (fun s -> line ("  " ^ s)) rows @ [line ""] in
        item.label,List.concat_map field fields in
  let body = if item.stamp="" then body else
    body @ [line ("  " ^ p.muted ^ printable item.stamp ^ p.reset)] in
  let count = List.length body in
  let first,visible = viewport height m.reader_offset body in
  let label = if item.stamp="" && m.panel=Some Journal && m.active_tab=Tab_workspace
    then "Workspace" else label in
  let title = (if m.panel=Some Journal then "Journal" else "Commands") ^ " · " ^ printable label in
  let range = if count<=height then "" else Printf.sprintf "%d–%d of %d" (first+1) (first+height) count in
  {m with reader_offset=first}, [heading m title range;separator m] @ visible @
    [footer m ~count:(if count>height then count else 0)]
