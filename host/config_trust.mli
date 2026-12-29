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

val validate_route : user_route -> (user_route, config_error) result
val parse_project_config : string -> (project_config, config_error) result

val default_user_config_path : unit -> string option

(** The named registry is a restricted line format, not general TOML. A missing
    file means no routes; an existing file must be UTF-8, at most 64 KiB, with
    LF or CRLF lines (final newline optional). Ignore blank lines and whole-line
    [#] comments. Spaces and tabs may surround lines and [=]. Inline comments,
    bare CR and other ASCII controls are not supported.

    The first statement is [registry_version = 1], followed by one or more
    [[[routes]]] sections. Each must contain exactly one assignment for
    [name], [dialect], [base_url], [model], [credential_ref] and bare
    [tls_verify = true], in any order. The five strings are nonblank,
    double-quoted literals without double quotes, backslashes or ASCII controls;
    spaces, [#] and [=] inside them are data. Route validation also applies.
    Names must be byte-distinct; the first route is the default. Reads preserve
    order and values. Writes canonicalize formatting and discard comments. *)
val load_routes : ?path:string -> unit -> (user_route list, config_error) result
val set_default : string -> (string, config_error) result

(** All registry mutations serialize on the config directory, load the latest
    snapshot under lock and reject conflicting revisions. Rotation requires
    the exact previously observed route, including its credential reference. *)
val add_route : ?path:string -> user_route -> (string, config_error) result
val rotate_reference : ?path:string -> user_route -> credential_ref:string -> (string, config_error) result
val remove_route : ?path:string -> string -> (string, config_error) result
val load_project_config_file :
  workspace_root:string ->
  (project_config option, config_error) result
val applicable_instructions : paths:string list -> (string * string) list -> (string * string) list
val discover_instructions : workspace_root:string -> (string * string) list

val error_to_string : config_error -> string
