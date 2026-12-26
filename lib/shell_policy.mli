type unsafe_reason =
  | Empty_command
  | Invalid_control_character
  | Unclosed_quote
  | Compound_operator of string
  | Command_substitution
  | Subshell
  | Redirection of string
  | Env_assignment of string

type parsed =
  | Simple_argv of string list
  | Unsafe_shell of unsafe_reason

val parse : string -> parsed

(** Eligibility only; the host must compare the entire vector and execution scope. *)
val repeatable_argv : string -> string list option
val unsafe_reason_to_string : unsafe_reason -> string
