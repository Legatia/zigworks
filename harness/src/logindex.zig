//! Long memory, part two: the log's word index, which `history` ranks by
//! (BM25, a run as one text). A plain file next to the log, `LOG.index`:
//! a first line naming the log by a hash of its first line, then one line
//! for each log line with words (the run's id, where the line is, when,
//! what it is, its conversation, its words and how often each comes up),
//! and after each batch `@ N`, how far the log is read. A search first
//! reads the log from there to its end; a log whose first line changed, or
//! that is shorter than the index says, is read again from the start. So
//! the file can always be deleted: the log is the only source of truth.
//!
//! What is indexed is what `history` searches: the owner's messages, the
//! agent's answers and posts, tool calls and their results (the first 2
//! KB, what the log keeps), never what `history` itself answered. A
//! private run's lines hold sizes and hashes, no words, so nothing of it
//! is indexed. Each line keeps its conversation, and a search keeps to
//! the conversations its run may see, as the log's own search does.
const std = @import("std");
const util = @import("util.zig");
const recall = @import("recall.zig");
const history = @import("history.zig");
const Io = std.Io;

const head_prefix = "harness log index 1 ";
/// How much of the log is read at a time.
const block_size = 1 << 20;

/// One process's searches bring the index up to date one at a time.
var lock: Io.Mutex = .init;

pub fn indexPath(a: std.mem.Allocator, log_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}.index", .{log_path});
}

/// A hash of the log's first line (of the first 4 KB when it is longer).
fn firstLineHash(io: Io, f: Io.File, len: u64) !u64 {
    var buf: [4096]u8 = undefined;
    const got = try f.readPositionalAll(io, buf[0..@intCast(@min(len, buf.len))], 0);
    const w = buf[0..got];
    const end = if (std.mem.indexOfScalar(u8, w, '\n')) |k| k + 1 else w.len;
    return std.hash.Wyhash.hash(0, w[0..end]);
}

/// How far the log is indexed: the last `@ N` line's N.
fn lastMark(text: []const u8) u64 {
    const at = std.mem.lastIndexOf(u8, text, "\n@ ") orelse return 0;
    const rest = text[at + 3 ..];
    const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return 0;
    return std.fmt.parseInt(u64, rest[0..nl], 10) catch 0;
}

/// A JSON string's raw value as text (escapes undone; a control
/// character or a broken escape is a space).
fn unescape(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    const out = try a.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '\\' or i + 1 >= raw.len) {
            out[n] = raw[i];
            n += 1;
            i += 1;
            continue;
        }
        const e = raw[i + 1];
        i += 2;
        switch (e) {
            'n', 'r', 't', 'b', 'f' => {
                out[n] = ' ';
                n += 1;
            },
            'u' => {
                var cp: u21 = ' ';
                const hi = if (i + 4 <= raw.len) std.fmt.parseInt(u16, raw[i .. i + 4], 16) catch null else null;
                if (hi) |h| {
                    i += 4;
                    cp = h;
                    if (h >= 0xD800 and h < 0xDC00 and i + 6 <= raw.len and raw[i] == '\\' and raw[i + 1] == 'u') {
                        const lo = std.fmt.parseInt(u16, raw[i + 2 .. i + 6], 16) catch 0;
                        if (lo >= 0xDC00 and lo < 0xE000) {
                            cp = 0x10000 + ((@as(u21, h) - 0xD800) << 10) + (lo - 0xDC00);
                            i += 6;
                        }
                    }
                    if (cp >= 0xD800 and cp < 0xE000) cp = ' ';
                }
                var enc: [4]u8 = undefined;
                const l = std.unicode.utf8Encode(cp, &enc) catch blk: {
                    enc[0] = ' ';
                    break :blk 1;
                };
                @memcpy(out[n..][0..l], enc[0..l]);
                n += l;
            },
            else => {
                out[n] = e;
                n += 1;
            },
        }
    }
    return out[0..n];
}

/// The index line of the log line at `off`, appended to `out`; nothing
/// for a line no run's search reads.
fn entry(scratch: std.mem.Allocator, a: std.mem.Allocator, out: *std.ArrayList(u8), off: u64, line: []const u8) !void {
    const eql = std.mem.eql;
    var w: history.Walker = .{ .line = line };
    var seq: ?u64 = null;
    var rid: ?u64 = null;
    var conv: []const u8 = "";
    var kind: []const u8 = "";
    var tool: []const u8 = "";
    var event: []const u8 = "";
    var time: []const u8 = "";
    var run = false;
    var said: [2][]const u8 = undefined;
    var n_said: usize = 0;
    var answer = false;
    while (w.next()) |f| {
        const name = f.name;
        if (eql(u8, name, "seq")) {
            seq = history.leadingInt(f.raw);
        } else if (eql(u8, name, "time")) {
            time = f.raw;
        } else if (eql(u8, name, "kind")) {
            kind = f.raw;
        } else if (eql(u8, name, "rid")) {
            rid = history.leadingInt(f.raw);
        } else if (eql(u8, name, "conversation")) {
            conv = f.raw;
        } else if (eql(u8, name, "run")) {
            run = true;
        } else if (eql(u8, name, "tool")) {
            tool = f.raw;
        } else if (eql(u8, name, "event")) {
            event = f.raw;
        } else if (f.string and n_said < said.len and (eql(u8, name, "text") or eql(u8, name, "answer") or eql(u8, name, "arg") or eql(u8, name, "output"))) {
            said[n_said] = f.raw;
            n_said += 1;
            if (eql(u8, name, "answer")) answer = true;
        }
    }
    const r = rid orelse return;
    if (!run) return;
    const first = seq == r;
    // as the log's own search reads them
    const counts = if (eql(u8, kind, "turn"))
        true
    else if (eql(u8, kind, "send"))
        !eql(u8, event, "refused") and !eql(u8, event, "silent")
    else if (eql(u8, kind, "tool"))
        !eql(u8, tool, "history")
    else
        false;
    var c: recall.Counter = .{ .a = scratch };
    if (counts) for (said[0..n_said]) |x| try c.add(try unescape(scratch, x));
    if (c.total == 0 and !first) return;
    const k: u8 = if (first) 'f' else if (eql(u8, kind, "turn")) (if (answer) @as(u8, 'a') else 't') else if (eql(u8, kind, "send")) 's' else 'c';
    const time_s = util.parseIso(time) orelse 0;
    try out.print(a, "{d}\t{d}\t{d}\t{d}\t{c}\t", .{ r, off, line.len, time_s, k });
    for (conv) |ch| try out.append(a, if (ch == '\t' or ch == '\n') ' ' else std.ascii.toLower(ch));
    try out.print(a, "\t{d}\t", .{c.total});
    // written by hand: millions of these when a long log is read first
    var it = c.map.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, e.key_ptr.*);
        try out.append(a, ':');
        var nb: [10]u8 = undefined;
        var v = e.value_ptr.*;
        var j: usize = nb.len;
        while (true) {
            j -= 1;
            nb[j] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        try out.appendSlice(a, nb[j..]);
    }
    try out.append(a, '\n');
}

/// Indexes the log's whole lines from `from` up to `to` into `out`;
/// returns where the next read starts (after the last whole line).
fn indexRange(a: std.mem.Allocator, io: Io, f: Io.File, from: u64, to: u64, out: *std.ArrayList(u8)) !u64 {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const buf = try a.alloc(u8, block_size);
    var off = from;
    // inside a line longer than a block (not one harness writes): passed over
    var skip_from: ?u64 = null;
    while (off < to) {
        const n: usize = @intCast(@min(to - off, buf.len));
        const got = try f.readPositionalAll(io, buf[0..n], off);
        if (got == 0) break;
        const chunk = buf[0..got];
        const last_nl = std.mem.lastIndexOfScalar(u8, chunk, '\n') orelse {
            if (off + got >= to) break;
            if (skip_from == null) skip_from = off;
            off += got;
            continue;
        };
        var i: usize = 0;
        if (skip_from != null) {
            i = std.mem.indexOfScalar(u8, chunk, '\n').? + 1;
            skip_from = null;
        }
        while (i <= last_nl) {
            const e = std.mem.indexOfScalarPos(u8, chunk, i, '\n').?;
            if (e > i) try entry(scratch.allocator(), a, out, off + i, chunk[i..e]);
            _ = scratch.reset(.retain_capacity);
            i = e + 1;
        }
        off += last_nl + 1;
    }
    return skip_from orelse off;
}

/// The index's text, brought up to the log's end first (and written).
fn synced(a: std.mem.Allocator, io: Io, log_path: []const u8) ![]const u8 {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var f = try Io.Dir.cwd().openFile(io, log_path, .{});
    defer f.close(io);
    const len = try f.length(io);
    const ipath = try indexPath(a, log_path);
    const want = try std.fmt.allocPrint(a, "{s}{x:0>16}\n", .{ head_prefix, try firstLineHash(io, f, len) });
    var text: []const u8 = Io.Dir.cwd().readFileAlloc(io, ipath, a, .limited(1 << 30)) catch "";
    var covered: u64 = 0;
    var fresh = !std.mem.startsWith(u8, text, want);
    if (!fresh) {
        covered = lastMark(text);
        if (covered > len) fresh = true;
    }
    if (fresh) {
        text = want;
        covered = 0;
    }
    if (covered >= len) return text;
    var add: std.ArrayList(u8) = .empty;
    // a write cut off before its end: the next line starts on its own
    if (text[text.len - 1] != '\n') try add.append(a, '\n');
    const upto = try indexRange(a, io, f, covered, len, &add);
    if (upto == covered) return text;
    try add.print(a, "@ {d}\n", .{upto});
    const all = try std.mem.concat(a, u8, &.{ text, add.items });
    // a file that can't be written is made again next time
    if (fresh) util.writeReplace(io, ipath, all) catch {} else appendTo(io, ipath, add.items) catch {};
    return all;
}

fn appendTo(io: Io, path: []const u8, data: []const u8) !void {
    var fl = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = util.private_file });
    defer fl.close(io);
    try fl.writePositionalAll(io, data, try fl.length(io));
}

const Line = struct { off: u64, len: u32, kind: u8, hit: bool };

const Run = struct {
    rid: u64,
    start: i64 = std.math.maxInt(i64),
    first: ?history.LineRef = null,
    total: u64 = 0,
    tf: []u32,
    lines: std.ArrayList(Line) = .empty,
    score: f64 = 0,
};

/// Whether every phrase is in what the run's lines say (as the log has
/// it: JSON-escaped, compared in lower case).
fn hasPhrases(a: std.mem.Allocator, io: Io, f: Io.File, run: *const Run, phrases: []const []const u8) !bool {
    const found = try a.alloc(bool, phrases.len);
    @memset(found, false);
    var refs: std.ArrayList(history.LineRef) = .empty;
    if (run.first) |r| try refs.append(a, r);
    for (run.lines.items) |l| if (l.kind != 'f') try refs.append(a, .{ .off = l.off, .len = l.len });
    for (refs.items) |ref| {
        const buf = try a.alloc(u8, ref.len);
        const line = buf[0..try f.readPositionalAll(io, buf, ref.off)];
        var w: history.Walker = .{ .line = line };
        while (w.next()) |fd| {
            if (!fd.string) continue;
            if (!(std.mem.eql(u8, fd.name, "text") or std.mem.eql(u8, fd.name, "answer") or std.mem.eql(u8, fd.name, "arg") or std.mem.eql(u8, fd.name, "output"))) continue;
            const low = try std.ascii.allocLowerString(a, fd.raw);
            for (phrases, 0..) |p, i| if (!found[i] and std.mem.indexOf(u8, low, p) != null) {
                found[i] = true;
            };
        }
    }
    for (found) |x| if (!x) return false;
    return true;
}

/// The runs in `scope` that have the words of `q`, most relevant first
/// (BM25 over each run's words; among equals the newer first), with every
/// phrase of `q` as written; at most `q.max`, `more` when there are
/// others. Null when `q` has no words the index knows (only short or
/// common ones).
pub fn search(a: std.mem.Allocator, io: Io, log_path: []const u8, scope: history.Scope, q: history.Query) !?history.Found {
    var words: std.ArrayList([]const u8) = .empty;
    var phrases: std.ArrayList([]const u8) = .empty;
    for (q.terms) |tm| {
        if (tm.phrase) try phrases.append(a, tm.scan);
        for (try recall.queryWords(a, tm.text)) |w| {
            const known = for (words.items) |o| {
                if (std.mem.eql(u8, o, w)) break true;
            } else false;
            if (!known and words.items.len < recall.max_query) try words.append(a, w);
        }
    }
    if (words.items.len == 0) return null;
    const qw = words.items;
    const text = try synced(a, io, log_path);
    const own = try std.ascii.allocLowerString(a, scope.conversation);
    const only = if (q.conversation) |c| try std.ascii.allocLowerString(a, c) else null;
    var runs: std.AutoArrayHashMapUnmanaged(u64, Run) = .empty;
    var max_off: ?u64 = null;
    var lines = std.mem.splitScalar(u8, text[(std.mem.indexOfScalar(u8, text, '\n') orelse text.len - 1) + 1 ..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '@') continue;
        var fs = std.mem.splitScalar(u8, line, '\t');
        const rid = std.fmt.parseInt(u64, fs.next() orelse continue, 10) catch continue;
        const off = std.fmt.parseInt(u64, fs.next() orelse continue, 10) catch continue;
        const len = std.fmt.parseInt(u32, fs.next() orelse continue, 10) catch continue;
        const time_s = std.fmt.parseInt(i64, fs.next() orelse continue, 10) catch continue;
        const kind_s = fs.next() orelse continue;
        const conv = fs.next() orelse continue;
        const total = std.fmt.parseInt(u32, fs.next() orelse continue, 10) catch continue;
        const ws = fs.rest();
        if (kind_s.len != 1) continue;
        // written twice (two processes at once): the first counts
        if (max_off) |m| if (off <= m) continue;
        max_off = off;
        if (!scope.all and !std.mem.eql(u8, conv, own)) continue;
        if (only) |o| if (!std.mem.eql(u8, conv, o)) continue;
        const gop = try runs.getOrPut(a, rid);
        if (!gop.found_existing) {
            const tf = try a.alloc(u32, qw.len);
            @memset(tf, 0);
            gop.value_ptr.* = .{ .rid = rid, .tf = tf };
        }
        const run = gop.value_ptr;
        run.total += total;
        var hit = false;
        var it = std.mem.tokenizeScalar(u8, ws, ' ');
        while (it.next()) |p| {
            const colon = std.mem.lastIndexOfScalar(u8, p, ':') orelse continue;
            const w = p[0..colon];
            for (qw, 0..) |x, j| if (recall.matches(w, x)) {
                run.tf[j] += std.fmt.parseInt(u32, p[colon + 1 ..], 10) catch 1;
                hit = true;
            };
        }
        if (kind_s[0] == 'f') {
            run.first = .{ .off = off, .len = len };
            run.start = time_s;
        } else if (run.first == null) run.start = @min(run.start, time_s);
        try run.lines.append(a, .{ .off = off, .len = len, .kind = kind_s[0], .hit = hit });
    }
    const all = runs.values();
    if (all.len == 0) return .{ .hits = &.{}, .ranked = true, .skip = q.skip };
    var sum: u64 = 0;
    for (all) |r| sum += r.total;
    const avg = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(all.len));
    const idfs = try a.alloc(f64, qw.len);
    for (idfs, 0..) |*x, j| {
        var df: usize = 0;
        for (all) |r| if (r.tf[j] > 0) {
            df += 1;
        };
        x.* = recall.idf(all.len, df);
    }
    var scored: std.ArrayList(*Run) = .empty;
    for (all) |*r| {
        if (r.first == null) continue;
        if (q.before_s) |bs| if (r.start >= bs) continue;
        for (r.tf, idfs) |tf, w| if (tf > 0) {
            r.score += recall.termScore(w, tf, @intCast(@min(r.total, std.math.maxInt(u32))), avg);
        };
        if (r.score > 0) try scored.append(a, r);
    }
    std.mem.sort(*Run, scored.items, {}, struct {
        fn lt(_: void, x: *Run, y: *Run) bool {
            if (x.score != y.score) return x.score > y.score;
            if (x.start != y.start) return x.start > y.start;
            return x.rid > y.rid;
        }
    }.lt);
    var f: ?Io.File = null;
    defer if (f) |fl| fl.close(io);
    if (phrases.items.len > 0) f = try Io.Dir.cwd().openFile(io, log_path, .{});
    var hits: std.ArrayList(history.Hit) = .empty;
    var more = false;
    // those shown before (`skip`) passed over, counted as they were
    var passed: usize = 0;
    for (scored.items) |r| {
        if (f) |fl| if (!try hasPhrases(a, io, fl, r, phrases.items)) continue;
        if (passed < q.skip) {
            passed += 1;
            continue;
        }
        if (hits.items.len == q.max) {
            more = true;
            break;
        }
        // its posts and its answer, and the tool calls with a word in them, newest first
        var shown: std.ArrayList(history.LineRef) = .empty;
        var i = r.lines.items.len;
        while (i > 0) {
            i -= 1;
            const l = r.lines.items[i];
            if (l.kind == 's' or l.kind == 'a' or (l.kind == 'c' and l.hit)) try shown.append(a, .{ .off = l.off, .len = l.len });
        }
        try hits.append(a, .{ .rid = r.rid, .first = r.first.?, .lines = shown.items });
    }
    return .{ .hits = hits.items, .more = more, .ranked = true, .skip = q.skip };
}

const t = std.testing;

test "log_index_follows_the_log_and_is_made_again_when_it_is_deleted" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    const flats = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", "Find flats in Zürich");
    try l.post("2026-11-02T09:00:09Z", flats, "main", "Three flats match; one has a balcony.");
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true, .conversation = "main" };
    const q: history.Query = .{ .terms = try history.parseTerms(a, "balcony") };
    try t.expectEqual(flats, (try search(a, t.io, path, all, q)).?.hits[0].rid);
    const ipath = try indexPath(a, path);
    const first = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    try t.expect(std.mem.startsWith(u8, first, head_prefix));
    // the run's first line: its words in any order
    const at = std.mem.indexOf(u8, first, "\tf\tmain\t3\t").?;
    const line = first[at..][0..std.mem.indexOfScalar(u8, first[at..], '\n').?];
    for ([_][]const u8{ "find:1", "flat:1", "zürich:1" }) |w| try t.expect(std.mem.indexOf(u8, line, w) != null);
    try t.expect(std.mem.endsWith(u8, first, try std.fmt.allocPrint(a, "@ {d}\n", .{l.out.items.len})));
    // the log grows: only the new lines are read, added at the end
    const kayak = try l.start("2026-11-03T09:00:00Z", "main", "chat", "owner", "a kayak with a balcony?");
    _ = try l.save(&tmp);
    const found = (try search(a, t.io, path, all, q)).?;
    try t.expectEqual(2, found.hits.len);
    const second = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    try t.expect(std.mem.startsWith(u8, second, first));
    try t.expectEqual(kayak, (try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "kayak") })).?.hits[0].rid);
    // deleted: made again from the log, the same
    try Io.Dir.cwd().deleteFile(t.io, ipath);
    try t.expectEqual(2, (try search(a, t.io, path, all, q)).?.hits.len);
    const again = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    try t.expectEqual(std.mem.count(u8, second, "\tf\t"), std.mem.count(u8, again, "\tf\t"));
    // another log in its place (its first line differs): read from the start
    var l2: history.Lines = .{ .a = a };
    _ = try l2.start("2026-12-01T09:00:00Z", "main", "chat", "owner", "only a canoe now");
    _ = try l2.save(&tmp);
    try t.expectEqual(0, (try search(a, t.io, path, all, q)).?.hits.len);
    try t.expectEqual(1, (try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "canoe") })).?.hits.len);
    // nothing but short or common words: the index can't say
    try t.expect((try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "the a") })) == null);
}

test "log_index_ranks_runs_and_keeps_to_the_scope" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    // an old run all about the kayak, then newer ones that name it once among much else
    const old = try l.start("2026-10-01T09:00:00Z", "main", "chat", "owner", "Plan the kayak trip: kayak rental, kayak racks, paddles");
    try l.post("2026-10-01T09:00:09Z", old, "main", "The kayak rental opens at 8.");
    var newer: [5]u64 = undefined;
    for (&newer, 0..) |*r, i| {
        r.* = try l.start(try std.fmt.allocPrint(a, "2026-11-{d:0>2}T09:00:00Z", .{i + 1}), "main", "chat", "owner", "Groceries: milk, bread, apples, cheese, rice, beans, coffee, tea, and a kayak magnet");
    }
    // a conversation of a schedule, and a private run
    const family = try l.start("2026-11-20T09:00:00Z", "family", "task digest", "schedule:digest", "Post the kayak photos for the family");
    l.seq += 1;
    try l.out.print(a, "{{\"seq\":{d},\"time\":\"2026-11-21T09:00:00Z\",\"kind\":\"turn\",\"rid\":{d},\"conversation\":\"diary\",\"run\":\"chat\",\"by\":\"owner\",\"agent\":\"main\",\"text\":{{\"bytes\":21,\"hmac\":\"{s}\"}}", .{ l.seq, l.seq, "abababababababababababababababababababababababababababababababab" });
    try l.close();
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true, .conversation = "main" };
    const found = (try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "kayak rental") })).?;
    try t.expect(found.ranked);
    // the relevant old run first, though five are newer
    try t.expectEqual(old, found.hits[0].rid);
    try t.expectEqual(7, found.hits.len);
    try t.expectEqual(newer[4], found.hits[2].rid);
    // a run that may see only its own conversation
    const fam = (try search(a, t.io, path, .{ .all = false, .conversation = "family" }, .{ .terms = try history.parseTerms(a, "kayak") })).?;
    try t.expectEqual(1, fam.hits.len);
    try t.expectEqual(family, fam.hits[0].rid);
    // a conversation asked for, and before
    var q: history.Query = .{ .terms = try history.parseTerms(a, "kayak"), .conversation = "family" };
    try t.expectEqual(family, (try search(a, t.io, path, all, q)).?.hits[0].rid);
    q = .{ .terms = try history.parseTerms(a, "kayak"), .before_s = util.parseIso("2026-11-01T00:00:00Z").?, .max = 3 };
    const before = (try search(a, t.io, path, all, q)).?;
    try t.expectEqual(1, before.hits.len);
    try t.expectEqual(old, before.hits[0].rid);
    // at most max, and more said
    q = .{ .terms = try history.parseTerms(a, "kayak"), .max = 3 };
    const three = (try search(a, t.io, path, all, q)).?;
    try t.expectEqual(3, three.hits.len);
    try t.expect(three.more);
    // a phrase must be there as written
    const phrase = (try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "\"kayak racks\" rental") })).?;
    try t.expectEqual(1, phrase.hits.len);
    try t.expectEqual(old, phrase.hits[0].rid);
    // the private run's words are in no index
    const index = try Io.Dir.cwd().readFileAlloc(t.io, try indexPath(a, path), a, .unlimited);
    try t.expect(std.mem.indexOf(u8, index, "abab") == null);
    try t.expect(std.mem.indexOf(u8, index, "\tdiary\t0\t\n") != null);
}

test "log_index_reads_escapes_and_polish" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("plain", try unescape(a, "plain"));
    try t.expectEqualStrings("a \"b\" c d", try unescape(a, "a \\\"b\\\" c\\nd"));
    try t.expectEqualStrings("Łódź 😀", try unescape(a, "\\u0141\\u00f3d\\u017a \\ud83d\\ude00"));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var l: history.Lines = .{ .a = a };
    const r = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", "Spotkanie w Łodzi w piątek");
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    try t.expectEqual(r, (try search(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "ŁODZI piątek") })).?.hits[0].rid);
}
