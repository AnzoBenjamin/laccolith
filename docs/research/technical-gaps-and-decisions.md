# Technical gaps and decisions

Research date: 2026-12-26

This record closes the gaps found while reviewing the OCaml design, Openbuff's
verification plan, current coding CLIs, and the provider documentation. It is a
planning source. An implementation claim still needs a runnable positive case, a
planted negative case, an unavailable case, and a retained receipt.

The feature-by-feature suitability assessment is in
[feature-set-review.md](feature-set-review.md).

## Decisions that are now fixed

1. The product uses one native **OCaml 5 + Zig (`laccolith-sys`)** executable
   with versioned command, result, and event contracts, an explicit pure run
   state machine, and no public SDK in the first release.
2. Provider profiles identify an exact provider, endpoint, API dialect, model,
   authentication mode, state model, and observed capability set. The strings
   `openai-compatible` and `anthropic-compatible` never select behavior by
   themselves.
3. OpenAI Responses, OpenAI Chat Completions, Anthropic Messages, Anthropic's
   OpenAI compatibility layer, Google Gemini native, AWS Bedrock, Google Vertex
   AI, Azure OpenAI, local native APIs, local OpenAI-compatible APIs, routers,
   and CLI bridges are separate adapters.
4. User/machine config (`~/.config/laccolith/config.toml`) exclusively owns
   provider endpoints, credential references, TLS/proxy settings, and CLI
   bridges. Untrusted repo `laccolith.toml` files cannot override them without
   digest-pinned approval (ADR-011).
5. Provider state is local and replayable by default. A provider-managed state
   feature is opt-in and must be represented in the route's privacy and recovery
   policy. Prompt-cache prefix stability and pre-dispatch token counting are
   first-class BYOK invariants (ADR-012).
6. The native Anthropic Messages adapter is the production path for Anthropic
   features. The OpenAI compatibility route is a bounded evaluation route with
   an explicit feature loss report.
7. The executable and repository are named `laccolith`. The name is provisional
   only until package, source-host, domain, and trademark checks are complete.
8. The first release has explicit evidence levels. Strict verification applies
   to requested validation, review, and verification claims, not to every
   conversational response.
9. Platform support is tiered: Linux and macOS are Tier 1; Windows starts on
   WSL2 with native Windows promoted only after its own qualification spike.

## OCaml capabilities to use deliberately

### Domain modeling and authority

- Algebraic data types and exhaustive matching model event versions, result
  states, claims, receipts, and policy decisions.
- GADTs can tie a request to its result type inside small pure helpers.
  Persisted commands and events use ordinary versioned ADTs so codecs and
  migrations remain straightforward.
- Private and abstract types prevent callers from minting capabilities,
  digests, workspace identities, and prepared transactions.
- Phantom types distinguish read scopes and lifecycle states such as staged,
  admitted, committed, and published. The host still rechecks bytes and
  generations at the write fence.
- Extensible variants can let independently built libraries add diagnostics or
  effect constructors. Persisted events use closed, versioned schemas instead.
- Polymorphic variants are useful for adapter-local diagnostics. They should be
  converted to closed error values before crossing a persistence or plugin
  boundary.
- First-class modules select a provider, storage backend, or parser at runtime.
  Functors are reserved for stable compile-time variation.

### Concurrency and resource lifetime

- OCaml 5 effect handlers can make model, tool, approval, checkpoint, and verify
  operations direct inside the live interpreter. The durable boundary remains
  a serializable command and event algebra. A continuation is process-local and
  cannot be a durable session checkpoint.
- Eio supplies fibers, switches, cancellation contexts, streams, networking,
  filesystems, clocks, processes, promises, semaphores, and domain managers.
  Every run gets a switch that owns its child processes, network streams,
  watchers, and temporary directories.
- Cancellation is a control signal, not proof that the external operation did
  not happen. The event log must preserve `cancelled` and `uncertain` outcomes.
- Domains and Eio executor pools are for independent CPU work such as parsing,
  hashing, and verification. Shared mutable state must be isolated behind
  message passing, atomics, or a single owner.
- The [orchestration contract](../architecture/orchestration.md) and ADR-037
  require one bounded CPU executor and a shared host resource governor, while
  SQLite retains its dedicated owner. Parent/child task reducers, join/failure
  policy and durable budget suballocations are additional targets, not features
  established by using Eio switches.
- Potentially blocking native filesystem work needs bounded worker placement,
  with lock lifetime and owner-only settlement preserved. The per-operation
  FFI contract covers ownership, allocators, GC roots/runtime locks, callbacks,
  cancellation and effects after errors. ABI layout checks alone are insufficient.
- `Atomic`, `Mutex`, `Condition`, and domain-local storage are implementation
  tools, not authority. Their use belongs in host and store modules.

### Boundaries and tooling

- `compiler-libs` and `Parsetree` can provide precise OCaml source structure,
  but they are compiler-version coupled. Tree-sitter or another baseline parser
  remains the portable index path.
- `Dynlink` performs type and interface compatibility checks for OCaml plugins,
  but native plugin support is platform constrained and a loaded plugin still
  runs in the host process. Untrusted extensions need a process or WASM boundary.
- PPX deriving can generate JSON codecs, equality, ordering, and printers. The
  generated code must be checked into reproducible builds and covered by schema
  fixtures. PPX output does not replace migration logic.
- `Format`, typed formatters, and explicit JSON projections keep human output
  and machine events separate. A pretty printer must never become the wire
  protocol.
- Angstrom's incremental and unbuffered parsers fit SSE, JSON Lines, and bounded
  tool output. Parser state machines still need terminal and disconnect cases.
- Native compilation, Dune lock files, `-opaque` for stable interfaces, and
  Flambda 2 for measured hot paths support reproducible release builds. Flambda
  is an optimization choice, not a correctness dependency.
- `Marshal`, raw polymorphic comparison, `Obj`, and unchecked C stubs are not
  persistence or authority mechanisms.

### What OCaml does not provide

OCaml does not provide ownership or borrowing, affine capability consumption,
filesystem race resistance, a sandbox, durable continuations, portable native
plugin isolation, or a provider protocol. The design must provide those through
abstract types, runtime admission checks, host-specific isolation bindings,
explicit event recovery, and versioned adapters.

## Provider protocol findings

### The API families are semantically different

| Route | Request and state model | Stream and tool model | Production consequence |
|---|---|---|---|
| OpenAI Responses | Typed input/output items. Can use `previous_response_id` or Conversations state. Responses are stored by default unless policy disables it. | Semantic lifecycle events. Function calls carry a `call_id` and results return as `function_call_output`. Built-in tools and reasoning items are first-class. | Keep an item state machine, a storage policy, and a correlation table. `store` and state retention are privacy decisions. |
| OpenAI Chat Completions | `messages` transcript is client-managed. `choices` can represent multiple generations. | Choice and delta chunks. Tool calls arrive as incremental fragments in a message delta. | Keep a message transcript and assemble tool arguments before admission. Do not reuse the Responses decoder. |
| Anthropic Messages | Stateless message turns with a top-level `system` field. Content is an ordered block list. | `message_start`, content block start/deltas/stops, `message_delta`, and `message_stop`. Tool input and thinking have distinct delta types. | Preserve block order, partial JSON, signatures, stop reasons, and unknown event types. Run tools only when the completed stop state authorizes them. |
| Anthropic OpenAI compatibility | Chat Completions only. System and developer messages are hoisted. | OpenAI-shaped choices and deltas. Native thinking, caching, files, audio, and strict tool behavior are reduced or absent. | Use only as a declared compatibility route. Report the lost features and validate schema output locally. |
| OpenRouter Responses | OpenAI-shaped Responses surface, but stateless. Full history is required and `store` or `previous_response_id` is rejected. | Responses-style events and provider routing metadata. | Do not assume OpenAI state semantics. Charge and retry against the router route, not the upstream model name alone. |
| LM Studio native | `/api/v1/chat` supports local state and model-management features. | Native events differ from the compatibility endpoints. | Prefer the native route when the user wants local model loading, state, or MCP integration. |
| vLLM and other OpenAI-compatible servers | Usually Chat Completions and increasingly Responses, with implementation-specific subsets. | Tool behavior, templates, strictness, and parallel calls vary by model and server configuration. | Probe the exact endpoint and model. A successful `/models` response is discovery, not capability proof. |
| CLI bridge | The local provider CLI owns authentication and its own event format. | Process stdout/stderr or a documented JSON event stream. | Treat it as a supervised child process with version and executable identity. Never scrape private credential files. |

“Compatible” means a route accepts some familiar request shape. It does not
mean that request fields, event order, tool semantics, retention, error codes,
headers, or limits are portable.

### Required normalized provider model

The core request keeps ordered content blocks, tool schemas, output policy,
reasoning preference, attachments, cache hints, deadline, cancellation, attempt identity, and budget reservation. The adapter returns normalized events plus
these observations:

- exact endpoint, provider, model, API version, and adapter version
- authentication kind and workspace or project scope when exposed
- stateful versus stateless behavior and retention setting
- stream framing and terminal event observed
- tool-call correlation, parallel-call behavior, and schema enforcement
- structured output behavior and refusal representation
- image, document, audio, citation, cache, and reasoning support
- context and output limits, rate-limit headers, request ID, and usage
- unknown fields retained in a namespaced extension map

The normalized model must preserve provider-specific values that affect the
agent loop. It must not pretend that an absent feature is supported because a
nearby dialect has it.

## BYOK setup improvements

### Setup starts from a goal

`laccolith init` asks whether the user wants a local model, a direct provider
key, an existing provider CLI login, a router, a custom endpoint, or a headless
CI reference. The user then selects a route and model. Provider vocabulary is
shown after route discovery instead of being required before setup.

The wizard:

1. identifies the workspace and writes no project changes until the user saves
2. detects local endpoints and supported provider CLIs without reading secrets
3. accepts an API key through a hidden prompt, environment reference, or OS
   credential store
4. validates the URL, TLS mode, host allowlist, and request dialect
5. lists models when the route exposes a catalog
6. offers a user-approved, token-limited capability probe with an estimated cost
7. shows the redacted effective configuration, data destinations, retention,
   and unavailable features
8. asks the user to select defaults for interactive work, review work, and cheap
   background work
9. writes a human-readable `laccolith.toml` containing credential references,
   never raw credentials

The connection check and model capability probe are separate actions. A metadata
request may establish authentication while a generation probe may cost money or
consume quota. The CLI must say which action will happen before it happens.

### Credential and configuration rules

- Trusted host/provider config (CLI override → process env → user-global
  `~/.config/laccolith/config.toml` → OS credential store via `laccolith-sys` →
  safe default) exclusively owns `base_url`, credential references, TLS/proxy
  policy, and CLI bridges.
- Untrusted repository `laccolith.toml` may only set workspace hints, ignored
  paths, verification profiles, and model aliases unless explicitly approved
  and pinned by digest in user trust state.
- Store `env:NAME`, OS-keychain references, or short-lived token references.
  Allow one-off stdin input without persisting it.
- Never write raw keys to `laccolith.toml`, shell history, event logs, prompts,
  child argv, crash reports, or provider error text.
- Redact known key formats, authorization headers, cookies, and credential-like
  JSON fields before diagnostics or persistence.
- Show the source of every effective field and allow credential rotation and
  deletion without deleting sessions.
- Keep provider route identity separate from model identity. A route may point
  to a router or local server whose model catalog changes.
- For custom endpoints, require explicit opt-in for non-TLS remote URLs and
  block ambiguous redirects. Treat endpoint discovery as a network capability.
- A CLI bridge must use its documented command and environment contract. Its
  process identity, version, exit status, output framing, and cleanup are
  receipts in the run journal.

### Probe and doctor matrix

`laccolith provider probe` performs bounded, redacted checks in this order:

1. parse and canonicalize the URL and credential reference
2. check DNS, proxy, TLS, response content type, and redirect policy
3. call a model catalog endpoint when available
4. send a tiny user-approved request only when a generation probe is needed
5. test streaming framing, terminal events, tool-call assembly, structured
   output, cancellation, usage, rate-limit headers, and request IDs
6. cache the result against provider, endpoint, model, API version, and config
   digests

`laccolith doctor provider` explains each failure as one of discovery,
configuration, authentication, capability, quota, transport, or provider
behavior. It prints a safe next action without exposing a secret. Probe results
expire on endpoint, model, API-version, credential-scope, or capability-policy
changes.

## Drift controls

- Keep a provider protocol manifest with source URL, retrieval date, API version,
  adapter version, and fixtures covered.
- Keep `declared`, `observed`, `effective`, and `unavailable` capability states
  separate. Do not upgrade a state from a version probe alone.
- Require golden fixtures for complete streams and fault fixtures for truncated,
  duplicated, reordered, unknown, and malformed events.
- Run a route-specific compatibility suite against a local fixture server before
  live qualification. Live tests are opt-in and redact all retained payloads.
- Version normalized events and configuration migrations. Store raw provider
  event hashes, not raw secrets or unbounded prompt bodies.
- Make retries route-aware. A disconnected request may have been accepted. Do
  not retry an effectful turn without an idempotency or reconciliation policy.
- Use one admission owner for retry, failover, descendant requests, and parallel
  tools so budgets and uncertainty cannot be double-counted.

## Research sources

- [OCaml 5.5 effect handlers](https://ocaml.org/manual/5.5/effects.html)
- [OCaml 5.5 native compiler and Dynlink](https://ocaml.org/manual/5.5/native.html)
- [OCaml 5.5 standard library](https://ocaml.org/manual/5.5/stdlib.html)
- [Eio package documentation](https://ocaml.org/p/eio/latest/doc/index.html)
- [Angstrom package documentation](https://ocaml.org/p/angstrom/latest/doc/angstrom/Angstrom/index.html)
- [OpenAI Responses migration](https://developers.openai.com/api/docs/guides/migrate-to-responses)
- [OpenAI Responses streaming](https://developers.openai.com/api/docs/guides/streaming-responses)
- [OpenAI function calling](https://developers.openai.com/api/docs/guides/function-calling)
- [Anthropic Messages streaming](https://platform.claude.com/docs/en/build-with-claude/streaming)
- [Anthropic OpenAI compatibility](https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk)
- [Anthropic API versioning](https://platform.claude.com/docs/en/api/versioning)
- [OpenRouter Responses](https://www.openrouter.ai/docs/api_reference/responses/overview)
- [LM Studio REST API](https://lmstudio.ai/docs/developer/rest)
- [vLLM OpenAI-compatible server](https://docs.vllm.ai/en/stable/serving/openai_compatible_server/)
