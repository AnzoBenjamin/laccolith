(* Durable facts, never an executable argv or a transferable grant. Verification
   is a separate effect family so a model attempt cannot settle a checker. *)
open Laccolith_core.Types
module Json = Yojson.Basic

type side = Single | Baseline | Candidate
type admission = {
  id:string; workspace:string; session:string; source:string; comparison:string option;
  side:side; argv:string; postimage:string; paths:string list; sandbox:bool; timeout_ms:int;
}
type event = Admitted of admission | Settled of string * string * bool | Acknowledged of string

let hash bytes = Content_digest.(to_hex (of_string bytes))
let owned ~workspace ~session_id a = a.workspace=workspace && a.session=hash session_id
let side_name = function Single -> "single" | Baseline -> "baseline" | Candidate -> "candidate"
let strings xs = `List (List.map (fun s -> `String s) xs)
let encode event =
  let row kind id fields = "verification_" ^ kind ^ ".v1",
    Json.to_string (`Assoc (("operation_id", `String id) :: fields)) in
  match event with
  | Admitted a -> row "admitted" a.id [
      "workspace",`String a.workspace; "session_scope",`String a.session;
      "source_scope",`String a.source; "side",`String (side_name a.side);
      "comparison_id",Option.fold ~none:`Null ~some:(fun s -> `String s) a.comparison;
      "argv_digest",`String a.argv; "postimage",`String a.postimage;
      "implementation_paths",strings a.paths; "sandbox",`Bool a.sandbox;
      "timeout_ms",`Int a.timeout_ms]
  | Settled (id,admission,cleanup) -> row "settled" id ["admission",`String admission;
      "receipt",`String id; "cleanup_observed",`Bool cleanup]
  | Acknowledged id -> row "acknowledged" id ["outcome",`String "unknown"]

let fingerprint a = hash (snd (encode (Admitted a)))

let decode (kind,payload) =
  let open Json.Util in
  let data = Json.from_string payload in
  let str k = member k data |> to_string in
  let digest k = let value = str k in
    if Result.is_error (Content_digest.of_hex value) then raise Exit else value in
  let id = str "operation_id" in
  if id="" then raise Exit;
  let event = match kind with
    | "verification_admitted.v1" ->
        let side,comparison = match str "side", member "comparison_id" data with
          | "single",`Null -> Single,None
          | "baseline",`String key when key=id -> Baseline,Some key
          | "candidate",`String key when key<>"" && key<>id -> Candidate,Some key
          | _ -> raise Exit in
        let paths = member "implementation_paths" data |> to_list |> List.map to_string in
        let timeout_ms = member "timeout_ms" data |> to_int in
        if timeout_ms<=0 || timeout_ms>0x7fffffff || (side=Single && paths<>[]) ||
           paths<>List.sort_uniq String.compare paths || List.exists (fun p -> Result.is_error (Rel_path.of_string p)) paths then raise Exit;
        Admitted {id;workspace=digest "workspace";session=digest "session_scope";source=digest "source_scope";
          side;comparison;argv=digest "argv_digest";postimage=digest "postimage";paths;
          sandbox=member "sandbox" data |> to_bool;timeout_ms}
    | "verification_settled.v1" -> Settled (id,digest "admission",member "cleanup_observed" data |> to_bool)
    | "verification_acknowledged.v1" -> Acknowledged id
    | _ -> raise Exit in
  if encode event <> (kind,payload) then raise Exit;
  event
