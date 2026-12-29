open Laccolith_core
module Sys_io = Laccolith_sys
module Index = Laccolith_index
let ( / ) = Filename.concat
let fail fmt = Printf.ksprintf failwith fmt
let check label ok = if not ok then failwith label
let words first last =
  List.init (last - first + 1) (fun i -> let n = first + i in
    List.init (1 lsl n) (fun k -> String.init n (fun j -> if k land (1 lsl j)=0 then 'a' else 'b')))
  |> List.concat

(* The reference deliberately allocates once per position, as the original
   implementation did. Only use it on these small equivalence cases. *)
let original ~haystack ~needle =
  let n = String.length needle in
  let rec loop pos acc =
    if pos + n > String.length haystack then List.rev acc
    else if String.sub haystack pos n = needle then loop (pos + n) (pos :: acc)
    else loop (pos + 1) acc in
  loop 0 []

let allocation label f =
  Gc.full_major ();
  let before = Gc.allocated_bytes () in
  let outcome = Sys.opaque_identity (f ()) in
  let count = Gc.allocated_bytes () -. before in
  Printf.printf "%s allocated %.0f bytes\n%!" label count;
  check "search allocation must be bounded independently of candidate offsets" (count < 200_000.);
  outcome

let search () =
  let count = ref 0 and needles = words 1 5 in
  List.iter (fun haystack -> List.iter (fun needle ->
    let expected = original ~haystack ~needle in
    if Substring.occurrences ~haystack ~needle <> expected || Substring.includes ~needle haystack <> (expected <> []) then
      fail "substring mismatch for %S / %S" haystack needle;
    incr count) needles) (words 0 9);
  check "input pairs" (!count=63426);
  check "empty edit is invalid" (Edit_patch.apply ~snapshot:"test"
    ~patch:(Search_replace {old_text="";new_text="a";expected_occurrences=1}) = Error Empty_target);
  check "empty grep matches" (Substring.includes ~needle:"" "" && Substring.includes ~needle:"" "abc");
  List.iter (fun length ->
    let snapshot = String.make length 'a' and needle = String.make 8192 'b' in
    let run ~old_text = Edit_patch.apply ~snapshot
      ~patch:(Search_replace {old_text;new_text="changed";expected_occurrences=1}) in
    check "missing target" (allocation (Printf.sprintf "missing 8192 in %d" length)
      (fun () -> run ~old_text:needle) = Error Target_not_found);
    check "repeated prefix no match" (not (allocation "repeated prefix search" (fun () ->
      Substring.includes ~needle:(String.make 8191 'a' ^ "b") snapshot)));
    let early = needle ^ snapshot in
    check "early match" (allocation "early match" (fun () -> Substring.includes ~needle early)))
    [16384;65536;262144];
  Printf.printf "%d non-overlapping substring and membership pairs passed\n%!" !count

let with_tree f =
  let root = Filename.temp_dir "laccolith-search" "" in
  let rec remove path =
    if (Unix.lstat path).st_kind=Unix.S_DIR then (
      Array.iter (fun name -> remove (path / name)) (Sys.readdir path); Unix.rmdir path)
    else Unix.unlink path in
  Fun.protect ~finally:(fun () -> remove root) (fun () -> f root)

let discovery root =
  let write path data = Out_channel.with_open_bin (root / path) (fun oc -> output_string oc data) in
  List.iter (fun name -> Unix.mkdir (root / name) 0o700) ["src";"src/lib";"lib";"cache";"open"];
  let regular = ["main.ml";"src/a.ml";"src/lib/b.ml";"lib/c.ml";"src/d.txt";"src/q.log";
    "keep.log";"hidden.log";"src/lib/keep.log";"src/drop1.txt";"src/a.bak";"lib/a.bak";
    "cache/t.ml";"open/hidden.txt";"open/show.txt";"src/lib/hidden";"src/hidden";"hidden";
    "#visible";"!ignored";"#ignored";"trailing ";"src/other.log"] in
  List.iter (fun path -> write path "test\n") regular;
  write ".gitignore" "*.log\n!keep.log\ncache/\n!cache/t.ml\nopen/*\n!open/show.txt\n/hidden\n\\#ignored\n\\!ignored\ntrailing\\ \n";
  write "src/.gitignore" "*.bak\n!/q.log\n/hidden\ndrop[0-9].txt\n";
  let files ?pattern ?strict () = Index.list_files ~root ?pattern ?strict ~max_files:200 () in
  let matches pattern expected =
    let actual,partial = files ~pattern () in
    if partial || List.sort compare actual <> List.sort compare expected then
      fail "glob %S, partial=%b, got %s" pattern partial (String.concat "," actual) in
  matches "src/*.ml" ["src/a.ml"];
  matches "**/*.ml" ["main.ml";"src/a.ml";"src/lib/b.ml";"lib/c.ml"];
  matches "src/**/?.ml" ["src/a.ml";"src/lib/b.ml"];
  matches "[!ab].ml" ["lib/c.ml"];
  matches "lib/**" ["lib/a.bak";"lib/c.ml"];
  matches "*.log" ["keep.log";"src/q.log";"src/lib/keep.log"];
  matches "missing/*.ml" [];
  check "unsupported glob is incomplete" (files ~pattern:"[bad" () = ([],true));
  let git argv =
    let result = Result.get_ok (Sys_io.Proc.run ~cwd:root ~argv:(Array.of_list ("git"::argv))
      ~timeout_ms:5000 ~max_output_bytes:65536) in
    if result.exit_code <> 0 then fail "Git control failed: %s" result.stderr;
    result.stdout in
  ignore (git ["init";"-q"]);
  let control = git ["ls-files";"-z";"--others";"--exclude-standard"] |> String.split_on_char '\000'
    |> List.filter ((<>) "") |> List.sort compare in
  let actual,partial = files () in
  if partial || List.sort compare actual <> control then fail "git %S vs discovery %S"
    (String.concat "," control) (String.concat "," (List.sort compare actual));
  write "src/.gitignore" (String.make 65537 'x');
  let actual,partial = files () in
  check "unreadable rules exclude subtree explicitly" (partial && List.mem "main.ml" actual && not (List.mem "src/a.ml" actual));
  let strict,partial = files ~strict:true () in
  check "verification is independent from workspace ignore files" (not partial && List.mem "src/a.ml" strict && List.mem "hidden.log" strict);
  write "src/.gitignore" "[unclosed";
  check "malformed ignore file cannot imply complete coverage" (snd (files ()));
  Unix.unlink (root / "src/.gitignore");
  Unix.symlink "missing" (root / "src/.gitignore");
  check "symlinked rules refused" (snd (files ()));
  check "missing workspace" (Index.list_files ~root:(root / "none") ~max_files:200 () = ([],true));
  Printf.printf "Glob and ignore rules matched Git for %d visible paths\n%!" (List.length control)

let () =
  with_tree discovery;
  search ()
