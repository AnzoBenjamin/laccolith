module Sql = Laccolith_sys.Sqlite
module Store = Laccolith_store
let check name b = if not b then failwith name
let with_db path f =
  let db = Sql.open_db path in
  Fun.protect ~finally:(fun () -> Sql.close_db db) (fun () -> f db)
let execute db sql = Sql.exec db ~sql ~params:[||]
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
    execute db "CREATE TABLE IF NOT EXISTS example (item TEXT)";
    check "missing bind cannot execute" (expect_failure (fun () -> execute db "INSERT INTO example VALUES (?)"));
    check "extra bind cannot execute" (expect_failure (fun () ->
      ignore (Sql.query db ~sql:"SELECT 1" ~params:[|"extra"|])));
    check "statement should not stop silently at NUL"
      (try execute db "INSERT INTO example VALUES ('truncated')\000suffix"; false
       with Invalid_argument _ -> true);
    let open Sql in
    let values = [|Null; Text ""; Blob ""; Text "x\000y"; Blob "\255\000";
                   Integer Int64.max_int; Integer Int64.min_int; Real 0.25|] in
    let sql = "SELECT ?,?,?,?,?,?,?,?" in
    check "SQLite types survive storage boundary" (query_typed db ~sql ~params:values=[values]);
    check "missing typed parameter refused" (expect_failure (fun () ->
      ignore (query_typed db ~sql ~params:[|Null|])));
    execute db "CREATE TABLE sample(k INTEGER PRIMARY KEY, v BLOB)";
    exec_many db ~sql:"INSERT INTO sample VALUES(?,?)" ~rows:[|[|Integer 1L;Blob "\255"|];[|Integer 2L;Null|]|];
    check "reused statement clears its bindings" (query_typed db ~sql:"SELECT k,v FROM sample ORDER BY k" ~params:[||]
      = [[|Integer 1L;Blob "\255"|];[|Integer 2L;Null|]]);
    check "failed batch can be rolled back" (expect_failure (fun () ->
      execute db "BEGIN";
      Fun.protect ~finally:(fun () -> execute db "ROLLBACK") (fun () ->
        exec_many db ~sql:"INSERT INTO sample VALUES(?,?)" ~rows:[|[|Integer 3L;Text "ok"|];[|Integer 4L|]|])));
    check "batch error left no transaction or data" (query_typed db ~sql:"SELECT count(*) FROM sample" ~params:[||]=[[|Integer 2L|]]);
    let value = "before\000after" in
    Sql.exec db ~sql:"INSERT INTO example VALUES (?)" ~params:[|value|];
    check "failed binds have no side effects and binary length survives"
      (Sql.query db ~sql:"SELECT item FROM example" ~params:[||] = [[|value|]]))

let unsupported_wal () =
  (* The in-memory VFS accepts the statement but cannot change to WAL.
     Exercise the exact file startup check without global extension hooks. *)
  with_db ":memory:" (fun db ->
    execute db "PRAGMA journal_mode=WAL";
    check "SQLite did not retain memory journaling" (setting db "journal_mode" = "memory");
    check "silently ignored WAL request was accepted"
      (match Sql.require_wal db with
       | exception Failure msg -> msg = "SQLite setting unavailable: journal_mode"
       | () -> false))

let () =
  let dir = Filename.temp_dir "laccolith-db-" "" in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun f -> Unix.unlink (Filename.concat dir f)) (Sys.readdir dir);
    Unix.rmdir dir) @@ fun () ->
  let db_path = Filename.concat dir "journal.db" in
  unsupported_wal ();
  settings ":memory:" ["memory"];
  settings "" ["memory"; "delete"];
  settings db_path ["wal"];
  Eio_main.run @@ fun env ->
  Store.with_runtime env#domain_mgr @@ fun () ->
  with_db db_path (fun writer ->
    execute writer "PRAGMA journal_mode=DELETE";
    execute writer "BEGIN IMMEDIATE";
    Fun.protect ~finally:(fun () -> execute writer "ROLLBACK") @@ fun () ->
    check "refuse setup when a competing writer prevents WAL"
      (match Store.open_store ~db_path with
       | exception Store.Initialization_error reason -> String.length reason > 0
       | store -> Store.close_store store; false));
  let store = Store.open_store ~db_path in
  Fun.protect ~finally:(fun () -> Store.close_store store) @@ fun () ->
  Store.create_session store ~session_id:"reopened" ~workspace_root:dir;
  check "verified database can reopen after the contention ends"
    (Store.session_exists store ~session_id:"reopened" ~workspace_root:dir);
  let session_id = "reopened" in
  let refused f = match f () with exception Store.Storage_error -> true | _ -> false in
  check "same session cannot silently move to a different workspace"
    (refused (fun () -> Store.create_session store ~session_id ~workspace_root:(Filename.dirname dir)));
  check "missing session cannot acquire authority" (refused (fun () ->
    Store.append_event store ~session_id:"missing" ~kind:"attempt_admitted" ~payload:"op"));
  let rows () = Store.read_journal store ~session_id in
  Store.append_events store ~session_id ["display","Authorization: Bearer planted"; "note", "sk-Synthetic"];
  let before = rows () in
  check "ordinary display rows must compare against the redacted bytes"
    (List.map (fun (r:Store.journal_entry) -> r.payload) before = ["Authorization: Bearer [REDACTED]"; "[REDACTED]"]);
  let seq = (List.hd (List.rev before)).seq in
  check "authority rows cannot change during redaction" (refused (fun () ->
    Store.append_if_current store ~session_id ~seq ("attempt_admitted", "sk-Synthetic")) && rows () = before);
  with_db db_path (fun db ->
    let suppress table f =
      execute db ("CREATE TRIGGER suppress BEFORE INSERT ON " ^ table ^ " BEGIN SELECT RAISE(IGNORE); END");
      Fun.protect ~finally:(fun () -> execute db "DROP TRIGGER suppress") f in
    suppress "sessions" (fun () ->
      check "ignored fork must not create orphan history" (refused (fun () ->
        Store.fork_session store ~from_session_id:session_id ~new_session_id:"ignored" ~workspace_root:dir ~max_seq:None)
        && Store.read_journal store ~session_id:"ignored"=[]));
    List.iter (fun table -> suppress table (fun () ->
      check ("ignored " ^ table ^ " left an uninspectable settlement") (refused (fun () ->
        Store.append_inspection store ~session_id ~events:["fixture", "value"] ~id:"test"
          ~metadata:"test" ~content:"body" ~limits:{max_entries=2; max_bytes=16}) && rows ()=before)))
      ["inspection_cas"; "inspection_pins"]);
  with_db db_path (fun db -> check "journal restored" (setting db "journal_mode"="wal"));
  check "unavailable path refused"
    (expect_failure (fun () -> with_db (Filename.concat dir "absent/missing.db") ignore));
  print_endline "SQLite settings, ignored WAL, binds, contention and reopen passed"
