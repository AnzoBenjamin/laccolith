(* Shared by the reducer and frame renderer. Fields hold original data, not
   terminal encodings; Tui_model re-exports the types and selectors. *)
type inspector_tab =
  | Tab_timeline
  | Tab_changes
  | Tab_evidence
  | Tab_workspace

module Tasks = Laccolith_core.Plan

type panel = Commands | Plan | Journal

type spill = Inline | Retained of Laccolith_core.Types.Content_digest.t
                    | Lost of Laccolith_core.Types.Content_digest.t

type process_metadata = {
  launch : string;
  cancelled : bool;
  capture_error : bool;
  stdout_omitted : int;
  stderr_omitted : int;
  preview_stdout_omitted : int;
  preview_stderr_omitted : int;
  spill : spill;
}

type observation =
  | File of string
  | Text of string
  | Checks of string list * string
  | Patch of string list
  | Process of { stdout : string; stderr : string; pty : bool; truncated : bool;
                 metadata : process_metadata option;
                 exit_code:int; timed_out:bool; cleanup:bool; duration_ms:int }
  | Unavailable

type tool_card = {
  id : string;
  task_id : int option;
  kind : [ `Read | `Search | `Edit | `Shell | `Check ];
  summary : string;
  detail : string;
  file_uri : string option;
  result : observation;
  failed : bool;
}

(* Journal rows have a short, human-readable face. Keep exact values and
   captured output separate until the reader explicitly opens a row. *)
type record_body = Capture of tool_card | Fields of (string * string) list
type journal_item = {
  key : string;
  stamp : string;
  label : string;
  subject : string;
  body : record_body;
}

type hit_direction = Previous | Next

let journal_tabs = [Tab_timeline;Tab_changes;Tab_evidence;Tab_workspace]
let next_tab active direction =
  let tabs = if direction=Next then journal_tabs else List.rev journal_tabs in
  let index = Option.get (List.find_index ((=) active) tabs) in
  List.nth tabs ((index+1) mod List.length tabs)

type approval_prompt = {
  call_id : string;
  title : string;
  preview_lines : string list;
  always_scope : string option;
  denying_with_feedback : bool;
  feedback_buf : string;
}

type evidence_badge = {
  status : [ `Verified | `Validated | `Incomplete | `Stale | `Uncertain
             | `Blocked | `Unavailable | `Cancelled | `Contradicted ];
  label : string;
  receipt_detail : string;
  expanded : bool;
}

type hitbox_action =
  | Click_card of int
  | Click_journal
  | Click_plan
  | Click_task of int
  | Click_close
  | Click_open
  | Click_search
  | Click_pick of hit_direction
  | Click_record of string
  | Click_command of string
  | Click_tab of inspector_tab
  | Click_approval of [ `Allow | `Always | `Diff | `Deny ]
  | Click_evidence
  | Click_model of string
  | Click_provider of string

type hitbox = {
  row : int;
  col_start : int;
  col_end : int;
  action : hitbox_action;
}

type virtual_line = {
  text : string;
  mk_hitboxes : int -> hitbox list;
}

type chat_message =
  | Chat_user of string
  | Chat_assistant of string

type pending_action =
  | Action_plan of int * Tasks.change
  | Action_show of panel
  | Action_open_models
  | Action_open_providers
  | Action_switch_provider of string
  | Action_trust
  | Action_untrust
  | Action_revoke
  | Action_undo
  | Action_verify of string list
  | Action_rewind
  | Action_fork
  | Action_worktree
  | Action_publish
  | Action_discard
  | Action_shell_escape of string

type approval_decision =
  | Decision_allow
  | Decision_always
  | Decision_cancel
  | Decision_deny of string

type token_limit = Context_window of int | Estimated_window of int | Input_limit of int

let format_tokens n =
  if n >= 1000 && n mod 1000 = 0 then Printf.sprintf "%dk" (n / 1000)
  else string_of_int n

type picker = Models | Providers of (string * string) list

type model = {
  cols : int;
  rows : int;
  glyph_tier : Glyphs.tier;
  theme_mode : Theme.mode;
  workspace_label : string;
  session_label : string;
  provider_label : string;
  model_label : string;
  mutation_mode : string;
  used_tokens : int option;
  workspace_trusted : bool;
  cache_hit_pct : int option;
  cost_usd : float option;
  panel : panel option;
  plan : Tasks.t;
  plan_local : bool;
  checklist_after : int;
  task_index : int;
  task_filter : int option;
  history_query : string;
  searching : bool;
  task_input : string option;
  plan_notice : string option;
  selected_card : int option;
  output_offset : int;
  plan_offset : int;
  reader : journal_item option;
  reader_offset : int;
  active_tab : inspector_tab;
  journal : (inspector_tab * journal_item list) list;
  journal_selection : (inspector_tab * string) list;
  palette_open : bool;
  palette_selected : int option;
  palette_query : string;
  picker : picker option;
  available_models : string list;
  model_limits : (string * token_limit) list;
  model_details : (string * string) list;
  picker_query : string;
  picker_selected : int;
  composer : string;
  pasted : bool;
  messages : chat_message list;
  pending_prompt : string option;
  pending_action : pending_action option;
  approval_decision : approval_decision option;
  streaming_reply : string option;
  cards : tool_card list;
  approval : approval_prompt option;
  review_offset : int option;
  evidence : evidence_badge option;
  scroll_offset : int;
  auto_scroll : bool;
  status_flash : string option;
  quit_requested : bool;
  hitboxes : hitbox list;
}

let selected_limit m = List.assoc_opt m.model_label m.model_limits

let commands = [
  "/models", (Action_open_models, "Choose a model for this provider");
  "/providers", (Action_open_providers, "Switch for this session   /provider NAME");
  "/history", (Action_show Commands, "Browse commands and output   Ctrl+O");
  "/journal", (Action_show Journal, "Activity, changes and checks   Ctrl+B");
  "/trust", (Action_trust, "Review and grant trust for this workspace");
  "/untrust", (Action_untrust, "Revoke workspace trust and disable workspace tools");
  "/verify", (Action_verify [], "Run checks, optionally --implementation PATH in a worktree");
  "/undo", (Action_undo, "Undo the last guarded file change");
  "/rewind", (Action_rewind, "Remove the last conversation turn, not file changes");
  "/fork", (Action_fork, "Branch the current conversation");
  "/revoke", (Action_revoke, "Clear all Always approvals for this live session");
  "/worktree", (Action_worktree, "Enter an isolated Git worktree");
  "/publish", (Action_publish, "Review and publish isolated changes to the base repository");
  "/plan", (Action_show Plan, "Review tasks and inspect related commands");
  "/discard", (Action_discard, "Review and discard the isolated worktree");
]

let slash_commands = List.map (fun (name, (_, description)) -> name, description) commands

let create ~cols ~rows ~workspace_label ~model_label =
  {
    cols;
    rows;
    glyph_tier = Unicode;
    theme_mode = Obsidian;
    workspace_label;
    session_label = "live";
    provider_label = "";
    model_label;
    mutation_mode = "direct-guarded";
    used_tokens = None;
    workspace_trusted = false;
    cache_hit_pct = None;
    cost_usd = None;
    panel = None;
    plan = Tasks.empty; plan_local=false; checklist_after=0; task_index=0; task_filter=None; history_query=""; searching=false; task_input=None; plan_notice=None;
    selected_card = None;
    output_offset = 0;
    plan_offset = 0;
    reader=None; reader_offset=0;
    active_tab = Tab_timeline;
    journal=[]; journal_selection=[];
    palette_open = false;
    palette_selected = None;
    palette_query = "";
    picker = None;
    available_models = [];
    model_limits = [];
    model_details = [];
    picker_query = "";
    picker_selected = 0;
    composer = ""; pasted=false;
    messages = [];
    pending_prompt = None;
    pending_action = None;
    approval_decision = None;
    streaming_reply = None;
    cards = [];
    approval = None;
    review_offset = None;
    evidence = None;
    scroll_offset = 0;
    auto_scroll = true;
    status_flash = None;
    quit_requested = false;
    hitboxes = [];
  }

let contains_ci ~needle ~hay =
  let q = String.lowercase_ascii needle in
  let h = String.lowercase_ascii hay in
  Laccolith_core.Substring.includes ~needle:q h

let provider_argument query =
  String.starts_with ~prefix:"/provider " query || String.starts_with ~prefix:"provider " query

let filter_commands query =
  if provider_argument query then [] else
  let q = String.trim query in
  if q = "" then slash_commands
  else
    List.filter
      (fun (cmd, desc) -> contains_ci ~needle:q ~hay:(cmd ^ " " ^ desc))
      slash_commands

let picker_matches m =
  let ids = match m.picker with
    | None -> []
    | Some Models -> m.available_models
    | Some (Providers routes) -> List.map fst routes in
  let q = String.trim m.picker_query in
  if q = "" then ids
  else List.filter (fun id -> contains_ci ~needle:q ~hay:id) ids

let current_plan m =
  let rec latest = function
    | [] -> []
    | Chat_user _ :: rest -> latest rest
    | Chat_assistant text :: rest ->
        match Checklist.parse text with [] -> latest rest | items -> items in
  (* A user reset retires earlier fallback checklists too. Keep the messages
     visible and allow future replies to start a fresh checklist. *)
  let rec after n = function
    | items when n=0 -> items
    | [] -> []
    | Chat_user _ :: rest when n=1 -> List.drop_while (function
        | Chat_assistant _ -> true | Chat_user _ -> false) rest
    | Chat_user _ :: rest -> after (n-1) rest
    | Chat_assistant _ :: rest -> after n rest in
  latest (List.rev (after m.checklist_after m.messages))

let selected_task m = List.nth_opt m.plan.tasks (max 0 m.task_index)

let visible_cards m =
  if m.task_filter=None && m.history_query="" then m.cards
  else List.filter (fun c ->
    (m.task_filter=None || c.task_id=m.task_filter) &&
    (m.history_query="" || contains_ci ~needle:m.history_query ~hay:c.summary)) m.cards

let card_index m =
  let last = max 0 (List.length (visible_cards m) - 1) in
  min last (max 0 (Option.value ~default:last m.selected_card))

let journal_items m = Option.value ~default:[] (List.assoc_opt m.active_tab m.journal)

let journal_index m =
  let key = List.assoc_opt m.active_tab m.journal_selection in
  List.find_index (fun item -> Some item.key=key) (journal_items m) |> Option.value ~default:0

let add_card m card =
  let m = if m.panel = Some Commands then m
    else {m with selected_card=None; output_offset=0} in
  {m with cards=m.cards @ [card]}

let reset_history m cards =
  {m with cards; panel=None; task_index=0; task_filter=None; history_query=""; searching=false; task_input=None; plan_notice=None; selected_card=None; output_offset=0; plan_offset=0;
    reader=None; reader_offset=0; journal_selection=[]; hitboxes=[]; auto_scroll=true}
