(** The session owns CPU-heavy verification jobs. Leaving the scope requests
    cancellation and waits for every worker before returning to the caller. *)
type jobs
type 'a job

val with_jobs : _ Eio.Domain_manager.t -> (jobs -> 'a) -> 'a
val start : jobs -> (should_cancel:(unit -> bool) -> 'a) -> 'a job
val start_io : jobs -> (should_cancel:(unit -> bool) -> 'a) -> 'a job
val cancel : 'a job -> unit
val peek : 'a job -> ('a, exn) result option
val await : 'a job -> 'a

(** The blocking transport runs off the UI fiber. Only the owner calls its
    event and cancellation hooks. Events are ordered and the queue is bounded. *)
type 'event transport =
  should_cancel:(unit -> bool) -> timeout_ms:int -> on_event:('event -> bool) ->
  Laccolith_sys.Http.stream_result

val stream : ?capacity:int -> 'event transport -> 'event transport
val blocking : (unit -> 'a) -> 'a

(** Final token accounting and uncertain cleanup survive a local stop.
    Late text, actions and success events are discarded. *)
val provider_stream :
  Laccolith_provider.Providers.normalized_event transport ->
  Laccolith_provider.Providers.normalized_event transport
