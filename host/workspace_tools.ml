open Laccolith_core
open Laccolith_core.Types

type tool_error =
  | Sys_error of Laccolith_sys.sys_error
  | Path_error of Rel_path.error
  | Edit_error of Edit_patch.error
  | Stale_basis
  | Revoked_lease
  | No_edit_to_undo
  | External_modification_conflict
  | Missing_cas_preimage
  | Approval_required of string

type host_ctx = {
  workspace_id : Id.workspace Id.t;
  workspace_root : string;
  ws_handle : Laccolith_sys.workspace_handle;
  store : Laccolith_store.t;
  session_id : string;
  mutable generation : int;
}

type read_result = {
  content : string;
  cap : Capability.read_cap;
}

type edit_result = {
  receipt_id : string;
  preimage_digest : Content_digest.t;
  postimage_digest : Content_digest.t;
  lines_added : int;
  lines_removed : int;
}

type cmd_result = {
  exit_code : int;
  timed_out : bool;
  cleanup_observed : bool;
  inline_stdout : string;
  inline_stderr : string;
  spilled_cas : Content_digest.t option;
}

type tx_edit = {
  lease : Capability.edit_lease;
  patch : Edit_patch.patch;
}

type tx_result = {
  tx_id : string;
  receipts : edit_result list;
}

type tx_error =
  | Empty_transaction
  | Duplicate_target_path of string
  | Preflight_failed of { rel_path : string; error : tool_error }
  | Commit_failed_rolled_back of {
      failed_path : string;
      error : tool_error;
      rolled_back : int;
    }
  | Rollback_conflict of { failed_path : string; rollback_errors : string list }

let receipt_seq = Atomic.make 1

let ensure_parent_dirs ~workspace_root rel_str =
  let dir = Filename.dirname rel_str in
  if dir = "." || dir = "" then Ok ()
  else
    let parts = String.split_on_char '/' dir in
    let rec walk cur = function
      | [] -> Ok ()
      | seg :: rest ->
          let next = Filename.concat cur seg in
          (match (try Some (Unix.lstat next) with _ -> None) with
          | Some { st_kind = Unix.S_DIR; _ } -> walk next rest
          | Some { st_kind = Unix.S_LNK; _ } ->
              Error (Sys_error Laccolith_sys.Symlink_rejected)
          | Some _ -> Error (Sys_error Laccolith_sys.Non_regular_file)
          | None -> (
              try
                Unix.mkdir next 0o755;
                walk next rest
              with _ -> Error (Sys_error Laccolith_sys.Io_error)))
    in
    walk workspace_root parts

let read_file ctx ~rel_path ~max_bytes =
  match Rel_path.of_string rel_path with
  | Error e -> Error (Path_error e)
  | Ok path -> (
      match
        Laccolith_sys.read_file_nofollow ctx.ws_handle
          ~rel_path:(Rel_path.to_string path) ~max_bytes
      with
      | Error e -> Error (Sys_error e)
      | Ok content ->
          let digest = Content_digest.of_string content in
          let cap =
            Capability.Host_mint.issue_read_cap ~workspace:ctx.workspace_id
              ~path ~scope:Whole ~digest ~generation:ctx.generation
          in
          Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
            ~kind:"read_file"
            ~payload:
              (Printf.sprintf "path=%s digest=%s" (Rel_path.to_string path)
                 (Content_digest.to_hex digest));
          Ok { content; cap })

let create_file ctx ~rel_path ~content =
  match Rel_path.of_string rel_path with
  | Error e -> Error (Path_error e)
  | Ok path -> (
      let rel_str = Rel_path.to_string path in
      match ensure_parent_dirs ~workspace_root:ctx.workspace_root rel_str with
      | Error e -> Error e
      | Ok () -> (
          let preimage_bytes =
            match
              Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:rel_str
                ~max_bytes:(16 * 1024 * 1024)
            with
            | Ok existing -> existing
            | Error _ -> ""
          in
          let preimage_digest =
            Laccolith_store.put_cas ctx.store ~content:preimage_bytes
          in
          let postimage_digest =
            Laccolith_store.put_cas ctx.store ~content
          in
          match
            Laccolith_sys.write_atomic_nofollow ctx.ws_handle ~rel_path:rel_str
              ~data:content
          with
          | Error e -> Error (Sys_error e)
          | Ok () ->
              ctx.generation <- ctx.generation + 1;
              let seq = Atomic.fetch_and_add receipt_seq 1 in
              let receipt_id = Printf.sprintf "create-%d" seq in
              Laccolith_store.record_edit_receipt ctx.store ~id:receipt_id
                ~session_id:ctx.session_id ~rel_path:path ~preimage_digest
                ~postimage_digest;
              Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
                ~kind:"create_file"
                ~payload:
                  (Printf.sprintf "id=%s path=%s post=%s" receipt_id rel_str
                     (Content_digest.to_hex postimage_digest));
              let added =
                if content = "" then 0
                else List.length (String.split_on_char '\n' content)
              in
              Ok
                {
                  receipt_id;
                  preimage_digest;
                  postimage_digest;
                  lines_added = added;
                  lines_removed = 0;
                }))

let delete_file ctx ~rel_path =
  match Rel_path.of_string rel_path with
  | Error e -> Error (Path_error e)
  | Ok path -> (
      let rel_str = Rel_path.to_string path in
      match
        Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:rel_str
          ~max_bytes:(16 * 1024 * 1024)
      with
      | Error e -> Error (Sys_error e)
      | Ok existing -> (
          let preimage_digest =
            Laccolith_store.put_cas ctx.store ~content:existing
          in
          let full = Filename.concat ctx.workspace_root rel_str in
          try
            Unix.unlink full;
            ctx.generation <- ctx.generation + 1;
            Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
              ~kind:"delete_file"
              ~payload:
                (Printf.sprintf "path=%s pre=%s" rel_str
                   (Content_digest.to_hex preimage_digest));
            Ok preimage_digest
          with _ -> Error (Sys_error Laccolith_sys.Io_error)))

let move_file ctx ~src_rel ~dst_rel =
  match (Rel_path.of_string src_rel, Rel_path.of_string dst_rel) with
  | Error e, _ | _, Error e -> Error (Path_error e)
  | Ok src_path, Ok dst_path -> (
      let src_str = Rel_path.to_string src_path in
      let dst_str = Rel_path.to_string dst_path in
      match
        Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:src_str
          ~max_bytes:(16 * 1024 * 1024)
      with
      | Error e -> Error (Sys_error e)
      | Ok content -> (
          match ensure_parent_dirs ~workspace_root:ctx.workspace_root dst_str with
          | Error e -> Error e
          | Ok () -> (
              let digest = Laccolith_store.put_cas ctx.store ~content in
              match
                Laccolith_sys.write_atomic_nofollow ctx.ws_handle
                  ~rel_path:dst_str ~data:content
              with
              | Error e -> Error (Sys_error e)
              | Ok () -> (
                  let full_src = Filename.concat ctx.workspace_root src_str in
                  try
                    Unix.unlink full_src;
                    ctx.generation <- ctx.generation + 1;
                    Laccolith_store.append_event ctx.store
                      ~session_id:ctx.session_id ~kind:"move_file"
                      ~payload:
                        (Printf.sprintf "src=%s dst=%s digest=%s" src_str
                           dst_str (Content_digest.to_hex digest));
                    Ok digest
                  with _ -> Error (Sys_error Laccolith_sys.Io_error)))))

let edit_file ctx ~lease ~patch =
  if Capability.lease_is_revoked lease then Error Revoked_lease
  else
    let path = Capability.lease_path lease in
    let rel_str = Rel_path.to_string path in
    (* Write fence: re-read current file via openat/O_NOFOLLOW and recheck basis *)
    match
      Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:rel_str
        ~max_bytes:(16 * 1024 * 1024)
    with
    | Error e -> Error (Sys_error e)
    | Ok current_bytes ->
        let current_digest = Content_digest.of_string current_bytes in
        if not (Content_digest.equal current_digest (Capability.lease_basis lease))
        then Error Stale_basis
        else (
          match Edit_patch.apply ~snapshot:current_bytes ~patch with
          | Error e -> Error (Edit_error e)
          | Ok resolved -> (
              (* Store preimage & postimage in CAS before writing *)
              let _ = Laccolith_store.put_cas ctx.store ~content:current_bytes in
              let _ =
                Laccolith_store.put_cas ctx.store ~content:resolved.postimage
              in
              Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
                ~kind:"edit_admission"
                ~payload:
                  (Printf.sprintf "path=%s pre=%s" rel_str
                     (Content_digest.to_hex resolved.preimage_digest));
              match
                Laccolith_sys.write_atomic_nofollow ctx.ws_handle
                  ~rel_path:rel_str ~data:resolved.postimage
              with
              | Error e -> Error (Sys_error e)
              | Ok () ->
                  ctx.generation <- ctx.generation + 1;
                  let seq = Atomic.fetch_and_add receipt_seq 1 in
                  let receipt_id = Printf.sprintf "edit-%d" seq in
                  Laccolith_store.record_edit_receipt ctx.store ~id:receipt_id
                    ~session_id:ctx.session_id ~rel_path:path
                    ~preimage_digest:resolved.preimage_digest
                    ~postimage_digest:resolved.postimage_digest;
                  Laccolith_store.append_event ctx.store
                    ~session_id:ctx.session_id ~kind:"edit_settled"
                    ~payload:
                      (Printf.sprintf "id=%s path=%s post=%s" receipt_id rel_str
                         (Content_digest.to_hex resolved.postimage_digest));
                  Ok
                    {
                      receipt_id;
                      preimage_digest = resolved.preimage_digest;
                      postimage_digest = resolved.postimage_digest;
                      lines_added = resolved.lines_added;
                      lines_removed = resolved.lines_removed;
                    }))

type prepared_tx_item = {
  path : Rel_path.t;
  rel_str : string;
  preimage_bytes : string;
  resolved : Edit_patch.resolved_edit;
}

let tx_seq = Atomic.make 1

let edit_files_transaction ?inject_fail_at_index ctx edits =
  if edits = [] then Error Empty_transaction
  else
    (* Phase 1: Preflight all leases, uniqueness, digests, patches, and CAS staging *)
    let seen = Hashtbl.create (List.length edits) in
    let rec preflight acc = function
      | [] -> Ok (List.rev acc)
      | { lease; patch } :: rest ->
          let path = Capability.lease_path lease in
          let rel_str = Rel_path.to_string path in
          if Hashtbl.mem seen rel_str then Error (Duplicate_target_path rel_str)
          else (
            Hashtbl.add seen rel_str ();
            if Capability.lease_is_revoked lease then
              Error (Preflight_failed { rel_path = rel_str; error = Revoked_lease })
            else
              match
                Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:rel_str
                  ~max_bytes:(16 * 1024 * 1024)
              with
              | Error e ->
                  Error
                    (Preflight_failed { rel_path = rel_str; error = Sys_error e })
              | Ok current_bytes ->
                  let current_digest = Content_digest.of_string current_bytes in
                  if
                    not
                      (Content_digest.equal current_digest
                         (Capability.lease_basis lease))
                  then
                    Error
                      (Preflight_failed { rel_path = rel_str; error = Stale_basis })
                  else
                    match Edit_patch.apply ~snapshot:current_bytes ~patch with
                    | Error e ->
                        Error
                          (Preflight_failed
                             { rel_path = rel_str; error = Edit_error e })
                    | Ok resolved ->
                        let _ =
                          Laccolith_store.put_cas ctx.store
                            ~content:current_bytes
                        in
                        let _ =
                          Laccolith_store.put_cas ctx.store
                            ~content:resolved.postimage
                        in
                        preflight
                          ({
                             path;
                             rel_str;
                             preimage_bytes = current_bytes;
                             resolved;
                           }
                          :: acc)
                          rest)
    in
    match preflight [] edits with
    | Error e -> Error e
    | Ok prepared ->
        let tx_num = Atomic.fetch_and_add tx_seq 1 in
        let tx_id = Printf.sprintf "tx-%d" tx_num in
        Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
          ~kind:"tx_preflight_ok"
          ~payload:
            (Printf.sprintf "tx=%s files=%d" tx_id (List.length prepared));
        (* Phase 2: Commit each file atomically; rollback all prior writes on any fault *)
        let rollback_applied applied =
          let errs = ref [] in
          List.iter
            (fun (item : prepared_tx_item) ->
              match
                Laccolith_sys.write_atomic_nofollow ctx.ws_handle
                  ~rel_path:item.rel_str ~data:item.preimage_bytes
              with
              | Ok () -> ()
              | Error e ->
                  errs :=
                    Printf.sprintf "%s:%s" item.rel_str
                      (Laccolith_sys.error_to_string e)
                    :: !errs)
            applied;
          List.rev !errs
        in
        let rec commit idx applied receipts = function
          | [] ->
              ctx.generation <- ctx.generation + 1;
              let ordered_receipts = List.rev receipts in
              List.iter2
                (fun (item : prepared_tx_item) (rc : edit_result) ->
                  Laccolith_store.record_edit_receipt ctx.store ~id:rc.receipt_id
                    ~session_id:ctx.session_id ~rel_path:item.path
                    ~preimage_digest:rc.preimage_digest
                    ~postimage_digest:rc.postimage_digest)
                prepared ordered_receipts;
              Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
                ~kind:"tx_committed"
                ~payload:
                  (Printf.sprintf "tx=%s files=%d" tx_id
                     (List.length ordered_receipts));
              Ok { tx_id; receipts = ordered_receipts }
          | (item : prepared_tx_item) :: rest ->
              let write_res =
                match inject_fail_at_index with
                | Some k when k = idx -> Error Laccolith_sys.Io_error
                | _ ->
                    Laccolith_sys.write_atomic_nofollow ctx.ws_handle
                      ~rel_path:item.rel_str ~data:item.resolved.postimage
              in
              (match write_res with
              | Ok () ->
                  let seq = Atomic.fetch_and_add receipt_seq 1 in
                  let receipt : edit_result =
                    {
                      receipt_id = Printf.sprintf "%s-edit-%d" tx_id seq;
                      preimage_digest = item.resolved.preimage_digest;
                      postimage_digest = item.resolved.postimage_digest;
                      lines_added = item.resolved.lines_added;
                      lines_removed = item.resolved.lines_removed;
                    }
                  in
                  commit (idx + 1) (item :: applied) (receipt :: receipts) rest
              | Error se ->
                  let rb_errs = rollback_applied applied in
                  Laccolith_store.append_event ctx.store
                    ~session_id:ctx.session_id ~kind:"tx_rolled_back"
                    ~payload:
                      (Printf.sprintf "tx=%s failed=%s rolled_back=%d errs=%d"
                         tx_id item.rel_str (List.length applied)
                         (List.length rb_errs));
                  if rb_errs = [] then
                    Error
                      (Commit_failed_rolled_back
                         {
                           failed_path = item.rel_str;
                           error = Sys_error se;
                           rolled_back = List.length applied;
                         })
                  else
                    Error
                      (Rollback_conflict
                         { failed_path = item.rel_str; rollback_errors = rb_errs }))
        in
        commit 0 [] [] prepared

let undo_last_edit ctx ~rel_path =
  match Rel_path.of_string rel_path with
  | Error e -> Error (Path_error e)
  | Ok path -> (
      match
        Laccolith_store.latest_edit_receipt ctx.store ~session_id:ctx.session_id
          ~rel_path:path
      with
      | None -> Error No_edit_to_undo
      | Some receipt -> (
          let rel_str = Rel_path.to_string path in
          match
            Laccolith_sys.read_file_nofollow ctx.ws_handle ~rel_path:rel_str
              ~max_bytes:(16 * 1024 * 1024)
          with
          | Error e -> Error (Sys_error e)
          | Ok current_bytes ->
              let current_digest = Content_digest.of_string current_bytes in
              if not (Content_digest.equal current_digest receipt.postimage_digest)
              then Error External_modification_conflict
              else (
                match
                  Laccolith_store.get_cas ctx.store
                    ~digest:receipt.preimage_digest
                with
                | None -> Error Missing_cas_preimage
                | Some preimage_bytes -> (
                    match
                      Laccolith_sys.write_atomic_nofollow ctx.ws_handle
                        ~rel_path:rel_str ~data:preimage_bytes
                    with
                    | Error e -> Error (Sys_error e)
                    | Ok () ->
                        ctx.generation <- ctx.generation + 1;
                        Laccolith_store.append_event ctx.store
                          ~session_id:ctx.session_id ~kind:"edit_undone"
                          ~payload:
                            (Printf.sprintf "receipt=%s path=%s restored=%s"
                               receipt.id rel_str
                               (Content_digest.to_hex receipt.preimage_digest));
                        Ok receipt.preimage_digest))))

let run_command ctx ~allow_rules ~command ~timeout_ms ~inline_limit_bytes
    ~max_output_bytes =
  match Shell_policy.evaluate ~allow_rules ~command with
  | Requires_approval reason -> Error (Approval_required reason)
  | Auto_allowed { argv; _ } -> (
      Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
        ~kind:"proc_admission" ~payload:command;
      match
        Laccolith_sys.Proc.run ~cwd:ctx.workspace_root
          ~argv:(Array.of_list argv) ~timeout_ms ~max_output_bytes
      with
      | Error e -> Error (Sys_error e)
      | Ok outcome ->
          let combined_len =
            String.length outcome.stdout + String.length outcome.stderr
          in
          let spilled_cas, inline_stdout, inline_stderr =
            if combined_len > inline_limit_bytes then
              let full =
                Printf.sprintf "STDOUT:\n%s\nSTDERR:\n%s" outcome.stdout
                  outcome.stderr
              in
              let cas = Laccolith_store.put_cas ctx.store ~content:full in
              let trunc s =
                let n = min (String.length s) (inline_limit_bytes / 2) in
                String.sub s 0 n
              in
              (Some cas, trunc outcome.stdout, trunc outcome.stderr)
            else (None, outcome.stdout, outcome.stderr)
          in
          Laccolith_store.append_event ctx.store ~session_id:ctx.session_id
            ~kind:"proc_settled"
            ~payload:
              (Printf.sprintf "exit=%d timed_out=%b cleanup=%b"
                 outcome.exit_code outcome.timed_out outcome.cleanup_observed);
          Ok
            {
              exit_code = outcome.exit_code;
              timed_out = outcome.timed_out;
              cleanup_observed = outcome.cleanup_observed;
              inline_stdout;
              inline_stderr;
              spilled_cas;
            })
