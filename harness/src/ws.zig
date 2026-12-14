//! WebSocket (RFC 6455), the server's side, as functions over bytes: the
//! answer to the opening handshake, reading a client's frames and writing
//! the server's. No socket is touched here, so every line of it is tested
//! without one. No extensions and no subprotocols: a frame with a reserved
//! bit set is refused.
const std = @import("std");

/// RFC 6455 section 1.3: appended to the client's key before hashing.
pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// The `Sec-WebSocket-Accept` value for a client's `Sec-WebSocket-Key`.
pub fn accept(key: []const u8) [28]u8 {
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(guid);
    var digest: [20]u8 = undefined;
    h.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// The whole answer to a good opening handshake, for a client whose key is `key`.
pub fn switching(out: *std.ArrayList(u8), a: std.mem.Allocator, key: []const u8) !void {
    const acc = accept(key);
    try out.appendSlice(a, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
    try out.appendSlice(a, &acc);
    try out.appendSlice(a, "\r\n\r\n");
}

pub const Op = enum(u4) {
    cont = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    pub fn control(op: Op) bool {
        return @intFromEnum(op) >= 8;
    }
};

pub const Frame = struct {
    fin: bool,
    op: Op,
    /// Unmasked, and a part of the buffer `take` was given.
    payload: []u8,
    /// How many bytes of the buffer this frame was.
    used: usize,
};

pub const FrameError = error{
    /// A client's frame must be masked (section 5.1).
    NotMasked,
    /// Longer than the caller allows, or a length with its top bit set.
    TooLong,
    /// A reserved bit is set, or the opcode is one the RFC does not define.
    Reserved,
    /// A control frame that is fragmented or longer than 125 bytes (section 5.5).
    BadControl,
};

/// The first frame in `buf`, as a client sends it, with its payload unmasked
/// in place. Null while the frame is not all there yet. `max` is the longest
/// payload the caller takes.
pub fn take(buf: []u8, max: usize) FrameError!?Frame {
    if (buf.len < 2) return null;
    const b0 = buf[0];
    const b1 = buf[1];
    if (b0 & 0x70 != 0) return error.Reserved;
    const op: Op = @enumFromInt(@as(u4, @truncate(b0)));
    switch (op) {
        .cont, .text, .binary, .close, .ping, .pong => {},
        _ => return error.Reserved,
    }
    const fin = b0 & 0x80 != 0;
    if (b1 & 0x80 == 0) return error.NotMasked;
    var len: u64 = b1 & 0x7f;
    var at: usize = 2;
    if (op.control() and (!fin or len > 125)) return error.BadControl;
    if (len == 126) {
        if (buf.len < 4) return null;
        len = (@as(u64, buf[2]) << 8) | buf[3];
        at = 4;
    } else if (len == 127) {
        if (buf.len < 10) return null;
        len = 0;
        for (buf[2..10]) |b| len = (len << 8) | b;
        if (len >> 63 != 0) return error.TooLong;
        at = 10;
    }
    if (len > max) return error.TooLong;
    const n: usize = @intCast(len);
    if (buf.len < at + 4 + n) return null;
    const key = buf[at..][0..4].*;
    const payload = buf[at + 4 ..][0..n];
    for (payload, 0..) |*b, i| b.* ^= key[i & 3];
    return .{ .fin = fin, .op = op, .payload = payload, .used = at + 4 + n };
}

fn header(out: *std.ArrayList(u8), a: std.mem.Allocator, op: Op, len: usize, masked: bool) !void {
    try out.append(a, 0x80 | @as(u8, @intFromEnum(op)));
    const m: u8 = if (masked) 0x80 else 0;
    if (len < 126) {
        try out.append(a, m | @as(u8, @intCast(len)));
    } else if (len <= 0xffff) {
        try out.append(a, m | 126);
        try out.append(a, @intCast(len >> 8));
        try out.append(a, @intCast(len & 0xff));
    } else {
        try out.append(a, m | 127);
        var shift: u6 = 56;
        while (true) : (shift -= 8) {
            try out.append(a, @intCast((@as(u64, len) >> shift) & 0xff));
            if (shift == 0) break;
        }
    }
}

/// One whole frame as the server sends it: final, not masked.
pub fn put(out: *std.ArrayList(u8), a: std.mem.Allocator, op: Op, payload: []const u8) !void {
    try header(out, a, op, payload.len, false);
    try out.appendSlice(a, payload);
}

/// One whole frame as a client sends it, masked with `key`. The tests and
/// the stand-in for the other side use it.
pub fn putMasked(out: *std.ArrayList(u8), a: std.mem.Allocator, op: Op, payload: []const u8, key: [4]u8) !void {
    try header(out, a, op, payload.len, true);
    try out.appendSlice(a, &key);
    for (payload, 0..) |b, i| try out.append(a, b ^ key[i & 3]);
}

/// A close frame with a status code (section 5.5.1) and no reason.
pub fn putClose(out: *std.ArrayList(u8), a: std.mem.Allocator, code: u16) !void {
    try put(out, a, .close, &.{ @intCast(code >> 8), @intCast(code & 0xff) });
}

test "accept_is_the_rfcs_example" {
    const got = accept("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &got);
}

test "switching_carries_the_accept_value_and_ends_the_head" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try switching(&out, a, "dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expect(std.mem.startsWith(u8, out.items, "HTTP/1.1 101 "));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\r\n\r\n"));
}

test "take_reads_the_rfcs_masked_hello" {
    var buf = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58, 0xff };
    const f = (try take(&buf, 1024)).?;
    try std.testing.expect(f.fin);
    try std.testing.expectEqual(Op.text, f.op);
    try std.testing.expectEqualStrings("Hello", f.payload);
    try std.testing.expectEqual(@as(usize, 11), f.used);
}

test "take_waits_for_a_frame_that_is_not_all_there" {
    const whole = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    var n: usize = 0;
    while (n < whole.len) : (n += 1) {
        var buf = whole;
        try std.testing.expect((try take(buf[0..n], 1024)) == null);
    }
}

test "take_refuses_an_unmasked_frame_a_reserved_bit_and_a_long_ping" {
    var plain = [_]u8{ 0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f };
    try std.testing.expectError(error.NotMasked, take(&plain, 1024));
    var rsv = [_]u8{ 0xc1, 0x80, 0, 0, 0, 0 };
    try std.testing.expectError(error.Reserved, take(&rsv, 1024));
    var op3 = [_]u8{ 0x83, 0x80, 0, 0, 0, 0 };
    try std.testing.expectError(error.Reserved, take(&op3, 1024));
    var ping = [_]u8{ 0x89, 0xfe, 0x00, 0x7e };
    try std.testing.expectError(error.BadControl, take(&ping, 1024));
    var part = [_]u8{ 0x09, 0x80, 0, 0, 0, 0 };
    try std.testing.expectError(error.BadControl, take(&part, 1024));
}

test "take_refuses_a_payload_over_the_callers_limit" {
    var buf = [_]u8{ 0x81, 0xfe, 0x04, 0x01 };
    try std.testing.expectError(error.TooLong, take(&buf, 1024));
    var huge = [_]u8{ 0x82, 0xff, 0x80, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.TooLong, take(&huge, 1024));
}

test "put_writes_the_rfcs_unmasked_hello" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try put(&out, a, .text, "Hello");
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f }, out.items);
}

test "a_masked_frame_of_each_length_form_comes_back_whole" {
    const a = std.testing.allocator;
    for ([_]usize{ 0, 1, 125, 126, 300, 65535, 65536, 70000 }) |n| {
        const payload = try a.alloc(u8, n);
        defer a.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate(i *% 31);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try putMasked(&out, a, .binary, payload, .{ 1, 2, 3, 4 });
        const f = (try take(out.items, 1 << 20)).?;
        try std.testing.expectEqual(Op.binary, f.op);
        try std.testing.expectEqual(out.items.len, f.used);
        try std.testing.expectEqual(n, f.payload.len);
        for (f.payload, 0..) |b, i| try std.testing.expectEqual(@as(u8, @truncate(i *% 31)), b);
    }
}

test "put_close_carries_the_code" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try putClose(&out, a, 1000);
    try std.testing.expectEqualSlices(u8, &.{ 0x88, 0x02, 0x03, 0xe8 }, out.items);
}
