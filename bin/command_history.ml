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
        Process {stdout=safe capture.stdout; stderr=safe capture.stderr;
          pty; truncated=capture.truncated; exit_code=capture.exit_code;
          timed_out=capture.timed_out; cleanup=capture.cleanup_observed; duration_ms=capture.duration_ms} in
  {id; task_id; kind=(out.card_kind :> [ `Read | `Search | `Edit | `Shell | `Check ]); failed=not out.ok; file_uri; result;
   summary=prefix ^ summary; detail=String.trim (safe out.detail)}

let limits () : Store.retention =
  let value key default = match Sys.getenv_opt key with
    | None -> default
    | Some s -> (match int_of_string_opt s with Some n when n>=0 -> n
        | _ -> raise (Workspace_state.Unsafe_state ("Invalid " ^ key))) in
  {max_entries=value "LACCOLITH_HISTORY_ENTRIES" 500;
   max_bytes=value "LACCOLITH_HISTORY_BYTES" (32*1024*1024)}

let kinds = [`Read,"read"; `Search,"search"; `Shell,"process"; `Edit,"edit"; `Check,"check"]
let content = function
  | File s -> `List [`String "file";`String (safe s)]
  | Checks (ids,report) -> `List [`String "checks";`List (List.map (fun id -> `String id) ids);`String (safe report)]
  | Text s -> `List [`String "text";`String (safe s)]
  | Patch lines -> `List [`String "patch"; `String (safe (String.concat "\n" lines))]
  | Process r -> `Assoc ["stdout",`String (safe r.stdout); "stderr",`String (safe r.stderr);
      "pty",`Bool r.pty; "truncated",`Bool r.truncated; "exit_code",`Int r.exit_code;
      "cleanup",`Bool r.cleanup; "timed_out",`Bool r.timed_out; "duration_ms",`Int r.duration_ms]
  | Unavailable -> `Null

let decode = function
  | `List [`String "file";`String s] -> File s
  | `List [`String "text";`String s] -> Text s
  | `List [`String "checks";`List ids;`String report] -> Checks (List.map Json.Util.to_string ids, report)
  | `List [`String "patch";`String s] -> Patch (String.split_on_char '\n' s)
  | `Assoc _ as obj ->
      let open Json.Util in
      let flag k = member k obj |> to_bool and int k = member k obj |> to_int in
      Process {stdout=member "stdout" obj |> to_string; stderr=member "stderr" obj |> to_string;
        pty=flag "pty"; truncated=flag "truncated"; exit_code=int "exit_code"; cleanup=flag "cleanup";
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

let restore (ctx:Workspace_tools.host_ctx) =
  let store = ctx.store and session_id = ctx.session_id in
  Store.prune_inspections store (limits ());
  let lookup = Store.inspection_contents store in
  let entries = Store.read_journal store ~session_id in
  let receipts = lazy (Verification_log.summaries store entries) in
  let replayable id =
    let matching = List.filter (fun item -> Json.Util.member "receipt" item=`String id) (Lazy.force receipts) in
    match matching with
    | [item] -> Json.Util.member "replay" item=`String "consistent"
    | _ -> false in
  let decoded = Hashtbl.create 32 in
  let observation ~id ~digest =
    match lookup ~id ~digest with
    | None -> Unavailable
    | Some text ->
        match Hashtbl.find_opt decoded digest with
        | Some result -> result
        | None ->
            let result = decode (Json.from_string text) in
            Hashtbl.add decoded digest result;
            result in
  let read (e:Store.journal_entry) =
    let open Json.Util in
    let obj = Json.from_string e.payload in
    let str k = member k obj |> to_string in
    let id = str "id" and digest = str "digest" in
    let kind = List.assoc (str "kind") (List.map (fun (k,v) -> v,k) kinds) in
    let task_id = member "task" obj |> to_int_option in
    let result = observation ~id ~digest in
    let result,detail = match kind,result with
      | `Check,Checks (ids,_) when ids<>[] && List.for_all replayable ids ->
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
