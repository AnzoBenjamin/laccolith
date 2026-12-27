module Io = Runtime_io
module Http = Laccolith_sys.Http

let checks = ref 0
let check label ok =
  incr checks;
  if not ok then failwith label

exception Marker

let complete : Http.stream_result =
  {http_status=200;curl_code=0;cancelled=false;error_message=""}

let eventually f =
  let rec loop n =
    if f () then ()
    else if n = 0 then failwith "worker failed to make progress"
    else (Eio_unix.sleep 0.002; loop (n-1)) in
  loop 1000

let poll_worker should_cancel =
  let deadline = Unix.gettimeofday () +. 3. in
  while not (should_cancel ()) && Unix.gettimeofday () < deadline do
    Unix.sleepf 0.001
  done;
  should_cancel ()

let job_scope mgr =
  let owner = Domain.self () in
  let exited = Atomic.make false and ready = Atomic.make false in
  let work ~should_cancel =
    Atomic.set ready true;
    let stopped = poll_worker should_cancel in
    Atomic.set exited stopped;
    Domain.self () in
  Io.with_jobs mgr (fun jobs ->
    let job = Io.start jobs work in
    eventually (fun () -> Atomic.get ready);
    check "session owner stalled" (Io.peek job = None);
    Io.cancel job; Io.cancel job;
    check "verification reused the owner domain" (Io.await job <> owner);
    check "explicit cancellation did not join" (Atomic.get exited);
    check "completed promise unavailable" (match Io.peek job with Some (Ok _) -> true | _ -> false);
    let error = Io.start jobs (fun ~should_cancel:_ -> raise Marker) in
    check "worker exception missing" (try ignore (Io.await error); false with Marker -> true));
  List.iter (fun abort ->
    Atomic.set ready false;
    Atomic.set exited false;
    let failed = try
      Io.with_jobs mgr (fun jobs ->
        ignore (Io.start jobs work);
        eventually (fun () -> Atomic.get ready);
        if abort then raise Marker);
      false
    with Marker -> true in
    check "unexpected scope failure" (failed=abort);
    check "worker escaped normal or exceptional scope exit" (Atomic.get exited)) [false;true];
  Atomic.set ready false;
  Atomic.set exited false;
  Eio.Fiber.first
    (fun () -> Io.with_jobs mgr (fun jobs ->
       ignore (Io.start jobs work);
       Eio.Fiber.await_cancel ()))
    (fun () -> eventually (fun () -> Atomic.get ready));
  check "worker escaped parent cancellation" (Atomic.get exited)

let thread_id () = Thread.id (Thread.self ())
let stream_order () =
  let owner = thread_id () in
  let seen = ref [] and produced = Atomic.make 0 and worker = Atomic.make owner in
  let producer ~should_cancel:_ ~timeout_ms ~on_event =
    Atomic.set worker (thread_id ());
    for i = 1 to timeout_ms do
      if not (on_event i) then failwith "ordered stream cancelled";
      Atomic.set produced i
    done;
    complete in
  let on_event event =
    if thread_id () <> owner then failwith "event ran on worker";
    if event = 1 then (
      eventually (fun () -> Atomic.get produced >= 3);
      Eio_unix.sleep 0.01;
      check "queue bound exceeded" (Atomic.get produced = 3));
    seen := event :: !seen;
    true in
  let should_cancel () =
    if thread_id () <> owner then failwith "input hook ran on worker";
    false in
  let result = Io.stream ~capacity:2 producer ~timeout_ms:1000 ~should_cancel ~on_event in
  check "blocking transport ran on UI owner" (Atomic.get worker <> owner);
  check "ordered delivery or completion" (result=complete &&
    List.rev !seen = List.init 1000 ((+) 1));
  check "unbounded queue accepted" (try
    ignore (Io.stream ~capacity:0 producer ~timeout_ms:1 ~should_cancel ~on_event); false
    with Invalid_argument _ -> true)

let silence () =
  let exited = Atomic.make false and active = Atomic.make false in
  let producer ~should_cancel ~timeout_ms:_ ~on_event =
    Atomic.set active true;
    let stopped = poll_worker should_cancel in
    (* A local stop takes precedence over late events, including a late
       successful transport return. It says nothing about remote execution. *)
    let accepted = on_event "late" in
    Atomic.set exited (stopped && not accepted);
    complete in
  let pulses = ref 0 and cancel = ref false in
  Eio.Fiber.both
    (fun () ->
      let result = Io.stream producer ~timeout_ms:5000
          ~should_cancel:(fun () -> incr pulses; !cancel)
          ~on_event:(fun _ -> failwith "late event escaped") in
      check "cancellation lost to a late success" result.cancelled;
      check "silent transport escaped switch" (Atomic.get exited))
    (fun () ->
      eventually (fun () -> Atomic.get active && !pulses >= 3);
      cancel := true);
  Atomic.set active false;
  Atomic.set exited false;
  Eio.Fiber.first
    (fun () -> ignore (Io.stream producer ~timeout_ms:5000 ~should_cancel:(fun () -> false)
      ~on_event:(fun _ -> failwith "late event escaped")))
    (fun () -> eventually (fun () -> Atomic.get active));
  check "parent cancellation leaked silent producer" (Atomic.get exited)

let pressure () =
  List.iter (fun fault ->
    let exited = Atomic.make false and made = Atomic.make 0 in
    let producer ~should_cancel ~timeout_ms:_ ~on_event =
      let rec loop i =
        Atomic.set made i;
        if on_event i then loop (i+1)
        else (Atomic.set exited (should_cancel ()); complete) in
      loop 1 in
    let consumer event =
      check "event after stop" (event=1);
      eventually (fun () -> Atomic.get made >= 3);
      if fault then raise Marker else false in
    let raised = try
      let result = Io.stream ~capacity:1 producer ~timeout_ms:200 ~should_cancel:(fun () -> false)
          ~on_event:consumer in
      check "observer stop lost" result.cancelled;
      false
    with Marker -> true in
    check "callback exception changed" (raised=fault);
    check "blocked producer escaped cleanup" (Atomic.get exited)) [false;true];
  let producer ~should_cancel:_ ~timeout_ms:_ ~on_event:_ = raise Marker in
  check "worker exception was swallowed"
    (try ignore (Io.stream producer ~timeout_ms:10 ~should_cancel:(fun () -> false)
        ~on_event:(fun _ -> true)); false with Marker -> true)

let provider_stop () =
  let open Laccolith_provider.Providers in
  let owner = thread_id () in
  let usage = Usage {input_tokens=Some 12;output_tokens=None;
                     cache_read_tokens=None;cache_write_tokens=None} in
  let interrupted = Uncertain_disconnect "bridge cleanup unconfirmed" in
  List.iter (fun (uncertain,early) ->
    let started = Atomic.make false and seen = ref [] in
    let producer ~should_cancel ~timeout_ms:_ ~on_event =
      if early then ignore (on_event usage);
      Atomic.set started true;
      if not (poll_worker should_cancel) then failwith "stop was not propagated";
      if not early then ignore (on_event usage);
      ignore (on_event (Text_delta "late text"));
      ignore (on_event (Tool_call_delta {call_id="late";name=Some "create_file";args_delta="{}"}));
      ignore (on_event (Completed {stop_reason="late"}));
      if uncertain then ignore (on_event interrupted);
      {complete with cancelled=not uncertain} in
    let result = Io.provider_stream producer ~timeout_ms:4000
        ~should_cancel:(fun () -> Atomic.get started && (not early || !seen <> []))
        ~on_event:(fun ev ->
          check "late status emitted outside owner" (owner=thread_id ());
          seen := ev :: !seen; true) in
    check "cleanup uncertainty hidden by local cancellation" (result.cancelled <> uncertain);
    check "lost usage, duplicate metadata or leaked content"
      (List.rev !seen = if uncertain then [usage;interrupted] else [usage]))
    [false,false;false,true;true,false;true,true]

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn env#clock 15. (fun () ->
    job_scope env#domain_mgr;
    stream_order ();
    silence ();
    provider_stop ();
    pressure ());
  Printf.printf "Runtime job ownership, cancellation and bounded delivery passed (%d checks)\n" !checks
