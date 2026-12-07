//! What a turn of the owner's is doing while it runs. Information only:
//! nothing here asks, allows or changes a call. The agent says each step
//! (a tool call about to run, as its name and a short masked argument) and
//! when a model call starts and ends; a turn's `Turn` shows that:
//!
//! - where messages can be changed (Telegram): one progress message,
//!   posted without a sound once the turn has run `show_after_ms` (short
//!   turns show nothing new), edited in place as steps happen, at most
//!   once every `edit_every_ms`, and deleted when the turn ends (the reply
//!   is a message of its own);
//! - where they can't (the terminal): the same first line once the turn
//!   has run `show_after_ms`, then one short line per step;
//! - the desk's feed: every step's line as it happens (`step` events);
//! - while a model call is under way: the "typing" chat action, again
//!   every `typing_every_ms` (Telegram shows it for 5 s).
//!
//! All channel calls are made on the turn's own thread, never on the
//! agent's, so a slow Telegram never holds up a step.
const std = @import("std");
const scrub = @import("scrub.zig");
const tools = @import("tools.zig");
const util = @import("util.zig");
const core = @import("core.zig");
const deskwin = @import("deskwin.zig");
const Io = std.Io;

/// What the agent tells a turn's progress.
pub const Event = union(enum) {
    /// A model call is about to be sent.
    model_start,
    /// It ended, however it ended.
    model_end,
    /// A tool call about to run: its line (`stepLine`), already masked.
    step: []const u8,
};

/// Where a run tells its progress (agent.Run.progress).
pub const Hook = struct {
    ctx: *anyopaque,
    event: *const fn (ctx: *anyopaque, ev: Event) void,

    pub fn say(h: Hook, ev: Event) void {
        h.event(h.ctx, ev);
    }
};

/// Longest argument shown after a tool's name (bytes).
pub const arg_max = 48;
/// Longest step line (bytes).
pub const line_max = 96;

/// A step's line: the tool's name and, for the tools whose argument says
/// what they do, a short form of it: a path, a command, a query, or only
/// the host of an address (its path and query may carry tokens). Stored
/// secrets are masked in the whole argument before it is cut. In `a`.
pub fn stepLine(a: std.mem.Allocator, name: []const u8, input_json: []const u8, secrets: []const scrub.Secret) ![]const u8 {
    const shown_name = util.cut(name, 40);
    const arg = argOf(a, name, input_json) orelse return a.dupe(u8, shown_name);
    // one line: breaks and tabs become spaces
    const flat = try a.dupe(u8, std.mem.trim(u8, arg, " \t\r\n"));
    for (flat) |*ch| if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') {
        ch.* = ' ';
    };
    if (flat.len == 0) return a.dupe(u8, shown_name);
    var s = try scrub.Scrubber.init(a, secrets);
    defer s.deinit();
    const masked = try s.scrubAlloc(a, flat);
    const short = util.cut(masked, arg_max);
    return std.fmt.allocPrint(a, "{s} {s}{s}", .{ shown_name, short, if (short.len < masked.len) "…" else "" });
}

/// The argument shown for a call of `name`; null: the name alone.
fn argOf(a: std.mem.Allocator, name: []const u8, input_json: []const u8) ?[]const u8 {
    const kind = tools.kindOf(name) orelse return null;
    return switch (kind) {
        .shell, .read_file, .write_file, .search, .skill, .snapshot => tools.mainArg(a, kind, input_json) catch null,
        .fetch, .browse, .download => hostOf(tools.mainArg(a, kind, input_json) catch return null),
        // the rest (a memory's words, a post's text, people, money, …):
        // the name says enough
        else => null,
    };
}

/// The host of an address, without a user or password before `@`.
fn hostOf(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    return rest;
}

/// Where a turn's progress goes; a null function: not there.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Posts the progress message (without a sound); its id, null when it
    /// did not go out.
    post: ?*const fn (ctx: *anyopaque, text: []const u8) ?i64 = null,
    edit: ?*const fn (ctx: *anyopaque, id: i64, text: []const u8) void = null,
    remove: ?*const fn (ctx: *anyopaque, id: i64) void = null,
    typing: ?*const fn (ctx: *anyopaque) void = null,
    /// One line, where messages can't be changed (used when `post` is null).
    line: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
    /// Every step's line as it happens (the desk's feed).
    feed: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
};

pub const Timing = struct {
    /// Nothing is shown before the turn has run this long.
    show_after_ms: u32 = 4000,
    /// The most often the progress message is edited.
    edit_every_ms: u32 = 2000,
    /// How often "typing" is sent while a model call is under way.
    typing_every_ms: u32 = 4500,
    /// How often the turn's thread looks.
    tick_ms: u32 = 100,
};

/// The steps kept for the message (the last ones), and for the lines.
const kept = 8;
/// The steps the message names.
const named = 3;

/// One turn's progress. `start` it, give the run its `hook`, `finish` it
/// when the turn ends. It must not move after `start`.
pub const Turn = struct {
    io: Io,
    sink: Sink,
    timing: Timing,
    mutex: Io.Mutex = .init,
    started_ns: i96 = 0,
    steps: u32 = 0,
    lines: [kept][line_max]u8 = undefined,
    lens: [kept]usize = @splat(0),
    /// A step came since the message was last made.
    changed: bool = false,
    /// The progress message, once posted.
    msg: ?i64 = null,
    posted: bool = false,
    last_edit_ns: i96 = 0,
    /// Where lines are printed instead: the first line went, and the
    /// steps printed so far.
    announced: bool = false,
    printed: u32 = 0,
    /// Model calls under way, and when "typing" was last sent.
    calls: u32 = 0,
    typed_ns: ?i96 = null,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(io: Io, sink: Sink, timing: Timing) Turn {
        return .{ .io = io, .sink = sink, .timing = timing };
    }

    /// Starts the clock and the turn's thread (none: nothing is shown
    /// but the desk's lines).
    pub fn start(p: *Turn) void {
        p.started_ns = p.nowNs();
        p.thread = std.Thread.spawn(.{}, loop, .{p}) catch null;
    }

    pub fn hook(p: *Turn) Hook {
        return .{ .ctx = p, .event = onEvent };
    }

    /// The turn ended: the thread stops and the progress message goes.
    pub fn finish(p: *Turn) void {
        p.done.store(true, .release);
        if (p.thread) |th| th.join();
        p.thread = null;
        if (p.msg) |id| if (p.sink.remove) |rm| rm(p.sink.ctx, id);
        p.msg = null;
    }

    fn nowNs(p: *const Turn) i96 {
        return Io.Clock.awake.now(p.io).nanoseconds;
    }

    fn onEvent(ctx: *anyopaque, ev: Event) void {
        const p: *Turn = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .model_start => {
                p.mutex.lockUncancelable(p.io);
                defer p.mutex.unlock(p.io);
                p.calls += 1;
            },
            .model_end => {
                p.mutex.lockUncancelable(p.io);
                defer p.mutex.unlock(p.io);
                p.calls -|= 1;
            },
            .step => |line| {
                const l = util.cut(line, line_max);
                {
                    p.mutex.lockUncancelable(p.io);
                    defer p.mutex.unlock(p.io);
                    const slot = p.steps % kept;
                    @memcpy(p.lines[slot][0..l.len], l);
                    p.lens[slot] = l.len;
                    p.steps += 1;
                    p.changed = true;
                }
                if (p.sink.feed) |f| f(p.sink.ctx, l);
            },
        }
    }

    fn loop(p: *Turn) void {
        while (!p.done.load(.acquire)) {
            p.tick();
            p.io.sleep(.fromMilliseconds(p.timing.tick_ms), .awake) catch {};
        }
    }

    /// Step `i`'s line (under the lock; one of the last `kept`).
    fn lineAt(p: *const Turn, i: u32) []const u8 {
        const slot = i % kept;
        return p.lines[slot][0..p.lens[slot]];
    }

    /// "Working… 3 steps: a · b · c" (the last `named` steps), under the lock.
    fn summary(p: *const Turn, buf: []u8) []const u8 {
        var w: Io.Writer = .fixed(buf);
        w.writeAll("Working…") catch return w.buffered();
        if (p.steps == 0) return w.buffered();
        w.print(" {d} step{s}: ", .{ p.steps, if (p.steps == 1) "" else "s" }) catch return w.buffered();
        const first = p.steps -| named;
        if (first > 0) w.writeAll("… · ") catch return w.buffered();
        var i = first;
        while (i < p.steps) : (i += 1) {
            if (i > first) w.writeAll(" · ") catch break;
            w.writeAll(p.lineAt(i)) catch break;
        }
        return w.buffered();
    }

    /// One look: what is due is made under the lock and done outside it.
    fn tick(p: *Turn) void {
        var buf: [named * (line_max + 8) + 64]u8 = undefined;
        var lines_buf: [kept * (line_max + 4) + 32]u8 = undefined;
        const Act = enum { none, post, edit, line };
        var act: Act = .none;
        var text: []const u8 = "";
        var id: i64 = 0;
        var typing = false;
        {
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            const now = p.nowNs();
            if (p.calls > 0 and p.sink.typing != null) {
                const every = @as(i96, p.timing.typing_every_ms) * std.time.ns_per_ms;
                if (p.typed_ns == null or now - p.typed_ns.? >= every) {
                    typing = true;
                    p.typed_ns = now;
                }
            }
            const shown = now - p.started_ns >= @as(i96, p.timing.show_after_ms) * std.time.ns_per_ms;
            if (shown and p.sink.post != null) {
                if (!p.posted) {
                    p.posted = true;
                    p.changed = false;
                    p.last_edit_ns = now;
                    text = p.summary(&buf);
                    act = .post;
                } else if (p.msg != null and p.changed and p.sink.edit != null and now - p.last_edit_ns >= @as(i96, p.timing.edit_every_ms) * std.time.ns_per_ms) {
                    p.changed = false;
                    p.last_edit_ns = now;
                    text = p.summary(&buf);
                    id = p.msg.?;
                    act = .edit;
                }
            } else if (shown and p.sink.line != null) {
                if (!p.announced) {
                    p.announced = true;
                    p.printed = p.steps;
                    text = p.summary(&buf);
                    act = .line;
                } else if (p.printed < p.steps) {
                    // the steps since, one line each (the last `kept` of them)
                    var w: Io.Writer = .fixed(&lines_buf);
                    const from = @max(p.printed, p.steps -| kept);
                    if (from > p.printed) w.print("· … {d} more\n", .{from - p.printed}) catch {};
                    var i = from;
                    while (i < p.steps) : (i += 1) w.print("· {s}\n", .{p.lineAt(i)}) catch break;
                    p.printed = p.steps;
                    text = std.mem.trimEnd(u8, lines_buf[0..w.end], "\n");
                    act = .line;
                }
            }
        }
        if (typing) p.sink.typing.?(p.sink.ctx);
        switch (act) {
            .none => {},
            .post => {
                const got = p.sink.post.?(p.sink.ctx, text);
                p.mutex.lockUncancelable(p.io);
                defer p.mutex.unlock(p.io);
                p.msg = got;
            },
            .edit => p.sink.edit.?(p.sink.ctx, id, text),
            .line => p.sink.line.?(p.sink.ctx, text),
        }
    }
};

/// A chat turn's sink: the owner's channel (without the desk's copy of
/// its posts: progress is not history) at the conversation's place, and
/// the desk's feed. Its strings must outlive the turn.
pub const Chat = struct {
    /// The channel under the desk's tee; null: none (the desk alone).
    chan: ?core.Channel = null,
    place: core.Place = .{},
    /// The desk's feed, when the desk shows this conversation.
    feed: ?*deskwin.Feed = null,
    conv: []const u8 = "main",
    gpa: std.mem.Allocator,

    fn of(ctx: *anyopaque) *Chat {
        return @ptrCast(@alignCast(ctx));
    }

    /// One message changed in place where the channel can change one,
    /// else lines; "typing" and deleting where the channel has them.
    pub fn sink(c: *Chat) Sink {
        var s: Sink = .{ .ctx = c, .feed = if (c.feed != null) feedLine else null };
        const ch = c.chan orelse return s;
        if (ch.edit != null) {
            s.post = post;
            s.edit = edit;
        } else s.line = line;
        if (ch.remove != null) s.remove = remove;
        if (ch.typing != null) s.typing = typing;
        return s;
    }

    fn post(ctx: *anyopaque, text: []const u8) ?i64 {
        const c = of(ctx);
        const ch = c.chan.?;
        var place = c.place;
        place.quiet = true;
        const sent = ch.send(ch.ctx, place, text) catch return null;
        return if (sent.count > 0) sent.first else null;
    }

    fn edit(ctx: *anyopaque, id: i64, text: []const u8) void {
        const c = of(ctx);
        const ch = c.chan.?;
        ch.edit.?(ch.ctx, c.place, id, text);
    }

    fn remove(ctx: *anyopaque, id: i64) void {
        const c = of(ctx);
        const ch = c.chan.?;
        ch.remove.?(ch.ctx, c.place, id);
    }

    fn typing(ctx: *anyopaque) void {
        const c = of(ctx);
        const ch = c.chan.?;
        ch.typing.?(ch.ctx, c.place);
    }

    fn line(ctx: *anyopaque, text: []const u8) void {
        const c = of(ctx);
        const ch = c.chan.?;
        _ = ch.send(ch.ctx, c.place, text) catch {};
    }

    /// `{"type":"step","conv":…,"text":…}` on the desk's feed.
    fn feedLine(ctx: *anyopaque, text: []const u8) void {
        const c = of(ctx);
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(a, "\"conv\":") catch return;
        util.jsonString(&out, a, c.conv) catch return;
        out.appendSlice(a, ",\"text\":") catch return;
        util.jsonString(&out, a, text) catch return;
        c.feed.?.push("step", out.items);
    }
};

// ---- tests ----

const t = std.testing;

/// A sink that writes down what it was asked, with when.
const Seen = struct {
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList([]const u8) = .empty,
    /// When each call came (ms since `t0`).
    at: std.ArrayList(i64) = .empty,
    t0: i96,
    next_id: i64 = 500,
    typed: u32 = 0,

    fn init() Seen {
        return .{ .arena = .init(t.allocator), .t0 = Io.Clock.awake.now(t.io).nanoseconds };
    }

    fn deinit(s: *Seen) void {
        s.arena.deinit();
    }

    fn note(s: *Seen, comptime f: []const u8, args: anytype) void {
        s.mutex.lockUncancelable(t.io);
        defer s.mutex.unlock(t.io);
        const a = s.arena.allocator();
        s.calls.append(a, std.fmt.allocPrint(a, f, args) catch return) catch return;
        s.at.append(a, @intCast(@divFloor(Io.Clock.awake.now(t.io).nanoseconds - s.t0, std.time.ns_per_ms))) catch return;
    }

    fn of(ctx: *anyopaque) *Seen {
        return @ptrCast(@alignCast(ctx));
    }

    fn post(ctx: *anyopaque, text: []const u8) ?i64 {
        const s = of(ctx);
        s.note("POST {s}", .{text});
        s.next_id += 1;
        return s.next_id;
    }
    fn edit(ctx: *anyopaque, id: i64, text: []const u8) void {
        of(ctx).note("EDIT {d} {s}", .{ id, text });
    }
    fn remove(ctx: *anyopaque, id: i64) void {
        of(ctx).note("DELETE {d}", .{id});
    }
    fn typing(ctx: *anyopaque) void {
        const s = of(ctx);
        s.mutex.lockUncancelable(t.io);
        defer s.mutex.unlock(t.io);
        s.typed += 1;
    }
    fn line(ctx: *anyopaque, text: []const u8) void {
        of(ctx).note("LINE {s}", .{text});
    }
    fn feed(ctx: *anyopaque, text: []const u8) void {
        of(ctx).note("FEED {s}", .{text});
    }

    fn message(s: *Seen) Sink {
        return .{ .ctx = s, .post = post, .edit = edit, .remove = remove, .typing = typing, .feed = feed };
    }

    fn lines(s: *Seen) Sink {
        return .{ .ctx = s, .line = line };
    }

    fn count(s: *Seen, prefix: []const u8) usize {
        s.mutex.lockUncancelable(t.io);
        defer s.mutex.unlock(t.io);
        var n: usize = 0;
        for (s.calls.items) |c| if (std.mem.startsWith(u8, c, prefix)) {
            n += 1;
        };
        return n;
    }
};

fn sleepMs(ms: i64) void {
    t.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

test "progress_step_lines_are_short_and_masked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secrets: []const scrub.Secret = &.{.{ .name = "github", .value = "ghp-test-token-0123456789" }};
    try t.expectEqualStrings("read_file notes.md", try stepLine(a, "read_file", "{\"path\":\"notes.md\"}", secrets));
    // the host alone: no user, password, path or query
    try t.expectEqualStrings("fetch example.com", try stepLine(a, "fetch", "{\"url\":\"https://user:pw@example.com/a?token=abc\"}", secrets));
    try t.expectEqualStrings("shell git status", try stepLine(a, "shell", "{\"command\":\"git status\\n\"}", secrets));
    // a stored secret is masked before the argument is cut
    const masked = try stepLine(a, "shell", "{\"command\":\"curl -H 'Authorization: token ghp-test-token-0123456789' https://api.example.com/x\"}", secrets);
    try t.expect(std.mem.indexOf(u8, masked, "ghp-test") == null);
    try t.expect(std.mem.startsWith(u8, masked, "shell curl -H 'Authorization: token [secret:git"));
    try t.expect(std.mem.endsWith(u8, masked, "…"));
    // a tool whose argument is words of the owner's: its name alone
    try t.expectEqualStrings("remember", try stepLine(a, "remember", "{\"text\":\"my bank PIN hint\"}", secrets));
    try t.expectEqualStrings("fake/echo", try stepLine(a, "fake/echo", "{\"text\":\"x\"}", secrets));
}

test "progress_shows_nothing_for_a_short_turn" {
    var seen: Seen = .init();
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.message(), .{ .show_after_ms = 400, .edit_every_ms = 200, .typing_every_ms = 10_000, .tick_ms = 20 });
    p.start();
    const h = p.hook();
    h.say(.model_start);
    sleepMs(100);
    h.say(.model_end);
    h.say(.{ .step = "read_file notes.md" });
    sleepMs(100);
    p.finish();
    // the desk's line and "typing" only: no message posted, none deleted
    try t.expectEqual(0, seen.count("POST"));
    try t.expectEqual(0, seen.count("EDIT"));
    try t.expectEqual(0, seen.count("DELETE"));
    try t.expectEqual(1, seen.count("FEED read_file notes.md"));
    try t.expectEqual(1, seen.typed);
}

test "progress_of_a_long_turn_is_one_message_edited_at_most_every_interval_then_deleted" {
    var seen: Seen = .init();
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.message(), .{ .show_after_ms = 300, .edit_every_ms = 250, .typing_every_ms = 200, .tick_ms = 20 });
    p.start();
    const h = p.hook();
    h.say(.model_start);
    // a long model call: "typing" again and again; the message after 0.3 s
    sleepMs(450);
    h.say(.model_end);
    try t.expectEqual(1, seen.count("POST Working…"));
    try t.expect(seen.typed >= 2);
    // ten steps in quick succession: few edits, never closer than 250 ms
    for (0..10) |i| {
        var buf: [32]u8 = undefined;
        h.say(.{ .step = std.fmt.bufPrint(&buf, "shell step {d}", .{i}) catch unreachable });
        sleepMs(60);
    }
    sleepMs(400);
    p.finish();
    const edits = seen.count("EDIT");
    try t.expect(edits >= 1 and edits <= 4);
    var last_at: ?i64 = null;
    var last_edit: []const u8 = "";
    for (seen.calls.items, seen.at.items) |c, at| {
        if (!std.mem.startsWith(u8, c, "EDIT") and !std.mem.startsWith(u8, c, "POST")) continue;
        if (last_at) |l| try t.expect(at - l >= 240);
        last_at = at;
        last_edit = c;
    }
    // the last edit has every step counted, the last three named
    try t.expectEqualStrings("EDIT 501 Working… 10 steps: … · shell step 7 · shell step 8 · shell step 9", last_edit);
    try t.expectEqual(10, seen.count("FEED shell step"));
    // the turn ended: its message is gone
    try t.expectEqualStrings("DELETE 501", seen.calls.items[seen.calls.items.len - 1]);
}

test "progress_where_messages_cant_change_is_a_line_per_step" {
    var seen: Seen = .init();
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.lines(), .{ .show_after_ms = 200, .edit_every_ms = 100, .tick_ms = 20 });
    p.start();
    const h = p.hook();
    h.say(.{ .step = "read_file notes.md" });
    sleepMs(300);
    h.say(.{ .step = "fetch example.com" });
    sleepMs(100);
    h.say(.{ .step = "shell git status" });
    sleepMs(100);
    p.finish();
    try t.expectEqual(3, seen.calls.items.len);
    try t.expectEqualStrings("LINE Working… 1 step: read_file notes.md", seen.calls.items[0]);
    try t.expectEqualStrings("LINE · fetch example.com", seen.calls.items[1]);
    try t.expectEqualStrings("LINE · shell git status", seen.calls.items[2]);
}
