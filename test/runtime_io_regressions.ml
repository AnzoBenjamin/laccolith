module Io = Runtime_io
module Http = Laccolith_sys.Http

let checks = ref 0
let check label ok =
  incr checks;
  if not ok then failwith label

exception Marker

let complete : Http.stream_result =
  {http_status=200;http_version=None;content_type=None;curl_code=0;cancelled=false;error_message=""}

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
let cpu_pool mgr =
  let owner = Domain.self () in
  Io.with_jobs mgr (fun jobs ->
    let worker = Io.compute jobs Domain.self in
    check "CPU job ran on owner" (worker <> owner);
    check "compute failed to propagate exception"
      (try Io.compute jobs (fun () -> raise Marker) with Marker -> true);
    check "CPU executor was recreated" (Io.compute jobs Domain.self = worker);
    let started = Atomic.make false and returned = Atomic.make false in
    let running = Io.start jobs (fun ~should_cancel ->
      Atomic.set started true;
      ignore (poll_worker should_cancel);
      Unix.sleepf 0.01;
      Atomic.set returned true;
      Domain.self ()) in
    eventually (fun () -> Atomic.get started);
    let entered = Atomic.make false in
    let queued = Io.start jobs (fun ~should_cancel:_ -> Atomic.set entered true) in
    let last = Io.start jobs (fun ~should_cancel:_ -> Domain.self ()) in
    Eio_unix.sleep 0.01;
    check "CPU capacity exceeded or owner stalled" (not (Atomic.get entered || Atomic.get returned));
    Io.cancel queued;
    Io.cancel running;
    check "late result escaped its worker" (Io.await running=worker && Atomic.get returned);
    check "queued cancellation ran work" (try Io.await queued; false with Eio.Cancel.Cancelled _ -> not (Atomic.get entered));
    check "queue did not resume on the original worker" (Io.await last=worker));
  let ready = Atomic.make false and exited = Atomic.make false and late = Atomic.make false in
  Eio.Fiber.first
    (fun () -> Io.with_jobs mgr (fun jobs ->
       ignore (Io.start jobs (fun ~should_cancel ->
         Atomic.set ready true;
         Atomic.set exited (poll_worker should_cancel)));
       ignore (Io.start jobs (fun ~should_cancel:_ -> Atomic.set late true));
       Eio.Fiber.await_cancel ()))
    (fun () -> eventually (fun () -> Atomic.get ready));
  check "scope cancellation lost a running or queued job" (Atomic.get exited && not (Atomic.get late))

let native_pool () =
  let module Worker = Laccolith_host.Native_worker in
  let owner = thread_id () in
  check "unscoped call changed threads" (Worker.run thread_id = owner);
  check "invalid native capacity accepted"
    (try Worker.with_pool ~capacity:0 (fun () -> false) with Invalid_argument _ -> true);
  Worker.with_pool ~capacity:2 @@ fun () ->
  let active = Atomic.make 0 and done_ = Atomic.make 0 and release = Atomic.make false in
  let run () = Worker.run (fun () ->
    if thread_id () = owner then failwith "native operation ran on owner";
    if Atomic.fetch_and_add active 1 >= 2 then failwith "native permit exceeded";
    ignore (poll_worker (fun () -> Atomic.get release));
    Atomic.decr active; Atomic.incr done_) in
  Eio.Switch.run (fun sw ->
    for _ = 1 to 5 do Eio.Fiber.fork ~sw run done;
    eventually (fun () -> Atomic.get active=2);
    let entered = Atomic.make false in
    Eio.Fiber.first
      (fun () -> Worker.run (fun () -> Atomic.set entered true))
      (fun () -> Eio_unix.sleep 0.01);
    check "cancelled waiter submitted native work" (not (Atomic.get entered) && Atomic.get done_=0);
    Atomic.set release true);
  check "native workers escaped scope" (Atomic.get active=0 && Atomic.get done_=5);
  check "native exception swallowed" (try Worker.run (fun () -> raise Marker) with Marker -> true);
  check "worker failed to release permit" (Worker.run thread_id <> owner)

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

(* Exercise the actual C callback while libcurl owns its handles. A raising
   callback must survive a compacting GC, then reach OCaml after cleanup. *)
let curl_callbacks () =
  Unix.putenv "no_proxy" "127.0.0.1";
  let listener = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close listener) @@ fun () ->
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback,0));
  Unix.listen listener 3;
  let port = match Unix.getsockname listener with ADDR_INET (_,port) -> port | _ -> assert false in
  let url = Printf.sprintf "http://127.0.0.1:%d/fixture" port in
  let serve () =
    let ready,_,_ = Unix.select [listener] [] [] 3. in
    if ready=[] then failwith "missing loopback request";
    let client,_ = Unix.accept ~cloexec:true listener in
    let input = Unix.in_channel_of_descr client in
    Fun.protect ~finally:(fun () -> close_in_noerr input) @@ fun () ->
    while input_line input <> "\r" do () done;
    if really_input_string input 2 <> "{}" then failwith "unexpected fixture body";
    let response = "HTTP/1.1 200 OK\r\nContent-Type: Text/Event-Stream; charset=utf-8\r\nContent-Length: 8\r\nConnection: close\r\n\r\ndata:1\n\n" in
    let rec send pos = if pos<String.length response then (
      let n = Unix.write_substring client response pos (String.length response-pos) in
      if n=0 then failwith "short loopback write";
      send (pos+n)) in
    send 0 in
  let transfer on_chunk =
    let answer = ref None in
    Eio.Fiber.both
      (fun () -> Io.blocking serve)
      (fun () -> answer := Some (try Ok (Io.blocking (fun () ->
        Http.post_observed ~url ~headers:[||] ~body:"{}" ~timeout_ms:2000
          ~should_cancel:(fun () -> false) ~on_chunk)) with Marker -> Error Marker));
    Option.get !answer in
  let metadata ~status ~content_type =
    Gc.compact ();
    if status<>200 || content_type<>Some "text/event-stream" then failwith "metadata missing before body" in
  for _ = 1 to 3 do
    check "C callback swallowed an exception" (match transfer (fun ~status ~content_type _ ->
        metadata ~status ~content_type; raise Marker) with Error Marker -> true | _ -> false)
  done;
  let refused = transfer (fun ~status:_ ~content_type:_ _ -> false) |> Result.get_ok in
  check "C callback stop not reported" (refused.cancelled && refused.curl_code<>0);
  let body = Buffer.create 8 in
  let done_ = transfer (fun ~status ~content_type s ->
    metadata ~status ~content_type; Buffer.add_string body s; true) |> Result.get_ok in
  check "subsequent curl transfer or owned metadata damaged" (not done_.cancelled && done_.curl_code=0 &&
      done_.content_type=Some "text/event-stream" && done_.http_version=Some "HTTP/1.1" &&
      Buffer.contents body="data:1\n\n");
  let fail () = Gc.compact (); raise Marker in
  check "GET polling exception lost" (try
    ignore (Io.blocking (fun () -> Http.get_cancellable ~should_cancel:fail ~url ~headers:[||] ~timeout_ms:1000));
    false with Marker -> true);
  check "POST polling exception lost" (try
    ignore (Io.blocking (fun () -> Http.post_stream_cancellable ~should_cancel:fail ~url ~headers:[||]
      ~body:"{}" ~timeout_ms:1000 ~on_chunk:(fun _ -> true))); false with Marker -> true);
  check "poll raised after request was sent" (Unix.select [listener] [] [] 0.=([],[],[]))

(* A synchronized frame can exceed the pipe capacity. Run a compacting GC
   while the terminal worker is blocked and then check the entire frame. *)
let terminal_backpressure () =
  if not Sys.win32 then (
    let saved = Unix.dup ~cloexec:true Unix.stdout in
    let read_fd,write_fd = Unix.pipe ~cloexec:true () in
    let input = Unix.in_channel_of_descr read_fd in
    let frame = String.init (2 * 1024 * 1024) (fun n -> Char.chr (32 + n mod 94)) in
    Fun.protect ~finally:(fun () ->
      Unix.dup2 saved Unix.stdout; Unix.close saved; close_in_noerr input) (fun () ->
      Unix.dup2 write_fd Unix.stdout; Unix.close write_fd;
      Eio.Switch.run @@ fun sw ->
      let writer = Eio.Fiber.fork_promise ~sw (fun () ->
        Io.blocking (fun () -> Laccolith_sys.Term.write_sync frame)) in
      let ready,_,_ = Unix.select [read_fd] [] [] 3. in
      check "no terminal output started" (ready<>[]);
      Gc.compact ();
      let output = really_input_string input (String.length frame + 16) in
      check "synchronized frame changed under backpressure"
        (Eio.Promise.await_exn writer=Ok () && output="\027[?2026h" ^ frame ^ "\027[?2026l")))

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn env#clock 15. (fun () ->
    job_scope env#domain_mgr;
    cpu_pool env#domain_mgr;
    native_pool ();
    terminal_backpressure ();
    curl_callbacks ();
    stream_order ();
    silence ();
    provider_stop ();
    pressure ());
  Printf.printf "Runtime job ownership, cancellation and bounded delivery passed (%d checks)\n" !checks
