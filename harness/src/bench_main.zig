//! harness-bench: the driver of scripts/bench.sh, which says what each
//! number is (docs/benchmarks.md). Not installed with harness and not part
//! of the tests: `zig build bench-tool` builds it.
//!
//! Every command prints a line per measurement, `sample NAME UNIT VALUE`,
//! and lines `info NAME VALUE` about what was measured; bench.sh turns
//! them into the medians and the files. Nothing here talks to a network
//! beyond 127.0.0.1, and only harness-fake answers there.
//!
//!   harness-bench exec RUNS NAME -- PROGRAM ARGS...
//!       a program's wall time from start to exit, its input empty (EOF at
//!       once), its output dropped; it must exit 0
//!   harness-bench ready RUNS HARNESS
//!       from start to the line `harness chat` prints when it reads input
//!   harness-bench chat HARNESS FAKE_DIR TURNS KIND GAP_MS
//!       one `harness chat` session against harness-fake (scripted in
//!       FAKE_DIR): resident memory a second after the prompt line, TURNS
//!       turns of KIND (text, read_file, shell) each from the message
//!       written to the reply's line read, resident memory a second after
//!       the last, and the session's peak at its end; GAP_MS: the pause
//!       between a reply and the next message
//!   harness-bench recall DIR N RUNS
//!       the memory search (`recall`, BM25) over N items written to DIR
//!   harness-bench gate RUNS
//!       the gate's decisions, a typical rules file
//!   harness-bench log DIR N RUNS
//!       N lines appended to the action log, then its chain verified;
//!       the last log is kept as DIR/actions.jsonl
const std = @import("std");
const builtin = @import("builtin");
const memory = @import("memory.zig");
const recall = @import("recall.zig");
const gate_mod = @import("gate.zig");
const rules = @import("rules.zig");
const log_mod = @import("log.zig");
const util = @import("util.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\usage: harness-bench exec RUNS NAME -- PROGRAM ARGS...
    \\       harness-bench ready RUNS HARNESS
    \\       harness-bench chat HARNESS FAKE_DIR TURNS text|read_file|shell GAP_MS
    \\       harness-bench recall DIR N RUNS
    \\       harness-bench gate RUNS
    \\       harness-bench log DIR N RUNS
    \\
;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    run(io, gpa, args) catch |e| {
        if (e == error.Usage) {
            Io.File.stderr().writeStreamingAll(io, usage) catch {};
            return 2;
        }
        say(io, "harness-bench: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}

fn run(io: Io, gpa: Allocator, args: []const []const u8) !void {
    if (args.len < 2) return error.Usage;
    const cmd = args[1];
    const rest = args[2..];
    if (eql(cmd, "exec")) {
        if (rest.len < 4 or !eql(rest[2], "--")) return error.Usage;
        return execCmd(io, try count(rest[0]), rest[1], rest[3..]);
    }
    if (eql(cmd, "ready")) {
        if (rest.len != 2) return error.Usage;
        return readyCmd(io, gpa, try count(rest[0]), rest[1]);
    }
    if (eql(cmd, "chat")) {
        if (rest.len != 5) return error.Usage;
        const kind = std.meta.stringToEnum(TurnKind, rest[3]) orelse return error.Usage;
        const gap = std.fmt.parseInt(usize, rest[4], 10) catch return error.Usage;
        return chatCmd(io, gpa, rest[0], rest[1], try count(rest[2]), kind, gap);
    }
    if (eql(cmd, "recall")) {
        if (rest.len != 3) return error.Usage;
        return recallCmd(io, gpa, rest[0], try count(rest[1]), try count(rest[2]));
    }
    if (eql(cmd, "gate")) {
        if (rest.len != 1) return error.Usage;
        return gateCmd(io, gpa, try count(rest[0]));
    }
    if (eql(cmd, "log")) {
        if (rest.len != 3) return error.Usage;
        return logCmd(io, gpa, rest[0], try count(rest[1]), try count(rest[2]));
    }
    return error.Usage;
}

fn count(s: []const u8) !usize {
    const n = std.fmt.parseInt(usize, s, 10) catch return error.Usage;
    if (n == 0) return error.Usage;
    return n;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn ms(from: i96, to: i96) f64 {
    return @as(f64, @floatFromInt(to - from)) / std.time.ns_per_ms;
}

fn say(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    Io.File.stderr().writeStreamingAll(io, s) catch {};
}

fn sample(io: Io, name: []const u8, unit: []const u8, value: f64) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "sample {s} {s} {d:.4}\n", .{ name, unit, value }) catch return;
    Io.File.stdout().writeStreamingAll(io, s) catch {};
}

fn info(io: Io, name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var vbuf: [400]u8 = undefined;
    const v = std.fmt.bufPrint(&vbuf, fmt, args) catch return;
    const s = std.fmt.bufPrint(&buf, "info {s} {s}\n", .{ name, v }) catch return;
    Io.File.stdout().writeStreamingAll(io, s) catch {};
}

// ---- programs ----

fn execCmd(io: Io, runs: usize, name: []const u8, argv: []const []const u8) !void {
    for (0..runs) |_| {
        const t0 = now(io);
        var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        const term = try child.wait(io);
        const t1 = now(io);
        if (!term.success()) {
            say(io, "{s}: {s} did not exit 0\n", .{ name, argv[0] });
            return error.ProgramFailed;
        }
        sample(io, name, "ms", ms(t0, t1));
    }
}

/// A line read from a child's output, and when the read that ended it
/// returned.
const Line = struct { t: i96, text: []u8 };

/// One of a child's outputs, read by a thread of its own: each line is
/// timed as it arrives, so the main thread's polling adds nothing.
const Pipe = struct {
    io: Io,
    gpa: Allocator,
    file: Io.File,
    mutex: Io.Mutex = .init,
    lines: std.ArrayList(Line) = .empty,
    partial: std.ArrayList(u8) = .empty,
    ended: std.atomic.Value(bool) = .init(false),

    fn read(p: *Pipe) void {
        var buf: [16384]u8 = undefined;
        while (true) {
            const got = p.file.readStreaming(p.io, &.{&buf}) catch break;
            if (got == 0) break;
            const t = now(p.io);
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            for (buf[0..got]) |ch| {
                if (ch != '\n') {
                    p.partial.append(p.gpa, ch) catch {};
                    continue;
                }
                const text = p.gpa.dupe(u8, p.partial.items) catch continue;
                p.lines.append(p.gpa, .{ .t = t, .text = text }) catch {};
                p.partial.clearRetainingCapacity();
            }
        }
        p.ended.store(true, .release);
    }

    /// When the first line at `from.*` or later with `needle` in it
    /// arrived; `from.*` is moved past it.
    fn waitFor(p: *Pipe, from: *usize, needle: []const u8, timeout_ms: i64) !i96 {
        const deadline = now(p.io) + @as(i96, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            p.mutex.lockUncancelable(p.io);
            while (from.* < p.lines.items.len) {
                const l = p.lines.items[from.*];
                from.* += 1;
                if (std.mem.indexOf(u8, l.text, needle) != null) {
                    p.mutex.unlock(p.io);
                    return l.t;
                }
            }
            p.mutex.unlock(p.io);
            if (p.ended.load(.acquire)) return error.OutputEnded;
            if (now(p.io) > deadline) return error.TimedOut;
            p.io.sleep(.fromMicroseconds(100), .awake) catch {};
        }
    }

    /// After the reading thread ended.
    fn deinit(p: *Pipe) void {
        for (p.lines.items) |l| p.gpa.free(l.text);
        p.lines.deinit(p.gpa);
        p.partial.deinit(p.gpa);
    }

    /// The last lines read, for a failure's message.
    fn tail(p: *Pipe, io: Io, label: []const u8) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        const items = p.lines.items;
        const start = if (items.len > 5) items.len - 5 else 0;
        for (items[start..]) |l| say(io, "  {s}: {s}\n", .{ label, l.text[0..@min(l.text.len, 300)] });
    }
};

/// The line `harness chat` prints when it reads input (main.zig, chatCmd).
const prompt_line = "harness chat. /help for commands";

fn readyCmd(io: Io, gpa: Allocator, runs: usize, harness: []const u8) !void {
    for (0..runs) |_| {
        const t0 = now(io);
        var child = try std.process.spawn(io, .{ .argv = &.{ harness, "chat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe });
        var err: Pipe = .{ .io = io, .gpa = gpa, .file = child.stderr.? };
        child.stderr = null;
        const th = try std.Thread.spawn(.{}, Pipe.read, .{&err});
        var from: usize = 0;
        const ready = err.waitFor(&from, prompt_line, 30_000) catch |e| {
            err.tail(io, "stderr");
            child.kill(io);
            th.join();
            err.deinit();
            return e;
        };
        sample(io, "start_to_ready", "ms", ms(t0, ready));
        // leave: input ends, as Ctrl-D does
        child.stdin.?.close(io);
        child.stdin = null;
        const term = try child.wait(io);
        th.join();
        err.file.close(io);
        err.deinit();
        if (!term.success()) return error.ChatFailed;
    }
}

const TurnKind = enum { text, read_file, shell };

/// Resident memory of process `pid` in KiB, from ps (macOS and Linux);
/// null where there is no such ps (Windows).
fn rssKiB(io: Io, pid: std.process.Child.Id) !?u64 {
    if (builtin.os.tag == .windows) return null;
    var pb: [24]u8 = undefined;
    const pid_s = try std.fmt.bufPrint(&pb, "{d}", .{pid});
    var ps = try std.process.spawn(io, .{ .argv = &.{ "ps", "-o", "rss=", "-p", pid_s }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const got = ps.stdout.?.readStreaming(io, &.{buf[len..]}) catch break;
        if (got == 0) break;
        len += got;
    }
    _ = try ps.wait(io);
    return std.fmt.parseInt(u64, std.mem.trim(u8, buf[0..len], " \t\r\n"), 10) catch null;
}

fn filesIn(io: Io, path: []const u8) !usize {
    var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer d.close(io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .file) n += 1;
    }
    return n;
}

/// harness-fake answers model request N with FAKE_DIR/model/NNN.json.
fn script(io: Io, gpa: Allocator, fake_dir: []const u8, n: usize, body: []const u8) !void {
    const name = try std.fmt.allocPrint(gpa, "{d:0>3}.json", .{n});
    defer gpa.free(name);
    const path = try std.fs.path.join(gpa, &.{ fake_dir, "model", name });
    defer gpa.free(path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
}

fn chatCmd(io: Io, gpa: Allocator, harness: []const u8, fake_dir: []const u8, turns: usize, kind: TurnKind, gap_ms: usize) !void {
    const requests_dir = try std.fs.path.join(gpa, &.{ fake_dir, "requests" });
    defer gpa.free(requests_dir);
    // the model requests harness-fake has answered before this session
    var asked = try filesIn(io, requests_dir);
    const asked_before = asked;

    const t0 = now(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ harness, "chat" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .request_resource_usage_statistics = true,
    });
    const in = child.stdin.?;
    var out: Pipe = .{ .io = io, .gpa = gpa, .file = child.stdout.? };
    var err: Pipe = .{ .io = io, .gpa = gpa, .file = child.stderr.? };
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    const th_out = try std.Thread.spawn(.{}, Pipe.read, .{&out});
    const th_err = try std.Thread.spawn(.{}, Pipe.read, .{&err});
    var in_open = true;
    var reaped = false;
    defer {
        if (in_open) in.close(io);
        if (!reaped) {
            child.kill(io);
        }
        th_out.join();
        th_err.join();
        out.file.close(io);
        err.file.close(io);
        out.deinit();
        err.deinit();
    }

    var err_from: usize = 0;
    const ready = err.waitFor(&err_from, prompt_line, 30_000) catch |e| {
        err.tail(io, "stderr");
        return e;
    };
    info(io, "chat_session_ready_ms", "{d:.3}", .{ms(t0, ready)});
    const pid = child.id.?;
    io.sleep(.fromMilliseconds(1000), .awake) catch {};
    if (try rssKiB(io, pid)) |kib| sample(io, "rss_idle_after_start", "MiB", @as(f64, @floatFromInt(kib)) / 1024);

    var out_from: usize = 0;
    const name = switch (kind) {
        .text => "turn_text",
        .read_file => "turn_read_file",
        .shell => "turn_shell",
    };
    for (1..turns + 1) |k| {
        var rb: [256]u8 = undefined;
        const reply = try std.fmt.bufPrint(&rb, "bench reply {d}", .{k});
        var tb: [512]u8 = undefined;
        const answer = try std.fmt.bufPrint(&tb, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"stop_reason\":\"end_turn\"}}", .{reply});
        switch (kind) {
            .text => {},
            .read_file => {
                var cb: [256]u8 = undefined;
                asked += 1;
                try script(io, gpa, fake_dir, asked, try std.fmt.bufPrint(&cb, "{{\"content\":[{{\"type\":\"tool_use\",\"id\":\"t{d}\",\"name\":\"read_file\",\"input\":{{\"path\":\"bench.txt\"}}}}],\"stop_reason\":\"tool_use\"}}", .{k}));
            },
            .shell => {
                var cb: [256]u8 = undefined;
                asked += 1;
                try script(io, gpa, fake_dir, asked, try std.fmt.bufPrint(&cb, "{{\"content\":[{{\"type\":\"tool_use\",\"id\":\"t{d}\",\"name\":\"shell\",\"input\":{{\"command\":\"echo bench {d}\"}}}}],\"stop_reason\":\"tool_use\"}}", .{ k, k }));
            },
        }
        asked += 1;
        try script(io, gpa, fake_dir, asked, answer);
        var mb: [64]u8 = undefined;
        const message = try std.fmt.bufPrint(&mb, "bench message {d}\n", .{k});
        // the owner's pause before the next message (none before the first:
        // a second has passed since the prompt line)
        if (k > 1 and gap_ms > 0) io.sleep(.fromMilliseconds(@intCast(gap_ms)), .awake) catch {};
        const s0 = now(io);
        try in.writeStreamingAll(io, message);
        // the reply is a line of its own
        const got = out.waitFor(&out_from, reply, 60_000) catch |e| {
            say(io, "turn {d}: no \"{s}\"\n", .{ k, reply });
            out.tail(io, "stdout");
            err.tail(io, "stderr");
            return e;
        };
        sample(io, name, "ms", ms(s0, got));
    }
    io.sleep(.fromMilliseconds(1000), .awake) catch {};
    if (try rssKiB(io, pid)) |kib| {
        var nb: [64]u8 = undefined;
        sample(io, try std.fmt.bufPrint(&nb, "rss_after_{d}_turns_{s}", .{ turns, @tagName(kind) }), "MiB", @as(f64, @floatFromInt(kib)) / 1024);
    }
    in.close(io);
    in_open = false;
    const term = try child.wait(io);
    reaped = true;
    if (!term.success()) return error.ChatFailed;
    if (child.resource_usage_statistics.getMaxRss()) |bytes| {
        var nb: [64]u8 = undefined;
        sample(io, try std.fmt.bufPrint(&nb, "peak_rss_{d}_turns_{s}", .{ turns, @tagName(kind) }), "MiB", @as(f64, @floatFromInt(bytes)) / (1024 * 1024));
    }
    // every model request was one this session scripted: no turn was
    // answered with harness-fake's "no script" error
    const asked_now = try filesIn(io, requests_dir);
    if (asked_now != asked) {
        say(io, "harness made {d} model requests in the session; {d} were scripted\n", .{ asked_now - asked_before, asked - asked_before });
        return error.UnexpectedRequests;
    }
    info(io, "model_requests_per_session", "{d}", .{asked - asked_before});
}

// ---- in-process: the memory search, the gate, the log ----

/// Words of personal notes, and below them names (places, people,
/// projects) made up as `w0001`..., so the vocabulary has a long tail.
const common_words = [_][]const u8{
    "the",      "a",         "to",        "and",      "of",       "in",       "for",      "on",       "with",     "at",
    "prefers",  "likes",     "dislikes",  "wants",    "asked",    "booked",   "paid",     "owes",     "called",   "visited",
    "meeting",  "dentist",   "doctor",    "school",   "office",   "train",    "flight",   "hotel",    "car",      "bike",
    "invoice",  "bank",      "rent",      "tax",      "insurance", "salary",  "budget",   "receipt",  "order",    "delivery",
    "monday",   "tuesday",   "wednesday", "thursday", "friday",   "saturday", "sunday",   "morning",  "evening",  "night",
    "january",  "february",  "march",     "april",    "may",      "june",     "july",     "august",   "september", "october",
    "november", "december",  "birthday",  "holiday",  "trip",     "weekend",  "summer",   "winter",   "spring",   "autumn",
    "tea",      "coffee",    "wine",      "dinner",   "lunch",    "breakfast", "restaurant", "recipe", "allergy",  "vegetarian",
    "mother",   "father",    "sister",    "brother",  "wife",     "husband",  "son",      "daughter", "friend",   "neighbour",
    "project",  "deadline",  "report",    "review",   "release",  "server",   "laptop",   "phone",    "password", "account",
    "garden",   "kitchen",   "heating",   "boiler",   "window",   "door",     "garage",   "roof",     "plumber",  "electrician",
    "gym",      "running",   "swimming",  "yoga",     "tennis",   "football", "concert",  "cinema",   "book",     "podcast",
    "kayak",    "fjords",    "cabin",     "beach",    "mountain", "lake",     "city",     "village",  "airport",  "station",
    "renew",    "cancel",    "remind",    "check",    "send",     "buy",      "sell",     "fix",      "clean",    "plan",
    "every",    "before",    "after",     "next",     "last",     "always",   "never",    "usually",  "weekly",   "monthly",
    "blue",     "green",     "red",       "quiet",    "early",    "late",     "cheap",    "expensive", "new",     "old",
    "window seat", "aisle",  "passport",  "visa",     "ticket",   "parking",  "charger",  "battery",  "subscription", "newsletter",
    "pharmacy", "medicine",  "appointment", "vaccine", "prescription", "glasses", "shoes",  "jacket",   "umbrella", "suitcase",
};

const names_count = 3000;

/// A word at a skewed rank: a few are common, most are rare (Zipf-like).
fn pickWord(r: std.Random, buf: *[16]u8) []const u8 {
    const total = common_words.len + names_count;
    const u = r.float(f64);
    const rank: usize = @min(total - 1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(total)) * u * u * u)));
    if (rank < common_words.len) return common_words[rank];
    return std.fmt.bufPrint(buf, "w{d:0>4}", .{rank - common_words.len}) catch "w";
}

fn sentence(a: Allocator, r: std.Random, min: usize, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = r.intRangeLessThan(usize, min, max + 1);
    for (0..n) |i| {
        var wb: [16]u8 = undefined;
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, pickWord(r, &wb));
    }
    return out.items;
}

fn recallCmd(io: Io, gpa: Allocator, dir: []const u8, n: usize, runs: usize) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mdir = try std.fmt.allocPrint(arena, "{s}/memory-{d}", .{ dir, n });
    Io.Dir.cwd().deleteTree(io, mdir) catch {};
    try Io.Dir.cwd().createDirPath(io, mdir);
    var prng: std.Random.DefaultPrng = .init(0x5eed_0000 + n);
    const r = prng.random();
    // items as harness writes them (memory.zig, Store.save): an hour apart
    const last_s: i64 = 1_796_000_000;
    var bytes: usize = 0;
    for (0..n) |i| {
        const body = try sentence(arena, r, 8, 24);
        bytes += body.len;
        const when = last_s - @as(i64, @intCast(n - i)) * 3600;
        var tb: [20]u8 = undefined;
        const iso = util.isoTime(&tb, when);
        const id = try std.fmt.allocPrint(arena, "20260101-{d:0>5}", .{i + 1});
        const text = try std.fmt.allocPrint(arena, "id: {s}\ncreated: {s}\ntouched: {s}\n---\n{s}\n", .{ id, iso, iso, body });
        const path = try std.fmt.allocPrint(arena, "{s}/{s}.md", .{ mdir, id });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    }
    var ib: [64]u8 = undefined;
    info(io, try std.fmt.bufPrint(&ib, "recall_{d}_item_bytes_avg", .{n}), "{d}", .{bytes / n});
    // the queries: 3 to 6 words, drawn as the items' words are
    var queries: [20][]const u8 = undefined;
    for (&queries) |*q| q.* = try sentence(arena, r, 3, 6);
    const index_path = try std.fmt.allocPrint(arena, "{s}/index.txt", .{mdir});
    var label: [64]u8 = undefined;
    var found_total: usize = 0;
    var searches: usize = 0;
    for (0..runs) |_| {
        const l0 = now(io);
        var s = try memory.Store.load(gpa, io, mdir);
        defer s.deinit();
        const l1 = now(io);
        if (s.items.items.len != n) return error.ItemsNotLoaded;
        sample(io, try std.fmt.bufPrint(&label, "memory_load_{d}", .{n}), "ms", ms(l0, l1));
        // the index made again (no index.txt), as after a change
        Io.Dir.cwd().deleteFile(io, index_path) catch {};
        var qa: std.heap.ArenaAllocator = .init(gpa);
        defer qa.deinit();
        const b0 = now(io);
        _ = try recall.search(qa.allocator(), &s, queries[0], null);
        const b1 = now(io);
        sample(io, try std.fmt.bufPrint(&label, "recall_search_{d}_index_rebuilt", .{n}), "ms", ms(b0, b1));
        for (queries) |q| {
            _ = qa.reset(.retain_capacity);
            const q0 = now(io);
            const found = try recall.search(qa.allocator(), &s, q, null);
            const q1 = now(io);
            found_total += found.len;
            searches += 1;
            sample(io, try std.fmt.bufPrint(&label, "recall_search_{d}", .{n}), "ms", ms(q0, q1));
        }
    }
    info(io, try std.fmt.bufPrint(&label, "recall_{d}_found_avg", .{n}), "{d:.2}", .{@as(f64, @floatFromInt(found_total)) / @as(f64, @floatFromInt(searches))});
}

/// A rules file such as an owner with a few habits and the butler's home
/// lines would have (docs/gate.md, examples/butler/rules).
const bench_rules =
    \\# commands this owner runs often
    \\allow shell git status
    \\allow shell git diff *
    \\allow shell git log *
    \\allow shell ls *
    \\ask shell git push *
    \\deny shell rm -rf *
    \\deny shell sudo *
    \\allow fetch https://docs.example.com/*
    \\allow read_file ~/Downloads/*
    \\allow mcp home/home_state *
    \\allow mcp home/home_wait *
    \\allow mcp calendar/cal_agenda *
    \\allow mcp calendar/cal_free *
    \\[owner]
    \\allow mcp home/home_set *
    \\[all]
    \\[workflow:morning]
    \\allow mcp slack/search_messages *
    \\allow mcp github/list_notifications *
    \\[all]
    \\
;

const Call = struct { tool: gate_mod.Tool, arg: []const u8, ctx: gate_mod.Ctx = .{}, want: rules.Action };

const bench_calls = [_]Call{
    .{ .tool = .shell, .arg = "git status", .want = .allow },
    .{ .tool = .shell, .arg = "git push origin main", .want = .ask },
    .{ .tool = .shell, .arg = "rm -rf build", .want = .deny },
    .{ .tool = .shell, .arg = "make test", .want = .ask },
    .{ .tool = .fetch, .arg = "https://docs.example.com/guide/start", .want = .allow },
    .{ .tool = .fetch, .arg = "https://news.example.org/today", .ctx = .{ .outside = true }, .want = .ask },
    .{ .tool = .read_file, .arg = "notes/todo.md", .want = .allow },
    .{ .tool = .write_file, .arg = "notes/today.md", .want = .allow },
    .{ .tool = .mcp, .arg = "home/home_state {}", .want = .allow },
    .{ .tool = .mcp, .arg = "slack/post_message {\"text\":\"hi\"}", .want = .ask },
    .{ .tool = .remember, .arg = "Prefers a window seat on trains", .want = .allow },
    .{ .tool = .search, .arg = "zig 0.17 release notes", .want = .allow },
};

fn gateCmd(io: Io, gpa: Allocator, runs: usize) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // a workspace of its own, as harness's data folder has
    var tmp_buf: [64]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "harness-bench-gate-{d}", .{util.nowSeconds(io)});
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(arena, "{s}/ws/notes", .{tmp}));
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/ws/notes/todo.md", .{tmp}), .data = "- milk\n" });
    const ws = try Io.Dir.cwd().realPathFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/ws", .{tmp}), arena);
    var grants: gate_mod.Grants = .init(gpa);
    defer grants.deinit();
    const g: gate_mod.Gate = .{ .io = io, .rules = try rules.parse(arena, bench_rules), .grants = &grants, .workspace = ws };
    const now_s = util.nowSeconds(io);
    var da: std.heap.ArenaAllocator = .init(gpa);
    defer da.deinit();
    // each call decided as the bench expects, or the numbers mean nothing
    for (bench_calls) |c| {
        const d = g.decide(da.allocator(), c.tool, c.arg, now_s, c.ctx);
        if (d.action != c.want) {
            say(io, "gate: {s} {s}: {s}, expected {s}\n", .{ @tagName(c.tool), c.arg, @tagName(d.action), @tagName(c.want) });
            return error.UnexpectedDecision;
        }
    }
    info(io, "gate_rules_lines", "{d}", .{(try rules.parse(arena, bench_rules)).len});
    info(io, "gate_calls_in_mix", "{d}", .{bench_calls.len});
    const rounds = 2000;
    for (0..runs) |_| {
        const t0 = now(io);
        for (0..rounds) |_| for (bench_calls) |c| {
            _ = g.decide(da.allocator(), c.tool, c.arg, now_s, c.ctx);
            _ = da.reset(.retain_capacity);
        };
        const t1 = now(io);
        const per = @as(f64, @floatFromInt(t1 - t0)) / (rounds * bench_calls.len);
        sample(io, "gate_decision", "us", per / std.time.ns_per_us);
    }
}

fn logCmd(io: Io, gpa: Allocator, dir: []const u8, n: usize, runs: usize) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(arena, "{s}/actions.jsonl", .{dir});
    var label: [64]u8 = undefined;
    for (0..runs) |_| {
        Io.Dir.cwd().deleteFile(io, path) catch {};
        var l = try log_mod.Log.open(gpa, io, path);
        // a stored key is masked in every line, as in harness
        try l.setSecrets(&.{.{ .name = "omnigate", .value = "og-bench-stand-in-key-1" }});
        const t0 = now(io);
        var written: usize = 0;
        var k: usize = 0;
        // the lines of a turn with one tool call, as `harness chat` writes them
        while (written < n) : (k += 1) {
            var mb: [64]u8 = undefined;
            const msg = try std.fmt.bufPrint(&mb, "bench message {d}", .{k});
            const tag: log_mod.Tag = .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "terminal" };
            const rid = try l.writeRun(.turn, false, tag, .{ .text = msg });
            written += 1;
            const in_run: log_mod.Tag = .{ .rid = rid, .run = "chat", .agent = "main", .conversation = "terminal" };
            if (written < n) {
                _ = try l.writeRun(.model, false, in_run, .{ .result = "ok", .provider = "omnigate", .stop_reason = "tool_use", .input_tokens = 10240, .output_tokens = 85 });
                written += 1;
            }
            if (written < n) {
                _ = try l.writeRun(.gate, false, in_run, .{ .tool = "read_file", .decision = "allow", .why = "default for this tool", .arg = "notes/todo.md" });
                written += 1;
            }
            if (written < n) {
                _ = try l.writeRun(.tool, false, in_run, .{ .tool = "read_file", .arg = "notes/todo.md", .is_error = false, .output = "- milk\n- call the plumber about the boiler\n", .bytes = 43 });
                written += 1;
            }
            if (written < n) {
                _ = try l.writeRun(.turn, false, in_run, .{ .answer = msg, .steps = 2, .dropped_turns = 0 });
                written += 1;
            }
            if (written < n) {
                _ = try l.writeRun(.send, false, in_run, .{ .to = "terminal", .event = "sent", .bytes = msg.len, .text = msg });
                written += 1;
            }
        }
        const t1 = now(io);
        l.close();
        const secs = @as(f64, @floatFromInt(t1 - t0)) / std.time.ns_per_s;
        sample(io, "log_append", "lines/s", @as(f64, @floatFromInt(n)) / secs);
        const v0 = now(io);
        const v = try log_mod.verify(io, path);
        const v1 = now(io);
        if (v.broken_at != null or v.lines != n) return error.ChainNotWhole;
        sample(io, try std.fmt.bufPrint(&label, "log_verify_{d}_in_process", .{n}), "ms", ms(v0, v1));
    }
    const st = try Io.Dir.cwd().statFile(io, path, .{});
    info(io, try std.fmt.bufPrint(&label, "log_{d}_bytes", .{n}), "{d}", .{st.size});
}
