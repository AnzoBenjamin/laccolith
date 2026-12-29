open Laccolith_core.Types
open Laccolith_agents.Context_compiler
open Laccolith_provider
open Request_builder
module Json = Yojson.Basic
let check message ok = if not ok then failwith message
let contains s sub = String.includes ~affix:sub s
let route dialect = route_of_user_config ~name:"local" ~dialect
  ~base_url:(if dialect="supervised_cli" then "cli:///test" else "http://localhost:1234")
  ~model:"fixture" ~credential_ref:"none"
let prefix = {system_prompt="system\n\"prompt";role_name="fixture";tool_schemas=[];
              trusted_instructions=["trusted λ\n"]}
let suffix = {dirty_paths=[];index_freshness="gen-0";evidence_note=None}
let current = [User_msg "prompt\n\"escaped\""; Assistant_msg "read";Step_boundary;
  Tool_exchange {call_id=Id.call "call";tool_name="read_file";arguments={|{"path":"a"}|};result="done"}]
let request dialect =
  let route = route dialect in
  let compile ?(prefix=prefix) ?(tools=true) ?budget transcript =
    compile_request route ~metadata:None ~include_tools:tools ~prefix ~suffix ~transcript ~token_budget:budget |> Result.get_ok in
  let plain,unadorned = compile ~tools:false current and initial,body = compile current in
  check "tool schema counted on the wire" (initial.estimated_tokens=estimate_tokens body &&
    plain.estimated_tokens=estimate_tokens unadorned && plain.estimated_tokens < initial.estimated_tokens);
  check "tools and declared schema revision bind the prefix"
    (plain.prefix_digest<>initial.prefix_digest &&
     (fst (compile ~prefix:{prefix with tool_schemas=["revision"]} current)).prefix_digest<>initial.prefix_digest);
  check "ordered transaction contract present once" (contains body "ordered" && contains body "visible" &&
    contains body "conditional rollback" && not (contains body "atomically"));
  check "no schema text duplication" (not (contains initial.prefix_text "conditional rollback"));
  let previous = User_msg (String.make 3000 'a') :: current @ [Assistant_msg "done"] in
  let compacted,actual = compile ~budget:initial.estimated_tokens (previous @ current) in
  check "compact only whole turns and preserve the current batch" (actual=body && compacted.transcript=current &&
    compacted.compacted_count=List.length previous && compacted.estimated_tokens=initial.estimated_tokens);
  let too_big,_ = compile ~budget:1 current in
  check "mandatory group remains oversize for admission" (too_big.estimated_tokens>1 && too_big.transcript=current)

let frame name fields =
  Printf.sprintf "event: %s\ndata: %s\n\n" name (Json.to_string (`Assoc (("type",`String name)::fields)))
let event kind = frame kind []
let instance = "model_instance_id", `String "fixture-1"
let start = frame "chat.start" [instance]
let message = event "message.start" ^ frame "message.delta" ["content",`String "λ"] ^ event "message.end"
let finish ?(text="λ") ?(extra=[]) () =
  frame "chat.end" ["result",`Assoc ([instance;"output",`List [`Assoc ["type",`String "message";"content",`String text]];
    "stats",`Assoc ["input_tokens",`Int 9;"total_output_tokens",`Int 3;"reasoning_output_tokens",`Int 1]] @ extra)]
let decode chunks =
  let open Providers in
  let dec,events = List.fold_left (fun (d,events) chunk ->
    let d,next = feed_chunk d chunk in d,events @ next) (create_decoder Lmstudio_native,[]) chunks in
  events @ finish_stream dec
let lm () =
  let open Providers in
  let catalog = extract_model_catalog ~dialect:Lmstudio_native
      {|{"models":[{"key":"skip","type":"embedding"},{"key":"local","type":"llm","loaded_instances":[{"id":"i","config":{"context_length":4096}}],"max_context_length":65536,"capabilities":{"trained_for_tool_use":true}}]}|} in
  check "native catalog uses the loaded context and refuses custom tools"
    (match catalog with [m] -> m.id="local" && m.tool_calling=Some false && m.context_window_tokens=Some 4096 | _ -> false);
  check "native catalog rejects compatibility rows" (extract_model_catalog ~dialect:Lmstudio_native
    {|{"data":[{"id":"fake"}]}|}=[]);
  let route = route "lmstudio_native" in
  let compiled,body = compile_request route ~metadata:None ~include_tools:false ~prefix ~suffix
      ~transcript:[User_msg "ping"] ~token_budget:None |> Result.get_ok in
  let json = Json.from_string body in
  check "native text input and explicit retention" (Json.Util.member "input" json=`String "ping" &&
    Json.Util.member "store" json=`Bool false && Json.Util.member "tools" json=`Null &&
    compiled.estimated_tokens=estimate_tokens body);
  let loading = frame "model_load.start" [instance] ^ frame "model_load.progress" [instance;"progress",`Float 0.5] ^
    frame "model_load.end" [instance;"load_time_seconds",`Float 1.] ^ event "prompt_processing.start" ^
    frame "prompt_processing.progress" ["progress",`Float 0.7] ^ event "prompt_processing.end" in
  let reasoning = event "reasoning.start" ^ frame "reasoning.delta" ["content",`String "private"] ^ event "reasoning.end" in
  let valid = start ^ loading ^ reasoning ^ message ^ finish () in
  for i=0 to String.length valid do
    let events = decode [String.sub valid 0 i; String.sub valid i (String.length valid-i)] in
    check "native lifecycle, accounting and hidden reasoning" (match events with
      | [Started {model="fixture-1";_};Text_delta "λ"; Usage {input_tokens=Some 9;output_tokens=Some 3;_};Completed _] -> true
      | _ -> false)
  done;
  List.iter (fun bad ->
    let events = decode [bad] in
    check "invalid native stream did not fail" (List.exists (function Provider_error _ | Uncertain_disconnect _ -> true | _ -> false) events);
    check "unsupported native event became tool authority" (not (List.exists (function Tool_call_delta _ -> true | _ -> false) events)))
    [message; start ^ message; start ^ start; start ^ event "message.end"; valid ^ finish ();
     valid ^ event "message.start"; start ^ message ^ finish ~text:"other" ();
     start ^ message ^ finish ~extra:["response_id",`String "unexpected-retention"] ();
     start ^ event "tool_call.start"; start ^ event "reasoning.start" ^ message ^ finish ();
     start ^ event "error" ^ message ^ finish (); start ^ event "unknown" ^ message ^ finish ()];
  Printf.printf "LM Studio REST v1 passed %d stream splits and invalid lifecycle checks\n%!" (String.length valid+1)

let () =
  List.iter request ["openai_responses";"openai_chat_completions";"anthropic_messages";
    "google_gemini";"vertex_gemini";"bedrock_converse";"supervised_cli"];
  lm ()
