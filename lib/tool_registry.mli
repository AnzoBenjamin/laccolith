open Types

type mode = Pipe | Pty
val mode_name : mode -> string

type read =
  | Update_plan of {revision : int; tasks : Plan.task list}
  | Read_file of Rel_path.t
  | List_dir of Rel_path.t option
  | Glob of string option
  | Grep of string
  | Outline of Rel_path.t

type edit = {path : Rel_path.t; old_text : string; new_text : string}
type write =
  | Edit_file of edit
  | Create_file of {path : Rel_path.t; content : string}
  | Delete_file of Rel_path.t
  | Move_file of {src : Rel_path.t; dst : Rel_path.t}
  | Edit_files_transaction of edit list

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

(** Preserve duplicate keys in every object. Scalars other than strings,
    including null, are [Other]. Decoding cannot authorize execution. *)
type value = Text of string | Object of arguments | Array of value list | Other
and arguments = (string * value) list
val decode : name:string -> arguments -> (call, string) result

(** The plan journal and live requests share a task format. *)
val decode_tasks : value -> (Plan.task list, string) result
