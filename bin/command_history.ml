open Laccolith_tui.Tui_model
open Laccolith_host

let safe = Disclosure_policy.text

module Store = Laccolith_store
module Json = Yojson.Basic
module Digest = Laccolith_core.Types.Content_digest

let current_task plan = Option.map (fun (t:Tasks.task) -> t.id) (Tasks.active plan)
let of_outcome ~task_id ~id ~file_uri ~prefix (out : Tool_dispatch.dispatch_outcome) =
  let summary = match out.display with
    | Captured {command;capture;_} ->
        Printf.sprintf "run %s (exit=%d%s)" (safe command) capture.exit_code
          (if capture.cancelled then ", cancelled" else if capture.timed_out then ", timed out" else "")
    | _ -> safe out.summary in
  let result = match out.display with
    | Read_contents content -> File (safe content)
    | Model_result -> Text (safe out.output_for_model)
    | Applied_patch lines ->
        (* Redact the whole block before splitting so multiline keys stay hidden. *)
        let text = safe (String.concat "\n" lines) in
        Patch (String.split_on_char '\n' text)
    | Captured {capture; pty; _} ->
        let metadata = {launch=Laccolith_sys.Proc.launch_name capture.launch;
          cancelled=capture.cancelled; capture_error=capture.capture_error;
          stdout_omitted=capture.stdout_omitted; stderr_omitted=capture.stderr_omitted;
          preview_stdout_omitted=String.length capture.stdout - String.length capture.inline_stdout;
          preview_stderr_omitted=String.length capture.stderr - String.length capture.inline_stderr;
          spill=Option.fold ~none:Inline ~some:(fun digest -> Retained digest) capture.spilled_cas} in
        Process {stdout=safe capture.stdout; stderr=safe capture.stderr;
          metadata=Some metadata; pty; truncated=capture.truncated; exit_code=capture.exit_code;
          timed_out=capture.timed_out; cleanup=capture.cleanup_observed; duration_ms=capture.duration_ms} in
  let detail = match result with Process _ -> "" | _ -> String.trim (safe out.detail) in
  {id; task_id; kind=(out.card_kind :> [ `Read | `Search | `Edit | `Shell | `Check ]); failed=not out.ok; file_uri; result;
   summary=prefix ^ summary; detail}

let limits () : Store.retention =
  let value key default = match Sys.getenv_opt key with
    | None -> default
    | Some s -> (match int_of_string_opt s with Some n when n>=0 -> n
        | _ -> raise (Workspace_state.Unsafe_state ("Invalid " ^ key))) in
  {max_entries=value "LACCOLITH_HISTORY_ENTRIES" 500;
   max_bytes=value "LACCOLITH_HISTORY_BYTES" (32*1024*1024)}

let kinds = [`Read,"read"; `Search,"search"; `Shell,"process"; `Edit,"edit"; `Check,"check"]

(* Loss counters describe two different byte sequences. Only the native
   counters refer to raw output. Preview counts are after filtering. *)
let metadata_fields (m:process_metadata) =
  let digest = match m.spill with
    | Inline -> `Null | Retained d | Lost d -> `String (Digest.to_hex d) in
  ["launch",`String m.launch; "cancelled",`Bool m.cancelled;
   "capture_error",`Bool m.capture_error; "stdout_omitted",`Int m.stdout_omitted;
   "stderr_omitted",`Int m.stderr_omitted; "preview_stdout_omitted",`Int m.preview_stdout_omitted;
   "preview_stderr_omitted",`Int m.preview_stderr_omitted; "redacted_cas",digest]

let content = function
  | File s -> `List [`String "file";`String (safe s)]
  | Checks (ids,report) -> `List [`String "checks";`List (List.map (fun id -> `String id) ids);`String (safe report)]
  | Text s -> `List [`String "text";`String (safe s)]
  | Patch lines -> `List [`String "patch"; `String (safe (String.concat "\n" lines))]
  | Process r -> `Assoc ["stdout",`String (safe r.stdout); "stderr",`String (safe r.stderr);
      "pty",`Bool r.pty; "truncated",`Bool r.truncated; "exit_code",`Int r.exit_code;
      "cleanup",`Bool r.cleanup; "timed_out",`Bool r.timed_out; "duration_ms",`Int r.duration_ms;
      "capture_v1",Option.fold ~none:`Null ~some:(fun m -> `Assoc (metadata_fields m)) r.metadata]
  | Unavailable -> `Null

let decode_metadata store ~stdout ~stderr ~truncated fields =
  let open Json.Util in
  let flag k = member k fields |> to_bool in
  let count k = let n = member k fields |> to_int in if n<0 then raise Exit else n in
  let launch = member "launch" fields |> to_string in
  if Option.is_none (Laccolith_sys.Proc.launch_of_name launch) then raise Exit;
  let stdout_omitted=count "stdout_omitted" and stderr_omitted=count "stderr_omitted" in
  let preview_stdout_omitted=count "preview_stdout_omitted" and preview_stderr_omitted=count "preview_stderr_omitted" in
  let clipped = preview_stdout_omitted<>0 || preview_stderr_omitted<>0 in
  if (not truncated && (stdout_omitted<>0 || stderr_omitted<>0)) ||
     preview_stdout_omitted>String.length stdout || preview_stderr_omitted>String.length stderr then raise Exit;
  let spill = match member "redacted_cas" fields with
    | `Null when not clipped -> Inline
    | `String hex when clipped ->
        let digest = match Digest.of_hex hex with Ok d -> d | Error _ -> raise Exit in
        let expected = Laccolith_core.Disclosure.captured_streams ~stdout ~stderr |> safe in
        if Store.get_cas store ~digest = Some expected then Retained digest else Lost digest
    | _ -> raise Exit in
  let metadata = {launch; cancelled=flag "cancelled"; capture_error=flag "capture_error";
    stdout_omitted;stderr_omitted;preview_stdout_omitted;preview_stderr_omitted;spill} in
  if fields<>`Assoc (metadata_fields metadata) then raise Exit;
  metadata

let decode store = function
  | `List [`String "file";`String s] -> File s
  | `List [`String "text";`String s] -> Text s
  | `List [`String "checks";`List ids;`String report] -> Checks (List.map Json.Util.to_string ids, report)
  | `List [`String "patch";`String s] -> Patch (String.split_on_char '\n' s)
  | `Assoc _ as obj ->
      let open Json.Util in
      let flag k = member k obj |> to_bool and int k = member k obj |> to_int in
      let stdout=member "stdout" obj |> to_string and stderr=member "stderr" obj |> to_string in
      let truncated=flag "truncated" in
      let metadata = match member "capture_v1" obj with
        | `Null -> None (* Historical captures have no launch or omission counts. *)
        | fields -> Some (decode_metadata store ~stdout ~stderr ~truncated fields) in
      Process {stdout;stderr;metadata;
        pty=flag "pty"; truncated; exit_code=int "exit_code"; cleanup=flag "cleanup";
        timed_out=flag "timed_out"; duration_ms=int "duration_ms"}
  | _ -> Unavailable

let record (ctx:Workspace_tools.host_ctx) ~events (card:tool_card) =
  let content = Json.to_string (content card.result) in
  let digest = Digest.(to_hex (of_string content)) in
  let metadata = Json.to_string (`Assoc [
    "id",`String card.id; "kind",`String (List.assoc card.kind kinds);
    "task",Option.fold ~none:`Null ~some:(fun n -> `Int n) card.task_id;
    "summary",`String (safe card.summary); "detail",`String (safe card.detail);
    "failed",`Bool card.failed; "digest",`String digest]) in
  Store.append_inspection ctx.store ~session_id:ctx.session_id ~events ~id:card.id ~metadata
    ~content ~limits:(limits ())

let local (ctx:Workspace_tools.host_ctx) plan (card:tool_card) =
  let card = {card with task_id=current_task plan;id=Store.fresh_id ctx.store ~prefix:"local"} in
  (* Local argv can contain arbitrary private data. Persist the observation,
     without copying shell source into the audit log. *)
  let stored = match card.kind,card.result with
    | `Shell, Process r ->
        {card with summary=Printf.sprintf "Local command · exit=%d · %d ms" r.exit_code r.duration_ms}
    | `Shell, _ -> {card with summary="Local command"}
    | _ -> card in
  record ctx ~events:[] stored;
  card

let reader store =
  let lookup = lazy (Store.inspection_contents store) in
  let decoded = Hashtbl.create 32 in
  fun ~id ~digest ->
    match Lazy.force lookup ~id ~digest with
    | None -> Unavailable
    | Some text ->
        match Hashtbl.find_opt decoded digest with
        | Some result -> result
        | None ->
            let result = try decode store (Json.from_string text) with
              | Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> Unavailable in
            Hashtbl.add decoded digest result;
            result

(* Inspection is read-only. Do not prune or recover discarded bodies from a
   separate evidence CAS, and never include argv or captured bytes here. *)
let command_outputs store entries =
  let observation = reader store in
  List.filter_map (fun (row:Store.journal_entry) ->
    if row.kind<>"observation.v1" then None else
    let open Json.Util in
    try
      let obj = Json.from_string row.payload in
      if member "kind" obj<>`String "process" then None else
      let id = member "id" obj |> to_string and digest = member "digest" obj |> to_string in
      let status,fields = match observation ~id ~digest with
        | Process r ->
            let extra = match r.metadata with
              | None -> ["launch",`Null; "spill_status",`String "unknown"]
              | Some m ->
                  let state = match m.spill with Inline -> "inline" | Lost _ -> "unavailable" | Retained _ -> "available" in
                  ("spill_status",`String state)::metadata_fields m in
            "retained",["exit_code",`Int r.exit_code; "timed_out",`Bool r.timed_out;
              "cleanup_observed",`Bool r.cleanup; "truncated",`Bool r.truncated] @ extra
        | Unavailable -> "unavailable",[]
        | _ -> "not_captured",[] in
      Some (`Assoc (("id",`String id)::("status",`String status)::fields))
    with Yojson.Json_error _ | Type_error _ -> None) entries

let restore (ctx:Workspace_tools.host_ctx) =
  let store = ctx.store and session_id = ctx.session_id in
  Store.prune_inspections store (limits ());
  let entries = Store.read_journal store ~session_id in
  let report = lazy (Verification_log.report store entries) in
  let observation = reader store in
  let read (e:Store.journal_entry) =
    let open Json.Util in
    let obj = Json.from_string e.payload in
    let str k = member k obj |> to_string in
    let id = str "id" and digest = str "digest" in
    let kind = List.assoc (str "kind") (List.map (fun (k,v) -> v,k) kinds) in
    let task_id = member "task" obj |> to_int_option in
    let result = observation ~id ~digest in
    let result,detail = match kind,result with
      | `Check,Checks (ids,_) when (Lazy.force report).replayable ids ->
          result,"Historical receipts · replay consistent"
      | `Check,_ -> Unavailable,"Incomplete check record"
      | _,Unavailable -> Unavailable,"Missing, expired or damaged capture"
      | _ -> result, (match str "detail" with
          | "" -> "Recorded result" | text -> "Recorded result\n" ^ text) in
    {id;kind;task_id;result;summary=str "summary";file_uri=None;failed=(member "failed" obj |> to_bool) || (kind=`Check && result=Unavailable);
      detail} in
  let legacy e = match Session_history.exchange e with
    | Tool_exchange {call_id;tool_name;arguments;result} ->
        let kind = match Tool_dispatch.classify_risk tool_name with
          | Process_exec -> `Shell | Write_workspace -> `Edit
          | Read_only -> if tool_name="read_file" then `Read else `Search in
        let target = Tool_dispatch.extract_json_string (if kind=`Shell then "command" else "path") arguments in
        let summary = tool_name ^ Option.fold ~none:"" ~some:(fun s -> " " ^ s) target in
        {id=Laccolith_core.Types.Id.to_string call_id;kind;task_id=None;summary=safe summary;
         detail="Legacy result · full capture unavailable";result=Text (safe result);
         failed=String.starts_with ~prefix:"Denied:" result;file_uri=None}
    | _ -> assert false in
  let recorded = Hashtbl.create 32 in
  List.iter (fun (e:Store.journal_entry) ->
    if e.kind="observation.v1" then
      Option.iter (fun id -> Hashtbl.replace recorded id ())
        (Tool_dispatch.extract_json_string "id" e.payload)) entries;
  entries |> List.filter_map (fun (e:Store.journal_entry) ->
    match e.kind with
    | "observation.v1" ->
        (try Some (read e) with Not_found | Yojson.Json_error _ | Json.Util.Type_error _ ->
          Some {id=string_of_int e.seq;kind=`Search;task_id=None;summary="Invalid observation";
            detail="Incomplete record"; failed=true;file_uri=None;result=Unavailable})
    | "tool_exchange" when Tool_dispatch.extract_json_string "tool" e.payload<>Some "update_plan" ->
        (match Tool_dispatch.extract_json_string "observation" e.payload with
         | None -> Some (legacy e)
         | Some id when Hashtbl.mem recorded id -> None
         | Some id -> Some {(legacy e) with id;result=Unavailable;detail="Missing observation"})
    | _ -> None)
