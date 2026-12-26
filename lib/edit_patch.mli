open Types

type patch =
  | Search_replace of {
      old_text : string;
      new_text : string;
      expected_occurrences : int;
    }
  | Anchored_lines of {
      start_line : int; (* 1-indexed inclusive *)
      end_line : int;   (* 1-indexed inclusive *)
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

val apply : snapshot:string -> patch:patch -> (resolved_edit, error) result
val error_to_string : error -> string
