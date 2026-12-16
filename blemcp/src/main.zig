//! blemcp: nearby Bluetooth Low Energy devices as named, allowlisted tools
//! for an AI agent, over MCP on stdio.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const backend = @import("backend.zig");
const server = @import("server.zig");
const builtin = @import("builtin");
const mac = if (builtin.os.tag == .macos) @import("mac.zig") else struct {};
const bluez = if (builtin.os.tag == .linux) @import("bluez.zig") else struct {};
const win = if (builtin.os.tag == .windows) @import("win.zig") else struct {};
/// This system's radio: `start(gpa, ...)`, `stop`, `backend`, `nth`.
const has_radio = builtin.os.tag == .macos or builtin.os.tag == .linux or builtin.os.tag == .windows;

const usage =
    \\usage: blemcp DEVICES.ini [--sim SIM.ini]        serve MCP on stdin and stdout (what an agent starts)
    \\       blemcp check DEVICES.ini [--sim SIM.ini]  read the device file and say what the agent would see
    \\       blemcp discover [SECONDS]                 list every device in range, for writing the file
    \\       blemcp version
    \\
    \\On macOS blemcp uses the Mac's Bluetooth, on Linux BlueZ's, on Windows
    \\Windows' own. Elsewhere there is no radio in it. --sim serves made-up
    \\devices from a file instead (see examples/).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    if (eql(args[1], "version") or eql(args[1], "--version")) {
        try out(io, "blemcp " ++ build_options.version ++ "\n");
        return 0;
    }
    if (eql(args[1], "discover")) {
        if (args.len > 3) return fail(io, usage, 2);
        const secs = if (args.len == 3) std.fmt.parseInt(u32, args[2], 10) catch return fail(io, usage, 2) else 6;
        return discover(a, io, init.gpa, @min(secs, 60), busPath(init.environ_map));
    }
    const check = eql(args[1], "check");
    const rest = args[if (check) 2 else 1..];
    if (rest.len == 0 or rest[0].len == 0 or rest[0][0] == '-') return fail(io, usage, 2);
    const path = rest[0];
    var sim_path: ?[]const u8 = null;
    if (rest.len == 3 and eql(rest[1], "--sim")) sim_path = rest[2] else if (rest.len != 1) return fail(io, usage, 2);

    var d: config.Diag = .{};
    const cfg = config.load(a, io, path, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "blemcp: {s}{s}: {s}\n", .{ path, where, d.what }), 1);
    };
    var sim: ?*backend.Sim = null;
    defer if (sim) |s| s.deinit();
    if (sim_path) |sp| {
        const text = Io.Dir.cwd().readFileAlloc(io, sp, a, .unlimited) catch |e|
            return fail(io, try std.fmt.allocPrint(a, "blemcp: can't read {s}: {s}\n", .{ sp, @errorName(e) }), 1);
        var bad: usize = 0;
        sim = backend.Sim.init(init.gpa, io, text, &bad) catch
            return fail(io, try std.fmt.allocPrint(a, "blemcp: {s} line {d}: not a made-up device (see examples/sim.ini)\n", .{ sp, bad }), 1);
    }
    var radio: ?backend.Backend = if (sim) |s| s.backend() else null;
    var real = if (has_radio) @as(?*Radio, null) else {};
    defer if (has_radio) if (real) |m| m.stop();
    if (radio == null and has_radio) {
        var addresses: std.ArrayList([]const u8) = .empty;
        for (cfg.devices) |dv| try addresses.append(a, dv.address);
        var why: [200]u8 = undefined;
        real = startRadio(init.gpa, io, addresses.items, false, busPath(init.environ_map), &why) catch
            return fail(io, try std.fmt.allocPrint(a, "blemcp: {s}\n", .{std.mem.sliceTo(&why, 0)}), 1);
        radio = real.?.backend();
        // advertisements come every second or so: listen before answering
        if (check) io.sleep(.fromMilliseconds(4000), .awake) catch {};
    }
    if (check) return checkFile(a, io, &cfg, radio, sim != null);
    const r = radio orelse return fail(io, "blemcp: there is no radio in this build for this system yet; serve the made-up devices of a file with --sim SIM.ini\n", 1);
    server.run(init.gpa, io, &cfg, r) catch |e| {
        if (e == error.LogUnopenable) return 1;
        return e;
    };
    return 0;
}

const Radio = switch (builtin.os.tag) {
    .macos => mac.Mac,
    .linux => bluez.Bluez,
    .windows => win.Win,
    else => struct {},
};

fn startRadio(gpa: std.mem.Allocator, io: Io, addresses: []const []const u8, all: bool, bus: []const u8, why: *[200]u8) !*Radio {
    return switch (builtin.os.tag) {
        .macos => mac.Mac.start(gpa, addresses, all, why),
        .linux => bluez.Bluez.start(gpa, io, addresses, all, .{ .bus = bus }, why),
        .windows => win.Win.start(gpa, addresses, all, why),
        else => unreachable,
    };
}

/// Linux: the system bus's socket where `DBUS_SYSTEM_BUS_ADDRESS` names one
/// (`unix:path=/x`, as every D-Bus program reads it); "": the usual one.
fn busPath(env: *const std.process.Environ.Map) []const u8 {
    const text = env.get("DBUS_SYSTEM_BUS_ADDRESS") orelse return "";
    const key = "unix:path=";
    if (!std.mem.startsWith(u8, text, key)) return "";
    const rest = text[key.len..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, ",;") orelse rest.len];
}

fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, radio: ?backend.Backend, made_up: bool) !u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{d} device{s}.{s}\n", .{ cfg.devices.len, if (cfg.devices.len == 1) "" else "s", if (radio == null) " No radio in this build: whether they are in range is not known." else if (made_up) " Made-up devices (--sim)." else " Seen over this machine's Bluetooth." });
    for (cfg.devices) |*d| {
        try o.print(a, "{s} ({s}", .{ d.key, d.address });
        if (d.name.len > 0) try o.print(a, ", should call itself \"{s}\"", .{d.name});
        if (d.guarded) try o.appendSlice(a, ", guarded");
        try o.appendSlice(a, ")");
        if (radio) |r| {
            const seen = r.seen(d.address);
            try o.print(a, ": {s}", .{seen.presence.words()});
            if (d.name.len > 0 and seen.presence != .not_seen and !eql(d.name, seen.name))
                try o.appendSlice(a, if (seen.name.len > 0) ", but it answers with another name and would be refused" else ", but it gives no name and would be refused");
        }
        try o.appendSlice(a, "\n");
        for (d.readings) |*rd| {
            try o.print(a, "  reads {s}", .{rd.name});
            if (radio) |r| if (r.seen(d.address).presence != .not_seen) {
                if (r.read(a, d.address, rd.uuid)) |bytes| {
                    const got = @import("gatt.zig").decode(a, rd.kind, bytes) catch null;
                    try o.print(a, ": {s}", .{if (got) |g| g.text else "bytes it can't decode"});
                } else |_| try o.appendSlice(a, ": could not be read");
            };
            try o.appendSlice(a, "\n");
        }
        for (d.writes) |*w| {
            try o.print(a, "  may write {s}", .{w.name});
            switch (w.kind) {
                .number => |n| try o.print(a, " {d}..{d}", .{ n.min, n.max }),
                .fixed => {},
            }
            if (w.expect_reading.len > 0) try o.print(a, ", then {s} should read {s}", .{ w.expect_reading, w.expect_word });
            try o.appendSlice(a, "\n");
        }
        try o.print(a, "  at most {d} connections an hour", .{d.max_connect_per_hour});
        if (d.writes.len > 0) try o.print(a, ", {d} writes a minute", .{d.writes_per_minute});
        try o.appendSlice(a, "\n");
    }
    if (cfg.log_path.len > 0) try o.print(a, "Log: {s}\n", .{cfg.log_path});
    try out(io, o.items);
    return 0;
}

/// Everything in range, for the owner writing a device file. Not a tool:
/// an agent never sees this list.
fn discover(a: std.mem.Allocator, io: Io, gpa: std.mem.Allocator, secs: u32, bus: []const u8) !u8 {
    if (!has_radio) return fail(io, "blemcp: discover needs a radio, and this build has one on macOS, Linux and Windows only\n", 1);
    var why: [200]u8 = undefined;
    const m = startRadio(gpa, io, &.{}, true, bus, &why) catch
        return fail(io, try std.fmt.allocPrint(a, "blemcp: {s}\n", .{std.mem.sliceTo(&why, 0)}), 1);
    defer m.stop();
    io.sleep(.fromMilliseconds(@as(i64, secs) * 1000), .awake) catch {};
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (m.nth(i)) |hd| : (i += 1) {
        const name = std.mem.sliceTo(&hd.name, 0);
        const shown = if (name.len > 0) @import("gatt.zig").said(a, name) catch "\"?\"" else "(no name)";
        try o.print(a, "{s}  {d: >4} dBm  {s}  {s}\n", .{ std.mem.sliceTo(&hd.id, 0), hd.rssi, backend.presenceOf(hd.rssi, hd.age_s).words(), shown });
    }
    if (i == 0) try o.print(a, "Nothing was heard in {d} s.\n", .{secs}) else try o.print(a, "{d} device{s} heard in {d} s. Put a device's identifier in the file as its address.\n", .{ i, if (i == 1) "" else "s", secs });
    try out(io, o.items);
    return 0;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn out(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("gatt.zig");
    _ = @import("config.zig");
    _ = @import("backend.zig");
    _ = @import("server.zig");
    _ = @import("ini.zig");
    _ = @import("jv.zig");
    _ = @import("dbus.zig");
    if (builtin.os.tag == .macos) _ = @import("mac.zig");
    if (builtin.os.tag == .linux) _ = @import("bluez.zig");
    if (builtin.os.tag == .windows) _ = @import("win.zig");
}
