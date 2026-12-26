type backend =
  | Bwrap of string
  | Seatbelt of string
  | Unavailable of string

type policy = {
  workspace_root : string;
  writable : bool;
  allow_network : bool;
}

val backend_to_string : backend -> string
val detect : unit -> backend

val wrap_argv :
  backend:backend ->
  policy:policy ->
  argv:string array ->
  (string array, string) result

val run_sandboxed :
  ?backend:backend ->
  policy:policy ->
  argv:string array ->
  timeout_ms:int ->
  max_output_bytes:int ->
  unit ->
  (Laccolith_sys.Proc.outcome, [ `Unavailable of string | `Sys of Laccolith_sys.sys_error ]) result
