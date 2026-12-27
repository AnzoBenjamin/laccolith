open Laccolith_tui.Tui_model
module Store = Laccolith_store
module Json = Yojson.Basic
module Digest = Laccolith_core.Types.Content_digest

(* The activity list describes actions, not the multiple internal events
   that admit and settle them. The full audit stream remains in replay. *)
let actions = [
  "rewind","Conversation rewound";
  "approvals_revoked.v1","Saved approvals cleared";
  "worktree_entered","Worktree opened";
  "worktree_published","Worktree published";
  "worktree_discarded","Worktree discarded";
  "context_reset.v1","Model context reset";
  "attempt_uncertain","Provider outcome unknown";
  "turn_stopped","Turn stopped";
]

let plan_label payload =
  try match Json.from_string payload with
    | `List [_;_;action] ->
        (match Planning.decode action with
         | Review -> "Review started" | Accept -> "Review ended" | Clear -> "Plan cleared"
         | Add title -> "Added " ^ title | Move _ -> "Tasks reordered"
         | Set (_,Active) -> "Task started"
         | Set (_,status) -> "Task marked " ^ Laccolith_core.Plan.name status
         | Update tasks -> Printf.sprintf "Updated %d %s" (List.length tasks)
             (if List.length tasks=1 then "task" else "tasks"))
    | _ -> "Update unavailable"
  with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> "Update unavailable"

let activity cards (e:Store.journal_entry) =
  let key = string_of_int e.seq in
  let item label subject body = {key;stamp=e.created_at;label;subject;body} in
  let event label subject fields = item label subject (Fields (fields @ ["Event",key])) in
  match e.kind with
  | "observation.v1" ->
      let id = Laccolith_host.Tool_dispatch.extract_json_string "id" e.payload in
      (match Option.bind id (Hashtbl.find_opt cards) with
       | Some card -> item "" "" (Capture card)
       | None -> event "Command" "Result unavailable" [])
  | "user_prompt" | "assistant_reply" ->
      let who = if e.kind="user_prompt" then "You" else "Reply" in
      let text = String.trim e.payload in
      let summary = match String.index_opt text '\n' with
        | None -> text | Some i -> String.sub text 0 i ^ "…" in
      event who summary ["Message",text]
  | "plan_change.v1" ->
      let label = plan_label e.payload in
      event "Plan" label ["Action",label]
  | kind ->
      let label = List.assoc kind actions in
      let fields = match kind with
        | "worktree_entered" | "worktree_discarded" -> ["Folder",e.payload]
        | "worktree_published" -> ["Changes",e.payload]
        | "turn_stopped" -> ["Reason",e.payload]
        | _ -> [] in
      event "Session" label (("Action",label)::fields)

let sections (ctx:Laccolith_host.Workspace_tools.host_ctx) ~workspace cards =
  let store = ctx.store and session_id = ctx.session_id in
  let by_id = Hashtbl.create 32 in
  List.iter (fun card -> Hashtbl.replace by_id card.id card) cards;
  let kinds = ["user_prompt";"assistant_reply";"observation.v1";"plan_change.v1"] @ List.map fst actions in
  let timeline = Store.recent_activity store ~session_id ~kinds ~limit:100
    |> List.map (activity by_id) in
  let changes = Store.recent_edit_receipts store ~session_id ~limit:100
    |> List.map (fun (r:Store.edit_receipt) ->
      {key=r.id;stamp=r.created_at;label="File";subject=r.rel_path;
       body=Fields ["File",r.rel_path; "Receipt",r.id;
                    "Before",Digest.to_hex r.preimage_digest; "After",Digest.to_hex r.postimage_digest]}) in
  let checks = List.fold_left (fun acc card ->
    if card.kind<>`Check then acc else
      {key=card.id;stamp="";label="";subject="";body=Capture card}::acc) [] cards in
  let settings = List.map (fun (label,subject) ->
    {key=label;stamp="";label;subject;body=Fields [label,subject]}) workspace in
  [Tab_timeline,timeline; Tab_changes,changes; Tab_evidence,checks; Tab_workspace,settings]
