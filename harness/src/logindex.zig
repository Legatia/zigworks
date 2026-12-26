//! Long memory, part two: the log's word index, which `history` ranks by
//! (BM25, a run as one text). A plain file next to the log, `LOG.index`:
//! a first line naming the log by a hash of its first line, then one line
//! for each log line with words (the run's id, where the line is, when,
//! what it is, its conversation, its words and how often each comes up),
//! and after each batch `@ N`, how far the log is read. A search first
//! reads the log from there to its end; a log whose first line changed, or
//! that is shorter than the index says, is read again from the start. So
//! the file can always be deleted: the log is the only source of truth.
//! A write cut off counts up to its last whole `@ N` line. One process
//! writes it at a time (a lock on `LOG.index.lock`; one that can't get it
//! reads and adds in memory only). Past `max_index` bytes it is made
//! again from the log's newest part (a first `@ N` line says where it
//! starts), so it stays within about that size.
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

// 2: runs of letters written without spaces are their pairs of letters
const head_prefix = "harness log index 3 ";
/// How much of the log is read at a time.
const block_size = 1 << 20;

/// One process's searches bring the index up to date one at a time.
var lock: Io.Mutex = .init;

pub fn indexPath(a: std.mem.Allocator, log_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}.index", .{log_path});
}

/// The file whose lock a process holds while it writes the index.
pub fn lockPath(a: std.mem.Allocator, log_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}.index.lock", .{log_path});
}

/// A hash of the log's first line (of the first 4 KB when it is longer).
fn firstLineHash(io: Io, f: Io.File, len: u64) !u64 {
    var buf: [4096]u8 = undefined;
    const got = try f.readPositionalAll(io, buf[0..@intCast(@min(len, buf.len))], 0);
    const w = buf[0..got];
    const end = if (std.mem.indexOfScalar(u8, w, '\n')) |k| k + 1 else w.len;
    return std.hash.Wyhash.hash(0, w[0..end]);
}

/// How far the log is indexed: the last `@ N` line's N (0: none).
fn lastMark(text: []const u8) u64 {
    const at = std.mem.lastIndexOf(u8, text, "\n@ ") orelse return 0;
    const rest = text[at + 3 ..];
    const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return 0;
    return std.fmt.parseInt(u64, rest[0..nl], 10) catch 0;
}

/// The index up to the end of its last whole `@ N` line: what a write cut
/// off after it (a batch without its mark, a mark without its line end)
/// left is not counted. Null: no whole mark.
fn wholeMarks(text: []const u8) ?[]const u8 {
    var end = text.len;
    while (std.mem.lastIndexOf(u8, text[0..end], "\n@ ")) |at| {
        const rest = text[at + 3 ..];
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            if (std.fmt.parseInt(u64, rest[0..nl], 10)) |_| return text[0 .. at + 3 + nl + 1] else |_| {}
        }
        end = at;
    }
    return null;
}

/// Where in the log the index begins: a first `@ N` right after the
/// first line (an index of the log's newest part), else 0.
fn firstMark(text: []const u8) u64 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return 0;
    const rest = text[nl + 1 ..];
    if (!std.mem.startsWith(u8, rest, "@ ")) return 0;
    const e = std.mem.indexOfScalar(u8, rest, '\n') orelse return 0;
    return std.fmt.parseInt(u64, rest[2..e], 10) catch 0;
}

/// Where the first whole line at or after `off` starts.
fn lineStart(io: Io, f: Io.File, off: u64, len: u64) !u64 {
    if (off == 0) return 0;
    var buf: [64 * 1024]u8 = undefined;
    var at = off - 1;
    while (at < len) {
        const got = try f.readPositionalAll(io, buf[0..@intCast(@min(buf.len, len - at))], at);
        if (got == 0) break;
        if (std.mem.indexOfScalar(u8, buf[0..got], '\n')) |k| return at + k + 1;
        at += got;
    }
    return len;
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

/// The lock across processes (`harness run` and `harness log search`
/// both index): held, null when another holds it for longer than a
/// moment (the index is then read and brought up to date in memory only).
fn takeLock(a: std.mem.Allocator, io: Io, log_path: []const u8) ?Io.File {
    const path = lockPath(a, log_path) catch return null;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        return Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = util.private_file }) catch |e| switch (e) {
            error.WouldBlock => {
                if (tries >= 10) return null;
                io.sleep(.fromMilliseconds(20), .awake) catch {};
                continue;
            },
            else => return null,
        };
    }
}

/// The index's text, brought up to the log's end first (and written
/// when this process holds the lock). Past `cap` bytes it is made again
/// from the log's newest part, about half `cap` of index.
fn synced(a: std.mem.Allocator, io: Io, log_path: []const u8, cap: u64) ![]const u8 {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var f = try Io.Dir.cwd().openFile(io, log_path, .{});
    defer f.close(io);
    const len = try f.length(io);
    const ipath = try indexPath(a, log_path);
    const held = takeLock(a, io, log_path);
    defer if (held) |h| h.close(io);
    const want = try std.fmt.allocPrint(a, "{s}{x:0>16}\n", .{ head_prefix, try firstLineHash(io, f, len) });
    // a file past its cap is not read: made again
    const size: u64 = if (Io.Dir.cwd().statFile(io, ipath, .{})) |st| st.size else |_| 0;
    var text: []const u8 = if (size > cap) "" else Io.Dir.cwd().readFileAlloc(io, ipath, a, .limited(@intCast(cap + 1))) catch "";
    var covered: u64 = 0;
    // a write cut off: from its last whole mark, written again whole
    var rewrite = false;
    var fresh = !std.mem.startsWith(u8, text, want);
    if (!fresh) {
        if (wholeMarks(text)) |w| {
            rewrite = w.len != text.len;
            text = w;
            covered = lastMark(text);
            if (covered > len) fresh = true;
        } else fresh = true;
    }
    if (fresh) {
        // a log far past the cap: its newest part (about a byte of index
        // a byte of log, at most)
        const from = if (len > cap) try lineStart(io, f, len - cap, len) else 0;
        text = if (from > 0) try std.fmt.allocPrint(a, "{s}@ {d}\n", .{ want, from }) else want;
        covered = from;
    }
    var add: std.ArrayList(u8) = .empty;
    const upto = if (covered < len) try indexRange(a, io, f, covered, len, &add) else covered;
    if (upto > covered) try add.print(a, "@ {d}\n", .{upto});
    var all = try std.mem.concat(a, u8, &.{ text, add.items });
    if (all.len > cap) {
        // past the cap: the newest part, by how much index a byte of log made
        const indexed = upto -| firstMark(all);
        const window: u64 = @max(1, @as(u64, @intFromFloat(@as(f64, @floatFromInt(indexed)) * @as(f64, @floatFromInt(cap / 2)) / @as(f64, @floatFromInt(all.len)))));
        const from = try lineStart(io, f, len -| window, len);
        add.clearRetainingCapacity();
        try add.print(a, "{s}@ {d}\n", .{ want, from });
        const to = try indexRange(a, io, f, from, len, &add);
        if (to > from) try add.print(a, "@ {d}\n", .{to});
        all = add.items;
        fresh = true;
    }
    if (all.len == text.len and !rewrite and !fresh) return all;
    // a file that can't be written is made again next time
    if (held != null) {
        if (fresh or rewrite) util.writeReplace(io, ipath, all) catch {} else appendTo(io, ipath, add.items) catch {};
    }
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
    return searchCapped(a, io, log_path, scope, q, max_index);
}

/// The most bytes the index is let grow to.
pub const max_index: u64 = 512 << 20;

/// `search`, with an index of at most about `cap` bytes.
fn searchCapped(a: std.mem.Allocator, io: Io, log_path: []const u8, scope: history.Scope, q: history.Query, cap: u64) !?history.Found {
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
    const text = try synced(a, io, log_path, cap);
    const own = try std.ascii.allocLowerString(a, scope.conversation);
    const only = if (q.conversation) |c| try std.ascii.allocLowerString(a, c) else null;
    var runs: std.AutoArrayHashMapUnmanaged(u64, Run) = .empty;
    var max_off: ?u64 = null;
    // an index of the log's newest part: the time of its first line
    const partial = firstMark(text) > 0;
    var from_s: ?i64 = null;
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
        if (partial and time_s > 0) from_s = @min(from_s orelse time_s, time_s);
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
    if (all.len == 0) return .{ .hits = &.{}, .ranked = true, .index_from_s = from_s };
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
        if (q.not_run == r.rid) continue;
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
        // its posts and its answer, and the tool calls and the owner's
        // answers in words with a word in them, newest first
        var shown: std.ArrayList(history.LineRef) = .empty;
        var i = r.lines.items.len;
        while (i > 0) {
            i -= 1;
            const l = r.lines.items[i];
            if (l.kind == 's' or l.kind == 'a' or ((l.kind == 'c' or l.kind == 't') and l.hit)) try shown.append(a, .{ .off = l.off, .len = l.len });
        }
        try hits.append(a, .{ .rid = r.rid, .first = r.first.?, .lines = shown.items });
    }
    // `skip` said only when the ranking had runs to pass over (else the
    // pages before were the newest-first read's)
    return .{ .hits = hits.items, .more = more, .ranked = true, .skip = if (passed > 0) q.skip else 0, .index_from_s = from_s };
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
    for ([_][]const u8{ "find:1", "flat:1", "zurich:1" }) |w| try t.expect(std.mem.indexOf(u8, line, w) != null);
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
    q.not_run = family;
    try t.expectEqual(0, (try search(a, t.io, path, all, q)).?.hits.len);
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

test "log_index_with_a_cut_last_line_goes_on_from_its_last_whole_mark" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    _ = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", "Find flats in Zürich");
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    const q: history.Query = .{ .terms = try history.parseTerms(a, "flats") };
    try t.expectEqual(1, (try search(a, t.io, path, all, q)).?.hits.len);
    const ipath = try indexPath(a, path);
    const whole = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    // a write cut off in its mark: "@ 99999" and no line end
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = ipath, .data = try std.mem.concat(a, u8, &.{ whole, "9\t1\t2\t3\tt\tmain\t1\tflat:1\n@ 99999" }) });
    _ = try l.start("2026-11-03T09:00:00Z", "main", "chat", "owner", "More flats in Basel");
    _ = try l.save(&tmp);
    try t.expectEqual(2, (try search(a, t.io, path, all, q)).?.hits.len);
    const after = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    // the log is not read again from its start: each run once
    try t.expectEqual(2, std.mem.count(u8, after, "\tf\tmain\t"));
    try t.expect(std.mem.startsWith(u8, after, whole));
    try t.expect(std.mem.indexOf(u8, after, "@ 99999") == null);
    try t.expect(std.mem.endsWith(u8, after, try std.fmt.allocPrint(a, "@ {d}\n", .{l.out.items.len})));
}

test "log_index_is_left_alone_while_another_process_writes_it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    const flats = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", "Find flats in Zürich");
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    const q: history.Query = .{ .terms = try history.parseTerms(a, "flats") };
    const ipath = try indexPath(a, path);
    {
        // another process (harness run, or `harness log search`) holds it
        var held = try Io.Dir.cwd().createFile(t.io, try lockPath(a, path), .{ .truncate = false, .lock = .exclusive });
        defer held.close(t.io);
        // found all the same, and nothing written
        try t.expectEqual(flats, (try search(a, t.io, path, all, q)).?.hits[0].rid);
        try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, ipath, .{}));
    }
    try t.expectEqual(flats, (try search(a, t.io, path, all, q)).?.hits[0].rid);
    try Io.Dir.cwd().access(t.io, ipath, .{});
}

test "log_index_past_its_cap_is_made_again_from_the_newest_part_of_the_log" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    const first = try l.start("2026-10-01T09:00:00Z", "main", "chat", "owner", "the quokka photo");
    var last: u64 = 0;
    for (0..60) |i| last = try l.start("2026-11-01T09:00:00Z", "main", "chat", "owner", try std.fmt.allocPrint(a, "flats with a balcony, viewing number {d} near the lake", .{i}));
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    const cap: u64 = 4096;
    const ipath = try indexPath(a, path);
    const balcony: history.Query = .{ .terms = try history.parseTerms(a, "balcony"), .max = 1 };
    try t.expectEqual(last, (try searchCapped(a, t.io, path, all, balcony, cap)).?.hits[0].rid);
    var size = (try Io.Dir.cwd().statFile(t.io, ipath, .{})).size;
    try t.expect(size <= cap);
    // the oldest is past what the index holds
    try t.expectEqual(0, (try searchCapped(a, t.io, path, all, .{ .terms = try history.parseTerms(a, "quokka") }, cap)).?.hits.len);
    _ = first;
    // the log grows on: the index stays within about its cap
    for (0..200) |i| last = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", try std.fmt.allocPrint(a, "another balcony flat, number {d}", .{i}));
    _ = try l.save(&tmp);
    for (0..3) |_| {
        try t.expectEqual(last, (try searchCapped(a, t.io, path, all, balcony, cap)).?.hits[0].rid);
        size = (try Io.Dir.cwd().statFile(t.io, ipath, .{})).size;
        try t.expect(size <= 2 * cap);
    }
}

test "log_index_of_an_older_version_is_made_again" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    const r = try l.start("2026-11-02T09:00:00Z", "main", "chat", "owner", "我们下周去北京看长城然后坐高铁到上海参加朋友的婚礼");
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    const q: history.Query = .{ .terms = try history.parseTerms(a, "长城") };
    try t.expectEqual(r, (try search(a, t.io, path, all, q)).?.hits[0].rid);
    // as harness before this one wrote it: its first line, no words for
    // the run's long Chinese
    const ipath = try indexPath(a, path);
    const cur = try Io.Dir.cwd().readFileAlloc(t.io, ipath, a, .unlimited);
    const nl = std.mem.indexOfScalar(u8, cur, '\n').?;
    const hash = cur[std.mem.lastIndexOfScalar(u8, cur[0..nl], ' ').? + 1 .. nl];
    var old: std.ArrayList(u8) = .empty;
    try old.print(a, "harness log index 1 {s}\n", .{hash});
    var lines = std.mem.splitScalar(u8, cur[nl + 1 ..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '@') {
            try old.print(a, "{s}\n", .{line});
            continue;
        }
        // its fields up to the conversation, then no words
        var parts = std.mem.splitScalar(u8, line, '\t');
        for (0..6) |_| try old.print(a, "{s}\t", .{parts.next().?});
        try old.appendSlice(a, "0\t\n");
    }
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = ipath, .data = old.items });
    try t.expectEqual(r, (try search(a, t.io, path, all, q)).?.hits[0].rid);
}

test "history_after_the_index_was_cut_back_says_how_to_reach_older_turns" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: history.Lines = .{ .a = a };
    var old: [3]u64 = undefined;
    for (&old, 0..) |*r, i| r.* = try l.start(try std.fmt.allocPrint(a, "2026-10-0{d}T09:00:00Z", .{i + 1}), "main", "chat", "owner", "the kayak trip, the old plan");
    for (0..80) |i| _ = try l.start("2026-11-01T09:00:00Z", "main", "chat", "owner", try std.fmt.allocPrint(a, "a kayak magnet and groceries, list {d}", .{i}));
    const path = try l.save(&tmp);
    const all: history.Scope = .{ .all = true };
    const terms = try history.parseTerms(a, "kayak");
    // an index of the newest part only (as after the cap)
    _ = try searchCapped(a, t.io, path, all, .{ .terms = terms }, 4096);
    const found = try history.search(a, t.io, path, all, .{ .terms = terms, .max = 100 });
    try t.expect(found.ranked);
    try t.expect(!found.more);
    for (found.hits) |h| for (old) |o| try t.expect(h.rid != o);
    const from = found.index_from_s.?;
    const text = try history.render(a, t.io, path, found, terms, .{ .fixed = 0 }, 0, all);
    try t.expect(std.mem.indexOf(u8, text, "are not in the word index: for them, before = ") != null);
    // past the last page: the same
    const past = try history.search(a, t.io, path, all, .{ .terms = terms, .max = 100, .skip = found.hits.len });
    try t.expect(std.mem.indexOf(u8, try history.render(a, t.io, path, past, terms, .{ .fixed = 0 }, 0, all), "are not in the word index: for them, before = ") != null);
    // and that before finds them, newest first
    const older = try history.search(a, t.io, path, all, .{ .terms = terms, .before_s = from });
    var got: usize = 0;
    for (older.hits) |h| for (old) |o| if (h.rid == o) {
        got += 1;
    };
    try t.expectEqual(3, got);
}
