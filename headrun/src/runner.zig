//! The runner: planning here; the step loop joins it in later tasks.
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
};

const list_timeout_ms = 20_000;
const planner_max_tokens = 8192;
pub const max_plan_corrections = 2;

fn jsonString(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try jv.writeString(&out, arena, s);
    return out.items;
}

fn fail(env: *Env, arena: Allocator, t: *store.Task, reason: []const u8, detail_json: []const u8) !void {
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
        const reply = env.planner.send(arena, .{
            .system = system,
            .messages = msgs.items,
            .tools = &.{},
            .max_tokens = planner_max_tokens,
        }) catch |e| {
            if (e == error.OutOfMemory) return e;
            if (e == error.BudgetSpent) return fail(env, arena, t, "request_budget_exhausted", "null");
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
