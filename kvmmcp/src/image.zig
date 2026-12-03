//! A frame's kind and size from its first bytes, and a test picture.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    png,
    jpeg,

    pub fn mime(k: Kind) []const u8 {
        return switch (k) {
            .png => "image/png",
            .jpeg => "image/jpeg",
        };
    }
};

pub const Size = struct { kind: Kind, width: u32, height: u32 };

const png_magic = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };
/// No frame is taken as wider or higher than this.
pub const max_side = 16384;

/// Null when the bytes are not the start of a PNG or JPEG with a size.
pub fn sniff(b: []const u8) ?Size {
    const s = sniffPng(b) orelse sniffJpeg(b) orelse return null;
    if (s.width == 0 or s.height == 0 or s.width > max_side or s.height > max_side) return null;
    return s;
}

fn sniffPng(b: []const u8) ?Size {
    if (b.len < 24 or !std.mem.eql(u8, b[0..8], &png_magic) or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
    return .{ .kind = .png, .width = std.mem.readInt(u32, b[16..20], .big), .height = std.mem.readInt(u32, b[20..24], .big) };
}

/// Walks the JPEG's segments to the first frame header (SOF).
fn sniffJpeg(b: []const u8) ?Size {
    if (b.len < 4 or b[0] != 0xFF or b[1] != 0xD8) return null;
    var i: usize = 2;
    while (i + 4 <= b.len) {
        if (b[i] != 0xFF) return null;
        const m = b[i + 1];
        if (m == 0xFF) {
            i += 1;
            continue;
        }
        // markers that stand alone
        if (m == 0x01 or (m >= 0xD0 and m <= 0xD8)) {
            i += 2;
            continue;
        }
        if (m == 0xD9 or m == 0xDA) return null;
        const len = std.mem.readInt(u16, b[i + 2 ..][0..2], .big);
        if (len < 2) return null;
        const sof = m >= 0xC0 and m <= 0xCF and m != 0xC4 and m != 0xC8 and m != 0xCC;
        if (sof) {
            if (len < 7 or i + 9 > b.len) return null;
            return .{ .kind = .jpeg, .height = std.mem.readInt(u16, b[i + 5 ..][0..2], .big), .width = std.mem.readInt(u16, b[i + 7 ..][0..2], .big) };
        }
        i += 2 + len;
    }
    return null;
}

/// A PNG of the given size: a grey field with a white cross through the
/// middle and a darker frame. Uncompressed inside, so it is large.
pub fn testPng(a: Allocator, width: u32, height: u32) ![]u8 {
    std.debug.assert(width > 0 and height > 0 and width <= 4096 and height <= 4096);
    const row = @as(usize, width) + 1;
    const raw = try a.alloc(u8, row * height);
    defer a.free(raw);
    for (0..height) |y| {
        raw[y * row] = 0; // no filter
        for (0..width) |x| {
            const edge = x < 4 or y < 4 or x + 4 >= width or y + 4 >= height;
            const cross = x == width / 2 or y == height / 2;
            raw[y * row + 1 + x] = if (cross) 255 else if (edge) 40 else 128;
        }
    }
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(a);
    try o.appendSlice(a, &png_magic);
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

/// "1024x600" as two numbers, each 1 to 4096.
pub fn parseSize(s: []const u8) ?struct { u32, u32 } {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse return null;
    const w = std.fmt.parseInt(u32, s[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u32, s[x + 1 ..], 10) catch return null;
    if (w < 1 or h < 1 or w > 4096 or h > 4096) return null;
    return .{ w, h };
}

const testing = std.testing;

test "a_png's_size_is_read_from_its_header" {
    const b = png_magic ++ [_]u8{ 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0x07, 0x80, 0, 0, 0x04, 0x38, 8, 2, 0, 0, 0 };
    const s = sniff(&b).?;
    try testing.expectEqual(Kind.png, s.kind);
    try testing.expectEqual(@as(u32, 1920), s.width);
    try testing.expectEqual(@as(u32, 1080), s.height);
    try testing.expectEqualStrings("image/png", s.kind.mime());
}

test "a_jpeg's_size_is_read_from_its_frame_header_after_other_segments" {
    // SOI, APP0 (16 bytes), DQT (4 bytes here), SOF0 with 720 x 1280
    const b = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0xFF, 0xDB, 0x00, 0x04, 0, 0, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x02, 0xD0, 0x05, 0x00, 0x03 };
    const s = sniff(&b).?;
    try testing.expectEqual(Kind.jpeg, s.kind);
    try testing.expectEqual(@as(u32, 1280), s.width);
    try testing.expectEqual(@as(u32, 720), s.height);
    // a progressive one (SOF2), and a table segment (DHT, C4) that is not a frame header
    const p = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC4, 0x00, 0x03, 0, 0xFF, 0xC2, 0x00, 0x11, 0x08, 0x00, 0x10, 0x00, 0x20, 0x03 };
    try testing.expectEqual(@as(u32, 32), sniff(&p).?.width);
    try testing.expectEqual(@as(u32, 16), sniff(&p).?.height);
}

test "what_is_not_a_picture_has_no_size" {
    try testing.expect(sniff("") == null);
    try testing.expect(sniff("GIF89a..........................") == null);
    try testing.expect(sniff("<html>not a frame</html>........") == null);
    try testing.expect(sniff(&png_magic) == null);
    // a JPEG cut off before its frame header, and one that starts its scan without one
    try testing.expect(sniff(&.{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F' }) == null);
    try testing.expect(sniff(&.{ 0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0, 0 }) == null);
    // a PNG that claims no width
    const zero = png_magic ++ [_]u8{ 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expect(sniff(&zero) == null);
}

test "the_test_picture_is_a_png_of_the_size_asked_for" {
    const b = try testPng(testing.allocator, 1024, 600);
    defer testing.allocator.free(b);
    const s = sniff(b).?;
    try testing.expectEqual(Kind.png, s.kind);
    try testing.expectEqual(@as(u32, 1024), s.width);
    try testing.expectEqual(@as(u32, 600), s.height);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 'I', 'E', 'N', 'D', 0xAE, 0x42, 0x60, 0x82 }, b[b.len - 12 ..]);
}

test "a_size_is_written_as_width_x_height" {
    try testing.expectEqual(@as(u32, 600), parseSize("1024x600").?[1]);
    try testing.expect(parseSize("1024") == null);
    try testing.expect(parseSize("0x600") == null);
    try testing.expect(parseSize("9000x600") == null);
    try testing.expect(parseSize("ax600") == null);
}
