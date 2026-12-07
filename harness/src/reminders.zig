//! A household member's own reminders: `state/member-reminders/NAME`, one
//! JSON object a line, written whole. Each is said once, at its minute, in
//! the conversation it was set from (core.zig, written before it is said),
//! then gone. The owner's reminders are schedules (triggers.zig); these
//! are only ever the member's.
const std = @import("std");
const jv = @import("jv.zig");
const model = @import("model.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

pub const name = "reminder";
/// Reminders one member keeps at once.
pub const max = 20;
pub const max_text = 200;

pub const Reminder = struct {
    /// Unix seconds.
    at: i64,
    text: []const u8,
    /// Where it was set, and is said.
    conv: []const u8,
};

pub const tool_def: model.ToolDef = .{
    .name = name,
    .description = "The member's own reminders, said to them in this chat at the time. add: when (YYYY-MM-DD HH:MM, the household's time) and text (\"call the dentist\"). list: theirs, numbered. remove: number from list.",
    .schema_json =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["add","list","remove"]},"when":{"type":"string","description":"add: YYYY-MM-DD HH:MM"},"text":{"type":"string","description":"add: what to remind of"},"number":{"type":"integer","description":"remove: the reminder's number in list"}},"required":["action"]}
    ,
};

/// What the gate decides on: `add`, `list` or `remove N`.
pub fn gateArg(a: Allocator, input_json: []const u8) ![]const u8 {
    const v = jv.parse(a, input_json) orelse return error.BadInput;
    const action = jv.str(jv.get(v, "action")) orelse return error.BadInput;
    if (std.mem.eql(u8, action, "add") or std.mem.eql(u8, action, "list")) return action;
    if (std.mem.eql(u8, action, "remove")) return std.fmt.allocPrint(a, "remove {d}", .{jv.int(jv.get(v, "number")) orelse return error.BadInput});
    return error.BadInput;
}

/// The household's offset from UTC, in minutes east, at a moment: its
/// zone's (`[chat] utc_offset = auto`: `at`), daylight saving included,
/// or `fixed` (`utc_offset = +HH:MM`, or when there is no `at`).
pub const Zone = struct {
    fixed: i32 = 0,
    ctx: ?*anyopaque = null,
    at: ?*const fn (ctx: ?*anyopaque, at_s: i64) i32 = null,

    pub fn offsetAt(z: Zone, at_s: i64) i32 {
        return if (z.at) |f| f(z.ctx, at_s) else z.fixed;
    }

    /// The moment local time `local_s` (seconds since 1970 on the
    /// household's clock) is, with the offset in effect then. A time the
    /// clocks skip is taken with the offset before the change (02:30 is
    /// 03:30 after it); a time they show twice is the first.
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
};

/// "2026-12-24 09:30" in the household's time as Unix seconds, with the
/// offset in effect on that day; null when it isn't one.
pub fn parseWhen(text_in: []const u8, zone: Zone) ?i64 {
    const text = std.mem.trim(u8, text_in, " \t");
    if (text.len != 16 or (text[10] != ' ' and text[10] != 'T')) return null;
    const y = std.fmt.parseInt(u16, text[0..4], 10) catch return null;
    if (text[4] != '-' or text[7] != '-' or text[13] != ':') return null;
    const m = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    const hh = std.fmt.parseInt(u8, text[11..13], 10) catch return null;
    const mm = std.fmt.parseInt(u8, text[14..16], 10) catch return null;
    if (y < 1970 or m < 1 or m > 12 or d < 1 or d > 31 or hh > 23 or mm > 59) return null;
    const day = util.daysFromCivil(y, m, d);
    const back = util.civil(day);
    if (back.m != m or back.d != d) return null;
    return zone.moment(day * 86400 + @as(i64, hh) * 3600 + @as(i64, mm) * 60);
}

/// "Tue 24 Dec 09:30" in the household's time on that day.
pub fn whenText(a: Allocator, at: i64, zone: Zone) ![]const u8 {
    const local = at + @as(i64, zone.offsetAt(at)) * 60;
    const day = @divFloor(local, 86400);
    const c = util.civil(day);
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const days = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const second: u64 = @intCast(@mod(local, 86400));
    return std.fmt.allocPrint(a, "{s} {d} {s} {d:0>2}:{d:0>2}", .{ days[@intCast(util.weekday(day))], c.d, months[c.m - 1], second / 3600, second % 3600 / 60 });
}

/// The file's reminders, in time order; lines that don't read are left out.
pub fn parseFile(a: Allocator, text: []const u8) ![]Reminder {
    var out: std.ArrayList(Reminder) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const v = jv.parse(a, line) orelse continue;
        const at = jv.int(jv.get(v, "at")) orelse continue;
        const text_v = jv.str(jv.get(v, "text")) orelse continue;
        const conv = jv.str(jv.get(v, "conv")) orelse continue;
        try out.append(a, .{ .at = at, .text = text_v, .conv = conv });
    }
    sort(out.items);
    return out.items;
}

pub fn sort(list: []Reminder) void {
    std.mem.sort(Reminder, list, {}, struct {
        fn lt(_: void, x: Reminder, y: Reminder) bool {
            return x.at < y.at;
        }
    }.lt);
}

pub fn fileText(a: Allocator, list: []const Reminder) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (list) |r| {
        try o.print(a, "{{\"at\":{d},\"text\":", .{r.at});
        try util.jsonString(&o, a, r.text);
        try o.appendSlice(a, ",\"conv\":");
        try util.jsonString(&o, a, r.conv);
        try o.appendSlice(a, "}\n");
    }
    return o.items;
}

/// The list as the member reads it, numbered.
pub fn listText(a: Allocator, list: []const Reminder, zone: Zone) ![]const u8 {
    if (list.len == 0) return "No reminders.";
    var o: std.ArrayList(u8) = .empty;
    for (list, 1..) |r, i| try o.print(a, "{s}{d}. {s}: {s}", .{ if (i > 1) "\n" else "", i, try whenText(a, r.at, zone), r.text });
    return o.items;
}

const t = std.testing;

test "a_members_reminders_read_round_trip_and_list" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = parseWhen("2026-12-24 09:30", .{ .fixed = 60 }).?;
    try t.expectEqual(parseWhen("2026-12-24 08:30", .{}).?, at);
    try t.expectEqualStrings("Thu 24 Dec 09:30", try whenText(a, at, .{ .fixed = 60 }));
    for ([_][]const u8{ "2026-02-30 09:00", "tomorrow 9", "2026-12-24 24:00", "2026-12-24" }) |x| try t.expect(parseWhen(x, .{}) == null);
    const list = [_]Reminder{ .{ .at = at + 60, .text = "call \"Ola\"", .conv = "anna" }, .{ .at = at, .text = "dentist", .conv = "home" } };
    const back = try parseFile(a, try fileText(a, &list));
    try t.expectEqual(2, back.len);
    try t.expectEqualStrings("dentist", back[0].text);
    try t.expectEqualStrings("call \"Ola\"", back[1].text);
    try t.expectEqualStrings("anna", back[1].conv);
    try t.expectEqualStrings("1. Thu 24 Dec 09:30: dentist\n2. Thu 24 Dec 09:31: call \"Ola\"", try listText(a, back, .{ .fixed = 60 }));
    try t.expectEqualStrings("remove 2", try gateArg(a, "{\"action\":\"remove\",\"number\":2}"));
    try t.expectError(error.BadInput, gateArg(a, "{\"action\":\"remove\"}"));
}

test "a_reminder_across_a_clock_change_keeps_its_local_time" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zones = @import("zones.zig");
    const Rules = struct {
        // Europe/Warsaw and America/New_York as their zone files end
        fn warsaw(_: ?*anyopaque, at_s: i64) i32 {
            return zones.footerOffset("CET-1CEST,M3.5.0,M10.5.0/3", at_s).?;
        }
        fn newYork(_: ?*anyopaque, at_s: i64) i32 {
            return zones.footerOffset("EST5EDT,M3.2.0,M11.1.0", at_s).?;
        }
    };
    const utc = struct {
        fn at(y: i64, m: u8, d: u8, hh: i64, mm: i64) i64 {
            return util.daysFromCivil(y, m, d) * 86400 + hh * 3600 + mm * 60;
        }
    }.at;
    const warsaw: Zone = .{ .fixed = 60, .at = Rules.warsaw };
    // set in winter for a summer day: that day's offset (+02:00), not today's
    try t.expectEqual(utc(2027, 4, 2, 7, 0), parseWhen("2027-04-02 09:00", warsaw).?);
    try t.expectEqualStrings("Fri 2 Apr 09:00", try whenText(a, utc(2027, 4, 2, 7, 0), warsaw));
    try t.expectEqual(utc(2027, 1, 10, 8, 0), parseWhen("2027-01-10 09:00", warsaw).?);
    try t.expectEqualStrings("Sun 10 Jan 09:00", try whenText(a, utc(2027, 1, 10, 8, 0), warsaw));
    // the morning of the change itself
    try t.expectEqual(utc(2027, 3, 28, 3, 0), parseWhen("2027-03-28 05:00", warsaw).?);
    // a time the clocks skip (02:30 on 28 March): the same moment as 03:30 after it
    try t.expectEqual(utc(2027, 3, 28, 1, 30), parseWhen("2027-03-28 02:30", warsaw).?);
    // a time the clocks show twice (02:30 on 31 October): the first
    try t.expectEqual(utc(2027, 10, 31, 0, 30), parseWhen("2027-10-31 02:30", warsaw).?);
    try t.expectEqual(utc(2027, 10, 31, 2, 30), parseWhen("2027-10-31 03:30", warsaw).?);
    const ny: Zone = .{ .fixed = -300, .at = Rules.newYork };
    try t.expectEqual(utc(2027, 3, 20, 13, 0), parseWhen("2027-03-20 09:00", ny).?);
    try t.expectEqual(utc(2027, 3, 10, 14, 0), parseWhen("2027-03-10 09:00", ny).?);
    const list = [_]Reminder{ .{ .at = utc(2027, 3, 10, 14, 0), .text = "x", .conv = "c" }, .{ .at = utc(2027, 3, 20, 13, 0), .text = "y", .conv = "c" } };
    try t.expectEqualStrings("1. Wed 10 Mar 09:00: x\n2. Sat 20 Mar 09:00: y", try listText(a, &list, ny));
    // a fixed offset (utc_offset = +HH:MM) is that offset on every day
    try t.expectEqual(utc(2027, 4, 2, 8, 0), parseWhen("2027-04-02 09:00", .{ .fixed = 60 }).?);
}
