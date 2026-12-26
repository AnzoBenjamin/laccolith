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

let rec drop_turn = function
  | [] -> []
  | (_, User_msg _) :: rest -> rest
  | _ :: rest -> drop_turn rest

(* Policy can complete reads before writes. Restore provider order within
   each batch without coalescing consecutive tool-only model steps. *)
let ordered_batch order exchanges =
  let rank = function
    | Tool_exchange item ->
        let id = Types.Id.to_string item.call_id in
        Option.value ~default:max_int (List.find_index (String.equal id) order)
    | _ -> max_int in
  List.stable_sort (fun a b -> compare (rank a) (rank b)) exchanges

type history = (string option * transcript_item) list

(* Checkpoints only occur between turns. The latest turn is first so rewind
   can discard it without rebuilding everything that preceded it. *)
let extend history entries =
  let transcript = ref history and order = ref [] and items = ref [] in
  let staged = ref None and current = ref None in
  let push item = transcript := (!current,item) :: !transcript in
  let flush () =
    if !items <> [] then (
      push Step_boundary;
      List.iter push (ordered_batch !order (List.rev !items));
      items := []);
    order := [] in
  List.iter (fun (e : Store.journal_entry) ->
    match e.kind with
    | "disclosure_scope.v1" -> staged := Some e.payload
    | "user_prompt" ->
        flush (); current := !staged; staged := None; push (User_msg e.payload)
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
        transcript := List.map (fun (_,item) -> None,item) !transcript
    | "rewind" -> flush (); transcript := drop_turn !transcript
    | "run_event.v1" ->
        (match Journal_codec.decode_event e.payload with
         | Ok (Model_tool_batch batch) ->
             flush ();
             order := List.map (fun (r : State_machine.tool_request) ->
                 Types.Id.to_string r.call_id) batch
         | _ -> ())
    | _ -> ()) entries;
  flush ();
  !transcript

let items ?scope history =
  (* A destination or trust change starts a new provider context, without
     rewriting audit history or joining fragments of unrelated tool batches. *)
  let rec eligible acc = function
    | (tag,item) :: rest when scope = None || tag = scope -> eligible (item :: acc) rest
    | _ -> acc in
  eligible [] history

let project ?scope entries = items ?scope (extend [] entries)

let last_prompt ~scope entries =
  List.find_map (function User_msg text -> Some text | _ -> None)
    (List.rev (project ~scope entries))

let chat history =
  let open Laccolith_tui.Tui_model in
  List.filter_map (function
    | User_msg text -> Some (Chat_user text)
    | Assistant_msg text -> Some (Chat_assistant text)
    | Tool_exchange _ | Step_boundary -> None) (items history)

let messages entries = chat (extend [] entries)
