(* This suite runs in the native Windows switch, with no credentials or network. *)
open Laccolith_host
module State = Workspace_state
module Config = Config_trust
module Store = Laccolith_store
module Win = Laccolith_sys.Windows

let ( / ) = Filename.concat
let check label condition = if not condition then failwith label
let saved = function Ok value -> value | Error error -> failwith (Config.error_to_string error)
let private_path label ~is_dir path =
  match Win.check_owner path ~is_dir with
  | Ok () -> ()
  | Error error -> failwith (label ^ " (" ^ Laccolith_sys.error_to_string error ^ ")")

let unsafe label f =
  match f () with
  | exception State.Unsafe_state _ -> ()
  | _ -> failwith label

let rec cleanup path =
  if Sys.is_directory path then (
    Array.iter (fun name -> cleanup (path / name)) (Sys.readdir path);
    Unix.rmdir path)
  else Unix.unlink path

let routes root workspace_root =
  let route : Config.user_route = {
    name="local"; dialect="openai_chat_completions"; model="fixture";
    base_url="http://127.0.0.1:8080/v1"; credential_ref="none"
  } in
  let expect dir =
    let path = dir / "config.toml" in
    check "unexpected config path" (Config.default_user_config_path () = Some path);
    check "registry not empty" (saved (Config.load_routes ()) = []);
    check "route stored in wrong directory" (saved (Config.add_route route) = path);
    private_path "unprotected registry" ~is_dir:false path;
    ignore (saved (Config.rotate_reference route ~credential_ref:"env:FIXTURE_KEY"));
    check "registry reopen" (saved (Config.load_routes ()) =
      [{route with credential_ref="env:FIXTURE_KEY"}]);
    ignore (saved (Config.remove_route route.name));
    check "registry removal" (not (Sys.file_exists path))
  in
  Unix.putenv "XDG_CONFIG_HOME" "";
  expect (root / "Laccolith" / "config");
  Unix.putenv "XDG_CONFIG_HOME" (root / "xdg-config");
  expect (root / "xdg-config" / "laccolith");
  Unix.putenv "XDG_CONFIG_HOME" workspace_root;
  check "workspace should not supply a provider registry" (Result.is_error (Config.add_route route));
  check "config directory created inside workspace" (not (Sys.file_exists (workspace_root / "laccolith")))

let trust workspace_root =
  let workspace_id = State.identity workspace_root in
  check "workspace alias" (workspace_id = State.identity (workspace_root / "."));
  check "extended DOS path" (workspace_id = State.identity (Unix.realpath workspace_root));
  check "fresh IDs" (State.fresh_session "test" <> State.fresh_session "test");
  check "unexpected initial trust" (not (State.trusted ~workspace_root));
  State.trust_on_launch ~workspace_root ~workspace_id;
  check "default trust" (State.trusted ~workspace_root);
  State.revoke ~workspace_root;
  State.trust_on_launch ~workspace_root ~workspace_id;
  check "revocation overwritten" (not (State.trusted ~workspace_root));
  State.grant ~workspace_root ~digest:(State.policy_digest ~workspace_root);
  check "explicit trust" (State.trusted ~workspace_root);
  Out_channel.with_open_bin (workspace_root / "AGENTS.md")
    (fun ch -> output_string ch "policy changed\n");
  check "policy change kept old grant" (not (State.trusted ~workspace_root));
  let alias = workspace_root / "trust-alias" in
  Unix.link (State.trust_file ~workspace_root) alias;
  unsafe "hardlinked trust accepted" (fun () -> State.trusted ~workspace_root);
  Unix.unlink alias

let sessions workspace_root =
  let session_id = State.fresh_session "test" in
  let db_path = State.db_path ~workspace_root in
  let with_owner f =
    let owner = Session_owner.open_session ~workspace_root ~session_id in
    Fun.protect ~finally:(fun () -> Session_owner.close owner) (fun () -> f owner.ctx.store)
  in
  with_owner (fun store ->
    (match Session_owner.acquire ~workspace_root ~session_id with
     | exception Session_owner.Busy _ -> ()
     | fd -> Unix.close fd; failwith "same session acquired twice");
    Store.append_event store ~session_id ~kind:"fixture" ~payload:"preserved";
    private_path "unprotected database" ~is_dir:false db_path;
    let reader = Store.open_store ~db_path:(State.db_path ~workspace_root) in
    Fun.protect ~finally:(fun () -> Store.close_store reader) (fun () ->
      check "concurrent reader" (Store.session_exists reader ~workspace_root ~session_id)));
  with_owner (fun store ->
    check "reopened session missing"
      (Store.latest_session_id store ~workspace_root:(workspace_root / ".") = Some session_id);
    check "reopened journal mismatch"
      (match Store.read_journal store ~session_id with
       | [{kind="fixture";payload="preserved";_}] -> true
       | _ -> false));
  let sidecar = db_path ^ "-journal" in
  let fixture = workspace_root / "not-a-journal" in
  Out_channel.with_open_bin fixture (fun ch -> output_string ch "planted");
  Unix.link fixture sidecar;
  unsafe "hardlinked sidecar accepted" (fun () -> State.db_path ~workspace_root);
  (match Store.open_store ~db_path with
   | exception Store.Initialization_error _ -> ()
   | store -> Store.close_store store; failwith "SQLite opened with unsafe sidecar");
  check "SQLite changed planted file" (In_channel.with_open_bin fixture In_channel.input_all = "planted");
  Unix.unlink sidecar

let () =
  let original = Sys.getcwd () in
  let root = Filename.temp_dir "laccolith-test-" "" in
  Fun.protect ~finally:(fun () -> Sys.chdir original; cleanup root) @@ fun () ->
  let workspace_root = root / "work λ with spaces" in
  Unix.mkdir workspace_root 0o700;
  Sys.chdir workspace_root;
  Unix.putenv "LOCALAPPDATA" root;
  Unix.putenv "XDG_STATE_HOME" "";
  let default = State.directory ~workspace_root in
  check "default state path" (Filename.dirname default = root / "Laccolith" / "state");
  Unix.putenv "XDG_STATE_HOME" workspace_root;
  unsafe "workspace accepted as state home" (fun () -> State.directory ~workspace_root);
  Unix.putenv "XDG_STATE_HOME" (root / "xdg-state");
  let state = State.directory ~workspace_root in
  check "explicit state path" (Filename.dirname state = root / "xdg-state" / "laccolith");
  private_path "state ACL" ~is_dir:true state;
  routes root workspace_root;
  trust workspace_root;
  Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  sessions workspace_root;
  print_endline "Windows private state, trust, registry, locking and SQLite reopen passed"
