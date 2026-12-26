(* Shared by the reducer and frame renderer. Fields hold original data, not
   terminal encodings; Tui_model re-exports the types and selectors. *)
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
  always_scope : string option;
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

type virtual_line = {
  text : string;
  mk_hitboxes : int -> hitbox list;
}

type chat_message =
  | Chat_user of string
  | Chat_assistant of string

type pending_action =
  | Action_open_models
  | Action_trust
  | Action_untrust
  | Action_revoke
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
  | Decision_cancel
  | Decision_deny of string

type token_limit = Context_window of int | Input_limit of int

let format_tokens n =
  if n >= 1000 && n mod 1000 = 0 then Printf.sprintf "%dk" (n / 1000)
  else string_of_int n

type model = {
  cols : int;
  rows : int;
  glyph_tier : Glyphs.tier;
  theme_mode : Theme.mode;
  workspace_label : string;
  session_label : string;
  model_label : string;
  mutation_mode : string;
  used_tokens : int option;
  workspace_trusted : bool;
  cache_hit_pct : int option;
  cost_usd : float option;
  drawer_open : bool;
  active_tab : inspector_tab;
  timeline_lines : string list;
  changes_lines : string list;
  workspace_lines : string list;
  palette_open : bool;
  palette_query : string;
  models_picker_open : bool;
  available_models : string list;
  model_limits : (string * token_limit) list;
  model_details : (string * string) list;
  models_query : string;
  models_selected : int;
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
  hover_row : int option;
  scroll_offset : int;
  auto_scroll : bool;
  status_flash : string option;
  quit_requested : bool;
  hitboxes : hitbox list;
}

let selected_limit m = List.assoc_opt m.model_label m.model_limits

let commands = [
  "/models", (Action_open_models, "Browse and switch provider models");
  "/trust", (Action_trust, "Review and grant trust for this workspace");
  "/untrust", (Action_untrust, "Revoke workspace trust and disable workspace tools");
  "/verify", (Action_verify, "Run the project verification profile");
  "/undo", (Action_undo, "Undo the last guarded file change");
  "/rewind", (Action_rewind, "Remove the last conversation turn, not file changes");
  "/fork", (Action_fork, "Branch the current conversation");
  "/revoke", (Action_revoke, "Clear all Always approvals for this live session");
  "/worktree", (Action_worktree, "Enter an isolated Git worktree");
  "/publish", (Action_publish, "Review and publish isolated changes to the base repository");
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
    model_label;
    mutation_mode = "direct-guarded";
    used_tokens = None;
    workspace_trusted = false;
    cache_hit_pct = None;
    cost_usd = None;
    drawer_open = cols >= 140;
    active_tab = Tab_timeline;
    timeline_lines = [];
    changes_lines = [];
    workspace_lines = [];
    palette_open = false;
    palette_query = "";
    models_picker_open = false;
    available_models = [];
    model_limits = [];
    model_details = [];
    models_query = "";
    models_selected = 0;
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
