//! The owner's principles, and the record of what the agent objected to.
//!
//! `principles.md` in the data folder: what the owner stands for and puts
//! first, a line each. The agent is shown them where it talks with the
//! owner and objects from them: once, with its reason and what it would
//! do instead, before it acts; then the decision is the owner's.
//!
//! `state/objections.jsonl`: one objection a line, oldest first. What it
//! was about, why, what the agent would do instead, how often it was
//! said (twice at most), what the owner decided and, when they say so,
//! whether the agent was right. The last `max_kept` are kept.
const std = @import("std");
const util = @import("util.zig");
const zones = @import("zones.zig");
const scrub = @import("scrub.zig");
const jv = @import("jv.zig");
const memory = @import("memory.zig");
const Io = std.Io;

/// How often one objection is said: the second time only when something
/// is new.
pub const max_times = 2;
pub const max_kept = 200;
/// The longest of an objection's three texts.
pub const max_text = 400;
/// principles.md: the most lines read, the longest line, the file's size.
pub const max_principles = 20;
pub const max_principle = 300;
const max_file = 16 * 1024;
/// The owner's verdicts needed before the agent is told how they went.
const min_judged = 3;
/// Two objections in one conversation whose `about` share this much of
/// their key words are the same objection.
const same_about: f64 = 0.8;
/// How long an objection stands for its subject: after that the subject
/// may come up anew (one conversation carries years).
pub const same_days = 30;

pub const Outcome = enum { open, went_ahead, changed, dropped };
pub const Verdict = enum { none, right, wrong };

pub const Objection = struct {
    id: u32,
    at: i64,
    conv: []u8,
    about: []u8,
    reason: []u8,
    instead: []u8,
    times: u8 = 1,
    outcome: Outcome = .open,
    verdict: Verdict = .none,

    fn deinit(o: *Objection, gpa: std.mem.Allocator) void {
        gpa.free(o.conv);
        gpa.free(o.about);
        gpa.free(o.reason);
        gpa.free(o.instead);
    }
};

pub const Raised = union(enum) {
    /// Recorded, or said again: its id and how often it has been said.
    said: struct { id: u32, times: u8 },
    /// Said `max_times` already: not again. What the owner decided.
    enough: struct { id: u32, outcome: Outcome },
};

pub fn outcomeText(o: Outcome) []const u8 {
    return switch (o) {
        .open => "not decided yet",
        .went_ahead => "you went ahead",
        .changed => "you changed it",
        .dropped => "you dropped it",
    };
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []u8,
    list: std.ArrayList(Objection) = .empty,
    next: u32 = 1,
    mutex: Io.Mutex = .init,

    /// Reads the record (none yet: empty). A line that does not read is
    /// left out.
    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) !Store {
        var s: Store = .{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, path) };
        errdefer s.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20)) catch return s;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const v = jv.parse(a, line) orelse continue;
            const id = jv.int(jv.get(v, "id")) orelse continue;
            if (id <= 0 or id > std.math.maxInt(u32)) continue;
            const about = jv.str(jv.get(v, "about")) orelse continue;
            var o: Objection = .{
                .id = @intCast(id),
                .at = jv.int(jv.get(v, "at")) orelse 0,
                .conv = try gpa.dupe(u8, jv.str(jv.get(v, "conv")) orelse ""),
                .about = try gpa.dupe(u8, about),
                .reason = try gpa.dupe(u8, jv.str(jv.get(v, "reason")) orelse ""),
                .instead = try gpa.dupe(u8, jv.str(jv.get(v, "instead")) orelse ""),
                .times = @intCast(std.math.clamp(jv.int(jv.get(v, "times")) orelse 1, 1, max_times)),
                .outcome = std.meta.stringToEnum(Outcome, jv.str(jv.get(v, "outcome")) orelse "") orelse .open,
                .verdict = std.meta.stringToEnum(Verdict, jv.str(jv.get(v, "verdict")) orelse "") orelse .none,
            };
            s.list.append(gpa, o) catch |e| {
                o.deinit(gpa);
                return e;
            };
            s.next = @max(s.next, o.id + 1);
        }
        return s;
    }

    pub fn deinit(s: *Store) void {
        for (s.list.items) |*o| o.deinit(s.gpa);
        s.list.deinit(s.gpa);
        s.gpa.free(s.path);
    }

    fn save(s: *Store) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        for (s.list.items) |o| {
            try out.print(s.gpa, "{{\"id\":{d},\"at\":{d},\"conv\":", .{ o.id, o.at });
            try util.jsonString(&out, s.gpa, o.conv);
            try out.appendSlice(s.gpa, ",\"about\":");
            try util.jsonString(&out, s.gpa, o.about);
            try out.appendSlice(s.gpa, ",\"reason\":");
            try util.jsonString(&out, s.gpa, o.reason);
            try out.appendSlice(s.gpa, ",\"instead\":");
            try util.jsonString(&out, s.gpa, o.instead);
            try out.print(s.gpa, ",\"times\":{d},\"outcome\":\"{s}\",\"verdict\":\"{s}\"}}\n", .{ o.times, @tagName(o.outcome), @tagName(o.verdict) });
        }
        if (std.fs.path.dirname(s.path)) |dir| try Io.Dir.cwd().createDirPath(s.io, dir);
        try util.writeReplaceOwnerOnly(s.io, s.path, out.items);
    }

    fn find(s: *Store, id: u32) ?*Objection {
        for (s.list.items) |*o| if (o.id == id) return o;
        return null;
    }

    /// One text of an objection as it is kept: stored values masked, one
    /// line, at most `max_text`.
    fn cleaned(a: std.mem.Allocator, secrets: []const scrub.Secret, text: []const u8) ![]const u8 {
        var sc = try scrub.Scrubber.init(a, secrets);
        const masked = try sc.scrubAlloc(a, text);
        const line = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, masked, " \t\r\n"), "\n", " ");
        return util.cut(line, max_text);
    }

    /// The objection of `conv` that `about` says again: made in the last
    /// `same_days`, most of its key words shared, and the owner has not
    /// changed or dropped the plan since.
    fn sameAs(s: *Store, a: std.mem.Allocator, conv: []const u8, about: []const u8, now_s: i64) !?*Objection {
        const ws = try memory.words(a, about);
        if (ws.len == 0) return null;
        var i = s.list.items.len;
        while (i > 0) {
            i -= 1;
            const o = &s.list.items[i];
            if (!std.mem.eql(u8, o.conv, conv) or o.outcome == .changed or o.outcome == .dropped) continue;
            if (now_s - o.at > same_days * 86400) continue;
            const theirs = try memory.words(a, o.about);
            if (theirs.len == 0) continue;
            var n: usize = 0;
            for (ws) |w| {
                for (theirs) |x| if (std.mem.eql(u8, w, x)) {
                    n += 1;
                    break;
                };
            }
            const small = @min(ws.len, theirs.len);
            if (@as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(small)) >= same_about) return o;
        }
        return null;
    }

    /// The agent objects in `conv`: a new line, or the same objection
    /// said a second time; a third time is not recorded (`enough`).
    pub fn raise(s: *Store, conv: []const u8, about_in: []const u8, reason_in: []const u8, instead_in: []const u8, now_s: i64, secrets: []const scrub.Secret) !Raised {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const about = try cleaned(a, secrets, about_in);
        const reason = try cleaned(a, secrets, reason_in);
        const instead = try cleaned(a, secrets, instead_in);
        if (about.len == 0 or reason.len == 0) return error.EmptyObjection;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (try s.sameAs(a, conv, about, now_s)) |o| {
            if (o.times >= max_times) return .{ .enough = .{ .id = o.id, .outcome = o.outcome } };
            o.times += 1;
            s.save() catch |e| {
                o.times -= 1;
                return e;
            };
            return .{ .said = .{ .id = o.id, .times = o.times } };
        }
        var o: Objection = .{ .id = s.next, .at = now_s, .conv = try s.gpa.dupe(u8, conv), .about = &.{}, .reason = &.{}, .instead = &.{} };
        errdefer o.deinit(s.gpa);
        o.about = try s.gpa.dupe(u8, about);
        o.reason = try s.gpa.dupe(u8, reason);
        o.instead = try s.gpa.dupe(u8, instead);
        try s.list.append(s.gpa, o);
        errdefer _ = s.list.pop();
        // the oldest go, whole
        while (s.list.items.len > max_kept) {
            var old = s.list.orderedRemove(0);
            old.deinit(s.gpa);
        }
        try s.save();
        s.next += 1;
        return .{ .said = .{ .id = o.id, .times = 1 } };
    }

    /// How the owner judged the objections on record.
    pub const Judged = struct { right: usize = 0, wrong: usize = 0, unjudged: usize = 0 };

    pub fn judged(s: *Store) Judged {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var n: Judged = .{};
        for (s.list.items) |o| switch (o.verdict) {
            .right => n.right += 1,
            .wrong => n.wrong += 1,
            .none => n.unjudged += 1,
        };
        return n;
    }

    /// How many objections the owner has not decided.
    pub fn undecided(s: *Store) usize {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var n: usize = 0;
        for (s.list.items) |o| {
            if (o.outcome == .open) n += 1;
        }
        return n;
    }

    /// What the owner decided on objection `id`; false: no such one.
    pub fn settle(s: *Store, id: u32, outcome: Outcome) !bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const o = s.find(id) orelse return false;
        const was = o.outcome;
        o.outcome = outcome;
        s.save() catch |e| {
            o.outcome = was;
            return e;
        };
        return true;
    }

    /// The owner's word on whether the agent was right to object.
    pub fn judge(s: *Store, id: u32, verdict: Verdict) !bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const o = s.find(id) orelse return false;
        const was = o.verdict;
        o.verdict = verdict;
        s.save() catch |e| {
            o.verdict = was;
            return e;
        };
        return true;
    }

    /// `/objections`: the last 20, newest first, each with what was
    /// decided and the owner's verdict.
    pub fn listing(s: *Store, a: std.mem.Allocator, zone: zones.Zone) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.list.items.len == 0) return "No objections yet: the agent has not spoken against anything you asked.";
        var out: std.ArrayList(u8) = .empty;
        var right: usize = 0;
        var wrong: usize = 0;
        for (s.list.items) |o| switch (o.verdict) {
            .right => right += 1,
            .wrong => wrong += 1,
            .none => {},
        };
        try out.print(a, "{d} objection{s} on record", .{ s.list.items.len, if (s.list.items.len == 1) "" else "s" });
        if (right + wrong > 0) try out.print(a, "; you judged {d}: {d} right, {d} wrong", .{ right + wrong, right, wrong });
        try out.appendSlice(a, ". Newest first:\n");
        var i = s.list.items.len;
        var shown: usize = 0;
        while (i > 0 and shown < 20) : (shown += 1) {
            i -= 1;
            const o = s.list.items[i];
            var tb: [20]u8 = undefined;
            const day = util.isoTime(&tb, zone.local(o.at))[0..10];
            try out.print(a, "o{d}  {s}  {s}: {s}\n  Why: {s}\n", .{ o.id, day, o.conv, o.about, o.reason });
            if (o.instead.len > 0) try out.print(a, "  Instead: {s}\n", .{o.instead});
            try out.print(a, "  Said {s}; {s}; ", .{ if (o.times == 1) "once" else "twice", outcomeText(o.outcome) });
            switch (o.verdict) {
                .none => try out.print(a, "was it right? /objection o{d} right or /objection o{d} wrong\n", .{ o.id, o.id }),
                .right => try out.appendSlice(a, "you judged it right\n"),
                .wrong => try out.appendSlice(a, "you judged it wrong\n"),
            }
        }
        return out.items;
    }

    /// One line for the agent on how its objections went, once the owner
    /// has judged `min_judged` of them ("": not yet).
    pub fn tally(s: *Store, a: std.mem.Allocator) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var right: usize = 0;
        var wrong: usize = 0;
        for (s.list.items) |o| switch (o.verdict) {
            .right => right += 1,
            .wrong => wrong += 1,
            .none => {},
        };
        if (right + wrong < min_judged) return "";
        return std.fmt.allocPrint(a, "Of your objections the owner has judged, {d} were right and {d} wrong{s}.\n", .{ right, wrong, if (wrong > right) ": object less readily" else "" });
    }
};

/// `o12` (or `O12`, or `12`) as 12.
pub fn parseId(text_in: []const u8) ?u32 {
    var text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len > 0 and (text[0] == 'o' or text[0] == 'O')) text = text[1..];
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n == 0) null else n;
}

// ---- principles.md ----

/// The principles of `text` (principles.md), in order: a line each, a
/// leading "- " or "* " and blank lines dropped, lines starting with `#`
/// left out; at most `max_principles`, each cut to `max_principle`.
pub fn principles(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) line = std.mem.trim(u8, line[2..], " \t");
        if (line.len == 0) continue;
        if (out.items.len == max_principles) break;
        try out.append(a, util.cut(line, max_principle));
    }
    return out.items;
}

/// principles.md as read from `path` ("": there is none). One that can't
/// be read, or is larger than a principles file is, is an error: a change
/// written over it would lose what it says.
pub fn readFile(a: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

/// The principles as the agent's prompt has them ("": none).
pub fn promptText(a: std.mem.Allocator, list: []const []const u8) ![]const u8 {
    if (list.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "The owner's principles, in their words (decide by them):\n");
    for (list) |p| try out.print(a, "- {s}\n", .{p});
    return out.items;
}

/// `/principles`: numbered, with how to change them.
pub fn listText(a: std.mem.Allocator, list: []const []const u8) ![]const u8 {
    if (list.len == 0) return "No principles yet. /principle TEXT adds one: what you stand for or put first, in a sentence. The agent decides by them where it has a choice.";
    var out: std.ArrayList(u8) = .empty;
    for (list, 1..) |p, n| try out.print(a, "{d}. {s}\n", .{ n, p });
    try out.appendSlice(a, "/principle TEXT adds one, /principle rm N takes one off. They are lines of principles.md in the data folder. The agent decides by them where it has a choice.");
    return out.items;
}

/// principles.md with `line` added: its text, or why not.
pub fn added(a: std.mem.Allocator, text: []const u8, line_in: []const u8) !union(enum) { text: []const u8, why: []const u8 } {
    const one = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, line_in, " \t\r\n"), "\n", " ");
    if (one.len == 0) return .{ .why = "Use /principle TEXT." };
    if (one.len > max_principle) return .{ .why = try std.fmt.allocPrint(a, "Not added: a principle is at most {d} bytes. Say it in a sentence.", .{max_principle}) };
    if (one[0] == '#') return .{ .why = "Not added: a line starting with # is a comment in principles.md." };
    const have = try principles(a, text);
    if (have.len >= max_principles) return .{ .why = try std.fmt.allocPrint(a, "Not added: {d} principles are kept already. /principle rm N takes one off.", .{max_principles}) };
    for (have) |p| if (std.ascii.eqlIgnoreCase(p, one)) return .{ .why = "That one is among your principles already." };
    const base = std.mem.trimEnd(u8, text, " \t\r\n");
    return .{ .text = try std.fmt.allocPrint(a, "{s}{s}- {s}\n", .{ base, if (base.len > 0) "\n" else "", one }) };
}

/// principles.md without its `n`th principle (1-based), comments and the
/// other lines as they were; null: there is no such one. `gone` gets it.
pub fn removed(a: std.mem.Allocator, text: []const u8, n: usize, gone: *[]const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: usize = 0;
    var found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        const is_principle = blk: {
            if (line.len == 0 or line[0] == '#') break :blk false;
            if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) line = std.mem.trim(u8, line[2..], " \t");
            break :blk line.len > 0;
        };
        if (is_principle) {
            seen += 1;
            if (seen == n) {
                found = true;
                gone.* = try a.dupe(u8, line);
                continue;
            }
        }
        if (lines.index == null and raw.len == 0) break;
        try out.appendSlice(a, std.mem.trimEnd(u8, raw, "\r"));
        try out.append(a, '\n');
    }
    return if (found) out.items else null;
}

// ---- tests ----

const t = std.testing;

const Fix = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init(f: *Fix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator());
        f.path = try std.fs.path.join(f.arena.allocator(), &.{ dir, "state", "objections.jsonl" });
    }

    fn deinit(f: *Fix) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
};

test "an_objection_is_said_twice_at_most_and_keeps_what_was_decided_and_judged" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    try t.expect(std.mem.startsWith(u8, try s.listing(a, .{ .fixed = 0 }), "No objections yet"));
    const r1 = try s.raise("main", "booking the 6:05 flight to Lisbon", "it breaks your rule of no flights before 7", "the 9:40, 30 EUR more", 1796738520, &.{});
    try t.expectEqual(1, r1.said.id);
    try t.expectEqual(1, r1.said.times);
    // the same thing in other words, the same conversation: the second time
    const r2 = try s.raise("main", "the 6:05 flight to Lisbon booking", "still before 7", "", 1796738600, &.{});
    try t.expectEqual(1, r2.said.id);
    try t.expectEqual(2, r2.said.times);
    try t.expect(try s.settle(1, .went_ahead));
    // a third time is not said
    const r3 = try s.raise("main", "booking the 6:05 flight to Lisbon", "once more", "", 1796738700, &.{});
    try t.expectEqual(1, r3.enough.id);
    try t.expectEqual(Outcome.went_ahead, r3.enough.outcome);
    // another conversation, another thing: lines of their own
    try t.expectEqual(2, (try s.raise("terminal", "booking the 6:05 flight to Lisbon", "before 7", "", 1796738800, &.{})).said.id);
    try t.expectEqual(3, (try s.raise("main", "paying the invoice twice", "it was paid on Monday", "ask the supplier first", 1796738900, &.{})).said.id);
    // one the owner changed their plan on may come up anew
    try t.expect(try s.settle(3, .changed));
    try t.expectEqual(4, (try s.raise("main", "paying the invoice twice", "it was paid on Monday", "", 1796739000, &.{})).said.id);
    try t.expect(!try s.settle(99, .dropped));
    try t.expectError(error.EmptyObjection, s.raise("main", "  ", "why", "", 0, &.{}));
    try t.expectError(error.EmptyObjection, s.raise("main", "what", "", "", 0, &.{}));
    // the owner's verdicts, and what the agent is told of them
    try t.expectEqualStrings("", try s.tally(a));
    try t.expect(try s.judge(1, .wrong));
    try t.expect(try s.judge(2, .wrong));
    try t.expect(try s.judge(3, .right));
    try t.expectEqualStrings("Of your objections the owner has judged, 1 were right and 2 wrong: object less readily.\n", try s.tally(a));
    const listing = try s.listing(a, .{ .fixed = 0 });
    try t.expect(std.mem.indexOf(u8, listing, "4 objections on record; you judged 3: 1 right, 2 wrong. Newest first:\no4  ") != null);
    try t.expect(std.mem.indexOf(u8, listing, "o1  2026-12-0") != null);
    try t.expect(std.mem.indexOf(u8, listing, "main: booking the 6:05 flight to Lisbon\n  Why: it breaks your rule of no flights before 7\n  Instead: the 9:40, 30 EUR more\n  Said twice; you went ahead; you judged it wrong\n") != null);
    try t.expect(std.mem.indexOf(u8, listing, "was it right? /objection o4 right or /objection o4 wrong") != null);
    // read again: as it was
    var again = try Store.load(t.allocator, t.io, f.path);
    defer again.deinit();
    try t.expectEqual(4, again.list.items.len);
    try t.expectEqual(5, again.next);
    try t.expectEqual(2, again.list.items[0].times);
    try t.expectEqual(Outcome.went_ahead, again.list.items[0].outcome);
    try t.expectEqual(Verdict.right, again.list.items[2].verdict);
    try t.expectEqualStrings(listing, try again.listing(a, .{ .fixed = 0 }));
}

test "an_objection_keeps_no_stored_value_and_the_record_keeps_the_last_two_hundred" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    const secrets = [_]scrub.Secret{.{ .name = "bank", .value = "hunter2-hunter2" }};
    _ = try s.raise("main", "sending hunter2-hunter2 by mail", "a password in a mail\nis read by others", "", 5, &secrets);
    const file = try Io.Dir.cwd().readFileAlloc(t.io, f.path, a, .unlimited);
    try t.expect(std.mem.indexOf(u8, file, "hunter2") == null);
    try t.expect(std.mem.indexOf(u8, file, "a password in a mail is read by others") != null);
    // the same subject a month on is a new objection
    try t.expectEqual(2, (try s.raise("main", "paying the invoice twice", "it was paid on Monday", "", 100, &.{})).said.id);
    try t.expectEqual(2, (try s.raise("main", "paying the invoice twice", "it was paid on Monday", "", 100 + same_days * 86400, &.{})).said.times);
    try t.expectEqual(3, (try s.raise("main", "paying the invoice twice", "it was paid on Monday", "", 101 + same_days * 86400, &.{})).said.id);
    for (0..max_kept + 5) |i| _ = try s.raise("main", try std.fmt.allocPrint(a, "thing{d} alone{d}", .{ i, i }), "why", "", 10, &.{});
    try t.expectEqual(max_kept, s.list.items.len);
    try t.expectEqual(max_kept + 8, s.list.items[s.list.items.len - 1].id);
    try t.expectEqual(42, parseId("o42").?);
    try t.expectEqual(42, parseId(" O42 ").?);
    try t.expectEqual(7, parseId("7").?);
    try t.expect(parseId("o0") == null and parseId("x") == null and parseId("") == null);
}

test "principles_are_lines_of_a_file_added_and_taken_off_with_its_comments_kept" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = "# what I stand for\n\n- No flights before 7.\n* Family dinners are not moved for work.\nPay small suppliers first.\n";
    const list = try principles(a, file);
    try t.expectEqual(3, list.len);
    try t.expectEqualStrings("No flights before 7.", list[0]);
    try t.expectEqualStrings("Pay small suppliers first.", list[2]);
    try t.expectEqualStrings("The owner's principles, in their words (decide by them):\n- No flights before 7.\n- Family dinners are not moved for work.\n- Pay small suppliers first.\n", try promptText(a, list));
    try t.expectEqualStrings("", try promptText(a, &.{}));
    try t.expect(std.mem.startsWith(u8, try listText(a, list), "1. No flights before 7.\n2. Family dinners"));
    try t.expect(std.mem.startsWith(u8, try listText(a, &.{}), "No principles yet."));
    // added at the end; to an empty file; refused when it can't be one
    const more = (try added(a, file, " Never lend my car. ")).text;
    try t.expect(std.mem.endsWith(u8, more, "Pay small suppliers first.\n- Never lend my car.\n"));
    try t.expectEqualStrings("- Never lend my car.\n", (try added(a, "", "Never lend my car.")).text);
    try t.expect(std.mem.startsWith(u8, (try added(a, file, "no flights before 7.")).why, "That one is among"));
    try t.expect(std.mem.startsWith(u8, (try added(a, file, "# a comment")).why, "Not added: a line starting with #"));
    try t.expect(std.mem.startsWith(u8, (try added(a, file, "   ")).why, "Use /principle TEXT"));
    const long: [max_principle + 1]u8 = @splat('w');
    try t.expect(std.mem.startsWith(u8, (try added(a, file, &long)).why, "Not added: a principle is at most"));
    var full: []const u8 = "";
    for (0..max_principles) |i| full = (try added(a, full, try std.fmt.allocPrint(a, "principle {d}", .{i}))).text;
    try t.expect(std.mem.indexOf(u8, (try added(a, full, "one more")).why, "principles are kept already") != null);
    // the second taken off: the comment and the others stay
    var gone: []const u8 = "";
    const less = (try removed(a, file, 2, &gone)).?;
    try t.expectEqualStrings("Family dinners are not moved for work.", gone);
    try t.expectEqualStrings("# what I stand for\n\n- No flights before 7.\nPay small suppliers first.\n", less);
    try t.expect(try removed(a, file, 4, &gone) == null);
    try t.expect(try removed(a, file, 0, &gone) == null);
}
