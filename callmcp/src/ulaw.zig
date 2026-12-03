//! G.711 µ-law: one byte a sample, 8000 samples a second. Written from the
//! segment table (the sample as 14 bits, 33 added, three bits for the
//! segment and four for the place in it, all bits inverted on the wire).
const std = @import("std");

/// The byte that is silence.
pub const silence: u8 = 0xFF;

/// A 16-bit sample as a µ-law byte.
pub fn encode(sample: i16) u8 {
    const x: i32 = @as(i32, sample) >> 2; // 14 bits
    const neg = x < 0;
    // a negative sample's bits are inverted, not negated: -1 becomes 0
    const mag: u32 = @intCast(@min(@as(i32, if (neg) -x - 1 else x) + 33, 0x1FFF));
    // the highest bit set is bit 5 (33..63) to bit 12
    const top: u32 = 31 - @clz(mag);
    const seg: u32 = top - 5;
    const place: u32 = (mag >> @intCast(seg + 1)) & 0xF;
    const code: u8 = @intCast((@as(u32, if (neg) 0x80 else 0)) | (seg << 4) | place);
    return ~code;
}

/// A µ-law byte as a 16-bit sample.
pub fn decode(byte: u8) i16 {
    const code = ~byte;
    const seg: u5 = @intCast((code >> 4) & 7);
    const place: i32 = code & 0xF;
    const mag: i32 = (((33 + 2 * place) << seg) - 33) << 2;
    return @intCast(if (code & 0x80 != 0) -mag else mag);
}

pub fn decodeAll(out: []i16, bytes: []const u8) void {
    for (out, bytes) |*o, b| o.* = decode(b);
}

pub fn encodeAll(out: []u8, samples: []const i16) void {
    for (out, samples) |*o, s| o.* = encode(s);
}

const testing = std.testing;

test "silence_is_ff_and_the_ends_of_the_scale_are_80_and_00" {
    try testing.expectEqual(@as(u8, 0xFF), encode(0));
    try testing.expectEqual(@as(u8, 0x7F), encode(-1));
    try testing.expectEqual(@as(u8, 0x80), encode(32767));
    try testing.expectEqual(@as(u8, 0x00), encode(-32768));
    try testing.expectEqual(@as(i16, 0), decode(0xFF));
    try testing.expectEqual(@as(i16, 0), decode(0x7F));
    // the largest value the table gives is 8031 of 14 bits
    try testing.expectEqual(@as(i16, 8031 * 4), decode(0x80));
    try testing.expectEqual(@as(i16, -8031 * 4), decode(0x00));
    // the first row of the table: 1abcd with a 1 behind it, less 33
    try testing.expectEqual(@as(i16, (0b100011 - 33) * 4), decode(~@as(u8, 0x01)));
}

test "every_sample_comes_back_within_its_segments_step" {
    var s: i32 = -32768;
    while (s <= 32767) : (s += 1) {
        const back: i32 = decode(encode(@intCast(s)));
        const off: u32 = @abs(back - s);
        const size: u32 = @abs(s);
        if (size <= 32000) try testing.expect(off <= size / 16 + 12);
        // the sign is kept
        if (back != 0) try testing.expect((back < 0) == (s < 0));
    }
}

test "every_byte_survives_decoding_and_encoding" {
    for (0..256) |b| {
        const byte: u8 = @intCast(b);
        // 0x7F is the second zero: it comes back as the first
        if (byte == 0x7F) continue;
        try testing.expectEqual(byte, encode(decode(byte)));
    }
}
