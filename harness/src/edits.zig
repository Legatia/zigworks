//! The owner's Telegram messages that started turns (or answered a
//! question), kept so that an edit of one can change what came of it: a
//! turn still waiting gets the new text, a running one is stopped and the
//! new text runs instead, one that ended (its reply posted, or dropped by
//! /stop) is a new message when the edit is recent (core.zig).
//! The newest `max` are kept, in memory only; Telegram never says when a
//! message is deleted, so a deletion changes nothing.
const std = @import("std");

pub const max = 64;

pub const State = enum {
    /// Its turn waits in the chat queue.
    queued,
    /// Its turn runs.
    running,
    /// Its turn ended: its reply is being posted or was, it was dropped
    /// from the queue, or it was stopped for an edit.
    done,
    /// It answered a question (`item`): an edit changes nothing there.
    answered,
};

pub const Entry = struct {
    chat: i64,
    message: i64,
    state: State,
    /// The conversation name its queued message holds (the same bytes
    /// while it waits and while its turn runs): which turn is its.
    conv: ?[*]const u8 = null,
    /// Its run's stop flag while it runs; null before the run took one.
    flag: ?*std.atomic.Value(bool) = null,
    /// How many calls its run made so far, while it runs.
    made: ?*const std.atomic.Value(u32) = null,
    /// Stop its run as soon as it has a flag (an edit came first).
    cancel: bool = false,
    /// An edit stopped its run: nothing more of it is posted.
    edited: bool = false,
    /// Its conversation was private when it was sent.
    private: bool = false,
    /// The item it answered (`answered`).
    item: u64 = 0,
};

/// The kept messages, oldest first. Not locked: its owner holds a lock
/// around every use (the chat queue's).
pub const Turns = struct {
    items: [max]Entry = undefined,
    len: usize = 0,

    /// Keeps `e`; past `max` the oldest that is not waiting or running
    /// goes (the oldest of all when every one is).
    pub fn add(ts: *Turns, e: Entry) *Entry {
        if (ts.len == max) {
            const drop = for (ts.items[0..ts.len], 0..) |x, i| {
                if (x.state == .done or x.state == .answered) break i;
            } else 0;
            std.mem.copyForwards(Entry, ts.items[drop .. ts.len - 1], ts.items[drop + 1 .. ts.len]);
            ts.len -= 1;
        }
        ts.items[ts.len] = e;
        ts.len += 1;
        return &ts.items[ts.len - 1];
    }

    /// The newest entry for message `message` of `chat`.
    pub fn find(ts: *Turns, chat: i64, message: i64) ?*Entry {
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            const e = &ts.items[i];
            if (e.chat == chat and e.message == message) return e;
        }
        return null;
    }

    /// The newest entry of the queued message, or running turn, whose
    /// conversation name is the bytes at `conv` (an older one may name
    /// bytes freed since, as /stop drops the queue).
    pub fn ofConv(ts: *Turns, conv: [*]const u8, state: State) ?*Entry {
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            const e = &ts.items[i];
            if (e.conv == conv and e.state == state) return e;
        }
        return null;
    }

    /// The turn of message `message` of `chat`, its conversation name the
    /// bytes at `conv`, starts: its entry runs (0: no message of the
    /// owner's, nothing kept).
    pub fn begins(ts: *Turns, conv: [*]const u8, chat: i64, message: i64) void {
        if (message == 0) return;
        const e = ts.ofConv(conv, .queued) orelse return;
        if (e.chat == chat and e.message == message) e.state = .running;
    }

    /// The run of the turn of `conv` took stop flag `flag` and counts its
    /// calls in `made` (null: it is ending). True when an edit came first
    /// and the run is to stop now.
    pub fn flagged(ts: *Turns, conv: [*]const u8, flag: ?*std.atomic.Value(bool), made: ?*const std.atomic.Value(u32)) bool {
        const e = ts.ofConv(conv, .running) orelse return false;
        e.flag = flag;
        e.made = made;
        return flag != null and e.cancel;
    }

    /// The turn of `conv` is about to post its reply (or why it ended):
    /// it ends here, so an edit from now on comes after it. False when an
    /// edit stopped it first: nothing more of it is posted.
    pub fn replies(ts: *Turns, conv: [*]const u8) bool {
        const e = ts.ofConv(conv, .running) orelse return true;
        if (e.edited) return false;
        ts.ends(conv);
        return true;
    }

    /// The queued message whose conversation name is the bytes at `conv`
    /// was dropped (/stop): its turn will never run.
    pub fn dropped(ts: *Turns, conv: [*]const u8) void {
        for (ts.items[0..ts.len]) |*e| if (e.conv == conv and e.state == .queued) {
            e.state = .done;
            e.conv = null;
        };
    }

    /// The turn of `conv` ended.
    pub fn ends(ts: *Turns, conv: [*]const u8) void {
        const e = ts.ofConv(conv, .running) orelse return;
        e.state = .done;
        e.flag = null;
        e.made = null;
        e.conv = null;
    }

    /// Stops the running turn `e` for an edit: its flag set now, or when
    /// its run takes one. (The edited text's own entry, added after it, is
    /// the one later edits find.)
    pub fn stop(e: *Entry) void {
        e.edited = true;
        if (e.flag) |f| f.store(true, .release) else e.cancel = true;
    }
};

const t = std.testing;

test "an_edit_finds_its_turn_waiting_running_or_ended" {
    var ts: Turns = .{};
    // two conversations' names: the same words, other bytes
    var one = "main".*;
    var two = "main".*;
    const conv: []const u8 = &one;
    const other: []const u8 = &two;
    _ = ts.add(.{ .chat = 42, .message = 80, .state = .queued, .conv = conv.ptr });
    try t.expectEqual(State.queued, ts.find(42, 80).?.state);
    try t.expectEqual(null, ts.find(42, 81));
    try t.expectEqual(null, ts.find(43, 80));
    ts.begins(conv.ptr, 42, 80);
    try t.expectEqual(State.running, ts.find(42, 80).?.state);
    // an edit before the run took its flag: it stops as soon as it does
    Turns.stop(ts.find(42, 80).?);
    var flag: std.atomic.Value(bool) = .init(false);
    try t.expect(ts.flagged(conv.ptr, &flag, null));
    // after it took one: the flag is set at once
    var flag2: std.atomic.Value(bool) = .init(false);
    _ = ts.add(.{ .chat = 42, .message = 82, .state = .queued, .conv = other.ptr });
    ts.begins(other.ptr, 42, 82);
    try t.expect(!ts.flagged(other.ptr, &flag2, null));
    Turns.stop(ts.find(42, 82).?);
    try t.expect(flag2.load(.acquire));
    ts.ends(other.ptr);
    try t.expectEqual(State.done, ts.find(42, 82).?.state);
    try t.expectEqual(null, ts.find(42, 82).?.flag);
}

test "past_the_limit_the_oldest_ended_message_goes_first" {
    var ts: Turns = .{};
    const conv = "main";
    _ = ts.add(.{ .chat = 1, .message = 1, .state = .queued, .conv = conv.ptr });
    for (2..max + 3) |n| _ = ts.add(.{ .chat = 1, .message = @intCast(n), .state = .done });
    try t.expectEqual(max, ts.len);
    // the waiting one stays; the oldest ended ones went
    try t.expect(ts.find(1, 1) != null);
    try t.expectEqual(null, ts.find(1, 2));
    try t.expectEqual(null, ts.find(1, 3));
    try t.expect(ts.find(1, max + 2) != null);
}

test "a_turn_that_posts_its_reply_has_ended_and_one_an_edit_stopped_posts_nothing" {
    var ts: Turns = .{};
    var one = "main".*;
    var two = "main".*;
    var three = "main".*;
    _ = ts.add(.{ .chat = 42, .message = 1, .state = .queued, .conv = &one });
    ts.begins(&one, 42, 1);
    try t.expect(ts.replies(&one));
    try t.expectEqual(State.done, ts.find(42, 1).?.state);
    _ = ts.add(.{ .chat = 42, .message = 2, .state = .queued, .conv = &two });
    ts.begins(&two, 42, 2);
    Turns.stop(ts.find(42, 2).?);
    try t.expect(!ts.replies(&two));
    // dropped from the queue: ended
    _ = ts.add(.{ .chat = 42, .message = 3, .state = .queued, .conv = &three });
    ts.dropped(&three);
    try t.expectEqual(State.done, ts.find(42, 3).?.state);
    try t.expectEqual(null, ts.find(42, 3).?.conv);
}
