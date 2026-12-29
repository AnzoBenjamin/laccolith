(* Optional local measurement. Run with dune exec ./test/cpu_benchmark.exe.
   Compare identical sequential work. Timing is never a correctness gate. *)
let () = Eio_main.run @@ fun env ->
  Runtime_io.with_jobs env#domain_mgr @@ fun jobs ->
  let fresh = Eio.Domain_manager.run_raw env#domain_mgr in
  let shared = Runtime_io.compute jobs in
  let measure count bytes =
    let input = String.make bytes 'a' in
    let expected = Digest.BLAKE256.string input in
    let digest () = Digest.BLAKE256.string (Sys.opaque_identity input) in
    let trial name dispatch =
      let start = Eio.Time.now env#clock in
      for _ = 1 to count do
        if dispatch digest <> expected then failwith "worker digest mismatch"
      done;
      Printf.printf "%s x%d %d B %.2f ms\n%!" name count bytes
        (1000. *. (Eio.Time.now env#clock -. start)) in
    for i = 1 to 3 do
      if i mod 2 = 1 then (trial "fresh" fresh; trial "shared" shared)
      else (trial "shared" shared; trial "fresh" fresh)
    done in
  measure 100 65536;
  measure 12 8388608
