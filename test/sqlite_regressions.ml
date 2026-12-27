module Sql = Laccolith_sys.Sqlite
module Store = Laccolith_store
let check name b = if not b then failwith name
let with_db path f =
  let db = Sql.open_db path in
  Fun.protect ~finally:(fun () -> Sql.close_db db) (fun () -> f db)
let exec db sql = Sql.exec db ~sql ~params:[||]
let setting db name =
  match Sql.query db ~sql:("PRAGMA " ^ name) ~params:[||] with
  | [[|s|]] -> s
  | _ -> failwith ("unavailable setting " ^ name)

let expect_failure f =
  match f () with
  | exception Failure _ -> true
  | _ -> false

let settings path modes =
  with_db path (fun db ->
    check "journal mode" (List.mem (setting db "journal_mode") modes);
    List.iter (fun (k,v) -> check k (setting db k = v))
      ["foreign_keys","1"; "secure_delete","1"; "synchronous","2"; "busy_timeout","5000"];
    exec db "CREATE TABLE IF NOT EXISTS example (item TEXT)";
    check "missing bind cannot execute" (expect_failure (fun () -> exec db "INSERT INTO example VALUES (?)"));
    check "extra bind cannot execute" (expect_failure (fun () ->
      ignore (Sql.query db ~sql:"SELECT 1" ~params:[|"extra"|])));
    check "statement should not stop silently at NUL"
      (try exec db "INSERT INTO example VALUES ('truncated')\000suffix"; false
       with Invalid_argument _ -> true);
    let value = "before\000after" in
    Sql.exec db ~sql:"INSERT INTO example VALUES (?)" ~params:[|value|];
    check "failed binds have no side effects and binary length survives"
      (Sql.query db ~sql:"SELECT item FROM example" ~params:[||] = [[|value|]]))

external ignore_wal : bool -> bool = "test_sqlite_ignore_wal"

let unsupported_wal path =
  check "could not plant ignored journal setting" (ignore_wal true);
  Fun.protect ~finally:(fun () -> check "could not remove authorizer" (ignore_wal false))
    (fun () ->
      check "silently ignored file WAL request was accepted"
        (match with_db path ignore with
         | exception Failure msg -> msg = "SQLite setting unavailable: journal_mode"
         | () -> false));
  settings path ["wal"]

let () =
  let dir = Filename.temp_dir "laccolith-db-" "" in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun f -> Unix.unlink (Filename.concat dir f)) (Sys.readdir dir);
    Unix.rmdir dir) @@ fun () ->
  let db_path = Filename.concat dir "journal.db" in
  unsupported_wal (Filename.concat dir "unsupported.db");
  settings ":memory:" ["memory"];
  settings "" ["memory"; "delete"];
  settings db_path ["wal"];
  Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  with_db db_path (fun writer ->
    exec writer "PRAGMA journal_mode=DELETE";
    exec writer "BEGIN IMMEDIATE";
    Fun.protect ~finally:(fun () -> exec writer "ROLLBACK") @@ fun () ->
    check "refuse setup when a competing writer prevents WAL"
      (match Store.open_store ~db_path with
       | exception Store.Initialization_error reason -> String.length reason > 0
       | store -> Store.close_store store; false));
  let store = Store.open_store ~db_path in
  Fun.protect ~finally:(fun () -> Store.close_store store) @@ fun () ->
  Store.create_session store ~session_id:"reopened" ~workspace_root:dir;
  check "verified database can reopen after the contention ends"
    (Store.session_exists store ~session_id:"reopened" ~workspace_root:dir);
  with_db db_path (fun db -> check "journal restored" (setting db "journal_mode"="wal"));
  check "unavailable path refused"
    (expect_failure (fun () -> with_db (Filename.concat dir "absent/missing.db") ignore));
  print_endline "SQLite settings, ignored WAL, binds, contention and reopen passed"
