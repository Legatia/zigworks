//! The owner's rules file (spend.ini) and amounts of money. The rules are
//! soft: a request outside them is still recorded and may still open a
//! checkout; the answer says which rule it is outside. keygate's
//! `[card:NAME]` rules are the hard ones.
//!
//!   card = shop                       keygate's card, required
//!   keygate = /path/to/keygate        default: keygate on PATH
//!   payees = shop.example, b.example  optional
//!   budget_per_payment = 50 EUR       optional; one amount per currency
//!   budget_per_month = 200 EUR        optional; checkouts opened this month (UTC)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");

/// An amount in a currency's minor units (cents; yen for JPY).
pub const Money = struct { currency: [3]u8, minor: u64 };

/// The currencies keygate and spendmcp take, with their number of
/// decimals (ISO 4217's exponent): keygate's table, kept the same.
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

pub const currency_list = "EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD";

/// The currency's decimals; null for one keygate doesn't take.
pub fn decimals(currency: [3]u8) ?u8 {
    for (currencies) |c| if (std.mem.eql(u8, c.code, &currency)) return c.decimals;
    return null;
}

/// "42", "42.5", "42.50" in `currency`'s minor units. Null for anything
/// else: zero, a sign, spaces, an exponent, a comma, more decimals than
/// the currency has, more than a u64 holds, or a currency keygate doesn't
/// take. The same as keygate's parseAmount.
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

/// `minor` with `places` decimals: "42.00", "4200" (JPY).
pub fn fmtAmount(buf: *[32]u8, minor: u64, places: u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    const p = std.math.powi(u64, 10, places) catch unreachable;
    w.print("{d}", .{minor / p}) catch unreachable;
    if (places > 0) w.print(".{d:0>[1]}", .{ minor % p, places }) catch unreachable;
    return w.buffered();
}

pub const Rules = struct {
    /// keygate's card, `[card:NAME]` in its rules.
    card: []const u8,
    /// keygate's program: a path, or a name on PATH.
    keygate: []const u8 = "keygate",
    /// The shops' domains, lowercase; null: no list.
    payees: ?[]const []const u8 = null,
    per_payment: []const Money = &.{},
    per_month: []const Money = &.{},
};

/// What is wrong with the file, and on which line (0: none in particular).
pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

/// A card's name in keygate: a-z, 0-9, - and _, at most 59 characters.
pub fn validCardName(n: []const u8) bool {
    if (n.len == 0 or n.len > 59) return false;
    for (n) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

/// A shop's domain: two labels or more of a-z, 0-9 and -, the last not
/// all digits (an IP address). keygate checks more (public suffixes,
/// local names); this only keeps out what can't be a domain.
pub fn validDomain(d: []const u8) bool {
    if (d.len == 0 or d.len > 253) return false;
    var labels: usize = 0;
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, d, '.');
    while (it.next()) |l| {
        if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
        labels += 1;
        last = l;
    }
    if (labels < 2) return false;
    for (last) |ch| if (!std.ascii.isDigit(ch)) return true;
    return false;
}

/// Whether `host` is `domain` or under it.
pub fn hostMatches(host: []const u8, domain: []const u8) bool {
    if (std.mem.eql(u8, host, domain)) return true;
    return host.len > domain.len and std.mem.endsWith(u8, host, domain) and host[host.len - domain.len - 1] == '.';
}

/// The few names that are a suffix anyone registers under, refused as a
/// payee (keygate has the longer list).
fn tooWide(d: []const u8) bool {
    for ([_][]const u8{ "co.uk", "com.pl", "com.au", "co.jp", "com.br" }) |x| if (std.mem.eql(u8, d, x)) return true;
    return false;
}

const money_help = "amounts with their currency, separated by commas, each currency once (50 EUR, 60 USD); an amount above 0 with no more decimals than its currency has; currencies: " ++ currency_list;

pub fn parse(a: Allocator, text: []const u8, d: *Diag) !Rules {
    var bad: usize = 0;
    const entries = ini.parse(a, text, &bad) catch |e| switch (e) {
        error.BadIni => return fail(d, bad, "a line is key = value"),
        else => return e,
    };
    var r: Rules = .{ .card = "" };
    var seen: [5]bool = @splat(false);
    const keys = [_][]const u8{ "card", "keygate", "payees", "budget_per_payment", "budget_per_month" };
    for (entries) |e| {
        if (e.section.len > 0) return fail(d, e.line, "the file has no sections: card, keygate, payees, budget_per_payment and budget_per_month at the top");
        const k = for (keys, 0..) |key, i| {
            if (std.mem.eql(u8, key, e.key)) break i;
        } else return fail(d, e.line, try std.fmt.allocPrint(a, "there is no setting {s}; the settings are card, keygate, payees, budget_per_payment and budget_per_month", .{e.key}));
        if (seen[k]) return fail(d, e.line, try std.fmt.allocPrint(a, "{s} is set twice", .{e.key}));
        seen[k] = true;
        switch (k) {
            0 => {
                if (!validCardName(e.value)) return fail(d, e.line, "card is keygate's card name: a-z, 0-9, - and _, at most 59 characters");
                r.card = e.value;
            },
            1 => {
                if (e.value.len == 0) return fail(d, e.line, "keygate is a path to keygate's program, or its name on PATH");
                r.keygate = e.value;
            },
            2 => {
                var list: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, e.value, ',');
                while (it.next()) |raw| {
                    const p = try std.ascii.allocLowerString(a, std.mem.trim(u8, raw, " \t"));
                    if (!validDomain(p) or tooWide(p)) return fail(d, e.line, "payees is shops' domains, separated by commas (shop.example, b.example)");
                    try list.append(a, p);
                }
                r.payees = list.items;
            },
            3, 4 => {
                const list = (try moneyList(a, e.value)) orelse return fail(d, e.line, try std.fmt.allocPrint(a, "{s} is {s}", .{ e.key, money_help }));
                if (k == 3) r.per_payment = list else r.per_month = list;
            },
            else => unreachable,
        }
    }
    if (r.card.len == 0) return fail(d, 0, "card = NAME is needed: the card's name in keygate (keygate card add NAME)");
    return r;
}

fn fail(d: *Diag, line: usize, what: []const u8) error{BadRules} {
    d.* = .{ .line = line, .what = what };
    return error.BadRules;
}

/// "50 EUR, 60 USD", each currency once; null: not that.
fn moneyList(a: Allocator, val: []const u8) error{OutOfMemory}!?[]const Money {
    var out: std.ArrayList(Money) = .empty;
    var it = std.mem.splitScalar(u8, val, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        const sp = std.mem.lastIndexOfAny(u8, item, " \t") orelse return null;
        const code = item[sp + 1 ..];
        if (code.len != 3) return null;
        const m: Money = .{ .currency = code[0..3].*, .minor = parseAmount(std.mem.trim(u8, item[0..sp], " \t"), code[0..3].*) orelse return null };
        for (out.items) |x| if (std.mem.eql(u8, &x.currency, &m.currency)) return null;
        try out.append(a, m);
    }
    return out.items;
}

/// The rules at `path`. A file that isn't there is said in `d`.
pub fn load(a: Allocator, io: Io, path: []const u8, d: *Diag) !Rules {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return fail(d, 0, try std.fmt.allocPrint(a, "no rules file at {s}; it needs card = NAME at least (see examples/spend.ini)", .{path})),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(d, 0, try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) })),
    };
    return parse(a, text, d);
}

pub const Reason = enum {
    payee,
    per_payment,
    per_month,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .payee => "not on your payees list",
            .per_payment => "over your budget per payment",
            .per_month => "over your monthly budget",
        };
    }
};

fn limitFor(list: []const Money, currency: [3]u8) ?u64 {
    for (list) |m| if (std.mem.eql(u8, &m.currency, &currency)) return m.minor;
    return null;
}

/// The rules a request for `m` to `domain` is outside, in words (Reason's
/// texts), with `spent_this_month` already opened this month in `m`'s
/// currency. A budget that doesn't name the currency counts as exceeded:
/// there is no exchange rate.
pub fn outside(a: Allocator, r: Rules, domain: []const u8, m: Money, spent_this_month: u64) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (r.payees) |ps| {
        for (ps) |p| {
            if (hostMatches(domain, p)) break;
        } else try out.append(a, Reason.payee.text());
    }
    if (r.per_payment.len > 0) {
        const lim = limitFor(r.per_payment, m.currency);
        if (lim == null or m.minor > lim.?) try out.append(a, Reason.per_payment.text());
    }
    if (r.per_month.len > 0) {
        const lim = limitFor(r.per_month, m.currency);
        const total = std.math.add(u64, spent_this_month, m.minor) catch std.math.maxInt(u64);
        if (lim == null or total > lim.?) try out.append(a, Reason.per_month.text());
    }
    return out.items;
}

// ---- tests ----

const t = std.testing;

fn ccy(s: *const [3]u8) [3]u8 {
    return s.*;
}

test "amounts_as_keygate_reads_them" {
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
    try t.expectEqual(null, parseAmount("42", ccy("XXX")));
    try t.expectEqual(null, parseAmount("42", ccy("eur")));
    try t.expectEqual(std.math.maxInt(u64), parseAmount("18446744073709551615", jpy).?);
    try t.expectEqual(null, parseAmount("18446744073709551616", jpy));
    try t.expectEqual(null, parseAmount("184467440737095516.16", eur));
    // every currency keygate takes, and only those
    for ([_]*const [3]u8{ "EUR", "USD", "GBP", "PLN", "CHF", "CZK", "SEK", "NOK", "DKK", "HUF", "RON", "BGN", "CAD", "AUD" }) |c| try t.expectEqual(2, decimals(c.*).?);
    try t.expectEqual(0, decimals(jpy).?);
    try t.expectEqual(null, decimals(ccy("XXX")));
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("42.50", fmtAmount(&b, 4250, 2));
    try t.expectEqualStrings("0.05", fmtAmount(&b, 5, 2));
    try t.expectEqualStrings("4200", fmtAmount(&b, 4200, 0));
}

test "the_rules_file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const r = try parse(a,
        \\; the owner's file
        \\card = shop
        \\keygate = /opt/keygate/keygate
        \\payees = Shop.Example, b.example
        \\budget_per_payment = 50 EUR, 60 USD
        \\budget_per_month = 200 EUR
        \\
    , &d);
    try t.expectEqualStrings("shop", r.card);
    try t.expectEqualStrings("/opt/keygate/keygate", r.keygate);
    try t.expectEqual(2, r.payees.?.len);
    try t.expectEqualStrings("shop.example", r.payees.?[0]);
    try t.expectEqual(2, r.per_payment.len);
    try t.expectEqual(Money{ .currency = ccy("USD"), .minor = 6000 }, r.per_payment[1]);
    try t.expectEqual(Money{ .currency = ccy("EUR"), .minor = 20000 }, r.per_month[0]);
    // the least: a card
    const least = try parse(a, "card = shop\n", &d);
    try t.expectEqualStrings("keygate", least.keygate);
    try t.expectEqual(null, least.payees);
    try t.expectEqual(0, least.per_payment.len);

    const Bad = struct { text: []const u8, line: usize, what: []const u8 };
    for ([_]Bad{
        .{ .text = "keygate = kg\n", .line = 0, .what = "card = NAME" },
        .{ .text = "card = Shop\n", .line = 1, .what = "a-z, 0-9" },
        .{ .text = "card = shop\nbudget = 5 EUR\n", .line = 2, .what = "no setting budget" },
        .{ .text = "card = shop\nbudget_per_payment = 0 EUR\n", .line = 2, .what = "budget_per_payment" },
        .{ .text = "card = shop\nbudget_per_payment = 5 XXX\n", .line = 2, .what = "budget_per_payment" },
        .{ .text = "card = shop\nbudget_per_month = 5 EUR, 6 EUR\n", .line = 2, .what = "each currency once" },
        .{ .text = "card = shop\npayees = com\n", .line = 2, .what = "payees" },
        .{ .text = "card = shop\ncard = other\n", .line = 2, .what = "twice" },
        .{ .text = "[x]\ncard = shop\n", .line = 2, .what = "no sections" },
        .{ .text = "card = shop\nno equals\n", .line = 2, .what = "key = value" },
    }) |bad| {
        d = .{};
        try t.expectError(error.BadRules, parse(a, bad.text, &d));
        try t.expectEqual(bad.line, d.line);
        if (std.mem.indexOf(u8, d.what, bad.what) == null) {
            std.debug.print("\nwanted \"{s}\" in \"{s}\"\n", .{ bad.what, d.what });
            return error.TestUnexpectedResult;
        }
    }
}

test "which_rules_a_request_is_outside" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const r = try parse(a, "card = shop\npayees = shop.example\nbudget_per_payment = 50 EUR\nbudget_per_month = 100 EUR\n", &d);
    const eur = ccy("EUR");
    try t.expectEqual(0, (try outside(a, r, "shop.example", .{ .currency = eur, .minor = 5000 }, 5000)).len);
    // a subdomain of a listed payee is on the list
    try t.expectEqual(0, (try outside(a, r, "eu.shop.example", .{ .currency = eur, .minor = 100 }, 0)).len);
    const all = try outside(a, r, "other.example", .{ .currency = eur, .minor = 5001 }, 5000);
    try t.expectEqual(3, all.len);
    try t.expectEqualStrings("not on your payees list", all[0]);
    try t.expectEqualStrings("over your budget per payment", all[1]);
    try t.expectEqualStrings("over your monthly budget", all[2]);
    // a currency the budgets don't name: no exchange rate, so over them
    const usd = try outside(a, r, "shop.example", .{ .currency = ccy("USD"), .minor = 1 }, 0);
    try t.expectEqual(2, usd.len);
    // no rules beyond the card: never outside
    const open = try parse(a, "card = shop\n", &d);
    try t.expectEqual(0, (try outside(a, open, "any.example", .{ .currency = eur, .minor = 99999999 }, 99999999)).len);
}
