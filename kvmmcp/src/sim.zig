//! `--sim`: kvmmcp plays the chip itself. It answers as the chip would and
//! writes down what the frames it was sent mean, one line each, so that an
//! owner or a test can read what a real target would have received:
//!
//!   info                 the chip was asked what it is
//!   typed: hello         keys that give text in the machine's layout, one
//!                        after the other, a dead key and its letter as one
//!   key: ctrl+alt+t      any other press
//!   move to 514,515      the absolute pointer, in the chip's 0 to 4095
//!   click at 514,515     a left press there (right click at, middle click at)
//!   drag to 600,515      the pointer moved with a button held
//!   release at 700,515   the button let go after it was dragged
//!   shift+click at 1,2   a mouse line while modifiers are held
//!   move by -30,12       the relative pointer
//!   scroll -3            the wheel
//!   bad frame            a frame whose sum was wrong
//!
//! scripts/chip.py writes the same lines from a pty, for a US layout only.
//! That one is written separately, in another language, and is the check
//! of the encoder; this one shares the layout tables with kvmmcp.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ch = @import("ch9329.zig");
const keys = @import("keys.zig");
const layouts = @import("layouts.zig");
const config = @import("config.zig");
const port = @import("port.zig");

/// What frames mean, as lines.
pub const Decoder = struct {
    a: Allocator,
    layout: *const layouts.Layout = layouts.us,
    lines: std.ArrayList(u8) = .empty,
    typed: std.ArrayList(u8) = .empty,
    buttons: u8 = 0,
    /// A dead key pressed and waiting for its letter.
    dead: ?layouts.Press = null,
    /// Modifiers held with no other key, and whether a mouse line used them.
    held: u8 = 0,
    held_used: bool = false,
    /// Where the absolute pointer is, and whether it moved with a button held.
    at: [2]u16 = .{ 0, 0 },
    dragged: bool = false,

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
                var buf: [96]u8 = undefined;
                if (c.n == 0) {
                    if (c.mods != 0) {
                        // modifiers alone: a line once it is known whether a click used them
                        d.held = c.mods;
                        d.held_used = false;
                        return;
                    }
                    // all released
                    if (d.held != 0 and !d.held_used) {
                        try d.flush();
                        const h: keys.Chord = .{ .mods = d.held };
                        try d.lines.print(d.a, "key: {s}\n", .{h.write(&buf, d.layout)});
                    }
                    d.held = 0;
                    return;
                }
                d.held = 0;
                if (c.n == 1) {
                    const k = c.keys[0];
                    if (d.dead) |dk| {
                        d.dead = null;
                        if (layouts.composed(d.layout, dk, k, c.mods)) |cp| return d.char(cp);
                        try d.flush();
                        const dc: keys.Chord = .{ .mods = dk.mods, .keys = .{ dk.key, 0, 0, 0, 0, 0 }, .n = 1 };
                        try d.lines.print(d.a, "dead key {s} and no letter for it\n", .{dc.write(&buf, d.layout)});
                    } else if (layouts.isDead(d.layout, k, c.mods)) {
                        d.dead = .{ .key = k, .mods = c.mods };
                        return;
                    }
                    if (layouts.charOf(d.layout, k, c.mods)) |cp| return d.char(cp);
                }
                try d.flush();
                try d.lines.print(d.a, "key: {s}\n", .{c.write(&buf, d.layout)});
            },
            ch.cmd_mouse_abs => {
                if (f.data.len != 7 or f.data[0] != 0x02) return d.bad();
                try d.flush();
                const b = f.data[1];
                const x = @as(u16, f.data[2]) | @as(u16, f.data[3]) << 8;
                const y = @as(u16, f.data[4]) | @as(u16, f.data[5]) << 8;
                const moved = x != d.at[0] or y != d.at[1];
                var pre: [96]u8 = undefined;
                const prefix = try d.heldPrefix(&pre);
                if (b == 0 and d.buttons == 0) {
                    try d.lines.print(d.a, "{s}move to {d},{d}\n", .{ prefix, x, y });
                } else if (b != 0 and d.buttons == 0) {
                    const which = switch (b) {
                        ch.button_left => "click",
                        ch.button_right => "right click",
                        ch.button_middle => "middle click",
                        else => "several buttons",
                    };
                    try d.lines.print(d.a, "{s}{s} at {d},{d}\n", .{ prefix, which, x, y });
                    d.dragged = false;
                } else if (b != 0 and moved) {
                    try d.lines.print(d.a, "{s}drag to {d},{d}\n", .{ prefix, x, y });
                    d.dragged = true;
                } else if (b == 0 and d.dragged) {
                    try d.lines.print(d.a, "{s}release at {d},{d}\n", .{ prefix, x, y });
                    d.dragged = false;
                }
                d.at = .{ x, y };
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

    fn char(d: *Decoder, cp: u21) !void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &b) catch return d.bad();
        try d.typed.appendSlice(d.a, b[0..n]);
    }

    /// "shift+" while modifiers are held alone, and marks them used.
    fn heldPrefix(d: *Decoder, buf: *[96]u8) ![]const u8 {
        if (d.held == 0) return "";
        d.held_used = true;
        const h: keys.Chord = .{ .mods = d.held };
        const w = h.write(buf, d.layout);
        buf[w.len] = '+';
        return buf[0 .. w.len + 1];
    }

    fn wheel(d: *Decoder, raw: u8) !void {
        const w: i8 = @bitCast(raw);
        if (w != 0) try d.lines.print(d.a, "scroll {d}\n", .{w});
    }
};

/// The stand-in chip behind every machine's port when kvmmcp runs with
/// `--sim RECORD`, one for each machine, all writing into one record. When
/// the file lists more than one machine, a line starts with the machine's
/// name in brackets, "[desk] typed: hello".
pub const Sim = struct {
    gpa: Allocator,
    io: Io,
    record: []const u8,
    name_lines: bool,
    chips: std.ArrayList(*Chip) = .empty,

    const Chip = struct {
        sim: *Sim,
        name: []const u8,
        decoder: Decoder,
        parser: ch.Parser = .{},
        pending: std.ArrayList(u8) = .empty,
    };

    pub fn init(gpa: Allocator, io: Io, record: []const u8, name_lines: bool) Sim {
        return .{ .gpa = gpa, .io = io, .record = record, .name_lines = name_lines };
    }

    pub fn deinit(s: *Sim) void {
        for (s.chips.items) |c| {
            c.decoder.deinit();
            c.pending.deinit(s.gpa);
            s.gpa.destroy(c);
        }
        s.chips.deinit(s.gpa);
    }

    pub fn opener(s: *Sim) port.Opener {
        return .{ .ctx = s, .openFn = openFn };
    }

    fn openFn(ctx: *anyopaque, m: *const config.Machine) anyerror!port.Port {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        for (s.chips.items) |c| if (std.mem.eql(u8, c.name, m.name)) {
            settleFn(c);
            c.pending.clearRetainingCapacity();
            return .{ .ctx = c, .vt = &vt };
        };
        const c = try s.gpa.create(Chip);
        errdefer s.gpa.destroy(c);
        c.* = .{ .sim = s, .name = m.name, .decoder = .{ .a = s.gpa, .layout = m.layout } };
        try s.chips.append(s.gpa, c);
        return .{ .ctx = c, .vt = &vt };
    }

    const vt: port.Port.VTable = .{ .write = writeFn, .read = readFn, .settle = settleFn, .close = closeFn };

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const c: *Chip = @ptrCast(@alignCast(ctx));
        const gpa = c.sim.gpa;
        for (bytes) |b| {
            const got = c.parser.feed(b) orelse continue;
            var buf: [ch.max_frame]u8 = undefined;
            switch (got) {
                .bad => |f| {
                    try c.decoder.bad();
                    // 0xE4 is "wrong sum" as I remember WCH's table; kvmmcp only shows the number
                    try c.pending.appendSlice(gpa, ch.frame(&buf, f.cmd | ch.reply_error, &.{0xE4}));
                },
                .frame => |f| {
                    try c.decoder.take(f);
                    if (f.cmd == ch.cmd_get_info) {
                        try c.pending.appendSlice(gpa, ch.frame(&buf, f.cmd | ch.reply_ok, &.{ 0x30, 0x01, 0, 0, 0, 0, 0, 0 }));
                    } else try c.pending.appendSlice(gpa, ch.frame(&buf, f.cmd | ch.reply_ok, &.{0x00}));
                },
            }
        }
    }

    fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
        const c: *Chip = @ptrCast(@alignCast(ctx));
        const n = @min(buf.len, c.pending.items.len);
        @memcpy(buf[0..n], c.pending.items[0..n]);
        c.pending.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// Writes what was decoded since the last time into the record.
    fn settleFn(ctx: *anyopaque) void {
        const c: *Chip = @ptrCast(@alignCast(ctx));
        const s = c.sim;
        c.decoder.flush() catch return;
        if (c.decoder.lines.items.len == 0) return;
        defer c.decoder.lines.clearRetainingCapacity();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(s.gpa);
        if (s.name_lines) {
            var it = std.mem.splitScalar(u8, c.decoder.lines.items, '\n');
            while (it.next()) |l| if (l.len > 0) out.print(s.gpa, "[{s}] {s}\n", .{ c.name, l }) catch return;
        } else out.appendSlice(s.gpa, c.decoder.lines.items) catch return;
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
        const s = layouts.strokes(layouts.us, c).?.presses[0];
        try feed(&d, ch.keyboard(&b, s.mods, &.{s.key}));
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

test "a_layout's_keys_are_read_back_as_its_characters_dead_keys_too" {
    var d: Decoder = .{ .a = testing.allocator, .layout = layouts.find("de").? };
    defer d.deinit();
    var b: [ch.max_frame]u8 = undefined;
    // "zü@ê^": z is the US y, @ is AltGr+Q, ê is the dead ^ and e, ^ is the dead ^ and space
    for ([_][2]u8{ .{ 0, 0x1C }, .{ 0, 0x2F }, .{ ch.mod_ralt, 0x14 }, .{ 0, 0x35 }, .{ 0, 0x08 }, .{ 0, 0x35 }, .{ 0, 0x2C } }) |k| {
        try feed(&d, ch.keyboard(&b, k[0], &.{k[1]}));
        try feed(&d, ch.keyboard(&b, 0, &.{}));
    }
    try feed(&d, ch.keyboard(&b, ch.mod_ctrl, &.{0x1C}));
    try feed(&d, ch.keyboard(&b, 0, &.{}));
    try d.flush();
    try testing.expectEqualStrings("typed: z\u{fc}@\u{ea}^\nkey: ctrl+z\n", d.lines.items);
}

test "a_drag_and_a_click_with_modifiers_held_are_read_back" {
    var d: Decoder = .{ .a = testing.allocator };
    defer d.deinit();
    var b: [ch.max_frame]u8 = undefined;
    try feed(&d, ch.keyboard(&b, ch.mod_shift, &.{}));
    try feed(&d, ch.mouseAbs(&b, 0, 10, 20, 0));
    try feed(&d, ch.mouseAbs(&b, ch.button_left, 10, 20, 0));
    try feed(&d, ch.mouseAbs(&b, 0, 10, 20, 0));
    try feed(&d, ch.keyboard(&b, 0, &.{}));
    try feed(&d, ch.mouseAbs(&b, ch.button_left, 10, 20, 0));
    try feed(&d, ch.mouseAbs(&b, ch.button_left, 15, 20, 0));
    try feed(&d, ch.mouseAbs(&b, ch.button_left, 20, 20, 0));
    try feed(&d, ch.mouseAbs(&b, 0, 20, 20, 0));
    // modifiers alone, let go with nothing between, are a chord as before
    try feed(&d, ch.keyboard(&b, ch.mod_ctrl | ch.mod_alt, &.{}));
    try feed(&d, ch.keyboard(&b, 0, &.{}));
    try d.flush();
    try testing.expectEqualStrings(
        \\shift+move to 10,20
        \\shift+click at 10,20
        \\click at 10,20
        \\drag to 15,20
        \\drag to 20,20
        \\release at 20,20
        \\key: ctrl+alt
        \\
    , d.lines.items);
}
