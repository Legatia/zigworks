//! `--sim`: kvmmcp plays the chip itself. It answers as the chip would and
//! writes down what the frames it was sent mean, one line each, so that an
//! owner or a test can read what a real target would have received:
//!
//!   info                 the chip was asked what it is
//!   typed: hello         keys that give text, one after the other
//!   key: ctrl+alt+t      any other press
//!   move to 514,515      the absolute pointer, in the chip's 0 to 4095
//!   click at 514,515     a left press there (right click at, middle click at)
//!   move by -30,12       the relative pointer
//!   scroll -3            the wheel
//!   bad frame            a frame whose sum was wrong
//!
//! scripts/chip.py writes the same lines from a pty. That one is written
//! separately, in another language, and is the check of the encoder; this
//! one shares the key table with it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ch = @import("ch9329.zig");
const keys = @import("keys.zig");
const config = @import("config.zig");
const port = @import("port.zig");

/// What frames mean, as lines.
pub const Decoder = struct {
    a: Allocator,
    lines: std.ArrayList(u8) = .empty,
    typed: std.ArrayList(u8) = .empty,
    buttons: u8 = 0,

    pub fn deinit(d: *Decoder) void {
        d.lines.deinit(d.a);
        d.typed.deinit(d.a);
    }

    /// Ends a run of typed text.
    pub fn flush(d: *Decoder) !void {
        if (d.typed.items.len == 0) return;
        try d.lines.print(d.a, "typed: {s}\n", .{d.typed.items});
        d.typed.clearRetainingCapacity();
    }

    pub fn bad(d: *Decoder) !void {
        try d.flush();
        try d.lines.appendSlice(d.a, "bad frame\n");
    }

    pub fn take(d: *Decoder, f: ch.Frame) !void {
        switch (f.cmd) {
            ch.cmd_get_info => {
                try d.flush();
                try d.lines.appendSlice(d.a, "info\n");
            },
            ch.cmd_keyboard => {
                if (f.data.len != 8) return d.bad();
                var c: keys.Chord = .{ .mods = f.data[0] };
                for (f.data[2..8]) |k| if (k != 0) {
                    c.keys[c.n] = k;
                    c.n += 1;
                };
                if (c.mods == 0 and c.n == 0) return; // all released
                const shift_only = c.mods & ~(ch.mod_shift | ch.mod_rshift) == 0;
                if (shift_only and c.n == 1) if (keys.charOf(c.keys[0], c.mods != 0)) |char| return d.typed.append(d.a, char);
                try d.flush();
                var buf: [96]u8 = undefined;
                try d.lines.print(d.a, "key: {s}\n", .{c.write(&buf)});
            },
            ch.cmd_mouse_abs => {
                if (f.data.len != 7 or f.data[0] != 0x02) return d.bad();
                try d.flush();
                const b = f.data[1];
                const x = @as(u16, f.data[2]) | @as(u16, f.data[3]) << 8;
                const y = @as(u16, f.data[4]) | @as(u16, f.data[5]) << 8;
                if (b == 0 and d.buttons == 0) {
                    try d.lines.print(d.a, "move to {d},{d}\n", .{ x, y });
                } else if (b != 0 and d.buttons == 0) {
                    const which = switch (b) {
                        ch.button_left => "click",
                        ch.button_right => "right click",
                        ch.button_middle => "middle click",
                        else => "several buttons",
                    };
                    try d.lines.print(d.a, "{s} at {d},{d}\n", .{ which, x, y });
                }
                d.buttons = b;
                try d.wheel(f.data[6]);
            },
            ch.cmd_mouse_rel => {
                if (f.data.len != 5 or f.data[0] != 0x01) return d.bad();
                try d.flush();
                const dx: i8 = @bitCast(f.data[2]);
                const dy: i8 = @bitCast(f.data[3]);
                if (dx != 0 or dy != 0) try d.lines.print(d.a, "move by {d},{d}\n", .{ dx, dy });
                if (f.data[1] != d.buttons and f.data[1] != 0) try d.lines.print(d.a, "buttons {d}\n", .{f.data[1]});
                d.buttons = f.data[1];
                try d.wheel(f.data[4]);
            },
            else => {
                try d.flush();
                try d.lines.print(d.a, "unknown command 0x{x:0>2}\n", .{f.cmd});
            },
        }
    }

    fn wheel(d: *Decoder, raw: u8) !void {
        const w: i8 = @bitCast(raw);
        if (w != 0) try d.lines.print(d.a, "scroll {d}\n", .{w});
    }
};

/// The stand-in chip behind every machine's port when kvmmcp runs with
/// `--sim RECORD`. One for all machines: when the file lists more than one,
/// a line starts with the machine's name in brackets, "[desk] typed: hello".
pub const Sim = struct {
    gpa: Allocator,
    io: Io,
    record: []const u8,
    name_lines: bool,
    current: []const u8 = "",
    decoder: Decoder,
    parser: ch.Parser = .{},
    pending: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, io: Io, record: []const u8, name_lines: bool) Sim {
        return .{ .gpa = gpa, .io = io, .record = record, .name_lines = name_lines, .decoder = .{ .a = gpa } };
    }

    pub fn deinit(s: *Sim) void {
        s.decoder.deinit();
        s.pending.deinit(s.gpa);
    }

    pub fn opener(s: *Sim) port.Opener {
        return .{ .ctx = s, .openFn = openFn };
    }

    fn openFn(ctx: *anyopaque, m: *const config.Machine) anyerror!port.Port {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        settleFn(ctx);
        s.current = m.name;
        return .{ .ctx = s, .vt = &vt };
    }

    const vt: port.Port.VTable = .{ .write = writeFn, .read = readFn, .settle = settleFn, .close = closeFn };

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        for (bytes) |b| {
            const got = s.parser.feed(b) orelse continue;
            var buf: [ch.max_frame]u8 = undefined;
            switch (got) {
                .bad => |f| {
                    try s.decoder.bad();
                    // 0xE4 is "wrong sum" as I remember WCH's table; kvmmcp only shows the number
                    try s.pending.appendSlice(s.gpa, ch.frame(&buf, f.cmd | ch.reply_error, &.{0xE4}));
                },
                .frame => |f| {
                    try s.decoder.take(f);
                    if (f.cmd == ch.cmd_get_info) {
                        try s.pending.appendSlice(s.gpa, ch.frame(&buf, f.cmd | ch.reply_ok, &.{ 0x30, 0x01, 0, 0, 0, 0, 0, 0 }));
                    } else try s.pending.appendSlice(s.gpa, ch.frame(&buf, f.cmd | ch.reply_ok, &.{0x00}));
                },
            }
        }
    }

    fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        const n = @min(buf.len, s.pending.items.len);
        @memcpy(buf[0..n], s.pending.items[0..n]);
        s.pending.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// Writes what was decoded since the last time into the record.
    fn settleFn(ctx: *anyopaque) void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.decoder.flush() catch return;
        if (s.decoder.lines.items.len == 0) return;
        defer s.decoder.lines.clearRetainingCapacity();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        if (s.name_lines) {
            var it = std.mem.splitScalar(u8, s.decoder.lines.items, '\n');
            while (it.next()) |l| if (l.len > 0) out.print(s.gpa, "[{s}] {s}\n", .{ s.current, l }) catch return;
        } else out.appendSlice(s.gpa, s.decoder.lines.items) catch return;
        const f = Io.Dir.cwd().createFile(s.io, s.record, .{ .truncate = false }) catch return;
        defer f.close(s.io);
        const at = f.length(s.io) catch return;
        f.writePositionalAll(s.io, out.items, at) catch {};
    }

    fn closeFn(ctx: *anyopaque) void {
        settleFn(ctx);
    }
};

const testing = std.testing;

fn feed(d: *Decoder, bytes: []const u8) !void {
    var p: ch.Parser = .{};
    for (bytes) |b| if (p.feed(b)) |g| switch (g) {
        .frame => |f| try d.take(f),
        .bad => try d.bad(),
    };
}

test "frames_are_read_back_as_what_a_target_would_get" {
    var d: Decoder = .{ .a = testing.allocator };
    defer d.deinit();
    var b: [ch.max_frame]u8 = undefined;
    try feed(&d, ch.getInfo(&b));
    for ("Hi, you!") |c| {
        const s = keys.stroke(c).?;
        try feed(&d, ch.keyboard(&b, if (s.shift) ch.mod_shift else 0, &.{s.code}));
        try feed(&d, ch.keyboard(&b, 0, &.{}));
    }
    try feed(&d, ch.keyboard(&b, 0, &.{keys.key_enter}));
    try feed(&d, ch.keyboard(&b, 0, &.{}));
    try feed(&d, ch.keyboard(&b, ch.mod_ctrl | ch.mod_ralt, &.{0x17}));
    try feed(&d, ch.keyboard(&b, 0, &.{}));
    try feed(&d, ch.mouseAbs(&b, 0, 514, 515, 0));
    try feed(&d, ch.mouseAbs(&b, ch.button_left, 514, 515, 0));
    try feed(&d, ch.mouseAbs(&b, 0, 514, 515, 0));
    try feed(&d, ch.mouseAbs(&b, ch.button_right, 1, 2, 0));
    try feed(&d, ch.mouseAbs(&b, 0, 1, 2, 0));
    try feed(&d, ch.mouseRel(&b, 0, -30, 12, 0));
    try feed(&d, ch.mouseRel(&b, 0, 0, 0, -3));
    try feed(&d, &.{ 0x57, 0xAB, 0x00, 0x02, 0x08, 0, 0, 4, 0, 0, 0, 0, 0, 0x11 });
    try d.flush();
    try testing.expectEqualStrings(
        \\info
        \\typed: Hi, you!
        \\key: enter
        \\key: ctrl+alt+t
        \\move to 514,515
        \\click at 514,515
        \\right click at 1,2
        \\move by -30,12
        \\scroll -3
        \\bad frame
        \\
    , d.lines.items);
}
