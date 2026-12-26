# Coding CLI research

This document extracts product patterns from established coding assistants. The
new product should copy the useful behavior, not their brand or implementation.

## Claude Code

Claude Code combines a conversational loop with permissions, checkpoints,
hooks, skills, subagents, context compaction, and MCP. Its useful lesson is to
make the execution policy visible and configurable, keep subagents in separate
context windows, and preserve a user controlled recovery path for file changes.

Laccolith should improve the checkpoint model by recording content addressed
bases, exact postimages, and authority state. A file snapshot alone is not
enough to recover a multi-file transaction or a remote side effect.

## Codex CLI

Codex CLI treats the sandbox and approval policy as separate concepts. It also
supports resumable sessions, subagents, MCP, image context, and machine usable
terminal operation. The useful lesson is that routine work can proceed inside a
bounded sandbox while escalation remains explicit.

Laccolith should make the policy part of every receipt. A receipt names the
enforcement backend, executable identity, environment scope, limits, and cleanup
observation.

## Aider

Aider emphasizes repository maps, explicit file context, architect and editor
modes, in-chat commands, and tight Git integration. The useful lesson is to give
the model a compact structural map and a clear way to separate planning from
editing.

Laccolith should extend this with a graph index, source selectors, a read basis
for edits, and a visible candidate branch. The repository map should be a
retrieval aid, never mutation authority.

## Cline

Cline popularized a user-visible tool loop with approval points, checkpoints,
browser and terminal tools, and a strong workspace-oriented interaction model.
The useful lesson is to keep the user informed about the next consequential
effect instead of hiding all work behind one assistant message.

Laccolith should make approval typed and scoped. Approval for a read, a shell
command, a candidate publication, and a network target should be different
capabilities.

## Continue

Continue combines agent, chat, edit, autocomplete, and terminal modes with
retrieval and post-processing. Its useful lesson is that interactive assistance
and autonomous tasks need different latency and context policies.

Laccolith should keep autocomplete out of the main agent authority path. Fast
suggestion requests can use a separate budget and cache, while edits and
verification remain on the durable effect and evidence path.

## Patterns to combine

The resulting CLI should provide:

- A repository map and graph retrieval layer.
- A plan mode that produces a typed effect plan before mutation.
- A live tool timeline with approvals and cancellation.
- A candidate workspace for edits and validation.
- Hooks and skills with explicit trust and scope.
- Subagents with isolated context and authenticated result handoff.
- Context compaction that preserves pinned facts, control state, and evidence
  references.
- Replayable sessions and durable checkpoints.
- Headless JSON events for CI and automation.

The differentiator is the evidence model. The system should distinguish model
claims, tool observations, verifier results, approvals, and reviewer decisions.

## Sources

- Claude Code behavior and permission model
  https://code.claude.com/docs/en/how-claude-code-works
- Claude Code hooks
  https://code.claude.com/docs/en/hooks
- Codex CLI overview
  https://learn.chatgpt.com/docs/codex/cli
- Codex sandbox model
  https://learn.chatgpt.com/docs/sandboxing
- Aider commands and architect mode
  https://aider.chat/docs/usage/commands.html
- Continue overview and modes
  https://docs.continue.dev/
- Continue autocomplete retrieval and caching
  https://docs.continue.dev/ide-extensions/autocomplete/how-it-works


## Patterns that should not be copied literally

Existing coding CLIs provide useful interaction patterns, but their defaults are
not automatically right for Laccolith.

- Permission prompts should be risk based. Reads and local inspection can use a
  workspace policy default. Writes, process execution, remote targets,
  credentials, and publication need distinct escalation paths.
- Checkpoints should describe the mode. A session resume reconstructs local
  state. A replay consumes recorded events. A reexecute sends a new request.
  Treating all three as “resume” can repeat provider or process effects.
- A repository map is a retrieval aid. It is not complete proof of the source
  graph and cannot authorize an edit. Begin with bounded path, text, and
  structural retrieval before maintaining an expensive graph.
- Architect/editor separation is a useful interaction mode. It does not
  require separate runtime authority or a separate agent process for every
  task. The planner and implementer can use those responsibilities inside one
  supervised run while the full role model uses the same contract.
- Browser, MCP, and plugin ecosystems add reach but also external target and
  supply chain risk. Supervised process tools and explicit host grants should
  qualify before remote extension surfaces use the same host contract.
- Semantic memory is not automatically a feature. It can preserve stale or
  injected instructions. Start with inspectable session records and explicit
  notes, then add extracted memory only after invalidation and deletion work.
- A visible timeline is valuable, but it should project the host journal. UI
  state must never become the source of truth for authority, evidence, or
  recovery.

The product advantage is therefore a narrower execution contract and honest
claim levels, not the number of modes, roles, integrations, or panels.
