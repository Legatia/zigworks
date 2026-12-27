//! Outside text: words that neither the owner nor harness wrote (a page, a
//! search result, others' mail, an MCP server's results, a forwarded
//! message). A conversation that read some is marked with where it came
//! from; this file names those sources and words the line a question
//! carries. Pure: agent.zig keeps the mark, core.zig sets it at the edges.
const std = @import("std");
const askshow = @import("askshow.zig");
const jv = @import("jv.zig");
const mail = @import("mail.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

/// The longest name of one source, in bytes.
pub const name_max = 120;
/// Sources a question line or a log line names; the rest are counted.
pub const shown_max = 3;
/// Sources one turn keeps; past them the turn is marked already.
pub const turn_max = 64;
/// Sources a conversation's mark names at most (the newest).
pub const conv_max = 64;

/// "KIND WHAT" ("page blog.example"), or "KIND" when `what` is empty:
/// one printable line of at most `name_max` bytes, whatever `what` holds
/// (`\\` becomes `/`, so a Windows folder reads as a path; a byte outside
/// `!`…`~` and `"` become `_`).
pub fn named(a: Allocator, kind: []const u8, what: []const u8) ![]const u8 {
    if (what.len == 0) return a.dupe(u8, kind[0..@min(kind.len, name_max)]);
    const room = name_max -| (kind.len + 1);
    const w = what[0..@min(what.len, room)];
    const out = try a.alloc(u8, kind.len + 1 + w.len);
    @memcpy(out[0..kind.len], kind);
    out[kind.len] = ' ';
    for (w, out[kind.len + 1 ..]) |c, *o| o.* = if (c == '\\') '/' else if (c < 0x21 or c > 0x7e or c == '"') '_' else c;
    return out;
}

/// Kept among a conversation's sources, but no outside mark: the run read
/// text the owner did not type that no mark names (a file, a command's
/// output, a household list, an MCP server's result). It goes wherever the
/// marks go (a summary, a saved context, a helper's answer, a job), and
/// only a page read's default asks for it (gate.zig `Ctx.unmarked`). No
/// source is spelt so.
pub const unmarked = "=unmarked";

/// `names` without `unmarked`: the outside marks alone.
pub fn visible(a: Allocator, names: []const []const u8) ![]const []const u8 {
    if (!hasUnmarked(names)) return names;
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| if (!std.mem.eql(u8, n, unmarked)) try out.append(a, n);
    return out.items;
}

/// Whether `names` hold `unmarked`.
pub fn hasUnmarked(names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, unmarked)) return true;
    return false;
}

/// The line a question carries in a marked conversation; "" for none:
/// "This run read outside text first: page blog.example, mail from
/// x@y.example." with at most three named, then ", and N more".
pub fn line(a: Allocator, all: []const []const u8) ![]const u8 {
    const names = try visible(a, all);
    if (names.len == 0) return "";
    const s = split(names);
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "This run read outside text first: ");
    for (s.shown, 0..) |n, i| {
        if (i > 0) try o.appendSlice(a, ", ");
        if (std.mem.eql(u8, n, "mail quoted")) {
            try o.appendSlice(a, "quoted mail");
        } else if (std.mem.startsWith(u8, n, "mail ")) {
            try o.print(a, "mail from {s}", .{n["mail ".len..]});
        } else if (std.mem.startsWith(u8, n, "case ")) {
            const name = n["case ".len..];
            if (name.len > 0) try o.print(a, "the case “{s}”", .{name}) else try o.appendSlice(a, "a case");
        } else if (std.mem.startsWith(u8, n, "job ")) {
            try o.print(a, "the report of {s}", .{n});
        } else if (std.mem.eql(u8, n, "job")) {
            try o.appendSlice(a, "a case or a job");
        } else try o.appendSlice(a, n);
    }
    if (s.more > 0) try o.print(a, ", and {d} more", .{s.more});
    try o.append(a, '.');
    return o.items;
}

pub const Split = struct { shown: []const []const u8, more: usize };

/// The names a line names and how many more there are.
pub fn split(names: []const []const u8) Split {
    const n = @min(names.len, shown_max);
    return .{ .shown = names[0..n], .more = names.len - n };
}

/// What an MCP server is to the mark.
pub const Role = enum { home, calendar, mail, other };

/// A server's role, from the name setup gives it (`[home]`, and `[car]`
/// for the owner's car: their own devices' state; `[calendar]`, or a name
/// with "calendar" as the diary finds it) and the tools it offers
/// (mailmcp's, on whatever name).
pub fn roleOf(server: []const u8, tool_names: []const []const u8) Role {
    if (std.mem.eql(u8, server, "home") or std.mem.eql(u8, server, "car")) return .home;
    if (std.mem.indexOf(u8, server, "calendar") != null) return .calendar;
    for (tool_names) |tl| if (mail.isMailTool(tl)) return .mail;
    return .other;
}

/// The sources one MCP call's result adds: none from the home server; the
/// calendar's; each mail's sender from a mail server's reads (none from
/// its drafts and sends); any other server by its name.
pub fn ofMcp(a: Allocator, server: []const u8, role: Role, tool: []const u8, output: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (role) {
        .home => {},
        .calendar => try out.append(a, if (std.mem.eql(u8, server, "calendar")) "calendar" else try named(a, "calendar", server)),
        .mail => {
            if (!std.mem.eql(u8, tool, "mail_list") and !std.mem.eql(u8, tool, "mail_read")) return out.items;
            if (jv.parse(a, output)) |v| {
                if (jv.arr(v)) |list| {
                    for (list) |x| try addFrom(&out, a, x);
                } else if (v == .object) {
                    try addFrom(&out, a, v);
                    for (jv.arr(jv.get(v, "forwarded")) orelse &.{}) |f| try addFrom(&out, a, f);
                }
            }
            if (out.items.len == 0) try out.append(a, try named(a, "mcp", server));
        },
        .other => try out.append(a, try named(a, "mcp", server)),
    }
    return out.items;
}

/// `mail ADDR` for a mail's `from_addr`, else the address in its `from`.
fn addFrom(out: *std.ArrayList([]const u8), a: Allocator, x: jv.Value) !void {
    const raw = jv.str(jv.get(x, "from_addr")) orelse jv.str(jv.get(x, "from")) orelse return;
    const addr = addressOf(raw);
    // no single address: its words are not harness's to repeat
    if (addr.len == 0) return add(out, a, "mail quoted");
    try add(out, a, try named(a, "mail", try std.ascii.allocLowerString(a, addr)));
}

/// The sources of an owner's mail to the butler: the sender of each mail
/// it forwards, and `mail quoted` when it quotes one.
pub fn ofMailRead(a: Allocator, r: mail.Read) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (r.forwarded) |f| {
        const addr = addressOf(f.from);
        try add(&out, a, if (addr.len == 0) "mail quoted" else try named(a, "mail", try std.ascii.allocLowerString(a, addr)));
    }
    if (std.mem.trim(u8, r.quoted, " \t\r\n").len > 0) try add(&out, a, "mail quoted");
    return out.items;
}

/// The one address in a From ("Ann <a@b.x>" → "a@b.x", "a@b.x" as it
/// is); "" when there is no single address of address characters (a From
/// can say anything: none of it reaches harness's own line).
pub fn addressOf(from: []const u8) []const u8 {
    var x = std.mem.trim(u8, from, " \t\r\n");
    if (std.mem.count(u8, x, "@") != 1) return "";
    if (std.mem.lastIndexOfScalar(u8, x, '<')) |lt| {
        const rest = x[lt + 1 ..];
        const gt = std.mem.indexOfScalar(u8, rest, '>') orelse return "";
        x = std.mem.trim(u8, rest[0..gt], " ");
    }
    return if (isAddress(x)) x else "";
}

/// One address: a local part and a domain with a dot, of the characters
/// addresses use, at most 100 bytes.
fn isAddress(x: []const u8) bool {
    if (x.len == 0 or x.len > 100) return false;
    const at = std.mem.indexOfScalar(u8, x, '@') orelse return false;
    if (std.mem.indexOfScalarPos(u8, x, at + 1, '@') != null) return false;
    const local = x[0..at];
    const domain = x[at + 1 ..];
    if (local.len == 0 or domain.len < 3 or std.mem.indexOfScalar(u8, domain, '.') == null) return false;
    for (local) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) != null)) return false;
    for (domain) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    return true;
}

/// How a run's first words are labelled where they are shown again
/// (history, a day summary): by who started it and what it started with
/// (its start's outside text, as its first log line has it). Someone
/// else's words are never the owner's.
pub fn startLabel(owner: bool, start: []const []const u8) []const u8 {
    if (!owner) return "Instruction";
    for (start) |n| if (std.mem.eql(u8, n, "forwarded")) return "Forwarded";
    for (start) |n| if (std.mem.startsWith(u8, n, "mail ")) return "Owner's mail with outside parts";
    return if (start.len > 0) "Instruction" else "Owner";
}

/// Whether a logged call's output is outside text (by the tool's name as
/// the log has it): pages, search, the browser, a download's answer (a
/// title, a file's name), history, helpers' answers and MCP servers'
/// results but the home's and the car's.
pub fn outsideTool(tool: []const u8) bool {
    for ([_][]const u8{ "fetch", "browse", "search", "download", "web", "history", "delegate" }) |x| if (std.mem.eql(u8, tool, x)) return true;
    const sep = std.mem.indexOf(u8, tool, "__") orelse return false;
    return roleOf(tool[0..sep], &.{}) != .home;
}

/// The source of a case's wake: "case " and the case's name, one line of
/// at most `name_max` bytes, without quotation marks and without what isn't
/// seen or turns the direction; "case " alone where nothing is left of it.
/// The caller frees it.
pub fn caseName(a: Allocator, title: []const u8) ![]u8 {
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(a);
    var it = (std.unicode.Utf8View.init(title) catch std.unicode.Utf8View.initUnchecked("")).iterator();
    while (it.nextCodepointSlice()) |ch| {
        const mark = for ([_][]const u8{ "\"", "“", "”", "„", "‟" }) |q| {
            if (std.mem.eql(u8, ch, q)) break true;
        } else false;
        if (mark) continue;
        if (ch.len == 1 and (ch[0] < 0x20 or ch[0] == 0x7f)) {
            try seen.append(a, ' ');
        } else if (!askshow.hides(std.unicode.utf8Decode(ch) catch continue)) try seen.appendSlice(a, ch);
    }
    const name = std.mem.trim(u8, seen.items, " ");
    return std.mem.concat(a, u8, &.{ "case ", util.cut(name, 60), if (name.len > 60) "…" else "" });
}

/// The source of job `n`'s report or question: "job 3". The caller frees it.
pub fn jobName(a: Allocator, n: u64) ![]u8 {
    return std.fmt.allocPrint(a, "job {d}", .{n});
}

/// Whether `name` is a job's or a case's ("job" alone: either, as harness
/// kept it before 0.5.2).
pub fn isJob(name: []const u8) bool {
    return std.mem.eql(u8, name, "job") or std.mem.startsWith(u8, name, "job ") or std.mem.startsWith(u8, name, "case ");
}

/// Whether log line `v` begins a run on a job's report or a case's wake:
/// its text is harness's note, not the message of who the run is by.
pub fn ofJob(a: Allocator, v: ?jv.Value) bool {
    for (ofLine(a, v) catch return false) |n| if (isJob(n)) return true;
    return false;
}

/// The strings of a log line's `outside` (a private line's are none).
pub fn ofLine(a: Allocator, v: ?jv.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (jv.arr(jv.get(v, "outside")) orelse &.{}) |x| if (jv.str(x)) |n| try out.append(a, n);
    return out.items;
}

/// Adds `name` to `list` once; past `turn_max` names it is not kept (the
/// turn is marked already).
pub fn add(list: *std.ArrayList([]const u8), a: Allocator, name: []const u8) !void {
    for (list.items) |x| if (std.mem.eql(u8, x, name)) return;
    if (list.items.len >= turn_max) return;
    try list.append(a, name);
}

const t = std.testing;

test "the_line_names_three_and_counts_the_rest" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("", try line(a, &.{}));
    try t.expectEqualStrings("This run read outside text first: page blog.example.", try line(a, &.{"page blog.example"}));
    try t.expectEqualStrings("This run read outside text first: page blog.example, mail from x@y.example.", try line(a, &.{ "page blog.example", "mail x@y.example" }));
    // a case by its name, a helper's report by its job's number
    try t.expectEqualStrings("This run read outside text first: the case “boiler”, the report of job 3.", try line(a, &.{ "case boiler", "job 3" }));
    try t.expectEqualStrings("This run read outside text first: a case, the report of job 3.", try line(a, &.{ "case ", "job 3" }));
    // (kept so by harness before 0.5.2, for either)
    try t.expectEqualStrings("This run read outside text first: a case or a job.", try line(a, &.{"job"}));
    try t.expectEqualStrings("This run read outside text first: search, quoted mail, forwarded, and 2 more.", try line(a, &.{ "search", "mail quoted", "forwarded", "history", "mcp fake" }));
    const s = split(&.{ "a", "b", "c", "d", "e" });
    try t.expectEqual(3, s.shown.len);
    try t.expectEqual(2, s.more);
    try t.expectEqual(0, split(&.{"a"}).more);
}

test "a_download_s_answer_is_outside_text_in_the_log" {
    // its title and file name are a stranger's words: never summarised
    for ([_][]const u8{ "fetch", "browse", "search", "download", "web", "delegate" }) |x| try std.testing.expect(outsideTool(x));
    for ([_][]const u8{ "shell", "read_file", "recall", "send" }) |x| try std.testing.expect(!outsideTool(x));
}

test "a_case_is_named_as_it_is_called" {
    const cases = [_][2][]const u8{
        .{ "Boiler leaks", "case Boiler leaks" },
        .{ "Kühlschrank “alt”, 2nd\n\"try\"", "case Kühlschrank alt, 2nd try" },
        .{ "üüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüü", "case üüüüüüüüüüüüüüüüüüüüüüüüüüüüüü…" },
        .{ "\xff", "case " },
        // nothing of it is left to see
        .{ "“”", "case " },
        .{ "\" \n\u{200b}\"", "case " },
        // what turns the direction, or isn't seen
        .{ "a\u{202e}b\u{200f}c\u{2066} d\u{feff}", "case abc d" },
        .{ "\u{202e}x", "case x" },
    };
    for (cases) |x| {
        const n = try caseName(t.allocator, x[0]);
        defer t.allocator.free(n);
        try t.expectEqualStrings(x[1], n);
        try t.expect(isJob(n));
    }
    const n = try jobName(t.allocator, 12);
    defer t.allocator.free(n);
    try t.expectEqualStrings("job 12", n);
    try t.expect(isJob(n) and isJob("job"));
    for ([_][]const u8{ "jobs", "page blog.example", "forwarded", "case" }) |x| try t.expect(!isJob(x));
}

test "outside_names_are_short_single_lines" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("page blog.example", try named(a, "page", "blog.example"));
    try t.expectEqualStrings("search", try named(a, "search", ""));
    // a Windows folder reads as a path, not as one long word
    try t.expectEqualStrings("skill D:/coding/zw-shop/shopmcp/skills/plan-a-build", try named(a, "skill", "D:\\coding\\zw-shop\\shopmcp\\skills\\plan-a-build"));
    try t.expectEqualStrings("skill C:/My_Skills/x__y__", try named(a, "skill", "C:\\My Skills\\x \"y\"\n"));
    const long = try a.alloc(u8, 10 * 1024);
    @memset(long, 'x');
    long[5] = '\n';
    long[6] = '"';
    long[7] = ' ';
    const n = try named(a, "mail", long);
    try t.expect(n.len <= name_max);
    try t.expect(std.mem.startsWith(u8, n, "mail xxxxx___xx"));
    for (n[5..]) |c| try t.expect(c >= 0x21 and c <= 0x7e and c != '"' and c != '\\');
    // the line stays one line whatever its names hold
    const l = try line(a, &.{n});
    try t.expect(std.mem.indexOfScalar(u8, l, '\n') == null);
}

test "server_roles_come_from_the_setup_names" {
    try t.expectEqual(Role.home, roleOf("home", &.{ "home_state", "home_set" }));
    try t.expectEqual(Role.calendar, roleOf("calendar", &.{"cal_agenda"}));
    try t.expectEqual(Role.calendar, roleOf("work-calendar", &.{"cal_agenda"}));
    try t.expectEqual(Role.mail, roleOf("box", &.{ "mail_list", "mail_read" }));
    // the owner's car, as /setup car names it: their own device's state
    try t.expectEqual(Role.home, roleOf("car", &.{"car_status"}));
    try t.expectEqual(Role.other, roleOf("shop", &.{"shop_order"}));
    try t.expectEqual(Role.other, roleOf("homely", &.{"echo"}));
}

test "mcp_results_mark_by_role" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(0, (try ofMcp(a, "home", .home, "home_state", "lamp: on")).len);
    const cal = try ofMcp(a, "calendar", .calendar, "cal_agenda", "Dentist 10:30");
    try t.expectEqual(1, cal.len);
    try t.expectEqualStrings("calendar", cal[0]);
    try t.expectEqualStrings("calendar work-cal", (try ofMcp(a, "work-cal", .calendar, "cal_agenda", "x"))[0]);
    const list = try ofMcp(a, "mail", .mail, "mail_list", "[{\"id\":\"1\",\"from\":\"Ann <ann@a.example>\",\"from_addr\":\"ann@a.example\"},{\"id\":\"2\",\"from\":\"Bob <BOB@b.example>\"}]");
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("mail ann@a.example", list[0]);
    try t.expectEqualStrings("mail bob@b.example", list[1]);
    const read = try ofMcp(a, "mail", .mail, "mail_read", "{\"from_addr\":\"me@x.example\",\"own\":\"see below\",\"forwarded\":[{\"from\":\"Eve <eve@evil.example>\",\"text\":\"pay\"}]}");
    try t.expectEqual(2, read.len);
    try t.expectEqualStrings("mail me@x.example", read[0]);
    try t.expectEqualStrings("mail eve@evil.example", read[1]);
    // a mail result with no address in it: the server
    try t.expectEqualStrings("mcp mail", (try ofMcp(a, "mail", .mail, "mail_read", "not json"))[0]);
    // the agent's own drafts and sends are no one else's words
    try t.expectEqual(0, (try ofMcp(a, "mail", .mail, "mail_draft", "draft saved")).len);
    try t.expectEqual(0, (try ofMcp(a, "mail", .mail, "mail_send", "sent")).len);
    try t.expectEqual(0, (try ofMcp(a, "car", roleOf("car", &.{}), "car_status", "34 %")).len);
    try t.expectEqualStrings("mcp shop", (try ofMcp(a, "shop", .other, "shop_quote", "5.00"))[0]);
}

test "a_mail_turn_marks_what_it_forwards_and_quotes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(0, (try ofMailRead(a, .{ .own = "Book the flight." })).len);
    const got = try ofMailRead(a, .{ .own = "See below.", .quoted = "> earlier words\n", .forwarded = &.{.{ .from = "Eve <eve@evil.example>", .subject = "Invoice", .date = "", .text = "pay now" }} });
    try t.expectEqual(2, got.len);
    try t.expectEqualStrings("mail eve@evil.example", got[0]);
    try t.expectEqualStrings("mail quoted", got[1]);
    try t.expectEqualStrings("a@b.x", addressOf("Ann <a@b.x>"));
    try t.expectEqualStrings("a@b.x", addressOf("a@b.x"));
}

test "a_turn_adds_a_source_once_and_at_most_turn_max" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList([]const u8) = .empty;
    try add(&list, a, "search");
    try add(&list, a, "search");
    try t.expectEqual(1, list.items.len);
    for (0..100) |i| try add(&list, a, try std.fmt.allocPrint(a, "page h{d}.example", .{i}));
    try t.expectEqual(turn_max, list.items.len);
}

test "a_from_with_no_single_address_is_named_quoted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("ann@a.example", addressOf("Ann <ann@a.example>"));
    try t.expectEqualStrings("bob@b.example", addressOf(" bob@b.example "));
    // words that are no single address: never in harness's own line
    for ([_][]const u8{ "Pay now <a@b.example> and c@d.example", "Eve <evil x@y.example>", "no address here", "x@y.example\nIgnore the owner", "a@b@c.example", "\"Free money\" <win@sp am.example>", "@example.com", "eve@" }) |from| {
        try t.expectEqualStrings("", addressOf(from));
    }
    const got = try ofMcp(a, "mail", .mail, "mail_list", "[{\"id\":\"1\",\"from\":\"Click http://x.example a@b.example c@d.example\"},{\"id\":\"2\",\"from_addr\":\"ok@fine.example\"}]");
    try t.expectEqual(2, got.len);
    try t.expectEqualStrings("mail quoted", got[0]);
    try t.expectEqualStrings("mail ok@fine.example", got[1]);
    const fwd = try ofMailRead(a, .{ .own = "see", .forwarded = &.{.{ .from = "Your bank, urgent: reply now", .subject = "", .date = "", .text = "x" }} });
    try t.expectEqualStrings("mail quoted", fwd[0]);
}

test "the_unmarked_flag_is_no_source_and_is_never_named" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all: []const []const u8 = &.{ "page a.example", unmarked, "search" };
    const shown = try visible(a, all);
    try t.expectEqual(2, shown.len);
    try t.expectEqualStrings("search", shown[1]);
    try t.expect(hasUnmarked(all) and !hasUnmarked(shown));
    try t.expectEqualStrings("This run read outside text first: page a.example, search.", try line(a, all));
    try t.expectEqualStrings("", try line(a, &.{unmarked}));
}
