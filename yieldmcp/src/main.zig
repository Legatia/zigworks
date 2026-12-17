//! yieldmcp: a wallet's money kept in Kamino's lending and Earn products on
//! Solana, moved by rules in code, over MCP on stdio. See
//! docs/superpowers/specs/2026-12-17-yieldmcp-kamino-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const kamino = @import("kamino.zig");
const rpc = @import("wallet").rpc;
const run = @import("run.zig");
const server = @import("server.zig");
const signer = @import("signer.zig");
const jv = @import("wallet").jv;

const usage =
    \\usage: yieldmcp FILE                serve MCP on stdin and stdout (what an agent starts)
    \\       yieldmcp check FILE          read the file, ask keygate for the wallet's address, the RPC
    \\                                    (one getBalance) and Kamino's API, and say what is wrong;
    \\                                    asks for no transaction
    \\       yieldmcp status FILE         the wallet, each position with its APY and value, the last run
    \\       yieldmcp products FILE       the products the rules allow now, ranked, and why others are out
    \\       yieldmcp plan FILE           what a run would do now; moves nothing
    \\       yieldmcp run FILE            plan, and with autonomous = yes make the moves
    \\       yieldmcp accept ID FILE      make the moves of proposal ID
    \\       yieldmcp stop FILE           everything back to the wallet; plan nothing until start
    \\       yieldmcp start FILE          plan again after a stop
    \\       yieldmcp version
    \\
    \\yieldmcp holds no key. keygate holds the wallet's key ([wallet] keygate and
    \\wallet in the file; keygate wallet new NAME makes it) and signs each
    \\transaction after checking it again. yieldmcp moves tokens only between the
    \\wallet and Kamino products for the same token: it has no way to send money
    \\out of the wallet.
    \\Exit codes: 0 done, 1 failed or refused, 2 usage.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    const word = args[1];
    if (eql(word, "version") or eql(word, "--version")) {
        try out(io, "yieldmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    const Cmd = enum { serve, check, status, products, plan, run, accept, stop, start };
    var id: []const u8 = "";
    const cmd: Cmd = blk: {
        if (eql(word, "accept")) {
            if (args.len != 4) return fail(io, usage, 2);
            id = args[2];
            break :blk .accept;
        }
        if (std.meta.stringToEnum(Cmd, word)) |c| {
            if (c == .serve or args.len != 3) return fail(io, usage, 2);
            break :blk c;
        }
        if (args.len == 2 and word.len > 0 and word[0] != '-') break :blk .serve;
        return fail(io, usage, 2);
    };
    const path = args[args.len - 1];
    var d: config.Diag = .{};
    const cfg = config.load(a, io, path, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "yieldmcp: {s}{s}: {s}\n", .{ path, where, d.what }), 1);
    };
    var api = kamino.Client.init(init.gpa, io, cfg.api) catch return fail(io, try std.fmt.allocPrint(a, "yieldmcp: {s}: api isn't an address yieldmcp can reach\n", .{path}), 1);
    defer api.deinit();
    var node = rpc.Client.init(init.gpa, io, cfg.rpc) catch return fail(io, try std.fmt.allocPrint(a, "yieldmcp: {s}: rpc isn't an address yieldmcp can reach\n", .{path}), 1);
    defer node.deinit();
    var keygate: signer.Keygate = .{ .io = io, .program = cfg.keygate, .wallet = cfg.wallet };
    var runner: run.Runner = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .api = &api, .node = &node, .signer = keygate.signer() };
    // A shorter wait for confirmation, for a stand-in on this computer only
    // (the file allows http only to 127.0.0.1, ::1 or localhost): against a
    // real node, a wait shorter than a blockhash's life could let a
    // transaction asked for again land beside the first.
    if (std.mem.startsWith(u8, cfg.rpc, "http://")) if (init.environ_map.get("YIELD_CONFIRM_SECONDS")) |v| {
        const n = std.fmt.parseInt(u32, v, 10) catch 0;
        if (n >= 1 and n <= 300) {
            runner.confirm_s = n;
            runner.poll_ms = 200;
        }
    };

    if (cmd == .serve) {
        try server.serve(init.gpa, io, &runner);
        return 0;
    }
    if (cmd == .check) {
        const lines = run.check(&runner, a) catch return fail(io, try std.fmt.allocPrint(a, "yieldmcp: {s}\n", .{runner.why}), 1);
        var bad: usize = 0;
        for (lines) |l| {
            if (!l.ok) bad += 1;
            try out(io, try std.fmt.allocPrint(a, "{s} {s}\n", .{ if (l.ok) "ok:" else "PROBLEM:", l.text }));
        }
        if (bad > 0) {
            try out(io, try std.fmt.allocPrint(a, "{d} problem{s}.\n", .{ bad, if (bad == 1) "" else "s" }));
            return 1;
        }
        try out(io, "All read. No transaction was asked for.\n");
        return 0;
    }
    var s: server.Server = .{ .gpa = init.gpa, .io = io, .runner = &runner };
    const name = switch (cmd) {
        .status => "yield_status",
        .products => "yield_products",
        .plan => "yield_plan",
        .run => "yield_run",
        .accept => "yield_accept",
        .stop => "yield_stop",
        .start => "yield_start",
        .serve, .check => unreachable,
    };
    const call_args: ?jv.Value = if (cmd == .accept) blk: {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(a, "id", .{ .string = id });
        break :blk .{ .object = obj };
    } else null;
    const res = try s.call(a, name, call_args);
    try out(io, res.text);
    try out(io, "\n");
    return if (res.is_error) 1 else 0;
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
    _ = @import("ini.zig");
    _ = @import("config.zig");
    _ = @import("kamino.zig");
    _ = @import("alloc.zig");
    _ = @import("record.zig");
    _ = @import("run.zig");
    _ = @import("signer.zig");
    _ = @import("server.zig");
    _ = @import("sim.zig");
}
