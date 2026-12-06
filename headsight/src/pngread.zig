//! Reads a PNG (8-bit RGB or RGBA, not interlaced) into BGRA: what headdesk's
//! `shot` writes. Inflating is Zig's standard library.
const std = @import("std");

pub const Error = error{ NotPng, Unsupported, Corrupt, OutOfMemory };

pub const Image = struct {
    px: []u8,
    w: u32,
    h: u32,

    pub fn deinit(i: Image, alloc: std.mem.Allocator) void {
        alloc.free(i.px);
    }
};

pub fn decode(alloc: std.mem.Allocator, file: []const u8) Error!Image {
    if (file.len < 8 or !std.mem.eql(u8, file[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    var w: u32 = 0;
    var h: u32 = 0;
    var channels: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(alloc);
    var i: usize = 8;
    while (i + 12 <= file.len) {
        const len = std.mem.readInt(u32, file[i..][0..4], .big);
        const typ = file[i + 4 .. i + 8];
        if (i + 12 + len > file.len) return error.Corrupt;
        const data = file[i + 8 .. i + 8 + len];
        if (std.mem.eql(u8, typ, "IHDR")) {
            if (len < 13) return error.Corrupt;
            w = std.mem.readInt(u32, data[0..4], .big);
            h = std.mem.readInt(u32, data[4..8], .big);
            if (data[8] != 8 or data[12] != 0) return error.Unsupported; // 8 bits, not interlaced
            channels = switch (data[9]) {
                2 => 3,
                6 => 4,
                else => return error.Unsupported,
            };
        } else if (std.mem.eql(u8, typ, "IDAT")) {
            try idat.appendSlice(alloc, data);
        } else if (std.mem.eql(u8, typ, "IEND")) break;
        i += 12 + len;
    }
    if (w == 0 or h == 0 or channels == 0) return error.Corrupt;
    if (@as(u64, w) * h > 1 << 28) return error.Unsupported;

    const stride = @as(usize, w) * channels;
    const raw = try alloc.alloc(u8, (stride + 1) * h);
    defer alloc.free(raw);
    var in: std.Io.Reader = .fixed(idat.items);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    var dec = std.compress.flate.Decompress.init(&in, .zlib, window);
    dec.reader.readSliceAll(raw) catch return error.Corrupt;

    // undo the filters, row by row, in place
    const bpp = channels;
    for (0..h) |y| {
        const row = raw[y * (stride + 1) ..][0 .. stride + 1];
        const cur = row[1..];
        const prev: ?[]const u8 = if (y == 0) null else raw[(y - 1) * (stride + 1) + 1 ..][0..stride];
        switch (row[0]) {
            0 => {},
            1 => for (bpp..stride) |x| {
                cur[x] +%= cur[x - bpp];
            },
            2 => if (prev) |p| for (0..stride) |x| {
                cur[x] +%= p[x];
            },
            3 => for (0..stride) |x| {
                const left: u16 = if (x >= bpp) cur[x - bpp] else 0;
                const up: u16 = if (prev) |p| p[x] else 0;
                cur[x] +%= @intCast((left + up) / 2);
            },
            4 => for (0..stride) |x| {
                const a: i16 = if (x >= bpp) cur[x - bpp] else 0;
                const b: i16 = if (prev) |p| p[x] else 0;
                const c: i16 = if (x >= bpp) (if (prev) |p| p[x - bpp] else 0) else 0;
                const pp = a + b - c;
                const pa = @abs(pp - a);
                const pb = @abs(pp - b);
                const pc = @abs(pp - c);
                const pred: i16 = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                cur[x] +%= @intCast(pred);
            },
            else => return error.Corrupt,
        }
    }

    const px = try alloc.alloc(u8, @as(usize, w) * h * 4);
    errdefer alloc.free(px);
    for (0..h) |y| {
        const src = raw[y * (stride + 1) + 1 ..][0..stride];
        const dst = px[y * @as(usize, w) * 4 ..][0 .. @as(usize, w) * 4];
        for (0..w) |x| {
            const s = src[x * channels ..];
            dst[x * 4 + 0] = s[2];
            dst[x * 4 + 1] = s[1];
            dst[x * 4 + 2] = s[0];
            dst[x * 4 + 3] = if (channels == 4) s[3] else 255;
        }
    }
    return .{ .px = px, .w = w, .h = h };
}

// ---- tests ----

const testing = std.testing;

/// A PNG of `raw` (filter bytes included) in one stored deflate block.
fn makePng(alloc: std.mem.Allocator, w: u32, h: u32, color: u8, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8..13].* = .{ 8, color, 0, 0, 0 };
    try chunk(alloc, &out, "IHDR", &ihdr);
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(alloc);
    try z.appendSlice(alloc, &.{ 0x78, 0x01, 0x01 });
    var l: [2]u8 = undefined;
    std.mem.writeInt(u16, &l, @intCast(raw.len), .little);
    try z.appendSlice(alloc, &l);
    std.mem.writeInt(u16, &l, ~@as(u16, @intCast(raw.len)), .little);
    try z.appendSlice(alloc, &l);
    try z.appendSlice(alloc, raw);
    var ad: [4]u8 = undefined;
    std.mem.writeInt(u32, &ad, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(alloc, &ad);
    // split IDAT in two, as encoders may
    const half = z.items.len / 2;
    try chunk(alloc, &out, "IDAT", z.items[0..half]);
    try chunk(alloc, &out, "IDAT", z.items[half..]);
    try chunk(alloc, &out, "IEND", "");
    return out.toOwnedSlice(alloc);
}

fn chunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), typ: []const u8, data: []const u8) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, @intCast(data.len), .big);
    try out.appendSlice(alloc, &b);
    try out.appendSlice(alloc, typ);
    try out.appendSlice(alloc, data);
    try out.appendSlice(alloc, &.{ 0, 0, 0, 0 }); // the CRC is not checked
}

test "png_read_every_filter" {
    // 3x5 RGB: row y, pixel x is (10x+y, 20+x, 200-y)
    const w = 3;
    const h = 5;
    var plain: [h][w * 3]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        plain[y][x * 3 + 0] = @intCast(10 * x + y);
        plain[y][x * 3 + 1] = @intCast(20 + x);
        plain[y][x * 3 + 2] = @intCast(200 - y);
    };
    var raw: [h * (w * 3 + 1)]u8 = undefined;
    for (0..h) |y| {
        const f: u8 = @intCast(y % 5); // none, sub, up, average, paeth
        const row = raw[y * (w * 3 + 1) ..][0 .. w * 3 + 1];
        row[0] = f;
        for (0..w * 3) |x| {
            const a: i16 = if (x >= 3) plain[y][x - 3] else 0;
            const b: i16 = if (y > 0) plain[y - 1][x] else 0;
            const c: i16 = if (x >= 3 and y > 0) plain[y - 1][x - 3] else 0;
            const pred: i16 = switch (f) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @divFloor(a + b, 2),
                else => blk: {
                    const p = a + b - c;
                    const pa = @abs(p - a);
                    const pb = @abs(p - b);
                    const pc = @abs(p - c);
                    break :blk if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                },
            };
            row[1 + x] = @truncate(@as(u16, @bitCast(@as(i16, plain[y][x]) - pred)));
        }
    }
    const file = try makePng(testing.allocator, w, h, 2, &raw);
    defer testing.allocator.free(file);
    const img = try decode(testing.allocator, file);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, w), img.w);
    for (0..h) |y| for (0..w) |x| {
        const p = img.px[(y * w + x) * 4 ..][0..4];
        try testing.expectEqual(plain[y][x * 3 + 2], p[0]); // B
        try testing.expectEqual(plain[y][x * 3 + 1], p[1]); // G
        try testing.expectEqual(plain[y][x * 3 + 0], p[2]); // R
        try testing.expectEqual(@as(u8, 255), p[3]);
    };
}

test "png_read_refuses_what_it_cant_read" {
    try testing.expectError(error.NotPng, decode(testing.allocator, "GIF89a"));
    const file = try makePng(testing.allocator, 1, 1, 0, &.{ 0, 7 }); // grey
    defer testing.allocator.free(file);
    try testing.expectError(error.Unsupported, decode(testing.allocator, file));
    const short = try makePng(testing.allocator, 2, 2, 2, &.{ 0, 1, 2, 3 }); // too little data
    defer testing.allocator.free(short);
    try testing.expectError(error.Corrupt, decode(testing.allocator, short));
}
