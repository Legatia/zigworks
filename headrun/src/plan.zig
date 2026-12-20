//! The plan the planner answers: requirements to check and steps to run.
//! `parse` reads and checks a model's answer; `order` gives a run order.
const std = @import("std");
const Allocator = std.mem.Allocator;
const jv = @import("jv.zig");

pub const Requirement = struct { id: []const u8, text: []const u8 };
pub const Step = struct {
    id: []const u8,
    description: []const u8,
    profile: []const u8,
    depends_on: []const []const u8 = &.{},
};
pub const Plan = struct { requirements: []const Requirement, steps: []const Step };

pub const Parsed = union(enum) {
    ok: Plan,
    /// What is wrong, one sentence each, to send back to the planner.
    bad: []const []const u8,
};

/// The first `{` up to its matching `}`, skipping braces inside strings.
/// Null when there is no complete object.
pub fn extractJson(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i = start;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return text[start .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

fn nonEmpty(v: ?jv.Value) ?[]const u8 {
    const s = jv.str(v) orelse return null;
    return if (std.mem.trim(u8, s, " \t\r\n").len == 0) null else s;
}

pub fn parse(arena: Allocator, text: []const u8, profiles: []const []const u8, max_steps: u32) Allocator.Error!Parsed {
    var bad: std.ArrayList([]const u8) = .empty;
    const json = extractJson(text) orelse {
        try bad.append(arena, "The answer has no JSON object. Answer with one JSON object and nothing else.");
        return .{ .bad = bad.items };
    };
    const root = jv.parse(arena, json) orelse {
        try bad.append(arena, "The JSON object is not valid JSON.");
        return .{ .bad = bad.items };
    };
    if (root != .object) {
        try bad.append(arena, "The answer must be a JSON object.");
        return .{ .bad = bad.items };
    }

    var reqs: std.ArrayList(Requirement) = .empty;
    if (jv.arr(jv.get(root, "requirements"))) |items| {
        if (items.len == 0) try bad.append(arena, "\"requirements\" is empty; give at least one requirement.");
        for (items, 0..) |it, i| {
            const id = jv.str(jv.get(it, "id"));
            const tx = nonEmpty(jv.get(it, "text"));
            if (id == null or !validId(id.?)) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Requirement {d}: \"id\" must be 1 to 32 characters of a-z, 0-9, _ or -.", .{i + 1}));
                continue;
            }
            if (tx == null) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Requirement \"{s}\": \"text\" must be a non-empty string.", .{id.?}));
                continue;
            }
            for (reqs.items) |r| if (std.mem.eql(u8, r.id, id.?)) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Requirement id \"{s}\" is used twice.", .{id.?}));
                break;
            };
            try reqs.append(arena, .{ .id = id.?, .text = tx.? });
        }
    } else {
        try bad.append(arena, "\"requirements\" must be an array with at least one requirement.");
    }

    var steps: std.ArrayList(Step) = .empty;
    if (jv.arr(jv.get(root, "steps"))) |items| {
        if (items.len == 0) try bad.append(arena, "\"steps\" is empty; give at least one step.");
        if (items.len > max_steps) try bad.append(arena, try std.fmt.allocPrint(arena, "There are {d} steps; the most allowed is {d}.", .{ items.len, max_steps }));
        for (items, 0..) |it, i| {
            const id = jv.str(jv.get(it, "id"));
            if (id == null or !validId(id.?)) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Step {d}: \"id\" must be 1 to 32 characters of a-z, 0-9, _ or -.", .{i + 1}));
                continue;
            }
            var dup = false;
            for (steps.items) |s| if (std.mem.eql(u8, s.id, id.?)) {
                dup = true;
            };
            if (dup) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Step id \"{s}\" is used twice.", .{id.?}));
                continue;
            }
            const desc = nonEmpty(jv.get(it, "description"));
            if (desc == null) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\": \"description\" must be a non-empty string.", .{id.?}));
                continue;
            }
            const profile = jv.str(jv.get(it, "profile")) orelse "";
            var known = false;
            for (profiles) |p| if (std.mem.eql(u8, p, profile)) {
                known = true;
            };
            if (!known) {
                try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\": profile \"{s}\" is not available on this target.", .{ id.?, profile }));
                continue;
            }
            var deps: std.ArrayList([]const u8) = .empty;
            if (jv.get(it, "depends_on")) |d| {
                if (jv.arr(d)) |ds| {
                    for (ds) |x| {
                        if (jv.str(x)) |xs| {
                            try deps.append(arena, xs);
                        } else {
                            try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\": \"depends_on\" must hold step ids.", .{id.?}));
                        }
                    }
                } else {
                    try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\": \"depends_on\" must be an array.", .{id.?}));
                }
            }
            try steps.append(arena, .{ .id = id.?, .description = desc.?, .profile = profile, .depends_on = deps.items });
        }
    } else {
        try bad.append(arena, "\"steps\" must be an array with at least one step.");
    }

    for (steps.items) |s| {
        for (s.depends_on) |d| {
            var found = false;
            for (steps.items) |o| if (std.mem.eql(u8, o.id, d)) {
                found = true;
            };
            if (!found) try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\" depends on \"{s}\", which is not a step.", .{ s.id, d }));
            if (std.mem.eql(u8, s.id, d)) try bad.append(arena, try std.fmt.allocPrint(arena, "Step \"{s}\" depends on itself.", .{s.id}));
        }
    }

    if (bad.items.len == 0) {
        const p: Plan = .{ .requirements = reqs.items, .steps = steps.items };
        _ = order(arena, p) catch |e| switch (e) {
            error.Cycle => try bad.append(arena, "The dependencies between steps form a cycle."),
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (bad.items.len == 0) return .{ .ok = p };
    }
    return .{ .bad = bad.items };
}

/// A run order of the steps (indexes into `p.steps`): dependencies first,
/// ties by plan order.
pub fn order(arena: Allocator, p: Plan) error{ Cycle, OutOfMemory }![]const usize {
    const n = p.steps.len;
    const placed = try arena.alloc(bool, n);
    @memset(placed, false);
    var out: std.ArrayList(usize) = .empty;
    while (out.items.len < n) {
        var pick: ?usize = null;
        for (p.steps, 0..) |s, i| {
            if (placed[i]) continue;
            var ready = true;
            for (s.depends_on) |d| {
                for (p.steps, 0..) |o, j| {
                    if (std.mem.eql(u8, o.id, d) and !placed[j]) ready = false;
                }
            }
            if (ready) {
                pick = i;
                break;
            }
        }
        const i = pick orelse return error.Cycle;
        placed[i] = true;
        try out.append(arena, i);
    }
    return out.items;
}

pub fn requirementsJson(arena: Allocator, reqs: []const Requirement) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (reqs, 0..) |r, i| {
        if (i != 0) try out.append(arena, ',');
        try out.appendSlice(arena, "{\"id\":");
        try jv.writeString(&out, arena, r.id);
        try out.appendSlice(arena, ",\"text\":");
        try jv.writeString(&out, arena, r.text);
        try out.append(arena, '}');
    }
    try out.append(arena, ']');
    return jv.canonical(arena, out.items) orelse error.BadJson;
}

pub fn toJson(arena: Allocator, p: Plan) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"requirements\":");
    try out.appendSlice(arena, try requirementsJson(arena, p.requirements));
    try out.appendSlice(arena, ",\"steps\":[");
    for (p.steps, 0..) |s, i| {
        if (i != 0) try out.append(arena, ',');
        try out.appendSlice(arena, "{\"id\":");
        try jv.writeString(&out, arena, s.id);
        try out.appendSlice(arena, ",\"description\":");
        try jv.writeString(&out, arena, s.description);
        try out.appendSlice(arena, ",\"profile\":");
        try jv.writeString(&out, arena, s.profile);
        try out.appendSlice(arena, ",\"depends_on\":[");
        for (s.depends_on, 0..) |d, j| {
            if (j != 0) try out.append(arena, ',');
            try jv.writeString(&out, arena, d);
        }
        try out.appendSlice(arena, "]}");
    }
    try out.appendSlice(arena, "]}");
    return jv.canonical(arena, out.items) orelse error.BadJson;
}

// ---- tests ----

const t = std.testing;

const good =
    \\{"requirements":[{"id":"r1","text":"the file exists"}],
    \\ "steps":[{"id":"s1","description":"open it","profile":"desktop","depends_on":[]},
    \\          {"id":"s2","description":"save it","profile":"terminal","depends_on":["s1"]}]}
;

test "a_fenced_plan_with_a_sentence_before_it_is_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parse(a, "Here is the plan:\n```json\n" ++ good ++ "\n```\nDone.", &.{ "desktop", "terminal" }, 5);
    try t.expectEqual(@as(usize, 2), r.ok.steps.len);
    try t.expectEqualStrings("s1", r.ok.steps[1].depends_on[0]);
    // braces inside strings do not end the object
    const j = extractJson("x {\"a\":\"}{\\\"}\"} y").?;
    try t.expectEqualStrings("{\"a\":\"}{\\\"}\"}", j);
    // truly invalid JSON is bad, with a reason
    const b = try parse(a, "```json\n{\"requirements\":[,]}\n```", &.{"desktop"}, 5);
    try t.expect(b == .bad);
    try t.expect(b.bad.len >= 1);
}

test "a_plan_with_a_cycle_an_unknown_profile_or_no_requirement_is_bad_with_reasons" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const profiles = [_][]const u8{"desktop"};
    const cyc = try parse(a,
        \\{"requirements":[{"id":"r1","text":"x"}],"steps":[
        \\{"id":"a","description":"d","profile":"desktop","depends_on":["b"]},
        \\{"id":"b","description":"d","profile":"desktop","depends_on":["a"]}]}
    , &profiles, 5);
    try t.expect(cyc == .bad);
    try t.expect(std.mem.indexOf(u8, cyc.bad[0], "cycle") != null);

    const prof = try parse(a,
        \\{"requirements":[{"id":"r1","text":"x"}],"steps":[{"id":"a","description":"d","profile":"terminal"}]}
    , &profiles, 5);
    try t.expect(prof == .bad);
    try t.expect(std.mem.indexOf(u8, prof.bad[0], "terminal") != null);

    const noreq = try parse(a,
        \\{"requirements":[],"steps":[{"id":"a","description":"d","profile":"desktop"}]}
    , &profiles, 5);
    try t.expect(noreq == .bad);
    try t.expect(std.mem.indexOf(u8, noreq.bad[0], "requirement") != null);

    const many = try parse(a,
        \\{"requirements":[{"id":"r1","text":"x"}],"steps":[
        \\{"id":"a","description":"d","profile":"desktop"},{"id":"A","description":"d","profile":"desktop"},
        \\{"id":"a","description":"d","profile":"desktop"},{"id":"c","description":"d","profile":"desktop","depends_on":["zz"]}]}
    , &profiles, 3);
    try t.expect(many == .bad);
    try t.expect(many.bad.len >= 4); // too many, bad id, duplicate, unknown dependency
}

test "order_puts_dependencies_first_and_keeps_plan_order_otherwise" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: Plan = .{ .requirements = &.{}, .steps = &.{
        .{ .id = "a", .description = "", .profile = "d", .depends_on = &.{"c"} },
        .{ .id = "b", .description = "", .profile = "d" },
        .{ .id = "c", .description = "", .profile = "d" },
    } };
    const o = try order(a, p);
    try t.expectEqualSlices(usize, &.{ 1, 2, 0 }, o);
}
