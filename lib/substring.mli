(** Byte offsets in increasing, non-overlapping order. Empty strings match
    every boundary. Edit admission separately rejects empty targets. *)
val occurrences : haystack:string -> needle:string -> int list
val includes : needle:string -> string -> bool
