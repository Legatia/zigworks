//! kvmmcp: the screen, keyboard and mouse of machines the owner lists, as a
//! few tools for an AI agent, over MCP on stdio. The screen comes from a
//! command the owner names; keys and clicks go out through a CH9329 chip on
//! a serial port. Nothing is installed on the machine that is operated.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const image = @import("image.zig");
const layouts = @import("layouts.zig");
const port = @import("port.zig");
const serial = @import("serial.zig");
const sim_mod = @import("sim.zig");
const screen = @import("screen.zig");
const server = @import("server.zig");

const usage =
    \\usage: kvmmcp MACHINES.ini               serve MCP on stdin and stdout (what an agent starts)
    \\       kvmmcp check MACHINES.ini         read the file, run each screen command once, ask each chip what it is
    \\       kvmmcp layout [NAME]              the keyboard layouts, or every character one types
    \\       kvmmcp test-frame [WIDTHxHEIGHT] [--count FILE]
    \\                                         write a test picture (PNG) to standard output; with
    \\                                         --count, a square in it moves each time (a screen
    \\                                         that changes), FILE holding the count
    \\       kvmmcp version
    \\       kvmmcp --help
    \\
    \\  --sim RECORD   no serial port is opened: kvmmcp plays the chip itself and
    \\                 appends what a target would have received to RECORD
    \\
    \\This version has never been run with a real chip, capture card or machine.
    \\Serial ports: a device's path on Linux and macOS (/dev/ttyUSB0), a
    \\port's name on Windows (COM3).
    \\Text is typed in the keyboard layout a machine's file names (layout =,
    \\us by default). The layouts are xkeyboard-config's, as Linux has them.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    if (eql(args[1], "--help") or eql(args[1], "-h") or eql(args[1], "help")) {
        try out(io, usage);
        return 0;
    }
    if (eql(args[1], "version") or eql(args[1], "--version")) {
        try out(io, "kvmmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    if (eql(args[1], "test-frame")) {
        var size_arg: []const u8 = "1024x600";
        var count_file: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (eql(args[i], "--count") and i + 1 < args.len and count_file == null) {
                i += 1;
                count_file = args[i];
            } else if (i == 2) size_arg = args[i] else return fail(io, usage, 2);
        }
        const size = image.parseSize(size_arg) orelse
            return fail(io, "kvmmcp: a size is WIDTHxHEIGHT, each from 1 to 4096, such as 1024x600\n", 2);
        var mark: ?image.Rect = null;
        if (count_file) |f| {
            const n = countUp(io, a, f) catch |e| return fail(io, try std.fmt.allocPrint(a, "kvmmcp: {s}: {s}\n", .{ f, @errorName(e) }), 1);
            const side = @max(1, @min(size[0], size[1]) / 4);
            const across = @max(1, size[0] / side);
            mark = .{ .x = @intCast((n % across) * side), .y = @intCast(((n / across) % @max(1, size[1] / side)) * side), .w = side, .h = side };
        }
        try out(io, try image.testPngWith(a, size[0], size[1], mark));
        return 0;
    }
    if (eql(args[1], "layout") or eql(args[1], "layouts")) {
        if (args.len == 2) {
            try out(io, "Keyboard layouts (layout = in a machine's section): " ++ layouts.names ++ ".\nbs is ba, gb is uk. kvmmcp layout NAME lists the characters one types.\n");
            return 0;
        }
        if (args.len != 3) return fail(io, usage, 2);
        const l = layouts.find(args[2]) orelse return fail(io, "kvmmcp: no layout called that; there are: " ++ layouts.names ++ "\n", 2);
        try out(io, try layoutSheet(a, l));
        return 0;
    }
    var check = false;
    var record: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--sim")) {
            i += 1;
            if (i == args.len or record != null) return fail(io, usage, 2);
            record = args[i];
        } else if (i == 1 and eql(args[i], "check")) {
            check = true;
        } else if (args[i].len == 0 or args[i][0] == '-' or path != null) {
            return fail(io, usage, 2);
        } else path = args[i];
    }
    const file = path orelse return fail(io, usage, 2);

    var d: config.Diag = .{};
    const cfg = config.load(a, io, file, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "kvmmcp: {s}{s}: {s}\n", .{ file, where, d.what }), 1);
    };
    var real: serial.Serial = .{ .gpa = init.gpa, .io = io };
    var sim = sim_mod.Sim.init(init.gpa, io, record orelse "", cfg.machines.len > 1);
    defer sim.deinit();
    const opener = if (record != null) sim.opener() else real.opener();
    var command: screen.Command = .{ .io = io };
    if (check) return checkFile(a, io, &cfg, opener, command.grabber(), record != null);
    try server.run(init.gpa, io, &cfg, opener, command.grabber());
    return 0;
}

/// The owner's own screen: ports and commands are theirs to see here.
fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, opener: port.Opener, grabber: screen.Grabber, simulated: bool) !u8 {
    var o: std.ArrayList(u8) = .empty;
    var bad = false;
    try o.print(a, "{d} machine{s}. ", .{ cfg.machines.len, if (cfg.machines.len == 1) "" else "s" });
    if (!cfg.anyAct()) {
        try o.appendSlice(a, "None may be typed or clicked on.\n");
    } else if (cfg.ask) {
        try o.appendSlice(a, "The typing and clicking tools are marked so that a person is asked before every call.\n");
    } else try o.appendSlice(a, "ask = no: the typing and clicking tools are not marked for asking a person.\n");
    if (cfg.log_path.len > 0) try o.print(a, "Log: {s} (typed text is never written, only its length)\n", .{cfg.log_path}) else try o.appendSlice(a, "No log.\n");
    if (cfg.frames_dir.len > 0) try o.print(a, "Frames kept in: {s} (what a screen shows is kept too)\n", .{cfg.frames_dir});
    for (cfg.machines) |*m| {
        try o.print(a, "{s}: {s}\n", .{ m.name, if (m.act) "look, type and click" else "look only" });
        if (m.act) try o.print(a, "  keyboard layout {s} (xkb {s}); an act names a frame at most {d} s old, of which at most {s} may have changed; the frame after is taken {d} ms after the act\n", .{ m.layout.name, m.layout.xkb, m.frame_max_age_s, try frameTenths(a, m.frame_change_max), m.after_ms });
        try o.appendSlice(a, "  screen:");
        for (m.screen) |w| try o.print(a, " [{s}]", .{w});
        switch (try grabber.grab(a, m)) {
            .shot => |s| try o.print(a, "\n    one frame, {d} x {d} pixels, {s}, {d} bytes\n", .{ s.size.width, s.size.height, s.size.kind.mime(), s.bytes.len }),
            .problem => |why| {
                bad = true;
                try o.print(a, "\n    no frame: {s} (limit {d} s)\n", .{ why, m.screen_timeout_s });
            },
        }
        if (m.act) {
            try o.print(a, "  at most {d} characters in one kvm_type, {d} actions a minute\n", .{ m.max_type, m.actions_per_minute });
            if (m.allow.len == 0) try o.appendSlice(a, "  no guarded chord is allowed\n");
            for (m.allow) |*c| {
                var buf: [96]u8 = undefined;
                try o.print(a, "  allowed although guarded: {s}\n", .{c.write(&buf, m.layout)});
            }
        }
        if (m.port.len == 0) continue;
        if (simulated) try o.appendSlice(a, "  port: the stand-in of --sim, not ") else try o.appendSlice(a, "  port: ");
        try o.print(a, "{s} at {d} baud\n", .{ m.port, m.baud });
        if (!m.act) try o.appendSlice(a, "    not used: this machine may only be looked at\n");
        if (!m.act) continue;
        const p = opener.open(m) catch |e| {
            bad = true;
            if (e == error.SerialNotBuilt) try o.appendSlice(a, "    serial ports are not built for this system in this version; only --sim works here\n") else try o.print(a, "    could not be opened ({s})\n", .{@errorName(e)});
            continue;
        };
        defer p.close();
        var link: port.Link = .{ .port = p };
        if (link.info()) |info| {
            // the bytes are shown as they came: the layout of this reply is from excerpts, not from the document itself
            try o.print(a, "    the chip answers: version 0x{x:0>2}, USB state 0x{x:0>2} ({s}), lock lights 0x{x:0>2}\n", .{ info.version, info.usb_raw, if (info.usb) "the target has recognised it" else "the target has NOT recognised it: nothing would be sent", info.lights });
            if (!info.usb) bad = true;
        } else |e| {
            bad = true;
            switch (e) {
                error.NoReply => try o.print(a, "    the chip did not answer within {d} ms\n", .{port.reply_wait_ms}),
                error.ChipRefused => try o.print(a, "    the chip answered with status 0x{x:0>2}\n", .{link.status}),
                error.PortFailed => try o.appendSlice(a, "    the port failed\n"),
            }
        }
    }
    try out(io, o.items);
    return if (bad) 1 else 0;
}

fn frameTenths(a: std.mem.Allocator, t: u32) ![]const u8 {
    return @import("frame.zig").tenths(a, t);
}

/// Reads the number in the file (none: 0), writes the next one, gives the
/// one read.
fn countUp(io: Io, a: std.mem.Allocator, path: []const u8) !u32 {
    const was = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64)) catch |e| switch (e) {
        error.FileNotFound => "0",
        else => return e,
    };
    const n = std.fmt.parseInt(u32, std.mem.trim(u8, was, " \r\n"), 10) catch 0;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{d}\n", .{n +% 1}) });
    return n;
}

/// Every character a layout types, for the owner to have typed into an
/// editor on the target and compared: by the keys it takes.
fn layoutSheet(a: std.mem.Allocator, l: *const layouts.Layout) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s}: xkeyboard-config's {s}, {d} characters, besides Enter and Tab.\n", .{ l.name, l.xkb, l.entries.len });
    const groups = [_]struct { []const u8, u8, bool }{
        .{ "no modifier", 0, false },
        .{ "Shift", layouts.shift, false },
        .{ "AltGr", layouts.altgr, false },
        .{ "Shift+AltGr", layouts.shift | layouts.altgr, false },
        .{ "after a dead key", 0, true },
    };
    for (groups) |g| {
        var line: std.ArrayList(u8) = .empty;
        for (l.entries) |e| {
            const dead = e.dead != 0;
            if (dead != g[2] or (!dead and e.mods != g[1])) continue;
            if (e.cp == ' ') continue;
            try line.print(a, "{u}", .{e.cp});
        }
        if (line.items.len == 0) continue;
        try o.print(a, "{s}:\n  {s}\n", .{ g[0], line.items });
    }
    try o.appendSlice(a, "Type these into an editor on the target (kvm_type, a line at a time) and compare: a character that came out different is one the target's layout puts elsewhere.\n");
    return o.items;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn out(io: Io, s: []const u8) !void {
    try @import("stdio.zig").writeOut(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("ch9329.zig");
    _ = @import("keys.zig");
    _ = @import("image.zig");
    _ = @import("config.zig");
    _ = @import("port.zig");
    _ = @import("sim.zig");
    _ = @import("serial.zig");
    _ = @import("screen.zig");
    _ = @import("server.zig");
    _ = @import("ini.zig");
    _ = @import("jv.zig");
    _ = @import("when.zig");
    _ = @import("layouts.zig");
    _ = @import("frame.zig");
    _ = @import("stdio.zig");
}
