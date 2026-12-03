//! What harness learns from the owner's own decisions, by counting and
//! fixed rules; no model is trained or asked.
//!
//! 1. Repeats: each answer the owner gives to a gate question is counted
//!    by kind (the tool, what a grant for it would cover, who started the
//!    run) in `state/answers`. N same answers in a row, none the other
//!    way, make one offer: the exact lines for `rules`, written only on
//!    the owner's Yes, under `[owner]`, removable with `/learned rm N`.
//! 2. Corrections: when the owner replaces an `ask_owner` draft with
//!    their own version, a dated note of what changed, made by comparing
//!    the two texts word by word; core.zig saves it through the
//!    `remember` rules.
//! `state/learned` lists what was offered, written, declined and noted.
//! The design: docs/superpowers/specs/2026-12-03-harness-learned-preferences-design.md.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const jv = @import("jv.zig");
const util = @import("util.zig");
const gate = @import("gate.zig");

pub const Way = enum { allow, deny };

/// One answer of the owner's to a gate question.
pub const Asked = struct {
    tool: gate.Tool,
    /// A shell command's environment.
    env: []const u8 = "host",
    /// What the gate matched (`Decision.subject`).
    subject: []const u8,
    /// Who started the run.
    by: []const u8,
    way: Way,
    at: i64,
    /// The gate's own word on the question: "Allow 24 h" could be offered
    /// (never for money, setup calls, posts others read, a member's call,
    /// a call whose text varies with outside text).
    allow_day: bool,
    /// Asked because the agent wrote files, or because a post carries a
    /// file programs read as settings: no rule or grant lifts those.
    forced: bool = false,
};

pub const default_repeats: u32 = 5;
pub const min_repeats: u32 = 3;
const max_subject = 300;
const max_kinds = 400;

/// The tools whose repeats are ever offered as a rule.
pub fn learnable(tool: gate.Tool) bool {
    return switch (tool) {
        .shell, .fetch, .browse, .download, .web, .mcp, .read_file, .write_file => true,
        else => false,
    };
}

/// What "the same call" is for `q`: the tool (a shell command's
/// environment with it) and what a rule for it would name. Null: this
/// answer is not counted and nothing is offered for it.
pub fn kindOf(a: Allocator, q: Asked) ?[]const u8 {
    if (!std.mem.eql(u8, q.by, "owner")) return null;
    if (!learnable(q.tool) or !q.allow_day or q.forced or q.tool.setup(q.subject)) return null;
    const s = q.subject;
    if (s.len == 0) return null;
    const what: []const u8 = switch (q.tool) {
        // scheme and host: a rule for an address names both
        .fetch, .browse, .download => blk: {
            const at = std.mem.indexOf(u8, s, "://") orelse return null;
            const rest = s[at + 3 ..];
            const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
            if (host.len == 0 or std.mem.indexOfScalar(u8, host, '@') != null) return null;
            break :blk s[0 .. at + 3 + host.len];
        },
        .mcp => gate.grantKey(.mcp, s),
        else => s,
    };
    // what the rule would name: nothing a pattern reads as a wildcard, no
    // second line, nothing a rules file reads as a section or a comment
    if (what.len == 0 or what.len > max_subject or what[0] == '[' or what[0] == '#') return null;
    for (what) |ch| if (ch == '*' or ch == '?' or ch < 0x20 or ch == 0x7f) return null;
    if (q.tool == .shell and !std.mem.eql(u8, q.env, "host")) return std.fmt.allocPrint(a, "shell@{s} {s}", .{ q.env, what }) catch null;
    return std.fmt.allocPrint(a, "{s} {s}", .{ @tagName(q.tool), what }) catch null;
}

/// The rules line for a kind ("shell git status", "fetch https://x.example",
/// "mcp github/list_issues"): `allow fetch https://x.example/*`.
pub fn ruleLine(a: Allocator, way: Way, kind: []const u8) ![]const u8 {
    const sp = std.mem.indexOfScalar(u8, kind, ' ') orelse return error.BadKind;
    const tool = kind[0..sp];
    const what = kind[sp + 1 ..];
    const eql = std.mem.eql;
    const tail: []const u8 = if (eql(u8, tool, "fetch") or eql(u8, tool, "browse") or eql(u8, tool, "download")) "/*" else if (eql(u8, tool, "mcp")) " *" else "";
    return std.fmt.allocPrint(a, "{s} {s} {s}{s}", .{ @tagName(way), tool, what, tail });
}

/// A kind as the owner reads it in the offer.
fn kindWords(a: Allocator, kind: []const u8) ![]const u8 {
    const sp = std.mem.indexOfScalar(u8, kind, ' ') orelse return kind;
    const tool = kind[0..sp];
    const what = kind[sp + 1 ..];
    const eql = std.mem.eql;
    if (eql(u8, tool, "fetch") or eql(u8, tool, "browse") or eql(u8, tool, "download")) return std.fmt.allocPrint(a, "{s}: any address at {s}", .{ tool, what });
    if (eql(u8, tool, "mcp")) return std.fmt.allocPrint(a, "mcp: {s}, whatever its input", .{what});
    return std.fmt.allocPrint(a, "{s}: {s}", .{ tool, what });
}

pub fn dayText(a: Allocator, at: i64, utc_offset: i32) ![]const u8 {
    const c = util.civil(@divFloor(at + @as(i64, utc_offset) * 60, 86400));
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(c.y)), c.m, c.d });
}

// ---- the record: state/learned ----

pub const What = enum { rule, note };
pub const Status = enum { offered, written, declined, removed };

pub const Entry = struct {
    id: u32,
    what: What,
    status: Status,
    at: i64,
    way: Way = .allow,
    /// A rule's kind and its line; a note's text.
    kind: []const u8 = "",
    line: []const u8 = "",
    count: u32 = 0,
    /// The inbox item of the offer.
    item: u64 = 0,
    /// A note's id in memory.
    memory: []const u8 = "",
};

/// A kind's count: `n` answers `way` in a row.
pub const Count = struct { kind: []const u8, way: Way, n: u32, last: i64 };

/// The lines an accepted offer adds to `rules`.
pub fn block(a: Allocator, e: Entry, utc_offset: i32) ![]const u8 {
    return std.fmt.allocPrint(a, "# learned {d}: {s}, from {d} answers; /learned rm {d} removes it\n[owner]\n{s}\n[all]\n", .{ e.id, try dayText(a, e.at, utc_offset), e.count, e.id, e.line });
}

/// `rules_text` with `lines` at its end.
pub fn withBlock(a: Allocator, rules_text: []const u8, lines: []const u8) ![]const u8 {
    const base = std.mem.trimEnd(u8, rules_text, "\r\n");
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ base, if (base.len > 0) "\n\n" else "", lines });
}

/// `rules_text` without entry `e`'s block, exactly as it was written
/// (CRLF too); null: it is not there as written.
pub fn withoutBlock(a: Allocator, rules_text: []const u8, e: Entry) !?[]const u8 {
    const head = try std.fmt.allocPrint(a, "# learned {d}: ", .{e.id});
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, rules_text, from, head)) |at| : (from = at + 1) {
        if (at > 0 and rules_text[at - 1] != '\n') continue;
        var rest = rules_text[at..];
        var end = at;
        var ok = true;
        for ([_][]const u8{ "", "[owner]", e.line, "[all]" }, 0..) |want, i| {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const got = std.mem.trimEnd(u8, rest[0..nl], "\r");
            if (i > 0 and !std.mem.eql(u8, got, want)) ok = false;
            end += @min(nl + 1, rest.len);
            rest = rest[@min(nl + 1, rest.len)..];
        }
        if (!ok) continue;
        // the empty line put before it goes too
        var start = at;
        if (start >= 2 and rules_text[start - 1] == '\n' and rules_text[start - 2] == '\n') start -= 1;
        return try std.mem.concat(a, u8, &.{ rules_text[0..start], rules_text[end..] });
    }
    return null;
}

fn js(o: *std.ArrayList(u8), a: Allocator, key: []const u8, s: []const u8) !void {
    try o.print(a, "\"{s}\":", .{key});
    try util.jsonString(o, a, s);
}

fn sOf(v: ?jv.Value, key: []const u8) []const u8 {
    return jv.str(jv.get(v, key)) orelse "";
}

fn uOf(comptime T: type, v: ?jv.Value, key: []const u8) T {
    const n = jv.int(jv.get(v, key)) orelse return 0;
    return if (n < 0 or n > std.math.maxInt(T)) 0 else @intCast(n);
}

pub const Offer = struct {
    id: u32,
    /// The question for the owner, the exact lines in it.
    text: []const u8,
    yes: []const u8,
};

pub const Store = struct {
    io: Io,
    /// `state/answers` and `state/learned`.
    answers: []const u8,
    learned: []const u8,
    mutex: Io.Mutex = .init,

    pub fn init(io: Io, answers: []const u8, learned_path: []const u8) Store {
        return .{ .io = io, .answers = answers, .learned = learned_path };
    }

    fn counts(s: *Store, a: Allocator) []Count {
        var out: std.ArrayList(Count) = .empty;
        const bytes = Io.Dir.cwd().readFileAlloc(s.io, s.answers, a, .limited(4 << 20)) catch return out.items;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |l| {
            const v = jv.parse(a, l) orelse continue;
            const kind = sOf(v, "kind");
            if (kind.len == 0) continue;
            out.append(a, .{ .kind = kind, .way = std.meta.stringToEnum(Way, sOf(v, "way")) orelse continue, .n = uOf(u32, v, "n"), .last = jv.int(jv.get(v, "last")) orelse 0 }) catch break;
        }
        return out.items;
    }

    fn saveCounts(s: *Store, a: Allocator, list: []const Count) !void {
        var o: std.ArrayList(u8) = .empty;
        for (list) |c| {
            try o.append(a, '{');
            try js(&o, a, "kind", c.kind);
            try o.print(a, ",\"way\":\"{s}\",\"n\":{d},\"last\":{d}}}\n", .{ @tagName(c.way), c.n, c.last });
        }
        try util.writeReplace(s.io, s.answers, o.items);
    }

    fn entriesLocked(s: *Store, a: Allocator) []Entry {
        var out: std.ArrayList(Entry) = .empty;
        const bytes = Io.Dir.cwd().readFileAlloc(s.io, s.learned, a, .limited(4 << 20)) catch return out.items;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |l| {
            const v = jv.parse(a, l) orelse continue;
            const id = uOf(u32, v, "id");
            if (id == 0) continue;
            out.append(a, .{
                .id = id,
                .what = std.meta.stringToEnum(What, sOf(v, "what")) orelse continue,
                .status = std.meta.stringToEnum(Status, sOf(v, "status")) orelse continue,
                .at = jv.int(jv.get(v, "at")) orelse 0,
                .way = std.meta.stringToEnum(Way, sOf(v, "way")) orelse .allow,
                .kind = sOf(v, "kind"),
                .line = sOf(v, "line"),
                .count = uOf(u32, v, "count"),
                .item = uOf(u64, v, "item"),
                .memory = sOf(v, "memory"),
            }) catch break;
        }
        return out.items;
    }

    fn saveEntries(s: *Store, a: Allocator, list: []const Entry) !void {
        var o: std.ArrayList(u8) = .empty;
        for (list) |e| {
            try o.print(a, "{{\"id\":{d},\"what\":\"{s}\",\"status\":\"{s}\",\"at\":{d},\"way\":\"{s}\",\"count\":{d},\"item\":{d},", .{ e.id, @tagName(e.what), @tagName(e.status), e.at, @tagName(e.way), e.count, e.item });
            try js(&o, a, "kind", e.kind);
            try o.append(a, ',');
            try js(&o, a, "line", e.line);
            try o.append(a, ',');
            try js(&o, a, "memory", e.memory);
            try o.appendSlice(a, "}\n");
        }
        try util.writeReplace(s.io, s.learned, o.items);
    }

    pub fn entries(s: *Store, a: Allocator) []Entry {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.entriesLocked(a);
    }

    pub fn find(s: *Store, a: Allocator, id: u32) ?Entry {
        for (s.entries(a)) |e| if (e.id == id) return e;
        return null;
    }

    /// Entry `e` in place of the one with its id, or added (id 0: the
    /// next number). Returns its id.
    pub fn put(s: *Store, a: Allocator, e_in: Entry) !u32 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.putLocked(a, e_in);
    }

    fn putLocked(s: *Store, a: Allocator, e_in: Entry) !u32 {
        var e = e_in;
        const list = s.entriesLocked(a);
        var top: u32 = 0;
        for (list) |*x| {
            top = @max(top, x.id);
            if (e.id != 0 and x.id == e.id) {
                x.* = e;
                try s.saveEntries(a, list);
                return e.id;
            }
        }
        e.id = top + 1;
        try s.saveEntries(a, try std.mem.concat(a, Entry, &.{ list, &.{e} }));
        return e.id;
    }

    /// Counts the owner's answer `q`. At the `repeats`-th same answer in a
    /// row, for a kind and way never offered before, the offer (kept as
    /// `offered`). Null: nothing to offer.
    pub fn answered(s: *Store, a: Allocator, q: Asked, repeats_in: u32, utc_offset: i32) ?Offer {
        const kind = kindOf(a, q) orelse return null;
        const repeats = @max(repeats_in, min_repeats);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var list: std.ArrayList(Count) = .empty;
        list.appendSlice(a, s.counts(a)) catch return null;
        var n: u32 = 1;
        var found = false;
        for (list.items) |*c| if (std.mem.eql(u8, c.kind, kind)) {
            // one the other way starts the count again
            c.n = if (c.way == q.way) c.n + 1 else 1;
            c.way = q.way;
            c.last = q.at;
            n = c.n;
            found = true;
        };
        if (!found) {
            // the oldest kind makes room
            if (list.items.len >= max_kinds) {
                var oldest: usize = 0;
                for (list.items, 0..) |c, i| if (c.last < list.items[oldest].last) {
                    oldest = i;
                };
                _ = list.orderedRemove(oldest);
            }
            list.append(a, .{ .kind = kind, .way = q.way, .n = 1, .last = q.at }) catch return null;
        }
        s.saveCounts(a, list.items) catch return null;
        if (n < repeats) return null;
        // offered once for a kind and way, whatever came of it; never
        // while the other way is written for it
        for (s.entriesLocked(a)) |e| {
            if (e.what != .rule or !std.mem.eql(u8, e.kind, kind)) continue;
            if (e.status == .removed) continue;
            if (e.way == q.way or e.status == .written or e.status == .offered) return null;
        }
        var e: Entry = .{ .id = 0, .what = .rule, .status = .offered, .at = q.at, .way = q.way, .kind = kind, .line = ruleLine(a, q.way, kind) catch return null, .count = n };
        e.id = s.putLocked(a, e) catch return null;
        const text = std.fmt.allocPrint(a, "You have {s} this {d} times in a row, in runs you start:\n{s}\nAlways {s} it? harness would add these lines to rules:\n{s}Nothing is written unless you say so; /learned rm {d} takes it out again.", .{
            if (q.way == .allow) "allowed" else "denied",
            n,
            kindWords(a, kind) catch return null,
            @tagName(q.way),
            block(a, e, utc_offset) catch return null,
            e.id,
        }) catch return null;
        return .{ .id = e.id, .text = text, .yes = if (q.way == .allow) "Always allow" else "Always deny" };
    }

    /// Forgets kind `kind`'s count (its rule was removed, or a No was).
    pub fn forgetCount(s: *Store, a: Allocator, kind: []const u8) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var kept: std.ArrayList(Count) = .empty;
        for (s.counts(a)) |c| if (!std.mem.eql(u8, c.kind, kind)) kept.append(a, c) catch return;
        s.saveCounts(a, kept.items) catch {};
    }

    /// Notes made on the owner's day of `now`.
    pub fn notesOn(s: *Store, a: Allocator, now: i64, utc_offset: i32) usize {
        const day = @divFloor(now + @as(i64, utc_offset) * 60, 86400);
        var n: usize = 0;
        for (s.entries(a)) |e| if (e.what == .note and @divFloor(e.at + @as(i64, utc_offset) * 60, 86400) == day) {
            n += 1;
        };
        return n;
    }

    /// `/learned`: what was learned and when, then what is being counted.
    pub fn listing(s: *Store, a: Allocator, utc_offset: i32, repeats: u32, on: bool) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var o: std.ArrayList(u8) = .empty;
        const list = s.entriesLocked(a);
        if (list.len == 0) try o.appendSlice(a, "Nothing learned yet.\n");
        for (list) |e| {
            const day = try dayText(a, e.at, utc_offset);
            switch (e.what) {
                .rule => switch (e.status) {
                    .written => try o.print(a, "{d}. {s}: a rule in rules, from {d} answers: {s}\n", .{ e.id, day, e.count, e.line }),
                    .offered => try o.print(a, "{d}. {s}: offered, waiting for you: {s}\n", .{ e.id, day, e.line }),
                    .declined => try o.print(a, "{d}. {s}: offered, you said no (not offered again): {s}\n", .{ e.id, day, e.line }),
                    .removed => try o.print(a, "{d}. {s}: removed: {s}\n", .{ e.id, day, e.line }),
                },
                .note => if (e.status == .removed)
                    try o.print(a, "{d}. {s}: removed: a note in memory\n", .{ e.id, day })
                else
                    try o.print(a, "{d}. {s}: a note in memory ({s}): {s}\n", .{ e.id, day, e.memory, e.line }),
            }
        }
        const cs = s.counts(a);
        if (cs.len > 0) try o.appendSlice(a, "Counted now (your answers in a row):\n");
        for (cs) |c| try o.print(a, "- {s}: {s} {d} of {d}\n", .{ c.kind, if (c.way == .allow) "allowed" else "denied", @min(c.n, @max(repeats, min_repeats)), @max(repeats, min_repeats) });
        try o.print(a, "This is counting of your own answers by fixed rules, not a trained model. Offers are {s} (/learned {s}). /learned rm N removes one.", .{ if (on) "on" else "off", if (on) "off" else "on" });
        return o.items;
    }
};

// ---- corrections ----

fn quoted(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    const c = util.cut(std.mem.trim(u8, s, " \t\r\n"), max);
    const out = try a.dupe(u8, c);
    for (out) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    return std.fmt.allocPrint(a, "\"{s}{s}\"", .{ out, if (c.len < std.mem.trim(u8, s, " \t\r\n").len) "…" else "" });
}

/// The note for a draft the owner replaced with `version`: what the two
/// texts do not share, word by word, from the start and from the end.
/// Null: nothing changed.
pub fn correction(a: Allocator, question: []const u8, draft: []const u8, version: []const u8, day: []const u8) !?[]const u8 {
    var dw: std.ArrayList([]const u8) = .empty;
    var vw: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, draft, " \t\r\n");
    while (it.next()) |w| try dw.append(a, w);
    it = std.mem.tokenizeAny(u8, version, " \t\r\n");
    while (it.next()) |w| try vw.append(a, w);
    const d = dw.items;
    const v = vw.items;
    if (v.len == 0) return null;
    var pre: usize = 0;
    while (pre < d.len and pre < v.len and std.mem.eql(u8, d[pre], v[pre])) pre += 1;
    if (pre == d.len and pre == v.len) return null;
    var suf: usize = 0;
    while (suf < d.len - pre and suf < v.len - pre and std.mem.eql(u8, d[d.len - 1 - suf], v[v.len - 1 - suf])) suf += 1;
    const about = try quoted(a, question, 60);
    if (pre == 0 and suf == 0) return try std.fmt.allocPrint(a, "Corrected a draft on {s} ({s}): the draft was replaced with: {s}.", .{ day, about, try quoted(a, version, 120) });
    const was = try std.mem.join(a, " ", d[pre .. d.len - suf]);
    const now = try std.mem.join(a, " ", v[pre .. v.len - suf]);
    if (was.len == 0) return try std.fmt.allocPrint(a, "Corrected a draft on {s} ({s}): added {s}.", .{ day, about, try quoted(a, now, 80) });
    if (now.len == 0) return try std.fmt.allocPrint(a, "Corrected a draft on {s} ({s}): took out {s}.", .{ day, about, try quoted(a, was, 80) });
    return try std.fmt.allocPrint(a, "Corrected a draft on {s} ({s}): {s} became {s}.", .{ day, about, try quoted(a, was, 80), try quoted(a, now, 80) });
}

// ---- tests ----

const t = std.testing;
const rules = @import("rules.zig");

const TestStore = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    store: Store,
    now: i64,

    fn init(b: *TestStore) !void {
        b.tmp = t.tmpDir(.{});
        b.arena = .init(t.allocator);
        const a = b.arena.allocator();
        const dir = try b.tmp.dir.realPathFileAlloc(t.io, ".", a);
        b.store = .init(t.io, try std.fs.path.join(a, &.{ dir, "answers" }), try std.fs.path.join(a, &.{ dir, "learned" }));
        b.now = util.daysFromCivil(2026, 12, 3) * 86400 + 10 * 3600;
    }

    fn deinit(b: *TestStore) void {
        b.arena.deinit();
        b.tmp.cleanup();
    }

    fn say(b: *TestStore, tool: gate.Tool, subject: []const u8, way: Way) ?Offer {
        b.now += 60;
        return b.store.answered(b.arena.allocator(), .{ .tool = tool, .subject = subject, .by = "owner", .way = way, .at = b.now, .allow_day = true }, 5, 0);
    }
};

test "five_same_answers_in_a_row_make_one_offer" {
    var b: TestStore = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    for (0..4) |_| try t.expect(b.say(.shell, "git status", .allow) == null);
    // another command is another kind
    try t.expect(b.say(.shell, "git push", .allow) == null);
    const o = b.say(.shell, "git status", .allow).?;
    try t.expectEqualStrings("You have allowed this 5 times in a row, in runs you start:\nshell: git status\nAlways allow it? harness would add these lines to rules:\n# learned 1: 2026-12-03, from 5 answers; /learned rm 1 removes it\n[owner]\nallow shell git status\n[all]\nNothing is written unless you say so; /learned rm 1 takes it out again.", o.text);
    try t.expectEqualStrings("Always allow", o.yes);
    // offered once: a sixth and a tenth answer offer nothing
    for (0..5) |_| try t.expect(b.say(.shell, "git status", .allow) == null);
    try t.expectEqual(Status.offered, b.store.find(a, 1).?.status);
    try t.expectEqual(@as(u32, 5), b.store.find(a, 1).?.count);
}

test "an_answer_the_other_way_starts_the_count_again" {
    var b: TestStore = undefined;
    try b.init();
    defer b.deinit();
    for (0..4) |_| try t.expect(b.say(.shell, "make deploy", .allow) == null);
    try t.expect(b.say(.shell, "make deploy", .deny) == null);
    for (0..4) |_| try t.expect(b.say(.shell, "make deploy", .allow) == null);
    try t.expect(b.say(.shell, "make deploy", .allow) != null);
    // five denies in a row offer a deny line
    for (0..4) |_| try t.expect(b.say(.fetch, "https://ads.example/x?y=1", .deny) == null);
    const o = b.say(.fetch, "https://ads.example/other", .deny).?;
    try t.expectEqualStrings("Always deny", o.yes);
    try t.expect(std.mem.indexOf(u8, o.text, "You have denied this 5 times in a row, in runs you start:\nfetch: any address at https://ads.example\n") != null);
    try t.expect(std.mem.indexOf(u8, o.text, "[owner]\ndeny fetch https://ads.example/*\n[all]\n") != null);
}

test "what_no_rule_may_lift_is_never_counted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Asked = .{ .tool = .shell, .subject = "git status", .by = "owner", .way = .allow, .at = 1, .allow_day = true };
    try t.expectEqualStrings("shell git status", kindOf(a, base).?);
    // money, setup calls, and the rest the gate asks every time
    for ([_]gate.Tool{ .money, .agent_save, .app_save, .env_save, .trigger, .workflow, .send, .remember, .login, .skill_save, .people, .job, .errand, .ask_owner, .delegate }) |tool| {
        var q = base;
        q.tool = tool;
        q.subject = "add x";
        try t.expect(kindOf(a, q) == null);
    }
    // the gate said no day's grant could be offered
    var q = base;
    q.allow_day = false;
    try t.expect(kindOf(a, q) == null);
    // asked because the agent wrote files
    q = base;
    q.forced = true;
    try t.expect(kindOf(a, q) == null);
    // not the owner's own run
    for ([_][]const u8{ "member:anna", "room:kitchen", "schedule:morning", "trigger:x", "workflow:w/s", "client:c", "app:a", "harness:reorder", "" }) |by| {
        q = base;
        q.by = by;
        try t.expect(kindOf(a, q) == null);
    }
    // a subject a pattern would read as a wildcard, or as another line
    for ([_][]const u8{ "rm -rf *", "ls ?", "echo a\nallow shell *", "", "[owner]", "# x" }) |s| {
        q = base;
        q.subject = s;
        try t.expect(kindOf(a, q) == null);
    }
    q = base;
    q.tool = .fetch;
    q.subject = "https://user@evil.example/";
    try t.expect(kindOf(a, q) == null);
    // kinds as the gate's grants see them
    q.subject = "https://news.example:8443/a/b?c=1";
    try t.expectEqualStrings("fetch https://news.example:8443", kindOf(a, q).?);
    q.tool = .mcp;
    q.subject = "github/list_issues {\"repo\":\"x\"}";
    try t.expectEqualStrings("mcp github/list_issues", kindOf(a, q).?);
    q.tool = .shell;
    q.env = "box";
    q.subject = "make test";
    try t.expectEqualStrings("shell@box make test", kindOf(a, q).?);
}

test "every_offered_line_reads_as_a_rule" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { kind: []const u8, line: []const u8 }{
        .{ .kind = "shell git status", .line = "allow shell git status" },
        .{ .kind = "shell@box make test", .line = "allow shell@box make test" },
        .{ .kind = "fetch https://news.example", .line = "allow fetch https://news.example/*" },
        .{ .kind = "web shop.example", .line = "allow web shop.example" },
        .{ .kind = "mcp github/list_issues", .line = "allow mcp github/list_issues *" },
        .{ .kind = "write_file .env", .line = "allow write_file .env" },
    }) |x| {
        const line = try ruleLine(a, .allow, x.kind);
        try t.expectEqualStrings(x.line, line);
        const e: Entry = .{ .id = 7, .what = .rule, .status = .offered, .at = 0, .kind = x.kind, .line = line, .count = 5 };
        const parsed = try rules.parse(a, try withBlock(a, "deny shell rm -rf /\n", try block(a, e, 0)));
        try t.expectEqual(2, parsed.len);
        try t.expectEqualStrings("owner", parsed[1].section.?);
        _ = try rules.parse(a, try block(a, .{ .id = 7, .what = .rule, .status = .offered, .at = 0, .way = .deny, .kind = x.kind, .line = try ruleLine(a, .deny, x.kind), .count = 5 }, 0));
    }
}

test "a_rule_block_is_added_and_taken_out_exactly" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entry = .{ .id = 3, .what = .rule, .status = .written, .at = util.daysFromCivil(2026, 12, 3) * 86400, .kind = "shell git status", .line = "allow shell git status", .count = 5 };
    const before = "deny shell rm -rf *\n\n[schedule:morning]\nallow fetch https://a.example/*\n";
    const with = try withBlock(a, before, try block(a, e, 0));
    try t.expectEqualStrings("deny shell rm -rf *\n\n[schedule:morning]\nallow fetch https://a.example/*\n\n# learned 3: 2026-12-03, from 5 answers; /learned rm 3 removes it\n[owner]\nallow shell git status\n[all]\n", with);
    try t.expectEqualStrings(before, (try withoutBlock(a, with, e)).?);
    // lines the owner added after it stay, and stay shared
    const more = try std.fmt.allocPrint(a, "{s}allow shell ls\n", .{with});
    try t.expectEqualStrings("deny shell rm -rf *\n\n[schedule:morning]\nallow fetch https://a.example/*\nallow shell ls\n", (try withoutBlock(a, more, e)).?);
    // a block changed by hand is not touched
    const edited = try std.mem.replaceOwned(u8, a, with, "allow shell git status", "allow shell git *");
    try t.expect(try withoutBlock(a, edited, e) == null);
    try t.expect(try withoutBlock(a, before, e) == null);
    // into an empty file, and out again
    const alone = try withBlock(a, "", try block(a, e, 0));
    try t.expectEqualStrings("", (try withoutBlock(a, alone, e)).?);
}

test "a_no_is_kept_and_a_removed_rule_may_be_offered_again" {
    var b: TestStore = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    for (0..4) |_| _ = b.say(.shell, "git status", .allow);
    const o = b.say(.shell, "git status", .allow).?;
    var e = b.store.find(a, o.id).?;
    e.status = .declined;
    _ = try b.store.put(a, e);
    for (0..7) |_| try t.expect(b.say(.shell, "git status", .allow) == null);
    // the other way is its own offer
    for (0..4) |_| try t.expect(b.say(.shell, "git status", .deny) == null);
    try t.expect(b.say(.shell, "git status", .deny) != null);
    // removed, and its count forgotten: five more offer it again
    e.status = .removed;
    _ = try b.store.put(a, e);
    var d = b.store.find(a, 2).?;
    d.status = .removed;
    _ = try b.store.put(a, d);
    b.store.forgetCount(a, "shell git status");
    for (0..4) |_| try t.expect(b.say(.shell, "git status", .allow) == null);
    try t.expectEqual(@as(u32, 3), b.say(.shell, "git status", .allow).?.id);
    const text = try b.store.listing(a, 0, 5, true);
    try t.expect(std.mem.indexOf(u8, text, "1. 2026-12-03: removed: allow shell git status\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "3. 2026-12-03: offered, waiting for you: allow shell git status\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "- shell git status: allowed 5 of 5\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "not a trained model") != null);
}

test "a_correction_is_noted_by_comparing_words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Corrected a draft on 2026-12-03 (\"Send this reply to Anna?\"): \"6.\" became \"7, and bring the keys.\".", (try correction(a, "Send this reply to Anna?", "Hi Anna, see you at 6.", "Hi Anna, see you at 7, and bring the keys.", "2026-12-03")).?);
    try t.expectEqualStrings("Corrected a draft on 2026-12-03 (\"Put it in the diary?\"): \"10:00,\" became \"11:30,\".", (try correction(a, "Put it in the diary?", "Dentist, Tuesday 10:00, 30 minutes", "Dentist, Tuesday 11:30, 30 minutes", "2026-12-03")).?);
    try t.expectEqualStrings("Corrected a draft on 2026-12-03 (\"The list?\"): took out \"beer,\".", (try correction(a, "The list?", "milk, beer, eggs", "milk, eggs", "2026-12-03")).?);
    try t.expectEqualStrings("Corrected a draft on 2026-12-03 (\"The list?\"): added \"oat\".", (try correction(a, "The list?", "milk, eggs", "oat milk, eggs", "2026-12-03")).?);
    try t.expectEqualStrings("Corrected a draft on 2026-12-03 (\"Reply?\"): the draft was replaced with: \"No. I will ring her myself\".", (try correction(a, "Reply?", "Dear Ms Nowak, thank you for your message.", "No. I will ring her myself", "2026-12-03")).?);
    // the same words, spaced another way: nothing changed
    try t.expect(try correction(a, "Reply?", "see you  at 6", "see you at 6\n", "2026-12-03") == null);
    try t.expect(try correction(a, "Reply?", "see you at 6", "  ", "2026-12-03") == null);
    // long sides are cut, a line break in them is a space
    const long: [200]u8 = @splat('x');
    const got = (try correction(a, "Reply?", "a b c", "a " ++ long ++ "\nq c", "2026-12-03")).?;
    try t.expect(got.len < 260);
    try t.expect(std.mem.indexOfScalar(u8, got, '\n') == null);
}
