let () =
  let workspace = Laccolith_core.make_workspace (Sys.getcwd ()) in
  Printf.printf "laccolith research kernel\nworkspace: %s\n" workspace.root
