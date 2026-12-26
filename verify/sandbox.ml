type backend =
  | Bwrap of string
  | Seatbelt of string
  | Unavailable of string

type policy = {
  workspace_root : string;
  writable : bool;
  allow_network : bool;
}

let backend_to_string = function
  | Bwrap p -> Printf.sprintf "bwrap (%s)" p
  | Seatbelt p -> Printf.sprintf "seatbelt (%s)" p
  | Unavailable reason -> Printf.sprintf "unavailable (%s)" reason

let linux_runtime =
  ["/usr";"/bin";"/sbin";"/lib";"/lib64";"/etc/ld.so.cache"]
  |> List.filter Sys.file_exists
  |> List.concat_map (fun path -> ["--ro-bind"; path; path])

let linux_base bin =
  [bin; "--unshare-pid"; "--unshare-ipc"; "--unshare-uts"; "--die-with-parent"]
  @ linux_runtime @ ["--dev";"/dev";"--proc";"/proc";"--tmpfs";"/tmp"]

let probe_bwrap bin =
  match
    Laccolith_sys.Proc.run ~cwd:"/tmp"
      ~argv:(Array.of_list (linux_base bin @ ["--unshare-net"; "--"; "/usr/bin/true"]))
      ~timeout_ms:3000 ~max_output_bytes:4096
  with
  | Ok out when out.exit_code = 0 && not out.timed_out -> Bwrap bin
  | Ok out ->
      let detail = String.trim out.stderr in
      let reason =
        if detail = "" then Printf.sprintf "bwrap_probe_failed(exit=%d)" out.exit_code
        else "bwrap_restricted: " ^ detail
      in
      Unavailable reason
  | Error e -> Unavailable ("bwrap_error: " ^ Laccolith_sys.error_to_string e)

(* The sandbox is a host boundary, not a checker selected by the project
   or PATH. A command returning zero is not proof of sandbox enforcement. *)
let detect () =
  if Sys.file_exists "/usr/bin/bwrap" then probe_bwrap "/usr/bin/bwrap"
  else if Sys.file_exists "/usr/bin/sandbox-exec" then
    Unavailable "macOS Seatbelt probe has not established allowed and denied operations"
  else Unavailable "system_sandbox_not_found"

let qualified = function
  | Some (Unavailable _ as unavailable) -> unavailable
  | supplied ->
      let backend = detect () in
      match supplied with
      | None -> backend
      | Some expected when expected = backend -> backend
      | Some _ -> Unavailable "sandbox_not_qualified"

(* The executable is mounted as one file, not the user's entire switch or
   home. The build tree and temporary files are new per invocation. *)
let dune_environment =
  ["PATH=/tools:/usr/bin:/bin"; "LANG=C"; "CI=1"; "NO_COLOR=1"; "TERM=dumb";
   "HOME=/tmp"; "TMPDIR=/tmp"; "PWD=/src"; "DUNE_CACHE=disabled"]

let dune_prefix ~bin ~source ~checker =
  let setenv binding =
    let eq = String.index binding '=' in
    ["--setenv"; String.sub binding 0 eq;
     String.sub binding (eq+1) (String.length binding - eq - 1)] in
  linux_base bin @
  ["--unshare-net"; "--ro-bind"; source; "/src";
   "--ro-bind"; checker; "/tools/dune"; "--tmpfs"; "/scratch";
   "--chdir"; "/src"; "--clearenv"] @ List.concat_map setenv dune_environment @ ["--"]

let run_dune ~bin ~source ~checker ~argv ~timeout_ms ~max_output_bytes =
  let prefix = dune_prefix ~bin ~source ~checker in
  let invoke args ~timeout_ms ~max_output_bytes =
    Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:(Array.of_list (prefix @ args))
      ~timeout_ms ~max_output_bytes in
  let probe = ["/bin/sh"; "-ec";
    "test -x /tools/dune; test -r /src; test \"$PWD\" = /src; \
     if (: > /src/.laccolith-write-probe) 2>/dev/null; then exit 1; fi; \
     : > /scratch/write-probe; : > /tmp/write-probe"] in
  match invoke probe ~timeout_ms:3000 ~max_output_bytes:4096 with
  | Ok out when out.exit_code = 0 && not out.timed_out && out.cleanup_observed ->
      invoke argv ~timeout_ms ~max_output_bytes |> Result.map_error (fun e -> `Sys e)
  | Ok out -> Error (`Unavailable ("immutable_sandbox_probe_failed: " ^ out.stderr))
  | Error e -> Error (`Unavailable (Laccolith_sys.error_to_string e))

let escape_seatbelt s =
  let buf = Buffer.create (String.length s) in
  String.iter
    (function
      | '"' -> Buffer.add_string buf "\\\""
      | '\\' -> Buffer.add_string buf "\\\\"
      | c -> Buffer.add_char buf c)
    s;
  Buffer.contents buf

let wrap_argv ~backend ~policy ~argv =
  if Array.length argv = 0 then Error "empty_argv"
  else
    match backend with
    | Unavailable reason -> Error ("sandbox_unavailable: " ^ reason)
    | Bwrap bin ->
        let bind_flag = if policy.writable then "--bind" else "--ro-bind" in
        let net_args = if policy.allow_network then [] else [ "--unshare-net" ] in
        let prefix = linux_base bin @
          [bind_flag; policy.workspace_root; policy.workspace_root;
           "--chdir"; policy.workspace_root]
          @ net_args @ [ "--" ]
        in
        Ok (Array.append (Array.of_list prefix) argv)
    | Seatbelt bin ->
        let ws = escape_seatbelt policy.workspace_root in
        let net_rule =
          if policy.allow_network then "(allow network*)" else "(deny network*)"
        in
        let write_rule =
          if policy.writable then
            Printf.sprintf "(allow file-write* (subpath \"%s\"))"
              ws
          else "(deny file-write*)"
        in
        let sbpl =
          Printf.sprintf
            "(version 1) (deny default) (allow process-exec process-fork sysctl-read) \
             (allow file-read* (subpath \"/System\") (subpath \"/usr\") \
              (subpath \"/bin\") (subpath \"/dev\") (subpath \"%s\")) %s %s"
            ws net_rule write_rule
        in
        Ok (Array.append [| bin; "-p"; sbpl |] argv)

let run_sandboxed ?backend ~policy ~argv ~timeout_ms ~max_output_bytes () =
  let eff_backend = match backend with Some b -> b | None -> detect () in
  match wrap_argv ~backend:eff_backend ~policy ~argv with
  | Error reason -> Error (`Unavailable reason)
  | Ok wrapped_argv -> (
      match
        Laccolith_sys.Proc.run ~cwd:policy.workspace_root ~argv:wrapped_argv
          ~timeout_ms ~max_output_bytes
      with
      | Ok outcome -> Ok outcome
      | Error e -> Error (`Sys e))
