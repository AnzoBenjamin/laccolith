open Types

type mode = Pipe | Pty
let mode_name = function Pipe -> "pipe" | Pty -> "pty"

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

type value = Text of string | Structured_json of string | Other
type arguments = (string * value) list

(* Each field contributes both a schema and a decoder. Combining fields fixes
   the argument shape before looking at any model-supplied values. *)
type 'a spec = {params : field list; parse : arguments -> ('a, string) result}
let ( let* ) = Result.bind
let ( let+ ) spec f =
  {params=spec.params; parse=(fun args -> Result.map f (spec.parse args))}
let ( and+ ) left right =
  let parse args =
    let* a = left.parse args in
    let* b = right.parse args in
    Ok (a, b)
  in
  {params=left.params @ right.params; parse}

let field ?default key kind convert =
  let parse args = match List.assoc_opt key args with
    | None -> (match default with Some v -> Ok v | None -> Error ("missing field " ^ key))
    | Some (Text s) when String.is_valid_utf_8 s && not (String.contains s '\000') -> convert s
    | Some _ -> Error ("invalid field " ^ key)
  in
  {params=[{key; kind; required=Option.is_none default}]; parse}

let structured key kind convert =
  let parse args = match List.assoc_opt key args with
    | Some (Structured_json json) -> convert json
    | Some _ -> Error ("invalid field " ^ key)
    | None -> Error ("missing field " ^ key) in
  {params=[{key;kind;required=true}];parse}

let text key = field key String Result.ok
let rel_path s = Rel_path.of_string s |> Result.map_error (fun _ -> "invalid or protected path")
let path key = field key String rel_path
let directory = field ~default:None "path" String (function
  | "" | "." -> Ok None
  | s -> Result.map Option.some (rel_path s))
let pattern = field ~default:None "pattern" String (fun s -> Ok (Some s))
let mode =
  let modes = List.map (fun m -> mode_name m, m) [Pipe; Pty] in
  field ~default:Pipe "mode" (Enum (List.map fst modes)) (fun s ->
    match List.assoc_opt s modes with Some m -> Ok m | None -> Error "invalid command mode")

type entry = {schema : schema; decode : arguments -> (call, string) result}
let declare risk wrap name description spec =
  {schema={name; description; risk; fields=spec.params};
   decode=(fun args -> Result.map wrap (spec.parse args))}
let read = declare State_machine.Read_only (fun op -> Read op)
let write = declare State_machine.Write_workspace (fun op -> Write op)
let process = declare State_machine.Process_exec (fun op -> Run_command op)

let entries = [
  read "update_plan" "Update session progress. Send the current revision and all tasks in order. Preserve IDs and titles. Append with id=new. Start before completing. Completing the active task activates the first pending task. Never grants permission."
    (let+ revision = text "revision"
     and+ tasks = structured "tasks" (Object_array [
       {key="id";kind=String;required=true}; {key="title";kind=String;required=true};
       {key="status";kind=Enum (List.map snd Plan.statuses);required=true}]) Result.ok in
     Update_plan {revision; tasks});
  read "read_file" "Read a workspace file via openat/O_NOFOLLOW"
    (let+ path = path "path" in Read_file path);
  read "list_dir" "List entries in a workspace directory when directory contents are needed to discover an unknown path"
    (let+ dir = directory in List_dir dir);
  read "glob" "List workspace files respecting .gitignore"
    (let+ pattern = pattern in Glob pattern);
  read "grep" "Search workspace files for a substring"
    (let+ query = text "query" in Grep query);
  read "outline" "Extract structural symbols from a workspace file"
    (let+ path = path "path" in Outline path);
  write "edit_file" "Apply an exact search/replace edit to a workspace file"
    (let+ path = path "path" and+ old_text = text "old_text" and+ new_text = text "new_text" in
     Edit_file {path; old_text; new_text});
  write "create_file" "Create a new file without replacing an existing path"
    (let+ path = path "path" and+ content = text "content" in Create_file {path; content});
  write "delete_file" "Delete a workspace file (pin its private recovery image)"
    (let+ path = path "path" in Delete_file path);
  write "move_file" "Move a workspace file to a new path without replacing a destination"
    (let+ src = path "src" and+ dst = path "dst" in Move_file {src; dst});
  write "edit_files_transaction" "Apply up to 16 exact edits atomically after reviewing every path and preimage."
    (let+ edits = structured "edits" (Object_array [
      {key="path";kind=String;required=true};
      {key="old_text";kind=String;required=true};
      {key="new_text";kind=String;required=true}]) Result.ok in
     Edit_files_transaction edits);
  process "run_command" "Run a bounded command in the workspace"
    (let+ command = text "command" and+ mode = mode in {command; mode});
]

let schemas = List.map (fun entry -> entry.schema) entries
let names = List.map (fun schema -> schema.name) schemas
let find name = List.find_opt (fun entry -> entry.schema.name = name) entries
let classify_risk name = match find name with
  | Some entry -> entry.schema.risk
  | None -> State_machine.Process_exec

let decode ~name args = match find name with
  | None -> Error "unknown tool"
  | Some entry ->
      let rec validate seen = function
        | [] -> entry.decode args
        | (key, _) :: rest ->
            if List.mem key seen then Error "duplicate field"
            else if not (List.exists (fun f -> f.key = key) entry.schema.fields) then
              Error "unexpected field"
            else validate (key :: seen) rest
      in
      validate [] args
