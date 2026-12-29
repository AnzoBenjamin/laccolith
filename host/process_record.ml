(* One durable admission for the OS boundary. A journal observation is not a
   command: retain a fingerprint of argv, never a replayable shell string. *)
open Laccolith_core.Types
module Store = Laccolith_store
module Json = Yojson.Basic
module By_id = Map.Make(String)

type origin = Model | Local
type admission = {
  id : string; workspace : string; session : string; origin : origin;
  pty : bool; argv_digest : string; timeout_ms : int; max_output_bytes : int;
}
type observed = {launch : Laccolith_sys.Proc.launch option; exit_code : int; timed_out : bool; truncated : bool; cleanup_observed : bool}
type state = Admitted | Observed of observed | Cancelled of observed
           | Unavailable of string | Acknowledged
let origin_name = function Model -> "model" | Local -> "local"
let hash data = Content_digest.(to_hex (of_string data))
let owned ~workspace ~session_id a = a.workspace = workspace && a.session = hash session_id
let admission ~workspace ~session_id ~id ~origin ~pty ~argv ~timeout_ms ~max_output_bytes =
  let argv_digest = hash (Json.to_string (`List (List.map (fun arg -> `String arg) argv))) in
  {id; workspace; session=hash session_id; origin; pty; argv_digest; timeout_ms; max_output_bytes}

let encode a state =
  let kind, fields = match state with
    | Admitted -> "process_admitted.v1", ["origin",`String (origin_name a.origin);
        "pty",`Bool a.pty; "argv_digest",`String a.argv_digest;
        "timeout_ms",`Int a.timeout_ms; "max_output_bytes",`Int a.max_output_bytes]
    | Observed r | Cancelled r ->
        (match state with Cancelled _ -> "process_cancelled.v1" | _ -> "process_result.v1"),
        ["exit_code",`Int r.exit_code;
        "timed_out",`Bool r.timed_out; "truncated",`Bool r.truncated;
        "cleanup_observed",`Bool r.cleanup_observed] @
        (match r.launch with None -> [] | Some launch -> ["launch",`String (Laccolith_sys.Proc.launch_name launch)])
    | Unavailable msg -> "process_unavailable.v1", ["error",`String msg; "cleanup_observed",`Bool false]
    | Acknowledged -> "process_acknowledged.v1", ["outcome",`String "unknown"] in
  kind, Json.to_string (`Assoc (["operation_id",`String a.id; "workspace",`String a.workspace;
    "session_scope",`String a.session] @ fields))

let uncertain = function
  | Admitted | Unavailable _ -> true
  | Observed r | Cancelled r -> not r.cleanup_observed
  | Acknowledged -> false

(* Match the canonical, complete record including scope. A second admission,
   a disordered result, or a malformed row cannot clear an unknown effect. *)
let project ?(closed=By_id.empty) rows =
  let add (records, errors as current) (e : Store.journal_entry) =
    if not (String.starts_with ~prefix:"process_" e.kind) then current else
    let invalid () = records, ("invalid_process:" ^ string_of_int e.seq) :: errors in
    try
      let open Json.Util in
      let json = Json.from_string e.payload in
      let str k = member k json |> to_string and int k = member k json |> to_int
      and flag k = member k json |> to_bool in
      let id = str "operation_id" in
      if By_id.mem id closed then raise Exit;
      let a, state = match e.kind, By_id.find_opt id records with
      | "process_admitted.v1", None ->
          let origin = match str "origin" with "local" -> Local | "model" -> Model | _ -> raise Exit in
          let argv_digest = str "argv_digest" in
          if id = "" || Result.is_error (Content_digest.of_hex argv_digest) then raise Exit;
          {id; origin; workspace=str "workspace"; session=str "session_scope";
           pty=flag "pty"; argv_digest; timeout_ms=int "timeout_ms";
           max_output_bytes=int "max_output_bytes"}, Admitted
      | ("process_result.v1" | "process_cancelled.v1"), Some (a, Admitted) ->
          let launch : Laccolith_sys.Proc.launch option = match member "launch" json with
            | `Null -> None (* historical receipts lacked independent launch status *)
            | `String name -> (match Laccolith_sys.Proc.launch_of_name name with
                | Some _ as value -> value | None -> raise Exit)
            | _ -> raise Exit in
          let r = {launch; exit_code=int "exit_code"; timed_out=flag "timed_out";
                   truncated=flag "truncated"; cleanup_observed=flag "cleanup_observed"} in
          if e.kind="process_result.v1" then a, Observed r
          else if r.timed_out || r.exit_code <> -1 then raise Exit
          else a, Cancelled r
      | "process_unavailable.v1", Some (a, Admitted) -> a, Unavailable (str "error")
      | "process_acknowledged.v1", Some (a, prior) when uncertain prior -> a, Acknowledged
      | _ -> raise Exit in
      if encode a state <> (e.kind, e.payload) then invalid ()
      else By_id.add id (a,state) records, errors
    with Exit | Yojson.Json_error _ | Json.Util.Type_error _ -> invalid () in
  List.fold_left add (By_id.empty,[]) rows

let outstanding (records,errors) = By_id.fold (fun id (_,state) ids ->
  if uncertain state then id::ids else ids) records errors


(* Only settled prefixes can be extended. Retain identifiers, never argv,
   observations or the authority associated with the previous session. *)
let extend closed rows =
  let (records,_) as projection = project ~closed rows in
  let closed = By_id.fold (fun id _ -> By_id.add id ()) records closed in
  closed, outstanding projection
