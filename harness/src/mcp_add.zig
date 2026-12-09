//! `harness mcp add` and `harness mcp import`: an mcp.ini section for a
//! server given on the command line (like `claude mcp add`), or for each
//! server of a JSON file in the common form (Claude Desktop's config,
//! .mcp.json, Cursor's): `{"mcpServers": {NAME: {command, args, env, url,
//! type, headers}}}`. No secret value is ever written into mcp.ini: a
//! `${VAR}` or a value that looks like a secret becomes a `secret =` (or
//! `token =`) naming a stored secret, with the `harness secret add` the
//! owner runs to store it.
const std = @import("std");
const mcp = @import("mcp.zig");
const jv = @import("jv.zig");
const hermes = @import("hermes.zig");
const hermes_import = @import("hermes_import.zig");
const scrub = @import("scrub.zig");

pub const Pair = struct { name: []const u8, value: []const u8 };

/// One server as a file or the command line gives it.
pub const Server = struct {
    /// As given (a file's key may not be a name mcp.ini takes).
    name: []const u8,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const Pair = &.{},
    url: []const u8 = "",
    /// "stdio", "http", "streamable-http", "sse"; "": not said.
    kind: []const u8 = "",
    headers: []const Pair = &.{},
};

/// A secret the owner stores: its name, and where its value is.
pub const Need = struct { name: []const u8, why: []const u8 };

/// A server's section for mcp.ini, or why it has none.
pub const Planned = struct {
    name: []const u8,
    section: []const u8 = "",
    needs: []const Need = &.{},
    /// What the owner should know (a header left out, the transport).
    notes: []const []const u8 = &.{},
    /// Not written: why.
    skipped: ?[]const u8 = null,
};

/// A name mcp.ini takes for `raw`: lower case, a-z, 0-9, `-` and `_`
/// (others become `-`), no `__`, at most 32; null when nothing is left.
pub fn localName(a: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |ch| {
        const l = std.ascii.toLower(ch);
        const ok = std.ascii.isLower(l) or std.ascii.isDigit(l) or l == '-' or l == '_';
        const c: u8 = if (ok) l else '-';
        // no "__" (the model's server__tool) and no runs of "-"
        if (out.items.len > 0 and (c == '-' or c == '_') and (out.items[out.items.len - 1] == '-' or out.items[out.items.len - 1] == '_')) continue;
        try out.append(a, c);
    }
    var s = std.mem.trim(u8, out.items, "-_");
    if (s.len > 32) s = std.mem.trimEnd(u8, s[0..32], "-_");
    if (s.len == 0 or !mcp.validName(s)) return null;
    return s;
}

/// Whether `name` is kept for a server harness sets up itself: `mail`
/// (/setup mail), whose `mail_send` gets the values `hide` keeps from
/// hosted models put back. Import and `mcp add` don't take it.
pub fn keptName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "mail");
}

test "mail_is_kept_for_setup_mail" {
    try std.testing.expect(keptName("mail"));
    try std.testing.expect(keptName("Mail"));
    try std.testing.expect(!keptName("mail-2"));
    try std.testing.expect(!keptName("gmail"));
}

/// Whether a value given for a program's variable is a secret: a `${VAR}`,
/// a password in an address, a value like a key, or one harness stores.
pub fn valueIsSecret(value: []const u8, stored: []const scrub.Secret) bool {
    if (hermes.envRefIn(value) != null or hermes.urlPassword(value) != null or hermes.valueLooksSecret(value)) return true;
    for (stored) |s| if (s.value.len > 0 and std.mem.eql(u8, s.value, value)) return true;
    return false;
}

/// What in a server's url is a secret, said without its value: a password
/// (`user:password@`), a `${VAR}`, a value harness stores, a query value
/// whose name or value says key, or a part of its path that looks like
/// one; null when there is none.
pub fn urlSecret(a: std.mem.Allocator, url: []const u8, stored: []const scrub.Secret) !?[]const u8 {
    if (hermes.urlPassword(url) != null) return "a password";
    if (hermes.envRefIn(url) != null) return "a ${...} reference";
    for (stored) |sec| if (sec.value.len >= 8 and std.mem.indexOf(u8, url, sec.value) != null) return try std.fmt.allocPrint(a, "the value of harness's secret {s}", .{sec.name});
    for (try hermes.queryPairs(a, url)) |q| if (hermes.secretName(q.name) or hermes.valueLooksSecret(q.value)) return try std.fmt.allocPrint(a, "its {s} value", .{q.name});
    const host_at = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    // a key as the user name, with no password (`https://ghp_…@host/`)
    const auth = url[host_at .. std.mem.indexOfAnyPos(u8, url, host_at, "/?# \t") orelse url.len];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |sign| {
        const user = auth[0 .. std.mem.indexOfScalar(u8, auth[0..sign], ':') orelse sign];
        if (hermes.valueLooksSecret(user)) return "a key as its user name";
    }
    // the path: after the host, before the query
    const path_at = std.mem.indexOfScalarPos(u8, url, host_at, '/') orelse return null;
    const path_end = std.mem.indexOfAnyPos(u8, url, path_at, "?#") orelse url.len;
    var it = std.mem.splitScalar(u8, url[path_at..path_end], '/');
    while (it.next()) |part| if (hermes.valueLooksSecret(part)) return "a part of its path";
    return null;
}

/// The servers of a JSON file: `mcpServers` (Claude Desktop, .mcp.json,
/// Cursor) or `servers` (VS Code), each an object.
pub fn readJson(a: std.mem.Allocator, text: []const u8) ![]Server {
    const root = jv.parse(a, text) orelse return error.NotJson;
    const list = jv.get(root, "mcpServers") orelse jv.get(root, "servers") orelse return error.NoServers;
    if (list != .object) return error.NoServers;
    var out: std.ArrayList(Server) = .empty;
    var it = list.object.iterator();
    while (it.next()) |kv| {
        const v = kv.value_ptr.*;
        if (v != .object) continue;
        var s: Server = .{ .name = kv.key_ptr.* };
        s.command = jv.str(jv.get(v, "command")) orelse "";
        s.url = jv.str(jv.get(v, "url")) orelse jv.str(jv.get(v, "serverUrl")) orelse "";
        s.kind = jv.str(jv.get(v, "type")) orelse jv.str(jv.get(v, "transport")) orelse "";
        var args: std.ArrayList([]const u8) = .empty;
        for (jv.arr(jv.get(v, "args")) orelse &.{}) |x| if (x == .string) try args.append(a, x.string);
        s.args = args.items;
        s.env = try pairs(a, jv.get(v, "env"));
        s.headers = try pairs(a, jv.get(v, "headers"));
        try out.append(a, s);
    }
    return out.items;
}

fn pairs(a: std.mem.Allocator, v: ?jv.Value) ![]const Pair {
    const o = v orelse return &.{};
    if (o != .object) return &.{};
    var out: std.ArrayList(Pair) = .empty;
    var it = o.object.iterator();
    while (it.next()) |kv| {
        const value: []const u8 = switch (kv.value_ptr.*) {
            .string => |x| x,
            .integer => |x| try std.fmt.allocPrint(a, "{d}", .{x}),
            .bool => |x| if (x) "true" else "false",
            else => continue,
        };
        try out.append(a, .{ .name = kv.key_ptr.*, .value = value });
    }
    return out.items;
}

/// The section for `s` under the name `name`, with the comment `from`
/// above it. A variable or a header holding a secret becomes a stored
/// secret's name (`needs` says which to store and where its value is,
/// `file` naming the place); `stored`: harness's stored secrets.
pub fn plan(a: std.mem.Allocator, s: Server, name: []const u8, from: []const u8, file: []const u8, stored: []const scrub.Secret) !Planned {
    var sec: std.ArrayList(u8) = .empty;
    var needs: std.ArrayList(Need) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try sec.print(a, "; {s}\n[{s}]\n", .{ from, name });
    if (s.url.len > 0 and s.command.len > 0) return .{ .name = name, .skipped = "it has both a command and a url" };
    if (s.url.len > 0) {
        if (!hermes_import.fitsOneLine(s.url)) return .{ .name = name, .skipped = "its url can't be written in mcp.ini" };
        // mcp.ini's url is written as it is: it can't name a stored secret
        if (try urlSecret(a, s.url, stored)) |what| return .{ .name = name, .skipped = try std.fmt.allocPrint(a, "its url holds a secret ({s}), and mcp.ini can't name a stored secret in a url, so it isn't written. A server that also takes a bearer token: harness connect {s} --url with the url without it and --sign-in token", .{ what, name }) };
        try sec.print(a, "url = {s}\n", .{s.url});
        if (std.ascii.eqlIgnoreCase(s.kind, "sse")) try notes.append(a, "it says sse: harness speaks MCP's Streamable HTTP, which a server of the old SSE kind may not answer");
        for (s.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                const v = std.mem.trim(u8, h.value, " ");
                if (!std.ascii.startsWithIgnoreCase(v, "bearer ")) {
                    try notes.append(a, "its Authorization header is not a bearer token: left out");
                    continue;
                }
                const tok = std.mem.trim(u8, v["bearer ".len..], " ");
                const sname = if (hermes.envRef(tok)) |ref| hermes_import.secretName(a, ref) else hermes_import.secretName(a, try std.fmt.allocPrint(a, "{s}-token", .{name}));
                try sec.print(a, "token = {s}\n", .{sname});
                try needs.append(a, .{ .name = sname, .why = if (hermes.envRef(tok)) |ref| try std.fmt.allocPrint(a, "the value of {s} (its bearer token)", .{ref}) else try std.fmt.allocPrint(a, "the bearer token in {s}'s Authorization header in {s}", .{ s.name, file }) });
            } else if (hermes.looksSecret(h.name, h.value)) {
                try notes.append(a, try std.fmt.allocPrint(a, "its header {s} holds a secret, and mcp.ini has no secret header: left out (it may not answer without it)", .{h.name}));
            } else if (!hermes_import.fitsOneLine(h.value)) {
                try notes.append(a, try std.fmt.allocPrint(a, "its header {s} can't be written in mcp.ini: left out", .{h.name}));
            } else try sec.print(a, "header = {s}: {s}\n", .{ h.name, h.value });
        }
        if (s.env.len > 0) try notes.append(a, "its env is for a program: a server at a url takes none, left out");
    } else if (s.command.len > 0) {
        for (s.args) |arg| if (valueIsSecret(arg, stored)) return .{ .name = name, .skipped = "an argument holds a secret; harness gives a program secrets only as variables (add it with harness mcp add and --secret)" };
        const cmd = (try hermes_import.quoteArgs(a, s.command, s.args)) orelse return .{ .name = name, .skipped = "an argument can't be written in mcp.ini (a \", ; or # in it, or a new line)" };
        try sec.print(a, "command = {s}\n", .{cmd});
        var secrets: std.ArrayList(u8) = .empty;
        var plain: std.ArrayList(u8) = .empty;
        for (s.env) |e| {
            if (!validEnv(e.name)) return .{ .name = name, .skipped = try std.fmt.allocPrint(a, "its variable {s} isn't a name mcp.ini takes", .{e.name}) };
            if (hermes.looksSecret(e.name, e.value) or valueIsSecret(e.value, stored)) {
                const ref = hermes.envRef(e.value);
                const sname = hermes_import.secretName(a, if (ref) |r| r else try std.fmt.allocPrint(a, "{s}-{s}", .{ name, e.name }));
                try secrets.print(a, "{s}{s}:{s}", .{ if (secrets.items.len > 0) ", " else "", e.name, sname });
                try needs.append(a, .{ .name = sname, .why = if (ref) |r| try std.fmt.allocPrint(a, "the value of {s}, for {s}", .{ r, e.name }) else try std.fmt.allocPrint(a, "the value of {s} in {s}", .{ e.name, file }) });
                if (ref == null and hermes.envRefIn(e.value) != null) try notes.append(a, try std.fmt.allocPrint(a, "{s} is built from a variable: store its whole value", .{e.name}));
            } else if (!hermes_import.fitsOneLine(e.value)) {
                return .{ .name = name, .skipped = try std.fmt.allocPrint(a, "the value of {s} can't be written in mcp.ini", .{e.name}) };
            } else try plain.print(a, "env = {s}={s}\n", .{ e.name, e.value });
        }
        if (secrets.items.len > 0) try sec.print(a, "secret = {s}\n", .{secrets.items});
        try sec.appendSlice(a, plain.items);
    } else return .{ .name = name, .skipped = "it has neither a command nor a url" };
    // read as harness reads mcp.ini, or not written
    _ = mcp.parseConfig(a, sec.items) catch |e| return .{ .name = name, .skipped = mcp.configReason(e) orelse "it doesn't read as mcp.ini" };
    return .{ .name = name, .section = sec.items, .needs = needs.items, .notes = notes.items };
}

fn validEnv(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

const t = std.testing;

test "names_from_a_file_become_names_mcp_ini_takes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("github", (try localName(a, "GitHub")).?);
    try t.expectEqualStrings("my-server", (try localName(a, "My Server!")).?);
    try t.expectEqualStrings("a_b", (try localName(a, "a__b")).?);
    try t.expectEqualStrings("brave-search", (try localName(a, "@brave/search")).?);
    try t.expect((try localName(a, "!!")) == null);
    try t.expectEqual(32, (try localName(a, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")).?.len);
}

test "a_file_of_servers_becomes_sections_without_a_secret_in_them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"mcpServers": {
        \\  "filesystem": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/home/me/My Notes"]},
        \\  "github": {"command": "docker", "args": ["run", "-i", "ghcr.io/github/github-mcp-server"], "env": {"GITHUB_PERSONAL_ACCESS_TOKEN": "${GITHUB_TOKEN}", "LOG_LEVEL": "info", "API_URL": "ghp_abcdefghijklmnopqrstuvwxyz0123"}},
        \\  "linear": {"type": "http", "url": "https://mcp.linear.app/mcp", "headers": {"Authorization": "Bearer ${LINEAR_KEY}", "X-Team": "core", "X-Api-Key": "abc"}},
        \\  "both": {"command": "x", "url": "https://x.example/mcp"},
        \\  "keyed": {"command": "tool", "args": ["--key", "sk-abcdefghijklmnopqrstuvwxyz"]}
        \\}}
    ;
    const servers = try readJson(a, json);
    try t.expectEqual(5, servers.len);
    const fs = try plan(a, servers[0], "filesystem", "from x.json", "x.json", &.{});
    try t.expectEqualStrings("; from x.json\n[filesystem]\ncommand = npx -y @modelcontextprotocol/server-filesystem \"/home/me/My Notes\"\n", fs.section);
    const gh = try plan(a, servers[1], "github", "from x.json", "x.json", &.{});
    try t.expectEqualStrings("; from x.json\n[github]\ncommand = docker run -i ghcr.io/github/github-mcp-server\nsecret = GITHUB_PERSONAL_ACCESS_TOKEN:github_token, API_URL:github-api_url\nenv = LOG_LEVEL=info\n", gh.section);
    try t.expectEqual(2, gh.needs.len);
    try t.expectEqualStrings("github_token", gh.needs[0].name);
    try t.expectEqualStrings("the value of GITHUB_TOKEN, for GITHUB_PERSONAL_ACCESS_TOKEN", gh.needs[0].why);
    try t.expectEqualStrings("the value of API_URL in x.json", gh.needs[1].why);
    try t.expect(std.mem.indexOf(u8, gh.section, "ghp_") == null);
    const lin = try plan(a, servers[2], "linear", "from x.json", "x.json", &.{});
    try t.expectEqualStrings("; from x.json\n[linear]\nurl = https://mcp.linear.app/mcp\ntoken = linear_key\nheader = X-Team: core\n", lin.section);
    try t.expectEqual(1, lin.notes.len);
    try t.expect(std.mem.indexOf(u8, lin.notes[0], "X-Api-Key holds a secret") != null);
    try t.expectEqualStrings("it has both a command and a url", (try plan(a, servers[3], "both", "f", "x.json", &.{})).skipped.?);
    try t.expect(std.mem.startsWith(u8, (try plan(a, servers[4], "keyed", "f", "x.json", &.{})).skipped.?, "an argument holds a secret"));
    // a value harness stores is a secret whatever it looks like
    const stored = [_]scrub.Secret{.{ .name = "notes", .value = "plain-word" }};
    try t.expect(valueIsSecret("plain-word", &stored));
    try t.expect(!valueIsSecret("plain-word", &.{}));
    try t.expectError(error.NoServers, readJson(a, "{\"other\":{}}"));
    try t.expectError(error.NotJson, readJson(a, "not json"));
}

test "a_url_holding_a_secret_is_not_written" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"mcpServers": {
        \\  "exa": {"url": "https://mcp.exa.ai/mcp?exaApiKey=1b4e28ba-2fa1-11d2"},
        \\  "tok": {"url": "https://h.example/mcp?team=core&token=abc12"},
        \\  "pw": {"url": "https://me:hunter2pass@h.example/mcp"},
        \\  "ref": {"url": "https://h.example/mcp?k=${MY_KEY}"},
        \\  "kept": {"url": "https://h.example/mcp?id=plain-word-9"},
        \\  "path": {"url": "https://mcp.zapier.example/api/mcp/s/ZjQ4NmE1YTAtMWQ2Ny00YzM1LWI0/mcp"},
        \\  "plain": {"url": "https://h.example/mcp?team=core&region=eu"}
        \\}}
    ;
    const servers = try readJson(a, json);
    try t.expectEqual(7, servers.len);
    const stored = [_]scrub.Secret{.{ .name = "zap", .value = "plain-word-9" }};
    const secrets = [_][]const u8{ "1b4e28ba-2fa1-11d2", "abc12", "hunter2pass", "MY_KEY", "plain-word-9", "ZjQ4NmE1YTAtMWQ2Ny00YzM1LWI0" };
    const whats = [_][]const u8{ "its exaApiKey value", "its token value", "a password", "a ${...} reference", "the value of harness's secret zap", "a part of its path" };
    for (servers[0..6], whats) |s, what| {
        const pl = try plan(a, s, s.name, "f", "x.json", &stored);
        const why = pl.skipped orelse {
            std.debug.print("{s} was written:\n{s}", .{ s.name, pl.section });
            return error.TestUnexpectedResult;
        };
        try t.expectEqualStrings("", pl.section);
        try t.expect(std.mem.startsWith(u8, why, "its url holds a secret ("));
        try t.expect(std.mem.indexOf(u8, why, what) != null);
        for (secrets) |v| try t.expect(std.mem.indexOf(u8, why, v) == null);
    }
    const plain = try plan(a, servers[6], "plain", "f", "x.json", &stored);
    try t.expect(plain.skipped == null);
    try t.expectEqualStrings("; f\n[plain]\nurl = https://h.example/mcp?team=core&region=eu\n", plain.section);
}
