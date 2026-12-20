//! A headless Chrome driven over the DevTools protocol through a pipe
//! (`--remote-debugging-pipe`), never a network port: Chrome reads commands
//! on fd 3 and writes replies on fd 4 on POSIX; on Windows it is given two
//! inherited pipe handles by value (`--remote-debugging-io-pipes=READ,WRITE`)
//! and runs in a job object with its helpers (proc.zig). Each message is
//! JSON followed by one NUL byte, both ways.
const std = @import("std");
const builtin = @import("builtin");
const jv = @import("jv.zig");
const util = @import("util.zig");
const page = @import("page.zig");
const proc = @import("proc.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// A JavaScript dialog the page opened (answered at once); `url`: of the
/// frame that opened it.
pub const Dialog = struct {
    kind: []u8,
    message: []u8,
    session: []u8,
    url: []u8,
    answered: bool = false,

    pub fn free(d: Dialog, gpa: Allocator) void {
        gpa.free(d.kind);
        gpa.free(d.message);
        gpa.free(d.session);
        gpa.free(d.url);
    }
};

/// A tab (or window) a page opened. It starts paused; the reader lets it
/// go on with every request held back, takes the address of its first
/// one, fails it and closes the tab: it loads nothing.
pub const Tab = struct {
    session: []u8,
    target: []u8,
    /// Where it was going (owned; empty until its first request).
    url: []u8 = &.{},
    request: []u8 = &.{},
    state: enum { new, running, blocked, closing } = .new,

    fn free(x: Tab, gpa: Allocator) void {
        gpa.free(x.session);
        gpa.free(x.target);
        gpa.free(x.url);
        gpa.free(x.request);
    }
};

/// Ids at or above this are the reader's own commands (dialog answers,
/// new tabs); their replies are dropped. (Chrome takes ids up to 2^31 - 1
/// only.)
const own_ids: u32 = 1 << 30;

/// Replies by id. Of the events, only the main frame's loading, JavaScript
/// dialogs, refused downloads and new tabs are kept.
pub const Inbox = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    replies: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    /// The top document's frame id, once known (owned).
    main_frame: []u8 = &.{},
    /// Event numbers of the main frame's last load start and stop.
    seq: u32 = 0,
    started_at: u32 = 0,
    stopped_at: u32 = 0,
    dialogs: std.ArrayList(Dialog) = .empty,
    /// Addresses of downloads the browser refused (owned).
    downloads: std.ArrayList([]u8) = .empty,
    /// The page harness drives (owned); every other page is a new tab.
    main_target: []u8 = &.{},
    tabs: std.ArrayList(Tab) = .empty,
    /// Bytes of a message not yet ended by its NUL.
    partial: std.ArrayList(u8) = .empty,
    /// The pipe closed: Chrome is gone.
    closed: std.atomic.Value(bool) = .init(false),

    pub fn deinit(b: *Inbox) void {
        var it = b.replies.valueIterator();
        while (it.next()) |v| b.gpa.free(v.*);
        b.replies.deinit(b.gpa);
        b.partial.deinit(b.gpa);
        for (b.dialogs.items) |d| d.free(b.gpa);
        b.dialogs.deinit(b.gpa);
        for (b.downloads.items) |u| b.gpa.free(u);
        b.downloads.deinit(b.gpa);
        for (b.tabs.items) |x| x.free(b.gpa);
        b.tabs.deinit(b.gpa);
        b.gpa.free(b.main_target);
        if (b.main_frame.len > 0) b.gpa.free(b.main_frame);
    }

    /// Whether the main frame is loading, and the number of the last event.
    pub fn loading(b: *Inbox, io: Io) struct { busy: bool, started_at: u32, seq: u32 } {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        return .{ .busy = b.started_at > b.stopped_at, .started_at = b.started_at, .seq = b.seq };
    }

    fn event(b: *Inbox, io: Io, msg: []const u8) void {
        const watched = [_][]const u8{ "Page.frameStartedLoading", "Page.frameStoppedLoading", "Page.javascriptDialogOpening", "Browser.downloadWillBegin", "Target.attachedToTarget", "Target.detachedFromTarget", "Fetch.requestPaused" };
        const m = for (watched) |w| {
            if (std.mem.indexOf(u8, msg[0..@min(msg.len, 64)], w) != null) break w;
        } else return;
        var arena_state: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena_state.deinit();
        const v = jv.parse(arena_state.allocator(), msg) orelse return;
        if (!std.mem.eql(u8, jv.str(jv.get(v, "method")) orelse "", m)) return;
        const params = jv.get(v, "params");
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.seq += 1;
        if (std.mem.eql(u8, m, "Browser.downloadWillBegin")) {
            // refused (Browser.setDownloadBehavior deny): only said
            const url = b.gpa.dupe(u8, util.cut(jv.str(jv.get(params, "url")) orelse "", 2000)) catch return;
            b.downloads.append(b.gpa, url) catch b.gpa.free(url);
            return;
        }
        if (m[0] == 'T' or m[0] == 'F') return b.tabEvent(m, v, params);
        if (m[5] == 'j') {
            const kind = b.gpa.dupe(u8, jv.str(jv.get(params, "type")) orelse "dialog") catch return;
            const message = b.gpa.dupe(u8, util.cut(jv.str(jv.get(params, "message")) orelse "", 2000)) catch return b.gpa.free(kind);
            const session = b.gpa.dupe(u8, jv.str(jv.get(v, "sessionId")) orelse "") catch {
                b.gpa.free(kind);
                return b.gpa.free(message);
            };
            const url = b.gpa.dupe(u8, util.cut(jv.str(jv.get(params, "url")) orelse "", 2000)) catch {
                b.gpa.free(kind);
                b.gpa.free(message);
                return b.gpa.free(session);
            };
            const d: Dialog = .{ .kind = kind, .message = message, .session = session, .url = url };
            b.dialogs.append(b.gpa, d) catch d.free(b.gpa);
            return;
        }
        const frame = jv.str(jv.get(params, "frameId")) orelse return;
        if (b.main_frame.len > 0 and !std.mem.eql(u8, frame, b.main_frame)) return;
        if (m[10] == 'S' and m[11] == 't' and m[12] == 'a') b.started_at = b.seq else b.stopped_at = b.seq;
    }

    /// A new tab attached (paused), detached (gone), or its request held.
    /// Under the mutex.
    fn tabEvent(b: *Inbox, m: []const u8, v: jv.Value, params: ?jv.Value) void {
        if (std.mem.eql(u8, m, "Target.attachedToTarget")) {
            const target = jv.str(jv.at(params, &.{ "targetInfo", "targetId" })) orelse return;
            const kind = jv.str(jv.at(params, &.{ "targetInfo", "type" })) orelse return;
            const session = jv.str(jv.get(params, "sessionId")) orelse return;
            // harness's own page (attached twice: by harness, and as one
            // that was there when new ones began to be watched)
            if (!std.mem.eql(u8, kind, "page") or std.mem.eql(u8, target, b.main_target)) return;
            const x: Tab = .{ .session = b.gpa.dupe(u8, session) catch return, .target = b.gpa.dupe(u8, target) catch return };
            b.tabs.append(b.gpa, x) catch x.free(b.gpa);
            return;
        }
        const session = (if (m[0] == 'F') jv.str(jv.get(v, "sessionId")) else jv.str(jv.get(params, "sessionId"))) orelse return;
        const x = for (b.tabs.items) |*x| {
            if (std.mem.eql(u8, x.session, session)) break x;
        } else return;
        if (m[0] == 'F') {
            const request = jv.str(jv.get(params, "requestId")) orelse return;
            if (x.state != .running) return;
            if (x.url.len == 0) x.url = b.gpa.dupe(u8, util.cut(jv.str(jv.at(params, &.{ "request", "url" })) orelse "", 2000)) catch return;
            x.request = b.gpa.dupe(u8, request) catch return;
            x.state = .blocked;
        } else x.state = .closing;
    }

    /// The new tabs a page opened since the last call: closed or being
    /// closed, or let go without a request yet (the caller closes those).
    /// Ones still paused stay for the reader. Free with `freeTabs`.
    pub fn takeTabs(b: *Inbox, io: Io, gpa: Allocator) ![]Tab {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        var out: std.ArrayList(Tab) = .empty;
        errdefer out.deinit(gpa);
        var i: usize = 0;
        while (i < b.tabs.items.len) {
            if (b.tabs.items[i].state == .new) {
                i += 1;
                continue;
            }
            try out.append(gpa, b.tabs.items[i]);
            _ = b.tabs.orderedRemove(i);
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn freeTabs(b: *Inbox, gpa: Allocator, list: []Tab) void {
        for (list) |x| x.free(b.gpa);
        gpa.free(list);
    }

    /// The dialogs answered since the last call; the caller frees each
    /// (Dialog.free, with the inbox's allocator).
    pub fn takeDialogs(b: *Inbox, io: Io, gpa: Allocator) ![]Dialog {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        var out: std.ArrayList(Dialog) = .empty;
        var i: usize = 0;
        while (i < b.dialogs.items.len) {
            if (!b.dialogs.items[i].answered) {
                i += 1;
                continue;
            }
            try out.append(gpa, b.dialogs.orderedRemove(i));
        }
        return out.items;
    }

    /// The addresses of the downloads refused since the last call; the
    /// caller frees each and the list with `gpa`.
    pub fn takeDownloads(b: *Inbox, io: Io, gpa: Allocator) ![][]u8 {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        const out = try gpa.dupe([]u8, b.downloads.items);
        b.downloads.clearRetainingCapacity();
        return out;
    }

    /// Splits `bytes` into messages and keeps the replies among them.
    pub fn feed(b: *Inbox, io: Io, bytes: []const u8) void {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, 0)) |end| {
            if (b.partial.items.len > 0) {
                b.addPartial(rest[0..end]);
                b.keep(io, b.partial.items);
                // a reply may hold cookies: none left behind
                std.crypto.secureZero(u8, b.partial.items);
                b.partial.clearRetainingCapacity();
            } else b.keep(io, rest[0..end]);
            rest = rest[end + 1 ..];
        }
        b.addPartial(rest);
    }

    /// `bytes` after the message put together so far; a buffer outgrown is
    /// zeroed before it is freed.
    fn addPartial(b: *Inbox, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const need = b.partial.items.len + bytes.len;
        if (need > b.partial.capacity) {
            const bigger = b.gpa.alloc(u8, @max(need, b.partial.capacity * 2)) catch return;
            @memcpy(bigger[0..b.partial.items.len], b.partial.items);
            const len = b.partial.items.len;
            std.crypto.secureZero(u8, b.partial.allocatedSlice());
            b.partial.deinit(b.gpa);
            b.partial = .fromOwnedSlice(bigger);
            b.partial.items.len = len;
        }
        b.partial.appendSliceAssumeCapacity(bytes);
    }

    fn keep(b: *Inbox, io: Io, msg: []const u8) void {
        const id = replyId(msg) orelse return b.event(io, msg);
        if (id >= own_ids) return;
        const copy = b.gpa.dupe(u8, msg) catch return;
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        const old = b.replies.fetchPut(b.gpa, id, copy) catch {
            b.gpa.free(copy);
            return;
        };
        if (old) |kv| b.gpa.free(kv.value);
    }

    /// The reply with `id`, if it came; the caller frees it.
    pub fn take(b: *Inbox, io: Io, id: u32) ?[]u8 {
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        const kv = b.replies.fetchRemove(id) orelse return null;
        return kv.value;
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

const Pid = if (is_windows) usize else std.posix.pid_t;

pub const Error = error{ Cdp, Script, Timeout, Stopped, BrowserGone, Unsupported, NoPage };

pub const Session = struct {
    gpa: Allocator,
    io: Io,
    stop: *std.atomic.Value(bool),
    /// How long one call may take.
    timeout_ms: u32,
    /// No wait goes on past this (`Io.Clock.awake`), however long its own
    /// limit: the end of the action under way (see `endBy`); null: none.
    end_ns: ?i96 = null,
    pid: Pid = 0,
    child: std.process.Child = undefined,
    /// `child` is set: there is a process to end.
    spawned: bool = false,
    /// Windows: the browser and its helpers. Kept until `destroy`, so what
    /// is left in it after `close` can be looked at (tests).
    job: proc.Job = .{},
    /// The browser was reaped: its pid and group id may be another's now.
    reaped: std.atomic.Value(bool) = .init(false),
    /// Group signals sent after that (must stay 0).
    late_signals: std.atomic.Value(u32) = .init(0),
    to_chrome: ?Io.File = null,
    from_chrome: ?Io.File = null,
    reader: ?std.Thread = null,
    inbox: Inbox,
    next_id: u32 = 1,
    /// The reader's own command ids (see own_ids).
    own_id: u32 = 0,
    write_mutex: Io.Mutex = .init,
    /// The page's session id (flat mode).
    page_session: []u8 = &.{},
    ended: std.atomic.Value(bool) = .init(false),
    closed: bool = false,
    /// The message of the last `error.Cdp` or `error.Script`.
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    pub fn lastError(s: *const Session) []const u8 {
        return s.err_buf[0..s.err_len];
    }

    /// Every wait from now on ends within `ms`, however many an action
    /// takes; null: each by its own limit only.
    pub fn endBy(s: *Session, ms: ?u32) void {
        s.end_ns = if (ms) |x| deadline(s.io, x) else null;
    }

    /// When a wait of `ms` must end: then, or at `end_ns` if sooner.
    fn waitEnd(s: *const Session, ms: u32) i96 {
        const d = deadline(s.io, ms);
        return if (s.end_ns) |e| @min(d, e) else d;
    }

    fn setError(s: *Session, msg: []const u8) void {
        const m = util.cut(msg, s.err_buf.len);
        @memcpy(s.err_buf[0..m.len], m);
        s.err_len = m.len;
    }

    pub const Options = struct {
        /// The browser's whole environment.
        env: page.BrowserEnv = .{},
        /// Chrome's "continue where you left off" (--restore-last-session):
        /// cookies that end with the session are kept for the next. The
        /// caller removes the tabs it would bring back (see
        /// forgetLastTabs).
        keep_session: bool = false,
    };

    /// Starts `browser` with `profile_dir` and attaches to its page.
    pub fn open(gpa: Allocator, io: Io, browser: []const u8, profile_dir: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32, opts: Options) !*Session {
        const s = try gpa.create(Session);
        s.* = .{ .gpa = gpa, .io = io, .stop = stop, .timeout_ms = timeout_ms, .inbox = .{ .gpa = gpa } };
        // whatever fails, the browser is ended and all of it freed
        s.start(browser, profile_dir, opts) catch |e| {
            s.destroy();
            return e;
        };
        return s;
    }

    fn start(s: *Session, browser: []const u8, profile_dir: []const u8, opts: Options) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        if (is_windows) try s.spawnWindows(a, browser, profile_dir, opts) else try s.spawnPosix(a, browser, profile_dir, opts);
        s.reader = try std.Thread.spawn(.{}, readLoop, .{s});
        try s.attach();
    }

    fn spawnPosix(s: *Session, a: Allocator, browser: []const u8, profile_dir: []const u8, opts: Options) !void {
        // our stdin pipe becomes Chrome's fd 3, our stdout pipe its fd 4
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ "/bin/sh", "-c", "exec \"$@\" 3<&0 4>&1 0</dev/null 1>/dev/null", "sh", browser });
        try argv.appendSlice(a, &page.browser_flags);
        if (opts.keep_session) try argv.append(a, "--restore-last-session");
        try argv.appendSlice(a, &.{ "--remote-debugging-pipe", try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile_dir}), "about:blank" });
        var vars = try opts.env.map(a);
        s.child = try std.process.spawn(s.io, .{
            .argv = argv.items,
            .environ_map = &vars,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = if (is_windows) null else 0,
        });
        s.spawned = true;
        s.pid = s.child.id.?;
        // the pipes are ours: `wait` must not close them under the reader
        s.to_chrome = s.child.stdin;
        s.from_chrome = s.child.stdout;
        s.child.stdin = null;
        s.child.stdout = null;
    }

    /// Windows has no inherited file descriptors 3 and 4: Chrome is given
    /// the handles of its two pipe ends by value, inherited by it alone
    /// (`inherit_files`), and runs in a job before it can start a helper.
    fn spawnWindows(s: *Session, a: Allocator, browser: []const u8, profile_dir: []const u8, opts: Options) !void {
        const commands = try proc.Pipe.open();
        const replies = proc.Pipe.open() catch |e| {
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
        try argv.append(a, browser);
        try argv.appendSlice(a, &page.browser_flags);
        if (opts.keep_session) try argv.append(a, "--restore-last-session");
        try argv.appendSlice(a, &.{
            "--remote-debugging-pipe",
            try std.fmt.allocPrint(a, "--remote-debugging-io-pipes={d},{d}", .{ @intFromPtr(commands.read.handle), @intFromPtr(replies.write.handle) }),
            try std.fmt.allocPrint(a, "--user-data-dir={s}", .{profile_dir}),
            "about:blank",
        });
        var vars = try opts.env.map(a);
        s.job = proc.Job.create();
        s.child = try std.process.spawn(s.io, .{
            .argv = argv.items,
            .environ_map = &vars,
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

    fn attach(s: *Session) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // the first page may take a moment to appear
        const until = s.waitEnd(s.timeout_ms);
        const target = outer: while (true) {
            const res = try s.callIn(a, "Target.getTargets", "{}", null);
            if (jv.arr(jv.get(res, "targetInfos"))) |infos| for (infos) |info| {
                if (!std.mem.eql(u8, jv.str(jv.get(info, "type")) orelse "", "page")) continue;
                if (jv.str(jv.get(info, "targetId"))) |id| break :outer id;
            };
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.NoPage;
            s.io.sleep(.fromMilliseconds(50), .awake) catch {};
        };
        {
            const copy = try s.gpa.dupe(u8, target);
            s.inbox.mutex.lockUncancelable(s.io);
            defer s.inbox.mutex.unlock(s.io);
            s.inbox.main_target = copy;
        }
        // no page may save a file: downloads are refused, and said
        _ = try s.callIn(a, "Browser.setDownloadBehavior", "{\"behavior\":\"deny\",\"eventsEnabled\":true}", null);
        // every tab or window a page opens is seen, paused at its start
        _ = try s.callIn(a, "Target.setAutoAttach", "{\"autoAttach\":true,\"waitForDebuggerOnStart\":true,\"flatten\":true,\"filter\":[{\"type\":\"page\"}]}", null);
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"targetId\":");
        try util.jsonString(&p, a, target);
        try p.appendSlice(a, ",\"flatten\":true}");
        const res = try s.callIn(a, "Target.attachToTarget", p.items, null);
        const sid = jv.str(jv.get(res, "sessionId")) orelse return error.NoPage;
        s.page_session = try s.gpa.dupe(u8, sid);
        _ = try s.call(a, "Page.enable", "{}");
        _ = try s.call(a, "Runtime.enable", "{}");
        const tree = try s.call(a, "Page.getFrameTree", "{}");
        const fid = jv.str(jv.at(tree, &.{ "frameTree", "frame", "id" })) orelse return error.NoPage;
        const copy = try s.gpa.dupe(u8, fid);
        s.inbox.mutex.lockUncancelable(s.io);
        defer s.inbox.mutex.unlock(s.io);
        s.inbox.main_frame = copy;
    }

    fn readLoop(s: *Session) void {
        const f = s.from_chrome.?;
        var buf: [64 * 1024]u8 = undefined;
        while (!s.ended.load(.acquire)) {
            // a stop ends the browser at once, whatever is waiting on it
            if (s.stop.load(.acquire)) s.killGroup();
            if (!proc.readableWithin(s.io, f, 50)) continue;
            const got = f.readStreaming(s.io, &.{&buf}) catch break;
            if (got == 0) break;
            s.inbox.feed(s.io, buf[0..got]);
            // what was read may be a reply holding cookies
            std.crypto.secureZero(u8, buf[0..got]);
            s.answerDialogs();
            s.handleTabs();
        }
        s.inbox.closed.store(true, .release);
    }

    /// A dialog blocks the page's scripts until it is answered: alerts and
    /// leaving the page (beforeunload) are accepted, confirm and prompt
    /// dismissed. From the reader thread, without waiting for the reply.
    fn answerDialogs(s: *Session) void {
        s.inbox.mutex.lockUncancelable(s.io);
        defer s.inbox.mutex.unlock(s.io);
        for (s.inbox.dialogs.items) |*d| {
            if (d.answered) continue;
            d.answered = true;
            const accept = std.mem.eql(u8, d.kind, "alert") or std.mem.eql(u8, d.kind, "beforeunload");
            s.sendOwn("Page.handleJavaScriptDialog", if (accept) "{\"accept\":true}" else "{\"accept\":false}", if (d.session.len > 0) d.session else null);
        }
    }

    /// New tabs: a paused one goes on with its requests held back (so the
    /// page that opened it isn't held up), one whose first request came is
    /// closed without it. From the reader thread, without waiting.
    fn handleTabs(s: *Session) void {
        s.inbox.mutex.lockUncancelable(s.io);
        defer s.inbox.mutex.unlock(s.io);
        for (s.inbox.tabs.items) |*x| switch (x.state) {
            .new => {
                s.sendOwn("Fetch.enable", "{\"patterns\":[{\"urlPattern\":\"*\"}]}", x.session);
                s.sendOwn("Runtime.runIfWaitingForDebugger", "{}", x.session);
                x.state = .running;
            },
            .blocked => {
                var p: std.ArrayList(u8) = .empty;
                defer p.deinit(s.gpa);
                p.appendSlice(s.gpa, "{\"requestId\":") catch continue;
                util.jsonString(&p, s.gpa, x.request) catch continue;
                p.appendSlice(s.gpa, ",\"errorReason\":\"BlockedByClient\"}") catch continue;
                s.sendOwn("Fetch.failRequest", p.items, x.session);
                p.clearRetainingCapacity();
                p.appendSlice(s.gpa, "{\"targetId\":") catch continue;
                util.jsonString(&p, s.gpa, x.target) catch continue;
                p.append(s.gpa, '}') catch continue;
                s.sendOwn("Target.closeTarget", p.items, null);
                x.state = .closing;
            },
            .running, .closing => {},
        };
    }

    /// A command of the reader's own (its reply is dropped).
    fn sendOwn(s: *Session, method: []const u8, params_json: []const u8, sid: ?[]const u8) void {
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(s.gpa);
        s.own_id +%= 1;
        msg.print(s.gpa, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}", .{ own_ids + (s.own_id & 0x3fff_ffff), method, params_json }) catch return;
        if (sid) |x| {
            msg.appendSlice(s.gpa, ",\"sessionId\":") catch return;
            util.jsonString(&msg, s.gpa, x) catch return;
        }
        msg.appendSlice(s.gpa, "}\x00") catch return;
        s.write_mutex.lockUncancelable(s.io);
        defer s.write_mutex.unlock(s.io);
        if (s.to_chrome) |f| f.writeStreamingAll(s.io, msg.items) catch {};
    }

    fn killGroup(s: *Session) void {
        if (is_windows) {
            if (s.spawned) s.job.kill(s.child.id);
        } else {
            if (s.pid == 0) return;
            s.signalGroup();
            std.posix.kill(s.pid, .KILL) catch {};
        }
    }

    /// SIGKILL to the browser's process group; on Windows, its job (a
    /// handle of ours, so never another's processes).
    fn signalGroup(s: *Session) void {
        if (is_windows) {
            s.job.kill(null);
        } else {
            if (s.reaped.load(.acquire)) _ = s.late_signals.fetchAdd(1, .acq_rel);
            std.posix.kill(-s.pid, .KILL) catch {};
        }
    }

    /// A method on the page; returns its `result`.
    pub fn call(s: *Session, arena: Allocator, method: []const u8, params_json: []const u8) !jv.Value {
        return s.callWith(arena, method, params_json, s.page_session, false);
    }

    /// `call` for a reply that holds secrets (Network.getAllCookies): the
    /// reply as it came is zeroed before it is freed; what it is parsed
    /// into is `arena`'s (one that zeroes what it frees: spend.ZeroOnFree).
    pub fn callWiped(s: *Session, arena: Allocator, method: []const u8, params_json: []const u8) !jv.Value {
        return s.callWith(arena, method, params_json, s.page_session, true);
    }

    /// A method on the browser (`sid` null) or a session; returns its
    /// `result`. A reply with `error` is error.Cdp (see lastError).
    pub fn callIn(s: *Session, arena: Allocator, method: []const u8, params_json: []const u8, sid: ?[]const u8) !jv.Value {
        return s.callWith(arena, method, params_json, sid, false);
    }

    fn callWith(s: *Session, arena: Allocator, method: []const u8, params_json: []const u8, sid: ?[]const u8, wipe: bool) !jv.Value {
        if (s.stop.load(.acquire)) return error.Stopped;
        if (s.inbox.closed.load(.acquire) or s.closed) return error.BrowserGone;
        const id = s.next_id;
        s.next_id += 1;
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(s.gpa);
        try msg.print(s.gpa, "{{\"id\":{d},\"method\":", .{id});
        try util.jsonString(&msg, s.gpa, method);
        try msg.appendSlice(s.gpa, ",\"params\":");
        try msg.appendSlice(s.gpa, params_json);
        if (sid) |x| if (x.len > 0) {
            try msg.appendSlice(s.gpa, ",\"sessionId\":");
            try util.jsonString(&msg, s.gpa, x);
        };
        try msg.appendSlice(s.gpa, "}\x00");
        {
            s.write_mutex.lockUncancelable(s.io);
            defer s.write_mutex.unlock(s.io);
            const f = s.to_chrome orelse return error.BrowserGone;
            f.writeStreamingAll(s.io, msg.items) catch return error.BrowserGone;
        }
        const until = s.waitEnd(s.timeout_ms);
        while (true) {
            if (s.inbox.take(s.io, id)) |reply| {
                defer {
                    if (wipe) std.crypto.secureZero(u8, reply);
                    s.gpa.free(reply);
                }
                const v = jv.parse(arena, reply) orelse return error.Cdp;
                if (jv.get(v, "error")) |e| {
                    s.setError(jv.str(jv.get(e, "message")) orelse "error");
                    return error.Cdp;
                }
                return jv.get(v, "result") orelse .{ .object = .empty };
            }
            if (s.stop.load(.acquire)) return error.Stopped;
            if (s.inbox.closed.load(.acquire)) return error.BrowserGone;
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.Timeout;
            s.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }

    /// Runs `expr` in the page and returns its value as JSON; an exception
    /// is error.Script.
    pub fn evaluate(s: *Session, arena: Allocator, expr: []const u8) ![]const u8 {
        return s.evaluateIn(arena, expr, null);
    }

    /// Like evaluate, but in a fresh isolated world of the top document:
    /// the page's own scripts can't see it or change the globals it uses
    /// (prototypes, `location`); the DOM is shared.
    pub fn evaluateIsolated(s: *Session, arena: Allocator, expr: []const u8) ![]const u8 {
        const tree = try s.call(arena, "Page.getFrameTree", "{}");
        const fid = jv.str(jv.at(tree, &.{ "frameTree", "frame", "id" })) orelse return error.NoPage;
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(arena, "{\"frameId\":");
        try util.jsonString(&p, arena, fid);
        try p.appendSlice(arena, ",\"worldName\":\"harness\"}");
        const w = try s.call(arena, "Page.createIsolatedWorld", p.items);
        const ctx = jv.int(jv.get(w, "executionContextId")) orelse return error.NoPage;
        return s.evaluateIn(arena, expr, ctx);
    }

    fn evaluateIn(s: *Session, arena: Allocator, expr: []const u8, context: ?i64) ![]const u8 {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(arena, "{\"expression\":");
        try util.jsonString(&p, arena, expr);
        if (context) |c| try p.print(arena, ",\"contextId\":{d}", .{c});
        try p.appendSlice(arena, ",\"returnByValue\":true,\"awaitPromise\":true}");
        const res = try s.call(arena, "Runtime.evaluate", p.items);
        if (jv.get(res, "exceptionDetails")) |ex| {
            const text = jv.str(jv.at(ex, &.{ "exception", "description" })) orelse jv.str(jv.get(ex, "text")) orelse "exception";
            s.setError(text);
            return error.Script;
        }
        const v = jv.at(res, &.{ "result", "value" }) orelse return "null";
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(v, .{})});
    }

    /// Loads `url` and waits until the new document has loaded.
    pub fn navigate(s: *Session, arena: Allocator, url: []const u8) !void {
        // a mark on the old document, in harness's own world: gone once the
        // new one is there, and no page can set it
        _ = s.evaluateIsolated(arena, "window.__hxOld = true") catch {};
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(arena, "{\"url\":");
        try util.jsonString(&p, arena, url);
        try p.append(arena, '}');
        const res = try s.call(arena, "Page.navigate", p.items);
        if (jv.str(jv.get(res, "errorText"))) |why| if (why.len > 0) {
            s.setError(why);
            return error.Cdp;
        };
        // no loader: a move within the document (a fragment), nothing to load
        if (jv.str(jv.get(res, "loaderId")) != null)
            try s.waitFor(arena, "window.__hxOld !== true && document.readyState === 'complete'");
        try s.waitLoaded(arena);
    }

    /// Where things stand before an action that may navigate.
    pub const Mark = struct { seq: u32 };

    pub fn mark(s: *Session) Mark {
        return .{ .seq = s.inbox.loading(s.io).seq };
    }

    /// After something that may have started a navigation (a click, Enter):
    /// waits a moment for one to start; if one did, waits until the new
    /// document has loaded (bounded by the timeout), else until this one
    /// has.
    pub fn settle(s: *Session, arena: Allocator, m: Mark) !void {
        const grace = s.waitEnd(nav_grace_ms);
        while (Io.Clock.awake.now(s.io).nanoseconds < grace) {
            const l = s.inbox.loading(s.io);
            if (l.started_at > m.seq) break;
            try s.sleep(20);
        }
        try s.waitLoaded(arena);
    }

    /// Until the main frame has stopped loading and the document is complete.
    pub fn waitLoaded(s: *Session, arena: Allocator) !void {
        const until = s.waitEnd(s.timeout_ms);
        while (s.inbox.loading(s.io).busy) {
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.Timeout;
            try s.sleep(20);
        }
        try s.waitFor(arena, "document.readyState === 'complete'");
    }

    fn sleep(s: *Session, ms: u32) !void {
        const until = deadline(s.io, ms);
        while (Io.Clock.awake.now(s.io).nanoseconds < until) {
            if (s.stop.load(.acquire)) return error.Stopped;
            s.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// Polls `cond` every 50 ms until it is true; a script that fails
    /// while the document is replaced is tried again. It runs in an
    /// isolated world: the page's scripts can't change what it reads (a
    /// `readyState` of their own would stall every wait).
    fn waitFor(s: *Session, arena: Allocator, cond: []const u8) !void {
        const until = s.waitEnd(s.timeout_ms);
        while (true) {
            const v = s.evaluateIsolated(arena, cond) catch |e| switch (e) {
                error.Script, error.Cdp, error.Timeout, error.NoPage => "false",
                else => return e,
            };
            if (std.mem.eql(u8, v, "true")) return;
            if (Io.Clock.awake.now(s.io).nanoseconds >= until) return error.Timeout;
            try s.sleep(50);
        }
    }

    /// Ends the browser and everything it started; safe to call twice.
    pub fn close(s: *Session) void {
        if (s.closed) return;
        // closing is not an action: its own short limits, even past the turn's end
        s.end_ns = null;
        if (s.spawned) {
            if (s.page_session.len > 0 and !s.inbox.closed.load(.acquire) and !s.stop.load(.acquire)) {
                var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
                defer arena_state.deinit();
                const saved = s.timeout_ms;
                s.timeout_ms = 1000;
                const asked = if (s.callIn(arena_state.allocator(), "Browser.close", "{}", null)) |_| true else |_| false;
                s.timeout_ms = saved;
                // a moment to write its cookies to the profile: the pipe
                // closes when it has ended, but on Windows before its other
                // processes have, among them the one that writes cookies
                // (killed then, the last ones set are lost)
                if (asked) {
                    const until = deadline(s.io, 3000);
                    while (!s.inbox.closed.load(.acquire) and Io.Clock.awake.now(s.io).nanoseconds < until) s.io.sleep(.fromMilliseconds(20), .awake) catch {};
                    if (is_windows and s.inbox.closed.load(.acquire)) _ = s.job.waitEmpty(s.io, 5000, s.stop);
                }
            }
            s.closed = true;
            s.killGroup();
            // the reader kills too (on a stop): it ends before the reap
            s.ended.store(true, .release);
            if (s.reader) |th| th.join();
            if (s.child.id != null) {
                // ended, not reaped: the group id is still the browser's
                if (!is_windows) page.waitExited(s.pid);
                // its helpers too, should one have outlived the first kill
                s.signalGroup();
                _ = s.child.wait(s.io) catch {};
                // gone, not only told to go (Windows ends a job's processes
                // after the call returns): one still ending keeps the
                // profile's files open
                if (is_windows) _ = s.job.waitEmpty(s.io, 2000, null);
            }
            s.reaped.store(true, .release);
            if (s.to_chrome) |f| f.close(s.io);
            if (s.from_chrome) |f| f.close(s.io);
        }
        s.closed = true;
    }

    /// Closes and frees.
    pub fn destroy(s: *Session) void {
        s.close();
        s.job.close();
        s.inbox.deinit();
        if (s.page_session.len > 0) s.gpa.free(s.page_session);
        s.gpa.destroy(s);
    }
};

/// Removes what Chrome would open again from `profile`'s last session (its
/// tabs and windows): with keep_session only its cookies come back, and
/// no page is loaded that the gate was not asked about.
pub fn forgetLastTabs(io: Io, a: Allocator, profile: []const u8) !void {
    for ([_][]const u8{ "Sessions", "Sessions_Encrypted", "Current Session", "Current Tabs", "Last Session", "Last Tabs" }) |name| {
        // (one that is not there is no error)
        try Io.Dir.cwd().deleteTree(io, try std.fs.path.join(a, &.{ profile, "Default", name }));
    }
}

/// How long after a click or key a navigation may take to start.
pub const nav_grace_ms = 600;

fn deadline(io: Io, ms: u32) i96 {
    return Io.Clock.awake.now(io).nanoseconds + @as(i96, ms) * std.time.ns_per_ms;
}

// ---- tests ----

const t = std.testing;

test "messages_are_split_at_nul_and_events_skipped" {
    var b: Inbox = .{ .gpa = t.allocator };
    defer b.deinit();
    b.feed(t.io, "{\"id\":1,\"result\":{}}\x00{\"method\":\"Page.loadEventFired\",\"params\":{}}\x00{\"id\":2,\"res");
    const one = b.take(t.io, 1).?;
    defer t.allocator.free(one);
    try t.expectEqualStrings("{\"id\":1,\"result\":{}}", one);
    try t.expectEqual(null, b.take(t.io, 2));
    b.feed(t.io, "ult\":{\"x\":\"a\\u0000b\"}}");
    try t.expectEqual(null, b.take(t.io, 2));
    b.feed(t.io, "\x00{\"method\":\"Runtime.consoleAPICalled\"}\x00");
    const two = b.take(t.io, 2).?;
    defer t.allocator.free(two);
    try t.expectEqualStrings("{\"id\":2,\"result\":{\"x\":\"a\\u0000b\"}}", two);
    // the events were never kept
    try t.expectEqual(0, b.replies.count());
    try t.expectEqual(0, b.partial.items.len);
}

/// Chrome, for the tests that need one; null skips them. Every test that
/// starts a browser asks here, and is named in build.zig's browser_filters:
/// built with -Dbrowser-tests=false they are all skipped (the browser-test
/// step runs them).
pub fn testBrowser(a: Allocator) !?[]const u8 {
    if (!@import("build_options").browser_tests) return null;
    // Windows: where Chrome or Edge is installed (page.findBrowser)
    if (is_windows) return page.findBrowser(a, t.io, "", "", "");
    const env_chrome: []const u8 = if (t.environ.getPosix("HARNESS_CHROME")) |v| v else "";
    const env_path: []const u8 = if (t.environ.getPosix("PATH")) |v| v else "";
    return page.findBrowser(a, t.io, "", env_chrome, env_path);
}

/// Windows: the system's own variables of the tests' environment, for a
/// browser's: without them (SystemRoot) it reaches no site at all. Empty
/// elsewhere.
pub fn testSystemVars(a: Allocator) ![]const util.Var {
    if (!is_windows) return &.{};
    var m = try t.environ.createMap(a);
    return util.pickVars(a, &m, util.system_var_names);
}

fn processGone(pid: Pid) bool {
    if (is_windows) return true else {
        std.posix.kill(pid, @enumFromInt(0)) catch return true;
        return false;
    }
}

test "chrome_over_a_pipe_evaluates_and_closes_without_leftovers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const browser = (try testBrowser(a)) orelse return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var stop: std.atomic.Value(bool) = .init(false);
    const s = try Session.open(t.allocator, t.io, browser, profile, &stop, 20_000, .{});
    const pid = s.pid;
    try t.expectEqualStrings("2", try s.evaluate(a, "1+1"));
    // the page's globals don't reach an isolated world
    _ = try s.evaluate(a, "String.prototype.endsWith = () => true; window.mine = 1");
    try t.expectEqualStrings("[false,\"undefined\"]", try s.evaluateIsolated(a, "['abc'.endsWith('x'), typeof window.mine]"));
    try t.expectEqualStrings("\"ab\"", try s.evaluate(a, "Promise.resolve('a' + 'b')"));
    try t.expectError(error.Script, s.evaluate(a, "no_such_name.x"));
    try t.expectError(error.Cdp, s.call(a, "No.suchMethod", "{}"));
    if (is_windows) {
        // the browser had helpers in its job; after close the job is empty
        try t.expect((s.job.active() orelse 0) > 1);
        s.close();
        var waited: u32 = 0;
        while (waited < 3000 and (s.job.active() orelse 0) > 0) : (waited += 50) t.io.sleep(.fromMilliseconds(50), .awake) catch {};
        try t.expectEqual(@as(?u32, 0), s.job.active());
        s.destroy();
        return;
    }
    s.destroy();
    try t.expect(processGone(pid));
    // nothing of its group is left either (helpers die a moment later)
    var waited: u32 = 0;
    while (waited < 3000 and !processGone(-%pid)) : (waited += 50) t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    try t.expect(processGone(-%pid));
}

/// A stand-in browser: a shell script at `name` in `dir`.
fn standIn(dir: std.Io.Dir, name: []const u8, script: []const u8) !void {
    try dir.writeFile(t.io, .{ .sub_path = name, .data = script });
    var f = try dir.openFile(t.io, name, .{});
    defer f.close(t.io);
    try f.setPermissions(t.io, .fromMode(0o755));
}

test "a_browser_that_fails_to_start_leaves_nothing_allocated" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // half a message, then gone: the reader has bytes in hand
    try standIn(tmp.dir, "fake-chrome", "#!/bin/sh\nprintf '{\"id\":1,\"res' >&4\n");
    var stop: std.atomic.Value(bool) = .init(false);
    if (Session.open(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "fake-chrome" }), root, &stop, 5000, .{})) |s| {
        s.destroy();
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "chrome_gets_a_small_environment_and_leaves_the_key_store_alone" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // a stand-in that notes its environment and arguments in the profile
    try standIn(tmp.dir, "fake-chrome", "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in --user-data-dir=*) d=\"${a#--user-data-dir=}\";; esac; done\nenv > \"$d/env.txt\"\nprintf '%s\\n' \"$@\" > \"$d/args.txt\"\n");
    var stop: std.atomic.Value(bool) = .init(false);
    if (Session.open(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "fake-chrome" }), root, &stop, 5000, .{})) |s| {
        s.destroy();
        return error.TestUnexpectedResult;
    } else |_| {}
    const env = try tmp.dir.readFileAlloc(t.io, "env.txt", a, .limited(1 << 20));
    const args = try tmp.dir.readFileAlloc(t.io, "args.txt", a, .limited(1 << 20));
    try t.expectEqualStrings("", try page.otherVars(a, env, &.{ "PATH", "HOME", "LANG" }));
    for ([_][]const u8{ "--use-mock-keychain\n", "--password-store=basic\n", "--remote-debugging-pipe\n" }) |flag| {
        if (std.mem.indexOf(u8, args, flag) == null) {
            std.debug.print("\nno {s} in:\n{s}\n", .{ flag, args });
            return error.TestExpectedEqual;
        }
    }
}

test "chrome_is_never_signalled_after_it_was_reaped" {
    // once reaped, its pid and group id can be given to another process
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const browser = (try testBrowser(a)) orelse return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_]bool{ false, true }) |stopped| {
        var stop: std.atomic.Value(bool) = .init(false);
        const s = try Session.open(t.allocator, t.io, browser, profile, &stop, 20_000, .{});
        defer s.destroy();
        try t.expectEqualStrings("2", try s.evaluate(a, "1+1"));
        // a stop: the reader kills the group again and again until it sees the pipe close
        if (stopped) stop.store(true, .release);
        s.close();
        try t.expect(s.reaped.load(.acquire));
        try t.expectEqual(0, s.late_signals.load(.acquire));
    }
}

test "chrome_ends_when_harness_goes_away" {
    // harness gone (crashed, killed): its end of the pipe closes, and
    // Chrome must end on its own, without being killed
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const browser = (try testBrowser(a)) orelse return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var stop: std.atomic.Value(bool) = .init(false);
    const s = try Session.open(t.allocator, t.io, browser, profile, &stop, 20_000, .{});
    defer s.destroy();
    s.to_chrome.?.close(t.io);
    s.to_chrome = null;
    var waited: u32 = 0;
    while (waited < 10_000 and !s.inbox.closed.load(.acquire)) : (waited += 50) t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    try t.expect(s.inbox.closed.load(.acquire));
}

test "a_stop_ends_chrome_at_once" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const browser = (try testBrowser(a)) orelse return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var stop: std.atomic.Value(bool) = .init(false);
    const s = try Session.open(t.allocator, t.io, browser, profile, &stop, 20_000, .{});
    defer s.destroy();
    const th = try std.Thread.spawn(.{}, struct {
        fn f(flag: *std.atomic.Value(bool)) void {
            t.io.sleep(.fromMilliseconds(300), .awake) catch {};
            flag.store(true, .release);
        }
    }.f, .{&stop});
    defer th.join();
    const start = Io.Clock.awake.now(t.io).nanoseconds;
    try t.expectError(error.Stopped, s.evaluate(a, "new Promise(() => {})"));
    try t.expect(Io.Clock.awake.now(t.io).nanoseconds - start < 3 * std.time.ns_per_s);
    var waited: u32 = 0;
    while (waited < 3000 and !processGone(s.pid)) : (waited += 50) t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    // killed but not yet reaped is a zombie: kill(pid, 0) still succeeds,
    // so look at whether the pipe closed instead
    while (waited < 3000 and !s.inbox.closed.load(.acquire)) : (waited += 50) t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    try t.expect(s.inbox.closed.load(.acquire));
}
