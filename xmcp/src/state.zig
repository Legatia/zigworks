//! What xmcp read today, kept beside the x file: X bills reading by the post
//! and by the profile, so the posts read in a day (UTC) and the profiles
//! looked up on their own are counted, and a read that would take the two
//! together past the x file's `daily_posts` is not made. Also the newest
//! mention a person was shown, so "what is new" can be asked.
//!
//!   {"day":"2026-11-30","posts":42,"users":3,"lookups":1,"newest_mention":"1863000000000000000"}
//!
//! `users` is every profile X bills: those looked up (`lookups`) and the
//! authors that came with posts.
//!
//! X's prices (pay-per-use, docs.x.com, read 2026-11-30): a post read is
//! USD 0.005, a profile read USD 0.010.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");

pub const State = struct {
    day: []const u8 = "",
    posts: u64 = 0,
    users: u64 = 0,
    /// Profiles looked up on their own (x_user, an account's id): each
    /// counts toward the day's limit as a post does.
    lookups: u64 = 0,
    newest_mention: []const u8 = "",
};

/// The state at `path`; a fresh one when it isn't there or is another day's.
/// A file that can't be read as xmcp's is started again (it only counts).
pub fn load(a: Allocator, io: Io, path: []const u8, today: []const u8) !State {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .day = today },
    };
    const v = jv.parse(a, body) orelse return .{ .day = today };
    var s: State = .{
        .day = jv.str(jv.get(v, "day")) orelse "",
        .posts = @intCast(@max(0, jv.int(jv.get(v, "posts")) orelse 0)),
        .users = @intCast(@max(0, jv.int(jv.get(v, "users")) orelse 0)),
        .lookups = @intCast(@max(0, jv.int(jv.get(v, "lookups")) orelse 0)),
        .newest_mention = jv.str(jv.get(v, "newest_mention")) orelse "",
    };
    if (!std.mem.eql(u8, s.day, today)) {
        s.day = today;
        s.posts = 0;
        s.users = 0;
        s.lookups = 0;
    }
    return s;
}

pub fn save(a: Allocator, io: Io, path: []const u8, s: State) !?[]const u8 {
    const body = try std.fmt.allocPrint(a, "{{\"day\":\"{s}\",\"posts\":{d},\"users\":{d},\"lookups\":{d},\"newest_mention\":{f}}}\n", .{ s.day, s.posts, s.users, s.lookups, std.json.fmt(s.newest_mention, .{}) });
    replace(io, path, body) catch |e|
        return try std.fmt.allocPrint(a, "xmcp's state {s} couldn't be written ({s}): today's count of posts read is not kept", .{ path, @errorName(e) });
    return null;
}

/// Writes `data` beside `path` and renames it over: a crash or a full disk
/// midway leaves the old file whole, never half of the new one.
pub fn replace(io: Io, path: []const u8, data: []const u8) !void {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}.tmp-{s}", .{ path, &std.fmt.bytesToHex(rnd, .lower) });
    const cwd = Io.Dir.cwd();
    errdefer cwd.deleteFile(io, tmp) catch {};
    {
        var f = try cwd.createFile(io, tmp, .{ .exclusive = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
        try f.sync(io);
    }
    try cwd.rename(tmp, cwd, path, io);
}

pub const post_cents_x10: u64 = 5; // USD 0.005, in tenths of a cent
pub const user_cents_x10: u64 = 10; // USD 0.010

/// What today's reads cost at X's list prices, as "0.42".
pub fn cost(a: Allocator, s: State) ![]const u8 {
    const tenths = s.posts * post_cents_x10 + s.users * user_cents_x10;
    return std.fmt.allocPrint(a, "{d}.{d:0>3}", .{ tenths / 1000, tenths % 1000 });
}

/// Whether up to `asking` more reads (posts, or profiles looked up) fit
/// today's limit (0: none).
pub fn fits(s: State, limit: u32, asking: u32) bool {
    if (limit == 0) return true;
    return s.posts + s.lookups + asking <= limit;
}

/// Post ids are numbers too long for a 64-bit float: compared as decimal strings.
pub fn newer(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return x.len > y.len;
    return std.mem.order(u8, x, y) == .gt;
}

const t = std.testing;

test "posts_read_are_counted_per_day" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(a, &.{ try dir.dir.realPathFileAlloc(t.io, ".", a), "x.state.json" });
    var s = try load(a, t.io, path, "2026-11-30");
    try t.expectEqual(@as(u64, 0), s.posts);
    s.posts = 290;
    s.newest_mention = "1863000000000000001";
    try t.expect((try save(a, t.io, path, s)) == null);
    const same = try load(a, t.io, path, "2026-11-30");
    try t.expectEqual(@as(u64, 290), same.posts);
    try t.expect(fits(same, 300, 10) and !fits(same, 300, 11) and fits(same, 0, 1000));
    // a profile looked up takes room as a post does, and is kept
    s.lookups = 4;
    try t.expect((try save(a, t.io, path, s)) == null);
    const looked = try load(a, t.io, path, "2026-11-30");
    try t.expectEqual(@as(u64, 4), looked.lookups);
    try t.expect(fits(looked, 300, 6) and !fits(looked, 300, 7));
    const next = try load(a, t.io, path, "2026-12-01");
    try t.expectEqual(@as(u64, 0), next.posts);
    try t.expectEqual(@as(u64, 0), next.lookups);
    try t.expectEqualStrings("1863000000000000001", next.newest_mention);
    try t.expect(newer("1863000000000000010", "1863000000000000009"));
    try t.expect(newer("10", "9") and !newer("9", "10") and !newer("5", "5"));
    try t.expectEqualStrings("1.510", try cost(a, .{ .posts = 290, .users = 6 }));
}

test "a_file_is_replaced_whole_and_no_temporary_is_left" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = t.tmpDir(.{ .iterate = true });
    defer dir.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/x.state", .{dir.sub_path});
    try replace(t.io, path, "one\n");
    try replace(t.io, path, "two\n");
    try t.expectEqualStrings("two\n", try dir.dir.readFileAlloc(t.io, "x.state", a, .limited(100)));
    var n: usize = 0;
    var it = dir.dir.iterate();
    while (try it.next(t.io)) |_| n += 1;
    try t.expectEqual(1, n);
    // a folder that isn't there: an error, nothing left behind
    try t.expectError(error.FileNotFound, replace(t.io, ".zig-cache/tmp/none-such/x.state", "x"));
}
