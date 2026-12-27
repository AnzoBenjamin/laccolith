open Laccolith_core
open Laccolith_core.Types
module Tools = Workspace_tools

type display =
  | Model_result
  | Read_contents of string
  | Applied_patch of string list
  | Captured of { command : string; pty : bool; capture : Workspace_tools.cmd_result }

type dispatch_outcome = {
  display : display;
  ok : bool;
  summary : string;
  detail : string;
  output_for_model : string;
  card_kind : [ `Read | `Search | `Edit | `Shell ];
  target_rel_path : string option;
}

let classify_risk = Tool_registry.classify_risk

let ( let* ) = Result.bind
let object_fields json =
  try match Yojson.Basic.from_string json with
    | `Assoc fields -> Ok fields
    | _ -> Error "expected an object"
  with Yojson.Json_error _ -> Error "malformed arguments"

(* Journal records are not tool arguments and can contain mixed JSON types. *)
let extract_json_string key json =
  match object_fields json with
  | Ok fields when List.length fields = List.length (List.sort_uniq String.compare (List.map fst fields)) ->
      (match List.assoc_opt key fields with Some (`String s) -> Some s | _ -> None)
  | _ -> None

let decode ~name arguments_json =
  let* fields = object_fields arguments_json in
  let value key = function
    | `String s -> Tool_registry.Text s
    | `List _ as json when key = "edits" || key = "tasks" -> Tool_registry.Structured_json (Yojson.Basic.to_string json)
    | _ -> Tool_registry.Other in
  Tool_registry.decode ~name (List.map (fun (k,v) -> k, value k v) fields)

let truncate_str n s = if String.length s <= n then s else String.sub s 0 n ^ "…"
let short digest = String.sub (Content_digest.to_hex digest) 0 12
let numbered text = String.split_on_char '\n' text |> List.mapi (fun i l -> Printf.sprintf "%4d | %s" (i+1) l)

let tool_error_to_string (e : Tools.tool_error) = match e with
  | Sys_error se -> Laccolith_sys.error_to_string se
  | Path_error pe -> Rel_path.error_to_string pe
  | Edit_error ee -> Edit_patch.error_to_string ee
  | Stale_basis -> "file changed since read (stale basis)"
  | Revoked_lease -> "edit lease was revoked"
  | No_edit_to_undo -> "no edit to undo"
  | External_modification_conflict -> "external modification conflict"
  | Missing_recovery_image -> "missing private recovery image"

let outcome ?path ?(display=Model_result) ?(ok=true) card_kind summary detail output_for_model =
  {ok; display; summary; detail; output_for_model; card_kind; target_rel_path=path}

let refused ?path kind message = outcome ?path ~ok:false kind message message message
let read ctx rel_path max_bytes =
  Tools.read_file ctx ~rel_path ~max_bytes |> Result.map_error tool_error_to_string

let list_dir (ctx : Tools.host_ctx) dir =
  let path = Option.fold ~none:"" ~some:Rel_path.to_string dir in
  if Laccolith_index.protected_path path then Error "Directory unavailable" else
  let* files = Laccolith_sys.list_nofollow ctx.ws_handle ~rel_path:path
    |> Result.map_error Laccolith_sys.error_to_string in
  let entries = List.filter_map (fun (name,kind) ->
    if Laccolith_index.protected_path name || name = "_build" then None
    else match kind with
      | Laccolith_sys.Other -> None
      | Directory -> Some (name ^ "/")
      | Regular | Executable -> Some name) files in
  let label = if path = "" then "." else path in
  Ok (outcome `Search (Printf.sprintf "list_dir %s (%d entries)" label (List.length entries))
    ("  directory=" ^ label) (if entries=[] then "(empty directory)" else String.concat "\n" entries))

(* No write/command branch and no approval parameter in the read interface. *)
let execute_read (ctx : Tools.host_ctx) ~name ~arguments_json =
  let call = decode ~name arguments_json in
  let run (op : Tool_registry.call) = match op with
    | Read (Update_plan _) -> Error "Plan updates require a session owner"
    | Read (Read_file rel) ->
        let path = Rel_path.to_string rel in
        let* r = read ctx path (256 * 1024) in
        let lines = numbered r.content in
        let n = List.length lines and bytes = String.length r.content in
        let body = String.concat "\n" lines in
        let body = if String.length body <= 16000 then body else
          String.sub body 0 16000 ^ Printf.sprintf "\n... [truncated; %d total lines, %d bytes]" n bytes in
        Ok (outcome ~path ~display:(Read_contents r.content) `Read
          (Printf.sprintf "read %s (%d line%s, %dB)" path n (if n=1 then "" else "s") bytes)
          ("Digest  " ^ Content_digest.to_hex (Tools.Capability.read_digest r.cap)) body)
    | Read (List_dir dir) -> list_dir ctx dir
    | Read (Glob pattern) ->
        let files, truncated = Laccolith_index.discover ctx.ws_handle ?pattern ~max_files:200 () in
        let suffix = if truncated then ", truncated" else "" in
        let body = if files=[] then "(no matching files)" else String.concat "\n" (List.map fst files) in
        Ok (outcome `Search (Printf.sprintf "glob %s (%d files%s)" (Option.value ~default:"*" pattern) (List.length files) suffix)
          "  .gitignore-aware" (body ^ if truncated then "\n... [truncated]" else ""))
    | Read (Grep query) ->
        let res = Laccolith_index.grep_handle ctx.ws_handle ~query ~max_matches:80 in
        let gen = short res.generation_digest in
        let lines = List.map (fun (m : Laccolith_index.grep_match) ->
          Printf.sprintf "%s:%d: %s" m.rel_path m.line_no m.line_text) res.matches in
        let stats = Printf.sprintf "%d matches in %d files%s" (List.length lines) res.files_scanned
          (if res.truncated then ", truncated" else "") in
        Ok (outcome `Search (Printf.sprintf "grep %S (%s)" (truncate_str 28 query) stats)
          ("  gen=" ^ gen ^ " · bounded max=80")
          (String.concat "\n" (lines @ [Printf.sprintf "[%s; gen=%s]" stats gen])))
    | Read (Outline rel) ->
        let path = Rel_path.to_string rel in
        let* r = read ctx path (256 * 1024) in
        let out = Laccolith_index.outline ~rel_path:path ~content:r.content in
        let body = match out.symbols with
          | [] -> Printf.sprintf "(no structural symbols extracted by %s)" out.producer
          | symbols -> symbols |> List.map (fun (s : Laccolith_index.symbol) ->
              Printf.sprintf "%4d | %-10s %s" s.line_no s.kind s.name) |> String.concat "\n" in
        Ok (outcome ~path `Search (Printf.sprintf "outline %s (%d symbols · %s)" path (List.length out.symbols) out.producer)
          ("  producer=" ^ out.producer) body)
    | Write _ | Run_command _ -> Error "Not a read-only tool" in
  match Result.bind call run with
  | Ok out -> out
  | Error msg ->
      let kind = match call with Ok (Read (Read_file _)) -> `Read | _ -> `Search in
      refused kind (name ^ " failed: " ^ msg)

type mode = Tool_registry.mode = Pipe | Pty
type repeat_policy = Further_edits of string | Exact_argv of mode * string list
                   | Invalidate_paths of string list | Once

type proposal = {
  digest : string;
  preimage : string;
  postimage : string;
  title : string;
  lines : string list;
  repeat : repeat_policy;
  apply : ?operation_id:string -> unit -> dispatch_outcome;
}

let run ?operation_id ctx mode command argv ~timeout_ms =
  match Tools.run_approved_argv ?operation_id ctx ~pty:(mode=Pty) ~argv ~timeout_ms
          ~inline_limit_bytes:8192 ~max_output_bytes:65536 with
  | Error e -> refused `Shell ("Command failed: " ^ tool_error_to_string e)
  | Ok cr ->
      let combined = cr.inline_stdout ^ (if cr.inline_stderr = "" then "" else "\n[stderr]\n" ^ cr.inline_stderr) in
      let spill = match cr.spilled_cas with Some d -> "Stored output  " ^ Content_digest.to_hex d | None -> "" in
      outcome ~display:(Captured {command; pty=mode=Pty; capture=cr})
        ~ok:(cr.exit_code=0 && not cr.timed_out && cr.cleanup_observed) `Shell
        (Printf.sprintf "run %s (exit=%d%s)" (truncate_str 36 command) cr.exit_code
           (if cr.timed_out then ", timed out" else ""))
        spill
        (Printf.sprintf "exit_code=%d timed_out=%b cleanup_observed=%b\n%s"
           cr.exit_code cr.timed_out cr.cleanup_observed combined)

let command_plan mode cmd =
  let* argv, repeat, note = match Shell_policy.parse cmd with
    | Simple_argv ([] | "" :: _) -> Error "empty executable"
    | Simple_argv argv ->
        let repeat = match Shell_policy.repeatable_argv cmd with
          | Some exact -> Exact_argv (mode,exact) | None -> Once in
        Ok (argv, repeat, "argv: " ^ String.concat " " (List.map (Printf.sprintf "%S") argv))
    | Unsafe_shell ((Empty_command | Invalid_control_character | Unclosed_quote) as reason) ->
        Error (Shell_policy.unsafe_reason_to_string reason)
    | Unsafe_shell reason ->
        Ok (["/bin/sh"; "-c"; cmd], Once, "/bin/sh -c · " ^ Shell_policy.unsafe_reason_to_string reason) in
  Ok (argv, repeat, ["$ " ^ cmd; note])

let edit_outcome path op = function
  | Error e -> refused ~path `Edit (op ^ " failed: " ^ tool_error_to_string e)
  | Ok (er : Tools.edit_result) ->
      let pre = short er.preimage_digest and post = short er.postimage_digest in
      outcome ~path `Edit
        (Printf.sprintf "%s %s (+%d/-%d · receipt %s)" op path er.lines_added er.lines_removed er.receipt_id)
        "/undo ready"
        (Printf.sprintf "%s applied to %s (+%d/-%d lines). Receipt: %s. Preimage: %s, Postimage: %s."
           op path er.lines_added er.lines_removed er.receipt_id pre post)

type transaction_edit = { path : string; old_text : string; new_text : string }

let parse_transaction_edits json =
  if String.length json > 1024 * 1024 then Error "transaction request exceeds 1 MiB" else
  try
    let rec unique = function
      | `Assoc fields ->
          let keys = List.map fst fields in
          List.length keys = List.length (List.sort_uniq String.compare keys)
          && List.for_all (fun (_,value) -> unique value) fields
      | `List values -> List.for_all unique values
      | _ -> true in
    match Yojson.Basic.from_string json with
    | `List edits when List.length edits > 0 && List.length edits <= 16 && unique (`List edits) ->
        let decode = function
          | `Assoc fields when List.sort compare (List.map fst fields) = ["new_text";"old_text";"path"] ->
              (match List.assoc "path" fields, List.assoc "old_text" fields, List.assoc "new_text" fields with
               | `String path, `String old_text, `String new_text
                 when String.is_valid_utf_8 path && String.is_valid_utf_8 old_text && String.is_valid_utf_8 new_text
                   && not (String.contains path '\000') && String.trim old_text <> "" ->
                     Ok {path; old_text; new_text}
               | _ -> Error "transaction fields must be valid strings and old_text must be nonempty")
          | _ -> Error "each transaction edit must have exactly path, old_text, and new_text" in
        let rec collect acc = function
          | [] -> Ok (List.rev acc)
          | item :: rest -> Result.bind (decode item) (fun edit -> collect (edit::acc) rest) in
        collect [] edits
    | `List [] -> Error "transaction must contain at least one edit"
    | `List _ -> Error "transaction must contain at most 16 unique-key edits"
    | _ -> Error "edits must be a JSON array"
  with Yojson.Json_error _ -> Error "malformed transaction JSON"

let transaction_error_to_string = function
  | Tools.Lock_unavailable -> "workspace lock unavailable"
  | Review_mismatch -> "transaction changed since review (stale basis)"
  | Empty_transaction -> "empty transaction"
  | Duplicate_target_path path -> "duplicate transaction target: " ^ path
  | Preflight_failed {rel_path;error} -> "preflight failed for " ^ rel_path ^ ": " ^ tool_error_to_string error
  | Commit_failed_rolled_back {failed_path;rolled_back;_} ->
      Printf.sprintf "commit failed at %s and rolled back %d edits" failed_path rolled_back
  | Rollback_conflict {failed_path;rollback_errors} ->
      Printf.sprintf "rollback conflict at %s; inspect %s" failed_path (String.concat ", " rollback_errors)

let transaction_preview edits =
  let lines prefix text = List.map (fun line -> prefix ^ line) (String.split_on_char '\n' text) in
  let preview = List.concat_map (fun edit ->
    ["--- " ^ edit.path] @ lines "- " edit.old_text @ ["+++ " ^ edit.path] @ lines "+ " edit.new_text) edits in
  if List.fold_left (fun n line -> n + String.length line + 1) 0 preview > 65536 then
    Error "combined transaction preview exceeds 64 KiB"
  else Ok preview

let prepare ?(timeouts=Agent_timeouts.defaults) (ctx : Tools.host_ctx) ~name ~arguments_json =
  let* call = decode ~name arguments_json in
  let checked_path path =
    let rel = Rel_path.to_string path in
    if Laccolith_index.protected_path rel then Error "invalid or protected path" else Ok rel in
  let receipt path pre =
    match Laccolith_store.recent_edit_receipts ctx.store ~session_id:ctx.session_id ~limit:1 with
    | [r] when r.rel_path=path && Content_digest.equal r.preimage_digest pre -> "Receipt " ^ r.id
    | _ -> "Receipt unavailable" in
  let hex s = Content_digest.to_hex (Content_digest.of_string s) in
  let lines prefix text = List.map (fun line -> prefix ^ line) (String.split_on_char '\n' text) in
  let plan ~title ~preview ~preimage ~postimage ~repeat install =
    let generation = ctx.generation and issued = Unix.gettimeofday () and used = ref false in
    let digest = hex (String.concat "\000" ["approval-v1"; Id.to_string ctx.workspace_id;
      ctx.session_id; name; arguments_json; preimage; postimage; string_of_int generation;
      Laccolith_store.fresh_id ctx.store ~prefix:"grant"]) in
    let apply ?operation_id () =
      let now = Unix.gettimeofday () in
      if !used || now < issued || now -. issued > 300. || ctx.generation <> generation then
        refused `Edit "approval expired or already consumed"
      else (
        used := true;
        let out = install operation_id digest in
        if out.ok && out.card_kind = `Edit then
          let detail = Printf.sprintf "%s\nBasis   %s\nResult  %s" (String.trim out.detail) preimage postimage in
          {out with display=Applied_patch preview; detail}
        else out) in
    let lines = title :: preview @ ["basis " ^ preimage; "result " ^ postimage] in
    Ok {digest; preimage; postimage; title; lines; repeat; apply} in
  match call with
  | Write (Edit_file {path; old_text; new_text}) ->
      let* path = checked_path path in
      let* r = read ctx path (512 * 1024) in
      let patch = Edit_patch.Search_replace {old_text;new_text;expected_occurrences=1} in
      let* resolved = Edit_patch.apply ~snapshot:r.content ~patch |> Result.map_error Edit_patch.error_to_string in
      let lease = Tools.lease_from_read ctx r.cap in
      plan ~title:(name ^ " · " ^ path) ~preview:(lines "- " old_text @ lines "+ " new_text)
        ~preimage:(Content_digest.to_hex resolved.preimage_digest)
        ~postimage:(Content_digest.to_hex resolved.postimage_digest) ~repeat:(Further_edits path)
        (fun operation_id _ -> Tools.edit_file ?operation_id ctx ~lease ~patch |> edit_outcome path "edit")
  | Write (Create_file {path; content}) ->
      let* path = checked_path path in
      plan ~title:(name ^ " · " ^ path) ~preview:(lines "+ " content)
        ~preimage:"none" ~postimage:(hex content) ~repeat:(Further_edits path)
        (fun operation_id _ -> Tools.create_file ?operation_id ctx ~rel_path:path ~content |> edit_outcome path "create")
  | Write (Delete_file rel) ->
      let* path = checked_path rel in
      let* r = read ctx path (512 * 1024) in
      plan ~title:(name ^ " · " ^ path) ~preview:(lines "- " r.content)
        ~preimage:(hex r.content) ~postimage:"absent" ~repeat:(Invalidate_paths [path])
        (fun operation_id _ -> match Tools.delete_file ?operation_id ~expected:r.content ctx ~rel_path:path with
          | Error e -> refused ~path `Edit ("delete_file failed: " ^ tool_error_to_string e)
          | Ok pre -> outcome ~path `Edit ("delete " ^ path) (receipt path pre ^ " · private recovery image pinned")
              (Printf.sprintf "Deleted %s (preimage digest %s)." path (short pre)))
  | Write (Move_file {src; dst}) ->
      let* src = checked_path src in
      let* dst = checked_path dst in
      let* r = read ctx src (512 * 1024) in
      let digest = hex r.content in
      plan ~title:(name ^ " · " ^ src ^ " → " ^ dst) ~preview:["- " ^ src; "+ " ^ dst]
        ~preimage:digest ~postimage:digest ~repeat:(Invalidate_paths [src;dst])
        (fun operation_id _ -> match Tools.move_file ?operation_id ~expected:r.content ctx ~src_rel:src ~dst_rel:dst with
          | Error e -> refused ~path:src `Edit ("move_file failed: " ^ tool_error_to_string e)
          | Ok pre -> outcome ~path:src `Edit ("move " ^ src ^ " → " ^ dst) (receipt src pre ^ " · atomic no-replace rename")
              (Printf.sprintf "Moved %s to %s (digest %s)." src dst (short pre)))
  | Write (Edit_files_transaction encoded) ->
      let* edits = parse_transaction_edits encoded in
      let* preview = transaction_preview edits in
      let requests = List.map (fun edit ->
        edit.path, Edit_patch.Search_replace {old_text=edit.old_text; new_text=edit.new_text;
                                              expected_occurrences=1}) edits in
      let* review = Tools.review_transaction ctx ~max_bytes:(512 * 1024) requests
        |> Result.map_error transaction_error_to_string in
      let pre, post = Tools.transaction_images review in
      let paths = List.map fst requests in
      plan ~title:(Printf.sprintf "edit_files_transaction · %d paths" (List.length paths))
        ~preview ~preimage:(Content_digest.to_hex pre) ~postimage:(Content_digest.to_hex post)
        ~repeat:(Invalidate_paths paths)
        (fun operation_id approval_digest ->
          match Tools.apply_transaction ?operation_id ~approval_digest ctx review with
          | Error error -> refused `Edit (transaction_error_to_string error)
          | Ok result ->
              let summary = Printf.sprintf "Committed transaction %s (%d files)" result.tx_id (List.length result.receipts) in
              outcome ~ok:true `Edit summary
                (String.concat "\n" (List.map2 (fun path (r : Tools.edit_result) ->
                  Printf.sprintf "%s · receipt %s" path r.receipt_id) paths result.receipts))
                (summary ^ ". " ^ String.concat " " (List.map (fun (r : Tools.edit_result) ->
                  Printf.sprintf "%s receipt=%s" r.receipt_id (short r.postimage_digest)) result.receipts)))
  | Run_command {command; mode} ->
      let* argv, repeat, preview = command_plan mode command in
      let title = name ^ " · " ^ Tool_registry.mode_name mode in
      let timeout_ms = timeouts.command_ms in
      let preview = preview @ [Printf.sprintf "Command timeout %d ms" timeout_ms] in
      plan ~title ~preview ~preimage:"none" ~postimage:"process" ~repeat
        (fun operation_id _ -> run ?operation_id ctx mode command argv ~timeout_ms)
  | Read _ -> Error "unknown approval operation"
