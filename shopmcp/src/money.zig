//! Amounts of money in a currency's minor units, exchange rates, and the
//! conversion between them. Integers all the way: no float touches money.
const std = @import("std");
const Io = std.Io;

/// The currencies shopmcp takes, with their number of decimals (ISO
/// 4217's exponent). The list keygate and spendmcp take, plus CNY, which
/// AliExpress prices may be in.
const currencies = [_]struct { code: *const [3]u8, decimals: u8 }{
    .{ .code = "EUR", .decimals = 2 }, .{ .code = "USD", .decimals = 2 },
    .{ .code = "GBP", .decimals = 2 }, .{ .code = "PLN", .decimals = 2 },
    .{ .code = "CHF", .decimals = 2 }, .{ .code = "CZK", .decimals = 2 },
    .{ .code = "SEK", .decimals = 2 }, .{ .code = "NOK", .decimals = 2 },
    .{ .code = "DKK", .decimals = 2 }, .{ .code = "HUF", .decimals = 2 },
    .{ .code = "RON", .decimals = 2 }, .{ .code = "BGN", .decimals = 2 },
    .{ .code = "JPY", .decimals = 0 }, .{ .code = "CAD", .decimals = 2 },
    .{ .code = "AUD", .decimals = 2 }, .{ .code = "CNY", .decimals = 2 },
};

pub const currency_list = "EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD, CNY";

/// The currency's decimals; null for one shopmcp doesn't take.
pub fn decimals(currency: [3]u8) ?u8 {
    for (currencies) |c| if (std.mem.eql(u8, c.code, &currency)) return c.decimals;
    return null;
}

/// A currency code from text: three capital letters shopmcp takes.
pub fn code(text: []const u8) ?[3]u8 {
    if (text.len != 3) return null;
    const c = text[0..3].*;
    return if (decimals(c) != null) c else null;
}

/// "42", "42.5", "42.50" in `currency`'s minor units; "0" too when
/// `zero_ok`. Null for anything else: a sign, spaces, an exponent, a
/// comma, more decimals than the currency has, more than a u64 holds.
pub fn parseAmount(text: []const u8, currency: [3]u8, zero_ok: bool) ?u64 {
    const places = decimals(currency) orelse return null;
    const n = parseDecimal(text, places) orelse return null;
    return if (n == 0 and !zero_ok) null else n;
}

/// `text` as a whole number of 10^-`places`: "4.2611" with 6 places is
/// 4261100. Null for a sign, spaces, an exponent, a comma, too many
/// decimals or an overflow.
pub fn parseDecimal(text: []const u8, places: u8) ?u64 {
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
    return n;
}

/// An exchange rate: how many units of the project's currency one unit of
/// another costs, in millionths ("4.2611" is 4261100). Above zero, at most
/// 6 decimals, at most 1000000.
pub fn parseRate(text: []const u8) ?u64 {
    const n = parseDecimal(text, 6) orelse return null;
    if (n == 0 or n > 1_000_000 * 1_000_000) return null;
    return n;
}

/// `minor` with `places` decimals: "42.00", "4200" (JPY).
pub fn fmtAmount(buf: *[40]u8, minor: u64, places: u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    const p = std.math.powi(u64, 10, places) catch unreachable;
    w.print("{d}", .{minor / p}) catch unreachable;
    if (places > 0) w.print(".{d:0>[1]}", .{ minor % p, places }) catch unreachable;
    return w.buffered();
}

/// `minor` of a currency with `from` decimals, at `rate_micro` (units of
/// the other per unit, in millionths), in the minor units of a currency
/// with `to` decimals, rounded half up. Saturates instead of overflowing.
pub fn convert(minor: u64, from: u8, rate_micro: u64, to: u8) u64 {
    const num: u256 = @as(u256, minor) * rate_micro * (std.math.powi(u256, 10, to) catch unreachable);
    const den: u256 = (std.math.powi(u256, 10, from) catch unreachable);
    const q = (num * 2 + den * 1_000_000) / (den * 1_000_000 * 2);
    return if (q > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(q);
}

/// `minor` × `percent` / 100, rounded half up.
/// `minor` with `percent` taken back out (a price with 23% VAT, without
/// it), rounded half up.
pub fn withoutPercent(minor: u64, percent: u64) u64 {
    const den: u128 = 100 + @as(u128, percent);
    return @intCast((@as(u128, minor) * 200 + den) / (den * 2));
}

pub fn percentOf(minor: u64, percent: u64) u64 {
    const q = (@as(u128, minor) * percent * 2 + 100) / 200;
    return if (q > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(q);
}

const t = std.testing;

fn c3(s: *const [3]u8) [3]u8 {
    return s.*;
}

test "amounts_in_minor_units_and_only_plain_decimals" {
    try t.expectEqual(@as(?u64, 12999), parseAmount("129.99", c3("PLN"), false));
    try t.expectEqual(@as(?u64, 12950), parseAmount("129.5", c3("PLN"), false));
    try t.expectEqual(@as(?u64, 500), parseAmount("500", c3("JPY"), false));
    try t.expectEqual(@as(?u64, 0), parseAmount("0", c3("EUR"), true));
    for ([_][]const u8{ "0", "-1", "1,50", "1.555", "1e3", " 1", "", ".5", "5.", "1.2.3" }) |bad| {
        try t.expect(parseAmount(bad, c3("EUR"), false) == null);
    }
    try t.expect(parseAmount("5.5", c3("JPY"), false) == null);
    try t.expect(parseAmount("5", c3("XXX"), false) == null);
    try t.expect(parseAmount("99999999999999999999999", c3("EUR"), false) == null);
    var buf: [40]u8 = undefined;
    try t.expectEqualStrings("129.99", fmtAmount(&buf, 12999, 2));
    try t.expectEqualStrings("0.05", fmtAmount(&buf, 5, 2));
    try t.expectEqualStrings("500", fmtAmount(&buf, 500, 0));
}

test "audit_a_percent_taken_back_out" {
    try std.testing.expectEqual(@as(u64, 13821), withoutPercent(17000, 23));
    try std.testing.expectEqual(@as(u64, 100), withoutPercent(123, 23));
    try std.testing.expectEqual(@as(u64, 0), withoutPercent(0, 23));
    // no overflow at the top
    try std.testing.expect(withoutPercent(std.math.maxInt(u64), 23) < std.math.maxInt(u64));
}

test "rates_and_conversion_round_half_up" {
    try t.expectEqual(@as(?u64, 4_261_100), parseRate("4.2611"));
    try t.expectEqual(@as(?u64, 1_000_000), parseRate("1"));
    try t.expect(parseRate("0") == null);
    try t.expect(parseRate("4.12345678") == null);
    try t.expect(parseRate("-4") == null);
    // 10.00 EUR at 4.2611 PLN: 42.611 PLN, rounded to 42.61
    try t.expectEqual(@as(u64, 4261), convert(1000, 2, 4_261_100, 2));
    // 1.00 EUR at 4.2615: 4.2615 → 4.26 (half of a grosz rounds up only from 0.005)
    try t.expectEqual(@as(u64, 426), convert(100, 2, 4_261_500, 2));
    try t.expectEqual(@as(u64, 427), convert(100, 2, 4_265_000, 2));
    // 500 JPY at 0.0265 PLN: 13.25 PLN
    try t.expectEqual(@as(u64, 1325), convert(500, 0, 26_500, 2));
    // the same currency: rate 1
    try t.expectEqual(@as(u64, 12999), convert(12999, 2, 1_000_000, 2));
    try t.expectEqual(@as(u64, 2300), percentOf(10000, 23));
    try t.expectEqual(@as(u64, 3), percentOf(11, 23)); // 2.53 → 3
}
