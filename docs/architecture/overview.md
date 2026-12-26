# Architecture overview

## Runtime shape

```text
                         ┌──────────────────────────┐
                         │ laccolith TUI / headless │
                         └─────────────┬────────────┘
                                       │ events and commands
                         ┌─────────────▼────────────┐
                         │   Host Eio runtime &     │
                         │   replay / test runner   │
                         └───┬──────┬──────┬───────┘
                             │      │      │
                    ┌────────▼┐ ┌───▼────┐ ┌▼────────────┐
                    │ Agent   │ │ Tool & │ │ Pure core & │
                    │ state   │ │ edit   │ │ evidence    │
                    │ machine │ │ runtime│ │ reducer     │
                    └────┬────┘ └───┬────┘ └─────┬──────┘
                         │          │            │
                   ┌─────▼──────────▼────────────▼─────┐
                   │     Capability and workspace host  │
                   └──┬────────┬────────┬────────┬─────┘
                      │        │        │        │
                  provider   fs/proc  index   SQLite domain
                      │        │                 (WAL writer)
                   ┌──▼────────▼─────────────────▼─────┐
                   │   laccolith-sys (Zig static lib)  │
                   │  openat/PTY/sandbox/VT/curl/sqlite│
                   └───────────────────────────────────┘
```

## Library and executable layout

The project is a small set of OCaml 5 libraries plus one small Zig native
boundary library (`laccolith-sys`), compiled and linked into **one native
executable**.

- `laccolith-core` (OCaml, pure): IDs, opaque path/digest/capability types,
  versioned command and event ADTs, explicit run state-machine types,
  structured edit/patch resolution, shell-permission AST rules, result
  classifications, and the **pure canonical evidence reducer**. Small internal
  GADTs may couple helper requests to results and are erased before persistence.
- `laccolith-sys` (Zig, `liblaccolith_sys.a`): narrow C-ABI boundary for
  race-safe filesystem ops (`openat`/`O_NOFOLLOW`/atomic rename), PTY and
  process-group/Job-Object supervision, OS sandboxes (Landlock/Seatbelt), OS
  keychain access, raw-mode VT/ConPTY terminal I/O and cell-buffer rendering,
  and `zig cc`-vendored `sqlite3`, `libcurl`, and `tree-sitter`. Contains zero
  policy, agent, or evidence logic.
- `laccolith-host` (OCaml + Eio): workspace identity, trust separation, policy
  enforcement, capability leases, mutation transactions, process supervision,
  network admission, and the Eio command interpreter.
- `laccolith-store` (OCaml): SQLite schema migrations, append-only event
  journal, content-addressed artifact store (CAS), projections, retention, and
  recovery running on a **dedicated single-writer Eio domain** so blocking C
  SQLite I/O never stalls the main fiber scheduler.
- `laccolith-provider` (OCaml): route registry, per-dialect encoders and
  Angstrom SSE decoders, OAuth/credential references, prompt-cache accounting,
  token counting, retries, and capability catalogs over `laccolith-sys`
  (`libcurl`).
- `laccolith-index` (OCaml): repository metadata, `.gitignore`-aware discovery,
  structural parsing (`tree-sitter` via `laccolith-sys`), graph queries,
  generations, and producer receipts.
- `laccolith-verify` (OCaml): candidate staging, toolchain adapters,
  baseline/candidate comparisons, bounded investigations, and witness replay.
  Consumes the pure evidence reducer from `laccolith-core`.
- `laccolith-agents` (OCaml): pure multi-step agent state machine, built-in
  roles, prefix-stable context compiler, compaction, and user agent loading.
- `laccolith-tui` (OCaml): pure terminal layout, diff/evidence/timeline views,
  and input state machine rendering through `laccolith-sys` VT cell buffers.
- `bin/laccolith` (OCaml): the only user-facing executable (TUI + headless JSON
  + setup/doctor/session subcommands).

Private, versioned helper processes (such as `bwrap`, `sandbox-exec`, or
documented provider CLI bridges) may be launched and supervised by
`laccolith-host`. They are host-owned helpers, not separate user-facing products.

## Run hierarchy and pure state-machine boundary

Runs follow an explicit hierarchy:

`Session -> Turn (user request to terminal response) -> Step (one model call + 0..N tool calls) -> Command / Attempt`

The pure run core is an explicit state machine:
`step : run_state -> event -> run_state * command list`

The host admits each emitted command through policy, executes it with Eio (and
`laccolith-sys` where OS/network/storage I/O is needed), and feeds back a
versioned result event. Resumable agent workflows do **not** rely on
process-local OCaml effect continuations (ADR-010); Eio uses OCaml 5 effects
strictly at the host I/O edge.

- **Replay** consumes recorded results without running live external effects.
- **Resume** loads the latest journal snapshot + tail events, reconciles any
  unsettled admissions, and continues the state machine.
- **Reexecute** creates a new attempt identity and performs a new live request.

The host journals an **admission** before an external effect and records the
**observed result** and **settlement** after it. An interrupted effect remains
`uncertain` until its operation identity is reconciled. UI events are
projections of this journal and never create execution authority.

## Core built-in toolset and parallel batches

The host provides a standard coding toolset under the same capability contract:

- `read_file` (whole or line-range snapshots, line numbers, binary/encoding
  detection, byte limits)
- `edit_file` / `create_file` / `delete_file` / `move_file` (structured patches
  resolved in memory to exact preimage/postimage bytes)
- `glob` / `list_dir` (`.gitignore`-aware, including nested `.gitignore` and
  `.git/info/exclude`)
- `grep` (bounded regex/literal search with match counts and truncation markers)
- `run_command` (argv-only or shell-validated execution, PTY vs pipe mode,
  normalized env such as `GIT_PAGER=cat`, `NO_COLOR=1`, `CI=1`, bounded output
  with **spill-to-CAS** handles for large logs)
- `ask_user` (structured clarification pause distinct from capability approval)
- `web_fetch` (bounded read-only HTTP fetch gated by remote-target policy)

When a model emits a parallel tool batch with mixed risk classes (e.g., reads +
writes + commands), policy-allowed reads may run while higher-risk calls await
approval. Any denied call produces an explicit structured denial tool result so
every `tool_call_id` receives a paired response required by provider APIs.

## Capability boundary and shell permission parsing

Capabilities are abstract values with private constructors. A read capability
contains workspace identity, canonical path, scope, observed digest, generation,
and run. An edit admission carries a host-issued opaque lease with owner,
expiry, scope, basis, and revocation state.

Persistent "always allow" shell rules never use naive string prefix matching.
Commands either execute in **argv-only mode** or pass through a **shell AST
parser/validator** in `laccolith-core` that blocks auto-approval whenever
compound operators (`;`, `&&`, `||`, `|`), command substitutions, subshells, or
redirections are present.

## Structured edit protocol and mutation modes

Models propose code changes as structured search/replace blocks or anchored line
patches (never whole-file rewrites for routine edits). The host resolves the
patch deterministically in memory against the read capability's snapshot to
produce an exact `(preimage_digest, postimage_bytes)` pair before approval and
write-fence checks.

The host exposes three modes through the same admission and receipt contract:

- **Direct guarded edit** (default): applies an approved exact postimage via
  `laccolith-sys` (`openat` + `O_NOFOLLOW` from pinned root dirfd, cooperative
  lock, pre-write digest recheck, atomic temp+`fsync`+rename). Guarantees **zero
  target writes** for stale reads, revoked leases, symlink/FIFO targets, and
  cooperating-writer races, and best-effort narrow-window detection against
  uncooperative external editors. Records exact preimage/postimage receipts for
  safe `/undo` and `/rewind`.
- **Isolated edit**: uses a managed Git worktree or overlay for risky,
  multi-file, or external-editor-sensitive work and presents a patch for
  separate publication approval.
- **Verification candidate**: an internal immutable baseline/candidate pair used
  by `laccolith-verify`. It never silently replaces the user's working tree.

## Context compiler and prompt-caching invariant

To keep BYOK inference affordable and fast, the context compiler enforces
**prefix stability** (ADR-012):

1. **Immutable session prefix:** system prompt, role definition, tool schemas,
   and trusted top-level instructions (`AGENTS.md`).
2. **Append-only transcript:** turns and tool results are never re-ordered
   mid-session; compaction runs explicitly when token-count estimates approach
   budget while preserving provider structural invariants (`tool_use`/`tool_result`
   pairing, thinking signatures, encrypted reasoning items).
3. **Volatile suffix only:** dirty file status, index freshness, and evidence
   reminders attach only to the latest step.

## Evidence boundary

The canonical reducer in `laccolith-core` is pure. It receives immutable claims
and policy inputs and returns a decision with unresolved obligations and
reasons. Persistence, ranking, TUI projections, and agent prompts consume that
decision and never reimplement eligibility logic.

The reducer distinguishes:

- observed execution
- property verdict
- evidence kind
- admissibility for a purpose
- freshness and revocation
- coverage and incomplete work

## External engines and platform tiers

Formal tools (Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle), target compilers,
language servers, and project test runners remain external and are admitted
through the same host execution path. Laccolith records engine identity and
observed inputs and never treats a version probe or caller-supplied success
boolean as a verification result.

Platform support is qualified independently per OS:
- **Tier 1:** Linux and macOS (native `laccolith-sys`, Eio, full test suites).
- **Tier 2:** Windows (WSL2 supported immediately; native Windows ConPTY, Job
  Objects, and Win32 handles promoted to Tier 1 only after passing the
  independent Windows qualification gate).
