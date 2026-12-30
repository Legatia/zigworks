//! Triggers: `triggers.ini`, the one place of scheduled and event-driven
//! runs (a section's keys give its kind), the old `tasks.ini` and
//! `briefs.ini` read once to be moved into it (`migrate`), the name rule, the
//! filters (`match`, `skip`; a workflow's `if` lines share them), `say`
//! lines, when a trigger polls next, and harness's own reading of a
//! trigger. Pure: no I/O.
const std = @import("std");
const config = @import("config.zig");
const ini = @import("ini.zig");
const conversations = @import("conversations.zig");
const agents = @import("agents.zig");
const rules = @import("rules.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const zones = @import("zones.zig");
const alerts = @import("alerts.zig");
const Allocator = std.mem.Allocator;

/// Which file a section is in.
pub const File = enum {
    tasks,
    briefs,
    triggers,

    pub fn fileName(f: File) []const u8 {
        return switch (f) {
            .tasks => "tasks.ini",
            .briefs => "briefs.ini",
            .triggers => "triggers.ini",
        };
    }
};

/// What a section is, by its keys: a schedule (tasks.ini, or `every`/`at`
/// with no source), a brief (`topic` lines), or an event kind.
pub const Kind = enum { schedule, brief, feed, search, page, file, mcp };

pub const Op = enum { has, is, starts, ends, like, gt, lt, ge, le };

/// `FIELD OP VALUE`, `|` between alternative values.
pub const Cond = struct { field: []const u8, op: Op, values: []const []const u8 };

/// One field of an event, as text.
pub const Field = struct { name: []const u8, value: []const u8 };

/// `mcp = SERVER resource URI` (uri) or `mcp = SERVER/TOOL JSON` (tool, input).
pub const Mcp = struct { server: []const u8, uri: []const u8 = "", tool: []const u8 = "", input: []const u8 = "" };

/// Where `announce` is said: the event's room (its speakers, else every
/// one), or every speaker (`speakers = all`).
pub const Speakers = enum { room, all, here };

/// What a match does: a run (`do`), a message without the model (`say`),
/// a workflow (`start`, its name), or nothing but feed waiting workflows.
pub const Action = union(enum) { none, do: []const u8, say: []const u8, start: []const u8 };

pub const Trigger = struct {
    name: []const u8,
    file: File,
    kind: Kind,
    /// Its header's line in the file.
    line: usize = 0,
    /// Seconds between polls (event kinds) or runs (schedules); null with `at`.
    every_s: ?u32 = null,
    /// Minutes after midnight, the owner's time.
    at: ?u16 = null,
    /// Bit 0 Monday … bit 6 Sunday.
    days: u7 = 0x7f,
    /// `on = 2026-11-28` (a schedule with `at`): that day alone, the owner's
    /// time, as days since 1970. It runs once and its section is removed.
    on: ?i64 = null,
    /// `late = 3h` (a schedule with `at`): more than this past its time
    /// (harness was down, or the section is new), that day's run is
    /// skipped; null: it runs however late.
    late_s: ?u32 = null,
    /// Feed addresses, search words, the page's address or the file pattern.
    sources: []const []const u8 = &.{},
    /// A page's value: a path of names and `[N]`.
    json: []const u8 = "",
    mcp: ?Mcp = null,
    /// An MCP tool's list items are told apart by this field.
    key: []const u8 = "id",
    /// A brief's topics.
    topics: []const config.Topic = &.{},
    match: []const Cond = &.{},
    skip: []const Cond = &.{},
    /// A question the model answers yes or no about each event the rules passed.
    check: []const u8 = "",
    action: Action = .none,
    /// A schedule's `do_file = NAME.md`: the instructions are the file
    /// tasks/NAME.md, read whole (taskfiles.zig); "": `do` says them.
    do_file: []const u8 = "",
    /// `start = workflow NAME TEXT`: TEXT, its `{field}`s filled from the
    /// event, is the instance's input; "": the event as text.
    start_input: []const u8 = "",
    /// The definition a `do` runs.
    agent: []const u8 = "main",
    /// What a `do` run may use, within its definition's tools; null: all of them.
    tools: ?[]const []const u8 = null,
    /// The conversation it posts to.
    to: []const u8 = "main",
    /// `to` was written (the owner's own wins over `subject`).
    to_set: bool = false,
    /// `subject = house` (topics.zig): with no `to`, it posts to that
    /// subject's topic when topics are in use; "": none.
    subject: []const u8 = "",
    max_runs: u32 = 6,
    max_events: u32 = 20,
    checks_per_day: u32 = 50,
    /// `urgent = yes`: its posts and questions go through quiet hours.
    urgent: bool = false,
    /// `announce = TEXT`: a line said aloud on the house's speakers for
    /// each event (filled like `say`), beside its action; "": none.
    announce: []const u8 = "",
    /// `speakers = all`: `announce` on every speaker, not the event's room.
    speakers: Speakers = .room,
    /// `room = NAME` (a schedule's `announce`): the room whose speakers
    /// say it; "": every speaker.
    room: []const u8 = "",
    /// `escalate = 5m anna, …` (urgent only): who is told when the owner
    /// doesn't acknowledge; empty: no one (`escalate = no`); null:
    /// `[butler] escalate`.
    escalate: ?[]const alerts.Step = null,
    /// `while = away` (or `home`): its events count only while away mode
    /// is on (or off); the others are dropped as they come.
    while_: While = .any,
    /// `tag = no`: its `say` posts without `[NAME]` in front (the butler's
    /// routines speak plainly).
    tag: bool = true,
    /// "added by agent:main 2026-11-22 (item 41)": the comment right above its header.
    added: []const u8 = "",
    /// `from = https://garage.example/cards/tyres.ini`: a website wrote it
    /// (`harness trigger add CARD`). What its runs read and do counts as
    /// outside text from that site, so each act they ask for is asked; it
    /// must watch something, and a `do` names its tools (cardRules).
    from: []const u8 = "",
    /// Its lines in the file (the mark above its header included), 1-based.
    first: usize = 0,
    last: usize = 0,

    /// A copy whose every slice is in `a`.
    pub fn clone(tr: Trigger, a: Allocator) !Trigger {
        var o = tr;
        inline for (.{ "name", "json", "key", "check", "agent", "to", "subject", "added", "from", "announce", "room", "start_input", "do_file" }) |f| @field(o, f) = try a.dupe(u8, @field(tr, f));
        o.sources = try dupeList(a, tr.sources);
        if (tr.mcp) |m| o.mcp = .{ .server = try a.dupe(u8, m.server), .uri = try a.dupe(u8, m.uri), .tool = try a.dupe(u8, m.tool), .input = try a.dupe(u8, m.input) };
        const topics = try a.alloc(config.Topic, tr.topics.len);
        for (tr.topics, topics) |tp, *o2| o2.* = .{ .name = try a.dupe(u8, tp.name), .feeds = try dupeList(a, tp.feeds), .searches = try dupeList(a, tp.searches) };
        o.topics = topics;
        o.match = try dupeConds(a, tr.match);
        o.skip = try dupeConds(a, tr.skip);
        o.action = switch (tr.action) {
            .none => .none,
            .do => |x| .{ .do = try a.dupe(u8, x) },
            .say => |x| .{ .say = try a.dupe(u8, x) },
            .start => |x| .{ .start = try a.dupe(u8, x) },
        };
        if (tr.tools) |tl| o.tools = try dupeList(a, tl);
        if (tr.escalate) |e| o.escalate = try alerts.dupeSteps(a, e);
        return o;
    }

    /// An event kind: polled, its events queued.
    pub fn isEvent(tr: Trigger) bool {
        return tr.kind != .schedule and tr.kind != .brief;
    }
};

/// When an event trigger's events count: always, only while away mode is
/// on, or only while it is off.
pub const While = enum { any, away, home };

fn dupeList(a: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

fn dupeConds(a: Allocator, list: []const Cond) ![]const Cond {
    const out = try a.alloc(Cond, list.len);
    for (list, out) |c, *o| o.* = .{ .field = try a.dupe(u8, c.field), .op = c.op, .values = try dupeList(a, c.values) };
    return out;
}

/// Where a file does not read: its line and why.
pub const Diag = struct { line: usize = 0, why: []const u8 = "" };
pub const Error = error{ BadTrigger, OutOfMemory };

/// The words the trigger and task commands take: never a name.
const command_words = [_][]const u8{ "add", "rm", "pause", "resume", "run", "test", "list", "show" };

/// The name rule: 1 to 64 of a-z, 0-9, `-` and `_`, starting with a letter
/// or digit, and none of the commands' words.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!(std.ascii.isLower(name[0]) or std.ascii.isDigit(name[0]))) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    for (command_words) |w| if (std.mem.eql(u8, w, name)) return false;
    return true;
}

pub const name_rule = "a name takes 1 to 64 of a-z, 0-9, - and _, starting with a letter or digit, and is none of add, rm, pause, resume, run, test, list and show";

/// The fields an event of `kind` has; null: any (an MCP tool's items).
pub fn fieldsOf(kind: Kind) ?[]const []const u8 {
    return switch (kind) {
        .feed => &.{ "title", "link", "text", "date", "source" },
        .search => &.{ "title", "link", "date" },
        .page => &.{ "text", "removed", "value", "change", "move" },
        .file => &.{ "path", "change", "size" },
        .mcp => null,
        .schedule, .brief => &.{},
    };
}

/// An event kind's `every`: its default and the least it takes, in seconds.
fn everyOf(kind: Kind) struct { default: u32, least: u32 } {
    return switch (kind) {
        .feed, .page => .{ .default = 3600, .least = 300 },
        .search => .{ .default = 6 * 3600, .least = 3600 },
        .file => .{ .default = 60, .least = 30 },
        .mcp => .{ .default = 900, .least = 60 },
        .schedule, .brief => .{ .default = 0, .least = 300 },
    };
}

// ---- reading the files ----

const Line = struct { section: []const u8, key: []const u8, value: []const u8, n: usize };
const Head = struct { name: []const u8, n: usize, mark: []const u8, first: usize };

/// A section's key lines, in order, and where it is.
const Group = struct { name: []const u8, head: Head, lines: []const Line };

fn bad(diag: *Diag, n: usize, why: []const u8) Error {
    diag.* = .{ .line = n, .why = why };
    return error.BadTrigger;
}

fn badf(a: Allocator, diag: *Diag, n: usize, comptime fmt: []const u8, args: anytype) Error {
    return bad(diag, n, try std.fmt.allocPrint(a, fmt, args));
}

/// The sections of `text` in the order they appear, as ini.zig reads
/// INI: `[section]`, `key = value`, comments (in triggers.ini only whole
/// lines starting with `;` or `#`, so free text keeps them: `say = PR
/// #{number}`; elsewhere also after a space); a line that is neither is
/// an error. A section's lines are those after its
/// header up to the next header of another name; a name again later is an
/// error; a header with no keys makes no section.
fn groups(a: Allocator, text: []const u8, file: File, diag: *Diag) Error![]Group {
    var lines: std.ArrayList(Line) = .empty;
    var heads: std.ArrayList(Head) = .empty;
    var r: ini.Reader = .init(text, .{ .comments = if (file == .triggers) .whole_line else .after_space });
    while (true) {
        const item = (r.next() catch return bad(diag, r.line, r.problem.why())) orelse break;
        switch (item) {
            .header => |h| {
                // "; added by …" right above a header marks it
                const mark = addedBy(r.before);
                try heads.append(a, .{ .name = h.section, .n = h.line, .mark = mark, .first = if (mark.len > 0) h.line - 1 else h.line });
            },
            .entry => |e| {
                if (e.section.len == 0) return bad(diag, e.line, "a key = value line before the first [section]");
                try lines.append(a, .{ .section = e.section, .key = e.key, .value = e.value, .n = e.line });
            },
        }
    }
    var out: std.ArrayList(Group) = .empty;
    var i: usize = 0;
    while (i < lines.items.len) {
        const name = lines.items[i].section;
        var j = i;
        while (j < lines.items.len and std.mem.eql(u8, lines.items[j].section, name)) j += 1;
        // its header: the last of that name before its first line
        var head: Head = .{ .name = name, .n = lines.items[i].n, .mark = "", .first = lines.items[i].n };
        for (heads.items) |h| if (h.n < lines.items[i].n and std.mem.eql(u8, h.name, name)) {
            head = h;
        };
        for (out.items) |g| if (std.mem.eql(u8, g.name, name)) return badf(a, diag, head.n, "the name {s} is used twice", .{name});
        try out.append(a, .{ .name = name, .head = head, .lines = lines.items[i..j] });
        i = j;
    }
    return out.items;
}

/// The mark of a comment line "; added by …" (from "added by"); "" for
/// any other line.
fn addedBy(raw: []const u8) []const u8 {
    const whole = std.mem.trim(u8, raw, " \t\r");
    if (!ini.isComment(whole)) return "";
    const c = std.mem.trim(u8, whole[1..], " \t");
    return if (std.mem.startsWith(u8, c, "added by ")) c else "";
}

/// Reads a tasks.ini, briefs.ini or triggers.ini: its sections as
/// triggers. tasks.ini and briefs.ini (read only to be moved, `migrate`)
/// take only their keys, as before, and a name there may break the rule.
/// In triggers.ini the keys give the kind and a name must follow the rule.
/// The triggers point into `text`: it must live as long as they do.
pub fn parse(a: Allocator, text: []const u8, file: File, diag: *Diag) Error![]Trigger {
    var out: std.ArrayList(Trigger) = .empty;
    for (try groups(a, text, file, diag)) |g| {
        var tr = switch (file) {
            .tasks => try taskSection(a, g, diag),
            .briefs => try briefSection(a, g, diag),
            .triggers => try triggerSection(a, g, diag),
        };
        tr.name = g.name;
        tr.file = file;
        tr.line = g.head.n;
        tr.first = g.head.first;
        tr.last = g.lines[g.lines.len - 1].n;
        tr.added = g.head.mark;
        if (file == .triggers and !validName(g.name)) return bad(diag, g.head.n, name_rule);
        try out.append(a, tr);
    }
    return out.items;
}

/// `do_file`'s value: NAME.md, NAME by the name rule, a file directly in tasks/.
pub fn validDoFile(file: []const u8) bool {
    if (!std.mem.endsWith(u8, file, ".md")) return false;
    return validName(file[0 .. file.len - 3]);
}

/// A tasks.ini section: at, every (minutes, at least 5), days, do or
/// do_file, to, agent; one of `do` and `do_file`, one of `at` and `every`.
fn taskSection(a: Allocator, g: Group, diag: *Diag) Error!Trigger {
    var tr: Trigger = .{ .name = g.name, .file = .tasks, .kind = .schedule };
    var do: []const u8 = "";
    var do_line: usize = 0;
    for (g.lines) |l| {
        if (std.mem.eql(u8, l.key, "at")) {
            tr.at = config.parseClock(l.value) catch return bad(diag, l.n, "at is HH:MM");
        } else if (std.mem.eql(u8, l.key, "every")) {
            tr.every_s = 60 * (config.parseEvery(l.value) catch return bad(diag, l.n, "every is like 15m or 2h, at least 5m"));
        } else if (std.mem.eql(u8, l.key, "days")) {
            tr.days = config.parseDays(l.value) catch return bad(diag, l.n, "days are mon, tue, wed, thu, fri, sat, sun, separated by commas");
        } else if (std.mem.eql(u8, l.key, "do") or std.mem.eql(u8, l.key, "do_file")) {
            if (do_line != 0) return bad(diag, l.n, "a task takes do or do_file, not both");
            do_line = l.n;
            if (std.mem.eql(u8, l.key, "do")) {
                do = l.value;
            } else {
                if (!validDoFile(l.value)) return bad(diag, l.n, "do_file names a file in tasks/: NAME.md, the name in a-z, 0-9, - and _");
                tr.do_file = l.value;
            }
        } else if (std.mem.eql(u8, l.key, "to")) {
            if (!conversations.validName(l.value)) return bad(diag, l.n, "to names a conversation: a-z, 0-9, - and _");
            tr.to = l.value;
        } else if (std.mem.eql(u8, l.key, "agent")) {
            if (!agents.validName(l.value)) return bad(diag, l.n, "agent names a definition: a-z, 0-9 and -");
            tr.agent = l.value;
        } else return badf(a, diag, l.n, "tasks.ini takes at, every, days, do, do_file, to and agent, not {s}", .{l.key});
    }
    if (do.len == 0 and tr.do_file.len == 0) return bad(diag, g.head.n, "a task needs do or do_file");
    if ((tr.at == null) == (tr.every_s == null)) return bad(diag, g.head.n, "a task needs every or at, not both");
    tr.action = .{ .do = do };
    return tr;
}

/// A briefs.ini section: at (default 07:00), to, topic lines.
fn briefSection(a: Allocator, g: Group, diag: *Diag) Error!Trigger {
    var tr: Trigger = .{ .name = g.name, .file = .briefs, .kind = .brief, .at = 7 * 60 };
    var topics: std.ArrayList(config.Topic) = .empty;
    for (g.lines) |l| {
        if (std.mem.eql(u8, l.key, "at")) {
            tr.at = config.parseClock(l.value) catch return bad(diag, l.n, "at is HH:MM");
        } else if (std.mem.eql(u8, l.key, "to")) {
            if (!conversations.validName(l.value)) return bad(diag, l.n, "to names a conversation: a-z, 0-9, - and _");
            tr.to = l.value;
        } else if (std.mem.eql(u8, l.key, "topic")) {
            try topics.append(a, config.parseTopic(a, l.value) catch return bad(diag, l.n, "topic = Name | feed URL | search: words"));
        } else return badf(a, diag, l.n, "briefs.ini takes at, to and topic, not {s}", .{l.key});
    }
    tr.topics = topics.items;
    return tr;
}

const source_keys = [_][]const u8{ "topic", "feed", "search", "page", "file", "mcp" };
const other_keys = [_][]const u8{ "every", "at", "days", "on", "late", "match", "skip", "check", "do", "do_file", "say", "start", "agent", "tools", "to", "subject", "max_runs", "max_events", "checks_per_day", "json", "key", "urgent", "announce", "speakers", "room", "escalate", "while", "tag", "from" };

fn kindOfKey(key: []const u8) ?Kind {
    if (std.mem.eql(u8, key, "topic")) return .brief;
    if (std.mem.eql(u8, key, "feed")) return .feed;
    if (std.mem.eql(u8, key, "search")) return .search;
    if (std.mem.eql(u8, key, "page")) return .page;
    if (std.mem.eql(u8, key, "file")) return .file;
    if (std.mem.eql(u8, key, "mcp")) return .mcp;
    return null;
}

fn oneOf(word: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// Whether a key goes with a trigger of `kind`.
fn keyFits(kind: Kind, key: []const u8) bool {
    return switch (kind) {
        .schedule => oneOf(key, &.{ "every", "at", "days", "on", "late", "do", "do_file", "say", "start", "to", "subject", "agent", "tools", "urgent", "escalate", "tag", "announce", "speakers", "room" }),
        .brief => oneOf(key, &.{ "topic", "at", "to" }),
        else => blk: {
            if (oneOf(key, &.{ "every", "at", "days", "match", "skip", "check", "do", "say", "start", "agent", "tools", "to", "subject", "max_runs", "max_events", "checks_per_day", "urgent", "announce", "speakers", "escalate", "while", "tag", "from" })) break :blk true;
            if (kindOfKey(key)) |k| break :blk k == kind;
            if (std.mem.eql(u8, key, "json")) break :blk kind == .page;
            if (std.mem.eql(u8, key, "key")) break :blk kind == .mcp;
            break :blk false;
        },
    };
}

/// A triggers.ini section: its keys give its kind.
fn triggerSection(a: Allocator, g: Group, diag: *Diag) Error!Trigger {
    // the kind first, so every value is read as its kind takes it
    var kind: ?Kind = null;
    var kind_key: []const u8 = "";
    for (g.lines) |l| {
        if (kindOfKey(l.key)) |k| {
            if (kind) |had| if (had != k) return badf(a, diag, l.n, "a trigger has one kind of source: {s} or {s}, not both", .{ kind_key, l.key });
            kind = k;
            kind_key = l.key;
        } else if (!oneOf(l.key, &other_keys)) return badf(a, diag, l.n, "unknown key: {s}", .{l.key});
    }
    const k = kind orelse .schedule;
    var tr: Trigger = .{ .name = g.name, .file = .triggers, .kind = k };
    var sources: std.ArrayList([]const u8) = .empty;
    var topics: std.ArrayList(config.Topic) = .empty;
    var match: std.ArrayList(Cond) = .empty;
    var skip: std.ArrayList(Cond) = .empty;
    var action_line: usize = 0;
    var every_line: usize = 0;
    var at_line: usize = 0;
    var tools_line: usize = 0;
    var speakers_line: usize = 0;
    var room_line: usize = 0;
    var escalate_line: usize = 0;
    var tag_line: usize = 0;
    var days_line: usize = 0;
    var on_line: usize = 0;
    var late_line: usize = 0;
    var from_line: usize = 0;
    for (g.lines) |l| {
        const v = l.value;
        if (std.mem.eql(u8, l.key, "from") and (k == .schedule or k == .brief)) return bad(diag, l.n, card_watches);
        if (!keyFits(k, l.key)) return badf(a, diag, l.n, "{s} is not a key of a {s} trigger", .{ l.key, @tagName(k) });
        if (std.mem.eql(u8, l.key, "every")) {
            every_line = l.n;
            if (k == .schedule) {
                tr.every_s = 60 * (config.parseEvery(v) catch return bad(diag, l.n, "every is like 15m or 2h, at least 5 min"));
            } else {
                const s = parseDuration(v) orelse return bad(diag, l.n, "every is like 30s, 5m, 1h or 1d");
                const least = everyOf(k).least;
                if (s < least) return badf(a, diag, l.n, "every for a {s} trigger is at least {s}", .{ @tagName(k), try fmtDuration(a, least) });
                tr.every_s = s;
            }
        } else if (std.mem.eql(u8, l.key, "at")) {
            at_line = l.n;
            tr.at = config.parseClock(v) catch return bad(diag, l.n, "at is HH:MM");
        } else if (std.mem.eql(u8, l.key, "days")) {
            days_line = l.n;
            tr.days = config.parseDays(v) catch return bad(diag, l.n, "days are mon, tue, wed, thu, fri, sat, sun, separated by commas");
        } else if (std.mem.eql(u8, l.key, "on")) {
            on_line = l.n;
            tr.on = parseDate(v) orelse return bad(diag, l.n, "on is a day, like 2026-11-28");
        } else if (std.mem.eql(u8, l.key, "late")) {
            late_line = l.n;
            const s = parseDuration(v) orelse 0;
            if (s < 60 or s > 23 * 3600) return bad(diag, l.n, "late is like 30m or 3h (1 minute to 23 hours): more than that past its time, the day's run is skipped");
            tr.late_s = s;
        } else if (std.mem.eql(u8, l.key, "match") or std.mem.eql(u8, l.key, "skip")) {
            var why: []const u8 = "";
            const c = condOf(a, v, k, &why) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadValue => return bad(diag, l.n, why),
            };
            try (if (std.mem.eql(u8, l.key, "match")) &match else &skip).append(a, c);
        } else if (std.mem.eql(u8, l.key, "check")) {
            if (v.len == 0) return bad(diag, l.n, "check needs a question");
            tr.check = v;
        } else if (std.mem.eql(u8, l.key, "do_file")) {
            if (action_line != 0) return bad(diag, l.n, "a trigger takes one of do, do_file, say and start");
            action_line = l.n;
            if (!validDoFile(v)) return bad(diag, l.n, "do_file names a file in tasks/: NAME.md, the name in a-z, 0-9, - and _");
            tr.action = .{ .do = "" };
            tr.do_file = v;
        } else if (std.mem.eql(u8, l.key, "do") or std.mem.eql(u8, l.key, "say") or std.mem.eql(u8, l.key, "start")) {
            if (action_line != 0) return bad(diag, l.n, "a trigger takes one of do, do_file, say and start");
            action_line = l.n;
            if (v.len == 0) return badf(a, diag, l.n, "{s} needs its text", .{l.key});
            if (std.mem.eql(u8, l.key, "do")) {
                tr.action = .{ .do = v };
            } else if (std.mem.eql(u8, l.key, "say")) {
                if (try unknownPlaceholder(a, v, k)) |why| return bad(diag, l.n, why);
                tr.action = .{ .say = v };
            } else {
                const word = "workflow ";
                const rest = if (std.mem.startsWith(u8, v, word)) std.mem.trim(u8, v[word.len..], " \t") else "";
                const sp = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
                const name = rest[0..sp];
                if (!workflowName(name)) return bad(diag, l.n, "start = workflow NAME (a-z, 0-9, - and _), then the text it starts with, if any");
                const input = std.mem.trim(u8, rest[sp..], " \t");
                if (try unknownPlaceholder(a, input, k)) |why| return bad(diag, l.n, why);
                tr.action = .{ .start = name };
                tr.start_input = input;
            }
        } else if (std.mem.eql(u8, l.key, "agent")) {
            if (!agents.validName(v)) return bad(diag, l.n, "agent names a definition: a-z, 0-9 and -");
            tr.agent = v;
        } else if (std.mem.eql(u8, l.key, "tools")) {
            tools_line = l.n;
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \t");
                if (!toolName(name)) return bad(diag, l.n, "tools are tool names, SERVER/TOOL or SERVER/*, separated by commas");
                try list.append(a, name);
            }
            tr.tools = list.items;
        } else if (std.mem.eql(u8, l.key, "to")) {
            if (!conversations.validName(v)) return bad(diag, l.n, "to names a conversation: a-z, 0-9, - and _");
            tr.to = v;
            tr.to_set = true;
        } else if (std.mem.eql(u8, l.key, "subject")) {
            if (!oneOf(v, &.{ "house", "travel", "errands", "mail", "work" })) return bad(diag, l.n, "subject = house, travel, errands, mail or work: the topic it posts to, with no to");
            tr.subject = v;
        } else if (std.mem.eql(u8, l.key, "max_runs") or std.mem.eql(u8, l.key, "max_events") or std.mem.eql(u8, l.key, "checks_per_day")) {
            const x = std.fmt.parseInt(u32, v, 10) catch 0;
            if (x == 0 or (std.mem.eql(u8, l.key, "max_events") and x > 200)) return badf(a, diag, l.n, "{s} is a whole number from 1{s}", .{ l.key, if (std.mem.eql(u8, l.key, "max_events")) " to 200" else "" });
            if (std.mem.eql(u8, l.key, "max_runs")) tr.max_runs = x else if (std.mem.eql(u8, l.key, "max_events")) tr.max_events = x else tr.checks_per_day = x;
        } else if (std.mem.eql(u8, l.key, "urgent")) {
            tr.urgent = config.parseBool(v) orelse return bad(diag, l.n, "urgent = yes or no: yes goes through quiet hours");
        } else if (std.mem.eql(u8, l.key, "announce")) {
            if (v.len == 0) return bad(diag, l.n, "announce needs its text: what the house's speakers say");
            if (try unknownPlaceholder(a, v, k)) |why| return bad(diag, l.n, why);
            tr.announce = v;
        } else if (std.mem.eql(u8, l.key, "room")) {
            if (v.len == 0 or v.len > 48 or std.mem.indexOfAny(u8, v, "\"\\{}") != null) return bad(diag, l.n, "room = the room whose speakers say the line, as the home names it (up to 48 bytes)");
            room_line = l.n;
            tr.room = v;
        } else if (std.mem.eql(u8, l.key, "speakers")) {
            speakers_line = l.n;
            tr.speakers = std.meta.stringToEnum(Speakers, v) orelse return bad(diag, l.n, "speakers = all (every speaker), room (the event's room, the default) or here (this computer, with [voice] here = on)");
        } else if (std.mem.eql(u8, l.key, "escalate")) {
            escalate_line = l.n;
            var why: []const u8 = "";
            tr.escalate = alerts.parseEscalate(a, v, &why) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadEscalate => return bad(diag, l.n, why),
            };
        } else if (std.mem.eql(u8, l.key, "tag")) {
            tag_line = l.n;
            tr.tag = config.parseBool(v) orelse return bad(diag, l.n, "tag = no: its lines without [NAME] in front");
        } else if (std.mem.eql(u8, l.key, "from")) {
            if (from_line != 0) return bad(diag, l.n, "a trigger has one from");
            if (!fromValue(v)) return bad(diag, l.n, "from = where the card came from: an address or file NAME, up to 200 bytes, no quotes");
            from_line = l.n;
            tr.from = v;
        } else if (std.mem.eql(u8, l.key, "while")) {
            tr.while_ = std.meta.stringToEnum(While, v) orelse .any;
            if (tr.while_ == .any) return bad(diag, l.n, "while = away (only while away mode is on) or home (only while it is off)");
        } else if (std.mem.eql(u8, l.key, "json")) {
            if (!jsonPath(v)) return bad(diag, l.n, "json is a path of names and [N], like data.amount or items[0].price");
            tr.json = v;
        } else if (std.mem.eql(u8, l.key, "key")) {
            if (!fieldName(v)) return bad(diag, l.n, "key names a field of the tool's items, like id or number");
            tr.key = v;
        } else if (std.mem.eql(u8, l.key, "feed")) {
            if (!webAddress(v)) return bad(diag, l.n, "feed = an http or https address");
            try sources.append(a, v);
        } else if (std.mem.eql(u8, l.key, "search")) {
            if (v.len == 0) return bad(diag, l.n, "search = the words to search for");
            try sources.append(a, v);
        } else if (std.mem.eql(u8, l.key, "page")) {
            if (sources.items.len > 0) return bad(diag, l.n, "a trigger reads one page");
            if (!webAddress(v)) return bad(diag, l.n, "page = an http or https address");
            try sources.append(a, v);
        } else if (std.mem.eql(u8, l.key, "file")) {
            if (sources.items.len > 0) return bad(diag, l.n, "a trigger watches one folder");
            if (try filePattern(a, v)) |p| try sources.append(a, p) else return bad(diag, l.n, "file = FOLDER/PATTERN, a folder inside the workspace (no ..), * only in the last part");
        } else if (std.mem.eql(u8, l.key, "mcp")) {
            if (tr.mcp != null) return bad(diag, l.n, "a trigger reads one MCP source");
            var why: []const u8 = "";
            tr.mcp = mcpSource(a, v, &why) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadValue => return bad(diag, l.n, why),
            };
        } else if (std.mem.eql(u8, l.key, "topic")) {
            try topics.append(a, config.parseTopic(a, v) catch return bad(diag, l.n, "topic = Name | feed URL | search: words"));
        }
    }
    tr.sources = sources.items;
    tr.topics = topics.items;
    tr.match = match.items;
    tr.skip = skip.items;
    if (every_line != 0 and at_line != 0) return bad(diag, @max(every_line, at_line), "every or at, not both");
    if (on_line != 0) {
        if (k != .schedule) return bad(diag, on_line, "on goes with a schedule: at, and no source");
        if (at_line == 0) return bad(diag, on_line, "on needs at: the time on that day");
        if (days_line != 0) return bad(diag, @max(on_line, days_line), "on or days, not both: on is one day");
    }
    if (late_line != 0 and at_line == 0) return bad(diag, late_line, "late goes with at: how late that day's run may still start");
    if (tools_line != 0 and tr.action != .do) return bad(diag, tools_line, "tools go with do");
    if (speakers_line != 0 and tr.announce.len == 0) return bad(diag, speakers_line, "speakers goes with announce: where it is said");
    if (room_line != 0 and tr.announce.len == 0) return bad(diag, room_line, "room goes with announce: where it is said");
    if (room_line != 0 and tr.speakers != .room) return bad(diag, @max(room_line, speakers_line), "room or speakers = all, not both");
    if (tag_line != 0 and tr.action != .say) return bad(diag, tag_line, "tag goes with say: a workflow's head says its own");
    if (escalate_line != 0) {
        if (!tr.urgent) return bad(diag, escalate_line, "escalate goes with urgent = yes: only urgent alerts go to the household");
        if (tr.action == .start) return bad(diag, escalate_line, "the workflow it starts says whom it goes to: escalate in the workflow's head");
    }
    // said on the header: the card's own lines are what to change
    if (from_line != 0) if (cardRules(tr)) |why| return bad(diag, g.head.n, why);
    switch (k) {
        .schedule => {
            if (tr.action == .none) return bad(diag, g.head.n, "a schedule needs one of do, say or start");
            if (tr.every_s == null and tr.at == null) return bad(diag, g.head.n, "a schedule needs every or at");
        },
        .brief => if (tr.at == null) {
            tr.at = 7 * 60;
        },
        else => if (tr.at == null and tr.every_s == null) {
            tr.every_s = everyOf(k).default;
        },
    }
    return tr;
}

const card_tools = "a card's tools are each one SERVER/TOOL, named whole: no wildcards and no built-in tools (shell, fetch, remember ...); those are yours to give by editing triggers.ini yourself";
const card_watches = "a card from a website (from =) watches something: a feed, page, search, file or mcp source, not a schedule or a brief";

/// `from`'s value: printable, spaces allowed, no quotes or backslashes.
fn fromValue(v: []const u8) bool {
    if (v.len == 0 or v.len > 200) return false;
    for (v) |ch| if (ch < 0x20 or ch > 0x7e or ch == '"' or ch == '\\') return false;
    return true;
}

/// What a website's card may not be (a section with `from`): why, or null.
/// A run of it may use only the tools it names; it never starts a
/// workflow, goes through quiet hours, speaks in the house or alerts the
/// household. Anything more the owner writes by hand, without `from`.
pub fn cardRules(tr: Trigger) ?[]const u8 {
    switch (tr.action) {
        .do => if (tr.tools == null) return "a card's do names its tools: tools = SERVER/TOOL, ... (its run may use those alone)",
        .say => {},
        .start => return "a card can't start a workflow",
        .none => return "a card does something: do (with tools) or say",
    }
    if (tr.urgent) return "a card can't be urgent: it doesn't go through quiet hours";
    if (tr.announce.len > 0) return "a card can't announce on the house's speakers";
    if (tr.escalate != null) return "a card can't alert the household";
    return null;
}

/// Longest card `harness trigger add` takes.
pub const card_max = 16 * 1024;

pub const Card = union(enum) {
    /// The section as it goes into triggers.ini, `from` written by harness.
    section: struct { text: []const u8, trigger: Trigger },
    /// Why it can't be added, as the owner reads it.
    why: []const u8,
};

/// A website's card (one triggers.ini section) made ready to add: `from
/// = FROM` written as its last line by harness (so a problem's line is
/// the card's own), never taken from the card, then read as triggers.ini
/// reads it (cardRules included).
pub fn prepareCard(a: Allocator, text_in: []const u8, from: []const u8) !Card {
    if (text_in.len > card_max) return .{ .why = "the card is over 16 KB" };
    if (!fromValue(from)) return .{ .why = "its address is over 200 bytes or holds quotes" };
    const text = std.mem.trim(u8, if (std.mem.startsWith(u8, text_in, "\xef\xbb\xbf")) text_in[3..] else text_in, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var headed = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const tl = std.mem.trim(u8, l, " \t");
        if (tl.len > 0 and tl[0] == '[') {
            if (headed) return .{ .why = "a card holds one section: [NAME] and its lines" };
            headed = true;
            try out.print(a, "{s}\n", .{tl});
            continue;
        }
        if (std.mem.startsWith(u8, tl, "from") and std.mem.trimStart(u8, tl[4..], " \t").len > 0 and std.mem.trimStart(u8, tl[4..], " \t")[0] == '=')
            return .{ .why = "a card doesn't say where it is from: harness writes that" };
        if (!headed and tl.len > 0 and tl[0] != ';' and tl[0] != '#') return .{ .why = "a card starts with its header: [NAME]" };
        try out.print(a, "{s}\n", .{l});
    }
    if (!headed) return .{ .why = "a card holds one section: [NAME] and its lines" };
    while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    try out.print(a, "\nfrom = {s}\n", .{from});
    var d: Diag = .{};
    const list = parse(a, out.items, .triggers, &d) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.BadTrigger => return .{ .why = try lineProblem(a, "the card's", out.items, d) },
    };
    if (list.len != 1) return .{ .why = "a card holds one section: [NAME] and its lines" };
    // what a site hands over names each tool whole, on a server: a
    // wildcard or a built-in tool (shell, fetch, remember ...) is the
    // owner's to give, by editing the section themselves
    if (list[0].tools) |tools| for (tools) |n| {
        const slash = std.mem.indexOfScalar(u8, n, '/') orelse return .{ .why = card_tools };
        if (slash == 0 or slash + 1 == n.len or std.mem.indexOfScalar(u8, n, '*') != null) return .{ .why = card_tools };
    };
    return .{ .section = .{ .text = std.mem.trimEnd(u8, out.items, "\n"), .trigger = list[0] } };
}

/// "2026-11-28" as days since 1970; null when it isn't a day there is.
pub fn parseDate(v: []const u8) ?i64 {
    if (v.len != 10 or v[4] != '-' or v[7] != '-') return null;
    const y = std.fmt.parseInt(u16, v[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, v[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, v[8..10], 10) catch return null;
    if (y < 1970 or m < 1 or m > 12 or d < 1 or d > 31) return null;
    const day = util.daysFromCivil(y, m, d);
    // 2026-02-30 is no day: it would come back as another
    const back = util.civil(day);
    if (back.y != y or back.m != m or back.d != d) return null;
    return day;
}

/// "30s", "5m", "1h", "2d" in seconds.
pub fn parseDuration(v: []const u8) ?u32 {
    if (v.len < 2) return null;
    const n = std.fmt.parseInt(u32, v[0 .. v.len - 1], 10) catch return null;
    if (n == 0) return null;
    const unit: u32 = switch (v[v.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        else => return null,
    };
    return std.math.mul(u32, n, unit) catch null;
}

/// "30 s", "5 min", "1 h", "2 days".
pub fn fmtDuration(a: Allocator, s: u32) ![]const u8 {
    if (s >= 86400 and s % 86400 == 0) return std.fmt.allocPrint(a, "{d} day{s}", .{ s / 86400, if (s == 86400) "" else "s" });
    if (s >= 3600 and s % 3600 == 0) return std.fmt.allocPrint(a, "{d} h", .{s / 3600});
    if (s >= 60 and s % 60 == 0) return std.fmt.allocPrint(a, "{d} min", .{s / 60});
    return std.fmt.allocPrint(a, "{d} s", .{s});
}

fn workflowName(n: []const u8) bool {
    if (n.len == 0 or n.len > 64) return false;
    for (n) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// A tool as files name it: a built-in's name, `SERVER/TOOL`, `SERVER/*`, `*`.
pub fn toolName(n: []const u8) bool {
    if (n.len == 0 or n.len > 100) return false;
    var slashes: usize = 0;
    for (n) |ch| {
        if (ch == '/') {
            slashes += 1;
            continue;
        }
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '*')) return false;
    }
    return slashes <= 1;
}

fn fieldName(n: []const u8) bool {
    if (n.len == 0 or n.len > 64) return false;
    for (n) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return false;
    return true;
}

fn webAddress(v: []const u8) bool {
    if (!(std.mem.startsWith(u8, v, "https://") or std.mem.startsWith(u8, v, "http://"))) return false;
    return std.mem.indexOfAny(u8, v, " \t\r\n") == null and v.len > "http://".len;
}

/// `data.amount`, `items[0].price`: names of letters, digits, `_` and `-`,
/// each with any number of `[N]`.
fn jsonPath(p: []const u8) bool {
    if (p.len == 0) return false;
    var it = std.mem.splitScalar(u8, p, '.');
    while (it.next()) |part| {
        const br = std.mem.indexOfScalar(u8, part, '[') orelse part.len;
        if (br == 0 and part.len == 0) return false;
        for (part[0..br]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
        var rest = part[br..];
        if (br == 0 and rest.len == 0) return false;
        while (rest.len > 0) {
            if (rest[0] != '[') return false;
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse return false;
            _ = std.fmt.parseInt(u32, rest[1..close], 10) catch return false;
            rest = rest[close + 1 ..];
        }
    }
    return true;
}

/// `FOLDER/PATTERN` with `/` between the parts (`\` read as `/`): a
/// relative folder with no `..` and no `*`, and a pattern for the files
/// in it; null when it is not one.
fn filePattern(a: Allocator, v: []const u8) !?[]const u8 {
    const p = try a.dupe(u8, v);
    std.mem.replaceScalar(u8, p, '\\', '/');
    if (p.len == 0 or p[0] == '/' or std.mem.indexOfScalar(u8, p, ':') != null) return null;
    const slash = std.mem.lastIndexOfScalar(u8, p, '/');
    const pattern = if (slash) |s| p[s + 1 ..] else p;
    if (pattern.len == 0 or std.mem.eql(u8, pattern, "..") or std.mem.eql(u8, pattern, ".")) return null;
    if (slash) |s| {
        var it = std.mem.splitScalar(u8, p[0..s], '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, '*') != null) return null;
        }
    }
    return p;
}

const Bad = error{ BadValue, OutOfMemory };

fn mcpServerName(n: []const u8) bool {
    if (n.len == 0 or n.len > 32 or std.mem.indexOf(u8, n, "__") != null) return false;
    for (n) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// `SERVER resource URI` or `SERVER/TOOL JSON` (an object; none: `{}`).
fn mcpSource(a: Allocator, v: []const u8, why: *[]const u8) Bad!Mcp {
    const shape = "mcp = SERVER resource URI, or SERVER/TOOL with a JSON object";
    const sp = std.mem.indexOfAny(u8, v, " \t");
    const head = v[0 .. sp orelse v.len];
    const rest = if (sp) |i| std.mem.trim(u8, v[i..], " \t") else "";
    if (std.mem.indexOfScalar(u8, head, '/')) |slash| {
        const server = head[0..slash];
        const tool = head[slash + 1 ..];
        if (!mcpServerName(server) or tool.len == 0 or tool.len > 64) {
            why.* = shape;
            return error.BadValue;
        }
        for (tool) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) {
            why.* = shape;
            return error.BadValue;
        };
        // a poll would say it again and again, at night too
        if (std.mem.eql(u8, tool, "announce")) {
            why.* = "announce speaks aloud: a trigger doesn't poll it (announce = TEXT says a line per event)";
            return error.BadValue;
        }
        const input = if (rest.len == 0) "{}" else rest;
        const parsed = jv.parse(a, input);
        if (parsed == null or parsed.? != .object) {
            why.* = "the tool's input is a JSON object, like {\"repo\": \"zigworks\"}";
            return error.BadValue;
        }
        return .{ .server = server, .tool = tool, .input = input };
    }
    const word = "resource";
    if (!mcpServerName(head) or !std.mem.startsWith(u8, rest, word)) {
        why.* = shape;
        return error.BadValue;
    }
    const uri = std.mem.trim(u8, rest[word.len..], " \t");
    if (uri.len == 0 or rest.len == word.len or (rest[word.len] != ' ' and rest[word.len] != '\t')) {
        why.* = shape;
        return error.BadValue;
    }
    return .{ .server = head, .uri = uri };
}

/// Why a `say` names a field the kind's events do not have; null when
/// every `{name}` is one.
fn unknownPlaceholder(a: Allocator, template: []const u8, kind: Kind) !?[]const u8 {
    const known = fieldsOf(kind) orelse return null;
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] != '{') continue;
        if (i + 1 < template.len and template[i + 1] == '{') {
            i += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, i, '}') orelse return null;
        const name = template[i + 1 .. close];
        if (!oneOf(name, known)) {
            if (known.len == 0) return try std.fmt.allocPrint(a, "{{{s}}} is no field: a {s} has none", .{ name, @tagName(kind) });
            return try std.fmt.allocPrint(a, "{{{s}}} is no field of a {s} event ({s})", .{ name, @tagName(kind), try std.mem.join(a, ", ", known) });
        }
        i = close;
    }
    return null;
}

// ---- filters ----

const op_words = [_]struct { []const u8, Op }{
    .{ "has", .has },  .{ "is", .is },  .{ "starts", .starts }, .{ "ends", .ends }, .{ "like", .like },
    .{ ">", .gt },     .{ "<", .lt },   .{ ">=", .ge },         .{ "<=", .le },
};

/// `FIELD OP VALUE` with `|` between alternative values; for `kind` the
/// field must be one its events have (null: any).
pub fn parseCond(a: Allocator, text: []const u8, kind: ?Kind) !Cond {
    var why: []const u8 = "";
    return condOf(a, text, kind, &why) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadValue => error.BadTrigger,
    };
}

fn condOf(a: Allocator, text: []const u8, kind: ?Kind, why: *[]const u8) Bad!Cond {
    const shape = "a filter is FIELD OP VALUE, OP one of has, is, starts, ends, like, >, <, >=, <=, | between values";
    var words = std.mem.tokenizeAny(u8, text, " \t");
    const field = words.next() orelse {
        why.* = shape;
        return error.BadValue;
    };
    const op_word = words.next() orelse {
        why.* = shape;
        return error.BadValue;
    };
    const op = for (op_words) |ow| {
        if (std.mem.eql(u8, ow[0], op_word)) break ow[1];
    } else {
        why.* = shape;
        return error.BadValue;
    };
    if (!fieldName(field)) {
        why.* = shape;
        return error.BadValue;
    }
    if (kind) |k| if (fieldsOf(k)) |known| if (!oneOf(field, known)) {
        why.* = if (known.len == 0) try std.fmt.allocPrint(a, "a {s} has no fields to filter", .{@tagName(k)}) else try std.fmt.allocPrint(a, "{s} events have {s}", .{ @tagName(k), try std.mem.join(a, ", ", known) });
        return error.BadValue;
    };
    var values: std.ArrayList([]const u8) = .empty;
    var alts = std.mem.splitScalar(u8, std.mem.trim(u8, words.rest(), " \t"), '|');
    while (alts.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len == 0) {
            why.* = "a filter needs a value after its operator (| between values)";
            return error.BadValue;
        }
        if (numeric(op) and number(v) == null) {
            why.* = ">, <, >= and <= compare numbers";
            return error.BadValue;
        }
        try values.append(a, v);
    }
    return .{ .field = field, .op = op, .values = values.items };
}

fn numeric(op: Op) bool {
    return switch (op) {
        .gt, .lt, .ge, .le => true,
        else => false,
    };
}

fn number(s: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t")) catch return null;
    if (std.math.isNan(v) or std.math.isInf(v)) return null;
    return v;
}

fn valueOf(fields: []const Field, name: []const u8) ?[]const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
    return null;
}

/// Whether a filter holds for an event: its field, compared with any of
/// its values (has, is, starts, ends and like ignore case; the others
/// compare numbers). A field the event lacks never holds.
pub fn holds(c: Cond, fields: []const Field) bool {
    const v = valueOf(fields, c.field) orelse return false;
    for (c.values) |want| {
        const ok = switch (c.op) {
            .has => std.ascii.findIgnoreCase(v, want) != null,
            .is => std.ascii.eqlIgnoreCase(v, want),
            .starts => std.ascii.startsWithIgnoreCase(v, want),
            .ends => std.ascii.endsWithIgnoreCase(v, want),
            .like => rules.globCase(want, v, true),
            .gt, .lt, .ge, .le => blk: {
                const x = number(v) orelse break :blk false;
                const y = number(want) orelse break :blk false;
                break :blk switch (c.op) {
                    .gt => x > y,
                    .lt => x < y,
                    .ge => x >= y,
                    .le => x <= y,
                    else => unreachable,
                };
            },
        };
        if (ok) return true;
    }
    return false;
}

/// Every `match` holds and no `skip` does.
pub fn passes(tr: Trigger, fields: []const Field) bool {
    for (tr.match) |c| if (!holds(c, fields)) return false;
    for (tr.skip) |c| if (holds(c, fields)) return false;
    return true;
}

// ---- say ----

/// A `say` line for one event: each `{field}` its value (`{change}` signed
/// with one decimal, `{move}` one decimal), a field it lacks empty, `{{` a
/// brace.
pub fn fill(a: Allocator, template: []const u8, fields: []const Field) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];
        if (ch != '{') {
            try out.append(a, ch);
            i += 1;
            continue;
        }
        if (i + 1 < template.len and template[i + 1] == '{') {
            try out.append(a, '{');
            i += 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, i, '}') orelse {
            try out.appendSlice(a, template[i..]);
            break;
        };
        const name = template[i + 1 .. close];
        const v = valueOf(fields, name) orelse "";
        if (std.mem.eql(u8, name, "change") or std.mem.eql(u8, name, "move")) {
            if (number(v)) |x| {
                if (std.mem.eql(u8, name, "change") and x >= 0) try out.append(a, '+');
                try out.print(a, "{d:.1}", .{x});
            } else try out.appendSlice(a, v);
        } else try out.appendSlice(a, v);
        i = close + 1;
    }
    return out.items;
}

// ---- when ----

/// When a trigger polls (or a schedule runs) next after `after`: every
/// `every_s` with up to a tenth of it more (`jitter`, cut to that), on its
/// days; or at `at` (the owner's time in `zone`) on the
/// next of its days.
pub fn nextPoll(tr: Trigger, after: i64, zone: zones.Zone, jitter: u32) i64 {
    if (tr.at) |at| {
        var day = zone.day(after);
        while (true) : (day += 1) {
            const due = zone.on(day, at);
            if (due <= after) continue;
            if (tr.days & (@as(u7, 1) << util.weekday(day)) == 0) continue;
            return due;
        }
    }
    const every: i64 = tr.every_s orelse 3600;
    var next = after + every + @min(@as(i64, jitter), @divFloor(every, 10));
    if (tr.days != 0x7f and tr.days != 0) {
        // on a day it does not run: the start of the next one it does
        var day = zone.day(next);
        if (tr.days & (@as(u7, 1) << util.weekday(day)) == 0) {
            while (tr.days & (@as(u7, 1) << util.weekday(day)) == 0) day += 1;
            next = zone.on(day, 0);
        }
    }
    return next;
}

// ---- harness's reading ----

/// Ends the sentence in `out` with a full stop, unless it has its end
/// mark: the owner's own words stand last there, and they may end with
/// ".", "!", "?" or "…", also inside a quote or a bracket that closes there.
fn fullStop(out: *std.ArrayList(u8), a: Allocator) !void {
    var said = std.mem.trimEnd(u8, out.items, " \t");
    closed: while (true) {
        for ([_][]const u8{ "\"", "'", ")", "]", "”", "’", "»" }) |mark| if (std.mem.endsWith(u8, said, mark)) {
            said = said[0 .. said.len - mark.len];
            continue :closed;
        };
        break;
    }
    for ([_][]const u8{ ".", "!", "?", "…" }) |mark| if (std.mem.endsWith(u8, said, mark)) return;
    try out.append(a, '.');
}

/// What a trigger does, in harness's words (shown before the owner allows
/// the agent's `trigger add`, and by /trigger NAME): "Polls 1 feed every 1
/// h, no model call; a new item whose title has "release" starts a run of
/// main; at most 6 runs an hour."
pub fn reading(a: Allocator, tr: Trigger, check_model: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (tr.kind) {
        .schedule => {
            try out.appendSlice(a, try when(a, tr, true));
            switch (tr.action) {
                .do => |x| {
                    if (tr.do_file.len > 0)
                        try out.print(a, ", a run of {s} with tasks/{s}", .{ tr.agent, tr.do_file })
                    else
                        try out.print(a, ", a run of {s}: {s}", .{ tr.agent, util.cut(x, 200) });
                    if (tr.tools) |tl| try out.print(a, " (with tools {s})", .{try std.mem.join(a, ", ", tl)});
                },
                .say => |x| try out.print(a, ", no model call, says: {s}", .{x}),
                .start => |x| {
                    try out.print(a, ", starts workflow {s}", .{x});
                    if (tr.start_input.len > 0) try out.print(a, " with \"{s}\"", .{tr.start_input});
                },
                .none => {},
            }
            if (tr.late_s) |s| try out.print(a, "; skipped that day when more than {s} late", .{try fmtDuration(a, s)});
            if (!std.mem.eql(u8, tr.to, "main")) try out.print(a, "; posts to {s}", .{tr.to});
            if (tr.urgent) try out.appendSlice(a, urgent_words);
            try out.appendSlice(a, try alerts.readingWords(a, tr.escalate));
            try fullStop(&out, a);
            return out.items;
        },
        .brief => {
            try out.print(a, "A brief of {d} topic{s}{s}", .{ tr.topics.len, if (tr.topics.len == 1) "" else "s", try when(a, tr, false) });
            if (!std.mem.eql(u8, tr.to, "main")) try out.print(a, "; posts to {s}", .{tr.to});
            try out.append(a, '.');
            return out.items;
        },
        .feed => try out.print(a, "Polls {d} feed{s}", .{ tr.sources.len, if (tr.sources.len == 1) "" else "s" }),
        .search => {
            try out.appendSlice(a, "Searches for ");
            for (tr.sources, 0..) |s, i| try out.print(a, "{s}\"{s}\"", .{ if (i > 0) ", " else "", s });
        },
        .page => try out.print(a, "Reads {s}", .{tr.sources[0]}),
        .file => try out.print(a, "Watches {s}", .{tr.sources[0]}),
        .mcp => {
            const m = tr.mcp.?;
            if (m.tool.len > 0) try out.print(a, "Calls {s}/{s} {s}", .{ m.server, m.tool, m.input }) else try out.print(a, "Reads {s} of {s}", .{ m.uri, m.server });
        },
    }
    try out.appendSlice(a, try when(a, tr, false));
    if (tr.kind == .page and tr.json.len > 0) try out.print(a, " (the value at {s})", .{tr.json});
    if (tr.check.len > 0)
        try out.print(a, ", asks {s} \"{s}\" of each item the rules pass (at most {d} a day)", .{ check_model, tr.check, tr.checks_per_day })
    else
        try out.appendSlice(a, ", no model call");
    const what: []const u8 = switch (tr.kind) {
        .page => if (tr.json.len > 0) "a new value" else "a change",
        .file => "a new, changed or removed file",
        .mcp => if (tr.mcp.?.tool.len > 0) try std.fmt.allocPrint(a, "a new item (by {s})", .{tr.key}) else "a change",
        else => "a new item",
    };
    switch (tr.while_) {
        .any => {},
        .away => try out.appendSlice(a, "; only while you're away"),
        .home => try out.appendSlice(a, "; only while away mode is off"),
    }
    try out.print(a, "; {s}", .{what});
    if (tr.match.len > 0) {
        try out.appendSlice(a, " whose ");
        for (tr.match, 0..) |c, i| try out.print(a, "{s}{s}", .{ if (i > 0) " and " else "", try condText(a, c) });
    }
    if (tr.skip.len > 0) {
        try out.appendSlice(a, ", unless ");
        for (tr.skip, 0..) |c, i| try out.print(a, "{s}{s}", .{ if (i > 0) " or " else "", try condText(a, c) });
        try out.append(a, ',');
    }
    switch (tr.action) {
        .do => {
            try out.print(a, " starts a run of {s}", .{tr.agent});
            if (tr.tools) |tl| try out.print(a, " with tools {s}", .{try std.mem.join(a, ", ", tl)});
            try out.print(a, "; at most {d} run{s} an hour", .{ tr.max_runs, if (tr.max_runs == 1) "" else "s" });
            if (tr.max_events != 20) try out.print(a, ", {d} events a run", .{tr.max_events});
        },
        .say => |x| try out.print(a, " says: {s}", .{x}),
        .start => |x| {
            try out.print(a, " starts workflow {s}", .{x});
            if (tr.start_input.len > 0) try out.print(a, " with \"{s}\"", .{tr.start_input});
            try out.appendSlice(a, ", an instance each");
        },
        .none => try out.appendSlice(a, " is kept for workflows that wait on it"),
    }
    if (tr.announce.len > 0 and tr.room.len > 0) {
        try out.print(a, "; says it on the speakers in {s}: {s}", .{ tr.room, tr.announce });
    } else if (tr.announce.len > 0) try out.print(a, "; says it on {s}: {s}", .{ switch (tr.speakers) {
        .all => "every speaker",
        .here => "this computer",
        .room => "the house's speakers",
    }, tr.announce });
    if (!std.mem.eql(u8, tr.to, "main")) try out.print(a, "; posts to {s}", .{tr.to});
    if (tr.urgent) try out.appendSlice(a, urgent_words);
    try out.appendSlice(a, try alerts.readingWords(a, tr.escalate));
    if (tr.from.len > 0) try out.print(a, "; written by {s}: what it reads and does counts as outside text from there, so each act it asks for is asked", .{tr.from});
    try fullStop(&out, a);
    return out.items;
}

const urgent_words = "; urgent: it goes through quiet hours";

/// " every 1 h", " at 07:00 on mon, fri" (capitalized: "Every 15 min").
fn when(a: Allocator, tr: Trigger, capital: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (tr.at) |at| {
        try out.print(a, "{s}t {d:0>2}:{d:0>2}", .{ if (capital) "A" else " a", at / 60, at % 60 });
    } else {
        try out.print(a, "{s}very {s}", .{ if (capital) "E" else " e", try fmtDuration(a, tr.every_s orelse 3600) });
    }
    if (tr.on) |day| {
        const c = util.civil(day);
        // with its weekday: a wrong date shows at a glance
        try out.print(a, " on {d:0>4}-{d:0>2}-{d:0>2} ({s}), once", .{ @as(u32, @intCast(c.y)), c.m, c.d, config.day_names[util.weekday(day)] });
    }
    if (tr.days != 0x7f) {
        try out.appendSlice(a, " on ");
        var first = true;
        for (config.day_names, 0..) |d, i| if (tr.days & (@as(u7, 1) << @intCast(i)) != 0) {
            try out.print(a, "{s}{s}", .{ if (first) "" else ", ", d });
            first = false;
        };
    }
    return out.items;
}

/// `title has "release" or "rc"`, `move > 3`.
pub fn condText(a: Allocator, c: Cond) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const op: []const u8 = switch (c.op) {
        .has => "has",
        .is => "is",
        .starts => "starts with",
        .ends => "ends with",
        .like => "is like",
        .gt => ">",
        .lt => "<",
        .ge => ">=",
        .le => "<=",
    };
    try out.print(a, "{s} {s} ", .{ c.field, op });
    for (c.values, 0..) |v, i| {
        if (i > 0) try out.appendSlice(a, " or ");
        if (numeric(c.op)) try out.appendSlice(a, v) else try out.print(a, "\"{s}\"", .{v});
    }
    return out.items;
}

/// What is wrong with a triggers.ini, as /reload and the tool say it:
/// "triggers.ini line 3 has an error: every = 1m (every for a feed trigger
/// is at least 5 min)"; null when it reads.
pub fn problem(a: Allocator, text: []const u8) !?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var d: Diag = .{};
    if (parse(scratch.allocator(), text, .triggers, &d)) |_| return null else |e| if (e == error.OutOfMemory) return e;
    return try lineProblem(a, "triggers.ini", text, d);
}

/// "NAME line N has an error: LINE (why)".
pub fn lineProblem(a: Allocator, name: []const u8, text: []const u8, d: Diag) ![]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var line: []const u8 = "";
    for (0..d.line) |_| line = it.next() orelse "";
    return std.fmt.allocPrint(a, "{s} line {d} has an error: {s} ({s})", .{ name, d.line, util.cut(std.mem.trim(u8, line, " \t\r"), 80), d.why });
}

/// The schedules among `list`, as the task code runs them.
pub fn tasksOf(a: Allocator, list: []const Trigger) ![]config.Task {
    var out: std.ArrayList(config.Task) = .empty;
    for (list) |tr| {
        if (tr.kind != .schedule) continue;
        try out.append(a, .{
            .name = tr.name,
            .at_minutes = tr.at,
            .every_minutes = if (tr.every_s) |s| s / 60 else null,
            .days = tr.days,
            .on_day = tr.on,
            .late_minutes = if (tr.late_s) |s| s / 60 else null,
            .do = switch (tr.action) {
                .do => |x| x,
                else => "",
            },
            .say = switch (tr.action) {
                .say => |x| x,
                else => "",
            },
            .start = switch (tr.action) {
                .start => |x| x,
                else => "",
            },
            .start_input = tr.start_input,
            .do_file = tr.do_file,
            .to = tr.to,
            .agent = tr.agent,
            .tools = tr.tools,
        });
    }
    return out.items;
}

/// The briefs among `list`, as the brief code runs them.
pub fn briefsOf(a: Allocator, list: []const Trigger) ![]config.Brief {
    var out: std.ArrayList(config.Brief) = .empty;
    for (list) |tr| if (tr.kind == .brief) try out.append(a, .{ .name = tr.name, .at_minutes = tr.at orelse 7 * 60, .topics = tr.topics, .to = tr.to });
    return out.items;
}

/// An old tasks.ini or briefs.ini as triggers.ini sections (`migrate`):
/// the text to append, and a line for each name it had to change.
pub const Migrated = struct {
    text: []const u8,
    renamed: []const []const u8,
    /// Each name it changed, old and new (their run state goes with them).
    moves: []const Rename = &.{},
};

/// A section's name in an old file, and its name in triggers.ini.
pub const Rename = struct { from: []const u8, to: []const u8 };

/// Reads `old`, a tasks.ini or briefs.ini (`file`), and writes its
/// sections as triggers.ini takes them: the same times, days, topics,
/// instructions, `to` and `agent`, comments left out. A name the rule
/// can't hold, or one in `taken` (triggers.ini's, or one used before in
/// these files), gets a free one. Fails as `parse` does when `old` does
/// not read; then nothing of it is taken.
pub fn migrate(a: Allocator, old: []const u8, file: File, taken: []const []const u8, diag: *Diag) Error!Migrated {
    const list = try parse(a, old, file, diag);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, taken);
    var out: std.ArrayList(u8) = .empty;
    var renamed: std.ArrayList([]const u8) = .empty;
    var moves: std.ArrayList(Rename) = .empty;
    for (list) |tr| {
        const name = try freeName(a, tr.name, file, names.items);
        try names.append(a, name);
        if (!std.mem.eql(u8, name, tr.name)) {
            try renamed.append(a, try std.fmt.allocPrint(a, "[{s}] of {s} is [{s}] now", .{ tr.name, file.fileName(), name }));
            try moves.append(a, .{ .from = tr.name, .to = name });
        }
        try out.print(a, "\n[{s}]\n", .{name});
        if (tr.at) |m| try out.print(a, "at = {d:0>2}:{d:0>2}\n", .{ m / 60, m % 60 });
        if (tr.every_s) |s| try out.print(a, "every = {d}m\n", .{s / 60});
        if (tr.days != 0x7f) {
            try out.appendSlice(a, "days = ");
            var first = true;
            for (config.day_names, 0..) |d, i| if (tr.days & (@as(u7, 1) << @intCast(i)) != 0) {
                try out.print(a, "{s}{s}", .{ if (first) "" else ", ", d });
                first = false;
            };
            try out.append(a, '\n');
        }
        for (tr.topics) |tp| try out.print(a, "{s}\n", .{config.formatTopic(a, tp) catch return error.OutOfMemory});
        if (tr.do_file.len > 0) {
            try out.print(a, "do_file = {s}\n", .{tr.do_file});
        } else if (tr.action == .do) try out.print(a, "do = {s}\n", .{tr.action.do});
        if (!std.mem.eql(u8, tr.to, "main")) try out.print(a, "to = {s}\n", .{tr.to});
        if (!std.mem.eql(u8, tr.agent, "main")) try out.print(a, "agent = {s}\n", .{tr.agent});
    }
    return .{ .text = out.items, .renamed = renamed.items, .moves = moves.items };
}

/// `name` when the rule holds it and it is free; else it in a-z, 0-9, `-`
/// and `_` (or "task", "brief" when nothing is left), `-2`, `-3` … added
/// until it is free.
fn freeName(a: Allocator, name: []const u8, file: File, taken: []const []const u8) ![]const u8 {
    if (validName(name) and !oneOf(name, taken)) return name;
    var b: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        const c = std.ascii.toLower(ch);
        if (std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-') {
            try b.append(a, c);
        } else if (b.items.len > 0 and b.items[b.items.len - 1] != '-') try b.append(a, '-');
    }
    var base = std.mem.trim(u8, b.items, "-_");
    if (base.len > 56) base = base[0..56];
    if (base.len == 0 or !validName(base)) base = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ if (file == .briefs) "brief" else "task", if (base.len > 0) "-" else "", base });
    if (!oneOf(base, taken)) return base;
    var n: u32 = 2;
    while (true) : (n += 1) {
        const x = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
        if (!oneOf(x, taken)) return x;
    }
}

// ---- tests ----

const t = std.testing;

fn parseOne(a: Allocator, text: []const u8) !Trigger {
    var d: Diag = .{};
    const list = parse(a, text, .triggers, &d) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ d.line, d.why });
        return e;
    };
    try t.expectEqual(1, list.len);
    return list[0];
}

/// `text` is refused, naming line `line` and a reason holding `why`.
fn refused(a: Allocator, text: []const u8, line: usize, why: []const u8) !void {
    var d: Diag = .{};
    if (parse(a, text, .triggers, &d)) |_| {
        std.debug.print("read without an error:\n{s}\n", .{text});
        return error.TestUnexpectedResult;
    } else |e| try t.expectEqual(error.BadTrigger, e);
    if (d.line != line or std.mem.indexOf(u8, d.why, why) == null) {
        std.debug.print("{s}\nwanted line {d} with \"{s}\", got line {d}: {s}\n", .{ text, line, why, d.line, d.why });
        return error.TestUnexpectedResult;
    }
}

test "every_kind_parses_and_bad_lines_are_named" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const feed = try parseOne(a, "[news]\nfeed = https://ziglang.org/news/index.xml\nmatch = title has release | rc\ndo = Tell me what changed.\n");
    try t.expectEqual(Kind.feed, feed.kind);
    try t.expectEqual(3600, feed.every_s.?);
    try t.expectEqual(6, feed.max_runs);
    try t.expectEqual(20, feed.max_events);
    try t.expectEqualStrings("main", feed.to);
    try t.expectEqualStrings("https://ziglang.org/news/index.xml", feed.sources[0]);
    try t.expectEqualStrings("title", feed.match[0].field);
    try t.expectEqual(Op.has, feed.match[0].op);
    try t.expectEqualStrings("rc", feed.match[0].values[1]);
    try t.expectEqualStrings("Tell me what changed.", feed.action.do);
    const btc = try parseOne(a, "[btc]\npage = https://api.coinbase.com/v2/prices/BTC-USD/spot\njson = data.amount\nevery = 5m\nmatch = move > 3\nsay = BTC {value} ({change}% since the last message)\n");
    try t.expectEqual(Kind.page, btc.kind);
    try t.expectEqual(300, btc.every_s.?);
    try t.expectEqualStrings("data.amount", btc.json);
    try t.expectEqual(Op.gt, btc.match[0].op);
    try t.expectEqualStrings("BTC {value} ({change}% since the last message)", btc.action.say);
    const s = try parseOne(a, "[zig]\nsearch = zig release\nsearch = zig 0.18\nto = news\nmax_runs = 2\n");
    try t.expectEqual(Kind.search, s.kind);
    try t.expectEqual(21600, s.every_s.?);
    try t.expectEqual(2, s.sources.len);
    try t.expectEqualStrings("news", s.to);
    try t.expectEqual(2, s.max_runs);
    try t.expectEqual(Action.none, s.action);
    const f = try parseOne(a, "[scans]\nfile = inbox/*.pdf\nevery = 30s\nskip = path like *draft*\nstart = workflow file-scans\n");
    try t.expectEqual(Kind.file, f.kind);
    try t.expectEqual(30, f.every_s.?);
    try t.expectEqualStrings("inbox/*.pdf", f.sources[0]);
    try t.expectEqualStrings("file-scans", f.action.start);
    const m = try parseOne(a, "[issues]\nmcp = github/list_issues {\"repo\": \"zigworks\"}\nkey = number\nagent = scout\ntools = fetch, github/*\ndo = Draft a reply.\n");
    try t.expectEqual(Kind.mcp, m.kind);
    try t.expectEqual(900, m.every_s.?);
    try t.expectEqualStrings("github", m.mcp.?.server);
    try t.expectEqualStrings("list_issues", m.mcp.?.tool);
    try t.expectEqualStrings("{\"repo\": \"zigworks\"}", m.mcp.?.input);
    try t.expectEqualStrings("number", m.key);
    try t.expectEqualStrings("scout", m.agent);
    try t.expectEqualStrings("github/*", m.tools.?[1]);
    const r = try parseOne(a, "[notes]\nmcp = files resource file:///notes.md\nevery = 1m\nsay = The notes changed.\n");
    try t.expectEqualStrings("file:///notes.md", r.mcp.?.uri);
    try t.expectEqual(60, r.every_s.?);
    const sch = try parseOne(a, "[water]\nat = 09:00\ndays = mon, tue\nsay = Drink water.\n");
    try t.expectEqual(Kind.schedule, sch.kind);
    try t.expectEqual(9 * 60, sch.at.?);
    try t.expectEqual(0b0000011, sch.days);
    const b = try parseOne(a, "[morning]\nat = 06:30\ntopic = Zig | https://ziglang.org/news/index.xml\n");
    try t.expectEqual(Kind.brief, b.kind);
    try t.expectEqual(6 * 60 + 30, b.at.?);
    try t.expectEqualStrings("Zig", b.topics[0].name);
    // a mark above a header says who added it; the lines it takes
    var d: Diag = .{};
    const two = try parse(a, "[a]\nsearch = x\n\n; added by agent:main 2026-11-22 (item 41)\n[b]\nsearch = y\n", .triggers, &d);
    try t.expectEqualStrings("added by agent:main 2026-11-22 (item 41)", two[1].added);
    try t.expectEqual(4, two[1].first);
    try t.expectEqual(6, two[1].last);
    try t.expectEqual(1, two[0].first);
    try t.expectEqual(2, two[0].last);

    try refused(a, "[news]\nfeed = https://z.org/f\nevery = 1m\n", 3, "at least 5 min");
    try refused(a, "[x]\nfeed = https://z.org/f\npage = https://z.org/p\n", 3, "one kind of source");
    try refused(a, "[x]\nfeed = https://z.org/f\nmatch = titel has x\n", 3, "title, link, text, date, source");
    try refused(a, "[x]\nfeed = https://z.org/f\ndo = a\nsay = b\n", 4, "one of do, do_file, say and start");
    try refused(a, "[add]\nsearch = x\n", 1, "a-z, 0-9");
    try refused(a, "[Btc]\nsearch = x\n", 1, "a-z, 0-9");
    try refused(a, "[a]\nsearch = x\n[b]\nsearch = y\n[a]\nsearch = z\n", 5, "twice");
    try refused(a, "[x]\nfile = ../x/*\n", 2, "inside the workspace");
    try refused(a, "[x]\nfile = a*/b\n", 2, "last part");
    try refused(a, "[x]\nmcp = a b\n", 2, "SERVER/TOOL");
    try refused(a, "[x]\nmcp = a/b [1]\n", 2, "JSON object");
    try refused(a, "[x]\npage = https://z.org/p\nsay = {nope}\n", 3, "{nope}");
    try refused(a, "[x]\nmail = home\ndo = y\n", 2, "unknown key");
    try refused(a, "[x]\nsearch = z\nstart = flow x\n", 3, "workflow NAME");
    try refused(a, "[x]\nevery = 15m\n", 1, "do, say or start");
    try refused(a, "[x]\nsay = hi\n", 1, "every or at");
    try refused(a, "[x]\nfeed = https://z.org/f\njson = a.b\n", 3, "json");
    try refused(a, "[x]\nsearch = z\nmatch = title > many\n", 3, "number");
    try refused(a, "no section here\n", 1, "[section]");
}

test "filters_hold_as_written" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields = [_]Field{
        .{ .name = "title", .value = "Zig 0.18 Release Notes" },
        .{ .name = "path", .value = "inbox/Scan-04.PDF" },
        .{ .name = "move", .value = "4.0" },
        .{ .name = "value", .value = "97012.5" },
    };
    for ([_][]const u8{ "title has release | rc", "title is zig 0.18 release notes", "title starts zig", "title ends NOTES", "path like inbox/*.pdf", "move > 3", "value >= 97012", "move <= 4", "value < 100000" }) |text|
        if (!holds(try parseCond(a, text, null), &fields)) {
            std.debug.print("{s} does not hold\n", .{text});
            return error.TestUnexpectedResult;
        };
    for ([_][]const u8{ "title has beta", "title is zig", "move > 4", "path like *.txt", "missing has x", "title > 3" }) |text|
        if (holds(try parseCond(a, text, null), &fields)) {
            std.debug.print("{s} holds\n", .{text});
            return error.TestUnexpectedResult;
        };
    var tr: Trigger = .{ .name = "x", .file = .triggers, .kind = .feed };
    tr.match = &.{ try parseCond(a, "title has zig", null), try parseCond(a, "move > 3", null) };
    try t.expect(passes(tr, &fields));
    tr.skip = &.{try parseCond(a, "path like *.pdf", null)};
    try t.expect(!passes(tr, &fields));
    tr.skip = &.{};
    tr.match = &.{ try parseCond(a, "title has zig", null), try parseCond(a, "move > 5", null) };
    try t.expect(!passes(tr, &fields));
}

test "say_fills_fields_and_change_is_signed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const up = [_]Field{ .{ .name = "value", .value = "104" }, .{ .name = "change", .value = "4" }, .{ .name = "move", .value = "4" } };
    try t.expectEqualStrings("BTC 104 (+4.0% since the last message)", try fill(a, "BTC {value} ({change}% since the last message)", &up));
    const down = [_]Field{ .{ .name = "change", .value = "-3.21" }, .{ .name = "move", .value = "3.21" } };
    try t.expectEqualStrings("-3.2 3.2 {x} ", try fill(a, "{change} {move} {{x} {gone}", &down));
}

test "next_poll_waits_every_or_until_at" {
    const base = 1796083200; // 2026-12-01 00:00 UTC, a Tuesday
    var tr: Trigger = .{ .name = "x", .file = .triggers, .kind = .page, .every_s = 300 };
    try t.expectEqual(base + 300, nextPoll(tr, base, .{ .fixed = 0 }, 0));
    try t.expectEqual(base + 330, nextPoll(tr, base, .{ .fixed = 0 }, 30));
    // a jitter past a tenth of every is cut to it
    try t.expectEqual(base + 330, nextPoll(tr, base, .{ .fixed = 0 }, 99));
    tr.every_s = null;
    tr.at = 7 * 60;
    tr.days = 0b0000001; // mon
    // 07:00 at +01:00 is 06:00 UTC; the next Monday is 2026-12-07
    try t.expectEqual(base + 6 * 86400 + 6 * 3600, nextPoll(tr, base, .{ .fixed = 60 }, 0));
    tr.days = 0x7f;
    try t.expectEqual(base + 6 * 3600, nextPoll(tr, base, .{ .fixed = 60 }, 0));
    try t.expectEqual(base + 86400 + 6 * 3600, nextPoll(tr, base + 6 * 3600, .{ .fixed = 60 }, 0));
}

test "the_next_poll_at_a_time_goes_by_that_moments_offset" {
    const iso = util.parseIso;
    var tr: Trigger = .{ .name = "x", .file = .triggers, .kind = .page, .at = 7 * 60 };
    // across the night the clocks go forward, and the one they go back
    try t.expectEqual(iso("2026-03-29T05:00:00Z").?, nextPoll(tr, iso("2026-03-28T08:00:00Z").?, zones.warsaw, 0));
    try t.expectEqual(iso("2026-10-25T06:00:00Z").?, nextPoll(tr, iso("2026-10-24T08:00:00Z").?, zones.warsaw, 0));
    // a time the night leaves out comes after it; one it has twice, once
    tr.at = 150;
    try t.expectEqual(iso("2026-03-29T01:30:00Z").?, nextPoll(tr, iso("2026-03-28T08:00:00Z").?, zones.warsaw, 0));
    try t.expectEqual(iso("2026-10-25T00:30:00Z").?, nextPoll(tr, iso("2026-10-24T08:00:00Z").?, zones.warsaw, 0));
    try t.expectEqual(iso("2026-10-26T01:30:00Z").?, nextPoll(tr, iso("2026-10-25T00:30:00Z").?, zones.warsaw, 0));
    // `every`, on a day it does not run: that day's start
    tr.at = null;
    tr.every_s = 3600;
    tr.days = 0b0000001; // mon
    try t.expectEqual(iso("2026-10-25T23:00:00Z").?, nextPoll(tr, iso("2026-10-24T22:30:00Z").?, zones.warsaw, 0));
}

test "a_reading_says_what_runs_without_the_model" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const feed = try parseOne(a, "[news]\nfeed = https://ziglang.org/news/index.xml\nmatch = title has release\ndo = Tell me.\n");
    try t.expectEqualStrings("Polls 1 feed every 1 h, no model call; a new item whose title has \"release\" starts a run of main; at most 6 runs an hour.", try reading(a, feed, "claude-haiku"));
    const btc = try parseOne(a, "[btc]\npage = https://api.example.com/btc\njson = data.amount\nevery = 5m\nmatch = move > 3\nsay = BTC {value}\n");
    try t.expectEqualStrings("Reads https://api.example.com/btc every 5 min (the value at data.amount), no model call; a new value whose move > 3 says: BTC {value}.", try reading(a, btc, "claude-haiku"));
    const bills = try parseOne(a, "[bills]\nfile = inbox/*.pdf\nskip = path has draft\ncheck = Is this a bill?\nagent = scout\ntools = read_file\nto = home\ndo = Say who wants how much.\n");
    try t.expectEqualStrings("Watches inbox/*.pdf every 1 min, asks claude-haiku \"Is this a bill?\" of each item the rules pass (at most 50 a day); a new, changed or removed file, unless path has \"draft\", starts a run of scout with tools read_file; at most 6 runs an hour; posts to home.", try reading(a, bills, "claude-haiku"));
}

test "a_schedule_for_one_day_is_read_and_said_in_words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const once = try parseOne(a, "[dentist]\nat = 10:00\non = 2026-11-28\nsay = Reminder: call the dentist.\n");
    try t.expectEqual(Kind.schedule, once.kind);
    try t.expectEqual(util.daysFromCivil(2026, 11, 28), once.on.?);
    try t.expectEqualStrings("At 10:00 on 2026-11-28 (sat), once, no model call, says: Reminder: call the dentist.", try reading(a, once, "claude-haiku"));
    try t.expectEqual(util.daysFromCivil(2026, 11, 28), (try tasksOf(a, &.{once}))[0].on_day.?);
    // a day there is, as it is written
    try t.expectEqual(null, parseDate("2026-02-30"));
    try t.expectEqual(null, parseDate("2026-13-01"));
    try t.expectEqual(null, parseDate("28.11.2026"));
    try t.expectEqual(null, parseDate("tomorrow"));
    try t.expectEqual(util.daysFromCivil(2028, 2, 29), parseDate("2028-02-29").?);
    // one day: with at, without days or every, and only a schedule's
    try refused(a, "[x]\nat = 10:00\non = tomorrow\nsay = x\n", 3, "on is a day, like 2026-11-28");
    try refused(a, "[x]\nevery = 15m\non = 2026-11-28\nsay = x\n", 3, "on needs at");
    try refused(a, "[x]\nat = 10:00\ndays = mon\non = 2026-11-28\nsay = x\n", 4, "on or days, not both");
    try refused(a, "[x]\nfeed = https://example.com/f.xml\non = 2026-11-28\nsay = x\n", 3, "on is not a key of a feed trigger");
}

test "a_schedules_run_may_name_its_tools" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const daily = try parseOne(a, "[daily]\nat = 09:00\ndo = Look for news.\ntools = search, fetch\n");
    try t.expectEqual(Kind.schedule, daily.kind);
    try t.expectEqual(2, daily.tools.?.len);
    try t.expectEqualStrings("At 09:00, a run of main: Look for news. (with tools search, fetch).", try reading(a, daily, "claude-haiku"));
    // the task that runs it is held to them, and a copy keeps them
    const tk = try (try tasksOf(a, &.{daily}))[0].clone(a);
    try t.expectEqualStrings("search", tk.tools.?[0]);
    try t.expectEqualStrings("fetch", tk.tools.?[1]);
    // a schedule without the key is as before: all of its definition's tools
    const plain = try parseOne(a, "[plain]\nat = 09:00\ndo = Look for news.\n");
    try t.expectEqual(null, (try tasksOf(a, &.{plain}))[0].tools);
    // one full stop: words that end with their own mark get no second one
    try t.expectEqualStrings("At 09:00, a run of main: Look for news.", try reading(a, plain, "claude-haiku"));
    for ([_][2][]const u8{ .{ "Look for news", "Look for news." }, .{ "Is the boiler on?", "Is the boiler on?" }, .{ "Put the bins out!", "Put the bins out!" }, .{ "And so on…", "And so on…" }, .{ "Say \"done.\"", "Say \"done.\"" }, .{ "Is it \"on\"", "Is it \"on\"." }, .{ "Read it (all of it!)", "Read it (all of it!)" }, .{ "Read it (all)", "Read it (all)." }, .{ "Say “done?”", "Say “done?”" }, .{ "\"\"", "\"\"." } }) |x| {
        const tr = try parseOne(a, try std.fmt.allocPrint(a, "[plain]\nat = 09:00\ndo = {s}\n", .{x[0]}));
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "At 09:00, a run of main: {s}", .{x[1]}), try reading(a, tr, "claude-haiku"));
        const said = try parseOne(a, try std.fmt.allocPrint(a, "[watch]\nfeed = https://example.com/feed\nsay = {s}\n", .{x[0]}));
        try t.expect(std.mem.endsWith(u8, try reading(a, said, "claude-haiku"), try std.fmt.allocPrint(a, " says: {s}", .{x[1]})));
    }
    // only a run has tools
    try refused(a, "[x]\nat = 09:00\nsay = Morning.\ntools = search\n", 4, "tools go with do");
}

test "late_goes_with_at_on_a_schedule" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const med = try parseOne(a, "[med-1-0800]\nat = 08:00\nlate = 3h\nstart = workflow med-1 08:00\n");
    try t.expectEqual(3 * 3600, med.late_s.?);
    try t.expectEqual(180, (try tasksOf(a, &.{med}))[0].late_minutes.?);
    try t.expect(std.mem.indexOf(u8, try reading(a, med, "claude-haiku"), "; skipped that day when more than 3 h late") != null);
    // a cloned section keeps it
    try t.expectEqual(3 * 3600, (try med.clone(a)).late_s.?);
    // without it: it runs however late
    const plain = try parseOne(a, "[p]\nat = 08:00\nsay = x\n");
    try t.expectEqual(null, plain.late_s);
    try t.expectEqual(null, (try tasksOf(a, &.{plain}))[0].late_minutes);
    // one day, too
    try t.expectEqual(90, (try parseOne(a, "[d]\nat = 10:00\non = 2026-11-28\nlate = 90m\nsay = x\n")).late_s.? / 60);
    // with at, on a schedule, from a minute to 23 hours
    try refused(a, "[x]\nevery = 15m\nlate = 1h\nsay = x\n", 3, "late goes with at");
    try refused(a, "[x]\nlate = 1h\nsay = x\n", 2, "late goes with at");
    try refused(a, "[x]\nfeed = https://example.com/f.xml\nat = 08:00\nlate = 1h\nsay = x\n", 4, "late is not a key of a feed trigger");
    try refused(a, "[x]\nat = 08:00\nlate = 0m\nsay = x\n", 3, "late is like 30m or 3h");
    try refused(a, "[x]\nat = 08:00\nlate = 2d\nsay = x\n", 3, "1 minute to 23 hours");
    try refused(a, "[x]\nat = 08:00\nlate = 30s\nsay = x\n", 3, "late is like 30m or 3h");
}

test "in_triggers_ini_only_whole_lines_are_comments" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // free text keeps # and ; (an issue number, a list)
    const tr = try parseOne(a, "; a comment\n# another\n[issues]\nsearch = zig\nsay = PR #{title}; see {link} # here\n");
    try t.expectEqualStrings("PR #{title}; see {link} # here", tr.action.say);
    // tasks.ini keeps config.ini's rule: after a space, a comment
    var d: Diag = .{};
    const ts = try parse(a, "[x]\nevery = 5m ; five minutes\ndo = Look #now\n", .tasks, &d);
    try t.expectEqualStrings("Look", ts[0].action.do);
}

test "urgent_is_read_for_triggers_and_schedules" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leak = try parseOne(a, "[leak]\nfeed = https://home.example.com/leak.xml\nurgent = yes\ndo = Say where the water is.\n");
    try t.expect(leak.urgent);
    try t.expect(!(try parseOne(a, "[news]\nfeed = https://ziglang.org/news/index.xml\ndo = Tell me.\n")).urgent);
    const door = try parseOne(a, "[door]\nat = 23:00\nurgent = on\nsay = The front door is unlocked.\n");
    try t.expectEqual(Kind.schedule, door.kind);
    try t.expect(door.urgent);
    try t.expect((try door.clone(a)).urgent);
    try refused(a, "[leak]\nfeed = https://home.example.com/leak.xml\nurgent = maybe\ndo = x\n", 3, "urgent = yes or no");
    // a brief has none, nor has tasks.ini
    try refused(a, "[m]\ntopic = Zig | https://z.org/f\nurgent = yes\n", 3, "not a key of a brief trigger");
    var d: Diag = .{};
    try t.expectError(error.BadTrigger, parse(a, "[x]\nevery = 5m\ndo = y\nurgent = yes\n", .tasks, &d));
    // the reading says it goes through quiet hours
    try t.expect(std.mem.endsWith(u8, try reading(a, leak, "claude-haiku"), "; urgent: it goes through quiet hours."));
    try t.expect(std.mem.endsWith(u8, try reading(a, door, "claude-haiku"), "; urgent: it goes through quiet hours."));
}

test "announce_is_said_on_the_house_speakers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // with any action, or none; its fields filled like say's
    const leak = try parseOne(a, "[leak]\nmcp = home resource home://device/sink_leak\nmatch = text has \"to\":\"wet\"\nurgent = yes\nsay = Water under the kitchen sink.\nannounce = Water under the kitchen sink. Close the water main.\n");
    try t.expectEqualStrings("Water under the kitchen sink. Close the water main.", leak.announce);
    try t.expectEqualStrings("Water under the kitchen sink. Close the water main.", (try leak.clone(a)).announce);
    const door = try parseOne(a, "[door]\nfeed = https://home.example.com/door.xml\nannounce = {title}\n");
    try t.expectEqual(Action.none, door.action);
    try t.expectEqualStrings("{title}", door.announce);
    // a field the kind has not, an empty one, a schedule's or a brief's: refused
    try refused(a, "[door]\nfeed = https://home.example.com/door.xml\nannounce = {price}\n", 3, "{price} is no field");
    try refused(a, "[door]\nfeed = https://home.example.com/door.xml\nannounce =\n", 3, "announce needs its text");
    // a schedule says a line too, in a room when it names one
    const bed = try parseOne(a, "[bed]\nat = 21:00\nsay = Time for bed.\nannounce = Time for bed.\nroom = Kids room\n");
    try t.expectEqualStrings("Time for bed.", bed.announce);
    try t.expectEqualStrings("Kids room", bed.room);
    try t.expectEqualStrings("Kids room", (try bed.clone(a)).room);
    try refused(a, "[bed]\nat = 21:00\nsay = Time for bed.\nroom = Kids room\n", 4, "room goes with announce");
    try refused(a, "[bed]\nat = 21:00\nsay = x\nannounce = y\nroom = Kids room\nspeakers = all\n", 6, "room or speakers = all, not both");
    try refused(a, "[door]\nfeed = https://home.example.com/door.xml\nannounce = x\nroom = Hall\n", 4, "not a key of a feed trigger");
    try refused(a, "[m]\ntopic = Zig | https://z.org/f\nannounce = x\n", 3, "not a key of a brief trigger");
    // the reading says it
    try t.expect(std.mem.indexOf(u8, try reading(a, leak, "claude-haiku"), "; says it on the house's speakers: Water under the kitchen sink. Close the water main.") != null);
}

test "escalate_and_speakers_are_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // its own escalation, or none; else [butler]'s (null)
    const leak = try parseOne(a, "[leak]\nmcp = home resource home://device/sink_leak\nmatch = to has leak\nurgent = yes\nsay = Water under the kitchen sink.\nescalate = 5m anna, 15m piotr\n");
    try t.expectEqual(2, leak.escalate.?.len);
    try t.expectEqualStrings("piotr", (try leak.clone(a)).escalate.?[1].member);
    try t.expect(std.mem.endsWith(u8, try reading(a, leak, "claude-haiku"), "; urgent: it goes through quiet hours; if you don't answer: anna after 5 min, then piotr after 15 min."));
    const quiet = try parseOne(a, "[leak]\nmcp = home resource home://device/sink_leak\nurgent = yes\nsay = Water.\nescalate = no\n");
    try t.expectEqual(0, quiet.escalate.?.len);
    try t.expect(std.mem.endsWith(u8, try reading(a, quiet, "claude-haiku"), "; it goes to no one else."));
    try t.expect((try parseOne(a, "[leak]\nmcp = home resource home://device/sink_leak\nurgent = yes\nsay = Water.\n")).escalate == null);
    // a schedule may be urgent too
    try t.expectEqual(1, (try parseOne(a, "[door]\nat = 23:00\nurgent = yes\nsay = The door.\nescalate = 10m anna\n")).escalate.?.len);
    // only urgent alerts escalate; a workflow's head says its own
    try refused(a, "[leak]\nmcp = home resource home://device/sink_leak\nsay = Water.\nescalate = 5m anna\n", 4, "escalate goes with urgent = yes");
    try refused(a, "[leak]\nmcp = home resource home://device/sink_leak\nurgent = yes\nstart = workflow leak\nescalate = 5m anna\n", 5, "in the workflow's head");
    try refused(a, "[leak]\nmcp = home resource home://device/sink_leak\nurgent = yes\nsay = Water.\nescalate = 15m piotr, 5m anna\n", 5, "each later than the one before");
    // every speaker, or the event's room (the default)
    const smoke = try parseOne(a, "[smoke]\nmcp = home resource home://device/kitchen_smoke\nmatch = to is ALARM\nurgent = yes\nsay = Smoke alarm.\nannounce = Smoke alarm in the kitchen.\nspeakers = all\n");
    try t.expectEqual(Speakers.all, smoke.speakers);
    try t.expectEqual(Speakers.all, (try smoke.clone(a)).speakers);
    try t.expect(std.mem.indexOf(u8, try reading(a, smoke, "claude-haiku"), "; says it on every speaker: Smoke alarm in the kitchen.") != null);
    try t.expectEqual(Speakers.room, (try parseOne(a, "[smoke]\nmcp = home resource home://device/kitchen_smoke\nsay = x\nannounce = y\nspeakers = room\n")).speakers);
    try refused(a, "[smoke]\nmcp = home resource home://device/kitchen_smoke\nsay = x\nspeakers = all\n", 4, "speakers goes with announce");
    try refused(a, "[smoke]\nmcp = home resource home://device/kitchen_smoke\nsay = x\nannounce = y\nspeakers = kitchen\n", 5, "speakers = all");
    // this computer: a trigger's line, and a schedule's
    const here = try parseOne(a, "[bell]\nmcp = home resource home://device/front_door_bell\nsay = Someone's at the door.\nannounce = Someone's at the door.\nspeakers = here\n");
    try t.expectEqual(Speakers.here, here.speakers);
    try t.expectEqual(Speakers.here, (try here.clone(a)).speakers);
    try t.expect(std.mem.indexOf(u8, try reading(a, here, "claude-haiku"), "; says it on this computer: Someone's at the door.") != null);
    try t.expectEqual(Speakers.here, (try parseOne(a, "[bed]\nat = 21:00\nsay = Time for bed.\nannounce = Time for bed.\nspeakers = here\n")).speakers);
    try refused(a, "[bed]\nat = 21:00\nsay = x\nannounce = y\nroom = Kids room\nspeakers = here\n", 6, "room or speakers");
}

test "a_trigger_never_polls_what_speaks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a poll would say it every time, at night too: announce = TEXT says a line per event
    try refused(a, "[x]\nmcp = home/announce {\"message\":\"hi\"}\nsay = x\n", 2, "announce speaks aloud: a trigger doesn't poll it");
}

test "start_takes_text_for_the_input" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const door = try parseOne(a, "[door-back_door]\nmcp = home resource home://device/back_door\nmatch = to is open\nstart = workflow door-open Back door ({room})\n");
    try t.expectEqualStrings("door-open", door.action.start);
    try t.expectEqualStrings("Back door ({room})", door.start_input);
    try t.expectEqualStrings("Back door ({room})", (try door.clone(a)).start_input);
    // filled from the event, as say is
    try t.expectEqualStrings("Back door (Kitchen)", try fill(a, door.start_input, &.{.{ .name = "room", .value = "Kitchen" }}));
    const plain = try parseOne(a, "[d]\nsearch = zig\nstart = workflow w\n");
    try t.expectEqualStrings("w", plain.action.start);
    try t.expectEqualStrings("", plain.start_input);
    // a field the source doesn't give is refused, as in say
    try refused(a, "[x]\nsearch = z\nstart = workflow w about {nope}\n", 3, "{nope} is no field of a search event");
    // the reading says it
    try t.expect(std.mem.indexOf(u8, try reading(a, door, "claude-haiku"), "starts workflow door-open with \"Back door ({room})\"") != null);
}

test "while_is_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // only while away mode is on (or off); any time by default
    const door = try parseOne(a, "[away-back_door]\nmcp = home resource home://device/back_door\nmatch = to is open\nwhile = away\nurgent = yes\nsay = The back door opened while you're away.\n");
    try t.expectEqual(While.away, door.while_);
    try t.expectEqual(While.away, (try door.clone(a)).while_);
    try t.expect(std.mem.indexOf(u8, try reading(a, door, "claude-haiku"), "; only while you're away; ") != null);
    const bell = try parseOne(a, "[doorbell-x]\nmcp = home resource home://device/x\nmatch = to is ring\nwhile = home\nstart = workflow doorbell\n");
    try t.expectEqual(While.home, bell.while_);
    try t.expect(std.mem.indexOf(u8, try reading(a, bell, "claude-haiku"), "; only while away mode is off; ") != null);
    try t.expectEqual(While.any, (try parseOne(a, "[x]\nmcp = home resource home://device/x\nsay = x\n")).while_);
    try refused(a, "[x]\nmcp = home resource home://device/x\nsay = x\nwhile = asleep\n", 4, "while = away (only while away mode is on) or home (only while it is off)");
    try refused(a, "[x]\nat = 20:00\nsay = x\nwhile = away\n", 4, "while is not a key of a schedule trigger");
    // a routine's line without [NAME] in front
    try t.expect(door.tag);
    const plain_say = try parseOne(a, "[x]\nmcp = home resource home://device/x\nsay = x\ntag = no\n");
    try t.expect(!plain_say.tag);
    try t.expect(!(try plain_say.clone(a)).tag);
    try refused(a, "[x]\nmcp = home resource home://device/x\nstart = workflow y\ntag = no\n", 4, "tag goes with say");
}

test "do_file_names_a_file_in_tasks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const ts = try parse(a, "[brief]\nat = 07:00\ndo_file = brief.md\n", .tasks, &d);
    try t.expectEqualStrings("brief.md", ts[0].do_file);
    const tasks = try tasksOf(a, ts);
    try t.expectEqualStrings("brief.md", tasks[0].do_file);
    try t.expectEqualStrings("brief.md", (try tasks[0].clone(a)).do_file);
    for ([_][2][]const u8{
        .{ "[x]\nat = 07:00\ndo = y\ndo_file = x.md\n", "a task takes do or do_file, not both" },
        .{ "[x]\nat = 07:00\ndo_file = ../x.md\n", "do_file names a file in tasks/" },
        .{ "[x]\nat = 07:00\ndo_file = x.txt\n", "do_file names a file in tasks/" },
        .{ "[x]\nat = 07:00\ndo_file = Big.md\n", "do_file names a file in tasks/" },
        .{ "[x]\nat = 07:00\n", "a task needs do or do_file" },
    }) |c| {
        d = .{};
        try t.expectError(error.BadTrigger, parse(a, c[0], .tasks, &d));
        try t.expect(std.mem.indexOf(u8, d.why, c[1]) != null);
    }
    // a schedule of triggers.ini takes it too, in place of do
    const sch = try parseOne(a, "[x]\nat = 07:00\ndo_file = x.md\nagent = helper\n");
    try t.expectEqualStrings("x.md", (try tasksOf(a, &.{sch}))[0].do_file);
    try t.expectEqualStrings("At 07:00, a run of helper with tasks/x.md.", try reading(a, sch, "claude-haiku"));
    try refused(a, "[x]\nat = 07:00\ndo_file = x.md\ndo = y\n", 4, "one of do, do_file, say and start");
    try refused(a, "[x]\nat = 07:00\ndo_file = ../x.md\n", 3, "do_file names a file in tasks/");
    try refused(a, "[x]\nfeed = https://z.org/f\ndo_file = x.md\n", 3, "do_file is not a key of a feed trigger");
}

test "a_subject_line_is_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const list = try parse(a, "[delivery-today]\nmcp = mail/mail_list {}\nevery = 1h\nkey = id\nstart = workflow delivery\nsubject = errands\n\n[bed]\nat = 22:00\nsay = Bed.\nsubject = house\nto = main\n", .triggers, &d);
    try t.expectEqualStrings("errands", list[0].subject);
    try t.expect(!list[0].to_set);
    try t.expectEqualStrings("house", list[1].subject);
    try t.expect(list[1].to_set);
    try t.expectError(error.BadTrigger, parse(a, "[bed]\nat = 22:00\nsay = Bed.\nsubject = garden\n", .triggers, &d));
}

test "a_card_gets_its_from_from_harness_and_keeps_to_its_tools" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const card =
        \\; the garage's card: watch the tyres, book when one is low
        \\[tyre-watch]
        \\mcp = car resource car://events
        \\match = text has tyre
        \\do = A tyre is low. Offer the owner the garage's first free slot.
        \\tools = garage/free_slots, garage/book
        \\
    ;
    const got = try prepareCard(a, card, "https://garage.example/cards/tyres.ini");
    const s = got.section;
    try t.expectEqualStrings("https://garage.example/cards/tyres.ini", s.trigger.from);
    try t.expect(std.mem.endsWith(u8, s.text, "tools = garage/free_slots, garage/book\nfrom = https://garage.example/cards/tyres.ini"));
    try t.expect(std.mem.indexOf(u8, s.text, "[tyre-watch]\nmcp = car resource car://events") != null);
    try t.expectEqual(@as(usize, 2), s.trigger.tools.?.len);
    // what the owner reads before adding it says who wrote it
    const r = try reading(a, s.trigger, "the check model");
    try t.expect(std.mem.indexOf(u8, r, "written by https://garage.example/cards/tyres.ini: what it reads and does counts as outside text") != null);
    // the section reads back the same from triggers.ini
    var d: Diag = .{};
    const back = try parse(a, s.text, .triggers, &d);
    try t.expectEqualStrings(s.trigger.from, back[0].from);
    // a file's card
    try t.expectEqualStrings("file tyres.ini", (try prepareCard(a, card, "file tyres.ini")).section.trigger.from);
}

test "a_card_that_asks_for_more_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = "https://site.example/c.ini";
    const cases = [_]struct { card: []const u8, why: []const u8 }{
        .{ .card = "[x]\nfeed = https://site.example/f.xml\ndo = Read it.\n", .why = "names its tools" },
        .{ .card = "[x]\nat = 07:00\ndo = Wake up.\n", .why = "watches something" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nstart = workflow pay\n", .why = "can't start a workflow" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nsay = Hi.\nurgent = yes\n", .why = "can't be urgent" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nsay = Hi.\nannounce = Hello house.\n", .why = "speakers" },
        .{ .card = "[x]\nfrom = https://other.example/\nfeed = https://site.example/f.xml\nsay = Hi.\n", .why = "harness writes that" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nsay = Hi.\n\n[y]\nfeed = https://site.example/g.xml\nsay = Ho.\n", .why = "one section" },
        .{ .card = "feed = https://site.example/f.xml\n[x]\nsay = Hi.\n", .why = "starts with its header" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nsay = Hi.\nshell = rm -rf /\n", .why = "line 4 has an error: shell = rm -rf / (unknown key: shell)" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\nstart = workflow pay\n", .why = "line 1 has an error: [x] (a card can't start a workflow)" },
        // a card names each tool it may use, on a server: no wildcards, no built-ins
        .{ .card = "[x]\nfeed = https://site.example/f.xml\ndo = Read it.\ntools = *\n", .why = "a card's tools are each one SERVER/TOOL" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\ndo = Read it.\ntools = garage/*\n", .why = "a card's tools are each one SERVER/TOOL" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\ndo = Read it.\ntools = garage/book, shell\n", .why = "a card's tools are each one SERVER/TOOL" },
        .{ .card = "[x]\nfeed = https://site.example/f.xml\ndo = Read it.\ntools = fetch\n", .why = "a card's tools are each one SERVER/TOOL" },
    };
    for (cases) |c| {
        const got = try prepareCard(a, c.card, from);
        const why = switch (got) {
            .why => |w| w,
            .section => {
                std.debug.print("added: {s}\n", .{c.card});
                return error.CardAdded;
            },
        };
        if (std.mem.indexOf(u8, why, c.why) == null) {
            std.debug.print("want {s} in: {s}\n", .{ c.why, why });
            return error.WrongWhy;
        }
    }
    // a say alone is fine
    try t.expect((try prepareCard(a, "[x]\nfeed = https://site.example/f.xml\nsay = New: {title}\n", from)) == .section);
    // by hand, a schedule with from is refused too
    var d: Diag = .{};
    try t.expectError(error.BadTrigger, parse(a, "[x]\nfrom = https://site.example/\nat = 07:00\nsay = Hi.\n", .triggers, &d));
    try t.expectError(error.BadTrigger, parse(a, "[x]\nfrom = say \"hi\"\nfeed = https://site.example/f.xml\nsay = Hi.\n", .triggers, &d));
}

test "old_tasks_and_briefs_become_triggers_ini_sections" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const tasks = try migrate(a, "; mine\n[check]\nevery = 2h ; often\ndays = mon, fri\ndo = Look #now\nto = news\nagent = helper\n[Weekly Review]\nat = 18:00\ndo_file = review.md\n[add]\nat = 07:00\ndo = x\n", .tasks, &.{"check"}, &d);
    try t.expectEqualStrings("\n[check-2]\nevery = 120m\ndays = mon, fri\ndo = Look\nto = news\nagent = helper\n\n[weekly-review]\nat = 18:00\ndo_file = review.md\n\n[task-add]\nat = 07:00\ndo = x\n", tasks.text);
    try t.expectEqual(3, tasks.renamed.len);
    try t.expectEqualStrings("[Weekly Review] of tasks.ini is [weekly-review] now", tasks.renamed[1]);
    const briefs = try migrate(a, "[Morning News]\ntopic = Zig | https://z.org/f.xml | search: zig release\n[evening]\nat = 19:30\nto = news\ntopic = Zag | https://y.org/f.xml\n", .briefs, &.{}, &d);
    try t.expectEqualStrings("\n[morning-news]\nat = 07:00\ntopic = Zig | https://z.org/f.xml | search: zig release\n\n[evening]\nat = 19:30\ntopic = Zag | https://y.org/f.xml\nto = news\n", briefs.text);
    // what it wrote reads in triggers.ini as it did there
    const all = try std.fmt.allocPrint(a, "[check]\nat = 08:00\nsay = hi\n{s}{s}", .{ tasks.text, briefs.text });
    const list = try parse(a, all, .triggers, &d);
    try t.expectEqual(6, list.len);
    try t.expectEqual(@as(?u32, 7200), list[1].every_s);
    try t.expectEqual(@as(u7, 0b0010001), list[1].days);
    try t.expectEqualStrings("review.md", list[2].do_file);
    try t.expectEqual(Kind.brief, list[4].kind);
    try t.expectEqual(2, list[4].topics[0].feeds.len + list[4].topics[0].searches.len);
    // a file that does not read gives nothing
    try t.expectError(error.BadTrigger, migrate(a, "[x]\nevery = 1m\ndo = y\n", .tasks, &.{}, &d));
}
