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
    /// How many of it the need takes (power counts each piece).
    qty: u32 = 1,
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

/// A stated number: finite only (a page's "nan" or "-inf" states nothing).
fn asNumber(v: SpecVal) ?f64 {
    const n: f64 = switch (v) {
        .num => |x| x,
        .text => |x| std.fmt.parseFloat(f64, std.mem.trim(u8, x, " ")) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}

/// Whether `want` asks for a number: a number, or text "<=N", ">=N", "<N", ">N".
fn numericWant(want: SpecVal) bool {
    return switch (want) {
        .num => true,
        .text => |w| for ([_][]const u8{ "<=", ">=", "<", ">" }) |op| {
            if (!std.mem.startsWith(u8, w, op)) continue;
            _ = std.fmt.parseFloat(f64, std.mem.trim(u8, w[op.len..], " ")) catch break false;
            break true;
        } else false,
        else => false,
    };
}

/// Whether a number can be read from `have` (or from an item of a list).
fn readsAsNumber(have: SpecVal) bool {
    if (asNumber(have) != null) return true;
    if (have == .list) for (have.list) |h| if (asNumber(.{ .text = h }) != null) return true;
    return false;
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
            if (have == .list) {
                for (have.list) |h| if (asNumber(.{ .text = h })) |m| if (m == n) return true;
                return false;
            }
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
        const stated: ?SpecVal = blk: {
            const h = project.specGet(part.spec, r.key) orelse break :blk null;
            // a negative draw states nothing (as the power check has it)
            if (std.mem.eql(u8, r.key, "power_w")) if (asNumber(h)) |n| if (n < 0) break :blk null;
            break :blk h;
        };
        if (stated) |have| {
            if (numericWant(r.val) and !readsAsNumber(have)) {
                // text a number can't be read from ("4.5 W", "5V"): not stated as a number
                try out.append(a, .{
                    .kind = "requires",
                    .need = need.id,
                    .status = .unconfirmed,
                    .detail = try std.fmt.allocPrint(a, "{s}: {s} wanted {s}, and it says {s}, which isn't a number to check", .{ part.label, r.key, want, try showVal(a, have) }),
                });
                continue;
            }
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
        const stated = (project.specGet(x.spec, "pins") orelse {
            if (project.specGet(x.spec, "uses_pins")) |u| if (u == .flag and u.flag) try out.append(a, .{
                .kind = "pins",
                .need = x.need,
                .status = .unconfirmed,
                .detail = try std.fmt.allocPrint(a, "{s} uses pins, but which ones isn't stated", .{x.label}),
            });
            continue;
        });
        const pins = pinList(a, stated) catch |e| switch (e) {
            error.NotPins => {
                try out.append(a, .{
                    .kind = "pins",
                    .need = x.need,
                    .status = .unconfirmed,
                    .detail = try std.fmt.allocPrint(a, "{s} states pins as {s}, not as pin names", .{ x.label, try showVal(a, stated) }),
                });
                continue;
            },
            else => |o| return o,
        };
        listed += 1;
        for (parts[i + 1 ..]) |y| {
            const other = pinsOf(y.spec) orelse continue;
            for (pins) |pin| for (0..other.len()) |k| if (std.ascii.eqlIgnoreCase(pin, other.at(k))) {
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
            if (powerTerm(x)) |term| {
                sum += term;
                continue;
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
        const ys = try showVal(a, yv.?);
        const st = linkStatus(xv.?, yv.?);
        try out.append(a, .{
            .kind = "link",
            .need = n.id,
            .status = st,
            .detail = if (st == .unconfirmed)
                try std.fmt.allocPrint(a, "{s}: {s} has {s}, {s} has {s}; {s} isn't a number to check", .{ l.via, x.label, xs, y.label, ys, if (readsAsNumber(xv.?)) ys else xs })
            else
                try std.fmt.allocPrint(a, "{s}: {s} has {s}, {s} has {s}", .{ l.via, x.label, xs, y.label, ys }),
        });
    };
    return out.items;
}

/// A part's stated pins, without allocating: a list of names, or one name
/// given as text. Null when none are stated or they aren't names.
pub const Pins = union(enum) {
    list: []const []const u8,
    one: []const u8,

    pub fn len(p: Pins) usize {
        return switch (p) {
            .list => |l| l.len,
            .one => 1,
        };
    }

    pub fn at(p: Pins, i: usize) []const u8 {
        return switch (p) {
            .list => |l| l[i],
            .one => |s| s,
        };
    }
};

pub fn pinsOf(spec: Spec) ?Pins {
    const v = project.specGet(spec, "pins") orelse return null;
    return switch (v) {
        .list => |l| .{ .list = l },
        .text => |s| .{ .one = s },
        else => null,
    };
}

/// Whether two parts' stated pins share a name (letter case aside): the
/// pins check's fail, for one pair.
pub fn pinsClash(x: Spec, y: Spec) bool {
    const px = pinsOf(x) orelse return false;
    const py = pinsOf(y) orelse return false;
    for (0..px.len()) |i| for (0..py.len()) |k| if (std.ascii.eqlIgnoreCase(px.at(i), py.at(k))) return true;
    return false;
}

/// A part's draw for the power budget: its stated watts times how many
/// pieces the need takes. Null when the watts aren't stated as a finite
/// number of 0 or more (a negative, "nan" or "-inf" draw states nothing).
pub fn powerTerm(x: Part) ?f64 {
    const w = project.specGet(x.spec, "power_w") orelse return null;
    const n = asNumber(w) orelse return null;
    if (n < 0) return null;
    return n * @as(f64, @floatFromInt(x.qty));
}

/// Two linked parts' values for the fact they must share: either side may
/// list what it comes with ("SMA" and ["SMA","RP-SMA"]). A number on one
/// side and text no number reads from on the other (5 and "5V") is
/// unconfirmed: there is nothing to compare.
pub fn linkStatus(xv: SpecVal, yv: SpecVal) Status {
    if (meets(xv, yv) or meets(yv, xv)) return .pass;
    if (readsAsNumber(xv) != readsAsNumber(yv)) return .unconfirmed;
    return .fail;
}

/// A part's pins as names: a list, or one name given as text.
fn pinList(a: Allocator, v: SpecVal) error{ NotPins, OutOfMemory }![]const []const u8 {
    return switch (v) {
        .list => |l| l,
        .text => |s| try a.dupe([]const u8, &.{s}),
        else => error.NotPins,
    };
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

test "audit_power_counts_each_piece_links_match_either_way_numbers_and_pins" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a,
        \\{"name":"p","purpose":"x","limits":{"power_budget_w":5},"needs":[
        \\ {"id":"servo","what":"servo","qty":4},
        \\ {"id":"hat","what":"HAT","links":[{"to":"ant","via":"connector"}]},
        \\ {"id":"ant","what":"antenna"}]}
    );
    // four servos at 4 W each are 16 W, over a 5 W budget
    const servo: Part = .{ .need = "servo", .label = "o1 servo", .spec = try specOf(a, "{\"power_w\":4}"), .qty = 4 };
    var found = false;
    for (try set(a, &p, &.{servo})) |c| if (std.mem.eql(u8, c.kind, "power")) {
        try t.expectEqual(Status.fail, c.status);
        found = true;
    };
    try t.expect(found);
    // an antenna that comes with either connector fits a SMA HAT
    const hat: Part = .{ .need = "hat", .label = "o2 HAT", .spec = try specOf(a, "{\"connector\":\"SMA\"}") };
    const both: Part = .{ .need = "ant", .label = "o3 antenna", .spec = try specOf(a, "{\"connector\":[\"SMA\",\"RP-SMA\"]}") };
    for (try set(a, &p, &.{ hat, both })) |c| if (std.mem.eql(u8, c.kind, "link")) try t.expectEqual(Status.pass, c.status);
    // a number wanted, a list stated that holds it
    const q = try plan(a,
        \\{"name":"q","purpose":"x","limits":{"power_budget_w":5},"needs":[{"id":"lora","what":"radio","requires":{"band":868,"power_w":"<=5","volts":5}}]}
    );
    const lora: Part = .{ .need = "lora", .label = "o4 radio", .spec = try specOf(a, "{\"band\":[\"868\",\"915\"],\"power_w\":\"4.5 W\",\"volts\":\"5V\"}") };
    const r = try requires(a, &q.needs[0], lora);
    try t.expectEqual(Status.pass, r[0].status);
    // text a number can't be read from: unconfirmed, not failed
    try t.expectEqual(Status.unconfirmed, r[1].status);
    try t.expectEqual(Status.unconfirmed, r[2].status);
    // nan, inf and negative power are no facts
    const weird: Part = .{ .need = "lora", .label = "o5 radio", .spec = try specOf(a, "{\"power_w\":\"-inf\"}") };
    try t.expectEqual(Status.unconfirmed, (try requires(a, &q.needs[0], weird))[1].status);
    // a negative draw meets no "<=5": it states nothing, as the power check has it
    for ([_][]const u8{ "{\"power_w\":-3}", "{\"power_w\":\"-0.5\"}" }) |sj| {
        const neg: Part = .{ .need = "lora", .label = "o5 radio", .spec = try specOf(a, sj) };
        const c = (try requires(a, &q.needs[0], neg))[1];
        try t.expectEqual(Status.unconfirmed, c.status);
        try t.expect(std.mem.indexOf(u8, c.detail, "not stated") != null);
    }
    for ([_][]const u8{ "{\"power_w\":\"nan\"}", "{\"power_w\":-3}" }) |sj| {
        const w: Part = .{ .need = "lora", .label = "o6 radio", .spec = try specOf(a, sj) };
        for (try set(a, &q, &.{w})) |c| if (std.mem.eql(u8, c.kind, "power")) try t.expectEqual(Status.unconfirmed, c.status);
    }
    // pins given as one string still count
    const one: Part = .{ .need = "hat", .label = "o7 HAT", .spec = try specOf(a, "{\"pins\":\"GPIO14\"}") };
    const two: Part = .{ .need = "ant", .label = "o8 board", .spec = try specOf(a, "{\"pins\":[\"GPIO14\"]}") };
    var clash = false;
    for (try set(a, &p, &.{ one, two })) |c| if (std.mem.eql(u8, c.kind, "pins") and c.status == .fail) {
        clash = true;
    };
    try t.expect(clash);
}

test "audit_a_link_between_a_number_and_text_no_number_reads_from_is_unconfirmed" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try plan(a,
        \\{"name":"p","purpose":"x","needs":[{"id":"hat","what":"HAT","links":[{"to":"psu","via":"volts"}]},{"id":"psu","what":"PSU"}]}
    );
    const cases = [_]struct { x: []const u8, y: []const u8, want: Status }{
        // a number against "5V": no number to compare
        .{ .x = "{\"volts\":5}", .y = "{\"volts\":\"5V\"}", .want = .unconfirmed },
        .{ .x = "{\"volts\":\"5V\"}", .y = "{\"volts\":5}", .want = .unconfirmed },
        .{ .x = "{\"volts\":[\"5\",\"12\"]}", .y = "{\"volts\":\"twelve\"}", .want = .unconfirmed },
        // numbers both: compared
        .{ .x = "{\"volts\":5}", .y = "{\"volts\":\"5\"}", .want = .pass },
        .{ .x = "{\"volts\":5}", .y = "{\"volts\":12}", .want = .fail },
        .{ .x = "{\"volts\":5}", .y = "{\"volts\":[\"3.3\",\"12\"]}", .want = .fail },
        // text both: compared as text
        .{ .x = "{\"volts\":\"SMA\"}", .y = "{\"volts\":\"RP-SMA\"}", .want = .fail },
    };
    for (cases) |c| {
        const x: Part = .{ .need = "hat", .label = "o1", .spec = try specOf(a, c.x) };
        const y: Part = .{ .need = "psu", .label = "o2", .spec = try specOf(a, c.y) };
        const checks = try set(a, &p, &.{ x, y });
        try t.expectEqual(@as(usize, 1), checks.len);
        try t.expectEqual(c.want, checks[0].status);
        if (c.want == .unconfirmed) try t.expect(std.mem.indexOf(u8, checks[0].detail, "isn't a number to check") != null);
    }
}
