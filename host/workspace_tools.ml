open Laccolith_core.Types
include Mutation_support

type cmd_result = {
  duration_ms : int;
  exit_code : int;
  timed_out : bool;
  cleanup_observed : bool;
  stdout : string;
  stderr : string;
  truncated : bool;
  inline_stdout : string;
  inline_stderr : string;
  spilled_cas : Content_digest.t option;
}

let read_with_mode ctx ~rel_path ~max_bytes =
  let* path = checked_path rel_path in
  let* content, mode = native (Native.read_file_with_mode_nofollow ctx.ws_handle ~rel_path ~max_bytes) in
  let digest = Content_digest.of_string content in
  let cap = Capability.Host_mint.issue_read_cap ~workspace:ctx.workspace_id
      ~path ~scope:Whole ~digest ~generation:ctx.generation in
  append ctx "read_file" (Printf.sprintf "path=%s digest=%s" rel_path (Content_digest.to_hex digest));
  Ok ({ content; cap }, mode)

let read_file ctx ~rel_path ~max_bytes =
  Result.map fst (read_with_mode ctx ~rel_path ~max_bytes)

let run_approved_argv ?operation_id ?(pty=false) ctx ~argv ~timeout_ms ~inline_limit_bytes ~max_output_bytes =
  match argv with
  | [] | "" :: _ -> Error (Sys_error Native.Invalid_path)
  | _ -> (
      let origin, id = match operation_id with
        | Some id -> Process_record.Model, id
        | None -> Process_record.Local, Store.fresh_id ctx.store ~prefix:"shell" in
      let admission = Process_record.admission ~workspace:(Id.to_string ctx.workspace_id)
        ~session_id:ctx.session_id ~id ~origin ~pty ~argv ~timeout_ms ~max_output_bytes in
      let record state = let kind,payload = Process_record.encode admission state in append ctx kind payload in
      record Admitted;
      let started = Unix.gettimeofday () in
      match
        (if pty then Laccolith_sys.Proc.run_pty else Laccolith_sys.Proc.run) ~cwd:ctx.workspace_root
          ~argv:(Array.of_list argv) ~timeout_ms ~max_output_bytes
      with
      | Error e -> record (Unavailable (Native.error_to_string e)); Error (Sys_error e)
      | Ok outcome ->
          let duration_ms = max 0 (int_of_float ((Unix.gettimeofday () -. started) *. 1000.)) in
          record (Observed {exit_code=outcome.exit_code; timed_out=outcome.timed_out;
            truncated=outcome.truncated; cleanup_observed=outcome.cleanup_observed});
          let redact s = if String.contains s '\000' || not (String.is_valid_utf_8 s) then
              "[binary output withheld]" else Store.redact_secrets s in
          let stdout = redact outcome.stdout and stderr = redact outcome.stderr in
          let combined_len = String.length stdout + String.length stderr in
          let spilled_cas, inline_stdout, inline_stderr =
            if combined_len > inline_limit_bytes then
              let full =
                Printf.sprintf "STDOUT:\n%s\nSTDERR:\n%s" stdout stderr
              in
              let cas = Laccolith_store.put_cas ctx.store ~content:full in
              let trunc s =
                let n = min (String.length s) (inline_limit_bytes / 2) in
                String.sub s 0 n
              in
              (Some cas, trunc stdout, trunc stderr)
            else (None, stdout, stderr)
          in
          Ok
            {
              duration_ms; exit_code = outcome.exit_code;
              timed_out = outcome.timed_out;
              cleanup_observed = outcome.cleanup_observed;
              stdout; stderr; truncated=outcome.truncated;
              inline_stdout; inline_stderr;
              spilled_cas;
            })

(* Lock acquisition precedes the first basis/journal read. Recovery must never
   decide an admission is unapplied while a writer is still installing it. *)
let guarded ctx f =
  Native.with_workspace_lock ctx.ws_handle ~unavailable:(Error (Sys_error Native.Unavailable)) f

let delete_file ?expected ?operation_id ctx ~rel_path =
  guarded ctx (fun () -> Direct_mutation.remove_or_move ?expected ?operation_id ctx
    ~rel_path ~destination:None)

let move_file ?expected ?operation_id ctx ~src_rel ~dst_rel =
  guarded ctx (fun () -> Direct_mutation.remove_or_move ?expected ?operation_id ctx
    ~rel_path:src_rel ~destination:(Some dst_rel))

let edit_file ?operation_id ctx ~lease ~patch =
  guarded ctx (fun () -> Direct_mutation.edit ?operation_id ctx ~lease ~patch)

let undo_last_edit ctx ~rel_path =
  guarded ctx (fun () -> Direct_mutation.undo ctx ~rel_path)

let pending_transactions = Edit_transaction.pending

module For_testing = struct
  type boundary = Edit_transaction.boundary = Before_write of int | After_write of int
                | Before_rollback of int | After_rollback of int

  let create_file ~after_admission ?operation_id ctx ~rel_path ~content =
    guarded ctx (fun () -> Direct_mutation.create ~after_admission ?operation_id ctx ~rel_path ~content)

  let edit_files_transaction ?operation_id ~on_boundary ?inject_fail_at_index ctx edits =
    Native.with_workspace_lock ctx.ws_handle ~unavailable:(Error Lock_unavailable)
      (fun () -> Edit_transaction.run ?operation_id ~on_boundary ?inject_fail_at_index ctx edits)

  let reconcile_interrupted_edits ctx ~on_boundary =
    Native.with_workspace_lock ctx.ws_handle ~unavailable:() (fun () ->
      let entries = journal ctx in
      Direct_mutation.recover ctx entries;
      Edit_transaction.recover ~on_boundary ctx entries)
end

let create_file ?operation_id ctx ~rel_path ~content =
  For_testing.create_file ~after_admission:Fun.id ?operation_id ctx ~rel_path ~content

let transaction_effect_outcome entries operation_id =
  Edit_transaction.transaction_effect_outcome entries operation_id

let edit_files_transaction ?operation_id ctx edits =
  For_testing.edit_files_transaction ?operation_id ~on_boundary:ignore ctx edits

type transaction_review = { edits : tx_edit list; images : Edit_transaction.manifest }

let review_transaction ctx ~max_bytes requests =
  let seen = Hashtbl.create 8 in
  let rec loop index edits items = function
    | [] when index = 0 -> Error Empty_transaction
    | [] -> Ok {edits=List.rev edits; images=Edit_transaction.manifest (List.rev items)}
    | (rel_path, patch) :: rest ->
        if Hashtbl.mem seen rel_path then Error (Duplicate_target_path rel_path) else (
          Hashtbl.add seen rel_path ();
          let resolve () =
            let* path = mutation_path rel_path in
            let* snapshot, mode = read_with_mode ctx ~rel_path ~max_bytes in
            let* resolved = Laccolith_core.Edit_patch.apply ~snapshot:snapshot.content ~patch
              |> Result.map_error (fun e -> Edit_error e) in
            let* () = check_size resolved.postimage in
            let edit = {lease=lease_from_read ctx snapshot.cap; patch} in
            Ok (edit, Edit_transaction.intent index path mode resolved) in
          let* edit, item = resolve () |> Result.map_error (fun error -> Preflight_failed {rel_path; error}) in
          loop (index+1) (edit::edits) (item::items) rest) in
  loop 0 [] [] requests

let transaction_images review = review.images.basis, review.images.result

let apply_transaction ?operation_id ~approval_digest ctx review =
  Native.with_workspace_lock ctx.ws_handle ~unavailable:(Error Lock_unavailable)
    (fun () -> Edit_transaction.run ?operation_id ~approval:(approval_digest, review.images)
      ~on_boundary:ignore ctx review.edits)

let reconcile_interrupted_edits ctx =
  For_testing.reconcile_interrupted_edits ctx ~on_boundary:ignore
