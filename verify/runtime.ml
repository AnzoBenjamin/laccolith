(* Materialize a finite OCaml bytecode and shell runtime. Every file in the
   image is a checked copy. In particular a PATH entry never becomes a mount.
   Apple system executables stay on the sealed system volume. *)
open Native_dependencies
let ( / ) = Filename.concat
type file = {
  source : string;
  target : string;
  mode : int;
  digest : string;
  dependencies : string list;
  staged : bool;
}
type t = file list

let hash contents = Digest.BLAKE256.(to_hex (string contents))

let read_file path =
  let st = Unix.stat path in
  require (st.st_kind = Unix.S_REG && st.st_size > 0 && st.st_size <= 128 * 1024 * 1024)
    "invalid runtime file";
  let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 in
  let ch = Unix.in_channel_of_descr fd in
  Fun.protect ~finally:(fun () -> close_in_noerr ch) (fun () ->
    let now = Unix.fstat fd in
    require (now.st_dev = st.st_dev && now.st_ino = st.st_ino && now.st_size = st.st_size && now.st_kind = Unix.S_REG) "runtime file changed during capture";
    let bytes = really_input_string ch st.st_size in
    st.st_perm, bytes)

let guard f =
  try Ok (f ()) with
  | Unsupported reason -> Error reason
  | Unix.Unix_error (err, _, path) ->
      Error (Filename.basename path ^ ": " ^ Unix.error_message err)
  | Not_found | Invalid_argument _ | End_of_file | Sys_error _ ->
      Error "unreadable or malformed runtime input"

let capture ~macos ~checker ~launcher = guard (fun () ->
  let files = Hashtbl.create 128 and budget = ref (256 * 1024 * 1024) in
  let add ~staged ~source ~target inspect =
    let source = Unix.realpath source in
    match Hashtbl.find_opt files target with
    | Some other -> require (other.source = source) "ambiguous runtime path"; []
    | None ->
        let mode, bytes = read_file source in
        budget := !budget - String.length bytes;
        require (!budget >= 0 && Hashtbl.length files < 1024) "runtime too large";
        let dependencies = inspect bytes in
        Hashtbl.add files target
          {source; target; mode; digest=hash bytes; dependencies; staged};
        dependencies in
  let data ~staged source target =
    ignore (add ~staged ~source ~target (fun _ -> [])) in
  data ~staged:false launcher launcher;
  if macos then (
    let version = "/System/Library/CoreServices/SystemVersion.plist" in
    data ~staged:false version version);
  let resolve arch name =
    ["/lib/" ^ arch; "/usr/lib/" ^ arch; "/usr/lib"; "/lib"; "/lib64"; "/usr/lib64"]
    |> List.map (fun dir -> dir / name)
    |> List.find Sys.file_exists in
  let queue = Queue.create () in
  let native source target =
    let inspect bytes =
      if macos then macho bytes else (
        let arch, interpreter, needed = elf bytes in
        let loader = match interpreter with
          | None -> []
          | Some ("/lib64/ld-linux-x86-64.so.2" | "/lib/ld-linux-aarch64.so.1"
                  | "/usr/lib/ld-linux-x86-64.so.2" as path) ->
              [path]
          | Some path -> raise (Unsupported ("unsupported ELF interpreter: " ^ path)) in
        loader @ List.map (fun name -> "/lib" / name) needed
        |> List.map (fun path -> path, resolve arch (Filename.basename path))
        |> List.map (fun (path, src) -> Queue.add (src,path) queue; path)) in
    Unix.access source [Unix.R_OK];
    ignore (add ~staged:true ~source ~target inspect)
  in
  let binary source target =
    Unix.access source [Unix.X_OK];
    native source target in
  let compiler = Laccolith_sys.Proc.executable "ocamlc" |> Unix.realpath in
  let bin = Filename.dirname compiler in
  let stdlib = Filename.dirname bin / "lib" / "ocaml" in
  binary checker "/tools/dune";
  binary compiler "/tools/ocamlc";
  List.iter (fun name ->
    let source = bin / name in
    if Sys.file_exists source then binary source ("/tools" / name))
    ["ocamlrun"; "ocamldep"; "ocamlc.opt"; "ocamlopt"; "ocamlopt.opt"];
  let tools = ["/bin/bash"; "/bin/sh"; "/usr/bin/grep"; "/usr/bin/env";
               "/usr/bin/true"; "/usr/bin/false"; "/bin/cat"] in
  List.iter (fun path ->
    if macos then data ~staged:false path path else binary path path) tools;
  while not (Queue.is_empty queue) do
    let source, target = Queue.take queue in
    native source target
  done;
  let selected name = List.mem (Filename.extension name)
      [".cmi"; ".cma"; ".cmo"; ".cmx"; ".cmxa"; ".a"] in
  let names = Sys.readdir stdlib |> Array.to_list |> List.filter selected in
  List.iter (fun name -> data ~staged:true (stdlib / name) ("/tools/stdlib" / name))
    (List.sort_uniq String.compare ("Makefile.config" :: "stdlib.cmi" ::
      "stdlib.cma" :: "std_exit.cmo" :: names));
  Hashtbl.to_seq_values files |> List.of_seq |> List.sort (fun a b -> String.compare a.target b.target))

let materialize root files = guard (fun () ->
  let rec mkdir path =
    if path <> root && not (Sys.file_exists path) then (
      mkdir (Filename.dirname path);
      Unix.mkdir path 0o700) in
  List.iter (fun file ->
    if file.staged then (
      let path = root ^ file.target in
      mkdir (Filename.dirname path);
      let mode, bytes = read_file file.source in
      require (mode = file.mode && hash bytes = file.digest) "runtime input changed";
      Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
        0o600 path (fun ch -> output_string ch bytes);
      Unix.chmod path (if mode land 0o111 = 0 then 0o400 else 0o500))) files)

let json files =
  `List (List.map (fun file ->
    `Assoc ["path", `String file.source; "target", `String file.target;
            "staged", `Bool file.staged;
            "identity", `Assoc ["mode", `Int file.mode; "blake2b_256", `String file.digest];
            "dependencies", `List (List.map (fun name -> `String name) file.dependencies)]) files)
