module Rel_path = struct
  type t = string

  type error =
    | Empty
    | Absolute_path
    | Trailing_slash
    | Invalid_segment of string
    | Contains_nul

  let of_string s =
    let len = String.length s in
    if len = 0 then Error Empty
    else if String.contains s '\x00' then Error Contains_nul
    else if s.[0] = '/' then Error Absolute_path
    else if s.[len - 1] = '/' then Error Trailing_slash
    else
      let segments = String.split_on_char '/' s in
      let rec check = function
        | [] -> Ok s
        | seg :: rest ->
            if seg = "" || seg = "." || seg = ".." then
              Error (Invalid_segment seg)
            else check rest
      in
      check segments

  let to_string t = t
  let equal = String.equal

  let error_to_string = function
    | Empty -> "empty_path"
    | Absolute_path -> "absolute_path_rejected"
    | Trailing_slash -> "trailing_slash_rejected"
    | Invalid_segment seg -> Printf.sprintf "invalid_segment(%s)" seg
    | Contains_nul -> "nul_byte_rejected"
end

module Content_digest = struct
  type t = string

  let of_string s = Digest.BLAKE256.string s |> Digest.BLAKE256.to_hex

  let is_hex c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

  let of_hex s =
    if String.length s <> 64 then Error "invalid_digest_length"
    else
      let ok = ref true in
      String.iter (fun c -> if not (is_hex c) then ok := false) s;
      if !ok then Ok (String.lowercase_ascii s) else Error "invalid_digest_hex"

  let to_hex t = t
  let equal = String.equal
end

module Id = struct
  type workspace
  type session
  type run
  type command
  type attempt
  type claim
  type turn
  type step
  type call
  type artifact
  type receipt

  type 'a t = string

  let workspace s = s
  let session s = s
  let command s = s
  let attempt s = s
  let claim s = s
  let run s = s
  let turn s = s
  let step s = s
  let call s = s
  let artifact s = s
  let receipt s = s

  let to_string t = t
  let equal = String.equal
end

module Make_capability () = struct
  type read_scope =
    | Whole
    | Lines of { start_line : int; end_line : int }

  type read_cap = {
    rc_workspace : Id.workspace Id.t;
    rc_path : Rel_path.t;
    rc_scope : read_scope;
    rc_digest : Content_digest.t;
    rc_generation : int;
  }

  type edit_lease = {
    el_workspace : Id.workspace Id.t;
    el_path : Rel_path.t;
    el_basis : Content_digest.t;
    el_run : Id.run Id.t;
    el_generation : int;
    el_revoked : bool;
  }

  let read_workspace c = c.rc_workspace
  let read_path c = c.rc_path
  let read_scope c = c.rc_scope
  let read_digest c = c.rc_digest
  let read_generation c = c.rc_generation

  let lease_workspace l = l.el_workspace
  let lease_path l = l.el_path
  let lease_basis l = l.el_basis
  let lease_run l = l.el_run
  let lease_generation l = l.el_generation
  let lease_is_revoked l = l.el_revoked
  let revoke_lease l = { l with el_revoked = true }

  module Host_mint = struct
    let issue_read_cap ~workspace ~path ~scope ~digest ~generation =
      {
        rc_workspace = workspace;
        rc_path = path;
        rc_scope = scope;
        rc_digest = digest;
        rc_generation = generation;
      }

    let issue_edit_lease ~workspace ~path ~basis ~run ~generation =
      {
        el_workspace = workspace;
        el_path = path;
        el_basis = basis;
        el_run = run;
        el_generation = generation;
        el_revoked = false;
      }
  end
end
