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

(** Names from the OCaml parser are module-qualified. Ranges use inclusive,
    one-based physical lines. A baseline match spans only its matching line. *)
type symbol = {
  kind : string;
  name : string;
  line_no : int;
  end_line : int;
}

type fallback_reason = Unsupported_language | Parse_error
type outline_status = Parsed | Baseline of fallback_reason

type outline_result = {
  rel_path : string;
  content_digest : Content_digest.t;
  producer : string;
  compiler_version : string option;
  status : outline_status;
  truncated : bool;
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

(** Parsed results describe syntax only. Baseline results are heuristic and
    can include false positives. [compiler_version] records the compiler used
    for a parse attempt, even if parsing failed. *)
val outline : rel_path:string -> content:string -> outline_result
val outline_summary : outline_result -> string
val symbol_range : symbol -> string

val default_ignored_dirs : string list
val protected_path : string -> bool
val validate_glob : string -> (unit, string) result
val discover : Laccolith_sys.workspace_handle -> ?pattern:string -> ?strict:bool ->
  max_files:int -> unit -> (string * bool) list * bool
val grep_handle : Laccolith_sys.workspace_handle -> query:string -> max_matches:int -> grep_result
