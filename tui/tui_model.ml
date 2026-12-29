include Tui_state
let wrap_line = Terminal_text.wrap_line
let osc8_link = Terminal_text.osc8_link
let render = Tui_render.render

let switch m panel =
  let m = if panel=Some Plan && m.panel<>Some Plan && m.task_filter=None then
      let task_index = match Tasks.focus m.plan with
        | Some task -> Option.value ~default:0 (List.find_index ((=) task) m.plan.tasks)
        | None -> 0 in
      {m with task_index}
    else m in
  let m = if m.task_filter=None && not m.searching && m.history_query="" then m
    else {m with task_filter=None;searching=false;history_query="";selected_card=None;output_offset=0} in
  {m with panel; reader=None; reader_offset=0; task_input=None; plan_notice=None; hitboxes=[]; palette_open=false; picker=None}

let toggle m panel = switch m (if m.panel=Some panel then None else Some panel)

let back m = switch m (if m.task_filter<>None then Some Plan else None)

let inspect_task m i =
  match List.nth_opt m.plan.tasks i with
  | None -> m
  | Some task -> {(switch m (Some Commands)) with task_filter=Some task.id;
      task_index=i; selected_card=None; output_offset=0}

let plan_action m change =
  if m.streaming_reply<>None || m.pending_action<>None then m else
    {m with pending_action=Some (Action_plan (m.plan.revision,change));
            task_input=None; plan_notice=None; hitboxes=[]}

let select_card m index =
  let index = min (max 0 (List.length (visible_cards m)-1)) (max 0 index) in
  let changed = index <> card_index m in
  let m = if m.panel=Some Commands then m else switch m (Some Commands) in
  { m with selected_card=Some index;
     output_offset=(if changed then 0 else m.output_offset) }

let close_picker m =
  {m with picker=None; picker_query=""; picker_selected=0; hitboxes=[]; status_flash=None}

let select_provider m name =
  {(close_picker m) with pending_action=Some (Action_switch_provider name)}

let select_model m id =
  let limit = match List.assoc_opt id m.model_limits with
    | Some (Context_window n) -> "context " ^ format_tokens n
    | Some (Estimated_window n) -> "estimated context " ^ format_tokens n
    | Some (Input_limit n) -> "input limit " ^ format_tokens n
    | None -> "context unknown" in
  let changed = m.model_label <> id in
  {(close_picker m) with model_label=id;
          used_tokens=(if changed then None else m.used_tokens);
          cache_hit_pct=(if changed then None else m.cache_hit_pct);
          cost_usd=(if changed then None else m.cost_usd);
          status_flash=Some ("Switched model to " ^ id ^ " · " ^ limit)}

let execute_slash_command m cmd =
  let m = {m with palette_open=false; palette_query=""; hitboxes=[]} in
  if String.starts_with ~prefix:"/model " cmd then
    select_model m (String.sub cmd 7 (String.length cmd - 7) |> String.trim)
  else if String.starts_with ~prefix:"/provider " cmd then
    select_provider m (String.sub cmd 10 (String.length cmd - 10) |> String.trim)
  else if cmd="/provider" then {m with pending_action=Some Action_open_providers}
  else if String.starts_with ~prefix:"/verify " cmd then
    let rec paths acc = function
      | [] when acc<>[] -> {m with pending_action=Some (Action_verify (List.rev acc))}
      | "--implementation"::path::rest when
          Result.is_ok (Laccolith_core.Types.Rel_path.of_string path) &&
          String.is_valid_utf_8 path && Laccolith_core.Disclosure.redact path=path -> paths (path::acc) rest
      | _ -> {m with status_flash=Some "Use /verify --implementation relative/path [--implementation ...]"} in
    paths [] (String.split_on_char ' ' cmd |> List.tl |> List.filter ((<>) ""))
  else if cmd="/plan review" then plan_action m Tasks.Review
  else if cmd="/plan clear" then plan_action m Tasks.Clear
  else if String.starts_with ~prefix:"/plan add " cmd then
    plan_action m (Tasks.Add (String.trim (String.sub cmd 10 (String.length cmd-10))))
  else match List.assoc_opt cmd commands with
  | Some (Action_open_models, _) ->
      {m with picker=Some Models; picker_query=""; picker_selected=0;
        pending_action=(if m.available_models=[] then Some Action_open_models else None);
        status_flash=Some "Select a model (type to filter, Enter to switch)"}
  | Some (action, _) -> {m with pending_action=Some action; status_flash=Some ("Running " ^ cmd ^ "...")}
  | None -> {m with status_flash=Some (cmd ^ " is not available in this build")}

let before_action m = function
  | Action_open_providers | Action_switch_provider _
  | Action_show _ | Action_plan _ | Action_open_models | Action_trust | Action_untrust | Action_revoke -> m
  | Action_undo | Action_verify _ | Action_rewind | Action_fork | Action_worktree
  | Action_publish | Action_discard | Action_shell_escape _ -> {m with evidence=None}

let filter_history m query =
  {m with history_query=query;output_offset=0;selected_card=None;hitboxes=[]}

let choose_record m key =
  {m with journal_selection=(m.active_tab,key)::List.remove_assoc m.active_tab m.journal_selection}

let open_record m item = {m with reader=Some item;reader_offset=0;hitboxes=[]}

let open_selected m =
  match m.panel with
  | Some Commands when m.searching -> {m with searching=false;hitboxes=[]}
  | Some Commands ->
      (match List.nth_opt (visible_cards m) (card_index m) with
       | Some card -> open_record m {key=card.id;stamp="";label="";subject="";body=Capture card}
       | None -> m)
  | Some Journal ->
      (match List.nth_opt (journal_items m) (journal_index m) with
       | Some item -> open_record (choose_record m item.key) item
       | None -> m)
  | _ -> m

let close_view m =
  if m.reader<>None then {m with reader=None;reader_offset=0;hitboxes=[]}
  else if m.searching || m.history_query<>"" then filter_history {m with searching=false} ""
  else back m

let move_selection m by =
  match m.reader,m.panel with
  | Some _,_ -> {m with reader_offset=max 0 (m.reader_offset+by)}
  | None,Some Commands -> select_card m (card_index m+by)
  | None,Some Journal ->
      let items = journal_items m in
      let i = max 0 (min (List.length items-1) (journal_index m+by)) in
      (match List.nth_opt items i with None -> m | Some item -> choose_record m item.key)
  | _ -> m

let apply_hitbox_action m = function
  | Click_card index when m.panel=Some Commands && index=card_index m -> open_selected m
  | Click_card index -> select_card m index
  | Click_journal -> toggle m Journal
  | Click_plan -> toggle m Plan
  | Click_task i -> inspect_task m i
  | Click_close -> close_view m
  | Click_open -> open_selected m
  | Click_search -> {m with searching=true;hitboxes=[]}
  | Click_pick direction -> move_selection m (if direction=Previous then -1 else 1)
  | Click_record key ->
      (match List.find_opt (fun item -> item.key=key) (journal_items m) with
       | Some item -> open_record (choose_record m key) item
       | None -> m)
  | Click_tab tab -> {m with active_tab=tab; hitboxes=[]}
  | Click_command cmd -> {m with palette_query=cmd; palette_selected=None}
  | Click_evidence -> (
      match m.evidence with
      | Some e -> { m with evidence = Some { e with expanded = not e.expanded } }
      | None -> m)
  | Click_model id -> select_model m id
  | Click_provider name -> select_provider m name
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

let hit m col row =
  List.find_opt (fun hb -> hb.row=row && col>=hb.col_start && col<=hb.col_end) m.hitboxes

let click m col row =
  match hit m col row with
  | Some hb -> apply_hitbox_action m hb.action
  | None -> m

let panel_event m panel (ev:Input_parser.event) =
  let scroll n = match m.reader,panel with
    | Some _,_ | None,Journal -> move_selection m n
    | None,Commands -> {m with output_offset=max 0 (m.output_offset+n)}
    | None,Plan -> {m with plan_offset=max 0 (m.plan_offset+n)} in
  let wheel by col row = match hit m col row with
    | Some {action=Click_card _; _} -> move_selection m by
    | _ -> scroll (by*3) in
  let page = Inspection.page_size m panel in
  match ev with
  | Key_esc -> close_view m
  | Key_char 'q' -> if m.reader<>None then close_view m else back m
  | Key_left when m.reader<>None -> close_view m
  | Key_char '/' when panel=Commands && m.reader=None -> apply_hitbox_action m Click_search
  | (Key_left | Key_right | Key_tab | Key_shift_tab) when panel=Journal && m.reader=None ->
      let dir = if ev=Key_left || ev=Key_shift_tab then Previous else Next in
      apply_hitbox_action m (Click_tab (next_tab m.active_tab dir))
  | (Key_enter | Key_right) when panel<>Plan && m.reader=None -> open_selected m
  | Key_char 'a' when panel=Plan && m.streaming_reply=None ->
      {m with task_input=Some ""; plan_notice=None; hitboxes=[]}
  | Key_char 'r' when panel=Plan && not m.plan.review -> plan_action m Tasks.Review
  | Key_char 'A' when panel=Plan && m.plan.review -> plan_action m Tasks.Accept
  | Key_enter when panel=Plan -> inspect_task m m.task_index
  | (Key_up | Key_down | Key_char ('j'|'k'|'G'|'g'|' ') | Key_page_up | Key_page_down
    | Mouse {kind=Press; button=(Wheel_up|Wheel_down);_}) when panel=Plan && m.plan.tasks<>[] ->
      let by = match ev with
        | Key_up | Key_char 'k' | Mouse {button=Wheel_up;_} -> -1
        | Key_page_up -> -page | Key_page_down | Key_char ' ' -> page
        | Key_char 'g' -> -100 | Key_char 'G' -> 100 | _ -> 1 in
      {m with task_index=max 0 (min (List.length m.plan.tasks-1) (m.task_index+by));plan_notice=None}
  | Key_char ('s'|'b'|'d'|'x'|'p'|'J'|'K' as key) when panel=Plan ->
      (match selected_task m with
       | None -> m
       | Some task ->
           let open Tasks in
           let change = match key with
             | 'K' -> Move (task.id,-1) | 'J' -> Move (task.id,1)
             | 's' -> Set (task.id,Active) | 'b' -> Set (task.id,Blocked)
             | 'd' -> Set (task.id,Completed) | 'x' -> Set (task.id,Skipped)
             | _ -> Set (task.id,Pending) in
           plan_action m change)
  | Mouse {kind=Press; button=Left; col; row} -> click m col row
  | Mouse {kind=Press; button=Wheel_up; col; row} -> wheel (-1) col row
  | Mouse {kind=Press; button=Wheel_down; col; row} -> wheel 1 col row
  | Key_up when panel=Commands -> move_selection m (-1)
  | Key_down when panel=Commands -> move_selection m 1
  | Key_up | Key_char 'k' -> scroll (-1)
  | Key_down | Key_char 'j' -> scroll 1
  | Key_page_down | Key_char ' ' -> scroll page
  | Key_page_up -> scroll (-page)
  | Key_char 'g' -> scroll (-max_int)
  | Key_char 'G' -> scroll (max_int / 4)
  | _ -> m

let move_palette m by =
  let count = List.length (filter_commands m.palette_query) in
  let index = match m.palette_selected with
    | None -> if by>0 then 0 else count-1
    | Some i -> max 0 (min (count-1) (i+by)) in
  {m with palette_selected=(if count=0 then None else Some index); hitboxes=[]}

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
  | _ when m.searching && m.approval=None ->
      let query = m.history_query in
      (match ev with
       | Key_esc -> close_view m
       | Mouse {kind=Press;button=Left;col;row} ->
           (match hit m col row with
            | Some {action=Click_card index;_} -> select_card {m with searching=false} index
            | _ -> click m col row)
       | Key_enter -> open_selected m
       | Key_backspace -> filter_history m (Cell_width.drop_last query)
       | Key_char c when String.length query<160 -> filter_history m (query ^ String.make 1 c)
       | Paste p when String.length p.text + String.length query<=160 -> filter_history m (query ^ p.text)
       | _ -> m)
  | _ when m.task_input<>None && m.approval=None ->
      let text = Option.get m.task_input in
      (match ev with
       | Key_esc -> {m with task_input=None}
       | Key_backspace -> {m with task_input=Some (Cell_width.drop_last text)}
       | Key_char c when String.length text<240 -> {m with task_input=Some (text ^ String.make 1 c)}
       | Paste p when String.length p.text + String.length text<=240 ->
           {m with task_input=Some (text ^ p.text)}
       | Key_enter -> plan_action m (Tasks.Add (String.trim text))
       | _ -> m)
  | Key_ctrl 'b' -> toggle m Journal
  | Key_ctrl 't' -> toggle m Plan
  | Key_ctrl 'o' -> toggle m Commands
  | _ when m.panel <> None && m.approval=None -> panel_event m (Option.get m.panel) ev
  | Key_ctrl 'k' ->
      {
        m with
        palette_open = not m.palette_open;
        palette_query = "";
        palette_selected = None;
        hitboxes = [];
        picker = None;
      }
  | Key_esc ->
      if m.picker<>None then close_picker m
      else if m.palette_open then
        { m with palette_open = false; palette_query = "" }
      else
        (match m.approval with
        | Some a when a.denying_with_feedback ->
            { m with approval = Some { a with denying_with_feedback = false } }
        | _ -> { m with status_flash = Some "Cancelled / idle" })
  | (Key_up | Mouse {kind=Press;button=Wheel_up;_}) when m.picker<>None ->
      { m with picker_selected = max 0 (m.picker_selected - 1) }
  | (Key_down | Mouse {kind=Press;button=Wheel_down;_}) when m.picker<>None ->
      let matches = picker_matches m in
      let max_idx = max 0 (List.length matches - 1) in
      { m with picker_selected = min max_idx (m.picker_selected + 1) }
  | Mouse {kind=Press;button=Left;col;row} -> click m col row
  | (Key_up | Mouse {kind=Press;button=Wheel_up;_}) when m.palette_open -> move_palette m (-1)
  | (Key_down | Mouse {kind=Press;button=Wheel_down;_}) when m.palette_open -> move_palette m 1
  | (Key_page_up | Key_page_down | Mouse _) when m.approval<>None || m.picker<>None || m.palette_open -> m
  | Key_page_up -> {m with scroll_offset=max 0 (m.scroll_offset - max 1 (m.rows-9)); auto_scroll=false}
  | Key_page_down -> {m with scroll_offset=m.scroll_offset + max 1 (m.rows-9)}
  | Mouse {kind=Press;button=Wheel_up;_} ->
      {m with scroll_offset=max 0 (m.scroll_offset-2); auto_scroll=false}
  | Mouse {kind=Press;button=Wheel_down;_} -> {m with scroll_offset=m.scroll_offset+2}
  | Paste {text; _} when not (m.palette_open || m.picker<>None) ->
      {m with composer=m.composer ^ text; pasted=true}
  | Key_shift_enter when m.approval=None && not (m.palette_open || m.picker<>None) ->
      {m with composer=m.composer ^ "\n"; pasted=true}
  | Key_backspace when Option.exists (fun a -> not a.denying_with_feedback) m.approval -> m
  | Key_backspace ->
      if m.picker<>None then
        {m with picker_query=Cell_width.drop_last m.picker_query; picker_selected=0; hitboxes=[]}
      else if m.palette_open then
        let len = String.length m.palette_query in
        let q =
          if len > 0 then String.sub m.palette_query 0 (len - 1) else ""
        in
        { m with palette_query = q; palette_selected=None; hitboxes=[] }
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
      if m.picker<>None then
        let matches = picker_matches m in
        match m.picker, List.nth_opt matches m.picker_selected with
        | Some Models, Some chosen -> select_model m chosen
        | Some (Providers _), Some chosen -> select_provider m chosen
        | _ -> m
      else if m.palette_open then
        let query = match m.palette_selected with
          | None -> String.trim m.palette_query
          | Some index -> (match List.nth_opt (filter_commands m.palette_query) index with
              | Some (name,_) -> name | None -> "") in
        let cmd = if String.starts_with ~prefix:"/" query then query else "/" ^ query in
        if String.starts_with ~prefix:"/" query || List.mem_assoc cmd commands ||
           String.starts_with ~prefix:"/model " cmd || String.starts_with ~prefix:"/provider " cmd ||
           String.starts_with ~prefix:"/verify " cmd then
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
                status_flash = Some "Running command";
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
      if m.picker<>None then
        {
          m with
          picker_query = m.picker_query ^ String.make 1 c;
          hitboxes = [];
          picker_selected = 0;
        }
      else if m.palette_open then
        { m with palette_query = m.palette_query ^ String.make 1 c; palette_selected=None; hitboxes=[] }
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
              { m with palette_open = true; palette_query = "/"; palette_selected=None; hitboxes=[] }
            else { m with composer = m.composer ^ String.make 1 c })
  | _ -> m
