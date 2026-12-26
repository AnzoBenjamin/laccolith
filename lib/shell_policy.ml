type unsafe_reason =
  | Empty_command
  | Invalid_control_character
  | Unclosed_quote
  | Compound_operator of string
  | Command_substitution
  | Subshell
  | Redirection of string
  | Env_assignment of string

type parsed =
  | Simple_argv of string list
  | Unsafe_shell of unsafe_reason

let unsafe_reason_to_string = function
  | Invalid_control_character -> "invalid_control_character"
  | Empty_command -> "empty_command"
  | Unclosed_quote -> "unclosed_quote"
  | Compound_operator op -> Printf.sprintf "compound_operator(%s)" op
  | Command_substitution -> "command_substitution"
  | Subshell -> "subshell"
  | Redirection op -> Printf.sprintf "redirection(%s)" op
  | Env_assignment s -> Printf.sprintf "env_assignment(%s)" s

let is_ws = function ' ' | '\t' | '\r' -> true | _ -> false

let is_env_assign tok =
  match String.index_opt tok '=' with
  | None -> false
  | Some 0 -> false
  | Some idx ->
      let name = String.sub tok 0 idx in
      let valid_char i c =
        if i = 0 then (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c = '_'
        else
          (c >= 'A' && c <= 'Z')
          || (c >= 'a' && c <= 'z')
          || (c >= '0' && c <= '9')
          || c = '_'
      in
      let ok = ref true in
      String.iteri (fun i c -> if not (valid_char i c) then ok := false) name;
      !ok

let parse cmd =
  let len = String.length cmd in
  let buf = Buffer.create 32 in
  let tokens = ref [] in
  let in_token = ref false in
  let flush () =
    if !in_token then (
      tokens := Buffer.contents buf :: !tokens;
      Buffer.clear buf;
      in_token := false)
  in
  let rec loop i =
    if i >= len then (
      flush ();
      match List.rev !tokens with
      | [] -> Unsafe_shell Empty_command
      | first :: _ as argv ->
          if is_env_assign first then Unsafe_shell (Env_assignment first)
          else Simple_argv argv)
    else
      match cmd.[i] with
      | c when is_ws c ->
          flush ();
          loop (i + 1)
      | '\n' -> Unsafe_shell (Compound_operator "\\n")
      | ';' -> Unsafe_shell (Compound_operator ";")
      | '|' ->
          if i + 1 < len && cmd.[i + 1] = '|' then
            Unsafe_shell (Compound_operator "||")
          else Unsafe_shell (Compound_operator "|")
      | '&' ->
          if i + 1 < len && cmd.[i + 1] = '&' then
            Unsafe_shell (Compound_operator "&&")
          else Unsafe_shell (Compound_operator "&")
      | '(' | ')' -> Unsafe_shell Subshell
      | '`' -> Unsafe_shell Command_substitution
      | '>' ->
          if i + 1 < len && cmd.[i + 1] = '>' then
            Unsafe_shell (Redirection ">>")
          else Unsafe_shell (Redirection ">")
      | '<' -> Unsafe_shell (Redirection "<")
      | '$' when i + 1 < len && cmd.[i + 1] = '(' ->
          Unsafe_shell Command_substitution
      | '\\' ->
          if i + 1 >= len then Unsafe_shell Unclosed_quote
          else (
            in_token := true;
            Buffer.add_char buf cmd.[i + 1];
            loop (i + 2))
      | '\'' ->
          in_token := true;
          read_single_quote (i + 1)
      | '"' ->
          in_token := true;
          read_double_quote (i + 1)
      | c ->
          in_token := true;
          Buffer.add_char buf c;
          loop (i + 1)
  and read_single_quote i =
    if i >= len then Unsafe_shell Unclosed_quote
    else if cmd.[i] = '\'' then loop (i + 1)
    else (
      Buffer.add_char buf cmd.[i];
      read_single_quote (i + 1))
  and read_double_quote i =
    if i >= len then Unsafe_shell Unclosed_quote
    else
      match cmd.[i] with
      | '"' -> loop (i + 1)
      | '`' -> Unsafe_shell Command_substitution
      | '$' when i + 1 < len && cmd.[i + 1] = '(' ->
          Unsafe_shell Command_substitution
      | '\\' when i + 1 < len ->
          Buffer.add_char buf cmd.[i + 1];
          read_double_quote (i + 2)
      | c ->
          Buffer.add_char buf c;
          read_double_quote (i + 1)
  in
  if String.exists
       (fun c -> (Char.code c < 32 && c <> '\t' && c <> '\n') || c = '\127') cmd
  then Unsafe_shell Invalid_control_character
  else loop 0

(* Repeat approvals compare the entire parsed vector. They must not turn
   a reviewed command into an argv-prefix grant, an interpreter, or a wrapper
   for arbitrary shell text. Build/test tools may run changing project code;
   the prompt explicitly calls this out. *)
let repeatable_argv command =
  match parse command with
  | Simple_argv (("echo" | "printf" | "pwd" | "ls" | "cat" | "rg" | "grep" | "wc" | "head" | "tail") :: _ as argv)
  | Simple_argv ("git" :: ("status" | "diff" | "log" | "show" | "ls-files") :: _ as argv)
  | Simple_argv ("dune" :: ("build" | "test" | "runtest") :: _ as argv)
  | Simple_argv ("cargo" :: ("build" | "test" | "check") :: _ as argv)
  | Simple_argv (("npm" | "pnpm" | "yarn") :: ("test" | "build") :: _ as argv) -> Some argv
  | Simple_argv _ | Unsafe_shell _ -> None
