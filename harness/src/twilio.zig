//! Twilio's REST API, the one call of it harness makes: placing a phone
//! call (`POST /2010-04-01/Accounts/SID/Calls.json`, as read on 2026-12-14
//! at twilio.com/docs/voice/api/call-resource). The call's TwiML goes in
//! the request, so Twilio fetches nothing from this machine: when the call
//! is answered it opens the WebSocket the TwiML names (`phone.zig`).
//!
//! This has met no real Twilio account yet, only `fake.zig`'s stand-in.
const std = @import("std");
const http = @import("http.zig");
const jv = @import("jv.zig");

/// Twilio's limit for TwiML sent in the request.
pub const max_twiml = 4000;

fn xml(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        // a line break in an attribute would be read as a space anyway
        '\n', '\r', '\t' => try out.append(a, ' '),
        else => if (c >= 0x20) try out.append(a, c),
    };
}

pub const Relay = struct {
    /// Where Twilio opens the WebSocket: `wss://host/phone`.
    url: []const u8,
    /// The key this one call is known by (phone.zig's `<Parameter name="key">`).
    key: []const u8,
    /// Spoken first, by Twilio, and not to be talked over. Empty: none.
    greeting: []const u8 = "",
    /// A BCP 47 tag, like en-US or pl-PL.
    language: []const u8 = "en-US",
};

/// The TwiML of a call that is handed to ConversationRelay as soon as it
/// is answered.
pub fn twiml(out: *std.ArrayList(u8), a: std.mem.Allocator, r: Relay) !void {
    try out.appendSlice(a, "<Response><Connect><ConversationRelay url=\"");
    try xml(out, a, r.url);
    try out.appendSlice(a, "\" language=\"");
    try xml(out, a, r.language);
    try out.append(a, '"');
    if (r.greeting.len > 0) {
        try out.appendSlice(a, " welcomeGreeting=\"");
        try xml(out, a, r.greeting);
        try out.appendSlice(a, "\" welcomeGreetingInterruptible=\"none\"");
    }
    try out.appendSlice(a, " dtmfDetection=\"true\"><Parameter name=\"key\" value=\"");
    try xml(out, a, r.key);
    try out.appendSlice(a, "\"/></ConversationRelay></Connect></Response>");
}

/// `name=value` pairs as `application/x-www-form-urlencoded`.
pub fn form(out: *std.ArrayList(u8), a: std.mem.Allocator, pairs: []const [2][]const u8) !void {
    for (pairs, 0..) |p, i| {
        if (i > 0) try out.append(a, '&');
        for (p, 0..) |part, k| {
            if (k == 1) try out.append(a, '=');
            for (part) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                    try out.append(a, c);
                } else try out.print(a, "%{X:0>2}", .{c});
            }
        }
    }
}

/// A phone number as Twilio takes it: + and 8 to 15 digits.
pub fn number(text: []const u8) bool {
    if (text.len < 9 or text.len > 16 or text[0] != '+' or text[1] == '0') return false;
    for (text[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// An account's id as Twilio writes it: AC and 32 hex digits.
pub fn accountSid(text: []const u8) bool {
    if (text.len != 34 or !std.mem.startsWith(u8, text, "AC")) return false;
    for (text[2..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub const Ring = struct {
    account: []const u8,
    /// The account's auth token.
    token: []const u8,
    to: []const u8,
    from: []const u8,
    twiml: []const u8,
    /// How long it rings before Twilio gives up.
    ring_s: u32 = 30,
    /// The longest the call may last.
    limit_s: u32 = 600,
    limits: http.Limits = .{ .idle_ms = 15_000, .total_ms = 30_000 },
};

pub const Placed = union(enum) {
    /// Twilio took the call: its id ("CA…") and state ("queued").
    ok: struct { sid: []const u8, status: []const u8 },
    /// Twilio refused it: the HTTP status, its own code and its sentence.
    refused: struct { status: u16, code: i64, message: []const u8 },
};

/// Asks Twilio to place the call. An error is the connection's; a refusal
/// by Twilio is `.refused`. Never sent twice: a call asked for twice rings twice.
pub fn place(client: *http.Client, a: std.mem.Allocator, r: Ring) !Placed {
    if (!accountSid(r.account) or !number(r.to) or !number(r.from)) return error.BadRing;
    if (r.twiml.len > max_twiml) return error.BadRing;
    var body: std.ArrayList(u8) = .empty;
    var ring_buf: [12]u8 = undefined;
    var limit_buf: [12]u8 = undefined;
    try form(&body, a, &.{
        .{ "To", r.to },
        .{ "From", r.from },
        .{ "Twiml", r.twiml },
        .{ "Timeout", std.fmt.bufPrint(&ring_buf, "{d}", .{r.ring_s}) catch unreachable },
        .{ "TimeLimit", std.fmt.bufPrint(&limit_buf, "{d}", .{r.limit_s}) catch unreachable },
    });
    const pair = try std.fmt.allocPrint(a, "{s}:{s}", .{ r.account, r.token });
    const enc = std.base64.standard.Encoder;
    const basic = try a.alloc(u8, "Basic ".len + enc.calcSize(pair.len));
    @memcpy(basic[0.."Basic ".len], "Basic ");
    _ = enc.encode(basic["Basic ".len..], pair);
    const path = try std.fmt.allocPrint(a, "/2010-04-01/Accounts/{s}/Calls.json", .{r.account});
    const got = try http.fetch(client, a, .{
        .path = path,
        .body = body.items,
        .content_type = "application/x-www-form-urlencoded",
        .accept = "application/json",
        .headers = &.{.{ .name = "Authorization", .value = basic }},
        .resend = false,
        .limits = r.limits,
    });
    const v = jv.parse(a, got.body);
    if (got.status >= 200 and got.status < 300) {
        const sid = jv.str(jv.get(v, "sid")) orelse return error.BadResponse;
        return .{ .ok = .{ .sid = sid, .status = jv.str(jv.get(v, "status")) orelse "" } };
    }
    return .{ .refused = .{
        .status = got.status,
        .code = jv.int(jv.get(v, "code")) orelse 0,
        .message = jv.str(jv.get(v, "message")) orelse "",
    } };
}

const t = std.testing;
/// 32 hex digits, for a made-up account id.
const hex32 = "0123456789abcdef" ++ "0123456789abcdef";

test "twiml_hands_the_call_to_the_relay_with_its_key_and_escapes_what_it_is_given" {
    const a = t.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try twiml(&out, a, .{ .url = "wss://calls.example.com/phone", .key = "k&1", .greeting = "This is Anna's \"assistant\" <AI>.\nGood evening.", .language = "en-GB" });
    try t.expectEqualStrings(
        "<Response><Connect><ConversationRelay url=\"wss://calls.example.com/phone\" language=\"en-GB\" welcomeGreeting=\"This is Anna&apos;s &quot;assistant&quot; &lt;AI&gt;. Good evening.\" welcomeGreetingInterruptible=\"none\" dtmfDetection=\"true\"><Parameter name=\"key\" value=\"k&amp;1\"/></ConversationRelay></Connect></Response>",
        out.items,
    );
    out.clearRetainingCapacity();
    try twiml(&out, a, .{ .url = "wss://x.example.com/phone", .key = "k" });
    try t.expect(std.mem.indexOf(u8, out.items, "welcomeGreeting") == null);
}

test "form_encodes_everything_but_letters_digits_and_four_marks" {
    const a = t.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try form(&out, a, &.{ .{ "To", "+15550100" }, .{ "Twiml", "<a b=\"c d\"/>&~" }, .{ "x", "" } });
    try t.expectEqualStrings("To=%2B15550100&Twiml=%3Ca%20b%3D%22c%20d%22%2F%3E%26~&x=", out.items);
}

test "a_number_and_an_account_id_are_checked_before_anything_is_sent" {
    try t.expect(number("+15550100"));
    try t.expect(number("+48123456789"));
    for ([_][]const u8{ "15550100", "+1555", "+0555010000", "+1555 010 000", "+15550100x", "+1234567890123456" }) |bad| try t.expect(!number(bad));
    try t.expect(accountSid("AC" ++ hex32));
    for ([_][]const u8{ "AC123", "SK" ++ hex32, "AC" ++ hex32[0..31] ++ "g" }) |bad| try t.expect(!accountSid(bad));
}

test "place_asks_twilio_once_with_basic_auth_and_reads_its_answer_or_its_refusal" {
    const model = @import("model.zig");
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    var client = http.Client.init(t.allocator, t.io, try http.Target.parse(try e.url()));
    defer client.deinit();
    const account = "AC" ++ hex32;
    const ring: Ring = .{ .account = account, .token = "tok", .to = "+15550100", .from = "+15550199", .twiml = "<Response/>" };
    const got = try place(&client, a, ring);
    try t.expectEqualStrings("CAfake1", got.ok.sid);
    try t.expectEqualStrings("queued", got.ok.status);
    const rec = try e.tmp.dir.readFileAlloc(t.io, "twilio/calls.jsonl", a, .unlimited);
    try t.expect(std.mem.indexOf(u8, rec, "\"target\":\"/2010-04-01/Accounts/" ++ account ++ "/Calls.json\"") != null);
    var b64: [64]u8 = undefined;
    const basic = std.base64.standard.Encoder.encode(&b64, account ++ ":tok");
    try t.expect(std.mem.indexOf(u8, rec, try std.fmt.allocPrint(a, "\"auth\":\"Basic {s}\"", .{basic})) != null);
    try t.expect(std.mem.indexOf(u8, rec, "\"body\":\"To=%2B15550100&From=%2B15550199&Twiml=%3CResponse%2F%3E&Timeout=30&TimeLimit=600\"") != null);
    // Twilio's own refusal comes back as it said it, and nothing is recorded
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "twilio/fail.json", .data = "{\"status\":400,\"code\":21219,\"message\":\"The number is unverified.\"}" });
    const no = try place(&client, a, ring);
    try t.expectEqual(400, no.refused.status);
    try t.expectEqual(21219, no.refused.code);
    try t.expectEqualStrings("The number is unverified.", no.refused.message);
    // a number or an account that cannot be one: nothing is sent
    var bad = ring;
    bad.to = "15550100";
    try t.expectError(error.BadRing, place(&client, a, bad));
    bad = ring;
    bad.account = "AC123";
    try t.expectError(error.BadRing, place(&client, a, bad));
    const after = try e.tmp.dir.readFileAlloc(t.io, "twilio/calls.jsonl", a, .unlimited);
    try t.expectEqualStrings(rec, after);
}
