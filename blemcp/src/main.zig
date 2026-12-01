//! blemcp: nearby Bluetooth Low Energy devices as named, allowlisted tools
//! for an AI agent, over MCP on stdio.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const backend = @import("backend.zig");
const server = @import("server.zig");

const usage =
    \\usage: blemcp DEVICES.ini --sim SIM.ini          serve MCP on stdin and stdout (what an agent starts)
    \\       blemcp check DEVICES.ini [--sim SIM.ini]  read the device file and say what the agent would see
    \\       blemcp version
    \\
    \\This build has no radio in it yet: it reads and writes only the made-up
    \\devices of a --sim file (see examples/).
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
    if (check) return checkFile(a, io, &cfg, if (sim) |s| s.backend() else null);
    const radio = if (sim) |s| s.backend() else return fail(io, "blemcp: this build has no radio in it yet; serve the made-up devices of a file with --sim SIM.ini\n", 1);
    server.run(init.gpa, io, &cfg, radio) catch |e| {
        if (e == error.LogUnopenable) return 1;
        return e;
    };
    return 0;
}

fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, radio: ?backend.Backend) !u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{d} device{s}.{s}\n", .{ cfg.devices.len, if (cfg.devices.len == 1) "" else "s", if (radio == null) " No radio in this build: whether they are in range is not known." else " Made-up devices (--sim)." });
    for (cfg.devices) |*d| {
        try o.print(a, "{s} ({s}", .{ d.key, d.address });
        if (d.name.len > 0) try o.print(a, ", should call itself \"{s}\"", .{d.name});
        if (d.guarded) try o.appendSlice(a, ", guarded");
        try o.appendSlice(a, ")");
        if (radio) |r| {
            const seen = r.seen(d.address);
            try o.print(a, ": {s}", .{seen.presence.words()});
            if (d.name.len > 0 and seen.name.len > 0 and !eql(d.name, seen.name)) try o.appendSlice(a, ", but it answers with another name and would be refused");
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
}
