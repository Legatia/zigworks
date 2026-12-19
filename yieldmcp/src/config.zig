//! The yield file: the owner's goal and limits, which yieldmcp follows and
//! the model cannot change. An INI file:
//!
//!   [wallet]
//!   keygate = /path/to/keygate     ; keygate, which holds the key and signs (default: keygate, from PATH)
//!   wallet = yield                 ; required: the wallet's name in keygate (keygate wallet new NAME)
//!
//!   [solana]
//!   rpc = https://...              ; required; http only to 127.0.0.1, ::1 or localhost (a stand-in)
//!   commitment = confirmed         ; or finalized
//!
//!   [kamino]
//!   api = https://api.kamino.finance
//!   market = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF   ; the main market
//!   markets = ...                  ; more markets, higher_yield only
//!   vaults = no                    ; Earn vaults (default: no in lower_risk, yes in higher_yield)
//!
//!   [goal]
//!   goal = lower_risk              ; required: lower_risk or higher_yield
//!   autonomous = no                ; yes: moves are made without asking
//!   tokens = EPjF..., So11...      ; required: the mints the wallet may put to work
//!   max_share = 50%                ; and the other numbers of the design, each with its goal's default
//!   only = ...                     ; products allowed (wins over the market and vault rules)
//!   never = ...                    ; products refused
//!
//!   [record]
//!   log = yield.log.jsonl          ; required; relative: to this file
//!
//! The key is never in the file, nor anywhere yieldmcp can read it: keygate
//! holds it. A value that looks like a secret key is refused with its line. There is no setting for another address to send
//! money to: yieldmcp never sends money out of the wallet.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const alloc = @import("alloc.zig");

pub const main_market = "7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF";
pub const default_api = "https://api.kamino.finance";

pub const Commitment = enum { confirmed, finalized };

pub const Config = struct {
    /// keygate's program: a path, or a name looked up on PATH.
    keygate: []const u8 = "keygate",
    /// The wallet's name in keygate.
    wallet: []const u8 = "",
    rpc: []const u8 = "",
    commitment: Commitment = .confirmed,
    api: []const u8 = default_api,
    autonomous: bool = false,
    /// The most a compute unit may be priced at, in micro-lamports
    /// (at most `max_priority_cap`).
    max_priority_microlamports: u64 = 100_000,
    /// The most a transaction may pay in rent for new accounts, in lamports.
    rent_cap_lamports: u64 = 10_000_000,
    /// The goal, its numbers, the tokens, markets and products.
    rules: alloc.Rules = .{},
    log_path: []const u8 = "",
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

/// The highest max_priority_microlamports the file may set: ten times
/// keygate's default, far above what busy hours ask, and a sum a fee
/// estimate can count without overflowing. A higher one is a mistake.
pub const max_priority_cap: u64 = 10_000_000;

fn bad(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// ---- base58 (Solana addresses) ----

const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

fn digit58(ch: u8) ?u32 {
    return if (std.mem.indexOfScalar(u8, alphabet, ch)) |i| @intCast(i) else null;
}

/// `s` decoded into `buf`; null when it isn't base58 or doesn't fit.
pub fn base58Decode(buf: []u8, s: []const u8) ?[]u8 {
    if (s.len == 0) return null;
    var zeros: usize = 0;
    while (zeros < s.len and s[zeros] == '1') zeros += 1;
    // the number grows from the end of buf
    var len: usize = 0;
    for (s[zeros..]) |ch| {
        var carry: u32 = digit58(ch) orelse return null;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            const idx = buf.len - 1 - i;
            carry += @as(u32, buf[idx]) * 58;
            buf[idx] = @truncate(carry);
            carry >>= 8;
        }
        while (carry > 0) {
            if (len >= buf.len) return null;
            buf[buf.len - 1 - len] = @truncate(carry);
            len += 1;
            carry >>= 8;
        }
    }
    if (zeros + len > buf.len) return null;
    std.mem.copyForwards(u8, buf[zeros .. zeros + len], buf[buf.len - len ..]);
    @memset(buf[0..zeros], 0);
    return buf[0 .. zeros + len];
}

pub fn base58Encode(a: Allocator, bytes: []const u8) ![]u8 {
    var zeros: usize = 0;
    while (zeros < bytes.len and bytes[zeros] == 0) zeros += 1;
    // base 58 digits, least significant first
    const digits = try a.alloc(u8, bytes.len * 138 / 100 + 1);
    defer a.free(digits);
    var len: usize = 0;
    for (bytes[zeros..]) |b| {
        var carry: u32 = b;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            carry += @as(u32, digits[i]) << 8;
            digits[i] = @intCast(carry % 58);
            carry /= 58;
        }
        while (carry > 0) {
            digits[len] = @intCast(carry % 58);
            len += 1;
            carry /= 58;
        }
    }
    const out = try a.alloc(u8, zeros + len);
    @memset(out[0..zeros], '1');
    for (0..len) |i| out[zeros + i] = alphabet[digits[len - 1 - i]];
    return out;
}

/// A Solana address: base58 of exactly 32 bytes.
pub fn address(s: []const u8) ?[32]u8 {
    if (s.len < 32 or s.len > 44) return null;
    var buf: [32]u8 = undefined;
    const got = base58Decode(&buf, s) orelse return null;
    if (got.len != 32) return null;
    return buf;
}

/// Whether a value looks like a secret key as wallets export it: base58
/// of 64 bytes, a list of numbers ("[12,34,...]" as solana-keygen writes
/// it), or 32 or 64 bytes in hex.
pub fn looksSecret(v: []const u8) bool {
    if (std.mem.startsWith(u8, v, "[")) return true;
    if (v.len >= 80 and v.len <= 90) {
        var buf: [64]u8 = undefined;
        if (base58Decode(&buf, v)) |got| if (got.len == 64) return true;
    }
    if (v.len == 64 or v.len == 128) {
        for (v) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    return false;
}

// ---- values ----

/// An address a request may be sent to: https, or http to this computer
/// itself (a stand-in), its host exactly 127.0.0.1, ::1 or localhost. The
/// whole host is compared: http://localhost.example.com is another
/// computer.
pub fn safeUrl(v: []const u8) bool {
    if (std.mem.indexOfAny(u8, v, "?# \t") != null) return false;
    if (std.mem.startsWith(u8, v, "https://")) {
        const rest = v["https://".len..];
        const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        return host.len > 0 and std.mem.indexOfScalar(u8, host, '@') == null;
    }
    if (!std.mem.startsWith(u8, v, "http://")) return false;
    const rest = v["http://".len..];
    var host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
    if (std.mem.indexOfScalar(u8, host, '@') != null) return false;
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        if (close + 1 < host.len and host[close + 1] != ':') return false;
        host = host[1..close];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| host = host[0..colon];
    return eql(host, "127.0.0.1") or eql(host, "::1") or eql(host, "localhost");
}

/// A plain decimal: digits, at most one point, nothing else.
fn plainDecimal(v: []const u8) ?f64 {
    if (v.len == 0 or v.len > 30) return null;
    var dots: usize = 0;
    var digits: usize = 0;
    for (v) |c| {
        if (c == '.') dots += 1 else if (std.ascii.isDigit(c)) digits += 1 else return null;
    }
    if (dots > 1 or digits == 0) return null;
    const f = std.fmt.parseFloat(f64, v) catch return null;
    return if (std.math.isFinite(f)) f else null;
}

/// A share of the whole: 0.5 or 50%, from 0 to 1.
fn fraction(v: []const u8) ?f64 {
    if (std.mem.endsWith(u8, v, "%")) {
        const n = plainDecimal(std.mem.trimEnd(u8, v[0 .. v.len - 1], " ")) orelse return null;
        return if (n <= 100) n / 100 else null;
    }
    const n = plainDecimal(v) orelse return null;
    return if (n <= 1) n else null;
}

/// SOL written as a decimal, in lamports, exactly (at most 9 decimals).
pub fn lamports(v: []const u8) ?u64 {
    _ = plainDecimal(v) orelse return null;
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse v.len;
    const whole = v[0..dot];
    const frac = if (dot < v.len) v[dot + 1 ..] else "";
    if (frac.len > 9) return null;
    var n: u64 = 0;
    for (whole) |c| {
        n = std.math.mul(u64, n, 10) catch return null;
        n = std.math.add(u64, n, c - '0') catch return null;
    }
    n = std.math.mul(u64, n, 1_000_000_000) catch return null;
    var f: u64 = 0;
    for (0..9) |i| f = f * 10 + if (i < frac.len) frac[i] - '0' else 0;
    return std.math.add(u64, n, f) catch null;
}

fn yesNo(v: []const u8) ?bool {
    if (eql(v, "yes")) return true;
    if (eql(v, "no")) return false;
    return null;
}

/// A comma-separated list of addresses, each checked.
fn addresses(a: Allocator, diag: *Diag, e: ini.Entry) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, e.value, ',');
    while (it.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len == 0) continue;
        if (address(v) == null) return bad(diag, e.line, try std.fmt.allocPrint(a, "{s}: {s} isn't an address (base58 of 32 bytes)", .{ e.key, v }));
        for (list.items) |x| if (eql(x, v)) return bad(diag, e.line, try std.fmt.allocPrint(a, "{s}: {s} is named twice", .{ e.key, v }));
        try list.append(a, v);
    }
    return list.items;
}

/// The numbers of [goal], as written; null: the goal's default.
const Numbers = struct {
    max_share: ?f64 = null,
    min_tvl_usd: ?f64 = null,
    enter_utilization: ?f64 = null,
    leave_utilization: ?f64 = null,
    min_buffer: ?f64 = null,
    apy_window: ?alloc.Window = null,
    horizon_days: ?u32 = null,
    min_gain_usd: ?f64 = null,
    min_gain_share: ?f64 = null,
    moves_per_day: ?u32 = null,
    max_move_usd: ?f64 = null,
    keep_sol: ?u64 = null,
};

const known = [_]struct { section: []const u8, keys: []const []const u8 }{
    .{ .section = "wallet", .keys = &.{ "keygate", "wallet", "key_env" } },
    .{ .section = "solana", .keys = &.{ "rpc", "commitment" } },
    .{ .section = "kamino", .keys = &.{ "api", "market", "markets", "vaults" } },
    .{ .section = "goal", .keys = &.{ "goal", "autonomous", "tokens", "max_share", "min_tvl_usd", "enter_utilization", "leave_utilization", "min_buffer", "apy_window", "horizon_days", "min_gain_usd", "min_gain_share", "moves_per_day", "max_move_usd", "keep_sol", "max_priority_microlamports", "rent_cap_lamports", "only", "never" } },
    .{ .section = "record", .keys = &.{"log"} },
};

const secret_names = [_][]const u8{ "key", "secret", "secret_key", "private_key", "privkey", "seed", "keypair", "mnemonic", "phrase" };

const secret_msg = "this looks like a secret key: a key is never written in the file. keygate makes and keeps the wallet's key (keygate wallet new NAME), and [wallet] wallet names it";

pub fn parse(a: Allocator, text: []const u8, diag: *Diag) !Config {
    var bad_line: usize = 0;
    const entries = ini.parse(a, text, &bad_line) catch return bad(diag, bad_line, "not a [section] or a key = value line");
    var c: Config = .{};
    var n: Numbers = .{};
    var goal: ?alloc.Goal = null;
    var vaults: ?bool = null;
    var tokens: []const []const u8 = &.{};
    var markets: []const []const u8 = &.{};
    var markets_line: usize = 0;
    var only: []const []const u8 = &.{};
    var never: []const []const u8 = &.{};
    var never_line: usize = 0;
    var market: []const u8 = main_market;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;

    for (entries) |e| {
        // a secret is refused before anything else is said about the line
        for (secret_names) |s| if (std.ascii.eqlIgnoreCase(e.key, s)) return bad(diag, e.line, secret_msg);
        if (looksSecret(e.value)) return bad(diag, e.line, secret_msg);

        const sec = for (known) |k| {
            if (eql(k.section, e.section)) break k;
        } else return bad(diag, e.line, try std.fmt.allocPrint(a, "no section [{s}]: the file has [wallet], [solana], [kamino], [goal] and [record]", .{e.section}));
        if (e.name.len > 0) return bad(diag, e.line, try std.fmt.allocPrint(a, "[{s}] takes no name", .{e.section}));
        for (sec.keys) |k| {
            if (eql(k, e.key)) break;
        } else return bad(diag, e.line, try std.fmt.allocPrint(a, "[{s}] has no setting {s}", .{ e.section, e.key }));
        const full = try std.fmt.allocPrint(a, "{s}.{s}", .{ e.section, e.key });
        if (seen.get(full)) |first| return bad(diag, e.line, try std.fmt.allocPrint(a, "{s} is given twice (first on line {d})", .{ e.key, first }));
        try seen.put(a, full, e.line);

        const k = e.key;
        const v = e.value;
        if (eql(k, "key_env")) {
            return bad(diag, e.line, "key_env is no longer read: keygate holds the wallet's key and signs. Run keygate wallet new NAME, then set keygate = (its path) and wallet = NAME in [wallet]");
        } else if (eql(k, "keygate")) {
            if (v.len == 0 or std.mem.indexOfAny(u8, v, "\r\n\x00") != null) return bad(diag, e.line, "keygate is the path to keygate's program, or its name on PATH");
            c.keygate = v;
        } else if (eql(k, "wallet")) {
            if (!walletName(v)) return bad(diag, e.line, "wallet is keygate's name for the wallet: a-z, 0-9, - and _, at most 57");
            c.wallet = v;
        } else if (eql(k, "rpc") or eql(k, "api")) {
            if (!safeUrl(v)) return bad(diag, e.line, try std.fmt.allocPrint(a, "{s} is https://..., or http:// to this computer only (127.0.0.1, ::1 or localhost)", .{k}));
            if (eql(k, "rpc")) c.rpc = v else c.api = std.mem.trimEnd(u8, v, "/");
        } else if (eql(k, "commitment")) {
            c.commitment = std.meta.stringToEnum(Commitment, v) orelse return bad(diag, e.line, "commitment is confirmed or finalized");
        } else if (eql(k, "market")) {
            if (address(v) == null) return bad(diag, e.line, "market is a lending market's address (base58 of 32 bytes)");
            market = v;
        } else if (eql(k, "markets")) {
            markets = try addresses(a, diag, e);
            markets_line = e.line;
        } else if (eql(k, "vaults")) {
            vaults = yesNo(v) orelse return bad(diag, e.line, "vaults is yes or no");
        } else if (eql(k, "goal")) {
            goal = std.meta.stringToEnum(alloc.Goal, v) orelse return bad(diag, e.line, "goal is lower_risk or higher_yield");
        } else if (eql(k, "autonomous")) {
            c.autonomous = yesNo(v) orelse return bad(diag, e.line, "autonomous is yes or no");
        } else if (eql(k, "tokens")) {
            tokens = try addresses(a, diag, e);
            if (tokens.len == 0) return bad(diag, e.line, "tokens names at least one token's mint address");
        } else if (eql(k, "only")) {
            only = try addresses(a, diag, e);
        } else if (eql(k, "never")) {
            never = try addresses(a, diag, e);
            never_line = e.line;
        } else if (eql(k, "max_share")) {
            const f = fraction(v) orelse return bad(diag, e.line, "max_share is a share above 0 and at most 1, as 0.5 or 50%");
            if (f <= 0) return bad(diag, e.line, "max_share is a share above 0 and at most 1, as 0.5 or 50%");
            n.max_share = f;
        } else if (eql(k, "enter_utilization") or eql(k, "leave_utilization")) {
            const f = fraction(v) orelse return bad(diag, e.line, try std.fmt.allocPrint(a, "{s} is a share above 0 and at most 1, as 0.8 or 80%", .{k}));
            if (f <= 0) return bad(diag, e.line, try std.fmt.allocPrint(a, "{s} is a share above 0 and at most 1, as 0.8 or 80%", .{k}));
            if (eql(k, "enter_utilization")) n.enter_utilization = f else n.leave_utilization = f;
        } else if (eql(k, "min_buffer")) {
            const f = fraction(v) orelse return bad(diag, e.line, "min_buffer is a share from 0 to below 1, as 0.05 or 5%");
            if (f >= 1) return bad(diag, e.line, "min_buffer is a share from 0 to below 1, as 0.05 or 5%");
            n.min_buffer = f;
        } else if (eql(k, "min_gain_share")) {
            n.min_gain_share = fraction(v) orelse return bad(diag, e.line, "min_gain_share is a share from 0 to 1, as 0.1 or 10%");
        } else if (eql(k, "min_tvl_usd") or eql(k, "min_gain_usd") or eql(k, "max_move_usd")) {
            const f = plainDecimal(v) orelse return bad(diag, e.line, try std.fmt.allocPrint(a, "{s} is an amount in US dollars, as 1.00 (digits and a point)", .{k}));
            if (eql(k, "min_tvl_usd")) n.min_tvl_usd = f else if (eql(k, "min_gain_usd")) n.min_gain_usd = f else n.max_move_usd = f;
        } else if (eql(k, "apy_window")) {
            n.apy_window = if (eql(v, "7d")) .d7 else if (eql(v, "30d")) .d30 else return bad(diag, e.line, "apy_window is 7d or 30d");
        } else if (eql(k, "horizon_days")) {
            const d = std.fmt.parseInt(u32, v, 10) catch 0;
            if (d < 1 or d > 365) return bad(diag, e.line, "horizon_days is a whole number of days, 1 to 365");
            n.horizon_days = d;
        } else if (eql(k, "moves_per_day")) {
            const m = std.fmt.parseInt(u32, v, 10) catch return bad(diag, e.line, "moves_per_day is a whole number of transactions, 0 to 1000");
            if (m > 1000) return bad(diag, e.line, "moves_per_day is a whole number of transactions, 0 to 1000");
            n.moves_per_day = m;
        } else if (eql(k, "keep_sol")) {
            n.keep_sol = lamports(v) orelse return bad(diag, e.line, "keep_sol is an amount of SOL, as 0.05 (at most 9 decimals)");
        } else if (eql(k, "max_priority_microlamports")) {
            const why = "max_priority_microlamports is at most 10000000 micro-lamports per compute unit (10 lamports a unit: 0.004 SOL for a 400,000-unit move), a whole number";
            const p = std.fmt.parseInt(u64, v, 10) catch return bad(diag, e.line, why);
            if (p > max_priority_cap) return bad(diag, e.line, why);
            c.max_priority_microlamports = p;
        } else if (eql(k, "rent_cap_lamports")) {
            c.rent_cap_lamports = std.fmt.parseInt(u64, v, 10) catch return bad(diag, e.line, "rent_cap_lamports is a whole number of lamports");
        } else if (eql(k, "log")) {
            if (v.len == 0) return bad(diag, e.line, "log is a file's name");
            c.log_path = v;
        } else unreachable;
    }

    const g = goal orelse return bad(diag, 0, "[goal] goal is missing: lower_risk or higher_yield");
    if (tokens.len == 0) return bad(diag, 0, "[goal] tokens is missing: the mint addresses of the tokens the wallet may put to work");
    if (c.rpc.len == 0) return bad(diag, 0, "[solana] rpc is missing: the Solana RPC's address (https://...)");
    if (c.log_path.len == 0) return bad(diag, 0, "[record] log is missing: the file the record is kept in (the day's moves are counted from it)");
    if (c.wallet.len == 0) return bad(diag, 0, "[wallet] wallet is missing: the wallet's name in keygate, which holds its key (keygate wallet new NAME)");
    if (g == .lower_risk and markets.len > 0) return bad(diag, markets_line, "markets is for goal = higher_yield: lower_risk keeps to the main market");
    for (markets) |m| if (eql(m, market)) return bad(diag, markets_line, "markets names the main market again: it is always allowed");
    for (never) |x| for (only) |y| if (eql(x, y)) return bad(diag, never_line, try std.fmt.allocPrint(a, "{s} is in both only and never", .{x}));

    var r = alloc.Rules.defaults(g);
    r.main_market = market;
    r.markets = markets;
    r.vaults = vaults orelse (g == .higher_yield);
    r.tokens = tokens;
    r.only = only;
    r.never = never;
    if (n.max_share) |x| r.max_share = x;
    if (n.min_tvl_usd) |x| r.min_tvl_usd = x;
    if (n.enter_utilization) |x| r.enter_utilization = x;
    if (n.leave_utilization) |x| r.leave_utilization = x;
    if (n.min_buffer) |x| r.min_buffer = x;
    if (n.apy_window) |x| r.apy_window = x;
    if (n.horizon_days) |x| r.horizon_days = x;
    if (n.min_gain_usd) |x| r.min_gain_usd = x;
    if (n.min_gain_share) |x| r.min_gain_share = x;
    if (n.moves_per_day) |x| r.moves_per_day = x;
    if (n.max_move_usd) |x| r.max_move_usd = x;
    if (n.keep_sol) |x| r.keep_sol_lamports = x;
    if (r.enter_utilization > r.leave_utilization) {
        const line = seen.get("goal.enter_utilization") orelse seen.get("goal.leave_utilization") orelse 0;
        return bad(diag, line, try std.fmt.allocPrint(a, "enter_utilization ({d:.2}) is above leave_utilization ({d:.2}): money would be moved in and straight out again", .{ r.enter_utilization, r.leave_utilization }));
    }
    c.rules = r;
    return c;
}

/// A wallet's name as keygate takes it.
fn walletName(v: []const u8) bool {
    if (v.len == 0 or v.len > 57) return false;
    for (v) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// The file read, with the log's path made relative to the file's folder.
pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, text, diag);
    if (!std.fs.path.isAbsolute(c.log_path)) {
        const dir = std.fs.path.dirname(path) orelse ".";
        c.log_path = try std.fs.path.join(a, &.{ dir, c.log_path });
    }
    return c;
}

// ---- tests ----

const t = std.testing;

const usdc = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const sol = "So11111111111111111111111111111111111111112";

fn minimal(a: Allocator, extra_goal: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\[solana]
        \\rpc = https://rpc.example.com
        \\[goal]
        \\goal = lower_risk
        \\tokens = {s}, {s}
        \\{s}
        \\[record]
        \\log = yield.log.jsonl
        \\[wallet]
        \\wallet = yield
        \\
    , .{ usdc, sol, extra_goal });
}

// Known answers: Solana's System Program id is 32 zero bytes
// (https://github.com/anza-xyz/solana-sdk/blob/master/sdk-ids/src/lib.rs,
// system_program); "Hello World!" and the 0x0000287fb4cd case are the base58
// draft's examples (https://datatracker.ietf.org/doc/html/draft-msporny-base58-03).
test "base58_known_answers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zero: [32]u8 = @splat(0);
    const system = address("11111111111111111111111111111111").?;
    try t.expectEqualSlices(u8, &zero, &system);
    try t.expectEqualStrings("2NEpo7TZRRrLZSi2U", try base58Encode(a, "Hello World!"));
    try t.expectEqualStrings("11233QC4", try base58Encode(a, &.{ 0, 0, 0x28, 0x7f, 0xb4, 0xcd }));
    var buf: [16]u8 = undefined;
    try t.expectEqualSlices(u8, "Hello World!", base58Decode(&buf, "2NEpo7TZRRrLZSi2U").?);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0x28, 0x7f, 0xb4, 0xcd }, base58Decode(&buf, "11233QC4").?);
    // round trip of an address, and what isn't one
    const m = address(sol).?;
    try t.expectEqualStrings(sol, try base58Encode(a, &m));
    try t.expect(address("0OIl1111111111111111111111111111") == null);
    try t.expect(address("1111111111111111111111111111111") == null);
    try t.expect(address("") == null);
    var small: [2]u8 = undefined;
    try t.expect(base58Decode(&small, "2NEpo7TZRRrLZSi2U") == null);
}

test "a_minimal_file_takes_the_goals_defaults" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const c = try parse(a, try minimal(a, ""), &d);
    try t.expectEqualStrings("keygate", c.keygate);
    try t.expectEqualStrings("yield", c.wallet);
    try t.expectEqualStrings(default_api, c.api);
    try t.expect(c.commitment == .confirmed and !c.autonomous);
    try t.expect(c.rules.goal == .lower_risk and !c.rules.vaults);
    try t.expectEqual(@as(f64, 0.5), c.rules.max_share);
    try t.expectEqual(@as(f64, 50_000_000), c.rules.min_tvl_usd);
    try t.expectEqual(@as(f64, 0.8), c.rules.enter_utilization);
    try t.expectEqual(@as(f64, 0.9), c.rules.leave_utilization);
    try t.expectEqual(@as(f64, 0.05), c.rules.min_buffer);
    try t.expect(c.rules.apy_window == .d30);
    try t.expectEqual(@as(u32, 7), c.rules.horizon_days);
    try t.expectEqual(@as(f64, 1.0), c.rules.min_gain_usd);
    try t.expectEqual(@as(f64, 0.1), c.rules.min_gain_share);
    try t.expectEqual(@as(u32, 4), c.rules.moves_per_day);
    try t.expectEqual(@as(f64, 0), c.rules.max_move_usd);
    try t.expectEqual(@as(u64, 50_000_000), c.rules.keep_sol_lamports);
    try t.expectEqual(@as(u64, 100_000), c.max_priority_microlamports);
    try t.expectEqual(@as(u64, 10_000_000), c.rent_cap_lamports);
    try t.expectEqualStrings(main_market, c.rules.main_market);
    try t.expectEqual(@as(usize, 2), c.rules.tokens.len);
    try t.expectEqualStrings(sol, c.rules.tokens[1]);

    const h = try parse(a, try std.mem.replaceOwned(u8, a, try minimal(a, ""), "lower_risk", "higher_yield"), &d);
    try t.expect(h.rules.vaults and h.rules.apy_window == .d7);
    try t.expectEqual(@as(f64, 1.0), h.rules.max_share);
    try t.expectEqual(@as(f64, 5_000_000), h.rules.min_tvl_usd);
    try t.expectEqual(@as(f64, 0.92), h.rules.enter_utilization);
    try t.expectEqual(@as(f64, 0.97), h.rules.leave_utilization);
    try t.expectEqual(@as(f64, 0.02), h.rules.min_buffer);
}

test "every_setting_is_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    // a program address, not a market's
    const extra_market = "KvauGMspG5k6rtzrqqn7WNn3oZdyKqLKwK2XWQ8FLjd";
    const text = try std.fmt.allocPrint(a,
        \\[wallet]
        \\keygate = /opt/keygate/keygate
        \\wallet = money-1
        \\[solana]
        \\rpc = http://127.0.0.1:8899
        \\commitment = finalized
        \\[kamino]
        \\api = http://localhost:9000/
        \\markets = {s}
        \\vaults = no
        \\[goal]
        \\goal = higher_yield
        \\autonomous = yes
        \\tokens = {s}
        \\max_share = 60%
        \\min_tvl_usd = 1000000
        \\enter_utilization = 0.85
        \\leave_utilization = 95%
        \\min_buffer = 3%
        \\apy_window = 30d
        \\horizon_days = 14
        \\min_gain_usd = 0.5
        \\min_gain_share = 0.2
        \\moves_per_day = 2
        \\max_move_usd = 1000
        \\keep_sol = 0.1
        \\max_priority_microlamports = 10000000
        \\rent_cap_lamports = 3000000
        \\only = {s}
        \\never = {s}
        \\[record]
        \\log = /var/yield.jsonl
        \\
    , .{ extra_market, usdc, sol, usdc });
    const c = try parse(a, text, &d);
    try t.expectEqualStrings("/opt/keygate/keygate", c.keygate);
    try t.expectEqualStrings("money-1", c.wallet);
    try t.expect(c.commitment == .finalized and c.autonomous);
    try t.expectEqualStrings("http://localhost:9000", c.api);
    try t.expect(!c.rules.vaults and c.rules.goal == .higher_yield);
    try t.expectEqual(@as(usize, 1), c.rules.markets.len);
    try t.expectEqual(@as(f64, 0.6), c.rules.max_share);
    try t.expectEqual(@as(f64, 0.85), c.rules.enter_utilization);
    try t.expectEqual(@as(f64, 0.95), c.rules.leave_utilization);
    try t.expectEqual(@as(f64, 0.03), c.rules.min_buffer);
    try t.expect(c.rules.apy_window == .d30);
    try t.expectEqual(@as(u32, 14), c.rules.horizon_days);
    try t.expectEqual(@as(f64, 0.2), c.rules.min_gain_share);
    try t.expectEqual(@as(u32, 2), c.rules.moves_per_day);
    try t.expectEqual(@as(f64, 1000), c.rules.max_move_usd);
    try t.expectEqual(@as(u64, 100_000_000), c.rules.keep_sol_lamports);
    // (the highest the file may set is taken)
    try t.expectEqual(@as(u64, 10_000_000), c.max_priority_microlamports);
    try t.expectEqual(@as(u64, 3_000_000), c.rent_cap_lamports);
    try t.expectEqualStrings(sol, c.rules.only[0]);
    try t.expectEqualStrings(usdc, c.rules.never[0]);
    try t.expectEqualStrings("/var/yield.jsonl", c.log_path);
}

test "what_the_file_cant_say_is_refused_with_its_line" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const cases = [_]struct { extra: []const u8, says: []const u8 }{
        .{ .extra = "max_share = 0", .says = "max_share" },
        .{ .extra = "max_share = 150%", .says = "max_share" },
        .{ .extra = "max_share = nan", .says = "max_share" },
        .{ .extra = "enter_utilization = -0.1", .says = "enter_utilization" },
        .{ .extra = "leave_utilization = 1e-1", .says = "leave_utilization" },
        .{ .extra = "min_buffer = 1", .says = "min_buffer" },
        .{ .extra = "min_tvl_usd = lots", .says = "min_tvl_usd" },
        .{ .extra = "min_gain_usd = -1", .says = "min_gain_usd" },
        .{ .extra = "max_move_usd = inf", .says = "max_move_usd" },
        .{ .extra = "apy_window = 14d", .says = "apy_window" },
        .{ .extra = "horizon_days = 0", .says = "horizon_days" },
        .{ .extra = "moves_per_day = many", .says = "moves_per_day" },
        .{ .extra = "keep_sol = 0.0000000001", .says = "keep_sol" },
        .{ .extra = "max_priority_microlamports = -5", .says = "max_priority_microlamports" },
        .{ .extra = "max_priority_microlamports = 10000001", .says = "max_priority_microlamports is at most 10000000" },
        .{ .extra = "max_priority_microlamports = 18446744073709551615", .says = "max_priority_microlamports is at most 10000000" },
        .{ .extra = "rent_cap_lamports = 1.5", .says = "rent_cap_lamports" },
        .{ .extra = "autonomous = maybe", .says = "autonomous" },
        .{ .extra = "goal = max_profit", .says = "goal is" },
        .{ .extra = "only = notanaddress", .says = "only" },
        .{ .extra = "colour = blue", .says = "no setting colour" },
        .{ .extra = "enter_utilization = 95%", .says = "above leave_utilization" },
        .{ .extra = "[kamino]\nmarkets = " ++ sol, .says = "higher_yield" },
        .{ .extra = "only = " ++ usdc ++ "\nnever = " ++ usdc, .says = "both only and never" },
        .{ .extra = "goal = higher_yield", .says = "twice" },
    };
    for (cases) |cs| {
        const text = try minimal(a, cs.extra);
        try t.expectError(error.BadConfig, parse(a, text, &d));
        if (std.mem.indexOf(u8, d.what, cs.says) == null) {
            std.debug.print("{s}: said {s}\n", .{ cs.extra, d.what });
            return error.TestUnexpectedResult;
        }
        try t.expect(d.line == 6 or d.line == 7 or std.mem.indexOf(u8, d.what, "above leave") != null);
    }
    // the line of a misplaced setting, and an unknown section
    try t.expectError(error.BadConfig, parse(a, "[solana]\nrpc = https://x.example\ngoal = lower_risk\n", &d));
    try t.expectEqual(@as(usize, 3), d.line);
    try t.expectError(error.BadConfig, parse(a, "[money]\nx = 1\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "no section [money]") != null);
    // no address to send money to: yieldmcp never sends money out of the wallet
    try t.expectError(error.BadConfig, parse(a, "[wallet]\nowner_address = " ++ sol ++ "\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "[wallet] has no setting owner_address") != null);
    try t.expectError(error.BadConfig, parse(a, "[goal]\nno equals\n", &d));
    try t.expectEqual(@as(usize, 2), d.line);
    // what is required
    try t.expectError(error.BadConfig, parse(a, "[goal]\ngoal = lower_risk\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "tokens is missing") != null);
    try t.expectError(error.BadConfig, parse(a, "[goal]\ntokens = " ++ usdc ++ "\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "goal is missing") != null);
    try t.expectError(error.BadConfig, parse(a, "[goal]\ngoal = lower_risk\ntokens = " ++ usdc ++ "\n[record]\nlog = x\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "rpc is missing") != null);
    try t.expectError(error.BadConfig, parse(a, "[goal]\ngoal = lower_risk\ntokens = " ++ usdc ++ "\n[solana]\nrpc = https://x.example\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "log is missing") != null);
    try t.expectError(error.BadConfig, parse(a, "[goal]\ngoal = lower_risk\ntokens = " ++ usdc ++ "\n[solana]\nrpc = https://x.example\n[record]\nlog = x\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "[wallet] wallet is missing") != null and std.mem.indexOf(u8, d.what, "keygate wallet new") != null);
}

test "the_key_is_keygates_and_key_env_says_so" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    try t.expectError(error.BadConfig, parse(a, "[wallet]\nkey_env = YIELD_KEY\n", &d));
    try t.expectEqual(@as(usize, 2), d.line);
    try t.expect(std.mem.indexOf(u8, d.what, "keygate wallet new") != null);
    try t.expectError(error.BadConfig, parse(a, "[wallet]\nwallet = Bad Name\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "wallet is keygate's name") != null);
    try t.expectError(error.BadConfig, parse(a, "[wallet]\nkeygate =\n", &d));
    try t.expect(std.mem.indexOf(u8, d.what, "keygate is") != null);
}

test "addresses_requests_go_to" {
    for ([_][]const u8{ "https://api.kamino.finance", "https://api.kamino.finance/", "http://127.0.0.1:8899", "http://localhost", "http://[::1]:9000/x" }) |ok| try t.expect(safeUrl(ok));
    for ([_][]const u8{ "http://api.kamino.finance", "http://localhost.example.com", "http://127.0.0.1.example.com:80", "http://localhost@example.com", "https://user@example.com", "http://127.0.0.10", "http://[::1].example.com", "https://", "ftp://127.0.0.1", "https://x.example/?a=1", "127.0.0.1:8899" }) |no| try t.expect(!safeUrl(no));
}

test "a_secret_written_in_the_file_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    // a test key from a fixed seed; never a wallet's
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i * 7 + 3);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const secret58 = try base58Encode(a, &kp.secret_key.toBytes());
    const seed_hex = try a.dupe(u8, &std.fmt.bytesToHex(seed, .lower));
    var nums: std.ArrayList(u8) = .empty;
    try nums.append(a, '[');
    for (kp.secret_key.toBytes(), 0..) |b, i| try nums.print(a, "{s}{d}", .{ if (i > 0) "," else "", b });
    try nums.append(a, ']');
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "[kamino]\nmarket = {s}\n", .{secret58}),
        try std.fmt.allocPrint(a, "[wallet]\nkey_env = {s}\n", .{secret58}),
        try std.fmt.allocPrint(a, "[wallet]\nkey = {s}\n", .{seed_hex}),
        try std.fmt.allocPrint(a, "[wallet]\nprivate_key = x\n", .{}),
        try std.fmt.allocPrint(a, "[goal]\nonly = {s}\n", .{nums.items}),
        try std.fmt.allocPrint(a, "[wallet]\nkey_env = {s}\n", .{try std.ascii.allocUpperString(a, seed_hex)}),
    }) |text| {
        try t.expectError(error.BadConfig, parse(a, text, &d));
        try t.expect(std.mem.indexOf(u8, d.what, "secret key") != null);
        try t.expectEqual(@as(usize, 2), d.line);
        // the message never repeats the value
        try t.expect(std.mem.indexOf(u8, d.what, secret58) == null);
    }
    // a public address is not taken for a secret
    try t.expect(!looksSecret(try base58Encode(a, &kp.public_key.toBytes())));
    try t.expect(!looksSecret("YIELD_KEY"));
}

test "keep_sol_in_lamports_exactly" {
    try t.expectEqual(@as(u64, 50_000_000), lamports("0.05").?);
    try t.expectEqual(@as(u64, 1), lamports("0.000000001").?);
    try t.expectEqual(@as(u64, 2_000_000_000), lamports("2").?);
    try t.expect(lamports("1.0000000001") == null);
    try t.expect(lamports("99999999999999999999") == null);
    try t.expect(lamports("") == null and lamports(".") == null and lamports("1.2.3") == null);
}

test "the_log_is_beside_the_file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "yield.ini", .data = try minimal(a, "") });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var d: Diag = .{};
    const c = try load(a, t.io, try std.fs.path.join(a, &.{ dir, "yield.ini" }), &d);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ dir, "yield.log.jsonl" }), c.log_path);
    try t.expectError(error.BadConfig, load(a, t.io, try std.fs.path.join(a, &.{ dir, "none.ini" }), &d));
}
