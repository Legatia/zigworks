//! Goals (goals.ini): what the owner wants reached over days. Harness
//! runs the agent on each goal on a schedule, and the agent keeps notes
//! between the runs. This file reads goals.ini, keeps a goal's state and
//! its notes (`state/goals/NAME/`), says when a goal is due and writes a
//! run's input. core.zig starts the runs; agent.zig has the `goal` tool.
const std = @import("std");
const ini = @import("ini.zig");
const config = @import("config.zig");
const triggers = @import("triggers.zig");
const agents = @import("agents.zig");
const conversations = @import("conversations.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const zones = @import("zones.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The most goals goals.ini holds.
pub const max_goals = 20;
/// The least `every` takes, in seconds.
pub const min_every_s = 3600;
/// The longest a goal's own words are, in bytes.
pub const max_goal_text = 2000;
/// The longest one note is, and the line that ends a goal.
pub const max_note = 2000;
pub const max_done = 500;
/// How much of a goal's notes is kept (the file's size): the oldest go
/// first.
pub const max_notes = 16 * 1024;
/// Runs in a row that may fail before the goal is paused.
pub const max_fails = 5;
/// The longest section the `goal` tool's `add` takes.
pub const max_section = 4096;

pub const Goal = struct {
    name: []const u8,
    /// What is wanted, in words.
    goal: []const u8,
    /// Seconds between runs; null with `at`.
    every_s: ?u32 = null,
    /// Minutes after midnight, the owner's time.
    at: ?u16 = null,
    /// Bit 0 Monday … bit 6 Sunday (with `at`).
    days: u7 = 0x7f,
    /// `until = 2027-01-31`: the last day it runs (the owner's time), as
    /// days since 1970; null: no end.
    until: ?i64 = null,
    /// The definition its runs are of.
    agent: []const u8 = "main",
    /// What its runs may use, within its definition's tools; null: all.
    tools: ?[]const []const u8 = null,
    /// The conversation it posts to.
    to: []const u8 = "main",
    /// "added by agent:main 2026-12-08 (item 41)": the comment right above
    /// its header.
    added: []const u8 = "",
    /// Its lines in the file (the mark above its header included), 1-based.
    first: usize = 0,
    last: usize = 0,

    /// A copy whose every slice is in `a`.
    pub fn clone(g: Goal, a: Allocator) !Goal {
        var o = g;
        inline for (.{ "name", "goal", "agent", "to", "added" }) |f| @field(o, f) = try a.dupe(u8, @field(g, f));
        if (g.tools) |tl| {
            const list = try a.alloc([]const u8, tl.len);
            for (tl, list) |x, *l| l.* = try a.dupe(u8, x);
            o.tools = list;
        }
        return o;
    }
};

/// Where the file does not read: its line and why.
pub const Diag = struct { line: usize = 0, why: []const u8 = "" };
pub const Error = error{ BadGoal, OutOfMemory };

fn bad(diag: *Diag, n: usize, why: []const u8) Error {
    diag.* = .{ .line = n, .why = why };
    return error.BadGoal;
}

/// The name rule: a trigger's (1 to 64 of a-z, 0-9, `-` and `_`, none of
/// the commands' words), and not `note`, `done` or `day` (the day's count
/// over all goals was `state/goals/day`, beside the goals' folders).
pub fn validName(name: []const u8) bool {
    if (!triggers.validName(name)) return false;
    for ([_][]const u8{ "note", "done", "day" }) |w| if (std.mem.eql(u8, name, w)) return false;
    return true;
}

const name_rule = "a goal's name takes 1 to 64 of a-z, 0-9, - and _, starting with a letter or digit, and is none of add, rm, pause, resume, run, test, list, show, note, done and day";
const keys_why = "a goal takes goal, every or at (with days), until, agent, tools and to";

/// The mark of a comment line "; added by …" (from "added by"); "" for
/// any other line.
fn addedBy(raw: []const u8) []const u8 {
    const whole = std.mem.trim(u8, raw, " \t\r");
    if (!ini.isComment(whole)) return "";
    const c = std.mem.trim(u8, whole[1..], " \t");
    return if (std.mem.startsWith(u8, c, "added by ")) c else "";
}

/// Reads goals.ini: a section a goal. A comment is a whole line starting
/// with `;` or `#`, so a goal's words keep both. The goals point into
/// `text`: it must live as long as they do.
pub fn parse(a: Allocator, text: []const u8, diag: *Diag) Error![]Goal {
    var out: std.ArrayList(Goal) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    var head: usize = 0;
    var r: ini.Reader = .init(text, .{ .comments = .whole_line });
    while (true) {
        const item = (r.next() catch return bad(diag, r.line, r.problem.why())) orelse break;
        const e = switch (item) {
            .header => |h| {
                if (out.items.len > 0) try finish(&out.items[out.items.len - 1], head, diag);
                if (!validName(h.section)) return bad(diag, h.line, name_rule);
                for (out.items) |g| if (std.mem.eql(u8, g.name, h.section)) return bad(diag, h.line, "this name is used already");
                if (out.items.len >= max_goals) return bad(diag, h.line, "goals.ini holds at most 20 goals");
                const mark = addedBy(r.before);
                try out.append(a, .{ .name = h.section, .goal = "", .added = mark, .first = if (mark.len > 0) h.line - 1 else h.line, .last = h.line });
                head = h.line;
                seen.clearRetainingCapacity();
                continue;
            },
            .entry => |en| en,
        };
        if (out.items.len == 0) return bad(diag, e.line, "a key = value line before the first [NAME]");
        const g = &out.items[out.items.len - 1];
        g.last = e.line;
        for (seen.items) |k| if (std.mem.eql(u8, k, e.key)) return bad(diag, e.line, "this key is there already");
        try seen.append(a, e.key);
        const eql = std.mem.eql;
        const v = e.value;
        if (eql(u8, e.key, "goal")) {
            if (v.len == 0) return bad(diag, e.line, "goal needs its words: what you want reached");
            if (v.len > max_goal_text) return bad(diag, e.line, "a goal's words are at most 2000 bytes");
            g.goal = v;
        } else if (eql(u8, e.key, "every")) {
            const s = triggers.parseDuration(v) orelse return bad(diag, e.line, "every is like 1h, 6h or 1d, at least 1h");
            if (s < min_every_s) return bad(diag, e.line, "every is at least 1h");
            g.every_s = s;
        } else if (eql(u8, e.key, "at")) {
            g.at = config.parseClock(v) catch return bad(diag, e.line, "at is HH:MM");
        } else if (eql(u8, e.key, "days")) {
            g.days = config.parseDays(v) catch return bad(diag, e.line, "days are mon, tue, wed, thu, fri, sat, sun, separated by commas");
        } else if (eql(u8, e.key, "until")) {
            g.until = triggers.parseDate(v) orelse return bad(diag, e.line, "until is a day, like 2027-01-31: the last day it runs");
        } else if (eql(u8, e.key, "agent")) {
            if (!agents.validName(v)) return bad(diag, e.line, "agent names a definition: a-z, 0-9 and -");
            g.agent = v;
        } else if (eql(u8, e.key, "tools")) {
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \t");
                if (!triggers.toolName(name)) return bad(diag, e.line, "tools are tool names, SERVER/TOOL or SERVER/*, separated by commas");
                try list.append(a, name);
            }
            g.tools = list.items;
        } else if (eql(u8, e.key, "to")) {
            if (!conversations.validName(v)) return bad(diag, e.line, "to names a conversation: a-z, 0-9, - and _");
            g.to = v;
        } else return bad(diag, e.line, keys_why);
    }
    if (out.items.len > 0) try finish(&out.items[out.items.len - 1], head, diag);
    return out.items;
}

/// A section read whole: what it must have, and its timing's default (a
/// day between runs).
fn finish(g: *Goal, head: usize, diag: *Diag) Error!void {
    if (g.goal.len == 0) return bad(diag, head, "a goal needs goal = what you want reached");
    if (g.every_s != null and g.at != null) return bad(diag, head, "every or at, not both");
    if (g.days != 0x7f and g.at == null) return bad(diag, head, "days goes with at");
    if (g.every_s == null and g.at == null) g.every_s = 86400;
}

/// What is wrong with a goals.ini, as /reload and `harness doctor` say
/// it; null when it reads.
pub fn problem(a: Allocator, name: []const u8, text: []const u8) !?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var d: Diag = .{};
    if (parse(scratch.allocator(), text, &d)) |_| return null else |e| if (e == error.OutOfMemory) return e;
    return try triggers.lineProblem(a, name, text, .{ .line = d.line, .why = d.why });
}

/// "every 1 day", "at 09:00 on mon, fri".
pub fn whenText(a: Allocator, g: Goal) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (g.at) |m| try out.print(a, "at {d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) else try out.print(a, "every {s}", .{try triggers.fmtDuration(a, g.every_s orelse 86400)});
    if (g.days != 0x7f) {
        try out.appendSlice(a, " on ");
        var first = true;
        for (config.day_names, 0..) |d, i| if (g.days & (@as(u7, 1) << @intCast(i)) != 0) {
            try out.print(a, "{s}{s}", .{ if (first) "" else ", ", d });
            first = false;
        };
    }
    return out.items;
}

/// "2027-01-31" for days since 1970.
pub fn dayText(buf: *[10]u8, day: i64) []const u8 {
    const c = util.civil(day);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(c.y)), c.m, c.d }) catch "";
}

/// Harness's reading of a goal, as a question and `/goal NAME` say it.
pub fn reading(a: Allocator, g: Goal) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "A run of {s} {s}", .{ g.agent, try whenText(a, g) });
    if (g.tools) |tl| try out.print(a, " with tools {s}", .{try std.mem.join(a, ", ", tl)}) else try out.appendSlice(a, " with all of its tools");
    var db: [10]u8 = undefined;
    if (g.until) |day| try out.print(a, ", until {s}", .{dayText(&db, day)});
    try out.appendSlice(a, ", nobody watching");
    if (!std.mem.eql(u8, g.to, "main")) try out.print(a, "; posts to {s}", .{g.to});
    // its own words last, as they are
    try out.print(a, ". The goal: {s}", .{util.cut(g.goal, 300)});
    if (g.goal.len > 300) try out.appendSlice(a, "…");
    return out.items;
}

/// A goal's lines in `text` as they are, from the mark above its header
/// to its last key (a line's `\r` left off).
pub fn sectionOf(a: Allocator, text: []const u8, g: Goal) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, ini.dropBom(text), '\n');
    var n: usize = 0;
    while (it.next()) |l| {
        n += 1;
        if (n < g.first or n > g.last) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, std.mem.trimEnd(u8, l, "\r"));
    }
    return out.items;
}

// ---- a goal's state ----

pub const Status = enum { active, paused, done };

pub const State = struct {
    status: Status = .active,
    /// Why it is paused, or the line that ended it.
    why: []const u8 = "",
    /// When its last run started; 0: it has not run.
    last: i64 = 0,
    /// How many runs it had, and how many in a row failed.
    runs: u32 = 0,
    fails: u32 = 0,
};

/// `state/goals/NAME`: a goal's state and notes.
pub const Dir = struct {
    io: Io,
    path: []const u8,

    fn file(d: Dir, a: Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ d.path, name });
    }

    /// The goal's state; one that is not there, or does not read, is a new
    /// goal's.
    pub fn loadState(d: Dir, a: Allocator) State {
        const text = Io.Dir.cwd().readFileAlloc(d.io, d.file(a, "state") catch return .{}, a, .limited(64 * 1024)) catch return .{};
        const v = jv.parse(a, text) orelse return .{};
        return .{
            .status = std.meta.stringToEnum(Status, jv.str(jv.get(v, "status")) orelse "") orelse .active,
            .why = jv.str(jv.get(v, "why")) orelse "",
            .last = jv.int(jv.get(v, "last")) orelse 0,
            .runs = @intCast(@max(0, @min(std.math.maxInt(u32), jv.int(jv.get(v, "runs")) orelse 0))),
            .fails = @intCast(@max(0, @min(std.math.maxInt(u32), jv.int(jv.get(v, "fails")) orelse 0))),
        };
    }

    pub fn saveState(d: Dir, a: Allocator, s: State) !void {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{{\"status\":\"{s}\",\"why\":", .{@tagName(s.status)});
        try util.jsonString(&out, a, s.why);
        try out.print(a, ",\"last\":{d},\"runs\":{d},\"fails\":{d}}}\n", .{ s.last, s.runs, s.fails });
        try Io.Dir.cwd().createDirPath(d.io, d.path);
        try util.writeReplace(d.io, try d.file(a, "state"), out.items);
    }

    /// The notes, oldest first. A line that does not read (a write cut
    /// short) is left out.
    pub fn notes(d: Dir, a: Allocator) ![]Note {
        const text = Io.Dir.cwd().readFileAlloc(d.io, try d.file(a, "notes"), a, .limited(4 * max_notes)) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        var out: std.ArrayList(Note) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            const v = jv.parse(a, l) orelse continue;
            try out.append(a, .{
                .at = jv.int(jv.get(v, "at")) orelse 0,
                .run = jv.str(jv.get(v, "run")) orelse "",
                .outside = jv.boolean(jv.get(v, "outside")) orelse false,
                .text = jv.str(jv.get(v, "text")) orelse continue,
            });
        }
        return out.items;
    }

    /// Adds `note` as the newest and keeps `max_notes` bytes of the file:
    /// the oldest notes go first. Returns how many went.
    pub fn addNote(d: Dir, a: Allocator, note: Note) !usize {
        if (note.text.len == 0 or note.text.len > max_note) return error.BadNote;
        const before = try d.notes(a);
        var lines: std.ArrayList([]const u8) = .empty;
        var total: usize = 0;
        for (before) |n| {
            const l = try noteLine(a, n);
            total += l.len;
            try lines.append(a, l);
        }
        const new = try noteLine(a, note);
        total += new.len;
        try lines.append(a, new);
        var dropped: usize = 0;
        while (total > max_notes and dropped + 1 < lines.items.len) : (dropped += 1) total -= lines.items[dropped].len;
        var out: std.ArrayList(u8) = .empty;
        for (lines.items[dropped..]) |l| try out.appendSlice(a, l);
        try Io.Dir.cwd().createDirPath(d.io, d.path);
        try util.writeReplace(d.io, try d.file(a, "notes"), out.items);
        return dropped;
    }

    /// Removes the goal's state and notes.
    pub fn remove(d: Dir) void {
        Io.Dir.cwd().deleteTree(d.io, d.path) catch {};
    }
};

/// What a run wrote for the runs after it.
pub const Note = struct {
    at: i64,
    /// The run that wrote it, as the log labels it ("goal zig-018/12").
    run: []const u8 = "",
    /// The run that wrote it had read outside text, or other text the
    /// owner did not type: a run that reads it starts as one that has.
    outside: bool = false,
    text: []const u8,
};

fn noteLine(a: Allocator, n: Note) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"at\":{d},\"run\":", .{n.at});
    try util.jsonString(&out, a, n.run);
    try out.print(a, ",\"outside\":{s},\"text\":", .{if (n.outside) "true" else "false"});
    try util.jsonString(&out, a, n.text);
    try out.appendSlice(a, "}\n");
    return out.items;
}

/// Whether one of `list` was written after text the owner did not type.
pub fn anyOutside(list: []const Note) bool {
    for (list) |n| if (n.outside) return true;
    return false;
}

/// "2026-12-08 14:02" of `secs`, the owner's time (`zone`).
fn stamp(buf: *[20]u8, secs: i64, zone: zones.Zone) []const u8 {
    _ = util.isoTime(buf, zone.local(secs));
    buf[10] = ' ';
    return buf[0..16];
}

/// The notes as a run's input and `/goal NAME` show them, oldest first,
/// each with its time and whether it was written after text the owner
/// did not type.
pub fn notesText(a: Allocator, list: []const Note, zone: zones.Zone) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list) |n| {
        var tb: [20]u8 = undefined;
        try out.print(a, "- {s}{s}: {s}\n", .{ stamp(&tb, n.at, zone), if (n.outside) " (written after reading text the owner did not type)" else "", n.text });
    }
    return out.items;
}

/// What a run of the goal is given: the goal, its notes, then what to do.
/// At most the goal's 2000 bytes, the notes' 16 KB and these lines.
pub fn runInput(a: Allocator, g: Goal, list: []const Note, zone: zones.Zone) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "The goal \"{s}\": {s}\n\n", .{ g.name, g.goal });
    if (list.len == 0) {
        try out.appendSlice(a, "You have no notes yet: this is its first run.\n");
    } else {
        try out.print(a, "Your notes from earlier runs, oldest first:\n{s}", .{try notesText(a, list, zone)});
    }
    try out.print(a, "\nDo the next step toward the goal now. Then call the goal tool with action note and name {s}: what you did and what comes next, in at most 2000 bytes (the next run reads only your notes). When the goal is reached, call it with action done and one line for the owner instead. Answer exactly NOTHING unless the owner should hear something now.", .{g.name});
    return out.items;
}

// ---- when a goal is due ----

pub const Due = enum {
    no,
    yes,
    /// Its `until` has passed: it is paused, and the owner told.
    past_until,
};

/// Whether an active goal runs at `now_s` (`zone`: the owner's
/// time). With `every`: at once when new, then that long after its
/// last run started. With `at`: from that minute on, on its days, once a
/// day.
pub fn due(g: Goal, s: State, now_s: i64, zone: zones.Zone) Due {
    if (s.status != .active) return .no;
    const local = zone.local(now_s);
    const today = @divFloor(local, 86400);
    if (g.until) |day| if (today > day) return .past_until;
    if (g.at) |at| {
        if (@divFloor(@mod(local, 86400), 60) < at) return .no;
        if (g.days & (@as(u7, 1) << util.weekday(today)) == 0) return .no;
        if (s.last != 0 and zone.day(s.last) >= today) return .no;
        return .yes;
    }
    if (s.last != 0 and now_s - s.last < (g.every_s orelse 86400)) return .no;
    return .yes;
}

// ---- the day's runs, over all goals ----

/// `state/goals-day`: the owner's day and how many goal runs it had.
pub const Day = struct { day: i64 = 0, runs: u32 = 0, told: bool = false };

pub fn loadDay(io: Io, a: Allocator, path: []const u8) Day {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096)) catch return .{};
    const v = jv.parse(a, text) orelse return .{};
    return .{
        .day = jv.int(jv.get(v, "day")) orelse 0,
        .runs = @intCast(@max(0, @min(std.math.maxInt(u32), jv.int(jv.get(v, "runs")) orelse 0))),
        .told = jv.boolean(jv.get(v, "told")) orelse false,
    };
}

pub fn saveDay(io: Io, a: Allocator, path: []const u8, d: Day) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse ".");
    try util.writeReplace(io, path, try std.fmt.allocPrint(a, "{{\"day\":{d},\"runs\":{d},\"told\":{s}}}\n", .{ d.day, d.runs, if (d.told) "true" else "false" }));
}

const t = std.testing;

fn parsed(a: Allocator, text: []const u8) ![]Goal {
    var d: Diag = .{};
    return parse(a, text, &d) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ d.line, d.why });
        return e;
    };
}

fn refused(a: Allocator, text: []const u8, line: usize, why: []const u8) !void {
    var d: Diag = .{};
    try t.expectError(error.BadGoal, parse(a, text, &d));
    try t.expectEqual(line, d.line);
    if (std.mem.indexOf(u8, d.why, why) == null) {
        std.debug.print("got: {s}\n", .{d.why});
        return error.TestUnexpectedResult;
    }
}

const example =
    \\[zig-018]
    \\goal = Keep me current on Zig 0.18: what changes; and what breaks my code. #1
    \\; at least 1h; or at = 09:00 (with days =)
    \\every = 1d
    \\; optional: paused after this day, the owner told
    \\until = 2027-01-31
    \\agent = main
    \\tools = search, fetch, read_file
    \\to = main
    \\
;

test "goals_ini_reads_a_goal_with_its_timing_and_its_words_whole" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(0, (try parsed(a, "")).len);
    try t.expectEqual(0, (try parsed(a, "; none yet\n")).len);
    const list = try parsed(a, example);
    try t.expectEqual(1, list.len);
    const g = list[0];
    try t.expectEqualStrings("zig-018", g.name);
    // `;` and `#` stay in its words
    try t.expectEqualStrings("Keep me current on Zig 0.18: what changes; and what breaks my code. #1", g.goal);
    try t.expectEqual(86400, g.every_s.?);
    try t.expectEqual(util.daysFromCivil(2027, 1, 31), g.until.?);
    try t.expectEqual(3, g.tools.?.len);
    try t.expectEqual(1, g.first);
    try t.expectEqual(9, g.last);
    try t.expectEqualStrings("A run of main every 1 day with tools search, fetch, read_file, until 2027-01-31, nobody watching. The goal: Keep me current on Zig 0.18: what changes; and what breaks my code. #1", try reading(a, g));
    // at with days; no timing at all is a day between runs
    const two = try parsed(a, "; added by agent:main 2026-12-08 (item 4)\n[a]\ngoal = One.\nat = 09:00\ndays = mon, fri\nto = work\n\n[b]\ngoal = Two.\n");
    try t.expectEqual(9 * 60, two[0].at.?);
    try t.expectEqual(null, two[0].every_s);
    try t.expectEqualStrings("added by agent:main 2026-12-08 (item 4)", two[0].added);
    try t.expectEqual(1, two[0].first);
    try t.expectEqual(6, two[0].last);
    try t.expectEqualStrings("; added by agent:main 2026-12-08 (item 4)\n[a]\ngoal = One.\nat = 09:00\ndays = mon, fri\nto = work", try sectionOf(a, "; added by agent:main 2026-12-08 (item 4)\r\n[a]\r\ngoal = One.\r\nat = 09:00\r\ndays = mon, fri\r\nto = work\r\n\r\n[b]\r\ngoal = Two.\r\n", two[0]));
    try t.expectEqualStrings("A run of main at 09:00 on mon, fri with all of its tools, nobody watching; posts to work. The goal: One.", try reading(a, two[0]));
    try t.expectEqual(86400, two[1].every_s.?);
    try t.expectEqualStrings("", two[1].added);
    const copy = try list[0].clone(a);
    try t.expectEqualStrings("fetch", copy.tools.?[1]);
}

test "goals_ini_names_the_line_that_does_not_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try refused(a, "goal = x\n", 1, "before the first [NAME]");
    try refused(a, "[Bad Name]\ngoal = x\n", 1, "a goal's name takes");
    try refused(a, "[note]\ngoal = x\n", 1, "a goal's name takes");
    try refused(a, "[add]\ngoal = x\n", 1, "a goal's name takes");
    // `day` is kept: the day's count over all goals was once state/goals/day
    try refused(a, "[day]\ngoal = x\n", 1, "a goal's name takes");
    try t.expect(!validName("day"));
    try refused(a, "[a]\nevery = 1d\n", 1, "a goal needs goal");
    try refused(a, "[a]\ngoal = x\n[b]\nevery = 1d\n", 3, "a goal needs goal");
    try refused(a, "[a]\ngoal = \n", 2, "goal needs its words");
    try refused(a, "[a]\ngoal = x\nevery = 30m\n", 3, "every is at least 1h");
    try refused(a, "[a]\ngoal = x\nevery = often\n", 3, "every is like 1h");
    try refused(a, "[a]\ngoal = x\nevery = 1d\nat = 09:00\n", 1, "every or at, not both");
    try refused(a, "[a]\ngoal = x\nevery = 1d\ndays = mon\n", 1, "days goes with at");
    try refused(a, "[a]\ngoal = x\nuntil = soon\n", 3, "until is a day");
    try refused(a, "[a]\ngoal = x\nuntil = 2027-02-30\n", 3, "until is a day");
    try refused(a, "[a]\ngoal = x\ngoal = y\n", 3, "this key is there already");
    try refused(a, "[a]\ngoal = x\n[a]\ngoal = y\n", 3, "this name is used already");
    try refused(a, "[a]\ngoal = x\ndo = y\n", 3, "a goal takes goal, every or at");
    try refused(a, "[a]\ngoal = x\nurgent = yes\n", 3, "a goal takes goal, every or at");
    try refused(a, "[a]\ngoal = x\ntools = a b\n", 3, "tools are tool names");
    try refused(a, "[a]\ngoal = x\nto = Family Chat\n", 3, "to names a conversation");
    try refused(a, "[a]\ngoal = x\nagent = Some One\n", 3, "agent names a definition");
    // its words are bounded
    const most: []const u8 = &@as([max_goal_text]u8, @splat('x'));
    try refused(a, try std.fmt.allocPrint(a, "[a]\ngoal = {s}x\n", .{most}), 2, "at most 2000 bytes");
    try t.expectEqual(1, (try parsed(a, try std.fmt.allocPrint(a, "[a]\ngoal = {s}\n", .{most}))).len);
    // twenty goals, no more
    var many: std.ArrayList(u8) = .empty;
    for (0..max_goals) |i| try many.print(a, "[g{d}]\ngoal = x\n", .{i});
    try t.expectEqual(max_goals, (try parsed(a, many.items)).len);
    try many.appendSlice(a, "[one-more]\ngoal = x\n");
    try refused(a, many.items, 2 * max_goals + 1, "at most 20 goals");
    try t.expectEqualStrings("goals.ini line 3 has an error: every = 30m (every is at least 1h)", (try problem(a, "goals.ini", "[a]\ngoal = x\nevery = 30m\n")).?);
    try t.expectEqual(null, try problem(a, "goals.ini", example));
}

test "a_goal_is_due_by_its_every_or_its_at_until_its_last_day" {
    const day0 = util.daysFromCivil(2026, 12, 7); // a Monday
    const midnight = day0 * 86400;
    const hourly: Goal = .{ .name = "a", .goal = "x", .every_s = 3600 };
    // new: at once; then an hour after its last run started
    try t.expectEqual(.yes, due(hourly, .{}, midnight, .{ .fixed = 0 }));
    try t.expectEqual(.no, due(hourly, .{ .last = midnight }, midnight + 3599, .{ .fixed = 0 }));
    try t.expectEqual(.yes, due(hourly, .{ .last = midnight }, midnight + 3600, .{ .fixed = 0 }));
    // paused or done: never
    try t.expectEqual(.no, due(hourly, .{ .status = .paused }, midnight, .{ .fixed = 0 }));
    try t.expectEqual(.no, due(hourly, .{ .status = .done }, midnight, .{ .fixed = 0 }));
    // at 09:00 on Mondays and Fridays, the owner's time, once a day
    const at: Goal = .{ .name = "a", .goal = "x", .at = 9 * 60, .days = 0b0010001 };
    try t.expectEqual(.no, due(at, .{}, midnight + 8 * 3600 + 59 * 60, .{ .fixed = 0 }));
    try t.expectEqual(.yes, due(at, .{}, midnight + 9 * 3600, .{ .fixed = 0 }));
    try t.expectEqual(.no, due(at, .{ .last = midnight + 9 * 3600 }, midnight + 10 * 3600, .{ .fixed = 0 }));
    try t.expectEqual(.no, due(at, .{}, midnight + 86400 + 9 * 3600, .{ .fixed = 0 }));
    try t.expectEqual(.yes, due(at, .{ .last = midnight + 9 * 3600 }, midnight + 4 * 86400 + 9 * 3600, .{ .fixed = 0 }));
    // an hour east of UTC, 09:00 comes an hour sooner
    try t.expectEqual(.yes, due(at, .{}, midnight + 8 * 3600, .{ .fixed = 60 }));
    // until: its last day still runs, the day after does not
    const ends: Goal = .{ .name = "a", .goal = "x", .every_s = 3600, .until = day0 };
    try t.expectEqual(.yes, due(ends, .{}, midnight + 86399, .{ .fixed = 0 }));
    try t.expectEqual(.past_until, due(ends, .{}, midnight + 86400, .{ .fixed = 0 }));
    try t.expectEqual(.no, due(ends, .{ .status = .paused }, midnight + 86400, .{ .fixed = 0 }));
}

test "a_goals_notes_and_its_last_run_go_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notes = [_]Note{
        .{ .at = util.parseIso("2026-07-10T08:00:00Z").?, .text = "In July." },
        .{ .at = util.parseIso("2026-12-10T08:00:00Z").?, .text = "In December." },
    };
    try t.expectEqualStrings("- 2026-07-10 10:00: In July.\n- 2026-12-10 09:00: In December.\n", try notesText(a, &notes, zones.warsaw));
    // 00:10 on the day the clocks go back: it ran today, also once the
    // offset is another
    const g: Goal = .{ .name = "a", .goal = "x", .at = 5 };
    const ran: State = .{ .last = util.parseIso("2026-10-24T22:10:00Z").? };
    try t.expectEqual(.no, due(g, ran, util.parseIso("2026-10-25T12:00:00Z").?, zones.warsaw));
    try t.expectEqual(.yes, due(g, ran, util.parseIso("2026-10-25T23:10:00Z").?, zones.warsaw));
    // 23:50 on the evening before they go forward: it ran yesterday
    const late: State = .{ .last = util.parseIso("2026-03-28T22:50:00Z").? };
    try t.expectEqual(.yes, due(.{ .name = "a", .goal = "x", .at = 23 * 60 + 45 }, late, util.parseIso("2026-03-29T21:50:00Z").?, zones.warsaw));
}

test "a_goals_notes_keep_16_kb_the_oldest_going_first_and_say_which_were_written_after_outside_text" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const d: Dir = .{ .io = t.io, .path = try std.fs.path.join(a, &.{ base, "goals", "zig" }) };
    try t.expectEqual(0, (try d.notes(a)).len);
    try t.expectEqual(0, try d.addNote(a, .{ .at = 1796738520, .run = "goal zig/3", .text = "Read the milestone.\nNext: the std.Io changes." }));
    try t.expectEqual(0, try d.addNote(a, .{ .at = 1796824920, .run = "goal zig/9", .outside = true, .text = "The \"release notes\" page lists 3 changes." }));
    const two = try d.notes(a);
    try t.expectEqual(2, two.len);
    try t.expectEqualStrings("goal zig/3", two[0].run);
    try t.expect(!two[0].outside and two[1].outside);
    try t.expect(anyOutside(two) and !anyOutside(two[0..1]));
    try t.expectEqualStrings("- 2026-12-08 14:02: Read the milestone.\nNext: the std.Io changes.\n- 2026-12-09 14:02 (written after reading text the owner did not type): The \"release notes\" page lists 3 changes.\n", try notesText(a, two, .{ .fixed = 0 }));
    // a note is bounded, and an empty one is none
    const big: []const u8 = &@as([max_note]u8, @splat('y'));
    try t.expectError(error.BadNote, d.addNote(a, .{ .at = 1, .text = try std.fmt.allocPrint(a, "{s}y", .{big}) }));
    try t.expectError(error.BadNote, d.addNote(a, .{ .at = 1, .text = "" }));
    try t.expectEqual(2, (try d.notes(a)).len);
    // past 16 KB the oldest go, whole, and the call says how many
    var dropped: usize = 0;
    for (0..12) |i| dropped += try d.addNote(a, .{ .at = @intCast(2000000000 + i), .run = "goal zig/20", .text = big });
    try t.expect(dropped >= 6);
    const kept = try d.notes(a);
    try t.expectEqual(14 - dropped, kept.len);
    try t.expectEqual(2000000011, kept[kept.len - 1].at);
    const size = (try Io.Dir.cwd().statFile(t.io, try std.fs.path.join(a, &.{ d.path, "notes" }), .{})).size;
    try t.expect(size <= max_notes);
    try t.expect(size > max_notes - max_note - 200);
    // a run's input: the goal, the notes, what to do; bounded by them
    const g: Goal = .{ .name = "zig", .goal = "Keep me current.", .every_s = 86400 };
    const input = try runInput(a, g, kept, .{ .fixed = 0 });
    try t.expect(std.mem.startsWith(u8, input, "The goal \"zig\": Keep me current.\n\nYour notes from earlier runs, oldest first:\n- "));
    try t.expect(std.mem.endsWith(u8, input, "Answer exactly NOTHING unless the owner should hear something now."));
    try t.expect(input.len < max_goal_text + max_notes + 2048);
    try t.expect(std.mem.indexOf(u8, try runInput(a, g, &.{}, .{ .fixed = 0 }), "You have no notes yet: this is its first run.") != null);
    // its state: a new goal's until written, then as written
    try t.expectEqual(Status.active, d.loadState(a).status);
    try t.expectEqual(0, d.loadState(a).last);
    try d.saveState(a, .{ .status = .paused, .why = "five runs in a row failed: \"timeout\"", .last = 77, .runs = 9, .fails = 5 });
    const s = d.loadState(a);
    try t.expectEqual(Status.paused, s.status);
    try t.expectEqualStrings("five runs in a row failed: \"timeout\"", s.why);
    try t.expectEqual(77, s.last);
    try t.expectEqual(9, s.runs);
    try t.expectEqual(5, s.fails);
    d.remove();
    try t.expectEqual(0, (try d.notes(a)).len);
    try t.expectEqual(Status.active, d.loadState(a).status);
    try t.expectEqualStrings("", d.loadState(a).why);
    // the day's count over all goals
    const day_path = try std.fs.path.join(a, &.{ base, "goals", "day" });
    try t.expectEqual(Day{}, loadDay(t.io, a, day_path));
    try saveDay(t.io, a, day_path, .{ .day = 20800, .runs = 24, .told = true });
    try t.expectEqual(Day{ .day = 20800, .runs = 24, .told = true }, loadDay(t.io, a, day_path));
}
