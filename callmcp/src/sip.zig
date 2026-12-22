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
//! It can also take calls: `Door` signs in at the server (REGISTER, RFC
//! 3261 section 10) on one socket that stays open, and answers an INVITE
//! that arrives there as section 13.3.1 says. The call then runs as one
//! that was placed, on that socket.
//!
//! Not here: TCP, TLS, SRTP, IPv6, STUN or ICE, RTCP, DTMF, a jitter
//! buffer. See the specs (docs/superpowers/specs,
//! 2026-12-03-callmcp-sip-speech-design.md and
//! 2026-12-03-callmcp-incoming-design.md) for what each costs.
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
/// T2: the longest gap between repeats of a request that is not an INVITE,
/// and of an answer.
const t2_ms = 4000;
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

/// What the trace has in place of a value a password could be worked out
/// from.
const not_kept = "[not kept in the trace]";

/// Whether a header's value is, or holds, a hash made with the password:
/// the answer to a digest challenge, or the server's answer to that.
fn answersChallenge(name: []const u8) bool {
    for ([_][]const u8{ "Authorization", "Proxy-Authorization", "Authentication-Info", "Proxy-Authentication-Info" }) |x| {
        if (std.ascii.eqlIgnoreCase(name, x)) return true;
    }
    return false;
}

/// A SIP message as the trace keeps it. The value of a header that
/// answers a digest challenge is left out: user, realm, nonce and the
/// hash together are enough to try passwords against. So is the password
/// of an address written sip:user:password@host. The body, a session
/// description, is kept as it is.
fn forTrace(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    var rest = bytes;
    var hidden = false;
    while (rest.len > 0) {
        const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        const line = rest[0..end];
        const text = std.mem.trimEnd(u8, line, "\r\n");
        if (text.len == 0) return w.writeAll(rest);
        rest = rest[end..];
        // a value may go on over lines that start with a space
        if (text[0] == ' ' or text[0] == '\t') {
            if (!hidden) try withoutPasswords(w, line);
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, text, ':');
        hidden = if (colon) |c| answersChallenge(std.mem.trim(u8, text[0..c], " \t")) else false;
        if (!hidden) {
            try withoutPasswords(w, line);
            continue;
        }
        try w.writeAll(text[0 .. colon.? + 1]);
        try w.writeAll(" " ++ not_kept);
        try w.writeAll(line[text.len..]);
    }
}

/// Writes a line, with the password of any address in it left out.
fn withoutPasswords(w: *Io.Writer, line: []const u8) Io.Writer.Error!void {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, from, '@')) |at| {
        // back to where the address starts: none of these is inside one
        var start = at;
        while (start > from and std.mem.indexOfScalar(u8, " \t<>\"", line[start - 1]) == null) start -= 1;
        const before = line[start..at];
        var user: ?usize = null;
        for (0..before.len) |i| {
            if (std.ascii.startsWithIgnoreCase(before[i..], "sip:")) user = i + 4 else if (std.ascii.startsWithIgnoreCase(before[i..], "sips:")) user = i + 5 else continue;
            break;
        }
        const keep = if (user) |u| (if (std.mem.indexOfScalar(u8, before[u..], ':')) |c| start + u + c + 1 else at) else at;
        try w.writeAll(line[from..keep]);
        if (keep < at) try w.writeAll(not_kept);
        try w.writeAll("@");
        from = at + 1;
    }
    try w.writeAll(line[from..]);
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
    /// Two sockets may write the trace at once.
    trace_lock: ?*Io.Mutex = null,
    /// The door's socket: answers go back to where the request came from
    /// (behind a NAT that is the one open path), and what others than
    /// the server send is named in the trace.
    door: bool = false,
    /// Where the last message came from.
    last_from: sock.Ip4 = .{ .ip = .{ 0, 0, 0, 0 }, .port = 0 },

    fn send(w: *const Wire, bytes: []const u8) void {
        w.sendTo(w.server, bytes);
    }

    fn sendTo(w: *const Wire, to: sock.Ip4, bytes: []const u8) void {
        w.udp.sendTo(to, bytes) catch {};
        w.trace("sent", bytes);
    }

    /// The next SIP message from the server, within `wait_ms`. What comes
    /// from anyone else is dropped. The message points into memory of `a`.
    fn recv(w: *Wire, a: Allocator, wait_ms: u32) ?sipmsg.Msg {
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
            if (!from.eqlIp(w.server)) {
                if (w.door) {
                    var note: [64]u8 = undefined;
                    w.trace("dropped, not from the server:", std.fmt.bufPrint(&note, "{d} bytes from {d}.{d}.{d}.{d}:{d}\n", .{ n, from.ip[0], from.ip[1], from.ip[2], from.ip[3], from.port }) catch "");
                }
                continue;
            }
            // an empty line or two: the other side keeping the path open
            if (std.mem.trim(u8, buf[0..n], "\r\n").len == 0) continue;
            w.last_from = from;
            w.trace("received", buf[0..n]);
            return sipmsg.parse(a, buf[0..n]) catch continue;
        }
    }

    fn reply(w: *const Wire, a: Allocator, req: *const sipmsg.Msg, status: u16, reason: []const u8) void {
        w.answer(sipmsg.response(a, req, .{ .status = status, .reason = reason, .to_tag = "callmcp" }) catch return);
    }

    /// Sends an answer to the request that was read last.
    fn answer(w: *const Wire, bytes: []const u8) void {
        w.sendTo(if (w.door) w.last_from else w.server, bytes);
    }

    fn trace(w: *const Wire, way: []const u8, bytes: []const u8) void {
        const dir = w.trace_dir orelse return;
        if (w.trace_name.len == 0) return;
        if (w.trace_lock) |l| l.lockUncancelable(w.io);
        defer if (w.trace_lock) |l| l.unlock(w.io);
        const f = dir.createFile(w.io, w.trace_name, .{ .truncate = false }) catch return;
        defer f.close(w.io);
        var at = f.length(w.io) catch return;
        var tbuf: [20]u8 = undefined;
        var head: [64]u8 = undefined;
        const now_ms: i64 = @intCast(@divFloor(Io.Clock.real.now(w.io).nanoseconds, std.time.ns_per_ms));
        const h = std.fmt.bufPrint(&head, "--- {s} {s} .{d:0>3}\n", .{ way, when.isoTime(&tbuf, @divFloor(now_ms, 1000)), @as(u32, @intCast(@mod(now_ms, 1000))) }) catch return;
        // never the bytes as they came: a message that does not fit is not kept
        var kept: [max_datagram + 1024]u8 = undefined;
        var kw: Io.Writer = .fixed(&kept);
        const text: []const u8 = if (forTrace(&kw, bytes)) |_| kw.buffered() else |_| "(a message too long for the trace: not kept)\n";
        for ([_][]const u8{ h, text, "\n" }) |part| {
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
    /// The longest this call may last.
    max_ms: u32 = 0,
    /// A call that came in: it runs on the door's socket, which is not
    /// this call's to close, and its thread keeps the door too.
    incoming: bool = false,
    /// This side's tag in a call that came in.
    local_tag: []const u8 = "",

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
        if (!c.incoming) c.w.udp.close();
        c.rtp_sock.close();
        for (c.queue[0..c.queued]) |t| {
            @memset(t, 0);
            gpa.free(t);
        }
        c.arena.deinit();
        gpa.destroy(c);
    }

    fn tooLong(c: *const Call) bool {
        return sock.nowNs(c.x.io) - c.started_ns > c.max_ms * ms;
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
        // on the door's socket, what is not this call's is the door's:
        // answers to REGISTER, and callers who get busy
        if (c.incoming and !ours) if (c.x.door) |*d| {
            _ = d.service(a, &c.w, m, true);
            return;
        };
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
            c.w.answer(sipmsg.response(a, m, .{ .status = 200, .reason = "OK", .to_tag = if (c.incoming) c.local_tag else null, .contact = c.contact, .content_type = "application/sdp", .body = c.offer }) catch return);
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
        var late: turns.Wait = .{};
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
                if (now - last_heard > 3 * frame_ns) for (0..late.tick(&cutter)) |_| c.feed(&cutter, &quiet);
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
                var lost: u16 = 0;
                if (their_ssrc == null or their_ssrc.? != p.h.ssrc) {
                    their_ssrc = p.h.ssrc;
                    late = .{};
                } else if (!rtp.after(p.h.seq, their_seq)) {
                    continue; // out of order, or twice
                } else lost = p.h.seq -% their_seq -% 1;
                their_seq = p.h.seq;
                // what was lost on the way, or not sent, is quiet
                for (0..late.packet(&cutter, p.h.timestamp, p.payload.len, lost)) |_| c.feed(&cutter, &quiet);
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
            // the door stays signed in while its socket carries this call
            if (c.incoming) if (x.door) |*d| d.tick(false);
            now = sock.nowNs(io);
            if (now - last_keep > keep_alive_ms * ms) {
                // an empty line: keeps the path for signalling open through a NAT
                c.w.udp.sendTo(c.w.server, "\r\n\r\n") catch {};
                last_keep = now;
            }
            if (now - c.started_ns > (@as(i128, c.max_ms) + grace_ms) * ms) {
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

// ---- calls coming in ----

const Reg = enum { idle, trying, registered };

/// What the door did with a message.
const Did = enum {
    nothing,
    /// A new INVITE: a call is ringing.
    ring,
    /// The caller gave the ringing call up (CANCEL).
    cancelled,
};

/// The INVITE that is ringing, or was just answered or refused.
const Pending = struct {
    /// The INVITE as it came.
    raw: []const u8,
    /// Where it came from: every answer goes there.
    src: sock.Ip4,
    branch: []const u8,
    call_id: []const u8,
    /// This side's tag, the same in every answer (section 8.2.6.2).
    tag: []const u8,
    arrived_ns: i128,
    /// The last answer sent, for a repeated INVITE.
    last: []const u8 = "",
    /// A 2xx went out: a CANCEL has no effect any more (section 9.2).
    answered: bool = false,
    /// A refusal went out: sent again until it is acknowledged, for 32 s
    /// at most (section 17.2.1, timers G and H).
    refused: bool = false,
    refused_ns: i128 = 0,
    resend_ns: i128 = 0,
    interval_ns: i128 = 0,
};

const Queued = struct {
    kind: enum { busy, registered, lost },
    seconds: u32 = 0,
    private: bool = false,
    user: [48]u8 = undefined,
    user_len: usize = 0,
    host: [64]u8 = undefined,
    host_len: usize = 0,
    why: [120]u8 = undefined,
    why_len: usize = 0,
};

/// Where calls come in: one UDP socket that stays open, signed in at the
/// server. Used by one thread at a time: the one that calls `ring`, or,
/// while a call that came in is up, that call's own.
const Door = struct {
    x: *Sip,
    /// The door's own strings.
    arena: std.heap.ArenaAllocator,
    w: Wire,
    /// sip:USER@ADDRESS:PORT, and the same between < and >.
    contact_uri: []const u8,
    contact: []const u8,
    /// <sip:USER@SERVER>: the account.
    aor: []const u8,
    from: []const u8,
    /// One Call-ID for every REGISTER of this process (section 10.2).
    call_id: []const u8,
    reg_uri: []const u8,
    cseq: u32 = 0,
    /// The time asked for; raised when the server names a minimum.
    asked_s: u32,
    reg: Reg = .idle,
    /// idle: when to try; registered: when to refresh.
    next_ns: i128,
    signed_in: bool = false,
    told: enum { nothing, in, out } = .nothing,
    /// The REGISTER on its way.
    req_arena: std.heap.ArenaAllocator,
    req: []const u8 = "",
    with_auth: bool = false,
    raised: bool = false,
    began_ns: i128 = 0,
    resend_ns: i128 = 0,
    interval_ns: i128 = 0,
    backoff_ms: u32 = retry_first_ms,
    last_keep_ns: i128 = 0,
    pending_arena: std.heap.ArenaAllocator,
    pending: ?Pending = null,
    /// The Call-IDs of the last callers turned away busy: a repeated
    /// INVITE is one caller, not two.
    turned: [4][64]u8 = undefined,
    turned_len: [4]usize = @splat(0),
    turned_next: usize = 0,
    queue_lock: Io.Mutex = .init,
    queue: [8]Queued = undefined,
    queued: usize = 0,

    const retry_first_ms = 30_000;
    const retry_most_ms = 300_000;

    fn deinit(d: *Door) void {
        d.w.udp.close();
        d.pending_arena.deinit();
        d.req_arena.deinit();
        d.arena.deinit();
    }

    fn push(d: *Door, q: Queued) void {
        const io = d.x.io;
        d.queue_lock.lockUncancelable(io);
        defer d.queue_lock.unlock(io);
        if (d.queued == d.queue.len) return;
        d.queue[d.queued] = q;
        d.queued += 1;
    }

    fn pop(d: *Door, a: Allocator) ?carrier_mod.Event {
        const io = d.x.io;
        d.queue_lock.lockUncancelable(io);
        defer d.queue_lock.unlock(io);
        if (d.queued == 0) return null;
        const q = d.queue[0];
        std.mem.copyForwards(Queued, d.queue[0 .. d.queue.len - 1], d.queue[1..]);
        d.queued -= 1;
        return switch (q.kind) {
            .registered => .{ .registered = q.seconds },
            .lost => .{ .lost = a.dupe(u8, q.why[0..q.why_len]) catch "" },
            .busy => .{ .busy = .{ .user = a.dupe(u8, q.user[0..q.user_len]) catch "", .host = a.dupe(u8, q.host[0..q.host_len]) catch "", .private = q.private } },
        };
    }

    // -- signing in --

    /// Sends a REGISTER for our one Contact, to be kept `expires` seconds
    /// (0 removes it), and waits for the answer in `tick` and `service`.
    fn register(d: *Door, expires: u32, auth: ?sipmsg.Header) void {
        _ = d.req_arena.reset(.retain_capacity);
        const ra = d.req_arena.allocator();
        d.cseq += 1;
        d.req = sipmsg.request(ra, .{ .method = "REGISTER", .uri = d.reg_uri, .via = d.w.via, .branch = d.x.token(ra, 8) catch return, .from = d.from, .to = d.aor, .call_id = d.call_id, .cseq = d.cseq, .contact = d.contact, .expires = expires, .auth = auth, .agent = d.x.s.agent }) catch return;
        d.w.send(d.req);
        d.reg = .trying;
        d.with_auth = auth != null;
        d.began_ns = sock.nowNs(d.x.io);
        d.interval_ns = t1_ms * ms;
        d.resend_ns = d.began_ns + d.interval_ns;
    }

    fn failed(d: *Door, why: []const u8) void {
        d.reg = .idle;
        d.signed_in = false;
        // section 10.2.7: not again at once
        d.next_ns = sock.nowNs(d.x.io) + d.backoff_ms * ms;
        d.backoff_ms = @min(2 * d.backoff_ms, retry_most_ms);
        if (d.told == .out) return;
        d.told = .out;
        var q: Queued = .{ .kind = .lost };
        q.why_len = @min(why.len, q.why.len);
        @memcpy(q.why[0..q.why_len], why[0..q.why_len]);
        d.push(q);
    }

    /// The answer to our REGISTER.
    fn registered(d: *Door, a: Allocator, m: *const sipmsg.Msg) void {
        const cs = m.cseq() orelse return;
        if (d.reg != .trying or cs.n != d.cseq or !eql(cs.method, "REGISTER") or !eql(m.get("Call-ID") orelse "", d.call_id) or m.status < 200) return;
        switch (m.status) {
            200...299 => {
                // sections 10.2.4 and 10.3: the time is the server's to choose
                const got = (sipmsg.granted(a, m, d.contact_uri) catch null) orelse d.asked_s;
                if (got == 0) return d.failed("the SIP server did not keep the registration");
                d.reg = .registered;
                d.signed_in = true;
                d.backoff_ms = retry_first_ms;
                // refreshed at half the time, so that one lost refresh costs nothing
                d.next_ns = sock.nowNs(d.x.io) + @as(i128, got) * 500 * ms;
                if (d.told == .in) return;
                d.told = .in;
                d.push(.{ .kind = .registered, .seconds = got });
            },
            401, 407 => {
                if (d.with_auth) return d.failed(carrier_mod.problem(error.SipAuthFailed));
                const got = (credentials(d.x, a, m, "REGISTER", d.reg_uri) catch null) orelse return d.failed(carrier_mod.problem(error.SipAuthUnsupported));
                d.register(d.asked_s, got);
            },
            423 => {
                // section 10.2.8: once more, with the least time the server takes
                const least = sipmsg.headerSeconds(m, "Min-Expires") orelse return d.failed("the SIP server refused the registration (423)");
                if (d.raised or least <= d.asked_s) return d.failed("the SIP server refused the registration (423)");
                d.raised = true;
                d.asked_s = @min(least, 7200);
                d.register(d.asked_s, null);
            },
            403 => d.failed("the SIP server refused to sign callmcp in (403)"),
            404 => d.failed("the SIP server does not know the account (404)"),
            else => d.failed("the SIP server refused to sign callmcp in"),
        }
    }

    /// What time does by itself: the registration is sent, repeated and
    /// refreshed; a refusal is repeated until it is acknowledged; and,
    /// with `keep`, an empty line keeps a NAT's path open.
    fn tick(d: *Door, keep: bool) void {
        const now = sock.nowNs(d.x.io);
        switch (d.reg) {
            .idle, .registered => if (now >= d.next_ns) {
                d.raised = false;
                d.register(d.asked_s, null);
            },
            .trying => if (now - d.began_ns >= 64 * t1_ms * ms) {
                d.failed("the SIP server did not answer");
            } else if (now >= d.resend_ns) {
                // section 17.1.2.2: 0.5 s, 1 s, 2 s, 4 s, 4 s ...
                d.w.send(d.req);
                d.interval_ns = @min(2 * d.interval_ns, t2_ms * ms);
                d.resend_ns = now + d.interval_ns;
            },
        }
        if (d.pending) |*p| if (p.refused) {
            if (now - p.refused_ns >= 64 * t1_ms * ms) {
                d.pending = null;
            } else if (now >= p.resend_ns) {
                d.w.sendTo(p.src, p.last);
                p.interval_ns = @min(2 * p.interval_ns, t2_ms * ms);
                p.resend_ns = now + p.interval_ns;
            }
        };
        if (keep and now - d.last_keep_ns > keep_alive_ms * ms) {
            d.w.udp.sendTo(d.w.server, "\r\n\r\n") catch {};
            d.last_keep_ns = now;
        }
    }

    /// Takes our Contact off the server (Expires: 0, section 10.2.2) and
    /// waits about three seconds for that. Never `Contact: *`: that would
    /// sign the owner's own phone out too.
    fn signOut(d: *Door, a: Allocator) void {
        if (!d.signed_in and d.reg != .trying) return;
        var auth: ?sipmsg.Header = null;
        var round: usize = 0;
        while (round < 2) : (round += 1) {
            d.register(0, auth);
            const got: sipmsg.Msg = sent: for ([_]u32{ t1_ms, 2 * t1_ms }, 0..) |wait, n| {
                if (n > 0) d.w.send(d.req);
                const until = sock.nowNs(d.x.io) + wait * ms;
                while (true) {
                    const left = @divFloor(until - sock.nowNs(d.x.io), ms);
                    if (left <= 0) break;
                    const m = d.w.recv(a, @intCast(left)) orelse break;
                    if (m.isRequest()) {
                        // a call that arrives as callmcp goes away is not taken
                        if (!eql(m.method, "ACK")) d.w.reply(a, &m, if (eql(m.method, "OPTIONS")) 200 else 480, if (eql(m.method, "OPTIONS")) "OK" else "Temporarily Unavailable");
                        continue;
                    }
                    const cs = m.cseq() orelse continue;
                    if (cs.n == d.cseq and eql(cs.method, "REGISTER") and m.status >= 200) break :sent m;
                }
            } else break;
            if ((got.status != 401 and got.status != 407) or round > 0) break;
            auth = (credentials(d.x, a, &got, "REGISTER", d.reg_uri) catch null) orelse break;
        }
        d.reg = .idle;
        d.signed_in = false;
        d.next_ns = std.math.maxInt(i64);
    }

    // -- an INVITE --

    fn reason(status: u16) []const u8 {
        return switch (status) {
            180 => "Ringing",
            200 => "OK",
            486 => "Busy Here",
            487 => "Request Terminated",
            488 => "Not Acceptable Here",
            else => "Temporarily Unavailable",
        };
    }

    /// Refuses the INVITE that is ringing. The refusal is kept and sent
    /// again until its ACK comes.
    fn refuse(d: *Door, status: u16) void {
        const p = &(d.pending orelse return);
        if (p.answered or p.refused) return;
        const pa = d.pending_arena.allocator();
        const inv = sipmsg.parse(pa, p.raw) catch return;
        p.last = sipmsg.response(pa, &inv, .{ .status = status, .reason = reason(status), .to_tag = p.tag }) catch return;
        d.w.sendTo(p.src, p.last);
        p.refused = true;
        p.refused_ns = sock.nowNs(d.x.io);
        p.interval_ns = t1_ms * ms;
        p.resend_ns = p.refused_ns + p.interval_ns;
    }

    /// The caller id of the INVITE that is ringing: P-Asserted-Identity
    /// when the provider gave one (RFC 3325), else From.
    fn caller(d: *Door, a: Allocator, m: *const sipmsg.Msg) carrier_mod.Ring {
        _ = d;
        const named = m.get("P-Asserted-Identity") orelse m.get("From") orelse "";
        const first = named[0 .. firstComma(named) orelse named.len];
        const uri = sipmsg.uriOf(first);
        return .{
            .user = a.dupe(u8, sipmsg.userOf(uri)) catch "",
            .host = a.dupe(u8, sipmsg.hostOf(uri)) catch "",
            .private = if (m.get("Privacy")) |v| @import("rules.zig").privacyAsked(v) else false,
        };
    }

    fn firstComma(v: []const u8) ?usize {
        var angle = false;
        var quote = false;
        for (v, 0..) |c, i| {
            if (c == '"') quote = !quote else if (!quote and c == '<') angle = true else if (!quote and c == '>') angle = false else if (c == ',' and !quote and !angle) return i;
        }
        return null;
    }

    fn turnedBefore(d: *Door, call_id: []const u8) bool {
        for (d.turned, d.turned_len) |t, n| if (n > 0 and eql(t[0..n], call_id)) return true;
        const n = @min(call_id.len, 64);
        @memcpy(d.turned[d.turned_next][0..n], call_id[0..n]);
        d.turned_len[d.turned_next] = n;
        d.turned_next = (d.turned_next + 1) % d.turned.len;
        return false;
    }

    /// One message that arrived on the door's socket through `w` and is
    /// not part of a call that is up. With `busy`, a new caller is turned
    /// away with 486.
    fn service(d: *Door, a: Allocator, w: *Wire, m: *const sipmsg.Msg, busy: bool) Did {
        if (!m.isRequest()) {
            d.registered(a, m);
            return .nothing;
        }
        const call_id = m.get("Call-ID") orelse "";
        const branch = sipmsg.param(m.get("Via") orelse "", "branch") orelse "";
        const same_call = if (d.pending) |p| eql(p.call_id, call_id) else false;
        const same = same_call and eql(d.pending.?.branch, branch);
        if (eql(m.method, "OPTIONS")) {
            w.reply(a, m, 200, "OK");
        } else if (eql(m.method, "ACK")) {
            // the refusal arrived: it need not be said again
            if (same_call and d.pending.?.refused) d.pending = null;
        } else if (eql(m.method, "CANCEL")) {
            if (!same) {
                w.reply(a, m, 481, "Call/Transaction Does Not Exist");
            } else {
                // section 9.2: 200 for the CANCEL, with the INVITE's tag, and 487 for the INVITE
                const p = &d.pending.?;
                w.answer(sipmsg.response(a, m, .{ .status = 200, .reason = "OK", .to_tag = p.tag }) catch return .nothing);
                if (p.answered or p.refused) return .nothing;
                d.refuse(487);
                return .cancelled;
            }
        } else if (eql(m.method, "INVITE")) {
            if (same) {
                // the same INVITE again: the same answer again
                if (d.pending.?.last.len > 0) w.sendTo(d.pending.?.src, d.pending.?.last);
            } else if (sipmsg.param(m.get("To") orelse "", "tag") != null) {
                w.reply(a, m, 481, "Call/Transaction Does Not Exist");
            } else if (busy or (d.pending != null and !d.pending.?.refused)) {
                // one call at a time (section 13.3.1.3)
                w.answer(sipmsg.response(a, m, .{ .status = 486, .reason = "Busy Here", .to_tag = d.x.token(a, 6) catch "callmcp" }) catch return .nothing);
                if (d.turnedBefore(call_id)) return .nothing;
                const r = d.caller(a, m);
                var q: Queued = .{ .kind = .busy, .private = r.private };
                q.user_len = @min(r.user.len, q.user.len);
                @memcpy(q.user[0..q.user_len], r.user[0..q.user_len]);
                q.host_len = @min(r.host.len, q.host.len);
                @memcpy(q.host[0..q.host_len], r.host[0..q.host_len]);
                d.push(q);
            } else {
                if (call_id.len == 0 or branch.len == 0 or !sipmsg.clean(call_id)) {
                    w.reply(a, m, 400, "Bad Request");
                    return .nothing;
                }
                return .ring;
            }
        } else if (eql(m.method, "BYE")) {
            w.reply(a, m, 481, "Call/Transaction Does Not Exist");
        } else {
            w.reply(a, m, 501, "Not Implemented");
        }
        return .nothing;
    }

    /// Keeps the INVITE in `raw` as the one that is ringing.
    fn hold(d: *Door, raw: []const u8, src: sock.Ip4) !*Pending {
        d.pending = null;
        _ = d.pending_arena.reset(.retain_capacity);
        const pa = d.pending_arena.allocator();
        const own = try pa.dupe(u8, raw);
        const m = sipmsg.parse(pa, own) catch return error.NotSip;
        d.pending = .{
            .raw = own,
            .src = src,
            .branch = try pa.dupe(u8, sipmsg.param(m.get("Via") orelse "", "branch") orelse ""),
            .call_id = try pa.dupe(u8, m.get("Call-ID") orelse ""),
            .tag = try d.x.token(pa, 6),
            .arrived_ns = sock.nowNs(d.x.io),
        };
        return &d.pending.?;
    }
};

/// A SIP message as text again, to keep it: a message is read in place,
/// and its place is gone with the next one.
fn rawOf(a: Allocator, m: *const sipmsg.Msg) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s} {s} SIP/2.0\r\n", .{ m.method, m.uri });
    for (m.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
        try o.print(a, "{s}: {s}\r\n", .{ h.name, h.value });
    }
    try o.print(a, "Content-Length: {d}\r\n\r\n", .{m.body.len});
    try o.appendSlice(a, m.body);
    return o.toOwnedSlice(a);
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
fn bye(x: *Sip, a: Allocator, w: *Wire, d: *Dialog) void {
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
    /// Where calls come in, once `listen` was asked for.
    door: ?Door = null,
    /// A call that came in is up: its thread has the door's socket.
    line_busy: std.atomic.Value(bool) = .init(false),
    trace_lock: Io.Mutex = .init,

    pub fn init(gpa: Allocator, io: Io, s: Settings, speech: *speech_mod.Speech, dir: ?Io.Dir) Sip {
        return .{ .gpa = gpa, .io = io, .s = s, .speech = speech, .dir = dir };
    }

    /// A call that is still up is ended, without a word: the server above
    /// has said what there was to say.
    pub fn deinit(x: *Sip) void {
        var arena_state = std.heap.ArenaAllocator.init(x.gpa);
        defer arena_state.deinit();
        x.hangUp(arena_state.allocator());
        x.leave();
    }

    /// Signs out, so that the server stops sending calls here, and
    /// closes the door. Nothing is written into the state folder after it.
    pub fn leave(x: *Sip) void {
        if (x.door) |*d| {
            var arena_state = std.heap.ArenaAllocator.init(x.gpa);
            defer arena_state.deinit();
            d.signOut(arena_state.allocator());
            d.deinit();
            x.door = null;
        }
        x.dir = null;
    }

    pub fn carrier(x: *Sip) carrier_mod.Carrier {
        return .{ .ctx = x, .startFn = startFn, .sayFn = sayFn, .hearFn = hearFn, .endFn = endFn, .aboutFn = aboutFn, .sayWholeFn = sayWholeFn, .cutFn = cutFn, .sweepFn = sweepFn, .spoken = true, .listenFn = listenFn, .ringFn = ringFn, .pickUpFn = pickUpFn, .turnAwayFn = turnAwayFn };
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
        return .{ .io = x.io, .udp = udp, .server = server, .via = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}:{d}", .{ ip[0], ip[1], ip[2], ip[3], port }), .trace_dir = x.dir, .trace_name = x.s.trace, .trace_lock = &x.trace_lock };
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
        c.* = .{ .x = x, .arena = std.heap.ArenaAllocator.init(x.gpa), .w = undefined, .rtp_sock = undefined, .max_ms = x.s.max_ms };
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

    // ---- calls coming in ----

    /// Opens the door: one socket, and the first REGISTER goes out with
    /// the next `ring`.
    fn listenFn(ctx: *anyopaque, _: Allocator, expires_s: u32) anyerror!void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.door != null) return;
        if (x.s.password.len == 0) return error.SipNoSecret;
        var arena = std.heap.ArenaAllocator.init(x.gpa);
        errdefer arena.deinit();
        const da = arena.allocator();
        var w = try x.wire(da);
        errdefer w.udp.close();
        w.door = true;
        const contact_uri = try std.fmt.allocPrint(da, "sip:{s}@{s}", .{ x.s.user, w.via });
        const aor = try std.fmt.allocPrint(da, "<sip:{s}@{s}>", .{ x.s.user, x.s.server });
        const local = w.via[0 .. std.mem.indexOfScalar(u8, w.via, ':') orelse w.via.len];
        const now = sock.nowNs(x.io);
        // everything the arena holds is made before the arena is copied into
        // the door: memory it took after that copy would never be given back
        const contact = try std.fmt.allocPrint(da, "<{s}>", .{contact_uri});
        const from = try std.fmt.allocPrint(da, "{s};tag={s}", .{ aor, try x.token(da, 6) });
        const call_id = try std.fmt.allocPrint(da, "{s}@{s}", .{ try x.token(da, 12), local });
        const reg_uri = try std.fmt.allocPrint(da, "sip:{s}", .{x.s.server});
        x.door = .{
            .x = x,
            .arena = arena,
            .w = w,
            .contact_uri = contact_uri,
            .contact = contact,
            .aor = aor,
            .from = from,
            .call_id = call_id,
            .reg_uri = reg_uri,
            .asked_s = expires_s,
            .next_ns = now,
            .last_keep_ns = now,
            .req_arena = std.heap.ArenaAllocator.init(x.gpa),
            .pending_arena = std.heap.ArenaAllocator.init(x.gpa),
        };
    }

    /// Waits at most `wait_ms` for a call or for news of the
    /// registration, which is also kept up here.
    fn ringFn(ctx: *anyopaque, a: Allocator, wait_ms: u32) ?carrier_mod.Event {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        const d = &(x.door orelse return null);
        if (x.line_busy.load(.acquire)) {
            // a call that came in is up: its thread has the socket
            x.io.sleep(.fromMilliseconds(@min(wait_ms, 100)), .awake) catch {};
            return d.pop(a);
        }
        const until = sock.nowNs(x.io) + wait_ms * ms;
        while (true) {
            d.tick(true);
            if (d.pop(a)) |e| return e;
            const left = @divFloor(until - sock.nowNs(x.io), ms);
            if (left <= 0) return null;
            const m = d.w.recv(a, @intCast(@min(left, 100))) orelse continue;
            if (d.service(a, &d.w, &m, false) != .ring) continue;
            _ = d.hold(rawOf(a, &m) catch continue, d.w.last_from) catch continue;
            return .{ .ring = d.caller(a, &m) };
        }
    }

    fn turnAwayFn(ctx: *anyopaque, _: Allocator, status: u16) void {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.door) |*d| d.refuse(status);
    }

    /// Answers the INVITE that is ringing (RFC 3261 section 13.3.1): 180,
    /// the delay, 200 with the session, the ACK, then the opening.
    fn pickUpFn(ctx: *anyopaque, a: Allocator, how: carrier_mod.PickUp) anyerror![]const u8 {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        const d = &(x.door orelse return error.CarrierRefused);
        const p = &(d.pending orelse return error.CallerGaveUp);
        if (p.refused or p.answered) return error.CallerGaveUp;
        if (x.call != null) {
            d.refuse(486);
            return error.CarrierRefused;
        }
        const pa = d.pending_arena.allocator();
        const inv = sipmsg.parse(pa, p.raw) catch return error.CallerGaveUp;
        // ringing: with our tag and Contact, and no session yet
        p.last = try sipmsg.response(pa, &inv, .{ .status = 180, .reason = "Ringing", .to_tag = p.tag, .contact = d.contact });
        d.w.sendTo(p.src, p.last);
        // The opening's sound first: a call is not answered into silence.
        const audio = x.voice(a, how.opening) catch |e| {
            d.refuse(480);
            return e;
        };
        const theirs = sdp.parse(inv.body) catch {
            // no session offered, or none this side can use (13.3.1.3)
            d.refuse(488);
            return error.NoOffer;
        };

        var scratch = std.heap.ArenaAllocator.init(x.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        // it rings, so that the owner's own phone can be picked up first
        const answer_ns = p.arrived_ns + how.delay_ms * ms;
        // section 13.3.1 step 1: an INVITE may say how long it is good for
        const expire_ns: ?i128 = if (sipmsg.headerSeconds(&inv, "Expires")) |n| p.arrived_ns + @as(i128, n) * 1000 * ms else null;
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const now = sock.nowNs(x.io);
            if (expire_ns) |at| if (now >= at and at <= answer_ns) {
                d.refuse(487);
                return error.CallerGaveUp;
            };
            if (now >= answer_ns) break;
            d.tick(true);
            const m = d.w.recv(sa, @intCast(@min(100, @max(1, @divFloor(answer_ns - now, ms))))) orelse continue;
            if (d.service(sa, &d.w, &m, true) == .cancelled) return error.CallerGaveUp;
        }

        const c = try x.gpa.create(Call);
        c.* = .{ .x = x, .arena = std.heap.ArenaAllocator.init(x.gpa), .w = d.w, .rtp_sock = undefined, .incoming = true, .max_ms = how.max_ms };
        const ca = c.arena.allocator();
        c.rtp_sock = sock.Udp.open() catch {
            c.arena.deinit();
            x.gpa.destroy(c);
            d.refuse(480);
            return error.ConnectFailed;
        };
        errdefer c.destroy();
        c.id = try std.fmt.allocPrint(ca, "i{s}", .{try x.token(ca, 6)});
        c.contact = d.contact;
        c.local_tag = try ca.dupe(u8, p.tag);
        const local = d.w.via[0 .. std.mem.indexOfScalar(u8, d.w.via, ':') orelse d.w.via.len];
        var session: [6]u8 = undefined;
        x.io.random(&session);
        // RFC 3264 section 6: PCMU only, and the offer's own time
        c.offer = try sdp.answerTo(ca, inv.body, sdp.ip4(local) orelse return error.ConnectFailed, c.rtp_sock.port() catch return error.ConnectFailed, std.mem.readInt(u48, &session, .big));
        // The dialog as section 12.1.1 says for the side that answers.
        const to = inv.get("To") orelse "";
        const their_from = inv.get("From") orelse "";
        if (!oneLine(to) or !oneLine(their_from)) {
            d.refuse(480);
            return error.CallerGaveUp;
        }
        var target = sipmsg.uriOf(inv.get("Contact") orelse their_from);
        if (!sipmsg.clean(target)) target = sipmsg.uriOf(their_from);
        var routes: std.ArrayList([]const u8) = .empty;
        for (try inv.list(sa, "Record-Route")) |r| {
            const uri = sipmsg.uriOf(r);
            if (sipmsg.clean(uri)) try routes.append(ca, try ca.dupe(u8, uri));
        }
        c.d = .{
            .call_id = try ca.dupe(u8, p.call_id),
            .from = if (sipmsg.param(to, "tag") == null) try std.fmt.allocPrint(ca, "{s};tag={s}", .{ to, p.tag }) else try ca.dupe(u8, to),
            .to = try ca.dupe(u8, their_from),
            .target = try ca.dupe(u8, if (sipmsg.clean(target)) target else "sip:invalid"),
            .routes = routes.items,
            .cseq = 0,
        };
        const invite_n = (inv.cseq() orelse sipmsg.CSeq{ .n = 0, .method = "INVITE" }).n;

        // Section 13.3.1.4: the 2xx, again and again until the ACK.
        p.last = try sipmsg.response(pa, &inv, .{ .status = 200, .reason = "OK", .to_tag = p.tag, .contact = d.contact, .record_route = true, .allow = true, .content_type = "application/sdp", .body = c.offer });
        p.answered = true;
        d.w.sendTo(p.src, p.last);
        const began = sock.nowNs(x.io);
        var interval: i128 = t1_ms * ms;
        var resend_at = began + interval;
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const now = sock.nowNs(x.io);
            if (now - began >= 64 * t1_ms * ms) {
                // never acknowledged: the dialog stands, and is ended
                d.pending = null;
                bye(x, sa, &c.w, &c.d);
                return error.NoAck;
            }
            if (now >= resend_at) {
                d.w.sendTo(p.src, p.last);
                interval = @min(2 * interval, t2_ms * ms);
                resend_at = now + interval;
            }
            d.tick(true);
            const m = d.w.recv(sa, @intCast(@min(100, @max(1, @divFloor(resend_at - now, ms))))) orelse continue;
            const ours = m.isRequest() and eql(m.get("Call-ID") orelse "", c.d.call_id);
            if (ours and eql(m.method, "ACK")) {
                const cs = m.cseq() orelse continue;
                if (cs.n == invite_n) break;
                continue;
            }
            if (ours and eql(m.method, "BYE")) {
                // answered and hung up at once
                d.w.reply(sa, &m, 200, "OK");
                d.pending = null;
                return error.CallerGaveUp;
            }
            _ = d.service(sa, &d.w, &m, true);
        }
        c.remote = .{ .ip = theirs.ip, .port = theirs.port };
        d.pending = null;

        c.started_ns = sock.nowNs(x.io);
        x.saveDialog(a, c);
        // from here the call's own thread reads the door's socket
        c.w.last_from = d.w.last_from;
        x.line_busy.store(true, .release);
        c.thread = std.Thread.spawn(.{}, Call.media, .{c}) catch {
            x.line_busy.store(false, .release);
            bye(x, sa, &c.w, &c.d);
            x.forget();
            return error.NoAudio;
        };
        x.call = c;
        _ = c.say(audio, true);
        return a.dupe(u8, c.id);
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
        const came_in = c.incoming;
        c.destroy();
        x.call = null;
        // the door's socket is the door's again
        if (came_in) x.line_busy.store(false, .release);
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
        var w = x.wire(a) catch return;
        defer w.udp.close();
        bye(x, a, &w, &d);
    }

    /// What `callmcp check` shows. Asks the server whether it is there
    /// (OPTIONS); places no call and does not contact the speech services.
    fn aboutFn(ctx: *anyopaque, a: Allocator) anyerror![]const u8 {
        const x: *Sip = @ptrCast(@alignCast(ctx));
        if (x.s.password.len == 0) return error.SipNoSecret;
        var w = try x.wire(a);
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

test "the_trace_keeps_the_messages_and_nothing_a_password_could_be_worked_out_from" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const w: Wire = .{ .io = testing.io, .udp = undefined, .server = .{ .ip = .{ 127, 0, 0, 1 }, .port = 5060 }, .trace_dir = tmp.dir, .trace_name = "sip-trace.txt" };
    // the answer to a challenge, as digest.zig writes it
    const ch: digest.Challenge = .{ .realm = "r", .nonce = "n1", .qop = true };
    const ask: digest.Ask = .{ .user = "1000042", .password = "pw", .method = "REGISTER", .uri = "sip:127.0.0.1", .cnonce = "c1" };
    const hash = digest.response(ch, ask);
    w.trace("sent", try std.fmt.allocPrint(a, "REGISTER sip:127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:40123;branch=z9hG4bK1;rport\r\nFrom: <sip:1000042@127.0.0.1>;tag=f1\r\nTo: <sip:1000042@127.0.0.1>\r\nCall-ID: c1@127.0.0.1\r\nCSeq: 2 REGISTER\r\nAuthorization: {s}\r\nContent-Length: 0\r\n\r\n", .{try digest.authorization(a, ch, ask)}));
    // through a proxy: the name in another case, the value over two lines; and an address with a password in it
    w.trace("sent", "INVITE sip:+38610000101@127.0.0.1 SIP/2.0\r\nproxy-authorization : Digest username=\"1000042\",\r\n response=\"0123456789abcdef0123456789abcdef\"\r\nContact: <sip:1000042:hunter2@127.0.0.1:40123>\r\nRoute: <sip:127.0.0.1:5060;lr>\r\nContent-Type: application/sdp\r\n\r\nv=0\r\nc=IN IP4 127.0.0.1\r\n");
    // what a server may say after a good answer: a hash made with the password too
    w.trace("received", "SIP/2.0 200 OK\r\nAuthentication-Info: qop=auth, rspauth=\"fedcba9876543210fedcba9876543210\", cnonce=\"c1\", nc=00000001\r\nCSeq: 2 REGISTER\r\n\r\n");
    w.trace("received", "SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"r\", nonce=\"n1\", qop=\"auth\"\r\nCSeq: 1 REGISTER\r\n\r\n");
    const text = try tmp.dir.readFileAlloc(testing.io, "sip-trace.txt", a, .limited(1 << 20));
    // no answer to a challenge, by either name, and no password
    try testing.expect(std.mem.indexOf(u8, text, &hash) == null);
    for ([_][]const u8{ "response=", "0123456789abcdef", "rspauth", "fedcba9876543210", "hunter2", "Digest username" }) |gone| {
        if (std.mem.indexOf(u8, text, gone)) |_| {
            std.debug.print("the trace keeps {s}:\n{s}\n", .{ gone, text });
            return error.TestUnexpectedResult;
        }
    }
    // that the header was there is kept, and the rest of each message as it was
    for ([_][]const u8{
        "\r\nAuthorization: [not kept in the trace]\r\nContent-Length: 0\r\n",
        "\r\nproxy-authorization : [not kept in the trace]\r\nContact: <sip:1000042:[not kept in the trace]@127.0.0.1:40123>\r\nRoute: <sip:127.0.0.1:5060;lr>\r\n",
        "\r\nAuthentication-Info: [not kept in the trace]\r\nCSeq: 2 REGISTER\r\n",
        "REGISTER sip:127.0.0.1 SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:40123;branch=z9hG4bK1;rport\r\nFrom: <sip:1000042@127.0.0.1>;tag=f1\r\n",
        "INVITE sip:+38610000101@127.0.0.1 SIP/2.0\r\n",
        "\r\n\r\nv=0\r\nc=IN IP4 127.0.0.1\r\n",
        // the challenge is the server's question: no secret is in it
        "WWW-Authenticate: Digest realm=\"r\", nonce=\"n1\", qop=\"auth\"\r\n",
    }) |kept| {
        if (std.mem.indexOf(u8, text, kept) == null) {
            std.debug.print("the trace lacks {s}:\n{s}\n", .{ kept, text });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, "--- "));
}

// ---- the door, against a server played by the test on 127.0.0.1 ----

const Played = struct {
    udp: sock.Udp,
    arena: std.heap.ArenaAllocator,
    from: sock.Ip4 = undefined,
    events: std.ArrayList(carrier_mod.Event) = .empty,

    /// The next message callmcp sent, waited for while `x` is given turns
    /// (null: something else drives it).
    fn next(p: *Played, x: ?*Sip) !sipmsg.Msg {
        const a = p.arena.allocator();
        const buf = try a.alloc(u8, 4096);
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (try p.udp.recvFrom(buf, &p.from)) |n| {
                if (std.mem.trim(u8, buf[0..n], "\r\n").len == 0) continue;
                return sipmsg.parse(a, buf[0..n]);
            }
            if (x) |sip| {
                if (sip.carrier().ring(a, 20)) |ev| p.events.append(a, ev) catch {};
            } else _ = p.udp.wait(20);
        }
        return error.TestUnexpectedResult;
    }

    fn send(p: *Played, text: []const u8) !void {
        try p.udp.sendTo(p.from, text);
    }

    fn answer(p: *Played, req: *const sipmsg.Msg, status: u16, extra: []const u8) !void {
        const a = p.arena.allocator();
        try p.send(try std.fmt.allocPrint(a, "SIP/2.0 {d} X\r\nVia: {s}\r\nFrom: {s}\r\nTo: {s};tag=srv\r\nCall-ID: {s}\r\nCSeq: {s}\r\n{s}Content-Length: 0\r\n\r\n", .{ status, req.get("Via").?, req.get("From").?, req.get("To").?, req.get("Call-ID").?, req.get("CSeq").?, extra }));
    }
};

test "the_door_signs_in_with_digest_turns_a_caller_away_and_signs_out_its_own_contact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var played: Played = .{ .udp = try sock.Udp.open(), .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    defer played.arena.deinit();
    defer played.udp.close();
    var x = Sip.init(testing.allocator, testing.io, .{ .server = "127.0.0.1", .port = try played.udp.port(), .user = "1000042", .password = "pw", .caller_id = "+38610000199" }, undefined, null);
    defer x.deinit();
    const c = x.carrier();
    try testing.expect(c.answers());
    // nothing is sent before anyone asks to be reachable
    try testing.expect(c.ring(a, 30) == null);
    var from: sock.Ip4 = undefined;
    var buf: [64]u8 = undefined;
    try testing.expect((try played.udp.recvFrom(&buf, &from)) == null);

    try c.listen(a, 300);
    // section 10.2: the server alone in the Request-URI, the account in To and From
    const first = try played.next(&x);
    try testing.expectEqualStrings("REGISTER", first.method);
    try testing.expectEqualStrings("sip:127.0.0.1", first.uri);
    try testing.expectEqualStrings("<sip:1000042@127.0.0.1>", first.get("To").?);
    try testing.expect(std.mem.startsWith(u8, first.get("From").?, "<sip:1000042@127.0.0.1>;tag="));
    try testing.expectEqualStrings("300", first.get("Expires").?);
    try testing.expectEqual(@as(u32, 1), first.cseq().?.n);
    try testing.expect(first.get("Authorization") == null);
    const contact = first.get("Contact").?;
    try testing.expect(std.mem.startsWith(u8, contact, "<sip:1000042@127.0.0.1:") and contact[contact.len - 1] == '>');
    // challenged: the same Call-ID, CSeq one higher, and the right answer
    try played.answer(&first, 401, "WWW-Authenticate: Digest realm=\"r\", nonce=\"n1\", qop=\"auth\", algorithm=MD5\r\n");
    const second = try played.next(&x);
    try testing.expectEqualStrings(first.get("Call-ID").?, second.get("Call-ID").?);
    try testing.expectEqual(@as(u32, 2), second.cseq().?.n);
    const auth = second.get("Authorization").?;
    const cnonce_at = std.mem.indexOf(u8, auth, "cnonce=\"").? + 8;
    const cnonce = auth[cnonce_at .. cnonce_at + std.mem.indexOfScalar(u8, auth[cnonce_at..], '"').?];
    const want = digest.response(.{ .realm = "r", .nonce = "n1", .qop = true }, .{ .user = "1000042", .password = "pw", .method = "REGISTER", .uri = "sip:127.0.0.1", .cnonce = cnonce });
    try testing.expect(std.mem.indexOf(u8, auth, &want) != null);
    // granted less than was asked: that is what holds
    try played.answer(&second, 200, try std.fmt.allocPrint(a, "Contact: <sip:someone@198.51.100.9>;expires=3600, {s};expires=120\r\n", .{contact}));
    var told: ?u32 = null;
    for (0..50) |_| {
        if (c.ring(a, 20)) |ev| {
            told = ev.registered;
            break;
        }
    }
    try testing.expectEqual(@as(?u32, 120), told);
    try testing.expect(x.door.?.signed_in);
    // refreshed at half the granted time
    const until = x.door.?.next_ns - sock.nowNs(testing.io);
    try testing.expect(until > 55_000 * ms and until <= 60_000 * ms);

    // a caller: nothing is said back until the rules above have decided
    const invite = try std.fmt.allocPrint(a, "INVITE {s} SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bKin1\r\nFrom: \"Someone\" <sip:+38610000555@127.0.0.1>;tag=c7\r\nTo: <sip:1000042@127.0.0.1>\r\nCall-ID: in1@srv\r\nCSeq: 1 INVITE\r\nContact: <sip:caller@127.0.0.1>\r\nP-Asserted-Identity: <sip:+38610000556@127.0.0.1>\r\nContent-Length: 0\r\n\r\n", .{contact[1 .. contact.len - 1]});
    try played.send(invite);
    var rang: ?carrier_mod.Ring = null;
    for (0..50) |_| {
        if (c.ring(a, 20)) |ev| {
            rang = ev.ring;
            break;
        }
    }
    // the number the provider vouches for, not the one the caller wrote
    try testing.expectEqualStrings("+38610000556", rang.?.user);
    try testing.expect(!rang.?.private);
    c.turnAway(a, 480);
    const refusal = try played.next(&x);
    try testing.expectEqual(@as(u16, 480), refusal.status);
    try testing.expectEqualStrings("in1@srv", refusal.get("Call-ID").?);
    const tag = sipmsg.param(refusal.get("To").?, "tag").?;
    // the INVITE again: the same answer again, with the same tag
    try played.send(invite);
    const again = try played.next(&x);
    try testing.expectEqual(@as(u16, 480), again.status);
    try testing.expectEqualStrings(tag, sipmsg.param(again.get("To").?, "tag").?);
    try played.send("ACK sip:x SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bKin1\r\nFrom: <sip:+38610000555@127.0.0.1>;tag=c7\r\nTo: <sip:1000042@127.0.0.1>\r\nCall-ID: in1@srv\r\nCSeq: 1 ACK\r\n\r\n");
    for (0..10) |_| _ = c.ring(a, 10);
    try testing.expect(x.door.?.pending == null);

    // going away: our own Contact with no time left, never the star
    const T = struct {
        fn leave(sip: *Sip) void {
            sip.leave();
        }
    };
    const t = try std.Thread.spawn(.{}, T.leave, .{&x});
    const out = try played.next(null);
    try testing.expectEqualStrings("REGISTER", out.method);
    try testing.expectEqualStrings("0", out.get("Expires").?);
    try testing.expectEqualStrings(contact, out.get("Contact").?);
    try played.answer(&out, 200, "");
    t.join();
    try testing.expect(x.door == null);
}
