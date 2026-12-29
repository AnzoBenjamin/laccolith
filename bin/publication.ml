(* Publication is owned by the BASE session. These records only authorize
   observation of a plan, never apply, compensation, or checkout cleanup. *)
open Laccolith_core.Types
open Laccolith_host
module W = Laccolith_verify.Worktree
module IO = W.Make (Native_worker)
module Store = Laccolith_store
module Json = Yojson.Basic
module Ids = Map.Make(String)

type admission = {id:string; workspace:string; session:string; plan:W.plan}
type result = Installed | Observed_before | Observed_after
let state = function Installed -> "installed" | Observed_before -> "observed_before"
  | Observed_after -> "observed_after"
let hash bytes = Content_digest.(to_hex (of_string bytes))
let identity (ctx:Workspace_tools.host_ctx) = Id.to_string ctx.workspace_id
let describe a = ["operation_id", `String a.id; "workspace", `String a.workspace;
                  "session_scope", `String a.session]
let admission a =
  let fields = describe a @ ["plan",W.encode_plan a.plan] in
  let digest = hash (Json.to_string (`Assoc fields)) in
  Json.to_string (`Assoc (("digest",`String digest) :: fields))
let settlement a outcome = Json.to_string (`Assoc (describe a @ [
  "admission",`String (hash (admission a)); "state",`String (state outcome)]))

let project_from seen entries =
  let add (seen,open_ops,errors as acc) (e:Store.journal_entry) =
    if not (String.starts_with ~prefix:"publication_" e.kind) then acc else
    let bad () = seen,open_ops,("invalid_publication:" ^ string_of_int e.seq)::errors in
    try
      let open Json.Util in
      let fields = Json.from_string e.payload in
      let str k = member k fields |> to_string in
      let id = str "operation_id" in
      match e.kind with
      | "publication_admitted.v1" when id<>"" && not (Ids.mem id seen) ->
          (match W.decode_plan (member "plan" fields) with
           | None -> bad ()
           | Some plan ->
               let a = {id;plan;workspace=str "workspace";session=str "session_scope"} in
               if admission a <> e.payload then bad ()
               else Ids.add id () seen,Ids.add id a open_ops,errors)
      | "publication_settled.v1" ->
          (match Ids.find_opt id open_ops with
           | Some a when List.exists (fun s -> settlement a s = e.payload)
                     [Installed;Observed_before;Observed_after] -> seen,Ids.remove id open_ops,errors
           | _ -> bad ())
      | _ -> bad ()
    with Yojson.Json_error _ | Json.Util.Type_error _ -> bad () in
  List.fold_left add (seen,Ids.empty,[]) entries

let extend seen rows =
  let seen,ops,errors = project_from seen rows in
  seen, List.map fst (Ids.bindings ops) @ errors

let pending rows = snd (extend Ids.empty rows)
let entries (ctx:Workspace_tools.host_ctx) = Store.read_journal ctx.store ~session_id:ctx.session_id
let valid ctx = identity ctx = Workspace_state.identity ctx.workspace_root
let append (ctx:Workspace_tools.host_ctx) kind payload =
  if not (String.is_valid_utf_8 payload) || Store.redact_secrets payload <> payload then
    Error "publication record not losslessly representable"
  else try Store.append_event ctx.store ~session_id:ctx.session_id ~kind ~payload; Ok ()
  with Store.Storage_error -> Error "publication journal unavailable"
let settle ctx a s = append ctx "publication_settled.v1" (settlement a s)

let publish (ctx:Workspace_tools.host_ctx) (lease:W.lease) ~approved_patch =
  let root = ctx.workspace_root in
  if not (valid ctx) || lease.base_repo <> Native_worker.run (fun () -> Unix.realpath root) then Error "base workspace mismatch"
  else if pending (entries ctx) <> [] then Error "unresolved base publication"
  else
    let admit plan =
      let a = {id=Store.fresh_id ctx.store ~prefix:"publish"; plan;
        workspace=identity ctx;session=hash ctx.session_id} in
      if W.decode_plan (W.encode_plan plan) = None then Error "unsupported publication plan" else
      Result.map (fun () () -> settle ctx a Installed)
        (append ctx "publication_admitted.v1" (admission a)) in
    IO.publish ~admit lease ~approved_patch

let recover ctx =
  let _,ops,errors = project_from Ids.empty (entries ctx) in
  if errors=[] && valid ctx then Ids.iter (fun _ a ->
    if a.workspace=identity ctx && a.session=hash ctx.session_id then
      ignore (IO.observe ~base_repo:ctx.workspace_root a.plan (function
        | `Before -> settle ctx a Observed_before
        | `After -> settle ctx a Observed_after))) ops
