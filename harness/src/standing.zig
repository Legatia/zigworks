//! Standing permissions (standing.ini): what the agent may change about
//! its own setup without a question, within limits the owner wrote. Opt-in:
//! without the file, or a section of it, every such change is asked as
//! ever. The owner writes the file by hand; no tool or command of the
//! agent writes it. This file reads it and says whether a proposal fits a
//! section. Pure: core.zig reads the file and counts, agent.zig decides
//! whether the run may be covered at all, gate.zig allows the call.
const std = @import("std");
const ini = @import("ini.zig");
const triggers = @import("triggers.zig");
const Allocator = std.mem.Allocator;

/// The most `per_day` takes.
pub const max_per_day = 20;
/// The most triggers' `total` takes.
pub const max_total = 100;
/// The most goals' `total` takes: goals.ini holds no more.
pub const max_goals = 20;

/// The trigger kinds `kinds` may name. An MCP source and a brief are
/// always asked.
pub const Kinds = struct {
    schedule: bool = false,
    feed: bool = false,
    page: bool = false,
    search: bool = false,
    file: bool = false,

    fn has(k: Kinds, kind: triggers.Kind) bool {
        return switch (kind) {
            .schedule => k.schedule,
            .feed => k.feed,
            .page => k.page,
            .search => k.search,
            .file => k.file,
            .mcp, .brief => false,
        };
    }

    fn none(k: Kinds) bool {
        return !(k.schedule or k.feed or k.page or k.search or k.file);
    }
};

/// `[triggers]`: the triggers the agent may add itself.
pub const Triggers = struct {
    kinds: Kinds = .{},
    /// `actions`: a line said without the model, a run.
    say: bool = true,
    do: bool = false,
    /// What a `do` run may use: it names its tools, all among these.
    tools: []const []const u8 = &.{},
    /// Never more often than this, in seconds.
    every_s: u32 = 3600,
    per_day: u32 = 3,
    /// Agent-added triggers alive at once.
    total: u32 = 10,
};

/// `[skills]`: a new skill, or its own saved again.
pub const Skills = struct { per_day: u32 = 3 };

/// `[goals]`: the goals the agent may add itself.
pub const Goals = struct {
    /// What a goal's runs may use: it names its tools, all among these.
    tools: []const []const u8 = &.{},
    per_day: u32 = 2,
    /// Agent-added goals alive at once.
    total: u32 = 5,
};

/// `[tools]`: a tool the agent wrote (`tool_save`), saved without a
/// question once its check passed in the sandbox: a new one, or its own
/// saved again.
pub const Tools = struct { per_day: u32 = 2 };

pub const Standing = struct {
    triggers: ?Triggers = null,
    skills: ?Skills = null,
    goals: ?Goals = null,
    tools: ?Tools = null,

    /// Whether the file gives any permission at all.
    pub fn any(s: Standing) bool {
        return s.triggers != null or s.skills != null or s.goals != null or s.tools != null;
    }
};

/// Where the file does not read: its line and why.
pub const Diag = struct { line: usize = 0, why: []const u8 = "" };
pub const Error = error{ BadStanding, OutOfMemory };

fn bad(diag: *Diag, n: usize, why: []const u8) Error {
    diag.* = .{ .line = n, .why = why };
    return error.BadStanding;
}

const sections_why = "a section is [triggers], [skills], [goals] or [tools]";

/// Tools no standing permission lets a run use: they change the setup
/// themselves, move money or use a login. Naming one is an error, so the
/// file never looks as if it gave them.
const never_tools = [_][]const u8{ "agent_save", "app_save", "env_save", "workflow", "money", "login", "web", "trigger", "goal", "skill_save", "tool_save" };

/// Reads standing.ini. No section: nothing is given.
pub fn parse(a: Allocator, text: []const u8, diag: *Diag) Error!Standing {
    var out: Standing = .{};
    const Sec = enum { triggers, skills, goals, tools };
    var sec: ?Sec = null;
    var seen: std.ArrayList([]const u8) = .empty;
    var do_line: usize = 0;
    var r: ini.Reader = .init(text, .{});
    while (true) {
        const item = (r.next() catch return bad(diag, r.line, r.problem.why())) orelse break;
        const e = switch (item) {
            .header => |h| {
                const s = std.meta.stringToEnum(Sec, h.section) orelse return bad(diag, h.line, sections_why);
                const twice = switch (s) {
                    .triggers => out.triggers != null,
                    .skills => out.skills != null,
                    .goals => out.goals != null,
                    .tools => out.tools != null,
                };
                if (twice) return bad(diag, h.line, "this section is there already");
                // a [triggers] that allows runs must say what they may use
                if (do_line != 0 and out.triggers.?.tools.len == 0) return bad(diag, do_line, do_needs_tools);
                switch (s) {
                    .triggers => out.triggers = .{},
                    .skills => out.skills = .{},
                    .goals => out.goals = .{},
                    .tools => out.tools = .{},
                }
                sec = s;
                seen.clearRetainingCapacity();
                continue;
            },
            .entry => |en| en,
        };
        const s = sec orelse return bad(diag, e.line, "a key = value line before the first [section]");
        for (seen.items) |k| if (std.mem.eql(u8, k, e.key)) return bad(diag, e.line, "this key is there already");
        try seen.append(a, e.key);
        const eql = std.mem.eql;
        switch (s) {
            .triggers => {
                const tg = &out.triggers.?;
                if (eql(u8, e.key, "kinds")) {
                    var it = std.mem.splitScalar(u8, e.value, ',');
                    while (it.next()) |raw| {
                        const k = std.mem.trim(u8, raw, " \t");
                        if (eql(u8, k, "schedule")) tg.kinds.schedule = true else if (eql(u8, k, "feed")) tg.kinds.feed = true else if (eql(u8, k, "page")) tg.kinds.page = true else if (eql(u8, k, "search")) tg.kinds.search = true else if (eql(u8, k, "file")) tg.kinds.file = true else return bad(diag, e.line, "kinds are schedule, feed, page, search and file, separated by commas (a trigger on an MCP source and a brief are always asked)");
                    }
                } else if (eql(u8, e.key, "actions")) {
                    tg.say = false;
                    tg.do = false;
                    var it = std.mem.splitScalar(u8, e.value, ',');
                    while (it.next()) |raw| {
                        const k = std.mem.trim(u8, raw, " \t");
                        if (eql(u8, k, "say")) tg.say = true else if (eql(u8, k, "do")) tg.do = true else return bad(diag, e.line, "actions are say and do, separated by commas (a trigger that starts a workflow is always asked)");
                    }
                    if (tg.do) do_line = e.line;
                } else if (eql(u8, e.key, "tools")) {
                    tg.tools = try toolList(a, e.value, diag, e.line);
                } else if (eql(u8, e.key, "every")) {
                    tg.every_s = triggers.parseDuration(e.value) orelse return bad(diag, e.line, "every is like 30m, 1h or 1d: no trigger it covers polls or runs more often");
                } else if (eql(u8, e.key, "per_day")) {
                    tg.per_day = try number(e.value, max_per_day, diag, e.line, per_day_why);
                } else if (eql(u8, e.key, "total")) {
                    tg.total = try number(e.value, max_total, diag, e.line, "total is a whole number from 1 to 100: how many triggers the agent added may be there at once");
                } else return bad(diag, e.line, "[triggers] takes kinds, actions, tools, every, per_day and total");
            },
            .skills => {
                if (!eql(u8, e.key, "per_day")) return bad(diag, e.line, "[skills] takes per_day");
                out.skills.?.per_day = try number(e.value, max_per_day, diag, e.line, per_day_why);
            },
            .goals => {
                const g = &out.goals.?;
                if (eql(u8, e.key, "tools")) {
                    g.tools = try toolList(a, e.value, diag, e.line);
                } else if (eql(u8, e.key, "per_day")) {
                    g.per_day = try number(e.value, max_per_day, diag, e.line, per_day_why);
                } else if (eql(u8, e.key, "total")) {
                    g.total = try number(e.value, max_goals, diag, e.line, "total is a whole number from 1 to 20: how many goals the agent added may be there at once");
                } else return bad(diag, e.line, "[goals] takes tools, per_day and total");
            },
            .tools => {
                if (!eql(u8, e.key, "per_day")) return bad(diag, e.line, "[tools] takes per_day");
                out.tools.?.per_day = try number(e.value, max_per_day, diag, e.line, per_day_why);
            },
        }
    }
    if (do_line != 0 and out.triggers.?.tools.len == 0) return bad(diag, do_line, do_needs_tools);
    return out;
}

const per_day_why = "per_day is a whole number from 1 to 20 (leave the section out to give none)";
const do_needs_tools = "actions has do: tools = lists what such a run may use (search, fetch, read_file …)";

fn number(v: []const u8, most: u32, diag: *Diag, line: usize, why: []const u8) Error!u32 {
    const n = std.fmt.parseInt(u32, v, 10) catch return bad(diag, line, why);
    if (n == 0 or n > most) return bad(diag, line, why);
    return n;
}

/// `tools = search, fetch, github/list_issues, notes/*`: each tool by its
/// name, a server's by SERVER/TOOL or SERVER/*; never `*` alone, never one
/// of `never_tools`.
fn toolList(a: Allocator, v: []const u8, diag: *Diag, line: usize) Error![]const []const u8 {
    const why = "tools are tool names, SERVER/TOOL or SERVER/*, separated by commas; never * alone";
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const n = std.mem.trim(u8, raw, " \t");
        if (n.len == 0 or n.len > 100) return bad(diag, line, why);
        var slashes: usize = 0;
        for (n, 0..) |ch, i| {
            if (ch == '/') {
                slashes += 1;
                if (i == 0 or i + 1 == n.len) return bad(diag, line, why);
            } else if (ch == '*') {
                // only as SERVER/*
                if (i + 1 != n.len or i < 2 or n[i - 1] != '/') return bad(diag, line, why);
            } else if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return bad(diag, line, why);
        }
        if (slashes > 1) return bad(diag, line, why);
        for (never_tools) |x| if (std.mem.eql(u8, x, n)) return bad(diag, line, "agent_save, app_save, env_save, workflow, trigger, goal, skill_save, tool_save, web, login and money tools are never given to a run by a standing permission");
        try list.append(a, n);
    }
    return list.items;
}

/// What is wrong with a standing.ini, as /reload and `harness doctor` say
/// it: "standing.ini line 3 has an error: per_day = 99 (…)"; null when it
/// reads.
pub fn problem(a: Allocator, text: []const u8) !?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var d: Diag = .{};
    if (parse(scratch.allocator(), text, &d)) |_| return null else |e| if (e == error.OutOfMemory) return e;
    return try triggers.lineProblem(a, "standing.ini", text, .{ .line = d.line, .why = d.why });
}

/// Whether `list` (a section's `tools`) takes the tool `name` as a trigger
/// or a goal names it: the same name, or SERVER/* for a tool of SERVER
/// named whole. A wildcard in `name` is taken only by the same wildcard.
pub fn toolWithin(list: []const []const u8, name: []const u8) bool {
    for (list) |p| if (std.mem.eql(u8, p, name)) return true;
    if (std.mem.indexOfScalar(u8, name, '*') != null) return false;
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return false;
    for (list) |p| {
        if (!std.mem.endsWith(u8, p, "/*")) continue;
        if (std.mem.eql(u8, p[0 .. p.len - 2], name[0..slash])) return true;
    }
    return false;
}

/// What only harness knows of a proposal.
pub const Facts = struct {
    /// One of the tools it names moves money, or is every tool of a server
    /// that has one.
    money: bool = false,
    /// It posts where only the owner reads.
    own_to: bool = true,
};

/// The defaults a covered trigger may not raise (triggers.zig's).
const default_max_runs = 6;
const default_max_events = 20;
const default_checks = 50;

/// How often a trigger polls or runs at most, in seconds: its `every`, or
/// a day with `at`.
fn interval(tr: triggers.Trigger) u32 {
    return tr.every_s orelse 86400;
}

/// Why `[triggers]` does not cover adding `tr` (then it is asked as
/// ever); null: it fits. The counts (`per_day`, `total`) are core.zig's.
pub fn fitsTrigger(a: Allocator, s: Triggers, tr: triggers.Trigger, f: Facts) !?[]const u8 {
    if (tr.from.len > 0) return "a website's card (from) is always asked";
    if (tr.kind == .mcp) return "it polls an MCP source";
    if (tr.kind == .brief) return "a brief is always asked";
    if (!s.kinds.has(tr.kind)) return try std.fmt.allocPrint(a, "kinds does not list {s}", .{@tagName(tr.kind)});
    if (tr.urgent) return "it is urgent (it would go through quiet hours)";
    // routed when it runs (core.zig's routineTo): not a conversation that
    // can be checked now
    if (tr.subject.len > 0 and !tr.to_set) return "it posts to its subject's conversation, which is picked when it runs";
    if (tr.announce.len > 0) return "it announces on the house's speakers";
    if (tr.escalate != null) return "it escalates to the household";
    if (!tr.tag) return "its line would post without its name in front (tag = no)";
    switch (tr.action) {
        .start => return "it starts a workflow",
        .none => return "it does nothing itself (it feeds workflows)",
        .say => if (!s.say) return "actions does not list say",
        .do => {
            if (!s.do) return "actions does not list do";
            if (!std.mem.eql(u8, tr.agent, "main")) return "its run is of another definition than main";
            const tools = tr.tools orelse return "its run does not name its tools (tools = …)";
            if (tools.len == 0) return "its run does not name its tools (tools = …)";
            for (tools) |n| if (!toolWithin(s.tools, n)) return try std.fmt.allocPrint(a, "its run could use {s}, which tools does not list", .{n});
            if (f.money) return "one of its tools moves money";
        },
    }
    if (!f.own_to) return "it posts to a conversation that is not yours alone";
    if (interval(tr) < s.every_s) return try std.fmt.allocPrint(a, "it is more often than every {s}", .{try triggers.fmtDuration(a, s.every_s)});
    if (tr.max_runs > default_max_runs or tr.max_events > default_max_events or tr.checks_per_day > default_checks) return "it raises max_runs, max_events or checks_per_day";
    return null;
}

/// What a goal is to `[goals]`: its definition and the tools it names.
pub const GoalFacts = struct {
    agent: []const u8,
    tools: ?[]const []const u8,
    money: bool = false,
    own_to: bool = true,
};

/// Why `[goals]` does not cover adding a goal; null: it fits.
pub fn fitsGoal(a: Allocator, s: Goals, g: GoalFacts) !?[]const u8 {
    if (!std.mem.eql(u8, g.agent, "main")) return "its runs are of another definition than main";
    const tools = g.tools orelse return "it does not name its tools (tools = …)";
    if (tools.len == 0) return "it does not name its tools (tools = …)";
    if (s.tools.len == 0) return "[goals] has no tools line: it lists what such a goal's runs may use";
    for (tools) |n| if (!toolWithin(s.tools, n)) return try std.fmt.allocPrint(a, "its runs could use {s}, which [goals] tools does not list", .{n});
    if (g.money) return "one of its tools moves money";
    if (!g.own_to) return "it posts to a conversation that is not yours alone";
    return null;
}

/// How much of a section is used: today's changes under it, and the
/// agent's own alive.
pub const Used = struct { today: usize = 0, alive: usize = 0 };
pub const Counts = struct { triggers: Used = .{}, skills: Used = .{}, goals: Used = .{}, tools: Used = .{} };

/// `/standing`: harness's reading of the file and today's counts.
pub fn reading(a: Allocator, s: Standing, n: Counts) ![]const u8 {
    if (!s.any()) return "No standing permissions: every change the agent makes to its own setup is asked. standing.ini in the data folder gives some (docs: self-change.md).";
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "Standing permissions (standing.ini): what main may change about its own setup without asking, in a run that has read only your own words.\n");
    if (s.triggers) |tg| {
        try o.appendSlice(a, "Triggers: ");
        if (tg.kinds.none() or !(tg.say or tg.do)) {
            try o.appendSlice(a, if (tg.kinds.none()) "none (kinds lists no kind)" else "none (actions lists none)");
        } else {
            var first = true;
            inline for (.{ "schedule", "feed", "page", "search", "file" }) |k| if (@field(tg.kinds, k)) {
                try o.print(a, "{s}{s}", .{ if (first) "" else ", ", k });
                first = false;
            };
            if (tg.say) try o.appendSlice(a, "; a line said (say)");
            if (tg.do) try o.print(a, "; a run (do) of main that names its tools among {s}", .{try std.mem.join(a, ", ", tg.tools)});
            try o.print(a, "; never more often than every {s}; {d} of {d} today, {d} of {d} there at once", .{ try triggers.fmtDuration(a, tg.every_s), n.triggers.today, tg.per_day, n.triggers.alive, tg.total });
        }
        try o.appendSlice(a, ".\n");
    }
    if (s.skills) |k| try o.print(a, "Skills: a new one, or its own saved again; {d} of {d} today.\n", .{ n.skills.today, k.per_day });
    if (s.goals) |g| {
        if (g.tools.len == 0)
            try o.appendSlice(a, "Goals: none ([goals] has no tools line: it lists what such a goal's runs may use).\n")
        else
            try o.print(a, "Goals: one of main that names its tools among {s}; {d} of {d} today, {d} of {d} there at once.\n", .{ try std.mem.join(a, ", ", g.tools), n.goals.today, g.per_day, n.goals.alive, g.total });
    }
    if (s.tools) |tl| try o.print(a, "Tools the agent writes: a new one, or its own saved again, once its check passed in the sandbox; {d} of {d} today.\n", .{ n.tools.today, tl.per_day });
    try o.appendSlice(a, "Anything else, and any run that has read a page, a file or other text you did not type, is asked as ever. /changes lists what was changed; /change undo N takes one back.");
    return o.items;
}

/// The short section `/reach` gets; "" when the file gives nothing.
pub fn reachLines(a: Allocator, s: Standing) ![]const u8 {
    if (!s.any()) return "";
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "Standing permissions (standing.ini; /standing says more)\n");
    if (s.triggers) |tg| try o.print(a, "  triggers: up to {d} a day, {d} at once, added without a question\n", .{ tg.per_day, tg.total });
    if (s.skills) |k| try o.print(a, "  skills: up to {d} a day, saved without a question\n", .{k.per_day});
    if (s.goals) |g| try o.print(a, "  goals: up to {d} a day, {d} at once, added without a question\n", .{ g.per_day, g.total });
    if (s.tools) |tl| try o.print(a, "  tools the agent writes: up to {d} a day, saved without a question once their check passed\n", .{tl.per_day});
    return o.items;
}

const t = std.testing;

fn parsed(a: Allocator, text: []const u8) !Standing {
    var d: Diag = .{};
    return parse(a, text, &d) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ d.line, d.why });
        return e;
    };
}

fn refused(a: Allocator, text: []const u8, line: usize, why: []const u8) !void {
    var d: Diag = .{};
    try t.expectError(error.BadStanding, parse(a, text, &d));
    try t.expectEqual(line, d.line);
    if (std.mem.indexOf(u8, d.why, why) == null) {
        std.debug.print("got: {s}\n", .{d.why});
        return error.TestUnexpectedResult;
    }
}

const example =
    \\; what the agent may change about itself without asking, within these limits
    \\[triggers]
    \\kinds = schedule, feed, page, search   ; default: none
    \\actions = say, do                      ; default: say
    \\tools = search, fetch, read_file       ; a `do` run must name its tools, all within these
    \\every = 1h                             ; never more often than this
    \\per_day = 3                            ; default 3, at most 20
    \\total = 10                             ; agent-added ones alive at once
    \\[skills]
    \\per_day = 3
    \\[goals]
    \\tools = search, fetch, read_file
    \\per_day = 2
    \\total = 5
    \\[tools]
    \\per_day = 2
    \\
;

test "standing_ini_reads_its_sections_and_an_empty_file_gives_nothing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "; nothing yet\n", "\xef\xbb\xbf\n\n" }) |text| try t.expect(!(try parsed(a, text)).any());
    const s = try parsed(a, example);
    const tr = s.triggers.?;
    try t.expect(tr.kinds.schedule and tr.kinds.feed and tr.kinds.page and tr.kinds.search and !tr.kinds.file);
    try t.expect(tr.say and tr.do);
    try t.expectEqual(3, tr.tools.len);
    try t.expectEqual(3600, tr.every_s);
    try t.expectEqual(3, tr.per_day);
    try t.expectEqual(10, tr.total);
    try t.expectEqual(3, s.skills.?.per_day);
    try t.expectEqual(2, s.goals.?.per_day);
    try t.expectEqual(5, s.goals.?.total);
    try t.expectEqual(2, s.tools.?.per_day);
    // a section alone: its defaults, and no kind
    const bare = (try parsed(a, "[triggers]\n")).triggers.?;
    try t.expect(bare.kinds.none() and bare.say and !bare.do);
    try t.expectEqual(3, bare.per_day);
    try t.expectEqual(10, bare.total);
    try t.expect((try parsed(a, "[skills]\n")).triggers == null);
}

test "standing_ini_names_the_line_that_does_not_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try refused(a, "[agents]\nper_day = 1\n", 1, "a section is [triggers]");
    try refused(a, "per_day = 1\n", 1, "before the first [section]");
    try refused(a, "[triggers]\nkinds = feed, mcp\n", 2, "kinds are schedule, feed, page, search and file");
    try refused(a, "[triggers]\nactions = say, start\n", 2, "actions are say and do");
    try refused(a, "[triggers]\nper_day = 21\n", 2, "per_day is a whole number from 1 to 20");
    try refused(a, "[triggers]\nper_day = 0\n", 2, "per_day is a whole number from 1 to 20");
    try refused(a, "[triggers]\ntotal = many\n", 2, "total is a whole number");
    try refused(a, "[triggers]\nevery = soon\n", 2, "every is like 30m");
    try refused(a, "[triggers]\nper_day = 1\nper_day = 2\n", 3, "this key is there already");
    try refused(a, "[skills]\nper_day = 1\n[skills]\n", 3, "this section is there already");
    try refused(a, "[skills]\ntotal = 1\n", 2, "[skills] takes per_day");
    try refused(a, "[triggers]\nurgent = yes\n", 2, "[triggers] takes kinds");
    // a run's tools are named: never every tool, never one that changes the setup or moves money
    try refused(a, "[triggers]\ntools = *\n", 2, "never * alone");
    try refused(a, "[triggers]\ntools = */x\n", 2, "never * alone");
    try refused(a, "[triggers]\ntools = search, agent_save\n", 2, "are never given to a run");
    try refused(a, "[goals]\ntools = trigger\n", 2, "are never given to a run");
    try refused(a, "[triggers]\nactions = do\n", 2, "actions has do: tools = lists what such a run may use");
    try refused(a, "[triggers]\nactions = do\n[skills]\n", 2, "actions has do");
    try t.expectEqualStrings("standing.ini line 2 has an error: per_day = 99 (per_day is a whole number from 1 to 20 (leave the section out to give none))", (try problem(a, "[skills]\nper_day = 99\n")).?);
    try t.expectEqual(null, try problem(a, example));
}

fn trig(a: Allocator, section: []const u8) !triggers.Trigger {
    var d: triggers.Diag = .{};
    const list = triggers.parse(a, section, .triggers, &d) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ d.line, d.why });
        return e;
    };
    return list[0];
}

fn expectWhy(got: ?[]const u8, want: []const u8) !void {
    const why = got orelse return error.TestUnexpectedResult;
    if (std.mem.indexOf(u8, why, want) == null) {
        std.debug.print("got: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

test "standing_covers_a_trigger_only_within_its_section" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try parsed(a, example)).triggers.?;
    // what fits
    for ([_][]const u8{
        "[news]\nsearch = zig release\nsay = {title}\n",
        "[blog]\nfeed = https://example.com/feed\nevery = 2h\ndo = Sum it up.\ntools = search, fetch\n",
        "[daily]\nat = 09:00\ndo = Look for news.\ntools = search\n",
        "[hourly]\nevery = 1h\nsay = Stretch.\n",
        "[price]\npage = https://example.com/p.json\njson = data.amount\nmatch = move > 3\nsay = {value}\n",
    }) |sec| {
        if (try fitsTrigger(a, s, try trig(a, sec), .{})) |why| {
            std.debug.print("{s}: {s}\n", .{ sec, why });
            return error.TestUnexpectedResult;
        }
    }
    // what never does, each with its reason
    for ([_][2][]const u8{
        .{ "[x]\nsearch = zig\nsay = {title}\nurgent = yes\n", "urgent" },
        .{ "[x]\nsearch = zig\nsay = {title}\nannounce = New: {title}\n", "announces" },
        .{ "[x]\nsearch = zig\nsay = {title}\nurgent = yes\nescalate = no\n", "urgent" },
        .{ "[x]\nsearch = zig\nstart = workflow triage\n", "starts a workflow" },
        .{ "[x]\nsearch = zig\n", "does nothing itself" },
        .{ "[x]\nmcp = github/list_issues {}\nsay = {title}\n", "MCP source" },
        .{ "[x]\nmcp = notes resource notes://all\nsay = changed\n", "MCP source" },
        .{ "[x]\nfile = inbox/*\nsay = {path}\n", "kinds does not list file" },
        .{ "[x]\ntopic = Z | https://example.com/f\n", "a brief" },
        .{ "[x]\nfeed = https://example.com/feed\nsay = {title}\nfrom = https://example.com/card.ini\n", "website's card" },
        .{ "[x]\nfeed = https://example.com/feed\nevery = 10m\nsay = {title}\n", "more often than every 1 h" },
        .{ "[x]\nevery = 30m\nsay = Stretch.\n", "more often than every 1 h" },
        .{ "[x]\nat = 09:00\ndo = Look.\n", "does not name its tools" },
        .{ "[x]\nsearch = zig\ndo = Look.\n", "does not name its tools" },
        .{ "[x]\nsearch = zig\ndo = Look.\ntools = search, shell\n", "could use shell" },
        .{ "[x]\nsearch = zig\ndo = Look.\ntools = *\n", "could use *" },
        .{ "[x]\nsearch = zig\ndo = Look.\ntools = github/*\n", "could use github/*" },
        .{ "[x]\nsearch = zig\ndo = Look.\ntools = search\nagent = coder\n", "another definition" },
        .{ "[x]\nsearch = zig\ndo = Look.\ntools = search\nmax_runs = 60\n", "raises max_runs" },
        .{ "[x]\nsearch = zig\nsay = {title}\nmax_events = 200\n", "raises max_runs" },
        .{ "[x]\nsearch = zig\ncheck = Is it a release?\nchecks_per_day = 500\nsay = {title}\n", "raises max_runs" },
        .{ "[x]\nat = 09:00\nsay = Morning.\ntag = no\n", "without its name in front" },
        // where a subject posts is picked when it runs, and may be a conversation others read
        .{ "[x]\nsearch = zig\nsay = {title}\nsubject = house\n", "its subject's conversation" },
    }) |c| try expectWhy(try fitsTrigger(a, s, try trig(a, c[0]), .{}), c[1]);
    // its own `to` wins over the subject: that one is checked
    try t.expectEqual(null, try fitsTrigger(a, s, try trig(a, "[x]\nsearch = zig\nsay = {title}\nsubject = house\nto = main\n"), .{}));
    // a money tool among its tools, a conversation others read
    const run = try trig(a, "[x]\nsearch = zig\ndo = Look.\ntools = search\n");
    try expectWhy(try fitsTrigger(a, s, run, .{ .money = true }), "moves money");
    try expectWhy(try fitsTrigger(a, s, run, .{ .own_to = false }), "not yours alone");
    // actions' default is say alone; a section with no kinds covers nothing
    const say_only = (try parsed(a, "[triggers]\nkinds = search\n")).triggers.?;
    try expectWhy(try fitsTrigger(a, say_only, run, .{}), "actions does not list do");
    try t.expectEqual(null, try fitsTrigger(a, say_only, try trig(a, "[x]\nsearch = zig\nsay = {title}\n"), .{}));
    const no_kinds = (try parsed(a, "[triggers]\n")).triggers.?;
    try expectWhy(try fitsTrigger(a, no_kinds, try trig(a, "[x]\nsearch = zig\nsay = {title}\n"), .{}), "kinds does not list search");
    const do_only = (try parsed(a, "[triggers]\nkinds = search\nactions = do\ntools = search\n")).triggers.?;
    try expectWhy(try fitsTrigger(a, do_only, try trig(a, "[x]\nsearch = zig\nsay = {title}\n"), .{}), "actions does not list say");
}

test "standing_tools_take_a_name_or_a_servers_tools_never_a_wider_wildcard" {
    const list = [_][]const u8{ "search", "github/list_issues", "notes/*" };
    for ([_][]const u8{ "search", "github/list_issues", "notes/read", "notes/*" }) |n| try t.expect(toolWithin(&list, n));
    for ([_][]const u8{ "fetch", "github/create_issue", "github/*", "*", "notes", "other/read", "*/read" }) |n| try t.expect(!toolWithin(&list, n));
}

test "standing_covers_a_goal_only_of_main_with_named_tools" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try parsed(a, example)).goals.?;
    try t.expectEqual(null, try fitsGoal(a, s, .{ .agent = "main", .tools = &.{ "search", "fetch" } }));
    try expectWhy(try fitsGoal(a, s, .{ .agent = "main", .tools = null }), "does not name its tools");
    try expectWhy(try fitsGoal(a, s, .{ .agent = "main", .tools = &.{} }), "does not name its tools");
    try expectWhy(try fitsGoal(a, s, .{ .agent = "main", .tools = &.{ "search", "shell" } }), "could use shell");
    try expectWhy(try fitsGoal(a, s, .{ .agent = "coder", .tools = &.{"search"} }), "another definition");
    try expectWhy(try fitsGoal(a, s, .{ .agent = "main", .tools = &.{"search"}, .money = true }), "moves money");
    try expectWhy(try fitsGoal(a, s, .{ .agent = "main", .tools = &.{"search"}, .own_to = false }), "not yours alone");
    // a [goals] with no tools line covers none
    const bare = (try parsed(a, "[goals]\nper_day = 2\n")).goals.?;
    try expectWhy(try fitsGoal(a, bare, .{ .agent = "main", .tools = &.{"search"} }), "[goals] has no tools line");
}

test "standing_reading_says_what_is_given_and_what_is_used" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(std.mem.startsWith(u8, try reading(a, .{}, .{}), "No standing permissions: every change the agent makes to its own setup is asked."));
    try t.expectEqualStrings("", try reachLines(a, .{}));
    const text = try reading(a, try parsed(a, example), .{ .triggers = .{ .today = 1, .alive = 4 }, .skills = .{ .today = 2 }, .goals = .{ .today = 0, .alive = 1 }, .tools = .{ .today = 1 } });
    for ([_][]const u8{
        "Triggers: schedule, feed, page, search; a line said (say); a run (do) of main that names its tools among search, fetch, read_file; never more often than every 1 h; 1 of 3 today, 4 of 10 there at once.\n",
        "Skills: a new one, or its own saved again; 2 of 3 today.\n",
        "Goals: one of main that names its tools among search, fetch, read_file; 0 of 2 today, 1 of 5 there at once.\n",
        "Tools the agent writes: a new one, or its own saved again, once its check passed in the sandbox; 1 of 2 today.\n",
        "/change undo N takes one back.",
    }) |needle| if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("no {s} in:\n{s}\n", .{ needle, text });
        return error.TestUnexpectedResult;
    };
    try t.expect(std.mem.indexOf(u8, try reading(a, try parsed(a, "[triggers]\n"), .{}), "Triggers: none (kinds lists no kind).") != null);
    const reach = try reachLines(a, try parsed(a, example));
    try t.expect(std.mem.startsWith(u8, reach, "Standing permissions (standing.ini; /standing says more)\n  triggers: up to 3 a day, 10 at once, added without a question\n"));
}
