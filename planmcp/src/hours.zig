//! OpenStreetMap opening_hours: a parser and evaluator of the subset of
//! the spec's section 7 (pure), and the open_at tool.
//!
//! A value is read into rules (section 7.2), a span past midnight adding
//! a wrapped rule after its own (7.3). A day is evaluated by walking the
//! rules whose dates match it (7.4) at each point where some span starts
//! or ends; a public or school holiday that isn't known is evaluated both
//! ways (7.6). Times are wall-clock times at the place: local seconds
//! (as if UTC), days since 1970.
const std = @import("std");
const Allocator = std.mem.Allocator;
const env = @import("env.zig");
const fetch = @import("fetch.zig");
const jv = @import("jv.zig");
const out = @import("out.zig");
const geo = @import("geo.zig");
const when = @import("when.zig");
const tz = @import("tz.zig");
const sun = @import("sun.zig");
const geocode = @import("geocode.zig");
const holidays = @import("holidays.zig");
const Env = env.Env;
const Error = env.Error;
const Result = env.Result;

pub const State = enum { open, closed, unknown };
pub const Flags = packed struct { hours_unspecified: bool = false, holiday_not_in_value: bool = false, one_digit_hour: bool = false, open_end: bool = false, depends_on_holiday: bool = false, depends_on_school_holiday: bool = false, needs_sun: bool = false, only_closed: bool = false };
pub const Ctx = struct {
    /// Whether a local day (days since 1970) is a public holiday at the
    /// place, and its name; null: not known for any day. Sights,
    /// services and open_at set it to holidays.ctxFn with a
    /// *const holidays.Table as holiday_ctx.
    holiday: ?*const fn (ctx: ?*const anyopaque, day: i64) env.HolidayAnswer = null,
    holiday_ctx: ?*const anyopaque = null,
    /// For sunrise rules: the place and its zone.
    point: ?geo.Point = null,
    zone: ?tz.Zone = null,
};
/// Why a value is outside the subset: `invalid` false is a feature
/// planmcp doesn't read (`detail` names it, as "week numbers"); true is
/// a value that doesn't read at all (`detail` is the part found there).
/// `position` counts characters from 0.
pub const Bad = struct { invalid: bool, detail: []const u8, position: usize };

/// How a rule came (section 7.2): first or after `;`, after a
/// rule-separating `,`, right after `||`, or split off a span past
/// midnight to match the next day (section 7.3).
pub const Kind = enum { normal, additional, fallback, wrapped };
pub const Event = enum { none, sunrise, sunset, dawn, dusk };
/// A time of day: minutes after midnight (event none; up to 48:00), or
/// an event moved by `min` minutes.
pub const Time = struct { event: Event = .none, min: i32 = 0 };
/// `from-to`, `from-to+` (plus: no closing time after `to`), or `from+`
/// (to null).
pub const TimeSpan = struct { from: Time, to: ?Time = null, plus: bool = false };
/// Months (`from_d` 0: whole months) or month days; either may wrap the
/// year.
pub const MonthRange = struct {
    from_m: u8,
    from_d: u8 = 0,
    to_m: u8,
    to_d: u8 = 0,

    pub fn has(r: MonthRange, m: u8, d: u8) bool {
        if (r.from_d == 0) return if (r.from_m <= r.to_m) m >= r.from_m and m <= r.to_m else m >= r.from_m or m <= r.to_m;
        const x = @as(u16, m) * 32 + d;
        const lo = @as(u16, r.from_m) * 32 + r.from_d;
        const hi = @as(u16, r.to_m) * 32 + r.to_d;
        return if (lo <= hi) x >= lo and x <= hi else x >= lo or x <= hi;
    }
};
pub const DayItem = union(enum) {
    /// Monday 0 .. Sunday 6; a range may wrap the week (Fr-Mo).
    weekdays: struct { from: u3, to: u3 },
    /// A weekday's ranks in its month: bits 0..4 the 1st..5th, bits
    /// 5..9 the last..5th from the end.
    nth: struct { wd: u3, ranks: u10 },
    ph,
    sh,

    pub fn matches(it: DayItem, d: i64, ph: bool, sh: bool) bool {
        return switch (it) {
            .weekdays => |w| inWeek(mondayFirst(d), w.from, w.to),
            .nth => |n| mondayFirst(d) == n.wd and (n.ranks & rankBits(d)) != 0,
            .ph => ph,
            .sh => sh,
        };
    }
};
pub const Holy = enum { ph, sh };

/// One rule of a value (section 7.2).
pub const Rule = struct {
    kind: Kind = .normal,
    state: State = .open,
    comment: []const u8 = "",
    months: []const MonthRange = &.{},
    /// ORed
    days: []const DayItem = &.{},
    /// `PH Su`: the holiday and one of `days`.
    holiday_and: ?Holy = null,
    /// Empty: the whole day. A wrapped rule has only the spans that
    /// pass midnight, read as their part after it.
    times: []const TimeSpan = &.{},
    /// 24/7
    always: bool = false,

    pub fn hasDates(r: Rule) bool {
        return r.months.len > 0 or r.days.len > 0 or r.holiday_and != null;
    }

    /// Whether the rule's dates select day `d`, given whether it is a
    /// public and a school holiday. A wrapped rule is asked about the
    /// day before.
    pub fn matches(r: Rule, d: i64, ph: bool, sh: bool) bool {
        if (r.months.len > 0) {
            const c = tz.civil(d);
            const in_months = for (r.months) |m| {
                if (m.has(c.m, c.d)) break true;
            } else false;
            if (!in_months) return false;
        }
        if (r.holiday_and) |h| if (!(if (h == .ph) ph else sh)) return false;
        if (r.days.len == 0) return true;
        for (r.days) |it| if (it.matches(d, ph, sh)) return true;
        return false;
    }
};
/// `rules` includes the wrapped rules, each right after its own.
pub const Parsed = struct {
    raw: []const u8,
    rules: []const Rule,
    has_ph: bool,
    has_open: bool,
    has_sh: bool = false,
    /// Some span follows sunrise, sunset, dawn or dusk.
    has_sun: bool = false,
    /// A one-digit hour was read (9:00).
    one_digit_hour: bool = false,
    /// The value is only a comment.
    note_only: bool = false,
};

/// error.Unreadable with `bad` set when the value is outside the subset.
pub fn parse(a: Allocator, raw: []const u8, bad: *Bad) error{ Unreadable, OutOfMemory }!Parsed {
    bad.* = .{ .invalid = true, .detail = "", .position = 0 };
    const toks = try tokenize(a, raw);
    var p: Parser = .{ .a = a, .raw = raw, .toks = toks, .bad = bad };
    var rules: std.ArrayList(Rule) = .empty;
    if (p.kindAt(0) == .end) return p.fail(0);
    var kind: Kind = .normal;
    while (true) {
        const r = try p.rule(kind);
        try rules.append(a, r);
        if (try wrappedOf(a, r)) |w| try rules.append(a, w);
        switch (p.kindAt(0)) {
            .end => break,
            .semi => {
                p.i += 1;
                if (p.kindAt(0) == .end) break;
                kind = .normal;
            },
            .oror => {
                p.i += 1;
                kind = .fallback;
            },
            .comma => {
                if (p.last == .dates or p.last == .none or !startsRule(p.kindAt(1))) return p.fail(p.i + 1);
                p.i += 1;
                // a rule added to a fallback is part of the fallback (as
                // opening_hours.js reads `A || B, C`); neither resets
                kind = if (kind == .fallback) .fallback else .additional;
            },
            else => return p.fail(p.i),
        }
    }
    var parsed: Parsed = .{ .raw = raw, .rules = rules.items, .has_ph = false, .has_open = false, .one_digit_hour = p.one_digit };
    for (rules.items) |r| {
        if (r.state != .closed) parsed.has_open = true;
        if (r.holiday_and == .ph) parsed.has_ph = true;
        if (r.holiday_and == .sh) parsed.has_sh = true;
        for (r.days) |it| switch (it) {
            .ph => parsed.has_ph = true,
            .sh => parsed.has_sh = true,
            else => {},
        };
        for (r.times) |s| {
            if (s.from.event != .none) parsed.has_sun = true;
            if (s.to) |t| if (t.event != .none) {
                parsed.has_sun = true;
            };
        }
    }
    parsed.note_only = toks[0].kind == .comment and (toks[1].kind == .end or (toks[1].kind == .semi and toks[2].kind == .end));
    return parsed;
}

/// `holiday`: the day's holiday name from Ctx.holiday (holidayName), ""
/// when none. `unsure_day` is the day whose holiday flag depends_on_holiday is
/// about; `no_sun` says the hours follow an event that doesn't happen
/// that day (polar); `note_only` that the value is only a comment.
pub const At = struct { state: State, comment: []const u8 = "", flags: Flags = .{}, until: ?i64 = null, holiday: []const u8 = "", unsure_day: i64 = 0, no_sun: bool = false, note_only: bool = false };

/// The state at local wall time `local` (local seconds), and until when
/// it holds (local seconds; searched up to 14 days).
pub fn at(a: Allocator, p: *const Parsed, local: i64, ctx: Ctx) error{OutOfMemory}!At {
    const d = @divFloor(local, 86400);
    const s = local - d * 86400;
    const segs = try view(a, p, d, ctx);
    var idx: usize = 0;
    for (segs, 0..) |sg, i| if (sg.from <= s and s < sg.to) {
        idx = i;
        break;
    };
    const pt = segs[idx].pt;
    var r: At = .{ .state = pt.state, .comment = pt.comment, .flags = pt.flags, .unsure_day = pt.unsure_day, .no_sun = pt.no_sun };
    if (ctx.holiday) |f| {
        const h = f(ctx.holiday_ctx, d);
        r.holiday = try holidayName(a, h);
        if (h.is == .yes and !p.has_ph and !pt.always) r.flags.holiday_not_in_value = true;
    }
    if (p.one_digit_hour) r.flags.one_digit_hour = true;
    r.note_only = p.note_only and r.state == .unknown;
    r.until = until: {
        for (segs[idx + 1 ..]) |n| if (n.pt.state != r.state) break :until d * 86400 + n.from;
        var k: i64 = 1;
        while (k <= 14) : (k += 1) {
            for (try view(a, p, d + k, ctx)) |n| if (n.pt.state != r.state) break :until (d + k) * 86400 + n.from;
        }
        break :until null;
    };
    return r;
}

/// The name a day's holiday is shown with: as the ctx gives it when the
/// day is one; a regional day whose region isn't known says so.
fn holidayName(a: Allocator, h: env.HolidayAnswer) error{OutOfMemory}![]const u8 {
    if (h.name.len == 0) return "";
    return switch (h.is) {
        .yes => h.name,
        .unknown => try std.fmt.allocPrint(a, "{s} (in some regions)", .{h.name}),
        .no => "",
    };
}

/// `flags` and `no_sun` say why an unknown span is unknown (open_end,
/// depends_on_holiday, depends_on_school_holiday, needs_sun,
/// only_closed) and mark an open span with no times (hours_unspecified).
pub const Span = struct { from: u32, to: u32, state: State, comment: []const u8 = "", flags: Flags = .{}, no_sun: bool = false }; // seconds of the day, to <= 86400

/// The day's spans from 00:00 to 24:00, merged, the night before's
/// spill-over included.
pub fn day(a: Allocator, p: *const Parsed, d: i64, ctx: Ctx) error{OutOfMemory}![]const Span {
    const segs = try view(a, p, d, ctx);
    var list: std.ArrayList(Span) = .empty;
    for (segs) |sg| {
        const sp: Span = .{ .from = @intCast(sg.from), .to = @intCast(sg.to), .state = sg.pt.state, .comment = sg.pt.comment, .flags = sg.pt.flags, .no_sun = sg.pt.no_sun };
        if (list.items.len > 0) {
            const last = &list.items[list.items.len - 1];
            if (last.state == sp.state and std.mem.eql(u8, last.comment, sp.comment) and flagBits(last.flags) == flagBits(sp.flags) and last.no_sun == sp.no_sun) {
                last.to = sp.to;
                continue;
            }
        }
        try list.append(a, sp);
    }
    return list.items;
}

/// The bytes of a value's comment `why` quotes.
const max_said = 200;

/// The sentence for an unknown state, a Bad, or a flag: for unknown,
/// the reason; then the flags that qualify a state. "" when there is
/// nothing to say.
pub fn why(a: Allocator, r: At) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (r.state == .unknown) {
        const f = r.flags;
        // the value's own text, bounded like a name (open_at's `comment`
        // has it whole)
        const said = try out.oneLine(a, out.cut(r.comment, max_said));
        try parts.append(a, if (r.note_only)
            try std.fmt.allocPrint(a, "The hours are a note: \"{s}\".", .{said})
        else if (f.depends_on_holiday)
            try std.fmt.allocPrint(a, "It depends on whether {s} is a public holiday there, which planmcp couldn't check.", .{try when.fmtDate(a, r.unsure_day)})
        else if (f.depends_on_school_holiday)
            "It depends on school holidays, which planmcp doesn't know."
        else if (f.needs_sun)
            "The hours depend on sunrise or sunset, which need the place's lat, lon and time zone."
        else if (r.no_sun)
            "The hours depend on sunrise or sunset, and there is none there that day."
        else if (f.open_end)
            "The closing time is not given."
        else if (f.only_closed)
            "Only closed times are tagged."
        else if (r.comment.len > 0)
            try std.fmt.allocPrint(a, "Unknown: \"{s}\".", .{said})
        else
            "The hours mark this time as unknown.");
    } else if (r.flags.hours_unspecified) try parts.append(a, "Open, no times are tagged.");
    if (r.flags.holiday_not_in_value) try parts.append(a, try std.fmt.allocPrint(a, "It is a public holiday ({s}) and the hours don't say how holidays go; they may differ.", .{r.holiday}));
    if (r.flags.one_digit_hour) try parts.append(a, "The hours are written loosely (9:00 for 09:00); read as meant.");
    return std.mem.join(a, " ", parts.items);
}

pub fn badWhy(a: Allocator, b: Bad) ![]const u8 {
    if (b.invalid) return std.fmt.allocPrint(a, "These hours aren't in a form planmcp can read (at character {d}): check them before going.", .{b.position + 1});
    return std.fmt.allocPrint(a, "These hours use {s}, which planmcp can't read: check them before going.", .{b.detail});
}

pub const OpenAtIn = struct { opening_hours: []const u8, at: []const u8 = "", days: u8 = 1, lat: ?f64 = null, lon: ?f64 = null, country: []const u8 = "", region: []const u8 = "" };

/// The source of an answer that used no service.
pub const src_value = "Opening hours: the value given (OpenStreetMap syntax).";

const OpenAtDay = struct { date: []const u8, weekday: []const u8, holiday: ?[]const u8 = null, hours: []const u8 };
const OpenAtOut = struct {
    raw: []const u8,
    at: ?[]const u8 = null,
    state: []const u8,
    until: ?[]const u8 = null,
    holiday: ?[]const u8 = null,
    comment: ?[]const u8 = null,
    why: ?[]const u8 = null,
    note: ?[]const u8 = null,
    days: ?[]const OpenAtDay = null,
    more: ?u32 = null,
    source: []const u8,
};

pub fn runOpenAt(e: *Env, a: Allocator, in: OpenAtIn) Error!Result {
    // the input
    if (std.mem.trim(u8, in.opening_hours, " \t\r\n").len == 0) return e.fail(a, "open_at needs opening_hours, as Mo-Fr 09:00-17:00.", .{});
    if (in.opening_hours.len > 1024) return e.fail(a, "open_at: opening_hours is too long.", .{});
    if (in.days > 7) return e.fail(a, "open_at: days is a whole number from 0 to 7.", .{});
    if ((in.lat == null) != (in.lon == null)) return e.fail(a, "open_at needs both lat and lon, or neither.", .{});
    var point: ?geo.Point = null;
    if (in.lat) |lat| {
        const lon = in.lon.?;
        if (!(lat >= -90 and lat <= 90) or !(lon >= -180 and lon <= 180)) return e.fail(a, "open_at: lat is from -90 to 90 and lon from -180 to 180.", .{});
        point = .{ .lat = lat, .lon = lon };
    }
    var country = std.mem.trim(u8, in.country, " ");
    if (country.len > 0) {
        if (country.len != 2 or !std.ascii.isAlphabetic(country[0]) or !std.ascii.isAlphabetic(country[1])) return e.fail(a, "open_at: country is a two-letter code, as PL.", .{});
        country = try std.ascii.allocUpperString(a, country);
    }
    var region = std.mem.trim(u8, in.region, " ");
    if (region.len > 0) {
        if (!isRegion(region)) return e.fail(a, "open_at: region is a code as DE-BY.", .{});
        region = try std.ascii.allocUpperString(a, region);
        if (country.len == 0) {
            country = region[0..2];
        } else if (!std.mem.eql(u8, country, region[0..2])) return e.fail(a, "open_at: region {s} is not in {s}.", .{ region, country });
    }
    const at_text = std.mem.trim(u8, in.at, " \t");
    const spec: when.Spec = if (at_text.len == 0) .now else when.parseTime(at_text) orelse
        return e.fail(a, "open_at: at is a time as 2026-12-07T10:00, 10:00 or now.", .{});

    // the value; an unreadable one needs nothing else
    var bad: Bad = undefined;
    const parsed = parse(a, in.opening_hours, &bad) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return .{ .text = try out.json(a, OpenAtOut{ .raw = in.opening_hours, .state = "unknown", .why = try badWhy(a, bad), .source = src_value }) },
    };

    // the place: its zone and country; without them a dated `at` is
    // still read as wall time
    var used_transitous = false;
    var zone: ?tz.Zone = null;
    var zone_known = false;
    var zone_name: []const u8 = "";
    var zone_note: []const u8 = "";
    if (point) |pt| {
        if (geocode.pointInfo(e, a, pt)) |info| {
            used_transitous = true;
            if (country.len == 0 and info.country.len == 2) country = try std.ascii.allocUpperString(a, info.country);
            if (info.tz.len > 0) {
                const z = when.zoneOf(info.tz);
                zone = z.zone;
                zone_known = z.known;
                zone_name = info.tz;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => {
                if (spec == .now or spec == .clock) return error.Failed;
                zone_note = try std.fmt.allocPrint(a, "The place's time zone couldn't be looked up: {s}", .{e.why});
            },
        }
    }

    // the time asked, as wall-clock time there
    if (zone == null and (spec == .now or spec == .clock)) {
        if (point != null) return e.fail(a, "open_at couldn't find the time zone at lat and lon; give at with a date, as 2026-12-07T10:00.", .{});
        if (spec == .now) return e.fail(a, "open_at needs at, or lat and lon for now.", .{});
        return e.fail(a, "open_at: at needs a date (2026-12-07T10:00) when lat and lon aren't given.", .{});
    }
    // a wall time the spring change skips is read as the hour after, as
    // sights and services read it
    const local: i64 = switch (spec) {
        .now => zone.?.toLocal(e.now()),
        .clock => |c| blk: {
            const z = zone.?;
            break :blk z.toLocal(z.toUtc(@divFloor(z.toLocal(e.now()), 86400) * 86400 + c));
        },
        .local => |l| if (zone) |z| z.toLocal(z.toUtc(l)) else l,
        .instant => |t| if (zone) |z| z.toLocal(t) else writtenWall(at_text) orelse t,
    };
    const d = @divFloor(local, 86400);
    // the instant asked, when there is one: in the repeated autumn hour
    // the wall time alone doesn't say which offset
    const t_at: ?i64 = switch (spec) {
        .now => e.now(),
        .instant => |t| t,
        else => null,
    };

    // holidays of the days evaluated and the day before (for a night
    // that passes midnight)
    var table: holidays.Table = undefined;
    var have_table = false;
    var used_nominatim = false;
    var hol_note: []const u8 = "";
    if (country.len == 2) {
        const to_day = d + @max(14, @as(i64, in.days) - 1);
        if (loadHolidays(e, a, country, region, d, to_day)) |t| {
            table = t;
            have_table = true;
            if (table.region.len == 0) if (point) |pt| if (holidays.regionalIn(table.list, table.first_day, table.last_day)) {
                if (geocode.regionAt(e, a, pt)) |found| {
                    used_nominatim = true;
                    if (found) |code| table.region = code;
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => hol_note = try std.fmt.allocPrint(a, "Public holidays couldn't be read: {s}", .{e.why}),
        }
    }
    // an unknown zone is UTC, and so are the events then: the whole
    // answer is in UTC wall time
    const ctx: Ctx = .{
        .holiday = if (have_table) holidays.ctxFn else null,
        .holiday_ctx = if (have_table) @ptrCast(&table) else null,
        .point = point,
        .zone = zone,
    };

    // the answer
    const r = try at(a, &parsed, local, ctx);
    var days: std.ArrayList(OpenAtDay) = .empty;
    var k: i64 = 0;
    while (k < in.days) : (k += 1) {
        const dd = d + k;
        var item: OpenAtDay = .{ .date = try when.fmtDate(a, dd), .weekday = when.weekdayName(dd), .hours = try dayText(a, try day(a, &parsed, dd, ctx)) };
        if (ctx.holiday) |f| {
            const name = try holidayName(a, f(ctx.holiday_ctx, dd));
            if (name.len > 0) item.holiday = name;
        }
        try days.append(a, item);
    }
    var notes: std.ArrayList([]const u8) = .empty;
    const said = try why(a, r);
    if (r.state != .unknown and said.len > 0) try notes.append(a, said);
    if (zone_note.len > 0) try notes.append(a, zone_note);
    if (zone == null) {
        try notes.append(a, "Times are local at the place.");
    } else if (!zone_known) try notes.append(a, try std.fmt.allocPrint(a, "Times are in UTC: the place's time zone ({s}) is unknown to planmcp.", .{out.cut(zone_name, 64)}));
    if (hol_note.len > 0) try notes.append(a, hol_note);
    const source = try out.sources(a, &.{
        if (used_transitous) out.src_transitous else "",
        if (used_nominatim) out.src_nominatim else "",
        if (have_table) out.src_nager else "",
    });
    const answer: OpenAtOut = .{
        .raw = in.opening_hours,
        .at = if (zone != null and t_at != null) try when.fmtLocal(a, zone.?, t_at.?) else try fmtTime(a, zone, local),
        .state = @tagName(r.state),
        .until = if (r.until) |u| try fmtTime(a, zone, u) else null,
        .holiday = if (r.holiday.len > 0) r.holiday else null,
        .comment = if (r.comment.len > 0) r.comment else null,
        .why = if (r.state == .unknown) said else null,
        .note = if (notes.items.len > 0) try std.mem.join(a, " ", notes.items) else null,
        .days = if (days.items.len > 0) days.items else null,
        .source = if (source.len > 0) source else src_value,
    };
    const text = out.fit(a, answer, "days", e.cfg.max_output) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooBig => return e.fail(a, "The answer would be too long; ask for less.", .{}),
    };
    return .{ .text = text };
}

/// The public holidays for open_at, sights and services: days `d` - 1
/// (a night that passes midnight) to `to_day`. On 1 January, when the
/// year before can't be read, the table starts at `d`.
pub fn loadHolidays(e: *Env, a: Allocator, country: []const u8, region: []const u8, d: i64, to_day: i64) Error!holidays.Table {
    return holidays.load(e, a, country, region, d - 1, to_day) catch |err| {
        if (err == error.OutOfMemory or tz.civil(d - 1).y == tz.civil(d).y) return err;
        return holidays.load(e, a, country, region, d, to_day);
    };
}

/// judge doesn't evaluate longer values (OSM allows 255 characters,
/// about 1020 bytes); a value from a service may be far longer.
const max_judge = 4096;

/// What sights and services use: evaluates `raw` at `local` with ctx,
/// fills the item's open/until/why/note fields' values. `zone` writes
/// `until` with its offset (without one, as wall time); until is left
/// out past 7 days and for unknown.
pub fn judge(a: Allocator, raw: []const u8, local: i64, zone: ?tz.Zone, ctx: Ctx) !Judged {
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .{ .open = "unknown", .why = "No opening hours are tagged." };
    if (raw.len > max_judge) return .{ .open = "unknown", .why = "The opening hours are too long to read; see the map." };
    var bad: Bad = undefined;
    const p = parse(a, raw, &bad) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return .{ .open = "unknown", .why = try badWhy(a, bad) },
    };
    const r = try at(a, &p, local, ctx);
    var j: Judged = .{ .open = @tagName(r.state) };
    if (r.state == .unknown) {
        j.why = try why(a, r);
    } else {
        if (r.until) |u| if (u - local <= 7 * 86400) {
            j.until = try fmtTime(a, zone, u);
        };
        const s = try why(a, r);
        if (s.len > 0) j.note = s;
    }
    return j;
}

pub const Judged = struct { open: []const u8, until: ?[]const u8 = null, why: ?[]const u8 = null, note: ?[]const u8 = null };

// ---- reading a value ----

const Tk = enum { weekday, month, ph, sh, number, time, event, modifier, comment, always, dash, plus, comma, semi, oror, colon, lbr, rbr, lpar, rpar, slash, week, easter, dayword, bad, end };

/// `val`: a weekday (Monday 0), month (1..12), number, time (minutes),
/// event (Event) or modifier (State); `wide`: the digits of a number or
/// of a time's hour.
const Tok = struct { kind: Tk, pos: usize, len: usize, val: i32 = 0, wide: u8 = 0 };

/// White space is skipped. A character that starts no token ends the
/// list with a `bad` token there.
fn tokenize(a: Allocator, raw: []const u8) error{OutOfMemory}![]const Tok {
    var list: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            ' ', '\t', '\r', '\n' => {
                i += 1;
                continue;
            },
            else => {},
        }
        const t = lex(raw, i);
        try list.append(a, t);
        if (t.kind == .bad) break;
        i = t.pos + t.len;
    }
    try list.append(a, .{ .kind = .end, .pos = raw.len, .len = 0 });
    return list.items;
}

fn lex(raw: []const u8, i: usize) Tok {
    const c = raw[i];
    const bad: Tok = .{ .kind = .bad, .pos = i, .len = 1 };
    if (c == '"') {
        const close = std.mem.indexOfScalarPos(u8, raw, i + 1, '"') orelse return bad;
        return .{ .kind = .comment, .pos = i, .len = close + 1 - i };
    }
    if (std.ascii.isDigit(c)) {
        if (std.mem.startsWith(u8, raw[i..], "24/7") and (i + 4 == raw.len or !std.ascii.isDigit(raw[i + 4])))
            return .{ .kind = .always, .pos = i, .len = 4 };
        const j = digitsEnd(raw, i);
        if (j + 1 < raw.len and raw[j] == ':' and std.ascii.isDigit(raw[j + 1])) {
            const k = digitsEnd(raw, j + 1);
            if (j - i > 2 or k - (j + 1) != 2) return bad;
            const h = number(raw[i..j]);
            const m = number(raw[j + 1 .. k]);
            if (m > 59) return bad;
            return .{ .kind = .time, .pos = i, .len = k - i, .val = h * 60 + m, .wide = @intCast(j - i) };
        }
        if (j - i > 4) return bad;
        return .{ .kind = .number, .pos = i, .len = j - i, .val = number(raw[i..j]), .wide = @intCast(j - i) };
    }
    if (std.ascii.isAlphabetic(c)) {
        var j = i;
        while (j < raw.len and std.ascii.isAlphabetic(raw[j])) j += 1;
        var t = word(raw[i..j]) orelse return .{ .kind = .bad, .pos = i, .len = j - i };
        t.pos = i;
        t.len = j - i;
        return t;
    }
    const kind: Tk = switch (c) {
        '-' => .dash,
        '+' => .plus,
        ',' => .comma,
        ';' => .semi,
        ':' => .colon,
        '[' => .lbr,
        ']' => .rbr,
        '(' => .lpar,
        ')' => .rpar,
        '/' => .slash,
        '|' => return if (i + 1 < raw.len and raw[i + 1] == '|') .{ .kind = .oror, .pos = i, .len = 2 } else bad,
        else => return bad,
    };
    return .{ .kind = kind, .pos = i, .len = 1 };
}

fn digitsEnd(raw: []const u8, from: usize) usize {
    var j = from;
    while (j < raw.len and std.ascii.isDigit(raw[j])) j += 1;
    return j;
}

/// At most 4 digits.
fn number(s: []const u8) i32 {
    var n: i32 = 0;
    for (s) |ch| n = n * 10 + (ch - '0');
    return n;
}

/// The words of the subset, case as written in OSM; others are bad.
fn word(w: []const u8) ?Tok {
    const Entry = struct { []const u8, Tk, i32 };
    const words = [_]Entry{
        .{ "Mo", .weekday, 0 },       .{ "Tu", .weekday, 1 },    .{ "We", .weekday, 2 },      .{ "Th", .weekday, 3 },
        .{ "Fr", .weekday, 4 },       .{ "Sa", .weekday, 5 },    .{ "Su", .weekday, 6 },      .{ "Jan", .month, 1 },
        .{ "Feb", .month, 2 },        .{ "Mar", .month, 3 },     .{ "Apr", .month, 4 },       .{ "May", .month, 5 },
        .{ "Jun", .month, 6 },        .{ "Jul", .month, 7 },     .{ "Aug", .month, 8 },       .{ "Sep", .month, 9 },
        .{ "Oct", .month, 10 },       .{ "Nov", .month, 11 },    .{ "Dec", .month, 12 },      .{ "PH", .ph, 0 },
        .{ "SH", .sh, 0 },            .{ "sunrise", .event, 1 }, .{ "sunset", .event, 2 },    .{ "dawn", .event, 3 },
        .{ "dusk", .event, 4 },       .{ "open", .modifier, 0 }, .{ "closed", .modifier, 1 }, .{ "off", .modifier, 1 },
        .{ "unknown", .modifier, 2 }, .{ "week", .week, 0 },     .{ "easter", .easter, 0 },   .{ "day", .dayword, 0 },
        .{ "days", .dayword, 0 },
    };
    for (words) |x| if (std.mem.eql(u8, w, x[0])) return .{ .kind = x[1], .pos = 0, .len = 0, .val = x[2] };
    return null;
}

/// A token that may start the rule after a rule-separating `,`.
fn startsRule(k: Tk) bool {
    return switch (k) {
        .weekday, .month, .ph, .sh, .always => true,
        else => false,
    };
}

fn startsTime(k: Tk) bool {
    return k == .time or k == .event or k == .lpar;
}

const Parser = struct {
    a: Allocator,
    raw: []const u8,
    toks: []const Tok,
    i: usize = 0,
    bad: *Bad,
    one_digit: bool = false,
    /// What the last rule ended with, for a rule-separating `,`.
    last: enum { none, dates, times, modifier, comment } = .none,

    const Err = error{ Unreadable, OutOfMemory };

    fn kindAt(p: *const Parser, ahead: usize) Tk {
        return p.toks[@min(p.i + ahead, p.toks.len - 1)].kind;
    }

    fn cur(p: *const Parser) Tok {
        return p.toks[@min(p.i, p.toks.len - 1)];
    }

    fn stop(p: *Parser, at_tok: usize, invalid: bool, detail: []const u8) error{Unreadable} {
        const t = p.toks[@min(at_tok, p.toks.len - 1)];
        p.bad.* = .{ .invalid = invalid, .detail = detail, .position = charIndex(p.raw, t.pos) };
        return error.Unreadable;
    }

    fn unsupported(p: *Parser, at_tok: usize, what: []const u8) error{Unreadable} {
        return p.stop(at_tok, false, what);
    }

    /// The value doesn't read at token `at_tok`: a feature outside the
    /// subset when the tokens there are one (section 7.1), else invalid.
    fn fail(p: *Parser, at_tok: usize) error{Unreadable} {
        const k = @min(at_tok, p.toks.len - 1);
        const t = p.toks[k];
        const next = p.toks[@min(k + 1, p.toks.len - 1)].kind;
        const after = p.toks[@min(k + 2, p.toks.len - 1)].kind;
        switch (t.kind) {
            .week => return p.unsupported(k, "week numbers"),
            .easter => return p.unsupported(k, "easter dates"),
            .slash => return p.unsupported(k, "repeating periods"),
            .number => if (t.wide == 4 and t.val >= 1900 and t.val <= 2100) return p.unsupported(k, "years"),
            .plus, .dash => {
                if (next == .number and after == .dayword) return p.unsupported(k, "days before or after a holiday");
                if (next == .weekday) return p.unsupported(k, "dates relative to a weekday");
            },
            else => {},
        }
        return p.stop(k, true, out.cut(p.raw[t.pos..@min(t.pos + t.len, p.raw.len)], 40));
    }

    fn rule(p: *Parser, kind: Kind) Err!Rule {
        var r: Rule = .{ .kind = kind };
        const start = p.i;
        p.last = .none;
        if (p.kindAt(0) == .always) {
            p.i += 1;
            r.always = true;
            p.last = .times;
        } else {
            if (p.kindAt(0) == .month) {
                r.months = try p.wide();
                p.last = .dates;
                if (p.kindAt(0) == .colon) p.i += 1;
            }
            switch (p.kindAt(0)) {
                .weekday, .ph, .sh => {
                    try p.weekdays(&r);
                    p.last = .dates;
                },
                else => {},
            }
            if (startsTime(p.kindAt(0))) {
                r.times = try p.times();
                p.last = .times;
            }
        }
        var modified = false;
        if (p.kindAt(0) == .modifier) {
            r.state = @fromBackingInt(@intCast(p.cur().val));
            p.i += 1;
            modified = true;
            p.last = .modifier;
        }
        if (p.kindAt(0) == .comment) {
            const t = p.cur();
            r.comment = p.raw[t.pos + 1 .. t.pos + t.len - 1];
            if (!modified) r.state = .unknown;
            p.i += 1;
            p.last = .comment;
        }
        if (p.i == start) return p.fail(p.i);
        return r;
    }

    /// `Nov-Mar`, `Dec 24-26`, `Dec 20-Jan 06`, lists of them.
    fn wide(p: *Parser) Err![]const MonthRange {
        var list: std.ArrayList(MonthRange) = .empty;
        while (true) {
            if (p.kindAt(0) != .month) return p.fail(p.i);
            const m1: u8 = @intCast(p.cur().val);
            p.i += 1;
            var mr: MonthRange = .{ .from_m = m1, .to_m = m1 };
            if (p.kindAt(0) == .number) {
                mr.from_d = try p.dayNumber();
                mr.to_d = mr.from_d;
                if (p.kindAt(0) == .dash) {
                    if (p.kindAt(1) == .number) {
                        p.i += 1;
                        mr.to_d = try p.dayNumber();
                    } else if (p.kindAt(1) == .month and p.kindAt(2) == .number) {
                        p.i += 1;
                        mr.to_m = @intCast(p.cur().val);
                        p.i += 1;
                        mr.to_d = try p.dayNumber();
                    } else return p.fail(p.i);
                } else if (p.kindAt(0) == .plus) return p.fail(p.i);
            } else if (p.kindAt(0) == .weekday and p.kindAt(1) == .lbr) {
                // `Dec Su[-1]` is a date in OSM's grammar
                return p.unsupported(p.i, "dates relative to a weekday");
            } else if (p.kindAt(0) == .dash and p.kindAt(1) == .month) {
                p.i += 1;
                mr.to_m = @intCast(p.cur().val);
                p.i += 1;
                if (p.kindAt(0) == .number) return p.fail(p.i);
            }
            try list.append(p.a, mr);
            if (p.kindAt(0) == .comma and p.kindAt(1) == .month) {
                p.i += 1;
                continue;
            }
            return list.items;
        }
    }

    fn dayNumber(p: *Parser) Err!u8 {
        const t = p.cur();
        if (t.kind != .number or t.wide > 2 or t.val < 1 or t.val > 31) return p.fail(p.i);
        p.i += 1;
        return @intCast(t.val);
    }

    /// `Mo-Fr,Su`, `Sa[1]`, `PH,Su`, `PH Su`.
    fn weekdays(p: *Parser, r: *Rule) Err!void {
        var list: std.ArrayList(DayItem) = .empty;
        if ((p.kindAt(0) == .ph or p.kindAt(0) == .sh) and p.kindAt(1) == .weekday) {
            r.holiday_and = if (p.kindAt(0) == .ph) .ph else .sh;
            p.i += 1;
        }
        while (true) {
            switch (p.kindAt(0)) {
                .weekday => {
                    const w1: u3 = @intCast(p.cur().val);
                    p.i += 1;
                    if (p.kindAt(0) == .lbr) {
                        p.i += 1;
                        try list.append(p.a, .{ .nth = .{ .wd = w1, .ranks = try p.ranks() } });
                    } else if (p.kindAt(0) == .dash and p.kindAt(1) == .weekday) {
                        p.i += 1;
                        try list.append(p.a, .{ .weekdays = .{ .from = w1, .to = @intCast(p.cur().val) } });
                        p.i += 1;
                    } else try list.append(p.a, .{ .weekdays = .{ .from = w1, .to = w1 } });
                },
                .ph => {
                    p.i += 1;
                    try list.append(p.a, .ph);
                },
                .sh => {
                    p.i += 1;
                    try list.append(p.a, .sh);
                },
                else => return p.fail(p.i),
            }
            switch (p.kindAt(1)) {
                .weekday, .ph, .sh => if (p.kindAt(0) == .comma) {
                    p.i += 1;
                    continue;
                },
                else => {},
            }
            r.days = list.items;
            return;
        }
    }

    /// After `[`: `1`, `-1`, `1,3`, `1-3`, up to `]`.
    fn ranks(p: *Parser) Err!u10 {
        var bits: u10 = 0;
        while (true) {
            const r1 = try p.rank();
            var r2 = r1;
            if (p.kindAt(0) == .dash) {
                p.i += 1;
                r2 = try p.rank();
            }
            if ((r1 > 0) != (r2 > 0) or r2 < r1) return p.fail(p.i - 1);
            var n = r1;
            while (n <= r2) : (n += 1) {
                const bit: u4 = if (n > 0) @intCast(n - 1) else @intCast(4 - n);
                bits |= @as(u10, 1) << bit;
            }
            switch (p.kindAt(0)) {
                .comma => p.i += 1,
                .rbr => {
                    p.i += 1;
                    return bits;
                },
                else => return p.fail(p.i),
            }
        }
    }

    fn rank(p: *Parser) Err!i8 {
        var neg = false;
        if (p.kindAt(0) == .dash) {
            neg = true;
            p.i += 1;
        }
        const t = p.cur();
        if (t.kind != .number or t.wide != 1 or t.val < 1 or t.val > 5) return p.fail(p.i);
        p.i += 1;
        const v: i8 = @intCast(t.val);
        return if (neg) -v else v;
    }

    /// `09:00-12:00,13:00-17:00`, `10:00+`, `14:00-17:00+`,
    /// `(sunrise+02:00)-sunset`.
    fn times(p: *Parser) Err![]const TimeSpan {
        var list: std.ArrayList(TimeSpan) = .empty;
        while (true) {
            const start = p.i;
            var span: TimeSpan = .{ .from = try p.time(false) };
            switch (p.kindAt(0)) {
                .dash => {
                    p.i += 1;
                    span.to = try p.time(true);
                    if (p.kindAt(0) == .plus) {
                        p.i += 1;
                        span.plus = true;
                    }
                },
                .plus => p.i += 1,
                .end, .semi, .oror, .comma, .modifier, .comment => return p.unsupported(start, "single points in time"),
                else => return p.fail(p.i),
            }
            try list.append(p.a, span);
            if (p.kindAt(0) == .comma and startsTime(p.kindAt(1))) {
                p.i += 1;
                continue;
            }
            return list.items;
        }
    }

    /// A start (00:00..24:00) or an end (up to 48:00), or an event.
    fn time(p: *Parser, end: bool) Err!Time {
        const t = p.cur();
        switch (t.kind) {
            .time => {
                if (t.val > @as(i32, if (end) 48 * 60 else 24 * 60)) return p.fail(p.i);
                if (t.wide == 1) p.one_digit = true;
                p.i += 1;
                return .{ .min = t.val };
            },
            .event => {
                p.i += 1;
                return .{ .event = @fromBackingInt(@intCast(t.val)) };
            },
            .lpar => {
                p.i += 1;
                if (p.kindAt(0) != .event) return p.fail(p.i);
                const ev: Event = @fromBackingInt(@intCast(p.cur().val));
                p.i += 1;
                const sign: i32 = switch (p.kindAt(0)) {
                    .plus => 1,
                    .dash => -1,
                    else => return p.fail(p.i),
                };
                p.i += 1;
                const off = p.cur();
                if (off.kind != .time or off.val > 24 * 60) return p.fail(p.i);
                if (off.wide == 1) p.one_digit = true;
                p.i += 1;
                if (p.kindAt(0) != .rpar) return p.fail(p.i);
                p.i += 1;
                return .{ .event = ev, .min = sign * off.val };
            },
            else => return p.fail(p.i),
        }
    }
};

/// The 0-based character index of byte `byte` of `raw` (UTF-8).
fn charIndex(raw: []const u8, byte: usize) usize {
    var n: usize = 0;
    for (raw[0..@min(byte, raw.len)]) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}

fn isRegion(s: []const u8) bool {
    if (s.len < 4 or s.len > 6 or s[2] != '-') return false;
    if (!std.ascii.isAlphabetic(s[0]) or !std.ascii.isAlphabetic(s[1])) return false;
    for (s[3..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

/// The minutes an event is taken at to decide whether a span passes
/// midnight when the value is read (as opening_hours.js does).
fn usualMinutes(t: Time) i32 {
    const base: i32 = switch (t.event) {
        .none => 0,
        .sunrise => 6 * 60,
        .sunset => 18 * 60,
        .dawn => 5 * 60 + 30,
        .dusk => 18 * 60 + 30,
    };
    return base + t.min;
}

/// The wrapped rule of a rule with spans past midnight (section 7.3).
fn wrappedOf(a: Allocator, r: Rule) error{OutOfMemory}!?Rule {
    var spill: std.ArrayList(TimeSpan) = .empty;
    for (r.times) |s| {
        const to = s.to orelse continue;
        const from = usualMinutes(s.from);
        var end = usualMinutes(to);
        if (end <= from) end += 1440;
        if (end > 1440) try spill.append(a, s);
    }
    if (spill.items.len == 0) return null;
    var w = r;
    w.kind = .wrapped;
    w.times = spill.items;
    return w;
}

// ---- evaluating a day ----

fn mondayFirst(d: i64) u3 {
    return @intCast((@as(u8, tz.weekday(d)) + 6) % 7);
}

fn inWeek(x: u3, from: u3, to: u3) bool {
    return if (from <= to) x >= from and x <= to else x >= from or x <= to;
}

/// The ranks of day `d`'s weekday in its month, as DayItem.nth's bits.
fn rankBits(d: i64) u10 {
    const c = tz.civil(d);
    const from_start: u4 = @intCast((c.d - 1) / 7);
    const from_end: u4 = @intCast((tz.monthDays(c.y, c.m) - c.d) / 7);
    return (@as(u10, 1) << from_start) | (@as(u10, 1) << (5 + from_end));
}

const Trouble = enum { none, needs_sun, no_sun };

/// The events of a day as seconds of the day; `missing`: no point or
/// zone to compute them.
const SunDay = struct {
    missing: bool = false,
    secs: [5]?i64 = @splat(null),

    fn resolve(sd: *const SunDay, t: Time) union(enum) { secs: i64, trouble: Trouble } {
        if (t.event == .none) return .{ .secs = @as(i64, t.min) * 60 };
        if (sd.missing) return .{ .trouble = .needs_sun };
        const base = sd.secs[@backingInt(t.event)] orelse return .{ .trouble = .no_sun };
        return .{ .secs = base + @as(i64, t.min) * 60 };
    }
};

fn sunDay(p: *const Parsed, d: i64, ctx: Ctx) SunDay {
    if (!p.has_sun) return .{};
    const pt = ctx.point orelse return .{ .missing = true };
    const z = ctx.zone orelse return .{ .missing = true };
    const ev = sun.events(pt.lat, pt.lon, d);
    var sd: SunDay = .{};
    const all = [_]?i64{ null, ev.sunrise, ev.sunset, ev.dawn, ev.dusk };
    for (all, 0..) |t, k| if (t) |u| {
        // whole minutes, as the hours are written
        sd.secs[k] = @divFloor(z.toLocal(u) - d * 86400 + 30, 60) * 60;
    };
    return sd;
}

/// A part of a day a rule's spans cover, seconds of the day.
const Iv = struct { from: i64, to: i64, open_end: bool = false };
/// A rule's spans on one day; `sun` when an event can't be had.
const RuleDay = struct { ivs: []const Iv = &.{}, sun: Trouble = .none };

fn ruleDay(a: Allocator, r: Rule, sd: *const SunDay) error{OutOfMemory}!RuleDay {
    if (r.always or r.times.len == 0) return .{};
    var ivs: std.ArrayList(Iv) = .empty;
    for (r.times) |s| {
        const from = switch (sd.resolve(s.from)) {
            .secs => |x| x,
            .trouble => |t| return .{ .sun = t },
        };
        const to_t = s.to orelse {
            if (r.kind != .wrapped) try addIv(a, &ivs, from, 86400, true);
            continue;
        };
        var to = switch (sd.resolve(to_t)) {
            .secs => |x| x,
            .trouble => |t| return .{ .sun = t },
        };
        // a fixed end passes midnight only when the value says so (as
        // read, opening_hours.js): `sunset-20:30` is closed on a day
        // the sun sets after 20:30
        if (to <= from and (to_t.event != .none or usualMinutes(to_t) <= usualMinutes(s.from))) to += 86400;
        if (r.kind == .wrapped) {
            // the part after midnight
            if (to > 86400) {
                const end = @min(to - 86400, 86400);
                try addIv(a, &ivs, 0, end, false);
                if (s.plus) try addIv(a, &ivs, end, 86400, true);
            }
        } else {
            try addIv(a, &ivs, from, @min(to, 86400), false);
            if (s.plus and to < 86400) try addIv(a, &ivs, to, 86400, true);
        }
    }
    return .{ .ivs = ivs.items };
}

fn addIv(a: Allocator, ivs: *std.ArrayList(Iv), from: i64, to: i64, open_end: bool) error{OutOfMemory}!void {
    const f = std.math.clamp(from, 0, 86400);
    const t = std.math.clamp(to, 0, 86400);
    if (f < t) try ivs.append(a, .{ .from = f, .to = t, .open_end = open_end });
}

/// The state at one point of a day. `always`: decided by a 24/7 rule;
/// `unsure_day`: the day of depends_on_holiday.
const Pt = struct { state: State, comment: []const u8 = "", flags: Flags = .{}, no_sun: bool = false, always: bool = false, unsure_day: i64 = 0 };

fn flagBits(f: Flags) u8 {
    return @bitCast(f);
}

fn samePt(x: Pt, y: Pt) bool {
    return x.state == y.state and std.mem.eql(u8, x.comment, y.comment) and flagBits(x.flags) == flagBits(y.flags) and x.no_sun == y.no_sun and x.always == y.always and x.unsure_day == y.unsure_day;
}

/// A guess about the holidays a day's rules ask for: bit 0 the day is a
/// public holiday, bit 1 the day before is, bit 2 the day is a school
/// holiday, bit 3 the day before is.
const Guess = u4;

/// The rules that apply to day `d` under a guess (section 7.4).
fn ruleList(a: Allocator, p: *const Parsed, d: i64, g: Guess) error{OutOfMemory}![]const usize {
    var list: std.ArrayList(usize) = .empty;
    for (p.rules, 0..) |r, i| {
        const ok = if (r.kind == .wrapped) r.matches(d - 1, g & 2 != 0, g & 8 != 0) else r.matches(d, g & 1 != 0, g & 4 != 0);
        if (!ok) continue;
        const resets = r.kind == .normal and r.state != .closed and
            (r.hasDates() or (i > 0 and r.state == .open and !p.rules[i - 1].hasDates()));
        if (resets) list.clearRetainingCapacity();
        try list.append(a, i);
    }
    return list.items;
}

/// The state at second `s` of the day from the rules that apply.
fn pointOf(p: *const Parsed, rd: []const RuleDay, list: []const usize, s: i64) Pt {
    var state: State = .closed;
    var comment: []const u8 = "";
    var decider: ?usize = null;
    var open_end = false;
    for (list) |k| {
        const r = p.rules[k];
        var hit = false;
        var only_open_end = true;
        if (r.always or r.times.len == 0) {
            hit = true;
            only_open_end = false;
        } else for (rd[k].ivs) |iv| if (iv.from <= s and s < iv.to) {
            hit = true;
            if (!iv.open_end) only_open_end = false;
        };
        if (!hit) continue;
        // a night's open end (22:00-02:00+) runs on into the next day
        // only where nothing else is open
        if (r.kind == .wrapped and only_open_end and state != .closed) continue;
        if (r.kind == .fallback and state != .closed) continue;
        state = r.state;
        comment = r.comment;
        decider = k;
        open_end = false;
        if (only_open_end and state == .open) {
            state = .unknown;
            open_end = true;
        }
    }
    var pt: Pt = .{ .state = state, .comment = comment };
    if (decider) |k| {
        const r = p.rules[k];
        pt.flags.open_end = open_end;
        pt.always = r.always;
        if (state == .open and r.times.len == 0 and !r.always) pt.flags.hours_unspecified = true;
    } else if (!p.has_open) {
        pt.state = .unknown;
        pt.flags.only_closed = true;
    }
    return pt;
}

/// One state for a point from its states under each guess: the guesses
/// agree, or it is unknown with what it depends on.
fn settle(pts: []const Pt, guesses: []const Guess, d: i64) Pt {
    const base = pts[0];
    const agree = for (pts[1..]) |x| {
        if (x.state != base.state) break false;
    } else true;
    if (agree) return base;
    var pt: Pt = .{ .state = .unknown };
    // which day's public holiday matters: the day's, else the day before's
    var the_day = false;
    var day_before = false;
    for (pts, guesses, 0..) |x, gx, i| for (pts[i + 1 ..], guesses[i + 1 ..]) |y, gy| {
        if (x.state == y.state) continue;
        const diff = gx ^ gy;
        if (diff & 12 == 0) {
            pt.flags.depends_on_holiday = true;
            if (diff == 1) the_day = true;
            if (diff == 2) day_before = true;
        } else if (diff & 3 == 0) pt.flags.depends_on_school_holiday = true;
    };
    if (!pt.flags.depends_on_holiday and !pt.flags.depends_on_school_holiday) {
        pt.flags.depends_on_holiday = true;
        pt.flags.depends_on_school_holiday = true;
    }
    if (pt.flags.depends_on_holiday) pt.unsure_day = if (day_before and !the_day) d - 1 else d;
    return pt;
}

fn publicOn(p: *const Parsed, ctx: Ctx, d: i64) env.Holiness {
    if (!p.has_ph) return .no;
    const f = ctx.holiday orelse return .unknown;
    return f(ctx.holiday_ctx, d).is;
}

const Seg = struct { from: i64, to: i64, pt: Pt };

/// Day `d` from 00:00 to 24:00 in parts of one state, merged.
fn view(a: Allocator, p: *const Parsed, d: i64, ctx: Ctx) error{OutOfMemory}![]Seg {
    const sd = sunDay(p, d, ctx);
    const rd = try a.alloc(RuleDay, p.rules.len);
    for (p.rules, rd) |r, *x| x.* = try ruleDay(a, r, &sd);

    // where some span starts or ends
    var cuts: std.ArrayList(i64) = .empty;
    try cuts.appendSlice(a, &.{ 0, 86400 });
    for (rd) |x| for (x.ivs) |iv| try cuts.appendSlice(a, &.{ iv.from, iv.to });
    std.mem.sort(i64, cuts.items, {}, std.sort.asc(i64));

    // the guesses: every way the unknown holidays can go
    var unknown: Guess = 0;
    var known: Guess = 0;
    switch (publicOn(p, ctx, d)) {
        .yes => known |= 1,
        .unknown => unknown |= 1,
        .no => {},
    }
    switch (publicOn(p, ctx, d - 1)) {
        .yes => known |= 2,
        .unknown => unknown |= 2,
        .no => {},
    }
    if (p.has_sh) unknown |= 12;
    var guesses: [16]Guess = undefined;
    var lists: [16][]const usize = undefined;
    var trouble: [16]Trouble = undefined;
    var n: usize = 0;
    var sub: Guess = 0;
    while (true) {
        guesses[n] = known | sub;
        lists[n] = try ruleList(a, p, d, guesses[n]);
        trouble[n] = .none;
        for (lists[n]) |k| if (rd[k].sun != .none) {
            trouble[n] = rd[k].sun;
            break;
        };
        n += 1;
        if (sub == unknown) break;
        sub = (sub -% unknown) & unknown;
    }

    var segs: std.ArrayList(Seg) = .empty;
    var pts: [16]Pt = undefined;
    var prev: i64 = 0;
    for (cuts.items) |c| {
        if (c <= prev) continue;
        for (0..n) |g| pts[g] = switch (trouble[g]) {
            .none => pointOf(p, rd, lists[g], prev),
            .needs_sun => .{ .state = .unknown, .flags = .{ .needs_sun = true } },
            .no_sun => .{ .state = .unknown, .no_sun = true },
        };
        const pt = settle(pts[0..n], guesses[0..n], d);
        if (segs.items.len > 0 and samePt(segs.items[segs.items.len - 1].pt, pt)) {
            segs.items[segs.items.len - 1].to = c;
        } else try segs.append(a, .{ .from = prev, .to = c, .pt = pt });
        prev = c;
    }
    return segs.items;
}

// ---- writing ----

/// A local time with the zone's offset, or as wall time without a zone.
fn fmtTime(a: Allocator, zone: ?tz.Zone, local: i64) ![]const u8 {
    const z = zone orelse return when.fmtWall(a, local);
    return when.fmtLocal(a, z, z.toUtc(local));
}

/// The wall time an instant was written in: "2026-12-07T10:00+01:00" is
/// 10:00 there.
fn writtenWall(text: []const u8) ?i64 {
    var end = text.len;
    if (end > 0 and (text[end - 1] == 'Z' or text[end - 1] == 'z')) {
        end -= 1;
    } else if (std.mem.lastIndexOfAny(u8, text, "+-")) |k| {
        if (k > 10) end = k;
    }
    return switch (when.parseTime(text[0..end]) orelse return null) {
        .local => |l| l,
        else => null,
    };
}

/// Why an unknown or open span is as it is, for the day's hours.
fn spanWhy(sp: Span) []const u8 {
    const f = sp.flags;
    if (f.open_end) return "closing time not given";
    if (f.depends_on_holiday) return "depends on whether it is a public holiday";
    if (f.depends_on_school_holiday) return "depends on school holidays";
    if (f.needs_sun) return "depends on sunrise or sunset";
    if (sp.no_sun) return "no sunrise or sunset that day";
    if (f.only_closed) return "only closed times are tagged";
    if (f.hours_unspecified) return "no times are tagged";
    return "";
}

/// Comments up to this long are written with every span they belong
/// to; a longer one once a day, so a day's hours stay short.
const comment_repeat_max = 60;

/// A day's `hours` for open_at (section 3.2): open and unknown spans
/// with their comments, or "closed".
fn dayText(a: Allocator, spans: []const Span) error{OutOfMemory}![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var shown: std.ArrayList([]const u8) = .empty;
    for (spans) |sp| {
        if (sp.state == .closed) continue;
        if (o.items.len > 0) try o.appendSlice(a, ", ");
        if (sp.state == .unknown) try o.appendSlice(a, "unknown ");
        try o.print(a, "{d:0>2}:{d:0>2}-{d:0>2}:{d:0>2}", .{ sp.from / 3600, sp.from / 60 % 60, sp.to / 3600, sp.to / 60 % 60 });
        var said: []const u8 = "";
        if (sp.comment.len > 0) {
            const seen = for (shown.items) |c| {
                if (std.mem.eql(u8, c, sp.comment)) break true;
            } else false;
            if (!seen or sp.comment.len <= comment_repeat_max) said = sp.comment;
            if (!seen) try shown.append(a, sp.comment);
        }
        const reason = spanWhy(sp);
        if (said.len > 0 and reason.len > 0) {
            try o.print(a, " ({s}; {s})", .{ said, reason });
        } else if (said.len > 0 or reason.len > 0) try o.print(a, " ({s}{s})", .{ said, reason });
    }
    if (o.items.len == 0) {
        try o.appendSlice(a, "closed");
        for (spans) |sp| if (sp.comment.len > 0) {
            try o.print(a, " ({s})", .{sp.comment});
            break;
        };
    }
    return o.items;
}

// ---- tests ----

const tt = std.testing;
const config = @import("config.zig");

const pl_2026 = @embedFile("testdata/nager.holidays.json");
const pl_2027 = @embedFile("testdata/nager.holidays.2027.json");
const sights_fixture = @embedFile("testdata/overpass.interpreter.json");
const pharmacies_fixture = @embedFile("testdata/overpass.interpreter.pharmacy.json");
const offices_fixture = @embedFile("testdata/overpass.interpreter.offices.json");
const reverse_fixture = @embedFile("testdata/transitous.reverse.json");

/// 2026-12-07T07:30:00+01:00
const test_now: i64 = 1796625000;

fn ymd(y: i64, m: u8, d: u8) i64 {
    return tz.daysFromCivil(y, m, d);
}

/// "2026-12-24T03:00" as local seconds.
fn wall(text: []const u8) i64 {
    return switch (when.parseTime(text).?) {
        .local => |l| l,
        else => unreachable,
    };
}

/// PL 2026 from the Nager fixture, as a holidays.Table of 2026 (section
/// 7.8): the evaluator's tests go through holidays.ctxFn.
fn plTable(a: Allocator) !holidays.Table {
    return .{ .list = try holidays.parse(a, jv.parse(a, pl_2026).?), .region = "", .first_day = ymd(2026, 1, 1), .last_day = ymd(2026, 12, 31) };
}

fn ctxOf(table: *const holidays.Table) Ctx {
    return .{ .holiday = holidays.ctxFn, .holiday_ctx = table };
}

fn readValue(a: Allocator, value: []const u8) !Parsed {
    var bad: Bad = undefined;
    return parse(a, value, &bad) catch |err| {
        std.debug.print("didn't read {s}: {s} at {d}\n", .{ value, bad.detail, bad.position });
        return err;
    };
}

/// The state of `value` at a wall time; `until` "" is none, null isn't
/// checked.
fn expectAt(a: Allocator, value: []const u8, at_text: []const u8, ctx: Ctx, state: State, until: ?[]const u8) !At {
    const p = try readValue(a, value);
    const r = try at(a, &p, wall(at_text), ctx);
    errdefer std.debug.print("{s} at {s}: {s}, until {?d}\n", .{ value, at_text, @tagName(r.state), r.until });
    try tt.expectEqual(state, r.state);
    if (until) |u| {
        if (u.len == 0) {
            try tt.expect(r.until == null);
        } else try tt.expectEqualStrings(u, try when.fmtWall(a, r.until orelse return error.NoUntil));
    }
    return r;
}

/// The `hours` open_at writes for `value` on a day.
fn hoursOn(a: Allocator, value: []const u8, date: []const u8, ctx: Ctx) ![]const u8 {
    const p = try readValue(a, value);
    return dayText(a, try day(a, &p, @divFloor(wall(try std.fmt.allocPrint(a, "{s}T00:00", .{date})), 86400), ctx));
}

const Row = struct {
    n: u8,
    value: []const u8,
    at: []const u8,
    pl: bool = false,
    state: State,
    /// "" none; null not checked
    until: ?[]const u8 = null,
    flags: Flags = .{},
    comment: []const u8 = "",
};

/// Section 7.8, rows 1 to 50 (46 and 47 need sun.zig: their own test).
const rows = [_]Row{
    .{ .n = 1, .value = "24/7", .at = "2026-12-24T03:00", .pl = true, .state = .open, .until = "" },
    .{ .n = 2, .value = "Mo-Fr 10:00-18:00; Sa 10:00-14:00", .at = "2026-12-24T12:00", .pl = true, .state = .open, .until = "2026-12-24T18:00", .flags = .{ .holiday_not_in_value = true } },
    .{ .n = 3, .value = "Mo-Fr 10:00-18:00; Sa 10:00-14:00", .at = "2026-12-06T12:00", .pl = true, .state = .closed, .until = "2026-12-07T10:00" },
    .{ .n = 4, .value = "10:00-19:00", .at = "2026-12-06T09:59", .state = .closed, .until = "2026-12-06T10:00" },
    .{ .n = 5, .value = "Mo-Fr 06:00-24:00; Sa 06:00-13:00; PH,Su off", .at = "2026-12-24T10:00", .pl = true, .state = .closed, .until = "2026-12-28T06:00" },
    .{ .n = 6, .value = "Mo-Fr 06:00-24:00; Sa 06:00-13:00; PH,Su off", .at = "2026-12-08T23:30", .pl = true, .state = .open, .until = "2026-12-09T00:00" },
    .{ .n = 7, .value = "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", .at = "2026-12-06T13:00", .pl = true, .state = .open, .until = "2026-12-06T16:30" },
    .{ .n = 8, .value = "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", .at = "2026-12-25T10:00", .pl = true, .state = .closed, .until = "2026-12-27T12:30" },
    .{ .n = 9, .value = "PH,Su 08:00-22:00; Mo-Sa 07:00-22:00", .at = "2026-12-24T07:30", .pl = true, .state = .open, .until = "2026-12-24T22:00" },
    .{ .n = 10, .value = "Mo-Sa 06:00-23:00; Su,PH 10:00-22:00", .at = "2026-12-24T07:30", .pl = true, .state = .closed, .until = "2026-12-24T10:00" },
    .{ .n = 11, .value = "Mo-Fr 11:00-18:30; Th 14:00-19:00", .at = "2026-12-10T12:00", .state = .closed, .until = "2026-12-10T14:00" },
    .{ .n = 12, .value = "Mo,We-Fr 09:00-13:00,13:30-17:00; Tu 09:00-13:00,13:30-16:00", .at = "2026-12-08T13:15", .state = .closed, .until = "2026-12-08T13:30" },
    .{ .n = 13, .value = "Mo,We-Fr 09:00-13:00,13:30-17:00; Tu 09:00-13:00,13:30-16:00", .at = "2026-12-09T16:30", .state = .open, .until = "2026-12-09T17:00" },
    .{ .n = 14, .value = "Mo-Th 12:00-00:00; Fr-Su 12:00-02:00", .at = "2026-12-07T01:00", .state = .open, .until = "2026-12-07T02:00" },
    .{ .n = 15, .value = "Mo-Th 12:00-00:00; Fr-Su 12:00-02:00", .at = "2026-12-08T01:00", .state = .closed, .until = "2026-12-08T12:00" },
    .{ .n = 16, .value = "Mo-Sa 06:00-02:00, Su 12:00-02:00", .at = "2026-12-06T01:00", .state = .open, .until = "2026-12-06T02:00" },
    .{ .n = 17, .value = "Mo-Sa 06:00-02:00; Su 12:00-02:00", .at = "2026-12-06T01:00", .state = .closed, .until = "2026-12-06T12:00" },
    .{ .n = 18, .value = "Tu 10:00-18:00, We-Su 10:00-16:00", .at = "2026-12-07T12:00", .state = .closed, .until = "2026-12-08T10:00" },
    .{ .n = 19, .value = "Su 10:00-16:00; Th 10:00-20:00; Tu, We, Fr, Sa 10:00-18:00", .at = "2026-12-05T17:00", .state = .open, .until = "2026-12-05T18:00" },
    .{ .n = 20, .value = "Mo-Su 10:00-20:00; Tu 10:00-16:00; Nov-Mar: Mo,We,Th 10:00-19:00; Nov-Mar: Tu 10:00-14:00; Nov-Mar: Fr-Su 10:00-20:00", .at = "2026-12-08T15:00", .state = .closed, .until = "2026-12-09T10:00" },
    .{ .n = 21, .value = "Mo-Su 10:00-20:00; Tu 10:00-16:00; Nov-Mar: Mo,We,Th 10:00-19:00; Nov-Mar: Tu 10:00-14:00; Nov-Mar: Fr-Su 10:00-20:00", .at = "2026-07-07T15:00", .state = .open, .until = "2026-07-07T16:00" },
    .{ .n = 22, .value = "Nov-Mar Mo-Sa 09:00-16:00; Apr-Oct Mo-Sa 09:00-17:00; PH off", .at = "2026-12-07T16:30", .pl = true, .state = .closed },
    .{ .n = 23, .value = "Nov-Mar Mo-Sa 09:00-16:00; Apr-Oct Mo-Sa 09:00-17:00; PH off", .at = "2026-06-01T16:30", .pl = true, .state = .open, .until = "2026-06-01T17:00" },
    .{ .n = 24, .value = "Mo-Su 10:30-18:00; Nov-Mar off", .at = "2026-12-06T12:00", .state = .closed, .until = "" },
    .{ .n = 25, .value = "Nov-Mar off", .at = "2026-06-07T12:00", .state = .unknown, .flags = .{ .only_closed = true } },
    .{ .n = 26, .value = "May - Oct", .at = "2026-06-07T12:00", .state = .open, .flags = .{ .hours_unspecified = true } },
    .{ .n = 27, .value = "Mo-Fr 11:00-18:00; Sa 11:00-15:00; Sa[1] off", .at = "2026-12-05T12:00", .state = .closed },
    .{ .n = 28, .value = "Mo-Fr 11:00-18:00; Sa 11:00-15:00; Sa[1] off", .at = "2026-12-12T12:00", .state = .open, .until = "2026-12-12T15:00" },
    .{ .n = 29, .value = "\"temporarily closed\"", .at = "2026-12-07T12:00", .state = .unknown, .until = "", .comment = "temporarily closed" },
    .{ .n = 30, .value = "Mo-Sa 09:00-12:00; We 15:00-18:00", .at = "2026-12-09T10:00", .state = .closed, .until = "2026-12-09T15:00" },
    .{ .n = 31, .value = "Mo-Sa 09:00-12:00, We 15:00-18:00", .at = "2026-12-09T10:00", .state = .open, .until = "2026-12-09T12:00" },
    .{ .n = 32, .value = "Sa 16:00-03:00; Su 16:00-23:00", .at = "2026-12-06T01:00", .state = .closed },
    .{ .n = 33, .value = "Mo 20:00-26:00", .at = "2026-12-08T01:30", .state = .open, .until = "2026-12-08T02:00" },
    .{ .n = 34, .value = "Mo 20:00-26:00; Tu 20:00-24:00", .at = "2026-12-08T01:30", .state = .closed },
    .{ .n = 35, .value = "Mo-Fr 10:00-20:00; 12:00-14:00 off", .at = "2026-12-08T13:00", .state = .closed, .until = "2026-12-08T14:00" },
    .{ .n = 36, .value = "Mo-Sa 08:00-13:00,14:00-17:00 || \"by appointment\"", .at = "2026-12-05T13:30", .state = .unknown, .until = "2026-12-05T14:00", .comment = "by appointment" },
    .{ .n = 37, .value = "Mo-Sa 08:00-13:00,14:00-17:00 || \"by appointment\"", .at = "2026-12-05T10:00", .state = .open, .until = "2026-12-05T13:00" },
    .{ .n = 38, .value = "Su 10:00+", .at = "2026-12-06T11:00", .state = .unknown, .until = "2026-12-07T00:00", .flags = .{ .open_end = true } },
    .{ .n = 39, .value = "Su 10:00+", .at = "2026-12-06T09:00", .state = .closed, .until = "2026-12-06T10:00" },
    .{ .n = 40, .value = "Mo-Fr 09:00-17:00; PH 10:00-12:00; PH Su off", .at = "2026-05-03T11:00", .pl = true, .state = .closed },
    .{ .n = 41, .value = "Mo-Fr 09:00-17:00; PH 10:00-12:00; PH Su off", .at = "2026-12-25T11:00", .pl = true, .state = .open, .until = "2026-12-25T12:00" },
    .{ .n = 42, .value = "Mo-Fr 10:00-18:00; PH off", .at = "2026-12-24T12:00", .state = .unknown, .flags = .{ .depends_on_holiday = true } },
    .{ .n = 43, .value = "Mo-Fr 10:00-18:00; PH off", .at = "2026-12-24T12:00", .pl = true, .state = .closed },
    .{ .n = 44, .value = "Mo-Fr 10:00-18:00", .at = "2026-12-24T12:00", .state = .open, .until = "2026-12-24T18:00" },
    .{ .n = 45, .value = "Mo-Fr 09:00-17:00; SH off", .at = "2026-12-07T10:00", .state = .unknown, .flags = .{ .depends_on_school_holiday = true } },
    .{ .n = 48, .value = "(sunrise+02:00)-(sunset-02:00)", .at = "2026-12-07T12:00", .state = .unknown, .flags = .{ .needs_sun = true } },
    .{ .n = 49, .value = "9:00-17:00", .at = "2026-12-07T10:00", .state = .open, .until = "2026-12-07T17:00", .flags = .{ .one_digit_hour = true } },
    .{ .n = 50, .value = "Mo-Fr 08:00-12:00; 14:00-18:00", .at = "2026-12-06T15:00", .state = .open, .until = "2026-12-06T18:00" },
};

test "hours_test_the_rows_of_section_7_8" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try plTable(a);
    const pl = ctxOf(&table);
    for (rows) |row| {
        errdefer std.debug.print("row {d}: {s} at {s}\n", .{ row.n, row.value, row.at });
        const r = try expectAt(a, row.value, row.at, if (row.pl) pl else .{}, row.state, row.until);
        try tt.expectEqual(flagBits(row.flags), flagBits(r.flags));
        try tt.expectEqualStrings(row.comment, r.comment);
    }
}

test "the_holiday_names_come_from_the_ctx" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try plTable(a);
    const pl = ctxOf(&table);
    // row 2: the flag and the name
    const r2 = try expectAt(a, "Mo-Fr 10:00-18:00; Sa 10:00-14:00", "2026-12-24T12:00", pl, .open, null);
    try tt.expectEqualStrings("Christmas Eve", r2.holiday);
    try tt.expectEqualStrings("It is a public holiday (Christmas Eve) and the hours don't say how holidays go; they may differ.", try why(a, r2));
    // 24/7 says holidays too: no flag, the name all the same
    const r1 = try expectAt(a, "24/7", "2026-12-24T03:00", pl, .open, "");
    try tt.expectEqualStrings("Christmas Eve", r1.holiday);
    try tt.expectEqualStrings("", try why(a, r1));
    // a day that isn't one has no name
    const r3 = try expectAt(a, "Mo-Fr 10:00-18:00", "2026-12-23T12:00", pl, .open, null);
    try tt.expectEqualStrings("", r3.holiday);
    // a regional day with no region: unknown, with the name and that it
    // may not apply
    const Regional = struct {
        fn answer(_: ?*const anyopaque, d: i64) env.HolidayAnswer {
            if (d == ymd(2026, 1, 6)) return .{ .is = .unknown, .name = "Epiphany" };
            return .{ .is = .no };
        }
    };
    const r4 = try expectAt(a, "Mo-Fr 10:00-18:00; PH off", "2026-01-06T12:00", .{ .holiday = Regional.answer }, .unknown, "2026-01-06T18:00");
    try tt.expectEqualStrings("Epiphany (in some regions)", r4.holiday);
    // so it reads even when the value has no PH
    const r6 = try expectAt(a, "Mo-Fr 10:00-18:00", "2026-01-06T12:00", .{ .holiday = Regional.answer }, .open, "2026-01-06T18:00");
    try tt.expectEqualStrings("Epiphany (in some regions)", r6.holiday);
    try tt.expectEqualStrings("", try why(a, r6));
    try tt.expect(r4.flags.depends_on_holiday);
    try tt.expectEqualStrings("It depends on whether 2026-01-06 is a public holiday there, which planmcp couldn't check.", try why(a, r4));
    // past the table's year: unknown, never "no"
    const r5 = try expectAt(a, "Mo-Fr 10:00-18:00; PH off", "2027-01-01T12:00", pl, .unknown, null);
    try tt.expect(r5.flags.depends_on_holiday);
}

test "a_night_past_midnight_depends_on_the_day_before" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // was 24 December a holiday? only that decides 01:00 on the 25th
    const r = try expectAt(a, "PH 20:00-02:00", "2026-12-25T01:00", .{}, .unknown, null);
    try tt.expect(r.flags.depends_on_holiday);
    try tt.expectEqual(ymd(2026, 12, 24), r.unsure_day);
    try tt.expectEqualStrings("It depends on whether 2026-12-24 is a public holiday there, which planmcp couldn't check.", try why(a, r));
    const table = try plTable(a);
    const pl = ctxOf(&table);
    _ = try expectAt(a, "PH 20:00-02:00", "2026-12-25T01:00", pl, .open, "2026-12-25T02:00");
    _ = try expectAt(a, "PH 20:00-02:00", "2026-12-24T01:00", pl, .closed, "2026-12-24T20:00");
}

test "values_outside_the_subset_are_unreadable_with_the_reason" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { value: []const u8, invalid: bool, detail: []const u8 = "", position: usize };
    const cases = [_]Case{
        // rows 51 to 54
        .{ .value = "week 01-53/2 Fr 09:00-12:00", .invalid = false, .detail = "week numbers", .position = 0 },
        .{ .value = "Mo-Su,PH 15:00-03:00; easter -2 days off", .invalid = false, .detail = "easter dates", .position = 22 },
        .{ .value = "8:00 am - 9:00 pm", .invalid = true, .position = 5 },
        .{ .value = "Sa,Su,PH,Dec 24 off", .invalid = true, .position = 9 },
        // the other features
        .{ .value = "2026 Dec 24 off", .invalid = false, .detail = "years", .position = 0 },
        .{ .value = "Mo-Fr 10:00-12:00, 2027 Jan 02 off", .invalid = false, .detail = "years", .position = 19 },
        .{ .value = "PH -1 day 09:00-12:30; PH off", .invalid = false, .detail = "days before or after a holiday", .position = 3 },
        .{ .value = "Sa[-1] +1 day off", .invalid = false, .detail = "days before or after a holiday", .position = 7 },
        .{ .value = "Jan 01-31/2 08:00-12:00", .invalid = false, .detail = "repeating periods", .position = 9 },
        .{ .value = "10:00-16:00/90", .invalid = false, .detail = "repeating periods", .position = 11 },
        .{ .value = "Dec 25 +Su off", .invalid = false, .detail = "dates relative to a weekday", .position = 7 },
        .{ .value = "Dec Su[-1] off", .invalid = false, .detail = "dates relative to a weekday", .position = 4 },
        .{ .value = "Mo-Fr 07:00", .invalid = false, .detail = "single points in time", .position = 6 },
        .{ .value = "Mo-Fr 07:00; Sa 08:00-12:00", .invalid = false, .detail = "single points in time", .position = 6 },
        // invalid
        .{ .value = "", .invalid = true, .position = 0 },
        .{ .value = "mo-fr 10:00-12:00", .invalid = true, .position = 0 },
        .{ .value = "Mo-Fr 0900-1700", .invalid = true, .position = 6 },
        .{ .value = "Mo-Fr 08.00-17.00", .invalid = true, .position = 6 },
        .{ .value = "Mo-Fr 9-17", .invalid = true, .position = 6 },
        .{ .value = "Mo-Fr 06:00-", .invalid = true, .position = 12 },
        .{ .value = "Mo-Fr \"unclosed", .invalid = true, .position = 6 },
        .{ .value = "Mo-Fr 10:00-12:00 | Sa 10:00-12:00", .invalid = true, .position = 18 },
        .{ .value = "Mo-Fr 10:00-12:00;; Sa 10:00-12:00", .invalid = true, .position = 18 },
        .{ .value = "Mo-Fr 10:00-12:00,", .invalid = true, .position = 18 },
        .{ .value = "Mo-Fr 25:00-26:00", .invalid = true, .position = 6 },
        .{ .value = "Mo-Fr 10:00-49:00", .invalid = true, .position = 12 },
        .{ .value = "Mo-Fr 10:60-12:00", .invalid = true, .position = 6 },
        .{ .value = "Sa[0] off", .invalid = true, .position = 3 },
        .{ .value = "Sa[6] off", .invalid = true, .position = 3 },
        .{ .value = "PH eve", .invalid = true, .position = 3 },
        .{ .value = "Mo-Fr 08:00-12:00 PH off", .invalid = true, .position = 18 },
        .{ .value = "Mon-Fri 08:00-12:00", .invalid = true, .position = 0 },
        .{ .value = "Mo-Fr 08:00-12:00 Uhr", .invalid = true, .position = 18 },
        .{ .value = "Mo-Fr 08:00–12:00", .invalid = true, .position = 11 },
        .{ .value = "\"żółw\" Ä", .invalid = true, .position = 7 },
    };
    for (cases) |c| {
        errdefer std.debug.print("value: {s}\n", .{c.value});
        var bad: Bad = undefined;
        try tt.expectError(error.Unreadable, parse(a, c.value, &bad));
        try tt.expectEqual(c.invalid, bad.invalid);
        if (!c.invalid) try tt.expectEqualStrings(c.detail, bad.detail);
        try tt.expectEqual(c.position, bad.position);
    }
    try tt.expectEqualStrings("These hours use week numbers, which planmcp can't read: check them before going.", try badWhy(a, .{ .invalid = false, .detail = "week numbers", .position = 0 }));
    try tt.expectEqualStrings("These hours aren't in a form planmcp can read (at character 6): check them before going.", try badWhy(a, .{ .invalid = true, .detail = "am", .position = 5 }));
}

test "the_day_views_of_section_7_8" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try plTable(a);
    const pl = ctxOf(&table);
    // 55: the night before's spill-over, then the evening
    try tt.expectEqualStrings("00:00-02:00, 12:00-24:00", try hoursOn(a, "Mo-Th 12:00-00:00; Fr-Su 12:00-02:00", "2026-12-05", .{}));
    // 56: three holidays
    for ([_][]const u8{ "2026-12-24", "2026-12-25", "2026-12-26" }) |date|
        try tt.expectEqualStrings("closed", try hoursOn(a, "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", date, pl));
    // 57: unsorted spans merged
    try tt.expectEqualStrings("09:00-17:00", try hoursOn(a, "Su 12:00-17:00,09:00-12:00", "2026-12-06", .{}));
    // 58: no closing time
    try tt.expectEqualStrings("unknown 10:00-24:00 (closing time not given)", try hoursOn(a, "Su 10:00+", "2026-12-06", .{}));
    // the spans themselves
    const p = try readValue(a, "Mo-Th 12:00-00:00; Fr-Su 12:00-02:00");
    const spans = try day(a, &p, ymd(2026, 12, 5), .{});
    try tt.expectEqual(@as(usize, 3), spans.len);
    try tt.expectEqual(Span{ .from = 0, .to = 7200, .state = .open }, spans[0]);
    try tt.expectEqual(Span{ .from = 7200, .to = 43200, .state = .closed }, spans[1]);
    try tt.expectEqual(Span{ .from = 43200, .to = 86400, .state = .open }, spans[2]);
}

test "a_day_says_why_its_unknown_parts_are_unknown" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("unknown 00:00-24:00 (only closed times are tagged)", try hoursOn(a, "Nov-Mar off", "2026-06-07", .{}));
    try tt.expectEqualStrings("closed", try hoursOn(a, "Nov-Mar off", "2026-12-07", .{}));
    try tt.expectEqualStrings("00:00-24:00 (no times are tagged)", try hoursOn(a, "May - Oct", "2026-06-07", .{}));
    try tt.expectEqualStrings("unknown 10:00-18:00 (depends on whether it is a public holiday)", try hoursOn(a, "Mo-Fr 10:00-18:00; PH off", "2026-12-24", .{}));
    try tt.expectEqualStrings("unknown 09:00-17:00 (depends on school holidays)", try hoursOn(a, "Mo-Fr 09:00-17:00; SH off", "2026-12-07", .{}));
    try tt.expectEqualStrings("unknown 00:00-24:00 (depends on sunrise or sunset)", try hoursOn(a, "(sunrise+02:00)-(sunset-02:00)", "2026-12-07", .{}));
    try tt.expectEqualStrings("unknown 00:00-24:00 (by appointment)", try hoursOn(a, "\"by appointment\"", "2026-12-07", .{}));
    // a fallback covers every time the rules before it leave closed
    try tt.expectEqualStrings("unknown 00:00-08:00 (by appointment), 08:00-13:00, unknown 13:00-14:00 (by appointment), 14:00-17:00, unknown 17:00-24:00 (by appointment)", try hoursOn(a, "Mo-Sa 08:00-13:00,14:00-17:00 || \"by appointment\"", "2026-12-05", .{}));
    try tt.expectEqualStrings("unknown 00:00-24:00 (by appointment)", try hoursOn(a, "Mo-Sa 08:00-13:00,14:00-17:00 || \"by appointment\"", "2026-12-06", .{}));
    try tt.expectEqualStrings("10:00-14:00 (ring the bell)", try hoursOn(a, "Sa 10:00-14:00 open \"ring the bell\"", "2026-12-05", .{}));
    // a short comment with every span, a long one once a day
    try tt.expectEqualStrings("10:00-12:00 (x), 14:00-16:00 (x)", try hoursOn(a, "Mo 10:00-12:00,14:00-16:00 open \"x\"", "2026-12-07", .{}));
    const long = "please ring the bell at the side door and wait, the office is on the second floor";
    try tt.expectEqualStrings("10:00-12:00 (" ++ long ++ "), 14:00-16:00", try hoursOn(a, "Mo 10:00-12:00,14:00-16:00 open \"" ++ long ++ "\"", "2026-12-07", .{}));
    try tt.expectEqualStrings("unknown 10:00-24:00 (call first; closing time not given)", try hoursOn(a, "Su 10:00+ open \"call first\"", "2026-12-06", .{}));
    try tt.expectEqualStrings("closed (renovation)", try hoursOn(a, "Mo-Su 10:00-18:00; Mo off \"renovation\"", "2026-12-07", .{}));
    // touching spans are one
    try tt.expectEqualStrings("10:00-14:00", try hoursOn(a, "Mo 10:00-12:00,12:00-14:00", "2026-12-07", .{}));
    try tt.expectEqualStrings("00:00-24:00", try hoursOn(a, "24/7", "2026-12-07", .{}));
}

test "selectors_wrap_weeks_years_and_count_weekdays" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // weekdays wrap the week
    _ = try expectAt(a, "Fr-Mo 10:00-12:00", "2026-12-06T11:00", .{}, .open, null);
    _ = try expectAt(a, "Fr-Mo 10:00-12:00", "2026-12-09T11:00", .{}, .closed, "2026-12-11T10:00");
    // month days wrap the year; a closed stretch longer than 14 days has no until
    const v = "Mo-Su 10:00-18:00; Dec 20-Jan 06 off";
    _ = try expectAt(a, v, "2026-12-19T12:00", .{}, .open, "2026-12-19T18:00");
    _ = try expectAt(a, v, "2026-12-20T12:00", .{}, .closed, "");
    _ = try expectAt(a, v, "2027-01-03T12:00", .{}, .closed, "2027-01-07T10:00");
    _ = try expectAt(a, v, "2027-01-10T12:00", .{}, .open, null);
    _ = try expectAt(a, "Mo-Su 08:00-20:00; Dec 24-26 off", "2026-12-25T12:00", .{}, .closed, "2026-12-27T08:00");
    // Jan 23-25 stays in January
    _ = try expectAt(a, "Jan 23-25 10:00-12:00", "2027-01-24T11:00", .{}, .open, null);
    _ = try expectAt(a, "Jan 23-25 10:00-12:00", "2027-02-24T11:00", .{}, .closed, "");
    // months wrap the year, with and without a colon
    _ = try expectAt(a, "Nov-Feb: 10:00-12:00", "2027-01-15T11:00", .{}, .open, null);
    _ = try expectAt(a, "Nov-Feb 10:00-12:00", "2027-03-15T11:00", .{}, .closed, "");
    _ = try expectAt(a, "Jan,Mar 10:00-12:00", "2027-03-15T11:00", .{}, .open, null);
    // ranks of weekdays in the month (December 2026: Sundays 6, 13, 20, 27; Mondays 7 .. 28)
    _ = try expectAt(a, "Su[-1] 10:00-12:00", "2026-12-27T11:00", .{}, .open, null);
    _ = try expectAt(a, "Su[-1] 10:00-12:00", "2026-12-20T11:00", .{}, .closed, null);
    _ = try expectAt(a, "Su[1,3] 10:00-12:00", "2026-12-06T11:00", .{}, .open, null);
    _ = try expectAt(a, "Su[1,3] 10:00-12:00", "2026-12-13T11:00", .{}, .closed, "2026-12-20T10:00");
    _ = try expectAt(a, "Su[1-2] 10:00-12:00", "2026-12-13T11:00", .{}, .open, null);
    _ = try expectAt(a, "Su[1-2] 10:00-12:00", "2026-12-20T11:00", .{}, .closed, null);
    _ = try expectAt(a, "Mo[-2] 10:00-12:00", "2026-12-21T11:00", .{}, .open, null);
    _ = try expectAt(a, "Mo[-2] 10:00-12:00", "2026-12-28T11:00", .{}, .closed, null);
    // PH Su is a holiday and a Sunday; PH,Su either
    const table = try plTable(a);
    const pl = ctxOf(&table);
    _ = try expectAt(a, "Mo-Su 10:00-18:00; PH Su off", "2026-12-25T12:00", pl, .open, null);
    _ = try expectAt(a, "Mo-Su 10:00-18:00; PH,Su off", "2026-12-25T12:00", pl, .closed, null);
    _ = try expectAt(a, "Mo-Su 10:00-18:00; PH Su off", "2026-12-27T12:00", pl, .open, null);
    _ = try expectAt(a, "Mo-Su 10:00-18:00; PH,Su off", "2026-12-27T12:00", pl, .closed, null);
    _ = try expectAt(a, "Mo-Su 10:00-18:00; PH Su off", "2026-05-03T12:00", pl, .closed, null);
}

test "spans_past_midnight_open_ends_and_closing_rules" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // an off day closes the night before's spill-over
    _ = try expectAt(a, "Fr 20:00-02:00", "2026-12-12T01:00", .{}, .open, "2026-12-12T02:00");
    _ = try expectAt(a, "Fr 20:00-02:00; Sa off", "2026-12-12T01:00", .{}, .closed, "2026-12-18T20:00");
    // ends up to 48:00
    _ = try expectAt(a, "Fr 20:00-48:00", "2026-12-12T23:00", .{}, .open, "2026-12-13T00:00");
    _ = try expectAt(a, "Fr 20:00-48:00", "2026-12-13T00:30", .{}, .closed, null);
    // a span from and to the same time is 24 hours
    _ = try expectAt(a, "Mo 01:00-01:00", "2026-12-08T00:30", .{}, .open, "2026-12-08T01:00");
    // open, then no closing time
    _ = try expectAt(a, "14:00-17:00+", "2026-12-07T15:00", .{}, .open, "2026-12-07T17:00");
    const late = try expectAt(a, "14:00-17:00+", "2026-12-07T18:00", .{}, .unknown, "2026-12-08T00:00");
    try tt.expect(late.flags.open_end);
    try tt.expectEqualStrings("The closing time is not given.", try why(a, late));
    // a night's open end never hides the next day's own hours
    _ = try expectAt(a, "Fr,Sa 22:00-04:00+", "2026-12-05T23:00", .{}, .open, "2026-12-06T04:00");
    _ = try expectAt(a, "Sa 10:00-18:00; Fr 22:00-02:00+", "2026-12-05T12:00", .{}, .open, "2026-12-05T18:00");
    // and still marks the otherwise closed time after it
    _ = try expectAt(a, "Fr 22:00-02:00+", "2026-12-05T05:00", .{}, .unknown, null);
    // closed from a time on
    _ = try expectAt(a, "Mo-Su 10:00-20:00; 17:00+ closed", "2026-12-07T18:00", .{}, .closed, "2026-12-08T10:00");
    _ = try expectAt(a, "Mo-Su 10:00-20:00; 17:00+ closed", "2026-12-07T12:00", .{}, .open, "2026-12-07T17:00");
    // open with no times, closed from a time
    const table = try plTable(a);
    const pl = ctxOf(&table);
    const v = "Mo-Sa open, Mo-Fr 17:00+ closed, Sa 12:00+ closed; Su,PH off";
    const morning = try expectAt(a, v, "2026-12-07T10:00", pl, .open, "2026-12-07T17:00");
    try tt.expect(morning.flags.hours_unspecified);
    _ = try expectAt(a, v, "2026-12-07T18:00", pl, .closed, "2026-12-08T00:00");
    // without holidays known, a PH rule leaves the day unknown
    _ = try expectAt(a, v, "2026-12-07T10:00", .{}, .unknown, null);
    // a fallback fills only closed times; later rules still apply
    const fb = "Mo-Sa 08:00-13:00,14:00-17:00 || \"on appointment\"; PH off";
    _ = try expectAt(a, fb, "2026-12-24T10:00", pl, .closed, null);
    _ = try expectAt(a, fb, "2026-12-23T10:00", pl, .open, "2026-12-23T13:00");
    // white space never changes the meaning; a trailing ; is fine
    const tight = try readValue(a, "Mo-Fr 09:00-17:00;Sa 10:00-12:00");
    const loose = try readValue(a, "  Mo - Fr  09:00 - 17:00 ;  Sa 10:00-12:00 ; ");
    for ([_]i64{ ymd(2026, 12, 5), ymd(2026, 12, 6), ymd(2026, 12, 7) }) |d|
        try tt.expectEqualStrings(try dayText(a, try day(a, &tight, d, .{})), try dayText(a, try day(a, &loose, d, .{})));
    // a list after a comma, a rule after a comma
    _ = try expectAt(a, "Sa, Su 10:00-18:00", "2026-12-05T12:00", .{}, .open, null);
    const two = try readValue(a, "Mo-Fr 10:00-19:00, Sa 10:00-18:00");
    try tt.expectEqual(@as(usize, 2), two.rules.len);
    try tt.expectEqual(Kind.additional, two.rules[1].kind);
    // an unknown modifier, and its sentence
    const unk = try expectAt(a, "Mo-Fr 10:00-12:00 unknown", "2026-12-07T11:00", .{}, .unknown, "2026-12-07T12:00");
    try tt.expectEqualStrings("The hours mark this time as unknown.", try why(a, unk));
}

test "rules_kinds_and_flags_of_a_parsed_value" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try readValue(a, "Mo-Sa 06:00-02:00, Su 12:00-02:00 || \"call\"; PH off");
    try tt.expectEqual(@as(usize, 6), p.rules.len);
    const kinds = [_]Kind{ .normal, .wrapped, .additional, .wrapped, .fallback, .normal };
    for (kinds, p.rules) |k, r| try tt.expectEqual(k, r.kind);
    try tt.expect(p.has_ph and p.has_open and !p.has_sh and !p.has_sun and !p.note_only);
    try tt.expectEqual(State.unknown, p.rules[4].state);
    try tt.expectEqualStrings("call", p.rules[4].comment);
    // a rule added after `||` is part of the fallback: it only fills
    // closed times
    const fb = "Mo-Sa 10:00-18:00 || \"x\", Su 12:00-14:00 off";
    const q = try readValue(a, fb);
    const fb_kinds = [_]Kind{ .normal, .fallback, .fallback };
    try tt.expectEqual(fb_kinds.len, q.rules.len);
    for (fb_kinds, q.rules) |k, r| try tt.expectEqual(k, r.kind);
    const sunday = try expectAt(a, fb, "2026-12-06T13:00", .{}, .unknown, null);
    try tt.expectEqualStrings("x", sunday.comment);
    try tt.expect((try readValue(a, "\"by appointment\"")).note_only);
    try tt.expect(!(try readValue(a, "Nov-Mar off")).has_open);
    try tt.expect((try readValue(a, "Mo 9:00-12:00")).one_digit_hour);
    try tt.expect((try readValue(a, "sunrise-sunset")).has_sun);
    try tt.expect((try readValue(a, "SH off")).has_sh);
    // 12:00-00:00 ends at midnight: no wrapped rule
    try tt.expectEqual(@as(usize, 1), (try readValue(a, "Mo 12:00-00:00")).rules.len);
    // a night after sunset passes midnight
    try tt.expectEqual(@as(usize, 2), (try readValue(a, "(sunset+01:00)-sunrise")).rules.len);
    // comment-only and unknown sentences
    const note = try expectAt(a, "\"Tymczasowo zamknięte\"", "2026-12-07T12:00", .{}, .unknown, "");
    try tt.expectEqualStrings("The hours are a note: \"Tymczasowo zamknięte\".", try why(a, note));
    const appt = try expectAt(a, "Mo-Sa 08:00-13:00 || \"by appointment\"", "2026-12-07T14:00", .{}, .unknown, null);
    try tt.expectEqualStrings("Unknown: \"by appointment\".", try why(a, appt));
    const only = try expectAt(a, "Nov-Mar off", "2026-06-07T12:00", .{}, .unknown, null);
    try tt.expectEqualStrings("Only closed times are tagged.", try why(a, only));
    const school = try expectAt(a, "Mo-Fr 09:00-17:00; SH off", "2026-12-07T10:00", .{}, .unknown, null);
    try tt.expectEqualStrings("It depends on school holidays, which planmcp doesn't know.", try why(a, school));
    const no_sun = try expectAt(a, "sunrise-sunset", "2026-12-07T10:00", .{}, .unknown, null);
    try tt.expectEqualStrings("The hours depend on sunrise or sunset, which need the place's lat, lon and time zone.", try why(a, no_sun));
    // a point without a zone can't place the events either
    const no_zone = try expectAt(a, "sunrise-sunset", "2026-12-07T10:00", .{ .point = .{ .lat = 50.0614, .lon = 19.9366 } }, .unknown, null);
    try tt.expect(no_zone.flags.needs_sun);
    // comments are quoted bounded and on one line; open_at's comment has them whole
    const multi = try expectAt(a, "\"call\nfirst\"", "2026-12-07T10:00", .{}, .unknown, null);
    try tt.expectEqualStrings("The hours are a note: \"call first\".", try why(a, multi));
    try tt.expectEqualStrings("call\nfirst", multi.comment);
    const loose = try expectAt(a, "9:00-17:00", "2026-12-07T10:00", .{}, .open, null);
    try tt.expectEqualStrings("The hours are written loosely (9:00 for 09:00); read as meant.", try why(a, loose));
    const all_day = try expectAt(a, "May - Oct", "2026-06-07T12:00", .{}, .open, null);
    try tt.expectEqualStrings("Open, no times are tagged.", try why(a, all_day));
    const plain = try expectAt(a, "Mo-Fr 10:00-18:00", "2026-12-07T12:00", .{}, .open, null);
    try tt.expectEqualStrings("", try why(a, plain));
}

test "values_from_the_recorded_overpass_answers" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warsaw = tz.lookup("Europe/Warsaw").?;
    const ten = wall("2026-12-07T10:00");
    var seen: usize = 0;
    for ([_][]const u8{ sights_fixture, pharmacies_fixture, offices_fixture }) |fx| {
        const v = jv.parse(a, fx).?;
        for (jv.arr(jv.get(v, "elements")).?) |el| {
            const raw = jv.str(jv.at(el, &.{ "tags", "opening_hours" })) orelse continue;
            seen += 1;
            // every recorded value reads
            _ = try readValue(a, raw);
            const j = try judge(a, raw, ten, warsaw, .{ .zone = warsaw });
            if (j.until) |u| try tt.expect(std.mem.endsWith(u8, u, "+01:00"));
        }
    }
    try tt.expect(seen >= 15);
    // the castle is shut on Mondays (section 3.2's sights answer)
    const castle = try judge(a, try fixtureHours(a, sights_fixture, "way", 785550415), ten, warsaw, .{});
    try tt.expectEqualStrings("closed", castle.open);
    try tt.expectEqualStrings("2026-12-08T09:30+01:00", castle.until.?);
    // the underground museum
    const under = try judge(a, try fixtureHours(a, sights_fixture, "node", 1332080339), ten, warsaw, .{});
    try tt.expectEqualStrings("open", under.open);
    try tt.expectEqualStrings("2026-12-07T19:00+01:00", under.until.?);
    const barbakan = try judge(a, try fixtureHours(a, sights_fixture, "relation", 13562708), ten, warsaw, .{});
    try tt.expectEqualStrings("closed", barbakan.open);
    try tt.expect(barbakan.until == null);
    const museum = try judge(a, try fixtureHours(a, sights_fixture, "node", 1516840253), ten, warsaw, .{});
    try tt.expectEqualStrings("2026-12-08T10:00+01:00", museum.until.?);
    const summer = try judge(a, try fixtureHours(a, sights_fixture, "node", 12036363610), ten, warsaw, .{});
    try tt.expectEqualStrings("closed", summer.open);
    const park = try judge(a, try fixtureHours(a, sights_fixture, "way", 25113939), ten, warsaw, .{});
    try tt.expectEqualStrings("2026-12-07T20:00+01:00", park.until.?);
    // the cinema's note
    const cinema_hours = try fixtureHours(a, sights_fixture, "node", 3587471633);
    const cinema = try judge(a, cinema_hours, ten, warsaw, .{});
    try tt.expectEqualStrings("unknown", cinema.open);
    try tt.expectEqualStrings(try std.fmt.allocPrint(a, "The hours are a note: {s}.", .{cinema_hours}), cinema.why.?);
    // the 24/7 pharmacy at 03:00
    const night = try judge(a, try fixtureHours(a, pharmacies_fixture, "node", 4306223250), wall("2026-12-07T03:00"), warsaw, .{});
    try tt.expectEqualStrings("open", night.open);
    try tt.expect(night.until == null and night.note == null);
    const pharmacy = try judge(a, try fixtureHours(a, pharmacies_fixture, "node", 3372158958), wall("2026-12-07T03:00"), warsaw, .{});
    try tt.expectEqualStrings("closed", pharmacy.open);
    try tt.expectEqualStrings("2026-12-07T07:00+01:00", pharmacy.until.?);
    // an office open late on Mondays only
    const office = try judge(a, try fixtureHours(a, offices_fixture, "node", 10294295137), wall("2026-12-08T16:00"), warsaw, .{});
    try tt.expectEqualStrings("closed", office.open);
    try tt.expectEqualStrings("2026-12-09T08:00+01:00", office.until.?);
}

/// The opening_hours of a recorded Overpass element, found by its OSM
/// type and id.
fn fixtureHours(a: Allocator, fixture: []const u8, kind: []const u8, id: i64) ![]const u8 {
    const v = jv.parse(a, fixture) orelse return error.NotJson;
    for (jv.arr(jv.get(v, "elements")).?) |el| {
        if (!std.mem.eql(u8, jv.str(jv.get(el, "type")) orelse "", kind) or jv.int(jv.get(el, "id")) != id) continue;
        return jv.str(jv.at(el, &.{ "tags", "opening_hours" })) orelse error.NoHours;
    }
    return error.NoElement;
}

test "judge_bounds_what_a_service_can_send" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warsaw = tz.lookup("Europe/Warsaw").?;
    const ten = wall("2026-12-07T10:00");
    // a value far over OSM's 255 characters is not evaluated
    var huge: [5000]u8 = @splat(' ');
    @memcpy(huge[0..4], "24/7");
    const big = try judge(a, &huge, ten, warsaw, .{});
    try tt.expectEqualStrings("unknown", big.open);
    try tt.expectEqualStrings("The opening hours are too long to read; see the map.", big.why.?);
    // up to the cap it is
    const fits = try judge(a, huge[0..max_judge], ten, warsaw, .{});
    try tt.expectEqualStrings("open", fits.open);
    // a long comment is quoted cut
    const note = try judge(a, try std.fmt.allocPrint(a, "\"{s}\"", .{&@as([300]u8, @splat('x'))}), ten, warsaw, .{});
    try tt.expectEqualStrings("unknown", note.open);
    try tt.expect(note.why.?.len < 240);
    try tt.expect(std.mem.startsWith(u8, note.why.?, "The hours are a note: \"xxx"));
    const appt = try judge(a, try std.fmt.allocPrint(a, "Mo-Fr 08:00-09:00 || \"{s}\"", .{&@as([300]u8, @splat('y'))}), ten, warsaw, .{});
    try tt.expect(appt.why.?.len < 240);
    try tt.expect(std.mem.startsWith(u8, appt.why.?, "Unknown: \"yyy"));
}

test "judge_writes_times_in_the_zone_and_keeps_to_a_week" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warsaw = tz.lookup("Europe/Warsaw").?;
    // no zone: wall time
    const plain = try judge(a, "Tu-Su 09:30-17:00", wall("2026-12-07T10:00"), null, .{});
    try tt.expectEqualStrings("2026-12-08T09:30", plain.until.?);
    // summer time starts at 02:00 on 29 March: 05:00 is +02:00
    const spring = try judge(a, "Su 01:00-05:00", wall("2026-03-29T01:30"), warsaw, .{});
    try tt.expectEqualStrings("open", spring.open);
    try tt.expectEqualStrings("2026-03-29T05:00+02:00", spring.until.?);
    const july = try judge(a, "Mo-Fr 09:00-17:00", wall("2026-07-07T10:00"), warsaw, .{});
    try tt.expectEqualStrings("2026-07-07T17:00+02:00", july.until.?);
    // a change 10 days off is known to at() but not shown
    const p = try readValue(a, "Dec 17-Dec 31 10:00-12:00");
    const r = try at(a, &p, wall("2026-12-07T09:00"), .{});
    try tt.expectEqualStrings("2026-12-17T10:00", try when.fmtWall(a, r.until.?));
    const far = try judge(a, "Dec 17-Dec 31 10:00-12:00", wall("2026-12-07T09:00"), warsaw, .{});
    try tt.expectEqualStrings("closed", far.open);
    try tt.expect(far.until == null);
    // unknown: the reason, no until
    const open_end = try judge(a, "Su 10:00+", wall("2026-12-06T11:00"), warsaw, .{});
    try tt.expectEqualStrings("unknown", open_end.open);
    try tt.expect(open_end.until == null and open_end.note == null);
    try tt.expectEqualStrings("The closing time is not given.", open_end.why.?);
    // no value, an unreadable one
    const none = try judge(a, "", wall("2026-12-07T10:00"), warsaw, .{});
    try tt.expectEqualStrings("unknown", none.open);
    try tt.expectEqualStrings("No opening hours are tagged.", none.why.?);
    const week = try judge(a, "week 01-53/2 Fr 09:00-12:00", wall("2026-12-07T10:00"), warsaw, .{});
    try tt.expectEqualStrings("These hours use week numbers, which planmcp can't read: check them before going.", week.why.?);
    // a flag is a note
    const table = try plTable(a);
    const pl = ctxOf(&table);
    const eve = try judge(a, "Mo-Fr 10:00-18:00", wall("2026-12-24T12:00"), warsaw, pl);
    try tt.expectEqualStrings("open", eve.open);
    try tt.expectEqualStrings("2026-12-24T18:00+01:00", eve.until.?);
    try tt.expectEqualStrings("It is a public holiday (Christmas Eve) and the hours don't say how holidays go; they may differ.", eve.note.?);
    try tt.expect(eve.why == null);
}

/// Whether a module is still the stub of the spec's order of work (its
/// doc says so). A test of what the module will do skips only then: once
/// the module is built, a regression fails the test.
fn isStub(source: []const u8) bool {
    return std.mem.indexOf(u8, source[0..@min(source.len, 2000)], "A stub with the spec's public declarations") != null;
}

test "sunrise_rules_with_a_place_rows_46_and_47" {
    // needs sun.zig's events
    if (isStub(@embedFile("sun.zig"))) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warsaw = tz.lookup("Europe/Warsaw").?;
    const ctx: Ctx = .{ .point = .{ .lat = 50.0614, .lon = 19.9366 }, .zone = warsaw };
    const v = "(sunrise+02:00)-(sunset-02:00)";
    _ = try expectAt(a, v, "2026-12-07T12:00", ctx, .open, null);
    _ = try expectAt(a, v, "2026-12-07T14:00", ctx, .closed, null);
    // sunrise about 07:24, sunset about 15:38: open about 09:24 to 13:38
    const p = try readValue(a, v);
    const spans = try day(a, &p, ymd(2026, 12, 7), ctx);
    try tt.expectEqual(@as(usize, 3), spans.len);
    try tt.expectEqual(State.open, spans[1].state);
    try tt.expect(@abs(@as(i64, spans[1].from) - (9 * 3600 + 24 * 60)) <= 180);
    try tt.expect(@abs(@as(i64, spans[1].to) - (13 * 3600 + 38 * 60)) <= 180);
    // no sunrise in a polar night: unknown
    const polar: Ctx = .{ .point = .{ .lat = 78.2, .lon = 15.6 }, .zone = tz.lookup("Arctic/Longyearbyen").? };
    const dark = try expectAt(a, "sunrise-sunset", "2026-12-07T12:00", polar, .unknown, null);
    try tt.expect(dark.no_sun);
    try tt.expectEqualStrings("The hours depend on sunrise or sunset, and there is none there that day.", try why(a, dark));
    // a night from sunset to sunrise: the morning, then the evening
    const night = try readValue(a, "sunset-sunrise");
    const dec7 = try day(a, &night, ymd(2026, 12, 7), ctx);
    try tt.expectEqual(@as(usize, 3), dec7.len);
    try tt.expectEqual(State.open, dec7[0].state);
    try tt.expectEqual(@as(u32, 0), dec7[0].from);
    try tt.expect(@abs(@as(i64, dec7[0].to) - (7 * 3600 + 24 * 60)) <= 180);
    try tt.expectEqual(State.open, dec7[2].state);
    try tt.expect(@abs(@as(i64, dec7[2].from) - (15 * 3600 + 40 * 60)) <= 180);
    try tt.expectEqual(@as(u32, 86400), dec7[2].to);
    // a fixed end the event has passed: closed that day, not open to midnight
    try tt.expectEqualStrings("closed", try hoursOn(a, "sunset-20:30", "2026-06-21", ctx));
    try tt.expectEqualStrings("closed", try hoursOn(a, "sunrise-07:00", "2026-12-07", ctx));
    // and open on a day the event comes first
    const winter = try hoursOn(a, "sunset-20:30", "2026-12-07", ctx);
    try tt.expect(std.mem.endsWith(u8, winter, "-20:30"));
}

// ---- open_at ----

const Fx = struct {
    arena: std.heap.ArenaAllocator = undefined,
    canned: fetch.Canned = undefined,
    cfg: config.Config = .{},
    e: Env = undefined,

    fn init(fx: *Fx, rules: []const fetch.Canned.Rule) void {
        fx.arena = .init(tt.allocator);
        fx.canned = .{ .gpa = tt.allocator, .rules = rules };
        fx.e = env.testEnv(fx.canned.fetcher(), &fx.cfg, test_now);
    }

    fn deinit(fx: *Fx) void {
        fx.canned.deinit();
        fx.arena.deinit();
    }

    fn alloc(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }

    fn text(fx: *Fx, in: OpenAtIn) ![]const u8 {
        const r = runOpenAt(&fx.e, fx.alloc(), in) catch |err| {
            std.debug.print("failed: {s}\n", .{fx.e.why});
            return err;
        };
        try tt.expect(!r.is_error);
        try tt.expect(r.text.len <= fx.cfg.max_output);
        return r.text;
    }

    fn answer(fx: *Fx, in: OpenAtIn) !jv.Value {
        return jv.parse(fx.alloc(), try fx.text(in)) orelse error.NotJson;
    }

    fn refused(fx: *Fx, in: OpenAtIn, sentence: []const u8) !void {
        try tt.expectError(error.Failed, runOpenAt(&fx.e, fx.alloc(), in));
        try tt.expectEqualStrings(sentence, fx.e.why);
    }
};

/// The tests of open_at at a point need geocode.zig's pointInfo.
fn geocodeIsStub() bool {
    return isStub(@embedFile("geocode.zig"));
}

test "open_at_answers_an_unreadable_value_without_asking_anyone" {
    var fx: Fx = .{};
    fx.init(&.{});
    defer fx.deinit();
    const t = try fx.text(.{ .opening_hours = "week 01-53/2 Fr 09:00-12:00", .at = "2026-12-07T10:00", .country = "PL" });
    try tt.expectEqualStrings("{\"raw\":\"week 01-53/2 Fr 09:00-12:00\",\"state\":\"unknown\",\"why\":\"These hours use week numbers, which planmcp can't read: check them before going.\",\"source\":\"Opening hours: the value given (OpenStreetMap syntax).\"}", t);
    try tt.expectEqual(@as(usize, 0), fx.canned.calls.items.len);
}

test "open_at_refuses_bad_input_with_its_sentence" {
    var fx: Fx = .{};
    fx.init(&.{});
    defer fx.deinit();
    const v = "Mo-Fr 09:00-17:00";
    try fx.refused(.{ .opening_hours = v }, "open_at needs at, or lat and lon for now.");
    try fx.refused(.{ .opening_hours = v, .at = "now" }, "open_at needs at, or lat and lon for now.");
    try fx.refused(.{ .opening_hours = v, .at = "10:00" }, "open_at: at needs a date (2026-12-07T10:00) when lat and lon aren't given.");
    try fx.refused(.{ .opening_hours = v, .at = "tomorrow" }, "open_at: at is a time as 2026-12-07T10:00, 10:00 or now.");
    try fx.refused(.{ .opening_hours = "  ", .at = "2026-12-07T10:00" }, "open_at needs opening_hours, as Mo-Fr 09:00-17:00.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .days = 8 }, "open_at: days is a whole number from 0 to 7.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .lat = 50.05 }, "open_at needs both lat and lon, or neither.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .lat = 91, .lon = 19 }, "open_at: lat is from -90 to 90 and lon from -180 to 180.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .country = "POL" }, "open_at: country is a two-letter code, as PL.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .region = "Bavaria" }, "open_at: region is a code as DE-BY.");
    try fx.refused(.{ .opening_hours = v, .at = "2026-12-07T10:00", .country = "PL", .region = "DE-BY" }, "open_at: region DE-BY is not in PL.");
    const long: [1025]u8 = @splat('x');
    try fx.refused(.{ .opening_hours = &long, .at = "2026-12-07T10:00" }, "open_at: opening_hours is too long.");
    try tt.expectEqual(@as(usize, 0), fx.canned.calls.items.len);
}

test "open_at_without_a_place_answers_in_wall_time" {
    var fx: Fx = .{};
    fx.init(&.{});
    defer fx.deinit();
    const t = try fx.text(.{ .opening_hours = "Mo-Fr 09:00-17:00", .at = "2026-12-07T10:00", .days = 2 });
    try tt.expectEqualStrings("{\"raw\":\"Mo-Fr 09:00-17:00\",\"at\":\"2026-12-07T10:00\",\"state\":\"open\",\"until\":\"2026-12-07T17:00\",\"note\":\"Times are local at the place.\",\"days\":[{\"date\":\"2026-12-07\",\"weekday\":\"Mon\",\"hours\":\"09:00-17:00\"},{\"date\":\"2026-12-08\",\"weekday\":\"Tue\",\"hours\":\"09:00-17:00\"}],\"source\":\"Opening hours: the value given (OpenStreetMap syntax).\"}", t);
    // an instant with an offset is read as the wall time it was written in
    var v = try fx.answer(.{ .opening_hours = "Mo-Fr 09:00-17:00", .at = "2026-12-07T08:30+01:00", .days = 0 });
    try tt.expectEqualStrings("2026-12-07T08:30", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("closed", jv.str(jv.get(v, "state")).?);
    try tt.expect(jv.get(v, "days") == null);
    v = try fx.answer(.{ .opening_hours = "Mo-Fr 09:00-17:00", .at = "2026-12-07 16:00Z" });
    try tt.expectEqualStrings("2026-12-07T16:00", jv.str(jv.get(v, "at")).?);
    // a weekend: the next opening, a closed day
    v = try fx.answer(.{ .opening_hours = "Mo-Fr 09:00-17:00", .at = "2026-12-05T10:00", .days = 3 });
    try tt.expectEqualStrings("2026-12-07T09:00", jv.str(jv.get(v, "until")).?);
    try tt.expectEqualStrings("closed", jv.str(jv.at(v, &.{ "days", "1", "hours" })).?);
    try tt.expectEqualStrings("Sun", jv.str(jv.at(v, &.{ "days", "1", "weekday" })).?);
    // the comment and the reason of an unknown answer
    v = try fx.answer(.{ .opening_hours = "Mo-Sa 08:00-13:00 || \"by appointment\"", .at = "2026-12-07T14:00", .days = 1 });
    try tt.expectEqualStrings("unknown", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("by appointment", jv.str(jv.get(v, "comment")).?);
    try tt.expectEqualStrings("Unknown: \"by appointment\".", jv.str(jv.get(v, "why")).?);
    try tt.expectEqualStrings("Times are local at the place.", jv.str(jv.get(v, "note")).?);
    try tt.expectEqualStrings("unknown 00:00-08:00 (by appointment), 08:00-13:00, unknown 13:00-24:00 (by appointment)", jv.str(jv.at(v, &.{ "days", "0", "hours" })).?);
    try tt.expectEqual(@as(usize, 0), fx.canned.calls.items.len);
}

test "open_at_keeps_to_max_output" {
    var fx: Fx = .{};
    fx.init(&.{});
    defer fx.deinit();
    const a = fx.alloc();
    // about 960 bytes of short spans: each day's hours are about 1 KB
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "Mo-Su ");
    var m: u32 = 0;
    while (o.items.len < 950) : (m += 10) {
        if (m > 0) try o.append(a, ',');
        try o.print(a, "{d:0>2}:{d:0>2}-{d:0>2}:{d:0>2}", .{ m / 60, m % 60, (m + 5) / 60, (m + 5) % 60 });
    }
    const value = o.items;
    try tt.expect(value.len <= 1024);
    const full = try fx.text(.{ .opening_hours = value, .at = "2026-12-07T10:00", .days = 7 });
    try tt.expectEqual(@as(usize, 7), jv.arr(jv.get(jv.parse(a, full), "days")).?.len);
    // less room: days dropped from the end and counted
    fx.cfg.max_output = 4000;
    const v = try fx.answer(.{ .opening_hours = value, .at = "2026-12-07T10:00", .days = 7 });
    const kept = jv.arr(jv.get(v, "days")).?.len;
    try tt.expect(kept >= 1 and kept < 7);
    try tt.expectEqual(@as(i64, @intCast(7 - kept)), jv.int(jv.get(v, "more")).?);
    // not even one day fits
    fx.cfg.max_output = 2000;
    try fx.refused(.{ .opening_hours = value, .at = "2026-12-07T10:00", .days = 7 }, "The answer would be too long; ask for less.");
}

test "open_at_goes_on_when_holidays_cant_be_read" {
    var fx: Fx = .{};
    fx.init(&.{.{ .op = "nager.holidays", .body = "{\"title\":\"The specified year '2026' is not supported\",\"status\":400}", .status = 400 }});
    defer fx.deinit();
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 10:00-18:00; PH off", .at = "2026-12-24T12:00", .country = "pl" });
    try tt.expectEqualStrings("unknown", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("It depends on whether 2026-12-24 is a public holiday there, which planmcp couldn't check.", jv.str(jv.get(v, "why")).?);
    const note = jv.str(jv.get(v, "note")).?;
    try tt.expect(std.mem.startsWith(u8, note, "Times are local at the place. Public holidays couldn't be read: "));
    try tt.expectEqualStrings(src_value, jv.str(jv.get(v, "source")).?);
    try tt.expectEqualStrings("unknown 10:00-18:00 (depends on whether it is a public holiday)", jv.str(jv.at(v, &.{ "days", "0", "hours" })).?);
}

test "open_at_reads_a_dated_at_as_wall_time_when_the_place_cant_be_looked_up" {
    var fx: Fx = .{};
    fx.init(&.{.{ .op = "transitous.reverse", .body = "", .status = 503, .content_type = "text/html" }});
    defer fx.deinit();
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 10:00-18:00", .at = "2026-12-07T10:00", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("open", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("2026-12-07T10:00", jv.str(jv.get(v, "at")).?);
    const note = jv.str(jv.get(v, "note")).?;
    try tt.expect(std.mem.startsWith(u8, note, "The place's time zone couldn't be looked up: "));
    try tt.expect(std.mem.endsWith(u8, note, " Times are local at the place."));
    try tt.expectEqualStrings(src_value, jv.str(jv.get(v, "source")).?);
    // now needs the zone
    try tt.expectError(error.Failed, runOpenAt(&fx.e, fx.alloc(), .{ .opening_hours = "Mo-Fr 10:00-18:00", .lat = 50.0547, .lon = 19.9353 }));
    try tt.expect(fx.e.why.len > 0);
    try tt.expectError(error.Failed, runOpenAt(&fx.e, fx.alloc(), .{ .opening_hours = "Mo-Fr 10:00-18:00", .at = "10:00", .lat = 50.0547, .lon = 19.9353 }));
}

test "open_at_across_new_year" {
    var fx: Fx = .{};
    fx.init(&.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = pl_2026 },
        .{ .op = "nager.holidays", .has = "/PL/2027", .body = pl_2027 },
    });
    defer fx.deinit();
    // the next opening is in January, past New Year's Day and a weekend
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 08:00-17:00; PH off", .at = "2026-12-31T19:00", .country = "PL", .days = 2 });
    try tt.expectEqualStrings("closed", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("2027-01-04T08:00", jv.str(jv.get(v, "until")).?);
    try tt.expectEqualStrings("New Year's Day", jv.str(jv.at(v, &.{ "days", "1", "holiday" })).?);
    try tt.expectEqualStrings("closed", jv.str(jv.at(v, &.{ "days", "1", "hours" })).?);
    // New Year's night at a bar: 31 December (a Thursday, not a holiday)
    // has no spill-over, and Friday's rules start afresh
    const bar = "Mo-Th 10:00-22:00; Fr,Sa 10:00-02:00; Su,PH 12:00-02:00";
    const w = try fx.answer(.{ .opening_hours = bar, .at = "2027-01-01T01:00", .country = "PL", .days = 1 });
    try tt.expectEqualStrings("closed", jv.str(jv.get(w, "state")).?);
    try tt.expectEqualStrings("2027-01-01T12:00", jv.str(jv.get(w, "until")).?);
    try tt.expectEqualStrings("New Year's Day", jv.str(jv.get(w, "holiday")).?);
    try tt.expectEqualStrings("12:00-24:00", jv.str(jv.at(w, &.{ "days", "0", "hours" })).?);
    // the next night spills into Saturday
    const x = try fx.answer(.{ .opening_hours = bar, .at = "2027-01-02T01:00", .country = "PL", .days = 0 });
    try tt.expectEqualStrings("open", jv.str(jv.get(x, "state")).?);
    try tt.expectEqualStrings("2027-01-02T02:00", jv.str(jv.get(x, "until")).?);
}

test "open_at_on_1_january_goes_on_when_the_year_before_cant_be_read" {
    var fx: Fx = .{};
    fx.init(&.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = "{\"status\":500}", .status = 500 },
        .{ .op = "nager.holidays", .has = "/PL/2027", .body = pl_2027 },
    });
    defer fx.deinit();
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 08:00-17:00; PH off", .at = "2027-01-01T10:00", .country = "PL", .days = 1 });
    try tt.expectEqualStrings("closed", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("New Year's Day", jv.str(jv.get(v, "holiday")).?);
    try tt.expectEqualStrings(out.src_nager, jv.str(jv.get(v, "source")).?);
}

test "open_at_on_christmas_eve_in_poland_names_the_holidays" {
    var fx: Fx = .{};
    fx.init(&.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = pl_2026 },
        .{ .op = "nager.holidays", .has = "/PL/2027", .body = pl_2027 },
    });
    defer fx.deinit();
    const v = try fx.answer(.{ .opening_hours = "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", .at = "2026-12-24T10:00", .country = "PL", .days = 3 });
    try tt.expectEqualStrings("2026-12-24T10:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("closed", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("2026-12-27T12:30", jv.str(jv.get(v, "until")).?);
    try tt.expectEqualStrings("Christmas Eve", jv.str(jv.get(v, "holiday")).?);
    const names = [_][]const u8{ "Christmas Eve", "Christmas Day", "St. Stephen's Day" };
    for (names, 0..) |name, i| {
        const d = jv.at(v, &.{ "days", &.{@intCast('0' + i)} });
        try tt.expectEqualStrings(name, jv.str(jv.get(d, "holiday")).?);
        try tt.expectEqualStrings("closed", jv.str(jv.get(d, "hours")).?);
    }
    try tt.expectEqualStrings("Thu", jv.str(jv.at(v, &.{ "days", "0", "weekday" })).?);
    try tt.expectEqualStrings(out.src_nager, jv.str(jv.get(v, "source")).?);
    try tt.expectEqualStrings("Times are local at the place.", jv.str(jv.get(v, "note")).?);
    // smoke check 15: Christmas Day, two days
    const w = try fx.answer(.{ .opening_hours = "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", .at = "2026-12-25T10:00", .country = "PL", .days = 2 });
    try tt.expectEqualStrings("closed", jv.str(jv.get(w, "state")).?);
    try tt.expectEqualStrings("Christmas Day", jv.str(jv.get(w, "holiday")).?);
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(w, "days")).?.len);
    // a holiday the value doesn't speak of
    const x = try fx.answer(.{ .opening_hours = "Mo-Fr 10:00-18:00", .at = "2026-12-24T12:00", .country = "PL", .days = 0 });
    try tt.expectEqualStrings("open", jv.str(jv.get(x, "state")).?);
    try tt.expectEqualStrings("It is a public holiday (Christmas Eve) and the hours don't say how holidays go; they may differ. Times are local at the place.", jv.str(jv.get(x, "note")).?);
    // row 56 over holidays.ctxFn and a table of 2026
    const a = fx.alloc();
    const table: holidays.Table = .{ .list = try holidays.parse(a, jv.parse(a, pl_2026).?), .region = "", .first_day = ymd(2026, 1, 1), .last_day = ymd(2026, 12, 31) };
    const ctx: Ctx = .{ .holiday = holidays.ctxFn, .holiday_ctx = &table };
    for ([_][]const u8{ "2026-12-24", "2026-12-25", "2026-12-26" }) |date|
        try tt.expectEqualStrings("closed", try hoursOn(a, "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", date, ctx));
    _ = try expectAt(a, "Mo-Fr 09:00-17:00; PH 10:00-12:00; PH Su off", "2026-05-03T11:00", ctx, .closed, null);
}

test "open_at_at_a_point_uses_its_zone_and_country" {
    if (geocodeIsStub()) return error.SkipZigTest;
    var fx: Fx = .{};
    fx.init(&.{
        .{ .op = "transitous.reverse", .body = reverse_fixture },
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = pl_2026 },
    });
    defer fx.deinit();
    // now is 2026-12-07T07:30+01:00
    const v = try fx.answer(.{ .opening_hours = "Tu-Su 09:30-17:00", .lat = 50.0547, .lon = 19.9353 });
    try tt.expectEqualStrings("2026-12-07T07:30+01:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("closed", jv.str(jv.get(v, "state")).?);
    try tt.expectEqualStrings("2026-12-08T09:30+01:00", jv.str(jv.get(v, "until")).?);
    try tt.expect(jv.get(v, "note") == null);
    try tt.expectEqualStrings(try out.sources(fx.alloc(), &.{ out.src_transitous, out.src_nager }), jv.str(jv.get(v, "source")).?);
    // a clock time is today there
    const w = try fx.answer(.{ .opening_hours = "Tu-Su 09:30-17:00", .at = "18:00", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("2026-12-07T18:00+01:00", jv.str(jv.get(w, "at")).?);
    // an instant is read in the place's zone
    const x = try fx.answer(.{ .opening_hours = "Tu-Su 09:30-17:00", .at = "2026-12-08T08:45Z", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("2026-12-08T09:45+01:00", jv.str(jv.get(x, "at")).?);
    try tt.expectEqualStrings("open", jv.str(jv.get(x, "state")).?);
    // the repeated autumn hour: an instant keeps its own offset
    const y = try fx.answer(.{ .opening_hours = "24/7", .at = "2026-10-25T01:30Z", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("2026-10-25T02:30+01:00", jv.str(jv.get(y, "at")).?);
    const z = try fx.answer(.{ .opening_hours = "24/7", .at = "2026-10-25T00:30Z", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("2026-10-25T02:30+02:00", jv.str(jv.get(z, "at")).?);
    // a wall time the spring change skips is the hour after, in at and until alike
    const s = try fx.answer(.{ .opening_hours = "Mo-Su 03:00-04:00", .at = "2026-03-29T02:30", .lat = 50.0547, .lon = 19.9353, .days = 0 });
    try tt.expectEqualStrings("2026-03-29T03:30+02:00", jv.str(jv.get(s, "at")).?);
    try tt.expectEqualStrings("open", jv.str(jv.get(s, "state")).?);
    try tt.expectEqualStrings("2026-03-29T04:00+02:00", jv.str(jv.get(s, "until")).?);
}

test "open_at_at_a_point_in_a_zone_planmcp_doesnt_know_uses_utc" {
    if (geocodeIsStub()) return error.SkipZigTest;
    var fx: Fx = .{};
    fx.init(&.{.{ .op = "transitous.reverse", .body = "[{\"type\":\"PLACE\",\"name\":\"Somewhere\",\"lat\":10.5,\"lon\":20.5,\"tz\":\"Mars/Olympus\"}]" }});
    defer fx.deinit();
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 09:00-17:00", .lat = 10.5, .lon = 20.5, .days = 0 });
    try tt.expectEqualStrings("2026-12-07T06:30+00:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("Times are in UTC: the place's time zone (Mars/Olympus) is unknown to planmcp.", jv.str(jv.get(v, "note")).?);
    // the sun's times are in UTC too: sunrise there is about 05:00 UTC
    if (!isStub(@embedFile("sun.zig"))) {
        const w = try fx.answer(.{ .opening_hours = "sunrise-sunset", .lat = 10.5, .lon = 20.5, .days = 0 });
        try tt.expectEqualStrings("open", jv.str(jv.get(w, "state")).?);
    }
}

test "open_at_at_a_point_with_no_zone_needs_a_date" {
    if (geocodeIsStub()) return error.SkipZigTest;
    var fx: Fx = .{};
    fx.init(&.{.{ .op = "transitous.reverse", .body = "[]" }});
    defer fx.deinit();
    try fx.refused(.{ .opening_hours = "Mo-Fr 09:00-17:00", .lat = 0.5, .lon = -30.5 }, "open_at couldn't find the time zone at lat and lon; give at with a date, as 2026-12-07T10:00.");
    const v = try fx.answer(.{ .opening_hours = "Mo-Fr 09:00-17:00", .at = "2026-12-07T10:00", .lat = 0.5, .lon = -30.5, .days = 0 });
    try tt.expectEqualStrings("2026-12-07T10:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("Times are local at the place.", jv.str(jv.get(v, "note")).?);
    try tt.expectEqualStrings(out.src_transitous, jv.str(jv.get(v, "source")).?);
}
