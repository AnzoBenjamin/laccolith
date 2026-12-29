(* The dispatcher owns attempts and outer effect records. The workspace owns
   the inner edit/undo protocol, which recovery can observe but cannot issue. *)
open Laccolith_core
open Laccolith_core.Types
open Laccolith_host
open Laccolith_provider
module Json = Yojson.Basic

type attempt = Admitted | Uncertain | Settled | Acknowledged | Cancelled_local | Settled_v1
type protocol = Read | Write_intent | Process
type admission = {id : string; protocol : protocol; call : Providers.assembled_tool_call}
type event =
  | Attempt of attempt * string
  | Effect_admitted of admission
  | Effect_settled of string

let protocol_for name = match Tool_dispatch.classify_risk name with
  | Read_only -> Read | Write_workspace -> Write_intent | Process_exec -> Process

let protocol_name = function
  | Read -> "read" | Write_intent -> "write-intent-v1" | Process -> "process-v1"

let operation id = Json.to_string (`Assoc ["operation_id", `String id])
let encode = function
  | Attempt (Admitted, id) -> "attempt_admitted",id
  | Attempt (Uncertain, id) -> "attempt_uncertain",id
  | Attempt (Settled, id) -> "attempt_settled",id
  | Attempt (Acknowledged, id) -> "attempt_acknowledged.v1",id
  | Attempt (Cancelled_local, id) -> "attempt_cancelled_local.v1",id
  | Attempt (Settled_v1, id) -> "attempt_settled.v1",operation id
  | Effect_settled id -> "effect_settled.v1",operation id
  | Effect_admitted {id;protocol;call} ->
      "effect_admitted.v1", Json.to_string (`Assoc [
        "operation_id", `String id; "protocol", `String (protocol_name protocol);
        "call_id", `String call.call_id; "tool", `String call.name;
        "arguments", `String call.arguments_json])

type scope = {workspace : Content_digest.t; session : Content_digest.t}
type edit = {
  receipt : string;
  operation_id : string option;
  scope : scope;
  tool : string;
  (* Canonical field order lets us compare all host-validated pre/postimage
     details, including the move destination and file mode, without reparsing. *)
  basis : (string * Json.t) list;
}
type undo = {id : string; path : Rel_path.t; scope : scope}
type edit_status = Intent | Applied | Not_applied
type record =
  | Dispatch of event
  | Verification of Verification_record.event
  | Edit of edit_status * edit
  | Undo_admitted of undo
  | Undo_not_applied of undo
  | Undone of string
  | Metadata

type problem = Malformed | Unsupported
exception Invalid of problem
let malformed () = raise (Invalid Malformed)
let identifier s = if String.trim s = "" || String.contains s '\000' then malformed () else s
let fields payload = match Json.from_string payload with
  | `Assoc fields ->
      let keys = List.map fst fields in
      if List.length keys <> List.length (List.sort_uniq String.compare keys) then malformed ();
      fields
  | _ -> malformed ()
let string fields key = match List.assoc_opt key fields with
  | Some (`String s) -> s | _ -> malformed ()
let id fields key = identifier (string fields key)
let sole key payload =
  let fields = fields payload in
  if List.length fields <> 1 then malformed ();
  id fields key

let scope fields =
  let digest key = match Content_digest.of_hex (string fields key) with
    | Ok digest -> digest | Error _ -> malformed () in
  {workspace=digest "workspace_scope"; session=digest "session_scope"}

let owned ~workspace ~session_id scope =
  Content_digest.equal scope.workspace (Content_digest.of_string workspace) &&
  Content_digest.equal scope.session (Content_digest.of_string session_id)

let matches_receipt edit (receipt:Laccolith_store.edit_receipt) =
  let matches key value = List.assoc_opt key edit.basis = Some (`String value) in
  edit.receipt = receipt.id && matches "path" receipt.rel_path &&
  matches "preimage" (Content_digest.to_hex receipt.preimage_digest) &&
  matches "postimage" (Content_digest.to_hex receipt.postimage_digest)

(* Earlier releases could copy malformed nested arguments from an interrupted
   admission into history. Check the exchange before any provider encoder
   consumes it, including legacy rows without an observation ID. *)
let valid_exchange payload =
  try
    let fields = fields payload in
    ignore (id fields "tool");
    ignore (id fields "call_id");
    ignore (string fields "result");
    Providers.valid_arguments_json (string fields "args")
  with Invalid _ | Yojson.Json_error _ -> false

let admission payload =
  let fields = fields payload in
  if List.length fields <> 5 then malformed ();
  let name = id fields "tool" in
  let call = {Providers.call_id=id fields "call_id"; name; arguments_json=string fields "arguments"} in
  (* A rejected tool call may have the wrong fields, but transcript replay
     still requires exactly the JSON object accepted by the wire parser. *)
  if not (Providers.valid_arguments_json call.arguments_json) then malformed ();
  let protocol = match string fields "protocol" with
    | "read" -> Read | "write-intent-v1" -> Write_intent | "process-v1" -> Process
    | _ -> raise (Invalid Unsupported) in
  if not (List.mem name Tool_registry.names) || protocol <> protocol_for name then malformed ();
  {id=id fields "operation_id"; protocol; call}

let edit status ~move payload =
  let fields = fields payload in
  if not (Workspace_tools.valid_edit_payload fields) then malformed ();
  let kind = string fields "kind" in
  if status = Applied && move <> (kind = "move") then malformed ();
  let proof = List.assoc_opt "installed_no_replace" fields in
  if proof <> (if status = Applied && kind = "create" then Some (`Bool true) else None) then malformed ();
  let operation_id = match List.assoc_opt "operation_id" fields with
    | Some `Null -> None | Some (`String s) -> Some (identifier s) | _ -> malformed () in
  let fields = match List.assoc_opt "installed_mode" fields with
    | None -> fields (* read legacy settlements, never infer their mode *)
    | Some (`Int mode) when status=Applied && kind="create" && mode>=0 && mode<=0o777 ->
        List.remove_assoc "installed_mode" fields
    | _ -> malformed () in
  let basis = List.remove_assoc "installed_no_replace" fields |> List.sort compare in
  let expected = match kind with "create" -> 8 | "move" -> 10 | _ -> 9 in
  if List.length basis <> expected then malformed ();
  Edit (status, {receipt=id fields "id"; operation_id; scope=scope fields;
                 tool=kind ^ "_file"; basis})

let undo payload =
  let fields = fields payload in
  if List.length fields <> 4 then malformed ();
  let path = match Rel_path.of_string (string fields "path") with
    | Ok path -> path | Error _ -> malformed () in
  {id=id fields "id"; path; scope=scope fields}

(* Match only records that can change the admission ledger. Conflict reports,
   uncertain-durability observations and ordinary metadata cannot settle it. *)
let families = [
  "verification_admitted"; "verification_settled"; "verification_acknowledged";
  "attempt_admitted"; "attempt_uncertain"; "attempt_settled";
  "attempt_acknowledged"; "attempt_cancelled_local"; "effect_admitted"; "effect_settled";
  "proc_admission"; "proc_settled"; "edit_admission"; "edit_settled"; "move_settled";
  "edit_not_applied"; "undo_admission"; "undo_not_applied"; "edit_undone"
]

let decode (kind,payload) =
  let attempt state = Dispatch (Attempt (state,identifier payload)) in
  try Ok (match kind with
    | "verification_admitted.v1" | "verification_settled.v1" | "verification_acknowledged.v1" ->
        (try Verification (Verification_record.decode (kind,payload))
         with Exit | Json.Util.Type_error _ -> malformed ())
    | "attempt_admitted" -> attempt Admitted
    | "attempt_uncertain" -> attempt Uncertain
    | "attempt_settled" -> attempt Settled
    | "attempt_acknowledged.v1" -> attempt Acknowledged
    | "attempt_cancelled_local.v1" -> attempt Cancelled_local
    | "attempt_settled.v1" -> Dispatch (Attempt (Settled_v1,sole "operation_id" payload))
    | "effect_admitted.v1" -> Dispatch (Effect_admitted (admission payload))
    | "effect_settled.v1" -> Dispatch (Effect_settled (sole "operation_id" payload))
    | "edit_admission.v1" -> edit Intent ~move:false payload
    | "edit_settled.v1" -> edit Applied ~move:false payload
    | "move_settled.v1" -> edit Applied ~move:true payload
    | "edit_not_applied.v1" -> edit Not_applied ~move:false payload
    | "undo_admission.v1" -> Undo_admitted (undo payload)
    | "undo_not_applied.v1" -> Undo_not_applied (undo payload)
    | "edit_undone.v1" -> Undone (sole "id" payload)
    | _ ->
        let family = match String.index_opt kind '.' with
          | None -> kind | Some i -> String.sub kind 0 i in
        if List.mem family families then raise (Invalid Unsupported);
        Metadata)
  with Invalid problem -> Error problem | Yojson.Json_error _ -> Error Malformed
