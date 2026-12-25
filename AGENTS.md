# Ocamlbuff repository instructions

Ocamlbuff is a separate coding CLI design and implementation project. It is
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

## OCaml conventions

- Keep policy reducers pure and side effects behind small module interfaces.
- Prefer algebraic data types and exhaustive matches over string tags.
- Use abstract types and private constructors for capabilities.
- Use Eio for direct-style I/O when the dependency is introduced.
- Use effects for host operations only when the handler boundary is explicit.
- Do not expose raw filesystem paths or subprocess handles from the core model.

## Change discipline

- Update the relevant design document when a product contract changes.
- Record architecture decisions in `docs/architecture/decisions.md`.
- Do not call a feature shipped because its schema or adapter exists. A feature
  needs an executable positive case, a planted negative case, and an honest
  unavailable path.

