//! Rules for perp markets, run over past candles. A position can be long
//! or short. Changing it pays the fee and the slippage; holding it pays or
//! receives funding; and when the hour's worst price leaves less than the
//! venue's maintenance margin, it is liquidated. Like `sim.zig`, a decision
//! is made at an hour's close and traded at the next hour's open.
const std = @import("std");
const config = @import("config.zig");
const clock = @import("clock.zig");
const sim = @import("sim.zig");
const Config = config.Config;
const Grid = sim.Grid;

pub const Rule = enum {
    /// Long every market at its weight, never traded again.
    hold,
    /// Long over the average price, short under it.
    trend,
    /// Long over the average, nothing under it.
    trend_long,
    /// Short under the average, nothing over it.
    trend_short,
    /// The trend rule, its days picked again every month from the months before.
    walk,
    /// After an off-hours move: long a rise, short a fall, until 11:00 New York.
    drift,
    /// The same, rises only.
    drift_long,
    /// Each Monday: long the strongest market, short the weakest.
    pair,
};

pub const Opt = struct {
    rule: Rule,
    /// The trend rule's average, in days; 0: what the file says.
    days: u32 = 0,
    /// When given (one slot an hour run), the account's value after each hour.
    curve: ?[]f64 = null,
};

pub const Result = struct {
    final: f64,
    /// 0.1 is +10%.
    ret: f64,
    /// The largest fall from a high, as a share: 0.2 is -20%.
    max_fall: f64,
    trades: u32,
    /// Fees and slippage paid.
    cost: f64,
    /// Funding paid; negative: received.
    funding: f64,
    liquidations: u32,
};

/// The averages the walk-forward rule chooses from, in days.
pub const candidates = [_]u32{ 10, 20, 40, 80, 160 };

/// An order under this many USD isn't sent (the venue's least order).
const min_order: f64 = 10;

/// Runs hours `from` up to `to` of the grid.
pub fn run(a: std.mem.Allocator, cfg: *const Config, g: *const Grid, opt: Opt, from: usize, to: usize) !Result {
    const n = cfg.tokens.len;
    const rule = opt.rule;
    std.debug.assert(from < to and to <= g.ts.len);
    const units = try a.alloc(f64, n);
    const want = try a.alloc(f64, n);
    const ref = try a.alloc(f64, n);
    @memset(units, 0);
    @memset(want, 0);
    @memset(ref, 0);
    var pending = false;
    var drift_open = false;
    var trend_w: usize = @as(usize, if (opt.days > 0) opt.days else cfg.trend_days) * 24;
    if (rule == .walk) trend_w = 0;
    var next_pick: usize = 0;
    var eq = cfg.start;
    var peak = eq;
    var max_fall: f64 = 0;
    var trades: u32 = 0;
    var cost_total: f64 = 0;
    var funding_total: f64 = 0;
    var liquidations: u32 = 0;

    for (from..to) |t| {
        // The move from the last close to this open belongs to the old positions.
        if (t > from) for (0..n) |i| {
            eq += units[i] * (g.open[t][i] - g.close[t - 1][i]);
        };
        if (pending and eq > 0) {
            for (0..n) |i| {
                const price = g.open[t][i];
                const cur = units[i] * price / eq;
                const closing = want[i] == 0 and cur != 0;
                if (@abs(want[i] - cur) <= cfg.deadband and !closing) continue;
                const notional = @abs(want[i] - cur) * eq;
                if (notional < min_order and !closing) continue;
                const cost = sim.swapCost(cfg, notional, cfg.tokens[i].liquidity);
                eq -= cost;
                cost_total += cost;
                trades += 1;
                units[i] = want[i] * eq / price;
            }
        }
        pending = false;

        // The hour's worst prices: a long at the low, a short at the high.
        var worst = eq;
        var need: f64 = 0;
        var taken: f64 = 0;
        for (cfg.tokens, 0..) |*tok, i| {
            if (units[i] == 0) continue;
            const price = if (units[i] > 0) g.low[t][i] else g.high[t][i];
            const size = @abs(units[i]) * price;
            worst += units[i] * (price - g.open[t][i]);
            need += size * tok.maintenance();
            taken += size * @max(cfg.liquidation_fee, tok.maintenance() * 0.4);
        }
        if (need > 0 and worst < need) {
            // Liquidated: everything is closed at those prices and the venue takes its fee.
            eq = @max(worst - taken, 0);
            @memset(units, 0);
            liquidations += 1;
            drift_open = false;
        } else for (0..n) |i| {
            eq += units[i] * (g.close[t][i] - g.open[t][i]);
            // Funding: a long pays it, a short receives it.
            const known = g.fund[t][i];
            const rate = if (std.math.isNan(known)) cfg.funding_apr / 8760 else known;
            const paid = units[i] * g.close[t][i] * rate;
            eq -= paid;
            funding_total += paid;
        }
        if (eq <= 0) {
            if (opt.curve) |c| @memset(c[t - from ..], 0);
            return .{ .final = 0, .ret = -1, .max_fall = 1, .trades = trades, .cost = cost_total, .funding = funding_total, .liquidations = liquidations };
        }
        if (opt.curve) |c| c[t - from] = eq;
        peak = @max(peak, eq);
        max_fall = @max(max_fall, (peak - eq) / peak);
        if (t + 1 >= to) break;

        const e = clock.et(g.ts[t] + 3600);
        const weekday = e.weekday < 5;
        const day_ok = weekday or cfg.weekends;

        if (t == from) {
            for (cfg.tokens, 0..) |tok, i| want[i] = if (rule == .hold) tok.weight else 0;
            pending = rule == .hold;
            if (rule != .hold) continue;
        }
        switch (rule) {
            .hold => {},
            .trend, .trend_long, .trend_short, .walk => if (day_ok and e.hour == 15) {
                if (rule == .walk and t >= next_pick) {
                    // Pick the average that did best over the stretch just past.
                    const back: usize = @as(usize, cfg.walk_lookback_days) * 24;
                    if (t + 1 >= back) {
                        var best: f64 = -std.math.inf(f64);
                        for (candidates) |d| {
                            const r = try run(a, cfg, g, .{ .rule = .trend, .days = d }, t + 1 - back, t + 1);
                            if (r.ret > best) {
                                best = r.ret;
                                trend_w = @as(usize, d) * 24;
                            }
                        }
                    }
                    next_pick = t + @as(usize, cfg.walk_every_days) * 24;
                }
                for (cfg.tokens, 0..) |tok, i| {
                    const avg = g.average(t, i, trend_w);
                    want[i] = if (avg <= 0)
                        0
                    else if (g.close[t][i] > avg)
                        (if (rule == .trend_short) 0 else tok.weight)
                    else
                        (if (rule == .trend_long) 0 else -tok.weight);
                }
                pending = true;
            },
            .pair => if (e.weekday == 0 and e.hour == 15 and n >= 2) {
                const k: usize = @as(usize, cfg.pair_days) * 24;
                @memset(want, 0);
                if (t >= k) {
                    var best: usize = 0;
                    var worst_i: usize = 0;
                    var hi: f64 = -std.math.inf(f64);
                    var lo: f64 = std.math.inf(f64);
                    for (0..n) |i| {
                        const r = g.close[t][i] / g.close[t - k][i];
                        if (r > hi) {
                            hi = r;
                            best = i;
                        }
                        if (r < lo) {
                            lo = r;
                            worst_i = i;
                        }
                    }
                    if (best != worst_i) {
                        want[best] = cfg.pair_size;
                        want[worst_i] = -cfg.pair_size;
                    }
                }
                pending = true;
            },
            .drift, .drift_long => if (weekday) {
                if (e.hour == 20) {
                    for (0..n) |i| ref[i] = g.close[t][i];
                } else if (e.hour == 11 and drift_open) {
                    @memset(want, 0);
                    drift_open = false;
                    pending = true;
                } else if (e.hour == 4 and !drift_open and (e.weekday == 0 or !cfg.drift_monday_only)) {
                    @memset(want, 0);
                    for (cfg.tokens, 0..) |tok, i| {
                        if (!tok.drift or ref[i] <= 0) continue;
                        const move = g.close[t][i] / ref[i] - 1;
                        if (move > cfg.drift_threshold) {
                            want[i] = cfg.drift_add;
                            drift_open = true;
                        } else if (move < -cfg.drift_threshold and rule == .drift) {
                            want[i] = -cfg.drift_add;
                            drift_open = true;
                        }
                    }
                    pending = drift_open;
                }
            },
        }
        if (pending) {
            var gross: f64 = 0;
            for (want) |w| gross += @abs(w);
            if (gross > cfg.max_leverage) for (want) |*w| {
                w.* *= cfg.max_leverage / gross;
            };
        }
    }
    return .{ .final = eq, .ret = eq / cfg.start - 1, .max_fall = max_fall, .trades = trades, .cost = cost_total, .funding = funding_total, .liquidations = liquidations };
}

pub const Row = struct { name: []const u8, rule: Rule };

/// The rules compared, as the file has them on.
pub fn rows(a: std.mem.Allocator, cfg: *const Config) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    try out.append(a, .{ .name = "hold long", .rule = .hold });
    if (cfg.trend_on) {
        try out.append(a, .{ .name = "trend long/short", .rule = .trend });
        try out.append(a, .{ .name = "trend long only", .rule = .trend_long });
        try out.append(a, .{ .name = "trend short only", .rule = .trend_short });
        if (cfg.walk_on) try out.append(a, .{ .name = "trend, days picked", .rule = .walk });
    }
    var drifting = false;
    for (cfg.tokens) |t| drifting = drifting or t.drift;
    if (cfg.drift_on and drifting) {
        try out.append(a, .{ .name = "drift long/short", .rule = .drift });
        try out.append(a, .{ .name = "drift long only", .rule = .drift_long });
    }
    if (cfg.pair_on and cfg.tokens.len >= 2) try out.append(a, .{ .name = "strong/weak pair", .rule = .pair });
    return out.items;
}

const name_w = 20;
const col_w = 13;

fn money(a: std.mem.Allocator, x: f64) ![]u8 {
    return std.fmt.allocPrint(a, "{s}${d:.0}", .{ if (x < -0.5) "-" else "", @abs(x) });
}

fn table(out: *std.ArrayList(u8), a: std.mem.Allocator, cfg: *const Config, g: *const Grid, title: []const u8, from: usize, to: usize) !void {
    try out.print(a, "{s}: {s} to {s} ({d} hours)\n", .{ title, try clock.dateText(a, g.ts[from]), try clock.dateText(a, g.ts[to - 1]), to - from });
    try sim.pad(out, a, "", name_w, true);
    for ([_][]const u8{ "return", "vs hold", "largest fall", "trades", "fees", "funding", "liquidated" }) |h| try sim.pad(out, a, h, col_w, false);
    try out.append(a, '\n');
    var hold_ret: f64 = 0;
    for (try rows(a, cfg), 0..) |row, k| {
        const r = try run(a, cfg, g, .{ .rule = row.rule }, from, to);
        if (k == 0) hold_ret = r.ret;
        try sim.pad(out, a, row.name, name_w, true);
        try sim.pad(out, a, try sim.signed(a, r.ret), col_w, false);
        try sim.pad(out, a, if (k == 0) "" else try sim.signed(a, r.ret - hold_ret), col_w, false);
        try sim.pad(out, a, try sim.signed(a, -r.max_fall), col_w, false);
        try sim.pad(out, a, try std.fmt.allocPrint(a, "{d}", .{r.trades}), col_w, false);
        try sim.pad(out, a, try money(a, r.cost), col_w, false);
        try sim.pad(out, a, try money(a, r.funding), col_w, false);
        try sim.pad(out, a, try std.fmt.allocPrint(a, "{d}", .{r.liquidations}), col_w, false);
        try out.append(a, '\n');
    }
}

fn yearOf(ts: i64) i64 {
    return clock.civil(@divFloor(ts, 86400)).y;
}

/// Each rule's return in each calendar year of one run over the whole history.
fn byYear(out: *std.ArrayList(u8), a: std.mem.Allocator, cfg: *const Config, g: *const Grid) !void {
    const n = g.ts.len;
    const first = yearOf(g.ts[0]);
    const last = yearOf(g.ts[n - 1]);
    if (last == first) return;
    try out.appendSlice(a, "\nBy calendar year (one run over the whole history)\n");
    try sim.pad(out, a, "", name_w, true);
    var y = first;
    while (y <= last) : (y += 1) try sim.pad(out, a, try std.fmt.allocPrint(a, "{d}", .{y}), col_w, false);
    try out.append(a, '\n');
    const curve = try a.alloc(f64, n);
    for (try rows(a, cfg)) |row| {
        _ = try run(a, cfg, g, .{ .rule = row.rule, .curve = curve }, 0, n);
        try sim.pad(out, a, row.name, name_w, true);
        var before = cfg.start;
        var t: usize = 0;
        y = first;
        while (y <= last) : (y += 1) {
            while (t + 1 < n and yearOf(g.ts[t + 1]) == y) t += 1;
            const at_end = curve[t];
            try sim.pad(out, a, if (before > 0) try sim.signed(a, at_end / before - 1) else "gone", col_w, false);
            before = at_end;
            t = @min(t + 1, n - 1);
        }
        try out.append(a, '\n');
    }
}

/// The comparison as text: the whole history, each half alone, each year.
pub fn report(a: std.mem.Allocator, cfg: *const Config, g: *const Grid) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = g.ts.len;
    try table(&out, a, cfg, g, "Whole history", 0, n);
    if (n >= 48) {
        try out.append(a, '\n');
        try table(&out, a, cfg, g, "First half", 0, n / 2);
        try out.append(a, '\n');
        try table(&out, a, cfg, g, "Second half", n / 2, n);
        try byYear(&out, a, cfg, g);
    }
    var known: usize = 0;
    for (g.fund) |hour| for (hour) |f| {
        if (!std.math.isNan(f)) known += 1;
    };
    try out.print(a,
        \\
        \\Each run starts with the same money as the account's margin. A trade
        \\pays {d:.1} bps (fee {d:.1}, slippage {d:.1}).
    , .{ cfg.fee_bps + cfg.slippage_bps, cfg.fee_bps, cfg.slippage_bps });
    if (known > 0) {
        try out.print(a, " Funding is the venue's own\nhistory ({d} payments read); where it has none, {d:.1}% a year.", .{ known, cfg.funding_apr * 100 });
    } else {
        try out.print(a, " Funding is a flat {d:.1}% a year,\npaid by longs to shorts (no funding file was found).", .{cfg.funding_apr * 100});
    }
    try out.appendSlice(a,
        \\
        \\A position is liquidated when the hour's worst price leaves less than
        \\the maintenance margin. "trend, days picked" chooses its average again
        \\every month from the months before, never from what came after.
        \\Market holidays are treated as trading days. Past prices say nothing
        \\certain about future ones.
        \\
    );
    return out.items;
}

// ---- tests ----

const testing = std.testing;
const Candle = config.Candle;

/// 2026-06-01 00:00 UTC, a Monday.
const monday: i64 = 20605 * 86400;

fn made(a: std.mem.Allocator, hours: usize, price: *const fn (usize) f64) ![]Candle {
    const out = try a.alloc(Candle, hours);
    for (out, 0..) |*c, t| {
        const o = if (t == 0) price(0) else price(t - 1);
        const cl = price(t);
        c.* = .{ .ts = monday + @as(i64, @intCast(t)) * 3600, .o = o, .h = @max(o, cl), .l = @min(o, cl), .c = cl, .v = 1 };
    }
    return out;
}

fn markets(a: std.mem.Allocator, weights: []const f64) !Config {
    const toks = try a.alloc(config.Token, weights.len);
    for (toks, weights) |*t, w| t.* = .{ .name = "M", .weight = w };
    return .{ .tokens = toks, .perp = true, .fee_bps = 0, .funding_apr = 0, .trend_days = 2, .deadband = 0 };
}

fn flat(_: usize) f64 {
    return 100;
}

fn slide(t: usize) f64 {
    return 100 * std.math.pow(f64, 0.998, @floatFromInt(t));
}

fn climb(t: usize) f64 {
    return 100 * std.math.pow(f64, 1.002, @floatFromInt(t));
}

test "a_long_pays_funding_the_fee_and_the_slippage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.fee_bps = 4;
    cfg.slippage_bps = 6;
    cfg.funding_apr = 0.0876; // 0.001% an hour
    const g = try sim.grid(a, &cfg, &.{try made(a, 102, flat)});
    const r = try run(a, &cfg, &g, .{ .rule = .hold }, 0, 102);
    // 10,000 long: 10.00 to trade, then 101 hours (1 to 101) at 0.0999 each.
    try testing.expectEqual(@as(u32, 1), r.trades);
    try testing.expectApproxEqAbs(@as(f64, 10), r.cost, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 101 * 9990 * 0.00001), r.funding, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 10_000 - 10 - 101 * 9990 * 0.00001), r.final, 0.01);
}

test "funding_from_the_venues_history_replaces_the_flat_rate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.funding_apr = 0.0876;
    // One payment of 1% in hour 50, and a known zero in every other hour.
    const funds = try a.alloc(config.Fund, 102);
    for (funds, 0..) |*f, t| f.* = .{ .ts = monday + @as(i64, @intCast(t)) * 3600 + 2, .rate = if (t == 50) 0.01 else 0 };
    const g = try sim.gridFunded(a, &cfg, &.{try made(a, 102, flat)}, &.{funds});
    const long = try run(a, &cfg, &g, .{ .rule = .hold }, 0, 102);
    try testing.expectApproxEqAbs(@as(f64, 100), long.funding, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 9_900), long.final, 1e-6);
}

test "the_trend_rule_is_short_in_a_falling_market_and_long_in_a_rising_one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try markets(a, &.{1});
    const down = try sim.grid(a, &cfg, &.{try made(a, 400, slide)});
    const hold = try run(a, &cfg, &down, .{ .rule = .hold }, 0, 400);
    const both = try run(a, &cfg, &down, .{ .rule = .trend }, 0, 400);
    const long_only = try run(a, &cfg, &down, .{ .rule = .trend_long }, 0, 400);
    try testing.expect(hold.ret < -0.5);
    try testing.expect(both.ret > 0.5);
    try testing.expectEqual(@as(f64, 0), long_only.ret);
    try testing.expectEqual(@as(u32, 0), long_only.trades);

    const up = try sim.grid(a, &cfg, &.{try made(a, 400, climb)});
    const rising = try run(a, &cfg, &up, .{ .rule = .trend }, 0, 400);
    const short_only = try run(a, &cfg, &up, .{ .rule = .trend_short }, 0, 400);
    try testing.expect(rising.ret > 0.5);
    try testing.expectEqual(@as(f64, 0), short_only.ret);
}

test "a_short_gains_what_the_price_loses_and_receives_funding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    const g = try sim.grid(a, &cfg, &.{try made(a, 400, slide)});
    const free = try run(a, &cfg, &g, .{ .rule = .trend_short }, 0, 400);
    cfg.funding_apr = 0.5;
    const paid = try run(a, &cfg, &g, .{ .rule = .trend_short }, 0, 400);
    try testing.expect(free.ret > 0);
    try testing.expect(paid.final > free.final);
    try testing.expect(paid.funding < 0);
}

/// Flat at 100, then 103 from Tuesday 00:00 New York (04:00 UTC in June),
/// 106 from Tuesday 05:00 New York.
fn gapUp(t: usize) f64 {
    if (t < 28) return 100;
    if (t < 33) return 103;
    return 106;
}

fn gapDown(t: usize) f64 {
    if (t < 28) return 100;
    if (t < 33) return 97;
    return 94;
}

test "an_overnight_fall_is_shorted_until_eleven_and_a_rise_bought" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.drift_add = 0.5;
    const down = try sim.grid(a, &cfg, &.{try made(a, 60, gapDown)});
    const short = try run(a, &cfg, &down, .{ .rule = .drift }, 0, 60);
    // 5,000 short at 97, closed at 94.
    try testing.expectApproxEqAbs(@as(f64, 10_000 + 5000.0 / 97.0 * 3.0), short.final, 0.001);
    try testing.expectEqual(@as(u32, 2), short.trades);
    const long_only = try run(a, &cfg, &down, .{ .rule = .drift_long }, 0, 60);
    try testing.expectEqual(@as(u32, 0), long_only.trades);

    const up = try sim.grid(a, &cfg, &.{try made(a, 60, gapUp)});
    const long = try run(a, &cfg, &up, .{ .rule = .drift }, 0, 60);
    try testing.expectApproxEqAbs(@as(f64, 10_000 + 5000.0 / 103.0 * 3.0), long.final, 0.001);
}

test "the_pair_is_long_the_strongest_and_short_the_weakest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{ 0.5, 0.5 });
    cfg.pair_days = 2;
    cfg.pair_size = 0.5;
    // Two weeks: the pair is set on the second Monday.
    const g = try sim.grid(a, &cfg, &.{ try made(a, 300, climb), try made(a, 300, slide) });
    const r = try run(a, &cfg, &g, .{ .rule = .pair }, 0, 300);
    try testing.expect(r.trades >= 2);
    try testing.expect(r.ret > 0.1);
}

test "positions_are_scaled_down_to_the_leverage_limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{ 1, 1 });
    cfg.max_leverage = 1;
    const g = try sim.grid(a, &cfg, &.{ try made(a, 400, climb), try made(a, 400, climb) });
    const capped = try run(a, &cfg, &g, .{ .rule = .trend }, 0, 400);
    cfg.max_leverage = 2;
    const full = try run(a, &cfg, &g, .{ .rule = .trend }, 0, 400);
    try testing.expect(full.ret > capped.ret * 1.5);
}

/// 100, one hour whose low is 55 but which closes back at 100.
fn spike(a: std.mem.Allocator) ![]Candle {
    const cs = try made(a, 60, flat);
    cs[30].l = 55;
    return cs;
}

test "a_dip_inside_an_hour_liquidates_a_leveraged_long" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{2});
    cfg.max_leverage = 2;
    const g = try sim.grid(a, &cfg, &.{try spike(a)});
    const r = try run(a, &cfg, &g, .{ .rule = .hold }, 0, 60);
    // 200 units: at 55 the account is worth 1,000, over the 5% margin (550).
    try testing.expectEqual(@as(u32, 0), r.liquidations);
    try testing.expectApproxEqAbs(@as(f64, 10_000), r.final, 1e-6);

    const deeper = try made(a, 60, flat);
    deeper[30].l = 52;
    const g2 = try sim.grid(a, &cfg, &.{deeper});
    const gone = try run(a, &cfg, &g2, .{ .rule = .hold }, 0, 60);
    // At 52 the account is worth 400, under the 520 margin: closed there,
    // and the fee (2% of 10,400) comes off: 192 left, though the hour
    // closed back at 100.
    try testing.expectEqual(@as(u32, 1), gone.liquidations);
    try testing.expectApproxEqAbs(@as(f64, 400 - 208), gone.final, 1e-6);
    try testing.expect(gone.max_fall > 0.96);
}

test "a_lost_account_ends_the_run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{2});
    cfg.max_leverage = 2;
    const cs = try made(a, 60, flat);
    cs[30].l = 40;
    const g = try sim.grid(a, &cfg, &.{cs});
    const curve = try a.alloc(f64, 60);
    const r = try run(a, &cfg, &g, .{ .rule = .hold, .curve = curve }, 0, 60);
    try testing.expectEqual(@as(f64, -1), r.ret);
    try testing.expectEqual(@as(f64, 1), r.max_fall);
    try testing.expectEqual(@as(f64, 10_000), curve[29]);
    try testing.expectEqual(@as(f64, 0), curve[30]);
    try testing.expectEqual(@as(f64, 0), curve[59]);
}

fn upThenDown(t: usize) f64 {
    return if (t < 1500) climb(t) else climb(1500) * std.math.pow(f64, 0.998, @floatFromInt(t - 1500));
}

test "the_walk_forward_rule_waits_for_its_lookback_then_follows_the_trend" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.weekends = true;
    cfg.walk_lookback_days = 30;
    cfg.walk_every_days = 10;
    const g = try sim.grid(a, &cfg, &.{try made(a, 3000, upThenDown)});
    // Nothing is traded in the first 30 days.
    const early = try run(a, &cfg, &g, .{ .rule = .walk }, 0, 700);
    try testing.expectEqual(@as(u32, 0), early.trades);
    const r = try run(a, &cfg, &g, .{ .rule = .walk }, 0, 3000);
    try testing.expect(r.trades >= 2);
    try testing.expect(r.ret > 1);
}

test "the_perp_report_has_a_row_for_each_rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try markets(a, &.{ 0.5, 0.5 });
    const g = try sim.grid(a, &cfg, &.{ try made(a, 400, climb), try made(a, 400, slide) });
    const text = try report(a, &cfg, &g);
    for ([_][]const u8{ "Whole history: 2026-06-01 to 2026-06-17 (400 hours)", "Second half", "\nhold long ", "\ntrend long/short", "\ntrend short only", "\ntrend, days picked", "\ndrift long only", "\nstrong/weak pair", "liquidated", "flat 0.0% a year" }) |want_text| {
        try testing.expect(std.mem.indexOf(u8, text, want_text) != null);
    }
    try testing.expect(std.mem.indexOf(u8, text, "By calendar year") == null);
}

test "a_history_over_two_years_is_also_shown_by_year" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.walk_on = false;
    cfg.pair_on = false;
    cfg.drift_on = false;
    // From 1 June 2026: 6,000 hours reach into February 2027.
    const g = try sim.grid(a, &cfg, &.{try made(a, 6000, flat)});
    const text = try report(a, &cfg, &g);
    try testing.expect(std.mem.indexOf(u8, text, "By calendar year") != null);
    try testing.expect(std.mem.indexOf(u8, text, "2026") != null and std.mem.indexOf(u8, text, "         2027") != null);
}
