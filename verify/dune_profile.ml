(* The public request, executed invocation and evidence obligation must all
   describe the same built-in target, including when replay runs offline. *)
open Laccolith_core

type t = {purpose:Evidence.purpose; target:string; args:string list}

let timeout_ms = 600_000

let find name =
  let build purpose target = Some {purpose;target;args=["build";target]} in
  match name with
  | "test" -> Some {purpose=Test;target="@runtest";args=["runtest"]}
  | "build" -> build Build "@all"
  | "compile" -> build Compile "@check"
  | "format" -> build Format "@fmt"
  | "lint" -> build Lint "@lint"
  | _ -> None

let request t = "dune" :: t.args

let command t =
  "/tools/dune" :: t.args @ ["--root"; "."; "--build-dir"; "/scratch/build"; "--no-config"; "-j"; "4"] @
  (if t.purpose=Test then ["--force"; "--trace-file=/scratch/actions.csexp"] else [])
