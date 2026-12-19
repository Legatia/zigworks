//! Whether parts work together: each part against what its need requires,
//! and a set of parts (one a need) for pins used twice, the power budget
//! and the facts two linked parts must share. A fact nobody stated makes
//! a check unconfirmed, never passed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const project = @import("project.zig");
const Spec = project.Spec;
const SpecVal = project.SpecVal;

pub const Status = enum { pass, fail, unconfirmed };

pub const Check = struct {
    /// requires, pins, power or link
    kind: []const u8,
    /// The need it is about ("" for the whole set).
    need: []const u8 = "",
    status: Status,
    detail: []const u8,
};

/// One part of a set: an offer, or something the household has.
pub const Part = struct {
    need: []const u8,
    /// What to call it in a sentence ("o3, Shop's 4G HAT", "what you have: Pi 4").
    label: []const u8,
    spec: Spec,
};

pub fn worst(checks: []const Check) Status {
    var w: Status = .pass;
    for (checks) |c| switch (c.status) {
        .fail => return .fail,
        .unconfirmed => w = .unconfirmed,
        .pass => {},
    };
    return w;
}

fn showVal(a: Allocator, v: SpecVal) ![]const u8 {
    return switch (v) {
        .text => |x| x,
        .num => |x| try std.fmt.allocPrint(a, "{d}", .{x}),
        .flag => |x| if (x) "true" else "false",
        .list => |l| try std.mem.join(a, ", ", l),
    };
}

fn asNumber(v: SpecVal) ?f64 {
    return switch (v) {
        .num => |x| x,
        .text => |x| std.fmt.parseFloat(f64, std.mem.trim(u8, x, " ")) catch null,
        else => null,
    };
}

/// Two single values the same: numbers by value, text without regard to
/// case and surrounding spaces.
fn same(x: []const u8, y: SpecVal) bool {
    switch (y) {
        .text => |s| return std.ascii.eqlIgnoreCase(std.mem.trim(u8, x, " "), std.mem.trim(u8, s, " ")),
        .num => |n| {
            const m = std.fmt.parseFloat(f64, std.mem.trim(u8, x, " ")) catch return false;
            return m == n;
        },
        .flag => |b| return std.ascii.eqlIgnoreCase(x, if (b) "true" else "false"),
        .list => return false,
    }
}

/// Whether the stated value `have` meets the requirement `want`:
/// - a list wants one of its items (and a stated list must share one);
/// - text "<=N", ">=N", "<N", ">N" wants a number on that side of N;
/// - anything else wants the same value (a stated list must hold it).
fn meets(want: SpecVal, have: SpecVal) bool {
    switch (want) {
        .list => |l| {
            for (l) |w| {
                switch (have) {
                    .list => |hl| for (hl) |h| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, h, " "), std.mem.trim(u8, w, " "))) return true,
                    else => if (same(w, have)) return true,
                }
            }
            return false;
        },
        .text => |w| {
            const ops = [_][]const u8{ "<=", ">=", "<", ">" };
            for (ops) |op| if (std.mem.startsWith(u8, w, op)) {
                const limit = std.fmt.parseFloat(f64, std.mem.trim(u8, w[op.len..], " ")) catch break;
                const n = asNumber(have) orelse return false;
                if (std.mem.eql(u8, op, "<=")) return n <= limit;
                if (std.mem.eql(u8, op, ">=")) return n >= limit;
                if (std.mem.eql(u8, op, "<")) return n < limit;
                return n > limit;
            };
            return switch (have) {
                .list => |hl| for (hl) |h| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, h, " "), std.mem.trim(u8, w, " "))) break true;
                } else false,
                else => same(w, have),
            };
        },
        .num => |n| {
            const m = asNumber(have) orelse return false;
            return m == n;
        },
        .flag => |b| return switch (have) {
            .flag => |hb| hb == b,
            .text => |s| std.ascii.eqlIgnoreCase(s, if (b) "true" else "false"),
            else => false,
        },
    }
}

/// `part` against everything its need requires: a check a requirement.
pub fn requires(a: Allocator, need: *const project.Need, part: Part) ![]Check {
    var out: std.ArrayList(Check) = .empty;
    for (need.requires) |r| {
        const want = try showVal(a, r.val);
        if (project.specGet(part.spec, r.key)) |have| {
            const ok = meets(r.val, have);
            try out.append(a, .{
                .kind = "requires",
                .need = need.id,
                .status = if (ok) .pass else .fail,
                .detail = try std.fmt.allocPrint(a, "{s}: {s} {s} {s}, {s}", .{ part.label, r.key, if (r.val == .list) "one of" else "wanted", want, if (ok) try std.fmt.allocPrint(a, "has {s}", .{try showVal(a, have)}) else try std.fmt.allocPrint(a, "but it has {s}", .{try showVal(a, have)}) }),
            });
        } else try out.append(a, .{
            .kind = "requires",
            .need = need.id,
            .status = .unconfirmed,
            .detail = try std.fmt.allocPrint(a, "{s}: {s} wanted {s}, not stated for this part", .{ part.label, r.key, want }),
        });
    }
    return out.items;
}

/// The checks of a whole set of parts, one a need: pins used twice, the
/// power budget, and the facts linked needs must share. (Each part's own
/// requirements are `requires`.)
pub fn set(a: Allocator, p: *const project.Project, parts: []const Part) ![]Check {
    var out: std.ArrayList(Check) = .empty;
    // pins
    var listed: usize = 0;
    var clash = false;
    for (parts, 0..) |x, i| {
        const pins = (project.specGet(x.spec, "pins") orelse {
            if (project.specGet(x.spec, "uses_pins")) |u| if (u == .flag and u.flag) try out.append(a, .{
                .kind = "pins",
                .need = x.need,
                .status = .unconfirmed,
                .detail = try std.fmt.allocPrint(a, "{s} uses pins, but which ones isn't stated", .{x.label}),
            });
            continue;
        });
        if (pins != .list) continue;
        listed += 1;
        for (parts[i + 1 ..]) |y| {
            const other = project.specGet(y.spec, "pins") orelse continue;
            if (other != .list) continue;
            for (pins.list) |pin| for (other.list) |o| if (std.ascii.eqlIgnoreCase(pin, o)) {
                clash = true;
                try out.append(a, .{
                    .kind = "pins",
                    .need = x.need,
                    .status = .fail,
                    .detail = try std.fmt.allocPrint(a, "pin {s} is used by {s} and by {s}", .{ pin, x.label, y.label }),
                });
            };
        }
    }
    if (listed >= 2 and !clash) try out.append(a, .{
        .kind = "pins",
        .status = .pass,
        .detail = try std.fmt.allocPrint(a, "no pin is used twice among the {d} parts that list their pins", .{listed}),
    });
    // power
    if (p.power_budget_w) |budget| {
        var sum: f64 = 0;
        var unknown: std.ArrayList([]const u8) = .empty;
        for (parts) |x| {
            if (project.specGet(x.spec, "power_w")) |w| {
                if (asNumber(w)) |n| {
                    sum += n;
                    continue;
                }
            }
            try unknown.append(a, x.label);
        }
        if (sum > budget) {
            try out.append(a, .{ .kind = "power", .status = .fail, .detail = try std.fmt.allocPrint(a, "the parts draw {d} W or more, over the budget of {d} W", .{ sum, budget }) });
        } else if (unknown.items.len > 0) {
            try out.append(a, .{ .kind = "power", .status = .unconfirmed, .detail = try std.fmt.allocPrint(a, "{d} W stated of a {d} W budget; not stated for: {s}", .{ sum, budget, try std.mem.join(a, "; ", unknown.items) }) });
        } else {
            try out.append(a, .{ .kind = "power", .status = .pass, .detail = try std.fmt.allocPrint(a, "{d} W of a {d} W budget", .{ sum, budget }) });
        }
    }
    // links
    for (p.needs) |n| for (n.links) |l| {
        const x = partFor(parts, n.id) orelse continue;
        const y = partFor(parts, l.to) orelse continue;
        const xv = project.specGet(x.spec, l.via);
        const yv = project.specGet(y.spec, l.via);
        if (xv == null or yv == null) {
            try out.append(a, .{ .kind = "link", .need = n.id, .status = .unconfirmed, .detail = try std.fmt.allocPrint(a, "{s} and {s} must share {s}; not stated for {s}", .{ x.label, y.label, l.via, if (xv == null) x.label else y.label }) });
            continue;
        }
        const xs = try showVal(a, xv.?);
        const ok = same(xs, yv.?) or (xv.? == .list and meets(xv.?, yv.?));
        try out.append(a, .{
            .kind = "link",
            .need = n.id,
            .status = if (ok) .pass else .fail,
            .detail = try std.fmt.allocPrint(a, "{s}: {s} has {s}, {s} has {s}", .{ l.via, x.label, xs, y.label, try showVal(a, yv.?) }),
        });
    };
    return out.items;
}

fn partFor(parts: []const Part, need: []const u8) ?Part {
    for (parts) |x| if (std.mem.eql(u8, x.need, need)) return x;
    return null;
}

// ---- tests ----

const t = std.testing;
const jv = @import("jv.zig");

fn plan(a: Allocator, json: []const u8) !project.Project {
    var d: project.Diag = .{};
    return project.planFromJson(&d, a, jv.parse(a, json)) catch |e| {
        std.debug.print("{s}\n", .{d.what});
        return e;
    };
}

fn specOf(a: Allocator, json: []const u8) !Spec {
    var d: project.Diag = .{};
    const p = try project.planFromJson(&d, a, jv.parse(a, try std.fmt.allocPrint(a, "{{\"name\":\"s\",\"purpose\":\"s\",\"needs\":[{{\"id\":\"x\",\"what\":\"x\",\"requires\":{s}}}]}}", .{json})));
    return p.needs[0].requires;
}

test "a_part_against_its_requirements_pass_fail_or_unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a,
        \\{"name":"p","purpose":"x","needs":[{"id":"lora","what":"LoRa node","requires":{"band":["868","433"],"power_w":"<=2","interface":"SPI","driver":"meshtasticd","onboard":true}}]}
    );
    const good: Part = .{ .need = "lora", .label = "o1", .spec = try specOf(a, "{\"band\":868,\"power_w\":1.2,\"interface\":[\"SPI\",\"UART\"],\"driver\":\"Meshtasticd\",\"onboard\":true}") };
    const r = try requires(a, &p.needs[0], good);
    try t.expectEqual(@as(usize, 5), r.len);
    try t.expectEqual(Status.pass, worst(r));
    const us: Part = .{ .need = "lora", .label = "o2", .spec = try specOf(a, "{\"band\":\"915\",\"power_w\":3,\"interface\":\"USB\"}") };
    const r2 = try requires(a, &p.needs[0], us);
    try t.expectEqual(Status.fail, worst(r2));
    try t.expectEqual(Status.fail, r2[0].status); // band 915
    try t.expectEqual(Status.fail, r2[1].status); // 3 W over 2
    try t.expectEqual(Status.fail, r2[2].status); // USB
    try t.expectEqual(Status.unconfirmed, r2[3].status); // driver not stated
    try t.expect(std.mem.indexOf(u8, r2[0].detail, "band one of 868, 433, but it has 915") != null);
    const none: Part = .{ .need = "lora", .label = "o3", .spec = &.{} };
    try t.expectEqual(Status.unconfirmed, worst(try requires(a, &p.needs[0], none)));
}

test "a_set_pins_used_twice_power_and_links" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a,
        \\{"name":"p","purpose":"x","limits":{"power_budget_w":10},"needs":[
        \\ {"id":"lte","what":"4G HAT","links":[{"to":"lte_ant","via":"connector"}]},
        \\ {"id":"lte_ant","what":"LTE antenna"},
        \\ {"id":"ups","what":"UPS HAT"}]}
    );
    const lte: Part = .{ .need = "lte", .label = "o1 4G HAT", .spec = try specOf(a, "{\"pins\":[\"GPIO14\",\"GPIO15\"],\"power_w\":5,\"connector\":\"SMA\"}") };
    const ant: Part = .{ .need = "lte_ant", .label = "o2 antenna", .spec = try specOf(a, "{\"connector\":\"sma\",\"power_w\":0}") };
    const ups: Part = .{ .need = "ups", .label = "o3 UPS", .spec = try specOf(a, "{\"pins\":[\"GPIO2\",\"GPIO3\"],\"power_w\":1}") };
    const ok = try set(a, &p, &.{ lte, ant, ups });
    try t.expectEqual(Status.pass, worst(ok));
    try t.expectEqual(@as(usize, 3), ok.len);
    // a UPS on the same serial pins, an RP-SMA antenna, and more power than the budget
    const ups2: Part = .{ .need = "ups", .label = "o4 UPS", .spec = try specOf(a, "{\"pins\":[\"GPIO15\",\"GPIO3\"],\"power_w\":6}") };
    const rp: Part = .{ .need = "lte_ant", .label = "o5 antenna", .spec = try specOf(a, "{\"connector\":\"RP-SMA\"}") };
    const bad = try set(a, &p, &.{ lte, rp, ups2 });
    try t.expectEqual(Status.fail, worst(bad));
    var kinds: [3]bool = .{ false, false, false };
    for (bad) |c| if (c.status == .fail) {
        if (std.mem.eql(u8, c.kind, "pins")) kinds[0] = true;
        if (std.mem.eql(u8, c.kind, "power")) kinds[1] = true;
        if (std.mem.eql(u8, c.kind, "link")) kinds[2] = true;
    };
    try t.expect(kinds[0] and kinds[1] and kinds[2]);
    // nothing stated: unconfirmed, not passed
    const quiet: Part = .{ .need = "lte_ant", .label = "o6 antenna", .spec = &.{} };
    const ups3: Part = .{ .need = "ups", .label = "o7 UPS", .spec = try specOf(a, "{\"uses_pins\":true}") };
    const u = try set(a, &p, &.{ lte, quiet, ups3 });
    try t.expectEqual(Status.unconfirmed, worst(u));
}
