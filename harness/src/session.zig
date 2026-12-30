//! The log as the session view: a run read back from the action log — the
//! message it started with, its model calls, its tool calls with the
//! gate's decisions, its helpers, its posts, and how it ended. `/session`,
//! `harness log runs` and `harness log session` read it; apps (gap 8) get
//! `raw`'s lines.
const std = @import("std");
const jv = @import("jv.zig");
const util = @import("util.zig");
const outside_mod = @import("outside.zig");
const masks_mod = @import("masks.zig");
const askshow = @import("askshow.zig");
const zones = @import("zones.zig");
const errwords = @import("errwords.zig");
const Io = std.Io;

/// One run, from its lines in the log.
pub const RunInfo = struct {
    rid: u64,
    time: []const u8,
    /// What it is called where it is shown is `start.title`.
    start: Start,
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

/// What a run's first line in the log says of it, for its title.
pub const Start = struct {
    /// The log's own name for it ("chat", "task morning", "chat/h1").
    label: []const u8 = "",
    /// What the gate goes by ("schedule:morning").
    by: []const u8 = "",
    /// The message or the task it started with; "" for a private one.
    text: []const u8 = "",
    private: bool = false,
    /// Delegated by another run.
    helper: bool = false,
    /// Its text is harness's own note (a job's report).
    job: bool = false,

    fn of(a: std.mem.Allocator, v: jv.Value) Start {
        const text = jv.get(v, "text");
        return .{
            .label = field(a, v, "run"),
            .by = field(a, v, "by"),
            .text = jv.str(text) orelse "",
            .private = jv.get(text, "bytes") != null,
            .helper = jv.get(v, "parent") != null,
            .job = outside_mod.ofJob(a, v),
        };
    }

    /// Whether its title is the words of the message it started with: where
    /// it is shown they stand in quotation marks, so they never read as
    /// harness's.
    pub fn says(s: Start, a: std.mem.Allocator) !bool {
        return std.mem.eql(u8, s.label, "chat") and !s.private and !s.job and (try firstWords(a, s.text)).len > 0;
    }

    /// What the run is called where it is shown: a conversation's by the
    /// first words of its message ("Private message" when it is private), a
    /// case's by the case ("Case 2: Lost parcel"), a helper by its number and its task's, a schedule's, a goal's, a
    /// trigger's, a workflow's and an app's own run by that word and its
    /// name ("Schedule: morning"), any other as the log has it. `masks`: the
    /// stored secrets' values, masked before the words are cut.
    pub fn title(s: Start, a: std.mem.Allocator, masks: ?*masks_mod.List) ![]const u8 {
        const chat = std.mem.eql(u8, s.label, "chat");
        if (chat or s.helper) {
            const text = if (masks) |m| try m.scrubAlloc(a, s.text) else s.text;
            const said = if (s.private) "" else try firstWords(a, (if (s.job) caseOf(text) else null) orelse text);
            if (chat) return if (s.private) private_title else if (said.len > 0) said else s.label;
            const n = s.label[if (std.mem.lastIndexOf(u8, s.label, "/h")) |i| i + 2 else 0..];
            return std.fmt.allocPrint(a, "Helper {s}{s}{s}", .{ n, if (said.len > 0) ": " else "", said });
        }
        const st = Started.of(s.by) orelse return s.label;
        const space = std.mem.indexOfScalar(u8, s.label, ' ') orelse return s.label;
        const kind = s.label[0..space];
        // (a workflow's label has its instance: "workflow 12/ask")
        if (!std.mem.eql(u8, kind, "workflow") and !std.mem.eql(u8, s.label[space + 1 ..], st.name)) return s.label;
        for ([_][]const u8{ "task", "brief", "goal", "trigger", "poll", "workflow", "app" }) |k|
            if (std.mem.eql(u8, kind, k)) return std.fmt.allocPrint(a, "{s}: {s}", .{ st.word, st.name });
        if (std.mem.eql(u8, kind, "test")) return std.fmt.allocPrint(a, "{s} test: {s}", .{ st.word, st.name });
        return s.label;
    }
};

/// Harness's note that starts a case's turn, from where the case's page
/// follows with its number and title (`cases.wakeText`); null: another note.
fn caseOf(text: []const u8) ?[]const u8 {
    const note = "(harness: case ";
    if (!std.mem.startsWith(u8, text, note)) return null;
    const n = text[note.len..][0 .. std.mem.indexOfScalar(u8, text[note.len..], ':') orelse return null];
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.first();
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Case ") or !std.mem.startsWith(u8, line["Case ".len..], n)) continue;
        if (std.mem.startsWith(u8, line["Case ".len + n.len ..], ": ")) return line;
    }
    return null;
}

/// The title of a private conversation's run.
pub const private_title = "Private message";

/// The letters a run's title has at most, its "…" aside.
const title_max = 60;

/// The first words of a message: its first line that has any, up to
/// `title_max` letters, cut at a word ("…" after it). "": it has none.
fn firstWords(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var lines = std.mem.splitAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var out: std.ArrayList(u8) = .empty;
        var letters: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            // spaces, and what a terminal would act on
            if (line[i] <= ' ' or line[i] == 0x7f) {
                i += 1;
                continue;
            }
            const from = i;
            while (i < line.len and line[i] > ' ' and line[i] != 0x7f) i += 1;
            // (what nobody sees, or turns text round, as its code)
            const word = try askshow.visible(a, line[from..i]);
            const n = lettersOf(word);
            const gap: usize = if (letters > 0) 1 else 0;
            if (letters + gap + n > title_max) {
                // a first word longer than a title
                if (letters == 0) {
                    var end: usize = 0;
                    var k: usize = 0;
                    while (end < word.len) {
                        const code = codeLen(word[end..]);
                        const wide = @max(code, 1);
                        if (k + wide > title_max) break;
                        end += if (code > 0) code else letterLen(word[end..]);
                        k += wide;
                    }
                    try out.appendSlice(a, word[0..end]);
                }
                try out.appendSlice(a, "…");
                return out.items;
            }
            if (gap > 0) try out.append(a, ' ');
            try out.appendSlice(a, word);
            letters += gap + n;
        }
        if (out.items.len > 0) return out.items;
    }
    return "";
}

/// The length of the code `s` starts with (`\u{202E}`, `\x{FF}`); 0: none.
fn codeLen(s: []const u8) usize {
    if (!std.mem.startsWith(u8, s, "\\u{") and !std.mem.startsWith(u8, s, "\\x{")) return 0;
    return (std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], '}') orelse return 0) + 1;
}

fn letterLen(s: []const u8) usize {
    return @min(s.len, std.unicode.utf8ByteSequenceLength(s[0]) catch 1);
}

fn lettersOf(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += letterLen(s[i..]);
    return n;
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

/// The run a line of harness's own names among its fields (a snapshot's).
fn namedRid(a: std.mem.Allocator, line: []const u8) ?u64 {
    if (std.mem.indexOf(u8, line, ",\"rid\":") == null) return null;
    const n = jv.int(jv.get(jv.parse(a, line) orelse return null, "rid")) orelse return null;
    return std.math.cast(u64, n);
}

fn seqOf(line: []const u8) ?u64 {
    const head = "{\"seq\":";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const comma = std.mem.indexOfScalarPos(u8, line, head.len, ',') orelse return null;
    return std.fmt.parseInt(u64, line[head.len..comma], 10) catch null;
}

/// `lines` of the log as the pages get them: a run's with the run's title
/// as its `run`, and with who started it as its `by` where the log has
/// what the gate goes by (a schedule's run started by hand is the owner's
/// in every line). The runs' first lines are looked for in `text`; a run
/// whose first line isn't there keeps the log's name for it.
pub fn titled(a: std.mem.Allocator, text: []const u8, lines: []const []const u8, masks: ?*masks_mod.List) ![]const []const u8 {
    // `logged`: its `by` as the first line has it, in quotation marks
    const First = struct { title: []const u8 = "", by: []const u8 = "", logged: []const u8 = "" };
    var firsts: std.AutoHashMapUnmanaged(u64, First) = .empty;
    const rids = try a.alloc(?u64, lines.len);
    for (lines, rids) |l, *rid| {
        rid.* = ridOf(l) orelse namedRid(a, l);
        if (rid.*) |r| try firsts.put(a, r, .{});
    }
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const rid = ridOf(l) orelse continue;
        if (seqOf(l) != rid) continue;
        const first = firsts.getPtr(rid) orelse continue;
        const v = jv.parse(a, l) orelse continue;
        first.* = .{ .title = try Start.of(a, v).title(a, masks), .by = starter(a, v), .logged = if (value(l, "by", 0)) |by| l[by.from..by.to] else "" };
    }
    const out = try a.alloc([]const u8, lines.len);
    for (lines, out, rids) |l, *o, named| {
        o.* = l;
        const rid = named orelse continue;
        const first = firsts.get(rid) orelse continue;
        if (first.title.len == 0) continue;
        var line: std.ArrayList(u8) = .empty;
        var rest: usize = 0;
        // the line's own fields come before any words in it, so the first
        // `run` is the run's (a line that only names the run has its own)
        if (ridOf(l) != null) if (value(l, "run", 0)) |run| {
            try line.appendSlice(a, l[0..run.from]);
            try util.jsonString(&line, a, first.title);
            rest = run.to;
        };
        if (value(l, "by", rest)) |by| if (first.logged.len > 0 and std.mem.eql(u8, l[by.from..by.to], first.logged)) {
            try line.appendSlice(a, l[rest..by.from]);
            try util.jsonString(&line, a, first.by);
            rest = by.to;
            if (seqOf(l) == rid) if (value(l, "started_by", rest)) |hand| if (hand.key == rest) {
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
                .start = .of(a, l.v),
                .by = starter(a, l.v),
                .conversation = field(a, l.v, "conversation"),
                .parent = if (jv.int(jv.get(l.v, "parent"))) |p| @as(u64, @intCast(@max(0, p))) else null,
            });
            continue;
        }
        // a turn's last line: its steps and why it ended, or its error; or
        // the line harness's next start wrote for it
        const failed = std.mem.eql(u8, field(a, l.v, "event"), "failed");
        const cut = cutOff(l);
        if (!cut and (!std.mem.eql(u8, l.kind, "turn") or (jv.get(l.v, "steps") == null and !failed))) continue;
        var i = out.items.len;
        while (i > 0) {
            i -= 1;
            if (out.items[i].rid != rid) continue;
            if (cut) {
                if (out.items[i].end.len == 0) out.items[i].end = cut_off_words;
                break;
            }
            out.items[i].steps = jv.int(jv.get(l.v, "steps"));
            const why = field(a, l.v, if (failed) "why" else "ended_by");
            out.items[i].end = if (why.len > 0) try errwords.say(a, why) else "answered";
            break;
        }
    }
    return out.items;
}

/// How a run ended that harness was killed in.
const cut_off_words = "Cut off: harness stopped.";

/// Whether a line is the one such a run gets at harness's next start.
fn cutOff(l: Line) bool {
    return std.mem.eql(u8, l.kind, "files") and std.mem.eql(u8, jv.str(jv.get(l.v, "event")) orelse "", "cut off");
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

/// A line's time on the owner's clock ("2026-12-22 14:03"); as it stands
/// when it can't be read.
fn onClock(a: std.mem.Allocator, iso: []const u8, zone: zones.Zone) ![]const u8 {
    const at = util.parseIso(iso) orelse return iso;
    var buf: [20]u8 = undefined;
    return a.dupe(u8, zone.stamp(&buf, at));
}

/// A line per run, the last `n`: id, time, title (a message's words in
/// quotation marks), who started it, its conversation, its steps, how it
/// ended (`harness log runs`).
pub fn runsText(a: std.mem.Allocator, text: []const u8, n: usize, zone: zones.Zone) ![]const u8 {
    const all = try runs(a, text);
    var out: std.ArrayList(u8) = .empty;
    for (all[all.len -| n ..]) |r| {
        const title = try r.start.title(a, null);
        const said = try r.start.says(a);
        try out.print(a, "{d}  {s}  {s}{s}{s}  by {s}  in {s}", .{ r.rid, try onClock(a, r.time, zone), if (said) "“" else "", title, if (said) "”" else "", if (r.by.len > 0) r.by else "?", if (r.conversation.len > 0) r.conversation else "-" });
        if (r.steps) |s| try out.print(a, "  {d} step{s}", .{ s, if (s == 1) "" else "s" });
        if (r.end.len > 0) try out.print(a, "  {s}", .{r.end});
        try out.append(a, '\n');
    }
    return out.items;
}

/// The seqs of the lines in the log `text` whose words another line has: a
/// message's while it waited in line (kind `chat`, event `queued`), which
/// its turn's first line, or the line it was changed in, names (`dropped`
/// and `turn failed` name it without its words). `coming`:
/// also those of the messages that still wait, whose turn's line is to come.
pub fn repeated(a: std.mem.Allocator, text: []const u8, coming: bool) ![]const u64 {
    const eql = std.mem.eql;
    var out: std.ArrayList(u64) = .empty;
    var waits: std.ArrayList(u64) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.indexOf(u8, l, "\"queued\"") == null and std.mem.indexOf(u8, l, "\"event\":\"start\"") == null) continue;
        const v = jv.parse(a, l) orelse continue;
        const kind = jv.str(jv.get(v, "kind")) orelse continue;
        const ev = jv.str(jv.get(v, "event")) orelse "";
        // harness started: what waited before never runs
        if (eql(u8, kind, "config") and eql(u8, ev, "start")) waits.clearRetainingCapacity();
        if (!eql(u8, kind, "turn") and !eql(u8, kind, "chat")) continue;
        if (jv.int(jv.get(v, "queued"))) |n| {
            const was: u64 = @intCast(@max(0, n));
            if (std.mem.indexOfScalar(u64, waits.items, was)) |i| _ = waits.orderedRemove(i);
            if (!eql(u8, ev, "dropped") and !eql(u8, ev, "turn failed")) try out.append(a, was);
        }
        if (eql(u8, kind, "chat") and eql(u8, ev, "queued")) try waits.append(a, seqOf(l) orelse continue);
    }
    if (coming) try out.appendSlice(a, waits.items);
    return out.items;
}

/// The log's last `n` lines, each as it is, without those `repeated` has
/// (`harness log tail`).
pub fn lastLines(a: std.mem.Allocator, text: []const u8, n: usize) ![]const u8 {
    const again = try repeated(a, text, false);
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |l| if (std.mem.indexOfScalar(u64, again, seqOf(l) orelse 0) == null) try lines.append(a, l);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items[lines.items.len -| n ..]) |l| try out.print(a, "{s}\n", .{l});
    return out.items;
}

/// What `/stop` wrote of a command that a run of a killed harness left.
const command_ended = "command ended";
const command_not_ended = "command not ended";

/// The run whose later story a line without a run of its own tells: an undo
/// of its changes, or what became of a command it left; null: it is none, or
/// one of a run before the log was begun anew (its number is higher than the
/// line's own, and another run got it since). The Log page takes the same
/// lines: `about` in apps/log/app.js.
fn tells(l: Line) ?u64 {
    const event = jv.str(jv.get(l.v, "event")) orelse return null;
    for ([_][]const u8{ "undo", command_ended, command_not_ended }) |e| {
        if (std.mem.eql(u8, event, e)) break;
    } else return null;
    const run = std.math.cast(u64, jv.int(jv.get(l.v, "run")) orelse return null) orelse return null;
    return if (run < l.seq) run else null;
}

fn inBrackets(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return if (s.len > 0) std.fmt.allocPrint(a, " ({s})", .{s}) else "";
}

/// What a line that `tells` says.
fn told(out: *std.ArrayList(u8), a: std.mem.Allocator, v: jv.Value) !void {
    const event = field(a, v, "event");
    if (std.mem.eql(u8, event, "undo")) return undoSaid(out, a, v);
    const why = try errwords.say(a, field(a, v, "why"));
    try out.appendSlice(a, if (std.mem.eql(u8, event, command_ended)) "Command ended" else "Command not ended");
    if (why.len > 0) try out.print(a, ": {s}", .{why});
}

/// What an undo's line says: how many files were put back and where, and
/// what was not. (The Log page says it in the same words: `undid` in
/// apps/log/app.js. A line has no number that is 0; an older one has only
/// `undone` and `left`.)
fn undoSaid(out: *std.ArrayList(u8), a: std.mem.Allocator, v: jv.Value) !void {
    const n = jv.int(jv.get(v, "undone")) orelse 0;
    var folders: std.ArrayList(u8) = .empty;
    var it = std.mem.splitSequence(u8, field(a, v, "folders"), ", ");
    while (it.next()) |f| try folders.print(a, "{s}{s}", .{ if (folders.items.len > 0) ", " else "", if (std.mem.eql(u8, f, "/")) "the workspace" else f });
    if (n > 0) {
        try out.print(a, "Undone: {d} file{s} in {s}", .{ n, if (n == 1) "" else "s", folders.items });
    } else if (folders.items.len > 0) {
        try out.print(a, "Undo: nothing put back in {s}", .{folders.items});
    } else try out.appendSlice(a, "Undo: no changes to put back");
    const left = jv.int(jv.get(v, "left")) orelse 0;
    if (left > 0) try out.print(a, "; {d} changed since, left as {s}", .{ left, if (left == 1) "it is" else "they are" });
    // changed by nobody: harness keeps no copy of what stands there
    const kept = jv.int(jv.get(v, "kept")) orelse 0;
    if (kept > 0) try out.print(a, "; {d} left as {s} is kept", .{ kept, if (kept == 1) "it is: no copy of it" else "they are: no copy of them" });
    const links = jv.int(jv.get(v, "links")) orelse 0;
    if (links > 0) try out.print(a, "; {d} {s} now, not undone", .{ links, if (links == 1) "is a link" else "are links" });
    // (`unremoved`: those of `failed` that were to be removed)
    const unremoved = @min(jv.int(jv.get(v, "unremoved")) orelse 0, jv.int(jv.get(v, "failed")) orelse 0);
    const failed = (jv.int(jv.get(v, "failed")) orelse 0) - unremoved;
    if (failed > 0) try out.print(a, "; {d} could not be put back", .{failed});
    if (unremoved > 0) try out.print(a, "; {d} could not be removed", .{unremoved});
    const already = jv.int(jv.get(v, "already")) orelse 0;
    if (already > 0) try out.print(a, "; {d} undone already", .{already});
    const theirs = jv.int(jv.get(v, "theirs")) orelse 0;
    if (theirs > 0) try out.print(a, "; {d} of a run undone before, left as {s}", .{ theirs, if (theirs == 1) "it is" else "they are" });
    const why = field(a, v, "why");
    if (why.len > 0) try out.print(a, "; {s}", .{why});
}

/// The lines of run `rid` and of the helpers it delegated, and those of what
/// became of it later (`tells`), as they are.
pub fn raw(a: std.mem.Allocator, text: []const u8, rid: u64) ![]const u8 {
    const lines = try parse(a, text);
    const mine = try members(a, lines, rid);
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    for (lines) |l| {
        if (!has(mine, l.rid orelse tells(l) orelse continue)) continue;
        if (l.rid != null) found = true;
        try out.appendSlice(a, l.raw);
        try out.append(a, '\n');
    }
    return if (found) out.items else "";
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
/// line, its posts, how it ended, what an undo put back, and whether `/stop`
/// ended a command it left. At most `max` bytes (0: all), then "harness log
/// session RID shows all". Null: no such run in `text`.
pub fn render(a: std.mem.Allocator, text: []const u8, rid: u64, max: usize, zone: zones.Zone) !?[]const u8 {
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
        } else if (cutOff(l) and hs.end.len == 0) {
            hs.end = "cut off: harness stopped";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    // a gate line that allowed a call: said with the tool's own line
    var pending: ?jv.Value = null;
    for (lines) |l| {
        const r = l.rid orelse {
            if (!has(mine, tells(l) orelse continue)) continue;
            try told(&out, a, l.v);
            try out.append(a, '\n');
            continue;
        };
        if (helpers.get(r)) |hs| {
            if (r == l.seq) try out.print(a, "Helper {s}: {s} ({d} model calls, {d} tool calls; {s})\n", .{ hs.label, util.cut(hs.task, 80), hs.models, hs.tools, if (hs.end.len > 0) hs.end else "no end in the log" });
            continue;
        }
        if (r != rid) continue;
        const v = l.v;
        if (r == l.seq) {
            found = true;
            const by = field(a, v, "by");
            try out.print(a, "Run {d}: {s}, by {s}, in {s}, {s}\n", .{ rid, try (Start{ .label = field(a, v, "run"), .by = by }).title(a, null), starter(a, v), field(a, v, "conversation"), try onClock(a, field(a, v, "time"), zone) });
            if (std.mem.eql(u8, l.kind, "turn")) {
                // someone else's words it started with are never the owner's
                try out.print(a, "{s}: {s}\n", .{ outside_mod.startLabel(std.mem.eql(u8, by, "owner"), try outside_mod.ofLine(a, v)), util.cut(field(a, v, "text"), 200) });
                continue;
            }
        }
        if (cutOff(l)) {
            const way = field(a, v, "way");
            try out.print(a, "{s}{s}{s}{s}\n", .{ cut_off_words, if (way.len > 0) " " else "", way, if (way.len > 0) "." else "" });
        } else if (std.mem.eql(u8, l.kind, "model")) {
            const result = field(a, v, "result");
            // omnigate's (and 0.3's, which name none) as before
            const provider = field(a, v, "provider");
            const label = if (provider.len == 0 or std.mem.eql(u8, provider, "omnigate")) "Model" else try std.fmt.allocPrint(a, "Model ({s})", .{provider});
            if (std.mem.eql(u8, result, "ok"))
                try out.print(a, "{s}: {d} in, {d} out\n", .{ label, jv.int(jv.get(v, "input_tokens")) orelse 0, jv.int(jv.get(v, "output_tokens")) orelse 0 })
            else
                try out.print(a, "{s}: {s}{s}\n", .{ label, try errwords.say(a, result), try inBrackets(a, util.cut(field(a, v, "detail"), 80)) });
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
                // harness's own line at a run's end has no text of the agent's
                const own = jv.get(v, "text") == null and jv.get(v, "after") != null;
                const words = if (own) try std.mem.replaceOwned(u8, a, field(a, v, "after"), "\n\n", " ") else field(a, v, "text");
                try out.print(a, "Posted to {s}: {s} ({s})\n", .{ to, util.cut(words, 80), if (own) "harness's own line" else if (implicit) "the reply, posted by harness" else if (final) "final" else "a note" });
            } else try out.print(a, "Not posted to {s} ({s}): {s}\n", .{ to, event, try errwords.say(a, field(a, v, "why")) });
        } else if (std.mem.eql(u8, l.kind, "turn")) {
            if (jv.get(v, "steps")) |_| {
                const why = field(a, v, "ended_by");
                const steps = jv.int(jv.get(v, "steps")) orelse 0;
                try out.print(a, "Ended: {s} in {d} step{s}\n", .{ if (why.len > 0) try errwords.say(a, why) else "answered", steps, if (steps == 1) "" else "s" });
            } else {
                const event = field(a, v, "event");
                if (std.mem.eql(u8, event, "answered in words"))
                    try out.print(a, "Owner: {s}\n", .{util.cut(field(a, v, "text"), 200)})
                else if (event.len > 0) try out.print(a, "{s}\n", .{event});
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
        .{ "client laptop", "client:laptop", "client laptop" },
    }) |x| try t.expectEqualStrings(x[2], try (Start{ .label = x[0], .by = x[1], .text = "Check the price." }).title(a, null));
    const text =
        \\{"seq":1,"time":"2026-12-20T10:00:00Z","kind":"turn","rid":1,"conversation":"main","run":"task check","by":"schedule:check","started_by":"owner","agent":"main","text":"a ,\"run\":\"x\""}
        \\{"seq":2,"time":"2026-12-20T10:00:01Z","kind":"model","rid":1,"conversation":"main","run":"task check","result":"ok"}
        \\{"seq":3,"time":"2026-12-20T10:00:02Z","kind":"task","name":"check","event":"done","run":"task check"}
        \\{"seq":4,"time":"2026-12-20T10:00:03Z","kind":"turn","rid":4,"conversation":"main","run":"task check","by":"schedule:check","agent":"main","text":"x"}
        \\{"seq":5,"time":"2026-12-20T10:00:04Z","kind":"files","event":"snapshot","folder":"notes","id":2,"label":"shell: ,\"by\":","rid":1,"agent":"main","by":"schedule:check"}
        \\{"seq":6,"time":"2026-12-20T10:00:05Z","kind":"files","event":"snapshot","folder":"notes","id":3,"rid":4,"agent":"main","by":"schedule:check"}
    ;
    const all = try runs(a, text);
    try t.expectEqual(2, all.len);
    try t.expectEqualStrings("Schedule: check", try all[0].start.title(a, null));
    try t.expectEqualStrings("owner", all[0].by);
    try t.expectEqualStrings("Schedule: check", try all[1].start.title(a, null));
    try t.expectEqualStrings("schedule:check", all[1].by);
    // its lines, as the pages get them; a line that is no run's stays
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const got = try titled(a, text, lines.items, null);
    try t.expectEqualStrings(
        \\{"seq":1,"time":"2026-12-20T10:00:00Z","kind":"turn","rid":1,"conversation":"main","run":"Schedule: check","by":"owner","agent":"main","text":"a ,\"run\":\"x\""}
    , got[0]);
    try t.expectEqualStrings(
        \\{"seq":2,"time":"2026-12-20T10:00:01Z","kind":"model","rid":1,"conversation":"main","run":"Schedule: check","result":"ok"}
    , got[1]);
    try t.expectEqualStrings(lines.items[2], got[2]);
    try expectHas(got[3], "\"run\":\"Schedule: check\",\"by\":\"schedule:check\"");
    // a snapshot's line names its run among its fields: the same origin
    try t.expect(std.mem.endsWith(u8, got[4], "\"id\":2,\"label\":\"shell: ,\\\"by\\\":\",\"rid\":1,\"agent\":\"main\",\"by\":\"owner\"}"));
    try t.expectEqualStrings(lines.items[5], got[5]);
    // a run whose first line isn't there keeps the log's label
    const cut_off = try titled(a, lines.items[1], lines.items[1..2], null);
    try t.expectEqualStrings(lines.items[1], cut_off[0]);
}

test "a_conversations_run_is_titled_by_the_first_words_of_its_message" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "What does the flat on Floriańska cost?", "What does the flat on Floriańska cost?" },
        // its first line that has words, its spaces as one
        .{ "\n  Why   does this\tfail?\nerror: x\n", "Why does this fail?" },
        // 60 letters, not bytes, and never half a word
        .{ "żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć ok", "żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć żółć…" },
        .{ "Look up the price of a two-bedroom flat near Kazimierz, please, today", "Look up the price of a two-bedroom flat near Kazimierz,…" },
        // but for a first word longer than that
        .{ "https://example.com/żżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżż", "https://example.com/żżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżżż…" },
        // nothing a terminal would act on
        .{ "a\x1b[31m b\x07", "a [31m b" },
        // what nobody sees, or turns text round, as its code, never cut
        .{ "a\u{202E}b \u{9b}31m \u{200b}c", "a\\u{202E}b \\u{009B}31m \\u{200B}c" },
        .{ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\u{202E}yyyy", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx…" },
        .{ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\u{202E}yyyy", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\u{202E}yy…" },
        // no words: the log's name
        .{ " \n ", "chat" },
    }) |x| try t.expectEqualStrings(x[1], try (Start{ .label = "chat", .by = "owner", .text = x[0] }).title(a, null));
    // a member's too
    try t.expectEqualStrings("Turn on the lamp", try (Start{ .label = "chat", .by = "member:anna", .text = "Turn on the lamp" }).title(a, null));
    // a private one says nothing of it, a helper's neither
    try t.expectEqualStrings("Private message", try (Start{ .label = "chat", .by = "owner", .private = true }).title(a, null));
    try t.expectEqualStrings("Helper 2: Look at site a", try (Start{ .label = "chat/h2", .by = "owner", .helper = true, .text = "Look at site a" }).title(a, null));
    try t.expectEqualStrings("Helper 2: Look at site a", try (Start{ .label = "task check/h2", .by = "schedule:check", .helper = true, .text = "Look at site a" }).title(a, null));
    try t.expectEqualStrings("Helper 2", try (Start{ .label = "chat/h2", .by = "owner", .helper = true, .private = true }).title(a, null));
    // a workflow's step that is called like a helper is none
    try t.expectEqualStrings("Workflow: water/h1", try (Start{ .label = "workflow 3/h1", .by = "workflow:water/h1", .text = "x" }).title(a, null));
    // a stored secret's value is masked whole, before the words are cut
    var m: masks_mod.List = .init(t.allocator, t.io);
    defer m.deinit();
    try m.add("door", "correct horse battery staple");
    try t.expectEqualStrings("The code of the door at number twelve is [secret:door]", try (Start{ .label = "chat", .by = "owner", .text = "The code of the door at number twelve is correct horse battery staple" }).title(a, &m));
    // read back from the log's lines
    const text =
        \\{"seq":1,"time":"2026-12-20T10:00:00Z","kind":"turn","rid":1,"conversation":"main","run":"chat","by":"owner","agent":"main","text":"Find \"flats\"\nunder 4000"}
        \\{"seq":2,"time":"2026-12-20T10:00:01Z","kind":"turn","rid":2,"conversation":"main","run":"chat/h1","by":"owner","agent":"helper","parent":1,"text":"Look at site a"}
        \\{"seq":3,"time":"2026-12-20T10:00:02Z","kind":"turn","rid":3,"conversation":"main","run":"chat","by":"owner","agent":"main","text":{"bytes":12}}
        \\{"seq":4,"time":"2026-12-20T10:00:03Z","kind":"turn","rid":3,"conversation":"main","run":"chat","answer":{"bytes":3},"steps":1,"ended_by":null}
    ;
    const list = try runsText(a, text, 9, .{ .fixed = 120 });
    try expectHas(list, "1  2026-12-20 12:00  “Find \"flats\"”  by owner  in main\n");
    try expectHas(list, "  Helper 1: Look at site a  by owner  in main\n");
    try expectHas(list, "  Private message  by owner  in main  1 step  answered\n");
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const got = try titled(a, text, lines.items, null);
    try expectHas(got[0], ",\"run\":\"Find \\\"flats\\\"\",\"by\":\"owner\",");
    try expectHas(got[1], ",\"run\":\"Helper 1: Look at site a\",");
    try expectHas(got[3], ",\"run\":\"Private message\",\"answer\":{\"bytes\":3},");
}

// The Log page says it in the same words: tools/test-app-pages.mjs has these
// lines too.
test "an_undos_line_says_what_was_put_back_and_what_was_not" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "\"folders\":\"notes\",\"undone\":3,\"left\":0", "Undone: 3 files in notes" },
        .{ "\"folders\":\"notes, /\",\"undone\":1,\"left\":2", "Undone: 1 file in notes, the workspace; 2 changed since, left as they are" },
        // (all a line of today has of one that put nothing back)
        .{ "\"folders\":\"notes\",\"undone\":0,\"left\":0", "Undo: nothing put back in notes" },
        .{ "\"folders\":\"notes\",\"undone\":0,\"left\":1", "Undo: nothing put back in notes; 1 changed since, left as it is" },
        .{ "\"folders\":\"\",\"undone\":0,\"left\":0", "Undo: no changes to put back" },
        // and why, where the line has it
        .{ "\"folders\":\"notes\",\"undone\":0,\"left\":0,\"already\":2,\"failed\":0,\"why\":\"\"", "Undo: nothing put back in notes; 2 undone already" },
        .{ "\"folders\":\"notes\",\"theirs\":1", "Undo: nothing put back in notes; 1 of a run undone before, left as it is" },
        .{ "\"folders\":\"notes\",\"undone\":1,\"failed\":3,\"unremoved\":1", "Undone: 1 file in notes; 2 could not be put back; 1 could not be removed" },
        .{ "\"folders\":\"notes\",\"failed\":1,\"unremoved\":1", "Undo: nothing put back in notes; 1 could not be removed" },
        .{ "\"folders\":\"notes\",\"undone\":1,\"already\":1,\"theirs\":2", "Undone: 1 file in notes; 1 undone already; 2 of a run undone before, left as they are" },
        .{ "\"folders\":\"notes\",\"undone\":2,\"left\":0,\"already\":0,\"failed\":1,\"why\":\"\"", "Undone: 2 files in notes; 1 could not be put back" },
        .{ "\"folders\":\"notes, site\",\"undone\":0,\"left\":0,\"already\":0,\"failed\":0,\"why\":\"notes: a symbolic link; site: its snapshots were pruned\"", "Undo: nothing put back in notes, site; notes: a symbolic link; site: its snapshots were pruned" },
        // what nobody changed, but harness keeps no copy of; a number that is
        // 0 is left out
        .{ "\"folders\":\"notes\",\"undone\":2,\"kept\":3", "Undone: 2 files in notes; 3 left as they are: no copy of them is kept" },
        .{ "\"folders\":\"notes\",\"undone\":2,\"links\":1", "Undone: 2 files in notes; 1 is a link now, not undone" },
        .{ "\"folders\":\"notes\",\"undone\":2,\"links\":2", "Undone: 2 files in notes; 2 are links now, not undone" },
        .{ "\"folders\":\"notes\",\"undone\":0,\"left\":2,\"kept\":1,\"failed\":1", "Undo: nothing put back in notes; 2 changed since, left as they are; 1 left as it is: no copy of it is kept; 1 could not be put back" },
    }) |x| {
        const text = try std.fmt.allocPrint(a,
            \\{{"seq":15,"kind":"turn","rid":15,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi"}}
            \\{{"seq":16,"kind":"files","event":"undo","run":15,{s}}}
        , .{x[0]});
        try expectHas((try render(a, text, 15, 0, .{})).?, try std.fmt.allocPrint(a, "\n{s}\n", .{x[1]}));
    }
}

// (the log was removed, so its numbers are given again; the snapshots of the
// old run 15 were still there)
test "an_undo_from_before_a_run_is_not_of_that_run" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"seq":6,"kind":"files","event":"undo","run":15,"folders":"notes","undone":3,"left":0}
        \\{"seq":15,"kind":"turn","rid":15,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi"}
        \\{"seq":16,"kind":"turn","rid":15,"run":"chat","answer":"Hello.","steps":1}
    ;
    try t.expect(std.mem.indexOf(u8, (try render(a, text, 15, 0, .{})).?, "Undo") == null);
    const own = try raw(a, text, 15);
    try t.expect(std.mem.startsWith(u8, own, "{\"seq\":15,"));
    try t.expectEqual(2, std.mem.count(u8, own, "\n"));
    // one from after it is
    const after = text ++ "\n{\"seq\":17,\"kind\":\"files\",\"event\":\"undo\",\"run\":15,\"folders\":\"notes\",\"undone\":1,\"left\":0}";
    try expectHas((try render(a, after, 15, 0, .{})).?, "\nUndone: 1 file in notes\n");
    try t.expectEqual(3, std.mem.count(u8, try raw(a, after, 15), "\n"));
}

test "a_command_ended_later_stands_with_the_run_that_left_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // (the first is of a run 15 from before the log was begun anew)
    const text =
        \\{"seq":6,"kind":"chat","event":"command ended","run":15,"conversation":"main"}
        \\{"seq":15,"kind":"turn","rid":15,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi"}
        \\{"seq":16,"kind":"turn","rid":16,"parent":15,"run":"chat/h1","by":"owner","agent":"main","conversation":"main","text":"look"}
        \\{"seq":17,"kind":"chat","event":"cut off","rid":15,"run":"chat","conversation":"main"}
        \\{"seq":18,"kind":"chat","event":"command ended","run":15,"conversation":"main"}
        \\{"seq":19,"kind":"chat","event":"command not ended","run":16,"conversation":"main","why":"harness was started from it"}
        \\{"seq":20,"kind":"chat","event":"command ended","run":14,"conversation":"main"}
        \\{"seq":21,"kind":"chat","event":"started","run":15,"conversation":"main"}
    ;
    const said = (try render(a, text, 15, 0, .{})).?;
    try expectHas(said, "\nCommand ended\nCommand not ended: harness was started from it\n");
    try t.expectEqual(1, std.mem.count(u8, said, "Command ended"));
    const own = try raw(a, text, 15);
    try t.expect(std.mem.startsWith(u8, own, "{\"seq\":15,"));
    try t.expectEqual(5, std.mem.count(u8, own, "\n"));
    try t.expect(std.mem.endsWith(u8, own, "\"why\":\"harness was started from it\"}\n"));
}

fn expectHas(s: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, s, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, s });
    try t.expect(std.mem.indexOf(u8, s, want) != null);
}

test "why_a_run_failed_is_in_words_in_the_lists_and_in_its_lines" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"seq":1,"kind":"turn","rid":1,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi","time":"2026-12-30T12:00:00Z"}
        \\{"seq":2,"kind":"turn","rid":1,"run":"chat","event":"failed","why":"ConnectionRefused"}
        \\{"seq":3,"kind":"turn","rid":3,"run":"chat","by":"owner","agent":"main","conversation":"main","text":"hi","time":"2026-12-30T12:01:00Z"}
        \\{"seq":4,"kind":"model","rid":3,"run":"chat","result":"Upstream"}
        \\{"seq":5,"kind":"send","rid":3,"run":"chat","event":"failed","to":"main","why":"NoSuchThing"}
        \\{"seq":6,"kind":"turn","rid":3,"run":"chat","steps":1,"ended_by":"Model call failed: Upstream no route"}
    ;
    const all = try runs(a, text);
    try t.expectEqual(2, all.len);
    for (all) |r| try t.expectEqualStrings(if (r.rid == 1) "connection refused" else "Model call failed: the provider answers with an error (no route)", r.end);
    const shown = (try render(a, text, 3, 0, .{})).?;
    for ([_][]const u8{ "Model: the provider answers with an error\n", "Not posted to main (failed): it failed (error name: NoSuchThing)\n", "Ended: Model call failed: the provider answers with an error (no route) in 1 step\n" }) |want| {
        if (std.mem.indexOf(u8, shown, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, shown });
        try t.expect(std.mem.indexOf(u8, shown, want) != null);
    }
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
    const shown = (try render(arena.allocator(), text, 1, 0, .{})).?;
    for ([_][]const u8{ "Model (local): 5 in, 2 out\n", "Model: 6 in, 1 out\n", "Model (local): the budget is used up (no credits)\n", "Model: 7 in, 3 out\n" }) |want| {
        if (std.mem.indexOf(u8, shown, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, shown });
        try t.expect(std.mem.indexOf(u8, shown, want) != null);
    }
}
