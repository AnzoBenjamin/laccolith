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

let find_executable names =
  let path_env =
    match Sys.getenv_opt "PATH" with
    | Some p -> String.split_on_char ':' p
    | None -> [ "/usr/bin"; "/bin" ]
  in
  let check_dir name dir =
    let full = Filename.concat dir name in
    try
      let st = Unix.stat full in
      st.st_kind = Unix.S_REG && (st.st_perm land 0o111 <> 0)
    with _ -> false
  in
  let rec find_name = function
    | [] -> None
    | name :: rest -> (
        match List.find_opt (check_dir name) path_env with
        | Some dir -> Some (Filename.concat dir name)
        | None -> find_name rest)
  in
  find_name names

let detect_os () =
  match
    Laccolith_sys.Proc.run ~cwd:"/tmp" ~argv:[| "uname"; "-s" |]
      ~timeout_ms:2000 ~max_output_bytes:256
  with
  | Ok out when out.exit_code = 0 -> String.trim out.stdout
  | _ -> "Unknown"

let probe_bwrap bin =
  match
    Laccolith_sys.Proc.run ~cwd:"/tmp"
      ~argv:
        [|
          bin;
          "--ro-bind";
          "/";
          "/";
          "--dev";
          "/dev";
          "--proc";
          "/proc";
          "--unshare-net";
          "--";
          "true";
        |]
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

let detect () =
  match detect_os () with
  | "Linux" -> (
      match find_executable [ "bwrap" ] with
      | Some bin -> probe_bwrap bin
      | None -> Unavailable "bwrap_not_installed")
  | "Darwin" -> (
      match find_executable [ "sandbox-exec" ] with
      | Some bin -> Seatbelt bin
      | None -> Unavailable "seatbelt_not_found")
  | other -> Unavailable ("unsupported_os:" ^ other)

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
        let prefix =
          [
            bin;
            "--ro-bind";
            "/";
            "/";
            "--dev";
            "/dev";
            "--proc";
            "/proc";
            "--tmpfs";
            "/tmp";
            bind_flag;
            policy.workspace_root;
            policy.workspace_root;
            "--chdir";
            policy.workspace_root;
            "--die-with-parent";
          ]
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
            Printf.sprintf "(allow file-write* (subpath \"%s\") (subpath \"/tmp\"))"
              ws
          else "(deny file-write*)"
        in
        let sbpl =
          Printf.sprintf
            "(version 1) (allow default) %s (deny file-write*) %s"
            net_rule write_rule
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
