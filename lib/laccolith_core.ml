(*
   This is the first executable kernel of the design repository.  It keeps the
   product vocabulary small and pure while the surrounding architecture is
   still being researched.
*)

type workspace = {
  root : string;
  revision : int;
}

type read_scope = Whole | Lines of int * int

type read_request = {
  path : string;
  scope : read_scope;
}

type query = {
  text : string;
  limit : int;
}

type edit_request = {
  path : string;
  expected_digest : string;
  replacement : string;
}

type _ tool_call =
  | Read_file : read_request -> string tool_call
  | Query_index : query -> string list tool_call
  | Edit_file : edit_request -> string tool_call

type tool = Pack : 'a tool_call -> tool

type tool_result = Result : 'a tool_call * 'a -> tool_result

type host_effect =
  | Call_llm of string
  | Run_tool of tool
  | Request_approval of string
  | Checkpoint of string

type run_status = Planned | Running | Waiting_for_approval | Completed | Failed

type run = {
  id : string;
  workspace : workspace;
  status : run_status;
  effects : host_effect list;
}

let make_workspace root = { root; revision = 0 }

let tool_name : type a. a tool_call -> string = function
  | Read_file _ -> "read_file"
  | Query_index _ -> "query_index"
  | Edit_file _ -> "edit_file"

let status_name = function
  | Planned -> "planned"
  | Running -> "running"
  | Waiting_for_approval -> "waiting-for-approval"
  | Completed -> "completed"
  | Failed -> "failed"

