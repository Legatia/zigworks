//! The desk (harness's own window, `harness-desk`): the pieces that hold
//! no core state. Entry by a one-time code (`state/open-request` →
//! `state/desk-code`, 60 s, used once) and a session cookie held in memory
//! only; the feed of events the page long-polls; the last 50 messages of
//! each conversation (in memory, never written); what is spoken of a reply;
//! the state the avatar shows, from harness's facts; the run view's labels;
//! `state/desk.json`; an avatar pack's files.
const std = @import("std");
const util = @import("util.zig");
const markdown = @import("markdown.zig");
const config = @import("config.zig");
const aloud = @import("aloud.zig");
const inbox = @import("inbox.zig");
const session = @import("session.zig");
const apps = @import("apps.zig");
const Io = std.Io;

// ---- entry: the one-time code ----

/// How long a code is good for.
pub const code_ms: i64 = 60_000;

/// The one code waiting (a new request replaces it).
pub const Codes = struct {
    mutex: Io.Mutex = .init,
    code: [22]u8 = undefined,
    issued_ms: i64 = 0,
    live: bool = false,

    /// A new code, written to `path` (only its owner can read it): any
    /// code before it is void.
    pub fn issue(c: *Codes, io: Io, path: []const u8, now_ms: i64) ![22]u8 {
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        var code: [22]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&code, &raw);
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        c.live = false;
        // whole: a temporary file made new (its mode is ours from the
        // start; on Windows an access list of its own, the user alone),
        // then renamed into place, so the app never reads half of it; on
        // Windows, waited on (up to 2 s) while a reader holds the old
        var line: [23]u8 = undefined;
        @memcpy(line[0..22], &code);
        line[22] = '\n';
        try util.writeReplaceOwnerOnly(io, path, &line);
        c.code = code;
        c.issued_ms = now_ms;
        c.live = true;
        return code;
    }

    /// Whether `given` is the code waiting, within its 60 s and unused;
    /// either way a used or late code is gone, and its file too.
    pub fn take(c: *Codes, io: Io, path: []const u8, given: []const u8, now_ms: i64) bool {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        if (!c.live) return false;
        if (now_ms - c.issued_ms > code_ms) {
            c.live = false;
            Io.Dir.cwd().deleteFile(io, path) catch {};
            return false;
        }
        if (given.len != 22) return false;
        if (!std.crypto.timing_safe.eql([22]u8, given[0..22].*, c.code)) return false;
        c.live = false;
        Io.Dir.cwd().deleteFile(io, path) catch {};
        return true;
    }

    /// Past its 60 s the code is forgotten and its file deleted.
    pub fn expire(c: *Codes, io: Io, path: []const u8, now_ms: i64) void {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        if (!c.live or now_ms - c.issued_ms <= code_ms) return;
        c.live = false;
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
};

// ---- entry: the session ----

/// The session cookie's name.
pub const cookie_name = "harness_desk";

/// The desk's sessions, in memory only (a restart ends them all).
pub const Sessions = struct {
    mutex: Io.Mutex = .init,
    list: [max][43]u8 = undefined,
    n: usize = 0,

    /// Kept at once; past it the oldest goes.
    pub const max = 16;

    /// A new session: 32 random bytes, base64url.
    pub fn create(s: *Sessions, io: Io) ![43]u8 {
        var raw: [32]u8 = undefined;
        try io.randomSecure(&raw);
        var tok: [43]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&tok, &raw);
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (s.n == max) {
            std.mem.copyForwards([43]u8, s.list[0 .. max - 1], s.list[1..max]);
            s.n -= 1;
        }
        s.list[s.n] = tok;
        s.n += 1;
        return tok;
    }

    /// Whether `token` is one of the sessions (each compared in full, in
    /// time that doesn't depend on where they differ).
    pub fn valid(s: *Sessions, io: Io, token: []const u8) bool {
        if (token.len != 43) return false;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        var hit = false;
        for (s.list[0..s.n]) |x| {
            if (std.crypto.timing_safe.eql([43]u8, x, token[0..43].*)) hit = true;
        }
        return hit;
    }
};

/// Cookie `name`'s value in a Cookie header; null: none.
pub fn cookieOf(header: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, header, ';');
    while (it.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, part[0..eq], " \t"), name)) continue;
        return std.mem.trim(u8, part[eq + 1 ..], " \t");
    }
    return null;
}

/// The Set-Cookie value of session `token`: for this server's every
/// path, never read by scripts, never sent from another site, gone when
/// the web view closes (no Expires).
pub fn setCookie(buf: []u8, token: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}={s}; Path=/; HttpOnly; SameSite=Strict", .{ cookie_name, token }) catch "";
}

// ---- the feed ----

/// What a long-poll gets: the newest seq, the events after the cursor,
/// or `reset` (the cursor is from an earlier start or older than the feed
/// keeps: the page reads the state again).
pub const Since = struct { seq: u64, events: []const []const u8 = &.{}, reset: bool = false };

/// The events of this start, numbered; the last 512 kept.
pub const Feed = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    ring: [cap]?[]u8 = @splat(null),
    seq: u64 = 0,

    pub const cap = 512;

    pub fn init(gpa: std.mem.Allocator, io: Io) Feed {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(f: *Feed) void {
        for (&f.ring) |*e| if (e.*) |x| {
            f.gpa.free(x);
            e.* = null;
        };
    }

    /// `{"seq":N,"type":"KIND",FIELDS}`; `fields` is JSON members without
    /// braces ("" for none). A push that can't be kept is dropped.
    pub fn push(f: *Feed, kind: []const u8, fields: []const u8) void {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const seq = f.seq + 1;
        const line = std.fmt.allocPrint(f.gpa, "{{\"seq\":{d},\"type\":\"{s}\"{s}{s}}}", .{ seq, kind, if (fields.len > 0) "," else "", fields }) catch return;
        const slot = &f.ring[@intCast(seq % cap)];
        if (slot.*) |old| f.gpa.free(old);
        slot.* = line;
        f.seq = seq;
    }

    pub fn last(f: *Feed) u64 {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        return f.seq;
    }

    /// The events after `after`, at once; none yet: waits up to `wait_ms`
    /// for one (ended early by `stop`).
    pub fn since(f: *Feed, a: std.mem.Allocator, after: u64, wait_ms: u32, stop: ?*const std.atomic.Value(bool)) !Since {
        var waited: u32 = 0;
        while (true) {
            {
                f.mutex.lockUncancelable(f.io);
                defer f.mutex.unlock(f.io);
                const oldest = if (f.seq > cap) f.seq - cap + 1 else 1;
                if (after > f.seq or after + 1 < oldest) return .{ .seq = f.seq, .reset = true };
                if (after < f.seq) {
                    var out: std.ArrayList([]const u8) = .empty;
                    var i = after + 1;
                    while (i <= f.seq) : (i += 1) try out.append(a, try a.dupe(u8, f.ring[@intCast(i % cap)].?));
                    return .{ .seq = f.seq, .events = out.items };
                }
                if (waited >= wait_ms) return .{ .seq = f.seq };
            }
            if (stop) |x| if (x.load(.acquire)) return .{ .seq = f.last() };
            f.io.sleep(.fromMilliseconds(50), .awake) catch {};
            waited += 50;
        }
    }
};

/// A long-poll's answer: `{"seq":N,"events":[…]}`, with `"reset":true`.
pub fn sinceJson(a: std.mem.Allocator, got: Since) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"seq\":{d}{s},\"events\":[", .{ got.seq, if (got.reset) ",\"reset\":true" else "" });
    for (got.events, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, e);
    }
    try out.appendSlice(a, "]}");
    return out.items;
}

// ---- history ----

pub const From = enum { you, harness };

/// One message of a conversation as the desk shows it.
pub const Msg = struct {
    id: u64 = 0,
    from: From,
    text: []const u8,
    at: i64,
    /// The inbox item its buttons answer; 0: none.
    item: u64 = 0,
    /// An urgent alert's post.
    urgent: bool = false,
    /// Shown as typed: the page reads no Markdown in it (an item's text, a
    /// post whose marks were taken out for Telegram).
    plain: bool = false,
    /// Where the owner wrote it ("desk", "telegram", "terminal"); "": harness's.
    via: []const u8 = "",
    /// The channel's id of the message (the desk alone's own); 0: none.
    /// Never sent to the page.
    chan: i64 = 0,
    /// Its buttons (label, data) when the desk is the only way in; the page
    /// gets the labels, a press names one by its place.
    buttons: []const [2][]const u8 = &.{},
    /// The review a save's question leads to; "": none. Never sent to the
    /// page, and neither is the line about it.
    review: []const u8 = "",
    note: Note = .{},
    /// An item's line in main ("Waiting on you in House: …"): the bytes of
    /// it, which stay as they are when the item closes; 0: none. Never sent
    /// to the page.
    line: usize = 0,
};

/// What became of a post the desk shows and its channel did not take.
pub const Note = struct {
    /// `yet`: harness sends it again by itself.
    state: enum { none, yet, lost } = .none,
    /// The channel's name ("Telegram"); "": no name for it. Not copied:
    /// one of harness's own.
    to: []const u8 = "",
    /// It answers the owner's words.
    answer: bool = false,
    /// Its first messages arrived, the rest did not.
    part: bool = false,
    /// The inbox item it is kept as; 0: none. Never sent to the page.
    kept: u64 = 0,
    /// Why not either when the owner had it sent again.
    still: inbox.Still = .none,
    /// When harness sends it again by itself; null: not at a time that is
    /// known (its channel asked to wait), or not at all.
    again: ?inbox.Again = null,

    /// "The answer is not delivered to Telegram yet; harness sends it again
    /// at 03:49.": `yet` only where it is sent again without the owner, and
    /// with the time where one is set. Where it isn't, "The answer was not
    /// delivered to Telegram.", and what the owner can do while it waits in
    /// the inbox. "": nothing to say.
    pub fn words(n: Note, a: std.mem.Allocator) ![]const u8 {
        if (n.state != .none and n.still != .none) return n.still.words(a, n.to, n.part, n.again);
        const to = if (n.to.len > 0) try std.fmt.allocPrint(a, " to {s}", .{n.to}) else "";
        const at = if (n.again) |x| try std.fmt.allocPrint(a, "; harness sends {s} {s}", .{ if (n.part) "the rest" else "it", try x.words(a) }) else "";
        // (on its own card the answers stand under it)
        const press = if (n.kept != 0) " Send again under Needs you sends it." else "";
        if (n.part) return switch (n.state) {
            .none => "",
            .yet => std.fmt.allocPrint(a, "Only the first part is delivered{s} yet{s}.", .{ to, at }),
            .lost => std.fmt.allocPrint(a, "Only the first part was delivered{s}.{s}", .{ to, press }),
        };
        return switch (n.state) {
            .none => "",
            .yet => if (n.answer) std.fmt.allocPrint(a, "The answer is not delivered{s} yet{s}.", .{ to, at }) else std.fmt.allocPrint(a, "Not delivered{s} yet{s}.", .{ to, at }),
            .lost => if (n.answer) std.fmt.allocPrint(a, "The answer was not delivered{s}.{s}", .{ to, press }) else std.fmt.allocPrint(a, "Not delivered{s}.{s}", .{ to, press }),
        };
    }
};

/// The last 50 messages of each conversation, in memory only: a private
/// conversation's never reach a file.
pub const History = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    convs: std.ArrayList(Conv) = .empty,
    next_id: u64 = 1,
    clock: u64 = 0,

    pub const per_conv = 50;
    pub const max_convs = 64;
    /// The most of one message kept.
    pub const max_text = 16 * 1024;

    const Conv = struct { name: []u8, msgs: std.ArrayList(Msg) = .empty, touched: u64 = 0 };

    pub fn init(gpa: std.mem.Allocator, io: Io) History {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(h: *History) void {
        for (h.convs.items) |*c| h.freeConv(c);
        h.convs.deinit(h.gpa);
    }

    fn freeConv(h: *History, c: *Conv) void {
        for (c.msgs.items) |m| h.freeMsg(m);
        c.msgs.deinit(h.gpa);
        h.gpa.free(c.name);
    }

    fn freeMsg(h: *History, m: Msg) void {
        h.gpa.free(m.text);
        h.gpa.free(m.via);
        h.gpa.free(m.review);
        freeButtons(h.gpa, m.buttons);
    }

    fn freeButtons(gpa: std.mem.Allocator, bs: []const [2][]const u8) void {
        for (bs) |b| {
            gpa.free(b[0]);
            gpa.free(b[1]);
        }
        gpa.free(bs);
    }

    /// Adds `m` to `conv` (its texts copied); returns its id.
    pub fn add(h: *History, conv: []const u8, m: Msg) !u64 {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const c = try h.convOf(conv);
        var own = m;
        own.text = try h.gpa.dupe(u8, util.cut(m.text, max_text));
        errdefer h.gpa.free(own.text);
        own.via = try h.gpa.dupe(u8, m.via);
        errdefer h.gpa.free(own.via);
        own.review = try h.gpa.dupe(u8, m.review);
        errdefer h.gpa.free(own.review);
        own.buttons = try dupeButtons(h.gpa, m.buttons);
        errdefer freeButtons(h.gpa, own.buttons);
        own.id = h.next_id;
        if (c.msgs.items.len == per_conv) h.freeMsg(c.msgs.orderedRemove(0));
        try c.msgs.append(h.gpa, own);
        h.next_id += 1;
        h.clock += 1;
        c.touched = h.clock;
        return own.id;
    }

    fn convOf(h: *History, name: []const u8) !*Conv {
        for (h.convs.items) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        if (h.convs.items.len == max_convs) {
            var oldest: usize = 0;
            for (h.convs.items, 0..) |c, i| if (c.touched < h.convs.items[oldest].touched) {
                oldest = i;
            };
            var gone = h.convs.orderedRemove(oldest);
            h.freeConv(&gone);
        }
        const owned = try h.gpa.dupe(u8, name);
        errdefer h.gpa.free(owned);
        try h.convs.append(h.gpa, .{ .name = owned });
        return &h.convs.items[h.convs.items.len - 1];
    }

    /// `conv`'s messages, oldest first, copied into `a`.
    pub fn list(h: *History, a: std.mem.Allocator, conv: []const u8) ![]Msg {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| if (std.mem.eql(u8, c.name, conv)) {
            const out = try a.alloc(Msg, c.msgs.items.len);
            for (c.msgs.items, out) |m, *o| o.* = try copyMsg(a, m);
            return out;
        };
        return &.{};
    }

    pub const Found = struct { conv: []const u8, msg: Msg };

    /// Message `id`, with its conversation, copied into `a`.
    pub fn find(h: *History, a: std.mem.Allocator, id: u64) !?Found {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| for (c.msgs.items) |m| if (m.id == id) return .{ .conv = try a.dupe(u8, c.name), .msg = try copyMsg(a, m) };
        return null;
    }

    /// The messages that have the button `data`, whatever their conversation.
    pub fn withButton(h: *History, a: std.mem.Allocator, data: []const u8) ![]const Found {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        var out: std.ArrayList(Found) = .empty;
        for (h.convs.items) |c| for (c.msgs.items) |m| for (m.buttons) |b| if (std.mem.eql(u8, b[1], data)) {
            try out.append(a, .{ .conv = try a.dupe(u8, c.name), .msg = try copyMsg(a, m) });
            break;
        };
        return out.items;
    }

    /// A message by its id, the one the channel knows as `chan` (not 0),
    /// or the one that shows an item in a conversation.
    pub const Which = union(enum) {
        id: u64,
        chan: i64,
        item: struct { conv: []const u8, id: u64 },

        fn is(w: Which, conv: []const u8, m: Msg) bool {
            return switch (w) {
                .id => |n| m.id == n,
                .chan => |n| n != 0 and m.chan == n,
                .item => |i| i.id != 0 and m.item == i.id and std.mem.eql(u8, conv, i.conv),
            };
        }
    };

    /// Message `which`: its text `text` when given, its buttons gone
    /// (pressed, or answered elsewhere); returned with its conversation,
    /// copied into `a`. Null: not kept.
    pub fn edit(h: *History, a: std.mem.Allocator, which: Which, text: ?[]const u8) !?Found {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| for (c.msgs.items) |*m| if (which.is(c.name, m.*)) {
            if (text) |x| {
                const own = try h.gpa.dupe(u8, util.cut(x, max_text));
                h.gpa.free(m.text);
                m.text = own;
            }
            freeButtons(h.gpa, m.buttons);
            m.buttons = &.{};
            return .{ .conv = try a.dupe(u8, c.name), .msg = try copyMsg(a, m.*) };
        };
        return null;
    }

    /// Item `item` closed: every message that shows it, copied into `a` as
    /// it reads now: its line in main with `outcome` under it, any other
    /// `whole` ("": as it was). `answered`: what a channel had of it is of
    /// no use any more, and is not said.
    pub fn closed(h: *History, a: std.mem.Allocator, item: u64, whole: []const u8, outcome: []const u8, answered: bool) ![]const Found {
        var out: std.ArrayList(Found) = .empty;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| for (c.msgs.items) |*m| {
            if (item == 0 or m.item != item) continue;
            const own = if (m.line > 0)
                try std.fmt.allocPrint(h.gpa, "{s}\n{s}", .{ m.text[0..m.line], outcome })
            else if (whole.len > 0) try h.gpa.dupe(u8, util.cut(whole, max_text)) else continue;
            h.gpa.free(m.text);
            m.text = own;
            freeButtons(h.gpa, m.buttons);
            m.buttons = &.{};
            if (answered) m.note = .{};
            try out.append(a, .{ .conv = try a.dupe(u8, c.name), .msg = try copyMsg(a, m.*) });
        };
        return out.items;
    }

    /// The message kept as inbox item `item`; 0: none.
    pub fn keptAs(h: *History, item: u64) u64 {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| for (c.msgs.items) |m| if (item != 0 and m.note.kept == item) return m.id;
        return 0;
    }

    /// The message `id`, or the one kept as inbox item `kept`.
    pub const Noted = union(enum) { id: u64, kept: u64 };

    /// What a channel did with a message (`Msg.note`).
    pub const Went = union(enum) {
        /// It did not take it. One harness sends again keeps its note: that
        /// was one more try.
        lost: struct { to: []const u8, answer: bool, part: bool = false },
        /// It asked to wait: harness sends it once that is over.
        later: struct { to: []const u8, answer: bool, part: bool = false },
        /// Kept, as inbox item `item` (0: elsewhere); `again`: harness
        /// sends it again, `at` that time (null: at none that is set).
        kept: struct { item: u64, again: bool, at: ?inbox.Again = null },
        /// Sent again at the owner's word it did not get through either.
        still: inbox.Still,
        /// It got through.
        through,
        /// Its item closed without that.
        dropped,
    };

    /// Notes what became of message `which`; returned with its
    /// conversation, copied into `a`, when its note is another now.
    pub fn went(h: *History, a: std.mem.Allocator, which: Noted, how: Went) !?Found {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.convs.items) |c| for (c.msgs.items) |*m| {
            if (switch (which) {
                .id => |id| id == 0 or m.id != id,
                .kept => |item| item == 0 or m.note.kept != item,
            }) continue;
            const was = m.note;
            switch (how) {
                // (what arrived once has arrived, whatever this try brought)
                .lost => |l| if (was.kept == 0 and was.state != .yet) {
                    m.note = .{ .state = .lost, .to = l.to, .answer = l.answer, .part = was.part or l.part };
                } else {
                    m.note.part = was.part or l.part;
                },
                .later => |l| if (was.state == .none) {
                    m.note = .{ .state = .yet, .to = l.to, .answer = l.answer, .part = l.part };
                },
                .kept => |k| {
                    m.note.state = if (k.again) .yet else .lost;
                    m.note.kept = k.item;
                    m.note.again = if (k.again) k.at else null;
                },
                .still => |s| m.note.still = s,
                .through => m.note = .{},
                .dropped => {
                    m.note.state = .lost;
                    m.note.kept = 0;
                    m.note.still = .none;
                    m.note.again = null;
                },
            }
            // (what it says is another: so also with another time, or with its item closed)
            if (m.note.state == was.state and m.note.part == was.part and std.mem.eql(u8, m.note.to, was.to) and std.meta.eql(m.note.still, was.still) and std.meta.eql(m.note.again, was.again) and (m.note.kept != 0) == (was.kept != 0)) return null;
            return .{ .conv = try a.dupe(u8, c.name), .msg = try copyMsg(a, m.*) };
        };
        return null;
    }

    fn copyMsg(a: std.mem.Allocator, m: Msg) !Msg {
        var o = m;
        o.text = try a.dupe(u8, m.text);
        o.via = try a.dupe(u8, m.via);
        o.review = try a.dupe(u8, m.review);
        o.buttons = try dupeButtons(a, m.buttons);
        return o;
    }

    fn dupeButtons(a: std.mem.Allocator, bs: []const [2][]const u8) ![]const [2][]const u8 {
        if (bs.len == 0) return &.{};
        const out = try a.alloc([2][]const u8, bs.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |b| {
                a.free(b[0]);
                a.free(b[1]);
            }
            a.free(out);
        }
        for (bs, out) |b, *o| {
            const label = try a.dupe(u8, b[0]);
            errdefer a.free(label);
            o.* = .{ label, try a.dupe(u8, b[1]) };
            n += 1;
        }
        return out;
    }
};

/// A message as the page reads it; harness's carry `say`, what would be
/// spoken of them, and one with marks `words`, itself without them (for the
/// floating window's line).
pub fn msgJson(out: *std.ArrayList(u8), a: std.mem.Allocator, msg: Msg) !void {
    var m = msg;
    if (m.item != 0) m.text = try withoutHint(a, m.text);
    if (m.review.len > 0) m.text = try withoutReview(a, m.text, m.review);
    try out.print(a, "{{\"id\":{d},\"from\":\"{s}\",\"text\":", .{ m.id, @tagName(m.from) });
    try util.jsonString(out, a, m.text);
    try out.print(a, ",\"at\":{d}", .{m.at});
    if (m.item != 0) try out.print(a, ",\"item\":{d}", .{m.item});
    if (m.urgent) try out.appendSlice(a, ",\"urgent\":true");
    if (m.via.len > 0) {
        try out.appendSlice(a, ",\"via\":");
        try util.jsonString(out, a, m.via);
    }
    if (m.buttons.len > 0) {
        try out.appendSlice(a, ",\"buttons\":[");
        for (m.buttons, 0..) |b, i| {
            if (i > 0) try out.append(a, ',');
            try util.jsonString(out, a, b[0]);
        }
        try out.append(a, ']');
    }
    if (m.from == .harness) {
        try out.appendSlice(a, ",\"say\":");
        try util.jsonString(out, a, try spoken(a, m.text));
        if (m.item == 0 and !m.plain and markdown.hasMarks(m.text)) {
            const bare = try markdown.strip(a, m.text);
            if (!std.mem.eql(u8, bare, m.text)) {
                try out.appendSlice(a, ",\"words\":");
                try util.jsonString(out, a, bare);
            }
        }
        if (m.plain) try out.appendSlice(a, ",\"plain\":true");
    }
    if (m.note.state != .none) {
        try out.appendSlice(a, ",\"note\":");
        try util.jsonString(out, a, try m.note.words(a));
    }
    try out.append(a, '}');
}

/// An item's message without the chat's "(Reply with text …)" line: on the
/// desk the item has its own field, and once it is answered the line asks
/// for nothing.
fn withoutHint(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    for (inbox.reply_hints) |h| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, h)) |at| : (from = at + 1) {
            const line_start = at == 0 or text[at - 1] == '\n';
            const end = at + h.len;
            if (!line_start or (end < text.len and text[end] != '\n')) continue;
            // the line and the break before it (or after it, at the start)
            const cut_from = if (at > 0) at - 1 else at;
            const cut_to = if (at == 0 and end < text.len) end + 1 else end;
            return std.mem.concat(a, u8, &.{ text[0..cut_from], text[cut_to..] });
        }
    }
    return text;
}

/// A save's message without the line that leads to review `id`, as it was
/// asked (apps.reviewLine) or with the link it was sent with: the item has
/// a link of the page's own while it is open, and none once answered. Only
/// the last such line, and only with this very id.
pub fn withoutReview(a: std.mem.Allocator, text: []const u8, id: []const u8) ![]const u8 {
    const own = try apps.reviewLine(a, id);
    const head = own[0..std.mem.indexOfScalar(u8, own, '{').?];
    const link = try std.mem.concat(a, u8, &.{ "/review/", id });
    var end = text.len;
    while (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |at| : (end = at) {
        const line = text[at + 1 .. end];
        if (std.mem.eql(u8, line, own) or (std.mem.startsWith(u8, line, head) and std.mem.endsWith(u8, line, link)))
            return std.mem.concat(a, u8, &.{ text[0..at], text[end..] });
    }
    return text;
}

// ---- what is spoken ----

/// What is said of a reply with a money amount in it (aloud.zig).
pub const amount_on_screen = "A reply with an amount of money in it: it is on screen.";

/// The most of a reply read aloud whole (speech.zig's `max_spoken`).
pub const max_spoken = 400;
const rest_on_screen = " The rest is on screen.";

/// What the desk reads aloud of `text`: all of it up to 400 bytes, else
/// its first two sentences (a line break ends one too) and "The rest is on
/// screen." Markdown marks are not read out.
pub fn spoken(a: std.mem.Allocator, text_in: []const u8) ![]const u8 {
    const text = std.mem.trim(u8, try markdown.strip(a, text_in), " \t\r\n");
    // as on the house's speakers and this computer's (`here`): no money
    // amount is said aloud, whoever is in the room may hear it
    if (aloud.hasAmount(text)) return amount_on_screen;
    if (text.len <= max_spoken) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var sentences: u32 = 0;
    var start: usize = 0;
    while (i < text.len and sentences < 2) : (i += 1) {
        const ch = text[i];
        const ends = ch == '\n' or ((ch == '.' or ch == '!' or ch == '?') and (i + 1 == text.len or text[i + 1] == ' ' or text[i + 1] == '\n'));
        if (!ends) continue;
        const upto = if (ch == '\n') i else i + 1;
        const part = std.mem.trim(u8, text[start..upto], " \t\r\n");
        start = i + 1;
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, part);
        sentences += 1;
    }
    if (out.items.len == 0 or out.items.len > max_spoken) {
        // one long sentence: cut at the last word that fits
        const from = if (out.items.len > 0) out.items else text;
        const cut = util.cut(from, max_spoken);
        const sp = std.mem.lastIndexOfScalar(u8, cut, ' ') orelse cut.len;
        const kept = std.mem.trimEnd(u8, cut[0..sp], " ,;:");
        out = .empty;
        try out.appendSlice(a, kept);
    }
    try out.appendSlice(a, rest_on_screen);
    return out.items;
}

// ---- the state ----

/// What the avatar shows, from harness's facts (the spec's table; the
/// page puts `speaking` between urgent and needs while its voice plays).
pub const State = enum { urgent, needs, working, quiet, resting };

pub const Facts = struct { urgent_items: usize = 0, alerts: usize = 0, open_items: usize = 0, runs: usize = 0, quiet: bool = false };

pub fn stateOf(f: Facts) State {
    if (f.urgent_items > 0 or f.alerts > 0) return .urgent;
    if (f.open_items > 0) return .needs;
    if (f.runs > 0) return .working;
    if (f.quiet) return .quiet;
    return .resting;
}

/// The status card's label of a run: the first words of the owner's own
/// message ("Private message" for a private one; the case for harness's
/// own `note` that wakes one), else what started it.
pub fn runLabel(a: std.mem.Allocator, by: []const u8, text: []const u8, private: bool, note: bool) ![]const u8 {
    if (std.mem.eql(u8, by, "owner")) return (session.Start{ .label = "chat", .by = by, .text = text, .private = private, .job = note }).title(a, null);
    // (a workflow's without its step)
    if (session.Started.of(by)) |s| return std.fmt.allocPrint(a, "{s}: {s}", .{ s.word, s.name[0 .. std.mem.indexOfScalar(u8, s.name, '/') orelse s.name.len] });
    return std.fmt.allocPrint(a, "Run: {s}", .{by});
}

/// Whether that label is the words of the owner's message.
pub fn runSaid(a: std.mem.Allocator, by: []const u8, text: []const u8, private: bool) !bool {
    return std.mem.eql(u8, by, "owner") and try (session.Start{ .label = "chat", .by = by, .text = text, .private = private }).says(a);
}

// ---- files ----

/// A file's ETag: its SHA-256's first 16 bytes, quoted.
pub fn etag(data: []const u8) [34]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &h, .{});
    var out: [34]u8 = undefined;
    out[0] = '"';
    out[33] = '"';
    _ = std.fmt.bufPrint(out[1..33], "{s}", .{std.fmt.bytesToHex(h[0..16].*, .lower)}) catch {};
    return out;
}

/// `state/desk.json`: where the desk app finds harness, and the PATH it
/// runs with (an app opened from the Dock has launchd's short one).
pub fn deskJson(a: std.mem.Allocator, binary: []const u8, port: u16, home: []const u8, version: []const u8, path_var: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"binary\":");
    try util.jsonString(&out, a, binary);
    try out.print(a, ",\"port\":{d},\"home\":", .{port});
    try util.jsonString(&out, a, home);
    try out.appendSlice(a, ",\"version\":");
    try util.jsonString(&out, a, version);
    try out.appendSlice(a, ",\"path\":");
    try util.jsonString(&out, a, path_var);
    try out.appendSlice(a, "}\n");
    return out.items;
}

/// The files of an avatar pack.
pub const Part = enum { still, closed, head, eyes, eyemask };

/// "jpg" or "png" by the image's first bytes; null: neither.
pub fn imageKind(data: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return "jpg";
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "png";
    return null;
}

/// The name part `part` is kept under in `avatars/NAME/`; null: `data`
/// isn't that part (the portraits JPEG or PNG, the eyes and mask PNG).
pub fn packFile(part: Part, data: []const u8) ?[]const u8 {
    return switch (part) {
        .still => if (imageKind(data)) |k| (if (std.mem.eql(u8, k, "jpg")) "still.jpg" else "still.png") else null,
        .closed => if (imageKind(data)) |k| (if (std.mem.eql(u8, k, "jpg")) "closed.jpg" else "closed.png") else null,
        .head => if (data.len > 0) "head.bin" else null,
        .eyes => if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) "eyes.png" else null,
        .eyemask => if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) "eyemask.png" else null,
    };
}

/// What an avatar's folder holds.
pub const Pack = struct { still: ?[]const u8 = null, closed: ?[]const u8 = null, head: ?[]const u8 = null, eyes: ?[]const u8 = null, eyemask: ?[]const u8 = null };

/// `avatar.ini`, naming the files there are.
pub fn avatarIni(a: std.mem.Allocator, p: Pack) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "[avatar]\n");
    inline for (.{ "still", "closed", "head", "eyes", "eyemask" }) |k| if (@field(p, k)) |v| try out.print(a, k ++ " = {s}\n", .{v});
    return out.items;
}

// ---- tests ----

const t = std.testing;

fn tmpPath(tmp: *t.TmpDir, a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), name });
}

test "a_code_works_once_and_expires" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmpPath(&tmp, a, "desk-code");
    var c: Codes = .{};
    const code = try c.issue(t.io, path, 1000);
    // the file holds the code, readable only by its owner, written whole
    // (a temporary file renamed into place: none is left)
    {
        var d = try tmp.dir.openDir(t.io, ".", .{ .iterate = true });
        defer d.close(t.io);
        var it = d.iterate();
        while (try it.next(t.io)) |e| try t.expect(!std.mem.startsWith(u8, e.name, "desk-code.tmp"));
    }
    const text = try tmp.dir.readFileAlloc(t.io, "desk-code", a, .unlimited);
    try t.expectEqualStrings(&code, std.mem.trimEnd(u8, text, "\n"));
    if (@import("builtin").os.tag != .windows) {
        const st = try tmp.dir.statFile(t.io, "desk-code", .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    } else {
        // Windows: a list of its own (not the folder's), with one entry
        const list = try util.accessListText(a, path);
        try t.expect(std.mem.startsWith(u8, list, "D:P"));
        try t.expectEqual(1, std.mem.count(u8, list, "("));
    }
    // a wrong code of the right length, and one of another length: no
    var wrong = code;
    wrong[0] = if (code[0] == 'A') 'B' else 'A';
    try t.expect(!c.take(t.io, path, &wrong, 2000));
    try t.expect(!c.take(t.io, path, code[0..10], 2000));
    // once, and the file goes
    try t.expect(c.take(t.io, path, &code, 2000));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "desk-code", .{}));
    try t.expect(!c.take(t.io, path, &code, 2001));
    // a new one expires after 60 s: refused, and its file deleted
    const two = try c.issue(t.io, path, 10_000);
    try t.expect(!std.mem.eql(u8, &two, &code));
    c.expire(t.io, path, 10_000 + code_ms - 1);
    _ = try tmp.dir.statFile(t.io, "desk-code", .{});
    c.expire(t.io, path, 10_000 + code_ms + 1);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "desk-code", .{}));
    try t.expect(!c.take(t.io, path, &two, 10_000 + code_ms + 2));
    // taken late without a tick between: refused too
    const three = try c.issue(t.io, path, 100_000);
    try t.expect(!c.take(t.io, path, &three, 100_000 + code_ms + 1));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "desk-code", .{}));
}

test "sessions_are_random_and_bounded" {
    var s: Sessions = .{};
    const one = try s.create(t.io);
    const two = try s.create(t.io);
    try t.expect(!std.mem.eql(u8, &one, &two));
    try t.expect(s.valid(t.io, &one));
    try t.expect(s.valid(t.io, &two));
    try t.expect(!s.valid(t.io, ""));
    try t.expect(!s.valid(t.io, one[0..42]));
    var other = one;
    other[5] = if (one[5] == 'A') 'B' else 'A';
    try t.expect(!s.valid(t.io, &other));
    // past 16 the oldest goes
    for (0..Sessions.max - 1) |_| _ = try s.create(t.io);
    try t.expect(!s.valid(t.io, &one));
    try t.expect(s.valid(t.io, &two));
}

test "cookies_are_read_from_the_header" {
    try t.expectEqualStrings("XYZ", cookieOf("a=1; harness_desk=XYZ; b=2", cookie_name).?);
    try t.expectEqualStrings("XYZ", cookieOf("harness_desk=XYZ", cookie_name).?);
    try t.expectEqualStrings("XYZ", cookieOf("  harness_desk = XYZ ;x=y", cookie_name).?);
    try t.expectEqual(null, cookieOf("other_harness_desk=XYZ", cookie_name));
    try t.expectEqual(null, cookieOf("a=1", cookie_name));
    try t.expectEqual(null, cookieOf("", cookie_name));
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("harness_desk=TOKEN; Path=/; HttpOnly; SameSite=Strict", setCookie(&buf, "TOKEN"));
}

fn pushLater(f: *Feed) void {
    f.io.sleep(.fromMilliseconds(150), .awake) catch {};
    f.push("items", "");
}

test "the_feed_answers_at_once_or_waits" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Feed = .init(t.allocator, t.io);
    defer f.deinit();
    f.push("message", "\"conv\":\"main\"");
    f.push("moment", "\"moment\":\"smile\"");
    try t.expectEqual(2, f.last());
    const got = try f.since(a, 0, 25_000, null);
    try t.expectEqual(2, got.seq);
    try t.expectEqual(2, got.events.len);
    try t.expectEqualStrings("{\"seq\":1,\"type\":\"message\",\"conv\":\"main\"}", got.events[0]);
    try t.expectEqualStrings("{\"seq\":2,\"type\":\"moment\",\"moment\":\"smile\"}", got.events[1]);
    try t.expectEqualStrings("{\"seq\":2,\"events\":[{\"seq\":2,\"type\":\"moment\",\"moment\":\"smile\"}]}", try sinceJson(a, try f.since(a, 1, 0, null)));
    // nothing new: empty after the wait
    const empty = try f.since(a, 2, 50, null);
    try t.expectEqual(0, empty.events.len);
    try t.expectEqualStrings("{\"seq\":2,\"events\":[]}", try sinceJson(a, empty));
    // a push from another thread ends the wait
    const th = try std.Thread.spawn(.{}, pushLater, .{&f});
    const started = Io.Clock.awake.now(t.io);
    const later = try f.since(a, 2, 10_000, null);
    th.join();
    try t.expect(started.durationTo(Io.Clock.awake.now(t.io)).toMilliseconds() < 5000);
    try t.expectEqual(1, later.events.len);
    try t.expectEqualStrings("{\"seq\":3,\"type\":\"items\"}", later.events[0]);
    // a stop ends it too
    var stop: std.atomic.Value(bool) = .init(true);
    try t.expectEqual(0, (try f.since(a, 3, 10_000, &stop)).events.len);
}

test "the_feed_answers_late_and_old_cursors_with_reset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Feed = .init(t.allocator, t.io);
    defer f.deinit();
    for (0..Feed.cap + 10) |_| f.push("items", "");
    // from an earlier start (ahead of this one), or older than it keeps
    const ahead = try f.since(a, 9999, 10_000, null);
    try t.expect(ahead.reset);
    try t.expectEqual(Feed.cap + 10, ahead.seq);
    try t.expectEqualStrings("{\"seq\":522,\"reset\":true,\"events\":[]}", try sinceJson(a, ahead));
    try t.expect((try f.since(a, 5, 10_000, null)).reset);
    // the oldest kept is answered whole
    const kept = try f.since(a, 10, 0, null);
    try t.expect(!kept.reset);
    try t.expectEqual(Feed.cap, kept.events.len);
}

test "history_keeps_the_last_50_per_conversation" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: History = .init(t.allocator, t.io);
    defer h.deinit();
    var ids: [60]u64 = undefined;
    for (0..60) |i| ids[i] = try h.add("main", .{ .from = if (i % 2 == 0) .you else .harness, .text = try std.fmt.allocPrint(a, "m{d}", .{i}), .at = @intCast(1000 + i), .via = if (i % 2 == 0) "desk" else "" });
    _ = try h.add("house", .{ .from = .harness, .text = "Front door closed.", .at = 5000, .item = 7, .urgent = true });
    const main = try h.list(a, "main");
    try t.expectEqual(History.per_conv, main.len);
    try t.expectEqualStrings("m10", main[0].text);
    try t.expectEqualStrings("m59", main[49].text);
    try t.expectEqual(ids[59], main[49].id);
    try t.expect(ids[59] > ids[58]);
    try t.expectEqual(0, (try h.list(a, "nowhere")).len);
    const found = (try h.find(a, ids[59])).?;
    try t.expectEqualStrings("main", found.conv);
    try t.expectEqualStrings("m59", found.msg.text);
    try t.expectEqual(null, try h.find(a, ids[0]));
    // as the page reads it, with what harness's own message would say aloud
    var out: std.ArrayList(u8) = .empty;
    try msgJson(&out, a, (try h.list(a, "house"))[0]);
    try t.expectEqualStrings("{\"id\":61,\"from\":\"harness\",\"text\":\"Front door closed.\",\"at\":5000,\"item\":7,\"urgent\":true,\"say\":\"Front door closed.\"}", out.items);
    out.clearRetainingCapacity();
    try msgJson(&out, a, main[48]);
    try t.expectEqualStrings("{\"id\":59,\"from\":\"you\",\"text\":\"m58\",\"at\":1058,\"via\":\"desk\"}", out.items);
    // past 64 conversations the one least lately written goes
    for (0..History.max_convs) |i| _ = try h.add(try std.fmt.allocPrint(a, "t{d}", .{i}), .{ .from = .harness, .text = "x", .at = 1 });
    try t.expectEqual(0, (try h.list(a, "main")).len);
    try t.expectEqual(1, (try h.list(a, "t63")).len);
}

test "a_saves_message_has_no_line_about_its_review_on_the_desk" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "00000000000000aa";
    const link = "http://127.0.0.1:1/s/x/review/";
    for ([_][]const u8{ "{app-review:" ++ id ++ "}", link ++ id }) |end| {
        const line = try std.mem.concat(a, u8, &.{ "Every file in full: ", end });
        try t.expectEqualStrings("Save it?\nDenied, 18:51", try withoutReview(a, try std.mem.concat(a, u8, &.{ "Save it?\n", line, "\nDenied, 18:51" }), id));
        try t.expectEqualStrings("Save it?", try withoutReview(a, try std.mem.concat(a, u8, &.{ "Save it?\n", line }), id));
        // the same words higher up are the app's own, and stay
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ "Save it?\n", line, "\napp.ini" }), try withoutReview(a, try std.mem.concat(a, u8, &.{ "Save it?\n", line, "\napp.ini\n", line }), id));
    }
    // nothing else goes: another review, a line with more in it, a message of no review
    for ([_][]const u8{ "Save it?\nEvery file in full: " ++ link ++ "00000000000000bb", "Save it?\n+ Every file in full: {app-review:" ++ id ++ "}", "Save it?\nEvery file in full: {app-review:" ++ id ++ "} and more", "Save it?" }) |text|
        try t.expectEqualStrings(text, try withoutReview(a, text, id));
    var out: std.ArrayList(u8) = .empty;
    try msgJson(&out, a, .{ .from = .harness, .text = "Save it?\nEvery file in full: {app-review:" ++ id ++ "}", .at = 1, .item = 1 });
    try t.expect(std.mem.indexOf(u8, out.items, "Every file in full") != null);
    out.clearRetainingCapacity();
    try msgJson(&out, a, .{ .from = .harness, .text = "Save it?\nEvery file in full: {app-review:" ++ id ++ "}", .at = 1, .item = 1, .review = id });
    try t.expectEqualStrings("{\"id\":0,\"from\":\"harness\",\"text\":\"Save it?\",\"at\":1,\"item\":1,\"say\":\"Save it?\"}", out.items);
}

test "an_items_message_shows_no_reply_hint_on_the_desk" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try msgJson(&out, a, .{ .id = 3, .from = .harness, .text = "Allow this? [1]\nRun a command (shell): ls\n(Reply with text to deny it and say why.)\nAllowed once, 18:51", .at = 1, .item = 1 });
    try t.expectEqualStrings("{\"id\":3,\"from\":\"harness\",\"text\":\"Allow this? [1]\\nRun a command (shell): ls\\nAllowed once, 18:51\",\"at\":1,\"item\":1,\"say\":\"Allow this? [1]\\nRun a command (shell): ls\\nAllowed once, 18:51\"}", out.items);
    // a part of one, or a question without buttons: no item with it, and the page still shows it as typed
    out.clearRetainingCapacity();
    try msgJson(&out, a, .{ .id = 5, .from = .harness, .text = "rm *.log", .at = 1, .plain = true });
    try t.expect(std.mem.endsWith(u8, out.items, ",\"plain\":true}"));
    try t.expect(std.mem.indexOf(u8, out.items, "\"words\"") == null);
    // a reply with marks: its words without them beside it, for the floating window
    out.clearRetainingCapacity();
    try msgJson(&out, a, .{ .id = 6, .from = .harness, .text = "**Two** flats in `list.txt`.", .at = 1 });
    try t.expect(std.mem.endsWith(u8, out.items, ",\"words\":\"Two flats in list.txt.\"}"));
    out.clearRetainingCapacity();
    try msgJson(&out, a, .{ .id = 7, .from = .harness, .text = "2 * 3 = 6", .at = 1 });
    try t.expect(std.mem.indexOf(u8, out.items, "\"words\"") == null);
    // the last line, or the only one
    try t.expectEqualStrings("Question [2]\nWhich?", try withoutHint(a, "Question [2]\nWhich?\n(Reply with text to answer.)"));
    try t.expectEqualStrings("", try withoutHint(a, "(Reply with text to answer.)"));
    try t.expectEqualStrings("Done", try withoutHint(a, "(Reply with text to use your own version instead.)\nDone"));
    // inside a line it is the item's own text, and a message with no item keeps it
    try t.expectEqualStrings("say (Reply with text to answer.) twice", try withoutHint(a, "say (Reply with text to answer.) twice"));
    out.clearRetainingCapacity();
    try msgJson(&out, a, .{ .id = 4, .from = .you, .text = "(Reply with text to answer.)", .at = 1 });
    try t.expectEqualStrings("{\"id\":4,\"from\":\"you\",\"text\":\"(Reply with text to answer.)\",\"at\":1}", out.items);
}

test "a_note_says_what_of_a_message_arrived" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Note, []const u8 }{
        .{ .{ .to = "Telegram", .answer = true, .part = true }, "" },
        .{ .{ .state = .yet, .to = "Telegram", .answer = true }, "The answer is not delivered to Telegram yet." },
        // when harness sends it again, where a time is set for that
        .{ .{ .state = .yet, .to = "Telegram", .answer = true, .again = .{ .at = "03:49".* }, .kept = 7 }, "The answer is not delivered to Telegram yet; harness sends it again at 03:49." },
        .{ .{ .state = .yet, .to = "Telegram", .again = .{ .at = "03:49".* } }, "Not delivered to Telegram yet; harness sends it again at 03:49." },
        .{ .{ .state = .yet, .to = "Telegram", .answer = true, .part = true, .again = .{ .at = "23:05".* } }, "Only the first part is delivered to Telegram yet; harness sends the rest again at 23:05." },
        .{ .{ .state = .lost, .to = "Telegram", .answer = true }, "The answer was not delivered to Telegram." },
        // nothing sends it again, and it waits in the inbox: what the owner can do
        .{ .{ .state = .lost, .to = "Telegram", .answer = true, .kept = 7 }, "The answer was not delivered to Telegram. Send again under Needs you sends it." },
        .{ .{ .state = .lost, .to = "Telegram", .kept = 7 }, "Not delivered to Telegram. Send again under Needs you sends it." },
        .{ .{ .state = .lost, .to = "WhatsApp", .part = true, .kept = 7 }, "Only the first part was delivered to WhatsApp. Send again under Needs you sends it." },
        .{ .{ .state = .yet, .to = "Telegram", .answer = true, .part = true }, "Only the first part is delivered to Telegram yet." },
        .{ .{ .state = .lost, .to = "WhatsApp", .part = true }, "Only the first part was delivered to WhatsApp." },
        .{ .{ .state = .lost, .part = true }, "Only the first part was delivered." },
        .{ .{ .state = .yet, .to = "Telegram", .answer = true, .still = .answers }, "Still not delivered to Telegram: it answers with an error." },
        // (that time is over: at once)
        .{ .{ .state = .yet, .to = "Telegram", .part = true, .again = .now }, "Only the first part is delivered to Telegram yet; harness sends the rest again now." },
        // and when harness tries again by itself all the same
        .{ .{ .state = .yet, .to = "Telegram", .answer = true, .still = .answers, .again = .{ .at = "14:07".* }, .kept = 7 }, "Still not delivered to Telegram: it answers with an error; harness sends it again at 14:07." },
        .{ .{ .state = .yet, .to = "Telegram", .part = true, .still = .wait, .again = .{ .at = "14:07".* }, .kept = 7 }, "The rest is still not delivered to Telegram: it asked to wait; harness sends it again at 14:07." },
        .{ .{ .state = .yet, .still = .no_channel, .again = .{ .at = "14:07".* } }, "Still not delivered: nothing to send it through; harness sends it again at 14:07." },
        .{ .{ .state = .lost, .to = "WhatsApp", .still = .unreached }, "Still not delivered to WhatsApp: it can't be reached." },
        .{ .{ .state = .lost, .to = "Telegram", .still = .unsent }, "Still not delivered to Telegram: it was not sent." },
        .{ .{ .state = .lost, .to = "Telegram", .part = true, .still = .wait }, "The rest is still not delivered to Telegram: it asked to wait." },
        .{ .{ .state = .lost, .to = "Telegram", .still = .off }, "Still not delivered: Telegram is off." },
        .{ .{ .state = .lost, .to = "Telegram", .still = .unpaired }, "Still not delivered: Telegram is not paired yet." },
        .{ .{ .state = .lost, .still = .no_channel }, "Still not delivered: nothing to send it through." },
        .{ .{ .still = .answers }, "" },
    }) |c| try t.expectEqualStrings(c[1], try c[0].words(a));
    // what arrived has arrived, whatever a later try brings
    var h: History = .init(t.allocator, t.io);
    defer h.deinit();
    const id = try h.add("main", .{ .from = .harness, .text = "A long one.", .at = 100 });
    const first = (try h.went(a, .{ .id = id }, .{ .lost = .{ .to = "Telegram", .answer = true, .part = true } })).?;
    try t.expectEqualStrings("Only the first part was delivered to Telegram.", try first.msg.note.words(a));
    _ = try h.went(a, .{ .id = id }, .{ .kept = .{ .item = 7, .again = true } });
    try t.expect(try h.went(a, .{ .kept = 7 }, .{ .lost = .{ .to = "Telegram", .answer = true, .part = false } }) == null);
    try t.expectEqualStrings("Only the first part is delivered to Telegram yet.", try (try h.list(a, "main"))[0].note.words(a));
    // sent again in vain it says why, once per reason, until it got through
    // or its item is dropped
    const again = (try h.went(a, .{ .kept = 7 }, .{ .still = .answers })).?;
    try t.expectEqualStrings("The rest is still not delivered to Telegram: it answers with an error.", try again.msg.note.words(a));
    try t.expect(try h.went(a, .{ .kept = 7 }, .{ .still = .answers }) == null);
    try t.expect(try h.went(a, .{ .kept = 7 }, .{ .still = .wait }) != null);
    try t.expect(try h.went(a, .{ .kept = 7 }, .{ .still = .wait }) == null);
    try t.expect(try h.went(a, .{ .kept = 7 }, .{ .still = .unreached }) != null);
    _ = try h.went(a, .{ .kept = 7 }, .through);
    try t.expectEqualStrings("", try (try h.list(a, "main"))[0].note.words(a));
    _ = try h.went(a, .{ .id = id }, .{ .lost = .{ .to = "Telegram", .answer = true } });
    _ = try h.went(a, .{ .id = id }, .{ .kept = .{ .item = 8, .again = true } });
    _ = try h.went(a, .{ .kept = 8 }, .{ .still = .unreached });
    const dropped = (try h.went(a, .{ .kept = 8 }, .dropped)).?;
    try t.expectEqualStrings("The answer was not delivered to Telegram.", try dropped.msg.note.words(a));
}

test "long_replies_speak_two_sentences" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Done. The heating is at 21.", try spoken(a, "  Done. The heating is at 21.\n"));
    // a money amount is not read aloud, as on the speakers
    try t.expectEqualStrings(amount_on_screen, try spoken(a, "The invoice is 240 zł, due Friday."));
    const filler: [380]u8 = @splat('x');
    const long = try std.fmt.allocPrint(a, "Three flats match. The cheapest is on Miodowa! Then: {s}. And more.", .{&filler});
    try t.expectEqualStrings("Three flats match. The cheapest is on Miodowa! The rest is on screen.", try spoken(a, long));
    // a line break ends a sentence too
    const lines = try std.fmt.allocPrint(a, "Shortlist\nMiodowa 5, 3900\n{s}", .{&filler});
    try t.expectEqualStrings("Shortlist Miodowa 5, 3900 The rest is on screen.", try spoken(a, lines));
    // one sentence over 400 bytes: cut at a word
    var wl: std.ArrayList(u8) = .empty;
    for (0..100) |_| try wl.appendSlice(a, "word ");
    const words = wl.items;
    const got = try spoken(a, words);
    try t.expect(got.len <= max_spoken + " The rest is on screen.".len);
    try t.expect(std.mem.endsWith(u8, got, "word The rest is on screen."));
}

test "the_state_table" {
    // in the spec's order: urgent, (speaking: the page's), needs you, working, quiet, resting
    try t.expectEqual(State.urgent, stateOf(.{ .urgent_items = 1, .open_items = 3, .runs = 2, .quiet = true }));
    try t.expectEqual(State.urgent, stateOf(.{ .alerts = 1, .quiet = true }));
    try t.expectEqual(State.needs, stateOf(.{ .open_items = 1, .runs = 1, .quiet = true }));
    try t.expectEqual(State.working, stateOf(.{ .runs = 1, .quiet = true }));
    try t.expectEqual(State.quiet, stateOf(.{ .quiet = true }));
    try t.expectEqual(State.resting, stateOf(.{}));
}

test "run_labels_name_who_started_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Find me a two-bedroom near Kazimierz", try runLabel(a, "owner", "Find me a two-bedroom near Kazimierz\nunder 4000", false, false));
    try t.expectEqualStrings("Look up the price of a two-bedroom flat near Kazimierz,…", try runLabel(a, "owner", "Look up the price of a two-bedroom flat near Kazimierz, please, today", false, false));
    try t.expectEqualStrings("chat", try runLabel(a, "owner", " \n", false, false));
    try t.expectEqualStrings("Private message", try runLabel(a, "owner", "Find me a two-bedroom near Kazimierz", true, false));
    const woken = "(harness: case 2: a letter came (Case 1: x). Its page follows.)\nCase 2: Lost parcel\nparty: none\n";
    try t.expectEqualStrings("Case 2: Lost parcel", try runLabel(a, "owner", woken, false, true));
    try t.expectEqualStrings("Private message", try runLabel(a, "owner", woken, true, true));
    // typed by the owner it is the owner's words; another note is its words
    try t.expect(std.mem.startsWith(u8, try runLabel(a, "owner", woken, false, false), "(harness: case 2"));
    try t.expectEqualStrings("(harness: case 2: no page)", try runLabel(a, "owner", "(harness: case 2: no page)\nCase 21: Other\n", false, true));
    try t.expectEqualStrings("Schedule: morning", try runLabel(a, "schedule:morning", "Check the price.", false, false));
    try t.expectEqualStrings("Trigger: leak", try runLabel(a, "trigger:leak", "x", false, false));
    try t.expectEqualStrings("Workflow: water", try runLabel(a, "workflow:water/ask", "x", false, false));
    try t.expectEqualStrings("App: notes", try runLabel(a, "app:notes", "x", false, false));
    try t.expectEqualStrings("Run: member:anna", try runLabel(a, "member:anna", "x", false, false));
    // only the owner's words are said to be theirs
    try t.expect(try runSaid(a, "owner", "Private message", false));
    try t.expect(!try runSaid(a, "owner", "Private message", true));
    try t.expect(!try runSaid(a, "owner", " \n", false));
    try t.expect(!try runSaid(a, "schedule:morning", "Check the price.", false));
}

test "desk_json_names_binary_port_home_version" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("{\"binary\":\"C:\\\\h\\\\harness.exe\",\"port\":47811,\"home\":\"/home/x/.harness\",\"version\":\"0.4.0\",\"path\":\"/usr/local/bin:/usr/bin\"}\n", try deskJson(a, "C:\\h\\harness.exe", 47811, "/home/x/.harness", "0.4.0", "/usr/local/bin:/usr/bin"));
}

test "pack_files_are_checked_by_magic" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const jpg = "\xff\xd8\xff\xe0rest";
    const png = "\x89PNG\r\n\x1a\nrest";
    try t.expectEqualStrings("still.jpg", packFile(.still, jpg).?);
    try t.expectEqualStrings("still.png", packFile(.still, png).?);
    try t.expectEqualStrings("closed.jpg", packFile(.closed, jpg).?);
    try t.expectEqual(null, packFile(.still, "GIF89a"));
    try t.expectEqualStrings("eyes.png", packFile(.eyes, png).?);
    try t.expectEqual(null, packFile(.eyes, jpg));
    try t.expectEqualStrings("eyemask.png", packFile(.eyemask, png).?);
    try t.expectEqualStrings("head.bin", packFile(.head, "{\"v\":1}").?);
    try t.expectEqual(null, packFile(.head, ""));
    try t.expectEqualStrings("[avatar]\nstill = still.jpg\nhead = head.bin\neyes = eyes.png\n", try avatarIni(a, .{ .still = "still.jpg", .head = "head.bin", .eyes = "eyes.png" }));
    try t.expectEqualStrings("[avatar]\nstill = still.png\nclosed = closed.jpg\nhead = head.bin\neyes = eyes.png\neyemask = eyemask.png\n", try avatarIni(a, .{ .still = "still.png", .closed = "closed.jpg", .head = "head.bin", .eyes = "eyes.png", .eyemask = "eyemask.png" }));
    // an etag is the same for the same bytes, quoted
    const e1 = etag("abc");
    try t.expectEqual('"', e1[0]);
    try t.expectEqual('"', e1[33]);
    try t.expectEqualStrings(&e1, &etag("abc"));
    try t.expect(!std.mem.eql(u8, &e1, &etag("abd")));
}

test "buttons_are_kept_labels_shown_and_an_edit_drops_them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: History = .init(t.allocator, t.io);
    defer h.deinit();
    const id = try h.add("main", .{ .from = .harness, .text = "Vitamin D at 08:00.", .at = 100, .chan = 900, .buttons = &.{.{ "Taken", "mtok:taken" }} });
    var out: std.ArrayList(u8) = .empty;
    try msgJson(&out, a, (try h.list(a, "main"))[0]);
    try t.expect(std.mem.indexOf(u8, out.items, "\"buttons\":[\"Taken\"]") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "mtok") == null);
    try t.expect(std.mem.indexOf(u8, out.items, "900") == null);
    const found = (try h.find(a, id)).?;
    try t.expectEqual(900, found.msg.chan);
    try t.expectEqualStrings("mtok:taken", found.msg.buttons[0][1]);
    const edited = (try h.edit(a, .{ .chan = 900 }, "Taken at 08:01.")).?;
    try t.expectEqualStrings("main", edited.conv);
    try t.expectEqual(id, edited.msg.id);
    const again = (try h.list(a, "main"))[0];
    try t.expectEqualStrings("Taken at 08:01.", again.text);
    try t.expectEqual(0, again.buttons.len);
    out.clearRetainingCapacity();
    try msgJson(&out, a, again);
    try t.expect(std.mem.indexOf(u8, out.items, "\"buttons\"") == null);
    // a clear keeps the text
    _ = try h.add("main", .{ .from = .harness, .text = "Pick one.", .at = 101, .chan = 901, .buttons = &.{.{ "Yes", "r1-x:1" }} });
    _ = (try h.edit(a, .{ .chan = 901 }, null)).?;
    try t.expectEqualStrings("Pick one.", (try h.list(a, "main"))[1].text);
    try t.expectEqual(null, try h.edit(a, .{ .chan = 902 }, null));
    try t.expectEqual(null, try h.edit(a, .{ .chan = 0 }, null));
}
