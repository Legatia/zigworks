//! A PNG's size from its header, its SHA-256, and a test picture.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const magic = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };
/// No picture is taken as wider or higher than this.
pub const max_side = 16384;

pub const Size = struct { width: u32, height: u32 };

/// Null when the bytes are not the start of a PNG with a size.
pub fn sniff(b: []const u8) ?Size {
    if (b.len < 24 or !std.mem.eql(u8, b[0..8], &magic) or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
    const s: Size = .{ .width = std.mem.readInt(u32, b[16..20], .big), .height = std.mem.readInt(u32, b[20..24], .big) };
    if (s.width == 0 or s.height == 0 or s.width > max_side or s.height > max_side) return null;
    return s;
}

/// The SHA-256 of `b`, in lower-case hex.
pub fn sha256(b: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(b, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// A grey PNG of the given size whose shade is `shade`, with a white
/// cross through the middle: a stand-in's picture of a desktop.
pub fn testPng(a: Allocator, width: u32, height: u32, shade: u8) ![]u8 {
    std.debug.assert(width > 0 and height > 0 and width <= 4096 and height <= 4096);
    const row = @as(usize, width) + 1;
    const raw = try a.alloc(u8, row * height);
    defer a.free(raw);
    for (0..height) |y| {
        raw[y * row] = 0; // no filter
        for (0..width) |x| {
            const cross = x == width / 2 or y == height / 2;
            raw[y * row + 1 + x] = if (cross) 255 else shade;
        }
    }
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(a);
    try o.appendSlice(a, &magic);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..13].* = .{ 8, 0, 0, 0, 0 }; // 8 bits, grey, no interlace
    try chunk(a, &o, "IHDR", &ihdr);
    // zlib, with the rows in stored blocks of at most 65535 bytes
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01 });
    var at: usize = 0;
    while (at < raw.len) {
        const n: u16 = @intCast(@min(raw.len - at, 65535));
        try z.append(a, if (at + n == raw.len) 1 else 0);
        var lens: [4]u8 = undefined;
        std.mem.writeInt(u16, lens[0..2], n, .little);
        std.mem.writeInt(u16, lens[2..4], ~n, .little);
        try z.appendSlice(a, &lens);
        try z.appendSlice(a, raw[at..][0..n]);
        at += n;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(a, &adler);
    try chunk(a, &o, "IDAT", z.items);
    try chunk(a, &o, "IEND", "");
    return o.toOwnedSlice(a);
}

fn chunk(a: Allocator, o: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, @intCast(data.len), .big);
    try o.appendSlice(a, &n);
    try o.appendSlice(a, kind);
    try o.appendSlice(a, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &n, crc.final(), .big);
    try o.appendSlice(a, &n);
}

/// "1280x800" as two numbers, each 64 to 8192 (what headdesk takes).
pub fn parseSize(s: []const u8) ?[2]u32 {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse return null;
    const w = std.fmt.parseInt(u32, s[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u32, s[x + 1 ..], 10) catch return null;
    if (w < 64 or h < 64 or w > 8192 or h > 8192) return null;
    return .{ w, h };
}

const testing = std.testing;

test "the_test_picture_is_a_png_of_the_size_and_shade_asked_for" {
    const b = try testPng(testing.allocator, 320, 200, 90);
    defer testing.allocator.free(b);
    const s = sniff(b).?;
    try testing.expectEqual(@as(u32, 320), s.width);
    try testing.expectEqual(@as(u32, 200), s.height);
    const c = try testPng(testing.allocator, 320, 200, 91);
    defer testing.allocator.free(c);
    try testing.expect(!std.mem.eql(u8, &sha256(b), &sha256(c)));
    try testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &sha256(""));
}

test "what_is_not_a_png_has_no_size" {
    try testing.expect(sniff("") == null);
    try testing.expect(sniff("headdesk: no desktop named x (see `headdesk list`)\n") == null);
    try testing.expect(sniff(&magic) == null);
    const zero = magic ++ [_]u8{ 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expect(sniff(&zero) == null);
}

test "a_size_is_written_as_width_x_height" {
    try testing.expectEqual(@as(u32, 800), parseSize("1280x800").?[1]);
    try testing.expect(parseSize("1280") == null);
    try testing.expect(parseSize("10x600") == null);
    try testing.expect(parseSize("9000x600") == null);
}
