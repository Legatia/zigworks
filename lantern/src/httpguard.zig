//! Copied from harness/src/httpguard.zig.
//!
//! `std.http` between harness and a peer that sends nonsense. The library
//! ends the whole process on some of it, with an assert or an overflow:
//!   - a head whose last line ends in a bare "\n" (its header iterator)
//!   - a chunk that says it is 2^64-1 or 2^64-2 bytes long
//!   - a HEAD with a body, and a body cut off, when the connection is kept
//!   - reading off the body of a message that has none (it writes to a
//!     constant; Linux and Windows end the process, macOS lets it pass)
//! Every server here takes its requests through `Server`, and every body,
//! a server's or the client's, is read through this file.

const std = @import("std");
const Io = std.Io;
const http = std.http;

pub const Request = http.Server.Request;

/// The rest of one chunk's head (its extensions) and all trailers: at most
/// this much is read past.
const max_aside = 16 * 1024;

pub const Server = struct {
    http: http.Server,
    /// The peer asked to keep the connection; see `receiveHead`.
    wants_keep: bool = false,

    pub fn init(in: *Io.Reader, out: *Io.Writer) Server {
        return .{ .http = .init(in, out) };
    }

    /// The next request. One that has a body is answered with the
    /// connection closed, unless `readAll` has read all of it: what is left
    /// unread is then never taken for a request, nor read off by the library.
    pub fn receiveHead(s: *Server) http.Server.ReceiveHeadError!Request {
        var req = try s.http.receiveHead();
        if (!wholeHead(req.head_buffer)) return error.HttpHeadersInvalid;
        s.wants_keep = req.head.keep_alive;
        if (hasBody(&req)) req.head.keep_alive = false;
        if (req.head.method == .HEAD) {
            // The library reads none for a HEAD, whatever it says, and then
            // asserts that it has: "Content-Length: 0" is enough.
            req.head.content_length = null;
            req.head.transfer_encoding = .none;
        }
        return req;
    }
};

fn hasBody(req: *const Request) bool {
    return req.head.transfer_encoding != .none or (req.head.content_length orelse 0) > 0;
}

/// Whether a head is one that everybody reads alike: it ends in its only
/// empty line, as its iterator needs it to, and has no "\r" or "\n" that isn't
/// half of a line's end. Where the library takes a head with such bytes to
/// end depends on how wide the processor's vectors are.
pub fn wholeHead(bytes: []const u8) bool {
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
    if (end + 4 != bytes.len) return false;
    for (bytes, 0..) |c, i| switch (c) {
        '\r' => if (i + 1 == bytes.len or bytes[i + 1] != '\n') return false,
        '\n' => if (i == 0 or bytes[i - 1] != '\r') return false,
        else => {},
    };
    return true;
}

/// The body of a request, instead of `readerExpectContinue`. Called once.
pub fn body(req: *Request, buf: []u8) Request.ExpectContinueError!*Io.Reader {
    return guarded(&req.server.reader, try req.readerExpectContinue(buf));
}

/// All of a request's body, which `req` came from a `Server` for. Only
/// then may the connection be kept.
pub fn readAll(req: *Request, gpa: std.mem.Allocator, buf: []u8, max: usize) ![]u8 {
    if (req.head.method == .HEAD) return gpa.alloc(u8, 0);
    const r = try body(req, buf);
    const all = try r.allocRemaining(gpa, .limited(max));
    if (req.server.reader.state != .ready) {
        gpa.free(all);
        return error.HttpRequestTruncated;
    }
    const s: *Server = @alignCast(@fieldParentPtr("http", req.server));
    req.head.keep_alive = s.wants_keep;
    return all;
}

/// For a request that is refused, before its answer: reads off a body of at
/// most `max` bytes, so that the answer isn't lost (closed with bytes
/// unread, Windows resets the connection). A client that asked first
/// ("Expect: 100-continue") is told no instead of being told to go on.
pub fn drain(req: *Request, max: u64) void {
    if (req.head.expect != null) {
        req.head.expect = null;
        return;
    }
    if ((req.head.content_length orelse 0) > max) return;
    var buf: [8192]u8 = undefined;
    const r = body(req, &buf) catch return;
    _ = r.discardShort(std.math.cast(usize, max) orelse std.math.maxInt(usize)) catch {};
}

/// After `readAll` said `error.StreamTooLong`: at most `max` bytes more of
/// the same body, read off as in `drain`.
pub fn drainRest(req: *Request, max: usize) void {
    const r = &req.server.reader;
    if (r.state != .ready) _ = r.interface.discardShort(max) catch {};
}

/// A message's body, instead of `std.http.Reader.bodyReader`.
pub fn bodyReader(r: *http.Reader, buf: []u8, te: http.TransferEncoding, len: ?u64) *Io.Reader {
    return guarded(r, r.bodyReader(buf, te, len));
}

fn guarded(r: *http.Reader, got: *Io.Reader) *Io.Reader {
    // A message without a body gets the library's one empty reader, which is
    // a constant: reading it off (`discardShort`) writes to it, and that
    // ends the process wherever constants are kept in read-only memory.
    if (got == Io.Reader.ending) {
        r.interface = Io.Reader.ending_instance;
        return &r.interface;
    }
    if (r.state == .body_remaining_chunk_len) r.interface.vtable = &.{ .stream = chunkStream, .discard = chunkDiscard };
    return got;
}

fn chunkStream(io_r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    const r: *http.Reader = @alignCast(@fieldParentPtr("interface", io_r));
    const left = try chunkLeft(r);
    const n = r.in.stream(w, limit.min(.limited64(left))) catch |e| switch (e) {
        error.EndOfStream => return failed(r, error.HttpChunkTruncated),
        else => |x| return x,
    };
    r.state = .{ .body_remaining_chunk_len = .init(left + 2 - n) };
    return n;
}

fn chunkDiscard(io_r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
    const r: *http.Reader = @alignCast(@fieldParentPtr("interface", io_r));
    const left = try chunkLeft(r);
    const n = r.in.discard(limit.min(.limited64(left))) catch |e| switch (e) {
        error.EndOfStream => return failed(r, error.HttpChunkTruncated),
        else => |x| return x,
    };
    r.state = .{ .body_remaining_chunk_len = .init(left + 2 - n) };
    return n;
}

fn failed(r: *http.Reader, e: http.Reader.BodyError) error{ReadFailed} {
    r.body_err = e;
    return error.ReadFailed;
}

/// What is left of the chunk being read, at least 1; the next chunk's head
/// is read when there is nothing left of it. The state keeps two more, for
/// the line's end behind the chunk.
fn chunkLeft(r: *http.Reader) Io.Reader.Error!u64 {
    if (r.state == .ready) return error.EndOfStream;
    return chunkNext(r) catch |e| switch (e) {
        error.ReadFailed => error.ReadFailed,
        error.EndOfStream, error.HttpChunkTruncated => failed(r, error.HttpChunkTruncated),
        error.HttpChunkInvalid => failed(r, error.HttpChunkInvalid),
        error.HttpHeadersOversize => failed(r, error.HttpHeadersOversize),
        error.BodyEnd => error.EndOfStream,
    };
}

fn chunkNext(r: *http.Reader) (http.Reader.BodyError || Io.Reader.Error || error{BodyEnd})!u64 {
    const in = r.in;
    const end = "\r\n";
    const at = r.state.body_remaining_chunk_len.int();
    if (at > 2) return at - 2;
    if (at > 0) {
        const rest = end[end.len - @as(usize, @intCast(at)) ..];
        for (rest) |c| if (try in.takeByte() != c) return error.HttpChunkInvalid;
        r.state = .{ .body_remaining_chunk_len = .head };
    }
    var cp: http.ChunkParser = .init;
    var aside: usize = 0;
    while (cp.state != .data) {
        if (in.bufferedLen() == 0) try in.fillMore();
        // (no digit at all would be taken for 0, the last chunk)
        if (aside == 0 and !std.ascii.isHex(in.buffered()[0])) return error.HttpChunkInvalid;
        const n = cp.feed(in.buffered());
        if (cp.state == .invalid) return error.HttpChunkInvalid;
        in.toss(n);
        aside += n;
        if (aside > max_aside) return error.HttpHeadersOversize;
    }
    if (cp.chunk_len > std.math.maxInt(u64) - 2) return error.HttpChunkInvalid;
    if (cp.chunk_len > 0) {
        r.state = .{ .body_remaining_chunk_len = .init(cp.chunk_len + 2) };
        return cp.chunk_len;
    }
    // the last chunk: its trailers are read past, up to the empty line
    aside = 0;
    var line: usize = 0;
    while (true) {
        const c = try in.takeByte();
        aside += 1;
        if (aside > max_aside) return error.HttpHeadersOversize;
        if (c == '\n') {
            if (line == 0) break;
            line = 0;
        } else if (c != '\r') line += 1;
    }
    r.state = .ready;
    return error.BodyEnd;
}

const t = std.testing;

/// Takes one request of `bytes` as the servers here do, answers it, and
/// goes on with the connection when it is kept. How many were answered.
fn answered(bytes: []const u8, how: enum { read, refuse, drain }) !usize {
    // fixed, but with the buffer a socket's reader has
    var in: Io.Reader = .fixed(bytes);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var s: Server = .init(&in, &out.writer);
    var n: usize = 0;
    while (n < 8) {
        var req = s.receiveHead() catch return n;
        var it = req.iterateHeaders();
        while (it.next()) |_| {}
        switch (how) {
            .read => {
                var buf: [64]u8 = undefined;
                const all = readAll(&req, t.allocator, &buf, 1 << 16) catch return n;
                t.allocator.free(all);
            },
            .refuse => {},
            .drain => drain(&req, 1 << 16),
        }
        const keep = req.head.keep_alive;
        try req.respond("ok", .{ .keep_alive = keep });
        n += 1;
        if (!keep) return n;
    }
    return n;
}

test "a_message_without_a_body_has_a_reader_of_its_own" {
    // the library's own is a constant, and reading it off writes to it: not
    // every system says so, so the reader itself is looked at
    for ([_][]const u8{
        "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: a\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n",
        "HEAD / HTTP/1.1\r\nHost: a\r\nContent-Length: 9\r\n\r\n",
    }) |b| {
        var in: Io.Reader = .fixed(b);
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var s: Server = .init(&in, &out.writer);
        var req = try s.receiveHead();
        var buf: [64]u8 = undefined;
        const r = try body(&req, &buf);
        try t.expect(r != Io.Reader.ending);
        try t.expectEqual(0, try r.discardShort(9));
        try t.expectEqual(0, try r.discardRemaining());
        try t.expectError(error.EndOfStream, r.takeByte());
    }
    for ([_][]const u8{ "GET / HTTP/1.1\r\nHost: a\r\n\r\n", "HEAD / HTTP/1.1\r\nHost: a\r\n\r\n" }) |b|
        try t.expect(try answered(b, .drain) > 0);
}

test "a_head_is_whole_when_every_line_end_in_it_is" {
    for ([_][]const u8{ "GET / HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\nA: b\r\nC:\r\n\r\n", "\r\n\r\n" }) |b|
        try t.expect(wholeHead(b));
    for ([_][]const u8{
        "",
        "\r\n",
        "GET / HTTP/1.1\r\n",
        "GET / HTTP/1.1\n\n",
        "GET / HTTP/1.1\r\nA: b\n\n",
        "GET / HTTP/1.1\r\nA: b\nC: d\r\n\r\n",
        "GET / HTTP/1.1\r\nA: b\rC: d\r\n\r\n",
        "GET / HTTP/1.1\r\nA: b\r\r\n\r\n",
        "GET / HTTP/1.1\r\n\r\nA: b\r\n\r\n",
        "GET / HTTP/1.1\r\n\r\n\r\n",
        "\nGET / HTTP/1.1\r\n\r\n",
    }) |b| try t.expect(!wholeHead(b));
}

const huge = "Transfer-Encoding: chunked\r\n\r\nfffffffffffffffe\r\nabc\r\n0\r\n\r\n";

test "a_request_made_to_end_the_process_ends_only_its_connection" {
    // a head that ends in bare line feeds
    for ([_][]const u8{ "GET / HTTP/1.1\r\nA: b\n\n", "GET / HTTP/1.1\n\n" }) |b| {
        try t.expectEqual(0, try answered(b, .read));
        try t.expectEqual(0, try answered(b, .refuse));
    }
    // and one the library takes to end before its end at some places in it,
    // which ones depending on the processor: it is refused at all of them
    const long: [130]u8 = @splat('a');
    for (0..long.len) |pad| {
        const b = try std.fmt.allocPrint(t.allocator, "GET / HTTP/1.1\r\nX: {s}\r\x03\r\n0\r\n\r\n", .{long[0..pad]});
        defer t.allocator.free(b);
        try t.expectEqual(0, try answered(b, .read));
    }
    // a HEAD that says it has a body
    for ([_][]const u8{ "Content-Length: 0\r\n\r\n", "Content-Length: 9\r\n\r\n", "Content-Length: 3\r\n\r\nabc", huge }) |rest| {
        const b = try std.mem.concat(t.allocator, u8, &.{ "HEAD / HTTP/1.1\r\nHost: a\r\n", rest });
        defer t.allocator.free(b);
        try t.expectEqual(1, @min(1, try answered(b, .read)));
        try t.expectEqual(1, @min(1, try answered(b, .refuse)));
        try t.expectEqual(1, @min(1, try answered(b, .drain)));
    }
    // a chunk as long as a number goes
    for ([_][]const u8{ "GET", "POST", "PUT" }) |m| for ([_][]const u8{ "fffffffffffffffe", "ffffffffffffffff", "fffffffffffffffd", "10000000000000000", "-1", "" }) |len| {
        const b = try std.fmt.allocPrint(t.allocator, "{s} / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n{s}\r\nabc\r\n0\r\n\r\n", .{ m, len });
        defer t.allocator.free(b);
        try t.expectEqual(0, try answered(b, .read));
        try t.expectEqual(1, try answered(b, .refuse));
        try t.expectEqual(1, try answered(b, .drain));
    };
    // a body cut off is not taken for a whole one
    try t.expectEqual(0, try answered("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\nabc", .read));
    try t.expectEqual(1, try answered("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\nabc", .refuse));
    try t.expectEqual(1, try answered("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\nabc", .drain));
}

test "a_connection_is_kept_only_once_a_body_is_read" {
    const post = "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc";
    const chunks = "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n2;x=y\r\nab\r\n1\r\nc\r\n0\r\nT: r\r\n\r\n";
    const get = "GET / HTTP/1.1\r\nHost: a\r\n\r\n";
    try t.expectEqual(4, try answered(get ++ post ++ chunks ++ get, .read));
    // its body would be read as the next request
    try t.expectEqual(2, try answered(get ++ post ++ get, .refuse));
    // and what asks to be closed is closed
    try t.expectEqual(1, try answered("POST / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: 3\r\n\r\nabc" ++ get, .read));
}

test "a_body_in_chunks_is_read_whole" {
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n", "hello world" },
        .{ "5;a=b\r\nhello\r\n0\r\nX: y\r\nZ: w\r\n\r\n", "hello" },
        .{ "0\r\n\r\n", "" },
        .{ "5\r\nhelloXX0\r\n\r\n", null },
        .{ "5\r\nhel", null },
        .{ "5\r\nhello\r\n", null },
        .{ "5\r\nhello\r\n0\r\nX: y\r\n", null },
        .{ "fffffffffffffffe\r\nhello", null },
        .{ "ffffffffffffffff\r\nhello", null },
    }) |c| for ([_]usize{ 0, 1, 64 }) |blen| {
        var buf: [64]u8 = undefined;
        for ([_]bool{ false, true }) |off| {
            var in: Io.Reader = .fixed(c[0]);
            var r: http.Reader = .{ .in = &in, .interface = undefined, .state = .received_head, .max_head_len = 4096, .side = .response };
            const b = bodyReader(&r, buf[0..blen], .chunked, null);
            if (off) {
                const n = b.discardRemaining() catch |e| {
                    try t.expectEqual(error.ReadFailed, e);
                    try t.expectEqual(null, c[1]);
                    continue;
                };
                try t.expectEqual((c[1] orelse return error.ReadToTheEnd).len, n);
            } else {
                const got = b.allocRemaining(t.allocator, .limited(1 << 16)) catch |e| {
                    try t.expectEqual(error.ReadFailed, e);
                    try t.expectEqual(null, c[1]);
                    continue;
                };
                defer t.allocator.free(got);
                try t.expectEqualStrings(c[1] orelse return error.ReadToTheEnd, got);
            }
            try t.expectEqual(.ready, std.meta.activeTag(r.state));
        }
    };
}

test "requests_with_bytes_changed_at_random_end_nothing" {
    var prng: std.Random.DefaultPrng = .init(t.random_seed);
    const rnd = prng.random();
    const seeds = [_][]const u8{
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:1\r\nContent-Type: application/json\r\nContent-Length: 12\r\n\r\n{\"a\":\"b\"}   GET / HTTP/1.1\r\nHost: a\r\n\r\n",
        "HEAD /desk HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nCookie: x=y\r\n\r\nGET / HTTP/1.1\r\n\r\n",
        "PUT /a HTTP/1.1\r\nHost: a\r\n" ++ huge,
        "POST /a HTTP/1.1\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n5;x\r\nhello\r\n0\r\nT: r\r\n\r\nGET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n",
    };
    const bits = [_][]const u8{ "\r\n", "\n", "\r", "\n\n", "\r\n\r\n", ":", " ", "\x00", "0", "f", "ffffffffffffffff", "chunked", "Content-Length: 5\r\n", "Transfer-Encoding: chunked\r\n", "HEAD ", "\x03" };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    for (0..6000) |i| {
        bytes.clearRetainingCapacity();
        try bytes.appendSlice(t.allocator, seeds[i % seeds.len]);
        for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| {
            if (bytes.items.len == 0) break;
            const at = rnd.uintLessThan(usize, bytes.items.len);
            switch (rnd.uintLessThan(u8, 4)) {
                0 => bytes.items[at] = rnd.int(u8),
                1 => _ = bytes.orderedRemove(at),
                2 => try bytes.insertSlice(t.allocator, at, bits[rnd.uintLessThan(usize, bits.len)]),
                else => bytes.shrinkRetainingCapacity(@max(1, at)),
            }
        }
        _ = answered(bytes.items, .read) catch {};
        _ = answered(bytes.items, .refuse) catch {};
        _ = answered(bytes.items, .drain) catch {};
    }
}
