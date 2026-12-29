(* Coverage counts independently selected Dune actions, never assertions
   printed by a test. Unsupported dynamic selection stays unknown. *)
open Laccolith_core
open Laccolith_core.Types
open Csexp
module Json = Yojson.Basic
let hash bytes = Content_digest.(to_hex (of_string bytes))
let strings xs = `List (List.map (fun s -> `String s) xs)
let action_key dir prog = hash (dir ^ "\000" ^ Filename.basename prog)
let default = "/scratch/build/default"

let stanzas =
  let open Angstrom in
  let ws = function ' ' | '\r' | '\n' | '\t' -> true | _ -> false in
  let comment = char ';' *> skip_while ((<>) '\n') in
  let blank = skip_many (comment <|> (satisfy ws *> return ())) in
  let atom = take_while1 (function '(' | ')' | ';' | '"' -> false | c -> not (ws c)) in
  let quoted = char '"' *> many (char '\\' *> any_char <|> satisfy ((<>) '"')) <* char '"'
    >>| (fun chars -> String.of_seq (List.to_seq chars)) in
  let item = fix (fun item ->
    ((char '(' *> blank *> many item <* char ')' >>| (fun items -> List items)) <|>
     (quoted <|> atom >>| fun text -> Atom text)) <* blank) in
  blank *> many item <* end_of_input

let field name fields =
  match List.filter_map (function
    | List (Atom key::xs) when key=name -> Some xs
    | _ -> None) fields with
  | [] -> None | [xs] -> Some xs | _ -> raise Exit

let enabled fields = match field "enabled_if" fields with
  | None | Some [Atom "true"] -> true
  | Some [Atom "false"] -> false
  | Some [List [Atom op;Atom "%{os_type}";Atom "Win32"]] when op="=" || op="<>" ->
      (op="=") = Sys.win32
  | _ -> raise Exit

let select_file path contents =
  let subdir = Filename.dirname path in
  let dir = if subdir="." then default else Filename.concat default subdir in
  let rec action dir = function
    | List (Atom "run"::Atom program::_) when not (String.contains program '%') -> action_key dir program
    | List [Atom "chdir";Atom "..";run] when dir<>default -> action (Filename.dirname dir) run
    | _ -> raise Exit in
  let static s = s<>"" && not (String.contains s '%') in
  (* An alias dependency can add executable actions to an otherwise simple
     test. Only count direct file dependencies until we can independently
     enumerate the transitive action set. Named groups and dynamic forms
     must not silently disappear from the selection. *)
  let check_deps fields = match field "deps" fields with
    | None -> ()
    | Some deps -> List.iter (function Atom s when static s -> () | _ -> raise Exit) deps in
  (* Only forms whose effects on @runtest are understood can be skipped.
     In particular, the presence of one known action must never turn a
     partially understood directory into a complete selection. *)
  let select = function
    | List (Atom ("test" | "tests" as kind)::fields) ->
        if not (enabled fields) then [] else (
          check_deps fields;
          match field "action" fields, field (if kind="test" then "name" else "names") fields with
          | None,Some (_::_ as names) -> List.map (function
              | Atom name when static name ->
                  let source = if subdir="." then name else Filename.concat subdir name in
                  action_key dir (name ^ ".exe"),Some source
              | _ -> raise Exit) names
          | _ -> raise Exit)
    | List (Atom "rule"::fields) ->
        (match field "alias" fields,field "aliases" fields with
         | Some [Atom "runtest"],None ->
             if not (enabled fields) then [] else (
               check_deps fields;
               match field "action" fields with Some [run] -> [action dir run,None] | _ -> raise Exit)
         | None,None -> []
         | Some [Atom name],None when static name -> []
         | _ -> raise Exit)
    | List (Atom "alias"::fields) ->
        (match field "name" fields with
         | Some [Atom name] when static name && name<>"runtest" -> []
         | _ -> raise Exit)
    | List (Atom "library"::fields) when field "inline_tests" fields=None -> []
    | List (Atom ("executable" | "executables" | "env" | "install" | "ocamllex" | "ocamlyacc")::_) -> []
    | _ -> raise Exit in
  match Angstrom.parse_string ~consume:All stanzas contents with
  | Error _ -> raise Exit
  | Ok rows -> List.concat_map select rows

let select ~root ~declared files =
  match Laccolith_sys.open_workspace root with
  | Error _ -> None
  | Ok ws -> Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws)) @@ fun () ->
      let read (file:Manifest.file) =
        if List.exists (String.ends_with ~suffix:".t") (String.split_on_char '/' file.path) then raise Exit;
        if Filename.basename file.path<>"dune" then [] else
        match Laccolith_sys.read_file_nofollow ws ~rel_path:file.path ~max_bytes:(1024*1024) with
        | Ok text when hash text=file.hash -> select_file file.path text
        | _ -> raise Exit in
      try
        let selected = List.concat_map read files in
        if List.length selected>4096 || List.exists (function
          | _,Some source -> List.mem (source ^ ".ml") declared || List.mem (source ^ ".mli") declared
          | _ -> false) selected then None
        else Some (List.map fst selected |> List.sort String.compare)
      with Exit | Stack_overflow -> None

let trace ~scratch ~selected =
  (* Dune also emits .actions nodes for build helpers such as ocamldep.
     Count only the selected directory/program pairs, with multiplicity. *)
  let expected = Hashtbl.create 16 in
  (match selected with `List keys -> List.iter (fun key -> Hashtbl.replace expected key ()) keys | _ -> ());
  let read () = match Laccolith_sys.open_workspace scratch with
    | Error _ -> raise Exit
    | Ok ws -> Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws)) (fun () ->
        match Laccolith_sys.read_file_nofollow ws ~rel_path:"actions.csexp" ~max_bytes:(16*1024*1024) with
        | Error _ -> raise Exit | Ok bytes -> bytes) in
  let action event = match event with
    | List (Atom "process"::Atom "finish"::_::fields) ->
        (match field "target_files" fields with
         | Some [List [Atom target]] when String.starts_with ~prefix:"/scratch/build/.actions/" target ->
             let get key = match field key fields with Some [Atom s] -> s | _ -> raise Exit in
             let dir = get "dir" and prog = get "prog" in
             let args = match field "process_args" fields with Some [List args] -> args | _ -> raise Exit in
             let identity = Csexp.to_string (List (Atom dir::Atom prog::args)) |> hash in
             let key = `String (action_key dir prog) in
             if Hashtbl.mem expected key then Some (`List [key;`String identity;`Bool (get "exit"="0")]) else None
         | _ -> None)
    | _ -> None in
  try match Csexp.parse_string_many (read ()) with
    | Ok events when List.exists (function List (Atom "build"::Atom "build-finish"::_) -> true | _ -> false) events ->
        let actions = List.filter_map action events in
        if List.length actions>4096 then `Null else `List (List.sort compare actions)
    | _ -> `Null
  with Exit | Invalid_argument _ | Stack_overflow -> `Null

let coverage ~selected witness : Evidence.coverage =
  match selected,witness with
  | `Null,_ -> Unknown
  | `List [],`List [] -> Empty
  | _,`Null -> Coverage_unavailable "Dune action trace unavailable"
  | `List expected,`List actions ->
      let rows = List.map (function
        | `List [`String key;`String identity;`Bool passed] when
            Result.is_ok (Content_digest.of_hex key) && Result.is_ok (Content_digest.of_hex identity) ->
            `String key, identity, passed
        | _ -> raise Exit) actions in
      let keys = List.map (fun (k,_,_) -> k) rows |> List.sort compare in
      if keys<>expected || rows=[] then Partial ["incomplete or different Dune actions"] else
      let passed = List.fold_left (fun n (_,_,ok) -> if ok then n+1 else n) 0 rows in
      let selection = List.map (fun (_,identity,_) -> identity) rows |> List.sort String.compare
        |> strings |> Json.to_string |> hash in
      Complete {selected=List.length expected;executed=List.length rows;passed;selection}
  | _ -> raise Exit
