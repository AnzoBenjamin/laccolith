(* Only the CLI installs a worker scope. Direct library calls, including the
   standalone native fault fixtures, keep their caller's execution context. *)
type pool = { permits : Eio.Semaphore.t }
let slot : pool Eio.Fiber.key = Eio.Fiber.create_key ()

let with_pool ~capacity f =
  if capacity < 1 then invalid_arg "native worker capacity";
  Eio.Fiber.with_binding slot {permits=Eio.Semaphore.make capacity} f

let current () = try Eio.Fiber.get slot with Effect.Unhandled _ -> None

let run ?(label="workspace I/O") fn =
  match current () with
  | None -> fn ()
  | Some pool ->
      Eio.Fiber.check ();
      Eio.Semaphore.acquire pool.permits;
      Fun.protect ~finally:(fun () -> Eio.Semaphore.release pool.permits) @@ fun () ->
      Eio.Fiber.check ();
      (* Once submitted, a blocking syscall owns its inputs until it returns.
         Never let cancellation close the handle or release the lock early. *)
      Eio.Cancel.protect (fun () -> Eio_unix.run_in_systhread ~label fn)

(* Discard a late read before it can issue a capability. Do not apply this
   check to acquired resources or writes whose outcomes need settlement. *)
let observe ?label fn =
  let result = run ?label fn in
  if Option.is_some (current ()) then Eio.Fiber.check ();
  result

let cleanup fn = match current () with
  | None -> fn ()
  | Some _ -> Eio.Cancel.protect (fun () -> run ~label:"release workspace resource" fn)

(* Process waits and transports always have an Eio owner. Even direct
   library callers need a separate thread so they can poll cancellation. *)
let blocking ~label fn = match current () with
  | Some _ -> run ~label fn
  | None -> Eio_unix.run_in_systhread ~label fn

let worker : Laccolith_sys.worker = {run=(fun f -> run f); cleanup}
