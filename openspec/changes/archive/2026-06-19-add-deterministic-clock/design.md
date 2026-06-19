## Context

The journal store (`store.zig`) and the orchestrator (`orchestrator.zig`) both need the current time: the store to stamp each appended entry's `TS`, the orchestrator to decide whether a silent journal has passed its liveness threshold. Today these are two unrelated sources — the store reads the real wall clock inside `append`; the orchestrator calls `driver.now()`. The abandonment logic compares one against the other, which only happens to work in production because both are real wall-clock-ish, and forced the tests into a read-back-the-timestamp workaround. This change gives the system one clock.

## Goals / Non-Goals

**Goals:**
- A single source of truth for time, shared by entry timestamping and liveness evaluation.
- Deterministic, easily-driven time in tests (advance it, freeze it) with no real-clock dependence.
- No production behavior change: the real variant remains the wall clock.

**Non-Goals:**
- A general time/scheduling abstraction (timers, durations, sleeping) — only "what is now, in ms".
- Changing the on-disk `TS` format or its meaning.
- Monotonic-clock concerns; liveness uses wall-clock ms as today.

## Decisions

### The store owns the clock
`store.Journals` gains a `clock: Clock` field. `append` stamps `timestamp_ms` from `self.clock.nowMs()`. The orchestrator reads liveness from `self.journals.clock.nowMs()` — the *same* clock instance — so abandonment compares two readings of one clock. *Why:* the store is where timestamps are written and where the journal handle already lives, so it is the natural home; the orchestrator already holds a `Journals`, so it gets the clock for free. *Alternative considered:* a free-floating clock passed separately to both — more wiring, easier to mismatch.

### `Clock` is a small tagged union
```zig
pub const Clock = union(enum) {
    real: std.Io,     // wall clock via io.Timestamp.now(.real)
    fixed: i64,       // a frozen ms value
    manual: *i64,     // tests advance time by writing through the pointer
    pub fn nowMs(self: Clock) i64 { ... }
};
```
*Why:* covers the three needs — production (`real`), a frozen instant (`fixed`), and an advanceable clock for multi-tick tests (`manual`) — with no allocation and no vtable. `nowMs` converts the real clock's nanoseconds to ms with `@divFloor`. *Alternative considered:* a `ptr`+`fn` vtable seam (more general, but heavier than needed and the real variant would have to heap/stack-store the `Io`).

### Remove `now()` from the `Driver`
The orchestrator's `Driver` interface loses `now()`; it keeps `resolve`, `spawn`, `isAlive`. *Why:* the driver was the second, redundant time source; removing it makes it impossible to reintroduce drift. The driver is about the agent runtime (spin up, liveness of a process), not about wall-clock time. *Alternative considered:* keep `driver.now()` and just make `append` injectable — rejected because two sources can still disagree, which is the whole problem.

### Construction defaults to the real clock
`Journals.open(io, dir)` and `Journals.fromDir(io, dir)` default `clock` to `.{ .real = io }`. Tests override the field (e.g. `journals.clock = .{ .manual = &now_ms }`) after construction. *Why:* production code stays unchanged at call sites; only tests opt into deterministic time.

## Risks / Trade-offs

- **`isAlive` vs liveness coupling** → liveness still needs both "enough time has elapsed" (clock) and "the agent is gone" (`driver.isAlive`). Keeping `isAlive` on the driver is correct — it is runtime state, not time. The clock change does not touch it.
- **`manual`/`fixed` misuse in production** → mitigated by defaulting to `real` at every constructor; the non-real variants only appear in test code.
- **i96 → i64 narrowing of the real clock** → unchanged from today's code (already narrowed in `append`); ms since epoch fits i64 for ~292 million years.

## Open Questions

<!-- None. The design is a direct, well-scoped refactor of an existing seam. -->
