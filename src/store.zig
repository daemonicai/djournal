// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! File-backed journal store (§3).
//!
//! Turns the pure format core in `journal.zig` into append-only files on disk
//! and serves the marker-indexed retrieval verbs. Every read locates the tail
//! by reading the file's final line (an end marker echoing its begin offset),
//! then hops the `PREV` chain backward — so `head` / `outcome` / recent `show`
//! cost on the order of the slice, not the whole journal.

const std = @import("std");
const j = @import("journal.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Allocator = std.mem.Allocator;

/// The single source of truth for "now", in Unix milliseconds. Owned by the
/// store so that entry timestamps and the orchestrator's liveness comparison
/// read the same clock and can never drift apart. Production uses `real`;
/// tests inject `fixed` (a frozen instant) or `manual` (advanceable).
pub const Clock = union(enum) {
    real: Io,
    fixed: i64,
    manual: *i64,

    pub fn nowMs(self: Clock) i64 {
        return switch (self) {
            .real => |io| @intCast(@divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms)),
            .fixed => |v| v,
            .manual => |p| p.*,
        };
    }
};

/// A retrieved entry: its parsed marker plus the body bytes. Both `body` and
/// `line` are caller-owned; `marker`'s slices (e.g. a handoff role) point into
/// `line`, so the two must be freed together (`freeEntry` / `freeTrail`).
pub const Entry = struct {
    marker: j.Marker,
    body: []u8,
    line: []u8,
};

/// Upper bound on a begin-marker line; comfortably above tag + numbers + role.
const max_line = 512;

/// Options for an append.
pub const AppendOpts = struct {
    /// The role of the appending agent, used to enforce the single-writer
    /// (baton-holder) rule. Ignored when `privileged` is set.
    as: ?[]const u8 = null,
    /// The new entry's addressee (note / handoff / terminal).
    addressee: j.Addressee,
    /// The new entry's body bytes.
    body: []const u8,
    /// Bypass the baton-holder check. Reserved for the orchestrator's single
    /// privileged write (`done-abandoned`, §4) and for journal creation.
    privileged: bool = false,
};

pub const AppendError = error{ NotBatonHolder } || j.AppendError;
pub const CorruptError = error{CorruptJournal};

/// A handle onto the directory holding the journal set.
pub const Journals = struct {
    io: Io,
    dir: Dir,
    owns_dir: bool,
    /// The clock that stamps appended entries and that the orchestrator reads
    /// for liveness. Defaults to the real wall clock; tests override it.
    clock: Clock,
    /// Optional instrumentation: if set, every positional read bumps it. Used
    /// by tests to prove retrieval cost is bounded by slice size, not journal
    /// size. Production callers leave it null.
    read_count: ?*u64 = null,

    /// All positional reads funnel through here so they can be counted.
    fn pread(self: Journals, file: File, buf: []u8, off: u64) !usize {
        if (self.read_count) |c| c.* += 1;
        return file.readPositionalAll(self.io, buf, off);
    }

    /// Use an already-open directory (e.g. a test's tmp dir). Does not close it.
    pub fn fromDir(io: Io, dir: Dir) Journals {
        return .{ .io = io, .dir = dir, .owns_dir = false, .clock = .{ .real = io } };
    }

    /// Open (creating if needed) the journal directory at `dir_path`. Opened
    /// with iteration so the orchestrator can scan the journal set.
    pub fn open(io: Io, dir_path: []const u8) !Journals {
        try Dir.cwd().createDirPath(io, dir_path);
        const dir = try Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        return .{ .io = io, .dir = dir, .owns_dir = true, .clock = .{ .real = io } };
    }

    pub fn close(self: *Journals) void {
        if (self.owns_dir) self.dir.close(self.io);
        self.* = undefined;
    }

    fn nameInto(buf: []u8, id: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}{s}", .{ id, j.file_ext });
    }

    fn openRead(self: Journals, id: []const u8) !?File {
        var buf: [256]u8 = undefined;
        const name = try nameInto(&buf, id);
        return self.dir.openFile(self.io, name, .{}) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    // -- low-level marker/body reads ---------------------------------------

    const Located = struct { marker: j.Marker, body_start: u64 };

    /// Read and parse the begin marker at byte offset `at` into `line_buf`.
    /// The returned marker's slices point into `line_buf`, so the caller must
    /// keep it alive as long as the marker is used.
    fn readMarkerInto(self: Journals, file: File, at: u64, line_buf: []u8) !Located {
        const n = try self.pread(file, line_buf, at);
        const nl = std.mem.indexOfScalar(u8, line_buf[0..n], '\n') orelse return error.CorruptJournal;
        const marker = try j.Marker.parseBegin(line_buf[0..nl]);
        return .{ .marker = marker, .body_start = at + nl + 1 };
    }

    fn readBody(self: Journals, alloc: Allocator, file: File, body_start: u64, body_len: u64) ![]u8 {
        const body = try alloc.alloc(u8, @intCast(body_len));
        errdefer alloc.free(body);
        const n = try self.pread(file, body, body_start);
        if (n != body.len) return error.CorruptJournal;
        return body;
    }

    /// Read a full entry whose marker line and body are owned by `alloc`, so
    /// the returned `Entry` (and any role slice in its marker) outlives any
    /// transient read buffer. Free with `freeEntry`.
    fn readEntryAt(self: Journals, alloc: Allocator, file: File, at: u64) !Entry {
        var tmp: [max_line]u8 = undefined;
        const n = try self.pread(file, &tmp, at);
        const nl = std.mem.indexOfScalar(u8, tmp[0..n], '\n') orelse return error.CorruptJournal;
        const line = try alloc.dupe(u8, tmp[0..nl]);
        errdefer alloc.free(line);
        const marker = try j.Marker.parseBegin(line);
        const body = try self.readBody(alloc, file, at + nl + 1, marker.body_len);
        return .{ .marker = marker, .body = body, .line = line };
    }

    /// The byte offset of the last entry's begin marker, read from the file's
    /// final line (its end marker). Null if the file is empty.
    fn lastAt(self: Journals, file: File, len: u64) !?u64 {
        if (len == 0) return null;
        const want: u64 = @min(len, 256);
        var buf: [256]u8 = undefined;
        const n = try self.pread(file, buf[0..@intCast(want)], len - want);
        var slice = buf[0..n];
        if (slice.len > 0 and slice[slice.len - 1] == '\n') slice = slice[0 .. slice.len - 1];
        const line = if (std.mem.lastIndexOfScalar(u8, slice, '\n')) |i| slice[i + 1 ..] else slice;
        const end = j.EndMarker.parse(line) catch return error.CorruptJournal;
        return end.at;
    }

    fn lastMarker(self: Journals, file: File, len: u64, line_buf: []u8) !?j.Marker {
        const at = (try self.lastAt(file, len)) orelse return null;
        return (try self.readMarkerInto(file, at, line_buf)).marker;
    }

    /// Hop the PREV chain back from `from` to the most recent handoff entry,
    /// reusing `line_buf`. The returned marker's role points into `line_buf`.
    fn latestHandoff(self: Journals, file: File, from: j.Marker, line_buf: []u8) !?j.Marker {
        var cur = from;
        while (true) {
            if (cur.addressee == .handoff) return cur;
            const prev = cur.prev orelse return null;
            cur = (try self.readMarkerInto(file, prev, line_buf)).marker;
        }
    }

    // -- public verbs ------------------------------------------------------

    /// Atomically allocate the next number and append a fully-framed entry.
    /// Holds an exclusive advisory lock for the read-allocate-write window so
    /// numbering can never collide even under concurrent invocation. Enforces
    /// the closed-journal and single-writer (baton-holder) rules. Returns the
    /// assigned entry number.
    pub fn append(self: Journals, alloc: Allocator, id: []const u8, opts: AppendOpts) !u64 {
        var buf: [256]u8 = undefined;
        const name = try nameInto(&buf, id);
        var file = try self.dir.createFile(self.io, name, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
        });
        defer file.close(self.io);

        const len = try file.length(self.io);
        var line: [max_line]u8 = undefined;
        const last = try self.lastMarker(file, len, &line);

        // Closed-journal / freeze-on-terminal rule.
        try j.ensureAppendable(j.stateAfter(if (last) |m| m.addressee else null));

        // Single-writer rule: only the live handoff's addressee may append.
        // Skipped for the privileged orchestrator write and for creation
        // (the empty-journal task-start entry). `line` stays alive below so the
        // holder role slice remains valid through the comparison.
        if (!opts.privileged and last != null) {
            const holder: ?[]const u8 = if (try self.latestHandoff(file, last.?, &line)) |m|
                m.addressee.handoff
            else
                null;
            if (holder == null) return error.NotBatonHolder;
            if (opts.as == null or !std.mem.eql(u8, holder.?, opts.as.?)) return error.NotBatonHolder;
        }

        const number = (if (last) |m| m.number else 0) + 1;
        const marker: j.Marker = .{
            .number = number,
            .at = len,
            .prev = if (last) |m| m.at else null,
            .start = j.task_start_number,
            .addressee = opts.addressee,
            .timestamp_ms = self.clock.nowMs(),
            .body_len = opts.body.len,
        };
        const bytes = try j.renderEntry(alloc, marker, opts.body);
        defer alloc.free(bytes);
        try file.writePositionalAll(self.io, bytes, len);
        try file.sync(self.io);
        return number;
    }

    /// The live handoff (latest unfulfilled handoff), or the terminal entry if
    /// the journal is closed. Null if there is neither (e.g. empty journal).
    pub fn head(self: Journals, alloc: Allocator, id: []const u8) !?Entry {
        var file = (try self.openRead(id)) orelse return null;
        defer file.close(self.io);
        const len = try file.length(self.io);
        var line: [max_line]u8 = undefined;
        const last = (try self.lastMarker(file, len, &line)) orelse return null;
        if (last.addressee == .terminal) return try self.readEntryAt(alloc, file, last.at);
        const lh = (try self.latestHandoff(file, last, &line)) orelse return null;
        return try self.readEntryAt(alloc, file, lh.at);
    }

    /// A single entry by number, or null if out of range.
    pub fn show(self: Journals, alloc: Allocator, id: []const u8, n: u64) !?Entry {
        var file = (try self.openRead(id)) orelse return null;
        defer file.close(self.io);
        const len = try file.length(self.io);
        var line: [max_line]u8 = undefined;
        var cur = (try self.lastMarker(file, len, &line)) orelse return null;
        if (n < j.task_start_number or n > cur.number) return null;
        while (cur.number != n) {
            const prev = cur.prev orelse return null;
            cur = (try self.readMarkerInto(file, prev, &line)).marker;
        }
        return try self.readEntryAt(alloc, file, cur.at);
    }

    /// The full trail, in entry order (task start → tail). Caller frees with
    /// `freeTrail`.
    pub fn trail(self: Journals, alloc: Allocator, id: []const u8) ![]Entry {
        var list: std.ArrayList(Entry) = .empty;
        errdefer {
            for (list.items) |e| freeEntry(alloc, e);
            list.deinit(alloc);
        }
        if (try self.openRead(id)) |file_const| {
            var file = file_const;
            defer file.close(self.io);
            const len = try file.length(self.io);
            var line: [max_line]u8 = undefined;
            if (try self.lastMarker(file, len, &line)) |first| {
                var cur = first;
                while (true) {
                    try list.append(alloc, try self.readEntryAt(alloc, file, cur.at));
                    const prev = cur.prev orelse break;
                    cur = (try self.readMarkerInto(file, prev, &line)).marker;
                }
            }
        }
        std.mem.reverse(Entry, list.items);
        return list.toOwnedSlice(alloc);
    }

    /// The outcome block (terminal entry) of a closed journal, else null.
    pub fn outcome(self: Journals, alloc: Allocator, id: []const u8) !?Entry {
        var file = (try self.openRead(id)) orelse return null;
        defer file.close(self.io);
        const len = try file.length(self.io);
        var line: [max_line]u8 = undefined;
        const last = (try self.lastMarker(file, len, &line)) orelse return null;
        if (last.addressee != .terminal) return null;
        return try self.readEntryAt(alloc, file, last.at);
    }

    /// List the ids of every journal in the set (the orchestrator's scan).
    /// Caller frees with `freeIds`. Requires an iterable directory handle.
    pub fn listJournals(self: Journals, alloc: Allocator) ![][]u8 {
        var it = self.dir.iterate();
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |s| alloc.free(s);
            list.deinit(alloc);
        }
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, j.file_ext)) continue;
            const id = entry.name[0 .. entry.name.len - j.file_ext.len];
            try list.append(alloc, try alloc.dupe(u8, id));
        }
        return list.toOwnedSlice(alloc);
    }

    /// Whether a journal with this id exists.
    pub fn exists(self: Journals, id: []const u8) !bool {
        var buf: [256]u8 = undefined;
        const name = try nameInto(&buf, id);
        self.dir.access(self.io, name, .{}) catch |e| switch (e) {
            error.FileNotFound => return false,
            else => return e,
        };
        return true;
    }

    /// Cheap summary of the last entry: its number, timestamp, and whether it
    /// closed the journal. Null if the journal is missing or empty.
    pub fn tailInfo(self: Journals, id: []const u8) !?TailInfo {
        var file = (try self.openRead(id)) orelse return null;
        defer file.close(self.io);
        const len = try file.length(self.io);
        var line: [max_line]u8 = undefined;
        const m = (try self.lastMarker(file, len, &line)) orelse return null;
        return .{
            .number = m.number,
            .timestamp_ms = m.timestamp_ms,
            .closed = m.addressee == .terminal,
        };
    }
};

/// A cheap summary of a journal's last entry, for liveness/closed checks.
pub const TailInfo = struct {
    number: u64,
    timestamp_ms: i64,
    closed: bool,
};

pub fn freeIds(alloc: Allocator, ids: [][]u8) void {
    for (ids) |s| alloc.free(s);
    alloc.free(ids);
}

pub fn freeEntry(alloc: Allocator, e: Entry) void {
    alloc.free(e.body);
    alloc.free(e.line);
}

pub fn freeTrail(alloc: Allocator, entries: []Entry) void {
    for (entries) |e| freeEntry(alloc, e);
    alloc.free(entries);
}

// -- Tests -----------------------------------------------------------------

const testing = std.testing;

/// A test fixture: a tmp dir wired to a Journals store.
const Fixture = struct {
    tmp: testing.TmpDir,
    store: Journals,

    fn init() Fixture {
        const tmp = testing.tmpDir(.{ .iterate = true });
        return .{ .tmp = tmp, .store = Journals.fromDir(testing.io, tmp.dir) };
    }
    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }
};

test "append allocates sequential numbers and reports them" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    const n1 = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "planner" }, .body = "start", .privileged = true });
    const n2 = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .note, .body = "thinking" });
    const n3 = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .{ .handoff = "coder" }, .body = "over to you" });
    try testing.expectEqual(@as(u64, 1), n1);
    try testing.expectEqual(@as(u64, 2), n2);
    try testing.expectEqual(@as(u64, 3), n3);
}

test "head returns the latest handoff, ignoring later notes" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "planner" }, .body = "start", .privileged = true });
    _ = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .{ .handoff = "coder" }, .body = "do it" });
    _ = try s.append(a, "t-0001", .{ .as = "coder", .addressee = .note, .body = "progress note" });

    const h = (try s.head(a, "t-0001")).?;
    defer freeEntry(a, h);
    try testing.expectEqual(j.Kind.handoff, h.marker.addressee.kind());
    try testing.expectEqualStrings("coder", h.marker.addressee.handoff);
    try testing.expectEqualStrings("do it", h.body);
}

test "head returns the terminal once the journal is closed" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "start", .privileged = true });
    _ = try s.append(a, "t-0001", .{ .as = "coder", .addressee = .{ .terminal = .done_ok }, .body = "shipped" });

    const h = (try s.head(a, "t-0001")).?;
    defer freeEntry(a, h);
    try testing.expectEqual(j.Terminal.done_ok, h.marker.addressee.terminal);
}

test "closed journal refuses further appends" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "start", .privileged = true });
    _ = try s.append(a, "t-0001", .{ .as = "coder", .addressee = .{ .terminal = .done_failed }, .body = "nope" });
    try testing.expectError(error.JournalClosed, s.append(a, "t-0001", .{ .as = "coder", .addressee = .note, .body = "more" }));
}

test "single-writer: only the baton-holder may append" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "start", .privileged = true });
    // Wrong agent is refused…
    try testing.expectError(error.NotBatonHolder, s.append(a, "t-0001", .{ .as = "reviewer", .addressee = .note, .body = "sneaky" }));
    // …the baton-holder succeeds.
    _ = try s.append(a, "t-0001", .{ .as = "coder", .addressee = .note, .body = "ok" });
}

test "show retrieves any entry by number; out-of-range is null" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "planner" }, .body = "one", .privileged = true });
    _ = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .note, .body = "two" });
    _ = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .note, .body = "three" });

    const e2 = (try s.show(a, "t-0001", 2)).?;
    defer freeEntry(a, e2);
    try testing.expectEqualStrings("two", e2.body);
    try testing.expect((try s.show(a, "t-0001", 0)) == null);
    try testing.expect((try s.show(a, "t-0001", 99)) == null);
}

test "trail returns every entry in order back to the task start" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "planner" }, .body = "alpha", .privileged = true });
    _ = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .note, .body = "beta" });
    _ = try s.append(a, "t-0001", .{ .as = "planner", .addressee = .{ .terminal = .done_ok }, .body = "gamma" });

    const tr = try s.trail(a, "t-0001");
    defer freeTrail(a, tr);
    try testing.expectEqual(@as(usize, 3), tr.len);
    try testing.expectEqual(@as(u64, 1), tr[0].marker.number);
    try testing.expectEqualStrings("alpha", tr[0].body);
    try testing.expectEqualStrings("beta", tr[1].body);
    try testing.expectEqualStrings("gamma", tr[2].body);
    // Every entry backlinks to the task start.
    for (tr) |e| try testing.expectEqual(j.task_start_number, e.marker.start);
}

test "outcome returns the terminal only for a closed journal" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "start", .privileged = true });
    try testing.expect((try s.outcome(a, "t-0001")) == null); // still open
    _ = try s.append(a, "t-0001", .{ .as = "coder", .addressee = .{ .terminal = .done_ok }, .body = "result summary" });

    const o = (try s.outcome(a, "t-0001")).?;
    defer freeEntry(a, o);
    try testing.expectEqual(j.Terminal.done_ok, o.marker.addressee.terminal);
    try testing.expectEqualStrings("result summary", o.body);
}

test "listJournals / exists / tailInfo support the orchestrator scan" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    _ = try s.append(a, "t-0001", .{ .addressee = .{ .handoff = "coder" }, .body = "start", .privileged = true });
    _ = try s.append(a, "t-0002", .{ .addressee = .{ .handoff = "planner" }, .body = "start", .privileged = true });
    _ = try s.append(a, "t-0002", .{ .as = "planner", .addressee = .{ .terminal = .done_ok }, .body = "done" });

    const ids = try s.listJournals(a);
    defer freeIds(a, ids);
    try testing.expectEqual(@as(usize, 2), ids.len);

    try testing.expect(try s.exists("t-0001"));
    try testing.expect(!try s.exists("t-0404"));

    const ti1 = (try s.tailInfo("t-0001")).?;
    try testing.expect(!ti1.closed);
    const ti2 = (try s.tailInfo("t-0002")).?;
    try testing.expect(ti2.closed);
    try testing.expect((try s.tailInfo("t-0404")) == null);
}

test "retrieval cost is bounded by slice size, not journal size (§3.5)" {
    var fx = Fixture.init();
    defer fx.deinit();
    const a = testing.allocator;

    // Build a journal of `n` entries whose live handoff sits exactly 2 notes
    // from the tail, with the rest of the bulk *before* it. `head`/`show` of a
    // near-tail slice should cost the same no matter how big `n` is.
    const Build = struct {
        fn run(s: Journals, alloc: Allocator, id: []const u8, bulk: usize) !void {
            _ = try s.append(alloc, id, .{ .addressee = .{ .handoff = "a" }, .body = "start", .privileged = true });
            var i: usize = 0;
            while (i < bulk) : (i += 1) {
                _ = try s.append(alloc, id, .{ .as = "a", .addressee = .note, .body = "bulk note" });
            }
            _ = try s.append(alloc, id, .{ .as = "a", .addressee = .{ .handoff = "b" }, .body = "live handoff" });
            _ = try s.append(alloc, id, .{ .as = "b", .addressee = .note, .body = "note 1" });
            _ = try s.append(alloc, id, .{ .as = "b", .addressee = .note, .body = "note 2" });
        }
    };

    var counter: u64 = 0;
    var s = fx.store;
    s.read_count = &counter;

    try Build.run(s, a, "small", 20);
    try Build.run(s, a, "large", 400);

    // head on the small journal
    counter = 0;
    {
        const h = (try s.head(a, "small")).?;
        defer freeEntry(a, h);
        try testing.expectEqualStrings("b", h.marker.addressee.handoff);
    }
    const small_reads = counter;

    // head on the 20x-larger journal — same number of reads.
    counter = 0;
    {
        const h = (try s.head(a, "large")).?;
        defer freeEntry(a, h);
        try testing.expectEqualStrings("b", h.marker.addressee.handoff);
    }
    const large_reads = counter;

    try testing.expectEqual(small_reads, large_reads);
}

test "missing journal: reads are null/empty, not errors" {
    var fx = Fixture.init();
    defer fx.deinit();
    const s = fx.store;
    const a = testing.allocator;

    try testing.expect((try s.head(a, "t-9999")) == null);
    try testing.expect((try s.show(a, "t-9999", 1)) == null);
    try testing.expect((try s.outcome(a, "t-9999")) == null);
    const tr = try s.trail(a, "t-9999");
    defer freeTrail(a, tr);
    try testing.expectEqual(@as(usize, 0), tr.len);
}
