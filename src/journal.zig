// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Journal format core.
//!
//! Pins the on-disk format constants, the task-id scheme (§1, see
//! docs/format.md), and the entry model + marker (de)serialization + lifecycle
//! rules (§2). Serialization here is pure: it renders bytes and parses bytes,
//! but never touches the filesystem. The CLI (§3) wires these to append-only
//! file I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;

// -- On-disk format constants (see docs/format.md) -------------------------

/// File extension for a journal file.
pub const file_ext = ".djl";

/// Default directory holding the journal set, overridable via $DJOURNAL_DIR.
pub const default_dir = "journals";

/// Environment variable that overrides the journal directory.
pub const dir_env = "DJOURNAL_DIR";

/// Marker format version. Bumped only on a breaking on-disk change.
pub const marker_version = 1;

/// Begin-marker tag. A begin marker is a single line:
///   `>>> djx 1 N=<n> AT=<off> PREV=<off|-> START=<n> TO=<addr> TS=<ms> LEN=<bytes>`
pub const marker_begin = ">>> djx";

/// End-marker tag. An end marker is a single line: `<<< djx N=<n>`
pub const marker_end = "<<< djx";

/// The entry number every task-start entry carries (and every entry backlinks
/// to via its `START` field).
pub const task_start_number: u64 = 1;

/// Upper bound on a handoff role's length, so a marker line stays small and
/// bounded. Roles longer than this are rejected at render time.
pub const max_role_len = 64;

// -- Entry kinds, derived from the addressee (§2.2) ------------------------

/// The kind of an entry, derived purely from its addressee.
pub const Kind = enum { note, handoff, terminal };

/// The three terminal sentinels that close a journal.
pub const Terminal = enum {
    done_ok,
    done_failed,
    done_abandoned,

    /// On-disk name, without the `!` sigil (e.g. `done-ok`).
    pub fn name(self: Terminal) []const u8 {
        return switch (self) {
            .done_ok => "done-ok",
            .done_failed => "done-failed",
            .done_abandoned => "done-abandoned",
        };
    }

    /// Parse an on-disk name (without the `!` sigil) back to a Terminal.
    pub fn fromName(s: []const u8) error{BadTerminal}!Terminal {
        if (std.mem.eql(u8, s, "done-ok")) return .done_ok;
        if (std.mem.eql(u8, s, "done-failed")) return .done_failed;
        if (std.mem.eql(u8, s, "done-abandoned")) return .done_abandoned;
        return error.BadTerminal;
    }
};

/// The addressee of an entry. This *is* the entry kind: a single primitive
/// distinguished only by who (or what sentinel) it is addressed to.
///   - `note`     → addressed to no one (history / progress / heartbeat)
///   - `handoff`  → addressed to an agent role (passes the baton)
///   - `terminal` → addressed to a `done-*` sentinel (closes the journal)
pub const Addressee = union(Kind) {
    note,
    handoff: []const u8,
    terminal: Terminal,

    /// The kind of this addressee.
    pub fn kind(self: Addressee) Kind {
        return self;
    }

    pub const ParseError = error{ BadAddressee, BadTerminal };

    /// Parse a `TO` token (`-`, `@role`, or `!done-*`). For a handoff, the
    /// returned role slice references `token`.
    pub fn parse(tok: []const u8) ParseError!Addressee {
        if (tok.len == 0) return error.BadAddressee;
        if (std.mem.eql(u8, tok, "-")) return .note;
        switch (tok[0]) {
            '@' => return .{ .handoff = tok[1..] },
            '!' => return .{ .terminal = try Terminal.fromName(tok[1..]) },
            else => return error.BadAddressee,
        }
    }

    /// Render this addressee's `TO` token into `buf`, returning the slice used.
    /// `buf` must be at least `max_role_len + 1` bytes for the handoff case.
    pub fn token(self: Addressee, buf: []u8) error{RoleTooLong}![]const u8 {
        switch (self) {
            .note => return "-",
            .terminal => |t| {
                const n = t.name();
                buf[0] = '!';
                @memcpy(buf[1 .. 1 + n.len], n);
                return buf[0 .. 1 + n.len];
            },
            .handoff => |role| {
                if (role.len == 0 or role.len > max_role_len or 1 + role.len > buf.len) return error.RoleTooLong;
                buf[0] = '@';
                @memcpy(buf[1 .. 1 + role.len], role);
                return buf[0 .. 1 + role.len];
            },
        }
    }
};

// -- The entry model (§2.1) and its marker (§2.3) --------------------------

/// A parsed begin marker: everything in an entry except its body bytes.
pub const Marker = struct {
    /// Sequential entry number, unique and monotonically increasing from 1.
    number: u64,
    /// Absolute byte offset of this begin marker (the `>>>` line's first byte).
    at: u64,
    /// `at` of the previous entry's begin marker, or null for the task start.
    prev: ?u64,
    /// Entry number of the task-start entry — the backlink target.
    start: u64,
    /// Addressee, which determines the entry kind.
    addressee: Addressee,
    /// Append timestamp, Unix milliseconds. Drives liveness/abandonment.
    timestamp_ms: i64,
    /// Body length in bytes — lets a reader seek past the body exactly.
    body_len: u64,

    pub const ParseError = error{ BadMarker, Overflow, InvalidCharacter } || Addressee.ParseError;

    /// Parse a begin-marker line (without its trailing newline).
    pub fn parseBegin(line: []const u8) ParseError!Marker {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        // Tag: `>>>` `djx` `<version>`
        const t0 = it.next() orelse return error.BadMarker;
        const t1 = it.next() orelse return error.BadMarker;
        if (!std.mem.eql(u8, t0, ">>>") or !std.mem.eql(u8, t1, "djx")) return error.BadMarker;
        const ver = it.next() orelse return error.BadMarker;
        const version = try std.fmt.parseInt(u32, ver, 10);
        if (version != marker_version) return error.BadMarker;

        var number: ?u64 = null;
        var at: ?u64 = null;
        var prev: ?u64 = null;
        var have_prev = false;
        var start: ?u64 = null;
        var addressee: ?Addressee = null;
        var ts: ?i64 = null;
        var body_len: ?u64 = null;

        while (it.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.BadMarker;
            const key = field[0..eq];
            const val = field[eq + 1 ..];
            if (std.mem.eql(u8, key, "N")) {
                number = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "AT")) {
                at = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "PREV")) {
                have_prev = true;
                prev = if (std.mem.eql(u8, val, "-")) null else try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "START")) {
                start = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "TO")) {
                addressee = try Addressee.parse(val);
            } else if (std.mem.eql(u8, key, "TS")) {
                ts = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "LEN")) {
                body_len = try std.fmt.parseInt(u64, val, 10);
            } else {
                return error.BadMarker; // unknown field — fail closed
            }
        }

        return .{
            .number = number orelse return error.BadMarker,
            .at = at orelse return error.BadMarker,
            .prev = if (have_prev) prev else return error.BadMarker,
            .start = start orelse return error.BadMarker,
            .addressee = addressee orelse return error.BadMarker,
            .timestamp_ms = ts orelse return error.BadMarker,
            .body_len = body_len orelse return error.BadMarker,
        };
    }
};

pub const RenderError = error{RoleTooLong} || Allocator.Error;

/// Render a complete entry — begin marker line, body, and end marker line —
/// as the exact bytes to append to a journal. `LEN` is taken from `body.len`;
/// `marker.body_len` is ignored. The caller is responsible for having computed
/// `marker.at` (= current file size), `marker.prev`, and `marker.number`.
pub fn renderEntry(alloc: Allocator, marker: Marker, body: []const u8) RenderError![]u8 {
    var to_buf: [max_role_len + 1]u8 = undefined;
    const to = try marker.addressee.token(&to_buf);

    var prev_buf: [20]u8 = undefined;
    const prev_s = if (marker.prev) |p|
        std.fmt.bufPrint(&prev_buf, "{d}", .{p}) catch unreachable
    else
        "-";

    // The end marker echoes `N` and `AT` so the file's final line is an
    // unambiguous, short pointer to the last entry's begin marker — the reader
    // finds the tail by reading just the last line (see store.zig).
    return std.fmt.allocPrint(
        alloc,
        "{s} {d} N={d} AT={d} PREV={s} START={d} TO={s} TS={d} LEN={d}\n{s}\n{s} N={d} AT={d}\n",
        .{
            marker_begin,    marker_version, marker.number, marker.at,
            prev_s,          marker.start,   to,            marker.timestamp_ms,
            body.len,        body,           marker_end,    marker.number,
            marker.at,
        },
    );
}

/// A parsed end marker: `<<< djx N=<n> AT=<at>`.
pub const EndMarker = struct {
    number: u64,
    at: u64,

    pub const ParseError = error{ BadMarker, Overflow, InvalidCharacter };

    pub fn parse(line: []const u8) ParseError!EndMarker {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const t0 = it.next() orelse return error.BadMarker;
        const t1 = it.next() orelse return error.BadMarker;
        if (!std.mem.eql(u8, t0, "<<<") or !std.mem.eql(u8, t1, "djx")) return error.BadMarker;
        var number: ?u64 = null;
        var at: ?u64 = null;
        while (it.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.BadMarker;
            const key = field[0..eq];
            const val = field[eq + 1 ..];
            if (std.mem.eql(u8, key, "N")) {
                number = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "AT")) {
                at = try std.fmt.parseInt(u64, val, 10);
            } else return error.BadMarker;
        }
        return .{
            .number = number orelse return error.BadMarker,
            .at = at orelse return error.BadMarker,
        };
    }
};

// -- Lifecycle and append-only enforcement (§2.4, §2.5) --------------------

/// A journal is `open` until a terminal entry closes it, after which it is
/// `closed`: frozen and immutable.
pub const State = enum { open, closed };

/// The state a journal is in given its last entry's addressee (or `open` if
/// the journal is empty).
pub fn stateAfter(last: ?Addressee) State {
    const a = last orelse return .open;
    return if (a == .terminal) .closed else .open;
}

pub const AppendError = error{JournalClosed};

/// Append-only / freeze-on-terminal guard: appending to a closed journal is
/// refused. There is deliberately no API to edit or delete an existing entry —
/// the format layer only ever *renders bytes to append*, never rewrites — so
/// existing entries are immutable by construction.
pub fn ensureAppendable(state: State) AppendError!void {
    if (state == .closed) return error.JournalClosed;
}

// -- Task-id scheme (see docs/format.md) -----------------------------------
//
// A task id encodes the spawn tree positionally: a root is `t-0001`, its
// children are `t-0001.1`, `t-0001.2`, a grandchild `t-0001.1.1`, and so on.
// Descendant-ness is therefore a string-prefix test, which §5.6 uses to keep
// `blocked-on` acyclic by construction.

/// Prefix every root task id carries.
pub const root_prefix = "t-";

/// Returns true if `descendant` is `ancestor` itself or lies beneath it in
/// the spawn tree (i.e. `ancestor` followed by a `.` segment).
pub fn isDescendant(ancestor: []const u8, descendant: []const u8) bool {
    if (std.mem.eql(u8, ancestor, descendant)) return true;
    if (!std.mem.startsWith(u8, descendant, ancestor)) return false;
    return descendant.len > ancestor.len and descendant[ancestor.len] == '.';
}

/// The parent id of `id`, or null if `id` is a root task.
pub fn parentId(id: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, id, '.') orelse return null;
    return id[0..dot];
}

// -- Tests -----------------------------------------------------------------

test "isDescendant follows the dotted id scheme" {
    try std.testing.expect(isDescendant("t-0001", "t-0001"));
    try std.testing.expect(isDescendant("t-0001", "t-0001.2"));
    try std.testing.expect(isDescendant("t-0001", "t-0001.2.5"));
    try std.testing.expect(!isDescendant("t-0001", "t-0002"));
    // Prefix without a dot boundary is not descent.
    try std.testing.expect(!isDescendant("t-0001", "t-00011"));
}

test "parentId walks one level up the spawn tree" {
    try std.testing.expectEqualStrings("t-0001", parentId("t-0001.2").?);
    try std.testing.expectEqualStrings("t-0001.2", parentId("t-0001.2.5").?);
    try std.testing.expect(parentId("t-0001") == null);
}

test "addressee parse classifies the three kinds" {
    try std.testing.expectEqual(Kind.note, (try Addressee.parse("-")).kind());
    const h = try Addressee.parse("@reviewer");
    try std.testing.expectEqual(Kind.handoff, h.kind());
    try std.testing.expectEqualStrings("reviewer", h.handoff);
    const t = try Addressee.parse("!done-failed");
    try std.testing.expectEqual(Kind.terminal, t.kind());
    try std.testing.expectEqual(Terminal.done_failed, t.terminal);
    try std.testing.expectError(error.BadAddressee, Addressee.parse("reviewer"));
    try std.testing.expectError(error.BadTerminal, Addressee.parse("!done-maybe"));
}

test "addressee token round-trips" {
    var buf: [max_role_len + 1]u8 = undefined;
    const cases = [_]Addressee{
        .note,
        .{ .handoff = "integrator" },
        .{ .terminal = .done_ok },
        .{ .terminal = .done_abandoned },
    };
    for (cases) |a| {
        const tok = try a.token(&buf);
        const back = try Addressee.parse(tok);
        try std.testing.expectEqual(a.kind(), back.kind());
    }
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.RoleTooLong, (Addressee{ .handoff = "way-too-long-role" }).token(&small));
}

test "renderEntry produces a parseable begin marker and exact body span" {
    const alloc = std.testing.allocator;
    const body = "did the thing\nblocked-on: t-0001.1";
    const m: Marker = .{
        .number = 3,
        .at = 128,
        .prev = 64,
        .start = task_start_number,
        .addressee = .{ .handoff = "reviewer" },
        .timestamp_ms = 1_700_000_000_000,
        .body_len = 0, // ignored by renderEntry; LEN comes from body.len
    };
    const bytes = try renderEntry(alloc, m, body);
    defer alloc.free(bytes);

    const nl = std.mem.indexOfScalar(u8, bytes, '\n').?;
    const parsed = try Marker.parseBegin(bytes[0..nl]);
    try std.testing.expectEqual(@as(u64, 3), parsed.number);
    try std.testing.expectEqual(@as(u64, 128), parsed.at);
    try std.testing.expectEqual(@as(?u64, 64), parsed.prev);
    try std.testing.expectEqual(task_start_number, parsed.start);
    try std.testing.expectEqual(Kind.handoff, parsed.addressee.kind());
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), parsed.timestamp_ms);
    try std.testing.expectEqual(body.len, parsed.body_len);

    // The body occupies exactly LEN bytes immediately after the begin line.
    const body_start = nl + 1;
    try std.testing.expectEqualStrings(body, bytes[body_start .. body_start + parsed.body_len]);
    // …followed by a separator newline and the end marker line (echoing AT).
    const expected_tail = "\n<<< djx N=3 AT=128\n";
    try std.testing.expectEqualStrings(expected_tail, bytes[body_start + parsed.body_len ..]);

    // The end marker parses back to the same number and offset.
    const end_line = bytes[body_start + parsed.body_len + 1 .. bytes.len - 1];
    const end = try EndMarker.parse(end_line);
    try std.testing.expectEqual(@as(u64, 3), end.number);
    try std.testing.expectEqual(@as(u64, 128), end.at);
}

test "renderEntry handles the task-start entry (no prev)" {
    const alloc = std.testing.allocator;
    const m: Marker = .{
        .number = task_start_number,
        .at = 0,
        .prev = null,
        .start = task_start_number,
        .addressee = .note,
        .timestamp_ms = 1,
        .body_len = 0,
    };
    const bytes = try renderEntry(alloc, m, "task start");
    defer alloc.free(bytes);
    const nl = std.mem.indexOfScalar(u8, bytes, '\n').?;
    const parsed = try Marker.parseBegin(bytes[0..nl]);
    try std.testing.expectEqual(@as(?u64, null), parsed.prev);
    try std.testing.expectEqual(Kind.note, parsed.addressee.kind());
}

test "lifecycle: terminal closes, append refused thereafter" {
    try std.testing.expectEqual(State.open, stateAfter(null));
    try std.testing.expectEqual(State.open, stateAfter(.note));
    try std.testing.expectEqual(State.open, stateAfter(.{ .handoff = "x" }));
    try std.testing.expectEqual(State.closed, stateAfter(.{ .terminal = .done_ok }));

    try ensureAppendable(.open);
    try std.testing.expectError(error.JournalClosed, ensureAppendable(.closed));
}

test "parseBegin rejects malformed markers" {
    try std.testing.expectError(error.BadMarker, Marker.parseBegin("nope"));
    try std.testing.expectError(error.BadMarker, Marker.parseBegin(">>> djx 1 N=1")); // missing fields
    try std.testing.expectError(error.BadMarker, Marker.parseBegin(">>> djx 99 N=1 AT=0 PREV=- START=1 TO=- TS=0 LEN=0")); // bad version
}
