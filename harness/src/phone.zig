//! A phone call, served: the WebSocket Twilio's ConversationRelay opens
//! for a call (`relay.zig` has its messages, `ws.zig` its frames). Twilio
//! does the hearing and the speaking; what crosses this socket is text.
//!
//! It listens on the one address `listen` names, plain, like the WhatsApp
//! hook: Twilio dials `wss://` only, so the owner's own tunnel or reverse
//! proxy stands in front and gives it its TLS.
//!
//! A call is taken only when its first message carries the key the brain
//! knows (a `<Parameter name="key">` of the TwiML that started the call):
//! for a call harness placed, a key made for that one call. Twilio's
//! signature on the handshake is looked at and logged, and required only
//! when asked for: which address Twilio signs for a WebSocket is not on its
//! pages, and this has met no real call yet.
//!
//! One thread a call. The brain's callbacks run on it and must not wait;
//! what is to be spoken is queued with `Call.say` from any thread.
const std = @import("std");
const Io = std.Io;
const sock = @import("sock.zig");
const log_mod = @import("log.zig");
const config = @import("config.zig");
const ws = @import("ws.zig");
const relay = @import("relay.zig");

/// What decides about a call and makes its words: the core.
pub const Brain = struct {
    ctx: *anyopaque,
    /// The call's first message came. False: not a call of ours; it is
    /// ended without a word. True: `call` is live until `ended`.
    begin: *const fn (ctx: *anyopaque, call: *Call, setup: relay.Setup) bool,
    /// The person on the phone finished saying something.
    heard: *const fn (ctx: *anyopaque, call: *Call, said: []const u8) void,
    /// The person pressed a key.
    key: *const fn (ctx: *anyopaque, call: *Call, digit: u8) void,
    /// The call is over, however it ended. `call` is gone after this returns.
    ended: *const fn (ctx: *anyopaque, call: *Call) void,
    /// Nothing has been heard for `ms` since the last words were spoken
    /// (by the estimate) or the person last said something: told about
    /// once a second while it lasts. Null: silence is left alone.
    quiet: ?*const fn (ctx: *anyopaque, call: *Call, ms: u32) void = null,
};

pub const Options = struct {
    /// config.parseListen's rules; port 0: a free one, for the tests.
    listen: []const u8,
    /// The one path answered.
    path: []const u8 = "/phone",
    brain: Brain,
    log: ?*log_mod.Log = null,
    /// Twilio's auth token and the address Twilio was told to dial
    /// (`wss://host/phone`), for the handshake's signature. Empty: not looked at.
    auth_token: []const u8 = "",
    url: []const u8 = "",
    /// Refuse a handshake whose signature is missing or wrong.
    require_signature: bool = false,
    /// The handshake's head, and then the first message, must come within this.
    head_ms: u32 = 10_000,
    /// A call ends after this long, whatever is being said.
    max_ms: u32 = 10 * 60 * 1000,
    /// A page of harness's own at `path` with `/try` added (`Page`);
    /// null: there is none, and only calls are answered.
    page: ?Page = null,
    /// Calls at once; one more is refused with 503.
    max_calls: u32 = 1,
    /// How long the TwiML's own greeting is taken to last: the brain's
    /// first words are counted as spoken after it.
    greeting_ms: u32 = 0,
    /// How long one spoken character is taken to last, when the call is to
    /// end after the last words: Twilio's `end` is not known to wait for them.
    ms_per_char: u32 = 75,
};

/// A message from Twilio past this is not read.
const max_message = 64 * 1024;

const Out = struct {
    text: []u8,
    /// The answer ends with this piece.
    last: bool,
    /// The call ends once this piece has been spoken.
    hangup: bool,
};

pub const Call = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Twilio's id of the call ("CA…"), kept for the log.
    sid_buf: [64]u8 = undefined,
    sid_len: usize = 0,
    mutex: Io.Mutex = .init,
    queue: std.ArrayList(Out) = .empty,
    /// The brain's own, for telling its calls apart.
    tag: u64 = 0,
    /// Whole utterances and keys heard so far (the call's thread only).
    heard_n: u32 = 0,

    pub fn sid(c: *const Call) []const u8 {
        return c.sid_buf[0..c.sid_len];
    }

    fn push(c: *Call, text: []const u8, last: bool, hangup: bool) void {
        const copy = c.gpa.dupe(u8, text) catch return;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        c.queue.append(c.gpa, .{ .text = copy, .last = last, .hangup = hangup }) catch c.gpa.free(copy);
    }

    /// Speaks `text` as one whole answer. From any thread, while the call is live.
    pub fn say(c: *Call, text: []const u8) void {
        c.push(text, true, false);
    }

    /// Speaks `text` and ends the call after it.
    pub fn finish(c: *Call, text: []const u8) void {
        c.push(text, true, true);
    }

    fn take(c: *Call) ?Out {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.queue.items.len == 0) return null;
        return c.queue.orderedRemove(0);
    }

    fn deinit(c: *Call) void {
        for (c.queue.items) |o| c.gpa.free(o.text);
        c.queue.deinit(c.gpa);
    }
};

/// Twilio's signature of a request without a body: HMAC-SHA1 of the address
/// under the auth token, in base64.
pub fn signature(auth_token: []const u8, url: []const u8) [28]u8 {
    var mac: [20]u8 = undefined;
    std.crypto.auth.hmac.HmacSha1.create(&mac, url, auth_token);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &mac);
    return out;
}

/// How a handshake's signature stood.
pub const Signed = enum {
    /// No auth token or address is set: not looked at.
    unchecked,
    /// The header is not there.
    none,
    /// It is the signature of the address as set (`wss://…`).
    wss,
    /// It is the signature of the address with `https://` for `wss://`.
    https,
    wrong,

    pub fn good(s: Signed) bool {
        return s == .wss or s == .https;
    }
};

pub fn signed(a: std.mem.Allocator, auth_token: []const u8, url: []const u8, header: ?[]const u8) Signed {
    if (auth_token.len == 0 or url.len == 0) return .unchecked;
    const got = std.mem.trim(u8, header orelse return .none, " ");
    if (got.len != 28) return .wrong;
    const as_set = signature(auth_token, url);
    if (std.crypto.timing_safe.eql([28]u8, as_set, got[0..28].*)) return .wss;
    if (std.mem.startsWith(u8, url, "wss://")) {
        const other = std.fmt.allocPrint(a, "https://{s}", .{url["wss://".len..]}) catch return .wrong;
        defer a.free(other);
        const as_https = signature(auth_token, other);
        if (std.crypto.timing_safe.eql([28]u8, as_https, got[0..28].*)) return .https;
    }
    return .wrong;
}

/// A page beside the calls: asked for with GET, and with POST when its
/// form is sent (`post`: the form's body). What it returns is HTML, in `a`.
pub const Page = struct {
    ctx: *anyopaque,
    serve: *const fn (ctx: *anyopaque, a: std.mem.Allocator, post: ?[]const u8) []const u8,

    /// The longest form taken.
    pub const max_post = 512;
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    listener: sock.Listener,
    port: u16,
    addr_buf: [64]u8 = undefined,
    addr_len: usize = 0,
    wake_host: [48]u8 = undefined,
    wake_len: usize = 0,
    o: Options,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Connections being served, calls or not.
    active: std.atomic.Value(u32) = .init(0),
    /// Calls past their handshake.
    calls: std.atomic.Value(u32) = .init(0),

    pub fn start(gpa: std.mem.Allocator, io: Io, o: Options) !*Server {
        var ip = config.parseListen(o.listen) orelse return error.BadAddress;
        if (o.path.len < 2 or o.path[0] != '/') return error.BadAddress;
        const listener = try sock.Listener.openOn(ip);
        errdefer listener.close();
        switch (ip) {
            .ip4 => |*x| x.port = listener.port,
            .ip6 => |*x| x.port = listener.port,
        }
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.port, .o = o };
        s.addr_len = (std.fmt.bufPrint(&s.addr_buf, "{f}", .{ip}) catch return error.BadAddress).len;
        const host = s.addr_buf[0 .. std.mem.lastIndexOfScalar(u8, s.addr_buf[0..s.addr_len], ':') orelse 0];
        const bare = std.mem.trim(u8, host, "[]");
        @memcpy(s.wake_host[0..bare.len], bare);
        s.wake_len = bare.len;
        if (o.log) |l| l.write(.chat, false, .{ .event = "phone listening", .address = s.address() }) catch {};
        s.thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        return s;
    }

    pub fn address(s: *const Server) []const u8 {
        return s.addr_buf[0..s.addr_len];
    }

    /// Stops listening and ends the calls going: each is told to end and
    /// its thread is waited for.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        if (sock.connect(s.io, s.wake_host[0..s.wake_len], s.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        if (s.thread) |th| th.join();
        var waited: u32 = 0;
        while (s.active.load(.acquire) > 0 and waited < 15_000) : (waited += 5) s.io.sleep(.fromMilliseconds(5), .awake) catch {};
        s.listener.close();
        if (s.o.log) |l| l.write(.chat, false, .{ .event = "phone stopped", .address = s.address() }) catch {};
        if (s.active.load(.acquire) > 0) return;
        s.gpa.destroy(s);
    }

    fn acceptLoop(s: *Server) void {
        while (!s.stopping.load(.acquire)) {
            const got = s.listener.acceptWithin(s.io, 500, &s.stopping) catch {
                s.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            const conn = got orelse continue;
            if (s.stopping.load(.acquire) or s.active.load(.acquire) >= s.o.max_calls + 8) {
                sock.closeHandle(conn);
                continue;
            }
            _ = s.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ s, conn }) catch {
                sock.closeHandle(conn);
                _ = s.active.fetchSub(1, .acq_rel);
                continue;
            };
            th.detach();
        }
    }

    fn note(s: *Server, fields: anytype) void {
        if (s.o.log) |l| l.write(.chat, false, fields) catch {};
    }

    fn serve(s: *Server, conn: sock.Handle) void {
        defer {
            sock.closeHandle(conn);
            _ = s.active.fetchSub(1, .acq_rel);
        }
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var rbuf: [8 * 1024]u8 = undefined;
        var wbuf: [1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(s.io, conn, &rbuf, &wbuf, s.o.head_ms);
        sk.setLimits(s.o.head_ms, s.o.head_ms, &s.stopping);
        var http_server = std.http.Server.init(&sk.reader, &sk.writer);
        var req = http_server.receiveHead() catch return;
        const target = req.head.target;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        if (s.o.page) |pg| if (path.len == s.o.path.len + 4 and std.mem.startsWith(u8, path, s.o.path) and std.mem.endsWith(u8, path, "/try")) return servePage(&req, pg, a);
        if (!std.mem.eql(u8, path, s.o.path)) return refuse(&req, .not_found);
        if (req.head.method != .GET) return refuse(&req, .method_not_allowed);
        var key: ?[]const u8 = null;
        var upgrade = false;
        var version13 = false;
        var sig: ?[]const u8 = null;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) key = std.mem.trim(u8, h.value, " ");
            if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) upgrade = std.ascii.eqlIgnoreCase(std.mem.trim(u8, h.value, " "), "websocket");
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-version")) version13 = std.mem.eql(u8, std.mem.trim(u8, h.value, " "), "13");
            if (std.ascii.eqlIgnoreCase(h.name, "x-twilio-signature")) sig = h.value;
        }
        const k = key orelse return refuse(&req, .bad_request);
        if (!upgrade or !version13 or k.len != 24) return refuse(&req, .bad_request);
        const how = signed(s.gpa, s.o.auth_token, s.o.url, sig);
        if (s.o.require_signature and !how.good()) {
            s.note(.{ .event = "phone refused", .why = "signature", .signature = @tagName(how) });
            return refuse(&req, .forbidden);
        }
        if (s.calls.fetchAdd(1, .acq_rel) >= s.o.max_calls) {
            _ = s.calls.fetchSub(1, .acq_rel);
            s.note(.{ .event = "phone refused", .why = "busy" });
            return refuse(&req, .service_unavailable);
        }
        var held = true;
        defer s.release(&held);
        var head: std.ArrayList(u8) = .empty;
        ws.switching(&head, a, k) catch return;
        sock.sendAll(conn, head.items, 5000) catch return;
        // what came after the head is already the first frame's
        var in: std.ArrayList(u8) = .empty;
        in.appendSlice(a, sk.reader.buffer[sk.reader.seek..sk.reader.end]) catch return;
        s.session(a, conn, &in, how, &held);
    }

    /// Gives the call's place back, once.
    fn release(s: *Server, held: *bool) void {
        if (!held.*) return;
        held.* = false;
        _ = s.calls.fetchSub(1, .acq_rel);
    }

    /// The call is over: the brain is told and the place is free again.
    /// Before the closing frames go out, so that whoever sees the call
    /// closed can ring again at once.
    fn over(s: *Server, call: *Call, live: bool, started: i128, held: *bool) void {
        if (!held.*) return;
        if (live) {
            s.o.brain.ended(s.o.brain.ctx, call);
            const secs: i64 = @intCast(@divFloor(sock.nowNs(s.io) - started, std.time.ns_per_s));
            s.note(.{ .event = "phone call ended", .call = call.sid(), .seconds = secs });
        }
        s.release(held);
    }

    /// The page, or what its form brought. Never kept by a browser or a
    /// proxy, and it loads nothing from anywhere.
    fn servePage(req: *std.http.Server.Request, pg: Page, a: std.mem.Allocator) void {
        var post: ?[]const u8 = null;
        switch (req.head.method) {
            .GET => {},
            .POST => {
                var body_buf: [1024]u8 = undefined;
                if (req.head.content_length) |n| if (n > Page.max_post) {
                    // read off first: closed with its body unread, Windows
                    // resets the connection and the answer is lost
                    if (n <= 1 << 20) if (req.readerExpectContinue(&body_buf)) |r| {
                        _ = r.discardRemaining() catch {};
                    } else |_| {};
                    return refuse(req, .payload_too_large);
                };
                const r = req.readerExpectContinue(&body_buf) catch return;
                post = r.allocRemaining(a, .limited(Page.max_post)) catch return refuse(req, .payload_too_large);
            },
            else => return refuse(req, .method_not_allowed),
        }
        const html = pg.serve(pg.ctx, a, post);
        req.respond(html, .{ .status = if (html.len > 0) .ok else .internal_server_error, .keep_alive = false, .extra_headers = &.{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "referrer-policy", .value = "no-referrer" },
            .{ .name = "content-security-policy", .value = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'" },
        } }) catch {};
    }

    fn refuse(req: *std.http.Server.Request, status: std.http.Status) void {
        req.respond("", .{ .status = status, .keep_alive = false }) catch {};
    }

    fn sendText(s: *Server, a: std.mem.Allocator, conn: sock.Handle, json: []const u8) bool {
        _ = s;
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(a);
        ws.put(&frame, a, .text, json) catch return false;
        sock.sendAll(conn, frame.items, 5000) catch return false;
        return true;
    }

    /// The call, from the first frame to its end.
    fn session(s: *Server, a: std.mem.Allocator, conn: sock.Handle, in: *std.ArrayList(u8), how: Signed, held: *bool) void {
        const started = sock.nowNs(s.io);
        var call: Call = .{ .gpa = s.gpa, .io = s.io };
        defer call.deinit();
        var live = false;
        defer s.over(&call, live, started, held);
        var message: std.ArrayList(u8) = .empty;
        var out: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        // when the last words queued will have been spoken, by the estimate
        var spoken_by: i128 = started;
        var hangup_at: ?i128 = null;
        // when the person was last heard, and the brain last told of silence
        var heard_at: i128 = started;
        var quiet_told: i128 = started;
        var why: []const u8 = "closed";
        loop: while (true) {
            const now = sock.nowNs(s.io);
            if (s.stopping.load(.acquire)) {
                why = "stopping";
                break;
            }
            if (now - started > @as(i128, s.o.max_ms) * std.time.ns_per_ms) {
                why = "too long";
                break;
            }
            if (!live and now - started > @as(i128, s.o.head_ms) * std.time.ns_per_ms) {
                why = "no setup";
                break;
            }
            if (hangup_at) |at| if (now >= at) {
                why = "finished";
                break;
            };
            // what the brain queued, a sentence a frame
            while (live and hangup_at == null) {
                const o = call.take() orelse break;
                defer s.gpa.free(o.text);
                var at: usize = 0;
                while (relay.piece(o.text, at)) |p| {
                    at += p.len;
                    out.clearRetainingCapacity();
                    relay.text(&out, a, p, o.last and at >= o.text.len) catch break :loop;
                    if (!s.sendText(a, conn, out.items)) break :loop;
                }
                if (o.text.len == 0 and o.last) {
                    out.clearRetainingCapacity();
                    relay.text(&out, a, "", true) catch break :loop;
                    if (!s.sendText(a, conn, out.items)) break :loop;
                }
                const base = @max(spoken_by, now);
                spoken_by = base + @as(i128, o.text.len) * s.o.ms_per_char * std.time.ns_per_ms;
                if (o.hangup) hangup_at = spoken_by + 800 * std.time.ns_per_ms;
            }
            if (live and hangup_at == null) if (s.o.brain.quiet) |quiet| {
                const since = @max(spoken_by, heard_at);
                if (now > since and now - quiet_told >= std.time.ns_per_s) {
                    quiet_told = now;
                    quiet(s.o.brain.ctx, &call, @intCast(@min(@divFloor(now - since, std.time.ns_per_ms), std.math.maxInt(u32))));
                }
            };
            const n = (sock.recvWithin(conn, &chunk, 50) catch break) orelse continue;
            if (n == 0) break;
            in.appendSlice(a, chunk[0..n]) catch break;
            while (true) {
                const f = (ws.take(in.items, max_message) catch {
                    why = "bad frame";
                    break :loop;
                }) orelse break;
                switch (f.op) {
                    .ping => {
                        var pong: std.ArrayList(u8) = .empty;
                        defer pong.deinit(a);
                        ws.put(&pong, a, .pong, f.payload) catch break :loop;
                        sock.sendAll(conn, pong.items, 5000) catch break :loop;
                    },
                    .pong => {},
                    .close => {
                        why = "hung up";
                        s.over(&call, live, started, held);
                        var bye: std.ArrayList(u8) = .empty;
                        defer bye.deinit(a);
                        ws.putClose(&bye, a, 1000) catch {};
                        sock.sendAll(conn, bye.items, 1000) catch {};
                        return;
                    },
                    .text, .binary, .cont => {
                        if (message.items.len + f.payload.len > max_message) {
                            why = "too long a message";
                            break :loop;
                        }
                        message.appendSlice(a, f.payload) catch break :loop;
                        if (f.fin) {
                            const was_live = live;
                            const heard_before = call.heard_n;
                            const keep = s.take(a, &call, &live, message.items, how);
                            message.clearRetainingCapacity();
                            heard_at = sock.nowNs(s.io);
                            // Twilio is saying the greeting from now
                            if (live and !was_live) spoken_by = heard_at + @as(i128, s.o.greeting_ms) * std.time.ns_per_ms;
                            if (!keep) {
                                why = "not ours";
                                break :loop;
                            }
                            // the person spoke or pressed a key: what was being said is
                            // over or was cut off, so the next words start now
                            if (hangup_at == null and call.heard_n != heard_before) spoken_by = @min(spoken_by, heard_at);
                        }
                    },
                    _ => {},
                }
                const rest = in.items.len - f.used;
                std.mem.copyForwards(u8, in.items[0..rest], in.items[f.used..]);
                in.shrinkRetainingCapacity(rest);
            }
        }
        // ours to end: Twilio's end message, then the WebSocket's close
        s.over(&call, live, started, held);
        out.clearRetainingCapacity();
        if (live) {
            relay.end(&out, a, null) catch {};
            _ = s.sendText(a, conn, out.items);
        }
        var bye: std.ArrayList(u8) = .empty;
        ws.putClose(&bye, a, 1000) catch {};
        sock.sendAll(conn, bye.items, 1000) catch {};
        if (live or !std.mem.eql(u8, why, "closed")) s.note(.{ .event = "phone call closing", .why = why });
    }

    /// One whole message from Twilio. False: end the call.
    fn take(s: *Server, a: std.mem.Allocator, call: *Call, live: *bool, bytes: []const u8, how: Signed) bool {
        const m = relay.read(a, bytes) orelse return live.*;
        switch (m) {
            .setup => |setup| {
                if (live.*) return true;
                call.sid_len = @min(setup.call.len, call.sid_buf.len);
                @memcpy(call.sid_buf[0..call.sid_len], setup.call[0..call.sid_len]);
                if (!s.o.brain.begin(s.o.brain.ctx, call, setup)) {
                    s.note(.{ .event = "phone refused", .why = "not a call of ours", .signature = @tagName(how) });
                    return false;
                }
                live.* = true;
                s.note(.{ .event = "phone call", .call = call.sid(), .direction = setup.direction, .signature = @tagName(how) });
            },
            .prompt => |p| if (live.* and p.last and p.said.len > 0) {
                call.heard_n +%= 1;
                s.o.brain.heard(s.o.brain.ctx, call, p.said);
            },
            .dtmf => |d| if (live.*) {
                call.heard_n +%= 1;
                s.o.brain.key(s.o.brain.ctx, call, d);
            },
            .interrupt => {},
            .failed => |d| s.note(.{ .event = "phone told", .description = d[0..@min(d.len, 300)] }),
            .other => {},
        }
        // before the setup nothing else is taken
        return live.* or m == .other;
    }
};

/// The other side of a call, as Twilio is: for the tests and the stand-in.
pub const Dial = struct {
    io: Io,
    conn: sock.Handle,
    a: std.mem.Allocator,
    in: std.ArrayList(u8) = .empty,
    /// The status line's number.
    status: u16 = 0,

    pub const Head = struct { path: []const u8 = "/phone", signature: ?[]const u8 = null, key: []const u8 = "dGhlIHNhbXBsZSBub25jZQ==", upgrade: bool = true };

    /// Connects and shakes hands. `status` is 101 when a call can go on.
    pub fn open(io: Io, a: std.mem.Allocator, host: []const u8, port: u16, h: Head) !Dial {
        const conn = try sock.connect(io, host, port, 2000);
        errdefer sock.closeHandle(conn);
        var d: Dial = .{ .io = io, .conn = conn, .a = a };
        var head: std.ArrayList(u8) = .empty;
        try head.print(a, "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ h.path, host, port });
        if (h.upgrade) try head.print(a, "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n", .{h.key});
        if (h.signature) |x| try head.print(a, "X-Twilio-Signature: {s}\r\n", .{x});
        try head.appendSlice(a, "\r\n");
        try sock.sendAll(conn, head.items, 2000);
        var chunk: [2048]u8 = undefined;
        var waited: u32 = 0;
        while (std.mem.indexOf(u8, d.in.items, "\r\n\r\n") == null) {
            const n = (try sock.recvWithin(conn, &chunk, 100)) orelse {
                waited += 100;
                if (waited > 5000) return error.Timeout;
                continue;
            };
            if (n == 0) break;
            try d.in.appendSlice(a, chunk[0..n]);
        }
        if (d.in.items.len < 12) return error.BadResponse;
        d.status = try std.fmt.parseInt(u16, d.in.items[9..12], 10);
        if (std.mem.indexOf(u8, d.in.items, "\r\n\r\n")) |end| {
            const rest = d.in.items.len - (end + 4);
            std.mem.copyForwards(u8, d.in.items[0..rest], d.in.items[end + 4 ..]);
            d.in.shrinkRetainingCapacity(rest);
        }
        return d;
    }

    pub const Answer = struct { status: u16, text: []const u8 };

    /// A plain request to the listener, as a browser sends one: GET, or
    /// POST with `post` as a form's body (`method`: another verb). The
    /// whole answer, head and body, in `a`.
    pub fn ask(io: Io, a: std.mem.Allocator, host: []const u8, port: u16, path: []const u8, post: ?[]const u8, method: ?[]const u8) !Answer {
        const conn = try sock.connect(io, host, port, 2000);
        defer sock.closeHandle(conn);
        var head: std.ArrayList(u8) = .empty;
        try head.print(a, "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n", .{ method orelse if (post != null) "POST" else "GET", path, host, port });
        if (post) |body| try head.print(a, "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }) else try head.appendSlice(a, "\r\n");
        try sock.sendAll(conn, head.items, 2000);
        var in: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        var waited: u32 = 0;
        while (true) {
            const n = (sock.recvWithin(conn, &chunk, 100) catch break) orelse {
                waited += 100;
                if (waited > 8000) return error.Timeout;
                continue;
            };
            if (n == 0) break;
            try in.appendSlice(a, chunk[0..n]);
        }
        if (in.items.len < 12) return error.BadResponse;
        return .{ .status = try std.fmt.parseInt(u16, in.items[9..12], 10), .text = in.items };
    }

    pub fn close(d: *Dial) void {
        sock.closeHandle(d.conn);
    }

    /// One message, as a masked text frame.
    pub fn send(d: *Dial, json: []const u8) !void {
        var f: std.ArrayList(u8) = .empty;
        try ws.putMasked(&f, d.a, .text, json, .{ 0x12, 0x34, 0x56, 0x78 });
        try sock.sendAll(d.conn, f.items, 2000);
    }

    pub const Got = union(enum) { text: []const u8, closed, nothing };

    /// The server's next message within `ms`. The server's frames are not
    /// masked, so they are read here and not with `ws.take`.
    pub fn next(d: *Dial, ms: u32) !Got {
        var chunk: [4096]u8 = undefined;
        var waited: u32 = 0;
        while (true) {
            if (d.in.items.len >= 2) {
                const b1 = d.in.items[1];
                var len: usize = b1 & 0x7f;
                var at: usize = 2;
                if (len == 126 and d.in.items.len >= 4) {
                    len = (@as(usize, d.in.items[2]) << 8) | d.in.items[3];
                    at = 4;
                }
                if ((b1 & 0x7f) != 126 or at == 4) if (d.in.items.len >= at + len) {
                    const op = d.in.items[0] & 0x0f;
                    const payload = try d.a.dupe(u8, d.in.items[at..][0..len]);
                    const rest = d.in.items.len - (at + len);
                    std.mem.copyForwards(u8, d.in.items[0..rest], d.in.items[at + len ..]);
                    d.in.shrinkRetainingCapacity(rest);
                    if (op == 8) return .closed;
                    if (op == 1) return .{ .text = payload };
                    continue;
                };
            }
            if (waited >= ms) return .nothing;
            const n = (try sock.recvWithin(d.conn, &chunk, 20)) orelse {
                waited += 20;
                continue;
            };
            if (n == 0) return .closed;
            try d.in.appendSlice(d.a, chunk[0..n]);
        }
    }
};

const t = std.testing;

/// The test brain: takes calls whose key is "k1", says a greeting, repeats
/// what it hears, and ends the call when it hears "bye" or the key 9.
const Echo = struct {
    mutex: Io.Mutex = .init,
    begun: u32 = 0,
    ended_n: u32 = 0,
    heard_buf: [256]u8 = undefined,
    heard_len: usize = 0,
    keys: [8]u8 = undefined,
    keys_len: usize = 0,
    nudges: u32 = 0,

    /// Silence of 300 ms: asked once, then the call ends.
    fn quietly(ctx: *anyopaque, call: *Call, ms: u32) void {
        const e: *Echo = @ptrCast(@alignCast(ctx));
        if (ms < 300) return;
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        e.nudges += 1;
        if (e.nudges == 1) call.say("Are you there?") else call.finish("Goodbye.");
    }

    fn brain(e: *Echo) Brain {
        return .{ .ctx = e, .begin = begin, .heard = heard, .key = key, .ended = ended };
    }

    fn begin(ctx: *anyopaque, call: *Call, setup: relay.Setup) bool {
        const e: *Echo = @ptrCast(@alignCast(ctx));
        const k = setup.parameter("key") orelse return false;
        if (!std.mem.eql(u8, k, "k1")) return false;
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        e.begun += 1;
        call.say("Good evening. The car is unlocked. Shall I lock it?");
        return true;
    }

    fn heard(ctx: *anyopaque, call: *Call, said: []const u8) void {
        const e: *Echo = @ptrCast(@alignCast(ctx));
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        e.heard_len = @min(said.len, e.heard_buf.len);
        @memcpy(e.heard_buf[0..e.heard_len], said[0..e.heard_len]);
        if (std.mem.eql(u8, said, "bye")) return call.finish("Goodbye.");
        call.say(said);
    }

    fn key(ctx: *anyopaque, call: *Call, digit: u8) void {
        const e: *Echo = @ptrCast(@alignCast(ctx));
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        if (e.keys_len < e.keys.len) {
            e.keys[e.keys_len] = digit;
            e.keys_len += 1;
        }
        if (digit == '9') call.finish("");
    }

    fn ended(ctx: *anyopaque, call: *Call) void {
        _ = call;
        const e: *Echo = @ptrCast(@alignCast(ctx));
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        e.ended_n += 1;
    }

    fn count(e: *Echo, comptime field: []const u8) u32 {
        e.mutex.lockUncancelable(t.io);
        defer e.mutex.unlock(t.io);
        return @field(e, field);
    }
};

const setup_k1 = "{\"type\":\"setup\",\"sessionId\":\"VX1\",\"accountSid\":\"AC1\",\"callSid\":\"CA1\",\"from\":\"+15550100\",\"to\":\"+15550101\",\"direction\":\"outbound-api\",\"customParameters\":{\"key\":\"k1\"}}";

const Fix = struct {
    echo: Echo = .{},
    s: *Server = undefined,
    arena: std.heap.ArenaAllocator = undefined,

    fn init(f: *Fix, o: Options) !void {
        f.* = .{};
        f.arena = .init(t.allocator);
        var opts = o;
        opts.brain = f.echo.brain();
        opts.ms_per_char = 2;
        f.s = try Server.start(t.allocator, t.io, opts);
    }

    fn deinit(f: *Fix) void {
        f.s.stop();
        f.arena.deinit();
    }

    fn dial(f: *Fix, h: Dial.Head) !Dial {
        return Dial.open(t.io, f.arena.allocator(), "127.0.0.1", f.s.port, h);
    }

    fn waitFor(f: *Fix, comptime field: []const u8, n: u32) !void {
        var waited: u32 = 0;
        while (f.echo.count(field) < n) : (waited += 5) {
            if (waited > 5000) return error.Timeout;
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
};

fn expectText(got: Dial.Got, want: []const u8) !void {
    switch (got) {
        .text => |x| try t.expectEqualStrings(want, x),
        else => {
            std.debug.print("expected {s}, got {s}\n", .{ want, @tagName(got) });
            return error.TestExpectedEqual;
        },
    }
}

test "signature_is_hmac_sha1_of_the_address_in_base64" {
    // RFC 2202's second case, in base64
    const got = signature("Jefe", "what do ya want for nothing?");
    try t.expectEqualStrings("7/zfauXrL6LSdBbV8YTfnCWafHk=", &got);
}

test "a_handshakes_signature_is_told_apart" {
    const a = t.allocator;
    const url = "wss://example.com/phone";
    const as_wss = signature("tok", url);
    const as_https = signature("tok", "https://example.com/phone");
    try t.expectEqual(Signed.wss, signed(a, "tok", url, &as_wss));
    try t.expectEqual(Signed.https, signed(a, "tok", url, &as_https));
    try t.expectEqual(Signed.wrong, signed(a, "other", url, &as_wss));
    try t.expectEqual(Signed.wrong, signed(a, "tok", url, "short"));
    try t.expectEqual(Signed.none, signed(a, "tok", url, null));
    try t.expectEqual(Signed.unchecked, signed(a, "", url, &as_wss));
    try t.expect(Signed.https.good() and !Signed.none.good() and !Signed.unchecked.good());
}

test "a_call_is_greeted_a_sentence_a_frame_heard_and_ended_after_the_goodbye" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer f.deinit();
    var d = try f.dial(.{});
    defer d.close();
    try t.expectEqual(101, d.status);
    try d.send(setup_k1);
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"Good evening. \",\"last\":false}");
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"The car is unlocked. \",\"last\":false}");
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"Shall I lock it?\",\"last\":true}");
    // a part of an utterance is not acted on; the whole one is
    try d.send("{\"type\":\"prompt\",\"voicePrompt\":\"yes pl\",\"lang\":\"en-US\",\"last\":false}");
    try d.send("{\"type\":\"prompt\",\"voicePrompt\":\"yes please\",\"lang\":\"en-US\",\"last\":true}");
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"yes please\",\"last\":true}");
    try t.expectEqualStrings("yes please", f.echo.heard_buf[0..f.echo.heard_len]);
    try d.send("{\"type\":\"dtmf\",\"digit\":\"4\"}");
    try d.send("{\"type\":\"prompt\",\"voicePrompt\":\"bye\",\"lang\":\"en-US\",\"last\":true}");
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"Goodbye.\",\"last\":true}");
    // the end message comes after the goodbye had its time, then the close
    try expectText(try d.next(5000), "{\"type\":\"end\"}");
    try t.expect((try d.next(3000)) == .closed);
    try f.waitFor("ended_n", 1);
    try t.expectEqual(1, f.echo.count("begun"));
    try t.expectEqualStrings("4", f.echo.keys[0..f.echo.keys_len]);
}

test "a_call_without_the_key_is_ended_without_a_word" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer f.deinit();
    for ([_][]const u8{
        "{\"type\":\"setup\",\"sessionId\":\"VX1\",\"callSid\":\"CA1\",\"customParameters\":{\"key\":\"k2\"}}",
        "{\"type\":\"setup\",\"sessionId\":\"VX1\",\"callSid\":\"CA1\"}",
        // words before any setup
        "{\"type\":\"prompt\",\"voicePrompt\":\"hello\",\"last\":true}",
    }) |first| {
        var d = try f.dial(.{});
        defer d.close();
        try t.expectEqual(101, d.status);
        try d.send(first);
        try t.expect((try d.next(3000)) == .closed);
    }
    try t.expectEqual(0, f.echo.count("begun"));
    try t.expectEqual(0, f.echo.count("ended_n"));
}

test "the_place_is_free_again_by_the_time_a_refused_call_is_seen_closed" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer f.deinit();
    var round: u32 = 0;
    while (round < 40) : (round += 1) {
        var bad = try f.dial(.{});
        defer bad.close();
        try t.expectEqual(101, bad.status);
        try bad.send("{\"type\":\"setup\",\"sessionId\":\"VX1\",\"callSid\":\"CA1\",\"customParameters\":{\"key\":\"k2\"}}");
        try t.expect((try bad.next(3000)) == .closed);
        try t.expectEqual(0, f.s.calls.load(.acquire));
        // at once, with no wait: the next call is let in
        var d = try f.dial(.{});
        try t.expectEqual(101, d.status);
        d.close();
        var waited: u32 = 0;
        while (f.s.calls.load(.acquire) > 0 and waited < 3000) : (waited += 5) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try t.expectEqual(0, f.echo.count("begun"));
}

const EchoPage = struct {
    fn serve(ctx: *anyopaque, a: std.mem.Allocator, post: ?[]const u8) []const u8 {
        _ = ctx;
        return std.fmt.allocPrint(a, "<p>page: {s}</p>", .{post orelse "(get)"}) catch "";
    }
};

test "the_page_beside_the_calls_is_served_only_where_it_is_set_and_takes_a_short_form" {
    var f: Fix = undefined;
    var nothing: u8 = 0;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined, .page = .{ .ctx = &nothing, .serve = EchoPage.serve } });
    defer f.deinit();
    const a = f.arena.allocator();
    const got = try Dial.ask(t.io, a, "127.0.0.1", f.s.port, "/phone/try", null, null);
    try t.expectEqual(200, got.status);
    for ([_][]const u8{ "<p>page: (get)</p>", "content-type: text/html; charset=utf-8", "cache-control: no-store", "default-src 'none'", "x-content-type-options: nosniff" }) |needle|
        try t.expect(std.mem.indexOf(u8, got.text, needle) != null);
    const sent = try Dial.ask(t.io, a, "127.0.0.1", f.s.port, "/phone/try?x=1", "number=1&code=2", null);
    try t.expectEqual(200, sent.status);
    try t.expect(std.mem.indexOf(u8, sent.text, "<p>page: number=1&code=2</p>") != null);
    // a form longer than a number and a code is not read
    const long = try a.alloc(u8, Page.max_post + 1);
    @memset(long, 'x');
    try t.expectEqual(413, (try Dial.ask(t.io, a, "127.0.0.1", f.s.port, "/phone/try", long, null)).status);
    try t.expectEqual(405, (try Dial.ask(t.io, a, "127.0.0.1", f.s.port, "/phone/try", null, "DELETE")).status);
    for ([_][]const u8{ "/phone/tryx", "/phone/try/", "/try", "/phone/other" }) |path|
        try t.expectEqual(404, (try Dial.ask(t.io, a, "127.0.0.1", f.s.port, path, null, null)).status);
    // calls are served as ever beside it
    var d = try f.dial(.{});
    defer d.close();
    try t.expectEqual(101, d.status);
    // and with no page set there is none
    var bare: Fix = undefined;
    try bare.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer bare.deinit();
    try t.expectEqual(404, (try Dial.ask(t.io, a, "127.0.0.1", bare.s.port, "/phone/try", null, null)).status);
}

test "only_the_path_and_a_websocket_handshake_are_answered" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer f.deinit();
    var other = try f.dial(.{ .path = "/other" });
    defer other.close();
    try t.expectEqual(404, other.status);
    var plain = try f.dial(.{ .upgrade = false });
    defer plain.close();
    try t.expectEqual(400, plain.status);
    var short = try f.dial(.{ .key = "c2hvcnQ=" });
    defer short.close();
    try t.expectEqual(400, short.status);
}

test "a_required_signature_keeps_an_unsigned_handshake_out" {
    var f: Fix = undefined;
    const url = "wss://example.com/phone";
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined, .auth_token = "tok", .url = url, .require_signature = true });
    defer f.deinit();
    var none = try f.dial(.{});
    defer none.close();
    try t.expectEqual(403, none.status);
    const wrong = signature("other", url);
    var bad = try f.dial(.{ .signature = &wrong });
    defer bad.close();
    try t.expectEqual(403, bad.status);
    const good = signature("tok", "https://example.com/phone");
    var ok = try f.dial(.{ .signature = &good });
    defer ok.close();
    try t.expectEqual(101, ok.status);
}

test "a_second_call_at_once_is_refused_and_a_hang_up_ends_the_first" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined });
    defer f.deinit();
    var d = try f.dial(.{});
    try t.expectEqual(101, d.status);
    try d.send(setup_k1);
    try f.waitFor("begun", 1);
    var second = try f.dial(.{});
    defer second.close();
    try t.expectEqual(503, second.status);
    // the caller hangs up: Twilio closes the socket
    d.close();
    try f.waitFor("ended_n", 1);
    var waited: u32 = 0;
    while (f.s.calls.load(.acquire) > 0 and waited < 3000) : (waited += 5) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    var third = try f.dial(.{});
    defer third.close();
    try t.expectEqual(101, third.status);
}

test "silence_is_told_to_the_brain_after_the_greeting_and_the_words_had_their_time" {
    var echo: Echo = .{};
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var b = echo.brain();
    b.quiet = Echo.quietly;
    // the greeting Twilio speaks takes 1.5 s here: nothing is silence before it is over
    const s = try Server.start(t.allocator, t.io, .{ .listen = "127.0.0.1:0", .brain = b, .ms_per_char = 2, .greeting_ms = 1500 });
    defer s.stop();
    var d = try Dial.open(t.io, arena.allocator(), "127.0.0.1", s.port, .{});
    defer d.close();
    const t0 = sock.nowNs(t.io);
    try d.send(setup_k1);
    for (0..3) |_| _ = try d.next(3000);
    try expectText(try d.next(6000), "{\"type\":\"text\",\"token\":\"Are you there?\",\"last\":true}");
    try t.expect(sock.nowNs(t.io) - t0 >= 1800 * std.time.ns_per_ms);
    // the person speaks: the silence starts over
    try d.send("{\"type\":\"prompt\",\"voicePrompt\":\"hm\",\"lang\":\"en-US\",\"last\":true}");
    try expectText(try d.next(3000), "{\"type\":\"text\",\"token\":\"hm\",\"last\":true}");
    try expectText(try d.next(6000), "{\"type\":\"text\",\"token\":\"Goodbye.\",\"last\":true}");
    try expectText(try d.next(5000), "{\"type\":\"end\"}");
    try t.expectEqual(2, echo.count("nudges"));
}

test "a_stop_ends_a_call_with_the_end_message" {
    var echo: Echo = .{};
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const s = try Server.start(t.allocator, t.io, .{ .listen = "127.0.0.1:0", .brain = echo.brain() });
    var d = try Dial.open(t.io, arena.allocator(), "127.0.0.1", s.port, .{});
    defer d.close();
    try d.send(setup_k1);
    for (0..3) |_| _ = try d.next(3000);
    s.stop();
    try expectText(try d.next(3000), "{\"type\":\"end\"}");
    try t.expectEqual(1, echo.count("ended_n"));
}

test "a_call_that_never_sends_its_setup_is_dropped" {
    var f: Fix = undefined;
    try f.init(.{ .listen = "127.0.0.1:0", .brain = undefined, .head_ms = 300 });
    defer f.deinit();
    var d = try f.dial(.{});
    defer d.close();
    try t.expectEqual(101, d.status);
    try t.expect((try d.next(3000)) == .closed);
    try t.expectEqual(0, f.echo.count("begun"));
}
