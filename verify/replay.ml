(* Retain the data from which scope was computed. The comparison projection
   masks only eligible implementation bytes; the full manifest still has to
   reproduce the receipt's postimage independently. *)
open Laccolith_core
open Laccolith_core.Types
module Json = Yojson.Basic

let output_limit = 1024 * 1024
let strings xs = `List (List.map (fun x -> `String x) xs)
let hash bytes = Content_digest.(to_hex (of_string bytes))

let clean_environment () = Array.to_list (Laccolith_sys.Proc.environment ())

let tool ~cwd path =
  let file = if Filename.is_relative path then Filename.concat cwd path else path in
  let info =
    try
      let st = Unix.stat file in
      if st.st_kind <> Unix.S_REG || st.st_size > 128 * 1024 * 1024 then `Null
      else `Assoc ["mode", `Int st.st_perm;
                   "blake2b_256", `String (Digest.BLAKE256.file file |> Digest.BLAKE256.to_hex)]
    with Sys_error _ | Unix.Unix_error _ -> `Null in
  `Assoc ["path", `String path; "identity", info]

let file_json ~declared ~argv ~comparison (file : Manifest.file) =
  let role = Manifest.role ~declared ~argv file in
  let digest = if comparison && role = "implementation" then `Null else `String file.hash in
  `Assoc ["path", `String file.path; "mode", `Int file.mode; "role", `String role;
          "blake2b_256", digest]

let encode ~metadata ~declared ~argv ~comparison files =
  let manifest = List.map (file_json ~declared ~argv ~comparison) files in
  Json.to_string (`Assoc ["scope_inputs", metadata; "manifest", `List manifest])

let runtime_identity ~checker =
  let macos = Sys.file_exists "/System/Library/CoreServices/SystemVersion.plist" in
  match Runtime.capture ~macos ~checker
          ~launcher:(Laccolith_sys.Proc.executable "ocamlc") with
  | Ok files -> `Assoc ["status", `String "captured"; "files", Runtime.json files]
  | Error reason -> `Assoc ["status", `String "unavailable"; "reason", `String reason]

let capture ~cwd ~name ~engine ~level ~timeout_ms ~argv ~declared ~backend ~inputs =
  let checked = level = Evidence.Validated in
  let checker = Laccolith_sys.Proc.executable argv.(0) in
  let actual_argv, environment, target, source, boundary =
    if checked then
      let target = if name = "test" then "@runtest" else argv.(2) in
      let command = "/tools/dune" :: List.tl (Array.to_list argv) @
                    ["--root"; "."; "--build-dir"; "/scratch/build"] in
      command, Sandbox.dune_environment, `String target, "/src", "read-only-source/private-tmpfs"
    else
      checker :: List.tl (Array.to_list argv), clean_environment (), `Null, "{stage}",
      (if backend = None then "writable-observation" else "sandboxed-observation") in
  let prefix, helpers = match backend with
    | Some (Sandbox.Bwrap bin) when checked ->
        Sandbox.dune_prefix ~bin ~source:"{stage}" ~checker,
        [bin; "/bin/sh"; "/usr/bin/ocamlc"; "/usr/bin/ocamlopt"; "/usr/bin/ocamlrun";
         "/usr/bin/cc"; "/etc/ld.so.cache"]
    | Some ((Sandbox.Bwrap bin | Sandbox.Seatbelt bin) as backend) ->
        let policy : Sandbox.policy =
          {workspace_root="{stage}"; writable=true; allow_network=false} in
        let prefix = Sandbox.observation_prefix ~backend ~policy |> Result.get_ok in
        prefix, [bin]
    | Some (Sandbox.Unavailable _ | Sandbox.Cleanup_unconfirmed _) | None -> [], [] in
  let declared = List.sort_uniq String.compare declared in
  let files, skipped = match inputs with
    | None -> [], 0
    | Some (manifest : Manifest.t) -> manifest.files, manifest.skipped in
  let metadata = `Assoc [
    "schema", `String "laccolith.check-scope.v3";
    "profile", `String name; "engine", `String engine;
    "level", `String (Evidence.level_to_string level);
    "requested_argv", strings (Array.to_list argv); "argv", strings actual_argv;
    "executable", tool ~cwd checker; "runtime_dependencies", `List (List.map (tool ~cwd) helpers);
    "runtime_identity", runtime_identity ~checker;
    "environment", strings environment; "cwd", `String source;
    "boundary", `String boundary; "sandbox", (match backend with
      | None -> `Null | Some b -> `String (Sandbox.backend_to_string b));
    "sandbox_prefix", strings prefix;
    "timeout_ms", `Int timeout_ms; "output_limit", `Int output_limit;
    "implementation_paths", strings declared;
    "case_selection", `Assoc ["target", target;
      "coverage", `String (if checked then "Dune target only; no individual case counts"
                           else "command observation only")];
    "dependency_scope", `String "all admitted files and listed tool identities; not transitive host libraries";
    "excluded", strings Laccolith_index.default_ignored_dirs;
    "discovery", `String "strict-no-follow; protected or nonregular inputs block admission";
    "max_files", `Int Manifest.max_files; "max_file_bytes", `Int Manifest.max_file_bytes;
    "max_total_bytes", `Int Manifest.max_total_bytes;
    "scanned", `Bool (Option.is_some inputs); "skipped_inputs", `Int skipped
  ] in
  let json = encode ~metadata ~declared ~argv in
  let replay = json ~comparison:false files in
  let scope = hash (json ~comparison:true files) in
  scope, replay, checker, actual_argv

let matches (receipt : Evidence.receipt) replay =
  let open Json.Util in
  try
    let data = Json.from_string replay in
    let metadata = member "scope_inputs" data in
    let list field = member field metadata |> to_list |> List.map to_string in
    let declared = list "implementation_paths" and argv = Array.of_list (list "requested_argv") in
    let skipped = member "skipped_inputs" metadata |> to_int in
    let files = member "manifest" data |> to_list |> List.map (fun f ->
      { Manifest.path=member "path" f |> to_string; mode=member "mode" f |> to_int;
        hash=member "blake2b_256" f |> to_string }) in
    let json = encode ~metadata ~declared ~argv in
    member "schema" metadata = `String "laccolith.check-scope.v3"
    && member "scanned" metadata = `Bool true
    && (receipt.verdict <> Passed || member "identity" (member "executable" metadata) <> `Null)
    && member "engine" metadata = `String receipt.engine
    && member "level" metadata = `String (Evidence.level_to_string receipt.level)
    && skipped = receipt.skipped_inputs
    && Content_digest.equal (Manifest.digest ~skipped files) receipt.postimage_digest
    && json ~comparison:false files = replay
    && hash (json ~comparison:true files) = receipt.scope
  with Yojson.Json_error _ | Type_error _ -> false
