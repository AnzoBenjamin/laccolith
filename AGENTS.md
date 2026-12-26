# Laccolith repository instructions

Laccolith is a separate coding CLI design and implementation project. It is
not a port branch of Openbuff and must not add files to the parent repository.

## Product constraints

- BYOK only. Provider calls go directly from the local process to the provider
  selected in project configuration.
- The host owns workspace identity, tool execution, capability issuance,
  mutation admission, evidence, and recovery.
- Every claim shown as verified must have a replayable receipt or an explicit
  incomplete status.
- All user facing mutations require an explicit authority path. A model output,
  tool stdout, or imported artifact cannot mint authority by itself.

## OCaml + Zig conventions

- Keep policy reducers, the run state machine, edit patch resolution, and shell
  AST permission validation pure in `laccolith-core`.
- Keep all Zig code strictly inside `laccolith-sys` behind a narrow, versioned
  C ABI for OS/terminal/C-library bridging; never put domain, policy, or
  evidence logic in Zig.
- Prefer algebraic data types and exhaustive matches over string tags.
- Use abstract types and private constructors for capabilities.
- Use Eio for direct-style host I/O, and isolate blocking SQLite I/O on a
  dedicated single-writer Eio domain.
- Use an explicit pure state machine (`run_state -> event -> run_state *
  command list`) for resumable agent workflows rather than process-local OCaml
  effect continuations.
- Do not expose raw filesystem paths or subprocess handles from the core model.

## Change discipline

- Update the relevant design document when a product contract changes.
- Record architecture decisions in `docs/architecture/decisions.md`.
- Do not call a feature shipped because its schema or adapter exists. A feature
  needs an executable positive case, a planted negative case, and an honest
  unavailable path.

