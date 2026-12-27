(** Host-selected per-operation deadlines. Workspace files and model tool
    arguments cannot override them. *)
type t = private { model_ms : int; command_ms : int }

val defaults : t
val resolve : model_ms:string option -> command_ms:string option -> (t, string) result
