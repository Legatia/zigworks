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

/// A rectangle in pixels.
pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

/// A PNG of the given size: a grey field with a white cross through the
/// middle and a darker frame. Uncompressed inside, so it is large.
pub fn testPng(a: Allocator, width: u32, height: u32) ![]u8 {
    return testPngWith(a, width, height, null);
}

/// The test picture with a white square where `mark` says: a screen that
/// changed.
pub fn testPngWith(a: Allocator, width: u32, height: u32, mark: ?Rect) ![]u8 {
    std.debug.assert(width > 0 and height > 0 and width <= 4096 and height <= 4096);
    const row = @as(usize, width) + 1;
    const raw = try a.alloc(u8, row * height);
    defer a.free(raw);
    for (0..height) |y| {
        raw[y * row] = 0; // no filter
        for (0..width) |x| {
            const edge = x < 4 or y < 4 or x + 4 >= width or y + 4 >= height;
            const cross = x == width / 2 or y == height / 2;
            const marked = if (mark) |m| x >= m.x and x < m.x +| m.w and y >= m.y and y < m.y +| m.h else false;
            raw[y * row + 1 + x] = if (cross or marked) 255 else if (edge) 40 else 128;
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

/// A decoded picture: `channels` bytes a pixel, row after row.
pub const Pixels = struct { width: u32, height: u32, channels: u8, data: []u8 };

/// Decodes a PNG of 8 or 16 bits a sample (16 is cut to its high byte) or
/// a palette, not interlaced. Null for anything else or a damaged one:
/// such a frame is compared by its bytes only. Allocates in `a`.
pub fn decodePng(a: Allocator, b: []const u8) ?Pixels {
    return decodePngOrFail(a, b) catch null;
}

fn decodePngOrFail(a: Allocator, b: []const u8) !Pixels {
    const size = sniffPng(b) orelse return error.NotPng;
    if (size.width == 0 or size.height == 0 or size.width > max_side or size.height > max_side) return error.Size;
    if (b.len < 33) return error.Short;
    const depth = b[24];
    const color = b[25];
    if (b[26] != 0 or b[27] != 0 or b[28] != 0) return error.Unsupported; // compression, filter, interlace
    const samples: u8 = switch (color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.Unsupported,
    };
    if (!(depth == 8 or (depth == 16 and color != 3))) return error.Unsupported;
    const bpp: usize = samples * (depth / 8);
    var idat: std.ArrayList(u8) = .empty;
    var palette: []const u8 = "";
    var at: usize = 8;
    while (at + 12 <= b.len) {
        const n = std.mem.readInt(u32, b[at..][0..4], .big);
        if (n > b.len - at - 12) return error.Short;
        const kind = b[at + 4 .. at + 8];
        const data = b[at + 8 .. at + 8 + n];
        if (std.mem.eql(u8, kind, "IDAT")) try idat.appendSlice(a, data);
        if (std.mem.eql(u8, kind, "PLTE")) palette = data;
        if (std.mem.eql(u8, kind, "IEND")) break;
        at += 12 + n;
    }
    const stride = bpp * size.width;
    const raw = try a.alloc(u8, (stride + 1) * size.height);
    {
        var in: std.Io.Reader = .fixed(idat.items);
        var z: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
        var out: std.Io.Writer = .fixed(raw);
        const got = z.reader.streamRemaining(&out) catch return error.Damaged;
        if (got != raw.len) return error.Damaged;
    }
    // undo the filters, row by row, in place
    const rows = try a.alloc(u8, stride * size.height);
    for (0..size.height) |y| {
        const f = raw[y * (stride + 1)];
        const src = raw[y * (stride + 1) + 1 ..][0..stride];
        const cur = rows[y * stride ..][0..stride];
        const up: ?[]const u8 = if (y > 0) rows[(y - 1) * stride ..][0..stride] else null;
        for (0..stride) |i| {
            const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
            const above: u8 = if (up) |u| u[i] else 0;
            const corner: u8 = if (up != null and i >= bpp) up.?[i - bpp] else 0;
            cur[i] = src[i] +% switch (f) {
                0 => 0,
                1 => left,
                2 => above,
                3 => @as(u8, @intCast((@as(u16, left) + above) / 2)),
                4 => paeth(left, above, corner),
                else => return error.Damaged,
            };
        }
    }
    // one byte a sample; a palette becomes red, green, blue
    const channels: u8 = if (color == 3) 3 else samples;
    const px = try a.alloc(u8, @as(usize, size.width) * size.height * channels);
    const count = @as(usize, size.width) * size.height;
    for (0..count) |i| {
        if (color == 3) {
            const k = @as(usize, rows[i]) * 3;
            if (k + 3 > palette.len) return error.Damaged;
            @memcpy(px[i * 3 ..][0..3], palette[k..][0..3]);
        } else for (0..samples) |c| {
            px[i * samples + c] = rows[i * bpp + c * (depth / 8)];
        }
    }
    return .{ .width = size.width, .height = size.height, .channels = channels, .data = px };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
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

test "the_test_picture_decodes_to_its_own_pixels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = decodePng(a, try testPngWith(a, 40, 30, .{ .x = 2, .y = 3, .w = 4, .h = 5 })).?;
    try testing.expectEqual(@as(u32, 40), px.width);
    try testing.expectEqual(@as(u8, 1), px.channels);
    try testing.expectEqual(@as(u8, 40), px.data[0]); // the darker frame
    try testing.expectEqual(@as(u8, 255), px.data[3 * 40 + 2]); // the mark
    try testing.expectEqual(@as(u8, 255), px.data[15 * 40 + 7]); // the cross
    try testing.expectEqual(@as(u8, 128), px.data[10 * 40 + 10]);
    try testing.expect(decodePng(a, "not a png") == null);
}

test "every_filter_is_undone_and_a_palette_is_looked_up" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 3 x 2 RGB, rows filtered Sub and Paeth; then a 2 x 2 palette picture filtered Up
    const want = [_]u8{ 10, 20, 30, 15, 25, 35, 20, 30, 40, 1, 2, 3, 200, 100, 50, 255, 255, 255 };
    var raw: [2 * (1 + 9)]u8 = undefined;
    raw[0] = 1;
    for (0..9) |i| raw[1 + i] = want[i] -% (if (i >= 3) want[i - 3] else 0);
    raw[10] = 4;
    for (0..9) |i| {
        const left: u8 = if (i >= 3) want[9 + i - 3] else 0;
        const corner: u8 = if (i >= 3) want[i - 3] else 0;
        raw[11 + i] = want[9 + i] -% paeth(left, want[i], corner);
    }
    const rgb = try pngOf(a, 3, 2, 2, "", &raw);
    try testing.expectEqualSlices(u8, &want, decodePng(a, rgb).?.data);
    const pal = try pngOf(a, 2, 2, 3, &.{ 0, 0, 0, 9, 8, 7 }, &.{ 0, 0, 1, 2, 1, 0 });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 9, 8, 7, 9, 8, 7, 9, 8, 7 }, decodePng(a, pal).?.data);
    // an interlaced one is not decoded
    var inter = try a.dupe(u8, rgb);
    inter[28] = 1;
    try testing.expect(decodePng(a, inter) == null);
}

test "pictures_other_programs_wrote_decode_to_the_pixels_they_were_given" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 12 x 9, red green blue, made from the same raw pixels by ffmpeg
    // (-pred mixed: its rows use all five filters) and by macOS's sips
    // (with sRGB, eXIf and pHYs chunks before the data). 0x338EBA71 is the
    // CRC-32 of those raw pixels.
    for ([_][]const u8{ @embedFile("testdata/ffmpeg-rgb.png"), @embedFile("testdata/sips-rgb.png") }) |file| {
        const px = decodePng(a, file).?;
        try testing.expectEqual(@as(u32, 12), px.width);
        try testing.expectEqual(@as(u32, 9), px.height);
        try testing.expectEqual(@as(u8, 3), px.channels);
        try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 10, 20, 30 }, px.data[0..6]);
        try testing.expectEqualSlices(u8, &.{ 113, 5, 53 }, px.data[5 * 36 ..][0..3]);
        try testing.expectEqualSlices(u8, &.{ 184, 221, 49 }, px.data[8 * 36 + 11 * 3 ..][0..3]);
        try testing.expectEqual(@as(u32, 0x338EBA71), std.hash.Crc32.hash(px.data));
    }
    // 16 bits a sample with alpha, by ffmpeg: the high byte of each
    // sample is kept (their CRC-32 is 0xCF93C7C6)
    const deep = decodePng(a, @embedFile("testdata/ffmpeg-rgba16.png")).?;
    try testing.expectEqual(@as(u8, 4), deep.channels);
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255, 10, 20, 30, 254 }, deep.data[0..8]);
    try testing.expectEqual(@as(u32, 0xCF93C7C6), std.hash.Crc32.hash(deep.data));
}

/// A PNG of 8 bits a sample with the given rows (filter bytes included),
/// for tests.
fn pngOf(a: Allocator, w: u32, h: u32, color: u8, palette: []const u8, raw: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &png_magic);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8..13].* = .{ 8, color, 0, 0, 0 };
    try chunk(a, &o, "IHDR", &ihdr);
    if (palette.len > 0) try chunk(a, &o, "PLTE", palette);
    var z: std.ArrayList(u8) = .empty;
    try z.appendSlice(a, &.{ 0x78, 0x01, 1 });
    var lens: [4]u8 = undefined;
    std.mem.writeInt(u16, lens[0..2], @intCast(raw.len), .little);
    std.mem.writeInt(u16, lens[2..4], ~@as(u16, @intCast(raw.len)), .little);
    try z.appendSlice(a, &lens);
    try z.appendSlice(a, raw);
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(a, &adler);
    try chunk(a, &o, "IDAT", z.items);
    try chunk(a, &o, "IEND", "");
    return o.items;
}
