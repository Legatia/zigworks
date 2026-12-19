//! Whole baskets: one offer for each need the household doesn't already
//! cover, priced as delivered, in the project's currency. Shipping is
//! counted once a seller (the highest a seller's lines quote); import VAT
//! is added for goods from outside the EU whose price is without it; a
//! basket whose parts don't fit is left out. Three baskets are kept: the
//! cheapest, the fastest, and the one from the fewest sellers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const project = @import("project.zig");
const money = @import("money.zig");
const fit = @import("fit.zig");

/// Combinations tried one by one; above this, each kind of basket is
/// picked need by need instead (and the answer says so).
pub const default_cap: u64 = 50_000;

/// Poland's standard VAT rate, added to goods from outside the EU whose
/// price is without VAT.
pub const import_vat_percent: u64 = 23;
/// EU customs duty applies to goods from outside the EU above this value
/// (in euro cents): shopmcp only flags it.
pub const customs_threshold_eur_cents: u64 = 15000;

pub const Rate = struct { currency: [3]u8, micro: u64 };

pub const Input = struct {
    rates: []const Rate = &.{},
    rates_source: []const u8 = "",
    /// Days since 1970-01-01: today, and the day the parts are needed by.
    today: ?i64 = null,
    need_by: ?i64 = null,
    cap: u64 = default_cap,
};

pub const Line = struct {
    offer: *const project.Offer,
    /// In the project's currency's minor units.
    goods: u64,
    vat: u64,
};

pub const Seller = struct {
    domain: []const u8,
    name: []const u8,
    goods: u64 = 0,
    vat: u64 = 0,
    shipping: u64 = 0,
    outside_eu: bool = false,
    /// Some of its prices are without VAT, delivered to Poland: VAT is
    /// added to its shipping too.
    net: bool = false,
    /// Some of its prices are without VAT (any country).
    net_any: bool = false,
    /// The VAT on its shipping (in `vat` too).
    shipping_vat: u64 = 0,
    /// A sentence when VAT that is due isn't added; "" when not.
    vat_note: []const u8 = "",
    /// The lowest order value above which the seller ships free, in the
    /// project's currency, with what the page said ("500.00 PLN").
    free_over: ?u64 = null,
    free_over_text: []const u8 = "",
    /// What happened to the shipping: "" when there is no threshold.
    shipping_note: []const u8 = "",
    /// A sentence when customs duty may apply; "" when not.
    customs: []const u8 = "",
};

pub const Basket = struct {
    lines: []Line,
    sellers: []Seller,
    total: u64,
    days_min: ?u16,
    days_max: ?u16,
    /// Some part has no delivery time.
    days_unknown: bool,
    returns_days: ?u16,
    late: bool,
    /// A day is needed by, and some part has no delivery time.
    timing_unknown: bool = false,
    checks: []fit.Check,
    combo: u64,
};

pub const Excluded = struct { offer: []const u8, why: []const u8 };

pub const Result = struct {
    /// Needs with nothing to buy for them: what the household has.
    covered: []const []const u8,
    /// Needs with no offer that is in stock and fits.
    missing: []const []const u8,
    excluded: []Excluded,
    combinations: u64,
    capped: bool,
    /// Too many combinations to count (combinations is then the largest number).
    overflow: bool = false,
    /// Combinations left out because their parts don't fit together.
    unfit: u64,
    cheapest: ?Basket,
    fastest: ?Basket,
    fewest: ?Basket,
};

pub const Error = error{ MissingRate, OutOfMemory };

/// The currencies of the offers with no rate given (empty: all there).
pub fn missingRates(a: Allocator, p: *const project.Project, rates: []const Rate) ![]const [3]u8 {
    var out: std.ArrayList([3]u8) = .empty;
    for (p.offers) |o| {
        if (std.mem.eql(u8, &o.currency, &p.currency)) continue;
        if (rateOf(rates, o.currency) != null) continue;
        for (out.items) |c| {
            if (std.mem.eql(u8, &c, &o.currency)) break;
        } else try out.append(a, o.currency);
    }
    return out.items;
}

fn rateOf(rates: []const Rate, c: [3]u8) ?u64 {
    for (rates) |r| if (std.mem.eql(u8, &r.currency, &c)) return r.micro;
    return null;
}

fn toProject(p: *const project.Project, rates: []const Rate, minor: u64, c: [3]u8) u64 {
    const to = money.decimals(p.currency).?;
    const from = money.decimals(c).?;
    if (std.mem.eql(u8, &c, &p.currency)) return minor;
    return money.convert(minor, from, rateOf(rates, c).?, to);
}

fn partOf(a: Allocator, p: *const project.Project, o: *const project.Offer) !fit.Part {
    return .{ .need = o.need, .label = try std.fmt.allocPrint(a, "{s} ({s}, {s})", .{ o.id, o.seller, o.title }), .spec = o.spec, .qty = p.need(o.need).?.qty };
}

/// A price without VAT, delivered to Poland: VAT is added (Polish VAT on
/// a net price from an EU shop, import VAT on goods from outside the EU,
/// both 23%).
fn addsVat(p: *const project.Project, o: *const project.Offer) bool {
    return !o.vat_included and std.mem.eql(u8, &p.country, "PL");
}

/// What one offer costs for its need, alone: price × quantity and its
/// shipping, with VAT where it is added (for picking need by need).
fn offerCost(p: *const project.Project, in: Input, o: *const project.Offer) u64 {
    const goods = toProject(p, in.rates, o.price *| p.need(o.need).?.qty, o.currency);
    const ship = toProject(p, in.rates, o.shipping, o.currency);
    const vat = if (addsVat(p, o)) money.percentOf(goods +| ship, import_vat_percent) else 0;
    return goods +| ship +| vat;
}

pub fn run(a: Allocator, p: *const project.Project, in: Input) Error!Result {
    if ((try missingRates(a, p, in.rates)).len > 0) return error.MissingRate;
    var covered: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var excluded: std.ArrayList(Excluded) = .empty;
    var buy: std.ArrayList(*const project.Need) = .empty;
    var cands: std.ArrayList([]*const project.Offer) = .empty;
    for (p.needs) |*n| {
        if (p.haveFor(n.id) != null) {
            try covered.append(a, n.id);
            continue;
        }
        var list: std.ArrayList(*const project.Offer) = .empty;
        for (p.offers) |*o| {
            if (!std.mem.eql(u8, o.need, n.id)) continue;
            if (o.in_stock) |s| if (!s) {
                try excluded.append(a, .{ .offer = o.id, .why = "out of stock" });
                continue;
            };
            const r = try fit.requires(a, n, try partOf(a, p, o));
            if (fit.worst(r) == .fail) {
                var why: []const u8 = "";
                for (r) |c| if (c.status == .fail) {
                    why = c.detail;
                    break;
                };
                try excluded.append(a, .{ .offer = o.id, .why = why });
                continue;
            }
            try list.append(a, o);
        }
        if (list.items.len == 0) try missing.append(a, n.id);
        try buy.append(a, n);
        try cands.append(a, list.items);
    }
    var res: Result = .{
        .covered = covered.items,
        .missing = missing.items,
        .excluded = excluded.items,
        .combinations = 0,
        .capped = false,
        .unfit = 0,
        .cheapest = null,
        .fastest = null,
        .fewest = null,
    };
    if (missing.items.len > 0 or buy.items.len == 0) return res;

    var total: u64 = 1;
    var capped = false;
    var overflow = false;
    for (cands.items) |c| {
        total = std.math.mul(u64, total, c.len) catch {
            capped = true;
            overflow = true;
            total = std.math.maxInt(u64);
            break;
        };
    }
    if (total > in.cap) capped = true;
    res.combinations = total;
    res.capped = capped;
    res.overflow = overflow;

    const pick = try a.alloc(*const project.Offer, buy.items.len);
    if (!capped) {
        var idx = try a.alloc(usize, buy.items.len);
        @memset(idx, 0);
        var combo: u64 = 0;
        while (combo < total) : (combo += 1) {
            for (idx, 0..) |k, i| pick[i] = cands.items[i][k];
            const b = try basket(a, p, in, pick, combo);
            if (b) |bk| {
                consider(&res, bk);
            } else res.unfit += 1;
            // the next combination: the last need's offer changes fastest
            var i = idx.len;
            while (i > 0) {
                i -= 1;
                idx[i] += 1;
                if (idx[i] < cands.items[i].len) break;
                idx[i] = 0;
            }
        }
    } else {
        // need by need: the cheapest offer, the fastest, and the seller with most needs
        for (0..3) |kind| {
            var sellers_used: std.ArrayList([]const u8) = .empty;
            for (cands.items, 0..) |c, i| {
                var best = c[0];
                for (c[1..]) |o| {
                    if (better(kind, p, in, o, best, sellers_used.items)) best = o;
                }
                pick[i] = best;
                try sellers_used.append(a, best.domain);
            }
            if (try basket(a, p, in, pick, @as(u64, kind))) |bk| consider(&res, bk) else res.unfit += 1;
        }
    }
    return res;
}

/// For a capped search: whether `o` is a better pick than `cur` for kind 0
/// (cheapest), 1 (fastest) or 2 (fewest sellers: one already used).
fn better(kind: usize, p: *const project.Project, in: Input, o: *const project.Offer, cur: *const project.Offer, used: []const []const u8) bool {
    const oc = offerCost(p, in, o);
    const cc = offerCost(p, in, cur);
    switch (kind) {
        1 => {
            const od = o.days_max orelse std.math.maxInt(u16);
            const cd = cur.days_max orelse std.math.maxInt(u16);
            if (od != cd) return od < cd;
        },
        2 => {
            const ou = inList(used, o.domain);
            const cu = inList(used, cur.domain);
            if (ou != cu) return ou;
        },
        else => {},
    }
    return oc < cc;
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// The basket of `pick` (one offer a need, in the order of the needs), or
/// null when its parts don't fit together.
fn basket(a: Allocator, p: *const project.Project, in: Input, pick: []const *const project.Offer, combo: u64) !?Basket {
    var parts: std.ArrayList(fit.Part) = .empty;
    for (p.have) |h| if (h.need.len > 0) try parts.append(a, .{ .need = h.need, .label = try std.fmt.allocPrint(a, "what you have ({s})", .{h.what}), .spec = h.spec });
    var checks: std.ArrayList(fit.Check) = .empty;
    for (pick) |o| {
        const part = try partOf(a, p, o);
        try parts.append(a, part);
        try checks.appendSlice(a, try fit.requires(a, p.need(o.need).?, part));
    }
    const set_checks = try fit.set(a, p, parts.items);
    if (fit.worst(set_checks) == .fail) return null;
    try checks.appendSlice(a, set_checks);

    const lines = try a.alloc(Line, pick.len);
    var sellers: std.ArrayList(Seller) = .empty;
    var b: Basket = .{ .lines = lines, .sellers = undefined, .total = 0, .days_min = null, .days_max = null, .days_unknown = false, .returns_days = null, .late = false, .checks = checks.items, .combo = combo };
    for (pick, 0..) |o, i| {
        const qty = p.need(o.need).?.qty;
        const goods = toProject(p, in.rates, o.price *| qty, o.currency);
        const outside = !project.inEu(o.ships_from);
        const vat = if (addsVat(p, o)) money.percentOf(goods, import_vat_percent) else 0;
        lines[i] = .{ .offer = o, .goods = goods, .vat = vat };
        const ship = toProject(p, in.rates, o.shipping, o.currency);
        const s = for (sellers.items) |*x| {
            if (std.mem.eql(u8, x.domain, o.domain)) break x;
        } else blk: {
            try sellers.append(a, .{ .domain = o.domain, .name = o.seller });
            break :blk &sellers.items[sellers.items.len - 1];
        };
        s.goods +|= goods;
        s.vat +|= vat;
        s.shipping = @max(s.shipping, ship);
        if (o.free_shipping_over) |f| {
            const conv = toProject(p, in.rates, f, o.currency);
            if (s.free_over == null or conv < s.free_over.?) {
                s.free_over = conv;
                var fb: [40]u8 = undefined;
                const own = try std.fmt.allocPrint(a, "{s} {s}", .{ money.fmtAmount(&fb, f, money.decimals(o.currency).?), &o.currency });
                s.free_over_text = if (std.mem.eql(u8, &o.currency, &p.currency))
                    own
                else
                    try std.fmt.allocPrint(a, "{s} ({s} {s})", .{ own, money.fmtAmount(&fb, conv, money.decimals(p.currency).?), &p.currency });
            }
        }
        if (outside) s.outside_eu = true;
        if (addsVat(p, o)) s.net = true;
        if (!o.vat_included) s.net_any = true;
        if (o.days_max) |mx| {
            b.days_max = @max(b.days_max orelse 0, mx);
            b.days_min = @max(b.days_min orelse 0, o.days_min.?);
        } else b.days_unknown = true;
        if (o.returns_days) |r| b.returns_days = @min(b.returns_days orelse r, r);
    }
    for (sellers.items) |*s| {
        // free shipping from an order value: what the shop charges for the
        // goods, so with the VAT a net-priced EU shop adds (import VAT is
        // paid at the border, not to the shop)
        if (s.free_over) |f| {
            const order = if (s.net and !s.outside_eu) s.goods +| s.vat else s.goods;
            if (order >= f) {
                s.shipping = 0;
                s.shipping_note = try std.fmt.allocPrint(a, "free above {s}", .{s.free_over_text});
            } else s.shipping_note = try std.fmt.allocPrint(a, "free above {s}; this order is under it", .{s.free_over_text});
        }
        // VAT is due on the transport too (import VAT on goods and transport)
        if (s.net) {
            s.shipping_vat = money.percentOf(s.shipping, import_vat_percent);
            s.vat +|= s.shipping_vat;
        }
        b.total +|= s.goods +| s.vat +| s.shipping;
        if (!s.outside_eu) continue;
        const eur_cents: ?u64 = if (std.mem.eql(u8, &p.currency, "EUR"))
            s.goods
        else if (rateOf(in.rates, "EUR".*)) |r|
            money.convert(s.goods, money.decimals(p.currency).?, @divFloor(@as(u64, 1_000_000_000_000), r), 2)
        else
            null;
        if (eur_cents) |c| {
            if (c > customs_threshold_eur_cents) s.customs = "customs duty may apply: goods from outside the EU over EUR 150";
        } else s.customs = "customs duty may apply above EUR 150 of goods from outside the EU; no EUR rate was given to check";
    }
    if (!std.mem.eql(u8, &p.country, "PL")) {
        for (sellers.items) |*s| {
            if (s.outside_eu)
                s.vat_note = "import VAT isn't added: shopmcp knows Poland's rate only"
            else if (s.net_any)
                s.vat_note = "VAT isn't added to its prices without VAT: shopmcp knows Poland's rate only";
        }
    }
    b.sellers = sellers.items;
    if (in.need_by) |nb| if (in.today) |td| {
        if (b.days_unknown) {
            b.late = false;
            b.timing_unknown = true;
        } else if (b.days_max) |mx| b.late = td + mx > nb;
    };
    return b;
}

fn consider(res: *Result, b: Basket) void {
    if (res.cheapest == null or lessCheap(b, res.cheapest.?)) res.cheapest = b;
    if (res.fastest == null or lessFast(b, res.fastest.?)) res.fastest = b;
    if (res.fewest == null or lessFew(b, res.fewest.?)) res.fewest = b;
}

fn slowest(b: Basket) u32 {
    return if (b.days_unknown) std.math.maxInt(u32) else b.days_max orelse 0;
}

/// On time first, then a basket whose timing isn't known, then late.
fn timing(b: Basket) u2 {
    return if (b.late) 2 else if (b.timing_unknown) 1 else 0;
}

fn lessCheap(x: Basket, y: Basket) bool {
    if (timing(x) != timing(y)) return timing(x) < timing(y);
    if (x.total != y.total) return x.total < y.total;
    return x.combo < y.combo;
}

fn lessFast(x: Basket, y: Basket) bool {
    if (slowest(x) != slowest(y)) return slowest(x) < slowest(y);
    if (x.total != y.total) return x.total < y.total;
    return x.combo < y.combo;
}

fn lessFew(x: Basket, y: Basket) bool {
    if (x.sellers.len != y.sellers.len) return x.sellers.len < y.sellers.len;
    return lessCheap(x, y);
}

// ---- tests ----

const t = std.testing;
const jv = @import("jv.zig");

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    p: project.Project = undefined,

    fn a(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }

    fn plan(fx: *Fx, json: []const u8) !void {
        var d: project.Diag = .{};
        fx.p = project.planFromJson(&d, fx.a(), jv.parse(fx.a(), json)) catch |e| {
            std.debug.print("{s}\n", .{d.what});
            return e;
        };
    }

    fn offer(fx: *Fx, json: []const u8) !void {
        var d: project.Diag = .{};
        const id = try std.fmt.allocPrint(fx.a(), "o{d}", .{fx.p.next_offer});
        const o = project.offerFromJson(&d, fx.a(), &fx.p, jv.parse(fx.a(), json).?, id) catch |e| {
            std.debug.print("{s}\n", .{d.what});
            return e;
        };
        const list = try fx.a().alloc(project.Offer, fx.p.offers.len + 1);
        @memcpy(list[0..fx.p.offers.len], fx.p.offers);
        list[fx.p.offers.len] = o;
        fx.p.offers = list;
        fx.p.next_offer += 1;
    }
};

fn ids(a: Allocator, b: Basket) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (b.lines, 0..) |l, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, l.offer.id);
    }
    return out.items;
}

test "shipping_once_a_seller_import_vat_and_the_three_baskets" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"hat","what":"4G HAT"},{"id":"ant","what":"antenna","qty":2}]}
    );
    // o1, o2: one Polish shop, 15 PLN shipping each line: counted once
    try fx.offer("{\"need\":\"hat\",\"seller\":\"Kram\",\"domain\":\"kram.example\",\"title\":\"HAT\",\"url\":\"https://kram.example/h\",\"price\":\"300\",\"currency\":\"PLN\",\"shipping\":\"15\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":1,\"max\":2},\"returns_days\":14}");
    try fx.offer("{\"need\":\"ant\",\"seller\":\"Kram\",\"domain\":\"kram.example\",\"title\":\"Antenna\",\"url\":\"https://kram.example/a\",\"price\":\"20\",\"currency\":\"PLN\",\"shipping\":\"15\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":1,\"max\":2},\"returns_days\":14}");
    // o3: from China, 50 USD without VAT, free shipping, slow
    try fx.offer("{\"need\":\"hat\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"HAT\",\"url\":\"https://far.example/h\",\"price\":\"50\",\"currency\":\"USD\",\"vat_included\":false,\"shipping\":\"0\",\"ships_from\":\"CN\",\"delivery_days\":{\"min\":10,\"max\":20}}");
    // o4: a German shop's antenna in EUR, 5 EUR shipping
    try fx.offer("{\"need\":\"ant\",\"seller\":\"Teile\",\"domain\":\"teile.example\",\"title\":\"Antenne\",\"url\":\"https://teile.example/a\",\"price\":\"3\",\"currency\":\"EUR\",\"shipping\":\"5\",\"ships_from\":\"DE\",\"delivery_days\":{\"min\":3,\"max\":4}}");
    const rates = [_]Rate{ .{ .currency = "USD".*, .micro = 4_000_000 }, .{ .currency = "EUR".*, .micro = 4_250_000 } };
    const r = try run(fx.a(), &fx.p, .{ .rates = &rates });
    try t.expectEqual(@as(u64, 4), r.combinations);
    try t.expect(!r.capped);
    // the Polish shop alone: 300 + 2×20 + 15 shipping once = 355.00
    const few = r.fewest.?;
    try t.expectEqualStrings("o1,o2", try ids(fx.a(), few));
    try t.expectEqual(@as(u64, 35500), few.total);
    try t.expectEqual(@as(usize, 1), few.sellers.len);
    try t.expectEqual(@as(u64, 1500), few.sellers[0].shipping);
    // the fastest is the same basket: 2 days
    try t.expectEqual(@as(?u16, 2), r.fastest.?.days_max);
    // cheapest: China's HAT (50 USD = 200 PLN, +23% VAT = 246) + German antennas (2×3 EUR = 25.50, +5 EUR shipping = 21.25)
    const cheap = r.cheapest.?;
    try t.expectEqualStrings("o3,o4", try ids(fx.a(), cheap));
    try t.expectEqual(@as(u64, 20000 + 4600 + 2550 + 2125), cheap.total);
    try t.expectEqual(@as(?u16, 20), cheap.days_max);
    // 200 PLN of goods from China at 4.25 PLN/EUR is 47.06 EUR: under the customs threshold
    for (cheap.sellers) |s| try t.expectEqualStrings("", s.customs);
    try t.expect(cheap.returns_days == null);
}

test "free_shipping_from_an_order_value_under_at_above_and_in_another_currency" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"}]}");
    // a shop that ships free from 500.00 PLN; shipping 13.99 otherwise
    const cases = [_]struct { a: []const u8, b: []const u8, ship: u64, note: []const u8 }{
        .{ .a = "200", .b = "100", .ship = 1399, .note = "free above 500.00 PLN; this order is under it" },
        .{ .a = "400", .b = "100", .ship = 0, .note = "free above 500.00 PLN" },
        .{ .a = "847.69", .b = "100", .ship = 0, .note = "free above 500.00 PLN" },
    };
    for (cases) |c| {
        fx.p.offers = &.{};
        fx.p.next_offer = 1;
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"a\",\"seller\":\"Shop\",\"domain\":\"shop.example\",\"title\":\"A\",\"url\":\"https://shop.example/a\",\"price\":\"{s}\",\"currency\":\"PLN\",\"shipping\":\"13.99\",\"free_shipping_over\":\"500\",\"ships_from\":\"PL\"}}", .{c.a}));
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"b\",\"seller\":\"Shop\",\"domain\":\"shop.example\",\"title\":\"B\",\"url\":\"https://shop.example/b\",\"price\":\"{s}\",\"currency\":\"PLN\",\"shipping\":\"13.99\",\"ships_from\":\"PL\"}}", .{c.b}));
        const r = try run(fx.a(), &fx.p, .{});
        const s = r.cheapest.?.sellers[0];
        try t.expectEqual(c.ship, s.shipping);
        try t.expectEqualStrings(c.note, s.shipping_note);
        try t.expectEqual(s.goods + c.ship, r.cheapest.?.total);
    }
    // a threshold in euro, compared in złoty: 100 EUR at 4.25 is 425.00 PLN
    for ([_]struct { price: []const u8, ship: u64 }{ .{ .price = "400", .ship = 2125 }, .{ .price = "403.75", .ship = 0 } }) |c| {
        fx.p.offers = &.{};
        fx.p.next_offer = 1;
        try fx.offer("{\"need\":\"a\",\"seller\":\"Teile\",\"domain\":\"teile.example\",\"title\":\"A\",\"url\":\"https://teile.example/a\",\"price\":\"5\",\"currency\":\"EUR\",\"shipping\":\"5\",\"free_shipping_over\":\"100\",\"ships_from\":\"DE\"}");
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"b\",\"seller\":\"Teile\",\"domain\":\"teile.example\",\"title\":\"B\",\"url\":\"https://teile.example/b\",\"price\":\"{s}\",\"currency\":\"PLN\",\"ships_from\":\"DE\"}}", .{c.price}));
        const r = try run(fx.a(), &fx.p, .{ .rates = &.{.{ .currency = "EUR".*, .micro = 4_250_000 }} });
        const s = r.cheapest.?.sellers[0];
        // goods: 5 EUR (21.25 PLN) + the B line: 421.25 is under 425.00, 425.00 is at it
        try t.expectEqual(c.ship, s.shipping);
        try t.expect(std.mem.indexOf(u8, s.shipping_note, "free above 100.00 EUR (425.00 PLN)") != null);
    }
}

test "audit_a_net_priced_sellers_free_shipping_is_reached_by_the_gross_order" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"}]}");
    // free from 500.00, prices without VAT: 450.00 net is 553.50 with 23%
    const cases = [_]struct { from: []const u8, price: []const u8, ship: u64 }{
        .{ .from = "DE", .price = "450", .ship = 0 },
        // 400.00 net is 492.00: under it, shipping and its VAT charged
        .{ .from = "DE", .price = "400", .ship = 2000 },
        // from outside the EU the VAT is paid at the border, not to the shop
        .{ .from = "CN", .price = "450", .ship = 2000 },
    };
    for (cases) |c| {
        fx.p.offers = &.{};
        fx.p.next_offer = 1;
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"a\",\"seller\":\"Netto\",\"domain\":\"netto.example\",\"title\":\"A\",\"url\":\"https://netto.example/a\",\"price\":\"{s}\",\"currency\":\"PLN\",\"vat_included\":false,\"shipping\":\"20\",\"free_shipping_over\":\"500\",\"ships_from\":\"{s}\"}}", .{ c.price, c.from }));
        const r = try run(fx.a(), &fx.p, .{});
        const s = r.cheapest.?.sellers[0];
        try t.expectEqual(c.ship, s.shipping);
        try t.expectEqual(money.percentOf(c.ship, import_vat_percent), s.shipping_vat);
    }
}

test "customs_flag_and_a_missing_rate" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"sdr\",\"what\":\"SDR\"}]}");
    try fx.offer("{\"need\":\"sdr\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"SDR\",\"url\":\"https://far.example/s\",\"price\":\"200\",\"currency\":\"USD\",\"ships_from\":\"US\"}");
    try t.expectError(error.MissingRate, run(fx.a(), &fx.p, .{}));
    const missing = try missingRates(fx.a(), &fx.p, &.{});
    try t.expectEqualStrings("USD", &missing[0]);
    const r = try run(fx.a(), &fx.p, .{ .rates = &.{ .{ .currency = "USD".*, .micro = 4_000_000 }, .{ .currency = "EUR".*, .micro = 4_250_000 } } });
    try t.expect(std.mem.indexOf(u8, r.cheapest.?.sellers[0].customs, "customs duty may apply") != null);
    // VAT included in the price: nothing added
    try t.expectEqual(@as(u64, 80000), r.cheapest.?.total);
    const no_eur = try run(fx.a(), &fx.p, .{ .rates = &.{.{ .currency = "USD".*, .micro = 4_000_000 }} });
    try t.expect(std.mem.indexOf(u8, no_eur.cheapest.?.sellers[0].customs, "no EUR rate") != null);
    // out of stock and unfit offers are left out, with why; a need with none left is missing
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"lora\",\"what\":\"LoRa\",\"requires\":{\"band\":\"868\"}}]}");
    fx.p.offers = &.{};
    try fx.offer("{\"need\":\"lora\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"915 node\",\"url\":\"https://a.example/x\",\"price\":\"100\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"band\":\"915\"}}");
    try fx.offer("{\"need\":\"lora\",\"seller\":\"B\",\"domain\":\"b.example\",\"title\":\"868 node\",\"url\":\"https://b.example/x\",\"price\":\"100\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"in_stock\":false,\"spec\":{\"band\":\"868\"}}");
    const m = try run(fx.a(), &fx.p, .{});
    try t.expectEqual(@as(usize, 1), m.missing.len);
    try t.expectEqual(@as(usize, 2), m.excluded.len);
    try t.expectEqualStrings("out of stock", m.excluded[1].why);
    try t.expect(m.cheapest == null);
}

test "what_the_household_has_is_not_bought_and_unfit_sets_are_left_out" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"pi","what":"Raspberry Pi"},{"id":"hat","what":"HAT"},{"id":"ups","what":"UPS"}],
        \\ "have":[{"what":"Pi 4","need":"pi","spec":{"pins":["GPIO2","GPIO3"]}}]}
    );
    // o1 clashes with the Pi's own I2C pins: every set with it is unfit
    try fx.offer("{\"need\":\"hat\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"HAT on I2C\",\"url\":\"https://a.example/1\",\"price\":\"10\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO2\"]}}");
    try fx.offer("{\"need\":\"hat\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"HAT on UART\",\"url\":\"https://a.example/2\",\"price\":\"20\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO14\"]}}");
    try fx.offer("{\"need\":\"ups\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"UPS\",\"url\":\"https://a.example/3\",\"price\":\"30\",\"currency\":\"PLN\",\"ships_from\":\"PL\"}");
    const r = try run(fx.a(), &fx.p, .{});
    try t.expectEqualStrings("pi", r.covered[0]);
    try t.expectEqual(@as(u64, 2), r.combinations);
    try t.expectEqual(@as(u64, 1), r.unfit);
    try t.expectEqualStrings("o2,o3", try ids(fx.a(), r.cheapest.?));
}

test "a_search_above_the_cap_picks_need_by_need_and_says_so" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"}]}");
    for (0..3) |i| {
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"a\",\"seller\":\"S{d}\",\"domain\":\"s{d}.example\",\"title\":\"A\",\"url\":\"https://s{d}.example/a\",\"price\":\"{d}\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"delivery_days\":{{\"min\":1,\"max\":{d}}}}}", .{ i, i, i, 10 + i, 3 - i }));
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"b\",\"seller\":\"S{d}\",\"domain\":\"s{d}.example\",\"title\":\"B\",\"url\":\"https://s{d}.example/b\",\"price\":\"{d}\",\"currency\":\"PLN\",\"ships_from\":\"PL\"}}", .{ i, i, i, 20 - i }));
    }
    const full = try run(fx.a(), &fx.p, .{});
    try t.expect(!full.capped);
    try t.expectEqual(@as(u64, 9), full.combinations);
    const capped = try run(fx.a(), &fx.p, .{ .cap = 4 });
    try t.expect(capped.capped);
    // need by need: A from S0 (10), B from S2 (18): the same as the full search's cheapest
    try t.expectEqual(full.cheapest.?.total, capped.cheapest.?.total);
    try t.expect(capped.fewest != null and capped.fastest != null);
}

test "need_by_marks_a_late_basket_and_the_cheapest_prefers_one_on_time" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"}]}");
    try fx.offer("{\"need\":\"a\",\"seller\":\"Slow\",\"domain\":\"slow.example\",\"title\":\"A\",\"url\":\"https://slow.example/a\",\"price\":\"10\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":10,\"max\":14}}");
    try fx.offer("{\"need\":\"a\",\"seller\":\"Quick\",\"domain\":\"quick.example\",\"title\":\"A\",\"url\":\"https://quick.example/a\",\"price\":\"30\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":1,\"max\":2}}");
    const today = project.dayNumber("2026-12-19").?;
    const r = try run(fx.a(), &fx.p, .{ .today = today, .need_by = today + 5 });
    try t.expectEqualStrings("o2", try ids(fx.a(), r.cheapest.?));
    try t.expect(!r.cheapest.?.late);
    const loose = try run(fx.a(), &fx.p, .{ .today = today, .need_by = today + 30 });
    try t.expectEqualStrings("o1", try ids(fx.a(), loose.cheapest.?));
}

test "audit_net_prices_get_vat_import_vat_covers_shipping_and_the_capped_pick_counts_qty" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"part","what":"part","qty":10}]}
    );
    // a Polish shop's net price: 10 × 100 + 23% VAT = 1230.00
    try fx.offer("{\"need\":\"part\",\"seller\":\"Net\",\"domain\":\"net.example\",\"title\":\"part\",\"url\":\"https://net.example/p\",\"price\":\"100\",\"currency\":\"PLN\",\"vat_included\":false,\"shipping\":\"0\",\"ships_from\":\"PL\"}");
    const r = try run(fx.a(), &fx.p, .{});
    try t.expectEqual(@as(u64, 123000), r.cheapest.?.total);

    var fy: Fx = .{ .arena = .init(t.allocator) };
    defer fy.arena.deinit();
    try fy.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"part","what":"part"}]}
    );
    // from China without VAT: VAT on goods and transport, (200 + 40) × 1.23 = 295.20
    try fy.offer("{\"need\":\"part\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"part\",\"url\":\"https://far.example/p\",\"price\":\"200\",\"currency\":\"PLN\",\"vat_included\":false,\"shipping\":\"40\",\"ships_from\":\"CN\"}");
    const r2 = try run(fy.a(), &fy.p, .{});
    try t.expectEqual(@as(u64, 29520), r2.cheapest.?.total);

    var fz: Fx = .{ .arena = .init(t.allocator) };
    defer fz.arena.deinit();
    try fz.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"part","what":"part","qty":10}]}
    );
    // A: 10 × 10 + 20 shipping = 120; B: 10 × 13, free = 130. Capped, the pick must still be A.
    try fz.offer("{\"need\":\"part\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"part\",\"url\":\"https://a.example/p\",\"price\":\"10\",\"currency\":\"PLN\",\"shipping\":\"20\",\"ships_from\":\"PL\"}");
    try fz.offer("{\"need\":\"part\",\"seller\":\"B\",\"domain\":\"b.example\",\"title\":\"part\",\"url\":\"https://b.example/p\",\"price\":\"13\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\"}");
    const r3 = try run(fz.a(), &fz.p, .{ .cap = 0 });
    try t.expect(r3.capped);
    try t.expectEqual(@as(u64, 12000), r3.cheapest.?.total);
}

test "audit_unknown_delivery_after_on_time_the_vat_note_stays_and_an_overflowing_count_says_so" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"part","what":"part"}]}
    );
    try fx.offer("{\"need\":\"part\",\"seller\":\"Cheap\",\"domain\":\"cheap.example\",\"title\":\"part\",\"url\":\"https://cheap.example/p\",\"price\":\"10\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\"}");
    try fx.offer("{\"need\":\"part\",\"seller\":\"Sure\",\"domain\":\"sure.example\",\"title\":\"part\",\"url\":\"https://sure.example/p\",\"price\":\"20\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":1,\"max\":2}}");
    const r = try run(fx.a(), &fx.p, .{ .today = 100, .need_by = 105 });
    try t.expectEqualStrings("o2", r.cheapest.?.lines[0].offer.id);
    try t.expect(r.cheapest.?.timing_unknown == false);
    // with no offer on time: one whose delivery isn't known ranks before a late one
    var fl: Fx = .{ .arena = .init(t.allocator) };
    defer fl.arena.deinit();
    try fl.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"part","what":"part"}]}
    );
    try fl.offer("{\"need\":\"part\",\"seller\":\"Late\",\"domain\":\"late.example\",\"title\":\"part\",\"url\":\"https://late.example/p\",\"price\":\"5\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\",\"delivery_days\":{\"min\":10,\"max\":14}}");
    try fl.offer("{\"need\":\"part\",\"seller\":\"Vague\",\"domain\":\"vague.example\",\"title\":\"part\",\"url\":\"https://vague.example/p\",\"price\":\"20\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\"}");
    const rl = try run(fl.a(), &fl.p, .{ .today = 100, .need_by = 105 });
    try t.expectEqualStrings("o2", rl.cheapest.?.lines[0].offer.id);
    try t.expect(rl.cheapest.?.timing_unknown and !rl.cheapest.?.late);

    var fy: Fx = .{ .arena = .init(t.allocator) };
    defer fy.arena.deinit();
    try fy.plan(
        \\{"name":"p","purpose":"x","country":"DE","currency":"EUR","needs":[{"id":"part","what":"part"}]}
    );
    try fy.offer("{\"need\":\"part\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"part\",\"url\":\"https://far.example/p\",\"price\":\"200\",\"currency\":\"EUR\",\"vat_included\":false,\"shipping\":\"0\",\"ships_from\":\"CN\"}");
    const r2 = try run(fy.a(), &fy.p, .{});
    try t.expect(std.mem.indexOf(u8, r2.cheapest.?.sellers[0].customs, "customs duty") != null);
    try t.expect(std.mem.indexOf(u8, r2.cheapest.?.sellers[0].vat_note, "import VAT isn't added") != null);

    var fz: Fx = .{ .arena = .init(t.allocator) };
    defer fz.arena.deinit();
    var plan_json: std.ArrayList(u8) = .empty;
    try plan_json.appendSlice(fz.a(), "{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[");
    for (0..20) |i| {
        if (i > 0) try plan_json.append(fz.a(), ',');
        try plan_json.print(fz.a(), "{{\"id\":\"n{d}\",\"what\":\"n\"}}", .{i});
    }
    try plan_json.appendSlice(fz.a(), "]}");
    try fz.plan(plan_json.items);
    for (0..20) |i| for (0..25) |k| {
        try fz.offer(try std.fmt.allocPrint(fz.a(), "{{\"need\":\"n{d}\",\"seller\":\"S{d}\",\"domain\":\"s{d}.example\",\"title\":\"x\",\"url\":\"https://s{d}.example/x\",\"price\":\"1\",\"currency\":\"PLN\",\"shipping\":\"0\",\"ships_from\":\"PL\"}}", .{ i, k, k, k }));
    };
    const r3 = try run(fz.a(), &fz.p, .{});
    try t.expect(r3.capped and r3.overflow);
    try t.expectEqual(std.math.maxInt(u64), r3.combinations);
}
