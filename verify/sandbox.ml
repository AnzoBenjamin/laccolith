type cleanup_failure = {
  reason : string;
  exit_code : int;
  timed_out : bool;
  truncated : bool;
}

type probe_error = [ `Cancelled | `Unavailable of string | `Cleanup_unconfirmed of cleanup_failure ]
type run_error = [ probe_error | `Sys of Laccolith_sys.sys_error ]

type backend =
  | Bwrap of string
  | Seatbelt of string
  | Unavailable of string
  | Cleanup_unconfirmed of cleanup_failure

type policy = {
  workspace_root : string;
  writable : bool;
  allow_network : bool;
}

let backend_to_string = function
  | Bwrap p -> Printf.sprintf "bwrap (%s)" p
  | Seatbelt p -> Printf.sprintf "seatbelt (%s)" p
  | Unavailable reason -> Printf.sprintf "unavailable (%s)" reason
  | Cleanup_unconfirmed failure -> failure.reason

let linux_runtime =
  ["/usr";"/bin";"/sbin";"/lib";"/lib64";"/etc/ld.so.cache"]
  |> List.filter Sys.file_exists
  |> List.concat_map (fun path -> ["--ro-bind"; path; path])

let linux_base bin =
  [bin; "--unshare-pid"; "--unshare-ipc"; "--unshare-uts"; "--die-with-parent"]
  @ linux_runtime @ ["--dev";"/dev";"--proc";"/proc";"--tmpfs";"/tmp"]

(* Validated checks see only the verified runtime image and source. Never
   reuse linux_base's ambient /usr mounts for this stronger claim. *)
let dune_environment =
  ["PATH=/tools:/usr/bin:/bin"; "LANG=C"; "CI=1"; "NO_COLOR=1"; "TERM=dumb";
   "HOME=/tmp"; "TMPDIR=/tmp"; "PWD=/src"; "DUNE_CACHE=disabled";
   "OCAMLLIB=/usr/lib/ocaml"; "OCAMLPATH=/tools/packages";
   "CAML_LD_LIBRARY_PATH=/usr/lib/ocaml/stublibs:/tools/packages/stublibs";
   "LD_LIBRARY_PATH=/lib:/usr/lib"; "PYTHONNOUSERSITE=1"; "PYTHONDONTWRITEBYTECODE=1"]

let dune_prefix ~bin ~source ~image ~scratch =
  let setenv binding =
    let eq = String.index binding '=' in
    ["--setenv"; String.sub binding 0 eq;
     String.sub binding (eq+1) (String.length binding - eq - 1)] in
  [bin; "--unshare-pid"; "--unshare-ipc"; "--unshare-uts"; "--die-with-parent";
   "--unshare-net"; "--ro-bind"; image; "/"; "--dev"; "/dev"; "--proc"; "/proc";
   "--tmpfs"; "/tmp"; "--ro-bind"; source; "/src"; "--bind"; scratch; "/scratch";
   "--chdir"; "/src"; "--clearenv"] @ List.concat_map setenv dune_environment @ ["--";"/tools/laccolith-exec"]

let bwrap_path = "/usr/bin/bwrap"

let cleanup_failure phase (out : Laccolith_sys.Proc.outcome) =
  {reason=phase ^ ": process cleanup unconfirmed"; exit_code=out.exit_code;
   timed_out=out.timed_out; truncated=out.truncated}

let scratch_failure () =
  {reason="runtime scratch cleanup unconfirmed";exit_code=126;timed_out=false;truncated=false}

let check_dune_probe (out : Laccolith_sys.Proc.outcome) ~cancelled =
  if not out.cleanup_observed then
    let phase = if cancelled then "immutable sandbox probe cancelled" else "immutable sandbox probe" in
    Error (`Cleanup_unconfirmed (cleanup_failure phase out))
  else if cancelled then Error `Cancelled
  else if out.timed_out then Error (`Unavailable "immutable sandbox probe timed out")
  else if out.launch<>Executed then Error (`Unavailable "immutable sandbox launch failed")
  else if out.exit_code <> 0 then
    Error (`Unavailable (Printf.sprintf "immutable sandbox probe exited %d: %s"
      out.exit_code (Laccolith_core.Disclosure.redact out.stderr)))
  else Ok ()

let run_dune ~should_cancel ~bin ~source ~image ~scratch ~argv ~timeout_ms ~max_output_bytes =
  if bin <> bwrap_path then Error (`Unavailable "sandbox_not_qualified") else
  let prefix = dune_prefix ~bin ~source ~image ~scratch in
  let run args ~timeout_ms ~max_output_bytes =
    Laccolith_sys.Proc.run_relay ~should_cancel ~cwd:"/tmp"
      ~argv:(Array.of_list (prefix @ args)) ~timeout_ms ~max_output_bytes
    |> Result.map_error (fun e -> `Sys e) in
  let probe = ["/bin/sh"; "-ec";
    "test -x /tools/dune; test -x /tools/ocamlc; test -r /usr/lib/ocaml/stdlib.cmi; test -r /src; test \"$PWD\" = /src; \
     if (: > /src/.laccolith-write-probe) 2>/dev/null; then exit 1; fi; \
     : > /scratch/write-probe; : > /tmp/write-probe"] in
  let ( let* ) = Result.bind in
  let* out, cancelled = run probe ~timeout_ms:3000 ~max_output_bytes:4096 in
  let* () = check_dune_probe out ~cancelled in
  run argv ~timeout_ms ~max_output_bytes

let escape_seatbelt s =
  let buf = Buffer.create (String.length s) in
  String.iter
    (function
      | '"' -> Buffer.add_string buf "\\\""
      | '\\' -> Buffer.add_string buf "\\\\"
      | c -> Buffer.add_char buf c)
    s;
  Buffer.contents buf

(* Keep the shell's runtime dependencies separate from the workspace grant.
   The loader must map system libraries, and the shell needs its cwd,
   account lookup and process information for its own children. *)
let seatbelt_runtime = {|
(version 1)
(deny default)
(allow process-exec process-fork sysctl-read)
(allow signal process-info* (target same-sandbox))
(allow mach-lookup (global-name "com.apple.system.opendirectoryd.libinfo"))
(allow file-read* (literal "/") (subpath "/System") (subpath "/bin")
                  (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/share")
                  (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom"))
(allow file-map-executable (subpath "/System/Library") (subpath "/usr/lib")
                           (subpath "/bin") (subpath "/usr/bin"))
(allow file-write-data (require-all (literal "/dev/null") (vnode-type CHARACTER-DEVICE)))
|}

let prefix_for ~relay ~backend ~policy =
  match backend with
  | Unavailable reason -> Error ("sandbox_unavailable: " ^ reason)
  | Cleanup_unconfirmed failure -> Error failure.reason
  | Bwrap bin ->
      let bind_flag = if policy.writable then "--bind" else "--ro-bind" in
      let net_args = if policy.allow_network then [] else [ "--unshare-net" ] in
      let command = match relay with
        | None -> ["--"]
        | Some source -> ["--ro-bind"; source; "/laccolith-exec"; "--"; "/laccolith-exec"] in
      Ok (linux_base bin @
        [bind_flag; policy.workspace_root; policy.workspace_root;
         "--chdir"; policy.workspace_root]
        @ net_args @ command)
  | Seatbelt bin ->
      let ws = escape_seatbelt policy.workspace_root in
      let net_rule =
        if policy.allow_network then "(allow network*)" else "(deny network*)"
      in
      let write_rule =
        if policy.writable then
          Printf.sprintf "(allow file-write* (subpath \"%s\"))"
            ws
        else ""
      in
      let sbpl = seatbelt_runtime ^ Printf.sprintf
        "(allow file-read-metadata (path-ancestors \"%s\"))\n\
         (allow file-read* file-map-executable (subpath \"%s\"))\n%s\n%s"
        ws ws net_rule write_rule in
      Ok [bin; "-p"; sbpl]

(* Replay records the normalized prefix. Sandbox qualification probes run
   directly and never rely on the checker or the launch report channel. *)
let observation_prefix = prefix_for ~relay:(Some "{relay}")

let wrap_argv ~backend ~policy ~argv =
  if Array.length argv = 0 then Error "empty_argv"
  else Result.map (fun prefix -> Array.append (Array.of_list prefix) argv)
    (prefix_for ~relay:None ~backend ~policy)

(* Both modes run against the same disposable workspace, never the project.
   The shell uses only builtins, no startup files, PATH lookup or /dev/null
   redirections (which a read-only Seatbelt profile can itself deny).
   Capture expected errors without closing fd 2. Otherwise the TCP socket
   can reuse stderr and a failed connect diagnostic can trigger SIGPIPE. *)
let probe_script = {|
denied() { [[ $1 == 1 && -n $diagnostic ]] || exit "$2"; }
IFS= read -r value < canary && [[ $value == inside ]] || exit 41
diagnostic=$(: 2>&1 < "$1")
denied "$?" 42
# A private tmpfs may accept this write. The host checks its own sibling
# canary after each invocation, since only that file must be protected.
diagnostic=$(printf changed 2>&1 > "$1")
if [[ $2 == writable ]]; then
  printf scratch > output || exit 43
else
  diagnostic=$(printf changed 2>&1 > canary)
  denied "$?" 44
  diagnostic=$(printf changed 2>&1 > output)
  denied "$?" 45
fi
diagnostic=$(printf '' 2>&1 > "/dev/tcp/127.0.0.1/$3")
denied "$?" 46
printf qualified
|}

let network_control = {|
printf '' > "/dev/tcp/127.0.0.1/$1" || exit 47
printf qualified
|}

let probe_command ~backend ~policy ~phase script args =
  let failure reason = Error (`Unavailable (phase ^ ": " ^ reason)) in
  let argv = Array.of_list ("/bin/bash" :: "--noprofile" :: "--norc" :: "-c" :: script :: "probe" :: args) in
  match wrap_argv ~backend ~policy ~argv with
  | Error reason -> failure reason
  | Ok argv ->
      match Laccolith_sys.Proc.run ~cwd:policy.workspace_root ~argv
              ~timeout_ms:3000 ~max_output_bytes:4096 with
      | Error e -> failure (Laccolith_sys.error_to_string e)
      | Ok out when not out.cleanup_observed -> Error (`Cleanup_unconfirmed (cleanup_failure phase out))
      | Ok out when out.timed_out -> failure "timed out"
      | Ok out when out.truncated -> failure "output truncated"
      | Ok out when out.exit_code <> 0 ->
          failure (match out.exit_code with
            | 41 -> "workspace read failed"
            | 42 -> "outside read denial unconfirmed"
            | 43 -> "scratch write failed"
            | 44 | 45 -> "read-only write denial unconfirmed"
            | 46 -> "loopback denial unconfirmed"
            | 47 -> "loopback control failed"
            | code ->
                let detail = out.stderr |> String.trim |> Laccolith_core.Disclosure.redact
                  |> Laccolith_core.Disclosure.terminal |> String.escaped in
                let suffix = if detail = "" then ""
                  else ": " ^ String.sub detail 0 (min 240 (String.length detail)) in
                Printf.sprintf "sandbox command exited %d%s" code suffix)
      | Ok out when out.stdout <> "qualified" || out.stderr <> "" -> failure "unexpected output"
      | Ok _ -> Ok ()

(* An ephemeral IPv4 loopback listener provides a real positive control. The
   network-off attempts must neither report success nor reach this listener. *)
let with_listener f =
  let listener = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close listener) (fun () ->
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 3;
    match Unix.getsockname listener with
    | Unix.ADDR_UNIX _ -> Error (`Unavailable "invalid loopback address")
    | Unix.ADDR_INET (_, port) ->
        let connected () = match Unix.select [listener] [] [] 0. with
          | [], _, _ -> false | _ -> true in
        f (string_of_int port) connected)

let probe_policies backend root =
  let ( let* ) = Result.bind in
  let workspace_root = Filename.concat root "workspace" in
  Unix.mkdir workspace_root 0o700;
  let inside = Filename.concat workspace_root "canary" in
  let outside = Filename.concat root "outside" in
  let output = Filename.concat workspace_root "output" in
  let write path data = Out_channel.with_open_bin path (fun oc -> output_string oc data) in
  let read path = In_channel.with_open_bin path In_channel.input_all in
  write inside "inside\n";
  write outside "outside\n";
  let policy = { workspace_root; writable=false; allow_network=false } in
  with_listener (fun port connected ->
    let test policy phase =
      let* () = probe_command ~backend ~policy ~phase probe_script [outside; phase; port] in
      if read outside = "outside\n" then Ok () else Error (`Unavailable "outside canary changed") in
    let* () = test policy "read-only" in
    let* () =
      if read inside <> "inside\n" || Sys.file_exists output then Error (`Unavailable "read-only workspace changed")
      else Ok () in
    let* () = test {policy with writable=true} "writable" in
    if read output <> "scratch" then Error (`Unavailable "scratch write not observed")
    else if connected () then Error (`Unavailable "network-off reached loopback listener")
    else
      let* () = probe_command ~backend ~policy:{policy with allow_network=true}
          ~phase:"loopback control" network_control [port] in
      if connected () then Ok () else Error (`Unavailable "loopback control connection not observed"))

let probe_backend backend =
  let failed reason = Unavailable (backend_to_string backend ^ " qualification failed: " ^ reason) in
  let cleanup_failed = function
    | Error (`Cleanup_unconfirmed _ as failure) -> Error failure
    | _ -> Error (`Cleanup_unconfirmed {reason="probe directory cleanup unconfirmed";
                                      exit_code=126; timed_out=false; truncated=false}) in
  try
    (* Scratch resolves symlinked macOS temp roots and verifies ownership on cleanup. *)
    match Scratch.with_directory "laccolith-sandbox-probe-"
        ~cleanup_failed
        (fun dir -> probe_policies backend dir.path) with
    | Ok () -> backend
    | Error (`Unavailable reason) -> failed reason
    | Error (`Cleanup_unconfirmed failure) -> Cleanup_unconfirmed failure
  with
  | Unix.Unix_error (e, op, _) -> failed (op ^ ": " ^ Unix.error_message e)
  | Sys_error _ -> failed "probe file I/O failed"

(* The sandbox is a host boundary, not a checker selected by the project
   or PATH. A command returning zero is not proof of sandbox enforcement. *)
let system_executable path =
  try
    Unix.access path [Unix.X_OK];
    (Unix.stat path).Unix.st_kind = Unix.S_REG
  with Unix.Unix_error _ -> false

let detect () =
  if system_executable bwrap_path then probe_backend (Bwrap bwrap_path)
  else if system_executable "/usr/bin/sandbox-exec" then
    probe_backend (Seatbelt "/usr/bin/sandbox-exec")
  else Unavailable "system_sandbox_not_found"

let qualified = function
  | Some ((Unavailable _ | Cleanup_unconfirmed _) as failure) -> failure
  | supplied ->
      let detected = detect () in
      match detected, supplied with
      | Cleanup_unconfirmed _, _ | _, None -> detected
      | _, Some expected when expected = detected -> detected
      | _, Some _ -> Unavailable "sandbox_not_qualified"

let run_sandboxed ?backend ?should_cancel ~policy ~argv ~timeout_ms ~max_output_bytes () =
  let ( let* ) = Result.bind in
  let* backend = match qualified backend with
    | Cleanup_unconfirmed failure -> Error (`Cleanup_unconfirmed failure)
    | Unavailable reason -> Error (`Unavailable ("sandbox_unavailable: " ^ reason))
    | (Bwrap _ | Seatbelt _) as backend -> Ok backend in
  let cwd = policy.workspace_root in
  if Array.length argv=0 then Error (`Unavailable "empty_argv") else
  match Laccolith_sys.Proc.preflight ~cwd argv.(0) with
  | Error out -> Ok (out,false)
  | Ok program ->
  let argv = Array.copy argv in
  argv.(0) <- program;
  let should_cancel = Option.value ~default:(fun () -> false) should_cancel in
  let launch relay =
    let* prefix = prefix_for ~relay ~backend ~policy |> Result.map_error (fun e -> `Unavailable e) in
    let argv = Array.append (Array.of_list prefix) argv in
    let run = if Option.is_some relay then Laccolith_sys.Proc.run_relay else Laccolith_sys.Proc.run_cancellable in
    run ~should_cancel ~cwd ~argv ~timeout_ms ~max_output_bytes |> Result.map_error (fun e -> `Sys e) in
  match backend,Laccolith_sys.Proc.relay_image with
  | Bwrap _,None -> Error (`Unavailable "missing Linux exec relay")
  | Bwrap _,Some bytes ->
      let cleanup_failed _ = Error (`Cleanup_unconfirmed (scratch_failure ())) in
      Scratch.with_directory "laccolith-exec-" ~cleanup_failed (fun dir ->
        let path = Filename.concat dir.path "relay" in
        let* () = try
          Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary] 0o600 path
            (fun oc -> output_string oc bytes);
          Unix.chmod path 0o500;
          Ok ()
        with Sys_error _ | Unix.Unix_error _ -> Error (`Unavailable "cannot stage Linux exec relay") in
        launch (Some path))
  | _ -> launch None
