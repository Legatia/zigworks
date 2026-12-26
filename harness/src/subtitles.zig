//! A video's subtitles as text, and which of its subtitles to take (the
//! transcripts design, "Which subtitles" and "From subtitles to text").
//! WebVTT or SRT in, lines with their times out; no I/O, and linear in
//! the input: what comes in is a stranger's file. Pure.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Limits = struct {
    /// Of the subtitles' file; what comes after it isn't read.
    input: usize = 8 << 20,
    /// Of the text that is made of them.
    text: usize = 2 << 20,
    /// A new line starts with the first cue this long after the line's start.
    line_ms: u64 = 30_000,
};

pub const Text = struct {
    text: []const u8,
    /// The input or the text was over its limit: the last line says so.
    cut: bool = false,
};

pub const cut_line = "[cut here: the transcript is longer than harness keeps]";

/// The text of WebVTT or SRT; null when there is no word in it.
pub fn toText(a: Allocator, bytes: []const u8, automatic: bool, limits: Limits) Allocator.Error!?Text {
    var m: Maker = .{ .a = a, .automatic = automatic, .limits = limits };
    var rest = bytes[0..@min(bytes.len, limits.input)];
    if (bytes.len > limits.input) {
        m.cut = true;
        rest = rest[0 .. std.mem.lastIndexOfAny(u8, rest, "\r\n") orelse 0];
    }
    if (std.mem.startsWith(u8, rest, "\u{FEFF}")) rest = rest["\u{FEFF}".len..];
    // In a cue: from the line with its times to an empty line or the next
    // such line. All else (names, numbers, NOTE, STYLE, REGION) is passed over.
    var cue: ?u64 = null;
    while (rest.len > 0 and !m.full) {
        const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..end];
        rest = rest[if (std.mem.startsWith(u8, rest[end..], "\r\n")) end + 2 else @min(end + 1, rest.len)..];
        if (startOf(line)) |ms| {
            if (cue) |c| try m.ended(c);
            cue = ms;
        } else if (cue) |c| {
            if (line.len == 0) {
                try m.ended(c);
                cue = null;
            } else try m.line(c, line);
        }
    }
    if (cue) |c| if (!m.full) try m.ended(c);
    if (m.out.items.len == 0) return null;
    try m.out.append(a, '\n');
    if (m.cut) try m.out.appendSlice(a, cut_line ++ "\n");
    return .{ .text = m.out.items, .cut = m.cut };
}

/// So many of the lines written last are looked for at a cue's start.
const rolled = 4;
const Range = struct { from: usize, to: usize };

const Maker = struct {
    a: Allocator,
    automatic: bool,
    limits: Limits,
    out: std.ArrayList(u8) = .empty,
    /// Where the lines written last stand in `out`, the newest at the end.
    last: [rolled]Range = undefined,
    last_n: usize = 0,
    /// The cue's first lines, kept back until it is clear which of them are repeated.
    kept: std.ArrayList(u8) = .empty,
    first: [rolled]Range = undefined,
    first_n: usize = 0,
    settled: bool = false,
    /// When the line of `out` that is being written began.
    since: u64 = 0,
    cut: bool = false,
    full: bool = false,

    fn line(m: *Maker, cue: u64, raw: []const u8) !void {
        const from = m.kept.items.len;
        try clean(m.a, &m.kept, raw);
        if (m.kept.items.len == from) return;
        if (!m.automatic or m.settled) {
            try m.write(cue, m.kept.items[from..]);
            m.kept.shrinkRetainingCapacity(from);
            return;
        }
        m.first[m.first_n] = .{ .from = from, .to = m.kept.items.len };
        m.first_n += 1;
        if (m.first_n == rolled) try m.settle(cue);
    }

    /// Writes the lines kept back without those that only repeat the last ones.
    fn settle(m: *Maker, cue: u64) !void {
        const n = m.first_n;
        const last_n = m.last_n;
        var again = @min(n, last_n);
        while (again > 0) : (again -= 1) {
            for (m.first[0..again], m.last[last_n - again .. last_n]) |f, l| {
                if (!std.mem.eql(u8, m.kept.items[f.from..f.to], m.out.items[l.from..l.to])) break;
            } else break;
        }
        for (m.first[again..n]) |f| if (!m.full) try m.write(cue, m.kept.items[f.from..f.to]);
        m.kept.clearRetainingCapacity();
        m.first_n = 0;
        m.settled = true;
    }

    fn ended(m: *Maker, cue: u64) !void {
        if (m.first_n > 0) try m.settle(cue);
        m.settled = false;
    }

    fn write(m: *Maker, cue: u64, words: []const u8) !void {
        const before = m.out.items.len;
        if (before == 0 or cue >= m.since + m.limits.line_ms or cue + m.limits.line_ms <= m.since) {
            if (before > 0) try m.out.append(m.a, '\n');
            try m.out.print(m.a, "[{s}] ", .{try clock(m.a, cue / 1000)});
            m.since = cue;
        } else try m.out.append(m.a, ' ');
        const from = m.out.items.len;
        const room = m.limits.text -| from;
        var n = @min(words.len, room);
        if (n < words.len) {
            m.cut = true;
            m.full = true;
            while (n > 0 and words[n] & 0xC0 == 0x80) n -= 1;
            if (n == 0) return m.out.shrinkRetainingCapacity(before);
        }
        try m.out.appendSlice(m.a, words[0..n]);
        if (m.last_n == rolled) std.mem.copyForwards(Range, m.last[0 .. rolled - 1], m.last[1..]) else m.last_n += 1;
        m.last[m.last_n - 1] = .{ .from = from, .to = from + n };
    }
};

/// The start of a cue in milliseconds, when this is the line with its times:
/// `00:01.000 --> …`, `1:02:03,5 --> …`.
fn startOf(line: []const u8) ?u64 {
    var i = line.len - std.mem.trimStart(u8, line, " \t").len;
    var parts: [3]u64 = undefined;
    var n: usize = 0;
    while (n < parts.len) {
        const from = i;
        while (i < line.len and i - from < 7 and std.ascii.isDigit(line[i])) i += 1;
        if (i == from or i - from > 6) return null;
        parts[n] = std.fmt.parseInt(u64, line[from..i], 10) catch return null;
        n += 1;
        if (i == line.len or line[i] != ':') break;
        i += 1;
    }
    if (n < 2) return null;
    var ms: u64 = 0;
    if (i < line.len and (line[i] == '.' or line[i] == ',')) {
        i += 1;
        var unit: u64 = 100;
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {
            ms += unit * (line[i] - '0');
            unit /= 10;
        }
    }
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, line[i..], " \t"), "-->")) return null;
    var seconds: u64 = 0;
    for (parts[0..n]) |p| seconds = seconds * 60 + p;
    return seconds * 1000 + ms;
}

/// One line of a cue without its tags, its entities as letters, its blanks as
/// one each, nothing in it that can't be seen or turns the text around.
fn clean(a: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    const from = out.items.len;
    var blank = false;
    var i: usize = 0;
    while (i < raw.len) {
        var cp: u21 = 0xFFFD;
        var len: usize = 1;
        switch (raw[i]) {
            '<' => if (tagEnd(raw[i..])) |n| {
                i += n;
                continue;
            } else {
                cp = '<';
            },
            '{' => if (std.mem.startsWith(u8, raw[i..], "{\\")) {
                if (std.mem.indexOfScalar(u8, raw[i..@min(raw.len, i + 128)], '}')) |n| {
                    i += n + 1;
                    continue;
                }
                cp = '{';
            } else {
                cp = '{';
            },
            '&' => if (entity(raw[i..])) |e| {
                cp = e.cp;
                len = e.len;
            } else {
                cp = '&';
            },
            else => |c| if (c < 0x80) {
                cp = c;
            } else if (std.unicode.utf8ByteSequenceLength(c)) |n| {
                if (i + n <= raw.len) if (std.unicode.utf8Decode(raw[i..][0..n])) |x| {
                    cp = x;
                    len = n;
                } else |_| {};
            } else |_| {},
        }
        i += len;
        switch (cp) {
            '\t', '\n', '\r', ' ', 0xA0, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => {
                blank = true;
                continue;
            },
            // control characters, soft hyphen, zero width, embeddings and
            // overrides, isolates, byte order mark, tag characters
            0...8, 0xB, 0xC, 0xE...0x1F, 0x7F...0x9F, 0xAD, 0x200B, 0x202A...0x202E, 0x2060...0x206F, 0xFEFF, 0xE0000...0xE007F => continue,
            else => {},
        }
        if (blank and out.items.len > from) try out.append(a, ' ');
        blank = false;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(a, buf[0..n]);
    }
}

/// The length of the tag at the start of `s`: WebVTT's and SRT's names, or a time.
fn tagEnd(s: []const u8) ?usize {
    const end = std.mem.indexOfScalar(u8, s[0..@min(s.len, 256)], '>') orelse return null;
    const inner = s[1..end];
    if (inner.len == 0) return null;
    if (std.ascii.isDigit(inner[0])) {
        for (inner) |c| if (!std.ascii.isDigit(c) and c != ':' and c != '.') return null;
        return if (std.mem.indexOfScalar(u8, inner, ':') != null) end + 1 else null;
    }
    const name = inner[@intFromBool(inner[0] == '/')..];
    var n: usize = 0;
    while (n < name.len and std.ascii.isAlphabetic(name[n])) n += 1;
    if (n < name.len and std.mem.indexOfScalar(u8, " \t./", name[n]) == null) return null;
    for ([_][]const u8{ "c", "i", "b", "u", "v", "s", "lang", "ruby", "rt", "font", "span", "em", "strong" }) |known| {
        if (std.ascii.eqlIgnoreCase(known, name[0..n])) return end + 1;
    }
    return null;
}

fn entity(s: []const u8) ?struct { cp: u21, len: usize } {
    const end = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const name = s[1..end];
    const known = [_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", ' ' }, .{ "lrm", 0x200E }, .{ "rlm", 0x200F } };
    for (known) |k| if (std.mem.eql(u8, k[0], name)) return .{ .cp = k[1], .len = end + 1 };
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    const digits = name[if (hex) 2 else 1..];
    if (digits.len == 0 or !std.ascii.isHex(digits[0])) return null;
    const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return null;
    if (!std.unicode.utf8ValidCodepoint(cp)) return null;
    return .{ .cp = cp, .len = end + 1 };
}

/// `0:31`, `21:04`, `1:02:03`.
pub fn clock(a: Allocator, seconds: u64) Allocator.Error![]const u8 {
    const m = seconds / 60 % 60;
    const s = seconds % 60;
    if (seconds < 3600) return std.fmt.allocPrint(a, "{d}:{d:0>2}", .{ m, s });
    return std.fmt.allocPrint(a, "{d}:{d:0>2}:{d:0>2}", .{ seconds / 3600, m, s });
}

/// A name of subtitles that can be asked for: no blank, comma, slash or
/// control character, no `-` in front (yt-dlp reads these its own way, and
/// the name becomes part of a file's name).
pub fn valid(code: []const u8) bool {
    if (code.len == 0 or code.len > 64 or code[0] == '-' or std.mem.eql(u8, code, ".") or std.mem.eql(u8, code, "..")) return false;
    for (code) |c| if (c <= ' ' or c == 0x7F or c == '/' or c == '\\' or c == ',') return false;
    return std.unicode.utf8ValidateSlice(code);
}

/// `--sub-langs` takes regular expressions: exactly this one.
pub fn only(a: Allocator, code: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '^');
    for (code) |c| {
        if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c != '_') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '$');
    return out.items;
}

/// The names in one of yt-dlp's lists that are subtitles and can be asked for.
pub fn names(a: Allocator, listed: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    next: for (listed) |code| {
        for ([_][]const u8{ "live_chat", "danmaku", "rechat", "comments", "cues" }) |other| if (std.mem.eql(u8, code, other)) continue :next;
        if (valid(code)) try out.append(a, code);
    }
    return out.items;
}

pub const Pick = struct {
    code: []const u8,
    automatic: bool = false,
    /// Automatic, and in another language than the video's: a machine's translation.
    translated: bool = false,
};

/// The subtitles to take: `want` is the language asked for, `video` the
/// video's own ("" when unknown). Null: none fits.
pub fn pick(video: []const u8, persons: []const []const u8, automatics: []const []const u8, want: ?[]const u8) ?Pick {
    const own = if (video.len > 0) video else for (automatics) |code| {
        if (std.mem.endsWith(u8, code, orig)) break code[0 .. code.len - orig.len];
    } else "";
    if (want) |w| {
        if (inLanguage(persons, w)) |code| return .{ .code = code };
        return if (inLanguage(automatics, w)) |code| machine(code, own) else null;
    }
    if (own.len > 0) if (inLanguage(persons, own)) |code| return .{ .code = code };
    for (automatics) |code| if (std.mem.endsWith(u8, code, orig)) return machine(code, own);
    if (own.len > 0) if (inLanguage(automatics, own)) |code| return machine(code, own);
    if (persons.len > 0) return .{ .code = persons[0] };
    return if (automatics.len == 1) machine(automatics[0], own) else null;
}

const orig = "-orig";

fn machine(code: []const u8, own: []const u8) Pick {
    return .{ .code = code, .automatic = true, .translated = own.len > 0 and !std.ascii.eqlIgnoreCase(first(code), first(own)) };
}

/// `de` of `de-AT` and `de_AT`.
fn first(code: []const u8) []const u8 {
    return code[0 .. std.mem.indexOfAny(u8, code, "-_") orelse code.len];
}

/// The original's own, else the same code, else the language without a
/// country, else the first of the same language.
fn inLanguage(codes: []const []const u8, want: []const u8) ?[]const u8 {
    for (codes) |code| if (std.mem.endsWith(u8, code, orig) and std.ascii.eqlIgnoreCase(code[0 .. code.len - orig.len], want)) return code;
    for (codes) |code| if (std.ascii.eqlIgnoreCase(code, want)) return code;
    for (codes) |code| if (std.ascii.eqlIgnoreCase(code, first(want))) return code;
    for (codes) |code| if (std.ascii.eqlIgnoreCase(first(code), first(want))) return code;
    return null;
}

const t = std.testing;

fn expectText(want: []const u8, bytes: []const u8, automatic: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = (try toText(arena.allocator(), bytes, automatic, .{})) orelse return error.NoText;
    try t.expectEqualStrings(want, got.text);
    try t.expect(!got.cut);
}

fn expectNone(bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(null, try toText(arena.allocator(), bytes, false, .{}));
}

test "subtitles_webvtt_to_text" {
    try expectText("[0:00] Good morning. How are you?\n[0:31] Fine.\n",
        \\WEBVTT - a title
        \\Kind: captions
        \\Language: en
        \\
        \\STYLE
        \\::cue { color: lime }
        \\
        \\REGION
        \\id:fred
        \\
        \\NOTE
        \\not a word of this
        \\
        \\first
        \\00:00.500 --> 00:02.000 align:start position:0%
        \\Good morning.
        \\
        \\00:00:02.000 --> 00:00:04.000
        \\How are
        \\you?
        \\
        \\2
        \\00:00:31.000 --> 00:00:32.000
        \\Fine.
        \\
    , false);
}

test "subtitles_srt_to_text" {
    // CRLF, a byte order mark, no line end after the last word, a lone CR
    try expectText("[0:01] One two [1:0] three --> four\n[1:02:03] Five\n", "\xEF\xBB\xBF1\r\n00:00:01,000 --> 00:00:02,000\r\nOne\r\ntwo [1:0]\r\n\r\n2\r\n00:00:03,5 --> 00:00:04,000 X1:40 X2:600\r\nthree --> four\r\n\r\n3\r\n01:02:03,000 --> 01:02:04,000\r\nFive", false);
    try expectText("[0:01] a b\n", "1\r00:00:01,000 --> 00:00:02,000\ra\rb\r", false);
    // no blank line between two cues; hours of three digits; no fraction
    try expectText("[0:01] a\n[100:00:00] b\n", "00:00:01 --> 00:00:02\na\n100:00:00.000 --> 100:00:01.000\nb\n", false);
}

test "subtitles_lines_of_half_a_minute" {
    // counted from the line's own start, not from full half minutes; a time that starts anew starts a line
    try expectText("[0:10] a b\n[0:40] c d\n[0:02] e\n",
        \\00:10.000 --> 00:11.000
        \\a
        \\
        \\00:39.999 --> 00:41.000
        \\b
        \\
        \\00:40.000 --> 00:41.000
        \\c
        \\
        \\00:35.000 --> 00:36.000
        \\d
        \\
        \\00:02.000 --> 00:03.000
        \\e
    , false);
}

test "subtitles_tags_and_entities" {
    try expectText("[0:01] Hello everyone & <b> \"it's\" é x\n", "00:01.000 --> 00:02.000\n<v Ann Lee>Hello<00:00:01.480><c.yellow> everyone</c></v> {\\an8}&amp; &lt;b&gt; &quot;it&#39;s&quot;&nbsp;&#xe9;&#x20;x", false);
    // what isn't a tag stays: a sign, an unknown name, an open end
    try expectText("[0:01] I <3 you, 1 < 2 > 0 {ok} &foo; & <i\n", "00:01.000 --> 00:02.000\nI <3 you, 1 < 2 > 0 {ok} &foo; & <i", false);
    // marks of direction stay, those that turn the text around go, and so do control characters and broken letters
    try expectText("[0:01] a\u{200E}\u{200F}b cde\u{FFFD}f\n", "00:01.000 --> 00:02.000\na&lrm;&rlm;b\x07\x1b &#27;&#0;c\u{202E}d\u{200B}\u{E0041}\u{85}e\xFFf", false);
    // a surrogate or too large a number is no letter
    try expectText("[0:01] a&#xD800;&#99999999;b\n", "00:01.000 --> 00:02.000\na&#xD800;&#99999999;b", false);
}

const rolling =
    \\WEBVTT
    \\
    \\00:00:00.160 --> 00:00:02.389 align:start position:0%
    \\ 
    \\hello<00:00:00.480><c> everyone</c>
    \\
    \\00:00:02.389 --> 00:00:02.399 align:start position:0%
    \\hello everyone
    \\ 
    \\
    \\00:00:02.399 --> 00:00:04.000 align:start position:0%
    \\hello everyone
    \\and<00:00:02.480><c> welcome</c>
    \\
    \\00:00:04.000 --> 00:00:04.010 align:start position:0%
    \\and welcome
    \\ 
    \\
;

test "subtitles_automatic_ones_roll" {
    try expectText("[0:00] hello everyone and welcome\n", rolling, true);
    // what a person wrote twice was said twice
    try expectText("[0:01] No. No.\n", "00:01.000 --> 00:02.000\nNo.\n\n00:02.000 --> 00:03.000\nNo.\n", false);
    // two lines roll by one, and by none
    try expectText("[0:01] a b c d\n", "00:01.000 --> 00:02.000\na\nb\n\n00:02.000 --> 00:03.000\nb\nc\n\n00:03.000 --> 00:04.000\nb\nc\n\n00:04.000 --> 00:05.000\nd\n", true);
}

test "subtitles_without_a_word" {
    try expectNone("");
    try expectNone("WEBVTT\n\nNOTE nothing\n");
    try expectNone("<!doctype html><p>Sign in --> here</p>");
    try expectNone("WEBVTT\n\n00:01.000 --> 00:02.000\n<i> </i>\n\n");
    try expectNone("WEBVTT\n\n00:01.000 --> ");
    try expectNone("99999999999999999999:00:01.000 --> 2\na");
}

test "subtitles_limits" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = "00:01.000 --> 00:02.000\nabcd\n\n00:02.000 --> 00:03.000\néé\n";
    const text = (try toText(a, two, false, .{ .text = 14 })).?;
    try t.expectEqualStrings("[0:01] abcd é\n" ++ cut_line ++ "\n", text.text);
    try t.expect(text.cut);
    const input = (try toText(a, two, false, .{ .input = 40 })).?;
    try t.expectEqualStrings("[0:01] abcd\n" ++ cut_line ++ "\n", input.text);
    try t.expect(input.cut);
    // a file cut off in a word: what is there counts
    try t.expectEqualStrings("[0:01] ab\n", (try toText(a, two[0..26], false, .{})).?.text);
}

test "subtitles_take_linear_time" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "00:01.000 --> 00:02.000\n";
    for ([_][]const u8{ "<a", "&", "{\\", "&#", "<1:", "a\n", "\n", "00:01.000 --> ", head ++ "a\n\n", " \n", "\xF0" }) |piece| for ([_]bool{ false, true }) |automatic| {
        const big = try t.allocator.alloc(u8, 1 << 20);
        defer t.allocator.free(big);
        for (big, 0..) |*b, i| b.* = if (i < head.len) head[i] else piece[(i - head.len) % piece.len];
        _ = try toText(a, big, automatic, .{});
        _ = arena.reset(.free_all);
    };
}

test "subtitles_clock" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("0:00", try clock(a, 0));
    try t.expectEqualStrings("21:04", try clock(a, 1264));
    try t.expectEqualStrings("59:59", try clock(a, 3599));
    try t.expectEqualStrings("1:00:00", try clock(a, 3600));
}

test "subtitles_names" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "de", "pt-BR", "zh-Hans", "en_US", "a.b", "a*|$", "Français" }) |c| try t.expect(valid(c));
    for ([_][]const u8{ "", "-de", "a b", "a/b", "a\\b", "a,b", "a\nb", "a\x00", "..", "a\xFF", &@as([65]u8, @splat('a')) }) |c| try t.expect(!valid(c));
    try t.expectEqualStrings("^de$", try only(a, "de"));
    try t.expectEqualStrings("^pt\\-BR$", try only(a, "pt-BR"));
    try t.expectEqualStrings("^a\\.\\*\\|\\$\\($", try only(a, "a.*|$("));
    try t.expectEqualStrings("^é_1$", try only(a, "é_1"));
    const got = try names(a, &.{ "live_chat", "de", "danmaku", "rechat", "../x", "comments", "cues", "fr", "" });
    try t.expectEqual(2, got.len);
    try t.expectEqualStrings("de", got[0]);
    try t.expectEqualStrings("fr", got[1]);
}

test "subtitles_which_to_take" {
    const L = []const []const u8;
    const none: L = &.{};
    const Row = struct { video: []const u8 = "", persons: L = none, autos: L = none, want: ?[]const u8 = null, code: ?[]const u8, automatic: bool = false, translated: bool = false };
    const rows = [_]Row{
        // with a language: a person's in it, then the automatic ones
        .{ .video = "en", .persons = &.{ "en", "de" }, .autos = &.{ "en-orig", "en", "de" }, .want = "de", .code = "de" },
        .{ .video = "en", .persons = &.{"en"}, .autos = &.{ "en-orig", "en", "de" }, .want = "de", .code = "de", .automatic = true, .translated = true },
        .{ .video = "de", .autos = &.{ "en", "de", "de-orig" }, .want = "de", .code = "de-orig", .automatic = true },
        .{ .video = "de", .persons = &.{ "fr", "de-AT" }, .want = "de", .code = "de-AT" },
        .{ .video = "de", .persons = &.{ "de-CH", "de" }, .want = "de-AT", .code = "de" },
        .{ .video = "de", .persons = &.{"de-CH"}, .want = "de-AT", .code = "de-CH" },
        .{ .video = "pt", .persons = &.{ "pt", "pt-BR" }, .want = "PT-br", .code = "pt-BR" },
        .{ .video = "en", .persons = &.{"en"}, .autos = &.{"en"}, .want = "de", .code = null },
        // `den` is not `de`
        .{ .persons = &.{"den"}, .want = "de", .code = null },
        // the video's language isn't known: nothing is said of a translation
        .{ .autos = &.{ "en", "de" }, .want = "de", .code = "de", .automatic = true },
        // it is known by its `-orig`
        .{ .autos = &.{ "en-orig", "de" }, .want = "de", .code = "de", .automatic = true, .translated = true },
        // without one: a person's in the video's language
        .{ .video = "de", .persons = &.{ "en", "de" }, .autos = &.{"de-orig"}, .code = "de" },
        .{ .persons = &.{ "en", "de" }, .autos = &.{ "fr", "de-orig" }, .code = "de" },
        // the automatic ones of the original
        .{ .video = "de", .persons = &.{"en"}, .autos = &.{ "en", "de", "de-orig" }, .code = "de-orig", .automatic = true },
        .{ .video = "de-DE", .persons = &.{"en"}, .autos = &.{ "en", "de" }, .code = "de", .automatic = true },
        // the first of a person's
        .{ .persons = &.{ "fr", "en" }, .autos = &.{ "en", "de" }, .code = "fr" },
        .{ .video = "ja", .persons = &.{ "fr", "en" }, .code = "fr" },
        // the only automatic one
        .{ .autos = &.{"it"}, .code = "it", .automatic = true },
        .{ .video = "en", .autos = &.{"it"}, .code = "it", .automatic = true, .translated = true },
        .{ .autos = &.{ "it", "en" }, .code = null },
        .{ .video = "en", .code = null },
    };
    for (rows, 0..) |r, i| {
        errdefer std.debug.print("row {d}\n", .{i});
        const got = pick(r.video, r.persons, r.autos, r.want);
        if (r.code) |code| {
            try t.expect(got != null);
            try t.expectEqualStrings(code, got.?.code);
            try t.expectEqual(r.automatic, got.?.automatic);
            try t.expectEqual(r.translated, got.?.translated);
        } else try t.expectEqual(null, got);
    }
}
