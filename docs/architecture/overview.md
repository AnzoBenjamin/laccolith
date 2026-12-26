# Architecture overview

## Runtime shape

```text
                         ┌──────────────────────────┐
                         │ laccolith TUI / headless │
                         └─────────────┬────────────┘
                                       │ events and commands
                         ┌─────────────▼────────────┐
                         │     Host effect handler  │
                         │ live / replay / testing  │
                         └───┬──────┬──────┬───────┘
                             │      │      │
                    ┌────────▼┐ ┌───▼────┐ ┌▼────────────┐
                    │ Agent   │ │ Tool   │ │ Evidence    │
                    │ runtime │ │ runtime│ │ reducer     │
                    └────┬────┘ └───┬────┘ └─────┬──────┘
                         │          │            │
                   ┌─────▼──────────▼────────────▼─────┐
                   │     Capability and workspace host  │
                   └──┬────────┬────────┬────────┬─────┘
                      │        │        │        │
                  provider   fs/proc  index   durable store
```

## Library and executable layout

The project should remain a small set of libraries with one executable.

- `laccolith-core` contains pure IDs, paths, digests, versioned command and
  event types, capability types, and result classifications. Small internal
  GADTs may couple helper requests to results.
- `laccolith-effects` contains the internal interpreter helpers. It is not the
  durable command or plugin protocol.
- `laccolith-host` owns workspace identity, trust, files, processes, network
  admission, and mutation transactions.
- `laccolith-provider` owns provider configuration, streaming protocols, OAuth,
  retries, and capability catalogs.
- `laccolith-index` owns repository metadata, structural parsing, graph queries,
  generations, and precise producer receipts.
- `laccolith-store` owns SQLite schemas, migrations, event append, projections,
  retention, and recovery.
- `laccolith-verify` owns candidate staging, toolchain adapters, comparisons,
  bounded investigations, witness replay, and the pure evidence reducer.
- `laccolith-agents` owns built-in roles and user agent loading.
- `laccolith-tui` owns terminal rendering and input state.
- `bin/laccolith` is the only product executable.

The first release may run helper processes for a sandbox, provider CLI bridge,
or isolated validation. They are private versioned helpers owned by the host,
not additional user-facing products.

## Command and interpreter boundary

The pure run core emits versioned commands. The host admits each command through
policy, interprets it with Eio, and returns a versioned result. The command
families include model calls, repository reads, index queries, edits, process
runs, validation, approval, checkpoint, and explicit notes.

The live interpreter may use local OCaml effects to make control flow direct.
Those effects are lowered to host admissions and are never the durable recovery
or plugin protocol. A replay interpreter consumes recorded results. A
reexecute operation creates a new attempt identity and performs a new live
request. A resume operation reconciles unsettled admissions before continuing.

The host records an admission before an external effect and records the observed
result and settlement after it. An interrupted effect remains uncertain until
its operation identity is reconciled. UI events are projections of this journal
and do not create execution authority.

## Capability boundary

Capabilities are abstract values with private constructors. A read capability
contains the workspace identity, path, scope, observed digest, generation, and
run. An edit admission carries a host-issued opaque capability with owner,
expiry, scope, basis, and revocation state. The host rechecks the current basis
under the writer authority at the write fence. OCaml types prevent accidental
mixing of some scopes, but they do not enforce affine use or filesystem
authority.

## Mutation modes

The host exposes three modes through the same admission and receipt contract.

- **Direct guarded edit** applies an approved exact postimage to the current
  workspace after rechecking the basis. This is the default for ordinary work.
- **Isolated edit** uses a managed worktree or overlay for risky, multi-file, or
  experimental work and presents a patch for separate publication approval.
- **Verification candidate** is an internal baseline/candidate pair used by the
  verifier. It does not silently replace the user's working directory.

## Evidence boundary

The canonical reducer is pure. It receives immutable claims and policy inputs
and returns a decision with unresolved obligations and reasons. Persistence,
ranking, TUI projections, and agent prompts consume that decision. They do not
reimplement eligibility logic.

The reducer must distinguish:

- observed execution
- property verdict
- evidence kind
- admissibility for a purpose
- freshness and revocation
- coverage and incomplete work

## External engines

Formal tools remain external. Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle, target
compilers, language servers, and project test runners are admitted through the
same host execution path. Laccolith records the engine identity and observed
inputs. It never treats a version probe or caller-supplied success boolean as a
verification result.

