(* Materialize a finite OCaml and native build runtime. Every file in the
   image is a checked copy. In particular a PATH entry never becomes a mount.
   Apple system executables stay on the sealed system volume. *)
open Native_dependencies
let ( / ) = Filename.concat
type source = Host of string | Generated of string
type file = {
  source : source;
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
  require (st.st_kind = Unix.S_REG && st.st_size >= 0 && st.st_size <= 256 * 1024 * 1024)
    "invalid runtime file";
  let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 in
  let ch = Unix.in_channel_of_descr fd in
  Fun.protect ~finally:(fun () -> close_in_noerr ch) (fun () ->
    let now = Unix.fstat fd in
    require (now.st_dev = st.st_dev && now.st_ino = st.st_ino && now.st_size = st.st_size && now.st_kind = Unix.S_REG) "runtime file changed during capture";
    let bytes = really_input_string ch st.st_size in
    let after = Unix.fstat fd in
    require (now.st_size=after.st_size && now.st_mtime=after.st_mtime && now.st_ctime=after.st_ctime
             && now.st_perm=after.st_perm && now.st_perm=st.st_perm) "runtime input changed";
    st.st_perm, bytes)

let guard f =
  try Ok (f ()) with
  | Unsupported reason -> Error reason
  | Unix.Unix_error (err, _, path) ->
      Error (Filename.basename path ^ ": " ^ Unix.error_message err)
  | Not_found | Invalid_argument _ | End_of_file | Sys_error _ ->
      Error "unreadable or malformed runtime input"

let max_files = 40_000

let capture ~native_build ~zig ~python ~checker ~launcher = guard (fun () ->
  let macos = Sys.file_exists "/System/Library/CoreServices/SystemVersion.plist" in
  let files = Hashtbl.create 128 and budget = ref (1536 * 1024 * 1024) in
  let add ~staged ~source ~target inspect =
    let source = Unix.realpath source in
    require (String.starts_with ~prefix:"/" target &&
      not (List.mem ".." (String.split_on_char '/' target))) "invalid runtime target";
    match Hashtbl.find_opt files target with
    | Some other -> require (other.source = Host source) "ambiguous runtime path"; []
    | None ->
        let mode, bytes = read_file source in
        budget := !budget - String.length bytes;
        require (!budget >= 0 && Hashtbl.length files < max_files) "runtime too large";
        let dependencies = try inspect bytes with Unsupported msg ->
          raise (Unsupported (Filename.basename target ^ ": " ^ msg)) in
        Hashtbl.add files target
          {source=Host source; target; mode; digest=hash bytes; dependencies; staged};
        dependencies in
  let data ~staged source target =
    ignore (add ~staged ~source ~target (fun _ -> [])) in
  if macos then (
    let version = "/System/Library/CoreServices/SystemVersion.plist" in
    data ~staged:false version version);
  let resolve arch name =
    ["/lib/" ^ arch; "/usr/lib/" ^ arch; "/usr/lib"; "/lib"; "/lib64"; "/usr/lib64"]
    |> List.map (fun dir -> dir / name)
    |> List.find Sys.file_exists in
  let queue = Queue.create () in
  let inspect target bytes =
      if macos then macho bytes
      else if String.starts_with ~prefix:"#!" bytes then (
        let exe = String.sub bytes 2 (String.index bytes '\n'-2) |> String.trim in
        require (List.mem exe ["/bin/sh";"/usr/bin/sh";"/bin/bash";"/usr/bin/env"] ||
          (Filename.dirname exe=Filename.dirname launcher &&
           String.starts_with ~prefix:"ocamlrun" (Filename.basename exe))) "unsupported interpreter";
        require (exe<>target) "recursive interpreter";
        if not (Hashtbl.mem files exe) then Queue.add (exe,exe) queue;
        [exe])
      else (
        let arch, interpreter, needed = elf bytes in
        let loader = match interpreter with
          | None -> []
          | Some ("/lib64/ld-linux-x86-64.so.2" | "/lib/ld-linux-aarch64.so.1"
                  | "/usr/lib/ld-linux-x86-64.so.2" as path) ->
              [path]
          | Some path -> raise (Unsupported ("unsupported ELF interpreter: " ^ path)) in
        (* Preserve the system loader's default search location, including
           for controlled child processes that clear the environment. *)
        let library name =
          let source = resolve arch name in
          Filename.dirname (Unix.realpath source) / name,source in
        List.map (fun path -> path,resolve arch (Filename.basename path)) loader @ List.map library needed
        |> List.map (fun (path, src) -> Queue.add (src,path) queue; path)) in
  let native source target =
    Unix.access source [Unix.R_OK];
    ignore (add ~staged:true ~source ~target (inspect target))
  in
  let binary source target =
    Unix.access source [Unix.X_OK];
    native source target in
  (* A nested, environment-cleared process such as Dune can use getpwuid.
     Bind only a synthetic account with a private home, never host account data. *)
  let account = Printf.sprintf "builder:x:%d:%d:Builder:/tmp:/bin/sh\n"
      (Unix.geteuid ()) (Unix.getegid ()) in
  Hashtbl.add files "/etc/passwd" {source=Generated account; target="/etc/passwd";
    mode=0o400;digest=hash account;dependencies=[];staged=true};
  if not macos then (
    let bytes = match Laccolith_sys.Proc.relay_image with
      | Some bytes -> bytes | None -> raise (Unsupported "missing Linux exec relay") in
    let target = "/tools/laccolith-exec" in
    let dependencies = inspect target bytes in
    budget := !budget - String.length bytes;
    Hashtbl.add files target {source=Generated bytes; target; mode=0o500;
      digest=hash bytes;dependencies;staged=true});
  let compiler = Unix.realpath launcher in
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
  let selected name = List.mem (Filename.extension name)
      [".cmi"; ".cma"; ".cmo"; ".cmx"; ".cmxa"; ".a"; ".o"] in
  let names = Sys.readdir stdlib |> Array.to_list |> List.filter selected in
  List.iter (fun name -> data ~staged:true (stdlib / name) ("/usr/lib/ocaml" / name))
    (List.sort_uniq String.compare ("Makefile.config" :: "stdlib.cmi" ::
      "stdlib.cma" :: "std_exit.cmo" :: names));
  let add_data source target = data ~staged:true source target in
  let tree ?(include_dir=fun _ -> true) ?(include_file=fun _ -> true) ?(copy=add_data) source target =
    let rec walk depth source target =
      require (depth<48) "runtime nesting limit";
      Array.iter (fun name ->
        let file = source / name and dest = target / name in
        match (Unix.lstat file).st_kind with
        | Unix.S_DIR when include_dir name -> walk (depth+1) file dest
        | Unix.S_REG when include_file name -> copy file dest
        | _ -> ()) (Sys.readdir source) in
    if Sys.file_exists source then walk 0 source target in
  let tool name =
    let path = "/usr/bin" / name in
    if Sys.file_exists path then binary path path in
  if not macos && native_build then (
    List.iter (fun name -> tree (stdlib / name) ("/usr/lib/ocaml" / name))
      ["caml";"stublibs";"threads";"unix";"str";"dynlink";"runtime_events";"compiler-libs"];
    (* opam's OCaml 5.5 bytecode launchers use the system sh and look
       beside the script for the versioned runtime before trying PATH. *)
    tool "dirname";
    List.iter (fun name ->
      let path = bin / name in
      if Sys.file_exists path then binary path ("/tools" / name))
      ["ocamlrun-a100";"ocamlmklib";"ocamlobjinfo";"ocamldep.opt";"ocamlmklib.opt";"ocamlobjinfo.opt"];
    (* Only installed package data from the switch containing Dune is in
       scope. Never mount the switch, the caller's PATH or a home directory. *)
    let packages = Filename.dirname (Filename.dirname (Unix.realpath checker)) / "lib" in
    if packages<>"/usr/lib" && packages<>"/lib" then (
      let package name = name="META" || name="dune-package" || selected name ||
        List.mem (Filename.extension name) [".so";".h";".cmxs";".mli";".ml";".o"] in
      Array.iter (fun name ->
        let dir = packages / name in
        if (Unix.lstat dir).st_kind=Unix.S_DIR && (name="stublibs" || Sys.file_exists (dir / "META") ||
            Sys.file_exists (dir / "dune-package")) then
          tree ~include_file:package dir ("/tools/packages" / name)) (Sys.readdir packages));
    List.iter tool ["gcc";"cc";"as";"ar";"ranlib";"ld";"nm";"objdump";"strip";"pkg-config"];
    let gcc_file name = List.mem name ["cc1";"collect2";"lto-wrapper";"liblto_plugin.so";"libgcc_s.so";"libgcc.a";
        "libgcc_eh.a";"libgcc_s_asneeded.so";"libatomic_asneeded.so";"libatomic.so";"libatomic.a";"specs"] ||
      List.mem (Filename.extension name) [".o";".h"] in
    tree ~include_file:gcc_file ~copy:(fun path target ->
      if List.mem (Filename.basename path) ["cc1";"collect2";"lto-wrapper";"liblto_plugin.so"]
      then native path target else add_data path target) "/usr/lib/gcc" "/usr/lib/gcc";
    let arches = ["x86_64-linux-gnu";"aarch64-linux-gnu"] in
    let headers name = Filename.extension name=".h" in
    tree ~include_dir:(fun _ -> false) ~include_file:headers "/usr/include" "/usr/include";
    List.iter (fun sub ->
      let dir = "/usr/include" / sub in tree ~include_file:headers dir dir)
      (["bits";"gnu";"sys";"asm";"asm-generic";"linux";"curl";"netinet";"net";"arpa";"netpacket";
        "protocols";"rpc";"scsi";"machine";"xen"] @ arches);
    List.iter (fun dir ->
      if Sys.file_exists dir then List.iter (fun name ->
        let path = dir / name in
        if Sys.file_exists path then (
          add_data path path;
          if List.mem name ["libsqlite3.so";"libcurl.so";"libzstd.so";"libz.so"] then
            native path ("/lib" / name)))
        ["libc.so";"libc.so.6";"libc_nonshared.a";"libm.so";"libm.so.6";"libmvec.so.1";
         "libpthread.a";"libdl.a";"librt.a";"libutil.a";"libresolv.so";"libgcc_s.so.1";
         "ld-linux-x86-64.so.2";"ld-linux-aarch64.so.1";"libsqlite3.so";"libcurl.so";
         "libatomic.so";"libatomic.so.1";"libz.so";"libzstd.so";"libffi.so";"crt1.o";"crti.o";"crtn.o";"Scrt1.o";"rcrt1.o"])
      ("/usr/lib" :: List.map (Filename.concat "/usr/lib") arches));
  if not macos && zig then (
    let exe = Laccolith_sys.Proc.executable "zig" |> Unix.realpath in
    binary exe "/usr/bin/zig";
    let dir = Filename.dirname exe in
    let src = List.find (fun root -> Sys.file_exists (root / "std" / "std.zig"))
      [dir / "lib"; Filename.dirname dir / "lib" / "zig"; "/usr/lib/zig"] in
    tree ~include_dir:(fun name -> not (List.mem name ["docs";"libcxx";"libcxxabi";"libtsan";"libc"]))
      src "/usr/lib/zig";
    List.iter (fun name -> tree (src / "libc" / name) ("/usr/lib/zig/libc" / name))
      ["glibc";"include/generic-glibc";"include/any-linux-any";"include/x86_64-linux-gnu";
       "include/x86_64-linux-any";"include/aarch64-linux-gnu";"include/aarch64-linux-any"]);
  if not macos && python then (
    List.iter tool ["python3";"git";"sh";"bash";"chmod";"dirname";"basename";"mktemp";"cp";"mv";"mkdir";
      "rm";"ln";"ls";"rmdir";"sleep";"touch";"find";"readlink";"realpath";"uname";"sort";"tr";"wc";"sed";
      "head";"tail";"awk";"cut";"printf";"test";"stty";"install";"tar";"gzip";"sha256sum";"id";"od";
      "cmp";"diff";"date";"xargs";"which";"dd";"tty";"pwd";"timeout";"stat";"seq";"scandir"];
    List.iter (fun name -> let path = "/bin" / name in if Sys.file_exists path then binary path path)
      ["true";"false";"sleep";"ls";"echo";"pwd";"mkdir";"env"];
    let py = Unix.realpath "/usr/bin/python3" in
    binary py py;
    let lib = "/usr/lib" / Filename.basename py in
    tree ~include_dir:(fun dir -> not (List.mem dir ["site-packages";"dist-packages";"__pycache__";"test"]))
      ~include_file:(fun file -> List.mem (Filename.extension file) [".so";".py"]) ~copy:(fun path target ->
        if Filename.extension path=".so" then native path target else add_data path target) lib lib;
    tree "/usr/share/git-core/templates" "/usr/share/git-core/templates");
  while not (Queue.is_empty queue) do
    let source, target = Queue.take queue in
    native source target
  done;
  Hashtbl.to_seq_values files |> List.of_seq |> List.sort (fun a b -> String.compare a.target b.target))

let materialize ~scratch root files = guard (fun () ->
  Unix.mkdir root 0o700;
  Unix.mkdir scratch 0o700;
  List.iter (fun name -> Unix.mkdir (root / name) 0o700) ["dev";"proc";"scratch";"src";"tmp"];
  let rec mkdir path =
    if path <> root && not (Sys.file_exists path) then (
      mkdir (Filename.dirname path);
      Unix.mkdir path 0o700) in
  List.iter (fun file ->
    if file.staged then (
      let path = root ^ file.target in
      mkdir (Filename.dirname path);
      let mode, bytes = match file.source with
        | Generated data -> file.mode, data
        | Host path -> read_file path in
      require (mode = file.mode && hash bytes = file.digest) "runtime input changed";
      Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
        0o600 path (fun ch -> output_string ch bytes);
      Unix.chmod path (if mode land 0o111 = 0 then 0o400 else 0o500))) files)

let json files =
  `List (List.map (fun file ->
    `Assoc ["path", `String (match file.source with Host path -> path | Generated _ -> "{generated}"); "target", `String file.target;
            "staged", `Bool file.staged;
            "identity", `Assoc ["mode", `Int file.mode; "blake2b_256", `String file.digest];
            "dependencies", `List (List.map (fun name -> `String name) file.dependencies)]) files)
