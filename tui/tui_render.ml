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

let render_stream m =
  (* Sanitize all data before adding theme escapes, leaving the input model
     untouched. Hitboxes retain original identifiers, not rendered strings. *)
  let original = m in
  let lines = List.map printable in
  let count = Input_parser.count_lines m.composer in
  let composer = if Input_parser.collapse count then Printf.sprintf "[Pasted %d lines]" count
    else tail ~width:(m.cols - 7) (printable m.composer) in
  let m = {m with composer; workspace_label=printable m.workspace_label;
    session_label=printable m.session_label; mutation_mode=printable m.mutation_mode;
    model_label=printable m.model_label; status_flash=Option.map printable m.status_flash;
    timeline_lines=lines m.timeline_lines; changes_lines=lines m.changes_lines;
    workspace_lines=lines m.workspace_lines; palette_query=printable m.palette_query;
    evidence=Option.map (fun e -> {e with label=printable e.label;
      receipt_detail=printable e.receipt_detail}) m.evidence} in
  let g = Glyphs.of_tier m.glyph_tier in
  let p = Theme.of_mode m.theme_mode in
  let content_w = max 24 (m.cols - 4) in

  (* 1. Pinned Header *)
  let header_lines =
    [
      Printf.sprintf "%s%s %s laccolith · %s%s  %s%s · %s %s%s" p.bold p.accent
        g.brand m.workspace_label p.reset p.muted m.model_label g.edit_direct
        m.mutation_mode p.reset;
    ] @ if m.rows < 16 || m.approval <> None then [] else [
      Printf.sprintf "%s%s%s" p.border
        (String.make (max 10 (min 80 (m.cols - 2))) '-')
        p.reset;
    ]
  in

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
            (Printf.sprintf "  %s%s%s %s%s" p.bold p.ok g.brand m.model_label
               p.reset);
          List.iter push (render_markdown_lines p ~width:content_w txt);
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

  (* Tool cards with clickable hitboxes + optional OSC 8 file links *)
  List.iter
    (fun (card : tool_card) ->
      let chev = if card.expanded then g.chevron_open else g.chevron_closed in
      let icon =
        match card.kind with
        | `Read -> g.tool_read
        | `Search -> g.tool_search
        | `Edit -> g.edit_direct
        | `Shell -> g.tool_shell
      in
      let summary_rendered =
        match card.file_uri with
        | Some uri -> osc8_link ~mode:m.theme_mode ~uri ~label:card.summary
        | None -> printable card.summary
      in
      push
        ~mk_hitboxes:(fun r ->
          [
            {
              row = r;
              col_start = 1;
              col_end = m.cols;
              action = Click_card card.id;
            };
          ])
        (Printf.sprintf "  %s%s%s %s %s %s%s" p.border g.rail_settled p.reset
           chev icon summary_rendered p.reset);
      if card.expanded then
        List.iter (fun l -> push
          (Printf.sprintf "  %s%s%s %s%s%s" p.border g.rail_settled p.reset
             p.muted l p.reset)) (wrap ~words:false ~width:(content_w - 1) card.detail))
    m.cards;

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

  (* Inspector Drawer strip when open *)
  if m.drawer_open && m.approval = None then (
    push "";
    let tab_s t label =
      if m.active_tab = t then
        Printf.sprintf "%s%s[%s]%s" p.bold p.accent label p.reset
      else Printf.sprintf "%s %s %s" p.muted label p.reset
    in
    let tabs = [Tab_timeline,"Timeline";Tab_changes,"Changes";
                Tab_evidence,"Evidence";Tab_workspace,"Workspace"] in
    if m.cols < 50 then
      push (Printf.sprintf "  %s  Tab: next" (tab_s m.active_tab (List.assoc m.active_tab tabs)))
    else
      push ~mk_hitboxes:(fun row ->
        snd (List.fold_left_map (fun first (tab,label) ->
          let last = first + String.length label + 1 in
          last + 2, {row;col_start=first;col_end=last;action=Click_tab tab}) 3 tabs))
        ("  " ^ String.concat " " (List.map (fun (tab,label) -> tab_s tab label) tabs));
    let tab_body =
      match m.active_tab with
      | Tab_timeline ->
          if m.timeline_lines = [] then [ "(no journal events yet)" ]
          else m.timeline_lines
      | Tab_changes ->
          if m.changes_lines = [] then [ "(no file edit receipts in this session)" ]
          else m.changes_lines
      | Tab_evidence -> (
          match m.evidence with
          | Some ev -> [ ev.label; ev.receipt_detail ]
          | None -> [ "(unverified — run /verify to produce a receipt)" ])
      | Tab_workspace ->
          if m.workspace_lines = [] then
            [
              Printf.sprintf "workspace=%s session=%s mode=%s" m.workspace_label
                m.session_label m.mutation_mode;
            ]
          else m.workspace_lines
    in
    List.iter
      (fun l -> push (Printf.sprintf "  %s│%s %s%s%s" p.border p.reset p.muted l p.reset))
      (List.concat_map (wrap ~words:false ~width:(content_w - 1)) tab_body));

  (* Interactive /models Picker Overlay *)
  if m.models_picker_open then (
    let matches = filter_models m.models_query m.available_models in
    let total = List.length matches in
    let window_size = max 1 (min 10 (m.rows - 9)) in
    let start_idx =
      if m.models_selected >= window_size then m.models_selected - window_size + 1
      else 0
    in
    push "";
    push
      (Printf.sprintf "  %s╭─ Models (%d matching): %s_%s" p.border_focus total
         (printable m.models_query) p.reset);
    if total = 0 then
      push
        (Printf.sprintf "  %s│%s %s(no models loaded or matching)%s"
           p.border_focus p.reset p.muted p.reset)
    else
      matches
      |> List.iteri (fun idx id ->
             if idx >= start_idx && idx < start_idx + window_size then
               let is_sel = idx = m.models_selected in
               let is_cur = id = m.model_label in
               let marker = if is_sel then "▸" else " " in
               let cur_tag = if is_cur then " (active)" else "" in
               let detail = Option.value ~default:"" (List.assoc_opt id m.model_details) in
               let color = if is_sel then p.bold ^ p.accent else "" in
               push
                 ~mk_hitboxes:(fun mr ->
                   [
                     {
                       row = mr;
                       col_start = 3;
                       col_end = m.cols;
                       action = Click_model id;
                     };
                   ])
                 (Printf.sprintf "  %s│%s %s%s %s%s%s%s" p.border_focus p.reset
                    color marker (printable id) (if detail = "" then "" else " · " ^ printable detail)
                    cur_tag p.reset));
    push
      (Printf.sprintf "  %s╰─ [↑/↓ select · Enter switch · Esc close]%s"
         p.border_focus p.reset));

  (* Fuzzy Slash Command Palette *)
  if m.palette_open then (
    push "";
    push
      (Printf.sprintf "  %s╭─ Commands: %s_%s" p.border_focus m.palette_query
         p.reset);
    List.iter
      (fun (cmd, desc) ->
        push
          (Printf.sprintf "  %s│%s %s%-12s%s %s%s%s" p.border_focus p.reset
             p.accent cmd p.reset p.muted desc p.reset))
      (filter_commands m.palette_query);
    push
      (Printf.sprintf "  %s╰──────────────────────────────%s" p.border_focus
         p.reset));

  (* 3. Pinned Footer (status flash + composer + HUD) *)
  let footer_lines = if m.approval <> None then [] else
    let label, limit = match selected_limit m with
      | Some (Context_window n) -> "ctx", format_tokens n
      | Some (Input_limit n) -> "input", format_tokens n
      | None -> "ctx", "?" in
    let flash =
      match m.status_flash with
      | Some msg -> [ Printf.sprintf "  %s· %s%s" p.muted msg p.reset ]
      | None -> []
    in
    flash @ (if m.rows < 16 then [] else [
        Printf.sprintf "%s%s%s" p.border
          (String.make (max 10 (min 80 (m.cols - 2))) '-')
          p.reset;
      ]) @ [
        Printf.sprintf "  %s%s%s %s_" p.accent g.prompt p.reset m.composer;
        Printf.sprintf
          "  %s%s %s/%s (%s cached) · %s · %s · %s · [^K cmds · ^B drawer · Tab next · ^C quit]%s"
          p.muted label (Option.fold ~none:"?" ~some:format_tokens m.used_tokens) limit
          (match m.cache_hit_pct with Some pct -> Printf.sprintf "%d%%" pct | None -> "?")
          (match m.cost_usd with Some cost -> Printf.sprintf "$%.2f" cost | None -> "cost unknown")
          m.mutation_mode (if m.workspace_trusted then "workspace trusted" else "tools off: /trust") p.reset;
      ]
  in

  let body_all = List.rev !vlines in
  let total_body = List.length body_all in
  let header_h = List.length header_lines in
  let footer_h = List.length footer_lines in
  let viewport_h = m.rows - header_h - footer_h in
  let max_scroll = max 0 (total_body - viewport_h) in
  let eff_scroll =
    if m.auto_scroll || m.approval <> None then max_scroll
    else max 0 (min max_scroll m.scroll_offset)
  in
  let at_bottom = eff_scroll >= max_scroll in

  let visible_body =
    body_all
    |> List.filteri (fun i _ -> i >= eff_scroll && i < eff_scroll + viewport_h)
  in

  let buf = Buffer.create 4096 in
  let hitboxes = ref [] in
  let row = ref 1 in
  let emit s =
    (* A final CRLF at the bottom scrolls the entire frame, including the
       mouse targets. Clear before writing to keep the last cell intact. *)
    Buffer.add_string buf "\x1b[2K";
    Buffer.add_string buf (fit_row ~cols:(m.cols - 1) s);
    if !row < m.rows then Buffer.add_string buf "\r\n";
    incr row
  in
  Buffer.add_string buf "\x1b[H";
  List.iter emit header_lines;
  List.iter
    (fun vl ->
      let cur_r = !row in
      List.iter (fun hb -> match m.approval,hb.action with
        | None,_ | Some _,Click_approval _ -> hitboxes := hb :: !hitboxes
        | Some _,_ -> ()) (vl.mk_hitboxes cur_r);
      let line_txt =
        if m.hover_row = Some cur_r then p.hover_bg ^ vl.text ^ p.reset
        else vl.text
      in
      emit line_txt)
    visible_body;
  (* Pad remaining viewport rows so footer stays pinned at bottom *)
  let pad = viewport_h - List.length visible_body in
  for _ = 1 to max 0 pad do
    emit ""
  done;
  List.iter emit footer_lines;
  ( {
      original with
      hitboxes = List.rev !hitboxes;
      scroll_offset = eff_scroll;
      auto_scroll = at_bottom;
    },
    Buffer.contents buf )

let render m =
  if too_small m then
    let notice = fit_row ~cols:(max 0 (m.cols - 1)) "Resize to 34x10; Esc cancels" in
    {m with hitboxes=[]}, "\x1b[H\x1b[2J" ^ notice
  else match m.approval, m.review_offset with
  | Some a, Some offset ->
      let first, frame = Approval_view.page ~cols:m.cols ~height:m.rows ~offset
          ~title:a.title a.preview_lines in
      {m with hitboxes=[]; review_offset=Some first}, frame
  | _ -> render_stream m
