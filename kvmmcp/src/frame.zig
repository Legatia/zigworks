//! Frames an act names: a frame's id, and whether a fresh frame still
//! matches the one the agent looked at.
const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");

/// A frame's id: the first 16 hex digits of the SHA-256 of its bytes.
pub const Id = [16]u8;

pub fn id(bytes: []const u8) Id {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
    var out: Id = undefined;
    _ = std.fmt.bufPrint(&out, "{x}", .{h[0..8]}) catch unreachable;
    return out;
}

/// A pixel differs when one of its channels differs by more than this.
pub const pixel_tolerance = 24;
/// Around a point the act uses: a box this many pixels from the point each
/// way (41 by 41), of which at most `near_limit_percent` may differ.
pub const near_radius = 20;
pub const near_limit_percent = 10;

/// A point of the frame, in pixels.
pub const Point = struct { x: u32, y: u32 };

pub const Verdict = union(enum) {
    same,
    /// Why the fresh frame does not match, for the agent.
    changed: []const u8,
};

/// Whether `fresh` still matches `old`. `limit_tenths` is the most of all
/// pixels that may differ, in tenths of a percent. Equal bytes match; two
/// PNGs that decode are compared pixel by pixel, around each point too;
/// anything else matches only with equal bytes. Allocates in `a`.
pub fn compare(a: Allocator, old: []const u8, fresh: []const u8, points: []const Point, limit_tenths: u32) Allocator.Error!Verdict {
    if (std.mem.eql(u8, old, fresh)) return .same;
    const so = image.sniff(old);
    const sf = image.sniff(fresh);
    if (so == null or sf == null) return .{ .changed = "the fresh frame is not a picture of the same kind" };
    if (so.?.width != sf.?.width or so.?.height != sf.?.height)
        return .{ .changed = try std.fmt.allocPrint(a, "the screen is now {d} x {d} pixels, it was {d} x {d}", .{ sf.?.width, sf.?.height, so.?.width, so.?.height }) };
    const po = image.decodePng(a, old) orelse return .{ .changed = "its bytes differ, and only PNG frames are compared pixel by pixel" };
    const pf = image.decodePng(a, fresh) orelse return .{ .changed = "its bytes differ, and only PNG frames are compared pixel by pixel" };
    const w = po.width;
    const h = po.height;
    var changed: u64 = 0;
    for (0..h) |y| for (0..w) |x| {
        if (differs(&po, &pf, @intCast(x), @intCast(y))) changed += 1;
    };
    const total = @as(u64, w) * h;
    // changed / total > limit / 1000
    if (changed * 1000 > @as(u64, limit_tenths) * total)
        return .{ .changed = try std.fmt.allocPrint(a, "{s} of its pixels differ, more than the {s} the file allows", .{ try percent(a, changed, total), try tenths(a, limit_tenths) }) };
    for (points) |p| {
        const x0 = p.x -| near_radius;
        const y0 = p.y -| near_radius;
        const x1 = @min(w, p.x + near_radius + 1);
        const y1 = @min(h, p.y + near_radius + 1);
        var near: u64 = 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                if (differs(&po, &pf, x, y)) near += 1;
            }
        }
        const box = @as(u64, x1 - x0) * (y1 - y0);
        if (near * 100 > near_limit_percent * box)
            return .{ .changed = try std.fmt.allocPrint(a, "around {d},{d} {s} of the pixels differ", .{ p.x, p.y, try percent(a, near, box) }) };
    }
    return .same;
}

fn differs(x: *const image.Pixels, y: *const image.Pixels, px: u32, py: u32) bool {
    const i = (@as(usize, py) * x.width + px);
    // grey against colour: compare the first channel of each
    if (x.channels != y.channels) return @abs(@as(i16, x.data[i * x.channels]) - y.data[i * y.channels]) > pixel_tolerance;
    const c = x.channels;
    for (0..c) |k| if (@abs(@as(i16, x.data[i * c + k]) - y.data[i * c + k]) > pixel_tolerance) return true;
    return false;
}

fn percent(a: Allocator, part: u64, whole: u64) ![]const u8 {
    return tenths(a, @intCast(@divFloor(part * 1000 + whole / 2, whole)));
}

/// 5 as "0.5 %", 120 as "12 %".
pub fn tenths(a: Allocator, t: u32) ![]const u8 {
    if (t % 10 == 0) return std.fmt.allocPrint(a, "{d} %", .{t / 10});
    return std.fmt.allocPrint(a, "{d}.{d} %", .{ t / 10, t % 10 });
}

const testing = std.testing;

test "a_frame's_id_is_the_start_of_its_sha256" {
    // sha256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
    try testing.expectEqualStrings("ba7816bf8f01cfea", &id("abc"));
}

test "the_same_bytes_match_and_a_small_change_away_from_the_point_matches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try image.testPng(a, 200, 100);
    try testing.expect(try compare(a, old, old, &.{}, 5) == .same);
    // 2 x 20 pixels, a text cursor: 0.2 % of 20000
    const cursor = try image.testPngWith(a, 200, 100, .{ .x = 30, .y = 30, .w = 2, .h = 20 });
    try testing.expect(try compare(a, old, cursor, &.{.{ .x = 150, .y = 50 }}, 5) == .same);
    // the cursor right at the point is 40 of 1681 pixels: it still matches
    try testing.expect(try compare(a, old, cursor, &.{.{ .x = 31, .y = 40 }}, 5) == .same);
}

test "a_larger_change_or_one_under_the_point_does_not_match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try image.testPng(a, 200, 100);
    // 60 x 40 pixels, of which 99 were white already (the cross): 2301 of 20000
    const dialog = try image.testPngWith(a, 200, 100, .{ .x = 50, .y = 20, .w = 60, .h = 40 });
    const v = try compare(a, old, dialog, &.{}, 5);
    try testing.expectEqualStrings("11.5 % of its pixels differ, more than the 0.5 % the file allows", v.changed);
    // a raised limit lets it pass, but not under the point
    try testing.expect(try compare(a, old, dialog, &.{.{ .x = 10, .y = 10 }}, 200) == .same);
    const near = try compare(a, old, dialog, &.{.{ .x = 60, .y = 30 }}, 200);
    try testing.expect(std.mem.startsWith(u8, near.changed, "around 60,30 "));
    // another size
    const big = try image.testPng(a, 201, 100);
    try testing.expectEqualStrings("the screen is now 201 x 100 pixels, it was 200 x 100", (try compare(a, old, big, &.{}, 5)).changed);
}

test "jpeg_frames_match_only_with_the_same_bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j1 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x10, 0x00, 0x20, 0x03, 1 };
    const j2 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x10, 0x00, 0x20, 0x03, 2 };
    try testing.expect(try compare(a, &j1, &j1, &.{}, 5) == .same);
    try testing.expect(std.mem.indexOf(u8, (try compare(a, &j1, &j2, &.{}, 1000)).changed, "only PNG frames") != null);
}
