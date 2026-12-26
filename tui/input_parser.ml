type mouse_button =
  | Left
  | Middle
  | Right
  | Wheel_up
  | Wheel_down
  | None_btn

type mouse_kind =
  | Press
  | Release
  | Move

type event =
  | Key_char of char
  | Key_enter
  | Key_shift_enter
  | Key_backspace
  | Key_tab
  | Key_shift_tab
  | Key_esc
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

let count_lines s =
  if s = "" then 0 else List.length (String.split_on_char '\n' s)

let find_sub ~haystack ~needle ~from =
  let hlen = String.length haystack in
  let nlen = String.length needle in
  let rec loop i =
    if i + nlen > hlen then None
    else if String.sub haystack i nlen = needle then Some i
    else loop (i + 1)
  in
  loop from

let parse_sgr_mouse s start =
  (* s.[start] is '<', format: <btn;col;rowM or <btn;col;rowm *)
  let len = String.length s in
  let rec find_end i =
    if i >= len then None
    else if s.[i] = 'M' || s.[i] = 'm' then Some (i, s.[i])
    else find_end (i + 1)
  in
  match find_end (start + 1) with
  | None -> None
  | Some (end_idx, term) -> (
      let body = String.sub s (start + 1) (end_idx - start - 1) in
      match String.split_on_char ';' body with
      | [ b_s; c_s; r_s ] -> (
          match
            (int_of_string_opt b_s, int_of_string_opt c_s, int_of_string_opt r_s)
          with
          | Some b, Some col, Some row ->
              let is_motion = b land 32 <> 0 in
              let is_wheel = b land 64 <> 0 in
              let button =
                if is_wheel then
                  if b land 1 = 0 then Wheel_up else Wheel_down
                else
                  match b land 3 with
                  | 0 -> Left
                  | 1 -> Middle
                  | 2 -> Right
                  | _ -> None_btn
              in
              let kind =
                if is_motion then Move
                else if term = 'm' then Release
                else Press
              in
              Some (Mouse { kind; button; col; row }, end_idx + 1)
          | _ -> None)
      | _ -> None)

let parse_bytes s =
  let len = String.length s in
  let rec loop i acc =
    if i >= len then List.rev acc
    else
      match s.[i] with
      | '\x1b' ->
          if i + 1 >= len then loop (i + 1) (Key_esc :: acc)
          else if s.[i + 1] = '[' then
            (* Bracketed paste \x1b[200~ ... \x1b[201~ *)
            if i + 6 <= len && String.sub s i 6 = "\x1b[200~" then
              match find_sub ~haystack:s ~needle:"\x1b[201~" ~from:(i + 6) with
              | Some end_pos ->
                  let text = String.sub s (i + 6) (end_pos - (i + 6)) in
                  let line_count = count_lines text in
                  let ev =
                    Paste { text; line_count; collapsed = line_count > 10 }
                  in
                  loop (end_pos + 6) (ev :: acc)
              | None ->
                  let text = String.sub s (i + 6) (len - (i + 6)) in
                  let line_count = count_lines text in
                  let ev =
                    Paste { text; line_count; collapsed = line_count > 10 }
                  in
                  loop len (ev :: acc)
            (* SGR mouse \x1b[<...M/m *)
            else if i + 2 < len && s.[i + 2] = '<' then
              match parse_sgr_mouse s (i + 2) with
              | Some (ev, next_i) -> loop next_i (ev :: acc)
              | None -> loop (i + 3) acc
            (* Kitty Shift+Enter \x1b[13;2u *)
            else if i + 7 <= len && String.sub s i 7 = "\x1b[13;2u" then
              loop (i + 7) (Key_shift_enter :: acc)
            (* Standard arrows & Shift+Tab *)
            else if i + 2 < len then
              match s.[i + 2] with
              | 'A' -> loop (i + 3) (Key_up :: acc)
              | 'B' -> loop (i + 3) (Key_down :: acc)
              | 'C' -> loop (i + 3) (Key_right :: acc)
              | 'D' -> loop (i + 3) (Key_left :: acc)
              | 'Z' -> loop (i + 3) (Key_shift_tab :: acc)
              | _ -> loop (i + 3) acc
            else loop (i + 2) (Key_esc :: acc)
          else if s.[i + 1] = '\r' || s.[i + 1] = '\n' then
            loop (i + 2) (Key_shift_enter :: acc)
          else loop (i + 1) (Key_esc :: acc)
      | '\r' | '\n' -> loop (i + 1) (Key_enter :: acc)
      | '\t' -> loop (i + 1) (Key_tab :: acc)
      | '\x7f' | '\x08' -> loop (i + 1) (Key_backspace :: acc)
      | c when Char.code c >= 1 && Char.code c <= 26 ->
          let letter = Char.chr (Char.code c + Char.code 'a' - 1) in
          loop (i + 1) (Key_ctrl letter :: acc)
      | c -> loop (i + 1) (Key_char c :: acc)
  in
  loop 0 []
