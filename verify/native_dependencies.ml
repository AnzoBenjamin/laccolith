(* Passive inspection only. Never ask the loader (or the file itself) what it
   would load. The supported layouts are deliberately narrow. Loader search
   paths embedded in a checker cannot introduce new host directories. *)
exception Unsupported of string
let require condition message = if not condition then raise (Unsupported message)

let uint64 bytes offset =
  let i = String.get_int64_le bytes offset in
  require (i >= 0L && i <= Int64.of_int max_int) "invalid offset";
  Int64.to_int i

let uint32 bytes offset = Int32.to_int (String.get_int32_le bytes offset) land 0xffffffff

let terminated bytes start length =
  let stop = String.index_from bytes start '\000' in
  require (stop > start && stop - start < length) "invalid dependency name";
  String.sub bytes start (stop - start)

(* ELF64 little-endian. Use program headers, including PT_INTERP, rather
   than section names which can be absent in a stripped executable. *)
let elf bytes =
  require (String.starts_with ~prefix:"\127ELF\002\001\001" bytes) "expected native ELF64";
  let u64 = uint64 bytes and u16 = String.get_uint16_le bytes in
  let arch = match u16 18 with
    | 62 -> "x86_64-linux-gnu"
    | 183 -> "aarch64-linux-gnu"
    | _ -> raise (Unsupported "unsupported architecture") in
  let offset = u64 32 and count = u16 56 in
  require (u16 54 = 56 && count <= 128) "invalid program headers";
  let segments = ref [] and dynamic = ref None and interpreter = ref None in
  let paths = ref [] in
  for i = 0 to count - 1 do
    let h = offset + i * 56 in
    let start = u64 (h + 8) and size = u64 (h + 32) in
    require (start <= String.length bytes - size) "truncated segment";
    match uint32 bytes h with
    | 1 -> segments := (u64 (h + 16), start, size) :: !segments
    | 2 ->
        require (!dynamic = None && size <= 65536) "invalid dynamic segment";
        dynamic := Some (start, size)
    | 3 ->
        require (!interpreter = None) "multiple interpreters";
        interpreter := Some (terminated bytes start size)
    | _ -> ()
  done;
  let rec entries cursor limit strings size needed =
    require (cursor <= limit - 16) "unterminated dynamic segment";
    let tag = u64 cursor and value () = u64 (cursor + 8) in
    let next = entries (cursor + 16) limit in
    match tag with
    | 0 ->
        let addr, base, _ = List.find (fun (addr, _, len) ->
          strings >= addr && strings - addr <= len - size) !segments in
        List.iter (fun offset ->
          require (offset < size) "invalid runtime search policy";
          let path = terminated bytes (base + (strings - addr) + offset) (size - offset) in
          require (List.for_all (function "/lib" | "/usr/lib" | "/lib64" | "/usr/lib64" -> true | _ -> false)
                     (String.split_on_char ':' path)) "custom loader search policy") !paths;
        List.rev_map (fun index ->
          require (index < size) "invalid string table offset";
          let name = terminated bytes (base + (strings - addr) + index) (size - index) in
          require (Filename.basename name = name && name <> "." && name <> "..")
            "unsupported library path";
          name) needed
    | 1 -> next strings size (value () :: needed)
    | 5 -> next (value ()) size needed
    | 10 -> next strings (value ()) needed
    | 15 | 29 -> paths := value () :: !paths; next strings size needed
    | 0x6ffffefc | 0x6ffffefb | 0x7ffffffd | 0x7fffffff ->
        raise (Unsupported "custom loader search or audit policy")
    | _ -> next strings size needed in
  match !dynamic with
  | None -> raise (Unsupported "missing dynamic segment")
  | Some (start, len) -> arch, !interpreter, entries start (start + len) 0 0 []

(* Native thin Mach-O checkers only. The sealed Apple runtime is identified
   by its OS build. Reject relocatable or external library references. *)
let macho bytes =
  let u32 = uint32 bytes in
  require (u32 0 = 0xfeedfacf && u32 12 = 2) "expected native Mach-O executable";
  let count = u32 16 and limit = 32 + u32 20 in
  require (count <= 1024 && limit <= String.length bytes) "invalid load commands";
  let rec commands i start acc =
    if i = count then (
      require (start = limit && acc <> []) "incomplete load commands";
      List.rev acc)
    else (
      let tag = u32 start land 0x7fffffff and size = u32 (start + 4) in
      require (size >= 8 && start <= limit - size) "invalid load command";
      let acc = match tag with
        | 0xc | 0xe | 0x18 | 0x1f | 0x20 | 0x23 ->
            let offset = u32 (start + 8) in
            let path = terminated bytes (start + offset) (size - offset) in
            require ((String.starts_with ~prefix:"/usr/lib/" path ||
              String.starts_with ~prefix:"/System/Library/" path) &&
              not (List.mem ".." (String.split_on_char '/' path))) "external dylib";
            path :: acc
        | 0x27 -> raise (Unsupported "embedded dyld environment")
        | _ -> acc in
      commands (i + 1) (start + size) acc) in
  commands 0 32 []
