//! The node's pages and calls for the phones: plain http for everyone, and
//! https for calls. One thread a connection; a phone waits for news with a
//! request that is answered when there is some.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");
const Store = @import("store.zig").Store;
const sock = @import("sock.zig");
const httpguard = @import("httpguard.zig");
const tls = @import("tls.zig");

const index_html = @embedFile("page/index.html");
const style_css = @embedFile("page/style.css");
const app_js = @embedFile("page/app.js");
const words_js = @embedFile("page/words.js");

const idle_ms = 60_000;
const max_body = 32 * 1024;
/// Two a phone: its question for news, and what it posts meanwhile.
const max_connections = 2 * node_mod.max_people + 50;
/// From one address: a browser holds up to six to each of the two pages.
const max_connections_one = 24;
/// From one address: this many https connections at once, and then one every
/// `hello_ms`. Each costs the node a handshake, and one phone that did nothing
/// else would keep it busy. What every app on a phone tries over https comes
/// here too, and behind a hotspot that of all its phones.
const max_hellos = 120;
const hello_ms = 50;
/// What an address has: connections open, and when all its handshakes are paid
/// for (by the clock that nobody sets).
const Has = struct { open: u32 = 0, until_ms: i64 = 0 };

pub const Site = struct {
    title: []const u8 = "Lantern",
    /// The address phones reach it by, and the ports as they see them.
    host: []const u8,
    http: u16 = 80,
    https: u16 = 443,
    /// The Wi-Fi's name and password, for the sign; "": not said.
    wifi: []const u8 = "",
    password: []const u8 = "",
    /// The plain page only leads to the https one, and nothing is read or
    /// written over it.
    only_https: bool = false,
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    node: *node_mod.Node,
    store: ?*Store,
    site: Site,
    identity: tls.Identity,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    wait_ms: i64 = 25_000,
    open: std.AutoHashMapUnmanaged(node_mod.From, Has) = .empty,
    open_mutex: Io.Mutex = .init,

    /// Takes connections until `stopping`.
    pub fn run(s: *Server, l: sock.Listener, secure: bool) void {
        while (!s.stopping.load(.acquire)) {
            const h = (l.acceptWithin(s.io, 1000, &s.stopping) catch {
                s.io.sleep(.fromMilliseconds(100), .awake) catch {};
                continue;
            }) orelse continue;
            // (all is counted by address: one without is not served)
            const from = sock.peer(h) orelse {
                sock.closeHandle(h);
                continue;
            };
            if (!s.enter(from, secure, s.awake())) {
                sock.closeHandle(h);
                continue;
            }
            const th = std.Thread.spawn(.{ .stack_size = 1 << 20 }, connection, .{ s, h, from, secure }) catch {
                sock.closeHandle(h);
                s.leave(from);
                continue;
            };
            th.detach();
        }
    }

    fn awake(s: *Server) i64 {
        return Io.Clock.awake.now(s.io).toMilliseconds();
    }

    /// Whether there is room for one more connection from `from`.
    fn enter(s: *Server, from: node_mod.From, secure: bool, now: i64) bool {
        s.open_mutex.lockUncancelable(s.io);
        defer s.open_mutex.unlock(s.io);
        if (s.active.load(.acquire) >= max_connections) return false;
        if (s.open.count() >= max_connections) {
            var it = s.open.iterator();
            while (it.next()) |e| if (e.value_ptr.open == 0 and e.value_ptr.until_ms <= now) s.open.removeByPtr(e.key_ptr);
        }
        const has = (s.open.getOrPutValue(s.gpa, from, .{}) catch return false).value_ptr;
        if (has.open >= max_connections_one) return false;
        if (secure) {
            const until = @max(has.until_ms, now) + hello_ms;
            if (until > now + max_hellos * hello_ms) return false;
            has.until_ms = until;
        }
        has.open += 1;
        _ = s.active.fetchAdd(1, .acq_rel);
        return true;
    }

    fn leave(s: *Server, from: node_mod.From) void {
        s.open_mutex.lockUncancelable(s.io);
        defer s.open_mutex.unlock(s.io);
        const has = s.open.getPtr(from).?;
        has.open -= 1;
        if (has.open == 0 and has.until_ms <= s.awake()) _ = s.open.remove(from);
        // (last: `stop` waits for it)
        _ = s.active.fetchSub(1, .acq_rel);
    }

    fn ownHost(s: *const Server, host: []const u8) bool {
        return ownHostOf(s.site, host);
    }

    /// The page's address, as a phone types it.
    pub fn address(s: *const Server, a: Allocator, secure: bool) ![]const u8 {
        const port = if (secure) s.site.https else s.site.http;
        const usual: u16 = if (secure) 443 else 80;
        const scheme = if (secure) "https" else "http";
        if (port == usual) return std.fmt.allocPrint(a, "{s}://{s}/", .{ scheme, s.site.host });
        return std.fmt.allocPrint(a, "{s}://{s}:{d}/", .{ scheme, s.site.host, port });
    }

    /// Lets the threads of open connections end.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        while (s.active.load(.acquire) > 0) s.io.sleep(.fromMilliseconds(20), .awake) catch return;
    }

    const Wires = struct {
        rbuf: [32 * 1024]u8,
        wbuf: [16 * 1024]u8,
        plain_in: [40 * 1024]u8,
        plain_out: [16 * 1024]u8,
        sk: sock.Socket,
        tc: tls.Conn,
    };

    fn connection(s: *Server, h: sock.Handle, from: node_mod.From, secure: bool) void {
        defer {
            sock.closeHandle(h);
            s.leave(from);
        }
        const w = s.gpa.create(Wires) catch return;
        defer s.gpa.destroy(w);
        w.sk.init(s.io, h, &w.rbuf, &w.wbuf, if (secure) 10_000 else idle_ms);
        w.sk.stop = &s.stopping;
        var in = &w.sk.reader;
        var out = &w.sk.writer;
        defer if (secure) w.tc.forget();
        if (secure) {
            // (a phone that doesn't know the certificate goes away here)
            w.tc.accept(s.io, in, out, &s.identity, &w.plain_in, &w.plain_out) catch return;
            in = &w.tc.reader;
            out = &w.tc.writer;
            w.sk.idle_ms = idle_ms;
        }
        s.serve(in, out, from, if (secure) w.tc.group else null, h);
    }

    /// Answers one connection's requests. Anything at all may come in.
    fn serve(s: *Server, in: *Io.Reader, out: *Io.Writer, from: node_mod.From, secure: ?tls.Group, handle: ?sock.Handle) void {
        var http: httpguard.Server = .init(in, out);
        while (!s.stopping.load(.acquire)) {
            var req = http.receiveHead() catch return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            var c: Call = .{ .s = s, .a = arena.allocator(), .req = &req, .from = from, .secure = secure, .handle = handle };
            c.answer() catch return;
            // (it asked for that, or its body wasn't read to the end)
            if (!req.head.keep_alive) return;
        }
    }
};

const Call = struct {
    s: *Server,
    a: Allocator,
    req: *httpguard.Request,
    from: node_mod.From,
    /// What an https connection got its keys from; null: plain http.
    secure: ?tls.Group,
    handle: ?sock.Handle,
    /// The request's body was read, or tried to be.
    read: bool = false,

    fn answer(c: *Call) !void {
        const s = c.s;
        // copied: reading a body uses the buffer the head is in
        const target = try c.a.dupe(u8, c.req.head.target);
        const method = c.req.head.method;
        var host: []const u8 = "";
        var token: []const u8 = "";
        var it = c.req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) host = try c.a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-lantern")) token = try c.a.dupe(u8, h.value);
        }
        const cut = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..cut];
        const query = if (cut < target.len) target[cut + 1 ..] else "";

        // any other name leads here (the robot's own DNS says so): a phone
        // that looks whether there is internet is shown the page instead
        if (!s.ownHost(host)) return c.redirect(try s.address(c.a, false));

        if (std.mem.startsWith(u8, path, "/api/")) return c.api(path["/api/".len..], query, token, method);
        if (method != .GET and method != .HEAD) return c.send(.method_not_allowed, "text/plain", "Only GET.");
        if (eql(path, "/") or eql(path, "/sign")) return c.send(.ok, "text/html; charset=utf-8", index_html);
        if (eql(path, "/style.css")) return c.send(.ok, "text/css; charset=utf-8", style_css);
        if (eql(path, "/app.js")) return c.send(.ok, "text/javascript; charset=utf-8", app_js);
        if (eql(path, "/words.js")) return c.send(.ok, "text/javascript; charset=utf-8", words_js);
        return c.send(.not_found, "text/plain", "Not here.");
    }

    fn api(c: *Call, what: []const u8, query: []const u8, token: []const u8, method: std.http.Method) !void {
        const s = c.s;
        const now = s.node.time();
        if (eql(what, "about")) {
            var o: std.ArrayList(u8) = .empty;
            try o.print(c.a, "{{\"node\":\"{x:0>16}\",\"title\":", .{s.node.lasting});
            try node_mod.jsonString(&o, c.a, s.site.title);
            try o.print(c.a, ",\"secure\":{},\"keys\":\"{s}\",\"http\":\"{s}\",\"https\":\"{s}\",\"here\":{d},\"only_https\":{},\"wifi\":", .{ c.secure != null, if (c.secure) |g| @tagName(g) else "", try s.address(c.a, false), try s.address(c.a, true), s.node.count(), s.site.only_https });
            try node_mod.jsonString(&o, c.a, s.site.wifi);
            // the password only to who is on the Wi-Fi already, for the sign
            try o.appendSlice(c.a, ",\"password\":");
            try node_mod.jsonString(&o, c.a, s.site.password);
            try o.append(c.a, '}');
            return c.json(.ok, o.items);
        }
        if (s.site.only_https and c.secure == null) return c.fail(.forbidden, "plain");
        if (eql(what, "me")) {
            const p = s.node.nameOf(token) orelse return c.fail(.unauthorized, "who");
            return c.json(.ok, try c.person(&p, ""));
        }
        if (eql(what, "news")) {
            const calls = param(query, "calls");
            const id = s.node.who(token, c.from, now, if (calls.len > 0) eql(calls, "1") else null) orelse return c.fail(.unauthorized, "who");
            var after = std.fmt.parseInt(u64, param(query, "after"), 10) catch 0;
            if ((std.fmt.parseInt(u32, param(query, "epoch"), 10) catch 0) != s.node.epoch) after = 0;
            var looked: u64 = std.math.maxInt(u64);
            const end = now + s.wait_ms;
            while (true) {
                const newest = s.node.newest.load(.acquire);
                const at = s.node.time();
                if (newest != looked) {
                    looked = newest;
                    if (try s.node.news(c.a, id, after, at)) |body| {
                        // (the secret may have been changed while this waited)
                        if (s.node.nameOf(token) == null) return c.fail(.unauthorized, "who");
                        return c.json(.ok, body);
                    }
                }
                if (at >= end or s.stopping.load(.acquire)) return c.send(.no_content, "application/json", "");
                if (c.handle) |h| if (sock.ended(h)) return error.Gone;
                try s.io.sleep(.fromMilliseconds(60), .awake);
            }
        }
        if (method != .POST) return c.fail(.method_not_allowed, "post");
        if ((c.req.head.content_length orelse 0) > max_body) return c.fail(.payload_too_large, "long");
        var buf: [4096]u8 = undefined;
        c.read = true;
        const body = httpguard.readAll(c.req, c.a, &buf, max_body) catch |e| switch (e) {
            error.StreamTooLong => return c.fail(.payload_too_large, "long"),
            else => return e,
        };
        const In = struct { name: []const u8 = "", token: []const u8 = "", to: u32 = 0, text: []const u8 = "", n: u64 = 0, state: node_mod.State = .none, ago: i64 = 0, late: ?i64 = null, data: []const u8 = "" };
        const v = std.json.parseFromSliceLeaky(In, c.a, body, .{ .ignore_unknown_fields = true }) catch return c.fail(.bad_request, "json");

        if (eql(what, "join")) {
            var raw: [16]u8 = undefined;
            s.io.random(&raw);
            const secret = try std.fmt.allocPrint(c.a, "{x}", .{&raw});
            const p = p: {
                if (s.store) |st| st.hold();
                defer if (s.store) |st| st.release();
                const p = s.node.join(v.name, secret, c.from, now) catch |e| break :p e;
                if (s.store) |st| st.person(c.a, &p, secret) catch {};
                break :p p;
            } catch |e| return c.refuse(e);
            return c.json(.ok, try c.person(&p, secret));
        }
        // a phone that goes on from the plain page brings a secret that went
        // over the air: it makes another one, which never does
        if (eql(what, "renew")) {
            if (c.secure == null) return c.fail(.forbidden, "plain");
            if (!isSecret(v.token)) return c.fail(.bad_request, "token");
            const made: (node_mod.Error || error{NotKept})!node_mod.Joined = made: {
                if (s.store) |st| st.hold();
                defer if (s.store) |st| st.release();
                // asked once more, because the answer got lost: it is done
                if (s.node.nameOf(v.token)) |p| break :made p;
                const p = s.node.renew(token, v.token, now) catch |e| break :made e;
                if (s.store) |st| st.renewed(c.a, &p, v.token) catch {
                    s.node.putBack(p.id, token);
                    break :made error.NotKept;
                };
                break :made p;
            };
            // (answered with the store let go: one who never reads the answer
            // would hold up everybody's joins and calls for help)
            const p = made catch |e| return switch (e) {
                error.NoOne => c.fail(.unauthorized, "who"),
                error.NotKept => c.fail(.service_unavailable, "kept"),
                else => |other| c.refuse(other),
            };
            return c.json(.ok, try c.person(&p, ""));
        }
        const id = s.node.who(token, c.from, now, null) orelse return c.fail(.unauthorized, "who");
        var refused: ?node_mod.Error = null;
        // an "I'm OK" from before the last question to all, which its page is told
        var old = false;
        if (eql(what, "say")) {
            if (s.store) |st| st.hold();
            defer if (s.store) |st| st.release();
            // (its text is the node's: nobody pushes it out while the store is held)
            if (s.node.say(id, v.to, v.text, v.n, now)) |m| {
                if (s.store) |st| st.message(c.a, m) catch {};
            } else |e| if (e != error.Again) refused = e;
        } else if (eql(what, "state")) {
            if (s.store) |st| st.hold();
            defer if (s.store) |st| st.release();
            if (s.node.setState(id, v.state, now, v.ago, v.late)) |given| {
                if (given) |at| if (s.store) |st| st.help(c.a, id, v.state == .help, at) catch s.node.notKept(id);
                old = v.state == .ok and s.node.stateless(id);
            } else |e| refused = e;
        } else if (eql(what, "ask")) {
            if (s.store) |st| st.hold();
            defer if (s.store) |st| st.release();
            if (s.node.askAll(id, now)) |new| {
                if (new) if (s.store) |st| st.asked(c.a, now) catch {};
            } else |e| refused = e;
        } else if (eql(what, "signal")) {
            s.node.signal(id, v.to, v.data, now) catch |e| {
                refused = e;
            };
        } else return c.fail(.not_found, "what");
        if (refused) |e| return c.refuse(e);
        return c.json(.ok, if (old) "{\"ok\":true,\"old\":true}" else "{\"ok\":true}");
    }

    /// Who a phone is, for that phone; `secret` only when it has just joined.
    fn person(c: *Call, p: *const node_mod.Joined, secret: []const u8) ![]const u8 {
        var o: std.ArrayList(u8) = .empty;
        try o.print(c.a, "{{\"node\":\"{x:0>16}\",\"id\":{d},\"token\":\"{s}\",\"name\":", .{ c.s.node.lasting, p.id, secret });
        try node_mod.jsonString(&o, c.a, p.name());
        try o.append(c.a, '}');
        return o.items;
    }

    fn refuse(c: *Call, e: node_mod.Error) !void {
        return switch (e) {
            error.OutOfMemory => e,
            error.TooFast => c.fail(.too_many_requests, "fast"),
            error.Full => c.fail(.service_unavailable, "full"),
            error.NoOne => c.fail(.not_found, "no one"),
            error.BadName => c.fail(.bad_request, "name"),
            error.BadText => c.fail(.bad_request, "text"),
            error.TooLong => c.fail(.bad_request, "long"),
            error.Old => c.fail(.conflict, "old"),
            error.Empty, error.Again => c.fail(.bad_request, "empty"),
        };
    }

    fn fail(c: *Call, status: std.http.Status, why: []const u8) !void {
        return c.json(status, try std.fmt.allocPrint(c.a, "{{\"error\":\"{s}\"}}", .{why}));
    }

    fn json(c: *Call, status: std.http.Status, body: []const u8) !void {
        return c.send(status, "application/json", body);
    }

    fn redirect(c: *Call, to: []const u8) !void {
        c.leaveBody();
        try c.req.respond("", .{ .status = .found, .extra_headers = &.{ .{ .name = "location", .value = to }, .{ .name = "cache-control", .value = "no-store" } } });
    }

    /// A body nobody asked for is read off, so that the answer isn't lost.
    fn leaveBody(c: *Call) void {
        if (!c.read) httpguard.drain(c.req, max_body);
        c.read = true;
    }

    fn send(c: *Call, status: std.http.Status, content_type: []const u8, body: []const u8) !void {
        c.leaveBody();
        try c.req.respond(body, .{ .status = status, .extra_headers = &.{
            .{ .name = "content-type", .value = content_type },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "referrer-policy", .value = "no-referrer" },
            .{ .name = "content-security-policy", .value = "default-src 'self'; media-src 'self' blob: mediastream:; frame-ancestors 'none'; form-action 'none'; base-uri 'none'" },
        } });
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// 16 bytes in hex, as `join` gives them.
fn isSecret(token: []const u8) bool {
    if (token.len != 32) return false;
    for (token) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A query's value, taken as it is (numbers only are ever asked for).
fn param(query: []const u8, name: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, query, '&');
    while (it.next()) |kv| {
        const e = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (eql(kv[0..e], name)) return kv[e + 1 ..];
    }
    return "";
}

fn ownHostOf(site: Site, host: []const u8) bool {
    const name = host[0 .. std.mem.lastIndexOfScalar(u8, host, ':') orelse host.len];
    return std.ascii.eqlIgnoreCase(name, site.host) or std.ascii.eqlIgnoreCase(name, "lantern.home");
}

// ---- tests ----

const t = std.testing;

const Fix = struct {
    n: node_mod.Node,
    s: Server,
    token: [32]u8 = undefined,

    fn init(f: *Fix) !void {
        f.n = .init(t.allocator, t.io);
        f.s = .{ .gpa = t.allocator, .io = t.io, .node = &f.n, .store = null, .site = .{ .host = "10.77.0.1" }, .identity = undefined, .wait_ms = 0 };
        for (&f.token, 0..) |*c, i| c.* = "0123456789abcdef"[i % 16];
        _ = try f.n.join("Anna", &f.token, @splat(1), f.n.time());
    }
    fn deinit(f: *Fix) void {
        f.n.deinit();
        f.s.open.deinit(t.allocator);
    }
    /// What the node answers to these bytes on one connection.
    fn ask(f: *Fix, bytes: []const u8, out: *Io.Writer) void {
        var in: Io.Reader = .fixed(bytes);
        f.s.serve(&in, out, @splat(1), null, null);
    }
    fn answer(f: *Fix, bytes: []const u8, buf: []u8) []const u8 {
        return f.answerOn(null, bytes, buf);
    }
    fn answerOn(f: *Fix, secure: ?tls.Group, bytes: []const u8, buf: []u8) []const u8 {
        var in: Io.Reader = .fixed(bytes);
        var w: Io.Writer = .fixed(buf);
        f.s.serve(&in, &w, @splat(1), secure, null);
        return w.buffered();
    }
};

test "the page's words for everyone are no names, and its longest text is the node's" {
    var n: node_mod.Node = .init(t.allocator, t.io);
    defer n.deinit();
    var words: usize = 0;
    var it = std.mem.splitSequence(u8, words_js, " everyone: \"");
    _ = it.next();
    while (it.next()) |rest| : (words += 1) {
        const word = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        try t.expectError(error.BadName, n.join(word, "s", @splat(1), 1));
    }
    try t.expectEqual(2, words);
    try t.expect(std.mem.indexOf(u8, app_js, std.fmt.comptimePrint("const max_text = {d};", .{node_mod.max_text})) != null);
}

test "requests that make no sense end their own connection and nothing else" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const host = "Host: 10.77.0.1\r\nX-Lantern: 0123456789abcdef0123456789abcdef\r\n";
    const seeds = [_][]const u8{
        "HEAD / HTTP/1.1\r\n" ++ host ++ "Content-Length: 0\r\n\r\n",
        "POST /collect HTTP/1.1\r\nHost: app.example.com\r\nContent-Length: 40\r\n\r\n{\"cut\":",
        "POST /api/say HTTP/1.1\r\n" ++ host ++ "Transfer-Encoding: chunked\r\n\r\nfffffffffffffffe\r\n{}\r\n0\r\n\r\n",
        "POST /collect HTTP/1.1\r\nHost: app.example.com\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\n{}\r\n0\r\n\r\n",
        "GET / HTTP/1.1\r\nX: a\r\x03\r\n0\r\n\r\n",
        "GET /app.js HTTP/1.1\r\n" ++ host ++ "\r\n",
        "POST /api/join HTTP/1.1\r\n" ++ host ++ "Content-Length: 14\r\n\r\n{\"name\":\"Ola\"}GET /api/about HTTP/1.1\r\n" ++ host ++ "\r\n",
        "POST /api/say HTTP/1.1\r\n" ++ host ++ "Content-Length: 24\r\n\r\n{\"to\":0,\"text\":\"h\",\"n\":1}",
        "GET /api/news?after=0&epoch=1&calls=1 HTTP/1.1\r\n" ++ host ++ "\r\nGET /api/me HTTP/1.1\r\n" ++ host ++ "\r\n",
        "POST /api/signal HTTP/1.1\r\n" ++ host ++ "Expect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n5;x\r\n{\"to\"\r\n8\r\n:1,\"a\":1}\r\n0\r\nT: r\r\n\r\n",
    };
    const bits = [_][]const u8{ "\r\n", "\n", "\r", "\n\n", "\r\n\r\n", ":", " ", "\x00", "0", "f", "ffffffffffffffff", "chunked", "Content-Length: 5\r\n", "Transfer-Encoding: chunked\r\n", "HEAD ", "\x03", "\"", "\xff" };
    var prng: std.Random.DefaultPrng = .init(t.random_seed);
    const rnd = prng.random();
    var skip: [4096]u8 = undefined;
    var off: Io.Writer.Discarding = .init(&skip);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    var asked: usize = 0;
    for (seeds) |seed| {
        f.ask(seed, &off.writer);
        // cut off, and each kind of change, at every place
        for (0..seed.len) |at| {
            f.ask(seed[0..at], &off.writer);
            for (0..bits.len + 3) |k| {
                bytes.clearRetainingCapacity();
                try bytes.appendSlice(t.allocator, seed);
                switch (k) {
                    0 => _ = bytes.orderedRemove(at),
                    1 => bytes.items[at] = rnd.int(u8),
                    2 => bytes.items[at] ^= @as(u8, 1) << rnd.int(u3),
                    else => try bytes.insertSlice(t.allocator, at, bits[k - 3]),
                }
                f.ask(bytes.items, &off.writer);
                asked += 1;
            }
        }
    }
    // and several at once
    for (0..10_000) |i| {
        bytes.clearRetainingCapacity();
        try bytes.appendSlice(t.allocator, seeds[i % seeds.len]);
        for (0..rnd.intRangeAtMost(usize, 2, 5)) |_| {
            const at = rnd.uintLessThan(usize, bytes.items.len);
            if (rnd.boolean()) bytes.items[at] = rnd.int(u8) else try bytes.insertSlice(t.allocator, at, bits[rnd.uintLessThan(usize, bits.len)]);
        }
        f.ask(bytes.items, &off.writer);
    }
    try t.expect(asked > 20_000);
    var buf: [4096]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, f.answer("GET /api/me HTTP/1.1\r\n" ++ host ++ "\r\n", &buf), "\"name\":\"Anna\"") != null);
}

test "a request to another host is led to the page, whatever it carries" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{
        "GET /generate_204 HTTP/1.1\r\nHost: app.example.com\r\n\r\n",
        "POST /x HTTP/1.1\r\nHost: app.example.com\r\nContent-Length: 3\r\n\r\nabc",
        "POST /x HTTP/1.1\r\nHost: app.example.com\r\nContent-Length: 300\r\n\r\nabc",
        "POST /x HTTP/1.1\r\nHost: app.example.com\r\nContent-Length: 99999999\r\n\r\nabc",
        "HEAD / HTTP/1.1\r\nHost: app.example.com\r\nContent-Length: 0\r\n\r\n",
    }) |b| {
        const got = f.answer(b, &buf);
        try t.expect(std.mem.startsWith(u8, got, "HTTP/1.1 302 ") and std.mem.indexOf(u8, got, "location: http://10.77.0.1/\r\n") != null);
    }
}

test "a secret from the plain page is changed on https, and only there" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const Asked = struct {
        fn renew(fix: *Fix, secure: ?tls.Group, old: []const u8, new: []const u8, buf: []u8) ![]const u8 {
            var bytes: [512]u8 = undefined;
            var body: [128]u8 = undefined;
            return fix.answerOn(secure, post(&bytes, "renew", old, try std.fmt.bufPrint(&body, "{{\"token\":\"{s}\"}}", .{new})), buf);
        }
    };
    var buf: [4096]u8 = undefined;
    const new = "ffffffffffffffffffffffffffffffff";
    const status = struct {
        fn of(got: []const u8) []const u8 {
            return got[0..@min(got.len, 12)];
        }
    }.of;
    try t.expectEqualStrings("HTTP/1.1 403", status(try Asked.renew(&f, null, &f.token, new, &buf)));
    for ([_][]const u8{ "", "f", new ++ "f", "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF", "fffffffffffffffg" ++ "fffffffffffffff" }) |bad|
        try t.expectEqualStrings("HTTP/1.1 400", status(try Asked.renew(&f, .X25519, &f.token, bad, &buf)));
    try t.expect(f.n.nameOf(&f.token) != null);
    // (and once more, as after an answer that got lost)
    for (0..2) |_| {
        const got = try Asked.renew(&f, .X25519MLKEM768, &f.token, new, &buf);
        try t.expectEqualStrings("HTTP/1.1 200", status(got));
        try t.expect(std.mem.indexOf(u8, got, "\"name\":\"Anna\"") != null);
    }
    try t.expect(f.n.nameOf(&f.token) == null and f.n.nameOf(new) != null);
    try t.expectEqualStrings("HTTP/1.1 401", status(try Asked.renew(&f, .X25519, &f.token, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", &buf)));
}

/// A phone that takes its answer slowly: whoever is held up meanwhile is
/// counted.
const Slow = struct {
    st: *Store,
    w: Io.Writer,
    buf: [32]u8 = undefined,
    waits: usize = 0,
    got: usize = 0,

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const s: *Slow = @alignCast(@fieldParentPtr("w", io_w));
        for ([_]*Io.Mutex{ &s.st.mutex, &s.st.node.mutex }) |m| {
            if (m.tryLock()) m.unlock(t.io) else s.waits += 1;
        }
        s.got += io_w.end;
        io_w.end = 0;
        const n = Io.Writer.countSplat(data, splat);
        s.got += n;
        return n;
    }
};

const Kept = struct {
    f: Fix,
    tmp: t.TmpDir,
    st: Store,

    fn init(k: *Kept) !void {
        try k.f.init();
        k.tmp = t.tmpDir(.{});
        const path = try k.tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(path);
        k.st = try .open(t.allocator, t.io, path, &k.f.n);
        k.f.s.store = &k.st;
    }
    fn deinit(k: *Kept) void {
        k.st.close();
        k.tmp.cleanup();
        k.f.deinit();
    }
};

/// A request to the node with `token` as the phone's secret.
fn post(buf: []u8, what: []const u8, token: []const u8, body: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "POST /api/{s} HTTP/1.1\r\nHost: 10.77.0.1\r\nX-Lantern: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ what, token, body.len, body }) catch unreachable;
}

test "who takes an answer slowly, or never, holds up nobody" {
    var k: Kept = undefined;
    try k.init();
    defer k.deinit();
    const new = "ffffffffffffffffffffffffffffffff";
    const old: []const u8 = &k.f.token;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "join", "", "{\"name\":\"Ola\"}" },
        .{ "join", "", "{\"name\":\"\"}" },
        .{ "say", old, "{\"to\":0,\"text\":\"hello\"}" },
        .{ "say", old, "{\"to\":0,\"text\":\"\"}" },
        .{ "say", old, "{\"to\":99,\"text\":\"hello\"}" },
        .{ "state", old, "{\"state\":\"help\",\"ago\":120000}" },
        .{ "ask", old, "{}" },
        .{ "state", old, "{\"state\":\"ok\",\"ago\":60000}" },
        .{ "signal", old, "{\"to\":2,\"data\":\"x\"}" },
        .{ "renew", "nobody's", "{\"token\":\"" ++ new ++ "\"}" },
        .{ "renew", old, "{\"token\":\"" ++ new ++ "\"}" },
        .{ "renew", old, "{\"token\":\"" ++ new ++ "\"}" },
        .{ "say", old, "{\"to\":0,\"text\":\"hello\"}" },
    }) |r| {
        var bytes: [512]u8 = undefined;
        var in: Io.Reader = .fixed(post(&bytes, r[0], r[1], r[2]));
        var slow: Slow = .{ .st = &k.st, .w = undefined };
        slow.w = .{ .vtable = &.{ .drain = Slow.drain }, .buffer = &slow.buf };
        k.f.s.serve(&in, &slow.w, @splat(1), .X25519, null);
        try t.expect(slow.got > 50);
        try t.expectEqual(0, slow.waits);
    }
}

test "a new secret that can't be written down isn't taken for one" {
    var k: Kept = undefined;
    try k.init();
    defer k.deinit();
    const new = "ffffffffffffffffffffffffffffffff";
    var bytes: [512]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const ask = post(&bytes, "renew", &k.f.token, "{\"token\":\"" ++ new ++ "\"}");
    // a file that can't be written to, as on a full disk
    const good = k.st.file;
    k.st.file = try k.st.dir.openFile(t.io, "kept.jsonl", .{ .mode = .read_only });
    const refused = k.f.answerOn(.X25519, ask, &buf);
    try t.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 503") and std.mem.indexOf(u8, refused, "\"kept\"") != null);
    try t.expect(k.f.n.nameOf(&k.f.token) != null and k.f.n.nameOf(new) == null);
    k.st.file.close(t.io);
    k.st.file = good;
    // room again: what is in the file is what was answered
    try t.expect(std.mem.startsWith(u8, k.f.answerOn(.X25519, ask, &buf), "HTTP/1.1 200"));
    var again: node_mod.Node = .init(t.allocator, t.io);
    defer again.deinit();
    const path = try k.tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var st = try Store.open(t.allocator, t.io, path, &again);
    defer st.close();
    try t.expect(again.nameOf(new) != null and again.nameOf(&k.f.token) == null);
}

test "an old I'm OK that ends a call for help is told that it answers nothing" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var bytes: [512]u8 = undefined;
    var buf: [4096]u8 = undefined;
    for ([_][3][]const u8{
        .{ "state", "{\"state\":\"help\",\"ago\":120000}", "{\"ok\":true}" },
        .{ "ask", "{}", "{\"ok\":true}" },
        .{ "state", "{\"state\":\"ok\",\"ago\":60000}", "{\"ok\":true,\"old\":true}" },
        .{ "state", "{\"state\":\"ok\",\"ago\":60000}", "{\"error\":\"old\"}" },
        .{ "state", "{\"state\":\"ok\",\"ago\":0}", "{\"ok\":true}" },
        .{ "state", "{\"state\":\"none\"}", "{\"ok\":true}" },
    }) |r| try t.expect(std.mem.endsWith(u8, f.answer(post(&bytes, r[0], &f.token, r[1]), &buf), r[2]));
}

test "a call for help the disk had no room for is written by the next tap" {
    var k: Kept = undefined;
    try k.init();
    defer k.deinit();
    var bytes: [512]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const tap = post(&bytes, "state", &k.f.token, "{\"state\":\"help\"}");
    const good = k.st.file;
    k.st.file = try k.st.dir.openFile(t.io, "kept.jsonl", .{ .mode = .read_only });
    // (the others see it all the same)
    try t.expect(std.mem.startsWith(u8, k.f.answer(tap, &buf), "HTTP/1.1 200"));
    // (that was a while ago)
    k.f.n.people.items[0].state_ms -= 5000;
    const called = k.f.n.people.items[0].state_ms;
    k.st.file.close(t.io);
    k.st.file = good;
    var ends: [3]u64 = undefined;
    for (&ends) |*e| {
        e.* = k.st.end;
        _ = k.f.answer(tap, &buf);
    }
    // once, and as the call it was
    try t.expect(ends[1] > ends[0] and ends[2] == ends[1] and k.st.end == ends[1]);
    var again: node_mod.Node = .init(t.allocator, t.io);
    defer again.deinit();
    const path = try k.tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var st = try Store.open(t.allocator, t.io, path, &again);
    defer st.close();
    const p = again.people.items[0];
    try t.expect(p.state == .help and p.state_ms == called);
}

test "news that waited with a secret that was changed meanwhile isn't told" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    f.s.wait_ms = 10_000;
    const id = f.n.people.items[0].id;
    const Asks = struct {
        fn run(fix: *Fix, seq: u64, buf: []u8, len: *usize) void {
            var bytes: [512]u8 = undefined;
            const req = std.fmt.bufPrint(&bytes, "GET /api/news?after={d}&epoch={d} HTTP/1.1\r\nHost: 10.77.0.1\r\nX-Lantern: {s}\r\n\r\n", .{ seq, fix.n.epoch, &fix.token }) catch unreachable;
            len.* = fix.answer(req, buf).len;
        }
    };
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    const th = try std.Thread.spawn(.{}, Asks.run, .{ &f, f.n.seq, &buf, &len });
    try t.io.sleep(.fromMilliseconds(200), .awake);
    const now = f.n.time();
    _ = try f.n.renew(&f.token, "ffffffffffffffffffffffffffffffff", now);
    _ = try f.n.say(id, node_mod.everyone, "not for who overheard", 0, now);
    th.join();
    try t.expect(std.mem.startsWith(u8, buf[0..len], "HTTP/1.1 401") and std.mem.indexOf(u8, buf[0..len], "overheard") == null);
}

test "what comes in is given the node's own time, whatever the clock says" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    // (as after its clock was set an hour ahead)
    f.n.clock_ms -= 3_600_000;
    const now = f.n.time();
    var bytes: [512]u8 = undefined;
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{ "say", "ask" }) |what| try t.expect(std.mem.startsWith(u8, f.answer(post(&bytes, what, &f.token, "{\"text\":\"x\"}"), &buf), "HTTP/1.1 200"));
    for ([_]i64{ f.n.messages.items[0].at_ms, f.n.asked_ms }) |at| try t.expect(at >= now and at < now + 60_000);
    // and the page is told that time
    const got = f.answer(try std.fmt.bufPrint(&bytes, "GET /api/news?after=0 HTTP/1.1\r\nHost: 10.77.0.1\r\nX-Lantern: {s}\r\n\r\n", .{&f.token}), &buf);
    const from = std.mem.indexOf(u8, got, "\"now\":").? + 6;
    const at = try std.fmt.parseInt(i64, got[from..std.mem.indexOfScalarPos(u8, got, from, ',').?], 10);
    try t.expect(at >= now and at < now + 60_000);
}

test "a connection that was to be closed after its answer is" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var buf: [4096]u8 = undefined;
    const one = "POST /api/join HTTP/1.1\r\nHost: 10.77.0.1\r\nConnection: close\r\nContent-Length: 14\r\n\r\n{\"name\":\"Ola\"}";
    const got = f.answer(one ++ "GET /api/about HTTP/1.1\r\nHost: 10.77.0.1\r\n\r\n", &buf);
    try t.expectEqual(1, std.mem.count(u8, got, "HTTP/1.1 200"));
    try t.expect(std.mem.indexOf(u8, got, "connection: close\r\n") != null);
}

test "the node answers over https, with post-quantum keys, more than once" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    f.s.identity = try .generate(t.io);
    var l: sock.Listener = try .openOn(try Io.net.IpAddress.parse("127.0.0.1", 0));
    defer l.close();
    const th = try std.Thread.spawn(.{}, Server.run, .{ &f.s, l, true });
    defer {
        f.s.stop();
        th.join();
    }
    const max = std.crypto.tls.max_ciphertext_record_len;
    const stream = try (try Io.net.IpAddress.parse("127.0.0.1", l.port)).connect(t.io, .{ .mode = .stream });
    defer stream.close(t.io);
    var bufs: [4][max]u8 = undefined;
    var r = stream.reader(t.io, &bufs[0]);
    var w = stream.writer(t.io, &bufs[1]);
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    t.io.random(&entropy);
    var client: std.crypto.tls.Client = try .init(&r.interface, &w.interface, .{
        .host = .{ .explicit = "lantern.home" },
        .ca = .self_signed,
        .write_buffer = &bufs[2],
        .read_buffer = &bufs[3],
        .entropy = &entropy,
        .realtime_now = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s },
    });
    for (0..2) |_| {
        try client.writer.writeAll("GET /api/about HTTP/1.1\r\nHost: 10.77.0.1\r\n\r\n");
        try client.writer.flush();
        try w.interface.flush();
        try t.expectEqualStrings("HTTP/1.1 200 OK\r\n", try client.reader.takeDelimiterInclusive('\n'));
        var len: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try client.reader.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length: ")) len = try std.fmt.parseInt(usize, line[16..], 10);
        }
        const body = try client.reader.take(len);
        try t.expect(std.mem.indexOf(u8, body, "\"secure\":true,\"keys\":\"X25519MLKEM768\"") != null);
    }
}

test "an address has only so many connections, and gets them back" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    for (0..max_connections_one) |_| try t.expect(f.s.enter(@splat(1), false, 1));
    try t.expect(!f.s.enter(@splat(1), false, 1));
    try t.expect(f.s.enter(@splat(2), false, 1));
    f.s.leave(@splat(1));
    try t.expect(f.s.enter(@splat(1), false, 1));
    for (0..max_connections_one) |_| f.s.leave(@splat(1));
    f.s.leave(@splat(2));
    try t.expectEqual(0, f.s.open.count());
    try t.expectEqual(0, f.s.active.load(.acquire));
}

test "an address has only so many handshakes, and the others don't wait for it" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const now = f.s.awake();
    for (0..max_hellos) |_| {
        try t.expect(f.s.enter(@splat(1), true, now));
        f.s.leave(@splat(1));
    }
    // closed again, they are still counted
    try t.expect(!f.s.enter(@splat(1), true, now));
    try t.expect(f.s.enter(@splat(1), false, now));
    f.s.leave(@splat(1));
    try t.expect(f.s.enter(@splat(2), true, now));
    f.s.leave(@splat(2));
    try t.expect(f.s.enter(@splat(1), true, now + hello_ms));
    f.s.leave(@splat(1));
    try t.expect(!f.s.enter(@splat(1), true, now + hello_ms));
    // and forgotten when they are paid for
    const later = now + (max_hellos + 1) * hello_ms;
    for (0..2 * max_connections) |i| {
        var from: node_mod.From = @splat(9);
        std.mem.writeInt(u32, from[0..4], @intCast(i), .big);
        try t.expect(f.s.enter(from, true, later));
        f.s.leave(from);
        if (i == max_connections) try t.expect(f.s.open.get(@splat(1)) == null);
    }
}

test "a node for https alone reads and writes nothing over the plain page" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    f.s.site.only_https = true;
    var bytes: [512]u8 = undefined;
    var buf: [16 * 1024]u8 = undefined;
    for ([_][]const u8{ "join", "say", "state", "ask", "signal", "renew" }) |what| {
        const asked = post(&bytes, what, &f.token, "{\"name\":\"Ola\",\"to\":0,\"text\":\"x\",\"state\":\"ok\"}");
        try t.expect(std.mem.startsWith(u8, f.answer(asked, &buf), "HTTP/1.1 403"));
    }
    var one: [256]u8 = undefined;
    for ([_][]const u8{ "news?after=0", "me" }) |what| {
        const asked = try std.fmt.bufPrint(&one, "GET /api/{s} HTTP/1.1\r\nHost: 10.77.0.1\r\nX-Lantern: {s}\r\n\r\n", .{ what, &f.token });
        try t.expect(std.mem.startsWith(u8, f.answer(asked, &buf), "HTTP/1.1 403"));
        try t.expect(!std.mem.startsWith(u8, f.answerOn(.X25519, asked, &buf), "HTTP/1.1 403"));
    }
    try t.expectEqual(1, f.n.people.items.len);
    try t.expectEqual(0, f.n.messages.items.len);
    // but it says so, and the page and its way on are there
    try t.expect(std.mem.indexOf(u8, f.answer("GET /api/about HTTP/1.1\r\nHost: 10.77.0.1\r\n\r\n", &buf), "\"only_https\":true") != null);
    var page: [64 * 1024]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, f.answer("GET / HTTP/1.1\r\nHost: 10.77.0.1\r\n\r\n", &page), "HTTP/1.1 200"));
}
