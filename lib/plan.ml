(* Workflow data only. Nothing in this reducer issues a workspace capability
   or changes the evidence status of a check. IDs survive moves and resets. *)
type status = Pending | Active | Completed | Blocked | Skipped
type task = {id:int; title:string; status:status}
type t = {revision:int; next_id:int; tasks:task list; review:bool}
type change =
  | Update of task list  (* 0 denotes a proposed new task *)
  | Add of string
  | Move of int * int
  | Set of int * status
  | Review
  | Accept
  | Clear

let empty = {revision=0; next_id=1; tasks=[]; review=false}
(* Review is orthogonal to trust and approval. No existing grant overrides it. *)
type operation = Inspect | Mutate | Execute | Verify | Reexecute
let permits p = function
  | Inspect -> true
  | Mutate | Execute | Verify | Reexecute -> not p.review

let statuses = [Pending,"pending"; Active,"in_progress"; Completed,"completed";
                Blocked,"blocked"; Skipped,"skipped"]
let name s = List.assoc s statuses
let parse s = List.find_map (fun (status,text) -> if text=s then Some status else None) statuses
let active p = List.find_opt (fun t -> t.status=Active) p.tasks
let focus p = match active p with
  | Some t -> Some t
  | None ->
      match List.find_opt (fun t -> t.status=Pending) p.tasks with
      | Some t -> Some t
      | None -> List.find_opt (fun t -> t.status=Blocked) p.tasks
let allowed_transition from_status to_status =
  match from_status,to_status with
  | Completed,Completed | Skipped,Skipped -> true
  | (Completed | Skipped),_ -> false
  | (Pending | Blocked),Completed -> false
  | _,_ -> true
let activate_first_pending tasks =
  let rec loop = function
    | [] -> []
    | t::rest when t.status=Pending -> {t with status=Active}::rest
    | t::rest -> t::loop rest
  in
  loop tasks
let advance_completed p tasks =
  match active p with
  | Some prior ->
      (match List.find_opt (fun t -> t.id=prior.id) tasks with
       | Some current when current.status=Completed &&
                          not (List.exists (fun t -> t.status=Active) tasks) ->
           activate_first_pending tasks
       | _ -> tasks)
  | None -> tasks
let valid_title s =
  String.length s <= 240 && String.trim s=s && s<>"" && String.is_valid_utf_8 s &&
  String.for_all (fun c -> c>=' ' && c<>'\127') s && Disclosure.redact s=s

let apply p ~revision change =
  let ( let* ) = Result.bind in
  let advance tasks next_id = Ok {p with tasks; next_id} in
  let add next_id title status =
    if not (valid_title title) then Error "Use a short, single-line title without credentials"
    else Ok {id=next_id;title;status} in
  let rec update acc next_id existing proposed =
    match existing,proposed with
    | [], [] -> advance (List.rev acc) next_id
    | [], {id=0;title;status}::tail when status=Pending || status=Active ->
        let* task = add next_id title status in
        update (task::acc) (next_id+1) [] tail
    | old::rest, t::tail when old.id=t.id && old.title=t.title ->
        let allowed = allowed_transition old.status t.status in
        if not allowed then Error "Start work before completing it. Finished tasks are locked."
        else update (t::acc) next_id rest tail
    | _ -> Error "Keep existing task IDs, titles and order. Append new pending or in_progress tasks." in
  if revision<>p.revision then Error "Stale plan revision"
  else
  let* next = match change with
    | Update [] -> Error "Expected at least one task"
    | Update tasks -> update [] p.next_id p.tasks tasks
    | Add title ->
        let* t = add p.next_id title Pending in advance (p.tasks @ [t]) (p.next_id+1)
    | Set (id,status) ->
        (match List.find_opt (fun t -> t.id=id) p.tasks with
         | None -> Error "Unknown task"
         | Some old when not (allowed_transition old.status status) ->
             Error "Start work before completing it. Finished tasks are locked."
         | Some _ ->
             advance (List.map (fun t ->
               if t.id=id then {t with status}
               else if status=Active && t.status=Active then {t with status=Pending}
               else t) p.tasks) p.next_id)
    | Move (id,by) ->
        let* i = List.find_index (fun t -> t.id=id) p.tasks |> Option.to_result ~none:"Unknown task" in
        if abs by<>1 || i+by<0 || i+by>=List.length p.tasks then Error "Already at the edge"
        else let tasks = Array.of_list p.tasks in
          let selected = tasks.(i) in
          tasks.(i) <- tasks.(i+by); tasks.(i+by) <- selected;
          advance (Array.to_list tasks) p.next_id
    | Review -> Ok {p with review=true}
    | Accept -> Ok {p with review=false}
    | Clear -> advance [] p.next_id in
  let next = {next with tasks=advance_completed p next.tasks} in
  if List.length next.tasks>100 then Error "Plan limit is 100 tasks"
  else if List.length (List.filter (fun t -> t.status=Active) next.tasks)>1 then
    Error "Only one task may be in progress"
  else if next=p && change<>Clear then Error "Plan unchanged"
  else Ok {next with revision=p.revision+1}
