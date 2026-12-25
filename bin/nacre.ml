let () =
  let workspace = Nacre_core.make_workspace (Sys.getcwd ()) in
  Printf.printf "nacre research kernel\nworkspace: %s\n" workspace.root
