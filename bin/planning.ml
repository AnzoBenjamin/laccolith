open Laccolith_core
open Plan
module Json = Yojson.Basic
module Store = Laccolith_store

(* The plan is session state, independent of conversation rewind. A destination
   change never transfers task labels to the new model. *)
type state = { plan:Plan.t; owner:string option; shared:bool;
               turn:int; last_update:int option; cleared_turn:int }
let empty = {plan=Plan.empty; owner=None; shared=true; turn=0; last_update=None; cleared_turn=0}
let ( let* ) = Result.bind
let number s = match int_of_string_opt s with
  | Some n when n>=0 && string_of_int n=s -> n
  | _ -> raise Exit

let task_json (t:task) = `Assoc [
  "id", `String (if t.id=0 then "new" else string_of_int t.id);
  "title",`String t.title; "status",`String (name t.status)]

let decode_tasks = function
  | `List items when List.length items<=100 ->
      List.map (function
        | `Assoc fields when List.sort compare (List.map fst fields)=["id";"status";"title"] ->
            let get k = Json.Util.to_string (List.assoc k fields) in
            let id = match get "id" with "new" -> 0 | s -> let n = number s in if n=0 then raise Exit else n in
            let status = match parse (get "status") with Some s -> s | None -> raise Exit in
            {id;title=get "title";status}
        | _ -> raise Exit) items
  | _ -> raise Exit

let encode = function
  | Update ts -> `List [`String "update"; `List (List.map task_json ts)]
  | Add title -> `List [`String "add"; `String title]
  | Set (id,s) -> `List [`String "set";`Int id;`String (name s)]
  | Move (id,n) -> `List [`String "move";`Int id;`Int n]
  | Review -> `String "review" | Accept -> `String "accept" | Clear -> `String "clear"

let decode = function
  | `List [`String "update"; items] -> Update (decode_tasks items)
  | `List [`String "add"; `String title] -> Add title
  | `List [`String "set";`Int id;`String s] ->
      (match parse s with Some status -> Set (id,status) | None -> raise Exit)
  | `List [`String "move";`Int id;`Int n] -> Move (id,n)
  | `String "review" -> Review | `String "accept" -> Accept | `String "clear" -> Clear
  | _ -> raise Exit

let visible state scope = state.shared && (state.owner=None || state.owner=Some scope)

let change state ~scope ~revision action =
  let* () = match action with
    | Update _ when not (visible state scope) -> Error "Plan is local to an earlier context"
    | _ -> Ok () in
  let* plan = Plan.apply state.plan ~revision action in
  let owner = if plan.tasks=[] then None else
    match state.owner with None -> Some scope | prior -> prior in
  let shared = plan.tasks=[] || (state.shared && owner=Some scope) in
  let last_update = match action with
    | Update _ -> Some state.turn | Clear -> None | _ -> state.last_update in
  let cleared_turn = if action=Clear then state.turn else state.cleared_turn in
  let payload = Json.to_string (`List [`String scope; `Int revision; encode action]) in
  if Store.redact_secrets payload<>payload then Error "Sensitive task data withheld"
  else Ok ({state with plan;owner;shared;last_update;cleared_turn}, ("plan_change.v1",payload))

let extend initial entries =
  let exclude_turn state =
    if state.last_update=Some state.turn then {state with shared=false} else state in
  let rec loop state = function
    | [] -> Ok state
    | (e:Store.journal_entry)::rest ->
        match e.kind with
        | "plan_change.v1" ->
            (match Json.from_string e.payload with
             | `List [`String scope;`Int revision;action] ->
                 let* next,row = change state ~scope ~revision (decode action) in
                 if row<>(e.kind,e.payload) then Error "Noncanonical plan event" else loop next rest
             | _ -> Error "Invalid plan event")
        | kind when String.starts_with ~prefix:"plan_change." kind -> Error "Unknown plan event version"
        | "user_prompt" -> loop {state with turn=state.turn+1} rest
        | "rewind" ->
            let turn = max 0 (state.turn-1) in
            loop {(exclude_turn state) with turn;cleared_turn=min state.cleared_turn turn} rest
        | "context_reset.v1" when state.plan.tasks<>[] -> loop {state with shared=false} rest
        | "run_event.v1" when state.last_update=Some state.turn ->
            (match Journal_codec.decode_event e.payload with
             | Ok (Turn_stopped Cancelled) -> loop (exclude_turn state) rest
             | _ -> loop state rest)
        | _ -> loop state rest in
  try loop initial entries with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> Error "Invalid plan event"

let propose state ~scope arguments =
  let* call = Laccolith_host.Tool_dispatch.decode ~name:"update_plan" arguments in
  match call with
  | Tool_registry.Read (Update_plan {revision; tasks}) ->
      if String.length tasks>65536 then Error "Plan too large" else
      (try let items = decode_tasks (Json.from_string tasks) in
         change state ~scope ~revision:(number revision) (Update items)
       with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> Error "invalid field tasks")
  | _ -> Error "Expected update_plan"

let snapshot_json p =
  `Assoc ["revision",`String (string_of_int p.revision); "review",`Bool p.review;
          "tasks",`List (List.map task_json p.tasks)]

let snapshot p = Json.to_string (snapshot_json p)

let instruction state ~scope =
  (if state.plan.review then
    " Plan review is active. Inspect and propose a plan, then stop for user review. Writes and processes are disabled."
   else "") ^
  if not (visible state scope) then " The previous plan is private. Do not call update_plan."
  else
    " For multi-step work call update_plan alone before work and on progress changes. Use the session plan revision or 0 if absent. Keep one task in_progress during execution. When the active task is finished, call update_plan before replying, mark it completed, and leave the next pending task in_progress; if no task remains, leave all tasks completed. Do not infer completion from a single successful tool. Retain finished tasks. Progress is not verification."

(* Put task titles in user context, never in system instructions. This is
   ephemeral request data and cannot replace a recorded user prompt. *)
let context state ~scope transcript =
  if state.plan.revision=0 || not (visible state scope) then transcript else
  let open Laccolith_agents.Context_compiler in
  let rec inject acc = function
    | [] -> transcript
    | User_msg s :: earlier ->
        let prompt = s ^ "\n\n[Session plan data]\n" ^ snapshot state.plan in
        List.rev_append earlier (User_msg prompt::acc)
    | item::rest -> inject (item::acc) rest in
  inject [] (List.rev transcript)
