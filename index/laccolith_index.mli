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

val list_files :
  root:string ->
  ?pattern:string ->
  ?strict:bool ->
  max_files:int ->
  unit ->
  string list * bool

val grep :
  root:string ->
  query:string ->
  max_matches:int ->
  grep_result

val outline : rel_path:string -> content:string -> outline_result

val default_ignored_dirs : string list
val protected_path : string -> bool
val discover : Laccolith_sys.workspace_handle -> ?pattern:string -> ?strict:bool ->
  max_files:int -> unit -> (string * bool) list * bool
val grep_handle : Laccolith_sys.workspace_handle -> query:string -> max_matches:int -> grep_result
