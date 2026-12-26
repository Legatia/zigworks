//! A topic's card: the message pinned at its top saying what its subject
//! holds now, built from harness's state (never by the model, and never
//! put in a prompt: it holds outside text, such as calendar titles and a
//! parcel's sender). `/overview` and the summaries' topic lines are built
//! from the same facts.
const std = @import("std");

/// What a card says: its title, what waits on the owner's answer (open
/// questions: what the desk lists under Needs you), their own open tasks,
/// what comes next (with times), and the last three things (oldest first).
pub const Facts = struct {
    title: []const u8,
    pending: []const []const u8 = &.{},
    tasks: []const Task = &.{},
    next: []const []const u8 = &.{},
    lately: []const []const u8 = &.{},
};

/// Something only the owner can do, and the case it is a step of.
pub const Task = struct { case: u32, text: []const u8 };

/// At most this many of each list on a card.
pub const max_each = 5;
/// A line of a card at most (bytes; "…" after a cut).
pub const max_line = 120;

/// "Title\nPending: …\nNext: …\nLately: …" ("none." for an empty part;
/// Pending: the questions, then the tasks).
pub fn text(a: std.mem.Allocator, f: Facts) ![]const u8 {
    const lately = f.lately[f.lately.len -| 3..];
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.appendSlice(a, f.pending);
    for (f.tasks) |x| try pending.append(a, try std.fmt.allocPrint(a, "Case {d}: {s}", .{ x.case, x.text }));
    return std.fmt.allocPrint(a, "{s}\n{s}\n{s}\n{s}", .{ f.title, try part(a, "Pending", pending.items), try part(a, "Next", f.next), try part(a, "Lately", lately) });
}

/// One item on one line: breaks as spaces, its full stop dropped, cut
/// with "…".
pub fn item(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const one = std.mem.trim(u8, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, s, "\r", ""), "\n", " "), " \t");
    const bare = std.mem.trimEnd(u8, one, ". ");
    if (bare.len <= max_line) return bare;
    var n: usize = max_line - 3;
    while (n > 0 and (bare[n] & 0xC0) == 0x80) n -= 1;
    return std.fmt.allocPrint(a, "{s}…", .{bare[0..n]});
}

/// "Label: a; b." ("none." when empty; no full stop after a question).
fn part(a: std.mem.Allocator, label: []const u8, list: []const []const u8) ![]const u8 {
    if (list.len == 0) return std.fmt.allocPrint(a, "{s}: none.", .{label});
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}: ", .{label});
    for (list[0..@min(list.len, max_each)], 0..) |x, i| try out.print(a, "{s}{s}", .{ if (i > 0) "; " else "", try item(a, x) });
    if (!endsAsked(out.items)) try out.append(a, '.');
    return out.items;
}

fn endsAsked(s: []const u8) bool {
    return s.len > 0 and (s[s.len - 1] == '?' or s[s.len - 1] == '!');
}

/// What a topic's line in `/overview` and on the desk says after its
/// title: what waits on the owner's answer, else their task, else what
/// comes next; null: nothing of these. (The caller knows whether there is
/// news, so only it can say `nothing_new`.)
pub fn overviewLine(a: std.mem.Allocator, f: Facts) !?[]const u8 {
    if (f.pending.len > 0 or f.tasks.len > 0) {
        const n = f.pending.len + f.tasks.len;
        const first = if (f.pending.len > 0) try item(a, f.pending[0]) else try item(a, f.tasks[0].text);
        const what = if (f.pending.len > 0) "waiting on you" else try std.fmt.allocPrint(a, "your task in Case {d}", .{f.tasks[0].case});
        const more = if (n > 1) try std.fmt.allocPrint(a, " (and {d} more)", .{n - 1}) else "";
        return try std.fmt.allocPrint(a, "{s}: {s}{s}{s}", .{ what, first, if (more.len == 0 and !endsAsked(first)) "." else "", more });
    }
    if (f.next.len > 0) {
        const first = try item(a, f.next[0]);
        return try std.fmt.allocPrint(a, "next: {s}{s}", .{ first, if (endsAsked(first)) "" else "." });
    }
    return null;
}

/// The line of a topic with nothing next and nothing posted since the
/// owner looked.
pub const nothing_new = "nothing new.";

/// A summary's line for a topic, before its title as a link (core adds
/// " (TITLE)"): the title, then its news.
pub fn summaryLine(a: std.mem.Allocator, title: []const u8, news: []const u8) ![]const u8 {
    const n = try item(a, news);
    return std.fmt.allocPrint(a, "{s}: {s}{s}", .{ title, n, if (endsAsked(n)) "" else "." });
}

/// A topic's news for a summary: what waits on the owner's answer (their
/// tasks counted behind it), else their tasks, else the last thing posted
/// there, else what comes next; null: nothing.
pub fn newsOf(a: std.mem.Allocator, f: Facts) !?[]const u8 {
    if (f.pending.len > 0) {
        if (f.tasks.len > 0) return overviewLine(a, f);
        const first = try item(a, f.pending[0]);
        if (f.pending.len == 1) return try std.fmt.allocPrint(a, "waiting on you: {s}", .{first});
        return try std.fmt.allocPrint(a, "{d} waiting on you, first: {s}", .{ f.pending.len, first });
    }
    if (f.tasks.len > 0) {
        const first = try item(a, f.tasks[0].text);
        if (f.tasks.len == 1) return try std.fmt.allocPrint(a, "your task in Case {d}: {s}", .{ f.tasks[0].case, first });
        return try std.fmt.allocPrint(a, "{d} tasks of yours, first in Case {d}: {s}", .{ f.tasks.len, f.tasks[0].case, first });
    }
    if (f.lately.len > 0) return f.lately[f.lately.len - 1];
    if (f.next.len > 0) return f.next[0];
    return null;
}

const t = std.testing;

test "a_card_has_its_parts_and_none" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("House\nPending: none.\nNext: boiler service due 2 December; smoke alarm test on Sunday.\nLately: front door closed 18:40; heating back to 21° at 17:00; parcel left at 14:10.", try text(a, .{
        .title = "House",
        .next = &.{ "boiler service due 2 December.", "smoke alarm test on Sunday" },
        .lately = &.{ "an older line", "front door closed 18:40", "heating back to 21° at 17:00", "parcel left at 14:10." },
    }));
    try t.expectEqualStrings("Errands\nPending: Order milk from Frisco?\nNext: none.\nLately: none.", try text(a, .{ .title = "Errands", .pending = &.{"Order milk from Frisco?"} }));
    // a long line is cut, a line break is a space
    const long: [200]u8 = @splat('x');
    const got = try text(a, .{ .title = "Mail and diary", .next = &.{ &long, "Dentist\nat 10:30" } });
    try t.expect(std.mem.indexOf(u8, got, "x…; Dentist at 10:30.") != null);
    // the overview: pending first, else next, else nothing new
    try t.expectEqualStrings("waiting on you: Order milk from Frisco? (and 1 more)", (try overviewLine(a, .{ .title = "Errands", .pending = &.{ "Order milk from Frisco?", "Renew the passport" } })).?);
    try t.expectEqualStrings("next: boiler service due 2 December.", (try overviewLine(a, .{ .title = "House", .next = &.{"boiler service due 2 December."} })).?);
    try t.expect(try overviewLine(a, .{ .title = "Travel", .lately = &.{"Gate B12"} }) == null);
}

test "a_card_keeps_a_question_and_a_task_apart" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const milk = "Order milk from Frisco?";
    const post: Task = .{ .case = 3, .text = "Post the router, due 2027-01-12." };
    const sign: Task = .{ .case = 4, .text = "Sign the form" };
    // on the card both stand under Pending, the questions first
    try t.expectEqualStrings("Errands\nPending: Order milk from Frisco?; Case 3: Post the router, due 2027-01-12.\nNext: none.\nLately: none.", try text(a, .{ .title = "Errands", .pending = &.{milk}, .tasks = &.{post} }));
    // the overview, and the desk's line of a conversation
    try t.expectEqualStrings("your task in Case 3: Post the router, due 2027-01-12.", (try overviewLine(a, .{ .title = "Errands", .tasks = &.{post} })).?);
    try t.expectEqualStrings("your task in Case 4: Sign the form (and 1 more)", (try overviewLine(a, .{ .title = "Errands", .tasks = &.{ sign, post } })).?);
    try t.expectEqualStrings("waiting on you: Order milk from Frisco? (and 2 more)", (try overviewLine(a, .{ .title = "Errands", .pending = &.{milk}, .tasks = &.{ post, sign } })).?);
    // the summaries
    try t.expectEqualStrings("waiting on you: Order milk from Frisco?", (try newsOf(a, .{ .title = "Errands", .pending = &.{milk} })).?);
    try t.expectEqualStrings("2 waiting on you, first: Order milk from Frisco?", (try newsOf(a, .{ .title = "Errands", .pending = &.{ milk, "Eggs too?" } })).?);
    try t.expectEqualStrings("waiting on you: Order milk from Frisco? (and 1 more)", (try newsOf(a, .{ .title = "Errands", .pending = &.{milk}, .tasks = &.{post} })).?);
    try t.expectEqualStrings("your task in Case 3: Post the router, due 2027-01-12", (try newsOf(a, .{ .title = "Errands", .tasks = &.{post}, .lately = &.{"DPD came"} })).?);
    try t.expectEqualStrings("2 tasks of yours, first in Case 3: Post the router, due 2027-01-12", (try newsOf(a, .{ .title = "Errands", .tasks = &.{ post, sign } })).?);
}

test "a_summary_line_ends_with_its_topic" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Errands: two deliveries today.", try summaryLine(a, "Errands", "two deliveries today"));
    try t.expectEqualStrings("Travel: waiting on you: Check in now?", try summaryLine(a, "Travel", "waiting on you: Check in now?"));
}
