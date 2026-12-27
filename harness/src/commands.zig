//! The commands of runs, noted on disk while they go (`state/commands/`,
//! a file each). Harness ends a run's command with the run; killed itself
//! (a crash, SIGKILL) it can't, and on Linux and macOS the command goes on.
//! The next harness finds it here, says so, and ends it when the owner
//! sends /stop, never by itself.
//!
//! A process number is used again once its process is gone. So a note has
//! when the process started and in which boot, and nothing is signalled
//! unless both are as written, looked up right before. A command whose
//! process can't be told for sure (the system doesn't say, or only
//! processes it started are left) may still be going: that is said, and it
//! is left alone. So is one that harness itself was started from (a run
//! that restarted harness): its signals would reach harness too.
//!
//! On Windows a command is in a job that ends with harness (proc.zig), so
//! nothing is noted there.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;
const posix = std.posix;

/// As much of a command as its note keeps.
const text_max = 400;

/// What the system says of a process number now.
pub const Seen = union(enum) {
    /// No process has it (one that ended and waits to be read counts as
    /// none).
    none,
    here: Process,
    /// Not to be told: the system doesn't say, or not to this user.
    unknown,

    pub const Process = struct {
        /// When it started, as the system counts.
        start: []const u8,
        /// Its process group.
        group: i64,
    };
};

/// Of which run a command is, and its words ("": not to be shown).
pub const Of = struct { run: u64 = 0, conversation: []const u8 = "", text: []const u8 = "" };

/// A command that outlived the harness that started it.
pub const Left = struct {
    run: u64,
    conversation: []const u8,
    /// Its words, secrets masked; "": it ran in private.
    text: []const u8,
    /// Its process is the one that was started. False: it may still be
    /// going, and is never signalled.
    sure: bool,
    /// This harness was started from it, and it is never signalled.
    own: bool = false,
    pid: i64,
    start: []const u8,
    boot: []const u8,
    file: []const u8,

    /// "command `sleep 25; ...`", or "command" where its words aren't shown.
    pub fn named(l: Left, a: std.mem.Allocator, show: bool) ![]const u8 {
        const max = 60;
        var words: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeAny(u8, l.text, " \t\r\n");
        while (it.next()) |w| {
            if (words.items.len > 0) try words.append(a, ' ');
            try words.appendSlice(a, w);
        }
        if (!show or words.items.len == 0) return "command";
        // (a backtick would end the words' own)
        const tick = std.mem.indexOfScalar(u8, words.items, '`') orelse words.items.len;
        const short = std.mem.trimEnd(u8, util.cut(words.items[0..tick], max), " ");
        if (short.len == 0) return "command";
        return std.fmt.allocPrint(a, "command `{s}{s}`", .{ short, if (short.len < words.items.len) "..." else "" });
    }
};

/// What `/stop` came to: a command's processes are gone, still there
/// though ended (what it runs as another user), or left alone: not to be
/// told apart from another's, or what this harness was started from.
pub const Ended = struct { left: Left, how: enum { ended, stays, unsure, own } };

/// Of a command that is `own`.
pub const leaves_it = "This harness was started from it, so /stop leaves it.";

pub const Store = struct {
    io: Io,
    /// "": nothing is noted.
    dir: []const u8 = "",
    mutex: Io.Mutex = .init,

    const Name = struct { buf: [96]u8 = undefined, len: usize = 0 };

    /// Notes a command just started, which leads process group `pid`; what
    /// `over` takes. Null: not noted (it ended already, or the note can't
    /// be written: the command runs all the same).
    pub fn began(s: *Store, a: std.mem.Allocator, pid: i64, of: Of) ?Name {
        if (is_windows or s.dir.len == 0) return null;
        const me = pidNumber();
        const is = look(s.io, a, pid);
        if (is == .none) return null;
        return s.note(a, .{
            .run = of.run,
            .conversation = of.conversation,
            .text = util.cut(of.text, text_max),
            .pid = pid,
            .start = if (is == .here) is.here.start else "",
            .boot = bootOf(s.io, a),
            .harness = me,
            .harness_start = startOf(look(s.io, a, me)),
        }) catch null;
    }

    /// Its processes are ended.
    pub fn over(s: *Store, name: ?Name) void {
        const n = name orelse return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ s.dir, std.fs.path.sep, n.buf[0..n.len] }) catch return;
        Io.Dir.cwd().deleteFile(s.io, p) catch {};
    }

    pub const Note = struct {
        run: u64 = 0,
        conversation: []const u8 = "",
        text: []const u8 = "",
        pid: i64,
        start: []const u8 = "",
        boot: []const u8 = "",
        /// The harness that started it.
        harness: i64,
        harness_start: []const u8 = "",
    };

    pub fn note(s: *Store, a: std.mem.Allocator, n: Note) !Name {
        var name: Name = .{};
        // (the start too: a number is used again)
        name.len = (try std.fmt.bufPrint(&name.buf, "{d}-{s}.json", .{ n.pid, n.start })).len;
        for (name.buf[0..name.len]) |*ch| switch (ch.*) {
            '0'...'9', 'a'...'z', '-', '.' => {},
            else => ch.* = '-',
        };
        const text = try std.json.Stringify.valueAlloc(a, n, .{});
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try Io.Dir.cwd().createDirPath(s.io, s.dir);
        try util.writeReplace(s.io, try std.fs.path.join(a, &.{ s.dir, name.buf[0..name.len] }), text);
        return name;
    }

    /// The commands an earlier harness left that go on, or may; the notes
    /// of those that are over go. Nothing is signalled.
    pub fn going(s: *Store, a: std.mem.Allocator) []const Left {
        if (is_windows or s.dir.len == 0) return &.{};
        return s.read(a) catch &.{};
    }

    fn read(s: *Store, a: std.mem.Allocator) ![]const Left {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var d = Io.Dir.cwd().openDir(s.io, s.dir, .{ .iterate = true }) catch return &.{};
        defer d.close(s.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (std.mem.endsWith(u8, e.name, ".json")) try names.append(a, try a.dupe(u8, e.name)) else s.half(d, e.name);
        }
        if (names.items.len == 0) return &.{};
        const boot = bootOf(s.io, a);
        var out: std.ArrayList(Left) = .empty;
        for (names.items) |name| {
            const text = d.readFileAlloc(s.io, name, a, .limited(16 << 10)) catch continue;
            const n = std.json.parseFromSliceLeaky(Note, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
                d.deleteFile(s.io, name) catch {};
                continue;
            };
            if (s.harnessThere(a, n)) continue;
            const is = stateOf(s.io, a, self(), n.pid, n.start, n.boot, boot);
            switch (is) {
                .same, .own, .maybe => {},
                .gone => {
                    d.deleteFile(s.io, name) catch {};
                    continue;
                },
            }
            const own = is == .own or (is == .maybe and startedFrom(s.io, self(), n.pid) == .yes);
            try out.append(a, .{ .run = n.run, .conversation = n.conversation, .text = n.text, .sure = is != .maybe, .own = own, .pid = n.pid, .start = n.start, .boot = n.boot, .file = name });
        }
        std.mem.sort(Left, out.items, {}, struct {
            fn lt(_: void, x: Left, y: Left) bool {
                return if (x.run == y.run) x.pid < y.pid else x.run < y.run;
            }
        }.lt);
        return out.items;
    }

    /// A note a kill cut short stands beside the others under another name.
    /// (One of the last minute may be another harness' at work.)
    fn half(s: *Store, d: Io.Dir, name: []const u8) void {
        if (std.mem.indexOf(u8, name, ".json.tmp-") == null) return;
        const st = d.statFile(s.io, name, .{}) catch return;
        if (Io.Clock.real.now(s.io).nanoseconds - st.mtime.nanoseconds > 60 * std.time.ns_per_s) d.deleteFile(s.io, name) catch {};
    }

    /// Whether the harness that started it still runs: this one, or one
    /// beside it. It ends its commands itself.
    fn harnessThere(s: *Store, a: std.mem.Allocator, n: Note) bool {
        return switch (look(s.io, a, n.harness)) {
            .none => false,
            .here => |p| std.mem.eql(u8, p.start, n.harness_start),
            .unknown => n.harness_start.len == 0,
        };
    }

    /// Ends the commands an earlier harness left, each with its process
    /// group; those it isn't sure of, or was started from, get no signal.
    pub fn end(s: *Store, a: std.mem.Allocator) []const Ended {
        if (is_windows) return &.{};
        var out: std.ArrayList(Ended) = .empty;
        for (s.going(a)) |l| {
            const how: @FieldType(Ended, "how") = if (l.own) .own else if (!l.sure) .unsure else switch (endGroup(s.io, a, self(), l)) {
                .gone => .ended,
                .same => .stays,
                .own => .own,
                .maybe => .unsure,
            };
            if (how == .ended) {
                const p = std.fs.path.join(a, &.{ s.dir, l.file }) catch continue;
                Io.Dir.cwd().deleteFile(s.io, p) catch {};
            }
            out.append(a, .{ .left = l, .how = how }) catch break;
        }
        return out.items;
    }
};

/// `same`: its group may be signalled, and only then.
const State = enum { same, own, maybe, gone };

/// Whether the process that was started as `pid` at `start` in `boot`
/// still goes, and whether harness (process `me`) was started from it. A
/// new process never gets the number of a group that still has processes,
/// so where another process has `pid`, the command's group is gone too.
fn stateOf(io: Io, a: std.mem.Allocator, me: i64, pid: i64, start: []const u8, boot: []const u8, now_boot: []const u8) State {
    if (is_windows) return .gone;
    // (0 and 1 stand for more than one process in kill())
    const n = std.math.cast(posix.pid_t, pid) orelse return .gone;
    if (n <= 1) return .gone;
    if (boot.len > 0 and now_boot.len > 0 and !std.mem.eql(u8, boot, now_boot)) return .gone;
    const known = start.len > 0 and boot.len > 0 and now_boot.len > 0;
    switch (look(io, a, pid)) {
        .here => |p| {
            if (start.len > 0 and !std.mem.eql(u8, p.start, start)) return .gone;
            if (!known or p.group != pid) return .maybe;
            return switch (startedFrom(io, me, pid)) {
                .no => .same,
                .yes => .own,
                .unknown => .maybe,
            };
        },
        .none => return if (there(-n)) .maybe else .gone,
        .unknown => return if (there(n) or there(-n)) .maybe else .gone,
    }
}

/// Whether process `n`, or group `-n`, exists (nothing is sent to it).
fn there(n: posix.pid_t) bool {
    if (is_windows) return false;
    posix.kill(n, @fromBackingInt(@intCast(0))) catch |e| return e != error.ProcessNotFound;
    return true;
}

/// Whether process `me` was started from the command that leads group
/// `pid`: it is that command (exec), is in its group, or has a parent that
/// is, however far up. The last is harness in a session or a terminal of
/// its own that the command opened: stopped or ended, that takes harness
/// along. Under a service manager or in another terminal harness has no
/// such parent. A parent the system hides ends the search.
fn startedFrom(io: Io, me: i64, pid: i64) enum { yes, no, unknown } {
    var p = me;
    for (0..256) |up| {
        const is = kinOf(io, p) orelse return if (up == 0) .unknown else .no;
        if (p == pid or is.group == pid) return .yes;
        if (is.parent <= 1) return .no;
        p = is.parent;
    }
    return .unknown;
}

/// Ends the group of a command. Each signal goes only while its first
/// process is the one that was started. That one is stopped first: a
/// stopped process stays, and while it does nobody else gets its number,
/// so the rest of the group (one forked meanwhile too) is ended for sure.
/// What it stopped and then may not end goes on.
fn endGroup(io: Io, a: std.mem.Allocator, me: i64, l: Left) State {
    const pid = std.math.cast(posix.pid_t, l.pid) orelse return .gone;
    var stopped = false;
    for ([_]posix.SIG{ .STOP, .STOP, .KILL }) |sig| {
        const is = stateOf(io, a, me, l.pid, l.start, l.boot, bootOf(io, a));
        if (is != .same) {
            // (gone: another process may have the number)
            if (stopped and is != .gone) posix.kill(-pid, .CONT) catch {};
            return is;
        }
        posix.kill(-pid, sig) catch |e| {
            if (e == error.ProcessNotFound) return .gone;
            if (stopped) posix.kill(-pid, .CONT) catch {};
            return .same;
        };
        if (sig == .STOP) {
            stopped = true;
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
    var waited: u32 = 0;
    while (waited < 1000) : (waited += 20) {
        const is = stateOf(io, a, me, l.pid, l.start, l.boot, bootOf(io, a));
        if (is == .gone) return .gone;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return .same;
}

fn startOf(is: Seen) []const u8 {
    return if (is == .here) is.here.start else "";
}

/// The process that stands for this harness in a test; 0: its own.
pub var stand_in: i64 = 0;

fn self() i64 {
    return if (builtin.is_test and stand_in != 0) stand_in else pidNumber();
}

fn pidNumber() i64 {
    return switch (builtin.os.tag) {
        .windows => 0,
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

/// What the system says of process number `pid`.
pub fn look(io: Io, a: std.mem.Allocator, pid: i64) Seen {
    if (pid <= 0) return .none;
    return switch (builtin.os.tag) {
        .macos => lookMac(a, pid) catch .unknown,
        .linux => lookLinux(io, a, pid) catch .unknown,
        else => .unknown,
    };
}

extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;

/// `struct proc_bsdinfo` (sys/proc_info.h), as far as it is read here.
const BsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    ids: [6]u32,
    rfu: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    tdev: u32,
    tpgid: u32,
    nice: i32,
    start_s: u64,
    start_us: u64,
};

/// `struct proc_bsdshortinfo`: less, but of every user's processes.
const ShortInfo = extern struct {
    pid: u32,
    ppid: u32,
    pgid: u32,
    status: u32,
    comm: [16]u8,
    rest: [8]u32,
};

const Kin = struct { parent: i64, group: i64 };

/// A process' parent and group; null: the system doesn't say.
fn kinOf(io: Io, pid: i64) ?Kin {
    switch (builtin.os.tag) {
        .macos => {
            var info: ShortInfo = undefined;
            const PROC_PIDT_SHORTBSDINFO = 13;
            const n = proc_pidinfo(std.math.cast(c_int, pid) orelse return null, PROC_PIDT_SHORTBSDINFO, 0, &info, @sizeOf(ShortInfo));
            if (n < @sizeOf(ShortInfo) or info.pid != pid) return null;
            return .{ .parent = info.ppid, .group = info.pgid };
        },
        .linux => {
            var path: [40]u8 = undefined;
            var buf: [2048]u8 = undefined;
            const text = Io.Dir.cwd().readFile(io, std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null, &buf) catch return null;
            return kinLine(text);
        },
        else => return null,
    }
}

fn lookMac(a: std.mem.Allocator, pid: i64) !Seen {
    if (!is_macos) return .unknown;
    var info: BsdInfo = undefined;
    const PROC_PIDTBSDINFO = 3;
    const n = proc_pidinfo(std.math.cast(c_int, pid) orelse return .none, PROC_PIDTBSDINFO, 0, &info, @sizeOf(BsdInfo));
    if (n <= 0) return if (posix.errno(-1) == .SRCH) .none else .unknown;
    if (n < @sizeOf(BsdInfo) or info.pid != pid) return .unknown;
    // SZOMB
    if (info.status == 5) return .none;
    return .{ .here = .{ .start = try std.fmt.allocPrint(a, "{d}.{d:0>6}", .{ info.start_s, info.start_us }), .group = info.pgid } };
}

fn lookLinux(io: Io, a: std.mem.Allocator, pid: i64) !Seen {
    var path: [40]u8 = undefined;
    var buf: [2048]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}), &buf) catch |e| {
        // no /proc, or one that hides what isn't this user's
        const n = std.math.cast(posix.pid_t, pid) orelse return .none;
        return if (e == error.FileNotFound and !there(n)) .none else .unknown;
    };
    return statLine(a, text);
}

/// A line of /proc/PID/stat: the name in brackets may have any character,
/// the fields are counted from the last bracket (state, parent, group, …;
/// the start is the 20th, in clock ticks since the system's).
fn statLine(a: std.mem.Allocator, text: []const u8) !Seen {
    const at = std.mem.lastIndexOfScalar(u8, text, ')') orelse return .unknown;
    var it = std.mem.tokenizeAny(u8, text[at + 1 ..], " \n");
    var group: i64 = 0;
    var i: usize = 0;
    while (it.next()) |f| : (i += 1) switch (i) {
        0 => if (f[0] == 'Z' or f[0] == 'X') return .none,
        2 => group = std.fmt.parseInt(i64, f, 10) catch return .unknown,
        19 => return .{ .here = .{ .start = try a.dupe(u8, f), .group = group } },
        else => {},
    };
    return .unknown;
}

/// The parent and the group in such a line.
fn kinLine(text: []const u8) ?Kin {
    const at = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[at + 1 ..], " \n");
    _ = it.next();
    const parent = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    return .{ .parent = parent, .group = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null };
}

/// This boot's own number; "": the system has none.
pub fn bootOf(io: Io, a: std.mem.Allocator) []const u8 {
    var buf: [64]u8 = undefined;
    switch (builtin.os.tag) {
        .macos => {
            var len: usize = buf.len;
            if (std.c.sysctlbyname("kern.bootsessionuuid", &buf, &len, null, 0) != 0) return "";
            return a.dupe(u8, std.mem.trimEnd(u8, buf[0..@min(len, buf.len)], "\x00")) catch "";
        },
        .linux => {
            const text = Io.Dir.cwd().readFile(io, "/proc/sys/kernel/random/boot_id", &buf) catch return "";
            return a.dupe(u8, std.mem.trimEnd(u8, text, "\n")) catch "";
        },
        else => return "",
    }
}

// ---- tests ----

const t = std.testing;

/// A command as an earlier harness left it: a process that leads its own
/// group, read when it ends (its parent, gone, would not). Tests only.
pub const Child = struct {
    child: std.process.Child,
    pid: posix.pid_t,
    th: std.Thread,

    pub fn start(c: *Child, dir: []const u8, command: []const u8) !void {
        c.child = try std.process.spawn(t.io, .{
            .argv = &.{ "/bin/sh", "-c", command },
            .cwd = .{ .path = dir },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
        c.pid = c.child.id.?;
        c.th = try std.Thread.spawn(.{}, wait, .{c});
    }

    fn wait(c: *Child) void {
        _ = c.child.wait(t.io) catch {};
    }

    /// The test's own end of it, whatever became of it before.
    pub fn stop(c: *Child) void {
        posix.kill(-c.pid, .KILL) catch {};
        c.th.join();
    }
};

const Fx = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    store: Store,
    root: []const u8,

    fn init(f: *Fx) !void {
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.store = .{ .io = t.io, .dir = try std.fs.path.join(a, &.{ f.root, "commands" }) };
    }

    fn deinit(f: *Fx) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    /// A note of `pid` by a harness that is gone.
    fn left(f: *Fx, pid: i64, start: []const u8) !void {
        const a = f.arena.allocator();
        _ = try f.store.note(a, .{ .run = 202, .conversation = "tg:1", .text = "sleep 30", .pid = pid, .start = start, .boot = bootOf(t.io, a), .harness = 2_000_000_000, .harness_start = "1" });
    }

    fn notes(f: *Fx) !usize {
        var d = Io.Dir.cwd().openDir(t.io, f.store.dir, .{ .iterate = true }) catch return 0;
        defer d.close(t.io);
        var n: usize = 0;
        var it = d.iterate();
        while (try it.next(t.io)) |_| n += 1;
        return n;
    }

    /// What writes `ticks` still does.
    fn ticksOn(f: *Fx) !void {
        const was = (try f.tmp.dir.statFile(t.io, "ticks", .{})).size;
        var waited: u32 = 0;
        while (waited < 5000 and (try f.tmp.dir.statFile(t.io, "ticks", .{})).size <= was + 4) : (waited += 20) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        try t.expect((try f.tmp.dir.statFile(t.io, "ticks", .{})).size > was + 4);
    }

    fn wroteSoon(f: *Fx, name: []const u8) !void {
        var waited: u32 = 0;
        while (waited < 5000) : (waited += 10) {
            if (f.tmp.dir.statFile(t.io, name, .{})) |_| return else |_| {}
            t.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.NotWritten;
    }
};

test "a_process_is_known_by_its_number_and_its_start" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "echo x > up; exec sleep 30");
    defer c.stop();
    try f.wroteSoon("up");
    const one = look(t.io, a, c.pid);
    try t.expect(one == .here);
    try t.expectEqual(@as(i64, c.pid), one.here.group);
    try t.expect(one.here.start.len > 0);
    // the same at the next look, a later process' another (Linux counts in
    // steps of 10 ms: this one's own may be the child's)
    try t.expectEqualStrings(one.here.start, look(t.io, a, c.pid).here.start);
    try t.expect(look(t.io, a, pidNumber()) == .here);
    try t.io.sleep(.fromMilliseconds(50), .awake);
    var later: Child = undefined;
    try later.start(f.root, "exec sleep 30");
    defer later.stop();
    const two = look(t.io, a, later.pid);
    try t.expect(two == .here);
    try t.expect(!std.mem.eql(u8, two.here.start, one.here.start));
    try t.expect(bootOf(t.io, a).len > 0);
    try t.expectEqualStrings(bootOf(t.io, a), bootOf(t.io, a));
    try t.expect(look(t.io, a, 2_000_000_000) == .none);
}

test "the_group_harness_is_in_is_never_one_to_signal" {
    if (is_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // nothing is sent here: a signal to the test's own group would stop what
    // runs the tests
    const me = pidNumber();
    const boot = bootOf(t.io, a);
    try t.expect(startedFrom(t.io, me, me) == .yes);
    try t.expect(startedFrom(t.io, me, kinOf(t.io, me).?.group) == .yes);
    var p = me;
    while (p > 1) {
        const is = kinOf(t.io, p) orelse break;
        for ([_]i64{ p, is.group }) |x| {
            const now = look(t.io, a, x);
            const got = stateOf(t.io, a, me, x, startOf(now), boot, boot);
            try t.expect(got != .same);
            // (a group's first process may have ended, or be another user's)
            if (x > 1 and now == .here and now.here.group == x) try t.expect(got == .own);
        }
        p = is.parent;
    }
}

test "a_command_harness_was_started_from_is_found_and_left_alone" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "trap 'echo x > signalled' HUP INT TERM CONT; sh -c 'echo $$ > in.tmp; mv in.tmp in; exec sleep 30' & while [ ! -e go ]; do echo x >> ticks; sleep 0.05; done");
    defer c.stop();
    try f.wroteSoon("in");
    const in = try std.fmt.parseInt(i64, std.mem.trim(u8, try f.tmp.dir.readFileAlloc(t.io, "in", a, .limited(32)), " \n"), 10);
    try f.left(c.pid, look(t.io, a, c.pid).here.start);
    // the harness that runs is in no such group
    try t.expect(startedFrom(t.io, pidNumber(), c.pid) == .no);
    try t.expect(f.store.going(a)[0].sure and !f.store.going(a)[0].own);
    // a harness it started, and one it became
    defer stand_in = 0;
    for ([_]i64{ in, c.pid }) |me| {
        stand_in = me;
        const l = f.store.going(a);
        try t.expectEqual(@as(usize, 1), l.len);
        try t.expect(l[0].sure and l[0].own);
        const got = f.store.end(a);
        try t.expectEqual(@as(usize, 1), got.len);
        try t.expect(got[0].how == .own);
        try t.expectEqual(@as(usize, 1), try f.notes());
    }
    // one in a group of its own, below it
    try t.expect(kinOf(t.io, c.pid).?.group == c.pid);
    try t.expect(startedFrom(t.io, c.pid, kinOf(t.io, pidNumber()).?.group) == .yes);
    try f.ticksOn();
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "signalled", .{}));
    // its first process over, harness is still in the group
    stand_in = in;
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "go", .data = "" });
    var waited: u32 = 0;
    while (waited < 5000 and look(t.io, a, c.pid) != .none) : (waited += 10) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    const l = f.store.going(a);
    try t.expectEqual(@as(usize, 1), l.len);
    try t.expect(!l[0].sure and l[0].own);
    try t.expect(f.store.end(a)[0].how == .own);
    try t.expect(look(t.io, a, in) == .here);
}

test "a_command_that_was_stopped_and_can_t_be_told_any_more_goes_on" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "trap 'echo x > continued' CONT; echo x > up; while :; do echo x >> ticks; sleep 0.05; done");
    defer c.stop();
    try f.wroteSoon("up");
    try f.left(c.pid, look(t.io, a, c.pid).here.start);
    const l = f.store.going(a)[0];
    // the first look at it is answered, the next isn't: no memory for it
    var one = std.testing.FailingAllocator.init(a, .{});
    try t.expect(stateOf(t.io, one.allocator(), pidNumber(), l.pid, l.start, l.boot, bootOf(t.io, one.allocator())) == .same);
    var none = std.testing.FailingAllocator.init(a, .{ .fail_index = one.alloc_index });
    try t.expect(endGroup(t.io, none.allocator(), pidNumber(), l) == .maybe);
    try f.wroteSoon("continued");
    try f.ticksOn();
}

test "a_note_is_the_owners_alone_and_replaced_whole" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.left(2_000_000_000, "1");
    var d = try Io.Dir.cwd().openDir(t.io, f.store.dir, .{});
    defer d.close(t.io);
    const name = "2000000000-1.json";
    try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try d.statFile(t.io, name, .{})).permissions.toMode() & 0o777)));
    // a reader has the old one or the new one, never a part
    const was = try d.readFileAlloc(t.io, name, a, .limited(4096));
    var old = try d.openFile(t.io, name, .{});
    defer old.close(t.io);
    _ = try f.store.note(a, .{ .run = 9, .pid = 2_000_000_000, .start = "1", .harness = 2_000_000_000 });
    var buf: [4096]u8 = undefined;
    try t.expectEqualStrings(was, buf[0..try old.readPositionalAll(t.io, &buf, 0)]);
    try t.expect(!std.mem.eql(u8, was, try d.readFileAlloc(t.io, name, a, .limited(4096))));
    // half ones: that of a kill goes, that of another harness stays
    try d.writeFile(t.io, .{ .sub_path = "5-1.json.tmp-aa", .data = "{" });
    try d.writeFile(t.io, .{ .sub_path = "6-1.json.tmp-bb", .data = "{" });
    var half = try d.openFile(t.io, "5-1.json.tmp-aa", .{ .mode = .read_write });
    defer half.close(t.io);
    try half.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = Io.Clock.real.now(t.io).nanoseconds - 100 * std.time.ns_per_s } } });
    try t.expectEqual(@as(usize, 0), f.store.going(a).len);
    try t.expectError(error.FileNotFound, d.statFile(t.io, "5-1.json.tmp-aa", .{}));
    _ = try d.statFile(t.io, "6-1.json.tmp-bb", .{});
    try t.expectEqual(@as(usize, 1), try f.notes());
}

test "a_line_of_proc_stat_is_read_past_a_name_with_brackets_and_blanks" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const is = try statLine(a, "4242 (sh) S 1 (x) 7) S 1 4242 4242 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 2600960 200 18446744073709551615 1 1\n");
    try t.expectEqualStrings("987654", is.here.start);
    try t.expectEqual(@as(i64, 4242), is.here.group);
    try t.expectEqual(Kin{ .parent = 1, .group = 77 }, kinLine("4242 (sh) S 1 (x) 7) S 1 77 4242 0 -1").?);
    try t.expect(kinLine("4242 (sh) S 1") == null);
    try t.expect(try statLine(a, "4242 (sh) Z 1 4242 4242 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 0 0\n") == .none);
    try t.expect(try statLine(a, "4242 (sh) S 1 4242\n") == .unknown);
    try t.expect(try statLine(a, "") == .unknown);
}

test "a_foreign_process_with_a_kept_number_gets_no_signal" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // it says when it is signalled, and a stop would hold what it writes
    var c: Child = undefined;
    try c.start(f.root, "trap 'echo x > signalled' HUP INT TERM CONT; echo x > up; while :; do echo x >> ticks; sleep 0.05; done");
    defer c.stop();
    try f.wroteSoon("up");
    const is = look(t.io, a, c.pid).here;
    // the number is the command's, the start another: one second earlier
    const other = try std.fmt.allocPrint(a, "1{s}", .{is.start});
    try f.left(c.pid, other);
    try t.expectEqual(@as(usize, 1), try f.notes());
    try t.expectEqual(@as(usize, 0), f.store.end(a).len);
    try t.expectEqual(@as(usize, 0), f.store.going(a).len);
    // its note is of no use any more
    try t.expectEqual(@as(usize, 0), try f.notes());
    // nor from another boot, with the start as written
    _ = try f.store.note(a, .{ .pid = c.pid, .start = is.start, .boot = "another", .harness = 2_000_000_000 });
    try t.expectEqual(@as(usize, 0), f.store.end(a).len);
    // nor where the start wasn't known: that one may still be going
    _ = try f.store.note(a, .{ .pid = c.pid, .boot = bootOf(t.io, a), .harness = 2_000_000_000 });
    const got = f.store.end(a);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(got[0].how == .unsure and !got[0].left.sure);
    // it goes on, as if nothing had been
    try f.ticksOn();
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "signalled", .{}));
    try t.expectEqualStrings(is.start, look(t.io, a, c.pid).here.start);
}

test "a_note_that_names_no_command_of_a_run_reaches_nobody" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // numbers that stand for more than one process in kill(), and harness'
    // own, a command's before
    for ([_]i64{ 1, 0, -1, -2, std.math.maxInt(i64) }) |pid| try f.left(pid, startOf(look(t.io, a, pid)));
    try f.left(pidNumber(), "1");
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.store.dir, "cut.json" }), .data = "{\"run\":2" });
    try t.expectEqual(@as(usize, 0), f.store.end(a).len);
    try t.expectEqual(@as(usize, 0), try f.notes());
}

test "a_command_that_outlived_harness_ends_with_all_its_group" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "sh -c 'echo x > inner; while :; do echo x >> ticks; sleep 0.05; done' & echo x > up; wait; echo x > done");
    defer c.stop();
    try f.wroteSoon("inner");
    try f.left(c.pid, look(t.io, a, c.pid).here.start);
    // it is found as often as asked, and left alone
    for (0..2) |_| {
        const l = f.store.going(a);
        try t.expectEqual(@as(usize, 1), l.len);
        try t.expect(l[0].sure);
        try t.expectEqual(@as(u64, 202), l[0].run);
        try t.expectEqualStrings("command `sleep 30`", try l[0].named(a, true));
    }
    try t.expect(there(-c.pid));
    const got = f.store.end(a);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(got[0].how == .ended);
    try t.expect(!there(-c.pid));
    try t.expectEqual(@as(usize, 0), try f.notes());
    try t.expectEqual(@as(usize, 0), f.store.end(a).len);
    const was = (try f.tmp.dir.statFile(t.io, "ticks", .{})).size;
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    try t.expectEqual(was, (try f.tmp.dir.statFile(t.io, "ticks", .{})).size);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "done", .{}));
}

test "what_a_command_left_behind_without_its_own_process_may_still_be_going" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "sleep 30 & echo x > up; while [ ! -e go ]; do sleep 0.02; done");
    defer c.stop();
    try f.wroteSoon("up");
    const is = look(t.io, a, c.pid).here;
    try f.left(c.pid, is.start);
    try t.expect(f.store.going(a)[0].sure);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "go", .data = "" });
    var waited: u32 = 0;
    while (waited < 5000 and look(t.io, a, c.pid) != .none) : (waited += 10) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    // the group's number is no proof of whose it is now
    const got = f.store.end(a);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expect(got[0].how == .unsure);
    try t.expect(there(-c.pid));
}

test "a_command_of_the_harness_that_runs_is_its_own" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var c: Child = undefined;
    try c.start(f.root, "echo x > up; exec sleep 30");
    defer c.stop();
    try f.wroteSoon("up");
    const name = f.store.began(a, c.pid, .{ .run = 3, .text = "sleep 30" });
    try t.expect(name != null);
    try t.expectEqual(@as(usize, 1), try f.notes());
    try t.expectEqual(@as(usize, 0), f.store.going(a).len);
    try t.expectEqual(@as(usize, 0), f.store.end(a).len);
    try t.expect(there(c.pid));
    f.store.over(name);
    try t.expectEqual(@as(usize, 0), try f.notes());
}

test "a_commands_words_are_one_short_line" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: Left = .{ .run = 1, .conversation = "", .text = "", .sure = true, .pid = 5, .start = "", .boot = "", .file = "" };
    try t.expectEqualStrings("command", try l.named(a, true));
    l.text = "make\n  test";
    try t.expectEqualStrings("command `make test`", try l.named(a, true));
    try t.expectEqualStrings("command", try l.named(a, false));
    l.text = "echo gate >> notes/gate.md; sleep 25; echo done >> notes/gate.md; echo done";
    try t.expectEqualStrings("command `echo gate >> notes/gate.md; sleep 25; echo done >> notes/gat...`", try l.named(a, true));
    l.text = "echo `date` now";
    try t.expectEqualStrings("command `echo...`", try l.named(a, true));
}
