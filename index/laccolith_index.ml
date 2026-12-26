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
  [ ".git"; "_build"; "node_modules"; ".zig-cache"; "target"; ".omx" ]

let load_gitignore root =
  let p = Filename.concat root ".gitignore" in
  if not (Sys.file_exists p) then []
  else
    try
      let ic = open_in p in
      let lines = ref [] in
      (try
         while true do
           let l = String.trim (input_line ic) in
           if l <> "" && l.[0] <> '#' && l.[0] <> '!' then
             let clean =
               if l.[String.length l - 1] = '/' then
                 String.sub l 0 (String.length l - 1)
               else l
             in
             lines := clean :: !lines
         done
       with End_of_file -> ());
      close_in ic;
      !lines
    with _ -> []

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

let list_files ~root ?(pattern = "") ~max_files () =
  let gi_rules = load_gitignore root in
  let results = ref [] in
  let count = ref 0 in
  let truncated = ref false in
  let rec walk dir rel_prefix =
    if !count >= max_files then truncated := true
    else
      let entries =
        try
          let arr = Sys.readdir dir in
          Array.sort String.compare arr;
          Array.to_list arr
        with _ -> []
      in
      List.iter
        (fun name ->
          if !count >= max_files then truncated := true
          else
            let rel =
              if rel_prefix = "" then name else rel_prefix ^ "/" ^ name
            in
            if not (is_ignored ~gi_rules name rel) then
              let full = Filename.concat dir name in
              match (try Some (Unix.lstat full) with _ -> None) with
              | Some { st_kind = Unix.S_DIR; _ } -> walk full rel
              | Some { st_kind = Unix.S_REG; _ } ->
                  if glob_matches ~pattern rel then (
                    results := rel :: !results;
                    incr count)
              | _ -> ())
        entries
  in
  walk root "";
  (List.rev !results, !truncated)

let grep ~root ~query ~max_matches =
  let files, _ = list_files ~root ~max_files:2000 () in
  let matches = ref [] in
  let mcount = ref 0 in
  let truncated = ref false in
  let scanned = ref 0 in
  let q_lower = String.lowercase_ascii query in
  let gen_buf = Buffer.create 1024 in
  List.iter
    (fun rel ->
      Buffer.add_string gen_buf rel;
      Buffer.add_char gen_buf '\n';
      if !mcount >= max_matches then truncated := true
      else
        let full = Filename.concat root rel in
        match (try Some (Unix.lstat full) with _ -> None) with
        | Some { st_size; _ } when st_size <= 512 * 1024 -> (
            incr scanned;
            try
              let ic = open_in full in
              let line_no = ref 0 in
              (try
                 while !mcount < max_matches do
                   let line = input_line ic in
                   incr line_no;
                   if
                     not (String.contains line '\x00')
                     && contains_sub ~needle:q_lower
                          (String.lowercase_ascii line)
                   then (
                     let trimmed =
                       if String.length line > 180 then
                         String.sub line 0 180 ^ "..."
                       else line
                     in
                     matches :=
                       { rel_path = rel; line_no = !line_no; line_text = trimmed }
                       :: !matches;
                     incr mcount)
                 done;
                 if !mcount >= max_matches then truncated := true
               with End_of_file -> ());
              close_in ic
            with _ -> ())
        | _ -> ())
    files;
  {
    matches = List.rev !matches;
    truncated = !truncated;
    files_scanned = !scanned;
    generation_digest = Content_digest.of_string (Buffer.contents gen_buf);
  }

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
