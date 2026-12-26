module Rel_path : sig
  type t

  type error =
    | Empty
    | Absolute_path
    | Trailing_slash
    | Invalid_segment of string
    | Contains_nul

  val of_string : string -> (t, error) result
  val to_string : t -> string
  val equal : t -> t -> bool
  val error_to_string : error -> string
end

module Content_digest : sig
  type t

  val of_string : string -> t
  val of_hex : string -> (t, string) result
  val to_hex : t -> string
  val equal : t -> t -> bool
end

module Id : sig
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

  type 'a t

  val workspace : string -> workspace t
  val session : string -> session t
  val command : string -> command t
  val attempt : string -> attempt t
  val claim : string -> claim t
  val run : string -> run t
  val turn : string -> turn t
  val step : string -> step t
  val call : string -> call t
  val artifact : string -> artifact t
  val receipt : string -> receipt t

  val to_string : 'a t -> string
  val equal : 'a t -> 'a t -> bool
end

module Make_capability () : sig
  type read_scope =
    | Whole
    | Lines of { start_line : int; end_line : int }

  type read_cap
  type edit_lease

  val read_workspace : read_cap -> Id.workspace Id.t
  val read_path : read_cap -> Rel_path.t
  val read_scope : read_cap -> read_scope
  val read_digest : read_cap -> Content_digest.t
  val read_generation : read_cap -> int

  val lease_workspace : edit_lease -> Id.workspace Id.t
  val lease_path : edit_lease -> Rel_path.t
  val lease_basis : edit_lease -> Content_digest.t
  val lease_run : edit_lease -> Id.run Id.t
  val lease_generation : edit_lease -> int
  val lease_is_revoked : edit_lease -> bool
  val revoke_lease : edit_lease -> edit_lease

  (** Restricted minting module: only [laccolith-host] may invoke this after
      verifying workspace trust and capability policy. *)
  module Host_mint : sig
    val issue_read_cap :
      workspace:Id.workspace Id.t ->
      path:Rel_path.t ->
      scope:read_scope ->
      digest:Content_digest.t ->
      generation:int ->
      read_cap

    val issue_edit_lease :
      workspace:Id.workspace Id.t ->
      path:Rel_path.t ->
      basis:Content_digest.t ->
      run:Id.run Id.t ->
      generation:int ->
      edit_lease
  end
end
