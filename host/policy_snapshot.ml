open Laccolith_core.Types
module Sys_io = Laccolith_sys
exception Unavailable of string

let max_bytes = 64 * 1024
let names = ["AGENTS.md";"CLAUDE.md"]
let root_files = ["laccolith.toml";"AGENTS.md";"CLAUDE.md";".laccolith/AGENTS.md"]
let is_policy path = List.mem path root_files || List.mem (Filename.basename path) names
let hash bytes = Content_digest.(to_hex (of_string bytes))
type t = {instructions:(string * string) list; digest:string; instruction_digest:string}

let capture ~identity ~workspace_root =
  let bad path reason = raise (Unavailable ("Cannot pin " ^ path ^ " (" ^ reason ^ ")")) in
  let require path = function Ok x -> x | Error e -> bad path (Sys_io.error_to_string e) in
  let ws = require "workspace" (Sys_io.open_workspace workspace_root) in
  Fun.protect ~finally:(fun () -> ignore (Sys_io.close_workspace ws)) @@ fun () ->
  let remaining = ref (4 * 1024 * 1024) and visited = ref 0 and count = ref 0 in
  let read ~optional rel_path =
    match Sys_io.read_file_nofollow ws ~rel_path ~max_bytes with
    | Error Not_found when optional -> None
    | Error Too_large -> bad rel_path "exceeds 65536 bytes"
    | Error e -> bad rel_path (Sys_io.error_to_string e)
    | Ok text ->
        if Laccolith_core.Disclosure.binary text then bad rel_path "expected UTF-8 text";
        remaining := !remaining - String.length text;
        incr count;
        if !remaining < 0 || !count>1024 then bad rel_path "instruction snapshot limit exceeded";
        Some text in
  let roots = List.map (fun path -> path,read ~optional:true path) root_files in
  let nested = ref [] in
  let rec walk depth prefix =
    if depth>64 then bad prefix "instruction depth limit exceeded";
    let entries = require prefix (Sys_io.list_nofollow ws ~rel_path:prefix) in
    List.iter (fun (name,kind) ->
      incr visited;
      if !visited>50000 then bad prefix "instruction discovery limit exceeded";
      let path = if prefix="" then name else prefix ^ "/" ^ name in
      if List.mem name names then (
        if prefix<>"" then (
          if Laccolith_core.Disclosure.text path <> path || Result.is_error (Rel_path.of_string path)
          then bad "nested instruction" "invalid path";
          let text = read ~optional:false path |> Option.get in
          nested := (path,text)::!nested))
      else if kind=Sys_io.Directory && not (List.mem name Laccolith_index.default_ignored_dirs)
              && not (Laccolith_index.protected_path path) then walk (depth+1) path) entries in
  walk 0 "";
  let nested = List.sort (fun (a,_) (b,_) ->
    let by_depth = Int.compare (List.length (String.split_on_char '/' a)) (List.length (String.split_on_char '/' b)) in
    if by_depth=0 then String.compare a b else by_depth) !nested in
  let scoped (path,body) = Printf.sprintf "%d:%s:%s" (String.length path) path (hash body) in
  let root_hashes = List.map (fun (_,body) -> Option.fold ~none:"missing" ~some:hash body) roots in
  (* Preserve historical grants only if the full set is still root-only. *)
  let digest = hash (String.concat ":" (identity :: root_hashes @ List.map scoped nested)) in
  let instructions = List.filter_map (function
    | "laccolith.toml",_ | _,None -> None | path,Some data -> Some (path,data)) roots @ nested in
  let instruction_digest = hash (String.concat ":" (List.map scoped instructions)) in
  {digest;instructions;instruction_digest}

let applicable ~paths files =
  List.filter (fun (rel,body) -> String.trim body <> "" &&
    (List.mem rel root_files || List.exists (fun path ->
       let dir = Filename.dirname rel in
       path=dir || String.starts_with ~prefix:(dir ^ "/") path) paths)) files
