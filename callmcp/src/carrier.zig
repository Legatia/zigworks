//! What callmcp needs from whatever carries a call, at the level of text
//! turns: start a call with an opening sentence, say something, hear what
//! the other person said, end it. Speech is a later piece and sits behind
//! this seam, with the carrier.
//!
//! One backend is built: `Http`, which speaks to scripts/carrier.py, a
//! stand-in that places no call. A real one fills in the same five
//! functions.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");
const http = @import("http.zig");

/// What a turn of listening brought.
pub const Heard = union(enum) {
    /// What the other person said.
    said: []const u8,
    /// Nothing was said in the time given.
    nothing,
    /// The other side has hung up.
    hung_up,
};

pub const Carrier = struct {
    ctx: *anyopaque,
    startFn: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror![]const u8,
    sayFn: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror!void,
    hearFn: *const fn (*anyopaque, Allocator, []const u8, u32) anyerror!Heard,
    endFn: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    aboutFn: *const fn (*anyopaque, Allocator) anyerror![]const u8,

    /// Places a call to `number` (+E.164) and has `opening` said as the
    /// first thing in it. Gives back the carrier's name for the call.
    /// error.ConnectFailed and error.CarrierRefused mean no call was
    /// placed; after any other error it is not known.
    pub fn start(c: Carrier, a: Allocator, number: []const u8, opening: []const u8) ![]const u8 {
        return c.startFn(c.ctx, a, number, opening);
    }

    /// Has `text` said in the call. error.HungUp when the other side is gone.
    pub fn say(c: Carrier, a: Allocator, id: []const u8, text: []const u8) !void {
        return c.sayFn(c.ctx, a, id, text);
    }

    /// Waits at most `wait_ms` for the other person to say something.
    pub fn hear(c: Carrier, a: Allocator, id: []const u8, wait_ms: u32) !Heard {
        return c.hearFn(c.ctx, a, id, wait_ms);
    }

    /// Ends the call. Ending one that is already over is not an error.
    pub fn end(c: Carrier, a: Allocator, id: []const u8) !void {
        return c.endFn(c.ctx, a, id);
    }

    /// What the carrier says it is, for `callmcp check`.
    pub fn about(c: Carrier, a: Allocator) ![]const u8 {
        return c.aboutFn(c.ctx, a);
    }
};

/// A carrier's name for a call goes into a path: letters, digits, - and _.
pub fn okId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

// ---- over HTTP, to the stand-in ----
//
// The interface is the stand-in's own (scripts/carrier.py); no telephony
// provider speaks it:
//
//   GET  /                 200 {"carrier": "what it is"}
//   POST /calls            {"to": "+386…", "say": "the opening"}   201 {"id": "k1"}
//   POST /calls/ID/say     {"say": "…"}                            200, or 410 when they hung up
//   POST /calls/ID/hear    {"wait_ms": 20000}                      200 {"heard": "…"} or {"heard": null}, or 410
//   POST /calls/ID/end                                             200, or 410

pub fn startBody(a: Allocator, number: []const u8, opening: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"to\":{f},\"say\":{f}}}", .{ std.json.fmt(number, .{}), std.json.fmt(opening, .{}) });
}

/// The answer to POST /calls: the carrier's name for the call, or null.
pub fn parseStarted(a: Allocator, body: []const u8) ?[]const u8 {
    const id = jv.str(jv.get(jv.parse(a, body), "id")) orelse return null;
    return if (okId(id)) id else null;
}

/// The answer to a hear: null when it isn't one.
pub fn parseHeard(a: Allocator, body: []const u8) ?Heard {
    const v = jv.parse(a, body) orelse return null;
    if (v != .object) return null;
    if (jv.boolean(jv.get(v, "ended")) orelse false) return .hung_up;
    const h = v.object.get("heard") orelse return null;
    return switch (h) {
        .null => .nothing,
        .string => |s| if (s.len == 0) .nothing else .{ .said = s },
        else => null,
    };
}

pub const Http = struct {
    client: http.Client,
    where: []const u8,

    pub fn init(a: Allocator, gpa: Allocator, io: Io, url: []const u8) !*Http {
        const target = http.Target.parse(url) catch return error.BadUrl;
        const h = try a.create(Http);
        h.* = .{ .client = http.Client.init(gpa, io, target), .where = url };
        return h;
    }

    pub fn deinit(h: *Http) void {
        h.client.deinit();
    }

    pub fn carrier(h: *Http) Carrier {
        return .{ .ctx = h, .startFn = startFn, .sayFn = sayFn, .hearFn = hearFn, .endFn = endFn, .aboutFn = aboutFn };
    }

    fn post(h: *Http, a: Allocator, path: []const u8, body: []const u8, idle_ms: u32) !http.Answer {
        return http.fetch(&h.client, a, .{ .path = path, .body = body, .limits = .{ .idle_ms = idle_ms, .total_ms = idle_ms + 10_000 } });
    }

    fn aboutFn(ctx: *anyopaque, a: Allocator) anyerror![]const u8 {
        const h: *Http = @ptrCast(@alignCast(ctx));
        const ans = try http.fetch(&h.client, a, .{ .method = .GET, .path = "/", .limits = .{ .idle_ms = 5_000, .total_ms = 10_000 } });
        if (ans.status != 200) return error.CarrierRefused;
        return jv.str(jv.get(jv.parse(a, ans.body), "carrier")) orelse error.NotAnAnswer;
    }

    fn startFn(ctx: *anyopaque, a: Allocator, number: []const u8, opening: []const u8) anyerror![]const u8 {
        const h: *Http = @ptrCast(@alignCast(ctx));
        const ans = try h.post(a, "/calls", try startBody(a, number, opening), 30_000);
        if (ans.status >= 400 and ans.status <= 499) return error.CarrierRefused;
        if (ans.status < 200 or ans.status > 299) return error.NotAnAnswer;
        return parseStarted(a, ans.body) orelse error.NotAnAnswer;
    }

    fn sayFn(ctx: *anyopaque, a: Allocator, id: []const u8, text: []const u8) anyerror!void {
        const h: *Http = @ptrCast(@alignCast(ctx));
        if (!okId(id)) return error.NotAnAnswer;
        const ans = try h.post(a, try std.fmt.allocPrint(a, "/calls/{s}/say", .{id}), try std.fmt.allocPrint(a, "{{\"say\":{f}}}", .{std.json.fmt(text, .{})}), 30_000);
        if (ans.status == 410) return error.HungUp;
        if (ans.status < 200 or ans.status > 299) return error.CarrierRefused;
    }

    fn hearFn(ctx: *anyopaque, a: Allocator, id: []const u8, wait_ms: u32) anyerror!Heard {
        const h: *Http = @ptrCast(@alignCast(ctx));
        if (!okId(id)) return error.NotAnAnswer;
        const ans = try h.post(a, try std.fmt.allocPrint(a, "/calls/{s}/hear", .{id}), try std.fmt.allocPrint(a, "{{\"wait_ms\":{d}}}", .{wait_ms}), wait_ms + 10_000);
        if (ans.status == 410) return .hung_up;
        if (ans.status < 200 or ans.status > 299) return error.CarrierRefused;
        return parseHeard(a, ans.body) orelse error.NotAnAnswer;
    }

    fn endFn(ctx: *anyopaque, a: Allocator, id: []const u8) anyerror!void {
        const h: *Http = @ptrCast(@alignCast(ctx));
        if (!okId(id)) return error.NotAnAnswer;
        const ans = try h.post(a, try std.fmt.allocPrint(a, "/calls/{s}/end", .{id}), "{}", 15_000);
        if (ans.status == 410) return;
        if (ans.status < 200 or ans.status > 299) return error.CarrierRefused;
    }
};

pub fn problem(e: anyerror) []const u8 {
    return switch (e) {
        error.ConnectFailed => "the carrier could not be reached",
        error.Timeout => "the carrier did not answer in time",
        error.ConnectionClosed => "the carrier closed the connection",
        error.CarrierRefused => "the carrier refused",
        error.NotAnAnswer, error.BadResponse => "the carrier answered with something callmcp does not understand",
        else => @errorName(e),
    };
}

// ---- a carrier in memory, for the unit tests ----

/// Plays the other side from a list of steps and keeps what it was told.
pub const Fake = struct {
    arena: std.heap.ArenaAllocator,
    /// What the other person does at each hear, in order; after the last
    /// one nothing more is said.
    steps: []const Step = &.{},
    next: usize = 0,
    /// The numbers that were called.
    calls: std.ArrayList([]const u8) = .empty,
    /// Everything it was asked to say, the opening included.
    said: std.ArrayList(Said) = .empty,
    /// The calls it was asked to end.
    ended: std.ArrayList([]const u8) = .empty,
    /// The wait asked for at the last hear.
    last_wait_ms: u32 = 0,
    hung_up: bool = false,
    /// The next start fails with this.
    fail_start: ?anyerror = null,
    /// The next say fails.
    fail_say: bool = false,
    /// From now on every say, hear and end fails.
    dead: bool = false,

    pub const Step = union(enum) { says: []const u8, silence, hangs_up, fails };
    pub const Said = struct { id: []const u8, text: []const u8 };

    pub fn init(gpa: Allocator) Fake {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(f: *Fake) void {
        f.arena.deinit();
    }

    pub fn carrier(f: *Fake) Carrier {
        return .{ .ctx = f, .startFn = startFn, .sayFn = sayFn, .hearFn = hearFn, .endFn = endFn, .aboutFn = aboutFn };
    }

    pub fn lastSaid(f: *const Fake) []const u8 {
        return f.said.items[f.said.items.len - 1].text;
    }

    fn aboutFn(_: *anyopaque, _: Allocator) anyerror![]const u8 {
        return "a carrier in memory";
    }

    fn startFn(ctx: *anyopaque, _: Allocator, number: []const u8, opening: []const u8) anyerror![]const u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.fail_start) |e| {
            f.fail_start = null;
            return e;
        }
        const a = f.arena.allocator();
        try f.calls.append(a, try a.dupe(u8, number));
        const id = try std.fmt.allocPrint(a, "k{d}", .{f.calls.items.len});
        try f.said.append(a, .{ .id = id, .text = try a.dupe(u8, opening) });
        f.hung_up = false;
        return id;
    }

    fn sayFn(ctx: *anyopaque, _: Allocator, id: []const u8, text: []const u8) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.dead) return error.ConnectFailed;
        if (f.fail_say) {
            f.fail_say = false;
            return error.CarrierRefused;
        }
        if (f.hung_up) return error.HungUp;
        const a = f.arena.allocator();
        try f.said.append(a, .{ .id = try a.dupe(u8, id), .text = try a.dupe(u8, text) });
    }

    fn hearFn(ctx: *anyopaque, _: Allocator, _: []const u8, wait_ms: u32) anyerror!Heard {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.last_wait_ms = wait_ms;
        if (f.dead) return error.ConnectFailed;
        if (f.hung_up) return .hung_up;
        if (f.next >= f.steps.len) return .nothing;
        const step = f.steps[f.next];
        f.next += 1;
        switch (step) {
            .says => |t| return .{ .said = t },
            .silence => return .nothing,
            .hangs_up => {
                f.hung_up = true;
                return .hung_up;
            },
            .fails => return error.CarrierRefused,
        }
    }

    fn endFn(ctx: *anyopaque, _: Allocator, id: []const u8) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.dead) return error.ConnectFailed;
        const a = f.arena.allocator();
        try f.ended.append(a, try a.dupe(u8, id));
    }
};

const testing = std.testing;

test "the_requests_and_the_answers_are_the_stand_ins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("{\"to\":\"+38610000101\",\"say\":\"This is \\\"it\\\".\"}", try startBody(a, "+38610000101", "This is \"it\"."));
    try testing.expectEqualStrings("k1", parseStarted(a, "{\"id\":\"k1\"}").?);
    try testing.expect(parseStarted(a, "{\"id\":\"../k1\"}") == null);
    try testing.expect(parseStarted(a, "{\"id\":7}") == null);
    try testing.expect(parseStarted(a, "<html>") == null);
    try testing.expectEqualStrings("Yes, at eight.", parseHeard(a, "{\"heard\":\"Yes, at eight.\"}").?.said);
    try testing.expect(parseHeard(a, "{\"heard\":null}").? == .nothing);
    try testing.expect(parseHeard(a, "{\"heard\":\"\"}").? == .nothing);
    try testing.expect(parseHeard(a, "{\"ended\":true}").? == .hung_up);
    try testing.expect(parseHeard(a, "{\"ok\":true}") == null);
    try testing.expect(parseHeard(a, "{\"heard\":5}") == null);
    try testing.expect(parseHeard(a, "not json") == null);
}

test "the_carrier_in_memory_keeps_what_it_was_told" {
    var f = Fake.init(testing.allocator);
    defer f.deinit();
    f.steps = &.{ .{ .says = "Hello?" }, .hangs_up };
    const c = f.carrier();
    const a = testing.allocator;
    const id = try c.start(a, "+38610000101", "The opening.");
    try testing.expectEqualStrings("k1", id);
    try c.say(a, id, "A table for four.");
    try testing.expectEqualStrings("Hello?", (try c.hear(a, id, 5)).said);
    try testing.expect((try c.hear(a, id, 5)) == .hung_up);
    try testing.expectError(error.HungUp, c.say(a, id, "Still there?"));
    try c.end(a, id);
    try testing.expectEqualStrings("+38610000101", f.calls.items[0]);
    try testing.expectEqualStrings("The opening.", f.said.items[0].text);
    try testing.expectEqualStrings("A table for four.", f.lastSaid());
    try testing.expectEqual(@as(usize, 1), f.ended.items.len);
}
