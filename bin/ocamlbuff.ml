let () =
  let workspace = Ocamlbuff_core.make_workspace (Sys.getcwd ()) in
  Printf.printf "ocamlbuff research kernel\nworkspace: %s\n" workspace.root

