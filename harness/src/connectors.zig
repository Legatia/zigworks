//! harness's directory of connectors (connectors.ini, compiled in): the
//! services with an MCP server of their own that `harness connect NAME`
//! sets up in mcp.ini, as Claude's, ChatGPT's and Grok's directories do.
//! An entry becomes an mcp.ini section; the sign-in is oauth.zig's.
const std = @import("std");
const config = @import("config.zig");
const mcp = @import("mcp.zig");

pub const text = @embedFile("connectors.ini");

pub const SignIn = enum {
    /// A sign-in in the browser (`login = oauth`).
    oauth,
    /// A token the owner makes and stores (`token = NAME`).
    token,
    /// Nothing: the server is open.
    none,

    pub fn parse(s: []const u8) ?SignIn {
        inline for (.{ "oauth", "token", "none" }, .{ SignIn.oauth, SignIn.token, SignIn.none }) |w, v| if (std.mem.eql(u8, s, w)) return v;
        return null;
    }
};

pub const Entry = struct {
    name: []const u8,
    title: []const u8 = "",
    about: []const u8 = "",
    url: []const u8 = "",
    sign_in: SignIn = .oauth,
    /// Where the token is made (`sign_in = token`).
    token_help: []const u8 = "",
    /// mcp.ini's `reads =` for it ("": none written).
    reads: []const u8 = "",
};

/// The directory, in the file's order. A bad entry is an error: the
/// file is harness's own, and a test reads it.
pub fn parse(arena: std.mem.Allocator, source: []const u8) ![]Entry {
    const ls = try config.lines(arena, source);
    var out: std.ArrayList(Entry) = .empty;
    for (ls) |l| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1].name, l.section)) {
            if (!mcp.validName(l.section)) return error.BadConfig;
            for (out.items) |e| if (std.mem.eql(u8, e.name, l.section)) return error.BadConfig;
            try out.append(arena, .{ .name = l.section });
        }
        const e = &out.items[out.items.len - 1];
        if (std.mem.eql(u8, l.key, "title")) e.title = l.value else if (std.mem.eql(u8, l.key, "about")) e.about = l.value else if (std.mem.eql(u8, l.key, "url")) e.url = l.value else if (std.mem.eql(u8, l.key, "sign_in")) e.sign_in = SignIn.parse(l.value) orelse return error.BadConfig else if (std.mem.eql(u8, l.key, "token_help")) e.token_help = l.value else if (std.mem.eql(u8, l.key, "reads")) e.reads = l.value else return error.BadConfig;
    }
    for (out.items) |e| {
        if (e.title.len == 0 or e.about.len == 0 or e.url.len == 0) return error.BadConfig;
        if ((e.sign_in == .token) != (e.token_help.len > 0)) return error.BadConfig;
    }
    return out.items;
}

/// harness's own directory.
pub fn all(arena: std.mem.Allocator) ![]Entry {
    return parse(arena, text);
}

pub fn find(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// The mcp.ini section for a server `name` at `url`, signed in as
/// `sign_in` (a token is the stored secret of the server's name), with
/// `reads` ("": none) and a comment saying where it came from.
pub fn section(a: std.mem.Allocator, name: []const u8, url: []const u8, sign_in: SignIn, reads: []const u8, from: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "; {s}\n[{s}]\nurl = {s}\n", .{ from, name, url });
    switch (sign_in) {
        .oauth => try out.appendSlice(a, "login = oauth\n"),
        .token => try out.print(a, "token = {s}\n", .{name}),
        .none => {},
    }
    if (reads.len > 0) try out.print(a, "reads = {s}\n", .{reads});
    return out.items;
}

/// `text` (mcp.ini) with `sec` appended after a blank line.
pub fn appended(a: std.mem.Allocator, current: []const u8, sec: []const u8) ![]u8 {
    const body = std.mem.trimEnd(u8, current, " \t\r\n");
    if (body.len == 0) return a.dupe(u8, sec);
    return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ body, sec });
}

/// `text` (mcp.ini) without section `name`, and the comment lines just
/// above its header that `section` wrote ("; from harness's directory" or
/// "; added with harness connect"). error.NotFound: no such section.
pub fn without(a: std.mem.Allocator, current: []const u8, name: []const u8) ![]u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, current, '\n');
    var skipping = false;
    var found = false;
    while (it.next()) |l| {
        const tl = std.mem.trim(u8, l, " \t\r");
        if (tl.len > 1 and tl[0] == '[' and tl[tl.len - 1] == ']') {
            skipping = std.mem.eql(u8, std.mem.trim(u8, tl[1 .. tl.len - 1], " \t"), name);
            if (skipping) {
                found = true;
                // the comment connect wrote above it goes with it
                while (kept.items.len > 0) {
                    const prev = std.mem.trim(u8, kept.items[kept.items.len - 1], " \t\r");
                    if (!(std.mem.startsWith(u8, prev, "; from harness's directory") or std.mem.startsWith(u8, prev, "; added with harness connect"))) break;
                    _ = kept.pop();
                }
            }
        }
        if (!skipping) try kept.append(a, l);
    }
    if (!found) return error.NotFound;
    // no run of blank lines where the section was
    var out: std.ArrayList(u8) = .empty;
    var blank_run: usize = 0;
    for (kept.items) |l| {
        const blank = std.mem.trim(u8, l, " \t\r").len == 0;
        blank_run = if (blank) blank_run + 1 else 0;
        if (blank_run > 1) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
    }
    const body = std.mem.trimEnd(u8, out.items, " \t\r\n");
    return if (body.len == 0) a.dupe(u8, "") else std.fmt.allocPrint(a, "{s}\n", .{body});
}

const t = std.testing;

test "every_directory_entry_makes_an_mcp_ini_section_harness_reads" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try all(a);
    try t.expect(entries.len >= 20);
    for (entries) |e| {
        const sec = try section(a, e.name, e.url, e.sign_in, e.reads, "from harness's directory");
        const cfgs = mcp.parseConfig(a, sec) catch |err| {
            std.debug.print("{s}: {s}\n{s}\n", .{ e.name, @errorName(err), sec });
            return err;
        };
        try t.expectEqual(@as(usize, 1), cfgs.len);
        try t.expect(std.mem.startsWith(u8, cfgs[0].url, "https://"));
        try t.expectEqual(e.sign_in == .oauth, cfgs[0].login);
        if (e.sign_in == .token) try t.expectEqualStrings(e.name, cfgs[0].token);
    }
    // a tool that reads any address it is given is a fetch, not a read
    try t.expectEqualStrings("web_search_exa", find(entries, "exa").?.reads);
    // no service that moves money: harness's money work waits
    for ([_][]const u8{ "stripe", "paypal", "square" }) |n| try t.expect(find(entries, n) == null);
}

test "a_bad_directory_entry_is_refused" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "[x]\ntitle = X\nabout = y\n", // no url
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\nsign_in = maybe\n",
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\nsign_in = token\n", // no token_help
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\ncolour = red\n",
        "[X]\ntitle = X\nabout = y\nurl = https://a.example\n",
    }) |src| try t.expectError(error.BadConfig, parse(a, src));
}

test "a_section_is_appended_and_taken_out_with_its_comment" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "; my servers\n[fake]\ncommand = fake --mcp\n";
    const sec = try section(a, "notion", "https://mcp.notion.com/mcp", .oauth, "hints", "from harness's directory: harness connect notion");
    const with = try appended(a, before, sec);
    try t.expectEqualStrings("; my servers\n[fake]\ncommand = fake --mcp\n\n; from harness's directory: harness connect notion\n[notion]\nurl = https://mcp.notion.com/mcp\nlogin = oauth\nreads = hints\n", with);
    try t.expectEqualStrings(before, try without(a, with, "notion"));
    // only that section: one after it stays
    const more = try appended(a, with, "[other]\nurl = https://b.example/mcp\n");
    try t.expectEqualStrings("; my servers\n[fake]\ncommand = fake --mcp\n\n[other]\nurl = https://b.example/mcp\n", try without(a, more, "notion"));
    try t.expectError(error.NotFound, without(a, before, "notion"));
    try t.expectEqualStrings("", try without(a, sec, "notion"));
    try t.expectEqualStrings(sec, try appended(a, "\n", sec));
}
