//! Running `keygate checkout`: the request it reads on standard input
//! (with the cookies of a hand-over file, if one is there), and its answer
//! on standard output, which comes only when its window has closed. keygate
//! holds the card; spendmcp never sees it. The request holds the cookies'
//! values: it is built in one buffer, wiped when keygate has answered.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");

const is_windows = builtin.os.tag == .windows;

pub const Outcome = union(enum) {
    paid,
    closed,
    /// keygate said no ({"ok":false}: no window), or couldn't be run;
    /// why, in words.
    refused: []const u8,
    /// No clear answer (none, not keygate's kind, or none in time): a
    /// window may have been open, so its amount counts as spent.
    unknown: []const u8,
};

/// How long keygate's window may stay open; then keygate is ended and the
/// checkout's outcome is unknown.
pub const answer_limit_ms: u64 = 2 * 60 * 60 * 1000;

/// POSIX: how long keygate has, once told to end (SIGTERM), to close its
/// window (ending its browser, which runs in a process group of its own),
/// remove the window's profile and log the outcome; then it is killed.
pub const end_grace_ms: u64 = 10_000;

/// Tests only: the watch thread can't be started.
var test_no_watch_thread = false;
/// Tests only: end_grace_ms, shorter.
var test_grace_ms: ?u64 = null;

/// keygate's answer (its standard output) read; `code` is its exit code
/// (null: it didn't exit by itself). Its reason goes through `clean`.
pub fn parseAnswer(a: Allocator, out: []const u8, code: ?u8, secrets: []const []const u8) !Outcome {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    const first = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    const v = jv.parse(a, first) orelse return noAnswer(a, code);
    if (v != .object) return noAnswer(a, code);
    const ok = jv.boolean(jv.get(v, "ok")) orelse return noAnswer(a, code);
    if (!ok) {
        const why = jv.str(jv.get(v, "why")) orelse "";
        if (why.len == 0) return .{ .refused = "keygate refused and gave no reason" };
        return .{ .refused = try clean(a, why, secrets) };
    }
    const outcome = jv.str(jv.get(v, "outcome")) orelse "";
    if (std.mem.eql(u8, outcome, "paid")) return .paid;
    if (std.mem.eql(u8, outcome, "closed")) return .closed;
    return .{ .unknown = "keygate's answer named no outcome" };
}

fn noAnswer(a: Allocator, code: ?u8) !Outcome {
    if (code) |c| return .{ .unknown = try std.fmt.allocPrint(a, "keygate gave no answer (exit {d})", .{c}) };
    return .{ .unknown = "keygate gave no answer (no exit code)" };
}

/// keygate's reason as one line for the record and the model: control
/// characters become spaces, a run of 12 digits or more (with spaces or
/// dashes between them) is left out, at most 300 bytes. If it holds one
/// of `secrets` (the cookies' values, 4 characters or more), none of it is
/// kept. keygate's reasons hold neither; this is the second check.
pub fn clean(a: Allocator, why: []const u8, secrets: []const []const u8) ![]const u8 {
    for (secrets) |x| if (x.len >= 4 and std.mem.indexOf(u8, why, x) != null) return "keygate's reason held a cookie's value; left out";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < why.len) {
        const c = why[i];
        if (std.ascii.isDigit(c)) {
            // the run of digits, spaces and dashes from here, ending in a digit
            var j = i;
            var digits: usize = 0;
            var last_digit = i;
            while (j < why.len and (std.ascii.isDigit(why[j]) or why[j] == ' ' or why[j] == '-')) : (j += 1) {
                if (std.ascii.isDigit(why[j])) {
                    digits += 1;
                    last_digit = j;
                }
            }
            if (digits >= 12) {
                try out.appendSlice(a, "[digits left out]");
                i = last_digit + 1;
                continue;
            }
            try out.appendSlice(a, why[i .. last_digit + 1]);
            i = last_digit + 1;
            continue;
        }
        try out.append(a, if (c < 0x20 or c == 0x7f) ' ' else c);
        i += 1;
    }
    var text = out.items;
    if (text.len > 300) {
        var n: usize = 300;
        // not in the middle of a character
        while (n > 0 and (text[n] & 0xc0) == 0x80) n -= 1;
        text = text[0..n];
    }
    return text;
}

/// What keygate's request says besides the cookies.
pub const Fields = struct {
    card: []const u8,
    payee_domain: []const u8,
    amount: []const u8,
    currency: []const u8,
    url: []const u8,
};

/// keygate's request, ready to write: everything in `buf`, which `deinit`
/// wipes.
pub const Prepared = struct {
    buf: []u8,
    request: []const u8,
    /// The cookies' values (in `buf`), to keep them out of keygate's reason.
    values: []const []const u8,
    cookies: u32,

    pub fn deinit(p: *Prepared, gpa: Allocator) void {
        std.crypto.secureZero(u8, p.buf);
        gpa.free(p.buf);
        p.* = undefined;
    }
};

pub const Prepare = union(enum) { ok: Prepared, bad: []const u8 };

/// The hand-over folder, opened only when it is a plain folder: never what
/// a link or a junction there leads to. `refused` says why (for an answer).
pub const Folder = union(enum) { missing, open: Io.Dir, refused: []const u8 };

/// Checks `path` without following a link, opens it without following
/// one, and makes sure the folder opened is the one checked (not one put
/// in its place since). Files in it are then read and deleted through the
/// opened folder, by name, never by a joined path.
pub fn openFolder(io: Io, path: []const u8) Folder {
    const cwd = Io.Dir.cwd();
    const named = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .missing,
        else => return .{ .refused = "can't be checked" },
    };
    if (named.kind != .directory) return .{ .refused = "isn't a plain folder (a link, a junction or a file)" };
    const named_id = pathId(io, path) orelse return .{ .refused = "can't be checked" };
    var dir = cwd.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return .{ .refused = "can't be opened" };
    const opened = dir.stat(io) catch {
        dir.close(io);
        return .{ .refused = "can't be checked" };
    };
    const opened_id = handleId(dir.handle) orelse {
        dir.close(io);
        return .{ .refused = "can't be checked" };
    };
    if (opened.kind != .directory or !std.meta.eql(opened_id, named_id)) {
        dir.close(io);
        return .{ .refused = "isn't a plain folder (it was replaced while it was opened)" };
    }
    return .{ .open = dir };
}

/// Which file it is: its file system's device (Windows: its volume's
/// serial number) and its number there (Windows: its 128-bit file id).
/// The number alone can be another file's on another file system.
pub const FileId = struct { dev: u64, ino: u128 };

/// `path` itself (a link at its end is not followed).
pub fn pathId(io: Io, path: []const u8) ?FileId {
    if (is_windows) {
        // opened without following a link or junction: stat's own way
        const f = Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false, .allow_directory = true }) catch return null;
        defer f.close(io);
        return handleId(f.handle);
    }
    const z = std.posix.toPosixPath(path) catch return null;
    if (builtin.os.tag == .linux) return statxId(std.os.linux.AT.FDCWD, &z, std.os.linux.AT.SYMLINK_NOFOLLOW);
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, &z, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .dev = @as(u64, @bitCast(@as(i64, st.dev))), .ino = st.ino };
}

/// What `h` has open.
pub fn handleId(h: Io.File.Handle) ?FileId {
    if (is_windows) {
        const w = std.os.windows;
        // FILE_ID_INFORMATION
        var info: extern struct { volume: u64, id: [16]u8 } = undefined;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        if (w.ntdll.NtQueryInformationFile(h, &iosb, &info, @sizeOf(@TypeOf(info)), .Id) != .SUCCESS) return null;
        return .{ .dev = info.volume, .ino = std.mem.readInt(u128, &info.id, .little) };
    }
    if (builtin.os.tag == .linux) return statxId(h, "", std.os.linux.AT.EMPTY_PATH);
    var st: std.c.Stat = undefined;
    if (std.c.fstat(h, &st) != 0) return null;
    return .{ .dev = @as(u64, @bitCast(@as(i64, st.dev))), .ino = st.ino };
}

fn statxId(dirfd: i32, path: [*:0]const u8, flags: u32) ?FileId {
    const linux = std.os.linux;
    var sx: linux.Statx = undefined;
    if (linux.errno(linux.statx(dirfd, path, flags, .{ .INO = true }, &sx)) != .SUCCESS) return null;
    return .{ .dev = (@as(u64, sx.dev_major) << 32) | sx.dev_minor, .ino = sx.ino };
}

/// The longest hand-over file: keygate's longest request.
pub const max_handover = 1 << 20;

/// keygate's request for `id`, with the cookies of `handover_dir/ID.json`
/// if that file is there. The file is deleted whatever is in it. `bad`
/// when it isn't a list of cookies, isn't a plain file (a link to another
/// file, a pipe), or other users can read it. `id` is
/// a request's id (checked by the caller: no path in it).
pub fn prepare(gpa: Allocator, a: Allocator, io: Io, handover_dir: []const u8, id: []const u8, f: Fields) !Prepare {
    const buf = try gpa.alloc(u8, 6 * max_handover);
    var keep = false;
    defer if (!keep) {
        std.crypto.secureZero(u8, buf);
        gpa.free(buf);
    };
    var fba: std.heap.FixedBufferAllocator = .init(buf);
    const fa = fba.allocator();

    const name = try std.fmt.allocPrint(a, "{s}.json", .{id});
    var raw: ?[]u8 = null;
    // the folder: a plain one, opened; the file is read and deleted through it
    var folder = switch (openFolder(io, handover_dir)) {
        .missing => null,
        .open => |d| d,
        .refused => |why| return .{ .bad = try std.fmt.allocPrint(a, "the hand-over folder {s} {s}; nothing in it was read", .{ handover_dir, why }) },
    };
    defer if (folder) |*d| d.close(io);
    // the name itself, not what it may point to: a link or a pipe is refused
    // before it is opened (opening a pipe would wait for a writer)
    const named: ?Io.File.Stat = if (folder) |d| d.statFile(io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} can't be checked ({s})", .{ id, @errorName(e) }) },
    } else null;
    if (named) |ls| {
        const d = folder.?;
        defer d.deleteFile(io, name) catch {};
        if (ls.kind != .file) return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} isn't a plain file (a link, a pipe or a folder); it was deleted", .{id}) };
        if (!is_windows and ls.permissions.toMode() & 0o077 != 0) return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} could be read by other users (it must be mode 0600); it was deleted, hand the cookies over again", .{id}) };
        const file = d.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |e|
            return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} can't be opened ({s}); it was deleted", .{ id, @errorName(e) }) };
        defer file.close(io);
        // the file opened is the one checked, not one put in its place since
        const st = file.stat(io) catch |e| return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} can't be checked ({s}); it was deleted", .{ id, @errorName(e) }) };
        if (st.kind != .file or st.inode != ls.inode) return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} changed while it was read; it was deleted", .{id}) };
        if (!is_windows and st.permissions.toMode() & 0o077 != 0) return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} could be read by other users (it must be mode 0600); it was deleted, hand the cookies over again", .{id}) };
        const into = try fa.alloc(u8, max_handover + 1);
        var n: usize = 0;
        while (n < into.len) {
            const got = file.readStreaming(io, &.{into[n..]}) catch |e| switch (e) {
                error.EndOfStream => break,
                else => return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} can't be read ({s}); it was deleted", .{ id, @errorName(e) }) },
            };
            if (got == 0) break;
            n += got;
        }
        if (n > max_handover) return .{ .bad = try std.fmt.allocPrint(a, "the hand-over file for {s} is longer than keygate takes; it was deleted", .{id}) };
        raw = into[0..n];
    }

    var cookies: ?jv.Value = null;
    var values: std.ArrayList([]const u8) = .empty;
    if (raw) |bytes| {
        const not_cookies = try std.fmt.allocPrint(a, "the hand-over file for {s} isn't a list of cookies (DevTools' Network.Cookie objects, each with a name and a value); it was deleted", .{id});
        const v = std.json.parseFromSliceLeaky(jv.Value, fa, bytes, .{ .allocate = .alloc_always }) catch return .{ .bad = not_cookies };
        const list = jv.arr(v) orelse jv.arr(jv.get(v, "cookies")) orelse return .{ .bad = not_cookies };
        if (list.len > 1000) return .{ .bad = not_cookies };
        for (list) |c| {
            if (c != .object or jv.str(jv.get(c, "name")) == null) return .{ .bad = not_cookies };
            const value = jv.str(jv.get(c, "value")) orelse return .{ .bad = not_cookies };
            try values.append(fa, value);
        }
        cookies = if (v == .array) v else jv.get(v, "cookies");
    }
    const request = try std.json.Stringify.valueAlloc(fa, .{
        .card = f.card,
        .payee_domain = f.payee_domain,
        .amount = f.amount,
        .currency = f.currency,
        .url = f.url,
        .cookies = cookies,
    }, .{ .emit_null_optional_fields = false });
    keep = true;
    return .{ .ok = .{ .buf = buf, .request = request, .values = values.items, .cookies = @intCast(values.items.len) } };
}

/// `keygate checkout` started, its standard input and output pipes ours.
/// `env`: the child's environment (null: spendmcp's). It is detached from
/// spendmcp's process group (POSIX: a group of its own; Windows: outside
/// spendmcp's job, where the job allows it), so that whatever ends
/// spendmcp with its group (harness's /reload or quit) leaves the owner's
/// window open; keygate's outcome is then in its log only.
pub fn start(io: Io, program: []const u8, env: ?*const std.process.Environ.Map) !std.process.Child {
    if (is_windows) {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        return @import("winspawn.zig").spawnDetached(io, arena.allocator(), program, &.{"checkout"}, env);
    }
    return std.process.spawn(io, .{
        .argv = &.{ program, "checkout" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = env,
        .pgid = 0,
    });
}

/// Ends keygate when its answer hasn't come in `limit_ms`. `lock` keeps
/// it from ending a process whose id was already given back.
const Watch = struct {
    io: Io,
    id: std.process.Child.Id,
    limit_ms: u64,
    grace_ms: u64 = end_grace_ms,
    lock: Io.Mutex = .init,
    done: bool = false,
    ended: bool = false,
    /// Killed: it didn't end in grace_ms of being told to.
    killed: bool = false,

    fn run(w: *Watch) void {
        var waited: u64 = 0;
        while (waited < w.limit_ms) {
            w.lock.lockUncancelable(w.io);
            const done = w.done;
            w.lock.unlock(w.io);
            if (done) return;
            const step = @min(100, w.limit_ms - waited);
            w.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch {};
            waited += step;
        }
        {
            w.lock.lockUncancelable(w.io);
            defer w.lock.unlock(w.io);
            if (w.done) return;
            w.ended = true;
            if (is_windows) {
                // its browser is in a job that ends with it
                endProcess(w.id, .kill);
                w.killed = true;
                return;
            }
            endProcess(w.id, .ask);
        }
        // its window closed, its profile removed, its outcome logged: then
        // it exits, and its answer's pipe ends (done)
        var graced: u64 = 0;
        while (graced < w.grace_ms) {
            w.lock.lockUncancelable(w.io);
            const done = w.done;
            w.lock.unlock(w.io);
            if (done) return;
            const step = @min(100, w.grace_ms - graced);
            w.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch {};
            graced += step;
        }
        w.lock.lockUncancelable(w.io);
        defer w.lock.unlock(w.io);
        if (w.done) return;
        w.killed = true;
        endProcess(w.id, .kill);
    }

    /// The answer is in (or the pipe ended): no ending after this.
    fn finished(w: *Watch) bool {
        w.lock.lockUncancelable(w.io);
        defer w.lock.unlock(w.io);
        w.done = true;
        return w.ended;
    }
};

/// `ask`: SIGTERM to keygate's group (keygate leads one of its own); a
/// keygate with a window open then ends the browser's group (a group of
/// its own, which no signal to keygate's reaches) and closes the window.
/// `kill`: SIGKILL to keygate's group, which ends keygate only; Windows:
/// keygate ended, and with it the job its browser runs in.
fn endProcess(id: std.process.Child.Id, how: enum { ask, kill }) void {
    if (is_windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(@as(u32, 1)));
    } else {
        const sig: std.posix.SIG = if (how == .ask) .TERM else .KILL;
        std.posix.kill(-id, sig) catch std.posix.kill(id, sig) catch {};
    }
}

/// Writes `request` to the child, reads its answer to the end (it comes
/// when the window has closed: minutes) and waits for it to exit. After
/// `limit_ms` without an answer keygate is ended and the outcome is
/// unknown.
pub fn finish(io: Io, a: Allocator, child: *std.process.Child, request: []const u8, secrets: []const []const u8, limit_ms: u64) !Outcome {
    var watch: Watch = .{ .io = io, .id = child.id.?, .limit_ms = limit_ms, .grace_ms = if (builtin.is_test) test_grace_ms orelse end_grace_ms else end_grace_ms };
    const spawned: std.Thread.SpawnError!std.Thread = if (builtin.is_test and test_no_watch_thread)
        error.SystemResources
    else
        std.Thread.spawn(.{}, Watch.run, .{&watch});
    // nothing would end keygate after limit_ms: it gets no request, so it
    // opens no window
    const th = spawned catch |e| {
        if (child.stdin) |in| {
            in.close(io);
            child.stdin = null;
        }
        endProcess(child.id.?, .kill);
        _ = child.wait(io) catch {};
        return .{ .refused = try std.fmt.allocPrint(a, "spendmcp couldn't start the watch that ends keygate after {d} minutes ({s}); no window was opened", .{ limit_ms / 60_000, @errorName(e) }) };
    };
    var ended = false;
    defer {
        if (!ended) _ = watch.finished();
        th.join();
    }
    // a request is read whole before keygate does anything else
    if (child.stdin) |in| {
        in.writeStreamingAll(io, request) catch {};
        in.close(io);
        child.stdin = null;
    }
    var buf: [64 * 1024]u8 = undefined;
    var n: usize = 0;
    if (child.stdout) |out| {
        while (n < buf.len) {
            const got = out.readStreaming(io, &.{buf[n..]}) catch break;
            if (got == 0) break;
            n += got;
        }
        // longer than any answer keygate gives: not read further
        if (n == buf.len) {
            out.close(io);
            child.stdout = null;
        }
    }
    ended = true;
    if (watch.finished()) {
        const term = child.wait(io) catch null;
        // the window it closed when told to end is still the window's
        // outcome unknown: it may have been paid in. Told to end, keygate
        // closes its window and then ends by the same SIGTERM; one killed
        // after the grace may have left its window open
        const closed_first = !watch.killed and term != null and endedBy(term.?, .TERM);
        return .{ .unknown = try std.fmt.allocPrint(a, "keygate gave no answer in {d} minutes; spendmcp ended it{s}", .{ limit_ms / 60_000, if (closed_first) ", and it closed its window first" else "" }) };
    }
    const term = child.wait(io) catch |e| return .{ .unknown = try std.fmt.allocPrint(a, "keygate's end couldn't be read ({s})", .{@errorName(e)}) };
    return switch (term) {
        .exited => |c| parseAnswer(a, buf[0..n], c, secrets),
        // ended by a signal not from spendmcp (kill, a logout): whatever
        // it answered, a window it had open may have been paid in (keygate
        // told to end closes its window, logs the outcome, then ends by the
        // signal with no answer)
        else => .{ .unknown = try std.fmt.allocPrint(a, "keygate was ended by {s}, not by spendmcp; a window it had open may have been paid in", .{endName(term)}) },
    };
}

fn endedBy(term: std.process.Child.Term, sig: std.posix.SIG) bool {
    return switch (term) {
        .signal => |s| s == sig,
        else => false,
    };
}

/// How keygate ended when it didn't exit by itself.
fn endName(term: std.process.Child.Term) []const u8 {
    if (is_windows) return "the system";
    return switch (term) {
        .signal => |s| switch (s) {
            .TERM => "SIGTERM",
            .INT => "SIGINT",
            .HUP => "SIGHUP",
            .KILL => "SIGKILL",
            else => "a signal",
        },
        .stopped => "being stopped",
        else => "the system",
    };
}

// ---- processes ----

pub fn ownPid() u32 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

// ---- tests ----

const t = std.testing;

test "keygates_answers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(Outcome.paid, try parseAnswer(a, "{\"ok\":true,\"outcome\":\"paid\"}\n", 0, &.{}));
    try t.expectEqual(Outcome.closed, try parseAnswer(a, "{\"ok\":true,\"outcome\":\"closed\"}\n", 0, &.{}));
    const r = try parseAnswer(a, "{\"ok\":false,\"why\":\"the payee is not on the card's payees list\"}\n", 1, &.{});
    try t.expectEqualStrings("the payee is not on the card's payees list", r.refused);
    // no clear answer: unknown (a window may have been open), never refused
    try t.expectEqualStrings("keygate gave no answer (exit 3)", (try parseAnswer(a, "Segmentation fault", 3, &.{})).unknown);
    try t.expectEqualStrings("keygate gave no answer (no exit code)", (try parseAnswer(a, "", null, &.{})).unknown);
    try t.expectEqualStrings("keygate gave no answer (exit 0)", (try parseAnswer(a, "[1,2]", 0, &.{})).unknown);
    try t.expectEqualStrings("keygate refused and gave no reason", (try parseAnswer(a, "{\"ok\":false}", 1, &.{})).refused);
    try t.expectEqualStrings("keygate's answer named no outcome", (try parseAnswer(a, "{\"ok\":true,\"outcome\":\"maybe\"}", 0, &.{})).unknown);
}

test "a_reason_never_carries_a_cookie_or_a_card_number" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("a b", try clean(a, "a\nb", &.{}));
    try t.expectEqualStrings("keygate's reason held a cookie's value; left out", try clean(a, "bad cookie sess-0123abcd here", &.{ "x", "sess-0123abcd" }));
    // a value too short to be one is not looked for
    try t.expectEqualStrings("a x b", try clean(a, "a x b", &.{"x"}));
    try t.expectEqualStrings("card [digits left out] refused", try clean(a, "card 4242 4242 4242 4242 refused", &.{}));
    try t.expectEqualStrings("order 12345 of 2026-12-18", try clean(a, "order 12345 of 2026-12-18", &.{}));
    const long: [500]u8 = @splat('w');
    try t.expectEqual(300, (try clean(a, &long, &.{})).len);
}

fn writeHandover(dir: Io.Dir, id: []const u8, body: []const u8, mode: std.posix.mode_t) !void {
    try dir.createDirPath(t.io, "handover");
    const name = try std.fmt.allocPrint(t.allocator, "handover/{s}.json", .{id});
    defer t.allocator.free(name);
    try dir.writeFile(t.io, .{ .sub_path = name, .data = body, .flags = .{ .permissions = if (is_windows) .default_file else .fromMode(mode) } });
}

fn gone(dir: Io.Dir, id: []const u8) bool {
    const name = std.fmt.allocPrint(t.allocator, "handover/{s}.json", .{id}) catch return false;
    defer t.allocator.free(name);
    _ = dir.statFile(t.io, name, .{}) catch return true;
    return false;
}

const fields: Fields = .{ .card = "shop", .payee_domain = "shop.example", .amount = "42.00", .currency = "EUR", .url = "https://shop.example/checkout" };
const two_cookies = "[{\"name\":\"sid\",\"value\":\"cookie-value-one\",\"domain\":\".shop.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":true,\"expires\":1798761600,\"session\":false}," ++
    "{\"name\":\"cart\",\"value\":\"cookie-value-two\",\"domain\":\"shop.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":false,\"expires\":-1,\"session\":true,\"sameSite\":\"Lax\"}]";

test "the_request_with_and_without_a_handover_file_which_is_deleted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const hdir = try std.fs.path.join(a, &.{ dir, "handover" });

    // none: no cookies field
    var none = (try prepare(t.allocator, a, t.io, hdir, "r00000001", fields)).ok;
    try t.expectEqualStrings("{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"url\":\"https://shop.example/checkout\"}", none.request);
    try t.expectEqual(0, none.cookies);
    none.deinit(t.allocator);

    // a list of cookies, as Network.getAllCookies gives them
    try writeHandover(tmp.dir, "r00000002", two_cookies, 0o600);
    var p = (try prepare(t.allocator, a, t.io, hdir, "r00000002", fields)).ok;
    try t.expectEqual(2, p.cookies);
    try t.expect(gone(tmp.dir, "r00000002"));
    const v = jv.parse(a, p.request).?;
    try t.expectEqualStrings("cookie-value-two", jv.str(jv.at(v, &.{ "cookies", "1", "value" })).?);
    try t.expectEqualStrings("Lax", jv.str(jv.at(v, &.{ "cookies", "1", "sameSite" })).?);
    try t.expectEqual(2, p.values.len);
    p.deinit(t.allocator);

    // or the object Network.getAllCookies answers
    try writeHandover(tmp.dir, "r00000003", "{\"cookies\":" ++ two_cookies ++ "}", 0o600);
    var q = (try prepare(t.allocator, a, t.io, hdir, "r00000003", fields)).ok;
    try t.expectEqual(2, q.cookies);
    q.deinit(t.allocator);

    // not cookies: refused, and deleted all the same
    for ([_][]const u8{ "not json", "{\"a\":1}", "[1,2]", "[{\"name\":\"x\"}]" }, 0..) |body, i| {
        const id = try std.fmt.allocPrint(a, "r1000000{d}", .{i});
        try writeHandover(tmp.dir, id, body, 0o600);
        const r = try prepare(t.allocator, a, t.io, hdir, id, fields);
        try t.expect(r == .bad);
        try t.expect(std.mem.indexOf(u8, r.bad, "isn't a list of cookies") != null);
        try t.expect(gone(tmp.dir, id));
    }
    if (!is_windows) {
        // a file others can read: refused and deleted
        try writeHandover(tmp.dir, "r00000004", two_cookies, 0o644);
        const r = try prepare(t.allocator, a, t.io, hdir, "r00000004", fields);
        try t.expect(std.mem.indexOf(u8, r.bad, "other users") != null);
        try t.expect(gone(tmp.dir, "r00000004"));
    }
}

test "keygate_run_for_real_the_stand_in_records_its_input_and_answers" {
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const got = try std.fs.path.join(a, &.{ dir, "stdin.txt" });
    var env: std.process.Environ.Map = .init(a);
    try env.put("STANDIN_KEYGATE_STDIN", got);
    try env.put("STANDIN_KEYGATE_MS", "10");
    try writeHandover(tmp.dir, "r00000005", two_cookies, 0o600);
    var p = (try prepare(t.allocator, a, t.io, try std.fs.path.join(a, &.{ dir, "handover" }), "r00000005", fields)).ok;
    defer p.deinit(t.allocator);
    var child = try start(t.io, standin, &env);
    try t.expectEqual(Outcome.paid, try finish(t.io, a, &child, p.request, p.values, answer_limit_ms));
    const seen = try tmp.dir.readFileAlloc(t.io, "stdin.txt", a, .limited(1 << 20));
    try t.expectEqualStrings(p.request, std.mem.trimEnd(u8, seen, "\n"));
    // a refusal, with a reason that holds a cookie's value
    try env.put("STANDIN_KEYGATE_ANSWER", "{\"ok\":false,\"why\":\"no: cookie-value-one\"}");
    var c2 = try start(t.io, standin, &env);
    const r = try finish(t.io, a, &c2, p.request, p.values, answer_limit_ms);
    try t.expectEqualStrings("keygate's reason held a cookie's value; left out", r.refused);
}

fn makeFifo(path: [:0]const u8) !void {
    switch (builtin.os.tag) {
        .linux => if (std.os.linux.errno(std.os.linux.mknod(path, std.os.linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.NoFifo,
        .macos => if (mkfifo(path, 0o600) != 0) return error.NoFifo,
        else => return error.SkipZigTest,
    }
}
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a_handover_that_is_a_link_or_a_pipe_is_refused_without_reading_through_it" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const hdir = try std.fs.path.join(a, &.{ dir, "handover" });
    try tmp.dir.createDirPath(t.io, "handover");
    // a link to an owner-only file elsewhere: its contents never go to keygate
    try tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere.json", .data = two_cookies, .flags = .{ .permissions = .fromMode(0o600) } });
    try tmp.dir.symLink(t.io, try std.fs.path.join(a, &.{ dir, "elsewhere.json" }), "handover/r00000006.json", .{});
    const l = try prepare(t.allocator, a, t.io, hdir, "r00000006", fields);
    try t.expect(l == .bad);
    try t.expect(std.mem.indexOf(u8, l.bad, "isn't a plain file") != null);
    try t.expect(gone(tmp.dir, "r00000006"));
    // the file it pointed to is left as it was
    _ = try tmp.dir.statFile(t.io, "elsewhere.json", .{});
    // a pipe: refused at once, not waited on
    try makeFifo(try std.fs.path.joinZ(a, &.{ hdir, "r00000007.json" }));
    const p = try prepare(t.allocator, a, t.io, hdir, "r00000007", fields);
    try t.expect(p == .bad);
    try t.expect(std.mem.indexOf(u8, p.bad, "isn't a plain file") != null);
    try t.expect(gone(tmp.dir, "r00000007"));
}

extern "c" fn getpgid(pid: c_int) c_int;

/// The process group of `pid` (0: this process's).
fn pgidOf(pid: std.posix.pid_t) i64 {
    return switch (builtin.os.tag) {
        .linux => @as(isize, @bitCast(std.os.linux.getpgid(pid))),
        .macos => getpgid(pid),
        else => -1,
    };
}

test "keygate_is_started_in_a_process_group_of_its_own_so_ending_spendmcps_ends_not_its_window" {
    if (is_windows) return error.SkipZigTest;
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("STANDIN_KEYGATE_MS", "0");
    var child = try start(t.io, standin, &env);
    // it waits for its request meanwhile: a group of its own, it leading it
    const pid = child.id.?;
    try t.expectEqual(@as(i64, pid), pgidOf(pid));
    try t.expect(pgidOf(pid) != pgidOf(0));
    try t.expectEqual(Outcome.paid, try finish(t.io, a, &child, "{}", &.{}, answer_limit_ms));
}

test "audit_without_the_watch_keygate_gets_no_request_and_no_window_opens" {
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const got = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "stdin.txt" });
    var env: std.process.Environ.Map = .init(a);
    try env.put("STANDIN_KEYGATE_STDIN", got);
    try env.put("STANDIN_KEYGATE_MS", "10");
    test_no_watch_thread = true;
    defer test_no_watch_thread = false;
    var child = try start(t.io, standin, &env);
    const r = try finish(t.io, a, &child, "{\"card\":\"shop\"}", &.{}, answer_limit_ms);
    try t.expect(std.mem.indexOf(u8, r.refused, "no window was opened") != null);
    try t.expect(std.mem.indexOf(u8, r.refused, "120 minutes") != null);
    // the request never reached keygate
    const seen = tmp.dir.readFileAlloc(t.io, "stdin.txt", a, .limited(1 << 10)) catch "";
    try t.expect(std.mem.indexOf(u8, seen, "card") == null);
}

test "audit_a_folder_is_known_by_its_device_and_its_number_by_name_and_once_opened" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "one");
    try tmp.dir.createDirPath(t.io, "two");
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const one = try std.fs.path.join(a, &.{ base, "one" });
    const two = try std.fs.path.join(a, &.{ base, "two" });
    const by_name = pathId(t.io, one).?;
    var d = try Io.Dir.cwd().openDir(t.io, one, .{});
    defer d.close(t.io);
    try t.expect(std.meta.eql(by_name, handleId(d.handle).?));
    // another folder on the same file system: the same device, another number
    const other = pathId(t.io, two).?;
    try t.expectEqual(by_name.dev, other.dev);
    try t.expect(by_name.ino != other.ino);
    // another file system: another device (Linux: /proc)
    if (builtin.os.tag == .linux) try t.expect(pathId(t.io, "/proc").?.dev != by_name.dev);
    // a link is itself, not what it points to
    if (!is_windows) {
        try tmp.dir.symLink(t.io, "one", "link", .{});
        const link = try std.fs.path.join(a, &.{ base, "link" });
        try t.expect(!std.meta.eql(pathId(t.io, link).?, by_name));
    }
    try t.expect(pathId(t.io, try std.fs.path.join(a, &.{ base, "none" })) == null);
}

test "audit_keygate_that_doesnt_answer_in_time_is_ended_and_the_outcome_is_unknown" {
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("STANDIN_KEYGATE_MS", "60000");
    var child = try start(t.io, standin, &env);
    const t0 = Io.Clock.awake.now(t.io);
    const r = try finish(t.io, a, &child, "{}", &.{}, 300);
    const took_ms = @divFloor(t0.durationTo(Io.Clock.awake.now(t.io)).nanoseconds, std.time.ns_per_ms);
    try t.expect(std.mem.indexOf(u8, r.unknown, "spendmcp ended it") != null);
    try t.expect(took_ms < 20_000);
}

test "audit_keygate_past_the_time_limit_is_told_to_end_first_and_killed_only_when_it_doesnt" {
    // Windows: keygate is ended at once (its browser's job ends with it)
    if (is_windows) return error.SkipZigTest;
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const mark = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "termed" });
    test_grace_ms = 3000;
    defer test_grace_ms = null;

    // one that closes its window when told to, then ends by the signal (as
    // keygate does): it gets the time to, and it is seen to have closed it
    var env: std.process.Environ.Map = .init(a);
    try env.put("STANDIN_KEYGATE_MS", "60000");
    try env.put("STANDIN_KEYGATE_ON_TERM", "close");
    try env.put("STANDIN_KEYGATE_TERM_FILE", mark);
    var child = try start(t.io, standin, &env);
    var t0 = Io.Clock.awake.now(t.io);
    var r = try finish(t.io, a, &child, "{}", &.{}, 300);
    var took_ms = @divFloor(t0.durationTo(Io.Clock.awake.now(t.io)).nanoseconds, std.time.ns_per_ms);
    // its closing doesn't make the outcome known: it may have been paid in
    try t.expect(r == .unknown);
    try t.expectEqualStrings("keygate gave no answer in 0 minutes; spendmcp ended it, and it closed its window first", r.unknown);
    try t.expectEqualStrings("closed", try tmp.dir.readFileAlloc(t.io, "termed", a, .limited(16)));
    try t.expect(took_ms < 3000);

    // one that doesn't end when told to: killed after the grace
    env.put("STANDIN_KEYGATE_ON_TERM", "ignore") catch unreachable;
    child = try start(t.io, standin, &env);
    t0 = Io.Clock.awake.now(t.io);
    r = try finish(t.io, a, &child, "{}", &.{}, 300);
    took_ms = @divFloor(t0.durationTo(Io.Clock.awake.now(t.io)).nanoseconds, std.time.ns_per_ms);
    try t.expectEqualStrings("keygate gave no answer in 0 minutes; spendmcp ended it", r.unknown);
    try t.expect(took_ms >= 3300 and took_ms < 20_000);
}

test "audit_keygate_ended_by_a_signal_not_from_spendmcp_is_unknown_whatever_it_answered" {
    // Windows: no signals; a keygate ended there exits 1 with no answer
    if (is_windows) return error.SkipZigTest;
    const standin = @import("test_options").standin;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const mark = try std.fs.path.join(a, &.{ base, "termed" });
    const seen = try std.fs.path.join(a, &.{ base, "stdin.txt" });
    const Other = struct {
        /// Someone other than spendmcp (kill, a logout) ends keygate once
        /// it has its request, well before spendmcp's limit.
        fn end(io: Io, pid: std.posix.pid_t, ready: []const u8) void {
            var waited: u32 = 0;
            while (waited < 5000) : (waited += 10) {
                if (Io.Dir.cwd().statFile(io, ready, .{})) |_| break else |_| {}
                io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            std.posix.kill(pid, .TERM) catch {};
        }
    };
    // it closes its window and ends by the signal; and one that answers
    // closed first: the outcome is unknown either way (Pay may have been
    // pressed in the window)
    for ([_][]const u8{ "close", "answer" }) |mode| {
        tmp.dir.deleteFile(t.io, "termed") catch {};
        tmp.dir.deleteFile(t.io, "stdin.txt") catch {};
        var env: std.process.Environ.Map = .init(a);
        try env.put("STANDIN_KEYGATE_MS", "60000");
        try env.put("STANDIN_KEYGATE_ON_TERM", mode);
        try env.put("STANDIN_KEYGATE_TERM_FILE", mark);
        try env.put("STANDIN_KEYGATE_STDIN", seen);
        var child = try start(t.io, standin, &env);
        const th = try std.Thread.spawn(.{}, Other.end, .{ t.io, child.id.?, seen });
        const t0 = Io.Clock.awake.now(t.io);
        const r = try finish(t.io, a, &child, "{}", &.{}, 60 * 60_000);
        th.join();
        const took_ms = @divFloor(t0.durationTo(Io.Clock.awake.now(t.io)).nanoseconds, std.time.ns_per_ms);
        try t.expect(r == .unknown);
        try t.expectEqualStrings("keygate was ended by SIGTERM, not by spendmcp; a window it had open may have been paid in", r.unknown);
        try t.expectEqualStrings("closed", try tmp.dir.readFileAlloc(t.io, "termed", a, .limited(16)));
        try t.expect(took_ms < 10_000);
    }
}
