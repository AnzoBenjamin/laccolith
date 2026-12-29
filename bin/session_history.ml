(* The durable event stream is append-only. Rewind affects the conversation
   projection only, never receipt ownership, pending attempts or turn IDs. *)
open Laccolith_core
open Laccolith_agents.Context_compiler
open Laccolith_host
module Store = Laccolith_store

let field = Tool_dispatch.extract_json_string

let exchange (e : Store.journal_entry) =
  match field "call_id" e.payload, field "tool" e.payload,
        field "args" e.payload, field "result" e.payload with
  | Some id, Some tool_name, Some arguments, Some result ->
      Tool_exchange {call_id=Types.Id.call id; tool_name; arguments; result}
  | _ -> raise (Workspace_state.Unsafe_state "invalid journal tool exchange")

type entry = { scope : string option; item : transcript_item; cancelled : bool; context:string }

let attachment_paths prompt =
  let suffix = "\n\n--- @" in
  let at = String.find_all ~sub:suffix (fun i first -> min i first) prompt (String.length prompt) in
  Disclosure_policy.attachment_paths (String.sub prompt 0 at)

let latest_attachments history =
  List.find_map (function {item=User_msg s;_} -> Some (attachment_paths s) | _ -> None) history
  |> Option.value ~default:[]
type history = entry list

let rec drop_turn = function
  | [] -> []
  | {item=User_msg _; _} :: rest -> rest
  | _ :: rest -> drop_turn rest

(* Keep the cancelled turn visible locally and rewindable, but never include
   it in another provider request. Preserve scope changes as barriers. *)
let rec cancel_turn = function
  | [] -> []
  | ({item=User_msg _; _} as e) :: rest -> {e with cancelled=true} :: rest
  | e :: rest -> {e with cancelled=true} :: cancel_turn rest

(* Policy can complete reads before writes. Restore provider order within
   each batch without coalescing consecutive tool-only model steps. *)
let ordered_batch order exchanges =
  let rank = function
    | Tool_exchange item ->
        let id = Types.Id.to_string item.call_id in
        Option.value ~default:max_int (List.find_index (String.equal id) order)
    | _ -> max_int in
  List.stable_sort (fun a b -> compare (rank a) (rank b)) exchanges

(* Checkpoints only occur between turns. The latest turn is first so rewind
   can discard it without rebuilding everything that preceded it. *)
let extend history entries =
  let transcript = ref history and order = ref [] and items = ref [] in
  let staged = ref None and current = ref None in
  let context = ref "" in
  let push ?(context="") item = transcript := {scope= !current; item; cancelled=false;context} :: !transcript in
  let flush () =
    if !items <> [] then (
      push Step_boundary;
      List.iter push (ordered_batch !order (List.rev !items));
      items := []);
    order := [] in
  List.iter (fun (e : Store.journal_entry) ->
    match e.kind with
    | "disclosure_scope.v1" -> staged := Some e.payload
    | "prompt_context.v1" -> context := e.payload
    | "user_prompt" ->
        flush (); current := !staged; staged := None; push ~context:!context (User_msg e.payload); context := ""
    | "assistant_reply" ->
        (* The batch event precedes any text from the same assistant step.
           Keep its provider order until the exchanges have arrived. *)
        if !items <> [] then flush ();
        push (Assistant_msg e.payload)
    | "tool_exchange" -> items := exchange e :: !items
    | "context_reset.v1" ->
        (* Retain local history, but never send the interrupted prompt or its
           tool calls back to the model after acknowledging an unknown effect.
           A rewind may not remove this barrier. *)
        flush (); current := None; staged := None;
        transcript := List.map (fun e -> {e with scope=None}) !transcript
    | "rewind" -> flush (); transcript := drop_turn !transcript
    | "run_event.v1" ->
        (match Journal_codec.decode_event e.payload with
         | Ok (Model_tool_batch batch) ->
             flush ();
             order := List.map (fun (r : State_machine.tool_request) ->
                 Types.Id.to_string r.call_id) batch
         | Ok (Turn_stopped Cancelled) -> flush (); transcript := cancel_turn !transcript
         | _ -> ())
    | _ -> ()) entries;
  flush ();
  !transcript

let items ?scope history =
  (* A destination or trust change starts a new provider context, without
     rewriting audit history or joining fragments of unrelated tool batches. *)
  let rec eligible acc = function
    | e :: rest when scope = None || e.scope = scope ->
        if scope <> None && e.cancelled then eligible acc rest
        else let item = match scope,e.item with
          | Some _,User_msg prompt -> User_msg (prompt ^ e.context)
          | _ -> e.item in
          eligible (item :: acc) rest
    | _ -> acc in
  eligible [] history

let project ?scope entries = items ?scope (extend [] entries)

let last_prompt ~scope entries =
  (* Do not silently reexecute an earlier prompt if the latest was cancelled. *)
  let rec latest = function
    | [] -> None
    | e :: _ when e.cancelled || e.scope <> Some scope -> None
    | {item=User_msg text; _} :: _ -> Some text
    | _ :: rest -> latest rest in
  latest (extend [] entries)

let chat history =
  let open Laccolith_tui.Tui_model in
  List.filter_map (function
    | User_msg text -> Some (Chat_user text)
    | Assistant_msg text -> Some (Chat_assistant text)
    | Tool_exchange _ | Step_boundary -> None) (items history)

let messages entries = chat (extend [] entries)
