//! xmcp: X read for an AI agent, over MCP on stdio, and drafts of replies
//! kept for a person to post. It reads with an app-only token, which can't
//! post; what it writes is its own drafts file and its count of reads.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const x = @import("x.zig");
const server = @import("server.zig");
const state = @import("state.zig");

const usage =
    \\usage: xmcp X.ini                    serve MCP on stdin and stdout (what an agent starts)
    \\       xmcp check X.ini              read the x file, look the account up once, and say what was read
    \\       xmcp mentions X.ini [--all]   the account's new mentions (--all: the recent ones again)
    \\       xmcp drafts X.ini [--all]     the drafted replies, each with its link to post it by hand
    \\       xmcp version
    \\
    \\The token comes from the environment, never from the file: X_BEARER_TOKEN,
    \\the app's bearer token from the X developer portal. It can read public
    \\posts and can't post. X bills reading by the post and by the profile: [x]
    \\daily_posts caps the two together.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    const word = args[1];
    if (eql(word, "version") or eql(word, "--version")) {
        try out(io, "xmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    const Cmd = enum { serve, check, mentions, drafts };
    var all = false;
    const cmd: Cmd = blk: {
        if (eql(word, "check")) break :blk if (args.len == 3) .check else return fail(io, usage, 2);
        if (eql(word, "mentions") or eql(word, "drafts")) {
            if (args.len == 4 and eql(args[3], "--all")) all = true else if (args.len != 3) return fail(io, usage, 2);
            break :blk if (eql(word, "mentions")) .mentions else .drafts;
        }
        if (args.len == 2 and word.len > 0 and word[0] != '-') break :blk .serve;
        return fail(io, usage, 2);
    };
    const path = if (cmd == .serve) word else args[2];
    var d: config.Diag = .{};
    const cfg = config.load(a, io, path, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "xmcp: {s}{s}: {s}\n", .{ path, where, d.what }), 1);
    };
    const token = init.environ_map.get("X_BEARER_TOKEN") orelse "";
    // (the drafts need no token: they are this computer's)
    if (cmd != .drafts) if (config.tokenProblem(token)) |why| return fail(io, try std.fmt.allocPrint(a, "xmcp: {s}\n", .{why}), 1);
    var client = x.Client.init(init.gpa, io, cfg.url, token) catch return fail(io, try std.fmt.allocPrint(a, "xmcp: {s}: url isn't an address xmcp can reach\n", .{path}), 1);
    defer client.deinit();
    if (cmd == .serve) {
        try server.run(init.gpa, io, &cfg, &client);
        return 0;
    }
    var s: server.Server = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .client = &client, .captured = null };
    var buf: std.ArrayList(u8) = .empty;
    s.captured = &buf;
    const line = switch (cmd) {
        .check => try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"x_user\",\"arguments\":{{\"username\":\"{s}\"}}}}}}", .{if (cfg.account.len > 0) cfg.account else "XDevelopers"}),
        .mentions => try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"x_mentions\",\"arguments\":{{\"new_only\":{}}}}}}}", .{!all}),
        .drafts => try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"x_drafts\",\"arguments\":{{\"all\":{}}}}}}}", .{all}),
        .serve => unreachable,
    };
    try s.handleLine(line);
    defer buf.deinit(init.gpa);
    const jv = @import("jv.zig");
    const v = jv.parse(a, buf.items) orelse return fail(io, "xmcp: no answer\n", 1);
    const text = jv.str(jv.at(v, &.{ "result", "content", "0", "text" })) orelse "";
    const is_error = jv.boolean(jv.at(v, &.{ "result", "isError" })) orelse false;
    if (is_error) return fail(io, try std.fmt.allocPrint(a, "xmcp: {s}\n", .{text}), 1);
    if (cmd == .check) try out(io, try std.fmt.allocPrint(a, "{s}: account @{s}, {d} posts a read, at most {d} reads a day (posts, and profiles looked up), drafts in {s}.\n", .{ path, cfg.account, cfg.max_results, cfg.daily_posts, cfg.drafts_path }));
    try out(io, text);
    try out(io, "\n");
    return 0;
}

fn eql(x_: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x_, y);
}

fn out(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("config.zig");
    _ = @import("drafts.zig");
    _ = @import("state.zig");
    _ = @import("x.zig");
    _ = @import("server.zig");
    _ = @import("jv.zig");
    _ = @import("ini.zig");
    _ = @import("http.zig");
}
