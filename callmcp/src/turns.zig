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

/// Tells sound that is late from time that was quiet. Packets can stop for a
/// moment and then come all at once (a phone on a poor Wi-Fi, a busy
/// machine): that is one sentence, with no quiet in the middle of it. The
/// packets' timestamps say how much time lies between them, but only once
/// they are here, and a turn has to end when they stop for good. So time
/// with no packets is counted, and is given as quiet when it is long enough
/// to end the turn.
pub const Wait = struct {
    /// How many frames can pass without a packet before `tick` is called.
    const unseen = 4;
    /// Frames of time without a packet that the cutter was not given yet.
    owed: u32 = 0,
    /// It was given them: the turn is over, and a packet starts a new one.
    given: bool = false,
    /// The timestamp of the next packet if nothing is missing before it.
    next: ?u32 = null,

    /// 20 ms more without a packet: how many quiet frames the cutter gets now.
    pub fn tick(w: *Wait, c: *const Cutter) u32 {
        w.owed += 1;
        if ((c.quiet_run +| w.owed) *| frame_ms < c.s.pause_ms) return 0;
        defer w.owed = 0;
        w.given = true;
        return w.owed;
    }

    /// A packet of `samples` is here, and `lost` before it are not: how many
    /// quiet frames come before it.
    pub fn packet(w: *Wait, c: *const Cutter, stamp: u32, samples: usize, lost: u16) u32 {
        const due = w.next;
        const given = w.given;
        w.* = .{ .next = stamp +% @as(u32, @intCast(samples)) };
        if (due == null or given) return 0;
        const frames = (stamp -% due.?) / frame_len;
        // a timestamp that makes no sense: only what was lost counts. The
        // time was counted from `unseen` frames on, so a pause that much over
        // the limit can still be open here
        return if (frames <= c.s.pause_ms / frame_ms + unseen) frames else @min(lost, before_frames);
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

/// Feeds packets of one frame that come after `w.tick` was called `late` times.
fn packets(c: *Cutter, w: *Wait, stamp: *u32, late: usize, n: usize, out: *std.ArrayList(u32)) !void {
    for (0..late) |_| for (0..w.tick(c)) |_| try run(c, ".", out);
    for (0..n) |_| {
        for (0..w.packet(c, stamp.*, frame_len, 0)) |_| try run(c, ".", out);
        try run(c, "L", out);
        stamp.* +%= frame_len;
    }
}

test "sound_that_comes_late_gets_no_quiet_in_the_middle" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 400 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    var w: Wait = .{};
    var stamp: u32 = 0xFFFF_FF00; // timestamps wrap in the middle
    try packets(&c, &w, &stamp, 0, 10, &got);
    try packets(&c, &w, &stamp, 15, 10, &got);
    try packets(&c, &w, &stamp, 19, 10, &got);
    try testing.expectEqual(@as(usize, 0), got.items.len);
    // then they stop for good: the turn ends as after any pause
    try packets(&c, &w, &stamp, 19, 0, &got);
    try testing.expect(c.speaking());
    try packets(&c, &w, &stamp, 1, 0, &got);
    try testing.expectEqualSlices(u32, &.{(30 + 5) * 20}, got.items);
    // and what comes after that is a turn of its own, with the quiet just before it
    try packets(&c, &w, &stamp, 7, 10, &got);
    try packets(&c, &w, &stamp, 20, 0, &got);
    try testing.expectEqualSlices(u32, &.{ (30 + 5) * 20, (7 + 10 + 5) * 20 }, got.items);
}

test "quiet_they_did_not_send_and_packets_that_were_lost_are_quiet" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = 400 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    var w: Wait = .{};
    var stamp: u32 = 5;
    // nothing sent for 6 frames, and the timestamps say so
    try packets(&c, &w, &stamp, 0, 10, &got);
    stamp += 6 * frame_len;
    try packets(&c, &w, &stamp, 6, 10, &got);
    try testing.expectEqual(@as(usize, 26 * frame_len), c.turn.items.len);
    // 9 quiet frames came as sound, then nothing: 20 in all end the turn
    for (0..9) |_| {
        try testing.expectEqual(@as(u32, 0), w.packet(&c, stamp, frame_len, 0));
        try run(&c, ".", &got);
        stamp += frame_len;
    }
    try packets(&c, &w, &stamp, 10, 0, &got);
    try testing.expect(c.speaking());
    try packets(&c, &w, &stamp, 1, 0, &got);
    try testing.expectEqualSlices(u32, &.{(26 + 5) * 20}, got.items);
    // a clock that jumps, back or far ahead, adds only what was lost
    w = .{ .next = 100_000 };
    try testing.expectEqual(@as(u32, 0), w.packet(&c, 10, frame_len, 0));
    try testing.expectEqual(@as(u32, 3), w.packet(&c, 900_000, frame_len, 3));
    try testing.expectEqual(@as(u32, 10), w.packet(&c, 10, frame_len, 5000));
    try testing.expectEqual(@as(u32, 2), w.packet(&c, 10 + 3 * frame_len, frame_len, 2));
}

test "a_pause_a_little_over_the_limit_ends_the_turn_when_nothing_is_sent_in_it" {
    // the time without packets is counted from 60 ms on, so a packet can be
    // here before the count has ended the turn: its timestamp says it is over
    for ([_]u32{ 400, 700, 1000 }) |pause| for (0..5) |more| {
        var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .pause_ms = pause } };
        defer c.deinit();
        var got: std.ArrayList(u32) = .empty;
        defer got.deinit(testing.allocator);
        var w: Wait = .{};
        var stamp: u32 = 0;
        const gap: u32 = pause / frame_ms + @as(u32, @intCast(more));
        try packets(&c, &w, &stamp, 0, 10, &got);
        stamp += gap * frame_len;
        try packets(&c, &w, &stamp, gap - 3, 10, &got);
        try testing.expectEqual(@as(usize, 1), got.items.len);
        try testing.expect(c.speaking());
    };
}

test "sound_below_the_level_is_quiet" {
    var c: Cutter = .{ .gpa = testing.allocator, .s = .{ .level = 5000, .pause_ms = 100 } };
    defer c.deinit();
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(testing.allocator);
    try run(&c, "LLLLLLLLLL.....", &got);
    try testing.expectEqual(@as(usize, 0), got.items.len);
}
