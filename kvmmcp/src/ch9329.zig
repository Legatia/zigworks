//! The CH9329's serial protocol: frames to the chip and its replies.
//!
//! A frame is 57 AB, an address, a command, the number of data bytes, the
//! data, and the sum of everything before it modulo 256. Written from the
//! kvm-serial project's description of the protocol and from excerpts of
//! WCH's protocol document (see the README for both).
const std = @import("std");

pub const head = [2]u8{ 0x57, 0xAB };
pub const addr: u8 = 0x00;

pub const cmd_get_info: u8 = 0x01;
pub const cmd_keyboard: u8 = 0x02;
pub const cmd_mouse_abs: u8 = 0x04;
pub const cmd_mouse_rel: u8 = 0x05;
/// A reply has the command's code with this set; an error reply has
/// `reply_error` set.
pub const reply_ok: u8 = 0x80;
pub const reply_error: u8 = 0xC0;

/// The chip's absolute pointer runs from 0 to 4095 on both axes.
pub const abs_range = 4096;
pub const max_data = 64;
/// The longest frame this code sends or reads.
pub const max_frame = 6 + max_data;

pub const mod_ctrl: u8 = 0x01;
pub const mod_shift: u8 = 0x02;
pub const mod_alt: u8 = 0x04;
pub const mod_gui: u8 = 0x08;
pub const mod_rctrl: u8 = 0x10;
pub const mod_rshift: u8 = 0x20;
pub const mod_ralt: u8 = 0x40;
pub const mod_rgui: u8 = 0x80;

pub const button_left: u8 = 0x01;
pub const button_right: u8 = 0x02;
pub const button_middle: u8 = 0x04;

pub fn sum(bytes: []const u8) u8 {
    var s: u8 = 0;
    for (bytes) |b| s +%= b;
    return s;
}

/// Writes one frame into `buf` and gives the part that was written.
pub fn frame(buf: *[max_frame]u8, cmd: u8, data: []const u8) []const u8 {
    std.debug.assert(data.len <= max_data);
    buf[0] = head[0];
    buf[1] = head[1];
    buf[2] = addr;
    buf[3] = cmd;
    buf[4] = @intCast(data.len);
    @memcpy(buf[5..][0..data.len], data);
    buf[5 + data.len] = sum(buf[0 .. 5 + data.len]);
    return buf[0 .. 6 + data.len];
}

pub fn getInfo(buf: *[max_frame]u8) []const u8 {
    return frame(buf, cmd_get_info, &.{});
}

/// The keys that are down: modifiers and up to six key codes. No key and
/// no modifier is "all released".
pub fn keyboard(buf: *[max_frame]u8, mods: u8, keys: []const u8) []const u8 {
    std.debug.assert(keys.len <= 6);
    var d: [8]u8 = @splat(0);
    d[0] = mods;
    @memcpy(d[2..][0..keys.len], keys);
    return frame(buf, cmd_keyboard, &d);
}

/// The pointer at x, y (each 0 to 4095) with these buttons down.
pub fn mouseAbs(buf: *[max_frame]u8, buttons: u8, x: u16, y: u16, wheel: i8) []const u8 {
    std.debug.assert(x < abs_range and y < abs_range);
    const d = [7]u8{ 0x02, buttons, @truncate(x), @intCast(x >> 8), @truncate(y), @intCast(y >> 8), @bitCast(wheel) };
    return frame(buf, cmd_mouse_abs, &d);
}

/// The pointer moved by dx, dy and the wheel by `wheel`, each -127 to 127.
pub fn mouseRel(buf: *[max_frame]u8, buttons: u8, dx: i8, dy: i8, wheel: i8) []const u8 {
    std.debug.assert(dx != -128 and dy != -128 and wheel != -128);
    const d = [5]u8{ 0x01, buttons, @bitCast(dx), @bitCast(dy), @bitCast(wheel) };
    return frame(buf, cmd_mouse_rel, &d);
}

/// Where the centre of pixel `p` of a frame `size` pixels wide (or high)
/// lies in the chip's 0 to 4095. Null when the pixel is not in the frame.
pub fn toAbs(p: i64, size: u32) ?u16 {
    if (size == 0 or p < 0 or p >= size) return null;
    const v = @divFloor((2 * p + 1) * abs_range, 2 * @as(i64, size));
    return @intCast(@min(v, abs_range - 1));
}

pub const Frame = struct {
    cmd: u8,
    data: []const u8,
};

/// Takes bytes as they arrive and gives whole frames. Bytes before a head
/// are dropped. A frame with a wrong sum is given as `.bad`.
pub const Parser = struct {
    buf: [max_frame]u8 = undefined,
    len: usize = 0,

    pub const Got = union(enum) { frame: Frame, bad: Frame };

    /// Feeds one byte. A frame's data is valid until the next byte is fed.
    pub fn feed(p: *Parser, b: u8) ?Got {
        if (p.len == 0 and b != head[0]) return null;
        if (p.len == 1 and b != head[1]) {
            p.len = if (b == head[0]) 1 else 0;
            return null;
        }
        if (p.len == 4 and b > max_data) {
            p.len = 0;
            return null;
        }
        p.buf[p.len] = b;
        p.len += 1;
        if (p.len < 6 or p.len < 6 + @as(usize, p.buf[4])) return null;
        const n = p.len;
        p.len = 0;
        const f: Frame = .{ .cmd = p.buf[3], .data = p.buf[5 .. n - 1] };
        return if (sum(p.buf[0 .. n - 1]) == p.buf[n - 1]) .{ .frame = f } else .{ .bad = f };
    }
};

/// What the chip says about itself.
pub const Info = struct {
    /// 0x30 is V1.0, 0x31 is V1.1.
    version: u8,
    /// Whether the target has recognised the chip as a USB device.
    usb: bool,
    usb_raw: u8,
    /// The lock lights, as the chip gives them. Its bits are not decoded.
    lights: u8,
};

pub fn parseInfo(f: Frame) ?Info {
    if (f.cmd != (cmd_get_info | reply_ok) or f.data.len < 3) return null;
    return .{ .version = f.data[0], .usb = f.data[1] != 0, .usb_raw = f.data[1], .lights = f.data[2] };
}

pub const Ack = union(enum) {
    ok,
    /// The chip answered with a status other than 0, or with an error reply.
    status: u8,
    /// A reply to some other command.
    other,
};

/// What a reply says about the command `cmd` that was sent.
pub fn ack(cmd: u8, f: Frame) Ack {
    if (f.cmd == (cmd | reply_error)) return .{ .status = if (f.data.len > 0) f.data[0] else 0xFF };
    if (f.cmd != (cmd | reply_ok)) return .other;
    // the reply to get info carries the info, not a status
    if (cmd == cmd_get_info or f.data.len == 0) return .ok;
    return if (f.data[0] == 0) .ok else .{ .status = f.data[0] };
}

const testing = std.testing;

test "the_page's_example_for_a_has_the_sum_0x10" {
    var b: [max_frame]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x02, 0x08, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10 }, keyboard(&b, 0, &.{0x04}));
}

test "all_keys_released_has_the_sum_0x0c" {
    var b: [max_frame]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x02, 0x08, 0, 0, 0, 0, 0, 0, 0, 0, 0x0C }, keyboard(&b, 0, &.{}));
}

test "get_info_is_six_bytes_with_the_sum_0x03" {
    var b: [max_frame]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x01, 0x00, 0x03 }, getInfo(&b));
}

test "the_sum_wraps_at_256" {
    try testing.expectEqual(@as(u8, 0x02), sum(&.{ 0x57, 0xAB }));
    try testing.expectEqual(@as(u8, 0xFE), sum(&.{ 0xFF, 0xFF }));
    try testing.expectEqual(@as(u8, 0), sum(&.{}));
}

test "a_chord_carries_modifiers_and_up_to_six_keys" {
    var b: [max_frame]u8 = undefined;
    const f = keyboard(&b, mod_ctrl | mod_alt, &.{ 0x4C, 0x04, 0x05, 0x06, 0x07, 0x08 });
    try testing.expectEqual(@as(usize, 14), f.len);
    try testing.expectEqual(@as(u8, 0x05), f[5]);
    try testing.expectEqual(@as(u8, 0), f[6]);
    try testing.expectEqualSlices(u8, &.{ 0x4C, 0x04, 0x05, 0x06, 0x07, 0x08 }, f[7..13]);
    try testing.expectEqual(sum(f[0..13]), f[13]);
}

test "the_absolute_pointer_is_low_byte_first" {
    var b: [max_frame]u8 = undefined;
    // 57+AB+00+04+07 = 0x10D; 02+01+FF+0F+2C+01+00 = 0x13E; together 0x24B
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x04, 0x07, 0x02, 0x01, 0xFF, 0x0F, 0x2C, 0x01, 0x00, 0x4B }, mouseAbs(&b, button_left, 4095, 300, 0));
}

test "the_relative_pointer_is_three_signed_bytes" {
    var b: [max_frame]u8 = undefined;
    // 57+AB+00+05+05 = 0x10C; 01+00+FF+7F+81 = 0x200; together 0x30C
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x05, 0x05, 0x01, 0x00, 0xFF, 0x7F, 0x81, 0x0C }, mouseRel(&b, 0, -1, 127, -127));
}

test "a_pixel's_centre_is_mapped_into_0_to_4095" {
    try testing.expectEqual(@as(u16, 2), toAbs(0, 1024).?);
    try testing.expectEqual(@as(u16, 514), toAbs(128, 1024).?);
    try testing.expectEqual(@as(u16, 4094), toAbs(1023, 1024).?);
    try testing.expectEqual(@as(u16, 515), toAbs(75, 600).?);
    try testing.expectEqual(@as(u16, 2048), toAbs(0, 1).?);
    try testing.expectEqual(@as(u16, 0), toAbs(1, 8192).?);
    try testing.expectEqual(@as(u16, 4095), toAbs(8191, 8192).?);
}

test "a_point_outside_the_frame_has_no_place" {
    try testing.expect(toAbs(-1, 1024) == null);
    try testing.expect(toAbs(1024, 1024) == null);
    try testing.expect(toAbs(0, 0) == null);
}

fn feedAll(p: *Parser, bytes: []const u8) ?Parser.Got {
    var last: ?Parser.Got = null;
    for (bytes) |b| if (p.feed(b)) |g| {
        last = g;
    };
    return last;
}

test "a_reply_is_read_byte_by_byte_and_noise_before_it_is_dropped" {
    var p: Parser = .{};
    const g = feedAll(&p, &.{ 0x00, 0x57, 0x57, 0xAB, 0x00, 0x82, 0x01, 0x00, 0x85 }).?;
    try testing.expectEqual(@as(u8, 0x82), g.frame.cmd);
    try testing.expectEqualSlices(u8, &.{0x00}, g.frame.data);
    try testing.expectEqual(Ack.ok, ack(cmd_keyboard, g.frame));
}

test "a_frame_with_a_wrong_sum_is_not_taken_as_good" {
    var p: Parser = .{};
    const g = feedAll(&p, &.{ 0x57, 0xAB, 0x00, 0x82, 0x01, 0x00, 0x86 }).?;
    try testing.expect(g == .bad);
    // and the parser reads on
    try testing.expect(feedAll(&p, &.{ 0x57, 0xAB, 0x00, 0x82, 0x01, 0x00, 0x85 }).? == .frame);
}

test "a_length_no_frame_has_starts_the_search_again" {
    var p: Parser = .{};
    try testing.expect(feedAll(&p, &.{ 0x57, 0xAB, 0x00, 0x82, 0xFF }) == null);
    try testing.expect(feedAll(&p, &.{ 0x57, 0xAB, 0x00, 0x82, 0x01, 0x00, 0x85 }).? == .frame);
}

test "a_reply_says_ok_a_status_or_that_it_answers_something_else" {
    try testing.expectEqual(Ack.ok, ack(cmd_mouse_abs, .{ .cmd = 0x84, .data = &.{0} }));
    try testing.expectEqual(Ack{ .status = 0xE1 }, ack(cmd_mouse_abs, .{ .cmd = 0x84, .data = &.{0xE1} }));
    try testing.expectEqual(Ack{ .status = 0xE4 }, ack(cmd_keyboard, .{ .cmd = 0xC2, .data = &.{0xE4} }));
    try testing.expectEqual(Ack.other, ack(cmd_keyboard, .{ .cmd = 0x84, .data = &.{0} }));
    try testing.expectEqual(Ack.ok, ack(cmd_get_info, .{ .cmd = 0x81, .data = &.{ 0x30, 1, 0, 0, 0, 0, 0, 0 } }));
    try testing.expectEqual(Ack{ .status = 0xE1 }, ack(cmd_get_info, .{ .cmd = 0xC1, .data = &.{0xE1} }));
}

test "the_info_reply_gives_version_and_whether_the_target_sees_the_chip" {
    const on = parseInfo(.{ .cmd = 0x81, .data = &.{ 0x30, 0x01, 0x03, 0, 0, 0, 0, 0 } }).?;
    try testing.expectEqual(@as(u8, 0x30), on.version);
    try testing.expect(on.usb);
    try testing.expectEqual(@as(u8, 3), on.lights);
    try testing.expect(!parseInfo(.{ .cmd = 0x81, .data = &.{ 0x31, 0x00, 0, 0, 0, 0, 0, 0 } }).?.usb);
    try testing.expect(parseInfo(.{ .cmd = 0x82, .data = &.{ 0x30, 1, 0 } }) == null);
    try testing.expect(parseInfo(.{ .cmd = 0x81, .data = &.{0x30} }) == null);
}
