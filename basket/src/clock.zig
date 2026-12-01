//! New York time from a Unix time, with the US daylight-saving rule
//! (second Sunday of March to first Sunday of November). Market holidays
//! are not known here.
const std = @import("std");

pub const Et = struct {
    /// 0 is Monday, 6 is Sunday.
    weekday: u8,
    hour: u8,
    /// Days since 1970-01-01, in New York.
    day: i64,
};

pub fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Date = struct { y: i64, m: i64, d: i64 };

pub fn civil(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = doy - @divFloor(153 * mp + 2, 5) + 1 };
}

fn yearOf(days: i64) i64 {
    return civil(days).y;
}

/// The UTC date of `ts`, as 2026-12-01.
pub fn dateText(a: std.mem.Allocator, ts: i64) ![]u8 {
    const c = civil(@divFloor(ts, 86400));
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(c.y)), @as(u64, @intCast(c.m)), @as(u64, @intCast(c.d)) });
}

fn weekdayOf(days: i64) u8 {
    return @intCast(@mod(days + 3, 7));
}

/// The day number of the `n`th Sunday (1 is the first) of a month.
fn sunday(y: i64, m: i64, n: i64) i64 {
    const first = daysFromCivil(y, m, 1);
    return first + @mod(6 - @as(i64, weekdayOf(first)), 7) + 7 * (n - 1);
}

/// Hours New York is behind UTC at `ts`: 4 in summer, 5 in winter.
pub fn offsetHours(ts: i64) i64 {
    const y = yearOf(@divFloor(ts, 86400));
    const start = sunday(y, 3, 2) * 86400 + 7 * 3600; // 02:00 EST
    const end = sunday(y, 11, 1) * 86400 + 6 * 3600; // 02:00 EDT
    return if (ts >= start and ts < end) 4 else 5;
}

pub fn et(ts: i64) Et {
    const local = ts - offsetHours(ts) * 3600;
    const day = @divFloor(local, 86400);
    return .{ .weekday = weekdayOf(day), .hour = @intCast(@divFloor(@mod(local, 86400), 3600)), .day = day };
}

const testing = std.testing;

test "new_york_time_follows_daylight_saving" {
    // 2026-07-01 14:00 UTC is 10:00 in New York (a Wednesday).
    const summer = et(daysFromCivil(2026, 7, 1) * 86400 + 14 * 3600);
    try testing.expectEqual(@as(u8, 10), summer.hour);
    try testing.expectEqual(@as(u8, 2), summer.weekday);
    // 2026-12-01 14:00 UTC is 09:00 (a Tuesday).
    const winter = et(daysFromCivil(2026, 12, 1) * 86400 + 14 * 3600);
    try testing.expectEqual(@as(u8, 9), winter.hour);
    try testing.expectEqual(@as(u8, 1), winter.weekday);
    // The change itself: 2026-03-08 06:59 UTC is still winter, 07:00 is summer.
    const change = daysFromCivil(2026, 3, 8) * 86400 + 7 * 3600;
    try testing.expectEqual(@as(i64, 5), offsetHours(change - 1));
    try testing.expectEqual(@as(i64, 4), offsetHours(change));
    // And back: 2026-11-01 06:00 UTC.
    const back = daysFromCivil(2026, 11, 1) * 86400 + 6 * 3600;
    try testing.expectEqual(@as(i64, 4), offsetHours(back - 1));
    try testing.expectEqual(@as(i64, 5), offsetHours(back));
}

test "a_sunday_evening_in_utc_is_still_sunday_in_new_york" {
    // 2026-11-29 is a Sunday.
    const e = et(daysFromCivil(2026, 11, 29) * 86400 + 23 * 3600);
    try testing.expectEqual(@as(u8, 6), e.weekday);
    try testing.expectEqual(@as(u8, 18), e.hour);
}
