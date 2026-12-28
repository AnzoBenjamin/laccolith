open Laccolith_core.Types

exception Initialization_error of string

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
  status : string;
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

let execute db statements =
  List.iter (fun (sql, params) -> Sql.exec db ~sql ~params) statements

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
    let spawn worker = Eio.Fiber.fork_promise ~sw (fun () ->
      Eio.Domain_manager.run mgr worker) in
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
  (try Promise.await_exn ready with
   | Failure message -> raise (Initialization_error message)
   | Unix.Unix_error (err,op,_) ->
       raise (Initialization_error (op ^ " " ^ Unix.error_message err)));
  let store = {queue; domain; closed=false} in
  rt.stores <- store :: List.filter (fun t -> not t.closed) rt.stores;
  store

let submit store f =
  if store.closed then failwith "store closed";
  let result, reply = Promise.create () in
  Eio.Stream.add store.queue (Job (fun db ->
    match f db with
    | value -> Promise.resolve_ok reply value
    | exception exn -> Promise.resolve_error reply exn));
  Promise.await_exn result

let send_batch store statements =
  submit store (fun db -> transaction db (fun () -> execute db statements))
let send_exec store ~sql ~params = send_batch store [sql, params]
let send_query store ~sql ~params = submit store (fun db -> Sql.query db ~sql ~params)

(* GetFinalPathNameByHandle, used by Unix.realpath on Windows, resolves case
   and short-name aliases. Keep the displayed path in ordinary DOS notation. *)
let session_root path =
  if not Sys.win32 then path
  else
    let full = Unix.realpath path in
    if String.starts_with ~prefix:"\\\\?\\" full then String.sub full 4 (String.length full - 4)
    else full

let create_session store ~session_id ~workspace_root =
  send_exec store
    ~sql:
      "INSERT OR IGNORE INTO sessions (id, workspace_root, created_at, status) VALUES (?, ?, ?, ?)"
    ~params:[| session_id; session_root workspace_root; now_iso (); "active" |]

let list_sessions store =
  let rows =
    send_query store
      ~sql:
        "SELECT id, workspace_root, created_at, status FROM sessions ORDER BY rowid DESC LIMIT 30"
      ~params:[||]
  in
  List.filter_map
    (fun r ->
      if Array.length r >= 4 then
        Some
          {
            session_id = r.(0);
            workspace_root = r.(1);
            created_at = r.(2);
            status = r.(3);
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

let append_events store ~session_id events =
  send_batch store (List.map (journal_row session_id) events)

let append_event store ~session_id ~kind ~payload =
  append_events store ~session_id [kind, payload]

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
  send_batch store
    (("INSERT INTO sessions (id,workspace_root,created_at,status) VALUES (?,?,?,?)",
      [|new_session_id; session_root workspace_root; now_iso (); "active"|]) ::
     (* Forks copy history only, not receipts, undo rights or private bytes. *)
     List.map (fun e -> journal_row ~projected:true new_session_id (e.kind, e.payload)) kept);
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

let put_cas store ~content =
  let safe = redact_secrets content in
  let digest = Content_digest.of_string safe in
  let hex = Content_digest.to_hex digest in
  send_exec store
    ~sql:
      "INSERT OR IGNORE INTO cas_artifacts (digest, content, byte_len, created_at) VALUES (?, ?, ?, ?)"
    ~params:[| hex; safe; string_of_int (String.length safe); now_iso () |];
  digest

let get_cas store ~digest =
  let hex = Content_digest.to_hex digest in
  let rows =
    send_query store
      ~sql:"SELECT content FROM cas_artifacts WHERE digest = ? LIMIT 1"
      ~params:[| hex |]
  in
  match rows with
  | [ [| content |] ] when Content_digest.equal digest (Content_digest.of_string content) ->
      Some content
  | _ -> None

(* Each receipt owns a separate pin, even for identical bytes. The native
   bridge binds explicit lengths; CAST keeps arbitrary bytes (including NULs)
   as a BLOB. Never recover from the redacted artifact table. *)
let preimage_bytes db ~session_id ~id ~path ~digest =
  match Sql.query db
    ~sql:{|SELECT content FROM recovery_preimages
           WHERE session_id=? AND receipt_id=? AND rel_path=? AND digest=?
             AND typeof(content)='blob' AND byte_len=length(content)
             AND byte_len BETWEEN 0 AND 16777216|}
    ~params:[|session_id; id; Rel_path.to_string path; Content_digest.to_hex digest|] with
  | [[|data|]] when Content_digest.equal (Content_digest.of_string data) digest -> Some data
  | _ -> None

let valid_receipt_id id =
  let valid = function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' -> true | _ -> false in
  id <> "" && String.for_all valid id && redact_secrets id = id

exception Preimage_error of Rel_path.t

let admit_edits store ~session_id ~events images =
  if images = [] || events = [] then invalid_arg "empty edit admission";
  let rows = List.map (journal_row session_id) events in
  submit store (fun db -> transaction db (fun () ->
    let pinned = List.map (fun (id, path, data) ->
      if not (valid_receipt_id id) then raise (Preimage_error path);
      let digest = Content_digest.of_string data in
      (try Sql.exec db
        ~sql:{|INSERT INTO recovery_preimages
               (session_id,receipt_id,rel_path,digest,byte_len,content)
               VALUES (?,?,?,?,?,CAST(? AS BLOB))|}
        ~params:[|session_id; id; Rel_path.to_string path; Content_digest.to_hex digest;
                  string_of_int (String.length data); data|]
       with Failure _ -> raise (Preimage_error path));
      id, path, digest) images in
    execute db rows;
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

let settle_unapplied store ~session_id ~event ids =
  (match fst event with
   | "edit_not_applied.v1" | "tx_not_applied.v1" | "tx_recovered_rollback.v1" | "tx_rolled_back.v1" -> ()
   | _ -> invalid_arg "not an unapplied edit settlement");
  let drop id =
    ("DELETE FROM recovery_preimages WHERE session_id=? AND receipt_id=? \
      AND NOT EXISTS (SELECT 1 FROM edit_receipts WHERE id=?)", [|session_id; id; id|]) in
  send_batch store (journal_row session_id event :: List.map drop ids)

let settle_undo store ~session_id ~id =
  (* Receipt IDs are host-generated tokens. Never let JSON escaping or
     redaction change the identity between the event and its projection. *)
  if not (valid_receipt_id id) then invalid_arg "invalid undo receipt id";
  let event = "edit_undone.v1", Printf.sprintf {|{"id":"%s"}|} id in
  send_batch store [
    journal_row ~projected:true session_id event;
    (* The NOT NULL and primary key constraints reject a missing, foreign or
       already consumed receipt and roll back the journal append as well. *)
    ({|INSERT INTO undo_settlements (receipt_id,seq)
       VALUES ((SELECT id FROM edit_receipts WHERE session_id=? AND id=?),last_insert_rowid())|},
     [|session_id; id|]);
    release session_id id]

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
  send_batch store (List.map receipt edits @ [journal_row session_id event])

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
  let row = journal_row session_id ("observation.v1", metadata) in
  submit store (fun db -> transaction db (fun () ->
    execute db (List.map (journal_row session_id) events);
    execute db [row];
    if limits.max_entries>0 && String.length content<=limits.max_bytes then (
      Sql.exec db ~sql:"INSERT OR IGNORE INTO inspection_cas(digest,content,byte_len) VALUES (?,?,?)"
        ~params:[|digest; content; string_of_int (String.length content)|];
      Sql.exec db ~sql:"INSERT INTO inspection_pins(id,digest) VALUES (?,?)" ~params:[|id;digest|]);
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
