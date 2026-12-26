open Laccolith_core.Types

type grep_match = {
  rel_path : string;
  line_no : int;
  line_text : string;
}

type grep_result = {
  matches : grep_match list;
  truncated : bool;
  files_scanned : int;
  generation_digest : Content_digest.t;
}

type symbol = {
  kind : string;
  name : string;
  line_no : int;
}

type outline_result = {
  rel_path : string;
  producer : string;
  symbols : symbol list;
}

let default_ignored_dirs =
  [ ".git"; ".laccolith"; "_build"; "node_modules"; ".zig-cache"; "target"; ".omx" ]

let protected_path path =
  String.split_on_char '/' path |> List.exists (fun segment ->
    let key = String.lowercase_ascii segment in
    List.mem key [".git"; ".laccolith"; ".ssh"; ".aws"; ".env"; ".gnupg"]
    || String.starts_with ~prefix:".env." key)

let load_gitignore ws prefix =
  let rel_path = if prefix = "" then ".gitignore" else prefix ^ "/.gitignore" in
  match Laccolith_sys.read_file_nofollow ws ~rel_path ~max_bytes:65536 with
  | Error _ -> []
  | Ok bytes ->
      String.split_on_char '\n' bytes |> List.filter_map (fun line ->
        let line = String.trim line in
        if line = "" || line.[0] = '#' || line.[0] = '!' then None
        else
          let line = if String.ends_with ~suffix:"/" line then
            String.sub line 0 (String.length line - 1) else line in
          if String.contains line '/' && prefix <> "" then Some (prefix ^ "/" ^ line)
          else Some line)

let ends_with ~suffix s =
  let sl = String.length s in
  let sufl = String.length suffix in
  sl >= sufl && String.sub s (sl - sufl) sufl = suffix

let contains_sub ~needle hay =
  let nl = String.length needle in
  let hl = String.length hay in
  if nl = 0 then true
  else
    let rec loop i =
      if i + nl > hl then false
      else if String.sub hay i nl = needle then true
      else loop (i + 1)
    in
    loop 0

let is_ignored ~gi_rules name rel =
  List.mem name default_ignored_dirs
  || List.exists
       (fun rule ->
         if String.length rule > 1 && rule.[0] = '*' then
           ends_with ~suffix:(String.sub rule 1 (String.length rule - 1)) name
         else String.equal rule name || String.equal rule rel)
       gi_rules

let glob_matches ~pattern rel =
  let pat = String.lowercase_ascii (String.trim pattern) in
  if pat = "" || pat = "*" || pat = "**/*" then true
  else if String.length pat > 1 && pat.[0] = '*' then
    ends_with ~suffix:(String.sub pat 1 (String.length pat - 1))
      (String.lowercase_ascii rel)
  else contains_sub ~needle:pat (String.lowercase_ascii rel)

let discover ws ?(pattern = "") ?(strict = false) ~max_files () =
  let results = ref [] and count = ref 0 and visited = ref 0 and partial = ref false in
  let rec walk inherited prefix depth =
    if depth > 64 || !visited > 50000 then partial := true else
    let rules = if strict then [] else load_gitignore ws prefix @ inherited in
    match Laccolith_sys.list_nofollow ws ~rel_path:prefix with
    | Error _ -> partial := true
    | Ok entries ->
        List.iter (fun (name,kind) ->
          incr visited;
          let rel = if prefix = "" then name else prefix ^ "/" ^ name in
          if !count >= max_files || !visited > 50000 then partial := true
          else if not (is_ignored ~gi_rules:rules name rel) then
            if protected_path rel then (if strict then partial := true)
            else match kind with
              | Laccolith_sys.Directory -> walk rules rel (depth + 1)
              | Regular | Executable ->
                  if glob_matches ~pattern rel then (
                    results := (rel, kind = Executable) :: !results;
                    incr count)
              | Other -> if strict then partial := true) entries
  in
  walk [] "" 0;
  (List.rev !results, !partial)

let with_root root fallback f =
  match Laccolith_sys.open_workspace root with
  | Error _ -> fallback
  | Ok ws -> Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws))
      (fun () -> f ws)

let list_files ~root ?pattern ?strict ~max_files () =
  with_root root ([],true) (fun ws ->
    let files,partial = discover ws ?pattern ?strict ~max_files () in
    List.map fst files, partial)

let grep_handle ws ~query ~max_matches =
  let files, partial = discover ws ~max_files:2000 () in
  let matches = ref [] and count = ref 0 and scanned = ref 0 and truncated = ref partial in
  let generation = Buffer.create 1024 and remaining = ref (64 * 1024 * 1024) in
  let needle = String.lowercase_ascii query in
  List.iter (fun (rel_path,_) ->
    if !count >= max_matches || !remaining <= 0 then truncated := true
    else match Laccolith_sys.read_file_nofollow ws ~rel_path ~max_bytes:(512 * 1024) with
    | Error _ -> truncated := true
    | Ok bytes ->
        remaining := !remaining - String.length bytes;
        incr scanned;
        Printf.bprintf generation "%S:%s" rel_path (Content_digest.to_hex (Content_digest.of_string bytes));
        if not (String.contains bytes '\000') then
          String.split_on_char '\n' bytes |> List.iteri (fun i line ->
            if !count >= max_matches then truncated := true
            else if contains_sub ~needle (String.lowercase_ascii line) then (
              let line_text = if String.length line > 180 then String.sub line 0 180 ^ "..." else line in
              matches := {rel_path; line_no=i+1; line_text} :: !matches;
              incr count))) files;
  { matches=List.rev !matches; truncated= !truncated; files_scanned= !scanned;
    generation_digest=Content_digest.of_string (Buffer.contents generation) }

let grep ~root ~query ~max_matches =
  with_root root {matches=[];truncated=true;files_scanned=0;generation_digest=Content_digest.of_string ""}
    (fun ws -> grep_handle ws ~query ~max_matches)

let first_ident s =
  let len = String.length s in
  let rec skip i =
    if i < len && (s.[i] = ' ' || s.[i] = '\t') then skip (i + 1) else i
  in
  let start = skip 0 in
  let rec stop i =
    if
      i < len
      && ((s.[i] >= 'a' && s.[i] <= 'z')
         || (s.[i] >= 'A' && s.[i] <= 'Z')
         || (s.[i] >= '0' && s.[i] <= '9')
         || s.[i] = '_' || s.[i] = '\'')
    then stop (i + 1)
    else i
  in
  let e = stop start in
  if e > start then Some (String.sub s start (e - start)) else None

let starts_with ~prefix s =
  let pl = String.length prefix in
  String.length s >= pl && String.sub s 0 pl = prefix

let after ~prefix s =
  let pl = String.length prefix in
  String.sub s pl (String.length s - pl)

let outline ~rel_path ~content =
  let lines = String.split_on_char '\n' content in
  let syms = ref [] in
  let is_zig = ends_with ~suffix:".zig" rel_path in
  let is_ml =
    ends_with ~suffix:".ml" rel_path || ends_with ~suffix:".mli" rel_path
  in
  List.iteri
    (fun idx raw ->
      let line_no = idx + 1 in
      let s = String.trim raw in
      let add kind rest =
        match first_ident rest with
        | Some name -> syms := { kind; name; line_no } :: !syms
        | None -> ()
      in
      if is_ml then (
        if starts_with ~prefix:"let rec " s then add "fn" (after ~prefix:"let rec " s)
        else if starts_with ~prefix:"let " s && not (starts_with ~prefix:"let ()" s) then
          add "let" (after ~prefix:"let " s)
        else if starts_with ~prefix:"val " s then add "val" (after ~prefix:"val " s)
        else if starts_with ~prefix:"type " s then add "type" (after ~prefix:"type " s)
        else if starts_with ~prefix:"module " s then add "module" (after ~prefix:"module " s))
      else if is_zig then (
        if starts_with ~prefix:"export fn " s then add "export_fn" (after ~prefix:"export fn " s)
        else if starts_with ~prefix:"pub fn " s then add "pub_fn" (after ~prefix:"pub fn " s)
        else if starts_with ~prefix:"fn " s then add "fn" (after ~prefix:"fn " s)
        else if starts_with ~prefix:"pub const " s then add "const" (after ~prefix:"pub const " s))
      else if starts_with ~prefix:"def " s then add "fn" (after ~prefix:"def " s)
      else if starts_with ~prefix:"function " s then add "fn" (after ~prefix:"function " s)
      else if starts_with ~prefix:"class " s then add "class" (after ~prefix:"class " s))
    lines;
  {
    rel_path;
    producer = "laccolith-baseline-outline-v1";
    symbols = List.rev !syms;
  }
