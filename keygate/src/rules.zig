//! The rules file: which secret may be sent where, and how.
//!
//!     [github]
//!     upstream = https://api.github.com
//!     header = Authorization: Bearer {secret}
//!     allow = GET /repos/me/scratch/
//!     allow = POST /repos/me/scratch/issues
//!     expires = 2026-12-01
//!     env = GITHUB_TOKEN
//!
//! Nothing is allowed that no `allow` line names.
//!
//! A wallet keygate holds (`keygate wallet new NAME`) has a section of its
//! own, which says what `keygate wallet sign NAME` may sign:
//!
//!     [wallet:yield]
//!     chain = solana
//!     rpc = https://api.mainnet-beta.solana.com
//!     markets = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF
//!     vaults = HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E
//!     mints = any
//!     max_cu_price = 1000000
//!     rent_cap = 20000000
//!     per_day = 8
//!     expires = 2027-06-30
//!
//! A card keygate holds (`keygate card add NAME`) has one too, which says
//! which checkouts `keygate checkout` may open with it:
//!
//!     [card:shop]
//!     payees = shop.example, other.example
//!     max_per_payment = 100 EUR, 120 USD
//!     per_month = 300 EUR, 360 USD
//!     providers = js.stripe.com, pay.example
//!     expires = 2027-06-30
//!
//! `providers` is optional: the payment providers' hosts that may hold the
//! card's fields; it replaces checkout's built-in list.
//!
//! One optional section says where the Chrome `keygate checkout` opens is,
//! when it is not at a standard install path (an absolute path only; it is
//! never looked for on PATH):
//!
//!     [checkout]
//!     chrome = /opt/google/chrome/chrome
const std = @import("std");
const Pubkey = @import("wallet").solana.Pubkey;
const wallet_rpc = @import("wallet").rpc;

pub const Upstream = struct {
    https: bool,
    host: []const u8,
    port: u16,
    /// Put in front of every forwarded path: "" or "/api".
    base: []const u8,
};

pub const Allow = struct {
    /// null: any method.
    method: ?[]const u8,
    prefix: []const u8,
};

pub const Rule = struct {
    name: []const u8,
    upstream: Upstream,
    header_name: []const u8,
    /// Contains "{secret}" once.
    header_value: []const u8,
    allows: []const Allow,
    /// Seconds since 1970, UTC; null: never.
    expires: ?i64 = null,
    /// Variable name for `keygate run`; null: KEYGATE_<NAME>.
    env: ?[]const u8 = null,

    pub const Decision = enum { ok, expired, not_allowed };

    pub fn permits(r: Rule, method: []const u8, path: []const u8, now: i64) Decision {
        if (r.expires) |e| if (now >= e) return .expired;
        for (r.allows) |a| {
            if (a.method) |m| if (!std.mem.eql(u8, m, method)) continue;
            if (prefixMatch(a.prefix, path)) return .ok;
        }
        return .not_allowed;
    }
};

/// "/repos/me" matches "/repos/me" and "/repos/me/x", not "/repos/meow".
fn prefixMatch(prefix: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    return prefix[prefix.len - 1] == '/' or path[prefix.len] == '/';
}

/// The path part of a request target, or null when it could mean a
/// different path to the upstream than it seems to here: "..", "//",
/// backslashes, encoded slashes or dots, control bytes.
pub fn cleanPath(target: []const u8) ?[]const u8 {
    const end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
    const path = target[0..end];
    if (path.len == 0 or path[0] != '/') return null;
    if (std.mem.indexOf(u8, path, "//") != null) return null;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return null;
    for (path) |c| if (c <= ' ' or c >= 0x7f) return null;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '%')) |p| : (i = p + 1) {
        if (p + 2 >= path.len) return null;
        const code = std.fmt.parseInt(u8, path[p + 1 .. p + 3], 16) catch return null;
        if (code == '/' or code == '.' or code == '\\' or code == '%' or code < ' ') return null;
    }
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return null;
    return path;
}

/// Kamino's main lending market: what a wallet's `markets` is by default.
pub const main_market = Pubkey.comptimeParse("7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF");

/// A wallet's key is stored as "wallet-NAME", whose length the store's
/// names bound.
pub const wallet_prefix = "wallet-";
pub const max_wallet_name = 64 - wallet_prefix.len;

pub const Wallet = struct {
    name: []const u8,
    /// The RPC lookup tables are read from and transactions simulated on.
    rpc: []const u8,
    /// Kamino lending markets deposits and withdrawals may be made in;
    /// null: any.
    markets: ?[]const Pubkey,
    /// Kamino Earn vaults; null: any (only when written). Anyone can make
    /// a vault, so with no `vaults` line no vault deposit is signed.
    vaults: ?[]const Pubkey = &.{},
    /// Tokens; null: any.
    mints: ?[]const Pubkey = null,
    /// The highest compute-unit price, micro-lamports.
    max_cu_price: u64 = 1_000_000,
    /// The most lamports of new-account rent a transaction may pay.
    rent_cap: u64 = 20_000_000,
    /// Signatures a UTC day.
    per_day: u32 = 8,
    /// Seconds since 1970, UTC; null: never.
    expires: ?i64 = null,

    /// Whether `list` (null: any) has `k`.
    pub fn allows(list: ?[]const Pubkey, k: Pubkey) bool {
        const l = list orelse return true;
        for (l) |x| if (x.eql(k)) return true;
        return false;
    }
};

/// A card is stored as "card-NAME", whose length the store's names bound.
pub const card_prefix = "card-";
pub const max_card_name = 64 - card_prefix.len;

/// The highest max_cu_price a wallet's section may set (micro-lamports a
/// compute unit): ten times the default, as yieldmcp's own cap.
pub const max_cu_price_cap: u64 = 10_000_000;

/// An amount in a currency's minor units (cents; yen for JPY).
pub const Money = struct { currency: [3]u8, minor: u64 };

/// The currencies keygate and spendmcp take, with their number of
/// decimals (ISO 4217's exponent).
const currencies = [_]struct { code: *const [3]u8, decimals: u8 }{
    .{ .code = "EUR", .decimals = 2 }, .{ .code = "USD", .decimals = 2 },
    .{ .code = "GBP", .decimals = 2 }, .{ .code = "PLN", .decimals = 2 },
    .{ .code = "CHF", .decimals = 2 }, .{ .code = "CZK", .decimals = 2 },
    .{ .code = "SEK", .decimals = 2 }, .{ .code = "NOK", .decimals = 2 },
    .{ .code = "DKK", .decimals = 2 }, .{ .code = "HUF", .decimals = 2 },
    .{ .code = "RON", .decimals = 2 }, .{ .code = "BGN", .decimals = 2 },
    .{ .code = "JPY", .decimals = 0 }, .{ .code = "CAD", .decimals = 2 },
    .{ .code = "AUD", .decimals = 2 },
};

/// The currency's decimals; null for one keygate doesn't take.
pub fn decimals(currency: [3]u8) ?u8 {
    for (currencies) |c| if (std.mem.eql(u8, c.code, &currency)) return c.decimals;
    return null;
}

/// "42", "42.5", "42.50" in `currency`'s minor units. Null for anything
/// else: zero, a sign, spaces, an exponent, a comma, more decimals than
/// the currency has, more than a u64 holds, or a currency keygate doesn't take.
pub fn parseAmount(text: []const u8, currency: [3]u8) ?u64 {
    const places = decimals(currency) orelse return null;
    const dot = std.mem.indexOfScalar(u8, text, '.');
    const whole = text[0 .. dot orelse text.len];
    const frac = if (dot) |d| text[d + 1 ..] else "";
    if (whole.len == 0 or (dot != null and frac.len == 0) or frac.len > places) return null;
    for (whole) |c| if (!std.ascii.isDigit(c)) return null;
    for (frac) |c| if (!std.ascii.isDigit(c)) return null;
    var n: u64 = 0;
    for (whole) |c| n = std.math.add(u64, std.math.mul(u64, n, 10) catch return null, c - '0') catch return null;
    for (0..places) |i| {
        const digit: u64 = if (i < frac.len) frac[i] - '0' else 0;
        n = std.math.add(u64, std.math.mul(u64, n, 10) catch return null, digit) catch return null;
    }
    return if (n == 0) null else n;
}

pub const Card = struct {
    name: []const u8,
    /// The shops' domains; null: any.
    payees: ?[]const []const u8,
    /// Per currency; a request in a currency not here is refused.
    max_per_payment: []const Money,
    /// The checkouts opened in a calendar month (UTC), per currency; the
    /// same currencies as max_per_payment.
    per_month: []const Money,
    /// Seconds since 1970, UTC; null: never.
    expires: ?i64 = null,
    /// The payment providers' hosts that may receive the card; null: the
    /// built-in list (checkout/check.zig's default_providers).
    providers: ?[]const []const u8 = null,
};

pub const Rules = struct {
    /// The API keys' sections.
    keys: []const Rule,
    wallets: []const Wallet,
    cards: []const Card,
    /// `[checkout] chrome`: an absolute path; null: the standard ones.
    chrome: ?[]const u8 = null,
};

pub const Result = union(enum) {
    ok: Rules,
    err: struct { line: usize, msg: []const u8 },
};

pub fn validWalletName(s: []const u8) bool {
    return s.len <= max_wallet_name and validName(s);
}

/// "wallet-NAME": the name a wallet's key has in the store.
pub fn storeName(buf: *[64]u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, wallet_prefix ++ "{s}", .{name}) catch unreachable;
}

/// Whether a store name is a wallet's (an API key's may not be).
pub fn isWalletStoreName(s: []const u8) bool {
    return std.mem.startsWith(u8, s, wallet_prefix);
}

pub fn validCardName(s: []const u8) bool {
    return s.len <= max_card_name and validName(s);
}

/// "card-NAME": the name a card has in the store.
pub fn cardStoreName(buf: *[64]u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, card_prefix ++ "{s}", .{name}) catch unreachable;
}

/// Whether a store name is a card's (an API key's may not be).
pub fn isCardStoreName(s: []const u8) bool {
    return std.mem.startsWith(u8, s, card_prefix);
}

/// Parses a rules file. Results point into `text` and `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Result {
    var rules: std.ArrayList(Rule) = .empty;
    var wallets: std.ArrayList(Wallet) = .empty;
    var cards: std.ArrayList(Card) = .empty;
    var allows: std.ArrayList(Allow) = .empty;
    var cur: ?union(enum) { key: Draft, wallet: WalletDraft, card: CardDraft, checkout } = null;
    var chrome: ?[]const u8 = null;
    var seen_checkout = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (cur) |c| switch (c) {
                .key => |d| if (try finish(arena, d, &allows, &rules)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
                .wallet => |d| if (try finishWallet(arena, d, &wallets)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
                .card => |d| if (try finishCard(arena, d, &cards)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
                .checkout => {},
            };
            if (line[line.len - 1] != ']') return bad(n, "a section is written [name]");
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.eql(u8, name, "checkout")) {
                if (seen_checkout) return bad(n, "[checkout] is given twice");
                seen_checkout = true;
                cur = .checkout;
                continue;
            }
            if (std.mem.startsWith(u8, name, "wallet:")) {
                const w = name["wallet:".len..];
                if (!validName(w)) return bad(n, "a wallet's name uses a-z, 0-9, - and _");
                if (w.len > max_wallet_name) return bad(n, "a wallet's name is at most 57 characters");
                for (wallets.items) |x| if (std.mem.eql(u8, x.name, w)) return bad(n, "this wallet already has a section");
                cur = .{ .wallet = .{ .name = w, .line = n } };
                continue;
            }
            if (std.mem.startsWith(u8, name, "card:")) {
                const cn = name["card:".len..];
                if (!validName(cn)) return bad(n, "a card's name uses a-z, 0-9, - and _");
                if (cn.len > max_card_name) return bad(n, "a card's name is at most 59 characters");
                for (cards.items) |x| if (std.mem.eql(u8, x.name, cn)) return bad(n, "this card already has a section");
                cur = .{ .card = .{ .name = cn, .line = n } };
                continue;
            }
            if (!validName(name)) return bad(n, "secret names use a-z, 0-9, - and _");
            if (isWalletStoreName(name)) return bad(n, "names starting with wallet- are kept for wallets' keys; a wallet's section is [wallet:NAME]");
            if (isCardStoreName(name)) return bad(n, "names starting with card- are kept for cards; a card's section is [card:NAME]");
            for (rules.items) |r| if (std.mem.eql(u8, r.name, name)) return bad(n, "this secret already has a section");
            cur = .{ .key = .{ .name = name, .line = n } };
            continue;
        }
        const c = if (cur) |*c| c else return bad(n, "a line before the first [name]");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return bad(n, "expected key = value");
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        switch (c.*) {
            .wallet => |*w| if (try walletLine(arena, w, key, val)) |msg| return bad(n, msg),
            .key => |*d| if (try keyLine(arena, d, &allows, key, val)) |msg| return bad(n, msg),
            .card => |*d| if (try cardLine(arena, d, key, val)) |msg| return bad(n, msg),
            .checkout => {
                if (!std.mem.eql(u8, key, "chrome")) return bad(n, "[checkout] takes chrome = /absolute/path");
                if (chrome != null) return bad(n, "chrome is given twice");
                if (!std.fs.path.isAbsolute(val)) return bad(n, "chrome is an absolute path (it is never looked for on PATH)");
                chrome = val;
            },
        }
    }
    if (cur) |c| switch (c) {
        .key => |d| if (try finish(arena, d, &allows, &rules)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
        .wallet => |d| if (try finishWallet(arena, d, &wallets)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
        .card => |d| if (try finishCard(arena, d, &cards)) |msg| return .{ .err = .{ .line = d.line, .msg = msg } },
        .checkout => {},
    };
    return .{ .ok = .{ .keys = try rules.toOwnedSlice(arena), .wallets = try wallets.toOwnedSlice(arena), .cards = try cards.toOwnedSlice(arena), .chrome = chrome } };
}

/// One line of an API key's section; the complaint, or null.
fn keyLine(arena: std.mem.Allocator, d: *Draft, allows: *std.ArrayList(Allow), key: []const u8, val: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.mem.eql(u8, key, "upstream")) {
        if (d.upstream != null) return "upstream is given twice";
        d.upstream = parseUpstream(val) orelse return "upstream is https://host[:port][/path]; http:// only for this machine";
    } else if (std.mem.eql(u8, key, "header")) {
        if (d.header_name != null) return "header is given twice";
        const colon = std.mem.indexOfScalar(u8, val, ':') orelse return "header is Name: value with {secret} in it";
        const hn = std.mem.trim(u8, val[0..colon], " \t");
        const hv = std.mem.trim(u8, val[colon + 1 ..], " \t");
        if (!validToken(hn)) return "not a header name";
        if (std.mem.count(u8, hv, "{secret}") != 1) return "the header value needs {secret} exactly once";
        d.header_name = hn;
        d.header_value = hv;
    } else if (std.mem.eql(u8, key, "allow")) {
        const sp = std.mem.indexOfAny(u8, val, " \t") orelse return "allow is METHOD /path-prefix";
        const m = val[0..sp];
        const p = std.mem.trim(u8, val[sp..], " \t");
        if (!std.mem.eql(u8, m, "*") and !validMethod(m)) return "method is GET, POST, ... or *";
        if (cleanPath(p) == null or std.mem.indexOfAny(u8, p, "?#") != null) return "the path prefix starts with / and has no .., // or encoded / and .";
        if (d.first_allow == null) d.first_allow = allows.items.len;
        if (d.first_allow.? + d.allow_count != allows.items.len) return "allow lines of one secret go together";
        try allows.append(arena, .{ .method = if (std.mem.eql(u8, m, "*")) null else m, .prefix = p });
        d.allow_count += 1;
    } else if (std.mem.eql(u8, key, "expires")) {
        if (d.expires != null) return "expires is given twice";
        d.expires = parseTime(val) orelse return "expires is YYYY-MM-DD or YYYY-MM-DDTHH:MMZ (UTC)";
    } else if (std.mem.eql(u8, key, "env")) {
        if (d.env != null) return "env is given twice";
        if (!validEnv(val)) return "env is a variable name: A-Z, 0-9, _";
        d.env = val;
    } else return "unknown key; known: upstream, header, allow, expires, env";
    return null;
}

const WalletDraft = struct {
    name: []const u8,
    line: usize,
    chain: bool = false,
    rpc: ?[]const u8 = null,
    markets: ?List = null,
    vaults: ?List = null,
    mints: ?List = null,
    max_cu_price: ?u64 = null,
    rent_cap: ?u64 = null,
    per_day: ?u32 = null,
    expires: ?i64 = null,

    /// A list as written: null is `any`.
    const List = struct { keys: ?[]const Pubkey };
};

/// One line of a wallet's section; the complaint, or null.
fn walletLine(arena: std.mem.Allocator, w: *WalletDraft, key: []const u8, val: []const u8) error{OutOfMemory}!?[]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, key, "chain")) {
        if (w.chain) return "chain is given twice";
        if (!eql(u8, val, "solana")) return "chain is solana, the only one keygate signs for";
        w.chain = true;
    } else if (eql(u8, key, "rpc")) {
        if (w.rpc != null) return "rpc is given twice";
        const split = wallet_rpc.splitUrl(val) orelse return "rpc is https://host[:port][/path][?query]; http:// only for this machine";
        if (parseUpstream(split.base) == null) return "rpc is https://host[:port][/path][?query]; http:// only for this machine";
        w.rpc = val;
    } else if (eql(u8, key, "markets") or eql(u8, key, "vaults") or eql(u8, key, "mints")) {
        const slot = if (eql(u8, key, "markets")) &w.markets else if (eql(u8, key, "vaults")) &w.vaults else &w.mints;
        if (slot.* != null) return try std.fmt.allocPrint(arena, "{s} is given twice", .{key});
        slot.* = (try keyList(arena, val)) orelse return try std.fmt.allocPrint(arena, "{s} is addresses (base58, separated by commas), or any; each once", .{key});
    } else if (eql(u8, key, "max_cu_price") or eql(u8, key, "rent_cap")) {
        const slot = if (eql(u8, key, "max_cu_price")) &w.max_cu_price else &w.rent_cap;
        if (slot.* != null) return try std.fmt.allocPrint(arena, "{s} is given twice", .{key});
        slot.* = std.fmt.parseInt(u64, val, 10) catch return if (eql(u8, key, "rent_cap")) "rent_cap is a whole number of lamports" else "max_cu_price is a whole number of micro-lamports";
        // ten times the default; 10 lamports a compute unit is 0.004 SOL
        // for a 400,000-unit transaction, so a higher value is a typing slip
        if (slot == &w.max_cu_price and slot.*.? > max_cu_price_cap) return "max_cu_price is at most 10000000 micro-lamports (10 lamports a compute unit)";
    } else if (eql(u8, key, "per_day")) {
        if (w.per_day != null) return "per_day is given twice";
        w.per_day = std.fmt.parseInt(u32, val, 10) catch return "per_day is a whole number of signatures a day (UTC)";
    } else if (eql(u8, key, "expires")) {
        if (w.expires != null) return "expires is given twice";
        w.expires = parseTime(val) orelse return "expires is YYYY-MM-DD or YYYY-MM-DDTHH:MMZ (UTC)";
    } else return "unknown key; known in a wallet's section: chain, rpc, markets, vaults, mints, max_cu_price, rent_cap, per_day, expires";
    return null;
}

/// "any", or addresses separated by commas, each once; null: neither.
fn keyList(arena: std.mem.Allocator, val: []const u8) error{OutOfMemory}!?WalletDraft.List {
    if (std.mem.eql(u8, val, "any")) return .{ .keys = null };
    var keys: std.ArrayList(Pubkey) = .empty;
    var it = std.mem.splitScalar(u8, val, ',');
    while (it.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        const k = Pubkey.parse(v) catch return null;
        for (keys.items) |x| if (x.eql(k)) return null;
        try keys.append(arena, k);
    }
    if (keys.items.len == 0) return null;
    return .{ .keys = keys.items };
}

fn finishWallet(arena: std.mem.Allocator, d: WalletDraft, wallets: *std.ArrayList(Wallet)) !?[]const u8 {
    if (!d.chain) return "this wallet's chain is missing: chain = solana";
    const r = d.rpc orelse return "this wallet's rpc is missing: the RPC keygate reads lookup tables from and simulates on";
    var w: Wallet = .{ .name = d.name, .rpc = r, .markets = &.{main_market}, .vaults = &.{} };
    if (d.markets) |m| w.markets = m.keys;
    if (d.vaults) |v| w.vaults = v.keys;
    if (d.mints) |m| w.mints = m.keys;
    if (d.max_cu_price) |x| w.max_cu_price = x;
    if (d.rent_cap) |x| w.rent_cap = x;
    if (d.per_day) |x| w.per_day = x;
    w.expires = d.expires;
    try wallets.append(arena, w);
    return null;
}

const CardDraft = struct {
    name: []const u8,
    line: usize,
    /// The inner null is `any`.
    payees: ??[]const []const u8 = null,
    max_per_payment: ?[]const Money = null,
    per_month: ?[]const Money = null,
    expires: ?i64 = null,
    providers: ?[]const []const u8 = null,
};

/// One line of a card's section; the complaint, or null.
fn cardLine(arena: std.mem.Allocator, c: *CardDraft, key: []const u8, val: []const u8) error{OutOfMemory}!?[]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, key, "payees")) {
        if (c.payees != null) return "payees is given twice";
        c.payees = (try payeeList(arena, val)) orelse return "payees is the shops' domains (shop.example), separated by commas, each once; or any";
    } else if (eql(u8, key, "max_per_payment") or eql(u8, key, "per_month")) {
        const slot = if (eql(u8, key, "max_per_payment")) &c.max_per_payment else &c.per_month;
        if (slot.* != null) return try std.fmt.allocPrint(arena, "{s} is given twice", .{key});
        slot.* = (try moneyList(arena, val)) orelse return try std.fmt.allocPrint(arena, "{s} is amounts with their currency, separated by commas, each currency once (100 EUR, 120 USD); an amount above 0 with no more decimals than its currency has; currencies: EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD", .{key});
    } else if (eql(u8, key, "providers")) {
        if (c.providers != null) return "providers is given twice";
        const list = if (eql(u8, val, "any")) null else try payeeList(arena, val);
        c.providers = (list orelse return "providers is the payment providers' hosts (js.stripe.com), separated by commas, each once") orelse unreachable;
    } else if (eql(u8, key, "expires")) {
        if (c.expires != null) return "expires is given twice";
        c.expires = parseTime(val) orelse return "expires is YYYY-MM-DD or YYYY-MM-DDTHH:MMZ (UTC)";
    } else return "unknown key; known in a card's section: payees, max_per_payment, per_month, providers, expires";
    return null;
}

/// "any" (the inner null), or domains separated by commas, each once;
/// null: neither.
fn payeeList(arena: std.mem.Allocator, val: []const u8) error{OutOfMemory}!??[]const []const u8 {
    if (std.mem.eql(u8, val, "any")) return @as(?[]const []const u8, null);
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, val, ',');
    while (it.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t");
        if (!validDomain(d)) return null;
        for (out.items) |x| if (std.mem.eql(u8, x, d)) return null;
        try out.append(arena, d);
    }
    if (out.items.len == 0) return null;
    return out.items;
}

/// "shop.example": lowercase labels of a-z, 0-9 and -, at least two.
fn validDomain(d: []const u8) bool {
    if (d.len == 0 or d.len > 253) return false;
    var labels: usize = 0;
    var it = std.mem.splitScalar(u8, d, '.');
    while (it.next()) |l| {
        if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
        labels += 1;
    }
    return labels >= 2;
}

/// "100 EUR, 120 USD", each currency once; null: not that.
fn moneyList(arena: std.mem.Allocator, val: []const u8) error{OutOfMemory}!?[]const Money {
    var out: std.ArrayList(Money) = .empty;
    var it = std.mem.splitScalar(u8, val, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        const sp = std.mem.lastIndexOfAny(u8, item, " \t") orelse return null;
        const code = item[sp + 1 ..];
        if (code.len != 3) return null;
        const m: Money = .{ .currency = code[0..3].*, .minor = parseAmount(std.mem.trim(u8, item[0..sp], " \t"), code[0..3].*) orelse return null };
        for (out.items) |x| if (std.mem.eql(u8, &x.currency, &m.currency)) return null;
        try out.append(arena, m);
    }
    return out.items;
}

fn hasCurrency(list: []const Money, currency: [3]u8) bool {
    for (list) |m| if (std.mem.eql(u8, &m.currency, &currency)) return true;
    return false;
}

fn finishCard(arena: std.mem.Allocator, d: CardDraft, cards: *std.ArrayList(Card)) !?[]const u8 {
    const payees = d.payees orelse return "this card's payees is missing: the shops' domains, or any";
    const one = d.max_per_payment orelse return "this card's max_per_payment is missing: the most one checkout may be, per currency (100 EUR, 120 USD)";
    const month = d.per_month orelse return "this card's per_month is missing: the most its checkouts may add up to in a month, per currency (300 EUR, 360 USD)";
    for (one) |m| if (!hasCurrency(month, m.currency))
        return try std.fmt.allocPrint(arena, "{s} is in max_per_payment but not in per_month: each currency needs both", .{&m.currency});
    for (month) |m| if (!hasCurrency(one, m.currency))
        return try std.fmt.allocPrint(arena, "{s} is in per_month but not in max_per_payment: each currency needs both", .{&m.currency});
    try cards.append(arena, .{ .name = d.name, .payees = payees, .max_per_payment = one, .per_month = month, .expires = d.expires, .providers = d.providers });
    return null;
}

const Draft = struct {
    name: []const u8,
    line: usize,
    upstream: ?Upstream = null,
    header_name: ?[]const u8 = null,
    header_value: []const u8 = "",
    first_allow: ?usize = null,
    allow_count: usize = 0,
    expires: ?i64 = null,
    env: ?[]const u8 = null,
};

fn finish(arena: std.mem.Allocator, d: Draft, allows: *std.ArrayList(Allow), rules: *std.ArrayList(Rule)) !?[]const u8 {
    const up = d.upstream orelse return "this secret has no upstream";
    const hn = d.header_name orelse return "this secret has no header";
    const first = d.first_allow orelse return "this secret has no allow line, so nothing could use it";
    try rules.append(arena, .{
        .name = d.name,
        .upstream = up,
        .header_name = hn,
        .header_value = d.header_value,
        .allows = allows.items[first..][0..d.allow_count],
        .expires = d.expires,
        .env = d.env,
    });
    return null;
}

fn bad(line: usize, msg: []const u8) Result {
    return .{ .err = .{ .line = line, .msg = msg } };
}

fn stripComment(line: []const u8) []const u8 {
    const s = std.mem.trimStart(u8, line, " \t");
    return if (s.len > 0 and s[0] == '#') "" else line;
}

pub fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

fn validToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

fn validMethod(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isUpper(c)) return false;
    return true;
}

fn validEnv(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

pub fn isLoopback(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "::1");
}

fn parseUpstream(url: []const u8) ?Upstream {
    var rest = url;
    var https = true;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest[8..];
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        https = false;
        rest = rest[7..];
    } else return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    var host = rest[0..slash];
    var base = rest[slash..];
    while (std.mem.endsWith(u8, base, "/")) base = base[0 .. base.len - 1];
    if (base.len > 0 and (cleanPath(base) == null or std.mem.indexOfAny(u8, base, "?#") != null)) return null;
    var port: u16 = if (https) 443 else 80;
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return null;
        const after = host[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port = std.fmt.parseInt(u16, after[1..], 10) catch return null;
        }
        host = host[1..close];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| {
        port = std.fmt.parseInt(u16, host[c + 1 ..], 10) catch return null;
        host = host[0..c];
    }
    if (host.len == 0 or port == 0) return null;
    for (host) |c| if (c <= ' ' or c == '@' or c >= 0x7f) return null;
    if (!https and !isLoopback(host)) return null;
    return .{ .https = https, .host = host, .port = port, .base = base };
}

/// "2026-12-01" (midnight UTC) or "2026-12-01T18:30Z" / "...T18:30:05Z".
pub fn parseTime(s: []const u8) ?i64 {
    if (s.len < 10 or s[4] != '-' or s[7] != '-') return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31) return null;
    var secs: i64 = 0;
    if (s.len > 10) {
        const tm = s[10..];
        if (tm[0] != 'T' or tm[tm.len - 1] != 'Z') return null;
        const hms = tm[1 .. tm.len - 1];
        if (hms.len != 5 and hms.len != 8) return null;
        if (hms[2] != ':') return null;
        const h = std.fmt.parseInt(u8, hms[0..2], 10) catch return null;
        const mi = std.fmt.parseInt(u8, hms[3..5], 10) catch return null;
        var sec: u8 = 0;
        if (hms.len == 8) {
            if (hms[5] != ':') return null;
            sec = std.fmt.parseInt(u8, hms[6..8], 10) catch return null;
        }
        if (h > 23 or mi > 59 or sec > 59) return null;
        secs = @as(i64, h) * 3600 + @as(i64, mi) * 60 + sec;
    }
    return daysFromCivil(y, mo, d) * 86400 + secs;
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
fn daysFromCivil(y0: i64, m: u8, d: u8) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const t = std.testing;

// ---- wallets ----

const wallet_sample =
    \\[github]
    \\upstream = https://api.github.com
    \\header = Authorization: Bearer {secret}
    \\allow = GET /repos/
    \\
    \\[wallet:yield]
    \\chain = solana
    \\rpc = https://api.mainnet-beta.solana.com
    \\
    \\[wallet:all-of-it]
    \\chain = solana
    \\rpc = http://127.0.0.1:8899/rpc?x=1
    \\markets = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF, DxXdAyU3kCjnyggvHmY5nAwg5cRbbmdyX3npfDMjjMek
    \\vaults = HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E
    \\mints = EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v
    \\max_cu_price = 5000
    \\rent_cap = 3000000
    \\per_day = 2
    \\expires = 2026-12-01
    \\
    \\[wallet:open]
    \\chain = solana
    \\rpc = https://rpc.example.com
    \\markets = any
    \\vaults = any
    \\mints = any
;

test "wallet sections are read beside API-key sections, with their defaults" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try parse(arena.allocator(), wallet_sample)).ok;
    try t.expectEqual(1, r.keys.len);
    try t.expectEqualStrings("github", r.keys[0].name);
    try t.expectEqual(3, r.wallets.len);
    const y = r.wallets[0];
    try t.expectEqualStrings("yield", y.name);
    try t.expectEqualStrings("https://api.mainnet-beta.solana.com", y.rpc);
    // the main market only, no vault (vaults are made by anyone), any mint
    try t.expectEqual(1, y.markets.?.len);
    try t.expect(y.markets.?[0].eql(main_market));
    try t.expectEqual(0, y.vaults.?.len);
    try t.expect(!Wallet.allows(y.vaults, main_market));
    try t.expect(y.mints == null);
    try t.expectEqual(1_000_000, y.max_cu_price);
    try t.expectEqual(20_000_000, y.rent_cap);
    try t.expectEqual(8, y.per_day);
    try t.expectEqual(null, y.expires);
    const all = r.wallets[1];
    try t.expectEqualStrings("all-of-it", all.name);
    try t.expectEqualStrings("http://127.0.0.1:8899/rpc?x=1", all.rpc);
    try t.expectEqual(2, all.markets.?.len);
    try t.expectEqual(1, all.vaults.?.len);
    try t.expectEqual(1, all.mints.?.len);
    try t.expectEqual(5000, all.max_cu_price);
    try t.expectEqual(3_000_000, all.rent_cap);
    try t.expectEqual(2, all.per_day);
    try t.expectEqual(1796083200, all.expires.?);
    const open = r.wallets[2];
    try t.expect(open.markets == null and open.vaults == null and open.mints == null);
    try t.expect(Wallet.allows(open.markets, main_market));
    try t.expect(Wallet.allows(y.markets, main_market));
    try t.expect(!Wallet.allows(y.markets, all.markets.?[1]));
}

test "a file of wallets only has no API keys" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try parse(arena.allocator(), "[wallet:yield]\nchain = solana\nrpc = https://x.example\n")).ok;
    try t.expectEqual(0, r.keys.len);
    try t.expectEqual(1, r.wallets.len);
}

test "what a wallet section can't say is refused with its line" {
    const head = "[wallet:w]\nchain = solana\nrpc = https://x.example\n";
    try expectErr("[wallet:w]\nchain = solana\n", 1, "rpc is missing");
    try expectErr("[wallet:w]\nrpc = https://x.example\n", 1, "chain is missing");
    try expectErr("[wallet:w]\nchain = ethereum\n", 2, "chain is solana");
    try expectErr("[wallet:w]\nrpc = http://rpc.example.com\n", 2, "only for this machine");
    try expectErr("[wallet:w]\nrpc = ftp://x\n", 2, "rpc is");
    try expectErr(head ++ "markets = nope\n", 4, "markets");
    try expectErr(head ++ "markets =\n", 4, "markets");
    try expectErr(head ++ "vaults = any, 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF\n", 4, "vaults");
    try expectErr(head ++ "mints = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF, 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF\n", 4, "each once");
    try expectErr(head ++ "max_cu_price = lots\n", 4, "max_cu_price");
    try expectErr(head ++ "max_cu_price = 10000001\n", 4, "at most 10000000");
    try expectErr(head ++ "rent_cap = -1\n", 4, "rent_cap");
    try expectErr(head ++ "per_day = 1.5\n", 4, "per_day");
    try expectErr(head ++ "expires = soon\n", 4, "expires");
    try expectErr(head ++ "allow = GET /\n", 4, "unknown key");
    try expectErr(head ++ "rpc = https://y.example\n", 4, "twice");
    try expectErr(head ++ "[wallet:w]\n", 4, "already");
    try expectErr("[wallet:Bad Name]\n", 1, "a wallet's name");
    try expectErr("[wallet:]\n", 1, "a wallet's name");
    const long: [58]u8 = @splat('a');
    try expectErr("[wallet:" ++ long ++ "]\n", 1, "at most 57");
    // an API key's section may not take a wallet's store name
    try expectErr("[wallet-yield]\nupstream = https://x.io\n", 1, "[wallet:NAME]");
}

test "a wallet's name fits the store's names" {
    var buf: [64]u8 = undefined;
    const as: [max_wallet_name + 1]u8 = @splat('a');
    try t.expectEqualStrings("wallet-yield", storeName(&buf, "yield"));
    try t.expect(validName(storeName(&buf, as[0..max_wallet_name])));
    try t.expect(validWalletName(as[0..max_wallet_name]));
    try t.expect(!validWalletName(&as));
    try t.expect(isWalletStoreName("wallet-yield"));
    try t.expect(!isWalletStoreName("github"));
}

// ---- cards ----

const card_sample =
    \\[card:shop]
    \\payees = shop.example, other.example
    \\max_per_payment = 100 EUR, 120 USD
    \\per_month = 300 EUR, 360 USD
    \\expires = 2027-06-30
    \\
;

fn ccy(s: *const [3]u8) [3]u8 {
    return s.*;
}

test "a card's providers replace the built-in list" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try parse(arena.allocator(), card_sample ++ "providers = js.stripe.com, pay.example\n")).ok;
    try t.expectEqual(2, r.cards[0].providers.?.len);
    try t.expectEqualStrings("pay.example", r.cards[0].providers.?[1]);
    const r0 = (try parse(arena.allocator(), card_sample)).ok;
    try t.expect(r0.cards[0].providers == null);
    try expectErr(card_sample ++ "providers = any\n", 6, "providers");
    try expectErr(card_sample ++ "providers = a.example, a.example\n", 6, "providers");
    try expectErr(card_sample ++ "providers = x.example\nproviders = y.example\n", 7, "twice");
}

test "[checkout] chrome is an absolute path, given once" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const abs = if (@import("builtin").os.tag == .windows) "C:\\Chrome\\chrome.exe" else "/opt/chrome/chrome";
    const r = (try parse(a, card_sample ++ "[checkout]\nchrome = " ++ abs ++ "\n")).ok;
    try t.expectEqualStrings(abs, r.chrome.?);
    try t.expectEqual(null, (try parse(a, card_sample)).ok.chrome);
    for ([_][]const u8{
        "[checkout]\nchrome = chromium\n",
        "[checkout]\nchrome = bin/chromium\n",
        "[checkout]\nchrome = " ++ abs ++ "\nchrome = " ++ abs ++ "\n",
        "[checkout]\nbrowser = " ++ abs ++ "\n",
        "[checkout]\n[checkout]\n",
    }) |bad_text| try t.expect(try parse(a, bad_text) == .err);
}

test "card sections parse with per-currency limits" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try parse(arena.allocator(), card_sample)).ok;
    try t.expectEqual(0, r.keys.len);
    try t.expectEqual(0, r.wallets.len);
    try t.expectEqual(1, r.cards.len);
    const c = r.cards[0];
    try t.expectEqualStrings("shop", c.name);
    try t.expectEqual(2, c.payees.?.len);
    try t.expectEqualStrings("shop.example", c.payees.?[0]);
    try t.expectEqualStrings("other.example", c.payees.?[1]);
    try t.expectEqual(2, c.max_per_payment.len);
    try t.expectEqual(Money{ .currency = ccy("EUR"), .minor = 10000 }, c.max_per_payment[0]);
    try t.expectEqual(Money{ .currency = ccy("USD"), .minor = 12000 }, c.max_per_payment[1]);
    try t.expectEqual(2, c.per_month.len);
    try t.expectEqual(Money{ .currency = ccy("EUR"), .minor = 30000 }, c.per_month[0]);
    try t.expectEqual(Money{ .currency = ccy("USD"), .minor = 36000 }, c.per_month[1]);
    try t.expectEqual(parseTime("2027-06-30").?, c.expires.?);
    // beside the other sections, and `any`
    const all = wallet_sample ++ "\n" ++ card_sample ++ "[card:open]\npayees = any\nmax_per_payment = 5000 JPY\nper_month = 20000 JPY\n";
    const r2 = (try parse(arena.allocator(), all)).ok;
    try t.expectEqual(1, r2.keys.len);
    try t.expectEqual(3, r2.wallets.len);
    try t.expectEqual(2, r2.cards.len);
    const o = r2.cards[1];
    try t.expectEqualStrings("open", o.name);
    try t.expect(o.payees == null);
    try t.expectEqual(Money{ .currency = ccy("JPY"), .minor = 5000 }, o.max_per_payment[0]);
    try t.expectEqual(null, o.expires);
}

test "a card section without max_per_payment, or with a currency only in per_month, is an error" {
    const p = "[card:c]\npayees = any\n";
    try expectErr(p ++ "per_month = 300 EUR\n", 1, "max_per_payment is missing");
    try expectErr("[card:c]\nmax_per_payment = 100 EUR\nper_month = 300 EUR\n", 1, "payees is missing");
    try expectErr(p ++ "max_per_payment = 100 EUR\n", 1, "per_month is missing");
    try expectErr(p ++ "max_per_payment = 100 EUR\nper_month = 300 EUR, 360 USD\n", 1, "USD");
    try expectErr(p ++ "max_per_payment = 100 EUR, 120 USD\nper_month = 300 EUR\n", 1, "USD");
    // what a line can't say
    try expectErr(p ++ "max_per_payment = 100 XYZ\n", 3, "max_per_payment");
    try expectErr(p ++ "max_per_payment = 100.001 EUR\n", 3, "max_per_payment");
    try expectErr(p ++ "max_per_payment = 100 EUR, 50 EUR\n", 3, "each currency once");
    try expectErr(p ++ "max_per_payment = EUR 100\n", 3, "max_per_payment");
    try expectErr(p ++ "max_per_payment =\n", 3, "max_per_payment");
    try expectErr(p ++ "per_month = 0 EUR\n", 3, "per_month");
    try expectErr("[card:c]\npayees = shop.example, shop.example\n", 2, "payees");
    try expectErr("[card:c]\npayees = https://shop.example\n", 2, "payees");
    try expectErr("[card:c]\npayees = any, shop.example\n", 2, "payees");
    try expectErr("[card:c]\npayees =\n", 2, "payees");
    try expectErr("[card:c]\npayees = any\npayees = any\n", 3, "twice");
    try expectErr("[card:c]\nexpires = soon\n", 2, "expires");
    try expectErr("[card:c]\nrpc = https://x.example\n", 2, "unknown key");
    try expectErr("[card:c]\npayees = any\nmax_per_payment = 1 EUR\nper_month = 1 EUR\n[card:c]\n", 5, "already");
    try expectErr("[card:Bad]\n", 1, "a card's name");
    const long: [60]u8 = @splat('a');
    try expectErr("[card:" ++ long ++ "]\n", 1, "at most 59");
}

test "parseAmount" {
    const eur = ccy("EUR");
    const jpy = ccy("JPY");
    try t.expectEqual(4200, parseAmount("42", eur).?);
    try t.expectEqual(4250, parseAmount("42.5", eur).?);
    try t.expectEqual(4250, parseAmount("42.50", eur).?);
    try t.expectEqual(1, parseAmount("0.01", eur).?);
    try t.expectEqual(42, parseAmount("42", jpy).?);
    // HUF has two decimals (ISO 4217), JPY none
    try t.expectEqual(199050, parseAmount("1990.50", ccy("HUF")).?);
    for ([_][]const u8{ "0", "0.00", "-5", "+5", "1e3", "12.345", "99999999999999999999", " 5", "5 ", "5,00", "", ".5", "5.", "0x10", "4 2" }) |s| {
        if (parseAmount(s, eur)) |got| {
            std.debug.print("{s} EUR: {d}\n", .{ s, got });
            return error.TestUnexpectedResult;
        }
    }
    try t.expectEqual(null, parseAmount("42.5", jpy));
    try t.expectEqual(null, parseAmount("42.0", jpy));
    try t.expectEqual(null, parseAmount("42", ccy("XYZ")));
    try t.expectEqual(null, parseAmount("42", ccy("eur")));
    // the largest that fits, and one more
    try t.expectEqual(std.math.maxInt(u64), parseAmount("18446744073709551615", jpy).?);
    try t.expectEqual(null, parseAmount("18446744073709551616", jpy));
    try t.expectEqual(null, parseAmount("184467440737095516.16", eur));
}

test "card- names are refused for API keys" {
    try expectErr("[card-x]\nupstream = https://x.io\n", 1, "[card:NAME]");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("card-shop", cardStoreName(&buf, "shop"));
    try t.expect(isCardStoreName("card-shop"));
    try t.expect(!isCardStoreName("github"));
    try t.expect(!isCardStoreName("wallet-x"));
    const as: [max_card_name + 1]u8 = @splat('a');
    try t.expect(validName(cardStoreName(&buf, as[0..max_card_name])));
    try t.expect(validCardName(as[0..max_card_name]));
    try t.expect(!validCardName(&as));
}

const sample =
    \\# test rules
    \\[github]
    \\upstream = https://api.github.com
    \\header = Authorization: Bearer {secret}
    \\allow = GET /repos/me/scratch/
    \\allow = POST /repos/me/scratch/issues
    \\expires = 2026-12-01
    \\env = GITHUB_TOKEN
    \\
    \\[local]
    \\upstream = http://127.0.0.1:9000/api/
    \\header = X-Key: {secret}
    \\allow = * /
;

test "parses a rules file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = try parse(arena.allocator(), sample);
    const rules = r.ok.keys;
    try t.expectEqual(0, r.ok.wallets.len);
    try t.expectEqual(2, rules.len);
    try t.expectEqualStrings("github", rules[0].name);
    try t.expect(rules[0].upstream.https);
    try t.expectEqualStrings("api.github.com", rules[0].upstream.host);
    try t.expectEqual(443, rules[0].upstream.port);
    try t.expectEqualStrings("", rules[0].upstream.base);
    try t.expectEqualStrings("Authorization", rules[0].header_name);
    try t.expectEqualStrings("Bearer {secret}", rules[0].header_value);
    try t.expectEqual(2, rules[0].allows.len);
    try t.expectEqualStrings("POST", rules[0].allows[1].method.?);
    try t.expectEqual(1796083200, rules[0].expires.?); // 2026-12-01T00:00:00Z
    try t.expectEqualStrings("GITHUB_TOKEN", rules[0].env.?);
    try t.expectEqual(9000, rules[1].upstream.port);
    try t.expectEqualStrings("/api", rules[1].upstream.base);
    try t.expectEqual(null, rules[1].allows[0].method);
}

fn expectErr(text: []const u8, line: usize, needle: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = try parse(arena.allocator(), text);
    switch (r) {
        .ok => return error.TestExpectedError,
        .err => |e| {
            try t.expectEqual(line, e.line);
            if (std.mem.indexOf(u8, e.msg, needle) == null) {
                std.debug.print("message: {s}\n", .{e.msg});
                return error.TestUnexpectedMessage;
            }
        },
    }
}

test "refuses plain http to another machine" {
    try expectErr("[a]\nupstream = http://api.example.com\n", 2, "only for this machine");
}

test "refuses a secret with no allow line" {
    try expectErr("[a]\nupstream = https://x.io\nheader = A: {secret}\n", 1, "no allow line");
}

test "refuses a header without {secret}" {
    try expectErr("[a]\nupstream = https://x.io\nheader = A: token\n", 3, "{secret}");
}

test "refuses unknown keys and traversal in prefixes" {
    try expectErr("[a]\nhost = x\n", 2, "unknown key");
    try expectErr("[a]\nallow = GET /a/../b\n", 2, "path prefix");
    try expectErr("[a]\nallow = GET /a/%2e%2e/b\n", 2, "path prefix");
}

test "refuses a second section for one secret" {
    try expectErr("[a]\nupstream = https://x.io\nheader = A: {secret}\nallow = * /\n[a]\n", 5, "already");
}

test "method and path prefix decide" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try parse(arena.allocator(), sample)).ok.keys[0];
    const before = 1796083199;
    try t.expectEqual(.ok, r.permits("GET", "/repos/me/scratch/contents/a", before));
    try t.expectEqual(.not_allowed, r.permits("DELETE", "/repos/me/scratch/contents/a", before));
    try t.expectEqual(.not_allowed, r.permits("GET", "/repos/me/other", before));
    try t.expectEqual(.ok, r.permits("POST", "/repos/me/scratch/issues", before));
    try t.expectEqual(.ok, r.permits("POST", "/repos/me/scratch/issues/3/comments", before));
    // a prefix without a trailing slash still ends at a path segment
    try t.expectEqual(.not_allowed, r.permits("POST", "/repos/me/scratch/issuesx", before));
    try t.expectEqual(.not_allowed, r.permits("POST", "/gists", before));
    try t.expectEqual(.expired, r.permits("GET", "/repos/me/scratch/x", before + 1));
}

test "cleanPath rejects paths that could mean another path upstream" {
    try t.expectEqualStrings("/a/b", cleanPath("/a/b?x=1").?);
    try t.expectEqualStrings("/a%20b", cleanPath("/a%20b").?);
    try t.expectEqual(null, cleanPath("/a/../b"));
    try t.expectEqual(null, cleanPath("/a/./b"));
    try t.expectEqual(null, cleanPath("/a//b"));
    try t.expectEqual(null, cleanPath("/a/%2E%2E/b"));
    try t.expectEqual(null, cleanPath("/a%2fb"));
    try t.expectEqual(null, cleanPath("/a%5cb"));
    try t.expectEqual(null, cleanPath("/a%252fb"));
    try t.expectEqual(null, cleanPath("/a\\b"));
    try t.expectEqual(null, cleanPath("/a%2"));
    try t.expectEqual(null, cleanPath("a/b"));
    try t.expectEqual(null, cleanPath("http://evil/"));
}

test "parseTime" {
    try t.expectEqual(0, parseTime("1970-01-01").?);
    try t.expectEqual(1796083200 + 18 * 3600 + 30 * 60, parseTime("2026-12-01T18:30Z").?);
    try t.expectEqual(1796083200 + 5, parseTime("2026-12-01T00:00:05Z").?);
    try t.expectEqual(null, parseTime("2026-13-01"));
    try t.expectEqual(null, parseTime("2026-12-01T18:30"));
}
