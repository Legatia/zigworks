//! The action log: one JSON object per line, each carrying the SHA-256 of
//! the line before it, so an edited, removed or reordered line is found by
//! `verify`. Tamper-evident, not tamper-proof: someone who can write the
//! file can rewrite the whole chain.
const std = @import("std");
const util = @import("util.zig");
const scrub = @import("scrub.zig");
const askshow = @import("askshow.zig");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Kind = enum { turn, model, tool, gate, memory, brief, task, chat, config, recovered, send, files, agent, inbox, trigger, app, workflow, env, alert, job };

/// Longest string stored in a field.
pub const max_field = 2048;

/// What the first line carries as `prev`.
pub const zero_hash: [64]u8 = @splat('0');

pub const Log = struct {
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    offset: u64,
    seq: u64,
    last: [64]u8,
    mutex: Io.Mutex = .init,
    /// Masks the stored secrets in every string written (`setSecrets`).
    scrubber: ?scrub.Scrubber = null,
    /// The instance's key for the hashes of private lines (`useKey`), so
    /// a guessable text cannot be confirmed from the log alone.
    key: ?[32]u8 = null,
    /// The items the owner answered in words in a private conversation
    /// (`saidInPrivate`).
    private_items: std.ArrayList(u64) = .empty,

    /// Opens (or creates) the log, drops a last line cut off by a crash and
    /// notes that it did.
    pub fn open(gpa: std.mem.Allocator, io: Io, path: []const u8) !Log {
        var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .permissions = util.private_file });
        errdefer f.close(io);
        const len = try f.length(io);
        var l: Log = .{ .gpa = gpa, .io = io, .file = f, .offset = len, .seq = 0, .last = zero_hash };
        var torn = false;
        if (len > 0) {
            // the last lines are enough: fields are capped, so a line is short
            const tail_len: usize = @intCast(@min(len, 256 * 1024));
            const tail = try gpa.alloc(u8, tail_len);
            defer gpa.free(tail);
            _ = try f.readPositionalAll(io, tail, len - tail_len);
            var end = tail.len;
            if (tail[end - 1] != '\n') {
                torn = true;
                end = if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |i| i + 1 else 0;
                l.offset = len - tail_len + end;
                try f.setLength(io, l.offset);
            }
            if (end > 0) {
                const body = tail[0 .. end - 1];
                const start = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| i + 1 else 0;
                const line = body[start..];
                l.last = hashLine(line);
                l.seq = seqOf(line) orelse 0;
            }
        }
        if (torn) try l.write(.recovered, false, .{ .why = "a line cut off by a crash was removed" });
        return l;
    }

    pub fn close(l: *Log) void {
        if (l.scrubber) |*sc| sc.deinit();
        l.private_items.deinit(l.gpa);
        l.file.close(l.io);
    }

    /// Takes the key for private lines' hashes from `path` (hex), making
    /// one there (readable only by the owner) if there is none. Without a
    /// key, private lines keep only sizes.
    pub fn useKey(l: *Log, io: Io, path: []const u8) !void {
        // An empty file is one another process has made and not written
        // yet: looked at again for a quarter of a second.
        var empty: u32 = 0;
        var made: u32 = 0;
        while (made < 2) {
            var buf: [80]u8 = undefined;
            if (Io.Dir.cwd().readFile(io, path, &buf)) |got| {
                var k: [32]u8 = undefined;
                const hex = std.mem.trim(u8, got, " \r\n");
                if (hex.len == 0 and empty < 10) {
                    empty += 1;
                    io.sleep(.fromMilliseconds(25), .awake) catch {};
                    continue;
                }
                if (hex.len != 64) return error.BadLogKey;
                _ = std.fmt.hexToBytes(&k, hex) catch return error.BadLogKey;
                l.key = k;
                return;
            } else |e| if (e != error.FileNotFound) return e;
            var k: [32]u8 = undefined;
            try io.randomSecure(&k);
            var f = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = util.private_file }) catch |e| switch (e) {
                // made by another process meanwhile: read that one
                error.PathAlreadyExists => {
                    made += 1;
                    continue;
                },
                else => return e,
            };
            defer f.close(io);
            const hex = std.fmt.bytesToHex(k, .lower);
            try f.writeStreamingAll(io, &hex ++ "\n");
            l.key = k;
            return;
        }
        return error.BadLogKey;
    }

    /// From now on every string field written has these values masked as
    /// `[secret:NAME]`; call again when the list changes. The values must
    /// outlive the log.
    pub fn setSecrets(l: *Log, secrets: []const scrub.Secret) !void {
        var sc = try scrub.Scrubber.init(l.gpa, secrets);
        errdefer sc.deinit();
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (l.scrubber) |*old| old.deinit();
        l.scrubber = sc;
    }

    /// The words that deny `item`'s call (`askshow.ownerWords`) were said in
    /// a private conversation: from now on no line has them, whichever field
    /// or tool they come back in.
    pub fn saidInPrivate(l: *Log, item: u64) !void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (std.mem.indexOfScalar(u64, l.private_items.items, item) == null) try l.private_items.append(l.gpa, item);
    }

    /// `text` as a line would have it: up to such words.
    pub fn withoutPrivate(l: *Log, text: []const u8) []const u8 {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return askshow.withoutWordsFor(text, l.private_items.items);
    }

    /// Whether some line of the log hashes to `h`: the log only grew since
    /// `h` was its last line. Its end is looked at first.
    pub fn contains(l: *Log, h: *const [64]u8) !bool {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (std.mem.eql(u8, h, &l.last)) return true;
        const tail_len: usize = @intCast(@min(l.offset, 4 * 1024 * 1024));
        const tail = try l.gpa.alloc(u8, tail_len);
        defer l.gpa.free(tail);
        _ = try l.file.readPositionalAll(l.io, tail, l.offset - tail_len);
        var it = std.mem.splitScalar(u8, tail, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const lh = hashLine(line);
            if (std.mem.eql(u8, &lh, h)) return true;
        }
        if (tail_len == l.offset) return false;
        // grown by more than that, or not there: the whole of it
        const buf = try l.gpa.alloc(u8, 256 * 1024);
        defer l.gpa.free(buf);
        var r = l.file.reader(l.io, buf);
        while (true) {
            const line = (r.interface.takeDelimiter('\n') catch |e| switch (e) {
                // no line is so long: damage, and none of it is the line
                error.StreamTooLong => {
                    _ = r.interface.discardDelimiterInclusive('\n') catch |x| return if (x == error.EndOfStream) false else x;
                    continue;
                },
                else => return e,
            }) orelse return false;
            const lh = hashLine(line);
            if (std.mem.eql(u8, &lh, h)) return true;
        }
    }

    /// The last line written: its number and its hash.
    pub const Last = struct { seq: u64, hash: [64]u8 };

    pub fn lastLine(l: *Log) Last {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return .{ .seq = l.seq, .hash = l.last };
    }

    pub fn lastHash(l: *Log) [64]u8 {
        return l.lastLine().hash;
    }

    /// Appends one line. `fields` is a struct of strings, integers, bools
    /// and optionals: one that is null is written as null, or left out when
    /// the struct has a `leave_out_null`. When `private`, string fields other than the labels
    /// (`tool`, `decision`, `why`, `run`, `conversation`, `by`, `agent`,
    /// `to`, `event`, `instance`, `step`, `section`) are stored as their size
    /// and keyed hash only, and `why` has none of the owner's words
    /// (`askshow.withoutWords`). A field named like one of the line's own
    /// does not compile: of two with one name a reader sees only the last.
    pub fn write(l: *Log, kind: Kind, private: bool, fields: anytype) !void {
        _ = try l.writeSeq(kind, private, fields);
    }

    /// `write`; returns the line's seq, for a later line to name it.
    pub fn writeSeq(l: *Log, kind: Kind, private: bool, fields: anytype) !u64 {
        comptime oneOfEach(@TypeOf(fields), false);
        return l.writeLine(kind, private, null, fields);
    }

    /// Appends one line of a run: `rid`, its `conversation` when `tag` has
    /// one, `run`, then `by`, `agent` and `parent` when `tag` has them,
    /// then `fields` as `write` writes them.
    /// Returns the line's seq (a run's id is its first line's).
    pub fn writeRun(l: *Log, kind: Kind, private: bool, tag: Tag, fields: anytype) !u64 {
        comptime oneOfEach(@TypeOf(fields), true);
        return l.writeLine(kind, private, tag, fields);
    }

    fn writeLine(l: *Log, kind: Kind, private: bool, tag: ?Tag, fields: anytype) !u64 {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(l.gpa);
        const gpa = l.gpa;
        var tbuf: [20]u8 = undefined;
        const seq = l.seq + 1;
        try line.print(gpa, "{{\"seq\":{d},\"time\":\"{s}\",\"kind\":\"{s}\"", .{ seq, util.isoTime(&tbuf, util.nowSeconds(l.io)), @tagName(kind) });
        const T = @TypeOf(fields);
        const info = @typeInfo(T).@"struct";
        const ctx: Ctx = .{ .private = private, .scrubber = if (l.scrubber) |*x| x else null, .key = if (l.key) |*k| k else null, .private_items = l.private_items.items };
        if (tag) |tg| {
            try line.print(gpa, ",\"rid\":{d}", .{if (tg.rid == 0) seq else tg.rid});
            if (tg.conversation) |cv| {
                try line.appendSlice(gpa, ",\"conversation\":");
                try value(&line, gpa, "conversation", cv, ctx);
            }
            try line.appendSlice(gpa, ",\"run\":");
            try value(&line, gpa, "run", tg.run, ctx);
            if (tg.by) |b| {
                try line.appendSlice(gpa, ",\"by\":");
                try value(&line, gpa, "by", b, ctx);
            }
            if (tg.started_by) |b| {
                try line.appendSlice(gpa, ",\"started_by\":");
                try value(&line, gpa, "started_by", b, ctx);
            }
            if (tg.agent) |a| {
                try line.appendSlice(gpa, ",\"agent\":");
                try value(&line, gpa, "agent", a, ctx);
            }
            if (tg.parent) |p| try line.print(gpa, ",\"parent\":{d}", .{p});
            if (tg.via.len > 0) {
                try line.appendSlice(gpa, ",\"via\":");
                try value(&line, gpa, "via", tg.via, ctx);
            }
            if (tg.queued != 0) try line.print(gpa, ",\"queued\":{d}", .{tg.queued});
        }
        inline for (info.field_names) |name| {
            const v = @field(fields, name);
            const there = if (@hasDecl(T, "leave_out_null") and @typeInfo(@TypeOf(v)) == .optional) v != null else true;
            if (there) {
                try line.print(gpa, ",\"{s}\":", .{name});
                try value(&line, gpa, name, v, ctx);
            }
        }
        // a gate line's outside text: where it came from, never the text
        if (tag) |tg| if (tg.outside.len > 0) {
            try line.appendSlice(gpa, ",\"outside\":[");
            for (tg.outside, 0..) |o, i| {
                if (i > 0) try line.append(gpa, ',');
                try value(&line, gpa, "outside", o, ctx);
            }
            try line.append(gpa, ']');
            if (tg.outside_more > 0) try line.print(gpa, ",\"outside_more\":{d}", .{tg.outside_more});
        };
        try line.print(gpa, ",\"prev\":\"{s}\"}}", .{l.last});
        const h = hashLine(line.items);
        try line.append(gpa, '\n');
        try l.file.writePositionalAll(l.io, line.items, l.offset);
        l.offset += line.items.len;
        l.seq += 1;
        l.last = h;
        return seq;
    }
};

/// Whether `name` is one of a line's own fields; `of_run`: of a run's line.
/// (`queued` is free: only the run of a message has it, and a trigger's poll
/// counts its events by that name.)
fn isOwn(name: []const u8, of_run: bool) bool {
    for ([_][]const u8{ "seq", "time", "kind", "prev" }) |n| if (std.mem.eql(u8, n, name)) return true;
    if (!of_run or std.mem.eql(u8, name, "queued")) return false;
    for ([_][]const u8{"rid"} ++ comptime std.meta.fieldNames(Tag)) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn oneOfEach(comptime T: type, comptime of_run: bool) void {
    @setEvalBranchQuota(20_000);
    for (@typeInfo(T).@"struct".field_names) |n| if (isOwn(n, of_run)) @compileError("a log line has a `" ++ n ++ "` of its own: name the field otherwise");
}

/// What every line of a run carries (`Log.writeRun`).
pub const Tag = struct {
    /// The run's id: its first line's seq; 0 for that first line itself.
    rid: u64 = 0,
    /// The run's label: `chat`, `task NAME`, `brief NAME`, `chat/h2`.
    run: []const u8,
    /// What started the run (its first line).
    by: ?[]const u8 = null,
    /// "owner" when the owner started it by hand (/trigger run): its first
    /// line. `by` stays what the gate goes by.
    started_by: ?[]const u8 = null,
    /// The run's definition (its first line, and gate and tool lines).
    agent: ?[]const u8 = null,
    /// The id of the run that delegated this one (its first line).
    parent: ?u64 = null,
    /// Where the owner wrote the words of this line, when not on the desk
    /// ("telegram"); "": not said.
    via: []const u8 = "",
    /// The line (kind `chat`, event `queued`) that had its message while it
    /// waited in line (its first line); 0: it did not wait.
    queued: u64 = 0,
    /// The conversation the run reports to (every line; gap 4).
    conversation: ?[]const u8 = null,
    /// A gate line's outside text: up to three sources its conversation
    /// read, and how many more (outside.zig).
    outside: []const []const u8 = &.{},
    outside_more: usize = 0,
};

/// How a line's fields are written.
const Ctx = struct { private: bool, scrubber: ?*scrub.Scrubber, key: ?*const [32]u8, private_items: []const u64 };

fn value(line: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime name: []const u8, v: anytype, ctx: Ctx) !void {
    const V = @TypeOf(v);
    switch (@typeInfo(V)) {
        .optional => if (v) |inner| return value(line, gpa, name, inner, ctx) else return line.appendSlice(gpa, "null"),
        .bool => return line.appendSlice(gpa, if (v) "true" else "false"),
        .int, .comptime_int => return line.print(gpa, "{d}", .{v}),
        .float, .comptime_float => return line.print(gpa, "{d}", .{v}),
        .@"enum", .enum_literal => return util.jsonString(line, gpa, @tagName(v)),
        else => {},
    }
    // a list of strings (a gate line's outside text): each as a string is
    // or of numbers (the runs whose commands were going at a restore)
    if (V == []const []const u8 or V == []const u64) {
        try line.append(gpa, '[');
        for (v, 0..) |x, i| {
            if (i > 0) try line.append(gpa, ',');
            try value(line, gpa, name, x, ctx);
        }
        return line.append(gpa, ']');
    }
    // nor do words the owner said in private: a reason is whole without
    // them; in any other field what stood after them is gone too, and
    // marked
    const said = askshow.withoutWordsFor(v, ctx.private_items);
    const withheld: usize = if (comptime std.mem.eql(u8, name, "why")) 0 else v.len - said.len;
    const raw: []const u8 = if (ctx.private and comptime std.mem.eql(u8, name, "why")) askshow.withoutWords(said) else said;
    // a value the owner typed or a tool read never reaches the file
    const masked: ?[]u8 = if (ctx.scrubber) |x| try x.scrubAlloc(gpa, raw) else null;
    defer if (masked) |m| gpa.free(m);
    const s: []const u8 = masked orelse raw;
    // the labels stay readable when private, so the session view works
    const kept = comptime for ([_][]const u8{ "tool", "decision", "why", "run", "conversation", "by", "agent", "to", "event", "instance", "step", "section" }) |k| {
        if (std.mem.eql(u8, name, k)) break true;
    } else false;
    if (ctx.private and !kept) {
        const key = ctx.key orelse return line.print(gpa, "{{\"bytes\":{d}}}", .{s.len});
        var d: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&d, s, key);
        return line.print(gpa, "{{\"bytes\":{d},\"hmac\":\"{x}\"}}", .{ s.len, &d });
    }
    const long = s.len > max_field;
    try util.jsonString(line, gpa, if (long) util.cut(s, max_field) else s);
    if (!long and withheld == 0) return;
    line.items.len -= 1; // reopen the string to add the marks
    if (long) try line.appendSlice(gpa, "…");
    if (withheld > 0) try line.print(gpa, " ({d} bytes withheld)", .{withheld});
    return line.append(gpa, '"');
}

/// A line's hash, as the next line carries it in `prev` (hex).
pub fn hashLine(line: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(line, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// A line's number, read from its start.
pub fn seqOf(line: []const u8) ?u64 {
    const key = "{\"seq\":";
    if (!std.mem.startsWith(u8, line, key)) return null;
    const rest = line[key.len..];
    const end = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

/// The hash a line carries of the line before it.
pub fn prevOf(line: []const u8) ?[]const u8 {
    const key = ",\"prev\":\"";
    if (!std.mem.endsWith(u8, line, "\"}") or line.len < key.len + 64 + 2) return null;
    const start = line.len - 2 - 64;
    if (!std.mem.eql(u8, line[start - key.len .. start], key)) return null;
    return line[start .. start + 64];
}

pub const Verdict = struct {
    lines: u64,
    broken_at: ?u64,
    /// What stands at `broken_at` can't be read as lines: no line ends in it
    /// for longer than a line can be.
    unread: bool = false,
    last: [64]u8,
    /// Whether the hash `verifyTo` looked for is a line's (or the start's,
    /// before the first line).
    has: bool = false,
};

/// Checks the chain from the first line; `broken_at` is the first line (1-based)
/// whose `prev` does not match the line before or whose seq is out of order,
/// or the place of a stretch with no line end.
pub fn verify(io: Io, path: []const u8) !Verdict {
    return verifyTo(io, path, null);
}

/// Like `verify`, and notes whether some line hashes to `expect`.
pub fn verifyTo(io: Io, path: []const u8, expect: ?*const [64]u8) !Verdict {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    // A last line with no line end is one harness is still writing (or one
    // a crash cut, which `open` drops): not a line yet, and not a break.
    const size = try f.length(io);
    const unfinished = blk: {
        if (size == 0) break :blk false;
        var end: [1]u8 = undefined;
        if ((try f.readPositionalAll(io, &end, size - 1)) != 1) break :blk false;
        break :blk end[0] != '\n';
    };
    var buf: [256 * 1024]u8 = undefined;
    var r = f.reader(io, &buf);
    var prev: [64]u8 = zero_hash;
    var has = if (expect) |e| std.mem.eql(u8, e, &zero_hash) else false;
    var n: u64 = 0;
    var read: u64 = 0;
    while (true) {
        const raw = (r.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => return .{ .lines = n + 1, .broken_at = n + 1, .unread = true, .last = prev, .has = has },
            else => return e,
        }) orelse break;
        read += raw.len + 1;
        if (unfinished and read > size) break;
        n += 1;
        // a blank line is only allowed as the very end
        if (raw.len == 0) {
            _ = (r.interface.takeDelimiter('\n') catch |e| switch (e) {
                // (one before a stretch that can't be read belongs to it)
                error.StreamTooLong => return .{ .lines = n, .broken_at = n, .unread = true, .last = prev, .has = has },
                else => return e,
            }) orelse return .{ .lines = n - 1, .broken_at = null, .last = prev, .has = has };
            return .{ .lines = n, .broken_at = n, .last = prev, .has = has };
        }
        const line = raw;
        const p = prevOf(line) orelse return .{ .lines = n, .broken_at = n, .last = prev, .has = has };
        if (!std.mem.eql(u8, p, &prev) or (seqOf(line) orelse 0) != n) return .{ .lines = n, .broken_at = n, .last = prev, .has = has };
        prev = hashLine(line);
        if (expect) |e| if (std.mem.eql(u8, e, &prev)) {
            has = true;
        };
    }
    return .{ .lines = n, .broken_at = null, .last = prev, .has = has };
}

/// What `harness log verify` says, and whether all is well.
pub const Check = struct { ok: bool, text: []const u8 };

/// The chain from the first line, and, with `expect` (the last line
/// harness noted in its status file), whether the log still reaches that
/// line: lines cut from the end leave an intact chain behind.
pub fn check(io: Io, arena: std.mem.Allocator, path: []const u8, expect: ?[64]u8) !Check {
    const wrote = if (expect) |e| !std.mem.eql(u8, &e, &zero_hash) else false;
    const v = verifyTo(io, path, if (expect) |*e| e else null) catch |e| switch (e) {
        error.FileNotFound => return if (wrote)
            .{ .ok = false, .text = try std.fmt.allocPrint(arena, "There is no log at {s}, though harness wrote one (state/status names its last line): it was removed.", .{path}) }
        else
            .{ .ok = true, .text = try std.fmt.allocPrint(arena, "No log yet at {s}: harness starts it when it first runs.", .{path}) },
        else => return e,
    };
    if (v.broken_at) |n| if (v.unread) return .{
        .ok = false,
        .text = try std.fmt.allocPrint(arena, "Broken {s} line {d} of {s}: what stands there can't be read as lines.", .{ if (n > 1) "after" else "at", @max(n - 1, 1), path }),
    };
    if (v.broken_at) |n| return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "Broken at line {d} of {s}: that line, or one before it, was changed, removed or reordered.", .{ n, path }) };
    if (wrote and !v.has) return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "Lines are missing from the end of {s}: its {d} lines chain, but the last line harness wrote (state/status names it) is not among them.", .{ path, v.lines }) };
    return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "OK: {d} lines, chain intact.", .{v.lines}) };
}

/// The log's last line as harness's status file names it ("log HASH").
pub fn statusLogHash(status: []const u8) ?[64]u8 {
    const i = std.mem.indexOf(u8, status, "\nlog ") orelse return null;
    const rest = status[i + 5 ..];
    if (rest.len < 64) return null;
    for (rest[0..64]) |c| if (!std.ascii.isHex(c)) return null;
    return rest[0..64].*;
}

const t = std.testing;

fn tmpPath(tmp: *t.TmpDir, a: std.mem.Allocator) ![]u8 {
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    return std.fs.path.join(a, &.{ dir, "actions.jsonl" });
}

test "a_field_named_like_one_of_the_lines_own_is_refused" {
    inline for (.{ "seq", "time", "kind", "prev" }) |n| try std.testing.expect(isOwn(n, false));
    inline for (.{ "run", "by", "agent" }) |n| {
        try std.testing.expect(!isOwn(n, false));
        try std.testing.expect(isOwn(n, true));
    }
    try std.testing.expect(!isOwn("event", true));
}

test "lines_chain_and_verify" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    try l.write(.tool, false, .{ .tool = "shell", .arg = "ls -l", .code = @as(i32, 0) });
    try l.write(.gate, false, .{ .tool = "fetch", .decision = "deny", .why = "rule on line 2", .note = @as(?[]const u8, null) });
    const last = l.lastHash();
    l.close();
    const v = try verify(t.io, path);
    try t.expectEqual(2, v.lines);
    try t.expectEqual(null, v.broken_at);
    try t.expectEqualSlices(u8, &last, &v.last);
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "\"seq\":1,") != null);
    try t.expect(std.mem.indexOf(u8, text, "\"arg\":\"ls -l\"") != null);
    try t.expect(std.mem.indexOf(u8, text, "\"note\":null") != null);
}

test "a_line_can_leave_out_what_is_null" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    const Line = struct {
        event: []const u8,
        n: ?usize = null,
        why: ?[]const u8 = null,

        pub const leave_out_null = {};
    };
    try l.write(.files, false, Line{ .event = "a", .n = 2 });
    try l.write(.files, false, Line{ .event = "b", .why = "because" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    for ([_][]const u8{ "\"event\":\"a\",\"n\":2,\"prev\":", "\"event\":\"b\",\"why\":\"because\",\"prev\":" }) |want| try t.expect(std.mem.indexOf(u8, text, want) != null);
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "a_runs_lines_carry_its_id_and_its_first_line_says_who_started_it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    const rid = try l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main" }, .{ .text = "hi" });
    try t.expectEqual(1, rid);
    try t.expectEqual(2, try l.writeRun(.gate, false, .{ .rid = rid, .run = "chat", .agent = "main" }, .{ .tool = "shell", .decision = "allow" }));
    const h = try l.writeRun(.turn, false, .{ .run = "chat/h1", .by = "owner", .agent = "helper", .parent = rid }, .{ .text = "part" });
    try t.expectEqual(3, h);
    _ = try l.writeRun(.model, false, .{ .rid = h, .run = "chat/h1" }, .{ .result = "ok" });
    // a line of no run has none of it
    try l.write(.config, false, .{ .event = "x" });
    // private: the labels and the ids stay readable, the texts are hashed
    _ = try l.writeRun(.turn, true, .{ .run = "chat", .by = "owner", .agent = "main" }, .{ .text = "secret" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    for ([_][]const u8{
        "\"kind\":\"turn\",\"rid\":1,\"run\":\"chat\",\"by\":\"owner\",\"agent\":\"main\",\"text\":\"hi\"",
        "\"kind\":\"gate\",\"rid\":1,\"run\":\"chat\",\"agent\":\"main\",\"tool\":\"shell\"",
        "\"kind\":\"turn\",\"rid\":3,\"run\":\"chat/h1\",\"by\":\"owner\",\"agent\":\"helper\",\"parent\":1,\"text\":\"part\"",
        "\"kind\":\"model\",\"rid\":3,\"run\":\"chat/h1\",\"result\":\"ok\"",
        "\"kind\":\"config\",\"event\":\"x\"",
        "\"rid\":6,\"run\":\"chat\",\"by\":\"owner\",\"agent\":\"main\",\"text\":{\"bytes\":6}",
    }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, text });
        try t.expect(std.mem.indexOf(u8, text, want) != null);
    }
    try t.expect(std.mem.indexOf(u8, text, "secret") == null);
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "labels_stay_readable_in_private_lines" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    // what the session view needs stays readable; what was said is hashed
    const rid = try l.writeRun(.turn, true, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "house-search" }, .{ .text = "private words" });
    _ = try l.writeRun(.send, true, .{ .rid = rid, .run = "chat", .conversation = "house-search" }, .{ .to = "main", .event = "posted", .text = "secret post" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    for ([_][]const u8{
        "\"kind\":\"turn\",\"rid\":1,\"conversation\":\"house-search\",\"run\":\"chat\",\"by\":\"owner\",\"agent\":\"main\",\"text\":{\"bytes\":13}",
        "\"kind\":\"send\",\"rid\":1,\"conversation\":\"house-search\",\"run\":\"chat\",\"to\":\"main\",\"event\":\"posted\",\"text\":{\"bytes\":11}",
    }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, text });
        try t.expect(std.mem.indexOf(u8, text, want) != null);
    }
    try t.expect(std.mem.indexOf(u8, text, "private words") == null);
    try t.expect(std.mem.indexOf(u8, text, "secret post") == null);
}

test "what_goes_with_words_said_in_private_is_marked" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    var l = try Log.open(t.allocator, t.io, path);
    const asked = try askshow.ownerWords(a, "use staging", 41);
    try l.saidInPrivate(41);
    const arg = try std.fmt.allocPrint(a, "echo '{s}' && make release", .{asked});
    try l.write(.tool, false, .{ .arg = arg, .why = asked });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    const kept = "echo 'denied by the owner (item 41)";
    try t.expect(std.mem.indexOf(u8, text, "use staging") == null);
    try t.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "\"arg\":\"{s} ({d} bytes withheld)\"", .{ kept, arg.len - kept.len })) != null);
    // a reason is harness's own sentence, whole without them
    try t.expect(std.mem.indexOf(u8, text, "\"why\":\"denied by the owner (item 41)\"") != null);
}

test "edited_line_is_found_by_verify" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    for (0..3) |_| try l.write(.tool, false, .{ .arg = "rm -rf build" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    const edited = try std.mem.replaceOwned(u8, arena.allocator(), text, "rm -rf build", "ls build    ");
    // only the first occurrence matters for where it breaks: every line was edited,
    // so line 2 is the first whose prev no longer matches
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = edited });
    const v = try verify(t.io, path);
    try t.expectEqual(2, v.broken_at.?);
    // a removed line
    const lines_only = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = text[lines_only..] });
    try t.expectEqual(1, (try verify(t.io, path)).broken_at.?);
}

test "torn_last_line_is_dropped_and_recovery_logged" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    try l.write(.chat, false, .{ .text = "hello" });
    l.close();
    {
        var f = try Io.Dir.cwd().openFile(t.io, path, .{ .mode = .read_write });
        defer f.close(t.io);
        const len = try f.length(t.io);
        try f.writePositionalAll(t.io, "{\"seq\":2,\"time\":\"2026", len);
    }
    var l2 = try Log.open(t.allocator, t.io, path);
    try l2.write(.chat, false, .{ .text = "after" });
    l2.close();
    const v = try verify(t.io, path);
    try t.expectEqual(null, v.broken_at);
    try t.expectEqual(3, v.lines);
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "\"kind\":\"recovered\"") != null);
}

test "gate_lines_carry_outside_after_the_fields" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    _ = try l.writeRun(.gate, false, .{ .run = "chat", .outside = &.{ "page blog.example", "mail x@y.example", "search" }, .outside_more = 2 }, .{ .tool = "shell", .decision = "deny", .why = "denied by the owner" });
    _ = try l.writeRun(.gate, false, .{ .run = "chat", .outside = &.{"search"} }, .{ .tool = "remember", .decision = "allow" });
    _ = try l.writeRun(.gate, false, .{ .run = "chat" }, .{ .tool = "shell", .decision = "allow" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    for ([_][]const u8{
        "\"tool\":\"shell\",\"decision\":\"deny\",\"why\":\"denied by the owner\",\"outside\":[\"page blog.example\",\"mail x@y.example\",\"search\"],\"outside_more\":2,\"prev\"",
        "\"tool\":\"remember\",\"decision\":\"allow\",\"outside\":[\"search\"],\"prev\"",
        "\"tool\":\"shell\",\"decision\":\"allow\",\"prev\"",
    }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, text });
        try t.expect(std.mem.indexOf(u8, text, want) != null);
    }
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "outside_on_a_private_line_keeps_only_sizes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    _ = try l.writeRun(.gate, true, .{ .run = "chat", .outside = &.{"page blog.example"} }, .{ .tool = "shell", .decision = "deny" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "blog.example") == null);
    try t.expect(std.mem.indexOf(u8, text, "\"outside\":[{\"bytes\":17}]") != null);
}

test "private_lines_keep_only_metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    try l.write(.tool, true, .{ .tool = "shell", .decision = "allow", .arg = "cat diary.txt", .output = "dear diary" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "diary") == null);
    try t.expect(std.mem.indexOf(u8, text, "\"tool\":\"shell\"") != null);
    // without the instance key, only the size
    try t.expect(std.mem.indexOf(u8, text, "\"arg\":{\"bytes\":13}") != null);
}

test "a_last_line_still_being_written_is_not_a_broken_chain" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    var l = try Log.open(t.allocator, t.io, path);
    try l.write(.tool, false, .{ .tool = "shell", .arg = "ls", .code = @as(i32, 0) });
    try l.write(.tool, false, .{ .tool = "shell", .arg = "pwd", .code = @as(i32, 0) });
    const last = l.lastHash();
    l.close();
    // a writer is half way through the third line
    const whole = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ whole, "{\"seq\":3,\"prev\":\"" }) });
    const v = try verify(t.io, path);
    try t.expectEqual(2, v.lines);
    try t.expectEqual(null, v.broken_at);
    try t.expectEqualSlices(u8, &last, &v.last);
}

test "a_key_file_made_but_not_yet_written_is_waited_for" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const key_path = try std.fs.path.join(a, &.{ dir, "log-key" });
    // another process has made the file and not written it yet
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = key_path, .data = "" });
    const Late = struct {
        fn write(p: []const u8) void {
            t.io.sleep(.fromMilliseconds(60), .awake) catch {};
            Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = "abababababababababababababababababababababababababababababababab\n" }) catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, Late.write, .{key_path});
    defer th.join();
    var l = try Log.open(t.allocator, t.io, path);
    defer l.close();
    try l.useKey(t.io, key_path);
    try t.expectEqual(@as(u8, 0xab), l.key.?[0]);
    // one that stays empty is still refused
    const never = try std.fs.path.join(a, &.{ dir, "empty-key" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = never, .data = "" });
    try t.expectError(error.BadLogKey, l.useKey(t.io, never));
}

test "private_hashes_are_keyed_with_the_instance_key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const key_path = try std.fs.path.join(a, &.{ dir, "log-key" });
    var hashes: [3][]const u8 = undefined;
    for (0..3) |i| {
        // the third time with another instance's key
        const kp = if (i == 2) try std.fs.path.join(a, &.{ dir, "other-key" }) else key_path;
        var l = try Log.open(t.allocator, t.io, path);
        try l.useKey(t.io, kp);
        try l.write(.tool, true, .{ .arg = "cat diary.txt" });
        l.close();
        const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
        const at = std.mem.lastIndexOf(u8, text, "\"arg\":{\"bytes\":13,\"hmac\":\"").? + 29;
        hashes[i] = text[at .. at + 64];
    }
    // keyed: not the plain SHA-256 of the text, the same with the same key
    var d: [32]u8 = undefined;
    Sha256.hash("cat diary.txt", &d, .{});
    try t.expect(!std.mem.eql(u8, hashes[0], &std.fmt.bytesToHex(d, .lower)));
    try t.expectEqualStrings(hashes[0], hashes[1]);
    try t.expect(!std.mem.eql(u8, hashes[0], hashes[2]));
    if (@import("builtin").os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(t.io, key_path, .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "secrets_are_masked_in_every_field" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    try l.setSecrets(&.{.{ .name = "omnigate", .value = "og-secret-value-123" }});
    try l.write(.turn, false, .{ .run = "chat", .text = "my key is og-secret-value-123, keep it", .why = "og-secret-value-123" });
    try l.write(.tool, true, .{ .tool = "og-secret-value-123", .arg = "og-secret-value-123" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "og-secret-value-123") == null);
    try t.expect(std.mem.indexOf(u8, text, "\"text\":\"my key is [secret:omnigate], keep it\"") != null);
    try t.expect(std.mem.indexOf(u8, text, "\"tool\":\"[secret:omnigate]\"") != null);
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "long_fields_are_cut_at_2kb" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    const big = try arena.allocator().alloc(u8, 10_000);
    @memset(big, 'x');
    try l.write(.tool, false, .{ .output = big });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    try t.expect(text.len < 2400);
    try t.expect(std.mem.indexOf(u8, text, "x…\"") != null);
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
}

test "reopen_continues_seq_and_chain" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    for (0..3) |_| {
        var l = try Log.open(t.allocator, t.io, path);
        try l.write(.turn, false, .{ .n = @as(u8, 1) });
        try l.write(.turn, false, .{ .n = @as(u8, 2) });
        l.close();
    }
    const v = try verify(t.io, path);
    try t.expectEqual(6, v.lines);
    try t.expectEqual(null, v.broken_at);
}

test "blank_line_inserted_is_found_by_verify" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    for (0..3) |_| try l.write(.tool, false, .{ .arg = "rm -rf build" });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, arena.allocator(), .unlimited);
    const first = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    const edited = try std.mem.concat(arena.allocator(), u8, &.{ text[0..first], "\n", try std.mem.replaceOwned(u8, arena.allocator(), text[first..], "rm -rf", "ls -la") });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = edited });
    try t.expectEqual(2, (try verify(t.io, path)).broken_at.?);
}

test "verify_finds_lines_cut_from_the_end_and_says_when_there_is_no_log" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    const none = try check(t.io, a, path, null);
    try t.expect(none.ok);
    try t.expect(std.mem.startsWith(u8, none.text, "No log yet at "));
    var l = try Log.open(t.allocator, t.io, path);
    for (0..3) |_| try l.write(.chat, false, .{ .text = "hello" });
    const end = l.lastHash();
    l.close();
    try t.expect((try check(t.io, a, path, end)).ok);
    // harness's status file names that end
    const status = try std.fmt.allocPrint(a, "pid 1\ntick 2026-11-19T00:00:00Z\nlog {s}\n", .{&end});
    try t.expectEqualSlices(u8, &end, &statusLogHash(status).?);
    // the last line cut off: the chain still holds, the end is gone
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    const last = std.mem.lastIndexOfScalar(u8, text[0 .. text.len - 1], '\n').? + 1;
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = text[0..last] });
    try t.expectEqual(null, (try verify(t.io, path)).broken_at);
    const cut = try check(t.io, a, path, end);
    try t.expect(!cut.ok);
    try t.expect(std.mem.indexOf(u8, cut.text, "missing from the end") != null);
    // the whole log removed
    try Io.Dir.cwd().deleteFile(t.io, path);
    const gone = try check(t.io, a, path, end);
    try t.expect(!gone.ok);
    try t.expect(std.mem.indexOf(u8, gone.text, "removed") != null);
}

test "a_log_that_only_grew_contains_the_old_end" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const path = try tmpPath(&tmp, arena.allocator());
    var l = try Log.open(t.allocator, t.io, path);
    try l.write(.chat, false, .{ .text = "a" });
    const mid = l.lastHash();
    try l.write(.chat, false, .{ .text = "b" });
    l.close();
    var l2 = try Log.open(t.allocator, t.io, path);
    defer l2.close();
    try t.expect(try l2.contains(&mid));
    const other: [64]u8 = @splat('f');
    try t.expect(!try l2.contains(&other));
    // however far it has grown past that line
    const long: [max_field]u8 = @splat('x');
    for (0..2200) |_| try l2.write(.chat, false, .{ .text = @as([]const u8, &long) });
    try t.expect(l2.offset > 4 * 1024 * 1024);
    try t.expect(try l2.contains(&mid));
    try t.expect(!try l2.contains(&other));
}

test "a_stretch_with_no_line_end_is_none_of_the_lines_and_the_check_names_the_line_before_it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    var l = try Log.open(t.allocator, t.io, path);
    for ([_][]const u8{ "a", "b" }) |x| try l.write(.chat, false, .{ .text = x });
    const lost = l.lastHash();
    try l.write(.chat, false, .{ .text = "c" });
    const after = l.lastHash();
    const long: [max_field]u8 = @splat('x');
    for (0..2200) |_| try l.write(.chat, false, .{ .text = @as([]const u8, &long) });
    l.close();
    const whole = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    const b = std.mem.lastIndexOfScalar(u8, whole[0..std.mem.indexOf(u8, whole, "\"text\":\"b\"").?], '\n').? + 1;
    const c = std.mem.indexOfScalarPos(u8, whole, b, '\n').?;
    const zeros = try a.alloc(u8, 700 * 1024);
    @memset(zeros, 0);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ whole[0..b], zeros, whole[c..] }) });
    var l2 = try Log.open(t.allocator, t.io, path);
    try t.expect(l2.offset > 4 * 1024 * 1024 + zeros.len);
    try t.expect(!try l2.contains(&lost));
    try t.expect(try l2.contains(&after));
    l2.close();
    const v = try verify(t.io, path);
    try t.expectEqual(2, v.broken_at);
    try t.expect(v.unread);
    const said = try check(t.io, a, path, null);
    try t.expect(!said.ok);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "Broken after line 1 of {s}: what stands there can't be read as lines.", .{path}), said.text);
    // from the first line on
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = zeros });
    try t.expectEqual(1, (try verify(t.io, path)).broken_at);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "Broken at line 1 of {s}: what stands there can't be read as lines.", .{path}), (try check(t.io, a, path, null)).text);
}

test "a_blank_line_before_a_stretch_with_no_line_end_belongs_to_it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a);
    var l = try Log.open(t.allocator, t.io, path);
    for ([_][]const u8{ "a", "b" }) |x| try l.write(.chat, false, .{ .text = x });
    l.close();
    const whole = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    const zeros = try a.alloc(u8, 700 * 1024);
    @memset(zeros, 0);
    // (with a line end behind it, and without one)
    for ([_][]const u8{ "\n", "" }) |end| {
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ whole, "\n", zeros, end }) });
        const v = try verify(t.io, path);
        try t.expectEqual(3, v.broken_at);
        try t.expect(v.unread);
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "Broken after line 2 of {s}: what stands there can't be read as lines.", .{path}), (try check(t.io, a, path, null)).text);
    }
}
