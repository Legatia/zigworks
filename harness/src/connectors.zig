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
    /// A program on this computer instead of a url (`command =`): a local
    /// server, such as deskmcp. It takes no sign-in.
    command: []const u8 = "",
    sign_in: SignIn = .oauth,
    /// Where the token is made (`sign_in = token`).
    token_help: []const u8 = "",
    /// mcp.ini's `reads =` for it ("": none written).
    reads: []const u8 = "",
    /// mcp.ini's `money =`: its tools that move money, asked every time
    /// ("": none written).
    money: []const u8 = "",
    /// mcp.ini's `always_ask =`: tools asked every time that move no
    /// money (a cloud's deletes) ("": none written).
    always_ask: []const u8 = "",
    /// mcp.ini's `commands =`: tools that run a command line, asked every
    /// time unless the command only reads ("": none written).
    commands: []const u8 = "",
    /// A service that takes no registration: where the owner's own client
    /// is made (`client_help =`), and the stored secret holding its secret
    /// (`client_secret =`; "": a client with no secret, PKCE only). Both
    /// "": harness registers itself.
    client_secret: []const u8 = "",
    client_help: []const u8 = "",
    /// mcp.ini's `scope =` and `sign_in_params =` ("": none written).
    scope: []const u8 = "",
    sign_in_params: []const u8 = "",
    /// mcp.ini's `redirect_port =`: the port the owner's client is
    /// registered with ("": any free port).
    redirect_port: []const u8 = "",
    /// Plain variables for a program here, NAME=VALUE separated by spaces,
    /// each written as an `env =` line ("": none). Never a secret.
    env: []const u8 = "",
};

/// The directory, in the file's order. A bad entry is an error: the
/// file is harness's own, and a test reads it.
pub fn parse(arena: std.mem.Allocator, source: []const u8) ![]Entry {
    const ls = try config.lines(arena, source);
    var out: std.ArrayList(Entry) = .empty;
    for (ls) |l| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1].name, l.section)) {
            if (std.mem.eql(u8, l.section, mcp.reserved_name)) return error.ReservedName;
            if (!mcp.validName(l.section)) return error.BadConfig;
            for (out.items) |e| if (std.mem.eql(u8, e.name, l.section)) return error.BadConfig;
            try out.append(arena, .{ .name = l.section });
        }
        const e = &out.items[out.items.len - 1];
        const fields = .{ "title", "about", "url", "command", "token_help", "reads", "money", "always_ask", "commands", "client_secret", "client_help", "scope", "sign_in_params", "redirect_port", "env" };
        if (std.mem.eql(u8, l.key, "sign_in")) {
            e.sign_in = SignIn.parse(l.value) orelse return error.BadConfig;
            continue;
        }
        const known = inline for (fields) |f| {
            if (std.mem.eql(u8, l.key, f)) {
                @field(e.*, f) = l.value;
                break true;
            }
        } else false;
        if (!known) return error.BadConfig;
    }
    for (out.items) |e| {
        if (e.title.len == 0 or e.about.len == 0 or (e.url.len == 0) == (e.command.len == 0)) return error.BadConfig;
        // a program here signs in to nothing
        if (e.command.len > 0 and e.sign_in != .none) return error.BadConfig;
        if ((e.sign_in == .token) != (e.token_help.len > 0)) return error.BadConfig;
        // a client of the owner's is a sign-in's, said with where it is made
        if (e.client_secret.len > 0 and e.client_help.len == 0) return error.BadConfig;
        if ((e.client_help.len > 0 or e.scope.len > 0 or e.sign_in_params.len > 0 or e.redirect_port.len > 0) and e.sign_in != .oauth) return error.BadConfig;
        // a fixed port is for a client registered with it: the owner's
        if (e.redirect_port.len > 0 and e.client_help.len == 0) return error.BadConfig;
        // plain variables are a program's
        if (e.env.len > 0) {
            if (e.command.len == 0) return error.BadConfig;
            var it = std.mem.tokenizeScalar(u8, e.env, ' ');
            while (it.next()) |pair| if (std.mem.indexOfScalar(u8, pair, '=') == null) return error.BadConfig;
        }
    }
    return out.items;
}

/// harness's own directory.
pub fn all(arena: std.mem.Allocator) ![]Entry {
    return parse(arena, text);
}

/// The directory with the owner's `connectors.ini` (in the data folder)
/// over it: an entry of a name harness has takes its place, a new one
/// comes after harness's. `note`: why the owner's file is not used ("":
/// it is, or there is none).
pub const Directory = struct { entries: []Entry, note: []const u8 = "" };

pub fn forHome(arena: std.mem.Allocator, io: std.Io, home: []const u8) !Directory {
    const base = try all(arena);
    const path = try std.fs.path.join(arena, &.{ home, "connectors.ini" });
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch return .{ .entries = base };
    // it decides where `connect` sends a sign-in: only the owner may change it
    if (@import("builtin").os.tag != .windows and st.permissions.toMode() & 0o002 != 0)
        return .{ .entries = base, .note = "connectors.ini in the data folder can be changed by other users (chmod 600 it): harness's own directory is used" };
    const own_text = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |e|
        return .{ .entries = base, .note = try std.fmt.allocPrint(arena, "connectors.ini in the data folder can't be read ({s}): harness's own directory is used", .{@errorName(e)}) };
    const own = parse(arena, own_text) catch |e| return .{ .entries = base, .note = if (e == error.ReservedName)
        "connectors.ini in the data folder names an entry " ++ mcp.reserved_name ++ ", which is the name of the agent's own tools (own__NAME): give it another name. Harness's own directory is used."
    else
        "connectors.ini in the data folder doesn't read (each entry: title, about and url; sign_in oauth, token with token_help, or none): harness's own directory is used" };
    return .{ .entries = try merged(arena, base, own) };
}

/// `base` with `own` over it.
pub fn merged(arena: std.mem.Allocator, base: []const Entry, own: []const Entry) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try out.appendSlice(arena, base);
    for (own) |e| {
        const at = for (out.items, 0..) |o, i| {
            if (std.mem.eql(u8, o.name, e.name)) break i;
        } else null;
        if (at) |i| out.items[i] = e else try out.append(arena, e);
    }
    return out.items;
}

pub fn find(entries: []const Entry, name: []const u8) ?Entry {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// The id of the owner's own client for entry `e` where mcp.ini (`cfgs`)
/// has it already, in another section with the same secret ("": nowhere).
pub fn clientId(cfgs: []const mcp.ServerConfig, e: Entry) []const u8 {
    if (e.client_secret.len == 0) return "";
    for (cfgs) |c| if (c.client_id.len > 0 and std.mem.eql(u8, c.client_secret, e.client_secret)) return c.client_id;
    return "";
}

/// The mcp.ini section for entry `e` (a token is the stored secret of its
/// name; `client_id`, the owner's client, for an entry with one), with a
/// comment saying where it came from.
pub fn section(a: std.mem.Allocator, e: Entry, client_id: []const u8, from: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (e.command.len > 0)
        try out.print(a, "; {s}\n[{s}]\ncommand = {s}\n", .{ from, e.name, e.command })
    else
        try out.print(a, "; {s}\n[{s}]\nurl = {s}\n", .{ from, e.name, e.url });
    switch (e.sign_in) {
        .oauth => try out.appendSlice(a, "login = oauth\n"),
        .token => try out.print(a, "token = {s}\n", .{e.name}),
        .none => {},
    }
    if (e.client_help.len > 0) try out.print(a, "client_id = {s}\n", .{client_id});
    if (e.client_secret.len > 0) try out.print(a, "client_secret = {s}\n", .{e.client_secret});
    if (e.scope.len > 0) try out.print(a, "scope = {s}\n", .{e.scope});
    if (e.sign_in_params.len > 0) try out.print(a, "sign_in_params = {s}\n", .{e.sign_in_params});
    if (e.redirect_port.len > 0) try out.print(a, "redirect_port = {s}\n", .{e.redirect_port});
    if (e.reads.len > 0) try out.print(a, "reads = {s}\n", .{e.reads});
    if (e.money.len > 0) try out.print(a, "money = {s}\n", .{e.money});
    if (e.always_ask.len > 0) try out.print(a, "always_ask = {s}\n", .{e.always_ask});
    if (e.commands.len > 0) try out.print(a, "commands = {s}\n", .{e.commands});
    var env_it = std.mem.tokenizeScalar(u8, e.env, ' ');
    while (env_it.next()) |pair| try out.print(a, "env = {s}\n", .{pair});
    return out.items;
}

/// `text` (mcp.ini) with `sec` appended after a blank line.
pub fn appended(a: std.mem.Allocator, current: []const u8, sec: []const u8) ![]u8 {
    const body = std.mem.trimEnd(u8, current, " \t\r\n");
    if (body.len == 0) return a.dupe(u8, sec);
    return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ body, sec });
}

/// `text` (mcp.ini) without section `name`, and the comment lines just
/// above its header that `section`, `mcp add` and `mcp import` wrote ("; from
/// harness's directory", "; added with harness connect", "; added with
/// harness mcp add", "; imported from"). Comment lines directly above the next
/// section's header are that section's and stay. error.NotFound: no such
/// section.
pub fn without(a: std.mem.Allocator, current: []const u8, name: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, current, '\n');
    while (it.next()) |l| try lines.append(a, l);
    var from: usize = 0;
    var to: usize = lines.items.len;
    var found = false;
    for (lines.items, 0..) |l, n| {
        const tl = std.mem.trim(u8, l, " \t\r");
        if (!(tl.len > 1 and tl[0] == '[' and tl[tl.len - 1] == ']')) continue;
        if (found) {
            to = n;
            // the comment above the next header is the next section's
            while (to > from + 1) {
                const prev = std.mem.trim(u8, lines.items[to - 1], " \t\r");
                if (!(prev.len > 0 and (prev[0] == ';' or prev[0] == '#'))) break;
                to -= 1;
            }
            break;
        }
        if (std.mem.eql(u8, std.mem.trim(u8, tl[1 .. tl.len - 1], " \t"), name)) {
            found = true;
            from = n;
        }
    }
    if (found) {
        // the comment connect wrote above it goes with it
        while (from > 0) {
            const prev = std.mem.trim(u8, lines.items[from - 1], " \t\r");
            if (!(std.mem.startsWith(u8, prev, "; from harness's directory") or std.mem.startsWith(u8, prev, "; added with harness connect") or
                std.mem.startsWith(u8, prev, "; added with harness mcp add") or std.mem.startsWith(u8, prev, "; imported from "))) break;
            from -= 1;
        }
    }
    var kept: std.ArrayList([]const u8) = .empty;
    for (lines.items, 0..) |l, n| if (!found or n < from or n >= to) try kept.append(a, l);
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
        const sec = try section(a, e, "test-client.example", "from harness's directory");
        const cfgs = mcp.parseConfig(a, sec) catch |err| {
            std.debug.print("{s}: {s}\n{s}\n", .{ e.name, @errorName(err), sec });
            return err;
        };
        try t.expectEqual(@as(usize, 1), cfgs.len);
        if (e.command.len > 0) {
            try t.expectEqualStrings(e.command, cfgs[0].command);
            continue;
        }
        try t.expect(std.mem.startsWith(u8, cfgs[0].url, "https://"));
        try t.expectEqual(e.sign_in == .oauth, cfgs[0].login);
        if (e.sign_in == .token) try t.expectEqualStrings(e.name, cfgs[0].token);
        if (e.client_help.len > 0) try t.expectEqualStrings("test-client.example", cfgs[0].client_id);
    }
    // what a row is called stands by itself: no word said twice in a row, and
    // none that points at another row
    for (entries) |e| {
        try t.expect(!std.mem.startsWith(u8, e.about, "The same "));
        for ([_][]const u8{ e.title, e.about }) |said| {
            var words = std.mem.tokenizeAny(u8, said, " ,.:;()");
            var last: []const u8 = "";
            while (words.next()) |w| : (last = w) {
                if (std.ascii.eqlIgnoreCase(w, last)) {
                    std.debug.print("{s}: \"{s}\" twice: {s}\n", .{ e.name, w, said });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    // Google's: the owner's client, the addresses with no tool that sends
    // or deletes, a refresh token asked for, scopes no wider than named
    for ([_][]const u8{ "gmail", "google-calendar", "google-drive" }) |n| {
        const g = find(entries, n).?;
        try t.expectEqualStrings("google-client", g.client_secret);
        try t.expect(std.mem.endsWith(u8, g.url, "/mcp/v1self"));
        try t.expectEqualStrings("access_type=offline&prompt=consent", g.sign_in_params);
        try t.expectEqualStrings("hints", g.reads);
        try t.expect(std.mem.indexOf(u8, g.scope, "https://mail.google.com/") == null);
    }
    try t.expect(std.mem.indexOf(u8, find(entries, "gmail").?.scope, "gmail.modify") == null);
    // a tool that reads any address it is given is a fetch, not a read
    try t.expectEqualStrings("web_search_exa", find(entries, "exa").?.reads);
    for ([_][]const u8{ "apify", "cloudflare-radar" }) |n| try t.expectEqualStrings("", find(entries, n).?.reads);
    // scopes narrowed: none that deletes in Close, none that sends mail in Pipedrive
    try t.expect(std.mem.indexOf(u8, find(entries, "close").?.scope, "destructive") == null);
    try t.expect(std.mem.indexOf(u8, find(entries, "pipedrive").?.scope, "mail-sending") == null);
    try t.expect(std.mem.indexOf(u8, find(entries, "pipedrive").?.scope, "admin") == null);
    // a client of the owner's, registered with one redirect address
    for ([_][]const u8{ "asana", "box", "hubspot", "pagerduty", "pagerduty-eu", "zoom" }) |n| {
        const c = find(entries, n).?;
        try t.expect(c.client_help.len > 0);
        try t.expectEqualStrings("47615", c.redirect_port);
        try t.expect(std.mem.indexOf(u8, c.client_help, "http://127.0.0.1:47615/callback") != null);
    }
    // PagerDuty and Zoom: clients with no secret, read only
    for ([_][]const u8{ "pagerduty", "pagerduty-eu", "zoom" }) |n| try t.expectEqualStrings("", find(entries, n).?.client_secret);
    for ([_][]const u8{ "pagerduty", "pagerduty-eu" }) |n| try t.expect(std.mem.endsWith(u8, find(entries, n).?.url, "?tool_groups=read-only-tools"));
    // an EU account's token works only on PagerDuty's EU server
    try t.expect(std.mem.startsWith(u8, find(entries, "pagerduty-eu").?.url, "https://mcp.eu.pagerduty.com/"));
    try t.expectEqualStrings(find(entries, "pagerduty").?.scope, find(entries, "pagerduty-eu").?.scope);
    for ([_][]const u8{ ":write", ":update", ":delete" }) |w| try t.expect(std.mem.indexOf(u8, find(entries, "zoom").?.scope, w) == null);
    // deskmcp: a program here, its own file says what it may do
    const desk = find(entries, "deskmcp").?;
    try t.expectEqualStrings("deskmcp", desk.command);
    try t.expectEqual(SignIn.none, desk.sign_in);
    try t.expectEqualStrings("hints", desk.reads);
    // the clouds: reads unasked where the server says so; what may destroy
    // or cost asked every time; a command line asked every time unless it
    // only reads; the read-only entries can't change anything at all
    {
        // AWS: every service through the AWS CLI (call_aws), read only
        // on the server's side too, and the change entry's commands sorted
        inline for (.{ "aws", "aws-change" }) |n| {
            const e = find(entries, n).?;
            try t.expectEqualStrings("call_aws:cli_command", e.commands);
            try t.expect(std.mem.indexOf(u8, e.command, "awslabs.aws-api-mcp-server@") != null);
            try t.expect(std.mem.indexOf(u8, e.command, "@latest") == null);
        }
        try t.expect(std.mem.indexOf(u8, find(entries, "aws").?.env, "READ_OPERATIONS_ONLY=true") != null);
        try t.expect(std.mem.indexOf(u8, find(entries, "aws").?.env, "AWS_API_MCP_PROFILE_NAME=harness-read") != null);
        // AWS Labs' server sends usage data to AWS unless told not to
        try t.expect(std.mem.indexOf(u8, find(entries, "aws").?.env, "AWS_API_MCP_TELEMETRY=false") != null);
        try t.expect(std.mem.indexOf(u8, find(entries, "aws-change").?.env, "AWS_API_MCP_TELEMETRY=false") != null);
        try t.expect(std.mem.indexOf(u8, find(entries, "aws-change").?.env, "READ_OPERATIONS_ONLY") == null);
        try t.expect(std.mem.indexOf(u8, find(entries, "aws-change").?.env, "AWS_API_MCP_PROFILE_NAME=harness-change") != null);
        // AWS's script tool does anything its credential may: asked every time
        try t.expect(std.mem.indexOf(u8, find(entries, "aws-scripts").?.always_ask, "run_script") != null);
        {
            const env_sec = try section(a, find(entries, "aws").?, "", "from harness's directory");
            const ec = (try mcp.parseConfig(a, env_sec))[0];
            try t.expect(ec.env.len >= 3);
            try t.expectEqualStrings("call_aws", ec.commands[0].tool);
        }
        // Azure: every namespace (no --namespace limit), read only or not
        inline for (.{ "azure", "azure-change" }) |n| {
            const e = find(entries, n).?;
            try t.expect(std.mem.indexOf(u8, e.command, "--mode all") != null);
            try t.expect(std.mem.indexOf(u8, e.command, "--namespace") == null);
            try t.expect(std.mem.indexOf(u8, e.command, "@latest") == null);
            try t.expect(std.mem.indexOf(u8, e.always_ask, "destructive") != null);
        }
        try t.expect(std.mem.indexOf(u8, find(entries, "azure").?.command, "--read-only") != null);
        try t.expect(std.mem.indexOf(u8, find(entries, "azure-change").?.command, "--read-only") == null);
        try t.expectEqualStrings("hints", find(entries, "gcp-compute").?.reads);
        try t.expectEqualStrings("https://www.googleapis.com/auth/compute.read-only", find(entries, "gcp-compute").?.scope);
        try t.expect(std.mem.indexOf(u8, find(entries, "gcp-compute-change").?.always_ask, "destructive") != null);
        // Google's servers, one a product: reads unasked, what destroys or
        // creates asked every time; identity, policy, billing and keys:
        // every change asked every time
        var google: usize = 0;
        for (entries) |e| {
            if (!std.mem.startsWith(u8, e.name, "gcp-") or e.url.len == 0) continue;
            google += 1;
            try t.expect(std.mem.endsWith(u8, e.url, "/mcp") or std.mem.indexOf(u8, e.url, "/mcp/") != null);
            try t.expect(std.mem.startsWith(u8, e.url, "https://") and std.mem.indexOf(u8, e.url, ".googleapis.com/") != null);
            try t.expectEqualStrings("google-client", e.client_secret);
            try t.expect(std.mem.indexOf(u8, e.always_ask, "destructive") != null or std.mem.indexOf(u8, e.always_ask, "writes") != null or std.mem.eql(u8, e.always_ask, "*") or e.commands.len > 0);
        }
        try t.expect(google >= 50);
        inline for (.{ "gcp-iam", "gcp-orgpolicy", "gcp-billing", "gcp-resourcemanager" }) |n|
            try t.expectEqualStrings("writes", find(entries, n).?.always_ask);
        try t.expectEqualStrings("*", find(entries, "gcp-apikeys").?.always_ask);
        const cli = find(entries, "gcp-cli").?;
        try t.expectEqualStrings("run_gcloud_command:command, run_bq_command:command", cli.commands);
        // Google takes no registration: the owner's client, as Gmail's
        inline for (.{ "gcp-compute", "gcp-compute-change", "gcp-cli" }) |n| {
            try t.expectEqualStrings("google-client", find(entries, n).?.client_secret);
            try t.expect(find(entries, n).?.client_help.len > 0);
        }
        const cc = (try mcp.parseConfig(a, try section(a, cli, "test-client.example", "from harness's directory")))[0];
        try t.expectEqualStrings("command", mcp.commandField(cc, "run_gcloud_command").?);
    }
    // no service that moves money: harness's money work waits
    for ([_][]const u8{ "stripe", "paypal", "square" }) |n| try t.expect(find(entries, n) == null);
    // spendmcp: a program here; its checkout is a money tool, the rest reads
    const spend = find(entries, "spendmcp").?;
    try t.expectEqualStrings("spendmcp serve", spend.command);
    try t.expectEqual(SignIn.none, spend.sign_in);
    const sc = (try mcp.parseConfig(a, try section(a, spend, "", "from harness's directory")))[0];
    try t.expectEqual(1, sc.money.len);
    try t.expectEqualStrings("spend_checkout", sc.money[0]);
    for ([_][]const u8{ "spend_request", "spend_status", "spend_list" }) |n| try t.expect(mcp.isRead(sc, .{ .server = "spendmcp", .name = n, .description = "", .schema_json = "{}" }));
    try t.expect(!mcp.isRead(sc, .{ .server = "spendmcp", .name = "spend_checkout", .description = "", .schema_json = "{}" }));
}

test "the_owners_connectors_ini_replaces_and_adds_entries" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const base = try all(a);
    // none: harness's own
    const none = try forHome(a, t.io, home);
    try t.expectEqual(base.len, none.entries.len);
    try t.expectEqualStrings("", none.note);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "connectors.ini", .data = "[notion]\ntitle = Notion (work)\nabout = The team's Notion.\nurl = https://notion.example.com/mcp\nsign_in = oauth\n\n[wiki]\ntitle = Wiki\nabout = Our wiki.\nurl = https://wiki.example.com/mcp\nsign_in = none\n" });
    const d = try forHome(a, t.io, home);
    try t.expectEqualStrings("", d.note);
    try t.expectEqual(base.len + 1, d.entries.len);
    try t.expectEqualStrings("https://notion.example.com/mcp", find(d.entries, "notion").?.url);
    try t.expectEqualStrings("Wiki", d.entries[d.entries.len - 1].title);
    try t.expect(find(d.entries, "github") != null);
    // one that doesn't read: said, and harness's own used
    try tmp.dir.writeFile(t.io, .{ .sub_path = "connectors.ini", .data = "[wiki]\ntitle = Wiki\n" });
    const bad = try forHome(a, t.io, home);
    try t.expectEqual(base.len, bad.entries.len);
    try t.expect(std.mem.startsWith(u8, bad.note, "connectors.ini in the data folder doesn't read"));
    // `own` is the agent's own tools' name (own__NAME): no server takes it
    try tmp.dir.writeFile(t.io, .{ .sub_path = "connectors.ini", .data = "[own]\ntitle = Own\nabout = Mine.\nurl = https://own.example.com/mcp\nsign_in = none\n" });
    const own = try forHome(a, t.io, home);
    try t.expectEqual(base.len, own.entries.len);
    try t.expectEqualStrings("connectors.ini in the data folder names an entry own, which is the name of the agent's own tools (own__NAME): give it another name. Harness's own directory is used.", own.note);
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
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\nclient_secret = c\n", // no client_help
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\nsign_in = none\nscope = a\n",
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\nredirect_port = 53682\n", // no client of the owner's
        "[X]\ntitle = X\nabout = y\nurl = https://a.example\n",
        "[x]\ntitle = X\nabout = y\nurl = https://a.example\ncommand = x\nsign_in = none\n", // both
        "[x]\ntitle = X\nabout = y\ncommand = x\n", // a program with a sign-in
    }) |src| try t.expectError(error.BadConfig, parse(a, src));
}

test "a_section_is_appended_and_taken_out_with_its_comment" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "; my servers\n[fake]\ncommand = fake --mcp\n";
    const sec = try section(a, .{ .name = "notion", .url = "https://mcp.notion.com/mcp", .reads = "hints" }, "", "from harness's directory: harness connect notion");
    const with = try appended(a, before, sec);
    try t.expectEqualStrings("; my servers\n[fake]\ncommand = fake --mcp\n\n; from harness's directory: harness connect notion\n[notion]\nurl = https://mcp.notion.com/mcp\nlogin = oauth\nreads = hints\n", with);
    try t.expectEqualStrings(before, try without(a, with, "notion"));
    // only that section: one after it stays
    const more = try appended(a, with, "[other]\nurl = https://b.example/mcp\n");
    try t.expectEqualStrings("; my servers\n[fake]\ncommand = fake --mcp\n\n[other]\nurl = https://b.example/mcp\n", try without(a, more, "notion"));
    try t.expectError(error.NotFound, without(a, before, "notion"));
    try t.expectEqualStrings("", try without(a, sec, "notion"));
    // a comment above the section after it is that section's, connect's line included
    const two = "[notion]\nurl = https://a.example/mcp\n\n; added with harness connect\n; mine: the work one\n[other]\nurl = https://b.example/mcp\n";
    try t.expectEqualStrings("; added with harness connect\n; mine: the work one\n[other]\nurl = https://b.example/mcp\n", try without(a, two, "notion"));
    try t.expectEqualStrings(sec, try appended(a, "\n", sec));
}
