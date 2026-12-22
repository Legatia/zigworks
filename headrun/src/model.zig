//! Model clients: what a task asks the planner and the executor. One
//! request at a time, one whole answer back. `Http` speaks the Anthropic
//! Messages API and OpenAI-compatible chat completions; `Scripted` answers
//! from a list, for the tests of the code that uses a `Client`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const jv = @import("jv.zig");
const httpguard = @import("httpguard.zig");
const config = @import("config.zig");

pub const ToolUse = struct { id: []const u8, name: []const u8, input_json: []const u8 };

pub const ToolResult = struct {
    id: []const u8,
    text: []const u8,
    /// Raw PNG bytes.
    images: []const []const u8,
    is_error: bool,
};

pub const Block = union(enum) {
    text: []const u8,
    /// Raw PNG bytes (not base64).
    image_png: []const u8,
    tool_use: ToolUse,
    tool_result: ToolResult,
};

pub const Message = struct {
    role: enum { user, assistant },
    content: []const Block,
};

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    /// The tool's input schema, as JSON.
    schema_json: []const u8,
};

pub const Request = struct {
    system: []const u8,
    messages: []const Message,
    tools: []const ToolDef,
    max_tokens: u32,
};

pub const StopReason = enum { end, tool_use, max_tokens, other };

pub const Reply = struct {
    content: []const Block,
    stop: StopReason,
    /// For Anthropic these include cached input tokens.
    input_tokens: u64,
    output_tokens: u64,
};

/// Http: the provider refused the request (an error status that is not
/// retried, such as 400, 401 or 403) or the url is bad. Unavailable: no try
/// got through, or every try was answered 429 or 5xx, until the retries or
/// their time ran out. The text of both is in `Http.message`. BadReply: an answer that is not a model
/// answer. NoKey: the variable `key_env` names is not set or empty.
/// BudgetSpent: `on_request` refused another try. BadRequest: a message
/// with nothing in it to send (the providers refuse empty text); never sent.
pub const Error = error{ Http, Unavailable, BadReply, NoKey, OutOfMemory, BudgetSpent, BadRequest };

pub const Client = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        send: *const fn (ctx: *anyopaque, arena: Allocator, req: Request) Error!Reply,
    };

    /// The model's answer to `req`, in `arena`.
    pub fn send(c: Client, arena: Allocator, req: Request) Error!Reply {
        return c.vt.send(c.ctx, arena, req);
    }
};

// ---- request bodies ----

fn b64(arena: Allocator, bytes: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try arena.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(buf, bytes);
}

/// `raw` is JSON from the model or a tool server; `{}` when it is empty.
fn rawJson(out: *std.ArrayList(u8), a: Allocator, raw: []const u8) !void {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    try out.appendSlice(a, if (s.len == 0) "{}" else s);
}

fn anthropicImage(out: *std.ArrayList(u8), a: Allocator, png: []const u8) !void {
    try out.appendSlice(a, "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"");
    try out.appendSlice(a, try b64(a, png));
    try out.appendSlice(a, "\"}}");
}

fn anthropicText(out: *std.ArrayList(u8), a: Allocator, text: []const u8) !void {
    try out.appendSlice(a, "{\"type\":\"text\",\"text\":");
    try jv.writeString(out, a, text);
    try out.append(a, '}');
}

/// The body of `POST {url}/v1/messages`.
pub fn anthropicBody(arena: Allocator, model: config.Model, req: Request) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"model\":");
    try jv.writeString(&out, arena, model.model);
    try out.print(arena, ",\"max_tokens\":{d}", .{req.max_tokens});
    if (req.system.len > 0) {
        try out.appendSlice(arena, ",\"system\":");
        try jv.writeString(&out, arena, req.system);
    }
    try out.appendSlice(arena, ",\"messages\":[");
    for (req.messages, 0..) |m, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, if (m.role == .user) "{\"role\":\"user\",\"content\":[" else "{\"role\":\"assistant\",\"content\":[");
        var written: usize = 0;
        for (m.content) |b| {
            if (b == .text and b.text.len == 0) continue;
            if (written > 0) try out.append(arena, ',');
            written += 1;
            switch (b) {
                .text => |s| try anthropicText(&out, arena, s),
                .image_png => |png| try anthropicImage(&out, arena, png),
                .tool_use => |u| {
                    try out.appendSlice(arena, "{\"type\":\"tool_use\",\"id\":");
                    try jv.writeString(&out, arena, u.id);
                    try out.appendSlice(arena, ",\"name\":");
                    try jv.writeString(&out, arena, u.name);
                    try out.appendSlice(arena, ",\"input\":");
                    try rawJson(&out, arena, u.input_json);
                    try out.append(arena, '}');
                },
                .tool_result => |r| {
                    try out.appendSlice(arena, "{\"type\":\"tool_result\",\"tool_use_id\":");
                    try jv.writeString(&out, arena, r.id);
                    if (r.text.len == 0 and r.images.len == 0) {
                        try out.appendSlice(arena, ",\"content\":\"(no output)\"");
                    } else {
                        try out.appendSlice(arena, ",\"content\":[");
                        if (r.text.len > 0) try anthropicText(&out, arena, r.text);
                        for (r.images, 0..) |png, k| {
                            if (k > 0 or r.text.len > 0) try out.append(arena, ',');
                            try anthropicImage(&out, arena, png);
                        }
                        try out.append(arena, ']');
                    }
                    if (r.is_error) try out.appendSlice(arena, ",\"is_error\":true");
                    try out.append(arena, '}');
                },
            }
        }
        if (written == 0) return error.BadRequest;
        try out.appendSlice(arena, "]}");
    }
    try out.append(arena, ']');
    if (req.tools.len > 0) {
        try out.appendSlice(arena, ",\"tools\":[");
        for (req.tools, 0..) |tool, i| {
            if (i > 0) try out.append(arena, ',');
            try out.appendSlice(arena, "{\"name\":");
            try jv.writeString(&out, arena, tool.name);
            try out.appendSlice(arena, ",\"description\":");
            try jv.writeString(&out, arena, tool.description);
            try out.appendSlice(arena, ",\"input_schema\":");
            try rawJson(&out, arena, tool.schema_json);
            try out.append(arena, '}');
        }
        try out.append(arena, ']');
    }
    try out.append(arena, '}');
    return out.items;
}

fn openaiPart(out: *std.ArrayList(u8), a: Allocator, first: *bool, b: Block) !void {
    if (!first.*) try out.append(a, ',');
    first.* = false;
    switch (b) {
        .text => |s| try anthropicText(out, a, s),
        else => unreachable,
    }
}

fn openaiImagePart(out: *std.ArrayList(u8), a: Allocator, first: *bool, png: []const u8) !void {
    if (!first.*) try out.append(a, ',');
    first.* = false;
    try out.appendSlice(a, "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,");
    try out.appendSlice(a, try b64(a, png));
    try out.appendSlice(a, "\"}}");
}

/// The body of `POST {url}/v1/chat/completions`. A tool result becomes a
/// `tool` message (text only); its pictures follow in a user message.
pub fn openaiBody(arena: Allocator, model: config.Model, req: Request) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"model\":");
    try jv.writeString(&out, arena, model.model);
    try out.print(arena, ",\"max_tokens\":{d},\"messages\":[", .{req.max_tokens});
    var first_msg = true;
    if (req.system.len > 0) {
        try out.appendSlice(arena, "{\"role\":\"system\",\"content\":");
        try jv.writeString(&out, arena, req.system);
        try out.append(arena, '}');
        first_msg = false;
    }
    for (req.messages) |m| switch (m.role) {
        .assistant => {
            if (!first_msg) try out.append(arena, ',');
            first_msg = false;
            var text: std.ArrayList(u8) = .empty;
            for (m.content) |b| if (b == .text) try text.appendSlice(arena, b.text);
            try out.appendSlice(arena, "{\"role\":\"assistant\",\"content\":");
            if (text.items.len > 0) try jv.writeString(&out, arena, text.items) else try out.appendSlice(arena, "null");
            var first_call = true;
            for (m.content) |b| if (b == .tool_use) {
                try out.appendSlice(arena, if (first_call) ",\"tool_calls\":[" else ",");
                first_call = false;
                try out.appendSlice(arena, "{\"id\":");
                try jv.writeString(&out, arena, b.tool_use.id);
                try out.appendSlice(arena, ",\"type\":\"function\",\"function\":{\"name\":");
                try jv.writeString(&out, arena, b.tool_use.name);
                try out.appendSlice(arena, ",\"arguments\":");
                var args: std.ArrayList(u8) = .empty;
                try rawJson(&args, arena, b.tool_use.input_json);
                try jv.writeString(&out, arena, args.items);
                try out.appendSlice(arena, "}}");
            };
            if (!first_call) try out.append(arena, ']');
            if (text.items.len == 0 and first_call) return error.BadRequest;
            try out.append(arena, '}');
        },
        .user => {
            // tool results first, each its own message
            for (m.content) |b| if (b == .tool_result) {
                if (!first_msg) try out.append(arena, ',');
                first_msg = false;
                try out.appendSlice(arena, "{\"role\":\"tool\",\"tool_call_id\":");
                try jv.writeString(&out, arena, b.tool_result.id);
                try out.appendSlice(arena, ",\"content\":");
                try jv.writeString(&out, arena, if (b.tool_result.text.len == 0) "(no output)" else b.tool_result.text);
                try out.append(arena, '}');
            };
            // then one user message with the text, pictures and result pictures
            var any = false;
            var results = false;
            for (m.content) |b| switch (b) {
                .text => |s| if (s.len > 0) {
                    any = true;
                },
                .image_png => any = true,
                .tool_result => |r| {
                    results = true;
                    if (r.images.len > 0) any = true;
                },
                .tool_use => {},
            };
            if (!any and !results) return error.BadRequest;
            if (!any) continue;
            if (!first_msg) try out.append(arena, ',');
            first_msg = false;
            try out.appendSlice(arena, "{\"role\":\"user\",\"content\":[");
            var first = true;
            for (m.content) |b| switch (b) {
                .text => |s| if (s.len > 0) try openaiPart(&out, arena, &first, b),
                .image_png => |png| try openaiImagePart(&out, arena, &first, png),
                .tool_result => |r| for (r.images) |png| try openaiImagePart(&out, arena, &first, png),
                .tool_use => {},
            };
            try out.appendSlice(arena, "]}");
        },
    };
    try out.append(arena, ']');
    if (req.tools.len > 0) {
        try out.appendSlice(arena, ",\"tools\":[");
        for (req.tools, 0..) |tool, i| {
            if (i > 0) try out.append(arena, ',');
            try out.appendSlice(arena, "{\"type\":\"function\",\"function\":{\"name\":");
            try jv.writeString(&out, arena, tool.name);
            try out.appendSlice(arena, ",\"description\":");
            try jv.writeString(&out, arena, tool.description);
            try out.appendSlice(arena, ",\"parameters\":");
            try rawJson(&out, arena, tool.schema_json);
            try out.appendSlice(arena, "}}");
        }
        try out.append(arena, ']');
    }
    try out.append(arena, '}');
    return out.items;
}

// ---- replies ----

fn compact(arena: Allocator, v: jv.Value) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, v, .{}) catch error.OutOfMemory;
}

fn tokens(v: ?jv.Value) u64 {
    const n = jv.int(v) orelse return 0;
    return if (n < 0) 0 else @intCast(n);
}

/// An Anthropic Messages answer. Thinking blocks are left out.
pub fn parseAnthropic(arena: Allocator, body: []const u8) Error!Reply {
    const root = jv.parse(arena, body) orelse return error.BadReply;
    const items = jv.arr(jv.get(root, "content")) orelse return error.BadReply;
    var blocks: std.ArrayList(Block) = .empty;
    for (items) |it| {
        const kind = jv.str(jv.get(it, "type")) orelse continue;
        if (std.mem.eql(u8, kind, "text")) {
            try blocks.append(arena, .{ .text = jv.str(jv.get(it, "text")) orelse return error.BadReply });
        } else if (std.mem.eql(u8, kind, "tool_use")) {
            const input = jv.get(it, "input") orelse jv.Value{ .object = .empty };
            if (input != .object) return error.BadReply;
            try blocks.append(arena, .{ .tool_use = .{
                .id = jv.str(jv.get(it, "id")) orelse return error.BadReply,
                .name = jv.str(jv.get(it, "name")) orelse return error.BadReply,
                .input_json = try compact(arena, input),
            } });
        }
    }
    const reason = jv.str(jv.get(root, "stop_reason")) orelse "";
    const stop: StopReason = if (std.mem.eql(u8, reason, "end_turn") or std.mem.eql(u8, reason, "stop_sequence"))
        .end
    else if (std.mem.eql(u8, reason, "tool_use"))
        .tool_use
    else if (std.mem.eql(u8, reason, "max_tokens"))
        .max_tokens
    else
        .other;
    const usage = jv.get(root, "usage");
    return .{
        .content = try blocks.toOwnedSlice(arena),
        .stop = stop,
        .input_tokens = tokens(jv.get(usage, "input_tokens")) + tokens(jv.get(usage, "cache_creation_input_tokens")) + tokens(jv.get(usage, "cache_read_input_tokens")),
        .output_tokens = tokens(jv.get(usage, "output_tokens")),
    };
}

/// An OpenAI-compatible chat completion's first choice. Tool-call arguments
/// arrive as a JSON string; one that is not a JSON object makes the reply bad.
pub fn parseOpenai(arena: Allocator, body: []const u8) Error!Reply {
    const root = jv.parse(arena, body) orelse return error.BadReply;
    const choice = jv.at(root, &.{ "choices", "0" }) orelse return error.BadReply;
    const msg = jv.get(choice, "message") orelse return error.BadReply;
    var blocks: std.ArrayList(Block) = .empty;
    if (jv.get(msg, "content")) |c| switch (c) {
        .string => |s| if (s.len > 0) try blocks.append(arena, .{ .text = s }),
        .array => |parts| for (parts.items) |p| {
            if (jv.str(jv.get(p, "text"))) |s| if (s.len > 0) try blocks.append(arena, .{ .text = s });
        },
        else => {},
    };
    var calls = false;
    if (jv.arr(jv.get(msg, "tool_calls"))) |list| for (list) |call| {
        const raw = jv.str(jv.at(call, &.{ "function", "arguments" })) orelse "";
        var input_json: []const u8 = "{}";
        if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
            const args = jv.parse(arena, raw) orelse return error.BadReply;
            if (args != .object) return error.BadReply;
            input_json = try compact(arena, args);
        }
        try blocks.append(arena, .{ .tool_use = .{
            .id = jv.str(jv.get(call, "id")) orelse return error.BadReply,
            .name = jv.str(jv.at(call, &.{ "function", "name" })) orelse return error.BadReply,
            .input_json = input_json,
        } });
        calls = true;
    };
    const reason = jv.str(jv.get(choice, "finish_reason")) orelse "";
    var stop: StopReason = if (std.mem.eql(u8, reason, "stop"))
        .end
    else if (std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "function_call"))
        .tool_use
    else if (std.mem.eql(u8, reason, "length"))
        .max_tokens
    else
        .other;
    // gateways that say "stop" with tool calls in the answer
    if (calls and stop != .max_tokens) stop = .tool_use;
    const usage = jv.get(root, "usage");
    return .{
        .content = try blocks.toOwnedSlice(arena),
        .stop = stop,
        .input_tokens = tokens(jv.get(usage, "prompt_tokens")),
        .output_tokens = tokens(jv.get(usage, "completion_tokens")),
    };
}

// ---- over HTTP ----

pub const max_retries: u32 = 4;
pub const window_ms: i64 = 120_000;
const max_reply_bytes = 32 * 1024 * 1024;

/// A client of one provider. The key is read from `env` (the variable
/// `model.key_env`) at each send and is never kept, logged or returned:
/// `message` holds provider text with every occurrence of it removed.
pub const Http = struct {
    io: Io,
    gpa: Allocator,
    model: config.Model,
    env: *const std.process.Environ.Map,
    on_request: *const fn (ctx: *anyopaque) error{BudgetSpent}!void,
    ctx: *anyopaque,
    /// The first wait before a retry; it doubles each time.
    backoff_ms: u32 = 1000,
    /// The longest one try may take, the answer read to its end; a try
    /// that takes longer is ended and counts as a connection error.
    timeout_ms: u32 = 300_000,
    /// For the jitter; tests seed it.
    prng: std.Random.DefaultPrng,
    msg_buf: [400]u8 = undefined,
    msg_len: usize = 0,

    pub fn init(
        io: Io,
        gpa: Allocator,
        m: config.Model,
        env: *const std.process.Environ.Map,
        on_request: *const fn (ctx: *anyopaque) error{BudgetSpent}!void,
        ctx: *anyopaque,
    ) Http {
        const seed: u64 = @truncate(@as(u96, @bitCast(Io.Timestamp.now(io, .awake).nanoseconds)));
        return .{ .io = io, .gpa = gpa, .model = m, .env = env, .on_request = on_request, .ctx = ctx, .prng = .init(seed) };
    }

    pub fn client(h: *Http) Client {
        return .{ .ctx = h, .vt = &vtable };
    }

    /// Why the last send failed with `error.Http` or `error.Unavailable`,
    /// without the key.
    pub fn message(h: *const Http) []const u8 {
        return h.msg_buf[0..h.msg_len];
    }

    const vtable: Client.VTable = .{ .send = sendImpl };

    const Attempt = union(enum) {
        answered: struct { status: u16, body: []const u8, retry_after_ms: ?i64 },
        failed: []const u8,
    };

    fn setMessage(h: *Http, arena: Allocator, key: []const u8, text: []const u8) void {
        const clean = if (key.len > 0) std.mem.replaceOwned(u8, arena, text, key, "[key]") catch "(message dropped)" else text;
        const n = @min(clean.len, h.msg_buf.len);
        @memcpy(h.msg_buf[0..n], clean[0..n]);
        h.msg_len = n;
    }

    fn sendImpl(ctx: *anyopaque, arena: Allocator, req: Request) Error!Reply {
        const h: *Http = @ptrCast(@alignCast(ctx));
        h.msg_len = 0;
        const key = h.env.get(h.model.key_env) orelse return error.NoKey;
        if (key.len == 0) return error.NoKey;
        const body = switch (h.model.api) {
            .anthropic => try anthropicBody(arena, h.model, req),
            .openai => try openaiBody(arena, h.model, req),
        };
        const base = std.mem.trimEnd(u8, h.model.url, "/");
        const path = if (h.model.api == .anthropic) "/v1/messages" else "/v1/chat/completions";
        const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ base, path });
        const uri = std.Uri.parse(url) catch {
            h.setMessage(arena, key, "the model url is not a URL");
            return error.Http;
        };
        const start = Io.Timestamp.now(h.io, .awake);
        var retries: u32 = 0;
        while (true) {
            h.on_request(h.ctx) catch return error.BudgetSpent;
            var retry_after_ms: ?i64 = null;
            switch (try h.attemptTimed(arena, uri, key, body)) {
                .answered => |r| {
                    if (r.status >= 200 and r.status < 300) {
                        h.msg_len = 0; // what a failed try before said no longer holds
                        return switch (h.model.api) {
                            .anthropic => parseAnthropic(arena, r.body),
                            .openai => parseOpenai(arena, r.body),
                        } catch |e| {
                            if (e == error.BadReply) h.setMessage(arena, key, "the reply is not a model reply");
                            return e;
                        };
                    }
                    const text = try std.fmt.allocPrint(arena, "http {d}: {s}", .{ r.status, r.body });
                    h.setMessage(arena, key, text);
                    if (!retryable(r.status)) return error.Http;
                    retry_after_ms = r.retry_after_ms;
                },
                .failed => |why| {
                    h.setMessage(arena, key, try std.fmt.allocPrint(arena, "no answer: {s}", .{why}));
                },
            }
            if (retries >= max_retries) return error.Unavailable;
            const waited: i64 = @intCast(@divTrunc(start.durationTo(Io.Timestamp.now(h.io, .awake)).nanoseconds, std.time.ns_per_ms));
            const wait: i64 = retry_after_ms orelse blk: {
                const base_ms: f64 = @floatFromInt(@as(u64, h.backoff_ms) << @intCast(retries));
                const jitter = 0.8 + 0.4 * h.prng.random().float(f64);
                break :blk @intFromFloat(base_ms * jitter);
            };
            if (waited + wait > window_ms) return error.Unavailable;
            h.io.sleep(.fromMilliseconds(wait), .awake) catch return error.Unavailable;
            retries += 1;
        }
    }

    fn retryable(status: u16) bool {
        return switch (status) {
            429, 500, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    const Race = union(enum) { attempt: Error!Attempt, tick: void };

    fn tick(io: Io, ms: u32) void {
        io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    /// `attempt`, ended (its connection closed) when it takes longer than
    /// `timeout_ms`. Without concurrency in `io` there is no deadline.
    fn attemptTimed(h: *Http, arena: Allocator, uri: std.Uri, key: []const u8, body: []const u8) Error!Attempt {
        var buf: [2]Race = undefined;
        var sel: Io.Select(Race) = .init(h.io, &buf);
        sel.concurrent(.attempt, attempt, .{ h, arena, uri, key, body }) catch return h.attempt(arena, uri, key, body);
        sel.concurrent(.tick, tick, .{ h.io, h.timeout_ms }) catch {};
        const first = sel.await() catch {
            sel.cancelDiscard();
            return .{ .failed = "canceled" };
        };
        sel.cancelDiscard();
        return switch (first) {
            .attempt => |r| r,
            .tick => .{ .failed = "timed out" },
        };
    }

    fn attempt(h: *Http, arena: Allocator, uri: std.Uri, key: []const u8, body: []const u8) Error!Attempt {
        return h.attemptInner(arena, uri, key, body) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .failed = @errorName(e) },
        };
    }

    fn attemptInner(h: *Http, arena: Allocator, uri: std.Uri, key: []const u8, body: []const u8) !Attempt {
        var client_: std.http.Client = .{ .allocator = h.gpa, .io = h.io };
        defer client_.deinit();
        const anthropic = h.model.api == .anthropic;
        const bearer = if (anthropic) "" else try std.fmt.allocPrint(arena, "Bearer {s}", .{key});
        const anthropic_headers = [_]std.http.Header{
            .{ .name = "x-api-key", .value = key },
            .{ .name = "anthropic-version", .value = "2023-06-01" },
        };
        var req = try client_.request(.POST, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .omit,
                .authorization = if (anthropic) .default else .{ .override = bearer },
            },
            .extra_headers = if (anthropic) &anthropic_headers else &.{},
        });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
        const response = try req.receiveHead(&.{});
        if (!httpguard.wholeHead(response.head.bytes)) return error.HttpHeadersInvalid;
        const status: u16 = @backingInt(response.head.status);
        var retry_after_ms: ?i64 = null;
        var it = response.head.iterateHeaders();
        while (it.next()) |hd| {
            if (!std.ascii.eqlIgnoreCase(hd.name, "retry-after")) continue;
            const secs = std.fmt.parseInt(u32, std.mem.trim(u8, hd.value, " "), 10) catch continue;
            retry_after_ms = @as(i64, secs) * 1000;
        }
        var transfer: [4096]u8 = undefined;
        const reader = httpguard.bodyReader(&req.reader, &transfer, response.head.transfer_encoding, response.head.content_length);
        const text = reader.allocRemaining(arena, .limited(max_reply_bytes)) catch |e| switch (e) {
            // (none: the connection itself broke)
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.StreamTooLong,
        };
        return .{ .answered = .{ .status = status, .body = text, .retry_after_ms = retry_after_ms } };
    }
};

// ---- a client that answers from a list ----

/// Answers `send`s from `replies`, in order (a send after the last reply
/// gets `err`), and records each request in `requests` (shallow copies:
/// what they point at must outlive the checks).
pub const Scripted = struct {
    gpa: Allocator,
    replies: []const Reply,
    next: usize = 0,
    err: Error = error.BadReply,
    requests: std.ArrayList(Request) = .empty,

    pub fn init(gpa: Allocator, replies: []const Reply) Scripted {
        return .{ .gpa = gpa, .replies = replies };
    }

    pub fn deinit(s: *Scripted) void {
        s.requests.deinit(s.gpa);
    }

    pub fn client(s: *Scripted) Client {
        return .{ .ctx = s, .vt = &vtable };
    }

    const vtable: Client.VTable = .{ .send = sendImpl };

    fn sendImpl(ctx: *anyopaque, arena: Allocator, req: Request) Error!Reply {
        _ = arena;
        const s: *Scripted = @ptrCast(@alignCast(ctx));
        try s.requests.append(s.gpa, req);
        if (s.next >= s.replies.len) return s.err;
        defer s.next += 1;
        return s.replies[s.next];
    }
};

// ---- tests ----

const t = std.testing;

const png_a = "PNG"; // base64 UE5H
const png_b = "IMG"; // base64 SU1H

fn sampleRequest() Request {
    const user1 = [_]Block{ .{ .text = "do it" }, .{ .image_png = png_a } };
    const asst = [_]Block{ .{ .text = "ok" }, .{ .tool_use = .{ .id = "t1", .name = "desk_click", .input_json = "{\"x\":1}" } } };
    const user2 = [_]Block{.{ .tool_result = .{ .id = "t1", .text = "done", .images = &.{png_b}, .is_error = false } }};
    const S = struct {
        const msgs = [_]Message{
            .{ .role = .user, .content = &user1 },
            .{ .role = .assistant, .content = &asst },
            .{ .role = .user, .content = &user2 },
        };
        const tools = [_]ToolDef{.{ .name = "desk_click", .description = "Click", .schema_json = "{\"type\":\"object\"}" }};
    };
    return .{ .system = "sys", .messages = &S.msgs, .tools = &S.tools, .max_tokens = 100 };
}

fn expectSameJson(arena: std.mem.Allocator, want: []const u8, got: []const u8) !void {
    const w = jv.canonical(arena, want) orelse return error.BadGolden;
    const g = jv.canonical(arena, got) orelse {
        std.debug.print("not JSON: {s}\n", .{got});
        return error.NotJson;
    };
    try t.expectEqualStrings(w, g);
}

const test_model: config.Model = .{ .api = .anthropic, .url = "http://x", .model = "m", .key_env = "K", .max_tokens = 100 };

test "anthropic_body_has_tools_images_and_tool_results" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try anthropicBody(a, test_model, sampleRequest());
    try expectSameJson(a,
        \\{"model":"m","max_tokens":100,"system":"sys","messages":[
        \\{"role":"user","content":[{"type":"text","text":"do it"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"UE5H"}}]},
        \\{"role":"assistant","content":[{"type":"text","text":"ok"},{"type":"tool_use","id":"t1","name":"desk_click","input":{"x":1}}]},
        \\{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"done"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"SU1H"}}]}]}],
        \\"tools":[{"name":"desk_click","description":"Click","input_schema":{"type":"object"}}]}
    , body);
    // an error result says so
    const res = [_]Block{.{ .tool_result = .{ .id = "t9", .text = "bad \"quote\"", .images = &.{}, .is_error = true } }};
    const msgs = [_]Message{.{ .role = .user, .content = &res }};
    const b2 = try anthropicBody(a, test_model, .{ .system = "", .messages = &msgs, .tools = &.{}, .max_tokens = 7 });
    try expectSameJson(a,
        \\{"model":"m","max_tokens":7,"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"t9","content":[{"type":"text","text":"bad \"quote\""}],"is_error":true}]}]}
    , b2);
}

test "openai_body_has_tools_images_and_tool_results" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try openaiBody(a, test_model, sampleRequest());
    try expectSameJson(a,
        \\{"model":"m","max_tokens":100,"messages":[
        \\{"role":"system","content":"sys"},
        \\{"role":"user","content":[{"type":"text","text":"do it"},{"type":"image_url","image_url":{"url":"data:image/png;base64,UE5H"}}]},
        \\{"role":"assistant","content":"ok","tool_calls":[{"id":"t1","type":"function","function":{"name":"desk_click","arguments":"{\"x\":1}"}}]},
        \\{"role":"tool","tool_call_id":"t1","content":"done"},
        \\{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,SU1H"}}]}],
        \\"tools":[{"type":"function","function":{"name":"desk_click","description":"Click","parameters":{"type":"object"}}}]}
    , body);
}

test "both_replies_parse_text_and_tool_calls" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const an = try parseAnthropic(a,
        \\{"id":"x","type":"message","content":[{"type":"thinking","thinking":"hm","signature":"s"},{"type":"text","text":"Clicking."},{"type":"tool_use","id":"toolu_1","name":"desk_click","input":{"x": 1, "y": 2}}],"stop_reason":"tool_use","usage":{"input_tokens":10,"output_tokens":5}}
    );
    try t.expectEqual(@as(usize, 2), an.content.len);
    try t.expectEqualStrings("Clicking.", an.content[0].text);
    try t.expectEqualStrings("toolu_1", an.content[1].tool_use.id);
    try t.expectEqualStrings("desk_click", an.content[1].tool_use.name);
    try t.expectEqualStrings("{\"x\":1,\"y\":2}", an.content[1].tool_use.input_json);
    try t.expectEqual(StopReason.tool_use, an.stop);
    try t.expectEqual(@as(u64, 10), an.input_tokens);
    try t.expectEqual(@as(u64, 5), an.output_tokens);
    const done = try parseAnthropic(a, "{\"content\":[{\"type\":\"text\",\"text\":\"Done.\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":1,\"output_tokens\":2}}");
    try t.expectEqual(StopReason.end, done.stop);

    const oa = try parseOpenai(a,
        \\{"choices":[{"message":{"role":"assistant","content":"Clicking.","tool_calls":[{"id":"call_1","type":"function","function":{"name":"desk_click","arguments":"{\"x\": 1, \"y\": 2}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}
    );
    try t.expectEqual(@as(usize, 2), oa.content.len);
    try t.expectEqualStrings("Clicking.", oa.content[0].text);
    try t.expectEqualStrings("call_1", oa.content[1].tool_use.id);
    try t.expectEqualStrings("{\"x\":1,\"y\":2}", oa.content[1].tool_use.input_json);
    try t.expectEqual(StopReason.tool_use, oa.stop);
    try t.expectEqual(@as(u64, 10), oa.input_tokens);
    try t.expectEqual(@as(u64, 5), oa.output_tokens);
    const odone = try parseOpenai(a, "{\"choices\":[{\"message\":{\"content\":\"Done.\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}");
    try t.expectEqual(StopReason.end, odone.stop);
    try t.expectEqualStrings("Done.", odone.content[0].text);

    // arguments that are not JSON, and replies that are not replies
    try t.expectError(error.BadReply, parseOpenai(a, "{\"choices\":[{\"message\":{\"tool_calls\":[{\"id\":\"c\",\"function\":{\"name\":\"n\",\"arguments\":\"{oops\"}}]},\"finish_reason\":\"tool_calls\"}]}"));
    try t.expectError(error.BadReply, parseOpenai(a, "{\"error\":\"x\"}"));
    try t.expectError(error.BadReply, parseAnthropic(a, "not json"));
    try t.expectError(error.BadReply, parseAnthropic(a, "{\"type\":\"error\",\"error\":{}}"));
}

// ---- tests against the stand-in server ----

fn pythonName() ![]const u8 {
    for ([_][]const u8{ "python3", "python" }) |name| {
        var child = std.process.spawn(t.io, .{ .argv = &.{ name, "-I", "-c", "pass" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch continue;
        _ = child.wait(t.io) catch continue;
        return name;
    }
    return error.SkipZigTest;
}

const Standin = struct {
    tmp: t.TmpDir,
    child: std.process.Child,
    url: []const u8,
    log_path: []const u8,

    fn start(a: std.mem.Allocator, script: []const u8, key: []const u8) !*Standin {
        const py = try pythonName();
        const s = try a.create(Standin);
        s.tmp = t.tmpDir(.{});
        errdefer s.tmp.cleanup();
        try s.tmp.dir.writeFile(t.io, .{ .sub_path = "script.jsonl", .data = script });
        const dir = try s.tmp.dir.realPathFileAlloc(t.io, ".", a);
        const script_path = try std.fs.path.join(a, &.{ dir, "script.jsonl" });
        s.log_path = try std.fs.path.join(a, &.{ dir, "log.txt" });
        s.child = try std.process.spawn(t.io, .{
            .argv = &.{ py, "-I", @import("test_options").standin_model, "--script", script_path, "--log", s.log_path, "--key", key },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer s.child.kill(t.io);
        var line: [64]u8 = undefined;
        var n: usize = 0;
        while (std.mem.indexOfScalar(u8, line[0..n], '\n') == null) {
            if (n == line.len) return error.BadStandin;
            const got = try s.child.stdout.?.readStreaming(t.io, &.{line[n..]});
            if (got == 0) return error.BadStandin;
            n += got;
        }
        if (!std.mem.startsWith(u8, line[0..n], "PORT ")) return error.BadStandin;
        const port = try std.fmt.parseInt(u16, std.mem.trim(u8, line[5..n], " \r\n"), 10);
        s.url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
        return s;
    }

    fn stop(s: *Standin) void {
        s.child.kill(t.io);
        s.tmp.cleanup();
    }

    /// How many requests the server has seen (null: its log does not exist).
    fn requests(s: *Standin, a: std.mem.Allocator) ?usize {
        const text = s.tmp.dir.readFileAlloc(t.io, "log.txt", a, .limited(1 << 20)) catch return null;
        return std.mem.count(u8, text, "\n");
    }
};

const Counter = struct {
    n: usize = 0,
    fn on(ctx: *anyopaque) error{BudgetSpent}!void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.n += 1;
    }
};

const anthropic_ok =
    \\{"content":[{"type":"text","text":"hello"}],"stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":4}}
;

fn simpleRequest() Request {
    const S = struct {
        const blocks = [_]Block{.{ .text = "hi" }};
        const msgs = [_]Message{.{ .role = .user, .content = &blocks }};
    };
    return .{ .system = "", .messages = &S.msgs, .tools = &.{}, .max_tokens = 50 };
}

fn testEnv(gpa: std.mem.Allocator, value: ?[]const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    if (value) |v| try env.put("HEADRUN_TEST_KEY", v);
    return env;
}

test "a_429_then_200_is_one_send_with_two_tries" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "{\"api_reply\":{\"error\":\"slow down\"},\"status\":429}\n" ++
        "{\"api_reply\":" ++ anthropic_ok ++ ",\"status\":200}\n", "sk-test-1");
    defer si.stop();
    var env = try testEnv(t.allocator, "sk-test-1");
    defer env.deinit();
    var counter: Counter = .{};
    var m = test_model;
    m.url = si.url;
    m.key_env = "HEADRUN_TEST_KEY";
    var h = Http.init(t.io, t.allocator, m, &env, Counter.on, &counter);
    h.backoff_ms = 5;
    h.prng = .init(1);
    const reply = try h.client().send(a, simpleRequest());
    try t.expectEqualStrings("hello", reply.content[0].text);
    try t.expectEqual(@as(usize, 2), counter.n);
    try t.expectEqual(@as(?usize, 2), si.requests(a));
}

test "an_openai_send_uses_the_chat_path_and_a_bearer_key" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "{\"api_reply\":{\"choices\":[{\"message\":{\"content\":\"yo\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}},\"status\":200}\n", "sk-test-2");
    defer si.stop();
    var env = try testEnv(t.allocator, "sk-test-2");
    defer env.deinit();
    var counter: Counter = .{};
    var m = test_model;
    m.api = .openai;
    m.url = si.url;
    m.key_env = "HEADRUN_TEST_KEY";
    var h = Http.init(t.io, t.allocator, m, &env, Counter.on, &counter);
    const reply = try h.client().send(a, simpleRequest());
    try t.expectEqualStrings("yo", reply.content[0].text);
    try t.expectEqual(@as(usize, 1), counter.n);
}

test "a_missing_key_is_NoKey_and_no_request_is_made" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "", "sk-test-3");
    defer si.stop();
    var env = try testEnv(t.allocator, null);
    defer env.deinit();
    var counter: Counter = .{};
    var m = test_model;
    m.url = si.url;
    m.key_env = "HEADRUN_TEST_KEY";
    var h = Http.init(t.io, t.allocator, m, &env, Counter.on, &counter);
    try t.expectError(error.NoKey, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(usize, 0), counter.n);
    try t.expectEqual(@as(?usize, null), si.requests(a));
}

test "the_key_is_never_in_an_error_message" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = "sk-secret-VALUE-9";
    const si = try Standin.start(a, "{\"api_reply\":{\"error\":\"invalid key " ++ key ++ " given\"},\"status\":401}\n", key);
    defer si.stop();
    var env = try testEnv(t.allocator, key);
    defer env.deinit();
    var counter: Counter = .{};
    var m = test_model;
    m.url = si.url;
    m.key_env = "HEADRUN_TEST_KEY";
    var h = Http.init(t.io, t.allocator, m, &env, Counter.on, &counter);
    try t.expectError(error.Http, h.client().send(a, simpleRequest()));
    const msg = h.message();
    try t.expect(std.mem.indexOf(u8, msg, "401") != null);
    try t.expect(std.mem.indexOf(u8, msg, "invalid key") != null);
    try t.expect(std.mem.indexOf(u8, msg, key) == null);
    try t.expect(std.mem.indexOf(u8, msg, "secret") == null);
    try t.expectEqual(@as(usize, 1), counter.n); // 401 is not retried
}

test "a_scripted_client_answers_in_order_and_records_requests" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = [_]Block{.{ .text = "one" }};
    var sc: Scripted = .init(t.allocator, &.{.{ .content = &blocks, .stop = .end, .input_tokens = 1, .output_tokens = 2 }});
    defer sc.deinit();
    const c = sc.client();
    const r = try c.send(a, simpleRequest());
    try t.expectEqualStrings("one", r.content[0].text);
    try t.expectError(error.BadReply, c.send(a, simpleRequest()));
    try t.expectEqual(@as(usize, 2), sc.requests.items.len);
}

// ---- empty text, retry and budget policy ----

test "empty_text_blocks_are_left_out_and_a_silent_result_says_so" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pic = [_]Block{
        .{ .text = "" },
        .{ .text = "see" },
        .{ .image_png = png_a },
    };
    const res = [_]Block{
        .{ .tool_result = .{ .id = "t1", .text = "", .images = &.{png_b}, .is_error = false } },
        .{ .tool_result = .{ .id = "t2", .text = "", .images = &.{}, .is_error = false } },
    };
    const msgs = [_]Message{
        .{ .role = .user, .content = &pic },
        .{ .role = .user, .content = &res },
    };
    const req: Request = .{ .system = "", .messages = &msgs, .tools = &.{}, .max_tokens = 5 };
    try expectSameJson(a,
        \\{"model":"m","max_tokens":5,"messages":[
        \\{"role":"user","content":[{"type":"text","text":"see"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"UE5H"}}]},
        \\{"role":"user","content":[
        \\{"type":"tool_result","tool_use_id":"t1","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"SU1H"}}]},
        \\{"type":"tool_result","tool_use_id":"t2","content":"(no output)"}]}]}
    , try anthropicBody(a, test_model, req));
    const o = try openaiBody(a, test_model, req);
    try t.expect(std.mem.indexOf(u8, o, "\"text\":\"\"") == null);
    try t.expect(std.mem.indexOf(u8, o, "\"content\":\"(no output)\"") != null);

    // a message with nothing left is not sent
    const empty = [_]Block{.{ .text = "" }};
    const bad = [_]Message{.{ .role = .user, .content = &empty }};
    const breq: Request = .{ .system = "", .messages = &bad, .tools = &.{}, .max_tokens = 5 };
    try t.expectError(error.BadRequest, anthropicBody(a, test_model, breq));
    try t.expectError(error.BadRequest, openaiBody(a, test_model, breq));
}

/// A client for the stand-in, with a quick backoff.
fn quickHttp(url: []const u8, env: *const std.process.Environ.Map, counter: *Counter) Http {
    var m = test_model;
    m.url = url;
    m.key_env = "HEADRUN_TEST_KEY";
    var h = Http.init(t.io, t.allocator, m, env, Counter.on, counter);
    h.backoff_ms = 1;
    h.prng = .init(1);
    return h;
}

fn repeat(comptime one: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ one;
    return out;
}

fn line503(comptime n: usize) []const u8 {
    return repeat("{\"api_reply\":{\"error\":\"busy\"},\"status\":503}\n", n);
}

test "a_provider_that_keeps_failing_gets_five_tries_then_Unavailable" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, line503(6), "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    try t.expectError(error.Unavailable, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(usize, 5), counter.n);
    try t.expectEqual(@as(?usize, 5), si.requests(a));
    try t.expect(std.mem.indexOf(u8, h.message(), "503") != null);
}

fn refuse(ctx: *anyopaque) error{BudgetSpent}!void {
    _ = ctx;
    return error.BudgetSpent;
}

test "a_spent_budget_stops_at_once_with_no_request" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "", "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    h.on_request = refuse;
    try t.expectError(error.BudgetSpent, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(?usize, null), si.requests(a));
}

test "a_budget_spent_between_tries_stops_the_retrying" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, line503(3), "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    const Two = struct {
        n: usize = 0,
        fn on(ctx: *anyopaque) error{BudgetSpent}!void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (c.n >= 2) return error.BudgetSpent;
            c.n += 1;
        }
    };
    var two: Two = .{};
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    h.on_request = Two.on;
    h.ctx = &two;
    try t.expectError(error.BudgetSpent, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(?usize, 2), si.requests(a));
}

fn nowMs() i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(t.io, .awake).nanoseconds, std.time.ns_per_ms));
}

test "a_numeric_retry_after_that_fits_is_honoured" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "{\"api_reply\":{\"error\":\"slow\"},\"status\":429,\"retry_after\":1}\n" ++
        "{\"api_reply\":" ++ anthropic_ok ++ ",\"status\":200}\n", "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    const t0 = nowMs();
    _ = try h.client().send(a, simpleRequest());
    try t.expect(nowMs() - t0 >= 1000);
    try t.expectEqual(@as(usize, 2), counter.n);
}

test "a_retry_after_beyond_the_window_fails_fast" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "{\"api_reply\":{\"error\":\"slow\"},\"status\":429,\"retry_after\":600}\n" ++
        "{\"api_reply\":" ++ anthropic_ok ++ ",\"status\":200}\n", "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    const t0 = nowMs();
    try t.expectError(error.Unavailable, h.client().send(a, simpleRequest()));
    try t.expect(nowMs() - t0 < 5000);
    try t.expectEqual(@as(usize, 1), counter.n);
}

test "a_connection_error_is_retried" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "", "k");
    const url = si.url;
    si.stop(); // the port is closed now
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(url, &env, &counter);
    try t.expectError(error.Unavailable, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(usize, 5), counter.n);
    try t.expect(std.mem.indexOf(u8, h.message(), "no answer") != null);
}

test "a_400_is_not_retried" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, "{\"api_reply\":{\"error\":\"bad request\"},\"status\":400}\n" ++
        "{\"api_reply\":" ++ anthropic_ok ++ ",\"status\":200}\n", "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    try t.expectError(error.Http, h.client().send(a, simpleRequest()));
    try t.expectEqual(@as(usize, 1), counter.n);
    try t.expectEqual(@as(?usize, 1), si.requests(a));
}

test "a_provider_that_never_answers_times_out_and_is_retried" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const si = try Standin.start(a, repeat("{\"hang\":true}\n", 6), "k");
    defer si.stop();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    var counter: Counter = .{};
    var h = quickHttp(si.url, &env, &counter);
    h.timeout_ms = 300;
    const t0 = nowMs();
    try t.expectError(error.Unavailable, h.client().send(a, simpleRequest()));
    try t.expect(nowMs() - t0 < 10_000);
    try t.expectEqual(@as(usize, 5), counter.n);
    try t.expect(std.mem.indexOf(u8, h.message(), "timed out") != null);
}

/// A server that answers each connection with the next of `answers`, as it
/// is, and closes it; `reset`: breaks it off instead.
const Raw = struct {
    server: Io.net.Server,
    answers: []const []const u8,
    reset: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(r: *Raw, answers: []const []const u8, reset: bool) !void {
        const here: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        r.* = .{ .server = try here.listen(t.io, .{}), .answers = answers, .reset = reset };
        r.thread = try std.Thread.spawn(.{}, run, .{r});
    }

    fn run(r: *Raw) void {
        for (r.answers) |answer| {
            const s = r.server.accept(t.io) catch return;
            defer s.close(t.io);
            if (r.stopping.load(.acquire)) return;
            var rbuf: [4096]u8 = undefined;
            var in = s.reader(t.io, &rbuf);
            while (std.mem.indexOf(u8, in.interface.buffered(), "\r\n\r\n") == null) in.interface.fillMore() catch break;
            var out = s.writer(t.io, &.{});
            out.interface.writeAll(answer) catch continue;
            if (!r.reset) continue;
            t.io.sleep(.fromMilliseconds(50), .awake) catch {};
            const off: std.c.linger = .{ .onoff = 1, .linger = 0 };
            std.posix.setsockopt(s.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&off)) catch {};
        }
    }

    fn stop(r: *Raw) void {
        // it may still wait for a connection, when a test failed early
        r.stopping.store(true, .release);
        if (r.server.socket.address.connect(t.io, .{ .mode = .stream })) |s| s.close(t.io) else |_| {}
        r.thread.join();
        r.server.deinit(t.io);
    }

    fn url(r: *Raw, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{r.server.socket.address.getPort()}) catch unreachable;
    }
};

/// Heads that the library takes to end before their end, at one place in them
/// or another: which one depends on the processor. An error or an answer, and
/// nothing worse.
const early = early: {
    @setEvalBranchQuota(10_000);
    const as: [64]u8 = @splat('a');
    var out: [as.len][]const u8 = undefined;
    for (&out, 0..) |*o, n| o.* = "HTTP/1.1 200 OK\r\nX: " ++ as[0..n] ++ "\r\x03\r\n0\r\n\r\n";
    break :early out;
};

test "an_answer_that_makes_no_sense_fails_the_send_and_nothing_else" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    const nonsense = [_][]const u8{
        // chunks as long as a number goes, and longer
        chunked ++ "fffffffffffffffe\r\nabc\r\n0\r\n\r\n",
        chunked ++ "ffffffffffffffff\r\nabc\r\n0\r\n\r\n",
        chunked ++ "10000000000000000\r\nabc\r\n0\r\n\r\n",
        chunked ++ "3\r\nabc\r\n",
        // heads that end in bare line feeds
        "HTTP/1.1 200 OK\r\nA: b\n\n",
        "HTTP/1.1 200 OK\n\n",
        "\x00\r\n\r\n",
    };
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    for (nonsense ++ early, 0..) |answer, i| {
        errdefer std.debug.print("answer: {s}\n", .{answer});
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const five: [5][]const u8 = @splat(answer);
        var srv: Raw = undefined;
        try srv.start(&five, false);
        defer srv.stop();
        var url_buf: [64]u8 = undefined;
        var counter: Counter = .{};
        var h = quickHttp(srv.url(&url_buf), &env, &counter);
        const got = h.client().send(arena.allocator(), simpleRequest());
        if (i < nonsense.len) try t.expectError(error.Unavailable, got) else if (got) |_| return error.TakenForAReply else |_| {}
    }
}

test "a_connection_broken_off_in_the_middle_of_an_answer_is_retried" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var env = try testEnv(t.allocator, "k");
    defer env.deinit();
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n{\"content\":",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n64\r\n{\"content\":",
    }) |answer| {
        const five: [5][]const u8 = @splat(answer);
        var srv: Raw = undefined;
        try srv.start(&five, true);
        defer srv.stop();
        var url_buf: [64]u8 = undefined;
        var counter: Counter = .{};
        var h = quickHttp(srv.url(&url_buf), &env, &counter);
        try t.expectError(error.Unavailable, h.client().send(arena.allocator(), simpleRequest()));
        try t.expectEqual(@as(usize, 5), counter.n);
    }
}
