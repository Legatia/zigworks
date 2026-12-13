//! A sandbox's door to the network: a forward proxy for one sandboxed
//! process, outside its box (environments.ini `network = hosts`, and the
//! sandbox yt-dlp and gallery-dl run in). The box itself has no route
//! out; its programs are told to use the door (HTTP_PROXY, HTTPS_PROXY)
//! and one that ignores that connects nowhere.
//!
//! The door takes `CONNECT host:port` (https, and anything else in a
//! tunnel) and plain http requests in absolute form (`GET http://host/x`).
//! It lets through a host its list names, to an address that is not this
//! machine's; it refuses the rest with 403 and the reason in words. Each
//! connection is a log line, with the run whose box it came from: a door
//! is one box's, so where a connection came in says whose it is.
//!
//! macOS: the door listens on 127.0.0.1 at a free port, the one port of
//! this machine the box's profile allows. Linux: the box has a network of
//! its own, so the door listens on a unix socket that is bound into it, and
//! `harness net-relay` inside passes 127.0.0.1:3128 there to that socket
//! (`relayMain`). A door also passes this machine's own ports into a Linux
//! box that way (`forwards`: harness's MCP proxy, for a sandboxed worker).
//! Windows: the box reaches no listener of this machine, so the door
//! listens on 127.0.0.1 and a named pipe only the box may open leads to
//! it (pipedoor.zig); `harness net-relay` inside passes a free port of
//! 127.0.0.1 there to the pipe, and tells the program that port.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;
const sock = @import("sock.zig");
const log_mod = @import("log.zig");
const pipedoor = @import("pipedoor.zig");

const is_windows = builtin.os.tag == .windows;

/// Where a Linux box's programs find the door, inside the box.
pub const inside_port: u16 = 3128;

/// `harness net-relay PORT=SOCKET... -- PROGRAM ARGS...` (`relayMain`).
pub const relay_arg = "net-relay";

// ---- what a list allows ----

/// One `hosts =` entry: `name`, `*.name` (the names below it, not it), an
/// address (`[v6]` in brackets), or `*` (any outside host; harness's own
/// media sandbox, never environments.ini); with `:port` or not.
pub const Entry = struct {
    /// The name or address, without `*.` and brackets; "" for `*`.
    host: []const u8,
    below: bool = false,
    any: bool = false,
    /// null: 443 and 80 (`*`: any port).
    port: ?u16 = null,

    pub fn parse(text: []const u8) ?Entry {
        if (text.len == 0 or text.len > 300) return null;
        var rest = text;
        var port: ?u16 = null;
        if (rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
            const inner = rest[1..close];
            _ = net.Ip6Address.parse(inner, 0) catch return null;
            const after = rest[close + 1 ..];
            if (after.len > 0) {
                if (after[0] != ':') return null;
                port = parsePort(after[1..]) orelse return null;
            }
            return .{ .host = inner, .port = port };
        }
        if (std.mem.lastIndexOfScalar(u8, rest, ':')) |c| {
            port = parsePort(rest[c + 1 ..]) orelse return null;
            rest = rest[0..c];
        }
        if (std.mem.eql(u8, rest, "*")) return .{ .host = "", .any = true, .port = port };
        var below = false;
        if (std.mem.startsWith(u8, rest, "*.")) {
            below = true;
            rest = rest[2..];
        }
        if (std.mem.endsWith(u8, rest, ".")) rest = rest[0 .. rest.len - 1];
        if (!validName(rest)) return null;
        return .{ .host = rest, .below = below, .port = port };
    }

    /// Whether a connection to `host` (as a request names it) at `port`
    /// is this entry's.
    pub fn allows(e: Entry, host_in: []const u8, port: u16) bool {
        if (e.port) |p| {
            if (p != port) return false;
        } else if (!e.any and port != 443 and port != 80) return false;
        if (e.any) return true;
        const host = if (std.mem.endsWith(u8, host_in, ".")) host_in[0 .. host_in.len - 1] else host_in;
        // two addresses: the same bytes, however each was written
        if (net.IpAddress.parse(e.host, 0)) |want| {
            const got = net.IpAddress.parse(host, 0) catch return false;
            return sameAddress(want, got);
        } else |_| {}
        if (e.below) return host.len > e.host.len + 1 and host[host.len - e.host.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - e.host.len ..], e.host);
        return std.ascii.eqlIgnoreCase(host, e.host);
    }
};

fn parsePort(text: []const u8) ?u16 {
    const p = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (p == 0) null else p;
}

/// A host name: labels of letters, digits, `-` and `_`, 1 to 63 each, up
/// to 253 in all (an IPv4 address is one).
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn sameAddress(a: net.IpAddress, b: net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| b == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes),
        .ip6 => |x| b == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes),
    };
}

/// The entry of `list` that lets `host` at `port` through, if any.
pub fn decide(list: []const Entry, host: []const u8, port: u16) ?Entry {
    for (list) |e| if (e.allows(host, port)) return e;
    return null;
}

/// What an address is, for the door: an outside host's, or one a sandbox
/// never reaches through it.
pub const Reach = enum {
    outside,
    /// On the local network (10/8, 172.16/12, 192.168/16, 100.64/10,
    /// fc00::/7): reached when a listed name leads there, never for `*`.
    local_network,
    /// This machine (127/8, 0/8, ::1, ::).
    this_machine,
    /// Link-local (169.254/16, the cloud metadata address among them;
    /// fe80::/10).
    link_local,
    /// Multicast and broadcast.
    multicast,

    pub fn words(r: Reach) []const u8 {
        return switch (r) {
            .outside => "an outside host",
            .local_network => "the local network",
            .this_machine => "this machine",
            .link_local => "a link-local address",
            .multicast => "a multicast address",
        };
    }
};

pub fn classify(ip: net.IpAddress) Reach {
    return switch (ip) {
        .ip4 => |a| classify4(a.bytes),
        .ip6 => |a| blk: {
            const b = a.bytes;
            // ::ffff:a.b.c.d is an IPv4 address
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) break :blk classify4(b[12..16].*);
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) break :blk .this_machine;
            if (b[0] == 0xfe and b[1] & 0xc0 == 0x80) break :blk .link_local;
            if (b[0] == 0xff) break :blk .multicast;
            if (b[0] & 0xfe == 0xfc) break :blk .local_network;
            break :blk .outside;
        },
    };
}

fn classify4(b: [4]u8) Reach {
    if (b[0] == 127 or b[0] == 0) return .this_machine;
    if (b[0] == 169 and b[1] == 254) return .link_local;
    if (b[0] >= 224) return .multicast;
    if (b[0] == 10 or (b[0] == 172 and b[1] & 0xf0 == 16) or (b[0] == 192 and b[1] == 168) or (b[0] == 100 and b[1] & 0xc0 == 64)) return .local_network;
    return .outside;
}

// ---- the door ----

pub const Options = struct {
    /// What it lets through (`Entry.parse` each); empty: no proxy, only
    /// `forwards`.
    hosts: []const []const u8 = &.{},
    /// The environment's name, for refusals and the log.
    env: []const u8 = "",
    /// The run whose box this is ("run 41", "job 3", "mcp weather",
    /// "download"), and its id in the log.
    run: []const u8 = "",
    rid: u64 = 0,
    private: bool = false,
    /// Where each connection is a line; null: nowhere (tests).
    log: ?*log_mod.Log = null,
    /// "": the proxy listens on 127.0.0.1 at a free port. Else a folder
    /// made for the door (and removed with it) where it listens on unix
    /// sockets (Linux: bound into the box).
    unix_dir: []const u8 = "",
    /// This machine's ports the box reaches through the door, a unix
    /// socket each (Linux); needs `unix_dir`.
    forwards: []const u16 = &.{},
    /// Windows: the SID (as text) of the AppContainer the door is for;
    /// a pipe only it may open then leads to the proxy (`pipeName`).
    pipe_sid: []const u8 = "",
    /// Tests: this machine's addresses are reached too.
    this_machine: bool = false,
};

/// One connection the door decided, as tests look at it.
pub const Seen = struct {
    host: [64]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,
    allowed: bool = false,

    pub fn name(s: *const Seen) []const u8 {
        return s.host[0..s.host_len];
    }
};

pub const Door = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena_state: std.heap.ArenaAllocator,
    o: Options,
    entries: []const Entry = &.{},
    /// The proxy's listener (TCP: its port; unix: `proxy_path`).
    proxy: ?sock.Listener = null,
    proxy_path: []const u8 = "",
    fwds: []Fwd = &.{},
    /// Windows: the pipe that leads to the proxy, and its name.
    pipe: ?*pipedoor.Server = null,
    pipe_name: []const u8 = "",
    accept_threads: std.ArrayList(std.Thread) = .empty,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    /// Its connections' sockets, shut at `close`.
    live: std.ArrayList(sock.Handle) = .empty,
    /// Connection threads running.
    active: std.atomic.Value(u32) = .init(0),
    seen_list: [32]Seen = undefined,
    seen_n: usize = 0,

    pub const Fwd = struct { port: u16, path: []const u8, l: sock.Listener };

    pub fn open(gpa: std.mem.Allocator, io: Io, o: Options) !*Door {
        const d = try gpa.create(Door);
        d.* = .{ .gpa = gpa, .io = io, .arena_state = .init(gpa), .o = o };
        errdefer {
            d.stopping.store(true, .release);
            for (d.accept_threads.items) |th| th.join();
            d.accept_threads.deinit(gpa);
            if (d.pipe) |p| p.close();
            d.closeListeners();
            d.arena_state.deinit();
            gpa.destroy(d);
        }
        const a = d.arena_state.allocator();
        // its own copies: the caller's may go before it does
        d.o.env = try a.dupe(u8, o.env);
        d.o.run = try a.dupe(u8, o.run);
        d.o.unix_dir = try a.dupe(u8, o.unix_dir);
        const entries = try a.alloc(Entry, o.hosts.len);
        for (o.hosts, entries) |h, *e| e.* = Entry.parse(try a.dupe(u8, h)) orelse return error.BadHosts;
        d.entries = entries;
        if (o.unix_dir.len > 0) try Io.Dir.cwd().createDir(io, o.unix_dir, if (is_windows) .default_dir else .fromMode(0o700));
        if (o.hosts.len > 0) {
            if (o.unix_dir.len > 0) {
                d.proxy_path = try std.fs.path.join(a, &.{ o.unix_dir, "p" });
                d.proxy = try sock.listenUnix(d.proxy_path);
            } else d.proxy = try sock.Listener.open(0);
            try d.accept_threads.append(gpa, try std.Thread.spawn(.{}, acceptLoop, .{ d, d.proxy.?, @as(u16, 0) }));
            if (is_windows and o.pipe_sid.len > 0) {
                var nb: [64]u8 = undefined;
                d.pipe_name = try a.dupe(u8, pipedoor.newName(io, &nb));
                d.pipe = try pipedoor.Server.open(gpa, io, d.pipe_name, o.pipe_sid, d.proxy.?.port);
            }
        }
        if (o.forwards.len > 0 and o.unix_dir.len == 0) return error.ForwardsNeedUnix;
        d.fwds = try a.alloc(Fwd, o.forwards.len);
        for (o.forwards, d.fwds, 0..) |port, *f, i| {
            const path = try std.fmt.allocPrint(a, "{s}/f{d}", .{ o.unix_dir, port });
            f.* = .{ .port = port, .path = path, .l = sock.listenUnix(path) catch |e| {
                d.fwds = d.fwds[0..i];
                return e;
            } };
            try d.accept_threads.append(gpa, try std.Thread.spawn(.{}, acceptLoop, .{ d, f.l, port }));
        }
        return d;
    }

    /// The proxy's port on 127.0.0.1 (0 on unix sockets, or with no list).
    pub fn tcpPort(d: *const Door) u16 {
        return if (d.proxy) |l| l.port else 0;
    }

    /// Stops listening, ends its connections and waits for them.
    pub fn close(d: *Door) void {
        // first: what comes through the pipe is the proxy's to end
        if (d.pipe) |p| p.close();
        d.stopping.store(true, .release);
        for (d.accept_threads.items) |th| th.join();
        d.accept_threads.deinit(d.gpa);
        {
            d.mutex.lockUncancelable(d.io);
            defer d.mutex.unlock(d.io);
            for (d.live.items) |h| sock.shutdown(h);
        }
        while (d.active.load(.acquire) > 0) d.io.sleep(.fromMilliseconds(5), .awake) catch {};
        d.live.deinit(d.gpa);
        d.closeListeners();
        d.arena_state.deinit();
        d.gpa.destroy(d);
    }

    fn closeListeners(d: *Door) void {
        if (d.proxy) |l| l.close();
        for (d.fwds) |f| f.l.close();
        if (d.o.unix_dir.len > 0) Io.Dir.cwd().deleteTree(d.io, d.o.unix_dir) catch {};
    }

    /// Whether a connection to `host` was seen, let through or not.
    pub fn saw(d: *Door, host: []const u8, allowed: bool) bool {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        for (d.seen_list[0..@min(d.seen_n, d.seen_list.len)]) |*s| if (s.allowed == allowed and std.mem.eql(u8, s.name(), host)) return true;
        return false;
    }

    fn acceptLoop(d: *Door, l: sock.Listener, fwd_port: u16) void {
        while (!d.stopping.load(.acquire)) {
            const h = (l.acceptWithin(d.io, 500, &d.stopping) catch return) orelse continue;
            if (!d.remember(h)) {
                sock.closeHandle(h);
                continue;
            }
            _ = d.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ d, h, fwd_port }) catch {
                d.forget(h);
                sock.closeHandle(h);
                _ = d.active.fetchSub(1, .acq_rel);
                continue;
            };
            th.detach();
        }
    }

    fn remember(d: *Door, h: sock.Handle) bool {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        if (d.stopping.load(.acquire)) return false;
        d.live.append(d.gpa, h) catch return false;
        return true;
    }

    fn forget(d: *Door, h: sock.Handle) void {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        for (d.live.items, 0..) |x, i| if (x == h) {
            _ = d.live.swapRemove(i);
            return;
        };
    }

    fn serve(d: *Door, client: sock.Handle, fwd_port: u16) void {
        defer _ = d.active.fetchSub(1, .acq_rel);
        defer {
            d.forget(client);
            sock.closeHandle(client);
        }
        if (fwd_port != 0) return d.forward(client, fwd_port);
        var arena_state: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena_state.deinit();
        d.proxyOne(arena_state.allocator(), client) catch {};
    }

    /// One of this machine's ports, passed on as it is.
    fn forward(d: *Door, client: sock.Handle, to_port: u16) void {
        const up = sock.connect(d.io, "127.0.0.1", to_port, 5000) catch return;
        if (!d.remember(up)) {
            sock.closeHandle(up);
            return;
        }
        defer {
            d.forget(up);
            sock.closeHandle(up);
        }
        sock.pump(client, up, &d.stopping);
    }

    fn proxyOne(d: *Door, a: std.mem.Allocator, client: sock.Handle) !void {
        var buf: [16 << 10]u8 = undefined;
        var len: usize = 0;
        // the head, within 30 s
        const head_end = blk: {
            var waited: u32 = 0;
            while (true) {
                if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |i| break :blk i + 4;
                if (len == buf.len) return d.answer(client, 431, "harness: the request's head is over 16 KiB\n");
                if (d.stopping.load(.acquire) or waited >= 30_000) return;
                const got = try sock.recvWithin(client, buf[len..], 200) orelse {
                    waited += 200;
                    continue;
                };
                if (got == 0) return;
                len += got;
            }
        };
        const head = buf[0..head_end];
        const rest = buf[head_end..len];
        const line_end = std.mem.indexOf(u8, head, "\r\n").?;
        var parts = std.mem.tokenizeScalar(u8, head[0..line_end], ' ');
        const method = parts.next() orelse return d.badRequest(client);
        const target = parts.next() orelse return d.badRequest(client);
        const version = parts.next() orelse return d.badRequest(client);

        const tunnel = std.mem.eql(u8, method, "CONNECT");
        var host: []const u8 = undefined;
        var port: u16 = undefined;
        var path: []const u8 = "/";
        if (tunnel) {
            const hp = splitHostPort(target) orelse return d.badRequest(client);
            host = hp.host;
            port = hp.port orelse return d.badRequest(client);
        } else {
            if (!startsWithIgnoreCase(target, "http://")) return d.badRequest(client);
            const after = target["http://".len..];
            const slash = std.mem.indexOfAny(u8, after, "/?") orelse after.len;
            const authority = after[0..slash];
            if (std.mem.indexOfScalar(u8, authority, '@') != null) return d.badRequest(client);
            const hp = splitHostPort(authority) orelse return d.badRequest(client);
            host = hp.host;
            port = hp.port orelse 80;
            if (slash < after.len) path = if (after[slash] == '?') try std.fmt.allocPrint(a, "/{s}", .{after[slash..]}) else after[slash..];
        }

        const entry = decide(d.entries, host, port) orelse {
            d.note(host, port, false, "not in its hosts");
            const why = if (d.o.env.len > 0)
                try std.fmt.allocPrint(a, "harness: {s} (port {d}) is not in the hosts of environment {s} (environments.ini)\n", .{ host, port, d.o.env })
            else
                try std.fmt.allocPrint(a, "harness: {s} (port {d}) is not allowed here\n", .{ host, port });
            return d.answer(client, 403, why);
        };

        // the name's addresses: never this machine, link-local or
        // multicast; the local network only for a name the list gives
        var addrs: [16]net.IpAddress = undefined;
        const n = sock.addresses(d.io, host, port, &addrs) catch |e| {
            d.note(host, port, false, "no address");
            return d.answer(client, 502, try std.fmt.allocPrint(a, "harness: {s} has no address ({s})\n", .{ host, @errorName(e) }));
        };
        var refused: ?Reach = null;
        var last: anyerror = error.NoAddress;
        const up = for (addrs[0..n]) |*ip| {
            const r = classify(ip.*);
            const ok = d.o.this_machine or r == .outside or (r == .local_network and !entry.any);
            if (!ok) {
                if (refused == null) refused = r;
                continue;
            }
            if (sock.connectIp(d.io, ip, 10_000, &d.stopping)) |h| break h else |e| last = e;
        } else {
            if (refused) |r| {
                d.note(host, port, false, r.words());
                return d.answer(client, 403, try std.fmt.allocPrint(a, "harness: {s} leads to {s}, which a sandbox never reaches\n", .{ host, r.words() }));
            }
            d.note(host, port, false, "not reached");
            return d.answer(client, 502, try std.fmt.allocPrint(a, "harness: {s} could not be reached ({s})\n", .{ host, @errorName(last) }));
        };
        if (!d.remember(up)) {
            sock.closeHandle(up);
            return;
        }
        defer {
            d.forget(up);
            sock.closeHandle(up);
        }
        d.note(host, port, true, "");

        if (tunnel) {
            try sock.sendAll(client, "HTTP/1.1 200 Connection established\r\n\r\n", 10_000);
            if (rest.len > 0) try sock.sendAll(up, rest, 10_000);
        } else {
            // the request in origin form, one per connection
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "{s} {s} {s}\r\n", .{ method, path, version });
            var lines = std.mem.splitSequence(u8, head[line_end + 2 .. head.len - 4], "\r\n");
            while (lines.next()) |l| {
                const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
                const name = std.mem.trim(u8, l[0..colon], " \t");
                const skip = [_][]const u8{ "proxy-connection", "proxy-authorization", "connection", "keep-alive" };
                const dropped = for (skip) |s| {
                    if (std.ascii.eqlIgnoreCase(name, s)) break true;
                } else false;
                if (!dropped) try out.print(a, "{s}\r\n", .{l});
            }
            try out.appendSlice(a, "Connection: close\r\n\r\n");
            try out.appendSlice(a, rest);
            try sock.sendAll(up, out.items, 10_000);
        }
        sock.pump(client, up, &d.stopping);
    }

    fn badRequest(d: *Door, client: sock.Handle) void {
        d.answer(client, 400, "harness: this door takes CONNECT host:port and http://host/... requests\n");
    }

    fn answer(d: *Door, client: sock.Handle, status: u16, text: []const u8) void {
        _ = d;
        var head: [160]u8 = undefined;
        const reason = switch (status) {
            400 => "Bad Request",
            403 => "Forbidden",
            431 => "Request Header Fields Too Large",
            else => "Bad Gateway",
        };
        const h = std.fmt.bufPrint(&head, "HTTP/1.1 {d} {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, reason, text.len }) catch return;
        sock.sendAll(client, h, 5000) catch return;
        sock.sendAll(client, text, 5000) catch {};
    }

    fn note(d: *Door, host: []const u8, port: u16, allowed: bool, why: []const u8) void {
        {
            d.mutex.lockUncancelable(d.io);
            defer d.mutex.unlock(d.io);
            var s: Seen = .{ .port = port, .allowed = allowed };
            s.host_len = @min(host.len, s.host.len);
            @memcpy(s.host[0..s.host_len], host[0..s.host_len]);
            d.seen_list[d.seen_n % d.seen_list.len] = s;
            d.seen_n += 1;
        }
        const l = d.o.log orelse return;
        l.write(.env, d.o.private, .{ .event = "connect", .name = d.o.env, .run = d.o.run, .rid = d.o.rid, .host = host, .port = port, .allowed = allowed, .why = why }) catch {};
    }
};

const HostPort = struct { host: []const u8, port: ?u16 };

/// `host`, `host:port`, `[v6]`, `[v6]:port`.
fn splitHostPort(text: []const u8) ?HostPort {
    if (text.len == 0) return null;
    if (text[0] == '[') {
        const close = std.mem.indexOfScalar(u8, text, ']') orelse return null;
        const after = text[close + 1 ..];
        if (after.len == 0) return .{ .host = text[1..close], .port = null };
        if (after[0] != ':') return null;
        return .{ .host = text[1..close], .port = parsePort(after[1..]) orelse return null };
    }
    if (std.mem.indexOfScalar(u8, text, ':')) |c| {
        if (std.mem.indexOfScalarPos(u8, text, c + 1, ':') != null) return null;
        return .{ .host = text[0..c], .port = parsePort(text[c + 1 ..]) orelse return null };
    }
    return .{ .host = text, .port = null };
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

// ---- inside a Linux box: the relay ----

/// `harness net-relay PORT=SOCKET... -- PROGRAM ARGS...`, inside a Linux
/// sandbox: listens on 127.0.0.1:PORT for each pair and passes each
/// connection to the unix socket SOCKET (a door's, bound into the box),
/// runs PROGRAM with its own input and outputs, and ends with its exit
/// code.
pub fn relayMain(io: Io, gpa: std.mem.Allocator, args: []const []const u8) u8 {
    const err = Io.File.stderr();
    if (is_windows) return relayWindows(io, gpa, args);
    var i: usize = 0;
    while (i < args.len and !std.mem.eql(u8, args[i], "--")) : (i += 1) {
        const eq = std.mem.indexOfScalar(u8, args[i], '=') orelse return usage(io, err);
        const port = parsePort(args[i][0..eq]) orelse return usage(io, err);
        const l = sock.Listener.open(port) catch |e| {
            var b: [160]u8 = undefined;
            err.writeStreamingAll(io, std.fmt.bufPrint(&b, "harness net-relay: 127.0.0.1:{d} can't be listened on ({s})\n", .{ port, @errorName(e) }) catch "harness net-relay: can't listen\n") catch {};
            return 125;
        };
        const th = std.Thread.spawn(.{}, relayAccept, .{ l, args[i][eq + 1 ..] }) catch return 125;
        th.detach();
    }
    if (i + 1 >= args.len) return usage(io, err);
    var child = std.process.spawn(io, .{ .argv = args[i + 1 ..], .stdin = .inherit, .stdout = .inherit, .stderr = .inherit }) catch |e| {
        var b: [200]u8 = undefined;
        err.writeStreamingAll(io, std.fmt.bufPrint(&b, "harness net-relay: {s} could not be started ({s})\n", .{ args[i + 1], @errorName(e) }) catch "harness net-relay: could not start\n") catch {};
        return 127;
    };
    const term = child.wait(io) catch return 1;
    return switch (term) {
        .exited => |c| c,
        .signal => |s| @truncate(128 +% @as(u32, @intFromEnum(s))),
        else => 1,
    };
}

/// Windows, inside an AppContainer: `harness net-relay 0=PIPE -- COMMAND
/// LINE`. Listens on a free port of 127.0.0.1, passes each connection to
/// the door's pipe, tells the program that port (HTTP_PROXY and the
/// like: another box, or this machine, may hold any fixed port), runs the
/// command line as it was given and ends with its exit code.
fn relayWindows(io: Io, gpa: std.mem.Allocator, args: []const []const u8) u8 {
    const err = Io.File.stderr();
    if (args.len < 3 or !std.mem.startsWith(u8, args[0], "0=") or !std.mem.eql(u8, args[1], "--")) return usage(io, err);
    const rest = pipedoor.afterDashes() orelse return usage(io, err);
    const l = sock.Listener.open(0) catch |e| {
        var b: [160]u8 = undefined;
        err.writeStreamingAll(io, std.fmt.bufPrint(&b, "harness net-relay: 127.0.0.1 can't be listened on ({s})\n", .{@errorName(e)}) catch "harness net-relay: can't listen\n") catch {};
        return 125;
    };
    const th = std.Thread.spawn(.{}, pipedoor.relay, .{ gpa, l, args[0][2..] }) catch return 125;
    th.detach();
    var ub: [40]u8 = undefined;
    const url = std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}", .{l.port}) catch unreachable;
    for ([_][]const u8{ "HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy" }) |k| pipedoor.setVar(k, url);
    const code = pipedoor.runInherited(gpa, rest) orelse {
        err.writeStreamingAll(io, "harness net-relay: the command could not be started\n") catch {};
        return 127;
    };
    pipedoor.exit(code);
}

fn usage(io: Io, err: Io.File) u8 {
    err.writeStreamingAll(io, "usage: harness net-relay PORT=SOCKET... -- PROGRAM ARGS...\n") catch {};
    return 2;
}

fn relayAccept(l: sock.Listener, path: []const u8) void {
    while (true) {
        const h = l.accept() catch return;
        const th = std.Thread.spawn(.{}, relayOne, .{ h, path }) catch {
            sock.closeHandle(h);
            continue;
        };
        th.detach();
    }
}

fn relayOne(h: sock.Handle, path: []const u8) void {
    defer sock.closeHandle(h);
    const up = sock.connectUnix(path) catch return;
    defer sock.closeHandle(up);
    var never: std.atomic.Value(bool) = .init(false);
    sock.pump(h, up, &never);
}

// ---- tests ----

const t = std.testing;

test "a_hosts_entry_allows_its_name_the_names_below_or_its_address" {
    const api = Entry.parse("api.example.com").?;
    try t.expect(api.allows("api.example.com", 443));
    try t.expect(api.allows("API.Example.com.", 80));
    try t.expect(!api.allows("api.example.com", 8443));
    try t.expect(!api.allows("x.api.example.com", 443));
    try t.expect(!api.allows("evilapi.example.com", 443));
    const below = Entry.parse("*.example.org").?;
    try t.expect(below.allows("a.example.org", 443));
    try t.expect(below.allows("a.b.example.org", 443));
    try t.expect(!below.allows("example.org", 443));
    try t.expect(!below.allows("badexample.org", 443));
    const with_port = Entry.parse("git.example.net:8443").?;
    try t.expect(with_port.allows("git.example.net", 8443));
    try t.expect(!with_port.allows("git.example.net", 443));
    const v6 = Entry.parse("[2001:db8::1]:443").?;
    try t.expect(v6.allows("2001:db8:0:0:0:0:0:1", 443));
    try t.expect(!v6.allows("2001:db8::2", 443));
    const v4 = Entry.parse("10.0.0.5").?;
    try t.expect(v4.allows("10.0.0.5", 80));
    try t.expect(!v4.allows("10.0.0.6", 80));
    const any = Entry.parse("*").?;
    try t.expect(any.allows("anything.example", 8080));
    for ([_][]const u8{ "", "a b", "http://a.example", "a.example:0", "a.example:99999", "*a.example", "a..example", "[::1", "[nope]", "a.example:x", "a/b" }) |bad| {
        if (Entry.parse(bad) != null) {
            std.debug.print("read but should not: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        }
    }
    const list = [_]Entry{ api, below };
    try t.expect(decide(&list, "a.example.org", 443) != null);
    try t.expectEqual(null, decide(&list, "other.example", 443));
}

test "a_door_never_leads_to_this_machine_or_link_local_addresses" {
    const ip = struct {
        fn p(text: []const u8) net.IpAddress {
            return net.IpAddress.parse(text, 0) catch unreachable;
        }
    }.p;
    try t.expectEqual(Reach.this_machine, classify(ip("127.0.0.1")));
    try t.expectEqual(Reach.this_machine, classify(ip("127.8.9.10")));
    try t.expectEqual(Reach.this_machine, classify(ip("0.0.0.0")));
    try t.expectEqual(Reach.this_machine, classify(ip("::1")));
    try t.expectEqual(Reach.this_machine, classify(ip("::")));
    try t.expectEqual(Reach.this_machine, classify(ip("::ffff:127.0.0.1")));
    try t.expectEqual(Reach.link_local, classify(ip("169.254.169.254")));
    try t.expectEqual(Reach.link_local, classify(ip("fe80::1")));
    try t.expectEqual(Reach.multicast, classify(ip("224.0.0.1")));
    try t.expectEqual(Reach.multicast, classify(ip("255.255.255.255")));
    try t.expectEqual(Reach.multicast, classify(ip("ff02::1")));
    try t.expectEqual(Reach.local_network, classify(ip("10.1.2.3")));
    try t.expectEqual(Reach.local_network, classify(ip("172.16.0.1")));
    try t.expectEqual(Reach.local_network, classify(ip("172.31.255.1")));
    try t.expectEqual(Reach.outside, classify(ip("172.32.0.1")));
    try t.expectEqual(Reach.local_network, classify(ip("192.168.1.1")));
    try t.expectEqual(Reach.local_network, classify(ip("100.100.1.1")));
    try t.expectEqual(Reach.local_network, classify(ip("fd00::1")));
    try t.expectEqual(Reach.outside, classify(ip("93.184.216.34")));
    try t.expectEqual(Reach.outside, classify(ip("2606:2800:220:1::1")));
}

/// A stand-in web server on 127.0.0.1: each connection's head is kept, and
/// it answers "hello"; or (`echo`) it says back what it is sent.
const Stand = struct {
    l: sock.Listener,
    echo: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    last: [512]u8 = undefined,
    last_len: std.atomic.Value(usize) = .init(0),
    th: ?std.Thread = null,

    fn start(s: *Stand) !void {
        s.th = try std.Thread.spawn(.{}, run, .{s});
    }

    fn stop(s: *Stand) void {
        s.done.store(true, .release);
        if (s.th) |th| th.join();
        s.l.close();
    }

    fn run(s: *Stand) void {
        while (!s.done.load(.acquire)) {
            const h = (s.l.acceptWithin(t.io, 100, &s.done) catch return) orelse continue;
            defer sock.closeHandle(h);
            var buf: [512]u8 = undefined;
            var len: usize = 0;
            while (len < buf.len) {
                const n = (sock.recvWithin(h, buf[len..], 2000) catch break) orelse break;
                if (n == 0) break;
                len += n;
                if (s.echo) {
                    sock.sendAll(h, buf[len - n .. len], 2000) catch break;
                    continue;
                }
                if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n") != null) break;
            }
            @memcpy(s.last[0..len], buf[0..len]);
            s.last_len.store(len, .release);
            if (!s.echo) sock.sendAll(h, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", 2000) catch {};
        }
    }

    fn head(s: *Stand) []const u8 {
        return s.last[0..s.last_len.load(.acquire)];
    }
};

/// Sends `request` to the door and reads all it answers (to its end, or
/// `want` bytes).
fn ask(door_h: sock.Handle, request: []const u8, buf: []u8) ![]const u8 {
    try sock.sendAll(door_h, request, 2000);
    var len: usize = 0;
    while (len < buf.len) {
        const n = (try sock.recvWithin(door_h, buf[len..], 3000)) orelse break;
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

fn connectDoor(d: *Door) !sock.Handle {
    if (d.proxy_path.len > 0) return sock.connectUnix(d.proxy_path);
    return sock.connect(t.io, "127.0.0.1", d.tcpPort(), 2000);
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ part, text });
        return error.TestExpectedEqual;
    }
}

fn doorTest(unix_dir: []const u8) !void {
    var web: Stand = .{ .l = try sock.Listener.open(0) };
    try web.start();
    defer web.stop();
    var pb: [40]u8 = undefined;
    const entry = try std.fmt.bufPrint(&pb, "localhost:{d}", .{web.l.port});
    const d = try Door.open(t.allocator, t.io, .{ .hosts = &.{entry}, .env = "api", .unix_dir = unix_dir, .this_machine = true });
    defer d.close();
    var buf: [2048]u8 = undefined;

    // plain http to a listed host: through, in origin form, one request
    var rb: [200]u8 = undefined;
    const h1 = try connectDoor(d);
    defer sock.closeHandle(h1);
    const got = try ask(h1, try std.fmt.bufPrint(&rb, "GET http://localhost:{d}/a/b?c=1 HTTP/1.1\r\nHost: localhost\r\nProxy-Connection: keep-alive\r\n\r\n", .{web.l.port}), &buf);
    try expectHas(got, "200 OK");
    try expectHas(got, "hello");
    try expectHas(web.head(), "GET /a/b?c=1 HTTP/1.1\r\n");
    try expectHas(web.head(), "Connection: close\r\n");
    try t.expect(std.mem.indexOf(u8, web.head(), "Proxy-Connection") == null);
    try t.expect(d.saw("localhost", true));

    // a host not on the list: refused, said why, never connected
    const h2 = try connectDoor(d);
    defer sock.closeHandle(h2);
    const no = try ask(h2, "CONNECT blocked.example:443 HTTP/1.1\r\nHost: blocked.example:443\r\n\r\n", &buf);
    try expectHas(no, "403 Forbidden");
    try expectHas(no, "harness: blocked.example (port 443) is not in the hosts of environment api (environments.ini)");
    try t.expect(d.saw("blocked.example", false));
    // the same name at another port is not on the list either
    const h3 = try connectDoor(d);
    defer sock.closeHandle(h3);
    try expectHas(try ask(h3, "GET http://localhost:1/ HTTP/1.1\r\n\r\n", &buf), "403 Forbidden");
    // a request the door does not take
    const h4 = try connectDoor(d);
    defer sock.closeHandle(h4);
    try expectHas(try ask(h4, "GET /relative HTTP/1.1\r\n\r\n", &buf), "400 Bad Request");
}

test "a_door_lets_through_its_hosts_and_refuses_the_rest_in_words" {
    try doorTest("");
}

test "a_door_on_a_unix_socket_works_the_same" {
    if (is_windows) return error.SkipZigTest;
    var rnd: [6]u8 = undefined;
    t.io.random(&rnd);
    var pb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&pb, "/tmp/hd-test-{s}", .{std.fmt.bytesToHex(rnd, .lower)});
    try doorTest(dir);
    // removed with the door
    try t.expectError(error.FileNotFound, Io.Dir.cwd().statFile(t.io, dir, .{}));
}

test "a_tunnel_passes_bytes_both_ways_and_this_machine_is_refused_unless_tests_say" {
    var echo: Stand = .{ .l = try sock.Listener.open(0), .echo = true };
    try echo.start();
    defer echo.stop();
    var pb: [40]u8 = undefined;
    const entry = try std.fmt.bufPrint(&pb, "localhost:{d}", .{echo.l.port});
    {
        const d = try Door.open(t.allocator, t.io, .{ .hosts = &.{entry}, .this_machine = true });
        defer d.close();
        const h = try connectDoor(d);
        defer sock.closeHandle(h);
        var rb: [120]u8 = undefined;
        var buf: [256]u8 = undefined;
        try sock.sendAll(h, try std.fmt.bufPrint(&rb, "CONNECT localhost:{d} HTTP/1.1\r\n\r\nearly", .{echo.l.port}), 2000);
        var len: usize = 0;
        while (std.mem.indexOf(u8, buf[0..len], "early") == null and len < buf.len) {
            const n = (try sock.recvWithin(h, buf[len..], 3000)) orelse break;
            if (n == 0) break;
            len += n;
        }
        try expectHas(buf[0..len], "HTTP/1.1 200 Connection established\r\n\r\nearly");
        try sock.sendAll(h, "more", 2000);
        const n = (try sock.recvWithin(h, &buf, 3000)) orelse 0;
        try t.expectEqualStrings("more", buf[0..n]);
    }
    {
        // without the tests' word, a listed name that leads here is refused
        const d = try Door.open(t.allocator, t.io, .{ .hosts = &.{entry}, .env = "api" });
        defer d.close();
        const h = try connectDoor(d);
        defer sock.closeHandle(h);
        var rb: [120]u8 = undefined;
        var buf: [512]u8 = undefined;
        const got = try ask(h, try std.fmt.bufPrint(&rb, "CONNECT localhost:{d} HTTP/1.1\r\n\r\n", .{echo.l.port}), &buf);
        try expectHas(got, "403 Forbidden");
        try expectHas(got, "leads to this machine, which a sandbox never reaches");
        try t.expect(d.saw("localhost", false));
    }
}

test "a_door_passes_this_machines_port_through_a_unix_socket" {
    if (is_windows) return error.SkipZigTest;
    var echo: Stand = .{ .l = try sock.Listener.open(0), .echo = true };
    try echo.start();
    defer echo.stop();
    var rnd: [6]u8 = undefined;
    t.io.random(&rnd);
    var pb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&pb, "/tmp/hd-test-{s}", .{std.fmt.bytesToHex(rnd, .lower)});
    const d = try Door.open(t.allocator, t.io, .{ .unix_dir = dir, .forwards = &.{echo.l.port} });
    defer d.close();
    try t.expectEqual(0, d.tcpPort());
    const h = try sock.connectUnix(d.fwds[0].path);
    defer sock.closeHandle(h);
    try sock.sendAll(h, "ping", 2000);
    var buf: [16]u8 = undefined;
    const n = (try sock.recvWithin(h, &buf, 3000)) orelse 0;
    try t.expectEqualStrings("ping", buf[0..n]);
}
