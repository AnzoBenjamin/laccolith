(** Scope and bound blocking jobs. Neither the capability table nor journal
    settlement may cross this boundary. A submitted job is joined on exit. *)
val with_pool : capacity:int -> (unit -> 'a) -> 'a
val run : ?label:string -> (unit -> 'a) -> 'a

(** Join and discard late results of read-only operations. The function
    must return ordinary data, with no outstanding resources or effects. *)
val observe : ?label:string -> (unit -> 'a) -> 'a
val cleanup : (unit -> unit) -> unit
val blocking : label:string -> (unit -> 'a) -> 'a
val worker : Laccolith_sys.worker
