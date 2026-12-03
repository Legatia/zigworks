//! A call carried over SIP (RFC 3261) to a provider's trunk, as a user
//! agent that only calls out: INVITE with digest authentication, ACK,
//! CANCEL, BYE, over UDP; the audio as RTP, G.711 µ-law, sent from the
//! port it is received on. What is heard is cut into turns and sent to
//! speech-to-text; what is said comes from text-to-speech.
//!
//! One call at a time. While a call is up a thread of its own sends a
//! packet every 20 ms (the line being said, or silence), takes in what
//! arrives, and answers the server's requests (BYE above all). The thread
//! that serves the agent places and ends the call and talks to the speech
//! services.
//!
//! Not here: TCP, TLS, SRTP, REGISTER, IPv6, STUN or ICE, RTCP, DTMF, a
//! jitter buffer. See the spec (docs/superpowers/specs,
//! 2026-12-03-callmcp-sip-speech-design.md) for what each costs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sock = @import("sock.zig");
const sipmsg = @import("sipmsg.zig");
const digest = @import("digest.zig");
const sdp = @import("sdp.zig");
const rtp = @import("rtp.zig");
const ulaw = @import("ulaw.zig");
const turns = @import("turns.zig");
const speech_mod = @import("speech.zig");
const carrier_mod = @import("carrier.zig");
const jv = @import("jv.zig");
const when = @import("when.zig");

pub const Settings = struct {
    server: []const u8,
    port: u16 = 5060,
    user: []const u8,
    /// The password itself, from the environment; "" when the variable is not set.
    password: []const u8,
    /// As +38610000199.
    caller_id: []const u8,
    ring_ms: u32 = 45_000,
    max_ms: u32 = 600_000,
    /// A file in the state folder for every SIP message; "" for none.
    trace: []const u8 = "",
    cut: turns.Settings = .{},
    agent: []const u8 = "callmcp",
};

/// The file in the state folder that names the dialog of the open call,
/// so that a callmcp started later can end it.
pub const dialog_name = "sip.json";

/// T1 of RFC 3261 section 17.1.1.1.
const t1_ms = 500;
/// After a CANCEL: how long the answer to the INVITE is waited for.
const cancel_wait_ms = 10_000;
/// A call that nothing ended is ended this long after its longest time.
const grace_ms = 30_000;
/// This much loud sound from the other side stops a line being said.
const barge_ms = 240;
const keep_alive_ms = 15_000;
/// Silence sent between the last sentence and BYE.
const linger_ms = 300;
const ms: i128 = std.time.ns_per_ms;
const max_datagram = 8192;
const queue_len = 8;

const up: u8 = 0;
const they_hung_up: u8 = 1;
const ended_at_limit: u8 = 2;

/// What a request inside a dialog is addressed to (RFC 3261, 12.2.1.1).
pub const Hop = struct { uri: []const u8, routes: []const []const u8 };

/// With no route set, the remote target. With a first route that routes
/// loosely (";lr"), the target and the routes as they are. With one that
/// does not, that route is the address and the target goes last.
pub fn routing(a: Allocator, target: []const u8, routes: []const []const u8) !Hop {
    if (routes.len == 0) return .{ .uri = target, .routes = &.{} };
    if (loose(routes[0])) return .{ .uri = target, .routes = routes };
    const rest = try a.alloc([]const u8, routes.len);
    @memcpy(rest[0 .. routes.len - 1], routes[1..]);
    rest[routes.len - 1] = target;
    const first = routes[0];
    return .{ .uri = first[0 .. std.mem.indexOfScalar(u8, first, ';') orelse first.len], .routes = rest };
}

fn loose(uri: []const u8) bool {
    var it = std.mem.splitScalar(u8, uri, ';');
    _ = it.next();
    while (it.next()) |p| {
        if (std.ascii.eqlIgnoreCase(p, "lr") or std.ascii.startsWithIgnoreCase(p, "lr=")) return true;
    }
    return false;
}

/// What both sides call the call.
pub const Dialog = struct {
    call_id: []const u8,
    /// This side, with its tag.
    from: []const u8,
    /// The other side, with its tag once it answered.
    to: []const u8,
    /// Where requests in the dialog are addressed: the Contact of the answer.
    target: []const u8,
    routes: []const []const u8 = &.{},
    /// The number of the last request this side sent.
    cseq: u32,
};

pub fn dialogJson(a: Allocator, id: []const u8, d: Dialog) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{{\"id\":{f},\"call_id\":{f},\"from\":{f},\"to\":{f},\"target\":{f},\"cseq\":{d},\"routes\":[", .{ std.json.fmt(id, .{}), std.json.fmt(d.call_id, .{}), std.json.fmt(d.from, .{}), std.json.fmt(d.to, .{}), std.json.fmt(d.target, .{}), d.cseq });
    for (d.routes, 0..) |r, i| try o.print(a, "{s}{f}", .{ if (i > 0) "," else "", std.json.fmt(r, .{}) });
    try o.appendSlice(a, "]}\n");
    return o.toOwnedSlice(a);
}

/// The dialog a file names, when the file is whole and nothing in it
/// could break a message built from it. The file is the owner's, and may
/// have been edited.
pub fn parseDialog(a: Allocator, text: []const u8, id: ?[]const u8) !?Dialog {
    const v = jv.parse(a, text) orelse return null;
    if (id) |want| if (!std.mem.eql(u8, jv.str(jv.get(v, "id")) orelse "", want)) return null;
    var d: Dialog = .{
        .call_id = jv.str(jv.get(v, "call_id")) orelse return null,
        .from = jv.str(jv.get(v, "from")) orelse return null,
        .to = jv.str(jv.get(v, "to")) orelse return null,
        .target = jv.str(jv.get(v, "target")) orelse return null,
        .cseq = std.math.cast(u32, jv.int(jv.get(v, "cseq")) orelse return null) orelse return null,
    };
    if (!sipmsg.clean(d.call_id) or !sipmsg.clean(d.target) or !oneLine(d.from) or !oneLine(d.to)) return null;
    var routes: std.ArrayList([]const u8) = .empty;
    for (jv.arr(jv.get(v, "routes")) orelse &.{}) |r| {
        const s = jv.str(r) orelse return null;
        if (!sipmsg.clean(s)) return null;
        try routes.append(a, s);
    }
    d.routes = routes.items;
    return d;
}

fn oneLine(s: []const u8) bool {
    if (s.len == 0 or s.len > 512) return false;
    for (s) |c| if (c < ' ' or c == 0x7f) return false;
    return true;
}

/// The UDP socket for signalling, and where the server is.
const Wire = struct {
    io: Io,
    udp: sock.Udp,
    server: sock.Ip4,
    /// This side's address and port, as the Via has them.
    via: []const u8 = "",
    trace_dir: ?Io.Dir = null,
    trace_name: []const u8 = "",

    fn send(w: *const Wire, bytes: []const u8) void {
        w.udp.sendTo(w.server, bytes) catch {};
        w.trace("sent", bytes);
    }

    /// The next SIP message from the server, within `wait_ms`. What comes
    /// from anyone else is dropped. The message points into memory of `a`.
    fn recv(w: *const Wire, a: Allocator, wait_ms: u32) ?sipmsg.Msg {
        const until = sock.nowNs(w.io) + wait_ms * ms;
        const buf = a.alloc(u8, max_datagram) catch return null;
        while (true) {
            var from: sock.Ip4 = undefined;
            const n = (w.udp.recvFrom(buf, &from) catch return null) orelse {
                const left = @divFloor(until - sock.nowNs(w.io), ms);
                if (left <= 0) return null;
                _ = w.udp.wait(@intCast(left));
                continue;
            };
            if (!from.eqlIp(w.server)) continue;
            // an empty line or two: the other side keeping the path open
            if (std.mem.trim(u8, buf[0..n], "\r\n").len == 0) continue;
            w.trace("received", buf[0..n]);
            return sipmsg.parse(a, buf[0..n]) catch continue;
        }
    }

    fn reply(w: *const Wire, a: Allocator, req: *const sipmsg.Msg, status: u16, reason: []const u8) void {
        w.send(sipmsg.response(a, req, .{ .status = status, .reason = reason, .to_tag = "callmcp" }) catch return);
    }

    fn trace(w: *const Wire, way: []const u8, bytes: []const u8) void {
        const dir = w.trace_dir orelse return;
        if (w.trace_name.len == 0) return;
        const f = dir.createFile(w.io, w.trace_name, .{ .truncate = false }) catch return;
        defer f.close(w.io);
        var at = f.length(w.io) catch return;
        var tbuf: [20]u8 = undefined;
        var head: [64]u8 = undefined;
        const now_ms: i64 = @intCast(@divFloor(Io.Clock.real.now(w.io).nanoseconds, std.time.ns_per_ms));
        const h = std.fmt.bufPrint(&head, "--- {s} {s} .{d:0>3}\n", .{ way, when.isoTime(&tbuf, @divFloor(now_ms, 1000)), @as(u32, @intCast(@mod(now_ms, 1000))) }) catch return;
        for ([_][]const u8{ h, bytes, "\n" }) |part| {
            f.writePositionalAll(w.io, part, at) catch return;
            at += part.len;
        }
    }
};

const Call = struct {
    x: *Sip,
    /// The call's own strings.
    arena: std.heap.ArenaAllocator,
    id: []const u8 = "",
    w: Wire,
    rtp_sock: sock.Udp,
    d: Dialog = undefined,
    contact: []const u8 = "",
    offer: []const u8 = "",
    /// The ACK for the answer, sent again whenever the answer is.
    ack: []const u8 = "",
    /// Where the other side's audio is.
    remote: sock.Ip4 = undefined,

    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(u8) = .init(up),
    /// The thread has taken in everything it will.
    done: std.atomic.Value(bool) = .init(false),
    in_turn: std.atomic.Value(bool) = .init(false),
    started_ns: i128 = 0,

    mu: Io.Mutex = .init,
    // under `mu`:
    play: []const u8 = "",
    play_at: usize = 0,
    play_whole: bool = false,
    playing: bool = false,
    barged: bool = false,
    queue: [queue_len][]i16 = undefined,
    queued: usize = 0,

    fn destroy(c: *Call) void {
        const gpa = c.x.gpa;
        c.w.udp.close();
        c.rtp_sock.close();
        for (c.queue[0..c.queued]) |t| {
            @memset(t, 0);
            gpa.free(t);
        }
        c.arena.deinit();
        gpa.destroy(c);
    }

    fn tooLong(c: *const Call) bool {
        return sock.nowNs(c.x.io) - c.started_ns > c.x.s.max_ms * ms;
    }

    fn enqueue(c: *Call, turn: []i16) void {
        const io = c.x.io;
        c.mu.lockUncancelable(io);
        defer c.mu.unlock(io);
        if (c.queued == queue_len) {
            // nobody listened for eight turns: the oldest goes
            @memset(c.queue[0], 0);
            c.x.gpa.free(c.queue[0]);
            std.mem.copyForwards([]i16, c.queue[0 .. queue_len - 1], c.queue[1..]);
            c.queued -= 1;
        }
        c.queue[c.queued] = turn;
        c.queued += 1;
    }

    fn take(c: *Call) ?[]i16 {
        const io = c.x.io;
        c.mu.lockUncancelable(io);
        defer c.mu.unlock(io);
        if (c.queued == 0) return null;
        const t = c.queue[0];
        std.mem.copyForwards([]i16, c.queue[0 .. queue_len - 1], c.queue[1..]);
        c.queued -= 1;
        return t;
    }

    /// Has `audio` (µ-law) sent and waits until it was, or until the
    /// other person cut it short, or the call ended.
    fn say(c: *Call, audio: []const u8, whole: bool) ?carrier_mod.Cut {
        const io = c.x.io;
        c.mu.lockUncancelable(io);
        c.play = audio;
        c.play_at = 0;
        c.play_whole = whole;
        c.barged = false;
        c.playing = audio.len > 0;
        c.mu.unlock(io);
        while (true) {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            c.mu.lockUncancelable(io);
            const going = c.playing;
            c.mu.unlock(io);
            if (!going or c.state.load(.acquire) != up or c.done.load(.acquire)) break;
        }
        c.mu.lockUncancelable(io);
        defer c.mu.unlock(io);
        c.playing = false;
        c.play = "";
        if (!c.barged) return null;
        return .{ .said_ms = @intCast(c.play_at / 8), .of_ms = @intCast(audio.len / 8) };
    }

    fn feed(c: *Call, cutter: *turns.Cutter, frame: *const [turns.frame_len]i16) void {
        if (cutter.push(frame) catch null) |t| c.enqueue(t);
        c.in_turn.store(cutter.speaking(), .release);
        if (cutter.loudMs() < barge_ms) return;
        // they are talking: a line of the agent's stops
        const io = c.x.io;
        c.mu.lockUncancelable(io);
        defer c.mu.unlock(io);
        if (c.playing and !c.play_whole) {
            c.playing = false;
            c.barged = true;
        }
    }

    fn onSip(c: *Call, a: Allocator, m: *const sipmsg.Msg) void {
        const ours = std.mem.eql(u8, m.get("Call-ID") orelse "", c.d.call_id);
        if (!m.isRequest()) {
            // the answer to the INVITE again: the ACK did not arrive
            const cs = m.cseq() orelse return;
            if (ours and m.status >= 200 and m.status <= 299 and std.mem.eql(u8, cs.method, "INVITE") and c.ack.len > 0) c.w.send(c.ack);
            return;
        }
        if (eql(m.method, "ACK")) return;
        if (eql(m.method, "OPTIONS")) return c.w.reply(a, m, 200, "OK");
        if (!ours) return c.w.reply(a, m, 481, "Call/Transaction Does Not Exist");
        if (eql(m.method, "BYE")) {
            c.w.reply(a, m, 200, "OK");
            c.state.store(they_hung_up, .release);
            return;
        }
        if (eql(m.method, "INVITE")) {
            // the session again, or moved: the same answer, and the audio goes where it now says
            if (sdp.parse(m.body)) |ans| {
                c.remote = .{ .ip = ans.ip, .port = ans.port };
            } else |_| {}
            c.w.send(sipmsg.response(a, m, .{ .status = 200, .reason = "OK", .contact = c.contact, .content_type = "application/sdp", .body = c.offer }) catch return);
            return;
        }
        if (eql(m.method, "CANCEL")) return c.w.reply(a, m, 481, "Call/Transaction Does Not Exist");
        c.w.reply(a, m, 501, "Not Implemented");
    }

    /// The thread of a call that is up.
    fn media(c: *Call) void {
        const x = c.x;
        const io = x.io;
        var arena_state = std.heap.ArenaAllocator.init(x.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var cutter: turns.Cutter = .{ .gpa = x.gpa, .s = x.s.cut };
        defer cutter.deinit();
        // RFC 3550 5.1: sequence number, timestamp and source start at random
        var rnd: [10]u8 = undefined;
        io.random(&rnd);
        var seq = std.mem.readInt(u16, rnd[0..2], .big);
        var stamp = std.mem.readInt(u32, rnd[2..6], .big);
        const ssrc = std.mem.readInt(u32, rnd[6..10], .big);
        var their_ssrc: ?u32 = null;
        var their_seq: u16 = 0;
        var carry: [turns.frame_len]i16 = undefined;
        var carried: usize = 0;
        const quiet: [turns.frame_len]i16 = @splat(0);
        const frame_ns: i128 = turns.frame_ms * ms;
        var next_send = sock.nowNs(io);
        var last_heard = next_send;
        var last_keep = next_send;
        var packet: [rtp.header_len + rtp.frame_len]u8 = undefined;
        var buf: [2048]u8 = undefined;

        while (!c.stop.load(.acquire) and c.state.load(.acquire) == up) {
            var now = sock.nowNs(io);
            // out: one packet for every 20 ms that passed
            if (now - next_send > 10 * frame_ns) next_send = now;
            while (now >= next_send) : (next_send += frame_ns) {
                var frame: [rtp.frame_len]u8 = @splat(ulaw.silence);
                c.mu.lockUncancelable(io);
                if (c.playing) {
                    const n = @min(frame.len, c.play.len - c.play_at);
                    @memcpy(frame[0..n], c.play[c.play_at..][0..n]);
                    c.play_at += n;
                    if (c.play_at >= c.play.len) c.playing = false;
                }
                c.mu.unlock(io);
                const n = rtp.pack(&packet, .{ .payload_type = rtp.pcmu, .seq = seq, .timestamp = stamp, .ssrc = ssrc }, &frame);
                c.rtp_sock.sendTo(c.remote, packet[0..n]) catch {};
                seq +%= 1;
                stamp +%= rtp.frame_len;
                // nothing arrives: time still passes for a turn that was under way
                if (now - last_heard > 3 * frame_ns) c.feed(&cutter, &quiet);
            }
            // in
            now = sock.nowNs(io);
            const wait = @divFloor(next_send - now, ms);
            if (wait > 0) _ = c.rtp_sock.wait(@intCast(wait));
            var from: sock.Ip4 = undefined;
            while (c.rtp_sock.recvFrom(&buf, &from) catch null) |n| {
                if (!from.eqlIp(c.remote)) continue;
                const p = rtp.parse(buf[0..n]) orelse continue;
                // telephone-event and anything else that is not µ-law is dropped
                if (p.h.payload_type != rtp.pcmu) continue;
                if (their_ssrc == null or their_ssrc.? != p.h.ssrc) {
                    their_ssrc = p.h.ssrc;
                } else if (!rtp.after(p.h.seq, their_seq)) {
                    continue; // late, or twice
                } else {
                    // what was lost on the way is quiet
                    var lost: u16 = @min(p.h.seq -% their_seq -% 1, 10);
                    while (lost > 0) : (lost -= 1) c.feed(&cutter, &quiet);
                }
                their_seq = p.h.seq;
                last_heard = sock.nowNs(io);
                for (p.payload) |b| {
                    carry[carried] = ulaw.decode(b);
                    carried += 1;
                    if (carried == carry.len) {
                        c.feed(&cutter, &carry);
                        carried = 0;
                    }
                }
            }
            // the server's requests
            while (true) {
                _ = arena_state.reset(.retain_capacity);
                const m = c.w.recv(a, 0) orelse break;
                c.onSip(a, &m);
            }
            now = sock.nowNs(io);
            if (now - last_keep > keep_alive_ms * ms) {
                // an empty line: keeps the path for signalling open through a NAT
                c.w.udp.sendTo(c.w.server, "\r\n\r\n") catch {};
                last_keep = now;
            }
            if (now - c.started_ns > (@as(i128, x.s.max_ms) + grace_ms) * ms) {
                // nothing ended a call that is past its longest time: it is ended here
                _ = arena_state.reset(.retain_capacity);
                bye(x, a, &c.w, &c.d);
                c.state.store(ended_at_limit, .release);
            }
        }
        // a turn that was under way when the call ended is still heard
        if (cutter.flush() catch null) |t| c.enqueue(t);
        c.in_turn.store(false, .release);
        @memset(&carry, 0);
        c.done.store(true, .release);
    }
};

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The credentials for `method` to `uri`, from the challenge in a 401 or
/// 407; null when it holds no challenge this side can answer.
fn credentials(x: *Sip, a: Allocator, m: *const sipmsg.Msg, method: []const u8, uri: []const u8) !?sipmsg.Header {
    const proxy = m.status == 407;
    for (m.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, if (proxy) "Proxy-Authenticate" else "WWW-Authenticate")) continue;
        const ch = digest.parseChallenge(h.value) orelse continue;
        // nothing of the challenge may break out of its quotes
        if (std.mem.indexOfScalar(u8, ch.realm, '"') != null or std.mem.indexOfScalar(u8, ch.nonce, '"') != null) continue;
        return .{ .name = if (proxy) "Proxy-Authorization" else "Authorization", .value = try digest.authorization(a, ch, .{
            .user = x.s.user,
            .password = x.s.password,
            .method = method,
            .uri = uri,
            .cnonce = try x.token(a, 8),
        }) };
    }
    return null;
}

/// Ends the dialog: BYE, sent again after 0.5, 1 and 2 s without an
/// answer, and once more with credentials when the server asks for them.
fn bye(x: *Sip, a: Allocator, w: *const Wire, d: *Dialog) void {
    var auth: ?sipmsg.Header = null;
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        d.cseq += 1;
        const hop = routing(a, d.target, d.routes) catch return;
        const req = sipmsg.request(a, .{ .method = "BYE", .uri = hop.uri, .via = w.via, .branch = x.token(a, 8) catch return, .from = d.from, .to = d.to, .call_id = d.call_id, .cseq = d.cseq, .routes = hop.routes, .auth = auth, .agent = x.s.agent }) catch return;
        const got: sipmsg.Msg = sent: for ([_]u32{ t1_ms, 2 * t1_ms, 4 * t1_ms, t1_ms }) |wait| {
            w.send(req);
            const until = sock.nowNs(x.io) + wait * ms;
            while (true) {
                const left = @divFloor(until - sock.nowNs(x.io), ms);
                if (left <= 0) break;
                const m = w.recv(a, @intCast(left)) orelse break;
                if (m.isRequest()) {
                    // their BYE crossing ours, or anything else: the call is over either way
                    if (!eql(m.method, "ACK")) w.reply(a, &m, if (eql(m.method, "BYE") or eql(m.method, "OPTIONS")) 200 else 481, if (eql(m.method, "BYE") or eql(m.method, "OPTIONS")) "OK" else "Call/Transaction Does Not Exist");
                    continue;
                }
                const cs = m.cseq() orelse continue;
                if (cs.n == d.cseq and eql(cs.method, "BYE") and eql(m.get("Call-ID") orelse "", d.call_id) and m.status >= 200) break :sent m;
            }
        } else return;
        if ((got.status != 401 and got.status != 407) or round > 0) return;
        auth = (credentials(x, a, &got, "BYE", hop.uri) catch return) orelse return;
    }
}

pub const Sip = struct {
    gpa: Allocator,
    io: Io,
    s: Settings,
    speech: *speech_mod.Speech,
    /// The state folder: for `dialog_name` and the trace. null: neither.
    dir: ?Io.Dir,
    call: ?*Call = null,
    last_cut: ?carrier_mod.Cut = null,
    /// What the file says about the speech services, for `about`.
    speech_note: []const u8 = "",

    pub fn init(gpa: Allocator, io: Io, s: Settings, speech: *speech_mod.Speech, dir: ?Io.Dir) Sip {
        return .{ .gpa = gpa, .io = io, .s = s, .speech = speech, .dir = dir };
    }

    /// A call that is still up is ended, without a word: the server above
    /// has said what there was to say.
    pub fn deinit(x: *Sip) void {
        var arena_state = std.heap.ArenaAllocator.init(x.gpa);
        defer arena_state.deinit();
        x.hangUp(arena_state.allocator());
    }

    pub fn carrier(x: *Sip) carrier_mod.Carrier {
        return .{ .ctx = x, .startFn = startFn, .sayFn = sayFn, .hearFn = hearFn, .endFn = endFn, .aboutFn = aboutFn, .sayWholeFn = sayWholeFn, .cutFn = cutFn, .sweepFn = sweepFn, .spoken = true };
    }

    /// `n` random bytes as hex.
    fn token(x: *Sip, a: Allocator, comptime n: usize) ![]u8 {
        var raw: [n]u8 = undefined;
        x.io.random(&raw);
        return a.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
    }

    fn wire(x: *Sip, a: Allocator) !Wire {
        const server = sock.resolve4(x.io, x.s.server, x.s.port) catch return error.ConnectFailed;
        const udp = sock.Udp.open() catch return error.ConnectFailed;
        errdefer udp.close();
        const ip = sock.localIpTo(server) catch return error.ConnectFailed;
        const port = udp.port() catch return error.ConnectFailed;
        return .{ .io = x.io, .udp = udp, .server = server, .via = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}:{d}", .{ ip[0], ip[1], ip[2], ip[3], port }), .trace_dir = x.dir, .trace_name = x.s.trace };
    }

    fn live(x: *Sip, id: []const u8) ?*Call {
        const c = x.call orelse return null;
        return if (eql(c.id, id)) c else null;
    }

    /// `text` as µ-law for the line.
    fn voice(x: *Sip, a: Allocator, text: []const u8) ![]u8 {
        const pcm = try x.speech.speak(a, text);
        // a sentence that came back as no sound at all was not said
        if (pcm.len == 0) return error.SpeechNotAudio;
        const out = try a.alloc(u8, pcm.len);
        ulaw.encodeAll(out, pcm);
        return out;
    }

    fn startFn(ctx: *anyopaque, a: Allocator, number: []const u8, opening: []const u8) anyerror![]const u8 {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.call != null) return error.CarrierRefused;
        if (x.s.password.len == 0) return error.SipNoSecret;
        // The opening's sound first: a call is not answered into silence
        // while a speech service thinks, and one that is down costs no call.
        const audio = try x.voice(a, opening);

        const c = try x.gpa.create(Call);
        c.* = .{ .x = x, .arena = std.heap.ArenaAllocator.init(x.gpa), .w = undefined, .rtp_sock = undefined };
        const ca = c.arena.allocator();
        c.w = x.wire(ca) catch |e| {
            c.arena.deinit();
            x.gpa.destroy(c);
            return e;
        };
        c.rtp_sock = sock.Udp.open() catch {
            c.w.udp.close();
            c.arena.deinit();
            x.gpa.destroy(c);
            return error.ConnectFailed;
        };
        errdefer c.destroy();
        c.id = try std.fmt.allocPrint(ca, "s{s}", .{try x.token(ca, 6)});
        try x.invite(a, c, number);

        c.started_ns = sock.nowNs(x.io);
        x.saveDialog(a, c);
        c.thread = std.Thread.spawn(.{}, Call.media, .{c}) catch {
            bye(x, a, &c.w, &c.d);
            x.forget();
            return error.NoAudio;
        };
        x.call = c;
        _ = c.say(audio, true);
        return a.dupe(u8, c.id);
    }

    /// Places the call and waits until it is answered and acknowledged.
    /// The INVITE client transaction of RFC 3261 section 17.1.1, over UDP.
    fn invite(x: *Sip, a: Allocator, c: *Call, number: []const u8) !void {
        const ca = c.arena.allocator();
        const w = &c.w;
        const host = x.s.server;
        const uri = try std.fmt.allocPrint(ca, "sip:{s}@{s}", .{ number, host });
        const local = w.via[0 .. std.mem.indexOfScalar(u8, w.via, ':') orelse w.via.len];
        const from = try std.fmt.allocPrint(ca, "<sip:{s}@{s}>;tag={s}", .{ x.s.caller_id, host, try x.token(ca, 6) });
        const to = try std.fmt.allocPrint(ca, "<{s}>", .{uri});
        const call_id = try std.fmt.allocPrint(ca, "{s}@{s}", .{ try x.token(ca, 12), local });
        c.contact = try std.fmt.allocPrint(ca, "<sip:{s}@{s}>", .{ x.s.user, w.via });
        var session: [6]u8 = undefined;
        x.io.random(&session);
        c.offer = try sdp.offer(ca, sdp.ip4(local) orelse return error.ConnectFailed, c.rtp_sock.port() catch return error.ConnectFailed, std.mem.readInt(u48, &session, .big));
        c.d = .{ .call_id = call_id, .from = from, .to = to, .target = uri, .cseq = 0 };

        var auth: ?sipmsg.Header = null;
        var rang = false;
        var last_ack: []const u8 = "";
        attempt: while (true) {
            c.d.cseq += 1;
            const cseq = c.d.cseq;
            const branch = try x.token(ca, 8);
            const req = try sipmsg.request(ca, .{ .method = "INVITE", .uri = uri, .via = w.via, .branch = branch, .from = from, .to = to, .call_id = call_id, .cseq = cseq, .contact = c.contact, .auth = auth, .allow = true, .agent = x.s.agent, .content_type = "application/sdp", .body = c.offer });
            const began = sock.nowNs(x.io);
            var interval: i128 = t1_ms * ms;
            var resend_at = began + interval;
            var provisional = false;
            var ring_until: i128 = 0;
            var cancelled = false;
            var cancel_until: i128 = 0;
            var last_keep = began;
            w.send(req);
            while (true) {
                const now = sock.nowNs(x.io);
                var next: i128 = now + 100 * ms;
                if (provisional and now - last_keep > keep_alive_ms * ms) {
                    // it may ring for longer than a NAT remembers where the answer has to go
                    w.udp.sendTo(w.server, "\r\n\r\n") catch {};
                    last_keep = now;
                }
                if (!provisional) {
                    // Timer B: nobody there. Timer A: say it again, at twice the interval.
                    if (now - began >= 64 * t1_ms * ms) return error.ConnectFailed;
                    if (now >= resend_at) {
                        w.send(req);
                        interval *= 2;
                        resend_at = now + interval;
                    }
                    next = @min(next, resend_at);
                } else if (!cancelled) {
                    if (now >= ring_until) {
                        // rung long enough. Section 9.1: the INVITE's own branch, address and number.
                        w.send(try sipmsg.request(a, .{ .method = "CANCEL", .uri = uri, .via = w.via, .branch = branch, .from = from, .to = to, .call_id = call_id, .cseq = cseq, .agent = x.s.agent }));
                        cancelled = true;
                        cancel_until = now + cancel_wait_ms * ms;
                    }
                } else if (now >= cancel_until) return error.NoAnswer;

                const m = w.recv(a, @intCast(@max(1, @divFloor(next - now, ms)))) orelse continue;
                if (m.isRequest()) {
                    if (!eql(m.method, "ACK")) w.reply(a, &m, if (eql(m.method, "OPTIONS")) 200 else 481, if (eql(m.method, "OPTIONS")) "OK" else "Call/Transaction Does Not Exist");
                    continue;
                }
                const cs = m.cseq() orelse continue;
                if (!eql(m.get("Call-ID") orelse "", call_id) or !eql(cs.method, "INVITE")) continue;
                if (cs.n != cseq) {
                    // the answer to the INVITE before this one again: its ACK did not arrive
                    if (cs.n + 1 == cseq and m.status >= 300 and last_ack.len > 0) w.send(last_ack);
                    continue;
                }
                if (m.status < 200) {
                    if (!provisional) ring_until = sock.nowNs(x.io) + x.s.ring_ms * ms;
                    provisional = true;
                    if (m.status == 180 or m.status == 183) rang = true;
                    continue;
                }
                const their_to = m.get("To") orelse to;
                if (m.status >= 300) {
                    // Section 17.1.1.3: the INVITE's branch and number, the To of the answer.
                    last_ack = try sipmsg.request(ca, .{ .method = "ACK", .uri = uri, .via = w.via, .branch = branch, .from = from, .to = if (oneLine(their_to)) their_to else to, .call_id = call_id, .cseq = cseq, .agent = x.s.agent });
                    w.send(last_ack);
                    const what = sipmsg.outcome(m.status);
                    if (cancelled) return error.NoAnswer;
                    switch (what) {
                        .challenge => {
                            if (auth != null) return error.SipAuthFailed;
                            const got = (try credentials(x, ca, &m, "INVITE", uri)) orelse return error.SipAuthUnsupported;
                            auth = .{ .name = got.name, .value = got.value };
                            continue :attempt;
                        },
                        .busy => return error.Busy,
                        .declined => return error.Declined,
                        // what fails after their phone rang counts as a call that was not taken
                        else => if (rang) return error.NoAnswer,
                    }
                    return switch (what) {
                        .forbidden => error.SipForbidden,
                        .no_such_number => error.SipNoSuchNumber,
                        .no_answer => error.SipUnavailable,
                        .no_common_audio => error.SipNoCommonAudio,
                        else => error.SipRefused,
                    };
                }
                // Answered. The dialog (12.1.2): their tag, their Contact, the routes in reverse.
                if (oneLine(their_to)) c.d.to = try ca.dupe(u8, their_to);
                if (m.get("Contact")) |contact| {
                    const target = sipmsg.uriOf(contact);
                    if (sipmsg.clean(target)) c.d.target = try ca.dupe(u8, target);
                }
                var routes: std.ArrayList([]const u8) = .empty;
                const recorded = try m.list(a, "Record-Route");
                var i = recorded.len;
                while (i > 0) {
                    i -= 1;
                    const r = sipmsg.uriOf(recorded[i]);
                    if (sipmsg.clean(r)) try routes.append(ca, try ca.dupe(u8, r));
                }
                c.d.routes = routes.items;
                // Section 13.2.2.4: a branch of its own, the INVITE's number and credentials.
                const hop = try routing(ca, c.d.target, c.d.routes);
                c.ack = try sipmsg.request(ca, .{ .method = "ACK", .uri = hop.uri, .via = w.via, .branch = try x.token(ca, 8), .from = from, .to = c.d.to, .call_id = call_id, .cseq = cseq, .routes = hop.routes, .auth = auth, .agent = x.s.agent });
                w.send(c.ack);
                if (cancelled) {
                    // answered as it was given up: ended at once
                    bye(x, a, w, &c.d);
                    return error.NoAnswer;
                }
                const ans = sdp.parse(m.body) catch {
                    bye(x, a, w, &c.d);
                    return error.NoAudio;
                };
                c.remote = .{ .ip = ans.ip, .port = ans.port };
                return;
            }
        }
    }

    fn sayFn(ctx: *anyopaque, a: Allocator, id: []const u8, text: []const u8) anyerror!void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        return x.say(a, id, text, false);
    }

    fn sayWholeFn(ctx: *anyopaque, a: Allocator, id: []const u8, text: []const u8) anyerror!void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        return x.say(a, id, text, true);
    }

    fn say(x: *Sip, a: Allocator, id: []const u8, text: []const u8, whole: bool) !void {
        x.last_cut = null;
        const c = x.live(id) orelse return error.HungUp;
        if (c.state.load(.acquire) != up) return x.over(c);
        // past its longest time only the tool's own last words are said
        if (!whole and c.tooLong()) return error.CallTooLong;
        const audio = try x.voice(a, text);
        if (c.state.load(.acquire) != up) return x.over(c);
        x.last_cut = c.say(audio, whole);
        if (c.state.load(.acquire) == they_hung_up) return error.HungUp;
    }

    fn over(_: *Sip, c: *Call) anyerror {
        return if (c.state.load(.acquire) == ended_at_limit) error.CallTooLong else error.HungUp;
    }

    fn cutFn(ctx: *anyopaque) ?carrier_mod.Cut {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        return x.last_cut;
    }

    fn hearFn(ctx: *anyopaque, a: Allocator, id: []const u8, wait_ms: u32) anyerror!carrier_mod.Heard {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        const c = x.live(id) orelse return .hung_up;
        const until = sock.nowNs(x.io) + wait_ms * ms;
        // someone in the middle of a sentence is waited for, to the longest a turn can be
        const at_most = until + (@as(i128, x.s.cut.longest_ms) + x.s.cut.pause_ms + 1000) * ms;
        while (true) {
            const done = c.done.load(.acquire);
            if (c.take()) |turn| {
                defer {
                    @memset(turn, 0);
                    x.gpa.free(turn);
                }
                const text = try x.speech.hear(a, turn);
                if (text.len > 0) return .{ .said = text };
                continue;
            }
            if (done) {
                if (c.state.load(.acquire) == ended_at_limit) return error.CallTooLong;
                return .hung_up;
            }
            if (c.tooLong()) return error.CallTooLong;
            const now = sock.nowNs(x.io);
            if (now >= until and !(c.in_turn.load(.acquire) and now < at_most)) return .nothing;
            x.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn endFn(ctx: *anyopaque, a: Allocator, id: []const u8) anyerror!void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.live(id) != null) return x.hangUp(a);
        x.endLeftOpen(a, id);
    }

    fn sweepFn(ctx: *anyopaque, a: Allocator) void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.call == null) x.endLeftOpen(a, null);
    }

    fn hangUp(x: *Sip, a: Allocator) void {
        const c = x.call orelse return;
        // the other side plays sound a little after it arrives: the end of
        // the last sentence is given time to be heard before the line goes
        if (c.state.load(.acquire) == up) x.io.sleep(.fromMilliseconds(linger_ms), .awake) catch {};
        c.stop.store(true, .release);
        if (c.thread) |t| t.join();
        if (c.state.load(.acquire) == up) bye(x, a, &c.w, &c.d);
        x.forget();
        c.destroy();
        x.call = null;
    }

    fn saveDialog(x: *Sip, a: Allocator, c: *const Call) void {
        const dir = x.dir orelse return;
        dir.writeFile(x.io, .{ .sub_path = dialog_name, .data = dialogJson(a, c.id, c.d) catch return }) catch {};
    }

    fn forget(x: *Sip) void {
        if (x.dir) |dir| dir.deleteFile(x.io, dialog_name) catch {};
    }

    /// A call that a callmcp which is gone left open: BYE, from what it
    /// wrote down. Its audio path is gone, so nothing can be said in it.
    fn endLeftOpen(x: *Sip, a: Allocator, id: ?[]const u8) void {
        const dir = x.dir orelse return;
        const text = dir.readFileAlloc(x.io, dialog_name, a, .limited(1 << 16)) catch return;
        var d = (parseDialog(a, text, id) catch return) orelse return;
        defer x.forget();
        if (x.s.password.len == 0) return;
        const w = x.wire(a) catch return;
        defer w.udp.close();
        bye(x, a, &w, &d);
    }

    /// What `callmcp check` shows. Asks the server whether it is there
    /// (OPTIONS); places no call and does not contact the speech services.
    fn aboutFn(ctx: *anyopaque, a: Allocator) anyerror![]const u8 {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.s.password.len == 0) return error.SipNoSecret;
        const w = try x.wire(a);
        defer w.udp.close();
        const uri = try std.fmt.allocPrint(a, "sip:{s}", .{x.s.server});
        const call_id = try std.fmt.allocPrint(a, "{s}@check", .{try x.token(a, 12)});
        const req = try sipmsg.request(a, .{ .method = "OPTIONS", .uri = uri, .via = w.via, .branch = try x.token(a, 8), .from = try std.fmt.allocPrint(a, "<sip:{s}@{s}>;tag={s}", .{ x.s.user, x.s.server, try x.token(a, 6) }), .to = try std.fmt.allocPrint(a, "<{s}>", .{uri}), .call_id = call_id, .cseq = 1, .agent = x.s.agent });
        var status: ?u16 = null;
        tries: for ([_]u32{ t1_ms, 2 * t1_ms, 4 * t1_ms }) |wait| {
            w.send(req);
            const until = sock.nowNs(x.io) + wait * ms;
            while (true) {
                const left = @divFloor(until - sock.nowNs(x.io), ms);
                if (left <= 0) break;
                const m = w.recv(a, @intCast(left)) orelse break;
                if (m.isRequest() or !eql(m.get("Call-ID") orelse "", call_id)) continue;
                status = m.status;
                break :tries;
            }
        }
        const reach = if (status) |code| try std.fmt.allocPrint(a, "It answered a question (OPTIONS) with {d}", .{code}) else "It did not answer a question (OPTIONS) in 3.5 s; some providers never do";
        return std.fmt.allocPrint(a, "a SIP trunk: {s}, port {d}, over UDP, not encrypted; signing in as {s}, shown as {s}. {s}. {s}", .{ x.s.server, x.s.port, x.s.user, x.s.caller_id, reach, x.speech_note });
    }
};

const testing = std.testing;

test "requests_in_a_dialog_go_to_the_target_through_the_routes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const target = "sip:callee@198.51.100.7:5070";
    // no routes: the target, and no Route header
    const none = try routing(a, target, &.{});
    try testing.expectEqualStrings(target, none.uri);
    try testing.expectEqual(@as(usize, 0), none.routes.len);
    // loose routing: the target, and the routes as they are
    const lr = try routing(a, target, &.{ "sip:p2.example.net;lr", "sip:p1.example.net;lr" });
    try testing.expectEqualStrings(target, lr.uri);
    try testing.expectEqual(@as(usize, 2), lr.routes.len);
    try testing.expectEqualStrings("sip:p2.example.net;lr", lr.routes[0]);
    // a first route that does not route loosely is the address, and the target goes last
    const strict = try routing(a, target, &.{ "sip:p2.example.net;transport=udp", "sip:p1.example.net;lr" });
    try testing.expectEqualStrings("sip:p2.example.net", strict.uri);
    try testing.expectEqual(@as(usize, 2), strict.routes.len);
    try testing.expectEqualStrings("sip:p1.example.net;lr", strict.routes[0]);
    try testing.expectEqualStrings(target, strict.routes[1]);
    try testing.expect(loose("sip:p;LR"));
    try testing.expect(loose("sip:p;x=1;lr=on"));
    try testing.expect(!loose("sip:lr.example.net"));
    try testing.expect(!loose("sip:p;lrx"));
}

test "the_open_dialog_is_written_down_and_read_back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d: Dialog = .{ .call_id = "abc@192.0.2.10", .from = "<sip:+38610000199@sip.example.net>;tag=f1", .to = "\"Bistro\" <sip:+38610000101@sip.example.net>;tag=t9", .target = "sip:callee@198.51.100.7:5070", .routes = &.{"sip:p1.example.net;lr"}, .cseq = 2 };
    const text = try dialogJson(a, "s0123456789ab", d);
    try testing.expectEqualStrings("{\"id\":\"s0123456789ab\",\"call_id\":\"abc@192.0.2.10\",\"from\":\"<sip:+38610000199@sip.example.net>;tag=f1\",\"to\":\"\\\"Bistro\\\" <sip:+38610000101@sip.example.net>;tag=t9\",\"target\":\"sip:callee@198.51.100.7:5070\",\"cseq\":2,\"routes\":[\"sip:p1.example.net;lr\"]}\n", text);
    // nothing of the password, and no audio
    try testing.expect(std.mem.indexOf(u8, text, "password") == null and std.mem.indexOf(u8, text, "secret") == null);
    const back = (try parseDialog(a, text, "s0123456789ab")).?;
    try testing.expectEqualStrings(d.call_id, back.call_id);
    try testing.expectEqualStrings(d.to, back.to);
    try testing.expectEqualStrings(d.target, back.target);
    try testing.expectEqual(@as(u32, 2), back.cseq);
    try testing.expectEqualStrings("sip:p1.example.net;lr", back.routes[0]);
    // whatever call it is, for a sweep
    try testing.expectEqual(@as(u32, 2), (try parseDialog(a, text, null)).?.cseq);
    // another call's file, a broken one, and one that would break a message
    try testing.expect((try parseDialog(a, text, "s999")) == null);
    try testing.expect((try parseDialog(a, "{\"id\":\"s1\"}", "s1")) == null);
    try testing.expect((try parseDialog(a, "not json", "s1")) == null);
    try testing.expect((try parseDialog(a, "{\"id\":\"s1\",\"call_id\":\"c\",\"from\":\"f\",\"to\":\"t\",\"target\":\"sip:x@h\\r\\nVia: evil\",\"cseq\":1,\"routes\":[]}", "s1")) == null);
    try testing.expect((try parseDialog(a, "{\"id\":\"s1\",\"call_id\":\"c\",\"from\":\"f\\nX: y\",\"to\":\"t\",\"target\":\"sip:x@h\",\"cseq\":1,\"routes\":[]}", "s1")) == null);
    try testing.expect((try parseDialog(a, "{\"id\":\"s1\",\"call_id\":\"c\",\"from\":\"f\",\"to\":\"t\",\"target\":\"sip:x@h\",\"cseq\":-1,\"routes\":[]}", "s1")) == null);
    try testing.expect((try parseDialog(a, "{\"id\":\"s1\",\"call_id\":\"c\",\"from\":\"f\",\"to\":\"t\",\"target\":\"sip:x@h\",\"cseq\":1,\"routes\":[\"a b\"]}", "s1")) == null);
}
