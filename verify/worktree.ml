open Laccolith_core.Types
module Sysio = Laccolith_sys
module Paths = Map.Make (String)

(* A private lease pins the checkout and its Git registration, not just a path.
   The initial image retains digests and ordinary permissions, not file data. *)
type image = { digest : Content_digest.t; mode : int }
type ownership = {
  base : int * int;
  checkout : int * int;
  registration : int * int * float;
  initial : image Paths.t;
  mutable closed : bool;
}

type lease = {
  path : string;
  base_repo : string;
  base_revision : string;
  ownership : ownership;
}

type publish_result = { files_changed : int; diff_stat : string; applied : bool }

let ( let* ) = Result.bind
let ( / ) = Filename.concat
let require condition message = if condition then Ok () else Error message
let sys result = Result.map_error Sysio.error_to_string result
let review_limit = 2 * 1024 * 1024
let file_limit = 16 * 1024 * 1024

let protect f =
  try f () with
  | Sys_error msg -> Error msg
  | Unix.Unix_error (e, fn, path) ->
      Error (Printf.sprintf "%s %S: %s" fn path (Unix.error_message e))

type plan = {
  path : string; revision : string; ownership_digest : string; checkout_digest : string;
  patch_digest : string; targets : (string * (image option * image option)) list;
}

(* Production and the direct fixtures share the exact same lock, review and
   compensation code. Only leaf operations cross the joined worker boundary.
   Lease state, admission, settlement and callbacks stay on the owner. *)
module Make (W : sig val worker : Sysio.worker end) = struct
open W

let git ?lock ?(limit=review_limit) ?(no_index_diff=false) cwd args =
  let run = match lock with None -> Sysio.Proc.run | Some lock -> Sysio.Proc.run_installer lock in
  let argv = Array.of_list ("git" :: "-c" :: "core.hooksPath=/dev/null" :: args) in
  let* out = sys (worker.run (fun () -> run ~cwd ~argv ~timeout_ms:15000 ~max_output_bytes:limit)) in
  if out.capture_error then Error "Git capture incomplete"
  else if out.truncated then Error "Git output exceeds the review limit"
  else if out.timed_out || not out.cleanup_observed then Error "Git completion unconfirmed"
  else if out.launch<>Executed then Error "Git launch unavailable"
  else if out.exit_code = 0 || (no_index_diff && out.exit_code = 1 && out.stderr = "")
  then Ok out.stdout
  else Error (Printf.sprintf "git %s failed (exit=%d): %s"
                (List.hd args) out.exit_code out.stderr)

let with_workspace path f =
  let* ws = sys (worker.run (fun () -> Sysio.open_workspace path)) in
  Fun.protect ~finally:(fun () -> worker.cleanup (fun () -> ignore (Sysio.close_workspace ws))) (fun () -> f ws)

let locked path f =
  with_workspace path (fun ws ->
    Sysio.with_workspace_lock ~worker ws ~unavailable:(Error "workspace busy or locking unavailable")
      (fun () -> f ws))

let identity path =
  worker.run @@ fun () ->
  let st = Unix.lstat path in
  let* () = require (st.st_kind = Unix.S_DIR && Unix.realpath path = path)
      "workspace is not a canonical directory" in
  Ok (st.st_dev, st.st_ino)

let registration path =
  worker.run @@ fun () ->
  let st = Unix.lstat (path / ".git") in
  let* () = require (st.st_kind = Unix.S_REG && st.st_nlink = 1)
      "invalid linked worktree registration" in
  Ok (st.st_dev, st.st_ino, st.st_ctime)

let check_root path =
  let* root = git path ["rev-parse"; "--show-toplevel"] in
  require (root = path ^ "\n") "worktrees require the Git repository root"

let validate lease =
  let o = lease.ownership in
  let* () = require (not o.closed) "worktree lease closed" in
  let* base = identity lease.base_repo in
  let* checkout = identity lease.path in
  let* marker = registration lease.path in
  let* () = require (o.base = base && o.checkout = checkout && o.registration = marker)
      "worktree or repository ownership changed" in
  let* () = check_root lease.base_repo in
  let* () = check_root lease.path in
  let* base_head = git lease.base_repo ["rev-parse"; "HEAD"] in
  let* head = git lease.path ["rev-parse"; "HEAD"; "--abbrev-ref"; "HEAD"] in
  require (base_head = lease.base_revision ^ "\n" && head = base_head ^ "HEAD\n")
    "repository or worktree HEAD changed; preserve the checkout for inspection"

let with_lease lease f = protect (fun () ->
  locked lease.base_repo (fun base -> locked lease.path (fun checkout ->
    let* () = validate lease in
    f base checkout)))

let rec each f = function
  | [] -> Ok ()
  | x :: xs -> let* () = f x in each f xs

let image bytes mode = { digest=Content_digest.of_string bytes; mode }
let equal a b = a.mode = b.mode && Content_digest.equal a.digest b.digest

let read ws path =
  Sysio.read_file_with_mode_nofollow ws ~rel_path:path ~max_bytes:file_limit

(* Do not rely on porcelain status or the user's index to enumerate files.
   The raw scan includes hidden, assume-unchanged and untracked files and fails
   closed on special entries and partial reads. Only Git's own marker is exempt. *)
let snapshot ?(initial=Paths.empty) ws =
  worker.run @@ fun () ->
  let files = ref Paths.empty and visited = ref 0 and budget = ref (256 * 1024 * 1024) in
  let rec walk dir depth =
    let* () = require (depth <= 64) "worktree too deep for complete review" in
    let* entries = sys (Sysio.list_nofollow ws ~rel_path:dir) in
    let* () = require (dir = "" || entries <> [] ||
        Paths.exists (fun p _ -> String.starts_with ~prefix:(dir ^ "/") p) initial)
        (Printf.sprintf "unreviewed empty directory %S" dir) in
    each (fun (name, kind) ->
      incr visited;
      let* () = require (!visited <= 50000) "worktree too large for complete review" in
      let path = if dir = "" then name else dir / name in
      if path = ".git" then Ok () else
      let* () = require (String.lowercase_ascii name <> ".git") "nested Git checkout" in
      match kind with
      | Sysio.Directory -> walk path (depth + 1)
      | Other -> Error (Printf.sprintf "unsupported worktree entry %S" path)
      | Regular | Executable ->
          let* bytes, mode = sys (read ws path) in
          budget := !budget - String.length bytes;
          let* () = require (!budget >= 0) "worktree exceeds the snapshot limit" in
          files := Paths.add path (image bytes mode) !files;
          Ok ()) entries
  in
  let* () = walk "" 0 in
  Ok !files

let exists path =
  match Unix.lstat path with _ -> true | exception Unix.Unix_error (Unix.ENOENT,_,_) -> false

let check_committed_tree repo revision =
  let* tree = git repo ["ls-tree"; "--full-tree"; "-rz"; revision] in
  let rows = String.split_on_char '\000' tree |> List.filter (fun s -> s <> "") in
  let rec collect files = function
    | [] -> Ok files
    | row :: rest ->
        let regular = String.starts_with ~prefix:"100644 blob " row in
        let executable = String.starts_with ~prefix:"100755 blob " row in
        match String.index_opt row '\t' with
        | Some i when regular || executable ->
            let name = String.sub row (i+1) (String.length row-i-1) in
            collect (Paths.add name executable files) rest
        | _ -> Error "only regular Git files are supported for worktree review"
  in collect Paths.empty rows

let create ~repo_root ~target_dir = protect (fun () ->
  let base_repo,path = worker.run (fun () -> Unix.realpath repo_root,
    Unix.realpath (Filename.dirname target_dir) / Filename.basename target_dir) in
  let* () = require (not (worker.run (fun () -> exists path)) && not (String.starts_with ~prefix:(base_repo ^ "/") path))
      "worktree destination must be absent and outside the repository" in
  let* () = check_root base_repo in
  locked base_repo (fun _ ->
    let* base = identity base_repo in
    let* rev = git base_repo ["rev-parse"; "--verify"; "HEAD"] in
    let base_revision = String.trim rev in
    let* tree = check_committed_tree base_repo base_revision in
    (* Reserve an absent, private directory. Git otherwise accepts an existing
       empty directory, and may create a world-readable tree under /tmp. *)
    worker.run (fun () -> Unix.mkdir path 0o700);
    let* reserved = identity path in
    let* _ = git base_repo ["worktree"; "add"; "--detach"; path; base_revision] in
    let capture () =
      locked path (fun ws ->
        let* checkout = identity path in
        let* () = require (checkout = reserved) "worktree destination changed during creation" in
        let* registration = registration path in
        let* initial = snapshot ws in
        let* () = require (Paths.equal Bool.equal tree
            (Paths.map (fun file -> file.mode land 0o100 <> 0) initial))
            "checkout does not contain the committed file set and executable modes" in
        let* status = git path ["status"; "--porcelain"; "--ignored"; "--untracked-files=all"] in
        let* () = require (status = "") "checkout was not clean at creation" in
        let ownership = {base; checkout; registration; initial; closed=false} in
        let lease = {path; base_repo; base_revision; ownership} in
        let* () = validate lease in
        Ok lease)
    in
    protect capture |> Result.map_error (fun e ->
      Printf.sprintf "%s; checkout retained at %S" e path)))

let status lease = with_lease lease (fun _ _ ->
  let* out = git lease.path ["status"; "--porcelain"; "--ignored"; "--untracked-files=all"] in
  Ok (String.split_on_char '\n' out |> List.filter (fun s -> s <> "")))

let changes initial current =
  Paths.merge (fun _ before after ->
    match before, after with
    | Some a, Some b when equal a b -> None
    | _ -> Some (before, after)) initial current |> Paths.bindings

let check_targets ws targets select =
  worker.run @@ fun () ->
  each (fun (path, pair) ->
    let matches = match select pair, read ws path with
      | None, Error Sysio.Not_found -> true
      | Some expected, Ok (bytes, mode) -> equal expected (image bytes mode)
      | _ -> false in
    require matches (Printf.sprintf "target mismatch at %S" path)) targets

let write_image root path bytes mode =
  worker.run @@ fun () ->
  let rec ensure dir =
    if dir <> root && not (exists dir) then (ensure (Filename.dirname dir); Unix.mkdir dir 0o700)
  in
  let dest = root / path in
  ensure (Filename.dirname dest);
  Out_channel.with_open_bin dest (fun oc -> output_string oc bytes);
  Unix.chmod dest mode

(* Render only the selected paths in two private directories. No `git add -N`
   or other side effect on the real index. Replay the patch in scratch first so
   changes Git cannot faithfully represent never reach approval. *)
let render (lease:lease) checkout targets f =
  let cleanup_failed = function
    | Ok _ -> Error "review scratch cleanup unconfirmed; inspect the result before retrying"
    | Error msg -> Error (msg ^ "; review scratch cleanup unconfirmed") in
  Scratch.with_directory ~worker "laccolith-review-" ~cleanup_failed (fun dir ->
    let tmp = dir.path in
    let a = tmp / "a" and b = tmp / "b" and patch_file = tmp / "review.patch" in
    worker.run (fun () -> Unix.mkdir a 0o700; Unix.mkdir b 0o700);
    let* () = each (fun (path, (before, after)) ->
      let* () = match before with
        | None -> Ok ()
        | Some initial ->
            let* blob = git ~limit:file_limit lease.path
                ["cat-file"; "blob"; lease.base_revision ^ ":" ^ path] in
            let* () = require (Content_digest.equal initial.digest (Content_digest.of_string blob))
                (Printf.sprintf "checkout differs from committed blob %S" path) in
            write_image a path blob initial.mode;
            Ok () in
      match after with
      | None -> Ok ()
      | Some current ->
          let* bytes, mode = sys (worker.run (fun () -> read checkout path)) in
          let* () = require (equal current (image bytes mode)) "worktree changed during review" in
          write_image b path bytes mode;
          Ok ()) targets in
    let* patch = git ~no_index_diff:true tmp
        ["diff"; "--no-index"; "--binary"; "--full-index"; "--no-renames"; "--no-prefix";
         "--no-ext-diff"; "--no-textconv"; "--"; "a"; "b"] in
    let* () = require ((patch = "") = (targets = [])) "changes not representable by Git" in
    worker.run (fun () -> Out_channel.with_open_bin patch_file (fun oc -> output_string oc patch));
    let* () = if patch = "" then Ok () else
        let* _ = git a ["apply"; "--whitespace=nowarn"; patch_file] in
        with_workspace a (fun ws -> check_targets ws targets snd)
        |> Result.map_error (fun e -> "patch cannot reproduce the worktree: " ^ e) in
    f patch patch_file)

(* A combined HEAD-to-working-copy diff omits intermediate index versions.
   Compare staged object contents directly: assume-unchanged, skip-worktree
   and index stat caches can hide disagreement from an ordinary `git diff`. *)
let staged cwd revision =
  let* out = git cwd ["diff"; "--cached"; "--name-only"; "--no-renames";
                      "--no-ext-diff"; "-z"; revision; "--"] in
  Ok (String.split_on_char '\000' out |> List.filter (fun s -> s <> ""))

let check_index (lease:lease) current =
  let* paths = staged lease.path lease.base_revision in
  let* conflicts = git lease.path ["ls-files"; "--unmerged"; "-z"] in
  let* () = require (conflicts = "") "worktree has unresolved index conflicts" in
  each (fun path ->
    let* row = git lease.path ["--literal-pathspecs"; "ls-files"; "--stage"; "-z"; "--"; path] in
    let message = Printf.sprintf "unreviewed staged version of %S" path in
    match Paths.find_opt path current with
    | None -> require (row = "") message
    | Some file ->
        let mode = if file.mode land 0o100 = 0 then "100644 " else "100755 " in
        let* () = require (String.starts_with ~prefix:mode row) message in
        let* data = git ~limit:file_limit lease.path ["cat-file"; "blob"; ":0:" ^ path] in
        require (Content_digest.equal file.digest (Content_digest.of_string data)) message)
    paths

let review (lease:lease) checkout f =
  let* ignored = git lease.path ["ls-files"; "--others"; "--ignored"; "--exclude-standard"; "-z"] in
  let* () = require (ignored = "") "ignored files present; preserve the worktree for inspection" in
  let initial = lease.ownership.initial in
  let* current = snapshot ~initial checkout in
  let* () = check_index lease current in
  let targets = changes initial current in
  render lease checkout targets (fun patch patch_file ->
    let* () = validate lease in
    f targets patch patch_file)

let diff lease = with_lease lease (fun _ checkout ->
  review lease checkout (fun _ patch _ -> Ok patch))

let approved expected actual =
  require (String.equal actual expected) "worktree changed since review; request a new approval"

let hash s = Content_digest.(to_hex (of_string s))
let ownership_digest (lease:lease) =
  let a,b = lease.ownership.base and c,d = lease.ownership.checkout in
  let x,y,z = lease.ownership.registration in
  hash (Printf.sprintf "%d:%d:%d:%d:%d:%d:%Lx" a b c d x y (Int64.bits_of_float z))
let digest_files files =
  let buf = Buffer.create 512 in
  Paths.iter (fun name file -> Printf.bprintf buf "%d:%s:%o:%s\n" (String.length name) name
    file.mode (Content_digest.to_hex file.digest)) files;
  hash (Buffer.contents buf)

let encode_plan p =
  let encode = function None -> `Null | Some f ->
    `Assoc ["digest",`String (Content_digest.to_hex f.digest); "mode",`Int f.mode] in
  let target (path,(before,after)) = `Assoc ["path",`String path;"before",encode before;"after",encode after] in
  `Assoc ["path",`String p.path; "revision",`String p.revision;
    "ownership",`String p.ownership_digest; "checkout",`String p.checkout_digest;
    "patch_digest",`String p.patch_digest; "targets",`List (List.map target p.targets)]

let decode_plan json =
  let open Yojson.Basic.Util in
  let str k obj = member k obj |> to_string in
  let digest k obj = match Content_digest.of_hex (str k obj) with Ok d -> d | Error _ -> raise Exit in
  let decode = function `Null -> None | obj ->
    let mode = member "mode" obj |> to_int in
    if mode < 0 || mode > 0o777 then raise Exit;
    Some {digest=digest "digest" obj; mode} in
  let target obj =
    let path = str "path" obj and a = decode (member "before" obj) and b = decode (member "after" obj) in
    if a=b || Result.is_error (Rel_path.of_string path) then raise Exit;
    path,(a,b) in
  try
    let targets = member "targets" json |> to_list |> List.map target in
    let names = List.map fst targets and path = str "path" json and revision = str "revision" json in
    if targets=[] || names <> List.sort_uniq String.compare names || Filename.is_relative path ||
       String.contains path '\000' || not (List.mem (String.length revision) [40;64]) ||
       not (String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) revision) then raise Exit;
    let hex k = Content_digest.to_hex (digest k json) in
    let p = {path;revision;targets;ownership_digest=hex "ownership";checkout_digest=hex "checkout";
             patch_digest=hex "patch_digest"} in
    if encode_plan p=json then Some p else None
  with Exit | Type_error _ -> None

let validate_plan (lease:lease) checkout p =
  let* () = validate lease in
  let* () = require (ownership_digest lease=p.ownership_digest) "checkout identity changed" in
  let* current = snapshot ~initial:lease.ownership.initial checkout in
  let* () = require (digest_files current=p.checkout_digest) "reviewed checkout changed" in
  let* () = check_index lease current in
  let* changed_index = staged lease.base_repo p.revision in
  let* () = require (not (List.exists (fun path -> List.mem_assoc path p.targets) changed_index))
      "publish conflict: staged changes to a target" in
  check_targets checkout p.targets snd

(* Reopen only for observation. No lease or installation authority escapes. *)
let observe ~base_repo p record = protect (fun () ->
  let base_repo = worker.run (fun () -> Unix.realpath base_repo) in
  let* base = identity base_repo in
  let* checkout = identity p.path in
  let* registration = registration p.path in
  let initial = List.fold_left (fun files -> function
    | path,(Some f,_) -> Paths.add path f files | _ -> files) Paths.empty p.targets in
  let lease = {base_repo; path=p.path; base_revision=p.revision;
    ownership={base;checkout;registration;initial;closed=false}} in
  let* () = require (ownership_digest lease=p.ownership_digest) "workspace identity mismatch" in
  with_lease lease (fun base checkout ->
    let* () = validate_plan lease checkout p in
    match check_targets base p.targets fst,check_targets base p.targets snd with
    | Ok (),Error _ -> record `Before
    | Error _,Ok () -> record `After
    | _ -> Error "inconsistent base targets"))

let publish ~admit (lease:lease) ~approved_patch = protect (fun () ->
  with_workspace lease.base_repo (fun base ->
  Sysio.with_install_lock ~worker base ~unavailable:(Error "base busy") (fun lock ->
  locked lease.path (fun checkout ->
  let* () = validate lease in
  review lease checkout (fun targets patch patch_file ->
    let* () = approved approved_patch patch in
    if targets = [] then Ok {files_changed=0; diff_stat="0 files changed"; applied=false} else
    let apply ?lock flags = git ?lock lease.base_repo (["apply"; "--whitespace=nowarn"] @ flags @ [patch_file]) in
    let* stat = apply ["--stat"] in
    let* _ = apply ["--check"] in
    let current = List.fold_left (fun files (path,(_,after)) -> Paths.update path (fun _ -> after) files)
        lease.ownership.initial targets in
    let plan = {path=lease.path; revision=lease.base_revision; ownership_digest=ownership_digest lease;
      checkout_digest=digest_files current; patch_digest=hash patch; targets} in
    let check () =
      let* () = validate_plan lease checkout plan in
      check_targets base targets fst |> Result.map_error (fun e -> "publish preimage conflict: " ^ e) in
    let* () = check () in
    let* settle = admit plan in
    let install () =
      let* () = check () in
      let* () = require (worker.run (fun () -> In_channel.with_open_bin patch_file In_channel.input_all = patch)) "patch drift" in
      let* _ = apply ~lock [] in
      let* () = validate_plan lease checkout plan in
      let* () = check_targets base targets snd in
      let* () = settle () in
      Ok {files_changed=List.length targets; diff_stat=String.trim stat; applied=true} in
    protect install |> Result.map_error (fun e ->
      "publication incomplete or uncertain; inspect the base and retained worktree: " ^ e))))))

let cleanup lease approval = with_lease lease (fun _ checkout ->
  review lease checkout (fun targets patch _ ->
    let* flags = match approval with
      | None when targets <> [] -> Error "dirty worktree; review and explicitly confirm discard"
      | None -> Ok []
      | Some expected -> let* () = approved expected patch in
          Ok (if targets = [] then [] else ["--force"]) in
    let* current = snapshot ~initial:lease.ownership.initial checkout in
    let* () = check_index lease current in
    let* () = require (changes lease.ownership.initial current = targets)
        "worktree changed during cleanup" in
    let* () = validate lease in
    let* _ = git lease.base_repo (["worktree"; "remove"] @ flags @ [lease.path]) in
    let* () = require (not (worker.run (fun () -> exists lease.path))) "checkout still exists; cleanup unconfirmed" in
    lease.ownership.closed <- true;
    Ok ()))

let remove lease = cleanup lease None
let discard lease ~approved_patch = cleanup lease (Some approved_patch)
end

module Default = Make (struct let worker = Sysio.inline end)
include Default
