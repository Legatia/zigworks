//! spendmcp: purchase requests, the owner's soft rules, the record, cookie
//! hand-over files, and checkouts through keygate, over MCP on stdio. See
//! docs/superpowers/specs/2026-12-18-spendmcp-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const server = @import("server.zig");
const jv = @import("jv.zig");

const usage =
    \\usage: spendmcp [--state DIR] [--rules FILE] serve       serve MCP on stdin and stdout (what an agent starts)
    \\       spendmcp [--state DIR] list [SINCE]                 the requests and their status; SINCE: YYYY-MM-DD (UTC)
    \\       spendmcp [--state DIR] status ID [--json]           one request's status
    \\       spendmcp [--rules FILE] checkout-status             whether keygate's checkout window is open:
    \\                                                           open (exit 0), none (exit 1), else exit 3
    \\       spendmcp version
    \\
    \\The state folder holds record.jsonl and handover/; it is --state, else
    \\SPENDMCP_STATE, else the folder spendmcp runs in. The rules file is
    \\--rules, else SPENDMCP_RULES, else spend.ini in the state folder.
    \\spendmcp holds no card: keygate does, and opens the checkout window.
    \\Exit codes: 0 done, 1 failed or not found, 2 usage; checkout-status
    \\as above (3: keygate could not tell).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var state: ?[]const u8 = init.environ_map.get("SPENDMCP_STATE");
    var rules_path: ?[]const u8 = init.environ_map.get("SPENDMCP_RULES");
    var rest: std.ArrayList([]const u8) = .empty;
    var json = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        if (eql(w, "--state") or eql(w, "--rules")) {
            if (i + 1 >= args.len) return fail(io, usage, 2);
            i += 1;
            if (eql(w, "--state")) state = args[i] else rules_path = args[i];
        } else if (eql(w, "--json")) {
            json = true;
        } else if (w.len > 0 and w[0] == '-' and !eql(w, "--version")) {
            return fail(io, usage, 2);
        } else try rest.append(a, w);
    }
    const words = rest.items;
    if (words.len == 0) return fail(io, usage, 2);
    const cmd = words[0];
    if (eql(cmd, "version") or eql(cmd, "--version")) {
        try out(io, "spendmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    const dir = if (state) |s| (if (s.len > 0) s else ".") else ".";
    var s: server.Server = .{
        .gpa = init.gpa,
        .io = io,
        .state = dir,
        .rules_path = rules_path orelse try std.fs.path.join(a, &.{ dir, "spend.ini" }),
    };
    defer s.deinit();

    if (eql(cmd, "serve")) {
        if (words.len != 1 or json) return fail(io, usage, 2);
        server.serve(&s) catch |e| switch (e) {
            error.AnotherServer => return fail(io, try std.fmt.allocPrint(a, "spendmcp: another spendmcp serves {s} (it holds serve.lock); one server per state folder\n", .{dir}), 1),
            else => return e,
        };
        return 0;
    }
    if (eql(cmd, "checkout-status")) {
        if (words.len != 1 or json) return fail(io, usage, 2);
        const st = try server.checkoutStatus(&s, a);
        switch (st.window) {
            .open => try out(io, "open\n"),
            .none => {
                try out(io, "none\n");
                return 1;
            },
            .unknown => return fail(io, try std.fmt.allocPrint(a, "spendmcp: {s}\n", .{st.why}), 3),
        }
        return 0;
    }
    if (eql(cmd, "status")) {
        if (words.len != 2) return fail(io, usage, 2);
        if (json) return show(io, a, try server.statusJson(&s, a, words[1]));
        const res = try s.call(a, "spend_status", try idArgs(a, words[1]));
        if (res.is_error) return show(io, a, res);
        const v = jv.parse(a, res.text) orelse return show(io, a, res);
        try out(io, try statusLine(a, v));
        return 0;
    }
    if (eql(cmd, "list")) {
        if (words.len > 2 or json) return fail(io, usage, 2);
        var obj: std.json.ObjectMap = .empty;
        if (words.len == 2) try obj.put(a, "since", .{ .string = words[1] });
        const res = try s.call(a, "spend_list", .{ .object = obj });
        if (res.is_error) return show(io, a, res);
        const v = jv.parse(a, res.text) orelse return show(io, a, res);
        const rows = jv.arr(jv.get(v, "requests")) orelse &.{};
        if (rows.len == 0) try out(io, "No requests.\n");
        for (rows) |r| try out(io, try std.fmt.allocPrint(a, "{s}  {s}  {s}", .{ try plain(a, str(r, "at")), try plain(a, str(r, "id")), try statusLine(a, r) }));
        return 0;
    }
    return fail(io, usage, 2);
}

fn idArgs(a: std.mem.Allocator, id: []const u8) !jv.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "id", .{ .string = id });
    return .{ .object = obj };
}

fn str(v: jv.Value, k: []const u8) []const u8 {
    return jv.str(jv.get(v, k)) orelse "";
}

/// "paid: 42.50 EUR to Shop (shop.example)", each part `plain`.
fn statusLine(a: std.mem.Allocator, v: jv.Value) ![]const u8 {
    const why = try plain(a, str(v, "why"));
    return std.fmt.allocPrint(a, "{s}: {s} {s} to {s} ({s}){s}{s}\n", .{ try plain(a, str(v, "status")), try plain(a, str(v, "amount")), try plain(a, str(v, "currency")), try plain(a, str(v, "payee")), try plain(a, str(v, "domain")), if (why.len > 0) ": " else "", why });
}

/// Text the model chose (a payee, a reason) as a terminal shows it safely:
/// control characters (C0, DEL, and C1 as UTF-8) become spaces, so none
/// can move the cursor, clear the screen or set a title.
fn plain(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const outb = try a.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c < 0x20 or c == 0x7f) {
            outb[n] = ' ';
        } else if (c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            outb[n] = ' ';
            i += 1;
        } else outb[n] = c;
        n += 1;
    }
    return outb[0..n];
}

fn show(io: Io, a: std.mem.Allocator, res: server.Result) !u8 {
    if (res.is_error) return fail(io, try std.fmt.allocPrint(a, "spendmcp: {s}\n", .{res.text}), 1);
    try out(io, res.text);
    try out(io, "\n");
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

test "the cli says model-chosen text without control characters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "status", .{ .string = "refused" });
    try obj.put(a, "amount", .{ .string = "42.00" });
    try obj.put(a, "currency", .{ .string = "EUR" });
    try obj.put(a, "payee", .{ .string = "Shop\x1b]0;title\x07\x1b[2J\r\nfake line\u{9b}31m" });
    try obj.put(a, "domain", .{ .string = "shop.example" });
    try obj.put(a, "why", .{ .string = "no\x08\x7f" });
    const l = try statusLine(a, .{ .object = obj });
    // one line, its newline the only control character
    try std.testing.expect(l[l.len - 1] == '\n');
    for (l[0 .. l.len - 1]) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
    try std.testing.expect(std.mem.indexOf(u8, l, "\u{9b}") == null);
    try std.testing.expect(std.mem.indexOf(u8, l, "Shop") != null and std.mem.indexOf(u8, l, "fake line") != null);
}

test {
    _ = @import("jv.zig");
    _ = @import("ini.zig");
    _ = @import("rules.zig");
    _ = @import("record.zig");
    _ = @import("keygate.zig");
    _ = @import("server.zig");
}
