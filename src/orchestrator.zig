// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The orchestrator (§4): a stateless fleet scheduler.
//!
//! It holds no coordination state of its own — every decision is recomputed
//! each tick by reading the journals. Its verbs are **create** (child journals
//! from spawn directives), **route** (a live handoff to the agent it addresses),
//! and **evaluate** (`blocked-on` runnability), plus one privileged **abandon**
//! (a `done-abandoned` terminal for a silent journal). New coordination
//! patterns are new *body conventions* parsed here, never new orchestrator code.
//!
//! Side effects (spinning up agents, agent liveness) are reached through a
//! duck-typed `Driver`, so the policy is testable with a fake. A `Driver` must
//! provide:
//!   - `fn resolve(self: *Driver, role: []const u8) bool`         — registry (§4.6)
//!   - `fn spawn(self: *Driver, id, role, prompt: []const u8) !void` — route (§4.2)
//!   - `fn isAlive(self: *Driver, id: []const u8) bool`           — liveness (§4.5)
//!
//! Time is NOT a driver concern: "now" comes from the store's `Clock`, the same
//! clock that stamps entry timestamps, so liveness compares two readings of one
//! source and never drifts.

const std = @import("std");
const j = @import("journal.zig");
const store = @import("store.zig");
const coord = @import("coordination.zig");

pub const Config = struct {
    /// A routed journal silent longer than this (and whose agent is not alive)
    /// is abandoned. Default 5 minutes.
    liveness_threshold_ms: i64 = 5 * std.time.ms_per_min,
};

/// What a tick did, for observability and tests.
pub const Stats = struct {
    routed: u32 = 0,
    created: u32 = 0,
    abandoned: u32 = 0,
    blocked: u32 = 0,
    unresolved: u32 = 0,
    /// Journals refused because a `blocked-on` dependency is not a descendant
    /// (would permit a cycle). See §5.6.
    illegal: u32 = 0,
};

/// Body conventions (`spawn:`, `blocked-on:`, …) live in `coordination.zig`,
/// so new coordination patterns are new conventions there, not new
/// orchestrator code.
const Runnability = enum { runnable, blocked, illegal };

// -- Triage: the entry point (§6) ------------------------------------------
//
// An inbound request becomes the first journal of a fresh root task. The
// orchestrator is the sole creator, so triage is its operation: it allocates
// the next root id and writes a task-start entry that hands the request off to
// the first agent — exactly the shape every other journal has, so the normal
// scan/route loop drives it from there with no special-casing.

/// The numeric part of a root task id (`t-NNNN`), or null if `id` is not a
/// root (wrong prefix, or it has a `.` segment meaning it's a child).
pub fn rootNumber(id: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, id, j.root_prefix)) return null;
    if (std.mem.indexOfScalar(u8, id, '.') != null) return null;
    return std.fmt.parseInt(u64, id[j.root_prefix.len..], 10) catch null;
}

/// Allocate the next root task id, one above the highest existing root.
/// Caller owns the returned string.
pub fn nextRootId(journals: store.Journals, alloc: std.mem.Allocator) ![]u8 {
    const ids = try journals.listJournals(alloc);
    defer store.freeIds(alloc, ids);
    var max: u64 = 0;
    for (ids) |id| {
        if (rootNumber(id)) |n| {
            if (n > max) max = n;
        }
    }
    return std.fmt.allocPrint(alloc, "{s}{d:0>4}", .{ j.root_prefix, max + 1 });
}

/// Turn an inbound `request` into a fresh root journal whose task-start entry
/// hands off to `role`. Returns the new task id (caller owns it).
pub fn triage(journals: store.Journals, alloc: std.mem.Allocator, request: []const u8, role: []const u8) ![]u8 {
    const id = try nextRootId(journals, alloc);
    errdefer alloc.free(id);
    _ = try journals.append(alloc, id, .{
        .addressee = .{ .handoff = role },
        .body = request,
        .privileged = true, // creation: the orchestrator is sole creator
    });
    return id;
}

// -- The orchestrator ------------------------------------------------------

pub fn Orchestrator(comptime Driver: type) type {
    return struct {
        const Self = @This();

        alloc: std.mem.Allocator,
        journals: store.Journals,
        driver: *Driver,
        config: Config = .{},

        /// One scheduling tick over the whole journal set.
        pub fn tick(self: *Self) !Stats {
            var stats: Stats = .{};
            const ids = try self.journals.listJournals(self.alloc);
            defer store.freeIds(self.alloc, ids);

            // Create children first so a parent's fan-out is visible to routing
            // on the *next* tick (statelessness: children are routed when seen).
            for (ids) |id| try self.processSpawns(id, &stats);
            for (ids) |id| try self.routeOne(id, &stats);
            return stats;
        }

        /// §4.4 Create any not-yet-created child journals from this journal's
        /// spawn directives. Idempotent: child ids are positional (`<id>.<k>`),
        /// so re-deriving them each tick and skipping existing ones is safe
        /// even though the orchestrator keeps no memory.
        fn processSpawns(self: *Self, id: []const u8, stats: *Stats) !void {
            const tr = try self.journals.trail(self.alloc, id);
            defer store.freeTrail(self.alloc, tr);

            var k: usize = 0;
            for (tr) |e| {
                var lines = std.mem.splitScalar(u8, e.body, '\n');
                while (lines.next()) |raw| {
                    const sp = coord.parseSpawnLine(raw) orelse continue;
                    k += 1;
                    var idbuf: [288]u8 = undefined;
                    const child = try std.fmt.bufPrint(&idbuf, "{s}.{d}", .{ id, k });
                    if (try self.journals.exists(child)) continue;
                    // The orchestrator is the sole creator: the child's
                    // task-start entry is a handoff to the requested role.
                    _ = try self.journals.append(self.alloc, child, .{
                        .addressee = .{ .handoff = sp.role },
                        .body = sp.brief,
                        .privileged = true,
                    });
                    stats.created += 1;
                }
            }
        }

        /// §4.1/§4.2/§4.3/§4.5 Decide and act on one journal's live handoff.
        fn routeOne(self: *Self, id: []const u8, stats: *Stats) !void {
            const head = (try self.journals.head(self.alloc, id)) orelse return;
            defer store.freeEntry(self.alloc, head);

            const role = switch (head.marker.addressee) {
                .handoff => |r| r,
                .terminal, .note => return, // closed, or nothing to route
            };

            // §4.3/§5.6 Runnability: every blocked-on dependency must be a
            // closed descendant. A non-descendant dependency could form a
            // cycle and is refused outright rather than routed.
            switch (try self.evalRunnable(id, head.body)) {
                .runnable => {},
                .blocked => {
                    stats.blocked += 1;
                    return;
                },
                .illegal => {
                    stats.illegal += 1;
                    return;
                },
            }

            // §4.5 Abandonment: a stale, dead routed journal is closed once.
            if (try self.shouldAbandon(id)) {
                _ = try self.journals.append(self.alloc, id, .{
                    .addressee = .{ .terminal = .done_abandoned },
                    .body = "done-abandoned: no progress past liveness threshold and agent not alive",
                    .privileged = true,
                });
                stats.abandoned += 1;
                return;
            }

            // §4.6/§4.2 Resolve the role and spin up the agent with the handoff.
            if (!self.driver.resolve(role)) {
                stats.unresolved += 1;
                return;
            }
            try self.driver.spawn(id, role, head.body);
            stats.routed += 1;
        }

        /// Evaluate a live handoff's `blocked-on` dependencies. Reads
        /// dependency outcomes only — never writes (§4.3). A dependency that
        /// is not a strict descendant of `journal_id` is `illegal`: the spawn
        /// tree is acyclic, so constraining `blocked-on` to descendants keeps
        /// the whole dependency graph acyclic by construction (§5.6).
        fn evalRunnable(self: *Self, journal_id: []const u8, body: []const u8) !Runnability {
            if (coord.blockedOnDeps(body)) |deps_const| {
                var deps = deps_const;
                while (deps.next()) |dep| {
                    // A self-dependency or any non-descendant could cycle.
                    if (std.mem.eql(u8, dep, journal_id) or !j.isDescendant(journal_id, dep)) {
                        return .illegal;
                    }
                    if (try self.journals.outcome(self.alloc, dep)) |o| {
                        store.freeEntry(self.alloc, o);
                    } else {
                        return .blocked; // dependency still open
                    }
                }
            }
            return .runnable;
        }

        fn shouldAbandon(self: *Self, id: []const u8) !bool {
            const ti = (try self.journals.tailInfo(id)) orelse return false;
            if (ti.closed) return false;
            // "now" and the entry timestamp come from the same store clock.
            if (self.journals.clock.nowMs() - ti.timestamp_ms < self.config.liveness_threshold_ms) return false;
            return !self.driver.isAlive(id);
        }
    };
}

// -- Tests -----------------------------------------------------------------

const testing = std.testing;

/// Records the orchestrator's side effects so tests can assert on them.
const FakeDriver = struct {
    alloc: std.mem.Allocator,
    known: []const []const u8 = &.{},
    alive: bool = true,
    spawns: std.ArrayList(Spawned) = .empty,

    const Spawned = struct { id: []u8, role: []u8, prompt: []u8 };

    fn deinit(self: *FakeDriver) void {
        for (self.spawns.items) |s| {
            self.alloc.free(s.id);
            self.alloc.free(s.role);
            self.alloc.free(s.prompt);
        }
        self.spawns.deinit(self.alloc);
    }

    fn resolve(self: *FakeDriver, role: []const u8) bool {
        for (self.known) |r| if (std.mem.eql(u8, r, role)) return true;
        return false;
    }
    fn isAlive(self: *FakeDriver, id: []const u8) bool {
        _ = id;
        return self.alive;
    }
    fn spawn(self: *FakeDriver, id: []const u8, role: []const u8, prompt: []const u8) !void {
        try self.spawns.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, id),
            .role = try self.alloc.dupe(u8, role),
            .prompt = try self.alloc.dupe(u8, prompt),
        });
    }
    fn routedTo(self: *FakeDriver, id: []const u8) ?Spawned {
        for (self.spawns.items) |s| if (std.mem.eql(u8, s.id, id)) return s;
        return null;
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    journals: store.Journals,
    driver: FakeDriver,

    fn init() Fixture {
        const tmp = testing.tmpDir(.{ .iterate = true });
        return .{
            .tmp = tmp,
            .journals = store.Journals.fromDir(testing.io, tmp.dir),
            .driver = .{ .alloc = testing.allocator },
        };
    }
    fn deinit(self: *Fixture) void {
        self.driver.deinit();
        self.tmp.cleanup();
    }
    fn orch(self: *Fixture, config: Config) Orchestrator(FakeDriver) {
        return .{ .alloc = testing.allocator, .journals = self.journals, .driver = &self.driver, .config = config };
    }
};

test "routes a live handoff to its addressed, resolvable agent (§4.1/§4.2/§4.6)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"planner"};

    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "planner" }, .body = "kick off", .privileged = true });

    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.routed);
    const s = fx.driver.routedTo("t-0001").?;
    try testing.expectEqualStrings("planner", s.role);
    try testing.expectEqualStrings("kick off", s.prompt);
}

test "unresolvable role is not routed (§4.6)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{}; // registry knows nobody

    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "ghost" }, .body = "x", .privileged = true });

    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 0), stats.routed);
    try testing.expectEqual(@as(u32, 1), stats.unresolved);
}

test "closed journals are not routed" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"coder"};

    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "go", .privileged = true });
    _ = try fx.journals.append(a, "t-0001", .{ .as = "coder", .addressee = .{ .terminal = .done_ok }, .body = "done" });

    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 0), stats.routed);
}

test "blocked-on holds a journal until dependencies close (§4.3)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"integrator"};

    // Parent blocked on a child that is still open.
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "integrator" }, .body = "integrate\nblocked-on: t-0001.1", .privileged = true });
    _ = try fx.journals.append(a, "t-0001.1", .{ .addressee = .{ .handoff = "worker" }, .body = "do work", .privileged = true });

    var o = fx.orch(.{});
    var stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.blocked);
    try testing.expect(fx.driver.routedTo("t-0001") == null);

    // Close the dependency; now the parent becomes runnable.
    _ = try fx.journals.append(a, "t-0001.1", .{ .as = "worker", .addressee = .{ .terminal = .done_ok }, .body = "result" });
    stats = try o.tick();
    try testing.expect(fx.driver.routedTo("t-0001") != null);
}

test "spawn directives create child journals, idempotently (§4.4)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{ "planner", "researcher", "writer" };

    _ = try fx.journals.append(a, "t-0001", .{
        .addressee = .{ .handoff = "planner" },
        .body = "fan out\nspawn: @researcher find facts\nspawn: @writer draft it",
        .privileged = true,
    });

    var o = fx.orch(.{});
    var stats = try o.tick();
    try testing.expectEqual(@as(u32, 2), stats.created);
    try testing.expect(try fx.journals.exists("t-0001.1"));
    try testing.expect(try fx.journals.exists("t-0001.2"));

    // A second tick creates nothing new (idempotent).
    stats = try o.tick();
    try testing.expectEqual(@as(u32, 0), stats.created);

    // The children carry the directives' briefs as their task-start handoffs.
    const c1 = (try fx.journals.head(a, "t-0001.1")).?;
    defer store.freeEntry(a, c1);
    try testing.expectEqualStrings("researcher", c1.marker.addressee.handoff);
    try testing.expectEqualStrings("find facts", c1.body);
}

test "abandons a silent, dead routed journal exactly once (§4.5)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"coder"};

    var now_ms: i64 = 1_000_000;
    fx.journals.clock = .{ .manual = &now_ms };
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "go", .privileged = true });

    // Agent is dead and the shared store clock has advanced past the liveness
    // threshold since the (clock-stamped) entry.
    fx.driver.alive = false;
    now_ms += 5 * std.time.ms_per_min + 1;

    var o = fx.orch(.{ .liveness_threshold_ms = 5 * std.time.ms_per_min });
    var stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.abandoned);

    const oc = (try fx.journals.outcome(a, "t-0001")).?;
    defer store.freeEntry(a, oc);
    try testing.expectEqual(j.Terminal.done_abandoned, oc.marker.addressee.terminal);

    // Already closed → a second tick neither abandons nor routes it again.
    stats = try o.tick();
    try testing.expectEqual(@as(u32, 0), stats.abandoned);
    try testing.expectEqual(@as(u32, 0), stats.routed);
}

test "fan-out: a parent spawns independent children that proceed on their own (§5.1)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{ "boss", "researcher", "writer", "checker" };

    // The boss fans out, then blocks itself on the children so only the
    // children are routed (the realistic shape of a fan-out/join).
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "boss" }, .body = "fan out", .privileged = true });
    _ = try fx.journals.append(a, "t-0001", .{ .as = "boss", .addressee = .note, .body = "spawn: @researcher find facts\nspawn: @writer draft\nspawn: @checker verify" });
    _ = try fx.journals.append(a, "t-0001", .{ .as = "boss", .addressee = .{ .handoff = "boss" }, .body = "regroup\nblocked-on: t-0001.1 t-0001.2 t-0001.3" });

    var o = fx.orch(.{});
    _ = try o.tick(); // creates the three children; parent is blocked
    try testing.expect(try fx.journals.exists("t-0001.1"));
    try testing.expect(try fx.journals.exists("t-0001.2"));
    try testing.expect(try fx.journals.exists("t-0001.3"));

    // Next tick routes each child independently to its own role (parent still blocked).
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 3), stats.routed);
    try testing.expectEqualStrings("researcher", fx.driver.routedTo("t-0001.1").?.role);
    try testing.expectEqualStrings("writer", fx.driver.routedTo("t-0001.2").?.role);
    try testing.expectEqualStrings("checker", fx.driver.routedTo("t-0001.3").?.role);
}

test "join: a parent waits for ALL blocked-on children before running (§5.2)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"integrator"};

    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "integrator" }, .body = "join\nblocked-on: t-0001.1 t-0001.2", .privileged = true });
    _ = try fx.journals.append(a, "t-0001.1", .{ .addressee = .{ .handoff = "w" }, .body = "x", .privileged = true });
    _ = try fx.journals.append(a, "t-0001.2", .{ .addressee = .{ .handoff = "w" }, .body = "y", .privileged = true });

    var o = fx.orch(.{});
    // Close only the first child — parent stays blocked.
    _ = try fx.journals.append(a, "t-0001.1", .{ .as = "w", .addressee = .{ .terminal = .done_ok }, .body = "a" });
    var stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.blocked);
    try testing.expect(fx.driver.routedTo("t-0001") == null);

    // Close the second — now both are done and the parent runs.
    _ = try fx.journals.append(a, "t-0001.2", .{ .as = "w", .addressee = .{ .terminal = .done_failed }, .body = "b" });
    stats = try o.tick();
    try testing.expect(fx.driver.routedTo("t-0001") != null);
}

test "cycle handling: a non-descendant blocked-on is refused, not routed (§5.6)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{ "a", "b" };

    // t-0002 illegally declares a dependency on a non-descendant (t-0001).
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "a" }, .body = "work", .privileged = true });
    _ = try fx.journals.append(a, "t-0002", .{ .addressee = .{ .handoff = "b" }, .body = "go\nblocked-on: t-0001", .privileged = true });

    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.illegal);
    try testing.expect(fx.driver.routedTo("t-0002") == null);
    // t-0001 (a legitimate, dependency-free journal) still routes fine.
    try testing.expect(fx.driver.routedTo("t-0001") != null);
}

test "a self blocked-on is illegal (§5.6)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"a"};
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "a" }, .body = "go\nblocked-on: t-0001", .privileged = true });
    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 1), stats.illegal);
}

test "rootNumber parses roots and rejects children" {
    try testing.expectEqual(@as(u64, 1), rootNumber("t-0001").?);
    try testing.expectEqual(@as(u64, 42), rootNumber("t-42").?);
    try testing.expect(rootNumber("t-0001.2") == null); // child, not root
    try testing.expect(rootNumber("nope") == null);
}

test "triage creates sequential root journals with a task-start handoff (§6.1)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;

    const id1 = try triage(fx.journals, a, "build the thing", "triager");
    defer a.free(id1);
    try testing.expectEqualStrings("t-0001", id1);

    // The task-start entry is a handoff to the first agent, carrying the request.
    const h = (try fx.journals.head(a, "t-0001")).?;
    defer store.freeEntry(a, h);
    try testing.expectEqualStrings("triager", h.marker.addressee.handoff);
    try testing.expectEqualStrings("build the thing", h.body);
    try testing.expectEqual(@as(u64, 1), h.marker.number); // it IS the task start

    const id2 = try triage(fx.journals, a, "another request", "triager");
    defer a.free(id2);
    try testing.expectEqualStrings("t-0002", id2);

    // A freshly triaged journal is immediately routable by the normal loop.
    fx.driver.known = &.{"triager"};
    var o = fx.orch(.{});
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 2), stats.routed);
}

test "a live, progressing journal is not abandoned" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"coder"};

    var now_ms: i64 = 1_000_000;
    fx.journals.clock = .{ .manual = &now_ms };
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "go", .privileged = true });
    fx.driver.alive = true; // still working
    now_ms += 1; // well within the threshold

    var o = fx.orch(.{ .liveness_threshold_ms = 5 * std.time.ms_per_min });
    const stats = try o.tick();
    try testing.expectEqual(@as(u32, 0), stats.abandoned);
    try testing.expectEqual(@as(u32, 1), stats.routed);
}

test "liveness shares the store clock with entry timestamps; boundary is exact" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    fx.driver.known = &.{"coder"};
    fx.driver.alive = false;

    var now_ms: i64 = 5_000_000;
    fx.journals.clock = .{ .manual = &now_ms };
    // The entry is stamped from the SAME clock the orchestrator reads below.
    _ = try fx.journals.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "go", .privileged = true });

    var o = fx.orch(.{ .liveness_threshold_ms = 1000 });

    // One ms short of the threshold: not abandoned (deterministic, exact).
    now_ms = 5_000_000 + 999;
    try testing.expectEqual(@as(u32, 0), (try o.tick()).abandoned);

    // Exactly at the threshold (elapsed == threshold): abandoned.
    now_ms = 5_000_000 + 1000;
    try testing.expectEqual(@as(u32, 1), (try o.tick()).abandoned);
}
