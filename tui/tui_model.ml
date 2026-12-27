include Tui_state
let wrap_line = Terminal_text.wrap_line
let osc8_link = Terminal_text.osc8_link
let render = Tui_render.render

let toggle_card id cards =
  List.map
    (fun (c : tool_card) ->
      if c.id = id then { c with expanded = not c.expanded } else c)
    cards

let select_model m id =
  let limit = match List.assoc_opt id m.model_limits with
    | Some (Context_window n) -> "context " ^ format_tokens n
    | Some (Input_limit n) -> "input limit " ^ format_tokens n
    | None -> "context unknown" in
  let changed = m.model_label <> id in
  {m with model_label=id;
          used_tokens=(if changed then None else m.used_tokens);
          cache_hit_pct=(if changed then None else m.cache_hit_pct);
          cost_usd=(if changed then None else m.cost_usd);
          models_picker_open=false; models_query=""; models_selected=0;
          status_flash=Some ("Switched model to " ^ id ^ " · " ^ limit)}

let execute_slash_command m cmd =
  let m = {m with palette_open=false; palette_query=""} in
  if String.starts_with ~prefix:"/model " cmd then
    select_model m (String.sub cmd 7 (String.length cmd - 7) |> String.trim)
  else match List.assoc_opt cmd commands with
  | Some (Action_open_models, _) ->
      {m with models_picker_open=true; models_query=""; models_selected=0;
        pending_action=(if m.available_models=[] then Some Action_open_models else None);
        status_flash=Some "Select a model (type to filter, Enter to switch)"}
  | Some (action, _) -> {m with pending_action=Some action; status_flash=Some ("Running " ^ cmd ^ "...")}
  | None -> {m with status_flash=Some (cmd ^ " is not available in this build")}

let before_action m = function
  | Action_open_models | Action_trust | Action_untrust | Action_revoke -> m
  | Action_undo | Action_verify | Action_rewind | Action_fork | Action_worktree
  | Action_publish | Action_discard | Action_shell_escape _ -> {m with evidence=None}

let apply_hitbox_action m = function
  | Click_card id -> { m with cards = toggle_card id m.cards }
  | Click_tab tab -> { m with active_tab = tab; drawer_open = true }
  | Click_evidence -> (
      match m.evidence with
      | Some e -> { m with evidence = Some { e with expanded = not e.expanded } }
      | None -> m)
  | Click_model id -> select_model m id
  | Click_approval act -> (
      match (m.approval, act) with
      | None, _ -> m
      | Some a, _ when a.denying_with_feedback -> m
      | Some _, `Allow ->
          {
            m with
            approval = None;
            approval_decision = Some Decision_allow;
            status_flash = Some "Allowed once";
          }
      | Some a, `Always when Tui_render.show_always m a ->
          {m with approval=None; approval_decision=Some Decision_always;
                  status_flash=Some "Approved for this live session"}
      | Some _, `Always -> m
      | Some _, `Diff -> { m with review_offset=Some 0; hitboxes=[] }
      | Some a, `Deny ->
          { m with approval = Some { a with denying_with_feedback = true } })

let handle_event m (ev : Input_parser.event) =
  match ev with
  | Key_ctrl 'c' | Key_ctrl 'q' -> { m with quit_requested = true }
  | _ when m.review_offset <> None ->
      let scroll by = {m with review_offset=Option.map (fun n -> max 0 (n + by)) m.review_offset} in
      (match ev with
       | Key_esc | Key_char 'd' -> {m with review_offset=None}
       | Key_up | Key_char 'k' | Mouse {kind=Press;button=Wheel_up;_} -> scroll (-1)
       | Key_down | Key_char 'j' | Mouse {kind=Press;button=Wheel_down;_} -> scroll 1
       | Key_char ' ' -> scroll (max 1 (m.rows - 4))
       | _ -> m)
  | Key_esc when Option.fold ~none:false ~some:(fun a -> not a.denying_with_feedback) m.approval ->
      {m with approval=None; approval_decision=Some Decision_cancel; status_flash=Some "Cancelled"}
  | (Key_ctrl _ | Paste _) when m.approval <> None -> m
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
  | Paste {text; _} when not (m.palette_open || m.models_picker_open) ->
      {m with composer=m.composer ^ text; pasted=true}
  | Key_shift_enter when m.approval=None && not (m.palette_open || m.models_picker_open) ->
      {m with composer=m.composer ^ "\n"; pasted=true}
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
            { m with composer = comp; pasted=m.pasted && comp <> "" })
  | Key_enter ->
      if m.models_picker_open then
        let matches = filter_models m.models_query m.available_models in
        match List.nth_opt matches m.models_selected with
        | Some chosen -> select_model m chosen
        | None -> { m with models_picker_open = false }
      else if m.palette_open then
        let query = String.trim m.palette_query in
        let cmd = if String.starts_with ~prefix:"/" query then query else "/" ^ query in
        if String.starts_with ~prefix:"/" query || List.mem_assoc cmd commands ||
           String.starts_with ~prefix:"/model " cmd then
          execute_slash_command m cmd
        else (match filter_commands query with
          | [one, _] -> execute_slash_command m one
          | [] -> execute_slash_command m cmd
          | _ -> {m with status_flash=Some "Type a command name to select it"})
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
        | Some _ -> m
        | _ ->
            let trimmed = String.trim m.composer in
            if trimmed = "" then m
            else if not m.pasted && String.length trimmed > 1 && trimmed.[0] = '!' then
              let cmd =
                String.trim (String.sub trimmed 1 (String.length trimmed - 1))
              in
              {
                m with
                composer = "";
                pending_action = Some (Action_shell_escape cmd);
                status_flash = Some ("Running !" ^ cmd);
              }
            else if not m.pasted && String.starts_with ~prefix:"/" trimmed then
              execute_slash_command {m with composer=""} trimmed
            else
              {
                m with
                composer = ""; pasted=false;
                messages = m.messages @ [ Chat_user m.composer ];
                pending_prompt = Some m.composer;
                streaming_reply = Some "";
                auto_scroll = true;
                status_flash = Some "Waiting for model (Esc to cancel)";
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
        | Some _ when c = 'y' -> apply_hitbox_action m (Click_approval `Allow)
        | Some _ when c = 'a' -> apply_hitbox_action m (Click_approval `Always)
        | Some _ when c = 'd' -> apply_hitbox_action m (Click_approval `Diff)
        | Some _ when c = 'n' -> apply_hitbox_action m (Click_approval `Deny)
        | Some _ -> m
        | _ ->
            if m.composer = "" && c = '/' then
              { m with palette_open = true; palette_query = "/" }
            else { m with composer = m.composer ^ String.make 1 c })
  | _ -> m
