//! Sunrise, sunset, dawn and dusk of a place on a day (pure), for opening
//! hours that follow the sun: NOAA's general solar position formulas
//! (the spec's section 7.5), good to a minute or two.
const std = @import("std");

pub const Events = struct { dawn: ?i64, sunrise: ?i64, sunset: ?i64, dusk: ?i64 }; // Unix seconds; null: none that day

/// The sun's centre this far below the zenith: sunrise and sunset with
/// refraction and the sun's radius; dawn and dusk at civil twilight.
const zenith_rise = 90.833;
const zenith_civil = 96.0;

/// NOAA's general solar position formulas (section 7.5). `day` is the
/// place's local date (days since 1970). Each event is day * 86400 +
/// its minutes * 60, the minutes not wrapped: below 0 or above 1440
/// far east or west of Greenwich.
pub fn events(lat: f64, lon: f64, day: i64) Events {
    const rad = std.math.pi / 180.0;
    const n: f64 = @floatFromInt(dayOfYear(day));
    const g = 2.0 * std.math.pi / 365.0 * (n - 1.0);
    const eqtime = 229.18 * (0.000075 + 0.001868 * @cos(g) - 0.032077 * @sin(g) - 0.014615 * @cos(2 * g) - 0.040849 * @sin(2 * g));
    const decl = 0.006918 - 0.399912 * @cos(g) + 0.070257 * @sin(g) - 0.006758 * @cos(2 * g) + 0.000907 * @sin(2 * g) - 0.002697 * @cos(3 * g) + 0.00148 * @sin(3 * g);
    const phi = lat * rad;
    const rise = hourAngle(phi, decl, zenith_rise * rad);
    const civil = hourAngle(phi, decl, zenith_civil * rad);
    return .{
        .dawn = if (civil) |ha| instant(day, 720 - 4 * (lon + ha) - eqtime) else null,
        .sunrise = if (rise) |ha| instant(day, 720 - 4 * (lon + ha) - eqtime) else null,
        .sunset = if (rise) |ha| instant(day, 720 - 4 * (lon - ha) - eqtime) else null,
        .dusk = if (civil) |ha| instant(day, 720 - 4 * (lon - ha) - eqtime) else null,
    };
}

/// The hour angle in degrees of the sun at `zenith` (radians); null when
/// the sun doesn't reach it that day (polar day or night).
fn hourAngle(phi: f64, decl: f64, zenith: f64) ?f64 {
    const x = @cos(zenith) / (@cos(phi) * @cos(decl)) - @tan(phi) * @tan(decl);
    if (!(x >= -1.0 and x <= 1.0)) return null;
    return std.math.acos(x) * 180.0 / std.math.pi;
}

/// day * 86400 plus the minutes after UTC midnight, to the second.
fn instant(day: i64, minutes: f64) i64 {
    return day * 86400 + @as(i64, @intFromFloat(@round(minutes * 60.0)));
}

/// 1 for the first of January (days since 1970, any sign).
fn dayOfYear(day: i64) i64 {
    // H. Hinnant's civil_from_days, for the year only
    const z = day + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy_march = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy_march + 2, 153);
    const month: i64 = if (mp < 10) mp + 3 else mp - 9;
    const year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0);
    return day - daysFromCivil(year, 1, 1) + 1;
}

fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// ---- tests ----

const tt = std.testing;

/// Minutes after local midnight of an event, at a fixed offset (hours).
fn localMinutes(t: i64, day: i64, offset_h: i64) i64 {
    return @divFloor(t + offset_h * 3600 - day * 86400, 60);
}

test "the_day_of_the_year" {
    try tt.expectEqual(@as(i64, 1), dayOfYear(daysFromCivil(2026, 1, 1)));
    try tt.expectEqual(@as(i64, 341), dayOfYear(daysFromCivil(2026, 12, 7)));
    try tt.expectEqual(@as(i64, 366), dayOfYear(daysFromCivil(2024, 12, 31)));
    try tt.expectEqual(@as(i64, 60), dayOfYear(daysFromCivil(2028, 2, 29)));
    try tt.expectEqual(@as(i64, 365), dayOfYear(-1));
}

test "krakow_sunrise_and_sunset_on_the_seventh_of_december" {
    const day = daysFromCivil(2026, 12, 7);
    const ev = events(50.0614, 19.9366, day);
    // 07:24 and 15:38 local (+01:00), each within 3 minutes
    try tt.expect(@abs(localMinutes(ev.sunrise.?, day, 1) - (7 * 60 + 24)) <= 3);
    try tt.expect(@abs(localMinutes(ev.sunset.?, day, 1) - (15 * 60 + 38)) <= 3);
    // civil twilight comes before sunrise and after sunset
    try tt.expect(ev.dawn.? < ev.sunrise.? and ev.dusk.? > ev.sunset.?);
    try tt.expect(@abs(localMinutes(ev.dawn.?, day, 1) - (6 * 60 + 47)) <= 5);
}

test "a_polar_night_has_no_sunrise" {
    const day = daysFromCivil(2026, 12, 7);
    const ev = events(78.2, 15.6, day);
    try tt.expect(ev.sunrise == null and ev.sunset == null);
    // and a polar day no sunset either
    const june = events(78.2, 15.6, daysFromCivil(2026, 6, 21));
    try tt.expect(june.sunrise == null and june.sunset == null and june.dusk == null);
}

test "far_east_a_sunrise_falls_on_the_utc_day_before" {
    // Auckland on its local date 2026-12-07 (+13:00 in summer)
    const day = daysFromCivil(2026, 12, 7);
    const ev = events(-36.85, 174.76, day);
    const rise = localMinutes(ev.sunrise.?, day, 13);
    try tt.expect(rise >= 5 * 60 + 30 and rise <= 6 * 60 + 30);
    // the UTC minutes are below 0: not wrapped into the day after
    try tt.expect(ev.sunrise.? < day * 86400);
    try tt.expect(ev.sunrise.? < ev.sunset.?);
    try tt.expect(localMinutes(ev.sunset.?, day, 13) > 20 * 60);
}

test "far_west_a_sunset_falls_on_the_utc_day_after" {
    // Honolulu (-10:00) on 2026-12-07: sunset about 17:50 local
    const day = daysFromCivil(2026, 12, 7);
    const ev = events(21.31, -157.86, day);
    try tt.expect(ev.sunset.? > (day + 1) * 86400);
    try tt.expect(@abs(localMinutes(ev.sunset.?, day, -10) - (17 * 60 + 50)) <= 5);
}
