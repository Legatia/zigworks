//! Putting things in order: a review of what is open on record, on the
//! owner's word (`/order`) or, where they set it, every so many days
//! (`[chat] order_days`).
//!
//! Harness adds nothing to the record here: it gives the agent the
//! review's rules and what it counts (the agent's promises, goals and
//! the conversation's matters are in its prompt already), and keeps when
//! the last review was (`state/order`: Unix seconds). Pure.
const std = @import("std");

/// What the owner's turn says when they asked for it, and when it is the
/// regular one.
pub const ask = "Put things in order.";
pub const regular_ask = "Put things in order (the regular review).";

/// The regular review starts between these hours of the owner's day.
pub const from_hour = 9;
pub const to_hour = 20;

/// What harness counts for a review.
pub const Facts = struct {
    /// The regular review, every `days` days; false: the owner asked.
    regular: bool = false,
    days: u32 = 0,
    promises_open: usize = 0,
    promises_past: usize = 0,
    /// Things waiting for the owner's answer, and the oldest's age.
    inbox_open: usize = 0,
    inbox_oldest_days: i64 = 0,
    /// Objections the owner has not decided (where talking back is on).
    objections_open: usize = 0,
    /// Proposals for the memory the owner has not decided (memreview.zig).
    memory_proposals: usize = 0,
};

const rules =
    \\Go over what is open on record: your open promises, the owner's goals and the matters of this conversation, as they are listed for you, and what harness counts below. Then answer with one short report, at most twelve lines, in up to three parts; leave out a part that is empty:
    \\1. Done now: what you closed or put right yourself in this turn. Only what is small, can be undone and is within what you may do anyway: keep, move or drop a promise of yours (with its reason), note where a goal stands, file a turn where it belongs.
    \\2. For you to decide: a line each, with what you would do and the fact on record it rests on.
    \\3. Left as it is: what is open and in order, in a line.
    \\Name the parts in those words, as plain lines without bold, and speak to the owner as "you", as in any reply.
    \\Go by what is on record and what was done, never by a guess at what the owner thinks. Start no new work and make no new promise in this turn. If nothing is open, say so in one line.
    \\
;

/// What the agent is given with a review's turn.
pub fn note(a: std.mem.Allocator, f: Facts) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Putting things in order. ");
    if (f.regular)
        try out.print(a, "This is the regular review the owner set, every {d} day{s}; they did not just ask for it.\n", .{ f.days, if (f.days == 1) "" else "s" })
    else
        try out.appendSlice(a, "The owner asked for it.\n");
    try out.appendSlice(a, rules);
    try out.appendSlice(a, "Harness counts:");
    if (f.promises_open == 0)
        try out.appendSlice(a, " no open promises of yours;")
    else
        try out.print(a, " {d} open promise{s} of yours, {d} past {s} time;", .{ f.promises_open, if (f.promises_open == 1) "" else "s", f.promises_past, if (f.promises_past == 1) "its" else "their" });
    if (f.inbox_open == 0)
        try out.appendSlice(a, " nothing waits for the owner's answer")
    else
        try out.print(a, " {d} thing{s} for the owner's answer (/inbox), the oldest for {d} day{s}", .{ f.inbox_open, if (f.inbox_open == 1) " waits" else "s wait", f.inbox_oldest_days, if (f.inbox_oldest_days == 1) "" else "s" });
    if (f.objections_open > 0) try out.print(a, "; {d} objection{s} of yours the owner has not decided (/objections)", .{ f.objections_open, if (f.objections_open == 1) "" else "s" });
    if (f.memory_proposals > 0) try out.print(a, "; {d} proposal{s} for the owner's memory wait{s} (/memory proposals)", .{ f.memory_proposals, if (f.memory_proposals == 1) "" else "s", if (f.memory_proposals == 1) "s" else "" });
    try out.appendSlice(a, ".");
    return out.items;
}

/// `state/order` as read: when the last review was.
pub fn readLast(body: []const u8) ?i64 {
    return std.fmt.parseInt(i64, std.mem.trim(u8, body, " \t\r\n"), 10) catch null;
}

pub const Due = enum {
    /// Not on, not yet, or not an hour for it.
    no,
    /// On, and no review on record: the days count from now.
    start,
    yes,
};

/// Whether the regular review is due: `every_days` (0: off) after the
/// last one, in the day's hours for it.
pub fn due(last_s: ?i64, every_days: u32, now_s: i64, utc_offset: i32) Due {
    if (every_days == 0) return .no;
    const last = last_s orelse return .start;
    if (now_s - last < @as(i64, every_days) * 86400) return .no;
    const hour = @divFloor(@mod(now_s + @as(i64, utc_offset) * 60, 86400), 3600);
    return if (hour >= from_hour and hour < to_hour) .yes else .no;
}

// ---- tests ----

const t = std.testing;

test "a_reviews_note_says_who_asked_the_rules_and_what_harness_counts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const asked = try note(a, .{});
    try t.expect(std.mem.startsWith(u8, asked, "Putting things in order. The owner asked for it.\nGo over what is open on record:"));
    try t.expect(std.mem.indexOf(u8, asked, "never by a guess at what the owner thinks. Start no new work and make no new promise in this turn.") != null);
    try t.expect(std.mem.endsWith(u8, asked, "\nHarness counts: no open promises of yours; nothing waits for the owner's answer."));
    const regular = try note(a, .{ .regular = true, .days = 7, .promises_open = 3, .promises_past = 1, .inbox_open = 2, .inbox_oldest_days = 4, .objections_open = 1 });
    try t.expect(std.mem.startsWith(u8, regular, "Putting things in order. This is the regular review the owner set, every 7 days; they did not just ask for it.\n"));
    try t.expect(std.mem.endsWith(u8, regular, "\nHarness counts: 3 open promises of yours, 1 past its time; 2 things wait for the owner's answer (/inbox), the oldest for 4 days; 1 objection of yours the owner has not decided (/objections)."));
    try t.expect(std.mem.endsWith(u8, try note(a, .{ .promises_open = 1, .promises_past = 2, .inbox_open = 1, .inbox_oldest_days = 1 }), "1 open promise of yours, 2 past their time; 1 thing waits for the owner's answer (/inbox), the oldest for 1 day."));
}

test "the_regular_review_is_due_days_after_the_last_and_only_in_the_days_hours" {
    const day: i64 = 86400;
    // a noon, UTC
    const noon: i64 = 20798 * day + 12 * 3600;
    try t.expectEqual(Due.no, due(null, 0, noon, 0));
    try t.expectEqual(Due.no, due(noon - 30 * day, 0, noon, 0));
    // switched on with nothing on record: the days count from now
    try t.expectEqual(Due.start, due(null, 7, noon, 0));
    try t.expectEqual(Due.no, due(noon - 7 * day + 1, 7, noon, 0));
    try t.expectEqual(Due.yes, due(noon - 7 * day, 7, noon, 0));
    // not at night: 12:00 UTC is 22:00 at UTC+10 and 03:00 at UTC-9
    try t.expectEqual(Due.no, due(noon - 8 * day, 7, noon, 600));
    try t.expectEqual(Due.no, due(noon - 8 * day, 7, noon, -540));
    try t.expectEqual(Due.yes, due(noon - 8 * day, 7, noon, -180));
    try t.expectEqual(20798 * day, readLast(" 1796947200\n").?);
    try t.expect(readLast("") == null and readLast("x") == null);
}
