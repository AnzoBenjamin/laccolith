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
val qualified : backend option -> backend

val dune_environment : string list
val dune_prefix : bin:string -> source:string -> checker:string -> string list
val run_dune :
  ?should_cancel:(unit -> bool) ->
  bin:string -> source:string -> checker:string -> argv:string list ->
  timeout_ms:int -> max_output_bytes:int ->
  (Laccolith_sys.Proc.outcome * bool,
   [ `Cancelled | `Unavailable of string | `Sys of Laccolith_sys.sys_error ]) result

val wrap_argv :
  backend:backend ->
  policy:policy ->
  argv:string array ->
  (string array, string) result

val observation_prefix : backend:backend -> policy:policy -> (string list, string) result

val run_sandboxed :
  ?backend:backend ->
  ?should_cancel:(unit -> bool) ->
  policy:policy ->
  argv:string array ->
  timeout_ms:int ->
  max_output_bytes:int ->
  unit ->
  (Laccolith_sys.Proc.outcome * bool,
   [ `Cancelled | `Unavailable of string | `Sys of Laccolith_sys.sys_error ]) result
