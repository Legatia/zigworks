//! The messages of Twilio's ConversationRelay, as read on 2026-12-14 at
//! twilio.com/docs/voice/conversationrelay/websocket-messages: what Twilio
//! sends over the WebSocket during a call, and what the answering side may
//! send back. Bytes in, bytes out; no socket and no call here.
//!
//! This has met no real call yet. It was written from that page and runs
//! only against its examples.
const std = @import("std");
const jv = @import("jv.zig");
const util = @import("util.zig");

/// The first message of a call.
pub const Setup = struct {
    session: []const u8,
    call: []const u8,
    account: []const u8,
    from: []const u8,
    to: []const u8,
    /// "inbound" or "outbound-api" and the like, as Twilio names it.
    direction: []const u8,
    /// The `<Parameter>` children of the TwiML, by name.
    parameters: ?jv.Value,

    pub fn parameter(s: Setup, name: []const u8) ?[]const u8 {
        return jv.str(jv.get(s.parameters, name));
    }
};

pub const Prompt = struct {
    /// What the caller said, as the speech service heard it.
    said: []const u8,
    lang: []const u8,
    /// False for a part of an utterance that is still going on.
    last: bool,
};

pub const Interrupt = struct {
    /// What had been spoken of the answer when the caller cut in.
    spoken: []const u8,
    ms: i64,
};

pub const In = union(enum) {
    setup: Setup,
    prompt: Prompt,
    /// One key the caller pressed.
    dtmf: u8,
    interrupt: Interrupt,
    /// Twilio's description of something it refused.
    failed: []const u8,
    /// A kind this code does not act on ("info" and whatever comes later).
    other,
};

/// One message from Twilio. Null when it isn't JSON, has no `type`, or a
/// known kind lacks what it must carry.
pub fn read(arena: std.mem.Allocator, bytes: []const u8) ?In {
    const v = jv.parse(arena, bytes) orelse return null;
    const kind = jv.str(jv.get(v, "type")) orelse return null;
    if (std.mem.eql(u8, kind, "setup")) {
        return .{ .setup = .{
            .session = jv.str(jv.get(v, "sessionId")) orelse return null,
            .call = jv.str(jv.get(v, "callSid")) orelse return null,
            .account = jv.str(jv.get(v, "accountSid")) orelse "",
            .from = jv.str(jv.get(v, "from")) orelse "",
            .to = jv.str(jv.get(v, "to")) orelse "",
            .direction = jv.str(jv.get(v, "direction")) orelse "",
            .parameters = jv.get(v, "customParameters"),
        } };
    }
    if (std.mem.eql(u8, kind, "prompt")) {
        return .{ .prompt = .{
            .said = jv.str(jv.get(v, "voicePrompt")) orelse return null,
            .lang = jv.str(jv.get(v, "lang")) orelse "",
            .last = jv.boolean(jv.get(v, "last")) orelse true,
        } };
    }
    if (std.mem.eql(u8, kind, "dtmf")) {
        const d = jv.str(jv.get(v, "digit")) orelse return null;
        if (d.len != 1) return null;
        return .{ .dtmf = d[0] };
    }
    if (std.mem.eql(u8, kind, "interrupt")) {
        return .{ .interrupt = .{
            .spoken = jv.str(jv.get(v, "utteranceUntilInterrupt")) orelse "",
            .ms = jv.int(jv.get(v, "durationUntilInterruptMs")) orelse 0,
        } };
    }
    if (std.mem.eql(u8, kind, "error")) {
        return .{ .failed = jv.str(jv.get(v, "description")) orelse "" };
    }
    return .other;
}

/// A piece of what is to be spoken. `last` ends the answer. Spaces in
/// `token` are kept: Twilio joins the pieces as they are.
pub fn text(out: *std.ArrayList(u8), a: std.mem.Allocator, token: []const u8, last: bool) !void {
    try out.appendSlice(a, "{\"type\":\"text\",\"token\":");
    try util.jsonString(out, a, token);
    try out.appendSlice(a, if (last) ",\"last\":true}" else ",\"last\":false}");
}

/// Ends the session and hands the call back to the TwiML. `handoff` comes
/// back as `HandoffData` in the request to the `<Connect>`'s action.
pub fn end(out: *std.ArrayList(u8), a: std.mem.Allocator, handoff: ?[]const u8) !void {
    try out.appendSlice(a, "{\"type\":\"end\"");
    if (handoff) |h| {
        try out.appendSlice(a, ",\"handoffData\":");
        try util.jsonString(out, a, h);
    }
    try out.append(a, '}');
}

/// The next piece of `answer` to send from `at`: up to and with the end of
/// a sentence and the spaces after it, so the pieces joined are the answer
/// byte for byte. Null at the end. A whole answer arrives here at once (the
/// model does not stream); sending it a sentence at a time lets the speech
/// start on the first one, and an interruption drops only the rest.
pub fn piece(answer: []const u8, at: usize) ?[]const u8 {
    if (at >= answer.len) return null;
    var i = at;
    while (i < answer.len) : (i += 1) {
        const c = answer[i];
        if (c != '.' and c != '!' and c != '?' and c != '\n') continue;
        var j = i + 1;
        // "3.5" and "e.g.x" are not ends: an end is followed by a space or the end.
        if (c != '\n' and j < answer.len and answer[j] != ' ' and answer[j] != '\n') continue;
        while (j < answer.len and (answer[j] == ' ' or answer[j] == '\n')) j += 1;
        return answer[at..j];
    }
    return answer[at..];
}

test "read_takes_the_pages_setup_with_its_parameters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = read(arena_state.allocator(),
        \\{"type":"setup","sessionId":"VX1","accountSid":"AC1","parentCallSid":"","callSid":"CA1","from":"+18005550100","to":"+18005550101","forwardedFrom":"+18005550102","callType":"PSTN","callerName":"","direction":"inbound","callStatus":"RINGING","customParameters":{"callReference":"bar"}}
    ).?;
    try std.testing.expectEqualStrings("VX1", got.setup.session);
    try std.testing.expectEqualStrings("CA1", got.setup.call);
    try std.testing.expectEqualStrings("+18005550100", got.setup.from);
    try std.testing.expectEqualStrings("inbound", got.setup.direction);
    try std.testing.expectEqualStrings("bar", got.setup.parameter("callReference").?);
    try std.testing.expect(got.setup.parameter("none") == null);
}

test "read_takes_a_prompt_a_key_an_interrupt_and_an_error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = read(a, "{\"type\":\"prompt\",\"voicePrompt\":\"Hi! Can you tell me about life?\",\"lang\":\"en-US\",\"last\":true}").?;
    try std.testing.expectEqualStrings("Hi! Can you tell me about life?", p.prompt.said);
    try std.testing.expect(p.prompt.last);
    const part = read(a, "{\"type\":\"prompt\",\"voicePrompt\":\"Hi\",\"lang\":\"en-US\",\"last\":false}").?;
    try std.testing.expect(!part.prompt.last);
    try std.testing.expectEqual(@as(u8, '1'), read(a, "{\"type\":\"dtmf\",\"digit\":\"1\"}").?.dtmf);
    const i = read(a, "{\"type\":\"interrupt\",\"utteranceUntilInterrupt\":\"Life is a complex set of\",\"durationUntilInterruptMs\":460}").?;
    try std.testing.expectEqualStrings("Life is a complex set of", i.interrupt.spoken);
    try std.testing.expectEqual(@as(i64, 460), i.interrupt.ms);
    try std.testing.expectEqualStrings("Invalid message", read(a, "{\"type\":\"error\",\"description\":\"Invalid message\"}").?.failed);
}

test "read_answers_other_for_a_new_kind_and_null_for_what_it_cannot_use" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect(read(a, "{\"type\":\"info\",\"name\":\"configUpdated\",\"value\":{}}").? == .other);
    try std.testing.expect(read(a, "not json") == null);
    try std.testing.expect(read(a, "{\"voicePrompt\":\"x\"}") == null);
    try std.testing.expect(read(a, "{\"type\":\"prompt\"}") == null);
    try std.testing.expect(read(a, "{\"type\":\"dtmf\",\"digit\":\"12\"}") == null);
    try std.testing.expect(read(a, "{\"type\":\"setup\",\"callSid\":\"CA1\"}") == null);
}

test "text_and_end_are_the_pages_shapes_with_the_text_escaped" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try text(&out, a, "She said \"yes\". ", false);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"token\":\"She said \\\"yes\\\". \",\"last\":false}", out.items);
    out.clearRetainingCapacity();
    try text(&out, a, "", true);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"token\":\"\",\"last\":true}", out.items);
    out.clearRetainingCapacity();
    try end(&out, a, null);
    try std.testing.expectEqualStrings("{\"type\":\"end\"}", out.items);
    out.clearRetainingCapacity();
    try end(&out, a, "{\"why\":\"done\"}");
    try std.testing.expectEqualStrings("{\"type\":\"end\",\"handoffData\":\"{\\\"why\\\":\\\"done\\\"}\"}", out.items);
}

test "pieces_are_sentences_and_joined_they_are_the_answer" {
    const answer = "The car is unlocked. It is 3.5 km away!  Shall I lock it?\nSay yes or no";
    const want = [_][]const u8{ "The car is unlocked. ", "It is 3.5 km away!  ", "Shall I lock it?\n", "Say yes or no" };
    var at: usize = 0;
    var n: usize = 0;
    while (piece(answer, at)) |p| : (n += 1) {
        try std.testing.expectEqualStrings(want[n], p);
        at += p.len;
    }
    try std.testing.expectEqual(want.len, n);
    try std.testing.expectEqual(answer.len, at);
    try std.testing.expect(piece("", 0) == null);
}
