//! The strategies, run over past candles. A decision is made at an hour's
//! close from what was known then, and traded at the next hour's open,
//! with the swap's fee and the price it moves taken off.
const std = @import("std");
const config = @import("config.zig");
const clock = @import("clock.zig");
const Candle = config.Candle;
const Config = config.Config;

pub const Switches = struct {
    rebalance: bool = false,
    vol_scale: bool = false,
    drift: bool = false,
    trend: bool = false,
    stop: bool = false,
};

pub const Result = struct {
    final: f64,
    /// 0.1 is +10%.
    ret: f64,
    /// The largest fall from a high, as a share: 0.2 is -20%.
    max_fall: f64,
    trades: u32,
    cost: f64,
};

/// Every token's prices on one hourly timeline, from the first hour all
/// of them have. An hour a token has no candle for repeats its last close.
pub const Grid = struct {
    ts: []i64,
    open: [][]f64,
    close: [][]f64,
    /// The average close over the trend window; 0 until there is a whole window.
    sma: [][]f64,
    /// The hourly move (rms) over the volatility window; 0 until a week is there.
    vol: [][]f64,
    high: [][]f64,
    low: [][]f64,
    /// The sum of every close up to and with this hour, for an average over any window.
    psum: [][]f64,
    /// Funding paid in this hour, as a share of a position; NaN: not known.
    fund: [][]f64,

    /// The average close of the `w` hours ending with `t`; 0 before there are `w`.
    pub fn average(g: *const Grid, t: usize, i: usize, w: usize) f64 {
        if (w == 0 or t + 1 < w) return 0;
        const before: f64 = if (t >= w) g.psum[t - w][i] else 0;
        return (g.psum[t][i] - before) / @as(f64, @floatFromInt(w));
    }
};

pub fn grid(a: std.mem.Allocator, cfg: *const Config, series: []const []const Candle) !Grid {
    return gridFunded(a, cfg, series, null);
}

/// As `grid`, with each market's funding payments put on the timeline.
pub fn gridFunded(a: std.mem.Allocator, cfg: *const Config, series: []const []const Candle, funding: ?[]const []const config.Fund) !Grid {
    const n = series.len;
    var start: i64 = 0;
    var end: i64 = 0;
    for (series) |s| {
        if (s.len == 0) return error.NoCandles;
        start = @max(start, s[0].ts);
        end = @max(end, s[s.len - 1].ts);
    }
    start = @divFloor(start, 3600) * 3600;
    if (end < start) return error.NoCandles;
    const hours: usize = @intCast(@divFloor(end - start, 3600) + 1);
    const g: Grid = .{
        .ts = try a.alloc(i64, hours),
        .open = try a.alloc([]f64, hours),
        .close = try a.alloc([]f64, hours),
        .sma = try a.alloc([]f64, hours),
        .vol = try a.alloc([]f64, hours),
        .high = try a.alloc([]f64, hours),
        .low = try a.alloc([]f64, hours),
        .psum = try a.alloc([]f64, hours),
        .fund = try a.alloc([]f64, hours),
    };
    const at = try a.alloc(usize, n);
    const last = try a.alloc(f64, n);
    for (series, 0..) |s, i| {
        var k: usize = 0;
        while (k + 1 < s.len and s[k + 1].ts <= start) k += 1;
        at[i] = k;
        last[i] = if (s[k].ts < start) s[k].c else s[k].o;
    }
    const sma_w: usize = @as(usize, cfg.trend_days) * 24;
    const vol_w: usize = @as(usize, cfg.vol_days) * 24;
    const sum = try a.alloc(f64, n);
    const sq = try a.alloc(f64, n);
    @memset(sum, 0);
    @memset(sq, 0);
    for (0..hours) |t| {
        const ts = start + @as(i64, @intCast(t)) * 3600;
        g.ts[t] = ts;
        g.open[t] = try a.alloc(f64, n);
        g.close[t] = try a.alloc(f64, n);
        g.sma[t] = try a.alloc(f64, n);
        g.vol[t] = try a.alloc(f64, n);
        g.high[t] = try a.alloc(f64, n);
        g.low[t] = try a.alloc(f64, n);
        g.psum[t] = try a.alloc(f64, n);
        g.fund[t] = try a.alloc(f64, n);
        for (series, 0..) |s, i| {
            while (at[i] < s.len and s[at[i]].ts < ts) at[i] += 1;
            if (at[i] < s.len and s[at[i]].ts == ts) {
                const c = s[at[i]];
                g.open[t][i] = c.o;
                g.close[t][i] = c.c;
                g.high[t][i] = @max(c.h, @max(c.o, c.c));
                g.low[t][i] = @min(if (c.l > 0) c.l else c.o, @min(c.o, c.c));
            } else {
                g.open[t][i] = last[i];
                g.close[t][i] = last[i];
                g.high[t][i] = last[i];
                g.low[t][i] = last[i];
            }
            last[i] = g.close[t][i];
            g.psum[t][i] = g.close[t][i] + (if (t > 0) g.psum[t - 1][i] else 0);
            g.fund[t][i] = std.math.nan(f64);

            sum[i] += g.close[t][i];
            if (t >= sma_w) sum[i] -= g.close[t - sma_w][i];
            g.sma[t][i] = if (t + 1 >= sma_w) sum[i] / @as(f64, @floatFromInt(sma_w)) else 0;

            if (t > 0) {
                const r = @log(g.close[t][i] / g.close[t - 1][i]);
                sq[i] += r * r;
            }
            if (t > vol_w) {
                const r = @log(g.close[t - vol_w][i] / g.close[t - vol_w - 1][i]);
                sq[i] -= r * r;
            }
            const have = @min(t, vol_w);
            g.vol[t][i] = if (have >= 168) @sqrt(@max(sq[i], 0) / @as(f64, @floatFromInt(have))) else 0;
        }
    }
    if (funding) |all| for (all, 0..) |list, i| {
        if (i >= n) break;
        for (list) |f| {
            const hour = @divFloor(f.ts, 3600) * 3600;
            if (hour < start or hour > end) continue;
            const t: usize = @intCast(@divFloor(hour - start, 3600));
            g.fund[t][i] = f.rate + (if (std.math.isNan(g.fund[t][i])) 0 else g.fund[t][i]);
        }
    };
    return g;
}

const Tag = enum { core, stop, drift_buy, drift_cut, drift_sell, drift_rebuy };
const Order = struct { i: usize, buy: bool, x: f64, tag: Tag };

/// What a swap of `notional` USD costs: the fee, and the price it moves in
/// a pool of `liquidity` USD.
pub fn swapCost(cfg: *const Config, notional: f64, liquidity: f64) f64 {
    const impact = if (liquidity > 0) notional * notional / liquidity else 0;
    return notional * (cfg.fee_bps + cfg.slippage_bps) / 10_000 + impact;
}

/// Runs hours `from` up to `to` of the grid.
pub fn run(a: std.mem.Allocator, cfg: *const Config, g: *const Grid, sw: Switches, from: usize, to: usize) !Result {
    const n = cfg.tokens.len;
    std.debug.assert(from < to and to <= g.ts.len);
    const units = try a.alloc(f64, n);
    const high = try a.alloc(f64, n);
    const below = try a.alloc(u32, n);
    const cool_until = try a.alloc(i64, n);
    const ref = try a.alloc(f64, n);
    const drift_units = try a.alloc(f64, n);
    const drift_cash = try a.alloc(f64, n);
    const trend_factor = try a.alloc(f64, n);
    const last_factor = try a.alloc(f64, n);
    const target = try a.alloc(f64, n);
    for (0..n) |i| {
        units[i] = 0;
        high[i] = 0;
        below[i] = 0;
        cool_until[i] = 0;
        ref[i] = 0;
        drift_units[i] = 0;
        drift_cash[i] = 0;
        trend_factor[i] = 1;
        last_factor[i] = 1;
    }
    var cash = cfg.start;
    var trades: u32 = 0;
    var cost_total: f64 = 0;
    var peak = cfg.start;
    var max_fall: f64 = 0;
    var value = cfg.start;

    var orders: std.ArrayList(Order) = .empty;
    for (cfg.tokens, 0..) |tok, i| {
        if (tok.weight > 0) try orders.append(a, .{ .i = i, .buy = true, .x = tok.weight * cfg.start, .tag = .core });
    }

    for (from..to) |t| {
        // What was decided an hour ago is traded at this hour's open: sells first.
        for ([_]bool{ false, true }) |buying| {
            for (orders.items) |o| {
                if (o.buy != buying) continue;
                const price = g.open[t][o.i];
                const liq = cfg.tokens[o.i].liquidity;
                if (!o.buy) {
                    const u = @min(o.x, units[o.i]);
                    if (u <= 0) continue;
                    const notional = u * price;
                    const cost = @min(swapCost(cfg, notional, liq), notional);
                    cash += notional - cost;
                    units[o.i] -= u;
                    cost_total += cost;
                    trades += 1;
                    switch (o.tag) {
                        .drift_cut => drift_cash[o.i] = notional - cost,
                        .drift_sell => drift_units[o.i] = 0,
                        .stop => drift_units[o.i] = 0,
                        else => {},
                    }
                } else {
                    const x = @min(o.x, cash);
                    if (o.tag == .drift_rebuy) drift_cash[o.i] = 0;
                    if (x < 1) continue;
                    const cost = @min(swapCost(cfg, x, liq), x);
                    const got = (x - cost) / price;
                    units[o.i] += got;
                    cash -= x;
                    cost_total += cost;
                    trades += 1;
                    if (o.tag == .drift_buy) drift_units[o.i] += got;
                }
            }
        }
        orders.clearRetainingCapacity();

        value = cash;
        for (0..n) |i| value += units[i] * g.close[t][i];
        peak = @max(peak, value);
        max_fall = @max(max_fall, (peak - value) / peak);
        if (t + 1 >= to) break;

        // Decisions, from this hour's close.
        const end = g.ts[t] + 3600;
        const e = clock.et(end);
        const weekday = e.weekday < 5;

        var vol_sum: f64 = 0;
        var weight_sum: f64 = 0;
        var vols_known = true;
        for (cfg.tokens, 0..) |tok, i| {
            if (tok.weight <= 0) continue;
            if (g.vol[t][i] <= 0) vols_known = false else vol_sum += tok.weight / g.vol[t][i];
            weight_sum += tok.weight;
        }

        for (cfg.tokens, 0..) |tok, i| {
            const p = g.close[t][i];
            var cooling = end < cool_until[i];
            var stopped = false;

            if (sw.stop and !cooling and units[i] > 0) {
                high[i] = @max(high[i], p);
                if (p < high[i] * (1 - cfg.stop_trail)) below[i] += 1 else below[i] = 0;
                if (below[i] >= cfg.stop_confirm_hours) {
                    try orders.append(a, .{ .i = i, .buy = false, .x = units[i], .tag = .stop });
                    cool_until[i] = end + @as(i64, cfg.stop_cooldown_hours) * 3600;
                    high[i] = 0;
                    below[i] = 0;
                    drift_cash[i] = 0;
                    stopped = true;
                    cooling = true;
                }
            }

            if (sw.drift and tok.drift and weekday) {
                if (e.hour == 20) ref[i] = p;
                if (e.hour == 11) {
                    if (drift_units[i] > 0 and !stopped) try orders.append(a, .{ .i = i, .buy = false, .x = drift_units[i], .tag = .drift_sell });
                    if (drift_cash[i] > 0) {
                        if (cooling) drift_cash[i] = 0 else try orders.append(a, .{ .i = i, .buy = true, .x = drift_cash[i], .tag = .drift_rebuy });
                    }
                }
                if (e.hour == 4 and (e.weekday == 0 or !cfg.drift_monday_only) and ref[i] > 0 and !cooling and drift_units[i] == 0 and drift_cash[i] == 0) {
                    const move = p / ref[i] - 1;
                    if (move > cfg.drift_threshold) {
                        try orders.append(a, .{ .i = i, .buy = true, .x = cfg.drift_add * value, .tag = .drift_buy });
                    } else if (move < -cfg.drift_threshold and units[i] > 0) {
                        try orders.append(a, .{ .i = i, .buy = false, .x = cfg.drift_cut * units[i], .tag = .drift_cut });
                    }
                }
            }

            if (sw.trend and weekday and e.hour == 15 and g.sma[t][i] > 0) {
                trend_factor[i] = if (p < g.sma[t][i]) 0.5 else 1;
            }

            var base = tok.weight;
            if (sw.vol_scale and vols_known and vol_sum > 0 and tok.weight > 0) base = tok.weight / g.vol[t][i] * weight_sum / vol_sum;
            const factor: f64 = if (cooling) 0 else trend_factor[i];
            target[i] = base * factor;

            if (!sw.rebalance or !weekday or e.hour < 12 or e.hour > 16) continue;
            if (stopped or cooling or drift_units[i] > 0 or drift_cash[i] > 0) {
                if (cooling) last_factor[i] = 0;
                continue;
            }
            const w = units[i] * p / value;
            if (factor != last_factor[i]) {
                // The target itself moved (the trend turned, or a stop's wait ended): go to it.
                last_factor[i] = factor;
                if (w > target[i]) {
                    try orders.append(a, .{ .i = i, .buy = false, .x = (w - target[i]) * value / p, .tag = .core });
                } else if (w < target[i]) {
                    try orders.append(a, .{ .i = i, .buy = true, .x = (target[i] - w) * value, .tag = .core });
                }
            } else if (w > target[i] + cfg.band) {
                try orders.append(a, .{ .i = i, .buy = false, .x = (w - target[i] - cfg.band) * value / p, .tag = .core });
            } else if (w < target[i] - cfg.band) {
                try orders.append(a, .{ .i = i, .buy = true, .x = (target[i] - cfg.band - w) * value, .tag = .core });
            }
        }
    }
    return .{ .final = value, .ret = value / cfg.start - 1, .max_fall = max_fall, .trades = trades, .cost = cost_total };
}

pub const Row = struct { name: []const u8, sw: Switches };

/// The strategies compared: holding, the basket, the basket with each
/// rule the file has on, and all of them.
pub fn rows(a: std.mem.Allocator, cfg: *const Config) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    const base: Switches = .{ .rebalance = true, .vol_scale = cfg.vol_scale };
    try out.append(a, .{ .name = "hold", .sw = .{} });
    try out.append(a, .{ .name = "basket", .sw = base });
    var all = base;
    var extra: u32 = 0;
    if (cfg.drift_on) {
        var s = base;
        s.drift = true;
        all.drift = true;
        extra += 1;
        try out.append(a, .{ .name = "basket + drift", .sw = s });
    }
    if (cfg.trend_on) {
        var s = base;
        s.trend = true;
        all.trend = true;
        extra += 1;
        try out.append(a, .{ .name = "basket + trend", .sw = s });
    }
    if (cfg.stop_on) {
        var s = base;
        s.stop = true;
        all.stop = true;
        extra += 1;
        try out.append(a, .{ .name = "basket + stop", .sw = s });
    }
    if (extra > 1) try out.append(a, .{ .name = "all", .sw = all });
    return out.items;
}

pub fn signed(a: std.mem.Allocator, x: f64) ![]u8 {
    return std.fmt.allocPrint(a, "{s}{d:.2}%", .{ if (x >= 0) "+" else "-", @abs(x) * 100 });
}

pub fn pad(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8, width: usize, left: bool) !void {
    if (left) try out.appendSlice(a, s);
    if (s.len < width) try out.appendNTimes(a, ' ', width - s.len);
    if (!left) try out.appendSlice(a, s);
}

fn table(out: *std.ArrayList(u8), a: std.mem.Allocator, cfg: *const Config, g: *const Grid, title: []const u8, from: usize, to: usize) !void {
    try out.print(a, "{s}: {s} to {s} ({d} hours)\n", .{ title, try clock.dateText(a, g.ts[from]), try clock.dateText(a, g.ts[to - 1]), to - from });
    try pad(out, a, "", 16, true);
    for ([_][]const u8{ "return", "vs hold", "largest fall", "trades", "cost" }) |h| try pad(out, a, h, 14, false);
    try out.append(a, '\n');
    var hold_ret: f64 = 0;
    for (try rows(a, cfg), 0..) |row, k| {
        const r = try run(a, cfg, g, row.sw, from, to);
        if (k == 0) hold_ret = r.ret;
        try pad(out, a, row.name, 16, true);
        try pad(out, a, try signed(a, r.ret), 14, false);
        try pad(out, a, if (k == 0) "" else try signed(a, r.ret - hold_ret), 14, false);
        try pad(out, a, try signed(a, -r.max_fall), 14, false);
        try pad(out, a, try std.fmt.allocPrint(a, "{d}", .{r.trades}), 14, false);
        try pad(out, a, try std.fmt.allocPrint(a, "${d:.0}", .{r.cost}), 14, false);
        try out.append(a, '\n');
    }
}

/// The comparison as text: the whole history, then each half alone.
pub fn report(a: std.mem.Allocator, cfg: *const Config, g: *const Grid) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = g.ts.len;
    try table(&out, a, cfg, g, "Whole history", 0, n);
    if (n >= 48) {
        try out.append(a, '\n');
        try table(&out, a, cfg, g, "First half", 0, n / 2);
        try out.append(a, '\n');
        try table(&out, a, cfg, g, "Second half", n / 2, n);
    }
    try out.appendSlice(a,
        \\
        \\Each run starts with the same money and buys the basket in its first hour.
        \\Costs are in the returns. Market holidays are treated as trading days.
        \\Past prices say nothing certain about future ones.
        \\
    );
    return out.items;
}

// ---- tests ----

const testing = std.testing;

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

fn flat(_: usize) f64 {
    return 100;
}

fn one(a: std.mem.Allocator, weight: f64) !Config {
    const toks = try a.alloc(config.Token, 1);
    toks[0] = .{ .name = "T", .weight = weight };
    return .{ .tokens = toks, .fee_bps = 10 };
}

test "the_test_monday_is_a_monday" {
    try testing.expectEqual(clock.daysFromCivil(2026, 6, 1) * 86400, monday);
    try testing.expectEqual(@as(u8, 0), clock.et(monday + 12 * 3600).weekday);
}

test "holding_a_flat_price_loses_only_the_fee" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try one(a, 0.5);
    const g = try grid(a, &cfg, &.{try made(a, 200, flat)});
    const r = try run(a, &cfg, &g, .{}, 0, 200);
    // 5,000 bought at 0.10%: 5.00 gone.
    try testing.expectApproxEqAbs(@as(f64, 9995), r.final, 0.001);
    try testing.expectEqual(@as(u32, 1), r.trades);
    try testing.expectApproxEqAbs(@as(f64, 5), r.cost, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 0.0005), r.max_fall, 0.00001);
}

test "a_swap_in_a_small_pool_costs_more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cfg = try one(arena.allocator(), 0.5);
    cfg.fee_bps = 25;
    try testing.expectApproxEqAbs(@as(f64, 2.5), swapCost(&cfg, 1000, 0), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3.5), swapCost(&cfg, 1000, 1_000_000), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 12.5), swapCost(&cfg, 1000, 100_000), 1e-9);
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

test "an_overnight_rise_is_followed_and_sold_at_eleven" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 0.5);
    cfg.fee_bps = 0;
    cfg.band = 1;
    const g = try grid(a, &cfg, &.{try made(a, 60, gapUp)});
    const plain = try run(a, &cfg, &g, .{ .rebalance = true }, 0, 60);
    const drift = try run(a, &cfg, &g, .{ .rebalance = true, .drift = true }, 0, 60);
    // Plain: 50 units, 5,000 cash: 10,300. Drift: 10% of 10,150 bought at
    // 103 at 04:00 New York, sold at 106 at 11:00.
    try testing.expectApproxEqAbs(@as(f64, 10_300), plain.final, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 10_300 + 1015.0 / 103.0 * 3.0), drift.final, 0.001);
    try testing.expectEqual(@as(u32, 3), drift.trades);
}

test "an_overnight_fall_moves_part_to_cash_and_buys_it_back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 0.5);
    cfg.fee_bps = 0;
    cfg.band = 1;
    const g = try grid(a, &cfg, &.{try made(a, 60, gapDown)});
    const plain = try run(a, &cfg, &g, .{ .rebalance = true }, 0, 60);
    const drift = try run(a, &cfg, &g, .{ .rebalance = true, .drift = true }, 0, 60);
    try testing.expectApproxEqAbs(@as(f64, 9_700), plain.final, 0.001);
    // 25 units sold at 97, bought back at 94: 25 * 3 saved.
    try testing.expectApproxEqAbs(@as(f64, 9_775), drift.final, 0.001);
    try testing.expectEqual(@as(u32, 3), drift.trades);
}

test "with_monday_only_a_weeknight_move_is_left_alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 0.5);
    cfg.fee_bps = 0;
    cfg.band = 1;
    cfg.drift_monday_only = true;
    const g = try grid(a, &cfg, &.{try made(a, 60, gapUp)});
    // The rise is in the night to Tuesday.
    const drift = try run(a, &cfg, &g, .{ .rebalance = true, .drift = true }, 0, 60);
    try testing.expectApproxEqAbs(@as(f64, 10_300), drift.final, 0.001);
    try testing.expectEqual(@as(u32, 1), drift.trades);
}

fn slide(t: usize) f64 {
    return 100 * std.math.pow(f64, 0.998, @floatFromInt(t));
}

test "a_trailing_stop_sells_once_the_fall_lasts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 1);
    cfg.fee_bps = 0;
    cfg.stop_trail = 0.10;
    cfg.stop_confirm_hours = 2;
    cfg.stop_cooldown_hours = 10_000;
    const g = try grid(a, &cfg, &.{try made(a, 300, slide)});
    const hold = try run(a, &cfg, &g, .{}, 0, 300);
    const stop = try run(a, &cfg, &g, .{ .rebalance = true, .stop = true }, 0, 300);
    try testing.expect(hold.ret < -0.40);
    try testing.expect(stop.ret > -0.12 and stop.ret < -0.10);
    try testing.expectEqual(@as(u32, 2), stop.trades);
}

fn doubling(t: usize) f64 {
    return if (t < 40) 100 else 200;
}

test "a_token_outside_its_band_is_sold_back_to_the_bands_edge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 0.5);
    cfg.fee_bps = 0;
    cfg.band = 0.05;
    const g = try grid(a, &cfg, &.{try made(a, 80, doubling)});
    const r = try run(a, &cfg, &g, .{ .rebalance = true }, 0, 80);
    // 50 units at 200 and 5,000 cash: 15,000, the token 2/3 of it. Sold down to 55%.
    try testing.expectEqual(@as(u32, 2), r.trades);
    try testing.expectApproxEqAbs(@as(f64, 15_000), r.final, 0.001);
}

test "a_decision_trades_at_the_next_hours_open_not_at_its_own_close" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try one(a, 1);
    cfg.fee_bps = 0;
    const cs = try made(a, 10, flat);
    cs[0].o = 200; // the first hour opens high: the first buy pays it
    const g = try grid(a, &cfg, &.{cs});
    const r = try run(a, &cfg, &g, .{}, 0, 10);
    try testing.expectApproxEqAbs(@as(f64, 5_000), r.final, 0.001);
}

test "the_report_has_a_row_for_each_strategy_and_both_halves" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try one(a, 0.5);
    const g = try grid(a, &cfg, &.{try made(a, 400, slide)});
    const text = try report(a, &cfg, &g);
    for ([_][]const u8{ "Whole history: 2026-06-01 to 2026-06-17 (400 hours)", "First half", "Second half", "\nhold ", "\nbasket + drift", "\nbasket + stop", "\nall " }) |want| {
        try testing.expect(std.mem.indexOf(u8, text, want) != null);
    }
}

test "a_token_with_a_missing_hour_keeps_its_last_close" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try one(a, 0.5);
    var cs = [_]Candle{
        .{ .ts = monday, .o = 10, .h = 11, .l = 10, .c = 11, .v = 1 },
        .{ .ts = monday + 3 * 3600, .o = 12, .h = 13, .l = 12, .c = 13, .v = 1 },
    };
    const g = try grid(a, &cfg, &.{&cs});
    try testing.expectEqual(@as(usize, 4), g.ts.len);
    try testing.expectEqual(@as(f64, 11), g.close[1][0]);
    try testing.expectEqual(@as(f64, 11), g.open[2][0]);
    try testing.expectEqual(@as(f64, 13), g.close[3][0]);
}
