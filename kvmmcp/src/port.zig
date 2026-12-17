//! The line to a chip: bytes out, bytes in within a wait. Behind it is a
//! serial device, the stand-in of `--sim`, or a test's fake.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ch = @import("ch9329.zig");
const config = @import("config.zig");

pub const Port = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        write: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
        /// Up to buf.len bytes; 0 when nothing came within `wait_ms`.
        read: *const fn (ctx: *anyopaque, buf: []u8, wait_ms: u32) anyerror!usize,
        /// One tool call is over.
        settle: *const fn (ctx: *anyopaque) void,
        close: *const fn (ctx: *anyopaque) void,
    };

    pub fn write(p: Port, bytes: []const u8) !void {
        return p.vt.write(p.ctx, bytes);
    }
    pub fn read(p: Port, buf: []u8, wait_ms: u32) !usize {
        return p.vt.read(p.ctx, buf, wait_ms);
    }
    pub fn settle(p: Port) void {
        p.vt.settle(p.ctx);
    }
    pub fn close(p: Port) void {
        p.vt.close(p.ctx);
    }
};

/// Opens the port of a machine.
pub const Opener = struct {
    ctx: *anyopaque,
    openFn: *const fn (ctx: *anyopaque, m: *const config.Machine) anyerror!Port,

    pub fn open(o: Opener, m: *const config.Machine) !Port {
        return o.openFn(o.ctx, m);
    }
};

/// How long the chip has to answer one frame.
pub const reply_wait_ms = 500;

pub const SendError = error{
    /// The chip did not answer in time.
    NoReply,
    /// It answered with an error or a status other than 0 (in `Link.status`).
    ChipRefused,
    /// Writing to or reading from the port failed.
    PortFailed,
};

/// Frames to the chip, each one answered before the next is sent.
pub const Link = struct {
    port: Port,
    parser: ch.Parser = .{},
    /// The status of the last refusal.
    status: u8 = 0,

    /// Sends one frame and waits for the chip's reply to it. The reply's
    /// data is valid until the next call.
    pub fn exchange(l: *Link, bytes: []const u8) SendError!ch.Frame {
        const cmd = bytes[3];
        l.parser = .{};
        l.port.write(bytes) catch return error.PortFailed;
        var waited: u32 = 0;
        const step = 100;
        while (waited < reply_wait_ms) {
            var buf: [32]u8 = undefined;
            const n = l.port.read(&buf, step) catch return error.PortFailed;
            if (n == 0) {
                waited += step;
                continue;
            }
            for (buf[0..n]) |b| {
                const got = l.parser.feed(b) orelse continue;
                switch (got) {
                    .bad => {},
                    .frame => |f| switch (ch.ack(cmd, f)) {
                        .ok => return f,
                        .status => |s| {
                            l.status = s;
                            return error.ChipRefused;
                        },
                        .other => {},
                    },
                }
            }
        }
        return error.NoReply;
    }

    pub fn send(l: *Link, bytes: []const u8) SendError!void {
        _ = try l.exchange(bytes);
    }

    pub fn info(l: *Link) SendError!ch.Info {
        var b: [ch.max_frame]u8 = undefined;
        const f = try l.exchange(ch.getInfo(&b));
        return ch.parseInfo(f) orelse error.NoReply;
    }
};

/// A chip for tests: it records the frames it was sent and answers as told.
pub const Fake = struct {
    gpa: Allocator,
    /// Every frame written, one after the other.
    sent: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(u8) = .empty,
    parser: ch.Parser = .{},
    usb: u8 = 1,
    /// Answers nothing from this frame on (counted from 0); null: answers all.
    mute_from: ?usize = null,
    /// Answers this frame (counted from 0) with an error reply.
    refuse_at: ?usize = null,
    /// Writing fails from this frame on (counted from 0): the cable was pulled.
    break_from: ?usize = null,
    frames: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    settles: usize = 0,
    fail_open: bool = false,

    pub fn opener(f: *Fake) Opener {
        return .{ .ctx = f, .openFn = openFn };
    }

    pub fn deinit(f: *Fake) void {
        f.sent.deinit(f.gpa);
        f.pending.deinit(f.gpa);
    }

    pub fn clear(f: *Fake) void {
        f.sent.clearRetainingCapacity();
    }

    fn openFn(ctx: *anyopaque, _: *const config.Machine) anyerror!Port {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.fail_open) return error.FileNotFound;
        f.opens += 1;
        return .{ .ctx = f, .vt = &vt };
    }

    const vt: Port.VTable = .{ .write = writeFn, .read = readFn, .settle = settleFn, .close = closeFn };

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.break_from) |n| if (f.frames >= n) return error.BrokenPipe;
        try f.sent.appendSlice(f.gpa, bytes);
        for (bytes) |b| {
            const got = f.parser.feed(b) orelse continue;
            const fr = switch (got) {
                .frame => |x| x,
                .bad => continue,
            };
            defer f.frames += 1;
            if (f.mute_from) |n| if (f.frames >= n) continue;
            var buf: [ch.max_frame]u8 = undefined;
            if (f.refuse_at != null and f.refuse_at.? == f.frames) {
                try f.pending.appendSlice(f.gpa, ch.frame(&buf, fr.cmd | ch.reply_error, &.{0xE5}));
            } else if (fr.cmd == ch.cmd_get_info) {
                try f.pending.appendSlice(f.gpa, ch.frame(&buf, fr.cmd | ch.reply_ok, &.{ 0x30, f.usb, 0, 0, 0, 0, 0, 0 }));
            } else try f.pending.appendSlice(f.gpa, ch.frame(&buf, fr.cmd | ch.reply_ok, &.{0}));
        }
    }

    fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const n = @min(buf.len, f.pending.items.len);
        @memcpy(buf[0..n], f.pending.items[0..n]);
        f.pending.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    fn settleFn(ctx: *anyopaque) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.settles += 1;
    }

    fn closeFn(ctx: *anyopaque) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.closes += 1;
        f.pending.clearRetainingCapacity();
    }
};

const testing = std.testing;
const machine: config.Machine = .{ .name = "t" };

test "a_frame_is_sent_and_its_reply_is_waited_for" {
    var fake: Fake = .{ .gpa = testing.allocator };
    defer fake.deinit();
    var link: Link = .{ .port = try fake.opener().open(&machine) };
    var b: [ch.max_frame]u8 = undefined;
    try link.send(ch.keyboard(&b, 0, &.{0x04}));
    try testing.expectEqualSlices(u8, &.{ 0x57, 0xAB, 0x00, 0x02, 0x08, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10 }, fake.sent.items);
    const i = try link.info();
    try testing.expect(i.usb);
    try testing.expectEqual(@as(u8, 0x30), i.version);
}

test "a_chip_that_does_not_answer_is_an_error" {
    var fake: Fake = .{ .gpa = testing.allocator, .mute_from = 0 };
    defer fake.deinit();
    var link: Link = .{ .port = try fake.opener().open(&machine) };
    var b: [ch.max_frame]u8 = undefined;
    try testing.expectError(error.NoReply, link.send(ch.keyboard(&b, 0, &.{0x04})));
}

test "an_error_reply_is_an_error_and_its_status_is_kept" {
    var fake: Fake = .{ .gpa = testing.allocator, .refuse_at = 0 };
    defer fake.deinit();
    var link: Link = .{ .port = try fake.opener().open(&machine) };
    var b: [ch.max_frame]u8 = undefined;
    try testing.expectError(error.ChipRefused, link.send(ch.mouseAbs(&b, 0, 1, 1, 0)));
    try testing.expectEqual(@as(u8, 0xE5), link.status);
    try link.send(ch.mouseAbs(&b, 0, 1, 1, 0));
}
