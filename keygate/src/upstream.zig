//! One request to the real service and its whole answer: a new connection
//! each time, https checked against the system's certificates.
const std = @import("std");
const sock = @import("sock.zig");
const rules = @import("rules.zig");
const httpguard = @import("wallet").httpguard;
const Io = std.Io;
const tls = std.crypto.tls;

pub const Error = error{
    Timeout,
    ConnectFailed,
    TlsFailed,
    CertificateRejected,
    BadResponse,
    /// The service sent its answer compressed despite being asked not to,
    /// so it can't be checked for the secret.
    Compressed,
    TooLarge,
    OutOfMemory,
};

/// The system's certificates, read once.
pub const Certs = struct {
    gpa: std.mem.Allocator,
    bundle: ?std.crypto.Certificate.Bundle = null,
    lock: Io.RwLock = .init,
    mutex: Io.Mutex = .init,

    fn get(c: *Certs, io: Io) !*std.crypto.Certificate.Bundle {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        if (c.bundle == null) {
            var b: std.crypto.Certificate.Bundle = .empty;
            try b.rescan(c.gpa, io, Io.Clock.real.now(io));
            c.bundle = b;
        }
        return &c.bundle.?;
    }

    pub fn deinit(c: *Certs) void {
        if (c.bundle) |*b| b.deinit(c.gpa);
    }
};

pub const Response = struct {
    status: u16,
    /// Pairs of name and value, in the order they came.
    headers: []std.http.Header,
    body: []u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(r: *Response) void {
        r.arena.deinit();
    }
};

pub const Limits = struct {
    idle_ms: u32 = 60_000,
    total_ms: u32 = 600_000,
    max_body: usize = 64 * 1024 * 1024,
};

const buf_len = 64 * 1024;

/// Sends `head` (the request line and headers, ending in an empty line)
/// and `body`, and reads the answer whole.
pub fn exchange(gpa: std.mem.Allocator, io: Io, certs: *Certs, up: rules.Upstream, method: std.http.Method, head: []const u8, body: []const u8, limits: Limits) Error!Response {
    const handle = sock.connect(io, up.host, up.port, limits.idle_ms) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else if (e == error.ConnectionTimedOut) error.Timeout else error.ConnectFailed;
    };
    var s: sock.Socket = undefined;
    const mem = gpa.alloc(u8, 4 * buf_len) catch {
        sock.closeHandle(handle);
        return error.OutOfMemory;
    };
    defer gpa.free(mem);
    s.init(io, handle, mem[0..buf_len], mem[buf_len..][0..buf_len], limits.idle_ms);
    defer s.close();
    s.setLimits(limits.idle_ms, limits.total_ms);

    var tls_client: ?tls.Client = null;
    if (up.https) {
        const bundle = certs.get(io) catch return error.TlsFailed;
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        io.randomSecure(&entropy) catch return error.TlsFailed;
        tls_client = tls.Client.init(&s.reader, &s.writer, .{
            .host = .{ .explicit = up.host },
            .ca = .{ .bundle = .{ .gpa = certs.gpa, .io = io, .lock = &certs.lock, .bundle = bundle } },
            .entropy = &entropy,
            .realtime_now = Io.Clock.real.now(io),
            .read_buffer = mem[2 * buf_len ..][0..buf_len],
            // one TLS record's worth, never more: std's flush (Zig 0.17.1)
            // encrypts what fits the socket's buffer and forgets the rest,
            // so a request a few bytes short of a full buffer lost its end
            .write_buffer = mem[3 * buf_len ..][0..tls.max_ciphertext_inner_record_len],
            // lengths in the answer tell a cut-off one apart
            .allow_truncation_attacks = true,
        }) catch |e| {
            if (s.timed_out) return error.Timeout;
            if (e == error.TlsCertificateNotVerified or std.mem.startsWith(u8, @errorName(e), "Certificate")) return error.CertificateRejected;
            return error.TlsFailed;
        };
    }
    const in: *Io.Reader = if (tls_client) |*c| &c.reader else &s.reader;
    const out: *Io.Writer = if (tls_client) |*c| &c.writer else &s.writer;

    out.writeAll(head) catch return failed(&s);
    out.writeAll(body) catch return failed(&s);
    if (tls_client) |*c| c.writer.flush() catch return failed(&s);
    s.writer.flush() catch return failed(&s);

    var reader: std.http.Reader = .{ .in = in, .state = .ready, .interface = undefined, .max_head_len = buf_len, .side = .response };
    var head_bytes: []const u8 = undefined;
    var parsed: std.http.Client.Response.Head = undefined;
    while (true) {
        head_bytes = reader.receiveHead() catch |e| switch (e) {
            error.HttpHeadersOversize => return error.BadResponse,
            else => return failed(&s),
        };
        if (!httpguard.wholeHead(head_bytes)) return error.BadResponse;
        parsed = std.http.Client.Response.Head.parse(head_bytes) catch |e| switch (e) {
            error.HttpContentEncodingUnsupported => return error.Compressed,
            else => return error.BadResponse,
        };
        if (parsed.status == .@"continue") {
            reader.state = .ready;
            continue;
        }
        break;
    }
    if (parsed.content_encoding != .identity) return error.Compressed;

    var resp: Response = .{ .status = @backingInt(parsed.status), .headers = &.{}, .body = &.{}, .arena = .init(gpa) };
    errdefer resp.arena.deinit();
    const a = resp.arena.allocator();
    var hs: std.ArrayList(std.http.Header) = .empty;
    var it = parsed.iterateHeaders();
    while (it.next()) |h| try hs.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
    resp.headers = hs.items;

    const no_body = method == .HEAD or parsed.status == .no_content or parsed.status == .not_modified or (resp.status >= 100 and resp.status < 200);
    if (!no_body) {
        var tbuf: [buf_len]u8 = undefined;
        const br = httpguard.bodyReader(&reader, &tbuf, parsed.transfer_encoding, parsed.content_length);
        resp.body = br.allocRemaining(a, .limited(limits.max_body)) catch |e| switch (e) {
            error.StreamTooLong => return error.TooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return failed(&s),
        };
    }
    return resp;
}

fn failed(s: *sock.Socket) Error {
    return if (s.timed_out) error.Timeout else error.BadResponse;
}

const testing = std.testing;

/// A server that answers each connection with the next of `answers`, as it
/// is, and closes it.
const Raw = struct {
    l: sock.Listener,
    answers: []const []const u8,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(r: *Raw, answers: []const []const u8) !void {
        r.* = .{ .l = try sock.Listener.open(0), .answers = answers };
        r.thread = try std.Thread.spawn(.{}, run, .{r});
    }

    fn run(r: *Raw) void {
        for (r.answers) |answer| {
            const h = r.l.accept() catch return;
            defer sock.closeHandle(h);
            if (r.stopping.load(.acquire)) return;
            var rbuf: [4096]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var sk: sock.Socket = undefined;
            sk.init(testing.io, h, &rbuf, &wbuf, 5000);
            while (std.mem.indexOf(u8, sk.reader.buffered(), "\r\n\r\n") == null) sk.reader.fillMore() catch break;
            sk.writer.writeAll(answer) catch continue;
            sk.writer.flush() catch continue;
        }
    }

    fn stop(r: *Raw) void {
        // it may still wait for a connection, when a test failed early
        r.stopping.store(true, .release);
        if (sock.connect(testing.io, "127.0.0.1", r.l.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        r.thread.join();
        r.l.close();
    }
};

const chunked_head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\n\r\n";
/// Answers that make no sense.
const nonsense = [_][]const u8{
    // chunks as long as a number goes, and longer
    chunked_head ++ "fffffffffffffffe\r\nabc\r\n0\r\n\r\n",
    chunked_head ++ "ffffffffffffffff\r\nabc\r\n0\r\n\r\n",
    chunked_head ++ "10000000000000000\r\nabc\r\n0\r\n\r\n",
    chunked_head ++ "3\r\nabcX\r\n0\r\n\r\n",
    chunked_head ++ "3\r\nabc\r\n",
    // heads that end in bare line feeds
    "HTTP/1.1 200 OK\r\nA: b\n\n",
    "HTTP/1.1 200 OK\n\n",
    "\x00\r\n\r\n",
};

/// Heads that the library takes to end before their end, at one place in them
/// or another: which one depends on the processor. An error or an answer, and
/// nothing worse.
const early = early: {
    @setEvalBranchQuota(10_000);
    const as: [64]u8 = @splat('a');
    var out: [as.len][]const u8 = undefined;
    for (&out, 0..) |*o, n| o.* = "HTTP/1.1 200 OK\r\nX: " ++ as[0..n] ++ "\r\x03\r\n0\r\n\r\n";
    break :early out;
};

test "an answer that makes no sense is an error" {
    var srv: Raw = undefined;
    try srv.start(&(nonsense ++ early ++ [_][]const u8{chunked_head ++ "3;a=b\r\nabc\r\n2\r\nde\r\n0\r\nX: y\r\n\r\n"}));
    defer srv.stop();
    var certs: Certs = .{ .gpa = testing.allocator };
    defer certs.deinit();
    const up: rules.Upstream = .{ .https = false, .host = "127.0.0.1", .port = srv.l.port, .base = "" };
    const head = "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
    for (nonsense ++ early, 0..) |_, i| {
        errdefer std.debug.print("answer {d}\n", .{i});
        if (exchange(testing.allocator, testing.io, &certs, up, .GET, head, "", .{})) |got| {
            var r = got;
            r.deinit();
            if (i < nonsense.len) return error.TakenForAnAnswer;
        } else |_| {}
    }
    var got = try exchange(testing.allocator, testing.io, &certs, up, .GET, head, "", .{});
    defer got.deinit();
    try testing.expectEqualStrings("abcde", got.body);
}
