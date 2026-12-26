type inspector_tab =
  | Tab_timeline
  | Tab_changes
  | Tab_evidence
  | Tab_workspace

type tool_card = {
  id : string;
  kind : [ `Read | `Search | `Edit | `Shell ];
  summary : string;
  detail : string;
  file_uri : string option;
  expanded : bool;
}

type approval_prompt = {
  call_id : string;
  title : string;
  preview_lines : string list;
  denying_with_feedback : bool;
  feedback_buf : string;
}

type evidence_badge = {
  status : [ `Verified | `Validated | `Incomplete | `Stale | `Uncertain ];
  label : string;
  receipt_detail : string;
  expanded : bool;
}

type hitbox_action =
  | Click_card of string
  | Click_tab of inspector_tab
  | Click_approval of [ `Allow | `Always | `Diff | `Deny ]
  | Click_evidence
  | Click_model of string

type hitbox = {
  row : int;
  col_start : int;
  col_end : int;
  action : hitbox_action;
}

type chat_message =
  | Chat_user of string
  | Chat_assistant of string

type pending_action =
  | Action_open_models
  | Action_undo
  | Action_verify
  | Action_rewind
  | Action_fork
  | Action_worktree
  | Action_publish
  | Action_discard
  | Action_shell_escape of string

type approval_decision =
  | Decision_allow
  | Decision_always
  | Decision_deny of string

type model = {
  cols : int;
  rows : int;
  glyph_tier : Glyphs.tier;
  theme_mode : Theme.mode;
  workspace_label : string;
  session_label : string;
  model_label : string;
  mutation_mode : string;
  ctx_used_k : int;
  ctx_max_k : int;
  cache_hit_pct : int;
  cost_usd : float;
  drawer_open : bool;
  active_tab : inspector_tab;
  timeline_lines : string list;
  changes_lines : string list;
  workspace_lines : string list;
  palette_open : bool;
  palette_query : string;
  models_picker_open : bool;
  available_models : string list;
  models_query : string;
  models_selected : int;
  composer : string;
  messages : chat_message list;
  pending_prompt : string option;
  pending_action : pending_action option;
  approval_decision : approval_decision option;
  streaming_reply : string option;
  cards : tool_card list;
  approval : approval_prompt option;
  evidence : evidence_badge option;
  hover_row : int option;
  scroll_offset : int;
  auto_scroll : bool;
  status_flash : string option;
  quit_requested : bool;
  hitboxes : hitbox list;
}

let slash_commands =
  [
    ("/models", "Browse and switch provider models interactively");
    ("/plan", "Create a typed execution plan");
    ("/verify", "Run admitted project verification checks");
    ("/undo", "Safely roll back last guarded edit via CAS preimage");
    ("/rewind", "Rewind session to an earlier checkpoint");
    ("/fork", "Branch session from current checkpoint");
    ("/review", "Inspect current postimages and evidence");
    ("/replay", "Replay recorded journal events without live effects");
    ("/trust", "Inspect or pin workspace trust policy");
    ("/worktree", "Switch to isolated Git worktree mutation mode");
    ("/publish", "Review diff and publish isolated worktree back to base repo");
    ("/discard", "Discard isolated worktree and return to direct-guarded mode");
    ("/provider", "Inspect active BYOK route and capabilities");
    ("/memory", "Inspect governed memory records");
  ]

let create ~cols ~rows ~workspace_label ~model_label =
  {
    cols;
    rows;
    glyph_tier = Unicode;
    theme_mode = Obsidian;
    workspace_label;
    session_label = "live";
    model_label;
    mutation_mode = "direct-guarded";
    ctx_used_k = 12;
    ctx_max_k = 200;
    cache_hit_pct = 86;
    cost_usd = 0.01;
    drawer_open = cols >= 140;
    active_tab = Tab_timeline;
    timeline_lines = [];
    changes_lines = [];
    workspace_lines = [];
    palette_open = false;
    palette_query = "";
    models_picker_open = false;
    available_models = [];
    models_query = "";
    models_selected = 0;
    composer = "";
    messages = [];
    pending_prompt = None;
    pending_action = None;
    approval_decision = None;
    streaming_reply = None;
    cards =
      [
        {
          id = "c1";
          kind = `Read;
          summary = "read lib/types.ml:1-80 (2.1KB)";
          detail = "  sha256: blake256 verified · cap minted (gen 0)";
          file_uri = None;
          expanded = false;
        };
        {
          id = "c2";
          kind = `Shell;
          summary = "run dune runtest (74 passed, 0.2s)";
          detail = "  cleanup_observed=true · exit=0 · fresh receipt #r-74";
          file_uri = None;
          expanded = false;
        };
      ];
    approval = None;
    evidence =
      Some
        {
          status = `Verified;
          label = "verified · dune runtest (74/74) · fresh";
          receipt_detail =
            "  engine=dune · cleanup=observed · stale=false · skipped=0";
          expanded = false;
        };
    hover_row = None;
    scroll_offset = 0;
    auto_scroll = true;
    status_flash = None;
    quit_requested = false;
    hitboxes = [];
  }

let contains_ci ~needle ~hay =
  let q = String.lowercase_ascii needle in
  let h = String.lowercase_ascii hay in
  let qlen = String.length q in
  let hlen = String.length h in
  if qlen = 0 then true
  else
    let rec loop i =
      if i + qlen > hlen then false
      else if String.sub h i qlen = q then true
      else loop (i + 1)
    in
    loop 0

let filter_commands query =
  let q = String.trim query in
  if q = "" then slash_commands
  else
    List.filter
      (fun (cmd, desc) -> contains_ci ~needle:q ~hay:(cmd ^ " " ^ desc))
      slash_commands

let filter_models query models =
  let q = String.trim query in
  if q = "" then models
  else List.filter (fun id -> contains_ci ~needle:q ~hay:id) models

(* Word-wrap a single line to at most [width] characters, preserving words when possible *)
let wrap_line ~width line =
  let w = max 16 width in
  let len = String.length line in
  if len <= w then [ line ]
  else
    let rec split start acc =
      if start >= len then List.rev acc
      else if len - start <= w then
        List.rev (String.sub line start (len - start) :: acc)
      else
        let rec find_space i =
          if i <= start then None
          else if line.[i] = ' ' then Some i
          else find_space (i - 1)
        in
        match find_space (start + w) with
        | Some sp ->
            let chunk = String.sub line start (sp - start) in
            split (sp + 1) (chunk :: acc)
        | None ->
            let chunk = String.sub line start w in
            split (start + w) (chunk :: acc)
    in
    split 0 []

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
          out := Printf.sprintf "  %s┌─ %s%s" p.muted label p.reset :: !out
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

let osc8_link ~mode ~uri ~label =
  match mode with
  | Theme.No_color -> label
  | _ -> Printf.sprintf "\x1b]8;;%s\x1b\\%s\x1b]8;;\x1b\\" uri label

let toggle_card id cards =
  List.map
    (fun (c : tool_card) ->
      if c.id = id then { c with expanded = not c.expanded } else c)
    cards

let execute_slash_command m cmd =
  match cmd with
  | "/models" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        models_picker_open = true;
        models_query = "";
        models_selected = 0;
        pending_action =
          (if m.available_models = [] then Some Action_open_models else None);
        status_flash = Some "Select a model (type to filter, Enter to switch)";
      }
  | "/undo" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_undo;
        status_flash = Some "Running /undo...";
      }
  | "/verify" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_verify;
        status_flash = Some "Running /verify...";
      }
  | "/rewind" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_rewind;
        status_flash = Some "Rewinding last turn...";
      }
  | "/fork" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_fork;
        status_flash = Some "Forking session from current checkpoint...";
      }
  | "/worktree" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_worktree;
        status_flash = Some "Creating isolated Git worktree...";
      }
  | "/publish" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_publish;
        status_flash = Some "Inspecting worktree diff for publication...";
      }
  | "/discard" ->
      {
        m with
        palette_open = false;
        palette_query = "";
        pending_action = Some Action_discard;
        status_flash = Some "Discarding isolated worktree...";
      }
  | other ->
      {
        m with
        palette_open = false;
        palette_query = "";
        status_flash = Some ("Selected " ^ other);
      }

let apply_hitbox_action m = function
  | Click_card id -> { m with cards = toggle_card id m.cards }
  | Click_tab tab -> { m with active_tab = tab; drawer_open = true }
  | Click_evidence -> (
      match m.evidence with
      | Some e -> { m with evidence = Some { e with expanded = not e.expanded } }
      | None -> m)
  | Click_model id ->
      {
        m with
        model_label = id;
        models_picker_open = false;
        models_query = "";
        models_selected = 0;
        status_flash = Some ("Switched model to " ^ id);
      }
  | Click_approval act -> (
      match (m.approval, act) with
      | None, _ -> m
      | Some _, `Allow ->
          {
            m with
            approval = None;
            approval_decision = Some Decision_allow;
            status_flash = Some "Allowed once";
          }
      | Some _, `Always ->
          {
            m with
            approval = None;
            approval_decision = Some Decision_always;
            status_flash = Some "Saved AST-safe workspace allow rule";
          }
      | Some _, `Diff ->
          { m with drawer_open = true; active_tab = Tab_changes }
      | Some a, `Deny ->
          { m with approval = Some { a with denying_with_feedback = true } })

let handle_event m (ev : Input_parser.event) =
  match ev with
  | Key_ctrl 'c' | Key_ctrl 'q' -> { m with quit_requested = true }
  | Key_ctrl 'b' -> { m with drawer_open = not m.drawer_open }
  | Key_ctrl 'k' ->
      {
        m with
        palette_open = not m.palette_open;
        palette_query = "";
        models_picker_open = false;
      }
  | Key_ctrl 'o' ->
      let any_collapsed =
        List.exists (fun (c : tool_card) -> not c.expanded) m.cards
      in
      {
        m with
        cards =
          List.map
            (fun (c : tool_card) -> { c with expanded = any_collapsed })
            m.cards;
      }
  | Key_esc ->
      if m.models_picker_open then
        {
          m with
          models_picker_open = false;
          models_query = "";
          models_selected = 0;
        }
      else if m.palette_open then
        { m with palette_open = false; palette_query = "" }
      else
        (match m.approval with
        | Some a when a.denying_with_feedback ->
            { m with approval = Some { a with denying_with_feedback = false } }
        | _ -> { m with status_flash = Some "Cancelled / idle" })
  | Key_up when m.models_picker_open ->
      { m with models_selected = max 0 (m.models_selected - 1) }
  | Key_down when m.models_picker_open ->
      let matches = filter_models m.models_query m.available_models in
      let max_idx = max 0 (List.length matches - 1) in
      { m with models_selected = min max_idx (m.models_selected + 1) }
  | Mouse { kind = Move; row; _ } -> { m with hover_row = Some row }
  | Mouse { kind = Press; button = Wheel_up; _ } ->
      {
        m with
        scroll_offset = max 0 (m.scroll_offset - 2);
        auto_scroll = false;
      }
  | Mouse { kind = Press; button = Wheel_down; _ } ->
      { m with scroll_offset = m.scroll_offset + 2 }
  | Mouse { kind = Press; button = Left; col; row } -> (
      match
        List.find_opt
          (fun hb -> hb.row = row && col >= hb.col_start && col <= hb.col_end)
          m.hitboxes
      with
      | Some hb -> apply_hitbox_action m hb.action
      | None -> m)
  | Paste { text; line_count; collapsed } ->
      let inserted =
        if collapsed then Printf.sprintf "[Pasted %d lines] " line_count
        else text
      in
      { m with composer = m.composer ^ inserted }
  | Key_backspace ->
      if m.models_picker_open then
        let len = String.length m.models_query in
        let q =
          if len > 0 then String.sub m.models_query 0 (len - 1) else ""
        in
        { m with models_query = q; models_selected = 0 }
      else if m.palette_open then
        let len = String.length m.palette_query in
        let q =
          if len > 0 then String.sub m.palette_query 0 (len - 1) else ""
        in
        { m with palette_query = q }
      else
        (match m.approval with
        | Some a when a.denying_with_feedback ->
            let len = String.length a.feedback_buf in
            let fb =
              if len > 0 then String.sub a.feedback_buf 0 (len - 1) else ""
            in
            { m with approval = Some { a with feedback_buf = fb } }
        | _ ->
            let len = String.length m.composer in
            let comp =
              if len > 0 then String.sub m.composer 0 (len - 1) else ""
            in
            { m with composer = comp })
  | Key_enter ->
      if m.models_picker_open then
        let matches = filter_models m.models_query m.available_models in
        match List.nth_opt matches m.models_selected with
        | Some chosen ->
            {
              m with
              model_label = chosen;
              models_picker_open = false;
              models_query = "";
              models_selected = 0;
              status_flash = Some ("Switched model to " ^ chosen);
            }
        | None -> { m with models_picker_open = false }
      else if m.palette_open then
        match filter_commands m.palette_query with
        | (cmd, _) :: _ -> execute_slash_command m cmd
        | [] -> { m with palette_open = false }
      else
        (match m.approval with
        | Some a when a.denying_with_feedback ->
            {
              m with
              approval = None;
              approval_decision = Some (Decision_deny a.feedback_buf);
              status_flash =
                Some ("Denied with feedback: " ^ a.feedback_buf);
            }
        | _ ->
            let trimmed = String.trim m.composer in
            if trimmed = "" then m
            else if trimmed = "/models" then
              execute_slash_command { m with composer = "" } "/models"
            else if trimmed = "/undo" then
              execute_slash_command { m with composer = "" } "/undo"
            else if trimmed = "/verify" then
              execute_slash_command { m with composer = "" } "/verify"
            else if trimmed = "/rewind" then
              execute_slash_command { m with composer = "" } "/rewind"
            else if trimmed = "/fork" then
              execute_slash_command { m with composer = "" } "/fork"
            else if trimmed = "/worktree" then
              execute_slash_command { m with composer = "" } "/worktree"
            else if trimmed = "/publish" then
              execute_slash_command { m with composer = "" } "/publish"
            else if trimmed = "/discard" then
              execute_slash_command { m with composer = "" } "/discard"
            else if String.length trimmed > 1 && trimmed.[0] = '!' then
              let cmd =
                String.trim (String.sub trimmed 1 (String.length trimmed - 1))
              in
              {
                m with
                composer = "";
                pending_action = Some (Action_shell_escape cmd);
                status_flash = Some ("Running !" ^ cmd);
              }
            else if
              String.length trimmed > 7 && String.sub trimmed 0 7 = "/model "
            then
              let new_model =
                String.trim (String.sub trimmed 7 (String.length trimmed - 7))
              in
              {
                m with
                composer = "";
                model_label = new_model;
                status_flash = Some ("Switched model to " ^ new_model);
              }
            else
              {
                m with
                composer = "";
                messages = m.messages @ [ Chat_user trimmed ];
                pending_prompt = Some trimmed;
                streaming_reply = Some "";
                auto_scroll = true;
                status_flash = Some "Streaming...";
              })
  | Key_char c ->
      if m.models_picker_open then
        {
          m with
          models_query = m.models_query ^ String.make 1 c;
          models_selected = 0;
        }
      else if m.palette_open then
        { m with palette_query = m.palette_query ^ String.make 1 c }
      else
        (match m.approval with
        | Some a when a.denying_with_feedback ->
            {
              m with
              approval =
                Some { a with feedback_buf = a.feedback_buf ^ String.make 1 c };
            }
        | Some _ when m.composer = "" && c = 'y' ->
            apply_hitbox_action m (Click_approval `Allow)
        | Some _ when m.composer = "" && c = 'a' ->
            apply_hitbox_action m (Click_approval `Always)
        | Some _ when m.composer = "" && c = 'd' ->
            apply_hitbox_action m (Click_approval `Diff)
        | Some _ when m.composer = "" && c = 'n' ->
            apply_hitbox_action m (Click_approval `Deny)
        | _ ->
            if m.composer = "" && c = '/' then
              { m with palette_open = true; palette_query = "" }
            else { m with composer = m.composer ^ String.make 1 c })
  | _ -> m

type virtual_line = {
  text : string;
  mk_hitboxes : int -> hitbox list;
}

let render m =
  let g = Glyphs.of_tier m.glyph_tier in
  let p = Theme.of_mode m.theme_mode in
  let content_w = max 24 (m.cols - 4) in

  (* 1. Pinned Header *)
  let header_lines =
    [
      Printf.sprintf "%s%s %s laccolith · %s%s  %s%s · %s %s%s" p.bold p.accent
        g.brand m.workspace_label p.reset p.muted m.model_label g.edit_direct
        m.mutation_mode p.reset;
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
        | None -> card.summary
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
        push
          (Printf.sprintf "  %s%s%s %s%s%s" p.border g.rail_settled p.reset
             p.muted card.detail p.reset))
    m.cards;

  (* Inline Approval Card *)
  (match m.approval with
  | None -> ()
  | Some app ->
      push
        (Printf.sprintf "  %s╭─ Approval required · %s%s" p.border_focus
           app.title p.reset);
      List.iter
        (fun l -> push (Printf.sprintf "  %s│%s %s" p.border_focus p.reset l))
        app.preview_lines;
      if app.denying_with_feedback then
        push
          (Printf.sprintf "  %s│%s Deny reason: %s_" p.border_focus p.reset
             app.feedback_buf)
      else
        push
          ~mk_hitboxes:(fun btn_row ->
            [
              { row = btn_row; col_start = 4; col_end = 18; action = Click_approval `Allow };
              { row = btn_row; col_start = 20; col_end = 33; action = Click_approval `Always };
              { row = btn_row; col_start = 35; col_end = 48; action = Click_approval `Diff };
              { row = btn_row; col_start = 50; col_end = 60; action = Click_approval `Deny };
            ])
          (Printf.sprintf
             "  %s│%s %s[y] Allow once%s  %s[a] Always%s  %s[d] Full diff%s  %s[n] Deny%s"
             p.border_focus p.reset p.ok p.reset p.accent p.reset p.muted
             p.reset p.err p.reset);
      push
        (Printf.sprintf "  %s╰──────────────────────────────%s" p.border_focus
           p.reset));

  (* Evidence Pill *)
  (match m.evidence with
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
        push (Printf.sprintf "  %s%s%s" p.muted ev.receipt_detail p.reset));

  (* Inspector Drawer strip when open *)
  if m.drawer_open then (
    push "";
    let tab_s t label =
      if m.active_tab = t then
        Printf.sprintf "%s%s[%s]%s" p.bold p.accent label p.reset
      else Printf.sprintf "%s %s %s" p.muted label p.reset
    in
    push
      ~mk_hitboxes:(fun tr ->
        [
          { row = tr; col_start = 3; col_end = 13; action = Click_tab Tab_timeline };
          { row = tr; col_start = 15; col_end = 24; action = Click_tab Tab_changes };
          { row = tr; col_start = 26; col_end = 36; action = Click_tab Tab_evidence };
          { row = tr; col_start = 38; col_end = 49; action = Click_tab Tab_workspace };
        ])
      (Printf.sprintf "  %s %s %s %s"
         (tab_s Tab_timeline "Timeline")
         (tab_s Tab_changes "Changes")
         (tab_s Tab_evidence "Evidence")
         (tab_s Tab_workspace "Workspace"));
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
      tab_body);

  (* Interactive /models Picker Overlay *)
  if m.models_picker_open then (
    let matches = filter_models m.models_query m.available_models in
    let total = List.length matches in
    let window_size = 10 in
    let start_idx =
      if m.models_selected >= window_size then m.models_selected - window_size + 1
      else 0
    in
    push "";
    push
      (Printf.sprintf "  %s╭─ Models (%d matching): %s_%s" p.border_focus total
         m.models_query p.reset);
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
                 (Printf.sprintf "  %s│%s %s%s %s%s%s" p.border_focus p.reset
                    color marker id cur_tag p.reset));
    push
      (Printf.sprintf "  %s╰─ [↑/↓ select · Enter switch · Esc close]%s"
         p.border_focus p.reset));

  (* Fuzzy Slash Command Palette *)
  if m.palette_open then (
    push "";
    push
      (Printf.sprintf "  %s╭─ Commands: /%s_%s" p.border_focus m.palette_query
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
  let footer_lines =
    let flash =
      match m.status_flash with
      | Some msg -> [ Printf.sprintf "  %s· %s%s" p.muted msg p.reset ]
      | None -> []
    in
    flash
    @ [
        Printf.sprintf "%s%s%s" p.border
          (String.make (max 10 (min 80 (m.cols - 2))) '-')
          p.reset;
        Printf.sprintf "  %s%s%s %s_" p.accent g.prompt p.reset m.composer;
        Printf.sprintf
          "  %sctx %dk/%dk (%d%% cached) · $%.2f · %s · [^K cmds · /models · ^B drawer · ^C quit]%s"
          p.muted m.ctx_used_k m.ctx_max_k m.cache_hit_pct m.cost_usd
          m.mutation_mode p.reset;
      ]
  in

  let body_all = List.rev !vlines in
  let total_body = List.length body_all in
  let header_h = List.length header_lines in
  let footer_h = List.length footer_lines in
  let viewport_h = max 4 (m.rows - header_h - footer_h) in
  let max_scroll = max 0 (total_body - viewport_h) in
  let eff_scroll =
    if m.auto_scroll then max_scroll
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
    Buffer.add_string buf s;
    Buffer.add_string buf "\x1b[K\r\n";
    incr row
  in
  Buffer.add_string buf "\x1b[H";
  List.iter emit header_lines;
  List.iter
    (fun vl ->
      let cur_r = !row in
      List.iter (fun hb -> hitboxes := hb :: !hitboxes) (vl.mk_hitboxes cur_r);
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
  Buffer.add_string buf "\x1b[J";
  ( {
      m with
      hitboxes = List.rev !hitboxes;
      scroll_offset = eff_scroll;
      auto_scroll = at_bottom;
    },
    Buffer.contents buf )
