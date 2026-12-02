//! The basket file: targets, costs and each strategy's numbers.
const std = @import("std");
const ini = @import("ini.zig");

pub const Candle = struct { ts: i64, o: f64, h: f64, l: f64, c: f64, v: f64 };

/// One funding payment of a perp market: the share of a position's size a
/// long paid (a short received) at `ts`.
pub const Fund = struct { ts: i64, rate: f64 };

pub const Venue = enum { pacifica, binance };

pub const Token = struct {
    name: []const u8,
    /// Share of the basket, 0 to 1. What the tokens leave is USDC.
    weight: f64 = 0,
    /// The pool whose candles are read.
    pool: []const u8 = "",
    /// The pool's size in USD, for the price a trade moves; 0: not counted.
    liquidity: f64 = 0,
    /// Whether the off-hours drift rule trades it.
    drift: bool = true,
    /// In a perp file: the market's symbol at the venue, as in NVDA.
    symbol: []const u8 = "",
    /// The most the venue lends on this market. The margin that must stay
    /// behind a position is half of 1/max_leverage of its size.
    max_leverage: f64 = 10,

    pub fn maintenance(t: *const Token) f64 {
        return 0.5 / t.max_leverage;
    }
};

pub const Config = struct {
    start: f64 = 10_000,
    band: f64 = 0.05,
    /// Paid on every swap, in hundredths of a percent of its size.
    fee_bps: f64 = 25,
    vol_scale: bool = true,
    vol_days: u32 = 30,
    network: []const u8 = "solana",
    /// How many pages of 1,000 candles `fetch` asks for.
    pages: u32 = 8,

    drift_on: bool = true,
    drift_threshold: f64 = 0.01,
    /// Share of the basket bought on a rise.
    drift_add: f64 = 0.10,
    /// Share of the holding moved to USDC on a fall.
    drift_cut: f64 = 0.5,
    /// Only the weekend's move is traded (on Monday morning).
    drift_monday_only: bool = false,

    trend_on: bool = true,
    trend_days: u32 = 20,

    stop_on: bool = true,
    stop_trail: f64 = 0.12,
    stop_confirm_hours: u32 = 2,
    stop_cooldown_hours: u32 = 72,

    /// A perp file: positions can be short, and holding one pays funding.
    perp: bool = false,
    /// What a long pays a year, as a share of its size; a short receives it.
    funding_apr: f64 = 0.11,
    /// The most all positions together may be, as a multiple of the account.
    max_leverage: f64 = 2,
    /// A position this close to its target (as a share of the account) is left.
    deadband: f64 = 0.03,
    /// Markets that trade at weekends too (crypto): rules decide on every day.
    weekends: bool = false,
    /// Added to the fee on every trade: half the spread and the book's depth.
    slippage_bps: f64 = 0,
    /// Where `fetch` reads candles and funding.
    venue: Venue = .pacifica,
    /// The least a liquidation takes, as a share of the positions closed.
    liquidation_fee: f64 = 0.0075,

    /// Walk-forward: the trend rule's days are picked again every
    /// `walk_every_days` from the `walk_lookback_days` before.
    walk_on: bool = true,
    walk_lookback_days: u32 = 180,
    walk_every_days: u32 = 30,

    pair_on: bool = true,
    pair_days: u32 = 20,
    /// Each side's size, as a share of the account.
    pair_size: f64 = 0.5,

    tokens: []Token = &.{},
};

pub const Problem = struct { line: usize = 0, why: []const u8 = "" };

fn yes(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "yes")) return true;
    if (std.mem.eql(u8, v, "no")) return false;
    return null;
}

fn share(v: []const u8) ?f64 {
    const x = std.fmt.parseFloat(f64, v) catch return null;
    return if (x >= 0 and x <= 1) x else null;
}

fn amount(v: []const u8) ?f64 {
    const x = std.fmt.parseFloat(f64, v) catch return null;
    return if (x >= 0 and std.math.isFinite(x)) x else null;
}

fn count(v: []const u8) ?u32 {
    const x = std.fmt.parseInt(u32, v, 10) catch return null;
    return if (x >= 1 and x <= 10_000) x else null;
}

/// Reads the file's text. On a line it can't take, `problem` says which
/// and why. Everything points into `text` or is allocated in `a`.
pub fn parse(a: std.mem.Allocator, text: []const u8, problem: *Problem) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, text, &bad) catch |e| {
        if (e == error.OutOfMemory) return e;
        problem.* = .{ .line = bad, .why = "not a [section] or a key = value line" };
        return error.BadConfig;
    };
    var cfg: Config = .{};
    var tokens: std.ArrayList(Token) = .empty;
    for (entries) |e| {
        const k = e.key;
        const v = e.value;
        const eq = std.mem.eql;
        var ok = false;
        if (eq(u8, e.section, "basket")) {
            if (eq(u8, k, "start")) {
                if (amount(v)) |x| if (x > 0) {
                    cfg.start = x;
                    ok = true;
                };
            } else if (eq(u8, k, "band")) {
                if (share(v)) |x| {
                    cfg.band = x;
                    ok = true;
                }
            } else if (eq(u8, k, "fee_bps")) {
                if (amount(v)) |x| if (x <= 1000) {
                    cfg.fee_bps = x;
                    ok = true;
                };
            } else if (eq(u8, k, "vol_scale")) {
                if (yes(v)) |x| {
                    cfg.vol_scale = x;
                    ok = true;
                }
            } else if (eq(u8, k, "vol_days")) {
                if (count(v)) |x| {
                    cfg.vol_days = x;
                    ok = true;
                }
            } else if (eq(u8, k, "network")) {
                if (v.len > 0 and std.mem.indexOfAny(u8, v, "/?# ") == null) {
                    cfg.network = v;
                    ok = true;
                }
            } else if (eq(u8, k, "pages")) {
                if (count(v)) |x| if (x <= 100) {
                    cfg.pages = x;
                    ok = true;
                };
            }
        } else if (eq(u8, e.section, "perp")) {
            if (!cfg.perp) {
                cfg.perp = true;
                cfg.fee_bps = 4;
                cfg.slippage_bps = 2;
            }
            if (eq(u8, k, "start")) {
                if (amount(v)) |x| if (x > 0) {
                    cfg.start = x;
                    ok = true;
                };
            } else if (eq(u8, k, "fee_bps")) {
                if (amount(v)) |x| if (x <= 1000) {
                    cfg.fee_bps = x;
                    ok = true;
                };
            } else if (eq(u8, k, "funding_apr")) {
                const x = std.fmt.parseFloat(f64, v) catch 9;
                if (x >= -1 and x <= 1) {
                    cfg.funding_apr = x;
                    ok = true;
                }
            } else if (eq(u8, k, "max_leverage")) {
                if (amount(v)) |x| if (x > 0 and x <= 5) {
                    cfg.max_leverage = x;
                    ok = true;
                };
            } else if (eq(u8, k, "deadband")) {
                if (share(v)) |x| {
                    cfg.deadband = x;
                    ok = true;
                }
            } else if (eq(u8, k, "slippage_bps")) {
                if (amount(v)) |x| if (x <= 1000) {
                    cfg.slippage_bps = x;
                    ok = true;
                };
            } else if (eq(u8, k, "liquidation_fee")) {
                if (share(v)) |x| {
                    cfg.liquidation_fee = x;
                    ok = true;
                }
            } else if (eq(u8, k, "venue")) {
                if (std.meta.stringToEnum(Venue, v)) |x| {
                    cfg.venue = x;
                    ok = true;
                }
            } else if (eq(u8, k, "weekends")) {
                if (yes(v)) |x| {
                    cfg.weekends = x;
                    ok = true;
                }
            } else if (eq(u8, k, "pages")) {
                if (count(v)) |x| if (x <= 100) {
                    cfg.pages = x;
                    ok = true;
                };
            }
        } else if (eq(u8, e.section, "walk")) {
            if (eq(u8, k, "on")) {
                if (yes(v)) |x| {
                    cfg.walk_on = x;
                    ok = true;
                }
            } else if (eq(u8, k, "lookback_days")) {
                if (count(v)) |x| {
                    cfg.walk_lookback_days = x;
                    ok = true;
                }
            } else if (eq(u8, k, "every_days")) {
                if (count(v)) |x| {
                    cfg.walk_every_days = x;
                    ok = true;
                }
            }
        } else if (eq(u8, e.section, "pair")) {
            if (eq(u8, k, "on")) {
                if (yes(v)) |x| {
                    cfg.pair_on = x;
                    ok = true;
                }
            } else if (eq(u8, k, "days")) {
                if (count(v)) |x| {
                    cfg.pair_days = x;
                    ok = true;
                }
            } else if (eq(u8, k, "size")) {
                if (share(v)) |x| {
                    cfg.pair_size = x;
                    ok = true;
                }
            }
        } else if (eq(u8, e.section, "drift")) {
            if (eq(u8, k, "on")) {
                if (yes(v)) |x| {
                    cfg.drift_on = x;
                    ok = true;
                }
            } else if (eq(u8, k, "threshold")) {
                if (share(v)) |x| {
                    cfg.drift_threshold = x;
                    ok = true;
                }
            } else if (eq(u8, k, "add")) {
                if (share(v)) |x| {
                    cfg.drift_add = x;
                    ok = true;
                }
            } else if (eq(u8, k, "cut")) {
                if (share(v)) |x| {
                    cfg.drift_cut = x;
                    ok = true;
                }
            } else if (eq(u8, k, "monday_only")) {
                if (yes(v)) |x| {
                    cfg.drift_monday_only = x;
                    ok = true;
                }
            }
        } else if (eq(u8, e.section, "trend")) {
            if (eq(u8, k, "on")) {
                if (yes(v)) |x| {
                    cfg.trend_on = x;
                    ok = true;
                }
            } else if (eq(u8, k, "days")) {
                if (count(v)) |x| {
                    cfg.trend_days = x;
                    ok = true;
                }
            }
        } else if (eq(u8, e.section, "stop")) {
            if (eq(u8, k, "on")) {
                if (yes(v)) |x| {
                    cfg.stop_on = x;
                    ok = true;
                }
            } else if (eq(u8, k, "trail")) {
                if (share(v)) |x| if (x > 0) {
                    cfg.stop_trail = x;
                    ok = true;
                };
            } else if (eq(u8, k, "confirm_hours")) {
                if (count(v)) |x| {
                    cfg.stop_confirm_hours = x;
                    ok = true;
                }
            } else if (eq(u8, k, "cooldown_hours")) {
                if (count(v)) |x| {
                    cfg.stop_cooldown_hours = x;
                    ok = true;
                }
            }
        } else if (eq(u8, e.section, "token") or eq(u8, e.section, "market")) {
            if (!nameOk(e.name)) {
                problem.* = .{ .line = e.line, .why = "a name is 1 to 16 letters and digits, as in [token NVDAx] or [market NVDA]" };
                return error.BadConfig;
            }
            if (tokens.items.len == 0 or !eq(u8, tokens.items[tokens.items.len - 1].name, e.name)) {
                for (tokens.items) |t| if (eq(u8, t.name, e.name)) {
                    problem.* = .{ .line = e.line, .why = "this token has a section already" };
                    return error.BadConfig;
                };
                try tokens.append(a, .{ .name = e.name });
            }
            const t = &tokens.items[tokens.items.len - 1];
            if (eq(u8, k, "weight")) {
                if (share(v)) |x| {
                    t.weight = x;
                    ok = true;
                }
            } else if (eq(u8, k, "pool")) {
                if (poolOk(v)) {
                    t.pool = v;
                    ok = true;
                }
            } else if (eq(u8, k, "max_leverage")) {
                if (amount(v)) |x| if (x >= 1 and x <= 200) {
                    t.max_leverage = x;
                    ok = true;
                };
            } else if (eq(u8, k, "symbol")) {
                if (nameOk(v)) {
                    t.symbol = v;
                    ok = true;
                }
            } else if (eq(u8, k, "liquidity")) {
                if (amount(v)) |x| {
                    t.liquidity = x;
                    ok = true;
                }
            } else if (eq(u8, k, "drift")) {
                if (yes(v)) |x| {
                    t.drift = x;
                    ok = true;
                }
            }
        }
        if (!ok) {
            problem.* = .{ .line = e.line, .why = "a key or a value this file doesn't take" };
            return error.BadConfig;
        }
    }
    cfg.tokens = tokens.items;
    if (cfg.tokens.len == 0) {
        problem.* = .{ .why = "no [token NAME] or [market NAME] section" };
        return error.BadConfig;
    }
    var sum: f64 = 0;
    for (cfg.tokens) |t| sum += t.weight;
    if (sum > 1.000001) {
        problem.* = .{ .why = "the tokens' weights add up to more than 1" };
        return error.BadConfig;
    }
    return cfg;
}

fn nameOk(s: []const u8) bool {
    if (s.len == 0 or s.len > 16) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

/// A pool's address goes into a request's path: base58 letters only.
fn poolOk(s: []const u8) bool {
    if (s.len < 20 or s.len > 64) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

const testing = std.testing;

test "a_basket_file_is_read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p: Problem = .{};
    const cfg = try parse(arena.allocator(),
        \\[basket]
        \\start = 5000
        \\band = 0.04
        \\[drift]
        \\threshold = 0.02
        \\[token NVDAx]
        \\weight = 0.5
        \\pool = 7qbRF6YsyGuLUVs6Y1q64bdVrfe4ZcUUz1JRdoVNUJnm
        \\liquidity = 2500000
        \\[token SPYx]
        \\weight = 0.3
        \\drift = no
    , &p);
    try testing.expectEqual(@as(f64, 5000), cfg.start);
    try testing.expectEqual(@as(f64, 0.02), cfg.drift_threshold);
    try testing.expectEqual(@as(usize, 2), cfg.tokens.len);
    try testing.expectEqualStrings("SPYx", cfg.tokens[1].name);
    try testing.expect(!cfg.tokens[1].drift);
    try testing.expectEqual(@as(f64, 2_500_000), cfg.tokens[0].liquidity);
}

test "a_perp_file_is_read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p: Problem = .{};
    const cfg = try parse(arena.allocator(),
        \\[perp]
        \\funding_apr = 0.08
        \\weekends = yes
        \\[pair]
        \\days = 10
        \\[market BTC]
        \\weight = 0.5
        \\symbol = BTC
    , &p);
    try testing.expect(cfg.perp and cfg.weekends);
    try testing.expectEqual(@as(f64, 4), cfg.fee_bps);
    try testing.expectEqual(@as(f64, 2), cfg.slippage_bps);
    try testing.expectEqual(@as(f64, 0.05), cfg.tokens[0].maintenance());
    try testing.expectEqual(@as(f64, 0.08), cfg.funding_apr);
    try testing.expectEqual(@as(u32, 10), cfg.pair_days);
    try testing.expectEqualStrings("BTC", cfg.tokens[0].symbol);
    p = .{};
    try testing.expectError(error.BadConfig, parse(arena.allocator(), "[perp]\nmax_leverage = 50\n[market A]\nweight = 1\n", &p));
    try testing.expectEqual(@as(usize, 2), p.line);
}

test "a_bad_line_is_named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p: Problem = .{};
    try testing.expectError(error.BadConfig, parse(arena.allocator(), "[basket]\nband = 2\n[token A]\nweight = 1\n", &p));
    try testing.expectEqual(@as(usize, 2), p.line);
    p = .{};
    try testing.expectError(error.BadConfig, parse(arena.allocator(), "[token A]\nweight = 0.7\n[token B]\nweight = 0.7\n", &p));
    try testing.expect(std.mem.indexOf(u8, p.why, "more than 1") != null);
    p = .{};
    try testing.expectError(error.BadConfig, parse(arena.allocator(), "[token A]\npool = ../../x?y\n", &p));
    try testing.expectEqual(@as(usize, 2), p.line);
}
