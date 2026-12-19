//! The allocator: from the owner's rules, Kamino's products, what the
//! wallet holds and the record, the moves of one run. Pure and
//! deterministic: it reads numbers only, and the same input gives the same
//! plan whatever order the products and holdings come in.
//!
//! The rules, as the design states them:
//!   - a token only ever moves between the wallet and products for the same
//!     token: there is no move between tokens;
//!   - products are those of the allowed tokens, in the allowed markets (in
//!     lower_risk the main market only) and, with vaults = yes, Earn vaults;
//!     `never` refuses a product whatever else is said, `only` keeps to the
//!     products it names (and lets those in whatever their market or kind:
//!     it does not lift the safety limits);
//!   - a product may take money when it is big enough, its utilization is
//!     below the enter threshold, its buffer is big enough and its APY is not
//!     below zero; a held product is left when it breaks the leave threshold,
//!     its size or buffer limit, its APY is below zero, Kamino no longer lists
//!     it, or Kamino refused its oracle three runs in a row;
//!   - products are ranked by the APY of the goal's window (the current APY
//!     where the window's is missing, which is said); a vault's APY is taken
//!     net of its fees;
//!   - each token fills its best products, at most max_share of the token in
//!     each; what doesn't fit stays in the wallet;
//!   - a move for yield is made only when its extra interest over
//!     horizon_days exceeds its cost by min_gain_usd and by min_gain_share of
//!     the interest expected; leaving an unsafe product is always planned;
//!   - at most moves_per_day transactions a day (unsafe exits first), at most
//!     max_move_usd a move, and keep_sol of SOL always left in the wallet.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Goal = enum { lower_risk, higher_yield };
pub const Window = enum {
    d7,
    d30,

    pub fn words(w: Window) []const u8 {
        return switch (w) {
            .d7 => "7-day",
            .d30 => "30-day",
        };
    }
};
pub const Kind = enum { reserve, vault };

/// The mint of wrapped SOL, the token keep_sol is about.
pub const sol_mint = "So11111111111111111111111111111111111111112";

pub const Rules = struct {
    goal: Goal = .lower_risk,
    main_market: []const u8 = "7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF",
    /// More markets allowed (higher_yield only).
    markets: []const []const u8 = &.{},
    vaults: bool = false,
    /// The mints the wallet may put to work, in the file's order.
    tokens: []const []const u8 = &.{},
    only: []const []const u8 = &.{},
    never: []const []const u8 = &.{},
    max_share: f64 = 0.5,
    min_tvl_usd: f64 = 50_000_000,
    enter_utilization: f64 = 0.80,
    leave_utilization: f64 = 0.90,
    min_buffer: f64 = 0.05,
    apy_window: Window = .d30,
    horizon_days: u32 = 7,
    min_gain_usd: f64 = 1.00,
    min_gain_share: f64 = 0.10,
    moves_per_day: u32 = 4,
    /// 0: no limit.
    max_move_usd: f64 = 0,
    keep_sol_lamports: u64 = 50_000_000,

    /// The design's starting values for a goal.
    pub fn defaults(g: Goal) Rules {
        return switch (g) {
            .lower_risk => .{ .goal = g },
            .higher_yield => .{
                .goal = g,
                .vaults = true,
                .max_share = 1.0,
                .min_tvl_usd = 5_000_000,
                .enter_utilization = 0.92,
                .leave_utilization = 0.97,
                .min_buffer = 0.02,
                .apy_window = .d7,
            },
        };
    }
};

/// A Kamino product for one token: a reserve's supply, or an Earn vault.
pub const Product = struct {
    kind: Kind,
    address: []const u8,
    /// The reserve's lending market ("" for a vault).
    market: []const u8 = "",
    mint: []const u8,
    name: []const u8 = "",
    /// The current APY, as a fraction (0.05 is 5%).
    apy: f64,
    apy_7d: ?f64 = null,
    apy_30d: ?f64 = null,
    /// A reserve's total supply, a vault's total value, in USD.
    size_usd: f64,
    /// A reserve's borrowed share of its supply.
    utilization: f64 = 0,
    /// A vault's share available for instant withdrawal.
    buffer: f64 = 1,
    perf_fee_bps: u32 = 0,
    mgmt_fee_bps: u32 = 0,
    /// A fee on leaving, in basis points of the amount (vaults).
    withdraw_fee_bps: u32 = 0,
    /// What a vault still takes before its deposit cap, in base units; null: no cap.
    deposit_room: ?u64 = null,
};

/// What the wallet holds in a product, in the token's base units.
pub const Holding = struct {
    kind: Kind,
    address: []const u8,
    market: []const u8 = "",
    mint: []const u8,
    amount: u64,
};

/// A token's facts for this run.
pub const Token = struct {
    mint: []const u8,
    symbol: []const u8 = "",
    decimals: u8,
    /// USD per whole token; null: not known.
    price_usd: ?f64,
    /// In the wallet, not in any product, in base units (for SOL: lamports).
    free: u64,
};

/// Runs in a row in which Kamino refused a product's oracle.
pub const Streak = struct { product: []const u8, runs: u32 };

pub const Input = struct {
    rules: Rules,
    tokens: []const Token,
    products: []const Product,
    holdings: []const Holding,
    /// Transactions already sent today (UTC), from the record.
    moves_today: u32 = 0,
    oracle_streaks: []const Streak = &.{},
    /// What one transaction costs in lamports (base fee and priority fee).
    fee_lamports: u64 = 5_000,
    sol_price_usd: f64,
    now_s: i64,
};

pub const Action = enum { withdraw, deposit };

pub const Why = enum {
    /// The product broke a safety limit.
    unsafe,
    /// The file no longer allows the product.
    rule,
    /// SOL for fees.
    keep_sol,
    /// More than max_share in one product.
    over_share,
    /// Money in the wallet put to work.
    idle,
    /// From one product to a better one.
    better_yield,
};

pub const Move = struct {
    action: Action,
    why: Why,
    kind: Kind,
    product: []const u8,
    market: []const u8,
    mint: []const u8,
    /// In the token's base units.
    amount: u64,
    /// Everything held in the product (withdraw only).
    all: bool = false,
    value_usd: f64,
    apy_from: ?f64 = null,
    apy_to: ?f64 = null,
    /// The interest gained over the horizon, and what the move costs.
    gain_usd: ?f64 = null,
    cost_usd: f64 = 0,
    reason: []const u8,
};

pub const Status = enum {
    /// May take money.
    eligible,
    /// Held; may keep what it has but takes no more.
    hold,
    /// Breaks a safety limit.
    unsafe,
    /// Not allowed by the file, or not understood.
    out,
};

pub const Ranked = struct {
    kind: Kind,
    product: []const u8,
    market: []const u8,
    mint: []const u8,
    /// The APY the ranking used, and which one it is.
    apy: f64,
    basis: []const u8,
    status: Status,
    reason: []const u8,
    held: u64,
    target: u64,
};

pub const Plan = struct {
    now_s: i64,
    goal: Goal,
    /// In the order they are to be made.
    moves: []Move,
    /// Products that may take money, best first per token.
    ranked: []Ranked,
    /// The others, with why.
    left_out: []Ranked,
    /// Moves the day's limit left for a later run.
    deferred: []Move,
    notes: []const []const u8,
};

pub const Error = error{ BadInput, OutOfMemory };

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn listed(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (eql(x, v)) return true;
    return false;
}

fn pow10(d: u8) f64 {
    return std.math.pow(f64, 10, @floatFromInt(d));
}

fn usdOf(base: u64, decimals: u8, price: f64) f64 {
    return @as(f64, @floatFromInt(base)) / pow10(decimals) * price;
}

fn baseOf(usd: f64, price: f64, decimals: u8) u64 {
    const x = usd / price * pow10(decimals);
    if (!(x > 0)) return 0;
    if (x >= 1.8e19) return std.math.maxInt(u64);
    return @intFromFloat(@floor(x));
}

/// `base` units written as a decimal of the token: 1234500 with 6 decimals
/// is "1.2345".
/// Done on the digits, so any number of decimals a mint may say (up to
/// 255) is written.
pub fn amountText(a: Allocator, base: u64, decimals: u8) ![]u8 {
    var db: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&db, "{d}", .{base}) catch unreachable;
    const d: usize = decimals;
    if (d == 0) return a.dupe(u8, digits);
    const whole = if (digits.len > d) digits[0 .. digits.len - d] else "0";
    // the fraction: the last `d` digits, zeros in front where there are fewer
    var fb: [255]u8 = undefined;
    const tail = digits[digits.len - @min(d, digits.len) ..];
    @memset(fb[0 .. d - tail.len], '0');
    @memcpy(fb[d - tail.len .. d], tail);
    const frac = std.mem.trimEnd(u8, fb[0..d], "0");
    if (frac.len == 0) return a.dupe(u8, whole);
    return std.fmt.allocPrint(a, "{s}.{s}", .{ whole, frac });
}

fn pct(f: f64) f64 {
    return f * 100;
}

/// What the run knows of one product of a token, or of a holding Kamino
/// no longer lists.
const Cand = struct {
    kind: Kind,
    address: []const u8,
    market: []const u8,
    mint: []const u8,
    product: ?*const Product,
    apy: f64 = 0,
    basis: []const u8 = "",
    status: Status = .out,
    reason: []const u8 = "",
    held: u64 = 0,
    target: u64 = 0,
    /// Why it must be left (unsafe or rule); null: it may stay.
    exit: ?Why = null,
    /// What is left in it after this run's exit (a move cut by max_move_usd).
    exit_done: bool = false,
};

const Tok = struct {
    t: Token,
    name: []const u8,
    price: f64,
    cands: []Cand,
    /// Money in the wallet this run may put to work (negative: SOL below keep_sol).
    pool: i128,
    total: u64,
    cap: u64,
    max_move: u64,
    /// Said once per token: why money stays in the wallet.
    idle_note: bool = false,
};

const State = struct {
    a: Allocator,
    in: Input,
    r: Rules,
    tx_usd: f64,
    budget: u32,
    moves: std.ArrayList(Move) = .empty,
    deferred: std.ArrayList(Move) = .empty,
    notes: std.ArrayList([]const u8) = .empty,

    fn take(s: *State, ms: []const Move) !void {
        if (ms.len <= s.budget) {
            s.budget -= @intCast(ms.len);
            try s.moves.appendSlice(s.a, ms);
        } else {
            try s.deferred.appendSlice(s.a, ms);
        }
    }

    fn note(s: *State, comptime fmt: []const u8, args: anytype) !void {
        try s.notes.append(s.a, try std.fmt.allocPrint(s.a, fmt, args));
    }

    /// A move for yield is worth making when what it gains beyond its cost
    /// is at least min_gain_usd and at least min_gain_share of the interest
    /// expected, and above zero.
    fn worth(s: *const State, gain: f64, cost: f64, expected: f64) bool {
        const net = gain - cost;
        return net > 0 and net >= s.r.min_gain_usd and net >= s.r.min_gain_share * expected;
    }

    fn horizon(s: *const State) f64 {
        return @as(f64, @floatFromInt(s.r.horizon_days)) / 365.0;
    }
};

fn finite(xs: []const f64) bool {
    for (xs) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

/// The APY a product is ranked by, and which one it is.
fn rankApy(a: Allocator, r: Rules, p: *const Product) !struct { apy: f64, basis: []const u8 } {
    const window = switch (r.apy_window) {
        .d7 => p.apy_7d,
        .d30 => p.apy_30d,
    };
    var apy = p.apy;
    var basis: []const u8 = try std.fmt.allocPrint(a, "current (no {s} APY)", .{r.apy_window.words()});
    if (window) |w| if (std.math.isFinite(w)) {
        apy = w;
        basis = r.apy_window.words();
    };
    if (p.kind == .vault and (p.perf_fee_bps > 0 or p.mgmt_fee_bps > 0)) {
        apy = apy * (1 - @as(f64, @floatFromInt(p.perf_fee_bps)) / 10_000) - @as(f64, @floatFromInt(p.mgmt_fee_bps)) / 10_000;
        basis = try std.fmt.allocPrint(a, "{s}, net of fees", .{basis});
    }
    return .{ .apy = apy, .basis = basis };
}

/// Why a product breaks a safety limit, or null.
fn unsafeWhy(a: Allocator, r: Rules, p: *const Product, streak: u32) !?[]const u8 {
    if (streak >= 3) return try std.fmt.allocPrint(a, "Kamino refused its oracle {d} runs in a row", .{streak});
    if (p.apy < 0) return try std.fmt.allocPrint(a, "its APY is below zero ({d:.2}%)", .{pct(p.apy)});
    if (p.size_usd < r.min_tvl_usd) return try std.fmt.allocPrint(a, "its size ${d:.0} is below min_tvl_usd ${d:.0}", .{ p.size_usd, r.min_tvl_usd });
    switch (p.kind) {
        .reserve => if (p.utilization > r.leave_utilization)
            return try std.fmt.allocPrint(a, "utilization {d:.1}% is above leave_utilization {d:.1}%", .{ pct(p.utilization), pct(r.leave_utilization) }),
        .vault => if (p.buffer < r.min_buffer)
            return try std.fmt.allocPrint(a, "its buffer {d:.1}% is below min_buffer {d:.1}%", .{ pct(p.buffer), pct(r.min_buffer) }),
    }
    return null;
}

/// Why a safe product may not take money, or null.
fn noEntryWhy(a: Allocator, r: Rules, p: *const Product, apy: f64, basis: []const u8) !?[]const u8 {
    if (apy < 0) return try std.fmt.allocPrint(a, "its {s} APY is below zero ({d:.2}%)", .{ basis, pct(apy) });
    if (p.kind == .reserve and p.utilization >= r.enter_utilization)
        return try std.fmt.allocPrint(a, "utilization {d:.1}% is not below enter_utilization {d:.1}%", .{ pct(p.utilization), pct(r.enter_utilization) });
    return null;
}

/// Why the file doesn't allow a product, or null.
fn ruleWhy(r: Rules, p: *const Product) ?[]const u8 {
    if (listed(r.never, p.address)) return "it is in never";
    if (r.only.len > 0) return if (listed(r.only, p.address)) null else "only names other products";
    switch (p.kind) {
        .reserve => {
            if (eql(p.market, r.main_market)) return null;
            if (r.goal == .lower_risk) return "lower_risk keeps to the main market";
            if (!listed(r.markets, p.market)) return "its market is not in markets";
        },
        .vault => if (!r.vaults) return "vaults = no",
    }
    return null;
}

fn streakOf(in: Input, address: []const u8) u32 {
    var n: u32 = 0;
    for (in.oracle_streaks) |s| if (eql(s.product, address)) {
        n = @max(n, s.runs);
    };
    return n;
}

fn byAddress(_: void, x: Cand, y: Cand) bool {
    return std.mem.lessThan(u8, x.address, y.address);
}

/// Best first; the same APY: by address, so the order never depends on input order.
fn byRank(_: void, x: *Cand, y: *Cand) bool {
    if (x.apy != y.apy) return x.apy > y.apy;
    return std.mem.lessThan(u8, x.address, y.address);
}

fn byWorst(_: void, x: *Cand, y: *Cand) bool {
    if (x.apy != y.apy) return x.apy < y.apy;
    return std.mem.lessThan(u8, x.address, y.address);
}

fn setup(s: *State, mint: []const u8) !?Tok {
    const a = s.a;
    const in = s.in;
    const r = s.r;
    const tk = for (in.tokens) |tk| {
        if (eql(tk.mint, mint)) break tk;
    } else {
        try s.note("{s}: no balance or price was given for it; nothing is planned for it", .{mint});
        return null;
    };
    const name = if (tk.symbol.len > 0) tk.symbol else mint;
    const price = tk.price_usd orelse 0;
    if (!(std.math.isFinite(price) and price > 0) or tk.decimals > 19) {
        try s.note("{s}: its price or decimals are not known; nothing is planned for it", .{name});
        return null;
    }

    var cands: std.ArrayList(Cand) = .empty;
    for (in.products) |*p| {
        if (!eql(p.mint, mint)) continue;
        for (cands.items) |c| if (eql(c.address, p.address)) return error.BadInput;
        var c: Cand = .{ .kind = p.kind, .address = p.address, .market = p.market, .mint = p.mint, .product = p };
        if (!finite(&.{ p.apy, p.apy_7d orelse 0, p.apy_30d orelse 0, p.size_usd, p.utilization, p.buffer })) {
            c.status = .unsafe;
            c.reason = "Kamino's numbers for it are not understood";
            c.basis = "none";
        } else {
            const ra = try rankApy(a, r, p);
            c.apy = ra.apy;
            c.basis = ra.basis;
            if (ruleWhy(r, p)) |why| {
                c.status = .out;
                c.reason = why;
            } else if (try unsafeWhy(a, r, p, streakOf(in, p.address))) |why| {
                c.status = .unsafe;
                c.reason = why;
            } else if (try noEntryWhy(a, r, p, ra.apy, ra.basis)) |why| {
                c.status = .out;
                c.reason = why;
            } else {
                c.status = .eligible;
            }
        }
        try cands.append(a, c);
    }
    // what is held: in a listed product, or in one Kamino no longer lists
    for (in.holdings) |h| {
        if (!eql(h.mint, mint) or h.amount == 0) continue;
        const c = for (cands.items) |*c| {
            if (eql(c.address, h.address)) break c;
        } else blk: {
            try cands.append(a, .{ .kind = h.kind, .address = h.address, .market = h.market, .mint = h.mint, .product = null, .status = .unsafe, .reason = "Kamino's API no longer lists it", .basis = "none" });
            break :blk &cands.items[cands.items.len - 1];
        };
        if (c.held > 0 or c.kind != h.kind) return error.BadInput;
        c.held = h.amount;
        switch (c.status) {
            .eligible => {},
            .unsafe => c.exit = .unsafe,
            .out => {
                if (ruleWhy(r, c.product.?) != null) {
                    c.exit = .rule;
                } else {
                    // safe, but not to take more: it keeps what it has
                    c.status = .hold;
                    c.reason = try std.fmt.allocPrint(a, "held; takes no more money: {s}", .{c.reason});
                }
            },
            .hold => unreachable,
        }
    }
    std.mem.sort(Cand, cands.items, {}, byAddress);

    var held: u64 = 0;
    for (cands.items) |c| held +|= c.held;
    const keep: u64 = if (eql(mint, sol_mint)) r.keep_sol_lamports else 0;
    const total = (tk.free +| held) -| keep;
    const cap: u64 = if (r.max_share >= 1) total else baseOf(usdOf(total, tk.decimals, price) * r.max_share, price, tk.decimals);
    return .{
        .t = tk,
        .name = name,
        .price = price,
        .cands = cands.items,
        .pool = @as(i128, tk.free) - @as(i128, keep),
        .total = total,
        .cap = @min(cap, total),
        .max_move = if (r.max_move_usd > 0) baseOf(r.max_move_usd, price, tk.decimals) else std.math.maxInt(u64),
    };
}

fn withdraw(s: *State, tk: *Tok, c: *Cand, amount: u64, why: Why, reason: []const u8) Move {
    _ = s;
    return .{
        .action = .withdraw,
        .why = why,
        .kind = c.kind,
        .product = c.address,
        .market = c.market,
        .mint = c.mint,
        .amount = amount,
        .all = amount == c.held,
        .value_usd = usdOf(amount, tk.t.decimals, tk.price),
        .apy_from = if (c.product != null) c.apy else null,
        .reason = reason,
    };
}

fn deposit(tk: *Tok, c: *Cand, amount: u64, why: Why, reason: []const u8) Move {
    return .{
        .action = .deposit,
        .why = why,
        .kind = c.kind,
        .product = c.address,
        .market = c.market,
        .mint = c.mint,
        .amount = amount,
        .value_usd = usdOf(amount, tk.t.decimals, tk.price),
        .apy_to = c.apy,
        .reason = reason,
    };
}

const Exit = struct { tk: *Tok, c: *Cand, usd: f64 };

fn exitOrder(_: void, x: Exit, y: Exit) bool {
    if (x.c.exit.? != y.c.exit.?) return x.c.exit.? == .unsafe;
    if (x.usd != y.usd) return x.usd > y.usd;
    if (!eql(x.c.address, y.c.address)) return std.mem.lessThan(u8, x.c.address, y.c.address);
    return std.mem.lessThan(u8, x.c.mint, y.c.mint);
}

/// The plan of one run. Everything is allocated in `a` (an arena).
pub fn plan(a: Allocator, in: Input) Error!Plan {
    if (!(std.math.isFinite(in.sol_price_usd) and in.sol_price_usd > 0)) return error.BadInput;
    const r = in.rules;
    if (!finite(&.{ r.max_share, r.min_tvl_usd, r.enter_utilization, r.leave_utilization, r.min_buffer, r.min_gain_usd, r.min_gain_share, r.max_move_usd })) return error.BadInput;
    var s: State = .{
        .a = a,
        .in = in,
        .r = r,
        .tx_usd = @as(f64, @floatFromInt(in.fee_lamports)) / 1e9 * in.sol_price_usd,
        .budget = r.moves_per_day -| in.moves_today,
    };
    for (r.tokens, 0..) |m, i| for (r.tokens[0..i]) |x| if (eql(x, m)) return error.BadInput;

    var toks: std.ArrayList(Tok) = .empty;
    for (r.tokens) |m| if (try setup(&s, m)) |tk| try toks.append(a, tk);

    // what is held in tokens the file doesn't name is left as it is, and said
    for (in.holdings) |h| if (h.amount > 0 and !listed(r.tokens, h.mint))
        try s.note("{s} holds {d} base units of {s}, which is not in tokens: left as it is", .{ h.address, h.amount, h.mint });

    // 1. leaving what is unsafe, then what the file no longer allows: the
    //    biggest first, whatever its token
    var exits: std.ArrayList(Exit) = .empty;
    for (toks.items) |*tk| for (tk.cands) |*c| if (c.exit != null)
        try exits.append(a, .{ .tk = tk, .c = c, .usd = usdOf(c.held, tk.t.decimals, tk.price) });
    std.mem.sort(Exit, exits.items, {}, exitOrder);
    for (exits.items) |e| {
        const amount = @min(e.c.held, e.tk.max_move);
        if (amount == 0) continue;
        const cut: []const u8 = if (amount < e.c.held) " (cut to max_move_usd; the rest in a later run)" else "";
        const reason = try std.fmt.allocPrint(a, "leave {s}: {s}{s}", .{ e.c.address, e.c.reason, cut });
        const mv = withdraw(&s, e.tk, e.c, amount, e.c.exit.?, reason);
        const before = s.moves.items.len;
        try s.take(&.{mv});
        if (s.moves.items.len > before) {
            e.tk.pool += amount;
            e.c.held -= amount;
        }
        e.c.exit_done = true;
    }

    // 2. SOL for fees: what the wallet lacks of keep_sol comes out of the
    //    lowest-ranked SOL product
    for (toks.items) |*tk| {
        if (tk.pool >= 0 or !eql(tk.t.mint, sol_mint)) continue;
        var order: std.ArrayList(*Cand) = .empty;
        for (tk.cands) |*c| if (c.exit == null and c.held > 0) try order.append(a, c);
        std.mem.sort(*Cand, order.items, {}, byWorst);
        for (order.items) |c| {
            if (tk.pool >= 0) break;
            const need: u64 = @intCast(@min(-tk.pool, std.math.maxInt(u64)));
            const amount = @min(need, c.held, tk.max_move);
            if (amount == 0) continue;
            const reason = try std.fmt.allocPrint(a, "withdraw {s} SOL from {s}: the wallet has less than keep_sol ({s} SOL) for fees", .{ try amountText(a, amount, 9), c.address, try amountText(a, r.keep_sol_lamports, 9) });
            const before = s.moves.items.len;
            try s.take(&.{withdraw(&s, tk, c, amount, .keep_sol, reason)});
            if (s.moves.items.len == before) break;
            tk.pool += amount;
            c.held -= amount;
        }
    }

    // 3. more than max_share in one product: the excess back to the wallet,
    //    when it is worth more than min_gain_usd and the move's cost
    for (toks.items) |*tk| for (tk.cands) |*c| {
        if (c.exit != null or c.held <= tk.cap) continue;
        const excess = @min(c.held - tk.cap, tk.max_move);
        const usd = usdOf(excess, tk.t.decimals, tk.price);
        if (!(usd > r.min_gain_usd and usd > s.tx_usd)) continue;
        const reason = try std.fmt.allocPrint(a, "take {s} {s} out of {s}: it holds more than max_share {d:.0}% of the {s}", .{ try amountText(a, excess, tk.t.decimals), tk.name, c.address, pct(r.max_share), tk.name });
        var mv = withdraw(&s, tk, c, excess, .over_share, reason);
        mv.cost_usd = s.tx_usd;
        const before = s.moves.items.len;
        try s.take(&.{mv});
        if (s.moves.items.len == before) continue;
        tk.pool += excess;
        c.held -= excess;
    };

    // the targets: each token's best products, max_share of it in each
    for (toks.items) |*tk| {
        var ranked: std.ArrayList(*Cand) = .empty;
        for (tk.cands) |*c| if (c.status == .eligible) try ranked.append(a, c);
        std.mem.sort(*Cand, ranked.items, {}, byRank);
        var left = tk.total;
        for (ranked.items) |c| {
            var room = tk.cap;
            if (c.product.?.deposit_room) |dr| room = @min(room, c.held +| dr);
            c.target = @min(room, left);
            left -= c.target;
        }
        if (ranked.items.len == 1 and r.max_share < 1 and tk.total > 0)
            try s.note("{s}: one product may take money, so at most max_share ({d:.0}%) goes into it and the rest stays in the wallet", .{ tk.name, pct(r.max_share) });
        if (ranked.items.len == 0 and tk.total > 0)
            try s.note("{s}: no product may take money now; it stays in the wallet", .{tk.name});
    }

    // 4. money in the wallet into the best products, when worth it
    for (toks.items) |*tk| {
        var ranked: std.ArrayList(*Cand) = .empty;
        for (tk.cands) |*c| if (c.status == .eligible) try ranked.append(a, c);
        std.mem.sort(*Cand, ranked.items, {}, byRank);
        for (ranked.items) |c| {
            if (tk.pool <= 0) break;
            if (c.target <= c.held) continue;
            const pool: u64 = @intCast(@min(tk.pool, std.math.maxInt(u64)));
            const amount = @min(c.target - c.held, pool, tk.max_move);
            if (amount == 0) continue;
            const usd = usdOf(amount, tk.t.decimals, tk.price);
            const gain = usd * c.apy * s.horizon();
            if (!s.worth(gain, s.tx_usd, gain)) {
                if (!tk.idle_note) try s.note("{s}: {s} stays in the wallet: its interest in {s} over {d} days (${d:.4}) doesn't exceed the move's cost (${d:.4}) by min_gain_usd (${d:.2}) and min_gain_share ({d:.0}%)", .{ tk.name, try amountText(a, amount, tk.t.decimals), c.address, r.horizon_days, gain, s.tx_usd, r.min_gain_usd, pct(r.min_gain_share) });
                tk.idle_note = true;
                continue;
            }
            const reason = try std.fmt.allocPrint(a, "deposit {s} {s} from the wallet into {s}: {s} APY {d:.2}%, interest over {d} days ${d:.2}, cost ${d:.4}", .{ try amountText(a, amount, tk.t.decimals), tk.name, c.address, c.basis, pct(c.apy), r.horizon_days, gain, s.tx_usd });
            var mv = deposit(tk, c, amount, .idle, reason);
            mv.gain_usd = gain;
            mv.cost_usd = s.tx_usd;
            const before = s.moves.items.len;
            try s.take(&.{mv});
            if (s.moves.items.len == before) continue;
            tk.pool -= amount;
            c.held += amount;
        }
    }

    // 5. from a product to a better one of the same token, when worth it
    for (toks.items) |*tk| {
        var sinks: std.ArrayList(*Cand) = .empty;
        var sources: std.ArrayList(*Cand) = .empty;
        for (tk.cands) |*c| {
            if (c.status == .eligible and c.target > c.held) try sinks.append(a, c);
            if (c.exit == null and (c.status == .eligible or c.status == .hold) and c.held > c.target) try sources.append(a, c);
        }
        std.mem.sort(*Cand, sinks.items, {}, byRank);
        std.mem.sort(*Cand, sources.items, {}, byWorst);
        for (sinks.items) |to| for (sources.items) |from| {
            if (!(from.apy < to.apy)) continue;
            if (to.held >= to.target or from.held <= from.target) continue;
            const m = @min(from.held - from.target, to.target - to.held, tk.max_move);
            if (m == 0) continue;
            const usd = usdOf(m, tk.t.decimals, tk.price);
            const extra = usd * (to.apy - from.apy) * s.horizon();
            const fee_bps: u32 = if (from.product) |p| p.withdraw_fee_bps else 0;
            const cost = 2 * s.tx_usd + usd * @as(f64, @floatFromInt(fee_bps)) / 10_000;
            const expected = usd * to.apy * s.horizon();
            if (!s.worth(extra, cost, expected)) {
                try s.note("{s}: {s} stays in {s} ({s} APY {d:.2}%): moving it to {s} ({s} APY {d:.2}%) would gain ${d:.4} over {d} days against a cost of ${d:.4}, short of min_gain_usd (${d:.2}) or min_gain_share ({d:.0}%)", .{ tk.name, try amountText(a, m, tk.t.decimals), from.address, from.basis, pct(from.apy), to.address, to.basis, pct(to.apy), extra, r.horizon_days, cost, r.min_gain_usd, pct(r.min_gain_share) });
                continue;
            }
            const reason = try std.fmt.allocPrint(a, "move {s} {s} from {s} ({s} APY {d:.2}%) to {s} ({s} APY {d:.2}%): extra interest over {d} days ${d:.2}, cost ${d:.4}", .{ try amountText(a, m, tk.t.decimals), tk.name, from.address, from.basis, pct(from.apy), to.address, to.basis, pct(to.apy), r.horizon_days, extra, cost });
            var out = withdraw(&s, tk, from, m, .better_yield, reason);
            out.apy_to = to.apy;
            out.gain_usd = extra;
            out.cost_usd = cost;
            var in_ = deposit(tk, to, m, .better_yield, reason);
            in_.apy_from = from.apy;
            in_.gain_usd = extra;
            in_.cost_usd = cost;
            const before = s.moves.items.len;
            try s.take(&.{ out, in_ });
            if (s.moves.items.len == before) continue;
            from.held -= m;
            to.held += m;
        };
    }

    if (s.deferred.items.len > 0)
        try s.note("{d} move(s) wait for a later run: moves_per_day is {d} and {d} were made today", .{ s.deferred.items.len, r.moves_per_day, in.moves_today });

    // the products as the run saw them
    var ranked: std.ArrayList(Ranked) = .empty;
    var left_out: std.ArrayList(Ranked) = .empty;
    for (toks.items) |*tk| {
        var order: std.ArrayList(*Cand) = .empty;
        for (tk.cands) |*c| try order.append(a, c);
        std.mem.sort(*Cand, order.items, {}, byRank);
        for (order.items) |c| {
            const row: Ranked = .{ .kind = c.kind, .product = c.address, .market = c.market, .mint = c.mint, .apy = c.apy, .basis = c.basis, .status = c.status, .reason = c.reason, .held = c.held, .target = c.target };
            if (c.status == .eligible) try ranked.append(a, row) else try left_out.append(a, row);
        }
    }
    return .{
        .now_s = in.now_s,
        .goal = r.goal,
        .moves = s.moves.items,
        .ranked = ranked.items,
        .left_out = left_out.items,
        .deferred = s.deferred.items,
        .notes = s.notes.items,
    };
}

// ---- tests ----

const t = std.testing;

const usdc = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const main = "7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF";
const other_market = "DxXdAyU3kCjnyggvHmY5nAwg5cRbbmdyX3npfDMjjMek";

/// A USDC reserve in the main market that passes every lower_risk rule.
fn reserve(address: []const u8, apy: f64) Product {
    return .{ .kind = .reserve, .address = address, .market = main, .mint = usdc, .apy = apy, .apy_30d = apy, .apy_7d = apy, .size_usd = 100_000_000, .utilization = 0.5 };
}

fn vault(address: []const u8, apy: f64) Product {
    return .{ .kind = .vault, .address = address, .mint = usdc, .apy = apy, .apy_30d = apy, .apy_7d = apy, .size_usd = 100_000_000, .buffer = 0.1 };
}

/// USDC with 6 decimals at $1.
fn usdcTok(free_usd: u64) Token {
    return .{ .mint = usdc, .symbol = "USDC", .decimals = 6, .price_usd = 1.0, .free = free_usd * 1_000_000 };
}

fn rules(g: Goal) Rules {
    var r = Rules.defaults(g);
    r.tokens = &.{usdc};
    return r;
}

fn input(r: Rules, tokens: []const Token, products: []const Product, holdings: []const Holding) Input {
    return .{ .rules = r, .tokens = tokens, .products = products, .holdings = holdings, .sol_price_usd = 150, .now_s = 1_797_000_000 };
}

fn holding(address: []const u8, kind: Kind, usd: u64) Holding {
    return .{ .kind = kind, .address = address, .market = if (kind == .reserve) main else "", .mint = usdc, .amount = usd * 1_000_000 };
}

fn hasNote(p: Plan, part: []const u8) bool {
    for (p.notes) |n| if (std.mem.indexOf(u8, n, part) != null) return true;
    return false;
}

fn findOut(p: Plan, address: []const u8) ?Ranked {
    for (p.left_out) |x| if (eql(x.product, address)) return x;
    return null;
}

test "lower_risk_spreads_a_token_over_two_products_at_most_half_each" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(100_000)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.06), reserve("Res3", 0.04) }, &.{}));
    try t.expectEqual(@as(usize, 2), p.moves.len);
    try t.expect(p.moves[0].action == .deposit and eql(p.moves[0].product, "Res2"));
    try t.expectEqual(@as(u64, 50_000_000_000), p.moves[0].amount);
    try t.expect(eql(p.moves[1].product, "Res1"));
    try t.expectEqual(@as(u64, 50_000_000_000), p.moves[1].amount);
    try t.expect(p.moves[0].why == .idle);
    try t.expect(std.mem.indexOf(u8, p.moves[0].reason, "30-day APY 6.00%") != null);
    // ranked best first
    try t.expectEqualStrings("Res2", p.ranked[0].product);
    try t.expectEqualStrings("Res3", p.ranked[2].product);
}

test "one_eligible_product_in_lower_risk_takes_max_share_and_the_rest_stays" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var small = reserve("Res2", 0.09);
    small.size_usd = 1_000_000;
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(100_000)}, &.{ reserve("Res1", 0.05), small }, &.{}));
    try t.expectEqual(@as(usize, 1), p.moves.len);
    try t.expectEqual(@as(u64, 50_000_000_000), p.moves[0].amount);
    try t.expect(hasNote(p, "one product may take money"));
    try t.expect(std.mem.indexOf(u8, findOut(p, "Res2").?.reason, "below min_tvl_usd") != null);
}

test "higher_yield_puts_everything_in_the_best" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var other = reserve("Res2", 0.08);
    other.market = other_market;
    var r = rules(.higher_yield);
    r.markets = &.{other_market};
    const p = try plan(a, input(r, &.{usdcTok(10_000)}, &.{ reserve("Res1", 0.05), other, vault("Vlt1", 0.07) }, &.{}));
    try t.expectEqual(@as(usize, 1), p.moves.len);
    try t.expectEqualStrings("Res2", p.moves[0].product);
    try t.expectEqual(@as(u64, 10_000_000_000), p.moves[0].amount);
    // the same market in lower_risk is not allowed; a market not named in higher_yield neither
    const q = try plan(a, input(rules(.lower_risk), &.{usdcTok(10_000)}, &.{other}, &.{}));
    try t.expectEqual(@as(usize, 0), q.moves.len);
    try t.expect(std.mem.indexOf(u8, findOut(q, "Res2").?.reason, "main market") != null);
    const h = try plan(a, input(rules(.higher_yield), &.{usdcTok(10_000)}, &.{other}, &.{}));
    try t.expect(std.mem.indexOf(u8, findOut(h, "Res2").?.reason, "not in markets") != null);
}

test "what_may_take_money" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var busy = reserve("Busy", 0.2);
    busy.utilization = 0.85; // at or above enter (80%), below leave (90%)
    var edge = reserve("Edge", 0.2);
    edge.utilization = 0.80;
    var neg = reserve("Neg", -0.01);
    neg.apy_30d = 0.05;
    var thin = vault("Thin", 0.2);
    thin.buffer = 0.04;
    var r = rules(.lower_risk);
    r.vaults = true;
    const p = try plan(a, input(r, &.{usdcTok(1_000_000)}, &.{ busy, edge, neg, thin, vault("Fine", 0.03), reserve("Ok", 0.04) }, &.{}));
    try t.expect(std.mem.indexOf(u8, findOut(p, "Busy").?.reason, "not below enter_utilization") != null);
    try t.expect(findOut(p, "Edge").?.status == .out);
    try t.expect(findOut(p, "Neg").?.status == .unsafe);
    try t.expect(std.mem.indexOf(u8, findOut(p, "Thin").?.reason, "buffer") != null);
    try t.expectEqual(@as(usize, 2), p.ranked.len);
    try t.expectEqualStrings("Ok", p.ranked[0].product);
    // vaults = no leaves every vault out
    const q = try plan(a, input(rules(.lower_risk), &.{usdcTok(1_000_000)}, &.{vault("Fine", 0.03)}, &.{}));
    try t.expectEqualStrings("vaults = no", findOut(q, "Fine").?.reason);
}

test "only_and_never_win_over_the_rules" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = rules(.lower_risk);
    r.never = &.{"Res2"};
    const p = try plan(a, input(r, &.{usdcTok(100_000)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.09) }, &.{}));
    try t.expectEqualStrings("it is in never", findOut(p, "Res2").?.reason);
    // only lets in a vault though vaults = no, and keeps the rest out
    var o = rules(.lower_risk);
    o.only = &.{"Vlt1"};
    const q = try plan(a, input(o, &.{usdcTok(100_000)}, &.{ reserve("Res1", 0.05), vault("Vlt1", 0.04) }, &.{}));
    try t.expectEqual(@as(usize, 1), q.ranked.len);
    try t.expectEqualStrings("Vlt1", q.ranked[0].product);
    try t.expectEqualStrings("only names other products", findOut(q, "Res1").?.reason);
    // only doesn't lift a safety limit
    var risky = vault("Vlt1", 0.04);
    risky.buffer = 0.01;
    const u = try plan(a, input(o, &.{usdcTok(100_000)}, &.{risky}, &.{}));
    try t.expectEqual(@as(usize, 0), u.ranked.len);
    // a held product put in never is left
    const v = try plan(a, input(r, &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.09) }, &.{holding("Res2", .reserve, 1_000)}));
    try t.expect(v.moves[0].action == .withdraw and v.moves[0].why == .rule and v.moves[0].all);
}

test "a_held_product_that_breaks_a_leave_limit_is_left_and_the_money_put_to_work" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hot = reserve("Hot", 0.30);
    hot.utilization = 0.95;
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(0)}, &.{ hot, reserve("Res1", 0.05), reserve("Res2", 0.05) }, &.{holding("Hot", .reserve, 100_000)}));
    try t.expectEqual(@as(usize, 3), p.moves.len);
    try t.expect(p.moves[0].action == .withdraw and p.moves[0].why == .unsafe and p.moves[0].all);
    try t.expectEqualStrings(main, p.moves[0].market);
    try t.expect(std.mem.indexOf(u8, p.moves[0].reason, "utilization 95.0% is above leave_utilization 90.0%") != null);
    // the same APYs: by address
    try t.expectEqualStrings("Res1", p.moves[1].product);
    try t.expectEqualStrings("Res2", p.moves[2].product);
    try t.expectEqual(@as(u64, 50_000_000_000), p.moves[1].amount + 0);
    // between enter and leave it is kept, and takes no more
    // (higher_yield: in lower_risk the over-max_share rule would take half out)
    hot.utilization = 0.95;
    const q = try plan(a, input(rules(.higher_yield), &.{usdcTok(0)}, &.{ hot, reserve("Res1", 0.05) }, &.{holding("Hot", .reserve, 1_000)}));
    try t.expectEqual(@as(usize, 0), q.moves.len);
    try t.expect(findOut(q, "Hot").?.status == .hold);
}

test "a_product_no_longer_listed_or_refused_three_runs_is_left" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(0)}, &.{reserve("Res1", 0.05)}, &.{holding("Gone", .vault, 5_000)}));
    try t.expect(p.moves[0].action == .withdraw and p.moves[0].why == .unsafe and p.moves[0].kind == .vault);
    try t.expect(std.mem.indexOf(u8, p.moves[0].reason, "no longer lists it") != null);
    var in = input(rules(.higher_yield), &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.05) }, &.{holding("Res1", .reserve, 5_000)});
    in.oracle_streaks = &.{.{ .product = "Res1", .runs = 2 }};
    try t.expectEqual(@as(usize, 0), (try plan(a, in)).moves.len);
    in.oracle_streaks = &.{.{ .product = "Res1", .runs = 3 }};
    const q = try plan(a, in);
    try t.expect(q.moves[0].why == .unsafe and std.mem.indexOf(u8, q.moves[0].reason, "oracle 3 runs") != null);
}

test "the_window_apy_or_the_current_one_said" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var x = reserve("Res1", 0.05);
    x.apy_30d = null;
    var y = reserve("Res2", 0.09);
    y.apy_30d = 0.04; // the window says less than the current
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(100_000)}, &.{ x, y }, &.{}));
    try t.expectEqualStrings("Res1", p.ranked[0].product);
    try t.expectEqualStrings("current (no 30-day APY)", p.ranked[0].basis);
    try t.expectEqualStrings("30-day", p.ranked[1].basis);
    // a vault's APY is taken net of its fees
    var v = vault("Vlt1", 0.10);
    v.perf_fee_bps = 2000;
    v.mgmt_fee_bps = 100;
    const q = try plan(a, input(rules(.higher_yield), &.{usdcTok(100_000)}, &.{ v, reserve("Res1", 0.075) }, &.{}));
    try t.expectEqualStrings("Res1", q.ranked[0].product);
    try t.expectApproxEqAbs(@as(f64, 0.07), q.ranked[1].apy, 1e-12);
    try t.expect(std.mem.indexOf(u8, q.ranked[1].basis, "net of fees") != null);
}

test "a_move_for_yield_only_when_the_gain_beats_the_cost_by_the_margins" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = rules(.higher_yield);
    // 100k at 5.0% to 5.2%: extra $3.84 over 7 days, but under 10% of the $99.73 expected
    const small = try plan(a, input(r, &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.052) }, &.{holding("Res1", .reserve, 100_000)}));
    try t.expectEqual(@as(usize, 0), small.moves.len);
    try t.expect(hasNote(small, "stays in Res1"));
    // 5% to 7%: extra $38 of $134 expected; a withdraw, then the deposit
    const big = try plan(a, input(r, &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.07) }, &.{holding("Res1", .reserve, 100_000)}));
    try t.expectEqual(@as(usize, 2), big.moves.len);
    try t.expect(big.moves[0].action == .withdraw and eql(big.moves[0].product, "Res1") and big.moves[0].all);
    try t.expect(big.moves[1].action == .deposit and eql(big.moves[1].product, "Res2"));
    try t.expectEqual(big.moves[0].amount, big.moves[1].amount);
    try t.expect(big.moves[0].why == .better_yield);
    try t.expectApproxEqAbs(@as(f64, 100_000 * 0.02 * 7.0 / 365.0), big.moves[0].gain_usd.?, 1e-6);
    // min_gain_usd alone stops a small sum: 1,000 at 5% to 9% gains $0.77
    const tiny = try plan(a, input(r, &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.09) }, &.{holding("Res1", .reserve, 1_000)}));
    try t.expectEqual(@as(usize, 0), tiny.moves.len);
    // the same APY never moves
    const same = try plan(a, input(r, &.{usdcTok(0)}, &.{ reserve("Res1", 0.07), reserve("Res2", 0.07) }, &.{holding("Res2", .reserve, 1_000_000)}));
    try t.expectEqual(@as(usize, 0), same.moves.len);
    // a vault's fee on leaving counts in the cost
    var v = vault("Vlt1", 0.05);
    v.withdraw_fee_bps = 100;
    const fee = try plan(a, input(r, &.{usdcTok(0)}, &.{ v, reserve("Res2", 0.07) }, &.{holding("Vlt1", .vault, 100_000)}));
    try t.expectEqual(@as(usize, 0), fee.moves.len);
}

test "nothing_held_nothing_free_and_a_token_without_products" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(0)}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expectEqual(@as(usize, 0), p.moves.len);
    try t.expectEqual(@as(usize, 0), p.notes.len);
    const q = try plan(a, input(rules(.lower_risk), &.{usdcTok(500)}, &.{}, &.{}));
    try t.expectEqual(@as(usize, 0), q.moves.len);
    try t.expect(hasNote(q, "no product may take money"));
    // a token named in the file with no balance given
    const u = try plan(a, input(rules(.lower_risk), &.{}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expect(hasNote(u, "no balance or price"));
    // no price: nothing planned
    var tok = usdcTok(500);
    tok.price_usd = null;
    const v = try plan(a, input(rules(.lower_risk), &.{tok}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expectEqual(@as(usize, 0), v.moves.len);
    try t.expect(hasNote(v, "price or decimals"));
}

test "dust_stays_in_the_wallet" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = rules(.higher_yield);
    r.min_gain_usd = 0;
    var tok = usdcTok(0);
    tok.free = 10_000; // 0.01 USDC: interest of a fraction of a cent against a fee
    const p = try plan(a, input(r, &.{tok}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expectEqual(@as(usize, 0), p.moves.len);
    try t.expect(hasNote(p, "stays in the wallet"));
    // a sum worth it once min_gain_usd is 0
    const q = try plan(a, input(r, &.{usdcTok(1_000)}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expectEqual(@as(usize, 1), q.moves.len);
    // with the default min_gain_usd ($1), 1,000 at 5% ($0.96 in 7 days) stays
    const d = try plan(a, input(rules(.higher_yield), &.{usdcTok(1_000)}, &.{reserve("Res1", 0.05)}, &.{}));
    try t.expectEqual(@as(usize, 0), d.moves.len);
}

test "the_days_limit_with_an_unsafe_exit_waiting" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hot = reserve("Hot", 0.05);
    hot.utilization = 0.99;
    var in = input(rules(.lower_risk), &.{usdcTok(100_000)}, &.{ hot, reserve("Res1", 0.05), reserve("Res2", 0.05) }, &.{holding("Hot", .reserve, 1_000)});
    in.moves_today = 4;
    const p = try plan(a, in);
    try t.expectEqual(@as(usize, 0), p.moves.len);
    try t.expect(p.deferred.len >= 1 and p.deferred[0].why == .unsafe);
    try t.expect(hasNote(p, "moves_per_day is 4"));
    // one move left: the unsafe exit before any deposit
    in.moves_today = 3;
    const q = try plan(a, in);
    try t.expectEqual(@as(usize, 1), q.moves.len);
    try t.expect(q.moves[0].why == .unsafe);
    // a pair needs two: with one left it waits whole
    in.moves_today = 3;
    in.holdings = &.{holding("Res1", .reserve, 100_000)};
    in.tokens = &.{usdcTok(0)};
    var hy = rules(.higher_yield);
    hy.moves_per_day = 4;
    in.rules = hy;
    in.products = &.{ reserve("Res1", 0.05), reserve("Res2", 0.09) };
    const u = try plan(a, in);
    try t.expectEqual(@as(usize, 0), u.moves.len);
    try t.expectEqual(@as(usize, 2), u.deferred.len);
}

test "unsafe_exits_come_first_and_the_biggest_first" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h1 = reserve("Hot1", 0.05);
    h1.utilization = 0.99;
    var h2 = reserve("Hot2", 0.05);
    h2.utilization = 0.99;
    var r = rules(.lower_risk);
    r.never = &.{"Res3"};
    var in = input(r, &.{usdcTok(0)}, &.{ h1, h2, reserve("Res3", 0.05), reserve("Res1", 0.05), reserve("Res2", 0.05) }, &.{ holding("Hot1", .reserve, 10), holding("Hot2", .reserve, 500), holding("Res3", .reserve, 9_000) });
    in.moves_today = 2;
    const p = try plan(a, in);
    try t.expectEqual(@as(usize, 2), p.moves.len);
    try t.expectEqualStrings("Hot2", p.moves[0].product);
    try t.expectEqualStrings("Hot1", p.moves[1].product);
    try t.expect(p.deferred[0].why == .rule);
}

test "max_move_usd_cuts_each_move" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hot = reserve("Hot", 0.05);
    hot.utilization = 0.99;
    var r = rules(.lower_risk);
    r.max_move_usd = 2_500;
    const p = try plan(a, input(r, &.{usdcTok(0)}, &.{ hot, reserve("Res1", 0.05), reserve("Res2", 0.05) }, &.{holding("Hot", .reserve, 10_000)}));
    try t.expect(p.moves[0].why == .unsafe and !p.moves[0].all);
    try t.expectEqual(@as(u64, 2_500_000_000), p.moves[0].amount);
    try t.expect(std.mem.indexOf(u8, p.moves[0].reason, "max_move_usd") != null);
    for (p.moves) |m| try t.expect(m.amount <= 2_500_000_000);
}

test "keep_sol_stays_in_the_wallet" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Rules.defaults(.higher_yield);
    r.tokens = &.{sol_mint};
    const sres: Product = .{ .kind = .reserve, .address = "SolRes", .market = main, .mint = sol_mint, .apy = 0.08, .apy_7d = 0.08, .size_usd = 1e9, .utilization = 0.5 };
    const tok: Token = .{ .mint = sol_mint, .symbol = "SOL", .decimals = 9, .price_usd = 150, .free = 100_000_000_000 };
    const p = try plan(a, input(r, &.{tok}, &.{sres}, &.{}));
    try t.expectEqual(@as(usize, 1), p.moves.len);
    try t.expectEqual(@as(u64, 100_000_000_000 - 50_000_000), p.moves[0].amount);
    // below keep_sol with SOL in a product: the shortfall comes back
    var low = tok;
    low.free = 10_000_000;
    const q = try plan(a, input(r, &.{low}, &.{sres}, &.{.{ .kind = .reserve, .address = "SolRes", .market = main, .mint = sol_mint, .amount = 5_000_000_000 }}));
    try t.expectEqual(@as(usize, 1), q.moves.len);
    try t.expect(q.moves[0].why == .keep_sol and q.moves[0].action == .withdraw);
    try t.expectEqual(@as(u64, 40_000_000), q.moves[0].amount);
}

test "no_move_between_tokens" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Rules.defaults(.higher_yield);
    r.tokens = &.{ usdc, sol_mint };
    var hot = reserve("Hot", 0.05);
    hot.utilization = 0.99;
    const sres: Product = .{ .kind = .reserve, .address = "SolRes", .market = main, .mint = sol_mint, .apy = 0.30, .apy_7d = 0.30, .size_usd = 1e9, .utilization = 0.5 };
    const toks = [_]Token{ usdcTok(100_000), .{ .mint = sol_mint, .symbol = "SOL", .decimals = 9, .price_usd = 150, .free = 0 } };
    const p = try plan(a, input(r, &toks, &.{ hot, sres }, &.{holding("Hot", .reserve, 50_000)}));
    // USDC leaves Hot and has nowhere to go: it stays USDC in the wallet
    try t.expectEqual(@as(usize, 1), p.moves.len);
    for (p.moves) |m| try t.expectEqualStrings(usdc, m.mint);
    // a holding's kind must match what Kamino lists
    try t.expectError(error.BadInput, plan(a, input(r, &toks, &.{sres}, &.{.{ .kind = .vault, .address = "SolRes", .mint = sol_mint, .amount = 1 }})));
}

test "a_vaults_deposit_cap" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v = vault("Vlt1", 0.10);
    v.deposit_room = 30_000_000_000;
    const p = try plan(a, input(rules(.higher_yield), &.{usdcTok(100_000)}, &.{ v, reserve("Res1", 0.06) }, &.{}));
    try t.expectEqual(@as(usize, 2), p.moves.len);
    try t.expectEqualStrings("Vlt1", p.moves[0].product);
    try t.expectEqual(@as(u64, 30_000_000_000), p.moves[0].amount);
    try t.expectEqual(@as(u64, 70_000_000_000), p.moves[1].amount);
}

test "over_max_share_comes_back_to_the_wallet" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a, input(rules(.lower_risk), &.{usdcTok(0)}, &.{ reserve("Res1", 0.05), reserve("Res2", 0.04) }, &.{holding("Res1", .reserve, 100_000)}));
    try t.expect(p.moves[0].why == .over_share and p.moves[0].action == .withdraw);
    try t.expectEqual(@as(u64, 50_000_000_000), p.moves[0].amount);
    // then into the second product
    try t.expect(p.moves[1].action == .deposit and eql(p.moves[1].product, "Res2"));
}

test "bad_input_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = input(rules(.lower_risk), &.{usdcTok(1)}, &.{ reserve("Res1", 0.05), reserve("Res1", 0.05) }, &.{});
    try t.expectError(error.BadInput, plan(a, in));
    in.products = &.{reserve("Res1", 0.05)};
    in.sol_price_usd = std.math.nan(f64);
    try t.expectError(error.BadInput, plan(a, in));
    in.sol_price_usd = 150;
    var weird = reserve("Res1", std.math.inf(f64));
    weird.apy_30d = null;
    in.products = &.{weird};
    const p = try plan(a, in);
    try t.expect(findOut(p, "Res1").?.status == .unsafe);
}

test "the_same_input_gives_the_same_plan_in_any_order" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hot = reserve("Hot", 0.05);
    hot.utilization = 0.99;
    const ps = [_]Product{ hot, reserve("Res1", 0.05), reserve("Res2", 0.06), vault("Vlt1", 0.06), reserve("Res3", 0.06) };
    const rev = [_]Product{ ps[4], ps[3], ps[2], ps[1], ps[0] };
    const hs = [_]Holding{ holding("Hot", .reserve, 70_000), holding("Res1", .reserve, 30_000) };
    const hrev = [_]Holding{ hs[1], hs[0] };
    var r = rules(.lower_risk);
    r.vaults = true;
    const one = try std.json.Stringify.valueAlloc(a, try plan(a, input(r, &.{usdcTok(5_000)}, &ps, &hs)), .{});
    const two = try std.json.Stringify.valueAlloc(a, try plan(a, input(r, &.{usdcTok(5_000)}, &ps, &hs)), .{});
    const three = try std.json.Stringify.valueAlloc(a, try plan(a, input(r, &.{usdcTok(5_000)}, &rev, &hrev)), .{});
    try t.expectEqualStrings(one, two);
    try t.expectEqualStrings(one, three);
}

test "amounts_as_decimals" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("1.2345", try amountText(a, 1_234_500, 6));
    try t.expectEqualStrings("0", try amountText(a, 0, 6));
    try t.expectEqualStrings("7", try amountText(a, 7, 0));
    try t.expectEqualStrings("1", try amountText(a, 100, 2));
    try t.expectEqualStrings("0.05", try amountText(a, 5, 2));
    try t.expectEqualStrings("18446744073709551615", try amountText(a, std.math.maxInt(u64), 0));
    try t.expectEqualStrings("1.8446744073709551615", try amountText(a, std.math.maxInt(u64), 19));
    // a mint may say 20 decimals or more: written, not taken for no memory
    try t.expectEqualStrings("0.18446744073709551615", try amountText(a, std.math.maxInt(u64), 20));
    try t.expectEqualStrings("0.0000000000000000000000001", try amountText(a, 1, 25));
    try t.expect((try amountText(a, 1, 255)).len == 257);
    try t.expectEqualStrings("0.000001", try amountText(a, 1, 6));
    try t.expectEqualStrings("5", try amountText(a, 5_000_000, 6));
    try t.expectEqualStrings("0", try amountText(a, 0, 9));
    try t.expectEqualStrings("42", try amountText(a, 42, 0));
    try t.expectEqualStrings("18446744073.709551615", try amountText(a, std.math.maxInt(u64), 9));
}
