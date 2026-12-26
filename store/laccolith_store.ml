open Laccolith_core.Types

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

let is_token_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' -> true
  | _ -> false

let redact_prefix ~prefix s =
  let plen = String.length prefix in
  let slen = String.length s in
  let buf = Buffer.create slen in
  let rec loop i =
    if i >= slen then Buffer.contents buf
    else if i + plen <= slen && String.sub s i plen = prefix then (
      Buffer.add_string buf "[REDACTED]";
      let rec skip j =
        if j < slen && is_token_char s.[j] then skip (j + 1) else j
      in
      loop (skip (i + plen)))
    else (
      Buffer.add_char buf s.[i];
      loop (i + 1))
  in
  loop 0

let redact_secrets s =
  s
  |> redact_prefix ~prefix:"sk-ant-"
  |> redact_prefix ~prefix:"sk-proj-"
  |> redact_prefix ~prefix:"sk-"
  |> redact_prefix ~prefix:"AIza"
  |> redact_prefix ~prefix:"Bearer "
  |> redact_prefix ~prefix:"x-api-key: "

type req =
  | Exec of { sql : string; params : string array; reply : (unit, string) result option ref; m : Mutex.t; c : Condition.t }
  | Query of { sql : string; params : string array; reply : (string array list, string) result option ref; m : Mutex.t; c : Condition.t }
  | Shutdown of { reply : bool ref; m : Mutex.t; c : Condition.t }

type t = {
  queue : req Queue.t;
  q_mutex : Mutex.t;
  q_cond : Condition.t;
  domain : unit Domain.t;
  mutable closed : bool;
}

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
      {|CREATE TABLE IF NOT EXISTS edit_receipts (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          rel_path TEXT NOT NULL,
          preimage_digest TEXT NOT NULL,
          postimage_digest TEXT NOT NULL,
          created_at TEXT NOT NULL
        )|};
    ]
  in
  List.iter (fun sql -> Laccolith_sys.Sqlite.exec db ~sql ~params:[||]) ddls;
  Laccolith_sys.Sqlite.exec db
    ~sql:
      "INSERT OR IGNORE INTO schema_migrations (version, applied_at) VALUES (?, ?)"
    ~params:[| "1"; now_iso () |]

let worker_loop db queue q_mutex q_cond =
  let rec loop () =
    Mutex.lock q_mutex;
    while Queue.is_empty queue do
      Condition.wait q_cond q_mutex
    done;
    let item = Queue.pop queue in
    Mutex.unlock q_mutex;
    match item with
    | Exec { sql; params; reply; m; c } ->
        let res =
          try
            Laccolith_sys.Sqlite.exec db ~sql ~params;
            Ok ()
          with exn -> Error (Printexc.to_string exn)
        in
        Mutex.lock m;
        reply := Some res;
        Condition.signal c;
        Mutex.unlock m;
        loop ()
    | Query { sql; params; reply; m; c } ->
        let res =
          try Ok (Laccolith_sys.Sqlite.query db ~sql ~params)
          with exn -> Error (Printexc.to_string exn)
        in
        Mutex.lock m;
        reply := Some res;
        Condition.signal c;
        Mutex.unlock m;
        loop ()
    | Shutdown { reply; m; c } ->
        Laccolith_sys.Sqlite.close_db db;
        Mutex.lock m;
        reply := true;
        Condition.signal c;
        Mutex.unlock m
  in
  loop ()

let open_store ~db_path =
  let queue = Queue.create () in
  let q_mutex = Mutex.create () in
  let q_cond = Condition.create () in
  let ready_m = Mutex.create () in
  let ready_c = Condition.create () in
  let ready_res = ref None in
  let domain =
    Domain.spawn (fun () ->
        match
          try
            let db = Laccolith_sys.Sqlite.open_db db_path in
            init_schema db;
            Ok db
          with exn -> Error (Printexc.to_string exn)
        with
        | Ok db ->
            Mutex.lock ready_m;
            ready_res := Some (Ok ());
            Condition.signal ready_c;
            Mutex.unlock ready_m;
            worker_loop db queue q_mutex q_cond
        | Error e ->
            Mutex.lock ready_m;
            ready_res := Some (Error e);
            Condition.signal ready_c;
            Mutex.unlock ready_m)
  in
  Mutex.lock ready_m;
  while !ready_res = None do
    Condition.wait ready_c ready_m
  done;
  let init_status = !ready_res in
  Mutex.unlock ready_m;
  match init_status with
  | Some (Ok ()) -> { queue; q_mutex; q_cond; domain; closed = false }
  | Some (Error e) ->
      Domain.join domain;
      failwith ("open_store failed: " ^ e)
  | None -> failwith "open_store: unreachable"

let send_exec store ~sql ~params =
  if store.closed then failwith "store closed";
  let m = Mutex.create () in
  let c = Condition.create () in
  let reply = ref None in
  Mutex.lock store.q_mutex;
  Queue.push (Exec { sql; params; reply; m; c }) store.queue;
  Condition.signal store.q_cond;
  Mutex.unlock store.q_mutex;
  Mutex.lock m;
  while !reply = None do
    Condition.wait c m
  done;
  let res = !reply in
  Mutex.unlock m;
  match res with
  | Some (Ok ()) -> ()
  | Some (Error e) -> failwith e
  | None -> ()

let send_query store ~sql ~params =
  if store.closed then failwith "store closed";
  let m = Mutex.create () in
  let c = Condition.create () in
  let reply = ref None in
  Mutex.lock store.q_mutex;
  Queue.push (Query { sql; params; reply; m; c }) store.queue;
  Condition.signal store.q_cond;
  Mutex.unlock store.q_mutex;
  Mutex.lock m;
  while !reply = None do
    Condition.wait c m
  done;
  let res = !reply in
  Mutex.unlock m;
  match res with
  | Some (Ok rows) -> rows
  | Some (Error e) -> failwith e
  | None -> []

let close_store store =
  if not store.closed then (
    store.closed <- true;
    let m = Mutex.create () in
    let c = Condition.create () in
    let reply = ref false in
    Mutex.lock store.q_mutex;
    Queue.push (Shutdown { reply; m; c }) store.queue;
    Condition.signal store.q_cond;
    Mutex.unlock store.q_mutex;
    Mutex.lock m;
    while not !reply do
      Condition.wait c m
    done;
    Mutex.unlock m;
    Domain.join store.domain)

let create_session store ~session_id ~workspace_root =
  send_exec store
    ~sql:
      "INSERT OR IGNORE INTO sessions (id, workspace_root, created_at, status) VALUES (?, ?, ?, ?)"
    ~params:[| session_id; workspace_root; now_iso (); "active" |]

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
        "SELECT id FROM sessions WHERE workspace_root = ? ORDER BY rowid DESC LIMIT 1"
      ~params:[| workspace_root |]
  in
  match rows with
  | [ r ] when Array.length r >= 1 -> Some r.(0)
  | _ -> None

let append_event store ~session_id ~kind ~payload =
  let safe_payload = redact_secrets payload in
  send_exec store
    ~sql:
      "INSERT INTO journal_events (session_id, kind, payload, created_at) VALUES (?, ?, ?, ?)"
    ~params:[| session_id; kind; safe_payload; now_iso () |]

let read_journal store ~session_id =
  let rows =
    send_query store
      ~sql:
        "SELECT seq, session_id, kind, payload, created_at FROM journal_events WHERE session_id = ? ORDER BY seq ASC"
      ~params:[| session_id |]
  in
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

let fork_session store ~from_session_id ~new_session_id ~workspace_root
    ~max_seq =
  create_session store ~session_id:new_session_id ~workspace_root;
  let entries = read_journal store ~session_id:from_session_id in
  let kept =
    match max_seq with
    | None -> entries
    | Some limit -> List.filter (fun e -> e.seq <= limit) entries
  in
  List.iter
    (fun e ->
      append_event store ~session_id:new_session_id ~kind:e.kind
        ~payload:e.payload)
    kept;
  List.length kept

let list_edit_receipts store ~session_id =
  let rows =
    send_query store
      ~sql:
        "SELECT id, session_id, rel_path, preimage_digest, postimage_digest, created_at FROM edit_receipts WHERE session_id = ? ORDER BY rowid DESC LIMIT 50"
      ~params:[| session_id |]
  in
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
  | [ r ] when Array.length r >= 1 -> Some r.(0)
  | _ -> None

let record_edit_receipt store ~id ~session_id ~rel_path ~preimage_digest
    ~postimage_digest =
  send_exec store
    ~sql:
      "INSERT INTO edit_receipts (id, session_id, rel_path, preimage_digest, postimage_digest, created_at) VALUES (?, ?, ?, ?, ?, ?)"
    ~params:
      [|
        id;
        session_id;
        Rel_path.to_string rel_path;
        Content_digest.to_hex preimage_digest;
        Content_digest.to_hex postimage_digest;
        now_iso ();
      |]

let latest_edit_receipt store ~session_id ~rel_path =
  let rows =
    send_query store
      ~sql:
        "SELECT id, session_id, rel_path, preimage_digest, postimage_digest, created_at FROM edit_receipts WHERE session_id = ? AND rel_path = ? ORDER BY rowid DESC LIMIT 1"
      ~params:[| session_id; Rel_path.to_string rel_path |]
  in
  match rows with
  | [ r ] when Array.length r >= 6 -> (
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
      | _ -> None)
  | _ -> None
