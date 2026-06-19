// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! End-to-end validation (§7).
//!
//! These tests drive the *real* orchestrator, store, and coordination
//! conventions through complete lifecycles against real journal files. A
//! scripted fake driver stands in for the agent runtime: each tick the
//! orchestrator routes journals, and the test then plays the routed agents by
//! appending the entries a real agent would write. This exercises every
//! coordination path — triage, handoff, fan-out, join, supervision, retry,
//! crash-recovery, and concurrency — without a subprocess runtime.

const std = @import("std");
const j = @import("journal.zig");
const store = @import("store.zig");
const orch = @import("orchestrator.zig");
const coord = @import("coordination.zig");

const testing = std.testing;

/// A permissive recording driver: every role is spawnable; spawns are recorded
/// for the current tick (cleared at the start of each `tick`).
const Driver = struct {
    alloc: std.mem.Allocator,
    alive: bool = true,
    spawns: std.ArrayList(Spawned) = .empty,

    const Spawned = struct { id: []u8, role: []u8, prompt: []u8 };

    fn deinit(self: *Driver) void {
        self.clearSpawns();
        self.spawns.deinit(self.alloc);
    }
    fn clearSpawns(self: *Driver) void {
        for (self.spawns.items) |s| {
            self.alloc.free(s.id);
            self.alloc.free(s.role);
            self.alloc.free(s.prompt);
        }
        self.spawns.clearRetainingCapacity();
    }
    pub fn resolve(self: *Driver, role: []const u8) bool {
        _ = self;
        _ = role;
        return true; // every role is spawnable in these tests
    }
    pub fn isAlive(self: *Driver, id: []const u8) bool {
        _ = id;
        return self.alive;
    }
    pub fn spawn(self: *Driver, id: []const u8, role: []const u8, prompt: []const u8) !void {
        try self.spawns.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, id),
            .role = try self.alloc.dupe(u8, role),
            .prompt = try self.alloc.dupe(u8, prompt),
        });
    }
    fn routed(self: *Driver, id: []const u8) bool {
        for (self.spawns.items) |s| if (std.mem.eql(u8, s.id, id)) return true;
        return false;
    }
};

const Harness = struct {
    tmp: testing.TmpDir,
    journals: store.Journals,
    driver: Driver,

    fn init() Harness {
        const tmp = testing.tmpDir(.{ .iterate = true });
        return .{
            .tmp = tmp,
            .journals = store.Journals.fromDir(testing.io, tmp.dir),
            .driver = .{ .alloc = testing.allocator },
        };
    }
    fn deinit(self: *Harness) void {
        self.driver.deinit();
        self.tmp.cleanup();
    }
    fn orchestrator(self: *Harness) orch.Orchestrator(Driver) {
        return .{ .alloc = testing.allocator, .journals = self.journals, .driver = &self.driver };
    }
    /// Run one tick; spawns recorded afterward reflect only this tick.
    fn tick(self: *Harness, o: *orch.Orchestrator(Driver)) !orch.Stats {
        self.driver.clearSpawns();
        return o.tick();
    }
    /// Act as the agent holding `id`'s baton, appending one entry.
    fn act(self: *Harness, id: []const u8, as: []const u8, addressee: j.Addressee, body: []const u8) !void {
        _ = try self.journals.append(testing.allocator, id, .{ .as = as, .addressee = addressee, .body = body });
    }
    fn outcomeStatus(self: *Harness, id: []const u8) !?j.Terminal {
        const o = (try self.journals.outcome(testing.allocator, id)) orelse return null;
        defer store.freeEntry(testing.allocator, o);
        return o.marker.addressee.terminal;
    }
};

test "§7.1 triage → handoff chain → terminal (single journal)" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;

    const id = try orch.triage(h.journals, a, "build the parser", "planner");
    defer a.free(id);
    var o = h.orchestrator();

    // Tick routes to the planner, who designs and hands off to the coder.
    _ = try h.tick(&o);
    try testing.expect(h.driver.routed(id));
    try h.act(id, "planner", .{ .handoff = "coder" }, "design: recursive descent");

    // Tick routes to the coder, who finishes and closes the journal.
    _ = try h.tick(&o);
    try testing.expect(h.driver.routed(id));
    try h.act(id, "coder", .{ .terminal = .done_ok }, "parser implemented and tested");

    // Closed: a further tick routes nothing.
    const stats = try h.tick(&o);
    try testing.expectEqual(@as(u32, 0), stats.routed);
    try testing.expectEqual(j.Terminal.done_ok, (try h.outcomeStatus(id)).?);
}

test "§7.2 fan-out → blocked-on join → integrator consumes outcomes" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;

    const id = try orch.triage(h.journals, a, "write a report", "boss");
    defer a.free(id);
    var o = h.orchestrator();

    // Boss runs: fans out to two researchers, then blocks on them.
    _ = try h.tick(&o);
    try h.act(id, "boss", .note, "spawn: @r1 gather sources\nspawn: @r2 gather data");
    const join_body = try std.fmt.allocPrint(a, "integrate\nblocked-on: {s}.1 {s}.2", .{ id, id });
    defer a.free(join_body);
    try h.act(id, "boss", .{ .handoff = "boss" }, join_body);

    const c1 = try std.fmt.allocPrint(a, "{s}.1", .{id});
    defer a.free(c1);
    const c2 = try std.fmt.allocPrint(a, "{s}.2", .{id});
    defer a.free(c2);

    // Tick creates the children; parent is blocked.
    var stats = try h.tick(&o);
    try testing.expect(try h.journals.exists(c1));
    try testing.expect(try h.journals.exists(c2));
    try testing.expect(!h.driver.routed(id));

    // Tick routes both children; each produces a result.
    _ = try h.tick(&o);
    try testing.expect(h.driver.routed(c1));
    try testing.expect(h.driver.routed(c2));
    try h.act(c1, "r1", .{ .terminal = .done_ok }, "sources: [A, B]");
    try h.act(c2, "r2", .{ .terminal = .done_ok }, "data: 42");

    // Both children closed → the boss becomes runnable again.
    stats = try h.tick(&o);
    try testing.expect(h.driver.routed(id));

    // The boss supervises: reads both outcomes and integrates them.
    const statuses = try coord.superviseChildren(h.journals, a, join_body);
    defer coord.freeChildStatuses(a, statuses);
    try testing.expectEqual(@as(usize, 2), statuses.len);
    try testing.expectEqual(j.Terminal.done_ok, statuses[0].status.?);
    try testing.expectEqual(j.Terminal.done_ok, statuses[1].status.?);
    try h.act(id, "boss", .{ .terminal = .done_ok }, "report assembled from sources and data");

    try testing.expectEqual(j.Terminal.done_ok, (try h.outcomeStatus(id)).?);
}

test "§7.3 crash mid-task → resume from trail → completion" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;

    const id = try orch.triage(h.journals, a, "migrate the database", "worker");
    defer a.free(id);
    var o = h.orchestrator();

    // Worker starts, writes checkpoint notes, then crashes (no terminal).
    _ = try h.tick(&o);
    try h.act(id, "worker", .note, "checkpoint: schema migrated");
    try h.act(id, "worker", .note, "checkpoint: 50% of rows copied");
    // …agent dies here, having written no handoff or terminal.

    // The live handoff is still @worker (notes don't reroute), so the next tick
    // re-spawns the worker — this is the resume.
    const stats = try h.tick(&o);
    try testing.expect(h.driver.routed(id));
    try testing.expectEqual(@as(u32, 0), stats.abandoned); // alive again, not abandoned

    // The resumed worker reads its own trail to see what was already done.
    const tr = try h.journals.trail(a, id);
    defer store.freeTrail(a, tr);
    var saw_checkpoint = false;
    for (tr) |e| {
        if (std.mem.indexOf(u8, e.body, "50% of rows copied") != null) saw_checkpoint = true;
    }
    try testing.expect(saw_checkpoint);

    // Knowing where it left off, it finishes the job.
    try h.act(id, "worker", .{ .terminal = .done_ok }, "migration complete");
    try testing.expectEqual(j.Terminal.done_ok, (try h.outcomeStatus(id)).?);
}

test "§7.4a child failure → retry-by-reference → success" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;
    const budget: u32 = 2;

    const id = try orch.triage(h.journals, a, "produce artifact", "boss");
    defer a.free(id);
    var o = h.orchestrator();
    const c1 = try std.fmt.allocPrint(a, "{s}.1", .{id});
    defer a.free(c1);
    const c2 = try std.fmt.allocPrint(a, "{s}.2", .{id});
    defer a.free(c2);

    // Boss spawns the first attempt and blocks on it.
    _ = try h.tick(&o);
    try h.act(id, "boss", .note, "spawn: @worker build attempt: 1");
    const join1 = try std.fmt.allocPrint(a, "await\nblocked-on: {s}", .{c1});
    defer a.free(join1);
    try h.act(id, "boss", .{ .handoff = "boss" }, join1);

    _ = try h.tick(&o); // creates c1
    _ = try h.tick(&o); // routes c1
    try h.act(c1, "worker", .{ .terminal = .done_failed }, "build broke");

    // Boss runs, supervises: c1 failed; attempt 1 is within budget → retry.
    _ = try h.tick(&o);
    try testing.expect(h.driver.routed(id));
    const c1_start = (try h.journals.show(a, c1, 1)).?;
    defer store.freeEntry(a, c1_start);
    const attempt = coord.parseAttempt(c1_start.body);
    try testing.expect(coord.withinBudget(attempt, budget));
    const retry_brief = try std.fmt.allocPrint(a, "spawn: @worker build retry-of: {s} attempt: 2", .{c1});
    defer a.free(retry_brief);
    try h.act(id, "boss", .note, retry_brief);
    const join2 = try std.fmt.allocPrint(a, "await retry\nblocked-on: {s}", .{c2});
    defer a.free(join2);
    try h.act(id, "boss", .{ .handoff = "boss" }, join2);

    _ = try h.tick(&o); // creates c2
    _ = try h.tick(&o); // routes c2
    // The retry references the frozen prior journal, which is unchanged.
    const c2_start = (try h.journals.show(a, c2, 1)).?;
    defer store.freeEntry(a, c2_start);
    try testing.expectEqualStrings(c1, coord.parseRetryOf(c2_start.body).?);
    try testing.expectEqual(j.Terminal.done_failed, (try h.outcomeStatus(c1)).?); // still frozen
    try h.act(c2, "worker", .{ .terminal = .done_ok }, "build succeeded");

    // Boss sees success and closes the parent ok.
    _ = try h.tick(&o);
    try h.act(id, "boss", .{ .terminal = .done_ok }, "artifact produced via retry");
    try testing.expectEqual(j.Terminal.done_ok, (try h.outcomeStatus(id)).?);
}

test "§7.4b exhausted retry budget → escalation" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;
    const budget: u32 = 2;

    const id = try orch.triage(h.journals, a, "produce artifact", "boss");
    defer a.free(id);
    var o = h.orchestrator();
    const c2 = try std.fmt.allocPrint(a, "{s}.2", .{id});
    defer a.free(c2);

    // First attempt fails, retried; the second (final) attempt also fails.
    _ = try h.tick(&o);
    try h.act(id, "boss", .note, "spawn: @worker build attempt: 1");
    try h.act(id, "boss", .note, "spawn: @worker build attempt: 2");
    const join = try std.fmt.allocPrint(a, "await\nblocked-on: {s}", .{c2});
    defer a.free(join);
    try h.act(id, "boss", .{ .handoff = "boss" }, join);

    _ = try h.tick(&o); // creates both children
    _ = try h.tick(&o); // routes them (only c2 gates the parent)
    const c1 = try std.fmt.allocPrint(a, "{s}.1", .{id});
    defer a.free(c1);
    try h.act(c1, "worker", .{ .terminal = .done_failed }, "fail 1");
    try h.act(c2, "worker", .{ .terminal = .done_failed }, "fail 2");

    // Boss runs: the failing attempt is number 2 — budget exhausted → escalate
    // by closing its own journal done-failed (propagation up the tree).
    _ = try h.tick(&o);
    const c2_start = (try h.journals.show(a, c2, 1)).?;
    defer store.freeEntry(a, c2_start);
    try testing.expect(!coord.withinBudget(coord.parseAttempt(c2_start.body), budget));
    try h.act(id, "boss", .{ .terminal = .done_failed }, "escalating: retry budget exhausted");

    try testing.expectEqual(j.Terminal.done_failed, (try h.outcomeStatus(id)).?);
}

test "§7.5 many concurrent journals run with no contended writes" {
    var h = Harness.init();
    defer h.deinit();
    const a = testing.allocator;
    const N = 8;

    var ids: [N][]u8 = undefined;
    for (0..N) |i| {
        const req = try std.fmt.allocPrint(a, "task {d}", .{i});
        defer a.free(req);
        ids[i] = try orch.triage(h.journals, a, req, "worker");
    }
    defer for (ids) |id| a.free(id);

    var o = h.orchestrator();
    // One tick routes all N independent journals.
    const stats = try h.tick(&o);
    try testing.expectEqual(@as(u32, N), stats.routed);

    // Interleave appends across all journals (round-robin) to simulate the
    // fleet progressing concurrently. Each journal has exactly one writer
    // (its own role) and its own file, so there is never a contended write —
    // every append simply succeeds.
    for (0..3) |_| {
        for (ids) |id| try h.act(id, "worker", .note, "progress");
    }
    for (ids) |id| try h.act(id, "worker", .{ .terminal = .done_ok }, "done");

    // All journals are present and independently closed ok.
    const listed = try h.journals.listJournals(a);
    defer store.freeIds(a, listed);
    try testing.expectEqual(@as(usize, N), listed.len);
    for (ids) |id| try testing.expectEqual(j.Terminal.done_ok, (try h.outcomeStatus(id)).?);

    // And the closed fleet routes nothing further.
    const stats2 = try h.tick(&o);
    try testing.expectEqual(@as(u32, 0), stats2.routed);
}
