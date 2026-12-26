//! An IANA time zone's offset from UTC at a moment, from the system's
//! zone files (TZif, RFC 8536) and, past their last change, the POSIX TZ
//! rule they end with. The Hermes import uses this to take a job's time in
//! the job's own zone on the day of the import; `[chat] utc_offset = auto`
//! the computer's own zone (`localZone`). Windows has no zone files: a named
//! zone is null there, and the computer's comes from GetTimeZoneInformation's
//! rule.
//! `Zone` is the owner's clock as the rest of harness has it: a moment's day
//! and time, and the moment a day and time are, go by the offset of that
//! moment and never by today's.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const Io = std.Io;

/// Where the zone files usually are (TZDIR, when set, goes first).
pub const default_dirs = [_][]const u8{ "/usr/share/zoneinfo", "/var/db/timezone/zoneinfo", "/usr/share/lib/zoneinfo", "/etc/zoneinfo" };

/// From the moment `at` on (UTC seconds) a zone is `min` minutes east.
pub const Change = struct { at: i64, min: i32 };

/// The owner's clock: how far east of UTC it is at any moment. With
/// `[chat] utc_offset = +HH:MM` the same always; with `auto` the computer's
/// zone, its clock's changes included (`localZone`).
pub const Zone = struct {
    /// Minutes east of UTC before the first of `changes`; with none, always.
    fixed: i32 = 0,
    /// Oldest first; read only, and another's memory (Core.keepZone).
    changes: []const Change = &.{},

    /// The offset at `at_s`, in minutes east.
    pub fn offsetAt(z: Zone, at_s: i64) i32 {
        var lo: usize = 0;
        var hi = z.changes.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (z.changes[mid].at <= at_s) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) z.fixed else z.changes[lo - 1].min;
    }

    /// What the owner's clock shows at `at_s`, as seconds since 1970 on it.
    pub fn local(z: Zone, at_s: i64) i64 {
        return at_s + @as(i64, z.offsetAt(at_s)) * 60;
    }

    /// "2026-12-22 14:03": `at_s` on the owner's clock, as harness writes a
    /// moment to them.
    pub fn stamp(z: Zone, buf: *[20]u8, at_s: i64) []const u8 {
        _ = util.isoTime(buf, z.local(at_s));
        buf[10] = ' ';
        return buf[0..16];
    }

    /// The owner's day `at_s` falls on (days since 1970).
    pub fn day(z: Zone, at_s: i64) i64 {
        return @divFloor(z.local(at_s), 86400);
    }

    /// The minute of the owner's day at `at_s`.
    pub fn minute(z: Zone, at_s: i64) u16 {
        return @intCast(@divFloor(@mod(z.local(at_s), 86400), 60));
    }

    /// The moment the owner's clock shows `local_s` (seconds since 1970 on
    /// it), with the offset in effect then. A time the clocks skip is taken
    /// with the offset before the change (02:30 is 03:30 after it); a time
    /// they show twice is the first.
    pub fn moment(z: Zone, local_s: i64) i64 {
        // the offsets a day either side: the same unless the clocks change near it
        const before = z.offsetAt(local_s - 86400);
        const after = z.offsetAt(local_s + 86400);
        const t_before = local_s - @as(i64, before) * 60;
        const t_after = local_s - @as(i64, after) * 60;
        const ok_before = z.offsetAt(t_before) == before;
        const ok_after = z.offsetAt(t_after) == after;
        if (ok_before and ok_after) return @min(t_before, t_after);
        if (ok_after) return t_after;
        return t_before;
    }

    /// Minute `min` of the owner's day `day_`, as `moment` has it.
    pub fn on(z: Zone, day_: i64, min: i64) i64 {
        return z.moment(day_ * 86400 + min * 60);
    }

    /// The next moment after `after` that the owner's clock shows minute
    /// `min` of a day, its second time included on the night the clocks go
    /// back.
    pub fn next(z: Zone, after: i64, min: i64) i64 {
        var d = z.day(after);
        while (true) : (d += 1) {
            const first = z.on(d, min);
            if (first > after) return first;
            const clock = d * 86400 + min * 60;
            const again = clock - @as(i64, z.offsetAt(clock + 86400)) * 60;
            if (again > after and z.local(again) == clock) return again;
        }
    }

    pub fn eql(x: Zone, y: Zone) bool {
        if (x.fixed != y.fixed or x.changes.len != y.changes.len) return false;
        for (x.changes, y.changes) |c, d| if (c.at != d.at or c.min != d.min) return false;
        return true;
    }

    /// The changes as the pages get them, beside `utc_offset`:
    /// `,"utc_changes":[[0,60],[1774746000,120],…]`, oldest first: from that
    /// moment on (UTC seconds) that many minutes east. From the start of the
    /// year ten years before `now_s` to the end of the second year after it;
    /// the first has moment 0, for everything earlier. Nothing when the
    /// clock doesn't change in those years.
    pub fn changesJson(z: Zone, out: *std.ArrayList(u8), a: std.mem.Allocator, now_s: i64) !void {
        const year = util.civil(@divFloor(now_s, 86400)).y;
        const from = util.daysFromCivil(year - 10, 1, 1) * 86400;
        const to = util.daysFromCivil(year + 3, 1, 1) * 86400;
        var any = false;
        for (z.changes) |c| {
            if (c.at <= from or c.at >= to) continue;
            if (!any) try out.print(a, ",\"utc_changes\":[[0,{d}]", .{z.offsetAt(from)});
            any = true;
            try out.print(a, ",[{d},{d}]", .{ c.at, c.min });
        }
        if (any) try out.append(a, ']');
    }
};

/// Zone `zone`'s offset from UTC at `at_s`, in minutes east; null when no
/// file in `dirs` holds it, or it does not read. "" is this computer's
/// zone (`/etc/localtime`). UTC, GMT and Etc/UTC need no file.
pub fn offsetAt(io: Io, a: std.mem.Allocator, dirs: []const []const u8, zone: []const u8, at_s: i64) ?i32 {
    for ([_][]const u8{ "UTC", "GMT", "Etc/UTC", "Etc/GMT", "Z", "Zulu", "Etc/Zulu", "UCT" }) |u| if (std.mem.eql(u8, zone, u)) return 0;
    if (zone.len == 0) {
        if (builtin.os.tag == .windows) return null;
        const data = Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", a, .limited(1 << 20)) catch return null;
        return offsetIn(a, data, at_s);
    }
    if (!validZone(zone)) return null;
    for (dirs) |d| {
        const p = std.fs.path.join(a, &.{ d, zone }) catch return null;
        const data = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20)) catch continue;
        return offsetIn(a, data, at_s);
    }
    return null;
}

/// The computer's own zone with its clock's changes, daylight saving
/// included, from 1970 to the end of the thirtieth year after `now_s`: its
/// zone file (/etc/localtime) on macOS and Linux, read once for all of
/// them; GetTimeZoneInformation's rule on Windows, which is this year's for
/// every year (the offset now, always, when its dates are of one year
/// only). null when it can't be read. `changes` is `a`'s.
pub fn localZone(io: Io, a: std.mem.Allocator, now_s: i64) ?Zone {
    if (builtin.os.tag == .windows) {
        var tz: win.TimeZoneInformation = undefined;
        const r = win.GetTimeZoneInformation(&tz);
        const now = windowsOffset(r, tz.Bias, tz.StandardBias, tz.DaylightBias) orelse return null;
        return windowsZone(a, tz.Bias, tz.StandardBias, tz.DaylightBias, tz.StandardDate, tz.DaylightDate, now_s) orelse .{ .fixed = now };
    }
    const data = Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", a, .limited(1 << 20)) catch return null;
    return zoneIn(a, data, now_s);
}

/// The first moment after `localZone`'s years.
fn lastMoment(now_s: i64) i64 {
    return util.daysFromCivil(util.civil(@divFloor(now_s, 86400)).y + 31, 1, 1) * 86400;
}

/// A TZif file's zone, as `localZone` has it.
fn zoneIn(a: std.mem.Allocator, data: []const u8, now_s: i64) ?Zone {
    var r: Io.Reader = .fixed(data);
    var tz = std.tz.Tz.parse(a, &r) catch return null;
    defer tz.deinit();
    const to = lastMoment(now_s);
    // the moments its offset may change at: the file's own, and past their
    // last those of its rule
    var moments: std.ArrayList(i64) = .empty;
    defer moments.deinit(a);
    for (tz.transitions) |tr| if (tr.ts > 0 and tr.ts < to) moments.append(a, tr.ts) catch return null;
    if (tz.footer) |f| if (parseRule(f)) |rule| if (rule.dst) |d| {
        const from = if (tz.transitions.len == 0) 0 else @max(0, tz.transitions[tz.transitions.len - 1].ts);
        ruleMoments(&moments, a, rule.std_off, d.off, d.start, d.end, from, to) catch return null;
    };
    const first = offsetOf(&tz, 0) orelse return null;
    return .{ .fixed = first, .changes = changesAt(a, moments.items, first, &tz, offsetOf) catch return null };
}

/// The zone of the rule GetTimeZoneInformation gives (`windowsOffsetAt`);
/// null when that is null.
fn windowsZone(a: std.mem.Allocator, bias: i32, std_bias: i32, dst_bias: i32, std_date: win.SystemTime, dst_date: win.SystemTime, now_s: i64) ?Zone {
    const By = struct {
        bias: i32,
        std_bias: i32,
        dst_bias: i32,
        std_date: win.SystemTime,
        dst_date: win.SystemTime,
        fn offset(b: *const @This(), at_s: i64) ?i32 {
            return windowsOffsetAt(b.bias, b.std_bias, b.dst_bias, b.std_date, b.dst_date, at_s);
        }
    };
    const by: By = .{ .bias = bias, .std_bias = std_bias, .dst_bias = dst_bias, .std_date = std_date, .dst_date = dst_date };
    const first = by.offset(0) orelse return null;
    if (std_date.month == 0 or dst_date.month == 0) return .{ .fixed = first };
    var moments: std.ArrayList(i64) = .empty;
    defer moments.deinit(a);
    ruleMoments(&moments, a, -@as(i64, bias + std_bias) * 60, -@as(i64, bias + dst_bias) * 60, windowsDate(dst_date) orelse return null, windowsDate(std_date) orelse return null, 0, lastMoment(now_s)) catch return null;
    return .{ .fixed = first, .changes = changesAt(a, moments.items, first, &by, By.offset) catch return null };
}

/// The two moments of each year between `from` and `to` that a rule's
/// (`ruleOffset`) clocks change at.
fn ruleMoments(out: *std.ArrayList(i64), a: std.mem.Allocator, std_off: i64, dst_off: i64, start: Date, end: Date, from: i64, to: i64) !void {
    var year = util.civil(@divFloor(from, 86400)).y;
    while (util.daysFromCivil(year, 1, 1) * 86400 < to) : (year += 1) {
        for ([_]i64{ dayOf(start, year) * 86400 + start.time - std_off, dayOf(end, year) * 86400 + end.time - dst_off }) |at_s| {
            if (at_s > from and at_s < to) try out.append(a, at_s);
        }
    }
}

/// Those of `moments` (put in order here) from which on `offset(by, at)` is
/// another than before; `first` is the one before them all.
fn changesAt(a: std.mem.Allocator, moments: []i64, first: i32, by: anytype, offset: anytype) ![]const Change {
    std.mem.sort(i64, moments, {}, std.sort.asc(i64));
    var out: std.ArrayList(Change) = .empty;
    var was = first;
    for (moments) |at_s| {
        const min = offset(by, at_s) orelse continue;
        if (min == was) continue;
        try out.append(a, .{ .at = at_s, .min = min });
        was = min;
    }
    return out.toOwnedSlice(a);
}

/// The offset at `at_s`, in minutes east, by the rule GetTimeZoneInformation
/// gives: daylight time from `dst_date` (on the standard clock) to
/// `std_date` (on the daylight clock), each the `day`th (5: last)
/// `day_of_week` of its month at its time. A zone with no daylight saving
/// (month 0): the bias alone. null when the dates are of one year only
/// (`year` set) or don't read.
fn windowsOffsetAt(bias: i32, std_bias: i32, dst_bias: i32, std_date: win.SystemTime, dst_date: win.SystemTime, at_s: i64) ?i32 {
    if (std_date.month == 0 or dst_date.month == 0) return -bias;
    const start = windowsDate(dst_date) orelse return null;
    const end = windowsDate(std_date) orelse return null;
    return ruleOffset(-@as(i64, bias + std_bias) * 60, -@as(i64, bias + dst_bias) * 60, start, end, at_s);
}

/// A SYSTEMTIME of a time zone's rule as a POSIX `Mm.w.d/time` date.
fn windowsDate(d: win.SystemTime) ?Date {
    if (d.year != 0 or d.month < 1 or d.month > 12 or d.day < 1 or d.day > 5 or d.day_of_week > 6) return null;
    return .{ .kind = .m, .month = @intCast(d.month), .week = @intCast(d.day), .weekday = @intCast(d.day_of_week), .time = @as(i64, d.hour) * 3600 + @as(i64, d.minute) * 60 + d.second };
}

/// What GetTimeZoneInformation's answer `ret` and biases (minutes west:
/// UTC = local + bias) make the offset now, in minutes east: 0 no daylight
/// saving in the zone, 1 standard time, 2 daylight time; null for an error.
pub fn windowsOffset(ret: u32, bias: i32, std_bias: i32, dst_bias: i32) ?i32 {
    return switch (ret) {
        0 => -bias,
        1 => -(bias + std_bias),
        2 => -(bias + dst_bias),
        else => null,
    };
}

/// kernel32's time zone call, declared here (std has none).
const win = struct {
    const SystemTime = extern struct { year: u16, month: u16, day_of_week: u16, day: u16, hour: u16, minute: u16, second: u16, ms: u16 };
    const TimeZoneInformation = extern struct {
        Bias: i32,
        StandardName: [32]u16,
        StandardDate: SystemTime,
        StandardBias: i32,
        DaylightName: [32]u16,
        DaylightDate: SystemTime,
        DaylightBias: i32,
    };
    extern "kernel32" fn GetTimeZoneInformation(info: *TimeZoneInformation) callconv(.winapi) u32;
};

/// A zone's name as the zone files have it: parts of letters, digits,
/// `_`, `-` and `+`, separated by `/`; nothing that leaves the folder.
fn validZone(zone: []const u8) bool {
    if (zone.len == 0 or zone.len > 64 or zone[0] == '/') return false;
    var it = std.mem.splitScalar(u8, zone, '/');
    while (it.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '+')) return false;
    }
    return true;
}

/// The offset at `at_s` a TZif file gives, in minutes east.
fn offsetIn(a: std.mem.Allocator, data: []const u8, at_s: i64) ?i32 {
    var r: Io.Reader = .fixed(data);
    var tz = std.tz.Tz.parse(a, &r) catch return null;
    defer tz.deinit();
    return offsetOf(&tz, at_s);
}

fn offsetOf(tz: *const std.tz.Tz, at_s: i64) ?i32 {
    if (tz.timetypes.len == 0) return null;
    const tr = tz.transitions;
    if (tr.len == 0 or at_s < tr[0].ts) {
        // past every change, or before the first: the rule, else the first standard type
        if (tr.len == 0) if (tz.footer) |f| if (footerOffset(f, at_s)) |o| return o;
        for (tz.timetypes) |tt| if (!tt.isDst()) return @divTrunc(tt.offset, 60);
        return @divTrunc(tz.timetypes[0].offset, 60);
    }
    var i: usize = tr.len - 1;
    while (tr[i].ts > at_s) i -= 1;
    if (i == tr.len - 1) if (tz.footer) |f| if (footerOffset(f, at_s)) |o| return o;
    return @divTrunc(tr[i].timetype.offset, 60);
}

/// A POSIX TZ rule's offset at `at_s`, in minutes east: `std offset
/// [dst [offset] [,start[/time],end[/time]]]`, the dates `Mm.w.d`, `Jn` or
/// `n`; null when it does not read.
pub fn footerOffset(rule: []const u8, at_s: i64) ?i32 {
    const f = parseRule(rule) orelse return null;
    const d = f.dst orelse return @intCast(@divTrunc(f.std_off, 60));
    return ruleOffset(f.std_off, d.off, d.start, d.end, at_s);
}

/// A POSIX TZ rule: `std_off` seconds east, and in daylight time, when it
/// has one, `off` from `start` to `end`.
const Posix = struct {
    std_off: i64,
    dst: ?struct { off: i64, start: Date, end: Date } = null,
};

fn parseRule(rule: []const u8) ?Posix {
    var p: Rule = .{ .s = rule };
    if (!p.name()) return null;
    const std_off = -(p.offset() orelse return null);
    if (p.i == rule.len) return .{ .std_off = std_off };
    if (!p.name()) return null;
    var dst_off = std_off + 3600;
    if (p.i < rule.len and rule[p.i] != ',') dst_off = -(p.offset() orelse return null);
    // daylight saving named but no dates: POSIX's default is the US rule; Hermes zones always give them
    if (p.i == rule.len or rule[p.i] != ',') return null;
    p.i += 1;
    const start = p.date() orelse return null;
    if (p.i >= rule.len or rule[p.i] != ',') return null;
    p.i += 1;
    const end = p.date() orelse return null;
    if (p.i != rule.len) return null;
    return .{ .std_off = std_off, .dst = .{ .off = dst_off, .start = start, .end = end } };
}

/// The zone a POSIX TZ rule makes for every year, for the tests.
/// `changes` is `a`'s.
pub fn ruleZone(a: std.mem.Allocator, rule: []const u8, now_s: i64) !Zone {
    const data = try tzif(a, &.{}, &.{.{ .off = 0, .dst = false }}, rule);
    defer a.free(data);
    return zoneIn(a, data, now_s) orelse error.BadRule;
}

/// Warsaw's clock from 2026 to the summer of 2027, for the other modules'
/// tests: an hour east, and two from the last Sunday of March to that of
/// October.
pub const warsaw: Zone = .{
    .fixed = 60,
    .changes = &.{
        .{ .at = 1774746000, .min = 120 }, // 2026-03-29 01:00 UTC
        .{ .at = 1792890000, .min = 60 }, // 2026-10-25 01:00 UTC
        .{ .at = 1806195600, .min = 120 }, // 2027-03-28 01:00 UTC
    },
};

/// The offset at `at_s`, in minutes east, of a zone `std_off` seconds east
/// in standard time and `dst_off` in daylight time, from `start` to `end`.
fn ruleOffset(std_off: i64, dst_off: i64, start: Date, end: Date, at_s: i64) i32 {
    const year = util.civil(@divFloor(at_s + std_off, 86400)).y;
    // the start is in standard time, the end in daylight time
    const start_s = dayOf(start, year) * 86400 + start.time - std_off;
    const end_s = dayOf(end, year) * 86400 + end.time - dst_off;
    const in_dst = if (start_s < end_s) at_s >= start_s and at_s < end_s else !(at_s >= end_s and at_s < start_s);
    return @intCast(@divTrunc(if (in_dst) dst_off else std_off, 60));
}

const Date = struct {
    kind: enum { m, j, n },
    month: u8 = 0,
    week: u8 = 0,
    weekday: u8 = 0,
    day: u16 = 0,
    /// Seconds after local midnight (may be negative, or past a day).
    time: i64 = 7200,
};

/// The day (since 1970) a rule's date falls on in `year`.
fn dayOf(d: Date, year: i64) i64 {
    const jan1 = util.daysFromCivil(year, 1, 1);
    const leap = (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
    switch (d.kind) {
        .n => return jan1 + d.day,
        .j => return jan1 + d.day - 1 + @as(i64, if (leap and d.day >= 60) 1 else 0),
        .m => {
            const first = util.daysFromCivil(year, d.month, 1);
            // Sunday = 0 (1970-01-01 was a Thursday)
            const wd: i64 = @mod(first + 4, 7);
            var day = first + @mod(@as(i64, d.weekday) - wd + 7, 7) + 7 * (@as(i64, d.week) - 1);
            const next = if (d.month == 12) util.daysFromCivil(year + 1, 1, 1) else util.daysFromCivil(year, d.month + 1, 1);
            while (day >= next) day -= 7;
            return day;
        },
    }
}

const Rule = struct {
    s: []const u8,
    i: usize = 0,

    /// A zone's abbreviation: three or more letters, or anything in `<>`.
    fn name(p: *Rule) bool {
        if (p.i < p.s.len and p.s[p.i] == '<') {
            const close = std.mem.indexOfScalarPos(u8, p.s, p.i, '>') orelse return false;
            p.i = close + 1;
            return true;
        }
        const start = p.i;
        while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        return p.i - start >= 3;
    }

    /// `[+-]hh[:mm[:ss]]` in seconds, POSIX's sign (west positive).
    fn offset(p: *Rule) ?i64 {
        var sign: i64 = 1;
        if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) {
            if (p.s[p.i] == '-') sign = -1;
            p.i += 1;
        }
        return sign * (p.clock() orelse return null);
    }

    fn clock(p: *Rule) ?i64 {
        var total: i64 = 0;
        var mult: i64 = 3600;
        var parts: u8 = 0;
        while (parts < 3) : (parts += 1) {
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == start) return if (parts == 0) null else total;
            total += mult * (std.fmt.parseInt(i64, p.s[start..p.i], 10) catch return null);
            mult = @divTrunc(mult, 60);
            if (p.i < p.s.len and p.s[p.i] == ':' and parts < 2) p.i += 1 else break;
        }
        return total;
    }

    fn number(p: *Rule) ?u16 {
        const start = p.i;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        return std.fmt.parseInt(u16, p.s[start..p.i], 10) catch null;
    }

    fn date(p: *Rule) ?Date {
        var d: Date = undefined;
        if (p.i < p.s.len and p.s[p.i] == 'M') {
            p.i += 1;
            const m = p.number() orelse return null;
            if (p.i >= p.s.len or p.s[p.i] != '.') return null;
            p.i += 1;
            const w = p.number() orelse return null;
            if (p.i >= p.s.len or p.s[p.i] != '.') return null;
            p.i += 1;
            const wd = p.number() orelse return null;
            if (m < 1 or m > 12 or w < 1 or w > 5 or wd > 6) return null;
            d = .{ .kind = .m, .month = @intCast(m), .week = @intCast(w), .weekday = @intCast(wd) };
        } else if (p.i < p.s.len and p.s[p.i] == 'J') {
            p.i += 1;
            const n = p.number() orelse return null;
            if (n < 1 or n > 365) return null;
            d = .{ .kind = .j, .day = n };
        } else {
            const n = p.number() orelse return null;
            if (n > 365) return null;
            d = .{ .kind = .n, .day = n };
        }
        if (p.i < p.s.len and p.s[p.i] == '/') {
            p.i += 1;
            d.time = p.offset() orelse return null;
        }
        return d;
    }
};

const t = std.testing;

/// A TZif file (version 2), for the tests here and the import's: `transitions` with the index of
/// their type, `types` (seconds east of UTC, daylight saving or not), and
/// the POSIX rule after the last transition.
pub fn tzif(a: std.mem.Allocator, transitions: []const struct { at: i64, type: u8 }, types: []const struct { off: i32, dst: bool }, footer: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const w = struct {
        fn int(o: *std.ArrayList(u8), al: std.mem.Allocator, comptime T: type, v: T) !void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .big);
            try o.appendSlice(al, &b);
        }
        fn header(o: *std.ArrayList(u8), al: std.mem.Allocator, timecnt: u32, typecnt: u32, charcnt: u32) !void {
            try o.appendSlice(al, "TZif2");
            try o.appendNTimes(al, 0, 15);
            for ([_]u32{ 0, 0, 0, timecnt, typecnt, charcnt }) |c| try int(o, al, u32, c);
        }
    };
    // the legacy block: one type, nothing else
    try w.header(&out, a, 0, 1, 2);
    try w.int(&out, a, i32, 0);
    try out.appendSlice(a, &.{ 0, 0 });
    try out.appendSlice(a, "Z\x00");
    // the 64-bit block
    try w.header(&out, a, @intCast(transitions.len), @intCast(types.len), @intCast(types.len * 3));
    for (transitions) |tr| try w.int(&out, a, i64, tr.at);
    for (transitions) |tr| try out.append(a, tr.type);
    for (types, 0..) |ty, i| {
        try w.int(&out, a, i32, ty.off);
        try out.append(a, @intFromBool(ty.dst));
        try out.append(a, @intCast(i * 3));
    }
    for (types, 0..) |_, i| try out.appendSlice(a, &.{ 'T', '0' + @as(u8, @intCast(i)), 0 });
    try out.append(a, '\n');
    try out.appendSlice(a, footer);
    try out.append(a, '\n');
    return out.items;
}

fn zoneDir(tmp: *t.TmpDir, a: std.mem.Allocator, name: []const u8, data: []const u8) ![]const u8 {
    if (std.fs.path.dirname(name)) |d| try tmp.dir.createDirPath(t.io, d);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
    return tmp.dir.realPathFileAlloc(t.io, ".", a);
}

fn at(y: i64, m: u8, d: u8, h: i64, mi: i64) i64 {
    return util.daysFromCivil(y, m, d) * 86400 + h * 3600 + mi * 60;
}

test "a_fixed_zone_reads_from_its_footer" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try zoneDir(&tmp, a, "Test/Plus2", try tzif(a, &.{}, &.{.{ .off = 7200, .dst = false }}, "<+02>-2"));
    try t.expectEqual(@as(?i32, 120), offsetAt(t.io, a, &.{dir}, "Test/Plus2", at(2026, 11, 24, 12, 0)));
    // footers on their own: west is positive in POSIX, minutes and names in <>
    try t.expectEqual(@as(?i32, -5 * 60), footerOffset("EST5", 0));
    try t.expectEqual(@as(?i32, 5 * 60 + 30), footerOffset("IST-5:30", 0));
    try t.expectEqual(@as(?i32, -(3 * 60 + 30)), footerOffset("<-0330>3:30", 0));
    try t.expectEqual(@as(?i32, 0), footerOffset("UTC0", 0));
    try t.expect(footerOffset("garbage", 0) == null);
    // UTC needs no file
    try t.expectEqual(@as(?i32, 0), offsetAt(t.io, a, &.{}, "UTC", 0));
}

test "daylight_saving_from_the_footer" {
    // Europe: last Sunday of March 01:00 UTC to last Sunday of October 01:00 UTC
    const eu = "CET-1CEST,M3.5.0,M10.5.0/3";
    try t.expectEqual(@as(?i32, 60), footerOffset(eu, at(2026, 1, 15, 12, 0)));
    try t.expectEqual(@as(?i32, 120), footerOffset(eu, at(2026, 7, 15, 12, 0)));
    try t.expectEqual(@as(?i32, 60), footerOffset(eu, at(2026, 3, 29, 0, 59)));
    try t.expectEqual(@as(?i32, 120), footerOffset(eu, at(2026, 3, 29, 1, 0)));
    try t.expectEqual(@as(?i32, 120), footerOffset(eu, at(2026, 10, 25, 0, 59)));
    try t.expectEqual(@as(?i32, 60), footerOffset(eu, at(2026, 10, 25, 1, 0)));
    // the south: daylight saving across the new year
    const au = "AEST-10AEDT,M10.1.0,M4.1.0/3";
    try t.expectEqual(@as(?i32, 660), footerOffset(au, at(2026, 1, 15, 0, 0)));
    try t.expectEqual(@as(?i32, 600), footerOffset(au, at(2026, 7, 15, 0, 0)));
    // US, Jn and n day forms
    try t.expectEqual(@as(?i32, -240), footerOffset("EST5EDT,M3.2.0,M11.1.0", at(2026, 7, 4, 12, 0)));
    try t.expectEqual(@as(?i32, -300), footerOffset("EST5EDT,M3.2.0,M11.1.0", at(2026, 12, 4, 12, 0)));
    try t.expectEqual(@as(?i32, 120), footerOffset("XST-1XDT,J60,J300", at(2026, 6, 1, 0, 0)));
    try t.expectEqual(@as(?i32, 120), footerOffset("XST-1XDT,59,299", at(2026, 6, 1, 0, 0)));
}

test "transitions_before_the_footer_count" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t1 = at(2000, 1, 1, 0, 0);
    const t2 = at(2010, 1, 1, 0, 0);
    const data = try tzif(a, &.{ .{ .at = t1, .type = 1 }, .{ .at = t2, .type = 0 } }, &.{ .{ .off = 3600, .dst = false }, .{ .off = 7200, .dst = false } }, "<+03>-3");
    const dir = try zoneDir(&tmp, a, "Test/Changes", data);
    // before the first change: the first standard type
    try t.expectEqual(@as(?i32, 60), offsetAt(t.io, a, &.{dir}, "Test/Changes", at(1990, 1, 1, 0, 0)));
    // between the changes: the first change's type
    try t.expectEqual(@as(?i32, 120), offsetAt(t.io, a, &.{dir}, "Test/Changes", at(2005, 1, 1, 0, 0)));
    // after the last one: the footer's rule
    try t.expectEqual(@as(?i32, 180), offsetAt(t.io, a, &.{dir}, "Test/Changes", at(2026, 1, 1, 0, 0)));
}

test "a_missing_zone_is_null" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try zoneDir(&tmp, a, "Bad/Zone", "not a zone file");
    try t.expect(offsetAt(t.io, a, &.{dir}, "Europe/Nowhere", 0) == null);
    try t.expect(offsetAt(t.io, a, &.{dir}, "Bad/Zone", 0) == null);
}

test "zone_names_cannot_leave_the_folder" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixed = try tzif(a, &.{}, &.{.{ .off = 7200, .dst = false }}, "<+02>-2");
    try tmp.dir.createDirPath(t.io, "zi");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "outside", .data = fixed });
    const dir = try tmp.dir.realPathFileAlloc(t.io, "zi", a);
    for ([_][]const u8{ "../outside", "/etc/localtime", "a/../../outside", "a\\b", "a//b" }) |name| {
        try t.expect(offsetAt(t.io, a, &.{dir}, name, 0) == null);
    }
}

test "the_systems_zone_files_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Windows has none; a system without Europe/Warsaw skips
    const winter = offsetAt(t.io, a, &default_dirs, "Europe/Warsaw", at(2026, 11, 24, 12, 0)) orelse return error.SkipZigTest;
    try t.expectEqual(60, winter);
    try t.expectEqual(@as(?i32, 120), offsetAt(t.io, a, &default_dirs, "Europe/Warsaw", at(2026, 7, 1, 12, 0)));
    try t.expectEqual(@as(?i32, 330), offsetAt(t.io, a, &default_dirs, "Asia/Kolkata", at(2026, 7, 1, 12, 0)));
    try t.expectEqual(@as(?i32, -300), offsetAt(t.io, a, &default_dirs, "America/New_York", at(2026, 11, 24, 12, 0)));
}

test "windows_says_the_offset_now_from_its_biases" {
    // Warsaw: bias -60, standard 0, daylight -60
    try t.expectEqual(@as(?i32, 120), windowsOffset(2, -60, 0, -60));
    try t.expectEqual(@as(?i32, 60), windowsOffset(1, -60, 0, -60));
    // a zone with no daylight saving: the bias alone
    try t.expectEqual(@as(?i32, -300), windowsOffset(0, 300, 0, -60));
    // New York in summer
    try t.expectEqual(@as(?i32, -240), windowsOffset(2, 300, 0, -60));
    try t.expectEqual(@as(?i32, null), windowsOffset(0xFFFFFFFF, -60, 0, -60));
}

test "the_computers_zone_reads_where_there_are_zone_files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // whatever it is, it is what /etc/localtime says (or nothing to read), at any moment
    const got = localZone(t.io, a, 1_780_000_000) orelse {
        try t.expect(offsetAt(t.io, a, &.{}, "", 1_780_000_000) == null);
        return;
    };
    var at_s: i64 = 0;
    while (at_s < 1_780_000_000 + 20 * 365 * 86400) : (at_s += 41 * 86400 + 3600) {
        const o = got.offsetAt(at_s);
        try t.expectEqual(offsetAt(t.io, a, &.{}, "", at_s).?, o);
        try t.expect(o >= -14 * 60 and o <= 14 * 60);
    }
}

test "a_zones_changes_are_what_its_file_says_at_each_moment" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = at(2026, 12, 24, 12, 0);
    for ([_][]const u8{
        "Europe/Warsaw",    "America/New_York",  "America/St_Johns", "Australia/Lord_Howe",
        "Asia/Kathmandu",   "Asia/Kolkata",      "Asia/Tokyo",       "Africa/Casablanca",
        "Europe/Istanbul",  "America/Sao_Paulo", "Europe/Dublin",    "Pacific/Apia",
        "Pacific/Auckland", "Antarctica/Troll",  "America/Caracas",  "Etc/GMT+12",
    }) |name| {
        const data = for (default_dirs) |d| {
            break Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(a, &.{ d, name }), a, .limited(1 << 20)) catch continue;
        } else return error.SkipZigTest;
        const z = zoneIn(a, data, now).?;
        // every change is one, and they are in order
        for (z.changes, 0..) |c, i| {
            try t.expect(c.min != if (i == 0) z.fixed else z.changes[i - 1].min);
            if (i > 0) try t.expect(c.at > z.changes[i - 1].at);
            try t.expectEqual(offsetIn(a, data, c.at).?, z.offsetAt(c.at));
            try t.expectEqual(offsetIn(a, data, c.at - 1).?, z.offsetAt(c.at - 1));
        }
        // and none is left out
        var at_s: i64 = 0;
        while (at_s < at(2056, 12, 31, 0, 0)) : (at_s += 9 * 86400 + 5 * 3600) try t.expectEqual(offsetIn(a, data, at_s).?, z.offsetAt(at_s));
        // the same zone all year, so a table is made anew once a year
        try t.expect(z.eql(zoneIn(a, data, at(2026, 1, 1, 0, 0)).?));
    }
}

test "a_moment_and_the_clock_go_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = at(2026, 12, 24, 12, 0);
    const poland = try ruleZone(a, "CET-1CEST,M3.5.0,M10.5.0/3", now);
    // a July moment and a December one
    try t.expectEqual(at(2026, 7, 10, 10, 0), poland.local(at(2026, 7, 10, 8, 0)));
    try t.expectEqual(at(2026, 12, 10, 9, 0), poland.local(at(2026, 12, 10, 8, 0)));
    // 00:30 in July is on its own day
    try t.expectEqual(util.daysFromCivil(2026, 7, 10), poland.day(at(2026, 7, 9, 22, 30)));
    try t.expectEqual(@as(u16, 30), poland.minute(at(2026, 7, 9, 22, 30)));
    try t.expectEqual(util.daysFromCivil(2026, 12, 9), poland.day(at(2026, 12, 9, 22, 30)));
    // the days of the changes themselves, to the minute
    try t.expectEqual(at(2026, 3, 29, 1, 59), poland.local(at(2026, 3, 29, 0, 59)));
    try t.expectEqual(at(2026, 3, 29, 3, 0), poland.local(at(2026, 3, 29, 1, 0)));
    try t.expectEqual(at(2026, 10, 25, 2, 59), poland.local(at(2026, 10, 25, 0, 59)));
    try t.expectEqual(at(2026, 10, 25, 2, 0), poland.local(at(2026, 10, 25, 1, 0)));
    // and back: a set time by its own day's offset
    try t.expectEqual(at(2026, 7, 10, 8, 0), poland.moment(at(2026, 7, 10, 10, 0)));
    try t.expectEqual(at(2026, 12, 10, 9, 0), poland.moment(at(2026, 12, 10, 10, 0)));
    // the start of the days of the changes
    try t.expectEqual(at(2026, 3, 28, 23, 0), poland.moment(at(2026, 3, 29, 0, 0)));
    try t.expectEqual(at(2026, 10, 24, 22, 0), poland.moment(at(2026, 10, 25, 0, 0)));
    // a time the night leaves out: with the offset before; one it has twice: the first
    try t.expectEqual(at(2026, 3, 29, 1, 30), poland.moment(at(2026, 3, 29, 2, 30)));
    try t.expectEqual(at(2026, 10, 25, 0, 30), poland.moment(at(2026, 10, 25, 2, 30)));
    // half an hour of daylight saving on an offset of half an hour
    const howe = try ruleZone(a, "<+1030>-10:30<+11>-11,M10.1.0,M4.1.0", now);
    try t.expectEqual(@as(i32, 660), howe.offsetAt(at(2026, 12, 10, 8, 0)));
    try t.expectEqual(@as(i32, 630), howe.offsetAt(at(2026, 7, 10, 8, 0)));
    try t.expectEqual(at(2026, 7, 9, 22, 0), howe.moment(at(2026, 7, 10, 8, 30)));
    // a clock that never changes
    const nepal = try ruleZone(a, "<+0545>-5:45", now);
    try t.expectEqual(0, nepal.changes.len);
    try t.expectEqual(at(2026, 7, 10, 13, 45), nepal.local(at(2026, 7, 10, 8, 0)));
    // utc_offset = +HH:MM: that offset, always
    const fixed: Zone = .{ .fixed = 60 };
    try t.expectEqual(at(2026, 7, 10, 9, 0), fixed.local(at(2026, 7, 10, 8, 0)));
    try t.expectEqual(at(2026, 7, 10, 8, 0), fixed.moment(at(2026, 7, 10, 9, 0)));
}

test "a_set_time_comes_on_its_day_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the tests' clock is Warsaw's
    const rule = try ruleZone(a, "CET-1CEST,M3.5.0,M10.5.0/3", at(2026, 12, 24, 12, 0));
    var m = at(2026, 1, 1, 0, 0);
    while (m < at(2027, 10, 1, 0, 0)) : (m += 1800) try t.expectEqual(rule.offsetAt(m), warsaw.offsetAt(m));
    const spring = util.daysFromCivil(2026, 3, 29);
    const autumn = util.daysFromCivil(2026, 10, 25);
    // a minute of a day, on and about the days the clocks change
    try t.expectEqual(at(2026, 3, 28, 7, 0), warsaw.on(spring - 1, 8 * 60));
    try t.expectEqual(at(2026, 3, 29, 6, 0), warsaw.on(spring, 8 * 60));
    try t.expectEqual(at(2026, 10, 24, 6, 0), warsaw.on(autumn - 1, 8 * 60));
    try t.expectEqual(at(2026, 10, 25, 7, 0), warsaw.on(autumn, 8 * 60));
    // the next one after a moment: across a change, and at the time itself
    try t.expectEqual(at(2026, 3, 29, 5, 0), warsaw.next(at(2026, 3, 28, 22, 0), 7 * 60));
    try t.expectEqual(at(2026, 10, 25, 6, 0), warsaw.next(at(2026, 10, 24, 21, 0), 7 * 60));
    try t.expectEqual(at(2026, 10, 26, 6, 0), warsaw.next(at(2026, 10, 25, 6, 0), 7 * 60));
    // 02:30 on the spring night, which has none: 03:30
    try t.expectEqual(at(2026, 3, 29, 1, 30), warsaw.next(at(2026, 3, 28, 22, 0), 150));
    try t.expectEqual(at(2026, 3, 30, 0, 30), warsaw.next(at(2026, 3, 29, 1, 30), 150));
    // 02:30 on the autumn night, which has two: the first, then the second
    try t.expectEqual(at(2026, 10, 25, 0, 30), warsaw.next(at(2026, 10, 24, 21, 0), 150));
    try t.expectEqual(at(2026, 10, 25, 1, 30), warsaw.next(at(2026, 10, 25, 0, 45), 150));
    try t.expectEqual(at(2026, 10, 26, 1, 30), warsaw.next(at(2026, 10, 25, 1, 30), 150));
    // a day no zone skips a time in: `next` is `on`, today or tomorrow
    const fixed: Zone = .{ .fixed = -210 };
    try t.expectEqual(at(2026, 7, 10, 11, 0), fixed.next(at(2026, 7, 10, 10, 59), 7 * 60 + 30));
    try t.expectEqual(at(2026, 7, 11, 11, 0), fixed.next(at(2026, 7, 10, 11, 0), 7 * 60 + 30));
}

test "the_pages_get_the_changes_of_the_years_about_now" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = at(2026, 12, 24, 12, 0);
    var out: std.ArrayList(u8) = .empty;
    const poland = try ruleZone(a, "CET-1CEST,M3.5.0,M10.5.0/3", now);
    try poland.changesJson(&out, a, now);
    // from March 2016 to October 2028, two a year, after the offset before them
    try t.expect(std.mem.startsWith(u8, out.items, ",\"utc_changes\":[[0,60],[1459040400,120],[1477789200,60],"));
    try t.expect(std.mem.indexOf(u8, out.items, ",[1774746000,120],[1792890000,60],") != null);
    try t.expect(std.mem.endsWith(u8, out.items, ",[1856394000,60]]"));
    try t.expectEqual(1 + 2 * 13, std.mem.count(u8, out.items, "[") - 1);
    // small: the desk asks for its state often
    try t.expect(out.items.len < 512);
    // a clock that doesn't change has none, nor has a fixed offset
    out.clearRetainingCapacity();
    try (try ruleZone(a, "IST-5:30", now)).changesJson(&out, a, now);
    try (Zone{ .fixed = 60 }).changesJson(&out, a, now);
    try t.expectEqualStrings("", out.items);
    // the south's year starts in daylight time
    try (try ruleZone(a, "AEST-10AEDT,M10.1.0,M4.1.0/3", now)).changesJson(&out, a, now);
    try t.expect(std.mem.startsWith(u8, out.items, ",\"utc_changes\":[[0,660],["));
}

test "on_windows_the_computers_zone_is_what_its_clocks_say" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const k = struct {
        extern "kernel32" fn GetSystemTime(out: *win.SystemTime) callconv(.winapi) void;
        extern "kernel32" fn GetLocalTime(out: *win.SystemTime) callconv(.winapi) void;
    };
    // the local clock less the UTC clock, read within one minute
    var utc: win.SystemTime = undefined;
    var local: win.SystemTime = undefined;
    var again: win.SystemTime = undefined;
    var tries: u8 = 0;
    while (true) : (tries += 1) {
        k.GetSystemTime(&utc);
        k.GetLocalTime(&local);
        k.GetSystemTime(&again);
        if (utc.minute == again.minute or tries == 5) break;
    }
    var want: i32 = (@as(i32, local.hour) * 60 + local.minute) - (@as(i32, utc.hour) * 60 + utc.minute);
    if (want > 14 * 60) want -= 24 * 60;
    if (want < -14 * 60) want += 24 * 60;
    const now = util.nowSeconds(t.io);
    const z = localZone(t.io, t.allocator, now).?;
    defer t.allocator.free(z.changes);
    try t.expectEqual(want, z.offsetAt(now));
}

test "windows_gives_the_offset_on_another_day_by_its_rule" {
    const rule_day = struct {
        // the `n`th (5: last) weekday `dow` (0: Sunday) of `month` at `hour`
        fn f(month: u16, dow: u16, n: u16, hour: u16) win.SystemTime {
            return .{ .year = 0, .month = month, .day_of_week = dow, .day = n, .hour = hour, .minute = 0, .second = 0, .ms = 0 };
        }
    }.f;
    // Warsaw: daylight time from the last Sunday of March 02:00 to the last of October 03:00
    const wstd = rule_day(10, 0, 5, 3);
    const wdst = rule_day(3, 0, 5, 2);
    try t.expectEqual(@as(?i32, 60), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 1, 10, 8, 0)));
    try t.expectEqual(@as(?i32, 120), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 4, 2, 7, 0)));
    try t.expectEqual(@as(?i32, 60), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 3, 28, 0, 59)));
    try t.expectEqual(@as(?i32, 120), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 3, 28, 1, 0)));
    try t.expectEqual(@as(?i32, 120), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 10, 31, 0, 59)));
    try t.expectEqual(@as(?i32, 60), windowsOffsetAt(-60, 0, -60, wstd, wdst, at(2027, 10, 31, 1, 0)));
    // New York: the second Sunday of March to the first of November, 02:00
    const nstd = rule_day(11, 0, 1, 2);
    const ndst = rule_day(3, 0, 2, 2);
    try t.expectEqual(@as(?i32, -300), windowsOffsetAt(300, 0, -60, nstd, ndst, at(2027, 3, 14, 6, 59)));
    try t.expectEqual(@as(?i32, -240), windowsOffsetAt(300, 0, -60, nstd, ndst, at(2027, 3, 14, 7, 0)));
    try t.expectEqual(@as(?i32, -300), windowsOffsetAt(300, 0, -60, nstd, ndst, at(2027, 11, 7, 6, 0)));
    // Sydney: daylight time across the new year
    const sstd = rule_day(4, 0, 1, 3);
    const sdst = rule_day(10, 0, 1, 2);
    try t.expectEqual(@as(?i32, 660), windowsOffsetAt(-600, 0, -60, sstd, sdst, at(2027, 1, 10, 0, 0)));
    try t.expectEqual(@as(?i32, 600), windowsOffsetAt(-600, 0, -60, sstd, sdst, at(2027, 7, 10, 0, 0)));
    // no daylight saving: the bias alone; dates of one year only: not by rule
    try t.expectEqual(@as(?i32, -300), windowsOffsetAt(300, 0, 0, rule_day(0, 0, 0, 0), rule_day(0, 0, 0, 0), at(2027, 7, 10, 0, 0)));
    var once = wdst;
    once.year = 2027;
    try t.expectEqual(@as(?i32, null), windowsOffsetAt(-60, 0, -60, wstd, once, at(2027, 7, 10, 0, 0)));
    // and its zone has the changes of that rule
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = at(2026, 12, 24, 12, 0);
    try t.expect(windowsZone(a, -60, 0, -60, wstd, wdst, now).?.eql(try ruleZone(a, "CET-1CEST,M3.5.0,M10.5.0/3", now)));
    try t.expect(windowsZone(a, 300, 0, -60, nstd, ndst, now).?.eql(try ruleZone(a, "EST5EDT,M3.2.0,M11.1.0", now)));
    try t.expect(windowsZone(a, -600, 0, -60, sstd, sdst, now).?.eql(try ruleZone(a, "AEST-10AEDT,M10.1.0,M4.1.0/3", now)));
    try t.expect(windowsZone(a, 300, 0, 0, rule_day(0, 0, 0, 0), rule_day(0, 0, 0, 0), now).?.eql(.{ .fixed = -300 }));
    try t.expect(windowsZone(a, -60, 0, -60, wstd, once, now) == null);
}
