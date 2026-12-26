//! Finding by words: a ranked word index (BM25) over the memory items, the
//! prompt's pick by what the message is about, and, when
//! `[memory] embeddings` names a service, one vector per item mixed in.
//!
//! Every file here is made from the items and may be deleted at any time:
//! the items stay the only source of truth. Next to the items, in the
//! memory folder:
//!
//! - `index.txt`: each item's words and how often each comes up, with a
//!   hash of the item's text. A line that no longer matches its item, an
//!   item without a line or a line without an item makes the whole file
//!   again.
//! - `vectors.txt`: with embeddings on, each item's vector, with the same
//!   hash and the model's name; an item without one gets it at the next
//!   turn (64 a turn).
//! - `last-prompt.txt`: what the last prompt got and why (`/memory`).
//!
//! A store is one folder (the owner's, a member's): its index never holds
//! another's items, and a store with no folder writes nothing.
const std = @import("std");
const util = @import("util.zig");
const memory = @import("memory.zig");
const http = @import("http.zig");
const jv = @import("jv.zig");
const hide_mod = @import("hide.zig");
const zones = @import("zones.zig");
const Io = std.Io;

/// Words longer than this (in bytes) are not words: hashes, keys, data.
pub const max_word = 48;
/// A query word of this many bytes or more also finds the words it
/// begins ("krakow" finds "krakowie", "zuri" finds "zurich").
pub const prefix_min = 4;
/// Words a query takes at most.
pub const max_query = 32;
/// BM25's usual constants.
const k1: f64 = 1.2;
const b: f64 = 0.75;
/// With embeddings: an item counts as relevant by meaning alone when it
/// is among the `memory.max_recalled` closest and at least this close.
pub const min_cosine: f64 = 0.35;
/// Items that get their vector in one turn, at most.
pub const max_embed = 64;

const index_name = "index.txt";
// 2: runs of letters written without spaces are their pairs of letters
const index_head = "harness memory index 3\n";
const vectors_name = "vectors.txt";
const vectors_head = "harness memory vectors 1 ";
const note_name = "last-prompt.txt";
const note_head = "harness last prompt 1 ";

// ---- words ----

const stop_words = [_][]const u8{
    "the",   "and",  "for",  "are",  "but",    "not",    "you",   "your",  "all",   "any",  "can",   "had",
    "has",   "have", "her",  "his",  "him",    "she",    "they",  "them",  "their", "this", "that",  "these",
    "those", "with", "from", "into", "about",  "what",   "when",  "where", "which", "who",  "whom",  "why",
    "how",   "was",  "were", "will", "would",  "should", "could", "there", "here",  "then", "than",  "also",
    "just",  "very", "some", "such", "only",   "own",    "same",  "too",   "out",   "off",  "over",  "under",
    "again", "once", "more", "most", "other",  "each",   "few",   "both",  "does",  "did",  "doing", "being",
    "been",  "our",  "ours", "its",  "please", "thanks", "an",    "as",    "at",    "be",   "by",    "do",
    "if",    "in",   "is",   "it",   "me",     "my",     "no",    "of",    "on",    "or",   "so",    "to",
    "up",    "us",   "we",   "am",   "im",     "ive",    "dont",  "youre", "isnt",  "let",  "get",   "got",
    // Polish
    "się",
    "jest",  "na",   "do",
    "że",
    "to",    "ten",  "ta",   "jak",  "czy",    "ale",    "od",    "po",    "za",    "co",   "mi",    "mnie",
    "jego",  "jej",  "tak",
};

const stop_map = blk: {
    var kvs: [stop_words.len]struct { []const u8 } = undefined;
    for (stop_words, &kvs) |w, *kv| kv.* = .{w};
    break :blk std.StaticStringMap(void).initComptime(kvs);
};

fn isStop(w: []const u8) bool {
    return w.len <= 6 and stop_map.has(w);
}

const Cp = struct { cp: u21, len: u3 };

fn cpAt(s: []const u8, i: usize) Cp {
    const c = s[i];
    if (c < 0x80) return .{ .cp = c, .len = 1 };
    const l = std.unicode.utf8ByteSequenceLength(c) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + l > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..l]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = l };
}

/// A letter or a digit: ASCII ones, and any other character but
/// punctuation, symbols, spaces and emoji (so Polish, Greek or Cyrillic
/// words are words).
fn isWordCp(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    return switch (cp) {
        0xAA, 0xB5, 0xBA => true,
        0x80...0xA9, 0xAB...0xB4, 0xB6...0xB9, 0xBB...0xBF, 0xD7, 0xF7 => false,
        0x2000...0x2BFF, 0x3000...0x303F, 0xFE00...0xFE0F, 0xFE30...0xFE4F, 0xFF00...0xFF0F, 0xFF1A...0xFF20, 0xFFF0...0xFFFF, 0x1F000...0x1FAFF => false,
        else => true,
    };
}

/// Lower case for ASCII, Latin-1, Latin Extended-A (Polish, Czech, …),
/// Greek and Cyrillic capitals.
fn lowerCp(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 0x20,
        0x100...0x137, 0x14A...0x177 => cp | 1,
        0x139...0x148, 0x179...0x17E => if (cp & 1 == 1) cp + 1 else cp,
        0x178 => 0xFF,
        0x391...0x3A1, 0x3A3...0x3A9 => cp + 0x20,
        0x410...0x42F => cp + 0x20,
        0x400...0x40F => cp + 0x50,
        else => cp,
    };
}

/// A lower-case Latin letter without its accent ("ó" is "o", "ł" is "l"),
/// so that "kraków" and "krakow" are one word; others as they are.
pub fn foldCp(cp: u21) u21 {
    return switch (cp) {
        0xE0...0xE5, 0x100...0x105 => 'a',
        0xE7, 0x106...0x10D => 'c',
        0x10E...0x111 => 'd',
        0xE8...0xEB, 0x112...0x11B => 'e',
        0x11C...0x123 => 'g',
        0x124...0x127 => 'h',
        0xEC...0xEF, 0x128...0x131 => 'i',
        0x134...0x135 => 'j',
        0x136...0x137 => 'k',
        0x139...0x142 => 'l',
        0xF1, 0x143...0x148 => 'n',
        0xF2...0xF6, 0xF8, 0x14C...0x151 => 'o',
        0x154...0x159 => 'r',
        0x15A...0x161 => 's',
        0x162...0x167 => 't',
        0xF9...0xFC, 0x168...0x173 => 'u',
        0x174...0x175 => 'w',
        0xFD, 0xFF, 0x176...0x177 => 'y',
        0x179...0x17E => 'z',
        else => cp,
    };
}

/// A letter of a script written without spaces between words: Chinese,
/// Japanese kana, Thai, Lao, Myanmar, Khmer. A run of them is read as its
/// pairs of letters ("東京タワー": 東京, 京タ, タワ, ワー), the same way
/// in a text and in a query; a letter alone is itself.
fn isUnspaced(cp: u21) bool {
    return switch (cp) {
        0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x2FFFF => true,
        else => false,
    };
}

fn isApostrophe(cp: u21) bool {
    return cp == '\'' or cp == 0x2019;
}

/// English plurals, in a small way: "flights" → "flight", "parties" →
/// "party", "boxes" → "box", "classes" → "class". Only ASCII words.
fn stem(w: []u8) []u8 {
    const n = w.len;
    const ends = std.mem.endsWith;
    if (n > 4 and ends(u8, w, "ies")) {
        w[n - 3] = 'y';
        return w[0 .. n - 2];
    }
    if (n > 4 and ends(u8, w, "sses")) return w[0 .. n - 2];
    if (n > 4 and (ends(u8, w, "xes") or ends(u8, w, "zes") or ends(u8, w, "ches") or ends(u8, w, "shes"))) return w[0 .. n - 2];
    if (n > 3 and w[n - 1] == 's' and !ends(u8, w, "ss") and !ends(u8, w, "us") and !ends(u8, w, "is")) return w[0 .. n - 1];
    return w;
}

/// The words of a text, one at a time: lower case, punctuation left out,
/// English plurals made singular, stop words and words of one letter
/// left out (a number of one digit stays); a run of letters written
/// without spaces, its pairs (`isUnspaced`). A word is only valid until
/// the next call.
pub const Words = struct {
    text: []const u8,
    i: usize = 0,
    buf: [max_word]u8 = undefined,
    /// In a run of `isUnspaced` letters: where its next pair starts, and
    /// where the run ends.
    pair_at: ?usize = null,
    run_end: usize = 0,

    pub fn init(text: []const u8) Words {
        return .{ .text = text };
    }

    /// The run's next pair of letters, if there is one.
    fn nextPair(w: *Words) ?[]const u8 {
        const p = w.pair_at orelse return null;
        const e1 = p + cpAt(w.text, p).len;
        if (e1 >= w.run_end) {
            w.pair_at = null;
            return null;
        }
        const e2 = e1 + cpAt(w.text, e1).len;
        w.pair_at = e1;
        return w.text[p..e2];
    }

    pub fn next(w: *Words) ?[]const u8 {
        const s = w.text;
        if (w.nextPair()) |pair| return pair;
        while (w.i < s.len) {
            // to the next word
            while (w.i < s.len) {
                const ch = s[w.i];
                if (ch < 0x80) {
                    if (std.ascii.isAlphanumeric(ch)) break;
                    w.i += 1;
                    continue;
                }
                const c = cpAt(s, w.i);
                if (isWordCp(c.cp)) break;
                w.i += c.len;
            }
            if (w.i >= s.len) return null;
            if (s[w.i] >= 0x80) {
                const first = cpAt(s, w.i);
                if (isUnspaced(first.cp)) {
                    var j = w.i;
                    while (j < s.len) {
                        const c = cpAt(s, j);
                        if (c.cp < 0x80 or !isUnspaced(c.cp)) break;
                        j += c.len;
                    }
                    const at = w.i;
                    w.i = j;
                    // one letter alone: itself
                    if (at + first.len >= j) return s[at..j];
                    w.pair_at = at;
                    w.run_end = j;
                    return w.nextPair().?;
                }
            }
            var n: usize = 0;
            var too_long = false;
            var ascii = true;
            var letters: usize = 0;
            var digits = true;
            var apostrophe: ?usize = null;
            while (w.i < s.len) {
                // ASCII letters and digits, the most of any text, at once
                const ch = s[w.i];
                if (ch < 0x80 and std.ascii.isAlphanumeric(ch)) {
                    w.i += 1;
                    if (ch < '0' or ch > '9') digits = false;
                    letters += 1;
                    if (n >= w.buf.len) {
                        too_long = true;
                        continue;
                    }
                    w.buf[n] = std.ascii.toLower(ch);
                    n += 1;
                    continue;
                }
                const c = cpAt(s, w.i);
                if (isApostrophe(c.cp)) {
                    // inside a word ("don't", "owner's"): kept out, the word goes on
                    const after = w.i + c.len;
                    if (n == 0 or after >= s.len or !isWordCp(cpAt(s, after).cp)) break;
                    apostrophe = n;
                    w.i = after;
                    continue;
                }
                if (!isWordCp(c.cp) or isUnspaced(c.cp)) break;
                w.i += c.len;
                const lc = lowerCp(c.cp);
                if (lc >= 0x80) ascii = false;
                if (lc < '0' or lc > '9') digits = false;
                letters += 1;
                var enc: [4]u8 = undefined;
                const el = std.unicode.utf8Encode(foldCp(lc), &enc) catch continue;
                if (n + el > w.buf.len) {
                    too_long = true;
                    continue;
                }
                @memcpy(w.buf[n..][0..el], enc[0..el]);
                n += el;
            }
            if (too_long) continue;
            var word = w.buf[0..n];
            // "owner's" is "owner"
            if (apostrophe) |at| if (n - at == 1 and word[at] == 's') {
                word = word[0..at];
            };
            if (word.len == 0) continue;
            if (letters < 2 and !digits) continue;
            if (isStop(word)) continue;
            if (ascii and !digits) word = stem(word);
            return word;
        }
        return null;
    }
};

/// The words of `text` for a query: each once, at most `max_query`.
pub fn queryWords(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it: Words = .init(text);
    while (it.next()) |w| {
        if (out.items.len >= max_query) break;
        const known = for (out.items) |o| {
            if (std.mem.eql(u8, o, w)) break true;
        } else false;
        if (!known) try out.append(a, try a.dupe(u8, w));
    }
    return out.items;
}

/// A word and how often it comes up.
pub const Count = struct { w: []const u8, n: u32 };

/// A text as the index keeps it: its words, and how many there are in all.
pub const Doc = struct { total: u32 = 0, words: []const Count = &.{} };

/// Counts words over one or more texts (`add`), then gives them (`doc`).
pub const Counter = struct {
    a: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(u32) = .empty,
    total: u32 = 0,

    pub fn add(c: *Counter, text: []const u8) !void {
        var it: Words = .init(text);
        while (it.next()) |w| {
            const gop = try c.map.getOrPut(c.a, w);
            if (!gop.found_existing) {
                gop.key_ptr.* = try c.a.dupe(u8, w);
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += 1;
            c.total += 1;
        }
    }

    /// The words counted, in byte order.
    pub fn doc(c: *Counter) !Doc {
        const out = try c.a.alloc(Count, c.map.count());
        var it = c.map.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) out[i] = .{ .w = e.key_ptr.*, .n = e.value_ptr.* };
        std.mem.sort(Count, out, {}, struct {
            fn lt(_: void, x: Count, y: Count) bool {
                return std.mem.order(u8, x.w, y.w) == .lt;
            }
        }.lt);
        return .{ .total = c.total, .words = out };
    }
};

pub fn countWords(a: std.mem.Allocator, text: []const u8) !Doc {
    var c: Counter = .{ .a = a };
    try c.add(text);
    return c.doc();
}

/// Whether a text's word `w` is query word `q`: the same, `q` long
/// enough and `w` begins with it, or `q` one letter of a script written
/// without spaces and `w` a pair with it.
pub fn matches(w: []const u8, q: []const u8) bool {
    if (std.mem.eql(u8, w, q)) return true;
    if (q.len >= prefix_min and std.mem.startsWith(u8, w, q)) return true;
    // one letter of a script written without spaces: the pairs that have
    // it (every letter of a run starts a pair, or ends its last)
    if (q.len > 1 and q[0] >= 0x80) {
        const c = cpAt(q, 0);
        if (c.len == q.len and isUnspaced(c.cp)) return std.mem.startsWith(u8, w, q) or std.mem.endsWith(u8, w, q);
    }
    return false;
}

/// How rare a word is among `n` texts when `df` of them have it.
pub fn idf(n: usize, df: usize) f64 {
    const nf: f64 = @floatFromInt(n);
    const d: f64 = @floatFromInt(df);
    return @log(1.0 + (nf - d + 0.5) / (d + 0.5));
}

/// One query word's part of a text's score: it comes up `tf` times in a
/// text of `dl` words, where texts have `avg` words on average.
pub fn termScore(word_idf: f64, tf: u32, dl: u32, avg: f64) f64 {
    const f: f64 = @floatFromInt(tf);
    const l: f64 = @floatFromInt(dl);
    return word_idf * f * (k1 + 1) / (f + k1 * (1 - b + b * l / @max(avg, 1)));
}

/// BM25 scores of `docs` for `terms`, and in `hit` (docs × terms) whether
/// each doc has each term.
pub fn bm25(a: std.mem.Allocator, docs: []const Doc, terms: []const []const u8, hit: ?*[]bool) ![]f64 {
    const out = try a.alloc(f64, docs.len);
    @memset(out, 0);
    const tfs = try a.alloc(u32, docs.len * terms.len);
    @memset(tfs, 0);
    if (hit) |h| h.* = try a.alloc(bool, docs.len * terms.len);
    if (docs.len == 0 or terms.len == 0) return out;
    var total: u64 = 0;
    for (docs, 0..) |d, i| {
        total += d.total;
        for (d.words) |c| for (terms, 0..) |q, j| if (matches(c.w, q)) {
            tfs[i * terms.len + j] += c.n;
        };
    }
    const avg = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(docs.len));
    for (terms, 0..) |_, j| {
        var df: usize = 0;
        for (docs, 0..) |_, i| if (tfs[i * terms.len + j] > 0) {
            df += 1;
        };
        if (df == 0) continue;
        const w = idf(docs.len, df);
        for (docs, 0..) |d, i| {
            const tf = tfs[i * terms.len + j];
            if (tf > 0) out[i] += termScore(w, tf, d.total, avg);
        }
    }
    if (hit) |h| for (tfs, 0..) |tf, k| {
        h.*[k] = tf > 0;
    };
    return out;
}

// ---- the memory folder's index ----

fn bodyHash(body: []const u8) u64 {
    return std.hash.Wyhash.hash(0, body);
}

/// An item and its words.
pub const ItemDoc = struct { item: *memory.Item, doc: Doc };

fn parseDoc(a: std.mem.Allocator, total_s: []const u8, words_s: []const u8) !Doc {
    const total = try std.fmt.parseInt(u32, total_s, 10);
    var list: std.ArrayList(Count) = .empty;
    var it = std.mem.tokenizeScalar(u8, words_s, ' ');
    while (it.next()) |p| {
        const colon = std.mem.lastIndexOfScalar(u8, p, ':') orelse return error.BadIndex;
        try list.append(a, .{ .w = p[0..colon], .n = try std.fmt.parseInt(u32, p[colon + 1 ..], 10) });
    }
    return .{ .total = total, .words = list.items };
}

fn writeDocLine(out: *std.ArrayList(u8), a: std.mem.Allocator, d: Doc) !void {
    try out.print(a, "{d}\t", .{d.total});
    for (d.words, 0..) |c, i| try out.print(a, "{s}{s}:{d}", .{ if (i > 0) " " else "", c.w, c.n });
    try out.append(a, '\n');
}

/// Every item of `s` with its words, read from `index.txt` next to the
/// items; the file is made again when it is missing or does not match
/// them (a file that can't be written is made again next time). The
/// caller holds the memory lock.
pub fn itemDocs(a: std.mem.Allocator, s: *memory.Store) ![]ItemDoc {
    if (s.isNone()) return &.{};
    const path = try std.fs.path.join(a, &.{ s.dir, index_name });
    const text: []const u8 = Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(256 << 20)) catch "";
    const Entry = struct { hash: u64, total: []const u8, words: []const u8 };
    var known: std.StringHashMapUnmanaged(Entry) = .empty;
    var lines_seen: usize = 0;
    const good = std.mem.startsWith(u8, text, index_head);
    if (good) {
        var it = std.mem.splitScalar(u8, text[index_head.len..], '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            lines_seen += 1;
            var f = std.mem.splitScalar(u8, line, '\t');
            const id = f.next() orelse continue;
            const h = std.fmt.parseInt(u64, f.next() orelse continue, 16) catch continue;
            const total = f.next() orelse continue;
            try known.put(a, id, .{ .hash = h, .total = total, .words = f.rest() });
        }
    }
    const items = s.items.items;
    const out = try a.alloc(ItemDoc, items.len);
    var stale = !good or lines_seen != items.len or known.count() != items.len;
    for (items, out) |it, *o| {
        const h = bodyHash(it.body);
        if (known.get(it.id)) |e| if (e.hash == h) {
            if (parseDoc(a, e.total, e.words)) |d| {
                o.* = .{ .item = it, .doc = d };
                continue;
            } else |_| {}
        };
        stale = true;
        o.* = .{ .item = it, .doc = try countWords(a, it.body) };
    }
    if (stale) {
        var file: std.ArrayList(u8) = .empty;
        try file.appendSlice(a, index_head);
        for (out) |d| {
            try file.print(a, "{s}\t{x:0>16}\t", .{ d.item.id, bodyHash(d.item.body) });
            try writeDocLine(&file, a, d.doc);
        }
        util.writeReplace(s.io, path, file.items) catch {};
    }
    return out;
}

// ---- embeddings ----

/// `[memory] embeddings`: an OpenAI-compatible /v1/embeddings service and
/// a model; off when empty. A key is sent when one is stored
/// (`harness secret add embeddings`); a service on this computer needs
/// none.
pub const Options = struct {
    url: []const u8 = "",
    model: []const u8 = "",
    key: ?[]const u8 = null,

    /// From the setting's value "URL MODEL" ("" or "off": off).
    pub fn of(setting: []const u8, key: ?[]const u8) Options {
        var it = std.mem.tokenizeAny(u8, setting, " \t");
        const url = it.next() orelse return .{};
        const model = it.next() orelse return .{};
        if (std.ascii.eqlIgnoreCase(url, "off")) return .{};
        return .{ .url = url, .model = model, .key = key };
    }

    /// Set, and not sent unencrypted to another computer (`inTheClear`).
    pub fn on(o: Options) bool {
        return o.url.len > 0 and o.model.len > 0 and !o.inTheClear();
    }

    /// An http:// address of another computer: the items, the messages
    /// and any key would cross the network unencrypted, so nothing is sent.
    pub fn inTheClear(o: Options) bool {
        if (!std.mem.startsWith(u8, o.url, "http://")) return false;
        const target = http.Target.parse(o.url) catch return true;
        return !loopback(target.host);
    }
};

/// localhost, 127.0.0.0/8 or ::1.
fn loopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "::1")) return true;
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    var parts = std.mem.splitScalar(u8, host, '.');
    var n: usize = 0;
    while (parts.next()) |x| : (n += 1) _ = std.fmt.parseInt(u8, x, 10) catch return false;
    return n == 4;
}

/// Whether `setting` is a value `[memory] embeddings` takes: off, or an
/// http(s) address and a model name.
pub fn validSetting(setting: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, setting, " \t");
    const url = it.next() orelse return false;
    if (std.ascii.eqlIgnoreCase(url, "off") and it.next() == null) return true;
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return false;
    _ = http.Target.parse(url) catch return false;
    _ = it.next() orelse return false;
    return it.next() == null;
}

/// An item's vector, for the text whose hash it has.
pub const Vec = struct { hash: u64, v: []const f32 };

/// The message's vector and the items'.
pub const Near = struct {
    query: []const f32,
    vecs: std.StringHashMapUnmanaged(Vec) = .empty,

    fn cosine(n: *const Near, it: *const memory.Item) ?f64 {
        if (!it.embed) return null;
        const v = n.vecs.get(it.id) orelse return null;
        if (v.hash != bodyHash(it.body) or v.v.len != n.query.len or v.v.len == 0) return null;
        var dot: f64 = 0;
        var na: f64 = 0;
        var nb: f64 = 0;
        for (v.v, n.query) |x, y| {
            dot += @as(f64, x) * y;
            na += @as(f64, x) * x;
            nb += @as(f64, y) * y;
        }
        if (na == 0 or nb == 0) return null;
        return dot / (@sqrt(na) * @sqrt(nb));
    }
};

/// What the vectors file's first line says after `vectors_head`: the
/// model, and with values hidden a hash of them (their labels stand for
/// other values when the list changes, so the vectors are made again).
fn vectorsKey(a: std.mem.Allocator, model: []const u8, hidden: []const hide_mod.Item) ![]const u8 {
    if (hidden.len == 0) return model;
    var h: std.hash.Wyhash = .init(0);
    for (hidden) |it| {
        h.update(it.value);
        h.update("\x00");
        h.update(it.label);
        h.update("\x00");
    }
    return std.fmt.allocPrint(a, "{s} hidden-{x:0>16}", .{ model, h.final() });
}

/// The vectors file's lines whose items are still there, as they are.
fn readVectors(a: std.mem.Allocator, s: *memory.Store, key: []const u8) !std.StringHashMapUnmanaged(Vec) {
    var out: std.StringHashMapUnmanaged(Vec) = .empty;
    const path = try std.fs.path.join(a, &.{ s.dir, vectors_name });
    const text = Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(512 << 20)) catch return out;
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return out;
    // another model's vectors are not these
    if (!std.mem.startsWith(u8, text, vectors_head) or !std.mem.eql(u8, text[vectors_head.len..nl], key)) return out;
    var lines = std.mem.splitScalar(u8, text[nl + 1 ..], '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const id = f.next() orelse continue;
        const h = std.fmt.parseInt(u64, f.next() orelse continue, 16) catch continue;
        var list: std.ArrayList(f32) = .empty;
        var nums = std.mem.tokenizeScalar(u8, f.rest(), ' ');
        const ok = while (nums.next()) |x| {
            try list.append(a, std.fmt.parseFloat(f32, x) catch break false);
        } else true;
        if (ok and list.items.len > 0) try out.put(a, id, .{ .hash = h, .v = list.items });
    }
    return out;
}

fn writeVectors(a: std.mem.Allocator, s: *memory.Store, key: []const u8, vecs: *const std.StringHashMapUnmanaged(Vec)) !void {
    var file: std.ArrayList(u8) = .empty;
    try file.print(a, "{s}{s}\n", .{ vectors_head, key });
    // in the items' order, only theirs, only for their text as it is
    for (s.items.items) |it| {
        if (!it.embed) continue;
        const v = vecs.get(it.id) orelse continue;
        if (v.hash != bodyHash(it.body)) continue;
        try file.print(a, "{s}\t{x:0>16}\t", .{ it.id, v.hash });
        for (v.v, 0..) |x, i| try file.print(a, "{s}{d:.6}", .{ if (i > 0) " " else "", x });
        try file.append(a, '\n');
    }
    try util.writeReplace(s.io, try std.fs.path.join(a, &.{ s.dir, vectors_name }), file.items);
}

/// The vectors of `inputs`, from the service `o` names; ended by `stop`.
fn embed(a: std.mem.Allocator, io: Io, o: Options, inputs: []const []const u8, stop: ?*const std.atomic.Value(bool)) ![]const []const f32 {
    const target = try http.Target.parse(o.url);
    var c = http.Client.init(a, io, target);
    defer c.deinit();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"model\":");
    try util.jsonString(&body, a, o.model);
    try body.appendSlice(a, ",\"input\":[");
    for (inputs, 0..) |x, i| {
        if (i > 0) try body.append(a, ',');
        try util.jsonString(&body, a, x);
    }
    try body.appendSlice(a, "]}");
    const ans = try http.fetch(&c, a, .{ .path = "/v1/embeddings", .body = body.items, .key = o.key, .limits = .{ .idle_ms = 5_000, .total_ms = 15_000, .stop = stop } });
    if (ans.status != 200) return error.EmbeddingsRefused;
    const v = jv.parse(a, ans.body) orelse return error.BadEmbeddings;
    const data = jv.arr(jv.get(v, "data")) orelse return error.BadEmbeddings;
    if (data.len != inputs.len) return error.BadEmbeddings;
    const out = try a.alloc([]const f32, inputs.len);
    @memset(out, &.{});
    for (data, 0..) |d, i| {
        const at: usize = if (jv.int(jv.get(d, "index"))) |x| @intCast(@max(x, 0)) else i;
        if (at >= out.len) return error.BadEmbeddings;
        const nums = jv.arr(jv.get(d, "embedding")) orelse return error.BadEmbeddings;
        const vec = try a.alloc(f32, nums.len);
        for (nums, vec) |x, *y| y.* = @floatCast(jv.num(x) orelse return error.BadEmbeddings);
        out[at] = vec;
    }
    for (out) |x| if (x.len == 0) return error.BadEmbeddings;
    return out;
}

/// What a call to the embeddings service goes with.
pub const Call = struct {
    /// The run's stop: set, the call ends at once.
    stop: ?*const std.atomic.Value(bool) = null,
    /// `[model] hide`'s values (and, with `hide_people`, the people's):
    /// each text is sent with their labels in their place.
    hide: []const hide_mod.Item = &.{},
};

/// After a failed call, that service and model are not asked again for
/// this long: the words alone rank meanwhile, and no turn waits on it.
pub const retry_after_ms: i64 = 5 * 60 * 1000;

/// The service and model that failed last (a hash), and until when they
/// are not asked (ms; 0: none).
var down_key: std.atomic.Value(u64) = .init(0);
var down_until: std.atomic.Value(i64) = .init(0);

fn serviceKey(o: Options) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(o.url);
    h.update(" ");
    h.update(o.model);
    return h.final() | 1;
}

/// With embeddings on: the vector of `text` and the items', those the
/// items lack fetched first (at most `max_embed` a call). Called before
/// the memory lock is taken: it takes it itself, but not while the
/// service is asked. Null when embeddings are off, the store has no
/// folder, the run stopped, or the service fails or failed in the last
/// `retry_after_ms` (the words alone rank then).
pub fn embedFor(a: std.mem.Allocator, io: Io, s: *memory.Store, lock: *Io.Mutex, o: Options, text: []const u8, call: Call) ?Near {
    if (!o.on() or s.isNone() or std.mem.trim(u8, text, " \t\r\n").len == 0) return null;
    const stopped = struct {
        fn is(c: Call) bool {
            return if (c.stop) |f| f.load(.acquire) else false;
        }
    }.is;
    if (stopped(call)) return null;
    const key = serviceKey(o);
    if (down_key.load(.acquire) == key and util.nowMs(io) < down_until.load(.acquire)) return null;
    const got = embedForErr(a, io, s, lock, o, text, call) catch {
        // a stop is the run's, not the service's
        if (!stopped(call)) {
            down_until.store(util.nowMs(io) + retry_after_ms, .release);
            down_key.store(key, .release);
        }
        return null;
    };
    if (down_key.load(.acquire) == key) down_until.store(0, .release);
    return got;
}

fn embedForErr(a: std.mem.Allocator, io: Io, s: *memory.Store, lock: *Io.Mutex, o: Options, text: []const u8, call: Call) !Near {
    const Missing = struct { id: []const u8, hash: u64, body: []const u8 };
    const key = try vectorsKey(a, o.model, call.hide);
    const hider = try hide_mod.Hide.init(a, call.hide);
    var hits: usize = 0;
    var vecs: std.StringHashMapUnmanaged(Vec) = undefined;
    var missing: std.ArrayList(Missing) = .empty;
    var stale = false;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        vecs = try readVectors(a, s, key);
        var have: usize = 0;
        for (s.items.items) |it| {
            // one saved where nothing is embedded is never sent
            if (!it.embed) continue;
            const h = bodyHash(it.body);
            if (vecs.get(it.id)) |v| if (v.hash == h) {
                have += 1;
                continue;
            };
            if (missing.items.len < max_embed) try missing.append(a, .{ .id = try a.dupe(u8, it.id), .hash = h, .body = try a.dupe(u8, it.body) });
        }
        stale = have != vecs.count();
    }
    // what is kept from the models is kept from this service too: hidden
    // first, then cut (a value across the cut is not sent in part). An
    // item forgotten while the service is asked was sent this once; its
    // vector is not kept.
    const inputs = try a.alloc([]const u8, missing.items.len + 1);
    inputs[0] = util.cut(try hider.hide(a, text, &hits), 8000);
    for (missing.items, inputs[1..]) |m, *x| x.* = util.cut(try hider.hide(a, m.body, &hits), 8000);
    const got = try embed(a, io, o, inputs, call.stop);
    for (missing.items, got[1..]) |m, v| try vecs.put(a, m.id, .{ .hash = m.hash, .v = v });
    if (missing.items.len > 0 or stale) {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        writeVectors(a, s, key, &vecs) catch {};
    }
    return .{ .query = got[0], .vecs = vecs };
}

/// Item `id`, forgotten: out of `index.txt` and `vectors.txt` at once,
/// not at the next search. The caller holds the memory lock.
pub fn dropItem(s: *memory.Store, id: []const u8) void {
    if (s.isNone()) return;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ index_name, vectors_name }) |name| {
        const path = std.fs.path.join(a, &.{ s.dir, name }) catch continue;
        const text = Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(512 << 20)) catch continue;
        var out: std.ArrayList(u8) = .empty;
        var dropped = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, id) and line.len > id.len and line[id.len] == '\t') {
                dropped = true;
                continue;
            }
            out.appendSlice(a, line) catch continue;
            if (lines.index != null) out.append(a, '\n') catch continue;
        }
        if (!dropped) continue;
        // a file that can't be written again goes: it is made again
        util.writeReplace(s.io, path, out.items) catch Io.Dir.cwd().deleteFile(s.io, path) catch {};
    }
}

// ---- relevance, the prompt's pick and recall ----

/// How an item stands for a message: its score, whether it counts as
/// relevant, and the message's words it has.
pub const Rel = struct { score: f64 = 0, relevant: bool = false, words: []const []const u8 = &.{} };

/// Each item's standing for `text`: BM25 over the words; with `near`,
/// half of it the words (scaled to the best) and half the cosine.
pub fn relevance(a: std.mem.Allocator, docs: []const ItemDoc, text: []const u8, near: ?*const Near) ![]Rel {
    const out = try a.alloc(Rel, docs.len);
    @memset(out, .{});
    const terms = try queryWords(a, text);
    const ds = try a.alloc(Doc, docs.len);
    for (docs, ds) |d, *x| x.* = d.doc;
    var hit: []bool = &.{};
    const bm = try bm25(a, ds, terms, &hit);
    var best: f64 = 0;
    for (bm) |x| best = @max(best, x);
    for (out, 0..) |*r, i| {
        if (bm[i] <= 0) continue;
        r.relevant = true;
        r.score = bm[i];
        var ws: std.ArrayList([]const u8) = .empty;
        for (terms, 0..) |q, j| if (hit[i * terms.len + j]) try ws.append(a, q);
        r.words = ws.items;
    }
    const n = near orelse return out;
    const cos = try a.alloc(f64, docs.len);
    for (docs, cos) |d, *c| c.* = n.cosine(d.item) orelse -2;
    // the closest by meaning count as relevant too
    const order = try a.alloc(usize, docs.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, cos, struct {
        fn lt(cs: []f64, x: usize, y: usize) bool {
            return cs[x] > cs[y];
        }
    }.lt);
    for (order[0..@min(order.len, memory.max_recalled)]) |i| if (cos[i] >= min_cosine) {
        out[i].relevant = true;
    };
    for (out, 0..) |*r, i| {
        const words_part = if (best > 0) bm[i] / best else 0;
        r.score = 0.5 * words_part + 0.5 * @max(cos[i], 0);
    }
    return out;
}

/// Whether an item is in every prompt, whole and outside `max_bytes`: a
/// lesson is (how the owner wants the agent to work; at most
/// `memory.max_lessons` of `memory.max_lesson` bytes).
pub fn pinnedOf(it: *const memory.Item) bool {
    return it.lesson;
}

pub const Why = enum { pinned, relevant, recent };

/// What the prompt gets: the items in id order (as memory.Store.inPrompt
/// gives them), why each, and how many were left out.
pub const Picked = struct {
    items: []*memory.Item,
    why: []const Why,
    /// For a relevant item: the message's words it has.
    words: []const []const []const u8,
    left_out: usize,
    /// Items of other matters than the one in front, not considered.
    apart: usize = 0,

    /// The stable part (lessons and the items touched last), and the
    /// items that go with the message.
    pub fn shown(p: Picked, a: std.mem.Allocator) !memory.Shown {
        var core: std.ArrayList(*memory.Item) = .empty;
        var tail: std.ArrayList(*memory.Item) = .empty;
        for (p.items, p.why) |it, why| try (if (why == .relevant) &tail else &core).append(a, it);
        return .{ .items = core.items, .left_out = p.left_out + tail.items.len, .tail = tail.items, .apart = p.apart };
    }
};

/// Touched last first; among equals, the newer id first.
fn touchedFirst(items: []const *memory.Item, x: usize, y: usize) bool {
    const a = items[x];
    const c = items[y];
    if (a.touched_s != c.touched_s) return a.touched_s > c.touched_s;
    return std.mem.order(u8, a.id, c.id) == .gt;
}

/// The share of `max_bytes` kept for the items a message is about, once
/// the items no longer all fit: a quarter.
pub fn tailBytes(max_bytes: usize) usize {
    return max_bytes / 4;
}

/// The pick, from what is known of each item: every pinned one, outside
/// `max_bytes`. While all the others fit in `max_bytes` (an item counts
/// its text and 3 bytes) they are all in, as `recent`: the prompt's stable
/// part, which no message changes. Past that the stable part is those
/// touched last, up to the first that does not fit in three quarters of
/// `max_bytes`, and the last quarter is for the relevant ones among the
/// rest, best first, each that fits: they go with the message.
pub fn choose(a: std.mem.Allocator, items: []const *memory.Item, pinned: []const bool, rels: []const Rel, max_bytes: usize) !Picked {
    const n = items.len;
    const taken = try a.alloc(?Why, n);
    @memset(taken, null);
    var size: usize = 0;
    var all: usize = 0;
    for (items, pinned) |it, p| {
        if (!p) all += it.body.len + 3;
    }
    const core_max = if (all <= max_bytes) max_bytes else max_bytes - tailBytes(max_bytes);
    const Ctx = struct { items: []const *memory.Item, rels: []const Rel };
    const ctx: Ctx = .{ .items = items, .rels = rels };
    const order = try a.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    // pinned, touched last first
    std.mem.sort(usize, order, ctx, struct {
        fn lt(c: Ctx, x: usize, y: usize) bool {
            return touchedFirst(c.items, x, y);
        }
    }.lt);
    for (order) |i| if (pinned[i]) {
        taken[i] = .pinned;
    };
    // the stable part: touched last first
    for (order) |i| if (taken[i] == null) {
        const need = items[i].body.len + 3;
        if (size + need > core_max) break;
        size += need;
        taken[i] = .recent;
    };
    // of the rest, the relevant, best first
    const rel_order = try a.dupe(usize, order);
    std.mem.sort(usize, rel_order, ctx, struct {
        fn lt(c: Ctx, x: usize, y: usize) bool {
            if (c.rels[x].score != c.rels[y].score) return c.rels[x].score > c.rels[y].score;
            return touchedFirst(c.items, x, y);
        }
    }.lt);
    for (rel_order) |i| if (taken[i] == null and rels[i].relevant) {
        const need = items[i].body.len + 3;
        if (size + need <= max_bytes) {
            size += need;
            taken[i] = .relevant;
        }
    };
    var kept: std.ArrayList(usize) = .empty;
    for (taken, 0..) |w, i| if (w != null) try kept.append(a, i);
    // in id order: the prompt changes no byte while the same items are in
    std.mem.sort(usize, kept.items, items, struct {
        fn lt(its: []const *memory.Item, x: usize, y: usize) bool {
            return std.mem.order(u8, its[x].id, its[y].id) == .lt;
        }
    }.lt);
    const out_items = try a.alloc(*memory.Item, kept.items.len);
    const out_why = try a.alloc(Why, kept.items.len);
    const out_words = try a.alloc([]const []const u8, kept.items.len);
    for (kept.items, 0..) |i, k| {
        out_items[k] = items[i];
        out_why[k] = taken[i].?;
        out_words[k] = if (taken[i].? == .relevant) rels[i].words else &.{};
    }
    return .{ .items = out_items, .why = out_why, .words = out_words, .left_out = n - kept.items.len };
}

pub const PickOptions = struct {
    max_bytes: usize,
    /// What the turn is about: the message.
    message: []const u8 = "",
    near: ?*const Near = null,
    /// The title of the matter in front where memory follows the matters
    /// (`[memory] by_matter`): items saved on another matter are left
    /// out, lessons aside. "": every item counts.
    front: []const u8 = "",
    /// Write what was picked and why to `last-prompt.txt` (not for a
    /// private run: the words of its message would be kept).
    note: bool = false,
};

/// The items for a prompt (see `choose`), by what `o.message` is about.
/// The caller holds the memory lock.
pub fn inPrompt(a: std.mem.Allocator, s: *memory.Store, o: PickOptions) !Picked {
    var docs = try itemDocs(a, s);
    var apart: usize = 0;
    if (o.front.len > 0) {
        var mine: std.ArrayList(ItemDoc) = .empty;
        for (docs) |d| {
            if (!pinnedOf(d.item) and d.item.ofOtherMatter(o.front)) apart += 1 else try mine.append(a, d);
        }
        docs = mine.items;
    }
    const rels = try relevance(a, docs, o.message, o.near);
    const items = try a.alloc(*memory.Item, docs.len);
    const pinned = try a.alloc(bool, docs.len);
    for (docs, items, pinned) |d, *it, *p| {
        it.* = d.item;
        p.* = pinnedOf(d.item);
    }
    var p = try choose(a, items, pinned, rels, o.max_bytes);
    p.apart = apart;
    if (o.note and !s.isNone()) writeNote(a, s, p) catch {};
    return p;
}

fn writeNote(a: std.mem.Allocator, s: *memory.Store, p: Picked) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}{d}\n", .{ note_head, util.nowSeconds(s.io) });
    for (p.items, p.why, p.words) |it, why, ws| {
        try out.print(a, "{s}\t{s}", .{ it.id, @tagName(why) });
        if (ws.len > 0) {
            try out.append(a, '\t');
            for (ws, 0..) |w, i| try out.print(a, "{s}{s}", .{ if (i > 0) " " else "", w });
        }
        try out.append(a, '\n');
    }
    try util.writeReplace(s.io, try std.fs.path.join(a, &.{ s.dir, note_name }), out.items);
}

/// The `recall` tool: the items most relevant to `text`, best first, at
/// most `memory.max_recalled`. The caller holds the memory lock.
pub fn search(a: std.mem.Allocator, s: *memory.Store, text: []const u8, near: ?*const Near) ![]*memory.Item {
    return searchFront(a, s, text, near, "");
}

/// `search`, without the items saved on another matter than the one
/// titled `front` ("": all), where matters are kept apart.
pub fn searchFront(a: std.mem.Allocator, s: *memory.Store, text: []const u8, near: ?*const Near, front: []const u8) ![]*memory.Item {
    const docs = try itemDocs(a, s);
    const rels = try relevance(a, docs, text, near);
    var found: std.ArrayList(usize) = .empty;
    for (rels, 0..) |r, i| if (r.relevant and !docs[i].item.ofOtherMatter(front)) try found.append(a, i);
    const Ctx = struct { docs: []const ItemDoc, rels: []const Rel };
    std.mem.sort(usize, found.items, Ctx{ .docs = docs, .rels = rels }, struct {
        fn lt(c: Ctx, x: usize, y: usize) bool {
            if (c.rels[x].score != c.rels[y].score) return c.rels[x].score > c.rels[y].score;
            const p = c.docs[x].item;
            const q = c.docs[y].item;
            if (p.touched_s != q.touched_s) return p.touched_s > q.touched_s;
            return std.mem.order(u8, p.id, q.id) == .gt;
        }
    }.lt);
    const n = @min(found.items.len, memory.max_recalled);
    const out = try a.alloc(*memory.Item, n);
    for (found.items[0..n], out) |i, *o| o.* = docs[i].item;
    return out;
}

/// What `recall` answers: each item with its id and the day it was saved.
pub fn recallText(a: std.mem.Allocator, found: []const *memory.Item) ![]const u8 {
    return recallTextWith(a, found, false);
}

/// `recallText`; with `matters`, an item saved on a matter names it.
pub fn recallTextWith(a: std.mem.Allocator, found: []const *memory.Item, matters: bool) ![]const u8 {
    if (found.len == 0) return "nothing found";
    var out: std.ArrayList(u8) = .empty;
    for (found) |it| {
        var tb: [20]u8 = undefined;
        const on: []const u8 = if (matters and it.matter.len > 0) try std.fmt.allocPrint(a, ", on the matter \"{s}\"", .{it.matter}) else "";
        try out.print(a, "- [{s}, memory, saved {s}{s}{s}] {s}\n", .{ it.id, util.isoTime(&tb, it.writtenAt())[0..10], on, if (it.fromOutside()) ", from text the owner did not type" else "", it.body });
        var was = std.mem.tokenizeScalar(u8, it.was, '\n');
        while (was.next()) |l| if (l.len > 11) try out.print(a, "  (until {s} it said: {s})\n", .{ l[0..10], l[11..] });
    }
    return out.items;
}

/// `/memory`: the listing, then what the last prompt got and why.
pub fn render(a: std.mem.Allocator, s: *memory.Store, max_bytes: usize, zone: zones.Zone) ![]const u8 {
    const listing = try s.render(a, max_bytes, zone);
    if (s.isNone() or s.items.items.len == 0) return listing;
    const text = Io.Dir.cwd().readFileAlloc(s.io, try std.fs.path.join(a, &.{ s.dir, note_name }), a, .limited(1 << 20)) catch return listing;
    if (!std.mem.startsWith(u8, text, note_head)) return listing;
    var lines = std.mem.splitScalar(u8, text[note_head.len..], '\n');
    const when = std.fmt.parseInt(i64, lines.next() orelse return listing, 10) catch return listing;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, listing);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    var body: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const id = f.next() orelse continue;
        const why = std.meta.stringToEnum(Why, f.next() orelse continue) orelse continue;
        // an item forgotten since is not named
        if (s.find(id) == null) continue;
        n += 1;
        switch (why) {
            .pinned => try body.print(a, "{s}  a lesson: in every prompt\n", .{id}),
            .recent => try body.print(a, "{s}  touched lately: in the part that stays\n", .{id}),
            .relevant => {
                const ws = f.next() orelse "";
                if (ws.len == 0) try body.print(a, "{s}  with the message: close in meaning to it\n", .{id}) else {
                    const list = try std.mem.replaceOwned(u8, a, ws, " ", ", ");
                    try body.print(a, "{s}  with the message, for its words: {s}\n", .{ id, list });
                }
            },
        }
    }
    var tb: [20]u8 = undefined;
    if (n == 0)
        try out.print(a, "\nThe last prompt ({s}) had no items.\n", .{zone.stamp(&tb, when)})
    else
        try out.print(a, "\nThe last prompt ({s}) had {d} item{s}:\n{s}", .{ zone.stamp(&tb, when), n, if (n == 1) "" else "s", body.items });
    return out.items;
}

// ---- tests ----

const t = std.testing;
const sock = @import("sock.zig");
const httpguard = @import("httpguard.zig");
const day: i64 = 86400;
const now: i64 = 1796083200; // 2026-12-01

const Fix = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    store: memory.Store,

    fn init(f: *Fix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator());
        f.store = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(f.arena.allocator(), &.{ dir, "memory" }));
    }

    fn deinit(f: *Fix) void {
        f.store.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn add(f: *Fix, body: []const u8, when: i64) !*memory.Item {
        const r = try f.store.keep(body, when);
        return f.store.find(r.id).?;
    }

    fn file(f: *Fix, name: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(f.arena.allocator(), &.{ f.store.dir, name }), f.arena.allocator(), .unlimited);
    }
};

fn wordsOf(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it: Words = .init(text);
    while (it.next()) |w| try out.append(a, try a.dupe(u8, w));
    return out.items;
}

fn expectWords(text: []const u8, want: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try wordsOf(arena.allocator(), text);
    if (got.len != want.len) std.debug.print("got {any}\n", .{got});
    try t.expectEqual(want.len, got.len);
    for (got, want) |g, w| try t.expectEqualStrings(w, g);
}

test "recall_words_are_lowered_stemmed_and_keep_polish_letters" {
    try expectWords("The owner's FLIGHTS to Oslo, (two parties!) boxes & classes.", &.{ "owner", "flight", "oslo", "two", "party", "box", "class" });
    try expectWords("Zażółć gęślą jaźń — ŁÓDŹ, Kraków; “Spotkanie” w Łodzi…", &.{ "zazolc", "gesla", "jazn", "lodz", "krakow", "spotkanie", "lodzi" });
    // an accent or none: one word ("ß", "æ" and other scripts as they are)
    try expectWords("Kraków krakow CAFÉ Zürich straße", &.{ "krakow", "krakow", "cafe", "zurich", "straße" });
    try expectWords("Standup at 9:30, room 7 🎉 don't", &.{ "standup", "9", "30", "room", "7" });
    // a hash or a key is not a word
    try expectWords("id 0123456789abcdef0123456789abcdef0123456789abcdef0123 end", &.{ "id", "end" });
}

test "recall_ranks_a_relevant_old_item_above_an_irrelevant_recent_one" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const kayak = try f.add("Kayak trip planning in the Norway fjords next summer", now - 300 * day);
    _ = try f.add("Prefers tea to coffee in the morning", now - day);
    _ = try f.add("Standing order: ask before deleting anything", now - 2 * day);
    const fjords = try f.add("Booked a cabin near the fjords for the kayak week; paddles rented", now - 200 * day);
    const found = try search(a, &f.store, "what about my kayaks in Norway?", null);
    try t.expectEqual(2, found.len);
    try t.expectEqual(kayak, found[0]);
    try t.expectEqual(fjords, found[1]);
    // nothing in common: nothing
    try t.expectEqual(0, (try search(a, &f.store, "the and of", null)).len);
    // a word's start finds it ("kaya" → "kayak")
    try t.expectEqual(2, (try search(a, &f.store, "kaya", null)).len);
    const text = try recallText(a, found);
    try t.expect(std.mem.startsWith(u8, text, try std.fmt.allocPrint(a, "- [{s}, memory, saved 2026-02-04] Kayak trip", .{kayak.id})));
}

test "recall_finds_polish_words" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const mama = try f.add("Mama lubi pierogi z kapustą i grzybami", now - 40 * day);
    const lodz = try f.add("Spotkanie w Łodzi w piątek o 10", now - 30 * day);
    _ = try f.add("Prefers tea to coffee", now);
    try t.expectEqual(mama, (try search(a, &f.store, "pierogi z kapustą", null))[0]);
    try t.expectEqual(lodz, (try search(a, &f.store, "ŁODZI", null))[0]);
    try t.expectEqual(lodz, (try search(a, &f.store, "piątek", null))[0]);
    // and in the prompt past the cap, picked for the message
    for (0..4) |i| _ = try f.add(try std.fmt.allocPrint(a, "Filler note {d} on nothing in particular at all", .{i}), now + @as(i64, @intCast(i)));
    const p = try inPrompt(a, &f.store, .{ .max_bytes = 200, .message = "co z kapustą?" });
    var found = false;
    for (p.items, p.why) |it, w| if (it == mama) {
        try t.expectEqual(Why.relevant, w);
        found = true;
    };
    try t.expect(found);
    for (p.items) |it| try t.expect(it != lodz);
}

test "recall_prompt_picks_by_relevance_within_the_cap" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const kayak = try f.add("Kayak trip planning in the Norway fjords next summer", now - 300 * day);
    const tea = try f.add("Prefers tea to coffee in the morning", now - day);
    const order = try f.add("Standing order: ask before deleting anything", now - 2 * day);
    // while all fit they are all in, whatever the message: the part that stays
    const all = kayak.body.len + tea.body.len + order.body.len + 9;
    var p = try inPrompt(a, &f.store, .{ .max_bytes = all, .message = "Is the kayak booked?" });
    try t.expectEqual(3, p.items.len);
    try t.expectEqual(0, p.left_out);
    for (p.why) |w| try t.expectEqual(Why.recent, w);
    try t.expectEqualSlices(*memory.Item, (try f.store.inPrompt(a, all)).items, p.items);
    // past the cap: three quarters for those touched last, and the same
    // as memory.Store.inPrompt without a message
    const room = kayak.body.len + tea.body.len + 6;
    p = try inPrompt(a, &f.store, .{ .max_bytes = room });
    try t.expectEqual(1, p.items.len);
    try t.expectEqual(tea, p.items[0]);
    try t.expectEqual(2, p.left_out);
    try t.expectEqualSlices(*memory.Item, (try f.store.inPrompt(a, room)).items, p.items);
    // a message about the kayak: the old item comes with it, in the last quarter
    p = try inPrompt(a, &f.store, .{ .max_bytes = room, .message = "Is the kayak booked?" });
    try t.expectEqual(2, p.items.len);
    try t.expectEqual(kayak, p.items[0]);
    try t.expectEqual(Why.relevant, p.why[0]);
    try t.expectEqualStrings("kayak", p.words[0][0]);
    try t.expectEqual(tea, p.items[1]);
    try t.expectEqual(Why.recent, p.why[1]);
    const sh = try p.shown(a);
    try t.expectEqual(1, sh.items.len);
    try t.expectEqual(1, sh.tail.len);
    try t.expectEqual(kayak, sh.tail[0]);
    try t.expectEqual(2, sh.left_out);
    // the cap holds: a relevant item that does not fit stays out
    p = try inPrompt(a, &f.store, .{ .max_bytes = tea.body.len + 3, .message = "kayak" });
    try t.expectEqual(0, p.items.len);
    var size: usize = 0;
    p = try inPrompt(a, &f.store, .{ .max_bytes = 600, .message = "kayak norway tea order" });
    for (p.items) |it| size += it.body.len + 3;
    try t.expect(size <= 600);
    // a store far past the cap keeps what the message is about
    for (0..300) |i| _ = try f.add(try std.fmt.allocPrint(a, "Note {d}: groceries list with milk, bread and apples for the week", .{i}), now - @as(i64, @intCast(i)) * 60);
    p = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "the fjords in Norway" });
    try t.expect(p.left_out > 150);
    var kept = false;
    for (p.items, p.why) |it, w| if (it == kayak and w == .relevant) {
        kept = true;
    };
    try t.expect(kept);
    // the part that stays is the same for another message
    const other = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "what is for dinner" });
    try t.expectEqualSlices(*memory.Item, (try other.shown(a)).items, (try p.shown(a)).items);
}

test "recall_pinned_items_are_in_outside_the_cap" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const kayak = try f.add("Kayak trip planning in the Norway fjords next summer", now - 300 * day);
    const tea = try f.add("Prefers tea to coffee in the morning", now - day);
    const order = try f.add("Standing order: ask before deleting anything", now - 200 * day);
    // memory items hold no pin yet
    try t.expect(!pinnedOf(order));
    const docs = try itemDocs(a, &f.store);
    const items = try a.alloc(*memory.Item, docs.len);
    for (docs, items) |d, *it| it.* = d.item;
    const pinned = try a.alloc(bool, docs.len);
    for (items, pinned) |it, *p| p.* = it == order;
    const rels = try relevance(a, docs, "kayak", null);
    // no room at all: the pinned one still, outside the cap
    var p = try choose(a, items, pinned, rels, 0);
    try t.expectEqual(1, p.items.len);
    try t.expectEqual(order, p.items[0]);
    try t.expectEqual(Why.pinned, p.why[0]);
    // room for both others: pinned, and they in the part that stays
    p = try choose(a, items, pinned, rels, kayak.body.len + tea.body.len + 6);
    try t.expectEqual(3, p.items.len);
    try t.expectEqual(0, p.left_out);
    for (p.items, p.why) |it, w| try t.expect((it == order and w == .pinned) or (it != order and w == .recent));
}

test "every_lesson_is_in_the_prompt_whole_and_first_outside_the_cap_in_a_stable_order" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // thirty lessons of about 390 bytes: some 12 KB, past max_bytes
    var lessons: [memory.max_lessons]*memory.Item = undefined;
    for (&lessons, 0..) |*l, i| {
        var body: std.ArrayList(u8) = .empty;
        try body.print(a, "Lesson rule {d}:", .{i});
        while (body.items.len < 385) try body.appendSlice(a, " keep it short");
        const res = try f.store.addLesson(body.items, now - @as(i64, @intCast(i)) * day);
        l.* = f.store.find(res.id).?;
    }
    // and facts, touched after every lesson
    var facts: [10]*memory.Item = undefined;
    for (&facts, 0..) |*x, i| x.* = try f.add(try std.fmt.allocPrint(a, "Fact {d} about the owner's garden and the kayak", .{i}), now + @as(i64, @intCast(i)));
    var p = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "kayak" });
    var lessons_in: usize = 0;
    for (p.items, p.why) |it, w| {
        if (it.lesson) {
            lessons_in += 1;
            try t.expectEqual(Why.pinned, w);
        }
    }
    // every lesson, whole; the facts have max_bytes to themselves
    try t.expectEqual(memory.max_lessons, lessons_in);
    try t.expectEqual(memory.max_lessons + facts.len, p.items.len);
    try t.expectEqual(0, p.left_out);
    // a small cap: every lesson still, the facts within it
    const one = (facts[9].body.len + 3) * 4 / 3 + 2;
    p = try inPrompt(a, &f.store, .{ .max_bytes = one });
    try t.expectEqual(memory.max_lessons + 1, p.items.len);
    try t.expectEqual(facts.len - 1, p.left_out);
    // a lesson touched (said again) moves nothing: the lessons in id order
    const before = try a.dupe(*memory.Item, p.items[0..memory.max_lessons]);
    try t.expect((try f.store.addLesson(lessons[29].body, now + 100)).merged);
    p = try inPrompt(a, &f.store, .{ .max_bytes = one });
    try t.expectEqualSlices(*memory.Item, before, p.items[0..memory.max_lessons]);
    // the listing's own pick agrees
    const plain = try f.store.inPrompt(a, one);
    try t.expectEqual(memory.max_lessons + 1, plain.items.len);
}

test "recall_index_is_a_plain_file_rebuilt_after_a_change_or_deletion" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const kayak = try f.add("Kayak trip to the Norway fjords", now - 10 * day);
    _ = try f.add("Prefers tea to coffee", now - day);
    _ = try itemDocs(a, &f.store);
    const first = try f.file(index_name);
    try t.expect(std.mem.startsWith(u8, first, index_head));
    try t.expect(std.mem.indexOf(u8, first, "\tfjord:1 kayak:1 norway:1 trip:1\n") != null);
    // read again unchanged: the same file
    _ = try itemDocs(a, &f.store);
    try t.expectEqualStrings(first, try f.file(index_name));
    // an item changed behind its back (its file edited): its line is made again
    const kayak_id = try a.dupe(u8, kayak.id);
    var d = try Io.Dir.cwd().openDir(t.io, f.store.dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.md", .{kayak_id}), .data = "id: x\ncreated: 2026-11-21T00:00:00Z\ntouched: 2026-11-21T00:00:00Z\n---\nCanoe trip to Sweden\n" });
    var s2 = try memory.Store.load(t.allocator, t.io, f.store.dir);
    defer s2.deinit();
    try t.expectEqual(0, (try search(a, &s2, "kayak", null)).len);
    try t.expectEqualStrings(kayak_id, (try search(a, &s2, "canoe sweden", null))[0].id);
    try t.expect(std.mem.indexOf(u8, try f.file(index_name), "kayak") == null);
    // forgotten: out of the index too
    try t.expect(try s2.forget(kayak_id));
    try t.expectEqual(0, (try search(a, &s2, "canoe", null)).len);
    try t.expect(std.mem.indexOf(u8, try f.file(index_name), kayak_id) == null);
    // the index deleted, or spoiled: made again, the same
    const good = try f.file(index_name);
    try d.deleteFile(t.io, index_name);
    try t.expectEqual(1, (try search(a, &s2, "tea", null)).len);
    try t.expectEqualStrings(good, try f.file(index_name));
    try d.writeFile(t.io, .{ .sub_path = index_name, .data = "harness memory index 1\nnonsense\tzz\n" });
    try t.expectEqual(1, (try search(a, &s2, "coffee", null)).len);
    try t.expectEqualStrings(good, try f.file(index_name));
    // and never read as an item
    var s3 = try memory.Store.load(t.allocator, t.io, f.store.dir);
    defer s3.deinit();
    try t.expectEqual(1, s3.items.items.len);
}

test "recall_keeps_each_stores_items_to_itself" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    _ = try f.add("The owner's bank PIN hint is the cat's birthday", now - day);
    // a member's memory is a folder of its own, with an index of its own
    const home = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
    var member = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ home, "member-memory", "anna" }));
    defer member.deinit();
    _ = try member.add("Anna takes the 7:40 bus to school", now);
    try t.expectEqual(0, (try search(a, &member, "bank PIN hint", null)).len);
    try t.expectEqual(0, (try search(a, &f.store, "bus school", null)).len);
    const mp = try inPrompt(a, &member, .{ .max_bytes = 8000, .message = "bank PIN birthday", .note = true });
    try t.expectEqual(1, mp.items.len);
    try t.expect(std.mem.indexOf(u8, mp.items[0].body, "bus") != null);
    const mine = try f.file(index_name);
    try t.expect(std.mem.indexOf(u8, mine, "bus") == null);
    // where others read: no folder, nothing found, nothing written
    var none: memory.Store = .{ .gpa = t.allocator, .io = t.io, .dir = &.{} };
    try t.expectEqual(0, (try search(a, &none, "bank PIN", null)).len);
    try t.expectEqual(0, (try inPrompt(a, &none, .{ .max_bytes = 8000, .message = "bank", .note = true })).items.len);
    var lock: Io.Mutex = .init;
    try t.expect(embedFor(a, t.io, &none, &lock, .{ .url = "http://127.0.0.1:9", .model = "m" }, "bank", .{}) == null);
}

test "recall_memory_command_says_what_the_last_prompt_got" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const kayak = try f.add("Kayak trip planning in the Norway fjords next summer", now - 300 * day);
    const tea = try f.add("Prefers tea to coffee in the morning", now - day);
    _ = try f.add("Standing order: ask before deleting anything", now - 2 * day);
    // a private turn writes nothing
    _ = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "kayak norway" });
    try t.expectEqualStrings(try f.store.render(a, 8000, .{}), try render(a, &f.store, 8000, .{}));
    _ = try inPrompt(a, &f.store, .{ .max_bytes = kayak.body.len + tea.body.len + 6, .message = "kayak norway", .note = true });
    const shown = try render(a, &f.store, 8000, .{});
    try t.expect(std.mem.indexOf(u8, shown, ") had 2 items:\n") != null);
    try t.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(a, "{s}  with the message, for its words: kayak, norway\n", .{kayak.id})) != null);
    try t.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(a, "{s}  touched lately: in the part that stays\n", .{tea.id})) != null);
}

test "recall_memory_command_says_so_when_the_last_prompt_had_no_item" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // a prompt made while memory was empty, then an item saved
    _ = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "hello", .note = true });
    _ = try f.add("Prefers tea to coffee in the morning", now - day);
    const shown = try render(a, &f.store, 8000, .{});
    // a sentence, not a heading with nothing under it
    try t.expect(std.mem.endsWith(u8, shown, ") had no items.\n"));
    try t.expect(std.mem.indexOf(u8, shown, "had 0 items") == null);
}

/// A stand-in for an OpenAI-compatible /v1/embeddings service: a text's
/// vector says how much it is about boats, about food, and a little of
/// anything.
pub const Stand = struct {
    io: Io,
    listener: sock.Listener,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),
    inputs: std.atomic.Value(u32) = .init(0),
    /// Set: it answers 500.
    fail: std.atomic.Value(bool) = .init(false),
    /// Set: it answers nothing until it is stopped.
    hang: std.atomic.Value(bool) = .init(false),
    /// Every text it was sent, a line each.
    texts: std.ArrayList(u8) = .empty,
    mutex: Io.Mutex = .init,

    pub fn start(io: Io) !*Stand {
        const s = try t.allocator.create(Stand);
        s.* = .{ .io = io, .listener = try sock.Listener.open(0) };
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
        return s;
    }

    pub fn stop(s: *Stand) void {
        s.stopping.store(true, .release);
        if (sock.connect(s.io, "127.0.0.1", s.listener.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        if (s.thread) |th| th.join();
        s.listener.close();
        s.texts.deinit(t.allocator);
        t.allocator.destroy(s);
    }

    pub fn url(s: *Stand, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{s.listener.port});
    }

    fn loop(s: *Stand) void {
        while (true) {
            const conn = s.listener.accept() catch {
                if (s.stopping.load(.acquire)) return;
                continue;
            };
            if (s.stopping.load(.acquire)) {
                sock.closeHandle(conn);
                return;
            }
            s.serve(conn);
        }
    }

    fn serve(s: *Stand, conn: sock.Handle) void {
        defer sock.closeHandle(conn);
        var rbuf: [64 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(s.io, conn, &rbuf, &wbuf, 5000);
        var hs = httpguard.Server.init(&sk.reader, &sk.writer);
        while (true) {
            var req = hs.receiveHead() catch return;
            var arena: std.heap.ArenaAllocator = .init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var body_buf: [8192]u8 = undefined;
            const body = httpguard.readAll(&req, a, &body_buf, 16 << 20) catch return;
            _ = s.calls.fetchAdd(1, .acq_rel);
            while (s.hang.load(.acquire) and !s.stopping.load(.acquire)) s.io.sleep(.fromMilliseconds(5), .awake) catch {};
            if (s.fail.load(.acquire)) {
                req.respond("{\"error\":\"down\"}", .{ .status = .internal_server_error }) catch return;
                continue;
            }
            const v = jv.parse(a, body);
            const inputs = jv.arr(jv.get(v, "input")) orelse &.{};
            {
                s.mutex.lockUncancelable(s.io);
                defer s.mutex.unlock(s.io);
                for (inputs) |x| {
                    s.texts.appendSlice(t.allocator, jv.str(x) orelse "") catch {};
                    s.texts.append(t.allocator, '\n') catch {};
                }
            }
            var out: std.ArrayList(u8) = .empty;
            out.appendSlice(a, "{\"data\":[") catch return;
            for (inputs, 0..) |x, i| {
                _ = s.inputs.fetchAdd(1, .acq_rel);
                const text = std.ascii.allocLowerString(a, jv.str(x) orelse "") catch return;
                var boats: f32 = 0;
                for ([_][]const u8{ "kayak", "canoe", "paddl", "boat", "fjord", "rowing" }) |w| if (std.mem.indexOf(u8, text, w) != null) {
                    boats += 1;
                };
                var food: f32 = 0;
                for ([_][]const u8{ "pierogi", "dinner", "soup", "cook", "lunch" }) |w| if (std.mem.indexOf(u8, text, w) != null) {
                    food += 1;
                };
                out.print(a, "{s}{{\"object\":\"embedding\",\"index\":{d},\"embedding\":[{d},{d},0.1]}}", .{ if (i > 0) "," else "", i, boats, food }) catch return;
            }
            out.appendSlice(a, "],\"model\":\"stand-in\"}") catch return;
            req.respond(out.items, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} }) catch return;
        }
    }
};

test "recall_embeddings_mix_meaning_into_the_ranking" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} stand-in-model", .{try stand.url(a)}), null);
    try t.expect(o.on());
    // no word in common with the question, close in meaning
    const kayak = try f.add("Kayak trip to the Norway fjords", now - 300 * day);
    const tea = try f.add("Prefers tea to coffee in the morning", now - day);
    const order = try f.add("Standing order: ask before deleting anything", now - 2 * day);
    var lock: Io.Mutex = .init;
    const near = embedFor(a, t.io, &f.store, &lock, o, "Should I rent a canoe for the holiday?", .{}).?;
    try t.expectEqual(1, stand.calls.load(.acquire));
    try t.expectEqual(4, stand.inputs.load(.acquire));
    // words alone find nothing; with meaning, the kayak
    try t.expectEqual(0, (try search(a, &f.store, "Should I rent a canoe for the holiday?", null)).len);
    const found = try search(a, &f.store, "Should I rent a canoe for the holiday?", &near);
    try t.expectEqual(kayak, found[0]);
    // and in the prompt: the kayak first, though touched longest ago
    const p = try inPrompt(a, &f.store, .{ .max_bytes = kayak.body.len + tea.body.len + 6, .message = "Should I rent a canoe for the holiday?", .near = &near });
    try t.expectEqual(kayak, p.items[0]);
    try t.expectEqual(Why.relevant, p.why[0]);
    try t.expect(p.items[1] == tea);
    _ = order;
    // vectors kept as plain lines next to the items
    const vf = try f.file(vectors_name);
    try t.expect(std.mem.startsWith(u8, vf, "harness memory vectors 1 stand-in-model\n"));
    try t.expect(std.mem.indexOf(u8, vf, try std.fmt.allocPrint(a, "{s}\t", .{kayak.id})) != null);
    // the next turn asks only for the message's vector
    _ = embedFor(a, t.io, &f.store, &lock, o, "dinner plans", .{}).?;
    try t.expectEqual(5, stand.inputs.load(.acquire));
    // a changed item gets a new one; another model's vectors are not used
    _ = try f.add("Pierogi for dinner on Friday", now);
    _ = embedFor(a, t.io, &f.store, &lock, o, "lunch", .{}).?;
    try t.expectEqual(7, stand.inputs.load(.acquire));
    const other: Options = .of(try std.fmt.allocPrint(a, "{s} other-model", .{try stand.url(a)}), null);
    _ = embedFor(a, t.io, &f.store, &lock, other, "lunch", .{}).?;
    try t.expectEqual(12, stand.inputs.load(.acquire));
    // the service down: no vectors, the words alone rank
    const down: Options = .of("http://127.0.0.1:1/v1 m", null);
    try t.expect(embedFor(a, t.io, &f.store, &lock, down, "kayak", .{}) == null);
}

test "recall_calls_no_service_without_the_setting" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    _ = try f.add("Kayak trip to the Norway fjords", now - 300 * day);
    var lock: Io.Mutex = .init;
    for ([_][]const u8{ "", "off", "off stand-in", try stand.url(a) }) |setting| {
        const o: Options = .of(setting, "key");
        try t.expect(!o.on());
        try t.expect(embedFor(a, t.io, &f.store, &lock, o, "canoe", .{}) == null);
    }
    _ = try inPrompt(a, &f.store, .{ .max_bytes = 8000, .message = "canoe" });
    _ = try search(a, &f.store, "canoe", null);
    try t.expectEqual(0, stand.calls.load(.acquire));
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, try std.fs.path.join(a, &.{ f.store.dir, vectors_name }), .{}));
    // what the setting takes
    try t.expect(validSetting("http://127.0.0.1:11434/v1 nomic-embed-text"));
    try t.expect(validSetting("https://api.example.com/v1 text-embedding-3-small"));
    try t.expect(validSetting("off"));
    try t.expect(!validSetting("http://127.0.0.1:11434/v1"));
    try t.expect(!validSetting("ftp://x.example.com m"));
    try t.expect(!validSetting("http://127.0.0.1:11434/v1 a b"));
}

test "recall_embeddings_send_hidden_values_as_their_labels_and_start_over_when_the_list_changes" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} stand-in-model", .{try stand.url(a)}), null);
    _ = try f.add("Jan Kowalski rents a kayak in June", now - day);
    _ = try f.add("Prefers tea to coffee", now);
    var lock: Io.Mutex = .init;
    const hidden = try hide_mod.listed(a, &.{"Jan Kowalski"});
    _ = embedFor(a, t.io, &f.store, &lock, o, "Did jan kowalski book the kayak?", .{ .hide = hidden }).?;
    try t.expectEqual(3, stand.inputs.load(.acquire));
    try t.expect(std.ascii.findIgnoreCase(stand.texts.items, "kowalski") == null);
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "[hidden-1] rents a kayak") != null);
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "Did [hidden-1] book") != null);
    // the same list: the message's vector only
    _ = embedFor(a, t.io, &f.store, &lock, o, "kayak", .{ .hide = hidden }).?;
    try t.expectEqual(4, stand.inputs.load(.acquire));
    // another list: every item again (its labels stand for other values)
    const other = try hide_mod.listed(a, &.{ "Ola", "Jan Kowalski" });
    _ = embedFor(a, t.io, &f.store, &lock, o, "kayak", .{ .hide = other }).?;
    try t.expectEqual(7, stand.inputs.load(.acquire));
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "[hidden-2] rents a kayak") != null);
    // none: again, as written
    _ = embedFor(a, t.io, &f.store, &lock, o, "kayak", .{}).?;
    try t.expectEqual(10, stand.inputs.load(.acquire));
}

test "recall_embeddings_wait_after_a_failure_and_end_at_a_stop" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} wait-model", .{try stand.url(a)}), null);
    _ = try f.add("Kayak trip to the Norway fjords", now - day);
    var lock: Io.Mutex = .init;
    // a failure: no call again for a while, not one each turn
    stand.fail.store(true, .release);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "canoe", .{}) == null);
    try t.expectEqual(1, stand.calls.load(.acquire));
    stand.fail.store(false, .release);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "canoe", .{}) == null);
    try t.expectEqual(1, stand.calls.load(.acquire));
    // that while over: asked again
    down_until.store(0, .release);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "canoe", .{}) != null);
    try t.expectEqual(2, stand.calls.load(.acquire));
    // the run stopped: nothing is asked, and no wait is noted
    var stop: std.atomic.Value(bool) = .init(true);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "paddles", .{ .stop = &stop }) == null);
    try t.expectEqual(2, stand.calls.load(.acquire));
    stop.store(false, .release);
    // stopped while the service is silent: the call ends soon after
    stand.hang.store(true, .release);
    const Stopper = struct {
        fn later(flag: *std.atomic.Value(bool)) void {
            t.io.sleep(.fromMilliseconds(100), .awake) catch {};
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.later, .{&stop});
    const started = Io.Clock.awake.now(t.io);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "rowing", .{ .stop = &stop }) == null);
    const ms = started.durationTo(Io.Clock.awake.now(t.io)).toMilliseconds();
    th.join();
    stand.hang.store(false, .release);
    if (ms >= 4000) std.debug.print("a stopped call took {d} ms\n", .{ms});
    try t.expect(ms < 4000);
    // a stop is no failure of the service
    stop.store(false, .release);
    try t.expect(embedFor(a, t.io, &f.store, &lock, o, "canoe", .{ .stop = &stop }) != null);
}

test "recall_embeddings_send_nothing_unencrypted_to_another_computer" {
    // http:// to another computer: off, with a key or without (the items
    // and messages would cross the network unencrypted)
    try t.expect(!Options.of("http://192.168.1.20:11434/v1 nomic-embed-text", "sk-key").on());
    try t.expect(!Options.of("http://embed.example.com/v1 m", "sk-key").on());
    try t.expect(!Options.of("http://192.168.1.20:11434/v1 m", null).on());
    try t.expect(Options.of("http://192.168.1.20:11434/v1 m", null).inTheClear());
    // https, or this computer: on
    try t.expect(Options.of("https://api.example.com/v1 m", "sk-key").on());
    try t.expect(Options.of("https://192.168.1.20/v1 m", null).on());
    try t.expect(Options.of("http://127.0.0.1:11434/v1 m", "sk-key").on());
    try t.expect(Options.of("http://localhost:11434/v1 m", null).on());
    try t.expect(Options.of("http://[::1]:11434/v1 m", "sk-key").on());
    try t.expect(!Options.of("https://api.example.com/v1 m", "sk-key").inTheClear());
}

test "recall_forgetting_an_item_takes_it_out_of_the_index_and_vectors_at_once" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} stand-in-model", .{try stand.url(a)}), null);
    const secret = try f.add("The safe's code hint is grandma's street", now - day);
    _ = try f.add("Prefers tea to coffee", now);
    var lock: Io.Mutex = .init;
    _ = embedFor(a, t.io, &f.store, &lock, o, "tea", .{}).?;
    _ = try itemDocs(a, &f.store);
    const id = try a.dupe(u8, secret.id);
    try t.expect(std.mem.indexOf(u8, try f.file(index_name), "grandma") != null);
    try t.expect(std.mem.indexOf(u8, try f.file(vectors_name), id) != null);
    try t.expect(try f.store.forget(id));
    // no search since: the files hold nothing of it already
    const index = try f.file(index_name);
    try t.expect(std.mem.indexOf(u8, index, id) == null);
    try t.expect(std.mem.indexOf(u8, index, "grandma") == null);
    try t.expect(std.mem.indexOf(u8, index, "coffee") != null);
    const vectors = try f.file(vectors_name);
    try t.expect(std.mem.indexOf(u8, vectors, id) == null);
    try t.expect(std.mem.startsWith(u8, vectors, "harness memory vectors 1 stand-in-model\n"));
    // and the rest is not asked for again
    const before = stand.inputs.load(.acquire);
    _ = embedFor(a, t.io, &f.store, &lock, o, "tea", .{}).?;
    try t.expectEqual(before + 1, stand.inputs.load(.acquire));
}

test "recall_finds_chinese_japanese_and_thai_text_without_spaces" {
    // a run of such letters is its pairs of letters; one alone is itself
    try expectWords("東京タワー", &.{ "東京", "京タ", "タワ", "ワー" });
    try expectWords("Tokyo東京 2026 猫", &.{ "tokyo", "東京", "2026", "猫" });
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const zh = try f.add("我们下周去北京看长城然后坐高铁到上海参加朋友的婚礼", now - 30 * day);
    const ja = try f.add("来週は東京で友達の結婚式に出席します新幹線で大阪にも行きます", now - 20 * day);
    const th = try f.add("พรุ่งนี้ฉันจะไปเชียงใหม่กับครอบครัวเพื่อเที่ยวดอยสุเทพ", now - 10 * day);
    _ = try f.add("Prefers tea to coffee", now);
    try t.expectEqual(zh, (try search(a, &f.store, "长城", null))[0]);
    try t.expectEqual(zh, (try search(a, &f.store, "上海的婚礼", null))[0]);
    try t.expectEqual(ja, (try search(a, &f.store, "結婚式はいつ?", null))[0]);
    try t.expectEqual(th, (try search(a, &f.store, "เชียงใหม่", null))[0]);
    try t.expectEqual(0, (try search(a, &f.store, "広島", null)).len);
}

test "recall_index_of_an_older_version_is_made_again" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const zh = try f.add("我们下周去北京看长城然后坐高铁到上海参加朋友的婚礼", now - 30 * day);
    _ = try f.add("Prefers tea to coffee", now);
    _ = try itemDocs(a, &f.store);
    // as harness before this one wrote it: its first line, and no words
    // for a long run of Chinese
    const cur = try f.file(index_name);
    var old: std.ArrayList(u8) = .empty;
    try old.appendSlice(a, "harness memory index 1\n");
    var lines = std.mem.splitScalar(u8, cur[std.mem.indexOfScalar(u8, cur, '\n').? + 1 ..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, zh.id)) {
            var parts = std.mem.splitScalar(u8, line, '\t');
            try old.print(a, "{s}\t{s}\t0\t\n", .{ parts.next().?, parts.next().? });
        } else try old.print(a, "{s}\n", .{line});
    }
    var d = try Io.Dir.cwd().openDir(t.io, f.store.dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = index_name, .data = old.items });
    try t.expectEqual(zh, (try search(a, &f.store, "长城", null))[0]);
    try t.expect(!std.mem.startsWith(u8, try f.file(index_name), "harness memory index 1\n"));
}

test "recall_one_chinese_or_japanese_letter_finds_the_items_that_have_it" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const ja = try f.add("猫が好き", now - 3 * day);
    const zh = try f.add("我喜欢猫和狗", now - 2 * day);
    _ = try f.add("Prefers tea to coffee", now);
    const found = try search(a, &f.store, "猫", null);
    try t.expectEqual(2, found.len);
    try t.expect((found[0] == ja and found[1] == zh) or (found[0] == zh and found[1] == ja));
    // at the end of a run too
    try t.expectEqual(zh, (try search(a, &f.store, "狗", null))[0]);
    try t.expectEqual(0, (try search(a, &f.store, "鳥", null)).len);
}

test "recall_embeddings_hide_values_before_cutting_the_text" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} cut-model", .{try stand.url(a)}), null);
    // the value across the 8000th byte
    var long: std.ArrayList(u8) = .empty;
    for (0..7990) |_| try long.append(a, 'x');
    try long.appendSlice(a, " Jan Kowalski called");
    _ = try f.add(long.items, now);
    var lock: Io.Mutex = .init;
    const hidden = try hide_mod.listed(a, &.{"Jan Kowalski"});
    _ = embedFor(a, t.io, &f.store, &lock, o, long.items, .{ .hide = hidden }).?;
    try t.expectEqual(2, stand.inputs.load(.acquire));
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "Jan") == null);
    try t.expect(std.mem.indexOf(u8, stand.texts.items, " [hid") != null);
}

test "recall_items_kept_from_embeddings_are_never_sent" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const stand = try Stand.start(t.io);
    defer stand.stop();
    const o: Options = .of(try std.fmt.allocPrint(a, "{s} stand-in-model", .{try stand.url(a)}), null);
    const kept = try f.add("The door code hint is the kayak's colour", now - day);
    _ = try f.add("Prefers tea to coffee", now);
    try f.store.keepFromEmbeddings(kept);
    var lock: Io.Mutex = .init;
    _ = embedFor(a, t.io, &f.store, &lock, o, "tea", .{}).?;
    try t.expectEqual(2, stand.inputs.load(.acquire));
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "door code") == null);
    try t.expect(std.mem.indexOf(u8, try f.file(vectors_name), kept.id) == null);
    // so it stays, read again from its file
    var again = try memory.Store.load(t.allocator, t.io, f.store.dir);
    defer again.deinit();
    _ = embedFor(a, t.io, &again, &lock, o, "kayak", .{}).?;
    try t.expectEqual(3, stand.inputs.load(.acquire));
    try t.expect(std.mem.indexOf(u8, stand.texts.items, "door code") == null);
    // words still find it
    try t.expectEqual(1, (try search(a, &again, "door code", null)).len);
}
