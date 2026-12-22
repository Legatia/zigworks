//! The node: who is here, what was said, and the set-up of calls. No
//! network and no files in this file; web.zig brings the phones, store.zig
//! keeps what is to outlive a restart.
//!
//! Everything has one running number, `seq`. A phone asks for what is newer
//! than the last number it saw, and waits when there is nothing.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_people = 250;
/// Bytes of a name, a text, and one step of a call's set-up.
pub const max_name = 40;
pub const max_text = 1000;
pub const max_signal = 16 * 1024;
pub const max_messages = 2000;
/// Steps of calls kept for a phone that hasn't fetched them; and how long.
pub const max_signals = 256;
const signal_ms = 45_000;
/// Posts one person may make in `rate_ms`.
const rate_posts = 40;
const rate_ms = 10_000;
/// A phone that hasn't asked for this long is taken for gone.
pub const here_ms = 40_000;
pub const everyone: u32 = 0;

pub const State = enum { none, ok, help };

pub const Person = struct {
    id: u32,
    name: []const u8,
    /// Of the secret the phone keeps: SHA-256, never the secret.
    token: [32]u8,
    state: State = .none,
    /// When the state was given; 0: not since the last question to all.
    state_ms: i64 = 0,
    /// When the phone last asked; not kept over a restart.
    seen_ms: i64 = 0,
    /// Its page can make calls (a secure page with a microphone).
    calls: bool = false,
    posts: u32 = 0,
    posts_from_ms: i64 = 0,
    /// The number the phone gave its last text: the same one again is that
    /// text sent once more, because the answer got lost.
    last_nonce: u64 = 0,
    /// The last change of this row that the others are to see.
    seq: u64 = 0,
    was_here: bool = false,
};

pub const Message = struct { seq: u64, from: u32, to: u32, at_ms: i64, text: []const u8 };

/// One step of a call's set-up, for one phone: what the browsers need to
/// find each other. The node hands it on and reads none of it.
const Signal = struct { seq: u64, from: u32, to: u32, at_ms: i64, data: []const u8 };

pub const Error = error{ Again, BadName, Full, TooLong, Empty, NoOne, TooFast, OutOfMemory };

pub const Joined = struct { id: u32, name: []const u8 };

pub const Node = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    people: std.ArrayList(Person) = .empty,
    messages: std.ArrayList(Message) = .empty,
    signals: std.ArrayList(Signal) = .empty,
    next_id: u32 = 1,
    seq: u64 = 0,
    /// `seq`, for those who wait without the lock.
    newest: std.atomic.Value(u64) = .init(0),
    /// "Are you OK?" to all: when it was asked, and by whom (0: never).
    asked_ms: i64 = 0,
    asked_by: u32 = 0,
    asked_seq: u64 = 0,
    /// Another one at each start: a phone's number from an earlier start
    /// means nothing now.
    epoch: u32 = 0,

    pub fn init(gpa: Allocator, io: Io) Node {
        var e: [4]u8 = undefined;
        io.random(&e);
        return .{ .gpa = gpa, .io = io, .epoch = std.mem.readInt(u32, &e, .little) | 1 };
    }

    pub fn deinit(n: *Node) void {
        for (n.people.items) |p| n.gpa.free(p.name);
        for (n.messages.items) |m| n.gpa.free(m.text);
        for (n.signals.items) |s| n.gpa.free(s.data);
        n.people.deinit(n.gpa);
        n.messages.deinit(n.gpa);
        n.signals.deinit(n.gpa);
    }

    fn bump(n: *Node) u64 {
        n.seq += 1;
        n.newest.store(n.seq, .release);
        return n.seq;
    }

    fn byId(n: *Node, id: u32) ?*Person {
        for (n.people.items) |*p| if (p.id == id) return p;
        return null;
    }

    fn byToken(n: *Node, token: []const u8) ?*Person {
        var h: [32]u8 = undefined;
        Sha256.hash(token, &h, .{});
        for (n.people.items) |*p| if (std.crypto.timing_safe.eql([32]u8, p.token, h)) return p;
        return null;
    }

    /// Someone new, under the name they gave; "Anna 2" when there is an Anna.
    pub fn join(n: *Node, name_in: []const u8, token: []const u8, now: i64) Error!Joined {
        const name = try cleanName(name_in);
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        if (n.people.items.len >= max_people and !n.dropLongestGone()) return error.Full;
        var buf: [max_name + 8]u8 = undefined;
        var own: []const u8 = name;
        var k: u32 = 2;
        while (n.taken(own)) : (k += 1) own = std.fmt.bufPrint(&buf, "{s} {d}", .{ name, k }) catch return error.BadName;
        var p: Person = .{ .id = n.next_id, .name = try n.gpa.dupe(u8, own), .token = undefined, .seen_ms = now, .was_here = true };
        errdefer n.gpa.free(p.name);
        Sha256.hash(token, &p.token, .{});
        p.seq = n.seq + 1;
        try n.people.append(n.gpa, p);
        n.next_id += 1;
        _ = n.bump();
        return .{ .id = p.id, .name = p.name };
    }

    /// Room for someone new: the person gone for longest is forgotten. Their
    /// texts stay, and their phone gives its name again. False: all are here.
    fn dropLongestGone(n: *Node) bool {
        var at: ?usize = null;
        for (n.people.items, 0..) |p, i| {
            if (p.was_here or p.state == .help) continue;
            if (at == null or p.seen_ms < n.people.items[at.?].seen_ms) at = i;
        }
        const gone = n.people.orderedRemove(at orelse return false);
        n.gpa.free(gone.name);
        return true;
    }

    fn taken(n: *Node, name: []const u8) bool {
        for (n.people.items) |p| if (std.ascii.eqlIgnoreCase(p.name, name)) return true;
        return false;
    }

    /// The person a phone's secret belongs to, seen now.
    pub fn who(n: *Node, token: []const u8, now: i64, calls: ?bool) ?u32 {
        if (token.len == 0) return null;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byToken(token) orelse return null;
        p.seen_ms = now;
        var changed = !p.was_here;
        p.was_here = true;
        if (calls) |c| if (c != p.calls) {
            p.calls = c;
            changed = true;
        };
        if (changed) p.seq = n.bump();
        return p.id;
    }

    fn mayPost(n: *Node, p: *Person, now: i64) Error!void {
        _ = n;
        if (now - p.posts_from_ms > rate_ms or now < p.posts_from_ms) {
            p.posts_from_ms = now;
            p.posts = 0;
        }
        if (p.posts >= rate_posts) return error.TooFast;
        p.posts += 1;
    }

    /// A text to everyone (`to` 0) or to one person. What was kept is given
    /// back, for the store.
    pub fn say(n: *Node, from: u32, to: u32, text_in: []const u8, nonce: u64, now: i64) Error!Message {
        const text = std.mem.trim(u8, text_in, " \t\r\n");
        if (text.len == 0) return error.Empty;
        if (text.len > max_text) return error.TooLong;
        if (!std.unicode.utf8ValidateSlice(text)) return error.Empty;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byId(from) orelse return error.NoOne;
        if (to != everyone and (to == from or n.byId(to) == null)) return error.NoOne;
        if (nonce != 0 and nonce == p.last_nonce) return error.Again;
        try n.mayPost(p, now);
        const kept = try n.gpa.dupe(u8, text);
        errdefer n.gpa.free(kept);
        try n.messages.ensureUnusedCapacity(n.gpa, 1);
        if (n.messages.items.len >= max_messages) n.gpa.free(n.messages.orderedRemove(0).text);
        const m: Message = .{ .seq = n.bump(), .from = from, .to = to, .at_ms = now, .text = kept };
        n.messages.appendAssumeCapacity(m);
        p.last_nonce = nonce;
        return m;
    }

    /// "I'm OK" or "I need help", for all to see.
    pub fn setState(n: *Node, id: u32, state: State, now: i64) Error!void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byId(id) orelse return error.NoOne;
        try n.mayPost(p, now);
        p.state = state;
        p.state_ms = now;
        p.seq = n.bump();
    }

    /// "Are you OK?" to all: every earlier answer is taken back, but for a
    /// call for help, which stands until its own person changes it.
    pub fn askAll(n: *Node, by: u32, now: i64) Error!void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const asker = n.byId(by) orelse return error.NoOne;
        try n.mayPost(asker, now);
        n.asked_ms = now;
        n.asked_by = by;
        const s = n.bump();
        n.asked_seq = s;
        for (n.people.items) |*p| {
            if (p.state != .ok) continue;
            p.state = .none;
            p.state_ms = 0;
            p.seq = s;
        }
    }

    /// A step of a call's set-up, handed on.
    pub fn signal(n: *Node, from: u32, to: u32, data: []const u8, now: i64) Error!void {
        if (data.len == 0) return error.Empty;
        if (data.len > max_signal) return error.TooLong;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        if (n.byId(from) == null or to == from or n.byId(to) == null) return error.NoOne;
        n.dropOldSignals(now);
        if (n.signals.items.len >= max_signals) return error.TooFast;
        const kept = try n.gpa.dupe(u8, data);
        errdefer n.gpa.free(kept);
        try n.signals.append(n.gpa, .{ .seq = n.seq + 1, .from = from, .to = to, .at_ms = now, .data = kept });
        _ = n.bump();
    }

    fn dropOldSignals(n: *Node, now: i64) void {
        var i: usize = 0;
        while (i < n.signals.items.len) {
            if (now - n.signals.items[i].at_ms > signal_ms) n.gpa.free(n.signals.orderedRemove(i).data) else i += 1;
        }
    }

    /// Those who stopped asking are shown as gone.
    pub fn sweep(n: *Node, now: i64) void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        n.dropOldSignals(now);
        for (n.people.items) |*p| if (p.was_here and now - p.seen_ms > here_ms) {
            p.was_here = false;
            p.calls = false;
            p.seq = n.bump();
        };
    }

    /// What is new for `id` since `after`, as JSON; null when nothing is.
    /// Texts between two others are never in it.
    pub fn news(n: *Node, a: Allocator, id: u32, after_in: u64, now: i64) !?[]const u8 {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        // a number from before a restart that kept less: all again
        const after = if (after_in > n.seq) 0 else after_in;
        var any = after == 0 or n.asked_seq > after;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{{\"epoch\":{d},\"seq\":{d},\"now\":{d},\"me\":{d},\"asked\":{{\"at\":{d},\"by\":{d}}},\"people\":[", .{ n.epoch, n.seq, now, id, n.asked_ms, n.asked_by });
        var first = true;
        for (n.people.items) |p| {
            if (p.seq <= after and after != 0) continue;
            any = true;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"id\":{d},\"name\":", .{p.id});
            try jsonString(&out, a, p.name);
            try out.print(a, ",\"here\":{},\"calls\":{},\"state\":\"{t}\",\"state_at\":{d}}}", .{ p.was_here, p.calls, p.state, p.state_ms });
        }
        try out.appendSlice(a, "],\"messages\":[");
        first = true;
        for (n.messages.items) |m| {
            if (m.seq <= after) continue;
            if (m.to != everyone and m.to != id and m.from != id) continue;
            any = true;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"seq\":{d},\"from\":{d},\"to\":{d},\"at\":{d},\"text\":", .{ m.seq, m.from, m.to, m.at_ms });
            try jsonString(&out, a, m.text);
            try out.append(a, '}');
        }
        try out.appendSlice(a, "],\"signals\":[");
        first = true;
        for (n.signals.items) |s| {
            if (s.seq <= after or s.to != id or now - s.at_ms > signal_ms) continue;
            any = true;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"seq\":{d},\"from\":{d},\"data\":", .{ s.seq, s.from });
            try jsonString(&out, a, s.data);
            try out.append(a, '}');
        }
        try out.appendSlice(a, "]}");
        return if (any) out.items else null;
    }

    /// Puts back a person or a text the store kept.
    pub fn restorePerson(n: *Node, id: u32, name: []const u8, token: [32]u8) !void {
        if (n.people.items.len >= max_people or n.byId(id) != null) return;
        const kept = try n.gpa.dupe(u8, name);
        errdefer n.gpa.free(kept);
        try n.people.append(n.gpa, .{ .id = id, .name = kept, .token = token, .seq = n.seq + 1 });
        _ = n.bump();
        n.next_id = @max(n.next_id, id + 1);
    }

    pub fn restoreMessage(n: *Node, from: u32, to: u32, at_ms: i64, text: []const u8) !void {
        if (n.messages.items.len >= max_messages) n.gpa.free(n.messages.orderedRemove(0).text);
        const kept = try n.gpa.dupe(u8, text);
        errdefer n.gpa.free(kept);
        try n.messages.append(n.gpa, .{ .seq = n.seq + 1, .from = from, .to = to, .at_ms = at_ms, .text = kept });
        _ = n.bump();
    }

    /// How many are here now.
    pub fn count(n: *Node) usize {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        var c: usize = 0;
        for (n.people.items) |p| c += @intFromBool(p.was_here);
        return c;
    }
};

/// A name as shown: one line, no control characters, at most `max_name` bytes.
fn cleanName(in: []const u8) Error![]const u8 {
    const name = std.mem.trim(u8, in, " \t\r\n");
    if (name.len == 0 or name.len > max_name or !std.unicode.utf8ValidateSlice(name)) return error.BadName;
    for (name) |c| if (c < 0x20 or c == 0x7f) return error.BadName;
    return name;
}

pub fn jsonString(out: *std.ArrayList(u8), a: Allocator, s: []const u8) !void {
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0...8, 11, 12, 14...0x1f, 0x7f => try out.print(a, "\\u{x:0>4}", .{c}),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
}

// ---- tests ----

const t = std.testing;

fn has(hay: ?[]const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay orelse return false, needle) != null;
}

fn xs(comptime n: usize) *const [n]u8 {
    return &struct {
        const s: [n]u8 = @splat('x');
    }.s;
}

const Fix = struct {
    n: Node,
    arena: std.heap.ArenaAllocator,
    fn init() Fix {
        return .{ .n = .init(t.allocator, t.io), .arena = .init(t.allocator) };
    }
    fn deinit(f: *Fix) void {
        f.n.deinit();
        f.arena.deinit();
    }
    fn news(f: *Fix, id: u32, after: u64, now: i64) !?[]const u8 {
        return f.n.news(f.arena.allocator(), id, after, now);
    }
};

test "people join by name, and a second of the same name is told apart" {
    var f = Fix.init();
    defer f.deinit();
    const anna = try f.n.join("  Anna ", "secret-a", 1000);
    try t.expectEqualStrings("Anna", anna.name);
    try t.expectEqualStrings("anna 2", (try f.n.join("anna", "secret-b", 1000)).name);
    try t.expectEqual(anna.id, f.n.who("secret-a", 2000, null).?);
    try t.expect(f.n.who("secret-x", 2000, null) == null and f.n.who("", 2000, null) == null);
    for ([_][]const u8{ "", "   ", "a\nb", xs(max_name + 1), "\xff\xfe" }) |bad| try t.expectError(error.BadName, f.n.join(bad, "s", 1));
    // the secret itself is nowhere in what the others get
    try t.expect(!has(try f.news(anna.id, 0, 2000), "secret"));
}

test "a text to all is seen by all, one to a person by the two of them only" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1)).id;
    const b = (try f.n.join("Marek", "b", 1)).id;
    const c = (try f.n.join("Ola", "c", 1)).id;
    _ = try f.n.say(a, everyone, "Is anyone here?", 0, 2);
    _ = try f.n.say(a, b, "Zażółć \"gęślą\"", 0, 3);
    try t.expect(has(try f.news(c, 0, 4), "Is anyone here?") and !has(try f.news(c, 0, 4), "Za"));
    try t.expect(has(try f.news(b, 0, 4), "Zażółć \\\"gęślą\\\"") and has(try f.news(a, 0, 4), "gęślą"));
    try t.expectError(error.Empty, f.n.say(a, everyone, "  \n", 0, 5));
    try t.expectError(error.TooLong, f.n.say(a, everyone, xs(max_text + 1), 0, 5));
    try t.expectError(error.NoOne, f.n.say(a, 99, "hello", 0, 5));
    try t.expectError(error.NoOne, f.n.say(a, a, "hello", 0, 5));
    // sent twice because the answer got lost: there once
    _ = try f.n.say(a, everyone, "once", 77, 6);
    try t.expectError(error.Again, f.n.say(a, everyone, "once", 77, 7));
    _ = try f.n.say(a, everyone, "twice", 78, 8);
}

test "only what is new comes, and nothing is null" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1)).id;
    const b = (try f.n.join("Marek", "b", 1)).id;
    const c = (try f.n.join("Ola", "c", 1)).id;
    const at = f.n.seq;
    try t.expect(try f.news(b, at, 2) == null);
    _ = try f.n.say(a, b, "one", 0, 3);
    // Ola isn't told, and her number still moves on with the next thing
    try t.expect(try f.news(c, at, 4) == null);
    const got = (try f.news(b, at, 4)).?;
    try t.expect(has(got, "\"text\":\"one\"") and has(got, "\"people\":[]"));
    // a number this node never gave (it kept less): everything again
    try t.expect(has(try f.news(b, 10_000, 4), "\"name\":\"Anna\""));
}

test "are you ok: answers are taken back, a call for help stays" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1)).id;
    const b = (try f.n.join("Marek", "b", 1)).id;
    try f.n.setState(a, .ok, 10);
    try f.n.setState(b, .help, 11);
    try f.n.askAll(a, 12);
    const got = try f.news(a, 0, 13);
    try t.expect(has(got, "\"name\":\"Anna\",\"here\":true,\"calls\":false,\"state\":\"none\""));
    try t.expect(has(got, "\"name\":\"Marek\",\"here\":true,\"calls\":false,\"state\":\"help\""));
    try t.expect(has(got, "\"asked\":{\"at\":12,\"by\":1}"));
    // the question alone wakes those who wait
    const at = f.n.seq;
    try f.n.askAll(a, 14);
    try t.expect(has(try f.news(b, at, 15), "\"at\":14"));
}

test "a call's steps reach the one they are for, once, and grow old" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1)).id;
    const b = (try f.n.join("Marek", "b", 1)).id;
    const c = (try f.n.join("Ola", "c", 1)).id;
    const at = f.n.seq;
    try f.n.signal(a, b, "{\"kind\":\"offer\"}", 100);
    try t.expect(has(try f.news(b, at, 101), "{\\\"kind\\\":\\\"offer\\\"}"));
    try t.expect(try f.news(c, at, 101) == null);
    try t.expect(try f.news(b, f.n.seq, 101) == null);
    try t.expect(try f.news(b, at, 100 + signal_ms + 1) == null);
    try t.expectError(error.TooLong, f.n.signal(a, b, xs(max_signal + 1), 102));
    try t.expectError(error.NoOne, f.n.signal(a, a, "x", 102));
}

test "a phone that stops asking is shown as gone, and as back" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1000)).id;
    _ = try f.n.join("Marek", "b", 1000);
    _ = f.n.who("a", 1000 + here_ms, true);
    const at = f.n.seq;
    f.n.sweep(1000 + here_ms + 1);
    try t.expect(has(try f.news(a, at, 1), "\"name\":\"Marek\",\"here\":false"));
    try t.expectEqual(1, f.n.count());
    _ = f.n.who("b", 200_000, true);
    try t.expect(has(try f.news(a, f.n.seq - 1, 1), "\"name\":\"Marek\",\"here\":true,\"calls\":true"));
}

test "when the list is full, who is gone for longest makes room" {
    var f = Fix.init();
    defer f.deinit();
    var name: [16]u8 = undefined;
    var secret: [16]u8 = undefined;
    for (0..max_people) |i| _ = try f.n.join(try std.fmt.bufPrint(&name, "p{d}", .{i}), try std.fmt.bufPrint(&secret, "s{d}", .{i}), 1000);
    try t.expectError(error.Full, f.n.join("Late", "late", 2000));
    // all but p3 and p7 ask again; p7 was here later than p3
    for (0..max_people) |i| if (i != 3) {
        _ = f.n.who(try std.fmt.bufPrint(&secret, "s{d}", .{i}), if (i == 7) 5000 else 90_000, null);
    };
    f.n.sweep(91_000);
    _ = try f.n.join("Late", "late", 91_000);
    try t.expect(f.n.who("s3", 92_000, null) == null and f.n.who("s7", 92_000, null) != null);
    try t.expectEqual(max_people, f.n.people.items.len);
}

test "one phone can't flood the others" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", 1)).id;
    for (0..rate_posts) |_| _ = try f.n.say(a, everyone, "x", 0, 100);
    try t.expectError(error.TooFast, f.n.say(a, everyone, "x", 0, 101));
    _ = try f.n.say(a, everyone, "x", 0, 101 + rate_ms);
}
