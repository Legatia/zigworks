//! MCP server over stdio: newline-delimited JSON-RPC 2.0 on stdin/stdout.
//! Nothing but protocol messages is ever written to stdout.
//!
//! Tools are thin wrappers over the session model in client.zig; they talk
//! to session servers in-process, not through the CLI.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const client = @import("client.zig");
const server = @import("server.zig");
const regex = @import("regex.zig");
const run_mod = @import("run.zig");
const sys = @import("sys.zig");

const supported_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };
const default_version = "2025-06-18";
const max_ms = 60_000;
const max_line = 4 << 20;
const start_idle_ms = 300;
/// headterm_start returns once the program's first output has been quiet
/// for start_idle_ms, or after this long if it prints nothing.
const start_timeout_ms = 2_000;
/// Sessions started over MCP end after an hour without requests or output,
/// unless the caller passes another ttl_s (0 disables it).
const default_ttl_s = 3600;
const max_ttl_s = 30 * 24 * 3600;

/// Reads requests from stdin until EOF and writes replies to stdout.
pub fn serve(io: std.Io, gpa: Allocator) !void {
    const in_buf = try gpa.alloc(u8, max_line);
    defer gpa.free(in_buf);
    var reader = std.Io.File.stdin().readerStreaming(io, in_buf);
    var out_buf: [8192]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &writer.interface;

    var stdin: Stdin = .{ .gpa = gpa, .in = &reader.interface, .in_fd = sys.stdin() };
    // One diff marker per MCP server process, separate from CLI users and
    // other agents watching the same session.
    stdin.client_id = std.fmt.bufPrint(&stdin.client_id_buf, "mcp-{d}", .{sys.getpid()}) catch "mcp";
    defer stdin.deinit();

    while (true) {
        const line = stdin.next() catch |err| switch (err) {
            error.LineTooLong => {
                const r = try errorReply(gpa, .null, -32700, "request line too long");
                defer gpa.free(r);
                try writeLine(out, r);
                continue;
            },
            else => |e| return e,
        } orelse return;
        defer gpa.free(line);
        if (try handleMessage(io, gpa, line, &stdin)) |r| {
            defer gpa.free(r);
            try writeLine(out, r);
        }
    }
}

fn writeLine(out: *std.Io.Writer, msg: []const u8) !void {
    try out.writeAll(msg);
    try out.writeByte('\n');
    try out.flush();
}

/// Stdin while serving. A tool call that waits on a session keeps reading
/// stdin so it can notice `notifications/cancelled`; anything else that
/// arrives meanwhile is queued and handled afterwards, in order.
const Stdin = struct {
    gpa: Allocator,
    in: *std.Io.Reader,
    in_fd: sys.fd_t,
    client_id_buf: [32]u8 = undefined,
    client_id: []const u8 = "mcp",
    pending: std.ArrayList([]u8) = .empty,
    /// JSON-encoded ids of queued requests that were cancelled.
    cancelled: std.ArrayList([]u8) = .empty,
    eof: bool = false,

    fn deinit(self: *Stdin) void {
        for (self.pending.items) |l| self.gpa.free(l);
        self.pending.deinit(self.gpa);
        for (self.cancelled.items) |c| self.gpa.free(c);
        self.cancelled.deinit(self.gpa);
    }

    /// The next message (caller frees it), or null at end of input.
    fn next(self: *Stdin) !?[]u8 {
        if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
        if (self.eof) return null;
        // `takeDelimiter` also consumes the newline; a final line without one
        // is still returned, and null means end of input.
        const line = (self.in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = self.in.discardDelimiterInclusive('\n') catch {
                    self.eof = true;
                };
                return error.LineTooLong;
            },
            error.ReadFailed => return err,
        }) orelse return null;
        return try self.gpa.dupe(u8, line);
    }

    /// Blocks until `fd` is readable. Returns false if request `id` (JSON
    /// encoded) was cancelled in the meantime. After end of input the
    /// current request still runs to completion.
    fn waitReadable(self: *Stdin, fd: sys.fd_t, id: []const u8) !bool {
        while (true) {
            // Complete lines already buffered never show up in poll().
            while (std.mem.findScalar(u8, self.in.buffered(), '\n') != null) {
                const line = (self.in.takeDelimiter('\n') catch break) orelse break;
                if (try self.absorb(try self.gpa.dupe(u8, line), id)) return false;
            }
            // After end of input only the session is waited for.
            var fds = [_]sys.PollItem{ sys.pollItem(fd, false), sys.pollItem(self.in_fd, false) };
            const watched: []sys.PollItem = if (self.eof) fds[0..1] else &fds;
            try sys.poll(watched, -1);
            if (sys.readable(fds[0])) return true;
            if (!self.eof and sys.readable(fds[1])) {
                if (self.in.buffered().len == self.in.buffer.len) {
                    // A line longer than the buffer: drop it.
                    self.in.toss(self.in.buffered().len);
                }
                self.in.fillMore() catch {
                    self.eof = true;
                    // A final line without a newline is still a message.
                    const rest = self.in.buffered();
                    if (rest.len > 0) {
                        const line = try self.gpa.dupe(u8, rest);
                        self.in.toss(rest.len);
                        if (try self.absorb(line, id)) return false;
                    }
                };
            }
        }
    }

    /// Takes ownership of `line`. Returns true if it cancels request `id`.
    fn absorb(self: *Stdin, line: []u8, id: []const u8) !bool {
        if (try cancelledId(self.gpa, line)) |target| {
            self.gpa.free(line);
            if (std.mem.eql(u8, target, id)) {
                self.gpa.free(target);
                return true;
            }
            if (self.cancelled.items.len >= 64) self.gpa.free(self.cancelled.orderedRemove(0));
            try self.cancelled.append(self.gpa, target);
            return false;
        }
        try self.pending.append(self.gpa, line);
        return false;
    }

    /// True (and forgets it) if request `id` was cancelled while queued.
    fn takeCancelled(self: *Stdin, id: []const u8) bool {
        for (self.cancelled.items, 0..) |c, i| {
            if (std.mem.eql(u8, c, id)) {
                self.gpa.free(self.cancelled.orderedRemove(i));
                return true;
            }
        }
        return false;
    }
};

/// If `line` is a notifications/cancelled message, its JSON-encoded
/// requestId (caller frees).
fn cancelledId(gpa: Allocator, line: []const u8) Allocator.Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const msg = json.parseFromSliceLeaky(json.Value, arena_state.allocator(), line, .{}) catch return null;
    if (msg != .object) return null;
    const method = msg.object.get("method") orelse return null;
    if (method != .string or !eql(method.string, "notifications/cancelled")) return null;
    const params = msg.object.get("params") orelse return null;
    if (params != .object) return null;
    const id = params.object.get("requestId") orelse return null;
    return try json.Stringify.valueAlloc(gpa, id, .{});
}

/// Handles one JSON-RPC message. Returns the reply (without newline,
/// caller owns it), or null for notifications.
pub fn handleLine(io: std.Io, gpa: Allocator, line: []const u8) Allocator.Error!?[]u8 {
    return handleMessage(io, gpa, line, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable, // only reachable with stdin attached
    };
}

fn handleMessage(io: std.Io, gpa: Allocator, line_in: []const u8, stdin: ?*Stdin) !?[]u8 {
    const line = std.mem.trim(u8, line_in, " \t\r");
    if (line.len == 0) return null;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try errorReply(gpa, .null, -32700, "parse error"),
    };
    if (msg != .object) return try errorReply(gpa, .null, -32600, "invalid request: expected a JSON object");
    const obj = msg.object;
    const id = obj.get("id");
    const method = switch (obj.get("method") orelse .null) {
        .string => |s| s,
        else => {
            if (id == null) return null;
            return try errorReply(gpa, id.?, -32600, "invalid request: missing method");
        },
    };
    // Notifications (no id) never get a reply.
    const req_id = id orelse return null;
    const id_json = try json.Stringify.valueAlloc(arena, req_id, .{});
    if (stdin) |in| if (in.takeCancelled(id_json)) return null;

    var d: Dispatch = .{ .io = io, .gpa = gpa, .arena = arena, .stdin = stdin, .id_json = id_json };
    if (stdin) |in| d.client_id = in.client_id;
    const result = d.dispatch(method, obj.get("params")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MethodNotFound => return try errorReply(gpa, req_id, -32601, d.err_msg),
        error.InvalidParams => return try errorReply(gpa, req_id, -32602, d.err_msg),
        // The client gave up on this request: send nothing.
        error.Cancelled => return null,
        else => |e| return e,
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: json.Stringify = .{ .writer = &out.writer };
    writeEnvelope(&jw, req_id, result) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn writeEnvelope(jw: *json.Stringify, id: json.Value, result: Result) !void {
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("result");
    switch (result) {
        .raw => |r| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll(r);
            jw.endWriteRaw();
        },
        .initialize => |version| try jw.write(.{
            .protocolVersion = version,
            .capabilities = .{ .tools = Empty{} },
            .serverInfo = .{ .name = "headterm", .version = server.version },
        }),
        .tool => |t| try jw.write(.{
            .content = &[_]TextContent{.{ .text = t.text }},
            .isError = t.is_error,
        }),
    }
    try jw.endObject();
}

fn errorReply(gpa: Allocator, id: json.Value, code: i32, message: []const u8) Allocator.Error![]u8 {
    return json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
}

const Empty = struct {};
const TextContent = struct {
    type: []const u8 = "text",
    text: []const u8,
};

const ToolResult = struct {
    text: []const u8,
    is_error: bool = false,
};

const Result = union(enum) {
    raw: []const u8,
    initialize: []const u8,
    tool: ToolResult,
};

const DispatchError = error{ MethodNotFound, InvalidParams, Cancelled } || Allocator.Error || sys.PollError;

const Dispatch = struct {
    io: std.Io,
    gpa: Allocator,
    arena: Allocator,
    /// Null in unit tests: session calls then block without watching stdin.
    stdin: ?*Stdin = null,
    id_json: []const u8 = "",
    /// The `styles` argument of the current tool call.
    styles: bool = false,
    /// Diff marker id passed to the session server.
    client_id: []const u8 = "mcp",
    err_msg: []const u8 = "",
    /// Set by a unit test: every argument a tool call asks for is noted
    /// here, a nested one as "then_wait.text".
    asked: ?*std.ArrayList([]const u8) = null,

    fn fail(self: *Dispatch, err: DispatchError, comptime fmt: []const u8, args: anytype) DispatchError {
        self.err_msg = std.fmt.allocPrint(self.arena, fmt, args) catch "invalid params";
        return err;
    }

    fn dispatch(self: *Dispatch, method: []const u8, params: ?json.Value) DispatchError!Result {
        if (eql(method, "initialize")) {
            var version: []const u8 = default_version;
            if (params) |p| if (p == .object) if (p.object.get("protocolVersion")) |v| if (v == .string) {
                for (supported_versions) |s| {
                    if (eql(s, v.string)) version = s;
                }
            };
            return .{ .initialize = version };
        }
        if (eql(method, "ping")) return .{ .raw = "{}" };
        if (eql(method, "tools/list")) return .{ .raw = tools_json };
        if (eql(method, "tools/call")) {
            const p = params orelse return self.fail(error.InvalidParams, "tools/call needs params", .{});
            if (p != .object) return self.fail(error.InvalidParams, "params must be an object", .{});
            const name = switch (p.object.get("name") orelse .null) {
                .string => |s| s,
                else => return self.fail(error.InvalidParams, "params.name must be a string", .{}),
            };
            const arguments: Args = switch (p.object.get("arguments") orelse .null) {
                .object => |o| .{ .d = self, .obj = o },
                .null => .{ .d = self, .obj = null },
                else => return self.fail(error.InvalidParams, "params.arguments must be an object", .{}),
            };
            return .{ .tool = try self.callTool(name, arguments) };
        }
        return self.fail(error.MethodNotFound, "method not found: {s}", .{method});
    }

    fn callTool(self: *Dispatch, tool: []const u8, a: Args) DispatchError!ToolResult {
        if (eql(tool, "headterm_list")) return self.list();
        if (eql(tool, "headterm_run")) return self.runTool(a);
        const name = try a.requiredString("name");
        if (eql(tool, "headterm_start")) {
            self.styles = try a.boolean("styles") orelse false;
            const command = (try a.stringArray("command")) orelse return self.fail(error.InvalidParams, "missing required argument 'command'", .{});
            if (command.len == 0) return self.fail(error.InvalidParams, "'command' must not be empty", .{});
            var opts: client.StartOptions = .{};
            if (try a.int("cols", 2, 1000)) |c| opts.cols = @intCast(c);
            if (try a.int("rows", 1, 1000)) |r| opts.rows = @intCast(r);
            opts.cwd = try a.string("cwd");
            opts.record_path = try a.string("record");
            const ttl = (try a.int("ttl_s", 0, max_ttl_s)) orelse default_ttl_s;
            opts.ttl_s = if (ttl == 0) null else @intCast(ttl);
            const wait = try self.waitSpec(try a.object("then_wait"), .{ .settle_ms = start_idle_ms, .timeout_ms = start_timeout_ms });

            var msg: [256]u8 = undefined;
            const pid = client.startSession(self.gpa, name, command, opts, &msg) catch
                return .{ .text = try std.fmt.allocPrint(self.arena, "start failed: {s}", .{std.mem.sliceTo(&msg, 0)}), .is_error = true };
            var r = try self.waitFor(name, wait);
            r.text = try std.fmt.allocPrint(self.arena, "started {s} pid={d}\n{s}", .{ name, pid, r.text });
            return r;
        }
        if (eql(tool, "headterm_screen")) {
            self.styles = try a.boolean("styles") orelse false;
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(self.arena, &.{ "screen", "--client", self.client_id });
            if (try a.boolean("diff") orelse false) {
                try args.append(self.arena, "--diff");
            } else {
                try args.append(self.arena, "--trim");
            }
            if (self.styles) try args.append(self.arena, "--styles");
            if (try a.int("scrollback", 0, 100_000)) |n| {
                try args.append(self.arena, "--scrollback");
                try args.append(self.arena, try std.fmt.allocPrint(self.arena, "{d}", .{n}));
            }
            return (try self.session(name, args.items)).result();
        }
        if (eql(tool, "headterm_send")) {
            self.styles = try a.boolean("styles") orelse false;
            const keys = (try a.stringArray("keys")) orelse return self.fail(error.InvalidParams, "missing required argument 'keys'", .{});
            const then_wait = try a.object("then_wait");
            const wait = if (then_wait != null) try self.waitSpec(then_wait, .{ .idle_ms = start_idle_ms }) else null;
            const literal = try a.boolean("literal") orelse false;
            const paste = try a.boolean("paste") orelse false;
            const esc_delay = try a.int("esc_delay_ms", 0, 10_000);
            var args: std.ArrayList([]const u8) = .empty;
            try args.append(self.arena, "send");
            if (esc_delay) |ms| try args.appendSlice(self.arena, &.{ "--esc-delay", try std.fmt.allocPrint(self.arena, "{d}", .{ms}) });
            // `--literal` ends option parsing itself; otherwise `--` does,
            // so no element of `keys` is ever read as an option.
            if (paste) {
                try args.appendSlice(self.arena, &.{ "--paste", "--" });
            } else if (literal) {
                try args.append(self.arena, "--literal");
            } else {
                try args.append(self.arena, "--");
            }
            try args.appendSlice(self.arena, keys);
            const sent = try self.session(name, args.items);
            if (sent.is_error) return sent.result();
            if (wait) |w| return self.waitFor(name, w);
            return .{ .text = if (sent.text.len > 0) sent.text else "sent" };
        }
        if (eql(tool, "headterm_wait")) {
            self.styles = try a.boolean("styles") orelse false;
            const wait = try self.waitSpec(a, null);
            return self.waitFor(name, wait);
        }
        if (eql(tool, "headterm_resize")) {
            const cols = (try a.int("cols", 2, 1000)) orelse return self.fail(error.InvalidParams, "missing required argument 'cols'", .{});
            const rows = (try a.int("rows", 1, 1000)) orelse return self.fail(error.InvalidParams, "missing required argument 'rows'", .{});
            const r = try self.session(name, &.{
                "resize",
                try std.fmt.allocPrint(self.arena, "{d}", .{cols}),
                try std.fmt.allocPrint(self.arena, "{d}", .{rows}),
            });
            if (r.is_error) return r.result();
            return .{ .text = try std.fmt.allocPrint(self.arena, "resized {s} to {d}x{d}", .{ name, cols, rows }) };
        }
        if (eql(tool, "headterm_kill")) {
            const r = try self.session(name, &.{"kill"});
            if (r.is_error) return r.result();
            return .{ .text = try std.fmt.allocPrint(self.arena, "killed {s}", .{name}) };
        }
        return self.fail(error.InvalidParams, "unknown tool: {s}", .{tool});
    }

    const WaitSpec = struct {
        settle_ms: ?i64 = null,
        text: ?[]const u8 = null,
        regex: ?[]const u8 = null,
        gone: ?[]const u8 = null,
        idle_ms: ?i64 = null,
        exit: bool = false,
        timeout_ms: ?i64 = null,
        /// The caller asked for a condition; failing it is a tool error.
        explicit: bool = false,
    };

    /// Reads {text?, regex?, gone?, idle_ms?, settle_ms?, exit?,
    /// timeout_ms?}. Without a condition, `default` is used, or the call is
    /// rejected when there is none.
    fn waitSpec(self: *Dispatch, args: ?Args, default: ?WaitSpec) DispatchError!WaitSpec {
        var w: WaitSpec = .{};
        if (args) |a| {
            w.text = try a.string("text");
            w.gone = try a.string("gone");
            w.regex = try a.string("regex");
            if (w.regex) |pattern| {
                var diag: regex.Diagnostic = .{};
                var re = regex.Regex.compile(self.gpa, pattern, &diag) catch |err| switch (err) {
                    error.BadRegex => return self.fail(error.InvalidParams, "bad regex: {s}", .{diag.message()}),
                    else => |e| return e,
                };
                re.deinit();
            }
            w.idle_ms = try a.int("idle_ms", 0, max_ms);
            w.settle_ms = try a.int("settle_ms", 0, max_ms);
            w.exit = try a.boolean("exit") orelse false;
            w.timeout_ms = try a.int("timeout_ms", 0, max_ms);
        }
        if (w.text != null or w.regex != null or w.gone != null or w.idle_ms != null or w.settle_ms != null or w.exit) {
            w.explicit = true;
            return w;
        }
        var d = default orelse return self.fail(error.InvalidParams, "wait needs at least one of 'text', 'regex', 'gone', 'idle_ms', 'settle_ms' or 'exit'", .{});
        if (w.timeout_ms) |t| d.timeout_ms = t;
        return d;
    }

    fn waitFor(self: *Dispatch, name: []const u8, w: WaitSpec) DispatchError!ToolResult {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(self.arena, &.{ "wait", "--client", self.client_id });
        if (w.text) |t| try args.appendSlice(self.arena, &.{ "--text", t });
        if (w.regex) |r| try args.appendSlice(self.arena, &.{ "--regex", r });
        if (w.gone) |t| try args.appendSlice(self.arena, &.{ "--text-gone", t });
        if (w.idle_ms) |ms| try args.appendSlice(self.arena, &.{ "--idle", try std.fmt.allocPrint(self.arena, "{d}", .{ms}) });
        if (w.settle_ms) |ms| try args.appendSlice(self.arena, &.{ "--settle", try std.fmt.allocPrint(self.arena, "{d}", .{ms}) });
        if (w.exit) try args.append(self.arena, "--exit");
        if (w.timeout_ms) |ms| try args.appendSlice(self.arena, &.{ "--timeout", try std.fmt.allocPrint(self.arena, "{d}", .{ms}) });
        try args.append(self.arena, "--trim");
        if (self.styles) try args.append(self.arena, "--styles");
        var r = try self.session(name, args.items);
        // An unmet default wait (e.g. a program that keeps printing) is not
        // a failure; the screen is still useful.
        if (!w.explicit and r.is_error and !r.request_failed) r.is_error = false;
        return r.result();
    }

    const SessionResult = struct {
        text: []const u8,
        is_error: bool,
        /// The request itself failed (no session, bad arguments), as
        /// opposed to a wait that ran out of time.
        request_failed: bool,

        fn result(r: SessionResult) ToolResult {
            return .{ .text = r.text, .is_error = r.is_error };
        }
    };

    fn session(self: *Dispatch, name: []const u8, args: []const []const u8) DispatchError!SessionResult {
        const resp = self.callSession(name, args) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            error.Unexpected, error.SystemResources, error.NetworkDown => |e| return e,
            else => |e| {
                var buf: [256]u8 = undefined;
                const hint = if (e == error.NoSuchSession or e == error.StaleSession) " (see headterm_list)" else "";
                const text = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ client.describeError(&buf, e, name), hint });
                return .{ .text = text, .is_error = true, .request_failed = true };
            },
        };
        const body = std.mem.trimEnd(u8, resp.body, "\n");
        return switch (resp.status) {
            .ok => .{ .text = body, .is_error = false, .request_failed = false },
            .timeout => .{ .text = body, .is_error = true, .request_failed = false },
            .@"error" => .{ .text = std.mem.trimEnd(u8, resp.body, "\n"), .is_error = true, .request_failed = true },
        };
    }

    fn callSession(self: *Dispatch, name: []const u8, args: []const []const u8) (client.CallError || error{Cancelled} || sys.PollError)!client.Response {
        const stdin = self.stdin orelse return client.call(self.arena, name, args);
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fd = try client.connect(try client.sessionSocket(&path_buf, name));
        // Closing the connection early cancels a wait on the session server.
        defer sys.close(fd);
        try client.sendRequest(self.arena, fd, args);
        if (!try stdin.waitReadable(fd, self.id_json)) return error.Cancelled;
        return client.readResponse(self.arena, fd);
    }

    fn runTool(self: *Dispatch, a: Args) DispatchError!ToolResult {
        const existing = try a.string("session");
        const command = (try a.stringArray("command")) orelse &.{};
        if (existing == null and command.len == 0) return self.fail(error.InvalidParams, "give 'command' to start a program, or 'session' to continue an existing one", .{});
        if (existing != null and command.len > 0) return self.fail(error.InvalidParams, "give either 'command' or 'session', not both", .{});
        const steps_value = a.get("steps") orelse return self.fail(error.InvalidParams, "missing required argument 'steps'", .{});
        var msg: []const u8 = "";
        const steps = run_mod.parseSteps(self.arena, steps_value, &msg) catch |err| switch (err) {
            error.InvalidSteps => return self.fail(error.InvalidParams, "{s}", .{msg}),
            else => |e| return e,
        };

        var opts: run_mod.Options = .{
            .name = existing orelse (try a.string("name")) orelse try std.fmt.allocPrint(self.arena, "run-{d}-{d}", .{ sys.getpid(), @mod(sys.milliTimestamp(), 1_000_000) }),
            .argv = command,
            .keep = try a.boolean("keep") orelse false,
            .styles = try a.boolean("styles") orelse false,
            .client_id = self.client_id,
        };
        if (try a.int("cols", 2, 1000)) |c| opts.start.cols = @intCast(c);
        if (try a.int("rows", 1, 1000)) |r| opts.start.rows = @intCast(r);
        opts.start.cwd = try a.string("cwd");
        opts.start.record_path = try a.string("record");
        const ttl = (try a.int("ttl_s", 0, max_ttl_s)) orelse @as(i64, if (opts.keep) run_mod.keep_ttl_s else run_mod.failure_ttl_s);
        opts.start.ttl_s = if (ttl == 0) null else @intCast(ttl);

        const caller: run_mod.Caller = .{ .ctx = self, .callFn = runCall };
        const result = run_mod.run(self.arena, self.gpa, opts, steps, caller) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return .{ .text = try std.fmt.allocPrint(self.arena, "run failed: {s}", .{@errorName(e)}), .is_error = true },
        };
        return .{ .text = result.text, .is_error = !result.ok };
    }

    fn runCall(ctx: *anyopaque, name: []const u8, args: []const []const u8) run_mod.Error!client.Response {
        const self: *Dispatch = @ptrCast(@alignCast(ctx));
        return self.callSession(name, args);
    }

    fn list(self: *Dispatch) DispatchError!ToolResult {
        const sessions = client.listSessions(self.io, self.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .text = try std.fmt.allocPrint(self.arena, "list failed: {s}", .{@errorName(err)}), .is_error = true },
        };
        if (sessions.infos.len == 0) return .{ .text = "no sessions" };
        var out: std.Io.Writer.Allocating = .init(self.arena);
        out.writer.writeAll("NAME             PID      SIZE      STATUS     COMMAND\n") catch return error.OutOfMemory;
        client.writeSessionTable(&out.writer, sessions.infos) catch return error.OutOfMemory;
        return .{ .text = std.mem.trimEnd(u8, out.written(), "\n") };
    }
};

/// Access to a tool's `arguments` object with type checking.
const Args = struct {
    d: *Dispatch,
    obj: ?json.ObjectMap,
    /// "then_wait." for the arguments inside `then_wait`.
    prefix: []const u8 = "",

    pub fn get(a: Args, key: []const u8) ?json.Value {
        if (a.d.asked) |list| a.note(list, key) catch {};
        const o = a.obj orelse return null;
        const v = o.get(key) orelse return null;
        return if (v == .null) null else v;
    }

    fn note(a: Args, list: *std.ArrayList([]const u8), key: []const u8) Allocator.Error!void {
        try list.append(a.d.arena, try std.mem.concat(a.d.arena, u8, &.{ a.prefix, key }));
    }

    fn string(a: Args, key: []const u8) DispatchError!?[]const u8 {
        const v = a.get(key) orelse return null;
        if (v != .string) return a.d.fail(error.InvalidParams, "'{s}' must be a string", .{key});
        return v.string;
    }

    fn requiredString(a: Args, key: []const u8) DispatchError![]const u8 {
        return (try a.string(key)) orelse a.d.fail(error.InvalidParams, "missing required argument '{s}'", .{key});
    }

    fn boolean(a: Args, key: []const u8) DispatchError!?bool {
        const v = a.get(key) orelse return null;
        if (v != .bool) return a.d.fail(error.InvalidParams, "'{s}' must be a boolean", .{key});
        return v.bool;
    }

    fn int(a: Args, key: []const u8, min: i64, max: i64) DispatchError!?i64 {
        const v = a.get(key) orelse return null;
        const n: i64 = switch (v) {
            .integer => |i| i,
            .float => |f| if (@floor(f) == f and @abs(f) < 1e15) @trunc(f) else return a.d.fail(error.InvalidParams, "'{s}' must be an integer", .{key}),
            else => return a.d.fail(error.InvalidParams, "'{s}' must be an integer", .{key}),
        };
        if (n < min or n > max) return a.d.fail(error.InvalidParams, "'{s}' must be between {d} and {d}", .{ key, min, max });
        return n;
    }

    fn stringArray(a: Args, key: []const u8) DispatchError!?[]const []const u8 {
        const v = a.get(key) orelse return null;
        if (v != .array) return a.d.fail(error.InvalidParams, "'{s}' must be an array of strings", .{key});
        const out = try a.d.arena.alloc([]const u8, v.array.items.len);
        for (v.array.items, out) |item, *o| {
            if (item != .string) return a.d.fail(error.InvalidParams, "'{s}' must be an array of strings", .{key});
            o.* = item.string;
        }
        return out;
    }

    fn object(a: Args, key: []const u8) DispatchError!?Args {
        const v = a.get(key) orelse return null;
        if (v != .object) return a.d.fail(error.InvalidParams, "'{s}' must be an object", .{key});
        const prefix = if (a.d.asked != null) try std.mem.concat(a.d.arena, u8, &.{ key, "." }) else "";
        return .{ .d = a.d, .obj = v.object, .prefix = prefix };
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// Tool definitions. Models read these (through ToolSearch) to decide
// whether and how to call a tool, and every byte costs context: keep them
// short. Key syntax lives only in headterm_send; when-to-use only in
// headterm_run.

const wait_props =
    \\"text":{"type":"string","description":"On screen"},
    \\"regex":{"type":"string","description":"A line matches: . [] \\d \\w \\s \\b ^ $ | () * + ? {n,m}, (?i)"},
    \\"gone":{"type":"string","description":"No longer on screen"},
    \\"idle_ms":{"type":"integer","description":"No output for this long"},
    \\"settle_ms":{"type":"integer","description":"Output (since the last send), then none for this long"},
    \\"exit":{"type":"boolean"},
    \\"timeout_ms":{"type":"integer","description":"Default 10000, max 60000"}
;

const name_prop =
    \\"name":{"type":"string"}
;

const styles_prop =
    \\"styles":{"type":"boolean","description":"Add styled runs per row (bold, colors); highlighted rows are listed anyway"}
;

const then_wait_prop =
    \\"then_wait":{"type":"object","description":"Wait, then return the screen; {} = idle 300 ms","properties":{
++ wait_props ++
    \\}}
;

// Written over several lines for readability; the line breaks fall between
// JSON tokens and are removed so the reply stays on one line.
const tools_json = oneLine(tools_json_src);

fn oneLine(comptime src: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var out: [src.len]u8 = undefined;
    comptime var n: usize = 0;
    inline for (src) |c| {
        if (c != '\n') {
            out[n] = c;
            n += 1;
        }
    }
    const final = out[0..n].*;
    return &final;
}

const tools_json_src =
    \\{"tools":[
++
    \\{"name":"headterm_run","description":"Use only when a program needs a real terminal: TUI menus, passphrase prompts on the TTY, editors, interactive REPLs or debuggers. For anything that takes stdin or flags, use the shell. Starts command, plays steps in order, returns each step's result and the final screen, then ends the session. A failed step stops the run and keeps the session: continue with session=name.","inputSchema":{"type":"object","properties":{
    \\"command":{"type":"array","items":{"type":"string"},"description":"e.g. [\"python3\",\"setup.py\"]"},
    \\"steps":{"type":"array","items":{"type":"object"},"description":"[{\"send\":[\"<Down>\",\"<Enter>\"]},{\"wait\":{\"text\":\"Saved\"}},{\"screen\":true}]. send: keys as in headterm_send, add \"literal\":true for plain text. wait: text, regex, gone, idle_ms, settle_ms or exit, with timeout_ms."},
    \\"session":{"type":"string","description":"Continue this session instead of starting command; it stays until its program exits"},
    \\"keep":{"type":"boolean","description":"Keep the session afterwards"},
    \\"cwd":{"type":"string"},"cols":{"type":"integer"},"rows":{"type":"integer"},"ttl_s":{"type":"integer"},
    \\"record":{"type":"string","description":"asciicast file"},
++ name_prop ++ "," ++ styles_prop ++
    \\},"required":["steps"]}},
++
    \\{"name":"headterm_start","description":"Start a program in a terminal session for step-by-step use (headterm_run does start, keys and waits in one call). Returns the first screen; the session ends after ttl_s idle (default 3600).","inputSchema":{"type":"object","properties":{
++ name_prop ++
    \\,"command":{"type":"array","items":{"type":"string"}},
    \\"cwd":{"type":"string"},"cols":{"type":"integer"},"rows":{"type":"integer"},"ttl_s":{"type":"integer"},
    \\"record":{"type":"string","description":"asciicast file"}
    \\},"required":["name","command"]}},
++
    \\{"name":"headterm_send","description":"Send keys; with then_wait, return the screen. Keys: text, or <Enter> <Tab> <Esc> <Backspace> <Space> <Up> <Down> <Left> <Right> <Home> <End> <PageUp> <PageDown> <Delete> <F1>..<F12> <lt>, modifiers <C-c> <M-x> <S-Tab>; brackets optional for a whole key (\"Enter\"). Mouse, if the program enabled it (0-based): <Click r,c> <RightClick r,c> <Drag r1,c1 r2,c2> <ScrollUp r,c> <ScrollDown r,c>, <S-Click r,c>.","inputSchema":{"type":"object","properties":{
++ name_prop ++
    \\,"keys":{"type":"array","items":{"type":"string"}},
    \\"literal":{"type":"boolean","description":"Keys are plain text"},
    \\"paste":{"type":"boolean","description":"Send as one bracketed paste"},
    \\"esc_delay_ms":{"type":"integer","description":"Pause after a lone <Esc>, default 100"},
++ styles_prop ++ "," ++ then_wait_prop ++
    \\},"required":["name","keys"]}},
++
    \\{"name":"headterm_screen","description":"Return the screen and a status line (size, cursor row,col, exit status).","inputSchema":{"type":"object","properties":{
++ name_prop ++
    \\,"diff":{"type":"boolean","description":"Only rows changed since your last screen"},
    \\"scrollback":{"type":"integer"},
++ styles_prop ++
    \\},"required":["name"]}},
++
    \\{"name":"headterm_wait","description":"Wait for the first condition met, then return the screen; error result on timeout.","inputSchema":{"type":"object","properties":{
++ name_prop ++ "," ++ wait_props ++ "," ++ styles_prop ++
    \\},"required":["name"]}},
++
    \\{"name":"headterm_resize","inputSchema":{"type":"object","properties":{
++ name_prop ++
    \\,"cols":{"type":"integer"},"rows":{"type":"integer"}},"required":["name","cols","rows"]}},
++
    \\{"name":"headterm_kill","description":"End a session.","inputSchema":{"type":"object","properties":{
++ name_prop ++
    \\},"required":["name"]}},
++
    \\{"name":"headterm_list","description":"List sessions.","inputSchema":{"type":"object","properties":{}}}
    \\]}
;

// ======================================================================
// Tests

const testing = std.testing;

fn roundTrip(line: []const u8) !?json.Parsed(json.Value) {
    const reply = try handleLine(testing.io, testing.allocator, line) orelse return null;
    defer testing.allocator.free(reply);
    try testing.expect(std.mem.findScalar(u8, reply, '\n') == null);
    return try json.parseFromSlice(json.Value, testing.allocator, reply, .{});
}

fn expectErrorCode(line: []const u8, code: i64) !void {
    const p = (try roundTrip(line)).?;
    defer p.deinit();
    try testing.expectEqual(code, p.value.object.get("error").?.object.get("code").?.integer);
}

fn toolCall(args_json: []const u8) !json.Parsed(json.Value) {
    var buf: [1024]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{s}}}", .{args_json});
    return (try roundTrip(line)).?;
}

test "tools/list is valid JSON with all tools and schemas" {
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, tools_json, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    const names = [_][]const u8{ "headterm_run", "headterm_start", "headterm_send", "headterm_screen", "headterm_wait", "headterm_resize", "headterm_kill", "headterm_list" };
    try testing.expectEqual(names.len, tools.len);
    for (tools, names) |t, n| {
        try testing.expectEqualStrings(n, t.object.get("name").?.string);
        const schema = t.object.get("inputSchema").?.object;
        try testing.expectEqualStrings("object", schema.get("type").?.string);
        try testing.expect(schema.get("properties").? == .object);
    }

    const p = (try roundTrip("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer p.deinit();
    try testing.expectEqual(@as(i64, 2), p.value.object.get("id").?.integer);
    try testing.expectEqual(names.len, p.value.object.get("result").?.object.get("tools").?.array.items.len);
}

/// The names under "properties" of `schema`, those of a nested object
/// as "then_wait.text".
fn schemaNames(arena: Allocator, out: *std.ArrayList([]const u8), schema: json.ObjectMap, prefix: []const u8) !void {
    const props = (schema.get("properties") orelse return).object;
    var it = props.iterator();
    while (it.next()) |e| {
        const full = try std.mem.concat(arena, u8, &.{ prefix, e.key_ptr.* });
        try out.append(arena, full);
        if (e.value_ptr.* == .object) try schemaNames(arena, out, e.value_ptr.object, try std.mem.concat(arena, u8, &.{ full, "." }));
    }
}

fn hasName(list: []const []const u8, name: []const u8) bool {
    for (list) |n| {
        if (eql(n, name)) return true;
    }
    return false;
}

test "every argument a tool reads is in its schema, and every one in the schema is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = (try json.parseFromSliceLeaky(json.Value, arena, tools_json, .{})).object.get("tools").?.array.items;

    // A call of each tool that reaches all its arguments. The session name
    // is not a valid one, so nothing is started or reached.
    const calls = [_]struct { tool: []const u8, arguments: []const u8 }{
        .{ .tool = "headterm_run", .arguments = "{\"name\":\"no/such\",\"command\":[\"true\"],\"steps\":[{\"screen\":true}]}" },
        .{ .tool = "headterm_start", .arguments = "{\"name\":\"no/such\",\"command\":[\"true\"],\"then_wait\":{}}" },
        .{ .tool = "headterm_send", .arguments = "{\"name\":\"no/such\",\"keys\":[\"x\"],\"then_wait\":{}}" },
        .{ .tool = "headterm_screen", .arguments = "{\"name\":\"no/such\"}" },
        .{ .tool = "headterm_wait", .arguments = "{\"name\":\"no/such\",\"idle_ms\":1}" },
        .{ .tool = "headterm_resize", .arguments = "{\"name\":\"no/such\",\"cols\":80,\"rows\":24}" },
        .{ .tool = "headterm_kill", .arguments = "{\"name\":\"no/such\"}" },
    };
    // Accepted without being listed: headterm_start's first screen can
    // take styles and another wait, which the README mentions.
    const unlisted = [_][]const u8{ "headterm_start styles", "headterm_start then_wait" };

    var ok = true;
    for (tools) |t| {
        const tool = t.object.get("name").?.string;
        var listed: std.ArrayList([]const u8) = .empty;
        try schemaNames(arena, &listed, t.object.get("inputSchema").?.object, "");
        if (eql(tool, "headterm_list")) {
            // Called with the real session directory, so not called here;
            // it takes no arguments.
            try testing.expectEqual(@as(usize, 0), listed.items.len);
            continue;
        }
        const call = for (calls) |c| {
            if (eql(c.tool, tool)) break c;
        } else return error.TestNoCallForTool;
        var asked: std.ArrayList([]const u8) = .empty;
        var d: Dispatch = .{ .io = testing.io, .gpa = testing.allocator, .arena = arena, .asked = &asked };
        const arguments = try json.parseFromSliceLeaky(json.Value, arena, call.arguments, .{});
        const result = try d.callTool(tool, .{ .d = &d, .obj = arguments.object });
        try testing.expect(result.is_error);

        for (asked.items) |name| {
            if (hasName(listed.items, name)) continue;
            const top = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
            if (hasName(&unlisted, try std.fmt.allocPrint(arena, "{s} {s}", .{ tool, top }))) continue;
            std.debug.print("{s} reads '{s}', which its schema does not list\n", .{ tool, name });
            ok = false;
        }
        for (listed.items) |name| {
            if (hasName(asked.items, name)) continue;
            std.debug.print("the schema of {s} lists '{s}', which the tool never reads\n", .{ tool, name });
            ok = false;
        }
    }
    try testing.expect(ok);
}

test "settle_ms is a wait condition" {
    // Accepted as the only condition: the call gets as far as the session.
    const p = try toolCall("{\"name\":\"headterm_wait\",\"arguments\":{\"name\":\"headterm-unit-test-no-such-session\",\"settle_ms\":200}}");
    defer p.deinit();
    const r = (p.value.object.get("result") orelse return error.TestUnexpectedResult).object;
    try testing.expect(r.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, r.get("content").?.array.items[0].object.get("text").?.string, "no session named") != null);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_wait\",\"arguments\":{\"name\":\"x\",\"settle_ms\":600000}}}", -32602);
}

test "tools/list stays the size the README states" {
    // The README says 5.1 KB (of 1024 bytes); all of it is loaded into an
    // agent's context. When this fails, change the README with it.
    const tenths_of_kb = (tools_json.len * 10 + 512) / 1024;
    try testing.expectEqual(@as(usize, 51), tenths_of_kb);
}

test "initialize negotiates the protocol version" {
    {
        const p = (try roundTrip("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}")).?;
        defer p.deinit();
        const r = p.value.object.get("result").?.object;
        try testing.expectEqualStrings("2025-03-26", r.get("protocolVersion").?.string);
        try testing.expect(r.get("capabilities").?.object.get("tools").? == .object);
        try testing.expectEqualStrings("headterm", r.get("serverInfo").?.object.get("name").?.string);
        try testing.expectEqualStrings(server.version, r.get("serverInfo").?.object.get("version").?.string);
    }
    {
        const p = (try roundTrip("{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"1999-01-01\"}}")).?;
        defer p.deinit();
        try testing.expectEqualStrings("abc", p.value.object.get("id").?.string);
        try testing.expectEqualStrings(default_version, p.value.object.get("result").?.object.get("protocolVersion").?.string);
    }
}

test "notifications get no reply" {
    try testing.expect((try roundTrip("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    try testing.expect((try roundTrip("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}")) == null);
    try testing.expect((try roundTrip("{\"jsonrpc\":\"2.0\",\"method\":\"no/such/thing\"}")) == null);
    try testing.expect((try roundTrip("   ")) == null);
}

test "ping" {
    const p = (try roundTrip("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\"}")).?;
    defer p.deinit();
    try testing.expect(p.value.object.get("result").? == .object);
    try testing.expectEqual(@as(usize, 0), p.value.object.get("result").?.object.count());
}

test "protocol errors" {
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/list\"}", -32601);
    try expectErrorCode("{not json", -32700);
    try expectErrorCode("[1,2]", -32600);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1}", -32600);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_screen\",\"arguments\":{}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_wait\",\"arguments\":{\"name\":\"x\"}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_wait\",\"arguments\":{\"name\":\"x\",\"idle_ms\":100,\"timeout_ms\":600000}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_send\",\"arguments\":{\"name\":\"x\",\"keys\":\"abc\"}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_start\",\"arguments\":{\"name\":\"x\",\"command\":[]}}}", -32602);

    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_wait\",\"arguments\":{\"name\":\"x\",\"regex\":\"a{9,1}\"}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_send\",\"arguments\":{\"name\":\"x\",\"keys\":[],\"then_wait\":{\"regex\":\"(\"}}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_start\",\"arguments\":{\"name\":\"x\",\"command\":[\"sh\"],\"ttl_s\":-1}}}", -32602);

    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_run\",\"arguments\":{\"steps\":[{\"screen\":true}]}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_run\",\"arguments\":{\"command\":[\"sh\"],\"session\":\"x\",\"steps\":[{\"screen\":true}]}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_run\",\"arguments\":{\"command\":[\"sh\"],\"steps\":[{\"wait\":{\"regex\":\"(\"}}]}}}", -32602);
    try expectErrorCode("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"headterm_run\",\"arguments\":{\"command\":[\"sh\"]}}}", -32602);

    // A parse error carries a null id.
    const p = (try roundTrip("{\"id\":")).?;
    defer p.deinit();
    try testing.expect(p.value.object.get("id").? == .null);
}

test "tool failures are results with isError" {
    {
        const p = try toolCall("{\"name\":\"headterm_screen\",\"arguments\":{\"name\":\"bad/name\"}}");
        defer p.deinit();
        const r = p.value.object.get("result").?.object;
        try testing.expect(r.get("isError").?.bool);
        const content = r.get("content").?.array.items[0].object;
        try testing.expectEqualStrings("text", content.get("type").?.string);
        try testing.expect(std.mem.find(u8, content.get("text").?.string, "invalid session name") != null);
    }
    {
        const p = try toolCall("{\"name\":\"headterm_kill\",\"arguments\":{\"name\":\"headterm-unit-test-no-such-session\"}}");
        defer p.deinit();
        const r = p.value.object.get("result").?.object;
        try testing.expect(r.get("isError").?.bool);
        try testing.expect(std.mem.find(u8, r.get("content").?.array.items[0].object.get("text").?.string, "no session named") != null);
    }
}
