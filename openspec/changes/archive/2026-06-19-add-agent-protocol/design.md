## Context

The coordination model is complete and tested: a CLI (`djournal`) that owns numbering and serves marker-indexed reads, a single-writer append-only journal format, and an orchestrator that scans/routes/evaluates/abandons. The pieces a *human* needs to operate it live in code and tests. The remaining gap is a written, harness-agnostic protocol so two independent authors — one writing the worker agent's system prompt, one writing the harness loop — can drive the system without reading the source. This change is documentation only; it adds no behavior.

## Goals / Non-Goals

**Goals:**
- A single source of truth (`docs/agent-protocol.md`) for how an agent and a harness use `djournal`.
- Concrete, copy-pasteable `djournal` command sequences for every action and at least one worked end-to-end flow.
- Harness-agnostic: nothing tied to a specific agent framework, so any harness (including a basic loop) can implement it.

**Non-Goals:**
- Implementing a harness, process-spawning, or an agent registry in code (a later change, if wanted).
- Re-specifying the on-disk format or CLI verbs — those are `docs/format.md` and the existing specs; this guide references them.
- Prescribing agent *reasoning* (how to do a task) — only the coordination contract around it.

## Decisions

### One guide, two roles, plus triage
`docs/agent-protocol.md` is organized as: a short model recap (link to `docs/format.md`), the **worker-agent protocol**, the **orchestrator/harness loop**, **triage**, and a worked example. *Why:* the two audiences (agent author, harness author) read different sections but share the conventions; one file keeps them consistent. *Alternative considered:* separate worker/orchestrator files — risks drift between halves that must agree on conventions.

### The worker contract is "read your baton, do one step, take exactly one closing action"
Documented worker steps: (1) `djournal head <id>` to get the live handoff (your prompt); (2) optionally `trail`/`show <n>` to recover what was already done (crash/resume); (3) work; (4) `append --note` for progress/heartbeat; (5) exactly one of: hand off (`--to`), fan out (`spawn:` directives + a `blocked-on:` handoff), retry (`retry-of:`/`attempt:`), or terminate (`--done-ok|--done-failed`). *Why:* mirrors the format/coordination specs exactly and makes the single-writer rule operational — an agent only ever touches its own journal, only while addressed. *Alternative considered:* free-form guidance — too loose to guarantee the invariants.

### The harness loop is the orchestrator's verbs as commands
Documented loop (one tick): list journals → for each open journal `head` → evaluate `blocked-on` by reading each dependency's `outcome` (closed-descendant rule) → create children from `spawn:` directives (sole creator) → route a runnable handoff by spinning up the addressed agent with the handoff body as its prompt → abandon a silent-and-dead routed journal with one privileged `done-abandoned`. *Why:* this is precisely what `orchestrator.zig` does, restated so a harness author can reproduce it; whether the loop is a script, a cron, or an "orchestrator agent" is left open. *Alternative considered:* mandating an LLM orchestrator — unnecessary; the loop is mechanical.

### Conventions are quoted, not redefined
`spawn:`, `blocked-on:`, `retry-of:`, `attempt:`, addressee sigils (`@role`, `!done-*`, `-`) are quoted from `docs/format.md`/the coordination capability with examples, with a pointer to the canonical definitions. *Why:* avoid two divergent definitions of the same convention.

### Retry budget is the parent's, stated as such
The guide documents that a supervising parent reads a failed child's `attempt:` and decides retry-vs-escalate against its own budget (`withinBudget`-style), and escalates by closing its own journal `done-failed`. *Why:* matches the resolved design decision (parent-owned budget) so agent authors implement it consistently.

## Risks / Trade-offs

- **Doc/code drift** → mitigated by referencing `docs/format.md` and the specs as canonical for format and behavior, and keeping examples runnable against the real CLI (a task verifies the command sequences).
- **Over-prescription** → the guide fixes the *coordination* contract only and explicitly leaves harness mechanics (scheduling cadence, agent runtime, liveness signal) to the implementer.

## Open Questions

<!-- None. Scope is a single documentation artifact over an already-built, already-specified system. -->
