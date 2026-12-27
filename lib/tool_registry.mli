open Types

type mode = Pipe | Pty
val mode_name : mode -> string

type read =
  | Update_plan of {revision:string; tasks:string}
  | Read_file of Rel_path.t
  | List_dir of Rel_path.t option
  | Glob of string option
  | Grep of string
  | Outline of Rel_path.t

type write =
  | Edit_file of {path : Rel_path.t; old_text : string; new_text : string}
  | Create_file of {path : Rel_path.t; content : string}
  | Delete_file of Rel_path.t
  | Move_file of {src : Rel_path.t; dst : Rel_path.t}
  | Edit_files_transaction of string

type command = {command : string; mode : mode}
type call = Read of read | Write of write | Run_command of command

type kind = String | Enum of string list | Object_array of field list
and field = {key : string; kind : kind; required : bool}
type schema = {
  name : string;
  description : string;
  fields : field list;
  risk : State_machine.risk_class;
}

val schemas : schema list
val names : string list

(** Unknown names are gated as [Process_exec] and always fail [decode]. *)
val classify_risk : string -> State_machine.risk_class

(** Preserve duplicate keys and represent every non-string JSON value as
    [Other], including null. A decoded call is not permission to execute it. *)
type value = Text of string | Structured_json of string | Other
val decode : name:string -> (string * value) list -> (call, string) result
