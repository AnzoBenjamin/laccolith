(** Best-effort recognition of credential-bearing text, independent of trust.
    Use on individual text fields before serializing or truncating. *)
val redact : string -> string
val redact_lines : string -> string

(** Render untrusted bytes in plain output without terminal control sequences. *)
val terminal : string -> string

val binary : string -> bool
val text : string -> string

(** Clip already validated, redacted text at a UTF-8 boundary and return the
    number of omitted bytes. [abbreviate] additionally filters the input. *)
val clip : limit:int -> string -> string * int
val abbreviate : limit:int -> string -> string
val capture : omitted:int -> string -> string
val omissions : string -> int -> int -> string

(** Canonical layout of a spill containing two already filtered streams. *)
val captured_streams : stdout:string -> stderr:string -> string

module Stream : sig
  type t
  val create : unit -> t
  val reset : t -> unit
  val feed : t -> string -> string
  val withheld : t -> bool

  (** Supply the filtered whole reply once, after protocol completion. *)
  val finish : t -> redacted:string -> string
end
