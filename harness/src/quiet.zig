//! Quiet hours: while they last, the posts and questions of runs nobody
//! waits on (schedules, briefs, triggers, workflows) go at once but
//! without a sound (Telegram's `disable_notification`), unless the
//! trigger or workflow is urgent. The `/quiet` switch and hours are
//! `state/quiet`, written whole.
const std = @import("std");
const config = @import("config.zig");
const util = @import("util.zig");
const zones = @import("zones.zig");
const Io = std.Io;

/// The hours `/quiet on` takes when none are set.
pub const default_hours: config.Quiet = .{ .start = 22 * 60, .end = 7 * 60 };

/// A post held for a digest by a harness of before (`state/quiet`'s
/// `held`): sent once at the next start, then dropped from the file.
pub const Old = struct {
    conv: []const u8 = "main",
    by: []const u8 = "",
    agent: []const u8 = "main",
    rid: u64 = 0,
    text: []const u8 = "",
    buttons: []const []const u8 = &.{},
    undo: []const u8 = "",
    /// An inbox item held instead of shown; 0: a post.
    item: u64 = 0,
    private: bool = false,
};

/// "22:00–07:00".
pub fn hoursText(buf: *[24]u8, q: config.Quiet) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}–{d:0>2}:{d:0>2}", .{ q.start / 60, q.start % 60, q.end / 60, q.end % 60 }) catch "";
}

/// The owner's minute of the day at `now_s`.
pub fn minuteOf(now_s: i64, zone: zones.Zone) u16 {
    return zone.minute(now_s);
}

/// When quiet hours `q` next end after `now_s` (Unix seconds).
pub fn endAfter(q: config.Quiet, now_s: i64, zone: zones.Zone) i64 {
    return zone.next(now_s, q.end);
}

/// "HH:MM", the owner's time.
pub fn clock(buf: *[8]u8, secs: i64, zone: zones.Zone) []const u8 {
    const m = minuteOf(secs, zone);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) catch "";
}

/// The state file as written.
const File = struct {
    v: u32 = 1,
    /// "on", "off", or null: as config.ini says.
    @"switch": ?[]const u8 = null,
    /// "HH:MM-HH:MM" set with /quiet; null: config.ini's.
    hours: ?[]const u8 = null,
};

/// The state file as a harness of before wrote it.
const OldFile = struct {
    held: []const Old = &.{},
};

/// The `/quiet` switch and hours, as `state/quiet` keeps them; every
/// change is written whole before the caller goes on.
pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    /// /quiet on|off; null: as config.ini says.
    on: ?bool = null,
    /// Hours set with /quiet; null: config.ini's.
    hours: ?config.Quiet = null,
    /// Posts a harness of before held for a digest; sent at start.
    old: []const Old = &.{},
    /// The urgent triggers and workflows: `trigger:NAME`, `workflow:NAME`.
    urgent_arena: std.heap.ArenaAllocator,
    urgent: []const []const u8 = &.{},

    pub fn init(gpa: std.mem.Allocator, io: Io, path: []const u8) Store {
        return .{ .gpa = gpa, .io = io, .path = path, .arena = .init(gpa), .urgent_arena = .init(gpa) };
    }

    pub fn deinit(s: *Store) void {
        s.arena.deinit();
        s.urgent_arena.deinit();
    }

    /// Reads the file (none: as config.ini says).
    pub fn load(s: *Store) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const a = s.arena.allocator();
        const text = Io.Dir.cwd().readFileAlloc(s.io, s.path, a, .limited(64 << 20)) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const f = try std.json.parseFromSliceLeaky(File, a, text, opts);
        s.on = if (f.@"switch") |w| (if (std.mem.eql(u8, w, "on")) true else if (std.mem.eql(u8, w, "off")) false else null) else null;
        s.hours = if (f.hours) |h| config.parseQuiet(h) catch null else null;
        s.old = (std.json.parseFromSliceLeaky(OldFile, a, text, opts) catch OldFile{}).held;
    }

    /// Writes the file whole (under the mutex).
    fn save(s: *Store) !void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var hb: [16]u8 = undefined;
        const f: File = .{
            .@"switch" = if (s.on) |on| (if (on) "on" else "off") else null,
            .hours = if (s.hours) |h| config.formatQuiet(&hb, h) else null,
        };
        const text = try std.json.Stringify.valueAlloc(a, f, .{});
        try util.writeReplace(s.io, s.path, try std.mem.concat(a, u8, &.{ text, "\n" }));
    }

    /// The posts of before were sent: the file is written without them.
    pub fn dropOld(s: *Store) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.old = &.{};
        try s.save();
    }

    /// The quiet hours that apply: none after /quiet off; else /quiet's
    /// hours, else config.ini's, else 22:00–07:00 after /quiet on.
    pub fn effective(s: *Store, cfg: ?config.Quiet) ?config.Quiet {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.on) |on| if (!on) return null;
        if (s.hours) |h| return h;
        if (cfg) |h| return h;
        if (s.on) |on| if (on) return default_hours;
        return null;
    }

    /// `/quiet on|off` (and hours, when given); written.
    pub fn setSwitch(s: *Store, on: bool, hours: ?config.Quiet) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.on = on;
        if (hours) |h| s.hours = h;
        try s.save();
    }

    /// The urgent triggers and workflows from now on (`trigger:NAME`,
    /// `workflow:NAME`), when they differ from those kept.
    pub fn setUrgent(s: *Store, names: []const []const u8) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const same = names.len == s.urgent.len and for (names, s.urgent) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true;
        if (same) return;
        _ = s.urgent_arena.reset(.retain_capacity);
        const a = s.urgent_arena.allocator();
        const list_ = try a.alloc([]const u8, names.len);
        for (names, list_) |n, *o| o.* = try a.dupe(u8, n);
        s.urgent = list_;
    }

    /// Whether what started a run (`by`) is urgent: its trigger (an event
    /// trigger's or a schedule's of triggers.ini) or its workflow says so.
    pub fn isUrgent(s: *Store, by: []const u8) bool {
        var buf: [160]u8 = undefined;
        const key = urgentKey(&buf, by) orelse return false;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.urgent) |u| if (std.mem.eql(u8, u, key)) return true;
        return false;
    }
};

/// The urgent list's key of `by`: `trigger:NAME` for a trigger's and a
/// schedule's runs (a schedule of triggers.ini is a trigger section),
/// `workflow:NAME` for a workflow's steps.
fn urgentKey(buf: *[160]u8, by: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, by, ':') orelse return null;
    const kind = by[0..colon];
    var name = by[colon + 1 ..];
    if (std.mem.eql(u8, kind, "workflow")) {
        name = name[0 .. std.mem.indexOfScalar(u8, name, '/') orelse name.len];
        return std.fmt.bufPrint(buf, "workflow:{s}", .{name}) catch null;
    }
    if (std.mem.eql(u8, kind, "trigger") or std.mem.eql(u8, kind, "schedule")) return std.fmt.bufPrint(buf, "trigger:{s}", .{name}) catch null;
    return null;
}

// ---- tests ----

const t = std.testing;

test "hours_read_and_wrap_midnight" {
    const night = try config.parseQuiet("22:00-07:00");
    try t.expect(night.inside(22 * 60));
    try t.expect(night.inside(3 * 60));
    try t.expect(night.inside(6 * 60 + 59));
    try t.expect(!night.inside(7 * 60));
    try t.expect(!night.inside(12 * 60));
    try t.expect(!night.inside(21 * 60 + 59));
    const nap = try config.parseQuiet("13:30-15:00");
    try t.expect(nap.inside(14 * 60));
    try t.expect(!nap.inside(15 * 60));
    try t.expect(!nap.inside(3 * 60));
    // the end after a time inside, and after one outside: the next one
    const day0: i64 = 20_000 * 86400;
    try t.expectEqual(day0 + 86400 + 7 * 3600, endAfter(night, day0 + 23 * 3600, .{ .fixed = 0 }));
    try t.expectEqual(day0 + 7 * 3600, endAfter(night, day0 + 3 * 3600, .{ .fixed = 0 }));
    try t.expectEqual(day0 + 86400 + 7 * 3600, endAfter(night, day0 + 12 * 3600, .{ .fixed = 0 }));
    // the owner's time: 07:00 at +01:00 is 06:00 UTC
    try t.expectEqual(day0 + 6 * 3600, endAfter(night, day0 + 2 * 3600, .{ .fixed = 60 }));
    try t.expectEqual(2 * 60 + 30, minuteOf(day0 + 30 * 60, .{ .fixed = 120 }));
    var hb: [24]u8 = undefined;
    try t.expectEqualStrings("22:00–07:00", hoursText(&hb, night));
}

test "quiet_hours_end_by_that_moments_offset" {
    const night = try config.parseQuiet("22:00-07:00");
    const iso = util.parseIso;
    // the nights the clocks change: 07:00 is an hour sooner, or later
    try t.expectEqual(iso("2026-03-29T05:00:00Z").?, endAfter(night, iso("2026-03-28T22:00:00Z").?, zones.warsaw));
    try t.expectEqual(iso("2026-10-25T06:00:00Z").?, endAfter(night, iso("2026-10-24T21:00:00Z").?, zones.warsaw));
    var cb: [8]u8 = undefined;
    try t.expectEqualStrings("10:00", clock(&cb, iso("2026-07-10T08:00:00Z").?, zones.warsaw));
    // an end the spring night leaves out: when the clocks have passed it
    try t.expectEqual(iso("2026-03-29T01:30:00Z").?, endAfter(try config.parseQuiet("22:00-02:30"), iso("2026-03-28T22:00:00Z").?, zones.warsaw));
    // one the autumn night has twice: what is inside the hours again, ends again
    const early = try config.parseQuiet("22:00-02:30");
    try t.expectEqual(iso("2026-10-25T00:30:00Z").?, endAfter(early, iso("2026-10-24T21:00:00Z").?, zones.warsaw));
    try t.expect(early.inside(minuteOf(iso("2026-10-25T01:10:00Z").?, zones.warsaw)));
    try t.expectEqual(iso("2026-10-25T01:30:00Z").?, endAfter(early, iso("2026-10-25T01:10:00Z").?, zones.warsaw));
}

test "the_switch_survives_a_restart_and_posts_held_before_are_read_once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "quiet" });
    {
        var s: Store = .init(t.allocator, t.io, path);
        defer s.deinit();
        try s.load();
        try t.expect(s.effective(null) == null);
        try s.setSwitch(true, null);
        try t.expectEqualDeep(default_hours, s.effective(null).?);
    }
    {
        var s: Store = .init(t.allocator, t.io, path);
        defer s.deinit();
        try s.load();
        try t.expectEqual(true, s.on.?);
        try t.expectEqual(0, s.old.len);
        // /quiet off: none apply, whatever config.ini says
        try s.setSwitch(false, null);
        try t.expect(s.effective(default_hours) == null);
        try s.setSwitch(true, try config.parseQuiet("23:00-06:30"));
        try t.expectEqual(23 * 60, s.effective(default_hours).?.start);
    }
    // a file of before, with posts held for a digest
    try tmp.dir.writeFile(t.io, .{ .sub_path = "quiet", .data = "{\"v\":1,\"switch\":\"on\",\"hours\":null,\"next\":3,\"held\":[{\"id\":1,\"at\":100,\"conv\":\"main\",\"by\":\"trigger:btc\",\"text\":\"[btc] BTC 64,200\",\"listed\":false},{\"id\":2,\"conv\":\"home\",\"by\":\"workflow:leak/ask\",\"item\":41,\"text\":\"[leak#3] Close the water main?\",\"buttons\":[\"Yes\"],\"undo\":\"u7-x\"}]}\n" });
    var s: Store = .init(t.allocator, t.io, path);
    defer s.deinit();
    try s.load();
    try t.expectEqual(true, s.on.?);
    try t.expectEqual(2, s.old.len);
    try t.expectEqualStrings("[btc] BTC 64,200", s.old[0].text);
    try t.expectEqual(41, s.old[1].item);
    try t.expectEqualStrings("home", s.old[1].conv);
    try t.expectEqualStrings("Yes", s.old[1].buttons[0]);
    try s.dropOld();
    var again: Store = .init(t.allocator, t.io, path);
    defer again.deinit();
    try again.load();
    try t.expectEqual(0, again.old.len);
    try t.expectEqual(true, again.on.?);
}

test "urgent_is_found_by_what_started_the_run" {
    var s: Store = .init(t.allocator, t.io, "unused");
    defer s.deinit();
    try s.setUrgent(&.{ "trigger:leak", "workflow:water" });
    try t.expect(s.isUrgent("trigger:leak"));
    // a schedule of triggers.ini is its section's
    try t.expect(s.isUrgent("schedule:leak"));
    try t.expect(s.isUrgent("workflow:water/close"));
    try t.expect(!s.isUrgent("workflow:watering/x"));
    try t.expect(!s.isUrgent("trigger:btc"));
    try t.expect(!s.isUrgent("owner"));
    try s.setUrgent(&.{});
    try t.expect(!s.isUrgent("trigger:leak"));
}
