//! The gateway: listens on this machine only. A request to
//! http://127.0.0.1:PORT/NAME/path that carries NAME's placeholder, and
//! that NAME's rule allows, goes to NAME's upstream with the real value in
//! the rule's header. The answer comes back with the value masked. Every
//! request, allowed or not, is one line in the log.
const std = @import("std");
const sock = @import("sock.zig");
const rules = @import("rules.zig");
const scrub = @import("scrub.zig");
const upstream = @import("upstream.zig");
const httpguard = @import("wallet").httpguard;
const Io = std.Io;

pub const Entry = struct {
    rule: rules.Rule,
    value: []const u8,
    placeholder: []const u8,
};

pub const Deny = struct {
    status: std.http.Status,
    reason: []const u8,
};

pub const Decision = union(enum) {
    forward: struct {
        entry: usize,
        /// After "/NAME", with the query: what goes upstream after the base.
        rest: []const u8,
        /// `rest` without the query, as the rules saw it.
        path: []const u8,
    },
    deny: Deny,
};

/// How much of a refused request's body is read off before the answer.
const max_aside = 4 << 20;

/// Whether a request may go upstream, from its head alone.
pub fn decide(entries: []const Entry, port: u16, method: []const u8, target: []const u8, headers: []const std.http.Header, now: i64) Decision {
    // Many services end a line at a bare "\n". A header that holds one could
    // carry a second request, which no rule has seen, up to the real secret.
    for (headers) |h| if (!plainHeader(h)) return deny(.bad_request, "a header has a character that isn't allowed there");
    for (target) |c| if (c <= ' ' or c == 0x7f) return deny(.bad_request, "the path has a space or a control character");
    // A page in a browser can send requests here too; it can't make one
    // whose Host says this machine (DNS rebinding) without the browser
    // sending its own name.
    const host = headerValue(headers, "host") orelse return deny(.forbidden, "no Host header");
    if (!isOwnHost(host, port)) return deny(.forbidden, "Host is not this gateway");
    if (target.len < 2 or target[0] != '/') return deny(.bad_request, "the path is /NAME/...");
    const name_end = std.mem.indexOfAnyPos(u8, target, 1, "/?#") orelse target.len;
    const name = target[1..name_end];
    const idx = for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.rule.name, name)) break i;
    } else return deny(.not_found, "no secret by that name");
    const e = entries[idx];
    var rest = target[name_end..];
    if (rest.len == 0 or rest[0] != '/') {
        if (rest.len > 0 and rest[0] != '?') return deny(.bad_request, "bad path");
        rest = target[name_end..];
    }
    const path = if (rest.len == 0 or rest[0] == '?') "/" else (rules.cleanPath(rest) orelse return deny(.bad_request, "the path has .., //, or an encoded / or ."));
    var carried = false;
    for (headers) |h| {
        if (std.mem.indexOf(u8, h.value, e.placeholder) != null) carried = true;
    }
    if (!carried) return deny(.unauthorized, "the request does not carry this secret's placeholder");
    if (std.ascii.eqlIgnoreCase(method, "CONNECT") or headerValue(headers, "upgrade") != null) return deny(.bad_request, "upgrades and CONNECT are not passed on");
    return switch (e.rule.permits(method, path, now)) {
        .ok => .{ .forward = .{ .entry = idx, .rest = rest, .path = path } },
        .expired => deny(.forbidden, "this secret's rule has expired"),
        .not_allowed => deny(.forbidden, "no allow line covers this method and path"),
    };
}

fn deny(status: std.http.Status, reason: []const u8) Decision {
    return .{ .deny = .{ .status = status, .reason = reason } };
}

/// A name of the characters RFC 9110 gives a token, and a value without
/// control characters but for the tab.
fn plainHeader(h: std.http.Header) bool {
    if (h.name.len == 0) return false;
    for (h.name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    for (h.value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
    return true;
}

fn headerValue(headers: []const std.http.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

fn isOwnHost(host: []const u8, port: u16) bool {
    var buf: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, ":{d}", .{port}) catch return false;
    if (!std.mem.endsWith(u8, host, p)) return false;
    const h = host[0 .. host.len - p.len];
    return std.mem.eql(u8, h, "127.0.0.1") or std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "[::1]");
}

/// Headers that belong to one connection, not to the request.
fn hopByHop(name: []const u8) bool {
    const list = [_][]const u8{ "host", "connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade", "content-length", "accept-encoding", "expect", "proxy-authorization", "proxy-authenticate", "proxy-connection" };
    for (list) |l| if (std.ascii.eqlIgnoreCase(name, l)) return true;
    return false;
}

/// The request line and headers for the upstream.
pub fn upstreamHead(a: std.mem.Allocator, e: Entry, method: []const u8, rest: []const u8, headers: []const std.http.Header, body_len: usize) ![]u8 {
    var w: Io.Writer.Allocating = .init(a);
    const up = e.rule.upstream;
    const path = if (rest.len == 0 or rest[0] == '?') try std.fmt.allocPrint(a, "/{s}", .{rest}) else rest;
    try w.writer.print("{s} {s}{s} HTTP/1.1\r\n", .{ method, up.base, path });
    const v6 = std.mem.indexOfScalar(u8, up.host, ':') != null;
    try w.writer.print("Host: {s}{s}{s}", .{ if (v6) "[" else "", up.host, if (v6) "]" else "" });
    if (up.port != @as(u16, if (up.https) 443 else 80)) try w.writer.print(":{d}", .{up.port});
    try w.writer.writeAll("\r\n");
    for (headers) |h| {
        if (hopByHop(h.name)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, e.rule.header_name)) continue;
        if (std.mem.indexOf(u8, h.value, e.placeholder) != null) continue;
        try w.writer.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    const at = std.mem.indexOf(u8, e.rule.header_value, "{secret}").?;
    try w.writer.print("{s}: {s}{s}{s}\r\n", .{ e.rule.header_name, e.rule.header_value[0..at], e.value, e.rule.header_value[at + "{secret}".len ..] });
    try w.writer.writeAll("Accept-Encoding: identity\r\nConnection: close\r\n");
    if (body_len > 0 or methodHasBody(method)) try w.writer.print("Content-Length: {d}\r\n", .{body_len});
    try w.writer.writeAll("\r\n");
    return w.toOwnedSlice();
}

fn methodHasBody(m: []const u8) bool {
    return std.mem.eql(u8, m, "POST") or std.mem.eql(u8, m, "PUT") or std.mem.eql(u8, m, "PATCH");
}

/// One JSON line per request, added at the end of a file. Every writer
/// (the gateway, `run`, the wallet commands; several processes at once)
/// takes an exclusive lock on the file (flock, LockFileEx) and writes at
/// its length as it is then, so no line is written over another.
pub const Log = struct {
    file: Io.File,
    mutex: Io.Mutex = .init,

    /// The longest line: every field is cut (at a character's boundary)
    /// so that, escaped, a line fits.
    pub const max_line = 8192;
    const max_field = 512;

    pub fn open(io: Io, path: []const u8) !Log {
        if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(io, d);
        const f = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        return .{ .file = f };
    }

    pub fn close(l: *Log, io: Io) void {
        l.file.close(io);
    }

    pub const Line = struct {
        time: i64,
        secret: []const u8,
        method: []const u8,
        path: []const u8,
        result: []const u8,
        reason: ?[]const u8 = null,
        status: ?u16 = null,
        masked: usize = 0,
    };

    pub fn write(l: *Log, io: Io, line: Line) void {
        var buf: [max_line]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        format(&w, line) catch return;
        l.writeBytes(io, w.buffered()) catch return;
    }

    /// One line, ending in a newline, added at the file's end; on a line
    /// of its own when the last one was cut short (a writer killed in the
    /// middle of it).
    pub fn writeBytes(l: *Log, io: Io, bytes: []const u8) !void {
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        try l.file.lock(io, .exclusive);
        defer l.file.unlock(io);
        var at = try l.file.length(io);
        if (at > 0) {
            var last: [1]u8 = undefined;
            if (try l.file.readPositionalAll(io, &last, at - 1) == 1 and last[0] != '\n') {
                try l.file.writePositionalAll(io, "\n", at);
                at += 1;
            }
        }
        try l.file.writePositionalAll(io, bytes, at);
    }

    pub fn format(w: *Io.Writer, line: Line) !void {
        var tb: [20]u8 = undefined;
        try w.print("{{\"time\":\"{s}\",\"secret\":", .{isoTime(&tb, line.time)});
        try jsonString(w, cut(line.secret, 128));
        try w.writeAll(",\"method\":");
        try jsonString(w, cut(line.method, 32));
        try w.writeAll(",\"path\":");
        try jsonString(w, cut(line.path, max_field));
        try w.writeAll(",\"result\":");
        try jsonString(w, cut(line.result, 32));
        if (line.reason) |r| {
            try w.writeAll(",\"reason\":");
            try jsonString(w, cut(r, max_field));
        }
        if (line.status) |s| try w.print(",\"status\":{d}", .{s});
        if (line.masked > 0) try w.print(",\"masked\":{d}", .{line.masked});
        try w.writeAll("}\n");
    }
};

/// `s`, at most `n` bytes, never ending inside a UTF-8 character.
pub fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var end = n;
    // back over continuation bytes (10xxxxxx) to the character's start
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

pub fn jsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// "2026-11-19T10:04:05Z"
pub fn isoTime(buf: *[20]u8, secs: i64) []const u8 {
    const days = @divFloor(secs, 86400);
    const sod: u64 = @intCast(secs - days * 86400);
    // Howard Hinnant's civil_from_days
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u64, @intCast(y)), @as(u64, @intCast(m)), @as(u64, @intCast(d)), sod / 3600, sod / 60 % 60, sod % 60,
    }) catch unreachable;
}

pub const Gate = struct {
    gpa: std.mem.Allocator,
    io: Io,
    entries: []const Entry,
    listener: sock.Listener,
    port: u16,
    log: ?*Log,
    certs: upstream.Certs,
    limits: upstream.Limits = .{},
    max_request: usize = 32 * 1024 * 1024,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),

    /// Listens on 127.0.0.1:`port`; 0 takes a free port.
    pub fn start(gpa: std.mem.Allocator, io: Io, entries: []const Entry, port: u16, log: ?*Log) !*Gate {
        const listener = try sock.Listener.open(port);
        errdefer listener.close();
        const g = try gpa.create(Gate);
        g.* = .{ .gpa = gpa, .io = io, .entries = entries, .listener = listener, .port = listener.port, .log = log, .certs = .{ .gpa = gpa } };
        g.thread = try std.Thread.spawn(.{}, acceptLoop, .{g});
        return g;
    }

    /// Blocks until the gateway stops (it doesn't, short of the process
    /// ending).
    pub fn wait(g: *Gate) void {
        if (g.thread) |th| th.join();
        g.thread = null;
    }

    pub fn stop(g: *Gate) void {
        g.stopping.store(true, .release);
        if (sock.connect(g.io, "127.0.0.1", g.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        g.wait();
        while (g.active.load(.acquire) > 0) g.io.sleep(.fromMilliseconds(1), .awake) catch {};
        g.listener.close();
        g.certs.deinit();
        g.gpa.destroy(g);
    }

    fn acceptLoop(g: *Gate) void {
        while (true) {
            const conn = g.listener.accept() catch {
                if (g.stopping.load(.acquire)) return;
                continue;
            };
            if (g.stopping.load(.acquire)) {
                sock.closeHandle(conn);
                return;
            }
            _ = g.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ g, conn }) catch {
                sock.closeHandle(conn);
                _ = g.active.fetchSub(1, .acq_rel);
                continue;
            };
            th.detach();
        }
    }

    fn serve(g: *Gate, conn: sock.Handle) void {
        defer _ = g.active.fetchSub(1, .acq_rel);
        defer sock.closeHandle(conn);
        var rbuf: [64 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(g.io, conn, &rbuf, &wbuf, 120_000);
        var server = httpguard.Server.init(&sk.reader, &sk.writer);
        while (!g.stopping.load(.acquire)) {
            var req = server.receiveHead() catch |err| {
                if (err == error.HttpHeadersInvalid) g.refuseHead(&sk.writer) catch {};
                return;
            };
            var arena: std.heap.ArenaAllocator = .init(g.gpa);
            defer arena.deinit();
            const keep = g.handle(arena.allocator(), &req) catch return;
            if (!keep) return;
        }
    }

    /// A head that isn't one, or that not everybody reads alike: it could
    /// carry a second request. Nothing in it is taken for a name or a path,
    /// but the attempt goes in the log like any other refusal.
    fn refuseHead(g: *Gate, out: *Io.Writer) !void {
        const why = "the head of the request is malformed";
        const now: i64 = @intCast(@divFloor(Io.Clock.real.now(g.io).nanoseconds, std.time.ns_per_s));
        g.writeLog(g.gpa, .{ .time = now, .secret = "?", .method = "?", .path = "?", .result = "denied", .reason = why, .status = 400 }, null);
        const text = "keygate: " ++ why ++ "\n";
        try out.print("HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: {d}\r\n\r\n{s}", .{ text.len, text });
        try out.flush();
    }

    /// False: close the connection.
    fn handle(g: *Gate, a: std.mem.Allocator, req: *std.http.Server.Request) !bool {
        const method = @tagName(req.head.method);
        const target = try a.dupe(u8, req.head.target);
        var hs: std.ArrayList(std.http.Header) = .empty;
        var it = req.iterateHeaders();
        while (it.next()) |h| try hs.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
        const now: i64 = @intCast(@divFloor(Io.Clock.real.now(g.io).nanoseconds, std.time.ns_per_s));

        const d = decide(g.entries, g.port, method, target, hs.items, now);
        const fwd = switch (d) {
            .deny => |x| {
                const name = secretName(target);
                const known = for (g.entries) |e| {
                    if (std.mem.eql(u8, e.rule.name, name)) break true;
                } else false;
                g.writeLog(a, .{ .time = now, .secret = if (known) name else "?", .method = method, .path = pathForLog(target), .result = "denied", .reason = x.reason, .status = @backingInt(x.status) }, null);
                httpguard.drain(req, max_aside);
                try respondText(req, x.status, x.reason);
                return req.head.keep_alive;
            },
            .forward => |f| f,
        };
        const e = g.entries[fwd.entry];

        var body: []u8 = &.{};
        if (req.head.content_length != null or req.head.transfer_encoding == .chunked) {
            var bbuf: [16 * 1024]u8 = undefined;
            body = httpguard.readAll(req, a, &bbuf, g.max_request) catch |err| switch (err) {
                error.StreamTooLong => {
                    g.writeLog(a, .{ .time = now, .secret = e.rule.name, .method = method, .path = fwd.path, .result = "denied", .reason = "request body too large", .status = 413 }, e);
                    httpguard.drainRest(req, max_aside);
                    try respondText(req, .payload_too_large, "request body too large");
                    return false;
                },
                else => return false,
            };
        }

        const head = try upstreamHead(a, e, method, fwd.rest, hs.items, body.len);
        var resp = upstream.exchange(g.gpa, g.io, &g.certs, e.rule.upstream, req.head.method, head, body, g.limits) catch |err| {
            const why: []const u8 = switch (err) {
                error.Compressed => "the service answered compressed, so the answer can't be checked for the secret",
                error.TooLarge => "the answer is too large",
                error.Timeout => "the service did not answer in time",
                error.CertificateRejected => "the service's https certificate was not accepted",
                error.ConnectFailed => "could not connect to the service",
                else => "the service's answer could not be read",
            };
            g.writeLog(a, .{ .time = now, .secret = e.rule.name, .method = method, .path = fwd.path, .result = "failed", .reason = why, .status = 502 }, e);
            try respondText(req, .bad_gateway, why);
            return false;
        };
        defer resp.deinit();

        var s = try scrub.Scrubber.init(a, &.{.{ .name = e.rule.name, .value = e.value }});
        const clean_body = try s.scrubAlloc(a, resp.body);
        var out_headers: std.ArrayList(std.http.Header) = .empty;
        for (resp.headers) |h| {
            if (hopByHop(h.name)) continue;
            try out_headers.append(a, .{ .name = h.name, .value = try s.scrubAlloc(a, h.value) });
        }
        const status: std.http.Status = @fromBackingInt(@as(u10, @intCast(@min(resp.status, 999))));
        g.writeLog(a, .{ .time = now, .secret = e.rule.name, .method = method, .path = fwd.path, .result = "allowed", .status = resp.status, .masked = s.hits }, e);
        try req.respond(clean_body, .{ .status = status, .extra_headers = out_headers.items, .keep_alive = req.head.keep_alive });
        return req.head.keep_alive;
    }

    fn writeLog(g: *Gate, a: std.mem.Allocator, line: Log.Line, e: ?Entry) void {
        const l = g.log orelse return;
        var copy = line;
        if (e) |x| {
            // neither the value nor the placeholder goes in the log
            var s = scrub.Scrubber.init(a, &.{ .{ .name = x.rule.name, .value = x.value }, .{ .name = "placeholder", .value = x.placeholder } }) catch return;
            copy.path = s.scrubAlloc(a, line.path) catch return;
        }
        l.write(g.io, copy);
    }
};

fn secretName(target: []const u8) []const u8 {
    if (target.len < 2 or target[0] != '/') return "";
    const end = std.mem.indexOfAnyPos(u8, target, 1, "/?#") orelse target.len;
    return target[1..end];
}

/// The path after "/NAME", without the query: as allowed requests log it.
fn pathForLog(target: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
    const p = target[0..end];
    if (p.len < 2 or p[0] != '/') return p;
    const slash = std.mem.indexOfScalarPos(u8, p, 1, '/') orelse return "/";
    return p[slash..];
}

test "pathForLog drops the secret's name and the query" {
    try t.expectEqualStrings("/a/b", pathForLog("/gh/a/b?x=1"));
    try t.expectEqualStrings("/", pathForLog("/gh"));
    try t.expectEqualStrings("/", pathForLog("/gh?x"));
}

fn respondText(req: *std.http.Server.Request, status: std.http.Status, reason: []const u8) !void {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "keygate: {s}\n", .{reason}) catch reason;
    try req.respond(text, .{ .status = status, .keep_alive = req.head.keep_alive, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }} });
}

const t = std.testing;

fn testEntries(a: std.mem.Allocator) ![]Entry {
    const r = try rules.parse(a,
        \\[gh]
        \\upstream = https://api.github.com
        \\header = Authorization: Bearer {secret}
        \\allow = GET /repos/me/scratch/
        \\expires = 2030-01-01
    );
    const list = try a.alloc(Entry, 1);
    list[0] = .{ .rule = r.ok.keys[0], .value = "ghp_realvalue1234567890", .placeholder = "kg-gh-00112233445566778899aabbccddeeff" };
    return list;
}

fn hdrs(host: []const u8, auth: []const u8) [2]std.http.Header {
    return .{ .{ .name = "Host", .value = host }, .{ .name = "Authorization", .value = auth } };
}

test "decide: allowed request" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const es = try testEntries(arena.allocator());
    const h = hdrs("127.0.0.1:7311", "Bearer kg-gh-00112233445566778899aabbccddeeff");
    const d = decide(es, 7311, "GET", "/gh/repos/me/scratch/contents/x?ref=main", &h, 0);
    try t.expectEqualStrings("/repos/me/scratch/contents/x?ref=main", d.forward.rest);
    try t.expectEqualStrings("/repos/me/scratch/contents/x", d.forward.path);
}

test "decide: refusals" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const es = try testEntries(arena.allocator());
    const good = "Bearer kg-gh-00112233445566778899aabbccddeeff";
    const cases = [_]struct { host: []const u8, auth: []const u8, method: []const u8, target: []const u8, now: i64, status: std.http.Status }{
        .{ .host = "evil.example:7311", .auth = good, .method = "GET", .target = "/gh/repos/me/scratch/x", .now = 0, .status = .forbidden },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "GET", .target = "/nope/x", .now = 0, .status = .not_found },
        .{ .host = "127.0.0.1:7311", .auth = "Bearer kg-gh-wrong", .method = "GET", .target = "/gh/repos/me/scratch/x", .now = 0, .status = .unauthorized },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "POST", .target = "/gh/repos/me/scratch/x", .now = 0, .status = .forbidden },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "GET", .target = "/gh/gists", .now = 0, .status = .forbidden },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "GET", .target = "/gh/repos/me/scratch/../../other", .now = 0, .status = .bad_request },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "GET", .target = "/gh/repos/me/scratch%2f..%2fother", .now = 0, .status = .bad_request },
        .{ .host = "127.0.0.1:7311", .auth = good, .method = "GET", .target = "/gh/repos/me/scratch/x", .now = 1893456000, .status = .forbidden },
    };
    for (cases) |c| {
        const h = hdrs(c.host, c.auth);
        const d = decide(es, 7311, c.method, c.target, &h, c.now);
        try t.expectEqual(c.status, d.deny.status);
    }
}

test "decide: upgrades and CONNECT are refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const es = try testEntries(arena.allocator());
    const h = hdrs("127.0.0.1:7311", "Bearer kg-gh-00112233445566778899aabbccddeeff");
    // allowed as a plain GET; the same request as CONNECT is not
    try t.expect(decide(es, 7311, "GET", "/gh/repos/me/scratch/x", &h, 0) == .forward);
    const connect = decide(es, 7311, "CONNECT", "/gh/repos/me/scratch/x", &h, 0);
    try t.expectEqual(std.http.Status.bad_request, connect.deny.status);
    try t.expectEqualStrings("upgrades and CONNECT are not passed on", connect.deny.reason);
    const ws = [_]std.http.Header{ h[0], h[1], .{ .name = "Connection", .value = "Upgrade" }, .{ .name = "Upgrade", .value = "websocket" } };
    const upgrade = decide(es, 7311, "GET", "/gh/repos/me/scratch/x", &ws, 0);
    try t.expectEqual(std.http.Status.bad_request, upgrade.deny.status);
    try t.expectEqualStrings("upgrades and CONNECT are not passed on", upgrade.deny.reason);
    // without the placeholder it is refused as any other request is
    const anon = [_]std.http.Header{ h[0], .{ .name = "Upgrade", .value = "websocket" } };
    try t.expectEqual(std.http.Status.unauthorized, decide(es, 7311, "GET", "/gh/repos/me/scratch/x", &anon, 0).deny.status);
}

test "upstream head: a request with a body carries its length" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const es = try testEntries(a);
    const in = [_]std.http.Header{
        .{ .name = "Host", .value = "127.0.0.1:7311" },
        .{ .name = "Authorization", .value = "Bearer kg-gh-00112233445566778899aabbccddeeff" },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Content-Length", .value = "999" },
        .{ .name = "Transfer-Encoding", .value = "chunked" },
    };
    const head = try upstreamHead(a, es[0], "POST", "/repos/me/scratch/issues", &in, 17);
    try t.expectEqualStrings(
        "POST /repos/me/scratch/issues HTTP/1.1\r\n" ++
            "Host: api.github.com\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Authorization: Bearer ghp_realvalue1234567890\r\n" ++
            "Accept-Encoding: identity\r\nConnection: close\r\n" ++
            "Content-Length: 17\r\n\r\n",
        head,
    );
    // a POST without a body still says so; a GET says nothing
    try t.expect(std.mem.endsWith(u8, try upstreamHead(a, es[0], "POST", "/x", &in, 0), "Content-Length: 0\r\n\r\n"));
    try t.expect(std.mem.indexOf(u8, try upstreamHead(a, es[0], "GET", "/x", &in, 0), "Content-Length") == null);
}

test "upstream head: real value in the rule's header, placeholder and hop headers gone" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const es = try testEntries(a);
    const in = [_]std.http.Header{
        .{ .name = "Host", .value = "127.0.0.1:7311" },
        .{ .name = "Authorization", .value = "Bearer kg-gh-00112233445566778899aabbccddeeff" },
        .{ .name = "X-Other", .value = "token kg-gh-00112233445566778899aabbccddeeff" },
        .{ .name = "Accept-Encoding", .value = "gzip" },
        .{ .name = "Accept", .value = "application/json" },
    };
    const head = try upstreamHead(a, es[0], "GET", "/repos/me/scratch/x?ref=a", &in, 0);
    try t.expectEqualStrings(
        "GET /repos/me/scratch/x?ref=a HTTP/1.1\r\n" ++
            "Host: api.github.com\r\n" ++
            "Accept: application/json\r\n" ++
            "Authorization: Bearer ghp_realvalue1234567890\r\n" ++
            "Accept-Encoding: identity\r\nConnection: close\r\n\r\n",
        head,
    );
}

test "log lines are JSON and hold no value" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try Log.format(&w, .{ .time = 1796083200, .secret = "gh", .method = "GET", .path = "/a\"b", .result = "denied", .reason = "no", .status = 403 });
    try t.expectEqualStrings("{\"time\":\"2026-12-01T00:00:00Z\",\"secret\":\"gh\",\"method\":\"GET\",\"path\":\"/a\\\"b\",\"result\":\"denied\",\"reason\":\"no\",\"status\":403}\n", w.buffered());
}

test "two logs open on one file add lines and never write over each other" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const p = try std.fs.path.join(t.allocator, &.{ dir, "log.jsonl" });
    defer t.allocator.free(p);
    // the gateway's, open for its whole run, and a wallet's, beside it
    var a = try Log.open(t.io, p);
    defer a.close(t.io);
    a.write(t.io, .{ .time = 0, .secret = "one", .method = "GET", .path = "/", .result = "allowed" });
    var b = try Log.open(t.io, p);
    try b.writeBytes(t.io, "{\"two\":2}\n");
    b.close(t.io);
    a.write(t.io, .{ .time = 0, .secret = "three", .method = "GET", .path = "/", .result = "allowed" });
    const text = try tmp.dir.readFileAlloc(t.io, "log.jsonl", t.allocator, .limited(1 << 16));
    defer t.allocator.free(text);
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, text, "\n"));
    for ([_][]const u8{ "\"one\"", "\"two\"", "\"three\"" }) |x| try t.expect(std.mem.indexOf(u8, text, x) != null);
}

test "a line added after one that was cut short (no newline) starts on a line of its own" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const p = try std.fs.path.join(t.allocator, &.{ dir, "log.jsonl" });
    defer t.allocator.free(p);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "log.jsonl", .data = "{\"cut\":" });
    var l = try Log.open(t.io, p);
    try l.writeBytes(t.io, "{\"two\":2}\n");
    try l.writeBytes(t.io, "{\"three\":3}\n");
    l.close(t.io);
    const text = try tmp.dir.readFileAlloc(t.io, "log.jsonl", t.allocator, .limited(1 << 16));
    defer t.allocator.free(text);
    try t.expectEqualStrings("{\"cut\":\n{\"two\":2}\n{\"three\":3}\n", text);
}

test "a long path or reason is cut at a character's boundary and the line is kept" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const p = try std.fs.path.join(t.allocator, &.{ dir, "log.jsonl" });
    defer t.allocator.free(p);
    var l = try Log.open(t.io, p);
    defer l.close(t.io);
    const e2: [1024]u8 = @splat(0xc3); // with 0xa9 between: "é" again and again
    var path: [1025]u8 = undefined;
    path[0] = 'x';
    for (e2, 0..) |c, i| path[1 + i] = if (i % 2 == 0) c else 0xa9;
    const ctl: [4000]u8 = @splat(1);
    l.write(t.io, .{ .time = 0, .secret = "s", .method = "GET", .path = &path, .result = "denied", .reason = &ctl });
    const text = try tmp.dir.readFileAlloc(t.io, "log.jsonl", t.allocator, .limited(1 << 20));
    defer t.allocator.free(text);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try t.expect(std.unicode.utf8ValidateSlice(text));
}

test "isoTime" {
    var b: [20]u8 = undefined;
    try t.expectEqualStrings("1970-01-01T00:00:00Z", isoTime(&b, 0));
    try t.expectEqualStrings("2024-02-29T23:59:59Z", isoTime(&b, 1709251199));
}

// End to end: a stand-in service that echoes what it got, including the
// real value; the gateway in front of it.

// The https side of the stand-in; compiled into the tests only.
const tls_server = @import("tls_server.zig");

const Echo = struct {
    listener: sock.Listener,
    thread: std.Thread,
    secure: ?*Secure = null,

    /// What the stand-in needs to answer over https.
    const Secure = struct {
        identity: tls_server.Identity,
        stopping: std.atomic.Value(bool) = .init(false),
    };

    fn start() !Echo {
        const l = try sock.Listener.open(0);
        return .{ .listener = l, .thread = try std.Thread.spawn(.{}, run, .{ l, null }) };
    }

    /// The same service over https, with a certificate of its own making
    /// for the name "localhost".
    fn startSecure() !Echo {
        const secure = try t.allocator.create(Secure);
        errdefer t.allocator.destroy(secure);
        secure.* = .{ .identity = try tls_server.Identity.generate(t.io) };
        const l = try sock.Listener.open(0);
        return .{ .listener = l, .thread = try std.Thread.spawn(.{}, run, .{ l, secure }), .secure = secure };
    }

    fn run(l: sock.Listener, secure: ?*Secure) void {
        const io = t.io;
        while (true) {
            const conn = l.accept() catch return;
            defer sock.closeHandle(conn);
            // room for a whole TLS record
            var rbuf: [64 * 1024]u8 = undefined;
            var wbuf: [16 * 1024]u8 = undefined;
            var sk: sock.Socket = undefined;
            sk.init(io, conn, &rbuf, &wbuf, 5000);
            var in = &sk.reader;
            var out_w = &sk.writer;
            var tls_conn: tls_server.Conn = undefined;
            var plain_in: [32 * 1024]u8 = undefined;
            var plain_out: [16 * 1024]u8 = undefined;
            if (secure) |x| {
                if (x.stopping.load(.acquire)) return;
                // a client that turns the certificate down just goes away
                tls_conn.accept(io, in, out_w, &x.identity, &plain_in, &plain_out) catch continue;
                in = &tls_conn.reader;
                out_w = &tls_conn.writer;
            }
            var server = std.http.Server.init(in, out_w);
            var req = server.receiveHead() catch continue;
            if (std.mem.eql(u8, req.head.target, "/quit")) {
                req.respond("", .{ .keep_alive = false }) catch {};
                return;
            }
            var out: [80 * 1024]u8 = undefined;
            var w: Io.Writer = .fixed(&out);
            w.print("{s} {s}\n", .{ @tagName(req.head.method), req.head.target }) catch {};
            var it = req.iterateHeaders();
            // copied: reading the body reuses the buffer the head is in
            var auth_buf: [256]u8 = undefined;
            var auth: []const u8 = "";
            while (it.next()) |h| {
                w.print("{s}: {s}\n", .{ h.name, h.value }) catch {};
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) auth = std.fmt.bufPrint(&auth_buf, "{s}", .{h.value}) catch "";
            }
            // paths that make it answer the way a service shouldn't
            const compressed = std.mem.indexOf(u8, req.head.target, "/compressed") != null;
            const slow = std.mem.indexOf(u8, req.head.target, "/slow") != null;
            if (req.head.content_length != null or req.head.transfer_encoding == .chunked) {
                var bbuf: [1024]u8 = undefined;
                if (req.readerExpectContinue(&bbuf)) |r| {
                    if (r.allocRemaining(t.allocator, .limited(64 * 1024))) |body| {
                        defer t.allocator.free(body);
                        w.print("\n{s}", .{body}) catch {};
                    } else |_| {}
                } else |_| {}
            }
            if (slow) io.sleep(.fromMilliseconds(700), .awake) catch {};
            const extra = [_]std.http.Header{ .{ .name = "x-echo-auth", .value = auth }, .{ .name = "content-encoding", .value = "gzip" } };
            req.respond(w.buffered(), .{ .keep_alive = false, .extra_headers = extra[0..if (compressed) 2 else 1] }) catch {};
        }
    }

    fn stop(e: *Echo) void {
        if (e.secure) |x| {
            // it looks at `stopping` when a connection arrives
            x.stopping.store(true, .release);
            if (sock.connect(t.io, "127.0.0.1", e.listener.port, 1000)) |c| sock.closeHandle(c) else |_| {}
            e.thread.join();
            e.listener.close();
            t.allocator.destroy(x);
            return;
        }
        if (sock.connect(t.io, "127.0.0.1", e.listener.port, 1000)) |c| {
            var rb: [256]u8 = undefined;
            var wb: [256]u8 = undefined;
            var sk: sock.Socket = undefined;
            sk.init(t.io, c, &rb, &wb, 1000);
            sk.writer.writeAll("GET /quit HTTP/1.1\r\nHost: x\r\n\r\n") catch {};
            sk.writer.flush() catch {};
            if (sk.reader.allocRemaining(t.allocator, .limited(1024))) |b| t.allocator.free(b) else |_| {}
            sk.close();
        } else |_| {}
        e.thread.join();
        e.listener.close();
    }
};

fn ask(port: u16, request: []const u8) ![]u8 {
    const c = try sock.connect(t.io, "127.0.0.1", port, 2000);
    var rb: [16 * 1024]u8 = undefined;
    var wb: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, c, &rb, &wb, 5000);
    defer sk.close();
    try sk.writer.writeAll(request);
    try sk.writer.flush();
    return sk.reader.allocRemaining(t.allocator, .limited(64 * 1024));
}

test "end to end: the service gets the value, the caller never sees it" {
    var echo = try Echo.start();
    defer echo.stop();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.fmt.allocPrint(a,
        \\[svc]
        \\upstream = http://127.0.0.1:{d}/base
        \\header = Authorization: Bearer {{secret}}
        \\allow = GET /items/
    , .{echo.listener.port});
    const r = (try rules.parse(a, text)).ok.keys;
    const ph = "kg-svc-ffeeddccbbaa99887766554433221100";
    const es = [_]Entry{.{ .rule = r[0], .value = "sk_live_realvalue_abcdef123456", .placeholder = ph }};

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const log_path = try std.fs.path.join(a, &.{ dir, "log.jsonl" });
    var log = try Log.open(t.io, log_path);
    defer log.close(t.io);

    const g = try Gate.start(t.allocator, t.io, &es, 0, &log);
    defer g.stop();

    const ok = try ask(g.port, try std.fmt.allocPrint(a, "GET /svc/items/1?x=2 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n\r\n", .{ g.port, ph }));
    defer t.allocator.free(ok);
    try t.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    // the service saw the real value (echoed back), the caller sees a mask
    try t.expect(std.mem.indexOf(u8, ok, "GET /base/items/1?x=2") != null);
    try t.expect(std.mem.indexOf(u8, ok, "Authorization: Bearer [keygate:svc]") != null);
    try t.expect(std.mem.indexOf(u8, ok, "x-echo-auth: Bearer [keygate:svc]") != null);
    try t.expect(std.mem.indexOf(u8, ok, "sk_live_realvalue") == null);

    const no_ph = try ask(g.port, try std.fmt.allocPrint(a, "GET /svc/items/1 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{g.port}));
    defer t.allocator.free(no_ph);
    try t.expect(std.mem.startsWith(u8, no_ph, "HTTP/1.1 401"));

    const wrong_path = try ask(g.port, try std.fmt.allocPrint(a, "GET /svc/admin HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n\r\n", .{ g.port, ph }));
    defer t.allocator.free(wrong_path);
    try t.expect(std.mem.startsWith(u8, wrong_path, "HTTP/1.1 403"));

    const logged = try Io.Dir.cwd().readFileAlloc(t.io, log_path, a, .limited(64 * 1024));
    try t.expectEqual(3, std.mem.count(u8, logged, "\n"));
    try t.expect(std.mem.indexOf(u8, logged, "\"result\":\"allowed\",\"status\":200,\"masked\":") != null);
    try t.expect(std.mem.indexOf(u8, logged, "sk_live") == null);
    try t.expect(std.mem.indexOf(u8, logged, ph) == null);
}

test "decide: a request that would be read as two, or as another one" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const es = try testEntries(arena.allocator());
    const good = "Bearer kg-gh-00112233445566778899aabbccddeeff";
    // a bare line feed is a line's end to many services
    const extra = [_]std.http.Header{
        .{ .name = "X", .value = "a\n" },
        .{ .name = "X", .value = "a\nHost: b" },
        .{ .name = "X", .value = "a\rb" },
        .{ .name = "X", .value = "a\x00b" },
        .{ .name = "X", .value = "a\x7fb" },
        .{ .name = "DELETE /user HTTP/1.1\nY", .value = "b" },
        .{ .name = "DELETE /user HTTP/1.1", .value = "" },
        .{ .name = "X ", .value = "a" },
        .{ .name = "Host\t", .value = "a" },
        .{ .name = "", .value = "a" },
    };
    for (extra) |x| {
        const h = hdrs("127.0.0.1:7311", good) ++ .{x};
        const d = decide(es, 7311, "GET", "/gh/repos/me/scratch/x", &h, 0);
        try t.expectEqual(.bad_request, d.deny.status);
    }
    const h = hdrs("127.0.0.1:7311", good);
    for ([_][]const u8{ "?a=1 HTTP/1.1\nX: a", "?a\nb", "?a\rb", "?a\tb", "?a\x00", "?a b", "#a\nb" }) |tail| {
        const target = try std.mem.concat(arena.allocator(), u8, &.{ "/gh/repos/me/scratch/x", tail });
        const d = decide(es, 7311, "GET", target, &h, 0);
        try t.expectEqual(.bad_request, d.deny.status);
    }
    // a tab and letters outside ASCII are fine in a value
    const plain = hdrs("127.0.0.1:7311", good) ++ .{std.http.Header{ .name = "X-Name_1", .value = "a\tb \u{e9}" }};
    try t.expectEqualStrings("/repos/me/scratch/x?q=\u{e9}", decide(es, 7311, "GET", "/gh/repos/me/scratch/x?q=\u{e9}", &plain, 0).forward.rest);
}

/// A gateway in front of the stand-in, with a log in a temporary folder.
const Rig = struct {
    echo: Echo,
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    log: Log,
    log_path: []const u8,
    gate: *Gate,

    const ph = "kg-svc-ffeeddccbbaa99887766554433221100";
    const value = "sk_live_realvalue_abcdef123456";

    fn init(r: *Rig, allow: []const u8) !void {
        return r.initWith(allow, "http://127.0.0.1");
    }

    /// `service` is the stand-in's scheme and host; https makes it answer
    /// over TLS. `r` must not move afterwards: the gateway points at its log.
    fn initWith(r: *Rig, allow: []const u8, service: []const u8) !void {
        r.echo = if (std.mem.startsWith(u8, service, "https://")) try Echo.startSecure() else try Echo.start();
        errdefer r.echo.stop();
        r.arena = .init(t.allocator);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        // a port nothing listens on, for the secret whose service is down
        const closed = try sock.Listener.open(0);
        closed.close();
        const text = try std.fmt.allocPrint(a,
            \\[svc]
            \\upstream = {s}:{d}/base
            \\header = Authorization: Bearer {{secret}}
            \\{s}
            \\[down]
            \\upstream = http://127.0.0.1:{d}
            \\header = Authorization: Bearer {{secret}}
            \\allow = GET /
        , .{ service, r.echo.listener.port, allow, closed.port });
        const rs = (try rules.parse(a, text)).ok.keys;
        const es = try a.alloc(Entry, 2);
        es[0] = .{ .rule = rs[0], .value = value, .placeholder = ph };
        es[1] = .{ .rule = rs[1], .value = "down_realvalue_0123456789", .placeholder = "kg-down-00112233445566778899aabbccddeeff" };
        r.tmp = t.tmpDir(.{});
        errdefer r.tmp.cleanup();
        const dir = try r.tmp.dir.realPathFileAlloc(t.io, ".", a);
        r.log_path = try std.fs.path.join(a, &.{ dir, "log.jsonl" });
        r.log = try Log.open(t.io, r.log_path);
        errdefer r.log.close(t.io);
        r.gate = try Gate.start(t.allocator, t.io, es, 0, &r.log);
    }

    fn deinit(r: *Rig) void {
        r.gate.stop();
        r.log.close(t.io);
        r.tmp.cleanup();
        r.arena.deinit();
        r.echo.stop();
    }

    /// Sends `METHOD /path` with the placeholder, `extra` header lines and
    /// `body`; the whole answer, freed with the rig.
    fn send(r: *Rig, method: []const u8, path: []const u8, extra: []const u8, body: []const u8) ![]const u8 {
        const a = r.arena.allocator();
        const secret = if (std.mem.startsWith(u8, path, "/down")) "kg-down-00112233445566778899aabbccddeeff" else ph;
        const got = try ask(r.gate.port, try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n{s}\r\n{s}", .{ method, path, r.gate.port, secret, extra, body }));
        defer t.allocator.free(got);
        return a.dupe(u8, got);
    }

    fn logged(r: *Rig) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(t.io, r.log_path, r.arena.allocator(), .limited(64 * 1024));
    }
};

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "end to end: a request body reaches the service whole, with its length" {
    var r: Rig = undefined;
    try r.init("allow = POST /items/\nallow = PUT /items/");
    defer r.deinit();

    const json = "{\"title\":\"hello\"}";
    const post = try r.send("POST", "/svc/items/1?draft=1", "Content-Type: application/json\r\nContent-Length: 17\r\n", json);
    try t.expect(std.mem.startsWith(u8, post, "HTTP/1.1 200"));
    try t.expect(has(post, "POST /base/items/1?draft=1\n"));
    try t.expect(has(post, "Content-Type: application/json\n"));
    try t.expect(has(post, "Content-Length: 17\n"));
    try t.expect(std.mem.endsWith(u8, post, "\n" ++ json));
    try t.expect(has(post, "Authorization: Bearer [keygate:svc]\n"));
    try t.expect(!has(post, Rig.value));

    // sent in chunks: the service gets it in one piece, with a length
    const chunked = try r.send("PUT", "/svc/items/2", "Transfer-Encoding: chunked\r\n", "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n");
    try t.expect(std.mem.startsWith(u8, chunked, "HTTP/1.1 200"));
    try t.expect(has(chunked, "PUT /base/items/2\n"));
    try t.expect(has(chunked, "Content-Length: 11\n"));
    try t.expect(!has(chunked, "Transfer-Encoding"));
    try t.expect(std.mem.endsWith(u8, chunked, "\nhello world"));

    // a POST without a body
    const empty = try r.send("POST", "/svc/items/3", "Content-Length: 0\r\n", "");
    try t.expect(std.mem.startsWith(u8, empty, "HTTP/1.1 200"));
    try t.expect(has(empty, "Content-Length: 0\n"));

    // the value in a body the service sends back is masked there too
    const echoed = try r.send("POST", "/svc/items/4", "Content-Length: 30\r\n", Rig.value);
    try t.expect(std.mem.endsWith(u8, echoed, "\n[keygate:svc]"));

    const log = try r.logged();
    try t.expectEqual(4, std.mem.count(u8, log, "\"result\":\"allowed\",\"status\":200"));
    try t.expect(has(log, "\"method\":\"POST\",\"path\":\"/items/1\""));
    try t.expect(!has(log, "hello"));
}

test "end to end: a request too large, and answers that can't be passed on" {
    var r: Rig = undefined;
    try r.init("allow = * /items/");
    defer r.deinit();

    const compressed = try r.send("GET", "/svc/items/compressed", "", "");
    try t.expect(std.mem.startsWith(u8, compressed, "HTTP/1.1 502"));
    try t.expect(has(compressed, "keygate: the service answered compressed, so the answer can't be checked for the secret"));
    try t.expect(!has(compressed, Rig.value));

    const down = try r.send("GET", "/down/x", "", "");
    try t.expect(std.mem.startsWith(u8, down, "HTTP/1.1 502"));
    try t.expect(has(down, "keygate: could not connect to the service"));

    r.gate.max_request = 8;
    const big_request = try r.send("POST", "/svc/items/1", "Content-Length: 20\r\n", "01234567890123456789");
    try t.expect(std.mem.startsWith(u8, big_request, "HTTP/1.1 413"));
    try t.expect(has(big_request, "keygate: request body too large"));

    r.gate.limits.max_body = 16;
    const big_answer = try r.send("GET", "/svc/items/1", "", "");
    try t.expect(std.mem.startsWith(u8, big_answer, "HTTP/1.1 502"));
    try t.expect(has(big_answer, "keygate: the answer is too large"));

    r.gate.limits = .{ .idle_ms = 150 };
    const slow = try r.send("GET", "/svc/items/slow", "", "");
    try t.expect(std.mem.startsWith(u8, slow, "HTTP/1.1 502"));
    try t.expect(has(slow, "keygate: the service did not answer in time"));

    const log = try r.logged();
    try t.expectEqual(5, std.mem.count(u8, log, "\n"));
    try t.expectEqual(4, std.mem.count(u8, log, "\"result\":\"failed\""));
    try t.expect(has(log, "\"result\":\"denied\",\"reason\":\"request body too large\",\"status\":413"));
    try t.expect(has(log, "\"secret\":\"down\",\"method\":\"GET\",\"path\":\"/x\",\"result\":\"failed\",\"reason\":\"could not connect to the service\",\"status\":502"));
    try t.expect(!has(log, Rig.value));
}

/// A bundle that holds the stand-in's certificate and nothing else, in
/// place of the system's certificates. The gateway frees it when it stops.
fn trustOnly(r: *Rig, der: []const u8) !void {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(t.allocator);
    const now = Io.Clock.real.now(t.io).toSeconds();
    if (der.len > 0) {
        const start: u32 = @intCast(bundle.bytes.items.len);
        try bundle.bytes.appendSlice(t.allocator, der);
        try bundle.parseCert(t.allocator, start, now);
    }
    if (r.gate.certs.bundle) |*old| old.deinit(t.allocator);
    r.gate.certs.bundle = bundle;
}

test "end to end over https: a certificate the gateway trusts, one it doesn't, and a wrong name" {
    var r: Rig = undefined;
    try r.initWith("allow = * /items/", "https://localhost");
    defer r.deinit();
    const cert = r.echo.secure.?.identity.cert();

    // nothing vouches for the service's certificate: refused, nothing sent
    try trustOnly(&r, "");
    const unknown = try r.send("GET", "/svc/items/1", "", "");
    try t.expect(std.mem.startsWith(u8, unknown, "HTTP/1.1 502"));
    try t.expect(has(unknown, "keygate: the service's https certificate was not accepted"));

    // with its certificate among the trusted ones the request goes through
    try trustOnly(&r, cert);
    const ok = try r.send("GET", "/svc/items/1?x=2", "", "");
    try t.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    try t.expect(has(ok, "GET /base/items/1?x=2\n"));
    try t.expect(has(ok, "Authorization: Bearer [keygate:svc]\n"));
    try t.expect(has(ok, "x-echo-auth: Bearer [keygate:svc]"));
    try t.expect(!has(ok, Rig.value));

    // a body, larger than one TLS record, both ways
    const big = try r.arena.allocator().alloc(u8, 40_000);
    for (big, 0..) |*b, i| b.* = "abcdefghijklmnopqrstuvwxyz"[i % 26];
    const post = try r.send("POST", "/svc/items/2", "Content-Length: 40000\r\n", big);
    try t.expect(std.mem.startsWith(u8, post, "HTTP/1.1 200"));
    try t.expect(has(post, "Content-Length: 40000\n"));
    try t.expect(std.mem.endsWith(u8, post, big));

    const log = try r.logged();
    try t.expectEqual(2, std.mem.count(u8, log, "\"result\":\"allowed\",\"status\":200"));
    try t.expect(has(log, "\"result\":\"failed\",\"reason\":\"the service's https certificate was not accepted\",\"status\":502"));
    try t.expect(!has(log, Rig.value));
}

test "end to end over https: a certificate for another name is refused" {
    // the stand-in's certificate is for "localhost", not for 127.0.0.1
    var r: Rig = undefined;
    try r.initWith("allow = * /items/", "https://127.0.0.1");
    defer r.deinit();
    try trustOnly(&r, r.echo.secure.?.identity.cert());
    const wrong_name = try r.send("GET", "/svc/items/1", "", "");
    try t.expect(std.mem.startsWith(u8, wrong_name, "HTTP/1.1 502"));
    try t.expect(has(wrong_name, "keygate: the service's https certificate was not accepted"));
    try t.expect(!has(wrong_name, Rig.value));
}

/// Sends `bytes` on a connection of its own; whatever comes back, freed with
/// the rig. Nothing, when the gateway just closes it.
fn poke(r: *Rig, bytes: []const u8) ![]const u8 {
    const got = ask(r.gate.port, bytes) catch return "";
    defer t.allocator.free(got);
    return r.arena.allocator().dupe(u8, got);
}

test "end to end: requests that make no sense end their connection, not keygate" {
    var r: Rig = undefined;
    try r.init("allow = GET /items/\nallow = HEAD /items/\nallow = POST /items/");
    defer r.deinit();
    const a = r.arena.allocator();
    const who = try std.fmt.allocPrint(a, "Host: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n", .{ r.gate.port, Rig.ph });

    // chunks as long as a number goes, and longer; ones that don't end
    for ([_][]const u8{ "fffffffffffffffe\r\nabc", "ffffffffffffffff\r\nabc", "10000000000000000\r\nabc", "3\r\nabcX\r\n0\r\n\r\n", "-1\r\nabc\r\n0\r\n\r\n" }) |chunks| {
        for ([_][]const u8{ "/svc/items/1", "/nobody" }) |path| {
            const got = try poke(&r, try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\n{s}Connection: close\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{ path, who, chunks }));
            try t.expect(!std.mem.startsWith(u8, got, "HTTP/1.1 200"));
        }
    }
    // a length on a HEAD, on a connection that is kept
    for ([_][]const u8{ "/svc/items/1", "/svc/other", "/nobody" }) |path| {
        _ = try poke(&r, try std.fmt.allocPrint(a, "HEAD {s} HTTP/1.1\r\n{s}Content-Length: 3\r\n\r\nabcGET /nobody HTTP/1.1\r\n{s}Connection: close\r\n\r\n", .{ path, who, who }));
    }
    // heads that end in bare line feeds, or (the library's reading of one,
    // at some places in it, others on another processor) before their end
    for (0..16) |pad| {
        for ([_][]const u8{ "\n\n", "\r\x03\r\n0\r\n\r\n" }) |end| {
            const got = try poke(&r, try std.fmt.allocPrint(a, "GET /svc/items/1 HTTP/1.1\r\n{s}Connection: close\r\nX: {s}{s}", .{ who, "aaaaaaaaaaaaaaaa"[0..pad], end }));
            try t.expect(!std.mem.startsWith(u8, got, "HTTP/1.1 200"));
        }
    }
    const good = try r.send("GET", "/svc/items/9", "", "");
    try t.expect(std.mem.startsWith(u8, good, "HTTP/1.1 200"));
}

test "end to end: a body that ends early isn't sent on" {
    var r: Rig = undefined;
    try r.init("allow = GET /items/\nallow = POST /items/");
    defer r.deinit();
    const c = try sock.connect(t.io, "127.0.0.1", r.gate.port, 2000);
    var rb: [256]u8 = undefined;
    var wb: [1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, c, &rb, &wb, 5000);
    try sk.writer.print("POST /svc/items/1 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 10\r\n\r\nabc", .{ r.gate.port, Rig.ph });
    try sk.writer.flush();
    sk.close();
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    _ = try r.send("GET", "/svc/items/9", "", "");
    const log = try r.logged();
    try t.expect(!has(log, "/items/1\""));
    try t.expect(has(log, "/items/9\""));
}

test "end to end: a second request inside a header or the path never reaches the service" {
    var r: Rig = undefined;
    try r.init("allow = GET /items/");
    defer r.deinit();
    const a = r.arena.allocator();
    const who = try std.fmt.allocPrint(a, "Host: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n", .{ r.gate.port, Rig.ph });
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "GET /svc/items/1 HTTP/1.1\r\n{s}X: a\n\r\nDELETE /user HTTP/1.1\nY: b\r\n\r\n", .{who}),
        try std.fmt.allocPrint(a, "GET /svc/items/1 HTTP/1.1\r\n{s}X: a\nTransfer-Encoding: chunked\r\n\r\n", .{who}),
        try std.fmt.allocPrint(a, "GET /svc/items/1?a=1\nX:b HTTP/1.1\r\n{s}\r\n", .{who}),
    }) |bytes| {
        const got = try poke(&r, bytes);
        try t.expect(std.mem.startsWith(u8, got, "HTTP/1.1 400"));
    }
    const good = try r.send("GET", "/svc/items/9", "", "");
    try t.expect(std.mem.startsWith(u8, good, "HTTP/1.1 200"));
    const log = try r.logged();
    try t.expectEqual(1, std.mem.count(u8, log, "\"result\":\"allowed\""));
    try t.expect(has(log, "/items/9\""));
    try t.expectEqual(3, std.mem.count(u8, log, "\"result\":\"denied\""));
}
