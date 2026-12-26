(** Versioned pure journal data. Decode only to project recorded history.
    A decoded command or receipt carries no live authority. When persisting,
    pass the host redactor so secrets are removed before field framing. *)

type redactor = string -> string

val encode_event : ?redact:redactor -> State_machine.event -> string
val decode_event : string -> (State_machine.event, string) result

val encode_command : ?redact:redactor -> State_machine.command -> string
val decode_command : string -> (State_machine.command, string) result

val encode_receipt : ?redact:redactor -> Evidence.receipt -> string
val decode_receipt : string -> (Evidence.receipt, string) result
