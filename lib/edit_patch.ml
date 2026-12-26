open Types

type patch =
  | Search_replace of {
      old_text : string;
      new_text : string;
      expected_occurrences : int;
    }
  | Anchored_lines of {
      start_line : int;
      end_line : int;
      expected_lines : string list;
      replacement_lines : string list;
    }

type resolved_edit = {
  preimage_digest : Content_digest.t;
  postimage : string;
  postimage_digest : Content_digest.t;
  lines_added : int;
  lines_removed : int;
}

type error =
  | Empty_target
  | Target_not_found
  | Ambiguous_match of { found : int; expected : int }
  | Invalid_line_range of { start_line : int; end_line : int; total_lines : int }
  | Stale_anchor

let error_to_string = function
  | Empty_target -> "empty_target"
  | Target_not_found -> "target_not_found"
  | Ambiguous_match { found; expected } ->
      Printf.sprintf "ambiguous_match(found=%d,expected=%d)" found expected
  | Invalid_line_range { start_line; end_line; total_lines } ->
      Printf.sprintf "invalid_line_range(%d..%d/%d)" start_line end_line
        total_lines
  | Stale_anchor -> "stale_anchor"

let count_lines s =
  if String.length s = 0 then 0
  else List.length (String.split_on_char '\n' s)

let find_occurrences ~haystack ~needle =
  let hlen = String.length haystack in
  let nlen = String.length needle in
  let rec loop pos acc =
    if pos + nlen > hlen then List.rev acc
    else if String.sub haystack pos nlen = needle then
      loop (pos + nlen) (pos :: acc)
    else loop (pos + 1) acc
  in
  loop 0 []

let apply_search_replace ~snapshot ~old_text ~new_text ~expected_occurrences =
  if String.length old_text = 0 || expected_occurrences <= 0 then
    Error Empty_target
  else
    let positions = find_occurrences ~haystack:snapshot ~needle:old_text in
    let found = List.length positions in
    if found = 0 then Error Target_not_found
    else if found <> expected_occurrences then
      Error (Ambiguous_match { found; expected = expected_occurrences })
    else
      let olen = String.length old_text in
      let buf = Buffer.create (String.length snapshot) in
      let rec build cursor = function
        | [] ->
            Buffer.add_substring buf snapshot cursor
              (String.length snapshot - cursor)
        | pos :: rest ->
            Buffer.add_substring buf snapshot cursor (pos - cursor);
            Buffer.add_string buf new_text;
            build (pos + olen) rest
      in
      build 0 positions;
      let postimage = Buffer.contents buf in
      let preimage_digest = Content_digest.of_string snapshot in
      let postimage_digest = Content_digest.of_string postimage in
      Ok
        {
          preimage_digest;
          postimage;
          postimage_digest;
          lines_added = count_lines new_text * found;
          lines_removed = count_lines old_text * found;
        }

let split_lines s =
  if s = "" then [] else String.split_on_char '\n' s

let apply_anchored_lines ~snapshot ~start_line ~end_line ~expected_lines
    ~replacement_lines =
  let lines = Array.of_list (split_lines snapshot) in
  let total = Array.length lines in
  if start_line < 1 || end_line < start_line || end_line > total then
    Error (Invalid_line_range { start_line; end_line; total_lines = total })
  else
    let slice =
      Array.to_list (Array.sub lines (start_line - 1) (end_line - start_line + 1))
    in
    if slice <> expected_lines then Error Stale_anchor
    else
      let prefix = Array.to_list (Array.sub lines 0 (start_line - 1)) in
      let suffix =
        Array.to_list (Array.sub lines end_line (total - end_line))
      in
      let post_lines = prefix @ replacement_lines @ suffix in
      let postimage = String.concat "\n" post_lines in
      Ok
        {
          preimage_digest = Content_digest.of_string snapshot;
          postimage;
          postimage_digest = Content_digest.of_string postimage;
          lines_added = List.length replacement_lines;
          lines_removed = List.length expected_lines;
        }

let apply ~snapshot ~patch =
  match patch with
  | Search_replace { old_text; new_text; expected_occurrences } ->
      apply_search_replace ~snapshot ~old_text ~new_text ~expected_occurrences
  | Anchored_lines
      { start_line; end_line; expected_lines; replacement_lines } ->
      apply_anchored_lines ~snapshot ~start_line ~end_line ~expected_lines
        ~replacement_lines
