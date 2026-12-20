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
/// The most work (`workOf`: each set's needs and the pairs of needs whose
/// offers can clash) a search does trying sets one by one; above it, each
/// kind of basket is picked need by need too.
pub const default_work_cap: u64 = 5_000_000;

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
    work_cap: u64 = default_work_cap,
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
    /// Its goods' value without VAT (what customs duty is reckoned on;
    /// VAT is taken out at Poland's rate only).
    goods_net: u64 = 0,
    /// Some of goods_net is a price with VAT whose rate isn't known (a
    /// project delivered outside Poland): the value without VAT is lower.
    net_unknown: bool = false,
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
    /// The work of trying every set (`workOf`); 0 when not worked out
    /// (too many combinations).
    work: u64 = 0,
    /// Pairs of needs whose offers can clash (pins, linked facts).
    pairs: usize = 0,
    /// No set was found whose parts fit together (every set tried, or,
    /// above the cap, the next-best offers tried need by need).
    none_fit: bool = false,
    /// Combinations left out because their parts don't fit together.
    unfit: u64,
    cheapest: ?Basket,
    fastest: ?Basket,
    fewest: ?Basket,
};

pub const Error = error{ MissingRate, OutOfMemory };

/// The needs split for a search: what the household covers, what has no
/// offer that is in stock and fits, the offers left out (with why), and
/// for each need to buy, its candidate offers.
const Split = struct {
    covered: [][]const u8,
    missing: [][]const u8,
    excluded: []Excluded,
    buy: []*const project.Need,
    cands: [][]*const project.Offer,
};

fn split(a: Allocator, p: *const project.Project) Error!Split {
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
    return .{ .covered = covered.items, .missing = missing.items, .excluded = excluded.items, .buy = buy.items, .cands = cands.items };
}

/// The currencies with no rate given among the offers a comparison prices
/// (empty: all there).
pub fn missingRates(a: Allocator, p: *const project.Project, rates: []const Rate) ![]const [3]u8 {
    return missingIn(a, p, try split(a, p), rates);
}

/// Only candidates are priced: offers out of stock, failing what their
/// need requires, or for a need the household covers are not, and nothing
/// is when some need has no candidate.
fn missingIn(a: Allocator, p: *const project.Project, sp: Split, rates: []const Rate) ![]const [3]u8 {
    var out: std.ArrayList([3]u8) = .empty;
    if (sp.missing.len > 0) return out.items;
    for (sp.cands) |list| for (list) |o| {
        if (std.mem.eql(u8, &o.currency, &p.currency)) continue;
        if (rateOf(rates, o.currency) != null) continue;
        for (out.items) |c| {
            if (std.mem.eql(u8, &c, &o.currency)) break;
        } else try out.append(a, o.currency);
    };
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

/// What the search needs of one candidate offer, worked out once: its
/// line's money in the project's currency, its seller (as a number), its
/// delivery and its draw for the power budget.
const Cand = struct {
    /// The offer alone for its need, as delivered (`offerCost`).
    cost: u64,
    goods: u64,
    vat: u64,
    ship: u64,
    free_over: ?u64,
    seller: u32,
    outside: bool,
    net: bool,
    days_max: ?u16,
    power: ?f64,
};

/// Two needs to buy whose offers can clash (a pin used twice, or a linked
/// fact that doesn't match): `fails[k * cols + m]` for offer k of need `i`
/// with offer m of need `j` (i < j).
const PairFail = struct { i: usize, j: usize, cols: usize, fails: []const bool };

/// Which sets fail the set checks (fit.set), worked out once from the
/// facts so that a set is checked by lookups: what the household has
/// against itself, each offer against what the household has, the pairs
/// of offers that can clash, and the power budget.
const Fits = struct {
    base_fail: bool,
    /// [need to buy][candidate]: fails with what the household has.
    single: []const []const bool,
    pairs: []const PairFail,
    /// [j * n + i] for j < i: where needs j and i are in `pairs`.
    pair_at: []const ?u32,
    n: usize,
    budget: ?f64,
    /// The draw of what the household has, summed in the set's order.
    fixed_power: f64,

    /// Whether offer kj of need j and offer ki of need i (j < i) clash.
    fn pairFails(f: *const Fits, j: usize, kj: usize, i: usize, ki: usize) bool {
        const at = f.pair_at[j * f.n + i] orelse return false;
        const pf = f.pairs[at];
        return pf.fails[kj * pf.cols + ki];
    }

    /// Whether the set `idx` (a candidate a need to buy) fails: exactly
    /// when fit.set on it (with what the household has) has a failed check.
    fn fails(f: *const Fits, cands: []const []const Cand, idx: []const usize) bool {
        if (f.base_fail) return true;
        for (idx, 0..) |k, i| if (f.single[i][k]) return true;
        for (f.pairs) |pf| if (pf.fails[idx[pf.i] * pf.cols + idx[pf.j]]) return true;
        if (f.budget) |b| {
            var sum = f.fixed_power;
            for (idx, 0..) |k, i| if (cands[i][k].power) |w| {
                sum += w;
            };
            if (sum > b) return true;
        }
        return false;
    }
};

/// One side of a link: what the household has, or a need to buy.
const Side = union(enum) { fixed: project.Spec, buy: usize };

fn sideOf(p: *const project.Project, buy: []const *const project.Need, id: []const u8) ?Side {
    if (p.haveFor(id)) |h| return .{ .fixed = h.spec };
    for (buy, 0..) |n, i| if (std.mem.eql(u8, n.id, id)) return .{ .buy = i };
    return null;
}

fn linkFails(via: []const u8, x: project.Spec, y: project.Spec) bool {
    const xv = project.specGet(x, via) orelse return false;
    const yv = project.specGet(y, via) orelse return false;
    return fit.linkStatus(xv, yv) == .fail;
}

fn fitsOf(a: Allocator, p: *const project.Project, sp: Split) !Fits {
    const n = sp.buy.len;
    // what the household has, as fit.set sees it (things that cover a need)
    var fixed: std.ArrayList(fit.Part) = .empty;
    for (p.have) |h| if (h.need.len > 0) try fixed.append(a, .{ .need = h.need, .label = "", .spec = h.spec });
    var base_fail = false;
    var fixed_power: f64 = 0;
    for (fixed.items, 0..) |x, i| {
        if (fit.powerTerm(x)) |w| fixed_power += w;
        for (fixed.items[i + 1 ..]) |y| if (fit.pinsClash(x.spec, y.spec)) {
            base_fail = true;
        };
    }
    const single = try a.alloc([]bool, n);
    for (sp.cands, 0..) |list, i| {
        single[i] = try a.alloc(bool, list.len);
        for (list, 0..) |o, k| {
            single[i][k] = for (fixed.items) |x| {
                if (fit.pinsClash(o.spec, x.spec)) break true;
            } else false;
        }
    }
    // links: between two things the household has, one of them and a need
    // to buy, or two needs to buy (gathered per pair)
    const vias = try a.alloc(std.ArrayList([]const u8), n * n);
    @memset(vias, .empty);
    for (p.needs) |nd| for (nd.links) |l| {
        const x = sideOf(p, sp.buy, nd.id) orelse continue;
        const y = sideOf(p, sp.buy, l.to) orelse continue;
        switch (x) {
            .fixed => |xs| switch (y) {
                .fixed => |ys| if (linkFails(l.via, xs, ys)) {
                    base_fail = true;
                },
                .buy => |j| for (sp.cands[j], 0..) |o, k| if (linkFails(l.via, xs, o.spec)) {
                    single[j][k] = true;
                },
            },
            .buy => |i| switch (y) {
                .fixed => |ys| for (sp.cands[i], 0..) |o, k| if (linkFails(l.via, o.spec, ys)) {
                    single[i][k] = true;
                },
                .buy => |j| try vias[@min(i, j) * n + @max(i, j)].append(a, l.via),
            },
        }
    };
    var pairs: std.ArrayList(PairFail) = .empty;
    const pair_at = try a.alloc(?u32, n * n);
    @memset(pair_at, null);
    for (0..n) |i| for (i + 1..n) |j| {
        const ci = sp.cands[i];
        const cj = sp.cands[j];
        const links = vias[i * n + j].items;
        const fails = try a.alloc(bool, ci.len * cj.len);
        var any = false;
        for (ci, 0..) |x, k| for (cj, 0..) |y, m| {
            var f = fit.pinsClash(x.spec, y.spec);
            if (!f) for (links) |via| if (linkFails(via, x.spec, y.spec)) {
                f = true;
                break;
            };
            fails[k * cj.len + m] = f;
            any = any or f;
        };
        if (!any) {
            a.free(fails);
            continue;
        }
        pair_at[i * n + j] = @intCast(pairs.items.len);
        try pairs.append(a, .{ .i = i, .j = j, .cols = cj.len, .fails = fails });
    };
    return .{ .base_fail = base_fail, .single = single, .pairs = pairs.items, .pair_at = pair_at, .n = n, .budget = p.power_budget_w, .fixed_power = fixed_power };
}

fn candsOf(a: Allocator, p: *const project.Project, in: Input, sp: Split) !struct { cands: []const []const Cand, sellers: usize } {
    var domains: std.ArrayList([]const u8) = .empty;
    const out = try a.alloc([]Cand, sp.cands.len);
    for (sp.cands, 0..) |list, i| {
        out[i] = try a.alloc(Cand, list.len);
        for (list, 0..) |o, k| {
            const goods = toProject(p, in.rates, o.price *| sp.buy[i].qty, o.currency);
            const seller: u32 = for (domains.items, 0..) |d, x| {
                if (std.mem.eql(u8, d, o.domain)) break @intCast(x);
            } else blk: {
                try domains.append(a, o.domain);
                break :blk @intCast(domains.items.len - 1);
            };
            out[i][k] = .{
                .cost = offerCost(p, in, o),
                .goods = goods,
                .vat = if (addsVat(p, o)) money.percentOf(goods, import_vat_percent) else 0,
                .ship = toProject(p, in.rates, o.shipping, o.currency),
                .free_over = if (o.free_shipping_over) |f| toProject(p, in.rates, f, o.currency) else null,
                .seller = seller,
                .outside = !project.inEu(o.ships_from),
                .net = addsVat(p, o),
                .days_max = o.days_max,
                .power = fit.powerTerm(.{ .need = o.need, .label = "", .spec = o.spec, .qty = sp.buy[i].qty }),
            };
        }
    }
    return .{ .cands = out, .sellers = domains.items.len };
}

/// What the three kinds of basket are ranked by: for a set that fits,
/// worked out as `basket` does without building it.
const Score = struct {
    total: u64,
    days_max: ?u16,
    days_unknown: bool,
    late: bool,
    timing_unknown: bool,
    sellers: usize,
    combo: u64,
};

fn scoreOf(b: Basket) Score {
    return .{ .total = b.total, .days_max = b.days_max, .days_unknown = b.days_unknown, .late = b.late, .timing_unknown = b.timing_unknown, .sellers = b.sellers.len, .combo = b.combo };
}

/// Scratch for scoring sets: a slot a seller, reused from set to set.
const Scorer = struct {
    goods: []u64,
    vat: []u64,
    ship: []u64,
    free_over: []?u64,
    outside: []bool,
    net: []bool,
    /// The set a slot was last filled for.
    stamp: []u64,
    touched: []u32,

    fn init(a: Allocator, sellers: usize, needs: usize) !Scorer {
        const s: Scorer = .{
            .goods = try a.alloc(u64, sellers),
            .vat = try a.alloc(u64, sellers),
            .ship = try a.alloc(u64, sellers),
            .free_over = try a.alloc(?u64, sellers),
            .outside = try a.alloc(bool, sellers),
            .net = try a.alloc(bool, sellers),
            .stamp = try a.alloc(u64, sellers),
            .touched = try a.alloc(u32, needs),
        };
        @memset(s.stamp, std.math.maxInt(u64));
        return s;
    }

    /// The set `idx`, totalled and timed as `basket` does.
    fn score(s: *Scorer, in: Input, cands: []const []const Cand, idx: []const usize, combo: u64) Score {
        var n_touched: usize = 0;
        var days_max: ?u16 = null;
        var days_unknown = false;
        for (idx, 0..) |k, i| {
            const c = cands[i][k];
            const d = c.seller;
            if (s.stamp[d] != combo) {
                s.stamp[d] = combo;
                s.goods[d] = 0;
                s.vat[d] = 0;
                s.ship[d] = 0;
                s.free_over[d] = null;
                s.outside[d] = false;
                s.net[d] = false;
                s.touched[n_touched] = d;
                n_touched += 1;
            }
            s.goods[d] +|= c.goods;
            s.vat[d] +|= c.vat;
            s.ship[d] = @max(s.ship[d], c.ship);
            if (c.free_over) |f| if (s.free_over[d] == null or f < s.free_over[d].?) {
                s.free_over[d] = f;
            };
            if (c.outside) s.outside[d] = true;
            if (c.net) s.net[d] = true;
            if (c.days_max) |mx| {
                days_max = @max(days_max orelse 0, mx);
            } else days_unknown = true;
        }
        var total: u64 = 0;
        for (s.touched[0..n_touched]) |d| {
            var shipping = s.ship[d];
            if (s.free_over[d]) |f| {
                const order = if (s.net[d] and !s.outside[d]) s.goods[d] +| s.vat[d] else s.goods[d];
                if (order >= f) shipping = 0;
            }
            var vat = s.vat[d];
            if (s.net[d]) vat +|= money.percentOf(shipping, import_vat_percent);
            total +|= s.goods[d] +| vat +| shipping;
        }
        var sc: Score = .{ .total = total, .days_max = days_max, .days_unknown = days_unknown, .late = false, .timing_unknown = false, .sellers = n_touched, .combo = combo };
        if (in.need_by) |nb| if (in.today) |td| {
            if (days_unknown) {
                sc.timing_unknown = true;
            } else if (days_max) |mx| sc.late = td + mx > nb;
        };
        return sc;
    }
};

/// Above the cap, at most this many offers are tried for each kind of
/// basket when picking need by need meets parts that don't fit together.
pub const max_tries: usize = 100_000;

/// Picks one kind of basket need by need, in the needs' order: for each
/// need its best offer by the kind's measure that fits with the offers
/// picked so far (pins, power, links); when none does, the next-best
/// offers of the needs before it, up to `max_tries` offers in all.
const Picker = struct {
    fits: *const Fits,
    cands: []const []const Cand,
    /// [need]: candidate positions by cost; by delivery, then cost; and by
    /// how many needs their seller can supply, then cost.
    by_cost: []const []const usize,
    by_days: []const []const usize,
    by_reach: []const []const usize,
    kind: usize,
    idx: []usize,
    /// [seller]: offers of the set so far from it.
    used: []u32,
    tries: usize = 0,

    fn go(pk: *Picker, i: usize, power: f64) bool {
        if (i == pk.cands.len) return true;
        return switch (pk.kind) {
            0 => pk.each(i, power, pk.by_cost[i], .all),
            1 => pk.each(i, power, pk.by_days[i], .all),
            // a seller already in the set adds none: those first, the
            // cheapest first; then the seller that can supply most needs
            else => pk.each(i, power, pk.by_cost[i], .used) or pk.each(i, power, pk.by_reach[i], .unused),
        };
    }

    fn each(pk: *Picker, i: usize, power: f64, order: []const usize, which: enum { all, used, unused }) bool {
        for (order) |k| {
            const c = pk.cands[i][k];
            switch (which) {
                .all => {},
                .used => if (pk.used[c.seller] == 0) continue,
                .unused => if (pk.used[c.seller] > 0) continue,
            }
            if (pk.tries >= max_tries) return false;
            pk.tries += 1;
            if (pk.fits.single[i][k]) continue;
            const clash = for (0..i) |j| {
                if (pk.fits.pairFails(j, pk.idx[j], i, k)) break true;
            } else false;
            if (clash) continue;
            var pw = power;
            if (c.power) |w| pw += w;
            if (pk.fits.budget) |b| if (pw > b) continue;
            pk.idx[i] = k;
            pk.used[c.seller] += 1;
            if (pk.go(i + 1, pw)) return true;
            pk.used[c.seller] -= 1;
        }
        return false;
    }
};

/// Each need's candidate positions sorted by `lessThan` (stable: among
/// equals, the order the offers were recorded in).
fn ordered(a: Allocator, cands: []const []const Cand, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), Cand, Cand) bool) ![]const []const usize {
    const out = try a.alloc([]usize, cands.len);
    for (cands, 0..) |list, i| {
        out[i] = try a.alloc(usize, list.len);
        for (out[i], 0..) |*x, k| x.* = k;
        const Ctx = struct {
            list: []const Cand,
            ctx: @TypeOf(ctx),
            fn lt(c: @This(), x: usize, y: usize) bool {
                return lessThan(c.ctx, c.list[x], c.list[y]);
            }
        };
        std.sort.block(usize, out[i], Ctx{ .list = list, .ctx = ctx }, Ctx.lt);
    }
    return out;
}

fn cheaper(_: void, x: Cand, y: Cand) bool {
    return x.cost < y.cost;
}

fn sooner(_: void, x: Cand, y: Cand) bool {
    const xd = x.days_max orelse std.math.maxInt(u16);
    const yd = y.days_max orelse std.math.maxInt(u16);
    if (xd != yd) return xd < yd;
    return x.cost < y.cost;
}

fn reaches(reach: []const u32, x: Cand, y: Cand) bool {
    if (reach[x.seller] != reach[y.seller]) return reach[x.seller] > reach[y.seller];
    return x.cost < y.cost;
}

/// The work of trying every set one by one: each set costs its needs
/// (money, delivery, power) and the pairs of needs whose offers can clash.
pub fn workOf(combinations: u64, needs: usize, pairs: usize) u64 {
    return combinations *| @as(u64, needs + pairs);
}

pub fn run(a: Allocator, p: *const project.Project, in: Input) Error!Result {
    const sp = try split(a, p);
    if ((try missingIn(a, p, sp, in.rates)).len > 0) return error.MissingRate;
    var res: Result = .{
        .covered = sp.covered,
        .missing = sp.missing,
        .excluded = sp.excluded,
        .combinations = 0,
        .capped = false,
        .unfit = 0,
        .cheapest = null,
        .fastest = null,
        .fewest = null,
    };
    if (sp.missing.len > 0 or sp.buy.len == 0) return res;
    const cands = sp.cands;

    var total: u64 = 1;
    for (cands) |c| {
        total = std.math.mul(u64, total, c.len) catch {
            res.overflow = true;
            total = std.math.maxInt(u64);
            break;
        };
    }
    res.combinations = total;

    const pick = try a.alloc(*const project.Offer, sp.buy.len);
    const fits = try fitsOf(a, p, sp);
    const cs = try candsOf(a, p, in, sp);
    const idx = try a.alloc(usize, sp.buy.len);
    if (!res.overflow and total <= in.cap) {
        res.work = workOf(total, sp.buy.len, fits.pairs.len);
        res.pairs = fits.pairs.len;
        if (res.work <= in.work_cap) {
            var scorer = try Scorer.init(a, cs.sellers, sp.buy.len);
            @memset(idx, 0);
            var best: [3]?Score = .{ null, null, null };
            var combo: u64 = 0;
            while (combo < total) : (combo += 1) {
                if (fits.fails(cs.cands, idx)) {
                    res.unfit += 1;
                } else {
                    const sc = scorer.score(in, cs.cands, idx, combo);
                    if (best[0] == null or lessCheap(sc, best[0].?)) best[0] = sc;
                    if (best[1] == null or lessFast(sc, best[1].?)) best[1] = sc;
                    if (best[2] == null or lessFew(sc, best[2].?)) best[2] = sc;
                }
                // the next combination: the last need's offer changes fastest
                var i = idx.len;
                while (i > 0) {
                    i -= 1;
                    idx[i] += 1;
                    if (idx[i] < cands[i].len) break;
                    idx[i] = 0;
                }
            }
            // only the winners are built in full, with their checks' sentences
            var built: [3]?Basket = .{ null, null, null };
            for (best, 0..) |b, w| {
                const sc = b orelse continue;
                built[w] = for (best[0..w], 0..) |prev, v| {
                    if (prev != null and prev.?.combo == sc.combo) break built[v];
                } else blk: {
                    var rest = sc.combo;
                    var i = sp.buy.len;
                    while (i > 0) {
                        i -= 1;
                        pick[i] = cands[i][@intCast(rest % cands[i].len)];
                        rest /= cands[i].len;
                    }
                    break :blk try basket(a, p, in, pick, sc.combo);
                };
            }
            res.cheapest = built[0];
            res.fastest = built[1];
            res.fewest = built[2];
            res.none_fit = res.cheapest == null;
            return res;
        }
    }
    res.capped = true;
    // need by need: the cheapest offer, the fastest, and the fewest sellers
    // (how many needs a seller can supply: one set of sellers for all)
    const reach = try a.alloc(u32, cs.sellers);
    @memset(reach, 0);
    const seen = try a.alloc(bool, cs.sellers);
    for (cs.cands) |list| {
        @memset(seen, false);
        for (list) |c| if (!seen[c.seller]) {
            seen[c.seller] = true;
            reach[c.seller] += 1;
        };
    }
    var pk: Picker = .{
        .fits = &fits,
        .cands = cs.cands,
        .by_cost = try ordered(a, cs.cands, {}, cheaper),
        .by_days = try ordered(a, cs.cands, {}, sooner),
        .by_reach = try ordered(a, cs.cands, @as([]const u32, reach), reaches),
        .kind = 0,
        .idx = idx,
        .used = try a.alloc(u32, cs.sellers),
    };
    for (0..3) |kind| {
        pk.kind = kind;
        pk.tries = 0;
        @memset(pk.used, 0);
        if (fits.base_fail or !pk.go(0, fits.fixed_power)) continue;
        // a set's number: its place among all sets, or the kind when there
        // are too many to number (the same set from two kinds ties on all
        // else, and the first kind's is kept for every kind)
        var combo: u64 = 0;
        for (idx, 0..) |k, i| {
            pick[i] = cands[i][k];
            if (!res.overflow) combo = combo * cands[i].len + k;
        }
        if (res.overflow) combo = kind;
        if (try basket(a, p, in, pick, combo)) |bk| consider(&res, bk);
    }
    res.none_fit = res.cheapest == null;
    return res;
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
        s.goods_net +|= if (o.vat_included and std.mem.eql(u8, &p.country, "PL")) money.withoutPercent(goods, import_vat_percent) else goods;
        if (o.vat_included and !std.mem.eql(u8, &p.country, "PL")) s.net_unknown = true;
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
            s.goods_net
        else if (rateOf(in.rates, "EUR".*)) |r|
            money.convert(s.goods_net, money.decimals(p.currency).?, @divFloor(@as(u64, 1_000_000_000_000), r), 2)
        else
            null;
        if (eur_cents) |c| {
            if (c > customs_threshold_eur_cents) s.customs = if (s.net_unknown)
                "customs duty may apply: goods from outside the EU worth over EUR 150 with VAT; customs counts the value without VAT, which shopmcp can't work out for this country"
            else
                "customs duty may apply: goods from outside the EU worth over EUR 150 without VAT";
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
    const s = scoreOf(b);
    if (res.cheapest == null or lessCheap(s, scoreOf(res.cheapest.?))) res.cheapest = b;
    if (res.fastest == null or lessFast(s, scoreOf(res.fastest.?))) res.fastest = b;
    if (res.fewest == null or lessFew(s, scoreOf(res.fewest.?))) res.fewest = b;
}

fn slowest(b: Score) u32 {
    return if (b.days_unknown) std.math.maxInt(u32) else b.days_max orelse 0;
}

/// On time first, then a basket whose timing isn't known, then late.
fn timing(b: Score) u2 {
    return if (b.late) 2 else if (b.timing_unknown) 1 else 0;
}

fn lessCheap(x: Score, y: Score) bool {
    if (timing(x) != timing(y)) return timing(x) < timing(y);
    if (x.total != y.total) return x.total < y.total;
    return x.combo < y.combo;
}

fn lessFast(x: Score, y: Score) bool {
    if (slowest(x) != slowest(y)) return slowest(x) < slowest(y);
    if (x.total != y.total) return x.total < y.total;
    return x.combo < y.combo;
}

fn lessFew(x: Score, y: Score) bool {
    if (x.sellers != y.sellers) return x.sellers < y.sellers;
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
        try expectScoresAsBuilt(fx.a(), &fx.p, .{});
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
        try expectScoresAsBuilt(fx.a(), &fx.p, .{ .rates = &.{.{ .currency = "EUR".*, .micro = 4_250_000 }} });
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
        try expectScoresAsBuilt(fx.a(), &fx.p, .{});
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

/// Every set built and ranked in full, as the search did before it scored
/// sets without building them: the answer `run` must match.
fn tryEveryBasket(a: Allocator, p: *const project.Project, in: Input) !Result {
    const sp = try split(a, p);
    var res: Result = .{ .covered = sp.covered, .missing = sp.missing, .excluded = sp.excluded, .combinations = 1, .capped = false, .unfit = 0, .cheapest = null, .fastest = null, .fewest = null };
    for (sp.cands) |c| res.combinations *= c.len;
    const pick = try a.alloc(*const project.Offer, sp.buy.len);
    var combo: u64 = 0;
    while (combo < res.combinations) : (combo += 1) {
        var rest = combo;
        var i = sp.buy.len;
        while (i > 0) {
            i -= 1;
            pick[i] = sp.cands[i][@intCast(rest % sp.cands[i].len)];
            rest /= sp.cands[i].len;
        }
        if (try basket(a, p, in, pick, combo)) |b| consider(&res, b) else res.unfit += 1;
    }
    return res;
}

/// For every set: the lookups say it fails exactly when the built basket
/// is left out, and the score is the built basket's.
fn expectScoresAsBuilt(a: Allocator, p: *const project.Project, in: Input) !void {
    const sp = try split(a, p);
    const fits = try fitsOf(a, p, sp);
    const cs = try candsOf(a, p, in, sp);
    var scorer = try Scorer.init(a, cs.sellers, sp.buy.len);
    const pick = try a.alloc(*const project.Offer, sp.buy.len);
    const idx = try a.alloc(usize, sp.buy.len);
    var total: u64 = 1;
    for (sp.cands) |c| total *= c.len;
    var combo: u64 = 0;
    while (combo < total) : (combo += 1) {
        var rest = combo;
        var i = sp.buy.len;
        while (i > 0) {
            i -= 1;
            idx[i] = @intCast(rest % sp.cands[i].len);
            pick[i] = sp.cands[i][idx[i]];
            rest /= sp.cands[i].len;
        }
        const b = try basket(a, p, in, pick, combo);
        try t.expectEqual(b == null, fits.fails(cs.cands, idx));
        if (b) |bk| try t.expectEqual(scoreOf(bk), scorer.score(in, cs.cands, idx, combo));
    }
}

test "the_search_scoring_sets_without_building_them_answers_as_building_every_set" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1220);
    const rnd = prng.random();
    const curs = [_][]const u8{ "PLN", "EUR", "USD" };
    const froms = [_][]const u8{ "PL", "DE", "CN", "US" };
    const conns = [_][]const u8{ "\"SMA\"", "\"RP-SMA\"", "[\"SMA\",\"RP-SMA\"]", "\"sma\"", "5", "\"5V\"" };
    var rounds: usize = 0;
    var with_unfit: usize = 0;
    while (rounds < 300) : (rounds += 1) {
        var fx: Fx = .{ .arena = .init(t.allocator) };
        defer fx.arena.deinit();
        const a = fx.a();
        const needs = 1 + rnd.uintLessThan(usize, 5);
        var pj: std.ArrayList(u8) = .empty;
        try pj.print(a, "{{\"name\":\"p\",\"purpose\":\"x\"{s},\"needs\":[", .{if (rnd.boolean()) try std.fmt.allocPrint(a, ",\"limits\":{{\"power_budget_w\":{d}}}", .{4 + rnd.uintLessThan(u32, 12)}) else ""});
        for (0..needs) |i| {
            if (i > 0) try pj.append(a, ',');
            try pj.print(a, "{{\"id\":\"n{d}\",\"what\":\"x\",\"qty\":{d}", .{ i, 1 + rnd.uintLessThan(u32, 3) });
            if (i + 1 < needs and rnd.boolean()) try pj.print(a, ",\"links\":[{{\"to\":\"n{d}\",\"via\":\"connector\"}}]", .{i + 1 + rnd.uintLessThan(usize, needs - i - 1)});
            try pj.append(a, '}');
        }
        try pj.appendSlice(a, ",{\"id\":\"pi\",\"what\":\"Pi\",\"links\":[{\"to\":\"n0\",\"via\":\"connector\"}]}]");
        if (rnd.boolean()) try pj.print(a, ",\"have\":[{{\"what\":\"Pi 4\",\"need\":\"pi\",\"spec\":{{\"pins\":[\"GPIO2\"],\"power_w\":{d},\"connector\":{s}}}}}]", .{ rnd.uintLessThan(u32, 4), conns[rnd.uintLessThan(usize, conns.len)] });
        try pj.appendSlice(a, "}");
        try fx.plan(pj.items);
        // the Pi need is bought when the household doesn't have one
        for (0..needs + 1) |i| {
            const offers = 1 + rnd.uintLessThan(usize, 4);
            for (0..offers) |_| {
                const shop = rnd.uintLessThan(u32, 4);
                const need = if (i == needs) try a.dupe(u8, "pi") else try std.fmt.allocPrint(a, "n{d}", .{i});
                var spec: std.ArrayList(u8) = .empty;
                try spec.print(a, "{{\"pins\":[\"GPIO{d}\"]", .{rnd.uintLessThan(u32, 8)});
                if (rnd.uintLessThan(u32, 4) > 0) try spec.print(a, ",\"power_w\":{d}", .{rnd.uintLessThan(u32, 5)});
                if (rnd.uintLessThan(u32, 4) > 0) try spec.print(a, ",\"connector\":{s}", .{conns[rnd.uintLessThan(usize, conns.len)]});
                try spec.append(a, '}');
                var o: std.ArrayList(u8) = .empty;
                try o.print(a, "{{\"need\":\"{s}\",\"seller\":\"S{d}\",\"domain\":\"s{d}.example\",\"title\":\"x\",\"url\":\"https://s{d}.example/x\",\"price\":\"{d}.{d:0>2}\",\"currency\":\"{s}\",\"vat_included\":{},\"shipping\":\"{d}\",\"ships_from\":\"{s}\",\"spec\":{s}", .{ need, shop, shop, shop, 1 + rnd.uintLessThan(u32, 300), rnd.uintLessThan(u32, 100), curs[rnd.uintLessThan(usize, curs.len)], rnd.boolean(), rnd.uintLessThan(u32, 30), froms[rnd.uintLessThan(usize, froms.len)], spec.items });
                if (rnd.boolean()) try o.print(a, ",\"free_shipping_over\":\"{d}\"", .{50 + rnd.uintLessThan(u32, 400)});
                if (rnd.uintLessThan(u32, 4) > 0) try o.print(a, ",\"delivery_days\":{{\"min\":1,\"max\":{d}}}", .{1 + rnd.uintLessThan(u32, 20)});
                try o.append(a, '}');
                try fx.offer(o.items);
            }
        }
        const rates = [_]Rate{ .{ .currency = "USD".*, .micro = 3_650_000 }, .{ .currency = "EUR".*, .micro = 4_215_300 } };
        const in: Input = .{ .rates = &rates, .today = 100, .need_by = if (rnd.boolean()) 100 + @as(i64, rnd.uintLessThan(u32, 20)) else null };
        try expectScoresAsBuilt(a, &fx.p, in);
        const fast = try run(a, &fx.p, in);
        const full = try tryEveryBasket(a, &fx.p, in);
        try t.expect(!fast.capped);
        try t.expectEqual(full.combinations, fast.combinations);
        try t.expectEqual(full.unfit, fast.unfit);
        if (fast.unfit > 0) with_unfit += 1;
        for ([_][2]?Basket{ .{ full.cheapest, fast.cheapest }, .{ full.fastest, fast.fastest }, .{ full.fewest, fast.fewest } }) |pair| {
            try t.expectEqual(pair[0] == null, pair[1] == null);
            const x = pair[0] orelse continue;
            const y = pair[1].?;
            try t.expectEqual(x.combo, y.combo);
            try t.expectEqual(x.total, y.total);
            try t.expectEqual(x.checks.len, y.checks.len);
        }
    }
    // the rounds must have had sets left out for not fitting
    try t.expect(with_unfit > 30);
}

/// A project of `counts.len` needs, need i with counts[i] offers from four
/// shops in three currencies, with linked connectors and distinct pins.
fn manyOffers(fx: *Fx, counts: []const usize) !void {
    const a = fx.a();
    var pj: std.ArrayList(u8) = .empty;
    try pj.appendSlice(a, "{\"name\":\"p\",\"purpose\":\"x\",\"limits\":{\"power_budget_w\":1000},\"needs\":[");
    for (counts, 0..) |_, i| {
        if (i > 0) try pj.append(a, ',');
        try pj.print(a, "{{\"id\":\"n{d}\",\"what\":\"x\",\"qty\":2,\"requires\":{{\"band\":[\"868\",\"915\"],\"power_w\":\"<=50\"}}", .{i});
        if (i + 1 < counts.len and i % 2 == 0) try pj.print(a, ",\"links\":[{{\"to\":\"n{d}\",\"via\":\"connector\"}}]", .{i + 1});
        try pj.append(a, '}');
    }
    try pj.appendSlice(a, "]}");
    try fx.plan(pj.items);
    const curs = [_][]const u8{ "PLN", "EUR", "USD" };
    const froms = [_][]const u8{ "PL", "DE", "CN" };
    for (counts, 0..) |c, i| for (0..c) |k| {
        try fx.offer(try std.fmt.allocPrint(a, "{{\"need\":\"n{d}\",\"seller\":\"Shop {d}\",\"domain\":\"shop{d}.example\",\"title\":\"Part {d}-{d}\",\"url\":\"https://shop{d}.example/p/{d}/{d}\",\"price\":\"{d}.{d:0>2}\",\"currency\":\"{s}\",\"vat_included\":{},\"shipping\":\"{d}.99\",\"free_shipping_over\":\"300\",\"ships_from\":\"{s}\",\"delivery_days\":{{\"min\":{d},\"max\":{d}}},\"spec\":{{\"band\":\"868\",\"power_w\":{d},\"connector\":\"SMA\",\"pins\":[\"P{d}a\",\"P{d}b\"]}}}}", .{
            i, k % 4, k % 4, i, k, k % 4, i, k, 10 + (i * 7 + k * 13) % 90, (i + k) % 100, curs[k % 3], k % 2 == 0, 5 + k % 10, froms[(k / 3) % 3], 1 + k % 5, 1 + k % 5 + k % 9, 1 + k % 3, i * 100 + k, i * 100 + k,
        }));
    };
}

test "audit_a_search_under_the_cap_keeps_its_memory_flat" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    // 4 needs × 14 offers: 38416 sets, under the cap of 50000
    try manyOffers(&fx, &.{ 14, 14, 14, 14 });
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const rates = [_]Rate{ .{ .currency = "USD".*, .micro = 3_650_000 }, .{ .currency = "EUR".*, .micro = 4_215_300 } };
    const r = try run(arena.allocator(), &fx.p, .{ .rates = &rates, .today = 100, .need_by = 110 });
    try t.expect(!r.capped);
    try t.expectEqual(@as(u64, 38416), r.combinations);
    try t.expect(r.cheapest != null);
    // every set built in full took over 300 MB here; scored without building, a few
    try t.expect(arena.queryCapacity() < 8 * 1024 * 1024);
}

test "audit_the_cap_counts_the_work_of_each_set_its_needs_and_the_pairs_that_can_clash" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"}]}");
    for (0..3) |k| for ([_][]const u8{ "a", "b" }) |n| {
        // a's first offer and b's first offer both use GPIO4: one pair of needs can clash
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"{s}\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"x\",\"url\":\"https://s.example/x\",\"price\":\"{d}\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{{\"pins\":[\"{s}\"]}}}}", .{ n, 10 + k, if (k == 0) "GPIO4" else try std.fmt.allocPrint(fx.a(), "{s}{d}", .{ n, k }) }));
    };
    // 9 sets, each 2 needs and 1 pair: 27
    const full = try run(fx.a(), &fx.p, .{ .work_cap = 27 });
    try t.expect(!full.capped);
    try t.expectEqual(@as(u64, 27), full.work);
    try t.expectEqual(@as(u64, 1), full.unfit);
    const capped = try run(fx.a(), &fx.p, .{ .work_cap = 26 });
    try t.expect(capped.capped and !capped.overflow);
    try t.expectEqual(@as(u64, 9), capped.combinations);
}

test "audit_above_the_cap_a_picked_set_that_does_not_fit_tries_the_next_best_offers" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"limits\":{\"power_budget_w\":5},\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"},{\"id\":\"c\",\"what\":\"C\"}]}");
    // the cheapest of a and of b both use GPIO4; the cheapest c draws more than the budget leaves
    try fx.offer("{\"need\":\"a\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"a0\",\"url\":\"https://s.example/a0\",\"price\":\"10\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO4\"],\"power_w\":2}}");
    try fx.offer("{\"need\":\"a\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"a1\",\"url\":\"https://s.example/a1\",\"price\":\"30\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO5\"],\"power_w\":2}}");
    try fx.offer("{\"need\":\"b\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"b0\",\"url\":\"https://s.example/b0\",\"price\":\"10\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO4\"],\"power_w\":1}}");
    try fx.offer("{\"need\":\"b\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"b1\",\"url\":\"https://s.example/b1\",\"price\":\"12\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"pins\":[\"GPIO6\"],\"power_w\":1}}");
    try fx.offer("{\"need\":\"c\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"c0\",\"url\":\"https://s.example/c0\",\"price\":\"5\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"power_w\":3}}");
    try fx.offer("{\"need\":\"c\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"c1\",\"url\":\"https://s.example/c1\",\"price\":\"6\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"power_w\":1}}");
    const full = try run(fx.a(), &fx.p, .{});
    const capped = try run(fx.a(), &fx.p, .{ .cap = 0 });
    try t.expect(capped.capped);
    // a0, then b1 (b0 shares GPIO4), then c1 (c0 would draw 6 W of 5): the full search's cheapest too
    const b = capped.cheapest orelse return error.TestExpectedBasket;
    try t.expectEqualStrings("o1,o4,o6", try ids(fx.a(), b));
    try t.expectEqual(full.cheapest.?.total, b.total);
    try t.expect(fit.worst(b.checks) != .fail);
    try t.expectEqual(@as(u64, 0), capped.unfit);

    // nothing fits at all: no basket, and the result says so
    var fy: Fx = .{ .arena = .init(t.allocator) };
    defer fy.arena.deinit();
    try fy.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"}]}");
    for ([_][]const u8{ "a", "a", "b", "b" }) |n| try fy.offer(try std.fmt.allocPrint(fy.a(), "{{\"need\":\"{s}\",\"seller\":\"S\",\"domain\":\"s.example\",\"title\":\"x\",\"url\":\"https://s.example/x\",\"price\":\"10\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{{\"pins\":[\"GPIO4\"]}}}}", .{n}));
    const none = try run(fy.a(), &fy.p, .{ .cap = 0 });
    try t.expect(none.capped and none.cheapest == null and none.fastest == null and none.fewest == null);
    try t.expect(none.none_fit);
    const none_full = try run(fy.a(), &fy.p, .{});
    try t.expect(!none_full.capped and none_full.cheapest == null and none_full.none_fit);
    try t.expectEqual(@as(u64, 4), none_full.unfit);
}

test "audit_above_the_cap_fewest_sellers_prefers_the_shop_that_covers_most_needs" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"a\",\"what\":\"A\"},{\"id\":\"b\",\"what\":\"B\"},{\"id\":\"c\",\"what\":\"C\"}]}");
    // X sells only a, and is cheapest for it; Y sells all three
    try fx.offer("{\"need\":\"a\",\"seller\":\"X\",\"domain\":\"x.example\",\"title\":\"a\",\"url\":\"https://x.example/a\",\"price\":\"5\",\"currency\":\"PLN\",\"ships_from\":\"PL\"}");
    for ([_][]const u8{ "a", "b", "c" }) |n| try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"{s}\",\"seller\":\"Y\",\"domain\":\"y.example\",\"title\":\"{s}\",\"url\":\"https://y.example/{s}\",\"price\":\"9\",\"currency\":\"PLN\",\"ships_from\":\"PL\"}}", .{ n, n, n }));
    // Z sells b and c, cheaper than Y
    for ([_][]const u8{ "b", "c" }) |n| try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"{s}\",\"seller\":\"Z\",\"domain\":\"z.example\",\"title\":\"{s}\",\"url\":\"https://z.example/{s}\",\"price\":\"7\",\"currency\":\"PLN\",\"ships_from\":\"PL\"}}", .{ n, n, n }));
    const full = try run(fx.a(), &fx.p, .{});
    try t.expectEqual(@as(usize, 1), full.fewest.?.sellers.len);
    const capped = try run(fx.a(), &fx.p, .{ .cap = 0 });
    try t.expect(capped.capped);
    try t.expectEqual(@as(usize, 1), capped.fewest.?.sellers.len);
    try t.expectEqualStrings("y.example", capped.fewest.?.sellers[0].domain);
}

test "audit_rates_are_asked_only_for_offers_that_are_priced" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan(
        \\{"name":"p","purpose":"x","needs":[{"id":"hat","what":"HAT","requires":{"band":"868"}},{"id":"pi","what":"Pi"}],"have":[{"what":"Pi 4","need":"pi"}]}
    );
    try fx.offer("{\"need\":\"hat\",\"seller\":\"A\",\"domain\":\"a.example\",\"title\":\"HAT\",\"url\":\"https://a.example/h\",\"price\":\"100\",\"currency\":\"PLN\",\"ships_from\":\"PL\",\"spec\":{\"band\":\"868\"}}");
    // out of stock, failing what the need requires, and for a need the household covers: never priced
    try fx.offer("{\"need\":\"hat\",\"seller\":\"B\",\"domain\":\"b.example\",\"title\":\"HAT\",\"url\":\"https://b.example/h\",\"price\":\"20\",\"currency\":\"USD\",\"ships_from\":\"US\",\"in_stock\":false,\"spec\":{\"band\":\"868\"}}");
    try fx.offer("{\"need\":\"hat\",\"seller\":\"C\",\"domain\":\"c.example\",\"title\":\"HAT\",\"url\":\"https://c.example/h\",\"price\":\"20\",\"currency\":\"GBP\",\"ships_from\":\"GB\",\"spec\":{\"band\":\"915\"}}");
    try fx.offer("{\"need\":\"pi\",\"seller\":\"D\",\"domain\":\"d.example\",\"title\":\"Pi\",\"url\":\"https://d.example/p\",\"price\":\"50\",\"currency\":\"EUR\",\"ships_from\":\"DE\"}");
    try t.expectEqual(@as(usize, 0), (try missingRates(fx.a(), &fx.p, &.{})).len);
    const r = try run(fx.a(), &fx.p, .{});
    try t.expectEqual(@as(u64, 10000), r.cheapest.?.total);
    // a candidate in another currency still needs its rate
    try fx.offer("{\"need\":\"hat\",\"seller\":\"E\",\"domain\":\"e.example\",\"title\":\"HAT\",\"url\":\"https://e.example/h\",\"price\":\"20\",\"currency\":\"CHF\",\"ships_from\":\"CH\",\"spec\":{\"band\":\"868\"}}");
    try t.expectEqualStrings("CHF", &(try missingRates(fx.a(), &fx.p, &.{}))[0]);
    try t.expectError(error.MissingRate, run(fx.a(), &fx.p, .{}));
}

test "audit_customs_is_flagged_on_the_value_without_vat" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"currency\":\"EUR\",\"needs\":[{\"id\":\"sdr\",\"what\":\"SDR\"}]}");
    const cases = [_]struct { price: []const u8, vat_included: bool, flagged: bool }{
        // 170.00 with Polish VAT is 138.21 without: under EUR 150
        .{ .price = "170", .vat_included = true, .flagged = false },
        // 190.00 with VAT is 154.47 without: over
        .{ .price = "190", .vat_included = true, .flagged = true },
        // a price without VAT is the value as it is
        .{ .price = "149", .vat_included = false, .flagged = false },
        .{ .price = "151", .vat_included = false, .flagged = true },
    };
    for (cases) |c| {
        fx.p.offers = &.{};
        fx.p.next_offer = 1;
        try fx.offer(try std.fmt.allocPrint(fx.a(), "{{\"need\":\"sdr\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"SDR\",\"url\":\"https://far.example/s\",\"price\":\"{s}\",\"currency\":\"EUR\",\"vat_included\":{},\"ships_from\":\"US\"}}", .{ c.price, c.vat_included }));
        const r = try run(fx.a(), &fx.p, .{});
        try t.expectEqual(c.flagged, r.cheapest.?.sellers[0].customs.len > 0);
    }
}

test "customs_for_a_project_outside_poland_says_the_value_is_with_vat" {
    var fx: Fx = .{ .arena = .init(t.allocator) };
    defer fx.arena.deinit();
    // delivered to Germany: shopmcp knows Poland's VAT rate only, so a price
    // with VAT can't be brought to the value without VAT that customs counts
    try fx.plan("{\"name\":\"p\",\"purpose\":\"x\",\"currency\":\"EUR\",\"country\":\"DE\",\"needs\":[{\"id\":\"sdr\",\"what\":\"SDR\"}]}");
    try fx.offer("{\"need\":\"sdr\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"SDR\",\"url\":\"https://far.example/s\",\"price\":\"160\",\"currency\":\"EUR\",\"vat_included\":true,\"ships_from\":\"US\"}");
    const r = try run(fx.a(), &fx.p, .{});
    const said = r.cheapest.?.sellers[0].customs;
    try t.expect(std.mem.indexOf(u8, said, "over EUR 150 with VAT") != null);
    try t.expect(std.mem.indexOf(u8, said, "without VAT, which shopmcp can't work out") != null);
    // a price without VAT is the value as it is, wherever it goes
    fx.p.offers = &.{};
    fx.p.next_offer = 1;
    try fx.offer("{\"need\":\"sdr\",\"seller\":\"Far\",\"domain\":\"far.example\",\"title\":\"SDR\",\"url\":\"https://far.example/s\",\"price\":\"160\",\"currency\":\"EUR\",\"vat_included\":false,\"ships_from\":\"US\"}");
    const r2 = try run(fx.a(), &fx.p, .{});
    try t.expectEqualStrings("customs duty may apply: goods from outside the EU worth over EUR 150 without VAT", r2.cheapest.?.sellers[0].customs);
}
