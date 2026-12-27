type mouse_button = Left | Middle | Right | Wheel_up | Wheel_down | None_btn
type mouse_kind = Press | Release | Move

type event =
  | Key_char of char
  | Key_enter
  | Key_shift_enter
  | Key_backspace
  | Key_tab
  | Key_shift_tab
  | Key_esc
  | Key_page_up
  | Key_page_down
  | Key_up
  | Key_down
  | Key_left
  | Key_right
  | Key_ctrl of char
  | Paste of { text : string; line_count : int; collapsed : bool }
  | Mouse of {
      kind : mouse_kind;
      button : mouse_button;
      col : int;
      row : int;
    }

(* Count terminal CR, LF and CRLF without normalizing the payload. *)
let count_lines s =
  let lines = ref (if s = "" then 0 else 1) in
  String.iteri (fun i -> function
    | '\r' -> incr lines
    | '\n' when i = 0 || s.[i - 1] <> '\r' -> incr lines
    | _ -> ()) s;
  !lines

let collapse line_count = line_count > 10

let sgr_mouse params final =
  let number s =
    if String.for_all (function '0'..'9' -> true | _ -> false) s then int_of_string_opt s
    else None in
  match String.split_on_char ';' params with
  | [b; x; y] -> (
      match number b, number x, number y with
      | Some b, Some col, Some row when col > 0 && row > 0 ->
          let button =
            if b land 64 <> 0 then (if b land 1 = 0 then Wheel_up else Wheel_down)
            else match b land 3 with
              | 0 -> Left | 1 -> Middle | 2 -> Right | _ -> None_btn in
          let kind = if b land 32 <> 0 then Move else if final = 'm' then Release else Press in
          Some (Mouse {kind; button; col; row})
      | _ -> None)
  | _ -> None

let csi_event params final =
  match params, final with
  | "5", '~' -> Some Key_page_up
  | "6", '~' -> Some Key_page_down
  | "", 'A' -> Some Key_up
  | "", 'B' -> Some Key_down
  | "", 'C' -> Some Key_right
  | "", 'D' -> Some Key_left
  | "", 'Z' -> Some Key_shift_tab
  | "13;2", 'u' -> Some Key_shift_enter
  | "27", 'u' -> Some Key_esc
  | "98;5", 'u' -> Some (Key_ctrl 'b')
  | "99;5", 'u' -> Some (Key_ctrl 'c')
  | "107;5", 'u' -> Some (Key_ctrl 'k')
  | "111;5", 'u' -> Some (Key_ctrl 'o')
  | "116;5", 'u' -> Some (Key_ctrl 't')
  | _, ('M' | 'm') when String.starts_with ~prefix:"<" params ->
      sgr_mouse (String.sub params 1 (String.length params - 1)) final
  | _ -> None

type phase =
  | Normal
  | Escape
  | Csi
  | Skip_csi
  | Ss3
  | Control_string of bool
  | Pasting of int

type state = { mutable phase : phase; buf : Buffer.t }

let create () = {phase=Normal; buf=Buffer.create 64}
let waiting_for_escape state = state.phase = Escape
let end_paste = "\x1b[201~"

(* Reuse a single state for every read on a terminal, including modal reads.
   An empty feed means an Escape-disambiguation timeout, not EOF. Never flush
   a partial CSI or paste, even if the paste's end marker is split. *)
let feed state bytes =
  let events = ref [] in
  let emit ev = events := ev :: !events in
  let rec consume c =
    match state.phase with
    | Pasting matched ->
        (* ESC occurs only at the start of the delimiter. Retain mismatched
           candidate bytes verbatim, and never rescan earlier chunks. *)
        Buffer.add_char state.buf c;
        let matched =
          if c = end_paste.[matched] then matched + 1
          else if c = '\x1b' then 1 else 0 in
        if matched < String.length end_paste then state.phase <- Pasting matched
        else (
          let text = Buffer.sub state.buf 0 (Buffer.length state.buf - matched) in
          Buffer.reset state.buf;
          state.phase <- Normal;
          let line_count = count_lines text in
          emit (Paste {text; line_count; collapsed=collapse line_count}))
    | Control_string escaped ->
        (* OSC/DCS/APC replies are not keystrokes. *)
        if c = '\x07' || (escaped && c = '\\') then state.phase <- Normal
        else state.phase <- Control_string (c = '\x1b')
    | Csi | Skip_csi ->
        if c = '\x1b' then state.phase <- Escape
        else if c >= '@' && c <= '~' then (
          let skip = state.phase = Skip_csi in
          let params = Buffer.contents state.buf in
          Buffer.clear state.buf;
          state.phase <- Normal;
          if not skip then (
            if params = "200" && c = '~' then state.phase <- Pasting 0
            else Option.iter emit (csi_event params c)))
        else if c < ' ' || c > '?' || Buffer.length state.buf >= 64 then
          state.phase <- Skip_csi
        else Buffer.add_char state.buf c
    | Ss3 ->
        state.phase <- Normal;
        Option.iter emit (csi_event "" c)
    | Escape ->
        state.phase <- Normal;
        (match c with
        | '[' -> Buffer.clear state.buf; state.phase <- Csi
        | 'O' -> state.phase <- Ss3
        | ']' | 'P' | '_' | '^' | 'X' -> state.phase <- Control_string false
        | '\r' | '\n' -> emit Key_shift_enter
        | _ -> emit Key_esc; consume c)
    | Normal ->
        match c with
        | '\x1b' -> state.phase <- Escape
        | '\r' | '\n' -> emit Key_enter
        | '\t' -> emit Key_tab
        | '\x7f' | '\x08' -> emit Key_backspace
        | '\x01'..'\x1a' -> emit (Key_ctrl (Char.chr (Char.code c + Char.code 'a' - 1)))
        | _ -> emit (Key_char c)
  in
  if bytes = "" && waiting_for_escape state then (state.phase <- Normal; emit Key_esc)
  else String.iter consume bytes;
  List.rev !events

let parse_bytes bytes =
  let state = create () in
  let events = feed state bytes in
  if waiting_for_escape state then events @ feed state "" else events
