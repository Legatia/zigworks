//! Kamino's API (https://api.kamino.finance, no key): the reserves of a
//! lending market, the Earn vaults and their metrics, what a wallet holds,
//! and unsigned transactions for a deposit or a withdraw. Every answer is
//! read by a pure function tested on JSON text; anything missing or not
//! understood is an error, never a zero. The transactions are returned as
//! Kamino sent them: yieldmcp decodes and checks them before signing.
//!
//! Endpoints and fields as documented under
//! https://docs.kamino.com/build/api-reference/ (read 2026-12-17).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = @import("wallet").http;
const jv = @import("wallet").jv;
const alloc = @import("alloc.zig");
const config = @import("config.zig");

/// The Kamino Earn vault program: vaults of any other program are skipped.
pub const kvault_program = "KvauGMspG5k6rtzrqqn7WNn3oZdyKqLKwK2XWQ8FLjd";

// ---- refusals ----

/// Kamino's error codes on the /ktx pages.
pub const Code = enum {
    none,
    oracle_circuit_breaker,
    oracle_price_unavailable,
    oracle_price_fetch_failed,
    decimal_to_lamports_overflow,
    klend_market_not_found,
    klend_obligation_not_found,
    klend_reserve_not_found,
    kvault_not_found,
    transaction_size_error,
    other,

    pub fn isOracle(c: Code) bool {
        return c == .oracle_circuit_breaker or c == .oracle_price_unavailable or c == .oracle_price_fetch_failed;
    }
};

pub fn codeOf(text: []const u8) Code {
    if (text.len == 0) return .none;
    if (text.len > 40) return .other;
    var buf: [40]u8 = undefined;
    const lower = std.ascii.lowerString(&buf, text);
    const c = std.meta.stringToEnum(Code, lower) orelse return .other;
    return if (c == .none or c == .other) .other else c;
}

/// A refusal as Kamino gave it: the status, the code, and its text, cut to
/// 200 bytes with control characters taken out.
pub const Refusal = struct {
    status: u16 = 0,
    code: Code = .none,
    code_text: []const u8 = "",
    message: []const u8 = "",
};

/// `s` without control characters, at most `max` bytes, cut at a whole
/// character. Text that isn't UTF-8 keeps its ASCII only.
pub fn clean(a: Allocator, s: []const u8, max: usize) ![]u8 {
    const utf8 = std.unicode.utf8ValidateSlice(s);
    var out: std.ArrayList(u8) = .empty;
    for (s) |b| {
        if (b < 0x20 or b == 0x7f) continue;
        if (b >= 0x80 and !utf8) continue;
        try out.append(a, b);
    }
    var n = out.items.len;
    if (n > max) {
        n = max;
        while (n > 0 and (out.items[n] & 0xc0) == 0x80) n -= 1;
    }
    return out.items[0..n];
}

/// The refusal in an answer that isn't 200: {statusCode, message, error,
/// code} on the /ktx pages, {error} on a 500, {metadata} on a 404.
pub fn refusal(a: Allocator, status: u16, body: []const u8) !Refusal {
    const v = jv.parse(a, body);
    const code_text = jv.str(jv.get(v, "code")) orelse "";
    const msg = jv.str(jv.get(v, "message")) orelse jv.str(jv.get(v, "error")) orelse jv.str(jv.get(v, "metadata")) orelse if (v == null) body else "";
    return .{
        .status = status,
        .code = codeOf(code_text),
        .code_text = try clean(a, code_text, 64),
        .message = try clean(a, msg, 200),
    };
}

// ---- numbers ----

/// A decimal as Kamino writes them: an optional minus, digits with at most
/// one point, and an optional exponent (1e-7).
fn decimalText(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        var e: usize = 0;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) e += 1;
        if (e == 0 or e > 3) return false;
    }
    return i == s.len and s.len <= 80;
}

/// A decimal string (or a JSON number) as f64; null when missing or not a
/// finite decimal.
fn decimal(v: ?jv.Value) ?f64 {
    const val = v orelse return null;
    switch (val) {
        .string => |s| {
            if (!decimalText(s)) return null;
            const f = std.fmt.parseFloat(f64, s) catch return null;
            return if (std.math.isFinite(f)) f else null;
        },
        .integer, .float, .number_string => {
            const f = jv.num(val) orelse return null;
            return if (std.math.isFinite(f)) f else null;
        },
        else => return null,
    }
}

/// A non-negative decimal `s` times 10^scale, truncated: exactly, with no
/// floating point. Too big, negative or not a decimal: an error.
pub fn parseScaled(s: []const u8, scale: u8) !u128 {
    if (!decimalText(s) or s[0] == '-') return error.BadNumber;
    const epos = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
    const mant = s[0..epos];
    var exp: i32 = 0;
    if (epos < s.len) exp = std.fmt.parseInt(i32, s[epos + 1 ..], 10) catch return error.BadNumber;
    var m: u128 = 0;
    var frac: i32 = 0;
    var after_dot = false;
    var significant = false;
    for (mant) |c| {
        if (c == '.') {
            after_dot = true;
            continue;
        }
        if (after_dot) frac += 1;
        if (c != '0') significant = true;
        if (!significant) continue;
        m = std.math.mul(u128, m, 10) catch return error.BadNumber;
        m += c - '0';
    }
    const shift: i32 = @as(i32, scale) + exp - frac;
    if (m == 0) return 0;
    if (shift >= 0) {
        if (shift > 38) return error.BadNumber;
        return std.math.mul(u128, m, std.math.powi(u128, 10, @intCast(shift)) catch return error.BadNumber) catch error.BadNumber;
    }
    if (-shift > 38) return 0;
    return m / (std.math.powi(u128, 10, @intCast(-shift)) catch unreachable);
}

/// A token amount written as a decimal, in base units (truncated).
pub fn parseAmount(s: []const u8, decimals: u8) !u64 {
    const v = try parseScaled(s, decimals);
    return std.math.cast(u64, v) orelse error.BadNumber;
}

/// A token amount for a request: a positive decimal of the token, from
/// base units, without floating point.
pub fn formatAmount(a: Allocator, base: u64, decimals: u8) ![]u8 {
    if (base == 0) return error.ZeroAmount;
    return alloc.amountText(a, base, decimals);
}

/// The shares of a vault to burn for `token_base` of its token, at
/// `tokens_per_share`, never more than `held_shares`; as a decimal of the
/// shares. The vault program's withdraw takes shares
/// (https://docs.kamino.com/build/developers/earn/operations/withdraw.md).
pub fn sharesFor(a: Allocator, token_base: u64, token_decimals: u8, tokens_per_share: []const u8, held_shares: []const u8, share_decimals: u8) ![]u8 {
    if (token_decimals > 19 or share_decimals > 19) return error.BadNumber;
    const tps = try parseScaled(tokens_per_share, 18);
    if (tps == 0) return error.BadNumber;
    const held = try parseAmount(held_shares, share_decimals);
    // shares = tokens / tps, in share base units
    const p_share = std.math.powi(u256, 10, share_decimals) catch unreachable;
    const p_token = std.math.powi(u256, 10, token_decimals) catch unreachable;
    const p_18 = std.math.powi(u256, 10, 18) catch unreachable;
    const want = @as(u256, token_base) * p_share * p_18 / (@as(u256, tps) * p_token);
    const shares: u64 = @intCast(@min(want, held));
    return formatAmount(a, shares, share_decimals);
}

// ---- answers ----

pub const Diag = struct { what: []const u8 = "" };

fn fail(diag: *Diag, a: Allocator, comptime fmt: []const u8, args: anytype) error{ BadAnswer, OutOfMemory } {
    diag.what = try std.fmt.allocPrint(a, fmt, args);
    return error.BadAnswer;
}

fn addr(diag: *Diag, a: Allocator, v: ?jv.Value, what: []const u8, i: usize, field: []const u8) ![]const u8 {
    const s = jv.str(jv.get(v, field)) orelse return fail(diag, a, "{s} {d}: {s} is missing", .{ what, i, field });
    if (config.address(s) == null) return fail(diag, a, "{s} {d}: {s} isn't an address", .{ what, i, field });
    return s;
}

fn num(diag: *Diag, a: Allocator, v: ?jv.Value, what: []const u8, i: usize, field: []const u8) !f64 {
    return decimal(jv.get(v, field)) orelse fail(diag, a, "{s} {d}: {s} is missing or not a number", .{ what, i, field });
}

fn decText(diag: *Diag, a: Allocator, v: ?jv.Value, what: []const u8, i: usize, field: []const u8) ![]const u8 {
    const s = jv.str(jv.get(v, field)) orelse return fail(diag, a, "{s} {d}: {s} is missing", .{ what, i, field });
    if (!decimalText(s) or s[0] == '-') return fail(diag, a, "{s} {d}: {s} isn't a decimal", .{ what, i, field });
    return s;
}

fn whole(diag: *Diag, a: Allocator, v: ?jv.Value, what: []const u8, i: usize, field: []const u8, max: i64) !i64 {
    const n = jv.int(jv.get(v, field)) orelse return fail(diag, a, "{s} {d}: {s} is missing or not a whole number", .{ what, i, field });
    if (n < 0 or n > max) return fail(diag, a, "{s} {d}: {s} is out of range ({d})", .{ what, i, field, n });
    return n;
}

fn json(diag: *Diag, a: Allocator, body: []const u8) !jv.Value {
    return jv.parse(a, body) orelse fail(diag, a, "the answer isn't JSON", .{});
}

/// A reserve of a lending market (GET /kamino-market/{market}/reserves/metrics).
/// APYs are fractions (0.05 is 5%); amounts are of the token.
pub const Reserve = struct {
    address: []const u8,
    symbol: []const u8,
    mint: []const u8,
    supply_apy: f64,
    borrow_apy: f64,
    total_supply: f64,
    total_borrow: f64,
    supply_usd: f64,
    borrow_usd: f64,
    max_ltv: f64,
    /// total_borrow / total_supply; 1 when nothing is supplied.
    utilization: f64,
};

/// https://docs.kamino.com/build/api-reference/borrow/market-data/market-reserves-metrics.md
pub fn parseReserves(a: Allocator, body: []const u8, diag: *Diag) ![]Reserve {
    const v = try json(diag, a, body);
    const rows = jv.arr(v) orelse return fail(diag, a, "the reserves aren't a list", .{});
    var out: std.ArrayList(Reserve) = .empty;
    for (rows, 0..) |row, i| {
        const w: ?jv.Value = row;
        var r: Reserve = .{
            .address = try addr(diag, a, w, "reserve", i, "reserve"),
            .symbol = try clean(a, jv.str(jv.get(w, "liquidityToken")) orelse return fail(diag, a, "reserve {d}: liquidityToken is missing", .{i}), 32),
            .mint = try addr(diag, a, w, "reserve", i, "liquidityTokenMint"),
            .supply_apy = try num(diag, a, w, "reserve", i, "supplyApy"),
            .borrow_apy = try num(diag, a, w, "reserve", i, "borrowApy"),
            .total_supply = try num(diag, a, w, "reserve", i, "totalSupply"),
            .total_borrow = try num(diag, a, w, "reserve", i, "totalBorrow"),
            .supply_usd = try num(diag, a, w, "reserve", i, "totalSupplyUsd"),
            .borrow_usd = try num(diag, a, w, "reserve", i, "totalBorrowUsd"),
            .max_ltv = try num(diag, a, w, "reserve", i, "maxLtv"),
            .utilization = 1,
        };
        if (r.total_supply < 0 or r.total_borrow < 0 or r.supply_usd < 0) return fail(diag, a, "reserve {d}: a total is below zero", .{i});
        if (r.total_supply > 0) r.utilization = r.total_borrow / r.total_supply;
        try out.append(a, r);
    }
    return out.items;
}

/// An Earn vault (GET /kvaults/vaults).
pub const Vault = struct {
    address: []const u8,
    name: []const u8,
    mint: []const u8,
    decimals: u8,
    shares_mint: []const u8,
    shares_decimals: u8,
    token_available: []const u8,
    shares_issued: []const u8,
    perf_fee_bps: u32,
    mgmt_fee_bps: u32,
    /// In token base units; null: no cap (0 or u64::MAX).
    deposit_cap: ?u64,
    /// The reserves the vault lends to.
    reserves: []const []const u8,
};

/// https://docs.kamino.com/build/api-reference/earn/vault-data/vaults-list.md
/// Vaults of another program than Kamino's Earn vaults are left out.
pub fn parseVaults(a: Allocator, body: []const u8, diag: *Diag) ![]Vault {
    const v = try json(diag, a, body);
    const rows = jv.arr(v) orelse return fail(diag, a, "the vaults aren't a list", .{});
    var out: std.ArrayList(Vault) = .empty;
    for (rows, 0..) |row, i| {
        const w: ?jv.Value = row;
        const program = try addr(diag, a, w, "vault", i, "programId");
        const address = try addr(diag, a, w, "vault", i, "address");
        if (!std.mem.eql(u8, program, kvault_program)) continue;
        const st = jv.get(w, "state") orelse return fail(diag, a, "vault {d}: state is missing", .{i});
        const s: ?jv.Value = st;
        const cap_text = try decText(diag, a, s, "vault", i, "depositCap");
        const cap = parseAmount(cap_text, 0) catch return fail(diag, a, "vault {d}: depositCap isn't a whole number of base units", .{i});
        var reserves: std.ArrayList([]const u8) = .empty;
        const strat = jv.arr(jv.get(s, "vaultAllocationStrategy")) orelse return fail(diag, a, "vault {d}: vaultAllocationStrategy is missing", .{i});
        for (strat) |e| {
            const r = jv.str(jv.get(e, "reserve")) orelse return fail(diag, a, "vault {d}: an allocation has no reserve", .{i});
            if (config.address(r) == null) return fail(diag, a, "vault {d}: an allocation's reserve isn't an address", .{i});
            // (unused slots of the strategy are the default address)
            if (std.mem.eql(u8, r, "11111111111111111111111111111111")) continue;
            try reserves.append(a, r);
        }
        try out.append(a, .{
            .address = address,
            .name = try clean(a, jv.str(jv.get(s, "name")) orelse "", 64),
            .mint = try addr(diag, a, s, "vault", i, "tokenMint"),
            .decimals = @intCast(try whole(diag, a, s, "vault", i, "tokenMintDecimals", 19)),
            .shares_mint = try addr(diag, a, s, "vault", i, "sharesMint"),
            .shares_decimals = @intCast(try whole(diag, a, s, "vault", i, "sharesMintDecimals", 19)),
            .token_available = try decText(diag, a, s, "vault", i, "tokenAvailable"),
            .shares_issued = try decText(diag, a, s, "vault", i, "sharesIssued"),
            .perf_fee_bps = @intCast(try whole(diag, a, s, "vault", i, "performanceFeeBps", 10_000)),
            .mgmt_fee_bps = @intCast(try whole(diag, a, s, "vault", i, "managementFeeBps", 10_000)),
            .deposit_cap = if (cap == 0 or cap == std.math.maxInt(u64)) null else cap,
            .reserves = reserves.items,
        });
    }
    return out.items;
}

/// A vault's numbers now (GET /kvaults/vaults/{pubkey}/metrics).
pub const VaultMetrics = struct {
    apy: f64,
    apy_24h: ?f64,
    apy_7d: ?f64,
    apy_30d: ?f64,
    tvl_usd: f64,
    tokens_available: f64,
    tokens_invested: f64,
    /// Exact, as Kamino wrote it: shares are worked out from it.
    tokens_per_share: []const u8,
    share_price: f64,
    token_price: f64,
    /// The share of the vault available for instant withdrawal.
    buffer: f64,
};

/// https://docs.kamino.com/build/api-reference/earn/vault-data/vault-metrics.md
/// The windowed APYs may be missing (a new vault): null, not zero.
pub fn parseVaultMetrics(a: Allocator, body: []const u8, diag: *Diag) !VaultMetrics {
    const v = try json(diag, a, body);
    if (v != .object) return fail(diag, a, "the vault's metrics aren't an object", .{});
    const w: ?jv.Value = v;
    const avail = try num(diag, a, w, "metrics", 0, "tokensAvailable");
    const invested = try num(diag, a, w, "metrics", 0, "tokensInvested");
    if (avail < 0 or invested < 0) return fail(diag, a, "metrics: tokens below zero", .{});
    const tvl = decimal(jv.get(w, "tvlUsd")) orelse
        (try num(diag, a, w, "metrics", 0, "tokensAvailableUsd")) + (try num(diag, a, w, "metrics", 0, "tokensInvestedUsd"));
    const tps = try decText(diag, a, w, "metrics", 0, "tokensPerShare");
    return .{
        .apy = try num(diag, a, w, "metrics", 0, "apy"),
        .apy_24h = decimal(jv.get(w, "apy24h")),
        .apy_7d = decimal(jv.get(w, "apy7d")),
        .apy_30d = decimal(jv.get(w, "apy30d")),
        .tvl_usd = tvl,
        .tokens_available = avail,
        .tokens_invested = invested,
        .tokens_per_share = tps,
        .share_price = try num(diag, a, w, "metrics", 0, "sharePrice"),
        .token_price = try num(diag, a, w, "metrics", 0, "tokenPrice"),
        .buffer = if (avail + invested > 0) avail / (avail + invested) else 0,
    };
}

/// A wallet's shares in a vault (GET /kvaults/users/{pubkey}/positions).
pub const VaultPosition = struct {
    vault: []const u8,
    staked_shares: []const u8,
    unstaked_shares: []const u8,
    total_shares: []const u8,
};

/// https://docs.kamino.com/build/api-reference/earn/user-data/user-positions.md
pub fn parseUserPositions(a: Allocator, body: []const u8, diag: *Diag) ![]VaultPosition {
    const v = try json(diag, a, body);
    const rows = jv.arr(v) orelse return fail(diag, a, "the positions aren't a list", .{});
    var out: std.ArrayList(VaultPosition) = .empty;
    for (rows, 0..) |row, i| {
        const w: ?jv.Value = row;
        try out.append(a, .{
            .vault = try addr(diag, a, w, "position", i, "vaultAddress"),
            .staked_shares = try decText(diag, a, w, "position", i, "stakedShares"),
            .unstaked_shares = try decText(diag, a, w, "position", i, "unstakedShares"),
            .total_shares = try decText(diag, a, w, "position", i, "totalShares"),
        });
    }
    return out.items;
}

/// A deposit in a lending obligation.
pub const LendingDeposit = struct {
    obligation: []const u8,
    market: []const u8,
    reserve: []const u8,
    mint: []const u8,
    /// Of the token, as Kamino wrote it.
    amount: []const u8,
    value_usd: f64,
};

/// Shares held in an Earn vault.
pub const EarnPosition = struct {
    vault: []const u8,
    mint: []const u8,
    shares: []const u8,
    /// The underlying token amount, as Kamino wrote it.
    amount: []const u8,
    value_usd: f64,
};

/// A queued withdrawal: money on its way back, in neither list above.
pub const Ticket = struct {
    ticket: []const u8,
    reserve: []const u8,
    vault: ?[]const u8,
    mint: ?[]const u8,
    amount: ?[]const u8,
};

pub const Portfolio = struct {
    lending: []LendingDeposit,
    earn: []EarnPosition,
    tickets: []Ticket,
};

/// What the wallet holds (GET /portfolio/{pubkey}): its lending deposits,
/// its vault shares and its queued withdrawals. A section Kamino reports
/// errors for, a loan, or a field missing is an error: the allocator is
/// never given a partial picture.
/// https://docs.kamino.com/build/developers/portfolio/response.md
pub fn parsePortfolio(a: Allocator, body: []const u8, diag: *Diag) !Portfolio {
    const v = try json(diag, a, body);
    if (v != .object) return fail(diag, a, "the portfolio isn't an object", .{});
    const w: ?jv.Value = v;
    const sections = jv.get(w, "sections") orelse return fail(diag, a, "the portfolio has no sections", .{});
    var have: [2]bool = undefined;
    for ([_][]const u8{ "lending", "earn" }, 0..) |name, k| {
        const sec = jv.get(sections, name) orelse return fail(diag, a, "the portfolio has no section {s}", .{name});
        const indexed = jv.boolean(jv.get(sec, "indexed")) orelse return fail(diag, a, "section {s}: indexed is missing", .{name});
        const errs = jv.arr(jv.get(sec, "errors")) orelse return fail(diag, a, "section {s}: errors is missing", .{name});
        if (errs.len > 0) return fail(diag, a, "Kamino says the {s} section is incomplete ({s})", .{ name, try clean(a, jv.str(jv.get(errs[0], "code")) orelse "no code", 64) });
        have[k] = indexed;
    }

    var lending: std.ArrayList(LendingDeposit) = .empty;
    const obls = jv.arr(jv.get(w, "lending")) orelse if (!have[0]) &.{} else return fail(diag, a, "the portfolio has no lending list", .{});
    for (obls, 0..) |o, i| {
        const ow: ?jv.Value = o;
        const obligation = try addr(diag, a, ow, "obligation", i, "obligation");
        const market = try addr(diag, a, ow, "obligation", i, "market");
        const borrows = jv.arr(jv.get(ow, "borrows")) orelse return fail(diag, a, "obligation {d}: borrows is missing", .{i});
        if (borrows.len > 0) return fail(diag, a, "the wallet has a loan in market {s}: yieldmcp never borrows, and doesn't manage a wallet that does", .{market});
        const deps = jv.arr(jv.get(ow, "deposits")) orelse return fail(diag, a, "obligation {d}: deposits is missing", .{i});
        for (deps, 0..) |d, j| {
            const dw: ?jv.Value = d;
            try lending.append(a, .{
                .obligation = obligation,
                .market = market,
                .reserve = try addr(diag, a, dw, "deposit", j, "reserve"),
                .mint = try addr(diag, a, dw, "deposit", j, "mint"),
                .amount = try decText(diag, a, dw, "deposit", j, "amount"),
                .value_usd = try num(diag, a, dw, "deposit", j, "value"),
            });
        }
    }

    var earn: std.ArrayList(EarnPosition) = .empty;
    const rows = jv.arr(jv.get(w, "earn")) orelse if (!have[1]) &.{} else return fail(diag, a, "the portfolio has no earn list", .{});
    for (rows, 0..) |row, i| {
        const ew: ?jv.Value = row;
        try earn.append(a, .{
            .vault = try addr(diag, a, ew, "earn position", i, "vault"),
            .mint = try addr(diag, a, ew, "earn position", i, "tokenMint"),
            .shares = try decText(diag, a, ew, "earn position", i, "shares"),
            .amount = try decText(diag, a, ew, "earn position", i, "amount"),
            .value_usd = try num(diag, a, ew, "earn position", i, "netValue"),
        });
    }

    var tickets: std.ArrayList(Ticket) = .empty;
    for (jv.arr(jv.get(w, "withdrawTickets")) orelse &.{}, 0..) |row, i| {
        const tw: ?jv.Value = row;
        const amount = jv.str(jv.get(tw, "amount"));
        if (amount) |x| if (!decimalText(x)) return fail(diag, a, "ticket {d}: amount isn't a decimal", .{i});
        try tickets.append(a, .{
            .ticket = try addr(diag, a, tw, "ticket", i, "ticket"),
            .reserve = try addr(diag, a, tw, "ticket", i, "reserve"),
            .vault = jv.str(jv.get(tw, "vault")),
            .mint = jv.str(jv.get(tw, "tokenMint")),
            .amount = amount,
        });
    }
    return .{ .lending = lending.items, .earn = earn.items, .tickets = tickets.items };
}

/// The portfolio's positions in the file's tokens, in base units, for the
/// allocator. Positions in other tokens are left to the status tool.
pub fn holdings(a: Allocator, pf: Portfolio, tokens: []const alloc.Token, diag: *Diag) ![]alloc.Holding {
    var out: std.ArrayList(alloc.Holding) = .empty;
    for (pf.lending) |d| {
        const tk = tokenOf(tokens, d.mint) orelse continue;
        const amount = parseAmount(d.amount, tk.decimals) catch return fail(diag, a, "deposit in {s}: amount {s} doesn't fit the token", .{ d.reserve, d.amount });
        try out.append(a, .{ .kind = .reserve, .address = d.reserve, .market = d.market, .mint = d.mint, .amount = amount });
    }
    for (pf.earn) |e| {
        const tk = tokenOf(tokens, e.mint) orelse continue;
        const amount = parseAmount(e.amount, tk.decimals) catch return fail(diag, a, "vault {s}: amount {s} doesn't fit the token", .{ e.vault, e.amount });
        try out.append(a, .{ .kind = .vault, .address = e.vault, .mint = e.mint, .amount = amount });
    }
    return out.items;
}

fn tokenOf(tokens: []const alloc.Token, mint: []const u8) ?alloc.Token {
    for (tokens) |tk| if (std.mem.eql(u8, tk.mint, mint)) return tk;
    return null;
}

/// A reserve as the allocator sees it. Kamino gives a reserve's current
/// APY only: the allocator says when it ranks by that.
pub fn reserveProduct(r: Reserve, market: []const u8) alloc.Product {
    return .{
        .kind = .reserve,
        .address = r.address,
        .market = market,
        .mint = r.mint,
        .name = r.symbol,
        .apy = r.supply_apy,
        .size_usd = r.supply_usd,
        .utilization = r.utilization,
    };
}

/// A vault as the allocator sees it.
pub fn vaultProduct(v: Vault, m: VaultMetrics) alloc.Product {
    var room: ?u64 = null;
    if (v.deposit_cap) |cap| {
        const aum = (m.tokens_available + m.tokens_invested) * std.math.pow(f64, 10, @floatFromInt(v.decimals));
        const used: u64 = if (aum >= 1.8e19) std.math.maxInt(u64) else @intFromFloat(@ceil(@max(aum, 0)));
        room = cap -| used;
    }
    return .{
        .kind = .vault,
        .address = v.address,
        .mint = v.mint,
        .name = v.name,
        .apy = m.apy,
        .apy_7d = m.apy_7d,
        .apy_30d = m.apy_30d,
        .size_usd = m.tvl_usd,
        .buffer = m.buffer,
        .perf_fee_bps = v.perf_fee_bps,
        .mgmt_fee_bps = v.mgmt_fee_bps,
        .deposit_room = room,
    };
}

/// The unsigned transaction in a /ktx answer, base64 as Kamino sent it,
/// once it is seen to be base64 of at most a packet (1232 bytes).
pub fn parseTransaction(a: Allocator, body: []const u8, diag: *Diag) ![]const u8 {
    const v = try json(diag, a, body);
    const tx = jv.str(jv.get(v, "transaction")) orelse return fail(diag, a, "the answer has no transaction", .{});
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(tx) catch return fail(diag, a, "the transaction isn't base64", .{});
    if (n == 0 or n > 1232) return fail(diag, a, "the transaction is {d} bytes: a transaction is 1 to 1232", .{n});
    var buf: [1232]u8 = undefined;
    dec.decode(buf[0..n], tx) catch return fail(diag, a, "the transaction isn't base64", .{});
    return tx;
}

// ---- requests ----

fn checkAddr(s: []const u8) !void {
    if (config.address(s) == null) return error.BadAddress;
}

pub fn reservesPath(a: Allocator, market: []const u8) ![]u8 {
    try checkAddr(market);
    return std.fmt.allocPrint(a, "/kamino-market/{s}/reserves/metrics?env=mainnet-beta", .{market});
}

pub const vaults_path = "/kvaults/vaults";

pub fn vaultMetricsPath(a: Allocator, vault: []const u8) ![]u8 {
    try checkAddr(vault);
    return std.fmt.allocPrint(a, "/kvaults/vaults/{s}/metrics", .{vault});
}

pub fn positionsPath(a: Allocator, wallet: []const u8) ![]u8 {
    try checkAddr(wallet);
    return std.fmt.allocPrint(a, "/kvaults/users/{s}/positions", .{wallet});
}

/// The portfolio's lending and earn sections; with `min_slot`, Kamino
/// waits (up to 10 s) until they include that slot.
pub fn portfolioPath(a: Allocator, wallet: []const u8, min_slot: ?u64) ![]u8 {
    try checkAddr(wallet);
    if (min_slot) |s| return std.fmt.allocPrint(a, "/portfolio/{s}?sections=lending,earn&minSlot={d}", .{ wallet, s });
    return std.fmt.allocPrint(a, "/portfolio/{s}?sections=lending,earn", .{wallet});
}

/// POST /ktx/klend/deposit or /ktx/klend/withdraw.
pub fn klendBody(a: Allocator, wallet: []const u8, market: []const u8, reserve: []const u8, amount_base: u64, decimals: u8) ![]u8 {
    try checkAddr(wallet);
    try checkAddr(market);
    try checkAddr(reserve);
    return std.json.Stringify.valueAlloc(a, .{ .wallet = wallet, .market = market, .reserve = reserve, .amount = try formatAmount(a, amount_base, decimals) }, .{});
}

/// POST /ktx/kvault/deposit; the shares stay in the wallet (skipFarm).
pub fn kvaultDepositBody(a: Allocator, wallet: []const u8, kvault: []const u8, amount_base: u64, decimals: u8) ![]u8 {
    try checkAddr(wallet);
    try checkAddr(kvault);
    return std.json.Stringify.valueAlloc(a, .{ .wallet = wallet, .kvault = kvault, .amount = try formatAmount(a, amount_base, decimals), .skipFarm = true }, .{});
}

/// POST /ktx/kvault/withdraw, with the shares to burn (see `sharesFor`).
pub fn kvaultWithdrawBody(a: Allocator, wallet: []const u8, kvault: []const u8, shares: []const u8) ![]u8 {
    try checkAddr(wallet);
    try checkAddr(kvault);
    if (!decimalText(shares) or shares[0] == '-' or (parseScaled(shares, 19) catch 0) == 0) return error.BadNumber;
    return std.json.Stringify.valueAlloc(a, .{ .wallet = wallet, .kvault = kvault, .amount = shares }, .{});
}

// ---- the client ----

pub const Error = error{
    /// Kamino couldn't be reached, or stopped answering.
    Unreachable,
    /// Kamino answered with a refusal: see `Client.refused`.
    Refused,
    /// The answer wasn't what its page describes: see `Client.why`.
    BadAnswer,
    BadRequest,
    OutOfMemory,
};

pub const Client = struct {
    hc: http.Client,
    /// Why the last call failed, in a sentence.
    why: []const u8 = "",
    refused: Refusal = .{},

    pub fn init(gpa: Allocator, io: Io, url: []const u8) !Client {
        const target = http.Target.parse(url) catch return error.BadUrl;
        var hc: http.Client = .init(gpa, io, target);
        hc.user_agent = "yieldmcp";
        return .{ .hc = hc };
    }

    pub fn deinit(c: *Client) void {
        c.hc.deinit();
    }

    fn call(c: *Client, a: Allocator, method: @FieldType(http.Request, "method"), path: []const u8, body: ?[]const u8) Error![]const u8 {
        c.why = "";
        c.refused = .{};
        const ans = http.fetch(&c.hc, a, .{ .method = method, .path = path, .body = body, .accept = "application/json", .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 } }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            c.why = try std.fmt.allocPrint(a, "Kamino's API couldn't be reached ({s})", .{@errorName(e)});
            return error.Unreachable;
        };
        if (ans.status == 200) return ans.body;
        c.refused = try refusal(a, ans.status, ans.body);
        c.why = try std.fmt.allocPrint(a, "Kamino refused ({d}{s}{s}): {s}", .{ ans.status, if (c.refused.code_text.len > 0) ", " else "", c.refused.code_text, c.refused.message });
        return error.Refused;
    }

    fn parsed(c: *Client, a: Allocator, comptime T: type, comptime f: anytype, body: []const u8) Error!T {
        var d: Diag = .{};
        return f(a, body, &d) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            c.why = try std.fmt.allocPrint(a, "Kamino's answer wasn't understood: {s}", .{d.what});
            return error.BadAnswer;
        };
    }

    pub fn reserves(c: *Client, a: Allocator, market: []const u8) Error![]Reserve {
        const path = reservesPath(a, market) catch return error.BadRequest;
        return c.parsed(a, []Reserve, parseReserves, try c.call(a, .GET, path, null));
    }

    pub fn vaults(c: *Client, a: Allocator) Error![]Vault {
        return c.parsed(a, []Vault, parseVaults, try c.call(a, .GET, vaults_path, null));
    }

    pub fn vaultMetrics(c: *Client, a: Allocator, vault: []const u8) Error!VaultMetrics {
        const path = vaultMetricsPath(a, vault) catch return error.BadRequest;
        return c.parsed(a, VaultMetrics, parseVaultMetrics, try c.call(a, .GET, path, null));
    }

    pub fn positions(c: *Client, a: Allocator, wallet: []const u8) Error![]VaultPosition {
        const path = positionsPath(a, wallet) catch return error.BadRequest;
        return c.parsed(a, []VaultPosition, parseUserPositions, try c.call(a, .GET, path, null));
    }

    pub fn portfolio(c: *Client, a: Allocator, wallet: []const u8, min_slot: ?u64) Error!Portfolio {
        const path = portfolioPath(a, wallet, min_slot) catch return error.BadRequest;
        return c.parsed(a, Portfolio, parsePortfolio, try c.call(a, .GET, path, null));
    }

    /// The unsigned transaction for a POST to /ktx/... with `body`.
    pub fn transaction(c: *Client, a: Allocator, path: []const u8, body: []const u8) Error![]const u8 {
        const known = [_][]const u8{ "/ktx/klend/deposit", "/ktx/klend/withdraw", "/ktx/kvault/deposit", "/ktx/kvault/withdraw" };
        for (known) |k| {
            if (std.mem.eql(u8, k, path)) break;
        } else return error.BadRequest;
        return c.parsed(a, []const u8, parseTransaction, try c.call(a, .POST, path, body));
    }
};

// ---- tests ----

const t = std.testing;

const usdc = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const main_market = "7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF";
// the example addresses of Kamino's API pages
const reserve_x = "D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59";
const vault_x = "HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E";
const wallet_x = "KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9";

test "decimals_exactly_in_base_units" {
    try t.expectEqual(@as(u64, 1_234_500), try parseAmount("1.2345", 6));
    try t.expectEqual(@as(u64, 1_234_567), try parseAmount("1.2345678", 6)); // truncated, never rounded up
    try t.expectEqual(@as(u64, 100), try parseAmount("1e-4", 6));
    try t.expectEqual(@as(u64, 0), try parseAmount("1e-9", 6));
    try t.expectEqual(@as(u64, 2_500_000_000), try parseAmount("2.5E3", 6));
    try t.expectEqual(@as(u64, 0), try parseAmount("0", 6));
    try t.expectEqual(@as(u64, 7), try parseAmount(".000007", 6));
    try t.expectEqual(@as(u64, std.math.maxInt(u64)), try parseAmount("18446744073709551615", 0));
    try t.expectError(error.BadNumber, parseAmount("18446744073709551616", 0));
    for ([_][]const u8{ "", "-1", "1.2.3", "abc", "1e", "NaN", "Infinity", " 1", "1,5", "0x10", "1e9999" }) |s|
        try t.expectError(error.BadNumber, parseAmount(s, 6));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("0.1234", try formatAmount(a, 123_400, 6));
    try t.expectEqualStrings("12", try formatAmount(a, 12_000_000_000, 9));
    try t.expectError(error.ZeroAmount, formatAmount(a, 0, 6));
}

test "shares_for_a_token_amount" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 1.05 tokens a share: 10.5 USDC is 10 shares
    try t.expectEqualStrings("10", try sharesFor(a, 10_500_000, 6, "1.05", "100", 6));
    // never more than held
    try t.expectEqualStrings("3.5", try sharesFor(a, 10_500_000, 6, "1.05", "3.5", 6));
    // rounded down: 1 USDC at 1.03 is 0.970873... shares
    try t.expectEqualStrings("0.970873", try sharesFor(a, 1_000_000, 6, "1.03", "100", 6));
    try t.expectError(error.BadNumber, sharesFor(a, 1, 6, "0", "1", 6));
    try t.expectError(error.BadNumber, sharesFor(a, 1, 6, "x", "1", 6));
    try t.expectError(error.ZeroAmount, sharesFor(a, 1_000_000, 6, "1.0", "0", 6));
}

// The fields of https://docs.kamino.com/build/api-reference/borrow/market-data/market-reserves-metrics.md
test "the_reserves_of_a_market" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const body =
        \\[{"reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","liquidityToken":"USDC","liquidityTokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
        \\  "maxLtv":"0.8","borrowApy":"0.05450988511483601","supplyApy":"0.038266801210808055","totalSupply":"1000000.5","totalBorrow":"750000.375",
        \\  "totalBorrowUsd":"750000","totalSupplyUsd":"1000000"},
        \\ {"reserve":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","liquidityToken":"X","liquidityTokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
        \\  "maxLtv":"0","borrowApy":"0","supplyApy":"-0.5","totalSupply":"0","totalBorrow":"0","totalBorrowUsd":"0","totalSupplyUsd":"0"}]
    ;
    const rs = try parseReserves(a, body, &d);
    try t.expectEqual(@as(usize, 2), rs.len);
    try t.expectEqualStrings(reserve_x, rs[0].address);
    try t.expectEqualStrings("USDC", rs[0].symbol);
    try t.expectApproxEqAbs(@as(f64, 0.038266801210808055), rs[0].supply_apy, 1e-15);
    try t.expectApproxEqAbs(@as(f64, 0.75), rs[0].utilization, 1e-12);
    try t.expectEqual(@as(f64, 1), rs[1].utilization);
    try t.expectEqual(@as(f64, -0.5), rs[1].supply_apy);
    const p = reserveProduct(rs[0], main_market);
    try t.expect(p.kind == .reserve and p.apy_30d == null);
    try t.expectEqualStrings(main_market, p.market);
    try t.expectEqual(@as(f64, 1000000), p.size_usd);
    // what isn't understood
    for ([_][]const u8{
        "{}",
        "not json",
        "[{\"reserve\":\"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59\"}]",
        \\[{"reserve":"nope","liquidityToken":"USDC","liquidityTokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","maxLtv":"0.8","borrowApy":"0","supplyApy":"0","totalSupply":"1","totalBorrow":"0","totalBorrowUsd":"0","totalSupplyUsd":"0"}]
        ,
        \\[{"reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","liquidityToken":"USDC","liquidityTokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","maxLtv":"0.8","borrowApy":"0","supplyApy":"lots","totalSupply":"1","totalBorrow":"0","totalBorrowUsd":"0","totalSupplyUsd":"0"}]
        ,
        \\[{"reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","liquidityToken":"USDC","liquidityTokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","maxLtv":"0.8","borrowApy":"0","supplyApy":null,"totalSupply":"1","totalBorrow":"0","totalBorrowUsd":"0","totalSupplyUsd":"0"}]
        ,
    }) |bad| try t.expectError(error.BadAnswer, parseReserves(a, bad, &d));
    try t.expect(std.mem.indexOf(u8, d.what, "supplyApy") != null);
}

// The fields of https://docs.kamino.com/build/api-reference/earn/vault-data/vaults-list.md
// and https://docs.kamino.com/build/api-reference/earn/vault-data/vault-metrics.md
test "vaults_and_their_metrics" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const vs = try parseVaults(a, try std.fmt.allocPrint(a,
        \\[{{"address":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","programId":"{s}","state":{{
        \\  "tokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","tokenMintDecimals":6,"sharesMint":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59",
        \\  "sharesMintDecimals":6,"tokenAvailable":"1500000","sharesIssued":"90000000","performanceFeeBps":1000,"managementFeeBps":50,
        \\  "name":"USDC Prime","depositCap":"200000000000000","vaultAllocationStrategy":[
        \\    {{"reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","targetAllocationWeight":100}},
        \\    {{"reserve":"11111111111111111111111111111111","targetAllocationWeight":0}}]}}}},
        \\ {{"address":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","programId":"{s}","state":{{}}}}]
    , .{ kvault_program, "KLend2g3cP87fffoy8q1mQqGKjrxjC8boSyAYavgmjD" }), &d);
    // the second is another program's: left out
    try t.expectEqual(@as(usize, 1), vs.len);
    const v = vs[0];
    try t.expectEqualStrings(vault_x, v.address);
    try t.expectEqual(@as(u8, 6), v.decimals);
    try t.expectEqual(@as(u32, 1000), v.perf_fee_bps);
    try t.expectEqual(@as(u64, 200_000_000_000_000), v.deposit_cap.?);
    try t.expectEqual(@as(usize, 1), v.reserves.len);
    try t.expectEqualStrings("USDC Prime", v.name);
    // an uncapped vault
    const un = try parseVaults(a, try std.mem.replaceOwned(u8, a, try std.fmt.allocPrint(a,
        \\[{{"address":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","programId":"{s}","state":{{"tokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","tokenMintDecimals":6,"sharesMint":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","sharesMintDecimals":6,"tokenAvailable":"0","sharesIssued":"0","performanceFeeBps":0,"managementFeeBps":0,"name":"x","depositCap":"CAP","vaultAllocationStrategy":[]}}}}]
    , .{kvault_program}), "CAP", "18446744073709551615"), &d);
    try t.expect(un[0].deposit_cap == null);
    // a fee above 100%, or a missing field, isn't understood
    try t.expectError(error.BadAnswer, parseVaults(a, try std.fmt.allocPrint(a, "[{{\"address\":\"{s}\",\"programId\":\"{s}\",\"state\":{{}}}}]", .{ vault_x, kvault_program }), &d));
    try t.expect(std.mem.indexOf(u8, d.what, "depositCap") != null or std.mem.indexOf(u8, d.what, "missing") != null);

    const m = try parseVaultMetrics(a,
        \\{"apy":"0.081","apy24h":"0.08","apy7d":"0.079","apy30d":null,"tvlUsd":"60000000","tokensAvailable":"3000000","tokensInvested":"57000000",
        \\ "tokensAvailableUsd":"3000000","tokensInvestedUsd":"57000000","sharePrice":"1.0712","tokensPerShare":"1.071234567891","tokenPrice":"0.9999"}
    , &d);
    try t.expectEqual(@as(f64, 0.05), m.buffer);
    try t.expect(m.apy_30d == null);
    try t.expectEqual(@as(f64, 0.079), m.apy_7d.?);
    try t.expectEqualStrings("1.071234567891", m.tokens_per_share);
    const p = vaultProduct(v, m);
    try t.expect(p.kind == .vault and p.perf_fee_bps == 1000);
    // the cap is 200M tokens, 60M in it: 140M left
    try t.expectEqual(@as(u64, 140_000_000_000_000), p.deposit_room.?);
    // without tvlUsd: the two halves
    const m2 = try parseVaultMetrics(a, "{\"apy\":\"0.05\",\"tokensAvailable\":\"1\",\"tokensInvested\":\"3\",\"tokensAvailableUsd\":\"1\",\"tokensInvestedUsd\":\"3\",\"sharePrice\":\"1\",\"tokensPerShare\":\"1\",\"tokenPrice\":\"1\"}", &d);
    try t.expectEqual(@as(f64, 4), m2.tvl_usd);
    try t.expectError(error.BadAnswer, parseVaultMetrics(a, "{\"apy\":\"0.05\"}", &d));
    try t.expectError(error.BadAnswer, parseVaultMetrics(a, "[]", &d));
}

// The fields of https://docs.kamino.com/build/api-reference/earn/user-data/user-positions.md
test "a_wallets_vault_shares" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const ps = try parseUserPositions(a,
        \\[{"vaultAddress":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","stakedShares":"0","unstakedShares":"12.5","totalShares":"12.5","queued":null}]
    , &d);
    try t.expectEqualStrings("12.5", ps[0].total_shares);
    try t.expectError(error.BadAnswer, parseUserPositions(a, "[{\"vaultAddress\":\"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E\",\"stakedShares\":\"0\",\"unstakedShares\":\"1\"}]", &d));
    try t.expectError(error.BadAnswer, parseUserPositions(a, "[{\"vaultAddress\":\"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E\",\"stakedShares\":\"0\",\"unstakedShares\":\"1\",\"totalShares\":\"-1\"}]", &d));
}

const portfolio_ok =
    \\{"timestamp":"2026-12-17T10:00:00Z",
    \\ "sections":{"lending":{"indexed":true,"positionsRefreshedOn":null,"pricesRefreshedOn":null,"appliedSlot":1,"errors":[]},
    \\             "earn":{"indexed":true,"positionsRefreshedOn":null,"pricesRefreshedOn":null,"appliedSlot":1,"errors":[]},
    \\             "withdrawTickets":{"indexed":true,"errors":[]}},
    \\ "lending":[{"obligation":"KLend2g3cP87fffoy8q1mQqGKjrxjC8boSyAYavgmjD","market":"7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF","tag":"Vanilla",
    \\   "netValue":"100.5","totalDepositValue":"100.5","totalBorrowValue":"0","ltv":"0","maxLtv":"0.8","liquidationLtv":"0.85","leverage":"1",
    \\   "deposits":[{"mint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","symbol":"USDC","amount":"100.512345","value":"100.5","price":"1","reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59"}],
    \\   "borrows":[]}],
    \\ "multiply":[],"leverage":[],"liquidity":[],"privateCredit":[],"staking":[],
    \\ "earn":[{"vault":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","tokenMint":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v","symbol":"USDC","name":"USDC Prime",
    \\   "netValue":"52.1","shares":"50","amount":"52.1"}],
    \\ "withdrawTickets":[{"ticket":"KvauGMspG5k6rtzrqqn7WNn3oZdyKqLKwK2XWQ8FLjd","reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","tokenMint":null,"symbol":null,
    \\   "vault":null,"vaultName":null,"product":null,"collateralAmount":"5","amount":null,"netValue":null,"apy":null,"invalid":false,"createdOn":"2026-12-16T00:00:00Z"}]}
;

// The fields of https://docs.kamino.com/build/developers/portfolio/response.md
test "what_the_wallet_holds" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const pf = try parsePortfolio(a, portfolio_ok, &d);
    try t.expectEqual(@as(usize, 1), pf.lending.len);
    try t.expectEqualStrings(reserve_x, pf.lending[0].reserve);
    try t.expectEqualStrings(main_market, pf.lending[0].market);
    try t.expectEqualStrings("100.512345", pf.lending[0].amount);
    try t.expectEqualStrings(vault_x, pf.earn[0].vault);
    try t.expectEqual(@as(usize, 1), pf.tickets.len);
    try t.expect(pf.tickets[0].vault == null and pf.tickets[0].amount == null);

    const toks = [_]alloc.Token{.{ .mint = usdc, .decimals = 6, .price_usd = 1, .free = 0 }};
    const hs = try holdings(a, pf, &toks, &d);
    try t.expectEqual(@as(usize, 2), hs.len);
    try t.expectEqual(@as(u64, 100_512_345), hs[0].amount);
    try t.expect(hs[0].kind == .reserve and hs[1].kind == .vault);
    try t.expectEqual(@as(u64, 52_100_000), hs[1].amount);
    // a token the file doesn't name isn't the allocator's
    try t.expectEqual(@as(usize, 0), (try holdings(a, pf, &.{}, &d)).len);

    // a section with nothing for the wallet may leave its list out
    const empty = try parsePortfolio(a,
        \\{"sections":{"lending":{"indexed":false,"errors":[]},"earn":{"indexed":false,"errors":[]}}}
    , &d);
    try t.expectEqual(@as(usize, 0), empty.lending.len + empty.earn.len);
}

test "a_portfolio_not_understood_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const cases = [_]struct { from: []const u8, to: []const u8, says: []const u8 }{
        // Kamino says a section is incomplete
        .{ .from = "\"earn\":{\"indexed\":true,\"positionsRefreshedOn\":null,\"pricesRefreshedOn\":null,\"appliedSlot\":1,\"errors\":[]}", .to = "\"earn\":{\"indexed\":true,\"errors\":[{\"code\":\"earn-unavailable\"}]}", .says = "incomplete" },
        // a loan
        .{ .from = "\"borrows\":[]", .to = "\"borrows\":[{\"mint\":\"x\"}]", .says = "never borrows" },
        // a missing amount is not a zero
        .{ .from = "\"amount\":\"100.512345\",", .to = "", .says = "amount is missing" },
        .{ .from = "\"amount\":\"52.1\"", .to = "\"amount\":null", .says = "amount is missing" },
        .{ .from = "\"netValue\":\"52.1\",", .to = "\"netValue\":\"a lot\",", .says = "netValue" },
        // an indexed section without its list
        .{ .from = "\"earn\":[{", .to = "\"earned\":[{", .says = "no earn list" },
        .{ .from = "\"sections\":{", .to = "\"parts\":{", .says = "no sections" },
        .{ .from = "\"reserve\":\"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59\"}]", .to = "\"reserve\":\"D6q6\"}]", .says = "isn't an address" },
    };
    for (cases) |c| {
        const body = try std.mem.replaceOwned(u8, a, portfolio_ok, c.from, c.to);
        try t.expect(!std.mem.eql(u8, body, portfolio_ok));
        try t.expectError(error.BadAnswer, parsePortfolio(a, body, &d));
        if (std.mem.indexOf(u8, d.what, c.says) == null) {
            std.debug.print("{s}: said {s}\n", .{ c.says, d.what });
            return error.TestUnexpectedResult;
        }
    }
    try t.expectError(error.BadAnswer, parsePortfolio(a, "[]", &d));
    try t.expectError(error.BadAnswer, parsePortfolio(a, "", &d));
    // an amount that doesn't fit the token's decimals isn't guessed at
    const toks = [_]alloc.Token{.{ .mint = usdc, .decimals = 6, .price_usd = 1, .free = 0 }};
    const huge = try parsePortfolio(a, try std.mem.replaceOwned(u8, a, portfolio_ok, "\"100.512345\"", "\"99999999999999999999\""), &d);
    try t.expectError(error.BadAnswer, holdings(a, huge, &toks, &d));
}

test "requests_to_build_a_transaction" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings(
        \\{"wallet":"KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9","market":"7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF","reserve":"D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59","amount":"0.1234"}
    , try klendBody(a, wallet_x, main_market, reserve_x, 123_400, 6));
    try t.expectEqualStrings(
        \\{"wallet":"KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9","kvault":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","amount":"1.5","skipFarm":true}
    , try kvaultDepositBody(a, wallet_x, vault_x, 1_500_000_000, 9));
    try t.expectEqualStrings(
        \\{"wallet":"KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9","kvault":"HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E","amount":"10.25"}
    , try kvaultWithdrawBody(a, wallet_x, vault_x, "10.25"));
    try t.expectError(error.BadAddress, klendBody(a, "not\"an\",address", main_market, reserve_x, 1, 6));
    try t.expectError(error.ZeroAmount, klendBody(a, wallet_x, main_market, reserve_x, 0, 6));
    try t.expectError(error.BadNumber, kvaultWithdrawBody(a, wallet_x, vault_x, "0"));
    try t.expectError(error.BadNumber, kvaultWithdrawBody(a, wallet_x, vault_x, "1\",\"x\":\"2"));
    try t.expectEqualStrings("/kamino-market/7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF/reserves/metrics?env=mainnet-beta", try reservesPath(a, main_market));
    try t.expectEqualStrings("/portfolio/KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9?sections=lending,earn&minSlot=42", try portfolioPath(a, wallet_x, 42));
    try t.expectEqualStrings("/kvaults/vaults/HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E/metrics", try vaultMetricsPath(a, vault_x));
    try t.expectEqualStrings("/kvaults/users/KUMtRazMP7vwvc2kthnGZ9Cq6ZsGRiYC97snMYepNx9/positions", try positionsPath(a, wallet_x));
    try t.expectError(error.BadAddress, reservesPath(a, "../../x"));
}

// The answer's example of https://docs.kamino.com/build/api-reference/borrow/actions/deposit/klend-deposit.md
test "the_transaction_in_an_answer" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const example = "AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAQAEB4U90z775Z0G20Lzbx64AwbcGsJTUS+D6M2d1yQDvRL+MXyh2DY6ZPXvcFUmkblzqU7UrFcH4BAOPAPQXUWHKZS66KvlDTwMypF/H+icat/xVYNA0OvZ+RMaheXL0QJajAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD9ps6fZhmN2HDYqYbzBnXEb4Pi9Sg0h5UvXVBWPj73qMlyWPTiSJ8bs9ECkUjg2DC1oTmdr/EIQEjnvY2+n4WQTZCvHbiTnsNf+U2WQNV9zDJ5S7Phu2b9OuhJqE3NuUsuvLnkdJfjUAGox8/57aeYKvmQtCaruy3qoGNzwovloCBQYAAQAHAxEBAQYRAAsIDw0HAgEQEREEBgoJDgwQ8iPGiVLh8rYA4fUFAAAAAAGC6dRmw0Z9LrKw2cy+tHvb9JXuHBu0d9Dar60DX6fr5AUFLxMJAQYVBAsCBwM=";
    const body = try std.fmt.allocPrint(a, "{{\"transaction\":\"{s}\"}}", .{example});
    try t.expectEqualStrings(example, try parseTransaction(a, body, &d));
    try t.expectError(error.BadAnswer, parseTransaction(a, "{\"transaction\":\"not base64!\"}", &d));
    try t.expectError(error.BadAnswer, parseTransaction(a, "{\"transaction\":\"\"}", &d));
    try t.expectError(error.BadAnswer, parseTransaction(a, "{}", &d));
    const big = try a.alloc(u8, 1700);
    @memset(big, 'A');
    try t.expectError(error.BadAnswer, parseTransaction(a, try std.fmt.allocPrint(a, "{{\"transaction\":\"{s}\"}}", .{big}), &d));
}

// The error answer of the /ktx pages: {statusCode, message, error, code}.
test "a_refusal_with_its_code_and_cleaned_text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try refusal(a, 400, "{\"statusCode\":400,\"message\":\"Oracle\\nprice\\u0007 is stale\",\"error\":\"Bad Request\",\"code\":\"ORACLE_CIRCUIT_BREAKER\"}");
    try t.expect(r.code == .oracle_circuit_breaker and r.code.isOracle());
    try t.expectEqualStrings("Oracleprice is stale", r.message);
    try t.expectEqualStrings("ORACLE_CIRCUIT_BREAKER", r.code_text);
    for ([_]struct { []const u8, Code }{
        .{ "ORACLE_PRICE_UNAVAILABLE", .oracle_price_unavailable },
        .{ "ORACLE_PRICE_FETCH_FAILED", .oracle_price_fetch_failed },
        .{ "TRANSACTION_SIZE_ERROR", .transaction_size_error },
        .{ "KLEND_RESERVE_NOT_FOUND", .klend_reserve_not_found },
        .{ "KVAULT_NOT_FOUND", .kvault_not_found },
        .{ "KLEND_MARKET_NOT_FOUND", .klend_market_not_found },
        .{ "KLEND_OBLIGATION_NOT_FOUND", .klend_obligation_not_found },
        .{ "DECIMAL_TO_LAMPORTS_OVERFLOW", .decimal_to_lamports_overflow },
        .{ "SOMETHING_NEW", .other },
        .{ "NONE", .other },
        .{ "", .none },
    }) |c| try t.expectEqual(c[1], codeOf(c[0]));
    try t.expect(!codeOf("KVAULT_NOT_FOUND").isOracle());
    // long text is cut to 200 bytes at a whole character
    const long = try a.alloc(u8, 199);
    @memset(long, 'x');
    const r2 = try refusal(a, 503, try std.fmt.allocPrint(a, "{{\"message\":\"{s}\u{e9}\u{e9}\"}}", .{long}));
    try t.expectEqual(@as(usize, 199), r2.message.len);
    try t.expect(r2.code == .none);
    // other shapes: a 500's error, a 404's metadata, not JSON at all
    try t.expectEqualStrings("An internal error occurred", (try refusal(a, 500, "{\"error\":\"An internal error occurred\"}")).message);
    try t.expectEqualStrings("Account could not be found", (try refusal(a, 404, "{\"metadata\":\"Account could not be found\"}")).message);
    try t.expectEqualStrings("<html>busy</html>", (try refusal(a, 502, "<html>busy</html>\r\n")).message);
    // bytes that aren't UTF-8 keep their ASCII only
    try t.expectEqualStrings("ab", try clean(a, "a\xffb", 200));
}

test "the_client_refuses_a_path_it_doesnt_know_without_sending" {
    var c = try Client.init(t.allocator, t.io, "http://127.0.0.1:9");
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.BadRequest, c.transaction(arena.allocator(), "/ktx/klend/borrow", "{}"));
    try t.expectError(error.BadRequest, c.reserves(arena.allocator(), "../x"));
}
