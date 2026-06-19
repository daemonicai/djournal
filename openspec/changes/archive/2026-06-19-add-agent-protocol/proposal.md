## Why

djournal's design deliberately keeps the intelligence in the journals, not in a workflow engine: the orchestrator is a small interpreter and coordination patterns are *entry conventions*. The natural "runtime", then, is not coded process-spawning — it is a basic agent running in a harness with the `djournal` CLI as its tool. What that agent (and the harness that loops it) must do is currently encoded only in the implementation and tests. Without a written, harness-agnostic protocol, no one can actually drive the system: an agent author has nowhere to learn how to read a handoff, hand off, fan out, join, retry, or close a journal, and a harness author has no spec for the scan/route/abandon loop. This change writes that protocol down.

## What Changes

- Add a harness-agnostic protocol guide at **`docs/agent-protocol.md`** — the source of truth any agent or harness follows — complementing the on-disk reference in `docs/format.md`.
- Document the **worker-agent protocol**: on being spun up for a journal, read the live handoff (`djournal head <id>`), recover context after a crash/resume (`trail` / `show <n>`), do the step, record progress (`append --as <role> --note`), then take exactly one closing action — hand off (`--to <role>`), fan out (`spawn: @role brief` directives), join (a handoff whose body declares `blocked-on: <child-ids>`), retry (`retry-of:` / `attempt:` within a parent-owned budget), or terminate (`--done-ok` / `--done-failed`). State the single-writer rule plainly: only append to your own journal, only while you hold the baton.
- Document the **orchestrator / harness loop**: each tick — scan the journal set, read each open journal's `head`, evaluate `blocked-on` runnability (dependencies must be closed descendants) via dependency `outcome`s, create child journals from spawn directives (sole creator), route a runnable live handoff by spinning up the addressed agent with the handoff as its prompt, and abandon a silent-and-dead routed journal with the single privileged `done-abandoned`.
- Document **triage** (`djournal triage --to <role> <request>`) as the entry point that opens a root journal.
- Keep every section concrete with example `djournal` command sequences and worked end-to-end flows.

## Capabilities

### New Capabilities
- `agent-protocol`: The agent-facing coordination protocol — the worker-agent loop, the orchestrator/harness loop, and triage — expressed in terms of `djournal` commands and the body conventions, so the runtime is a basic agent in a harness rather than bespoke engine code.

### Modified Capabilities
<!-- None. This documents how to drive the existing capabilities; it changes no behavior. -->

## Impact

- New artifact: `docs/agent-protocol.md`. No source-code changes; the CLI and conventions it documents already exist.
- Complements existing specs (`journal-format`, `journal-cli`, `orchestration`, `task-coordination`) and `docs/format.md`; introduces no new behavior, only a written contract for agents and harnesses.
- Unblocks building an actual runtime: an agent author and a harness author can each implement their half against this guide.
