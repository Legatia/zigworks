//! Digest authentication as SIP providers use it: MD5 (RFC 2617, kept by
//! RFC 7616 for old servers), with qop "auth" or without qop. In SIP the
//! uri is the Request-URI, in quotes (RFC 3261 section 22.4).
//!
//!   response = MD5( MD5(A1) ":" nonce ":" nc ":" cnonce ":" qop ":" MD5(A2) )    with qop
//!   response = MD5( MD5(A1) ":" nonce ":" MD5(A2) )                              without
//!   A1 = user ":" realm ":" password          A2 = method ":" uri
const std = @import("std");
const Allocator = std.mem.Allocator;
const Md5 = std.crypto.hash.Md5;

pub const Challenge = struct {
    realm: []const u8,
    nonce: []const u8,
    @"opaque": ?[]const u8 = null,
    /// The server offered qop "auth".
    qop: bool = false,
    /// algorithm=MD5-sess.
    sess: bool = false,
    stale: bool = false,
};

/// Reads the value of a WWW-Authenticate or Proxy-Authenticate header.
/// null when it is not a Digest challenge this file can answer: another
/// algorithm than MD5, or a qop list without "auth". The slices point
/// into `value`.
pub fn parseChallenge(value: []const u8) ?Challenge {
    const v = std.mem.trim(u8, value, " \t");
    if (v.len < 7 or !std.ascii.eqlIgnoreCase(v[0..6], "Digest") or (v[6] != ' ' and v[6] != '\t')) return null;
    var realm: ?[]const u8 = null;
    var nonce: ?[]const u8 = null;
    var c: Challenge = .{ .realm = "", .nonce = "" };
    var qop_given = false;
    var it: Params = .{ .rest = v[7..] };
    while (it.next()) |p| {
        if (is(p.name, "realm")) realm = p.value else if (is(p.name, "nonce")) nonce = p.value else if (is(p.name, "opaque")) c.@"opaque" = p.value else if (is(p.name, "stale")) c.stale = is(p.value, "true") else if (is(p.name, "algorithm")) {
            if (is(p.value, "MD5-sess")) c.sess = true else if (!is(p.value, "MD5")) return null;
        } else if (is(p.name, "qop")) {
            qop_given = true;
            var q = std.mem.tokenizeAny(u8, p.value, ", \t");
            while (q.next()) |one| {
                if (is(one, "auth")) c.qop = true;
            }
        }
    }
    if (qop_given and !c.qop) return null;
    c.realm = realm orelse return null;
    c.nonce = nonce orelse return null;
    if (c.nonce.len == 0) return null;
    return c;
}

fn is(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, y);
}

/// name=value pairs between commas; a value is a token or a quoted string,
/// given without its quotes.
const Params = struct {
    rest: []const u8,

    fn next(p: *Params) ?struct { name: []const u8, value: []const u8 } {
        var s = std.mem.trimStart(u8, p.rest, " \t,");
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse {
            p.rest = "";
            return null;
        };
        const name = std.mem.trim(u8, s[0..eq], " \t");
        s = std.mem.trimStart(u8, s[eq + 1 ..], " \t");
        if (s.len > 0 and s[0] == '"') {
            var i: usize = 1;
            while (i < s.len and s[i] != '"') : (i += 1) {
                if (s[i] == '\\' and i + 1 < s.len) i += 1;
            }
            p.rest = if (i < s.len) s[i + 1 ..] else "";
            return .{ .name = name, .value = s[1..i] };
        }
        const end = std.mem.indexOfScalar(u8, s, ',') orelse s.len;
        p.rest = s[end..];
        return .{ .name = name, .value = std.mem.trim(u8, s[0..end], " \t") };
    }
};

fn hex(parts: []const []const u8) [32]u8 {
    var h = Md5.init(.{});
    for (parts) |p| h.update(p);
    var out: [Md5.digest_length]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

pub const Ask = struct {
    user: []const u8,
    password: []const u8,
    method: []const u8,
    uri: []const u8,
    /// What this side adds to the hash; only used with qop.
    cnonce: []const u8,
    /// How many requests were made with this nonce.
    nc: u32 = 1,
};

/// The 32 hex digits of the response.
pub fn response(ch: Challenge, ask: Ask) [32]u8 {
    var nc_buf: [8]u8 = undefined;
    const nc = std.fmt.bufPrint(&nc_buf, "{x:0>8}", .{ask.nc}) catch unreachable;
    var ha1 = hex(&.{ ask.user, ":", ch.realm, ":", ask.password });
    if (ch.sess) ha1 = hex(&.{ &ha1, ":", ch.nonce, ":", ask.cnonce });
    const ha2 = hex(&.{ ask.method, ":", ask.uri });
    if (ch.qop) return hex(&.{ &ha1, ":", ch.nonce, ":", nc, ":", ask.cnonce, ":auth:", &ha2 });
    return hex(&.{ &ha1, ":", ch.nonce, ":", &ha2 });
}

/// The value of the Authorization (or Proxy-Authorization) header.
/// algorithm, qop and nc are written without quotes, the rest with.
pub fn authorization(a: Allocator, ch: Challenge, ask: Ask) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    const r = response(ch, ask);
    try o.print(a, "Digest username=\"{s}\", realm=\"{s}\", nonce=\"{s}\", uri=\"{s}\", response=\"{s}\", algorithm={s}", .{ ask.user, ch.realm, ch.nonce, ask.uri, &r, if (ch.sess) "MD5-sess" else "MD5" });
    if (ch.qop) try o.print(a, ", qop=auth, nc={x:0>8}, cnonce=\"{s}\"", .{ ask.nc, ask.cnonce });
    if (ch.@"opaque") |x| try o.print(a, ", opaque=\"{s}\"", .{x});
    return o.toOwnedSlice(a);
}

const testing = std.testing;

test "the_example_of_rfc_2617_section_3_5" {
    const ch = parseChallenge("Digest realm=\"testrealm@host.com\", qop=\"auth,auth-int\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\"").?;
    try testing.expectEqualStrings("testrealm@host.com", ch.realm);
    try testing.expectEqualStrings("dcd98b7102dd2f0e8b11d0f600bfb0c093", ch.nonce);
    try testing.expectEqualStrings("5ccc069c403ebaf9f0171e9517f40e41", ch.@"opaque".?);
    try testing.expect(ch.qop and !ch.sess and !ch.stale);
    const ask: Ask = .{ .user = "Mufasa", .password = "Circle Of Life", .method = "GET", .uri = "/dir/index.html", .cnonce = "0a4f113b" };
    try testing.expectEqualStrings("6629fae49393a05397450978507c4ef1", &response(ch, ask));
    const h = try authorization(testing.allocator, ch, ask);
    defer testing.allocator.free(h);
    try testing.expectEqualStrings("Digest username=\"Mufasa\", realm=\"testrealm@host.com\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", uri=\"/dir/index.html\", response=\"6629fae49393a05397450978507c4ef1\", algorithm=MD5, qop=auth, nc=00000001, cnonce=\"0a4f113b\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\"", h);
}

test "the_md5_example_of_rfc_7616_section_3_9_1" {
    const ch = parseChallenge("Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm=MD5, nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", opaque=\"FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS\"").?;
    try testing.expectEqualStrings("8ca523f5e9506fed4657c9700eebdbec", &response(ch, .{ .user = "Mufasa", .password = "Circle of Life", .method = "GET", .uri = "/dir/index.html", .cnonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ" }));
}

test "a_challenge_without_qop_is_answered_the_old_way" {
    const ch = parseChallenge("Digest realm=\"sip.example.net\",nonce=\"abc\", stale=TRUE").?;
    try testing.expect(!ch.qop and ch.stale and ch.@"opaque" == null);
    const ask: Ask = .{ .user = "1000042", .password = "secret", .method = "INVITE", .uri = "sip:+38610000101@sip.example.net", .cnonce = "unused" };
    // MD5(MD5("1000042:sip.example.net:secret"):abc:MD5("INVITE:sip:+38610000101@sip.example.net"))
    const ha1 = hex(&.{"1000042:sip.example.net:secret"});
    const ha2 = hex(&.{"INVITE:sip:+38610000101@sip.example.net"});
    try testing.expectEqualStrings(&hex(&.{ &ha1, ":abc:", &ha2 }), &response(ch, ask));
    const h = try authorization(testing.allocator, ch, ask);
    defer testing.allocator.free(h);
    try testing.expect(std.mem.indexOf(u8, h, "qop") == null and std.mem.indexOf(u8, h, "cnonce") == null);
    try testing.expect(std.mem.indexOf(u8, h, "uri=\"sip:+38610000101@sip.example.net\"") != null);
}

test "md5_sess_hashes_the_nonces_into_the_first_half" {
    const ch = parseChallenge("Digest realm=\"r\", nonce=\"n\", qop=\"auth\", algorithm=MD5-sess").?;
    try testing.expect(ch.sess);
    const ask: Ask = .{ .user = "u", .password = "p", .method = "BYE", .uri = "sip:x@r", .cnonce = "c", .nc = 2 };
    const inner = hex(&.{"u:r:p"});
    const ha1 = hex(&.{ &inner, ":n:c" });
    const ha2 = hex(&.{"BYE:sip:x@r"});
    try testing.expectEqualStrings(&hex(&.{ &ha1, ":n:00000002:c:auth:", &ha2 }), &response(ch, ask));
}

test "challenges_this_file_cannot_answer_are_not_read" {
    try testing.expect(parseChallenge("Basic realm=\"x\"") == null);
    try testing.expect(parseChallenge("Digest realm=\"x\", nonce=\"n\", algorithm=SHA-256") == null);
    try testing.expect(parseChallenge("Digest realm=\"x\", nonce=\"n\", qop=\"auth-int\"") == null);
    try testing.expect(parseChallenge("Digest realm=\"x\"") == null);
    try testing.expect(parseChallenge("Digest nonce=\"n\"") == null);
    try testing.expect(parseChallenge("Digestive realm=\"x\", nonce=\"n\"") == null);
    try testing.expect(parseChallenge("") == null);
    // a quoted comma and an escaped quote stay inside their value
    const ch = parseChallenge("digest  realm=\"a, \\\"b\\\"\" ,nonce=\"n\"").?;
    try testing.expectEqualStrings("a, \\\"b\\\"", ch.realm);
}
