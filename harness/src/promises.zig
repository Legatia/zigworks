//! The agent's own promises to the owner: `state/promises.jsonl`, one a
//! line, oldest first.
//!
//! What the agent said it would do, by when, and its next step. A promise
//! ends in one of three ways and no other: kept, moved to another time
//! (with a reason the owner is told), or dropped (with a reason the owner
//! is told). The open ones are in front of the agent in every
//! conversation of the owner's own; one that passes its time is said to
//! the owner once, by harness. `max_open` are open at once; closed ones
//! go, oldest first, past `max_kept` lines.
const std = @import("std");
const util = @import("util.zig");
const zones = @import("zones.zig");
const scrub = @import("scrub.zig");
const jv = @import("jv.zig");
const memory = @import("memory.zig");
const Io = std.Io;

pub const max_open = 30;
pub const max_kept = 200;
/// The longest of a promise's texts.
pub const max_text = 300;
/// Two open promises of one conversation whose `what` share this much of
/// their key words are the same promise.
const same_what: f64 = 0.8;
/// Closed promises `/promises` shows after the open ones.
const closed_shown = 10;

pub const Status = enum { open, kept, dropped };

pub const Promise = struct {
    id: u32,
    made: i64,
    conv: []u8,
    what: []u8,
    /// The next step towards it ("": none given).
    next: []u8,
    /// When it is due, Unix seconds; a day's promise at that day's end.
    due: i64,
    /// Due on a day, no time of day given.
    day_only: bool = true,
    status: Status = .open,
    /// How often it was moved to another time.
    moved: u8 = 0,
    /// Why it was last moved or dropped, or how it was kept.
    note: []u8,
    /// When it was kept or dropped.
    closed: i64 = 0,
    /// The owner was told it passed its time (again after a move).
    told: bool = false,

    fn deinit(p: *Promise, gpa: std.mem.Allocator) void {
        gpa.free(p.conv);
        gpa.free(p.what);
        gpa.free(p.next);
        gpa.free(p.note);
    }
};

pub const Made = union(enum) {
    made: u32,
    /// An open promise of the conversation says the same: its id.
    same: u32,
};

pub const Closed = enum { ok, none, closed };

/// A time the agent gave: "2026-12-14" (that day, to its end) or
/// "2026-12-14 09:30", in the owner's time (`zone`), that day's.
pub const When = struct { at: i64, day_only: bool };

pub fn parseBy(text_in: []const u8, zone: zones.Zone) ?When {
    const s = std.mem.trim(u8, text_in, " \t\r\n");
    if (s.len != 10 and s.len != 16) return null;
    if (s[4] != '-' or s[7] != '-') return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (y < 2000 or y > 9000 or mo < 1 or mo > 12 or d < 1 or d > 31) return null;
    const day = util.daysFromCivil(y, mo, d);
    // the 31st of a month that has 30 is no day
    const back = util.civil(day);
    if (back.m != mo or back.d != d) return null;
    // (a day is over as the next begins, its last hour twice or not)
    if (s.len == 10) return .{ .at = zone.on(day + 1, 0) - 1, .day_only = true };
    if ((s[10] != ' ' and s[10] != 'T') or s[13] != ':') return null;
    const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    if (h < 0 or h > 23 or mi < 0 or mi > 59) return null;
    return .{ .at = zone.on(day, h * 60 + mi), .day_only = false };
}

/// `at` as the owner reads it: "2026-12-14", or "2026-12-14 09:30".
pub fn whenText(a: std.mem.Allocator, at: i64, day_only: bool, zone: zones.Zone) ![]const u8 {
    var tb: [20]u8 = undefined;
    const iso = util.isoTime(&tb, zone.local(at));
    if (day_only) return a.dupe(u8, iso[0..10]);
    return std.fmt.allocPrint(a, "{s} {s}", .{ iso[0..10], iso[11..16] });
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []u8,
    list: std.ArrayList(Promise) = .empty,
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
        const file = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20)) catch return s;
        var lines = std.mem.splitScalar(u8, file, '\n');
        while (lines.next()) |line| {
            const v = jv.parse(a, line) orelse continue;
            const id = jv.int(jv.get(v, "id")) orelse continue;
            if (id <= 0 or id > std.math.maxInt(u32)) continue;
            const what = jv.str(jv.get(v, "what")) orelse continue;
            const due = jv.int(jv.get(v, "due")) orelse continue;
            var p: Promise = .{
                .id = @intCast(id),
                .made = jv.int(jv.get(v, "made")) orelse 0,
                .conv = try gpa.dupe(u8, jv.str(jv.get(v, "conv")) orelse ""),
                .what = try gpa.dupe(u8, what),
                .next = try gpa.dupe(u8, jv.str(jv.get(v, "next")) orelse ""),
                .due = due,
                .day_only = jv.boolean(jv.get(v, "day_only")) orelse true,
                .status = std.meta.stringToEnum(Status, jv.str(jv.get(v, "status")) orelse "") orelse .open,
                .moved = @intCast(std.math.clamp(jv.int(jv.get(v, "moved")) orelse 0, 0, 255)),
                .note = try gpa.dupe(u8, jv.str(jv.get(v, "note")) orelse ""),
                .closed = jv.int(jv.get(v, "closed")) orelse 0,
                .told = jv.boolean(jv.get(v, "told")) orelse false,
            };
            s.list.append(gpa, p) catch |e| {
                p.deinit(gpa);
                return e;
            };
            s.next = @max(s.next, p.id + 1);
        }
        return s;
    }

    pub fn deinit(s: *Store) void {
        for (s.list.items) |*p| p.deinit(s.gpa);
        s.list.deinit(s.gpa);
        s.gpa.free(s.path);
    }

    fn save(s: *Store) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        for (s.list.items) |p| {
            try out.print(s.gpa, "{{\"id\":{d},\"made\":{d},\"conv\":", .{ p.id, p.made });
            try util.jsonString(&out, s.gpa, p.conv);
            try out.appendSlice(s.gpa, ",\"what\":");
            try util.jsonString(&out, s.gpa, p.what);
            try out.appendSlice(s.gpa, ",\"next\":");
            try util.jsonString(&out, s.gpa, p.next);
            try out.print(s.gpa, ",\"due\":{d},\"day_only\":{},\"status\":\"{s}\",\"moved\":{d},\"note\":", .{ p.due, p.day_only, @tagName(p.status), p.moved });
            try util.jsonString(&out, s.gpa, p.note);
            try out.print(s.gpa, ",\"closed\":{d},\"told\":{}}}\n", .{ p.closed, p.told });
        }
        if (std.fs.path.dirname(s.path)) |dir| try Io.Dir.cwd().createDirPath(s.io, dir);
        try util.writeReplaceOwnerOnly(s.io, s.path, out.items);
    }

    fn find(s: *Store, id: u32) ?*Promise {
        for (s.list.items) |*p| if (p.id == id) return p;
        return null;
    }

    pub fn openCount(s: *Store) usize {
        var n: usize = 0;
        for (s.list.items) |p| {
            if (p.status == .open) n += 1;
        }
        return n;
    }

    /// How many are open, and how many of those are past their time.
    pub fn counts(s: *Store, now_s: i64) struct { open: usize, past: usize } {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var open: usize = 0;
        var past: usize = 0;
        for (s.list.items) |p| {
            if (p.status != .open) continue;
            open += 1;
            if (p.due <= now_s) past += 1;
        }
        return .{ .open = open, .past = past };
    }

    /// How the promises on record ended (the closed ones kept: the last
    /// `max_kept`).
    pub const Tally = struct { kept: usize = 0, dropped: usize = 0, open: usize = 0, past: usize = 0, moves: usize = 0 };

    pub fn tally(s: *Store, now_s: i64) Tally {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var n: Tally = .{};
        for (s.list.items) |p| {
            n.moves += p.moved;
            switch (p.status) {
                .kept => n.kept += 1,
                .dropped => n.dropped += 1,
                .open => {
                    n.open += 1;
                    if (p.due <= now_s) n.past += 1;
                },
            }
        }
        return n;
    }

    /// One text of a promise as it is kept: stored values masked, one
    /// line, at most `max_text`.
    fn cleaned(a: std.mem.Allocator, secrets: []const scrub.Secret, raw: []const u8) ![]const u8 {
        var sc = try scrub.Scrubber.init(a, secrets);
        const masked = try sc.scrubAlloc(a, raw);
        const line = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, masked, " \t\r\n"), "\n", " ");
        return util.cut(line, max_text);
    }

    /// The open promise of `conv` that says what `what` says.
    fn sameAs(s: *Store, a: std.mem.Allocator, conv: []const u8, what: []const u8) !?*Promise {
        const ws = try memory.words(a, what);
        if (ws.len == 0) return null;
        for (s.list.items) |*p| {
            if (p.status != .open or !std.mem.eql(u8, p.conv, conv)) continue;
            const theirs = try memory.words(a, p.what);
            if (theirs.len == 0) continue;
            var n: usize = 0;
            for (ws) |w| {
                for (theirs) |x| if (std.mem.eql(u8, w, x)) {
                    n += 1;
                    break;
                };
            }
            // the same thing said in other words, not a promise that only
            // shares a few with a longer one
            const large = @max(ws.len, theirs.len);
            if (@as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(large)) >= same_what) return p;
        }
        return null;
    }

    /// Replaces `field.*` (owned) with a copy of `new`.
    fn set(s: *Store, field: *[]u8, new: []const u8) !void {
        const copy = try s.gpa.dupe(u8, new);
        s.gpa.free(field.*);
        field.* = copy;
    }

    /// Closed promises past `max_kept` lines go, the oldest first; an
    /// open one never does.
    fn trim(s: *Store) void {
        var i: usize = 0;
        while (s.list.items.len > max_kept and i < s.list.items.len) {
            if (s.list.items[i].status == .open) {
                i += 1;
                continue;
            }
            var old = s.list.orderedRemove(i);
            old.deinit(s.gpa);
        }
    }

    /// The agent promises `what` by `due` in `conv`. error.Past: that time
    /// is not ahead; error.TooMany: `max_open` are open.
    pub fn make(s: *Store, conv: []const u8, what_in: []const u8, next_in: []const u8, due: When, now_s: i64, secrets: []const scrub.Secret) !Made {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const what = try cleaned(a, secrets, what_in);
        const next_step = try cleaned(a, secrets, next_in);
        if (what.len == 0) return error.EmptyPromise;
        if (due.at <= now_s) return error.Past;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (try s.sameAs(a, conv, what)) |p| return .{ .same = p.id };
        if (s.openCount() >= max_open) return error.TooMany;
        var p: Promise = .{ .id = s.next, .made = now_s, .conv = try s.gpa.dupe(u8, conv), .what = &.{}, .next = &.{}, .note = &.{}, .due = due.at, .day_only = due.day_only };
        errdefer p.deinit(s.gpa);
        p.what = try s.gpa.dupe(u8, what);
        p.next = try s.gpa.dupe(u8, next_step);
        try s.list.append(s.gpa, p);
        errdefer _ = s.list.pop();
        try s.save();
        s.next += 1;
        s.trim();
        return .{ .made = p.id };
    }

    /// The promise is kept (`note`: how) or dropped (`note`: why).
    pub fn close(s: *Store, id: u32, status: Status, note_in: []const u8, now_s: i64, secrets: []const scrub.Secret) !Closed {
        std.debug.assert(status != .open);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const note = try cleaned(arena.allocator(), secrets, note_in);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const p = s.find(id) orelse return .none;
        if (p.status != .open) return .closed;
        try s.set(&p.note, note);
        p.status = status;
        p.closed = now_s;
        s.save() catch |e| {
            p.status = .open;
            p.closed = 0;
            return e;
        };
        return .ok;
    }

    /// The promise is due at another time, for the reason `why`.
    /// error.Past: that time is not ahead.
    pub fn move(s: *Store, id: u32, due: When, why_in: []const u8, now_s: i64, secrets: []const scrub.Secret) !Closed {
        if (due.at <= now_s) return error.Past;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const why = try cleaned(arena.allocator(), secrets, why_in);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const p = s.find(id) orelse return .none;
        if (p.status != .open) return .closed;
        const was = .{ p.due, p.day_only, p.moved, p.told };
        try s.set(&p.note, why);
        p.due = due.at;
        p.day_only = due.day_only;
        p.moved +|= 1;
        p.told = false;
        s.save() catch |e| {
            p.due, p.day_only, p.moved, p.told = was;
            return e;
        };
        return .ok;
    }

    /// A copy of promise `id` in `a` (null: none).
    pub fn get(s: *Store, a: std.mem.Allocator, id: u32) !?Promise {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const p = s.find(id) orelse return null;
        var c = p.*;
        c.conv = try a.dupe(u8, p.conv);
        c.what = try a.dupe(u8, p.what);
        c.next = try a.dupe(u8, p.next);
        c.note = try a.dupe(u8, p.note);
        return c;
    }

    /// The open promises that passed their time and were not said to the
    /// owner yet, marked as said; copies in `a`.
    pub fn takeOverdue(s: *Store, a: std.mem.Allocator, now_s: i64) ![]Promise {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: std.ArrayList(Promise) = .empty;
        for (s.list.items) |*p| {
            if (p.status != .open or p.told or p.due > now_s) continue;
            var c = p.*;
            c.conv = try a.dupe(u8, p.conv);
            c.what = try a.dupe(u8, p.what);
            c.next = try a.dupe(u8, p.next);
            c.note = try a.dupe(u8, p.note);
            try out.append(a, c);
        }
        if (out.items.len == 0) return out.items;
        for (out.items) |c| s.find(c.id).?.told = true;
        s.save() catch |e| {
            for (out.items) |c| s.find(c.id).?.told = false;
            return e;
        };
        return out.items;
    }

    fn byDue(_: void, x: Promise, y: Promise) bool {
        return x.due < y.due or (x.due == y.due and x.id < y.id);
    }

    /// The open promises, soonest first (the list's own texts: use under
    /// the caller's arena only while nothing changes the store).
    fn openSorted(s: *Store, a: std.mem.Allocator) ![]Promise {
        var out: std.ArrayList(Promise) = .empty;
        for (s.list.items) |p| {
            if (p.status == .open) try out.append(a, p);
        }
        std.mem.sort(Promise, out.items, {}, byDue);
        return out.items;
    }

    /// The open promises as the agent's prompt has them ("": none).
    pub fn promptText(s: *Store, a: std.mem.Allocator, now_s: i64, zone: zones.Zone) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const open = try s.openSorted(a);
        if (open.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "Your open promises to the owner (keep, move or drop each with `promise`; never let one pass in silence):\n");
        for (open) |p| {
            try out.print(a, "- p{d}, due {s}{s}: {s}", .{ p.id, try whenText(a, p.due, p.day_only, zone), if (p.due <= now_s) " (PAST ITS TIME)" else "", p.what });
            if (p.next.len > 0) try out.print(a, " Next: {s}", .{p.next});
            try out.append(a, '\n');
        }
        return out.items;
    }

    /// `/promises`: the open ones, soonest first, then the last closed.
    pub fn listing(s: *Store, a: std.mem.Allocator, now_s: i64, zone: zones.Zone) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.list.items.len == 0) return "No promises on record: the agent has not said it would do something later.";
        var out: std.ArrayList(u8) = .empty;
        const open = try s.openSorted(a);
        if (open.len == 0) try out.appendSlice(a, "No open promises.\n") else try out.print(a, "{d} open promise{s}, soonest first:\n", .{ open.len, if (open.len == 1) "" else "s" });
        for (open) |p| {
            try out.print(a, "p{d}  due {s}{s}  {s}: {s}\n", .{ p.id, try whenText(a, p.due, p.day_only, zone), if (p.due <= now_s) ", past its time" else "", p.conv, p.what });
            if (p.next.len > 0) try out.print(a, "  Next: {s}\n", .{p.next});
            if (p.moved > 0) try out.print(a, "  Moved {d} time{s}; last: {s}\n", .{ p.moved, if (p.moved == 1) "" else "s", if (p.note.len > 0) p.note else "no reason given" });
        }
        var shown: usize = 0;
        var i = s.list.items.len;
        while (i > 0 and shown < closed_shown) {
            i -= 1;
            const p = s.list.items[i];
            if (p.status == .open) continue;
            if (shown == 0) try out.appendSlice(a, "Closed, newest first:\n");
            shown += 1;
            var tb: [20]u8 = undefined;
            const day = util.isoTime(&tb, zone.local(p.closed))[0..10];
            try out.print(a, "p{d}  {s} {s}  {s}", .{ p.id, if (p.status == .kept) "kept" else "dropped", day, p.what });
            if (p.note.len > 0) try out.print(a, " ({s})", .{p.note});
            try out.append(a, '\n');
        }
        if (open.len > 0) try out.appendSlice(a, "/promise drop ID releases the agent from one.");
        return std.mem.trimEnd(u8, out.items, "\n");
    }
};

/// `p12` (or `P12`, or `12`) as 12.
pub fn parseId(text_in: []const u8) ?u32 {
    var s = std.mem.trim(u8, text_in, " \t\r\n\"");
    if (s.len > 0 and (s[0] == 'p' or s[0] == 'P')) s = s[1..];
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (n == 0) null else n;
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
        f.path = try std.fs.path.join(f.arena.allocator(), &.{ dir, "state", "promises.jsonl" });
    }

    fn deinit(f: *Fix) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
};

test "a_promise_time_is_a_day_or_a_minute_in_the_owners_time" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 2026-12-14 in UTC+1: the day ends at 22:59:59 UTC
    const day = parseBy("2026-12-14", .{ .fixed = 60 }).?;
    try t.expect(day.day_only);
    try t.expectEqual(util.parseIso("2026-12-14T22:59:59Z").?, day.at);
    try t.expectEqualStrings("2026-12-14", try whenText(a, day.at, true, .{ .fixed = 60 }));
    const minute = parseBy(" 2026-12-14 09:30 ", .{ .fixed = 60 }).?;
    try t.expect(!minute.day_only);
    try t.expectEqual(util.parseIso("2026-12-14T08:30:00Z").?, minute.at);
    try t.expectEqualStrings("2026-12-14 09:30", try whenText(a, minute.at, false, .{ .fixed = 60 }));
    try t.expectEqual(minute.at, parseBy("2026-12-14T09:30", .{ .fixed = 60 }).?.at);
    for ([_][]const u8{ "", "tomorrow", "2026-13-01", "2026-02-30", "2026-12-14 24:00", "2026-12-14 09.30", "14-12-2026", "2026-12-14 09:30:00" }) |bad| try t.expect(parseBy(bad, .{ .fixed = 0 }) == null);
    try t.expectEqual(42, parseId("p42").?);
    try t.expectEqual(42, parseId(" P42 ").?);
    try t.expectEqual(7, parseId("7").?);
    try t.expect(parseId("p0") == null and parseId("x") == null and parseId("") == null);
}

test "a_promises_time_goes_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // typed in December: a time in July, and in the winter
    for ([_][2][]const u8{ .{ "2027-07-10 10:00", "2027-07-10T08:00:00Z" }, .{ "2027-01-10 10:00", "2027-01-10T09:00:00Z" } }) |x| {
        const got = parseBy(x[0], zones.warsaw).?;
        try t.expectEqual(util.parseIso(x[1]).?, got.at);
        try t.expectEqualStrings(x[0], try whenText(a, got.at, false, zones.warsaw));
    }
    // a day alone is over with its last second, 23 or 25 hours long too
    for ([_][2][]const u8{ .{ "2027-07-10", "2027-07-10T21:59:59Z" }, .{ "2026-03-29", "2026-03-29T21:59:59Z" }, .{ "2026-10-25", "2026-10-25T22:59:59Z" } }) |x| {
        const got = parseBy(x[0], zones.warsaw).?;
        try t.expectEqual(util.parseIso(x[1]).?, got.at);
        try t.expectEqualStrings(x[0], try whenText(a, got.at, true, zones.warsaw));
    }
    // and where the day's last hour comes twice (Santiago) or its first is left out (Beirut)
    const santiago = try zones.ruleZone(a, "<-04>4<-03>,M9.1.6/24,M4.1.6/24", 1775000000);
    const beirut = try zones.ruleZone(a, "EET-2EEST,M3.5.0/0,M10.5.0/0", 1775000000);
    try t.expectEqual(util.parseIso("2026-04-05T03:59:59Z").?, parseBy("2026-04-04", santiago).?.at);
    try t.expectEqual(util.parseIso("2026-03-28T21:59:59Z").?, parseBy("2026-03-28", beirut).?.at);
    try t.expectEqual(util.parseIso("2026-03-29T20:59:59Z").?, parseBy("2026-03-29", beirut).?.at);
}

test "a_promise_is_kept_moved_or_dropped_and_one_past_its_time_is_given_once" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    const now = util.parseIso("2026-12-11T10:00:00Z").?;
    try t.expectEqualStrings("", try s.promptText(a, now, .{ .fixed = 0 }));
    try t.expect(std.mem.startsWith(u8, try s.listing(a, now, .{ .fixed = 0 }), "No promises on record"));
    const fri = parseBy("2026-12-14", .{ .fixed = 0 }).?;
    const sat = parseBy("2026-12-12 09:00", .{ .fixed = 0 }).?;
    try t.expectEqual(1, (try s.make("main", "check whether the refund from the airline arrived", "look at the bank statement", fri, now, &.{})).made);
    try t.expectEqual(2, (try s.make("main", "send the flat shortlist", "", sat, now, &.{})).made);
    // the same promise in other words: the one there is
    try t.expectEqual(1, (try s.make("main", "check whether the airline refund arrived", "", fri, now, &.{})).same);
    // another conversation's is its own; one that shares a word is not the same
    try t.expectEqual(3, (try s.make("terminal", "send the flat shortlist", "", sat, now, &.{})).made);
    try t.expectEqual(4, (try s.make("main", "send the flat shortlist to Marek's lawyer with the two contracts", "", fri, now, &.{})).made);
    try t.expectError(error.Past, s.make("main", "call the plumber", "", .{ .at = now, .day_only = false }, now, &.{}));
    try t.expectError(error.EmptyPromise, s.make("main", "  ", "", fri, now, &.{}));
    // in front of the agent: soonest first
    try t.expectEqualStrings(
        \\Your open promises to the owner (keep, move or drop each with `promise`; never let one pass in silence):
        \\- p2, due 2026-12-12 09:00: send the flat shortlist
        \\- p3, due 2026-12-12 09:00: send the flat shortlist
        \\- p1, due 2026-12-14: check whether the refund from the airline arrived Next: look at the bank statement
        \\- p4, due 2026-12-14: send the flat shortlist to Marek's lawyer with the two contracts
        \\
    , try s.promptText(a, now, .{ .fixed = 0 }));
    // nothing is past its time yet
    try t.expectEqual(0, (try s.takeOverdue(a, now)).len);
    // Saturday 09:00 passes: two are given, once
    const later = sat.at + 60;
    const over = try s.takeOverdue(a, later);
    try t.expectEqual(2, over.len);
    try t.expectEqual(2, over[0].id);
    try t.expectEqualStrings("terminal", over[1].conv);
    try t.expectEqual(0, (try s.takeOverdue(a, later)).len);
    try t.expect(std.mem.indexOf(u8, try s.promptText(a, later, .{ .fixed = 0 }), "- p2, due 2026-12-12 09:00 (PAST ITS TIME): send the flat shortlist\n") != null);
    // moved with a reason: due later, and given again if that passes too
    try t.expectError(error.Past, s.move(2, sat, "x", later, &.{}));
    const sun = parseBy("2026-12-13", .{ .fixed = 0 }).?;
    try t.expectEqual(Closed.ok, try s.move(2, sun, "two agents have not answered yet", later, &.{}));
    try t.expectEqual(0, (try s.takeOverdue(a, later)).len);
    try t.expectEqual(1, (try s.takeOverdue(a, sun.at + 1)).len);
    // kept, dropped; a closed one is not closed again
    try t.expectEqual(Closed.ok, try s.close(2, .kept, "sent five flats", sun.at + 2, &.{}));
    try t.expectEqual(Closed.closed, try s.close(2, .dropped, "x", sun.at + 3, &.{}));
    try t.expectEqual(Closed.closed, try s.move(2, fri, "x", sun.at + 3, &.{}));
    try t.expectEqual(Closed.ok, try s.close(3, .dropped, "the owner found a flat", sun.at + 4, &.{}));
    try t.expectEqual(Closed.none, try s.close(99, .kept, "", sun.at + 4, &.{}));
    try t.expectEqual(2, s.openCount());
    // a kept one frees its words: the same may be promised again
    try t.expectEqual(5, (try s.make("main", "send the flat shortlist", "", fri, sun.at + 5, &.{})).made);
    const listing = try s.listing(a, sun.at + 5, .{ .fixed = 0 });
    try t.expect(std.mem.startsWith(u8, listing, "3 open promises, soonest first:\np1  due 2026-12-14  main: check whether the refund from the airline arrived\n  Next: look at the bank statement\n"));
    try t.expect(std.mem.indexOf(u8, listing, "Closed, newest first:\np3  dropped 2026-12-14  send the flat shortlist (the owner found a flat)\np2  kept 2026-12-14  send the flat shortlist (sent five flats)\n") != null);
    try t.expect(std.mem.endsWith(u8, listing, "/promise drop ID releases the agent from one."));
    // read again: as it was
    var again = try Store.load(t.allocator, t.io, f.path);
    defer again.deinit();
    try t.expectEqual(5, again.list.items.len);
    try t.expectEqual(6, again.next);
    try t.expectEqual(1, again.list.items[1].moved);
    try t.expectEqualStrings(listing, try again.listing(a, sun.at + 5, .{ .fixed = 0 }));
}

test "a_promise_keeps_no_stored_value_thirty_are_open_at_most_and_open_ones_outlast_the_closed" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    const now: i64 = 1000;
    const due: When = .{ .at = 5000, .day_only = false };
    const secrets = [_]scrub.Secret{.{ .name = "bank", .value = "hunter2-hunter2" }};
    _ = try s.make("main", "log in with hunter2-hunter2 and\ncheck the balance", "use hunter2-hunter2", due, now, &secrets);
    const file = try Io.Dir.cwd().readFileAlloc(t.io, f.path, a, .unlimited);
    try t.expect(std.mem.indexOf(u8, file, "hunter2") == null);
    try t.expect(std.mem.indexOf(u8, file, " and check the balance") != null);
    for (1..max_open) |i| _ = try s.make("main", try std.fmt.allocPrint(a, "thing{d} alone{d}", .{ i, i }), "", due, now, &.{});
    try t.expectError(error.TooMany, s.make("main", "one too many", "", due, now, &.{}));
    // closed ones go, oldest first, past the limit; an open one never does
    for (2..max_open + 1) |id| try t.expectEqual(Closed.ok, try s.close(@intCast(id), .kept, "", now, &.{}));
    for (0..max_kept + 20) |i| {
        const made = try s.make("main", try std.fmt.allocPrint(a, "round{d} only{d}", .{ i, i }), "", due, now, &.{});
        try t.expectEqual(Closed.ok, try s.close(made.made, .dropped, "no longer needed", now, &.{}));
    }
    try t.expect(s.list.items.len <= max_kept + 1);
    try t.expectEqual(1, s.openCount());
    try t.expectEqual(1, s.list.items[0].id);
    try t.expectEqual(Status.open, s.list.items[0].status);
    try t.expectEqual(max_open + max_kept + 20, s.list.items[s.list.items.len - 1].id);
}
