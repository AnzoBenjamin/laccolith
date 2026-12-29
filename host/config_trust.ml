type config_error =
  | Raw_secret_in_config of string
  | Untrusted_override_rejected of string
  | Parse_error of string

type user_route = {
  name : string;
  dialect : string;
  base_url : string;
  model : string;
  credential_ref : string;
}

type project_config = {
  model_alias : string option;
  mutation_mode : string option;
  verify_profile : string option;
  ignored_paths : string list;
}

let error_to_string = function
  | Raw_secret_in_config k -> Printf.sprintf "raw_secret_in_config(%s)" k
  | Untrusted_override_rejected k ->
      Printf.sprintf "untrusted_override_rejected(%s)" k
  | Parse_error msg -> Printf.sprintf "parse_error(%s)" msg

let starts_with ~prefix s =
  let plen = String.length prefix in
  String.length s >= plen && String.sub s 0 plen = prefix

let looks_like_raw_secret v = Laccolith_core.Disclosure.redact v <> v

(* This permissive key/value reader is only for untrusted project hints.
   The user registry has its own grammar below. *)
let unquote s =
  let s = String.trim s in
  let len = String.length s in
  if len >= 2 && s.[0] = '"' && s.[len - 1] = '"' then
    String.sub s 1 (len - 2)
  else if len >= 2 && s.[0] = '\'' && s.[len - 1] = '\'' then
    String.sub s 1 (len - 2)
  else s

let parse_project_lines text =
  let lines = String.split_on_char '\n' text in
  let rec loop acc = function
    | [] -> Ok (List.rev acc)
    | raw :: rest ->
        let line = String.trim raw in
        if line = "" || line.[0] = '#' || line.[0] = '[' then loop acc rest
        else
          match String.index_opt line '=' with
          | None -> Error (Parse_error "expected key = value")
          | Some idx ->
              let k = String.trim (String.sub line 0 idx) in
              let v =
                unquote
                  (String.sub line (idx + 1) (String.length line - idx - 1))
              in
              loop ((k, v) :: acc) rest
  in
  loop [] lines

let valid_reference s =
  let letter = function 'A'..'Z' | 'a'..'z' | '_' -> true | _ -> false in
  let identifier c = letter c || ('0' <= c && c <= '9') in
  s = "none"
  || (starts_with ~prefix:"env:" s && String.length s > 4 && letter s.[4]
      && String.for_all identifier (String.sub s 4 (String.length s - 4)))
  || (starts_with ~prefix:"keychain:" s && String.length s > 9)

let valid_endpoint s =
  let local =
    match String.split_on_char '/' s with
    | "http:" :: "" :: host :: _ ->
        List.exists (fun name ->
          host = name ||
          (starts_with ~prefix:(name ^ ":") host &&
           let port = String.sub host (String.length name + 1)
             (String.length host - String.length name - 1) in
           String.for_all (function '0'..'9' -> true | _ -> false) port &&
           match int_of_string_opt port with Some n -> n >= 1 && n <= 65535 | None -> false))
          ["localhost"; "127.0.0.1"; "[::1]"]
    | _ -> false
  in
  (local || (starts_with ~prefix:"https://" s && String.length s > 8 && s.[8] <> '/'))
  && String.for_all (fun c -> c > ' ' && not (String.contains "@?#\\" c)) s

let ascii_control c = c < ' ' || c = '\127'

(* The registry has no escape syntax. Check the same literal alphabet for
   records from the CLI and records read from disk. *)
let valid_literal v =
  String.is_valid_utf_8 v && String.trim v <> ""
  && not (String.exists (fun c -> ascii_control c || c = '"' || c = '\\') v)

let valid_cli_endpoint s =
  starts_with ~prefix:"cli:///" s && String.length s > 7
  && String.for_all (fun c -> c > ' ' && not (String.contains "?#\\" c)) s

let validate_route route =
  let kvs = ["name",route.name; "dialect",route.dialect; "model",route.model;
             "base_url",route.base_url; "credential_ref",route.credential_ref] in
  if List.exists (fun (_, v) -> not (valid_literal v)) kvs then
    Error (Parse_error "invalid route field")
  else if not (valid_reference route.credential_ref) then
    Error (Raw_secret_in_config "credential_ref")
  else if not (if route.dialect = "supervised_cli" then valid_cli_endpoint route.base_url
               else valid_endpoint route.base_url) then
    Error (Parse_error "expected HTTPS, loopback HTTP, or supervised cli:/// executable endpoint")
  else if route.dialect="supervised_cli" && route.credential_ref<>"none" then
    Error (Parse_error "supervised bridges manage their own authentication")
  else if not (List.mem route.dialect
  ["openai_responses"; "openai_chat_completions"; "anthropic_messages"; "google_gemini";
   "vertex_gemini"; "lmstudio_native"; "bedrock_converse"; "supervised_cli"]) then
    Error (Parse_error "unsupported provider dialect")
  else match List.find_opt (fun (_, v) -> looks_like_raw_secret v) kvs with
    | Some (k, _) -> Error (Raw_secret_in_config k)
    | None -> Ok route

let forbidden_in_project =
  [ "base_url"; "credential_ref"; "api_key"; "tls_verify"; "cli_bridge"; "proxy" ]

let parse_project_config text =
  match parse_project_lines text with
  | Error e -> Error e
  | Ok kvs -> (
      match List.find_opt (fun (_, v) -> looks_like_raw_secret v) kvs with
      | Some (k, _) -> Error (Raw_secret_in_config k)
      | None -> (
          let bad = List.find_opt (fun (k, _) -> List.mem k forbidden_in_project) kvs in
          match bad with
          | Some (k, _) -> Error (Untrusted_override_rejected k)
          | None ->
              let ignored =
                match List.assoc_opt "ignored_paths" kvs with
                | None -> []
                | Some v ->
                    String.split_on_char ',' v
                    |> List.map String.trim
                    |> List.filter (fun s -> s <> "")
              in
              Ok
                {
                  model_alias = List.assoc_opt "model_alias" kvs;
                  mutation_mode = List.assoc_opt "mutation_mode" kvs;
                  verify_profile = List.assoc_opt "verify_profile" kvs;
                  ignored_paths = ignored;
                }))

let default_user_config_path () =
  if Sys.win32 then
    Workspace_state.windows_user_dir ~xdg:"XDG_CONFIG_HOME" ~subdir:"config"
    |> Option.map (fun dir -> Filename.concat dir "config.toml")
  else
    let root =
      match Workspace_state.absolute "XDG_CONFIG_HOME" with
      | Some dir -> Some dir
      | None -> Option.map (fun home -> Filename.concat home ".config") (Workspace_state.absolute "HOME")
    in
    Option.map (fun dir -> Filename.concat dir "laccolith/config.toml") root

let config_path = function
  | Some _ as path -> path
  | None -> default_user_config_path ()

let registry_limit = 64 * 1024
let ( let* ) = Result.bind

(* Strip CR only as part of CRLF. Check controls before trimming, even in
   comments, so the only whitespace accepted within a line is SP and HT. *)
let registry_lines text =
  let rec loop acc = function
    | [] -> Ok (List.rev acc)
    | raw :: rest ->
        let line =
          if rest <> [] && String.ends_with ~suffix:"\r" raw then
            String.sub raw 0 (String.length raw - 1)
          else raw
        in
        if String.exists (fun c -> ascii_control c && c <> '\t') line then
          Error (Parse_error "control character in provider registry")
        else
          let line = String.trim line in
          if line = "" || line.[0] = '#' then loop acc rest
          else loop (line :: acc) rest
  in
  if String.is_valid_utf_8 text then loop [] (String.split_on_char '\n' text)
  else Error (Parse_error "invalid UTF-8 in provider registry")

let assignment line =
  match String.index_opt line '=' with
  | None -> None
  | Some i ->
      let key = String.trim (String.sub line 0 i) in
      let value = String.trim (String.sub line (i + 1) (String.length line - i - 1)) in
      Some (key, value)

let registry_field line =
  match assignment line with
  | Some (("tls_verify", "true") as field) -> Ok field
  | Some ("tls_verify", _) -> Error (Parse_error "expected tls_verify = true")
  | Some (key, value) ->
      let n = String.length value in
      if n >= 2 && value.[0] = '"' && value.[n - 1] = '"' then
        Ok (key, String.sub value 1 (n - 2))
      else Error (Parse_error "expected double-quoted route field")
  | None -> Error (Parse_error "expected route field assignment")

(* Match the complete field set, not a first- or last-wins lookup. *)
let finish_route routes fields =
  match List.sort compare fields with
  | ["base_url",base_url; "credential_ref",credential_ref; "dialect",dialect;
     "model",model; "name",name; "tls_verify","true"] ->
      let* route = validate_route {name; dialect; base_url; model; credential_ref} in
      if List.exists (fun r -> r.name = name) routes then
        Error (Parse_error "duplicate provider route")
      else Ok (route :: routes)
  | _ -> Error (Parse_error "incomplete, duplicate or unknown registry fields")

let parse_registry text =
  let rec loop routes fields = function
    | [] -> Result.map List.rev (finish_route routes fields)
    | "[[routes]]" :: rest ->
        let* routes = finish_route routes fields in
        loop routes [] rest
    | line :: rest ->
        let* field = registry_field line in
        loop routes (field :: fields) rest
  in
  let* lines = registry_lines text in
  match lines with
  | version :: "[[routes]]" :: rest when assignment version = Some ("registry_version", "1") ->
      loop [] [] rest
  | _ -> Error (Parse_error "expected registry_version = 1 and [[routes]]")

let with_config_dir path f =
  match Laccolith_sys.open_workspace (Filename.dirname path) with
  | Error _ -> Error (Parse_error "unable to open provider config directory")
  | Ok dir ->
      Fun.protect ~finally:(fun () -> ignore (Laccolith_sys.close_workspace dir))
        (fun () -> f dir)

let windows_result = function
  | Ok () -> Ok ()
  | Error err -> Error (Parse_error ("provider registry unavailable (" ^
                                     Laccolith_sys.error_to_string err ^ ")"))

let prepare_windows_dir ~create dir =
  try
    Workspace_state.check_windows_location ~workspace_root:(Sys.getcwd ()) dir;
    if create then windows_result (Laccolith_sys.Windows.private_dir dir)
    else windows_result (Laccolith_sys.Windows.check_owner dir ~is_dir:true)
  with Workspace_state.Unsafe_state message -> Error (Parse_error message)

let snapshot dir path =
  let* () =
    if not Sys.win32 then Ok ()
    else match Laccolith_sys.Windows.check_owner path ~is_dir:false with
      | Error Not_found -> Ok ()
      | result -> windows_result result in
  match Laccolith_sys.read_file_nofollow dir ~rel_path:(Filename.basename path)
          ~max_bytes:registry_limit with
  | Error Not_found -> Ok None
  | Error _ -> Error (Parse_error ("unable to read " ^ path))
  | Ok text -> Ok (Some text)

let routes_of_snapshot = function None -> Ok [] | Some text -> parse_registry text

let load_routes ?path () =
  Native_worker.observe ~label:"read provider registry" @@ fun () ->
  match config_path path with
  | None -> Ok []
  | Some p when not (Sys.file_exists (Filename.dirname p)) -> Ok []
  | Some p ->
      let* () =
        if Sys.win32 then prepare_windows_dir ~create:false (Filename.dirname p)
        else Ok () in
      with_config_dir p (fun dir ->
      let* text = snapshot dir p in
      routes_of_snapshot text)

let rec mkdir_p dir =
  if dir = "" || dir = "/" || dir = "." || Sys.file_exists dir then ()
  else (
    mkdir_p (Filename.dirname dir);
    try Unix.mkdir dir 0o700 with _ -> ())

(* Lock the stable parent directory, not the config inode replaced by rename.
   Use the same OS lock across processes and domains, with a bounded wait. *)
let with_registry_lock path f =
  with_config_dir path (fun dir ->
    let rec lock retries =
      match Laccolith_sys.with_workspace_lock dir ~unavailable:None
              (fun () -> Some (f dir)) with
      | Some result -> result
      | None when retries > 0 -> Unix.sleepf 0.01; lock (retries - 1)
      | None -> Error (Parse_error "provider registry busy or lock unavailable")
    in lock 200)

let render_routes routes =
  (* Validated fields are literal UTF-8, not OCaml-escaped strings. *)
  let render r =
    Printf.sprintf {|[[routes]]
name = "%s"
dialect = "%s"
base_url = "%s"
model = "%s"
credential_ref = "%s"
tls_verify = true
|}
      r.name r.dialect r.base_url r.model r.credential_ref in
  "registry_version = 1\n" ^ String.concat "\n" (List.map render routes)

let update_registry ?path transform =
  Native_worker.run ~label:"update provider registry" @@ fun () ->
  match config_path path with
  | None -> Error (Parse_error "no absolute user config directory")
  | Some path ->
      let dir = Filename.dirname path in
      let* () = if Sys.win32 then prepare_windows_dir ~create:true dir
        else (mkdir_p dir; Ok ()) in
      try with_registry_lock path (fun handle ->
        let* prior = snapshot handle path in
        let* routes = routes_of_snapshot prior in
        let* next = transform routes in
        let unchanged () =
          let* latest = snapshot handle path in
          if latest = prior then Ok () else Error (Parse_error "provider registry changed") in
        match next with
        | [] ->
            let* () = unchanged () in
            let* () = if Sys.win32 then
                windows_result (Laccolith_sys.unlink_nofollow handle ~rel_path:(Filename.basename path))
              else (Unix.unlink path; Ok ()) in
            Ok path
        | _ ->
            let text = render_routes next in
            if String.length text > registry_limit then Error (Parse_error "config too large")
            else
              let* parsed = parse_registry text in
              if parsed <> next then Error (Parse_error "route fields did not round trip")
              else if Sys.win32 then (
                let* () = unchanged () in
                let install = if Option.is_none prior then Laccolith_sys.create_atomic_nofollow
                  else Laccolith_sys.write_atomic_nofollow in
                let* () = windows_result (install handle ~rel_path:(Filename.basename path) ~data:text) in
                Ok path)
              else
              let tmp, oc = Filename.open_temp_file ~temp_dir:dir ~perms:0o600
                  ".laccolith-" ".tmp" in
              Fun.protect
                ~finally:(fun () ->
                  close_out_noerr oc;
                  try Unix.unlink tmp with Unix.Unix_error _ -> ())
                (fun () ->
                  output_string oc text;
                  flush oc;
                  Unix.fsync (Unix.descr_of_out_channel oc);
                  close_out oc;
                  let* () = unchanged () in
                  Unix.rename tmp path;
                  Ok path))
      with Unix.Unix_error _ | Stdlib.Sys_error _ -> Error (Parse_error "registry write failed")

let add_route ?path route =
  let* route = validate_route route in
  update_registry ?path (fun routes ->
    if List.exists (fun t -> t.name = route.name) routes then Error (Parse_error "route already exists")
    else Ok (routes @ [route]))

let rotate_reference ?path expected ~credential_ref =
  let* replacement = validate_route {expected with credential_ref} in
  update_registry ?path (fun routes ->
    if not (List.mem expected routes) then Error (Parse_error "route changed during credential rotation")
    else Ok (List.map (fun r -> if r = expected then replacement else r) routes))

let set_default name =
  update_registry (fun routes ->
    match List.partition (fun r -> r.name = name) routes with
    | [r], others -> Ok (r::others)
    | _ -> Error (Parse_error "unknown route"))

let remove_route ?path name =
  update_registry ?path (function
    | first :: _ :: _ when name = first.name ->
        Error (Parse_error "select another default before removing this route")
    | routes ->
        let keep = List.filter (fun r -> r.name <> name) routes in
        if routes = keep then Error (Parse_error "unknown route") else Ok keep)

let read_workspace_file ~workspace_root ~rel_path ~max_bytes =
  Native_worker.observe ~label:"read project configuration" @@ fun () ->
  match Laccolith_sys.open_workspace workspace_root with
  | Error e -> Error e
  | Ok handle ->
      Fun.protect
        ~finally:(fun () -> ignore (Laccolith_sys.close_workspace handle))
        (fun () -> Laccolith_sys.read_file_nofollow handle ~rel_path ~max_bytes)

let load_project_config_file ~workspace_root =
  match read_workspace_file ~workspace_root ~rel_path:"laccolith.toml"
          ~max_bytes:Policy_snapshot.max_bytes with
  | Error Not_found -> Ok None
  | Error e -> Error (Parse_error (Laccolith_sys.error_to_string e))
  | Ok text -> Result.map Option.some (parse_project_config text)

let applicable_instructions = Policy_snapshot.applicable

let discover_instructions ~workspace_root =
  (Workspace_state.snapshot ~workspace_root).instructions |> applicable_instructions ~paths:[]
