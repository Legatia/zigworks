//! Cuts what is heard into turns by loudness. Sound arrives as 20 ms
//! frames of 8 kHz samples. Three loud frames in a row start a turn, which
//! also takes the 200 ms before them; a pause ends it; a longest time cuts
//! it. There is no model of speech here: a noisy line is one long turn.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const frame_len = 160;
pub const frame_ms = 20;
pub const rate = 8000;

pub const Settings = struct {
    /// A frame whose root mean square is above this is loud (of 32767).
    level: u32 = 500,
    /// This much quiet ends a turn.
    pause_ms: u32 = 700,
    /// A turn is cut at this length; what follows is the next turn.
    longest_ms: u32 = 30_000,
};

/// Loud frames in a row that start a turn.
const start_frames = 3;
/// Frames kept from before a turn started.
const before_frames = 10;
/// A turn with less loud sound than this is dropped: a click, not a word.
const least_loud_ms = 100;
/// Quiet kept at the end of a turn.
const tail_ms = 100;

pub fn rms(frame: []const i16) u32 {
    if (frame.len == 0) return 0;
    var sum: u64 = 0;
    for (frame) |s| sum += @as(u64, @intCast(@as(i64, s) * s));
    return @intCast(std.math.sqrt(sum / frame.len));
}

pub const Cutter = struct {
    gpa: Allocator,
    s: Settings = .{},
    before: [before_frames][frame_len]i16 = undefined,
    before_n: usize = 0,
    before_next: usize = 0,
    turn: std.ArrayList(i16) = .empty,
    in_turn: bool = false,
    loud_run: u32 = 0,
    quiet_run: u32 = 0,
    /// Loud frames in the turn so far.
    loud_frames: u32 = 0,

    pub fn deinit(c: *Cutter) void {
        @memset(c.turn.items, 0);
        c.turn.deinit(c.gpa);
    }

    /// Takes one frame. Gives back a turn when this frame ended one: the
    /// caller owns it (and frees it with `gpa`).
    pub fn push(c: *Cutter, frame: *const [frame_len]i16) !?[]i16 {
        const loud = rms(frame) > c.s.level;
        if (loud) {
            c.loud_run += 1;
            c.quiet_run = 0;
        } else {
            c.loud_run = 0;
            c.quiet_run += 1;
        }
        if (!c.in_turn) {
            if (c.loud_run < start_frames) {
                c.before[c.before_next] = frame.*;
                c.before_next = (c.before_next + 1) % before_frames;
                c.before_n = @min(c.before_n + 1, before_frames);
                return null;
            }
            c.in_turn = true;
            c.loud_frames = start_frames;
            // oldest first
            for (0..c.before_n) |i| try c.turn.appendSlice(c.gpa, &c.before[(c.before_next + before_frames - c.before_n + i) % before_frames]);
            c.before_n = 0;
            try c.turn.appendSlice(c.gpa, frame);
            return null;
        }
        try c.turn.appendSlice(c.gpa, frame);
        if (loud) c.loud_frames += 1;
        if (c.quiet_run * frame_ms >= c.s.pause_ms) {
            // the pause itself is not part of what was said
            const cut = (c.quiet_run * frame_ms - @min(tail_ms, c.quiet_run * frame_ms)) / frame_ms * frame_len;
            c.turn.shrinkRetainingCapacity(c.turn.items.len - cut);
            return c.finish();
        }
        if (c.turn.items.len >= @as(usize, c.s.longest_ms) * rate / 1000) return c.finish();
        return null;
    }

    /// The turn under way, when the call ends in the middle of one.
    pub fn flush(c: *Cutter) !?[]i16 {
        if (!c.in_turn) return null;
        return c.finish();
    }

    fn finish(c: *Cutter) !?[]i16 {
        const enough = c.loud_frames * frame_ms >= least_loud_ms;
        c.in_turn = false;
        c.loud_frames = 0;
        c.loud_run = 0;
        c.before_n = 0;
        if (!enough) {
            @memset(c.turn.items, 0);
            c.turn.clearRetainingCapacity();
            return null;
        }
        return try c.turn.toOwnedSlice(c.gpa);
    }

    /// Whether someone is in the middle of saying something.
    pub fn speaking(c: *const Cutter) bool {
        return c.in_turn;
    }

    /// How much loud sound the turn under way has, in ms: what decides
    /// that the other person has started to talk.
    pub fn loudMs(c: *const Cutter) u32 {
        return if (c.in_turn) c.loud_frames * frame_ms else 0;
    }
};

const testing = std.testing;

const quiet: [frame_len]i16 = @splat(0);
const loud_frame = blk: {
    var f: [frame_len]i16 = undefined;
    for (&f, 0..) |*s, i| s.* = if (i % 8 < 4) 4000 else -4000;
    break :blk f;
};

/// Feeds frames: 'L' loud, '.' quiet. The lengths of the turns that came out, in ms.
fn run(c: *Cutter, comptime pattern: []const u8, out: *std.ArrayList(u32)) !void {
    for (pattern) |ch| {
        if (try c.push(if (ch == 'L') &loud_frame else &quiet)) |t| {
            defer testing.allocator.free(t);
            try out.append(testing.allocator, @intCast(t.len * 1000 / rate));
        }
    }
}

test "loudness_is_the_root_mean_square" {
    try testing.expectEqual(@as(u32, 0), rms(&quiet));
    try testing.expectEqual(@as(u32, 4000), rms(&loud_frame));
    try testing.expectEqual(@as(u32, 0), rms(&.{}));
    try testing.expectEqual(@as(u32, 32768), rms(&.{ -32768, -32768 }));
}

test "a_pause_ends_a_turn_and_the_turn_keeps_what_came_just_before_it" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 200 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    // 4 quiet, 10 loud, then quiet: ended by the tenth quiet frame
    try run(&c, "....LLLLLLLLLL.........", &got);
    try testing.expectEqual(@as(usize, 0), got.items.len);
    try testing.expect(c.speaking());
    try testing.expectEqual(@as(u32, 200), c.loudMs());
    try run(&c, ".", &got);
    try testing.expect(!c.speaking());
    try testing.expectEqual(@as(u32, 0), c.loudMs());
    // 4 frames before + 10 loud + 100 ms of the pause
    try testing.expectEqualSlices(u32, &.{(4 + 10 + 5) * 20}, got.items);
}

test "a_short_pause_does_not_end_a_turn" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 200 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, "LLLLL.....LLLLL..........", &got);
    try testing.expectEqualSlices(u32, &.{(5 + 5 + 5 + 5) * 20}, got.items);
}

test "only_the_last_200_ms_before_a_turn_are_kept" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 100 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, @as([40]u8, @splat('.')) ++ "LLLLLL.....", &got);
    // 8 quiet and the first 2 loud frames were waiting; then 4 loud and 5 quiet
    try testing.expectEqualSlices(u32, &.{(10 + 4 + 5) * 20}, got.items);
}

test "a_click_is_not_a_turn" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 100 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    // two loud frames never start one; four start one that is too short to keep
    try run(&c, "..LL......LLLL.....", &got);
    try testing.expectEqual(@as(usize, 0), got.items.len);
    try testing.expect(!c.speaking());
    // and what follows is heard as usual
    try run(&c, "LLLLLLLL.....", &got);
    try testing.expectEqual(@as(usize, 1), got.items.len);
}

test "a_turn_is_cut_at_its_longest_and_goes_on_as_the_next" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 100, .longest_ms = 400 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, @as([50]u8, @splat('L')) ++ ".....", &got);
    // 400, 400, then 10 loud frames and the tail
    try testing.expectEqualSlices(u32, &.{ 400, 400, (10 + 5) * 20 }, got.items);
}

test "a_call_that_ends_mid_turn_gives_the_turn_up" {
    var c: Cutter = .{ .gpa = testing.allocator };
    defer c.deinit();
    try testing.expect((try c.flush()) == null);
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, "LLLLLLLL", &got);
    const t = (try c.flush()).?;
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(usize, 8 * frame_len), t.len);
    try testing.expect(!c.speaking());
}

test "sound_below_the_level_is_quiet" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .level = 5000, .pause_ms = 100 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, "LLLLLLLLLL.....", &got);
    try testing.expectEqual(@as(usize, 0), got.items.len);
}
