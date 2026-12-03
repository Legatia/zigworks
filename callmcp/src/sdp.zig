//! The session description callmcp offers and the answer it reads (RFC
//! 8866 for the lines, RFC 3264 for offer and answer): one audio stream,
//! G.711 µ-law, and telephone-event, which is offered and not used.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The payload type offered for telephone-event (RFC 4733: a dynamic one).
pub const dtmf_type = 101;

/// Where `ip`:`port` is this side's address for audio. `session` is the
/// o= line's id and version.
pub fn offer(a: Allocator, ip: [4]u8, port: u16, session: u64) ![]u8 {
    return std.fmt.allocPrint(a, "v=0\r\n" ++
        "o=- {d} {d} IN IP4 {d}.{d}.{d}.{d}\r\n" ++
        "s=-\r\n" ++
        "c=IN IP4 {d}.{d}.{d}.{d}\r\n" ++
        "t=0 0\r\n" ++
        "m=audio {d} RTP/AVP 0 {d}\r\n" ++
        "a=rtpmap:0 PCMU/8000\r\n" ++
        "a=rtpmap:{d} telephone-event/8000\r\n" ++
        "a=fmtp:{d} 0-15\r\n" ++
        "a=ptime:20\r\n" ++
        "a=sendrecv\r\n", .{ session, session, ip[0], ip[1], ip[2], ip[3], ip[0], ip[1], ip[2], ip[3], port, dtmf_type, dtmf_type, dtmf_type });
}

/// The answer to a caller's offer `theirs` (RFC 3264 section 6): one audio
/// stream, PCMU only, and the offer's own t= line.
pub fn answerTo(a: Allocator, theirs: []const u8, ip: [4]u8, port: u16, session: u64) ![]u8 {
    var time: []const u8 = "0 0";
    var lines = std.mem.splitScalar(u8, theirs, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "t=")) continue;
        // two numbers and nothing else, or the usual line
        var it = std.mem.tokenizeScalar(u8, line[2..], ' ');
        const from = it.next() orelse break;
        const to = it.next() orelse break;
        if (it.next() != null) break;
        _ = std.fmt.parseInt(u64, from, 10) catch break;
        _ = std.fmt.parseInt(u64, to, 10) catch break;
        time = line[2..];
        break;
    }
    return std.fmt.allocPrint(a, "v=0\r\n" ++
        "o=- {d} {d} IN IP4 {d}.{d}.{d}.{d}\r\n" ++
        "s=-\r\n" ++
        "c=IN IP4 {d}.{d}.{d}.{d}\r\n" ++
        "t={s}\r\n" ++
        "m=audio {d} RTP/AVP 0\r\n" ++
        "a=rtpmap:0 PCMU/8000\r\n" ++
        "a=ptime:20\r\n" ++
        "a=sendrecv\r\n", .{ session, session, ip[0], ip[1], ip[2], ip[3], ip[0], ip[1], ip[2], ip[3], time, port });
}

pub const Answer = struct { ip: [4]u8, port: u16 };

pub const Error = error{
    /// No audio stream, or it was refused (port 0).
    NoAudio,
    /// The audio stream does not keep PCMU.
    NoPcmu,
    /// No IPv4 address for the audio.
    NoAddress,
};

/// Where the other side wants its audio, when it took PCMU.
pub fn parse(text: []const u8) Error!Answer {
    var session_ip: ?[4]u8 = null;
    var media_ip: ?[4]u8 = null;
    var port: ?u16 = null;
    var pcmu = false;
    var streams: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len < 2 or line[1] != '=') continue;
        const v = line[2..];
        switch (line[0]) {
            'm' => {
                streams += 1;
                // only the first stream is ours: one was offered
                if (streams > 1) continue;
                var it = std.mem.tokenizeScalar(u8, v, ' ');
                const media = it.next() orelse return error.NoAudio;
                if (!std.mem.eql(u8, media, "audio")) return error.NoAudio;
                var p = it.next() orelse return error.NoAudio;
                if (std.mem.indexOfScalar(u8, p, '/')) |slash| p = p[0..slash];
                port = std.fmt.parseInt(u16, p, 10) catch return error.NoAudio;
                _ = it.next(); // RTP/AVP
                while (it.next()) |fmt| {
                    if (std.mem.eql(u8, fmt, "0")) pcmu = true;
                }
            },
            'c' => {
                const ip = address(v);
                if (streams == 0) session_ip = ip else if (streams == 1) media_ip = ip;
            },
            else => {},
        }
    }
    const pt = port orelse return error.NoAudio;
    if (pt == 0) return error.NoAudio;
    if (!pcmu) return error.NoPcmu;
    // the stream's own c= line wins over the session's
    const ip = media_ip orelse session_ip orelse return error.NoAddress;
    if (std.mem.eql(u8, &ip, &.{ 0, 0, 0, 0 })) return error.NoAddress;
    return .{ .ip = ip, .port = pt };
}

/// "IN IP4 192.0.2.7" as its four bytes.
fn address(v: []const u8) ?[4]u8 {
    var it = std.mem.tokenizeScalar(u8, v, ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "IN")) return null;
    if (!std.mem.eql(u8, it.next() orelse "", "IP4")) return null;
    var text = it.next() orelse return null;
    if (std.mem.indexOfScalar(u8, text, '/')) |slash| text = text[0..slash];
    return ip4(text);
}

pub fn ip4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| : (n += 1) {
        if (n == 4 or part.len == 0 or part.len > 3) return null;
        out[n] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (n == 4) out else null;
}

const testing = std.testing;

test "the_offer_is_one_audio_stream_with_pcmu_and_telephone_event" {
    const text = try offer(testing.allocator, .{ 192, 0, 2, 10 }, 40000, 77);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("v=0\r\n" ++
        "o=- 77 77 IN IP4 192.0.2.10\r\n" ++
        "s=-\r\n" ++
        "c=IN IP4 192.0.2.10\r\n" ++
        "t=0 0\r\n" ++
        "m=audio 40000 RTP/AVP 0 101\r\n" ++
        "a=rtpmap:0 PCMU/8000\r\n" ++
        "a=rtpmap:101 telephone-event/8000\r\n" ++
        "a=fmtp:101 0-15\r\n" ++
        "a=ptime:20\r\n" ++
        "a=sendrecv\r\n", text);
    // and it reads back as an answer would
    const back = try parse(text);
    try testing.expectEqual(@as(u16, 40000), back.port);
    try testing.expectEqualSlices(u8, &.{ 192, 0, 2, 10 }, &back.ip);
}

test "an_answer_says_where_the_audio_goes" {
    const a = try parse("v=0\r\no=x 1 1 IN IP4 198.51.100.1\r\ns=call\r\nc=IN IP4 198.51.100.7\r\nt=0 0\r\nm=audio 18000 RTP/AVP 0 101\r\na=rtpmap:0 PCMU/8000\r\n");
    try testing.expectEqualSlices(u8, &.{ 198, 51, 100, 7 }, &a.ip);
    try testing.expectEqual(@as(u16, 18000), a.port);
    // the stream's own address wins; bare newlines are read too
    const b = try parse("v=0\nc=IN IP4 198.51.100.7\nm=audio 18002/2 RTP/AVP 8 0\nc=IN IP4 198.51.100.9\na=sendrecv\n");
    try testing.expectEqualSlices(u8, &.{ 198, 51, 100, 9 }, &b.ip);
    try testing.expectEqual(@as(u16, 18002), b.port);
    // a second stream's lines are not ours
    const c = try parse("c=IN IP4 198.51.100.7\r\nm=audio 18000 RTP/AVP 0\r\nm=video 0 RTP/AVP 96\r\nc=IN IP4 203.0.113.1\r\n");
    try testing.expectEqualSlices(u8, &.{ 198, 51, 100, 7 }, &c.ip);
}

test "an_answer_that_cannot_be_used_says_why" {
    try testing.expectError(error.NoAudio, parse("v=0\r\nc=IN IP4 198.51.100.7\r\n"));
    try testing.expectError(error.NoAudio, parse("c=IN IP4 198.51.100.7\r\nm=audio 0 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoAudio, parse("c=IN IP4 198.51.100.7\r\nm=video 4000 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoPcmu, parse("c=IN IP4 198.51.100.7\r\nm=audio 4000 RTP/AVP 8 101\r\n"));
    try testing.expectError(error.NoAddress, parse("m=audio 4000 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoAddress, parse("c=IN IP6 2001:db8::1\r\nm=audio 4000 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoAddress, parse("c=IN IP4 media.example.net\r\nm=audio 4000 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoAddress, parse("c=IN IP4 0.0.0.0\r\nm=audio 4000 RTP/AVP 0\r\n"));
    try testing.expectError(error.NoAudio, parse(""));
}

test "the_answer_to_a_callers_offer_keeps_pcmu_only_and_the_offers_time" {
    const a = testing.allocator;
    const theirs = "v=0\r\no=x 1 1 IN IP4 198.51.100.7\r\ns=call\r\nc=IN IP4 198.51.100.7\r\nt=3034423619 3042462419\r\nm=audio 18000 RTP/AVP 8 0 101\r\na=rtpmap:101 telephone-event/8000\r\n";
    const text = try answerTo(a, theirs, .{ 192, 0, 2, 10 }, 40002, 78);
    defer a.free(text);
    try testing.expectEqualStrings("v=0\r\n" ++
        "o=- 78 78 IN IP4 192.0.2.10\r\n" ++
        "s=-\r\n" ++
        "c=IN IP4 192.0.2.10\r\n" ++
        "t=3034423619 3042462419\r\n" ++
        "m=audio 40002 RTP/AVP 0\r\n" ++
        "a=rtpmap:0 PCMU/8000\r\n" ++
        "a=ptime:20\r\n" ++
        "a=sendrecv\r\n", text);
    // an offer with no time line, or one that would break a line, gets the usual one
    const plain = try answerTo(a, "v=0\nc=IN IP4 198.51.100.7\nm=audio 18000 RTP/AVP 0\n", .{ 192, 0, 2, 10 }, 40002, 78);
    defer a.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "\r\nt=0 0\r\n") != null);
    const odd = try answerTo(a, "v=0\nt=0 0 extra words here\nm=audio 18000 RTP/AVP 0\n", .{ 192, 0, 2, 10 }, 40002, 78);
    defer a.free(odd);
    try testing.expect(std.mem.indexOf(u8, odd, "\r\nt=0 0\r\n") != null);
    // what a caller offers is read by the same rules as an answer
    try testing.expectError(error.NoPcmu, parse("c=IN IP4 198.51.100.7\r\nm=audio 4000 RTP/AVP 8 18\r\n"));
    try testing.expectError(error.NoAudio, parse(""));
}
