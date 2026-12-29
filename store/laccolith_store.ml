open Laccolith_core.Types

exception Initialization_error of string
exception Storage_error

type journal_entry = {
  seq : int;
  session_id : string;
  kind : string;
  payload : string;
  created_at : string;
}

type edit_receipt = {
  id : string;
  session_id : string;
  rel_path : string;
  preimage_digest : Content_digest.t;
  postimage_digest : Content_digest.t;
  created_at : string;
}

type session_summary = {
  session_id : string;
  workspace_root : string;
  created_at : string;
}

let redact_secrets = Laccolith_core.Disclosure.redact

module Sql = Laccolith_sys.Sqlite
module Promise = Eio.Promise

type req = Job of (Sql.db -> unit) | Shutdown

type t = {
  queue : req Eio.Stream.t;
  domain : unit Promise.or_exn;
  mutable closed : bool;
}

type runtime = {
  spawn : (unit -> unit) -> unit Promise.or_exn;
  mutable stores : t list;
}

let runtime : runtime Eio.Fiber.key = Eio.Fiber.create_key ()

let now_iso () =
  let tm = Unix.gmtime (Unix.time ()) in
  Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ" (tm.tm_year + 1900)
    (tm.tm_mon + 1) tm.tm_mday tm.tm_hour tm.tm_min tm.tm_sec

let init_schema db =
  let ddls =
    [
      {|CREATE TABLE IF NOT EXISTS schema_migrations (
          version INTEGER PRIMARY KEY,
          applied_at TEXT NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS sessions (
          id TEXT PRIMARY KEY,
          workspace_root TEXT NOT NULL,
          created_at TEXT NOT NULL,
          status TEXT NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS journal_events (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT NOT NULL,
          kind TEXT NOT NULL,
          payload TEXT NOT NULL,
          created_at TEXT NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS cas_artifacts (
          digest TEXT PRIMARY KEY,
          content TEXT NOT NULL,
          byte_len INTEGER NOT NULL,
          created_at TEXT NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS inspection_cas (
          digest TEXT PRIMARY KEY, content TEXT NOT NULL, byte_len INTEGER NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS inspection_pins (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          id TEXT NOT NULL UNIQUE, digest TEXT NOT NULL REFERENCES inspection_cas(digest)
        )|};
      {|CREATE INDEX IF NOT EXISTS inspection_by_digest ON inspection_pins(digest)|};
      {|CREATE TABLE IF NOT EXISTS edit_receipts (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          rel_path TEXT NOT NULL,
          preimage_digest TEXT NOT NULL,
          postimage_digest TEXT NOT NULL,
          created_at TEXT NOT NULL
        )|};
      {|CREATE TABLE IF NOT EXISTS recovery_preimages (
          session_id TEXT NOT NULL REFERENCES sessions(id),
          receipt_id TEXT NOT NULL,
          rel_path TEXT NOT NULL,
          digest TEXT NOT NULL,
          byte_len INTEGER NOT NULL,
          content BLOB NOT NULL,
          PRIMARY KEY (session_id, receipt_id)
        )|};
      {|CREATE TABLE IF NOT EXISTS undo_settlements (
          receipt_id TEXT PRIMARY KEY NOT NULL REFERENCES edit_receipts(id),
          seq INTEGER NOT NULL UNIQUE REFERENCES journal_events(seq)
        )|};
      {|CREATE INDEX IF NOT EXISTS journal_by_session ON journal_events (session_id)|};
      {|CREATE INDEX IF NOT EXISTS edits_by_session ON edit_receipts (session_id)|};
      {|CREATE INDEX IF NOT EXISTS journal_by_session_kind
          ON journal_events (session_id,kind)|};
      {|CREATE INDEX IF NOT EXISTS edits_by_session_path
          ON edit_receipts (session_id,rel_path)|};
    ]
  in
  List.iter (fun sql -> Sql.exec db ~sql ~params:[||]) ddls;
  Laccolith_sys.Sqlite.exec db
    ~sql:
      "INSERT OR IGNORE INTO schema_migrations (version, applied_at) VALUES (?, ?)"
    ~params:[| "1"; now_iso () |]

(* Reuse only contiguous statements within this transaction. Never reorder
   journal rows or retain a prepared statement across owner requests. *)
let execute db statements =
  let rec group sql acc = function
    | (next, params) :: rest when next = sql -> group sql (params :: acc) rest
    | rest ->
        let rows = List.rev_map (Array.map (fun s -> Sql.Text s)) acc |> Array.of_list in
        Sql.exec_many db ~sql ~rows;
        run rest
  and run = function
    | [] -> ()
    | (sql,params) :: rest -> group sql [params] rest in
  run statements

let length_value data = Sql.Integer (Int64.of_int (String.length data))

let transaction db f =
  let exec sql = Sql.exec db ~sql ~params:[||] in
  exec "BEGIN IMMEDIATE";
  try
    f ();
    exec "COMMIT"
  with exn ->
    (try exec "ROLLBACK" with _ -> ());
    raise exn

let close_store store =
  if not store.closed then (
    store.closed <- true;
    Eio.Cancel.protect (fun () ->
      Eio.Stream.add store.queue Shutdown;
      Promise.await_exn store.domain))

let with_runtime mgr f =
  Eio.Switch.run (fun sw ->
    (* Close with an ordered Shutdown after all accepted work, including
       settlements from a cancelled owner's final native operation. *)
    let spawn worker = Eio.Fiber.fork_promise ~sw (fun () ->
      Eio.Cancel.protect (fun () -> Eio.Domain_manager.run mgr worker)) in
    let rt = {spawn; stores = []} in
    Eio.Fiber.with_binding runtime rt (fun () ->
      Fun.protect ~finally:(fun () -> List.iter close_store rt.stores) f))

(* On Windows the database and SQLite's auxiliary files inherit the directory
   DACL. Check any existing files before SQLite can recover a pending journal,
   then check the files SQLite created before handing the store to the host. *)
let check_windows_database ~created path =
  let check path ~is_dir ~optional =
    match Laccolith_sys.Windows.check_owner path ~is_dir with
    | Ok () -> ()
    | Error Not_found when optional -> ()
    | Error _ -> failwith "unsafe host database or sidecar"
  in
  check (Filename.dirname path) ~is_dir:true ~optional:false;
  check path ~is_dir:false ~optional:(not created);
  List.iter (fun suffix -> check (path ^ suffix) ~is_dir:false ~optional:true)
    ["-wal"; "-shm"; "-journal"]

let file_database path = path <> ":memory:" && path <> ""

let open_database path =
  if file_database path then (
    if Sys.win32 then check_windows_database ~created:false path
    else
    match Unix.openfile path [O_CREAT; O_EXCL; O_WRONLY; O_CLOEXEC] 0o600 with
    | fd -> Unix.close fd
    | exception Unix.Unix_error (Unix.EEXIST, _, _) ->
        let file = Unix.lstat path in
        let dir = Unix.stat (Filename.dirname path) in
        if file.st_kind <> Unix.S_REG || file.st_uid <> Unix.geteuid () || file.st_nlink <> 1
           || (file.st_perm land 0o077 <> 0 && (dir.st_uid <> Unix.geteuid () || dir.st_perm land 0o077 <> 0))
        then failwith "unsafe host database");
  Sql.open_db path

let open_store ~db_path =
  let rt = match Eio.Fiber.get runtime with
    | Some rt -> rt
    | None -> invalid_arg "open_store outside Laccolith_store.with_runtime" in
  let queue = Eio.Stream.create 128 in
  let ready, signal = Promise.create () in
  let domain = rt.spawn (fun () ->
    try
      let db = open_database db_path in
      Fun.protect ~finally:(fun () -> Sql.close_db db) (fun () ->
        init_schema db;
        if Sys.win32 && file_database db_path then check_windows_database ~created:true db_path;
        Promise.resolve_ok signal ();
        let rec loop () = match Eio.Stream.take queue with
          | Job handle -> handle db; loop ()
          | Shutdown -> ()
        in loop ())
    with exn ->
      if not (Promise.is_resolved ready) then Promise.resolve_error signal exn
      else raise exn)
  in
  (try Eio.Cancel.protect (fun () -> Promise.await_exn ready) with
   | Failure message -> raise (Initialization_error message)
   | Unix.Unix_error (err,op,_) ->
       raise (Initialization_error (op ^ " " ^ Unix.error_message err)));
  let store = {queue; domain; closed=false} in
  rt.stores <- store :: List.filter (fun t -> not t.closed) rt.stores;
  store

let submit store f =
  if store.closed then raise Storage_error;
  (* Once offered to the writer, the caller must learn the result before
     giving up a workspace lock. No background commit after cancellation. *)
  Eio.Cancel.protect @@ fun () ->
  let result, reply = Promise.create () in
  Eio.Stream.add store.queue (Job (fun db ->
    match f db with
    | value -> Promise.resolve_ok reply value
    (* SQLite diagnostics can contain arbitrary trigger text. Keep driver
       failures separate from host exceptions and out of public output. *)
    | exception Failure _ -> Promise.resolve_error reply Storage_error
    | exception exn -> Promise.resolve_error reply exn));
  Promise.await_exn result

let send_query store ~sql ~params = submit store (fun db -> Sql.query db ~sql ~params)

(* GetFinalPathNameByHandle, used by Unix.realpath on Windows, resolves case
   and short-name aliases. Keep the displayed path in ordinary DOS notation. *)
let session_root path =
  if not Sys.win32 then path
  else
    let full = Unix.realpath path in
    if String.starts_with ~prefix:"\\\\?\\" full then String.sub full 4 (String.length full - 4)
    else full

let ensure_session db ~resume ~session_id ~root =
  let lookup () = Sql.query_typed db ~sql:"SELECT workspace_root FROM sessions WHERE id=?"
      ~params:[|Sql.Text session_id|] in
  match lookup () with
  | [[|Sql.Text existing|]] when resume && existing=root -> ()
  | [] ->
      Sql.exec db ~sql:"INSERT INTO sessions (id,workspace_root,created_at,status) VALUES (?,?,?,?)"
        ~params:[|session_id;root;now_iso ();"recorded"|];
      if lookup () <> [[|Sql.Text root|]] then raise Storage_error
  | _ -> raise Storage_error

let create_session store ~session_id ~workspace_root =
  let root = session_root workspace_root in
  submit store (fun db -> transaction db (fun () -> ensure_session db ~resume:true ~session_id ~root))

let list_sessions store =
  let rows =
    send_query store
      ~sql:
        "SELECT id, workspace_root, created_at FROM sessions ORDER BY rowid DESC LIMIT 30"
      ~params:[||]
  in
  List.filter_map
    (fun r ->
      if Array.length r >= 3 then
        Some
          {
            session_id = r.(0);
            workspace_root = r.(1);
            created_at = r.(2);
          }
      else None)
    rows

let latest_session_id store ~workspace_root =
  let rows =
    send_query store
      ~sql:
        "SELECT id FROM sessions WHERE workspace_root = ? AND id NOT LIKE 'verify-%' ORDER BY rowid DESC LIMIT 1"
      ~params:[| session_root workspace_root |]
  in
  match rows with
  | [ r ] when Array.length r >= 1 -> Some r.(0)
  | _ -> None

let journal_row ?(projected=false) session_id (kind, payload) =
  if kind = "edit_undone.v1" && not projected then invalid_arg "use settle_undo";
  ("INSERT INTO journal_events (session_id, kind, payload, created_at) VALUES (?, ?, ?, ?)",
   [| session_id; kind; redact_secrets payload; now_iso () |])

(* A successful sqlite3_step can correspond to an ignored insert. Check
   the exact suffix in the same writer transaction, before the host dispatches
   or releases any recovery material. *)
let journal_tail db session_id =
  match Sql.query_typed db ~sql:{|SELECT coalesce((SELECT max(seq) FROM journal_events WHERE session_id=s.id),0)
                                 FROM sessions AS s WHERE s.id=?|}
          ~params:[|Sql.Text session_id|] with
  | [[|Sql.Integer seq|]] -> seq
  | _ -> failwith "unavailable journal tail"

let checked_append ?(projected=false) ?(exact=true) db ~session_id ~after events =
  let rows = List.map (journal_row ~projected session_id) events in
  execute db rows;
  let actual = Sql.query_typed db ~sql:
      "SELECT kind,payload FROM journal_events JOIN sessions ON sessions.id=session_id WHERE session_id=? AND seq>? ORDER BY seq"
      ~params:Sql.[|Text session_id; Integer after|] in
  let expected = List.map2 (fun (kind,payload) (_,params) ->
    [|Sql.Text kind;Sql.Text (if exact then payload else params.(2))|]) events rows in
  if expected<>actual then failwith "journal write not confirmed"

let append_events store ~session_id events =
  submit store (fun db -> transaction db (fun () ->
    checked_append ~exact:false db ~session_id ~after:(journal_tail db session_id) events))

let append_event store ~session_id ~kind ~payload =
  append_events store ~session_id [kind, payload]

let append_if_current store ~session_id ~seq event =
  submit store (fun db -> transaction db (fun () ->
    let after = journal_tail db session_id in
    if after<>Int64.of_int seq then failwith "session changed during admission";
    checked_append db ~session_id ~after [event]))

let session_exists store ~workspace_root ~session_id =
  send_query store ~sql:"SELECT 1 FROM sessions WHERE id=? AND workspace_root=?"
    ~params:[|session_id; session_root workspace_root|] <> []

let select_journal =
  "SELECT seq,session_id,kind,payload,created_at FROM journal_events WHERE session_id = ? "

let journal_rows store clause params =
  let rows = send_query store ~sql:(select_journal ^ clause) ~params in
  List.filter_map
    (fun r ->
      if Array.length r >= 5 then
        Some
          {
            seq = int_of_string r.(0);
            session_id = r.(1);
            kind = r.(2);
            payload = r.(3);
            created_at = r.(4);
          }
      else None)
    rows

let read_journal store ~session_id =
  journal_rows store "ORDER BY seq ASC" [|session_id|]

let read_journal_after store ~session_id ~seq =
  journal_rows store "AND seq > ? ORDER BY seq ASC" [|session_id; string_of_int seq|]

let recent_journal store ~session_id ~limit =
  journal_rows store "ORDER BY seq DESC LIMIT ?" [|session_id; string_of_int (max 0 limit)|]
  |> List.rev

let recent_activity store ~session_id ~kinds ~limit =
  match kinds with
  | [] -> []
  | _ ->
      let placeholders = String.concat "," (List.map (fun _ -> "?") kinds) in
      journal_rows store ("AND kind IN (" ^ placeholders ^ ") ORDER BY seq DESC LIMIT ?")
        (Array.of_list (session_id :: kinds @ [string_of_int (max 0 limit)]))

let fork_session store ~from_session_id ~new_session_id ~workspace_root
    ~max_seq =
  let entries = read_journal store ~session_id:from_session_id in
  let kept = List.filter (fun e -> match max_seq with
    | None -> true | Some limit -> e.seq <= limit) entries in
  let root = session_root workspace_root in
  submit store (fun db -> transaction db (fun () ->
    ensure_session db ~resume:false ~session_id:new_session_id ~root;
    (* A fork can copy history, never undo rights or private bytes. *)
    checked_append ~projected:true db ~session_id:new_session_id ~after:0L
      (List.map (fun e -> e.kind,e.payload) kept)));
  List.length kept

let edit_rows store ~sql ~params =
  let rows = send_query store ~sql ~params in
  List.filter_map
    (fun r ->
      if Array.length r >= 6 then
        match (Content_digest.of_hex r.(3), Content_digest.of_hex r.(4)) with
        | Ok preimage_digest, Ok postimage_digest ->
            Some
              {
                id = r.(0);
                session_id = r.(1);
                rel_path = r.(2);
                preimage_digest;
                postimage_digest;
                created_at = r.(5);
              }
        | _ -> None
      else None)
    rows

let select_edits =
  "SELECT id,session_id,rel_path,preimage_digest,postimage_digest,created_at \
   FROM edit_receipts AS r WHERE session_id = ? "

let list_edit_receipts store ~session_id =
  edit_rows store ~sql:(select_edits ^ "ORDER BY rowid DESC") ~params:[|session_id|]

let recent_edit_receipts store ~session_id ~limit =
  edit_rows store ~sql:(select_edits ^ "ORDER BY rowid DESC LIMIT ?")
    ~params:[|session_id; string_of_int (max 0 limit)|]

let fresh_id store ~prefix =
  match send_query store ~sql:"SELECT lower(hex(randomblob(16)))" ~params:[||] with
  | [ [| id |] ] -> prefix ^ "-" ^ id
  | _ -> failwith "cannot allocate operation ID"

let artifact content =
  let safe = redact_secrets content in
  let digest = Content_digest.of_string safe in
  let hex = Content_digest.to_hex digest in
  digest, Sql.[| Text hex; Text safe; length_value safe; Text (now_iso ()) |]

let insert_artifacts db values =
  Sql.exec_many db ~rows:(Array.of_list values)
    ~sql:"INSERT OR IGNORE INTO cas_artifacts (digest, content, byte_len, created_at) VALUES (?, ?, ?, ?)"

let read_artifact db digest =
  match Sql.query_typed db ~sql:"SELECT content,byte_len FROM cas_artifacts WHERE digest=?"
    ~params:[|Sql.Text (Content_digest.to_hex digest)|] with
  | [[|Sql.Text bytes;len|]] when len=length_value bytes &&
      Content_digest.equal digest (Content_digest.of_string bytes) -> Some bytes
  | _ -> None

let append_with_artifacts store ~session_id ~contents events =
  let refs, inserts = List.split (List.map artifact contents) in
  let rows = events refs in
  submit store (fun db -> transaction db (fun () ->
    insert_artifacts db inserts;
    List.iter (fun digest ->
      if Option.is_none (read_artifact db digest) then failwith "verification artifact unavailable") refs;
    checked_append db ~session_id ~after:(journal_tail db session_id) rows))

let put_cas store ~content =
  let digest, statement = artifact content in
  submit store (fun db -> transaction db (fun () ->
    insert_artifacts db [statement];
    if Option.is_none (read_artifact db digest) then failwith "artifact unavailable"));
  digest

let get_cas store ~digest = submit store (fun db -> read_artifact db digest)

(* Each receipt owns a separate pin, even for identical bytes. The native
   bridge binds the exact byte length as a BLOB, including empty preimages.
   Never recover from the redacted artifact table. *)
let preimage_bytes db ~session_id ~id ~path ~digest =
  match Sql.query_typed db
    ~sql:{|SELECT content FROM recovery_preimages
           WHERE session_id=? AND receipt_id=? AND rel_path=? AND digest=?
             AND typeof(content)='blob' AND byte_len=length(content)
             AND byte_len BETWEEN 0 AND 16777216|}
    ~params:Sql.[|Text session_id; Text id; Text (Rel_path.to_string path); Text (Content_digest.to_hex digest)|] with
  | [[|Sql.Blob data|]] when Content_digest.equal (Content_digest.of_string data) digest -> Some data
  | _ -> None

let valid_receipt_id id =
  let valid = function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' -> true | _ -> false in
  id <> "" && String.for_all valid id && redact_secrets id = id

exception Preimage_error of Rel_path.t

let admit_edits store ~session_id ~events images =
  if images = [] || events = [] then invalid_arg "empty edit admission";
  submit store (fun db -> transaction db (fun () ->
    let pinned = List.map (fun (id, path, data) ->
      if not (valid_receipt_id id) then raise (Preimage_error path);
      let digest = Content_digest.of_string data in
      (try Sql.exec_typed db
        ~sql:{|INSERT INTO recovery_preimages
               (session_id,receipt_id,rel_path,digest,byte_len,content)
               VALUES (?,?,?,?,?,?)|}
        ~params:Sql.[|Text session_id; Text id; Text (Rel_path.to_string path);
                     Text (Content_digest.to_hex digest); length_value data; Blob data|]
       with Failure _ -> raise (Preimage_error path));
      id, path, digest) images in
    checked_append db ~session_id ~after:(journal_tail db session_id) events;
    List.iter (fun (id, path, digest) ->
      if Option.is_none (preimage_bytes db ~session_id ~id ~path ~digest) then
        raise (Preimage_error path)) pinned))

(* Bind the destination before returning to the host. Keep the verified bytes
   in a one-use installer, not a serializable record or a caller callback. *)
type preimage = [ `Replace | `Create of int ] -> (unit, Laccolith_sys.sys_error) result

let load_preimage store ~session_id ~id ~path ~digest ~workspace =
  let rel_path = Rel_path.to_string path in
  let installer data =
    let unused = Atomic.make true in
    fun action ->
      if not (Atomic.exchange unused false) then Error Laccolith_sys.Unavailable
      else match action with
      | `Replace -> Laccolith_sys.write_atomic_nofollow workspace ~rel_path ~data
      | `Create mode -> Laccolith_sys.create_atomic_with_mode_nofollow workspace ~rel_path ~data ~mode in
  submit store (fun db ->
    Option.map installer (preimage_bytes db ~session_id ~id ~path ~digest))

let install_preimage (image : preimage) = image

let release session_id id =
  "DELETE FROM recovery_preimages WHERE session_id=? AND receipt_id=?", [|session_id; id|]

let confirm_release db session_id id =
  if Sql.query db ~sql:"SELECT 1 FROM recovery_preimages WHERE session_id=? AND receipt_id=?"
       ~params:[|session_id;id|] <> [] then raise Storage_error

let settle_unapplied store ~session_id ~event ids =
  (match fst event with
   | "edit_not_applied.v1" | "tx_not_applied.v1" | "tx_recovered_rollback.v1" | "tx_rolled_back.v1" -> ()
   | _ -> invalid_arg "not an unapplied edit settlement");
  let drop id =
    ("DELETE FROM recovery_preimages WHERE session_id=? AND receipt_id=? \
      AND NOT EXISTS (SELECT 1 FROM edit_receipts WHERE id=?)", [|session_id; id; id|]) in
  submit store (fun db -> transaction db (fun () ->
    checked_append db ~session_id ~after:(journal_tail db session_id) [event];
    execute db (List.map drop ids);
    List.iter (confirm_release db session_id) ids))

let settle_undo store ~session_id ~id =
  (* Receipt IDs are host-generated tokens. Never let JSON escaping or
     redaction change the identity between the event and its projection. *)
  if not (valid_receipt_id id) then invalid_arg "invalid undo receipt id";
  let event = "edit_undone.v1", Printf.sprintf {|{"id":"%s"}|} id in
  submit store (fun db -> transaction db (fun () ->
    checked_append ~projected:true db ~session_id ~after:(journal_tail db session_id) [event];
    (* The NOT NULL and primary key constraints reject a missing, foreign or
       already consumed receipt and roll back the journal append as well. *)
    let seq = journal_tail db session_id in
    let params = Sql.[|Text session_id;Text id;Integer seq|] in
    Sql.exec_typed db ~sql:{|INSERT INTO undo_settlements (receipt_id,seq)
       VALUES ((SELECT id FROM edit_receipts WHERE session_id=? AND id=?),?)|} ~params;
    if Sql.query_typed db ~sql:"SELECT receipt_id FROM undo_settlements WHERE seq=?"
         ~params:[|Sql.Integer seq|] <> [[|Sql.Text id|]] then failwith "undo projection not confirmed";
    execute db [release session_id id];
    confirm_release db session_id id))

(* Undo eligibility is independent of the number of rows shown in the UI. *)
let latest_eligible store ~session_id path =
  let clause, params = match path with
    | None -> "", [|session_id|]
    | Some p -> "AND rel_path = ? ", [|session_id; Rel_path.to_string p|] in
  let sql = select_edits ^ clause ^
    {|AND NOT EXISTS (SELECT 1 FROM undo_settlements WHERE receipt_id = r.id)
      ORDER BY r.rowid DESC LIMIT 1|} in
  List.nth_opt (edit_rows store ~sql ~params) 0

let latest_edit_receipt store ~session_id ~rel_path =
  latest_eligible store ~session_id (Some rel_path)

let latest_undoable_receipt store ~session_id = latest_eligible store ~session_id None

let settle_edits store ~session_id ~event edits =
  let receipt (id, path, pre, post) =
    ("INSERT INTO edit_receipts (id,session_id,rel_path,preimage_digest,postimage_digest,created_at) VALUES (?,?,?,?,?,?)",
     [| id; session_id; Rel_path.to_string path; Content_digest.to_hex pre;
        Content_digest.to_hex post; now_iso () |])
  in
  (* Recovery checks the journal first. A duplicate receipt here is a
     conflict, never a reason to record an unearned settlement. *)
  submit store (fun db -> transaction db (fun () ->
    execute db (List.map receipt edits);
    List.iter (fun (id,path,pre,post) ->
      let stored = Sql.query_typed db ~sql:{|SELECT rel_path,preimage_digest,postimage_digest
          FROM edit_receipts WHERE session_id=? AND id=?|} ~params:Sql.[|Text session_id;Text id|] in
      if stored<>[Sql.[|Text (Rel_path.to_string path);Text (Content_digest.to_hex pre);
                        Text (Content_digest.to_hex post)|]] then failwith "edit projection not confirmed") edits;
    checked_append db ~session_id ~after:(journal_tail db session_id) [event]))

(* This is an evictable CAS namespace. Evidence artifacts and undo images
   have independent lifetimes. Forks share a pin by immutable observation ID. *)
type retention = { max_entries:int; max_bytes:int }

let trim_inspections db limits =
  let exec sql params = Sql.exec db ~sql ~params in
  exec "DELETE FROM inspection_pins WHERE seq IN
        (SELECT seq FROM inspection_pins ORDER BY seq DESC LIMIT -1 OFFSET ?)"
    [|string_of_int (max 0 limits.max_entries)|];
  exec {|DELETE FROM inspection_pins WHERE digest IN (
           SELECT digest FROM (
             SELECT c.digest, SUM(c.byte_len) OVER (ORDER BY MAX(p.seq) DESC) AS used
             FROM inspection_cas c JOIN inspection_pins p ON p.digest=c.digest
             GROUP BY c.digest
           ) WHERE used > CAST(? AS INTEGER))|}
    [|string_of_int (max 0 limits.max_bytes)|];
  exec "DELETE FROM inspection_cas WHERE NOT EXISTS
        (SELECT 1 FROM inspection_pins WHERE inspection_pins.digest=inspection_cas.digest)" [||]

let prune_inspections store limits =
  submit store (fun db -> transaction db (fun () -> trim_inspections db limits))

let append_inspection store ~session_id ~events ~id ~metadata ~content ~limits =
  let digest = Content_digest.(to_hex (of_string content)) in
  submit store (fun db -> transaction db (fun () ->
    checked_append ~exact:false db ~session_id ~after:(journal_tail db session_id)
      (events @ ["observation.v1",metadata]);
    if limits.max_entries>0 && String.length content<=limits.max_bytes then (
      Sql.exec_typed db ~sql:"INSERT OR IGNORE INTO inspection_cas(digest,content,byte_len) VALUES (?,?,?)"
        ~params:Sql.[|Text digest; Text content; length_value content|];
      Sql.exec db ~sql:"INSERT INTO inspection_pins(id,digest) VALUES (?,?)" ~params:[|id;digest|];
      let stored = Sql.query_typed db ~sql:{|SELECT c.content,c.byte_len FROM inspection_pins p
                    JOIN inspection_cas c ON c.digest=p.digest WHERE p.id=? AND p.digest=?|}
          ~params:Sql.[|Text id; Text digest|] in
      if stored <> [Sql.[|Text content;length_value content|]] then raise Storage_error);
    trim_inspections db limits))

let inspection_contents store =
  (* Index the small pins once. Fetch only bodies referenced by the caller's
     journal, once per distinct digest, even when many reads were identical. *)
  let pins = Hashtbl.create 64 and bodies = Hashtbl.create 32 in
  send_query store ~sql:"SELECT id,digest FROM inspection_pins" ~params:[||]
  |> List.iter (function [|id;digest|] -> Hashtbl.replace pins id digest | _ -> ());
  fun ~id ~digest ->
    if Hashtbl.find_opt pins id <> Some digest then None
    else match Hashtbl.find_opt bodies digest with
      | Some body -> body
      | None ->
          let body = match send_query store ~sql:{|SELECT content FROM inspection_cas
              WHERE digest=? AND byte_len=length(CAST(content AS BLOB))|}
              ~params:[|digest|] with
            | [[|content|]] when Content_digest.(to_hex (of_string content))=digest -> Some content
            | _ -> None in
          Hashtbl.add bodies digest body;
          body
