//! The task loop on top of the runner: planning, steps, and the assessor's
//! verdict, accepted only on cited evidence (`drive`, `assess`); a task a
//! runner left behind (`recover`); answers to open requests (`respond`);
//! and `resume`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const model = @import("model.zig");
const runner = @import("runner.zig");
const assess_mod = @import("assess.zig");
const jv = @import("jv.zig");
const prompts = @import("prompts.zig");

pub const Env = runner.Env;

/// An answer to an open request: `approve`/`deny` for an approval, `text`
/// for a question, a recovery or an assessment_invalid request.
pub const Response = union(enum) { approve, deny, text: []const u8 };

pub const max_assess_corrections = 2;
pub const max_replans = 3;
pub const max_reconciles = 3;
pub const max_pictures = 8;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn event(env: *Env, arena: Allocator, t: *store.Task, kind: []const u8, data: []const u8) !void {
    _ = try env.store.event(arena, t.id, kind, data);
}

/// Closes every open request (a replan makes them moot).
fn closeOpen(t: *store.Task) void {
    for (t.human) |*r| r.open = false;
}

/// Replans with `text`. The text is saved first as `replan_text`, so a
/// runner that dies during the planner request leaves it for the next
/// drive; it is cleared once a plan is accepted.
fn replanWith(env: *Env, arena: Allocator, t: *store.Task, text: []const u8) !void {
    closeOpen(t);
    t.replan_text = text;
    try env.store.save(arena, t);
    try runner.plan(env, arena, t, text);
    if (t.state == .running) {
        t.replan_text = null;
        try env.store.save(arena, t);
    }
}

/// An unattended task never waits for a person about an act that may or
/// may not have taken effect: an unanswered recovery request opened during
/// a run is closed and reconciled (a verify-first replan, or
/// reconcile_exhausted). True when it acted.
fn unattendedRecovery(env: *Env, arena: Allocator, t: *store.Task) !bool {
    if (!t.unattended or t.state != .awaiting_input) return false;
    var any = false;
    var list: std.ArrayList(usize) = .empty;
    for (t.human) |*r| {
        if (!r.open or r.kind != .recovery or r.answer != null) continue;
        r.open = false;
        any = true;
        for (t.observations, 0..) |o, i| {
            if (o.status == .uncertain and o.plan_version == r.plan_version and eql(o.step_id, r.step_id) and eql(o.call_id, r.call_id)) try list.append(arena, i);
        }
    }
    if (!any) return false;
    try reconcile(env, arena, t, list.items);
    return true;
}

/// The index of the open request `resume` cannot go on without (it has no
/// answer yet), or null.
pub fn needsAnswer(t: *const store.Task) ?usize {
    if (t.state != .awaiting_input or t.replan_text != null) return null;
    for (t.human, 0..) |r, i| {
        if (!r.open) continue;
        if (r.answer != null) return null;
        if (t.unattended and r.kind == .recovery) return null;
        return i;
    }
    return null;
}

/// Whether a call may or may not have taken effect with nobody asked yet:
/// one still `in_flight`, or `uncertain` in the current plan without a
/// recovery request.
fn needsRecovery(t: *const store.Task) bool {
    for (t.observations) |o| {
        if (o.status == .in_flight) return true;
        if (o.status != .uncertain or assess_mod.currentStep(t, o) == null) continue;
        var asked = false;
        for (t.human) |r| {
            if (r.kind == .recovery and eql(r.step_id, o.step_id) and eql(r.call_id, o.call_id)) asked = true;
        }
        if (!asked) return true;
    }
    return false;
}

// ---- the loop ----

/// Runs the task until it ends, pauses or waits for a person: plans (a
/// pending `replan_text` first), runs the steps, and has the assessor judge
/// the result once every step is done.
pub fn drive(env: *Env, arena: Allocator, t: *store.Task) !void {
    while (true) {
        if (try unattendedRecovery(env, arena, t)) continue;
        switch (t.state) {
            .planning, .running => {},
            else => return,
        }
        if (t.replan_text) |text| {
            try replanWith(env, arena, t, text);
            continue;
        }
        if (t.state == .planning) {
            try runner.plan(env, arena, t, null);
            continue;
        }
        try runner.runSteps(env, arena, t);
        if (t.state == .running) try assess(env, arena, t);
    }
}

// ---- assessment ----

/// Asks the assessor (the planner's model) whether every requirement holds.
/// A verdict whose citations are refused goes back twice at most, then the
/// task waits with an `assessment_invalid` request. An unmet or unknown
/// requirement replans (3 times at most, then `failed`: requirements_unmet).
/// All satisfied: `succeeded` with the verdict as the result, unless a call
/// of the current plan may or may not have taken effect.
pub fn assess(env: *Env, arena: Allocator, t: *store.Task) !void {
    return assessWith(env, arena, t, null);
}

fn assessWith(env: *Env, arena: Allocator, t: *store.Task, note: ?[]const u8) !void {
    const prev = env.counting;
    env.counting = .{ .t = t, .arena = arena };
    defer env.counting = prev;
    t.assess_corrections = 0;
    var msgs: std.ArrayList(model.Message) = .empty;
    try msgs.append(arena, .{ .role = .user, .content = try assessorContent(env, arena, t, note) });
    while (true) {
        if (try runner.controlled(env, arena, t)) return;
        const reply = env.planner.send(arena, .{
            .system = prompts.assessor_system,
            .messages = try arena.dupe(model.Message, msgs.items),
            .tools = &.{},
            .max_tokens = env.planner_max_tokens,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BudgetSpent => return runner.fail(env, arena, t, "request_budget_exhausted", "null"),
            error.Unavailable => return runner.unavailable(env, arena, t),
            error.Http, error.BadReply, error.NoKey, error.BadRequest => return runner.fail(env, arena, t, try std.fmt.allocPrint(arena, "model_error: {s}", .{@errorName(e)}), "null"),
        };
        var text: std.ArrayList(u8) = .empty;
        for (reply.content) |b| switch (b) {
            .text => |x| try text.appendSlice(arena, x),
            else => {},
        };
        const verdict = assess_mod.parse(arena, text.items);
        const problems: []const []const u8 = if (verdict) |v| try assess_mod.check(arena, t, env.store, v) else &.{prompts.assessment_shape};
        if (verdict != null and problems.len == 0) return conclude(env, arena, t, verdict.?);
        try event(env, arena, t, "assessment_refused", try std.fmt.allocPrint(arena, "{{\"corrections\":{d},\"problems\":{s}}}", .{ t.assess_corrections, try stringsJson(arena, problems) }));
        if (t.assess_corrections >= max_assess_corrections) return assessmentInvalid(env, arena, t, problems);
        t.assess_corrections += 1;
        try env.store.save(arena, t);
        try msgs.append(arena, .{ .role = .assistant, .content = try arena.dupe(model.Block, &.{.{ .text = if (text.items.len == 0) "(no answer)" else text.items }}) });
        try msgs.append(arena, .{ .role = .user, .content = try arena.dupe(model.Block, &.{.{ .text = try prompts.assessCorrection(arena, problems) }}) });
    }
}

fn stringsJson(arena: Allocator, items: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (items, 0..) |x, i| {
        if (i != 0) try out.append(arena, ',');
        try jv.writeString(&out, arena, x);
    }
    try out.append(arena, ']');
    return out.items;
}

/// Whether `o` may be cited, its pictures aside.
fn citable(t: *const store.Task, o: store.Obs) bool {
    if (o.history or (o.status != .read and o.status != .done)) return false;
    const s = assess_mod.currentStep(t, o) orelse return false;
    return s.status == .done;
}

/// What the assessor gets: the request, requirements, steps, the current
/// plan's observations, and up to `max_pictures` pictures of citable ones,
/// the latest first.
fn assessorContent(env: *Env, arena: Allocator, t: *store.Task, note: ?[]const u8) ![]const model.Block {
    var steps: std.ArrayList(u8) = .empty;
    for (t.steps) |s| {
        try steps.print(arena, "- {s} ({s}): {s}\n  state left: {s}\n  facts: {s}\n", .{ s.id, @tagName(s.status), s.description, s.state_left, s.facts_json });
    }
    var obs_text: std.ArrayList(u8) = .empty;
    for (t.observations) |o| {
        if (o.history or assess_mod.currentStep(t, o) == null) continue;
        try obs_text.print(arena, "[{s}] step {s}, {s} {s}, {s}{s}\n{s}\n\n", .{
            o.id, o.step_id, o.tool, o.args_redacted_json, @tagName(o.status), if (citable(t, o)) ", citable" else ", not citable", o.text,
        });
    }
    var blocks: std.ArrayList(model.Block) = .empty;
    try blocks.append(arena, .{ .text = try prompts.assessorUser(
        arena,
        t.request,
        t.requirements_json orelse "[]",
        if (steps.items.len == 0) "(none)" else steps.items,
        if (obs_text.items.len == 0) "(none)" else obs_text.items,
        note,
    ) });
    var n: usize = 0;
    var i = t.observations.len;
    pics: while (i > 0) {
        i -= 1;
        const o = t.observations[i];
        if (!citable(t, o)) continue;
        var k = o.artifacts.len;
        while (k > 0) {
            k -= 1;
            if (n >= max_pictures) break :pics;
            const png = env.store.getArtifact(arena, t.id, o.artifacts[k]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            try blocks.append(arena, .{ .text = try std.fmt.allocPrint(arena, "[{s}] picture", .{o.id}) });
            try blocks.append(arena, .{ .image_png = png });
            n += 1;
        }
    }
    return blocks.items;
}

/// Acts on an accepted verdict.
fn conclude(env: *Env, arena: Allocator, t: *store.Task, v: assess_mod.Verdict) !void {
    const result = try assess_mod.resultJson(arena, t, v);
    try event(env, arena, t, "assessed", try std.fmt.allocPrint(arena, "{{\"verdict\":{s}}}", .{result}));
    var reasons: std.ArrayList(u8) = .empty;
    for (v.items) |it| {
        if (it.status != .satisfied) try reasons.print(arena, "- {s} is {s}: {s}\n", .{ it.id, @tagName(it.status), it.reason });
    }
    if (reasons.items.len > 0) {
        if (t.replans >= max_replans) return runner.fail(env, arena, t, "requirements_unmet", result);
        t.replans += 1;
        try env.store.save(arena, t);
        const extra = try std.fmt.allocPrint(arena, "The assessor found these requirements not met:\n{s}Plan the work that is left.", .{reasons.items});
        return replanWith(env, arena, t, extra);
    }
    var open_calls: std.ArrayList(usize) = .empty;
    for (t.observations, 0..) |o, i| {
        if ((o.status == .uncertain or o.status == .in_flight) and assess_mod.currentStep(t, o) != null) try open_calls.append(arena, i);
    }
    if (open_calls.items.len > 0) return reconcile(env, arena, t, open_calls.items);
    t.result_json = result;
    t.state = .succeeded;
    try env.store.save(arena, t);
    try event(env, arena, t, "succeeded", try std.fmt.allocPrint(arena, "{{\"result\":{s}}}", .{result}));
}

fn assessmentInvalid(env: *Env, arena: Allocator, t: *store.Task, problems: []const []const u8) !void {
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "The assessor's answer was refused {d} times. The last problems:\n", .{max_assess_corrections + 1});
    for (problems) |p| try text.print(arena, "- {s}\n", .{p});
    try text.appendSlice(arena, "Answer with a note for the assessor, then resume.");
    const id = try runner.newRequest(arena, t, .{ .id = "", .kind = .assessment_invalid, .text = text.items, .plan_version = t.plan_version });
    t.state = .awaiting_input;
    try env.store.save(arena, t);
    try event(env, arena, t, "assessment_invalid", try std.fmt.allocPrint(arena, "{{\"request\":{s}}}", .{try runner.jsonString(arena, id)}));
}

// ---- calls that may or may not have taken effect ----

/// One line per call: its observation, step, tool, `intent` argument and
/// the frame before it.
fn callsText(arena: Allocator, t: *const store.Task, list: []const usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list) |i| {
        const o = t.observations[i];
        try out.print(arena, "- {s} in step {s}: {s}", .{ o.id, o.step_id, o.tool });
        if (jv.str(jv.get(jv.parse(arena, o.args_redacted_json), "intent"))) |intent| try out.print(arena, ", intent \"{s}\"", .{intent});
        try out.print(arena, ", frame before {s}\n", .{o.frame_before orelse "not known"});
    }
    return out.items;
}

fn obsIdsJson(arena: Allocator, t: *const store.Task, list: []const usize) ![]const u8 {
    const ids = try arena.alloc([]const u8, list.len);
    for (list, ids) |i, *x| x.* = t.observations[i].id;
    return stringsJson(arena, ids);
}

/// The calls in `list` may or may not have taken effect. Unattended: a
/// replan that verifies first (at most `max_reconciles`, then `failed`:
/// reconcile_exhausted). Else a `recovery` request asks the person.
fn reconcile(env: *Env, arena: Allocator, t: *store.Task, list: []const usize) !void {
    const calls = try callsText(arena, t, list);
    const head = "These calls were sent and no answer was recorded; they may or may not have taken effect:\n";
    if (t.unattended) {
        t.reconciles += 1;
        if (t.reconciles > max_reconciles) return runner.fail(env, arena, t, "reconcile_exhausted", try obsIdsJson(arena, t, list));
        try env.store.save(arena, t);
        try event(env, arena, t, "reconcile", try std.fmt.allocPrint(arena, "{{\"count\":{d},\"observations\":{s}}}", .{ t.reconciles, try obsIdsJson(arena, t, list) }));
        return replanWith(env, arena, t, try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ head, calls, prompts.verify_first }));
    }
    const first = t.observations[list[0]];
    const id = try runner.newRequest(arena, t, .{
        .id = "",
        .kind = .recovery,
        .step_id = first.step_id,
        .call_id = first.call_id,
        .tool = first.tool,
        .args_redacted_json = first.args_redacted_json,
        .args_sha256 = first.args_sha256,
        .frame = first.frame_before orelse "",
        .plan_version = t.plan_version,
        .text = try std.fmt.allocPrint(arena, "{s}{s}Say what happened on the target.", .{ head, calls }),
    });
    t.state = .awaiting_input;
    try env.store.save(arena, t);
    try event(env, arena, t, "recovery_asked", try std.fmt.allocPrint(arena, "{{\"request\":{s},\"observations\":{s}}}", .{ try runner.jsonString(arena, id), try obsIdsJson(arena, t, list) }));
}

/// For a task found `planning` or `running` with no runner (or left
/// `interrupted`): it becomes `interrupted`, every `in_flight` observation
/// `uncertain`, `approve_tools` is dropped and open approval requests are
/// closed unanswered. Calls that may or may not have taken effect are then
/// asked about (`recovery` request), or with `unattended` replanned to
/// verify first. With none, the task goes back to planning or running.
pub fn recover(env: *Env, arena: Allocator, t: *store.Task) !void {
    switch (t.state) {
        .planning, .running, .interrupted => {},
        else => return error.NotRecoverable,
    }
    const was = t.state;
    for (t.observations) |*o| {
        if (o.status != .in_flight) continue;
        o.status = .uncertain;
        if (o.text.len == 0) o.text = "sent; no answer was recorded before the runner stopped";
    }
    // the uncertain calls of the current plan nobody was asked about yet
    var list: std.ArrayList(usize) = .empty;
    for (t.observations, 0..) |o, i| {
        if (o.status != .uncertain or assess_mod.currentStep(t, o) == null) continue;
        var asked = false;
        for (t.human) |r| {
            if (r.kind == .recovery and eql(r.step_id, o.step_id) and eql(r.call_id, o.call_id)) asked = true;
        }
        if (!asked) try list.append(arena, i);
    }
    for (list.items) |i| for (t.steps) |*s| {
        if (eql(s.id, t.observations[i].step_id) and s.status == .running) s.status = .interrupted;
    };
    t.approve_tools = false;
    for (t.human) |*r| {
        if (r.kind == .approval and r.open) {
            r.open = false;
            r.answer = null;
        }
    }
    // the interrupted step is not run again: its waiting calls' arguments go
    if (list.items.len > 0) env.store.dropPending(t.id);
    t.state = .interrupted;
    try env.store.save(arena, t);
    try event(env, arena, t, "interrupted", try std.fmt.allocPrint(arena, "{{\"from\":\"{s}\",\"uncertain\":{s}}}", .{ @tagName(was), try obsIdsJson(arena, t, list.items) }));
    if (list.items.len == 0) {
        t.state = if (was == .planning or t.plan_version == 0) .planning else .running;
        return env.store.save(arena, t);
    }
    return reconcile(env, arena, t, list.items);
}

// ---- a person's answers ----

/// Records the answer to the open request `req_id` (nothing runs). NotOpen:
/// no such request, it is closed or already answered, or the task has
/// ended; WrongKind: approve/deny for anything but an approval, or text
/// (empty or not) for an approval. Either way nothing is written.
pub fn respond(env: *Env, arena: Allocator, t: *store.Task, req_id: []const u8, answer: Response) !void {
    if (store.final(t.state)) return error.NotOpen;
    var idx: ?usize = null;
    for (t.human, 0..) |r, i| {
        if (eql(r.id, req_id)) idx = i;
    }
    const r = &t.human[idx orelse return error.NotOpen];
    if (!r.open or r.answer != null) return error.NotOpen;
    switch (answer) {
        .approve, .deny => if (r.kind != .approval) return error.WrongKind,
        .text => |x| if (r.kind == .approval or std.mem.trim(u8, x, " \t\r\n").len == 0) return error.WrongKind,
    }
    r.answer = switch (answer) {
        .approve => .approve,
        .deny => .deny,
        .text => |x| blk: {
            r.answer_text = x;
            break :blk .text;
        },
    };
    try env.store.save(arena, t);
    try event(env, arena, t, "responded", try std.fmt.allocPrint(arena, "{{\"request\":{s},\"kind\":\"{s}\",\"answer\":\"{s}\"}}", .{
        try runner.jsonString(arena, r.id), @tagName(r.kind), @tagName(answer),
    }));
}

/// Continues a task: refused when it has ended (Final) or its configuration
/// is not `cfg_sha` (ConfigChanged), before anything is written. Takes the
/// stricter of the saved and given limits. A task left planning or running
/// is recovered first. An answered request is acted on: an approval runs
/// (or denies) the exact call, a question goes back to the step, a recovery
/// answer replans with "verify the target first", an assessment note goes
/// to the assessor. Then the task is driven. NotAnswered: the open request
/// has no answer yet.
pub fn resumeTask(env: *Env, arena: Allocator, t: *store.Task, cfg_sha: [64]u8, limits: store.Limits) !void {
    if (store.final(t.state)) return error.Final;
    if (!std.mem.eql(u8, &cfg_sha, &t.config_sha)) return error.ConfigChanged;
    const l = store.stricter(t.limits, limits);
    if (!std.meta.eql(l, t.limits)) {
        t.limits = l;
        try env.store.save(arena, t);
    }
    switch (t.state) {
        .planning, .running, .interrupted => {
            try recover(env, arena, t);
            if (t.state != .planning and t.state != .running) return;
        },
        .paused => {
            t.state = if (t.plan_version == 0) .planning else .running;
            try env.store.save(arena, t);
            // a task paused with no runner may have been left by a crash
            if (needsRecovery(t)) {
                try recover(env, arena, t);
                if (t.state != .planning and t.state != .running) return;
            }
        },
        // an unattended task's recovery request is reconciled by drive
        .awaiting_input => if (!(t.unattended and openRecovery(t))) try answered(env, arena, t),
        .succeeded, .failed, .stopped => unreachable,
    }
    try drive(env, arena, t);
}

fn openRecovery(t: *const store.Task) bool {
    for (t.human) |r| {
        if (r.open and r.kind == .recovery and r.answer == null) return true;
    }
    return false;
}

fn answered(env: *Env, arena: Allocator, t: *store.Task) !void {
    if (t.replan_text) |text| {
        // a replan replaces what was asked
        var extra: std.ArrayList(u8) = .empty;
        try extra.appendSlice(arena, text);
        var recovery = false;
        for (t.human) |*r| {
            if (!r.open) continue;
            r.open = false;
            if (r.kind != .recovery) continue;
            recovery = true;
            if (r.answer_text) |x| try extra.print(arena, "\nAbout the calls that may or may not have taken effect, the person says: {s}", .{x});
        }
        if (recovery) try extra.print(arena, "\n{s}", .{prompts.verify_first});
        t.replan_text = extra.items;
        t.state = .planning;
        return env.store.save(arena, t);
    }
    var found: ?usize = null;
    for (t.human, 0..) |r, i| {
        if (r.open and found == null) found = i;
    }
    const i = found orelse {
        t.state = if (t.plan_version == 0) .planning else .running;
        return env.store.save(arena, t);
    };
    const r = t.human[i];
    if (r.answer == null) return error.NotAnswered;
    switch (r.kind) {
        .approval => runner.applyApproval(env, arena, t) catch |e| switch (e) {
            error.NotPending, error.NotAnswered => {
                // nothing waits for it any more
                t.human[i].open = false;
                t.state = .running;
                try env.store.save(arena, t);
            },
            else => return e,
        },
        .question => {
            t.state = .running;
            try env.store.save(arena, t);
        },
        .recovery => {
            for (t.human) |*x| {
                if (x.open and x.kind == .recovery) x.open = false;
            }
            const extra = try std.fmt.allocPrint(arena, "Some calls were sent and no answer was recorded; they may or may not have taken effect. About them the person says:\n{s}\n{s}", .{ r.answer_text orelse "", prompts.verify_first });
            try replanWith(env, arena, t, extra);
        },
        .assessment_invalid => {
            t.human[i].open = false;
            t.state = .running;
            try env.store.save(arena, t);
            try assessWith(env, arena, t, r.answer_text);
        },
    }
}

// ---- tests ----

const testing = std.testing;
const tools = @import("tools.zig");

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
    fn path(fx: *Fx, id: []const u8, name: []const u8) ![]const u8 {
        return std.fs.path.join(fx.a(), &.{ fx.s.home, "tasks", id, name });
    }
    fn read(fx: *Fx, id: []const u8, name: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(testing.io, try fx.path(id, name), fx.a(), .limited(64 << 20));
    }
    fn has(fx: *Fx, id: []const u8, name: []const u8, needle: []const u8) !bool {
        return std.mem.indexOf(u8, try fx.read(id, name), needle) != null;
    }
};

fn say(a: Allocator, s: []const u8) model.Reply {
    const blocks = a.dupe(model.Block, &.{.{ .text = s }}) catch @panic("oom");
    return .{ .content = blocks, .stop = .end, .input_tokens = 1, .output_tokens = 1 };
}

fn use(a: Allocator, id: []const u8, name: []const u8, input: []const u8) model.Reply {
    const b = a.dupe(model.Block, &.{.{ .tool_use = .{ .id = id, .name = name, .input_json = input } }}) catch @panic("oom");
    return .{ .content = b, .stop = .tool_use, .input_tokens = 1, .output_tokens = 1 };
}

const desk_tools = [_]tools.Tool{
    .{ .name = "desk_look", .description = "Takes a picture", .schema_json = "{\"type\":\"object\"}", .read = true },
    .{ .name = "desk_click", .description = "Clicks", .schema_json = "{\"type\":\"object\"}", .read = false },
};

const pic: []const u8 = "\x89PNG the saved file";
const pics = [_]tools.Image{.{ .png = pic }};

fn okPic(text: []const u8) tools.ScriptedReply {
    return .{ .ok = .{ .text = text, .images = &pics, .is_error = false } };
}

const reqs_json = "[{\"id\":\"r1\",\"text\":\"the app is open\"},{\"id\":\"r2\",\"text\":\"the file is saved\"}]";

/// The plan `doneTask` stands for, as the planner would answer it again.
const same_plan =
    \\{"requirements":[{"id":"r1","text":"the app is open"},{"id":"r2","text":"the file is saved"}],
    \\"steps":[{"id":"s1","description":"open and save","profile":"desktop"}]}
;

fn obs(id: []const u8, step: []const u8, tool: []const u8, status: store.ObsStatus, pv: u32) store.Obs {
    return .{ .id = id, .step_id = step, .tool = tool, .args_redacted_json = "{}", .args_sha256 = @splat('0'), .text = "seen", .status = status, .call_id = id, .plan_version = pv };
}

/// A task in `running` whose one step s1 is done under plan version 1, with
/// obs-1 (a look with a stored picture) and obs-2 (a click, done).
fn doneTask(fx: *Fx, id: []const u8, unattended: bool) !store.Task {
    const a = fx.a();
    var t: store.Task = .{ .id = id, .request = "save the file", .target = "lab", .state = .planning, .unattended = unattended };
    try fx.s.create(a, &t);
    t.plan_version = 1;
    t.requirements_json = reqs_json;
    const steps = [_]store.StepRec{.{ .id = "s1", .description = "open and save", .profile = "desktop", .status = .done, .state_left = "saved", .plan_version = 1 }};
    t.steps = try a.dupe(store.StepRec, &steps);
    const h = try fx.s.putArtifact(id, pic);
    var o1 = obs("obs-1", "s1", "desk_look", .read, 1);
    o1.text = "frame: F2 the app is open";
    o1.artifacts = try a.dupe([64]u8, &.{h});
    var o2 = obs("obs-2", "s1", "desk_click", .done, 1);
    o2.text = "frames: before F1 after F2 saved report.pdf";
    t.observations = try a.dupe(store.Obs, &.{ o1, o2 });
    t.state = .running;
    try fx.s.save(a, &t);
    return t;
}

fn addObs(fx: *Fx, t: *store.Task, o: store.Obs) !void {
    t.observations = try std.mem.concat(fx.a(), store.Obs, &.{ t.observations, &.{o} });
}

fn envOf(fx: *Fx, planner: *model.Scripted, executor: *model.Scripted, desk: *tools.Scripted) Env {
    return .{ .io = testing.io, .gpa = testing.allocator, .store = &fx.s, .planner = planner.client(), .executor = executor.client(), .servers = .{ .desktop = desk.server() } };
}

const good =
    \\{"conclusion":"the file is saved","requirements":[
    \\{"id":"r1","status":"satisfied","reason":"the app shows","evidence":[{"step_id":"s1","observation_id":"obs-1"}]},
    \\{"id":"r2","status":"satisfied","reason":"saved","evidence":[{"step_id":"s1","observation_id":"obs-2"}]}]}
;

/// `good` with r1 citing `obs_id` of `step`.
fn citing(a: Allocator, step: []const u8, obs_id: []const u8) []const u8 {
    return std.fmt.allocPrint(a,
        \\{{"conclusion":"x","requirements":[
        \\{{"id":"r1","status":"satisfied","reason":"r","evidence":[{{"step_id":"{s}","observation_id":"{s}"}}]}},
        \\{{"id":"r2","status":"satisfied","reason":"saved","evidence":[{{"step_id":"s1","observation_id":"obs-2"}}]}}]}}
    , .{ step, obs_id }) catch @panic("oom");
}

fn anyHas(problems: []const []const u8, needle: []const u8) bool {
    for (problems) |p| if (std.mem.indexOf(u8, p, needle) != null) return true;
    return false;
}

fn userText(req: model.Request, i: usize) []const u8 {
    return req.messages[i].content[0].text;
}

test "success_needs_every_requirement_cited_by_an_eligible_observation" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = try doneTask(&fx, "t1", false);

    // the checker: every requirement once, no unknown ids, satisfied ones cited
    try testing.expectEqual(@as(usize, 0), (try assess_mod.check(a, &t, &fx.s, assess_mod.parse(a, good).?)).len);
    const missing = assess_mod.parse(a,
        \\{"conclusion":"x","requirements":[{"id":"r1","status":"satisfied","reason":"","evidence":[{"step_id":"s1","observation_id":"obs-1"}]}]}
    ).?;
    try testing.expect(anyHas(try assess_mod.check(a, &t, &fx.s, missing), "r2"));
    const twice = assess_mod.parse(a,
        \\{"conclusion":"x","requirements":[
        \\{"id":"r1","status":"unknown","reason":"","evidence":[]},
        \\{"id":"r1","status":"unknown","reason":"","evidence":[]},
        \\{"id":"r2","status":"unknown","reason":"","evidence":[]}]}
    ).?;
    try testing.expect(anyHas(try assess_mod.check(a, &t, &fx.s, twice), "r1"));
    const stranger = assess_mod.parse(a,
        \\{"conclusion":"x","requirements":[
        \\{"id":"r1","status":"unknown","reason":"","evidence":[]},
        \\{"id":"r2","status":"unmet","reason":"","evidence":[]},
        \\{"id":"r9","status":"unmet","reason":"","evidence":[]}]}
    ).?;
    try testing.expect(anyHas(try assess_mod.check(a, &t, &fx.s, stranger), "r9"));
    const uncited = assess_mod.parse(a,
        \\{"conclusion":"x","requirements":[
        \\{"id":"r1","status":"satisfied","reason":"","evidence":[{"step_id":"s1","observation_id":"obs-1"}]},
        \\{"id":"r2","status":"satisfied","reason":"I am sure","evidence":[]}]}
    ).?;
    try testing.expect(anyHas(try assess_mod.check(a, &t, &fx.s, uncited), "r2"));
    try testing.expect(assess_mod.parse(a, "no verdict") == null);
    try testing.expect(assess_mod.parse(a, "{\"conclusion\":\"x\",\"requirements\":[{\"id\":\"r1\",\"status\":\"maybe\",\"reason\":\"\",\"evidence\":[]}]}") == null);

    // the whole round, the answer wrapped in a fence
    var planner = model.Scripted.init(testing.allocator, &.{say(a, "Here it is:\n```json\n" ++ good ++ "\n```")});
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    try assess(&env, a, &t);
    try testing.expectEqual(store.State.succeeded, t.state);
    const result = t.result_json.?;
    try testing.expect(std.mem.indexOf(u8, result, "the file is saved") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"observation_id\":\"obs-2\"") != null);
    try testing.expectEqual(store.State.succeeded, (try fx.s.load(a, "t1")).state);
    try testing.expect(try fx.has("t1", "events.jsonl", "\"kind\":\"succeeded\""));
    // the assessor saw the requirements, the observations and the picture
    const req = planner.requests.items[0];
    try testing.expectEqual(@as(usize, 0), req.tools.len);
    const text = userText(req, 0);
    try testing.expect(std.mem.indexOf(u8, text, "the file is saved") != null);
    try testing.expect(std.mem.indexOf(u8, text, "saved report.pdf") != null);
    var seen_pic = false;
    for (req.messages[0].content) |b| {
        if (b == .image_png and std.mem.eql(u8, b.image_png, pic)) seen_pic = true;
    }
    try testing.expect(seen_pic);
}

test "a_citation_of_a_missing_history_or_failed_observation_is_refused" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = try doneTask(&fx, "t1", false);
    var hist = obs("obs-3", "s1", "step_details", .read, 1);
    hist.history = true;
    try addObs(&fx, &t, hist);
    try addObs(&fx, &t, obs("obs-4", "s1", "desk_click", .failed, 1));
    try addObs(&fx, &t, obs("obs-5", "s2", "desk_look", .read, 1)); // s2 is not done
    try addObs(&fx, &t, obs("obs-6", "s1", "desk_look", .read, 0)); // an s1 of an earlier plan
    try addObs(&fx, &t, obs("obs-7", "s1", "desk_click", .uncertain, 1));
    var changed = obs("obs-8", "s1", "desk_look", .read, 1);
    const h = try fx.s.putArtifact("t1", "\x89PNG another");
    changed.artifacts = try a.dupe([64]u8, &.{h});
    try addObs(&fx, &t, changed);
    const steps = [_]store.StepRec{ t.steps[0], .{ .id = "s2", .description = "check", .profile = "desktop", .status = .pending } };
    t.steps = try a.dupe(store.StepRec, &steps);
    try fx.s.save(a, &t);
    // the picture of obs-8 is changed on disk
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try fx.path("t1", try std.fmt.allocPrint(a, "artifacts/{s}.png", .{&h})), .data = "edited" });

    for ([_][2][]const u8{
        .{ "s1", "obs-9" }, // missing
        .{ "s1", "obs-3" }, // history
        .{ "s1", "obs-4" }, // failed
        .{ "s2", "obs-5" }, // step not done
        .{ "s1", "obs-6" }, // older plan
        .{ "s1", "obs-7" }, // uncertain
        .{ "s1", "obs-8" }, // picture changed
        .{ "s2", "obs-1" }, // another step's observation
    }) |c| {
        const v = assess_mod.parse(a, citing(a, c[0], c[1])).?;
        const problems = try assess_mod.check(a, &t, &fx.s, v);
        if (!anyHas(problems, c[1])) {
            std.debug.print("not refused: {s} {s}\n", .{ c[0], c[1] });
            return error.TestUnexpectedResult;
        }
    }
    const ok = assess_mod.parse(a, citing(a, "s1", "obs-1")).?;
    try testing.expectEqual(@as(usize, 0), (try assess_mod.check(a, &t, &fx.s, ok)).len);
}

test "two_bad_assessments_then_a_good_one_succeeds" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{
        say(a, "I think it is done."),
        say(a, citing(a, "s1", "obs-9")),
        say(a, good),
        // the second task: three bad answers, then (after the person's note) a good one
        say(a, "done"),
        say(a, "done"),
        say(a, citing(a, "s1", "obs-9")),
        say(a, good),
    });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);

    var t = try doneTask(&fx, "t1", false);
    try assess(&env, a, &t);
    try testing.expectEqual(store.State.succeeded, t.state);
    try testing.expectEqual(@as(u32, 2), t.assess_corrections);
    const third = planner.requests.items[2];
    try testing.expectEqual(@as(usize, 5), third.messages.len);
    try testing.expectEqualStrings("I think it is done.", userText(third, 1));
    try testing.expect(std.mem.indexOf(u8, userText(third, 4), "obs-9") != null);

    var u = try doneTask(&fx, "t2", false);
    try assess(&env, a, &u);
    try testing.expectEqual(store.State.awaiting_input, u.state);
    try testing.expectEqual(@as(usize, 1), u.human.len);
    try testing.expectEqual(store.RequestKind.assessment_invalid, u.human[0].kind);
    try testing.expect(u.human[0].open);
    try testing.expect(std.mem.indexOf(u8, u.human[0].text, "obs-9") != null);
    try testing.expect(u.result_json == null);
    // the person answers; resume asks the assessor again, with the note
    try respond(&env, a, &u, "req-1", .{ .text = "obs-2 shows the save" });
    try resumeTask(&env, a, &u, u.config_sha, u.limits);
    try testing.expectEqual(store.State.succeeded, u.state);
    try testing.expect(!u.human[0].open);
    try testing.expectEqual(@as(usize, 7), planner.requests.items.len);
    try testing.expect(std.mem.indexOf(u8, userText(planner.requests.items[6], 0), "obs-2 shows the save") != null);
}

test "an_unmet_requirement_replans_and_three_replans_fail" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    const unmet =
        \\{"conclusion":"not saved","requirements":[
        \\{"id":"r1","status":"satisfied","reason":"open","evidence":[{"step_id":"s1","observation_id":"obs-1"}]},
        \\{"id":"r2","status":"unmet","reason":"no file named report.pdf is seen","evidence":[]}]}
    ;
    var planner = model.Scripted.init(testing.allocator, &.{
        say(a, unmet), say(a, same_plan),
        say(a, unmet), say(a, same_plan),
        say(a, unmet), say(a, same_plan),
        say(a, unmet),
    });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    var t = try doneTask(&fx, "t1", false);
    try drive(&env, a, &t);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("requirements_unmet", t.failure.?);
    try testing.expectEqual(@as(u32, 3), t.replans);
    try testing.expectEqual(@as(u32, 4), t.plan_version);
    try testing.expectEqual(@as(usize, 7), planner.requests.items.len);
    // the replan carried the reason; the kept step was not run again
    try testing.expect(std.mem.indexOf(u8, userText(planner.requests.items[1], 0), "no file named report.pdf is seen") != null);
    try testing.expectEqual(@as(usize, 0), executor.requests.items.len);
    try testing.expectEqual(store.StepStatus.done, t.steps[0].status);
    try testing.expectEqual(store.State.failed, (try fx.s.load(a, "t1")).state);
}

test "an_uncertain_observation_blocks_success" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = try doneTask(&fx, "t1", false);
    var o = obs("obs-3", "s1", "desk_click", .uncertain, 1);
    o.args_redacted_json = "{\"desk\":\"d\",\"frame\":\"F2\",\"intent\":\"close the dialog\"}";
    o.frame_before = "F2";
    try addObs(&fx, &t, o);
    try fx.s.save(a, &t);
    var planner = model.Scripted.init(testing.allocator, &.{say(a, good)});
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    try assess(&env, a, &t);
    try testing.expect(t.state != .succeeded);
    try testing.expect(t.result_json == null);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    try testing.expectEqual(store.RequestKind.recovery, t.human[0].kind);
    try testing.expectEqualStrings("obs-3", t.human[0].call_id);
    try testing.expect(std.mem.indexOf(u8, t.human[0].text, "close the dialog") != null);
}

test "a_crashed_task_is_interrupted_and_asks_what_took_effect" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t: store.Task = .{ .id = "t1", .request = "save the file", .target = "lab", .state = .planning, .approve_tools = true };
    try fx.s.create(a, &t);
    t.plan_version = 1;
    t.requirements_json = "[{\"id\":\"r1\",\"text\":\"the file is saved\"}]";
    const steps = [_]store.StepRec{.{
        .id = "s1",
        .description = "save",
        .profile = "desktop",
        .status = .running,
        .plan_version = 1,
        .transcript_json =
        \\[{"role":"user","content":[{"type":"text","text":"go"}]},
        \\{"role":"assistant","content":[{"type":"tool_use","id":"c1","name":"desk_click","input_json":"{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save the file\"}"}]}]
        ,
    }};
    t.steps = try a.dupe(store.StepRec, &steps);
    var o = obs("obs-1", "s1", "desk_click", .in_flight, 1);
    o.call_id = "c1";
    o.text = "";
    o.args_redacted_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save the file\"}";
    o.frame_before = "F1";
    try addObs(&fx, &t, o);
    t.human = try a.dupe(store.Request, &.{.{ .id = "req-1", .kind = .approval, .step_id = "s1", .call_id = "c0", .tool = "desk_click", .plan_version = 1, .answer = .approve }});
    t.state = .running;
    try fx.s.save(a, &t);
    try fx.s.putPending(a, "t1", "{\"calls\":{\"c2\":\"secret-typed\"}}");
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try fx.path("t1", "pending.json.tmp"), .data = "secret-typed" });
    try testing.expect(!fx.s.locked("t1")); // no runner

    var planner = model.Scripted.init(testing.allocator, &.{
        say(a, "{\"requirements\":[{\"id\":\"r1\",\"text\":\"the file is saved\"}],\"steps\":[{\"id\":\"s1\",\"description\":\"check the file, save it if it is not\",\"profile\":\"desktop\"}]}"),
        say(a, "{\"conclusion\":\"saved\",\"requirements\":[{\"id\":\"r1\",\"status\":\"satisfied\",\"reason\":\"seen\",\"evidence\":[{\"step_id\":\"s1\",\"observation_id\":\"obs-2\"}]}]}"),
    });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{
        use(a, "c5", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c6", "finish_step", "{\"outcome\":\"done\",\"state\":\"saved\",\"facts\":[{\"text\":\"report.pdf is there\",\"evidence\":[\"obs-2\"]}]}"),
    });
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{okPic("frame: F2 report.pdf saved")});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);

    var l = try fx.s.load(a, "t1");
    try recover(&env, a, &l);
    try testing.expectEqual(store.State.awaiting_input, l.state);
    try testing.expectEqual(store.ObsStatus.uncertain, l.observations[0].status);
    try testing.expect(!l.approve_tools);
    try testing.expect(!l.human[0].open and l.human[0].answer == null);
    try testing.expectEqual(@as(usize, 2), l.human.len);
    const r = l.human[1];
    try testing.expectEqual(store.RequestKind.recovery, r.kind);
    try testing.expect(r.open and r.answer == null);
    try testing.expectEqualStrings("s1", r.step_id);
    try testing.expectEqualStrings("c1", r.call_id);
    for ([_][]const u8{ "desk_click", "save the file", "F1" }) |n| try testing.expect(std.mem.indexOf(u8, r.text, n) != null);
    try testing.expect(fx.s.getPending(a, "t1") == null);
    try testing.expectError(error.FileNotFound, fx.read("t1", "pending.json.tmp"));
    try testing.expect(try fx.has("t1", "events.jsonl", "\"kind\":\"interrupted\""));
    try testing.expectEqual(@as(usize, 0), planner.requests.items.len);

    // the person says what happened; resume replans to verify first, never resends
    try respond(&env, a, &l, r.id, .{ .text = "the dialog closed but I see no file" });
    try resumeTask(&env, a, &l, l.config_sha, l.limits);
    try testing.expectEqual(store.State.succeeded, l.state);
    const replan = userText(planner.requests.items[0], 0);
    try testing.expect(std.mem.indexOf(u8, replan, "the dialog closed but I see no file") != null);
    try testing.expect(std.mem.indexOf(u8, replan, "Verify the target first") != null);
    try testing.expectEqual(@as(usize, 1), desk.calls.items.len);
    try testing.expectEqualStrings("desk_look", desk.calls.items[0].name);
    try testing.expect(!l.human[1].open);
    try testing.expectEqual(@as(u32, 2), l.plan_version);
}

test "unattended_recovery_replans_to_verify_at_most_three_times" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{ say(a, same_plan), say(a, same_plan), say(a, same_plan), say(a, same_plan) });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    var t = try doneTask(&fx, "t1", true);
    var n: u32 = 1;
    while (n <= 4) : (n += 1) {
        // a runner died with an act in flight
        var o = obs(try std.fmt.allocPrint(a, "obs-{d}", .{t.observations.len + 1}), "s1", "desk_click", .in_flight, t.plan_version);
        o.call_id = try std.fmt.allocPrint(a, "c{d}", .{n});
        o.args_redacted_json = "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}";
        try addObs(&fx, &t, o);
        t.steps[0].status = .running;
        t.steps[0].plan_version = t.plan_version;
        t.state = .running;
        try fx.s.save(a, &t);
        try recover(&env, a, &t);
        if (n <= 3) {
            try testing.expectEqual(store.State.running, t.state);
            try testing.expectEqual(n, t.reconciles);
            try testing.expectEqual(@as(usize, n), planner.requests.items.len);
            try testing.expect(std.mem.indexOf(u8, userText(planner.requests.items[n - 1], 0), "Verify the target first") != null);
        }
    }
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("reconcile_exhausted", t.failure.?);
    try testing.expectEqual(@as(usize, 3), planner.requests.items.len);
    // nothing was asked of a person
    for (t.human) |r| try testing.expect(r.kind != .recovery);
}

test "respond_to_a_closed_request_or_twice_changes_nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{});
    defer planner.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &planner, &desk);
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab", .state = .planning };
    try fx.s.create(a, &t);
    t.human = try a.dupe(store.Request, &.{
        .{ .id = "req-1", .kind = .approval, .step_id = "s1", .call_id = "c1", .open = false, .answer = .approve },
        .{ .id = "req-2", .kind = .approval, .step_id = "s1", .call_id = "c2" },
        .{ .id = "req-3", .kind = .question, .step_id = "s1", .call_id = "c3", .text = "which file?" },
    });
    t.state = .awaiting_input;
    try fx.s.save(a, &t);

    try respond(&env, a, &t, "req-2", .approve);
    try testing.expectEqual(store.Answer.approve, t.human[1].answer.?);
    const rev = t.revision;
    const before = try fx.read("t1", "task.json");
    // the same answer twice, a closed request, an unknown one, the wrong kind of answer
    try testing.expectError(error.NotOpen, respond(&env, a, &t, "req-2", .approve));
    try testing.expectError(error.NotOpen, respond(&env, a, &t, "req-2", .deny));
    try testing.expectError(error.NotOpen, respond(&env, a, &t, "req-1", .deny));
    try testing.expectError(error.NotOpen, respond(&env, a, &t, "req-9", .approve));
    try testing.expectError(error.WrongKind, respond(&env, a, &t, "req-3", .approve));
    try testing.expectError(error.WrongKind, respond(&env, a, &t, "req-3", .{ .text = "" }));
    try testing.expectEqual(rev, t.revision);
    try testing.expectEqualStrings(before, try fx.read("t1", "task.json"));
    try testing.expectEqual(rev, (try fx.s.load(a, "t1")).revision);
    try respond(&env, a, &t, "req-3", .{ .text = "a.txt" });
    try testing.expectEqualStrings("a.txt", t.human[2].answer_text.?);
}

test "resume_with_another_config_is_refused" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{say(a, good)});
    defer planner.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &planner, &desk);
    var t = try doneTask(&fx, "t1", false);
    t.config_sha = @splat('a');
    t.state = .paused;
    try fx.s.save(a, &t);
    const rev = t.revision;
    try testing.expectError(error.ConfigChanged, resumeTask(&env, a, &t, @splat('b'), t.limits));
    try testing.expectEqual(rev, (try fx.s.load(a, "t1")).revision);
    try testing.expectEqual(store.State.paused, (try fx.s.load(a, "t1")).state);
    try testing.expectEqual(@as(usize, 0), planner.requests.items.len);
    // the same configuration goes on
    try resumeTask(&env, a, &t, @splat('a'), t.limits);
    try testing.expectEqual(store.State.succeeded, t.state);
    // an ended task is not resumed
    try testing.expectError(error.Final, resumeTask(&env, a, &t, @splat('a'), t.limits));
}

test "resume_takes_the_stricter_limits" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{say(a, good)});
    defer planner.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &planner, &desk);
    var t = try doneTask(&fx, "t1", false);
    t.limits = .{ .max_steps = 10, .max_turns = 5, .max_requests = null };
    t.state = .paused;
    try fx.s.save(a, &t);
    try resumeTask(&env, a, &t, t.config_sha, .{ .max_steps = 50, .max_turns = 3, .max_requests = 7 });
    const disk = try fx.s.load(a, "t1");
    try testing.expectEqual(@as(u32, 10), disk.limits.max_steps);
    try testing.expectEqual(@as(u32, 3), disk.limits.max_turns);
    try testing.expectEqual(@as(?u32, 7), disk.limits.max_requests);
    try testing.expectEqual(store.State.succeeded, disk.state);
}

// ---- review round 1 ----

const click_plan = "{\"requirements\":[{\"id\":\"r1\",\"text\":\"the file is saved\"}],\"steps\":[{\"id\":\"s1\",\"description\":\"click save\",\"profile\":\"desktop\"}]}";

fn plannedTask(fx: *Fx, id: []const u8) !store.Task {
    var t: store.Task = .{ .id = id, .request = "save the file", .target = "lab", .state = .planning, .unattended = true, .approve_tools = true };
    try fx.s.create(fx.a(), &t);
    return t;
}

test "an_unattended_act_that_goes_uncertain_replans_to_verify_without_asking" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{
        say(a, click_plan),
        say(a, "{\"requirements\":[{\"id\":\"r1\",\"text\":\"the file is saved\"}],\"steps\":[{\"id\":\"s1\",\"description\":\"look whether it is saved\",\"profile\":\"desktop\"}]}"),
        say(a, "{\"conclusion\":\"saved\",\"requirements\":[{\"id\":\"r1\",\"status\":\"satisfied\",\"reason\":\"seen\",\"evidence\":[{\"step_id\":\"s1\",\"observation_id\":\"obs-2\"}]}]}"),
    });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c2", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c3", "finish_step", "{\"outcome\":\"done\",\"state\":\"saved\",\"facts\":[{\"text\":\"saved\",\"evidence\":[\"obs-2\"]}]}"),
    });
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{ .transport, okPic("frame: F2 saved") });
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    var t = try plannedTask(&fx, "t1");
    try drive(&env, a, &t);
    try testing.expectEqual(store.State.succeeded, t.state);
    try testing.expectEqual(@as(u32, 1), t.reconciles);
    try testing.expectEqual(@as(usize, 2), desk.calls.items.len);
    try testing.expectEqualStrings("desk_click", desk.calls.items[0].name);
    try testing.expectEqualStrings("desk_look", desk.calls.items[1].name);
    try testing.expect(std.mem.indexOf(u8, userText(planner.requests.items[1], 0), "Verify the target first") != null);
    for (t.human) |r| try testing.expect(!r.open);
}

test "unattended_uncertain_acts_fail_with_reconcile_exhausted_after_the_fourth" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{ say(a, click_plan), say(a, click_plan), say(a, click_plan), say(a, click_plan) });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c2", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c3", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c4", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
    });
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{ .transport, .transport, .transport, .transport });
    defer desk.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    var t = try plannedTask(&fx, "t1");
    try drive(&env, a, &t);
    try testing.expectEqual(store.State.failed, t.state);
    try testing.expectEqualStrings("reconcile_exhausted", t.failure.?);
    // one click per plan, none sent again
    try testing.expectEqual(@as(usize, 4), desk.calls.items.len);
    try testing.expectEqual(@as(usize, 4), planner.requests.items.len);
    try testing.expectEqual(@as(usize, 4), executor.requests.items.len);
}

/// A planner that, at each request, reads the task from disk (as a runner
/// that crashed now would find it) and records its replan_text.
const Probe = struct {
    s: *store.Store,
    id: []const u8,
    inner: model.Client,
    seen: std.ArrayList(?[]const u8) = .empty,
    a: Allocator,

    fn client(p: *Probe) model.Client {
        return .{ .ctx = p, .vt = &vt };
    }
    const vt: model.Client.VTable = .{ .send = send };
    fn send(ctx: *anyopaque, arena: Allocator, req: model.Request) model.Error!model.Reply {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        const disk = p.s.load(p.a, p.id) catch @panic("load");
        p.seen.append(p.a, disk.replan_text) catch return error.OutOfMemory;
        return p.inner.send(arena, req);
    }
};

test "a_replan_text_is_saved_before_the_planner_is_asked" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();

    // a recovery answer: the planner request finds it saved
    var none = model.Scripted.init(testing.allocator, &.{}); // the replan "crashes" (BadReply)
    defer none.deinit();
    var t = try doneTask(&fx, "t1", false);
    t.steps[0].status = .interrupted;
    var o = obs("obs-3", "s1", "desk_click", .uncertain, 1);
    o.call_id = "c9";
    try addObs(&fx, &t, o);
    t.human = try a.dupe(store.Request, &.{.{ .id = "req-1", .kind = .recovery, .step_id = "s1", .call_id = "c9", .answer = .text, .answer_text = "it saved twice" }});
    t.state = .awaiting_input;
    try fx.s.save(a, &t);
    var p1: Probe = .{ .s = &fx.s, .id = "t1", .inner = none.client(), .a = a };
    var env = envOf(&fx, &none, &none, &desk);
    env.planner = p1.client();
    try resumeTask(&env, a, &t, t.config_sha, t.limits);
    try testing.expectEqual(@as(usize, 1), p1.seen.items.len);
    const saved = p1.seen.items[0] orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, saved, "it saved twice") != null);
    try testing.expect(std.mem.indexOf(u8, saved, "Verify the target first") != null);

    // an unmet requirement: the replan's reasons are saved too
    const unmet =
        \\{"conclusion":"no","requirements":[
        \\{"id":"r1","status":"satisfied","reason":"open","evidence":[{"step_id":"s1","observation_id":"obs-1"}]},
        \\{"id":"r2","status":"unmet","reason":"no report.pdf seen","evidence":[]}]}
    ;
    var verdict = model.Scripted.init(testing.allocator, &.{say(a, unmet)});
    defer verdict.deinit();
    var u = try doneTask(&fx, "t2", false);
    var p2: Probe = .{ .s = &fx.s, .id = "t2", .inner = verdict.client(), .a = a };
    env.planner = p2.client();
    try drive(&env, a, &u);
    try testing.expectEqual(@as(usize, 2), p2.seen.items.len);
    const reasons = p2.seen.items[1] orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, reasons, "no report.pdf seen") != null);
}

test "a_paused_task_with_a_call_in_flight_is_recovered_on_resume" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{});
    defer planner.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();
    var env = envOf(&fx, &planner, &planner, &desk);
    var t = try doneTask(&fx, "t1", false);
    t.approve_tools = true;
    t.steps[0].status = .running;
    var o = obs("obs-3", "s1", "desk_click", .in_flight, 1);
    o.args_redacted_json = "{\"intent\":\"save\"}";
    try addObs(&fx, &t, o);
    try fx.s.save(a, &t);
    // the runner died; `pause` with no runner moved it straight to paused
    t.state = .paused;
    try fx.s.save(a, &t);
    try resumeTask(&env, a, &t, t.config_sha, t.limits);
    try testing.expectEqual(store.State.awaiting_input, t.state);
    try testing.expect(!t.approve_tools);
    try testing.expectEqual(store.ObsStatus.uncertain, t.observations[2].status);
    try testing.expectEqual(@as(usize, 1), t.human.len);
    try testing.expectEqual(store.RequestKind.recovery, t.human[0].kind);
    try testing.expect(t.human[0].open);
    try testing.expectEqual(@as(usize, 0), planner.requests.items.len);
}

/// A server that is dead from the first call that got no answer on.
const Dying = struct {
    inner: *tools.Scripted,
    dead: bool = false,

    fn server(d: *Dying) tools.Server {
        return .{ .ctx = d, .vt = &vt };
    }
    const vt: tools.Server.VTable = .{ .list = list, .call = call, .close = close };
    fn list(ctx: *anyopaque, arena: Allocator, ms: u32) tools.CallError![]const tools.Tool {
        const d: *Dying = @ptrCast(@alignCast(ctx));
        if (d.dead) return error.NotSent;
        return d.inner.server().list(arena, ms);
    }
    fn call(ctx: *anyopaque, arena: Allocator, name: []const u8, args: []const u8, ms: u32) tools.CallError!tools.CallResult {
        const d: *Dying = @ptrCast(@alignCast(ctx));
        if (d.dead) return error.NotSent;
        return d.inner.server().call(arena, name, args, ms) catch |e| {
            if (e == error.Transport or e == error.Timeout) d.dead = true;
            return e;
        };
    }
    fn close(ctx: *anyopaque) void {
        _ = ctx;
    }
};

/// Restarts the desktop as `next` when `first` has died.
const Reviver = struct {
    first: *Dying,
    next: *tools.Scripted,
    calls: usize = 0,

    fn hook(r: *Reviver) runner.Revive {
        return .{ .ctx = r, .func = func };
    }
    fn func(ctx: *anyopaque, env: *Env, profile: []const u8) runner.Revived {
        const r: *Reviver = @ptrCast(@alignCast(ctx));
        r.calls += 1;
        if (!std.mem.eql(u8, profile, "desktop") or !r.first.dead) return .alive;
        r.first.dead = false; // the new process
        env.servers.desktop = r.next.server();
        return .restarted;
    }
};

test "a_dead_server_is_restarted_at_the_next_step_and_the_uncertain_act_is_not_resent" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var planner = model.Scripted.init(testing.allocator, &.{
        say(a, click_plan),
        say(a, "{\"requirements\":[{\"id\":\"r1\",\"text\":\"the file is saved\"}],\"steps\":[{\"id\":\"s1\",\"description\":\"look whether it is saved\",\"profile\":\"desktop\"}]}"),
        say(a, "{\"conclusion\":\"saved\",\"requirements\":[{\"id\":\"r1\",\"status\":\"satisfied\",\"reason\":\"seen\",\"evidence\":[{\"step_id\":\"s1\",\"observation_id\":\"obs-2\"}]}]}"),
    });
    defer planner.deinit();
    var executor = model.Scripted.init(testing.allocator, &.{
        use(a, "c1", "desk_click", "{\"desk\":\"d\",\"frame\":\"F1\",\"intent\":\"save\"}"),
        use(a, "c2", "desk_look", "{\"desk\":\"d\"}"),
        use(a, "c3", "finish_step", "{\"outcome\":\"done\",\"state\":\"saved\",\"facts\":[{\"text\":\"saved\",\"evidence\":[\"obs-2\"]}]}"),
    });
    defer executor.deinit();
    // the first desk dies on the click; the restarted one answers the look
    var desk1 = tools.Scripted.init(testing.allocator, &desk_tools, &.{.transport});
    defer desk1.deinit();
    var dying: Dying = .{ .inner = &desk1 };
    var desk2 = tools.Scripted.init(testing.allocator, &desk_tools, &.{okPic("frame: F1 saved")});
    defer desk2.deinit();
    var rv: Reviver = .{ .first = &dying, .next = &desk2 };
    var env = envOf(&fx, &planner, &executor, &desk1);
    env.servers.desktop = dying.server();
    env.revive = rv.hook();
    var t = try plannedTask(&fx, "t1");
    try drive(&env, a, &t);
    try testing.expectEqual(store.State.succeeded, t.state);
    try testing.expectEqual(@as(u32, 1), t.reconciles);
    // the click went once in total; the verify step's look went to the new server
    var clicks: usize = 0;
    for (desk1.calls.items) |c| clicks += @intFromBool(std.mem.eql(u8, c.name, "desk_click"));
    for (desk2.calls.items) |c| clicks += @intFromBool(std.mem.eql(u8, c.name, "desk_click"));
    try testing.expectEqual(@as(usize, 1), clicks);
    try testing.expectEqual(@as(usize, 1), desk2.calls.items.len);
    try testing.expectEqualStrings("desk_look", desk2.calls.items[0].name);
    try testing.expect(try fx.has("t1", "events.jsonl", "\"kind\":\"server_restarted\",\"data\":{\"profile\":\"desktop\"}"));
    try testing.expectEqual(@as(usize, 2), rv.calls); // once at each step's start
}

test "the_assessor_asks_for_the_planner_max_tokens_and_pauses_when_the_model_is_down" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var executor = model.Scripted.init(testing.allocator, &.{});
    defer executor.deinit();
    var desk = tools.Scripted.init(testing.allocator, &desk_tools, &.{});
    defer desk.deinit();

    var planner = model.Scripted.init(testing.allocator, &.{say(a, good)});
    defer planner.deinit();
    var env = envOf(&fx, &planner, &executor, &desk);
    env.planner_max_tokens = 777;
    env.executor_max_tokens = 555;
    var t = try doneTask(&fx, "t1", false);
    try assess(&env, a, &t);
    try testing.expectEqual(store.State.succeeded, t.state);
    try testing.expectEqual(@as(u32, 777), planner.requests.items[0].max_tokens);

    var down = model.Scripted.init(testing.allocator, &.{});
    down.err = error.Unavailable;
    defer down.deinit();
    var env2 = envOf(&fx, &down, &executor, &desk);
    var t2 = try doneTask(&fx, "t2", false);
    try assess(&env2, a, &t2);
    try testing.expectEqual(store.State.paused, t2.state);
    try testing.expect(t2.failure == null);
    try testing.expect(try fx.has("t2", "events.jsonl", "\"kind\":\"model_unavailable\""));
}
