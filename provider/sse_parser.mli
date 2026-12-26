type sse_event = {
  event_type : string option;
  data : string;
}

type t

val create : unit -> t
val feed : t -> string -> t * sse_event list
val finish : t -> sse_event list * bool (* events, had_unterminated_data *)
