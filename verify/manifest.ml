open Laccolith_core.Types

type file = { path : string; mode : int; hash : string }
type t = { digest : Content_digest.t; skipped : int; files : file list }

let add buf {path; mode; hash} =
  Printf.bprintf buf "%d:%s:%o:%s\n" (String.length path) path mode hash

let max_files = 2000
let max_file_bytes = 16 * 1024 * 1024
let max_total_bytes = 256 * 1024 * 1024

let digest ~skipped files =
  let buf = Buffer.create 4096 in
  List.iter (add buf) files;
  Printf.bprintf buf "skipped=%d" skipped;
  Content_digest.of_string (Buffer.contents buf)

let read ~root =
  let inputs = ref [] in
  let skipped = ref 0 and remaining = ref max_total_bytes in
  (match Laccolith_sys.open_workspace root with
  | Error _ -> incr skipped
  | Ok ws ->
      Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws))
        (fun () ->
          let files, partial = Laccolith_index.discover ws ~strict:true ~max_files () in
          if partial then incr skipped;
          List.iter (fun (path, _) ->
            if !remaining <= 0 then incr skipped else
            match Laccolith_sys.read_file_with_mode_nofollow ws ~rel_path:path
                    ~max_bytes:(min !remaining max_file_bytes) with
            | Error _ -> incr skipped
            | Ok (data, mode) ->
                remaining := !remaining - String.length data;
                let hash = Content_digest.to_hex (Content_digest.of_string data) in
                let file = {path; mode; hash} in
                inputs := file :: !inputs) files));
  let files = List.rev !inputs in
  {digest=digest ~skipped:!skipped files; skipped= !skipped; files}

(* Copy precisely the admitted set, checking every preimage before staging it.
   Newly discovered files are never added on a second discovery pass. *)
let stage ~cwd ~root manifest =
  match Laccolith_sys.open_workspace cwd with
  | Error e -> Error e
  | Ok ws ->
      Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace ws)) (fun () ->
        let rec parents path =
          if path <> root && not (Sys.file_exists path) then (
            parents (Filename.dirname path); Unix.mkdir path 0o700) in
        let rec copy remaining = function
          | [] -> Ok ()
          | {path; mode; hash} :: rest ->
              match Laccolith_sys.read_file_with_mode_nofollow ws ~rel_path:path
                      ~max_bytes:(min max_file_bytes remaining) with
              | Error e -> Error e
              | Ok (bytes, current) ->
                  if current <> mode || Content_digest.(to_hex (of_string bytes)) <> hash then
                    Error Laccolith_sys.Unavailable
                  else (
                    let dst = Filename.concat root path in
                    parents (Filename.dirname dst);
                    Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
                      0o600 dst (fun oc -> output_string oc bytes);
                    Unix.chmod dst mode;
                    copy (remaining - String.length bytes) rest) in
        try copy max_total_bytes manifest.files
        with Unix.Unix_error _ | Sys_error _ -> Error Laccolith_sys.Unavailable)

(* Only host-declared source files may vary. Never infer the implementation
   from the diff: an arbitrary Dune rule or script can use any file as data.
   Even declarations cannot hide add/delete, mode, tool, script or test changes. *)
let implementation ~declared ~argv file =
  let path = String.lowercase_ascii file.path in
  let sensitive s =
    String.split_on_char '.' s
    |> List.concat_map (String.split_on_char '_')
    |> List.concat_map (String.split_on_char '-')
    |> List.exists (fun word -> List.mem word ["test"; "tests"; "spec"; "specs";
           "case"; "cases"; "fixture"; "fixtures"; "oracle"; "checker"; "check"; "dune"])
  in
  List.mem file.path declared && file.mode land 0o111 = 0
  && List.mem (Filename.extension path)
       [".ml"; ".mli"; ".c"; ".h"; ".cpp"; ".cc"; ".zig"; ".rs"; ".go"; ".java"]
  && not (List.exists sensitive (String.split_on_char '/' path))
  && not (Array.exists (fun arg -> Filename.basename arg = Filename.basename file.path) argv)

(* Labels aid inspection; comparison still binds every non-implementation file,
   not just recognized package manifests, cases or Dune stanzas. *)
let role ~declared ~argv file =
  let name = Filename.basename file.path |> String.lowercase_ascii in
  if implementation ~declared ~argv file then "implementation"
  else if List.exists (fun suffix -> String.ends_with ~suffix name)
      [".lock"; ".locked"; ".opam"; ".lockb"; "-lock.json"; "-lock.yaml"] ||
      List.mem "dune.lock" (String.split_on_char '/' file.path) then "dependency_lock"
  else if List.mem name ["dune"; "dune-project"; "dune-workspace"] then "dune_rules"
  else "input"
