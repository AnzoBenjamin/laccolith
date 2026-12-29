open Laccolith_core
open Types

let checks = ref 0
let check label condition =
  if not condition then failwith label;
  incr checks

let current = Content_digest.of_string "current"
let stale = Content_digest.of_string "stale"
let receipt : Evidence.receipt =
  { id = Id.receipt "r1"; engine = "compiler"; scope = "project";
    binding=Some {claim=Id.claim "build";purpose=Build;covered=["target"]}; coverage=Not_applicable;
    level = Verified; verdict = Passed; postimage_digest = current;
    skipped_inputs = 0; revoked = false; cleanup_observed = true }

let evidence_table () =
  let open Evidence in
  let decide receipts =
    reduce ~required_level:Verified ~current_postimage_digest:current ~receipts
  in
  (* The rows and columns use the same ordered list of verdicts. The table
     is independent of the reducer's branches, including precedence ties. *)
  let verdicts : verdict array =
    [| Passed; Failed; Skipped; Unavailable; Cancelled; Uncertain |]
  in
  let table : status array array =
    [| [| Satisfied; Contradicted; Incomplete; Unavailable; Cancelled; Uncertain |];
       [| Contradicted; Blocked; Blocked; Blocked; Blocked; Blocked |];
       [| Incomplete; Blocked; Incomplete; Unavailable; Cancelled; Uncertain |];
       [| Unavailable; Blocked; Unavailable; Unavailable; Cancelled; Uncertain |];
       [| Cancelled; Blocked; Cancelled; Cancelled; Cancelled; Uncertain |];
       [| Uncertain; Blocked; Uncertain; Uncertain; Uncertain; Uncertain |] |]
  in
  Array.iteri
    (fun i a ->
      Array.iteri
        (fun j b ->
          let ra = { receipt with verdict = a } in
          let rb = { receipt with id = Id.receipt "r2"; verdict = b } in
          let result = decide [ra; rb] in
          check (Printf.sprintf "decision table row %d column %d" i j)
            (result.status = table.(i).(j));
          check "receipt permutation invariant" (result = decide [rb; ra]);
          check "duplicate rows add no support" (result = decide [ra; rb; ra]))
        verdicts)
    verdicts;
  let levels = [Unverified; Observed; Validated; Reviewed; Verified] in
  let bits = [true; false] in
  let each list f = List.iter f list in
  let ( let* ) = each in
  let* level = levels in
  let* verdict = Array.to_list verdicts in
  let* postimage_digest = [current; stale] in
  let* cleanup_observed = bits in
  let* revoked = bits in
  let* skipped_inputs = [-1; 0; 1] in
  let r = {receipt with level; verdict; postimage_digest; cleanup_observed;
                        revoked; skipped_inputs} in
  let result = decide [r] in
  let supports =
    level = Verified && verdict = Passed && cleanup_observed
    && not revoked && skipped_inputs = 0 && Content_digest.equal postimage_digest current
  in
  check "only a complete and current pass can verify"
    ((result.status = Satisfied) = supports
     && (result.achieved_level = Verified) = supports
     && (result.supporting_receipts <> []) = supports);
  if skipped_inputs >= 0 then
    check "receipt codec round trip"
      (Journal_codec.decode_receipt (Journal_codec.encode_receipt r) = Ok r)

let scoped_claim () =
  let open Evidence in
  let claim = {claim_id = Id.claim "build"; required_level = Verified;
               required_purpose=Build; required_obligations=["target"];
               required_engine = "compiler"; required_scope = "project"} in
  let status receipts =
    (reduce_claim ~claim ~current_postimage_digest:current ~receipts).status
  in
  check "matching scope and engine" (status [receipt] = Satisfied);
  let binding = Option.get receipt.binding in
  check "claim identity is mandatory" (status [{receipt with binding=Some {binding with claim=Id.claim "other"}}] = Incomplete);
  let review = {receipt with id=Id.receipt "review"; binding=Some {binding with purpose=Review}; level=Reviewed} in
  check "a review cannot validate a build" (status [review] = Incomplete);
  List.iter (fun other ->
    check "filtering by purpose cannot hide two bodies for the same receipt ID"
      (status [receipt;other]=Incomplete && status [other;receipt]=Incomplete);
    check "unrelated receipts remain independent"
      (status [receipt;{other with id=Id.receipt "elsewhere"}]=Satisfied))
    [{review with id=receipt.id}; {receipt with scope="other"}; {receipt with engine="unrelated"};
     {receipt with binding=None}; {receipt with binding=Some {binding with claim=Id.claim "other"}}];
  List.iter (fun rows -> check "review cannot contradict failed build" (status rows = Blocked))
    [[{receipt with verdict=Failed};review];[review;{receipt with verdict=Failed}]];
  check "missing obligations cannot pass" (status [{receipt with binding=Some {binding with covered=["other"]}}]=Incomplete);
  check "legacy receipts stay readable and unbound"
    (let old = {receipt with binding=None} in
     Journal_codec.decode_receipt (Journal_codec.encode_receipt old)=Ok old && status [old]=Incomplete);
  let full = {claim with required_obligations=["target";"lint"]} in
  let second = {receipt with id=Id.receipt "r2";binding=Some {binding with covered=["lint"]}} in
  let decide receipts = reduce_claim ~claim:full ~current_postimage_digest:current ~receipts in
  check "obligations require independent fresh links"
    ((decide [receipt]).status=Incomplete && (decide [receipt;second]).status=Satisfied &&
     (decide [second;receipt])=(decide [receipt;second]) &&
     (decide [receipt;{second with postimage_digest=stale}]).status=Incomplete);
  let reused = {second with id=receipt.id} in
  List.iter (fun receipts -> check "one ID cannot represent two different receipts"
    ((decide receipts).status=Incomplete && (decide receipts).supporting_receipts=[]))
    [[receipt;reused]; [reused;receipt]; [receipt;receipt;reused]];
  let cases = {claim with required_purpose=Test;required_level=Validated} in
  let test coverage = reduce_claim ~claim:cases ~current_postimage_digest:current
    ~receipts:[{receipt with level=Validated;binding=Some {binding with purpose=Test};coverage}] in
  List.iter (fun coverage -> check "unproven tests stay incomplete" ((test coverage).status=Incomplete))
    [Unknown;Empty;Not_applicable;Partial ["missed"];Coverage_unavailable "no trace";
     Complete {selected=0;executed=0;passed=0;selection="empty"};
     Complete {selected=1;executed=1;passed=0;selection="case"}];
  check "one identified passing case" ((test (Complete {selected=1;executed=1;passed=1;selection="case"})).status=Satisfied);
  check "wrong engine" (status [{receipt with engine = "formatter"}] = Incomplete);
  check "wrong scope" (status [{receipt with scope = "other"}] = Incomplete);
  check "revocation invalidates old row"
    (status [receipt; {receipt with revoked = true}] = Incomplete);
  check "empty ID cannot provide support"
    (status [{receipt with id = Id.receipt ""}] = Incomplete);
  check "missing engine is unavailable"
    (status [{receipt with verdict = Unavailable}] = Unavailable)

let comparison_properties () =
  let open Evidence in
  let complete ?(count=2) ?(selection="actions") passed =
    Complete {selected=count;executed=count;passed;selection} in
  let side id verdict = {receipt with id=Id.receipt id;level=Validated;verdict;
    binding=Some {claim=Id.claim id;purpose=Test;covered=["@runtest"]};
    coverage=complete (if verdict=Passed then 2 else 1)} in
  let decide baseline candidate = snd (compare_receipts ~baseline ~candidate:(Some candidate)) in
  let before = side "base" Passed and after = side "candidate" Passed in
  let failed = side "base" Failed and broken = side "candidate" Failed in
  List.iter (fun (b,c,result) -> check "matching complete cases determine comparison"
    (decide b c = result)) [before,after,Preserved_pass;before,broken,Regressed;
                           failed,after,Improved;failed,broken,Both_failing];
  let inconclusive = function Inconclusive _ -> true | _ -> false in
  check "unexecuted candidate is not a second pass"
    (inconclusive (snd (compare_receipts ~baseline:before ~candidate:None)));
  check "cancelled baseline does not need a candidate receipt"
    (compare_receipts ~baseline:{before with verdict=Cancelled} ~candidate:None = (false,Cancelled));
  List.iter (fun (baseline,candidate) ->
    let binding = Option.get candidate.binding in
    let wrong fields = {candidate with binding=Some fields} in
    let bad = [ {candidate with id=baseline.id}; {candidate with id=Id.receipt ""};
      {candidate with binding=None}; wrong {binding with purpose=Build};
      wrong {binding with covered=[]}; wrong {binding with covered=["@all"]};
      wrong {binding with claim=Id.claim " "}; {candidate with engine="other"};
      {candidate with scope="different"}; {candidate with level=Reviewed};
      {candidate with cleanup_observed=false}; {candidate with revoked=true};
      {candidate with skipped_inputs=1}; {candidate with verdict=Unavailable};
      {candidate with verdict=Uncertain}; {candidate with verdict=Skipped} ] in
    let coverage = [Empty;Unknown;Not_applicable;Partial ["interrupted"];
      Coverage_unavailable "missing";complete ~selection:"other" 2;complete ~count:1 1;
      complete ~count:3 3;complete ~count:0 0;complete ~selection:" " 2;
      Complete {selected=2;executed=1;passed=1;selection="actions"}] in
    List.iter (fun invalid ->
      check "invalid side cannot prove a forward result" (inconclusive (decide baseline invalid));
      check "invalid side cannot prove a reverse result" (inconclusive (decide invalid baseline)))
      (bad @ List.map (fun coverage -> {candidate with coverage}) coverage);
    let cancelled = {candidate with verdict=Cancelled} in
    check "cancellation is independent of side" (decide baseline cancelled=Cancelled &&
      decide cancelled baseline=Cancelled);
    check "uncertain cleanup survives cancellation"
      (inconclusive (decide baseline {cancelled with cleanup_observed=false})))
    [before,after;before,broken;failed,after;failed,broken]

let check_codec encode decode value =
  let encoded = encode value in
  check "round trip" (decode encoded = Ok value);
  check "trailing bytes" (Result.is_error (decode (encoded ^ "extra")));
  for i = 0 to String.length encoded - 1 do
    check "truncated record" (Result.is_error (decode (String.sub encoded 0 i)))
  done

let request id risk : State_machine.tool_request =
  { call_id = Id.call id; risk; name = "tool"; summary = "a|b\000\n" }

let codec () =
  let open State_machine in
  let open Journal_codec in
  let bytes = String.init 256 Char.chr in
  let call_id = Id.call bytes in
  let read = request "1" Read_only in
  let batch = [read; request "2" Write_workspace; request "3" Process_exec] in
  let result outcome = Tool_completed {call_id; outcome} in
  List.iter (check_codec (fun e -> encode_event e) decode_event)
    [User_prompt bytes; Model_text_completed ""; Model_tool_batch batch;
     result (Tool_ok bytes); result (Tool_error ""); result (Tool_uncertain "eof");
     result (Tool_denied {feedback=None}); Approval_granted {call_id};
     Approval_denied {call_id; feedback = Some ""}; Cancel_requested;
     Turn_stopped Cancelled; Turn_stopped Approval_required; Turn_stopped Runtime_error];
  List.iter (check_codec (fun c -> encode_command c) decode_command)
    [Dispatch_model {turn=3; step=5; note=bytes}; Execute_tool read;
     Prompt_approval batch; Record_uncertain {call_id; reason="late"};
     Emit_final_response bytes];
  check_codec (fun r -> encode_receipt r) decode_receipt receipt;
  check "redact before encoding"
    (decode_event (encode_event ~redact:(fun _ -> "safe") (User_prompt bytes))
     = Ok (User_prompt "safe"));
  check "canonical v1 fixture" (decode_event "lc1|event|prompt|6162|" = Ok (User_prompt "ab"));
  List.iter (fun wire -> check "malformed event" (Result.is_error (decode_event wire)))
    ["lc2|event|cancel|"; "lc1|event|unknown|"; "lc1|event|prompt|zz|";
     "lc1|event|batch|999999999999999999999999|"; "lc1|event|batch|01|";
     "lc1|event|batch|1|bad|61|61|61|"; encode_receipt receipt]

let transitions () =
  let open State_machine in
  let run_id = Id.run "run" in
  let start = init ~run_id in
  let read = request "r" Read_only in
  let write = request "w" Write_workspace in
  let prompt = User_prompt "prompt" in
  let batch = Model_tool_batch [write; read] in
  let done_read = Tool_completed {call_id=read.call_id; outcome=Tool_ok "done"} in
  let deny = Approval_denied {call_id=write.call_id; feedback=Some "avoid"} in
  let done_model = Model_text_completed "done" in
  let ignore_event state event =
    check "rejection is explicit" (not (accepts state event) && Result.is_error (checked_step state event));
    check "invalid event produces no commands or state change" (step state event = (state, []))
  in
  List.iter (ignore_event start) [Cancel_requested; done_model; done_read; deny; batch];
  let streaming, _ = step start prompt in
  List.iter (ignore_event streaming)
    [prompt; Model_tool_batch [read; read]; Model_tool_batch []; done_read; deny];
  let waiting, _ = step streaming batch in
  List.iter (ignore_event waiting)
    [done_model; batch; prompt; Tool_completed {call_id=write.call_id; outcome=Tool_ok "forged"}];
  ignore_event waiting (Turn_stopped Cancelled);
  check "checked transitions distinguish invalid orders, calls, batches and unsettled effects"
    (checked_step start done_model = Error (Out_of_phase Idle) &&
     checked_step streaming (Model_tool_batch [read; read]) = Error Invalid_batch &&
     checked_step waiting (Approval_granted {call_id=read.call_id}) = Error (Unknown_call read.call_id) &&
     checked_step waiting (Turn_stopped Cancelled) = Error Pending_effects);
  let completed, _ = step waiting done_read in
  let cancelled, cmds = step completed (Turn_stopped Cancelled) in
  check "settled cancellation cannot restore a pending grant on replay"
    (cancelled.phase = Stopped Cancelled && cancelled.pending_approvals = [] && cmds = [] &&
     replay ~run_id [prompt; batch; done_read; Turn_stopped Cancelled] = Ok cancelled);
  ignore_event cancelled (Approval_granted {call_id=write.call_id});
  ignore_event completed done_read;
  let next, commands = step completed deny in
  check "one dispatch after last settlement"
    (match commands with [Dispatch_model {step=2; _}] -> true | _ -> false);
  let fresh, _ = step next batch in
  check "late result for reused call ID blocked"
    (step_for_attempt ~attempt_id:(attempt_id waiting) fresh done_read = (fresh, []));
  let uncertain, commands =
    step waiting (Tool_completed {call_id=read.call_id; outcome=Tool_uncertain "timeout"})
  in
  check "uncertain effect halts dispatch"
    (uncertain.phase = Cancelled_uncertain &&
     match commands with [Record_uncertain _] -> true | _ -> false);
  ignore_event uncertain done_read;
  let event_log = [prompt; batch; done_read; deny; done_model] in
  let live = List.fold_left (fun state event ->
    let next = step state event in
    check "live events accepted consistently" (accepts state event && checked_step state event = Ok next);
    fst next) start event_log in
  let recovered =
    List.map (fun e -> Result.get_ok (Journal_codec.decode_event
                    (Journal_codec.encode_event e))) event_log
  in
  check "replay matches live" (replay ~run_id recovered = Ok live);
  check "invalid history refused" (Result.is_error (replay ~run_id (deny :: event_log)))

let shell_and_patch () =
  let open Shell_policy in
  check "repeatable command retains all arguments"
    (repeatable_argv "git diff -- 'a b'" = Some ["git";"diff";"--";"a b"]);
  List.iter (fun cmd -> check "one-shot only" (repeatable_argv cmd = None))
    ["sh -c 'echo hi'"; "./script"; "git reset --hard"; "echo a;echo b";
     "echo $(pwd)"; "echo hi >file"; "echo hi | wc"; "A=x echo hi"];
  List.iter (fun syntax ->
      check "unsafe syntax cannot be remembered" (repeatable_argv ("echo " ^ syntax) = None))
    ["a;b"; "a&&b"; "a||b"; "a|b"; "a&b"; "a\nb"; "a\rb"; "a\000b";
     "$(id)"; "`id`"; "\"$(id)\""; "<in"; ">out"; ">>out"; "(id)"; "x\\";
     "'unfinished"];
  for i = 1 to 64 do
    let prefix = String.make i 'p' and suffix = String.make i 's' in
    let snapshot = prefix ^ "\nold\n" ^ suffix in
    let apply patch = Result.get_ok (Edit_patch.apply ~snapshot ~patch) in
    let search = apply (Search_replace {old_text="old";new_text="new";expected_occurrences=1}) in
    let anchored = apply (Anchored_lines {start_line=2;end_line=2;
      expected_lines=["old"];replacement_lines=["new"]}) in
    check "resolvers agree and preserve surrounding bytes"
      (search = anchored && search.postimage = prefix ^ "\nnew\n" ^ suffix
       && Content_digest.equal search.preimage_digest (Content_digest.of_string snapshot)
       && Content_digest.equal search.postimage_digest (Content_digest.of_string search.postimage))
  done

let tool_registry () =
  let open State_machine in
  let open Tool_registry in
  let path = Result.get_ok (Rel_path.of_string "src/a.ml") in
  let dst = Result.get_ok (Rel_path.of_string "b.ml") in
  let file = "path", Text "src/a.ml" in
  let cases = [
    "update_plan", Read_only, ["revision",Text "0";
      "tasks", Array [Object ["id",Text "new"; "title",Text "Read"; "status",Text "in_progress"]]],
      Read (Update_plan {revision=0; tasks=[{id=0; title="Read"; status=Plan.Active}]});
    "read_file", Read_only, [file], Read (Read_file path);
    "list_dir", Read_only, [file], Read (List_dir (Some path));
    "glob", Read_only, ["pattern", Text "*.ml"], Read (Glob (Some "*.ml"));
    "grep", Read_only, ["query", Text "λ"], Read (Grep "λ");
    "outline", Read_only, [file], Read (Outline path);
    "edit_file", Write_workspace, [file; "old_text", Text "a"; "new_text", Text ""],
      Write (Edit_file {path; old_text="a"; new_text=""});
    "create_file", Write_workspace, [file; "content", Text "a\nb"],
      Write (Create_file {path; content="a\nb"});
    "delete_file", Write_workspace, [file], Write (Delete_file path);
    "move_file", Write_workspace, ["src", Text "src/a.ml"; "dst", Text "b.ml"],
      Write (Move_file {src=path; dst});
    "edit_files_transaction", Write_workspace,
      ["edits", Array [Object [file; "old_text",Text "a"; "new_text",Text "b"]]],
      Write (Edit_files_transaction [{path; old_text="a"; new_text="b"}]);
    "run_command", Process_exec, ["command", Text "pwd"; "mode", Text "pty"],
      Run_command {command="pwd"; mode=Pty}
  ] in
  check "prompt has exactly the declared tools"
    (names = List.map (fun (name,_,_,_) -> name) cases && names = List.map (fun s -> s.name) schemas);
  List.iter2 (fun schema (name, risk, args, expected) ->
    let parse = decode ~name in
    let reject label args = check (name ^ ": " ^ label) (Result.is_error (parse args)) in
    check (name ^ ": risk") (schema.risk = risk && classify_risk name = risk);
    check (name ^ ": typed call") (parse (List.rev args) = Ok expected);
    check (name ^ ": exactly the declared keys")
      (List.map (fun field -> field.key) schema.fields = List.map fst args);
    reject "extra" (("unrecognized", Text "") :: args);
    List.iter (fun field ->
      let key = field.key in
      let others = List.remove_assoc key args in
      check (name ^ ": omission of " ^ key) (Result.is_error (parse others) = field.required);
      reject ("duplicate " ^ key) ((key, List.assoc key args) :: args);
      List.iter (fun value -> reject ("invalid " ^ key) ((key, value) :: others))
        [Other; Text "a\000b"; Text "\255"];
      match field.kind with
      | String -> ()
      | Enum choices ->
          List.iter (fun choice -> check (name ^ ": valid " ^ choice)
            (Result.is_ok (parse ((key, Text choice) :: others)))) choices;
          reject "invalid enum" ((key, Text "PTY") :: others)
      | Object_array fields ->
          let nested value = (key, value) :: others in
          let item = match List.assoc key args with
            | Array [Object fields] -> fields
            | _ -> failwith "expected one nested object in fixture" in
          let with_item fields = nested (Array [Object item; Object fields]) in
          check (name ^ ": nested keys match the schema")
            (List.map (fun field -> field.key) fields = List.map fst item);
          check (name ^ ": nested field order is immaterial")
            (parse (nested (Array [Object (List.rev item)])) = Ok expected);
          List.iter (fun v -> reject "bad array" (nested v))
            [Text "[]"; Array []; Array [Other]; Array [Object item; Array []]];
          reject "extra nested field" (with_item (("extra", Text "") :: item));
          List.iter (fun (key, value) ->
            let rest = List.remove_assoc key item in
            reject ("missing nested " ^ key) (with_item rest);
            reject ("duplicate nested " ^ key) (with_item ((key,value) :: item));
            List.iter (fun bad ->
              reject ("invalid nested " ^ key) (with_item ((key,bad) :: rest)))
              [Other; Object []; Array []; Text "a\000b"; Text "\255"]) item) schema.fields)
    schemas cases;
  check "optional arguments have safe defaults"
    (decode ~name:"list_dir" [] = Ok (Read (List_dir None)) &&
     decode ~name:"list_dir" ["path",Text "."] = Ok (Read (List_dir None)) &&
     decode ~name:"glob" [] = Ok (Read (Glob None)) &&
     decode ~name:"run_command" ["command",Text "pwd"] = Ok (Run_command {command="pwd";mode=Pipe}));
  check "invalid relative paths refused"
    (Result.is_error (decode ~name:"move_file" ["src",Text "a"; "dst",Text "../outside"]));
  check "unknown tool cannot be read or prepared"
    (classify_risk "other" = Process_exec && Result.is_error (decode ~name:"other" []))

let plans () =
  let open Plan in
  let first = {id=0;title="Inspect changes";status=Active} in
  let second = {id=0;title="Run checks";status=Pending} in
  let change p c = apply p ~revision:p.revision c in
  let advance p c = Result.get_ok (change p c) in
  let reject name p c = check name (Result.is_error (change p c)) in
  reject "two active tasks" empty (Update [first;first]);
  reject "pre-completed task" empty (Update [{first with status=Completed}]);
  reject "multiline task" empty (Add "one\ntwo");
  reject "credential-bearing task" empty (Add "password=PlantedValue");
  let p = advance empty (Update [first;second]) in
  check "host assigns ids" (List.map (fun t -> t.id) p.tasks=[1;2]);
  check "stale revision" (Result.is_error (apply p ~revision:0 Clear));
  let a,b = List.hd p.tasks,List.nth p.tasks 1 in
  reject "cannot drop existing task" p (Update [a]);
  reject "cannot silently reorder tasks" p (Update [b;a]);
  reject "cannot relabel a task" p (Update [{a with title="Other"};b]);
  reject "cannot finish pending task" p (Update [a;{b with status=Completed}]);
  let p = advance p (Set (2,Active)) in
  check "starting a task pauses the other" ((List.hd p.tasks).status = Pending);
  let p = advance (advance p (Set (2,Skipped))) (Move (2,-1)) in
  check "user order preserves identity" (List.map (fun t -> t.id) p.tasks=[2;1]);
  reject "model cannot reopen cancelled work" p (Update [b;a]);
  let p = advance (advance (advance p Review) Clear) (Add "New work") in
  check "clear preserves review and never reuses ids" (p.review && (List.hd p.tasks).id=3);
  check "review preserves inspection" (permits p Inspect);
  List.iter (fun operation ->
    check "review denies execution" (not (permits p operation));
    check "explicit acceptance" (permits (advance p Accept) operation))
    [Mutate; Execute; Verify; Reexecute]

let () =
  plans ();
  tool_registry ();
  evidence_table ();
  scoped_claim ();
  comparison_properties ();
  codec ();
  transitions ();
  shell_and_patch ();
  Printf.printf "core properties: %d checks passed\n" !checks
