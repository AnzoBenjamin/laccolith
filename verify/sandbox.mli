type cleanup_failure = private {
  reason : string;
  exit_code : int;
  timed_out : bool;
  truncated : bool;
}

type probe_error = [ `Cancelled | `Unavailable of string | `Cleanup_unconfirmed of cleanup_failure ]
type run_error = [ probe_error | `Sys of Laccolith_sys.sys_error ]

type backend =
  | Bwrap of string
  | Seatbelt of string
  | Unavailable of string
  | Cleanup_unconfirmed of cleanup_failure

type policy = {
  workspace_root : string;
  writable : bool;
  allow_network : bool;
}

val backend_to_string : backend -> string
val detect : unit -> backend
val qualified : backend option -> backend

val scratch_failure : unit -> cleanup_failure
val dune_environment : string list
val dune_prefix : bin:string -> source:string -> image:string -> scratch:string -> string list

(** A Dune check can start only after an uncancelled, successful probe
    with observed cleanup. No failure grants a sandbox capability. *)
val check_dune_probe : Laccolith_sys.Proc.outcome -> cancelled:bool -> (unit, probe_error) result

val run_dune :
  should_cancel:(unit -> bool) ->
  bin:string -> source:string -> image:string -> scratch:string -> argv:string list ->
  timeout_ms:int -> max_output_bytes:int ->
  (Laccolith_sys.Proc.outcome * bool, run_error) result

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
  (Laccolith_sys.Proc.outcome * bool, run_error) result
