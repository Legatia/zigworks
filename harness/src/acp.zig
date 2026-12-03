//! A client for the Agent Client Protocol (ACP): JSON-RPC 2.0 over the
//! stdin and stdout of an agent harness harness starts as a worker (Grok
//! Build, Hermes, Muse Code; Claude Code and Codex through adapters). One
//! message a line. harness is the client: it opens a session, gives a
//! task as a prompt, reads what the worker says and does, and answers its
//! permission questions. It offers the worker no file or terminal methods
//! of its own: the worker uses its own tools, in the folder it is started in.
//!
//! One thread drives a worker: a call writes a request and reads lines
//! until its answer comes, handling what the worker sends meanwhile.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const jv = @import("jv.zig");
const proc = @import("proc.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// The protocol's major version this client speaks.
pub const protocol_version = 1;
/// The longest line taken from a worker.
pub const max_line = 16 << 20;
/// The most of a worker's words kept for one prompt.
pub const max_text = 1 << 20;

/// A tool call the worker asks leave for.
pub const ToolCall = struct {
    id: []const u8,
    title: []const u8,
    /// read, edit, delete, move, search, execute, think, fetch, switch_mode, other.
    kind: []const u8,
    /// What it would be called with, as JSON ("" when the worker gave none).
    input: []const u8,
    /// The files it says it touches (`locations`), as the worker names them.
    paths: []const []const u8 = &.{},
};

pub const Handler = struct {
    ctx: *anyopaque,
    /// True: allowed this once. Anything else is a refusal.
    permit: *const fn (ctx: *anyopaque, a: Allocator, call: ToolCall) bool,
    /// A tool call the worker made, for the journal: its kind and title.
    did: ?*const fn (ctx: *anyopaque, kind: []const u8, title: []const u8) void = null,
};

pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, refusal, cancelled, other };

/// What one prompt came to.
pub const Turn = struct {
    /// The worker's words, in order.
    text: []const u8,
    stop: StopReason,
    /// Tool calls it made.
    calls: u32,
    /// Tool calls it asked leave for, and how many were refused.
    asked: u32,
    refused: u32,
    /// Tokens in its context when it ended, as it reported them (0: it did not).
    used_tokens: u64,
    /// What it said the session cost so far, in `currency` ("": it did not).
    cost: f64,
    currency: []const u8,
};

pub const Error = error{ WorkerExited, WorkerRefused, BadAnswer, Stopped, TimedOut, LineTooLong, TooMuchOutput, OverSteps, OverTokens, OverCost, UnsupportedVersion, AuthRequired, OutOfMemory };

/// What a prompt may come to before its turn is cancelled, by what the
/// worker itself reports: tool calls in this prompt, the tokens and the
/// cost of its session so far. Null: no bound. A worker that reports
/// none of these is not held by them.
pub const Limits = struct { calls: ?u32 = null, tokens: ?u64 = null, cost: ?f64 = null };

/// The most a worker may send over the life of its program: each line is
/// kept until the job ends, so this is the bound on a job's memory for it.
pub const max_taken = 128 << 20;

/// How long a write to a worker is given whatever the deadline or a
/// stop says: a worker that reads takes a line in far less.
const write_grace_ns = 200 * std.time.ns_per_ms;

/// One line on its way to a worker's input, written by a thread of its
/// own: a pipe has no "writable within", and a worker that has stopped
/// reading would hold the writer for good.
const Write = struct {
    gpa: Allocator,
    io: Io,
    f: Io.File,
    buf: []u8,
    th: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    ok: bool = false,

    fn run(w: *Write) void {
        w.ok = if (w.f.writeStreamingAll(w.io, w.buf)) |_| true else |_| false;
        w.done.store(true, .release);
    }

    fn free(w: *Write) void {
        w.gpa.free(w.buf);
        w.gpa.destroy(w);
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    pid: std.process.Child.Id,
    job: proc.Job,
    stdin: ?Io.File,
    stdout: Io.File,
    stderr: Io.File,
    th_err: ?std.Thread = null,
    ended: std.atomic.Value(bool) = .init(false),
    err_mutex: Io.Mutex = .init,
    err_tail: [2048]u8 = undefined,
    err_len: usize = 0,
    next_id: i64 = 1,
    /// Bytes read and not yet taken as a line.
    pending: std.ArrayList(u8) = .empty,
    /// Bytes of whole lines read so far (`max_taken`).
    taken: usize = 0,
    /// What `initialize` learned.
    load_session: bool = false,
    mcp_http: bool = false,
    /// The ids of the ways it can be signed in, as it names them, each
    /// followed by a newline (for the owner's `auth =` line).
    auth_methods: [512]u8 = undefined,
    auth_methods_len: usize = 0,
    /// It said it is not signed in (some workers open a session anyway
    /// and only say so beside it).
    signed_out: bool = false,
    /// The worker's words for its last refusal (an error answer).
    last_error: [512]u8 = undefined,
    last_error_len: usize = 0,
    /// A line the worker had not taken when its time was up: nothing more
    /// is written while it is on its way.
    stuck: ?*Write = null,
    /// What the next prompts may come to.
    limits: Limits = .{},
    /// macOS, and Linux in a sandbox: the program that kills the worker's
    /// group if harness itself is gone (`proc.mindGroup`).
    minder: ?std.process.Child = null,
    /// Linux, outside a sandbox: `child` is the worker's parent
    /// (`proc.mindRun`), which ends everything the worker started, a
    /// child that left the group included.
    minded: bool = false,

    /// Starts the worker's program in `cwd` with the variables `vars`.
    pub fn start(gpa: Allocator, io: Io, argv: []const []const u8, cwd: []const u8, vars: *const std.process.Environ.Map) !*Client {
        var job = proc.Job.create();
        if (is_linux) minded: {
            // the parent starts whatever it is given: a program that is
            // not there is said here, as a start that failed
            if (!programThere(io, argv[0], cwd, vars)) return error.FileNotFound;
            var mem: [Io.Dir.max_path_bytes + 256]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&mem);
            // (the tests' stand-in is named from where the tests run)
            const exe: []const u8 = if (builtin.is_test)
                Io.Dir.cwd().realPathFileAlloc(io, fake_path, fba.allocator()) catch break :minded
            else
                std.process.executablePathAlloc(io, fba.allocator()) catch break :minded;
            const under = gpa.alloc([]const u8, argv.len + 2) catch break :minded;
            defer gpa.free(under);
            under[0] = exe;
            under[1] = if (builtin.is_test) "--" ++ proc.mind_run_arg else proc.mind_run_arg;
            @memcpy(under[2..], argv);
            const child = std.process.spawn(io, .{
                .argv = under,
                .cwd = .{ .path = cwd },
                .environ_map = vars,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .pipe,
                // a group of its own: the terminal's interrupt is harness's to act on
                .pgid = 0,
            }) catch break :minded;
            const c = try adoptAs(gpa, io, child, job, true);
            return c;
        }
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = vars,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (is_windows) null else 0,
            .start_suspended = is_windows,
            .create_no_window = true,
        }) catch |e| {
            job.close();
            return e;
        };
        job.adopt(&child);
        return adopt(gpa, io, child, job);
    }

    /// Takes over a worker's program started elsewhere (in a sandbox),
    /// with pipes for its input and both outputs, already in `job` and
    /// running.
    pub fn adopt(gpa: Allocator, io: Io, child_in: std.process.Child, job_in: proc.Job) !*Client {
        return adoptAs(gpa, io, child_in, job_in, false);
    }

    fn adoptAs(gpa: Allocator, io: Io, child_in: std.process.Child, job_in: proc.Job, minded: bool) !*Client {
        var child = child_in;
        var job = job_in;
        if (child.stdin == null or child.stdout == null or child.stderr == null) {
            killTree(child.id.?, &job);
            _ = child.wait(io) catch {};
            job.close();
            return error.NoPipes;
        }
        const c = gpa.create(Client) catch |e| {
            killTree(child.id.?, &job);
            _ = child.wait(io) catch {};
            job.close();
            return e;
        };
        c.* = .{
            .gpa = gpa,
            .io = io,
            .child = child,
            .pid = child.id.?,
            .job = job,
            .stdin = child.stdin.?,
            .stdout = child.stdout.?,
            .stderr = child.stderr.?,
            .minded = minded,
        };
        // the pipes are ours: `wait` must not close them under the readers
        c.child.stdin = null;
        c.child.stdout = null;
        c.child.stderr = null;
        c.th_err = std.Thread.spawn(.{}, readErr, .{c}) catch null;
        if (!is_windows and !minded) c.minder = startMinder(io, c.pid);
        return c;
    }

    /// Without one the worker runs all the same: it is then ended only
    /// when harness ends it.
    fn startMinder(io: Io, pgid: std.process.Child.Id) ?std.process.Child {
        var mem: [Io.Dir.max_path_bytes + 256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&mem);
        const a = fba.allocator();
        const exe: []const u8 = if (builtin.is_test) fake_path else std.process.executablePathAlloc(io, a) catch return null;
        const arg: []const u8 = if (builtin.is_test) "--" ++ proc.mind_arg else proc.mind_arg;
        var num: [24]u8 = undefined;
        const id = std.fmt.bufPrint(&num, "{d}", .{pgid}) catch return null;
        return std.process.spawn(io, .{
            .argv = &.{ exe, arg, id },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
            // a group of its own: what is sent to harness's group (the
            // terminal's interrupt) must not end it before it has acted
            .pgid = 0,
        }) catch null;
    }

    /// Ends the worker and everything it started.
    pub fn deinit(c: *Client) void {
        const io = c.io;
        // first, so that it never acts on a group number that is free again
        if (c.minder) |*m| {
            if (!is_windows) if (m.id) |id| std.posix.kill(id, .KILL) catch {};
            _ = m.wait(io) catch {};
            c.minder = null;
        }
        // a line still on its way holds the pipe: it is closed after it
        if (c.stuck == null) {
            if (c.stdin) |f| f.close(io);
            c.stdin = null;
        }
        if (is_linux and c.minded) {
            // the worker's parent ends all the worker started, then itself;
            // one that does not within three seconds is killed with its group
            std.posix.kill(c.pid, .TERM) catch {};
            var waited: u32 = 0;
            while (!proc.hasEnded(io, c.pid) and waited < 3000) : (waited += 5) io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        killTree(c.pid, &c.job);
        _ = c.child.wait(io) catch {};
        if (is_windows) c.job.kill(null) else std.posix.kill(-c.pid, .KILL) catch {};
        if (c.stuck) |w| {
            // its reader is gone, so the write ends; one that escaped the
            // kill and keeps the pipe open leaves the thread to itself
            var waited: u32 = 0;
            while (!w.done.load(.acquire) and waited < 1000) : (waited += 10) io.sleep(.fromMilliseconds(10), .awake) catch {};
            if (w.done.load(.acquire)) {
                w.th.join();
                w.free();
                if (c.stdin) |f| f.close(io);
            } else w.th.detach();
            c.stuck = null;
            c.stdin = null;
        }
        c.ended.store(true, .release);
        if (c.th_err) |th| th.join();
        c.stdout.close(io);
        c.stderr.close(io);
        c.job.close();
        c.pending.deinit(c.gpa);
        c.gpa.destroy(c);
    }

    /// The last of what the worker wrote to its standard error.
    pub fn stderrTail(c: *Client, buf: *[2048]u8) []const u8 {
        c.err_mutex.lockUncancelable(c.io);
        defer c.err_mutex.unlock(c.io);
        @memcpy(buf[0..c.err_len], c.err_tail[0..c.err_len]);
        return buf[0..c.err_len];
    }

    /// The worker's words for the refusal a call just ended in.
    pub fn lastError(c: *const Client) []const u8 {
        return c.last_error[0..c.last_error_len];
    }

    fn readErr(c: *Client) void {
        var chunk: [4096]u8 = undefined;
        while (proc.waitReadable(c.io, c.stderr, &c.ended)) {
            const got = c.stderr.readStreaming(c.io, &.{&chunk}) catch break;
            if (got == 0) break;
            c.err_mutex.lockUncancelable(c.io);
            defer c.err_mutex.unlock(c.io);
            const cap_len = c.err_tail.len;
            if (got >= cap_len) {
                @memcpy(&c.err_tail, chunk[got - cap_len .. got]);
                c.err_len = cap_len;
            } else {
                const keep = @min(c.err_len, cap_len - got);
                std.mem.copyForwards(u8, c.err_tail[0..keep], c.err_tail[c.err_len - keep .. c.err_len]);
                @memcpy(c.err_tail[keep .. keep + got], chunk[0..got]);
                c.err_len = keep + got;
            }
        }
    }

    /// Writes one line to the worker, waiting until `deadline_ns` and
    /// while `stop` is unset (and `write_grace_ns` at least). A worker
    /// that does not take it by then: TimedOut or Stopped, and every
    /// later write ends the same way until that line has gone.
    fn send(c: *Client, line: []const u8, stop: ?*const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        std.debug.assert(std.mem.indexOfScalar(u8, line, '\n') == null);
        const f = c.stdin orelse return error.WorkerExited;
        if (c.stuck) |w| {
            if (!w.done.load(.acquire)) return error.TimedOut;
            w.th.join();
            const ok = w.ok;
            w.free();
            c.stuck = null;
            if (!ok) return error.WorkerExited;
        }
        const buf = try std.mem.concat(c.gpa, u8, &.{ line, "\n" });
        const w = c.gpa.create(Write) catch {
            c.gpa.free(buf);
            return error.OutOfMemory;
        };
        w.* = .{ .gpa = c.gpa, .io = c.io, .f = f, .buf = buf };
        w.th = std.Thread.spawn(.{ .stack_size = 256 << 10 }, Write.run, .{w}) catch {
            // no thread to be had: written here, as before
            defer w.free();
            return f.writeStreamingAll(c.io, buf) catch error.WorkerExited;
        };
        const began = nowNs(c.io);
        while (!w.done.load(.acquire)) {
            const now = nowNs(c.io);
            if (now - began < 2 * std.time.ns_per_ms) {
                std.atomic.spinLoopHint();
                continue;
            }
            if (now - began >= write_grace_ns) {
                const stopped = if (stop) |s| s.load(.acquire) else false;
                if (stopped or now >= deadline_ns) {
                    c.stuck = w;
                    return if (stopped) error.Stopped else error.TimedOut;
                }
            }
            c.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        w.th.join();
        const ok = w.ok;
        w.free();
        if (!ok) return error.WorkerExited;
    }

    /// The next whole line (in `a`), waiting until `deadline_ns` (awake
    /// clock) and while `stop` is unset.
    fn readLine(c: *Client, a: Allocator, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error![]const u8 {
        var chunk: [65536]u8 = undefined;
        while (true) {
            if (std.mem.indexOfScalar(u8, c.pending.items, '\n')) |nl| {
                c.taken += nl + 1;
                if (c.taken > max_taken) return error.TooMuchOutput;
                const line = try a.dupe(u8, std.mem.trim(u8, c.pending.items[0..nl], " \t\r"));
                const rest = c.pending.items.len - nl - 1;
                std.mem.copyForwards(u8, c.pending.items[0..rest], c.pending.items[nl + 1 ..]);
                c.pending.shrinkRetainingCapacity(rest);
                if (line.len == 0) continue;
                return line;
            }
            if (c.pending.items.len > max_line) return error.LineTooLong;
            if (stop.load(.acquire)) return error.Stopped;
            if (nowNs(c.io) >= deadline_ns) return error.TimedOut;
            if (!proc.readableWithin(c.io, c.stdout, 100)) continue;
            const got = c.stdout.readStreaming(c.io, &.{&chunk}) catch return error.WorkerExited;
            if (got == 0) return error.WorkerExited;
            try c.pending.appendSlice(c.gpa, chunk[0..got]);
        }
    }

    /// What a prompt gathers while its answer is awaited.
    const Sink = struct {
        text: std.ArrayList(u8) = .empty,
        calls: u32 = 0,
        asked: u32 = 0,
        refused: u32 = 0,
        used: u64 = 0,
        cost: f64 = 0,
        currency: []const u8 = "",
    };

    /// One request and its answer's `result`, as JSON. What the worker
    /// asks or tells meanwhile goes to `handler` and `sink` (a call that
    /// has neither refuses its questions).
    fn call(c: *Client, a: Allocator, method: []const u8, params_json: []const u8, handler: ?Handler, sink: ?*Sink, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!jv.Value {
        const id = c.next_id;
        c.next_id += 1;
        try c.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params_json }), stop, deadline_ns);
        while (true) {
            const line = try c.readLine(a, stop, deadline_ns);
            const v = jv.parse(a, line) orelse continue;
            if (v != .object) continue;
            if (jv.str(jv.get(v, "method"))) |m| {
                if (jv.get(v, "id")) |their_id| {
                    try c.answerRequest(a, m, their_id, jv.get(v, "params"), handler, sink, stop, deadline_ns);
                } else if (std.mem.eql(u8, m, "session/update")) {
                    if (sink) |s| {
                        try takeUpdate(a, s, jv.get(jv.get(v, "params"), "update"), handler);
                        if (c.limits.calls) |max| if (s.calls > max) return error.OverSteps;
                        if (c.limits.tokens) |max| if (s.used > max) return error.OverTokens;
                        if (c.limits.cost) |max| if (s.cost > max) return error.OverCost;
                    }
                } else if (std.mem.eql(u8, m, "auth/status_update")) {
                    if (jv.str(jv.at(v, &.{ "params", "state" }))) |state| c.signed_out = std.mem.eql(u8, state, "unauthenticated");
                }
                continue;
            }
            if ((jv.int(jv.get(v, "id")) orelse continue) != id) continue;
            if (jv.get(v, "error")) |err| {
                const msg = jv.str(jv.get(err, "message")) orelse "the worker refused";
                c.last_error_len = @min(msg.len, c.last_error.len);
                @memcpy(c.last_error[0..c.last_error_len], msg[0..c.last_error_len]);
                if ((jv.int(jv.get(err, "code")) orelse 0) == -32000) return error.AuthRequired;
                return error.WorkerRefused;
            }
            return jv.get(v, "result") orelse error.BadAnswer;
        }
    }

    /// The worker asked something of the client. Only a permission
    /// question is answered; every other method is one this client does
    /// not offer.
    fn answerRequest(c: *Client, a: Allocator, method: []const u8, their_id: jv.Value, params: ?jv.Value, handler: ?Handler, sink: ?*Sink, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        const id_json = std.json.Stringify.valueAlloc(a, their_id, .{}) catch return error.OutOfMemory;
        if (!std.mem.eql(u8, method, "session/request_permission")) {
            return c.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_json}), stop, deadline_ns);
        }
        const tc = jv.get(params, "toolCall");
        const input = if (jv.get(tc, "rawInput")) |raw| (std.json.Stringify.valueAlloc(a, raw, .{}) catch return error.OutOfMemory) else "";
        var paths: std.ArrayList([]const u8) = .empty;
        for (jv.arr(jv.get(tc, "locations")) orelse &.{}) |loc| {
            if (jv.str(jv.get(loc, "path"))) |p| paths.append(a, p) catch return error.OutOfMemory;
        }
        const asked: ToolCall = .{
            .id = jv.str(jv.get(tc, "toolCallId")) orelse "",
            .title = jv.str(jv.get(tc, "title")) orelse "",
            .kind = jv.str(jv.get(tc, "kind")) orelse "other",
            .input = input,
            .paths = paths.items,
        };
        const allowed = if (handler) |h| h.permit(h.ctx, a, asked) else false;
        if (sink) |s| {
            s.asked += 1;
            if (!allowed) s.refused += 1;
        }
        // the option of the kind decided: once only, never "always" (the
        // gate remembers, not the worker)
        const want = if (allowed) "allow_once" else "reject_once";
        var option: ?[]const u8 = null;
        for (jv.arr(jv.get(params, "options")) orelse &.{}) |o| {
            if (std.mem.eql(u8, jv.str(jv.get(o, "kind")) orelse "", want)) {
                option = jv.str(jv.get(o, "optionId"));
                break;
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":", .{id_json});
        if (option) |opt| {
            try out.appendSlice(a, "{\"outcome\":\"selected\",\"optionId\":");
            try util.jsonString(&out, a, opt);
            try out.appendSlice(a, "}}}");
        } else {
            // no option says what was decided: nothing is selected, which
            // a worker must not take as leave
            try out.appendSlice(a, "{\"outcome\":\"cancelled\"}}}");
        }
        try c.send(out.items, stop, deadline_ns);
    }

    fn takeUpdate(a: Allocator, s: *Sink, update: ?jv.Value, handler: ?Handler) Error!void {
        const kind = jv.str(jv.get(update, "sessionUpdate")) orelse return;
        if (std.mem.eql(u8, kind, "agent_message_chunk")) {
            const content = jv.get(update, "content");
            if (!std.mem.eql(u8, jv.str(jv.get(content, "type")) orelse "", "text")) return;
            const words = jv.str(jv.get(content, "text")) orelse return;
            const room = max_text -| s.text.items.len;
            try s.text.appendSlice(a, words[0..@min(words.len, room)]);
        } else if (std.mem.eql(u8, kind, "tool_call")) {
            s.calls += 1;
            if (handler) |h| if (h.did) |did| did(h.ctx, jv.str(jv.get(update, "kind")) orelse "other", jv.str(jv.get(update, "title")) orelse "");
        } else if (std.mem.eql(u8, kind, "usage_update")) {
            if (jv.int(jv.get(update, "used"))) |u| s.used = @intCast(@max(0, u));
            if (jv.get(update, "cost")) |cost| {
                if (jv.num(jv.get(cost, "amount"))) |amt| s.cost = amt;
                if (jv.str(jv.get(cost, "currency"))) |cur| s.currency = cur;
            }
        }
    }

    /// The handshake: versions and what the worker can do. A worker that
    /// speaks another version is refused.
    pub fn initialize(c: *Client, a: Allocator, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        // no file or terminal methods are offered: an omitted capability is unsupported
        const params = std.fmt.comptimePrint("{{\"protocolVersion\":{d},\"clientCapabilities\":{{}},\"clientInfo\":{{\"name\":\"harness\",\"title\":\"Gweyn Harness\",\"version\":\"1\"}}}}", .{protocol_version});
        const res = try c.call(a, "initialize", params, null, null, stop, deadline_ns);
        if ((jv.int(jv.get(res, "protocolVersion")) orelse 0) != protocol_version) return error.UnsupportedVersion;
        const caps = jv.get(res, "agentCapabilities");
        c.load_session = jv.boolean(jv.get(caps, "loadSession")) orelse false;
        c.mcp_http = jv.boolean(jv.at(caps, &.{ "mcpCapabilities", "http" })) orelse false;
        c.auth_methods_len = 0;
        for (jv.arr(jv.get(res, "authMethods")) orelse &.{}) |m| {
            const id = jv.str(jv.get(m, "id")) orelse continue;
            // one it runs in a terminal is the owner's to start, never harness's
            if (std.mem.eql(u8, jv.str(jv.get(m, "type")) orelse "", "terminal")) continue;
            if (id.len == 0 or std.mem.indexOfScalar(u8, id, '\n') != null or c.auth_methods_len + id.len + 1 > c.auth_methods.len) continue;
            @memcpy(c.auth_methods[c.auth_methods_len..][0..id.len], id);
            c.auth_methods[c.auth_methods_len + id.len] = '\n';
            c.auth_methods_len += id.len + 1;
        }
    }

    /// The sign-in methods' ids, ", " between them ("": it named none).
    pub fn authMethods(c: *const Client, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, c.auth_methods[0..c.auth_methods_len], '\n');
        while (it.next()) |id| {
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, id);
        }
        return out.items;
    }

    /// Asks the worker to use the sign-in it already has, by the method
    /// `method_id` (one of `authMethods`). It is the worker that signs in:
    /// nothing of harness's is sent.
    pub fn authenticate(c: *Client, a: Allocator, method_id: []const u8, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"methodId\":");
        try util.jsonString(&p, a, method_id);
        try p.appendSlice(a, "}");
        _ = try c.call(a, "authenticate", p.items, null, null, stop, deadline_ns);
    }

    /// Puts the session in the worker's mode `mode_id` (one that asks
    /// before it acts, so the gate decides).
    pub fn setMode(c: *Client, a: Allocator, session: []const u8, mode_id: []const u8, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"sessionId\":");
        try util.jsonString(&p, a, session);
        try p.appendSlice(a, ",\"modeId\":");
        try util.jsonString(&p, a, mode_id);
        try p.appendSlice(a, "}");
        _ = try c.call(a, "session/set_mode", p.items, null, null, stop, deadline_ns);
    }

    /// A new session in `cwd` (an absolute path), with the MCP servers
    /// `mcp_json` (a JSON array as the protocol has them; "[]" for none).
    /// Returns its id.
    pub fn newSession(c: *Client, a: Allocator, cwd: []const u8, mcp_json: []const u8, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error![]const u8 {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"cwd\":");
        try util.jsonString(&p, a, cwd);
        try p.print(a, ",\"mcpServers\":{s}}}", .{mcp_json});
        const res = try c.call(a, "session/new", p.items, null, null, stop, deadline_ns);
        return jv.str(jv.get(res, "sessionId")) orelse error.BadAnswer;
    }

    /// Takes up session `id` again (a worker that can: `load_session`).
    /// What it replays of the earlier conversation is not kept.
    pub fn loadSession(c: *Client, a: Allocator, id: []const u8, cwd: []const u8, mcp_json: []const u8, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!void {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"sessionId\":");
        try util.jsonString(&p, a, id);
        try p.appendSlice(a, ",\"cwd\":");
        try util.jsonString(&p, a, cwd);
        try p.print(a, ",\"mcpServers\":{s}}}", .{mcp_json});
        _ = try c.call(a, "session/load", p.items, null, null, stop, deadline_ns);
    }

    /// Gives `text` to the session as a prompt and waits for the turn's
    /// end. A stop or the deadline cancels the turn and ends in the error.
    pub fn prompt(c: *Client, a: Allocator, session: []const u8, text: []const u8, handler: Handler, stop: *const std.atomic.Value(bool), deadline_ns: i128) Error!Turn {
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(a, "{\"sessionId\":");
        try util.jsonString(&p, a, session);
        try p.appendSlice(a, ",\"prompt\":[{\"type\":\"text\",\"text\":");
        try util.jsonString(&p, a, text);
        try p.appendSlice(a, "}]}");
        var sink: Sink = .{};
        const res = c.call(a, "session/prompt", p.items, handler, &sink, stop, deadline_ns) catch |e| {
            switch (e) {
                error.Stopped, error.TimedOut, error.OverSteps, error.OverTokens, error.OverCost => c.cancel(a, session),
                else => {},
            }
            return e;
        };
        const why = jv.str(jv.get(res, "stopReason")) orelse "";
        return .{
            .text = sink.text.items,
            .stop = std.meta.stringToEnum(StopReason, why) orelse .other,
            .calls = sink.calls,
            .asked = sink.asked,
            .refused = sink.refused,
            .used_tokens = sink.used,
            .cost = sink.cost,
            .currency = sink.currency,
        };
    }

    /// Tells the worker to stop the session's turn (a notification: no answer).
    pub fn cancel(c: *Client, a: Allocator, session: []const u8) void {
        var p: std.ArrayList(u8) = .empty;
        p.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":") catch return;
        util.jsonString(&p, a, session) catch return;
        p.appendSlice(a, "}}") catch return;
        // told whatever stopped the turn; a worker that is not reading
        // is not waited for long
        c.send(p.items, null, nowNs(c.io) + 2 * std.time.ns_per_s) catch {};
    }
};

const is_linux = builtin.os.tag == .linux;

/// Whether the program `name` is there, looked for as the system does
/// when it starts one: in the folders of PATH, unless the name has a
/// folder in it.
fn programThere(io: Io, name: []const u8, cwd: []const u8, vars: *const std.process.Environ.Map) bool {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const p = if (std.fs.path.isAbsolute(name)) name else std.fmt.bufPrint(&buf, "{s}/{s}", .{ cwd, name }) catch return true;
        Io.Dir.cwd().access(io, p, .{}) catch return false;
        return true;
    }
    var it = std.mem.tokenizeScalar(u8, vars.get("PATH") orelse "/usr/local/bin:/bin:/usr/bin", ':');
    while (it.next()) |dir| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        Io.Dir.cwd().access(io, p, .{}) catch continue;
        return true;
    }
    return false;
}

fn killTree(id: std.process.Child.Id, job: *const proc.Job) void {
    if (is_windows) {
        job.kill(id);
    } else {
        std.posix.kill(-id, .KILL) catch {};
        std.posix.kill(id, .KILL) catch {};
    }
}

pub fn nowNs(io: Io) i128 {
    return Io.Clock.awake.now(io).nanoseconds;
}

// ---- tests (against `harness-fake --acp`) ----

const t = std.testing;
const fake_path = if (builtin.is_test) @import("build_options").fake_path else "";

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    ws: []const u8,
    fake: []const u8,
    vars: std.process.Environ.Map,
    stop: std.atomic.Value(bool) = .init(false),
    /// What the fake owner answers a permission question, and what was asked.
    allow: bool = true,
    asked_title: []const u8 = "",
    asked_kind: []const u8 = "",
    asked_input: []const u8 = "",
    did: u32 = 0,

    fn init(f: *Fx) !void {
        f.arena_state = .init(t.allocator);
        f.tmp = t.tmpDir(.{});
        f.stop = .init(false);
        f.allow = true;
        f.asked_title = "";
        f.asked_kind = "";
        f.asked_input = "";
        f.did = 0;
        try f.tmp.dir.createDirPath(t.io, "ws");
        f.ws = try f.tmp.dir.realPathFileAlloc(t.io, "ws", f.a());
        f.fake = try Io.Dir.cwd().realPathFileAlloc(t.io, fake_path, f.a());
        f.vars = std.process.Environ.Map.init(f.a());
        try f.vars.put("PATH", "/usr/bin:/bin");
        try f.vars.put("ACP_FAKE_LOG", f.ws);
    }

    fn deinit(f: *Fx) void {
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    fn a(f: *Fx) Allocator {
        return f.arena_state.allocator();
    }

    fn start(f: *Fx) !*Client {
        return Client.start(t.allocator, t.io, &.{ f.fake, "--acp" }, f.ws, &f.vars);
    }

    fn soon(f: *Fx) i128 {
        _ = f;
        return nowNs(t.io) + 10 * std.time.ns_per_s;
    }

    fn handler(f: *Fx) Handler {
        return .{ .ctx = f, .permit = permit, .did = didFn };
    }

    fn permit(ctx: *anyopaque, arena: Allocator, call: ToolCall) bool {
        const f: *Fx = @ptrCast(@alignCast(ctx));
        _ = arena;
        f.asked_title = f.a().dupe(u8, call.title) catch "";
        f.asked_kind = f.a().dupe(u8, call.kind) catch "";
        f.asked_input = f.a().dupe(u8, call.input) catch "";
        return f.allow;
    }

    fn didFn(ctx: *anyopaque, kind: []const u8, title: []const u8) void {
        const f: *Fx = @ptrCast(@alignCast(ctx));
        _ = kind;
        _ = title;
        f.did += 1;
    }

    fn requests(f: *Fx) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, "ws/acp-requests.jsonl", f.a(), .limited(1 << 20));
    }
};

test "a_prompt_gathers_the_workers_words_its_calls_and_what_it_cost" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    try t.expect(c.load_session and c.mcp_http);
    // the ways it can be signed in, but the one it runs in a terminal
    try t.expectEqualStrings("fake-login, fake-key", try c.authMethods(f.a()));
    const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    try t.expectEqualStrings("sess-1", session);
    const turn = try c.prompt(f.a(), session, "tidy up WRITE out.txt", f.handler(), &f.stop, f.soon());
    // its words came in two chunks
    try t.expectEqualStrings("did: tidy up WRITE out.txt (prompt 1)", turn.text);
    try t.expectEqual(StopReason.end_turn, turn.stop);
    try t.expectEqual(@as(u32, 1), turn.calls);
    try t.expectEqual(@as(u32, 1), f.did);
    try t.expectEqual(@as(u32, 0), turn.asked);
    try t.expectEqual(@as(u64, 1234), turn.used_tokens);
    try t.expectEqual(@as(f64, 0.25), turn.cost);
    try t.expectEqualStrings("USD", turn.currency);
    // it worked in the folder it was started in, with its own tools
    const made = try f.tmp.dir.readFileAlloc(t.io, "ws/out.txt", f.a(), .limited(100));
    try t.expectEqualStrings("written by the worker\n", made);
    // what it was sent: no file or terminal methods offered, the folder, no servers
    const sent = try f.requests();
    try t.expect(std.mem.indexOf(u8, sent, "\"clientCapabilities\":{}") != null);
    try t.expect(std.mem.indexOf(u8, sent, "\"mcpServers\":[]") != null);
    try t.expect(std.mem.indexOf(u8, sent, "\"prompt\":[{\"type\":\"text\",\"text\":\"tidy up WRITE out.txt\"}]") != null);
    // a second prompt goes on in the same session
    const again = try c.prompt(f.a(), session, "and more", f.handler(), &f.stop, f.soon());
    try t.expectEqualStrings("did: and more (prompt 2)", again.text);
}

test "a_permission_question_is_answered_for_this_once_never_for_always" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    const yes = try c.prompt(f.a(), session, "clean ASK", f.handler(), &f.stop, f.soon());
    // the worker offered "always" first: "once" was chosen
    try t.expect(std.mem.indexOf(u8, yes.text, "told: yes") != null);
    try t.expect(std.mem.indexOf(u8, yes.text, "yes-always") == null);
    try t.expectEqual(@as(u32, 1), yes.asked);
    try t.expectEqual(@as(u32, 0), yes.refused);
    try t.expectEqualStrings("rm -rf build", f.asked_title);
    try t.expectEqualStrings("execute", f.asked_kind);
    try t.expectEqualStrings("{\"command\":\"rm -rf build\"}", f.asked_input);
    f.allow = false;
    const no = try c.prompt(f.a(), session, "clean ASK", f.handler(), &f.stop, f.soon());
    try t.expect(std.mem.indexOf(u8, no.text, "told: no") != null);
    try t.expectEqual(@as(u32, 1), no.refused);
    // a refused call was not made
    try t.expectEqual(@as(u32, 0), no.calls);
}

fn stopLater(flag: *std.atomic.Value(bool)) void {
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    flag.store(true, .release);
}

test "a_stop_or_the_deadline_cancels_the_workers_turn" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    const th = try std.Thread.spawn(.{}, stopLater, .{&f.stop});
    try t.expectError(error.Stopped, c.prompt(f.a(), session, "HANG", f.handler(), &f.stop, f.soon()));
    th.join();
    f.stop.store(false, .release);
    try t.expectError(error.TimedOut, c.prompt(f.a(), session, "HANG", f.handler(), &f.stop, nowNs(t.io) + 300 * std.time.ns_per_ms));
    // the worker was told both times
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 20) {
        if (std.mem.count(u8, f.requests() catch "", "\"method\":\"session/cancel\"") == 2) break;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, try f.requests(), "\"method\":\"session/cancel\""));
}

test "a_prompt_is_cancelled_when_the_worker_reports_more_than_it_may_use" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    // the stand-in reports one call for WRITE, 1234 tokens and 0.25 USD
    c.limits = .{ .calls = 1, .tokens = 1234, .cost = 0.25 };
    _ = try c.prompt(f.a(), session, "WRITE a.txt", f.handler(), &f.stop, f.soon());
    c.limits = .{ .calls = 0 };
    try t.expectError(error.OverSteps, c.prompt(f.a(), session, "WRITE b.txt", f.handler(), &f.stop, f.soon()));
    c.limits = .{ .tokens = 1233 };
    try t.expectError(error.OverTokens, c.prompt(f.a(), session, "more", f.handler(), &f.stop, f.soon()));
    c.limits = .{ .cost = 0.2 };
    try t.expectError(error.OverCost, c.prompt(f.a(), session, "more", f.handler(), &f.stop, f.soon()));
    // the worker was told to stop each time
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 20) {
        if (std.mem.count(u8, f.requests() catch "", "\"method\":\"session/cancel\"") == 3) break;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, try f.requests(), "\"method\":\"session/cancel\""));
}

test "a_worker_that_stops_reading_does_not_hold_the_writer_past_the_deadline" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    try c.initialize(f.a(), &f.stop, f.soon());
    const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    const turn = try c.prompt(f.a(), session, "DEAF", f.handler(), &f.stop, f.soon());
    try t.expectEqualStrings("did: DEAF (prompt 1)", turn.text);
    // more than any pipe holds, to a worker that reads nothing more
    const big = try f.a().alloc(u8, 8 << 20);
    @memset(big, 'x');
    const began = nowNs(t.io);
    try t.expectError(error.TimedOut, c.prompt(f.a(), session, big, f.handler(), &f.stop, began + 400 * std.time.ns_per_ms));
    // and nothing after it waits for that line
    try t.expectError(error.TimedOut, c.prompt(f.a(), session, "more", f.handler(), &f.stop, f.soon()));
    // ending the worker ends the write
    c.deinit();
    try t.expect(nowNs(t.io) - began < 10 * std.time.ns_per_s);
}

test "when_harness_is_gone_the_minder_ends_the_workers_group" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    // every worker has one: beside it, or on Linux as its parent
    const c = try f.start();
    try t.expect(if (is_linux) c.minded and c.minder == null else c.minder != null);
    c.deinit();
    // a group with a child of its own, as a worker with a shell command
    var group = try std.process.spawn(t.io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 300 & sleep 300" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    var num: [24]u8 = undefined;
    var minder = try std.process.spawn(t.io, .{ .argv = &.{ fake_path, "--" ++ proc.mind_arg, try std.fmt.bufPrint(&num, "{d}", .{group.id.?}) }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    // while its pipe is open it does nothing
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    try std.posix.kill(group.id.?, .CONT);
    // harness gone: the pipe ends
    minder.stdin.?.close(t.io);
    minder.stdin = null;
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try minder.wait(t.io));
    const pgid = group.id.?;
    try t.expectEqual(std.process.Child.Term{ .signal = .KILL }, try group.wait(t.io));
    // the second sleep too: nothing is left in the group
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 20) {
        std.posix.kill(-pgid, .CONT) catch break;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try t.expectError(error.ProcessNotFound, std.posix.kill(-pgid, .CONT));
}

/// The number in the file `name` of the test's folder, once it is written.
fn pidIn(f: *Fx, name: []const u8) !std.posix.pid_t {
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 20) {
        var buf: [32]u8 = undefined;
        const text = f.tmp.dir.readFile(t.io, name, &buf) catch "";
        if (std.mem.endsWith(u8, text, "\n")) return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return error.TestUnexpectedResult;
}

/// Whether the process `pid` is gone within three seconds.
fn goneSoon(pid: std.posix.pid_t) bool {
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 20) {
        if (proc.hasEnded(t.io, pid)) return true;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return false;
}

/// A worker that starts one child in a session of its own and one that
/// it leaves to the system, each of which writes its number down.
const strays =
    \\setsid sh -c 'echo $$ > ws/own-session; exec sleep 300' &
    \\( setsid sh -c 'echo $$ > ws/left-behind; exec sleep 300' & )
    \\echo $$ > ws/worker
    \\exec sleep 300
    \\
;

test "a_workers_child_that_left_its_group_is_ended_with_the_worker" {
    if (!is_linux) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "strays.sh", .data = strays });
    const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a());
    const c = try Client.start(t.allocator, t.io, &.{ "/bin/sh", "strays.sh" }, dir, &f.vars);
    try t.expect(c.minded);
    const own = try pidIn(&f, "ws/own-session");
    const left = try pidIn(&f, "ws/left-behind");
    const worker = try pidIn(&f, "ws/worker");
    // neither is in the worker's group any more
    try t.expect(std.os.linux.getpgid(own) != std.os.linux.getpgid(worker));
    try t.expect(std.os.linux.getpgid(left) != std.os.linux.getpgid(worker));
    try t.expect(!proc.hasEnded(t.io, own) and !proc.hasEnded(t.io, left));
    c.deinit();
    try t.expect(goneSoon(worker));
    try t.expect(goneSoon(own));
    try t.expect(goneSoon(left));
}

test "a_program_is_looked_for_in_the_path_or_where_its_name_says" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(programThere(t.io, "sh", f.ws, &f.vars));
    try t.expect(programThere(t.io, "/bin/sh", f.ws, &f.vars));
    try t.expect(!programThere(t.io, "no-such-program-here", f.ws, &f.vars));
    try t.expect(!programThere(t.io, "./tool", f.ws, &f.vars));
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/tool", .data = "#!/bin/sh\n" });
    try t.expect(programThere(t.io, "./tool", f.ws, &f.vars));
    if (is_linux) try t.expectError(error.FileNotFound, Client.start(t.allocator, t.io, &.{"no-such-program-here"}, f.ws, &f.vars));
}

test "when_the_worker_ends_by_itself_what_it_left_running_is_ended" {
    if (!is_linux) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "strays.sh", .data = "setsid sh -c 'echo $$ > ws/own-session; exec sleep 300' &\nwhile [ ! -s ws/own-session ]; do sleep 0.05; done\n" });
    const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a());
    const c = try Client.start(t.allocator, t.io, &.{ "/bin/sh", "strays.sh" }, dir, &f.vars);
    defer c.deinit();
    const own = try pidIn(&f, "ws/own-session");
    try t.expect(goneSoon(own));
}

test "when_harness_is_gone_the_workers_parent_ends_what_the_worker_started" {
    if (!is_linux) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "strays.sh", .data = strays });
    // a stand-in for harness: it starts the worker's parent and is gone
    // once the worker's children have written their numbers
    const gone = try std.fmt.allocPrint(f.a(), "'{s}' --{s} /bin/sh strays.sh &\nwhile [ ! -s ws/left-behind ] || [ ! -s ws/own-session ] || [ ! -s ws/worker ]; do sleep 0.05; done\n", .{ f.fake, proc.mind_run_arg });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "harness.sh", .data = gone });
    const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a());
    var stand_in = try std.process.spawn(t.io, .{ .argv = &.{ "/bin/sh", "harness.sh" }, .cwd = .{ .path = dir }, .environ_map = &f.vars, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    _ = try stand_in.wait(t.io);
    const own = try pidIn(&f, "ws/own-session");
    const left = try pidIn(&f, "ws/left-behind");
    const worker = try pidIn(&f, "ws/worker");
    // it looks once a second
    try t.expect(goneSoon(worker));
    try t.expect(goneSoon(own));
    try t.expect(goneSoon(left));
}

test "on_windows_a_workers_grandchild_is_ended_with_it" {
    if (!is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const sys = try proc.systemDir(f.a());
    var vars = std.process.Environ.Map.init(f.a());
    try vars.put("PATH", sys);
    try vars.put("SystemRoot", try std.fs.path.resolve(f.a(), &.{ sys, ".." }));
    // cmd starts a ping in the background and one it waits for
    const cmd = try std.fs.path.join(f.a(), &.{ sys, "cmd.exe" });
    const c = try Client.start(t.allocator, t.io, &.{ cmd, "/c", "start /b ping -n 300 127.0.0.1 >nul & ping -n 300 127.0.0.1 >nul" }, f.ws, &vars);
    var watch = c.job.second();
    defer watch.close();
    try t.expect(watch.handle != null);
    var tries: u32 = 0;
    while ((watch.active() orelse 0) < 3 and tries < 250) : (tries += 1) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    try t.expect((watch.active() orelse 0) >= 3);
    c.deinit();
    try t.expect(watch.waitEmpty(t.io, 5000, null));
}

test "a_worker_that_exits_refuses_or_is_not_signed_in_ends_in_its_own_error" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    {
        const c = try f.start();
        defer c.deinit();
        try c.initialize(f.a(), &f.stop, f.soon());
        const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
        try t.expectError(error.WorkerRefused, c.prompt(f.a(), session, "REFUSE", f.handler(), &f.stop, f.soon()));
        try t.expectEqualStrings("the model is not there today", c.lastError());
        try t.expectError(error.WorkerExited, c.prompt(f.a(), session, "CRASH", f.handler(), &f.stop, f.soon()));
    }
    {
        try f.vars.put("ACP_FAKE_AUTH", "1");
        const c = try f.start();
        defer c.deinit();
        try c.initialize(f.a(), &f.stop, f.soon());
        try t.expectError(error.AuthRequired, c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon()));
        // a method it does not have is refused; the one it has lets a session open
        try t.expectError(error.WorkerRefused, c.authenticate(f.a(), "no-such", &f.stop, f.soon()));
        try c.authenticate(f.a(), "fake-login", &f.stop, f.soon());
        const session = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
        try c.setMode(f.a(), session, "default", &f.stop, f.soon());
        const turn = try c.prompt(f.a(), session, "hello", f.handler(), &f.stop, f.soon());
        try t.expect(std.mem.indexOf(u8, turn.text, "; mode: default") != null);
        _ = f.vars.swapRemove("ACP_FAKE_AUTH");
    }
    {
        try f.vars.put("ACP_FAKE_VERSION", "2");
        const c = try f.start();
        defer c.deinit();
        try t.expectError(error.UnsupportedVersion, c.initialize(f.a(), &f.stop, f.soon()));
    }
}

test "a_worker_that_opens_a_session_signed_out_is_known_by_what_it_says_beside_it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try Client.start(t.allocator, t.io, &.{ f.fake, "--acp", "quiet" }, f.ws, &f.vars);
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    try t.expect(!c.signed_out);
    _ = try c.newSession(f.a(), f.ws, "[]", &f.stop, f.soon());
    try t.expect(c.signed_out);
}

test "a_session_is_taken_up_again_and_its_replay_is_not_new_words" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const c = try f.start();
    defer c.deinit();
    try c.initialize(f.a(), &f.stop, f.soon());
    try c.loadSession(f.a(), "sess-1", f.ws, "[]", &f.stop, f.soon());
    const turn = try c.prompt(f.a(), "sess-1", "go on", f.handler(), &f.stop, f.soon());
    try t.expectEqualStrings("did: go on (prompt 2)", turn.text);
}
