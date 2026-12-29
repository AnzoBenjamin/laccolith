module Fiber = Eio.Fiber
module Promise = Eio.Promise

type 'a job = { stopped : bool Atomic.t; result : 'a Promise.or_exn }
type packed = Job : 'a job -> packed
type jobs = {
  sw : Eio.Switch.t;
  run : 'a. (unit -> 'a) -> 'a;
  mutable active : packed list;
}

let cancel job = Atomic.set job.stopped true
let peek job = Promise.peek job.result
let await job = Promise.await_exn job.result

let with_jobs mgr f =
  Eio.Switch.run ~name:"session workers" @@ fun services ->
  let requested, request = Promise.create () and ready, publish = Promise.create () in
  let shutdown, stop = Promise.create () in
  (* The executor's daemon must outlive all submitted jobs, even if the
     parent is cancelled with a second job waiting to enter the pool.
     A session that never verifies starts no CPU domain. *)
  Fiber.fork ~sw:services (fun () ->
    Eio.Switch.run_protected ~name:"CPU executor" @@ fun sw ->
    if Promise.await requested then (
      match Eio.Executor_pool.create ~sw ~domain_count:1 mgr with
      | pool -> Promise.resolve_ok publish pool; Promise.await shutdown
      | exception exn -> Promise.resolve_error publish exn));
  let run fn =
    Fiber.check ();
    ignore (Promise.try_resolve request true);
    let pool = Promise.await_exn ready in
    Eio.Cancel.protect (fun () -> Eio.Executor_pool.submit_exn pool ~weight:1. fn) in
  Fun.protect ~finally:(fun () ->
    ignore (Promise.try_resolve request false);
    Promise.resolve stop ()) @@ fun () ->
  Eio.Switch.run ~name:"session jobs" @@ fun sw ->
  let jobs = {sw; run; active=[]} in
  (* Switch release handlers run after children exit. Signal them while the
     owner is leaving, before the switch waits for their completion. *)
  Fun.protect ~finally:(fun () -> List.iter (fun (Job job) -> cancel job) jobs.active)
    (fun () -> f jobs)

let start_with jobs launch run =
  Eio.Switch.check jobs.sw;
  let stopped = Atomic.make false in
  let result = Fiber.fork_promise ~sw:jobs.sw (fun () ->
    Eio.Cancel.protect (fun () -> launch (fun () ->
      if Atomic.get stopped then raise (Eio.Cancel.Cancelled Exit);
      run ~should_cancel:(fun () -> Atomic.get stopped)))) in
  let job = {stopped;result} in
  jobs.active <- Job job :: List.filter (fun (Job j) -> not (Promise.is_resolved j.result)) jobs.active;
  job

let blocking fn = Laccolith_host.Native_worker.blocking ~label:"laccolith native I/O" fn
(* Owner callbacks may suspend on the writer domain. Only the supplied pure
   or native function crosses to the worker. The switch joins both on exit. *)
let start_owner jobs run = start_with jobs (fun f -> f ()) run
let compute jobs f = Eio.Switch.check jobs.sw; jobs.run f
let start jobs run = start_with jobs jobs.run run
let start_io jobs run = start_with jobs blocking run

type 'event transport =
  should_cancel:(unit -> bool) -> timeout_ms:int -> on_event:('event -> bool) ->
  Laccolith_sys.Http.stream_result

let stream ?(capacity=32) (transport : 'event transport) ~should_cancel ~timeout_ms ~on_event =
  if capacity < 1 then invalid_arg "stream capacity must be positive";
  Eio.Switch.run ~name:"provider request" @@ fun sw ->
  let stopped = Atomic.make false in
  let cancelled () = Atomic.get stopped in
  let lock = Mutex.create () and room = Condition.create () in
  let queue = Queue.create () and ready = Eio.Condition.create () in
  let stop () =
    if not (Atomic.exchange stopped true) then
      Mutex.protect lock (fun () -> Queue.clear queue; Condition.broadcast room) in
  (* This callback may run under curl's C stack. Never suspend an Eio fiber
     here. Only the blocking worker waits for space, with the mutex released. *)
  let push event =
    let added = Mutex.protect lock (fun () ->
      while Queue.length queue >= capacity && not (cancelled ()) do
        Condition.wait room lock
      done;
      if cancelled () then false else (Queue.add event queue; true)) in
    if added then Eio.Condition.broadcast ready;
    added in
  let take () = Mutex.protect lock (fun () ->
    match Queue.take_opt queue with
    | None -> None
    | Some _ as event -> Condition.signal room; event) in
  let worker = Fiber.fork_promise ~sw (fun () ->
    Eio.Cancel.protect (fun () -> blocking (fun () ->
      transport ~should_cancel:cancelled ~timeout_ms ~on_event:push))) in
  (* A periodic input poll also covers a connection that never sends headers.
     Notifications wake us earlier on the first byte. A saturated producer
     yields to other fibers between bounded batches. *)
  let wait () =
    Fiber.first
      (fun () -> Eio.Condition.loop_no_mutex ready (fun () ->
        if Promise.is_resolved worker || Mutex.protect lock (fun () -> not (Queue.is_empty queue))
        then Some () else None))
      (fun () -> Eio_unix.sleep 0.015) in
  let rec drain budget =
    Fiber.check ();
    if should_cancel () then stop ()
    else if budget = 0 then (Fiber.yield (); drain capacity)
    else match take () with
      | Some event -> if on_event event then drain (budget-1) else stop ()
      | None when Promise.is_resolved worker ->
          (* An event may have been enqueued between the empty observation
             and completion. Publication of the result is the final fence. *)
          if not (Mutex.protect lock (fun () -> Queue.is_empty queue)) then drain capacity
      | None -> wait (); drain capacity in
  Fun.protect ~finally:stop @@ fun () ->
  drain capacity;
  let result = Promise.await_exn worker in
  if cancelled () then {result with cancelled=true} else result

let provider_stream transport ~should_cancel ~timeout_ms ~on_event =
  let open Laccolith_provider.Providers in
  (* The transport may still observe usage or an unconfirmed child cleanup
     after the owner has closed the stream. Only those facts survive a stop.
     Read the producer's slots after the switch has joined the worker. *)
  let accounting = ref None and interruption = ref None in
  let usage_seen = ref false and interruption_seen = ref false in
  let produce ~should_cancel ~timeout_ms ~on_event =
    transport ~should_cancel ~timeout_ms ~on_event:(fun ev ->
      (match ev with
       | Usage _ -> accounting := Some ev
       | Uncertain_disconnect _ -> interruption := Some ev
       | _ -> ());
      on_event ev) in
  let result = stream produce ~should_cancel ~timeout_ms ~on_event:(fun ev ->
    (match ev with
     | Usage _ -> usage_seen := true
     | Uncertain_disconnect _ -> interruption_seen := true
     | _ -> ());
    on_event ev) in
  if not result.cancelled then result
  else (
    let deliver ev = ignore (on_event ev) in
    if not !usage_seen then Option.iter deliver !accounting;
    if not !interruption_seen then Option.iter deliver !interruption;
    if Option.is_some !interruption then {result with cancelled=false} else result)
