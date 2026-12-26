open Laccolith_core.Types

type session_prefix = {
  system_prompt : string;
  role_name : string;
  tool_schemas : string list;
  trusted_instructions : string list;
}

type transcript_item =
  | User_msg of string
  | Assistant_msg of string
  | Step_boundary
  | Tool_exchange of {
      call_id : Id.call Id.t;
      tool_name : string;
      arguments : string;
      result : string;
    }

type volatile_suffix = {
  dirty_paths : string list;
  index_freshness : string;
  evidence_note : string option;
}

type compiled_prompt = {
  prefix_digest : Content_digest.t;
  prefix_text : string;
  transcript : transcript_item list;
  suffix_text : string;
  estimated_tokens : int;
  compacted_count : int;
}

(* Conservative ~4 chars/token estimator for pre-dispatch budget checks *)
let estimate_tokens s = (String.length s + 3) / 4

let render_prefix p =
  let buf = Buffer.create 512 in
  Buffer.add_string buf "[ROLE] ";
  Buffer.add_string buf p.role_name;
  Buffer.add_char buf '\n';
  Buffer.add_string buf p.system_prompt;
  Buffer.add_char buf '\n';
  List.iter
    (fun instr ->
      Buffer.add_string buf "[INSTRUCTIONS]\n";
      Buffer.add_string buf instr;
      Buffer.add_char buf '\n')
    p.trusted_instructions;
  List.iter
    (fun schema ->
      Buffer.add_string buf "[TOOL] ";
      Buffer.add_string buf schema;
      Buffer.add_char buf '\n')
    p.tool_schemas;
  Buffer.contents buf

let item_tokens = function
  | Step_boundary -> 0
  | User_msg s | Assistant_msg s -> estimate_tokens s + 4
  | Tool_exchange { tool_name; arguments; result; _ } ->
      estimate_tokens tool_name + estimate_tokens arguments
      + estimate_tokens result + 12

let render_suffix s =
  let parts = ref [] in
  if s.dirty_paths <> [] then
    parts :=
      Printf.sprintf "[DIRTY] %s" (String.concat ", " s.dirty_paths) :: !parts;
  parts := Printf.sprintf "[INDEX] %s" s.index_freshness :: !parts;
  (match s.evidence_note with
  | Some n -> parts := Printf.sprintf "[EVIDENCE] %s" n :: !parts
  | None -> ());
  String.concat "\n" (List.rev !parts)

(* Drop only entire prior turns. If the current prompt and its tool batches
   cannot fit, return the actual estimate so dispatch can refuse the request. *)
let compact_to_budget ~budget ~fixed_tokens transcript =
  let total = List.fold_left (fun n item -> n + item_tokens item) fixed_tokens transcript in
  let rec drop tokens dropped kept =
    if tokens <= budget then kept, dropped, tokens
    else
      let rec next cost count = function
        | [] -> kept, dropped, tokens
        | (User_msg _ :: _ as rest) when count > 0 ->
            drop (tokens - cost) (dropped + count) rest
        | item :: rest -> next (cost + item_tokens item) (count + 1) rest
      in
      next 0 0 kept
  in
  drop total 0 transcript

let compile_with_budget ~token_budget ~prefix ~transcript ~suffix =
  let prefix_text = render_prefix prefix in
  let p_digest = Content_digest.of_string prefix_text in
  let suffix_text = render_suffix suffix in
  let fixed_tokens = estimate_tokens prefix_text + estimate_tokens suffix_text in
  let total = fixed_tokens + List.fold_left (fun n item -> n + item_tokens item) 0 transcript in
  let kept, compacted_count, estimated_tokens = match token_budget with
    | None -> transcript, 0, total
    | Some token_budget -> compact_to_budget ~budget:token_budget ~fixed_tokens transcript in
  {
    prefix_digest = p_digest;
    prefix_text;
    transcript = kept;
    suffix_text;
    estimated_tokens;
    compacted_count;
  }

let compile ~prefix ~transcript ~suffix ~token_budget =
  compile_with_budget ~token_budget:(Some token_budget) ~prefix ~transcript ~suffix
