//! The Chrome a checkout opens, driven over the DevTools protocol through a
//! pipe (`--remote-debugging-pipe`), never a network port, so no other
//! program on this computer can reach it. On POSIX Chrome reads commands on
//! fd 3 and writes replies on fd 4; on Windows it is given two inherited
//! pipe handles by value (`--remote-debugging-io-pipes=READ,WRITE`) and runs
//! in a job object with its helpers. Each message is JSON followed by one
//! NUL byte, both ways. (Trimmed from harness/src/cdp.zig and proc.zig;
//! keygate does not depend on harness.)
//!
//! The client is small on purpose: `call` (on the browser or a session),
//! `events` (everything else Chrome sent, drained), `close`. On opening it
//! makes a browser context of its own (`Target.createBrowserContext`: kept
//! in memory, like a private window's, so nothing its pages hold is written
//! to the profile on disk), opens the page in it, closes Chrome's first page
//! (in the default context, which is on disk), and attaches to its page with
//! frame targets auto-attached (flat sessions), so a payment provider's
//! frame on another site, which runs in a process of its own, is a session
//! of its own; its address arrives in `Target.targetInfoChanged` (it
//! attaches before it navigates). The context is disposed of at `close`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// POSIX: SIGTERM, SIGINT or SIGHUP while a checkout window is open. The
/// browser runs in a process group of its own (so that its helpers end
/// with it), which a signal to keygate's own group doesn't reach: spendmcp
/// ending a keygate that gave no answer, or Ctrl-C in a terminal, would
/// leave the window open with the shop's page and its profile on disk.
/// While a window is open the signal ends the browser's group at once
/// (all a handler may do), and the window then closes as when the owner
/// closes it: its profile removed and its outcome logged, with the reason.
/// Then keygate ends by that same signal (`endBySignal`), with no answer:
/// whoever started it sees an end by a signal, and a window that may have
/// been paid in is never taken for one that closed unpaid.
/// (Windows: the browser is in a job that ends with keygate.)
pub const ending = struct {
    /// 0: no window (the handler isn't installed); -1: a window being
    /// opened or closed; above 0: the open window's browser's group.
    var group: std.atomic.Value(i32) = .init(0);
    var asked: std.atomic.Value(bool) = .init(false);
    /// The first signal caught since `begin` (0: none).
    var which: std.atomic.Value(i32) = .init(0);
    const signals = [_]std.posix.SIG{ .TERM, .INT, .HUP };
    /// What each signal did before `begin`, put back by `end`. SIGHUP
    /// that was ignored (nohup) stays ignored; SIGTERM and SIGINT are
    /// caught even when ignored before: inherited ignored, spendmcp's
    /// SIGTERM would be lost, and keygate killed after the grace would
    /// leave the browser, in a group of its own, running with the card
    /// in the page.
    var before: [signals.len]std.posix.Sigaction = undefined;
    var caught: [signals.len]bool = @splat(false);

    fn on(sig: std.posix.SIG) callconv(.c) void {
        _ = which.cmpxchgStrong(0, @intCast(@intFromEnum(sig)), .acq_rel, .acquire);
        asked.store(true, .release);
        const g = group.load(.acquire);
        if (g > 0) std.posix.kill(-g, .KILL) catch {};
    }

    /// Before the window is opened: the signals are caught until `end`
    /// (but SIGHUP when it was ignored).
    pub fn begin() void {
        if (is_windows) return;
        asked.store(false, .release);
        which.store(0, .release);
        group.store(-1, .release);
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = on }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
        for (signals, 0..) |sig, i| {
            std.posix.sigaction(sig, null, &before[i]);
            caught[i] = sig != .HUP or before[i].handler.handler != std.posix.SIG.IGN;
            if (caught[i]) std.posix.sigaction(sig, &act, null);
        }
    }

    /// After the window has closed and its outcome is logged: each signal
    /// does what it did before `begin` (one caught since is in `asked`).
    pub fn end() void {
        if (is_windows) return;
        for (signals, 0..) |sig, i| if (caught[i]) {
            std.posix.sigaction(sig, &before[i], null);
            caught[i] = false;
        };
        group.store(0, .release);
    }

    /// Whether a signal came since `begin`.
    pub fn wasAsked() bool {
        return asked.load(.acquire);
    }

    /// The first signal caught since `begin`, if any.
    pub fn signal() ?std.posix.SIG {
        if (is_windows) return null;
        const n = which.load(.acquire);
        if (n == 0) return null;
        return @enumFromInt(n);
    }

    /// keygate ends by `sig`, as it would have without the handler: its
    /// default action put back, then raised. Called once the window has
    /// closed, its profile is removed and its outcome is logged (`end`
    /// has run).
    pub fn endBySignal(sig: std.posix.SIG) noreturn {
        if (!is_windows) {
            const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(sig, &dfl, null);
            var set = std.posix.sigemptyset();
            std.posix.sigaddset(&set, sig);
            std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &set, null);
            std.posix.raise(sig) catch {};
        }
        // not ended by it (it can't be held off once unblocked): the
        // shell's way of saying the same
        std.process.exit(@intCast(128 + (@intFromEnum(sig) & 0x7f)));
    }

    /// The browser just started, in group `pid`; a signal that came while
    /// it was starting ends it now.
    fn started(pid: std.posix.pid_t) void {
        if (group.cmpxchgStrong(-1, pid, .acq_rel, .acquire) != null) return;
        if (asked.load(.acquire)) std.posix.kill(-pid, .KILL) catch {};
    }

    /// The browser is about to be reaped: its group id may be given to
    /// another process after that.
    fn stopped(pid: std.posix.pid_t) void {
        _ = group.cmpxchgStrong(pid, -1, .acq_rel, .acquire);
    }
};

/// Something Chrome sent that is not a reply. `params` is an empty object
/// when it had none; `session_id` names the session it came from (null:
/// the browser's own).
pub const Event = struct {
    method: []const u8,
    session_id: ?[]const u8,
    params: std.json.Value,
};

/// The most an unread backlog of events may hold before they are dropped;
/// once one is, `events` fails from then on (a caller that watches the
/// window's addresses must not go on without seeing them all).
const max_event_bytes = 64 << 20;

/// Replies by id, and events in order, from the reader thread.
const Inbox = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    replies: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    events: std.ArrayList([]u8) = .empty,
    event_bytes: usize = 0,
    /// An event was dropped (the backlog was full, or a message too long).
    lost: bool = false,
    /// Bytes of a message not yet ended by its NUL.
    partial: std.ArrayList(u8) = .empty,
    /// The rest of a message too long to keep, up to its NUL, is skipped.
    skipping: bool = false,
    /// The pipe closed: Chrome is gone.
    closed: std.atomic.Value(bool) = .init(false),

    fn deinit(b: *Inbox) void {
        var it = b.replies.valueIterator();
        while (it.next()) |v| wipeFree(b.gpa, v.*);
        b.replies.deinit(b.gpa);
        for (b.events.items) |e| wipeFree(b.gpa, e);
        b.events.deinit(b.gpa);
        std.crypto.secureZero(u8, b.partial.allocatedSlice());
        b.partial.deinit(b.gpa);
    }

    /// Splits `bytes` into messages and keeps them.
    fn feed(b: *Inbox, io: Io, bytes: []const u8) void {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, 0)) |end| {
            if (b.skipping) {
                b.skipping = false;
            } else if (b.partial.items.len > 0) {
                b.addPartial(io, rest[0..end]);
                if (!b.skipping) b.keep(io, b.partial.items);
                b.skipping = false;
            } else b.keep(io, rest[0..end]);
            b.partial.clearRetainingCapacity();
            rest = rest[end + 1 ..];
        }
        if (!b.skipping) b.addPartial(io, rest);
    }

    fn addPartial(b: *Inbox, io: Io, bytes: []const u8) void {
        if (b.partial.items.len + bytes.len > max_event_bytes) return b.drop(io);
        b.partial.appendSlice(b.gpa, bytes) catch b.drop(io);
    }

    fn drop(b: *Inbox, io: Io) void {
        b.skipping = true;
        b.partial.clearRetainingCapacity();
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.lost = true;
    }

    fn keep(b: *Inbox, io: Io, msg: []const u8) void {
        const copy = b.gpa.dupe(u8, msg) catch {
            b.mutex.lockUncancelable(io);
            defer b.mutex.unlock(io);
            b.lost = true;
            return;
        };
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        if (replyId(msg)) |id| {
            const old = b.replies.fetchPut(b.gpa, id, copy) catch return wipeFree(b.gpa, copy);
            if (old) |kv| wipeFree(b.gpa, kv.value);
            return;
        }
        if (b.event_bytes + copy.len > max_event_bytes) {
            b.lost = true;
            return wipeFree(b.gpa, copy);
        }
        b.events.append(b.gpa, copy) catch {
            b.lost = true;
            return wipeFree(b.gpa, copy);
        };
        b.event_bytes += copy.len;
    }

    /// From now on `takeEvents` fails.
    fn markLost(b: *Inbox, io: Io) void {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.lost = true;
    }

    /// The reply with `id`, if it came; the caller frees it (wipeFree).
    fn take(b: *Inbox, io: Io, id: u32) ?[]u8 {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        const kv = b.replies.fetchRemove(id) orelse return null;
        return kv.value;
    }

    /// The events so far, oldest first; the caller frees each (wipeFree)
    /// and the list with `gpa`.
    fn takeEvents(b: *Inbox, io: Io, gpa: Allocator) ![][]u8 {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        if (b.lost) return error.EventsLost;
        const out = try gpa.dupe([]u8, b.events.items);
        b.events.clearRetainingCapacity();
        b.event_bytes = 0;
        return out;
    }
};

/// Chrome writes the id first (`{"id":5,...}`); an event has none.
fn replyId(msg: []const u8) ?u32 {
    const mark = "{\"id\":";
    if (!std.mem.startsWith(u8, msg, mark)) return null;
    var i: usize = mark.len;
    var n: u32 = 0;
    while (i < msg.len and std.ascii.isDigit(msg[i])) : (i += 1) n = n *% 10 +% (msg[i] - '0');
    if (i == mark.len) return null;
    return n;
}

const Pid = if (is_windows) void else std.posix.pid_t;

pub const Session = struct {
    gpa: Allocator,
    io: Io,
    /// How long one call may take.
    timeout_ms: u32 = 20_000,
    pid: Pid = if (is_windows) {} else 0,
    child: std.process.Child = undefined,
    /// `child` is set: there is a process to end.
    spawned: bool = false,
    /// Windows: the browser and its helpers.
    job: Job = .{},
    to_chrome: ?Io.File = null,
    from_chrome: ?Io.File = null,
    reader: ?std.Thread = null,
    /// Tells the reader to end.
    ended: std.atomic.Value(bool) = .init(false),
    inbox: Inbox,
    wiping: Wiping = .{ .child = undefined },
    next_id: std.atomic.Value(u32) = .init(1),
    write_mutex: Io.Mutex = .init,
    /// The page's session (flat mode), for `call`.
    page_session: []u8 = &.{},
    /// The browser context the page is in (Target.createBrowserContext):
    /// cookies are set in it (Storage.setCookies's browserContextId).
    context: []u8 = &.{},
    /// The message of the last error.Cdp.
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    pub const Options = struct {
        headless: bool,
        /// keygate's own environment: Chrome gets only the few variables
        /// `browserEnv` takes from it.
        env: *const std.process.Environ.Map,
        /// Flags after keygate's own (a test build's --host-resolver-rules).
        extra_args: []const []const u8 = &.{},
    };

    /// Starts `chrome_path` with the profile `profile_dir` (made by the
    /// caller, deleted by it after `close`), headless or in a window, and
    /// attaches to its page.
    pub fn open(gpa: Allocator, io: Io, chrome_path: []const u8, profile_dir: []const u8, opts: Options) !*Session {
        const s = try gpa.create(Session);
        s.* = .{ .gpa = gpa, .io = io, .inbox = undefined, .wiping = .{ .child = gpa } };
        // everything Chrome sends is kept in memory that is zeroed before it is let go
        s.inbox = .{ .gpa = s.wiping.allocator() };
        // whatever fails, the browser is ended and all of it freed
        s.start(chrome_path, profile_dir, opts) catch |e| {
            s.close();
            return e;
        };
        return s;
    }

    pub fn lastError(s: *const Session) []const u8 {
        return s.err_buf[0..s.err_len];
    }

    /// Whether Chrome has gone (its pipe closed): the window was closed,
    /// or it ended.
    pub fn gone(s: *const Session) bool {
        return s.inbox.closed.load(.acquire);
    }

    fn start(s: *Session, chrome_path: []const u8, profile_dir: []const u8, opts: Options) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            "--remote-debugging-pipe",
            try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile_dir}),
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-extensions",
            "--disable-sync",
            "--password-store=basic",
            "--use-mock-keychain",
        });
        if (opts.headless) try argv.append(a, "--headless=new");
        try argv.appendSlice(a, opts.extra_args);
        var env = try browserEnv(a, opts.env);
        if (is_windows) try s.spawnWindows(a, chrome_path, argv.items, &env) else try s.spawnPosix(a, chrome_path, argv.items, &env);
        s.reader = try std.Thread.spawn(.{}, readLoop, .{s});
        try s.attach(a);
    }

    fn spawnPosix(s: *Session, a: Allocator, chrome_path: []const u8, flags: []const []const u8, env: *const std.process.Environ.Map) !void {
        // our stdin pipe becomes Chrome's fd 3, our stdout pipe its fd 4
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ "/bin/sh", "-c", "exec \"$@\" 3<&0 4>&1 0</dev/null 1>/dev/null", "sh", chrome_path });
        try argv.appendSlice(a, flags);
        try argv.append(a, "about:blank");
        s.child = try std.process.spawn(s.io, .{
            .argv = argv.items,
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            // a group of its own: its helpers end with it
            .pgid = 0,
        });
        s.spawned = true;
        s.pid = s.child.id.?;
        ending.started(s.pid);
        // the pipes are ours: `wait` must not close them under the reader
        s.to_chrome = s.child.stdin;
        s.from_chrome = s.child.stdout;
        s.child.stdin = null;
        s.child.stdout = null;
    }

    /// Windows has no inherited file descriptors 3 and 4: Chrome is given
    /// the handles of its two pipe ends by value, inherited by it alone
    /// (`inherit_files`), and runs in a job before it can start a helper.
    fn spawnWindows(s: *Session, a: Allocator, chrome_path: []const u8, flags: []const []const u8, env: *const std.process.Environ.Map) !void {
        const commands = try Pipe.open();
        const replies = Pipe.open() catch |e| {
            commands.read.close(s.io);
            commands.write.close(s.io);
            return e;
        };
        // Chrome's ends are closed here once it has them; ours are kept
        defer commands.read.close(s.io);
        defer replies.write.close(s.io);
        errdefer commands.write.close(s.io);
        errdefer replies.read.close(s.io);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, chrome_path);
        try argv.appendSlice(a, flags);
        try argv.appendSlice(a, &.{
            try std.fmt.allocPrint(a, "--remote-debugging-io-pipes={d},{d}", .{ @intFromPtr(commands.read.handle), @intFromPtr(replies.write.handle) }),
            "about:blank",
        });
        s.job = Job.create();
        s.child = try std.process.spawn(s.io, .{
            .argv = argv.items,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .inherit_files = &.{ commands.read, replies.write },
            .start_suspended = true,
            .create_no_window = true,
        });
        s.job.adopt(&s.child);
        s.spawned = true;
        s.to_chrome = commands.write;
        s.from_chrome = replies.read;
    }

    /// Waits for Chrome's first page; makes a browser context in memory
    /// and a page (a window of its own) in it, closes the first page, and
    /// attaches to the new one. Every frame target under it (a frame on
    /// another site) is attached too, in flat mode, and every target's
    /// changes (a frame's address among them) are sent as events.
    fn attach(s: *Session, a: Allocator) !void {
        const until = deadline(s.io, s.timeout_ms);
        const first = outer: while (true) {
            const res = try s.call(a, "Target.getTargets", "{}", null);
            if (field(res, "targetInfos")) |infos| if (infos == .array) for (infos.array.items) |info| {
                if (!std.mem.eql(u8, str(field(info, "type")) orelse "", "page")) continue;
                if (str(field(info, "targetId"))) |id| break :outer id;
            };
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.NoPage;
            s.io.sleep(.fromMilliseconds(50), .awake) catch {};
        };
        _ = try s.call(a, "Target.setDiscoverTargets", "{\"discover\":true}", null);
        const made = try s.call(a, "Target.createBrowserContext", "{\"disposeOnDetach\":true}", null);
        s.context = try s.gpa.dupe(u8, str(field(made, "browserContextId")) orelse return error.NoContext);
        const created = try s.call(a, "Target.createTarget", try std.fmt.allocPrint(a, "{{\"url\":\"about:blank\",\"browserContextId\":{f},\"newWindow\":true}}", .{std.json.fmt(s.context, .{})}), null);
        const target = str(field(created, "targetId")) orelse return error.NoPage;
        // Chrome's first page is in the default context, kept on disk: it goes
        _ = s.call(a, "Target.closeTarget", try std.fmt.allocPrint(a, "{{\"targetId\":{f}}}", .{std.json.fmt(first, .{})}), null) catch |e| switch (e) {
            error.BrowserGone => return e,
            else => {},
        };
        const res = try s.call(a, "Target.attachToTarget", try std.fmt.allocPrint(a, "{{\"targetId\":{f},\"flatten\":true}}", .{std.json.fmt(target, .{})}), null);
        const sid = str(field(res, "sessionId")) orelse return error.NoPage;
        s.page_session = try s.gpa.dupe(u8, sid);
        _ = try s.call(a, "Page.enable", "{}", s.page_session);
        _ = try s.call(a, "Target.setAutoAttach", "{\"autoAttach\":true,\"waitForDebuggerOnStart\":false,\"flatten\":true}", s.page_session);
    }

    fn readLoop(s: *Session) void {
        const f = s.from_chrome.?;
        var buf: [64 * 1024]u8 = undefined;
        while (!s.ended.load(.acquire)) {
            if (!readableWithin(s.io, f, 50)) continue;
            const got = f.readStreaming(s.io, &.{&buf}) catch break;
            if (got == 0) break;
            s.inbox.feed(s.io, buf[0..got]);
        }
        std.crypto.secureZero(u8, &buf);
        s.inbox.closed.store(true, .release);
    }

    /// `method` on the browser (`session_id` null) or on a session, with
    /// `params_json` (a JSON object); returns its `result`, parsed into
    /// `arena`. A reply with an error is error.Cdp (see lastError).
    pub fn call(s: *Session, arena: Allocator, method: []const u8, params_json: []const u8, session_id: ?[]const u8) !std.json.Value {
        if (s.gone()) return error.BrowserGone;
        const id = s.next_id.fetchAdd(1, .monotonic);
        // the session id part is no secret; the params may be (a card
        // number typed), so the message is made in one buffer of its exact
        // size (no copy left behind by growing it) and wiped after
        var sid_buf: [160]u8 = undefined;
        const sid_part = if (session_id) |x| std.fmt.bufPrint(&sid_buf, ",\"sessionId\":{f}", .{std.json.fmt(x, .{})}) catch return error.Cdp else "";
        const fmt = "{{\"id\":{d},\"method\":{f},\"params\":{s}{s}}}\x00";
        const args = .{ id, std.json.fmt(method, .{}), params_json, sid_part };
        const msg = try s.gpa.alloc(u8, @intCast(std.fmt.count(fmt, args)));
        defer wipeFree(s.gpa, msg);
        _ = std.fmt.bufPrint(msg, fmt, args) catch unreachable;
        {
            s.write_mutex.lockUncancelable(s.io);
            defer s.write_mutex.unlock(s.io);
            const f = s.to_chrome orelse return error.BrowserGone;
            f.writeStreamingAll(s.io, msg) catch return error.BrowserGone;
        }
        const until = deadline(s.io, s.timeout_ms);
        while (true) {
            if (s.inbox.take(s.io, id)) |reply| {
                defer wipeFree(s.gpa, reply);
                const v = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{ .allocate = .alloc_always }) catch return error.Cdp;
                if (field(v, "error")) |e| {
                    s.setError(str(field(e, "message")) orelse "error");
                    return error.Cdp;
                }
                return field(v, "result") orelse .{ .object = .empty };
            }
            if (s.gone()) return error.BrowserGone;
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.Timeout;
            s.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }

    /// The events Chrome sent since the last call, oldest first, parsed
    /// into `arena`. error.EventsLost once any was dropped, or one could not
    /// be read (not JSON, no method) or kept (out of memory: that call
    /// fails with it, and every later one with error.EventsLost).
    pub fn events(s: *Session, arena: Allocator) ![]Event {
        const raw = try s.inbox.takeEvents(s.io, s.gpa);
        defer {
            for (raw) |r| wipeFree(s.gpa, r);
            s.gpa.free(raw);
        }
        // taken from the backlog: whatever goes wrong now, they are lost
        errdefer s.inbox.markLost(s.io);
        var out: std.ArrayList(Event) = try .initCapacity(arena, raw.len);
        for (raw) |r| {
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, r, .{ .allocate = .alloc_always }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.EventsLost,
            };
            const method = str(field(v, "method")) orelse return error.EventsLost;
            out.appendAssumeCapacity(.{ .method = method, .session_id = str(field(v, "sessionId")), .params = field(v, "params") orelse .{ .object = .empty } });
        }
        return out.items;
    }

    fn setError(s: *Session, msg: []const u8) void {
        const n = @min(msg.len, s.err_buf.len);
        @memcpy(s.err_buf[0..n], msg[0..n]);
        s.err_len = n;
    }

    /// Ends Chrome and everything it started, and frees the session (not
    /// to be used again). The profile's files are let go when it returns.
    pub fn close(s: *Session) void {
        if (s.spawned) {
            if (s.page_session.len > 0 and !s.gone()) {
                // asked first, so it can let go of the profile's files: the
                // context (its pages, cookies and storage) goes first
                var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena_state.deinit();
                s.timeout_ms = 1000;
                if (s.context.len > 0) if (std.fmt.allocPrint(arena_state.allocator(), "{{\"browserContextId\":{f}}}", .{std.json.fmt(s.context, .{})})) |p| {
                    _ = s.call(arena_state.allocator(), "Target.disposeBrowserContext", p, null) catch {};
                } else |_| {};
                if (s.call(arena_state.allocator(), "Browser.close", "{}", null)) |_| {
                    const until = deadline(s.io, 3000);
                    while (!s.gone() and Io.Clock.awake.now(s.io).nanoseconds < until) s.io.sleep(.fromMilliseconds(20), .awake) catch {};
                } else |_| {}
            }
            s.kill();
            s.ended.store(true, .release);
            if (s.reader) |th| th.join();
            if (s.child.id != null) {
                if (!is_windows) {
                    // ended, not reaped: the group id is still the browser's,
                    // so its helpers can be ended too
                    waitExited(s.pid);
                    std.posix.kill(-s.pid, .KILL) catch {};
                    ending.stopped(s.pid);
                }
                _ = s.child.wait(s.io) catch {};
                // gone, not only told to go: one still ending keeps the
                // profile's files open
                if (is_windows) _ = s.job.waitEmpty(s.io, 5000);
            }
            if (s.to_chrome) |f| f.close(s.io);
            if (s.from_chrome) |f| f.close(s.io);
        } else {
            s.ended.store(true, .release);
            if (s.reader) |th| th.join();
        }
        s.job.close();
        s.inbox.deinit();
        if (s.page_session.len > 0) s.gpa.free(s.page_session);
        if (s.context.len > 0) s.gpa.free(s.context);
        s.gpa.destroy(s);
    }

    /// SIGKILL to Chrome's process group (it is not reaped yet, so the
    /// group is still its own); on Windows, its job.
    fn kill(s: *Session) void {
        if (is_windows) {
            s.job.kill(s.child.id);
        } else {
            std.posix.kill(-s.pid, .KILL) catch {};
            std.posix.kill(s.pid, .KILL) catch {};
        }
    }
};

/// The variables Chrome is given, from keygate's `env`: where programs and
/// the home and temporary folders are, the language, a Linux desktop's
/// display, and Windows's own system variables. Nothing else: no
/// SSLKEYLOGFILE (TLS keys written to a file), proxy, preloaded library,
/// or keygate's and other programs' variables.
fn browserEnv(a: Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    const common = [_][]const u8{ "PATH", "HOME", "LANG", "TMPDIR" };
    const linux = [_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XAUTHORITY" };
    const windows_vars = [_][]const u8{
        "SystemRoot",           "SystemDrive",             "windir",             "ComSpec",
        "PATHEXT",              "TEMP",                    "TMP",                "USERPROFILE",
        "HOMEDRIVE",            "HOMEPATH",                "APPDATA",            "LOCALAPPDATA",
        "ProgramData",          "ProgramFiles",            "ProgramFiles(x86)",  "ProgramW6432",
        "CommonProgramFiles",   "CommonProgramFiles(x86)", "CommonProgramW6432", "USERNAME",
        "USERDOMAIN",           "COMPUTERNAME",            "OS",                 "PROCESSOR_ARCHITECTURE",
        "NUMBER_OF_PROCESSORS",
    };
    const names: []const []const u8 = switch (builtin.os.tag) {
        .linux => &(common ++ linux),
        .windows => &(common ++ windows_vars),
        else => &common,
    };
    var m: std.process.Environ.Map = .init(a);
    for (names) |n| if (env.get(n)) |v| try m.put(n, v);
    if (m.get("PATH") == null) try m.put("PATH", if (is_windows) "C:\\Windows\\System32" else "/usr/bin:/bin");
    return m;
}

/// An allocator that zeroes memory before it gives it back (freed, shrunk,
/// or moved), for what Chrome sends (a card a page posts can be in it): the
/// inbox's and the caller's copies. It never moves memory without
/// zeroing the old.
pub const Wiping = struct {
    child: Allocator,

    pub fn allocator(w: *Wiping) Allocator {
        return .{ .ptr = w, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        if (new_len < memory.len) std.crypto.secureZero(u8, memory[new_len..]);
        return w.child.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        // a move would leave the old bytes behind unwiped: alloc, copy, free instead
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        w.child.rawFree(memory, alignment, ret);
    }
};

/// Zeroes `bytes` (it may hold what was typed) and frees it.
fn wipeFree(gpa: Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const x = v orelse return null;
    return if (x == .object) x.object.get(name) else null;
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn deadline(io: Io, ms: u32) i96 {
    return Io.Clock.awake.now(io).nanoseconds + @as(i96, ms) * std.time.ns_per_ms;
}

/// Blocks until the child `pid` has ended, without reaping it: until it is
/// reaped, its pid and its process group id stay its own.
fn waitExited(pid: std.posix.pid_t) void {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.siginfo_t = undefined;
            while (true) switch (linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT, null))) {
                .INTR => continue,
                else => return,
            };
        },
        .macos => {
            // <sys/wait.h>: P_PID 1, WEXITED 0x4, WNOWAIT 0x20
            var info: [256]u8 align(16) = undefined;
            while (true) {
                if (darwin_waitid(1, @intCast(pid), &info, 0x4 | 0x20) == 0) return;
                if (std.c.errno(@as(c_int, -1)) != .INTR) return;
            }
        },
        else => {},
    }
}

extern "c" fn waitid(idtype: c_int, id: c_uint, infop: *anyopaque, options: c_int) c_int;
const darwin_waitid = if (builtin.os.tag == .macos) waitid else undefined;

/// Whether the pipe `f` has bytes to read, or its other end closed, within
/// `ms` (true: a read now returns at once).
fn readableWithin(io: Io, f: Io.File, ms: u32) bool {
    if (is_windows) {
        const until = deadline(io, ms);
        while (true) {
            var avail: u32 = 0;
            // fails when the writer is gone: the read then sees the end
            if (!win.PeekNamedPipe(f.handle, null, 0, null, &avail, null).toBool()) return true;
            if (avail > 0) return true;
            if (Io.Clock.awake.now(io).nanoseconds >= until) return false;
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    } else {
        var fds = [_]std.posix.pollfd{.{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, @intCast(ms)) catch return true;
        return n > 0;
    }
}

/// Windows: a job object that ends every process in it when terminated or
/// closed (keygate's own end included). Elsewhere it does nothing.
const Job = struct {
    handle: if (is_windows) ?windows.HANDLE else void = if (is_windows) null else {},

    fn create() Job {
        if (!is_windows) return .{};
        const h = win.CreateJobObjectW(null, null) orelse return .{};
        var info: win.ExtendedLimit = .{};
        info.basic.limit_flags = win.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!win.SetInformationJobObject(h, win.JobObjectExtendedLimitInformation, &info, @sizeOf(win.ExtendedLimit)).toBool()) {
            windows.CloseHandle(h);
            return .{};
        }
        return .{ .handle = h };
    }

    /// Puts `child`, spawned suspended, in the job and lets it run. If it
    /// can't go in the job it runs anyway (only it can be ended then).
    fn adopt(j: *Job, child: *const std.process.Child) void {
        if (!is_windows) return;
        if (j.handle) |h| {
            if (!win.AssignProcessToJobObject(h, child.id.?).toBool()) {
                windows.CloseHandle(h);
                j.handle = null;
            }
        }
        _ = win.ResumeThread(child.thread_handle);
    }

    fn kill(j: *const Job, process: ?std.process.Child.Id) void {
        if (!is_windows) return;
        if (j.handle) |h| {
            _ = win.TerminateJobObject(h, 1);
        } else if (process) |p| _ = win.TerminateProcess(p, 1);
    }

    fn close(j: *Job) void {
        if (!is_windows) return;
        if (j.handle) |h| {
            _ = win.TerminateJobObject(h, 1);
            windows.CloseHandle(h);
        }
        j.handle = null;
    }

    /// Waits up to `ms` for every process in the job to have ended.
    fn waitEmpty(j: *const Job, io: Io, ms: u32) bool {
        if (!is_windows) return true;
        const h = j.handle orelse return true;
        const until = deadline(io, ms);
        while (true) {
            var info: win.BasicAccounting = .{};
            if (!win.QueryInformationJobObject(h, win.JobObjectBasicAccountingInformation, &info, @sizeOf(win.BasicAccounting), null).toBool()) return true;
            if (info.active_processes == 0) return true;
            if (Io.Clock.awake.now(io).nanoseconds >= until) return false;
            io.sleep(.fromMilliseconds(20), .awake) catch return false;
        }
    }
};

/// Windows: an anonymous pipe; neither end is inherited by children unless
/// it is given to one (inherit_files).
const Pipe = struct {
    read: Io.File,
    write: Io.File,

    fn open() !Pipe {
        if (!is_windows) return error.Unsupported;
        var r: windows.HANDLE = undefined;
        var w: windows.HANDLE = undefined;
        if (!win.CreatePipe(&r, &w, null, 0).toBool()) return error.Unexpected;
        return .{ .read = .{ .handle = r, .flags = .{ .nonblocking = false } }, .write = .{ .handle = w, .flags = .{ .nonblocking = false } } };
    }
};

const windows = std.os.windows;

const win = struct {
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
    const JobObjectBasicAccountingInformation: c_int = 1;
    const JobObjectExtendedLimitInformation: c_int = 9;

    const BasicLimit = extern struct {
        per_process_user_time_limit: i64 = 0,
        per_job_user_time_limit: i64 = 0,
        limit_flags: u32 = 0,
        minimum_working_set_size: usize = 0,
        maximum_working_set_size: usize = 0,
        active_process_limit: u32 = 0,
        affinity: usize = 0,
        priority_class: u32 = 0,
        scheduling_class: u32 = 0,
    };

    const IoCounters = extern struct {
        read_operations: u64 = 0,
        write_operations: u64 = 0,
        other_operations: u64 = 0,
        read_bytes: u64 = 0,
        write_bytes: u64 = 0,
        other_bytes: u64 = 0,
    };

    const ExtendedLimit = extern struct {
        basic: BasicLimit = .{},
        io: IoCounters = .{},
        process_memory_limit: usize = 0,
        job_memory_limit: usize = 0,
        peak_process_memory_used: usize = 0,
        peak_job_memory_used: usize = 0,
    };

    const BasicAccounting = extern struct {
        total_user_time: i64 = 0,
        total_kernel_time: i64 = 0,
        this_period_total_user_time: i64 = 0,
        this_period_total_kernel_time: i64 = 0,
        total_page_fault_count: u32 = 0,
        total_processes: u32 = 0,
        active_processes: u32 = 0,
        total_terminated_processes: u32 = 0,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn QueryInformationJobObject(job: ?windows.HANDLE, class: c_int, info: *anyopaque, len: u32, ret_len: ?*u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, code: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateProcess(process: windows.HANDLE, code: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn PeekNamedPipe(pipe: windows.HANDLE, buf: ?*anyopaque, buf_len: u32, read: ?*u32, avail: ?*u32, left: ?*u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CreatePipe(read: *windows.HANDLE, write: *windows.HANDLE, attributes: ?*anyopaque, size: u32) callconv(.winapi) windows.BOOL;
};

// ---- tests ----

const browser = @import("browser.zig");
const testpage = @import("testpage.zig");
const t = std.testing;

test "messages are split at NUL; replies by id, events in order; an over-long one is dropped and said" {
    var b: Inbox = .{ .gpa = t.allocator };
    defer b.deinit();
    b.feed(t.io, "{\"id\":1,\"result\":{}}\x00{\"method\":\"Page.loadEventFired\",\"params\":{}}\x00{\"id\":2,\"res");
    const one = b.take(t.io, 1).?;
    defer t.allocator.free(one);
    try t.expectEqualStrings("{\"id\":1,\"result\":{}}", one);
    try t.expectEqual(null, b.take(t.io, 2));
    b.feed(t.io, "ult\":{}}\x00{\"method\":\"Target.targetInfoChanged\"}\x00");
    const two = b.take(t.io, 2).?;
    defer t.allocator.free(two);
    try t.expectEqualStrings("{\"id\":2,\"result\":{}}", two);
    const evs = try b.takeEvents(t.io, t.allocator);
    defer {
        for (evs) |e| t.allocator.free(e);
        t.allocator.free(evs);
    }
    try t.expectEqual(2, evs.len);
    try t.expect(std.mem.indexOf(u8, evs[0], "loadEventFired") != null);
    try t.expect(std.mem.indexOf(u8, evs[1], "targetInfoChanged") != null);
    // one longer than the whole backlog may be: skipped to its end, and
    // events fail from then on; replies still come
    const big = try t.allocator.alloc(u8, max_event_bytes / 2 + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    b.feed(t.io, "{\"method\":\"A\",\"params\":\"");
    b.feed(t.io, big);
    b.feed(t.io, big);
    b.feed(t.io, "\"}\x00{\"id\":3,\"result\":{}}\x00");
    const three = b.take(t.io, 3).?;
    defer t.allocator.free(three);
    try t.expectEqualStrings("{\"id\":3,\"result\":{}}", three);
    try t.expectError(error.EventsLost, b.takeEvents(t.io, t.allocator));
}

/// A stand-in Chrome at `dir`/fake-chrome: notes its arguments and
/// environment in args.txt and env.txt beside it, writes half a message
/// and ends (the reader has bytes in hand).
fn standIn(dir: std.Io.Dir) !void {
    try dir.writeFile(t.io, .{ .sub_path = "fake-chrome", .data = "#!/bin/sh\nd=\"$(dirname \"$0\")\"\nprintf '%s\\n' \"$@\" > \"$d/args.txt\"\nenv > \"$d/env.txt\"\nprintf '{\"id\":1,\"res' >&4\n" });
    var f = try dir.openFile(t.io, "fake-chrome", .{});
    defer f.close(t.io);
    try f.setPermissions(t.io, .fromMode(0o755));
}

test "a Chrome that ends at once fails the open and leaves nothing behind" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try standIn(tmp.dir);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    if (Session.open(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "fake-chrome" }), root, .{ .headless = true, .env = &env, .extra_args = &.{"--host-resolver-rules=MAP shop.test 127.0.0.1"} })) |s| {
        s.close();
        return error.TestUnexpectedResult;
    } else |e| try t.expectEqual(error.BrowserGone, e);
    // the flags it was given: a pipe, the profile, the caller's, and nothing else
    const args = try tmp.dir.readFileAlloc(t.io, "args.txt", a, .limited(1 << 20));
    const want = try std.fmt.allocPrint(a, "--remote-debugging-pipe\n--user-data-dir={s}\n--no-first-run\n--no-default-browser-check\n--disable-extensions\n--disable-sync\n--password-store=basic\n--use-mock-keychain\n--headless=new\n--host-resolver-rules=MAP shop.test 127.0.0.1\nabout:blank\n", .{root});
    try t.expectEqualStrings(want, args);
}

test "Chrome gets a small environment: no key log file, proxy, preload or keygate variable" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try standIn(tmp.dir);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", root);
    try env.put("LANG", "en_US.UTF-8");
    try env.put("TMPDIR", root);
    try env.put("DISPLAY", ":7");
    try env.put("SSLKEYLOGFILE", "/tmp/keys.log");
    try env.put("KEYGATE_STORE", "/tmp/store");
    try env.put("HTTPS_PROXY", "http://127.0.0.1:9");
    try env.put("https_proxy", "http://127.0.0.1:9");
    try env.put("ALL_PROXY", "http://127.0.0.1:9");
    try env.put("LD_PRELOAD", "/tmp/x.so");
    try env.put("DYLD_INSERT_LIBRARIES", "/tmp/x.dylib");
    try env.put("SOME_API_KEY", "secret");
    if (Session.open(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "fake-chrome" }), root, .{ .headless = false, .env = &env })) |s| {
        s.close();
        return error.TestUnexpectedResult;
    } else |_| {}
    const got = try tmp.dir.readFileAlloc(t.io, "env.txt", a, .limited(1 << 20));
    // what keygate passes, and what the shell itself sets
    const allowed = [_][]const u8{ "PATH", "HOME", "LANG", "TMPDIR", "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XAUTHORITY", "PWD", "OLDPWD", "SHLVL", "_" };
    var lines = std.mem.tokenizeScalar(u8, got, '\n');
    var seen_path = false;
    while (lines.next()) |l| {
        const name = l[0 .. std.mem.indexOfScalar(u8, l, '=') orelse l.len];
        for (allowed) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else {
            std.debug.print("\nChrome got {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
        if (std.mem.eql(u8, l, "PATH=/usr/bin:/bin")) seen_path = true;
    }
    try t.expect(seen_path);
    try t.expect(std.mem.indexOf(u8, got, "LANG=en_US.UTF-8") != null);
    // DISPLAY is a Linux window's; elsewhere it is not passed
    try t.expectEqual(builtin.os.tag == .linux, std.mem.indexOf(u8, got, "DISPLAY=:7") != null);
}

test "events fail closed: a message it can't read, or memory it can't get, loses events for good" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"params\":{}}", "{\"method\":", "[1]", "" }) |bad| {
        var s: Session = .{ .gpa = t.allocator, .io = t.io, .inbox = .{ .gpa = t.allocator } };
        defer s.inbox.deinit();
        s.inbox.feed(t.io, "{\"method\":\"Page.frameNavigated\",\"params\":{}}\x00");
        const one = try s.events(a);
        try t.expectEqual(1, one.len);
        try t.expectEqualStrings("Page.frameNavigated", one[0].method);
        s.inbox.feed(t.io, bad);
        s.inbox.feed(t.io, "\x00{\"method\":\"Page.frameNavigated\",\"params\":{}}\x00");
        try t.expectError(error.EventsLost, s.events(a));
        try t.expectError(error.EventsLost, s.events(a));
    }
    // out of memory after the backlog was taken: the next call says so
    var s: Session = .{ .gpa = t.allocator, .io = t.io, .inbox = .{ .gpa = t.allocator } };
    defer s.inbox.deinit();
    s.inbox.feed(t.io, "{\"method\":\"Page.frameNavigated\",\"params\":{}}\x00");
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, s.events(failing.allocator()));
    try t.expectError(error.EventsLost, s.events(a));
}

/// Stripe's public test card number: the only one the tests use.
const test_card = "4242424242424242";

/// The frame targets seen so far, by session: their address from the
/// latest Target.targetInfoChanged (a frame attaches before it navigates).
const Frame = struct { target: []const u8, session: []const u8, url: []const u8 };

fn noteFrames(a: Allocator, frames: *std.ArrayList(Frame), evs: []const Event) !void {
    for (evs) |e| {
        const info = field(e.params, "targetInfo");
        const id = str(field(info, "targetId")) orelse continue;
        if (std.mem.eql(u8, e.method, "Target.attachedToTarget")) {
            if (!std.mem.eql(u8, str(field(info, "type")) orelse "", "iframe")) continue;
            const sid = str(field(e.params, "sessionId")) orelse continue;
            try frames.append(a, .{ .target = try a.dupe(u8, id), .session = try a.dupe(u8, sid), .url = try a.dupe(u8, str(field(info, "url")) orelse "") });
        } else if (std.mem.eql(u8, e.method, "Target.targetInfoChanged")) {
            for (frames.items) |*f| if (std.mem.eql(u8, f.target, id)) {
                f.url = try a.dupe(u8, str(field(info, "url")) orelse "");
            };
        }
    }
}

/// `expr`'s value in `session`, by value (a test's own look).
fn evalIn(s: *Session, a: Allocator, session: []const u8, expr: []const u8) !std.json.Value {
    const params = try std.fmt.allocPrint(a, "{{\"expression\":{f},\"returnByValue\":true}}", .{std.json.fmt(expr, .{})});
    const res = try s.call(a, "Runtime.evaluate", params, session);
    return field(res, "result") orelse error.TestUnexpectedResult;
}

/// Types `text` into the first element matching `selector` in `session`'s
/// document: false when there is none (yet).
fn typeInto(s: *Session, a: Allocator, session: []const u8, selector: []const u8, text: []const u8) !bool {
    const doc = try s.call(a, "DOM.getDocument", "{}", session);
    const root = field(field(doc, "root"), "nodeId") orelse return false;
    const q = try s.call(a, "DOM.querySelector", try std.fmt.allocPrint(a, "{{\"nodeId\":{d},\"selector\":{f}}}", .{ root.integer, std.json.fmt(selector, .{}) }), session);
    const node = field(q, "nodeId") orelse return false;
    if (node.integer == 0) return false;
    _ = try s.call(a, "DOM.focus", try std.fmt.allocPrint(a, "{{\"nodeId\":{d}}}", .{node.integer}), session);
    _ = try s.call(a, "Input.insertText", try std.fmt.allocPrint(a, "{{\"text\":{f}}}", .{std.json.fmt(text, .{})}), session);
    return true;
}

test "a provider frame on another origin is its own target and takes typed text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    var snap = false;
    const chrome = (try browser.find(a, t.io, &env, null, &snap)) orelse return error.SkipZigTest;
    const shop = try testpage.Server.start(t.allocator, t.io);
    defer shop.stop();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // closed (and its profile's files let go) before the folder is removed
    const s = try Session.open(t.allocator, t.io, chrome, profile, .{ .headless = true, .env = &env, .extra_args = &.{testpage.resolver_rules} });
    defer s.close();
    const page = s.page_session;

    _ = try s.call(a, "Page.navigate", try std.fmt.allocPrint(a, "{{\"url\":\"http://shop.test:{d}/checkout\"}}", .{shop.shop}), page);
    const provider_host = try std.fmt.allocPrint(a, "http://pay.test:{d}/", .{shop.provider});
    var frames: std.ArrayList(Frame) = .empty;
    // the provider's frame: its own target, its address on the provider's port
    var waited: u32 = 0;
    const frame = while (waited < 15_000) : (waited += 50) {
        try noteFrames(a, &frames, try s.events(a));
        const found = for (frames.items) |f| {
            if (std.mem.startsWith(u8, f.url, provider_host)) break f;
        } else null;
        // a frame still loading can refuse DOM.focus (seen on CI's
        // machines): try again on the next turn
        if (found) |f| if (typeInto(s, a, f.session, "[autocomplete=cc-number]", test_card) catch |e| switch (e) {
            error.Cdp => false,
            else => return e,
        }) break f;
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    } else return error.TestUnexpectedResult;

    // read back inside the frame (the test's own look; the number itself is never printed)
    const v = try evalIn(s, a, frame.session, "document.querySelector('[autocomplete=cc-number]').value");
    const got = str(field(v, "value")) orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.endsWith(u8, got, "4242"));
    try t.expect(got.len == test_card.len);

    // the top page can't reach into the provider's frame
    const top = try evalIn(s, a, page, "document.getElementById('pay').contentDocument");
    try t.expectEqualStrings("null", str(field(top, "subtype")) orelse "");
}

test "a signal while a window is open ends the browser's group and keygate goes on; while it starts, the browser is ended once it has started" {
    if (is_windows) return error.SkipZigTest;
    const self: std.posix.pid_t = if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const H = struct {
        /// A stand-in browser's group: a shell leading it (its pid is the
        /// group's), and in it the "browser" and a helper, the shell's
        /// children, not this process's: once the group is ended they are
        /// reaped by the system, so whether they have ended is whether
        /// kill(pid, 0) still finds them (Linux and macOS alike).
        fn spawn(d: []const u8, name: []const u8, browser_pid: *std.posix.pid_t, helper: *std.posix.pid_t) !std.process.Child {
            var pb: [512]u8 = undefined;
            const file = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name });
            var c = try std.process.spawn(t.io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 600 & b=$!; sleep 600 & echo \"$b $!\" > \"$0.tmp\"; mv \"$0.tmp\" \"$0\"; wait", file }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
            errdefer {
                std.posix.kill(-c.id.?, .KILL) catch {};
                _ = c.wait(t.io) catch {};
            }
            var waited: u32 = 0;
            while (waited < 5000) : (waited += 10) {
                var b: [64]u8 = undefined;
                const got = Io.Dir.cwd().readFile(t.io, file, &b) catch {
                    t.io.sleep(.fromMilliseconds(10), .awake) catch {};
                    continue;
                };
                var it = std.mem.tokenizeAny(u8, got, " \n");
                browser_pid.* = try std.fmt.parseInt(std.posix.pid_t, it.next() orelse return error.NoHelper, 10);
                helper.* = try std.fmt.parseInt(std.posix.pid_t, it.next() orelse return error.NoHelper, 10);
                return c;
            }
            return error.NoHelper;
        }
        /// Gone within `ms` (ended and reaped).
        fn ended(pid: std.posix.pid_t, ms: u32) bool {
            var waited: u32 = 0;
            while (true) : (waited += 10) {
                std.posix.kill(pid, @enumFromInt(0)) catch |e| switch (e) {
                    error.ProcessNotFound => return true,
                    else => {},
                };
                if (waited >= ms) return false;
                t.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
        fn asked() bool {
            var waited: u32 = 0;
            while (!ending.wasAsked() and waited < 2000) : (waited += 10) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
            return ending.wasAsked();
        }
        fn reap(c: *std.process.Child) void {
            std.posix.kill(-c.id.?, .KILL) catch {};
            _ = c.wait(t.io) catch {};
        }
    };
    var browser_pid: std.posix.pid_t = 0;
    var helper: std.posix.pid_t = 0;

    // open: the signal ends the browser and its helper; keygate lives on
    ending.begin();
    var c1 = try H.spawn(dir, "c1", &browser_pid, &helper);
    defer H.reap(&c1);
    ending.started(c1.id.?);
    try std.posix.kill(self, .TERM);
    try t.expect(H.asked());
    try t.expect(H.ended(browser_pid, 5000));
    try t.expect(H.ended(helper, 5000));
    ending.stopped(c1.id.?);
    ending.end();
    // which signal it was: keygate ends by it once the window is closed
    try t.expectEqual(std.posix.SIG.TERM, ending.signal().?);

    // a signal while the browser starts: noted, and the browser is ended
    // as soon as it has started
    ending.begin();
    try t.expect(!ending.wasAsked());
    try t.expect(ending.signal() == null);
    try std.posix.kill(self, .INT);
    try t.expect(H.asked());
    var c2 = try H.spawn(dir, "c2", &browser_pid, &helper);
    defer H.reap(&c2);
    ending.started(c2.id.?);
    try t.expect(H.ended(browser_pid, 5000));
    try t.expect(H.ended(helper, 5000));
    ending.stopped(c2.id.?);
    ending.end();
    try t.expectEqual(std.posix.SIG.INT, ending.signal().?);

    // being closed (about to be reaped): its group is not signalled
    ending.begin();
    var c3 = try H.spawn(dir, "c3", &browser_pid, &helper);
    defer H.reap(&c3);
    ending.started(c3.id.?);
    ending.stopped(c3.id.?);
    try std.posix.kill(self, .HUP);
    try t.expect(H.asked());
    try t.expect(!H.ended(browser_pid, 300));
    try t.expect(!H.ended(helper, 0));
    ending.end();
    try t.expectEqual(std.posix.SIG.HUP, ending.signal().?);

    // SIGHUP ignored before (nohup) stays ignored, during and after;
    // SIGTERM and SIGINT ignored before are caught all the same (the
    // watch's SIGTERM must close the window), and ignored again after
    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.HUP, &ign, null);
    defer std.posix.sigaction(.HUP, &dfl, null);
    var now: std.posix.Sigaction = undefined;
    ending.begin();
    std.posix.sigaction(.HUP, null, &now);
    try t.expect(now.handler.handler == std.posix.SIG.IGN);
    std.posix.sigaction(.TERM, null, &now);
    try t.expect(now.handler.handler != std.posix.SIG.DFL and now.handler.handler != std.posix.SIG.IGN);
    ending.end();
    std.posix.sigaction(.HUP, null, &now);
    try t.expect(now.handler.handler == std.posix.SIG.IGN);
    std.posix.sigaction(.TERM, null, &now);
    try t.expect(now.handler.handler == std.posix.SIG.DFL);

    std.posix.sigaction(.TERM, &ign, null);
    std.posix.sigaction(.INT, &ign, null);
    defer std.posix.sigaction(.TERM, &dfl, null);
    defer std.posix.sigaction(.INT, &dfl, null);
    ending.begin();
    std.posix.sigaction(.TERM, null, &now);
    try t.expect(now.handler.handler != std.posix.SIG.DFL and now.handler.handler != std.posix.SIG.IGN);
    std.posix.sigaction(.INT, null, &now);
    try t.expect(now.handler.handler != std.posix.SIG.DFL and now.handler.handler != std.posix.SIG.IGN);
    var c4 = try H.spawn(dir, "c4", &browser_pid, &helper);
    defer H.reap(&c4);
    ending.started(c4.id.?);
    try std.posix.kill(self, .TERM);
    try t.expect(H.asked());
    try t.expect(H.ended(browser_pid, 5000));
    ending.stopped(c4.id.?);
    ending.end();
    try t.expectEqual(std.posix.SIG.TERM, ending.signal().?);
    std.posix.sigaction(.TERM, null, &now);
    try t.expect(now.handler.handler == std.posix.SIG.IGN);
}
