(** Incremental writes for the full frames produced by [Tui_model.render]. *)
type t

(** Use at startup and after any failed write or external terminal use. *)
val empty : t

(** [update previous ~cols ~rows frame] returns the next screen state and the
    bytes to write. The bytes may be empty. Only retain the state if the write
    succeeds. A resize or an unsupported frame forces a full draw. *)
val update : t -> cols:int -> rows:int -> string -> t * string
