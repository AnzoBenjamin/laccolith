open Laccolith_tui
open Tui_model
open Input_parser

let check label condition = if not condition then failwith label
let contains hay needle = contains_ci ~hay ~needle
let input m events = List.fold_left handle_event m events
let base = Tui_model.create ~cols:80 ~rows:24 ~workspace_label:"test" ~model_label:"model"
let bracket text = "\x1b[200~" ^ text ^ "\x1b[201~"

let test_fragments () =
  let sequence =
    "x\x1b[A\x1b[B\x1b[C\x1b[D\x1b[Z\x1b[13;2u\x1b\r\x1b[<0;12;5M\x1b[<0;12;5m"
    ^ bracket "\x03\r\ny\x1b[2\x1b[201x\x1b" ^ bracket "two" ^ "\r\x0b\x1b[27u\x1b[99;5u" in
  let expected = [ Key_char 'x'; Key_up; Key_down; Key_right; Key_left;
    Key_shift_tab; Key_shift_enter; Key_shift_enter;
    Mouse {kind=Press; button=Left; col=12; row=5};
    Mouse {kind=Release; button=Left; col=12; row=5};
    Paste {text="\x03\r\ny\x1b[2\x1b[201x\x1b"; line_count=2; collapsed=false};
    Paste {text="two"; line_count=1; collapsed=false}; Key_enter; Key_ctrl 'k'; Key_esc; Key_ctrl 'c' ] in
  check "one-shot and streamed events agree" (parse_bytes sequence = expected);
  for i = 0 to String.length sequence do
    let parser = Input_parser.create () in
    let first = feed parser (String.sub sequence 0 i) in
    let rest = feed parser (String.sub sequence i (String.length sequence - i)) in
    check (Printf.sprintf "split at %d" i) (first @ rest = expected)
  done;
  let parser = Input_parser.create () in
  let bytes = String.to_seq sequence |> Seq.map (String.make 1) |> List.of_seq in
  check "one byte reads" (List.concat_map (feed parser) bytes = expected);
  check "defer lone escape" (feed parser "\x1b" = []);
  check "timeout flushes escape once" (feed parser "" = [Key_esc] && feed parser "" = []);
  check "standalone parser flushes escape" (parse_bytes "\x1b" = [Key_esc]);
  check "wait through incomplete CSI" (feed parser "\x1b[<0;1" = [] && feed parser "" = []);
  check "finish mouse after timeout"
    (feed parser "2;5M" = [Mouse {kind=Press; button=Left; col=12; row=5}]);
  check "unknown CSI final byte isn't an approval" (parse_bytes "\x1b[1234y" = []);
  check "unterminated paste isn't submitted" (parse_bytes "\x1b[200~y\r" = [])

let test_paste () =
  let parser = Input_parser.create () in
  let text = "  " ^ String.concat "\r\n" (List.init 20 (fun _ -> String.make 5000 'x'))
             ^ "\x00\x1b[2J\x03\x1b[201\r\n  " in
  check "split opening marker" (feed parser "\x1b[20" = [] && feed parser "" = []);
  check "start paste" (feed parser "0~" = []);
  let rec chunks i =
    if i < String.length text then (
      let n = min 1024 (String.length text - i) in
      check "no partial paste on read or timeout"
        (feed parser (String.sub text i n) = [] && feed parser "" = []);
      chunks (i + n)) in
  chunks 0;
  check "split end marker" (feed parser "\x1b[201" = [] && feed parser "" = []);
  let paste = feed parser "~" in
  check "one exact large event" (paste = [Paste {text; line_count=21; collapsed=true}]);
  let composed, frame = render (input base paste) in
  check "collapsed only on screen" (contains frame "[Pasted 21 lines]" &&
      not (contains frame "xxxxxxxx") && composed.composer = text);
  let sent = input composed (feed parser "\r") in
  check "prompt and history keep edge whitespace and control bytes"
    (sent.pending_prompt = Some text && sent.messages = [Chat_user text] && sent.composer = "");
  let edited = input {base with composer="prefix "} (paste @ [Key_char 'z'; Key_enter]) in
  check "paste appends at cursor" (edited.pending_prompt = Some ("prefix " ^ text ^ "z"));
  let small = "one\ntwo\rthree\x1b]52;c;unsafe\x07" in
  let short, frame = render (input base (parse_bytes (bracket small))) in
  check "short multiline stays within one composer row"
    (short.composer = small && not (contains frame "one\ntwo") &&
     not (contains frame "\rthree") && not (contains frame "\x1b]52"));
  let hidden = "!echo not-a-command\n" ^ text in
  let submitted = input base (parse_bytes (bracket hidden ^ "\r")) in
  check "collapsed prompt cannot run a hidden shell command" (submitted.pending_action = None)

let attack = "\x1b]52;c;bad\x07\r\x00\x7f\x9b\xc2\x9b\xe2\x80\xae"
let unsafe = ["\x1b]52"; "\x07"; "\r\x00"; "\x00"; "\x7f"; "\x9b"; "\xe2\x80\xae"]
let safe_frame frame =
  check "frame stays valid UTF-8" (String.is_valid_utf_8 frame);
  List.iter (fun s -> check (Printf.sprintf "untrusted bytes %S" s) (not (contains frame s))) unsafe;
  String.iteri (fun i -> function
    | '\r' -> check "only row breaks contain CR" (i + 1 < String.length frame && frame.[i+1] = '\n')
    | '\n' -> check "only row breaks contain LF" (i > 0 && frame.[i-1] = '\r')
    | _ -> ()) frame

let test_rendering () =
  let card = {id="test"; task_id=None; kind=`Read; summary="summary" ^ attack;
              detail="detail" ^ attack; file_uri=Some ("file:///tmp/" ^ attack); failed=false; result=Text attack} in
  let evidence = {status=`Verified; label="label" ^ attack; receipt_detail="receipt" ^ attack;
                  expanded=true} in
  let m = {base with rows=80; cols=140; workspace_label="workspace" ^ attack;
    model_label="model" ^ attack; mutation_mode="mode" ^ attack; session_label=attack;
    status_flash=Some ("flash" ^ attack); composer="typed" ^ attack;
    messages=[Chat_user ("user" ^ attack); Chat_assistant ("answer" ^ attack ^ "\n```" ^ attack ^
        "\ncode" ^ attack ^ "\n```\n# heading" ^ attack)];
    streaming_reply=Some ("stream" ^ attack); cards=[card]; evidence=Some evidence;
    journal=List.map (fun tab -> tab,[{key="k";stamp=attack;label="replay";subject=attack;
      body=Fields ["message",attack]}]) journal_tabs} in
  let drawn, frame = render m in
  check "projection leaves underlying text intact"
    (drawn.messages = m.messages && drawn.cards = m.cards && drawn.composer = m.composer);
  List.iter (fun needle -> check ("visible: " ^ needle) (contains frame needle))
    ["workspace"; "model"; "flash"; "typed"; "user"; "answer"; "code"; "heading";
     "stream"; "summary"; "label"; "receipt"; "\\x1b"];
  safe_frame frame;
  List.iter (fun (panel,needle) ->
    let _, frame = render {m with panel=Some panel} in
    safe_frame frame;
    check ("inspection shows " ^ needle) (contains frame needle))
    [Commands,"summary"; Journal,"replay"];
  check "untrusted URI produces no OSC" (not (contains frame "\x1b]8;;"));
  List.iter (fun m -> safe_frame (snd (render m)))
    [{m with panel=Some Journal; active_tab=Tab_changes}; {m with panel=Some Journal; active_tab=Tab_workspace};
     {m with panel=Some Journal; active_tab=Tab_workspace; journal=[]}; {m with panel=Some Journal; active_tab=Tab_evidence};
     {m with palette_open=true; palette_query=attack};
     {m with picker=Some Models; picker_query=attack; available_models=[attack]};
     {m with provider_label=attack; picker=Some (Providers [attack,attack])};
     {m with theme_mode=No_color}];
  let link uri = osc8_link ~mode:Native ~uri ~label:("read" ^ attack) in
  List.iter (fun uri -> let s = link uri in safe_frame s;
    check "unsafe URI is not linked" (not (contains s "\x1b]8;;")))
    ["https://not-a-file.invalid"; "file://remote/file"; "file:///tmp/a\x1b\\";
     "file:///tmp/a\x07"; "file:///tmp/\xc2\x9c"];
  let good = link "file:///tmp/test.ml" in
  safe_frame good;
  check "safe file URI still linked" (contains good "\x1b]8;;file:///tmp/test.ml\x1b\\");
  let unicode = String.concat "" (List.init 100 (fun _ -> "猫")) in
  let _, frame = render {base with messages=[Chat_assistant unicode]} in
  check "wrapping preserves UTF-8" (String.is_valid_utf_8 frame && contains frame "猫")

let test_cell_width () =
  let module Width = Laccolith_tui.Cell_width in
  let next, cells = Width.next "a猫e\u{301}👩‍💻" 0 in
  check "ASCII cell width" (next = 1 && cells = 1);
  let next, cells = Width.next "a猫e\u{301}👩‍💻" 1 in
  check "CJK cell width" (next = 4 && cells = 2);
  let next, cells = Width.next "a猫e\u{301}👩‍💻" 4 in
  check "combining mark stays with base" (next = 7 && cells = 1);
  let next, cells = Width.next "a猫e\u{301}👩‍💻" 7 in
  check "emoji ZWJ cluster width" (next = 18 && cells = 2);
  let wrapped = Laccolith_tui.Terminal_text.wrap_line ~width:3 "a猫b" in
  check "wrap uses display cells" (wrapped = ["a猫"; "b"]);
  check "tail reserves the ellipsis cell"
    (Laccolith_tui.Terminal_text.tail ~width:3 "abc猫" = "…猫")

let test_approval () =
  let app = {call_id="id"; title="title" ^ attack; preview_lines=["preview" ^ attack];
             always_scope=Some ("live scope" ^ attack); denying_with_feedback=false; feedback_buf=""} in
  let waiting = {base with approval=Some app} in
  let displayed, frame = render waiting in
  safe_frame frame;
  List.iter (fun s -> check ("approval shows " ^ s) (contains frame s))
    ["title"; "preview"; "live scope"; "[a] Always"; "[y] Allow once"; "[n] Deny"];
  let click action =
    let hb = List.find (fun hb -> hb.action = Click_approval action) displayed.hitboxes in
    Mouse {kind=Press; button=Left; row=hb.row; col=hb.col_start} in
  let decision events = (input displayed events).approval_decision in
  check "actual approvals still work" (decision [Key_char 'y'] = Some Decision_allow &&
    decision [click `Allow] = Some Decision_allow && decision [Key_char 'a'] = Some Decision_always &&
    decision [click `Always] = Some Decision_always);
  check "paste is not a decision" (decision (parse_bytes (bracket "ay\r")) = None);
  let denying = input displayed [click `Deny; click `Allow; click `Always] in
  check "stale clicks can't approve during feedback" (denying.approval_decision = None);
  check "y/a are feedback, not grants" (decision [Key_char 'n'; Key_char 'y'; Key_char 'a'; Key_enter]
                                       = Some (Decision_deny "ya"));
  let _, feedback = render {waiting with approval=Some {app with denying_with_feedback=true; feedback_buf=attack}} in
  safe_frame feedback;
  check "feedback Esc returns without approval" (decision [Key_char 'n'; Key_esc] = None);
  check "cancel after feedback" (decision [Key_char 'n'; Key_esc; Key_esc] = Some Decision_cancel);
  let review, review_frame = render (handle_event displayed (Key_char 'd')) in
  safe_frame review_frame;
  check "full diff is review only" (contains review_frame "preview" && review.hitboxes = [] &&
      (input review [Key_char 'a'; Key_char 'y'; Key_esc]).approval_decision = None);
  List.iter (fun m ->
    let m, frame = render m in
    check "no hidden Always action or binding" (not (contains frame "[a] Always") &&
      not (List.exists (fun hb -> hb.action = Click_approval `Always) m.hitboxes) &&
      (handle_event m (Key_char 'a')).approval_decision = None);
    check "cancel is always available" ((handle_event m Key_esc).approval_decision = Some Decision_cancel))
    [{waiting with cols=12}; {waiting with rows=7};
     {waiting with approval=Some {app with always_scope=None}};
     {waiting with approval=Some {app with always_scope=Some (String.make 10000 'x')}}]

let click_on m action =
  let h = List.find (fun h -> h.action=action) m.hitboxes in
  Mouse {kind=Press;button=Left;row=h.row;col=h.col_start}

let test_providers () =
  let m = {base with provider_label="commandcode"; model_label="shared";
             available_models=["shared"]; used_tokens=Some 18; workspace_trusted=true} in
  let run text = input m (parse_bytes (text ^ "\r")) in
  check "slash palette advertises provider switching"
    (contains (snd (render (input m (parse_bytes "/prov")))) "/provider NAME");
  check "provider names retain case when submitted"
    ((run "/provider CodexFree").pending_action=Some (Action_switch_provider "CodexFree"));
  check "picker is a local action"
    ((run "/providers").pending_action=Some Action_open_providers &&
     (run "/providers").pending_prompt=None);
  let picker = {m with picker=Some (Providers ["commandcode","default · shared"; "CodexFree","auto"])} in
  let drawn,frame = render picker in
  check "provider and model remain visible while browsing"
    (contains frame "commandcode · shared" && contains frame "commandcode (active)" &&
      contains frame "CodexFree · auto");
  let picked x = x.picker=None && x.provider_label=m.provider_label && x.model_label=m.model_label &&
    x.used_tokens=m.used_tokens && x.workspace_trusted &&
    x.pending_action=Some (Action_switch_provider "CodexFree") in
  check "mouse and keyboard request an exact route without changing it first"
    (picked (handle_event drawn (click_on drawn (Click_provider "CodexFree"))) &&
     picked (input drawn [Key_down;Key_enter]) &&
     picked (input drawn (parse_bytes "cOdEx\r")));
  let unmatched = input drawn (parse_bytes "none\r") in
  check "no match cannot switch or send"
    (unmatched.pending_action=None && unmatched.pending_prompt=None && unmatched.picker<>None);
  let closed = handle_event unmatched Key_esc in
  check "cancel clears stale targets and restores the previous provider"
    (closed=m);
  let narrow, frame = render {picker with cols=34; rows=10; picker_selected=1} in
  check "narrow terminals show the selected provider"
    (contains frame "CodexFree" && picked (handle_event narrow Key_enter))

let card n =
  {id=string_of_int n; task_id=None; kind=`Read; summary=Printf.sprintf "read source-%d" n;
   detail="read metadata"; failed=false; file_uri=None;
   result=Text (String.concat "\n" (List.init 90 (fun i -> Printf.sprintf "line %d" i)))}

let plan = "## Plan\n- [x] Gather inputs\n- [-] Fix UI\n- [ ] Test it\n- [!] Publish"
let chat = [Chat_assistant plan; Chat_assistant
    (String.concat "\n" (List.init 100 (fun i -> Printf.sprintf "history %d" i)))]

let test_inspection () =
  let m = {base with composer="draft"; messages=chat; cards=List.init 100 card} in
  List.iter (fun (cols,rows) ->
    let m,frame = render {m with cols;rows;glyph_tier=Ascii;theme_mode=No_color} in
    let lines = String.split_on_char '\n' frame in
    check "fixed frame height" (List.length lines=rows);
    check "plan pinned above latest answer" (contains (List.nth lines 1) "Fix UI" &&
      contains frame "history 99" && contains frame "100 commands" && contains frame "draft");
    check "one command target regardless of history length"
      (List.filter_map (fun h -> match h.action with Click_card i -> Some i | _ -> None) m.hitboxes = [99]);
    let moved = input m (parse_bytes "\x1b[<35;8;2M\x1b[<32;18;4M") in
    check "motion cannot change selection or painting" (moved=m && snd (render moved)=frame);
    let m,scrolled = render (handle_event m Key_page_up) in
    check "plan independent of transcript" (not m.auto_scroll &&
      List.nth (String.split_on_char '\n' scrolled) 1=List.nth lines 1);
    let browser,output = render (handle_event m (click_on m (Click_card 99))) in
    check "history starts on latest result" (browser.panel=Some Commands &&
      contains output "line 0" && not (contains output "history 99"));
    let filtered,screen = render (input browser (parse_bytes "/Source-42\r")) in
    check "filter titles without changing the draft" (List.length (visible_cards filtered)=1 &&
      contains screen "source-42" && filtered.composer="draft" && filtered.pending_prompt=None);
    check "escape clears filter before closing" ((handle_event filtered Key_esc).panel=Some Commands);
    let older,_ = render (handle_event browser Key_up) in
    let page,more = render (handle_event older Key_page_down) in
    check "output pages separately" (card_index page=98 && page.output_offset>0 &&
      not (contains more "line 0") && page.scroll_offset=m.scroll_offset);
    let tail,final = render (handle_event page (Key_char 'G')) in
    check "end reaches last line" (contains final "line 89");
    let wheel = Mouse {kind=Press;button=Wheel_up;row=rows-2;col=3} in
    check "wheel scrolls focused output" ((handle_event tail wheel).output_offset < tail.output_offset);
    let closed,back = render (input tail [Key_char 'y'; click_on tail Click_close]) in
    check "inspection restores draft and viewport without effects"
      (closed.composer="draft" && back=scrolled && closed.approval_decision=None &&
       closed.pending_action=None && closed.pending_prompt=None);
    let reopened,_ = render (handle_event closed (Key_ctrl 'o')) in
    check "reopening restores selected output position"
      (card_index reopened=98 && reopened.output_offset=tail.output_offset);
    let todo,view = render (handle_event closed (click_on closed Click_plan)) in
    check "full checklist opens" (todo.panel=Some Plan && contains view "Gather inputs");
    let _,view = render (handle_event todo (Key_char 'G')) in
    check "blocked tasks stay visible" (contains view "Publish");
    let palette,picker = render (handle_event closed (Key_ctrl 'k')) in
    check "bounded palette" (contains picker "/models" && not (contains picker "/discard"));
    let selected,window = render (handle_event palette Key_up) in
    check "palette moves and requires explicit confirmation"
      (contains window "/discard" && selected.pending_action=None &&
       (handle_event selected Key_enter).pending_action=Some Action_discard))
    [34,10; 80,24; 160,48];
  let empty = {base with panel=Some Commands} in
  check "missing history" (contains (snd (render empty)) "No commands yet");
  check "missing plan" (contains (snd (render {empty with panel=Some Plan})) "No assistant checklist");
  let view kind result =
    snd (render {empty with cards=[{(card 0) with kind; result}]}) in
  check "unavailable is explicit" (contains (view `Edit Unavailable) "Output unavailable");
  let file = view `Read (File ("literal **text**\n" ^ attack)) in
  safe_frame file;
  check "numbered literal reads" (contains file "1 | " && contains file "literal **text**" &&
    contains file "2 | " && contains (view `Read (File "")) "(empty file)");
  let patch = view `Edit (Patch ["- prior"; "+ after" ^ attack]) in
  safe_frame patch;
  check "signed applied changes" (contains patch "- prior" && contains patch "+ after");
  let shell = view `Shell (Process {metadata=None;stdout="";stderr="literal **failure**" ^ attack;pty=false;truncated=true;exit_code=1;timed_out=false;cleanup=true;duration_ms=12}) in
  safe_frame shell;
  check "stream identity, empty output, literal bytes and truncation"
    (contains shell "stdout  (empty)" && contains shell "stderr" && contains shell "Capture truncated" &&
     contains shell "literal **failure**");
  let app = {call_id="prompt";title="grant";preview_lines=["proposal"];always_scope=None;
    denying_with_feedback=false;feedback_buf=""} in
  let modal,screen = render {m with panel=Some Commands; approval=Some app} in
  check "approval takes priority and isolates clicks"
    (contains screen "Approval required" && not (contains screen "100 commands") &&
     List.for_all (fun h -> match h.action with Click_approval _ -> true | _ -> false) modal.hitboxes &&
     (input modal [Key_ctrl 'o'; Key_ctrl 't'; Key_char 'j']).approval_decision=None)

let test_readers () =
  let record n = {key=string_of_int n;stamp="2026-12-27T09:34:11Z";
    label="Edit";subject="file-" ^ string_of_int n;
    body=Fields ["Receipt","internal-id-" ^ string_of_int n; "Before",attack]} in
  let log = List.init 24 record in
  let journal = [Tab_timeline,log;Tab_changes,[record 33]] in
  let command = {(card 1) with result=Patch ["- before";"+ after"];
    kind=`Edit;summary="edit foo.ml (+1/-1 · receipt abc123)";detail="Basis  1234"} in
  let m = {base with journal;cards=[card 0;command];composer="work in progress";theme_mode=No_color} in
  let m,frame = render m in
  check "journal opens from the visible shortcut" (contains frame "Ctrl+B Journal" &&
    (handle_event m (click_on m Click_journal)).panel=Some Journal);
  List.iter (fun cols ->
    let m = {m with cols;rows=10;glyph_tier=Ascii} in
    let check_frame title action model =
      let drawn,frame = render model in
      safe_frame frame;
      check title (List.length (String.split_on_char '\n' frame)=10 &&
        contains frame "Esc back" && List.exists (fun h -> h.action=action) drawn.hitboxes &&
        List.for_all (fun h -> h.col_end<cols && h.row<=10) drawn.hitboxes);
      drawn,frame in
    let browser,preview = check_frame "command preview fits" Click_search (handle_event m (Key_ctrl 'o')) in
    check "preview hides technical details" (contains preview "foo.ml" && contains preview "+ after"
      && not (contains preview "abc123") && not (contains preview "Basis"));
    let reader,full = check_frame "reader fits" Click_close (handle_event browser Key_enter) in
    check "full capture opens on command" (reader.reader<>None && contains full "abc123");
    let returned = handle_event reader Key_esc in
    check "escape restores preview" (snd (render returned)=preview);
    let search = handle_event browser (click_on browser Click_search) in
    let filtered = input search (parse_bytes "source\r") in
    let reading = handle_event filtered Key_enter in
    let scrolled,frame = render (handle_event reading Key_down) in
    check "in a reader arrows scroll the same command" (scrolled.reader_offset=1 &&
      card_index scrolled=0 && not (contains frame "foo.ml"));
    let back = handle_event scrolled Key_esc in
    check "return to filtered list" (back.history_query="source" && back.reader=None);
    let log_view,summary = check_frame "journal fits" (Click_tab Tab_workspace)
      (handle_event m (Key_ctrl 'b')) in
    check "journal shows no technical ids by default" (not (contains summary "internal-id"));
    List.iter (fun tab ->
      check "all sections are clickable" ((handle_event log_view (click_on log_view (Click_tab tab))).active_tab=tab))
      journal_tabs;
    let selected = input log_view [Key_down; Key_right; Key_left] in
    check "journal keeps a cursor per section" (journal_index selected=1);
    let detail,frame = check_frame "journal reader fits" Click_close
      (handle_event selected Key_enter) in
    check "opened record includes receipt" (detail.reader<>None && contains frame "internal-id-1");
    let added = {detail with journal=[Tab_timeline,record 42::log]} in
    let prior = handle_event added Key_esc in
    check "journal follows the same record on insert" (journal_index prior=2);
    let prior,_ = render prior in
    let clicked = handle_event prior (click_on prior (Click_record "0")) in
    check "click opens a specific record" (Option.map (fun item -> item.key) clicked.reader=Some "0");
    let missing = input log_view [Key_shift_tab;Key_left] in
    let _,empty = render missing in
    check "empty section has a next step" (contains empty "/verify" &&
      (handle_event missing Key_enter).pending_action=None);
    let chat = input clicked [Key_esc;Key_esc] in
    check "browsing is passive" (chat.panel=None && chat.composer=m.composer &&
      chat.approval_decision=None && chat.pending_prompt=None && chat.pending_action=None))
    [34;40;46;47;52;54;62;80;160]

let test_native_plan () =
  let tasks : Tasks.task list = [
    {id=1;title="Done";status=Completed};{id=3;title="Dropped";status=Skipped};
    {id=2;title="Finish details";status=Active}] in
  let plan = {Tasks.empty with tasks;next_id=4;revision=2} in
  List.iter (fun (cols,rows) ->
    let m,stream = render {base with cols;rows;plan;theme_mode=No_color;glyph_tier=Ascii;
        cards=[{(card 1) with task_id=Some 1};{(card 2) with task_id=Some 2}]} in
    check "skip does not inflate progress" (contains stream "1/3");
    let focused,frame = render (handle_event m (Key_ctrl 't')) in
    check "plan fits viewport and follows active id" (focused.task_index=2 &&
      List.length (String.split_on_char '\n' frame)=rows && contains frame "Finish details");
    let inspection = handle_event focused Key_enter in
    check "task inspection filters by id" (List.map (fun c -> c.id) (visible_cards inspection)=["2"]);
    let back = handle_event inspection Key_esc in
    check "back returns to the selected task" (back.panel=Some Plan && back.task_index=2);
    let busy = input {back with streaming_reply=Some ""} (parse_bytes "rAsdxKa") in
    check "in-flight plan is read only" (busy.pending_action=None && busy.task_input=None))
    [34,10;40,12;80,24]

let test_checklists () =
  let examples = "~~~md\n- [ ] example\n~~~\n````\n```\n- [x] example\n````\n    - [ ] sample" in
  let m = {base with messages=[Chat_user plan; Chat_assistant examples];
    streaming_reply=Some "- [x] partial"} in
  check "ignore user, code and uncommitted stream" (current_plan m=[]);
  let m = {base with messages=chat @ [Chat_assistant "- [x] First\n* [X] Second"]} in
  check "latest snapshot replaces the preceding plan" (List.length (current_plan m)=2 &&
    contains (snd (render m)) "All tasks done" && m.evidence=None);
  check "collapse plan without losing answer"
    (Checklist.compact (plan ^ "\n\nConclusion") = "Plan · 1/4 · Fix UI\nConclusion");
  check "ordinary prose is unchanged" (Checklist.compact examples=examples);
  let reset = {base with checklist_after=1;messages=[Chat_user "Go";Chat_assistant plan]} in
  check "reset retires the prior checklist" (current_plan reset=[]);
  check "later checklist can still appear" (List.length (current_plan
    {reset with messages=reset.messages @ [Chat_user "Again";Chat_assistant "- [ ] Later"]})=1)

let test_frame_diff () =
  let frame rows = "\x1b[H" ^ String.concat "\r\n" (List.map (fun s -> "\x1b[2K" ^ s) rows) in
  let update = Frame_diff.update ~cols:40 ~rows:3 in
  let footer = "\x1b[90m猫e\u{301}\x1b[0m" in
  let original = frame ["title"; "\x1b[31mold\x1b[0m"; footer] in
  let first, draw = update Frame_diff.empty original in
  check "first draw is complete" (draw = original);
  check "unchanged rows produce no write" (snd (update first original) = "");
  let styled = "\x1b[38;2;1;2;3mold\x1b[0m" in
  let second, changes = update first (frame ["title"; styled; footer]) in
  check "style-only change, erase and restore cursor using display cells"
    (changes = "\x1b[2;1H\x1b[2K" ^ styled ^ "\x1b[3;4H");
  let cleared = frame ["title"; ""; footer] in
  let third, changes = update second cleared in
  check "clear stale row when text disappears"
    (changes = "\x1b[2;1H\x1b[2K\x1b[3;4H" && snd (update third cleared) = "");
  let link = osc8_link ~mode:Native ~uri:"file:///tmp/doc" ~label:"read" in
  let linked = frame ["T"; ""; link] in
  let fourth, changes = update third linked in
  check "disjoint rows and complete link without disturbing final cursor"
    (changes = "\x1b[1;1H\x1b[2KT\x1b[3;1H\x1b[2K" ^ link
     && snd (update fourth linked) = "");
  check "prior state remains usable" (snd (update first original) = "");
  check "column resize invalidates even identical rows"
    (snd (Frame_diff.update first ~cols:41 ~rows:3 original) = original);
  let taller = frame ["title"; ""; ""; footer] in
  check "row resize forces a full frame"
    (snd (Frame_diff.update first ~cols:40 ~rows:4 taller) = taller);
  List.iter (fun unsupported ->
    let invalid, redraw = update first unsupported in
    check "unsupported frames pass through and invalidate the cached display"
      (redraw = unsupported && snd (update invalid original) = original))
    [""; frame ["short"; "screen"]; taller; original ^ "\r\n";
     "\x1b[H\x1b[2Jnotice"; "\x1b[H\x1b[2Kfirst\n\x1b[2Ksecond\r\n\x1b[2Kthird";
     frame ["a"; "hidden\x1b[2J"; ""];
     frame ["a"; "\x1b[31munclosed"; ""]; frame ["\x1b]8;;file:///tmp/x\x1b\\link"; ""; ""];
     frame ["a"; "bad\x1b["; ""]; frame ["a"; "\x9b"; ""];
     frame ["a"; "tab\tstop"; ""]; frame ["a"; String.make 40 'w'; ""]];
  let redraw state model =
    let rendered, full = render model in
    let state, output = Frame_diff.update state ~cols:model.cols ~rows:model.rows full in
    state, rendered, full, output
  in
  List.iter (fun theme_mode ->
    let initial, m, full, output = redraw Frame_diff.empty {base with theme_mode} in
    let typed, draft, screen, delta = redraw initial (handle_event m (Key_char 'x')) in
    check "composer redraw touches one row and preserves hitboxes"
      (full = output && String.starts_with ~prefix:"\x1b[23;1H\x1b[2K" delta
       && contains delta "x_" && not (String.contains delta '\n')
       && String.length delta < String.length screen && draft.hitboxes = m.hitboxes);
    let app = {call_id="id";title="confirm";preview_lines=["proposal"];always_scope=None;
               denying_with_feedback=false;feedback_buf=""} in
    let approval, waiting, _, _ = redraw typed {draft with approval=Some app} in
    let _, again, _, delta = redraw approval waiting in
    check "no-op draw preserves approval target"
      (delta = "" && (handle_event again (click_on again (Click_approval `Allow))).approval_decision
         = Some Decision_allow);
    let pager, review, full, output = redraw approval (handle_event waiting (Key_char 'd')) in
    let _, _, back, redraw = redraw pager (handle_event review Key_esc) in
    check "approval pager is standalone and forces a full return"
      (output = full && String.starts_with ~prefix:"\x1b[H\x1b[2J" full && back = redraw))
    [Obsidian; Chalk; Native; No_color]

let () =
  test_providers ();
  test_frame_diff ();
  test_inspection ();
  test_readers ();
  test_checklists ();
  test_native_plan ();
  test_fragments ();
  test_paste ();
  test_rendering ();
  test_cell_width ();
  test_approval ();
  print_endline "TUI regressions: input fragments, paste fidelity, rendering and approvals passed"
