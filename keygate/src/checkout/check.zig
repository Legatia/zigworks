//! The checks `keygate checkout` makes before it opens a window and while
//! it fills one: which request domains are acceptable, which top pages and
//! frames may receive the card, which form fields are card fields, and
//! whether a payment is over the card's limits. No I/O.
const std = @import("std");
const rules = @import("../rules.zig");

/// The payment providers whose pages and frames may hold the card's
/// fields; a card's `providers` in the rules replaces this list.
pub const default_providers = [_][]const u8{ "js.stripe.com", "checkout.stripe.com", "pay.stripe.com", "checkoutshopper-live.adyen.com", "checkoutshopper-test.adyen.com", "assets.braintreegateway.com", "checkout-web-components.checkout.com", "js.mollie.com", "pay.mollie.com", "www.paypal.com", "secure.worldpay.com" };

/// Suffixes of more than one label under which anyone can register a name
/// or get a subdomain: a request for one of these is a request for every
/// shop under it. (A single label is refused as it is.)
const public_suffixes = [_][]const u8{
    "co.uk",          "org.uk",      "me.uk",         "ac.uk",        "gov.uk",      "com.pl",          "net.pl",       "org.pl",
    "biz.pl",         "waw.pl",      "info.pl",       "com.au",       "net.au",      "org.au",          "co.jp",        "or.jp",
    "ne.jp",          "co.nz",       "com.br",        "com.cn",       "co.in",       "com.tr",          "co.za",        "com.mx",
    "co.kr",          "com.sg",      "com.hk",        "co.il",        "com.ar",      "com.ua",          "com.ru",       "com.es",
    "uk.com",         "eu.com",      "us.com",        "de.com",       "co.com",      "myshopify.com",   "github.io",    "pages.dev",
    "vercel.app",     "netlify.app", "herokuapp.com", "blogspot.com", "web.app",     "firebaseapp.com", "workers.dev",  "azurewebsites.net",
    "cloudfront.net", "appspot.com", "wixsite.com",   "weebly.com",   "square.site", "myshopify.dev",   "onrender.com", "fly.dev",
};

fn isPublicSuffix(d: []const u8) bool {
    for (public_suffixes) |s| if (std.ascii.eqlIgnoreCase(s, d)) return true;
    return false;
}

/// Whether a shop domain may be asked for: two or more labels of letters,
/// digits and hyphens, not an IP address, not a public suffix.
/// `localhost`, `127.0.0.1` and names under `.test` only when
/// `allow_local` (the tests' builds).
pub fn validRequestDomain(d: []const u8, allow_local: bool) bool {
    if (allow_local and (std.mem.eql(u8, d, "localhost") or std.mem.eql(u8, d, "127.0.0.1"))) return true;
    if (d.len == 0 or d.len > 253) return false;
    var labels: usize = 0;
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, d, '.');
    while (it.next()) |l| {
        if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-')) return false;
        labels += 1;
        last = l;
    }
    if (labels < 2) return false;
    // an IPv4 address in any form Chrome reads (the last label all digits,
    // or 0x and hex digits), and names that resolve to this machine or
    // its network
    if (numericLabel(last)) return false;
    for ([_][]const u8{ "localhost", "local", "internal", "localdomain" }) |x| if (std.ascii.eqlIgnoreCase(last, x)) return false;
    if (hostMatches(d, "home.arpa")) return false;
    // reserved for testing (RFC 2606): the tests' own shops only
    if (std.ascii.eqlIgnoreCase(last, "test")) return allow_local and !isPublicSuffix(d);
    return !isPublicSuffix(d);
}

fn numericLabel(l: []const u8) bool {
    const hex = l.len >= 2 and l[0] == '0' and (l[1] == 'x' or l[1] == 'X');
    for (if (hex) l[2..] else l) |ch| if (!(if (hex) std.ascii.isHex(ch) else std.ascii.isDigit(ch))) return false;
    return true;
}

/// Whether `host` is `domain` or a subdomain of it.
pub fn hostMatches(host: []const u8, domain: []const u8) bool {
    if (domain.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len) return false;
    return host[host.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
}

const max_host = 253;

/// The lowercase host of an http(s) address, in `buf`; null for any other
/// address (about:blank, javascript:, data:) or one without a host.
pub fn hostOf(url: []const u8, buf: *[max_host]u8) ?[]const u8 {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://")) url[8..] else if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return null;
    const end = std.mem.indexOfAny(u8, rest, "/?#\\") orelse rest.len;
    var auth = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| auth = auth[at + 1 ..];
    if (auth.len > 0 and auth[0] == '[') {
        // an IPv6 literal: kept whole, it matches nothing
        const close = std.mem.indexOfScalar(u8, auth, ']') orelse return null;
        auth = auth[0 .. close + 1];
    } else if (std.mem.lastIndexOfScalar(u8, auth, ':')) |colon| auth = auth[0..colon];
    if (auth.len > 0 and auth[auth.len - 1] == '.') auth = auth[0 .. auth.len - 1];
    if (auth.len == 0 or auth.len > max_host) return null;
    return std.ascii.lowerString(buf, auth);
}

fn onAny(host: []const u8, list: []const []const u8) bool {
    for (list) |d| if (hostMatches(host, d)) return true;
    return false;
}

pub const Verdict = union(enum) {
    /// The top page is on the shop's domain.
    shop,
    /// The top page is a payment provider's, which a page of the shop led to.
    provider_from_shop,
    refused: []const u8,
};

/// The addresses a checkout window's top page has had, first to last.
/// Only their hosts are kept; an address with none (about:blank) is kept
/// as an empty one. A chain too long to hold is refused.
pub const Chain = struct {
    const max = 16;
    hosts: [max][max_host]u8 = undefined,
    lens: [max]u8 = @splat(0),
    n: usize = 0,
    overflow: bool = false,

    pub fn push(c: *Chain, url: []const u8) void {
        if (c.n == max) {
            c.overflow = true;
            return;
        }
        var buf: [max_host]u8 = undefined;
        const h = hostOf(url, &buf) orelse "";
        @memcpy(c.hosts[c.n][0..h.len], h);
        c.lens[c.n] = @intCast(h.len);
        c.n += 1;
    }

    /// The host of the `i`th address ("" for one without a host).
    pub fn host(c: *const Chain, i: usize) []const u8 {
        return c.hosts[i][0..c.lens[i]];
    }

    /// Whether the top page (the last address) may receive the card: the
    /// first address must be on `domain`; a later top address is allowed
    /// if on `domain`, or on a provider's host after an address on `domain`.
    pub fn topAllowed(c: Chain, domain: []const u8, providers: []const []const u8) Verdict {
        if (c.overflow) return .{ .refused = "the window went through too many addresses" };
        if (c.n == 0) return .{ .refused = "the window has no address yet" };
        if (!hostMatches(c.host(0), domain)) return .{ .refused = "the window's first address is not on the shop's domain" };
        const top = c.host(c.n - 1);
        if (hostMatches(top, domain)) return .shop;
        for (providers) |p| if (hostMatches(top, p)) {
            // every address before it was the shop's, a provider's or none
            for (0..c.n - 1) |i| {
                const h = c.host(i);
                if (h.len == 0 or hostMatches(h, domain)) continue;
                if (onAny(h, providers)) continue;
                return .{ .refused = "a page of another domain came between the shop and the provider" };
            }
            return .provider_from_shop;
        };
        return .{ .refused = "the page is neither the shop's nor a payment provider's the shop led to" };
    }
};

/// Whether a frame whose origin is `frame_origin_host` may receive the
/// card's fields: the top page's own host, or a provider's.
pub fn fieldFrameAllowed(frame_origin_host: []const u8, top_host: []const u8, providers: []const []const u8) bool {
    if (frame_origin_host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(frame_origin_host, top_host)) return true;
    for (providers) |p| if (hostMatches(frame_origin_host, p)) return true;
    return false;
}

pub const Field = enum { number, exp, exp_month, exp_year, csc, holder };

/// The card field an `autocomplete` attribute names: its last token, which
/// section and billing/shipping tokens may precede; case-insensitive.
pub fn fieldOf(autocomplete: []const u8) ?Field {
    var last: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, autocomplete, " \t\r\n");
    while (it.next()) |tok| last = tok;
    const names = [_]struct { []const u8, Field }{
        .{ "cc-number", .number },     .{ "cc-exp", .exp }, .{ "cc-exp-month", .exp_month },
        .{ "cc-exp-year", .exp_year }, .{ "cc-csc", .csc }, .{ "cc-name", .holder },
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], last)) return n[1];
    return null;
}

/// The expiry as the field takes it, written into `buf`: `MM/YY`, `MMYY`
/// (maxlength 4), `MM/YYYY` (7), `MM`, `YY` (maxlength 2) or `YYYY`. Empty
/// for a field that isn't an expiry's, or a month or year that has no
/// such text.
pub fn expText(buf: *[7]u8, f: Field, m: u8, y: u16, maxlen: ?u32) []const u8 {
    if (m > 99 or y > 9999) return buf[0..0];
    const yy: u16 = y % 100;
    const short = if (maxlen) |n| n <= 2 else false;
    const r = switch (f) {
        .exp_month => std.fmt.bufPrint(buf, "{d:0>2}", .{m}),
        .exp_year => if (short) std.fmt.bufPrint(buf, "{d:0>2}", .{yy}) else std.fmt.bufPrint(buf, "{d:0>4}", .{y}),
        .exp => if (maxlen == 4)
            std.fmt.bufPrint(buf, "{d:0>2}{d:0>2}", .{ m, yy })
        else if (maxlen == 7)
            std.fmt.bufPrint(buf, "{d:0>2}/{d:0>4}", .{ m, y })
        else
            std.fmt.bufPrint(buf, "{d:0>2}/{d:0>2}", .{ m, yy }),
        else => return buf[0..0],
    };
    return r catch buf[0..0];
}

/// Why `amount` may not be paid with `card`, or null if it may: no limit
/// in its currency, over the limit per payment, or taking the month's
/// checkouts (`month_total`, this currency's, null: none yet) over the
/// month's. A limit's own amount is allowed. The reason may be written
/// into `buf`.
pub fn overLimits(buf: *[64]u8, card: rules.Card, amount: rules.Money, month_total: ?u64) ?[]const u8 {
    var per: ?u64 = null;
    var month: ?u64 = null;
    for (card.max_per_payment) |m| if (std.mem.eql(u8, &m.currency, &amount.currency)) {
        per = m.minor;
    };
    for (card.per_month) |m| if (std.mem.eql(u8, &m.currency, &amount.currency)) {
        month = m.minor;
    };
    const per_limit = per orelse return std.fmt.bufPrint(buf, "this card's rules name no limit in {s}", .{&amount.currency}) catch unreachable;
    const month_limit = month orelse return std.fmt.bufPrint(buf, "this card's rules name no limit in {s}", .{&amount.currency}) catch unreachable;
    if (amount.minor > per_limit) return "this amount is over the card's limit per payment";
    const total = std.math.add(u64, month_total orelse 0, amount.minor) catch return "this amount would take the month's checkouts over the card's limit";
    if (total > month_limit) return "this amount would take the month's checkouts over the card's limit";
    return null;
}

// ---- tests ----

const t = std.testing;

fn testCard(per: []const rules.Money, month: []const rules.Money) rules.Card {
    return .{ .name = "c", .payees = null, .max_per_payment = per, .per_month = month };
}

test "request domains: IPs, single labels, public suffixes and odd names are refused" {
    for ([_][]const u8{ "shop.example", "www.shop.example", "shop.co.uk", "a-b.shop.com.pl", "xn--shop-abc.example" }) |d|
        try t.expect(validRequestDomain(d, false));
    for ([_][]const u8{
        "",                      "com",            "localhost",     "127.0.0.1",        "10.0.0.1",
        "1.2.3.4",               "co.uk",          "com.pl",        "com.au",           "co.jp",
        "[::1]",                 "shop",           "shop..example", ".shop.example",    "shop.example.",
        "-a.example",            "a-.example",     "sh op.example", "shop.example/x",   "shop.example:80",
        "user@shop.example",     "shop_x.example", "1.2.3.0x4",     "0x7f.0x0.0x0.0x1", "shop.localhost",
        "localhost.localdomain", "a.local",        "a.internal",    "router.home.arpa", "github.io",
        "myshopify.com",         "co.uk",
    }) |d| try t.expect(!validRequestDomain(d, false));
    // localhost and 127.0.0.1 only on request
    try t.expect(validRequestDomain("localhost", true));
    try t.expect(validRequestDomain("127.0.0.1", true));
    try t.expect(!validRequestDomain("10.0.0.1", true));
    try t.expect(!validRequestDomain("com", true));
    try t.expect(!validRequestDomain("shop.localhost", true));
    try t.expect(!validRequestDomain("0x7f.0x0.0x0.0x1", true));
    // .test names (RFC 2606) are the tests' own shops: only on request
    try t.expect(!validRequestDomain("shop.test", false));
    try t.expect(!validRequestDomain("www.shop.TEST", false));
    try t.expect(validRequestDomain("shop.test", true));
    try t.expect(!validRequestDomain("test", true));
}

test "hostMatches takes the domain and its subdomains only" {
    try t.expect(hostMatches("shop.example", "shop.example"));
    try t.expect(hostMatches("www.shop.example", "shop.example"));
    try t.expect(!hostMatches("evilshop.example", "shop.example"));
    try t.expect(!hostMatches("shop.example.evil.com", "shop.example"));
    try t.expect(!hostMatches("example", "shop.example"));
}

fn chainOf(urls: []const []const u8) Chain {
    var c: Chain = .{};
    for (urls) |u| c.push(u);
    return c;
}

fn isShop(v: Verdict) bool {
    return v == .shop;
}
fn isProvider(v: Verdict) bool {
    return v == .provider_from_shop;
}
fn isRefused(v: Verdict) bool {
    return v == .refused;
}

test "the top page may be the shop, or a provider the shop led to" {
    const d = "shop.example";
    const p: []const []const u8 = &default_providers;
    try t.expect(isShop(chainOf(&.{"https://shop.example/cart"}).topAllowed(d, p)));
    try t.expect(isShop(chainOf(&.{ "https://shop.example/cart", "https://www.shop.example/pay" }).topAllowed(d, p)));
    try t.expect(isProvider(chainOf(&.{ "https://shop.example/cart", "https://checkout.stripe.com/c/pay" }).topAllowed(d, p)));
    // a provider alone, a stranger, a stranger after a provider
    try t.expect(isRefused(chainOf(&.{"https://checkout.stripe.com/c/pay"}).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/cart", "https://evil.example/" }).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/cart", "https://checkout.stripe.com/", "https://evil.example/" }).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{}).topAllowed(d, p)));
    // the first address was not the shop
    try t.expect(isRefused(chainOf(&.{ "https://evil.example/", "https://shop.example/" }).topAllowed(d, p)));
    // back on the shop after a provider
    try t.expect(isShop(chainOf(&.{ "https://shop.example/", "https://checkout.stripe.com/", "https://shop.example/done" }).topAllowed(d, p)));
    // tricks in the address
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "https://shop.example@evil.example/" }).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "https://evil.example/?u=checkout.stripe.com" }).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "javascript:void(0)" }).topAllowed(d, p)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "about:blank" }).topAllowed(d, p)));
    try t.expect(isShop(chainOf(&.{"HTTPS://Shop.Example:8443/x"}).topAllowed(d, p)));
    // a stranger between the shop and the provider
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "https://evil.example/", "https://checkout.stripe.com/" }).topAllowed(d, p)));
    try t.expect(isProvider(chainOf(&.{ "https://shop.example/", "about:blank", "https://js.stripe.com/", "https://checkout.stripe.com/" }).topAllowed(d, p)));
    // the rules' own list replaces the built-in one
    const mine: []const []const u8 = &.{"pay.example"};
    try t.expect(isProvider(chainOf(&.{ "https://shop.example/", "https://pay.example/" }).topAllowed(d, mine)));
    try t.expect(isRefused(chainOf(&.{ "https://shop.example/", "https://checkout.stripe.com/" }).topAllowed(d, mine)));
}

test "the chain's last host is the top page's" {
    const c = chainOf(&.{ "https://shop.example/", "https://checkout.stripe.com/x" });
    try t.expectEqualStrings("checkout.stripe.com", c.host(c.n - 1));
}

test "a chain longer than it can hold is refused" {
    var c: Chain = .{};
    for (0..40) |_| c.push("https://shop.example/");
    try t.expect(isRefused(c.topAllowed("shop.example", &default_providers)));
}

test "card fields may sit in the top page's frames or the providers'" {
    const p: []const []const u8 = &default_providers;
    try t.expect(fieldFrameAllowed("shop.example", "shop.example", p));
    try t.expect(fieldFrameAllowed("js.stripe.com", "shop.example", p));
    try t.expect(fieldFrameAllowed("js.stripe.com", "js.stripe.com", p));
    try t.expect(!fieldFrameAllowed("evil.example", "shop.example", p));
    try t.expect(!fieldFrameAllowed("ads.shop.example", "shop.example", p));
    try t.expect(!fieldFrameAllowed("", "shop.example", p));
}

test "fieldOf reads the autocomplete tokens" {
    try t.expectEqual(Field.number, fieldOf("cc-number").?);
    try t.expectEqual(Field.number, fieldOf("shipping cc-number").?);
    try t.expectEqual(Field.number, fieldOf("section-a billing CC-Number").?);
    try t.expectEqual(Field.exp, fieldOf("cc-exp").?);
    try t.expectEqual(Field.exp_month, fieldOf("cc-exp-month").?);
    try t.expectEqual(Field.exp_year, fieldOf("cc-exp-year").?);
    try t.expectEqual(Field.csc, fieldOf("cc-csc").?);
    try t.expectEqual(Field.holder, fieldOf("cc-name").?);
    try t.expectEqual(null, fieldOf(""));
    try t.expectEqual(null, fieldOf("name"));
    try t.expectEqual(null, fieldOf("cc-number-x"));
    try t.expectEqual(null, fieldOf("cc-number off"));
}

test "expText fits the field's maxlength" {
    var eb: [7]u8 = undefined;
    try t.expectEqualStrings("07/29", expText(&eb, .exp, 7, 2029, null));
    try t.expectEqualStrings("07/29", expText(&eb, .exp, 7, 2029, 5));
    try t.expectEqualStrings("0729", expText(&eb, .exp, 7, 2029, 4));
    try t.expectEqualStrings("07/2029", expText(&eb, .exp, 7, 2029, 7));
    try t.expectEqualStrings("07", expText(&eb, .exp_month, 7, 2029, null));
    try t.expectEqualStrings("12", expText(&eb, .exp_month, 12, 2029, 2));
    try t.expectEqualStrings("29", expText(&eb, .exp_year, 7, 2029, 2));
    try t.expectEqualStrings("2029", expText(&eb, .exp_year, 7, 2029, 4));
    try t.expectEqualStrings("2029", expText(&eb, .exp_year, 7, 2029, null));
    try t.expectEqualStrings("05/07", expText(&eb, .exp, 5, 2107, null));
    try t.expectEqualStrings("", expText(&eb, .number, 7, 2029, null));
    try t.expectEqualStrings("", expText(&eb, .exp_year, 7, 10000, null));
    try t.expectEqualStrings("", expText(&eb, .exp, 100, 2029, null));
    // two calls, two buffers
    var mb: [7]u8 = undefined;
    const mm = expText(&mb, .exp_month, 7, 2029, null);
    const yy = expText(&eb, .exp_year, 7, 2029, 2);
    try t.expectEqualStrings("07", mm);
    try t.expectEqualStrings("29", yy);
}

test "overLimits compares in minor units, exactly" {
    var ob: [64]u8 = undefined;
    const eur = [3]u8{ 'E', 'U', 'R' };
    const usd = [3]u8{ 'U', 'S', 'D' };
    const c = testCard(&.{.{ .currency = eur, .minor = 10000 }}, &.{.{ .currency = eur, .minor = 30000 }});
    try t.expectEqual(null, overLimits(&ob, c, .{ .currency = eur, .minor = 10000 }, null));
    try t.expectEqual(null, overLimits(&ob, c, .{ .currency = eur, .minor = 10000 }, 20000));
    try t.expect(overLimits(&ob, c, .{ .currency = eur, .minor = 10001 }, null) != null);
    try t.expect(overLimits(&ob, c, .{ .currency = eur, .minor = 10000 }, 20001) != null);
    try t.expect(overLimits(&ob, c, .{ .currency = eur, .minor = 1 }, std.math.maxInt(u64)) != null);
    const r = overLimits(&ob, c, .{ .currency = usd, .minor = 100 }, null).?;
    try t.expectEqualStrings("this card's rules name no limit in USD", r);
    try t.expect(std.mem.indexOf(u8, overLimits(&ob, c, .{ .currency = eur, .minor = 10001 }, null).?, "per payment") != null);
    try t.expect(std.mem.indexOf(u8, overLimits(&ob, c, .{ .currency = eur, .minor = 5 }, 29999).?, "month") != null);
}
