open Laccolith_index

let count = ref 0
let check description predicate =
  if not predicate then failwith ("outline regression: " ^ description);
  incr count

let contains haystack needle =
  let length = String.length needle in
  let rec find i =
    i + length <= String.length haystack
    && (String.sub haystack i length = needle || find (i + 1))
  in
  find 0

let names result = List.map (fun s -> s.name) result.symbols
let ranges result = List.map symbol_range result.symbols

let () =
  let content = {|(*
let commented = false
*)
module Outer = struct
  module Inner = struct
    type t = A and u = B
    let rec foo x =
      let local = x in
      let module Hidden = struct let x = 0 end in
      local
    and bar x = x
    let a, b = (1, 2)
  end
end
let text = {str|
let in_string = 3
|str}
let () = ignore text
|} in
  let ml = outline ~rel_path:"src/example.ml" ~content in
  check "versioned parser and source identity"
    (ml.status = Parsed && not ml.truncated
     && ml.producer = "laccolith-ocaml-parsetree-v1"
     && ml.compiler_version = Some Sys.ocaml_version
     && Laccolith_core.Types.Content_digest.(equal ml.content_digest (of_string content)));
  check "nested declarations, no local bindings, comments or strings"
    (names ml = ["Outer"; "Outer.Inner"; "Outer.Inner.t"; "Outer.Inner.u";
                 "Outer.Inner.foo"; "Outer.Inner.bar"; "Outer.Inner.a";
                 "Outer.Inner.b"; "text"]);
  check "declaration line ranges"
    (ranges ml = ["4-14"; "5-13"; "6"; "6"; "7-10"; "11"; "12"; "12"; "15-17"]);
  check "parsed limitations and compiler visible"
    (contains (outline_summary ml) "syntax only"
     && contains (outline_summary ml) Sys.ocaml_version);

  let mli = outline ~rel_path:"src/example.mli" ~content:{|module type S = sig
  val value : int
end
module Make (Arg : sig val input : int end) : sig
  module Inner : sig
    type t
    val make :
      int -> t
  end
  exception Empty
end
|} in
  check "signature and functor result scope excludes parameter"
    (mli.status = Parsed
     && names mli = ["S"; "S.value"; "Make"; "Make.Inner"; "Make.Inner.t";
                     "Make.Inner.make"; "Make.Empty"]
     && ranges mli = ["1-3"; "2"; "4-11"; "5-9"; "6"; "7-8"; "10"]);
  let mapped = outline ~rel_path:"original.ml"
      ~content:"# 990 \"some-other-file.ml\"\nlet x =\n  1\n" in
  check "physical source ranges ignore line directives"
    (mapped.rel_path = "original.ml" && ranges mapped = ["2-3"]);

  List.iter (fun (rel_path, content, expected) ->
    let broken = outline ~rel_path ~content in
    check ("parse failure labeled for " ^ rel_path)
      (broken.status = Baseline Parse_error
       && broken.producer = "laccolith-baseline-outline-v1"
       && broken.compiler_version = Some Sys.ocaml_version
       && names broken = expected
       && contains (outline_summary broken) "parse failed"))
    ["bad.ml", "let usable = 1\nlet broken = (\n", ["usable"; "broken"];
     "bad.mli", "val visible : int\n(*", ["visible"]];
  let zig = outline ~rel_path:"sys.zig" ~content:"pub fn answer() void {}\n" in
  check "unsupported language retains the labeled heuristic"
    (zig.status = Baseline Unsupported_language
     && zig.compiler_version = None && names zig = ["answer"]
     && ranges zig = ["1"] && contains (outline_summary zig) "partial");
  let empty = outline ~rel_path:"empty.ml" ~content:"(* let fake = 1 *)" in
  check "empty parse is successful after failed parses"
    (empty.status = Parsed && empty.symbols = []);
  let expanded = outline ~rel_path:"expanded.ml"
      ~content:("module M" ^ String.make 4096 'a' ^ " = struct\n"
                ^ String.concat "" (List.init 100 (Printf.sprintf "let x%d = 1\n"))
                ^ "end\n") in
  check "bounded qualified names signal truncation"
    (expanded.status = Parsed && expanded.truncated
     && List.length expanded.symbols < 101 && contains (outline_summary expanded) "truncated");
  Printf.printf "outline regressions: %d checks passed\n" !count
