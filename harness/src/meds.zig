//! Health (the household spec's §5): reminders, no advice. A medication
//! reminder is a workflow: `/med add NAME at 08:00, 20:00` fills in
//! examples/butler/workflows/medicine.wf as `workflows/med-N.wf` (N from 1
//! to 20, never the medicine's name, so the log never names one) and a
//! schedule per time in triggers.ini (`[med-N-0800]`, `late = 3h`). Its
//! first line, the mark, says what /med wrote: `/meds` lists from it, and
//! `/med add` again keeps its number and who is told. At each time the
//! remind step shows "Time for NAME (08:00)." with [Taken], once more 30
//! minutes on, ringing in quiet hours; the member asked for hears after an
//! hour by a fixed line (the time, never the name); `private yes` keeps
//! its text out of the log. `state/meds` of before is read once, by
//! `readOld`, to move it. Bedtime: the night after `[butler] bedtime`, and
//! its one gentle line. Every line here is a fixed text: no advice. Pure.
const std = @import("std");
const util = @import("util.zig");
const zones = @import("zones.zig");
const config = @import("config.zig");
const butler = @import("butler.zig");
const household = @import("household.zig");
const shipped = @import("butler_files");
const Allocator = std.mem.Allocator;

pub const max_meds = 20;
pub const max_times = 8;
/// A medication's name, in bytes.
pub const max_name = 40;

/// The owner's day number at `now_s`.
pub fn dayOf(now_s: i64, zone: zones.Zone) i64 {
    return zone.day(now_s);
}

/// Minute `at` of the owner's day `day`, as Unix seconds.
pub fn slotTime(day: i64, at: u16, zone: zones.Zone) i64 {
    return zone.on(day, at);
}

/// "08:00".
pub fn clock(buf: *[5]u8, at: u16) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ at / 60, at % 60 }) catch "--:--";
}

fn capital(a: Allocator, s: []const u8) ![]const u8 {
    const out = try a.dupe(u8, s);
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

// ---- the commands ----

pub const Command = union(enum) {
    list,
    add: struct { name: []const u8, times: []const u16 },
    rm: []const u8,
    tell: struct { name: []const u8, member: []const u8 },
    /// Why it doesn't read: what to send instead.
    usage: []const u8,
};

pub const usage =
    \\Use /med add NAME at 08:00, 20:00 (a reminder with Taken at each time), /med rm NAME, /med tell NAME MEMBER (they hear when one isn't taken in an hour; /med tell NAME off stops it), and /meds.
;

/// `/med …` or `/meds`.
pub fn parseCommand(a: Allocator, cmd: []const u8, rest_in: []const u8) !Command {
    const rest = std.mem.trim(u8, rest_in, " \t\r\n");
    if (std.mem.eql(u8, cmd, "/meds")) return if (rest.len == 0) .list else .{ .usage = usage };
    if (rest.len == 0) return .list;
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    const op = rest[0..sp];
    const arg = std.mem.trim(u8, rest[sp..], " \t");
    if (std.ascii.eqlIgnoreCase(op, "add")) {
        const at = lastAt(arg) orelse return .{ .usage = "Say the times after at: /med add NAME at 08:00, 20:00." };
        const name = std.mem.trim(u8, arg[0..at], " \t");
        if (nameProblem(name)) |why| return .{ .usage = why };
        const times = parseTimes(a, arg[at + 4 ..]) catch |e| return .{ .usage = switch (e) {
            error.TooManyTimes => "At most 8 times a day.",
            error.NoTimes => "Say the times after at: /med add NAME at 08:00, 20:00.",
            else => "Times are like 08:00 or 8:00, separated by commas.",
        } };
        return .{ .add = .{ .name = name, .times = times } };
    }
    if (std.ascii.eqlIgnoreCase(op, "rm")) {
        if (arg.len == 0) return .{ .usage = "Use /med rm NAME." };
        return .{ .rm = arg };
    }
    if (std.ascii.eqlIgnoreCase(op, "tell")) {
        const last = std.mem.lastIndexOfAny(u8, arg, " \t") orelse return .{ .usage = "Use /med tell NAME MEMBER, or /med tell NAME off." };
        const name = std.mem.trim(u8, arg[0..last], " \t");
        const member = std.mem.trim(u8, arg[last + 1 ..], " \t");
        if (name.len == 0 or member.len == 0) return .{ .usage = "Use /med tell NAME MEMBER, or /med tell NAME off." };
        return .{ .tell = .{ .name = name, .member = if (std.ascii.eqlIgnoreCase(member, "off")) "" else try std.ascii.allocLowerString(a, member) } };
    }
    return .{ .usage = usage };
}

/// Where the last " at " of `s` is (any case).
fn lastAt(s: []const u8) ?usize {
    var i = s.len;
    while (i >= 4) : (i -= 1) {
        const w = s[i - 4 .. i];
        if (std.ascii.eqlIgnoreCase(w, " at ")) return i - 4;
    }
    return null;
}

/// The characters a name never has: it is never a value (`{}`), a
/// placeholder (`<>`), a section (`[]`) or a comment (`#`, `;`) in the
/// files it is written into.
const not_in_names = "{}<>[]#;";

/// Why `name` can't be a medication's name; null: it can.
pub fn nameProblem(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "Name the medication: /med add NAME at 08:00.";
    if (name.len > max_name) return "A name of at most 40 letters, please.";
    if (name[0] == '/') return "Name the medication: /med add NAME at 08:00.";
    for (name) |ch| if (ch < 0x20 or ch == 0x7f or ch == '"' or ch == '\\') return "A name in plain words, please.";
    for (name) |ch| if (std.mem.indexOfScalar(u8, not_in_names, ch) != null) return "A name without { } < > [ ] # or ;, please.";
    return null;
}

/// "08:00, 20:00", "8:00 and 20:00" → sorted minutes, each once.
pub fn parseTimes(a: Allocator, s: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    var it = std.mem.tokenizeAny(u8, s, ", \t");
    while (it.next()) |w| {
        if (std.ascii.eqlIgnoreCase(w, "and")) continue;
        const m = clockOf(w) orelse return error.BadTime;
        if (std.mem.indexOfScalar(u16, out.items, m) != null) continue;
        if (out.items.len == max_times) return error.TooManyTimes;
        try out.append(a, m);
    }
    if (out.items.len == 0) return error.NoTimes;
    std.mem.sort(u16, out.items, {}, std.sort.asc(u16));
    return out.items;
}

/// "8:00" or "08:00" → minutes.
fn clockOf(w: []const u8) ?u16 {
    if (w.len == 4 and w[1] == ':') {
        var b: [5]u8 = undefined;
        b[0] = '0';
        @memcpy(b[1..], w);
        return config.parseClock(&b) catch null;
    }
    return config.parseClock(w) catch null;
}

/// `/med`'s words as the log keeps them: the first, never a name.
pub fn loggedArgs(rest: []const u8) []const u8 {
    const r = std.mem.trim(u8, rest, " \t");
    if (r.len == 0) return "";
    const sp = std.mem.indexOfAny(u8, r, " \t") orelse return if (std.ascii.eqlIgnoreCase(r, "add") or std.ascii.eqlIgnoreCase(r, "rm") or std.ascii.eqlIgnoreCase(r, "tell")) r else "(withheld)";
    const op = r[0..sp];
    if (std.ascii.eqlIgnoreCase(op, "add")) return "add (withheld)";
    if (std.ascii.eqlIgnoreCase(op, "rm")) return "rm (withheld)";
    if (std.ascii.eqlIgnoreCase(op, "tell")) return "tell (withheld)";
    return "(withheld)";
}

/// "08:00 and 20:00".
pub fn timesText(a: Allocator, times: []const u16) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (times) |m| {
        var b: [5]u8 = undefined;
        try parts.append(a, try a.dupe(u8, clock(&b, m)));
    }
    if (parts.items.len == 1) return parts.items[0];
    return std.fmt.allocPrint(a, "{s} and {s}", .{ try std.mem.join(a, ", ", parts.items[0 .. parts.items.len - 1]), parts.items[parts.items.len - 1] });
}

// ---- the files /med writes ----

/// "med-3": medication `n`'s workflow.
pub fn workflowName(a: Allocator, n: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "med-{d}", .{n});
}

/// "med-3-0800": its schedule at minute `at`.
pub fn sectionName(a: Allocator, n: u32, at: u16) ![]const u8 {
    return std.fmt.allocPrint(a, "med-{d}-{d:0>2}{d:0>2}", .{ n, at / 60, at % 60 });
}

/// N of a file `med-N.wf` (N without a leading zero); null: no such name.
pub fn numberOf(file: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, file, "med-") or !std.mem.endsWith(u8, file, ".wf")) return null;
    const digits = file["med-".len .. file.len - ".wf".len];
    if (digits.len == 0 or digits.len > 4 or digits[0] == '0') return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// Whether triggers.ini's section `name` is medication `n`'s (`med-N-HHMM`).
pub fn isSectionOf(name: []const u8, n: u32) bool {
    var buf: [24]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "med-{d}-", .{n}) catch return false;
    if (!std.mem.startsWith(u8, name, prefix) or name.len != prefix.len + 4) return false;
    for (name[prefix.len..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

pub const Files = struct { workflow: []const u8, triggers: []const u8 };

/// Medication `n`'s files: `workflows/med-N.wf` (medicine.wf filled in;
/// the tell line only with a `member`) and its triggers.ini sections, one
/// per time, each with its mark.
pub fn files(a: Allocator, n: u32, name: []const u8, times: []const u16, member: []const u8, date: []const u8) !Files {
    const wf = try workflowName(a, n);
    var schedules: std.ArrayList([]const u8) = .empty;
    var trig: std.ArrayList(u8) = .empty;
    for (times, 0..) |at, i| {
        var b: [5]u8 = undefined;
        const hm = clock(&b, at);
        const section = try sectionName(a, n, at);
        try schedules.append(a, try std.fmt.allocPrint(a, "schedule:{s}", .{section}));
        if (i > 0) try trig.append(a, '\n');
        try trig.print(a, "; added by /med {s}: {s} at {s}\n[{s}]\nat = {s}\nlate = 3h\nstart = workflow {s} {s}\n", .{ date, wf, hm, section, hm, wf, hm });
    }
    const values = [_]butler.Value{
        .{ .key = "date", .value = date },
        .{ .key = "name", .value = name },
        .{ .key = "n", .value = try std.fmt.allocPrint(a, "{d}", .{n}) },
        .{ .key = "times", .value = try timesText(a, times) },
        .{ .key = "schedules", .value = try std.mem.join(a, ", ", schedules.items) },
        .{ .key = "member", .value = member },
        .{ .key = "member or nobody", .value = if (member.len > 0) member else "nobody" },
    };
    const flags: []const []const u8 = if (member.len > 0) &.{"tell"} else &.{};
    var missing: []const u8 = "";
    return .{ .workflow = try butler.fill(a, shipped.medicine, &values, flags, &missing), .triggers = trig.items };
}

/// What a med-N.wf's first line says /med wrote: the day, the name, the
/// times and the member told ("": nobody).
pub const Mark = struct { date: []const u8, name: []const u8, times: []const u16, tell: []const u8 };

/// The mark of a workflow's text; null when its first line is none.
pub fn markOf(a: Allocator, text: []const u8) ?Mark {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const line = std.mem.trimEnd(u8, text[0..end], " \t\r");
    const head = "# added by /med ";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const rest = line[head.len..];
    const colon = std.mem.indexOf(u8, rest, ": ") orelse return null;
    const body = rest[colon + 2 ..];
    const semi = std.mem.lastIndexOf(u8, body, "; tell ") orelse return null;
    const who = body[semi + "; tell ".len ..];
    const named = body[0..semi];
    const at = lastAt(named) orelse return null;
    const name = std.mem.trim(u8, named[0..at], " \t");
    if (nameProblem(name) != null) return null;
    const times = parseTimes(a, named[at + 4 ..]) catch return null;
    const tell = if (std.mem.eql(u8, who, "nobody")) "" else who;
    if (tell.len > 0 and !household.validName(tell)) return null;
    return .{ .date = rest[0..colon], .name = name, .times = times, .tell = tell };
}

/// Whether `text` is medication `n`'s workflow as /med wrote it for mark
/// `m`, nothing changed by hand (line ends aside).
pub fn asWritten(a: Allocator, n: u32, m: Mark, text: []const u8) bool {
    const f = files(a, n, m.name, m.times, m.tell, m.date) catch return false;
    const plain = if (std.mem.indexOf(u8, text, "\r\n") == null) text else std.mem.replaceOwned(u8, a, text, "\r\n", "\n") catch return false;
    return std.mem.eql(u8, f.workflow, plain);
}

/// triggers.ini's `text` without medication `n`'s sections (and the marks
/// above them), then `sections` at its end ("": none).
pub fn withSections(a: Allocator, text: []const u8, n: u32, sections: []const u8) ![]const u8 {
    var out = text;
    while (sectionIn(out, n)) |name| out = butler.dropSection(a, out, name) catch break;
    const base = std.mem.trimEnd(u8, out, " \t\r\n");
    if (sections.len == 0) return if (base.len > 0) std.fmt.allocPrint(a, "{s}\n", .{base}) else "";
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ base, if (base.len > 0) "\n\n" else "", sections });
}

/// The first of medication `n`'s sections in `text`.
fn sectionIn(text: []const u8, n: u32) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len < 2 or l[0] != '[' or l[l.len - 1] != ']') continue;
        if (isSectionOf(l[1 .. l.len - 1], n)) return l[1 .. l.len - 1];
    }
    return null;
}

/// `/meds`' line for a medication: "Metformin: 08:00, 20:00. Anna hears
/// if one isn't taken in an hour."
pub fn listLine(a: Allocator, m: Mark) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s}: ", .{m.name});
    for (m.times, 0..) |at, j| {
        var b: [5]u8 = undefined;
        try o.print(a, "{s}{s}", .{ if (j > 0) ", " else "", clock(&b, at) });
    }
    try o.append(a, '.');
    if (m.tell.len > 0) try o.print(a, " {s} hears if one isn't taken in an hour.", .{try capital(a, m.tell)});
    return o.items;
}

// ---- state/meds of before: read once, for the move ----

/// A medication as `state/meds` kept it: its name, its minutes of the day
/// (the owner's time), the member told ("": no one), and when its times
/// were set (a minute already past then started the next day).
pub const Med = struct {
    name: []const u8,
    times: []const u16,
    tell: []const u8 = "",
    from: i64 = 0,
};

/// One of its reminders: medication `med` at minute `at` of the owner's
/// day `day`, when it went (0: not yet), whether taken.
pub const Slot = struct {
    med: []const u8,
    day: i64,
    at: u16,
    reminded: i64 = 0,
    taken: bool = false,
};

pub const Old = struct { meds: []Med = &.{}, slots: []Slot = &.{} };

/// `state/meds` of before: a JSON line each, the medications, then the
/// reminders of today and yesterday. A line that doesn't read is left out.
pub fn readOld(a: Allocator, text: []const u8) !Old {
    var meds: std.ArrayList(Med) = .empty;
    var slots: std.ArrayList(Slot) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
        if (v != .object) continue;
        const o = v.object;
        if (str(o, "med")) |name| {
            var times: std.ArrayList(u16) = .empty;
            if (o.get("times")) |tv| if (tv == .array) for (tv.array.items) |x| {
                if (x != .string) continue;
                const m = config.parseClock(x.string) catch continue;
                if (std.mem.indexOfScalar(u16, times.items, m) == null and times.items.len < max_times) try times.append(a, m);
            };
            if (times.items.len == 0 or name.len == 0) continue;
            std.mem.sort(u16, times.items, {}, std.sort.asc(u16));
            try meds.append(a, .{ .name = name, .times = times.items, .tell = str(o, "tell") orelse "", .from = int(o, "from") orelse 0 });
        } else if (str(o, "slot")) |name| {
            const at = config.parseClock(str(o, "at") orelse continue) catch continue;
            try slots.append(a, .{
                .med = name,
                .day = int(o, "day") orelse continue,
                .at = at,
                .reminded = int(o, "reminded") orelse 0,
                .taken = boolean(o, "taken"),
            });
        }
    }
    return .{ .meds = meds.items, .slots = slots.items };
}

/// An old medication's name as a name can be now: what a name may no
/// longer hold left out, at most 40 bytes; "a medicine" when nothing is left.
pub fn plainName(a: Allocator, name: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == '"' or ch == '\\' or std.mem.indexOfScalar(u8, not_in_names, ch) != null) continue;
        try o.append(a, ch);
    }
    const s = std.mem.trim(u8, util.cut(std.mem.trim(u8, o.items, " \t/"), max_name), " \t");
    return if (s.len == 0) "a medicine" else s;
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn int(o: std.json.ObjectMap, k: []const u8) ?i64 {
    const v = o.get(k) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn boolean(o: std.json.ObjectMap, k: []const u8) bool {
    const v = o.get(k) orelse return false;
    return v == .bool and v.bool;
}

// ---- bedtime ----

/// When the night ends: as quiet hours end, else 06:00.
pub fn nightEnd(quiet: ?config.Quiet) u16 {
    return if (quiet) |q| q.end else 6 * 60;
}

/// Whether minute `m` of the owner's day is in the night: from `bedtime`
/// to `end`.
pub fn inNight(bedtime: u16, end: u16, m: u16) bool {
    if (bedtime == end) return false;
    return (config.Quiet{ .start = bedtime, .end = end }).inside(m);
}

/// The night `now_s` is in, as a number: its evening's day (a night that
/// ends at `end`).
pub fn nightOf(now_s: i64, zone: zones.Zone, end: u16) i64 {
    return @divFloor(zone.local(now_s) - @as(i64, end) * 60, 86400);
}

/// "It's past half eleven.", "It's past eleven.", "It's past midnight.",
/// "It's past 23:40.".
pub fn pastText(a: Allocator, bedtime: u16) ![]const u8 {
    const names = [_][]const u8{ "twelve", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven" };
    const h = bedtime / 60;
    const m = bedtime % 60;
    if (bedtime == 0) return "It's past midnight.";
    if (bedtime == 12 * 60) return "It's past noon.";
    return switch (m) {
        0 => std.fmt.allocPrint(a, "It's past {s}.", .{names[h % 12]}),
        15 => std.fmt.allocPrint(a, "It's past quarter past {s}.", .{names[h % 12]}),
        30 => std.fmt.allocPrint(a, "It's past half {s}.", .{names[h % 12]}),
        45 => std.fmt.allocPrint(a, "It's past quarter to {s}.", .{names[(h + 1) % 12]}),
        else => blk: {
            var b: [5]u8 = undefined;
            break :blk std.fmt.allocPrint(a, "It's past {s}.", .{clock(&b, bedtime)});
        },
    };
}

/// `state/bedtime`: the night its line was said.
pub fn readNight(text: []const u8) ?i64 {
    return std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

// ---- tests ----

const t = std.testing;

test "med_add_reads_names_and_times" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parseCommand(a, "/med", "add Vitamin D at 8:00, 20:00 and 08:00");
    try t.expectEqualStrings("Vitamin D", c.add.name);
    try t.expectEqualSlices(u16, &.{ 8 * 60, 20 * 60 }, c.add.times);
    // a name with "at" in it: the last " at " counts
    try t.expectEqualStrings("Take at night drops", (try parseCommand(a, "/med", "add Take at night drops AT 22:30")).add.name);
    try t.expect((try parseCommand(a, "/meds", "")) == .list);
    try t.expect((try parseCommand(a, "/med", "")) == .list);
    try t.expectEqualStrings("Vitamin D", (try parseCommand(a, "/med", "rm Vitamin D")).rm);
    const tell = try parseCommand(a, "/med", "tell Vitamin D Anna");
    try t.expectEqualStrings("Vitamin D", tell.tell.name);
    try t.expectEqualStrings("anna", tell.tell.member);
    try t.expectEqualStrings("", (try parseCommand(a, "/med", "tell Vitamin D off")).tell.member);
    for ([_][]const u8{ "add Vitamin D", "add Vitamin D at", "add Vitamin D at 25:00", "add at 08:00", "add Vitamin D at 1:00 2:00 3:00 4:00 5:00 6:00 7:00 8:00 9:00", "add \"x at 08:00", "dose 2", "tell x" }) |w| {
        try t.expect((try parseCommand(a, "/med", w)) == .usage);
    }
    // the log keeps the first word alone
    try t.expectEqualStrings("add (withheld)", loggedArgs("add Metformin at 08:00"));
    try t.expectEqualStrings("tell (withheld)", loggedArgs(" tell Metformin anna"));
    try t.expectEqualStrings("(withheld)", loggedArgs("Metformin"));
    try t.expectEqualStrings("", loggedArgs(""));
}

test "a_name_that_could_become_a_value_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // never a value, a placeholder, a section or a comment in its files
    for ([_][]const u8{ "add Iron {input} at 08:00", "add Iron } at 08:00", "add <name> at 08:00", "add Iron [x] at 08:00", "add Iron # 2 at 08:00", "add Iron; tell bob at 08:00" }) |w| {
        const got = try parseCommand(a, "/med", w);
        try t.expectEqualStrings("A name without { } < > [ ] # or ;, please.", got.usage);
    }
    try t.expect(nameProblem("B12 (morning), half & more: 2x") == null);
    // an old name with such characters moves without them
    try t.expectEqualStrings("Vitamin D", try plainName(a, "Vitamin [D]"));
    try t.expectEqualStrings("B12 morning", try plainName(a, "B12; morning"));
    try t.expectEqualStrings("a medicine", try plainName(a, "{}<>"));
    const long: [60]u8 = @splat('x');
    try t.expectEqual(max_name, (try plainName(a, &long)).len);
}

test "the_medicine_files_read_as_harness_reads_them" {
    const workflows = @import("workflows.zig");
    const triggers = @import("triggers.zig");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try files(a, 3, "Metformin", &.{ 8 * 60, 20 * 60 }, "anna", "2026-12-06");
    try t.expectEqualStrings(
        \\# added by /med 2026-12-06: Metformin at 08:00 and 20:00; tell anna
        \\workflow med-3
        \\about A medication reminder at 08:00 and 20:00, with Taken.
        \\start owner, schedule:med-3-0800, schedule:med-3-2000
        \\tag no
        \\limits steps 3, days 1, at-once 8
        \\
        \\step take
        \\remind Time for Metformin ({input}).
        \\button Taken
        \\private yes
        \\ring yes
        \\again 30m
        \\tell 1h anna: The owner hasn't marked a medicine as taken.
        \\timeout 12h
        \\
    , f.workflow);
    try t.expectEqualStrings(
        \\; added by /med 2026-12-06: med-3 at 08:00
        \\[med-3-0800]
        \\at = 08:00
        \\late = 3h
        \\start = workflow med-3 08:00
        \\
        \\; added by /med 2026-12-06: med-3 at 20:00
        \\[med-3-2000]
        \\at = 20:00
        \\late = 3h
        \\start = workflow med-3 20:00
        \\
    , f.triggers);
    // as harness reads them: the schedules start it, the step reminds
    var td: triggers.Diag = .{};
    const list = try triggers.parse(a, f.triggers, .triggers, &td);
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("med-3-0800", list[0].name);
    try t.expectEqual(3 * 3600, list[0].late_s.?);
    try t.expectEqualStrings("med-3", list[0].action.start);
    try t.expectEqualStrings("20:00", list[1].start_input);
    var wd: workflows.Diag = .{};
    const w = try workflows.parse(a, "med-3", f.workflow, &wd);
    _ = try workflows.check(a, w, .{ .triggers = list }, &wd);
    try t.expect(w.allows("owner", false) and w.allows("schedule:med-3-2000", false) and !w.allows("agent", true));
    try t.expect(!w.tag);
    try t.expectEqual(8, w.limits.at_once);
    const s = w.steps[0];
    try t.expectEqualStrings("Time for Metformin ({input}).", s.action.remind);
    try t.expectEqualStrings("Taken", s.button);
    try t.expect(s.private and s.ring);
    try t.expectEqual(30 * 60, s.again_s);
    try t.expectEqual(1, s.again_n);
    try t.expectEqual(1, s.tell.len);
    try t.expectEqualStrings("anna", s.tell[0].member);
    try t.expectEqual(3600, s.tell[0].after_s);
    try t.expectEqual(12 * 3600, s.timeout());
    // the mark reads back; a hand's change is seen
    const m = markOf(a, f.workflow).?;
    try t.expectEqualStrings("Metformin", m.name);
    try t.expectEqualSlices(u16, &.{ 8 * 60, 20 * 60 }, m.times);
    try t.expectEqualStrings("anna", m.tell);
    try t.expect(asWritten(a, 3, m, f.workflow));
    try t.expect(asWritten(a, 3, m, try std.mem.replaceOwned(u8, a, f.workflow, "\n", "\r\n")));
    try t.expect(!asWritten(a, 3, m, try std.mem.replaceOwned(u8, a, f.workflow, "again 30m", "again 45m")));
    try t.expect(!asWritten(a, 4, m, f.workflow));
    try t.expectEqualStrings("Metformin: 08:00, 20:00. Anna hears if one isn't taken in an hour.", try listLine(a, m));
    // nobody told: no tell line, and the mark says so
    const alone = try files(a, 1, "Take at night drops", &.{22 * 60 + 30}, "", "2026-12-06");
    try t.expect(std.mem.indexOf(u8, alone.workflow, "\ntell ") == null);
    try t.expect(std.mem.startsWith(u8, alone.workflow, "# added by /med 2026-12-06: Take at night drops at 22:30; tell nobody\n"));
    const am = markOf(a, alone.workflow).?;
    try t.expectEqualStrings("Take at night drops", am.name);
    try t.expectEqualStrings("", am.tell);
    try t.expectEqualStrings("Take at night drops: 22:30.", try listLine(a, am));
    try t.expect(markOf(a, "workflow med-1\nstep a\nsay hi\n") == null);
    try t.expectEqual(@as(?u32, 12), numberOf("med-12.wf"));
    for ([_][]const u8{ "med-.wf", "med-01.wf", "med-1a.wf", "medicine.wf", "med-1.wf.tmp" }) |x| try t.expect(numberOf(x) == null);
}

test "medication_sections_are_replaced_and_the_others_kept" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = (try files(a, 1, "Metformin", &.{ 8 * 60, 20 * 60 }, "", "2026-12-01")).triggers;
    const other = (try files(a, 12, "Iron", &.{9 * 60}, "", "2026-12-01")).triggers;
    const text = try std.fmt.allocPrint(a, "[news]\nfeed = https://example.com/f\nsay = {{title}}\n\n{s}\n{s}", .{ old, other });
    const new = (try files(a, 1, "Metformin", &.{7 * 60}, "", "2026-12-06")).triggers;
    const got = try withSections(a, text, 1, new);
    try t.expect(std.mem.indexOf(u8, got, "[med-1-0800]") == null and std.mem.indexOf(u8, got, "[med-1-2000]") == null);
    try t.expect(std.mem.indexOf(u8, got, "; added by /med 2026-12-01: med-1 at") == null);
    for ([_][]const u8{ "[news]", "[med-12-0900]", "; added by /med 2026-12-01: med-12 at 09:00", "[med-1-0700]" }) |x| try t.expect(std.mem.indexOf(u8, got, x) != null);
    // none: the sections go
    const gone = try withSections(a, text, 1, "");
    try t.expect(std.mem.indexOf(u8, gone, "[med-1-") == null and std.mem.indexOf(u8, gone, "[med-12-0900]") != null);
    try t.expect(isSectionOf("med-1-0800", 1) and !isSectionOf("med-12-0800", 1) and !isSectionOf("med-1-080", 1) and !isSectionOf("med-1-08:0", 1));
}

test "old_meds_read_for_the_move_with_windows_line_ends" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"med":"Metformin","times":["20:00","08:00"],"tell":"anna","from":0}
        \\{"med":"B","times":[]}
        \\not json
        \\{"slot":"Metformin","day":20415,"at":"08:00","token":"0123456789abcdef","reminded":1763884800,"again":true,"told":"","taken":true,"chat":42,"thread":0,"msg":101,"msg2":102}
        \\
    ;
    for ([_][]const u8{ text, try std.mem.replaceOwned(u8, a, text, "\n", "\r\n") }) |x| {
        const old = try readOld(a, x);
        try t.expectEqual(1, old.meds.len);
        try t.expectEqualStrings("Metformin", old.meds[0].name);
        try t.expectEqualSlices(u16, &.{ 8 * 60, 20 * 60 }, old.meds[0].times);
        try t.expectEqualStrings("anna", old.meds[0].tell);
        try t.expectEqual(1, old.slots.len);
        try t.expectEqual(20415, old.slots[0].day);
        try t.expectEqual(8 * 60, old.slots[0].at);
        try t.expectEqual(1763884800, old.slots[0].reminded);
        try t.expect(old.slots[0].taken);
    }
}

test "bedtime_words_and_the_night" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("It's past half eleven.", try pastText(a, 23 * 60 + 30));
    try t.expectEqualStrings("It's past eleven.", try pastText(a, 23 * 60));
    try t.expectEqualStrings("It's past quarter past ten.", try pastText(a, 22 * 60 + 15));
    try t.expectEqualStrings("It's past quarter to twelve.", try pastText(a, 23 * 60 + 45));
    try t.expectEqualStrings("It's past midnight.", try pastText(a, 0));
    try t.expectEqualStrings("It's past half twelve.", try pastText(a, 30));
    try t.expectEqualStrings("It's past 23:40.", try pastText(a, 23 * 60 + 40));
    // from bedtime to quiet hours' end (else 06:00)
    try t.expectEqual(@as(u16, 7 * 60), nightEnd(.{ .start = 22 * 60, .end = 7 * 60 }));
    try t.expectEqual(@as(u16, 6 * 60), nightEnd(null));
    const bt: u16 = 23 * 60 + 30;
    try t.expect(!inNight(bt, 7 * 60, 23 * 60 + 29));
    try t.expect(inNight(bt, 7 * 60, 23 * 60 + 30));
    try t.expect(inNight(bt, 7 * 60, 3 * 60));
    try t.expect(!inNight(bt, 7 * 60, 7 * 60));
    try t.expect(inNight(60, 6 * 60, 2 * 60) and !inNight(60, 6 * 60, 23 * 60));
    // 23:45 and 02:00 the next day are one night; the next evening another
    const day: i64 = 20415;
    const n = nightOf(day * 86400 + 23 * 3600 + 45 * 60, .{ .fixed = 0 }, 7 * 60);
    try t.expectEqual(n, nightOf((day + 1) * 86400 + 2 * 3600, .{ .fixed = 0 }, 7 * 60));
    try t.expectEqual(n + 1, nightOf((day + 1) * 86400 + 23 * 3600 + 45 * 60, .{ .fixed = 0 }, 7 * 60));
    try t.expectEqual(@as(?i64, 20415), readNight("20415\r\n"));
}

test "a_doses_time_goes_by_that_moments_offset" {
    const iso = util.parseIso;
    const spring = util.daysFromCivil(2026, 3, 29);
    const autumn = util.daysFromCivil(2026, 10, 25);
    try t.expectEqual(iso("2026-03-28T07:00:00Z").?, slotTime(spring - 1, 8 * 60, zones.warsaw));
    try t.expectEqual(iso("2026-03-29T06:00:00Z").?, slotTime(spring, 8 * 60, zones.warsaw));
    try t.expectEqual(iso("2026-10-25T07:00:00Z").?, slotTime(autumn, 8 * 60, zones.warsaw));
    // the evening's dose asked for after midnight, once the clocks changed
    try t.expectEqual(iso("2026-10-24T21:30:00Z").?, slotTime(autumn - 1, 23 * 60 + 30, zones.warsaw));
    try t.expectEqual(spring - 1, nightOf(iso("2026-03-29T04:30:00Z").?, zones.warsaw, 7 * 60));
    try t.expectEqual(spring, nightOf(iso("2026-03-29T05:30:00Z").?, zones.warsaw, 7 * 60));
}
