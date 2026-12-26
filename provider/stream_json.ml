(* Validate the entire frame, including nested tool descriptors, before taking
   fields from it. Duplicate keys must not resolve differently in another
   consumer of the same arguments. *)
exception Malformed
let require condition = if not condition then raise Malformed

(* Yojson accepts JavaScript comments, unquoted keys and literal control
   characters. Reject these extensions before decoding the provider's JSON.
   Keep a depth limit here, before the recursive parser allocates the tree. *)
let check_lexemes data =
  let n = String.length data in
  let rec scan i depth quoted last_quote =
    if i >= n then require (depth = 0 && not quoted)
    else match data.[i], quoted with
      | '\\', true -> scan (i+2) depth true false
      | '"', _ -> scan (i+1) depth (not quoted) quoted
      | c, true -> require (c >= ' '); scan (i+1) depth true false
      | (' ' | '\t' | '\r' | '\n'), false -> scan (i+1) depth false last_quote
      | ('[' | '{'), false -> require (depth < 128); scan (i+1) (depth+1) false false
      | (']' | '}'), false -> require (depth > 0); scan (i+1) (depth-1) false false
      | '/', false -> raise Malformed
      | ':', false when not last_quote -> raise Malformed
      | _, false -> scan (i+1) depth false false
  in scan 0 0 false false

let parse data =
  let rec check (value : Yojson.Basic.t) =
    match value with
    | `Assoc fields ->
        let keys = List.map fst fields in
        require (List.length keys = List.length (List.sort_uniq String.compare keys));
        List.iter (fun (k, v) -> require (String.is_valid_utf_8 k); check v) fields
    | `List xs -> List.iter check xs
    | `Float n -> require (Float.is_finite n)
    | `String s -> require (String.is_valid_utf_8 s)
    | `Bool _ | `Int _ | `Null -> ()
  in
  check_lexemes data;
  match Yojson.Basic.from_string data with
  | `Assoc _ as obj -> check obj; obj
  | _ | exception Yojson.Json_error _ -> raise Malformed

let field key (obj : Yojson.Basic.t) =
  match obj with
  | `Assoc fields -> Option.value ~default:`Null (List.assoc_opt key fields)
  | _ -> raise Malformed

let string key obj = match field key obj with
  | `String s -> s | _ -> raise Malformed

let str key obj = match field key obj with
  | `Null -> "" | `String s -> s | _ -> raise Malformed

let identifier key obj =
  let s = string key obj in
  require (String.trim s <> "" && not (String.exists (fun c -> c < ' ') s));
  s

let count key obj = match field key obj with
  | `Int n when n >= 0 -> Some n
  | `Null -> None
  | _ -> raise Malformed

let index obj = match count "index" obj with
  | Some n -> n | None -> raise Malformed

let items key obj = match field key obj with
  | `List xs -> xs | `Null -> [] | _ -> raise Malformed
