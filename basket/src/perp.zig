//! Rules for perp markets, run over past candles. A position can be long
//! or short; it costs a fee to change and pays (or receives) funding while
//! it is held. Like `sim.zig`, a decision is made at an hour's close and
//! traded at the next hour's open.
const std = @import("std");
const config = @import("config.zig");
const clock = @import("clock.zig");
const sim = @import("sim.zig");
const Config = config.Config;
const Grid = sim.Grid;
const Result = sim.Result;

pub const Rule = enum {
    /// Long every market at its weight, never traded again.
    hold,
    /// Long over the average price, short under it.
    trend,
    /// Long over the average, nothing under it.
    trend_long,
    /// Short under the average, nothing over it.
    trend_short,
    /// After an off-hours move: long a rise, short a fall, until 11:00 New York.
    drift,
    /// The same, rises only.
    drift_long,
    /// Each Monday: long the strongest market, short the weakest.
    pair,
};

/// Runs hours `from` up to `to` of the grid.
pub fn run(a: std.mem.Allocator, cfg: *const Config, g: *const Grid, rule: Rule, from: usize, to: usize) !Result {
    const n = cfg.tokens.len;
    std.debug.assert(from < to and to <= g.ts.len);
    const units = try a.alloc(f64, n);
    const want = try a.alloc(f64, n);
    const ref = try a.alloc(f64, n);
    @memset(units, 0);
    @memset(ref, 0);
    var pending = false;
    var drift_open = false;
    var eq = cfg.start;
    var peak = eq;
    var max_fall: f64 = 0;
    var trades: u32 = 0;
    var cost_total: f64 = 0;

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
                const cost = sim.swapCost(cfg, @abs(want[i] - cur) * eq, cfg.tokens[i].liquidity);
                eq -= cost;
                cost_total += cost;
                trades += 1;
                units[i] = want[i] * eq / price;
            }
        }
        pending = false;
        for (0..n) |i| {
            eq += units[i] * (g.close[t][i] - g.open[t][i]);
            // Funding: a long pays it, a short receives it.
            eq -= units[i] * g.close[t][i] * cfg.funding_apr / 8760;
        }
        if (eq <= 0) {
            // The account is gone: a venue would have closed it before this.
            return .{ .final = 0, .ret = -1, .max_fall = 1, .trades = trades, .cost = cost_total };
        }
        peak = @max(peak, eq);
        max_fall = @max(max_fall, (peak - eq) / peak);
        if (t + 1 >= to) break;

        const e = clock.et(g.ts[t] + 3600);
        const weekday = e.weekday < 5;
        const day_ok = weekday or cfg.weekends;

        if (t == from) {
            for (cfg.tokens, 0..) |tok, i| want[i] = if (rule == .hold) tok.weight else 0;
            pending = rule == .hold;
            continue;
        }
        switch (rule) {
            .hold => {},
            .trend, .trend_long, .trend_short => if (day_ok and e.hour == 15) {
                for (cfg.tokens, 0..) |tok, i| {
                    const avg = g.sma[t][i];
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
                    var worst: usize = 0;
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
                            worst = i;
                        }
                    }
                    if (best != worst) {
                        want[best] = cfg.pair_size;
                        want[worst] = -cfg.pair_size;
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
    return .{ .final = eq, .ret = eq / cfg.start - 1, .max_fall = max_fall, .trades = trades, .cost = cost_total };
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

fn table(out: *std.ArrayList(u8), a: std.mem.Allocator, cfg: *const Config, g: *const Grid, title: []const u8, from: usize, to: usize) !void {
    try out.print(a, "{s}: {s} to {s} ({d} hours)\n", .{ title, try clock.dateText(a, g.ts[from]), try clock.dateText(a, g.ts[to - 1]), to - from });
    try sim.pad(out, a, "", 18, true);
    for ([_][]const u8{ "return", "vs hold", "largest fall", "trades", "cost" }) |h| try sim.pad(out, a, h, 14, false);
    try out.append(a, '\n');
    var hold_ret: f64 = 0;
    for (try rows(a, cfg), 0..) |row, k| {
        const r = try run(a, cfg, g, row.rule, from, to);
        if (k == 0) hold_ret = r.ret;
        try sim.pad(out, a, row.name, 18, true);
        try sim.pad(out, a, try sim.signed(a, r.ret), 14, false);
        try sim.pad(out, a, if (k == 0) "" else try sim.signed(a, r.ret - hold_ret), 14, false);
        try sim.pad(out, a, try sim.signed(a, -r.max_fall), 14, false);
        try sim.pad(out, a, try std.fmt.allocPrint(a, "{d}", .{r.trades}), 14, false);
        try sim.pad(out, a, try std.fmt.allocPrint(a, "${d:.0}", .{r.cost}), 14, false);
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
    try out.print(a,
        \\
        \\Each run starts with the same money as the account's margin. Fees and
        \\funding ({d:.1}% a year, paid by longs to shorts) are in the returns; the
        \\cost column is fees alone. Market holidays are treated as trading days.
        \\Past prices say nothing certain about future ones.
        \\
    , .{cfg.funding_apr * 100});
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

test "a_long_pays_funding_and_the_fee" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    cfg.fee_bps = 10;
    cfg.funding_apr = 0.0876; // 0.001% an hour
    const g = try sim.grid(a, &cfg, &.{try made(a, 102, flat)});
    const r = try run(a, &cfg, &g, .hold, 0, 102);
    // 10,000 long: 10.00 fee, then 101 hours (1 to 101) at 0.0999 each.
    try testing.expectEqual(@as(u32, 1), r.trades);
    try testing.expectApproxEqAbs(@as(f64, 10), r.cost, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10_000 - 10 - 101 * 9990 * 0.00001), r.final, 0.01);
}

test "the_trend_rule_is_short_in_a_falling_market_and_long_in_a_rising_one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try markets(a, &.{1});
    const down = try sim.grid(a, &cfg, &.{try made(a, 400, slide)});
    const hold = try run(a, &cfg, &down, .hold, 0, 400);
    const both = try run(a, &cfg, &down, .trend, 0, 400);
    const long_only = try run(a, &cfg, &down, .trend_long, 0, 400);
    try testing.expect(hold.ret < -0.5);
    try testing.expect(both.ret > 0.5);
    try testing.expectEqual(@as(f64, 0), long_only.ret);
    try testing.expectEqual(@as(u32, 0), long_only.trades);

    const up = try sim.grid(a, &cfg, &.{try made(a, 400, climb)});
    const rising = try run(a, &cfg, &up, .trend, 0, 400);
    const short_only = try run(a, &cfg, &up, .trend_short, 0, 400);
    try testing.expect(rising.ret > 0.5);
    try testing.expectEqual(@as(f64, 0), short_only.ret);
}

test "a_short_gains_what_the_price_loses_and_receives_funding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{1});
    const g = try sim.grid(a, &cfg, &.{try made(a, 400, slide)});
    const free = try run(a, &cfg, &g, .trend_short, 0, 400);
    cfg.funding_apr = 0.5;
    const paid = try run(a, &cfg, &g, .trend_short, 0, 400);
    try testing.expect(free.ret > 0);
    try testing.expect(paid.final > free.final);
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
    const short = try run(a, &cfg, &down, .drift, 0, 60);
    // 5,000 short at 97, closed at 94.
    try testing.expectApproxEqAbs(@as(f64, 10_000 + 5000.0 / 97.0 * 3.0), short.final, 0.001);
    try testing.expectEqual(@as(u32, 2), short.trades);
    const long_only = try run(a, &cfg, &down, .drift_long, 0, 60);
    try testing.expectEqual(@as(u32, 0), long_only.trades);

    const up = try sim.grid(a, &cfg, &.{try made(a, 60, gapUp)});
    const long = try run(a, &cfg, &up, .drift, 0, 60);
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
    const r = try run(a, &cfg, &g, .pair, 0, 300);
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
    const capped = try run(a, &cfg, &g, .trend, 0, 400);
    cfg.max_leverage = 2;
    const full = try run(a, &cfg, &g, .trend, 0, 400);
    try testing.expect(full.ret > capped.ret * 1.5);
}

test "a_lost_account_ends_the_run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try markets(a, &.{2});
    cfg.max_leverage = 2;
    const g = try sim.grid(a, &cfg, &.{try made(a, 600, slide)});
    const r = try run(a, &cfg, &g, .hold, 0, 600);
    try testing.expectEqual(@as(f64, -1), r.ret);
    try testing.expectEqual(@as(f64, 1), r.max_fall);
}

test "the_perp_report_has_a_row_for_each_rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try markets(a, &.{ 0.5, 0.5 });
    const g = try sim.grid(a, &cfg, &.{ try made(a, 400, climb), try made(a, 400, slide) });
    const text = try report(a, &cfg, &g);
    for ([_][]const u8{ "Whole history: 2026-06-01 to 2026-06-17 (400 hours)", "Second half", "\nhold long ", "\ntrend long/short", "\ntrend short only", "\ndrift long only", "\nstrong/weak pair", "funding (0.0% a year" }) |want| {
        try testing.expect(std.mem.indexOf(u8, text, want) != null);
    }
}
