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
/// The people one address may have in the list: a phone has one or two, and
/// one that takes name after name keeps nobody else out.
pub const max_people_one = 8;
/// Steps of calls from one address kept for those who haven't fetched them,
/// their bytes, and how long.
const max_signals_one = 128;
const max_signal_bytes_one = 128 * 1024;
const signal_ms = 45_000;
/// Bytes of texts and steps in one answer; what is left over comes with the
/// next.
pub const max_answer = 128 * 1024;
/// Posts one address may make at once; as many are free again after
/// `rate_ms`, one by one.
const rate_posts = 40;
const rate_ms = 10_000;
/// "Are you OK?" asked again this soon is the same question still: asked
/// anew, it would take back the answers that have just come.
const ask_again_ms = 60_000;
/// A phone that hasn't asked for this long is taken for gone.
pub const here_ms = 40_000;
pub const everyone: u32 = 0;

/// The address a phone's connection comes from.
pub const From = [16]u8;

pub const State = enum { none, ok, help };

pub const Person = struct {
    id: u32,
    name: []const u8,
    /// Of the secret the phone keeps: SHA-256, never the secret.
    token: [32]u8,
    state: State = .none,
    /// When the state was given; 0: not since the last question to all.
    state_ms: i64 = 0,
    /// When a call for help was tapped, which may be before it came in.
    tapped_ms: i64 = 0,
    /// When the phone last asked, and from where; not kept over a restart
    /// (null: it hasn't asked since).
    seen_ms: i64 = 0,
    from: ?From = null,
    /// Its page can make calls (a secure page with a microphone).
    calls: bool = false,
    /// When all that was posted under this name is paid for.
    posts_until_ms: i64 = 0,
    /// The state couldn't be written down: the next tap tries that again.
    unkept: bool = false,
    /// The last change of this row that the others are to see.
    seq: u64 = 0,
    was_here: bool = false,

    fn isAt(p: *const Person, from: From) bool {
        return if (p.from) |f| std.mem.eql(u8, &f, &from) else false;
    }
};

/// `nonce`: the number its writer's phone gave it (0: none). The same one
/// again is that text sent once more, because the answer got lost, or by
/// another tab that holds the same ones.
pub const Message = struct { seq: u64, from: u32, to: u32, at_ms: i64, text: []const u8, nonce: u64 = 0 };

/// One step of a call's set-up, for one phone: what the browsers need to
/// find each other. The node hands it on and reads none of it.
const Signal = struct { seq: u64, from: u32, to: u32, at_ms: i64, data: []const u8, address: ?From };

pub const Error = error{ Again, Old, BadName, BadText, Full, TooLong, Empty, NoOne, TooFast, OutOfMemory };

/// A person's number and a copy of their name.
pub const Joined = struct {
    id: u32,
    buf: [max_name + 8]u8,
    len: usize,
    /// Who was forgotten to make room; 0: nobody.
    forgot: u32 = 0,

    pub fn name(j: *const Joined) []const u8 {
        return j.buf[0..j.len];
    }

    fn of(p: *const Person) Joined {
        var j: Joined = .{ .id = p.id, .buf = undefined, .len = @min(p.name.len, max_name + 8) };
        @memcpy(j.buf[0..j.len], p.name[0..j.len]);
        return j;
    }
};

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
    /// The time of day at the start, less what the clock of `time` had then.
    clock_ms: i64,
    /// "Are you OK?" to all: when it was asked, and by whom (0: nobody has
    /// since the start, and the time is the start's, if it ever was).
    asked_ms: i64 = 0,
    asked_by: u32 = 0,
    asked_seq: u64 = 0,
    /// Another one at each start: a phone's number from an earlier start
    /// means nothing now.
    epoch: u32 = 0,
    /// The node's own number, which the store keeps: a text waiting on a
    /// phone was meant for the people of one node.
    lasting: u64 = 0,

    pub fn init(gpa: Allocator, io: Io) Node {
        var e: [12]u8 = undefined;
        io.random(&e);
        const clock_ms = Io.Clock.real.now(io).toMilliseconds() - Io.Clock.boot.now(io).toMilliseconds();
        return .{ .gpa = gpa, .io = io, .clock_ms = clock_ms, .epoch = std.mem.readInt(u32, e[0..4], .little) | 1, .lasting = std.mem.readInt(u64, e[4..12], .little) };
    }

    pub fn deinit(n: *Node) void {
        for (n.people.items) |p| n.gpa.free(p.name);
        for (n.messages.items) |m| n.gpa.free(m.text);
        for (n.signals.items) |s| n.gpa.free(s.data);
        n.people.deinit(n.gpa);
        n.messages.deinit(n.gpa);
        n.signals.deinit(n.gpa);
    }

    /// The time all of this goes by: the time of day at the start, counted on
    /// by a clock that nobody sets. A Pi without a clock battery is put right
    /// at some moment later, and what was tapped before a question would seem
    /// to come after it. The page goes by this time too (`now` in the news).
    pub fn time(n: *const Node) i64 {
        return n.clock_ms + Io.Clock.boot.now(n.io).toMilliseconds();
    }

    /// Nobody knows for how long the node was off, and its clock may be behind
    /// what was kept. Time goes on from there, and only what is tapped from
    /// now on answers a question from before.
    pub fn started(n: *Node) void {
        var last = n.asked_ms;
        for (n.messages.items) |m| last = @max(last, m.at_ms);
        for (n.people.items) |p| last = @max(last, p.state_ms);
        n.clock_ms += @max(0, last + 1 - n.time());
        if (n.asked_ms != 0) n.asked_ms = n.time();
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
    pub fn join(n: *Node, name_in: []const u8, token: []const u8, from: From, now: i64) Error!Joined {
        const name = try cleanName(name_in);
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        var held: usize = 0;
        for (n.people.items) |*p| held += @intFromBool(p.isAt(from));
        var forgot: u32 = 0;
        if (held >= max_people_one) {
            forgot = n.dropLongestGone(from) orelse return error.Full;
        } else if (n.people.items.len >= max_people) {
            forgot = n.dropLongestGone(null) orelse return error.Full;
        }
        var buf: [max_name + 8]u8 = undefined;
        var own: []const u8 = name;
        var k: u32 = 2;
        while (n.taken(own)) : (k += 1) own = std.fmt.bufPrint(&buf, "{s} {d}", .{ name, k }) catch return error.BadName;
        var p: Person = .{ .id = n.next_id, .name = try n.gpa.dupe(u8, own), .token = undefined, .seen_ms = now, .from = from, .was_here = true };
        errdefer n.gpa.free(p.name);
        Sha256.hash(token, &p.token, .{});
        p.seq = n.seq + 1;
        try n.people.append(n.gpa, p);
        n.next_id += 1;
        _ = n.bump();
        var j: Joined = .of(&p);
        j.forgot = forgot;
        return j;
    }

    /// Room for someone new: the person gone for longest is forgotten (of
    /// those at one address, or of all). Their texts stay, and their phone
    /// gives its name again. One who called for help goes only when nobody
    /// else can and more than half of the room is such calls (see `lastCall`):
    /// or a few false ones would keep everybody out for good. Null: all are
    /// here.
    fn dropLongestGone(n: *Node, of: ?From) ?u32 {
        var at: ?usize = null;
        var calls: usize = 0;
        for (n.people.items, 0..) |*p, i| {
            if (p.was_here) continue;
            if (of) |f| if (!p.isAt(f)) continue;
            if (p.state == .help) calls += 1 else if (at == null or p.seen_ms < n.people.items[at.?].seen_ms) at = i;
        }
        const most: usize = if (of == null) max_people / 2 else max_people_one / 2;
        if (at == null and calls > most) at = n.lastCall(of);
        const gone = n.people.orderedRemove(at orelse return null);
        n.gpa.free(gone.name);
        return gone.id;
    }

    /// Of the calls for help by people who are gone, the one to go first: at
    /// the address with the most of them, the last one made. So nobody whose
    /// battery ran out is pushed out by names that call after them.
    fn lastCall(n: *Node, of: ?From) ?usize {
        var last: ?usize = null;
        var most: usize = 0;
        for (n.people.items, 0..) |*p, i| {
            if (p.was_here or p.state != .help) continue;
            if (of) |f| if (!p.isAt(f)) continue;
            var same: usize = 1;
            if (p.from) |f| for (n.people.items) |*o| {
                same += @intFromBool(o != p and !o.was_here and o.state == .help and o.isAt(f));
            };
            if (same < most) continue;
            // (the later ones have the higher numbers)
            if (same > most or p.state_ms >= n.people.items[last.?].state_ms) last = i;
            most = same;
        }
        return last;
    }

    fn taken(n: *Node, name: []const u8) bool {
        for (n.people.items) |p| if (sameLook(p.name, name)) return true;
        return false;
    }

    /// The person a phone's secret belongs to, seen now.
    pub fn who(n: *Node, token: []const u8, from: From, now: i64, calls: ?bool) ?u32 {
        if (token.len == 0) return null;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byToken(token) orelse return null;
        p.seen_ms = now;
        p.from = from;
        var changed = !p.was_here;
        p.was_here = true;
        if (calls) |c| if (c != p.calls) {
            p.calls = c;
            changed = true;
        };
        if (changed) p.seq = n.bump();
        return p.id;
    }

    /// Whose secret it is, without being seen.
    pub fn nameOf(n: *Node, token: []const u8) ?Joined {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        return .of(n.byToken(token) orelse return null);
    }

    /// Another secret for the person who has `old`: for a phone whose first
    /// one went over the plain page.
    pub fn renew(n: *Node, old: []const u8, new: []const u8, now: i64) Error!Joined {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byToken(old) orelse return error.NoOne;
        // (each one is a line for the store, as a post is)
        try n.mayPost(p, now);
        Sha256.hash(new, &p.token, .{});
        return .of(p);
    }

    /// The old secret again: the new one couldn't be kept.
    pub fn putBack(n: *Node, id: u32, old: []const u8) void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        if (n.byId(id)) |p| Sha256.hash(old, &p.token, .{});
    }

    fn mayPost(n: *Node, p: *Person, now: i64) Error!void {
        // each post takes its share of the time, and all names at one address
        // are in one line (one that ends later than it can is from before the
        // clock was set back)
        const each = rate_ms / rate_posts;
        var until = now;
        for (n.people.items) |*o| {
            const same = o == p or if (p.from) |f| o.isAt(f) else false;
            if (same and o.posts_until_ms <= now + rate_ms) until = @max(until, o.posts_until_ms);
        }
        if (until + each > now + rate_ms) return error.TooFast;
        p.posts_until_ms = until + each;
    }

    /// A text to everyone (`to` 0) or to one person. What was kept is given
    /// back, for the store.
    pub fn say(n: *Node, from: u32, to: u32, text_in: []const u8, nonce: u64, now: i64) Error!Message {
        const text = std.mem.trim(u8, text_in, " \t\r\n");
        if (text.len == 0) return error.Empty;
        if (text.len > max_text) return error.TooLong;
        if (!plain(text, true)) return error.BadText;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byId(from) orelse return error.NoOne;
        if (to != everyone and (to == from or n.byId(to) == null)) return error.NoOne;
        if (nonce != 0) for (n.messages.items) |*m| if (m.nonce == nonce and m.from == from) return error.Again;
        try n.mayPost(p, now);
        const kept = try n.gpa.dupe(u8, text);
        errdefer n.gpa.free(kept);
        try n.messages.ensureUnusedCapacity(n.gpa, 1);
        if (n.messages.items.len >= max_messages) n.gpa.free(n.messages.orderedRemove(0).text);
        const m: Message = .{ .seq = n.bump(), .from = from, .to = to, .at_ms = now, .text = kept, .nonce = nonce };
        n.messages.appendAssumeCapacity(m);
        return m;
    }

    /// "I'm OK" or "I need help", for all to see. A call for help is never too
    /// many: another name at the same address may be writing without a pause.
    /// (Each needs the state changed back before, which counts.) Called again
    /// while it stands, it stays the call it was. When it was given, for the
    /// store; null: it has that already.
    /// `ago`: how long the tap waited on the phone. An "I'm OK" from before the
    /// last question to all doesn't answer that (`error.Old`).
    /// `late`: how long ago the phone last tried to send the tap before this
    /// one, if that is less: it may have come in only then (null: as `ago`).
    /// A call for help always counts, and an "I'm OK" from before it doesn't
    /// take it back.
    pub fn setState(n: *Node, id: u32, state: State, now: i64, ago: i64, late: ?i64) Error!?i64 {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byId(id) orelse return error.NoOne;
        const tapped = now -| @max(0, late orelse ago);
        if (state == .help)
            p.tapped_ms = if (p.state == .help) @max(p.tapped_ms, tapped) else tapped
        else if (p.state == .help and tapped < @min(p.tapped_ms, now)) return null;
        const answers = state != .ok or now -| @max(0, ago) >= n.asked_ms;
        if (!answers and p.state != .help) return if (p.state == .ok) null else error.Old;
        // (refused, a call for help that isn't written yet still has to be)
        if (state != .help) try n.mayPost(p, now);
        defer p.unkept = false;
        if (state == .help and p.state == .help) return if (p.unkept) p.state_ms else null;
        p.state = if (answers) state else .none;
        p.state_ms = now;
        p.seq = n.bump();
        return now;
    }

    /// Whether no state stands for `id`: an "I'm OK" that came in and leaves
    /// it so is from before the last question to all, and took back a call for
    /// help alone.
    pub fn stateless(n: *Node, id: u32) bool {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        return if (n.byId(id)) |p| p.state == .none else false;
    }

    pub fn notKept(n: *Node, id: u32) void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        if (n.byId(id)) |p| p.unkept = true;
    }

    /// "Are you OK?" to all: every earlier answer is taken back, but for a
    /// call for help, which stands until its own person changes it. True for
    /// the store: it is a new question.
    pub fn askAll(n: *Node, by: u32, now: i64) Error!bool {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const asker = n.byId(by) orelse return error.NoOne;
        try n.mayPost(asker, now);
        if (n.asked_by != 0 and now - n.asked_ms < ask_again_ms) return false;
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
        return true;
    }

    /// A step of a call's set-up, handed on.
    pub fn signal(n: *Node, from: u32, to: u32, data: []const u8, now: i64) Error!void {
        if (data.len == 0) return error.Empty;
        if (data.len > max_signal) return error.TooLong;
        if (!plain(data, true)) return error.BadText;
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        const p = n.byId(from) orelse return error.NoOne;
        if (to == from or n.byId(to) == null) return error.NoOne;
        n.dropOldSignals(now);
        var steps: usize = 0;
        var bytes: usize = data.len;
        for (n.signals.items) |s| if (s.from == from or if (s.address) |f| p.isAt(f) else false) {
            steps += 1;
            bytes += s.data.len;
        };
        if (steps >= max_signals_one or bytes > max_signal_bytes_one) return error.TooFast;
        const kept = try n.gpa.dupe(u8, data);
        errdefer n.gpa.free(kept);
        try n.signals.append(n.gpa, .{ .seq = n.seq + 1, .from = from, .to = to, .at_ms = now, .data = kept, .address = p.from });
        _ = n.bump();
    }

    fn dropOldSignals(n: *Node, now: i64) void {
        var i: usize = 0;
        while (i < n.signals.items.len) {
            // (the clock was set back: it counts from here)
            n.signals.items[i].at_ms = @min(n.signals.items[i].at_ms, now);
            if (now - n.signals.items[i].at_ms > signal_ms) n.gpa.free(n.signals.orderedRemove(i).data) else i += 1;
        }
    }

    /// Those who stopped asking are shown as gone.
    pub fn sweep(n: *Node, now: i64) void {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        n.dropOldSignals(now);
        for (n.people.items) |*p| {
            p.seen_ms = @min(p.seen_ms, now);
            p.tapped_ms = @min(p.tapped_ms, now);
            if (p.state_ms > now) {
                p.state_ms = now;
                p.seq = n.bump();
            }
            if (!p.was_here or now - p.seen_ms <= here_ms) continue;
            p.was_here = false;
            p.calls = false;
            p.seq = n.bump();
        }
    }

    /// How far one answer to `id` goes: to the end, or as far as `max_answer`
    /// holds the texts and steps in their order. `size` is at least what they
    /// take; 0: there are none.
    fn reach(n: *const Node, id: u32, after: u64, now: i64) struct { upto: u64, size: usize } {
        const texts = n.messages.items;
        const steps = n.signals.items;
        var size: usize = 0;
        var m: usize = 0;
        var s: usize = 0;
        while (true) {
            while (m < texts.len and !textFor(texts[m], id, after)) m += 1;
            while (s < steps.len and !stepFor(steps[s], id, after, now)) s += 1;
            const text = m < texts.len and (s >= steps.len or texts[m].seq < steps[s].seq);
            if (!text and s >= steps.len) return .{ .upto = n.seq, .size = size };
            // (what is escaped in them takes two bytes for one)
            const more = 128 + 2 * (if (text) texts[m].text.len else steps[s].data.len);
            if (size > 0 and size + more > max_answer) return .{ .upto = (if (text) texts[m].seq else steps[s].seq) - 1, .size = size };
            size += more;
            if (text) m += 1 else s += 1;
        }
    }

    fn textFor(m: Message, id: u32, after: u64) bool {
        return m.seq > after and (m.to == everyone or m.to == id or m.from == id);
    }

    fn stepFor(s: Signal, id: u32, after: u64, now: i64) bool {
        return s.seq > after and s.to == id and now - s.at_ms <= signal_ms;
    }

    /// What is new for `id` since `after`, as JSON; null when nothing is.
    /// Texts between two others are never in it. Its "seq" is what to ask
    /// from next.
    pub fn news(n: *Node, a: Allocator, id: u32, after_in: u64, now: i64) !?[]const u8 {
        n.mutex.lockUncancelable(n.io);
        defer n.mutex.unlock(n.io);
        // a number from before a restart that kept less: all again
        const after = if (after_in > n.seq) 0 else after_in;
        const r = n.reach(id, after, now);
        var rows: usize = 0;
        for (n.people.items) |p| rows += @intFromBool(p.seq > after);
        if (after != 0 and n.asked_seq <= after and r.size == 0 and rows == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(a, r.size + rows * 256 + 512);
        try out.print(a, "{{\"epoch\":{d},\"seq\":{d},\"now\":{d},\"me\":{d},\"asked\":{{\"at\":{d},\"by\":{d}}},\"people\":[", .{ n.epoch, r.upto, now, id, if (n.asked_by == 0) 0 else n.asked_ms, n.asked_by });
        var first = true;
        for (n.people.items) |p| {
            if (p.seq <= after) continue;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"id\":{d},\"name\":", .{p.id});
            try jsonString(&out, a, p.name);
            try out.print(a, ",\"here\":{},\"calls\":{},\"state\":\"{t}\",\"state_at\":{d}}}", .{ p.was_here, p.calls, p.state, p.state_ms });
        }
        try out.appendSlice(a, "],\"messages\":[");
        first = true;
        for (n.messages.items) |m| {
            if (m.seq > r.upto) break;
            if (!textFor(m, id, after)) continue;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"seq\":{d},\"from\":{d},\"to\":{d},\"at\":{d},\"text\":", .{ m.seq, m.from, m.to, m.at_ms });
            try jsonString(&out, a, m.text);
            try out.append(a, '}');
        }
        try out.appendSlice(a, "],\"signals\":[");
        first = true;
        for (n.signals.items) |s| {
            if (s.seq > r.upto) break;
            if (!stepFor(s, id, after, now)) continue;
            if (!first) try out.append(a, ',');
            first = false;
            try out.print(a, "{{\"seq\":{d},\"from\":{d},\"data\":", .{ s.seq, s.from });
            try jsonString(&out, a, s.data);
            try out.append(a, '}');
        }
        try out.appendSlice(a, "]}");
        return out.items;
    }

    /// `id` was given out once: no one new gets it.
    pub fn givenOut(n: *Node, id: u32) void {
        n.next_id = @max(n.next_id, id +| 1);
    }

    /// Puts back a person or a text the store kept. A person's later line
    /// has the secret they had last.
    pub fn restorePerson(n: *Node, id: u32, name: []const u8, token: [32]u8) !void {
        n.givenOut(id);
        if (n.byId(id)) |p| {
            p.token = token;
            return;
        }
        if (n.people.items.len >= max_people) return;
        const kept = try n.gpa.dupe(u8, name);
        errdefer n.gpa.free(kept);
        try n.people.append(n.gpa, .{ .id = id, .name = kept, .token = token, .seq = n.seq + 1 });
        _ = n.bump();
    }

    pub fn restoreGone(n: *Node, id: u32) void {
        n.givenOut(id);
        for (n.people.items, 0..) |p, i| if (p.id == id) return n.gpa.free(n.people.orderedRemove(i).name);
    }

    /// A call for help outlives a restart; that all is well does not.
    pub fn restoreHelp(n: *Node, id: u32, help: bool, at_ms: i64) void {
        const p = n.byId(id) orelse return;
        p.state = if (help) .help else .none;
        p.state_ms = if (help) at_ms else 0;
        p.tapped_ms = p.state_ms;
    }

    pub fn restoreMessage(n: *Node, from: u32, to: u32, at_ms: i64, text: []const u8, nonce: u64) !void {
        n.givenOut(from);
        n.givenOut(to);
        if (n.messages.items.len >= max_messages) n.gpa.free(n.messages.orderedRemove(0).text);
        const kept = try n.gpa.dupe(u8, text);
        errdefer n.gpa.free(kept);
        try n.messages.append(n.gpa, .{ .seq = n.seq + 1, .from = from, .to = to, .at_ms = at_ms, .text = kept, .nonce = nonce });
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

/// What the page calls everyone, in its languages: nobody's name.
const for_all = [_][]const u8{ "Everyone", "Wszyscy" };

/// A name as shown: one line, no control characters, at most `max_name`
/// bytes, nothing in it that can't be seen or that turns the line around.
fn cleanName(in: []const u8) Error![]const u8 {
    const name = std.mem.trim(u8, in, " \t\r\n");
    if (name.len == 0 or name.len > max_name or !plain(name, false)) return error.BadName;
    var it = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (it.nextCodepoint()) |c| if (kind(c) == .hidden) return error.BadName;
    var buf: [max_look]u8 = undefined;
    if (look(&buf, name).len == 0) return error.BadName;
    for (for_all) |all| if (sameLook(all, name)) return error.BadName;
    return name;
}

/// `joins`: it isn't seen either, and has its place in names all the same,
/// in Persian or in an emoji of several. It tells no two names apart.
fn kind(c: u21) enum { seen, space, joins, hidden } {
    return switch (c) {
        ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x2800, 0x3000 => .space,
        0x200c, 0x200d, 0xfe0e, 0xfe0f => .joins,
        // soft hyphen, joiner, fillers, marks and turns of direction, ends of
        // lines, what stands for nothing, other variants, tags, private use
        0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f => .hidden,
        0x200b, 0x200e, 0x200f, 0x2028...0x202e, 0x2060...0x206f, 0x3164 => .hidden,
        0xe000...0xf8ff, 0xfe00...0xfe0d, 0xfeff, 0xffa0, 0xfff0...0xfffb => .hidden,
        0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0000...0x10ffff => .hidden,
        else => .seen,
    };
}

const max_look = max_name + 8;

/// A name as the eye has it: small letters (of A to Z), any spaces one, and
/// without what isn't seen. Letters of two alphabets that look alike stay two.
fn look(buf: *[max_look]u8, name: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(name) catch return "";
    var it = view.iterator();
    var len: usize = 0;
    var space = false;
    while (it.nextCodepointSlice()) |s| {
        switch (kind(std.unicode.utf8Decode(s) catch unreachable)) {
            .hidden, .joins => continue,
            .space => {
                space = true;
                continue;
            },
            .seen => {},
        }
        if (len + 1 + s.len > buf.len) break;
        if (space and len > 0) {
            buf[len] = ' ';
            len += 1;
        }
        space = false;
        for (s) |c| {
            buf[len] = std.ascii.toLower(c);
            len += 1;
        }
    }
    return buf[0..len];
}

fn sameLook(a: []const u8, b: []const u8) bool {
    var one: [max_look]u8 = undefined;
    var two: [max_look]u8 = undefined;
    return std.mem.eql(u8, look(&one, a), look(&two, b));
}

/// UTF-8 with no control characters, but for line ends and tabs when `lines`.
fn plain(s: []const u8, lines: bool) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s, 0..) |c, i| switch (c) {
        '\t', '\n' => if (!lines) return false,
        0...8, 11...0x1f, 0x7f => return false,
        // U+0080 to U+009F
        0xc2 => if (s[i + 1] < 0xa0) return false,
        else => {},
    };
    return true;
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

const nowhere: From = @splat(0);

/// One address of many.
fn place(i: usize) From {
    var a = nowhere;
    std.mem.writeInt(u32, a[12..], @intCast(i + 1), .big);
    return a;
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
    const anna = try f.n.join("  Anna ", "secret-a", nowhere, 1000);
    try t.expectEqualStrings("Anna", anna.name());
    try t.expectEqualStrings("anna 2", (try f.n.join("anna", "secret-b", nowhere, 1000)).name());
    try t.expectEqual(anna.id, f.n.who("secret-a", nowhere, 2000, null).?);
    try t.expect(f.n.who("secret-x", nowhere, 2000, null) == null and f.n.who("", nowhere, 2000, null) == null);
    for ([_][]const u8{ "", "   ", "a\nb", "a\x01", "a\u{85}b", xs(max_name + 1), "\xff\xfe", "\xc2" }) |bad| try t.expectError(error.BadName, f.n.join(bad, "s", nowhere, 1));
    // the secret itself is nowhere in what the others get
    try t.expect(!has(try f.news(anna.id, 0, 2000), "secret"));
}

test "names that look the same are told apart, and nobody is Everyone" {
    var f = Fix.init();
    defer f.deinit();
    for ([_][2][]const u8{
        .{ "Marek", "Marek" },
        // (only the space of a kind more, or a joiner, tells them apart)
        .{ "marek\u{200d}", "marek\u{200d} 2" },
        .{ "MA\u{fe0f}REK", "MA\u{fe0f}REK 3" },
        .{ "Anna  Nowak", "Anna  Nowak" },
        .{ "Anna\u{a0}Nowak", "Anna\u{a0}Nowak 2" },
        .{ "Anna Nowak\u{3000}", "Anna Nowak\u{3000} 3" },
        // names people have
        .{ "علی\u{200c}رضا", "علی\u{200c}رضا" },
        .{ "Ola ❤\u{fe0f}", "Ola ❤\u{fe0f}" },
        .{ "👩\u{200d}🔧", "👩\u{200d}🔧" },
        .{ "Żaneta", "Żaneta" },
        .{ "Everyone else", "Everyone else" },
    }, 0..) |c, i| try t.expectEqualStrings(c[1], (try f.n.join(c[0], c[0], place(i), 1)).name());
    for ([_][]const u8{
        "Mar\u{200b}ek",  "Marek\u{ad}",      "\u{202e}keraM",  "\u{2066}Marek\u{2069}", "\u{feff}Marek", "Marek\u{3164}",
        "Marek\u{e0020}", "Mar\u{2060}ek",    "\u{200d}",       "\u{a0}\u{2003}",        "Everyone",      " everyone ",
        "WSZYSCY",        "Every\u{200d}one", "Everyone\u{a0}", "Marek\u{2028}",
    }) |bad| try t.expectError(error.BadName, f.n.join(bad, "s", nowhere, 1));
}

test "those from before a restart are nobody's to push out" {
    var f = Fix.init();
    defer f.deinit();
    for (1..41) |i| try f.n.restorePerson(@intCast(i), "p", @splat(@intCast(i)));
    // one phone takes name after name, whatever its address is
    var secret: [16]u8 = undefined;
    for ([_]From{ nowhere, place(1) }) |from| {
        for (0..3 * max_people_one) |i| {
            const now: i64 = @intCast(1 + i * (here_ms + 1));
            f.n.sweep(now);
            _ = try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), from, now);
        }
    }
    try t.expectEqual(40 + 2 * max_people_one, f.n.people.items.len);
    for (f.n.people.items[0..40], 1..) |p, i| try t.expectEqual(i, p.id);
}

test "a text to all is seen by all, one to a person by the two of them only" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const b = (try f.n.join("Marek", "b", nowhere, 1)).id;
    const c = (try f.n.join("Ola", "c", nowhere, 1)).id;
    _ = try f.n.say(a, everyone, "Is anyone here?", 0, 2);
    _ = try f.n.say(a, b, "Zażółć \"gęślą\"", 0, 3);
    try t.expect(has(try f.news(c, 0, 4), "Is anyone here?") and !has(try f.news(c, 0, 4), "Za"));
    try t.expect(has(try f.news(b, 0, 4), "Zażółć \\\"gęślą\\\"") and has(try f.news(a, 0, 4), "gęślą"));
    try t.expectError(error.Empty, f.n.say(a, everyone, "  \n", 0, 5));
    try t.expectError(error.TooLong, f.n.say(a, everyone, xs(max_text + 1), 0, 5));
    try t.expectError(error.BadText, f.n.say(a, everyone, "a\x1b[2J", 0, 5));
    try t.expectError(error.BadText, f.n.say(a, everyone, "\xff", 0, 5));
    try t.expectError(error.NoOne, f.n.say(a, 99, "hello", 0, 5));
    try t.expectError(error.NoOne, f.n.say(a, a, "hello", 0, 5));
    // sent twice because the answer got lost: there once
    _ = try f.n.say(a, everyone, "once", 77, 6);
    try t.expectError(error.Again, f.n.say(a, everyone, "once", 77, 7));
    _ = try f.n.say(a, everyone, "twice", 78, 8);
    // and by two tabs that hold the same ones, one after the other
    for (100..105) |i| _ = try f.n.say(b, everyone, "waited", i, 9);
    for (100..105) |i| try t.expectError(error.Again, f.n.say(b, everyone, "waited", i, 10));
    for (200..216) |i| _ = try f.n.say(b, everyone, "waited", i, 100_000 * @as(i64, @intCast(i)));
    // however many came after it; another's text with that number is another
    for (100..105) |i| try t.expectError(error.Again, f.n.say(b, everyone, "waited", i, 30_000_000));
    _ = try f.n.say(a, everyone, "waited", 104, 30_000_000);
}

test "only what is new comes, and nothing is null" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const b = (try f.n.join("Marek", "b", nowhere, 1)).id;
    const c = (try f.n.join("Ola", "c", nowhere, 1)).id;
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
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const b = (try f.n.join("Marek", "b", nowhere, 1)).id;
    _ = try f.n.setState(a, .ok, 10, 0, null);
    _ = try f.n.setState(b, .help, 11, 0, null);
    try t.expect(try f.n.askAll(a, 12));
    const got = try f.news(a, 0, 13);
    try t.expect(has(got, "\"name\":\"Anna\",\"here\":true,\"calls\":false,\"state\":\"none\""));
    try t.expect(has(got, "\"name\":\"Marek\",\"here\":true,\"calls\":false,\"state\":\"help\""));
    try t.expect(has(got, "\"asked\":{\"at\":12,\"by\":1}"));
    // asked again at once, the answers that came meanwhile stand
    _ = try f.n.setState(a, .ok, 14, 0, null);
    try t.expect(!try f.n.askAll(b, 15));
    try t.expect(has(try f.news(a, 0, 16), "\"name\":\"Anna\",\"here\":true,\"calls\":false,\"state\":\"ok\""));
    try t.expect(has(try f.news(a, 0, 16), "\"asked\":{\"at\":12,\"by\":1}"));
    // the question alone wakes those who wait
    _ = try f.n.setState(a, .none, 17, 0, null);
    const at = f.n.seq;
    _ = try f.n.askAll(a, 12 + ask_again_ms);
    try t.expect(has(try f.news(b, at, 13 + ask_again_ms), "\"at\":60012"));
}

test "a call's steps reach the one they are for, once, and grow old" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const b = (try f.n.join("Marek", "b", nowhere, 1)).id;
    const c = (try f.n.join("Ola", "c", nowhere, 1)).id;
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
    const a = (try f.n.join("Anna", "a", nowhere, 1000)).id;
    _ = try f.n.join("Marek", "b", nowhere, 1000);
    _ = f.n.who("a", nowhere, 1000 + here_ms, true);
    const at = f.n.seq;
    f.n.sweep(1000 + here_ms + 1);
    try t.expect(has(try f.news(a, at, 1), "\"name\":\"Marek\",\"here\":false"));
    try t.expectEqual(1, f.n.count());
    _ = f.n.who("b", nowhere, 200_000, true);
    try t.expect(has(try f.news(a, f.n.seq - 1, 1), "\"name\":\"Marek\",\"here\":true,\"calls\":true"));
}

test "when the list is full, who is gone for longest makes room" {
    var f = Fix.init();
    defer f.deinit();
    var name: [16]u8 = undefined;
    var secret: [16]u8 = undefined;
    for (0..max_people) |i| _ = try f.n.join(try std.fmt.bufPrint(&name, "p{d}", .{i}), try std.fmt.bufPrint(&secret, "s{d}", .{i}), place(i / max_people_one), 1000);
    try t.expectError(error.Full, f.n.join("Late", "late", nowhere, 2000));
    // all but p3 and p7 ask again; p7 was here later than p3
    for (0..max_people) |i| if (i != 3) {
        _ = f.n.who(try std.fmt.bufPrint(&secret, "s{d}", .{i}), place(i / max_people_one), if (i == 7) 5000 else 90_000, null);
    };
    f.n.sweep(91_000);
    try t.expectEqual(4, (try f.n.join("Late", "late", nowhere, 91_000)).forgot);
    try t.expect(f.n.who("s3", nowhere, 92_000, null) == null and f.n.who("s7", nowhere, 92_000, null) != null);
    try t.expectEqual(max_people, f.n.people.items.len);
}

test "calls for help by people who are gone don't keep everybody out" {
    var f = Fix.init();
    defer f.deinit();
    var secret: [16]u8 = undefined;
    // a real one, and then all the room that is left
    const real = (try f.n.join("Ola", "real", place(200), 1)).id;
    _ = try f.n.setState(real, .help, 1, 0, null);
    for (1..max_people) |i| {
        const at: i64 = @intCast(1 + i);
        const id = (try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), place(i / max_people_one), at)).id;
        _ = try f.n.setState(id, .help, at, 0, null);
    }
    const now = 2 * here_ms;
    f.n.sweep(now);
    _ = f.n.who("real", place(200), now, null);
    for (0..max_people - 1 - max_people / 2) |i| {
        const j = try f.n.join("p", try std.fmt.bufPrint(&secret, "p{d}", .{i}), place(300 + i), now);
        try t.expect(j.forgot != 0 and j.forgot != real);
    }
    // half of the room stays theirs, as long as everybody else is here: at
    // each address those who called first
    try t.expectError(error.Full, f.n.join("Late", "late", place(299), now));
    for (0..(max_people - 1) / max_people_one + 1) |k| try t.expect(f.n.byId(@intCast(@max(2, 1 + k * max_people_one))) != null);
}

test "a call for help isn't pushed out by names that call after it" {
    var f = Fix.init();
    defer f.deinit();
    var secret: [16]u8 = undefined;
    // Ola's battery runs out. The next phone with her address is full of
    // names, and so is the room
    const ola = (try f.n.join("Ola", "ola", place(0), 1)).id;
    _ = try f.n.setState(ola, .help, 1, 0, null);
    var now: i64 = 1;
    for (0..3 * max_people) |i| {
        now += here_ms + 1;
        f.n.sweep(now);
        const from = place(if (i < 2 * max_people_one) 0 else i / max_people_one);
        const j = f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), from, now) catch |e| {
            try t.expectEqual(error.Full, e);
            continue;
        };
        try t.expect(j.forgot != ola);
        _ = try f.n.setState(j.id, .help, now, 0, null);
    }
    try t.expectEqual(max_people, f.n.people.items.len);
    try t.expect(f.n.nameOf("ola") != null);
}

test "a call for help goes out while the same address writes without a pause" {
    var f = Fix.init();
    defer f.deinit();
    const eve = (try f.n.join("Eve", "e", nowhere, 1)).id;
    const ola = (try f.n.join("Ola", "o", nowhere, 1)).id;
    while (f.n.say(eve, everyone, "x", 0, 1)) |_| {} else |e| try t.expectEqual(error.TooFast, e);
    try t.expectError(error.TooFast, f.n.setState(ola, .ok, 1, 0, null));
    _ = try f.n.setState(ola, .help, 1, 0, null);
    try t.expect(has(try f.news(eve, 0, 1), "\"state\":\"help\""));
    // called again it is the same call, and nothing for the store
    try t.expectEqual(null, try f.n.setState(ola, .help, 2, 0, null));
    try t.expectEqual(1, f.n.byId(ola).?.state_ms);
    try t.expectError(error.TooFast, f.n.setState(ola, .none, 1, 0, null));
}

test "the clock set back stops nobody, and nobody stays who is gone" {
    var f = Fix.init();
    defer f.deinit();
    const late: i64 = 100 * 60_000;
    const a = (try f.n.join("Anna", "a", nowhere, late)).id;
    const b = (try f.n.join("Marek", "b", nowhere, late)).id;
    for (0..rate_posts) |_| _ = try f.n.say(a, everyone, "x", 0, late);
    try f.n.signal(a, b, "{\"kind\":\"offer\"}", late);
    // by an hour, then by a second more: as many posts as ever, and no more
    var now = late - 60 * 60_000;
    for (0..2) |_| {
        for (0..rate_posts) |i| _ = try f.n.say(if (i % 2 == 0) a else b, everyone, "x", 0, now);
        try t.expectError(error.TooFast, f.n.say(b, everyone, "x", 0, now));
        now -= rate_ms / 10;
        // (what is owed from a second ago still counts)
        try t.expectError(error.TooFast, f.n.say(a, everyone, "x", 0, now + rate_ms / 10));
        now -= rate_ms;
    }
    f.n.sweep(now);
    f.n.sweep(now + here_ms + 1);
    try t.expectEqual(0, f.n.count());
    f.n.sweep(now + signal_ms + 1);
    try t.expectEqual(0, f.n.signals.items.len);
}

test "with the clock set back, the first who called still called first" {
    var f = Fix.init();
    defer f.deinit();
    const late: i64 = 100 * 60_000;
    const ola = (try f.n.join("Ola", "ola", place(0), late)).id;
    _ = try f.n.setState(ola, .help, late, 0, null);
    var now = late - 60 * 60_000;
    const heard = f.n.seq;
    f.n.sweep(now);
    // (and the phones hear the time that is right now)
    try t.expect(f.n.byId(ola).?.seq > heard);
    var secret: [16]u8 = undefined;
    for (0..3 * max_people_one) |i| {
        const j = try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), place(0), now);
        try t.expect(j.forgot != ola);
        _ = try f.n.setState(j.id, .help, now, 0, null);
        now += here_ms + 1;
        f.n.sweep(now);
        // (Ola taps again, for nobody has come)
        if (i == 2) try t.expectEqual(null, try f.n.setState(ola, .help, now, 0, null));
    }
    try t.expect(f.n.nameOf("ola") != null);
}

test "calls for help from one address don't close it to the next phone that gets it" {
    var f = Fix.init();
    defer f.deinit();
    var secret: [16]u8 = undefined;
    for (0..max_people_one) |i| {
        const id = (try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), nowhere, 1)).id;
        _ = try f.n.setState(id, .help, 1, 0, null);
    }
    try t.expectError(error.Full, f.n.join("Marek", "m", nowhere, 2));
    f.n.sweep(2 + here_ms);
    try t.expect((try f.n.join("Marek", "m", nowhere, 2 + here_ms)).forgot != 0);
}

test "one phone can't flood the others" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    for (0..rate_posts) |_| _ = try f.n.say(a, everyone, "x", 0, 100);
    try t.expectError(error.TooFast, f.n.say(a, everyone, "x", 0, 101));
    _ = try f.n.say(a, everyone, "x", 0, 101 + rate_ms);
    // nor under many names, each of which waits for its own moment
    var ids: [max_people_one]u32 = undefined;
    var secret: [16]u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = (try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), place(1), 1)).id;
    var said: usize = 0;
    var now: i64 = 100_000;
    while (now < 200_000) : (now += 10) for (ids) |id| {
        if (f.n.say(id, everyone, "x", 0, now)) |_| said += 1 else |_| {}
    };
    try t.expectEqual(rate_posts + 100_000 / (rate_ms / rate_posts) - 1, said);
}

test "an I'm OK that is refused leaves a call for help to be written" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    _ = try f.n.setState(a, .help, 10, 0, null);
    f.n.notKept(a);
    while (true) _ = f.n.setState(a, .ok, 11, 0, null) catch break;
    // (the first of those took the call back, so it is made once more)
    _ = try f.n.setState(a, .help, 12, 0, null);
    f.n.notKept(a);
    try t.expectError(error.TooFast, f.n.setState(a, .ok, 13, 0, null));
    try t.expectEqual(@as(?i64, 12), try f.n.setState(a, .help, 14, 0, null));
    try t.expectEqual(null, try f.n.setState(a, .help, 15, 0, null));
}

test "an I'm OK from before a call for help doesn't take it back, a later one does" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const p = f.n.byId(a).?;
    // tapped at 50 and at 40, and the older one comes in last
    _ = try f.n.setState(a, .help, 100, 50, null);
    try t.expectEqual(null, try f.n.setState(a, .ok, 101, 61, null));
    try t.expectEqual(State.help, p.state);
    // tapped at 60: after the call was, though before it came in
    try t.expectEqual(@as(?i64, 102), try f.n.setState(a, .ok, 102, 42, null));
    try t.expectEqual(State.ok, p.state);
    // called again while the call stands: from then on
    _ = try f.n.setState(a, .help, 200, 0, null);
    _ = try f.n.setState(a, .help, 220, 0, null);
    try t.expectEqual(null, try f.n.setState(a, .ok, 230, 20, null));
    try t.expect(p.state == .help);
    // an older call counts all the same, and a phone's odd clock stops nobody
    _ = try f.n.setState(a, .ok, 300, -5, null);
    _ = try f.n.setState(a, .help, 301, 250, null);
    try t.expect(p.state == .help);
    _ = try f.n.setState(a, .ok, 302, std.math.minInt(i64), null);
    try t.expect(p.state == .ok);
    _ = try f.n.setState(a, .help, 303, std.math.maxInt(i64), null);
    try t.expect(p.state == .help);
    // the clock set back: a call from what is later now can be taken back
    _ = try f.n.setState(a, .help, 9000, 0, null);
    f.n.sweep(400);
    _ = try f.n.setState(a, .ok, 410, 5, null);
    try t.expect(p.state == .ok);
}

test "an I'm OK from before the question to all doesn't answer it" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", nowhere, 1)).id;
    const b = (try f.n.join("Marek", "b", nowhere, 1)).id;
    const p = f.n.byId(a).?;
    _ = try f.n.setState(a, .help, 100, 0, null);
    _ = try f.n.askAll(b, 200);
    // it takes the call back all the same
    _ = try f.n.setState(a, .ok, 210, 50, null);
    try t.expectEqual(State.none, p.state);
    try t.expectError(error.Old, f.n.setState(a, .ok, 211, 50, null));
    try t.expectEqual(State.none, p.state);
    _ = try f.n.setState(a, .ok, 212, 5, null);
    try t.expectEqual(State.ok, p.state);
    // nor does an old one undo a new answer
    try t.expectEqual(null, try f.n.setState(a, .ok, 213, 50, null));
    try t.expectEqual(State.ok, p.state);
    // tapped before the question, though the call before it may have come in
    // after: it takes that back, and answers nothing
    _ = try f.n.setState(a, .none, 214, 0, null);
    _ = try f.n.setState(a, .help, 215, 0, null);
    _ = try f.n.setState(a, .ok, 220, 21, 1);
    try t.expectEqual(State.none, p.state);
    try t.expectError(error.Old, f.n.setState(a, .ok, 221, 22, 1));
    // asked while it was on its way in, too
    _ = try f.n.askAll(b, 230 + ask_again_ms);
    try t.expectError(error.Old, f.n.setState(a, .ok, 229 + ask_again_ms, 0, null));
    _ = try f.n.setState(a, .ok, 231 + ask_again_ms, 1, null);
    try t.expectEqual(State.ok, p.state);
}

test "the node's time goes on whatever its clock is set to" {
    // (a clock that is put right two hours later, and then set back by three)
    const Set = struct {
        var by_ms: i96 = 0;
        fn now(data: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            var at = t.io.vtable.now(data, clock);
            if (clock == .real) at.nanoseconds += by_ms * std.time.ns_per_ms;
            return at;
        }
    };
    var calls = t.io.vtable.*;
    calls.now = Set.now;
    var n: Node = .init(t.allocator, .{ .userdata = t.io.userdata, .vtable = &calls });
    defer n.deinit();
    const from = n.time();
    try t.expect(@abs(from - Io.Clock.real.now(t.io).toMilliseconds()) < 60_000);
    for ([_]i96{ 2 * 3_600_000, -3 * 3_600_000 }) |by| {
        Set.by_ms = by;
        try t.expect(n.time() >= from and n.time() - from < 60_000);
    }
}

test "a phone's new secret takes the place of the one others may have heard" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "heard", nowhere, 1)).id;
    try t.expectError(error.NoOne, f.n.renew("nobody's", "new", 1));
    try t.expectEqual(a, (try f.n.renew("heard", "new", 1)).id);
    try t.expectError(error.NoOne, f.n.renew("heard", "another", 1));
    try t.expect(f.n.who("heard", nowhere, 2, null) == null and f.n.who("new", nowhere, 2, null) == a);
    for (1..rate_posts) |_| _ = try f.n.renew("new", "new", 2);
    try t.expectError(error.TooFast, f.n.renew("new", "newer", 2));
    f.n.putBack(a, "heard");
    try t.expect(f.n.nameOf("heard") != null and f.n.nameOf("new") == null);
}

test "an address takes only its own places, posts and steps" {
    var f = Fix.init();
    defer f.deinit();
    const b = (try f.n.join("Marek", "b", place(1), 1)).id;
    var secret: [16]u8 = undefined;
    var last: u32 = 0;
    for (0..max_people_one) |i| last = (try f.n.join("Eve", try std.fmt.bufPrint(&secret, "e{d}", .{i}), place(2), 1)).id;
    try t.expectError(error.Full, f.n.join("Eve", "e", place(2), 1));
    _ = try f.n.join("Ola", "c", place(3), 1);
    // gone, they make room for their own next name, and for nobody else's
    f.n.sweep(2 + here_ms);
    const next = try f.n.join("Eve", "e", place(2), 2 + here_ms);
    try t.expect(next.forgot != 0 and next.forgot != b and f.n.people.items.len == max_people_one + 2);
    // posts are counted for all its names together
    for (0..rate_posts) |i| _ = try f.n.say(if (i % 2 == 0) last else next.id, everyone, "x", 0, 100);
    try t.expectError(error.TooFast, f.n.say(last, everyone, "x", 0, 101));
    _ = try f.n.say(b, everyone, "x", 0, 101);
    // and so are the steps of calls
    for (0..max_signals_one) |i| try f.n.signal(if (i % 2 == 0) last else next.id, b, "x", 100);
    try t.expectError(error.TooFast, f.n.signal(last, b, "x", 101));
    try f.n.signal(b, last, "x", 101);
    try f.n.signal(last, b, "x", 101 + signal_ms);
}

test "a lot of news comes in parts, whole and in order" {
    var f = Fix.init();
    defer f.deinit();
    const a = (try f.n.join("Anna", "a", place(1), 1)).id;
    const b = (try f.n.join("Marek", "b", place(2), 1)).id;
    for (0..1500) |i| {
        try f.n.restoreMessage(a, if (i % 3 == 0) b else everyone, 5, "\"" ++ xs(max_text - 1), 0);
        if (i % 100 == 0) try f.n.signal(a, b, "{\"kind\":\"ice\"}", 5);
    }
    var after: u64 = 0;
    var texts: usize = 0;
    var steps: usize = 0;
    var parts: usize = 0;
    while (try f.news(b, after, 6)) |body| : (parts += 1) {
        try t.expect(body.len < max_answer + 4096);
        const Got = struct { seq: u64, messages: []struct { seq: u64 }, signals: []struct { seq: u64 } };
        const got = try std.json.parseFromSliceLeaky(Got, f.arena.allocator(), body, .{ .ignore_unknown_fields = true });
        for (got.messages) |m| {
            try t.expect(m.seq > after and m.seq <= got.seq);
            texts += 1;
        }
        for (got.signals) |s| {
            try t.expect(s.seq > after and s.seq <= got.seq);
            steps += 1;
        }
        try t.expect(got.seq > after);
        after = got.seq;
    }
    try t.expectEqual(1500, texts);
    try t.expectEqual(15, steps);
    try t.expect(parts > 10);
    try t.expectEqual(f.n.seq, after);
}
