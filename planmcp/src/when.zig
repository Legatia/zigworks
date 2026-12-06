//! Reading and writing times and dates: the `time`, `at` and date
//! arguments of the tools, the sources' ISO instants, and the instants,
//! wall-clock times and dates of the answers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tz = @import("tz.zig");

/// What a time argument said.
pub const Spec = union(enum) {
    now,
    /// An instant (it had an offset or Z): Unix seconds.
    instant: i64,
    /// A wall-clock time at the place: local seconds (as if UTC).
    local: i64,
    /// A clock time today at the place: seconds after midnight.
    clock: u32,
};

/// "2026-12-07T09:00" (also with a space for the T, and with seconds),
/// "09:00", "now", or an instant with an offset ("...+01:00", "...Z").
pub fn parseTime(text_in: []const u8) ?Spec {
    const text = std.mem.trim(u8, text_in, " \t");
    if (std.ascii.eqlIgnoreCase(text, "now")) return .now;
    if (text.len <= 8 and std.mem.indexOfScalar(u8, text, '-') == null) return .{ .clock = parseClock(text) orelse return null };
    const dt = dateTime(text) orelse return null;
    if (dt.offset_min) |off| return .{ .instant = dt.local - @as(i64, off) * 60 };
    return .{ .local = dt.local };
}

/// "2026-12-07", "today", "tomorrow" -> days since 1970 (today is given).
pub fn parseDate(text_in: []const u8, today: i64) ?i64 {
    const text = std.mem.trim(u8, text_in, " \t");
    if (std.ascii.eqlIgnoreCase(text, "today")) return today;
    if (std.ascii.eqlIgnoreCase(text, "tomorrow")) return today + 1;
    if (text.len != 10) return null;
    return dateDays(text);
}

/// "07:42" -> seconds after midnight ("7:42" and "07:42:30" too).
pub fn parseClock(text_in: []const u8) ?u32 {
    const text = std.mem.trim(u8, text_in, " \t");
    const c1 = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const h = digits(text[0..c1], 1, 2) orelse return null;
    const rest = text[c1 + 1 ..];
    var m: u32 = 0;
    var s: u32 = 0;
    if (std.mem.indexOfScalar(u8, rest, ':')) |c2| {
        m = digits(rest[0..c2], 2, 2) orelse return null;
        s = digits(rest[c2 + 1 ..], 2, 2) orelse return null;
    } else m = digits(rest, 2, 2) orelse return null;
    if (h > 23 or m > 59 or s > 59) return null;
    return h * 3600 + m * 60 + s;
}

/// Transitous and other ISO instants: "2026-12-07T08:00:00Z", "...+01:00"
/// (also with fractions of seconds); null without an offset.
pub fn parseInstant(text: []const u8) ?i64 {
    const dt = dateTime(std.mem.trim(u8, text, " \t")) orelse return null;
    const off = dt.offset_min orelse return null;
    return dt.local - @as(i64, off) * 60;
}

/// The Unix time of a Spec at a zone (`now` given).
pub fn resolve(s: Spec, zone: tz.Zone, now: i64) i64 {
    return switch (s) {
        .now => now,
        .instant => |t| t,
        .local => |l| zone.toUtc(l),
        .clock => |c| zone.toUtc(@divFloor(zone.toLocal(now), 86400) * 86400 + @as(i64, c)),
    };
}

/// "2026-12-07T09:08+01:00" (minutes; offset from the zone at t).
pub fn fmtLocal(a: Allocator, zone: tz.Zone, t: i64) ![]const u8 {
    const off = zone.offsetAt(t);
    const abs: u32 = @intCast(@abs(off));
    return std.fmt.allocPrint(a, "{s}{s}{d:0>2}:{d:0>2}", .{ try fmtWall(a, t + @as(i64, off) * 60), if (off < 0) "-" else "+", abs / 60, abs % 60 });
}

/// "2026-12-07T09:08" without offset (zone unknown).
pub fn fmtWall(a: Allocator, local: i64) ![]const u8 {
    const c = tz.civil(@divFloor(local, 86400));
    const sod: u64 = @intCast(@mod(local, 86400));
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(c.y)), c.m, c.d, sod / 3600, sod / 60 % 60 });
}

/// "09:08" at the zone.
pub fn fmtClock(a: Allocator, zone: tz.Zone, t: i64) ![]const u8 {
    const sod: u64 = @intCast(@mod(zone.toLocal(t), 86400));
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ sod / 3600, sod / 60 % 60 });
}

/// "2026-12-07T06:42:00Z"
pub fn fmtUtc(a: Allocator, t: i64) ![]const u8 {
    const c = tz.civil(@divFloor(t, 86400));
    const sod: u64 = @intCast(@mod(t, 86400));
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ @as(u64, @intCast(c.y)), c.m, c.d, sod / 3600, sod / 60 % 60, sod % 60 });
}

/// "2026-12-07"
pub fn fmtDate(a: Allocator, days: i64) ![]const u8 {
    const c = tz.civil(days);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(c.y)), c.m, c.d });
}

/// "Mon" .. "Sun"
pub fn weekdayName(days: i64) []const u8 {
    const names = [7][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    return names[tz.weekday(days)];
}

/// The zone for an IANA name (tz.lookup), UTC when unknown; `known`
/// says which.
pub fn zoneOf(name: []const u8) struct { zone: tz.Zone, known: bool } {
    if (tz.lookup(name)) |z| return .{ .zone = z, .known = true };
    return .{ .zone = .utc, .known = false };
}

// ---- reading ----

const DateTime = struct { local: i64, offset_min: ?i32 };

/// "YYYY-MM-DD[T ]HH:MM[:SS[.fff]][Z|+HH:MM|-HH:MM|+HHMM|+HH]".
fn dateTime(s: []const u8) ?DateTime {
    if (s.len < 16) return null;
    const day = dateDays(s[0..10]) orelse return null;
    if (s[10] != 'T' and s[10] != 't' and s[10] != ' ') return null;
    // the clock: up to the offset
    var end: usize = 11;
    while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == ':' or s[end] == '.')) end += 1;
    var clock = s[11..end];
    if (std.mem.indexOfScalar(u8, clock, '.')) |dot| {
        for (clock[dot + 1 ..]) |ch| if (!std.ascii.isDigit(ch)) return null;
        if (dot + 1 == clock.len) return null;
        clock = clock[0..dot];
    }
    if (clock.len != 5 and clock.len != 8) return null;
    const sec = parseClock(clock) orelse return null;
    const local = day * 86400 + @as(i64, sec);
    const rest = s[end..];
    if (rest.len == 0) return .{ .local = local, .offset_min = null };
    if (rest.len == 1 and (rest[0] == 'Z' or rest[0] == 'z')) return .{ .local = local, .offset_min = 0 };
    if (rest[0] != '+' and rest[0] != '-') return null;
    const sign: i32 = if (rest[0] == '-') -1 else 1;
    const o = rest[1..];
    var oh: u32 = 0;
    var om: u32 = 0;
    if (o.len == 5 and o[2] == ':') {
        oh = digits(o[0..2], 2, 2) orelse return null;
        om = digits(o[3..5], 2, 2) orelse return null;
    } else if (o.len == 4) {
        oh = digits(o[0..2], 2, 2) orelse return null;
        om = digits(o[2..4], 2, 2) orelse return null;
    } else if (o.len == 2) {
        oh = digits(o, 2, 2) orelse return null;
    } else return null;
    if (oh > 18 or om > 59) return null;
    return .{ .local = local, .offset_min = sign * @as(i32, @intCast(oh * 60 + om)) };
}

/// "2026-12-07" -> days since 1970; null when it isn't a real date.
fn dateDays(s: []const u8) ?i64 {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const y = digits(s[0..4], 4, 4) orelse return null;
    const m = digits(s[5..7], 2, 2) orelse return null;
    const d = digits(s[8..10], 2, 2) orelse return null;
    if (y < 1900 or m < 1 or m > 12 or d < 1 or d > tz.monthDays(y, @intCast(m))) return null;
    return tz.daysFromCivil(y, @intCast(m), @intCast(d));
}

/// A number of `min` to `max` digits, nothing else.
fn digits(s: []const u8, min: usize, max: usize) ?u32 {
    if (s.len < min or s.len > max) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

// ---- tests ----

const tt = std.testing;

fn utc(y: i64, m: u8, d: u8, hh: i64, mm: i64) i64 {
    return tz.daysFromCivil(y, m, d) * 86400 + hh * 3600 + mm * 60;
}

test "every_time_form" {
    try tt.expectEqual(Spec.now, parseTime("now").?);
    try tt.expectEqual(Spec{ .clock = 9 * 3600 }, parseTime("09:00").?);
    try tt.expectEqual(Spec{ .clock = 7 * 3600 + 42 * 60 }, parseTime("7:42").?);
    try tt.expectEqual(Spec{ .local = utc(2026, 12, 7, 9, 0) }, parseTime("2026-12-07T09:00").?);
    try tt.expectEqual(Spec{ .local = utc(2026, 12, 7, 9, 0) + 30 }, parseTime("2026-12-07 09:00:30").?);
    try tt.expectEqual(Spec{ .instant = utc(2026, 12, 7, 8, 0) }, parseTime("2026-12-07T09:00+01:00").?);
    try tt.expectEqual(Spec{ .instant = utc(2026, 12, 7, 9, 0) }, parseTime("2026-12-07T09:00Z").?);
    try tt.expectEqual(Spec{ .instant = utc(2026, 12, 7, 14, 0) }, parseTime("2026-12-07T09:00-05:00").?);
    for ([_][]const u8{ "", "25:00", "09:60", "2026-13-01T09:00", "2026-02-30T09:00", "2026-12-07T09", "tomorrow", "2026-12-07T09:00+1", "2026-12-07X09:00" }) |bad| {
        if (parseTime(bad) != null) {
            std.debug.print("read: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        }
    }
}

test "dates_and_instants" {
    const today = tz.daysFromCivil(2026, 12, 7);
    try tt.expectEqual(today, parseDate("today", today).?);
    try tt.expectEqual(today + 1, parseDate("tomorrow", today).?);
    try tt.expectEqual(tz.daysFromCivil(2026, 12, 25), parseDate("2026-12-25", today).?);
    try tt.expect(parseDate("2026-12-32", today) == null);
    try tt.expect(parseDate("next week", today) == null);
    try tt.expectEqual(utc(2026, 12, 7, 8, 0), parseInstant("2026-12-07T08:00:00Z").?);
    try tt.expectEqual(utc(2026, 12, 7, 8, 0), parseInstant("2026-12-07T09:00:00+01:00").?);
    try tt.expectEqual(utc(2026, 12, 7, 8, 0), parseInstant("2026-12-07T08:00:00.000Z").?);
    try tt.expect(parseInstant("2026-12-07T08:00:00") == null);
    try tt.expectEqual(@as(u32, 7 * 3600 + 42 * 60), parseClock("07:42").?);
}

test "wall_times_on_the_days_summer_time_changes" {
    const warsaw = tz.lookup("Europe/Warsaw").?;
    const now = utc(2026, 12, 7, 6, 30);
    // 02:30 on 29 March doesn't exist: read with +01:00
    try tt.expectEqual(utc(2026, 3, 29, 1, 30), resolve(parseTime("2026-03-29T02:30").?, warsaw, now));
    // 02:30 on 25 October happens twice: the first
    try tt.expectEqual(utc(2026, 10, 25, 0, 30), resolve(parseTime("2026-10-25T02:30").?, warsaw, now));
    // a clock time is today at the place
    try tt.expectEqual(utc(2026, 12, 7, 6, 42), resolve(parseTime("07:42").?, warsaw, now));
    try tt.expectEqual(now, resolve(.now, warsaw, now));
    // just after local midnight, today is the place's
    try tt.expectEqual(utc(2026, 12, 7, 6, 42), resolve(.{ .clock = 7 * 3600 + 42 * 60 }, warsaw, utc(2026, 12, 6, 23, 30)));
}

test "instants_written_in_summer_and_winter" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warsaw = tz.lookup("Europe/Warsaw").?;
    try tt.expectEqualStrings("2026-12-07T09:08+01:00", try fmtLocal(a, warsaw, utc(2026, 12, 7, 8, 8)));
    try tt.expectEqualStrings("2026-07-07T09:08+02:00", try fmtLocal(a, warsaw, utc(2026, 7, 7, 7, 8)));
    try tt.expectEqualStrings("2026-12-07T03:08-05:00", try fmtLocal(a, tz.lookup("America/New_York").?, utc(2026, 12, 7, 8, 8)));
    try tt.expectEqualStrings("2026-12-07T08:08+00:00", try fmtLocal(a, .utc, utc(2026, 12, 7, 8, 8)));
    try tt.expectEqualStrings("2026-12-07T09:08", try fmtWall(a, utc(2026, 12, 7, 9, 8)));
    try tt.expectEqualStrings("09:08", try fmtClock(a, warsaw, utc(2026, 12, 7, 8, 8)));
    try tt.expectEqualStrings("2026-12-07T06:42:00Z", try fmtUtc(a, utc(2026, 12, 7, 6, 42)));
    try tt.expectEqualStrings("2026-12-07", try fmtDate(a, tz.daysFromCivil(2026, 12, 7)));
    try tt.expectEqualStrings("Mon", weekdayName(tz.daysFromCivil(2026, 12, 7)));
    try tt.expect(zoneOf("Europe/Warsaw").known);
    try tt.expect(!zoneOf("Mars/Olympus").known);
}
