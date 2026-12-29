(* Embed the Linux launcher in the native library so the CLI remains a single
   distributable executable. Never discover the relay from a project or PATH. *)
let () =
  let data = In_channel.with_open_bin Sys.argv.(1) In_channel.input_all in
  Printf.printf "let contents = Some %S\n" data
