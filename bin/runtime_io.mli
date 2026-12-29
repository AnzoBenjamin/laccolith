(** The session owns a lazily started one-domain executor. Leaving the scope
    requests cancellation and joins every submitted worker. A job cancelled
    before dispatch resolves with [Eio.Cancel.Cancelled]. Running work polls
    [should_cancel] and retains its result for the owner's settlement. *)
type jobs
type 'a job

val with_jobs : _ Eio.Domain_manager.t -> (jobs -> 'a) -> 'a
val start_owner : jobs -> (should_cancel:(unit -> bool) -> 'a) -> 'a job
val compute : jobs -> (unit -> 'a) -> 'a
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
