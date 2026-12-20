//! Tool servers: what a task reads and acts through. `Server` is the small
//! interface the runner uses; `Mcp` is a client of an MCP server started as a
//! child process (JSON-RPC lines on its stdin and stdout), and `Scripted`
//! answers from a list, for the tests of the code that uses a `Server`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const jv = @import("jv.zig");

pub const protocol_version = "2025-06-18";

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// The tool's `inputSchema`, as JSON.
    schema_json: []const u8,
    /// `readOnlyHint` is true and `destructiveHint` is not.
    read: bool,
};

pub const Image = struct { png: []const u8 };

pub const CallResult = struct {
    text: []const u8,
    images: []const Image,
    is_error: bool,
};

/// NotSent: writing the request failed, nothing reached the server (also the
/// answer for a server already found unusable). Transport: the request was
/// written but no readable reply came (the pipe closed, or garbage). Timeout:
/// no reply in time; the server is unusable afterwards.
pub const CallError = error{ Transport, NotSent, Timeout, OutOfMemory };

pub const Server = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        list: *const fn (ctx: *anyopaque, arena: Allocator, timeout_ms: u32) CallError![]const Tool,
        call: *const fn (ctx: *anyopaque, arena: Allocator, name: []const u8, args_json: []const u8, timeout_ms: u32) CallError!CallResult,
        close: *const fn (ctx: *anyopaque) void,
    };

    /// The tools, in `arena`.
    pub fn list(s: Server, arena: Allocator, timeout_ms: u32) CallError![]const Tool {
        return s.vt.list(s.ctx, arena, timeout_ms);
    }

    /// `args_json` is a JSON object. The result lives in `arena`.
    pub fn call(s: Server, arena: Allocator, name: []const u8, args_json: []const u8, timeout_ms: u32) CallError!CallResult {
        return s.vt.call(s.ctx, arena, name, args_json, timeout_ms);
    }

    /// Ends the server (a child process is killed); the server is gone after.
    pub fn close(s: Server) void {
        s.vt.close(s.ctx);
    }
};

// ---- MCP over a child process ----

const max_line = 64 * 1024 * 1024;
const start_timeout_ms = 20_000;
const max_pages = 100;

pub const Mcp = struct {
    io: Io,
    gpa: Allocator,
    child: std.process.Child,
    stdin: ?Io.File,
    stdout: Io.File,
    /// A thread reads the server's output into `buf`, so that waiting for a
    /// reply can end at a deadline on every OS. `buf` is guarded by `mu`.
    reader: ?std.Thread = null,
    mu: Io.Mutex = .init,
    /// Bytes read from the server and not yet taken as lines.
    buf: std.ArrayList(u8) = .empty,
    /// The output ended (or overflowed): no more bytes come.
    eof: std.atomic.Value(bool) = .init(false),
    next_id: u64 = 1,
    /// A timeout or a broken pipe was seen: nothing more is sent.
    dead: bool = false,

    const Reply = union(enum) { result: jv.Value, rpc_error: []const u8 };

    pub fn server(m: *Mcp) Server {
        return .{ .ctx = m, .vt = &vtable };
    }

    const vtable: Server.VTable = .{ .list = listImpl, .call = callImpl, .close = closeImpl };

    fn now(m: *Mcp) i128 {
        return Io.Clock.awake.now(m.io).nanoseconds;
    }

    fn send(m: *Mcp, scratch: Allocator, line: []const u8) CallError!void {
        if (m.dead) return error.NotSent;
        const out = try std.mem.concat(scratch, u8, &.{ line, "\n" });
        const f = m.stdin orelse {
            m.dead = true;
            return error.NotSent;
        };
        f.writeStreamingAll(m.io, out) catch {
            m.dead = true;
            return error.NotSent;
        };
    }

    fn readerMain(m: *Mcp) void {
        defer m.eof.store(true, .release);
        var chunk: [65536]u8 = undefined;
        while (true) {
            const got = m.stdout.readStreaming(m.io, &.{&chunk}) catch return;
            if (got == 0) return;
            m.mu.lockUncancelable(m.io);
            defer m.mu.unlock(m.io);
            if (m.buf.items.len + got > max_line) return;
            m.buf.appendSlice(m.gpa, chunk[0..got]) catch return;
        }
    }

    /// One line from the server (without its newline), in `scratch`.
    fn readLine(m: *Mcp, scratch: Allocator, deadline: i128) CallError![]const u8 {
        while (true) {
            // read `eof` before the buffer: what came before it is then in the buffer
            const ended = m.eof.load(.acquire);
            {
                m.mu.lockUncancelable(m.io);
                defer m.mu.unlock(m.io);
                if (std.mem.indexOfScalar(u8, m.buf.items, '\n')) |nl| {
                    const line = try scratch.dupe(u8, m.buf.items[0..nl]);
                    m.buf.replaceRange(m.gpa, 0, nl + 1, &.{}) catch unreachable;
                    return line;
                }
            }
            if (ended) return error.Transport;
            if (m.now() >= deadline) return error.Timeout;
            m.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }

    /// Sends a request and waits for the reply with its id.
    fn request(m: *Mcp, scratch: Allocator, method: []const u8, params_json: []const u8, timeout_ms: u32) CallError!Reply {
        const id = m.next_id;
        m.next_id += 1;
        const line = try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params_json });
        const deadline = m.now() + @as(i128, timeout_ms) * std.time.ns_per_ms;
        try m.send(scratch, line);
        errdefer m.dead = true;
        while (true) {
            const got = try m.readLine(scratch, deadline);
            if (std.mem.trim(u8, got, " \t\r").len == 0) continue;
            const v = jv.parse(scratch, got) orelse return error.Transport;
            if (v != .object) return error.Transport;
            // notifications, and requests from the server, are not ours to answer
            if (jv.get(v, "method") != null) continue;
            const rid = jv.int(jv.get(v, "id")) orelse continue;
            if (rid != id) continue;
            if (jv.get(v, "error")) |e| return .{ .rpc_error = jv.str(jv.get(e, "message")) orelse "error" };
            return .{ .result = jv.get(v, "result") orelse return error.Transport };
        }
    }

    fn listImpl(ctx: *anyopaque, arena: Allocator, timeout_ms: u32) CallError![]const Tool {
        const m: *Mcp = @ptrCast(@alignCast(ctx));
        var scratch_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        var tools: std.ArrayList(Tool) = .empty;
        var cursor: ?[]const u8 = null;
        var pages: usize = 0;
        while (pages < max_pages) : (pages += 1) {
            const params = if (cursor) |c| try std.fmt.allocPrint(scratch, "{{\"cursor\":{f}}}", .{std.json.fmt(c, .{})}) else "{}";
            const reply = try m.request(scratch, "tools/list", params, timeout_ms);
            const res = switch (reply) {
                .result => |r| r,
                .rpc_error => return error.Transport,
            };
            for (jv.arr(jv.get(res, "tools")) orelse &.{}) |tv| {
                const name = jv.str(jv.get(tv, "name")) orelse continue;
                const read = jv.boolean(jv.at(tv, &.{ "annotations", "readOnlyHint" })) == true and
                    jv.boolean(jv.at(tv, &.{ "annotations", "destructiveHint" })) != true;
                const schema = if (jv.get(tv, "inputSchema")) |sv| try std.json.Stringify.valueAlloc(arena, sv, .{}) else try arena.dupe(u8, "{}");
                try tools.append(arena, .{
                    .name = try arena.dupe(u8, name),
                    .description = try arena.dupe(u8, jv.str(jv.get(tv, "description")) orelse ""),
                    .schema_json = schema,
                    .read = read,
                });
            }
            const next = jv.str(jv.get(res, "nextCursor")) orelse break;
            if (next.len == 0) break;
            cursor = next;
        }
        return tools.toOwnedSlice(arena);
    }

    fn callImpl(ctx: *anyopaque, arena: Allocator, name: []const u8, args_json: []const u8, timeout_ms: u32) CallError!CallResult {
        const m: *Mcp = @ptrCast(@alignCast(ctx));
        var scratch_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        // compact, on one line: the framing is the line
        const args = blk: {
            if (std.mem.trim(u8, args_json, " \t\r\n").len == 0) break :blk "{}";
            const v = jv.parse(scratch, args_json) orelse return error.NotSent;
            if (v != .object) return error.NotSent;
            break :blk try std.json.Stringify.valueAlloc(scratch, v, .{});
        };
        const params = try std.fmt.allocPrint(scratch, "{{\"name\":{f},\"arguments\":{s}}}", .{ std.json.fmt(name, .{}), args });
        const reply = try m.request(scratch, "tools/call", params, timeout_ms);
        const res = switch (reply) {
            .result => |r| r,
            .rpc_error => |msg| return .{ .text = try arena.dupe(u8, msg), .images = &.{}, .is_error = true },
        };
        var text: std.ArrayList(u8) = .empty;
        var images: std.ArrayList(Image) = .empty;
        for (jv.arr(jv.get(res, "content")) orelse &.{}) |block| {
            const kind = jv.str(jv.get(block, "type")) orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                if (text.items.len > 0) try text.append(arena, '\n');
                try text.appendSlice(arena, jv.str(jv.get(block, "text")) orelse "");
            } else if (std.mem.eql(u8, kind, "image")) {
                const b64 = jv.str(jv.get(block, "data")) orelse continue;
                const dec = std.base64.standard.Decoder;
                const size = dec.calcSizeForSlice(b64) catch continue;
                const png = try arena.alloc(u8, size);
                dec.decode(png, b64) catch {
                    arena.free(png);
                    continue;
                };
                try images.append(arena, .{ .png = png });
            }
        }
        return .{
            .text = try text.toOwnedSlice(arena),
            .images = try images.toOwnedSlice(arena),
            .is_error = jv.boolean(jv.get(res, "isError")) orelse false,
        };
    }

    fn closeImpl(ctx: *anyopaque) void {
        const m: *Mcp = @ptrCast(@alignCast(ctx));
        // the files are ours: `kill` must not close them under the reader
        m.child.stdin = null;
        m.child.stdout = null;
        m.child.kill(m.io);
        if (m.stdin) |f| f.close(m.io);
        m.stdin = null;
        if (m.reader) |th| th.join();
        m.stdout.close(m.io);
        m.buf.deinit(m.gpa);
        m.gpa.destroy(m);
    }

    fn fail(m: *Mcp) void {
        closeImpl(m);
    }
};

/// Starts the server `argv_line` names (split on spaces; `"` quotes a part
/// that holds spaces) and does the MCP handshake. Error when it does not
/// start or does not answer `initialize`. `env`: its environment (null: ours).
pub fn startMcp(io: Io, gpa: Allocator, argv_line: []const u8, env: ?*const std.process.Environ.Map) !*Mcp {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const argv = try splitCommand(arena_state.allocator(), argv_line);
    if (argv.len == 0) return error.EmptyCommand;
    const child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = env,
    });
    const m = try gpa.create(Mcp);
    m.* = .{ .io = io, .gpa = gpa, .child = child, .stdin = child.stdin, .stdout = child.stdout.? };
    errdefer m.fail();
    m.reader = try std.Thread.spawn(.{}, Mcp.readerMain, .{m});
    const init_params = "{\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"headrun\",\"version\":\"0\"}}";
    switch (try m.request(arena_state.allocator(), "initialize", init_params, start_timeout_ms)) {
        .result => {},
        .rpc_error => return error.Transport,
    }
    try m.send(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    return m;
}

/// Splits on blanks; a double-quoted stretch keeps its blanks.
pub fn splitCommand(a: Allocator, line: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quoted = false;
    var have = false;
    for (line) |c| {
        if (c == '"') {
            quoted = !quoted;
            have = true;
        } else if ((c == ' ' or c == '\t') and !quoted) {
            if (have) try parts.append(a, try cur.toOwnedSlice(a));
            cur = .empty;
            have = false;
        } else {
            try cur.append(a, c);
            have = true;
        }
    }
    if (have) try parts.append(a, try cur.toOwnedSlice(a));
    return parts.toOwnedSlice(a);
}

// ---- a server that answers from a list ----

pub const ScriptedReply = union(enum) {
    ok: CallResult,
    /// The pipe closed after the request was written.
    transport,
    /// The request could not be written.
    not_sent,
};

pub const ScriptedCall = struct { name: []const u8, args_json: []const u8 };

/// Answers `call`s from `replies`, in order (one more call than replies is a
/// transport error), and records them in `calls`.
pub const Scripted = struct {
    gpa: Allocator,
    tools: []const Tool,
    replies: []const ScriptedReply,
    next: usize = 0,
    calls: std.ArrayList(ScriptedCall) = .empty,

    pub fn init(gpa: Allocator, tools: []const Tool, replies: []const ScriptedReply) Scripted {
        return .{ .gpa = gpa, .tools = tools, .replies = replies };
    }

    pub fn deinit(s: *Scripted) void {
        for (s.calls.items) |c| {
            s.gpa.free(c.name);
            s.gpa.free(c.args_json);
        }
        s.calls.deinit(s.gpa);
    }

    pub fn server(s: *Scripted) Server {
        return .{ .ctx = s, .vt = &vtable };
    }

    const vtable: Server.VTable = .{ .list = listImpl, .call = callImpl, .close = closeImpl };

    fn listImpl(ctx: *anyopaque, arena: Allocator, timeout_ms: u32) CallError![]const Tool {
        _ = timeout_ms;
        const s: *Scripted = @ptrCast(@alignCast(ctx));
        return arena.dupe(Tool, s.tools);
    }

    fn record(s: *Scripted, name: []const u8, args_json: []const u8) !void {
        const n = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(n);
        const a = try s.gpa.dupe(u8, args_json);
        errdefer s.gpa.free(a);
        try s.calls.append(s.gpa, .{ .name = n, .args_json = a });
    }

    fn callImpl(ctx: *anyopaque, arena: Allocator, name: []const u8, args_json: []const u8, timeout_ms: u32) CallError!CallResult {
        _ = arena;
        _ = timeout_ms;
        const s: *Scripted = @ptrCast(@alignCast(ctx));
        try s.record(name, args_json);
        if (s.next >= s.replies.len) return error.Transport;
        const r = s.replies[s.next];
        s.next += 1;
        return switch (r) {
            .ok => |res| res,
            .transport => error.Transport,
            .not_sent => error.NotSent,
        };
    }

    fn closeImpl(ctx: *anyopaque) void {
        _ = ctx;
    }
};

// ---- tests ----

const t = std.testing;

/// The first of python3 and python that runs (Windows has the second).
pub fn pythonName() ![]const u8 {
    for ([_][]const u8{ "python3", "python" }) |name| {
        var child = std.process.spawn(t.io, .{ .argv = &.{ name, "-I", "-c", "pass" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch continue;
        _ = child.wait(t.io) catch continue;
        return name;
    }
    return error.SkipZigTest;
}

fn standin(a: std.mem.Allocator, env: ?*const std.process.Environ.Map) !*Mcp {
    const path = @import("test_options").standin_desk;
    const line = try std.fmt.allocPrint(a, "{s} -I \"{s}\"", .{ try pythonName(), path });
    return startMcp(t.io, t.allocator, line, env);
}

/// Our environment with `key` set.
fn envWith(a: std.mem.Allocator, key: []const u8, value: []const u8) !std.process.Environ.Map {
    var map = try std.testing.environ.createMap(a);
    try map.put(key, value);
    return map;
}

test "tools_are_listed_with_reads_marked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try standin(arena.allocator(), null);
    var s = m.server();
    defer s.close();
    const tools = try s.list(arena.allocator(), 5000);
    try t.expectEqual(@as(usize, 6), tools.len);
    var look = false;
    var click = false;
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, "desk_look")) look = tool.read;
        if (std.mem.eql(u8, tool.name, "desk_click")) click = !tool.read;
        try t.expect(std.mem.startsWith(u8, tool.schema_json, "{"));
    }
    try t.expect(look);
    try t.expect(click);
}

test "a_call_returns_text_and_a_picture" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try standin(arena.allocator(), null);
    var s = m.server();
    defer s.close();
    const r = try s.call(arena.allocator(), "desk_look", "{\"desk\":\"d\"}", 5000);
    try t.expect(!r.is_error);
    try t.expectEqualStrings("frame: F1", r.text);
    try t.expectEqual(@as(usize, 1), r.images.len);
    try t.expect(std.mem.startsWith(u8, r.images[0].png, "\x89PNG"));
}

test "a_stale_frame_comes_back_as_an_error_not_a_crash" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try standin(arena.allocator(), null);
    var s = m.server();
    defer s.close();
    const a = arena.allocator();
    const bad = try s.call(a, "desk_click", "{\"desk\":\"d\",\"frame\":\"F9\",\"intent\":\"x\"}", 5000);
    try t.expect(bad.is_error);
    try t.expect(std.mem.startsWith(u8, bad.text, "stale look"));
    const good = try s.call(a, "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"x\"}", 5000);
    try t.expect(!good.is_error);
    try t.expect(std.mem.indexOf(u8, good.text, "before F1") != null);
    try t.expect(std.mem.indexOf(u8, good.text, "after F2") != null);
}

test "a_server_that_dies_after_the_request_is_a_transport_error" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var env = try envWith(arena.allocator(), "STANDIN_DESK_DIE_ON", "desk_click");
    const m = try standin(arena.allocator(), &env);
    var s = m.server();
    defer s.close();
    const a = arena.allocator();
    try t.expectError(error.Transport, s.call(a, "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"x\"}", 5000));
    // nothing more is sent to a server that is gone
    try t.expectError(error.NotSent, s.call(a, "desk_look", "{\"desk\":\"d\"}", 5000));
}

test "a_reply_that_does_not_come_is_a_timeout" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var env = try envWith(arena.allocator(), "STANDIN_DESK_SLOW_WAIT_S", "5");
    const m = try standin(arena.allocator(), &env);
    var s = m.server();
    defer s.close();
    try t.expectError(error.Timeout, s.call(arena.allocator(), "desk_wait", "{\"desk\":\"d\",\"text\":\"x\"}", 300));
}

test "pretty_printed_arguments_still_go_out_on_one_line" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try standin(arena.allocator(), null);
    var s = m.server();
    defer s.close();
    const r = try s.call(arena.allocator(), "desk_find", "{\n  \"desk\": \"d\",\n  \"text\": \"a\\nb\"\n}", 5000);
    try t.expect(!r.is_error);
    try t.expect(std.mem.startsWith(u8, r.text, "1 match"));
}

test "arguments_that_are_not_an_object_are_not_sent" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try standin(arena.allocator(), null);
    var s = m.server();
    defer s.close();
    const a = arena.allocator();
    try t.expectError(error.NotSent, s.call(a, "desk_look", "[1]", 5000));
    try t.expectError(error.NotSent, s.call(a, "desk_look", "{\"a\":", 5000));
    // the server was not touched: it still answers
    try t.expectEqualStrings("frame: F1", (try s.call(a, "desk_look", "{}", 5000)).text);
}

test "a_command_line_that_does_not_start_is_refused" {
    try t.expectError(error.FileNotFound, startMcp(t.io, t.allocator, "/nonexistent/headrun-no-such-server --x", null));
    // starts, but is not an MCP server: it ends at once
    const line = try std.fmt.allocPrint(t.allocator, "{s} -I -c pass", .{try pythonName()});
    defer t.allocator.free(line);
    try t.expect(if (startMcp(t.io, t.allocator, line, null)) |_| false else |_| true);
}

test "a_scripted_server_answers_in_order_and_records_calls" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sc: Scripted = .init(t.allocator, &.{.{ .name = "desk_look", .description = "", .schema_json = "{}", .read = true }}, &.{
        .{ .ok = .{ .text = "frame: F1", .images = &.{}, .is_error = false } },
        .not_sent,
        .transport,
    });
    defer sc.deinit();
    var s = sc.server();
    try t.expectEqual(@as(usize, 1), (try s.list(a, 1000)).len);
    try t.expectEqualStrings("frame: F1", (try s.call(a, "desk_look", "{}", 1000)).text);
    try t.expectError(error.NotSent, s.call(a, "desk_click", "{\"a\":1}", 1000));
    try t.expectError(error.Transport, s.call(a, "desk_key", "{}", 1000));
    try t.expectError(error.Transport, s.call(a, "desk_key", "{}", 1000));
    try t.expectEqual(@as(usize, 5 - 1), sc.calls.items.len);
    try t.expectEqualStrings("desk_click", sc.calls.items[1].name);
    try t.expectEqualStrings("{\"a\":1}", sc.calls.items[1].args_json);
    s.close();
}
