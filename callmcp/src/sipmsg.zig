//! SIP messages (RFC 3261): building the requests a caller sends and the
//! answers it gives, and reading what comes back. Text over UDP, one
//! message a datagram.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Header = struct { name: []const u8, value: []const u8 };

pub const CSeq = struct { n: u32, method: []const u8 };

pub const Msg = struct {
    /// 0 for a request.
    status: u16 = 0,
    reason: []const u8 = "",
    /// Empty for a response.
    method: []const u8 = "",
    uri: []const u8 = "",
    headers: []const Header = &.{},
    body: []const u8 = "",

    pub fn isRequest(m: *const Msg) bool {
        return m.status == 0;
    }

    /// The first header of that name; names are compared without case.
    pub fn get(m: *const Msg, name: []const u8) ?[]const u8 {
        for (m.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// Every value of the headers of that name, in order, a header that
    /// lists several split at its commas.
    pub fn list(m: *const Msg, a: Allocator, name: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (m.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            var start: usize = 0;
            var angle = false;
            var quote = false;
            for (h.value, 0..) |c, i| {
                if (c == '"') quote = !quote else if (!quote and c == '<') angle = true else if (!quote and c == '>') angle = false else if (c == ',' and !quote and !angle) {
                    try out.append(a, std.mem.trim(u8, h.value[start..i], " \t"));
                    start = i + 1;
                }
            }
            try out.append(a, std.mem.trim(u8, h.value[start..], " \t"));
        }
        return out.items;
    }

    pub fn cseq(m: *const Msg) ?CSeq {
        const v = m.get("CSeq") orelse return null;
        var it = std.mem.tokenizeAny(u8, v, " \t");
        const n = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        return .{ .n = n, .method = it.next() orelse return null };
    }
};

/// The short names of section 20, as the long ones.
fn longName(name: []const u8) []const u8 {
    if (name.len != 1) return name;
    return switch (std.ascii.toLower(name[0])) {
        'i' => "Call-ID",
        'm' => "Contact",
        'l' => "Content-Length",
        'f' => "From",
        't' => "To",
        'v' => "Via",
        'c' => "Content-Type",
        'k' => "Supported",
        's' => "Subject",
        'e' => "Content-Encoding",
        else => name,
    };
}

/// Reads one datagram. The slices point into `bytes` (or, for a header
/// written over several lines, into memory from `a`).
pub fn parse(a: Allocator, bytes: []const u8) error{ NotSip, OutOfMemory }!Msg {
    var head = bytes;
    var body: []const u8 = "";
    if (std.mem.indexOf(u8, bytes, "\r\n\r\n")) |i| {
        head = bytes[0..i];
        body = bytes[i + 4 ..];
    } else if (std.mem.indexOf(u8, bytes, "\n\n")) |i| {
        head = bytes[0..i];
        body = bytes[i + 2 ..];
    }
    var lines = std.mem.splitScalar(u8, head, '\n');
    const first = std.mem.trim(u8, lines.next() orelse return error.NotSip, " \t\r");
    var m: Msg = .{};
    if (std.mem.startsWith(u8, first, "SIP/2.0 ")) {
        const rest = first[8..];
        if (rest.len < 3) return error.NotSip;
        m.status = std.fmt.parseInt(u16, rest[0..3], 10) catch return error.NotSip;
        if (m.status < 100 or m.status > 699) return error.NotSip;
        m.reason = std.mem.trim(u8, rest[3..], " ");
    } else {
        var it = std.mem.tokenizeScalar(u8, first, ' ');
        m.method = it.next() orelse return error.NotSip;
        m.uri = it.next() orelse return error.NotSip;
        if (!std.mem.eql(u8, it.next() orelse "", "SIP/2.0") or it.next() != null) return error.NotSip;
        for (m.method) |c| if (!std.ascii.isUpper(c)) return error.NotSip;
    }
    var headers: std.ArrayList(Header) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') {
            // a header that goes on in the next line
            if (headers.items.len == 0) return error.NotSip;
            const last = &headers.items[headers.items.len - 1];
            last.value = try std.fmt.allocPrint(a, "{s} {s}", .{ last.value, std.mem.trim(u8, line, " \t") });
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.NotSip;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (name.len == 0) return error.NotSip;
        try headers.append(a, .{ .name = longName(name), .value = std.mem.trim(u8, line[colon + 1 ..], " \t") });
    }
    m.headers = headers.items;
    if (m.get("Content-Length")) |v| {
        // section 18.3: more than the length says is dropped, less is an error
        const n = std.fmt.parseInt(usize, v, 10) catch return error.NotSip;
        if (n > body.len) return error.NotSip;
        body = body[0..n];
    }
    m.body = body;
    return m;
}

/// The address between < and > of a From, To, Contact or Route value; a
/// value without them up to its first parameter.
pub fn uriOf(value: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, value, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, value, lt, '>') orelse value.len;
        return value[lt + 1 .. gt];
    }
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return std.mem.trim(u8, value[0..end], " \t");
}

/// A parameter of a header value, such as the tag of a To or the branch
/// of a Via: what follows ";name=" after the address.
pub fn param(value: []const u8, name: []const u8) ?[]const u8 {
    var rest = value;
    if (std.mem.indexOfScalar(u8, value, '>')) |gt| rest = value[gt + 1 ..];
    var it = std.mem.splitScalar(u8, rest, ';');
    _ = it.next();
    while (it.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t");
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, p[0..eq], " \t"), name)) return std.mem.trim(u8, p[eq + 1 ..], " \t");
    }
    return null;
}

/// Whether `s` can stand in a header or as a Request-URI: one line, no
/// spaces or control bytes. What a message from the network named goes
/// through this before it is written into one of ours.
pub fn clean(s: []const u8) bool {
    if (s.len == 0 or s.len > 512) return false;
    for (s) |c| if (c <= ' ' or c == 0x7f or c == '<' or c == '>') return false;
    return true;
}

pub const Request = struct {
    method: []const u8,
    uri: []const u8,
    /// This side's address and port, for the Via.
    via: []const u8,
    /// Without the "z9hG4bK" every branch starts with.
    branch: []const u8,
    /// The whole value, tag included.
    from: []const u8,
    to: []const u8,
    call_id: []const u8,
    cseq: u32,
    /// The method named in CSeq, when it is not the request's own.
    cseq_method: ?[]const u8 = null,
    contact: ?[]const u8 = null,
    /// The addresses for Route headers, in order.
    routes: []const []const u8 = &.{},
    /// Authorization or Proxy-Authorization.
    auth: ?Header = null,
    agent: []const u8 = "callmcp",
    allow: bool = false,
    /// REGISTER: how long the Contact is to be kept, in seconds; 0 removes it.
    expires: ?u32 = null,
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
};

pub const magic = "z9hG4bK";

pub fn request(a: Allocator, r: Request) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s} {s} SIP/2.0\r\n", .{ r.method, r.uri });
    // rport (RFC 3581): answer to the port this came from
    try o.print(a, "Via: SIP/2.0/UDP {s};branch=" ++ magic ++ "{s};rport\r\n", .{ r.via, r.branch });
    try o.appendSlice(a, "Max-Forwards: 70\r\n");
    for (r.routes) |route| try o.print(a, "Route: <{s}>\r\n", .{route});
    try o.print(a, "From: {s}\r\nTo: {s}\r\nCall-ID: {s}\r\nCSeq: {d} {s}\r\n", .{ r.from, r.to, r.call_id, r.cseq, r.cseq_method orelse r.method });
    if (r.contact) |c| try o.print(a, "Contact: {s}\r\n", .{c});
    if (r.expires) |n| try o.print(a, "Expires: {d}\r\n", .{n});
    if (r.auth) |h| try o.print(a, "{s}: {s}\r\n", .{ h.name, h.value });
    if (r.allow) try o.appendSlice(a, "Allow: INVITE, ACK, BYE, CANCEL, OPTIONS\r\n");
    try o.print(a, "User-Agent: {s}\r\n", .{r.agent});
    if (r.content_type) |t| try o.print(a, "Content-Type: {s}\r\n", .{t});
    try o.print(a, "Content-Length: {d}\r\n\r\n", .{r.body.len});
    try o.appendSlice(a, r.body);
    return o.toOwnedSlice(a);
}

pub const Reply = struct {
    status: u16,
    reason: []const u8,
    /// Added to the To when it has none yet.
    to_tag: ?[]const u8 = null,
    contact: ?[]const u8 = null,
    /// An answer that sets up a dialog gives the request's Record-Route
    /// headers back, in their order (section 12.1.1).
    record_route: bool = false,
    allow: bool = false,
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
};

/// The answer to `req`: its Via headers, From, To, Call-ID and CSeq go
/// back as they came.
pub fn response(a: Allocator, req: *const Msg, r: Reply) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "SIP/2.0 {d} {s}\r\n", .{ r.status, r.reason });
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Via")) try o.print(a, "Via: {s}\r\n", .{h.value});
    }
    if (r.record_route) for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Record-Route")) try o.print(a, "Record-Route: {s}\r\n", .{h.value});
    };
    try o.print(a, "From: {s}\r\n", .{req.get("From") orelse ""});
    const to = req.get("To") orelse "";
    try o.print(a, "To: {s}", .{to});
    if (r.to_tag) |tag| {
        if (param(to, "tag") == null) try o.print(a, ";tag={s}", .{tag});
    }
    try o.print(a, "\r\nCall-ID: {s}\r\nCSeq: {s}\r\n", .{ req.get("Call-ID") orelse "", req.get("CSeq") orelse "" });
    if (r.contact) |c| try o.print(a, "Contact: {s}\r\n", .{c});
    if (r.allow) try o.appendSlice(a, "Allow: INVITE, ACK, BYE, CANCEL, OPTIONS\r\n");
    if (r.content_type) |t| try o.print(a, "Content-Type: {s}\r\n", .{t});
    try o.print(a, "Content-Length: {d}\r\n\r\n", .{r.body.len});
    try o.appendSlice(a, r.body);
    return o.toOwnedSlice(a);
}

/// The user part of a sip:, sips: or tel: address: what stands before the
/// @ (and before a password), or all of a tel: address up to its first
/// parameter. "" when there is none.
pub fn userOf(uri: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(uri, "tel:")) {
        const rest = uri[4..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, ';') orelse rest.len];
    }
    const rest = afterScheme(uri) orelse return "";
    const at = std.mem.indexOfScalar(u8, rest, '@') orelse return "";
    const user = rest[0..at];
    return user[0 .. std.mem.indexOfScalar(u8, user, ':') orelse user.len];
}

/// The host of a sip: or sips: address, without port and parameters.
pub fn hostOf(uri: []const u8) []const u8 {
    var rest = afterScheme(uri) orelse return "";
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, ":;?") orelse rest.len];
}

fn afterScheme(uri: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(uri, "sips:")) return uri[5..];
    if (std.ascii.startsWithIgnoreCase(uri, "sip:")) return uri[4..];
    return null;
}

/// A header that is a number of seconds, such as Expires or Min-Expires.
pub fn headerSeconds(m: *const Msg, name: []const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, m.get(name) orelse return null, " \t"), 10) catch null;
}

/// How long the registrar keeps the Contact `ours` (an address, without
/// < and >), from its 200 to a REGISTER: the `expires` of that Contact,
/// else the Expires header (sections 10.2.4 and 10.3). null when the
/// answer does not list our Contact or says no time.
pub fn granted(a: Allocator, m: *const Msg, ours: []const u8) !?u32 {
    for (try m.list(a, "Contact")) |c| {
        const uri = uriOf(c);
        // the registrar may have added parameters to the address
        if (!std.ascii.startsWithIgnoreCase(uri, ours)) continue;
        if (uri.len > ours.len and uri[ours.len] != ';') continue;
        if (param(c, "expires")) |v| return std.fmt.parseInt(u32, v, 10) catch null;
        return headerSeconds(m, "Expires");
    }
    return null;
}

/// What a final answer to an INVITE means for the call.
pub const Outcome = enum {
    answered,
    /// 401, 407: sign in and send it again.
    challenge,
    /// 486, 600.
    busy,
    /// 603.
    declined,
    /// 408, 480, 487: nobody took it.
    no_answer,
    /// 403.
    forbidden,
    /// 404, 484, 604: the provider knows no such number.
    no_such_number,
    /// 488, 606: no audio both sides can use.
    no_common_audio,
    /// Anything else.
    refused,
};

pub fn outcome(status: u16) Outcome {
    return switch (status) {
        200...299 => .answered,
        401, 407 => .challenge,
        486, 600 => .busy,
        603 => .declined,
        408, 480, 487 => .no_answer,
        403 => .forbidden,
        404, 484, 604 => .no_such_number,
        488, 606 => .no_common_audio,
        else => .refused,
    };
}

const testing = std.testing;

test "an_invite_is_built_with_the_fields_every_request_has" {
    const a = testing.allocator;
    const sdp = "v=0\r\n";
    const text = try request(a, .{
        .method = "INVITE",
        .uri = "sip:+38610000101@sip.example.net",
        .via = "192.0.2.10:40123",
        .branch = "a1b2",
        .from = "<sip:+38610000199@sip.example.net>;tag=f1",
        .to = "<sip:+38610000101@sip.example.net>",
        .call_id = "c1@192.0.2.10",
        .cseq = 1,
        .contact = "<sip:1000042@192.0.2.10:40123>",
        .allow = true,
        .agent = "callmcp/0.1",
        .content_type = "application/sdp",
        .body = sdp,
    });
    defer a.free(text);
    try testing.expectEqualStrings("INVITE sip:+38610000101@sip.example.net SIP/2.0\r\n" ++
        "Via: SIP/2.0/UDP 192.0.2.10:40123;branch=z9hG4bKa1b2;rport\r\n" ++
        "Max-Forwards: 70\r\n" ++
        "From: <sip:+38610000199@sip.example.net>;tag=f1\r\n" ++
        "To: <sip:+38610000101@sip.example.net>\r\n" ++
        "Call-ID: c1@192.0.2.10\r\n" ++
        "CSeq: 1 INVITE\r\n" ++
        "Contact: <sip:1000042@192.0.2.10:40123>\r\n" ++
        "Allow: INVITE, ACK, BYE, CANCEL, OPTIONS\r\n" ++
        "User-Agent: callmcp/0.1\r\n" ++
        "Content-Type: application/sdp\r\n" ++
        "Content-Length: 5\r\n\r\nv=0\r\n", text);
    // and it reads back
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const m = try parse(arena_state.allocator(), text);
    try testing.expect(m.isRequest());
    try testing.expectEqualStrings("INVITE", m.method);
    try testing.expectEqualStrings("sip:+38610000101@sip.example.net", m.uri);
    try testing.expectEqualStrings("z9hG4bKa1b2", param(m.get("via").?, "branch").?);
    try testing.expectEqual(@as(u32, 1), m.cseq().?.n);
    try testing.expectEqualStrings("INVITE", m.cseq().?.method);
    try testing.expectEqualStrings(sdp, m.body);
}

test "ack_cancel_and_bye_name_their_method_in_cseq_and_carry_routes_and_credentials" {
    const a = testing.allocator;
    const ack = try request(a, .{ .method = "ACK", .uri = "sip:callee@198.51.100.7:5070", .via = "192.0.2.10:40123", .branch = "b2", .from = "<sip:a@x>;tag=f1", .to = "<sip:b@x>;tag=t9", .call_id = "c1", .cseq = 2, .routes = &.{ "sip:p2.example.net;lr", "sip:p1.example.net;lr" }, .auth = .{ .name = "Proxy-Authorization", .value = "Digest x" } });
    defer a.free(ack);
    try testing.expect(std.mem.startsWith(u8, ack, "ACK sip:callee@198.51.100.7:5070 SIP/2.0\r\n"));
    try testing.expect(std.mem.indexOf(u8, ack, "\r\nRoute: <sip:p2.example.net;lr>\r\nRoute: <sip:p1.example.net;lr>\r\nFrom: ") != null);
    try testing.expect(std.mem.indexOf(u8, ack, "\r\nCSeq: 2 ACK\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, ack, "\r\nProxy-Authorization: Digest x\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, ack, "\r\nContent-Length: 0\r\n\r\n"));
    try testing.expect(std.mem.indexOf(u8, ack, "Contact") == null and std.mem.indexOf(u8, ack, "Allow") == null);
    const cancel = try request(a, .{ .method = "CANCEL", .uri = "sip:b@x", .via = "192.0.2.10:40123", .branch = "b1", .from = "<sip:a@x>;tag=f1", .to = "<sip:b@x>", .call_id = "c1", .cseq = 2 });
    defer a.free(cancel);
    try testing.expect(std.mem.indexOf(u8, cancel, "\r\nCSeq: 2 CANCEL\r\n") != null);
}

test "a_response_is_read_with_its_status_headers_and_body" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a, "SIP/2.0 200 OK\r\n" ++
        "Via: SIP/2.0/UDP 192.0.2.10:40123;branch=z9hG4bKa1b2;rport=40123;received=203.0.113.5\r\n" ++
        "Record-Route: <sip:p1.example.net;lr>, <sip:p2.example.net;lr>\r\n" ++
        "record-route: <sip:p3.example.net;lr>\r\n" ++
        "f: \"Owner, Example\" <sip:+38610000199@sip.example.net>;tag=f1\r\n" ++
        "t: <sip:+38610000101@sip.example.net>;tag=t9\r\n" ++
        "i: c1@192.0.2.10\r\n" ++
        "CSeq: 2 INVITE\r\n" ++
        "m: <sip:callee@198.51.100.7:5070;transport=udp>\r\n" ++
        "c: application/sdp\r\n" ++
        "l: 5\r\n\r\nv=0\r\nextra bytes that the length does not cover");
    try testing.expect(!m.isRequest());
    try testing.expectEqual(@as(u16, 200), m.status);
    try testing.expectEqualStrings("OK", m.reason);
    try testing.expectEqualStrings("v=0\r\n", m.body);
    try testing.expectEqualStrings("c1@192.0.2.10", m.get("Call-ID").?);
    try testing.expectEqualStrings("t9", param(m.get("To").?, "tag").?);
    try testing.expectEqualStrings("f1", param(m.get("From").?, "tag").?);
    try testing.expectEqualStrings("sip:callee@198.51.100.7:5070;transport=udp", uriOf(m.get("Contact").?));
    try testing.expectEqualStrings("application/sdp", m.get("content-type").?);
    try testing.expectEqualStrings("INVITE", m.cseq().?.method);
    try testing.expectEqualStrings("203.0.113.5", param(m.get("Via").?, "received").?);
    const routes = try m.list(a, "Record-Route");
    try testing.expectEqual(@as(usize, 3), routes.len);
    try testing.expectEqualStrings("sip:p2.example.net;lr", uriOf(routes[1]));
    try testing.expectEqualStrings("sip:p3.example.net;lr", uriOf(routes[2]));
    // the comma inside the quoted name does not split a list
    try testing.expectEqual(@as(usize, 1), (try m.list(a, "From")).len);
    try testing.expect(m.get("Subject") == null);
}

test "headers_over_several_lines_bare_newlines_and_a_missing_length" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a, "SIP/2.0 401 Unauthorized\nWWW-Authenticate: Digest realm=\"r\",\n nonce=\"n\"\nCSeq: 1 INVITE\n\nbody to the end");
    try testing.expectEqual(@as(u16, 401), m.status);
    try testing.expectEqualStrings("Digest realm=\"r\", nonce=\"n\"", m.get("WWW-Authenticate").?);
    try testing.expectEqualStrings("body to the end", m.body);
    const bye = try parse(a, "BYE sip:1000042@192.0.2.10:40123 SIP/2.0\r\nCSeq: 7 BYE\r\n\r\n");
    try testing.expectEqualStrings("BYE", bye.method);
    try testing.expectEqualStrings("", bye.body);
}

test "what_is_not_sip_is_not_read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.NotSip, parse(a, ""));
    try testing.expectError(error.NotSip, parse(a, "\r\n\r\n"));
    try testing.expectError(error.NotSip, parse(a, "HTTP/1.1 200 OK\r\n\r\n"));
    try testing.expectError(error.NotSip, parse(a, "SIP/2.0 99 Low\r\n\r\n"));
    try testing.expectError(error.NotSip, parse(a, "SIP/2.0 abc\r\n\r\n"));
    try testing.expectError(error.NotSip, parse(a, "bye sip:x SIP/2.0\r\n\r\n"));
    try testing.expectError(error.NotSip, parse(a, "BYE sip:x SIP/2.0\r\nno colon here\r\n\r\n"));
    // a body shorter than its length says
    try testing.expectError(error.NotSip, parse(a, "SIP/2.0 200 OK\r\nContent-Length: 10\r\n\r\nshort"));
    try testing.expectError(error.NotSip, parse(a, &[_]u8{ 0x80, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 }));
}

test "an_answer_to_a_request_gives_back_its_vias_and_names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bye = try parse(a, "BYE sip:1000042@192.0.2.10:40123 SIP/2.0\r\n" ++
        "Via: SIP/2.0/UDP p1.example.net;branch=z9hG4bKx1\r\n" ++
        "Via: SIP/2.0/UDP 198.51.100.7:5070;branch=z9hG4bKx0\r\n" ++
        "From: <sip:+38610000101@sip.example.net>;tag=t9\r\n" ++
        "To: <sip:+38610000199@sip.example.net>;tag=f1\r\n" ++
        "Call-ID: c1@192.0.2.10\r\nCSeq: 7 BYE\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqualStrings("SIP/2.0 200 OK\r\n" ++
        "Via: SIP/2.0/UDP p1.example.net;branch=z9hG4bKx1\r\n" ++
        "Via: SIP/2.0/UDP 198.51.100.7:5070;branch=z9hG4bKx0\r\n" ++
        "From: <sip:+38610000101@sip.example.net>;tag=t9\r\n" ++
        "To: <sip:+38610000199@sip.example.net>;tag=f1\r\n" ++
        "Call-ID: c1@192.0.2.10\r\nCSeq: 7 BYE\r\nContent-Length: 0\r\n\r\n", try response(a, &bye, .{ .status = 200, .reason = "OK", .to_tag = "unused" }));
    const options = try parse(a, "OPTIONS sip:x SIP/2.0\r\nVia: SIP/2.0/UDP h;branch=z9hG4bKo\r\nFrom: <sip:a@h>;tag=1\r\nTo: <sip:x>\r\nCall-ID: o1\r\nCSeq: 1 OPTIONS\r\n\r\n");
    const ans = try response(a, &options, .{ .status = 200, .reason = "OK", .to_tag = "tt" });
    try testing.expect(std.mem.indexOf(u8, ans, "\r\nTo: <sip:x>;tag=tt\r\n") != null);
}

test "addresses_and_parameters_are_taken_out_of_header_values" {
    try testing.expectEqualStrings("sip:a@h", uriOf("\"A\" <sip:a@h>;tag=1"));
    try testing.expectEqualStrings("sip:a@h;lr", uriOf("<sip:a@h;lr>"));
    try testing.expectEqualStrings("sip:a@h", uriOf("sip:a@h;tag=1"));
    try testing.expectEqualStrings("1", param("sip:a@h;tag=1", "tag").?);
    // a parameter of the address is not one of the header
    try testing.expect(param("<sip:a@h;tag=inside>", "tag") == null);
    try testing.expectEqualStrings("z", param("<sip:a@h;x=y>;x=z ; TAG = q", "x").?);
    try testing.expectEqualStrings("q", param("<sip:a@h;x=y>;x=z ; TAG = q", "tag").?);
    try testing.expect(clean("sip:callee@198.51.100.7:5070;transport=udp"));
    try testing.expect(!clean("sip:x@h\r\nRoute: <sip:evil>"));
    try testing.expect(!clean("sip:x@h extra"));
    try testing.expect(!clean(""));
}

test "final_answers_are_sorted_into_plain_outcomes" {
    try testing.expectEqual(Outcome.answered, outcome(200));
    try testing.expectEqual(Outcome.challenge, outcome(401));
    try testing.expectEqual(Outcome.challenge, outcome(407));
    try testing.expectEqual(Outcome.busy, outcome(486));
    try testing.expectEqual(Outcome.busy, outcome(600));
    try testing.expectEqual(Outcome.declined, outcome(603));
    try testing.expectEqual(Outcome.no_answer, outcome(480));
    try testing.expectEqual(Outcome.no_answer, outcome(487));
    try testing.expectEqual(Outcome.no_answer, outcome(408));
    try testing.expectEqual(Outcome.forbidden, outcome(403));
    try testing.expectEqual(Outcome.no_such_number, outcome(404));
    try testing.expectEqual(Outcome.no_such_number, outcome(604));
    try testing.expectEqual(Outcome.no_common_audio, outcome(488));
    try testing.expectEqual(Outcome.refused, outcome(503));
    try testing.expectEqual(Outcome.refused, outcome(302));
    try testing.expectEqual(Outcome.refused, outcome(699));
}

// ---- calls coming in ----

test "a_register_names_the_server_the_account_and_one_contact_with_its_time" {
    const a = testing.allocator;
    const text = try request(a, .{ .method = "REGISTER", .uri = "sip:sip.example.net", .via = "192.0.2.10:40123", .branch = "r1", .from = "<sip:1000042@sip.example.net>;tag=f1", .to = "<sip:1000042@sip.example.net>", .call_id = "reg1@192.0.2.10", .cseq = 3, .contact = "<sip:1000042@192.0.2.10:40123>", .expires = 300, .agent = "callmcp/0.1" });
    defer a.free(text);
    try testing.expectEqualStrings("REGISTER sip:sip.example.net SIP/2.0\r\n" ++
        "Via: SIP/2.0/UDP 192.0.2.10:40123;branch=z9hG4bKr1;rport\r\n" ++
        "Max-Forwards: 70\r\n" ++
        "From: <sip:1000042@sip.example.net>;tag=f1\r\n" ++
        "To: <sip:1000042@sip.example.net>\r\n" ++
        "Call-ID: reg1@192.0.2.10\r\n" ++
        "CSeq: 3 REGISTER\r\n" ++
        "Contact: <sip:1000042@192.0.2.10:40123>\r\n" ++
        "Expires: 300\r\n" ++
        "User-Agent: callmcp/0.1\r\n" ++
        "Content-Length: 0\r\n\r\n", text);
    // signing out is the same request with no time left
    const out = try request(a, .{ .method = "REGISTER", .uri = "sip:sip.example.net", .via = "192.0.2.10:40123", .branch = "r2", .from = "<sip:1000042@sip.example.net>;tag=f1", .to = "<sip:1000042@sip.example.net>", .call_id = "reg1@192.0.2.10", .cseq = 4, .contact = "<sip:1000042@192.0.2.10:40123>", .expires = 0 });
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\r\nExpires: 0\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Contact: *") == null);
}

const invite_in = "INVITE sip:1000042@192.0.2.10:40123 SIP/2.0\r\n" ++
    "Via: SIP/2.0/UDP sip.example.net:5060;branch=z9hG4bKin1\r\n" ++
    "Record-Route: <sip:p2.example.net;lr>\r\n" ++
    "Record-Route: <sip:p1.example.net;lr>\r\n" ++
    "From: \"Bistro\" <sip:+38610000101@sip.example.net>;tag=c7\r\n" ++
    "To: <sip:1000042@sip.example.net>\r\n" ++
    "Call-ID: in1@sip.example.net\r\nCSeq: 20 INVITE\r\n" ++
    "Contact: <sip:+38610000101@198.51.100.7:5060>\r\n" ++
    "P-Asserted-Identity: <tel:+38610000102;phone-context=x>\r\n" ++
    "Privacy: none\r\n" ++
    "Expires: 120\r\n" ++
    "Content-Type: application/sdp\r\nContent-Length: 5\r\n\r\nv=0\r\n";

test "the_answer_that_takes_a_call_has_a_tag_a_contact_the_routes_and_the_session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const inv = try parse(a, invite_in);
    try testing.expectEqualStrings("SIP/2.0 200 OK\r\n" ++
        "Via: SIP/2.0/UDP sip.example.net:5060;branch=z9hG4bKin1\r\n" ++
        "Record-Route: <sip:p2.example.net;lr>\r\n" ++
        "Record-Route: <sip:p1.example.net;lr>\r\n" ++
        "From: \"Bistro\" <sip:+38610000101@sip.example.net>;tag=c7\r\n" ++
        "To: <sip:1000042@sip.example.net>;tag=ours\r\n" ++
        "Call-ID: in1@sip.example.net\r\nCSeq: 20 INVITE\r\n" ++
        "Contact: <sip:1000042@192.0.2.10:40123>\r\n" ++
        "Allow: INVITE, ACK, BYE, CANCEL, OPTIONS\r\n" ++
        "Content-Type: application/sdp\r\nContent-Length: 5\r\n\r\nv=1\r\n", try response(a, &inv, .{ .status = 200, .reason = "OK", .to_tag = "ours", .contact = "<sip:1000042@192.0.2.10:40123>", .record_route = true, .allow = true, .content_type = "application/sdp", .body = "v=1\r\n" }));
    // ringing and a refusal carry the same tag, and no routes
    const ringing = try response(a, &inv, .{ .status = 180, .reason = "Ringing", .to_tag = "ours", .contact = "<sip:1000042@192.0.2.10:40123>" });
    try testing.expect(std.mem.indexOf(u8, ringing, "\r\nTo: <sip:1000042@sip.example.net>;tag=ours\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, ringing, "Record-Route") == null);
    const busy = try response(a, &inv, .{ .status = 486, .reason = "Busy Here", .to_tag = "ours" });
    try testing.expect(std.mem.startsWith(u8, busy, "SIP/2.0 486 Busy Here\r\n"));
    try testing.expect(std.mem.endsWith(u8, busy, "\r\nContent-Length: 0\r\n\r\n"));
}

test "who_is_calling_is_taken_from_the_address_as_it_came" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const inv = try parse(a, invite_in);
    try testing.expectEqualStrings("+38610000101", userOf(uriOf(inv.get("From").?)));
    try testing.expectEqualStrings("sip.example.net", hostOf(uriOf(inv.get("From").?)));
    // a tel: address is all number
    try testing.expectEqualStrings("+38610000102", userOf(uriOf(inv.get("P-Asserted-Identity").?)));
    try testing.expectEqualStrings("", hostOf("tel:+38610000102"));
    try testing.expectEqualStrings("anonymous", userOf("sip:anonymous@anonymous.invalid"));
    try testing.expectEqualStrings("anonymous.invalid", hostOf("sip:anonymous@anonymous.invalid;x=y"));
    try testing.expectEqualStrings("h.example", hostOf("sips:a:pw@h.example:5061"));
    try testing.expectEqualStrings("a", userOf("sips:a:pw@h.example:5061"));
    // no user at all
    try testing.expectEqualStrings("", userOf("sip:sip.example.net"));
    try testing.expectEqualStrings("sip.example.net", hostOf("sip:sip.example.net:5060"));
    try testing.expectEqualStrings("", userOf("mailto:x@y"));
    try testing.expectEqual(@as(?u32, 120), headerSeconds(&inv, "Expires"));
    try testing.expect(headerSeconds(&inv, "Min-Expires") == null);
}

test "the_time_a_registration_was_granted_is_read_from_our_own_contact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ours = "sip:1000042@192.0.2.10:40123";
    // our Contact among others, with its own time
    const both = try parse(a, "SIP/2.0 200 OK\r\nCSeq: 2 REGISTER\r\nContact: <sip:1000042@198.51.100.9:5060>;expires=3600, <sip:1000042@192.0.2.10:40123>;expires=120\r\nExpires: 600\r\n\r\n");
    try testing.expectEqual(@as(?u32, 120), try granted(a, &both, ours));
    // no time on the Contact: the header's
    const header = try parse(a, "SIP/2.0 200 OK\r\nCSeq: 2 REGISTER\r\nContact: <sip:1000042@192.0.2.10:40123;transport=udp>\r\nExpires: 600\r\n\r\n");
    try testing.expectEqual(@as(?u32, 600), try granted(a, &header, ours));
    // our Contact is not there, or nothing says a time: not known
    const other = try parse(a, "SIP/2.0 200 OK\r\nCSeq: 2 REGISTER\r\nContact: <sip:1000042@198.51.100.9:5060>;expires=3600\r\n\r\n");
    try testing.expect((try granted(a, &other, ours)) == null);
    const none = try parse(a, "SIP/2.0 200 OK\r\nCSeq: 2 REGISTER\r\n\r\n");
    try testing.expect((try granted(a, &none, ours)) == null);
    const bad = try parse(a, "SIP/2.0 200 OK\r\nContact: <sip:1000042@192.0.2.10:40123>;expires=soon\r\n\r\n");
    try testing.expect((try granted(a, &bad, ours)) == null);
}
