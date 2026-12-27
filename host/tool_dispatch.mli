type display =
  | Model_result
  | Read_contents of string
  | Applied_patch of string list
  | Captured of { command : string; pty : bool; capture : Workspace_tools.cmd_result }

type dispatch_outcome = {
  display : display;
  ok : bool;
  summary : string;
  detail : string;
  output_for_model : string;
  card_kind : [ `Read | `Search | `Edit | `Shell ];
  target_rel_path : string option;
}

val decode : name:string -> string -> (Laccolith_core.Tool_registry.call,string) result
val decode_tasks : Yojson.Basic.t -> (Laccolith_core.Plan.task list, string) result
val classify_risk : string -> Laccolith_core.State_machine.risk_class
val extract_json_string : string -> string -> string option

type mode = Laccolith_core.Tool_registry.mode = Pipe | Pty
type repeat_policy = Further_edits of string | Exact_argv of mode * string list
                   | Invalidate_paths of string list | Once

type proposal = private {
  digest : string;
  preimage : string;
  postimage : string;
  title : string;
  lines : string list;
  repeat : repeat_policy;
  apply : ?operation_id:string -> ?should_cancel:(unit -> bool) -> unit -> dispatch_outcome;
}

(** Read requests can only return an observation. Preparation can only
    return a one-use proposal or a refusal. Neither request grants approval. *)
type _ request =
  | Execute_read : dispatch_outcome request
  | Prepare : Agent_timeouts.t -> (proposal, string) result request

val dispatch : 'a request -> Workspace_tools.host_ctx -> name:string -> arguments_json:string -> 'a
val execute_read : Workspace_tools.host_ctx -> name:string -> arguments_json:string -> dispatch_outcome

(** A one-use proposal. The host must obtain authority before calling [apply]. *)
val prepare : ?timeouts:Agent_timeouts.t -> Workspace_tools.host_ctx -> name:string -> arguments_json:string ->
  (proposal, string) result
