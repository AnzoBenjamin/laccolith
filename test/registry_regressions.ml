open Laccolith_host.Config_trust

let check label ok = if not ok then failwith label
let read path = In_channel.with_open_bin path In_channel.input_all
let write path text = Out_channel.with_open_bin path (fun ch -> output_string ch text)
let saved path = function
  | Ok actual -> check "unexpected registry path" (actual = path)
  | Error err -> failwith (error_to_string err)

let first = {
  name = "O'Brien #λ=1"; dialect = "openai_responses";
  base_url = "https://example.org/v1/a=b"; model = "  #literal = [[routes]]  ";
  credential_ref = "keychain:réf #1";
}
let second = {
  name = "local"; dialect = "openai_chat_completions";
  base_url = "http://[::1]:8080/v1"; model = "test"; credential_ref = "none";
}

let version = "registry_version = 1\n"
let section = "[[routes]]\n"
let first_block = {|[[routes]]
name = "O'Brien #λ=1"
dialect = "openai_responses"
base_url = "https://example.org/v1/a=b"
model = "  #literal = [[routes]]  "
credential_ref = "keychain:réf #1"
tls_verify = true
|}
let fields = [
  {|name = "local"|}; {|dialect = "openai_chat_completions"|};
  {|base_url = "http://[::1]:8080/v1"|}; {|model = "test"|};
  {|credential_ref = "none"|}; "tls_verify = true";
]
let lines fields = String.concat "\n" fields ^ "\n"
let second_block = section ^ lines fields

let round_trips path =
  let valid dialect base_url = Result.is_ok (validate_route {second with dialect;base_url}) in
  check "bridge executes an absolute local path" (valid "supervised_cli" "cli:///usr/bin/model");
  check "bridge cannot be HTTP" (not (valid "supervised_cli" "https://example.com"));
  check "HTTP cannot be bridge" (not (valid "openai_chat_completions" "cli:///usr/bin/model"));
  let expect routes bytes =
    check "canonical registry bytes" (read path = bytes);
    check "exact typed readback and order" (load_routes ~path () = Ok routes)
  in
  check "absent registry" (load_routes ~path () = Ok []);
  saved path (add_route ~path first);
  expect [first] (version ^ first_block);
  saved path (add_route ~path second);
  let both = version ^ first_block ^ "\n" ^ second_block in
  expect [first; second] both;
  check "duplicate typed name" (Result.is_error (add_route ~path {second with model="other"}));
  check "cannot remove active default" (Result.is_error (remove_route ~path first.name));
  expect [first; second] both;
  saved path (set_default second.name);
  expect [second; first] (version ^ second_block ^ "\n" ^ first_block);
  saved path (rotate_reference ~path first ~credential_ref:"env:KEY_1");
  check "rotation preserves other fields"
    (load_routes ~path () = Ok [second; {first with credential_ref="env:KEY_1"}]);
  saved path (remove_route ~path first.name);
  expect [second] (version ^ second_block);
  saved path (remove_route ~path second.name);
  check "empty registry means absent file" (not (Sys.file_exists path));
  let manual = String.concat "\r\n" [
    "\t # [[routes]]"; ""; "registry_version\t=1 "; " [[routes]] \t";
    "tls_verify=true"; " # tls_verify = false"; " \t";
    {| model= "  #literal = [[routes]]  " |}; {|name="O'Brien #λ=1"|};
    {|credential_ref = "keychain:réf #1"|}; {|base_url = "https://example.org/v1/a=b"|};
    "dialect\t=\t\"openai_responses\"";
  ] in
  write path manual;
  expect [first] manual;
  saved path (add_route ~path second);
  expect [first; second] both

let malformed path =
  let reject label text =
    write path text;
    check ("loaded " ^ label) (Result.is_error (load_routes ~path ()));
    check ("updated " ^ label) (Result.is_error (add_route ~path {second with name="new"}));
    check ("rewrote " ^ label) (read path = text)
  in
  let header = version ^ section in
  let valid = version ^ second_block in
  List.iter (fun (label, text) -> reject label text) [
    "empty", ""; "comment only", "  # ignored"; "flat", lines fields;
    "missing version", second_block; "missing section", version ^ lines fields;
    "missing route", version; "empty route", header; "empty middle route", header ^ second_block;
    "empty final route", valid ^ section; "duplicate version", version ^ valid;
    "wrong version", "registry_version = 2\n" ^ second_block;
    "quoted version", "registry_version = \"1\"\n" ^ second_block;
    "version comment", "registry_version = 1 # x\n" ^ second_block;
    "section comment", version ^ "[[routes]] # x\n" ^ lines fields;
    "nested table", valid ^ "[routes.options]"; "unknown field", valid ^ "extra = \"x\"";
    "duplicate name", valid ^ first_block ^ second_block;
    "bare CR", valid ^ "\r"; "form feed", "\012" ^ valid;
    "NUL in comment", valid ^ "#\000"; "invalid UTF-8 in comment", "#\255\n" ^ valid;
    "oversize read", valid ^ "#" ^ String.make (64 * 1024) 'x';
  ];
  List.iter (fun field ->
    reject ("missing " ^ field) (header ^ lines (List.filter ((<>) field) fields));
    reject ("duplicate " ^ field) (valid ^ field)) fields;
  let replace field line = header ^ lines (List.map (fun f -> if f = field then line else f) fields) in
  reject "duplicate name with different fields"
    (valid ^ first_block ^ section ^ lines ({|model = "other"|} :: List.filter ((<>) {|model = "test"|}) fields));
  reject "unsupported dialect" (replace {|dialect = "openai_chat_completions"|} {|dialect = "unknown"|});
  reject "out of range port" (replace {|base_url = "http://[::1]:8080/v1"|} {|base_url = "http://localhost:99999/v1"|});
  reject "planted credential in a label" (replace {|name = "local"|} {|name = "route ghp_planted_marker"|});
  reject "invalid credential" (replace {|credential_ref = "none"|} {|credential_ref = "env:"|});
  reject "nonlocal HTTP" (replace {|base_url = "http://[::1]:8080/v1"|} {|base_url = "http://example.org"|});
  List.iter (fun rhs -> reject ("TLS " ^ rhs) (replace "tls_verify = true" ("tls_verify = " ^ rhs)))
    ["false"; "TRUE"; "\"true\""; "'true'"; "true # x"; "true = true"];
  List.iter (fun line -> reject line (replace {|name = "local"|} line)) [
    "name"; "name ="; "name = local"; "name = 'local'"; {|"name" = "local"|};
    {|name = "local|}; {|name = local"|}; {|name = ""|}; {|name = "  "|};
    {|name = "local" # x|}; {|name = "local"#"x"|}; {|name = "local" junk|};
    {|name = "one" "two"|}; {|name = """local"""|}; {|name = "lo\"cal"|};
    {|name = "lo\ncal"|}; {|name = "\u0041"|}; "name = \"x\ny\"";
  ];
  List.iter (fun model ->
    let bad = {second with name="new"; model} in
    reject "invalid model bytes" (replace {|model = "test"|} ("model = \"" ^ model ^ "\""));
    write path valid;
    check "invalid typed field" (Result.is_error (validate_route bad));
    check "persisted invalid field" (Result.is_error (add_route ~path bad) && read path = valid))
    ["x\000y"; "x\ty"; "x\ry"; "x\ny"; "x\127y"; "x\255y"; "x\"y"; "x\\y"]

let size_limit path =
  Unix.unlink path;
  let limit = 64 * 1024 in
  let overhead = String.length (version ^ second_block) - String.length second.model in
  let full = {second with model=String.make (limit - overhead) 'x'} in
  saved path (add_route ~path full);
  let bytes = read path in
  check "64 KiB registry" (String.length bytes = limit && load_routes ~path () = Ok [full]);
  check "oversize write" (Result.is_error (add_route ~path first) && read path = bytes)

let tool_arguments () =
  let open Laccolith_core.Tool_registry in
  let decode = Laccolith_host.Tool_dispatch.decode in
  let plan tasks = decode ~name:"update_plan" ({|{"revision":"2","tasks":|} ^ tasks ^ "}") in
  let transaction edits = decode ~name:"edit_files_transaction" ({|{"edits":|} ^ edits ^ "}") in
  let task = {|{"id":"7","title":"Read","status":"completed"}|} in
  let edit = {|{"path":"a","old_text":"old","new_text":"new"}|} in
  let items n item = "[" ^ String.concat "," (List.init n (fun _ -> item)) ^ "]" in
  check "ordered task proposals with existing and new IDs"
    (plan ("[" ^ task ^ {|,{"id":"new","title":"Test","status":"in_progress"}]|}) =
      Ok (Read (Update_plan {revision=2; tasks=[
        {id=7; title="Read"; status=Completed}; {id=0; title="Test"; status=Active}]})));
  check "ordered transaction edits with decoded text"
    (match transaction ("[" ^ edit ^ {|,{"path":"b","old_text":"α","new_text":"a\nb"}]|}) with
     | Ok (Write (Edit_files_transaction [{path=a;_}; {path=b;old_text="α";new_text="a\nb"}])) ->
         Laccolith_core.Types.Rel_path.to_string a = "a" &&
         Laccolith_core.Types.Rel_path.to_string b = "b"
     | _ -> false);
  check "bounded task count" (Result.is_ok (plan (items 100 task)) && Result.is_error (plan (items 101 task)));
  check "bounded edit count" (Result.is_ok (transaction (items 16 edit)) && Result.is_error (transaction (items 17 edit)));
  List.iter (fun bad -> check ("invalid task " ^ bad) (Result.is_error (plan (items 1 bad)))) [
    {|{"id":"new","id":"1","title":"x","status":"pending"}|};
    {|{"id":"0","title":"x","status":"pending"}|};
    {|{"id":"01","title":"x","status":"pending"}|};
    {|{"id":"new","title":"x","status":"active"}|};
    {|{"id":"new","title":"x","status":null}|};
  ];
  List.iter (fun bad -> check ("invalid edit " ^ bad) (Result.is_error (transaction (items 1 bad)))) [
    {|{"path":"a","path":"b","old_text":"x","new_text":"y"}|};
    {|{"path":"../a","old_text":"x","new_text":"y"}|};
    {|{"path":"a","old_text":" \t","new_text":"y"}|};
    {|{"path":"a","old_text":"x","new_text":"\u0000"}|};
    {|{"path":"a","old_text":"x","new_text":{"a":true}}|};
  ];
  check "malformed plan arguments" (Result.is_error (plan "["));
  check "unavailable tool" (decode ~name:"not_registered" "{}" = Error "unknown tool");
  (* These bounds cover the array alone, with compact escapes. Plan title
     validation and duplicate target checks belong to the respective owners. *)
  let boundary parse limit encode =
    let escaped = {|\n\\\"\u007fλ|} in
    let overhead = String.length (encode escaped) in
    let make extra = encode (escaped ^ String.make (limit - overhead + extra) 'x') in
    check "exact compact byte limit" (Result.is_ok (parse (make 0)));
    check "one byte over compact limit" (Result.is_error (parse (make 1)))
  in
  boundary plan 65536 (fun s -> {|[{"id":"new","title":"|} ^ s ^ {|","status":"pending"}]|});
  boundary transaction (1024 * 1024)
    (fun s -> {|[{"path":"a","old_text":"x","new_text":"|} ^ s ^ {|"}]|})

let () =
  tool_arguments ();
  let root = Unix.realpath (Filename.temp_dir "laccolith-registry-" "") in
  let dir = Filename.concat root "laccolith" in
  let path = Filename.concat dir "config.toml" in
  Fun.protect ~finally:(fun () ->
    if Sys.file_exists path then Unix.unlink path;
    if Sys.file_exists dir then Unix.rmdir dir;
    Unix.rmdir root) @@ fun () ->
  Unix.putenv "XDG_CONFIG_HOME" root;
  check "isolated config path" (default_user_config_path () = Some path);
  round_trips path;
  malformed path;
  size_limit path;
  print_endline "Registry: exact round trips and malformed input refusals passed"
