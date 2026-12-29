open Laccolith_core.Types
include Mutation_support

type cmd_result = {
  launch : Laccolith_sys.Proc.launch;
  duration_ms : int;
  exit_code : int;
  timed_out : bool;
  cancelled : bool;
  cleanup_observed : bool;
  stdout : string;
  stderr : string;
  truncated : bool;
  stdout_omitted : int;
  stderr_omitted : int;
  capture_error : bool;
  inline_stdout : string;
  inline_stderr : string;
  spilled_cas : Content_digest.t option;
}

let snapshot ctx ~rel_path ~max_bytes =
  let* path = checked_path rel_path in
  let generation = ctx.generation in
  let ws = ctx.ws_handle in
  let* bytes, mode = native (Native_worker.observe ~label:"read workspace file" (fun () ->
    Native.read_file_with_mode_nofollow ws ~rel_path ~max_bytes)) in
  if generation <> ctx.generation then Error Stale_basis else
  Ok (path, bytes, mode)

let read_with_mode ctx ~rel_path ~max_bytes =
  let* path, content, mode = snapshot ctx ~rel_path ~max_bytes in
  let digest = Content_digest.of_string content in
  let cap = issue_read ctx path Whole digest in
  append ctx "read_file" (Printf.sprintf "path=%s digest=%s" rel_path (Content_digest.to_hex digest));
  Ok ({ content; cap }, mode)

let read_file ctx ~rel_path ~max_bytes =
  Result.map fst (read_with_mode ctx ~rel_path ~max_bytes)

let read_lines ctx ~rel_path ~max_bytes ~start_line ~end_line =
  if start_line < 1 || end_line < start_line then Error Invalid_range else
  let* path, bytes, _ = snapshot ctx ~rel_path ~max_bytes |> Result.map_error (fun e -> Read_error e) in
  let length = String.length bytes in
  let rec select line offset start =
    if offset >= length then Error Invalid_range else
    let start = if line = start_line then offset else start in
    let stop = match String.index_from_opt bytes offset '\n' with
      | None -> length | Some i -> i + 1 in
    if line = end_line then Ok (String.sub bytes start (stop - start))
    else select (line + 1) stop start in
  let* content = select 1 0 0 in
  let digest = Content_digest.of_string content in
  let cap = issue_read ctx path (Lines {start_line; end_line}) digest in
  append ctx "read_lines" (Printf.sprintf "path=%s lines=%d-%d digest=%s"
    rel_path start_line end_line (Content_digest.to_hex digest));
  Ok {content; cap}

(* The host owner alone journals admission and outcome. The blocking
   worker has only a cancellation bit and the reviewed process inputs. *)
let wait_process ?should_cancel ~pty ~cwd ~argv ~timeout_ms ~max_output_bytes () =
  Eio.Switch.run ~name:"approved command" @@ fun sw ->
  let stopped = Atomic.make false in
  let run = if pty then Native.Proc.run_pty_cancellable else Native.Proc.run_cancellable in
  let worker = Eio.Fiber.fork_promise ~sw (fun () ->
    Eio.Cancel.protect (fun () ->
      Native_worker.blocking ~label:"approved command" (fun () ->
        run ~should_cancel:(fun () -> Atomic.get stopped) ~cwd ~argv ~timeout_ms ~max_output_bytes))) in
  let request_stop () = Atomic.set stopped true in
  let await () = Eio.Promise.await_exn worker in
  Fun.protect ~finally:request_stop (fun () ->
    match should_cancel with
    | None -> await ()
    | Some poll ->
        let rec monitor () =
          Eio_unix.sleep 0.04;
          if poll () then (request_stop (); Eio.Fiber.await_cancel ()) else monitor () in
        Eio.Fiber.first await monitor)

let run_approved_argv ?should_cancel ?operation_id ?(pty=false) ctx ~argv ~timeout_ms ~inline_limit_bytes ~max_output_bytes =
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
      match wait_process ?should_cancel ~pty ~cwd:ctx.workspace_root
          ~argv:(Array.of_list argv) ~timeout_ms ~max_output_bytes () with
      | Error e -> record (Unavailable (Native.error_to_string e)); Error (Sys_error e)
      | Ok (outcome,cancelled) ->
          let duration_ms = max 0 (int_of_float ((Unix.gettimeofday () -. started) *. 1000.)) in
          let observation : Process_record.observed =
            {launch=Some outcome.launch; exit_code=outcome.exit_code; timed_out=outcome.timed_out;
             truncated=outcome.truncated; cleanup_observed=outcome.cleanup_observed} in
          record (if cancelled then Cancelled observation else Observed observation);
          let capture = Laccolith_core.Disclosure.capture in
          let stdout = capture ~omitted:outcome.stdout_omitted outcome.stdout
          and stderr = capture ~omitted:outcome.stderr_omitted outcome.stderr in
          let combined_len = String.length stdout + String.length stderr in
          let spilled_cas, inline_stdout, inline_stderr =
            if combined_len > inline_limit_bytes then
              let full = Laccolith_core.Disclosure.captured_streams ~stdout ~stderr in
              let cas = Laccolith_store.put_cas ctx.store ~content:full in
              let trunc s = fst (Laccolith_core.Disclosure.clip ~limit:(inline_limit_bytes / 2) s) in
              (Some cas, trunc stdout, trunc stderr)
            else (None, stdout, stderr)
          in
          Ok
            {
              duration_ms; launch=outcome.launch; exit_code = outcome.exit_code;
              timed_out = outcome.timed_out; cancelled;
              cleanup_observed = outcome.cleanup_observed;
              stdout; stderr; truncated=outcome.truncated; capture_error=outcome.capture_error;
              stdout_omitted=outcome.stdout_omitted; stderr_omitted=outcome.stderr_omitted;
              inline_stdout; inline_stderr;
              spilled_cas;
            })

(* Lock acquisition precedes the first basis/journal read. Recovery must never
   decide an admission is unapplied while a writer is still installing it. *)
let guarded ctx f =
  Native.with_workspace_lock ~worker:Native_worker.worker ctx.ws_handle ~unavailable:(Error (Sys_error Native.Unavailable)) f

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

let valid_edit_payload fields = Option.is_some (Direct_mutation.decode_fields fields)

type transaction_checkpoint = Edit_transaction.checkpoint
let empty_transactions = Edit_transaction.empty_checkpoint
let extend_transactions = Edit_transaction.extend
let pending_transactions = Edit_transaction.pending

module For_testing = struct
  type boundary = Edit_transaction.boundary = Before_write of int | After_write of int
                | Before_rollback of int | After_rollback of int

  let create_file ~after_admission ?operation_id ctx ~rel_path ~content =
    guarded ctx (fun () -> Direct_mutation.create ~after_admission ?operation_id ctx ~rel_path ~content)

  let edit_files_transaction ?operation_id ~on_boundary ?inject_fail_at_index ctx edits =
    Native.with_workspace_lock ~worker:Native_worker.worker ctx.ws_handle ~unavailable:(Error Lock_unavailable)
      (fun () -> Edit_transaction.run ?operation_id ~on_boundary ?inject_fail_at_index ctx edits)

  let reconcile_interrupted_edits ctx ~on_boundary =
    Native.with_workspace_lock ~worker:Native_worker.worker ctx.ws_handle ~unavailable:() (fun () ->
      let entries = journal ctx in
      Direct_mutation.recover ctx entries;
      Edit_transaction.recover ~on_boundary ctx entries)
end

let create_file ?operation_id ctx ~rel_path ~content =
  For_testing.create_file ~after_admission:Fun.id ?operation_id ctx ~rel_path ~content

let transaction_effect_outcome = Edit_transaction.transaction_effect_outcome

type reviewed
type approved
type 'stage transaction = {
  edits : tx_edit list;
  images : Edit_transaction.manifest;
  challenge : string;
  consumed : bool Atomic.t;
}

let review_transaction ctx ~max_bytes requests =
  let seen = Hashtbl.create 8 in
  let rec loop index edits items = function
    | [] when index = 0 -> Error Empty_transaction
    | [] ->
        let images = Edit_transaction.manifest (List.rev items) in
        let challenge = Json.encode (scope ctx @ [
          "review", `String (Store.fresh_id ctx.store ~prefix:"transaction-review");
          "generation", `Int ctx.generation; "basis", digest_json images.basis;
          "result", digest_json images.result])
          |> Content_digest.of_string |> Content_digest.to_hex in
        Ok {edits=List.rev edits; images; challenge; consumed=Atomic.make false}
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
let transaction_challenge (review : reviewed transaction) = review.challenge

(* The trusted approval callback returns the exact challenge it displayed.
   Each stage is single-use, even if a caller holds aliases to the value. *)
let confirm_transaction ctx ~approval_digest (review : reviewed transaction)
    : (approved transaction, tx_error) result =
  if not (String.equal approval_digest review.challenge) ||
     not (List.for_all (fun e -> current_basis ctx e.lease.basis) review.edits) ||
     Atomic.exchange review.consumed true
  then Error Review_mismatch
  else Ok {review with consumed=Atomic.make false}

let apply_transaction ?operation_id ctx (approved : approved transaction) =
  if Atomic.exchange approved.consumed true then Error Review_mismatch
  else Native.with_workspace_lock ~worker:Native_worker.worker ctx.ws_handle ~unavailable:(Error Lock_unavailable)
    (fun () -> Edit_transaction.run ?operation_id ~approval:(approved.challenge, approved.images)
      ~on_boundary:ignore ctx approved.edits)

let reconcile_interrupted_edits ctx =
  For_testing.reconcile_interrupted_edits ctx ~on_boundary:ignore
