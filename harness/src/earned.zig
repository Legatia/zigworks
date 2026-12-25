//! What the agent has earned: harness counts how the owner answers its
//! questions for approval, by the rules line "Always" would add for the
//! call (`state/earned.jsonl`).
//!
//! A line allowed often, on several days, and not refused since, is said
//! so in its next question: '"Always" would end the asking.' That is all:
//! harness adds no rule and widens nothing by itself. The owner presses
//! Always or goes on being asked, and one refusal starts the count again.
//! `/record` shows the counts.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const Io = std.Io;

/// Allowed at least this many times …
pub const min_allowed = 5;
/// … on at least this many of the owner's days, is earned.
pub const min_days = 3;
/// Lines counted at most; past that, the one answered longest ago goes.
pub const max_kept = 200;
/// Earned lines `/record` lists at most.
const shown = 10;

pub const Entry = struct {
    /// The rules section the line would go in (`agent:main`).
    section: []u8,
    /// The line "Always" would add.
    line: []u8,
    /// Times allowed (once, or for 24 hours) since the last refusal.
    allowed: u32 = 0,
    /// On how many days.
    days: u32 = 0,
    /// The owner's day of the last answer.
    last_day: i64 = 0,

    fn deinit(e: *Entry, gpa: std.mem.Allocator) void {
        gpa.free(e.section);
        gpa.free(e.line);
    }
};

pub const Earned = struct { allowed: u32, days: u32 };

/// Every answer counted, whatever the call.
pub const Totals = struct {
    allowed: u64 = 0,
    refused: u64 = 0,
    /// The owner's day the count began; 0: nothing counted yet.
    since: i64 = 0,
};

/// What a question says of a line that is earned.
pub fn hint(a: std.mem.Allocator, e: Earned) ![]const u8 {
    return std.fmt.allocPrint(a, "\nYou have allowed this {d} times on {d} days and not refused it since: \"Always\" would end the asking.", .{ e.allowed, e.days });
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []u8,
    list: std.ArrayList(Entry) = .empty,
    totals: Totals = .{},
    mutex: Io.Mutex = .init,

    /// Reads the counts (none yet: empty). A line that does not read is
    /// left out.
    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) !Store {
        var s: Store = .{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, path) };
        errdefer s.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20)) catch return s;
        var lines = std.mem.splitScalar(u8, file, '\n');
        while (lines.next()) |text| {
            const v = jv.parse(a, text) orelse continue;
            if (jv.int(jv.get(v, "since"))) |since| {
                s.totals = .{
                    .allowed = @intCast(@max(0, jv.int(jv.get(v, "allowed")) orelse 0)),
                    .refused = @intCast(@max(0, jv.int(jv.get(v, "refused")) orelse 0)),
                    .since = since,
                };
                continue;
            }
            const line = jv.str(jv.get(v, "line")) orelse continue;
            const section = jv.str(jv.get(v, "section")) orelse continue;
            if (line.len == 0 or s.list.items.len >= max_kept) continue;
            var e: Entry = .{
                .section = try gpa.dupe(u8, section),
                .line = undefined,
                .allowed = @intCast(std.math.clamp(jv.int(jv.get(v, "allowed")) orelse 0, 0, std.math.maxInt(u32))),
                .days = @intCast(std.math.clamp(jv.int(jv.get(v, "days")) orelse 0, 0, std.math.maxInt(u32))),
                .last_day = jv.int(jv.get(v, "last_day")) orelse 0,
            };
            e.line = gpa.dupe(u8, line) catch |err| {
                gpa.free(e.section);
                return err;
            };
            s.list.append(gpa, e) catch |err| {
                e.deinit(gpa);
                return err;
            };
        }
        return s;
    }

    pub fn deinit(s: *Store) void {
        for (s.list.items) |*e| e.deinit(s.gpa);
        s.list.deinit(s.gpa);
        s.gpa.free(s.path);
    }

    fn save(s: *Store) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        try out.print(s.gpa, "{{\"since\":{d},\"allowed\":{d},\"refused\":{d}}}\n", .{ s.totals.since, s.totals.allowed, s.totals.refused });
        for (s.list.items) |e| {
            try out.appendSlice(s.gpa, "{\"section\":");
            try util.jsonString(&out, s.gpa, e.section);
            try out.appendSlice(s.gpa, ",\"line\":");
            try util.jsonString(&out, s.gpa, e.line);
            try out.print(s.gpa, ",\"allowed\":{d},\"days\":{d},\"last_day\":{d}}}\n", .{ e.allowed, e.days, e.last_day });
        }
        if (std.fs.path.dirname(s.path)) |dir| try Io.Dir.cwd().createDirPath(s.io, dir);
        try util.writeReplaceOwnerOnly(s.io, s.path, out.items);
    }

    fn find(s: *Store, section: []const u8, line: []const u8) ?usize {
        for (s.list.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.line, line) and std.mem.eql(u8, e.section, section)) return i;
        }
        return null;
    }

    fn drop(s: *Store, i: usize) void {
        var e = s.list.orderedRemove(i);
        e.deinit(s.gpa);
    }

    /// The owner allowed a call, once or for 24 hours, on their day `day`.
    /// `line`: what "Always" would have added (null: it was not offered).
    pub fn allowed(s: *Store, section: []const u8, line: ?[]const u8, day: i64) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.totals.since == 0) s.totals.since = day;
        s.totals.allowed += 1;
        if (line) |l| {
            if (s.find(section, l)) |i| {
                const e = &s.list.items[i];
                e.allowed +|= 1;
                if (e.last_day != day) e.days +|= 1;
                e.last_day = day;
            } else {
                if (s.list.items.len >= max_kept) {
                    var oldest: usize = 0;
                    for (s.list.items, 0..) |e, i| {
                        if (e.last_day < s.list.items[oldest].last_day) oldest = i;
                    }
                    s.drop(oldest);
                }
                const sec = try s.gpa.dupe(u8, section);
                errdefer s.gpa.free(sec);
                const own = try s.gpa.dupe(u8, l);
                errdefer s.gpa.free(own);
                try s.list.append(s.gpa, .{ .section = sec, .line = own, .allowed = 1, .days = 1, .last_day = day });
            }
        }
        try s.save();
    }

    /// The owner refused a call: its line's count starts again.
    pub fn refused(s: *Store, section: []const u8, line: ?[]const u8, day: i64) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.totals.since == 0) s.totals.since = day;
        s.totals.refused += 1;
        if (line) |l| if (s.find(section, l)) |i| s.drop(i);
        try s.save();
    }

    /// The owner pressed Always: the line is a rule now, and not counted.
    pub fn ruled(s: *Store, section: []const u8, line: []const u8, day: i64) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.totals.since == 0) s.totals.since = day;
        s.totals.allowed += 1;
        if (s.find(section, line)) |i| s.drop(i);
        try s.save();
    }

    /// Whether `line` is earned in `section`, and by how much.
    pub fn earned(s: *Store, section: []const u8, line: []const u8) ?Earned {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const e = s.list.items[s.find(section, line) orelse return null];
        if (e.allowed < min_allowed or e.days < min_days) return null;
        return .{ .allowed = e.allowed, .days = e.days };
    }

    pub fn totalsNow(s: *Store) Totals {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.totals;
    }

    /// The earned lines for `/record`, the most allowed first; "": none.
    pub fn listing(s: *Store, a: std.mem.Allocator) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var got: std.ArrayList(Entry) = .empty;
        for (s.list.items) |e| {
            if (e.allowed >= min_allowed and e.days >= min_days) try got.append(a, e);
        }
        if (got.items.len == 0) return "";
        std.mem.sort(Entry, got.items, {}, struct {
            fn more(_: void, x: Entry, y: Entry) bool {
                return x.allowed > y.allowed;
            }
        }.more);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "Allowed often and not refused since (Always in its next question would end the asking):\n");
        for (got.items[0..@min(got.items.len, shown)]) |e| {
            try out.print(a, "- {s}  [{s}]: {d} times on {d} days\n", .{ e.line, e.section, e.allowed, e.days });
        }
        if (got.items.len > shown) try out.print(a, "and {d} more.\n", .{got.items.len - shown});
        return out.items;
    }
};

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
        f.path = try std.fs.path.join(f.arena.allocator(), &.{ dir, "state", "earned.jsonl" });
    }

    fn deinit(f: *Fix) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
};

test "a_line_is_earned_by_five_yeses_on_three_days_and_one_refusal_starts_it_again" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const ls = "allow shell@host ls *";
    {
        var s = try Store.load(t.allocator, t.io, f.path);
        defer s.deinit();
        try t.expect(s.earned("agent:main", ls) == null);
        try t.expectEqualStrings("", try s.listing(a));
        // five times on one day is not enough, nor on two
        for (0..5) |_| try s.allowed("agent:main", ls, 100);
        try t.expect(s.earned("agent:main", ls) == null);
        try s.allowed("agent:main", ls, 101);
        try t.expect(s.earned("agent:main", ls) == null);
        try s.allowed("agent:main", ls, 103);
        try t.expectEqual(Earned{ .allowed = 7, .days = 3 }, s.earned("agent:main", ls).?);
        // another definition's, or another line, has its own count
        try t.expect(s.earned("agent:helper", ls) == null);
        try t.expect(s.earned("agent:main", "allow shell@host cat *") == null);
        // three days with too few yeses is not enough either
        for ([_]i64{ 100, 101, 102 }) |d| try s.allowed("agent:main", "allow fetch https://example.com/*", d);
        try t.expect(s.earned("agent:main", "allow fetch https://example.com/*") == null);
        // a call "Always" was not offered for counts in the totals alone
        try s.allowed("agent:main", null, 103);
        try t.expectEqual(Totals{ .allowed = 11, .refused = 0, .since = 100 }, s.totalsNow());
        try t.expectEqualStrings("\nYou have allowed this 7 times on 3 days and not refused it since: \"Always\" would end the asking.", try hint(a, s.earned("agent:main", ls).?));
        try t.expectEqualStrings("Allowed often and not refused since (Always in its next question would end the asking):\n- allow shell@host ls *  [agent:main]: 7 times on 3 days\n", try s.listing(a));
    }
    // it is in the file
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    try t.expectEqual(Earned{ .allowed = 7, .days = 3 }, s.earned("agent:main", ls).?);
    try t.expectEqual(11, s.totalsNow().allowed);
    // one refusal: the count starts again
    try s.refused("agent:main", ls, 104);
    try t.expect(s.earned("agent:main", ls) == null);
    try s.allowed("agent:main", ls, 104);
    try t.expect(s.earned("agent:main", ls) == null);
    try t.expectEqual(Totals{ .allowed = 12, .refused = 1, .since = 100 }, s.totalsNow());
    // made a rule with Always: counted no more
    for ([_]i64{ 105, 106, 107, 107, 107 }) |d| try s.allowed("agent:main", ls, d);
    try t.expect(s.earned("agent:main", ls) != null);
    try s.ruled("agent:main", ls, 108);
    try t.expect(s.earned("agent:main", ls) == null);
    try t.expectEqual(18, s.totalsNow().allowed);
}

test "two_hundred_lines_are_counted_at_most_and_the_one_answered_longest_ago_goes" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    for (0..max_kept) |i| try s.allowed("agent:main", try std.fmt.allocPrint(a, "allow shell@host tool{d} *", .{i}), @intCast(500 + i));
    try t.expectEqual(max_kept, s.list.items.len);
    try s.allowed("agent:main", "allow shell@host new *", 900);
    try t.expectEqual(max_kept, s.list.items.len);
    try t.expect(s.find("agent:main", "allow shell@host tool0 *") == null);
    try t.expect(s.find("agent:main", "allow shell@host tool1 *") != null);
    try t.expect(s.find("agent:main", "allow shell@host new *") != null);
    // a file that is not the record reads as none
    try util.writeReplace(t.io, f.path, "not json\n{\"line\":\"\"}\n{\"section\":\"agent:main\",\"line\":\"allow shell@host ls *\",\"allowed\":9,\"days\":4,\"last_day\":7}\n");
    var again = try Store.load(t.allocator, t.io, f.path);
    defer again.deinit();
    try t.expectEqual(1, again.list.items.len);
    try t.expectEqual(Earned{ .allowed = 9, .days = 4 }, again.earned("agent:main", "allow shell@host ls *").?);
}

test "many_answers_on_many_lines_keep_the_count_exact_and_the_file_small" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var s = try Store.load(t.allocator, t.io, f.path);
    defer s.deinit();
    var prng: std.Random.DefaultPrng = .init(0xea12);
    const rnd = prng.random();
    var yes: u64 = 0;
    var no: u64 = 0;
    for (0..3000) |i| {
        const line = try std.fmt.allocPrint(a, "allow shell@host tool{d} *", .{rnd.uintLessThan(u32, 400)});
        const day: i64 = @intCast(1000 + i / 20);
        switch (rnd.uintLessThan(u8, 10)) {
            0 => {
                try s.refused("agent:main", line, day);
                no += 1;
            },
            1 => {
                try s.ruled("agent:main", line, day);
                yes += 1;
            },
            2 => {
                try s.allowed("agent:main", null, day);
                yes += 1;
            },
            else => {
                try s.allowed("agent:main", line, day);
                yes += 1;
            },
        }
        try t.expect(s.list.items.len <= max_kept);
    }
    try t.expectEqual(Totals{ .allowed = yes, .refused = no, .since = 1000 }, s.totalsNow());
    // what is earned is earned by the rule, whatever the order
    for (s.list.items) |e| {
        try t.expect(e.days <= e.allowed and e.allowed > 0);
        try t.expectEqual(e.allowed >= min_allowed and e.days >= min_days, s.earned(e.section, e.line) != null);
    }
    var again = try Store.load(t.allocator, t.io, f.path);
    defer again.deinit();
    try t.expectEqual(s.list.items.len, again.list.items.len);
    try t.expectEqual(s.totalsNow(), again.totalsNow());
    const size = (try Io.Dir.cwd().readFileAlloc(t.io, f.path, a, .unlimited)).len;
    try t.expect(size < 40000);
}
