type t = { model_ms : int; command_ms : int }

let defaults = {model_ms=300_000; command_ms=600_000}

(* Fit both the native process timeout and curl's signed millisecond range.
   Neither zero (unbounded in curl) nor partial/overflowing numbers are valid. *)
let parse name default = function
  | None -> Ok default
  | Some value ->
      let decimal = String.for_all (function '0'..'9' -> true | _ -> false) value in
      match if decimal then int_of_string_opt value else None with
      | Some n when n > 0 && n <= 2_147_483_647 -> Ok n
      | _ -> Error (name ^ " must be a whole number of milliseconds from 1 to 2147483647")

let resolve ~model_ms ~command_ms =
  let ( let* ) = Result.bind in
  let* model_ms = parse "--model-timeout-ms / LACCOLITH_MODEL_TIMEOUT_MS" defaults.model_ms model_ms in
  let* command_ms = parse "--command-timeout-ms / LACCOLITH_COMMAND_TIMEOUT_MS" defaults.command_ms command_ms in
  Ok {model_ms; command_ms}
