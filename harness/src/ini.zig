//! The INI reader harness's settings files share: config.ini, mcp.ini,
//! logins.ini, connectors.ini, folders.ini, environments.ini, triggers.ini
//! (and the old tasks.ini and briefs.ini), home.ini and mail.ini. It began
//! as the MCP servers' own `src/ini.zig`, so harness reads the files it
//! writes for them (home.ini, mail.ini) as they do.
//!
//! - A BOM at the start is dropped, and `\r\n` reads as `\n`.
//! - `[NAME]` starts a section; NAME is trimmed, its inner spaces kept
//!   (`[worker grok]`, `[work/my notes]`).
//! - `key = value` splits at the first `=`; key and value are trimmed.
//!   Quotes stay in the value as written: the value's own reader takes
//!   them (mcp.ini's `command`, for one).
//! - Comments: see `Comments`. No comment rule knows quotes.
//! - Any other line, `[` without `]`, `[]` and `= value` with no key do
//!   not read: the reader says which line and why.
const std = @import("std");

/// Where a comment starts.
pub const Comments = enum {
    /// At `;` or `#` at the start of a line or after a space or tab, so an
    /// address's `#part` and a value like `a;b` stay whole. The default.
    after_space,
    /// Only a whole line whose first character past spaces is `;` or `#`:
    /// free text keeps both (triggers.ini's `say`, `do` and `check`).
    whole_line,
};

pub const Options = struct { comments: Comments = .after_space };

/// Why a line does not read.
pub const Problem = enum {
    /// `[` with no `]` at the end.
    unclosed,
    /// `[]`.
    unnamed,
    /// Neither a header nor `key = value`.
    not_key_value,
    /// `= value`.
    no_key,

    pub fn why(p: Problem) []const u8 {
        return switch (p) {
            .unclosed => "a [section] line ends with ]",
            .unnamed => "a [section] needs a name",
            .not_key_value => "not a [section] or key = value line",
            .no_key => "a key = value line needs its key",
        };
    }

    /// Whether the line was meant as a header.
    pub fn header(p: Problem) bool {
        return p == .unclosed or p == .unnamed;
    }
};

pub const Header = struct { section: []const u8, line: usize };
pub const Entry = struct { section: []const u8, key: []const u8, value: []const u8, line: usize };
pub const Item = union(enum) { header: Header, entry: Entry };

/// The first line that does not read, and why.
pub const Diag = struct { line: usize = 0, why: []const u8 = "" };

const bom = "\xEF\xBB\xBF";

/// `text` without the BOM it may start with: the reader drops it, and so
/// does whatever looks for a header on a file's first line.
pub fn dropBom(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
}

/// The lines of a text, one header or key line at a time; blank lines
/// and comments are passed over. After error.BadIni, `line` and `problem`
/// say where and why, and `next` goes on with the line after it.
pub const Reader = struct {
    rest: std.mem.SplitIterator(u8, .scalar),
    comments: Comments,
    /// The section of the lines being read: the last header's ("" before one).
    section: []const u8 = "",
    /// The line just read, from 1.
    line: usize = 0,
    problem: Problem = .not_key_value,
    /// The line just read and the one before it, as written (without `\r`).
    raw: []const u8 = "",
    before: []const u8 = "",

    pub fn init(text: []const u8, opts: Options) Reader {
        return .{ .rest = std.mem.splitScalar(u8, dropBom(text), '\n'), .comments = opts.comments };
    }

    /// The next header or key line; null at the end.
    pub fn next(r: *Reader) error{BadIni}!?Item {
        while (r.rest.next()) |raw_in| {
            r.line += 1;
            r.before = r.raw;
            r.raw = std.mem.trimEnd(u8, raw_in, "\r");
            const line = std.mem.trim(u8, uncomment(r.raw, r.comments), " \t\r");
            if (line.len == 0) continue;
            if (line[0] == '[') {
                // the keys under a header that doesn't read are no section's
                // a reader asks for (none starts with `[`), never the one before
                if (line[line.len - 1] != ']' or line.len < 2) {
                    r.section = line;
                    return r.fail(.unclosed);
                }
                const section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                if (section.len == 0) {
                    r.section = line;
                    return r.fail(.unnamed);
                }
                r.section = section;
                return .{ .header = .{ .section = section, .line = r.line } };
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return r.fail(.not_key_value);
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) return r.fail(.no_key);
            return .{ .entry = .{ .section = r.section, .key = key, .value = std.mem.trim(u8, line[eq + 1 ..], " \t"), .line = r.line } };
        }
        return null;
    }

    fn fail(r: *Reader, p: Problem) error{BadIni} {
        r.problem = p;
        return error.BadIni;
    }
};

/// Every key line of `text`, in order; on a line that does not read,
/// error.BadIni and that line and why in `diag`.
pub fn read(arena: std.mem.Allocator, text: []const u8, opts: Options, diag: *Diag) (error{BadIni} || std.mem.Allocator.Error)![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var r: Reader = .init(text, opts);
    while (true) {
        const item = r.next() catch |e| {
            diag.* = .{ .line = r.line, .why = r.problem.why() };
            return e;
        } orelse break;
        switch (item) {
            .header => {},
            .entry => |e| try out.append(arena, e),
        }
    }
    return out.items;
}

/// The headers of `text`, in order, one with no keys under it too. Lines
/// that do not read are passed over: the file's own reader names them.
pub fn headers(arena: std.mem.Allocator, text: []const u8, opts: Options) std.mem.Allocator.Error![]Header {
    var out: std.ArrayList(Header) = .empty;
    var r: Reader = .init(text, opts);
    while (true) {
        const item = (r.next() catch continue) orelse break;
        switch (item) {
            .header => |h| try out.append(arena, h),
            .entry => {},
        }
    }
    return out.items;
}

/// `raw` up to its comment, by the `after_space` rule.
pub fn stripComment(raw: []const u8) []const u8 {
    for (raw, 0..) |c, i| {
        if ((c == ';' or c == '#') and (i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t')) return raw[0..i];
    }
    return raw;
}

/// Whether `raw` is a whole comment line: its first character past
/// spaces is `;` or `#`.
pub fn isComment(raw: []const u8) bool {
    const tl = std.mem.trimStart(u8, raw, " \t");
    return tl.len > 0 and (tl[0] == ';' or tl[0] == '#');
}

fn uncomment(raw: []const u8, comments: Comments) []const u8 {
    return switch (comments) {
        .after_space => stripComment(raw),
        .whole_line => if (isComment(raw)) "" else raw,
    };
}

/// The section a line starts, as the reader reads it (comment dropped,
/// name trimmed); null when it is no header.
pub fn sectionOf(raw: []const u8, opts: Options) ?[]const u8 {
    // the file's first line may start with a BOM, which the reader drops
    const line = std.mem.trim(u8, uncomment(dropBom(raw), opts.comments), " \t\r");
    if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') return null;
    const section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
    return if (section.len == 0) null else section;
}

/// Whether a key or section name can be said back in a note: 1 to 40 of
/// A-Z, a-z, 0-9, `_`, `-` and `.` (and inner spaces when `spaces`). A
/// line whose only `=` ends a pasted credential has it as its key.
pub fn sayable(word: []const u8, spaces: bool) bool {
    if (word.len == 0 or word.len > 40) return false;
    for (word) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or (spaces and c == ' '))) return false;
    return true;
}

/// Whether a key names a place for a secret (`token`, `password`,
/// `api_key`, …), in any case: its value is never said back.
pub fn secretKey(key: []const u8) bool {
    var buf: [64]u8 = undefined;
    if (key.len > buf.len) return false;
    const k = std.ascii.lowerString(&buf, key);
    for ([_][]const u8{ "key", "token", "secret", "password", "pass", "passwd", "otp", "totp" }) |w| if (std.mem.eql(u8, k, w)) return true;
    for ([_][]const u8{ "_key", "_token", "_secret", "_password", "-key", "-token", "-secret", "-password" }) |w| if (std.mem.endsWith(u8, k, w)) return true;
    return false;
}

/// "WORD NAME" → NAME as written (`[worker grok]`); null for another word
/// or the word alone.
pub fn named(section: []const u8, word: []const u8) ?[]const u8 {
    if (section.len <= word.len or !std.mem.startsWith(u8, section, word)) return null;
    if (section[word.len] != ' ' and section[word.len] != '\t') return null;
    return std.mem.trim(u8, section[word.len..], " \t");
}

const t = std.testing;

test "ini_reads_sections_names_values_and_comments_after_a_space" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diag = .{};
    const e = try read(a, "; top\n[car]\nname = A car ; trailing\n[bus party]\ndbc=x#y.dbc\nurl = https://x.example/#frag # note\nlist = a;b\ncommand = \"a b\" --tag #x\n", .{}, &diag);
    try t.expectEqual(5, e.len);
    try t.expectEqualStrings("car", e[0].section);
    try t.expectEqualStrings("A car", e[0].value);
    try t.expectEqual(3, e[0].line);
    // a section with a name keeps it, inner space and all
    try t.expectEqualStrings("bus party", e[1].section);
    try t.expectEqualStrings("party", named(e[1].section, "bus").?);
    try t.expect(named("buses x", "bus") == null);
    try t.expect(named("bus", "bus") == null);
    try t.expectEqualStrings("x#y.dbc", e[1].value);
    try t.expectEqualStrings("https://x.example/#frag", e[2].value);
    try t.expectEqualStrings("a;b", e[3].value);
    // no quoting: a comment after a space ends the value, quotes stay
    try t.expectEqualStrings("\"a b\" --tag", e[4].value);
    try t.expectEqual(8, e[4].line);
}

test "ini_whole_line_comments_keep_free_text" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diag = .{};
    const e = try read(a, "  ; a comment\n# another\n[pr]\nsay = PR #{n}; x # y\n", .{ .comments = .whole_line }, &diag);
    try t.expectEqual(1, e.len);
    try t.expectEqualStrings("PR #{n}; x # y", e[0].value);
    try t.expect(isComment("  ; x") and isComment("#x") and !isComment("a ; x") and !isComment(""));
}

test "ini_reads_crlf_and_a_bom_and_keeps_headers_without_keys" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "\xEF\xBB\xBF[model]\r\nurl = http://127.0.0.1:1 \r\n[client empty] ; no keys\r\n\r\n[search]\r\nkey = s\r\n";
    var diag: Diag = .{};
    const e = try read(a, text, .{}, &diag);
    try t.expectEqual(2, e.len);
    try t.expectEqualStrings("model", e[0].section);
    try t.expectEqualStrings("http://127.0.0.1:1", e[0].value);
    try t.expectEqualStrings("s", e[1].value);
    try t.expectEqual(6, e[1].line);
    const h = try headers(a, text, .{});
    try t.expectEqual(3, h.len);
    try t.expectEqualStrings("client empty", h[1].section);
    try t.expectEqual(3, h[1].line);
    try t.expectEqualStrings("client empty", sectionOf("[client empty] ; no keys", .{}).?);
    try t.expectEqualStrings("a b", sectionOf("  [ a b ]\r", .{}).?);
    try t.expect(sectionOf("[x] y", .{}) == null and sectionOf("[]", .{}) == null and sectionOf("; [x]", .{}) == null);
}

test "ini_names_the_line_that_does_not_read_and_why" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, usize, Problem }{
        .{ "[car]\nno equals here\n", 2, .not_key_value },
        .{ "[car\nx = 1\n", 1, .unclosed },
        .{ "[a]\n[]\n", 2, .unnamed },
        .{ "[a]\n[ ]\n", 2, .unnamed },
        .{ "[\n", 1, .unclosed },
        .{ "a = 1\n = 2\n", 2, .no_key },
    }) |c| {
        var diag: Diag = .{};
        try t.expectError(error.BadIni, read(a, c[0], .{}, &diag));
        try t.expectEqual(c[1], diag.line);
        try t.expectEqualStrings(c[2].why(), diag.why);
    }
    // a key before any section is the caller's to refuse: its section is ""
    var diag: Diag = .{};
    try t.expectEqualStrings("", (try read(a, "top = 1\n", .{}, &diag))[0].section);
    // after a line that does not read the reader goes on
    var r: Reader = .init("[a]\nbad\nk = v\n", .{});
    try t.expect((try r.next()).? == .header);
    try t.expectError(error.BadIni, r.next());
    try t.expectEqual(2, r.line);
    try t.expectEqualStrings("v", (try r.next()).?.entry.value);
    try t.expect((try r.next()) == null);
    // the keys under a header that doesn't read are not the section's before
    for ([_][]const u8{ "[a]\nk = 1\n[b] x\nk = 2\n", "[a]\nk = 1\n[b\nk = 2\n", "[a]\nk = 1\n[]\nk = 2\n" }) |text| {
        var rb: Reader = .init(text, .{});
        try t.expect((try rb.next()).? == .header);
        try t.expectEqualStrings("a", (try rb.next()).?.entry.section);
        try t.expectError(error.BadIni, rb.next());
        const after = (try rb.next()).?.entry;
        try t.expectEqualStrings("2", after.value);
        try t.expect(after.section.len > 0 and after.section[0] == '[');
    }
}

test "ini_names_what_can_be_said_back" {
    try t.expect(sayable("private_model", false) and sayable("worker grok", true) and sayable("a.b-c", false));
    try t.expect(!sayable("worker grok", false) and !sayable("", false) and !sayable("Authorization: Basic dXNlcjpwYXNzd29yZA", false));
    try t.expect(sayable("a234567890123456789012345678901234567890", false));
    try t.expect(!sayable("a2345678901234567890123456789012345678901", false));
    try t.expect(secretKey("token") and secretKey("Password") and secretKey("client_secret") and secretKey("api_key") and secretKey("TOTP"));
    try t.expect(!secretKey("max_tokens") and !secretKey("site") and !secretKey("passkeys"));
    // a header after the file's BOM is found as the reader finds it
    try t.expectEqualStrings("model", sectionOf("\xEF\xBB\xBF[model]", .{}).?);
}

test "ini_reader_keeps_the_line_before_a_header" {
    var r: Reader = .init("; added by harness\n[x]\n", .{ .comments = .whole_line });
    const h = (try r.next()).?.header;
    try t.expectEqual(2, h.line);
    try t.expectEqualStrings("; added by harness", r.before);
}
