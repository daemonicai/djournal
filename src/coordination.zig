// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cross-journal coordination (§5).
//!
//! These are the *body conventions* and read-only helpers that express
//! fan-out, join, supervision, and retry — the intelligence the design keeps
//! in journal entries rather than in orchestrator code. The orchestrator
//! (§4) parses `spawn:` and `blocked-on:` to drive create/evaluate; the
//! supervising *agent* uses the rest (`superviseChildren`, `parseRetryOf`,
//! `parseAttempt`) to decide consume / retry / escalate.

const std = @import("std");
const j = @import("journal.zig");
const store = @import("store.zig");

// -- Spawn directives (§5.1 fan-out) ---------------------------------------

/// A spawn directive: `spawn: @<role> <brief...>`.
pub const Spawn = struct { role: []const u8, brief: []const u8 };

/// Parse a single line as a spawn directive, or null if it isn't one.
pub fn parseSpawnLine(raw: []const u8) ?Spawn {
    const line = std.mem.trim(u8, raw, " \t\r");
    if (!std.mem.startsWith(u8, line, "spawn:")) return null;
    const rest = std.mem.trim(u8, line["spawn:".len..], " \t\r");
    if (rest.len == 0 or rest[0] != '@') return null;
    if (std.mem.indexOfScalar(u8, rest, ' ')) |sp| {
        return .{ .role = rest[1..sp], .brief = std.mem.trim(u8, rest[sp + 1 ..], " \t\r") };
    }
    return .{ .role = rest[1..], .brief = "" };
}

// -- blocked-on dependencies (§5.2 join) -----------------------------------

/// If `body` declares `blocked-on:`, return a tokenizer over the dependency
/// ids; otherwise null (no dependencies → unblocked).
pub fn blockedOnDeps(body: []const u8) ?std.mem.TokenIterator(u8, .scalar) {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "blocked-on:")) {
            return std.mem.tokenizeScalar(u8, line["blocked-on:".len..], ' ');
        }
    }
    return null;
}

// -- Retry by reference (§5.4) and the retry budget (§5.5) -----------------
//
// A retry is a fresh spawn whose brief references the prior closed journal
// read-only (`retry-of: <id>`) and carries its attempt number (`attempt: <n>`,
// default 1). The budget is *parent-owned, per sub-task*: the supervising
// parent reads the failed child's `attempt:` and decides whether another
// attempt is within its own budget — the orchestrator holds no retry policy.

/// The whitespace token following `key`, anywhere in `body`, or null.
fn tokenAfter(body: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, body, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, key)) return it.next();
    }
    return null;
}

/// The journal id a retry brief references read-only (`retry-of: <id>`), or null.
pub fn parseRetryOf(body: []const u8) ?[]const u8 {
    return tokenAfter(body, "retry-of:");
}

/// The attempt number from a brief (`attempt: <n>`), defaulting to 1.
pub fn parseAttempt(body: []const u8) u32 {
    if (tokenAfter(body, "attempt:")) |t| return std.fmt.parseInt(u32, t, 10) catch 1;
    return 1;
}

/// Whether a further attempt is permitted under a parent's budget. The budget
/// is the maximum number of attempts (attempt 1 plus `budget - 1` retries).
pub fn withinBudget(attempt: u32, budget: u32) bool {
    return attempt < budget;
}

// -- Supervision (§5.3) ----------------------------------------------------

/// The terminal status of one blocked-on child (null = still open).
pub const ChildStatus = struct {
    id: []u8,
    status: ?j.Terminal,
};

/// For each child a parent is `blocked-on`, its terminal status (or open).
/// Reads child outcomes only — never writes. Caller frees with
/// `freeChildStatuses`.
pub fn superviseChildren(journals: store.Journals, alloc: std.mem.Allocator, parent_body: []const u8) ![]ChildStatus {
    var list: std.ArrayList(ChildStatus) = .empty;
    errdefer {
        for (list.items) |c| alloc.free(c.id);
        list.deinit(alloc);
    }
    if (blockedOnDeps(parent_body)) |deps_const| {
        var deps = deps_const;
        while (deps.next()) |dep| {
            const status: ?j.Terminal = if (try journals.outcome(alloc, dep)) |o| blk: {
                defer store.freeEntry(alloc, o);
                break :blk o.marker.addressee.terminal;
            } else null;
            try list.append(alloc, .{ .id = try alloc.dupe(u8, dep), .status = status });
        }
    }
    return list.toOwnedSlice(alloc);
}

pub fn freeChildStatuses(alloc: std.mem.Allocator, statuses: []ChildStatus) void {
    for (statuses) |c| alloc.free(c.id);
    alloc.free(statuses);
}

// -- Tests -----------------------------------------------------------------

const testing = std.testing;

test "parseSpawnLine reads role and brief" {
    const a = parseSpawnLine("spawn: @researcher gather sources").?;
    try testing.expectEqualStrings("researcher", a.role);
    try testing.expectEqualStrings("gather sources", a.brief);
    const b = parseSpawnLine("  spawn:@solo  ").?;
    try testing.expectEqualStrings("solo", b.role);
    try testing.expectEqualStrings("", b.brief);
    try testing.expect(parseSpawnLine("just a note") == null);
    try testing.expect(parseSpawnLine("spawn: no-sigil") == null);
}

test "blockedOnDeps tokenizes the dependency list" {
    try testing.expect(blockedOnDeps("plain body") == null);
    var it = blockedOnDeps("integrate results\nblocked-on: t-1.1 t-1.2 t-1.3").?;
    try testing.expectEqualStrings("t-1.1", it.next().?);
    try testing.expectEqualStrings("t-1.2", it.next().?);
    try testing.expectEqualStrings("t-1.3", it.next().?);
    try testing.expect(it.next() == null);
}

test "parseRetryOf / parseAttempt read the retry convention" {
    const brief = "redo the build retry-of: t-0001.1 attempt: 3";
    try testing.expectEqualStrings("t-0001.1", parseRetryOf(brief).?);
    try testing.expectEqual(@as(u32, 3), parseAttempt(brief));
    // Defaults when absent.
    try testing.expect(parseRetryOf("plain brief") == null);
    try testing.expectEqual(@as(u32, 1), parseAttempt("plain brief"));
}

test "withinBudget encodes the parent-owned retry budget" {
    // budget 2 = attempt 1 plus one retry.
    try testing.expect(withinBudget(1, 2)); // may retry after attempt 1
    try testing.expect(!withinBudget(2, 2)); // attempt 2 is the last; escalate
}

const Fixture = struct {
    tmp: testing.TmpDir,
    journals: store.Journals,

    fn init() Fixture {
        const tmp = testing.tmpDir(.{ .iterate = true });
        return .{ .tmp = tmp, .journals = store.Journals.fromDir(testing.io, tmp.dir) };
    }
    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }
};

test "superviseChildren classifies a mix of child outcomes (§5.3)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    const s = fx.journals;

    // Three children: one ok, one failed, one still open.
    _ = try s.append(a, "t-1.1", .{ .addressee = .{ .handoff = "w" }, .body = "a", .privileged = true });
    _ = try s.append(a, "t-1.1", .{ .as = "w", .addressee = .{ .terminal = .done_ok }, .body = "good" });
    _ = try s.append(a, "t-1.2", .{ .addressee = .{ .handoff = "w" }, .body = "b", .privileged = true });
    _ = try s.append(a, "t-1.2", .{ .as = "w", .addressee = .{ .terminal = .done_failed }, .body = "bad" });
    _ = try s.append(a, "t-1.3", .{ .addressee = .{ .handoff = "w" }, .body = "c", .privileged = true });

    const statuses = try superviseChildren(s, a, "regroup\nblocked-on: t-1.1 t-1.2 t-1.3");
    defer freeChildStatuses(a, statuses);
    try testing.expectEqual(@as(usize, 3), statuses.len);
    try testing.expectEqual(j.Terminal.done_ok, statuses[0].status.?);
    try testing.expectEqual(j.Terminal.done_failed, statuses[1].status.?);
    try testing.expect(statuses[2].status == null); // still open
}

test "retry-by-reference: fresh child references the frozen prior journal (§5.4)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;
    const s = fx.journals;

    // First attempt fails and is frozen.
    _ = try s.append(a, "t-1.1", .{ .addressee = .{ .handoff = "w" }, .body = "build attempt: 1", .privileged = true });
    _ = try s.append(a, "t-1.1", .{ .as = "w", .addressee = .{ .terminal = .done_failed }, .body = "compile error" });

    // The retry is a fresh journal whose brief references the prior one.
    _ = try s.append(a, "t-1.2", .{ .addressee = .{ .handoff = "w" }, .body = "build retry-of: t-1.1 attempt: 2", .privileged = true });

    const retry_head = (try s.head(a, "t-1.2")).?;
    defer store.freeEntry(a, retry_head);
    try testing.expectEqualStrings("t-1.1", parseRetryOf(retry_head.body).?);
    try testing.expectEqual(@as(u32, 2), parseAttempt(retry_head.body));

    // The prior journal is untouched — still closed done-failed.
    const prior = (try s.outcome(a, "t-1.1")).?;
    defer store.freeEntry(a, prior);
    try testing.expectEqual(j.Terminal.done_failed, prior.marker.addressee.terminal);
    try testing.expectError(error.JournalClosed, s.append(a, "t-1.1", .{ .as = "w", .addressee = .note, .body = "x" }));
}
