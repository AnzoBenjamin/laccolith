(** Best-effort recognition of credential-bearing text, independent of trust.
    Use on individual text fields before serializing or truncating. *)
val redact : string -> string

(** Render untrusted bytes in plain output without terminal control sequences. *)
val terminal : string -> string
