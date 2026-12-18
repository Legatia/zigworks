//! spendmcp and keygate beside harness (docs/mcp-and-connectors.md,
//! Purchases): where spendmcp keeps a request's hand-over file and what
//! the request's domain is, for the web tool's `hand_over`; and whether
//! keygate's checkout window is open, for the gate. harness holds no card
//! and reads none; a cookie's value goes only into the hand-over file.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const jv = @import("jv.zig");
const mcp = @import("mcp.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// The most a hand-over file may hold: what spendmcp reads of one.
pub const max_handover = 1 << 20;

/// spendmcp as harness starts it, for `spendmcp status ID --json`.
pub const Place = struct {
    /// Its state folder, where `handover/` is: `--state DIR` of its
    /// command, else SPENDMCP_STATE of its section's `env =`, else the
    /// folder harness starts it in (state/mcp/NAME).
    dir: []const u8,
    /// Where it is run: its server's own folder.
    cwd: []const u8,
    /// Its command up to `serve`: the program, and `--state DIR`.
    argv: []const []const u8,
    /// Its environment, as its server gets it (PATH, HOME, `env =`).
    env: []const util.Var = &.{},
};

/// Whether mcp.ini's section `sc` starts spendmcp: its program's file
/// name is spendmcp.
pub fn isSpendmcp(a: Allocator, sc: mcp.ServerConfig) bool {
    if (sc.command.len == 0) return false;
    const argv = mcp.splitCommand(a, sc.command) catch return false;
    if (argv.len == 0) return false;
    var base = std.fs.path.basename(argv[0]);
    if (std.ascii.endsWithIgnoreCase(base, ".exe")) base = base[0 .. base.len - 4];
    return std.ascii.eqlIgnoreCase(base, "spendmcp");
}

/// spendmcp's place for section `sc`, its server started in `cwd` with
/// `base` (PATH, HOME, the system's own) and its `env =` lines.
pub fn placeOf(a: Allocator, sc: mcp.ServerConfig, cwd: []const u8, base: []const util.Var) !Place {
    const all = try mcp.splitCommand(a, sc.command);
    if (all.len == 0) return error.BadCommand;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, all[0]);
    var dir: []const u8 = "";
    var i: usize = 1;
    while (i < all.len) : (i += 1) {
        if (std.mem.eql(u8, all[i], "serve")) break;
        if (std.mem.eql(u8, all[i], "--state") and i + 1 < all.len) {
            dir = all[i + 1];
            try argv.appendSlice(a, all[i .. i + 2]);
            i += 1;
        } else if (std.mem.eql(u8, all[i], "--rules")) i += 1;
    }
    var env: std.ArrayList(util.Var) = .empty;
    try env.appendSlice(a, base);
    for (sc.env) |v| {
        try env.append(a, .{ .name = v.name, .value = v.value });
        if (dir.len == 0 and std.mem.eql(u8, v.name, "SPENDMCP_STATE")) dir = v.value;
    }
    // as spendmcp reads it: --state first, then SPENDMCP_STATE
    if (dir.len == 0) dir = cwd;
    if (!std.fs.path.isAbsolute(dir)) dir = try std.fs.path.join(a, &.{ cwd, dir });
    return .{ .dir = dir, .cwd = cwd, .argv = argv.items, .env = env.items };
}

/// spend_request's ids: r and 8 hex digits.
pub fn validId(id: []const u8) bool {
    if (id.len != 9 or id[0] != 'r') return false;
    for (id[1..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// A domain as spendmcp writes one: lowercase letters, digits, `.` and
/// `-`, at most 253 bytes, not starting or ending with a dot.
fn validDomain(d: []const u8) bool {
    if (d.len == 0 or d.len > 253 or d[0] == '.' or d[d.len - 1] == '.') return false;
    for (d) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.' or c == '-')) return false;
    return true;
}

pub const Domain = union(enum) {
    ok: []const u8,
    /// Why there is none, to say.
    why: []const u8,
};

/// Request `id`'s domain, as `spendmcp status ID --json` gives it.
pub fn requestDomain(a: Allocator, io: Io, p: Place, id: []const u8) !Domain {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, p.argv);
    try argv.appendSlice(a, &.{ "status", id, "--json" });
    var vars = std.process.Environ.Map.init(a);
    for (p.env) |v| try vars.put(v.name, v.value);
    const r = std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = p.cwd },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 12),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |e| return .{ .why = try std.fmt.allocPrint(a, "spendmcp could not be run ({s})", .{@errorName(e)}) };
    switch (r.term) {
        .exited => |code| if (code == 1) return .{ .why = try std.fmt.allocPrint(a, "spendmcp has no request {s}", .{id}) } else if (code != 0) return .{ .why = try std.fmt.allocPrint(a, "spendmcp status ended with {d}", .{code}) },
        else => return .{ .why = "spendmcp status did not end normally" },
    }
    const d = jv.str(jv.get(jv.parse(a, r.stdout), "domain")) orelse return .{ .why = "spendmcp's answer has no domain" };
    if (!validDomain(d)) return .{ .why = "spendmcp's answer has no domain harness can use" };
    return .{ .ok = d };
}

/// Whether `host` is `domain` or a subdomain of it (keygate's
/// hostMatches).
pub fn hostMatches(host: []const u8, domain: []const u8) bool {
    if (domain.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len) return false;
    return host[host.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
}

/// Whether a cookie of domain `cookie_domain` (`.shop.example` for one a
/// site's subdomains get too) is for `domain`: on it or under it, as
/// keygate sets them.
pub fn keepCookie(cookie_domain: []const u8, domain: []const u8) bool {
    const d = if (cookie_domain.len > 0 and cookie_domain[0] == '.') cookie_domain[1..] else cookie_domain;
    return d.len > 0 and hostMatches(d, domain);
}

/// The cookies of `all` (Network.getAllCookies's result) that are for
/// `domain`, as `{"cookies":[...]}` in `gpa`: the caller wipes and frees
/// `json` (`wipe`).
pub const Kept = struct {
    json: []u8,
    n: usize,

    pub fn wipe(k: *Kept, gpa: Allocator) void {
        std.crypto.secureZero(u8, k.json);
        gpa.free(k.json);
        k.json = &.{};
    }
};

pub fn cookiesFor(gpa: Allocator, all: jv.Value, domain: []const u8) !Kept {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer {
        std.crypto.secureZero(u8, out.writer.buffer);
        out.deinit();
    }
    const w = &out.writer;
    var n: usize = 0;
    try w.writeAll("{\"cookies\":[");
    for (jv.arr(jv.get(all, "cookies")) orelse &.{}) |c| {
        if (c != .object) continue;
        const cd = jv.str(jv.get(c, "domain")) orelse continue;
        if (!keepCookie(cd, domain)) continue;
        if (n > 0) try w.writeByte(',');
        try w.print("{f}", .{std.json.fmt(c, .{})});
        n += 1;
    }
    try w.writeAll("]}");
    // the buffer may be larger than what was written: wipe it all
    const written = w.end;
    const buf = w.buffer;
    const json = try gpa.alloc(u8, written);
    @memcpy(json, buf[0..written]);
    std.crypto.secureZero(u8, buf);
    out.deinit();
    return .{ .json = json, .n = n };
}

/// Writes `json` as spendmcp's hand-over file for request `id`:
/// `DIR/handover/ID.json`, readable by the owner only (0600), whole or not
/// at all (a file of its own, then renamed). Never through a link: a
/// `handover` that is one is refused, and the file's own name is
/// replaced, not followed.
pub fn writeHandover(io: Io, a: Allocator, dir: []const u8, id: []const u8, json: []const u8) !void {
    if (!validId(id)) return error.BadId;
    if (json.len > max_handover) return error.TooLarge;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    var state = try cwd.openDir(io, dir, .{});
    defer state.close(io);
    state.createDir(io, "handover", if (is_windows) .default_dir else .fromMode(0o700)) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    var h = state.openDir(io, "handover", .{ .follow_symlinks = false }) catch |e| return switch (e) {
        error.SymLinkLoop, error.NotDir => error.HandoverNotAFolder,
        else => e,
    };
    defer h.close(io);
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp_name = try std.fmt.allocPrint(a, ".{s}.json.{x}", .{ id, rnd });
    const final = try std.fmt.allocPrint(a, "{s}.json", .{id});
    {
        var f = try h.createFile(io, tmp_name, .{ .exclusive = true, .permissions = if (is_windows) .default_file else .fromMode(0o600) });
        defer f.close(io);
        f.writeStreamingAll(io, json) catch |e| {
            h.deleteFile(io, tmp_name) catch {};
            return e;
        };
    }
    h.rename(tmp_name, h, final, io) catch |e| {
        h.deleteFile(io, tmp_name) catch {};
        return e;
    };
}

/// Why writing failed, to say.
pub fn writeWhy(e: anyerror) []const u8 {
    return switch (e) {
        error.TooLarge => "the cookies are more than spendmcp takes (1 MB)",
        error.HandoverNotAFolder => "spendmcp's handover is not a folder (a link?)",
        error.AccessDenied, error.PermissionDenied => "spendmcp's folder can't be written",
        else => @errorName(e),
    };
}

/// keygate for `checkout status`: beside harness, else on `path_var`
/// (harness installs no keygate of its own).
pub fn findKeygate(io: Io, a: Allocator, exe_dir: []const u8, path_var: []const u8) ?[]const u8 {
    return util.findProgram(io, a, "keygate", "", exe_dir, path_var);
}

/// Whether keygate says its checkout window is open (`keygate checkout
/// status`: `open PID`, exit 0). A keygate that can't be run, or says
/// anything else, is taken as no window.
pub fn checkoutOpen(io: Io, a: Allocator, program: []const u8, env: []const util.Var) bool {
    var vars = std.process.Environ.Map.init(a);
    for (env) |v| vars.put(v.name, v.value) catch return false;
    const r = std.process.run(a, io, .{
        .argv = &.{ program, "checkout", "status" },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 10),
        .stderr_limit = .limited(1 << 10),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch return false;
    return switch (r.term) {
        .exited => |code| code == 0 and std.mem.startsWith(u8, r.stdout, "open "),
        else => false,
    };
}

// ---- tests ----

const t = std.testing;

/// harness-fake under `name` in `dir`: keygate's or spendmcp's stand-in
/// (fake_main.zig, `spend`).
pub fn testProgram(a: Allocator, io: Io, dir: []const u8, name: []const u8) ![]const u8 {
    const exe = if (is_windows) ".exe" else "";
    const p = try std.fmt.allocPrint(a, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, exe });
    try Io.Dir.cwd().copyFile(@import("build_options").fake_path, Io.Dir.cwd(), p, io, .{});
    return p;
}

/// The variables a stand-in needs (on Windows, the system's own).
pub fn testVars(a: Allocator) ![]const util.Var {
    var m = try t.environ.createMap(a);
    return util.pickVars(a, &m, util.system_var_names);
}

test "ids_domains_and_cookies_are_matched_as_spendmcp_and_keygate_do" {
    try t.expect(validId("r0a1b2c3d"));
    for ([_][]const u8{ "", "r0a1b2c3", "r0a1b2c3dd", "R0a1b2c3d", "r0A1b2c3d", "r../../x0", "x0a1b2c3d" }) |bad| try t.expect(!validId(bad));
    try t.expect(keepCookie("shop.example", "shop.example"));
    try t.expect(keepCookie(".shop.example", "shop.example"));
    try t.expect(keepCookie("www.shop.example", "shop.example"));
    try t.expect(keepCookie("WWW.Shop.Example", "shop.example"));
    try t.expect(!keepCookie(".example", "shop.example"));
    try t.expect(!keepCookie("evilshop.example", "shop.example"));
    try t.expect(!keepCookie("shop.example.evil.test", "shop.example"));
    try t.expect(!keepCookie(".", "shop.example"));
    try t.expect(!keepCookie("", "shop.example"));
    try t.expect(validDomain("shop.example") and validDomain("127.0.0.1"));
    for ([_][]const u8{ "", ".shop.example", "shop.example.", "Shop.example", "shop example", "a/b" }) |bad| try t.expect(!validDomain(bad));
}

test "only_the_requests_cookies_go_into_the_hand_over" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = jv.parse(a,
        \\{"cookies":[{"name":"cart","value":"c-1","domain":"shop.example","path":"/","secure":true},
        \\{"name":"sid","value":"s-2","domain":".shop.example","path":"/","httpOnly":true},
        \\{"name":"t","value":"x-3","domain":"tracker.test","path":"/"},"odd"]}
    ).?;
    var k = try cookiesFor(t.allocator, all, "shop.example");
    defer k.wipe(t.allocator);
    try t.expectEqual(2, k.n);
    const back = jv.parse(a, k.json).?;
    const list = jv.arr(jv.get(back, "cookies")).?;
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("c-1", jv.str(jv.get(list[0], "value")).?);
    try t.expectEqual(true, jv.boolean(jv.get(list[1], "httpOnly")).?);
    try t.expect(std.mem.indexOf(u8, k.json, "x-3") == null);
    var none = try cookiesFor(t.allocator, all, "other.example");
    defer none.wipe(t.allocator);
    try t.expectEqual(0, none.n);
    try t.expectEqualStrings("{\"cookies\":[]}", none.json);
}

test "a_hand_over_file_is_written_whole_for_the_owner_only_and_never_through_a_link" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ root, "mcp", "spendmcp" });
    // the folder made, the file written; a second time replaces it
    try writeHandover(t.io, a, dir, "r0a1b2c3d", "{\"cookies\":[]}");
    try writeHandover(t.io, a, dir, "r0a1b2c3d", "[{\"name\":\"a\"}]");
    try t.expectEqualStrings("[{\"name\":\"a\"}]", try tmp.dir.readFileAlloc(t.io, "mcp/spendmcp/handover/r0a1b2c3d.json", a, .limited(1 << 10)));
    // nothing else left in the folder
    var h = try tmp.dir.openDir(t.io, "mcp/spendmcp/handover", .{ .iterate = true });
    defer h.close(t.io);
    var it = h.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |_| n += 1;
    try t.expectEqual(1, n);
    if (!is_windows) {
        const st = try tmp.dir.statFile(t.io, "mcp/spendmcp/handover/r0a1b2c3d.json", .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
        const hs = try tmp.dir.statFile(t.io, "mcp/spendmcp/handover", .{});
        try t.expectEqual(@as(u32, 0o700), @as(u32, @intCast(hs.permissions.toMode() & 0o777)));
        // a link where the file goes: replaced, and what it pointed at untouched
        try tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere", .data = "mine" });
        try tmp.dir.symLink(t.io, try std.fs.path.join(a, &.{ root, "elsewhere" }), "mcp/spendmcp/handover/r00000001.json", .{});
        try writeHandover(t.io, a, dir, "r00000001", "[]");
        try t.expectEqualStrings("mine", try tmp.dir.readFileAlloc(t.io, "elsewhere", a, .limited(64)));
        try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(t.io, "mcp/spendmcp/handover/r00000001.json", a, .limited(64)));
        // a handover folder that is a link: refused, nothing written there
        try tmp.dir.createDirPath(t.io, "other/elsewhere-dir");
        try tmp.dir.createDirPath(t.io, "other/state");
        try tmp.dir.symLink(t.io, try std.fs.path.join(a, &.{ root, "other", "elsewhere-dir" }), "other/state/handover", .{});
        try t.expectError(error.HandoverNotAFolder, writeHandover(t.io, a, try std.fs.path.join(a, &.{ root, "other", "state" }), "r0a1b2c3d", "[]"));
        try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "other/elsewhere-dir/r0a1b2c3d.json", .{}));
    }
    // not an id, or too much
    try t.expectError(error.BadId, writeHandover(t.io, a, dir, "../x", "[]"));
    const big = try a.alloc(u8, max_handover + 1);
    @memset(big, ' ');
    try t.expectError(error.TooLarge, writeHandover(t.io, a, dir, "r0a1b2c3d", big));
}

test "spendmcp_is_asked_for_a_requests_domain_where_harness_starts_it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prog = try testProgram(a, t.io, root, "spendmcp");
    try tmp.dir.createDirPath(t.io, "mcp/spendmcp/status");
    const cwd = try std.fs.path.join(a, &.{ root, "mcp", "spendmcp" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mcp/spendmcp/status/r0a1b2c3d.json", .data = "{\"id\":\"r0a1b2c3d\",\"status\":\"waiting\",\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\"}\n" });
    const cmd = try std.fmt.allocPrint(a, "\"{s}\" --rules spend.ini serve", .{prog});
    const sc: mcp.ServerConfig = .{ .name = "spendmcp", .command = cmd, .secrets = &.{}, .money = &.{} };
    try t.expect(isSpendmcp(a, sc));
    try t.expect(!isSpendmcp(a, .{ .name = "x", .command = "deskmcp", .secrets = &.{}, .money = &.{} }));
    const p = try placeOf(a, sc, cwd, try testVars(a));
    try t.expectEqualStrings(cwd, p.dir);
    try t.expectEqual(1, p.argv.len);
    switch (try requestDomain(a, t.io, p, "r0a1b2c3d")) {
        .ok => |d| try t.expectEqualStrings("shop.example", d),
        .why => |w| {
            std.debug.print("{s}\n", .{w});
            return error.TestUnexpectedResult;
        },
    }
    try t.expectEqualStrings("status\nr0a1b2c3d\n--json\n", try tmp.dir.readFileAlloc(t.io, "mcp/spendmcp/spendmcp-args", a, .limited(256)));
    try t.expectEqualStrings("spendmcp has no request r00000009", (try requestDomain(a, t.io, p, "r00000009")).why);
    // --state in its command: that folder (relative to its own), and passed on
    try tmp.dir.createDirPath(t.io, "mcp/spendmcp/kept/status");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mcp/spendmcp/kept/status/r0a1b2c3d.json", .data = "{\"domain\":\"Not A Domain\"}" });
    const sp = try placeOf(a, .{ .name = "spendmcp", .command = try std.fmt.allocPrint(a, "\"{s}\" --state kept serve", .{prog}), .secrets = &.{}, .money = &.{} }, cwd, try testVars(a));
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, "kept" }), sp.dir);
    try t.expectEqualStrings("spendmcp's answer has no domain harness can use", (try requestDomain(a, t.io, sp, "r0a1b2c3d")).why);
    // SPENDMCP_STATE of its section
    const ep = try placeOf(a, .{ .name = "spendmcp", .command = "spendmcp serve", .secrets = &.{}, .money = &.{}, .env = &.{.{ .name = "SPENDMCP_STATE", .value = "/elsewhere/spend" }} }, cwd, &.{});
    try t.expectEqualStrings("/elsewhere/spend", ep.dir);
    // a program that isn't there
    const gone = Place{ .dir = cwd, .cwd = cwd, .argv = &.{try std.fs.path.join(a, &.{ root, "nothing" })} };
    try t.expect(std.mem.startsWith(u8, (try requestDomain(a, t.io, gone, "r0a1b2c3d")).why, "spendmcp could not be run"));
}

test "keygate_is_asked_whether_its_checkout_window_is_open" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prog = try testProgram(a, t.io, root, "keygate");
    const vars = try testVars(a);
    try t.expect(!checkoutOpen(t.io, a, prog, vars));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "checkout-open", .data = "4242" });
    try t.expect(checkoutOpen(t.io, a, prog, vars));
    // no keygate: no window
    try t.expect(!checkoutOpen(t.io, a, try std.fs.path.join(a, &.{ root, "nothing" }), vars));
    // found beside harness
    try t.expectEqualStrings(prog, findKeygate(t.io, a, root, "").?);
    try t.expect(findKeygate(t.io, a, "", "") == null);
}
