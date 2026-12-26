# Naming review

The old Buff naming is retired. The product needs a name that suggests a
stable execution core, layered context, and careful evidence without implying a
hosted model service or a generic agent framework.

## Candidate screen

This is a product and package search snapshot from 2026-12-26. It is not legal
trademark clearance.

| Candidate | Product fit | Search result | Decision |
|---|---|---|---|
| **Laccolith** | A hard intrusion that sits beneath and raises surrounding strata. It maps to a local execution core shaping layered context and evidence. Short command name, distinctive spelling. | Exact searches returned geology references and no direct coding CLI, agent, or package match in the checked sources. | **Recommended** |
| Ceraun | Rare word associated with thunder and a sudden signal. Memorable but weakly connected to guarded coding work. | No direct coding CLI match found in the checked sources. | Alternate |
| Sepiolite | Porous mineral that absorbs and holds material. It suggests context capture but is long and difficult to spell. | Exact searches returned mineral and industrial material references, with no direct coding CLI match found. | Alternate |
| Nacre | Layered shell material with a hard core. Good metaphor, but `nacre.work` and `@nacre.work` already identify an agent context product. | Direct adjacent product overlap. | Rejected |
| Keelson | Load-bearing structural member. Strong local-host metaphor. | Existing local agent harness and other developer products use the name. | Rejected |
| Exedra | A place for discourse and review. | Existing smart-lighting and HR software products use the name. | Rejected |
| Stria | A line or groove that could represent a trace. | Existing PyPI software and scientific projects use the name. | Rejected |
| Plinth | Stable foundation. | Existing AI engineering toolkit and other agent products use the name. | Rejected |
| Tegmen | Covering layer and governance metaphor. | Existing governance-first automation company uses the name. | Rejected |
| Lamina | Layer or sheet, a direct fit for context. | Existing AI workflow CLI and package ecosystem use the name. | Rejected |
| Evidra | Evidence-oriented and easy to say. | Existing MCP evidence recorder, VS Code extension, and other products use the name. | Rejected |
| Auctra | Authority-oriented coined name. | Existing agent authorization companies, SDKs, and packages use the name. | Rejected |

## Product name

**Laccolith** is the provisional product name. The binary, Dune project, OCaml
library prefix, configuration file, state directory, and documentation use
`laccolith` consistently. The name is not a claim that the product is a
geology tool.

Before a public release, check the exact name and likely variants in package
registries, source hosts, domains, and trademark databases. The release gate
must record those checks and the selected ownership decision.

## Product vocabulary

User-facing surfaces, CLI commands, headless JSON schemas, and internal code
should use **plain, precise engineering terms** rather than custom metaphors.
Introducing a parallel fantasy vocabulary (such as "Writ", "Anchor", "Seal",
"Crucible", or "Loom") adds cognitive load without clarifying authority or
lifecycle.

| Concept | Standard Laccolith term | Use |
|---|---|---|
| Agent run | Run / Session / Turn / Step | Visible sequence of steps, commands, and decisions |
| Host operation | Command / Event | Requested operation and its journaled outcome |
| Scoped permission | Capability / Lease | Scoped authority issued and rechecked by the host |
| Workspace identity | Workspace / Trust | Canonical workspace root and trust policy |
| Evidence graph | Evidence / Claims | Claims, receipts, dependencies, and contradictions |
| Verification proof | Receipt | Bounded result tied to exact inputs and postimages |
| Isolated edits | Candidate / Worktree | Isolated proposed change set |
| Repository index | Index / Generation | Generation-backed code structure and search |
| Context assembly | Context compiler | Prefix-stable retrieval and prompt assembly |
| Durable memory | Memory / Note | Governed record with source and validity links |
| Review surface | Review | Work awaiting human or role review |
| Durable recovery | Checkpoint | Recoverable journal snapshot and reconciliation point |
| Provider profile | Route | Exact provider, endpoint, and dialect configuration |
| Built-in role | Role | Reviewed role definition interpreted by the run engine |

## Search notes

- `Nacre` was removed from consideration after finding the adjacent
  `nacre.work` agent context product and package namespace.
- `Laccolith` had no direct coding-agent or package collision in the checked
  web, npm, PyPI, and source-host searches. This is a search result, not a
  guarantee of availability or trademark ownership.
