//! RTP as RFC 3550 section 5.1 has it: twelve bytes, then the payload.
//!
//!   0                   1                   2                   3
//!   |V=2|P|X|  CC   |M|     PT      |       sequence number         |
//!   |                           timestamp                           |
//!   |           synchronization source (SSRC) identifier            |
const std = @import("std");

pub const header_len = 12;
/// PCMU, RFC 3551 table 4: 8000 Hz, one channel.
pub const pcmu = 0;
/// 20 ms of PCMU.
pub const frame_len = 160;

pub const Header = struct {
    marker: bool = false,
    payload_type: u7,
    seq: u16,
    timestamp: u32,
    ssrc: u32,
};

pub const Packet = struct { h: Header, payload: []const u8 };

/// Writes header and payload into `out`; how many bytes.
pub fn pack(out: []u8, h: Header, payload: []const u8) usize {
    out[0] = 0x80;
    out[1] = (@as(u8, if (h.marker) 0x80 else 0)) | h.payload_type;
    std.mem.writeInt(u16, out[2..4], h.seq, .big);
    std.mem.writeInt(u32, out[4..8], h.timestamp, .big);
    std.mem.writeInt(u32, out[8..12], h.ssrc, .big);
    @memcpy(out[header_len..][0..payload.len], payload);
    return header_len + payload.len;
}

/// null for anything that is not RTP version 2 or is cut short.
pub fn parse(bytes: []const u8) ?Packet {
    if (bytes.len < header_len or bytes[0] >> 6 != 2) return null;
    const padded = bytes[0] & 0x20 != 0;
    const extended = bytes[0] & 0x10 != 0;
    var at: usize = header_len + 4 * @as(usize, bytes[0] & 0x0F);
    if (extended) {
        // four bytes, the last two the count of 32-bit words that follow
        if (bytes.len < at + 4) return null;
        at += 4 + 4 * @as(usize, std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big));
    }
    if (bytes.len < at) return null;
    var end = bytes.len;
    if (padded) {
        // the last byte says how many bytes of padding, itself included
        if (end == at) return null;
        const pad = bytes[end - 1];
        if (pad == 0 or pad > end - at) return null;
        end -= pad;
    }
    return .{ .h = .{
        .marker = bytes[1] & 0x80 != 0,
        .payload_type = @intCast(bytes[1] & 0x7F),
        .seq = std.mem.readInt(u16, bytes[2..4], .big),
        .timestamp = std.mem.readInt(u32, bytes[4..8], .big),
        .ssrc = std.mem.readInt(u32, bytes[8..12], .big),
    }, .payload = bytes[at..end] };
}

/// Whether sequence number `a` comes after `b`, the numbers wrapping at 65536.
pub fn after(a: u16, b: u16) bool {
    const d = a -% b;
    return d != 0 and d < 0x8000;
}

const testing = std.testing;

test "a_packet_is_twelve_bytes_and_its_payload" {
    var buf: [200]u8 = undefined;
    const payload: [frame_len]u8 = @splat(0xFF);
    const n = pack(&buf, .{ .payload_type = pcmu, .seq = 0x1234, .timestamp = 0x01020304, .ssrc = 0xA1B2C3D4 }, &payload);
    try testing.expectEqual(@as(usize, 172), n);
    try testing.expectEqualSlices(u8, &.{ 0x80, 0x00, 0x12, 0x34, 0x01, 0x02, 0x03, 0x04, 0xA1, 0xB2, 0xC3, 0xD4 }, buf[0..12]);
    const p = parse(buf[0..n]).?;
    try testing.expectEqual(@as(u7, 0), p.h.payload_type);
    try testing.expectEqual(@as(u16, 0x1234), p.h.seq);
    try testing.expectEqual(@as(u32, 0x01020304), p.h.timestamp);
    try testing.expectEqual(@as(u32, 0xA1B2C3D4), p.h.ssrc);
    try testing.expect(!p.h.marker);
    try testing.expectEqual(@as(usize, frame_len), p.payload.len);
    _ = pack(&buf, .{ .marker = true, .payload_type = 101, .seq = 1, .timestamp = 2, .ssrc = 3 }, "abcd");
    try testing.expectEqual(@as(u8, 0x80 | 101), buf[1]);
}

test "contributing_sources_an_extension_and_padding_are_stepped_over" {
    // CC = 1, X and P set; one CSRC; an extension of one word; "hi"; two bytes of padding
    const raw = [_]u8{ 0xB1, 0x00, 0, 7, 0, 0, 0, 9, 0, 0, 0, 5 } ++ [_]u8{ 1, 1, 1, 1 } ++ [_]u8{ 0xBE, 0xDE, 0, 1, 9, 9, 9, 9 } ++ "hi".* ++ [_]u8{ 0, 2 };
    const p = parse(&raw).?;
    try testing.expectEqualStrings("hi", p.payload);
    try testing.expectEqual(@as(u16, 7), p.h.seq);
}

test "what_is_not_rtp_is_not_read" {
    try testing.expect(parse("short") == null);
    try testing.expect(parse(&([_]u8{0x40} ++ @as([20]u8, @splat(0)))) == null); // version 1
    try testing.expect(parse(&([_]u8{0x8F} ++ @as([20]u8, @splat(0)))) == null); // 15 sources, no room
    try testing.expect(parse(&([_]u8{0xA0} ++ @as([11]u8, @splat(0)) ++ [_]u8{9})) == null); // padding longer than the packet
    try testing.expect(parse("\r\n\r\n") == null);
}

test "sequence_numbers_wrap" {
    try testing.expect(after(5, 4));
    try testing.expect(!after(4, 5));
    try testing.expect(!after(4, 4));
    try testing.expect(after(0, 65535));
    try testing.expect(!after(65535, 0));
}
