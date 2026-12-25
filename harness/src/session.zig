//! The log as the session view: a run read back from the action log — the
//! message it started with, its model calls, its tool calls with the
//! gate's decisions, its helpers, its posts, and how it ended. `/session`,
//! `harness log runs` and `harness log session` read it; apps (gap 8) get
//! `raw`'s lines.
const std = @import("std");
const jv = @import("jv.zig");
const util = @import("util.zig");
const outside_mod = @import("outside.zig");
const Io = std.Io;

/// One run, from its lines in the log.
pub const RunInfo = struct {
    rid: u64,
    time: []const u8,
    /// The log's own name for it ("chat", "task morning", "chat/h1").
    label: []const u8,
    /// What it is called where it is shown (`title`).
    title: []const u8,
    /// What started it; "owner" too for a run of a schedule, a trigger or
    /// a goal that the owner started by hand (/trigger run).
    by: []const u8,
    conversation: []const u8,
    /// The run that delegated it (a helper).
    parent: ?u64 = null,
    steps: ?i64 = null,
    /// How it ended: "answered", or why it ended early; "" while the log
    /// has no end for it (a brief, or one still going).
    end: []const u8 = "",
};

/// A log line that reads as JSON, with what every line has.
const Line = struct {
    v: jv.Value,
    raw: []const u8,
    seq: u64,
    rid: ?u64,
    kind: []const u8,
};

fn parse(a: std.mem.Allocator, text: []const u8) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |text_line| {
        if (text_line.len == 0) continue;
        const v = jv.parse(a, text_line) orelse continue;
        const seq = jv.int(jv.get(v, "seq")) orelse continue;
        try out.append(a, .{
            .v = v,
            .raw = text_line,
            .seq = @intCast(@max(0, seq)),
            .rid = if (jv.int(jv.get(v, "rid"))) |r| @as(u64, @intCast(@max(0, r))) else null,
            .kind = jv.str(jv.get(v, "kind")) orelse "",
        });
    }
    return out.items;
}

/// A string field as the log keeps it: the text, or for a private line
/// its size only.
fn field(a: std.mem.Allocator, v: jv.Value, name: []const u8) []const u8 {
    const x = jv.get(v, name) orelse return "";
    if (jv.str(x)) |s| return s;
    if (jv.int(jv.get(x, "bytes"))) |n| return std.fmt.allocPrint(a, "(private, {d} bytes)", .{n}) catch "(private)";
    return "";
}

/// The word the pages have for what starts runs by itself, by its `by`
/// ("schedule:morning"), and its name.
pub const Started = struct {
    word: []const u8,
    name: []const u8,

    pub fn of(by: []const u8) ?Started {
        const colon = std.mem.indexOfScalar(u8, by, ':') orelse return null;
        const words = [_][2][]const u8{ .{ "schedule", "Schedule" }, .{ "trigger", "Trigger" }, .{ "goal", "Goal" }, .{ "workflow", "Workflow" }, .{ "app", "App" } };
        for (words) |w| if (std.mem.eql(u8, by[0..colon], w[0])) return .{ .word = w[1], .name = by[colon + 1 ..] };
        return null;
    }
};

/// What a run is called where it is shown: a schedule's, a goal's, a
/// trigger's, a workflow's and an app's own run by that word and its name
/// ("Schedule: morning"), any other as the log has it.
pub fn title(a: std.mem.Allocator, label: []const u8, by: []const u8) ![]const u8 {
    const s = Started.of(by) orelse return label;
    const space = std.mem.indexOfScalar(u8, label, ' ') orelse return label;
    const kind = label[0..space];
    const of = label[space + 1 ..];
    // (a workflow's label has its instance: "workflow 12/ask")
    if (!std.mem.eql(u8, kind, "workflow") and !std.mem.eql(u8, of, s.name)) return label;
    for ([_][]const u8{ "task", "brief", "goal", "trigger", "poll", "workflow", "app" }) |k|
        if (std.mem.eql(u8, kind, k)) return std.fmt.allocPrint(a, "{s}: {s}", .{ s.word, s.name });
    if (std.mem.eql(u8, kind, "test")) return std.fmt.allocPrint(a, "{s} test: {s}", .{ s.word, s.name });
    return label;
}

/// The run a log line belongs to: its `rid`, which stands right after its
/// `kind`. Null: no run's.
fn ridOf(line: []const u8) ?u64 {
    const kind = std.mem.indexOf(u8, line, ",\"kind\":\"") orelse return null;
    const from = kind + ",\"kind\":\"".len;
    const end = std.mem.indexOfScalarPos(u8, line, from, '"') orelse return null;
    const head = "\",\"rid\":";
    if (!std.mem.startsWith(u8, line[end..], head)) return null;
    const digits = line[end + head.len ..];
    const n = std.mem.indexOfAny(u8, digits, ",}") orelse return null;
    return std.fmt.parseInt(u64, digits[0..n], 10) catch null;
}

fn seqOf(line: []const u8) ?u64 {
    const head = "{\"seq\":";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const comma = std.mem.indexOfScalarPos(u8, line, head.len, ',') orelse return null;
    return std.fmt.parseInt(u64, line[head.len..comma], 10) catch null;
}

/// `lines` of the log as the pages get them: a run's with the run's title
/// as its `run`, its first with who started it as its `by`. The runs'
/// first lines are looked for in `text`; a run whose first line isn't there
/// keeps the log's name for it.
pub fn titled(a: std.mem.Allocator, text: []const u8, lines: []const []const u8) ![]const []const u8 {
    const First = struct { title: []const u8 = "", by: []const u8 = "" };
    var firsts: std.AutoHashMapUnmanaged(u64, First) = .empty;
    for (lines) |l| if (ridOf(l)) |rid| try firsts.put(a, rid, .{});
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const rid = ridOf(l) orelse continue;
        if (seqOf(l) != rid) continue;
        const first = firsts.getPtr(rid) orelse continue;
        const v = jv.parse(a, l) orelse continue;
        first.* = .{ .title = try title(a, field(a, v, "run"), field(a, v, "by")), .by = starter(a, v) };
    }
    const out = try a.alloc([]const u8, lines.len);
    for (lines, out) |l, *o| {
        o.* = l;
        const rid = ridOf(l) orelse continue;
        const first = firsts.get(rid) orelse continue;
        if (first.title.len == 0) continue;
        // the line's own fields come before any words in it, so the first
        // `run` is the run's
        const run = value(l, "run", 0) orelse continue;
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, l[0..run.from]);
        try util.jsonString(&line, a, first.title);
        var rest = run.to;
        if (seqOf(l) == rid) if (value(l, "by", rest)) |by| if (by.key == rest) {
            try line.appendSlice(a, l[rest..by.from]);
            try util.jsonString(&line, a, first.by);
            rest = by.to;
            if (value(l, "started_by", rest)) |hand| if (hand.key == rest) {
                rest = hand.to;
            };
        };
        try line.appendSlice(a, l[rest..]);
        o.* = line.items;
    }
    return out;
}

/// Where the string field `name` of a line stands, looked for from `at`:
/// its comma, its value's first quote and what comes after its last.
fn value(line: []const u8, comptime name: []const u8, at: usize) ?struct { key: usize, from: usize, to: usize } {
    const head = ",\"" ++ name ++ "\":";
    const key = std.mem.indexOfPos(u8, line, at, head ++ "\"") orelse return null;
    var i = key + head.len + 1;
    while (i < line.len) : (i += 1) switch (line[i]) {
        '\\' => i += 1,
        '"' => return .{ .key = key, .from = key + head.len, .to = i + 1 },
        else => {},
    };
    return null;
}

/// Who started the run of `v`, its first line: `by`, or the owner when it
/// was started by hand.
fn starter(a: std.mem.Allocator, v: jv.Value) []const u8 {
    const hand = field(a, v, "started_by");
    return if (hand.len > 0) hand else field(a, v, "by");
}

/// The runs in the log `text`, oldest first.
pub fn runs(a: std.mem.Allocator, text: []const u8) ![]RunInfo {
    const lines = try parse(a, text);
    var out: std.ArrayList(RunInfo) = .empty;
    for (lines) |l| {
        const rid = l.rid orelse continue;
        if (rid == l.seq) {
            try out.append(a, .{
                .rid = rid,
                .time = field(a, l.v, "time"),
                .label = field(a, l.v, "run"),
                .title = try title(a, field(a, l.v, "run"), field(a, l.v, "by")),
                .by = starter(a, l.v),
                .conversation = field(a, l.v, "conversation"),
                .parent = if (jv.int(jv.get(l.v, "parent"))) |p| @as(u64, @intCast(@max(0, p))) else null,
            });
            continue;
        }
        // a turn's last line: its steps and why it ended
        if (!std.mem.eql(u8, l.kind, "turn") or jv.get(l.v, "steps") == null) continue;
        var i = out.items.len;
        while (i > 0) {
            i -= 1;
            if (out.items[i].rid != rid) continue;
            out.items[i].steps = jv.int(jv.get(l.v, "steps"));
            const why = field(a, l.v, "ended_by");
            out.items[i].end = if (why.len > 0) why else "answered";
            break;
        }
    }
    return out.items;
}

/// The rid of the `back`-th last run (1: the last) that reported to
/// `conversation`, helpers left out.
pub fn lastRunIn(a: std.mem.Allocator, text: []const u8, conversation: []const u8, back: usize) !?u64 {
    const all = try runs(a, text);
    var n: usize = 0;
    var i = all.len;
    while (i > 0) {
        i -= 1;
        const r = all[i];
        if (r.parent != null or !std.mem.eql(u8, r.conversation, conversation)) continue;
        n += 1;
        if (n == back) return r.rid;
    }
    return null;
}

/// A line per run, the last `n`: id, time, title, who started it, its
/// conversation, its steps, how it ended (`harness log runs`).
pub fn runsText(a: std.mem.Allocator, text: []const u8, n: usize) ![]const u8 {
    const all = try runs(a, text);
    var out: std.ArrayList(u8) = .empty;
    for (all[all.len -| n ..]) |r| {
        try out.print(a, "{d}  {s}  {s}  by {s}  in {s}", .{ r.rid, r.time, r.title, if (r.by.len > 0) r.by else "?", if (r.conversation.len > 0) r.conversation else "-" });
        if (r.steps) |s| try out.print(a, "  {d} step{s}", .{ s, if (s == 1) "" else "s" });
        if (r.end.len > 0) try out.print(a, "  {s}", .{r.end});
        try out.append(a, '\n');
    }
    return out.items;
}

/// The lines of run `rid` and of the helpers it delegated, as they are.
pub fn raw(a: std.mem.Allocator, text: []const u8, rid: u64) ![]const u8 {
    const lines = try parse(a, text);
    const mine = try members(a, lines, rid);
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| if (l.rid) |r| if (has(mine, r)) {
        try out.appendSlice(a, l.raw);
        try out.append(a, '\n');
    };
    return out.items;
}

/// `rid` and the rids of the helpers it delegated.
fn members(a: std.mem.Allocator, lines: []const Line, rid: u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    try out.append(a, rid);
    for (lines) |l| {
        const r = l.rid orelse continue;
        if (r != l.seq) continue;
        const p = jv.int(jv.get(l.v, "parent")) orelse continue;
        if (p >= 0 and has(out.items, @intCast(p))) try out.append(a, r);
    }
    return out.items;
}

fn has(list: []const u64, x: u64) bool {
    return std.mem.indexOfScalar(u64, list, x) != null;
}

/// What a helper did, in one line.
const HelperSum = struct { label: []const u8 = "", task: []const u8 = "", models: usize = 0, tools: usize = 0, end: []const u8 = "" };

/// Run `rid` in readable lines: the message it started with, each model
/// call (tokens), each tool call (tool, argument cut to 80 bytes, the
/// gate's decision and why, ok or error, output size), each helper in a
/// line, its posts, how it ended. At most `max` bytes (0: all), then
/// "harness log session RID shows all". Null: no such run in `text`.
pub fn render(a: std.mem.Allocator, text: []const u8, rid: u64, max: usize) !?[]const u8 {
    const lines = try parse(a, text);
    const mine = try members(a, lines, rid);
    var helpers: std.AutoArrayHashMapUnmanaged(u64, HelperSum) = .empty;
    for (mine[1..]) |h| try helpers.put(a, h, .{});
    for (lines) |l| {
        const r = l.rid orelse continue;
        const hs = helpers.getPtr(r) orelse continue;
        if (r == l.seq) {
            hs.label = field(a, l.v, "run");
            hs.task = field(a, l.v, "text");
        } else if (std.mem.eql(u8, l.kind, "model")) {
            hs.models += 1;
        } else if (std.mem.eql(u8, l.kind, "tool")) {
            hs.tools += 1;
        } else if (std.mem.eql(u8, l.kind, "turn") and jv.get(l.v, "steps") != null) {
            const why = field(a, l.v, "ended_by");
            hs.end = if (why.len > 0) why else "answered";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    // a gate line that allowed a call: said with the tool's own line
    var pending: ?jv.Value = null;
    for (lines) |l| {
        const r = l.rid orelse continue;
        if (helpers.get(r)) |hs| {
            if (r == l.seq) try out.print(a, "Helper {s}: {s} ({d} model calls, {d} tool calls; {s})\n", .{ hs.label, util.cut(hs.task, 80), hs.models, hs.tools, if (hs.end.len > 0) hs.end else "no end in the log" });
            continue;
        }
        if (r != rid) continue;
        const v = l.v;
        if (r == l.seq) {
            found = true;
            const by = field(a, v, "by");
            try out.print(a, "Run {d}: {s}, by {s}, in {s}, {s}\n", .{ rid, try title(a, field(a, v, "run"), by), starter(a, v), field(a, v, "conversation"), field(a, v, "time") });
            if (std.mem.eql(u8, l.kind, "turn")) {
                // someone else's words it started with are never the owner's
                try out.print(a, "{s}: {s}\n", .{ outside_mod.startLabel(std.mem.eql(u8, by, "owner"), try outside_mod.ofLine(a, v)), util.cut(field(a, v, "text"), 200) });
                continue;
            }
        }
        if (std.mem.eql(u8, l.kind, "model")) {
            const result = field(a, v, "result");
            // omnigate's (and 0.3's, which name none) as before
            const provider = field(a, v, "provider");
            const label = if (provider.len == 0 or std.mem.eql(u8, provider, "omnigate")) "Model" else try std.fmt.allocPrint(a, "Model ({s})", .{provider});
            if (std.mem.eql(u8, result, "ok"))
                try out.print(a, "{s}: {d} in, {d} out\n", .{ label, jv.int(jv.get(v, "input_tokens")) orelse 0, jv.int(jv.get(v, "output_tokens")) orelse 0 })
            else
                try out.print(a, "{s}: {s} {s}\n", .{ label, result, util.cut(field(a, v, "detail"), 80) });
        } else if (std.mem.eql(u8, l.kind, "gate")) {
            if (std.mem.eql(u8, field(a, v, "decision"), "allow")) {
                pending = v;
            } else {
                try out.print(a, "{s} {s}: {s} ({s})\n", .{ field(a, v, "tool"), util.cut(field(a, v, "arg"), 80), field(a, v, "decision"), field(a, v, "why") });
                pending = null;
            }
        } else if (std.mem.eql(u8, l.kind, "tool")) {
            const tool = field(a, v, "tool");
            const event = field(a, v, "event");
            if (event.len > 0) {
                try out.print(a, "{s}: {s}\n", .{ tool, event });
                continue;
            }
            const ok = if (jv.boolean(jv.get(v, "is_error")) orelse false) "error" else "ok";
            const size = jv.int(jv.get(v, "bytes")) orelse @as(i64, @intCast(field(a, v, "output").len));
            if (pending) |g| if (std.mem.eql(u8, field(a, g, "tool"), tool)) {
                try out.print(a, "{s} {s}: allow ({s}), {s}, {d} bytes\n", .{ tool, util.cut(field(a, v, "arg"), 80), field(a, g, "why"), ok, size });
                pending = null;
                continue;
            };
            try out.print(a, "{s} {s}: {s}, {d} bytes\n", .{ tool, util.cut(field(a, v, "arg"), 80), ok, size });
        } else if (std.mem.eql(u8, l.kind, "send")) {
            pending = null;
            const event = field(a, v, "event");
            const to = field(a, v, "to");
            if (std.mem.eql(u8, event, "sent")) {
                const final = jv.boolean(jv.get(v, "final")) orelse false;
                const implicit = jv.boolean(jv.get(v, "implicit")) orelse false;
                try out.print(a, "Posted to {s}: {s} ({s})\n", .{ to, util.cut(field(a, v, "text"), 80), if (implicit) "the reply, posted by harness" else if (final) "final" else "a note" });
            } else try out.print(a, "Not posted to {s} ({s}): {s}\n", .{ to, event, field(a, v, "why") });
        } else if (std.mem.eql(u8, l.kind, "turn")) {
            if (jv.get(v, "steps")) |_| {
                const why = field(a, v, "ended_by");
                const steps = jv.int(jv.get(v, "steps")) orelse 0;
                try out.print(a, "Ended: {s} in {d} step{s}\n", .{ if (why.len > 0) why else "answered", steps, if (steps == 1) "" else "s" });
            } else {
                const event = field(a, v, "event");
                if (event.len > 0) try out.print(a, "{s}\n", .{event});
            }
        }
    }
    if (!found) return null;
    if (max == 0 or out.items.len <= max) return out.items;
    // whole lines that fit, then where the rest is
    const more = try std.fmt.allocPrint(a, "harness log session {d} shows all", .{rid});
    var keep = util.cut(out.items, max -| (more.len + 1)).len;
    if (std.mem.lastIndexOfScalar(u8, out.items[0..keep], '\n')) |nl| keep = nl + 1;
    return try std.fmt.allocPrint(a, "{s}{s}", .{ out.items[0..keep], more });
}

/// The last `max` bytes of the log at `path`, from its first whole line.
pub fn tail(io: Io, a: std.mem.Allocator, path: []const u8, max: usize) ![]const u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const len = try f.length(io);
    const n: usize = @intCast(@min(len, max));
    const buf = try a.alloc(u8, n);
    const got = try f.readPositionalAll(io, buf, len - n);
    const text = buf[0..got];
    if (n == len) return text;
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return text[0..0];
    return text[nl + 1 ..];
}

const t = std.testing;

test "a_runs_title_names_what_started_it_and_a_run_by_hand_is_the_owners" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][3][]const u8{
        .{ "task check", "schedule:check", "Schedule: check" },
        .{ "brief morning", "schedule:morning", "Schedule: morning" },
        .{ "goal zig", "goal:zig", "Goal: zig" },
        .{ "trigger leak", "trigger:leak", "Trigger: leak" },
        .{ "poll leak", "trigger:leak", "Trigger: leak" },
        .{ "test leak", "trigger:leak", "Trigger test: leak" },
        .{ "workflow 12/ask", "workflow:water/ask", "Workflow: water/ask" },
        .{ "app notes", "app:notes", "App: notes" },
        // not its own run: a job or a helper it started
        .{ "job 3", "schedule:check", "job 3" },
        .{ "task check/h1", "schedule:check", "task check/h1" },
        .{ "client laptop", "client:laptop", "client laptop" },
    }) |x| try t.expectEqualStrings(x[2], try title(a, x[0], x[1]));
    const text =
        \\{"seq":1,"time":"2026-12-20T10:00:00Z","kind":"turn","rid":1,"conversation":"main","run":"task check","by":"schedule:check","started_by":"owner","agent":"main","text":"a ,\"run\":\"x\""}
        \\{"seq":2,"time":"2026-12-20T10:00:01Z","kind":"model","rid":1,"conversation":"main","run":"task check","result":"ok"}
        \\{"seq":3,"time":"2026-12-20T10:00:02Z","kind":"task","name":"check","event":"done","run":"task check"}
        \\{"seq":4,"time":"2026-12-20T10:00:03Z","kind":"turn","rid":4,"conversation":"main","run":"task check","by":"schedule:check","agent":"main","text":"x"}
    ;
    const all = try runs(a, text);
    try t.expectEqual(2, all.len);
    try t.expectEqualStrings("Schedule: check", all[0].title);
    try t.expectEqualStrings("owner", all[0].by);
    try t.expectEqualStrings("Schedule: check", all[1].title);
    try t.expectEqualStrings("schedule:check", all[1].by);
    // its lines, as the pages get them; a line that is no run's stays
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const got = try titled(a, text, lines.items);
    try t.expectEqualStrings(
        \\{"seq":1,"time":"2026-12-20T10:00:00Z","kind":"turn","rid":1,"conversation":"main","run":"Schedule: check","by":"owner","agent":"main","text":"a ,\"run\":\"x\""}
    , got[0]);
    try t.expectEqualStrings(
        \\{"seq":2,"time":"2026-12-20T10:00:01Z","kind":"model","rid":1,"conversation":"main","run":"Schedule: check","result":"ok"}
    , got[1]);
    try t.expectEqualStrings(lines.items[2], got[2]);
    try expectHas(got[3], "\"run\":\"Schedule: check\",\"by\":\"schedule:check\"");
    // a run whose first line isn't there keeps the log's label
    const cut_off = try titled(a, lines.items[1], lines.items[1..2]);
    try t.expectEqualStrings(lines.items[1], cut_off[0]);
}

fn expectHas(s: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, s, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, s });
    try t.expect(std.mem.indexOf(u8, s, want) != null);
}

test "a_model_line_of_another_provider_names_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const text =
        \\{"seq":1,"kind":"turn","rid":1,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi"}
        \\{"seq":2,"kind":"model","rid":1,"run":"chat","result":"ok","provider":"local","input_tokens":5,"output_tokens":2}
        \\{"seq":3,"kind":"model","rid":1,"run":"chat","result":"ok","provider":"omnigate","input_tokens":6,"output_tokens":1}
        \\{"seq":4,"kind":"model","rid":1,"run":"chat","result":"BudgetSpent","provider":"local","detail":"no credits"}
        \\{"seq":5,"kind":"model","rid":1,"run":"chat","result":"ok","input_tokens":7,"output_tokens":3}
    ;
    const shown = (try render(arena.allocator(), text, 1, 0)).?;
    for ([_][]const u8{ "Model (local): 5 in, 2 out\n", "Model: 6 in, 1 out\n", "Model (local): BudgetSpent no credits\n", "Model: 7 in, 3 out\n" }) |want| {
        if (std.mem.indexOf(u8, shown, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, shown });
        try t.expect(std.mem.indexOf(u8, shown, want) != null);
    }
}
