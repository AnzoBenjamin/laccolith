(* LM Studio REST v1 (0.4.0). Native integrations are server actions and
   cannot be interpreted as client tool proposals. Never forward reasoning. *)
open Stream_json

type phase = Ready | Loading | Processing | Reasoning | Message of string list
type t = Initial | Chat of {model:string; phase:phase; messages:string list}
type event = Start of string | Delta of string | Finish of Yojson.Basic.t | Progress
exception Unsupported_integration

let progress json =
  let value = match field "progress" json with
    | `Int i -> float_of_int i | `Float n -> n | _ -> raise Malformed in
  require (value >= 0. && value <= 1.)

let step state kind j =
  require (string "type" j=kind);
  match state with
  | Initial ->
      require (kind="chat.start");
      let model = identifier "model_instance_id" j in
      Chat {model;phase=Ready;messages=[]},Start model
  | Chat ({model;phase;messages} as chat) ->
      let move phase = Chat {chat with phase},Progress in
      let instance () = require (identifier "model_instance_id" j=model) in
      match kind,phase with
      | "model_load.start",Ready when messages=[] -> instance (); move Loading
      | "model_load.progress",Loading -> instance (); progress j; move Loading
      | "model_load.end",Loading -> instance (); move Ready
      | "prompt_processing.start",Ready -> move Processing
      | "prompt_processing.progress",Processing -> progress j; move Processing
      | "prompt_processing.end",Processing -> move Ready
      | "reasoning.start",Ready -> move Reasoning
      | "reasoning.delta",Reasoning -> ignore (string "content" j); move Reasoning
      | "reasoning.end",Reasoning -> move Ready
      | "message.start",Ready -> move (Message [])
      | "message.delta",Message deltas ->
          let chunk = string "content" j in
          Chat {chat with phase=Message (chunk::deltas)},Delta chunk
      | "message.end",Message deltas ->
          let message = String.concat "" (List.rev deltas) in
          Chat {chat with phase=Ready; messages=message::messages},Progress
      | "chat.end",Ready ->
          let result = field "result" j in
          require (identifier "model_instance_id" result=model && field "response_id" result=`Null);
          let output = items "output" result |> List.filter_map (fun item ->
            match string "type" item with
            | "message" -> Some (string "content" item)
            | "reasoning" -> None
            | "tool_call" -> raise Unsupported_integration
            | _ -> raise Malformed) in
          require (output<>[] && output=List.rev messages);
          let stats = field "stats" result in
          require (count "input_tokens" stats<>None && count "total_output_tokens" stats<>None);
          state,Finish stats
      | ("tool_call.start" | "tool_call.arguments" | "tool_call.success" | "tool_call.failure"),_ ->
          raise Unsupported_integration
      | _ -> raise Malformed
