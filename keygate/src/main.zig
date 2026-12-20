//! keygate: lets an agent use API keys it never sees.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const rules = @import("rules.zig");
const store_mod = @import("store.zig");
const scrub = @import("scrub.zig");
const gate = @import("gate.zig");
const wallets = @import("wallets.zig");
const cards = @import("cards.zig");
const checkout = @import("checkout/run.zig");
const terminal = @import("tty.zig");
const paths = @import("paths.zig");
const presence = @import("presence.zig");
const signreq = @import("wallet").signreq;
const Io = std.Io;

const usage =
    \\keygate: lets an agent use API keys it never sees.
    \\
    \\  keygate add NAME [--stdin]   Store a value; typed at the terminal, not shown
    \\  keygate rm NAME              Remove a stored value
    \\  keygate list                 Secrets in the rules file, and whether each is stored
    \\  keygate serve [--port N] [--env-file PATH]
    \\                               Run the gateway on 127.0.0.1 (port 7311; 0: any free)
    \\                               and print the placeholders and URLs to give the agent
    \\  keygate run NAME[,NAME] -- COMMAND [ARGS]
    \\                               Run one command with the real values in its
    \\                               environment and its output masked (weaker: the
    \\                               command can read the values)
    \\  keygate wallet new NAME      Make a Solana key and store it; prints its address
    \\  keygate wallet address NAME  Print the wallet's address
    \\  keygate wallet sign NAME     Sign one transaction the rules' [wallet:NAME] allows:
    \\                               a JSON request on stdin, the answer on stdout
    \\  keygate wallet export NAME   At a terminal, after the system's check that you are
    \\                               there: print the key, for a wallet app
    \\  keygate wallet remove NAME   At a terminal, after the same check: remove the key
    \\  keygate card add NAME        At a terminal: store a payment card, for the checkouts
    \\                               the rules' [card:NAME] allows
    \\  keygate card list            The stored cards: name and last four digits
    \\  keygate card remove NAME     At a terminal, after the name is typed again: remove it
    \\  keygate checkout             Open a checkout window the rules' [card:NAME] allows and
    \\                               fill the card there: a JSON request on stdin, the answer
    \\                               on stdout when the window closes
    \\  keygate checkout status      Whether a checkout window is open: open PID, or none
    \\  keygate version
    \\
    \\Files (override with the variable in brackets):
    \\  rules  ~/.config/keygate/rules [KEYGATE_RULES]
    \\  log    ~/.local/state/keygate/log.jsonl [KEYGATE_LOG]
    \\  values the macOS Keychain, the Windows Credential Manager, or on Linux
    \\         ~/.local/share/keygate/secrets [KEYGATE_STORE: a directory];
    \\         a wallet's key is stored as wallet-NAME, a card as card-NAME
    \\The wallet and card commands ignore these variables (and HOME, XDG_*, APPDATA): they
    \\use the paths above from your user account, so that whoever runs them can't
    \\hand them other rules or another log.
    \\
;

const Exit = enum(u8) { ok = 0, failed = 1, usage = 2 };

const App = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,

    fn home(app: *App) ?[]const u8 {
        return app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
    }

    fn path(app: *App, override: ?[]const u8, xdg: []const u8, win_var: []const u8, fallback: []const []const u8, leaf: []const []const u8) ![]const u8 {
        if (override) |o| if (app.env.get(o)) |p| if (p.len > 0) return p;
        var parts: std.ArrayList([]const u8) = .empty;
        if (builtin.os.tag == .windows) {
            try parts.append(app.arena, app.env.get(win_var) orelse return error.NoHomeDirectory);
        } else if (app.env.get(xdg)) |x| {
            try parts.append(app.arena, x);
        } else {
            try parts.append(app.arena, app.home() orelse return error.NoHomeDirectory);
            try parts.appendSlice(app.arena, fallback);
        }
        try parts.append(app.arena, "keygate");
        try parts.appendSlice(app.arena, leaf);
        return std.fs.path.join(app.arena, parts.items);
    }

    fn rulesPath(app: *App) ![]const u8 {
        return app.path("KEYGATE_RULES", "XDG_CONFIG_HOME", "APPDATA", &.{".config"}, &.{"rules"});
    }

    fn logPath(app: *App) ![]const u8 {
        return app.path("KEYGATE_LOG", "XDG_STATE_HOME", "LOCALAPPDATA", &.{ ".local", "state" }, &.{"log.jsonl"});
    }

    fn store(app: *App) !store_mod.Store {
        const override = if (app.env.get("KEYGATE_STORE")) |s| (if (s.len > 0) s else null) else null;
        if (override != null or builtin.os.tag == .macos or builtin.os.tag == .windows) return store_mod.default(override, null);
        return store_mod.default(null, try app.path(null, "XDG_DATA_HOME", "LOCALAPPDATA", &.{ ".local", "share" }, &.{"secrets"}));
    }

    /// The rules, or null after saying what's wrong.
    fn loadRules(app: *App) !?rules.Rules {
        switch (try app.readRules()) {
            .ok => |r| return r,
            .err => |e| {
                complain("{s}", .{e});
                return null;
            },
        }
    }

    const Loaded = union(enum) { ok: rules.Rules, err: []const u8 };

    /// The rules, or what's wrong with them.
    fn readRules(app: *App) !Loaded {
        return app.readRulesAt(try app.rulesPath(), false);
    }

    /// The rules at `p`. For a wallet command the file must also be the
    /// user's own (macOS and Linux).
    fn readRulesAt(app: *App, p: []const u8, wallet: bool) !Loaded {
        // for a wallet: the user's own file, in folders closed to others up
        // to the home folder (taken from the user records, not $HOME)
        const home_dir: ?[]const u8 = if (wallet and builtin.os.tag != .windows) (try paths.systemBase(app.arena, app.io)).home else null;
        const text = switch (try paths.readRules(app.arena, app.io, p, .{ .owner = wallet, .home = home_dir })) {
            .ok => |t| t,
            .err => |e| return .{ .err = e },
        };
        return switch (try rules.parse(app.arena, text)) {
            .ok => |r| .{ .ok = r },
            .err => |e| .{ .err = try std.fmt.allocPrint(app.arena, "{s}:{d}: {s}", .{ p, e.line, e.msg }) },
        };
    }

    /// Where the wallet commands' rules, log and store are: fixed in a
    /// normal build (paths.zig), the variables' in a -Dtest-paths build.
    fn walletWhere(app: *App) !paths.Where {
        const base = try paths.systemBase(app.arena, app.io);
        return paths.walletWhere(app.arena, app.env, build_options.test_paths, builtin.os.tag, base);
    }

    fn walletCtx(app: *App) !wallets.Ctx {
        const w = try app.walletWhere();
        const s: store_mod.Store = if (w.store_dir) |d| .{ .dir = d } else store_mod.default(null, null);
        return .{ .gpa = app.gpa, .io = app.io, .store = s, .log_path = w.log, .now = app.now() };
    }

    fn now(app: *App) i64 {
        return @intCast(@divFloor(Io.Clock.real.now(app.io).nanoseconds, std.time.ns_per_s));
    }
};

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const raw = init.minimal.args.toSlice(arena) catch return @intFromEnum(Exit.failed);
    const argv = arena.alloc([]const u8, raw.len) catch return @intFromEnum(Exit.failed);
    for (argv, raw) |*to, from| to.* = from;
    var app: App = .{ .gpa = std.heap.smp_allocator, .arena = arena, .io = io, .env = init.environ_map };
    const exit = run(&app, argv[@min(1, argv.len)..]) catch |e| blk: {
        complain("{s}", .{@errorName(e)});
        break :blk Exit.failed;
    };
    return @intFromEnum(exit);
}

fn run(app: *App, args: []const []const u8) !Exit {
    if (args.len == 0) {
        try outAll(app.io, usage);
        return .usage;
    }
    const cmd = args[0];
    const rest = args[1..];
    if (eql(cmd, "help") or eql(cmd, "--help") or eql(cmd, "-h")) {
        try outAll(app.io, usage);
        return .ok;
    }
    if (eql(cmd, "version") or eql(cmd, "--version")) {
        try outAll(app.io, "keygate " ++ build_options.version ++ "\n");
        return .ok;
    }
    if (eql(cmd, "add")) return add(app, rest);
    if (eql(cmd, "rm")) return remove(app, rest);
    if (eql(cmd, "list")) return list(app, rest);
    if (eql(cmd, "serve")) return serve(app, rest);
    if (eql(cmd, "run")) return runCmd(app, rest);
    if (eql(cmd, "wallet")) return walletCmd(app, rest);
    if (eql(cmd, "card")) return cardCmd(app, rest);
    if (eql(cmd, "checkout")) return checkoutCmd(app, rest);
    complain("unknown command: {s}\nSee `keygate help`.", .{cmd});
    return .usage;
}

fn add(app: *App, args: []const []const u8) !Exit {
    var name: ?[]const u8 = null;
    var from_stdin = false;
    for (args) |a| {
        if (eql(a, "--stdin")) {
            from_stdin = true;
        } else if (name == null) {
            name = a;
        } else {
            complain("add takes one NAME", .{});
            return .usage;
        }
    }
    const n = name orelse {
        complain("usage: keygate add NAME [--stdin]", .{});
        return .usage;
    };
    if (!rules.validName(n)) {
        complain("secret names use a-z, 0-9, - and _", .{});
        return .usage;
    }
    if (rules.isWalletStoreName(n)) {
        complain("names starting with wallet- are wallets' keys, which keygate makes itself: keygate wallet new NAME", .{});
        return .usage;
    }
    if (rules.isCardStoreName(n)) {
        complain("names starting with card- are cards: keygate card add NAME", .{});
        return .usage;
    }
    const stdin = Io.File.stdin();
    const tty = stdin.isTty(app.io) catch false;
    if (!tty and !from_stdin) {
        complain("type the value at a terminal, or pass --stdin to read it from a pipe", .{});
        return .usage;
    }
    var echo: ?terminal.Echo = null;
    if (tty) {
        try errPrint(app.io, "Value for {s} (not shown): ", .{n});
        echo = terminal.Echo.off(stdin);
    }
    const value = readLine(app, stdin) catch |e| {
        if (echo) |*x| x.restore();
        return e;
    };
    if (echo) |*x| {
        x.restore();
        try errAll(app.io, "\n");
    }
    defer std.crypto.secureZero(u8, value);
    if (value.len < 8) {
        complain("values shorter than 8 characters can't be masked reliably; nothing stored", .{});
        return .failed;
    }
    const s = try app.store();
    s.put(app.io, n, value) catch {
        complain("could not store the value in {s}", .{s.describe()});
        return .failed;
    };
    try errPrint(app.io, "Stored {s} in {s}.\n", .{ n, s.describe() });
    return .ok;
}

fn readLine(app: *App, f: Io.File) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [512]u8 = undefined;
    while (buf.items.len < 64 * 1024) {
        const got = f.readStreaming(app.io, &.{&chunk}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (std.mem.indexOfScalar(u8, chunk[0..got], '\n')) |nl| {
            try buf.appendSlice(app.arena, chunk[0..nl]);
            break;
        }
        try buf.appendSlice(app.arena, chunk[0..got]);
    }
    var v = buf.items;
    while (v.len > 0 and (v[v.len - 1] == '\r' or v[v.len - 1] == '\n')) v = v[0 .. v.len - 1];
    return v;
}

fn remove(app: *App, args: []const []const u8) !Exit {
    if (args.len != 1) {
        complain("usage: keygate rm NAME", .{});
        return .usage;
    }
    if (!rules.validName(args[0])) {
        complain("secret names use a-z, 0-9, - and _", .{});
        return .usage;
    }
    if (rules.isWalletStoreName(args[0])) {
        complain("names starting with wallet- are wallets' keys: keygate wallet remove NAME", .{});
        return .usage;
    }
    if (rules.isCardStoreName(args[0])) {
        complain("names starting with card- are cards: keygate card remove NAME", .{});
        return .usage;
    }
    const s = try app.store();
    const gone = s.remove(app.io, args[0]) catch {
        complain("could not remove it from {s}", .{s.describe()});
        return .failed;
    };
    if (!gone) {
        complain("nothing stored under {s}", .{args[0]});
        return .failed;
    }
    try errPrint(app.io, "Removed {s}.\n", .{args[0]});
    return .ok;
}

fn list(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: keygate list", .{});
        return .usage;
    }
    const all = (try app.loadRules()) orelse return .failed;
    const rs = all.keys;
    const s = try app.store();
    const now = app.now();
    var text: Io.Writer.Allocating = .init(app.arena);
    const out = &text.writer;
    for (rs) |r| {
        const v = s.get(app.io, app.gpa, r.name) catch null;
        if (v) |x| {
            std.crypto.secureZero(u8, x);
            app.gpa.free(x);
        }
        const v6 = std.mem.indexOfScalar(u8, r.upstream.host, ':') != null;
        try out.print("{s}  {s}://{s}{s}{s}", .{ r.name, if (r.upstream.https) "https" else "http", if (v6) "[" else "", r.upstream.host, if (v6) "]" else "" });
        if (r.upstream.port != @as(u16, if (r.upstream.https) 443 else 80)) try out.print(":{d}", .{r.upstream.port});
        try out.print("{s}  {d} allow line{s}", .{ r.upstream.base, r.allows.len, if (r.allows.len == 1) "" else "s" });
        if (r.expires) |e| {
            var tb: [20]u8 = undefined;
            try out.print("  {s} {s}", .{ if (now >= e) "expired" else "expires", gate.isoTime(&tb, e) });
        }
        if (v != null) try out.writeAll("  stored\n") else try out.print("  not stored: keygate add {s}\n", .{r.name});
    }
    const ctx = try app.walletCtx();
    for (all.wallets) |w| {
        try out.print("wallet:{s}  solana  ", .{w.name});
        const k = wallets.address(ctx, w.name) catch null;
        if (k) |x| try out.print("{f}", .{x}) else try out.print("not stored: keygate wallet new {s}", .{w.name});
        if (w.expires) |e| {
            var tb: [20]u8 = undefined;
            try out.print("  {s} {s}", .{ if (now >= e) "expired" else "expires", gate.isoTime(&tb, e) });
        }
        try out.writeAll("\n");
    }
    try outAll(app.io, text.written());
    return .ok;
}

fn upperName(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const up = try a.alloc(u8, name.len);
    for (name, up) |c, *o| o.* = if (c == '-') '_' else std.ascii.toUpper(c);
    return up;
}

fn envName(a: std.mem.Allocator, r: rules.Rule) ![]const u8 {
    if (r.env) |e| return e;
    return std.fmt.allocPrint(a, "KEYGATE_{s}", .{try upperName(a, r.name)});
}

fn urlName(a: std.mem.Allocator, r: rules.Rule) ![]const u8 {
    return std.fmt.allocPrint(a, "KEYGATE_{s}_URL", .{try upperName(a, r.name)});
}

fn serve(app: *App, args: []const []const u8) !Exit {
    var port: u16 = 7311;
    var env_file: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch {
                complain("--port takes a number", .{});
                return .usage;
            };
        } else if (eql(args[i], "--env-file") and i + 1 < args.len) {
            i += 1;
            env_file = args[i];
        } else {
            complain("usage: keygate serve [--port N] [--env-file PATH]", .{});
            return .usage;
        }
    }
    const all = (try app.loadRules()) orelse return .failed;
    const rs = all.keys;
    if (rs.len == 0) {
        if (all.wallets.len > 0) {
            complain("the rules file names no API keys to serve; its [wallet:...] sections are used by keygate wallet sign, which needs no gateway", .{});
        } else complain("the rules file names no secrets", .{});
        return .failed;
    }
    const s = try app.store();
    const entries = try app.gpa.alloc(gate.Entry, rs.len);
    for (rs, entries) |r, *e| {
        const v = (s.get(app.io, app.gpa, r.name) catch {
            complain("could not read {s} from {s}", .{ r.name, s.describe() });
            return .failed;
        }) orelse {
            complain("no value stored for {s}; run: keygate add {s}", .{ r.name, r.name });
            return .failed;
        };
        var rnd: [16]u8 = undefined;
        app.io.randomSecure(&rnd) catch {
            complain("no secure random numbers on this system", .{});
            return .failed;
        };
        const hex = std.fmt.bytesToHex(rnd, .lower);
        e.* = .{ .rule = r, .value = v, .placeholder = try std.fmt.allocPrint(app.gpa, "kg-{s}-{s}", .{ r.name, &hex }) };
    }

    const log_path = try app.logPath();
    var log = gate.Log.open(app.io, log_path) catch |e| {
        complain("can't open the log {s}: {s}", .{ log_path, @errorName(e) });
        return .failed;
    };
    const g = gate.Gate.start(app.gpa, app.io, entries, port, &log) catch |e| {
        complain("can't listen on 127.0.0.1:{d}: {s}", .{ port, @errorName(e) });
        return .failed;
    };

    var text: Io.Writer.Allocating = .init(app.arena);
    for (entries) |e| {
        try text.writer.print("{s}={s}\n", .{ try envName(app.arena, e.rule), e.placeholder });
        try text.writer.print("{s}=http://127.0.0.1:{d}/{s}\n", .{ try urlName(app.arena, e.rule), g.port, e.rule.name });
    }
    if (env_file) |p| {
        Io.Dir.cwd().writeFile(app.io, .{ .sub_path = p, .data = text.written(), .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) } }) catch |e| {
            complain("can't write {s}: {s}", .{ p, @errorName(e) });
            return .failed;
        };
    }
    try errPrint(app.io, "keygate {s}: listening on 127.0.0.1:{d}, logging to {s}\nGive the agent these (placeholders, not the values):\n", .{ build_options.version, g.port, log_path });
    try outAll(app.io, text.written());
    g.wait();
    return .ok;
}

fn runCmd(app: *App, args: []const []const u8) !Exit {
    const dash = for (args, 0..) |a, i| {
        if (eql(a, "--")) break i;
    } else args.len;
    if (dash != 1 or dash + 1 >= args.len) {
        complain("usage: keygate run NAME[,NAME] -- COMMAND [ARGS]", .{});
        return .usage;
    }
    const rs = ((try app.loadRules()) orelse return .failed).keys;
    const s = try app.store();
    const now = app.now();
    var secrets: std.ArrayList(scrub.Secret) = .empty;
    var env = try app.env.clone(app.arena);
    var names = std.mem.splitScalar(u8, args[0], ',');
    while (names.next()) |n| {
        const r = for (rs) |r| {
            if (eql(r.name, n)) break r;
        } else {
            complain("{s} is not in the rules file", .{n});
            return .failed;
        };
        if (r.expires) |e| if (now >= e) {
            complain("the rule for {s} has expired", .{n});
            return .failed;
        };
        const v = (s.get(app.io, app.arena, n) catch null) orelse {
            complain("no value stored for {s}; run: keygate add {s}", .{ n, n });
            return .failed;
        };
        const var_name = try envName(app.arena, r);
        try env.put(var_name, v);
        try secrets.append(app.arena, .{ .name = n, .value = v });
        try errPrint(app.io, "keygate: {s} is in this command's environment as {s}; its output is masked, but the command itself can read and send the value.\n", .{ n, var_name });
    }

    const cmd = args[dash + 1 ..];
    var child = std.process.spawn(app.io, .{ .argv = cmd, .environ_map = &env, .stdout = .pipe, .stderr = .pipe }) catch |e| {
        complain("can't run {s}: {s}", .{ cmd[0], @errorName(e) });
        return .failed;
    };
    var masked = std.atomic.Value(usize).init(0);
    const t_out = try std.Thread.spawn(.{}, pump, .{ app.io, child.stdout.?, Io.File.stdout(), secrets.items, &masked });
    const t_err = try std.Thread.spawn(.{}, pump, .{ app.io, child.stderr.?, Io.File.stderr(), secrets.items, &masked });
    t_out.join();
    t_err.join();
    const term = try child.wait(app.io);
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };

    const log_path = try app.logPath();
    if (gate.Log.open(app.io, log_path)) |log_val| {
        var log = log_val;
        defer log.close(app.io);
        for (secrets.items) |sec| log.write(app.io, .{ .time = now, .secret = sec.name, .method = "RUN", .path = std.fs.path.basename(cmd[0]), .result = "allowed", .status = code, .masked = masked.load(.acquire) });
    } else |_| {}
    std.process.exit(code);
}

/// Copies `from` to `to`, masking the values. `child.wait` closes `from`.
fn pump(io: Io, from: Io.File, to: Io.File, secrets: []const scrub.Secret, masked: *std.atomic.Value(usize)) void {
    var s = scrub.Scrubber.init(std.heap.smp_allocator, secrets) catch return;
    defer s.deinit();
    var outbuf: Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer outbuf.deinit();
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const got = from.readStreaming(io, &.{&chunk}) catch break;
        s.feed(chunk[0..got], &outbuf.writer) catch break;
        to.writeStreamingAll(io, outbuf.written()) catch {};
        outbuf.clearRetainingCapacity();
    }
    s.finish(&outbuf.writer) catch {};
    to.writeStreamingAll(io, outbuf.written()) catch {};
    _ = masked.fetchAdd(s.hits, .acq_rel);
}

const wallet_usage =
    \\usage: keygate wallet new|address|sign|export|remove NAME
    \\
;

fn walletCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 2) {
        complain("{s}", .{wallet_usage[0 .. wallet_usage.len - 1]});
        return .usage;
    }
    const sub = args[0];
    const name = args[1];
    if (!rules.validWalletName(name)) {
        complain("a wallet's name uses a-z, 0-9, - and _, at most 57 characters", .{});
        return .usage;
    }
    if (eql(sub, "new")) return walletNew(app, name);
    if (eql(sub, "address")) return walletAddress(app, name);
    if (eql(sub, "sign")) return walletSign(app, name);
    if (eql(sub, "export")) return walletExport(app, name);
    if (eql(sub, "remove")) return walletRemove(app, name);
    complain("{s}", .{wallet_usage[0 .. wallet_usage.len - 1]});
    return .usage;
}

fn walletNew(app: *App, name: []const u8) !Exit {
    const ctx = try app.walletCtx();
    const made = wallets.create(ctx, app.arena, name) catch |e| {
        complain("could not make wallet {s} in {s}: {s}", .{ name, ctx.store.describe(), @errorName(e) });
        return .failed;
    };
    switch (made) {
        .exists => {
            complain("a key is stored for wallet {s} already; keygate wallet address {s} prints its address", .{ name, name });
            return .failed;
        },
        .made => |k| {
            try outAll(app.io, try std.fmt.allocPrint(app.arena, "{f}\n", .{k}));
            try errPrint(app.io, "Made wallet {s}. Its key is kept in {s}, and has never been shown. It signs nothing until the rules have a [wallet:{s}] section.\n", .{ name, ctx.store.describe(), name });
            return .ok;
        },
    }
}

fn walletAddress(app: *App, name: []const u8) !Exit {
    const ctx = try app.walletCtx();
    const k = (wallets.address(ctx, name) catch |e| {
        complain("could not read wallet {s} from {s}: {s}", .{ name, ctx.store.describe(), @errorName(e) });
        return .failed;
    }) orelse {
        complain("no key is stored for wallet {s}; run: keygate wallet new {s}", .{ name, name });
        return .failed;
    };
    try outAll(app.io, try std.fmt.allocPrint(app.arena, "{f}\n", .{k}));
    return .ok;
}

fn walletSign(app: *App, name: []const u8) !Exit {
    // the request first, so that an answer is written whatever is wrong
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    const stdin = Io.File.stdin();
    var too_long = false;
    while (true) {
        const got = stdin.readStreaming(app.io, &.{&chunk}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (buf.items.len + got > signreq.max_request) {
            too_long = true;
            break;
        }
        try buf.appendSlice(app.arena, chunk[0..got]);
    }
    const answer = blk: {
        if (too_long) break :blk try wallets.refusedLogged(try app.walletCtx(), app.arena, name, "the request is longer than a transaction's request can be");
        const rule: ?rules.Wallet = switch (try app.readRulesAt((try app.walletWhere()).rules, true)) {
            .err => |e| break :blk try wallets.refusedLogged(try app.walletCtx(), app.arena, name, try std.fmt.allocPrint(app.arena, "keygate's rules: {s}", .{e})),
            .ok => |rs| for (rs.wallets) |w| {
                if (eql(w.name, name)) break w;
            } else null,
        };
        const ctx = try app.walletCtx();
        break :blk try wallets.sign(ctx, app.arena, rule, name, buf.items);
    };
    try outAll(app.io, answer.answer);
    try outAll(app.io, "\n");
    return if (answer.ok) .ok else .failed;
}

/// One line typed at the terminal, for a confirmation.
fn confirm(app: *App, prompt: []const u8) ![]const u8 {
    try errAll(app.io, prompt);
    return std.mem.trim(u8, try readLine(app, Io.File.stdin()), " \t");
}

/// What export and remove ask for besides a terminal, as their refusal
/// says it: macOS has a system check that the owner is there; Windows and
/// Linux have none (presence.zig), so only the name or address typed again.
const owner_check = if (builtin.os.tag == .macos)
    "and then only after the system's check that you are there"
else
    "and then only after the wallet's name or address is typed again";

fn walletExport(app: *App, name: []const u8) !Exit {
    // a first gate: a terminal alone shows no one is there (a program can
    // make a pseudo-terminal); the owner's check below does
    if (!terminal.interactive(app.io)) {
        complain("keygate wallet export runs only at a terminal (standard input and output), {s}", .{owner_check});
        return .failed;
    }
    const ctx = try app.walletCtx();
    const k = (wallets.address(ctx, name) catch null) orelse {
        complain("no key is stored for wallet {s}", .{name});
        return .failed;
    };
    const prompt = try std.fmt.allocPrint(app.arena,
        \\This prints the secret key of wallet {s} ({f}).
        \\Anyone who sees it can take the wallet's money. Import it into your wallet app, then clear the terminal.
        \\Type the wallet's name to show it: 
    , .{ name, k });
    const typed = try confirm(app, prompt);
    switch (try wallets.exportAsked(ctx, app.arena, name, typed, presence.presence(app.env))) {
        .refused => |why| {
            complain("{s}", .{why});
            return .failed;
        },
        .done => |text| {
            defer std.crypto.secureZero(u8, text);
            try outAll(app.io, text);
            try outAll(app.io, "\n");
            return .ok;
        },
    }
}

fn walletRemove(app: *App, name: []const u8) !Exit {
    if (!terminal.interactive(app.io)) {
        complain("keygate wallet remove runs only at a terminal (standard input and output), {s}", .{owner_check});
        return .failed;
    }
    const ctx = try app.walletCtx();
    const k = (wallets.address(ctx, name) catch null) orelse {
        complain("no key is stored for wallet {s}", .{name});
        return .failed;
    };
    var ab: [44]u8 = undefined;
    const addr = k.toBase58(&ab);
    const prompt = try std.fmt.allocPrint(app.arena,
        \\Removing wallet {s} ({s}).
        \\Money left in this wallet is lost unless its key was exported (keygate wallet export {s}).
        \\Type the wallet's address to remove it: 
    , .{ name, addr, name });
    const typed = try confirm(app, prompt);
    switch (try wallets.removeAsked(ctx, app.arena, name, typed, presence.presence(app.env))) {
        .refused => |why| {
            complain("{s}", .{why});
            return .failed;
        },
        .done => {
            try errPrint(app.io, "Removed wallet {s}.\n", .{name});
            return .ok;
        },
    }
}

const card_usage =
    \\usage: keygate card add NAME | keygate card list | keygate card remove NAME
    \\
;

fn cardCmd(app: *App, args: []const []const u8) !Exit {
    cards.noCoreDumps();
    if (args.len == 1 and eql(args[0], "list")) return cardList(app);
    if (args.len != 2 or !(eql(args[0], "add") or eql(args[0], "remove"))) {
        complain("{s}", .{card_usage[0 .. card_usage.len - 1]});
        return .usage;
    }
    const name = args[1];
    if (!rules.validCardName(name)) {
        complain("a card's name uses a-z, 0-9, - and _, at most 59 characters", .{});
        return .usage;
    }
    return if (eql(args[0], "add")) cardAdd(app, name) else cardRemove(app, name);
}

/// Shown before the card's number is asked for.
const card_risk = "Use a separate virtual card with a low limit set in your bank's app, not your main card. keygate types it only into the shop's own checkout page, after you approve.\n\n";

fn cardAdd(app: *App, name: []const u8) !Exit {
    if (!terminal.interactive(app.io)) {
        complain("keygate card add runs only at a terminal (standard input and output)", .{});
        return .failed;
    }
    const ctx = try app.walletCtx();
    if (cards.lastFour(ctx, name) catch null) |_| {
        complain("a card is stored as {s} already; to replace it, keygate card remove {s} first", .{ name, name });
        return .failed;
    }
    try errAll(app.io, card_risk);

    var raw: [cards.max_holder + 156]u8 = undefined;
    defer std.crypto.secureZero(u8, &raw);
    var number: [19]u8 = undefined;
    defer std.crypto.secureZero(u8, &number);
    var csc: [4]u8 = undefined;
    defer std.crypto.secureZero(u8, &csc);
    var holder: [cards.max_holder]u8 = undefined;
    defer std.crypto.secureZero(u8, &holder);

    // the number: spaces taken out
    const typed = askHidden(app, "Card number (not shown): ", &raw) orelse return .failed;
    var n: usize = 0;
    for (typed) |c| {
        if (c == ' ') continue;
        if (n == number.len or !std.ascii.isDigit(c)) {
            n = 0;
            break;
        }
        number[n] = c;
        n += 1;
    }
    if (!cards.luhnOk(number[0..n])) {
        complain("that isn't a card number (13 to 19 digits, its last digit the check digit); nothing stored", .{});
        return .failed;
    }

    const exp = std.mem.trim(u8, askHidden(app, "Expiry, MM/YY (not shown): ", &raw) orelse return .failed, " ");
    const month = if (exp.len == 5 and exp[2] == '/' and cards.digitsOnly(exp[0..2]) and cards.digitsOnly(exp[3..5]))
        std.fmt.parseInt(u8, exp[0..2], 10) catch 0
    else
        0;
    if (month < 1 or month > 12) {
        complain("the expiry is written MM/YY, as on the card; nothing stored", .{});
        return .failed;
    }
    const year: u16 = 2000 + (std.fmt.parseInt(u16, exp[3..5], 10) catch unreachable);
    if (cards.expired(month, year, ctx.now)) {
        complain("that card has expired; nothing stored", .{});
        return .failed;
    }

    const code = std.mem.trim(u8, askHidden(app, "Security code (not shown): ", &raw) orelse return .failed, " ");
    if (code.len < 3 or code.len > 4 or !cards.digitsOnly(code)) {
        complain("the security code is the 3 or 4 digits on the card; nothing stored", .{});
        return .failed;
    }
    @memcpy(csc[0..code.len], code);

    const typed_name = std.mem.trim(u8, askHidden(app, "Name on the card (not shown): ", &raw) orelse return .failed, " ");
    if (!cards.holderOk(typed_name)) {
        complain("the name on the card is 1 to {d} characters; nothing stored", .{cards.max_holder});
        return .failed;
    }
    @memcpy(holder[0..typed_name.len], typed_name);

    const s: cards.Stored = .{ .number = number[0..n], .exp_month = month, .exp_year = year, .csc = csc[0..code.len], .holder = holder[0..typed_name.len] };
    const added = cards.add(ctx, name, s) catch |e| {
        complain("could not store card {s} in {s}: {s}", .{ name, ctx.store.describe(), @errorName(e) });
        return .failed;
    };
    if (added == .exists) {
        complain("a card is stored as {s} already; nothing stored", .{name});
        return .failed;
    }
    try errPrint(app.io, "Stored card {s} (****{s}) in {s}. It is used only for the checkouts the rules' [card:{s}] section allows.\n", .{ name, number[n - 4 .. n], ctx.store.describe(), name });
    return .ok;
}

/// One answer typed with the echo off, or null after saying why there is none.
fn askHidden(app: *App, prompt: []const u8, buf: []u8) ?[]u8 {
    return terminal.readHidden(app.io, prompt, buf) catch |e| {
        if (e == error.TooLong) {
            complain("that is longer than {d} characters; nothing stored", .{buf.len});
        } else complain("could not read from the terminal: {s}; nothing stored", .{@errorName(e)});
        return null;
    };
}

fn cardList(app: *App) !Exit {
    const ctx = try app.walletCtx();
    const all = cards.list(ctx, app.arena) catch |e| {
        complain("could not list the cards: the store could not be read ({s}; the store: {s})", .{ @errorName(e), ctx.store.describe() });
        return .failed;
    };
    var text: Io.Writer.Allocating = .init(app.arena);
    for (all) |c| try text.writer.print("{s}  ****{s}\n", .{ c.name, &c.last_four });
    try outAll(app.io, text.written());
    return .ok;
}

fn cardRemove(app: *App, name: []const u8) !Exit {
    if (!terminal.interactive(app.io)) {
        complain("keygate card remove runs only at a terminal (standard input and output), and then only after the card's name is typed again", .{});
        return .failed;
    }
    const ctx = try app.walletCtx();
    // an entry that doesn't read as a card can still be removed
    const four = (cards.lastFour(ctx, name) catch |e| switch (e) {
        error.NotACard => "????".*,
        else => {
            complain("could not read card {s} from {s}: {s}", .{ name, ctx.store.describe(), @errorName(e) });
            return .failed;
        },
    }) orelse {
        complain("no card is stored as {s}", .{name});
        return .failed;
    };
    const prompt = try std.fmt.allocPrint(app.arena,
        \\Removing card {s} (****{s}).
        \\Type the card's name to remove it: 
    , .{ name, &four });
    const typed = try confirm(app, prompt);
    switch (try cards.removeAsked(ctx, app.arena, name, typed)) {
        .refused => |why| {
            complain("{s}", .{why});
            return .failed;
        },
        .done => {
            try errPrint(app.io, "Removed card {s}.\n", .{name});
            return .ok;
        },
    }
}

const checkout_usage =
    \\usage: keygate checkout < request.json | keygate checkout status
    \\
;

fn checkoutCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len == 1 and eql(args[0], "status")) return checkoutStatus(app);
    if (args.len != 0) {
        complain("{s}", .{checkout_usage[0 .. checkout_usage.len - 1]});
        return .usage;
    }
    cards.noCoreDumps();
    // whatever goes wrong, the caller (spendmcp) gets its one JSON line
    const answer = checkoutAnswer(app) catch |e| checkout.Answer{ .ok = false, .json = checkout.errorAnswer(app.arena, e) };
    // told to end (POSIX: SIGTERM, SIGINT, SIGHUP) while the window was
    // open or being opened: it has closed, its profile is removed and its
    // outcome logged; now keygate ends by that signal, with no answer, so
    // the caller sees an end by a signal (spendmcp: outcome unknown)
    if (checkout.endedBySignal()) |sig| checkout.endBySignal(sig);
    try outAll(app.io, answer.json);
    try outAll(app.io, "\n");
    return if (answer.ok) .ok else .failed;
}

fn checkoutAnswer(app: *App) !checkout.Answer {
    // the request first, so that an answer is written whatever is wrong;
    // in one buffer (the cookies' values are in it), wiped after
    const buf = try app.gpa.alloc(u8, checkout.max_request + 1);
    defer {
        std.crypto.secureZero(u8, buf);
        app.gpa.free(buf);
    }
    var n: usize = 0;
    const stdin = Io.File.stdin();
    while (n < buf.len) {
        const got = stdin.readStreaming(app.io, &.{buf[n..]}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (got == 0) break;
        n += got;
    }
    const ctx = try app.walletCtx();
    var chrome: ?[]const u8 = null;
    const cards_rules: checkout.Rules = switch (try app.readRulesAt((try app.walletWhere()).rules, true)) {
        .ok => |r| blk: {
            chrome = r.chrome;
            break :blk .{ .ok = r.cards };
        },
        .err => |e| .{ .err = e },
    };
    // a test build: its own pages' names, headless if asked, a shorter window if asked
    const test_build = build_options.test_paths;
    const headless = test_build and eql(app.env.get("KEYGATE_CHECKOUT_HEADLESS") orelse "", "1");
    var cfg: checkout.Config = .{
        .ctx = ctx,
        .cards = cards_rules,
        .env = app.env,
        .chrome = .{ .find = chrome },
        .allow_local = test_build,
        .headless = headless,
        .continue_at_once = headless,
        .extra_args = if (test_build) &.{@import("checkout/testpage.zig").resolver_rules} else &.{},
    };
    if (test_build) if (app.env.get("KEYGATE_CHECKOUT_LIMIT_MS")) |v| if (std.fmt.parseInt(i64, v, 10)) |ms| {
        cfg.window_ms = ms;
        cfg.fill_ms = @min(cfg.fill_ms, ms);
    } else |_| {};
    // a test build can be made to fail here, to show the answer is still JSON
    if (test_build and eql(app.env.get("KEYGATE_CHECKOUT_TEST_FAIL") orelse "", "1")) return error.TestFailure;
    return checkout.checkout(app.arena, cfg, buf[0..n]);
}

fn checkoutStatus(app: *App) !Exit {
    const w = try app.walletWhere();
    if (try checkout.openPid(app.io, app.arena, w.log)) |pid| {
        try outAll(app.io, if (pid == 0) "open\n" else try std.fmt.allocPrint(app.arena, "open {d}\n", .{pid}));
        return .ok;
    }
    try outAll(app.io, "none\n");
    return .failed;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn outAll(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn errAll(io: Io, s: []const u8) !void {
    try Io.File.stderr().writeStreamingAll(io, s);
}

fn errPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    try errAll(io, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

fn complain(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("keygate: " ++ fmt ++ "\n", args);
}

test {
    _ = @import("sock.zig");
    _ = @import("rules.zig");
    _ = @import("scrub.zig");
    _ = @import("store.zig");
    _ = @import("gate.zig");
    _ = @import("wallets.zig");
    _ = @import("cards.zig");
    _ = @import("tty.zig");
    _ = @import("paths.zig");
    _ = @import("presence.zig");
    _ = @import("checkout/check.zig");
    _ = @import("checkout/browser.zig");
    _ = @import("checkout/cdp.zig");
    _ = @import("checkout/testpage.zig");
    _ = @import("checkout/run.zig");
}
