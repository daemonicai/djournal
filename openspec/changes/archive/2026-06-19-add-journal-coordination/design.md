## Context

djournal coordinates multiple AI agents that work on a shared task but never run at the same time and may be separated by hours or days. There is no shared live memory. The coordination medium is therefore a durable, append-only record: one journal file per task. Agents read the record, do their part, append their results, and hand off. The work survives agent shutdown, crashes, and the passage of time.

The conceptual model emerged from exploration and is now being frozen. This document records the decisions behind it and the implementation-shaped questions still open. The implementation language is Zig: the orchestrator invokes the CLI constantly (every `head` / `outcome` / `append`, every tick, across the fleet), so a small single binary with negligible startup and no runtime fits the usage profile, and comptime helps enforce the append-only / immutability invariants.

## Goals / Non-Goals

**Goals:**
- A coordination model where the journal *is* the state machine and program counter, not an external engine.
- A contention-free concurrency story: never a contended write anywhere in the system.
- Context economy: an agent reads only the slice it needs from an ever-growing log.
- Durable crash-recovery and supervision (retry, escalate) as first-class outcomes.

**Non-Goals:**
- Real-time / synchronous agent collaboration or shared live memory.
- Branching or multiple concurrent writers within a single journal (parallelism lives across journals).
- A general workflow engine; coordination logic lives in journal entries, not orchestrator code.
- Defending the journal against adversarial agents (agents are assumed cooperative-but-fallible).

## Decisions

### One journal per task; parallelism across journals
Each task is one append-only file with a single writer at a time. Fan-out is expressed as multiple journals, not branches within a file. *Why:* this preserves the simplest possible per-file model — single baton, sequential numbering, no merge semantics — and pushes parallelism to the directory level where it is a scheduling problem, not a file-format problem. *Alternative considered:* one global journal with total order (simple to reason about, but contention on the tail and fights "async + many agents"); per-agent git-like logs with merge (no central authority, but merge semantics are the whole problem we want to avoid).

### Public-read, private-append (single-writer invariant)
Any agent may read any journal; only the baton-holder appends, and only to its own. Coordination is reading others plus writing yourself. *Why:* there is then never a contended write in the entire system, so per-journal numbering is trivially safe and cross-journal coordination is all reads. *Alternative considered:* children writing completion into a parent's journal (event-driven, but reintroduces shared mutable state and write contention).

### One entry primitive, distinguished by addressee
Note (to no agent), handoff (to an agent), terminal (to a `done-*` sentinel). *Why:* a single concept covers history, routing, and return values; the driver routes on the latest *handoff*, ignores notes, and treats terminals as closure. *Alternative considered:* distinct entry types with separate schemas (more rigid, more code, no clear gain).

### The orchestrator is a small interpreter, not an engine
Its verbs are **create** (journals from spawn directives), **route** (live handoffs to agents), and **evaluate** (`blocked-on` runnability), plus one privileged **abandon**. Coordination patterns are expressed as new *entry conventions*, not new orchestrator code. *Why:* keeps intelligence in the journals so the system stays inspectable and the orchestrator stays replaceable. *Alternative considered:* a stateful workflow/DAG engine (drifts from reality, must be kept in sync with the journals).

### Dependency-as-data joins (`blocked-on`)
A parent declares `blocked-on: [children]` in its own journal and stops; the orchestrator observes the children's closure and makes the parent runnable. *Why:* keeps every journal single-writer — nobody is ever notified by a write into their file — at the cost of the scheduler reading across journals to decide runnability. *Alternative considered:* children push completion to the parent (breaks single-writer).

### Structured terminality and supervision tree
Terminals are `done-ok`, `done-failed`, or `done-abandoned`, and a blocked parent handles all three — this makes journals a supervision tree (Erlang/OTP-shaped). Failure an ancestor cannot handle propagates upward by the ancestor closing its own journal `done-failed`. *Why:* turns join into real cross-journal control flow (try/catch) and gives durable "let it crash" recovery.

### Retry by reference, not resume
A retry spawns a *fresh* journal whose brief references the frozen failed journal read-only. *Why:* combines the safety of restart (clean single-writer slate) with the learning of resume (the successor studies the corpse), without ever mutating a closed journal.

### Inline markers as the index
Markers live in the file itself, not a sidecar. *Why:* single source of truth, no index/file drift; the CLI locates any slice (entry, trail, head, outcome) via markers, keeping reads bounded by slice size. The liberal progress notes double as a heartbeat for liveness/abandonment and as the resume trail.

### The CLI owns numbering
Append + number allocation is one atomic CLI operation. *Why:* agents cannot be trusted to pick non-colliding numbers; the CLI is the serialization point (and the only writer mechanism), which is also where single-writer and closed-journal rules are enforced.

## Risks / Trade-offs

- **Orchestrator responsibility creep** → guard the rule that new coordination patterns are new *entry conventions*, not new orchestrator code; keep its verb set to create/route/evaluate/abandon.
- **Dependency cycles → deadlock** (A blocked-on B, B blocked-on A) → a spawn-built tree cannot cycle, but arbitrary `blocked-on` can; the orchestrator should detect cycles or the model should constrain `blocked-on` to descendants.
- **The liveness gap** (an agent dies before writing any terminal) → resolved by orchestrator-declared `done-abandoned` driven by entry timestamps, the one sanctioned exception to single-writer; threshold tuning is a real knob.
- **Re-run idempotency** (a crashed-and-resumed agent re-doing work) → mitigated by the backlink trail letting a resumed agent see what was already done; agents should write checkpoint-ish notes, not just chatter.
- **Cross-journal read cost at fleet scale** → the scheduler reads many `head`/`outcome` slices per tick; the marker index keeps each read cheap, but a very large journal set may need a runnable-set cache.

## Open Questions

- **Marker/index format** — concrete on-disk syntax for entry markers and how the CLI resolves a slice to exact line ranges.
- **Full CLI verb set** — beyond `append`, `head`, `show <n>`, `trail`, `outcome`: what else (e.g. `spawn`, `status`, `list`)?
- **Agent registry** — how `to:<role>` resolves to a real agent the orchestrator can spin up and prompt.
- **Retry-budget owner** — does the parent count attempts (per-case) or is there a global orchestrator policy?
- **Entry point / triage** — how an inbound request becomes the first journal and its task-start entry.
- **Cycle handling** — detect-and-fail, or constrain `blocked-on` to descendants by construction.
