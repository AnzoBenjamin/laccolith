type unsafe_reason =
  | Empty_command
  | Unclosed_quote
  | Compound_operator of string
  | Command_substitution
  | Subshell
  | Redirection of string
  | Env_assignment of string

type parsed =
  | Simple_argv of string list
  | Unsafe_shell of unsafe_reason

type allow_rule = {
  argv_prefix : string list;
}

type decision =
  | Auto_allowed of { argv : string list; matched_rule : allow_rule }
  | Requires_approval of string

val parse : string -> parsed
val evaluate : allow_rules:allow_rule list -> command:string -> decision
val unsafe_reason_to_string : unsafe_reason -> string
