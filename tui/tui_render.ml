open Tui_state
open Terminal_text

(* Lightweight inline markdown styling: **bold** and `code` *)
let style_inline (p : Theme.palette) s =
  let len = String.length s in
  let buf = Buffer.create (len + 32) in
  let rec loop i in_bold in_code =
    if i >= len then (
      if in_bold || in_code then Buffer.add_string buf p.reset;
      Buffer.contents buf)
    else if (not in_code) && i + 1 < len && s.[i] = '*' && s.[i + 1] = '*' then (
      if in_bold then Buffer.add_string buf p.reset
      else Buffer.add_string buf p.bold;
      loop (i + 2) (not in_bold) in_code)
    else if s.[i] = '`' then (
      if in_code then Buffer.add_string buf p.reset
      else Buffer.add_string buf p.accent;
      loop (i + 1) in_bold (not in_code))
    else (
      Buffer.add_char buf s.[i];
      loop (i + 1) in_bold in_code)
  in
  loop 0 false false

let render_markdown_lines (p : Theme.palette) ~width text =
  let raw_lines = String.split_on_char '\n' text in
  let in_code = ref false in
  let out = ref [] in
  List.iter
    (fun raw ->
      let trimmed = String.trim raw in
      if String.length trimmed >= 3 && String.sub trimmed 0 3 = "```" then (
        in_code := not !in_code;
        if !in_code then
          let lang =
            String.trim (String.sub trimmed 3 (String.length trimmed - 3))
          in
          let label = if lang = "" then "code" else lang in
          out := Printf.sprintf "  %s┌─ %s%s" p.muted (printable label) p.reset :: !out
        else out := Printf.sprintf "  %s└────────%s" p.muted p.reset :: !out)
      else if !in_code then
        List.iter
          (fun wl ->
            out :=
              Printf.sprintf "  %s│%s %s%s%s" p.muted p.reset p.accent wl p.reset
              :: !out)
          (wrap_line ~width:(max 16 (width - 4)) raw)
      else if
        (String.length trimmed >= 2 && String.sub trimmed 0 2 = "# ")
        || (String.length trimmed >= 3 && String.sub trimmed 0 3 = "## ")
        || (String.length trimmed >= 4 && String.sub trimmed 0 4 = "### ")
      then
        List.iter
          (fun wl ->
            out := Printf.sprintf "  %s%s%s%s" p.bold p.accent wl p.reset :: !out)
          (wrap_line ~width trimmed)
      else
        List.iter
          (fun wl ->
            out := Printf.sprintf "  %s" (style_inline p wl) :: !out)
          (wrap_line ~width raw))
    raw_lines;
  List.rev !out

let too_small m = m.cols < 34 || m.rows < 10

let show_always m app =
  not app.denying_with_feedback && m.cols >= 40 && m.rows >= 12 &&
  Option.fold ~none:false ~some:(fun s ->
    List.length (Approval_view.rows ~cols:(m.cols - 3) [s]) <= m.rows - 9) app.always_scope

let frame m lines =
  let buf = Buffer.create 4096 and hitboxes = ref [] in
  Buffer.add_string buf "\x1b[H";
  List.iteri (fun i vl ->
    let row = i+1 in
    List.iter (fun hb -> match m.approval,hb.action with
      | None,_ | Some _,Click_approval _ -> hitboxes := hb :: !hitboxes
      | Some _,_ -> ()) (vl.mk_hitboxes row);
    Buffer.add_string buf "\x1b[2K";
    Buffer.add_string buf (fit_row ~cols:(m.cols-1) vl.text);
    if row < m.rows then Buffer.add_string buf "\r\n") lines;
  {m with hitboxes=List.rev !hitboxes}, Buffer.contents buf

let header m =
  let p = Theme.of_mode m.theme_mode and g = Glyphs.of_tier m.glyph_tier in
  let mode = if m.cols < 68 then "" else "  " ^ g.edit_direct ^ " " ^ printable m.mutation_mode in
  let brand = if m.cols < 50 then g.brand else g.brand ^ " laccolith" in
  let budget = m.cols - cells brand - 12 in
  let provider = printable m.provider_label and model = printable m.model_label in
  let route = if provider="" then shorten ~width:budget model else
    let room = budget - 3 in
    let provider = shorten ~width:(room - min (cells model) (room / 2)) provider in
    provider ^ " · " ^ shorten ~width:(room - cells provider) model in
  let right = if cells route + cells mode <= budget then route ^ mode else route in
  let room = m.cols - cells brand - cells right - 7 in
  let name = shorten ~width:room (printable m.workspace_label) in
  let gap = String.make (max 1 (room-cells name+1)) ' ' in
  Inspection.line (Printf.sprintf "  %s%s%s%s  %s%s%s%s%s"
     p.bold p.accent brand p.reset name gap p.muted right p.reset)

let render_stream m =
  (* Sanitize all data before adding theme escapes, leaving the input model
     untouched. Hitboxes retain original identifiers, not rendered strings. *)
  let original = m in
  let count = Input_parser.count_lines m.composer in
  let composer = if Input_parser.collapse count then Printf.sprintf "[Pasted %d lines]" count
    else tail ~width:(m.cols - 7) (printable m.composer) in
  let m = {m with composer; model_label=printable m.model_label;
    mutation_mode=printable m.mutation_mode; status_flash=Option.map printable m.status_flash;
    evidence=Option.map (fun e -> {e with label=printable e.label;
      receipt_detail=printable e.receipt_detail}) m.evidence} in
  let g = Glyphs.of_tier m.glyph_tier in
  let p = Theme.of_mode m.theme_mode in
  let content_w = max 24 (m.cols - 4) in

  (* 1. Pinned Header *)
  let rule = Inspection.line (p.border ^ "  " ^ Inspection.rule m (m.cols-5) ^ p.reset) in
  let header_lines = header original ::
    (if m.approval <> None then [] else
       Inspection.plan_strip m @ (if m.rows < 16 then [] else [rule])) in

  (* 2. Scrollable Middle Stream *)
  let vlines = ref [] in
  let push ?(mk_hitboxes = fun _ -> []) text =
    vlines := { text; mk_hitboxes } :: !vlines
  in

  List.iter
    (function
      | Chat_user txt ->
          push (Printf.sprintf "  %s%sYou%s" p.bold p.accent p.reset);
          List.iter
            (fun l -> push (Printf.sprintf "  %s" l))
            (List.concat_map (wrap_line ~width:content_w)
               (String.split_on_char '\n' txt));
          push ""
      | Chat_assistant txt ->
          push
            (* A settled reply may predate the current model or provider. *)
            (Printf.sprintf "  %s%s%s Assistant%s" p.bold p.ok g.brand p.reset);
          List.iter push (render_markdown_lines p ~width:content_w (Checklist.compact txt));
          push "")
    m.messages;

  (match m.streaming_reply with
  | Some txt when txt <> "" ->
      push
        (Printf.sprintf "  %s%s%s %s (streaming)%s" p.bold p.accent g.brand
           m.model_label p.reset);
      List.iter push (render_markdown_lines p ~width:content_w txt);
      push ""
  | _ -> ());

  (* Inline Approval Card *)
  (match m.approval with
  | None -> ()
  | Some app ->
      push
        (Printf.sprintf "  %s╭─ Approval required · %s%s" p.border_focus
           (Approval_view.printable app.title) p.reset);
      let preview = Approval_view.rows ~cols:(m.cols - 3) app.preview_lines in
      let scope_lines = match app.always_scope with
        | Some scope when show_always m app -> Approval_view.rows ~cols:(m.cols - 3) [scope]
        | _ -> [] in
      let limit = max 1 (min 8 (m.rows - 8 - List.length scope_lines)) in
      List.iteri (fun i l -> if i < limit then
          push (Printf.sprintf "  %s│%s %s" p.border_focus p.reset l)) preview;
      if List.length preview > limit then push "  │ … more lines: [d] Full diff";
      if scope_lines <> [] then (
          List.iter (fun line -> push ("  │ " ^ line)) scope_lines;
          push ~mk_hitboxes:(fun row -> [{row;col_start=5;col_end=14;action=Click_approval `Always}])
            (Printf.sprintf "  %s│%s %s[a] Always%s  /revoke to clear" p.border_focus p.reset p.accent p.reset));
      if app.denying_with_feedback then
        push
          (Printf.sprintf "  %s│%s Deny reason: %s_" p.border_focus p.reset
             (tail ~width:(m.cols - 20) (printable app.feedback_buf)))
      else if m.cols < 60 then (
        push ~mk_hitboxes:(fun row -> [
          {row;col_start=5;col_end=18;action=Click_approval `Allow};
          {row;col_start=21;col_end=33;action=Click_approval `Diff}])
          "  │ [y] Allow once  [d] Full diff";
        push ~mk_hitboxes:(fun row -> [{row;col_start=5;col_end=12;action=Click_approval `Deny}])
          "  │ [n] Deny  [Esc] Cancel")
      else
        push
          ~mk_hitboxes:(fun btn_row ->
            [
              { row = btn_row; col_start = 5; col_end = 18; action = Click_approval `Allow };
              { row = btn_row; col_start = 21; col_end = 33; action = Click_approval `Diff };
              { row = btn_row; col_start = 36; col_end = 43; action = Click_approval `Deny };
            ])
          (Printf.sprintf
             "  %s│%s %s[y] Allow once%s  %s[d] Full diff%s  %s[n] Deny%s  [Esc] Cancel"
             p.border_focus p.reset p.ok p.reset p.muted p.reset p.err p.reset);
      push
        (Printf.sprintf "  %s╰──────────────────────────────%s" p.border_focus
           p.reset));

  (* Evidence Pill *)
  (match (if m.approval=None then m.evidence else None) with
  | None -> ()
  | Some ev ->
      let color, glyph =
        match ev.status with
        | `Verified -> (p.ok, g.verified)
        | `Validated -> (p.accent, g.validated)
        | `Incomplete -> (p.warn, g.incomplete)
        | `Blocked | `Contradicted -> (p.err, g.stale)
        | `Unavailable -> (p.warn, g.incomplete)
        | `Cancelled -> (p.uncertain, g.uncertain)
        | `Stale -> (p.err, g.stale)
        | `Uncertain -> (p.uncertain, g.uncertain)
      in
      push
        ~mk_hitboxes:(fun er ->
          [ { row = er; col_start = 1; col_end = m.cols; action = Click_evidence } ])
        (Printf.sprintf "  %s[%s %s]%s" color glyph ev.label p.reset);
      if ev.expanded then
        List.iter (fun l -> push (Printf.sprintf "  %s%s%s" p.muted l p.reset))
          (wrap ~words:false ~width:content_w ev.receipt_detail));

  let stream = List.rev !vlines in
  vlines := [];

  Option.iter (fun picker ->
    let title, active, details, click = match picker with
      | Models -> "Models", original.model_label, m.model_details, (fun id -> Click_model id)
      | Providers routes -> "Providers", original.provider_label, routes, (fun id -> Click_provider id) in
    let matches = picker_matches m in
    let total = List.length matches in
    let window_size = max 1 (min 10 (m.rows - 9)) in
    let start_idx =
      if m.picker_selected >= window_size then m.picker_selected - window_size + 1
      else 0
    in
    push
      (Printf.sprintf "  %s╭─ %s (%d matching): %s_%s" p.border_focus title total
         (tail ~width:(m.cols - 29) (printable m.picker_query)) p.reset);
    if total = 0 then
      push
        (Printf.sprintf "  %s│%s %sNo matches%s"
           p.border_focus p.reset p.muted p.reset)
    else
      matches
      |> List.iteri (fun idx id ->
             if idx >= start_idx && idx < start_idx + window_size then
               let is_sel = idx = m.picker_selected in
               let is_cur = id = active in
               let marker = if is_sel then "▸" else " " in
               let cur_tag = if is_cur then " (active)" else "" in
               let detail = Option.value ~default:"" (List.assoc_opt id details) in
               let color = if is_sel then p.bold ^ p.accent else "" in
               push
                 ~mk_hitboxes:(fun mr ->
                   [
                     {
                       row = mr;
                       col_start = 3;
                       col_end = m.cols;
                       action = click id;
                     };
                   ])
                 (Printf.sprintf "  %s│%s %s%s %s%s%s%s" p.border_focus p.reset
                    color marker (printable id) cur_tag
                    (if detail = "" then "" else " · " ^ printable detail) p.reset));
    push
      (Printf.sprintf "  %s╰─ ↑/↓  Enter switch  Esc back%s"
         p.border_focus p.reset)) m.picker;

  if m.palette_open then (
    let matches = filter_commands m.palette_query in
    let total = List.length matches in
    let index = Option.value ~default:0 m.palette_selected in
    let size = min 5 (max 1 (m.rows / 4 - 1)) in
    push (Printf.sprintf "  %sCommands  %d%s  %s_%s" p.accent total p.reset
      (tail ~width:(m.cols-21) (printable m.palette_query)) p.reset);
    if provider_argument m.palette_query then
      push "  Enter to switch for this session"
    else if total=0 then push "  No matches" else
    Inspection.window ~size ~index matches |> List.iter (fun (i,(cmd,desc)) ->
      let active = Some i = m.palette_selected in
      let rail = if active then g.rail_active else g.rail_settled in
      push ~mk_hitboxes:(fun row -> [{row;col_start=3;col_end=m.cols-1;action=Click_command cmd}])
        (Printf.sprintf "  %s%s %-11s%s %s%s%s"
          (if active then p.accent ^ p.bold else p.muted) rail cmd p.reset p.muted desc p.reset));
    push (Printf.sprintf "  %sUp/Down pick  Enter  Esc back%s" p.muted p.reset));

  (* 3. Pinned Footer (status flash + composer + HUD) *)
  let footer_lines = if m.approval <> None then [] else
    let label, limit = match selected_limit m with
      | Some (Context_window n) -> "ctx", format_tokens n
      | Some (Estimated_window n) -> "ctx", "~" ^ format_tokens n
      | Some (Input_limit n) -> "input", format_tokens n
      | None -> "ctx", "?" in
    let flash =
      match m.status_flash with
      | Some msg -> [ Printf.sprintf "  %s· %s%s" p.muted msg p.reset ]
      | None -> []
    in
    let composer = Printf.sprintf "  %s%s%s %s_" p.accent g.prompt p.reset m.composer in
    let usage = Printf.sprintf "%s %s/%s (%s cached)" label
        (Option.fold ~none:"?" ~some:format_tokens m.used_tokens) limit
        (match m.cache_hit_pct with Some pct -> Printf.sprintf "%d%%" pct | None -> "?") in
    let usage = match m.cost_usd with None -> usage
      | Some cost -> Printf.sprintf "%s · $%.2f" usage cost in
    let trust = if m.workspace_trusted then "trusted" else "tools off: /trust" in
    let journal = "Ctrl+B Journal" in
    let palette = trust ^ "   ^K palette" in
    let variants = [palette,"   ^C quit";palette,"";trust,""] in
    let space = m.cols - cells usage - 5 in
    let controls,link = match List.find_opt (fun (left,right) ->
        cells left+cells journal+cells right+5<=space) variants with
      | Some (left,right) -> left ^ "   " ^ journal ^ right,Some (cells left+3)
      | None -> (if cells trust+2<=space then trust else ""),None in
    let pad = max 0 (space-cells controls) in
    let mk_hitboxes row = match link with
      | Some i ->
          let col_start = 3+cells usage+pad+i in
          [{row;col_start;col_end=col_start+cells journal-1;action=Click_journal}]
      | None -> [] in
    let hud = Inspection.line ~mk_hitboxes ("  " ^ p.muted ^ usage ^ String.make pad ' ' ^
      controls ^ p.reset) in
    if m.palette_open then List.rev !vlines
    else if m.picker<>None then List.rev !vlines @ List.map Inspection.line flash
    else List.map Inspection.line flash @
      (if m.cards <> [] then Inspection.commands_strip m else if m.rows>=16 then [rule] else []) @
      [Inspection.line composer;hud]
  in
  let height = m.rows - List.length header_lines - List.length footer_lines in
  let max_scroll = max 0 (List.length stream - height) in
  let first = if m.auto_scroll || m.approval<>None then max_scroll
    else min max_scroll (max 0 m.scroll_offset) in
  let visible = List.filteri (fun i _ -> i>=first && i<first+height) stream in
  let pad = List.init (max 0 (height-List.length visible)) (fun _ -> Inspection.line "") in
  let original =
    if m.approval<>None || m.picker<>None || m.palette_open then original
    else {original with scroll_offset=first; auto_scroll=first=max_scroll} in
  frame original (header_lines @ visible @ pad @ footer_lines)

let render m =
  if too_small m then
    let notice = fit_row ~cols:(max 0 (m.cols - 1)) "Resize to 34x10; Esc cancels" in
    {m with hitboxes=[]}, "\x1b[H\x1b[2J" ^ notice
  else match m.approval, m.review_offset with
  | Some a, Some offset ->
      let first, frame = Approval_view.page ~cols:m.cols ~height:m.rows ~offset
          ~title:a.title a.preview_lines in
      {m with hitboxes=[]; review_offset=Some first}, frame
  | None, _ when m.panel <> None ->
      let m, lines = Inspection.render m (Option.get m.panel) in
      frame m (header m :: lines)
  | _ -> render_stream m
