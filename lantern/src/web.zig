//! The node's pages and calls for the phones: plain http for everyone, and
//! https for calls. One thread a connection; a phone waits for news with a
//! request that is answered when there is some.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");
const Store = @import("store.zig").Store;
const sock = @import("sock.zig");
const tls = @import("tls.zig");

const index_html = @embedFile("page/index.html");
const style_css = @embedFile("page/style.css");
const app_js = @embedFile("page/app.js");
const words_js = @embedFile("page/words.js");

/// How long a phone's question for news waits for some.
const wait_ms = 25_000;
const idle_ms = 60_000;
const max_body = 32 * 1024;
/// Two a phone: its question for news, and what it posts meanwhile.
const max_connections = 2 * node_mod.max_people + 50;

pub const Site = struct {
    title: []const u8 = "Lantern",
    /// The address phones reach it by, and the ports as they see them.
    host: []const u8,
    http: u16 = 80,
    https: u16 = 443,
    /// The Wi-Fi's name and password, for the sign; "": not said.
    wifi: []const u8 = "",
    password: []const u8 = "",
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

    /// Takes connections until `stopping`.
    pub fn run(s: *Server, l: sock.Listener, secure: bool) void {
        while (!s.stopping.load(.acquire)) {
            const h = (l.acceptWithin(s.io, 1000, &s.stopping) catch {
                s.io.sleep(.fromMilliseconds(100), .awake) catch {};
                continue;
            }) orelse continue;
            if (s.active.load(.acquire) >= max_connections) {
                sock.closeHandle(h);
                continue;
            }
            _ = s.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{ .stack_size = 1 << 20 }, connection, .{ s, h, secure }) catch {
                _ = s.active.fetchSub(1, .acq_rel);
                sock.closeHandle(h);
                continue;
            };
            th.detach();
        }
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

    fn connection(s: *Server, h: sock.Handle, secure: bool) void {
        defer {
            sock.closeHandle(h);
            _ = s.active.fetchSub(1, .acq_rel);
        }
        const w = s.gpa.create(Wires) catch return;
        defer s.gpa.destroy(w);
        w.sk.init(s.io, h, &w.rbuf, &w.wbuf, if (secure) 10_000 else idle_ms);
        w.sk.stop = &s.stopping;
        var in = &w.sk.reader;
        var out = &w.sk.writer;
        if (secure) {
            // (a phone that doesn't know the certificate goes away here)
            w.tc.accept(s.io, in, out, &s.identity, &w.plain_in, &w.plain_out) catch return;
            in = &w.tc.reader;
            out = &w.tc.writer;
            w.sk.idle_ms = idle_ms;
        }
        var http = std.http.Server.init(in, out);
        while (!s.stopping.load(.acquire)) {
            var req = http.receiveHead() catch return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            var c: Call = .{ .s = s, .a = arena.allocator(), .req = &req, .secure = secure, .handle = h };
            c.answer() catch return;
        }
    }
};

const Call = struct {
    s: *Server,
    a: Allocator,
    req: *std.http.Server.Request,
    secure: bool,
    handle: sock.Handle,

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
        const now = Io.Clock.real.now(s.io).toMilliseconds();
        if (eql(what, "about")) {
            var o: std.ArrayList(u8) = .empty;
            try o.appendSlice(c.a, "{\"title\":");
            try node_mod.jsonString(&o, c.a, s.site.title);
            try o.print(c.a, ",\"secure\":{},\"http\":\"{s}\",\"https\":\"{s}\",\"here\":{d},\"wifi\":", .{ c.secure, try s.address(c.a, false), try s.address(c.a, true), s.node.count() });
            try node_mod.jsonString(&o, c.a, s.site.wifi);
            // the password only to who is on the Wi-Fi already, for the sign
            try o.appendSlice(c.a, ",\"password\":");
            try node_mod.jsonString(&o, c.a, s.site.password);
            try o.append(c.a, '}');
            return c.json(.ok, o.items);
        }
        if (eql(what, "news")) {
            const calls = param(query, "calls");
            const id = s.node.who(token, now, if (calls.len > 0) eql(calls, "1") else null) orelse return c.fail(.unauthorized, "who");
            var after = std.fmt.parseInt(u64, param(query, "after"), 10) catch 0;
            if ((std.fmt.parseInt(u32, param(query, "epoch"), 10) catch 0) != s.node.epoch) after = 0;
            var looked: u64 = std.math.maxInt(u64);
            const end = now + wait_ms;
            while (true) {
                const newest = s.node.newest.load(.acquire);
                const at = Io.Clock.real.now(s.io).toMilliseconds();
                if (newest != looked) {
                    looked = newest;
                    if (try s.node.news(c.a, id, after, at)) |body| return c.json(.ok, body);
                }
                // (a clock set right meanwhile ends the wait, no harm done)
                if (at >= end or at < now or s.stopping.load(.acquire)) return c.send(.no_content, "application/json", "");
                if (sock.ended(c.handle)) return error.Gone;
                try s.io.sleep(.fromMilliseconds(60), .awake);
            }
        }
        if (method != .POST) return c.fail(.method_not_allowed, "post");
        const len = c.req.head.content_length orelse return c.fail(.length_required, "length");
        if (len > max_body) return c.fail(.payload_too_large, "long");
        var buf: [4096]u8 = undefined;
        const body = try (try c.req.readerExpectContinue(&buf)).allocRemaining(c.a, .limited(max_body + 1));
        const In = struct { name: []const u8 = "", to: u32 = 0, text: []const u8 = "", n: u64 = 0, state: node_mod.State = .none, data: []const u8 = "" };
        const v = std.json.parseFromSliceLeaky(In, c.a, body, .{ .ignore_unknown_fields = true }) catch return c.fail(.bad_request, "json");

        if (eql(what, "join")) {
            var raw: [16]u8 = undefined;
            s.io.random(&raw);
            const secret = try std.fmt.allocPrint(c.a, "{x}", .{&raw});
            const p = s.node.join(v.name, secret, now) catch |e| return c.refuse(e);
            if (s.store) |st| st.person(c.a, p.id, p.name, secret) catch {};
            var o: std.ArrayList(u8) = .empty;
            try o.print(c.a, "{{\"id\":{d},\"token\":\"{s}\",\"name\":", .{ p.id, secret });
            try node_mod.jsonString(&o, c.a, p.name);
            try o.append(c.a, '}');
            return c.json(.ok, o.items);
        }
        const id = s.node.who(token, now, null) orelse return c.fail(.unauthorized, "who");
        if (eql(what, "say")) {
            const m = s.node.say(id, v.to, v.text, v.n, now) catch |e| return if (e == error.Again) c.json(.ok, "{\"ok\":true}") else c.refuse(e);
            if (s.store) |st| {
                // (its text belongs to the node: written before another push it out)
                var line = m;
                line.text = std.mem.trim(u8, v.text, " \t\r\n");
                st.message(c.a, line) catch {};
            }
        } else if (eql(what, "state")) {
            s.node.setState(id, v.state, now) catch |e| return c.refuse(e);
        } else if (eql(what, "ask")) {
            s.node.askAll(id, now) catch |e| return c.refuse(e);
        } else if (eql(what, "signal")) {
            s.node.signal(id, v.to, v.data, now) catch |e| return c.refuse(e);
        } else return c.fail(.not_found, "what");
        return c.json(.ok, "{\"ok\":true}");
    }

    fn refuse(c: *Call, e: node_mod.Error) !void {
        return switch (e) {
            error.OutOfMemory => e,
            error.TooFast => c.fail(.too_many_requests, "fast"),
            error.Full => c.fail(.service_unavailable, "full"),
            error.NoOne => c.fail(.not_found, "no one"),
            error.BadName => c.fail(.bad_request, "name"),
            error.TooLong => c.fail(.bad_request, "long"),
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
        try c.req.respond("", .{ .status = .found, .extra_headers = &.{ .{ .name = "location", .value = to }, .{ .name = "cache-control", .value = "no-store" } } });
    }

    fn send(c: *Call, status: std.http.Status, content_type: []const u8, body: []const u8) !void {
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
