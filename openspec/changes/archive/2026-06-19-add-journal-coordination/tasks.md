## 1. Project setup

- [x] 1.1 Initialize the Zig project (build.zig, executable target, `zig build test` setup)
- [x] 1.2 Decide and document the on-disk marker/index format for journal entries (resolves Open Question: marker format)
- [x] 1.3 Define the journal directory layout and task-id scheme

## 2. Journal format core

- [x] 2.1 Implement the entry model: number, addressee, task-start backlink, body
- [x] 2.2 Implement entry-kind resolution from addressee (note / handoff / terminal `done-ok|done-failed|done-abandoned`)
- [x] 2.3 Implement marker serialization so a slice's exact line range is locatable without full parse
- [x] 2.4 Implement the journal lifecycle (`open → closed`) and freeze-on-terminal immutability
- [x] 2.5 Enforce append-only: reject any mutation of existing entries

## 3. CLI

- [x] 3.1 Implement atomic `append` that allocates the next number and writes entry + markers + backlink
- [x] 3.2 Enforce single-writer and closed-journal rules at append time
- [x] 3.3 Implement `head` (latest unfulfilled handoff, or terminal if closed)
- [x] 3.4 Implement `show <n>`, `trail`, and `outcome` indexed retrieval via markers
- [x] 3.5 Verify retrieval cost is bounded by slice size, not journal size (large-journal test)

## 4. Orchestrator

- [x] 4.1 Implement the stateless scan over the journal set
- [x] 4.2 Implement routing: spin up the agent a live handoff is addressed to and prompt it with the entry
- [x] 4.3 Implement `blocked-on` runnability evaluation by reading dependency outcomes (no writes)
- [x] 4.4 Implement journal creation from spawn directives (orchestrator is sole creator)
- [x] 4.5 Implement abandonment: timestamp-based liveness check and the single `done-abandoned` terminal write
- [x] 4.6 Resolve `to:<role>` to a spin-uppable agent via an agent registry (resolves Open Question: registry)

## 5. Coordination semantics

- [x] 5.1 Support fan-out: a parent recording multiple spawn directives → independent child journals
- [x] 5.2 Support join: a parent handoff that declares `blocked-on` children, gated by the scheduler
- [x] 5.3 Support supervision: parent handling of child `done-ok` / `done-failed` / `done-abandoned`
- [x] 5.4 Support retry-by-reference: fresh child journal whose brief references the frozen failed journal
- [x] 5.5 Support failure propagation with a bounded retry budget (resolves Open Question: budget owner)
- [x] 5.6 Add cycle handling for `blocked-on` (detect-and-fail or constrain to descendants)

## 6. Entry point

- [x] 6.1 Implement triage: turn an inbound request into the first journal and its task-start entry (resolves Open Question: entry point)

## 7. Validation

- [x] 7.1 End-to-end test: triage → handoff chain → terminal, single journal
- [x] 7.2 End-to-end test: fan-out → blocked-on join → integrator consumes outcomes
- [x] 7.3 End-to-end test: crash mid-task → resume from trail → completion
- [x] 7.4 End-to-end test: child failure → retry-by-reference → success, and exhausted budget → escalation
- [x] 7.5 Concurrency test: many journals running under the orchestrator with no contended writes
