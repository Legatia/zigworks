//! Jobs: delegated tasks that outlive the turn that started them
//! (`delegate` with `later`). Each is a folder `state/jobs/N/` with
//! `state` (JSON, rewritten whole before anything acts on a change) and
//! `journal` (a line per event). `state/jobs/next` holds the next number.
//!
//! The states are the ones agents use between them (A2A's, as Epeaky's
//! tasks have them): submitted, working, input-required, completed,
//! failed, canceled; the last three are final. A job that could not be
//! taken (A2A's rejected) has failed, its why said. Each start of a
//! job is an attempt with its own number, so a word from an attempt that
//! is no longer the job's is not taken.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const wstate = @import("wstate.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Status = enum {
    submitted,
    working,
    @"input-required",
    completed,
    failed,
    canceled,

    /// Over for good: nothing changes a job in one of these.
    pub fn final(s: Status) bool {
        return switch (s) {
            .completed, .failed, .canceled => true,
            .submitted, .working, .@"input-required" => false,
        };
    }
};

pub const State = struct {
    n: u32,
    status: Status = .submitted,
    /// How many times it was started; a result names the attempt it is of.
    attempt: u32 = 0,
    /// The task's words, whole.
    task: []const u8 = "",
    /// The definition that does it.
    agent: []const u8 = "helper",
    /// The tools the task passed on (narrows its definition's); null: all.
    tools: ?[]const []const u8 = null,
    strong: bool = false,
    /// What started the run that delegated it (`owner`, ...).
    by: []const u8 = "owner",
    /// The definition that delegated it.
    from: []const u8 = "main",
    /// The conversation its answer goes back to.
    conversation: []const u8 = "main",
    /// That conversation was private when the job was given.
    private: bool = false,
    /// The run that delegated it, as the log numbers it (0: none).
    parent: u64 = 0,
    /// Its own latest run in the log (0: it never started).
    rid: u64 = 0,
    created: i64 = 0,
    updated: i64 = 0,
    ended: i64 = 0,
    answer: []const u8 = "",
    /// Why it failed (could not be taken, too) or ended early.
    why: []const u8 = "",
    steps: u32 = 0,
    /// The outside text its task was written after, and what it read itself.
    outside: []const []const u8 = &.{},
    /// Its end was handed to its conversation.
    told: bool = false,
    /// A worker's session it ran in (the worker's own id for it), so a
    /// later word can go on there; "": none.
    session: []const u8 = "",
    /// It goes on in `session` with its task as the next words (a `tell`
    /// after another job ended), without the definition's instructions again.
    follow: bool = false,
    /// The race it is one of: the number of the race's first job (0: none).
    /// A race is one task given to several definitions, to be compared.
    race: u32 = 0,
    /// What a worker's attempt left in its copy: how many files and bytes,
    /// the copy ("ENV/NAME") while it is kept, and what its environment's
    /// check said ("passed", "failed"; "": none ran).
    changed: u32 = 0,
    changed_bytes: u64 = 0,
    copy: []const u8 = "",
    check: []const u8 = "",
    /// A worker's count of its own work, in words ("calls 3, tokens 1200").
    usage: []const u8 = "",
};

pub fn stateJson(a: Allocator, s: State) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"v\":1,\"n\":{d},\"status\":\"{s}\",\"attempt\":{d}", .{ s.n, @tagName(s.status), s.attempt });
    inline for (.{ "task", "agent", "by", "from", "conversation", "answer", "why", "session", "copy", "check", "usage" }) |f| {
        try out.print(a, ",\"{s}\":", .{f});
        try util.jsonString(&out, a, @field(s, f));
    }
    if (s.tools) |list| {
        try out.appendSlice(a, ",\"tools\":");
        try strings(&out, a, list);
    }
    try out.print(a, ",\"strong\":{},\"private\":{},\"parent\":{d},\"rid\":{d},\"created\":{d},\"updated\":{d},\"ended\":{d},\"steps\":{d},\"told\":{},\"follow\":{},\"race\":{d},\"changed\":{d},\"changed_bytes\":{d},\"outside\":", .{ s.strong, s.private, s.parent, s.rid, s.created, s.updated, s.ended, s.steps, s.told, s.follow, s.race, s.changed, s.changed_bytes });
    try strings(&out, a, s.outside);
    try out.appendSlice(a, "}\n");
    return out.items;
}

fn strings(out: *std.ArrayList(u8), a: Allocator, list: []const []const u8) !void {
    try out.append(a, '[');
    for (list, 0..) |x, i| {
        if (i > 0) try out.append(a, ',');
        try util.jsonString(out, a, x);
    }
    try out.append(a, ']');
}

fn stringsOf(a: Allocator, v: ?jv.Value) !?[]const []const u8 {
    const list = jv.arr(v) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |x| try out.append(a, jv.str(x) orelse continue);
    return out.items;
}

fn nonNegative(v: ?jv.Value) i64 {
    return @max(0, jv.int(v) orelse 0);
}

/// A job's state from its file's text; null when it does not read.
pub fn parseState(a: Allocator, text: []const u8) ?State {
    const v = jv.parse(a, text) orelse return null;
    if (v != .object) return null;
    const n = jv.int(jv.get(v, "n")) orelse return null;
    if (n <= 0 or n > std.math.maxInt(u32)) return null;
    var s: State = .{ .n = @intCast(n) };
    const status = jv.str(jv.get(v, "status")) orelse "";
    // a job of before that was not taken has failed
    s.status = if (std.mem.eql(u8, status, "rejected")) .failed else std.meta.stringToEnum(Status, status) orelse return null;
    s.attempt = @intCast(@min(nonNegative(jv.get(v, "attempt")), std.math.maxInt(u32)));
    s.task = jv.str(jv.get(v, "task")) orelse return null;
    s.agent = jv.str(jv.get(v, "agent")) orelse "helper";
    s.by = jv.str(jv.get(v, "by")) orelse "owner";
    s.from = jv.str(jv.get(v, "from")) orelse "main";
    s.conversation = jv.str(jv.get(v, "conversation")) orelse "main";
    s.answer = jv.str(jv.get(v, "answer")) orelse "";
    s.why = jv.str(jv.get(v, "why")) orelse "";
    s.tools = stringsOf(a, jv.get(v, "tools")) catch return null;
    s.strong = jv.boolean(jv.get(v, "strong")) orelse false;
    s.private = jv.boolean(jv.get(v, "private")) orelse false;
    s.parent = @intCast(nonNegative(jv.get(v, "parent")));
    s.rid = @intCast(nonNegative(jv.get(v, "rid")));
    s.created = nonNegative(jv.get(v, "created"));
    s.updated = nonNegative(jv.get(v, "updated"));
    s.ended = nonNegative(jv.get(v, "ended"));
    s.steps = @intCast(@min(nonNegative(jv.get(v, "steps")), std.math.maxInt(u32)));
    s.told = jv.boolean(jv.get(v, "told")) orelse false;
    s.session = jv.str(jv.get(v, "session")) orelse "";
    s.follow = jv.boolean(jv.get(v, "follow")) orelse false;
    s.race = @intCast(@min(nonNegative(jv.get(v, "race")), std.math.maxInt(u32)));
    s.changed = @intCast(@min(nonNegative(jv.get(v, "changed")), std.math.maxInt(u32)));
    s.changed_bytes = @intCast(nonNegative(jv.get(v, "changed_bytes")));
    s.copy = jv.str(jv.get(v, "copy")) orelse "";
    s.check = jv.str(jv.get(v, "check")) orelse "";
    s.usage = jv.str(jv.get(v, "usage")) orelse "";
    s.outside = (stringsOf(a, jv.get(v, "outside")) catch return null) orelse &.{};
    return s;
}

/// The tools a job may be started again with unasked after harness
/// stopped under it: they only read.
const reading = [_][]const u8{ "search", "fetch", "browse", "read_file", "recall", "skill", "history" };

/// Whether a job that names these tools only reads. One that names none
/// (its definition's own tools) is not known to.
pub fn onlyReads(tools: ?[]const []const u8) bool {
    const list = tools orelse return false;
    for (list) |x| {
        for (reading) |r| {
            if (std.mem.eql(u8, x, r)) break;
        } else return false;
    }
    return true;
}

/// `state/jobs`.
pub const Dir = struct {
    io: Io,
    path: []const u8,

    fn base(d: Dir) wstate.Dir {
        return .{ .io = d.io, .path = d.path };
    }

    /// The next job's number, written down before the job's folder is made.
    pub fn nextNumber(d: Dir, a: Allocator) !u32 {
        return d.base().nextNumber(a);
    }

    /// The jobs' numbers there, lowest first.
    pub fn numbers(d: Dir, a: Allocator) ![]u32 {
        return d.base().numbers(a);
    }

    fn folder(d: Dir, a: Allocator, n: u32) !wstate.Instance {
        return d.base().instance(a, n);
    }

    fn stateFile(d: Dir, a: Allocator, n: u32) ![]const u8 {
        return std.fs.path.join(a, &.{ d.path, try std.fmt.allocPrint(a, "{d}", .{n}), "state" });
    }

    pub fn load(d: Dir, a: Allocator, n: u32) !State {
        const text = try Io.Dir.cwd().readFileAlloc(d.io, try d.stateFile(a, n), a, .limited(8 << 20));
        return parseState(a, text) orelse error.BadState;
    }

    /// Writes the job's state whole (a crash leaves the old file or the new one).
    pub fn save(d: Dir, a: Allocator, s: State) !void {
        const f = try d.folder(a, s.n);
        try Io.Dir.cwd().createDirPath(d.io, f.path);
        try util.writeReplace(d.io, try d.stateFile(a, s.n), try stateJson(a, s));
    }

    /// Adds a line to the job's journal: what happened, in which attempt,
    /// and up to 2 KB of words.
    pub fn journal(d: Dir, a: Allocator, n: u32, at: i64, attempt: u32, event: []const u8, text: []const u8) !void {
        const f = try d.folder(a, n);
        try f.journal(a, .{ .at = at, .try_n = attempt, .event = event, .text = util.cut(text, wstate.journal_text_max) });
    }

    /// The journal's last `max` bytes, whole lines.
    pub fn readJournal(d: Dir, a: Allocator, n: u32, max: usize) ![]const u8 {
        const f = try d.folder(a, n);
        return f.readJournal(a, max);
    }

    pub fn remove(d: Dir, a: Allocator, n: u32) void {
        const f = d.folder(a, n) catch return;
        f.remove();
    }
};

const t = std.testing;

test "a_jobs_state_is_written_and_read_back_whole" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: State = .{
        .n = 12,
        .status = .@"input-required",
        .attempt = 2,
        .task = "Compare \"a\" and b\nline two",
        .agent = "researcher",
        .tools = &.{ "search", "fetch" },
        .strong = true,
        .by = "owner",
        .from = "main",
        .conversation = "work",
        .private = true,
        .parent = 41,
        .rid = 44,
        .created = 100,
        .updated = 200,
        .ended = 0,
        .answer = "",
        .why = "which one?",
        .steps = 3,
        .outside = &.{"page example.com"},
        .told = false,
        .session = "sess-9",
        .follow = true,
    };
    const back = parseState(a, try stateJson(a, s)).?;
    try t.expectEqualStrings("sess-9", back.session);
    try t.expect(back.follow);
    try t.expectEqual(s.n, back.n);
    try t.expectEqual(Status.@"input-required", back.status);
    try t.expectEqual(@as(u32, 2), back.attempt);
    try t.expectEqualStrings(s.task, back.task);
    try t.expectEqualStrings("researcher", back.agent);
    try t.expectEqual(@as(usize, 2), back.tools.?.len);
    try t.expectEqualStrings("fetch", back.tools.?[1]);
    try t.expect(back.strong and back.private and !back.told);
    try t.expectEqualStrings("work", back.conversation);
    try t.expectEqual(@as(u64, 41), back.parent);
    try t.expectEqual(@as(u64, 44), back.rid);
    try t.expectEqualStrings("which one?", back.why);
    try t.expectEqualStrings("page example.com", back.outside[0]);
    // no tools named: the definition's own
    var plain = s;
    plain.tools = null;
    try t.expect(parseState(a, try stateJson(a, plain)).?.tools == null);
    // not a job's state
    try t.expect(parseState(a, "{\"n\":0,\"status\":\"working\",\"task\":\"x\"}") == null);
    try t.expect(parseState(a, "{\"n\":1,\"status\":\"sleeping\",\"task\":\"x\"}") == null);
    try t.expect(parseState(a, "nonsense") == null);
}

test "the_last_three_states_are_final" {
    try t.expect(!Status.submitted.final() and !Status.working.final() and !Status.@"input-required".final());
    try t.expect(Status.completed.final() and Status.failed.final() and Status.canceled.final());
    // a job of before that was not taken reads as failed
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(Status.failed, parseState(arena.allocator(), "{\"n\":3,\"status\":\"rejected\",\"task\":\"x\"}").?.status);
}

test "a_job_only_reads_when_every_tool_it_names_does" {
    try t.expect(onlyReads(&.{ "search", "fetch", "read_file" }));
    try t.expect(!onlyReads(&.{ "search", "shell" }));
    try t.expect(!onlyReads(&.{"github/create_issue"}));
    try t.expect(!onlyReads(null));
    try t.expect(onlyReads(&.{}));
}

test "jobs_are_numbered_kept_and_removed_on_disk" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const d: Dir = .{ .io = io, .path = try std.fs.path.join(a, &.{ root, "jobs" }) };
    const one = try d.nextNumber(a);
    try d.save(a, .{ .n = one, .task = "first" });
    const two = try d.nextNumber(a);
    try d.save(a, .{ .n = two, .task = "second", .status = .working, .attempt = 1 });
    try t.expectEqual(@as(u32, 1), one);
    try t.expectEqual(@as(u32, 2), two);
    try d.journal(a, two, 5, 1, "start", "");
    try d.journal(a, two, 9, 1, "completed", "done");
    const got = try d.load(a, two);
    try t.expectEqual(Status.working, got.status);
    try t.expectEqualStrings("second", got.task);
    const lines = try d.readJournal(a, two, 4096);
    try t.expect(std.mem.indexOf(u8, lines, "\"event\":\"start\"") != null);
    try t.expect(std.mem.indexOf(u8, lines, "\"completed\"") != null);
    try t.expectEqual(@as(usize, 2), (try d.numbers(a)).len);
    d.remove(a, one);
    try t.expectEqual(@as(usize, 1), (try d.numbers(a)).len);
    // a number is never given twice, also after its job is gone
    try t.expectEqual(@as(u32, 3), try d.nextNumber(a));
    try t.expectError(error.FileNotFound, d.load(a, one));
}
