type risk_class =
  | Read_only
  | Write_workspace
  | Process_exec

type dispatch_outcome = {
  ok : bool;
  summary : string;
  detail : string;
  output_for_model : string;
  card_kind : [ `Read | `Search | `Edit | `Shell ];
  target_rel_path : string option;
}

val classify_risk : string -> risk_class
val extract_json_string : string -> string -> string option
val preview_for_approval : name:string -> arguments_json:string -> string * string list
val suggested_allow_rule : name:string -> arguments_json:string -> Laccolith_core.Shell_policy.allow_rule option

val execute :
  ?explicitly_approved:bool ->
  Workspace_tools.host_ctx ->
  allow_rules:Laccolith_core.Shell_policy.allow_rule list ->
  name:string ->
  arguments_json:string ->
  dispatch_outcome
