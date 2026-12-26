open Laccolith_core
open Laccolith_core.Types

type risk_class =
  | Read_only
  | Write_workspace
  | Process_exec

type dispatch_outcome = {
  ok : bool;
  summary : string;
  detail : string;
  output_for_model : string;
  card_kind : [ `Read | `Search | `Edit | `Shell ];
  target_rel_path : string option;
}

let classify_risk = function
  | "read_file" | "glob" | "grep" | "outline" -> Read_only
  | "edit_file" -> Write_workspace
  | "run_command" -> Process_exec
  | _ -> Process_exec

let extract_json_string key json =
  let pat = Printf.sprintf {|"%s"|} key in
  let plen = String.length pat in
  let jlen = String.length json in
  let rec find i =
    if i + plen > jlen then None
    else if String.sub json i plen = pat then
      let rec skip_ws j =
        if
          j < jlen
          && (json.[j] = ' ' || json.[j] = '\t' || json.[j] = '\n'
            || json.[j] = '\r' || json.[j] = ':')
        then skip_ws (j + 1)
        else j
      in
      let start = skip_ws (i + plen) in
      if start < jlen && json.[start] = '"' then
        let buf = Buffer.create 64 in
        let rec read j =
          if j >= jlen then None
          else
            match json.[j] with
            | '"' -> Some (Buffer.contents buf)
            | '\\' when j + 1 < jlen -> (
                match json.[j + 1] with
                | 'n' ->
                    Buffer.add_char buf '\n';
                    read (j + 2)
                | 't' ->
                    Buffer.add_char buf '\t';
                    read (j + 2)
                | 'r' ->
                    Buffer.add_char buf '\r';
                    read (j + 2)
                | '"' ->
                    Buffer.add_char buf '"';
                    read (j + 2)
                | '\\' ->
                    Buffer.add_char buf '\\';
                    read (j + 2)
                | c ->
                    Buffer.add_char buf c;
                    read (j + 2))
            | c ->
                Buffer.add_char buf c;
                read (j + 1)
        in
        read (start + 1)
      else find (i + 1)
    else find (i + 1)
  in
  find 0

let truncate_str max_len s =
  if String.length s <= max_len then s
  else String.sub s 0 max_len ^ "…"

let tool_error_to_string (e : Workspace_tools.tool_error) =
  match e with
  | Sys_error se -> Laccolith_sys.error_to_string se
  | Path_error pe -> Rel_path.error_to_string pe
  | Edit_error ee -> Edit_patch.error_to_string ee
  | Stale_basis -> "file changed since read (stale basis)"
  | Revoked_lease -> "edit lease was revoked"
  | No_edit_to_undo -> "no edit to undo"
  | External_modification_conflict -> "external modification conflict"
  | Missing_cas_preimage -> "missing CAS preimage"
  | Approval_required reason -> "approval required: " ^ reason

let preview_for_approval ~name ~arguments_json =
  match name with
  | "edit_file" ->
      let path = Option.value ~default:"<unknown>" (extract_json_string "path" arguments_json) in
      let old_text = Option.value ~default:"" (extract_json_string "old_text" arguments_json) in
      let new_text = Option.value ~default:"" (extract_json_string "new_text" arguments_json) in
      let old_lines =
        String.split_on_char '\n' old_text
        |> List.filteri (fun i _ -> i < 3)
        |> List.map (fun l -> "- " ^ truncate_str 68 l)
      in
      let new_lines =
        String.split_on_char '\n' new_text
        |> List.filteri (fun i _ -> i < 3)
        |> List.map (fun l -> "+ " ^ truncate_str 68 l)
      in
      ("edit_file · " ^ path, old_lines @ new_lines)
  | "run_command" ->
      let cmd = Option.value ~default:"" (extract_json_string "command" arguments_json) in
      let policy_note =
        match Shell_policy.parse cmd with
        | Simple_argv argv ->
            Printf.sprintf "AST: simple argv (%s)"
              (String.concat " " (List.filteri (fun i _ -> i < 3) argv))
        | Unsafe_shell reason ->
            "AST: compound/unsafe (" ^ Shell_policy.unsafe_reason_to_string reason ^ ")"
      in
      ("run_command", [ "$ " ^ truncate_str 72 cmd; policy_note ])
  | other ->
      (other, [ truncate_str 72 arguments_json ])

let suggested_allow_rule ~name ~arguments_json =
  if name <> "run_command" then None
  else
    match extract_json_string "command" arguments_json with
    | None -> None
    | Some cmd -> (
        match Shell_policy.parse cmd with
        | Simple_argv (exe :: sub :: _) -> Some { Shell_policy.argv_prefix = [ exe; sub ] }
        | Simple_argv [ exe ] -> Some { Shell_policy.argv_prefix = [ exe ] }
        | _ -> None)

let execute ?(explicitly_approved = false) (ctx : Workspace_tools.host_ctx)
    ~allow_rules ~name ~arguments_json =
  match name with
  | "read_file" -> (
      let path = Option.value ~default:"" (extract_json_string "path" arguments_json) in
      match Workspace_tools.read_file ctx ~rel_path:path ~max_bytes:(256 * 1024) with
      | Error e ->
          let msg = tool_error_to_string e in
          {
            ok = false;
            summary = Printf.sprintf "read %s (error)" path;
            detail = "  " ^ msg;
            output_for_model = "Error reading file: " ^ msg;
            card_kind = `Read;
            target_rel_path = Some path;
          }
      | Ok r ->
          let lines = String.split_on_char '\n' r.content in
          let n_lines = List.length lines in
          let bytes = String.length r.content in
          let hex = String.sub (Content_digest.to_hex (Capability.read_digest r.cap)) 0 12 in
          let numbered =
            lines
            |> List.mapi (fun i l -> Printf.sprintf "%4d | %s" (i + 1) l)
            |> String.concat "\n"
          in
          let bounded =
            if String.length numbered > 16000 then
              String.sub numbered 0 16000
              ^ Printf.sprintf "\n... [truncated; %d total lines, %d bytes]" n_lines bytes
            else numbered
          in
          {
            ok = true;
            summary = Printf.sprintf "read %s (%d lines, %dB)" path n_lines bytes;
            detail = Printf.sprintf "  digest=%s · cap minted (gen %d)" hex ctx.generation;
            output_for_model = bounded;
            card_kind = `Read;
            target_rel_path = Some path;
          })
  | "glob" ->
      let pattern = extract_json_string "pattern" arguments_json in
      let files, truncated =
        Laccolith_index.list_files ~root:ctx.workspace_root ?pattern ~max_files:200 ()
      in
      let count = List.length files in
      let pat_label = Option.value ~default:"*" pattern in
      let body =
        if files = [] then "(no matching files)"
        else
          String.concat "\n" files
          ^ if truncated then "\n... [truncated at 200 files]" else ""
      in
      {
        ok = true;
        summary =
          Printf.sprintf "glob %s (%d files%s)" pat_label count
            (if truncated then ", truncated" else "");
        detail = Printf.sprintf "  .gitignore-aware · root=%s" ctx.workspace_root;
        output_for_model = body;
        card_kind = `Search;
        target_rel_path = None;
      }
  | "grep" ->
      let query = Option.value ~default:"" (extract_json_string "query" arguments_json) in
      let res =
        Laccolith_index.grep ~root:ctx.workspace_root ~query ~max_matches:80
      in
      let n = List.length res.matches in
      let gen_hex = String.sub (Content_digest.to_hex res.generation_digest) 0 12 in
      let lines =
        List.map
          (fun (m : Laccolith_index.grep_match) ->
            Printf.sprintf "%s:%d: %s" m.rel_path m.line_no m.line_text)
          res.matches
      in
      let body =
        if lines = [] then
          Printf.sprintf "(0 matches across %d files; gen=%s)" res.files_scanned gen_hex
        else
          String.concat "\n" lines
          ^
          if res.truncated then
            Printf.sprintf "\n... [truncated at %d matches; scanned %d files; gen=%s]"
              n res.files_scanned gen_hex
          else
            Printf.sprintf "\n[%d matches across %d files; gen=%s]" n res.files_scanned gen_hex
      in
      {
        ok = true;
        summary =
          Printf.sprintf "grep %S (%d matches in %d files%s)"
            (truncate_str 28 query) n res.files_scanned
            (if res.truncated then ", truncated" else "");
        detail = Printf.sprintf "  gen=%s · bounded max=80" gen_hex;
        output_for_model = body;
        card_kind = `Search;
        target_rel_path = None;
      }
  | "outline" -> (
      let path = Option.value ~default:"" (extract_json_string "path" arguments_json) in
      match Workspace_tools.read_file ctx ~rel_path:path ~max_bytes:(256 * 1024) with
      | Error e ->
          let msg = tool_error_to_string e in
          {
            ok = false;
            summary = Printf.sprintf "outline %s (error)" path;
            detail = "  " ^ msg;
            output_for_model = "Error reading file for outline: " ^ msg;
            card_kind = `Search;
            target_rel_path = Some path;
          }
      | Ok r ->
          let out = Laccolith_index.outline ~rel_path:path ~content:r.content in
          let n = List.length out.symbols in
          let body =
            if n = 0 then
              Printf.sprintf "(no structural symbols extracted by %s)" out.producer
            else
              out.symbols
              |> List.map (fun (s : Laccolith_index.symbol) ->
                     Printf.sprintf "%4d | %-10s %s" s.line_no s.kind s.name)
              |> String.concat "\n"
          in
          {
            ok = true;
            summary = Printf.sprintf "outline %s (%d symbols · %s)" path n out.producer;
            detail = Printf.sprintf "  producer=%s" out.producer;
            output_for_model = body;
            card_kind = `Search;
            target_rel_path = Some path;
          })
  | "edit_file" -> (
      let path = Option.value ~default:"" (extract_json_string "path" arguments_json) in
      let old_text = Option.value ~default:"" (extract_json_string "old_text" arguments_json) in
      let new_text = Option.value ~default:"" (extract_json_string "new_text" arguments_json) in
      match Workspace_tools.read_file ctx ~rel_path:path ~max_bytes:(512 * 1024) with
      | Error e ->
          let msg = tool_error_to_string e in
          {
            ok = false;
            summary = Printf.sprintf "edit %s (read failed)" path;
            detail = "  " ^ msg;
            output_for_model = "Error before edit: " ^ msg;
            card_kind = `Edit;
            target_rel_path = Some path;
          }
      | Ok r -> (
          let lease =
            Capability.Host_mint.issue_edit_lease
              ~workspace:(Capability.read_workspace r.cap)
              ~path:(Capability.read_path r.cap)
              ~basis:(Capability.read_digest r.cap)
              ~run:(Id.run ctx.session_id)
              ~generation:(Capability.read_generation r.cap)
          in
          let patch =
            Edit_patch.Search_replace
              { old_text; new_text; expected_occurrences = 1 }
          in
          match Workspace_tools.edit_file ctx ~lease ~patch with
          | Error e ->
              let msg = tool_error_to_string e in
              {
                ok = false;
                summary = Printf.sprintf "edit %s (failed)" path;
                detail = "  " ^ msg;
                output_for_model = "Edit failed: " ^ msg;
                card_kind = `Edit;
                target_rel_path = Some path;
              }
          | Ok er ->
              let pre_hex = String.sub (Content_digest.to_hex er.preimage_digest) 0 10 in
              let post_hex = String.sub (Content_digest.to_hex er.postimage_digest) 0 10 in
              {
                ok = true;
                summary =
                  Printf.sprintf "edit %s (+%d/-%d · receipt %s)" path
                    er.lines_added er.lines_removed er.receipt_id;
                detail =
                  Printf.sprintf "  pre=%s → post=%s · /undo ready" pre_hex post_hex;
                output_for_model =
                  Printf.sprintf
                    "Edit applied to %s (+%d/-%d lines). Receipt: %s. Preimage: %s, Postimage: %s."
                    path er.lines_added er.lines_removed er.receipt_id pre_hex post_hex;
                card_kind = `Edit;
                target_rel_path = Some path;
              }))
  | "run_command" -> (
      let cmd = Option.value ~default:"" (extract_json_string "command" arguments_json) in
      let effective_rules =
        if explicitly_approved then
          match Shell_policy.parse cmd with
          | Simple_argv argv -> { Shell_policy.argv_prefix = argv } :: allow_rules
          | Unsafe_shell _ -> allow_rules
        else allow_rules
      in
      match
        Workspace_tools.run_command ctx ~allow_rules:effective_rules ~command:cmd
          ~timeout_ms:30000 ~inline_limit_bytes:8192 ~max_output_bytes:65536
      with
      | Ok cr ->
          let combined =
            (if cr.inline_stdout <> "" then cr.inline_stdout else "")
            ^ (if cr.inline_stderr <> "" then "\n[stderr]\n" ^ cr.inline_stderr else "")
          in
          let spill_note =
            match cr.spilled_cas with
            | Some d ->
                Printf.sprintf " · cas=%s"
                  (String.sub (Content_digest.to_hex d) 0 10)
            | None -> ""
          in
          {
            ok = cr.exit_code = 0 && not cr.timed_out;
            summary =
              Printf.sprintf "run %s (exit=%d%s)" (truncate_str 36 cmd) cr.exit_code
                (if cr.timed_out then ", timed out" else "");
            detail =
              Printf.sprintf "  cleanup_observed=%b%s" cr.cleanup_observed spill_note;
            output_for_model =
              Printf.sprintf "exit_code=%d timed_out=%b cleanup_observed=%b\n%s"
                cr.exit_code cr.timed_out cr.cleanup_observed combined;
            card_kind = `Shell;
            target_rel_path = None;
          }
      | Error (Approval_required _ as e) when explicitly_approved -> (
          (* User explicitly approved a compound shell command once *)
          match
            Laccolith_sys.Proc.run ~cwd:ctx.workspace_root
              ~argv:[| "/bin/sh"; "-c"; cmd |]
              ~timeout_ms:30000 ~max_output_bytes:65536
          with
          | Ok pr ->
              let out_clean = Laccolith_store.redact_secrets pr.stdout in
              let err_clean = Laccolith_store.redact_secrets pr.stderr in
              let combined =
                (if out_clean <> "" then out_clean else "")
                ^ (if err_clean <> "" then "\n[stderr]\n" ^ err_clean else "")
              in
              {
                ok = pr.exit_code = 0 && not pr.timed_out;
                summary =
                  Printf.sprintf "run %s (exit=%d, shell)" (truncate_str 32 cmd)
                    pr.exit_code;
                detail = Printf.sprintf "  cleanup_observed=%b" pr.cleanup_observed;
                output_for_model =
                  Printf.sprintf "exit_code=%d timed_out=%b cleanup_observed=%b\n%s"
                    pr.exit_code pr.timed_out pr.cleanup_observed
                    (truncate_str 8192 combined);
                card_kind = `Shell;
                target_rel_path = None;
              }
          | Error se ->
              let msg = Laccolith_sys.error_to_string se in
              {
                ok = false;
                summary = Printf.sprintf "run %s (error)" (truncate_str 36 cmd);
                detail = "  " ^ msg;
                output_for_model =
                  Printf.sprintf "Command failed (%s): %s" (tool_error_to_string e) msg;
                card_kind = `Shell;
                target_rel_path = None;
              })
      | Error e ->
          let msg = tool_error_to_string e in
          {
            ok = false;
            summary = Printf.sprintf "run %s (blocked)" (truncate_str 36 cmd);
            detail = "  " ^ msg;
            output_for_model = "Command blocked: " ^ msg;
            card_kind = `Shell;
            target_rel_path = None;
          })
  | other ->
      {
        ok = false;
        summary = "unknown tool: " ^ other;
        detail = "  not registered in host tool dispatch";
        output_for_model = "Unknown tool: " ^ other;
        card_kind = `Shell;
        target_rel_path = None;
      }
