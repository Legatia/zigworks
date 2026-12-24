//! The record of self-changes: what the agent's own tools changed about
//! the setup (a trigger, a skill, a definition, a workflow, an app, an
//! environment, a goal, a tool), when, how it was allowed, and how to take
//! it back. `state/changes`: one JSON object a line, only ever added to.
//! An undo is a line of its own that names the change it took back (`of`);
//! no line is rewritten or removed. What the owner changes with their own
//! commands is not here: this is the agent's record.
const std = @import("std");
const util = @import("util.zig");
const zones = @import("zones.zig");
const jv = @import("jv.zig");
const scrub = @import("scrub.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { trigger, skill, agent, workflow, app, env, goal, tool };
pub const Action = enum { add, change, rm, note, undo };
/// How the change was allowed: the owner answered a question (`item`), a
/// standing permission covered it, the owner made it (an undo), or the gate
/// allowed it without a question (the owner's rules, an earlier answer, a
/// helper main manages itself).
pub const How = enum { asked, standing, owner, allowed };

/// How much of what was written a line keeps (`bytes` says how long it was).
pub const max_text = 4096;
/// How much of the record is read at a time, from its end: it is never
/// read whole, so no length of it stops a line being added or the newest
/// being listed (a var: tests make it small).
var chunk: usize = 64 << 10;
/// A longer line is not one harness wrote: left out.
var max_line: usize = 1 << 20;

/// One process adds a line at a time (its number is the last one's and one).
var lock: Io.Mutex = .init;

/// A change to record.
pub const New = struct {
    kind: Kind,
    /// The trigger's, skill's, definition's … name.
    name: []const u8,
    action: Action,
    /// Who made it: `agent:main`, or `owner` for an undo.
    by: []const u8 = "",
    /// The run it was made in, as the log labels it ("chat/12"); "": none.
    run: []const u8 = "",
    how: How = .asked,
    /// The inbox item the owner allowed it in; 0: none.
    item: u64 = 0,
    /// What was written (a trigger's section, a file): its first 4 KB are
    /// kept, masked against `secrets`.
    text: []const u8 = "",
    /// How to take it back by hand, in words; "" where `/change undo N`
    /// does it.
    undo: []const u8 = "",
    /// The SHA-256 (hex) of what was written, whole and unmasked: an undo
    /// is exact only while the file or section still has it. "": no undo.
    sha: []const u8 = "",
    /// The SHA-256 (hex) of what it replaced; "": it was new.
    was: []const u8 = "",
    /// An undo: the number of the change it took back.
    of: u64 = 0,
    /// The stored secrets, masked in `text` and `undo`.
    secrets: []const scrub.Secret = &.{},
};

/// A line of the record.
pub const Change = struct {
    n: u64,
    at: i64,
    kind: Kind,
    name: []const u8,
    action: Action,
    by: []const u8 = "",
    run: []const u8 = "",
    how: How = .asked,
    item: u64 = 0,
    text: []const u8 = "",
    /// How long what was written was (`text` holds its first 4 KB).
    bytes: usize = 0,
    undo: []const u8 = "",
    sha: []const u8 = "",
    was: []const u8 = "",
    of: u64 = 0,
    /// When it was taken back, and by which line (0: it stands). Read from
    /// the undo's own line, never written into this one.
    undone_at: i64 = 0,
    undone_by: u64 = 0,

    /// Whether `/change undo N` can take it back when nothing changed
    /// since: a trigger or a goal added, a skill or a definition saved or
    /// retired, a tool saved.
    pub fn undoable(c: Change) bool {
        if (c.undone_at != 0 or c.sha.len == 0) return false;
        return switch (c.kind) {
            .trigger, .goal => c.action == .add,
            .skill => c.action == .add or c.action == .change,
            .agent => c.action == .add or c.action == .change or c.action == .rm,
            .tool => c.action == .add or c.action == .change,
            else => false,
        };
    }
};

pub fn shaHex(text: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

fn path(a: Allocator, state_dir: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ state_dir, "changes" });
}

/// Adds a line for `new` (made now) and returns its number.
pub fn add(io: Io, a: Allocator, state_dir: []const u8, new: New) !u64 {
    var sc = try scrub.Scrubber.init(a, new.secrets);
    defer sc.deinit();
    // masked whole, then cut: a value across the cut leaves no part of itself
    const text = util.cut(try sc.scrubAlloc(a, new.text), max_text);
    const undo = try sc.scrubAlloc(a, new.undo);
    const p = try path(a, state_dir);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const n = blk: {
        var back = try Back.open(io, a, p);
        defer back.close();
        break :blk if (try back.next()) |newest| newest.n + 1 else 1;
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"n\":{d},\"at\":{d},\"kind\":\"{s}\",\"name\":", .{ n, util.nowSeconds(io), @tagName(new.kind) });
    try util.jsonString(&out, a, new.name);
    try out.print(a, ",\"action\":\"{s}\"", .{@tagName(new.action)});
    if (new.of != 0) try out.print(a, ",\"of\":{d}", .{new.of});
    inline for (.{ "by", "run" }) |k| {
        try out.appendSlice(a, ",\"" ++ k ++ "\":");
        try util.jsonString(&out, a, @field(new, k));
    }
    try out.print(a, ",\"how\":\"{s}\",\"item\":{d},\"sha\":", .{ @tagName(new.how), new.item });
    try util.jsonString(&out, a, new.sha);
    try out.appendSlice(a, ",\"was\":");
    try util.jsonString(&out, a, new.was);
    try out.print(a, ",\"bytes\":{d},\"text\":", .{new.text.len});
    try util.jsonString(&out, a, text);
    try out.appendSlice(a, ",\"undo\":");
    try util.jsonString(&out, a, undo);
    try out.appendSlice(a, "}\n");
    try Io.Dir.cwd().createDirPath(io, state_dir);
    var f = try Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .read = true, .permissions = util.private_file });
    defer f.close(io);
    const end = try f.length(io);
    // after a line a stop cut short: on a line of its own all the same
    var last: [1]u8 = .{'\n'};
    if (end > 0) _ = try f.readPositionalAll(io, &last, end - 1);
    if (last[0] != '\n') try out.insert(a, 0, '\n');
    try f.writePositionalAll(io, out.items, end);
    return n;
}

/// Whether a line could be added now: the record opens for writing (made
/// when there is none). A change counted only by its line is made only
/// while this holds.
pub fn writable(io: Io, state_dir: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{c}changes", .{ state_dir, std.fs.path.sep }) catch return false;
    Io.Dir.cwd().createDirPath(io, state_dir) catch return false;
    var f = Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .permissions = util.private_file }) catch return false;
    f.close(io);
    return true;
}

/// The newest `limit` lines, newest first (0: all of them), each with when
/// it was taken back.
pub fn list(io: Io, a: Allocator, state_dir: []const u8, limit: usize) ![]Change {
    var back = try Back.open(io, a, try path(a, state_dir));
    defer back.close();
    var out: std.ArrayList(Change) = .empty;
    while (limit == 0 or out.items.len < limit) {
        try out.append(a, (try back.next()) orelse break);
    }
    return out.items;
}

/// Line `n`; null: there is none.
pub fn find(io: Io, a: Allocator, state_dir: []const u8, n: u64) !?Change {
    var back = try Back.open(io, a, try path(a, state_dir));
    defer back.close();
    while (try back.next()) |c| {
        if (c.n == n) return c;
        // numbered in the order written: it is not further back
        if (c.n < n) return null;
    }
    return null;
}

/// How many changes of `kind` allowed `how` were made at `since_s` or
/// later. One taken back since still counts: it was made. Read back until
/// a day before `since_s` (a clock set back a little is still counted).
pub fn countSince(io: Io, a: Allocator, state_dir: []const u8, kind: Kind, how: How, since_s: i64) !usize {
    var back = try Back.open(io, a, try path(a, state_dir));
    defer back.close();
    var n: usize = 0;
    while (try back.next()) |c| {
        if (c.at < since_s -| 86400) break;
        if (c.kind == kind and c.how == how and c.action != .undo and c.at >= since_s) n += 1;
    }
    return n;
}

/// The record read from its end a chunk at a time: its lines newest
/// first, each with when it was taken back (an undo is a line after the
/// one it takes back, so it is read first). A line that does not read (a
/// write cut short, or longer than any harness writes) is left out.
/// Strings point into `a`.
const Back = struct {
    io: Io,
    a: Allocator,
    file: ?Io.File,
    /// The file before `pos` is not read yet; `buf` holds what is read
    /// from there on and not yet given, up to the end of a line given.
    pos: u64,
    buf: std.ArrayList(u8) = .empty,
    /// The line being read is longer than `max_line`: it is dropped.
    skipping: bool = false,
    /// The undos read so far: the change each took back, its time and line.
    undos: std.AutoHashMapUnmanaged(u64, struct { at: i64, n: u64 }) = .empty,

    fn open(io: Io, a: Allocator, p: []const u8) !Back {
        const f = Io.Dir.cwd().openFile(io, p, .{}) catch |e| switch (e) {
            error.FileNotFound => return .{ .io = io, .a = a, .file = null, .pos = 0 },
            else => return e,
        };
        errdefer f.close(io);
        return .{ .io = io, .a = a, .file = f, .pos = try f.length(io) };
    }

    fn close(b: *Back) void {
        if (b.file) |f| f.close(b.io);
        b.file = null;
    }

    /// The next line back as a change; null: the start of the file.
    fn next(b: *Back) !?Change {
        while (try b.line()) |l| {
            var c = parse(b.a, l) orelse continue;
            if (c.action == .undo) {
                if (c.of != 0) {
                    // the newest undo of a change says when it was taken back
                    const got = try b.undos.getOrPut(b.a, c.of);
                    if (!got.found_existing) got.value_ptr.* = .{ .at = c.at, .n = c.n };
                }
            } else if (b.undos.get(c.n)) |u| {
                c.undone_at = u.at;
                c.undone_by = u.n;
            }
            return c;
        }
        return null;
    }

    /// The next line back, without its newline, in `a`; null: none left.
    fn line(b: *Back) !?[]const u8 {
        while (true) {
            if (std.mem.lastIndexOfScalar(u8, b.buf.items, '\n')) |i| {
                const l = try b.a.dupe(u8, b.buf.items[i + 1 ..]);
                b.buf.shrinkRetainingCapacity(i);
                if (b.skipping) {
                    b.skipping = false;
                    continue;
                }
                return l;
            }
            if (b.pos == 0) {
                if (b.buf.items.len == 0 and !b.skipping) return null;
                const l = try b.a.dupe(u8, b.buf.items);
                b.buf.clearRetainingCapacity();
                if (b.skipping) {
                    b.skipping = false;
                    return null;
                }
                return l;
            }
            // too long a line: what is read of it goes, the rest is dropped as read
            if (b.buf.items.len > max_line) {
                b.skipping = true;
                b.buf.clearRetainingCapacity();
            }
            const n: usize = @intCast(@min(chunk, b.pos));
            b.pos -= n;
            const at = b.buf.items.len;
            try b.buf.resize(b.a, at + n);
            // the new chunk goes in front of what is there
            std.mem.copyBackwards(u8, b.buf.items[n..], b.buf.items[0..at]);
            const got = try b.file.?.readPositionalAll(b.io, b.buf.items[0..n], b.pos);
            if (got != n) return error.EndOfStream;
        }
    }
};

/// A line of the record as a change (without when it was taken back);
/// null: it does not read.
fn parse(a: Allocator, l: []const u8) ?Change {
    if (l.len == 0) return null;
    const v = jv.parse(a, l) orelse return null;
    const n = jv.int(jv.get(v, "n")) orelse return null;
    if (n <= 0) return null;
    const s = struct {
        fn of(val: ?jv.Value, key: []const u8) []const u8 {
            return jv.str(jv.get(val, key)) orelse "";
        }
        fn num(val: ?jv.Value, key: []const u8) u64 {
            return @intCast(@max(0, jv.int(jv.get(val, key)) orelse 0));
        }
    };
    return .{
        .n = @intCast(n),
        .at = jv.int(jv.get(v, "at")) orelse 0,
        .kind = std.meta.stringToEnum(Kind, s.of(v, "kind")) orelse return null,
        .name = s.of(v, "name"),
        .action = std.meta.stringToEnum(Action, s.of(v, "action")) orelse return null,
        .by = s.of(v, "by"),
        .run = s.of(v, "run"),
        .how = std.meta.stringToEnum(How, s.of(v, "how")) orelse return null,
        .item = s.num(v, "item"),
        .text = s.of(v, "text"),
        .bytes = @intCast(s.num(v, "bytes")),
        .undo = s.of(v, "undo"),
        .sha = s.of(v, "sha"),
        .was = s.of(v, "was"),
        .of = s.num(v, "of"),
    };
}

/// "2026-12-08 14:02" of `secs`, the owner's time (`zone`).
fn stamp(buf: *[20]u8, secs: i64, zone: zones.Zone) []const u8 {
    _ = util.isoTime(buf, zone.local(secs));
    buf[10] = ' ';
    return buf[0..16];
}

fn kindWord(k: Kind) []const u8 {
    return switch (k) {
        .agent => "definition",
        .env => "environment",
        else => @tagName(k),
    };
}

/// What happened, as a sentence without its time: "main added trigger btc
/// (you allowed it)", "You undid change 14 (trigger btc)".
pub fn said(a: Allocator, c: Change) ![]const u8 {
    const who = if (std.mem.startsWith(u8, c.by, "agent:")) c.by["agent:".len..] else if (std.mem.eql(u8, c.by, "owner")) "You" else c.by;
    if (c.action == .undo) return std.fmt.allocPrint(a, "{s} undid change {d} ({s} {s})", .{ who, c.of, kindWord(c.kind), c.name });
    const verb = switch (c.action) {
        .add => "added",
        .change => "changed",
        .rm => "removed",
        .note => "wrote a note on",
        .undo => unreachable,
    };
    const how = switch (c.how) {
        .asked => "you allowed it",
        .standing => "your standing permission",
        .owner => "",
        .allowed => "not asked",
    };
    return std.fmt.allocPrint(a, "{s} {s} {s} {s}{s}{s}{s}", .{ who, verb, kindWord(c.kind), c.name, if (how.len > 0) " (" else "", how, if (how.len > 0) ")" else "" });
}

/// One line of the list: its number, its time, what happened, and what can
/// be done about it.
pub fn line(a: Allocator, c: Change, zone: zones.Zone) ![]const u8 {
    var tb: [20]u8 = undefined;
    var ub: [20]u8 = undefined;
    const then = stamp(&tb, c.at, zone);
    const tail = if (c.undone_at != 0)
        try std.fmt.allocPrint(a, " Undone {s} (change {d}).", .{ stamp(&ub, c.undone_at, zone), c.undone_by })
    else if (c.undoable())
        try std.fmt.allocPrint(a, " /change undo {d} undoes it.", .{c.n})
    else
        "";
    return std.fmt.allocPrint(a, "{d}  {s}  {s}.{s}", .{ c.n, then, try said(a, c), tail });
}

/// The list as `/changes` and `harness changes` show it, newest first.
pub fn listText(a: Allocator, all: []const Change, zone: zones.Zone) ![]const u8 {
    if (all.len == 0) return "Nothing in the record yet. It lists what the agent's own tools change about its setup: triggers, skills, definitions, workflows, apps, environments, goals and the tools it wrote.";
    var out: std.ArrayList(u8) = .empty;
    for (all) |c| try out.print(a, "{s}\n", .{try line(a, c, zone)});
    return out.items;
}

/// One change in full, as `/change N` shows it: its line, its run, what was
/// written (`text`: as kept, or masked again by the caller) and how to take
/// it back.
pub fn oneText(a: Allocator, c: Change, text: []const u8, zone: zones.Zone) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try line(a, c, zone));
    if (c.run.len > 0) try out.print(a, "\nRun: {s}", .{c.run});
    if (c.item != 0) try out.print(a, "\nItem: {d}", .{c.item});
    if (text.len > 0) {
        if (c.bytes > max_text)
            try out.print(a, "\nWhat was written (the first 4 KB of {d} bytes):\n{s}", .{ c.bytes, text })
        else
            try out.print(a, "\nWhat was written:\n{s}", .{text});
    }
    if (c.action != .undo and c.undone_at == 0 and !c.undoable())
        try out.print(a, "\n{s}", .{if (c.undo.len > 0) c.undo else "harness can't take this one back."});
    return out.items;
}

const t = std.testing;

const Tmp = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    dir: []const u8 = "",

    fn init(x: *Tmp) !void {
        x.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator) };
        x.dir = try x.tmp.dir.realPathFileAlloc(t.io, ".", x.arena.allocator());
    }

    fn deinit(x: *Tmp) void {
        x.arena.deinit();
        x.tmp.cleanup();
    }
};

test "changes_are_kept_a_line_each_numbered_and_listed_newest_first" {
    var x: Tmp = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    try t.expectEqual(0, (try list(t.io, a, x.dir, 0)).len);
    try t.expectEqual(1, try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "btc", .action = .add, .by = "agent:main", .run = "chat/12", .how = .asked, .item = 41, .text = "[btc]\nsearch = \"bitcoin\"\n", .sha = &shaHex("x") }));
    try t.expectEqual(2, try add(t.io, a, x.dir, .{ .kind = .env, .name = "box", .action = .change, .by = "agent:main", .how = .asked, .item = 42, .text = "kind = sandbox", .undo = "By hand: edit [box] in environments.ini, then /reload." }));
    const all = try list(t.io, a, x.dir, 0);
    try t.expectEqual(2, all.len);
    try t.expectEqual(2, all[0].n);
    try t.expectEqualStrings("box", all[0].name);
    try t.expectEqualStrings("[btc]\nsearch = \"bitcoin\"\n", all[1].text);
    try t.expectEqualStrings("chat/12", all[1].run);
    try t.expectEqual(41, all[1].item);
    try t.expect(all[1].undoable());
    try t.expect(!all[0].undoable());
    try t.expectEqual(1, (try list(t.io, a, x.dir, 1)).len);
    try t.expectEqual(2, (try list(t.io, a, x.dir, 1))[0].n);
    try t.expectEqualStrings("btc", (try find(t.io, a, x.dir, 1)).?.name);
    try t.expect((try find(t.io, a, x.dir, 3)) == null);
    // the file: one JSON object a line, as written
    const file = try Io.Dir.cwd().readFileAlloc(t.io, try path(a, x.dir), a, .unlimited);
    try t.expect(std.mem.startsWith(u8, file, "{\"n\":1,\"at\":"));
    try t.expect(std.mem.indexOf(u8, file, ",\"kind\":\"trigger\",\"name\":\"btc\",\"action\":\"add\",\"by\":\"agent:main\",\"run\":\"chat/12\",\"how\":\"asked\",\"item\":41,\"sha\":\"") != null);
    try t.expectEqual(2, std.mem.count(u8, file, "\n"));
    // a line a stop cut short is left out, and the next one still reads
    var f = try Io.Dir.cwd().openFile(t.io, try path(a, x.dir), .{ .mode = .read_write });
    try f.writePositionalAll(t.io, "{\"n\":3,\"at\":1,\"kind\":\"skill\",\"na", file.len);
    f.close(t.io);
    try t.expectEqual(3, try add(t.io, a, x.dir, .{ .kind = .skill, .name = "s", .action = .add, .by = "agent:main" }));
    const after = try list(t.io, a, x.dir, 0);
    try t.expectEqual(3, after.len);
    try t.expectEqualStrings("s", after[0].name);
}

test "changes_undone_are_marked_by_the_undos_own_line_and_nothing_is_rewritten" {
    var x: Tmp = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    _ = try add(t.io, a, x.dir, .{ .kind = .skill, .name = "deploy", .action = .add, .by = "agent:main", .item = 3, .text = "---\nname: deploy\n", .sha = &shaHex("s") });
    const before = try Io.Dir.cwd().readFileAlloc(t.io, try path(a, x.dir), a, .unlimited);
    try t.expectEqual(2, try add(t.io, a, x.dir, .{ .kind = .skill, .name = "deploy", .action = .undo, .of = 1, .by = "owner", .how = .owner }));
    const after = try Io.Dir.cwd().readFileAlloc(t.io, try path(a, x.dir), a, .unlimited);
    // the first line is as it was; the undo is a line after it
    try t.expect(std.mem.startsWith(u8, after, before));
    try t.expect(std.mem.indexOf(u8, after[before.len..], "\"action\":\"undo\",\"of\":1,\"by\":\"owner\"") != null);
    const all = try list(t.io, a, x.dir, 0);
    try t.expectEqual(2, all[1].undone_by);
    try t.expect(all[1].undone_at != 0);
    try t.expect(!all[1].undoable());
    try t.expect(!all[0].undoable());
    try t.expectEqualStrings("You undid change 1 (skill deploy)", try said(a, all[0]));
    try t.expectEqualStrings("main added skill deploy (you allowed it)", try said(a, all[1]));
    const shown = try listText(a, all, .{ .fixed = 60 });
    try t.expect(std.mem.indexOf(u8, shown, "  main added skill deploy (you allowed it). Undone ") != null);
    try t.expect(std.mem.indexOf(u8, shown, " (change 2).\n") != null);
    try t.expect(std.mem.indexOf(u8, shown, "/change undo") == null);
}

test "a_changes_line_goes_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c: Change = .{ .n = 4, .at = util.parseIso("2026-07-09T22:30:00Z").?, .kind = .workflow, .name = "w", .action = .add, .by = "agent:main", .undone_at = util.parseIso("2026-12-10T08:00:00Z").?, .undone_by = 5 };
    const got = try line(a, c, zones.warsaw);
    try t.expect(std.mem.startsWith(u8, got, "4  2026-07-10 00:30  "));
    try t.expect(std.mem.endsWith(u8, got, " Undone 2026-12-10 09:00 (change 5)."));
}

test "changes_text_is_masked_and_cut_to_4_kb_saying_how_long_it_was" {
    var x: Tmp = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    const secrets = [_]scrub.Secret{.{ .name = "api-key", .value = "sk-test-0123456789abcdef" }};
    const long = try a.alloc(u8, 5033);
    @memset(long, 'y');
    @memcpy(long[0..33], "token = sk-test-0123456789abcdef\n");
    _ = try add(t.io, a, x.dir, .{ .kind = .workflow, .name = "w", .action = .add, .by = "agent:main", .text = long, .undo = "/workflow rm w removes it.", .secrets = &secrets });
    const file = try Io.Dir.cwd().readFileAlloc(t.io, try path(a, x.dir), a, .unlimited);
    try t.expect(std.mem.indexOf(u8, file, "sk-test-0123456789abcdef") == null);
    try t.expect(std.mem.indexOf(u8, file, "token = [secret:api-key]") != null);
    const c = (try find(t.io, a, x.dir, 1)).?;
    try t.expectEqual(long.len, c.bytes);
    try t.expect(c.text.len < long.len);
    const one = try oneText(a, c, c.text, .{ .fixed = 0 });
    try t.expect(std.mem.indexOf(u8, one, try std.fmt.allocPrint(a, "What was written (the first 4 KB of {d} bytes):\ntoken = [secret:api-key]\n", .{long.len})) != null);
    // no undo is offered: the line says how to do it by hand
    try t.expect(std.mem.endsWith(u8, one, "\n/workflow rm w removes it."));
    try t.expect(std.mem.indexOf(u8, try line(a, c, .{ .fixed = 0 }), "/change undo") == null);
}

test "changes_past_the_read_limit_are_still_added_numbered_listed_and_counted" {
    var x: Tmp = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    // a chunk smaller than a line: the record is read from its end in
    // pieces, never whole
    const was = .{ chunk, max_line };
    defer {
        chunk = was[0];
        max_line = was[1];
    }
    chunk = 256;
    max_line = 4096;
    const filler = try a.alloc(u8, 300);
    @memset(filler, 'z');
    var n: u64 = 0;
    while (n < 40) {
        n = try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "t", .action = .add, .by = "agent:main", .how = .standing, .text = filler, .sha = &shaHex("x") });
    }
    const file = try Io.Dir.cwd().readFileAlloc(t.io, try path(a, x.dir), a, .unlimited);
    try t.expect(file.len > 40 * chunk);
    try t.expectEqual(40, std.mem.count(u8, file, "\n"));
    try t.expectEqual(40, try countSince(t.io, a, x.dir, .trigger, .standing, util.nowSeconds(t.io) - 60));
    // a line longer than any harness writes, and one a stop cut short, are
    // left out, and the numbers go on
    var f = try Io.Dir.cwd().openFile(t.io, try path(a, x.dir), .{ .mode = .read_write });
    const huge = try a.alloc(u8, max_line + 10);
    @memset(huge, 'q');
    huge[huge.len - 1] = '\n';
    try f.writePositionalAll(t.io, huge, file.len);
    try f.writePositionalAll(t.io, "{\"n\":77,\"at\":1,\"ki", file.len + huge.len);
    f.close(t.io);
    try t.expectEqual(41, try add(t.io, a, x.dir, .{ .kind = .skill, .name = "s", .action = .add, .by = "agent:main" }));
    try t.expectEqual(40, (try list(t.io, a, x.dir, 2))[1].n);
    // the newest are listed, an undo of one of them marks it, and a
    // recent one is found with its undo
    try t.expectEqual(42, try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "t", .action = .undo, .of = 39, .by = "owner", .how = .owner }));
    const newest = try list(t.io, a, x.dir, 4);
    try t.expectEqual(4, newest.len);
    try t.expectEqual(42, newest[0].n);
    try t.expectEqual(39, newest[3].n);
    try t.expectEqual(42, newest[3].undone_by);
    try t.expectEqual(0, newest[2].undone_by);
    try t.expectEqual(42, (try find(t.io, a, x.dir, 39)).?.undone_by);
    try t.expectEqual(40, (try find(t.io, a, x.dir, 40)).?.n);
    try t.expect((try find(t.io, a, x.dir, 99)) == null);
    try t.expectEqual(1, (try find(t.io, a, x.dir, 1)).?.n);
    try t.expectEqual(42, (try list(t.io, a, x.dir, 0)).len);
}

test "changes_count_since_a_time_by_kind_and_how" {
    var x: Tmp = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    _ = try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "a", .action = .add, .by = "agent:main", .how = .standing });
    _ = try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "b", .action = .add, .by = "agent:main", .how = .asked, .item = 1 });
    _ = try add(t.io, a, x.dir, .{ .kind = .skill, .name = "c", .action = .add, .by = "agent:main", .how = .standing });
    _ = try add(t.io, a, x.dir, .{ .kind = .trigger, .name = "a", .action = .undo, .of = 1, .by = "owner", .how = .owner });
    const now = util.nowSeconds(t.io);
    try t.expectEqual(1, try countSince(t.io, a, x.dir, .trigger, .standing, now - 60));
    try t.expectEqual(1, try countSince(t.io, a, x.dir, .trigger, .asked, 0));
    try t.expectEqual(1, try countSince(t.io, a, x.dir, .skill, .standing, 0));
    try t.expectEqual(0, try countSince(t.io, a, x.dir, .trigger, .standing, now + 60));
    try t.expectEqual(0, try countSince(t.io, a, x.dir, .trigger, .owner, 0));
    try t.expectEqual(0, try countSince(t.io, a, x.dir, .goal, .standing, 0));
}
