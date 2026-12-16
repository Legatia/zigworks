//! The command lines deskmcp runs for each backend, and the seam that runs
//! them. headdesk's words are the common language:
//!
//!   headdesk  headdesk CMD NAME ARGS...
//!   vm        limactl shell --workdir / VM -- headdesk CMD NAME ARGS...
//!   mac       headsight CMD ARGS...   (acting commands as `act CMD`)
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");

/// What a command did. `code` is its exit code; `failed` says why it did
/// not run to an end (not found, too slow), and then `code` is 255.
pub const Ran = struct {
    code: u8,
    out: []const u8 = "",
    err: []const u8 = "",
    failed: ?[]const u8 = null,

    pub fn ok(r: Ran) bool {
        return r.failed == null and r.code == 0;
    }

    /// What went wrong, in the program's own words, without its name in
    /// front: stderr, else stdout.
    pub fn why(r: Ran) []const u8 {
        if (r.failed) |f| return f;
        var t = std.mem.trim(u8, r.err, " \r\n\t");
        if (t.len == 0) t = std.mem.trim(u8, r.out, " \r\n\t");
        for ([_][]const u8{ "headdesk: ", "headsight: " }) |p| {
            if (std.mem.startsWith(u8, t, p)) t = t[p.len..];
        }
        if (t.len > 1500) t = t[0..1500];
        return if (t.len == 0) "it gave no reason" else t;
    }
};

/// Runs a command line. The real one starts a process; tests have their own.
pub const Runner = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, a: Allocator, words: []const []const u8, timeout_ms: u32) Allocator.Error!Ran,

    pub fn run(r: Runner, a: Allocator, words: []const []const u8, timeout_ms: u32) Allocator.Error!Ran {
        return r.runFn(r.ctx, a, words, timeout_ms);
    }
};

/// What the guard says when asked: the owner's own key or click since the
/// last time (`touched`, once), Esc twice within a second (`stop`, once),
/// that a password field has the keyboard so that no key is heard now
/// (`deaf`, for as long as it is so), or that it listens no more (`gone`).
pub const Signal = enum { none, touched, deaf, stop, gone };

/// What listens to the owner's keyboard and mouse during a live session
/// (headsight guard). Tests have their own.
pub const Guard = struct {
    ctx: *anyopaque,
    /// Starts listening with the command line `words` (the desktop's
    /// `headsight guard`). Null when it does; else why it can't.
    startFn: *const fn (ctx: *anyopaque, a: Allocator, words: []const []const u8) Allocator.Error!?[]const u8,
    /// The strongest thing to say now: stop, gone, deaf, touched.
    pollFn: *const fn (ctx: *anyopaque) Signal,
    endFn: *const fn (ctx: *anyopaque) void,

    pub fn start(g: Guard, a: Allocator, words: []const []const u8) Allocator.Error!?[]const u8 {
        return g.startFn(g.ctx, a, words);
    }
    pub fn poll(g: Guard) Signal {
        return g.pollFn(g.ctx);
    }
    pub fn end(g: Guard) void {
        g.endFn(g.ctx);
    }
};

/// A picture is at most this many bytes.
pub const max_bytes = 16 << 20;

pub const Process = struct {
    io: Io,

    pub fn runner(p: *Process) Runner {
        return .{ .ctx = p, .runFn = runFn };
    }

    fn runFn(ctx: *anyopaque, a: Allocator, words: []const []const u8, timeout_ms: u32) Allocator.Error!Ran {
        const p: *Process = @ptrCast(@alignCast(ctx));
        const r = std.process.run(a, p.io, .{
            .argv = words,
            .stdout_limit = .limited(max_bytes),
            .stderr_limit = .limited(256 << 10),
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Timeout => .{ .code = 255, .failed = try std.fmt.allocPrint(a, "it did not answer within {d} s and was stopped", .{timeout_ms / 1000}) },
            error.StreamTooLong => .{ .code = 255, .failed = "it wrote more than 16 MB" },
            error.FileNotFound => .{ .code = 255, .failed = try std.fmt.allocPrint(a, "the program {s} is not there", .{std.fs.path.basename(words[0])}) },
            else => .{ .code = 255, .failed = try std.fmt.allocPrint(a, "{s} could not be run ({s})", .{ std.fs.path.basename(words[0]), @errorName(e) }) },
        };
        return switch (r.term) {
            .exited => |c| .{ .code = c, .out = r.stdout, .err = r.stderr },
            else => .{ .code = 255, .out = r.stdout, .err = r.stderr, .failed = "it was ended by a signal" },
        };
    }
};

/// The real guard: `headsight guard`, started with a live session and read
/// a line at a time by a thread of its own. Its standard input is a pipe
/// that closes when the session ends or deskmcp dies, and then it ends.
pub const Listener = struct {
    io: Io,
    child: ?std.process.Child = null,
    out: ?Io.File = null,
    in: ?Io.File = null,
    reader: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    touched: std.atomic.Value(bool) = .init(false),
    deaf: std.atomic.Value(bool) = .init(false),
    gone: std.atomic.Value(bool) = .init(false),

    /// headsight says ready at once; a slow machine gets this long.
    const ready_ms = 5000;

    pub fn guard(l: *Listener) Guard {
        return .{ .ctx = l, .startFn = startFn, .pollFn = pollFn, .endFn = endFn };
    }

    /// What one line of `headsight guard` means here.
    fn take(l: *Listener, line: []const u8) void {
        const eq = std.mem.eql;
        if (eq(u8, line, "ready")) l.ready.store(true, .release);
        if (eq(u8, line, "stop")) l.stop.store(true, .release);
        if (std.mem.startsWith(u8, line, "touched")) l.touched.store(true, .release);
        if (eq(u8, line, "deaf")) l.deaf.store(true, .release);
        if (eq(u8, line, "hearing")) l.deaf.store(false, .release);
        if (eq(u8, line, "lost")) l.gone.store(true, .release);
    }

    fn read(l: *Listener, out: Io.File) void {
        var chunk: [256]u8 = undefined;
        var line: [64]u8 = undefined;
        var n: usize = 0;
        while (true) {
            const got = out.readStreaming(l.io, &.{&chunk}) catch break;
            if (got == 0) break;
            for (chunk[0..got]) |c| {
                if (c == '\n') {
                    l.take(std.mem.trim(u8, line[0..@min(n, line.len)], " \r"));
                    n = 0;
                } else {
                    if (n < line.len) line[n] = c;
                    n += 1;
                }
            }
        }
        l.gone.store(true, .release);
    }

    fn startFn(ctx: *anyopaque, a: Allocator, words: []const []const u8) Allocator.Error!?[]const u8 {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        if (builtin.os.tag == .windows) return "a live session is on a Mac's own screen";
        l.end();
        for ([_]*std.atomic.Value(bool){ &l.ready, &l.stop, &l.touched, &l.deaf, &l.gone }) |f| f.store(false, .release);
        const prog = std.fs.path.basename(words[0]);
        var child = std.process.spawn(l.io, .{ .argv = words, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .pgid = 0 }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => try std.fmt.allocPrint(a, "the program {s} is not there", .{prog}),
            else => try std.fmt.allocPrint(a, "{s} could not be run ({s})", .{ prog, @errorName(e) }),
        };
        // the pipes are ours: `wait` must not close them under the reader
        l.in = child.stdin;
        l.out = child.stdout;
        const err = child.stderr;
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        l.child = child;
        l.reader = std.Thread.spawn(.{}, read, .{ l, l.out.? }) catch null;
        var why: ?[]const u8 = null;
        if (l.reader == null) {
            why = "no thread to read the guard with";
        } else {
            var waited: u32 = 0;
            while (!l.ready.load(.acquire) and !l.gone.load(.acquire) and waited < ready_ms) : (waited += 10) l.io.sleep(.fromMilliseconds(10), .awake) catch break;
            if (!l.ready.load(.acquire)) why = if (l.gone.load(.acquire)) "" else try std.fmt.allocPrint(a, "{s} guard did not say ready within {d} s", .{ prog, ready_ms / 1000 });
        }
        if (why) |w| {
            // ended, so that what it wrote can be read to its end
            l.end();
            var said: []const u8 = w;
            if (w.len == 0) {
                var buf: [1500]u8 = undefined;
                var n: usize = 0;
                if (err) |f| while (n < buf.len) {
                    const got = f.readStreaming(l.io, &.{buf[n..]}) catch break;
                    if (got == 0) break;
                    n += got;
                };
                said = (Ran{ .code = 1, .err = try a.dupe(u8, buf[0..n]) }).why();
                if (std.mem.eql(u8, said, "it gave no reason")) said = try std.fmt.allocPrint(a, "{s} guard ended before it said ready, and gave no reason (a headsight older than the guard?)", .{prog});
            }
            if (err) |f| f.close(l.io);
            return said;
        }
        // from here nothing reads what it writes to stderr, and nothing is written there
        if (err) |f| f.close(l.io);
        return null;
    }

    fn pollFn(ctx: *anyopaque) Signal {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        if (l.stop.swap(false, .acq_rel)) return .stop;
        if (l.child == null or l.gone.load(.acquire)) return .gone;
        if (l.deaf.load(.acquire)) return .deaf;
        if (l.touched.swap(false, .acq_rel)) return .touched;
        return .none;
    }

    fn endFn(ctx: *anyopaque) void {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        l.end();
    }

    /// Ends the guard: its input closes and it goes; one that does not
    /// within a second is killed, with whatever it started.
    pub fn end(l: *Listener) void {
        var child = l.child orelse return;
        l.child = null;
        if (l.in) |f| f.close(l.io);
        l.in = null;
        var waited: u32 = 0;
        while (l.reader != null and !l.gone.load(.acquire) and waited < 1000) : (waited += 10) l.io.sleep(.fromMilliseconds(10), .awake) catch break;
        if (builtin.os.tag != .windows) {
            if (child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        }
        _ = child.wait(l.io) catch {};
        if (l.reader) |t| t.join();
        l.reader = null;
        if (l.out) |f| f.close(l.io);
        l.out = null;
    }
};

/// headdesk's commands that headsight has under `act`.
fn isAct(cmd: []const u8) bool {
    for ([_][]const u8{ "click", "move", "scroll", "key", "type", "press", "fill", "focus" }) |c| if (std.mem.eql(u8, c, cmd)) return true;
    return false;
}

/// The words before headdesk's own: `limactl shell ... --` for a VM.
fn prefix(a: Allocator, cfg: *const config.Config, d: *const config.Desk, out: *std.ArrayList([]const u8)) !void {
    if (d.backend != .vm) return;
    try out.appendSlice(a, &.{ if (cfg.limactl.len > 0) cfg.limactl else "limactl", "shell", "--workdir", "/", d.vm, "--" });
}

/// `CMD` on desktop `d`, with `rest` after the desktop's name.
pub fn argv(a: Allocator, cfg: *const config.Config, d: *const config.Desk, cmd: []const u8, rest: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try prefix(a, cfg, d, &out);
    try out.append(a, d.prog());
    if (d.backend == .mac) {
        if (isAct(cmd)) try out.append(a, "act");
        try out.append(a, cmd);
    } else try out.appendSlice(a, &.{ cmd, d.name });
    try out.appendSlice(a, rest);
    return out.items;
}

/// `headdesk box SUB BOX` (headdesk and vm only).
pub fn boxArgv(a: Allocator, cfg: *const config.Config, d: *const config.Desk, sub: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try prefix(a, cfg, d, &out);
    try out.appendSlice(a, &.{ d.prog(), "box", sub, d.boxName() });
    return out.items;
}

/// A command with no desktop: `headdesk check`, `headsight check`, `version`.
pub fn plainArgv(a: Allocator, cfg: *const config.Config, d: *const config.Desk, cmd: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try prefix(a, cfg, d, &out);
    try out.appendSlice(a, &.{ d.prog(), cmd });
    return out.items;
}

/// `headdesk start NAME ...`: frozen, in a box, under dbus-run-session, as
/// the file says.
pub fn startArgv(a: Allocator, cfg: *const config.Config, d: *const config.Desk) ![]const []const u8 {
    var rest: std.ArrayList([]const u8) = .empty;
    try rest.appendSlice(a, &.{ "--size", try std.fmt.allocPrint(a, "{d}x{d}", .{ d.width, d.height }) });
    if (d.frozen) try rest.append(a, "--frozen");
    if (d.sandbox) {
        try rest.appendSlice(a, &.{ "--sandbox", "--box", d.boxName() });
        if (!d.network) try rest.append(a, "--no-network");
    }
    try rest.append(a, "--");
    if (d.names) try rest.appendSlice(a, &.{ "dbus-run-session", "--" });
    try rest.appendSlice(a, d.app);
    return argv(a, cfg, d, "start", rest.items);
}

/// The script that takes a picture inside the VM and writes it to
/// standard output: $1 headdesk, $2 the desktop, $3 the window or "".
pub const vm_shot_script =
    \\p=$(mktemp /tmp/deskmcp-shot.XXXXXX) || exit 2
    \\if [ -n "$3" ]; then "$1" shot "$2" "$p" --window "$3" >/dev/null; else "$1" shot "$2" "$p" >/dev/null; fi
    \\r=$?
    \\[ $r -eq 0 ] && cat "$p"
    \\rm -f "$p"
    \\exit $r
;

/// A picture of the desktop (or of one window), written to `file`, or for
/// a VM to standard output (`file` unused).
pub fn shotArgv(a: Allocator, cfg: *const config.Config, d: *const config.Desk, window: ?u32, file: []const u8) ![]const []const u8 {
    const w: []const u8 = if (window) |n| try std.fmt.allocPrint(a, "{d}", .{n}) else "";
    if (d.backend == .vm) {
        var out: std.ArrayList([]const u8) = .empty;
        try prefix(a, cfg, d, &out);
        try out.appendSlice(a, &.{ "sh", "-c", vm_shot_script, "deskmcp", d.prog(), d.name, w });
        return out.items;
    }
    if (window != null) return argv(a, cfg, d, "shot", &.{ file, "--window", w });
    return argv(a, cfg, d, "shot", &.{file});
}

const testing = std.testing;

test "each_backend_says_the_same_words_its_own_way" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dg: config.Diag = .{};
    const cfg = try config.parse(a, config.example, &dg);
    const gtk = cfg.desk("gtk").?;
    const work = cfg.desk("work").?;
    const mine = cfg.desk("mine").?;
    const j = struct {
        fn f(al: Allocator, v: []const []const u8) ![]const u8 {
            return std.mem.join(al, " ", v);
        }
    }.f;
    try testing.expectEqualStrings("headdesk click gtk 10 20", try j(a, try argv(a, &cfg, gtk, "click", &.{ "10", "20" })));
    try testing.expectEqualStrings("limactl shell --workdir / zigtest -- /opt/headdesk/bin/headdesk find work OK --role button", try j(a, try argv(a, &cfg, work, "find", &.{ "OK", "--role", "button" })));
    try testing.expectEqualStrings("headsight act click --name OK", try j(a, try argv(a, &cfg, mine, "click", &.{ "--name", "OK" })));
    try testing.expectEqualStrings("headsight tree --max 1500", try j(a, try argv(a, &cfg, mine, "tree", &.{ "--max", "1500" })));
    try testing.expectEqualStrings("headsight hash", try j(a, try argv(a, &cfg, mine, "hash", &.{})));
    try testing.expectEqualStrings("headdesk box diff gtk", try j(a, try boxArgv(a, &cfg, gtk, "diff")));
    try testing.expectEqualStrings("headdesk start gtk --size 1024x700 --frozen --sandbox --box gtk -- dbus-run-session -- env GSK_RENDERER=cairo gtk4-widget-factory", try j(a, try startArgv(a, &cfg, gtk)));
    try testing.expectEqualStrings("limactl shell --workdir / zigtest -- /opt/headdesk/bin/headdesk start work --size 1280x800 --frozen --sandbox --box work --no-network -- dbus-run-session -- xterm", try j(a, try startArgv(a, &cfg, work)));
    try testing.expectEqualStrings("headdesk shot gtk /d/f.png --window 2", try j(a, try shotArgv(a, &cfg, gtk, 2, "/d/f.png")));
    try testing.expectEqualStrings("headsight shot /d/f.png", try j(a, try shotArgv(a, &cfg, mine, null, "/d/f.png")));
    const vm = try shotArgv(a, &cfg, work, null, "");
    try testing.expectEqualStrings("sh", vm[6]);
    try testing.expectEqualStrings("work", vm[vm.len - 2]);
    try testing.expectEqualStrings("", vm[vm.len - 1]);
}

test "a_failure_is_said_in_the_program's_own_words" {
    try testing.expectEqualStrings("no desktop named x (see `headdesk list`)", (Ran{ .code = 4, .err = "headdesk: no desktop named x (see `headdesk list`)\n" }).why());
    try testing.expectEqualStrings("nothing is called that", (Ran{ .code = 1, .out = "nothing is called that\n" }).why());
    try testing.expectEqualStrings("too slow", (Ran{ .code = 255, .failed = "too slow" }).why());
    try testing.expect((Ran{ .code = 0 }).ok());
}

test "the_guards_lines_are_taken_one_by_one_and_an_unknown_one_means_nothing" {
    var l: Listener = .{ .io = undefined };
    for ([_][]const u8{ "", "ready", "touched key", "typed hunter2", "deaf" }) |line| l.take(line);
    try testing.expect(l.ready.load(.acquire) and l.touched.load(.acquire) and l.deaf.load(.acquire));
    try testing.expect(!l.stop.load(.acquire) and !l.gone.load(.acquire));
    l.take("hearing");
    try testing.expect(!l.deaf.load(.acquire));
    l.take("touched mouse");
    l.take("stop");
    try testing.expect(l.stop.load(.acquire));
    l.take("lost");
    try testing.expect(l.gone.load(.acquire));
    // nothing was started, so nothing listens: that is said as gone, after a stop that was heard
    try testing.expectEqual(Signal.stop, l.guard().poll());
    try testing.expectEqual(Signal.gone, l.guard().poll());
}
