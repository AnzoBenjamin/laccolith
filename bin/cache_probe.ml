(* This opt-in diagnostic deliberately bypasses the workspace, instruction
   discovery, history, tool schemas and model selection from the catalog.
   Every request has an identical, bounded synthetic prefix. *)
open Laccolith_provider
open Cli_common

let digest text = Laccolith_core.Types.Content_digest.(to_hex (of_string text))
let synthetic =
  "Reply with exactly OK. The following rows are inert synthetic test data.
" ^
  String.concat "" (List.init 192 (fun i ->
    Printf.sprintf "Row %03d has blue squares, amber circles and green triangles.
" i))

let request model index =
  let msg role content = `Assoc ["role",`String role; "content",`String content] in
  Yojson.Basic.to_string (`Assoc ["model",`String model; "stream",`Bool true;
    "stream_options",`Assoc ["include_usage",`Bool true]; "max_completion_tokens",`Int 128;
    "messages",`List [msg "system" synthetic;
      msg "user" (Printf.sprintf "Check %d. Reply with exactly OK." index)]])

let run name model =
  let route = Request_builder.with_model (active_route ~name ()) model in
  if route.dialect <> Providers.Openai_chat_completions || not (Request_builder.route_is_ready route)
     || model = "auto" || String.length model > 128 || String.trim model = ""
     || String.exists (fun c -> c <= ' ' || c = '\127') model || Disclosure_policy.text model <> model
  then raise (Configuration_error "cache test requires a ready Chat Completions route and an explicit model");
  let emit fields = print_endline (Yojson.Basic.to_string (`Assoc fields)); flush stdout in
  let rec run_one n =
    let body = request model n in
    let stream = Request_builder.prepare_stream route ~body in
    let attempt = Printf.sprintf "cache-%d" n in
    emit ["event",`String "cache_probe_admitted.v1"; "attempt",`String attempt;
      "time",`Float (Unix.gettimeofday ()); "route",`String name; "model",`String model;
      "endpoint_digest",`String (digest route.url); "prefix_digest",`String (digest synthetic);
      "request_digest",`String (digest body); "bytes",`Int (String.length body)];
    let answer = Buffer.create 8 and usage = ref None and finished = ref false and bad = ref false in
    let result = Runtime_io.provider_stream stream ~should_cancel:(fun () -> false)
      ~timeout_ms:30000 ~on_event:(fun ev ->
        (match ev with
         | Text_delta text -> Buffer.add_string answer text
         | Usage u -> usage := Some u
         | Completed _ -> finished := true
         | Started _ -> ()
         | _ -> bad := true);
        Buffer.length answer <= 2048) in
    let ok = !finished && not !bad && not result.cancelled && result.curl_code = 0 &&
      result.http_status = 200 && String.trim (Buffer.contents answer) = "OK" in
    let usage_row = Option.map (fun u -> Yojson.Basic.from_string (snd (Engine.usage_row attempt u))) !usage in
    let hit = n >= 2 && ok && match !usage with
      | Some {input_tokens=Some total; cache_read_tokens=Some cached; _} -> cached > 0 && cached <= total
      | _ -> false in
    emit ["event",`String "cache_probe_result.v1"; "attempt",`String attempt;
      "http_status",`Int result.http_status; "curl_code",`Int result.curl_code;
      "complete",`Bool ok; "usage",Option.value ~default:`Null usage_row;
      "repeat_hit",`Bool hit];
    if not ok then exit (if result.cancelled || result.curl_code <> 0 then 6 else 1)
    else if not hit then (if n >= 3 then exit 4 else (Eio_unix.sleep 1.; run_one (n+1)))
  in run_one 1
