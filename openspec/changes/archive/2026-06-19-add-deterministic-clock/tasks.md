## 1. Clock seam in the store

- [x] 1.1 Add a `Clock` tagged union to `store.zig` (`real: Io`, `fixed: i64`, `manual: *i64`) with `nowMs() i64`
- [x] 1.2 Add a `clock: Clock` field to `Journals`; default it to `.{ .real = io }` in both `open` and `fromDir`
- [x] 1.3 Make `append` stamp `timestamp_ms` from `self.clock.nowMs()` instead of reading the wall clock directly

## 2. Unify the orchestrator on the store clock

- [x] 2.1 Change liveness (`shouldAbandon`) to read "now" from `self.journals.clock.nowMs()`
- [x] 2.2 Remove `now()` from the `Driver` interface contract (doc comment) and from `FakeDriver`

## 3. Update tests for deterministic time

- [x] 3.1 Update orchestrator liveness tests to drive time via the store's clock (manual/fixed) instead of deriving a fake `now` from a read-back timestamp
- [x] 3.2 Update the `e2e.zig` driver to drop `now`, driving any time-sensitive step through the store clock
- [x] 3.3 Add a test proving entry-timestamp and liveness use the same injected clock (deterministic abandonment at an exact boundary)

## 4. Verify

- [x] 4.1 `zig build test` and `zig build` green; no remaining `driver.now()` or direct wall-clock reads in `append`
