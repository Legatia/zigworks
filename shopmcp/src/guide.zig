//! Guides: putting a set of parts together, step by step, with a check for
//! each step and the person's progress. One JSON file a guide,
//! `guides/NAME.json` in the state folder.
//!
//! The rules for marking a step are here, in code: a command check is done
//! only with the command's output (holding `expect`, when the step has one);
//! a safety step can't be skipped and is done only when the person says they
//! did it; a photo check needs a description of the photo or the person's
//! word. shopmcp runs no command: the agent runs them and passes the output.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");
const project = @import("project.zig");

pub const max_steps = 60;
pub const max_failures = 5;
pub const max_evidence = 2000;
pub const max_failure_text = 400;

pub const Level = enum { short, explain };
pub const CheckKind = enum { command, photo, owner };
pub const State = enum { todo, done, skipped, failed };
pub const EvidenceKind = enum { command_output, owner_said, photo };

pub const Check = struct {
    kind: CheckKind,
    /// Shown to the agent to run; shopmcp never runs it.
    command: []const u8 = "",
    /// Text the command's output must contain (case-sensitive); "" for any output.
    expect: []const u8 = "",
    /// What a photo or the person should show.
    see: []const u8 = "",
};

pub const Attempt = struct {
    at: i64,
    evidence_kind: EvidenceKind,
    text: []const u8,
    note: []const u8 = "",
};

pub const Step = struct {
    id: []const u8,
    title: []const u8,
    do: []const u8,
    why: []const u8 = "",
    /// The hazard this step guards against; "" for none.
    safety: []const u8 = "",
    /// An https address of the maker's document, or "own suggestion".
    source: []const u8,
    check: Check,
    // progress
    state: State = .todo,
    evidence_kind: ?EvidenceKind = null,
    evidence: []const u8 = "",
    note: []const u8 = "",
    at: i64 = 0,
    failures: []const Attempt = &.{},
};

pub const Guide = struct {
    name: []const u8,
    project: []const u8 = "",
    title: []const u8,
    level: Level = .short,
    steps: []Step,

    pub fn step(g: *const Guide, id: []const u8) ?*Step {
        for (g.steps) |*s| if (std.mem.eql(u8, s.id, id)) return s;
        return null;
    }
};

const Diag = project.Diag;
const bad = project.bad;
const text = project.text;

/// A step's id: 1 to 40 of a-z, 0-9 and '-'.
pub fn validId(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

fn enumOf(comptime E: type, s: []const u8) ?E {
    return std.meta.stringToEnum(E, s);
}

/// A step's source: an https address (no http, no user name), or the
/// words "own suggestion".
fn source(d: *Diag, a: Allocator, v: ?jv.Value, field: []const u8) ![]const u8 {
    const s = jv.str(v) orelse return bad(d, a, "{s} is missing: the https address of the maker's document the step comes from, or \"own suggestion\"", .{field});
    if (std.mem.eql(u8, s, "own suggestion")) return "own suggestion";
    if (!std.mem.startsWith(u8, s, "https://") or project.urlHost(s) == null) return bad(d, a, "{s} is an https address of the maker's document, or \"own suggestion\"", .{field});
    return a.dupe(u8, s);
}

/// A guide from `guide_save`'s arguments, or its file (`with_progress`).
pub fn fromJson(d: *Diag, a: Allocator, v: ?jv.Value, with_progress: bool) !Guide {
    const val = v orelse return bad(d, a, "no arguments", .{});
    if (val != .object) return bad(d, a, "the arguments are an object", .{});
    const name = jv.str(jv.get(val, "name")) orelse return bad(d, a, "name is missing", .{});
    if (!project.validName(name)) return bad(d, a, "name is 1 to 40 of a-z, 0-9 and -, such as lantern-build", .{});
    var g: Guide = .{
        .name = try a.dupe(u8, name),
        .title = try text(d, a, jv.get(val, "title"), "title", 200, true),
        .steps = &.{},
    };
    if (jv.get(val, "project")) |pv| {
        const p = jv.str(pv) orelse return bad(d, a, "project is a project's name", .{});
        if (!project.validName(p)) return bad(d, a, "project is a project's name: a-z, 0-9 and -", .{});
        g.project = try a.dupe(u8, p);
    }
    if (jv.get(val, "level")) |lv| {
        g.level = enumOf(Level, jv.str(lv) orelse "") orelse return bad(d, a, "level is short or explain", .{});
    }
    const steps = jv.arr(jv.get(val, "steps")) orelse return bad(d, a, "steps is missing: a list of steps", .{});
    if (steps.len == 0) return bad(d, a, "steps is empty", .{});
    if (steps.len > max_steps) return bad(d, a, "steps has more than {d} steps", .{max_steps});
    const out = try a.alloc(Step, steps.len);
    for (steps, 0..) |sv, i| {
        const id = jv.str(jv.get(sv, "id")) orelse return bad(d, a, "steps[{d}].id is missing", .{i});
        if (!validId(id)) return bad(d, a, "steps[{d}].id is 1 to 40 of a-z, 0-9 and -", .{i});
        for (out[0..i]) |prev| if (std.mem.eql(u8, prev.id, id)) return bad(d, a, "two steps have the id {s}", .{id});
        const f = try std.fmt.allocPrint(a, "steps.{s}", .{id});
        const cv = jv.get(sv, "check") orelse return bad(d, a, "{s}.check is missing: how the step is checked", .{f});
        const kind = enumOf(CheckKind, jv.str(jv.get(cv, "kind")) orelse "") orelse return bad(d, a, "{s}.check.kind is command, photo or owner", .{f});
        const c: Check = .{
            .kind = kind,
            .command = try text(d, a, jv.get(cv, "command"), try std.fmt.allocPrint(a, "{s}.check.command", .{f}), 500, false),
            .expect = try text(d, a, jv.get(cv, "expect"), try std.fmt.allocPrint(a, "{s}.check.expect", .{f}), 200, false),
            .see = try text(d, a, jv.get(cv, "see"), try std.fmt.allocPrint(a, "{s}.check.see", .{f}), 300, false),
        };
        if (kind == .command and c.command.len == 0) return bad(d, a, "{s}.check.command is missing: a command check names the command", .{f});
        if (kind != .command and (c.command.len > 0 or c.expect.len > 0)) return bad(d, a, "{s}.check: command and expect belong to a command check", .{f});
        if (kind == .photo and c.see.len == 0) return bad(d, a, "{s}.check.see is missing: what the photo should show", .{f});
        out[i] = .{
            .id = try a.dupe(u8, id),
            .title = try text(d, a, jv.get(sv, "title"), try std.fmt.allocPrint(a, "{s}.title", .{f}), 200, true),
            .do = try text(d, a, jv.get(sv, "do"), try std.fmt.allocPrint(a, "{s}.do", .{f}), 2000, true),
            .why = try text(d, a, jv.get(sv, "why"), try std.fmt.allocPrint(a, "{s}.why", .{f}), 1000, false),
            .safety = try text(d, a, jv.get(sv, "safety"), try std.fmt.allocPrint(a, "{s}.safety", .{f}), 500, false),
            .source = try source(d, a, jv.get(sv, "source"), try std.fmt.allocPrint(a, "{s}.source", .{f})),
            .check = c,
        };
        // a safety step is confirmed by the person who did it
        if (out[i].safety.len > 0 and kind != .owner) return bad(d, a, "{s}: a safety step's check is owner (the person confirms they did it)", .{f});
        if (with_progress) try progressFromJson(d, a, sv, &out[i]);
    }
    g.steps = out;
    return g;
}

fn progressFromJson(d: *Diag, a: Allocator, sv: jv.Value, s: *Step) !void {
    if (jv.str(jv.get(sv, "state"))) |st| s.state = enumOf(State, st) orelse return bad(d, a, "steps.{s}.state isn't one shopmcp writes", .{s.id});
    if (jv.str(jv.get(sv, "evidence_kind"))) |k| s.evidence_kind = enumOf(EvidenceKind, k) orelse return bad(d, a, "steps.{s}.evidence_kind isn't one shopmcp writes", .{s.id});
    s.evidence = clean(a, jv.str(jv.get(sv, "evidence")) orelse "", max_evidence);
    s.note = clean(a, jv.str(jv.get(sv, "note")) orelse "", 500);
    s.at = jv.int(jv.get(sv, "at")) orelse 0;
    if (jv.arr(jv.get(sv, "failures"))) |list| {
        const n = @min(list.len, max_failures);
        const out = try a.alloc(Attempt, n);
        for (list[list.len - n ..], 0..) |fv, i| {
            out[i] = .{
                .at = jv.int(jv.get(fv, "at")) orelse 0,
                .evidence_kind = enumOf(EvidenceKind, jv.str(jv.get(fv, "evidence_kind")) orelse "") orelse .owner_said,
                .text = clean(a, jv.str(jv.get(fv, "text")) orelse "", max_failure_text),
                .note = clean(a, jv.str(jv.get(fv, "note")) orelse "", 500),
            };
        }
        s.failures = out;
    }
}

/// `s` as data to keep: control characters become spaces (a tab and a line
/// break too: output is kept as one line), cut to `max` bytes at a
/// character's edge, with "…" when cut. Invalid UTF-8 becomes '?'.
pub fn clean(a: Allocator, s: []const u8, max: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var cut = false;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const ch: []const u8 = if (i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) s[i .. i + n] else "?";
        const step: usize = if (ch.len == 1 and ch[0] == '?' and s[i] != '?') 1 else n;
        if (out.items.len + ch.len > max) {
            cut = true;
            break;
        }
        if (ch.len == 1 and (ch[0] < 0x20 or ch[0] == 0x7f)) {
            if (out.items.len == 0 or out.items[out.items.len - 1] != ' ') out.append(a, ' ') catch return "";
        } else out.appendSlice(a, ch) catch return "";
        i += step;
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    if (cut) return std.fmt.allocPrint(a, "{s}…", .{trimmed}) catch trimmed;
    return trimmed;
}

/// Saving a guide again: a step keeps its progress when its id, its
/// `do`, whether it is a safety step, and its check (kind, command,
/// expect, see) are all the same; the others start again, so a mark is
/// never kept under a rule it wasn't made under.
pub fn keepProgress(new: *Guide, old: *const Guide) usize {
    var kept: usize = 0;
    for (new.steps) |*s| {
        const o = old.step(s.id) orelse continue;
        if (!std.mem.eql(u8, o.do, s.do)) continue;
        if (!std.mem.eql(u8, o.safety, s.safety)) continue;
        if (o.check.kind != s.check.kind) continue;
        if (!std.mem.eql(u8, o.check.command, s.check.command)) continue;
        if (!std.mem.eql(u8, o.check.expect, s.check.expect)) continue;
        if (!std.mem.eql(u8, o.check.see, s.check.see)) continue;
        s.state = o.state;
        s.evidence_kind = o.evidence_kind;
        s.evidence = o.evidence;
        s.note = o.note;
        s.at = o.at;
        s.failures = o.failures;
        if (o.state != .todo or o.failures.len > 0) kept += 1;
    }
    return kept;
}

/// Done, or skipped (a safety step can't be).
pub fn finished(s: *const Step) bool {
    return s.state == .done or (s.state == .skipped and s.safety.len == 0);
}

pub fn doneCount(g: *const Guide) usize {
    var n: usize = 0;
    for (g.steps) |*s| {
        if (finished(s)) n += 1;
    }
    return n;
}

pub fn next(g: *const Guide) ?*Step {
    for (g.steps) |*s| if (!finished(s)) return s;
    return null;
}

pub fn resetStep(s: *Step) void {
    s.state = .todo;
    s.evidence_kind = null;
    s.evidence = "";
    s.note = "";
    s.at = 0;
    s.failures = &.{};
}

pub const Mark = struct {
    result: enum { done, failed, skipped },
    evidence_kind: ?EvidenceKind = null,
    evidence: []const u8 = "",
    note: []const u8 = "",
    at: i64 = 0,
};

pub const Outcome = union(enum) {
    /// Marked as asked.
    marked: State,
    /// A done that the check didn't pass: recorded as failed, with why.
    check_failed: []const u8,
    /// Not recorded at all, with why.
    refused: []const u8,
};

fn addFailure(a: Allocator, s: *Step, m: Mark) !void {
    const keep = @min(s.failures.len, max_failures - 1);
    const out = try a.alloc(Attempt, keep + 1);
    @memcpy(out[0..keep], s.failures[s.failures.len - keep ..]);
    out[keep] = .{ .at = m.at, .evidence_kind = m.evidence_kind orelse .owner_said, .text = clean(a, m.evidence, max_failure_text), .note = clean(a, m.note, 500) };
    s.failures = out;
}

fn setState(a: Allocator, s: *Step, st: State, m: Mark) void {
    s.state = st;
    s.evidence_kind = m.evidence_kind;
    s.evidence = clean(a, m.evidence, max_evidence);
    s.note = clean(a, m.note, 500);
    s.at = m.at;
}

/// The marking rules. `s` is changed for `.marked` and `.check_failed`.
pub fn mark(a: Allocator, s: *Step, m: Mark) !Outcome {
    switch (m.result) {
        .skipped => {
            if (s.safety.len > 0) return .{ .refused = try std.fmt.allocPrint(a, "{s} is a safety step ({s}): it can't be skipped. It is done when the person says they did it.", .{ s.id, s.safety }) };
            setState(a, s, .skipped, m);
            return .{ .marked = .skipped };
        },
        .failed => {
            if (m.evidence_kind == null or std.mem.trim(u8, m.evidence, " \t\r\n").len == 0) return .{ .refused = "a failed attempt needs its evidence: the command's output, or what the person said or what the photo shows" };
            try addFailure(a, s, m);
            setState(a, s, .failed, m);
            return .{ .marked = .failed };
        },
        .done => {
            const kind = m.evidence_kind orelse return .{ .refused = "done needs evidence: the command's output, what the person said, or what the photo shows" };
            if (std.mem.trim(u8, m.evidence, " \t\r\n").len == 0) return .{ .refused = "the evidence is empty" };
            if (s.safety.len > 0) {
                if (kind != .owner_said) return .{ .refused = try std.fmt.allocPrint(a, "{s} is a safety step: it is done only when the person says they did it (evidence kind owner_said)", .{s.id}) };
                setState(a, s, .done, m);
                return .{ .marked = .done };
            }
            switch (s.check.kind) {
                .command => {
                    const passed = kind == .command_output and (s.check.expect.len == 0 or std.mem.indexOf(u8, m.evidence, s.check.expect) != null);
                    if (!passed) {
                        try addFailure(a, s, m);
                        setState(a, s, .failed, m);
                        const why = if (kind != .command_output)
                            try std.fmt.allocPrint(a, "the check is the command `{s}`: it is passed only by its output (evidence kind command_output)", .{s.check.command})
                        else
                            try std.fmt.allocPrint(a, "the output of `{s}` doesn't contain \"{s}\"", .{ s.check.command, s.check.expect });
                        return .{ .check_failed = why };
                    }
                    setState(a, s, .done, m);
                    return .{ .marked = .done };
                },
                .photo => {
                    if (kind != .photo and kind != .owner_said) return .{ .refused = try std.fmt.allocPrint(a, "{s} is checked by a photo: the evidence is what the photo shows (photo) or the person's word (owner_said)", .{s.id}) };
                    setState(a, s, .done, m);
                    return .{ .marked = .done };
                },
                .owner => {
                    if (kind != .owner_said and kind != .photo) return .{ .refused = try std.fmt.allocPrint(a, "{s} is checked by the person: the evidence is what they said (owner_said) or a photo", .{s.id}) };
                    setState(a, s, .done, m);
                    return .{ .marked = .done };
                },
            }
        },
    }
}

/// Whether a project has a part with power or a lithium cell in it: a need
/// or a thing the household has whose words name one, or a power budget.
pub fn hasPowerParts(p: *const project.Project) bool {
    if (p.power_budget_w != null) return true;
    const words = [_][]const u8{ "battery", "batteries", "lithium", "li-ion", "lipo", "li-po", "18650", "ups", "power supply", "charger", "mains", "cell" };
    for (p.needs) |n| for (words) |w| if (containsWord(n.what, w)) return true;
    for (p.have) |h| for (words) |w| if (containsWord(h.what, w)) return true;
    return false;
}

fn containsWord(hay: []const u8, w: []const u8) bool {
    var i: usize = 0;
    while (std.ascii.findIgnoreCasePos(hay, i, w)) |at| {
        const before = at == 0 or !std.ascii.isAlphanumeric(hay[at - 1]);
        const end = at + w.len;
        const after = end >= hay.len or !std.ascii.isAlphanumeric(hay[end]);
        if (before and after) return true;
        i = at + 1;
    }
    return false;
}

pub fn hasSafetyStep(g: *const Guide) bool {
    for (g.steps) |s| if (s.safety.len > 0) return true;
    return false;
}

// ---- writing ----

pub fn writeCheck(s: *std.json.Stringify, c: Check) !void {
    try s.beginObject();
    try s.objectField("kind");
    try s.write(@tagName(c.kind));
    if (c.command.len > 0) {
        try s.objectField("command");
        try s.write(c.command);
    }
    if (c.expect.len > 0) {
        try s.objectField("expect");
        try s.write(c.expect);
    }
    if (c.see.len > 0) {
        try s.objectField("see");
        try s.write(c.see);
    }
    try s.endObject();
}

pub fn writeStep(s: *std.json.Stringify, st: *const Step, with_progress: bool) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(st.id);
    try s.objectField("title");
    try s.write(st.title);
    try s.objectField("do");
    try s.write(st.do);
    if (st.why.len > 0) {
        try s.objectField("why");
        try s.write(st.why);
    }
    if (st.safety.len > 0) {
        try s.objectField("safety");
        try s.write(st.safety);
    }
    try s.objectField("source");
    try s.write(st.source);
    try s.objectField("check");
    try writeCheck(s, st.check);
    if (with_progress) {
        try s.objectField("state");
        try s.write(@tagName(st.state));
        if (st.evidence_kind) |k| {
            try s.objectField("evidence_kind");
            try s.write(@tagName(k));
        }
        if (st.evidence.len > 0) {
            try s.objectField("evidence");
            try s.write(st.evidence);
        }
        if (st.note.len > 0) {
            try s.objectField("note");
            try s.write(st.note);
        }
        if (st.at != 0) {
            try s.objectField("at");
            try s.write(st.at);
        }
        if (st.failures.len > 0) {
            try s.objectField("failures");
            try s.beginArray();
            for (st.failures) |f| {
                try s.beginObject();
                try s.objectField("at");
                try s.write(f.at);
                try s.objectField("evidence_kind");
                try s.write(@tagName(f.evidence_kind));
                try s.objectField("text");
                try s.write(f.text);
                if (f.note.len > 0) {
                    try s.objectField("note");
                    try s.write(f.note);
                }
                try s.endObject();
            }
            try s.endArray();
        }
    }
    try s.endObject();
}

pub fn write(s: *std.json.Stringify, g: *const Guide) !void {
    try s.beginObject();
    try s.objectField("name");
    try s.write(g.name);
    if (g.project.len > 0) {
        try s.objectField("project");
        try s.write(g.project);
    }
    try s.objectField("title");
    try s.write(g.title);
    try s.objectField("level");
    try s.write(@tagName(g.level));
    try s.objectField("steps");
    try s.beginArray();
    for (g.steps) |*st| try writeStep(s, st, true);
    try s.endArray();
    try s.endObject();
}

pub fn toJson(a: Allocator, g: *const Guide) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_1 } };
    try write(&s, g);
    return aw.written();
}

// ---- tests ----

const t = std.testing;

fn parse(a: Allocator, json: []const u8) !Guide {
    var d: Diag = .{};
    return fromJson(&d, a, jv.parse(a, json), false) catch |e| {
        std.debug.print("{s}\n", .{d.what});
        return e;
    };
}

const sample =
    \\{"name":"kit","title":"Put the kit together","steps":[
    \\ {"id":"power-off","title":"Power off","do":"Shut the Pi down and unplug it.","safety":"seating a board on a live header can short it","source":"own suggestion","check":{"kind":"owner","see":"the Pi's red light is off"}},
    \\ {"id":"modem-seen","title":"The modem is seen","do":"Connect the HAT by USB and list the serial ports.","source":"https://www.waveshare.com/wiki/SIM7600G-H_4G_HAT_(B)","check":{"kind":"command","command":"ls /dev/ttyUSB*","expect":"ttyUSB2"}},
    \\ {"id":"any-output","title":"USB list","do":"List USB devices.","source":"own suggestion","check":{"kind":"command","command":"lsusb"}},
    \\ {"id":"antenna-photo","title":"Antenna","do":"Fit the antenna.","source":"own suggestion","check":{"kind":"photo","see":"the antenna screwed on the MAIN socket"}}]}
;

test "a_command_check_passes_only_on_output_holding_expect_and_records_failures" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try parse(a, sample);
    const s = g.step("modem-seen").?;
    // the person's word doesn't pass a command check: recorded as failed
    const o1 = try mark(a, s, .{ .result = .done, .evidence_kind = .owner_said, .evidence = "it works", .at = 1 });
    try t.expect(o1 == .check_failed);
    try t.expectEqual(State.failed, s.state);
    try t.expectEqual(@as(usize, 1), s.failures.len);
    // output without the expected text
    const o2 = try mark(a, s, .{ .result = .done, .evidence_kind = .command_output, .evidence = "ls: cannot access '/dev/ttyUSB*': No such file or directory", .at = 2 });
    try t.expect(std.mem.indexOf(u8, o2.check_failed, "doesn't contain \"ttyUSB2\"") != null);
    try t.expectEqual(@as(usize, 2), s.failures.len);
    // case matters
    try t.expect((try mark(a, s, .{ .result = .done, .evidence_kind = .command_output, .evidence = "/dev/TTYUSB2", .at = 3 })) == .check_failed);
    // the expected text: done, and the failures stay for later reading
    const o3 = try mark(a, s, .{ .result = .done, .evidence_kind = .command_output, .evidence = "/dev/ttyUSB0  /dev/ttyUSB1  /dev/ttyUSB2  /dev/ttyUSB3", .at = 4 });
    try t.expectEqual(State.done, o3.marked);
    try t.expectEqual(@as(usize, 3), s.failures.len);
    // no expect: any output passes, an empty one doesn't
    const any = g.step("any-output").?;
    try t.expect((try mark(a, any, .{ .result = .done, .evidence_kind = .command_output, .evidence = "  " })) == .refused);
    try t.expectEqual(State.done, (try mark(a, any, .{ .result = .done, .evidence_kind = .command_output, .evidence = "Bus 001 Device 002" })).marked);
}

test "a_safety_step_cant_be_skipped_and_needs_the_persons_word" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try parse(a, sample);
    const s = g.step("power-off").?;
    try t.expect((try mark(a, s, .{ .result = .skipped, .evidence_kind = .owner_said, .evidence = "skip it" })) == .refused);
    try t.expectEqual(State.todo, s.state);
    try t.expect((try mark(a, s, .{ .result = .done, .evidence_kind = .photo, .evidence = "a photo of a Pi" })) == .refused);
    try t.expect((try mark(a, s, .{ .result = .done, .evidence_kind = .command_output, .evidence = "poweroff" })) == .refused);
    try t.expectEqual(State.todo, s.state);
    try t.expectEqual(State.done, (try mark(a, s, .{ .result = .done, .evidence_kind = .owner_said, .evidence = "I shut it down and pulled the plug" })).marked);
    // a step that isn't a safety step may be skipped; next passes over it
    const p = g.step("antenna-photo").?;
    try t.expectEqual(State.skipped, (try mark(a, p, .{ .result = .skipped })).marked);
    try t.expectEqualStrings("modem-seen", next(&g).?.id);
    try t.expectEqual(@as(usize, 2), doneCount(&g));
    // a safety step's check is the person's: anything else is refused on save
    var d: Diag = .{};
    try t.expectError(error.Bad, fromJson(&d, a, jv.parse(a, "{\"name\":\"k\",\"title\":\"t\",\"steps\":[{\"id\":\"a\",\"title\":\"t\",\"do\":\"d\",\"safety\":\"x\",\"source\":\"own suggestion\",\"check\":{\"kind\":\"command\",\"command\":\"true\"}}]}"), false));
    try t.expect(std.mem.indexOf(u8, d.what, "a safety step's check is owner") != null);
}

test "a_photo_check_takes_a_photo_or_the_persons_word" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try parse(a, sample);
    const s = g.step("antenna-photo").?;
    try t.expect((try mark(a, s, .{ .result = .done, .evidence_kind = .command_output, .evidence = "ok" })) == .refused);
    try t.expectEqual(State.done, (try mark(a, s, .{ .result = .done, .evidence_kind = .photo, .evidence = "an antenna on the socket marked MAIN" })).marked);
}

test "progress_survives_a_save_when_the_step_is_unchanged_and_reset_clears_it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old = try parse(a, sample);
    _ = try mark(a, old.step("power-off").?, .{ .result = .done, .evidence_kind = .owner_said, .evidence = "done" });
    _ = try mark(a, old.step("any-output").?, .{ .result = .done, .evidence_kind = .command_output, .evidence = "Bus 001" });
    // through the file and back
    var d: Diag = .{};
    const back = try fromJson(&d, a, jv.parse(a, try toJson(a, &old)), true);
    try t.expectEqual(State.done, back.step("any-output").?.state);
    // any-output's text changes: it starts again; power-off keeps its done
    const changed = try std.mem.replaceOwned(u8, a, sample, "List USB devices.", "List the USB devices with lsusb.");
    var new = try parse(a, changed);
    try t.expectEqual(@as(usize, 1), keepProgress(&new, &back));
    try t.expectEqual(State.done, new.step("power-off").?.state);
    try t.expectEqual(State.todo, new.step("any-output").?.state);
    resetStep(new.step("power-off").?);
    try t.expectEqual(State.todo, new.step("power-off").?.state);
    try t.expectEqualStrings("power-off", next(&new).?.id);
}

test "the_failure_history_keeps_the_last_five_and_evidence_is_cleaned_and_capped" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try parse(a, sample);
    const s = g.step("modem-seen").?;
    for (0..8) |i| _ = try mark(a, s, .{ .result = .failed, .evidence_kind = .command_output, .evidence = try std.fmt.allocPrint(a, "try {d}\n\tline two\x1b[31m", .{i}), .at = @intCast(i) });
    try t.expectEqual(@as(usize, max_failures), s.failures.len);
    try t.expectEqualStrings("try 3 line two [31m", s.failures[0].text);
    try t.expectEqual(@as(i64, 7), s.failures[4].at);
    const long = try a.alloc(u8, 5000);
    @memset(long, 'x');
    _ = try mark(a, s, .{ .result = .failed, .evidence_kind = .command_output, .evidence = long });
    try t.expect(s.failures[4].text.len <= max_failure_text + "…".len);
    try t.expect(std.mem.endsWith(u8, s.failures[4].text, "…"));
    try t.expect(s.evidence.len <= max_evidence + "…".len);
    try t.expectEqualStrings("a b", clean(a, "a\r\n\x00b", 100));
    try t.expectEqualStrings("ok?", clean(a, "ok\xff", 100));
}

test "a_guide_is_checked_on_the_way_in" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { patch: []const u8, says: []const u8 }{
        .{ .patch = "\"id\":\"Power Off\"", .says = "id is 1 to 40" },
        .{ .patch = "\"source\":\"http://example.com/doc\"", .says = "an https address of the maker's document" },
        .{ .patch = "\"source\":\"the wiki\"", .says = "an https address of the maker's document" },
        .{ .patch = "\"do\":\"line\\nbreak\"", .says = "control character" },
        .{ .patch = "\"check\":{\"kind\":\"command\"}", .says = "a command check names the command" },
        .{ .patch = "\"check\":{\"kind\":\"photo\"}", .says = "what the photo should show" },
        .{ .patch = "\"check\":{\"kind\":\"owner\",\"expect\":\"x\"}", .says = "belong to a command check" },
        .{ .patch = "\"check\":{\"kind\":\"run\"}", .says = "check.kind is command, photo or owner" },
    };
    const base = [_][2][]const u8{
        .{ "id", "\"a\"" },     .{ "title", "\"t\"" },                     .{ "do", "\"d\"" },
        .{ "source", "\"own suggestion\"" }, .{ "check", "{\"kind\":\"owner\"}" },
    };
    for (cases) |c| {
        // the base step with the case's one field in place of its own
        var step_json: std.ArrayList(u8) = .empty;
        try step_json.appendSlice(a, c.patch);
        for (base) |f| {
            const key = try std.fmt.allocPrint(a, "\"{s}\":", .{f[0]});
            if (std.mem.startsWith(u8, c.patch, key)) continue;
            try step_json.print(a, ",{s}{s}", .{ key, f[1] });
        }
        const json = try std.fmt.allocPrint(a, "{{\"name\":\"k\",\"title\":\"t\",\"steps\":[{{{s}}}]}}", .{step_json.items});
        var d: Diag = .{};
        const v = jv.parse(a, json) orelse {
            std.debug.print("not json: {s}\n", .{json});
            return error.TestBadJson;
        };
        try t.expectError(error.Bad, fromJson(&d, a, v, false));
        if (std.mem.indexOf(u8, d.what, c.says) == null) {
            std.debug.print("want '{s}' in '{s}'\n", .{ c.says, d.what });
            return error.TestUnexpectedResult;
        }
    }
    var d: Diag = .{};
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"name\":\"k\",\"title\":\"t\",\"steps\":[");
    for (0..61) |i| try many.print(a, "{s}{{\"id\":\"s{d}\",\"title\":\"t\",\"do\":\"d\",\"source\":\"own suggestion\",\"check\":{{\"kind\":\"owner\"}}}}", .{ if (i > 0) "," else "", i });
    try many.appendSlice(a, "]}");
    try t.expectError(error.Bad, fromJson(&d, a, jv.parse(a, many.items), false));
    try t.expect(std.mem.indexOf(u8, d.what, "more than 60 steps") != null);
}

test "power_or_lithium_parts_are_noticed_in_a_project" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const with = try project.planFromJson(&d, a, jv.parse(a, "{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"u\",\"what\":\"UPS HAT with two 18650 cells\"}]}"));
    try t.expect(hasPowerParts(&with));
    const without = try project.planFromJson(&d, a, jv.parse(a, "{\"name\":\"p\",\"purpose\":\"x\",\"needs\":[{\"id\":\"c\",\"what\":\"Cupsholder\"}]}"));
    try t.expect(!hasPowerParts(&without));
}

test "audit_a_resave_that_makes_a_step_safety_or_changes_its_check_starts_it_again" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old = try parse(a, sample);
    _ = try mark(a, old.step("any-output").?, .{ .result = .done, .evidence_kind = .command_output, .evidence = "bash: error" });
    try t.expectEqual(State.done, old.step("any-output").?.state);
    // the same id and text, now a safety step with an owner check: its done can't stand
    const safety = try std.mem.replaceOwned(u8, a, sample,
        \\"source":"own suggestion","check":{"kind":"command","command":"lsusb"}}
    ,
        \\"safety":"a live header shorts","source":"own suggestion","check":{"kind":"owner","see":"unplugged"}}
    );
    var new = try parse(a, safety);
    _ = keepProgress(&new, &old);
    try t.expectEqual(State.todo, new.step("any-output").?.state);
    // the same step with an expect added: the old output was never held against it
    const expect = try std.mem.replaceOwned(u8, a, sample, "\"command\":\"lsusb\"}", "\"command\":\"lsusb\",\"expect\":\"1e0e\"}");
    var new2 = try parse(a, expect);
    _ = keepProgress(&new2, &old);
    try t.expectEqual(State.todo, new2.step("any-output").?.state);
    // a step skipped while it wasn't a safety step, then saved as one: it can't stay skipped
    const plain = try std.mem.replaceOwned(u8, a, sample, "\"safety\":\"seating a board on a live header can short it\",", "");
    var before = try parse(a, plain);
    try t.expectEqual(State.skipped, (try mark(a, before.step("power-off").?, .{ .result = .skipped })).marked);
    var after = try parse(a, sample);
    _ = keepProgress(&after, &before);
    try t.expectEqual(State.todo, after.step("power-off").?.state);
    // the person's yes was to what they were shown: a new `see` asks again
    var seen = try parse(a, sample);
    _ = try mark(a, seen.step("power-off").?, .{ .result = .done, .evidence_kind = .owner_said, .evidence = "the light is off" });
    var same_see = try parse(a, sample);
    _ = keepProgress(&same_see, &seen);
    try t.expectEqual(State.done, same_see.step("power-off").?.state);
    var new_see = try parse(a, try std.mem.replaceOwned(u8, a, sample, "the Pi's red light is off", "the Pi's cable is out"));
    _ = keepProgress(&new_see, &seen);
    try t.expectEqual(State.todo, new_see.step("power-off").?.state);
}
