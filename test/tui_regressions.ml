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
  let card = {id="test"; kind=`Read; summary="summary" ^ attack;
              detail="detail" ^ attack; file_uri=Some ("file:///tmp/" ^ attack); expanded=true} in
  let evidence = {status=`Verified; label="label" ^ attack; receipt_detail="receipt" ^ attack;
                  expanded=true} in
  let m = {base with rows=80; cols=140; workspace_label="workspace" ^ attack;
    model_label="model" ^ attack; mutation_mode="mode" ^ attack; session_label=attack;
    status_flash=Some ("flash" ^ attack); composer="typed" ^ attack;
    messages=[Chat_user ("user" ^ attack); Chat_assistant ("answer" ^ attack ^ "\n```" ^ attack ^
        "\ncode" ^ attack ^ "\n```\n# heading" ^ attack)];
    streaming_reply=Some ("stream" ^ attack); cards=[card]; evidence=Some evidence;
    drawer_open=true; timeline_lines=["replay" ^ attack]; changes_lines=[attack];
    workspace_lines=[attack]} in
  let drawn, frame = render m in
  check "projection leaves underlying text intact"
    (drawn.messages = m.messages && drawn.cards = m.cards && drawn.composer = m.composer);
  List.iter (fun needle -> check ("visible: " ^ needle) (contains frame needle))
    ["workspace"; "model"; "flash"; "typed"; "user"; "answer"; "code"; "heading";
     "stream"; "summary"; "detail"; "label"; "receipt"; "replay"; "\\x1b"];
  safe_frame frame;
  check "untrusted URI produces no OSC" (not (contains frame "\x1b]8;;"));
  List.iter (fun m -> safe_frame (snd (render m)))
    [{m with active_tab=Tab_changes}; {m with active_tab=Tab_workspace};
     {m with active_tab=Tab_workspace; workspace_lines=[]}; {m with active_tab=Tab_evidence};
     {m with palette_open=true; palette_query=attack};
     {m with models_picker_open=true; models_query=attack; available_models=[attack]};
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

let () =
  test_fragments ();
  test_paste ();
  test_rendering ();
  test_cell_width ();
  test_approval ();
  print_endline "TUI regressions: input fragments, paste fidelity, rendering and approvals passed"
