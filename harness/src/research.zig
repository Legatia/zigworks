//! Deep research, the parts that need no network and no model: which pages
//! to read next, whether a claim is new, whether a quote is really on its
//! page, whether a report's citations point at sources that were read, and
//! the source list harness writes itself.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Where a result was seen: the engine, the wording sent to it, the
/// sub-question (index) and the rank (1 is the top) on its result list.
pub const Seen = struct { engine: []const u8, wording: []const u8, sub: u32, rank: u32 };

pub const Status = enum { found, read, failed, refused, skipped_domain, skipped_budget };

pub const Source = struct {
    id: u32,
    url: []const u8,
    title: []const u8,
    domain: []const u8,
    seen: []const Seen,
    status: Status,
    why: []const u8,
    text: []const u8 = "",
};

pub const Claim = struct { sub: u32, text: []const u8, quote: []const u8, source: u32 };

const tracking_exact = [_][]const u8{ "gclid", "fbclid", "ref", "ref_src" };

fn isTracking(param: []const u8) bool {
    const name = param[0 .. std.mem.indexOfScalar(u8, param, '=') orelse param.len];
    if (std.ascii.startsWithIgnoreCase(name, "utm_") or std.ascii.startsWithIgnoreCase(name, "mc_")) return true;
    for (tracking_exact) |x| if (std.ascii.eqlIgnoreCase(name, x)) return true;
    return false;
}

/// What follows the scheme's "://", when `url` starts with one.
fn afterScheme(url: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, url, "://") orelse return url;
    if (std.mem.indexOfAny(u8, url[0..i], "/?#") != null) return url;
    return url[i + 3 ..];
}

/// The authority at the start of `rest` (what follows "://"): up to the
/// first "/", "?" or "#".
fn authorityOf(rest: []const u8) []const u8 {
    return rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
}

/// The host of `auth` (an authority) as written: no userinfo, no port.
fn hostIn(auth_in: []const u8) []const u8 {
    var auth = auth_in;
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |i| auth = auth[i + 1 ..];
    if (auth.len > 0 and auth[0] == '[') {
        const close = std.mem.indexOfScalar(u8, auth, ']') orelse return auth;
        return auth[0 .. close + 1];
    }
    return auth[0 .. std.mem.indexOfScalar(u8, auth, ':') orelse auth.len];
}

fn hostOf(url: []const u8) []const u8 {
    return hostIn(authorityOf(afterScheme(url)));
}

/// The address in one spelling: scheme and host lower-case, no fragment, no
/// default port, no userinfo, an empty path as "/", and the tracking
/// parameters (utm_*, gclid, fbclid, mc_*, ref, ref_src) dropped. Only http and https; null for
/// anything else or when it can't be built.
pub fn normalizeUrl(arena: Allocator, raw: []const u8) ?[]const u8 {
    return normalize(arena, raw) catch null;
}

fn normalize(arena: Allocator, raw: []const u8) !?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.indexOf(u8, text, "://") orelse return null;
    const https = std.ascii.eqlIgnoreCase(text[0..sep], "https");
    if (!https and !std.ascii.eqlIgnoreCase(text[0..sep], "http")) return null;
    var rest = text[sep + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '#')) |i| rest = rest[0..i];
    const auth = authorityOf(rest);
    const tail = rest[auth.len..];
    if (std.mem.indexOfAny(u8, auth, " \t\r\n") != null) return null;
    const host = hostIn(auth);
    if (host.len == 0) return null;
    const hostport = if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| auth[at + 1 ..] else auth;
    const port = hostport[host.len..]; // ":8080" or ""

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, if (https) "https://" else "http://");
    for (host) |c| try out.append(arena, std.ascii.toLower(c));
    if (port.len > 1 and !std.mem.eql(u8, port, if (https) ":443" else ":80")) try out.appendSlice(arena, port);
    const q = std.mem.indexOfScalar(u8, tail, '?');
    const path = tail[0 .. q orelse tail.len];
    try out.appendSlice(arena, if (path.len == 0) "/" else path);
    if (q) |qi| {
        var first = true;
        var it = std.mem.splitScalar(u8, tail[qi + 1 ..], '&');
        while (it.next()) |p| {
            if (p.len == 0 or isTracking(p)) continue;
            try out.append(arena, if (first) '?' else '&');
            try out.appendSlice(arena, p);
            first = false;
        }
    }
    return try out.toOwnedSlice(arena);
}

/// The site an address belongs to, approximated as the host without a
/// leading "www.". There is no public-suffix list in phase 1, so
/// "a.example.co.uk" and "b.example.co.uk" count as two domains. It returns
/// a slice of `url`, so pass an address from `normalizeUrl` (its host is
/// already lower-case); `DomainCounts` folds case itself.
pub fn domainOf(url: []const u8) []const u8 {
    const host = hostOf(url);
    if (host.len > 4 and std.ascii.eqlIgnoreCase(host[0..4], "www.")) return host[4..];
    return host;
}

/// Page reads used per domain over the whole run, against one limit.
pub const DomainCounts = struct {
    gpa: Allocator,
    limit: u32,
    used: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(gpa: Allocator, limit: u32) DomainCounts {
        return .{ .gpa = gpa, .limit = limit };
    }

    pub fn deinit(d: *DomainCounts) void {
        var it = d.used.keyIterator();
        while (it.next()) |k| d.gpa.free(k.*);
        d.used.deinit(d.gpa);
        d.* = undefined;
    }

    fn key(buf: []u8, domain: []const u8) []const u8 {
        if (domain.len > buf.len) return domain;
        return std.ascii.lowerString(buf, domain);
    }

    pub fn left(d: *const DomainCounts, domain: []const u8) u32 {
        var buf: [256]u8 = undefined;
        const n = d.used.get(key(&buf, domain)) orelse 0;
        return d.limit -| n;
    }

    /// Uses one read of the domain; false (and nothing used) when none is left.
    pub fn take(d: *DomainCounts, domain: []const u8) !bool {
        if (d.left(domain) == 0) return false;
        var buf: [256]u8 = undefined;
        const k = key(&buf, domain);
        if (d.used.getPtr(k)) |n| {
            n.* += 1;
        } else {
            try d.used.put(d.gpa, try d.gpa.dupe(u8, k), 1);
        }
        return true;
    }
};

const Entry = struct { idx: usize, rank: u32 };
const Slot = struct { wording: []const u8, engine: []const u8, entries: std.ArrayList(Entry) = .empty, reads: u32 = 0 };

/// Wordings turn fastest, then engines: (w1,e1), (w2,e1), ..., (w1,e2), ...
fn slotLess(_: void, a: Slot, b: Slot) bool {
    return switch (std.mem.order(u8, a.engine, b.engine)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.wording, b.wording) == .lt,
    };
}

const deep_rank = 10;

/// What to read next, without the model: up to `per_round` of the sources
/// still `found`, as ids. Round-robin over the sub-questions, then over each
/// one's wordings, then engines (the wording turns fastest). A round starts
/// at the slot of each sub-question with the fewest sources already read, so
/// later rounds reach the wordings the earlier ones did not. A domain with no reads left is skipped (and
/// each pick uses one of its reads). At least deep_share_num/deep_share_den
/// of the round (rounded up) comes from results ranked past 10, when that
/// many exist; the rest is filled from any rank. Within a slot the result
/// seen most often goes first.
pub fn choose(arena: Allocator, sources: []Source, subs: u32, per_round: u32, per_domain_left: *DomainCounts, deep_share_num: u32, deep_share_den: u32) ![]u32 {
    const slots = try arena.alloc(std.ArrayList(Slot), subs);
    for (slots) |*s| s.* = .empty;
    for (sources, 0..) |s, idx| {
        if (s.status != .found) continue;
        for (s.seen) |sn| {
            if (sn.sub >= subs) continue;
            const list = &slots[sn.sub];
            var slot: ?*Slot = null;
            for (list.items) |*x| {
                if (std.mem.eql(u8, x.wording, sn.wording) and std.mem.eql(u8, x.engine, sn.engine)) slot = x;
            }
            if (slot == null) {
                try list.append(arena, .{ .wording = sn.wording, .engine = sn.engine });
                slot = &list.items[list.items.len - 1];
            }
            try slot.?.entries.append(arena, .{ .idx = idx, .rank = sn.rank });
        }
    }
    for (slots) |*list| {
        std.mem.sort(Slot, list.items, {}, slotLess);
        for (list.items) |*slot| std.mem.sort(Entry, slot.entries.items, @as([]const Source, sources), struct {
            fn less(srcs: []const Source, a: Entry, b: Entry) bool {
                const na = srcs[a.idx].seen.len;
                const nb = srcs[b.idx].seen.len;
                if (na != nb) return na > nb;
                return a.rank < b.rank;
            }
        }.less);
    }

    // fairness across calls, from the sources' statuses alone
    const start = try arena.alloc(usize, subs);
    @memset(start, 0);
    for (sources) |s| {
        if (s.status != .read) continue;
        for (s.seen) |sn| {
            if (sn.sub >= subs) continue;
            for (slots[sn.sub].items) |*x| {
                if (std.mem.eql(u8, x.wording, sn.wording) and std.mem.eql(u8, x.engine, sn.engine)) x.reads += 1;
            }
        }
    }
    for (slots, 0..) |list, sub| {
        for (list.items, 0..) |x, i| {
            if (x.reads < list.items[start[sub]].reads) start[sub] = i;
        }
    }

    const picked = try arena.alloc(bool, sources.len);
    @memset(picked, false);
    const cursor = try arena.alloc(usize, subs);
    var out: std.ArrayList(u32) = .empty;

    const quota: u32 = if (deep_share_den == 0) 0 else @min(per_round, (per_round * deep_share_num + deep_share_den - 1) / deep_share_den);
    const passes = [_]struct { deep: bool, stop_at: u32 }{ .{ .deep = true, .stop_at = quota }, .{ .deep = false, .stop_at = per_round } };
    @memcpy(cursor, start); // once: the fill pass goes on where the deep pass stopped
    for (passes) |pass| {
        var progress = true;
        while (progress and out.items.len < pass.stop_at) {
            progress = false;
            for (slots, 0..) |list, sub| {
                if (out.items.len >= pass.stop_at) break;
                var tried: usize = 0;
                while (tried < list.items.len) : (tried += 1) {
                    const at = (cursor[sub] + tried) % list.items.len;
                    const e = nextEntry(sources, list.items[at].entries.items, picked, per_domain_left, pass.deep) orelse continue;
                    if (!try per_domain_left.take(sources[e.idx].domain)) continue;
                    picked[e.idx] = true;
                    try out.append(arena, sources[e.idx].id);
                    cursor[sub] = at + 1;
                    progress = true;
                    break;
                }
            }
        }
    }
    return out.toOwnedSlice(arena);
}

fn nextEntry(sources: []const Source, entries: []const Entry, picked: []const bool, dc: *const DomainCounts, deep: bool) ?Entry {
    for (entries) |e| {
        if (picked[e.idx]) continue;
        if (deep and e.rank <= deep_rank) continue;
        if (dc.left(sources[e.idx].domain) == 0) continue;
        return e;
    }
    return null;
}

/// Page and quote text on one footing, byte by byte: whitespace runs
/// (ASCII and the no-break space) become one space, and none at the ends;
/// curly quotes and apostrophes and en and em dashes become ASCII; ASCII
/// letters are lower-cased. Nothing else changes: punctuation stays.
const Norm = struct {
    s: []const u8,
    i: usize = 0,

    fn init(s: []const u8) Norm {
        var n: Norm = .{ .s = s };
        n.skipSpace();
        return n;
    }

    fn spaceLen(n: Norm) usize {
        if (n.i >= n.s.len) return 0;
        switch (n.s[n.i]) {
            ' ', '\t', '\n', '\r', 0x0b, 0x0c => return 1,
            0xC2 => if (n.i + 1 < n.s.len and n.s[n.i + 1] == 0xA0) return 2,
            else => {},
        }
        return 0;
    }

    fn skipSpace(n: *Norm) void {
        while (true) {
            const l = n.spaceLen();
            if (l == 0) return;
            n.i += l;
        }
    }

    fn next(n: *Norm) ?u8 {
        if (n.i >= n.s.len) return null;
        if (n.spaceLen() > 0) {
            n.skipSpace();
            if (n.i >= n.s.len) return null; // trailing space
            return ' ';
        }
        const c = n.s[n.i];
        if (c == 0xE2 and n.i + 2 < n.s.len and n.s[n.i + 1] == 0x80) {
            const r: ?u8 = switch (n.s[n.i + 2]) {
                0x98, 0x99 => '\'',
                0x9C, 0x9D => '"',
                0x93, 0x94 => '-',
                else => null,
            };
            if (r) |x| {
                n.i += 3;
                return x;
            }
        }
        n.i += 1;
        return std.ascii.toLower(c);
    }
};

const min_quote = 20;

/// Whether `quote` stands in `page_text`, compared whitespace-collapsed,
/// ASCII-case-folded, with curly quotes and en/em dashes as ASCII, and with
/// every other character as it is (punctuation kept; no folding beyond
/// ASCII). A quote under 20 characters (after that folding) never counts.
/// A quote that starts or ends in a letter or digit must not cut into a
/// longer word or number on the page ("likely" in "unlikely", "25" in "250");
/// that boundary test knows ASCII letters and digits only.
pub fn quoteIn(page_text: []const u8, quote: []const u8) bool {
    var len: usize = 0;
    var last: u8 = 0;
    var q = Norm.init(quote);
    while (q.next()) |c| {
        len += 1;
        last = c;
    }
    if (len < min_quote) return false;
    var start: usize = 0;
    while (start < page_text.len) : (start += 1) {
        if (page_text[start] & 0xC0 == 0x80) continue; // inside a character
        var p: Norm = .{ .s = page_text, .i = start };
        var qi = Norm.init(quote);
        const first = qi.next().?;
        if (p.next() != first) continue;
        if (std.ascii.isAlphanumeric(first) and start > 0 and std.ascii.isAlphanumeric(page_text[start - 1])) continue;
        const whole = while (qi.next()) |c| {
            if (p.next() != c) break false;
        } else true;
        if (!whole) continue;
        if (std.ascii.isAlphanumeric(last) and p.i < page_text.len and std.ascii.isAlphanumeric(page_text[p.i])) continue;
        return true;
    }
    return false;
}

const norm_max = 2048;

fn normalized(buf: *[norm_max]u8, s: []const u8) []const u8 {
    var n = Norm.init(s);
    var len: usize = 0;
    while (n.next()) |c| {
        if (len == buf.len) break;
        buf[len] = c;
        len += 1;
    }
    return buf[0..len];
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

fn nextWord(s: []const u8, at: *usize) ?[]const u8 {
    var i = at.*;
    while (i < s.len and !isWordByte(s[i])) i += 1;
    if (i >= s.len) return null;
    const b = i;
    while (i < s.len and isWordByte(s[i])) i += 1;
    at.* = i;
    return s[b..i];
}

fn hasWord(s: []const u8, w: []const u8) bool {
    var at: usize = 0;
    while (nextWord(s, &at)) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

/// Word-set overlap (Jaccard) of two normalized texts.
fn overlap(a: []const u8, b: []const u8) f32 {
    var union_n: u32 = 0;
    var both: u32 = 0;
    var at: usize = 0;
    while (nextWord(a, &at)) |w| {
        if (hasWord(a[0 .. at - w.len], w)) continue; // a repeat in a
        union_n += 1;
        if (hasWord(b, w)) both += 1;
    }
    at = 0;
    while (nextWord(b, &at)) |w| {
        if (hasWord(b[0 .. at - w.len], w)) continue;
        if (!hasWord(a, w)) union_n += 1;
    }
    if (union_n == 0) return 0;
    return @as(f32, @floatFromInt(both)) / @as(f32, @floatFromInt(union_n));
}

/// A claim is new when no kept claim of the same sub-question has the same
/// normalized quote or more than 0.8 word overlap with it.
pub fn isNew(kept: []const Claim, c: Claim) bool {
    var bc: [norm_max]u8 = undefined;
    var bk: [norm_max]u8 = undefined;
    const nc = normalized(&bc, c.quote);
    for (kept) |k| {
        if (k.sub != c.sub) continue;
        const nk = normalized(&bk, k.quote);
        if (std.mem.eql(u8, nc, nk)) return false;
        if (overlap(nc, nk) > 0.8) return false;
    }
    return true;
}

pub const Checked = struct { text: []const u8, cut: u32 };

const range_max = 1000;

/// One item of a citation bracket: "n", or "n-m" / "n–m" (hyphen or en
/// dash) with every number in the range readable.
fn itemReadable(item: []const u8, readable: []const u32) bool {
    var lo_s = item;
    var hi_s: []const u8 = "";
    if (std.mem.indexOfScalar(u8, item, '-')) |i| {
        lo_s = item[0..i];
        hi_s = item[i + 1 ..];
    } else if (std.mem.indexOf(u8, item, "–")) |i| {
        lo_s = item[0..i];
        hi_s = item[i + "–".len ..];
    }
    const lo = std.fmt.parseInt(u32, std.mem.trim(u8, lo_s, " "), 10) catch return false;
    const hi = if (hi_s.len == 0 and lo_s.len == item.len) lo else std.fmt.parseInt(u32, std.mem.trim(u8, hi_s, " "), 10) catch return false;
    if (hi < lo or hi - lo > range_max) return false;
    var n = lo;
    while (true) : (n += 1) {
        if (std.mem.indexOfScalar(u32, readable, n) == null) return false;
        if (n == hi) return true;
    }
}

/// Whether every citation in `s` is valid; `count` gets how many brackets
/// with a digit in them there are. "[1]", "[1, 2]", "[1-3]" and "[1–3]" are
/// citations of numbers in `readable`; any other bracket with a digit in it
/// ("[source 9]") is an invalid citation. Brackets without a digit, and any
/// bracket right before "(" (a Markdown link), are not citations.
fn citesOnly(s: []const u8, readable: []const u32, count: *u32) bool {
    var ok = true;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '[')) |open| {
        const close = std.mem.indexOfScalarPos(u8, s, open, ']') orelse break;
        const inner = s[open + 1 .. close];
        i = close + 1;
        if (i < s.len and s[i] == '(') continue; // a Markdown link
        if (std.mem.indexOfAny(u8, inner, "0123456789") == null) continue;
        count.* += 1;
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |item| {
            if (!itemReadable(item, readable)) ok = false;
        }
    }
    return ok;
}

fn isListItem(line: []const u8) bool {
    const l = std.mem.trimStart(u8, line, " \t");
    if (l.len >= 2 and (l[0] == '-' or l[0] == '*' or l[0] == '+') and l[1] == ' ') return true;
    var d: usize = 0;
    while (d < l.len and std.ascii.isDigit(l[d])) d += 1;
    return d > 0 and d + 1 < l.len and (l[d] == '.' or l[d] == ')') and l[d + 1] == ' ';
}

/// The level of a heading line: one to six "#" and then a space.
fn headingLevel(line: []const u8) ?usize {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6 or n >= line.len or line[n] != ' ') return null;
    return n;
}

/// Sections whose lines may cite nothing (matched by the start of a level 1
/// or 2 heading, ignoring case). Every other section needs a citation on
/// each sentence or bullet.
const uncited_ok = [_][]const u8{ "answer", "disagreements", "gaps", "how this was searched" };

fn uncitedOk(title: []const u8) bool {
    for (uncited_ok) |p| if (std.ascii.startsWithIgnoreCase(title, p)) return true;
    return false;
}

/// The end of the sentence that starts at `from`: just after ". ", "? " or
/// "! " (the space stays out), or the end of the line.
fn sentenceEnd(line: []const u8, from: usize) usize {
    var i = from;
    while (i + 1 < line.len) : (i += 1) {
        if ((line[i] == '.' or line[i] == '?' or line[i] == '!') and line[i + 1] == ' ') return i + 1;
    }
    return line.len;
}

/// Cuts from a report the sentences and bullets that cite a source that was
/// not read (a bad number, a range with one, or a bracket that is not a
/// citation), and those that cite nothing, except in the sections of
/// `uncited_ok` (Answer, Disagreements, Gaps, How this was searched: level 1
/// or 2 headings starting so, any case). A heading of level 3 or more stays in
/// the section above it; text before any heading is strict. A bullet is cut
/// or kept whole, with its indented continuation lines. Sentences end at
/// ". ", "? ", "! " or the end of a line. `cut` is how many went.
pub fn checkCitations(arena: Allocator, report_md: []const u8, readable: []const u32) !Checked {
    // logical lines: a bullet and its indented continuation lines are one
    var logical: std.ArrayList([]const u8) = .empty;
    var after_item = false;
    var lines = std.mem.splitScalar(u8, report_md, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const blank = std.mem.trim(u8, line, " \t").len == 0;
        const indented = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
        if (after_item and !blank and indented and !isListItem(line)) {
            const last = &logical.items[logical.items.len - 1];
            last.* = try std.mem.concat(arena, u8, &.{ last.*, "\n", line });
            continue;
        }
        after_item = !blank and isListItem(line);
        try logical.append(arena, line);
    }

    var out: std.ArrayList(u8) = .empty;
    var cut: u32 = 0;
    var strict = true;
    var first_line = true;
    for (logical.items) |line| {
        var keep: std.ArrayList(u8) = .empty;
        if (headingLevel(line)) |level| {
            if (level <= 2) strict = !uncitedOk(std.mem.trim(u8, line[level + 1 ..], " \t#"));
            try keep.appendSlice(arena, line);
        } else if (std.mem.trim(u8, line, " \t").len == 0) {
            try keep.appendSlice(arena, line);
        } else if (isListItem(line)) {
            var n: u32 = 0;
            if (citesOnly(line, readable, &n) and (n > 0 or !strict)) {
                try keep.appendSlice(arena, line);
            } else {
                cut += 1;
                continue;
            }
        } else {
            const indent = line.len - std.mem.trimStart(u8, line, " \t").len;
            var at: usize = indent;
            var kept_any = false;
            while (at < line.len) {
                const end = sentenceEnd(line, at);
                const sentence = line[at..end];
                at = end;
                while (at < line.len and line[at] == ' ') at += 1;
                var n: u32 = 0;
                if (citesOnly(sentence, readable, &n) and (n > 0 or !strict)) {
                    if (!kept_any) try keep.appendSlice(arena, line[0..indent]) else try keep.append(arena, ' ');
                    try keep.appendSlice(arena, sentence);
                    kept_any = true;
                } else cut += 1;
            }
            if (!kept_any) continue;
        }
        if (!first_line) try out.append(arena, '\n');
        first_line = false;
        try out.appendSlice(arena, keep.items);
    }
    return .{ .text = try out.toOwnedSlice(arena), .cut = cut };
}

fn statusLabel(s: Status) []const u8 {
    return switch (s) {
        .found => "not read",
        .read => "read",
        .failed => "failed",
        .refused => "refused",
        .skipped_domain => "skipped, domain limit",
        .skipped_budget => "skipped, budget",
    };
}

fn idLess(_: void, a: Source, b: Source) bool {
    return a.id < b.id;
}

fn sourceLine(out: *std.ArrayList(u8), arena: Allocator, s: Source, reason: bool) !void {
    try out.print(arena, "[{d}] {s} — {s} (", .{ s.id, if (s.title.len > 0) s.title else s.url, s.url });
    for (s.seen, 0..) |sn, i| {
        if (i > 0) try out.appendSlice(arena, "; ");
        try out.print(arena, "{s}, \"{s}\", {d}", .{ sn.engine, sn.wording, sn.rank });
    }
    try out.append(arena, ')');
    if (reason) {
        // a reason that says "refused" itself isn't labelled again
        if (s.status == .refused and std.ascii.findIgnoreCase(s.why, "refused") != null) return out.print(arena, " — {s}", .{s.why});
        try out.print(arena, " — {s}", .{statusLabel(s.status)});
        if (s.why.len > 0) try out.print(arena, ": {s}", .{s.why});
    }
}

/// The list harness writes under the report, not the model: sources read
/// and cited, read and not cited, and found but not read with the reason.
/// A line is `[n] title — url (engine, "wording", rank)` (a bracketed number, so Markdown does not renumber it); a result seen more
/// than once lists each sighting inside the parentheses, set off by ";".
/// An empty section is left out; no newline ends the text.
pub fn sourceList(arena: Allocator, sources: []const Source, cited: []const u32) ![]const u8 {
    const sorted = try arena.dupe(Source, sources);
    std.mem.sort(Source, sorted, {}, idLess);
    var out: std.ArrayList(u8) = .empty;
    const Section = enum { cited, uncited, unread };
    inline for (.{ Section.cited, Section.uncited, Section.unread }) |sec| {
        const head: []const u8 = switch (sec) {
            .cited => "### Read and cited",
            .uncited => "### Read, not cited",
            .unread => "### Found, not read",
        };
        var any = false;
        for (sorted) |s| {
            const is_cited = std.mem.indexOfScalar(u32, cited, s.id) != null;
            const here = switch (sec) {
                .cited => s.status == .read and is_cited,
                .uncited => s.status == .read and !is_cited,
                .unread => s.status != .read,
            };
            if (!here) continue;
            if (!any) {
                if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
                try out.appendSlice(arena, head);
                any = true;
            }
            try out.append(arena, '\n');
            try sourceLine(&out, arena, s, sec == .unread);
        }
    }
    return out.toOwnedSlice(arena);
}

// ---- tests

const t = std.testing;

fn arenaT() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(t.allocator);
}

test "normalizeUrl_lowercases_and_drops_tracking_fragment_and_default_port" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("https://example.com/a/B?x=1", normalizeUrl(a, "HTTPS://Example.COM:443/a/B?utm_source=n&x=1&gclid=z&fbclid=q&mc_cid=1&ref=h&ref_src=t#frag").?);
    try t.expectEqualStrings("http://example.com/", normalizeUrl(a, "http://EXAMPLE.com:80").?);
    try t.expectEqualStrings("http://example.com:8080/p", normalizeUrl(a, "http://example.com:8080/p?utm_medium=x").?);
    try t.expectEqualStrings("https://example.com/p?q=A%20b&utm", normalizeUrl(a, "https://example.com/p?q=A%20b&utm").?);
    try t.expect(normalizeUrl(a, "ftp://example.com/") == null);
    try t.expect(normalizeUrl(a, "not a url") == null);
    try t.expect(normalizeUrl(a, "https:///x") == null);
}

test "domainOf_is_the_host_without_www" {
    try t.expectEqualStrings("example.com", domainOf("https://www.example.com/a?b"));
    try t.expectEqualStrings("blog.example.com", domainOf("http://blog.example.com:8080/"));
    try t.expectEqualStrings("example.com", domainOf("https://user@example.com#x"));
    try t.expectEqualStrings("example.co.uk", domainOf("https://example.co.uk"));
}

fn src(id: u32, url: []const u8, seen: []const Seen) Source {
    return .{ .id = id, .url = url, .title = "T", .domain = domainOf(url), .seen = seen, .status = .found, .why = "" };
}

fn has(ids: []const u32, id: u32) bool {
    return std.mem.indexOfScalar(u32, ids, id) != null;
}

test "choose_round_robins_sub_questions_and_prefers_the_most_seen" {
    var ar = arenaT();
    defer ar.deinit();
    const s0 = [_]Seen{.{ .engine = "brave", .wording = "w", .sub = 0, .rank = 1 }};
    const s0b = [_]Seen{ .{ .engine = "brave", .wording = "w", .sub = 0, .rank = 2 }, .{ .engine = "exa", .wording = "w", .sub = 0, .rank = 3 } };
    const s1 = [_]Seen{.{ .engine = "brave", .wording = "v", .sub = 1, .rank = 1 }};
    var list = [_]Source{
        src(0, "https://a.com/0", &s0),
        src(1, "https://b.com/1", &s0b),
        src(2, "https://c.com/2", &s1),
    };
    var dc = DomainCounts.init(t.allocator, 4);
    defer dc.deinit();
    const got = try choose(ar.allocator(), &list, 2, 2, &dc, 0, 3);
    try t.expectEqual(@as(usize, 2), got.len);
    // one for each sub-question; sub 0's pick is the one seen twice
    try t.expectEqual(@as(u32, 1), got[0]);
    try t.expectEqual(@as(u32, 2), got[1]);
}

test "choose_never_picks_read_or_failed_sources_and_keeps_the_domain_cap" {
    var ar = arenaT();
    defer ar.deinit();
    const sn = [_]Seen{.{ .engine = "brave", .wording = "w", .sub = 0, .rank = 1 }};
    var list = [_]Source{
        src(0, "https://a.com/0", &sn),
        src(1, "https://a.com/1", &sn),
        src(2, "https://a.com/2", &sn),
        src(3, "https://b.com/3", &sn),
        src(4, "https://c.com/4", &sn),
    };
    list[3].status = .read;
    list[4].status = .failed;
    var dc = DomainCounts.init(t.allocator, 2);
    defer dc.deinit();
    const got = try choose(ar.allocator(), &list, 1, 10, &dc, 0, 3);
    try t.expectEqual(@as(usize, 2), got.len); // a.com twice, then its cap
    try t.expect(!has(got, 3) and !has(got, 4));
    try t.expectEqual(@as(u32, 0), dc.left("a.com"));
    // a later round: nothing left on a.com
    const again = try choose(ar.allocator(), &list, 1, 10, &dc, 0, 3);
    try t.expectEqual(@as(usize, 0), again.len);
}

test "choose_takes_a_third_of_the_round_from_ranks_past_10_when_there_are_some" {
    var ar = arenaT();
    defer ar.deinit();
    var seens: [12][1]Seen = undefined;
    var list: [12]Source = undefined;
    var urls: [12][]const u8 = undefined;
    for (0..12) |i| {
        // ids 0..8 on the first page, 9..11 deep (rank 11..13)
        const rank: u32 = if (i < 9) @intCast(i + 1) else @intCast(i + 2);
        seens[i] = .{.{ .engine = "brave", .wording = "w", .sub = 0, .rank = rank }};
        urls[i] = try std.fmt.allocPrint(ar.allocator(), "https://d{d}.com/", .{i});
        list[i] = src(@intCast(i), urls[i], &seens[i]);
    }
    var dc = DomainCounts.init(t.allocator, 4);
    defer dc.deinit();
    const got = try choose(ar.allocator(), &list, 1, 6, &dc, 1, 3);
    try t.expectEqual(@as(usize, 6), got.len);
    var deep: u32 = 0;
    for (got) |id| {
        if (id >= 9) deep += 1;
    }
    try t.expectEqual(@as(u32, 2), deep);
    // when no deep result is left the round is filled from the rest
    var dc2 = DomainCounts.init(t.allocator, 4);
    defer dc2.deinit();
    const got2 = try choose(ar.allocator(), list[0..9], 1, 6, &dc2, 1, 3);
    try t.expectEqual(@as(usize, 6), got2.len);
}

test "quoteIn_folds_whitespace_case_and_typographic_marks_and_keeps_punctuation" {
    const page = "The  Fed\u{00A0}raised rates\n\tby 25 basis points \u{2014} its \u{201C}largest\u{201D} move; it\u{2019}s clear.";
    try t.expect(quoteIn(page, "the fed raised rates by 25 basis points"));
    try t.expect(quoteIn(page, "BY 25 basis points - its \"largest\" move; it's clear."));
    try t.expect(quoteIn(page, "  its \u{201C}largest\u{201D} move; it\u{2019}s clear.  "));
    // punctuation is kept, not stripped
    try t.expect(!quoteIn(page, "by 25 basis points its largest move it's clear"));
    // not on the page
    try t.expect(!quoteIn(page, "the fed lowered rates by 25 basis points"));
    // under 20 characters is never enough
    try t.expect(!quoteIn(page, "raised rates"));
    try t.expect(!quoteIn("short quote here ok", "short quote here ok"));
    try t.expect(!quoteIn("", "a quote that is long enough"));
}

test "isNew_compares_within_a_sub_question_by_quote_and_word_overlap" {
    const kept = [_]Claim{
        .{ .sub = 0, .text = "x", .quote = "The Fed raised rates by 25 basis points in March", .source = 1 },
    };
    // same quote, different spacing and case
    try t.expect(!isNew(&kept, .{ .sub = 0, .text = "y", .quote = "the fed  raised rates by 25 basis points in march", .source = 2 }));
    // one word added to ten: 10 of 11 shared
    try t.expect(!isNew(&kept, .{ .sub = 0, .text = "y", .quote = "The Fed raised rates by 25 basis points in March again", .source = 2 }));
    // mostly different
    try t.expect(isNew(&kept, .{ .sub = 0, .text = "y", .quote = "The Fed raised rates by 50 basis points in July", .source = 2 }));
    // same quote, another sub-question
    try t.expect(isNew(&kept, .{ .sub = 1, .text = "y", .quote = "The Fed raised rates by 25 basis points in March", .source = 2 }));
    try t.expect(isNew(&.{}, .{ .sub = 0, .text = "y", .quote = "anything at all", .source = 2 }));
}

test "checkCitations_cuts_missing_sources_and_uncited_findings_only" {
    var ar = arenaT();
    defer ar.deinit();
    const report =
        \\# Report
        \\
        \\## Answer
        \\Rates rose. An uncited answer line is fine.
        \\
        \\## Findings
        \\### Rates
        \\- Rates rose 25 bp [1].
        \\- Rates rose 50 bp [9].
        \\- Rates rose and nobody says where.
        \\Rates rose in March [1]. They rose again [2][7]. Is it so? Yes [2]!
        \\
        \\## Gaps
        \\Nothing on July.
        \\
    ;
    const got = try checkCitations(ar.allocator(), report, &.{ 1, 2 });
    // [9], the uncited bullet, "[2][7]" and the uncited question
    try t.expectEqual(@as(u32, 4), got.cut);
    try t.expect(std.mem.indexOf(u8, got.text, "Is it so?") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "An uncited answer line is fine.") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "Nothing on July.") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "### Rates") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "25 bp [1].") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "[9]") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "nobody says where") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "[7]") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "Rates rose in March [1].") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "Yes [2]!") != null);
    // a section other than Findings with a missing source is cut too
    const g2 = try checkCitations(ar.allocator(), "## Gaps\nSee [4]. Fine.\n", &.{1});
    try t.expectEqual(@as(u32, 1), g2.cut);
    try t.expect(std.mem.indexOf(u8, g2.text, "Fine.") != null);
}

test "sourceList_has_three_sections_with_engine_wording_and_rank" {
    var ar = arenaT();
    defer ar.deinit();
    const sa = [_]Seen{.{ .engine = "brave", .wording = "fed rates", .sub = 0, .rank = 3 }};
    const sb = [_]Seen{ .{ .engine = "brave", .wording = "fed rates", .sub = 0, .rank = 12 }, .{ .engine = "exa", .wording = "fed 2026", .sub = 1, .rank = 2 } };
    var list = [_]Source{
        src(1, "https://a.com/1", &sa),
        src(2, "https://b.com/2", &sb),
        src(3, "https://c.com/3", &sa),
        src(4, "https://d.com/4", &sa),
    };
    list[0].title = "Alpha";
    list[1].title = "Beta";
    list[2].title = "Gamma";
    list[3].title = "Delta";
    list[0].status = .read;
    list[1].status = .read;
    list[2].status = .skipped_domain;
    list[2].why = "4 pages read from c.com";
    list[3].status = .failed;
    list[3].why = "timed out";
    const out = try sourceList(ar.allocator(), &list, &.{1});
    const want =
        \\### Read and cited
        \\[1] Alpha — https://a.com/1 (brave, "fed rates", 3)
        \\
        \\### Read, not cited
        \\[2] Beta — https://b.com/2 (brave, "fed rates", 12; exa, "fed 2026", 2)
        \\
        \\### Found, not read
        \\[3] Gamma — https://c.com/3 (brave, "fed rates", 3) — skipped, domain limit: 4 pages read from c.com
        \\[4] Delta — https://d.com/4 (brave, "fed rates", 3) — failed: timed out
    ;
    try t.expectEqualStrings(want, out);
}

test "sourceList_says_refused_once" {
    var ar = arenaT();
    defer ar.deinit();
    const sa = [_]Seen{.{ .engine = "brave", .wording = "w", .sub = 0, .rank = 1 }};
    var list = [_]Source{ src(1, "http://10.0.0.1/a", &sa), src(2, "https://x.com/b", &sa), src(3, "https://y.com/c", &sa), src(4, "https://w.com/d", &sa) };
    for (&list) |*s| s.status = .refused;
    list[0].why = "refused: not a public address (10.0.0.1)";
    list[1].why = "refused by a deny rule (deny fetch https://x.com/*)";
    list[2].why = "the site's robots";
    list[3].why = "the redirect to https://z.com/ was not followed: refused by a deny rule (deny fetch https://z.com/*)";
    const out = try sourceList(ar.allocator(), &list, &.{});
    const want =
        \\### Found, not read
        \\[1] T — http://10.0.0.1/a (brave, "w", 1) — refused: not a public address (10.0.0.1)
        \\[2] T — https://x.com/b (brave, "w", 1) — refused by a deny rule (deny fetch https://x.com/*)
        \\[3] T — https://y.com/c (brave, "w", 1) — refused: the site's robots
        \\[4] T — https://w.com/d (brave, "w", 1) — the redirect to https://z.com/ was not followed: refused by a deny rule (deny fetch https://z.com/*)
    ;
    try t.expectEqualStrings(want, out);
}

test "normalizeUrl_keeps_an_address_inside_the_path_or_query_and_drops_userinfo" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("https://example.com/redirect?u=https://other.com/x", normalizeUrl(a, "https://example.com/redirect?u=https://other.com/x").?);
    try t.expectEqualStrings("https://web.archive.org/web/2020/https://example.com/", normalizeUrl(a, "https://web.archive.org/web/2020/https://example.com/").?);
    try t.expectEqualStrings("https://example.com/p", normalizeUrl(a, "https://user:pass@Example.com/p").?);
    try t.expectEqualStrings("example.com", domainOf("https://example.com/redirect?u=https://other.com/x"));
    try t.expectEqualStrings("web.archive.org", domainOf("https://web.archive.org/web/2020/https://example.com/"));
}

test "choose_reads_every_wording_before_any_is_read_twice" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const words = [_][]const u8{ "w1", "w2", "w3", "w4" };
    const engines = [_][]const u8{ "brave", "exa" };
    var list: [8]Source = undefined;
    var seens: [8][1]Seen = undefined;
    var n: usize = 0;
    for (engines) |e| for (words) |w| {
        seens[n] = .{.{ .engine = e, .wording = w, .sub = 0, .rank = 1 }};
        list[n] = src(@intCast(n), try std.fmt.allocPrint(a, "https://h{d}.com/", .{n}), &seens[n]);
        n += 1;
    };
    var dc = DomainCounts.init(t.allocator, 4);
    defer dc.deinit();
    var reads: [4]u32 = @splat(0); // per wording
    for (0..2) |_| {
        const got = try choose(a, &list, 1, 4, &dc, 0, 3);
        try t.expectEqual(@as(usize, 4), got.len);
        for (got) |id| {
            reads[id % 4] += 1;
            list[id].status = .read;
        }
    }
    // two rounds of four: each wording once per engine
    for (reads) |r| try t.expectEqual(@as(u32, 2), r);
    // one round alone reads every wording once
    for (&list) |*x| x.status = .found;
    var dc2 = DomainCounts.init(t.allocator, 4);
    defer dc2.deinit();
    const one = try choose(a, &list, 1, 4, &dc2, 0, 3);
    var once: [4]u32 = @splat(0);
    for (one) |id| once[id % 4] += 1;
    for (once) |r| try t.expectEqual(@as(u32, 1), r);
}

test "quoteIn_needs_word_boundaries_at_both_ends" {
    try t.expect(!quoteIn("analysts say it is unlikely to raise rates in 2026", "likely to raise rates in 2026"));
    try t.expect(!quoteIn("the Fed raised rates by 250 basis points", "raised rates by 25"));
    try t.expect(quoteIn("so, likely to raise rates in 2026.", "likely to raise rates in 2026"));
    try t.expect(quoteIn("the Fed raised rates by 25. Then", "the Fed raised rates by 25"));
    // a later, whole match still counts
    try t.expect(quoteIn("unlikely to raise rates in 2026; likely to raise rates in 2026", "likely to raise rates in 2026"));
}

test "checkCitations_reads_ranges_and_rejects_other_brackets" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const got = try checkCitations(a,
        \\## Findings
        \\- Wide claim [1-3].
        \\- Wider claim [1–9].
        \\- Dash claim [2–3].
        \\- Worded claim [source 2].
        \\- Mixed claim [1, 2].
        \\- Link text [the report](https://x.org) with nothing else.
        \\
    , &.{ 1, 2, 3 });
    try t.expectEqual(@as(u32, 3), got.cut);
    try t.expect(std.mem.indexOf(u8, got.text, "[1-3]") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "[2–3]") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "[1, 2]") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "[1–9]") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "[source 2]") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "Link text") == null); // no citation in Findings
}

test "checkCitations_is_strict_unless_the_heading_is_on_the_allow_list" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const got = try checkCitations(a,
        \\# Findings
        \\Level one, uncited.
        \\## Findings by sub-question
        \\Uncited here.
        \\## Sources
        \\Model wrote this, uncited.
        \\## answer
        \\Allowed uncited.
        \\## Disagreements and open points
        \\Allowed too.
        \\## How this was searched
        \\Allowed as well.
        \\### Findings in detail
        \\Still the last section's rules.
        \\## Gaps
        \\Allowed.
        \\
    , &.{1});
    try t.expectEqual(@as(u32, 3), got.cut);
    for ([_][]const u8{ "Allowed uncited.", "Allowed too.", "Allowed as well.", "Allowed." }) |w| try t.expect(std.mem.indexOf(u8, got.text, w) != null);
    try t.expect(std.mem.indexOf(u8, got.text, "Level one") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "Uncited here") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "Model wrote") == null);
    // a ### heading keeps the section it is in (How this was searched: allowed)
    try t.expect(std.mem.indexOf(u8, got.text, "Still the last") != null);
}

test "checkCitations_a_hash_without_a_space_is_text_and_wrapped_bullets_stay_whole" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const got = try checkCitations(a,
        \\## Findings
        \\#1 risk is rates.
        \\- A long bullet that wraps
        \\  onto a second line with the cite [1].
        \\- Another that wraps
        \\  and cites [8].
        \\- Third wraps with the cite only
        \\  on the second line [2]. And more
        \\
    , &.{ 1, 2 });
    try t.expectEqual(@as(u32, 2), got.cut);
    try t.expect(std.mem.indexOf(u8, got.text, "#1 risk") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "- A long bullet that wraps\n  onto a second line with the cite [1].") != null);
    try t.expect(std.mem.indexOf(u8, got.text, "[8]") == null);
    try t.expect(std.mem.indexOf(u8, got.text, "Third wraps with the cite only\n  on the second line [2]. And more") != null);
}

test "choose_with_a_deep_share_still_reads_every_wording_before_any_twice" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const words = [_][]const u8{ "w1", "w2", "w3", "w4" };
    var list: [8]Source = undefined;
    var seens: [8][1]Seen = undefined;
    for (words, 0..) |w, i| for ([_]u32{ 1, 15 }, 0..) |rank, k| {
        const n = i * 2 + k;
        seens[n] = .{.{ .engine = "brave", .wording = w, .sub = 0, .rank = rank }};
        list[n] = src(@intCast(n), try std.fmt.allocPrint(a, "https://h{d}.com/", .{n}), &seens[n]);
    };
    var dc = DomainCounts.init(t.allocator, 4);
    defer dc.deinit();
    const got = try choose(a, &list, 1, 4, &dc, 1, 3);
    try t.expectEqual(@as(usize, 4), got.len);
    var per: [4]u32 = @splat(0);
    for (got) |id| per[id / 2] += 1;
    for (per) |r| try t.expectEqual(@as(u32, 1), r);
}

test "choose_starts_a_later_round_at_the_wording_read_least" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const words = [_][]const u8{ "w1", "w2", "w3", "w4" };
    var list: [12]Source = undefined;
    var seens: [12][1]Seen = undefined;
    for (words, 0..) |w, i| for (0..3) |k| {
        const n = i * 3 + k;
        seens[n] = .{.{ .engine = "brave", .wording = w, .sub = 0, .rank = @intCast(k + 1) }};
        list[n] = src(@intCast(n), try std.fmt.allocPrint(a, "https://h{d}.com/", .{n}), &seens[n]);
    };
    var dc = DomainCounts.init(t.allocator, 4);
    defer dc.deinit();
    const r1 = try choose(a, &list, 1, 3, &dc, 0, 3);
    try t.expectEqual(@as(usize, 3), r1.len);
    for (r1) |id| list[id].status = .read;
    const r2 = try choose(a, &list, 1, 3, &dc, 0, 3);
    try t.expectEqual(@as(usize, 3), r2.len);
    var in2: [4]u32 = @splat(0);
    for (r2) |id| in2[id / 3] += 1;
    try t.expectEqual(@as(u32, 1), in2[3]); // w4 had none, so it comes first
    // after both rounds no wording is two ahead of another
    var total: [4]u32 = @splat(0);
    for (r1) |id| total[id / 3] += 1;
    for (r2) |id| total[id / 3] += 1;
    try t.expectEqualSlices(u32, &.{ 2, 2, 1, 1 }, &total);
}

test "checkCitations_a_bracket_before_a_parenthesis_is_a_link_not_a_citation" {
    var ar = arenaT();
    defer ar.deinit();
    const a = ar.allocator();
    const lenient = try checkCitations(a, "## Answer\nSee [the 2024 report](https://x.org) for more.\n", &.{1});
    try t.expectEqual(@as(u32, 0), lenient.cut);
    try t.expect(std.mem.indexOf(u8, lenient.text, "[the 2024 report](https://x.org)") != null);
    const strict = try checkCitations(a, "## Findings\nSee [the 2024 report](https://x.org). Real claim [1].\n", &.{1});
    try t.expectEqual(@as(u32, 1), strict.cut);
    try t.expect(std.mem.indexOf(u8, strict.text, "2024") == null);
    try t.expect(std.mem.indexOf(u8, strict.text, "Real claim [1].") != null);
}
