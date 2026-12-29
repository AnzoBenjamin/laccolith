open Types

type mode = Pipe | Pty
let mode_name = function Pipe -> "pipe" | Pty -> "pty"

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

type value = Text of string | Object of arguments | Array of value list | Other
and arguments = (string * value) list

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

let parse_object spec args =
  let rec validate seen = function
    | [] -> spec.parse args
    | (key, _) :: rest ->
        if List.mem key seen then Error "duplicate field"
        else if not (List.exists (fun f -> f.key = key) spec.params) then Error "unexpected field"
        else validate (key :: seen) rest
  in
  validate [] args

let argument ?default key kind convert =
  let parse args = match List.assoc_opt key args with
    | None -> (match default with Some v -> Ok v | None -> Error ("missing field " ^ key))
    | Some value -> convert value
  in
  {params=[{key; kind; required=Option.is_none default}]; parse}

let field ?default key kind convert =
  argument ?default key kind (function
    | Text s when String.is_valid_utf_8 s && not (String.contains s '\000') -> convert s
    | _ -> Error ("invalid field " ^ key))

(* The limits apply to compact array bytes, including quotes and escapes.
   Count the validated strings and punctuation without recreating JSON. *)
let quoted_bytes s =
  String.fold_left (fun n -> function
    | '"' | '\\' | '\b' | '\012' | '\n' | '\r' | '\t' -> n + 2
    | '\000'..'\031' | '\127' -> n + 6
    | _ -> n + 1) 2 s

let collection_bytes size = function
  | [] -> 2
  | first :: rest -> List.fold_left (fun n item -> n + 1 + size item) (2 + size first) rest

let rec compact_bytes = function
  | Text s -> quoted_bytes s
  | Object fields -> collection_bytes (fun (k,v) -> quoted_bytes k + 1 + compact_bytes v) fields
  | Array items -> collection_bytes compact_bytes items
  | Other -> 0 (* rejected by every spec before counting *)

let object_array key ~max_items ~max_bytes ~oversize ~bad_item item =
  let rec collect acc = function
    | [] -> Ok (List.rev acc)
    | Object fields :: rest ->
        let* value = parse_object item fields in
        collect (value :: acc) rest
    | _ -> Error bad_item
  in
  argument key (Object_array item.params) (function
    | Array items as array ->
        if items=[] || List.compare_length_with items max_items > 0 then
          Error (Printf.sprintf "%s must contain 1 to %d items" key max_items)
        else
          let* values = collect [] items in
          if compact_bytes array > max_bytes then Error oversize else Ok values
    | _ -> Error ("invalid field " ^ key))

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

let number key ~min s =
  match int_of_string_opt s with
  | Some n when n >= min && string_of_int n = s -> Ok n
  | _ -> Error ("invalid field " ^ key)

let task =
  let+ id = field "id" String (function "new" -> Ok 0 | s -> number "id" ~min:1 s)
  and+ title = text "title"
  and+ status = field "status" (Enum (List.map snd Plan.statuses))
      (fun s -> Plan.parse s |> Option.to_result ~none:"invalid field status") in
  Plan.{id; title; status}

let tasks = object_array "tasks" task ~max_items:100 ~max_bytes:65536
    ~oversize:"Plan too large" ~bad_item:"invalid field tasks"
let decode_tasks value = tasks.parse ["tasks", value]

let edit old_text =
  let+ path = path "path" and+ old_text = old_text and+ new_text = text "new_text" in
  {path; old_text; new_text}

let edits =
  let old_text = field "old_text" String (fun s ->
    if String.trim s = "" then Error "transaction old_text must be nonempty" else Ok s) in
  object_array "edits" (edit old_text) ~max_items:16 ~max_bytes:(1024 * 1024)
    ~oversize:"transaction request exceeds 1 MiB"
    ~bad_item:"each transaction edit must have exactly path, old_text, and new_text"

type entry = {schema : schema; decode : arguments -> (call, string) result}
let declare risk wrap name description spec =
  {schema={name; description; risk; fields=spec.params};
   decode=(fun args -> Result.map wrap (parse_object spec args))}
let read = declare State_machine.Read_only (fun op -> Read op)
let write = declare State_machine.Write_workspace (fun op -> Write op)
let process = declare State_machine.Process_exec (fun op -> Run_command op)

let entries = [
  read "update_plan" "Update session progress. Send the current revision and all tasks in order. Preserve IDs and titles. Append with id=new. Start before completing. Completing the active task activates the first pending task. Never grants permission."
    (let+ revision = field "revision" String (number "revision" ~min:0)
     and+ tasks = tasks in Update_plan {revision; tasks});
  read "read_file" "Read a workspace file via openat/O_NOFOLLOW"
    (let+ path = path "path" in Read_file path);
  read "list_dir" "List entries in a workspace directory when directory contents are needed to discover an unknown path"
    (let+ dir = directory in List_dir dir);
  read "glob" "List workspace files with nested .gitignore rules. Use * or ? within a segment, ** across directories, or a basename pattern at any depth."
    (let+ pattern = pattern in Glob pattern);
  read "grep" "Search workspace files for a substring"
    (let+ query = text "query" in Grep query);
  read "outline" "Extract structural symbols from a workspace file"
    (let+ path = path "path" in Outline path);
  write "edit_file" "Apply an exact search/replace edit to a workspace file"
    (let+ edit = edit (text "old_text") in Edit_file edit);
  write "create_file" "Create a new file without replacing an existing path"
    (let+ path = path "path" and+ content = text "content" in Create_file {path; content});
  write "delete_file" "Delete a workspace file (pin its private recovery image)"
    (let+ path = path "path" in Delete_file path);
  write "move_file" "Move a workspace file to a new path without replacing a destination"
    (let+ src = path "src" and+ dst = path "dst" in Move_file {src; dst});
  write "edit_files_transaction" "Preflight up to 16 exact edits, then perform ordered per-file installs. Intermediate changes are visible. On failure, attempt conditional rollback only where installed content and mode still match."
    (let+ edits = edits in Edit_files_transaction edits);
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
  | Some entry -> entry.decode args
