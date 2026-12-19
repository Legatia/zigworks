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
    /// Its command up to the word that is spendmcp (a launcher's words,
    /// `npx -y`, `node`, included), then every `--state DIR` and `--rules
    /// FILE` after it, wherever they stand, as spendmcp reads them
    /// (checkout-status reads the rules for its keygate).
    argv: []const []const u8,
    /// Its environment, as its server gets it (PATH, HOME, `env =`).
    env: []const util.Var = &.{},
};

/// Whether mcp.ini's section `sc` starts spendmcp: its program is
/// spendmcp (`spendmcp`, `/opt/bin/spendmcp.exe`), or a launcher's
/// (`npx -y spendmcp@1`, `node /opt/spendmcp/main.js`, `sh -c "spendmcp
/// serve"`), so that one started through another program is asked like
/// one started itself (`spendmcpAt`).
pub fn isSpendmcp(a: Allocator, sc: mcp.ServerConfig) bool {
    if (sc.command.len == 0) return false;
    const argv = mcp.splitCommand(a, sc.command) catch return false;
    return spendmcpAt(argv) != null;
}

/// The word of `argv` that is spendmcp's program: the first word, or,
/// after a launcher (`launchers`) and its options (a `--name`'s value
/// too) and `NAME=value`s, the word it runs; a script a launcher runs counts by any part of its path
/// (`node /opt/spendmcp/main.js`), and a shell's command string by its
/// own words (`sh -c "spendmcp serve"`). A program's name is its path's
/// last part without its extension or `@version`. Any other word (an
/// argument, a log's path) never counts.
pub fn spendmcpAt(argv: []const []const u8) ?usize {
    var launched = false;
    // the word after a launcher's `--name`: maybe its value
    var value = false;
    for (argv, 0..) |w, i| {
        if (launched and launcherOption(w)) {
            value = w.len > 2 and std.mem.startsWith(u8, w, "--") and std.mem.indexOfScalar(u8, w, '=') == null;
            continue;
        }
        if (value) {
            value = false;
            if (std.ascii.eqlIgnoreCase(programName(w), "spendmcp")) {
                // `npx --package spendmcp@2 spendmcp serve`: the value
                // names the package, the word after it is the program
                if (i + 1 < argv.len and std.ascii.eqlIgnoreCase(programName(argv[i + 1]), "spendmcp")) continue;
                return i;
            }
            continue;
        }
        // a shell's command string: its own words
        if (launched and std.mem.indexOfAny(u8, w, " \t") != null) {
            var words: [32][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.tokenizeAny(u8, w, " \t\r\n\"'");
            while (it.next()) |x| {
                if (n == words.len) break;
                words[n] = x;
                n += 1;
            }
            return if (spendmcpAt(words[0..n]) != null) i else null;
        }
        const name = programName(w);
        if (std.ascii.eqlIgnoreCase(name, "spendmcp")) return i;
        if (launched) {
            var it = std.mem.tokenizeAny(u8, w, "/\\");
            while (it.next()) |part| if (std.ascii.eqlIgnoreCase(programName(part), "spendmcp")) return i;
        }
        launched = false;
        for (launchers) |l| {
            if (std.ascii.eqlIgnoreCase(name, l)) launched = true;
        }
        if (!launched) return null;
    }
    return null;
}

/// Programs that run another one named after them.
const launchers = [_][]const u8{ "env", "nice", "nohup", "timeout", "firejail", "npx", "bunx", "pnpx", "uvx", "node", "bun", "deno", "python", "python3", "py", "sh", "bash", "zsh", "dash", "cmd", "pwsh", "powershell" };

/// A launcher's word that is no program: an option (`-y`, `--yes`,
/// `-c`, cmd's `/c`), a number (`timeout 30`) or an `env` variable
/// (`NAME=value`).
fn launcherOption(w: []const u8) bool {
    if (w.len == 0 or w[0] == '-') return true;
    for (w) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else return true;
    if (w.len == 2 and w[0] == '/') return true;
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    if (eq == 0) return false;
    for (w[0..eq]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// A program's name: `w`'s last path part without its extension or
/// `@version` (`C:\tools\spendmcp.exe`, `spendmcp@1`: spendmcp).
fn programName(w: []const u8) []const u8 {
    var p = w;
    if (std.mem.lastIndexOfAny(u8, p, "/\\")) |sep| p = p[sep + 1 ..];
    if (p.len > 1) if (std.mem.indexOfScalarPos(u8, p, 1, '@')) |at| {
        p = p[0..at];
    };
    if (std.mem.indexOfScalar(u8, p, '.')) |dot| p = p[0..dot];
    return p;
}

/// spendmcp's place for section `sc`, its server started in `cwd` with
/// `base` (PATH, HOME, the system's own) and its `env =` lines.
pub fn placeOf(a: Allocator, sc: mcp.ServerConfig, cwd: []const u8, base: []const util.Var) !Place {
    const all = try mcp.splitCommand(a, sc.command);
    if (all.len == 0) return error.BadCommand;
    // spendmcp reads --state and --rules anywhere among its words, the
    // last of each counting: so are they read here, all of them after
    // the word that is spendmcp (a launcher's before it are the launcher's)
    const at = spendmcpAt(all) orelse 0;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, all[0 .. at + 1]);
    var dir: []const u8 = "";
    var i: usize = at + 1;
    while (i < all.len) : (i += 1) {
        if (std.mem.eql(u8, all[i], "--state") and i + 1 < all.len) {
            dir = all[i + 1];
            try argv.appendSlice(a, all[i .. i + 2]);
            i += 1;
        } else if (std.mem.eql(u8, all[i], "--rules") and i + 1 < all.len) {
            try argv.appendSlice(a, all[i .. i + 2]);
            i += 1;
        }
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

/// What `spendmcp status ID --json` says of a request. The payee, amount,
/// currency and rules are the model's words or spendmcp's: one line each,
/// no control characters, cut.
pub const Info = struct {
    domain: []const u8,
    payee: []const u8,
    amount: []const u8,
    currency: []const u8,
    /// The owner's rules it is outside ("not on your payees list").
    outside: []const []const u8,
};

pub const Found = union(enum) {
    ok: Info,
    /// Why it isn't known, to say.
    why: []const u8,
};

/// Request `id`'s domain, as `spendmcp status ID --json` gives it.
pub fn requestDomain(a: Allocator, io: Io, p: Place, id: []const u8) !Domain {
    return switch (try requestInfo(a, io, p, id)) {
        .ok => |i| .{ .ok = i.domain },
        .why => |w| .{ .why = w },
    };
}

/// `text` as one line for a question: control characters (C0, DEL, C1),
/// bidi marks, overrides and isolates, zero-width characters and line
/// and paragraph separators become spaces, the ends trimmed, at most
/// `max` bytes.
fn plain(a: Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c < 0x20 or c == 0x7f) {
            try out.append(a, ' ');
        } else if (unseen(text[i..])) |n| {
            try out.append(a, ' ');
            i += n - 1;
        } else try out.append(a, c);
    }
    return util.cut(std.mem.trim(u8, out.items, " "), max);
}

/// The length of the character `s` starts with when it is one a reader
/// can't see but that changes what is shown: C1 controls, U+061C,
/// U+200B-U+200F, U+2028-U+202E, U+2060, U+2066-U+2069, U+FEFF.
fn unseen(s: []const u8) ?usize {
    if (s.len >= 2 and s[0] == 0xc2 and s[1] >= 0x80 and s[1] <= 0x9f) return 2;
    if (s.len >= 2 and s[0] == 0xd8 and s[1] == 0x9c) return 2;
    if (s.len < 3) return null;
    if (s[0] == 0xe2 and s[1] == 0x80 and ((s[2] >= 0x8b and s[2] <= 0x8f) or (s[2] >= 0xa8 and s[2] <= 0xae))) return 3;
    if (s[0] == 0xe2 and s[1] == 0x81 and (s[2] == 0xa0 or (s[2] >= 0xa6 and s[2] <= 0xa9))) return 3;
    if (s[0] == 0xef and s[1] == 0xbb and s[2] == 0xbf) return 3;
    return null;
}

/// Request `id` as `spendmcp status ID --json` gives it.
pub fn requestInfo(a: Allocator, io: Io, p: Place, id: []const u8) !Found {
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
    const v = jv.parse(a, r.stdout);
    const d = jv.str(jv.get(v, "domain")) orelse return .{ .why = "spendmcp's answer has no domain" };
    if (!validDomain(d)) return .{ .why = "spendmcp's answer has no domain harness can use" };
    var outside: std.ArrayList([]const u8) = .empty;
    for (jv.arr(jv.get(v, "outside")) orelse &.{}) |o| if (jv.str(o)) |x| if (outside.items.len < 10) try outside.append(a, try plain(a, x, 100));
    return .{ .ok = .{
        .domain = d,
        .payee = try plain(a, jv.str(jv.get(v, "payee")) orelse "", 200),
        .amount = try plain(a, jv.str(jv.get(v, "amount")) orelse "?", 32),
        .currency = try plain(a, jv.str(jv.get(v, "currency")) orelse "", 8),
        .outside = outside.items,
    } };
}

/// What the owner is shown when asked about spend_checkout with
/// `input_json`: "42.50 EUR to shop.example; outside your rules: over
/// your budget per payment; payee named "Shop"" (or "within your
/// rules"), read from spendmcp; what went wrong when it can't be read.
/// The payee's name is the shop's own words, so it comes last: whatever
/// it says can't pass for the domain or the rules.
pub fn checkoutQuestion(a: Allocator, io: Io, p: Place, input_json: []const u8) ![]const u8 {
    const id = jv.str(jv.get(jv.parse(a, input_json), "id")) orelse return "no request id given";
    if (!validId(id)) return "its id is not a request's id (r and 8 hex digits)";
    return switch (try requestInfo(a, io, p, id)) {
        .ok => |i| try std.fmt.allocPrint(a, "{s} {s} to {s}; {s}{s}{s}{s}{s}", .{
            i.amount,                                                               i.currency,                           i.domain,
            if (i.outside.len > 0) "outside your rules: " else "within your rules", try std.mem.join(a, ", ", i.outside), if (i.payee.len > 0) "; payee named \"" else "",
            i.payee,                                                                if (i.payee.len > 0) "\"" else "",
        }),
        .why => |w| try std.fmt.allocPrint(a, "what request {s} is can't be said: {s}", .{ id, w }),
    };
}

/// Whether `host` is `domain` or a subdomain of it (keygate's
/// hostMatches).
pub fn hostMatches(host: []const u8, domain: []const u8) bool {
    if (domain.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len) return false;
    return host[host.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
}

/// Suffixes of more than one label under which anyone can register a name
/// or get a subdomain (keygate's list, kept the same).
const public_suffixes = [_][]const u8{
    "co.uk",          "org.uk",      "me.uk",         "ac.uk",        "gov.uk",      "com.pl",          "net.pl",       "org.pl",
    "biz.pl",         "waw.pl",      "info.pl",       "com.au",       "net.au",      "org.au",          "co.jp",        "or.jp",
    "ne.jp",          "co.nz",       "com.br",        "com.cn",       "co.in",       "com.tr",          "co.za",        "com.mx",
    "co.kr",          "com.sg",      "com.hk",        "co.il",        "com.ar",      "com.ua",          "com.ru",       "com.es",
    "uk.com",         "eu.com",      "us.com",        "de.com",       "co.com",      "myshopify.com",   "github.io",    "pages.dev",
    "vercel.app",     "netlify.app", "herokuapp.com", "blogspot.com", "web.app",     "firebaseapp.com", "workers.dev",  "azurewebsites.net",
    "cloudfront.net", "appspot.com", "wixsite.com",   "weebly.com",   "square.site", "myshopify.dev",   "onrender.com", "fly.dev",
};

/// Whether the cookies for `d` may be handed over: an address (its last
/// label all digits: no other site sits under it), or a domain a shop can
/// have (`shopDomain`). A public suffix (co.uk, github.io) or a name of
/// one label (com, localhost) would take the cookies of every site under
/// it.
pub fn handOverDomain(d: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, d, '.') orelse return false;
    const last = d[dot + 1 ..];
    if (last.len > 0) for (last) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else return true;
    return shopDomain(d);
}

/// Whether `d` is a domain a shop can have: two labels or more, not an
/// address (its last label all digits), not a public suffix.
fn shopDomain(d: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, d, '.') orelse return false;
    const last = d[dot + 1 ..];
    if (last.len == 0 or dot == 0) return false;
    for (last) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else return false;
    for (public_suffixes) |p| if (std.ascii.eqlIgnoreCase(p, d)) return false;
    return true;
}

/// Whether a cookie of domain `cookie_domain` (`.shop.example` for one a
/// site's subdomains get too) is for `domain`: on it, under it, or a parent
/// of it a shop can have (`.shop.example` for `www.shop.example`; never a
/// public suffix), as keygate sets them.
pub fn keepCookie(cookie_domain: []const u8, domain: []const u8) bool {
    const d = if (cookie_domain.len > 0 and cookie_domain[0] == '.') cookie_domain[1..] else cookie_domain;
    if (d.len == 0) return false;
    if (hostMatches(d, domain)) return true;
    return hostMatches(domain, d) and shopDomain(d);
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
/// `DIR/handover/ID.json`, readable by the owner only (0600; on Windows an
/// access list with the owner alone), whole or not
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
    var h = state.openDir(io, "handover", .{ .follow_symlinks = false, .iterate = true }) catch |e| return switch (e) {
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
        // Windows: the owner's alone before the cookies go in (the rename
        // keeps it)
        util.ownerOnly(f, try std.fs.path.join(a, &.{ dir, "handover", tmp_name })) catch |e| {
            h.deleteFile(io, tmp_name) catch {};
            return e;
        };
        f.writeStreamingAll(io, json) catch |e| {
            h.deleteFile(io, tmp_name) catch {};
            return e;
        };
    }
    h.rename(tmp_name, h, final, io) catch |e| {
        h.deleteFile(io, tmp_name) catch {};
        return e;
    };
    sweepHandovers(io, h, final);
}

/// How long a hand-over file spendmcp never took is kept: a day.
pub const handover_keep_ms: i64 = 24 * 3600 * 1000;

/// Deletes from `h` the hand-over files (and half-written ones) older
/// than `handover_keep_ms`, `keep` aside: a request never checked out
/// leaves its cookies no longer than that. Links and folders are left.
fn sweepHandovers(io: Io, h: Io.Dir, keep: []const u8) void {
    const now_ns: i128 = @as(i128, util.nowMs(io)) * std.time.ns_per_ms;
    const keep_ns: i128 = @as(i128, handover_keep_ms) * std.time.ns_per_ms;
    var it = h.iterate();
    var n: usize = 0;
    while (it.next(io) catch null) |e| {
        n += 1;
        if (n > 4096) break;
        if (e.kind != .file or std.mem.eql(u8, e.name, keep)) continue;
        if (!handoverName(e.name)) continue;
        const st = h.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (now_ns - st.mtime.nanoseconds < keep_ns) continue;
        h.deleteFile(io, e.name) catch {};
    }
}

/// The sweep of `sweepHandovers` in spendmcp's state folder `dir`, done
/// when harness starts (core.zig): a lone hand-over never taken goes a
/// day later even when no other hand-over is written. A `handover` that
/// is a link, or none, is left.
pub fn sweepAt(io: Io, dir: []const u8) void {
    var state = Io.Dir.cwd().openDir(io, dir, .{}) catch return;
    defer state.close(io);
    var h = state.openDir(io, "handover", .{ .follow_symlinks = false, .iterate = true }) catch return;
    defer h.close(io);
    sweepHandovers(io, h, "");
}

/// A name `writeHandover` writes: `ID.json`, or `.ID.json.HEX` on the way.
fn handoverName(name: []const u8) bool {
    if (name.len == 14 and std.mem.endsWith(u8, name, ".json")) return validId(name[0..9]);
    if (name.len > 16 and name[0] == '.' and std.mem.eql(u8, name[10..16], ".json.")) return validId(name[1..10]);
    return false;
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

/// Whether a checkout window is open, as harness can tell: `unsure` when
/// it couldn't be told (counted as open: desktop tools wait).
pub const Window = enum { none, open, unsure };

/// A window as told, and why it is `unsure`.
pub const Seen = struct { window: Window, why: []const u8 = "" };

/// Whether spendmcp says keygate's checkout window is open (`spendmcp
/// checkout-status`, which runs the keygate its rules name: `open`, exit
/// 0; `none`, exit 1, also when there is no keygate program). Anything
/// else, a spendmcp that can't be run or doesn't answer in 10 s
/// included, is `unsure`, with why in `why`.
pub fn spendWindow(io: Io, a: Allocator, p: Place, why: *[]const u8) Window {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(a, p.argv) catch return .unsure;
    argv.append(a, "checkout-status") catch return .unsure;
    var vars = std.process.Environ.Map.init(a);
    for (p.env) |v| vars.put(v.name, v.value) catch return .unsure;
    // its server's folder, which harness makes when it starts the server
    Io.Dir.cwd().createDirPath(io, p.cwd) catch {};
    const r = std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = p.cwd },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 10),
        .stderr_limit = .limited(1 << 12),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |e| {
        why.* = std.fmt.allocPrint(a, "spendmcp checkout-status could not be run ({s})", .{@errorName(e)}) catch "spendmcp checkout-status could not be run";
        return .unsure;
    };
    const said = std.mem.trim(u8, r.stdout, " \t\r\n");
    switch (r.term) {
        .exited => |code| {
            if (code == 0 and std.mem.eql(u8, said, "open")) return .open;
            if (code == 1 and std.mem.eql(u8, said, "none")) return .none;
            const err_line = std.mem.trim(u8, r.stderr[0 .. std.mem.indexOfScalar(u8, r.stderr, '\n') orelse r.stderr.len], " \t\r");
            why.* = std.fmt.allocPrint(a, "spendmcp checkout-status ended with {d}{s}{s}", .{ code, if (err_line.len > 0) ": " else "", plain(a, err_line, 200) catch "" }) catch "spendmcp checkout-status failed";
        },
        else => why.* = "spendmcp checkout-status did not end normally (or took more than 10 s)",
    }
    return .unsure;
}

/// Whether keygate says its checkout window is open (`keygate checkout
/// status`: `open PID`, exit 0), for a harness with no spendmcp
/// connector. A keygate that can't be run, or says anything else, is
/// taken as no window.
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
        // `open PID`, or a bare `open` when keygate has no process id
        .exited => |code| code == 0 and std.mem.eql(u8, std.mem.sliceTo(std.mem.trimEnd(u8, r.stdout, "\r\n"), ' '), "open"),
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

test "text_for_a_question_has_no_controls_bidi_marks_or_line_breaks" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // C0, DEL and C1 controls
    try t.expectEqualStrings("Shop  x", try plain(a, "Shop\x07\x7fx", 50));
    try t.expectEqualStrings("a b", try plain(a, "a\xc2\x85b", 50));
    // a right-to-left override would show "elpmaxe.pohs" backwards; marks,
    // isolates, zero-width characters and line and paragraph separators go too
    try t.expectEqualStrings("Shop  elpmaxe.pohs", try plain(a, "Shop \u{202e}elpmaxe.pohs\u{202c}", 50));
    for ([_][]const u8{ "\u{200e}", "\u{200f}", "\u{061c}", "\u{202a}", "\u{202b}", "\u{202d}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{200b}", "\u{200d}", "\u{2060}", "\u{feff}", "\u{2028}", "\u{2029}" }) |mark| {
        const got = try plain(a, try std.mem.concat(a, u8, &.{ "a", mark, "b" }), 50);
        try t.expectEqualStrings("a b", got);
    }
    // other text is kept
    try t.expectEqualStrings("Café Łódź", try plain(a, "Café Łódź", 50));
}

test "a_cookie_of_a_parent_domain_of_the_requests_is_kept_never_a_public_suffix" {
    // a shop at www.shop.example keeps its login on .shop.example
    try t.expect(keepCookie(".shop.example", "www.shop.example"));
    try t.expect(keepCookie("shop.example", "www.shop.example"));
    try t.expect(keepCookie("b.shop.example", "a.b.shop.example"));
    try t.expect(keepCookie(".shop.co.uk", "www.shop.co.uk"));
    // a sibling, a suffix anyone registers under, a single label, an address
    try t.expect(!keepCookie("other.shop.example", "www.shop.example"));
    try t.expect(!keepCookie(".example", "www.shop.example"));
    try t.expect(!keepCookie(".co.uk", "shop.co.uk"));
    try t.expect(!keepCookie("co.uk", "www.shop.co.uk"));
    try t.expect(!keepCookie(".myshopify.com", "shop.myshopify.com"));
    try t.expect(!keepCookie(".github.io", "shop.github.io"));
    try t.expect(!keepCookie(".com", "shop.com"));
    try t.expect(!keepCookie("0.1", "10.0.0.1"));
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = jv.parse(a,
        \\{"cookies":[{"name":"login","value":"l-1","domain":".shop.example","path":"/"},
        \\{"name":"t","value":"x-2","domain":".example","path":"/"}]}
    ).?;
    var k = try cookiesFor(t.allocator, all, "www.shop.example");
    defer k.wipe(t.allocator);
    try t.expectEqual(1, k.n);
    try t.expect(std.mem.indexOf(u8, k.json, "l-1") != null and std.mem.indexOf(u8, k.json, "x-2") == null);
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
    } else {
        // Windows: an access list of the file's own, one entry, the owner's
        // (see util's an_owner_only_file_has_one_entry_of_its_own_windows)
        const text = try util.accessListText(a, try std.fs.path.join(a, &.{ dir, "handover", "r0a1b2c3d.json" }));
        errdefer std.debug.print("access list: {s}\n", .{text});
        try t.expect(std.mem.startsWith(u8, text, "D:P"));
        try t.expectEqual(1, std.mem.count(u8, text, "("));
        try t.expect(std.mem.indexOf(u8, text, "(A;;FA;;;") != null);
        for ([_][]const u8{ ";;;WD)", ";;;AU)", ";;;BU)", ";;;IU)", ";;;AC)" }) |wide| try t.expect(std.mem.indexOf(u8, text, wide) == null);
    }
    // not an id, or too much
    try t.expectError(error.BadId, writeHandover(t.io, a, dir, "../x", "[]"));
    const big = try a.alloc(u8, max_handover + 1);
    @memset(big, ' ');
    try t.expectError(error.TooLarge, writeHandover(t.io, a, dir, "r0a1b2c3d", big));
}

test "spendmcp_is_found_by_its_program_a_launchers_included_and_its_options_anywhere_after_it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sc = struct {
        fn of(cmd: []const u8) mcp.ServerConfig {
            return .{ .name = "shop", .command = cmd, .secrets = &.{}, .money = &.{} };
        }
    }.of;
    // through a launcher, by its path, with a version
    for ([_][]const u8{ "spendmcp serve", "/opt/bin/spendmcp --state s serve", "C:\\tools\\spendmcp.exe serve", "npx -y spendmcp@1 serve", "node /opt/spendmcp/main.js serve", "env SPENDMCP_STATE=s spendmcp serve" }) |cmd| {
        if (!isSpendmcp(a, sc(cmd))) {
            std.debug.print("not spendmcp: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "deskmcp", "npx -y notes-mcp", "spendmcpx serve", "my-spendmcp serve", "" }) |cmd| try t.expect(!isSpendmcp(a, sc(cmd)));
    // by its program only: spendmcp in another program's argument, or in a
    // path after the script a launcher runs, is no spendmcp
    for ([_][]const u8{ "kvmmcp --log C:\\logs\\spendmcp\\kv.log", "deskmcp --dir /home/me/spendmcp", "node /opt/kvm/index.js --log /var/spendmcp/x.log", "C:\\tools\\spendmcp\\kvmmcp.exe serve", "sh -c \"kvmmcp --log /var/spendmcp/x\"", "npx --yes kvmmcp --log /var/spendmcp/kv.log" }) |cmd| {
        if (isSpendmcp(a, sc(cmd))) {
            std.debug.print("spendmcp: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    // a shell's command string, and cmd's
    for ([_][]const u8{ "timeout 30 nohup spendmcp serve", "sh -c \"spendmcp --state s serve\"", "cmd /c spendmcp.exe serve", "cmd /c \"C:\\tools\\spendmcp.exe serve\"", "env A=1 B=2 spendmcp serve", "npx --yes @acme/spendmcp@2 serve", "npx --package spendmcp@2 spendmcp serve" }) |cmd| {
        if (!isSpendmcp(a, sc(cmd))) {
            std.debug.print("not spendmcp: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    // --state and --rules after serve count, as spendmcp reads them; the
    // last of each; a launcher's words kept before it
    const cwd = if (is_windows) "C:\\h\\mcp\\shop" else "/h/mcp/shop";
    const p = try placeOf(a, sc("npx -y spendmcp serve --state kept --rules r.ini --state later"), cwd, &.{});
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, "later" }), p.dir);
    try t.expectEqualStrings("npx|-y|spendmcp|--state|kept|--rules|r.ini|--state|later", try std.mem.join(a, "|", p.argv));
    // a --state before the program is the launcher's
    const q = try placeOf(a, sc("nice --state elsewhere spendmcp serve"), cwd, &.{});
    try t.expectEqualStrings(cwd, q.dir);
    try t.expectEqualStrings("nice|--state|elsewhere|spendmcp", try std.mem.join(a, "|", q.argv));
    // an option's value that names the package, the program after it:
    // the program is the word that runs
    const r = try placeOf(a, sc("npx --package spendmcp@2 spendmcp serve --state s"), cwd, &.{});
    try t.expectEqualStrings("npx|--package|spendmcp@2|spendmcp|--state|s", try std.mem.join(a, "|", r.argv));
    // an option's value that is the program (`npx --yes spendmcp`)
    const y = try placeOf(a, sc("npx --yes spendmcp serve"), cwd, &.{});
    try t.expectEqualStrings("npx|--yes|spendmcp", try std.mem.join(a, "|", y.argv));
}

test "cookies_are_handed_over_for_one_shop_never_for_a_name_many_sit_under" {
    for ([_][]const u8{ "shop.example", "www.shop.co.uk", "shop.co.uk", "127.0.0.1", "a.b.c.example" }) |d| try t.expect(handOverDomain(d));
    for ([_][]const u8{ "co.uk", "github.io", "myshopify.com", "com", "localhost", "", "uk" }) |d| try t.expect(!handOverDomain(d));
}

test "a_hand_over_never_taken_is_deleted_a_day_after_when_the_next_is_written_or_harness_starts" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ root, "st" });
    try writeHandover(t.io, a, dir, "r00000001", "[1]");
    try writeHandover(t.io, a, dir, "r00000002", "[2]");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "st/handover/.r00000003.json.ab", .data = "[3" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "st/handover/notes.txt", .data = "mine" });
    // two days old: the first, the half-written one, and the other file
    const old_ns: i96 = (@as(i96, util.nowMs(t.io)) - 2 * handover_keep_ms) * std.time.ns_per_ms;
    for ([_][]const u8{ "st/handover/r00000001.json", "st/handover/.r00000003.json.ab", "st/handover/notes.txt" }) |name| {
        var file = try tmp.dir.openFile(t.io, name, .{ .mode = .read_write });
        defer file.close(t.io);
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns } } });
    }
    try writeHandover(t.io, a, dir, "r00000004", "[4]");
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "st/handover/r00000001.json", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "st/handover/.r00000003.json.ab", .{}));
    // a day not over, the new one, a file not a hand-over's: kept
    _ = try tmp.dir.statFile(t.io, "st/handover/r00000002.json", .{});
    _ = try tmp.dir.statFile(t.io, "st/handover/r00000004.json", .{});
    _ = try tmp.dir.statFile(t.io, "st/handover/notes.txt", .{});
    // a lone one, with no hand-over after it: gone when harness starts
    // (`sweepAt`); a folder with none, or no folder: nothing happens
    {
        var file = try tmp.dir.openFile(t.io, "st/handover/r00000004.json", .{ .mode = .read_write });
        defer file.close(t.io);
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns } } });
    }
    sweepAt(t.io, dir);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "st/handover/r00000004.json", .{}));
    _ = try tmp.dir.statFile(t.io, "st/handover/r00000002.json", .{});
    _ = try tmp.dir.statFile(t.io, "st/handover/notes.txt", .{});
    sweepAt(t.io, try std.fs.path.join(a, &.{ root, "no-such-state" }));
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
    // the program and its --rules (checkout-status reads the rules)
    try t.expectEqual(3, p.argv.len);
    switch (try requestDomain(a, t.io, p, "r0a1b2c3d")) {
        .ok => |d| try t.expectEqualStrings("shop.example", d),
        .why => |w| {
            std.debug.print("{s}\n", .{w});
            return error.TestUnexpectedResult;
        },
    }
    try t.expectEqualStrings("--rules\nspend.ini\nstatus\nr0a1b2c3d\n--json\n", try tmp.dir.readFileAlloc(t.io, "mcp/spendmcp/spendmcp-args", a, .limited(256)));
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

test "spendmcp_is_asked_whether_a_checkout_window_is_open_and_only_a_definite_none_is_none" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prog = try testProgram(a, t.io, root, "spendmcp");
    const p = try placeOf(a, .{ .name = "spendmcp", .command = try std.fmt.allocPrint(a, "\"{s}\" --rules spend.ini serve", .{prog}), .secrets = &.{}, .money = &.{} }, root, try testVars(a));
    var why: []const u8 = "";
    try t.expectEqual(Window.none, spendWindow(t.io, a, p, &why));
    try t.expectEqualStrings("--rules\nspend.ini\ncheckout-status\n", try tmp.dir.readFileAlloc(t.io, "spendmcp-args", a, .limited(256)));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "checkout-status", .data = "open" });
    try t.expectEqual(Window.open, spendWindow(t.io, a, p, &why));
    // keygate couldn't tell: not taken as no window
    try tmp.dir.writeFile(t.io, .{ .sub_path = "checkout-status", .data = "spendmcp: keygate checkout status (keygate) ended with 1\n" });
    try t.expectEqual(Window.unsure, spendWindow(t.io, a, p, &why));
    try t.expect(std.mem.indexOf(u8, why, "ended with 3: spendmcp: keygate checkout status") != null);
    // a spendmcp that can't be run: the same
    const gone = Place{ .dir = root, .cwd = root, .argv = &.{try std.fs.path.join(a, &.{ root, "nothing" })} };
    try t.expectEqual(Window.unsure, spendWindow(t.io, a, gone, &why));
    try t.expect(std.mem.startsWith(u8, why, "spendmcp checkout-status could not be run"));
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
    // keygate knows a window is open but not its process: a bare `open`
    try tmp.dir.writeFile(t.io, .{ .sub_path = "checkout-open", .data = "" });
    try t.expect(checkoutOpen(t.io, a, prog, vars));
    // no keygate: no window
    try t.expect(!checkoutOpen(t.io, a, try std.fs.path.join(a, &.{ root, "nothing" }), vars));
    // found beside harness
    try t.expectEqualStrings(prog, findKeygate(t.io, a, root, "").?);
    try t.expect(findKeygate(t.io, a, "", "") == null);
}
