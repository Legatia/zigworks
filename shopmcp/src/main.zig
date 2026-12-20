//! shopmcp: plans a purchase for a purpose, over MCP on stdio: a
//! project's parts, whether they work together, and whole baskets of
//! offers compared as delivered. It reaches no network and buys nothing.
//! See docs/superpowers/specs/2026-12-19-shopmcp-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const server = @import("server.zig");
const tools = @import("tools.zig");
const project = @import("project.zig");
const jv = @import("jv.zig");
const stdio = @import("stdio.zig");

const usage =
    \\usage: shopmcp [--state DIR] [serve]          MCP on stdio (the default)
    \\       shopmcp [--state DIR] call TOOL JSON   one tool call; prints the answer text; exit 1 when it is an error
    \\       shopmcp tools                          the tools/list answer
    \\       shopmcp version
    \\
    \\Projects are kept in DIR/projects/NAME.json and guides in DIR/guides/NAME.json;
    \\DIR is --state, else
    \\SHOPMCP_STATE, else the folder shopmcp runs in. SHOPMCP_TODAY=YYYY-MM-DD
    \\fixes today's date (for need_by), for tests.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var state: []const u8 = init.environ_map.get("SHOPMCP_STATE") orelse "";
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        if (eql(w, "--state")) {
            if (i + 1 >= args.len) return fail(io, usage, 2);
            i += 1;
            state = args[i];
        } else try rest.append(a, w);
    }
    const words = rest.items;
    const cmd: []const u8 = if (words.len > 0) words[0] else "serve";
    if (eql(cmd, "version") or eql(cmd, "--version")) {
        if (words.len > 1) return fail(io, usage, 2);
        try out(io, "shopmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    if (eql(cmd, "help") or eql(cmd, "--help") or eql(cmd, "-h")) {
        try out(io, usage);
        return 0;
    }
    if (eql(cmd, "tools")) {
        if (words.len > 1) return fail(io, usage, 2);
        try out(io, tools.list_json ++ "\n");
        return 0;
    }
    const today_text = init.environ_map.get("SHOPMCP_TODAY") orelse "";
    const today: i64 = if (today_text.len > 0)
        project.dayNumber(today_text) orelse return fail(io, try std.fmt.allocPrint(a, "shopmcp: SHOPMCP_TODAY is {s}: a date, YYYY-MM-DD\n", .{today_text}), 1)
    else
        @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s * 86400));
    const env: tools.Env = .{ .io = io, .state = if (state.len > 0) state else ".", .today = today, .now = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)), .clock_today = today_text.len == 0, .clock_now = true };
    if (eql(cmd, "serve")) {
        if (words.len > 1) return fail(io, usage, 2);
        try server.run(init.gpa, env);
        return 0;
    }
    if (eql(cmd, "call")) {
        if (words.len != 3) return fail(io, usage, 2);
        const v = jv.parse(a, words[2]) orelse return fail(io, try std.fmt.allocPrint(a, "shopmcp: call {s}: {s} isn't JSON\n", .{ words[1], words[2] }), 2);
        const r = try tools.call(&env, a, words[1], v);
        try out(io, r.text);
        try out(io, "\n");
        return if (r.is_error) 1 else 0;
    }
    return fail(io, usage, 2);
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn out(io: Io, s: []const u8) !void {
    try stdio.stdout().writeStreamingAll(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("jv.zig");
    _ = @import("money.zig");
    _ = @import("project.zig");
    _ = @import("fit.zig");
    _ = @import("compare.zig");
    _ = @import("guide.zig");
    _ = @import("tools.zig");
    _ = @import("server.zig");
    _ = @import("stdio.zig");
}
