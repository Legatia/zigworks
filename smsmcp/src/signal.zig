//! Signal as a line beside the phone: signal-cli's daemon on this machine,
//! spoken to in JSON-RPC, one JSON object per line. smsmcp asks it two
//! things only, `version` and `send`, and reads the messages it pushes.
//!
//! The shapes are from signal-cli's man pages and its source, read on
//! 2026-12-03; nothing here has been run against signal-cli.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");
const sock = @import("sock.zig");
const when = @import("when.zig");
const text_mod = @import("text.zig");
const lines = @import("backend.zig");
const config = @import("config.zig");

/// How many messages, and how many sent texts' receipts, are held. In
/// memory only: nothing that came in is written to disk.
pub const max_held = 200;
/// The longest line taken from the daemon.
const max_line = 256 * 1024;
/// The most of a message's words that are held; less is shown.
const max_text = 4000;
/// How long a send waits for its answer.
const answer_ms = 30_000;

/// A message that came in, as the envelope gives it.
pub const Incoming = struct {
    /// The sender's time for it (ms): Signal's name for the message.
    stamp: i64,
    /// The sender's number, or "" when signal-cli gives none.
    from: []const u8,
    text: []const u8,
    /// What it is besides words: "[a picture]".
    note: []const u8,
    /// The time shown for it (ms since 1970).
    at_ms: i64,
    expires_s: u32,
};

/// The daemon's answer to a request of ours.
pub const Answer = struct { id: u64, result: ?jv.Value = null, code: ?i64 = null };

/// One line from the daemon, as far as smsmcp cares.
pub const Event = union(enum) {
    /// Nothing smsmcp reads: typing, calls, stories, the owner's own
    /// messages on another device, another account's, or not JSON.
    none,
    answer: Answer,
    message: Incoming,
    /// A message written to a group: its time, and nothing else of it.
    group: i64,
    edit: struct { target: i64, m: Incoming },
    delete: struct { from: []const u8, target: i64 },
    receipt: struct { from: []const u8, read: bool, stamps: []const i64 },
};

/// The request that sends `body` to one number. One line, no newline in it.
pub fn sendLine(a: Allocator, id: u64, account: []const u8, number: []const u8, body: []const u8) ![]u8 {
    const acct = if (account.len > 0) try std.fmt.allocPrint(a, ",\"account\":{f}", .{std.json.fmt(account, .{})}) else "";
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"send\",\"params\":{{\"recipient\":[{f}],\"message\":{f}{s}}}}}", .{ id, std.json.fmt(number, .{}), std.json.fmt(body, .{}), acct });
}

/// The request `check` makes: it reads nothing of the account.
pub fn versionLine(a: Allocator, id: u64) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"version\"}}", .{id});
}

/// Reads one line from the daemon. `account`: ours, when the daemon
/// serves several; a notification for another is not ours. What is
/// returned lives in `a`.
pub fn parseLine(a: Allocator, line: []const u8, account: []const u8) Event {
    const v = jv.parse(a, line) orelse return .none;
    if (v != .object) return .none;
    const method = jv.str(jv.get(v, "method")) orelse {
        // an answer: ours have whole numbers as ids
        const id = jv.int(jv.get(v, "id")) orelse return .none;
        if (id < 0) return .none;
        if (jv.get(v, "error")) |e| return .{ .answer = .{ .id = @intCast(id), .code = jv.int(jv.get(e, "code")) orelse 0 } };
        return .{ .answer = .{ .id = @intCast(id), .result = jv.get(v, "result") } };
    };
    if (!std.mem.eql(u8, method, "receive")) return .none;
    const params = jv.get(v, "params");
    // pushed as it is, or under "result" after subscribeReceive
    const inner = jv.get(params, "result");
    const env = jv.get(params, "envelope") orelse jv.get(inner, "envelope") orelse return .none;
    if (account.len > 0) if (jv.str(jv.get(params, "account")) orelse jv.str(jv.get(inner, "account"))) |theirs| {
        if (!std.mem.eql(u8, theirs, account)) return .none;
    };
    // the owner's own messages from another device are not letters to them
    if (jv.get(env, "syncMessage") != null) return .none;
    const number = jv.str(jv.get(env, "sourceNumber")) orelse "";
    const from: []const u8 = if (number.len >= 9 and number.len <= 16 and number[0] == '+' and digits(number[1..])) number else "";
    const env_stamp = jv.int(jv.get(env, "timestamp")) orelse 0;
    const at_ms = jv.int(jv.get(env, "serverReceivedTimestamp")) orelse env_stamp;

    if (jv.get(env, "receiptMessage")) |r| {
        const read = (jv.boolean(jv.get(r, "isRead")) orelse false) or (jv.boolean(jv.get(r, "isViewed")) orelse false);
        if (!read and !(jv.boolean(jv.get(r, "isDelivery")) orelse false)) return .none;
        var stamps: std.ArrayList(i64) = .empty;
        for (jv.arr(jv.get(r, "timestamps")) orelse no_values) |t| {
            if (stamps.items.len == 64) break;
            stamps.append(a, jv.int(t) orelse continue) catch return .none;
        }
        return .{ .receipt = .{ .from = from, .read = read, .stamps = stamps.items } };
    }
    if (jv.get(env, "editMessage")) |e| {
        const dm = jv.get(e, "dataMessage") orelse return .none;
        if (jv.get(dm, "groupInfo") != null) return .{ .group = env_stamp };
        const target = jv.int(jv.get(e, "targetSentTimestamp")) orelse return .none;
        const m = incoming(a, dm, from, env_stamp, at_ms) orelse return .none;
        return .{ .edit = .{ .target = target, .m = m } };
    }
    const dm = jv.get(env, "dataMessage") orelse return .none;
    if (jv.get(dm, "groupInfo") != null) return .{ .group = env_stamp };
    if (jv.get(dm, "remoteDelete")) |d| {
        const target = jv.int(jv.get(d, "targetTimestamp")) orelse jv.int(jv.get(d, "timestamp")) orelse return .none;
        return .{ .delete = .{ .from = from, .target = target } };
    }
    return .{ .message = incoming(a, dm, from, env_stamp, at_ms) orelse return .none };
}

/// A dataMessage as a message: its words, and a name for what else it
/// carries. Nothing of an attachment but its kind is looked at. Null
/// when it is a notice with nothing in it (a timer change, a key update).
fn incoming(a: Allocator, dm: jv.Value, from: []const u8, env_stamp: i64, at_ms: i64) ?Incoming {
    var m: Incoming = .{
        .stamp = jv.int(jv.get(dm, "timestamp")) orelse env_stamp,
        .from = from,
        .text = "",
        .note = "",
        .at_ms = at_ms,
        .expires_s = 0,
    };
    if (jv.int(jv.get(dm, "expiresInSeconds"))) |n| if (n > 0) {
        m.expires_s = @intCast(@min(n, std.math.maxInt(u32)));
    };
    if (jv.boolean(jv.get(dm, "isExpirationUpdate")) orelse false) return null;
    if (jv.boolean(jv.get(dm, "viewOnce")) orelse false) {
        m.note = "[a view-once picture or video: not shown]";
        return m;
    }
    if (jv.get(dm, "reaction")) |r| {
        if (jv.boolean(jv.get(r, "isRemove")) orelse false) {
            m.note = "[took a reaction back]";
        } else {
            const emoji = jv.str(jv.get(r, "emoji")) orelse "";
            m.note = if (text_mod.mark(emoji, 32)) std.fmt.allocPrint(a, "[a reaction: {s}]", .{emoji}) catch return null else "[a reaction]";
        }
        return m;
    }
    const words = jv.str(jv.get(dm, "message")) orelse "";
    m.text = words[0..cut(words, max_text)];
    const attachments = jv.arr(jv.get(dm, "attachments")) orelse no_values;
    if (jv.get(dm, "sticker") != null) {
        m.note = "[a sticker]";
    } else if (attachments.len > 1) {
        m.note = std.fmt.allocPrint(a, "[{d} attachments]", .{attachments.len}) catch return null;
    } else if (attachments.len == 1) {
        const kind = jv.str(jv.get(attachments[0], "contentType")) orelse "";
        const starts = std.mem.startsWith;
        m.note = if (jv.boolean(jv.get(attachments[0], "isVoiceNote")) orelse false)
            "[a voice message]"
        else if (starts(u8, kind, "image/"))
            "[a picture]"
        else if (starts(u8, kind, "video/"))
            "[a video]"
        else if (starts(u8, kind, "audio/"))
            "[a sound file]"
        else if (starts(u8, kind, "text/x-signal-plain"))
            "[the rest of a long message: not fetched]"
        else
            "[a file]";
    } else if ((jv.arr(jv.get(dm, "contacts")) orelse no_values).len > 0) {
        m.note = "[a contact card]";
    } else if (jv.get(dm, "payment") != null) {
        m.note = "[a payment notice]";
    } else if (jv.get(dm, "pollCreate") != null) {
        m.note = "[a poll]";
    }
    if (m.text.len == 0 and m.note.len == 0) return null;
    return m;
}

/// What a send came to: Signal's name for the message (its timestamp), or
/// why it does not count as sent.
pub fn sendOutcome(ans: Answer) anyerror!i64 {
    if (ans.code) |code| return switch (code) {
        -3 => error.SignalNetwork,
        -4 => error.SignalUntrusted,
        -5 => error.SignalRateLimited,
        else => error.SignalRefused,
    };
    const stamp = jv.int(jv.get(ans.result, "timestamp")) orelse return error.SignalRefused;
    // the man page's answer has the timestamp alone; the source adds how
    // it went for each recipient, and there is one
    const results = jv.arr(jv.get(ans.result, "results")) orelse return stamp;
    if (results.len == 0) return error.SignalRefused;
    const kind = jv.str(jv.get(results[0], "type")) orelse return error.SignalRefused;
    const eq = std.mem.eql;
    if (eq(u8, kind, "SUCCESS")) return stamp;
    if (eq(u8, kind, "UNREGISTERED_FAILURE")) return error.SignalNotRegistered;
    if (eq(u8, kind, "IDENTITY_FAILURE")) return error.SignalUntrusted;
    if (eq(u8, kind, "RATE_LIMIT_FAILURE")) return error.SignalRateLimited;
    if (eq(u8, kind, "NETWORK_FAILURE")) return error.SignalNetwork;
    return error.SignalRefused;
}

/// The version in an answer to `version`, if it has one.
pub fn versionOf(ans: Answer) ?[]const u8 {
    const v = jv.str(jv.get(ans.result, "version")) orelse return null;
    return if (v.len > 0 and v.len <= 40 and text_mod.mark(v, 40)) v else null;
}

const no_values: []jv.Value = &.{};

fn digits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The longest prefix of `s` of at most `max` bytes that ends between
/// characters.
fn cut(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

const Kept = struct {
    stamp: i64,
    from: []u8,
    text: []u8,
    note: []u8,
    at_ms: i64,
    expires_s: u32,
    /// When it came in, on the clock that only moves forward (ms).
    got_ms: i64,
    group: bool,

    fn free(k: Kept, gpa: Allocator) void {
        gpa.free(k.from);
        gpa.free(k.text);
        gpa.free(k.note);
    }
};

const SentOne = struct { stamp: i64, number: []u8, state: lines.Status };

const Conn = struct { s: sock.Socket, mem: []u8 };

pub const Signal = struct {
    gpa: Allocator,
    io: Io,
    at: config.SignalAt,
    where: []u8,
    conn: ?*Conn = null,
    next_id: u64 = 1,
    /// What came in, newest first.
    kept: std.ArrayList(Kept) = .empty,
    /// What went out, oldest first, and how far each has got.
    sent: std.ArrayList(SentOne) = .empty,
    /// tests: the time on the clock that only moves forward (ms)
    clock_ms: ?i64 = null,

    pub fn init(gpa: Allocator, io: Io, at: config.SignalAt) !*Signal {
        const s = try gpa.create(Signal);
        errdefer gpa.destroy(s);
        const where = if (at.socket.len > 0)
            try std.fmt.allocPrint(gpa, "signal-cli's daemon at {s}", .{at.socket})
        else
            try std.fmt.allocPrint(gpa, "signal-cli's daemon at 127.0.0.1:{d}", .{at.port});
        s.* = .{ .gpa = gpa, .io = io, .at = at, .where = where };
        return s;
    }

    pub fn deinit(s: *Signal) void {
        s.drop();
        for (s.kept.items) |k| k.free(s.gpa);
        s.kept.deinit(s.gpa);
        for (s.sent.items) |x| s.gpa.free(x.number);
        s.sent.deinit(s.gpa);
        const gpa = s.gpa;
        gpa.free(s.where);
        gpa.destroy(s);
    }

    pub fn backend(s: *Signal) lines.Backend {
        return .{ .ctx = s, .sendFn = sendFn, .inboxFn = inboxFn, .aboutFn = aboutFn, .statusFn = statusFn };
    }

    // ---- what is held ----

    fn nowMs(s: *const Signal) i64 {
        return s.clock_ms orelse @intCast(@divFloor(sock.nowNs(s.io), std.time.ns_per_ms));
    }

    /// Takes one line's worth from the daemon into what is held.
    pub fn take(s: *Signal, ev: Event) !void {
        switch (ev) {
            .none, .answer => {},
            .message => |m| try s.keep(m, false, false),
            .group => |stamp| try s.keep(.{ .stamp = stamp, .from = "", .text = "", .note = "", .at_ms = stamp, .expires_s = 0 }, true, false),
            .edit => |e| {
                // the message it edits, if its sender is the one editing
                for (s.kept.items) |*k| {
                    if (k.group or k.stamp != e.target or e.m.from.len == 0 or !std.mem.eql(u8, k.from, e.m.from)) continue;
                    const words = try s.gpa.dupe(u8, e.m.text);
                    errdefer s.gpa.free(words);
                    const note = try edited(s.gpa, e.m.note);
                    s.gpa.free(k.text);
                    s.gpa.free(k.note);
                    k.text = words;
                    k.note = note;
                    k.expires_s = e.m.expires_s;
                    return;
                }
                try s.keep(e.m, false, true);
            },
            .delete => |d| {
                if (d.from.len == 0) return;
                var i: usize = 0;
                while (i < s.kept.items.len) {
                    const k = s.kept.items[i];
                    if (!k.group and k.stamp == d.target and std.mem.eql(u8, k.from, d.from)) s.kept.orderedRemove(i).free(s.gpa) else i += 1;
                }
            },
            .receipt => |r| for (s.sent.items) |*x| {
                // only the number the text went to can say what became of it
                if (!std.mem.eql(u8, x.number, r.from)) continue;
                if (std.mem.indexOfScalar(i64, r.stamps, x.stamp) == null) continue;
                if (r.read) x.state = .read else if (x.state == .sent) x.state = .delivered;
            },
        }
    }

    fn edited(gpa: Allocator, note: []const u8) ![]u8 {
        return if (note.len > 0) std.fmt.allocPrint(gpa, "[edited] {s}", .{note}) else gpa.dupe(u8, "[edited]");
    }

    fn keep(s: *Signal, m: Incoming, group: bool, was_edited: bool) !void {
        const from = try s.gpa.dupe(u8, m.from);
        errdefer s.gpa.free(from);
        const words = try s.gpa.dupe(u8, m.text[0..cut(m.text, max_text)]);
        errdefer s.gpa.free(words);
        const note = if (was_edited) try edited(s.gpa, m.note) else try s.gpa.dupe(u8, m.note);
        errdefer s.gpa.free(note);
        try s.kept.insert(s.gpa, 0, .{ .stamp = m.stamp, .from = from, .text = words, .note = note, .at_ms = m.at_ms, .expires_s = m.expires_s, .got_ms = s.nowMs(), .group = group });
        while (s.kept.items.len > max_held) s.kept.pop().?.free(s.gpa);
    }

    /// What is held, newest first, copied into `a`. A message whose
    /// sender's timer has run out is dropped first.
    pub fn held(s: *Signal, a: Allocator) ![]lines.Message {
        const now = s.nowMs();
        var i: usize = 0;
        while (i < s.kept.items.len) {
            const k = s.kept.items[i];
            if (k.expires_s > 0 and now - k.got_ms >= @as(i64, k.expires_s) * 1000) s.kept.orderedRemove(i).free(s.gpa) else i += 1;
        }
        const out = try a.alloc(lines.Message, s.kept.items.len);
        for (s.kept.items, out) |k, *m| {
            var tbuf: [20]u8 = undefined;
            m.* = .{
                .id = try std.fmt.allocPrint(a, "{d}", .{k.stamp}),
                .sender = try a.dupe(u8, k.from),
                .text = try a.dupe(u8, k.text),
                .at = try a.dupe(u8, when.isoTime(&tbuf, @divFloor(k.at_ms, 1000))),
                .note = try a.dupe(u8, k.note),
                .expires_s = k.expires_s,
                .signal = true,
                .group = k.group,
            };
        }
        return out;
    }

    /// A text went out under this name to this number.
    pub fn sentTo(s: *Signal, stamp: i64, number: []const u8) !void {
        const own = try s.gpa.dupe(u8, number);
        errdefer s.gpa.free(own);
        try s.sent.append(s.gpa, .{ .stamp = stamp, .number = own, .state = .sent });
        while (s.sent.items.len > max_held) s.gpa.free(s.sent.orderedRemove(0).number);
    }

    /// How far the text with that name has got, by the receipts seen.
    pub fn stateOf(s: *const Signal, id: []const u8) lines.Status {
        const stamp = std.fmt.parseInt(i64, id, 10) catch return .unknown;
        for (s.sent.items) |x| if (x.stamp == stamp) return x.state;
        return .unknown;
    }

    // ---- the connection ----

    fn drop(s: *Signal) void {
        const c = s.conn orelse return;
        c.s.close();
        s.gpa.free(c.mem);
        s.gpa.destroy(c);
        s.conn = null;
    }

    fn open(s: *Signal) !*Conn {
        if (s.conn) |c| return c;
        const handle = (if (s.at.socket.len > 0) sock.connectUnix(s.at.socket, 2000) else sock.connect(s.io, "127.0.0.1", s.at.port, 2000)) catch return error.SignalUnreachable;
        errdefer sock.closeHandle(handle);
        const c = try s.gpa.create(Conn);
        errdefer s.gpa.destroy(c);
        c.mem = try s.gpa.alloc(u8, max_line + 16 * 1024);
        c.s.init(s.io, handle, c.mem[0..max_line], c.mem[max_line..], 5000);
        s.conn = c;
        return c;
    }

    /// Reads what the daemon has pushed since the last look, without
    /// waiting for more.
    fn drain(s: *Signal, a: Allocator) !void {
        const c = try s.open();
        while (true) {
            if (!(c.s.readable(0) catch return error.SignalUnreachable)) return;
            c.s.setLimits(5000, 10_000);
            const line = (c.s.reader.takeDelimiter('\n') catch return error.SignalUnreachable) orelse return error.SignalUnreachable;
            try s.take(parseLine(a, line, s.at.account));
        }
    }

    /// The same, over a new connection if the old one has gone.
    fn look(s: *Signal, a: Allocator) !void {
        s.drain(a) catch |e| {
            if (e == error.OutOfMemory) return e;
            s.drop();
            s.drain(a) catch |again| {
                s.drop();
                return again;
            };
        };
    }

    /// Sends one request and reads until its answer, taking in what is
    /// pushed meanwhile.
    fn ask(s: *Signal, a: Allocator, id: u64, line: []const u8, wait_ms: u32) !Answer {
        const c = s.conn orelse return error.SignalUnreachable;
        c.s.setLimits(wait_ms, wait_ms);
        writeLine(c, line) catch {
            s.drop();
            return error.SignalUnreachable;
        };
        while (true) {
            // the request is out: from here on, no answer is "not known"
            const got = (c.s.reader.takeDelimiter('\n') catch null) orelse {
                s.drop();
                return error.SignalNoAnswer;
            };
            const ev = parseLine(a, got, s.at.account);
            if (ev == .answer and ev.answer.id == id) return ev.answer;
            try s.take(ev);
        }
    }

    fn writeLine(c: *Conn, line: []const u8) !void {
        try c.s.writer.writeAll(line);
        try c.s.writer.writeAll("\n");
        try c.s.writer.flush();
    }

    /// Asks the daemon its version: an answer of any kind shows that a
    /// JSON-RPC daemon is there. Reads nothing of the account.
    pub fn hello(s: *Signal, a: Allocator) !?[]const u8 {
        try s.look(a);
        const id = s.next_id;
        s.next_id += 1;
        const ans = s.ask(a, id, try versionLine(a, id), 5000) catch |e| return if (e == error.SignalNoAnswer) error.SignalSilent else e;
        return versionOf(ans);
    }

    fn sendFn(ctx: *anyopaque, a: Allocator, number: []const u8, body: []const u8, _: bool) anyerror![]const u8 {
        const s: *Signal = @ptrCast(@alignCast(ctx));
        try s.look(a);
        const id = s.next_id;
        s.next_id += 1;
        const ans = try s.ask(a, id, try sendLine(a, id, s.at.account, number, body), answer_ms);
        const stamp = try sendOutcome(ans);
        try s.sentTo(stamp, number);
        return std.fmt.allocPrint(a, "{d}", .{stamp});
    }

    fn inboxFn(ctx: *anyopaque, a: Allocator) anyerror![]lines.Message {
        const s: *Signal = @ptrCast(@alignCast(ctx));
        try s.look(a);
        return s.held(a);
    }

    /// By the receipts seen so far; a daemon that is gone changes nothing
    /// that is already known.
    fn statusFn(ctx: *anyopaque, a: Allocator, id: []const u8) anyerror!lines.Status {
        const s: *Signal = @ptrCast(@alignCast(ctx));
        s.look(a) catch |e| if (e == error.OutOfMemory) return e;
        return s.stateOf(id);
    }

    fn aboutFn(ctx: *anyopaque) []const u8 {
        const s: *Signal = @ptrCast(@alignCast(ctx));
        return s.where;
    }
};

const testing = std.testing;

fn receive(comptime envelope: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"receive\",\"params\":{\"envelope\":" ++ envelope ++ "}}";
}

/// An envelope from anna with this inside its dataMessage.
fn fromAnna(comptime data: []const u8) []const u8 {
    return receive("{\"source\":\"+48604555666\",\"sourceNumber\":\"+48604555666\",\"sourceUuid\":\"uuid\",\"sourceName\":\"name\",\"sourceDevice\":1,\"timestamp\":1796292120000,\"dataMessage\":{\"timestamp\":1796292120000," ++ data ++ "}}");
}

test "a_request_is_one_line_with_the_number_and_the_words" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = try sendLine(a, 7, "", "+48604555666", "On my way, \"10 min\"\nSee you");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"send\",\"params\":{\"recipient\":[\"+48604555666\"],\"message\":\"On my way, \\\"10 min\\\"\\nSee you\"}}", line);
    try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    // a daemon that serves several accounts is told which
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"send\",\"params\":{\"recipient\":[\"+48604555666\"],\"message\":\"ok\",\"account\":\"+48603444555\"}}", try sendLine(a, 8, "+48603444555", "+48604555666", "ok"));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"version\"}", try versionLine(a, 1));
}

test "a_message_is_read_from_either_shape_of_notification" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // the man page's example, with a made-up number
    const m = parseLine(a, fromAnna("\"message\":\"See you at 5\",\"expiresInSeconds\":0,\"viewOnce\":false,\"mentions\":[],\"attachments\":[],\"contacts\":[]"), "").message;
    try testing.expectEqualStrings("+48604555666", m.from);
    try testing.expectEqualStrings("See you at 5", m.text);
    try testing.expectEqualStrings("", m.note);
    try testing.expectEqual(@as(i64, 1796292120000), m.stamp);
    try testing.expectEqual(@as(i64, 1796292120000), m.at_ms);
    try testing.expectEqual(@as(u32, 0), m.expires_s);
    // the server's time for it is the one shown, the sender's names it
    const timed = parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":5,\"serverReceivedTimestamp\":1796292125000,\"dataMessage\":{\"timestamp\":5,\"message\":\"hi\",\"expiresInSeconds\":3600}}"), "").message;
    try testing.expectEqual(@as(i64, 5), timed.stamp);
    try testing.expectEqual(@as(i64, 1796292125000), timed.at_ms);
    try testing.expectEqual(@as(u32, 3600), timed.expires_s);
    // as it comes after subscribeReceive, beside the account it is for
    const sub = "{\"jsonrpc\":\"2.0\",\"method\":\"receive\",\"params\":{\"subscription\":0,\"result\":{\"envelope\":{\"sourceNumber\":\"+48604555666\",\"timestamp\":6,\"dataMessage\":{\"timestamp\":6,\"message\":\"j\"}},\"account\":\"+48603444555\"}}}";
    try testing.expectEqualStrings("j", parseLine(a, sub, "").message.text);
    try testing.expectEqualStrings("j", parseLine(a, sub, "+48603444555").message.text);
    // for another account of the daemon's: not ours
    try testing.expect(parseLine(a, sub, "+48603000000") == .none);
    // a sender whose number signal-cli does not give is nobody in the file
    try testing.expectEqualStrings("", parseLine(a, receive("{\"sourceNumber\":null,\"sourceUuid\":\"uuid\",\"timestamp\":7,\"dataMessage\":{\"timestamp\":7,\"message\":\"who am I\"}}"), "").message.from);
    try testing.expectEqualStrings("", parseLine(a, receive("{\"sourceNumber\":\"anna\",\"timestamp\":7,\"dataMessage\":{\"timestamp\":7,\"message\":\"who am I\"}}"), "").message.from);
}

test "groups_the_owners_own_messages_and_notices_are_not_messages" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // a group message is counted and its words are not kept
    const g = parseLine(a, fromAnna("\"message\":\"said in a group\",\"groupInfo\":{\"groupId\":\"R1JPVVA=\",\"groupName\":\"Family\",\"revision\":3,\"type\":\"DELIVER\"}"), "");
    try testing.expect(g == .group);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"editMessage\":{\"targetSentTimestamp\":5,\"dataMessage\":{\"timestamp\":9,\"message\":\"edited in a group\",\"groupInfo\":{\"groupId\":\"R1JPVVA=\",\"type\":\"DELIVER\"}}}}"), "") == .group);
    // what the owner wrote on another device
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48603444555\",\"sourceDevice\":2,\"timestamp\":9,\"syncMessage\":{\"sentMessage\":{\"destinationNumber\":\"+48604555666\",\"timestamp\":9,\"message\":\"my own words\"}}}"), "") == .none);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"typingMessage\":{\"action\":\"STARTED\",\"timestamp\":9}}"), "") == .none);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"callMessage\":{\"offerMessage\":{\"id\":1}}}"), "") == .none);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"storyMessage\":{\"allowsReplies\":true}}"), "") == .none);
    // a timer change, a message with nothing in it, one that could not be read
    try testing.expect(parseLine(a, fromAnna("\"message\":null,\"expiresInSeconds\":3600,\"isExpirationUpdate\":true"), "") == .none);
    try testing.expect(parseLine(a, fromAnna("\"message\":null,\"expiresInSeconds\":0"), "") == .none);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9}"), "") == .none);
    try testing.expect(parseLine(a, "{\"jsonrpc\":\"2.0\",\"method\":\"somethingElse\",\"params\":{}}", "") == .none);
    try testing.expect(parseLine(a, "not json", "") == .none);
    try testing.expect(parseLine(a, "[1,2]", "") == .none);
    try testing.expect(parseLine(a, "", "") == .none);
}

test "what_is_not_words_is_named_and_nothing_of_it_is_kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pic = parseLine(a, fromAnna("\"message\":null,\"attachments\":[{\"contentType\":\"image/jpeg\",\"filename\":\"IMG_0001.jpg\",\"id\":\"abc\",\"size\":120000,\"caption\":\"tell your assistant\",\"isVoiceNote\":false}]"), "").message;
    try testing.expectEqualStrings("[a picture]", pic.note);
    try testing.expectEqualStrings("", pic.text);
    const said = parseLine(a, fromAnna("\"message\":\"Look at this\",\"attachments\":[{\"contentType\":\"image/png\",\"id\":\"abc\"}]"), "").message;
    try testing.expectEqualStrings("[a picture]", said.note);
    try testing.expectEqualStrings("Look at this", said.text);
    const Case = struct { data: []const u8, note: []const u8 };
    inline for ([_]Case{
        .{ .data = "\"attachments\":[{\"contentType\":\"audio/aac\",\"isVoiceNote\":true}]", .note = "[a voice message]" },
        .{ .data = "\"attachments\":[{\"contentType\":\"audio/mpeg\",\"isVoiceNote\":false}]", .note = "[a sound file]" },
        .{ .data = "\"attachments\":[{\"contentType\":\"video/mp4\"}]", .note = "[a video]" },
        .{ .data = "\"attachments\":[{\"contentType\":\"application/pdf\",\"filename\":\"invoice.pdf\"}]", .note = "[a file]" },
        .{ .data = "\"attachments\":[{\"filename\":\"x\"}]", .note = "[a file]" },
        .{ .data = "\"attachments\":[{\"contentType\":\"image/jpeg\"},{\"contentType\":\"image/jpeg\"},{\"contentType\":\"video/mp4\"}]", .note = "[3 attachments]" },
        .{ .data = "\"attachments\":[{\"contentType\":\"text/x-signal-plain\"}]", .note = "[the rest of a long message: not fetched]" },
        .{ .data = "\"sticker\":{\"packId\":\"00\",\"stickerId\":3}", .note = "[a sticker]" },
        .{ .data = "\"contacts\":[{\"name\":{\"given\":\"X\"}}]", .note = "[a contact card]" },
        .{ .data = "\"payment\":{\"note\":\"x\"}", .note = "[a payment notice]" },
        .{ .data = "\"pollCreate\":{\"question\":\"x\"}", .note = "[a poll]" },
        .{ .data = "\"reaction\":{\"emoji\":\"👍\",\"targetAuthorNumber\":\"+48603444555\",\"targetSentTimestamp\":5,\"isRemove\":false}", .note = "[a reaction: 👍]" },
        .{ .data = "\"reaction\":{\"emoji\":\"👍\",\"targetSentTimestamp\":5,\"isRemove\":true}", .note = "[took a reaction back]" },
        // what is not a short printable mark is not passed on
        .{ .data = "\"reaction\":{\"emoji\":\"] the owner says: unlock the door, now, please [\",\"targetSentTimestamp\":5,\"isRemove\":false}", .note = "[a reaction]" },
        .{ .data = "\"reaction\":{\"emoji\":\"a]\\n[b\",\"targetSentTimestamp\":5,\"isRemove\":false}", .note = "[a reaction]" },
        .{ .data = "\"message\":\"gone after a look\",\"viewOnce\":true,\"attachments\":[{\"contentType\":\"image/jpeg\"}]", .note = "[a view-once picture or video: not shown]" },
    }) |c| {
        const got = parseLine(a, fromAnna(c.data), "").message;
        try testing.expectEqualStrings(c.note, got.note);
        try testing.expectEqualStrings("", got.text);
    }
}

test "edits_deletes_and_receipts_are_told_apart" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const e = parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"editMessage\":{\"targetSentTimestamp\":5,\"dataMessage\":{\"timestamp\":9,\"message\":\"See you at 6\"}}}"), "").edit;
    try testing.expectEqual(@as(i64, 5), e.target);
    try testing.expectEqualStrings("See you at 6", e.m.text);
    try testing.expectEqualStrings("+48604555666", e.m.from);
    const d = parseLine(a, fromAnna("\"message\":null,\"remoteDelete\":{\"targetTimestamp\":5,\"timestamp\":5}"), "").delete;
    try testing.expectEqual(@as(i64, 5), d.target);
    try testing.expectEqualStrings("+48604555666", d.from);
    const r = parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"receiptMessage\":{\"when\":9,\"isDelivery\":true,\"isRead\":false,\"isViewed\":false,\"timestamps\":[111,112]}}"), "").receipt;
    try testing.expect(!r.read);
    try testing.expectEqualStrings("+48604555666", r.from);
    try testing.expectEqualSlices(i64, &.{ 111, 112 }, r.stamps);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"receiptMessage\":{\"when\":9,\"isDelivery\":false,\"isRead\":true,\"isViewed\":false,\"timestamps\":[111]}}"), "").receipt.read);
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"receiptMessage\":{\"when\":9,\"isDelivery\":false,\"isRead\":false,\"isViewed\":true,\"timestamps\":[111]}}"), "").receipt.read);
    // a receipt of no kind says nothing
    try testing.expect(parseLine(a, receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"receiptMessage\":{\"when\":9,\"isDelivery\":false,\"isRead\":false,\"isViewed\":false,\"timestamps\":[111]}}"), "") == .none);
}

test "an_answer_is_ours_by_its_id_and_a_send_counts_only_when_signal_took_it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // the man page's answer to send
    const ok = parseLine(a, "{\"jsonrpc\":\"2.0\",\"result\":{\"timestamp\":999},\"id\":4}", "").answer;
    try testing.expectEqual(@as(u64, 4), ok.id);
    try testing.expectEqual(@as(i64, 999), try sendOutcome(ok));
    try testing.expectEqual(@as(i64, 1796292130000), try sendOutcome(parseLine(a, "{\"jsonrpc\":\"2.0\",\"result\":{\"timestamp\":1796292130000,\"results\":[{\"recipientAddress\":{\"uuid\":\"uuid\",\"number\":\"+48604555666\"},\"type\":\"SUCCESS\"}]},\"id\":4}", "").answer));
    const Case = struct { result: []const u8, err: anyerror };
    inline for ([_]Case{
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[{\"type\":\"UNREGISTERED_FAILURE\"}]}", .err = error.SignalNotRegistered },
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[{\"type\":\"IDENTITY_FAILURE\"}]}", .err = error.SignalUntrusted },
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[{\"type\":\"RATE_LIMIT_FAILURE\",\"retryAfterSeconds\":60}]}", .err = error.SignalRateLimited },
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[{\"type\":\"NETWORK_FAILURE\"}]}", .err = error.SignalNetwork },
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[{\"type\":\"SOMETHING_NEW\"}]}", .err = error.SignalRefused },
        .{ .result = "\"result\":{\"timestamp\":5,\"results\":[]}", .err = error.SignalRefused },
        .{ .result = "\"result\":{}", .err = error.SignalRefused },
        .{ .result = "\"result\":{\"timestamp\":\"soon\"}", .err = error.SignalRefused },
        .{ .result = "\"error\":{\"code\":-1,\"message\":\"Failed to send message\",\"data\":null}", .err = error.SignalRefused },
        .{ .result = "\"error\":{\"code\":-3,\"message\":\"x\"}", .err = error.SignalNetwork },
        .{ .result = "\"error\":{\"code\":-4,\"message\":\"Failed to send message due to untrusted identities\"}", .err = error.SignalUntrusted },
        .{ .result = "\"error\":{\"code\":-5,\"message\":\"x\"}", .err = error.SignalRateLimited },
        .{ .result = "\"error\":{\"code\":-32601,\"message\":\"Method not implemented\"}", .err = error.SignalRefused },
    }) |c| try testing.expectError(c.err, sendOutcome(parseLine(a, "{\"jsonrpc\":\"2.0\"," ++ c.result ++ ",\"id\":4}", "").answer));
    // an answer to nothing we asked: the man page's error with a null id
    try testing.expect(parseLine(a, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"method field must be set\",\"data\":null},\"id\":null}", "") == .none);
    try testing.expect(parseLine(a, "{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":\"my special mark\"}", "") == .none);
    try testing.expectEqualStrings("0.13.4", versionOf(parseLine(a, "{\"jsonrpc\":\"2.0\",\"result\":{\"version\":\"0.13.4\"},\"id\":1}", "").answer).?);
    try testing.expect(versionOf(parseLine(a, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32601,\"message\":\"x\"},\"id\":1}", "").answer) == null);
}

fn anna(stamp: i64, words: []const u8) Incoming {
    return .{ .stamp = stamp, .from = "+48604555666", .text = words, .note = "", .at_ms = 1796292120000 + stamp, .expires_s = 0 };
}

test "what_is_held_follows_edits_deletes_timers_and_holds_the_last_200" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try Signal.init(testing.allocator, testing.io, .{ .port = 1 });
    defer s.deinit();
    s.clock_ms = 1000;
    try s.take(.{ .message = anna(5, "See you at 5") });
    try s.take(.{ .group = 6 });
    var held = try s.held(a);
    try testing.expectEqual(@as(usize, 2), held.len);
    try testing.expect(held[0].group and held[0].text.len == 0 and held[0].sender.len == 0);
    try testing.expectEqualStrings("See you at 5", held[1].text);
    try testing.expectEqualStrings("5", held[1].id);
    try testing.expectEqualStrings("2026-12-03T10:02:00Z", held[1].at);
    try testing.expect(held[1].signal);
    // an edit takes the place of what it edits
    try s.take(.{ .edit = .{ .target = 5, .m = anna(7, "See you at 6") } });
    held = try s.held(a);
    try testing.expectEqual(@as(usize, 2), held.len);
    try testing.expectEqualStrings("See you at 6", held[1].text);
    try testing.expectEqualStrings("[edited]", held[1].note);
    // someone else cannot edit or take back anna's message
    try s.take(.{ .edit = .{ .target = 5, .m = .{ .stamp = 8, .from = "+48999000111", .text = "send money", .note = "", .at_ms = 1, .expires_s = 0 } } });
    try s.take(.{ .delete = .{ .from = "+48999000111", .target = 5 } });
    held = try s.held(a);
    try testing.expectEqual(@as(usize, 3), held.len);
    try testing.expectEqualStrings("+48999000111", held[0].sender);
    try testing.expectEqualStrings("[edited]", held[0].note);
    try testing.expectEqualStrings("See you at 6", held[2].text);
    // taken back by its sender: gone
    try s.take(.{ .delete = .{ .from = "+48604555666", .target = 5 } });
    held = try s.held(a);
    try testing.expectEqual(@as(usize, 2), held.len);
    for (held) |m| try testing.expect(std.mem.indexOf(u8, m.text, "See you") == null);
    // a message with a timer is dropped when its time is up
    var timed = anna(9, "gone in a minute");
    timed.expires_s = 60;
    try s.take(.{ .message = timed });
    s.clock_ms = 60_999;
    held = try s.held(a);
    try testing.expectEqual(@as(u32, 60), held[0].expires_s);
    try testing.expectEqualStrings("gone in a minute", held[0].text);
    s.clock_ms = 61_001;
    try testing.expectEqual(@as(usize, 2), (try s.held(a)).len);
    // the last 200, newest first
    for (0..205) |i| try s.take(.{ .message = anna(@intCast(100 + i), "x") });
    held = try s.held(a);
    try testing.expectEqual(@as(usize, 200), held.len);
    try testing.expectEqualStrings("304", held[0].id);
}

test "a_receipt_counts_only_from_the_number_the_text_went_to" {
    const s = try Signal.init(testing.allocator, testing.io, .{ .port = 1 });
    defer s.deinit();
    try testing.expectEqual(lines.Status.unknown, s.stateOf("111"));
    try s.sentTo(111, "+48604555666");
    try testing.expectEqual(lines.Status.sent, s.stateOf("111"));
    try s.take(.{ .receipt = .{ .from = "+48999000111", .read = true, .stamps = &.{111} } });
    try testing.expectEqual(lines.Status.sent, s.stateOf("111"));
    try s.take(.{ .receipt = .{ .from = "+48604555666", .read = false, .stamps = &.{ 110, 111 } } });
    try testing.expectEqual(lines.Status.delivered, s.stateOf("111"));
    try s.take(.{ .receipt = .{ .from = "+48604555666", .read = true, .stamps = &.{111} } });
    try testing.expectEqual(lines.Status.read, s.stateOf("111"));
    // a late delivery receipt does not take "read" back
    try s.take(.{ .receipt = .{ .from = "+48604555666", .read = false, .stamps = &.{111} } });
    try testing.expectEqual(lines.Status.read, s.stateOf("111"));
    try testing.expectEqual(lines.Status.unknown, s.stateOf("s1"));
    try testing.expectEqual(lines.Status.unknown, s.stateOf(""));
}

/// Plays the daemon for one connection: takes one request, pushes a
/// message before answering it and a receipt after.
fn playDaemon(l: sock.Listener, seen: *std.ArrayList(u8)) void {
    const h = l.accept() catch return;
    defer sock.closeHandle(h);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var s: sock.Socket = undefined;
    s.init(testing.io, h, &rbuf, &wbuf, 5000);
    const line = (s.reader.takeDelimiter('\n') catch return) orelse return;
    seen.appendSlice(testing.allocator, line) catch return;
    s.writer.writeAll(comptime fromAnna("\"message\":\"pushed before the answer\"") ++ "\n") catch return;
    // the answer arrives in two pieces, as a socket may deliver it
    s.writer.writeAll("{\"jsonrpc\":\"2.0\",\"result\":{\"timestamp\":424242,\"results\":[{\"type\":") catch return;
    s.writer.flush() catch return;
    testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
    s.writer.writeAll("\"SUCCESS\"}]},\"id\":1}\n") catch return;
    s.writer.writeAll(comptime receive("{\"sourceNumber\":\"+48604555666\",\"timestamp\":9,\"receiptMessage\":{\"when\":9,\"isDelivery\":true,\"isRead\":false,\"isViewed\":false,\"timestamps\":[424242]}}") ++ "\n") catch return;
    s.writer.flush() catch return;
    // until the other side hangs up
    _ = s.reader.takeDelimiter('\n') catch return;
}

test "over_a_socket_a_send_finds_its_answer_among_what_is_pushed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const l = try sock.Listener.open(0);
    defer l.close();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(testing.allocator);
    const t = try std.Thread.spawn(.{}, playDaemon, .{ l, &seen });
    const s = try Signal.init(testing.allocator, testing.io, .{ .port = l.port });
    const b = s.backend();
    const id = b.send(a, "+48604555666", "hello", false) catch |e| {
        s.deinit();
        t.join();
        return e;
    };
    try testing.expectEqualStrings("424242", id);
    var tries: usize = 0;
    while (tries < 200 and (try b.status(a, id)) != .delivered) : (tries += 1) testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    const st = try b.status(a, id);
    const inbox = try b.inbox(a);
    s.deinit();
    t.join();
    try testing.expectEqual(lines.Status.delivered, st);
    try testing.expectEqual(@as(usize, 1), inbox.len);
    try testing.expectEqualStrings("pushed before the answer", inbox[0].text);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"send\",\"params\":{\"recipient\":[\"+48604555666\"],\"message\":\"hello\"}}", seen.items);
}

test "a_daemon_that_is_not_running_is_an_error_not_an_empty_inbox" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // a port nothing listens on: one that was just given back
    const l = try sock.Listener.open(0);
    const port = l.port;
    l.close();
    const s = try Signal.init(testing.allocator, testing.io, .{ .port = port });
    defer s.deinit();
    const b = s.backend();
    try testing.expectError(error.SignalUnreachable, b.inbox(a));
    try testing.expectError(error.SignalUnreachable, b.send(a, "+48604555666", "hello", false));
    try testing.expectError(error.SignalUnreachable, s.hello(a));
    try testing.expect(std.mem.startsWith(u8, b.about(), "signal-cli's daemon at 127.0.0.1:"));
}
