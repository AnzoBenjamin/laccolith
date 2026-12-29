(* Host-owned, live-session rules only. A journal row records a decision;
   it is never loaded into this table as authority. The single-use proposal
   (and its own expiry, basis and write fence) is required even for a hit. *)
open Laccolith_core
open Laccolith_host
open Laccolith_provider

type key =
  | Edit of string
  | Command of string list * Tool_dispatch.mode * string * string

type scope = { key : key; before : string; after : string; label : string }
type grant = { origin : string; issued : float; expected : string }
type binding = { workspace : string; session : string; trust : string;
                 route : string; endpoint : string; model : string }
type t = { mutable binding : binding option; grants : (key, grant) Hashtbl.t }

let create () = {binding=None; grants=Hashtbl.create 8}
let clear t = t.binding <- None; Hashtbl.clear t.grants
let lifetime = 3600.

let bind t (ctx : Workspace_tools.host_ctx) (route : Request_builder.resolved_route) =
  let workspace_root = ctx.workspace_root in
  let workspace = Types.Id.to_string ctx.workspace_id in
  let binding =
    if Workspace_state.identity workspace_root <> workspace then None
    else Option.map (fun trust -> {workspace; session=ctx.session_id; trust;
      route=route.name; endpoint=route.url; model=route.model}) (Workspace_state.trust_epoch ~workspace_root) in
  if t.binding <> binding then (clear t; t.binding <- binding);
  binding

let executable root exe =
  Native_worker.run ~label:"command identity" @@ fun () ->
  try
    let path = Unix.realpath (Laccolith_sys.Proc.executable exe) in
    let stat = Unix.stat path in
    if stat.st_kind <> Unix.S_REG || stat.st_size > 128 * 1024 * 1024 ||
       String.starts_with ~prefix:(Unix.realpath root ^ "/") path then None
    else Some (path, Digest.BLAKE256.file path |> Digest.BLAKE256.to_hex)
  with Unix.Unix_error _ | Sys_error _ -> None

let scope (ctx : Workspace_tools.host_ctx) (proposal : Tool_dispatch.proposal) =
  match proposal.repeat with
  | Further_edits path ->
      if Workspace_state.is_policy_file path then None
      else Some {key=Edit path; before=proposal.preimage; after=proposal.postimage;
                 label=Printf.sprintf "Further edits to %S on top of the last result" path}
  | Exact_argv _ when Sys.win32 -> None
  | Exact_argv (mode, (exe :: _ as argv)) ->
      Option.map (fun (path,digest) ->
        let name = match mode with Tool_dispatch.Pipe -> "pipe" | Pty -> "pty" in
        let label = Printf.sprintf "Only this exact %s command (%s); project code may change" name path in
        {key=Command (argv,mode,path,digest); before=""; after=""; label})
        (executable ctx.workspace_root exe)
  | Exact_argv (_,[]) | Invalidate_paths _ | Once -> None

let description s = s.label ^ " · live session, up to 1h"

let valid grant =
  let elapsed = Unix.gettimeofday () -. grant.issued in
  elapsed >= 0. && elapsed < lifetime

let lookup t scope =
  match Hashtbl.find_opt t.grants scope.key with
  | None -> None
  | Some grant ->
      if not (valid grant) || grant.expected <> scope.before then (
        Hashtbl.remove t.grants scope.key;
        None)
      else Some grant

let invalidate_paths t (proposal : Tool_dispatch.proposal) =
  match proposal.repeat with
  | Invalidate_paths paths -> List.iter (fun path -> Hashtbl.remove t.grants (Edit path)) paths
  | Exact_argv _ | Further_edits _ | Once -> ()

let start origin = {origin; issued=Unix.gettimeofday (); expected=""}

let finish t scope grant ~ok =
  if ok then Hashtbl.replace t.grants scope.key {grant with expected=scope.after}
  else Hashtbl.remove t.grants scope.key
