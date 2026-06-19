// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! djournal CLI entry point (§3).
//!
//! The agents' lens into journals: the sole entry-number allocator (`append`)
//! and marker-indexed retrieval (`head`, `show`, `trail`, `outcome`). All
//! journal logic lives in the `djournal` library module; this file is just
//! argument parsing and I/O.

const std = @import("std");
const djournal = @import("djournal");
const j = djournal.journal;
const store = djournal.store;
const orch = djournal.orchestrator;

const usage =
    \\djournal — append-only journals for asynchronous agent coordination
    \\
    \\usage: djournal <command> [args]
    \\
    \\commands:
    \\  triage --to <role> [request...]            open a new root journal; prints its id
    \\  append <id> --as <role> <kind> [body...]   append an entry; prints its number
    \\  head <id>                                  show the live handoff (or terminal)
    \\  show <id> <n>                              show a single entry by number
    \\  trail <id>                                 show the full trail (task start → tail)
    \\  outcome <id>                               show a closed journal's outcome
    \\
    \\append kinds (exactly one):
    \\  --note                 a progress note (addressed to no one)
    \\  --to <role>            a handoff to an agent role
    \\  --done-ok | --done-failed | --done-abandoned   a terminal that closes the journal
    \\
    \\If no body is given on the command line, it is read from stdin.
    \\The journal directory defaults to ./journals, overridable via $DJOURNAL_DIR.
    \\
;

const Error = error{ Usage, MissingKind, MultipleKinds };

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| switch (err) {
        error.Usage => {
            stderr(init.io, usage);
            return 2;
        },
        error.MissingKind => {
            stderr(init.io, "djournal: append needs exactly one kind (--note / --to <role> / --done-*)\n");
            return 2;
        },
        error.MultipleKinds => {
            stderr(init.io, "djournal: append takes exactly one kind\n");
            return 2;
        },
        error.JournalClosed => {
            stderr(init.io, "djournal: journal is closed; no further entries may be appended\n");
            return 1;
        },
        error.NotBatonHolder => {
            stderr(init.io, "djournal: refused — only the live handoff's addressee may append (single-writer)\n");
            return 1;
        },
        // A reader that closed early (e.g. `djournal trail t-0001 | head -1`)
        // breaks our stdout pipe. That is not an error — exit cleanly so
        // djournal composes with head/grep/etc.
        error.BrokenPipe => return 0,
        else => {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "djournal: error: {t}\n", .{err}) catch "djournal: error\n";
            stderr(init.io, msg);
            return 1;
        },
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) return error.Usage;

    const command = args[1];
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try stdout(io, usage);
        return;
    }

    const dir_path = init.environ_map.get(j.dir_env) orelse j.default_dir;
    var journals = try store.Journals.open(io, dir_path);
    defer journals.close();

    if (std.mem.eql(u8, command, "triage")) {
        try cmdTriage(io, alloc, journals, args[2..]);
    } else if (std.mem.eql(u8, command, "append")) {
        try cmdAppend(io, alloc, journals, args[2..]);
    } else if (std.mem.eql(u8, command, "head")) {
        if (args.len != 3) return error.Usage;
        try printOptional(io, alloc, try journals.head(alloc, args[2]), "(no live handoff)");
    } else if (std.mem.eql(u8, command, "show")) {
        if (args.len != 4) return error.Usage;
        const n = std.fmt.parseInt(u64, args[3], 10) catch return error.Usage;
        try printOptional(io, alloc, try journals.show(alloc, args[2], n), "(no such entry)");
    } else if (std.mem.eql(u8, command, "trail")) {
        if (args.len != 3) return error.Usage;
        const entries = try journals.trail(alloc, args[2]);
        defer store.freeTrail(alloc, entries);
        for (entries) |e| try printEntry(io, alloc, e);
        if (entries.len == 0) try stdout(io, "(empty)\n");
    } else if (std.mem.eql(u8, command, "outcome")) {
        if (args.len != 3) return error.Usage;
        try printOptional(io, alloc, try journals.outcome(alloc, args[2]), "(open — no outcome yet)");
    } else {
        return error.Usage;
    }
}

fn cmdTriage(io: std.Io, alloc: std.mem.Allocator, journals: store.Journals, rest: []const [:0]const u8) !void {
    var role: ?[]const u8 = null;
    var request_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (std.mem.eql(u8, rest[i], "--to")) {
            i += 1;
            if (i >= rest.len) return error.Usage;
            role = rest[i];
        } else {
            request_arg = rest[i];
            break;
        }
    }
    const to = role orelse return error.Usage;
    const request = if (request_arg) |r| r else try readAllStdin(io, alloc);

    const id = try orch.triage(journals, alloc, request, to);
    try stdout(io, id);
    try stdout(io, "\n");
}

fn cmdAppend(io: std.Io, alloc: std.mem.Allocator, journals: store.Journals, rest: []const [:0]const u8) !void {
    if (rest.len < 1) return error.Usage;
    const id = rest[0];

    var as: ?[]const u8 = null;
    var addressee: ?j.Addressee = null;
    var body_arg: ?[]const u8 = null;

    var i: usize = 1;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (std.mem.eql(u8, arg, "--as")) {
            i += 1;
            if (i >= rest.len) return error.Usage;
            as = rest[i];
        } else if (std.mem.eql(u8, arg, "--note")) {
            try setKind(&addressee, .note);
        } else if (std.mem.eql(u8, arg, "--to")) {
            i += 1;
            if (i >= rest.len) return error.Usage;
            try setKind(&addressee, .{ .handoff = rest[i] });
        } else if (std.mem.eql(u8, arg, "--done-ok")) {
            try setKind(&addressee, .{ .terminal = .done_ok });
        } else if (std.mem.eql(u8, arg, "--done-failed")) {
            try setKind(&addressee, .{ .terminal = .done_failed });
        } else if (std.mem.eql(u8, arg, "--done-abandoned")) {
            try setKind(&addressee, .{ .terminal = .done_abandoned });
        } else {
            // First non-flag token begins the body; take the rest verbatim.
            body_arg = arg;
            break;
        }
    }

    const kind = addressee orelse return error.MissingKind;
    const body = if (body_arg) |b| b else try readAllStdin(io, alloc);

    const number = try journals.append(alloc, id, .{ .as = as, .addressee = kind, .body = body });
    var buf: [32]u8 = undefined;
    try stdout(io, try std.fmt.bufPrint(&buf, "{d}\n", .{number}));
}

fn setKind(slot: *?j.Addressee, value: j.Addressee) !void {
    if (slot.* != null) return error.MultipleKinds;
    slot.* = value;
}

// -- output helpers --------------------------------------------------------

fn printOptional(io: std.Io, alloc: std.mem.Allocator, maybe: ?store.Entry, empty_msg: []const u8) !void {
    if (maybe) |e| {
        defer store.freeEntry(alloc, e);
        try printEntry(io, alloc, e);
    } else {
        try stdout(io, empty_msg);
        try stdout(io, "\n");
    }
}

fn printEntry(io: std.Io, alloc: std.mem.Allocator, e: store.Entry) !void {
    const tag = switch (e.marker.addressee) {
        .note => "note",
        .handoff => |role| try std.fmt.allocPrint(alloc, "→ @{s}", .{role}),
        .terminal => |t| try std.fmt.allocPrint(alloc, "■ {s}", .{t.name()}),
    };
    const header = try std.fmt.allocPrint(alloc, "#{d} [{s}]\n", .{ e.marker.number, tag });
    try stdout(io, header);
    try stdout(io, e.body);
    if (e.body.len == 0 or e.body[e.body.len - 1] != '\n') try stdout(io, "\n");
}

fn stdout(io: std.Io, bytes: []const u8) !void {
    var f = std.Io.File.stdout();
    try f.writeStreamingAll(io, bytes);
}

fn stderr(io: std.Io, bytes: []const u8) void {
    var f = std.Io.File.stderr();
    f.writeStreamingAll(io, bytes) catch {};
}

fn readAllStdin(io: std.Io, alloc: std.mem.Allocator) ![]u8 {
    var f = std.Io.File.stdin();
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{&chunk}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        try list.appendSlice(alloc, chunk[0..n]);
    }
    return list.toOwnedSlice(alloc);
}

test "isKnownVerb-style smoke: usage string mentions every verb" {
    inline for ([_][]const u8{ "triage", "append", "head", "show", "trail", "outcome" }) |v| {
        try std.testing.expect(std.mem.indexOf(u8, usage, v) != null);
    }
}

test {
    std.testing.refAllDecls(djournal);
}
