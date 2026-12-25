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

## Crate and package layout

The project should remain a small set of libraries with one executable.

- `laccolith-core` contains pure IDs, paths, digests, event types, tool GADTs,
  capability types, and result classifications.
- `laccolith-effects` contains effect declarations and handler interfaces.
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

## Effect boundary

The agent core should be a computation that performs typed effects. The live
handler interprets effects through Eio and the host. The replay handler consumes
recorded event inputs. The deterministic handler supplies fixed responses and
faults. The effect vocabulary should include model calls, repository reads,
index queries, staged edits, process runs, verification, approval, checkpoint,
and memory operations.

The handler must record an event before and after each effect. Effects that can
mutate or contact an external target need an admission record, a result record,
and a settlement record. An interrupted effect remains uncertain until its
operation identity is reconciled.

## Capability boundary

Capabilities are abstract values with private constructors. A read capability
contains the workspace identity, path, scope, observed digest, generation, and
run. An edit admission consumes a capability and rechecks the current basis
under the writer authority. The type system prevents accidental mixing of
whole-file and scoped capabilities, but the host still performs runtime checks
against current bytes and epochs.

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

