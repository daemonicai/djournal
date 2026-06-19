## Why

Time in djournal currently comes from two independent sources. `store.append` stamps each entry's `TS` from the real wall clock (`std.Io.Timestamp.now(io, .real)`), while the orchestrator judges liveness and abandonment from a separate `driver.now()`. Because the two are unrelated, they can disagree: abandonment decisions compare a `driver.now()` against an entry timestamp written by a different clock, which is non-deterministic and awkward to test (the §4/§7 tests had to read an entry back and derive the fake `now` from its real-clock timestamp to make the comparison meaningful). There should be exactly one source of truth for time.

## What Changes

- Introduce a **`Clock` seam** owned by the journal store: a small value that yields the current time in milliseconds, with a real (wall-clock, via `io`) variant for production and an injectable variant for deterministic tests.
- `store.Journals` gains a `clock` field; **`append` stamps entry timestamps from it** instead of reading the wall clock directly.
- The **orchestrator reads liveness from the same clock** (the store's), so the abandonment comparison is always between two readings of one clock.
- **Remove `now()` from the `Driver` interface** entirely — the driver no longer carries a clock, eliminating the second time source. The driver keeps `resolve` / `spawn` / `isAlive`.
- Update the fakes and tests to drive time through the store's clock, making liveness/abandonment fully deterministic.

## Capabilities

### New Capabilities
<!-- None. -->

### Modified Capabilities
- `orchestration`: Liveness/abandonment is judged using the same clock source that stamps entry timestamps, and that clock is injectable so abandonment is deterministic and testable. The orchestrator no longer holds its own clock.

## Impact

- Affected code: `src/store.zig` (add `Clock`, `Journals.clock`, `append` uses it), `src/orchestrator.zig` (liveness uses the store clock; drop `now()` from `Driver`; update `FakeDriver`), `src/e2e.zig` (drop `now` from the driver; drive time via the store clock), and the affected liveness tests.
- No behavior change in production (the real variant is still the wall clock); the change is consistency + testability.
- Zig 0.16, no new external dependencies.
- Greenfield, foundational module just landed in `add-journal-coordination`; this hardens its one unsound seam.
