# Provider and BYOK workplan

This plan expands the production workplan with the provider and setup work that
must be complete before users can trust the first release.

## Provider profile model

Implement a `Conduit` registry whose entries are versioned profiles. A profile
selects transport, auth, request dialect, stream decoder, model discovery,
capability mapping, retry rules, and redaction policy. The agent runtime sees a
normalized request and normalized event stream.

Profiles required for the first release are OpenAI Responses, OpenAI Chat
Completions, Anthropic Messages, explicit OpenAI compatible local or router
profiles, explicit Anthropic compatibility mode, and a qualified CLI bridge for
an existing subscription if the user chooses it.

## Capability and dialect fixtures

Create recorded and live fixtures for ordinary text, multiple tool calls,
partial arguments, call correlation, parallel calls, reasoning or thinking,
refusals, images, documents, structured output, prompt caching, usage records,
rate limits, malformed SSE, disconnects, duplicate terminal events, provider
errors after partial output, stateful response IDs, and stateless full-history
requests.

Fixtures assert normalized events, raw event digests, terminal state, retry
classification, and whether a second request is safe.

## Setup wizard

```text
nacre init
nacre provider add
nacre provider probe
nacre provider list
nacre provider show --effective
nacre provider set-default <route>
nacre provider remove <route>
nacre doctor provider
```

The wizard writes a human readable `nacre.toml` plus a credential reference. It
prefers environment variable references and the operating system credential
store. It never writes a raw key to the project file, shell history, event log,
or prompt transcript.

The wizard asks what the user wants to do. It supports a detected local model,
a direct provider key, an existing signed-in provider CLI, an OpenRouter-style
router, a headless CI environment reference, and a custom endpoint with an
explicit request dialect.

## Configuration and credentials

Resolve settings from command-line overrides, process environment references,
project `nacre.toml`, user `nacre.toml`, credential store references, and safe
defaults. Show the source of every effective field and redact credentials.

Prefer environment references for CI, OS credential stores for interactive use,
hidden prompt or stdin for one-off setup, and short-lived OAuth tokens where
available. Scrub common key patterns from diagnostics. Let users export and
delete credentials independently of sessions.

## Acceptance gates

### Setup gate

A clean machine can run `nacre init`, configure a direct provider or local
endpoint, probe the model, send a redacted test request, and start a headless
session without editing a config file by hand.

### Protocol gate

Every required profile passes live and recorded event fixtures for text, tool
calls, partial streams, errors, cancellation, retry, and usage. Unsupported
features are reported as unavailable. A successful HTTP response alone never
qualifies a provider profile.

### Safety gate

Keys never appear in logs, event files, prompt context, crash reports, child
arguments, or TUI rendering. Process-dump and redacted-diagnostic fixtures are
part of the suite.

### Recovery gate

A disconnect or process crash after a request is sent produces an uncertain
attempt. The runtime can reconcile it or ask the user. It never blindly repeats
an effect that may have been accepted by the provider.
