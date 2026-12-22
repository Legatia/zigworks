//! Copied from harness/src/sock.zig, without the part for public addresses
//! (`connectPublic`) and with `peer`.
//!
//! A TCP connection on which opening, every read and every write has a time
//! limit. The socket is non-blocking; each operation waits with poll, so a
//! server that stops answering is noticed instead of waited on forever.
//!
//! The sockets are the system's own, reached directly: std's network layer
//! can't yet open a connection with a time limit, nor read with one on
//! Windows.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const net = std.Io.net;
const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;

/// A socket as the system knows it.
pub const Handle = if (is_windows) usize else posix.fd_t;

pub const Error = error{
    WouldBlock,
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionTimedOut,
    NetworkUnreachable,
    BrokenPipe,
    AddressInUse,
    AccessDenied,
    Unexpected,
};

pub const Socket = struct {
    io: Io,
    handle: Handle,
    reader: Io.Reader,
    writer: Io.Writer,
    /// Longest wait for one read or write to make progress.
    idle_ms: u32,
    /// Time (`nowNs`) after which every wait fails.
    until_ns: ?i128 = null,
    /// Set: every wait ends soon after it is (error.Stopped).
    stop: ?*const std.atomic.Value(bool) = null,
    timed_out: bool = false,
    /// Why the last read or write failed.
    err: ?anyerror = null,

    /// `s` must not move afterwards: reader and writer point into it.
    pub fn init(s: *Socket, io: Io, handle: Handle, read_buf: []u8, write_buf: []u8, idle_ms: u32) void {
        s.* = .{
            .io = io,
            .handle = handle,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = read_buf, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = write_buf },
            .idle_ms = idle_ms,
        };
    }

    pub fn close(s: *Socket) void {
        closeHandle(s.handle);
    }

    /// Sets the limits for the request about to start.
    pub fn setLimits(s: *Socket, idle_ms: u32, total_ms: ?u32, stop: ?*const std.atomic.Value(bool)) void {
        s.idle_ms = idle_ms;
        s.until_ns = if (total_ms) |t| nowNs(s.io) + @as(i128, t) * std.time.ns_per_ms else null;
        s.stop = stop;
        s.timed_out = false;
        s.err = null;
    }

    fn wait(s: *Socket, what: Ready) !void {
        var end = nowNs(s.io) + @as(i128, s.idle_ms) * std.time.ns_per_ms;
        if (s.until_ns) |u| end = @min(end, u);
        while (true) {
            const left: i64 = @intCast(@divFloor(end - nowNs(s.io), std.time.ns_per_ms));
            if (left <= 0) {
                s.timed_out = true;
                return error.Timeout;
            }
            if (try sys.poll(s.handle, what, @intCast(@max(stopSlice(s.stop, left), 1)))) return;
            if (stopped(s.stop)) return error.Stopped;
        }
    }

    fn stream(io_r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const s: *Socket = @alignCast(@fieldParentPtr("reader", io_r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;
        while (true) {
            s.wait(.in) catch |e| {
                s.err = e;
                return error.ReadFailed;
            };
            const n = sys.recv(s.handle, dest) catch |e| switch (e) {
                error.WouldBlock => continue,
                else => {
                    s.err = e;
                    return error.ReadFailed;
                },
            };
            if (n == 0) return error.EndOfStream;
            w.advance(n);
            return n;
        }
    }

    fn sendAll(s: *Socket, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = sys.send(s.handle, rest) catch |e| switch (e) {
                error.WouldBlock => {
                    try s.wait(.out);
                    continue;
                },
                else => return e,
            };
            rest = rest[n..];
        }
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const s: *Socket = @alignCast(@fieldParentPtr("writer", io_w));
        s.drainInner(io_w, data, splat) catch |e| {
            s.err = e;
            return error.WriteFailed;
        };
        return Io.Writer.countSplat(data, splat);
    }

    fn drainInner(s: *Socket, io_w: *Io.Writer, data: []const []const u8, splat: usize) !void {
        try s.sendAll(io_w.buffered());
        io_w.end = 0;
        for (data[0 .. data.len - 1]) |d| try s.sendAll(d);
        for (0..splat) |_| try s.sendAll(data[data.len - 1]);
    }
};

/// A clock that only moves forward, in nanoseconds.
pub fn nowNs(io: Io) i128 {
    return Io.Clock.awake.now(io).nanoseconds;
}

/// How long one poll waits of `left` ms: with a stop flag at most 100 ms,
/// so that a stop is noticed.
fn stopSlice(stop: ?*const std.atomic.Value(bool), left: i64) i64 {
    return if (stop != null) @min(left, 100) else left;
}

fn stopped(stop: ?*const std.atomic.Value(bool)) bool {
    const f = stop orelse return false;
    return f.load(.acquire);
}

/// Measures time from when it was started.
pub const Timer = struct {
    io: Io,
    from: i128,

    pub fn start(io: Io) Timer {
        return .{ .io = io, .from = nowNs(io) };
    }

    /// Nanoseconds since the start.
    pub fn read(t: Timer) u64 {
        return @intCast(@max(0, nowNs(t.io) - t.from));
    }
};

pub fn closeHandle(h: Handle) void {
    sys.close(h);
}

/// Whether a connection has something to read right now (data, or its
/// end): a kept connection that does was closed or written to meanwhile.
pub fn readableNow(h: Handle) bool {
    return sys.poll(h, .in, 0) catch true;
}

/// Whether the other side closed the connection: its end (or its reset)
/// is what comes next. Bytes it wrote that wait to be read are no end.
pub fn ended(h: Handle) bool {
    if (!(sys.poll(h, .in, 0) catch return true)) return false;
    var one: [1]u8 = undefined;
    const n = sys.peek(h, &one) catch |e| return e != error.WouldBlock;
    return n == 0;
}

/// Stops both directions of a connection: whoever waits on it wakes up.
pub fn shutdown(h: Handle) void {
    sys.shutdown(h);
}

/// Opens a TCP connection to `host`, trying each of its addresses for at most
/// `timeout_ms`. The socket returned is non-blocking.
pub fn connect(io: Io, host: []const u8, port: u16, timeout_ms: u32) !Handle {
    return connectUnless(io, host, port, timeout_ms, null);
}

/// `connect`, given up soon after `stop` is set (error.Stopped).
pub fn connectUnless(io: Io, host: []const u8, port: u16, timeout_ms: u32, stop: ?*const std.atomic.Value(bool)) !Handle {
    return connectChecked(io, host, port, timeout_ms, stop);
}

fn connectChecked(io: Io, host: []const u8, port: u16, timeout_ms: u32, stop: ?*const std.atomic.Value(bool)) !Handle {
    var addrs: [16]net.IpAddress = undefined;
    const n = try resolve(io, host, port, &addrs);
    var last: anyerror = error.UnknownHostName;
    for (addrs[0..n]) |*ip| {
        const addr: Addr = .from(ip);
        const h = sys.socket(addr.family(), true) catch |e| {
            last = e;
            continue;
        };
        if (connectOne(io, h, &addr, timeout_ms, stop)) {
            sys.setOption(h, sys.IPPROTO_TCP, sys.TCP_NODELAY, 1) catch {};
            return h;
        } else |e| {
            last = e;
            sys.close(h);
            if (e == error.Stopped) return e;
        }
    }
    return last;
}

fn connectOne(io: Io, h: Handle, addr: *const Addr, timeout_ms: u32, stop: ?*const std.atomic.Value(bool)) !void {
    sys.connect(h, addr) catch |e| switch (e) {
        error.WouldBlock => {
            const end = nowNs(io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
            while (true) {
                const left: i64 = @intCast(@divFloor(end - nowNs(io), std.time.ns_per_ms));
                if (left <= 0) return error.ConnectionTimedOut;
                if (try sys.poll(h, .out, @intCast(@max(stopSlice(stop, left), 1)))) break;
                if (stopped(stop)) return error.Stopped;
            }
            try sys.pendingError(h);
        },
        else => return e,
    };
}

/// The addresses of `host`: itself when it is written as one, else what the
/// system's name lookup says.
fn resolve(io: Io, host: []const u8, port: u16, out: []net.IpAddress) !usize {
    if (net.IpAddress.parse(host, port)) |ip| {
        out[0] = ip;
        return 1;
    } else |_| {}
    const name = net.HostName.init(host) catch return error.UnknownHostName;
    var results: [32]net.HostName.LookupResult = undefined;
    var queue: Io.Queue(net.HostName.LookupResult) = .init(&results);
    var lookup = io.async(net.HostName.lookup, .{ name, io, &queue, .{ .port = port } });
    var n: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |ip| if (n < out.len) {
            out[n] = ip;
            n += 1;
        },
        .canonical_name => {},
    } else |e| switch (e) {
        error.Closed => {},
        error.Canceled => {
            lookup.cancel(io) catch {};
            return error.Canceled;
        },
    }
    try lookup.await(io);
    if (n == 0) return error.UnknownHostName;
    return n;
}

/// A listening socket on this machine only (127.0.0.1).
pub const Listener = struct {
    handle: Handle,
    port: u16,

    /// `port` 0 takes a free one.
    pub fn open(port: u16) !Listener {
        const ip: net.IpAddress = .{ .ip4 = .loopback(port) };
        var addr: Addr = .from(&ip);
        const h = try sys.socket(addr.family(), false);
        errdefer sys.close(h);
        try sys.setOption(h, sys.SOL_SOCKET, sys.SO_REUSEADDR, 1);
        if (sys.SO_REUSEPORT) |reuse_port| try sys.setOption(h, sys.SOL_SOCKET, reuse_port, 1);
        try sys.bind(h, &addr);
        try sys.listen(h, 128);
        try sys.localAddress(h, &addr);
        return .{ .handle = h, .port = std.mem.bigToNative(u16, addr.in.port) };
    }

    /// A listener whose port no other program can take while it is open
    /// (the app server's): on Windows SO_EXCLUSIVEADDRUSE, where
    /// SO_REUSEADDR would let another program bind the same port; elsewhere
    /// no SO_REUSEPORT. `port` 0 takes a free one.
    pub fn openExclusive(port: u16) !Listener {
        return openOn(.{ .ip4 = .loopback(port) });
    }

    /// `openExclusive` on exactly `ip` (an address of this machine; its
    /// port 0 takes a free one): nothing but that address is listened on.
    pub fn openOn(ip: net.IpAddress) !Listener {
        var addr: Addr = .from(&ip);
        const h = try sys.socket(addr.family(), false);
        errdefer sys.close(h);
        if (is_windows) try sys.setOption(h, sys.SOL_SOCKET, sys.SO_EXCLUSIVEADDRUSE, 1) else try sys.setOption(h, sys.SOL_SOCKET, sys.SO_REUSEADDR, 1);
        try sys.bind(h, &addr);
        try sys.listen(h, 128);
        try sys.localAddress(h, &addr);
        // sockaddr_in and sockaddr_in6 keep the port at the same place
        return .{ .handle = h, .port = std.mem.bigToNative(u16, addr.in.port) };
    }

    /// Waits for the next connection. It sends each write at once, as a stream
    /// of tokens needs.
    pub fn accept(l: Listener) !Handle {
        const h = try sys.accept(l.handle);
        errdefer sys.close(h);
        // a write must come back when the other side doesn't read, or its
        // time limit never counts
        try sys.dontBlock(h);
        sys.setOption(h, sys.IPPROTO_TCP, sys.TCP_NODELAY, 1) catch {};
        return h;
    }

    /// `accept`, waiting at most `timeout_ms`; null when the time is up or
    /// `stop` is set first.
    pub fn acceptWithin(l: Listener, io: Io, timeout_ms: u32, stop: ?*const std.atomic.Value(bool)) !?Handle {
        const end = nowNs(io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            if (stopped(stop)) return null;
            const left: i64 = @intCast(@divFloor(end - nowNs(io), std.time.ns_per_ms));
            if (left <= 0) return null;
            if (try sys.poll(l.handle, .in, @intCast(@max(@min(left, 100), 1)))) return try l.accept();
        }
    }

    pub fn close(l: Listener) void {
        sys.close(l.handle);
    }
};

// ---- a sandbox's door (netproxy.zig) ----

/// The addresses of `host`: itself when it is written as one, else what the
/// system's name lookup says; at most `out.len`.
pub fn addresses(io: Io, host: []const u8, port: u16, out: []net.IpAddress) !usize {
    return resolve(io, host, port, out);
}

/// Opens a TCP connection to exactly `ip`, within `timeout_ms`.
pub fn connectIp(io: Io, ip: *const net.IpAddress, timeout_ms: u32, stop: ?*const std.atomic.Value(bool)) !Handle {
    const addr: Addr = .from(ip);
    const h = try sys.socket(addr.family(), true);
    errdefer sys.close(h);
    try connectOne(io, h, &addr, timeout_ms, stop);
    sys.setOption(h, sys.IPPROTO_TCP, sys.TCP_NODELAY, 1) catch {};
    return h;
}

/// The address at the other end of `h`, as 16 bytes; null when the system
/// doesn't tell, as when the other end is gone already.
pub fn peer(h: Handle) ?[16]u8 {
    // (a system may also say "fine" and fill in nothing)
    var addr: Addr = std.mem.zeroes(Addr);
    sys.peerAddress(h, &addr) catch return null;
    if (addr.family() == sys.AF_INET6) return addr.in6.addr;
    if (addr.family() != sys.AF_INET) return null;
    var out: [16]u8 = @splat(0);
    out[10..12].* = .{ 0xff, 0xff };
    out[12..16].* = @bitCast(addr.in.addr);
    return out;
}

/// Stops sending on `h`: the other side reads its end, and may still send.
pub fn shutdownSend(h: Handle) void {
    sys.shutdownSend(h);
}

/// What `h` has to read, waiting for it at most `timeout_ms` (null: nothing
/// came; 0: the other side ended its sending).
pub fn recvWithin(h: Handle, buf: []u8, timeout_ms: u32) !?usize {
    while (true) {
        if (!try sys.poll(h, .in, @intCast(timeout_ms))) return null;
        return sys.recv(h, buf) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
    }
}

/// Sends all of `bytes`, each wait for room at most `idle_ms`.
pub fn sendAll(h: Handle, bytes: []const u8, idle_ms: u32) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = sys.send(h, rest) catch |e| switch (e) {
            error.WouldBlock => {
                if (!try sys.poll(h, .out, @intCast(idle_ms))) return error.Timeout;
                continue;
            },
            else => return e,
        };
        rest = rest[n..];
    }
}

/// Passes bytes both ways between `a` and `b` until both have ended their
/// sending (each end is passed on as one), one of them breaks, or `stop`
/// is set. Each way has a thread of its own, so a side that does not read
/// holds up only what is sent to it.
pub fn pump(a: Handle, b: Handle, stop: *const std.atomic.Value(bool)) void {
    const th = std.Thread.spawn(.{}, oneWay, .{ b, a, stop }) catch {
        oneWay(a, b, stop);
        return;
    };
    oneWay(a, b, stop);
    th.join();
}

fn oneWay(from: Handle, to: Handle, stop: *const std.atomic.Value(bool)) void {
    var buf: [16 << 10]u8 = undefined;
    while (!stop.load(.acquire)) {
        const got = recvWithin(from, &buf, 200) catch break;
        const n = got orelse continue;
        if (n == 0) {
            sys.shutdownSend(to);
            return;
        }
        // a side that reads nothing for a minute is given up on
        sendAll(to, buf[0..n], 60_000) catch break;
    }
    // broken or stopped: both ends, so the other way ends too
    sys.shutdown(from);
    sys.shutdown(to);
}

/// A listening unix socket at `path` (macOS and Linux), which must not be
/// there yet. Its `port` is 0.
pub fn listenUnix(path: []const u8) !Listener {
    const h = try sys.unixSocket();
    errdefer sys.close(h);
    try sys.unixBind(h, path);
    try sys.listen(h, 128);
    return .{ .handle = h, .port = 0 };
}

/// A connection to the unix socket at `path` (macOS and Linux).
pub fn connectUnix(path: []const u8) !Handle {
    const h = try sys.unixSocket();
    errdefer sys.close(h);
    try sys.unixConnect(h, path);
    return h;
}

const Ready = enum { in, out };

/// An address the way the system calls take it.
const Addr = extern union {
    in: sys.In,
    in6: sys.In6,

    fn from(ip: *const net.IpAddress) Addr {
        return switch (ip.*) {
            .ip4 => |a| .{ .in = .{
                .port = std.mem.nativeToBig(u16, a.port),
                .addr = @bitCast(a.bytes),
            } },
            .ip6 => |a| .{ .in6 = .{
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = a.flow,
                .addr = a.bytes,
                .scope_id = a.interface.index,
            } },
        };
    }

    fn family(a: *const Addr) u32 {
        return a.in.family;
    }

    fn len(a: *const Addr) u32 {
        return if (a.in.family == sys.AF_INET6) @sizeOf(sys.In6) else @sizeOf(sys.In);
    }
};

const sys = if (is_windows) winsock else unix;

// ---- Linux and macOS ----

const unix = struct {
    const linux = std.os.linux;
    const c = std.c;

    const In = posix.sockaddr.in;
    const In6 = posix.sockaddr.in6;
    const AF_INET: u32 = posix.AF.INET;
    const AF_INET6: u32 = posix.AF.INET6;

    const IPPROTO_TCP: i32 = posix.IPPROTO.TCP;
    const TCP_NODELAY: u32 = posix.TCP.NODELAY;
    const SOL_SOCKET: i32 = posix.SOL.SOCKET;
    const SO_REUSEADDR: u32 = posix.SO.REUSEADDR;
    const SO_REUSEPORT: ?u32 = posix.SO.REUSEPORT;
    /// macOS: a write to a connection the other side closed is an error, not
    /// a signal. (Linux says so per send.)
    const SO_NOSIGPIPE: u32 = 0x1022;
    const send_flags: u32 = if (is_linux) posix.MSG.NOSIGNAL else 0;

    /// What a call gave back: a number, or why it failed.
    fn result(rc: anytype) Err!usize {
        const e: posix.E = if (is_linux) linux.errno(rc) else c.errno(rc);
        return switch (e) {
            .SUCCESS => @intCast(rc),
            .AGAIN, .INPROGRESS, .ALREADY => error.WouldBlock,
            .INTR => error.Interrupted,
            .CONNREFUSED => error.ConnectionRefused,
            .CONNRESET, .CONNABORTED, .NETRESET => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETUNREACH, .HOSTUNREACH, .NETDOWN, .HOSTDOWN => error.NetworkUnreachable,
            .PIPE, .NOTCONN => error.BrokenPipe,
            .ADDRINUSE => error.AddressInUse,
            .ACCES, .PERM => error.AccessDenied,
            else => error.Unexpected,
        };
    }

    fn socket(fam: u32, non_blocking: bool) Err!Handle {
        if (is_linux) {
            const kind: u32 = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | (if (non_blocking) @as(u32, posix.SOCK.NONBLOCK) else 0);
            return @intCast(try result(linux.socket(fam, kind, posix.IPPROTO.TCP)));
        }
        const fd: Handle = @intCast(try result(c.socket(fam, posix.SOCK.STREAM, posix.IPPROTO.TCP)));
        errdefer close(fd);
        try prepare(fd);
        if (non_blocking) try dontBlock(fd);
        return fd;
    }

    /// Reads and writes on `fd` come back with WouldBlock instead of waiting.
    fn dontBlock(fd: Handle) Err!void {
        const flag: u32 = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
        if (is_linux) {
            const flags = try result(linux.fcntl(fd, posix.F.GETFL, 0));
            _ = try result(linux.fcntl(fd, posix.F.SETFL, flags | flag));
            return;
        }
        const flags = try result(c.fcntl(fd, posix.F.GETFL, @as(c_int, 0)));
        const with: c_int = @intCast(flags | flag);
        _ = try result(c.fcntl(fd, posix.F.SETFL, with));
    }

    /// macOS has no flags for these at the time a socket is made.
    fn prepare(fd: Handle) Err!void {
        _ = try result(c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)));
        try setOption(fd, SOL_SOCKET, SO_NOSIGPIPE, 1);
    }

    fn close(fd: Handle) void {
        _ = if (is_linux) linux.close(fd) else c.close(fd);
    }

    fn shutdown(fd: Handle) void {
        _ = if (is_linux) linux.shutdown(fd, posix.SHUT.RDWR) else c.shutdown(fd, posix.SHUT.RDWR);
    }

    fn shutdownSend(fd: Handle) void {
        _ = if (is_linux) linux.shutdown(fd, posix.SHUT.WR) else c.shutdown(fd, posix.SHUT.WR);
    }

    fn unixAddr(path: []const u8) Err!posix.sockaddr.un {
        var addr: posix.sockaddr.un = undefined;
        @memset(std.mem.asBytes(&addr), 0);
        addr.family = posix.AF.UNIX;
        if (@hasField(posix.sockaddr.un, "len")) addr.len = @sizeOf(posix.sockaddr.un);
        if (path.len >= addr.path.len) return error.Unexpected;
        @memcpy(addr.path[0..path.len], path);
        return addr;
    }

    fn unixBind(fd: Handle, path: []const u8) Err!void {
        const addr = try unixAddr(path);
        _ = try result(if (is_linux) linux.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) else c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)));
    }

    fn unixConnect(fd: Handle, path: []const u8) Err!void {
        const addr = try unixAddr(path);
        _ = try result(if (is_linux) linux.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) else c.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)));
    }

    fn unixSocket() Err!Handle {
        if (is_linux) return @intCast(try result(linux.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0)));
        const fd: Handle = @intCast(try result(c.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0)));
        errdefer close(fd);
        try prepare(fd);
        return fd;
    }

    fn connect(fd: Handle, addr: *const Addr) Err!void {
        while (true) {
            const rc = if (is_linux) linux.connect(fd, addr, addr.len()) else c.connect(fd, @ptrCast(addr), addr.len());
            _ = result(rc) catch |e| switch (e) {
                // the connect goes on by itself: its outcome is polled for
                error.Interrupted => return error.WouldBlock,
                else => |other| return other,
            };
            return;
        }
    }

    fn recv(fd: Handle, dest: []u8) Err!usize {
        while (true) {
            const rc = if (is_linux) linux.recvfrom(fd, dest.ptr, dest.len, 0, null, null) else c.recv(fd, dest.ptr, dest.len, 0);
            return result(rc) catch |e| switch (e) {
                error.Interrupted => continue,
                else => |other| return other,
            };
        }
    }

    /// What `recv` would give, left where it is.
    fn peek(fd: Handle, dest: []u8) Err!usize {
        const flags: u32 = posix.MSG.PEEK | posix.MSG.DONTWAIT;
        while (true) {
            const rc = if (is_linux) linux.recvfrom(fd, dest.ptr, dest.len, flags, null, null) else c.recv(fd, dest.ptr, dest.len, flags);
            return result(rc) catch |e| switch (e) {
                error.Interrupted => continue,
                else => |other| return other,
            };
        }
    }

    fn send(fd: Handle, bytes: []const u8) Err!usize {
        while (true) {
            const rc = if (is_linux) linux.sendto(fd, bytes.ptr, bytes.len, send_flags, null, 0) else c.send(fd, bytes.ptr, bytes.len, send_flags);
            return result(rc) catch |e| switch (e) {
                error.Interrupted => continue,
                else => |other| return other,
            };
        }
    }

    /// Whether `fd` became ready within `timeout_ms`. A broken connection
    /// counts as ready: the read or write that follows says what happened.
    fn poll(fd: Handle, what: Ready, timeout_ms: i32) Err!bool {
        var fds = [_]posix.pollfd{.{
            .fd = fd,
            .events = switch (what) {
                .in => posix.POLL.IN,
                .out => posix.POLL.OUT,
            },
            .revents = 0,
        }};
        while (true) {
            const rc = if (is_linux) linux.poll(&fds, 1, timeout_ms) else c.poll(&fds, 1, timeout_ms);
            const n = result(rc) catch |e| switch (e) {
                error.Interrupted => continue,
                else => |other| return other,
            };
            return n != 0;
        }
    }

    /// The outcome of a connect that was still in progress.
    fn pendingError(fd: Handle) Err!void {
        var code: c_int = 0;
        var size: posix.socklen_t = @sizeOf(c_int);
        const rc = if (is_linux)
            linux.getsockopt(fd, SOL_SOCKET, posix.SO.ERROR, @ptrCast(&code), &size)
        else
            c.getsockopt(fd, SOL_SOCKET, posix.SO.ERROR, &code, &size);
        _ = try result(rc);
        if (code == 0) return;
        const e: posix.E = @fromBackingInt(@intCast(code));
        return switch (e) {
            .CONNREFUSED => error.ConnectionRefused,
            .CONNRESET, .CONNABORTED => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETUNREACH, .HOSTUNREACH, .NETDOWN, .HOSTDOWN => error.NetworkUnreachable,
            .ACCES, .PERM => error.AccessDenied,
            else => error.Unexpected,
        };
    }

    fn setOption(fd: Handle, level: i32, name: u32, value: c_int) Err!void {
        const rc = if (is_linux)
            linux.setsockopt(fd, level, name, @ptrCast(&value), @sizeOf(c_int))
        else
            c.setsockopt(fd, level, name, &value, @sizeOf(c_int));
        _ = try result(rc);
    }

    fn getOption(fd: Handle, level: i32, name: u32) Err!c_int {
        var value: c_int = 0;
        var size: posix.socklen_t = @sizeOf(c_int);
        const rc = if (is_linux)
            linux.getsockopt(fd, level, name, @ptrCast(&value), &size)
        else
            c.getsockopt(fd, level, name, &value, &size);
        _ = try result(rc);
        return value;
    }

    fn bind(fd: Handle, addr: *const Addr) Err!void {
        const rc = if (is_linux) linux.bind(fd, @ptrCast(addr), addr.len()) else c.bind(fd, @ptrCast(addr), addr.len());
        _ = try result(rc);
    }

    fn listen(fd: Handle, backlog: u31) Err!void {
        _ = try result(if (is_linux) linux.listen(fd, backlog) else c.listen(fd, backlog));
    }

    fn localAddress(fd: Handle, addr: *Addr) Err!void {
        var size: posix.socklen_t = @sizeOf(Addr);
        const rc = if (is_linux) linux.getsockname(fd, @ptrCast(addr), &size) else c.getsockname(fd, @ptrCast(addr), &size);
        _ = try result(rc);
    }

    fn peerAddress(fd: Handle, addr: *Addr) Err!void {
        var size: posix.socklen_t = @sizeOf(Addr);
        const rc = if (is_linux) linux.getpeername(fd, @ptrCast(addr), &size) else c.getpeername(fd, @ptrCast(addr), &size);
        _ = try result(rc);
    }

    fn accept(fd: Handle) Err!Handle {
        while (true) {
            const rc = if (is_linux) linux.accept4(fd, null, null, posix.SOCK.CLOEXEC) else c.accept(fd, null, null);
            const got: Handle = @intCast(result(rc) catch |e| switch (e) {
                error.Interrupted => continue,
                else => |other| return other,
            });
            if (!is_linux) prepare(got) catch {};
            return got;
        }
    }

    const Err = Error || error{Interrupted};
};

// ---- Windows ----

const winsock = struct {
    const In = std.os.windows.ws2_32.sockaddr.in;
    const In6 = std.os.windows.ws2_32.sockaddr.in6;
    const AF_INET: u32 = 2;
    const AF_INET6: u32 = 23;
    const SOCK_STREAM = 1;
    const IPPROTO_TCP: i32 = 6;
    const TCP_NODELAY: u32 = 1;
    const SOL_SOCKET: i32 = 0xffff;
    const SO_REUSEADDR: u32 = 4;
    const SO_REUSEPORT: ?u32 = null;
    /// ~SO_REUSEADDR
    const SO_EXCLUSIVEADDRUSE: u32 = 0xfffffffb;
    const SO_ERROR = 0x1007;
    const SD_BOTH = 2;
    const FIONBIO: i32 = @bitCast(@as(u32, 0x8004667E));
    const INVALID_SOCKET = ~@as(usize, 0);

    const POLLRDNORM = 0x0100;
    const POLLRDBAND = 0x0200;
    const POLLWRNORM = 0x0010;
    const PollFd = extern struct { fd: usize, events: i16, revents: i16 };

    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn WSAPoll(fds: [*]PollFd, n: u32, timeout: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: i32, arg: *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
    const ws = struct {
        extern "ws2_32" fn WSASocketW(af: c_int, kind: c_int, protocol: c_int, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) usize;
        extern "ws2_32" fn connect(s: usize, name: *const anyopaque, namelen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockopt(s: usize, level: c_int, name: c_int, value: [*]u8, len: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn setsockopt(s: usize, level: c_int, name: c_int, value: [*]const u8, len: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn bind(s: usize, name: *const anyopaque, namelen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn listen(s: usize, backlog: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, addrlen: ?*c_int) callconv(.winapi) usize;
        extern "ws2_32" fn getsockname(s: usize, name: *anyopaque, namelen: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getpeername(s: usize, name: *anyopaque, namelen: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn shutdown(s: usize, how: c_int) callconv(.winapi) c_int;
    };

    // A socket is a handle a started program inherits unless told not to
    // (std's spawn passes every inheritable handle on): a browser or an
    // MCP server harness starts would hold harness's listener and its open
    // connections, and keep the port after harness has gone. So none is
    // inheritable: made so, and an accepted one cleared.
    const WSA_FLAG_OVERLAPPED: u32 = 0x01;
    const WSA_FLAG_NO_HANDLE_INHERIT: u32 = 0x80;
    const HANDLE_FLAG_INHERIT: u32 = 0x1;
    extern "kernel32" fn SetHandleInformation(h: std.os.windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn GetHandleInformation(h: std.os.windows.HANDLE, flags: *u32) callconv(.winapi) std.os.windows.BOOL;

    /// Whether a program harness starts would inherit `s` (tests).
    fn inheritable(s: Handle) bool {
        var flags: u32 = HANDLE_FLAG_INHERIT;
        if (!GetHandleInformation(@ptrFromInt(s), &flags).toBool()) return true;
        return flags & HANDLE_FLAG_INHERIT != 0;
    }

    var started: std.atomic.Value(bool) = .init(false);

    /// Winsock wants to be asked for before its first use.
    fn startup() void {
        if (started.load(.acquire)) return;
        var data: [512]u8 align(8) = undefined;
        _ = WSAStartup(0x0202, &data);
        started.store(true, .release);
    }

    fn lastError() Error {
        return switch (WSAGetLastError()) {
            10035, 10036, 10037 => error.WouldBlock, // WSAEWOULDBLOCK, EINPROGRESS, EALREADY
            10061 => error.ConnectionRefused,
            // WSAENETRESET, ECONNABORTED, ECONNRESET, ESHUTDOWN
            10052, 10053, 10054, 10058 => error.ConnectionResetByPeer,
            10060 => error.ConnectionTimedOut,
            10050, 10051, 10064, 10065 => error.NetworkUnreachable,
            10048 => error.AddressInUse,
            10013 => error.AccessDenied,
            else => error.Unexpected,
        };
    }

    fn check(rc: c_int) Error!void {
        if (rc != 0) return lastError();
    }

    fn socket(fam: u32, non_blocking: bool) Error!Handle {
        startup();
        // (overlapped, as socket() makes them)
        const s = ws.WSASocketW(@intCast(fam), SOCK_STREAM, IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        if (s == INVALID_SOCKET) return lastError();
        errdefer close(s);
        if (non_blocking) try dontBlock(s);
        return s;
    }

    /// Reads and writes on `s` come back with WouldBlock instead of waiting.
    fn dontBlock(s: Handle) Error!void {
        var on: u32 = 1;
        try check(ioctlsocket(s, FIONBIO, &on));
    }

    fn close(s: Handle) void {
        _ = closesocket(s);
    }

    fn shutdown(s: Handle) void {
        _ = ws.shutdown(s, SD_BOTH);
    }

    fn shutdownSend(s: Handle) void {
        // SD_SEND
        _ = ws.shutdown(s, 1);
    }

    fn unixSocket() Error!Handle {
        return error.Unexpected;
    }

    fn unixBind(_: Handle, _: []const u8) Error!void {
        return error.Unexpected;
    }

    fn unixConnect(_: Handle, _: []const u8) Error!void {
        return error.Unexpected;
    }

    fn connect(s: Handle, addr: *const Addr) Error!void {
        try check(ws.connect(s, addr, @intCast(addr.len())));
    }

    fn recv(s: Handle, dest: []u8) Error!usize {
        const rc = ws.recv(s, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(i32))), 0);
        if (rc < 0) return lastError();
        return @intCast(rc);
    }

    /// What `recv` would give, left where it is (MSG_PEEK).
    fn peek(s: Handle, dest: []u8) Error!usize {
        const rc = ws.recv(s, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(i32))), 2);
        if (rc < 0) return lastError();
        return @intCast(rc);
    }

    fn send(s: Handle, bytes: []const u8) Error!usize {
        const rc = ws.send(s, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(i32))), 0);
        if (rc < 0) return lastError();
        return @intCast(rc);
    }

    fn poll(s: Handle, what: Ready, timeout_ms: i32) Error!bool {
        var fds = [_]PollFd{.{
            .fd = s,
            .events = switch (what) {
                .in => POLLRDNORM | POLLRDBAND,
                .out => POLLWRNORM,
            },
            .revents = 0,
        }};
        const n = WSAPoll(&fds, 1, timeout_ms);
        if (n < 0) return lastError();
        return n != 0;
    }

    /// The outcome of a connect that was still in progress.
    fn pendingError(s: Handle) Error!void {
        var code: c_int = 0;
        var size: c_int = @sizeOf(c_int);
        if (ws.getsockopt(s, SOL_SOCKET, SO_ERROR, @ptrCast(&code), &size) != 0) return error.ConnectionRefused;
        if (code != 0) return error.ConnectionRefused;
    }

    fn setOption(s: Handle, level: i32, name: u32, value: c_int) Error!void {
        // bits as they are: SO_EXCLUSIVEADDRUSE is a negative int
        try check(ws.setsockopt(s, level, @bitCast(name), @ptrCast(&value), @sizeOf(c_int)));
    }

    fn getOption(s: Handle, level: i32, name: u32) Error!c_int {
        var value: c_int = 0;
        var size: c_int = @sizeOf(c_int);
        try check(ws.getsockopt(s, level, @intCast(name), @ptrCast(&value), &size));
        return value;
    }

    fn bind(s: Handle, addr: *const Addr) Error!void {
        try check(ws.bind(s, addr, @intCast(addr.len())));
    }

    fn listen(s: Handle, backlog: u31) Error!void {
        try check(ws.listen(s, backlog));
    }

    fn localAddress(s: Handle, addr: *Addr) Error!void {
        var size: c_int = @sizeOf(Addr);
        try check(ws.getsockname(s, addr, &size));
    }

    fn peerAddress(s: Handle, addr: *Addr) Error!void {
        var size: c_int = @sizeOf(Addr);
        try check(ws.getpeername(s, addr, &size));
    }

    fn accept(s: Handle) Error!Handle {
        const got = ws.accept(s, null, null);
        if (got == INVALID_SOCKET) return lastError();
        _ = SetHandleInformation(@ptrFromInt(got), HANDLE_FLAG_INHERIT, 0);
        return got;
    }
};

test "a_listener_waits_for_a_connection_only_so_long" {
    const l = try Listener.openExclusive(0);
    defer l.close();
    const t0 = nowNs(std.testing.io);
    try std.testing.expectEqual(null, try l.acceptWithin(std.testing.io, 150, null));
    const took_ms = @divFloor(nowNs(std.testing.io) - t0, std.time.ns_per_ms);
    if (took_ms < 100 or took_ms > 2000) std.debug.print("a wait of 150 ms took {d} ms\n", .{took_ms});
    try std.testing.expect(took_ms >= 100 and took_ms < 2000);
    const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
    defer closeHandle(there);
    const here = (try l.acceptWithin(std.testing.io, 2000, null)) orelse return error.TestUnexpectedResult;
    closeHandle(here);
    var stop: std.atomic.Value(bool) = .init(true);
    try std.testing.expectEqual(null, try l.acceptWithin(std.testing.io, 5000, &stop));
}

test "ended_tells_a_close_from_more_bytes" {
    const io = std.testing.io;
    const l = try Listener.open(0);
    defer l.close();
    const there = try connect(io, "127.0.0.1", l.port, 1000);
    const here = try l.accept();
    defer closeHandle(here);
    try std.testing.expect(!ended(here));
    // more bytes are no end, before they are read or after
    try std.testing.expectEqual(1, try sys.send(there, "x"));
    var waited: u32 = 0;
    while (!readableNow(here) and waited < 2000) : (waited += 5) io.sleep(.fromMilliseconds(5), .awake) catch {};
    try std.testing.expect(readableNow(here));
    try std.testing.expect(!ended(here));
    var one: [1]u8 = undefined;
    try std.testing.expectEqual(1, try sys.recv(here, &one));
    try std.testing.expect(!ended(here));
    // the other side closes
    closeHandle(there);
    waited = 0;
    while (!ended(here) and waited < 2000) : (waited += 5) io.sleep(.fromMilliseconds(5), .awake) catch {};
    try std.testing.expect(ended(here));
}

test "no_socket_is_inherited_by_what_harness_starts_windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const l = try Listener.open(0);
    defer l.close();
    const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
    defer closeHandle(there);
    const here = try l.accept();
    defer closeHandle(here);
    // the listener, a connection made, and one accepted
    try std.testing.expect(!sys.inheritable(l.handle));
    try std.testing.expect(!sys.inheritable(there));
    try std.testing.expect(!sys.inheritable(here));
}

test "a_side_that_never_reads_holds_its_writer_only_so_long" {
    const l = try Listener.open(0);
    defer l.close();
    const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
    // Closed after a while, so that a writer without a limit fails the test
    // instead of holding it.
    const Late = struct {
        fn run(h: Handle) void {
            std.testing.io.sleep(.fromMilliseconds(6000), .awake) catch {};
            closeHandle(h);
        }
    };
    const th = try std.Thread.spawn(.{}, Late.run, .{there});
    defer th.join();
    const here = try l.accept();
    defer closeHandle(here);
    var rbuf: [16]u8 = undefined;
    var wbuf: [16]u8 = undefined;
    var s: Socket = undefined;
    s.init(std.testing.io, here, &rbuf, &wbuf, 300);
    const t0 = nowNs(std.testing.io);
    const lot = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(lot);
    @memset(lot, 'x');
    // more than any system keeps for a connection
    for (0..64) |_| s.writer.writeAll(lot) catch break;
    try std.testing.expect(s.timed_out);
    try std.testing.expect(@divFloor(nowNs(std.testing.io) - t0, std.time.ns_per_ms) < 5000);
}

test "an_accepted_connection_sends_small_writes_at_once" {
    // A stream of tokens is many small writes. Held back until the other
    // side confirms the one before, each can arrive tens of ms late.
    const l = try Listener.open(0);
    defer l.close();
    const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
    defer closeHandle(there);
    const here = try l.accept();
    defer closeHandle(here);
    try std.testing.expect(try sys.getOption(here, sys.IPPROTO_TCP, sys.TCP_NODELAY) != 0);
    try std.testing.expect(try sys.getOption(there, sys.IPPROTO_TCP, sys.TCP_NODELAY) != 0);
}

test "the_address_at_the_other_end_is_told" {
    const l = try Listener.open(0);
    defer l.close();
    const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
    const here = try l.accept();
    defer closeHandle(here);
    const from = peer(here).?;
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 127, 0, 0, 1 }, from[10..]);
    closeHandle(there);
}

/// Closes `h` so that the other side is reset, not told of an end.
fn closeWithReset(h: Handle) void {
    // SO_LINGER: on, and no time at all
    const at_once = if (is_windows) [2]u16{ 1, 0 } else [2]c_int{ 1, 0 };
    const size = @sizeOf(@TypeOf(at_once));
    if (is_windows) {
        _ = sys.ws.setsockopt(h, sys.SOL_SOCKET, 0x80, @ptrCast(&at_once), size);
    } else if (is_linux) {
        _ = sys.linux.setsockopt(h, sys.SOL_SOCKET, posix.SO.LINGER, @ptrCast(&at_once), size);
    } else {
        _ = sys.c.setsockopt(h, sys.SOL_SOCKET, posix.SO.LINGER, @ptrCast(&at_once), size);
    }
    closeHandle(h);
}

test "of_one_that_is_gone_the_address_is_told_or_nothing_is" {
    const l = try Listener.open(0);
    defer l.close();
    for (0..20) |_| {
        const there = try connect(std.testing.io, "127.0.0.1", l.port, 1000);
        closeWithReset(there);
        const here = l.accept() catch continue;
        defer closeHandle(here);
        const from = peer(here) orelse continue;
        try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 127, 0, 0, 1 }, from[10..]);
    }
}
