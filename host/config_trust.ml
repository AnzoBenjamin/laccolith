open Laccolith_core.Types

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
  tls_verify : bool;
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

let looks_like_raw_secret v =
  starts_with ~prefix:"sk-" v
  || starts_with ~prefix:"sk-ant-" v
  || starts_with ~prefix:"AIza" v

let unquote s =
  let s = String.trim s in
  let len = String.length s in
  if len >= 2 && s.[0] = '"' && s.[len - 1] = '"' then
    String.sub s 1 (len - 2)
  else if len >= 2 && s.[0] = '\'' && s.[len - 1] = '\'' then
    String.sub s 1 (len - 2)
  else s

let parse_kv_lines text =
  let lines = String.split_on_char '\n' text in
  let rec loop acc = function
    | [] -> Ok (List.rev acc)
    | raw :: rest ->
        let line = String.trim raw in
        if line = "" || line.[0] = '#' || line.[0] = '[' then loop acc rest
        else
          match String.index_opt line '=' with
          | None -> Error (Parse_error line)
          | Some idx ->
              let k = String.trim (String.sub line 0 idx) in
              let v =
                unquote
                  (String.sub line (idx + 1) (String.length line - idx - 1))
              in
              loop ((k, v) :: acc) rest
  in
  loop [] lines

let parse_user_route text =
  match parse_kv_lines text with
  | Error e -> Error e
  | Ok kvs -> (
      match List.find_opt (fun (_, v) -> looks_like_raw_secret v) kvs with
      | Some (k, _) -> Error (Raw_secret_in_config k)
      | None ->
          let get k default =
            match List.assoc_opt k kvs with Some v -> v | None -> default
          in
          Ok
            {
              name = get "name" "default";
              dialect = get "dialect" "openai_responses";
              base_url = get "base_url" "https://api.openai.com/v1";
              model = get "model" "gpt-5";
              credential_ref = get "credential_ref" "env:OPENAI_API_KEY";
              tls_verify = get "tls_verify" "true" <> "false";
            })

let forbidden_in_untrusted_project =
  [ "base_url"; "credential_ref"; "api_key"; "tls_verify"; "cli_bridge"; "proxy" ]

let parse_project_config ~pinned_trusted_digests text =
  let digest = Content_digest.of_string text in
  let is_pinned =
    List.exists (Content_digest.equal digest) pinned_trusted_digests
  in
  match parse_kv_lines text with
  | Error e -> Error e
  | Ok kvs -> (
      match List.find_opt (fun (_, v) -> looks_like_raw_secret v) kvs with
      | Some (k, _) -> Error (Raw_secret_in_config k)
      | None -> (
          let bad =
            if is_pinned then None
            else
              List.find_opt
                (fun (k, _) -> List.mem k forbidden_in_untrusted_project)
                kvs
          in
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

let read_file_bounded ~max_bytes path =
  try
    let ic = open_in_bin path in
    Fun.protect
      ~finally:(fun () -> close_in_noerr ic)
      (fun () ->
        let len = min max_bytes (in_channel_length ic) in
        really_input_string ic len)
    |> Option.some
  with _ -> None

let default_user_config_path () =
  match Sys.getenv_opt "XDG_CONFIG_HOME" with
  | Some d when String.trim d <> "" ->
      Filename.concat (Filename.concat d "laccolith") "config.toml"
  | _ -> (
      match Sys.getenv_opt "HOME" with
      | Some h when String.trim h <> "" ->
          Filename.concat
            (Filename.concat (Filename.concat h ".config") "laccolith")
            "config.toml"
      | _ -> ".laccolith-user.toml")

let load_user_route_file ?path () =
  let p = match path with Some s -> s | None -> default_user_config_path () in
  if not (Sys.file_exists p) then Ok None
  else
    match read_file_bounded ~max_bytes:(64 * 1024) p with
    | None -> Error (Parse_error ("unable to read " ^ p))
    | Some text -> (
        match parse_user_route text with
        | Ok r -> Ok (Some r)
        | Error e -> Error e)

let rec mkdir_p dir =
  if dir = "" || dir = "/" || dir = "." || Sys.file_exists dir then ()
  else (
    mkdir_p (Filename.dirname dir);
    try Unix.mkdir dir 0o700 with _ -> ())

let save_user_route_file ?path text =
  match parse_user_route text with
  | Error e -> Error e
  | Ok _ ->
      let p =
        match path with Some s -> s | None -> default_user_config_path ()
      in
      mkdir_p (Filename.dirname p);
      let tmp = Printf.sprintf "%s.tmp.%d" p (Unix.getpid ()) in
      (try
         let oc = open_out_bin tmp in
         Fun.protect
           ~finally:(fun () -> close_out_noerr oc)
           (fun () -> output_string oc text);
         Unix.chmod tmp 0o600;
         Unix.rename tmp p;
         Ok p
       with exn ->
         if Sys.file_exists tmp then (try Unix.unlink tmp with _ -> ());
         Error (Parse_error ("write failed: " ^ Printexc.to_string exn)))

let remove_user_route_file ?path () =
  let p = match path with Some s -> s | None -> default_user_config_path () in
  if not (Sys.file_exists p) then Ok false
  else
    try
      Unix.unlink p;
      Ok true
    with exn -> Error (Printexc.to_string exn)

let load_project_config_file ~workspace_root ~pinned_trusted_digests =
  let p = Filename.concat workspace_root "laccolith.toml" in
  if not (Sys.file_exists p) then Ok None
  else
    match read_file_bounded ~max_bytes:(64 * 1024) p with
    | None -> Error (Parse_error ("unable to read " ^ p))
    | Some text -> (
        match parse_project_config ~pinned_trusted_digests text with
        | Ok cfg -> Ok (Some cfg)
        | Error e -> Error e)

let discover_instructions ~workspace_root =
  let candidates =
    [
      "AGENTS.md";
      "CLAUDE.md";
      ".laccolith/AGENTS.md";
    ]
  in
  List.filter_map
    (fun rel ->
      let full = Filename.concat workspace_root rel in
      if Sys.file_exists full then
        match read_file_bounded ~max_bytes:(32 * 1024) full with
        | Some text when String.trim text <> "" -> Some (rel, text)
        | _ -> None
      else None)
    candidates
