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
//! agent's, so a slow Telegram never holds up a step. The turn's end waits
//! for that thread, so a wait Telegram asks for (429) isn't slept through
//! here: what it was asked with is left out, and the message goes when the
//! wait is over (`Core.removeLater`).
const std = @import("std");
const proc = @import("proc.zig");
const scrub = @import("scrub.zig");
const tools = @import("tools.zig");
const util = @import("util.zig");
const core = @import("core.zig");
const deskwin = @import("deskwin.zig");
const hide_mod = @import("hide.zig");
const telegram = @import("telegram.zig");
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
    return stepLineHidden(a, name, input_json, secrets, &.{});
}

/// `stepLine`, and `[model] hide`'s values (`hidden`) shown as their
/// labels, as a model other than the private one is sent them.
pub fn stepLineHidden(a: std.mem.Allocator, name: []const u8, input_json: []const u8, secrets: []const scrub.Secret, hidden: []const hide_mod.Item) ![]const u8 {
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
    var masked: []const u8 = try s.scrubAlloc(a, flat);
    if (hidden.len > 0) {
        const h = try hide_mod.Hide.init(a, hidden);
        var hits: usize = 0;
        masked = try h.hide(a, masked, &hits);
    }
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

/// Where a turn's progress reads the time (tests set one of their own).
pub const Clock = struct {
    ctx: *anyopaque,
    /// Nanoseconds, from any fixed point.
    now: *const fn (ctx: *anyopaque) i96,
};

pub const Timing = struct {
    /// Null: the system's monotonic clock.
    clock: ?Clock = null,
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
        p.begin();
        p.thread = std.Thread.spawn(.{}, loop, .{p}) catch null;
    }

    /// Starts the clock only: `tick` is then called by the caller (tests).
    pub fn begin(p: *Turn) void {
        p.started_ns = p.nowNs();
    }

    pub fn hook(p: *Turn) Hook {
        return .{ .ctx = p, .event = onEvent };
    }

    /// The turn ended: the thread stops, the steps said since its last
    /// look are printed (where lines are), and the progress message goes.
    pub fn finish(p: *Turn) void {
        p.done.store(true, .release);
        if (p.thread) |th| th.join();
        p.thread = null;
        p.flushLines();
        if (p.msg) |id| if (p.sink.remove) |rm| rm(p.sink.ctx, id);
        p.msg = null;
    }

    fn nowNs(p: *const Turn) i96 {
        if (p.timing.clock) |c| return c.now(c.ctx);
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
            // in steps, so the turn's end doesn't wait out the whole pause
            // (the owner's next message waited for it)
            var slept: u32 = 0;
            while (slept < p.timing.tick_ms and !p.done.load(.acquire)) : (slept += 5)
                proc.sleepShort(p.io, 5);
        }
    }

    /// Where lines are printed and the first went out: the steps not
    /// printed yet.
    fn flushLines(p: *Turn) void {
        var lines_buf: [kept * (line_max + 4) + 32]u8 = undefined;
        const text = blk: {
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            if (p.sink.post != null or p.sink.line == null or !p.announced) return;
            break :blk p.pending(&lines_buf) orelse return;
        };
        p.sink.line.?(p.sink.ctx, text);
    }

    /// The steps since the last printed, one line each (the last `kept` of
    /// them), counted as printed; null: none. Under the lock.
    fn pending(p: *Turn, buf: []u8) ?[]const u8 {
        if (p.printed >= p.steps) return null;
        var w: Io.Writer = .fixed(buf);
        const from = @max(p.printed, p.steps -| kept);
        if (from > p.printed) w.print("· … {d} more\n", .{from - p.printed}) catch {};
        var i = from;
        while (i < p.steps) : (i += 1) w.print("· {s}\n", .{p.lineAt(i)}) catch break;
        p.printed = p.steps;
        return std.mem.trimEnd(u8, buf[0..w.end], "\n");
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
                } else if (p.pending(&lines_buf)) |x| {
                    text = x;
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
    core: ?*core.Core = null,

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

    /// Whether the channel takes something now, or in how many seconds.
    fn waits(c: *Chat) ?u32 {
        return if (c.core) |x| x.limited(c.place.chat) else null;
    }

    fn post(ctx: *anyopaque, text: []const u8) ?i64 {
        const c = of(ctx);
        const ch = c.chan.?;
        if (c.waits() != null) return null;
        telegram.no_wait = true;
        defer telegram.no_wait = false;
        var place = c.place;
        place.quiet = true;
        const sent = ch.send(ch.ctx, place, text) catch return null;
        return if (sent.count > 0) sent.first else null;
    }

    fn edit(ctx: *anyopaque, id: i64, text: []const u8) void {
        const c = of(ctx);
        const ch = c.chan.?;
        if (c.waits() != null) return;
        telegram.no_wait = true;
        defer telegram.no_wait = false;
        ch.edit.?(ch.ctx, c.place, id, text);
    }

    fn remove(ctx: *anyopaque, id: i64) void {
        const c = of(ctx);
        const ch = c.chan.?;
        telegram.asked_s = 0;
        if (c.waits()) |s| telegram.asked_s = s else {
            telegram.no_wait = true;
            defer telegram.no_wait = false;
            ch.remove.?(ch.ctx, c.place, id);
        }
        if (telegram.asked_s > 0) if (c.core) |x| x.removeLater(c.place, id, telegram.asked_s);
    }

    fn typing(ctx: *anyopaque) void {
        const c = of(ctx);
        const ch = c.chan.?;
        if (c.waits() != null) return;
        telegram.no_wait = true;
        defer telegram.no_wait = false;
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

/// The time a test's turn reads: moved on only by the test.
const Fake = struct {
    ns: i96 = 0,

    fn clock(f: *Fake) Clock {
        return .{ .ctx = f, .now = now };
    }

    fn now(ctx: *anyopaque) i96 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return f.ns;
    }

    fn ms(f: *const Fake) i64 {
        return @intCast(@divFloor(f.ns, std.time.ns_per_ms));
    }
};

/// A sink that writes down what it was asked, with when (the fake time).
const Seen = struct {
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    calls: std.ArrayList([]const u8) = .empty,
    /// When each call came (ms of the fake time).
    at: std.ArrayList(i64) = .empty,
    time: *Fake,
    next_id: i64 = 500,
    typed: u32 = 0,

    fn init(time: *Fake) Seen {
        return .{ .arena = .init(t.allocator), .time = time };
    }

    fn deinit(s: *Seen) void {
        s.arena.deinit();
    }

    fn note(s: *Seen, comptime f: []const u8, args: anytype) void {
        s.mutex.lockUncancelable(t.io);
        defer s.mutex.unlock(t.io);
        const a = s.arena.allocator();
        s.calls.append(a, std.fmt.allocPrint(a, f, args) catch return) catch return;
        s.at.append(a, s.time.ms()) catch return;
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

/// The turn's thread, by hand: `ms` of fake time, a look every `tick_ms`.
fn run(p: *Turn, time: *Fake, ms: u32) void {
    var left = ms;
    while (left >= p.timing.tick_ms) : (left -= p.timing.tick_ms) {
        time.ns += @as(i96, p.timing.tick_ms) * std.time.ns_per_ms;
        p.tick();
    }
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

test "progress_a_turn_ends_without_waiting_out_its_threads_pause" {
    var time: Fake = .{};
    var seen: Seen = .init(&time);
    defer seen.deinit();
    // the real clock and a real thread. A look every 2 s here (100 ms as
    // harness runs), so that a slow machine can't be taken for the wait:
    // waited out, the pause is some 2 s; not waited out, a few ms
    var p: Turn = .init(t.io, seen.lines(), .{ .tick_ms = 2000 });
    p.start();
    // the thread is in its pause between two looks
    t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    const t0 = Io.Clock.awake.now(t.io).toMilliseconds();
    p.finish();
    const took = Io.Clock.awake.now(t.io).toMilliseconds() - t0;
    // the owner's next message waited for this, the pause's whole length
    try t.expect(took < 1000);
}

test "progress_shows_nothing_for_a_short_turn" {
    var time: Fake = .{};
    var seen: Seen = .init(&time);
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.message(), .{ .clock = time.clock(), .show_after_ms = 400, .edit_every_ms = 200, .typing_every_ms = 10_000, .tick_ms = 20 });
    p.begin();
    const h = p.hook();
    h.say(.model_start);
    p.tick();
    run(&p, &time, 100);
    h.say(.model_end);
    h.say(.{ .step = "read_file notes.md" });
    run(&p, &time, 100);
    p.finish();
    // the desk's line and "typing" only: no message posted, none deleted
    try t.expectEqual(0, seen.count("POST"));
    try t.expectEqual(0, seen.count("EDIT"));
    try t.expectEqual(0, seen.count("DELETE"));
    try t.expectEqual(1, seen.count("FEED read_file notes.md"));
    try t.expectEqual(1, seen.calls.items.len);
    try t.expectEqual(1, seen.typed);
}

test "progress_of_a_long_turn_is_one_message_edited_at_most_every_interval_then_deleted" {
    var time: Fake = .{};
    var seen: Seen = .init(&time);
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.message(), .{ .clock = time.clock(), .show_after_ms = 300, .edit_every_ms = 250, .typing_every_ms = 200, .tick_ms = 20 });
    p.begin();
    const h = p.hook();
    h.say(.model_start);
    p.tick();
    // a long model call: "typing" at 0, 0.2 and 0.4 s; the message at 0.3 s
    run(&p, &time, 450);
    h.say(.model_end);
    try t.expectEqual(1, seen.count("POST Working…"));
    try t.expectEqual(3, seen.typed);
    // ten steps 60 ms apart: an edit at most every 250 ms
    for (0..10) |i| {
        var buf: [32]u8 = undefined;
        h.say(.{ .step = std.fmt.bufPrint(&buf, "shell step {d}", .{i}) catch unreachable });
        run(&p, &time, 60);
    }
    run(&p, &time, 400);
    p.finish();
    var shown: std.ArrayList([]const u8) = .empty;
    var when: std.ArrayList(i64) = .empty;
    for (seen.calls.items, seen.at.items) |c, at| {
        if (!std.mem.startsWith(u8, c, "EDIT") and !std.mem.startsWith(u8, c, "POST")) continue;
        try shown.append(seen.arena.allocator(), c);
        try when.append(seen.arena.allocator(), at);
    }
    try t.expectEqualSlices(i64, &.{ 300, 560, 820, 1080 }, when.items);
    try t.expectEqual(4, shown.items.len);
    try t.expectEqualStrings("POST Working…", shown.items[0]);
    try t.expectEqualStrings("EDIT 501 Working… 2 steps: shell step 0 · shell step 1", shown.items[1]);
    try t.expectEqualStrings("EDIT 501 Working… 7 steps: … · shell step 4 · shell step 5 · shell step 6", shown.items[2]);
    // the last edit has every step counted, the last three named
    try t.expectEqualStrings("EDIT 501 Working… 10 steps: … · shell step 7 · shell step 8 · shell step 9", shown.items[3]);
    try t.expectEqual(10, seen.count("FEED shell step"));
    // the turn ended: its message is gone
    try t.expectEqualStrings("DELETE 501", seen.calls.items[seen.calls.items.len - 1]);
    try t.expectEqual(1, seen.count("DELETE"));
}

test "progress_where_messages_cant_change_is_a_line_per_step" {
    var time: Fake = .{};
    var seen: Seen = .init(&time);
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.lines(), .{ .clock = time.clock(), .show_after_ms = 200, .edit_every_ms = 100, .tick_ms = 20 });
    p.begin();
    const h = p.hook();
    h.say(.{ .step = "read_file notes.md" });
    run(&p, &time, 300);
    h.say(.{ .step = "fetch example.com" });
    run(&p, &time, 100);
    h.say(.{ .step = "shell git status" });
    run(&p, &time, 100);
    p.finish();
    try t.expectEqual(3, seen.calls.items.len);
    try t.expectEqualStrings("LINE Working… 1 step: read_file notes.md", seen.calls.items[0]);
    try t.expectEqualStrings("LINE · fetch example.com", seen.calls.items[1]);
    try t.expectEqualStrings("LINE · shell git status", seen.calls.items[2]);
    try t.expectEqualSlices(i64, &.{ 200, 320, 420 }, seen.at.items);
}

test "progress_lines_said_in_the_last_moment_are_printed_when_the_turn_ends" {
    var time: Fake = .{};
    var seen: Seen = .init(&time);
    defer seen.deinit();
    var p: Turn = .init(t.io, seen.lines(), .{ .clock = time.clock(), .show_after_ms = 200, .edit_every_ms = 100, .tick_ms = 20 });
    p.begin();
    const h = p.hook();
    h.say(.{ .step = "read_file notes.md" });
    run(&p, &time, 300);
    // said after the last look: printed when the turn ends
    h.say(.{ .step = "fetch example.com" });
    h.say(.{ .step = "shell git status" });
    p.finish();
    try t.expectEqual(2, seen.calls.items.len);
    try t.expectEqualStrings("LINE Working… 1 step: read_file notes.md", seen.calls.items[0]);
    try t.expectEqualStrings("LINE · fetch example.com\n· shell git status", seen.calls.items[1]);
    // a short turn still shows nothing at its end
    var seen2: Seen = .init(&time);
    defer seen2.deinit();
    var q: Turn = .init(t.io, seen2.lines(), .{ .clock = time.clock(), .show_after_ms = 200, .tick_ms = 20 });
    q.begin();
    q.hook().say(.{ .step = "read_file notes.md" });
    run(&q, &time, 100);
    q.finish();
    try t.expectEqual(0, seen2.calls.items.len);
}

test "progress_step_lines_hide_the_values_kept_from_models" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hidden = try hide_mod.listed(a, &.{ "Jan Kowalski", "Kowalski-Docs" });
    const got = try stepLineHidden(a, "read_file", "{\"path\":\"Kowalski-Docs/jan kowalski tax.pdf\"}", &.{}, hidden);
    try t.expectEqualStrings("read_file [hidden-2]/[hidden-1] tax.pdf", got);
    try t.expectEqualStrings("shell ls", try stepLineHidden(a, "shell", "{\"command\":\"ls\"}", &.{}, hidden));
}
