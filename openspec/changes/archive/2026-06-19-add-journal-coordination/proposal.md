## Why

Multiple AI agents need to collaborate on a single piece of work, but they do not run at the same time — one finishes and shuts down before the next is spun up, and work can stretch across hours or days. There is no shared live memory to coordinate through. djournal makes the coordination medium an append-only journal file per task: agents read the durable record, do their part, append their results, and hand off — so the work survives across agent lifetimes, crashes, and time.

## What Changes

- Introduce the **journal** as the unit of coordination: one append-only file per task, with sequentially numbered entries, backlinks threading each entry to the task start, and inline markers that make any slice cheaply retrievable.
- Establish a **single-writer invariant**: every journal is public-read, private-append. Any agent may read any journal; only the current baton-holder appends, and only to its own. Coordination is reading others and writing yourself — never writing into another's journal.
- Define a small set of **entry kinds** over one primitive: notes (history/heartbeat), handoffs (routing to the next agent), and terminals (`done-ok` / `done-failed`). A journal's final terminal block is its public return value.
- Provide a **CLI** that owns entry numbering (the serialization point) and serves indexed retrieval — `head`, `show <n>`, `trail`, `outcome`, `append` — so agents read only the slice they need from an ever-growing log.
- Add an **orchestrator**: a stateless fleet scheduler that scans journals, routes each live handoff to the addressed agent, creates child journals from spawn directives, evaluates `blocked-on` dependencies to decide runnability, and may write one thing it doesn't own — a `done-abandoned` terminal for a silent journal.
- Define **cross-journal coordination**: fan-out by spawning child journals, join by declaring `blocked-on` and letting the orchestrator observe terminality, supervision by having a parent handle a child's `done-ok` / `done-failed` / `done-abandoned`, and retry-by-reference (a fresh journal that reads the frozen failed one).
- Establish the **journal lifecycle**: `open → closed (ok | failed | abandoned)`, with closed journals frozen and immutable, referenced read-only by their heirs.

## Capabilities

### New Capabilities
- `journal-format`: The append-only journal file — entries, sequential numbering, entry kinds (note / handoff / terminal), task-start backlinks, inline markers/index, the single-writer invariant, and the lifecycle state machine with close-on-terminal immutability.
- `journal-cli`: The command-line tool that is the sole entry-number allocator and the agents' lens into journals — atomic append and marker-indexed retrieval (`head`, `show`, `trail`, `outcome`).
- `orchestration`: The stateless fleet scheduler — scanning journals, routing live handoffs to agents, creating journals from spawn directives, evaluating `blocked-on` runnability across journals, and declaring `done-abandoned` for silent journals.
- `task-coordination`: Cross-journal semantics — fan-out via spawn, join via `blocked-on`, supervision over `done-ok` / `done-failed` / `done-abandoned`, retry-by-reference, and failure propagation up the supervision tree.

### Modified Capabilities
<!-- None — this is the foundational change for a greenfield project; no existing specs. -->

## Impact

- Greenfield: introduces the core architecture of djournal. No existing code or specs to modify.
- New artifacts: a journal file format, a CLI tool (Zig, single static binary), and an orchestrator loop.
- Open design questions deferred to `design.md`: the exact marker/index format, the full CLI verb set, the `to:<role>` → real-agent registry, the retry-budget owner, and the request → first-journal entry point (triage).
