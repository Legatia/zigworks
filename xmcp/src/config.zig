//! The x file: which account is watched, and what xmcp may read. An INI file:
//!
//!   [x]
//!   account = fernhillco                ; the account whose mentions and posts are read (no @)
//!   url = https://api.x.com         ; the stand-in: http://127.0.0.1:PORT
//!   max_results = 20                ; posts one read asks for, 5 to 100
//!   daily_posts = 300               ; the most reads in a day (UTC), all tools together: posts, and profiles looked up; 0: no limit
//!   drafts = x.drafts.jsonl         ; xmcp's own list of drafted replies (the default: beside this file)
//!   state = x.state.json            ; what was read today, and the newest mention seen (the default: beside this file)
//!
//! The token is never in the file: X_BEARER_TOKEN in the environment, an
//! app-only bearer token that can read and cannot post.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");

pub const Config = struct {
    url: []const u8 = "https://api.x.com",
    account: []const u8 = "",
    max_results: u8 = 20,
    daily_posts: u32 = 300,
    drafts_path: []const u8 = "",
    state_path: []const u8 = "",
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

fn bad(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// A username as X writes them: 1 to 15 letters, digits or `_`; a leading
/// `@` is taken off.
pub fn username(v: []const u8) ?[]const u8 {
    const u = if (std.mem.startsWith(u8, v, "@")) v[1..] else v;
    if (u.len == 0 or u.len > 15) return null;
    for (u) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    return u;
}

/// `http://127.0.0.1` or `http://localhost`, then a port, a path or
/// nothing: `http://127.0.0.1.example.com` is another computer.
fn thisComputer(url: []const u8) bool {
    for ([_][]const u8{ "http://127.0.0.1", "http://localhost" }) |host| {
        if (!std.mem.startsWith(u8, url, host)) continue;
        if (url.len == host.len or url[host.len] == ':' or url[host.len] == '/') return true;
    }
    return false;
}

pub fn parse(a: Allocator, text: []const u8, diag: *Diag) !Config {
    var bad_line: usize = 0;
    const entries = ini.parse(a, text, &bad_line) catch return bad(diag, bad_line, "not a [section] or a key = value line");
    var c: Config = .{};
    for (entries) |e| {
        if (!eql(e.section, "x")) return bad(diag, e.line, try std.fmt.allocPrint(a, "no section [{s}]: the file has [x]", .{e.section}));
        if (eql(e.key, "account")) {
            c.account = username(e.value) orelse return bad(diag, e.line, "account is a username: 1 to 15 letters, digits or _");
        } else if (eql(e.key, "url")) {
            if (!std.mem.startsWith(u8, e.value, "https://") and !thisComputer(e.value))
                return bad(diag, e.line, "url is https://..., or http:// on this computer only (the stand-in): a token isn't sent in the clear");
            c.url = e.value;
        } else if (eql(e.key, "max_results")) {
            const n = std.fmt.parseInt(u8, e.value, 10) catch 0;
            if (n < 5 or n > 100) return bad(diag, e.line, "max_results is 5 to 100");
            c.max_results = n;
        } else if (eql(e.key, "daily_posts")) {
            c.daily_posts = std.fmt.parseInt(u32, e.value, 10) catch return bad(diag, e.line, "daily_posts takes a whole number (0: no limit)");
        } else if (eql(e.key, "drafts")) {
            if (e.value.len == 0) return bad(diag, e.line, "drafts is a file's name");
            c.drafts_path = e.value;
        } else if (eql(e.key, "state")) {
            if (e.value.len == 0) return bad(diag, e.line, "state is a file's name");
            c.state_path = e.value;
        } else return bad(diag, e.line, try std.fmt.allocPrint(a, "[x] has no setting {s}", .{e.key}));
    }
    return c;
}

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, text, diag);
    const dir = std.fs.path.dirname(path) orelse ".";
    const stem = std.fs.path.stem(path);
    c.drafts_path = try beside(a, dir, c.drafts_path, stem, "drafts.jsonl");
    c.state_path = try beside(a, dir, c.state_path, stem, "state.json");
    return c;
}

fn beside(a: Allocator, dir: []const u8, given: []const u8, stem: []const u8, ext: []const u8) ![]const u8 {
    if (given.len == 0) return std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.{s}", .{ stem, ext }) });
    if (std.fs.path.isAbsolute(given)) return given;
    return std.fs.path.join(a, &.{ dir, given });
}

/// Why `token` can't be used, or null.
pub fn tokenProblem(token: []const u8) ?[]const u8 {
    if (token.len == 0) return "X_BEARER_TOKEN isn't set: the app's bearer token, from the X developer portal (README, The token)";
    if (token.len < 40) return "X_BEARER_TOKEN is too short to be an app's bearer token";
    for (token) |c| if (c <= ' ' or c >= 0x7f) return "X_BEARER_TOKEN has a space or a character a token doesn't have";
    return null;
}

const t = std.testing;

test "the_x_file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const c = try parse(a, "[x]\naccount = @fernhillco\nmax_results = 50\ndaily_posts = 0\n", &d);
    try t.expectEqualStrings("fernhillco", c.account);
    try t.expectEqual(@as(u8, 50), c.max_results);
    try t.expectEqual(@as(u32, 0), c.daily_posts);
    try t.expectEqualStrings("https://api.x.com", c.url);
    try t.expectError(error.BadConfig, parse(a, "[x]\naccount = not a name\n", &d));
    try t.expectError(error.BadConfig, parse(a, "[x]\nurl = http://example.com\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "in the clear") != null);
    try t.expectError(error.BadConfig, parse(a, "[x]\nmax_results = 500\n", &d));
    try t.expectError(error.BadConfig, parse(a, "[x]\ntoken = abc\n", &d));
    try t.expectEqual(@as(usize, 2), d.line);
    try t.expectError(error.BadConfig, parse(a, "[other]\nx = 1\n", &d));
    try t.expect(tokenProblem("") != null);
    try t.expect(tokenProblem("AAAA") != null);
    try t.expect(tokenProblem("made-up-token-0123456789-0123456789-0123456789") == null);
}

test "a_token_goes_in_the_clear_to_this_computer_only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    for ([_][]const u8{ "https://api.x.com", "http://127.0.0.1:8080", "http://127.0.0.1", "http://localhost:9000/x", "http://localhost/" }) |u|
        _ = try parse(a, try std.fmt.allocPrint(a, "[x]\nurl = {s}\n", .{u}), &d);
    for ([_][]const u8{ "http://127.0.0.1.example.com", "http://localhost.example.com:8080", "http://127.0.0.10", "http://localhostx", "http://api.x.com", "http://127.0.0.1@example.com" }) |u|
        try std.testing.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[x]\nurl = {s}\n", .{u}), &d));
}
