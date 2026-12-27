//! WhatsApp, beside Telegram, through Meta's WhatsApp Business Cloud API (a
//! personal WhatsApp account has no API). Three parts:
//!
//! - `Hook`: the webhook, a small HTTP listener (127.0.0.1 by default,
//!   behind the owner's own tunnel or reverse proxy for https). A `GET` is
//!   Meta's handshake: `hub.challenge` goes back only with the right
//!   `hub.verify_token`. Every `POST` must carry `X-Hub-Signature-256`, the
//!   HMAC-SHA256 of its raw body with the app secret, compared in constant
//!   time before the body is parsed; an unsigned or wrongly signed one is
//!   refused and logged.
//! - `Api`: the Graph API's `POST /{version}/{phone-number-id}/messages`:
//!   text (split at 4,096), reply buttons (at most 3, titles at most 20
//!   characters) and, past three choices, lists (at most 10 rows each).
//! - `Bridge`: the glue with the core. One conversation per number of the
//!   owner's (`whatsappChat`), the same gate, log and queue as Telegram; a
//!   member's number goes the way a member's Telegram account does. Posts
//!   to a number go out only within its 24-hour window (since its last
//!   message): past it only an approved template may be sent, which
//!   harness doesn't, so posts and questions for the owner go to main.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sock = @import("sock.zig");
const httpguard = @import("httpguard.zig");
const http = @import("http.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const config = @import("config.zig");
const log_mod = @import("log.zig");
const conversations = @import("conversations.zig");
const telegram = @import("telegram.zig");
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const Channel = core_mod.Channel;
const Place = core_mod.Place;
const Sent = core_mod.Sent;

/// A text message's limit (WhatsApp counts characters; a character takes
/// at least a byte).
pub const max_text = 4096;
/// An interactive message's body.
pub const max_body = 1024;
pub const max_buttons = 3;
pub const max_title = 20;
pub const max_rows = 10;
pub const max_row_title = 24;
/// The customer-service window: free-form messages only this long after
/// the number's last message (a minute is kept in hand).
pub const window_s: i64 = 24 * 3600 - 60;
/// A webhook post past this is refused unread.
pub const max_post = 1 << 20;
/// A message sent longer ago than this is not taken: Meta's signature has
/// no time in it, so an old signed post may be a captured one sent again.
pub const max_age_s: i64 = 3600;
/// How far ahead of this machine's clock a message's time may be.
pub const max_ahead_s: i64 = 300;
/// The most message ids kept (state/whatsapp-seen); ids older than
/// `max_age_s` go first.
pub const max_seen = 2048;

/// The chat id of a number (see conversations.whatsappChat).
pub const chatOf = conversations.whatsappChat;
pub const numberOf = conversations.whatsappNumber;

/// A message's id as the core keeps it: from Meta's `wamid.…`, the first
/// 62 bits of its SHA-256 (never 0), the same after a restart.
pub fn msgId(wamid: []const u8) i64 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wamid, &h, .{});
    const v = std.mem.readInt(u64, h[0..8], .big) >> 2;
    return @intCast(if (v == 0) 1 else v);
}

/// `s` cut to at most `max` characters (a byte that isn't UTF-8: one).
pub fn cutChars(s: []const u8, max: usize) []const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < max) : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        i += len;
    }
    return s[0..i];
}

/// How a question's buttons (label, data) go: reply buttons, or a list.
pub const Fit = struct {
    list: bool,
    items: []const [2][]const u8,
};

/// Up to three as reply buttons. An approval offering all of Allow once,
/// Allow 24 h, Always and Deny drops Always (a rule for good is made on
/// the desk or in Telegram, where its line is shown); any other four or
/// more go as lists, all of them (`sendButtons` sends ten a message).
pub fn fit(a: std.mem.Allocator, bs: []const [2][]const u8) !Fit {
    if (bs.len <= max_buttons) return .{ .list = false, .items = bs };
    var approval = bs.len == 4;
    for (bs) |b| {
        const key = b[1][(std.mem.lastIndexOfScalar(u8, b[1], ':') orelse b[1].len -| 1) + 1 ..];
        var known = false;
        for ([_][]const u8{ "once", "day", "always", "deny" }) |k| known = known or std.mem.eql(u8, key, k);
        approval = approval and known;
    }
    if (approval) {
        var out: std.ArrayList([2][]const u8) = .empty;
        for (bs) |b| if (!std.mem.endsWith(u8, b[1], ":always")) try out.append(a, b);
        if (out.items.len == max_buttons) return .{ .list = false, .items = out.items };
    }
    return .{ .list = true, .items = bs };
}

/// The labels cut to `max` characters; when two come out the same (WhatsApp
/// wants them apart), each gets its number in front.
pub fn titles(a: std.mem.Allocator, items: []const [2][]const u8, max: usize) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |b, *o| o.* = cutChars(std.mem.trim(u8, b[0], " \t\r\n"), max);
    var same = false;
    for (out, 0..) |x, i| for (out[i + 1 ..]) |y| {
        same = same or std.mem.eql(u8, x, y);
    };
    if (same) for (items, out, 1..) |b, *o, n| {
        o.* = cutChars(try std.fmt.allocPrint(a, "{d}. {s}", .{ n, std.mem.trim(u8, b[0], " \t\r\n") }), max);
    };
    return out;
}

/// `text` as what goes in plain messages first (`head`, "" for none) and
/// the last `max` bytes at most (`tail`), cut after a line break near its
/// start where there is one.
pub fn lastPart(text: []const u8, max: usize) struct { head: []const u8, tail: []const u8 } {
    if (text.len <= max) return .{ .head = "", .tail = text };
    var start = text.len - max;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    const look = text[start..@min(text.len, start + max / 5)];
    if (std.mem.indexOfScalar(u8, look, '\n')) |k| start += k + 1;
    return .{ .head = text[0..start], .tail = text[start..] };
}

// ---- the Graph API ----

pub const ApiError = error{
    /// Past the number's 24-hour window (Meta's 131047, or known here).
    OutsideWindow,
    /// Told to slow down.
    RateLimited,
    /// Any other refusal.
    WhatsAppRefused,
    BadReply,
};

/// `POST /{version}/{phone-number-id}/messages`, one call at a time.
pub const Api = struct {
    gpa: std.mem.Allocator,
    io: Io,
    http: http.Client,
    /// The address, its own copy (the settings are replaced on /reload).
    base: []u8,
    /// "/v27.0/ID/messages".
    path: []u8,
    token: []const u8,
    /// Set: a call going ends soon, and none starts (harness stops).
    stop: ?*const std.atomic.Value(bool) = null,
    mutex: Io.Mutex = .init,
    /// The last refusal's code (Meta's `error.code`), for the log.
    last_code: i64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, api: []const u8, version: []const u8, phone_id: []const u8, token: []const u8) !Api {
        const base = try gpa.dupe(u8, api);
        errdefer gpa.free(base);
        const target = try http.Target.parse(base);
        // the tests reach the stand-in only, never Meta
        if (builtin.is_test and std.mem.endsWith(u8, target.host, "facebook.com")) return error.RealApiInTest;
        const path = try std.fmt.allocPrint(gpa, "/{s}/{s}/messages", .{ version, phone_id });
        return .{ .gpa = gpa, .io = io, .http = .init(gpa, io, target), .base = base, .path = path, .token = token };
    }

    pub fn deinit(p: *Api) void {
        p.http.deinit();
        p.gpa.free(p.base);
        p.gpa.free(p.path);
    }

    /// Sends one message (`kind_json`: `"type":…` and its object); returns
    /// its `wamid` (in `a`).
    fn post(p: *Api, a: std.mem.Allocator, to: u64, kind_json: []const u8) ![]const u8 {
        const body = try std.fmt.allocPrint(a, "{{\"messaging_product\":\"whatsapp\",\"recipient_type\":\"individual\",\"to\":\"{d}\",{s}}}", .{ to, kind_json });
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (p.stop) |f| if (f.load(.acquire)) return error.Stopping;
        var resp = try p.http.send(.{ .path = p.path, .body = body, .key = p.token, .resend = false, .limits = .{ .idle_ms = 30_000, .total_ms = 60_000, .stop = p.stop } });
        defer resp.deinit();
        const got = try resp.readAll(a, 1 << 20);
        const v = jv.parse(a, got) orelse return error.BadReply;
        if (resp.status >= 200 and resp.status < 300) {
            const msgs = jv.arr(jv.get(v, "messages")) orelse return error.BadReply;
            if (msgs.len == 0) return error.BadReply;
            return jv.str(jv.get(msgs[0], "id")) orelse error.BadReply;
        }
        const code = jv.int(jv.at(v, &.{ "error", "code" })) orelse 0;
        p.last_code = code;
        if (code == 131047) return error.OutsideWindow;
        if (resp.status == 429 or code == 130429 or code == 131056 or code == 80007) return error.RateLimited;
        return error.WhatsAppRefused;
    }

    pub fn text(p: *Api, a: std.mem.Allocator, to: u64, body: []const u8) ![]const u8 {
        var j: std.ArrayList(u8) = .empty;
        try j.appendSlice(a, "\"type\":\"text\",\"text\":{\"preview_url\":false,\"body\":");
        try util.jsonString(&j, a, body);
        try j.append(a, '}');
        return p.post(a, to, j.items);
    }

    /// Reply buttons (at most 3; their titles as `titles` makes them).
    pub fn buttons(p: *Api, a: std.mem.Allocator, to: u64, body: []const u8, items: []const [2][]const u8) ![]const u8 {
        const ts = try titles(a, items, max_title);
        var j: std.ArrayList(u8) = .empty;
        try j.appendSlice(a, "\"type\":\"interactive\",\"interactive\":{\"type\":\"button\",\"body\":{\"text\":");
        try util.jsonString(&j, a, body);
        try j.appendSlice(a, "},\"action\":{\"buttons\":[");
        for (items[0..@min(items.len, max_buttons)], ts[0..@min(items.len, max_buttons)], 0..) |b, title, i| {
            if (i > 0) try j.append(a, ',');
            try j.appendSlice(a, "{\"type\":\"reply\",\"reply\":{\"id\":");
            try util.jsonString(&j, a, b[1]);
            try j.appendSlice(a, ",\"title\":");
            try util.jsonString(&j, a, title);
            try j.appendSlice(a, "}}");
        }
        try j.appendSlice(a, "]}}");
        return p.post(a, to, j.items);
    }

    /// A list of choices (at most 10 rows); a label cut for its title goes
    /// whole, as far as it fits, in the row's description.
    pub fn list(p: *Api, a: std.mem.Allocator, to: u64, body: []const u8, items: []const [2][]const u8) ![]const u8 {
        const ts = try titles(a, items, max_row_title);
        var j: std.ArrayList(u8) = .empty;
        try j.appendSlice(a, "\"type\":\"interactive\",\"interactive\":{\"type\":\"list\",\"body\":{\"text\":");
        try util.jsonString(&j, a, body);
        try j.appendSlice(a, "},\"action\":{\"button\":\"Choose\",\"sections\":[{\"title\":\"Choices\",\"rows\":[");
        for (items[0..@min(items.len, max_rows)], ts[0..@min(items.len, max_rows)], 0..) |b, title, i| {
            if (i > 0) try j.append(a, ',');
            try j.appendSlice(a, "{\"id\":");
            try util.jsonString(&j, a, b[1]);
            try j.appendSlice(a, ",\"title\":");
            try util.jsonString(&j, a, title);
            const label = std.mem.trim(u8, b[0], " \t\r\n");
            if (title.len < label.len) {
                try j.appendSlice(a, ",\"description\":");
                try util.jsonString(&j, a, cutChars(label, 72));
            }
            try j.append(a, '}');
        }
        try j.appendSlice(a, "]}]}}");
        return p.post(a, to, j.items);
    }
};

// ---- the webhook ----

/// What a webhook post brought: a message from a number.
pub const Event = struct {
    from: u64,
    /// Its `wamid`.
    id: []const u8,
    /// When it was sent (seconds); 0: not said.
    at: i64 = 0,
    kind: Kind,
    /// A text's words; a press's button (or list row) id.
    text: []const u8 = "",
    /// The message it answers (`context.id`): a press's message.
    context: []const u8 = "",
    /// Forwarded: someone else's words.
    forwarded: bool = false,
    /// Meta's type of it ("image", "audio", …).
    type: []const u8 = "",

    pub const Kind = enum { text, press, other };
};

/// A delivery Meta says failed (`statuses`), for the log.
pub const Failed = struct { code: i64 };

pub const Parsed = struct { events: []const Event, failed: []const Failed };

/// The messages and failed deliveries of a webhook post for phone number
/// `phone_id`; another number's (the same app may serve several) and
/// anything that isn't a message are left out.
pub fn parse(a: std.mem.Allocator, body: []const u8, phone_id: []const u8) !Parsed {
    var events: std.ArrayList(Event) = .empty;
    var failed: std.ArrayList(Failed) = .empty;
    const v = jv.parse(a, body) orelse return error.BadPost;
    if (!std.mem.eql(u8, jv.str(jv.get(v, "object")) orelse "", "whatsapp_business_account")) return error.BadPost;
    for (jv.arr(jv.get(v, "entry")) orelse &.{}) |entry| for (jv.arr(jv.get(entry, "changes")) orelse &.{}) |change| {
        if (!std.mem.eql(u8, jv.str(jv.get(change, "field")) orelse "", "messages")) continue;
        const value = jv.get(change, "value") orelse continue;
        if (!std.mem.eql(u8, jv.str(jv.at(value, &.{ "metadata", "phone_number_id" })) orelse "", phone_id)) continue;
        for (jv.arr(jv.get(value, "messages")) orelse &.{}) |m| {
            const from_s = jv.str(jv.get(m, "from")) orelse continue;
            if (from_s.len == 0 or from_s.len > 15) continue;
            const from = std.fmt.parseInt(u64, from_s, 10) catch continue;
            const ty = jv.str(jv.get(m, "type")) orelse "";
            var ev: Event = .{
                .from = from,
                .id = jv.str(jv.get(m, "id")) orelse continue,
                .at = std.fmt.parseInt(i64, jv.str(jv.get(m, "timestamp")) orelse "0", 10) catch 0,
                .kind = .other,
                .context = jv.str(jv.at(m, &.{ "context", "id" })) orelse "",
                .forwarded = (jv.boolean(jv.at(m, &.{ "context", "forwarded" })) orelse false) or (jv.boolean(jv.at(m, &.{ "context", "frequently_forwarded" })) orelse false),
                .type = ty,
            };
            if (std.mem.eql(u8, ty, "text")) {
                ev.kind = .text;
                ev.text = jv.str(jv.at(m, &.{ "text", "body" })) orelse "";
            } else if (std.mem.eql(u8, ty, "interactive")) {
                const it = jv.get(m, "interactive");
                const sub = jv.str(jv.get(it, "type")) orelse "";
                const id = if (std.mem.eql(u8, sub, "button_reply")) jv.str(jv.at(it, &.{ "button_reply", "id" })) else if (std.mem.eql(u8, sub, "list_reply")) jv.str(jv.at(it, &.{ "list_reply", "id" })) else null;
                if (id) |x| {
                    ev.kind = .press;
                    ev.text = x;
                }
            }
            try events.append(a, ev);
        }
        for (jv.arr(jv.get(value, "statuses")) orelse &.{}) |st| {
            if (!std.mem.eql(u8, jv.str(jv.get(st, "status")) orelse "", "failed")) continue;
            const errs = jv.arr(jv.get(st, "errors")) orelse &.{};
            try failed.append(a, .{ .code = if (errs.len > 0) jv.int(jv.get(errs[0], "code")) orelse 0 else 0 });
        }
    };
    return .{ .events = events.items, .failed = failed.items };
}

/// Where a webhook's messages go, on the request's thread, after Meta was
/// answered.
pub const Sink = struct {
    ctx: *anyopaque,
    take: *const fn (ctx: *anyopaque, a: std.mem.Allocator, events: []const Event) void,
};

pub const HookOptions = struct {
    /// `[whatsapp] listen` (config.parseListen's rules; port 0: a free one,
    /// for the tests).
    listen: []const u8,
    path: []const u8,
    /// Only their SHA-256 (the verify token) or the key itself (the app
    /// secret, for the HMAC) is kept.
    app_secret: []const u8,
    verify_token: []const u8,
    phone_id: []const u8,
    sink: Sink,
    log: ?*log_mod.Log = null,
    head_ms: u32 = 10_000,
    idle_ms: u32 = 30_000,
    max_connections: u32 = 16,
};

const Refusal = enum { route, signature, verify, size, post, stopping };

pub const Hook = struct {
    gpa: std.mem.Allocator,
    io: Io,
    listener: sock.Listener,
    port: u16,
    addr_buf: [64]u8 = undefined,
    addr_len: usize = 0,
    wake_host: [48]u8 = undefined,
    wake_len: usize = 0,
    path_buf: [64]u8 = undefined,
    path_len: usize = 0,
    phone_buf: [32]u8 = undefined,
    phone_len: usize = 0,
    /// The app secret (the HMAC's key) and the verify token's SHA-256.
    secret: []u8,
    verify_digest: [32]u8,
    sink: Sink,
    log: ?*log_mod.Log,
    head_ms: u32,
    idle_ms: u32,
    max_connections: u32,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    mutex: Io.Mutex = .init,
    /// When a refusal of each kind was last logged (one line a minute a
    /// kind), and how many came since.
    last_refusal_ms: [6]i64 = @splat(-std.math.maxInt(i32)),
    refused_since: [6]u32 = @splat(0),

    pub fn start(gpa: std.mem.Allocator, io: Io, o: HookOptions) !*Hook {
        var ip = config.parseListen(o.listen) orelse return error.BadAddress;
        if (o.app_secret.len == 0 or o.verify_token.len == 0) return error.NoSecret;
        if (o.path.len > 64 or o.phone_id.len > 32) return error.BadAddress;
        const listener = try sock.Listener.openOn(ip);
        errdefer listener.close();
        switch (ip) {
            .ip4 => |*x| x.port = listener.port,
            .ip6 => |*x| x.port = listener.port,
        }
        const h = try gpa.create(Hook);
        errdefer gpa.destroy(h);
        h.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.port,
            .secret = try gpa.dupe(u8, o.app_secret),
            .verify_digest = undefined,
            .sink = o.sink,
            .log = o.log,
            .head_ms = o.head_ms,
            .idle_ms = o.idle_ms,
            .max_connections = o.max_connections,
        };
        std.crypto.hash.sha2.Sha256.hash(o.verify_token, &h.verify_digest, .{});
        @memcpy(h.path_buf[0..o.path.len], o.path);
        h.path_len = o.path.len;
        @memcpy(h.phone_buf[0..o.phone_id.len], o.phone_id);
        h.phone_len = o.phone_id.len;
        h.addr_len = (std.fmt.bufPrint(&h.addr_buf, "{f}", .{ip}) catch return error.BadAddress).len;
        const host = h.addr_buf[0 .. std.mem.lastIndexOfScalar(u8, h.addr_buf[0..h.addr_len], ':') orelse 0];
        const bare = std.mem.trim(u8, host, "[]");
        @memcpy(h.wake_host[0..bare.len], bare);
        h.wake_len = bare.len;
        if (h.log) |l| l.write(.chat, false, .{ .event = "whatsapp webhook listening", .address = h.address() }) catch {};
        h.thread = try std.Thread.spawn(.{}, acceptLoop, .{h});
        return h;
    }

    pub fn address(h: *const Hook) []const u8 {
        return h.addr_buf[0..h.addr_len];
    }

    /// Stops listening and waits for every post going to end, however
    /// long: a post's thread reads its socket only while it isn't stopping,
    /// and the sink's sends end soon once it is (Bridge.stopHook), so
    /// nothing is left that touches the hook or the sink after this.
    pub fn stop(h: *Hook) void {
        h.stopping.store(true, .release);
        if (sock.connect(h.io, h.wake_host[0..h.wake_len], h.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        if (h.thread) |th| th.join();
        while (h.active.load(.acquire) > 0) h.io.sleep(.fromMilliseconds(5), .awake) catch {};
        h.listener.close();
        if (h.log) |l| l.write(.chat, false, .{ .event = "whatsapp webhook stopped" }) catch {};
        std.crypto.secureZero(u8, h.secret);
        h.gpa.free(h.secret);
        h.gpa.destroy(h);
    }

    fn acceptLoop(h: *Hook) void {
        while (!h.stopping.load(.acquire)) {
            const got = h.listener.acceptWithin(h.io, 500, &h.stopping) catch {
                h.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            const conn = got orelse continue;
            if (h.stopping.load(.acquire) or h.active.load(.acquire) >= h.max_connections) {
                sock.closeHandle(conn);
                continue;
            }
            _ = h.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ h, conn }) catch {
                sock.closeHandle(conn);
                _ = h.active.fetchSub(1, .acq_rel);
                continue;
            };
            th.detach();
        }
    }

    fn serve(h: *Hook, conn: sock.Handle) void {
        defer {
            sock.closeHandle(conn);
            _ = h.active.fetchSub(1, .acq_rel);
        }
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [4 * 1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(h.io, conn, &rbuf, &wbuf, h.head_ms);
        var server = httpguard.Server.init(&sk.reader, &sk.writer);
        var first = true;
        // stopping, a request already here is still answered (a post: 503,
        // for Meta to send again); waiting for one ends within 100 ms (the
        // socket's stop flag), and the connection with it
        while (true) {
            const wait = if (first) h.head_ms else h.idle_ms;
            sk.setLimits(wait, wait, &h.stopping);
            var req = server.receiveHead() catch return;
            first = false;
            sk.setLimits(h.head_ms, h.head_ms, &h.stopping);
            var arena_state = std.heap.ArenaAllocator.init(h.gpa);
            defer arena_state.deinit();
            const keep = h.handle(arena_state.allocator(), &req) catch return;
            if (!keep) return;
        }
    }

    fn handle(h: *Hook, a: std.mem.Allocator, req: *std.http.Server.Request) !bool {
        const target = req.head.target;
        const q = std.mem.indexOfScalar(u8, target, '?');
        const path = target[0 .. q orelse target.len];
        if (!std.mem.eql(u8, path, h.path_buf[0..h.path_len])) return h.refuse(req, .route, .not_found);
        if (req.head.method == .GET) {
            const query = if (q) |i| target[i + 1 ..] else "";
            const mode = try queryValue(a, query, "hub.mode") orelse "";
            const token = try queryValue(a, query, "hub.verify_token") orelse "";
            const challenge = try queryValue(a, query, "hub.challenge") orelse "";
            var got: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(token, &got, .{});
            const right = std.crypto.timing_safe.eql([32]u8, got, h.verify_digest);
            if (!right or !std.mem.eql(u8, mode, "subscribe") or !plainChallenge(challenge)) return h.refuse(req, .verify, .forbidden);
            if (h.log) |l| l.write(.chat, false, .{ .event = "whatsapp webhook verified" }) catch {};
            return respond(req, .ok, challenge, "text/plain");
        }
        if (req.head.method != .POST) return h.refuse(req, .route, .method_not_allowed);
        // the signature, taken before the body is read (its head goes then)
        var sig: [32]u8 = undefined;
        const signed = signatureOf(req, &sig);
        var body_buf: [8192]u8 = undefined;
        if (req.head.content_length) |n| if (n > max_post) {
            httpguard.drain(req, 4 << 20);
            return h.refuse(req, .size, .payload_too_large);
        };
        const body = httpguard.readAll(req, a, &body_buf, max_post) catch |e| switch (e) {
            error.StreamTooLong => return h.refuse(req, .size, .payload_too_large),
            else => return false,
        };
        // compared in time that doesn't depend on where they differ, before
        // anything of the body is parsed
        var want: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&want, body, h.secret);
        if (!signed or !std.crypto.timing_safe.eql([32]u8, want, sig)) return h.refuse(req, .signature, .unauthorized);
        const got = parse(a, body, h.phone_buf[0..h.phone_len]) catch return h.refuse(req, .post, .bad_request);
        // stopping: Meta sends it again later (and it is taken then)
        if (h.stopping.load(.acquire)) return h.refuse(req, .stopping, .service_unavailable);
        // Meta is answered first: it sends again what isn't answered soon
        const keep = try respond(req, .ok, "ok", "text/plain");
        for (got.failed) |f| if (h.log) |l| l.write(.chat, false, .{ .event = "whatsapp not delivered", .code = f.code }) catch {};
        if (got.events.len > 0) h.sink.take(h.sink.ctx, a, got.events);
        return keep;
    }

    /// Refused, the connection ended; logged once a minute a kind, with how
    /// many came since, and nothing of what came in.
    fn refuse(h: *Hook, req: *std.http.Server.Request, why: Refusal, status: std.http.Status) !bool {
        const i = @backingInt(why);
        const line = blk: {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            const now = Io.Clock.awake.now(h.io).toMilliseconds();
            h.refused_since[i] += 1;
            if (now - h.last_refusal_ms[i] < 60 * 1000) break :blk null;
            h.last_refusal_ms[i] = @intCast(now);
            defer h.refused_since[i] = 0;
            break :blk h.refused_since[i];
        };
        if (line) |n| if (h.log) |l| l.write(.chat, false, .{ .event = "whatsapp webhook refused", .why = @tagName(why), .status = @backingInt(status), .count = n }) catch {};
        try req.respond("", .{ .status = status, .keep_alive = false, .extra_headers = &.{.{ .name = "cache-control", .value = "no-store" }} });
        return false;
    }
};

fn respond(req: *std.http.Server.Request, status: std.http.Status, body: []const u8, ct: []const u8) !bool {
    const keep = req.head.keep_alive;
    try req.respond(body, .{ .status = status, .keep_alive = keep, .extra_headers = &.{ .{ .name = "content-type", .value = ct }, .{ .name = "cache-control", .value = "no-store" } } });
    return keep;
}

/// `X-Hub-Signature-256: sha256=HEX` as its 32 bytes; false when there is
/// none or it isn't that.
fn signatureOf(req: *const std.http.Server.Request, out: *[32]u8) bool {
    var it = req.iterateHeaders();
    while (it.next()) |hd| {
        if (!std.ascii.eqlIgnoreCase(hd.name, "x-hub-signature-256")) continue;
        const v = std.mem.trim(u8, hd.value, " ");
        if (v.len != 7 + 64 or !std.ascii.eqlIgnoreCase(v[0..7], "sha256=")) return false;
        _ = std.fmt.hexToBytes(out, v[7..]) catch return false;
        return true;
    }
    return false;
}

/// A challenge to send back: letters, digits, `-`, `_` and `.`, 1 to 128.
fn plainChallenge(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    return true;
}

/// Query parameter `name`'s value, percent-decoded (`+` a space); null
/// when it isn't there.
fn queryValue(a: std.mem.Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '+') {
                try out.append(a, ' ');
            } else if (raw[i] == '%' and i + 2 < raw.len) {
                const b = std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch {
                    try out.append(a, raw[i]);
                    continue;
                };
                try out.append(a, b);
                i += 2;
            } else try out.append(a, raw[i]);
        }
        return out.items;
    }
    return null;
}

// ---- the bridge ----

/// The three stored secrets.
pub const Keys = struct { token: []const u8, app_secret: []const u8, verify_token: []const u8 };

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: Io,
    core: *Core,
    api: Api,
    keys: Keys,
    /// [whatsapp]'s settings as harness started (own copies).
    phone_id: []u8,
    listen_addr: []u8,
    path: []u8,
    owners: []u64,
    members: []u64,
    hook: ?*Hook = null,
    /// The channel WhatsApp sits beside (Telegram's, or the desk's).
    inner: Channel = undefined,
    mutex: Io.Mutex = .init,
    /// Each number's last message (seconds), kept in state/whatsapp.
    windows: std.ArrayList(Window) = .empty,
    /// The messages taken (msgId of their wamid, and when they were sent)
    /// within the last `max_age_s`, kept in state/whatsapp-seen: Meta may
    /// send one twice, and a captured post may be sent again, also after
    /// a restart. Under seen_mutex.
    seen: std.ArrayList(Seen) = .empty,
    seen_mutex: Io.Mutex = .init,
    state_path: []u8,
    seen_path: []u8,
    /// Set when harness stops: no send starts, one going ends soon.
    stopping: std.atomic.Value(bool) = .init(false),

    const Window = struct { number: u64, at: i64 };
    const Seen = struct { id: i64, at: i64 };

    pub fn init(gpa: std.mem.Allocator, io: Io, c: *Core, keys: Keys) !*Bridge {
        const w = c.cfg.whatsapp;
        var ob: [config.max_whatsapp_numbers]u64 = undefined;
        var mb: [config.max_whatsapp_numbers]u64 = undefined;
        const owners = config.parsePhones(w.owner, &ob) orelse return error.BadSettings;
        const members = config.parsePhones(w.members, &mb) orelse return error.BadSettings;
        const b = try gpa.create(Bridge);
        errdefer gpa.destroy(b);
        var api = try Api.init(gpa, io, w.api, w.version, w.phone_number_id, keys.token);
        errdefer api.deinit();
        b.* = .{
            .gpa = gpa,
            .io = io,
            .core = c,
            .api = api,
            .keys = keys,
            .phone_id = try gpa.dupe(u8, w.phone_number_id),
            .listen_addr = try gpa.dupe(u8, w.listen),
            .path = try gpa.dupe(u8, w.path),
            .owners = try gpa.dupe(u64, owners),
            .members = try gpa.dupe(u64, members),
            .state_path = try std.fs.path.join(gpa, &.{ c.paths.state, "whatsapp" }),
            .seen_path = try std.fs.path.join(gpa, &.{ c.paths.state, "whatsapp-seen" }),
        };
        b.api.stop = &b.stopping;
        b.load();
        b.loadSeen();
        b.retire();
        return b;
    }

    /// Stops the webhook (before the core closes: it talks to the core).
    /// From now on no message goes to WhatsApp and one going ends soon, so
    /// the webhook's posts end and the core's threads don't wait on Meta.
    pub fn stopHook(b: *Bridge) void {
        b.stopping.store(true, .release);
        if (b.hook) |h| h.stop();
        b.hook = null;
    }

    /// After the core closed (its threads send through the bridge until then).
    pub fn deinit(b: *Bridge) void {
        b.stopHook();
        b.api.deinit();
        b.gpa.free(b.phone_id);
        b.gpa.free(b.listen_addr);
        b.gpa.free(b.path);
        b.gpa.free(b.owners);
        b.gpa.free(b.members);
        b.gpa.free(b.state_path);
        b.gpa.free(b.seen_path);
        b.windows.deinit(b.gpa);
        b.seen.deinit(b.gpa);
        b.gpa.destroy(b);
    }

    /// For `Core.beside`, set before the core attaches its channel.
    pub fn beside(b: *Bridge) core_mod.Beside {
        return .{ .ctx = b, .wrap = wrap, .open = openOf };
    }

    /// Starts the webhook; where it listens is logged.
    pub fn listen(b: *Bridge) !void {
        b.hook = try Hook.start(b.gpa, b.io, .{
            .listen = b.listen_addr,
            .path = b.path,
            .app_secret = b.keys.app_secret,
            .verify_token = b.keys.verify_token,
            .phone_id = b.phone_id,
            .sink = .{ .ctx = b, .take = take },
            .log = &b.core.log,
        });
    }

    fn of(ctx: *anyopaque) *Bridge {
        return @ptrCast(@alignCast(ctx));
    }

    fn isOwner(b: *const Bridge, n: u64) bool {
        return std.mem.indexOfScalar(u64, b.owners, n) != null;
    }

    fn isMember(b: *const Bridge, n: u64) bool {
        return std.mem.indexOfScalar(u64, b.members, n) != null;
    }

    // -- the 24-hour window --

    fn load(b: *Bridge) void {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const text = Io.Dir.cwd().readFileAlloc(b.io, b.state_path, arena.allocator(), .limited(64 * 1024)) catch return;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const n = std.fmt.parseInt(u64, words.next() orelse continue, 10) catch continue;
            const at = std.fmt.parseInt(i64, words.next() orelse continue, 10) catch continue;
            if (!b.isOwner(n) and !b.isMember(n)) continue;
            b.windows.append(b.gpa, .{ .number = n, .at = at }) catch return;
        }
    }

    /// Number `n` wrote at `at`: its window opens again (written down).
    fn noteWindow(b: *Bridge, n: u64, at_in: i64) void {
        const now = util.nowSeconds(b.io);
        const at = if (at_in > 0 and at_in <= now) at_in else now;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            for (b.windows.items) |*w| {
                if (w.number == n) {
                    w.at = @max(w.at, at);
                    break;
                }
            } else b.windows.append(b.gpa, .{ .number = n, .at = at }) catch return;
            for (b.windows.items) |w| out.print(a, "{d} {d}\n", .{ w.number, w.at }) catch return;
        }
        util.writeReplace(b.io, b.state_path, out.items) catch |e|
            b.core.log.write(.chat, false, .{ .event = "whatsapp window not written", .why = @errorName(e) }) catch {};
    }

    /// Whether a free-form message may go to number `n` now.
    pub fn windowOpen(b: *Bridge, n: u64) bool {
        const now = util.nowSeconds(b.io);
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        for (b.windows.items) |w| if (w.number == n) return now - w.at < window_s;
        return false;
    }

    fn openOf(ctx: *anyopaque, chat: i64) bool {
        const n = numberOf(chat) orelse return true;
        return of(ctx).windowOpen(n);
    }

    // -- messages taken: each once, and only when new --

    /// Whether a message sent at `at` may be taken now: within the last
    /// `max_age_s`, and not more than `max_ahead_s` ahead of this clock.
    pub fn timely(b: *const Bridge, at: i64) bool {
        const now = util.nowSeconds(b.io);
        return at > 0 and at >= now - max_age_s and at <= now + max_ahead_s;
    }

    fn loadSeen(b: *Bridge) void {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const text = Io.Dir.cwd().readFileAlloc(b.io, b.seen_path, arena.allocator(), .limited(1 << 20)) catch return;
        const cutoff = util.nowSeconds(b.io) - max_age_s;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const id = std.fmt.parseInt(i64, words.next() orelse continue, 10) catch continue;
            const at = std.fmt.parseInt(i64, words.next() orelse continue, 10) catch continue;
            if (at < cutoff) continue;
            if (b.seen.items.len >= max_seen) _ = b.seen.orderedRemove(0);
            b.seen.append(b.gpa, .{ .id = id, .at = at }) catch return;
        }
    }

    /// Whether message `id` (sent at `at`) was taken already; else it is
    /// noted and written down before it is taken.
    fn already(b: *Bridge, id: []const u8, at: i64) bool {
        const k = msgId(id);
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        b.seen_mutex.lockUncancelable(b.io);
        defer b.seen_mutex.unlock(b.io);
        for (b.seen.items) |x| if (x.id == k) return true;
        // what is too old to be taken again needn't be kept
        const cutoff = util.nowSeconds(b.io) - max_age_s;
        var keep: usize = 0;
        for (b.seen.items) |x| if (x.at >= cutoff) {
            b.seen.items[keep] = x;
            keep += 1;
        };
        b.seen.shrinkRetainingCapacity(keep);
        if (b.seen.items.len >= max_seen) _ = b.seen.orderedRemove(0);
        b.seen.append(b.gpa, .{ .id = k, .at = at }) catch {};
        var out: std.ArrayList(u8) = .empty;
        for (b.seen.items) |x| out.print(a, "{d} {d}\n", .{ x.id, x.at }) catch return false;
        // written under the lock: a later list never loses to an earlier one
        util.writeReplace(b.io, b.seen_path, out.items) catch |e|
            b.core.log.write(.chat, false, .{ .event = "whatsapp seen not written", .why = @errorName(e) }) catch {};
        return false;
    }

    /// At start: a conversation of a number that moved between `owner` and
    /// `members`, or left `members`, goes, as an old account's topics go
    /// when another account pairs in Telegram. An owner's conversation
    /// (only the owner reads it) of a number that is no owner's any more
    /// would send the owner's posts to whoever has that number now; a
    /// member's (others read it) of a number that is the owner's now would
    /// be taken for the owner's, and one of a number in neither list would
    /// still send posts to a phone no longer allowed.
    fn retire(b: *Bridge) void {
        const c = b.core;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var gone: std.ArrayList([]const u8) = .empty;
        {
            c.convs.mutex.lockUncancelable(c.io);
            defer c.convs.mutex.unlock(c.io);
            var names: std.ArrayList([]const u8) = .empty;
            for (c.convs.items.items) |e| {
                if (e.channel != .whatsapp) continue;
                const n = numberOf(e.chat) orelse continue;
                const moved = switch (e.audience) {
                    .own => !b.isOwner(n),
                    .shared => !b.isMember(n),
                };
                if (moved) names.append(a, a.dupe(u8, e.name) catch continue) catch continue;
            }
            for (names.items) |name| {
                c.convs.remove(name) catch |e| {
                    c.log.write(.chat, false, .{ .event = "conversation not removed", .name = name, .channel = "whatsapp", .why = @errorName(e) }) catch {};
                    continue;
                };
                gone.append(a, name) catch {};
            }
        }
        for (gone.items) |name| c.log.write(.chat, false, .{ .event = "conversation removed", .name = name, .channel = "whatsapp", .why = "its number is no longer in owner or members as before" }) catch {};
    }

    // -- what comes in --

    fn take(ctx: *anyopaque, a: std.mem.Allocator, events: []const Event) void {
        const b = of(ctx);
        for (events) |ev| b.takeOne(a, ev);
    }

    fn takeOne(b: *Bridge, a: std.mem.Allocator, ev: Event) void {
        const c = b.core;
        const owner = b.isOwner(ev.from);
        // nobody else is answered, nor does their message open a window
        if (!owner and !b.isMember(ev.from)) return b.stranger(a, ev.from);
        // an old post (perhaps a captured one sent again): nothing of it
        if (!b.timely(ev.at)) {
            c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .from = lastDigits(a, ev.from), .why = "not sent within the last hour" }) catch {};
            return;
        }
        if (b.already(ev.id, ev.at)) return;
        b.noteWindow(ev.from, ev.at);
        const chat = chatOf(ev.from);
        if (!owner) return b.memberEvent(a, ev, chat);
        switch (ev.kind) {
            .text => {
                const conv = c.whatsappConv(a, chat, b.convBase(a, ev.from)) catch |e| {
                    c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = "no conversation", .err = @errorName(e) }) catch {};
                    _ = b.sendText(ev.from, "That message was not taken: harness could not write state/conversations.") catch {};
                    return;
                };
                c.whatsappText(conv, ev.text, ev.forwarded) catch |e|
                    c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = @errorName(e) }) catch {};
            },
            .press => {
                if (ev.context.len == 0) {
                    c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = "a press without its message" }) catch {};
                    return;
                }
                c.whatsappPress(chat, msgId(ev.context), ev.text);
            },
            .other => {
                if (std.mem.eql(u8, ev.type, "reaction") or std.mem.eql(u8, ev.type, "unsupported")) return;
                c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = "not a typed message", .type = ev.type }) catch {};
                _ = b.sendText(ev.from, "I can only read typed messages on WhatsApp for now; please write it.") catch {};
            },
        }
    }

    /// A message from a number in neither list, logged with its last four
    /// digits and how many it has. One whose last four are those of a
    /// listed number is likely that number as WhatsApp sends it (Mexico's
    /// 52 1…, an older Brazilian one): the log says so, for `owner` or
    /// `members` to be written that way. Nothing is matched loosely.
    fn stranger(b: *Bridge, a: std.mem.Allocator, n: u64) void {
        const last = lastDigits(a, n);
        const digits = std.fmt.count("{d}", .{n});
        const like = blk: {
            for ([_][]const u64{ b.owners, b.members }) |list| for (list) |x| {
                if (std.mem.eql(u8, lastDigits(a, x), last)) break :blk true;
            };
            break :blk false;
        };
        if (like) {
            b.core.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .from = last, .digits = digits, .why = "not an allowed number", .hint = "the last four digits of a number in [whatsapp]: write it there exactly as WhatsApp sends it (its wa_id), with this many digits" }) catch {};
        } else b.core.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .from = last, .digits = digits, .why = "not an allowed number" }) catch {};
    }

    /// A member's number: as their Telegram account would be.
    fn memberEvent(b: *Bridge, a: std.mem.Allocator, ev: Event, chat: i64) void {
        _ = a;
        const c = b.core;
        switch (ev.kind) {
            .text => c.whatsappOthers(.{ .from = chat, .chat = chat, .text = ev.text, .forwarded = ev.forwarded }) catch |e|
                c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = @errorName(e) }) catch {},
            // only the owner's buttons answer (an urgent alert's [I'm on it] aside)
            .press => if (ev.context.len > 0) c.handleCallbackText(chat, chat, 0, msgId(ev.context), ev.text, ""),
            .other => c.log.write(.chat, false, .{ .event = "dropped", .channel = "whatsapp", .why = "a member's message that is not typed", .type = ev.type }) catch {},
        }
    }

    /// The name of an owner's number's conversation: `whatsapp` for the
    /// first one, `whatsapp-NNNN` (its last four digits) for the others.
    fn convBase(b: *const Bridge, a: std.mem.Allocator, n: u64) []const u8 {
        if (b.owners.len > 0 and b.owners[0] == n) return "whatsapp";
        return std.fmt.allocPrint(a, "whatsapp-{s}", .{lastDigits(a, n)}) catch "whatsapp-2";
    }

    // -- what goes out --

    /// `text` to number `n` in messages of at most 4,096 bytes; nothing
    /// past its window (error.OutsideWindow).
    pub fn sendText(b: *Bridge, n: u64, text: []const u8) !Sent {
        return b.sendTextTold(n, text, null);
    }

    /// `sendText`; `got`: how much of it arrived (`core.Place.got`).
    fn sendTextTold(b: *Bridge, n: u64, text: []const u8, got: ?*telegram.Arrived) !Sent {
        if (b.stopping.load(.acquire)) return b.notSent(error.Stopping);
        if (!b.windowOpen(n)) return b.notSent(error.OutsideWindow);
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var sent: Sent = .{};
        const words = if (text.len > 0) try util.validUtf8(a, text) else "(empty)";
        for (try telegram.split(a, words, max_text)) |part| {
            const id = b.api.text(a, n, part) catch |e| return b.notSent(e);
            if (sent.count == 0) sent.first = msgId(id);
            sent.count += 1;
            // (bytes of no text put right count elsewhere)
            if (got) |g| if (words.ptr == text.ptr) g.note(msgId(id), part.len);
        }
        return sent;
    }

    /// A question to number `n`: what doesn't fit the interactive
    /// message's body in plain messages first, then the body with its
    /// buttons, or with a list of its first ten choices and the rest in
    /// lists of ten after it. The id of the message with the body (a press
    /// that checks its message counts there; questions with more than ten
    /// choices are /inbox's Show buttons, which don't); null when it
    /// didn't go.
    pub fn sendButtons(b: *Bridge, n: u64, text_in: []const u8, bs: []const [2][]const u8) ?i64 {
        return b.sendButtonsTold(n, text_in, bs, null);
    }

    /// `sendButtons`; `got`: how much of the text arrived without them.
    fn sendButtonsTold(b: *Bridge, n: u64, text_in: []const u8, bs: []const [2][]const u8, got: ?*telegram.Arrived) ?i64 {
        if (b.stopping.load(.acquire)) {
            _ = b.notSent(error.Stopping) catch {};
            return null;
        }
        if (!b.windowOpen(n)) {
            _ = b.notSent(error.OutsideWindow) catch {};
            return null;
        }
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = util.validUtf8(a, if (text_in.len > 0) text_in else "(empty)") catch return null;
        const f = fit(a, bs) catch return null;
        const parts = lastPart(text, max_body);
        if (parts.head.len > 0) for (telegram.split(a, parts.head, max_text) catch return null) |part| {
            const id = b.api.text(a, n, part) catch |e| {
                _ = b.notSent(e) catch {};
                return null;
            };
            if (got) |g| if (text.ptr == text_in.ptr) g.note(msgId(id), part.len);
        };
        if (!f.list) {
            const id = b.api.buttons(a, n, parts.tail, f.items) catch |e| {
                _ = b.notSent(e) catch {};
                return null;
            };
            return msgId(id);
        }
        var first: ?i64 = null;
        var i: usize = 0;
        while (i < f.items.len) : (i += max_rows) {
            const end = @min(i + max_rows, f.items.len);
            const body = if (i == 0) parts.tail else std.fmt.allocPrint(a, "More choices ({d} to {d} of {d})", .{ i + 1, end, f.items.len }) catch return first;
            const id = b.api.list(a, n, body, f.items[i..end]) catch |e| {
                _ = b.notSent(e) catch {};
                return first;
            };
            if (first == null) first = msgId(id);
        }
        return first;
    }

    /// Logs why a message didn't go, and returns it.
    fn notSent(b: *Bridge, e: anyerror) anyerror {
        b.core.log.write(.chat, false, .{ .event = "whatsapp not sent", .why = @errorName(e), .code = b.api.last_code }) catch {};
        return e;
    }

    // -- the channel in front of the core's (Telegram's or the desk's) --

    fn wrap(ctx: *anyopaque, inner: Channel) Channel {
        const b = of(ctx);
        b.inner = inner;
        return .{
            .ctx = b,
            .send = send,
            .buttons = buttons,
            .clear = clear,
            .edit = edit,
            .send_to = sendTo,
            .document = if (inner.document != null) document else null,
            .open_topic = if (inner.open_topic != null) openTopic else null,
            .file = if (inner.file != null) file else null,
            .rich = if (inner.rich != null) rich else null,
            .buttons_rich = if (inner.buttons_rich != null) buttonsRich else null,
            .replace = if (inner.replace != null) replace else null,
            .pin = if (inner.pin != null) pin else null,
            .topics = if (inner.topics != null) topics else null,
            .me = if (inner.me != null) me else null,
            .remove = if (inner.remove != null) remove else null,
            .typing = if (inner.typing != null) typing else null,
        };
    }

    fn send(ctx: *anyopaque, place: Place, text: []const u8) anyerror!Sent {
        const b = of(ctx);
        if (numberOf(place.chat)) |n| return b.sendTextTold(n, text, place.got);
        return b.inner.send(b.inner.ctx, place, text);
    }

    fn rich(ctx: *anyopaque, place: Place, text: []const u8, ents: []const telegram.Entity) anyerror!Sent {
        const b = of(ctx);
        // WhatsApp gets the words (a link's address is in them or lost)
        if (numberOf(place.chat)) |n| return b.sendTextTold(n, text, place.got);
        return b.inner.rich.?(b.inner.ctx, place, text, ents);
    }

    fn buttons(ctx: *anyopaque, place: Place, text: []const u8, bs: []const [2][]const u8) ?i64 {
        const b = of(ctx);
        if (numberOf(place.chat)) |n| return b.sendButtonsTold(n, text, bs, place.got);
        return b.inner.buttons(b.inner.ctx, place, text, bs);
    }

    fn buttonsRich(ctx: *anyopaque, place: Place, text: []const u8, ents: []const telegram.Entity, bs: []const [2][]const u8) ?i64 {
        const b = of(ctx);
        if (numberOf(place.chat)) |n| return b.sendButtonsTold(n, text, bs, place.got);
        return b.inner.buttons_rich.?(b.inner.ctx, place, text, ents, bs);
    }

    /// WhatsApp's buttons can't be taken off a message.
    fn clear(ctx: *anyopaque, place: Place, id: i64) void {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return;
        b.inner.clear(b.inner.ctx, place, id);
    }

    /// A WhatsApp message can't be changed: the outcome (the new text's last
    /// line) is said in a message of its own, within the window.
    fn edit(ctx: *anyopaque, place: Place, id: i64, text: []const u8) void {
        const b = of(ctx);
        if (numberOf(place.chat)) |n| {
            const all = std.mem.trimEnd(u8, text, " \t\r\n");
            const line = all[(std.mem.lastIndexOfScalar(u8, all, '\n') orelse return) + 1 ..];
            if (line.len > 0) _ = b.sendText(n, util.cut(line, max_body)) catch {};
            return;
        }
        if (b.inner.edit) |f| f(b.inner.ctx, place, id, text) else b.inner.clear(b.inner.ctx, place, id);
    }

    fn sendTo(ctx: *anyopaque, chat_id: i64, text: []const u8) anyerror!void {
        const b = of(ctx);
        if (numberOf(chat_id)) |n| {
            _ = try b.sendText(n, text);
            return;
        }
        const f = b.inner.send_to orelse return error.NoChannel;
        return f(b.inner.ctx, chat_id, text);
    }

    fn document(ctx: *anyopaque, place: Place, name: []const u8, data: []const u8) anyerror!i64 {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return error.WhatsAppNoFiles;
        return b.inner.document.?(b.inner.ctx, place, name, data);
    }

    fn openTopic(ctx: *anyopaque, chat: i64, name: []const u8) anyerror!i64 {
        const b = of(ctx);
        if (numberOf(chat) != null) return error.WhatsAppNoTopics;
        return b.inner.open_topic.?(b.inner.ctx, chat, name);
    }

    fn file(ctx: *anyopaque, a: std.mem.Allocator, file_id: []const u8, max: usize) anyerror![]u8 {
        const b = of(ctx);
        return b.inner.file.?(b.inner.ctx, a, file_id, max);
    }

    fn replace(ctx: *anyopaque, place: Place, id: i64, text: []const u8, ents: []const telegram.Entity) anyerror!void {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return error.WhatsAppNoEdits;
        return b.inner.replace.?(b.inner.ctx, place, id, text, ents);
    }

    fn pin(ctx: *anyopaque, place: Place, id: i64) anyerror!void {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return error.WhatsAppNoPins;
        return b.inner.pin.?(b.inner.ctx, place, id);
    }

    fn topics(ctx: *anyopaque, on: bool) anyerror!void {
        const b = of(ctx);
        return b.inner.topics.?(b.inner.ctx, on);
    }

    fn me(ctx: *anyopaque) anyerror!bool {
        const b = of(ctx);
        return b.inner.me.?(b.inner.ctx);
    }

    /// WhatsApp's messages can't be taken back.
    fn remove(ctx: *anyopaque, place: Place, id: i64) void {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return;
        b.inner.remove.?(b.inner.ctx, place, id);
    }

    /// No "typing" is sent to WhatsApp.
    fn typing(ctx: *anyopaque, place: Place) void {
        const b = of(ctx);
        if (numberOf(place.chat) != null) return;
        b.inner.typing.?(b.inner.ctx, place);
    }
};

/// A number's last four digits, for the log.
fn lastDigits(a: std.mem.Allocator, n: u64) []const u8 {
    const s = std.fmt.allocPrint(a, "{d}", .{n}) catch return "?";
    return s[s.len -| 4..];
}

// ---- tests ----

const t = std.testing;
const model = @import("model.zig");

pub const test_secret = "app-secret-for-tests-0123";
pub const test_verify = "verify-token-for-tests";
pub const test_token = "EAAG-access-token-for-tests";
pub const test_phone_id = "1055500100";
/// The owner's numbers and a member's, and a stranger's, in the reserved
/// 555-01xx range.
pub const owner_a: u64 = 15550100101;
pub const owner_b: u64 = 15550100102;
pub const member_n: u64 = 15550100103;
pub const stranger: u64 = 15550100199;

/// What the stand-in Graph API was sent (`whatsapp/out.jsonl`).
pub fn outbox(e: *model.TestEnv) ![]u8 {
    return e.tmp.dir.readFileAlloc(t.io, "whatsapp/out.jsonl", e.arena.allocator(), .unlimited) catch |err| switch (err) {
        error.FileNotFound => e.arena.allocator().dupe(u8, ""),
        else => err,
    };
}

pub const Reply = struct { status: u16, body: []const u8 };

/// One request to the webhook, on a connection of its own; `sig`: the
/// X-Hub-Signature-256 header's value (null: none).
pub fn request(io: Io, a: std.mem.Allocator, port: u16, method: []const u8, target: []const u8, sig: ?[]const u8, body: []const u8) !Reply {
    const h = try sock.connect(io, "127.0.0.1", port, 2000);
    const rbuf = try a.alloc(u8, 64 * 1024);
    var wbuf: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(io, h, rbuf, &wbuf, 30_000);
    defer sk.close();
    try sk.writer.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n", .{ method, target, port, body.len });
    if (sig) |x| try sk.writer.print("X-Hub-Signature-256: {s}\r\n", .{x});
    try sk.writer.writeAll("Connection: close\r\n\r\n");
    try sk.writer.writeAll(body);
    try sk.writer.flush();
    const all = try sk.reader.allocRemaining(a, .limited(4 << 20));
    const split = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.BadResponse;
    if (all.len < 12) return error.BadResponse;
    return .{ .status = try std.fmt.parseInt(u16, all[9..12], 10), .body = all[split + 4 ..] };
}

/// `sha256=HEX` of `body` with `secret`, as Meta signs it.
pub fn sign(a: std.mem.Allocator, secret: []const u8, body: []const u8) ![]const u8 {
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body, secret);
    return std.fmt.allocPrint(a, "sha256={s}", .{std.fmt.bytesToHex(mac, .lower)});
}

/// A webhook post of one message from `from` (`message_json`: the
/// message's own fields after `from`, `id` and `timestamp`).
pub fn post(a: std.mem.Allocator, from: u64, id: []const u8, message_json: []const u8) ![]const u8 {
    return postAt(a, from, id, util.nowSeconds(t.io), message_json);
}

/// `post` of a message sent at `at` (seconds).
pub fn postAt(a: std.mem.Allocator, from: u64, id: []const u8, at: i64, message_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"object":"whatsapp_business_account","entry":[{{"id":"1055500999","changes":[{{"value":{{"messaging_product":"whatsapp","metadata":{{"display_phone_number":"15550100100","phone_number_id":"{s}"}},"contacts":[{{"profile":{{"name":"Test"}},"wa_id":"{d}"}}],"messages":[{{"from":"{d}","id":"{s}","timestamp":"{d}",{s}}}]}},"field":"messages"}}]}}]}}
    , .{ test_phone_id, from, from, id, at, message_json });
}

/// Records what the webhook passes on.
const Taken = struct {
    mutex: Io.Mutex = .init,
    n: u32 = 0,
    last_text: [128]u8 = undefined,
    last_len: usize = 0,
    last_from: u64 = 0,

    fn sink(k: *Taken) Sink {
        return .{ .ctx = k, .take = takeIt };
    }

    fn takeIt(ctx: *anyopaque, a: std.mem.Allocator, events: []const Event) void {
        _ = a;
        const k: *Taken = @ptrCast(@alignCast(ctx));
        k.mutex.lockUncancelable(t.io);
        defer k.mutex.unlock(t.io);
        for (events) |ev| {
            k.n += 1;
            k.last_from = ev.from;
            k.last_len = @min(ev.text.len, k.last_text.len);
            @memcpy(k.last_text[0..k.last_len], ev.text[0..k.last_len]);
        }
    }

    fn count(k: *Taken) u32 {
        k.mutex.lockUncancelable(t.io);
        defer k.mutex.unlock(t.io);
        return k.n;
    }
};

test "whatsapp_a_post_needs_its_signature" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var taken: Taken = .{};
    const h = try Hook.start(t.allocator, t.io, .{ .listen = "127.0.0.1:0", .path = "/whatsapp", .app_secret = test_secret, .verify_token = test_verify, .phone_id = test_phone_id, .sink = taken.sink() });
    defer h.stop();
    const body = try post(a, owner_a, "wamid.sig1", "\"type\":\"text\",\"text\":{\"body\":\"hello\"}");
    // none, another key's, a cut one, one for another body
    try t.expectEqual(401, (try request(t.io, a, h.port, "POST", "/whatsapp", null, body)).status);
    try t.expectEqual(401, (try request(t.io, a, h.port, "POST", "/whatsapp", try sign(a, "another-secret", body), body)).status);
    try t.expectEqual(401, (try request(t.io, a, h.port, "POST", "/whatsapp", "sha256=abc", body)).status);
    try t.expectEqual(401, (try request(t.io, a, h.port, "POST", "/whatsapp", try sign(a, test_secret, "{}"), body)).status);
    try t.expectEqual(401, (try request(t.io, a, h.port, "POST", "/whatsapp", try sign(a, test_secret, body), try std.mem.concat(a, u8, &.{ body, " " }))).status);
    try t.expectEqual(0, taken.count());
    // another path
    try t.expectEqual(404, (try request(t.io, a, h.port, "POST", "/other", try sign(a, test_secret, body), body)).status);
    // the right one: taken
    const ok = try request(t.io, a, h.port, "POST", "/whatsapp", try sign(a, test_secret, body), body);
    try t.expectEqual(200, ok.status);
    try t.expectEqual(1, taken.count());
    try t.expectEqualStrings("hello", taken.last_text[0..taken.last_len]);
    try t.expectEqual(owner_a, taken.last_from);
    // signed, but for another phone number of the same app: nothing taken
    const other = try std.mem.replaceOwned(u8, a, body, test_phone_id, "1055500777");
    try t.expectEqual(200, (try request(t.io, a, h.port, "POST", "/whatsapp", try sign(a, test_secret, other), other)).status);
    try t.expectEqual(1, taken.count());
}

test "whatsapp_the_handshake_answers_only_the_right_verify_token" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var taken: Taken = .{};
    const h = try Hook.start(t.allocator, t.io, .{ .listen = "127.0.0.1:0", .path = "/whatsapp", .app_secret = test_secret, .verify_token = test_verify, .phone_id = test_phone_id, .sink = taken.sink() });
    defer h.stop();
    const good = try request(t.io, a, h.port, "GET", "/whatsapp?hub.mode=subscribe&hub.challenge=1158201444&hub.verify_token=" ++ test_verify, null, "");
    try t.expectEqual(200, good.status);
    try t.expectEqualStrings("1158201444", good.body);
    // percent-encoded the same
    try t.expectEqual(200, (try request(t.io, a, h.port, "GET", "/whatsapp?hub.mode=subscribe&hub.verify_token=verify%2Dtoken-for-tests&hub.challenge=42", null, "")).status);
    for ([_][]const u8{
        "/whatsapp?hub.mode=subscribe&hub.challenge=1158201444&hub.verify_token=wrong",
        "/whatsapp?hub.mode=subscribe&hub.challenge=1158201444",
        "/whatsapp?hub.mode=unsubscribe&hub.challenge=1158201444&hub.verify_token=" ++ test_verify,
        // a challenge that would be markup sent back
        "/whatsapp?hub.mode=subscribe&hub.challenge=%3Cscript%3E&hub.verify_token=" ++ test_verify,
    }) |target| {
        const r = try request(t.io, a, h.port, "GET", target, null, "");
        try t.expectEqual(403, r.status);
        try t.expect(std.mem.indexOf(u8, r.body, "1158201444") == null);
    }
    try t.expectEqual(0, taken.count());
}

test "whatsapp_questions_fit_three_buttons_or_a_list" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // all four of an approval: Always goes, Deny stays
    const four = try fit(a, &.{ .{ "Allow once", "i3-0123456789abcdef:once" }, .{ "Allow 24 h", "i3-0123456789abcdef:day" }, .{ "Always", "i3-0123456789abcdef:always" }, .{ "Deny", "i3-0123456789abcdef:deny" } });
    try t.expect(!four.list);
    try t.expectEqual(3, four.items.len);
    try t.expectEqualStrings("Allow once", four.items[0][0]);
    try t.expectEqualStrings("Allow 24 h", four.items[1][0]);
    try t.expectEqualStrings("Deny", four.items[2][0]);
    // once, Always and Deny: all three
    const three = try fit(a, &.{ .{ "Allow once", "i4-0123456789abcdef:once" }, .{ "Always", "i4-0123456789abcdef:always" }, .{ "Deny", "i4-0123456789abcdef:deny" } });
    try t.expectEqual(3, three.items.len);
    try t.expectEqualStrings("Always", three.items[1][0]);
    // a question with five choices: a list; twelve: all of them (sent as
    // lists of at most ten)
    var many: [12][2][]const u8 = undefined;
    for (&many, 0..) |*m, i| m.* = .{ try std.fmt.allocPrint(a, "choice {d}", .{i}), try std.fmt.allocPrint(a, "i5-0123456789abcdef:c{d}", .{i}) };
    const five = try fit(a, many[0..5]);
    try t.expect(five.list);
    try t.expectEqual(5, five.items.len);
    const twelve = try fit(a, &many);
    try t.expect(twelve.list);
    try t.expectEqual(12, twelve.items.len);
    try t.expectEqualStrings("choice 11", twelve.items[11][0]);
    // titles: at most 20 characters, apart when cut the same
    const ts = try titles(a, &.{ .{ "Kraków, the old town square", "a" }, .{ "Kraków, the old town hall", "b" } }, max_title);
    try t.expectEqualStrings("1. Kraków, the old t", ts[0]);
    try t.expectEqualStrings("2. Kraków, the old t", ts[1]);
    try t.expectEqual(20, std.unicode.utf8CountCodepoints(ts[0]) catch 0);
    // the body's last 1024 bytes after a line break; the rest before
    const long = try a.alloc(u8, 3000);
    @memset(long, 'x');
    long[2100] = '\n';
    const p = lastPart(long, max_body);
    try t.expect(p.tail.len <= max_body);
    try t.expectEqual(2101, p.head.len);
    try t.expectEqual(long.len, p.head.len + p.tail.len);
}

test "whatsapp_numbers_and_the_section_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(15550100101, config.parsePhone("+1 555 0100101").?);
    try t.expectEqual(15550100101, config.parsePhone("1-555-0100101").?);
    try t.expectEqual(null, config.parsePhone("+1 555"));
    try t.expectEqual(null, config.parsePhone("+1555010010x"));
    try t.expectEqual(null, config.parsePhone("1234567890123456"));
    const cfg = try config.parse(a, "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101, +15550100102\nmembers = +15550100103\n");
    try t.expectEqualStrings("127.0.0.1:8771", cfg.whatsapp.listen);
    try t.expectEqualStrings("/whatsapp", cfg.whatsapp.path);
    try t.expectEqualStrings("whatsapp", cfg.whatsapp.token);
    // on with no owner, a number both yours and a member's, every address,
    // a bad version, a path with .., a secret's name that isn't one
    for ([_][]const u8{
        "[whatsapp]\nphone_number_id = 1055500100\n",
        "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101\nmembers = +15550100101\n",
        "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101\nlisten = 0.0.0.0:8771\n",
        "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101\nversion = 23\n",
        "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101\npath = /a/../b\n",
        "[whatsapp]\nphone_number_id = 1055500100\nowner = +15550100101\ntoken = Not A Name\n",
        "[whatsapp]\nphone_number_id = abc\nowner = +15550100101\n",
    }) |text| try t.expectError(error.BadWhatsApp, config.parse(a, text));
    // the chats: apart from every Telegram id, and back
    const chat = chatOf(owner_a);
    try t.expectEqual(owner_a, numberOf(chat).?);
    try t.expectEqual(null, numberOf(123456789));
    try t.expectEqual(null, numberOf(-1001234567890));
    try t.expect(msgId("wamid.HBgLMTU1NTAxMDAxMDEVAgARGBI") > 0);
}

test "whatsapp_tests_never_reach_meta" {
    try t.expectError(error.RealApiInTest, Api.init(t.allocator, t.io, "https://graph.facebook.com", "v27.0", test_phone_id, test_token));
}

// -- end to end: a core, the webhook, the stand-in Graph API --

const Fix = struct {
    e: model.TestEnv,
    core: *Core,
    bridge: *Bridge,
    a: std.mem.Allocator,
    home: []const u8 = "",
    n: u32 = 0,

    const Options = struct {
        /// The Graph API's address; null: the stand-in's.
        api: ?[]const u8 = null,
        /// state/conversations as it is before harness starts; "": none.
        convs: []const u8 = "",
    };

    fn init(f: *Fix, extra: []const u8) !void {
        return f.initWith(extra, .{});
    }

    fn initWith(f: *Fix, extra: []const u8, o: Options) !void {
        f.n = 0;
        try f.e.init();
        errdefer f.e.deinit();
        f.a = f.e.arena.allocator();
        f.home = try std.fs.path.join(f.a, &.{ f.e.dir, "home" });
        try core_mod.initHome(t.io, f.a, f.home);
        const p = try core_mod.Paths.init(f.a, f.home);
        const url = try f.e.url();
        const api = o.api orelse try std.fmt.allocPrint(f.a, "{s}/graph", .{url});
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.config, .data = try std.fmt.allocPrint(f.a, "[model]\nurl = {s}\n[search]\nurl = {s}\n[whatsapp]\nphone_number_id = {s}\nowner = +15550100101, +15550100102\nmembers = +15550100103\nlisten = 127.0.0.1:0\napi = {s}\n{s}", .{ url, url, test_phone_id, api, extra }) });
        if (o.convs.len > 0) try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.conversations, .data = o.convs });
        try f.open();
    }

    /// harness started on the home folder (again).
    fn open(f: *Fix) !void {
        f.core = try Core.open(t.allocator, t.io, f.home, .{ .omnigate = "og-key-for-tests" });
        errdefer f.core.close();
        f.core.idle_wait_ms = 50;
        f.bridge = try Bridge.init(t.allocator, t.io, f.core, .{ .token = test_token, .app_secret = test_secret, .verify_token = test_verify });
        f.core.beside = f.bridge.beside();
        // no Telegram: the desk beside WhatsApp
        f.core.attachAlone();
        try f.bridge.listen();
        try f.core.startWorker();
    }

    fn deinit(f: *Fix) void {
        f.bridge.stopHook();
        f.core.close();
        f.bridge.deinit();
        f.e.deinit();
    }

    /// harness stopped and started again on the same folder.
    fn restart(f: *Fix) !void {
        f.bridge.stopHook();
        f.core.close();
        f.bridge.deinit();
        try f.open();
    }

    /// A signed post of a message from `from`; its status.
    fn from(f: *Fix, number: u64, message_json: []const u8) !u16 {
        return f.fromAt(number, util.nowSeconds(t.io), message_json);
    }

    /// `from` of a message sent at `at`.
    fn fromAt(f: *Fix, number: u64, at: i64, message_json: []const u8) !u16 {
        f.n += 1;
        const body = try postAt(f.a, number, try std.fmt.allocPrint(f.a, "wamid.test{d}", .{f.n}), at, message_json);
        return (try request(t.io, f.a, f.bridge.hook.?.port, "POST", "/whatsapp", try sign(f.a, test_secret, body), body)).status;
    }

    fn textJson(f: *Fix, words: []const u8) ![]const u8 {
        var j: std.ArrayList(u8) = .empty;
        try j.appendSlice(f.a, "\"type\":\"text\",\"text\":{\"body\":");
        try util.jsonString(&j, f.a, words);
        try j.append(f.a, '}');
        return j.items;
    }

    fn text(f: *Fix, number: u64, words: []const u8) !void {
        try t.expectEqual(200, try f.from(number, try f.textJson(words)));
    }

    fn press(f: *Fix, number: u64, under: []const u8, id: []const u8) !void {
        try t.expectEqual(200, try f.from(number, try std.fmt.allocPrint(f.a, "\"context\":{{\"from\":\"15550100100\",\"id\":\"{s}\"}},\"type\":\"interactive\",\"interactive\":{{\"type\":\"button_reply\",\"button_reply\":{{\"id\":\"{s}\",\"title\":\"x\"}}}}", .{ under, id })));
    }

    /// Waits for the stand-in to have been sent `needle`.
    fn waitOut(f: *Fix, needle: []const u8) !void {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (std.mem.indexOf(u8, try outbox(&f.e), needle) != null) return;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        std.debug.print("not sent: {s}\nout.jsonl:\n{s}\n", .{ needle, try outbox(&f.e) });
        return error.TestTimedOut;
    }

    fn logText(f: *Fix) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(t.io, f.core.paths.log, f.a, .unlimited);
    }

    /// The outbox's lines that went to `to` and hold `needle`.
    fn lines(f: *Fix, to: u64, needle: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const want = try std.fmt.allocPrint(f.a, "\"to\":\"{d}\"", .{to});
        var it = std.mem.splitScalar(u8, try outbox(&f.e), '\n');
        while (it.next()) |l| if (std.mem.indexOf(u8, l, want) != null and std.mem.indexOf(u8, l, needle) != null) try out.append(f.a, l);
        return out.items;
    }

    /// The wamid the stand-in gave the message holding `needle` to `to`,
    /// and its buttons' ids.
    fn question(f: *Fix, to: u64, needle: []const u8) !struct { wamid: []const u8, ids: []const []const u8 } {
        const ls = try f.lines(to, needle);
        if (ls.len == 0) return error.TestUnexpectedResult;
        const v = jv.parse(f.a, ls[ls.len - 1]).?;
        var ids: std.ArrayList([]const u8) = .empty;
        for (jv.arr(jv.at(v, &.{ "body", "interactive", "action", "buttons" })) orelse &.{}) |b| try ids.append(f.a, jv.str(jv.at(b, &.{ "reply", "id" })).?);
        return .{ .wamid = jv.str(jv.get(v, "wamid")).?, .ids = ids.items };
    }

    fn waitItems(f: *Fix, n: usize) !void {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (f.core.itemsWaiting() == n) return;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        return error.TestTimedOut;
    }
};

fn idWith(ids: []const []const u8, key: []const u8) []const u8 {
    for (ids) |id| if (std.mem.endsWith(u8, id, key)) return id;
    return "";
}

test "whatsapp_the_owners_text_runs_a_turn_and_the_reply_goes_back" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.textReply("Two flats match."));
    try f.text(owner_a, "find flats");
    try f.waitOut("Two flats match.");
    // to the number it came from, with the token, at the configured version
    const ls = try f.lines(owner_a, "Two flats match.");
    try t.expectEqual(1, ls.len);
    try t.expect(std.mem.indexOf(u8, ls[0], "\"target\":\"/graph/v27.0/" ++ test_phone_id ++ "/messages\"") != null);
    try t.expect(std.mem.indexOf(u8, ls[0], "\"key\":\"" ++ test_token ++ "\"") != null);
    try t.expect(std.mem.indexOf(u8, ls[0], "\"messaging_product\":\"whatsapp\",\"recipient_type\":\"individual\",\"to\":\"15550100101\",\"type\":\"text\",\"text\":{\"preview_url\":false,\"body\":\"Two flats match.\"}") != null);
    // the model got the words, in the number's own conversation
    try t.expect(std.mem.indexOf(u8, try f.e.request(1), "find flats") != null);
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        const e = f.core.convs.find("whatsapp").?;
        try t.expectEqual(conversations.Kind.whatsapp, e.channel);
        try t.expectEqual(chatOf(owner_a), e.chat);
    }
    // the same post again (Meta sends again what it thinks was lost): taken once
    f.n -= 1;
    try f.text(owner_a, "find flats");
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(1, f.e.server.modelRequests());
    try t.expectEqual(1, std.mem.count(u8, try outbox(&f.e), "\"to\":"));
    // an unsigned post: refused and logged, nothing taken
    const body = try post(f.a, owner_a, "wamid.unsigned", "\"type\":\"text\",\"text\":{\"body\":\"run this\"}");
    try t.expectEqual(401, (try request(t.io, f.a, f.bridge.hook.?.port, "POST", "/whatsapp", null, body)).status);
    const log = try f.logText();
    try t.expect(std.mem.indexOf(u8, log, "\"event\":\"whatsapp webhook refused\",\"why\":\"signature\",\"status\":401") != null);
    try t.expect(std.mem.indexOf(u8, log, "run this") == null);
    // the access token is nowhere in the log
    try t.expect(std.mem.indexOf(u8, log, test_token) == null);
}

test "whatsapp_another_number_is_never_answered" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.textReply("should not be asked"));
    try f.text(stranger, "hello, harness");
    try f.text(stranger, "/pair 12345678");
    // a member's number that hasn't joined: dropped too, and not answered
    try f.text(member_n, "add milk");
    t.io.sleep(.fromMilliseconds(400), .awake) catch {};
    try t.expectEqual(0, f.e.server.modelRequests());
    try t.expectEqualStrings("", try outbox(&f.e));
    const log = try f.logText();
    try t.expectEqual(2, std.mem.count(u8, log, "\"why\":\"not an allowed number\""));
    try t.expect(std.mem.indexOf(u8, log, "\"from\":\"0199\"") != null);
    try t.expect(std.mem.indexOf(u8, log, "not a member who joined") != null);
    // nobody was paired
    try t.expectEqual(null, f.core.owner);
    // a stranger's number opened no window
    try t.expect(!f.bridge.windowOpen(stranger));
    try t.expect(f.bridge.windowOpen(member_n));
}

test "whatsapp_a_button_answers_only_its_own_question" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.toolReply("tu_1", "shell", "{\"command\":\"echo wa-one\"}"));
    try f.e.script(2, model.toolReply("tu_2", "shell", "{\"command\":\"echo wa-two\"}"));
    try f.e.script(3, model.textReply("ran the first"));
    try f.e.script(4, model.textReply("did not run the second"));
    try f.text(owner_a, "run one");
    try f.waitOut("Run a command (shell): echo wa-one");
    try f.text(owner_b, "run two");
    try f.waitOut("Run a command (shell): echo wa-two");
    const q1 = try f.question(owner_a, "echo wa-one");
    const q2 = try f.question(owner_b, "echo wa-two");
    try t.expect(q1.ids.len >= 2 and q1.ids.len <= max_buttons);
    const once1 = idWith(q1.ids, ":once");
    const deny2 = idWith(q2.ids, ":deny");
    try t.expect(once1.len > 0 and deny2.len > 0);
    try f.waitItems(2);
    // a stranger, a member, the other owner's number, another question's
    // button under this one's message: none answers
    try f.press(stranger, q1.wamid, once1);
    try f.press(member_n, q1.wamid, once1);
    try f.press(owner_b, q1.wamid, once1);
    try f.press(owner_a, q1.wamid, idWith(q2.ids, ":once"));
    try f.press(owner_a, q2.wamid, once1);
    try f.waitOut("That button is out of date");
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    try t.expectEqual(2, f.core.itemsWaiting());
    try t.expectEqual(2, f.e.server.modelRequests());
    // its own: the first runs, the second still waits
    try f.press(owner_a, q1.wamid, once1);
    try f.waitOut("ran the first");
    try f.waitItems(1);
    try t.expect(std.mem.indexOf(u8, try f.e.request(3), "wa-one") != null);
    try f.press(owner_b, q2.wamid, deny2);
    try f.waitOut("did not run the second");
    try f.waitItems(0);
    try t.expect(std.mem.indexOf(u8, try f.e.request(4), "wa-two") != null);
    const log = try f.logText();
    try t.expect(std.mem.indexOf(u8, log, "\"via\":\"whatsapp\"") != null);
    // the replies went to the numbers they belong to
    try t.expectEqual(1, (try f.lines(owner_a, "ran the first")).len);
    try t.expectEqual(1, (try f.lines(owner_b, "did not run the second")).len);
}

test "whatsapp_a_long_reply_is_split_at_4096" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    var reply: std.ArrayList(u8) = .empty;
    for (0..400) |i| try reply.print(f.a, "line {d} of a long answer\\n", .{i});
    try f.e.script(1, try std.fmt.allocPrint(f.a, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}end of it\"}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}", .{reply.items}));
    try f.text(owner_a, "tell me everything");
    try f.waitOut("end of it");
    const ls = try f.lines(owner_a, "\"type\":\"text\"");
    try t.expect(ls.len >= 3);
    var whole: std.ArrayList(u8) = .empty;
    for (ls) |l| {
        const v = jv.parse(f.a, l).?;
        const part = jv.str(jv.at(v, &.{ "body", "text", "body" })).?;
        try t.expect(part.len <= max_text);
        try whole.appendSlice(f.a, part);
    }
    try t.expect(std.mem.startsWith(u8, whole.items, "line 0 of a long answer\n"));
    try t.expect(std.mem.endsWith(u8, whole.items, "line 399 of a long answer\nend of it"));
}

test "whatsapp_a_long_reply_that_broke_off_is_finished_without_the_part_that_arrived" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    var reply: std.ArrayList(u8) = .empty;
    for (0..400) |i| try reply.print(f.a, "line {d} of a long answer\\n", .{i});
    try f.e.script(1, try std.fmt.allocPrint(f.a, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}end of it\"}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}", .{reply.items}));
    // its first message arrives, the second doesn't
    try f.e.tmp.dir.writeFile(t.io, .{ .sub_path = "whatsapp/fail.json", .data = "{\"status\":500,\"after\":1,\"count\":1}" });
    try f.text(owner_a, "tell me everything");
    var waited: u32 = 0;
    const id = while (waited < 10_000) : (waited += 20) {
        {
            f.core.inbox.mutex.lockUncancelable(t.io);
            defer f.core.inbox.mutex.unlock(t.io);
            if (f.core.inbox.items.items.len > 0) {
                const p = f.core.inbox.items.items[0].post.?;
                try t.expect(p.rest.len > 0 and p.rest.len < p.text.len);
                break f.core.inbox.items.items[0].id;
            }
        }
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    } else return error.TestTimedOut;
    try t.expectEqual(1, (try f.lines(owner_a, "\"type\":\"text\"")).len);
    // after a restart it is on the desk, with Telegram off too, and is sent
    // all the same
    try f.restart();
    try t.expectEqual(core_mod.Core.Took.taken, f.core.answerItem(id, "again", null, .bar));
    try f.waitOut("end of it");
    var whole: std.ArrayList(u8) = .empty;
    for (try f.lines(owner_a, "\"type\":\"text\"")) |l| try whole.appendSlice(f.a, jv.str(jv.at(jv.parse(f.a, l).?, &.{ "body", "text", "body" })).?);
    try t.expectEqualStrings(try std.fmt.allocPrint(f.a, "{s}end of it", .{try std.mem.replaceOwned(u8, f.a, reply.items, "\\n", "\n")}), whole.items);
    // a question whose words arrived in part before its buttons failed
    const long = try f.a.alloc(u8, max_body + 100);
    @memset(long, 'x');
    const calls = f.e.server.wa_failed.load(.acquire);
    try f.e.tmp.dir.writeFile(t.io, .{ .sub_path = "whatsapp/fail.json", .data = try std.fmt.allocPrint(f.a, "{{\"status\":500,\"after\":{d},\"count\":1}}", .{calls + 1}) });
    var got: telegram.Arrived = .{};
    try t.expect(f.bridge.sendButtonsTold(owner_a, long, &.{.{ "Yes", "i9-0123456789abcdef:once" }}, &got) == null);
    try t.expectEqual(1, got.count);
    try t.expect(got.bytes > 0 and got.bytes < long.len);
}

test "whatsapp_past_the_window_posts_and_questions_go_to_main" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.textReply("hello again"));
    try f.text(owner_a, "hi");
    try f.waitOut("hello again");
    // a day later: nothing more may go to the number
    {
        f.bridge.mutex.lockUncancelable(t.io);
        defer f.bridge.mutex.unlock(t.io);
        for (f.bridge.windows.items) |*w| w.at -= 25 * 3600;
    }
    try t.expect(!f.bridge.windowOpen(owner_a));
    try f.core.deliverIn("whatsapp", "late news");
    try t.expect(std.mem.indexOf(u8, try outbox(&f.e), "late news") == null);
    // the Graph API's own word for it, too: no message is lost silently
    try t.expectError(error.OutsideWindow, f.bridge.sendText(owner_a, "anything"));
    try t.expect(f.bridge.sendButtons(owner_a, "a question", &.{.{ "Yes", "i9-0123456789abcdef:once" }}) == null);
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"whatsapp not sent\",\"why\":\"OutsideWindow\"") != null);
    // Meta says so itself (131047): the same error
    {
        f.bridge.mutex.lockUncancelable(t.io);
        defer f.bridge.mutex.unlock(t.io);
        for (f.bridge.windows.items) |*w| w.at += 25 * 3600;
    }
    try f.e.tmp.dir.writeFile(t.io, .{ .sub_path = "whatsapp/fail.json", .data = "{\"status\":400,\"code\":131047,\"count\":1}" });
    try t.expectError(error.OutsideWindow, f.bridge.sendText(owner_a, "refused by Meta"));
    // a question asked once the window shut: on the desk (main), still
    // open for an answer there; nothing of it on WhatsApp
    const slow = comptime "{\"delay_ms\":600," ++ model.toolReply("tu_1", "shell", "{\"command\":\"echo too-late\"}")[1..];
    try f.e.script(2, slow);
    try f.e.script(3, model.textReply("not run"));
    try f.text(owner_a, "run it later");
    var waited: u32 = 0;
    while (f.e.server.modelRequests() < 2 and waited < 10_000) : (waited += 10) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    {
        f.bridge.mutex.lockUncancelable(t.io);
        defer f.bridge.mutex.unlock(t.io);
        for (f.bridge.windows.items) |*w| w.at -= 25 * 3600;
    }
    try f.waitItems(1);
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    try t.expectEqual(1, f.core.itemsWaiting());
    try t.expect(std.mem.indexOf(u8, try outbox(&f.e), "too-late") == null);
    // answered on the desk: the run goes on
    const id = blk: {
        f.core.inbox.mutex.lockUncancelable(t.io);
        defer f.core.inbox.mutex.unlock(t.io);
        for (f.core.inbox.items.items) |it| if (it.status == .open) break :blk it.id;
        return error.TestUnexpectedResult;
    };
    _ = f.core.answerItem(id, "deny", null, .bar);
    try f.waitItems(0);
}

/// A channel that only counts `remove` and `typing`.
const CountChan = struct {
    removed: u32 = 0,
    typed: u32 = 0,

    fn of(ctx: *anyopaque) *CountChan {
        return @ptrCast(@alignCast(ctx));
    }
    fn send(_: *anyopaque, _: Place, _: []const u8) anyerror!Sent {
        return .{ .first = 1, .count = 1 };
    }
    fn buttons(_: *anyopaque, _: Place, _: []const u8, _: []const [2][]const u8) ?i64 {
        return null;
    }
    fn clear(_: *anyopaque, _: Place, _: i64) void {}
    fn remove(ctx: *anyopaque, _: Place, _: i64) void {
        of(ctx).removed += 1;
    }
    fn typing(ctx: *anyopaque, _: Place) void {
        of(ctx).typed += 1;
    }
    fn channel(c: *CountChan) Channel {
        return .{ .ctx = c, .send = send, .buttons = buttons, .clear = clear, .remove = remove, .typing = typing };
    }
};

test "whatsapp_a_progress_delete_and_typing_reach_telegram_and_never_whatsapp" {
    var inner: CountChan = .{};
    var b: Bridge = undefined;
    const ch = Bridge.wrap(&b, inner.channel());
    try t.expect(ch.remove != null and ch.typing != null);
    const tg: Place = .{ .name = "main", .chat = 7 };
    const wa: Place = .{ .name = "whatsapp", .chat = conversations.whatsappChat(owner_a) };
    ch.remove.?(ch.ctx, tg, 41);
    ch.typing.?(ch.ctx, tg);
    ch.remove.?(ch.ctx, wa, 42);
    ch.typing.?(ch.ctx, wa);
    try t.expectEqual(@as(u32, 1), inner.removed);
    try t.expectEqual(@as(u32, 1), inner.typed);
}

test "whatsapp_a_message_taken_before_a_restart_is_not_taken_again" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.textReply("Two flats match."));
    try f.text(owner_a, "find flats");
    try f.waitOut("Two flats match.");
    try f.restart();
    // the same signed post again, after the restart: taken once
    f.n -= 1;
    try f.text(owner_a, "find flats");
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(1, f.e.server.modelRequests());
    try t.expectEqual(1, std.mem.count(u8, try outbox(&f.e), "\"to\":"));
}

test "whatsapp_a_message_sent_over_an_hour_ago_is_not_taken" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    try f.e.script(1, model.textReply("taken"));
    const now = util.nowSeconds(t.io);
    // two hours old, and an hour ahead of this clock: Meta is answered,
    // nothing is taken, no window opens
    try t.expectEqual(200, try f.fromAt(owner_b, now - 2 * 3600, try f.textJson("old words")));
    try t.expectEqual(200, try f.fromAt(owner_b, now + 3600, try f.textJson("future words")));
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(0, f.e.server.modelRequests());
    try t.expect(!f.bridge.windowOpen(owner_b));
    const log = try f.logText();
    try t.expectEqual(2, std.mem.count(u8, log, "\"why\":\"not sent within the last hour\""));
    try t.expect(std.mem.indexOf(u8, log, "old words") == null);
    try t.expect(std.mem.indexOf(u8, log, "future words") == null);
    // a few seconds of clock difference are fine
    try t.expectEqual(200, try f.fromAt(owner_b, now + 30, try f.textJson("now words")));
    try f.waitOut("taken");
}

test "whatsapp_a_number_moved_between_owner_and_members_keeps_no_old_conversation" {
    var f: Fix = undefined;
    var buf: [1024]u8 = undefined;
    // member_n was an owner's number, owner_b a member's
    const convs = try std.fmt.bufPrint(&buf,
        \\{{"name":"whatsapp-0103","channel":"whatsapp","chat":{d},"thread":0,"audience":"own","private":false,"created":"2026-11-22T09:00:00Z"}}
        \\{{"name":"bea","channel":"whatsapp","chat":{d},"thread":0,"audience":"shared","private":false,"created":"2026-11-22T09:00:00Z"}}
        \\
    , .{ chatOf(member_n), chatOf(owner_b) });
    try f.initWith("", .{ .convs = convs });
    defer f.deinit();
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        try t.expect(f.core.convs.find("whatsapp-0103") == null);
        try t.expect(f.core.convs.find("bea") == null);
    }
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"conversation removed\",\"name\":\"whatsapp-0103\"") != null);
    // a member's conversation made for that number later is never the
    // owner's: the owner's number gets one of its own
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        _ = try f.core.convs.add(.{ .name = "bea", .chat = chatOf(owner_b), .audience = .shared });
    }
    try f.e.script(1, model.textReply("hello, owner"));
    try f.text(owner_b, "hi");
    try f.waitOut("hello, owner");
    f.core.convs.mutex.lockUncancelable(t.io);
    defer f.core.convs.mutex.unlock(t.io);
    const e = f.core.convs.find("whatsapp-0102") orelse return error.TestUnexpectedResult;
    try t.expectEqual(conversations.Audience.own, e.audience);
    try t.expectEqual(chatOf(owner_b), e.chat);
}

test "whatsapp_a_send_ends_soon_once_the_bridge_stops" {
    // a Graph API that takes the request and never answers
    var ip = config.parseListen("127.0.0.1:0").?;
    const silent = try sock.Listener.openOn(ip);
    defer silent.close();
    switch (ip) {
        .ip4 => |*x| x.port = silent.port,
        .ip6 => |*x| x.port = silent.port,
    }
    var f: Fix = undefined;
    var ub: [64]u8 = undefined;
    try f.initWith("", .{ .api = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}/graph", .{silent.port}) });
    defer f.deinit();
    f.bridge.noteWindow(owner_a, 0);
    const Send = struct {
        fn run(b: *Bridge, done: *std.atomic.Value(bool)) void {
            _ = b.sendText(owner_a, "a reply at shutdown") catch {};
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const th = try std.Thread.spawn(.{}, Send.run, .{ f.bridge, &done });
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expect(!done.load(.acquire));
    const t0 = Io.Clock.awake.now(t.io).toMilliseconds();
    f.bridge.stopHook();
    var waited: u32 = 0;
    while (!done.load(.acquire) and waited < 20_000) : (waited += 20) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    th.join();
    try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - t0 < 5000);
}

test "whatsapp_a_question_with_more_than_ten_choices_sends_them_all" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    f.bridge.noteWindow(owner_a, 0);
    var many: [12][2][]const u8 = undefined;
    for (&many, 0..) |*m, i| m.* = .{ try std.fmt.allocPrint(f.a, "Show {d}", .{i + 1}), try std.fmt.allocPrint(f.a, "s{d}", .{i + 1}) };
    try t.expect(f.bridge.sendButtons(owner_a, "Waiting for you, oldest first:", &many) != null);
    const ls = try f.lines(owner_a, "\"type\":\"list\"");
    try t.expect(ls.len >= 2);
    var rows: usize = 0;
    for (ls) |l| {
        const v = jv.parse(f.a, l).?;
        const sections = jv.arr(jv.at(v, &.{ "body", "interactive", "action", "sections" })).?;
        var in_message: usize = 0;
        for (sections) |s| in_message += jv.arr(jv.get(s, "rows")).?.len;
        try t.expect(in_message <= max_rows);
        rows += in_message;
    }
    try t.expectEqual(12, rows);
    for (1..13) |i| try t.expect(std.mem.indexOf(u8, try outbox(&f.e), try std.fmt.allocPrint(f.a, "\"id\":\"s{d}\"", .{i})) != null);
    // the second list refused: the first has arrived, so the question has
    // too, and its caller sends none of it again
    const calls = f.e.server.wa_failed.load(.acquire);
    try f.e.tmp.dir.writeFile(t.io, .{ .sub_path = "whatsapp/fail.json", .data = try std.fmt.allocPrint(f.a, "{{\"status\":500,\"after\":{d},\"count\":1}}", .{calls + 1}) });
    try t.expect(f.bridge.sendButtons(owner_a, "Once more:", &many) != null);
    try t.expectEqual(1, (try f.lines(owner_a, "Once more:")).len);
    try t.expectEqual(ls.len + 1, (try f.lines(owner_a, "\"type\":\"list\"")).len);
}

test "whatsapp_a_member_joins_with_a_code_and_gets_a_shared_conversation" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    // the owner asks for a code on WhatsApp
    try f.text(owner_a, "/member add anna");
    try f.waitOut("Code for anna: ");
    const out = try outbox(&f.e);
    const at = std.mem.indexOf(u8, out, "Code for anna: ").? + "Code for anna: ".len;
    const code = out[at..][0..8];
    // a wrong code first, then the right one, from the member's number
    try f.text(member_n, "/join ABCDEFGH");
    try f.waitOut("That code is wrong or has expired.");
    try f.text(member_n, try std.fmt.allocPrint(f.a, "/join {s}", .{code}));
    try f.waitOut("Hi Anna, you're in.");
    try t.expectEqual(1, (try f.lines(member_n, "Hi Anna, you're in.")).len);
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        const e = f.core.convs.find("anna") orelse return error.TestUnexpectedResult;
        try t.expectEqual(conversations.Kind.whatsapp, e.channel);
        try t.expectEqual(conversations.Audience.shared, e.audience);
        try t.expectEqual(chatOf(member_n), e.chat);
    }
    // her message is hers now: a turn in her conversation
    try f.e.script(1, model.textReply("Milk is on the list."));
    try f.text(member_n, "add milk");
    try f.waitOut("Milk is on the list.");
    try t.expectEqual(1, (try f.lines(member_n, "Milk is on the list.")).len);
}

test "whatsapp_a_number_like_an_owners_is_logged_with_its_length" {
    var f: Fix = undefined;
    try f.init("");
    defer f.deinit();
    // owner_a as WhatsApp might send it with a digit more (as Mexico's 52 1)
    const like: u64 = 115550100101;
    try f.text(like, "hello");
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqualStrings("", try outbox(&f.e));
    const log = try f.logText();
    try t.expect(std.mem.indexOf(u8, log, "\"from\":\"0101\",\"digits\":12,\"why\":\"not an allowed number\",\"hint\":") != null);
    try t.expect(std.mem.indexOf(u8, log, "115550100101") == null);
    // a stranger's: no hint
    try f.text(stranger, "hello");
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"from\":\"0199\",\"digits\":11,\"why\":\"not an allowed number\",\"prev\"") != null);
}

test "whatsapp_a_removed_members_conversation_gets_no_more_posts" {
    var f: Fix = undefined;
    var buf: [1024]u8 = undefined;
    // stranger's number was a member's and is in neither list now;
    // member_n's still is
    const convs = try std.fmt.bufPrint(&buf,
        \\{{"name":"cleo","channel":"whatsapp","chat":{d},"thread":0,"audience":"shared","private":false,"created":"2026-11-22T09:00:00Z"}}
        \\{{"name":"anna","channel":"whatsapp","chat":{d},"thread":0,"audience":"shared","private":false,"created":"2026-11-22T09:00:00Z"}}
        \\
    , .{ chatOf(stranger), chatOf(member_n) });
    try f.initWith("", .{ .convs = convs });
    defer f.deinit();
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        try t.expect(f.core.convs.find("cleo") == null);
        try t.expect(f.core.convs.find("anna") != null);
    }
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"conversation removed\",\"name\":\"cleo\"") != null);
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"conversation removed\",\"name\":\"anna\"") == null);
}

/// A sink whose first take waits until it is let go.
const Blocking = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    n: std.atomic.Value(u32) = .init(0),

    fn sink(k: *Blocking) Sink {
        return .{ .ctx = k, .take = takeIt };
    }

    fn takeIt(ctx: *anyopaque, a: std.mem.Allocator, events: []const Event) void {
        _ = a;
        const k: *Blocking = @ptrCast(@alignCast(ctx));
        _ = k.n.fetchAdd(@intCast(events.len), .acq_rel);
        k.entered.store(true, .release);
        while (!k.release.load(.acquire)) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
};

test "whatsapp_a_post_while_the_webhook_stops_is_answered_503_and_not_taken" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k: Blocking = .{};
    const h = try Hook.start(t.allocator, t.io, .{ .listen = "127.0.0.1:0", .path = "/whatsapp", .app_secret = test_secret, .verify_token = test_verify, .phone_id = test_phone_id, .sink = k.sink() });
    const port = h.port;
    const conn = try sock.connect(t.io, "127.0.0.1", port, 2000);
    const rbuf = try a.alloc(u8, 64 * 1024);
    var wbuf: [16 * 1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, conn, rbuf, &wbuf, 30_000);
    defer sk.close();
    const Req = struct {
        fn post(w: *Io.Writer, p: u16, body: []const u8, sig: []const u8) !void {
            try w.print("POST /whatsapp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Hub-Signature-256: {s}\r\n\r\n{s}", .{ p, body.len, sig, body });
        }
    };
    // a post on a connection kept open; its messages are being taken
    const body1 = try post(a, owner_a, "wamid.stop1", "\"type\":\"text\",\"text\":{\"body\":\"first\"}");
    try Req.post(&sk.writer, port, body1, try sign(a, test_secret, body1));
    try sk.writer.flush();
    var waited: u32 = 0;
    while (!k.entered.load(.acquire) and waited < 5000) : (waited += 5) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    try t.expect(k.entered.load(.acquire));
    // meanwhile the handshake and another signed post come on it
    try sk.writer.print("GET /whatsapp?hub.mode=subscribe&hub.challenge=4242&hub.verify_token=" ++ test_verify ++ " HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
    const body2 = try post(a, owner_a, "wamid.stop2", "\"type\":\"text\",\"text\":{\"body\":\"second\"}");
    try Req.post(&sk.writer, port, body2, try sign(a, test_secret, body2));
    try sk.writer.flush();
    t.io.sleep(.fromMilliseconds(100), .awake) catch {};
    // harness stops; then the first post's take ends
    const Stopper = struct {
        fn run(hk: *Hook) void {
            hk.stop();
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.run, .{h});
    waited = 0;
    // (the hook stays until its posts end: not before `release`)
    while (!h.stopping.load(.acquire) and waited < 5000) : (waited += 5) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    k.release.store(true, .release);
    const all = try sk.reader.allocRemaining(a, .limited(1 << 20));
    th.join();
    // the first post: 200; the handshake as ever: 200 with its challenge;
    // the second post: 503, for Meta to send again, and not taken
    var statuses: std.ArrayList(u16) = .empty;
    var it = std.mem.splitSequence(u8, all, "HTTP/1.1 ");
    _ = it.next();
    while (it.next()) |r| try statuses.append(a, try std.fmt.parseInt(u16, r[0..3], 10));
    try t.expectEqualSlices(u16, &.{ 200, 200, 503 }, statuses.items);
    try t.expect(std.mem.indexOf(u8, all, "4242") != null);
    try t.expectEqual(1, k.n.load(.acquire));
}
