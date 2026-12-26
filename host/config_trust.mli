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

val parse_user_route : string -> (user_route, config_error) result

val parse_project_config :
  pinned_trusted_digests:Content_digest.t list ->
  string ->
  (project_config, config_error) result

val error_to_string : config_error -> string
