(* Compile a bounded Git-style pattern once. A star never consumes a slash.
   Recursive stars are independent path components. Neither matcher expands
   alternatives recursively, so repeated stars do not cause exponential work. *)
type token = Literal of char | Any | Star | Class of bool * (char * char) list
type part = Recursive | Segment of token array
type t = Basename of token array | Rooted of part array
exception Unsupported

let segment text =
  let n = String.length text in
  if n = 0 || text = "." || text = ".." then raise Unsupported;
  let char_at i =
    if i >= n then raise Unsupported;
    if text.[i] <> '\\' then text.[i], i+1
    else if i+1 >= n then raise Unsupported else text.[i+1], i+2 in
  let rec ranges i acc =
    if i >= n || (text.[i]='[' && i+1<n && text.[i+1]=':') then raise Unsupported;
    if text.[i]=']' && acc<>[] then acc,i+1 else
    let a,j = char_at i in
    if j+1<n && text.[j]='-' && text.[j+1]<>']' then (
      let b,k = char_at (j+1) in
      if a>b then raise Unsupported;
      ranges k ((a,b)::acc))
    else ranges j ((a,a)::acc) in
  let rec loop i acc =
    if i=n then Array.of_list (List.rev acc) else
    match text.[i] with
    | '*' -> loop (i+1) (match acc with Star::_ -> acc | _ -> Star::acc)
    | '?' -> loop (i+1) (Any::acc)
    | '[' ->
        let negated = i+1<n && (text.[i+1]='!' || text.[i+1]='^') in
        let members,next = ranges (if negated then i+2 else i+1) [] in
        loop next (Class (negated,members)::acc)
    | _ -> let c,j = char_at i in loop j (Literal c::acc) in
  loop 0 []

let compile pattern =
  if String.length pattern > 1024 || String.contains pattern '\000' then raise Unsupported;
  if not (String.contains pattern '/') then Basename (segment pattern) else
  let parts = match String.split_on_char '/' pattern with ""::tail -> tail | parts -> parts in
  if List.length parts > 128 then raise Unsupported;
  Rooted (Array.of_list (List.map (function "**" -> Recursive | p -> Segment (segment p)) parts))

let glob pattern =
  let pattern = if pattern="" then "*" else pattern in
  try Ok (compile pattern) with Unsupported -> Error "Unsupported or malformed glob pattern"

let matches_token token c = match token with
  | Literal a -> c=a
  | Any -> true
  | Star -> false
  | Class (negated,ranges) -> List.exists (fun (a,b) -> a<=c && c<=b) ranges <> negated

(* On mismatch, only the most recent wildcard can consume another item. *)
let wildcard ~count ~length ~star ~equal =
  let rec loop p i retry start =
    if p<count && star p then loop (p+1) i (p+1) i
    else if i=length then p=count
    else if p<count && equal p i then loop (p+1) (i+1) retry start
    else if retry>=0 && start<length then loop retry (start+1) retry (start+1)
    else false in
  loop 0 0 (-1) 0

let matches_segment pattern name =
  wildcard ~count:(Array.length pattern) ~length:(String.length name)
    ~star:(fun p -> pattern.(p)=Star)
    ~equal:(fun p i -> matches_token pattern.(p) name.[i])

let matches ~depth ~name ~parts = function
  | Basename segment -> matches_segment segment name
  | Rooted pattern ->
      let parts = Lazy.force parts in
      let length = Array.length parts - depth and count = Array.length pattern in
      (* A trailing slash-double-star covers contents, not the parent itself. *)
      let length = if pattern.(count-1)=Recursive then length-1 else length in
      length >= 0 && wildcard ~count ~length ~star:(fun p -> pattern.(p)=Recursive)
        ~equal:(fun p i -> match pattern.(p) with
          | Recursive -> false | Segment segment -> matches_segment segment parts.(depth+i))

type rule = { pattern : t; depth : int; directory : bool; ignore : bool }
let drop_last s = String.sub s 0 (String.length s-1)
let rule ~depth line =
  let line = if String.ends_with ~suffix:"\r" line then drop_last line else line in
  let rec escaped i = i>=0 && line.[i]='\\' && not (escaped (i-1)) in
  let rec trim i =
    if i>=0 && line.[i]=' ' && not (escaped (i-1)) then trim (i-1) else i+1 in
  let line = String.sub line 0 (trim (String.length line-1)) in
  if line="" || line.[0]='#' then None else
  let ignore = line.[0]<>'!' in
  let line = if ignore then line else String.sub line 1 (String.length line-1) in
  let directory = String.ends_with ~suffix:"/" line in
  let line = if directory then drop_last line else line in
  if line="" then None else Some {depth;ignore;directory;pattern=compile line}

let extend ~depth inherited bytes =
  if String.contains bytes '\000' then raise Unsupported;
  let rec add remaining rules = function
    | [] -> rules
    | line::lines -> match rule ~depth line with
      | None -> add remaining rules lines
      | Some _ when remaining=0 -> raise Unsupported
      | Some r -> add (remaining-1) (r::rules) lines in
  add (4096 - List.length inherited) inherited (String.split_on_char '\n' bytes)

let ignored ~name ~parts ~directory rules =
  List.find_map (fun r ->
    if (directory || not r.directory) && matches ~depth:r.depth ~name ~parts r.pattern
    then Some r.ignore else None) rules |> Option.value ~default:false
