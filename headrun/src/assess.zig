//! The assessor's verdict: each requirement satisfied, unmet or unknown,
//! with the observations that show it. `parse` reads a model's answer;
//! `check` says what headrun refuses in it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const jv = @import("jv.zig");
const plan_mod = @import("plan.zig");

pub const Status = enum { satisfied, unmet, unknown };
pub const Citation = struct { step_id: []const u8, observation_id: []const u8 };
pub const Item = struct {
    id: []const u8,
    status: Status,
    reason: []const u8,
    evidence: []const Citation,
};
pub const Verdict = struct { conclusion: []const u8, items: []const Item };

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The verdict in `text` (the first `{` to its matching `}`, so a fence or a
/// sentence around it is fine); null when it is not of the asked shape.
pub fn parse(arena: Allocator, text: []const u8) ?Verdict {
    return parseInner(arena, text) catch null;
}

fn parseInner(arena: Allocator, text: []const u8) !?Verdict {
    const body = plan_mod.extractJson(text) orelse return null;
    const v = jv.parse(arena, body) orelse return null;
    if (v != .object) return null;
    const conclusion = jv.str(jv.get(v, "conclusion")) orelse return null;
    const reqs = jv.arr(jv.get(v, "requirements")) orelse return null;
    const items = try arena.alloc(Item, reqs.len);
    for (reqs, items) |r, *it| {
        if (r != .object) return null;
        const id = jv.str(jv.get(r, "id")) orelse return null;
        const status = std.meta.stringToEnum(Status, jv.str(jv.get(r, "status")) orelse return null) orelse return null;
        const reason = jv.str(jv.get(r, "reason")) orelse "";
        var cites: []Citation = &.{};
        if (jv.get(r, "evidence")) |ev| if (ev != .null) {
            const list = jv.arr(ev) orelse return null;
            cites = try arena.alloc(Citation, list.len);
            for (list, cites) |c, *o| o.* = .{
                .step_id = jv.str(jv.get(c, "step_id")) orelse return null,
                .observation_id = jv.str(jv.get(c, "observation_id")) orelse return null,
            };
        };
        it.* = .{ .id = id, .status = status, .reason = reason, .evidence = cites };
    }
    return .{ .conclusion = conclusion, .items = items };
}

/// The step of the current plan that `o` was made in; null when the plan
/// has no step of that id, or its step of that id was started under
/// another plan version than `o` (a new step that reuses the id).
pub fn currentStep(t: *const store.Task, o: store.Obs) ?*const store.StepRec {
    for (t.steps) |*s| {
        if (eql(s.id, o.step_id)) return if (s.plan_version == o.plan_version) s else null;
    }
    return null;
}

/// Why citing observation `c` is refused, or null when it is eligible: it
/// exists, it is of the step cited, that step is a done step of the current
/// plan and the observation was made in it, its status is read or done, it
/// is not history (step_details), and its pictures still hash to their names.
pub fn ineligible(arena: Allocator, t: *const store.Task, s: *store.Store, c: Citation) !?[]const u8 {
    const id = c.observation_id;
    var found: ?store.Obs = null;
    for (t.observations) |o| {
        if (eql(o.id, id)) found = o;
    }
    const o = found orelse return try std.fmt.allocPrint(arena, "{s}: there is no such observation", .{id});
    if (!eql(o.step_id, c.step_id)) return try std.fmt.allocPrint(arena, "{s} belongs to step {s}, not {s}", .{ id, o.step_id, c.step_id });
    if (o.history) return try std.fmt.allocPrint(arena, "{s} came from step_details and cannot be cited", .{id});
    var step: ?store.StepRec = null;
    for (t.steps) |st| {
        if (step == null and eql(st.id, o.step_id)) step = st;
    }
    const st = step orelse return try std.fmt.allocPrint(arena, "{s}: its step {s} is not in the current plan", .{ id, o.step_id });
    if (st.status != .done) return try std.fmt.allocPrint(arena, "{s}: its step {s} is not done", .{ id, o.step_id });
    if (currentStep(t, o) == null) return try std.fmt.allocPrint(arena, "{s} was made under an earlier plan", .{id});
    if (o.status != .read and o.status != .done) return try std.fmt.allocPrint(arena, "{s} is {s}, not read or done", .{ id, @tagName(o.status) });
    for (o.artifacts) |h| {
        if (!s.artifactOk(t.id, h)) return try std.fmt.allocPrint(arena, "{s}: its picture {s} is missing or changed", .{ id, h[0..12] });
    }
    return null;
}

/// The task's requirement ids (from `requirements_json`).
pub fn requirementIds(arena: Allocator, t: *const store.Task) ![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    const v = jv.parse(arena, t.requirements_json orelse "[]");
    for (jv.arr(v) orelse &.{}) |r| {
        if (jv.str(jv.get(r, "id"))) |id| try ids.append(arena, id);
    }
    return ids.items;
}

/// What is wrong with `v`, one sentence each; empty when it is accepted:
/// every requirement appears exactly once, no id is unknown, and every
/// satisfied one cites at least one observation, each of them eligible.
pub fn check(arena: Allocator, t: *const store.Task, s: *store.Store, v: Verdict) ![]const []const u8 {
    var problems: std.ArrayList([]const u8) = .empty;
    const ids = try requirementIds(arena, t);
    const counts = try arena.alloc(usize, ids.len);
    @memset(counts, 0);
    for (v.items) |it| {
        var known = false;
        for (ids, counts) |id, *n| {
            if (eql(id, it.id)) {
                known = true;
                n.* += 1;
            }
        }
        if (!known) try problems.append(arena, try std.fmt.allocPrint(arena, "there is no requirement {s}", .{it.id}));
    }
    for (ids, counts) |id, n| {
        if (n == 0) try problems.append(arena, try std.fmt.allocPrint(arena, "requirement {s} is missing", .{id}));
        if (n > 1) try problems.append(arena, try std.fmt.allocPrint(arena, "requirement {s} appears {d} times", .{ id, n }));
    }
    for (v.items) |it| {
        if (it.status != .satisfied) continue;
        if (it.evidence.len == 0) try problems.append(arena, try std.fmt.allocPrint(arena, "requirement {s} is satisfied but cites no observation", .{it.id}));
        for (it.evidence) |c| {
            if (try ineligible(arena, t, s, c)) |why| try problems.append(arena, try std.fmt.allocPrint(arena, "requirement {s}: {s}", .{ it.id, why }));
        }
    }
    return problems.items;
}

/// The verdict as JSON, each citation with its observation's tool and
/// pictures (the task's result).
pub fn resultJson(arena: Allocator, t: *const store.Task, v: Verdict) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"conclusion\":");
    try jv.writeString(&out, arena, v.conclusion);
    try out.appendSlice(arena, ",\"requirements\":[");
    for (v.items, 0..) |it, i| {
        if (i != 0) try out.append(arena, ',');
        try out.appendSlice(arena, "{\"id\":");
        try jv.writeString(&out, arena, it.id);
        try out.print(arena, ",\"status\":\"{s}\",\"reason\":", .{@tagName(it.status)});
        try jv.writeString(&out, arena, it.reason);
        try out.appendSlice(arena, ",\"evidence\":[");
        for (it.evidence, 0..) |c, k| {
            if (k != 0) try out.append(arena, ',');
            try out.appendSlice(arena, "{\"step_id\":");
            try jv.writeString(&out, arena, c.step_id);
            try out.appendSlice(arena, ",\"observation_id\":");
            try jv.writeString(&out, arena, c.observation_id);
            for (t.observations) |o| {
                if (!eql(o.id, c.observation_id)) continue;
                try out.appendSlice(arena, ",\"tool\":");
                try jv.writeString(&out, arena, o.tool);
                try out.appendSlice(arena, ",\"artifacts\":[");
                for (o.artifacts, 0..) |h, j| {
                    if (j != 0) try out.append(arena, ',');
                    try out.print(arena, "\"{s}\"", .{&h});
                }
                try out.append(arena, ']');
            }
            try out.append(arena, '}');
        }
        try out.appendSlice(arena, "]}");
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}
