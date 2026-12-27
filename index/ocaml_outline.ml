open Parsetree

(* Parsing uses compiler-wide lexer and diagnostic state. Never print warnings
   or source excerpts from a workspace file to the terminal. *)
let parser_lock = Mutex.create ()

let parse ~interface ~rel_path content =
  Mutex.protect parser_lock (fun () ->
    let warning = !Location.warning_reporter and alert = !Location.alert_reporter in
    Fun.protect ~finally:(fun () ->
      Location.warning_reporter := warning;
      Location.alert_reporter := alert)
      (fun () ->
        Location.warning_reporter := (fun _ _ -> None);
        Location.alert_reporter := (fun _ _ -> None);
        let input = Lexing.from_string content in
        Location.init input rel_path;
        if interface then `Signature (Parse.interface input)
        else `Structure (Parse.implementation input)))

(* A #line directive can replace the logical filename and line number.
   Anchor every range to the physical bytes of the supplied file. *)
let physical_line content =
  let starts = ref [0] in
  String.iteri (fun i c -> if c = '\n' then starts := (i + 1) :: !starts) content;
  let starts = Array.of_list (List.rev !starts) in
  fun offset ->
    let rec search lo hi =
      if lo = hi then lo
      else
        let mid = (lo + hi) / 2 in
        if starts.(mid) <= offset then search (mid + 1) hi else search lo mid
    in
    search 0 (Array.length starts)

(* Walk only the binding pattern, never its expression or attribute payload.
   The standard iterator handles differences in tuple patterns across OCaml
   versions. Both sides of an or-pattern bind the same variables. *)
let pattern_names add pattern =
  let default = Ast_iterator.default_iterator in
  let pat (self : Ast_iterator.iterator) p =
    match p.ppat_desc with
    | Ppat_var name -> add name.txt
    | Ppat_alias (inner, name) -> self.pat self inner; add name.txt
    | Ppat_or (left, _) -> self.pat self left
    | _ -> default.pat self p
  in
  let iterator = { default with pat; payload = (fun _ _ -> ()) } in
  iterator.pat iterator pattern

let extract ~interface ~rel_path ~content ~emit =
  let parsed = parse ~interface ~rel_path content in
  let line = physical_line content in
  let add prefix kind (loc : Location.t) name =
    let first = loc.loc_start.pos_cnum in
    let last = max first (loc.loc_end.pos_cnum - 1) in
    emit kind (prefix ^ name) (line first) (line last)
  in
  let types prefix = List.iter (fun t -> add prefix "type" t.ptype_loc t.ptype_name.txt) in
  let exception_ prefix e = add prefix "exception" e.ptyexn_loc e.ptyexn_constructor.pext_name.txt in
  let classes prefix kind = List.iter (fun c -> add prefix kind c.pci_loc c.pci_name.txt) in
  let rec module_type prefix t =
    match t.pmty_desc with
    | Pmty_signature items -> List.iter (signature_item prefix) items
    | Pmty_functor (_, result) | Pmty_with (result, _) -> module_type prefix result
    | Pmty_ident _ | Pmty_typeof _ | Pmty_extension _ | Pmty_alias _ -> ()
  and module_type_decl prefix decl =
    let name = decl.pmtd_name.txt in
    add prefix "module type" decl.pmtd_loc name;
    Option.iter (module_type (prefix ^ name ^ ".")) decl.pmtd_type
  and module_decl prefix decl =
    Option.iter (fun name ->
      add prefix "module" decl.pmd_loc name;
      module_type (prefix ^ name ^ ".") decl.pmd_type) decl.pmd_name.txt
  and signature_item prefix item =
    match item.psig_desc with
    | Psig_value v -> add prefix (if v.pval_prim = [] then "val" else "external")
        v.pval_loc v.pval_name.txt
    | Psig_type (_, ts) -> types prefix ts
    | Psig_exception e -> exception_ prefix e
    | Psig_module m -> module_decl prefix m
    | Psig_recmodule ms -> List.iter (module_decl prefix) ms
    | Psig_modtype m -> module_type_decl prefix m
    | Psig_class cs -> classes prefix "class" cs
    | Psig_class_type cs -> classes prefix "class type" cs
    | Psig_open _ | Psig_include _ | Psig_attribute _ | Psig_extension _
    | Psig_typext _ | Psig_typesubst _ | Psig_modsubst _ | Psig_modtypesubst _ -> ()
  in
  let rec module_expr prefix m =
    match m.pmod_desc with
    | Pmod_structure items -> List.iter (structure_item prefix) items
    | Pmod_constraint (body, _) | Pmod_functor (_, body) -> module_expr prefix body
    | Pmod_ident _ | Pmod_apply _ | Pmod_apply_unit _ | Pmod_unpack _ | Pmod_extension _ -> ()
  and module_binding prefix m =
    Option.iter (fun name ->
      add prefix "module" m.pmb_loc name;
      module_expr (prefix ^ name ^ ".") m.pmb_expr) m.pmb_name.txt
  and structure_item prefix item =
    match item.pstr_desc with
    | Pstr_value (_, bindings) -> List.iter (fun binding ->
        let kind = match binding.pvb_expr.pexp_desc with Pexp_function _ -> "fn" | _ -> "let" in
        pattern_names (add prefix kind binding.pvb_loc) binding.pvb_pat) bindings
    | Pstr_primitive v -> add prefix "external" v.pval_loc v.pval_name.txt
    | Pstr_type (_, ts) -> types prefix ts
    | Pstr_exception e -> exception_ prefix e
    | Pstr_module m -> module_binding prefix m
    | Pstr_recmodule ms -> List.iter (module_binding prefix) ms
    | Pstr_modtype m -> module_type_decl prefix m
    | Pstr_class cs -> classes prefix "class" cs
    | Pstr_class_type cs -> classes prefix "class type" cs
    | Pstr_eval _ | Pstr_typext _ | Pstr_open _ | Pstr_include _
    | Pstr_attribute _ | Pstr_extension _ -> ()
  in
  match parsed with
  | `Structure items -> List.iter (structure_item "") items
  | `Signature items -> List.iter (signature_item "") items
