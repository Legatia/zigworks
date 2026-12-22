//! A small HTTP/1.1 client for talking to model servers: JSON requests,
//! answers read whole or as they arrive (for streamed answers), time limits
//! on everything, https, and one kept-open connection per client.
const std = @import("std");
const sock = @import("sock.zig");
const httpguard = @import("httpguard.zig");
const Io = std.Io;
const tls = std.crypto.tls;

pub const Error = error{
    /// The server didn't answer, or stopped answering, within the limits.
    Timeout,
    /// No connection could be opened.
    ConnectFailed,
    /// The connection ended before the answer was complete.
    ConnectionClosed,
    /// The https handshake failed for another reason than the certificate.
    TlsFailed,
    /// The server's https certificate was not accepted.
    CertificateRejected,
    /// What came back isn't HTTP as this client understands it.
    BadResponse,
    BadUrl,
    OutOfMemory,
};

/// Where a server is: parsed from "http://host:port/prefix".
pub const Target = struct {
    https: bool,
    host: []const u8,
    port: u16,
    /// Path before "/v1/...": "" for most servers.
    prefix: []const u8,

    /// Accepts "host:port", "http://host:port", and a trailing "/" or "/v1".
    /// The result points into `url`.
    pub fn parse(url: []const u8) Error!Target {
        var rest = url;
        var https = false;
        if (std.mem.startsWith(u8, rest, "https://")) {
            https = true;
            rest = rest[8..];
        } else if (std.mem.startsWith(u8, rest, "http://")) {
            rest = rest[7..];
        } else if (std.mem.indexOf(u8, rest, "://") != null) return error.BadUrl;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        var authority = rest[0..slash];
        var prefix = rest[slash..];
        while (std.mem.endsWith(u8, prefix, "/")) prefix = prefix[0 .. prefix.len - 1];
        if (std.mem.endsWith(u8, prefix, "/v1")) prefix = prefix[0 .. prefix.len - 3];
        if (std.mem.indexOfAny(u8, prefix, "?# \r\n") != null) return error.BadUrl;
        var port: u16 = if (https) 443 else 80;
        if (std.mem.startsWith(u8, authority, "[")) {
            // [::1]:8080
            const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.BadUrl;
            const after = authority[close + 1 ..];
            if (after.len > 0) {
                if (after[0] != ':') return error.BadUrl;
                port = std.fmt.parseInt(u16, after[1..], 10) catch return error.BadUrl;
            }
            authority = authority[1..close];
        } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.BadUrl;
            authority = authority[0..colon];
        }
        if (authority.len == 0 or port == 0) return error.BadUrl;
        for (authority) |ch| if (ch <= ' ' or ch == '@' or ch >= 0x7f) return error.BadUrl;
        return .{ .https = https, .host = authority, .port = port, .prefix = prefix };
    }
};

pub const Limits = struct {
    /// Longest wait for the connection to open and for each read to bring
    /// something.
    idle_ms: u32 = 30_000,
    /// Longest the whole exchange may take; null: no limit.
    total_ms: ?u32 = null,
};

pub const Request = struct {
    method: enum { GET, POST } = .POST,
    /// Path after the target's prefix, as "/v1/models".
    path: []const u8,
    /// JSON to send.
    body: ?[]const u8 = null,
    /// Sent as "Authorization: Bearer ...".
    key: ?[]const u8 = null,
    limits: Limits = .{},
};

const read_buf_len = 64 * 1024;
const write_buf_len = 32 * 1024;
/// How much of a request waits unencrypted: one TLS record's worth, never
/// more. std's `tls.Client` flush (Zig 0.17.1) encrypts as much of what
/// waits as fits the socket's buffer and forgets the rest; with 32 KB
/// waiting, a request of 32,725 to 32,768 bytes (head and body) lost its
/// last bytes, and the server waited for them until it closed. One record
/// always fits: the flush asks the socket's buffer for a whole record's
/// room first. (Found with harness against a real model, 2026-11-26.)
const tls_plain_out_len = tls.max_ciphertext_inner_record_len;
const body_buf_len = 32 * 1024;

const Conn = struct {
    s: sock.Socket,
    tls_client: ?tls.Client,
    reader: std.http.Reader,
    mem: []u8,
    /// The answer said the connection stays open.
    keep: bool = false,

    fn in(c: *Conn) *Io.Reader {
        return if (c.tls_client) |*t| &t.reader else &c.s.reader;
    }

    fn out(c: *Conn) *Io.Writer {
        return if (c.tls_client) |*t| &t.writer else &c.s.writer;
    }

    fn flush(c: *Conn) !void {
        if (c.tls_client) |*t| try t.writer.flush();
        try c.s.writer.flush();
    }
};

/// Why a handshake failed: the certificate was refused, or anything else.
fn tlsFailure(e: anyerror) Error {
    if (e == error.TlsCertificateNotVerified or std.mem.startsWith(u8, @errorName(e), "Certificate")) return error.CertificateRejected;
    return error.TlsFailed;
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: Io,
    target: Target,
    /// Accept any https certificate (self-signed internal servers).
    insecure: bool = false,
    user_agent: []const u8 = "llmcheck",
    conn: ?*Conn = null,
    ca: ?std.crypto.Certificate.Bundle = null,
    ca_lock: Io.RwLock = .init,
    /// More about the last error than its name says.
    detail: ?anyerror = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, target: Target) Client {
        return .{ .gpa = gpa, .io = io, .target = target };
    }

    pub fn deinit(c: *Client) void {
        c.drop();
        if (c.ca) |*b| b.deinit(c.gpa);
        c.ca = null;
    }

    fn drop(c: *Client) void {
        const conn = c.conn orelse return;
        conn.s.close();
        c.gpa.free(conn.mem);
        c.gpa.destroy(conn);
        c.conn = null;
    }

    fn open(c: *Client, limits: Limits) Error!*Conn {
        const t = c.target;
        const handle = sock.connect(c.io, t.host, t.port, limits.idle_ms) catch |e| {
            c.detail = e;
            return if (e == error.OutOfMemory) error.OutOfMemory else if (e == error.ConnectionTimedOut) error.Timeout else error.ConnectFailed;
        };
        errdefer sock.closeHandle(handle);
        const conn = try c.gpa.create(Conn);
        errdefer c.gpa.destroy(conn);
        // One block: socket in, socket out, and for https the two buffers
        // for the decrypted side.
        const n = read_buf_len + write_buf_len + if (t.https) read_buf_len + write_buf_len else @as(usize, 0);
        const mem = try c.gpa.alloc(u8, n);
        errdefer c.gpa.free(mem);
        conn.mem = mem;
        conn.keep = false;
        conn.tls_client = null;
        conn.s.init(c.io, handle, mem[0..read_buf_len], mem[read_buf_len..][0..write_buf_len], limits.idle_ms);
        conn.s.setLimits(limits.idle_ms, limits.total_ms);
        if (t.https) {
            const plain = mem[read_buf_len + write_buf_len ..];
            if (!c.insecure and c.ca == null) {
                var bundle: std.crypto.Certificate.Bundle = .empty;
                bundle.rescan(c.gpa, c.io, Io.Clock.real.now(c.io)) catch |e| {
                    c.detail = e;
                    return error.TlsFailed;
                };
                c.ca = bundle;
            }
            // what the handshake's keys are made from
            var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
            c.io.randomSecure(&entropy) catch |e| {
                c.detail = e;
                return error.TlsFailed;
            };
            conn.tls_client = tls.Client.init(&conn.s.reader, &conn.s.writer, .{
                .host = if (c.insecure) .no_verification else .{ .explicit = t.host },
                .ca = if (c.insecure) .no_verification else .{ .bundle = .{
                    .gpa = c.gpa,
                    .io = c.io,
                    .lock = &c.ca_lock,
                    .bundle = &c.ca.?,
                } },
                .entropy = &entropy,
                .realtime_now = Io.Clock.real.now(c.io),
                .read_buffer = plain[0..read_buf_len],
                .write_buffer = plain[read_buf_len..][0..tls_plain_out_len],
                // HTTP says how long each answer is, so a cut-off one is noticed.
                .allow_truncation_attacks = true,
            }) catch |e| {
                c.detail = conn.s.err orelse e;
                return if (conn.s.timed_out) error.Timeout else tlsFailure(e);
            };
        }
        conn.reader = .{ .in = conn.in(), .state = .ready, .interface = undefined, .max_head_len = read_buf_len, .side = .response };
        return conn;
    }

    fn failure(c: *Client, conn: *Conn, fallback: Error) Error {
        if (conn.s.timed_out) return error.Timeout;
        if (conn.s.err) |e| c.detail = e;
        return fallback;
    }

    /// Sends `req` and reads the answer's status line and headers. Call
    /// `Response.deinit` when done with it.
    pub fn send(c: *Client, req: Request) Error!Response {
        c.detail = null;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const reused = c.conn != null;
            const conn = c.conn orelse try c.open(req.limits);
            c.conn = conn;
            if (reused) conn.s.setLimits(req.limits.idle_ms, req.limits.total_ms);
            if (c.exchange(conn, req)) |resp| {
                return resp;
            } else |e| {
                const timed_out = conn.s.timed_out;
                c.drop();
                // A kept connection the server closed meanwhile: once more
                // on a new one.
                if (reused and attempt == 0 and !timed_out and e == error.ConnectionClosed) continue;
                return e;
            }
        }
    }

    fn exchange(c: *Client, conn: *Conn, req: Request) Error!Response {
        const t = c.target;
        const w = conn.out();
        writeHead(w, t, req, c.user_agent) catch return c.failure(conn, error.ConnectionClosed);
        if (req.body) |b| w.writeAll(b) catch return c.failure(conn, error.ConnectionClosed);
        conn.flush() catch return c.failure(conn, error.ConnectionClosed);

        var head_bytes: []const u8 = undefined;
        var head: std.http.Client.Response.Head = undefined;
        while (true) {
            head_bytes = conn.reader.receiveHead() catch |e| switch (e) {
                error.HttpConnectionClosing, error.HttpRequestTruncated => return c.failure(conn, error.ConnectionClosed),
                error.ReadFailed => return c.failure(conn, error.ConnectionClosed),
                error.HttpHeadersOversize => return error.BadResponse,
            };
            if (!httpguard.wholeHead(head_bytes)) return error.BadResponse;
            head = std.http.Client.Response.Head.parse(head_bytes) catch |e| {
                c.detail = e;
                return error.BadResponse;
            };
            if (head.status == .@"continue") {
                conn.reader.state = .ready;
                continue;
            }
            break;
        }
        var resp: Response = .{
            .client = c,
            .status = @backingInt(head.status),
            .body = undefined,
            .body_buf = undefined,
        };
        if (head.content_type) |ct| {
            const n = @min(ct.len, resp.content_type_buf.len);
            @memcpy(resp.content_type_buf[0..n], ct[0..n]);
            resp.content_type_len = n;
        }
        conn.keep = head.keep_alive;
        const no_body = req.method == .GET and head.content_length == null and head.transfer_encoding == .none and head.keep_alive;
        const buf = try c.gpa.alloc(u8, body_buf_len);
        resp.body_buf = buf;
        resp.body = if (no_body or head.status == .no_content or head.status == .not_modified)
            httpguard.bodyReader(&conn.reader, buf, .none, 0)
        else
            httpguard.bodyReader(&conn.reader, buf, head.transfer_encoding, head.content_length);
        return resp;
    }
};

fn writeHead(w: *Io.Writer, t: Target, req: Request, user_agent: []const u8) !void {
    try w.print("{s} {s}{s} HTTP/1.1\r\n", .{ @tagName(req.method), t.prefix, req.path });
    const default_port: u16 = if (t.https) 443 else 80;
    const v6 = std.mem.indexOfScalar(u8, t.host, ':') != null;
    try w.print("Host: {s}{s}{s}", .{ if (v6) "[" else "", t.host, if (v6) "]" else "" });
    if (t.port != default_port) try w.print(":{d}", .{t.port});
    try w.print("\r\nUser-Agent: {s}\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: keep-alive\r\n", .{user_agent});
    if (req.key) |k| try w.print("Authorization: Bearer {s}\r\n", .{k});
    if (req.body) |b| try w.print("Content-Type: application/json\r\nContent-Length: {d}\r\n", .{b.len});
    try w.writeAll("\r\n");
}

pub const Response = struct {
    client: *Client,
    status: u16,
    body: *Io.Reader,
    body_buf: []u8,
    content_type_buf: [96]u8 = undefined,
    content_type_len: usize = 0,
    ended: bool = false,

    pub fn contentType(r: *const Response) []const u8 {
        return r.content_type_buf[0..r.content_type_len];
    }

    /// The next part of the body as soon as any of it has arrived; null at
    /// its end. The bytes are valid until the next call.
    pub fn next(r: *Response) Error!?[]const u8 {
        if (r.ended) return null;
        const conn = r.client.conn orelse return error.ConnectionClosed;
        const got = r.body.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => {
                r.ended = true;
                return null;
            },
            error.ReadFailed => return r.client.failure(conn, error.ConnectionClosed),
        };
        r.body.toss(got.len);
        return got;
    }

    /// The whole body, at most `max` bytes of it. Caller frees.
    pub fn readAll(r: *Response, gpa: std.mem.Allocator, max: usize) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        while (try r.next()) |part| {
            if (out.items.len + part.len > max) return error.BadResponse;
            try out.appendSlice(gpa, part);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Keeps the connection for the next request when the body was read to
    /// its end and the server leaves it open; closes it otherwise.
    pub fn deinit(r: *Response) void {
        const c = r.client;
        c.gpa.free(r.body_buf);
        const conn = c.conn orelse return;
        if (!(r.ended and conn.keep and conn.reader.state == .ready)) c.drop();
    }
};

/// Sends `req` and returns status and whole body. Caller frees `body`.
pub const Answer = struct { status: u16, body: []u8 };

pub fn fetch(c: *Client, gpa: std.mem.Allocator, req: Request) Error!Answer {
    var resp = try c.send(req);
    defer resp.deinit();
    const body = try resp.readAll(gpa, 64 * 1024 * 1024);
    return .{ .status = resp.status, .body = body };
}

// ---- tests ----

const testing = std.testing;

test "a_server_address_is_split_into_its_parts" {
    const a = try Target.parse("http://localhost:8080");
    try testing.expectEqualStrings("localhost", a.host);
    try testing.expectEqual(@as(u16, 8080), a.port);
    try testing.expect(!a.https);
    try testing.expectEqualStrings("", a.prefix);

    const b = try Target.parse("https://llm.example.com/v1/");
    try testing.expect(b.https);
    try testing.expectEqual(@as(u16, 443), b.port);
    try testing.expectEqualStrings("", b.prefix);

    const c = try Target.parse("10.0.0.5:11434/api/proxy/v1");
    try testing.expectEqualStrings("10.0.0.5", c.host);
    try testing.expectEqual(@as(u16, 11434), c.port);
    try testing.expectEqualStrings("/api/proxy", c.prefix);

    const d = try Target.parse("http://[::1]:8000");
    try testing.expectEqualStrings("::1", d.host);
    try testing.expectEqual(@as(u16, 8000), d.port);
}

test "addresses_that_are_not_servers_are_refused" {
    try testing.expectError(error.BadUrl, Target.parse("ftp://host/x"));
    try testing.expectError(error.BadUrl, Target.parse("http://"));
    try testing.expectError(error.BadUrl, Target.parse("http://host:notaport"));
    try testing.expectError(error.BadUrl, Target.parse("http://user@host:80"));
    try testing.expectError(error.BadUrl, Target.parse("http://host/path?x=1"));
}

const fake = @import("fake.zig");

fn testClient(port: u16) Client {
    return Client.init(testing.allocator, testing.io, .{ .https = false, .host = "127.0.0.1", .port = port, .prefix = "" });
}

test "a_request_gets_its_answer_and_the_connection_is_kept_for_the_next" {
    const server = try fake.Server.start(testing.io, .{}, 0);
    defer server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    for (0..3) |_| {
        const a = try fetch(&c, testing.allocator, .{ .method = .GET, .path = "/v1/models" });
        defer testing.allocator.free(a.body);
        try testing.expectEqual(@as(u16, 200), a.status);
        try testing.expect(std.mem.indexOf(u8, a.body, "\"fake-1\"") != null);
    }
    const a = try fetch(&c, testing.allocator, .{ .path = "/v1/chat/completions", .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello there\"}],\"temperature\":0}" });
    defer testing.allocator.free(a.body);
    try testing.expectEqual(@as(u16, 200), a.status);
    try testing.expect(std.mem.indexOf(u8, a.body, "\"finish_reason\":\"stop\"") != null);
    // four requests, one connection
    try testing.expectEqual(@as(u32, 4), server.requests.load(.acquire));
    try testing.expectEqual(@as(u32, 1), server.active.load(.acquire));
}

test "a_streamed_answer_arrives_piece_by_piece_not_all_at_the_end" {
    const server = try fake.Server.start(testing.io, .{ .token_delay_ms = 40 }, 0);
    defer server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    const timer = sock.Timer.start(testing.io);
    var resp = try c.send(.{ .path = "/v1/chat/completions", .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"temperature\":0,\"max_tokens\":6,\"stream\":true}" });
    defer resp.deinit();
    try testing.expectEqualStrings("text/event-stream", resp.contentType());
    var parts: usize = 0;
    var first_ms: u64 = 0;
    var second_ms: u64 = 0;
    while (try resp.next()) |part| {
        if (std.mem.indexOf(u8, part, "\"content\":\"") != null and std.mem.indexOf(u8, part, "\"content\":\"\"") == null) {
            if (first_ms == 0) first_ms = timer.read() / std.time.ns_per_ms else if (second_ms == 0) second_ms = timer.read() / std.time.ns_per_ms;
        }
        parts += 1;
    }
    const total_ms = timer.read() / std.time.ns_per_ms;
    try testing.expect(parts >= 6);
    // six tokens 40 ms apart: the first long before the last
    try testing.expect(total_ms >= 230);
    try testing.expect(first_ms >= 35 and first_ms + 80 <= total_ms);
    try testing.expect(second_ms >= 70);
}

test "the_stand_in_server_can_be_stopped_while_an_answer_is_on_its_way" {
    const server = try fake.Server.start(testing.io, .{ .token_delay_ms = 20 }, 0);
    var stopped = false;
    defer if (!stopped) server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    var resp = try c.send(.{
        .path = "/v1/chat/completions",
        .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"temperature\":0,\"max_tokens\":40,\"stream\":true}",
        .limits = .{ .idle_ms = 2000 },
    });
    defer resp.deinit();
    try testing.expect((try resp.next()) != null);
    // the server is still writing: its next piece meets a socket that was shut
    server.stop();
    stopped = true;
    var parts: usize = 1;
    while (resp.next() catch null) |_| parts += 1;
    try testing.expect(parts < 40);
}

test "a_server_that_stops_answering_is_given_up_on" {
    const server = try fake.Server.start(testing.io, .{ .hang = true }, 0);
    defer server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    const timer = sock.Timer.start(testing.io);
    const r = c.send(.{ .path = "/v1/chat/completions", .body = "{\"messages\":[]}", .limits = .{ .idle_ms = 150 } });
    try testing.expectError(error.Timeout, r);
    const ms = timer.read() / std.time.ns_per_ms;
    try testing.expect(ms >= 140 and ms < 1500);
}

test "a_slow_answer_is_cut_off_at_the_total_time_allowed" {
    const server = try fake.Server.start(testing.io, .{ .token_delay_ms = 50 }, 0);
    defer server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    const timer = sock.Timer.start(testing.io);
    var resp = try c.send(.{
        .path = "/v1/chat/completions",
        .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"temperature\":0,\"max_tokens\":40,\"stream\":true}",
        .limits = .{ .idle_ms = 1000, .total_ms = 300 },
    });
    defer resp.deinit();
    const r = resp.readAll(testing.allocator, 1 << 20);
    try testing.expectError(error.Timeout, r);
    const ms = timer.read() / std.time.ns_per_ms;
    try testing.expect(ms >= 280 and ms < 1500);
}

test "nothing_listening_is_reported_as_no_connection" {
    // a port that was free a moment ago
    const server = try fake.Server.start(testing.io, .{}, 0);
    const port = server.port;
    server.stop();
    var c = testClient(port);
    defer c.deinit();
    // the time allowed is long: Windows reports a refusal only after a while
    try testing.expectError(error.ConnectFailed, c.send(.{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } }));
}

fn httpsClient(host: []const u8, port: u16) Client {
    return Client.init(testing.allocator, testing.io, .{ .https = true, .host = host, .port = port, .prefix = "" });
}

test "https_with_insecure_takes_a_self_signed_certificate_and_keeps_the_connection" {
    const server = try fake.Server.start(testing.io, .{ .tls = true }, 0);
    defer server.stop();
    var c = httpsClient("127.0.0.1", server.port);
    c.insecure = true;
    defer c.deinit();
    for (0..2) |_| {
        const a = try fetch(&c, testing.allocator, .{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } });
        defer testing.allocator.free(a.body);
        try testing.expectEqual(@as(u16, 200), a.status);
        try testing.expect(std.mem.indexOf(u8, a.body, "\"fake-1\"") != null);
    }
    {
        // a streamed answer comes in pieces here too
        var resp = try c.send(.{
            .path = "/v1/chat/completions",
            .body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"temperature\":0,\"max_tokens\":6,\"stream\":true}",
            .limits = .{ .idle_ms = 10_000 },
        });
        defer resp.deinit();
        try testing.expectEqualStrings("text/event-stream", resp.contentType());
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        while (try resp.next()) |part| try text.appendSlice(testing.allocator, part);
        try testing.expect(std.mem.endsWith(u8, text.items, "data: [DONE]\n\n"));
    }
    // three requests, one connection
    try testing.expectEqual(@as(u32, 3), server.requests.load(.acquire));
    try testing.expectEqual(@as(u32, 1), server.active.load(.acquire));
}

test "a_request_arrives_whole_over_https_whatever_its_size" {
    const server = try fake.Server.start(testing.io, .{ .tls = true }, 0);
    defer server.stop();
    var c = httpsClient("127.0.0.1", server.port);
    c.insecure = true;
    defer c.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // Head and body together from about 32,600 to 32,900 bytes, 20 apart:
    // through the sizes at which a request once lost its last bytes (see
    // `tls_plain_out_len`), and more than two TLS records.
    var words: usize = 16_180;
    while (words <= 16_300) : (words += 10) {
        body.clearRetainingCapacity();
        try body.appendSlice(testing.allocator, "{\"messages\":[{\"role\":\"user\",\"content\":\"");
        for (0..words) |_| try body.appendSlice(testing.allocator, "w ");
        try body.appendSlice(testing.allocator, "\"}],\"temperature\":0}");
        const a = try fetch(&c, testing.allocator, .{ .path = "/v1/chat/completions", .body = body.items, .limits = .{ .idle_ms = 10_000 } });
        defer testing.allocator.free(a.body);
        // the stand-in takes 512 tokens and says how many it was sent:
        // every word, and the two marks around them
        try testing.expectEqual(@as(u16, 400), a.status);
        var want_buf: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "your request has {d} input tokens", .{words + 2});
        try testing.expect(std.mem.indexOf(u8, a.body, want) != null);
    }
}

test "https_without_insecure_refuses_a_certificate_that_no_authority_signed_or_that_names_another_host" {
    const server = try fake.Server.start(testing.io, .{ .tls = true }, 0);
    defer server.stop();
    // The authorities are an empty list here, not the system's: the test
    // must not depend on what this machine trusts.
    {
        // the certificate names localhost: the name is right, nobody vouches
        var c = httpsClient("localhost", server.port);
        c.ca = .empty;
        defer c.deinit();
        try testing.expectError(error.CertificateRejected, c.send(.{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } }));
        try testing.expectEqual(@as(?anyerror, error.TlsCertificateNotVerified), c.detail);
    }
    {
        // and it does not name 127.0.0.1
        var c = httpsClient("127.0.0.1", server.port);
        c.ca = .empty;
        defer c.deinit();
        try testing.expectError(error.CertificateRejected, c.send(.{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } }));
        try testing.expectEqual(@as(?anyerror, error.CertificateHostMismatch), c.detail);
    }
    // the server is still there for one that takes any certificate
    var c = httpsClient("localhost", server.port);
    c.insecure = true;
    defer c.deinit();
    const a = try fetch(&c, testing.allocator, .{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } });
    defer testing.allocator.free(a.body);
    try testing.expectEqual(@as(u16, 200), a.status);
}

test "plain_http_sent_to_an_https_port_is_not_answered" {
    const server = try fake.Server.start(testing.io, .{ .tls = true }, 0);
    defer server.stop();
    var c = testClient(server.port);
    defer c.deinit();
    try testing.expectError(error.ConnectionClosed, c.send(.{ .method = .GET, .path = "/v1/models", .limits = .{ .idle_ms = 10_000 } }));
}

test "a_refused_certificate_is_told_apart_from_other_handshake_failures" {
    try std.testing.expectEqual(Error.CertificateRejected, tlsFailure(error.TlsCertificateNotVerified));
    try std.testing.expectEqual(Error.CertificateRejected, tlsFailure(error.CertificateHostMismatch));
    try std.testing.expectEqual(Error.CertificateRejected, tlsFailure(error.CertificateExpired));
    try std.testing.expectEqual(Error.TlsFailed, tlsFailure(error.TlsAlertHandshakeFailure));
    try std.testing.expectEqual(Error.TlsFailed, tlsFailure(error.ReadFailed));
}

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

test "an_answer_that_makes_no_sense_is_an_error" {
    var srv: Raw = undefined;
    try srv.start(&(nonsense ++ early ++ [_][]const u8{chunked_head ++ "3;a=b\r\nabc\r\n2\r\nde\r\n0\r\nX: y\r\n\r\n"}));
    defer srv.stop();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}", .{srv.l.port});
    for (nonsense ++ early, 0..) |_, i| {
        errdefer std.debug.print("answer {d}\n", .{i});
        var c = Client.init(testing.allocator, testing.io, try Target.parse(url));
        defer c.deinit();
        if (fetch(&c, testing.allocator, .{ .path = "/" })) |got| {
            testing.allocator.free(got.body);
            if (i < nonsense.len) return error.TakenForAnAnswer;
        } else |_| {}
    }
    var c = Client.init(testing.allocator, testing.io, try Target.parse(url));
    defer c.deinit();
    const got = try fetch(&c, testing.allocator, .{ .path = "/" });
    defer testing.allocator.free(got.body);
    try testing.expectEqualStrings("abcde", got.body);
}
