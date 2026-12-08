//! The record of self-changes: what the agent's own tools changed about
//! the setup (a trigger, a skill, a definition, a workflow, an app, an
//! environment, a goal, a tool), when, how it was allowed, and how to take
//! it back. `state/changes`: one JSON object a line, only ever added to.
//! An undo is a line of its own that names the change it took back (`of`);
//! no line is rewritten or removed. What the owner changes with their own
//! commands is not here: this is the agent's record.
const std = @import("std");
const util = @import("util.zig");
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
/// The record read whole, at most.
const max_file = 64 << 20;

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
    const before = try readAll(io, a, p);
    const n = if (before.len > 0) before[before.len - 1].n + 1 else 1;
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

/// The newest `limit` lines, newest first (0: all of them), each with when
/// it was taken back.
pub fn list(io: Io, a: Allocator, state_dir: []const u8, limit: usize) ![]Change {
    const all = try readAll(io, a, try path(a, state_dir));
    const from = if (limit == 0 or all.len <= limit) 0 else all.len - limit;
    const out = try a.alloc(Change, all.len - from);
    for (out, 0..) |*o, i| o.* = all[all.len - 1 - i];
    return out;
}

/// Line `n`; null: there is none.
pub fn find(io: Io, a: Allocator, state_dir: []const u8, n: u64) !?Change {
    for (try readAll(io, a, try path(a, state_dir))) |c| if (c.n == n) return c;
    return null;
}

/// How many changes of `kind` allowed `how` were made at `since_s` or
/// later. One taken back since still counts: it was made.
pub fn countSince(io: Io, a: Allocator, state_dir: []const u8, kind: Kind, how: How, since_s: i64) !usize {
    var n: usize = 0;
    for (try readAll(io, a, try path(a, state_dir))) |c| {
        if (c.kind == kind and c.how == how and c.action != .undo and c.at >= since_s) n += 1;
    }
    return n;
}

/// Every line, oldest first, each with its undo's time. A line that does
/// not read (a write cut short) is left out.
fn readAll(io: Io, a: Allocator, p: []const u8) ![]Change {
    const text = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_file)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    var out: std.ArrayList(Change) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        const v = jv.parse(a, l) orelse continue;
        const n = jv.int(jv.get(v, "n")) orelse continue;
        if (n <= 0) continue;
        const s = struct {
            fn of(val: ?jv.Value, key: []const u8) []const u8 {
                return jv.str(jv.get(val, key)) orelse "";
            }
            fn num(val: ?jv.Value, key: []const u8) u64 {
                return @intCast(@max(0, jv.int(jv.get(val, key)) orelse 0));
            }
        };
        try out.append(a, .{
            .n = @intCast(n),
            .at = jv.int(jv.get(v, "at")) orelse 0,
            .kind = std.meta.stringToEnum(Kind, s.of(v, "kind")) orelse continue,
            .name = s.of(v, "name"),
            .action = std.meta.stringToEnum(Action, s.of(v, "action")) orelse continue,
            .by = s.of(v, "by"),
            .run = s.of(v, "run"),
            .how = std.meta.stringToEnum(How, s.of(v, "how")) orelse continue,
            .item = s.num(v, "item"),
            .text = s.of(v, "text"),
            .bytes = @intCast(s.num(v, "bytes")),
            .undo = s.of(v, "undo"),
            .sha = s.of(v, "sha"),
            .was = s.of(v, "was"),
            .of = s.num(v, "of"),
        });
    }
    for (out.items) |u| {
        if (u.action != .undo or u.of == 0) continue;
        for (out.items) |*c| if (c.n == u.of and c.action != .undo) {
            c.undone_at = u.at;
            c.undone_by = u.n;
        };
    }
    return out.items;
}

/// "2026-12-08 14:02", `utc_offset` minutes from UTC.
fn stamp(buf: *[20]u8, secs: i64, utc_offset: i32) []const u8 {
    _ = util.isoTime(buf, secs + @as(i64, utc_offset) * 60);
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
/// (you allowed it)", "You took back change 14 (trigger btc)".
pub fn said(a: Allocator, c: Change) ![]const u8 {
    const who = if (std.mem.startsWith(u8, c.by, "agent:")) c.by["agent:".len..] else if (std.mem.eql(u8, c.by, "owner")) "You" else c.by;
    if (c.action == .undo) return std.fmt.allocPrint(a, "{s} took back change {d} ({s} {s})", .{ who, c.of, kindWord(c.kind), c.name });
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
pub fn line(a: Allocator, c: Change, utc_offset: i32) ![]const u8 {
    var tb: [20]u8 = undefined;
    var ub: [20]u8 = undefined;
    const then = stamp(&tb, c.at, utc_offset);
    const tail = if (c.undone_at != 0)
        try std.fmt.allocPrint(a, " Taken back {s} (change {d}).", .{ stamp(&ub, c.undone_at, utc_offset), c.undone_by })
    else if (c.undoable())
        try std.fmt.allocPrint(a, " /change undo {d} takes it back.", .{c.n})
    else
        "";
    return std.fmt.allocPrint(a, "{d}  {s}  {s}.{s}", .{ c.n, then, try said(a, c), tail });
}

/// The list as `/changes` and `harness changes` show it, newest first.
pub fn listText(a: Allocator, all: []const Change, utc_offset: i32) ![]const u8 {
    if (all.len == 0) return "Nothing in the record yet. It lists what the agent's own tools change about its setup: triggers, skills, definitions, workflows, apps, environments, goals and the tools it wrote.";
    var out: std.ArrayList(u8) = .empty;
    for (all) |c| try out.print(a, "{s}\n", .{try line(a, c, utc_offset)});
    return out.items;
}

/// One change in full, as `/change N` shows it: its line, its run, what was
/// written (`text`: as kept, or masked again by the caller) and how to take
/// it back.
pub fn oneText(a: Allocator, c: Change, text: []const u8, utc_offset: i32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try line(a, c, utc_offset));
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
    try t.expectEqualStrings("You took back change 1 (skill deploy)", try said(a, all[0]));
    try t.expectEqualStrings("main added skill deploy (you allowed it)", try said(a, all[1]));
    const shown = try listText(a, all, 60);
    try t.expect(std.mem.indexOf(u8, shown, "  main added skill deploy (you allowed it). Taken back ") != null);
    try t.expect(std.mem.indexOf(u8, shown, " (change 2).\n") != null);
    try t.expect(std.mem.indexOf(u8, shown, "/change undo") == null);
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
    const one = try oneText(a, c, c.text, 0);
    try t.expect(std.mem.indexOf(u8, one, try std.fmt.allocPrint(a, "What was written (the first 4 KB of {d} bytes):\ntoken = [secret:api-key]\n", .{long.len})) != null);
    // no undo is offered: the line says how to do it by hand
    try t.expect(std.mem.endsWith(u8, one, "\n/workflow rm w removes it."));
    try t.expect(std.mem.indexOf(u8, try line(a, c, 0), "/change undo") == null);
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
