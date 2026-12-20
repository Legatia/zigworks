//! The runner: planning, and the steps: the executor's turns, its reads and
//! acts as observations, approvals bound to the exact call, uncertain acts
//! never sent again, and the budgets.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const model = @import("model.zig");
const tools = @import("tools.zig");
const plan_mod = @import("plan.zig");
const prompts = @import("prompts.zig");
const jv = @import("jv.zig");

pub const Env = struct {
    io: Io,
    gpa: Allocator,
    store: *store.Store,
    planner: model.Client,
    executor: model.Client,
    servers: struct { desktop: ?tools.Server = null, terminal: ?tools.Server = null },
    desk: ?[]const u8 = null,
    /// The task model requests count against; `plan`, `runSteps` and
    /// `applyApproval` set it for their run.
    counting: ?Counting = null,
    /// Restarts a profile's server that has died, at a step's start (main
    /// wires it to the target's command lines). Null: never restarted.
    revive: ?Revive = null,
    /// The step (id and plan version) whose server was restarted last: once per step.
    revived: ?struct { step_id: []const u8, plan_version: u32 } = null,
    /// `max_tokens` of the planner's requests (plans and assessments) and
    /// of the executor's (main sets them from headrun.ini).
    planner_max_tokens: u32 = 8192,
    executor_max_tokens: u32 = 8192,
    /// The provider's words for the last failed model request, without the
    /// key (main wires it to the HTTP clients). Null: none known.
    model_message: ?ModelMessage = null,
};

pub const ModelMessage = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) ?[]const u8,
};

/// `func` looks at `profile`'s server: `alive` (nothing done), `restarted`
/// (it had died; `env.servers` now holds a new one), or `failed` (it had
/// died and did not start again).
pub const Revive = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, env: *Env, profile: []const u8) Revived,
};
pub const Revived = enum { alive, restarted, failed };

pub const Counting = struct { t: *store.Task, arena: Allocator };

/// Counts one model request (one try) against the task's `max_requests`,
/// and saves the count. The `on_request` hook of `model.Http` (ctx: the
/// `*Env`); `Counted` calls it for clients without such a hook.
pub fn onRequest(ctx: *anyopaque) error{BudgetSpent}!void {
    const env: *Env = @ptrCast(@alignCast(ctx));
    const c = env.counting orelse return;
    if (c.t.limits.max_requests) |m| if (c.t.requests_used >= m) return error.BudgetSpent;
    c.t.requests_used += 1;
    // a failed save keeps the count in memory; the next save writes it
    env.store.save(c.arena, c.t) catch {};
}

/// A client whose every send is counted by `onRequest` first (for clients
/// that have no `on_request` hook, such as `model.Scripted`).
pub const Counted = struct {
    env: *Env,
    inner: model.Client,

    pub fn client(c: *Counted) model.Client {
        return .{ .ctx = c, .vt = &vtable };
    }
    const vtable: model.Client.VTable = .{ .send = send };
    fn send(ctx: *anyopaque, arena: Allocator, req: model.Request) model.Error!model.Reply {
        const c: *Counted = @ptrCast(@alignCast(ctx));
        try onRequest(c.env);
        return c.inner.send(arena, req);
    }
};

/// Acts on a pause or stop written for the task; true when the caller must return.
pub fn controlled(env: *Env, arena: Allocator, t: *store.Task) !bool {
    const c = env.store.takeControl(t.id) orelse return false;
    t.state = switch (c) {
        .pause => .paused,
        .stop => .stopped,
    };
    try env.store.save(arena, t);
    _ = try env.store.event(arena, t.id, @tagName(t.state), "{}");
    return true;
}

const list_timeout_ms = 20_000;
pub const max_plan_corrections = 2;

pub fn jsonString(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try jv.writeString(&out, arena, s);
    return out.items;
}

/// The model did not answer after its retries (`error.Unavailable`): the
/// task pauses, with a `model_unavailable` event; `resume` goes on from
/// where it stopped.
pub fn unavailable(env: *Env, arena: Allocator, t: *store.Task) !void {
    t.state = .paused;
    try env.store.save(arena, t);
    const detail: []const u8 = if (env.model_message) |m| m.func(m.ctx) orelse "no answer after the retries" else "no answer after the retries";
    _ = try env.store.event(arena, t.id, "model_unavailable", try std.fmt.allocPrint(arena, "{{\"detail\":{s}}}", .{try jsonString(arena, detail)}));
}

/// Ends the task as `failed` with `reason`; `detail_json` goes to the event.
pub fn fail(env: *Env, arena: Allocator, t: *store.Task, reason: []const u8, detail_json: []const u8) !void {
    t.state = .failed;
    t.failure = reason;
    try env.store.save(arena, t);
    const data = try std.fmt.allocPrint(arena, "{{\"reason\":{s},\"detail\":{s}}}", .{ try jsonString(arena, reason), detail_json });
    _ = try env.store.event(arena, t.id, "failed", data);
}

fn toolsText(env: *Env, arena: Allocator, out: *std.ArrayList(u8), name: []const u8, server: tools.Server) !void {
    try out.print(arena, "{s}:\n", .{name});
    const list = server.list(arena, list_timeout_ms) catch {
        try out.appendSlice(arena, "  (the tool list could not be read)\n");
        return;
    };
    _ = env;
    for (list) |tl| {
        const line_end = std.mem.indexOfScalar(u8, tl.description, '\n') orelse tl.description.len;
        try out.print(arena, "  - {s}: {s}\n", .{ tl.name, tl.description[0..line_end] });
    }
}

/// Asks the planner for a plan (with `extra` instructions for a replan),
/// checks it, and on success stores it and moves the task to `running`.
/// After `max_plan_corrections` bad answers the task fails with `plan_invalid`.
pub fn plan(env: *Env, arena: Allocator, t: *store.Task, extra: ?[]const u8) !void {
    if (t.state != .planning) {
        t.state = .planning;
        try env.store.save(arena, t);
    }
    t.plan_corrections = 0;
    const prev = env.counting;
    env.counting = .{ .t = t, .arena = arena };
    defer env.counting = prev;

    var profiles: std.ArrayList([]const u8) = .empty;
    var tools_out: std.ArrayList(u8) = .empty;
    if (env.servers.desktop) |s| {
        try profiles.append(arena, "desktop");
        try toolsText(env, arena, &tools_out, "desktop", s);
    }
    if (env.servers.terminal) |s| {
        try profiles.append(arena, "terminal");
        try toolsText(env, arena, &tools_out, "terminal", s);
    }
    if (profiles.items.len == 0) return fail(env, arena, t, "no_tool_servers", "null");

    var names: std.ArrayList(u8) = .empty;
    for (profiles.items, 0..) |p, i| {
        if (i != 0) try names.appendSlice(arena, ", ");
        try names.print(arena, "\"{s}\"", .{p});
    }
    const system = try prompts.planner(arena, names.items, tools_out.items);

    var msgs: std.ArrayList(model.Message) = .empty;
    const first = try arena.dupe(model.Block, &.{.{ .text = try prompts.plannerUser(arena, t.request, extra) }});
    try msgs.append(arena, .{ .role = .user, .content = first });

    while (true) {
        if (try controlled(env, arena, t)) return;
        const reply = env.planner.send(arena, .{
            .system = system,
            .messages = msgs.items,
            .tools = &.{},
            .max_tokens = env.planner_max_tokens,
        }) catch |e| {
            if (e == error.OutOfMemory) return e;
            if (e == error.BudgetSpent) return fail(env, arena, t, "request_budget_exhausted", "null");
            if (e == error.Unavailable) return unavailable(env, arena, t);
            const why = try std.fmt.allocPrint(arena, "model_error: {s}", .{@errorName(e)});
            return fail(env, arena, t, why, "null");
        };
        var text: std.ArrayList(u8) = .empty;
        for (reply.content) |b| switch (b) {
            .text => |x| try text.appendSlice(arena, x),
            else => {},
        };
        const parsed = try plan_mod.parse(arena, text.items, profiles.items, t.limits.max_steps);
        switch (parsed) {
            .ok => |p| return accept(env, arena, t, p),
            .bad => |reasons| {
                if (t.plan_corrections >= max_plan_corrections) {
                    var rj: std.ArrayList(u8) = .empty;
                    try rj.append(arena, '[');
                    for (reasons, 0..) |r, i| {
                        if (i != 0) try rj.append(arena, ',');
                        try jv.writeString(&rj, arena, r);
                    }
                    try rj.append(arena, ']');
                    return fail(env, arena, t, "plan_invalid", rj.items);
                }
                t.plan_corrections += 1;
                const asst = try arena.dupe(model.Block, &.{.{ .text = if (text.items.len == 0) "(no answer)" else text.items }});
                const usr = try arena.dupe(model.Block, &.{.{ .text = try prompts.planCorrection(arena, reasons) }});
                try msgs.append(arena, .{ .role = .assistant, .content = asst });
                try msgs.append(arena, .{ .role = .user, .content = usr });
            },
        }
    }
}

fn accept(env: *Env, arena: Allocator, t: *store.Task, p: plan_mod.Plan) !void {
    const old = t.steps;
    const steps = try arena.alloc(store.StepRec, p.steps.len);
    for (p.steps, steps) |s, *rec| {
        rec.* = .{ .id = s.id, .description = s.description, .profile = s.profile, .depends_on = s.depends_on };
        for (old) |o| {
            if (o.status == .done and std.mem.eql(u8, o.id, s.id) and
                std.mem.eql(u8, o.description, s.description) and std.mem.eql(u8, o.profile, s.profile))
            {
                rec.* = o;
                rec.depends_on = s.depends_on;
            }
        }
    }
    t.steps = steps;
    // the steps that could have a waiting call are replaced
    env.store.dropPending(t.id);
    t.plan_json = try plan_mod.toJson(arena, p);
    t.requirements_json = try plan_mod.requirementsJson(arena, p.requirements);
    t.plan_version += 1;
    t.state = .running;
    try env.store.save(arena, t);
    var kept: usize = 0;
    for (steps) |s| {
        if (s.status == .done) kept += 1;
    }
    const data = try std.fmt.allocPrint(arena, "{{\"version\":{d},\"requirements\":{d},\"steps\":{d},\"kept\":{d},\"corrections\":{d},\"plan\":{s}}}", .{
        t.plan_version, p.requirements.len, p.steps.len, kept, t.plan_corrections, t.plan_json.?,
    });
    _ = try env.store.event(arena, t.id, "plan", data);
}

// ---- steps ----

const call_timeout_ms = 180_000;
/// Tool text longer than this is cut (stored and sent) with `[cut: N bytes]`.
pub const max_tool_text = 65536;
/// `step_details` pages, in bytes.
const details_page = 6000;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// `text`, or its first `max_tool_text` bytes (not splitting a UTF-8
/// character) and `\n[cut: N bytes]`, N the bytes left out.
pub fn capText(arena: Allocator, text: []const u8) ![]const u8 {
    if (text.len <= max_tool_text) return text;
    var n: usize = max_tool_text;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return std.fmt.allocPrint(arena, "{s}\n[cut: {d} bytes]", .{ text[0..n], text.len - n });
}

const Frames = struct { before: ?[]const u8 = null, after: ?[]const u8 = null };

fn frameToken(s: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < s.len and std.mem.indexOfScalar(u8, " ;()\r\n", s[end]) == null) end += 1;
    if (end == 0 or eql(s[0..end], "none")) return null;
    return s[0..end];
}

/// deskmcp's first line of an act's answer: `frames: before A ... after B`.
fn parseFrames(text: []const u8) Frames {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    const head = "frames: before ";
    if (!std.mem.startsWith(u8, line, head)) return .{};
    var f: Frames = .{ .before = frameToken(line[head.len..]) };
    if (std.mem.indexOf(u8, line, " after ")) |i| f.after = frameToken(line[i + " after ".len ..]);
    return f;
}

/// A call's arguments: the SHA-256 of their canonical form, the stored form
/// (typed text as its length), and the fields headrun looks at.
const Args = struct {
    v: jv.Value,
    sha: [64]u8,
    redacted: []const u8,
    frame: []const u8,
    irreversible: bool,
};

/// Null when the arguments are not one JSON object with each key once.
fn readArgs(arena: Allocator, input_json: []const u8) !?Args {
    const raw = if (std.mem.trim(u8, input_json, " \t\r\n").len == 0) "{}" else input_json;
    const canon = jv.canonical(arena, raw) orelse return null;
    const v = jv.parse(arena, raw) orelse return null;
    if (v != .object) return null;
    return .{
        .v = v,
        .sha = sha256Hex(canon),
        .redacted = try store.redactArgs(arena, raw),
        .frame = jv.str(jv.get(v, "frame")) orelse "",
        .irreversible = jv.boolean(jv.get(v, "irreversible")) == true,
    };
}

// ---- the transcript: the executor's messages, kept with the step ----
// Pictures are kept as their artifact hashes and read back from the store.
// Every call's arguments are kept redacted (typed text as its length). The
// real arguments of the last turn's calls still waiting to run are kept
// aside in pending.json (`Cx.writePending`) until they run or the task ends.

fn transcriptJson(arena: Allocator, msgs: []const model.Message) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (msgs, 0..) |m, i| {
        if (i != 0) try out.append(arena, ',');
        try out.appendSlice(arena, if (m.role == .user) "{\"role\":\"user\",\"content\":[" else "{\"role\":\"assistant\",\"content\":[");
        for (m.content, 0..) |b, k| {
            if (k != 0) try out.append(arena, ',');
            switch (b) {
                .text => |s| {
                    try out.appendSlice(arena, "{\"type\":\"text\",\"text\":");
                    try jv.writeString(&out, arena, s);
                    try out.append(arena, '}');
                },
                .image_png => |png| try out.print(arena, "{{\"type\":\"image\",\"sha256\":\"{s}\"}}", .{&sha256Hex(png)}),
                .tool_use => |u| {
                    const input = store.redactArgs(arena, if (std.mem.trim(u8, u.input_json, " \t\r\n").len == 0) "{}" else u.input_json) catch "{}";
                    try out.appendSlice(arena, "{\"type\":\"tool_use\",\"id\":");
                    try jv.writeString(&out, arena, u.id);
                    try out.appendSlice(arena, ",\"name\":");
                    try jv.writeString(&out, arena, u.name);
                    try out.appendSlice(arena, ",\"input_json\":");
                    try jv.writeString(&out, arena, input);
                    try out.append(arena, '}');
                },
                .tool_result => |r| {
                    try out.appendSlice(arena, "{\"type\":\"tool_result\",\"id\":");
                    try jv.writeString(&out, arena, r.id);
                    try out.appendSlice(arena, ",\"text\":");
                    try jv.writeString(&out, arena, r.text);
                    try out.appendSlice(arena, ",\"images\":[");
                    for (r.images, 0..) |png, j| {
                        if (j != 0) try out.append(arena, ',');
                        try out.print(arena, "\"{s}\"", .{&sha256Hex(png)});
                    }
                    try out.appendSlice(arena, if (r.is_error) "],\"is_error\":true}" else "],\"is_error\":false}");
                },
            }
        }
        try out.appendSlice(arena, "]}");
    }
    try out.append(arena, ']');
    return out.items;
}

/// A stored picture by its hash; null when it is gone or changed.
fn picture(env: *Env, arena: Allocator, t: *store.Task, h: ?[]const u8) !?[]const u8 {
    const hs = h orelse return null;
    if (hs.len != 64) return null;
    return env.store.getArtifact(arena, t.id, hs[0..64].*) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn loadTranscript(env: *Env, arena: Allocator, t: *store.Task, json: []const u8) !std.ArrayList(model.Message) {
    var msgs: std.ArrayList(model.Message) = .empty;
    const v = jv.parse(arena, json) orelse return error.BadTranscript;
    for (jv.arr(v) orelse return error.BadTranscript) |mv| {
        const role = jv.str(jv.get(mv, "role")) orelse return error.BadTranscript;
        var blocks: std.ArrayList(model.Block) = .empty;
        for (jv.arr(jv.get(mv, "content")) orelse &.{}) |bv| {
            const kind = jv.str(jv.get(bv, "type")) orelse continue;
            if (eql(kind, "text")) {
                try blocks.append(arena, .{ .text = jv.str(jv.get(bv, "text")) orelse "" });
            } else if (eql(kind, "image")) {
                if (try picture(env, arena, t, jv.str(jv.get(bv, "sha256")))) |png| try blocks.append(arena, .{ .image_png = png });
            } else if (eql(kind, "tool_use")) {
                try blocks.append(arena, .{ .tool_use = .{
                    .id = jv.str(jv.get(bv, "id")) orelse return error.BadTranscript,
                    .name = jv.str(jv.get(bv, "name")) orelse return error.BadTranscript,
                    .input_json = jv.str(jv.get(bv, "input_json")) orelse "{}",
                } });
            } else if (eql(kind, "tool_result")) {
                var pics: std.ArrayList([]const u8) = .empty;
                for (jv.arr(jv.get(bv, "images")) orelse &.{}) |hv| {
                    if (try picture(env, arena, t, jv.str(hv))) |png| try pics.append(arena, png);
                }
                try blocks.append(arena, .{ .tool_result = .{
                    .id = jv.str(jv.get(bv, "id")) orelse return error.BadTranscript,
                    .text = jv.str(jv.get(bv, "text")) orelse "",
                    .images = pics.items,
                    .is_error = jv.boolean(jv.get(bv, "is_error")) orelse false,
                } });
            }
        }
        try msgs.append(arena, .{ .role = if (eql(role, "assistant")) .assistant else .user, .content = blocks.items });
    }
    return msgs;
}

/// The first call of the last assistant turn that has no result yet.
fn pendingCall(msgs: []const model.Message) ?model.ToolUse {
    var ai: ?usize = null;
    for (msgs, 0..) |m, i| {
        if (m.role == .assistant) ai = i;
    }
    const a = ai orelse return null;
    for (msgs[a].content) |b| {
        if (b != .tool_use) continue;
        var done = false;
        if (a + 1 < msgs.len) for (msgs[a + 1].content) |r| {
            if (r == .tool_result and eql(r.tool_result.id, b.tool_use.id)) done = true;
        };
        if (!done) return b.tool_use;
    }
    return null;
}

/// Adds a request to the task as `req-N` (not saved); returns its id.
pub fn newRequest(arena: Allocator, t: *store.Task, r: store.Request) ![]const u8 {
    var req = r;
    req.id = try std.fmt.allocPrint(arena, "req-{d}", .{t.human.len + 1});
    t.human = try std.mem.concat(arena, store.Request, &.{ t.human, &.{req} });
    return req.id;
}

// ---- running steps ----

const builtin_defs = [_]model.ToolDef{
    .{ .name = "finish_step", .description = prompts.finish_step_description, .schema_json = prompts.finish_step_schema },
    .{ .name = "ask_person", .description = prompts.ask_person_description, .schema_json = prompts.ask_person_schema },
    .{ .name = "step_details", .description = prompts.step_details_description, .schema_json = prompts.step_details_schema },
};

fn builtin(name: []const u8) bool {
    for (builtin_defs) |d| if (eql(d.name, name)) return true;
    return false;
}

const Flow = enum { next, halt, finished };
const Decision = enum { go, deny, wait };

/// Fails step `idx` (`reason`: why headrun ended it; null: the executor said
/// it failed) and with it the task, as `step_failed:ID`.
fn stepFailed(env: *Env, arena: Allocator, t: *store.Task, idx: usize, reason: ?[]const u8) !void {
    const s = &t.steps[idx];
    s.status = .failed;
    s.failure = reason;
    try env.store.save(arena, t);
    const data = try std.fmt.allocPrint(arena, "{{\"step_id\":{s},\"reason\":{s}}}", .{
        try jsonString(arena, s.id), if (reason) |r| try jsonString(arena, r) else "\"outcome_failed\"",
    });
    _ = try env.store.event(arena, t.id, "step_failed", data);
    try fail(env, arena, t, try std.fmt.allocPrint(arena, "step_failed:{s}", .{s.id}), data);
}

/// The earlier steps the executor is told about: the done ones.
fn ledger(arena: Allocator, t: *const store.Task, idx: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (t.steps, 0..) |s, i| {
        if (i == idx or s.status != .done) continue;
        try out.print(arena, "- {s}: {s}\n  state left: {s}\n  facts: {s}\n", .{ s.id, s.description, s.state_left, s.facts_json });
    }
    return if (out.items.len == 0) "(none)" else out.items;
}

/// A step being run: its server and tools, the executor's messages, and the
/// assistant turn being answered with its results so far.
const Cx = struct {
    env: *Env,
    arena: Allocator,
    t: *store.Task,
    idx: usize,
    server: tools.Server,
    tool_list: []const tools.Tool,
    defs: []const model.ToolDef,
    msgs: std.ArrayList(model.Message) = .empty,
    turn: usize = 0,
    results: std.ArrayList(model.Block) = .empty,
    /// Waiting calls whose real arguments were not found in pending.json.
    lost: std.ArrayList([]const u8) = .empty,

    fn step(cx: *Cx) *store.StepRec {
        return &cx.t.steps[cx.idx];
    }

    /// Writes pending.json, then the transcript into the step, and saves the task.
    fn save(cx: *Cx) !void {
        try cx.writePending();
        cx.step().transcript_json = try transcriptJson(cx.arena, cx.msgs.items);
        try cx.env.store.save(cx.arena, cx.t);
    }

    fn lastTurn(cx: *Cx) ?usize {
        var ai: ?usize = null;
        for (cx.msgs.items, 0..) |m, i| {
            if (m.role == .assistant) ai = i;
        }
        return ai;
    }

    fn hasResult(cx: *Cx, a: usize, id: []const u8) bool {
        if (a + 1 >= cx.msgs.items.len) return false;
        for (cx.msgs.items[a + 1].content) |r| {
            if (r == .tool_result and eql(r.tool_result.id, id)) return true;
        }
        return false;
    }

    fn recorded(cx: *Cx, call_id: []const u8) ?usize {
        for (cx.t.observations, 0..) |o, i| {
            if (o.plan_version == cx.t.plan_version and eql(o.step_id, cx.step().id) and eql(o.call_id, call_id)) return i;
        }
        return null;
    }

    /// Whether a call id is taken: by a call earlier in `turn` or in the
    /// step's transcript, or by an observation or a request of a step with
    /// this step's id (in any plan).
    fn idTaken(cx: *Cx, id: []const u8, turn: []const model.Block) bool {
        for (turn) |b| {
            if (b == .tool_use and eql(b.tool_use.id, id)) return true;
        }
        for (cx.msgs.items) |m| for (m.content) |b| {
            if (b == .tool_use and eql(b.tool_use.id, id)) return true;
        };
        const sid = cx.step().id;
        for (cx.t.observations) |o| {
            if (eql(o.step_id, sid) and eql(o.call_id, id)) return true;
        }
        for (cx.t.human) |r| {
            if (eql(r.step_id, sid) and eql(r.call_id, id)) return true;
        }
        return false;
    }

    /// A model's call ids are not trusted to be unique: an empty one, or one
    /// taken already, is replaced (before anything is recorded under it), so
    /// that no call is answered from another call's record.
    fn uniqueIds(cx: *Cx, turn: []model.Block) !void {
        for (turn, 0..) |*b, i| {
            if (b.* != .tool_use) continue;
            if (b.tool_use.id.len > 0 and !cx.idTaken(b.tool_use.id, turn[0..i])) continue;
            var n: usize = i + 1;
            while (true) : (n += 1) {
                const fresh = try std.fmt.allocPrint(cx.arena, "hr_{d}_{d}", .{ cx.msgs.items.len, n });
                if (!cx.idTaken(fresh, turn[0..i])) {
                    b.tool_use.id = fresh;
                    break;
                }
            }
        }
    }

    fn isLost(cx: *Cx, id: []const u8) bool {
        for (cx.lost.items) |x| if (eql(x, id)) return true;
        return false;
    }

    /// pending.json: the real arguments of the last turn's calls that have
    /// no result and were not sent yet (an act's entry goes with its
    /// in_flight record). Removed when there are none.
    fn writePending(cx: *Cx) !void {
        const a = cx.arena;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"step_id\":");
        try jv.writeString(&out, a, cx.step().id);
        try out.print(a, ",\"plan_version\":{d},\"calls\":{{", .{cx.t.plan_version});
        var n: usize = 0;
        if (cx.lastTurn()) |ai| for (cx.msgs.items[ai].content) |b| {
            if (b != .tool_use) continue;
            const u = b.tool_use;
            if (cx.hasResult(ai, u.id) or cx.recorded(u.id) != null or cx.isLost(u.id)) continue;
            if (n != 0) try out.append(a, ',');
            n += 1;
            try jv.writeString(&out, a, u.id);
            try out.append(a, ':');
            try jv.writeString(&out, a, u.input_json);
        };
        try out.appendSlice(a, "}}");
        if (n == 0) cx.env.store.dropPending(cx.t.id) else try cx.env.store.putPending(a, cx.t.id, out.items);
    }

    /// After a load: the waiting calls of the last turn get their real
    /// arguments back from pending.json (same step and plan version); a
    /// call with none is marked lost.
    fn restorePending(cx: *Cx) !void {
        const ai = cx.lastTurn() orelse return;
        const a = cx.arena;
        const v: ?jv.Value = if (cx.env.store.getPending(a, cx.t.id)) |b| jv.parse(a, b) else null;
        const same = eql(jv.str(jv.get(v, "step_id")) orelse "", cx.step().id) and
            (jv.int(jv.get(v, "plan_version")) orelse -1) == cx.t.plan_version;
        const calls = if (same) jv.get(v, "calls") else null;
        const content = try a.dupe(model.Block, cx.msgs.items[ai].content);
        for (content) |*b| {
            if (b.* != .tool_use or cx.hasResult(ai, b.tool_use.id)) continue;
            if (jv.str(jv.get(calls, b.tool_use.id))) |input| {
                b.tool_use.input_json = input;
            } else try cx.lost.append(a, b.tool_use.id);
        }
        cx.msgs.items[ai].content = content;
    }

    fn event(cx: *Cx, kind: []const u8, data: []const u8) !void {
        _ = try cx.env.store.event(cx.arena, cx.t.id, kind, data);
    }

    fn js(cx: *Cx, s: []const u8) ![]const u8 {
        return jsonString(cx.arena, s);
    }

    fn obsEvent(cx: *Cx, kind: []const u8, oi: usize) !void {
        const o = cx.t.observations[oi];
        try cx.event(kind, try std.fmt.allocPrint(cx.arena, "{{\"obs\":{s},\"step_id\":{s},\"call_id\":{s},\"tool\":{s},\"args\":{s},\"status\":\"{s}\"}}", .{
            try cx.js(o.id), try cx.js(o.step_id), try cx.js(o.call_id), try cx.js(o.tool), o.args_redacted_json, @tagName(o.status),
        }));
    }

    /// Adds a tool result to the turn's answer and saves.
    fn addResult(cx: *Cx, id: []const u8, text: []const u8, images: []const []const u8, is_error: bool) !void {
        try cx.results.append(cx.arena, .{ .tool_result = .{ .id = id, .text = text, .images = images, .is_error = is_error } });
        const content = try cx.arena.dupe(model.Block, cx.results.items);
        const at = cx.turn + 1;
        if (at == cx.msgs.items.len) {
            try cx.msgs.append(cx.arena, .{ .role = .user, .content = content });
        } else cx.msgs.items[at].content = content;
        try cx.save();
    }

    fn refuse(cx: *Cx, id: []const u8, text: []const u8) !Flow {
        try cx.addResult(id, text, &.{}, true);
        return .next;
    }

    fn tagged(cx: *Cx, oi: usize) ![]const u8 {
        const o = cx.t.observations[oi];
        return std.fmt.allocPrint(cx.arena, "[{s}]\n{s}", .{ o.id, o.text });
    }

    fn addObs(cx: *Cx, u: model.ToolUse, args: Args, status: store.ObsStatus) !usize {
        const t = cx.t;
        const o: store.Obs = .{
            .id = try std.fmt.allocPrint(cx.arena, "obs-{d}", .{t.observations.len + 1}),
            .step_id = cx.step().id,
            .tool = u.name,
            .args_redacted_json = args.redacted,
            .args_sha256 = args.sha,
            .text = "",
            .status = status,
            .call_id = u.id,
            .plan_version = t.plan_version,
        };
        t.observations = try std.mem.concat(cx.arena, store.Obs, &.{ t.observations, &.{o} });
        return t.observations.len - 1;
    }

    fn addRequest(cx: *Cx, r: store.Request) ![]const u8 {
        return newRequest(cx.arena, cx.t, r);
    }

    /// The text, pictures (stored as artifacts) and frames of a call's answer.
    fn record(cx: *Cx, oi: usize, r: tools.CallResult) ![]const []const u8 {
        const o = &cx.t.observations[oi];
        o.text = try capText(cx.arena, r.text);
        var hashes: std.ArrayList([64]u8) = .empty;
        var pngs: std.ArrayList([]const u8) = .empty;
        for (r.images) |img| {
            try hashes.append(cx.arena, try cx.env.store.putArtifact(cx.t.id, img.png));
            try pngs.append(cx.arena, img.png);
        }
        o.artifacts = hashes.items;
        const f = parseFrames(o.text);
        if (f.before) |b| o.frame_before = b;
        if (f.after) |x| o.frame_after = x;
        return pngs.items;
    }

    /// Answers every call of the last assistant turn that has no result yet,
    /// in order. `halt`: the task waits (or ended); `finished`: the step ended.
    fn settleTurn(cx: *Cx) !Flow {
        var ai: ?usize = null;
        for (cx.msgs.items, 0..) |m, i| {
            if (m.role == .assistant) ai = i;
        }
        const a = ai orelse return .next;
        cx.turn = a;
        cx.results = .empty;
        if (a + 1 < cx.msgs.items.len) for (cx.msgs.items[a + 1].content) |b| {
            if (b == .tool_result) try cx.results.append(cx.arena, b);
        };
        const calls = cx.msgs.items[a].content;
        for (calls) |b| {
            if (b != .tool_use) continue;
            var done = false;
            for (cx.results.items) |r| {
                if (eql(r.tool_result.id, b.tool_use.id)) done = true;
            }
            if (done) continue;
            const f = try cx.handleCall(b.tool_use);
            if (f != .next) return f;
        }
        return .next;
    }

    /// Answers every call of the turn still without a result as not run
    /// (the step has ended), without saving.
    fn closeTurn(cx: *Cx) !void {
        for (cx.msgs.items[cx.turn].content) |b| {
            if (b != .tool_use) continue;
            var done = false;
            for (cx.results.items) |r| {
                if (eql(r.tool_result.id, b.tool_use.id)) done = true;
            }
            if (!done) try cx.results.append(cx.arena, .{ .tool_result = .{ .id = b.tool_use.id, .text = "not run: the step has ended", .images = &.{}, .is_error = true } });
        }
        const content = try cx.arena.dupe(model.Block, cx.results.items);
        const at = cx.turn + 1;
        if (at == cx.msgs.items.len) {
            try cx.msgs.append(cx.arena, .{ .role = .user, .content = content });
        } else cx.msgs.items[at].content = content;
    }

    fn handleCall(cx: *Cx, u: model.ToolUse) !Flow {
        // a call already recorded is never sent again
        if (cx.recorded(u.id)) |i| return cx.fromRecord(u, i);
        if (cx.isLost(u.id)) {
            // an answer given for it covers nothing now
            for (cx.t.human) |*r| {
                if (r.kind == .approval and r.open and eql(r.step_id, cx.step().id) and eql(r.call_id, u.id)) r.open = false;
            }
            return cx.refuse(u.id, "its arguments were not kept; call again");
        }
        if (eql(u.name, "finish_step")) return cx.finishStep(u);
        if (eql(u.name, "ask_person")) return cx.askPerson(u);
        if (eql(u.name, "step_details")) return cx.stepDetails(u);
        var tool: ?tools.Tool = null;
        for (cx.tool_list) |tl| {
            if (eql(tl.name, u.name)) tool = tl;
        }
        const tl = tool orelse return cx.refuse(u.id, try std.fmt.allocPrint(cx.arena, "no such tool: {s}", .{u.name}));
        const args = (try readArgs(cx.arena, u.input_json)) orelse return cx.refuse(u.id, "the arguments must be one JSON object, each key once");
        if ((!tl.read and !cx.t.approve_tools) or args.irreversible) switch (try cx.approval(u, args)) {
            .go => {},
            .deny => return cx.denied(u, args),
            .wait => return .halt,
        };
        return if (tl.read) cx.readCall(u, args) else cx.actCall(u, args);
    }

    fn fromRecord(cx: *Cx, u: model.ToolUse, oi: usize) !Flow {
        const o = &cx.t.observations[oi];
        if (o.status == .in_flight or o.status == .uncertain)
            return cx.uncertain(u, oi, "sent; no answer was recorded before the runner stopped");
        const text = switch (o.status) {
            .denied => try std.fmt.allocPrint(cx.arena, "[{s}] {s}", .{ o.id, prompts.not_allowed }),
            else => try cx.tagged(oi),
        };
        try cx.addResult(u.id, text, &.{}, o.status != .read and o.status != .done);
        return .next;
    }

    fn waitForPerson(cx: *Cx) !void {
        if (cx.t.state != .awaiting_input) {
            cx.t.state = .awaiting_input;
            try cx.save();
        }
    }

    /// Whether the call may run: the newest approval request for this call,
    /// answered for the same tool, arguments and plan version. An answer
    /// for anything else is closed and a new request opens.
    fn approval(cx: *Cx, u: model.ToolUse, args: Args) !Decision {
        const t = cx.t;
        const sid = cx.step().id;
        var found: ?usize = null;
        for (t.human, 0..) |r, i| {
            if (r.kind == .approval and eql(r.step_id, sid) and eql(r.call_id, u.id)) found = i;
        }
        var replaces: ?[]const u8 = null;
        if (found) |i| {
            const r = &t.human[i];
            if (r.answer) |ans| {
                r.open = false;
                if (eql(r.tool, u.name) and std.mem.eql(u8, &r.args_sha256, &args.sha) and r.plan_version == t.plan_version)
                    return if (ans == .approve) .go else .deny;
                replaces = r.id;
            } else if (r.open) {
                try cx.waitForPerson();
                return .wait;
            }
        }
        const id = try cx.addRequest(.{
            .id = "",
            .kind = .approval,
            .step_id = sid,
            .call_id = u.id,
            .tool = u.name,
            .args_redacted_json = args.redacted,
            .args_sha256 = args.sha,
            .frame = args.frame,
            .plan_version = t.plan_version,
        });
        t.state = .awaiting_input;
        try cx.save();
        try cx.event("approval_asked", try std.fmt.allocPrint(cx.arena, "{{\"request\":{s},\"step_id\":{s},\"call_id\":{s},\"tool\":{s},\"args\":{s},\"replaces\":{s}}}", .{
            try cx.js(id), try cx.js(sid), try cx.js(u.id), try cx.js(u.name), args.redacted, if (replaces) |x| try cx.js(x) else "null",
        }));
        return .wait;
    }

    fn denied(cx: *Cx, u: model.ToolUse, args: Args) !Flow {
        const oi = try cx.addObs(u, args, .denied);
        cx.t.observations[oi].text = prompts.not_allowed;
        try cx.addResult(u.id, try std.fmt.allocPrint(cx.arena, "[{s}] {s}", .{ cx.t.observations[oi].id, prompts.not_allowed }), &.{}, true);
        try cx.obsEvent("act_denied", oi);
        return .next;
    }

    fn readCall(cx: *Cx, u: model.ToolUse, args: Args) !Flow {
        const oi = try cx.addObs(u, args, .read);
        const r = cx.server.call(cx.arena, u.name, u.input_json, call_timeout_ms) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const o = &cx.t.observations[oi];
            o.status = .failed;
            o.text = try std.fmt.allocPrint(cx.arena, "the tool server did not answer ({s})", .{@errorName(e)});
            try cx.addResult(u.id, try cx.tagged(oi), &.{}, true);
            try cx.obsEvent("read", oi);
            return .next;
        };
        const pngs = try cx.record(oi, r);
        if (r.is_error) cx.t.observations[oi].status = .failed;
        try cx.addResult(u.id, try cx.tagged(oi), pngs, r.is_error);
        try cx.obsEvent("read", oi);
        return .next;
    }

    /// An act: recorded `in_flight` and saved before it is sent; then done or
    /// failed, or uncertain when it was sent and no answer came.
    fn actCall(cx: *Cx, u: model.ToolUse, args: Args) !Flow {
        const oi = try cx.addObs(u, args, .in_flight);
        if (args.frame.len > 0) cx.t.observations[oi].frame_before = args.frame;
        try cx.save();
        try cx.obsEvent("act_sent", oi);
        const r = cx.server.call(cx.arena, u.name, u.input_json, call_timeout_ms) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotSent => {
                const o = &cx.t.observations[oi];
                o.status = .failed;
                o.text = "not sent: the tool server cannot be reached";
                try cx.addResult(u.id, try cx.tagged(oi), &.{}, true);
                try cx.obsEvent("act_failed", oi);
                return .next;
            },
            error.Transport, error.Timeout => return cx.uncertain(u, oi, try std.fmt.allocPrint(cx.arena, "sent; no answer came ({s})", .{@errorName(e)})),
        };
        const pngs = try cx.record(oi, r);
        cx.t.observations[oi].status = if (r.is_error) .failed else .done;
        try cx.addResult(u.id, try cx.tagged(oi), pngs, r.is_error);
        try cx.obsEvent(if (r.is_error) "act_failed" else "act_done", oi);
        return .next;
    }

    /// The act may or may not have taken effect: the step stops, and the
    /// person is asked what happened. The call is never sent again.
    fn uncertain(cx: *Cx, u: model.ToolUse, oi: usize, why: []const u8) !Flow {
        const t = cx.t;
        const o = &t.observations[oi];
        o.status = .uncertain;
        if (o.text.len == 0) o.text = why;
        const obs_id = o.id;
        const redacted = o.args_redacted_json;
        cx.step().status = .interrupted;
        var req: ?[]const u8 = null;
        for (t.human) |r| {
            if (r.kind == .recovery and r.open and eql(r.step_id, cx.step().id) and eql(r.call_id, u.id)) req = r.id;
        }
        if (req == null) req = try cx.addRequest(.{
            .id = "",
            .kind = .recovery,
            .step_id = cx.step().id,
            .call_id = u.id,
            .tool = u.name,
            .args_redacted_json = redacted,
            .args_sha256 = o.args_sha256,
            .frame = o.frame_before orelse "",
            .plan_version = t.plan_version,
            .text = try std.fmt.allocPrint(cx.arena, "{s} ({s}) was sent and no answer came: it may or may not have taken effect. Say what happened on the target.", .{ obs_id, u.name }),
        });
        t.state = .awaiting_input;
        try cx.addResult(u.id, try std.fmt.allocPrint(cx.arena, "[{s}] This call was sent and no answer came: it may or may not have taken effect. It is not sent again.", .{obs_id}), &.{}, true);
        try cx.event("act_uncertain", try std.fmt.allocPrint(cx.arena, "{{\"obs\":{s},\"step_id\":{s},\"call_id\":{s},\"tool\":{s},\"args\":{s},\"request\":{s}}}", .{
            try cx.js(obs_id), try cx.js(cx.step().id), try cx.js(u.id), try cx.js(u.name), redacted, try cx.js(req.?),
        }));
        return .halt;
    }

    fn citable(cx: *Cx, id: []const u8) bool {
        for (cx.t.observations) |o| {
            if (eql(o.id, id)) return !o.history;
        }
        return false;
    }

    fn finishStep(cx: *Cx, u: model.ToolUse) !Flow {
        const a = cx.arena;
        const v = jv.parse(a, if (std.mem.trim(u8, u.input_json, " \t\r\n").len == 0) "{}" else u.input_json) orelse
            return cx.refuse(u.id, "finish_step takes one JSON object");
        var problems: std.ArrayList(u8) = .empty;
        const outcome = jv.str(jv.get(v, "outcome")) orelse "";
        const done = eql(outcome, "done");
        if (!done and !eql(outcome, "failed")) try problems.appendSlice(a, "outcome must be \"done\" or \"failed\".\n");
        const state = jv.str(jv.get(v, "state"));
        if (state == null) try problems.appendSlice(a, "state must be a string.\n");
        var facts_json: []const u8 = "[]";
        if (jv.get(v, "facts")) |fv| {
            if (jv.arr(fv)) |items| {
                for (items, 1..) |f, n| {
                    if (jv.str(jv.get(f, "text")) == null) try problems.print(a, "fact {d}: text must be a string.\n", .{n});
                    const ev = jv.arr(jv.get(f, "evidence")) orelse {
                        try problems.print(a, "fact {d}: evidence must be an array of observation ids.\n", .{n});
                        continue;
                    };
                    for (ev) |e| {
                        const id = jv.str(e) orelse {
                            try problems.print(a, "fact {d}: evidence must be an array of observation ids.\n", .{n});
                            continue;
                        };
                        if (!cx.citable(id)) try problems.print(a, "fact {d}: {s} cannot be cited: there is no such observation, or it came from step_details.\n", .{ n, id });
                    }
                }
                var out: std.ArrayList(u8) = .empty;
                try jv.writeCanonical(&out, a, fv);
                facts_json = out.items;
            } else try problems.appendSlice(a, "facts must be an array.\n");
        }
        if (problems.items.len > 0) return cx.refuse(u.id, problems.items);
        const s = cx.step();
        s.state_left = state.?;
        s.facts_json = facts_json;
        if (done) s.status = .done;
        try cx.results.append(a, .{ .tool_result = .{ .id = u.id, .text = "step finished", .images = &.{}, .is_error = false } });
        try cx.closeTurn();
        try cx.save();
        if (done) {
            try cx.event("step_done", try std.fmt.allocPrint(a, "{{\"step_id\":{s}}}", .{try cx.js(s.id)}));
        } else {
            try stepFailed(cx.env, a, cx.t, cx.idx, null);
        }
        return .finished;
    }

    fn askPerson(cx: *Cx, u: model.ToolUse) !Flow {
        const a = cx.arena;
        const v = jv.parse(a, if (std.mem.trim(u8, u.input_json, " \t\r\n").len == 0) "{}" else u.input_json);
        const q = jv.str(jv.get(v, "question")) orelse "";
        if (std.mem.trim(u8, q, " \t\r\n").len == 0) return cx.refuse(u.id, "question must be a non-empty string");
        const t = cx.t;
        const sid = cx.step().id;
        var found: ?usize = null;
        for (t.human, 0..) |r, i| {
            if (r.kind == .question and eql(r.step_id, sid) and eql(r.call_id, u.id)) found = i;
        }
        if (found) |i| {
            const r = &t.human[i];
            if (r.answer) |ans| {
                r.open = false;
                const said = switch (ans) {
                    .text => r.answer_text orelse "",
                    .approve => "yes",
                    .deny => "no",
                };
                try cx.addResult(u.id, try std.fmt.allocPrint(a, "The person answered: {s}", .{said}), &.{}, false);
                return .next;
            }
            if (r.open) {
                try cx.waitForPerson();
                return .halt;
            }
        }
        const id = try cx.addRequest(.{ .id = "", .kind = .question, .step_id = sid, .call_id = u.id, .text = q, .plan_version = t.plan_version });
        t.state = .awaiting_input;
        try cx.save();
        try cx.event("question_asked", try std.fmt.allocPrint(a, "{{\"request\":{s},\"step_id\":{s}}}", .{ try cx.js(id), try cx.js(sid) }));
        return .halt;
    }

    /// A page of an earlier step's observations; marked history, never citable.
    fn stepDetails(cx: *Cx, u: model.ToolUse) !Flow {
        const a = cx.arena;
        const args = (try readArgs(a, u.input_json)) orelse return cx.refuse(u.id, "the arguments must be one JSON object, each key once");
        const sid = jv.str(jv.get(args.v, "step_id")) orelse return cx.refuse(u.id, "step_id must be a string");
        const page = jv.int(jv.get(args.v, "page")) orelse 1;
        var all: std.ArrayList(u8) = .empty;
        for (cx.t.observations) |o| {
            if (!eql(o.step_id, sid) or o.history) continue;
            try all.print(a, "{s} {s} {s} {s}\n{s}\n\n", .{ o.id, o.tool, @tagName(o.status), o.args_redacted_json, o.text });
        }
        if (all.items.len == 0) return cx.refuse(u.id, try std.fmt.allocPrint(a, "step {s} has no observations", .{sid}));
        var starts: std.ArrayList(usize) = .empty;
        var at: usize = 0;
        while (at < all.items.len) {
            try starts.append(a, at);
            var end = @min(at + details_page, all.items.len);
            while (end < all.items.len and end > at + 1 and (all.items[end] & 0xC0) == 0x80) end -= 1;
            at = end;
        }
        const pages = starts.items.len;
        if (page < 1 or page > pages) return cx.refuse(u.id, try std.fmt.allocPrint(a, "page must be 1 to {d}", .{pages}));
        const p: usize = @intCast(page);
        const chunk = all.items[starts.items[p - 1]..if (p < pages) starts.items[p] else all.items.len];
        const oi = try cx.addObs(u, args, .read);
        const o = &cx.t.observations[oi];
        o.history = true;
        o.text = try std.fmt.allocPrint(a, "step {s}, page {d} of {d}:\n{s}", .{ sid, p, pages, chunk });
        try cx.addResult(u.id, try cx.tagged(oi), &.{}, false);
        try cx.obsEvent("read", oi);
        return .next;
    }
};

/// At a step's start: a profile server that has died is started again,
/// once per step (a second death in the same step leaves it dead, and the
/// tool list then fails the step with tools_unavailable). Nothing is sent
/// again: the step begins as it would on a live server.
fn revive(env: *Env, arena: Allocator, t: *store.Task, idx: usize) !void {
    const rv = env.revive orelse return;
    const s = t.steps[idx];
    if (s.status != .pending) return; // never in the middle of a step
    if (env.revived) |r| if (eql(r.step_id, s.id) and r.plan_version == t.plan_version) return;
    switch (rv.func(rv.ctx, env, s.profile)) {
        .alive => {},
        .restarted => {
            // s.id lives in the task's arena, as long as this run
            env.revived = .{ .step_id = s.id, .plan_version = t.plan_version };
            _ = try env.store.event(arena, t.id, "server_restarted", try std.fmt.allocPrint(arena, "{{\"profile\":{s}}}", .{try jsonString(arena, s.profile)}));
        },
        .failed => {
            _ = try env.store.event(arena, t.id, "server_restart_failed", try std.fmt.allocPrint(arena, "{{\"profile\":{s}}}", .{try jsonString(arena, s.profile)}));
            try stepFailed(env, arena, t, idx, "tools_unavailable");
        },
    }
}

/// The step's server and tools; null when it has none (the step and the
/// task have failed then).
fn openCx(env: *Env, arena: Allocator, t: *store.Task, idx: usize) !?Cx {
    const profile = t.steps[idx].profile;
    try revive(env, arena, t, idx);
    if (t.state == .failed) return null;
    const server: ?tools.Server = if (eql(profile, "desktop")) env.servers.desktop else if (eql(profile, "terminal")) env.servers.terminal else null;
    const srv = server orelse {
        try stepFailed(env, arena, t, idx, "no_tool_server");
        return null;
    };
    const list = srv.list(arena, list_timeout_ms) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try stepFailed(env, arena, t, idx, "tools_unavailable");
        return null;
    };
    var defs: std.ArrayList(model.ToolDef) = .empty;
    for (list) |tl| {
        if (builtin(tl.name)) continue;
        try defs.append(arena, .{ .name = tl.name, .description = tl.description, .schema_json = tl.schema_json });
    }
    try defs.appendSlice(arena, &builtin_defs);
    return .{ .env = env, .arena = arena, .t = t, .idx = idx, .server = srv, .tool_list = list, .defs = defs.items };
}

fn depsDone(t: *const store.Task, s: store.StepRec) bool {
    for (s.depends_on) |d| {
        for (t.steps) |o| {
            if (eql(o.id, d) and o.status != .done) return false;
        }
    }
    return true;
}

/// The step to run: one already running, else the first pending one (in
/// dependency order) whose dependencies are all done. Done steps are never
/// run again and never block.
fn nextStep(arena: Allocator, t: *const store.Task) !?usize {
    const ps = try arena.alloc(plan_mod.Step, t.steps.len);
    for (t.steps, ps) |s, *p| p.* = .{ .id = s.id, .description = s.description, .profile = s.profile, .depends_on = s.depends_on };
    const ord = plan_mod.order(arena, .{ .requirements = &.{}, .steps = ps }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cycle => blk: {
            const ids = try arena.alloc(usize, t.steps.len);
            for (ids, 0..) |*x, i| x.* = i;
            break :blk ids;
        },
    };
    for (ord) |i| if (t.steps[i].status == .running) return i;
    for (ord) |i| if (t.steps[i].status == .pending and depsDone(t, t.steps[i])) return i;
    return null;
}

/// Runs the steps until all are done (the task stays `running`), one fails
/// (`failed`, `step_failed:ID`), a person is needed (`awaiting_input`), a
/// pause or stop is written (`paused`, `stopped`), or a budget runs out
/// (`failed`: `step_budget_exhausted`, `request_budget_exhausted`).
pub fn runSteps(env: *Env, arena: Allocator, t: *store.Task) !void {
    const prev = env.counting;
    env.counting = .{ .t = t, .arena = arena };
    defer env.counting = prev;
    while (t.state == .running) {
        const idx = (try nextStep(arena, t)) orelse {
            for (t.steps) |s| if (s.status != .done) return fail(env, arena, t, "no_runnable_step", "null");
            return;
        };
        try runStep(env, arena, t, idx);
    }
}

fn runStep(env: *Env, arena: Allocator, t: *store.Task, idx: usize) !void {
    if (t.steps[idx].status == .pending and t.steps_started >= t.limits.max_steps)
        return fail(env, arena, t, "step_budget_exhausted", "null");
    var cx = (try openCx(env, arena, t, idx)) orelse return;
    const step = cx.step();
    if (step.status == .pending) {
        t.steps_started += 1;
        step.status = .running;
        step.turns = 0;
        step.failure = null;
        step.plan_version = t.plan_version;
        var first = try prompts.executorUser(arena, t.request, t.requirements_json orelse "[]", try ledger(arena, t, idx), step.id, step.description);
        if (env.desk) |d| if (eql(step.profile, "desktop")) {
            first = try std.fmt.allocPrint(arena, "{s}\n\nThe desktop's name (the `desk` argument of its tools): {s}", .{ first, d });
        };
        try cx.msgs.append(arena, .{ .role = .user, .content = try arena.dupe(model.Block, &.{.{ .text = first }}) });
        try cx.save();
        try cx.event("step_started", try std.fmt.allocPrint(arena, "{{\"step_id\":{s},\"started\":{d}}}", .{ try cx.js(step.id), t.steps_started }));
    } else {
        cx.msgs = try loadTranscript(env, arena, t, step.transcript_json);
        try cx.restorePending();
        if (try cx.settleTurn() != .next) return;
    }
    while (true) {
        if (try controlled(env, arena, t)) return;
        if (step.turns >= t.limits.max_turns) return stepFailed(env, arena, t, idx, "turn_budget_exhausted");
        const rep = env.executor.send(arena, .{
            .system = prompts.executor_system,
            .messages = try arena.dupe(model.Message, cx.msgs.items),
            .tools = cx.defs,
            .max_tokens = env.executor_max_tokens,
        }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // the step stays running: resume goes on from its transcript
            if (e == error.Unavailable) return unavailable(env, arena, t);
            const why = if (e == error.BudgetSpent) "request_budget_exhausted" else try std.fmt.allocPrint(arena, "model_error: {s}", .{@errorName(e)});
            step.status = .failed;
            step.failure = why;
            return fail(env, arena, t, why, "null");
        };
        step.turns += 1;
        var content: std.ArrayList(model.Block) = .empty;
        var calls = false;
        for (rep.content) |b| switch (b) {
            .text => |s| if (s.len > 0) try content.append(arena, b),
            .tool_use => {
                calls = true;
                try content.append(arena, b);
            },
            else => {},
        };
        if (content.items.len == 0) try content.append(arena, .{ .text = "(no answer)" });
        try cx.uniqueIds(content.items);
        try cx.msgs.append(arena, .{ .role = .assistant, .content = content.items });
        if (!calls) {
            try cx.msgs.append(arena, .{ .role = .user, .content = try arena.dupe(model.Block, &.{.{ .text = prompts.finish_reminder }}) });
            try cx.save();
            continue;
        }
        try cx.save();
        if (try cx.settleTurn() != .next) return;
    }
}

/// Settles the call an answered approval request is for: it runs only when
/// the transcript's pending call has the same tool, the same SHA-256 of its
/// canonical arguments and the same plan version (else a new request
/// opens); a deny answers "the person did not allow this". The rest of that
/// turn's calls are then answered in order. NotAnswered: no approval request
/// has an answer; NotPending: the task is not awaiting, paused or running,
/// or the call is not waiting in a running step.
pub fn applyApproval(env: *Env, arena: Allocator, t: *store.Task) !void {
    switch (t.state) {
        .awaiting_input, .paused, .running => {},
        else => return error.NotPending,
    }
    const prev = env.counting;
    env.counting = .{ .t = t, .arena = arena };
    defer env.counting = prev;
    var ri: ?usize = null;
    for (t.human, 0..) |r, i| {
        if (r.kind == .approval and r.answer != null) ri = i;
    }
    const r = t.human[ri orelse return error.NotAnswered];
    var idx: ?usize = null;
    for (t.steps, 0..) |s, i| {
        if (s.status == .running and eql(s.id, r.step_id)) idx = i;
    }
    const i = idx orelse return error.NotPending;
    const msgs = try loadTranscript(env, arena, t, t.steps[i].transcript_json);
    const pending = pendingCall(msgs.items) orelse return error.NotPending;
    if (!eql(pending.id, r.call_id)) return error.NotPending;
    var cx = (try openCx(env, arena, t, i)) orelse return;
    cx.msgs = msgs;
    try cx.restorePending();
    if (t.state != .running) t.state = .running;
    _ = try cx.settleTurn();
}

// ---- tests ----

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    s: store.Store,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{});
        fx.arena = .init(testing.allocator);
        const home = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", fx.arena.allocator());
        fx.s = .{ .io = testing.io, .gpa = testing.allocator, .home = home, .now_s = 1_000_000_000 };
    }
    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.tmp.cleanup();
    }
    fn a(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }
};

fn say(a: Allocator, s: []const u8) model.Reply {
    const blocks = a.dupe(model.Block, &.{.{ .text = s }}) catch @panic("oom");
    return .{ .content = blocks, .stop = .end, .input_tokens = 1, .output_tokens = 1 };
}

const desk_tools = [_]tools.Tool{.{ .name = "look", .description = "Takes a picture", .schema_json = "{}", .read = true }};

const plan_a =
    \\{"requirements":[{"id":"r1","text":"x"}],"steps":[
    \\{"id":"s1","description":"open","profile":"desktop"},
    \\{"id":"s2","description":"save","profile":"desktop","depends_on":["s1"]}]}
;
const plan_b =
    \\Plan:
    \\```json
    \\{"requirements":[{"id":"r1","text":"x"}],"steps":[
    \\{"id":"s1","description":"open","profile":"desktop"},
    \\{"id":"s2","description":"save as pdf","profile":"desktop","depends_on":["s1"]}]}
    \\```
;

fn newTask(fx: *Fx, state: store.State) !store.Task {
    var t: store.Task = .{ .id = "t1", .request = "make it", .target = "lab", .state = .planning };
    try fx.s.create(fx.a(), &t);
    if (state != .planning) {
        t.state = state;
        try fx.s.save(fx.a(), &t);
    }
    return t;
}

test "two_bad_plans_then_a_good_one_runs" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var model_s = model.Scripted.init(testing.allocator, &.{ say(fx.a(), "no plan"), say(fx.a(), "{\"requirements\":[],\"steps\":[]}"), say(fx.a(), plan_a) });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = model_s.client(), .executor = model_s.client(), .servers = .{ .desktop = desk.server() } };
    var t = try newTask(&fx, .planning);
    try plan(&env, fx.a(), &t, null);
    try testing.expectEqual(store.State.running, t.state);
    try testing.expectEqual(@as(u32, 2), t.plan_corrections);
    try testing.expectEqual(@as(u32, 1), t.plan_version);
    try testing.expectEqual(@as(usize, 2), t.steps.len);
    try testing.expectEqual(store.StepStatus.pending, t.steps[1].status);
    try testing.expectEqualStrings("s1", t.steps[1].depends_on[0]);
    try testing.expect(t.requirements_json != null);
    // the planner saw its own bad answer and the reasons
    try testing.expectEqual(@as(usize, 3), model_s.requests.items.len);
    const last = model_s.requests.items[2];
    try testing.expectEqual(@as(usize, 5), last.messages.len);
    try testing.expectEqualStrings("no plan", last.messages[1].content[0].text);
    try testing.expect(std.mem.indexOf(u8, last.messages[4].content[0].text, "requirement") != null);
    try testing.expect(std.mem.indexOf(u8, last.system, "look: Takes a picture") != null);
    try testing.expectEqual(@as(usize, 0), last.tools.len);
    // saved
    const disk = try fx.s.load(fx.a(), "t1");
    try testing.expectEqual(store.State.running, disk.state);
    try testing.expectEqual(@as(u32, 1), disk.plan_version);
}

test "three_bad_plans_fail_the_task_with_plan_invalid" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var model_s = model.Scripted.init(testing.allocator, &.{ say(fx.a(), "a"), say(fx.a(), "b"), say(fx.a(), "c") });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = model_s.client(), .executor = model_s.client(), .servers = .{ .desktop = desk.server() } };
    var t = try newTask(&fx, .planning);
    try plan(&env, fx.a(), &t, null);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("plan_invalid", t.failure.?);
    try testing.expectEqual(@as(usize, 3), model_s.requests.items.len);
    const disk = try fx.s.load(fx.a(), "t1");
    try testing.expectEqual(store.State.failed, disk.state);
}

test "a_model_error_fails_the_task_and_a_spent_budget_says_so" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var model_s = model.Scripted.init(testing.allocator, &.{}); // the first send is a BadReply
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = model_s.client(), .executor = model_s.client(), .servers = .{ .desktop = desk.server() } };
    var t = try newTask(&fx, .planning);
    try plan(&env, fx.a(), &t, null);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("model_error: BadReply", t.failure.?);
}

test "a_replan_keeps_done_steps_that_did_not_change" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var model_s = model.Scripted.init(testing.allocator, &.{ say(fx.a(), plan_a), say(fx.a(), plan_b) });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = model_s.client(), .executor = model_s.client(), .servers = .{ .desktop = desk.server() } };
    var t = try newTask(&fx, .planning);
    try plan(&env, fx.a(), &t, null);
    t.steps[0].status = .done;
    t.steps[0].state_left = "open";
    t.steps[1].status = .done;
    try fx.s.save(fx.a(), &t);
    try plan(&env, fx.a(), &t, "save as pdf instead");
    try testing.expectEqual(store.State.running, t.state);
    try testing.expectEqual(@as(u32, 2), t.plan_version);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expectEqualStrings("open", t.steps[0].state_left);
    try testing.expectEqual(store.StepStatus.pending, t.steps[1].status);
    const req = model_s.requests.items[1];
    try testing.expect(std.mem.indexOf(u8, req.messages[0].content[0].text, "save as pdf instead") != null);
}

// ---- steps ----

fn replyOf(a: Allocator, blocks: []const model.Block) model.Reply {
    const b = a.dupe(model.Block, blocks) catch @panic("oom");
    return .{ .content = b, .stop = .tool_use, .input_tokens = 1, .output_tokens = 1 };
}

fn use(a: Allocator, id: []const u8, name: []const u8, input: []const u8) model.Reply {
    return replyOf(a, &.{.{ .tool_use = .{ .id = id, .name = name, .input_json = input } }});
}

fn okText(text: []const u8) tools.ScriptedReply {
    return .{ .ok = .{ .text = text, .images = &.{}, .is_error = false } };
}

const pic_a: []const u8 = "\x89PNG picture A";
const pic_list = [_]tools.Image{.{ .png = pic_a }};

fn okPic(text: []const u8) tools.ScriptedReply {
    return .{ .ok = .{ .text = text, .images = &pic_list, .is_error = false } };
}

const act_tools = [_]tools.Tool{
    .{ .name = "desk_look", .description = "Takes a picture", .schema_json = "{\"type\":\"object\"}", .read = true },
    .{ .name = "desk_click", .description = "Clicks", .schema_json = "{\"type\":\"object\"}", .read = false },
    .{ .name = "desk_type", .description = "Types", .schema_json = "{\"type\":\"object\"}", .read = false },
    .{ .name = "desk_key", .description = "Presses keys", .schema_json = "{\"type\":\"object\"}", .read = false },
};

const one_step = [_]store.StepRec{.{ .id = "s1", .description = "type the name", .profile = "desktop" }};

/// A task `id` in `running` with `steps` as plan version 1.
fn runningTask(fx: *Fx, id: []const u8, steps: []const store.StepRec, approve_tools: bool) !store.Task {
    var t: store.Task = .{ .id = id, .request = "make it", .target = "lab", .state = .planning, .approve_tools = approve_tools };
    try fx.s.create(fx.a(), &t);
    t.steps = try fx.a().dupe(store.StepRec, steps);
    t.plan_version = 1;
    t.requirements_json = "[{\"id\":\"r1\",\"text\":\"the name is typed\"}]";
    t.state = .running;
    try fx.s.save(fx.a(), &t);
    return t;
}

fn envFor(fx: *Fx, m: *model.Scripted, desk: *tools.Scripted) Env {
    return .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = m.client(), .executor = m.client(), .servers = .{ .desktop = desk.server() } };
}

fn fileHas(fx: *Fx, id: []const u8, name: []const u8, needle: []const u8) !bool {
    const p = try std.fs.path.join(fx.a(), &.{ fx.s.home, "tasks", id, name });
    const text = try Io.Dir.cwd().readFileAlloc(testing.io, p, fx.a(), .limited(64 << 20));
    return std.mem.indexOf(u8, text, needle) != null;
}

fn lastResult(req: model.Request) model.ToolResult {
    const m = req.messages[req.messages.len - 1];
    return m.content[m.content.len - 1].tool_result;
}

test "a_step_reads_then_acts_with_approval_then_finishes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c2", "desk_type", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"name\",\"text\":\"hunter22\"}"),
        use(a, "c3", "finish_step", "{\"outcome\":\"done\",\"state\":\"the name is typed\",\"facts\":[{\"text\":\"typed\",\"evidence\":[\"obs-2\"]}]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{
        okPic("frame: F1"),
        okText("frames: before F1 (png sha256 aa) after F2 (png sha256 bb)\ntyped 8 characters"),
    });
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);

    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 1), t.observations.len);
    try testing.expectEqual(store.ObsStatus.read, t.observations[0].status);
    try testing.expectEqual(@as(usize, 1), t.observations[0].artifacts.len);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    const r = t.human[0];
    try testing.expectEqual(store.RequestKind.approval, r.kind);
    try testing.expect(r.open and r.answer == null);
    try testing.expectEqualStrings("c2", r.call_id);
    try testing.expectEqualStrings("s1", r.step_id);
    try testing.expectEqualStrings("desk_type", r.tool);
    try testing.expectEqualStrings("F1", r.frame);
    try testing.expectEqual(@as(u32, 1), r.plan_version);
    try testing.expect(std.mem.indexOf(u8, r.args_redacted_json, "\"text\":{\"length\":8}") != null);
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(jv.canonical(a, "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"name\",\"text\":\"hunter22\"}").?, &d, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(d, .lower), &r.args_sha256);
    // the waiting call's real arguments are kept aside, not in task.json
    try testing.expect(!try fileHas(&fx, "t1", "task.json", "hunter22"));
    try testing.expect(!try fileHas(&fx, "t1", "events.jsonl", "hunter22"));
    try testing.expect(try fileHas(&fx, "t1", "pending.json", "hunter22"));
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"approval_asked\""));
    // the executor has the server's tools and its own
    const names = model_s.requests.items[0].tools;
    var seen: usize = 0;
    for (names) |td| for ([_][]const u8{ "desk_look", "finish_step", "ask_person", "step_details" }) |n| {
        if (std.mem.eql(u8, td.name, n)) seen += 1;
    };
    try testing.expectEqual(@as(usize, 4), seen);

    // the person approves; resume applies it: the act runs once
    t.human[0].answer = .approve;
    try fx.s.save(a, &t);
    var t2 = try fx.s.load(a, "t1");
    try applyApproval(&env, a, &t2);
    try testing.expectEqual(store.State.running, t2.state);
    try testing.expectEqual(@as(usize, 2), desk.calls.items.len);
    try testing.expectEqualStrings("desk_type", desk.calls.items[1].name);
    try testing.expect(std.mem.indexOf(u8, desk.calls.items[1].args_json, "hunter22") != null);
    const o2 = t2.observations[1];
    try testing.expectEqual(store.ObsStatus.done, o2.status);
    try testing.expectEqualStrings("c2", o2.call_id);
    try testing.expectEqualStrings("F1", o2.frame_before.?);
    try testing.expectEqualStrings("F2", o2.frame_after.?);
    try testing.expect(!t2.human[0].open);

    try runSteps(&env, a, &t2);
    try testing.expectEqual(store.State.running, t2.state);
    try testing.expectEqual(store.StepStatus.done, t2.steps[0].status);
    try testing.expectEqualStrings("the name is typed", t2.steps[0].state_left);
    try testing.expect(std.mem.indexOf(u8, t2.steps[0].facts_json, "obs-2") != null);
    try testing.expectEqual(@as(usize, 2), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 3), model_s.requests.items.len);
    // the picture of the look came back from the store, and the act's result is there
    const last = model_s.requests.items[2];
    try testing.expectEqual(@as(usize, 5), last.messages.len);
    const look_res = last.messages[2].content[0].tool_result;
    try testing.expectEqualStrings(pic_a, look_res.images[0]);
    try testing.expect(std.mem.startsWith(u8, lastResult(last).text, "[obs-2]"));
    try testing.expect(!try fileHas(&fx, "t1", "task.json", "hunter22"));
    try testing.expect(!try fileHas(&fx, "t1", "events.jsonl", "hunter22"));
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"act_done\""));
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"step_done\""));
    try testing.expect(fx.s.getPending(a, "t1") == null);
}

test "approve_tools_runs_acts_but_irreversible_is_still_asked" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"open\"}"),
        use(a, "c2", "desk_click", "{\"desk\":\"d\",\"frame\":\"F2\",\"intent\":\"delete\",\"irreversible\":true}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("frames: before F1 (png sha256 aa) after F2 (png sha256 bb)")});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expectEqual(store.ObsStatus.done, t.observations[0].status);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    try testing.expectEqualStrings("c2", t.human[0].call_id);
    try testing.expectEqualStrings("F2", t.human[0].frame);
}

test "an_approval_does_not_cover_other_arguments" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"A\"}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("clicked")});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    const sha_a = t.human[0].args_sha256;
    t.human[0].answer = .approve;
    try fx.s.save(a, &t);
    // the pending call now says B
    const before = fx.s.getPending(a, "t1").?;
    const after = try std.mem.replaceOwned(u8, a, before, "\\\"intent\\\":\\\"A\\\"", "\\\"intent\\\":\\\"B\\\"");
    try testing.expect(!std.mem.eql(u8, before, after));
    try fx.s.putPending(a, "t1", after);
    try applyApproval(&env, a, &t);
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 0), t.observations.len);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 2), t.human.len);
    try testing.expect(!t.human[0].open);
    try testing.expect(t.human[1].open and t.human[1].answer == null);
    try testing.expectEqualStrings("c1", t.human[1].call_id);
    try testing.expect(!std.mem.eql(u8, &sha_a, &t.human[1].args_sha256));

    // an approval given under another plan version covers nothing either
    t.human[1].answer = .approve;
    t.plan_version = 2;
    try fx.s.save(a, &t);
    // (pending.json follows, so the call itself is still found)
    try fx.s.putPending(a, "t1", try std.mem.replaceOwned(u8, a, fx.s.getPending(a, "t1").?, "\"plan_version\":1", "\"plan_version\":2"));
    try applyApproval(&env, a, &t);
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 3), t.human.len);
    try testing.expectEqual(@as(u32, 2), t.human[2].plan_version);

    // a deny tells the model and records the call as denied
    t.human[2].answer = .deny;
    try fx.s.save(a, &t);
    try applyApproval(&env, a, &t);
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expectEqual(store.State.running, t.state);
    try testing.expectEqual(store.ObsStatus.denied, t.observations[0].status);
    try testing.expect(std.mem.indexOf(u8, t.steps[0].transcript_json, "the person did not allow this") != null);
}

test "a_transport_error_on_an_act_is_uncertain_and_never_resent" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"unknown\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{ .transport, okText("clicked") });
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expectEqual(store.ObsStatus.uncertain, t.observations[0].status);
    try testing.expectEqual(store.StepStatus.interrupted, t.steps[0].status);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    try testing.expectEqual(store.RequestKind.recovery, t.human[0].kind);
    try testing.expectEqualStrings("c1", t.human[0].call_id);
    try testing.expectEqualStrings("F1", t.human[0].frame);
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"act_sent\""));
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"act_uncertain\""));
    // the disk agrees
    const disk = try fx.s.load(a, "t1");
    try testing.expectEqual(store.ObsStatus.uncertain, disk.observations[0].status);
    // nothing to apply
    try testing.expectError(error.NotAnswered, applyApproval(&env, a, &t));
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    // even a step forced back to running does not send it again
    t.state = .running;
    t.steps[0].status = .running;
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expect(std.mem.indexOf(u8, lastResult(model_s.requests.items[1]).text, "not sent again") != null);
}

test "a_huge_tool_result_is_cut" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    const big = try a.alloc(u8, 3 << 20);
    @memset(big, 'x');
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"seen\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText(big)});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.running, t.state);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    const want_tail = try std.fmt.allocPrint(a, "\n[cut: {d} bytes]", .{(3 << 20) - 65536});
    const text = t.observations[0].text;
    try testing.expectEqual(@as(usize, 65536) + want_tail.len, text.len);
    try testing.expect(std.mem.endsWith(u8, text, want_tail));
    try testing.expect(std.mem.endsWith(u8, lastResult(model_s.requests.items[1]).text, want_tail));
    const disk = try fx.s.load(a, "t1");
    try testing.expectEqualStrings(text, disk.observations[0].text);
}

/// A tool server that writes a control file while it answers a call.
const ControlDesk = struct {
    inner: *tools.Scripted,
    s: *store.Store,
    id: []const u8,
    what: store.Control,

    fn server(c: *ControlDesk) tools.Server {
        return .{ .ctx = c, .vt = &vt };
    }
    const vt: tools.Server.VTable = .{ .list = list, .call = call, .close = close };
    fn list(ctx: *anyopaque, arena: Allocator, ms: u32) tools.CallError![]const tools.Tool {
        const c: *ControlDesk = @ptrCast(@alignCast(ctx));
        return c.inner.server().list(arena, ms);
    }
    fn call(ctx: *anyopaque, arena: Allocator, name: []const u8, args: []const u8, ms: u32) tools.CallError!tools.CallResult {
        const c: *ControlDesk = @ptrCast(@alignCast(ctx));
        c.s.writeControl(c.id, c.what) catch @panic("control");
        return c.inner.server().call(arena, name, args, ms);
    }
    fn close(ctx: *anyopaque) void {
        _ = ctx;
    }
};

test "pause_and_stop_are_honoured_before_the_next_request" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"seen\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var inner = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("frame: F1")});
    defer inner.deinit();
    var cd: ControlDesk = .{ .inner = &inner, .s = &fx.s, .id = "t1", .what = .pause };
    var env = envFor(&fx, &model_s, &inner);
    env.servers.desktop = cd.server();
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.paused, t.state);
    try testing.expectEqual(@as(usize, 1), model_s.requests.items.len);
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"paused\""));
    // resumed: the step goes on from where it was
    t.state = .running;
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expectEqual(@as(usize, 2), model_s.requests.items.len);
    try testing.expect(std.mem.startsWith(u8, lastResult(model_s.requests.items[1]).text, "[obs-1]"));

    // a stop before the first request: nothing is asked
    var u = try runningTask(&fx, "t2", &one_step, false);
    try fx.s.writeControl("t2", .stop);
    try runSteps(&env, a, &u);
    try testing.expectEqual(store.State.stopped, u.state);
    try testing.expectEqual(@as(usize, 2), model_s.requests.items.len);
    try testing.expect(try fileHas(&fx, "t2", "events.jsonl", "\"kind\":\"stopped\""));
}

test "the_turn_budget_fails_the_step" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{ say(a, "thinking"), say(a, "still thinking"), say(a, "more") });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    t.limits.max_turns = 2;
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("step_failed:s1", t.failure.?);
    try testing.expectEqual(store.StepStatus.failed, t.steps[0].status);
    try testing.expectEqualStrings("turn_budget_exhausted", t.steps[0].failure.?);
    try testing.expectEqual(@as(usize, 2), model_s.requests.items.len);
    // a turn without finish_step is asked to finish
    const second = model_s.requests.items[1];
    const ask = second.messages[second.messages.len - 1].content[0].text;
    try testing.expect(std.mem.indexOf(u8, ask, "finish_step") != null);
}

test "the_request_budget_fails_the_task" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_look", "{}"),
        use(a, "c2", "desk_look", "{}"),
        use(a, "c3", "desk_look", "{}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{ okText("F1"), okText("F1"), okText("F1") });
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var counted: Counted = .{ .env = &env, .inner = model_s.client() };
    env.executor = counted.client();
    var t = try runningTask(&fx, "t1", &one_step, false);
    t.limits.max_requests = 2;
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("request_budget_exhausted", t.failure.?);
    try testing.expectEqual(@as(u32, 2), t.requests_used);
    try testing.expectEqual(@as(usize, 2), model_s.requests.items.len);
    const disk = try fx.s.load(a, "t1");
    try testing.expectEqual(@as(u32, 2), disk.requests_used);
    try testing.expect(env.counting == null);
}

test "step_details_is_history_and_cannot_be_cited" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"app open\",\"facts\":[{\"text\":\"open\",\"evidence\":[\"obs-1\"]}]}"),
        use(a, "c3", "step_details", "{\"step_id\":\"s1\",\"page\":1}"),
        use(a, "c4", "finish_step", "{\"outcome\":\"done\",\"state\":\"saved\",\"facts\":[{\"text\":\"x\",\"evidence\":[\"obs-2\"]}]}"),
        use(a, "c5", "finish_step", "{\"outcome\":\"done\",\"state\":\"saved\",\"facts\":[{\"text\":\"x\",\"evidence\":[\"obs-1\"]}]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("frame: F1 the app is open")});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    const steps = [_]store.StepRec{
        .{ .id = "s1", .description = "open", .profile = "desktop" },
        .{ .id = "s2", .description = "save", .profile = "desktop", .depends_on = &.{"s1"} },
    };
    var t = try runningTask(&fx, "t1", &steps, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.running, t.state);
    try testing.expectEqual(store.StepStatus.done, t.steps[1].status);
    try testing.expectEqual(@as(usize, 2), t.observations.len);
    const h = t.observations[1];
    try testing.expect(h.history);
    try testing.expectEqualStrings("step_details", h.tool);
    try testing.expectEqualStrings("s2", h.step_id);
    try testing.expect(std.mem.indexOf(u8, h.text, "obs-1") != null);
    try testing.expect(std.mem.indexOf(u8, h.text, "the app is open") != null);
    // citing it was refused; citing the look was not
    const refused = lastResult(model_s.requests.items[4]);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.indexOf(u8, refused.text, "obs-2") != null);
    try testing.expect(std.mem.indexOf(u8, t.steps[1].facts_json, "obs-1") != null);
    // the second step saw the first one's outcome
    try testing.expect(std.mem.indexOf(u8, model_s.requests.items[2].messages[0].content[0].text, "app open") != null);
    try testing.expectEqual(@as(u32, 2), t.steps_started);
}

test "a_done_step_is_not_run_again_and_does_not_block" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "finish_step", "{\"outcome\":\"done\",\"state\":\"a\",\"facts\":[]}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"c\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    // a replan kept s2 (done) whose dependency s1 is pending again
    const steps = [_]store.StepRec{
        .{ .id = "s3", .description = "third", .profile = "desktop", .depends_on = &.{"s2"} },
        .{ .id = "s2", .description = "second", .profile = "desktop", .depends_on = &.{"s1"}, .status = .done, .state_left = "b" },
        .{ .id = "s1", .description = "first", .profile = "desktop" },
    };
    var t = try runningTask(&fx, "t1", &steps, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.running, t.state);
    for (t.steps) |s| try testing.expectEqual(store.StepStatus.done, s.status);
    try testing.expectEqualStrings("b", t.steps[1].state_left);
    try testing.expectEqual(@as(usize, 2), model_s.requests.items.len);
    try testing.expect(std.mem.indexOf(u8, model_s.requests.items[0].messages[0].content[0].text, "s1: first") != null);
    try testing.expect(std.mem.indexOf(u8, model_s.requests.items[1].messages[0].content[0].text, "s3: third") != null);
}

test "the_step_budget_counts_started_steps_across_replans" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{});
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    t.limits.max_steps = 3;
    t.steps_started = 3; // started under earlier plans
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("step_budget_exhausted", t.failure.?);
    try testing.expectEqual(@as(usize, 0), model_s.requests.items.len);
}

test "an_unknown_tool_and_an_unsent_act_are_told_to_the_model" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        replyOf(a, &.{
            .{ .tool_use = .{ .id = "c1", .name = "rm_everything", .input_json = "{}" } },
            .{ .tool_use = .{ .id = "c2", .name = "desk_click", .input_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"x\"}" } },
        }),
        use(a, "c3", "finish_step", "{\"outcome\":\"failed\",\"state\":\"the desktop is gone\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{.not_sent});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    try runSteps(&env, a, &t);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 1), t.observations.len);
    try testing.expectEqual(store.ObsStatus.failed, t.observations[0].status);
    const res = model_s.requests.items[1].messages[2].content;
    try testing.expectEqual(@as(usize, 2), res.len);
    try testing.expect(res[0].tool_result.is_error);
    try testing.expect(std.mem.indexOf(u8, res[0].tool_result.text, "no such tool") != null);
    try testing.expect(res[1].tool_result.is_error);
    // a step the model says failed fails the task
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("step_failed:s1", t.failure.?);
    try testing.expectEqual(store.StepStatus.failed, t.steps[0].status);
}

test "ask_person_waits_for_the_answer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "ask_person", "{\"question\":\"Which file?\"}"),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"a.txt chosen\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(store.RequestKind.question, t.human[0].kind);
    try testing.expectEqualStrings("Which file?", t.human[0].text);
    t.human[0].answer = .text;
    t.human[0].answer_text = "a.txt";
    t.human[0].open = false;
    t.state = .running;
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expect(std.mem.indexOf(u8, lastResult(model_s.requests.items[1]).text, "a.txt") != null);
}

test "a_call_found_in_flight_is_not_sent_again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"unknown\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("clicked")});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    // as a crash leaves it: the act recorded in_flight, its call without a result
    t.steps[0].status = .running;
    t.steps[0].transcript_json =
        \\[{"role":"user","content":[{"type":"text","text":"go"}]},
        \\{"role":"assistant","content":[{"type":"tool_use","id":"c1","name":"desk_click","input_json":"{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"}]}]
    ;
    const obs = [_]store.Obs{.{ .id = "obs-1", .step_id = "s1", .tool = "desk_click", .args_redacted_json = "{}", .args_sha256 = @splat('0'), .text = "", .status = .in_flight, .call_id = "c1", .plan_version = 1 }};
    t.observations = try a.dupe(store.Obs, &obs);
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    // not sent, and the step does not go on: the person is asked what happened
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 0), model_s.requests.items.len);
    try testing.expectEqual(store.ObsStatus.uncertain, t.observations[0].status);
    try testing.expectEqual(store.StepStatus.interrupted, t.steps[0].status);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    try testing.expectEqual(store.RequestKind.recovery, t.human[0].kind);
    try testing.expect(t.human[0].open);
    try testing.expectEqualStrings("c1", t.human[0].call_id);
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"act_uncertain\""));
}

test "capped_text_does_not_split_a_character_and_frames_are_read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, max_tool_text + 10);
    @memset(text, 'x');
    @memcpy(text[max_tool_text - 1 .. max_tool_text + 1], "\xc3\xa9");
    const cut = try capText(a, text);
    try testing.expect(std.mem.startsWith(u8, cut[max_tool_text - 1 ..], "\n[cut: 11 bytes]"));
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    const f = parseFrames("frames: before abc (png sha256 x) after def (png sha256 y); pictures kept\nmore");
    try testing.expectEqualStrings("abc", f.before.?);
    try testing.expectEqualStrings("def", f.after.?);
    const g = parseFrames("frames: before abc (png sha256 x) after none (desk gone)");
    try testing.expect(g.after == null);
    try testing.expect(parseFrames("clicked").before == null);
}

/// Whether any file in the task's folder (and its subfolders) holds `needle`.
fn folderHas(fx: *Fx, id: []const u8, needle: []const u8) !bool {
    return dirHas(fx, try std.fs.path.join(fx.a(), &.{ fx.s.home, "tasks", id }), needle);
}

fn dirHas(fx: *Fx, path: []const u8, needle: []const u8) !bool {
    var d = try Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    while (try it.next(testing.io)) |en| {
        const sub = try std.fs.path.join(fx.a(), &.{ path, en.name });
        switch (en.kind) {
            .directory => if (try dirHas(fx, sub, needle)) return true,
            .file => {
                const text = try Io.Dir.cwd().readFileAlloc(testing.io, sub, fx.a(), .limited(64 << 20));
                if (std.mem.indexOf(u8, text, needle) != null) return true;
            },
            else => {},
        }
    }
    return false;
}

test "a_stop_during_an_approval_wait_leaves_no_typed_text_anywhere" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        replyOf(a, &.{
            .{ .tool_use = .{ .id = "c1", .name = "desk_type", .input_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"pw\",\"text\":\"secret-typed-text\"}" } },
            .{ .tool_use = .{ .id = "c2", .name = "desk_key", .input_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"go\",\"keys\":\"secret-typed-keys\"}" } },
        }),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expect(!try fileHas(&fx, "t1", "task.json", "secret-typed"));
    try testing.expect(try fileHas(&fx, "t1", "pending.json", "secret-typed-text"));
    try testing.expect(try fileHas(&fx, "t1", "pending.json", "secret-typed-keys"));
    // stopped with no runner: the state moves directly
    t.state = .stopped;
    try fx.s.save(a, &t);
    try testing.expect(!try folderHas(&fx, "t1", "secret-typed"));
    // and an approval answered after the stop sends nothing
    t.human[0].answer = .approve;
    try testing.expectError(error.NotPending, applyApproval(&env, a, &t));
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
}

test "calls_after_finish_step_are_answered_and_redacted" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        replyOf(a, &.{
            .{ .tool_use = .{ .id = "c1", .name = "finish_step", .input_json = "{\"outcome\":\"done\",\"state\":\"ok\",\"facts\":[]}" } },
            .{ .tool_use = .{ .id = "c2", .name = "desk_type", .input_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"x\",\"text\":\"after-finish-text\"}" } },
        }),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expect(std.mem.indexOf(u8, t.steps[0].transcript_json, "not run: the step has ended") != null);
    try testing.expect(!try folderHas(&fx, "t1", "after-finish-text"));
    try testing.expect(pendingCall((try loadTranscript(&env, a, &t, t.steps[0].transcript_json)).items) == null);
}

test "a_call_whose_arguments_were_not_kept_is_refused_and_not_sent" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"A\"}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("clicked")});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    try runSteps(&env, a, &t);
    t.human[0].answer = .approve;
    try fx.s.save(a, &t);
    fx.s.dropPending("t1");
    try applyApproval(&env, a, &t);
    try testing.expectEqual(@as(usize, 0), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 0), t.observations.len);
    try testing.expectEqual(store.State.running, t.state);
    try testing.expect(std.mem.indexOf(u8, t.steps[0].transcript_json, "its arguments were not kept; call again") != null);
    // the answered approval is closed
    try testing.expect(!t.human[0].open);
}

const term_tools = [_]tools.Tool{
    .{ .name = "headterm_run", .description = "Runs a program in a terminal", .schema_json = "{\"type\":\"object\"}", .read = false },
};
const term_step = [_]store.StepRec{.{ .id = "s1", .description = "unlock the key", .profile = "terminal" }};
const term_args = "{\"name\":\"s\",\"command\":[\"ssh-add\"],\"steps\":[{\"send\":[\"hunter2pass\",\"<Enter>\"]},{\"send\":\"pin1234\",\"literal\":true},{\"wait\":{\"text\":\"added\"}}]}";

test "headterm_run_keys_are_kept_nowhere_asked_or_sent" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    // asked: the approval request, its event and the transcript
    var m1 = model.Scripted.init(testing.allocator, &.{use(a, "c1", "headterm_run", term_args)});
    defer m1.deinit();
    var term1 = tools.Scripted.init(testing.allocator, &term_tools, &.{});
    defer term1.deinit();
    var env1: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = m1.client(), .executor = m1.client(), .servers = .{ .terminal = term1.server() } };
    var t1 = try runningTask(&fx, "t1", &term_step, false);
    try runSteps(&env1, a, &t1);
    try testing.expectEqual(store.State.awaiting_input, t1.state);
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"approval_asked\""));
    for ([_][]const u8{ "task.json", "events.jsonl" }) |f| {
        try testing.expect(!try fileHas(&fx, "t1", f, "hunter2pass"));
        try testing.expect(!try fileHas(&fx, "t1", f, "pin1234"));
    }
    // sent: the observation, act_sent and act_done, the transcript
    var m2 = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "headterm_run", term_args),
        use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"added\",\"facts\":[]}"),
    });
    defer m2.deinit();
    var term2 = tools.Scripted.init(testing.allocator, &term_tools, &.{okText("Identity added")});
    defer term2.deinit();
    var env2: Env = .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = m2.client(), .executor = m2.client(), .servers = .{ .terminal = term2.server() } };
    var t2 = try runningTask(&fx, "t2", &term_step, true);
    try runSteps(&env2, a, &t2);
    try testing.expectEqual(store.StepStatus.done, t2.steps[0].status);
    try testing.expectEqual(@as(usize, 1), term2.calls.items.len);
    try testing.expect(std.mem.indexOf(u8, term2.calls.items[0].args_json, "hunter2pass") != null);
    try testing.expect(try fileHas(&fx, "t2", "events.jsonl", "\"kind\":\"act_sent\""));
    try testing.expect(!try folderHas(&fx, "t2", "hunter2pass"));
    try testing.expect(!try folderHas(&fx, "t2", "pin1234"));
}

const dup_click = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"open\"}";

test "a_reused_or_empty_call_id_gets_a_unique_one_and_every_call_runs" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        // the same id twice in one turn, again in the next turn, and none at all
        replyOf(a, &.{
            .{ .tool_use = .{ .id = "call_0", .name = "desk_click", .input_json = dup_click } },
            .{ .tool_use = .{ .id = "call_0", .name = "desk_click", .input_json = dup_click } },
        }),
        use(a, "call_0", "desk_click", dup_click),
        use(a, "", "desk_click", dup_click),
        use(a, "call_0", "finish_step", "{\"outcome\":\"done\",\"state\":\"open\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{ okText("clicked 1"), okText("clicked 2"), okText("clicked 3"), okText("clicked 4") });
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, true);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expectEqual(@as(usize, 4), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 4), t.observations.len);
    for (t.observations, 0..) |o, i| {
        try testing.expect(o.call_id.len > 0);
        try testing.expectEqual(store.ObsStatus.done, o.status);
        for (t.observations[0..i]) |p| try testing.expect(!std.mem.eql(u8, p.call_id, o.call_id));
    }
    // each result went back under its own call's id, none an error
    const last = model_s.requests.items[3];
    try testing.expectEqual(@as(usize, 7), last.messages.len);
    for (last.messages) |m| for (m.content) |b| {
        if (b == .tool_result) try testing.expect(!b.tool_result.is_error);
    };
}

test "an_ask_person_id_used_by_an_earlier_plan_asks_again" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        use(a, "call_0", "ask_person", "{\"question\":\"which printer?\"}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    var t = try runningTask(&fx, "t1", &one_step, false);
    // step s1 of an earlier plan asked with the same id, and was answered
    t.human = try a.dupe(store.Request, &.{.{ .id = "req-1", .kind = .question, .step_id = "s1", .call_id = "call_0", .text = "old?", .answer = .text, .answer_text = "the old answer", .open = false, .plan_version = 0 }});
    try fx.s.save(a, &t);
    try runSteps(&env, a, &t);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 2), t.human.len);
    try testing.expect(t.human[1].open);
    try testing.expectEqualStrings("which printer?", t.human[1].text);
}

test "the_configured_max_tokens_reach_the_planner_and_executor_requests" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var model_s = model.Scripted.init(testing.allocator, &.{
        say(a, plan_a),
        use(a, "c1", "finish_step", "{\"outcome\":\"done\",\"state\":\"open\",\"facts\":[]}"),
    });
    defer model_s.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envFor(&fx, &model_s, &desk);
    env.planner_max_tokens = 777;
    env.executor_max_tokens = 555;
    var t = try newTask(&fx, .planning);
    try plan(&env, a, &t, null);
    try runStep(&env, a, &t, 0);
    try testing.expectEqual(@as(u32, 777), model_s.requests.items[0].max_tokens);
    try testing.expectEqual(@as(u32, 555), model_s.requests.items[1].max_tokens);
}

test "a_model_that_stays_unavailable_pauses_the_task_and_a_refusal_fails_it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var desk = tools.Scripted.init(testing.allocator, &act_tools, &.{okText("frame: F1")});
    defer desk.deinit();

    // planning: paused, with a model_unavailable event
    var down = model.Scripted.init(testing.allocator, &.{});
    down.err = error.Unavailable;
    defer down.deinit();
    var env = envFor(&fx, &down, &desk);
    var t = try newTask(&fx, .planning);
    try plan(&env, a, &t, null);
    try testing.expectEqual(store.State.paused, t.state);
    try testing.expect(t.failure == null);
    try testing.expect(try fileHas(&fx, "t1", "events.jsonl", "\"kind\":\"model_unavailable\""));

    // in a step: paused, the step still running; once the model answers it goes on
    var mid = model.Scripted.init(testing.allocator, &.{use(a, "c1", "desk_look", "{\"desk\":\"d\"}")});
    mid.err = error.Unavailable;
    defer mid.deinit();
    var env2 = envFor(&fx, &mid, &desk);
    var t2 = try runningTask(&fx, "t2", &one_step, false);
    try runSteps(&env2, a, &t2);
    try testing.expectEqual(store.State.paused, t2.state);
    try testing.expectEqual(store.StepStatus.running, t2.steps[0].status);
    try testing.expect(t2.failure == null);
    try testing.expect(try fileHas(&fx, "t2", "events.jsonl", "\"kind\":\"model_unavailable\""));
    var back = model.Scripted.init(testing.allocator, &.{use(a, "c2", "finish_step", "{\"outcome\":\"done\",\"state\":\"seen\",\"facts\":[{\"text\":\"seen\",\"evidence\":[\"obs-1\"]}]}")});
    defer back.deinit();
    var env3 = envFor(&fx, &back, &desk);
    t2.state = .running;
    try fx.s.save(a, &t2);
    try runSteps(&env3, a, &t2);
    try testing.expectEqual(store.StepStatus.done, t2.steps[0].status);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    // the step went on from its transcript: the look and its result were sent
    try testing.expectEqual(@as(usize, 3), back.requests.items[0].messages.len);

    // a refused request (a 4xx) still fails the task
    var refusing = model.Scripted.init(testing.allocator, &.{});
    refusing.err = error.Http;
    defer refusing.deinit();
    var env4 = envFor(&fx, &refusing, &desk);
    var t3 = try runningTask(&fx, "t3", &one_step, false);
    try runSteps(&env4, a, &t3);
    try testing.expectEqual(store.State.failed, t3.state);
    try testing.expectEqualStrings("model_error: Http", t3.failure.?);
}
