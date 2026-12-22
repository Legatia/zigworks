//! The little Markdown the agent may write (agent.zig's `plain_line`):
//! **bold**, *italic* (or _italic_), `code`, ``` code blocks ```, lines
//! starting with - for a list, and [text](https://link). A heading line
//! (# Title) is shown bold. For Telegram the marks become message
//! entities over the plain text (no parse_mode: nothing the model writes
//! can make other markup, and nothing needs escaping); for speech the
//! marks are dropped. Anything that does not read as one of these is
//! left as it was typed. The desk's page reads the same forms by the same
//! rules (readForms in desk/desk.js): what changes here changes there.
const std = @import("std");
const telegram = @import("telegram.zig");

pub const Entity = telegram.Entity;

/// The text without its marks, and the entities over it (byte offsets).
pub const Rich = struct {
    text: []const u8,
    ents: []const Entity,
};

/// `src` as Telegram shows it: the marks taken out, entities in their place.
pub fn toEntities(a: std.mem.Allocator, src: []const u8) !Rich {
    var p: Parser = .{ .a = a };
    try p.blocks(src);
    return .{ .text = p.out.items, .ents = p.ents.items };
}

/// `src` without its marks (what is said aloud).
pub fn strip(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    return (try toEntities(a, src)).text;
}

/// Whether `src` has anything that may be a mark (most replies have none:
/// they are sent as they are).
pub fn hasMarks(src: []const u8) bool {
    return std.mem.indexOfAny(u8, src, "*_`[#\\") != null;
}

const Parser = struct {
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    ents: std.ArrayList(Entity) = .empty,

    /// Code blocks and heading lines; the rest a line at a time.
    fn blocks(p: *Parser, src: []const u8) !void {
        var i: usize = 0;
        while (i < src.len) {
            const eol = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const line = src[i..eol];
            const next = if (eol < src.len) eol + 1 else eol;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
                // its end: a line that starts with ``` too; none, and it is text
                if (fenceEnd(src, next)) |end| {
                    const body = std.mem.trimEnd(u8, src[next..end.body], "\r\n");
                    const at = p.out.items.len;
                    try p.out.appendSlice(p.a, body);
                    if (body.len > 0) try p.ents.append(p.a, .{ .kind = .pre, .offset = at, .len = body.len });
                    i = end.after;
                    // the line break after the block stays
                    if (i > 0 and src[i - 1] == '\n') try p.out.append(p.a, '\n');
                    continue;
                }
            }
            if (headingText(line)) |h| {
                const at = p.out.items.len;
                try p.inline_(h);
                if (p.out.items.len > at) try p.ents.append(p.a, .{ .kind = .bold, .offset = at, .len = p.out.items.len - at });
            } else try p.inline_(line);
            if (eol < src.len) try p.out.append(p.a, '\n');
            i = next;
        }
    }

    /// One line's marks; marks never reach past the line.
    fn inline_(p: *Parser, s: []const u8) error{OutOfMemory}!void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            // \* and its like: the mark itself, typed
            if (c == '\\' and i + 1 < s.len and isMark(s[i + 1])) {
                try p.out.append(p.a, s[i + 1]);
                i += 2;
                continue;
            }
            if (c == '`') if (std.mem.indexOfScalarPos(u8, s, i + 1, '`')) |end| if (end > i + 1) {
                const at = p.out.items.len;
                try p.out.appendSlice(p.a, s[i + 1 .. end]);
                try p.ents.append(p.a, .{ .kind = .code, .offset = at, .len = end - i - 1 });
                i = end + 1;
                continue;
            };
            if ((c == '*' or c == '_') and i + 1 < s.len and s[i + 1] == c) {
                if (closing(s, i + 2, &.{ c, c })) |end| {
                    try p.span(.bold, s[i + 2 .. end]);
                    i = end + 2;
                    continue;
                }
            }
            if ((c == '*' or c == '_') and opens(s, i)) {
                if (closingOne(s, i + 1, c)) |end| {
                    try p.span(.italic, s[i + 1 .. end]);
                    i = end + 1;
                    continue;
                }
            }
            if (c == '[') if (link(s, i)) |l| {
                const at = p.out.items.len;
                try p.inline_(l.text);
                if (p.out.items.len > at) try p.ents.append(p.a, .{ .kind = .text_link, .offset = at, .len = p.out.items.len - at, .url = l.url });
                i = l.after;
                continue;
            };
            try p.out.append(p.a, c);
            i += 1;
        }
    }

    fn span(p: *Parser, kind: Entity.Kind, inner: []const u8) error{OutOfMemory}!void {
        const at = p.out.items.len;
        try p.inline_(inner);
        if (p.out.items.len > at) try p.ents.append(p.a, .{ .kind = kind, .offset = at, .len = p.out.items.len - at });
    }
};

fn isMark(c: u8) bool {
    return switch (c) {
        '*', '_', '`', '[', ']', '(', ')', '#', '\\' => true,
        else => false,
    };
}

const Fence = struct { body: usize, after: usize };

/// The end of a code block whose body starts at `from`: where its body
/// ends and where the text after its closing line starts.
fn fenceEnd(src: []const u8, from: usize) ?Fence {
    var i = from;
    while (i < src.len) {
        const eol = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, src[i..eol], " "), "```"))
            return .{ .body = i, .after = if (eol < src.len) eol + 1 else eol };
        i = if (eol < src.len) eol + 1 else eol;
        if (eol == src.len) break;
    }
    return null;
}

/// A heading line's words ("# Title" → "Title"); null: not one.
fn headingText(line: []const u8) ?[]const u8 {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6 or n >= line.len or line[n] != ' ') return null;
    const rest = std.mem.trim(u8, line[n..], " \r");
    return if (rest.len > 0) rest else null;
}

/// A single * or _ at `i` may open: a word starts right after it, and for
/// _ no word goes on right before it (snake_case stays).
fn opens(s: []const u8, i: usize) bool {
    if (i + 1 >= s.len or s[i + 1] == ' ' or s[i + 1] == s[i]) return false;
    if (s[i] == '_' and i > 0 and std.ascii.isAlphanumeric(s[i - 1])) return false;
    // "2 * 3" and a list's "* item" are no marks
    if (i > 0 and s[i - 1] == s[i]) return false;
    return true;
}

/// Where the single `c` that closes an italic from `from` is: after a
/// non-space, and for _ with no word going on after it.
fn closingOne(s: []const u8, from: usize, c: u8) ?usize {
    var j = from;
    while (j < s.len) : (j += 1) {
        if (s[j] == '\\') {
            j += 1;
            continue;
        }
        if (s[j] != c) continue;
        // part of a ** pair: not this one's end
        if (j + 1 < s.len and s[j + 1] == c) {
            j += 1;
            continue;
        }
        if (j == from or s[j - 1] == ' ') continue;
        if (c == '_' and j + 1 < s.len and std.ascii.isAlphanumeric(s[j + 1])) continue;
        return j;
    }
    return null;
}

/// Where the pair `mark` that closes a bold from `from` is; the bold has
/// words, not starting or ending in a space.
fn closing(s: []const u8, from: usize, mark: []const u8) ?usize {
    if (from >= s.len or s[from] == ' ') return null;
    var j = from;
    while (std.mem.indexOfPos(u8, s, j, mark)) |end| {
        if (end > from and s[end - 1] != ' ' and s[end - 1] != '\\') return end;
        j = end + 1;
    }
    return null;
}

const Link = struct { text: []const u8, url: []const u8, after: usize };

/// [text](url) at `i`, with an http(s) address and no space in it.
fn link(s: []const u8, i: usize) ?Link {
    const close = std.mem.indexOfScalarPos(u8, s, i + 1, ']') orelse return null;
    if (close == i + 1 or close + 1 >= s.len or s[close + 1] != '(') return null;
    const end = std.mem.indexOfScalarPos(u8, s, close + 2, ')') orelse return null;
    const url = s[close + 2 .. end];
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return null;
    if (std.mem.indexOfAny(u8, url, " \t") != null) return null;
    return .{ .text = s[i + 1 .. close], .url = url, .after = end + 1 };
}

const t = std.testing;

fn has(r: Rich, kind: Entity.Kind, covered: []const u8) bool {
    for (r.ents) |e| if (e.kind == kind and std.mem.eql(u8, r.text[e.offset .. e.offset + e.len], covered)) return true;
    return false;
}

test "the_agents_markdown_becomes_entities_over_plain_text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try toEntities(a, "## Triggers\n**Next:** run `zig build` and *then* [the docs](https://ziglang.org/doc).\n- one\n- two");
    try t.expectEqualStrings("Triggers\nNext: run zig build and then the docs.\n- one\n- two", r.text);
    try t.expect(has(r, .bold, "Triggers"));
    try t.expect(has(r, .bold, "Next:"));
    try t.expect(has(r, .code, "zig build"));
    try t.expect(has(r, .italic, "then"));
    try t.expect(has(r, .text_link, "the docs"));
    for (r.ents) |e| if (e.kind == .text_link) try t.expectEqualStrings("https://ziglang.org/doc", e.url);
}

test "a_code_block_is_one_pre_entity_and_its_marks_stay" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try toEntities(a, "Try:\n```zig\nconst x = a * b; // **not bold**\n```\nDone.");
    try t.expectEqualStrings("Try:\nconst x = a * b; // **not bold**\nDone.", r.text);
    try t.expectEqual(1, r.ents.len);
    try t.expect(has(r, .pre, "const x = a * b; // **not bold**"));
}

test "what_is_no_mark_is_left_as_typed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "2 * 3 = 6 and 4 * 5 = 20",
        "snake_case_name and my_var",
        "*/5 * * * * cron",
        "an open ** with no end",
        "a [link](not a url) and [x](ftp://y)",
        "#hashtag and C# code",
        "```\nno closing fence",
        "",
    }) |s| {
        const r = try toEntities(a, s);
        try t.expectEqualStrings(s, r.text);
        try t.expectEqual(0, r.ents.len);
    }
    // a mark typed with a backslash is the mark itself
    const r = try toEntities(a, "\\*not italic\\*");
    try t.expectEqualStrings("*not italic*", r.text);
    try t.expectEqual(0, r.ents.len);
}

test "speech_gets_the_words_without_the_marks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("The door is locked. Check the hallway light.", try strip(a, "The door is **locked**. Check the _hallway_ light."));
    try t.expect(!hasMarks("Plain words, nothing else."));
}
