open Laccolith_core
open Laccolith_agents.Context_compiler
open Laccolith_host

type t = {digest:string; files:(string * string) list}
let capture ~workspace_root =
  let digest,files = Workspace_state.instruction_set ~workspace_root in {digest;files}
let trusted t = t.digest<>"withheld"
let applicable t paths = Config_trust.applicable_instructions ~paths t.files
let names t = List.map fst (applicable t [])
let render t paths =
  applicable t paths |> List.map (fun (rel,body) ->
    Printf.sprintf "--- %s ---\n%s" rel (Disclosure_policy.text body))

let targets name arguments =
  let open Tool_registry in
  let path = Types.Rel_path.to_string in
  match Tool_dispatch.decode ~name arguments with
  | Ok (Read (Read_file p | Outline p | List_dir (Some p))
       | Write (Create_file {path=p;_} | Edit_file {path=p;_} | Delete_file p)) -> [path p]
  | Ok (Write (Move_file {src;dst})) -> [path src;path dst]
  | Ok (Write (Edit_files_transaction edits)) -> List.map (fun e -> path e.path) edits
  | Error _ | Ok (Run_command _ | Read (List_dir None | Grep _ | Glob _ | Update_plan _)) -> []

(* Only explicit attachments and typed path-bearing calls in the current
   turn select instructions. Tool output and file contents are never parsed
   for directives or treated as an extension of a trust grant. *)
let paths ~attachments transcript =
  List.fold_left (fun paths -> function
    | User_msg _ -> attachments
    | Tool_exchange {tool_name;arguments;_} -> targets tool_name arguments @ paths
    | Step_boundary | Assistant_msg _ -> paths) attachments transcript |> List.sort_uniq String.compare

let unseen t ~seen ~targets =
  let known = applicable t seen in
  applicable t targets |> List.exists (fun file -> not (List.mem file known))

let notice (ctx:Workspace_tools.host_ctx) t =
  let previous = Laccolith_store.recent_activity ctx.store ~session_id:ctx.session_id
    ~kinds:["instruction_set.v1"] ~limit:1 in
  match previous with
  | row::_ when row.payload<>t.digest ->
      Some (if trusted t then "Project instructions changed. Using the newly approved instruction set."
            else "Project instructions or trust changed. Prior context and workspace tools are withheld.")
  | _ -> None
