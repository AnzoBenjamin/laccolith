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

let runtime_identity = function
  | None -> `Assoc ["status",`String "not_required"]
  | Some (Ok files) -> `Assoc ["status", `String "captured"; "files", Runtime.json files]
  | Some (Error reason) -> `Assoc ["status", `String "unavailable"; "reason", `String reason]

let binding ~receipt_id ~name ~level =
  let purpose,obligation = match level,Dune_profile.find name with
    | Evidence.Validated,Some profile -> profile.purpose,profile.target
    | _ -> Command_observation,"command" in
  Evidence.{claim=Id.claim (Id.to_string receipt_id);purpose;covered=[obligation]}

let with_witness replay witness =
  match Json.from_string replay with
  | `Assoc fields -> Json.to_string (`Assoc (fields @ ["actions",witness]))
  | _ -> invalid_arg "invalid scope"

let capture ~runtime ~selected ~cwd ~name ~engine ~level ~timeout_ms ~argv ~declared ~backend ~inputs =
  let checked = level = Evidence.Validated in
  let checker = Laccolith_sys.Proc.executable argv.(0) in
  let actual_argv, environment, target, source, boundary =
    if checked then
      let profile = Option.get (Dune_profile.find name) in
      Dune_profile.command profile, Sandbox.dune_environment, `String profile.target, "/src", "read-only-image-and-source/private-scratch"
    else
      checker :: List.tl (Array.to_list argv), clean_environment (), `Null, "{stage}",
      (if backend = None then "writable-observation" else "sandboxed-observation") in
  let prefix, helpers = match backend with
    | Some (Sandbox.Bwrap bin) when checked ->
        Sandbox.dune_prefix ~bin ~source:"{stage}" ~image:"{runtime}" ~scratch:"{scratch}", [bin]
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
    "schema", `String "laccolith.check-scope.v4";
    "profile", `String name; "engine", `String engine;
    "level", `String (Evidence.level_to_string level);
    "requested_argv", strings (Array.to_list argv); "argv", strings actual_argv;
    "executable", tool ~cwd checker; "runtime_dependencies", `List (List.map (tool ~cwd) helpers);
    "runtime_identity", runtime_identity runtime;
    "environment", strings environment; "cwd", `String source;
    "boundary", `String boundary; "sandbox", (match backend with
      | None -> `Null | Some b -> `String (Sandbox.backend_to_string b));
    "sandbox_prefix", strings prefix;
    "observation_relay", (match backend,Laccolith_sys.Proc.relay_image with
      | Some (Sandbox.Bwrap _),Some bytes when not checked -> `String (hash bytes)
      | _ -> `Null);
    "timeout_ms", `Int timeout_ms; "output_limit", `Int output_limit;
    "implementation_paths", strings declared;
    "case_selection", `Assoc ["target",target; "actions",selected;
      "coverage",`String (if checked && name="test" then "Dune action processes" else "target only")];
    "dependency_scope", `String (if checked then "captured runtime image" else "command observation only");
    "excluded", strings Laccolith_index.default_ignored_dirs;
    "discovery", `String "strict-no-follow; protected or nonregular inputs block admission";
    "max_files", `Int Manifest.max_files; "max_file_bytes", `Int Manifest.max_file_bytes;
    "max_total_bytes", `Int Manifest.max_total_bytes;
    "scanned", `Bool (Option.is_some inputs); "skipped_inputs", `Int skipped
  ] in
  let json = encode ~metadata ~declared ~argv in
  let replay = json ~comparison:false files in
  let scope = hash (json ~comparison:true files) in
  scope, replay, actual_argv

let runtime_valid metadata =
  let open Json.Util in
  let runtime = member "runtime_identity" metadata in
  let files = member "files" runtime |> to_list in
  let targets = Hashtbl.create 256 in
  let valid_identity ~executable file =
    let identity = member "identity" file in
    let mode = member "mode" identity |> to_int in
    mode>=0 && mode<=0o7777 && (not executable || mode land 0o111 <> 0) &&
    Result.is_ok (Content_digest.of_hex (member "blake2b_256" identity |> to_string)) in
  let index file =
    let target = member "target" file |> to_string in
    let valid_path = match String.split_on_char '/' target with
      | ""::(_::_ as parts) -> List.for_all (fun s -> s<>"" && s<>"." && s<>".." && not (String.contains s '\000')) parts
      | _ -> false in
    if not valid_path || Hashtbl.mem targets target || member "staged" file <> `Bool true ||
       not (valid_identity ~executable:false file) then false
    else (Hashtbl.add targets target file; true) in
  let dependencies file =
    member "dependencies" file |> to_list |> List.for_all (fun dep -> Hashtbl.mem targets (to_string dep)) in
  let executable name = Option.fold ~none:false ~some:(valid_identity ~executable:true)
    (Hashtbl.find_opt targets name) in
  let bin = "/usr/bin/bwrap" in
  let wrapper = match member "runtime_dependencies" metadata with
    | `List [file] -> member "path" file = `String bin && valid_identity ~executable:true file
    | _ -> false in
  member "status" runtime=`String "captured" && List.length files<=Runtime.max_files &&
  List.for_all index files && List.for_all dependencies files &&
  executable "/tools/ocamlc" && executable "/tools/dune" && executable "/tools/laccolith-exec" &&
  Hashtbl.mem targets "/usr/lib/ocaml/stdlib.cmi" &&
  member "identity" (Hashtbl.find targets "/tools/dune") = member "identity" (member "executable" metadata) &&
  wrapper && member "sandbox" metadata=`String (Sandbox.backend_to_string (Sandbox.Bwrap bin)) &&
  member "sandbox_prefix" metadata=strings (Sandbox.dune_prefix ~bin ~source:"{stage}" ~image:"{runtime}" ~scratch:"{scratch}") &&
  member "environment" metadata = strings Sandbox.dune_environment

let profile_valid name metadata =
  let open Json.Util in
  match Dune_profile.find name with
  | None -> false
  | Some p ->
      let selection = member "case_selection" metadata in
      member "engine" metadata=`String "dune" && member "cwd" metadata=`String "/src" &&
      member "requested_argv" metadata=strings (Dune_profile.request p) &&
      member "argv" metadata=strings (Dune_profile.command p) &&
      member "target" selection=`String p.target &&
      member "timeout_ms" metadata=`Int Dune_profile.timeout_ms &&
      member "output_limit" metadata=`Int output_limit &&
      member "boundary" metadata=`String "read-only-image-and-source/private-scratch"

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
    let name = member "profile" metadata |> to_string in
    let expected = binding ~receipt_id:receipt.id ~name ~level:receipt.level in
    let witness = member "actions" data in
    let selected = member "case_selection" metadata |> member "actions" in
    let coverage = if expected.purpose=Test then Dune_cases.coverage ~selected witness else Evidence.Not_applicable in
    receipt.binding=Some expected && receipt.coverage=coverage &&
    (receipt.level=Observed || (receipt.level=Validated && profile_valid name metadata &&
      (not (List.mem receipt.verdict [Passed;Failed]) || runtime_valid metadata))) &&
    member "schema" metadata = `String "laccolith.check-scope.v4"
    && member "scanned" metadata = `Bool true
    && (receipt.verdict <> Passed || member "identity" (member "executable" metadata) <> `Null)
    && member "engine" metadata = `String receipt.engine
    && member "level" metadata = `String (Evidence.level_to_string receipt.level)
    && skipped = receipt.skipped_inputs
    && Content_digest.equal (Manifest.digest ~skipped files) receipt.postimage_digest
    && with_witness (json ~comparison:false files) witness = replay
    && hash (json ~comparison:true files) = receipt.scope
  with Exit | Yojson.Json_error _ | Type_error _ -> false
