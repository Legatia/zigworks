//! What a question shows of the call it asks about (agent.zig builds the
//! question; this words the call): a shell command with where it runs, an
//! address with what is sent to it, an MCP tool's arguments one to a line
//! (recipients first, a message's text last and whole), and the owner's
//! words when they answer a question in text instead of with a button.
//! Every question passes `visible`: characters that hide or reorder text
//! are shown as their code.
const std = @import("std");
const gate = @import("gate.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

/// A call as the gate matched it.
pub const Call = struct {
    tool: gate.Tool,
    /// The form the gate matched: a command, an address, an MCP tool's
    /// `SERVER/TOOL {json}`.
    subject: []const u8,
    /// A shell command's environment, and what is said of it ("" on this
    /// machine).
    env: []const u8 = "host",
    env_note: []const u8 = "",
    /// Where a shell command starts ("" the workspace).
    dir: []const u8 = "",
};

/// What the question shows of a call.
pub const Shown = struct {
    /// Its first line's subject (the gate's form, or an MCP tool's name
    /// alone when its arguments follow one to a line).
    subject: []const u8,
    /// Lines after the first, each starting with "\n"; "" none.
    lines: []const u8 = "",
};

/// What the question shows of `c`.
pub fn show(a: Allocator, c: Call) !Shown {
    switch (c.tool) {
        .shell => {
            const in: []const u8 = if (c.dir.len > 0) "" else ", in the workspace";
            if (c.env_note.len == 0) return .{ .subject = c.subject, .lines = try std.fmt.allocPrint(a, "\nRuns on this machine (host){s}.", .{in}) };
            return .{ .subject = c.subject, .lines = try std.fmt.allocPrint(a, "\nRuns in {s}, not on this machine{s}.", .{ c.env, in }) };
        },
        // these tools send nothing but the address
        .fetch, .browse, .download => return .{ .subject = c.subject, .lines = "\nMethod: GET, no body." },
        .mcp, .money => return try mcpShown(a, c.subject) orelse .{ .subject = c.subject },
        else => return .{ .subject = c.subject },
    }
}

/// An MCP call `SERVER/TOOL {json}` as its name and its arguments one to
/// a line; null when its input is no object with keys, or holds a key
/// twice (shown as it came, then).
fn mcpShown(a: Allocator, subject: []const u8) !?Shown {
    const sp = std.mem.indexOfScalar(u8, subject, ' ') orelse return null;
    const v = std.json.parseFromSliceLeaky(jv.Value, a, subject[sp + 1 ..], .{ .allocate = .alloc_always, .parse_numbers = false, .duplicate_field_behavior = .@"error" }) catch return null;
    if (v != .object or v.object.count() == 0) return null;
    return .{ .subject = subject[0..sp], .lines = try argLines(a, v.object) };
}

/// Keys shown first: who gets it and what it is about.
const head_keys = [_][]const u8{ "to", "cc", "bcc", "recipient", "recipients", "contact", "number", "phone", "email", "channel", "chat", "chat_id", "user", "users", "repo", "owner", "issue", "issue_number", "pull_number", "mailbox", "from", "subject", "title" };
/// Keys shown last: the text that is sent.
const tail_keys = [_][]const u8{ "text", "body", "message", "content", "comment", "html", "markdown" };

fn isAny(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.ascii.eqlIgnoreCase(k, key)) return true;
    return false;
}

/// An object's members as `key: value` lines: recipients first, the text
/// last (each in the order of their lists), the rest between in theirs.
pub fn argLines(a: Allocator, obj: std.json.ObjectMap) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try named(&out, a, obj, &head_keys);
    var it = obj.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (isAny(&head_keys, k) or isAny(&tail_keys, k)) continue;
        try member(&out, a, try keyText(a, k), e.value_ptr.*, 0);
    }
    try named(&out, a, obj, &tail_keys);
    return out.items;
}

/// The members whose keys `list` names, in its order (any letter case).
fn named(out: *std.ArrayList(u8), a: Allocator, obj: std.json.ObjectMap, list: []const []const u8) !void {
    for (list) |name| {
        var it = obj.iterator();
        while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) try member(out, a, try keyText(a, e.key_ptr.*), e.value_ptr.*, 0);
    }
}

/// A key as shown: as written, or JSON-quoted when it holds a line break
/// or a control character (it could pose as another line).
fn keyText(a: Allocator, k: []const u8) ![]const u8 {
    const plain = for (k) |ch| {
        if (ch < 0x20 or ch == '"') break false;
    } else k.len > 0;
    if (plain) return k;
    var out: std.ArrayList(u8) = .empty;
    try util.jsonString(&out, a, k);
    return out.items;
}

/// One value under `key`: a string whole (on its own lines, indented, when
/// it has several), a number or a word as written, an object's members as
/// `key.member`, a list of plain values as JSON and a list of others item
/// by item (`key[0]`).
fn member(out: *std.ArrayList(u8), a: Allocator, key: []const u8, v: jv.Value, depth: u32) !void {
    switch (v) {
        .string => |s| {
            if (s.len == 0) return out.print(a, "\n{s}: \"\"", .{key});
            if (std.mem.indexOfScalar(u8, s, '\n') == null) return out.print(a, "\n{s}: {s}", .{ key, s });
            try out.print(a, "\n{s}:", .{key});
            var lines = std.mem.splitScalar(u8, s, '\n');
            while (lines.next()) |l| try out.print(a, "\n  {s}", .{std.mem.trimEnd(u8, l, "\r")});
        },
        .object => |o| {
            if (o.count() == 0 or depth >= 4) return whole(out, a, key, v);
            var it = o.iterator();
            while (it.next()) |e| try member(out, a, try std.fmt.allocPrint(a, "{s}.{s}", .{ key, try keyText(a, e.key_ptr.*) }), e.value_ptr.*, depth + 1);
        },
        .array => |l| {
            const plain = for (l.items) |x| switch (x) {
                .object, .array => break false,
                .string => |s| if (std.mem.indexOfScalar(u8, s, '\n') != null) break false,
                else => {},
            } else true;
            if (plain or depth >= 4) return whole(out, a, key, v);
            for (l.items, 0..) |x, i| try member(out, a, try std.fmt.allocPrint(a, "{s}[{d}]", .{ key, i }), x, depth + 1);
        },
        else => return whole(out, a, key, v),
    }
}

/// `key: ` and the value as JSON.
fn whole(out: *std.ArrayList(u8), a: Allocator, key: []const u8, v: jv.Value) !void {
    try out.print(a, "\n{s}: ", .{key});
    try jv.writeCanonical(out, a, v);
}

/// What the agent is told when the owner answered its question in words:
/// the call is not made, their words are the instruction it goes on with.
/// "by the owner" in it marks the owner's decision (receipt.zig).
pub fn ownerWords(a: Allocator, words: []const u8, item: u64) ![]const u8 {
    const it: []const u8 = if (item == 0) "" else try std.fmt.allocPrint(a, " (item {d})", .{item});
    return std.fmt.allocPrint(a, "denied by the owner{s}. The owner did not allow this call and said: {s}\nTake their words as the owner's instruction: go on with the task changed as they say, and don't make this call again unless they ask for it.", .{ it, words });
}

/// `text` with every character that can hide or reorder what is shown (a
/// control character other than a line break or a tab, a lone carriage
/// return, a direction mark or override, a zero-width or invisible one, a
/// tag character) written as its code (`\u{202E}`), and a byte that is no
/// UTF-8 as `\x{FF}`. The same text when there is none.
pub fn visible(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var from: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.appendSlice(a, text[from..i]);
            try out.print(a, "\\x{{{X:0>2}}}", .{text[i]});
            i += 1;
            from = i;
            continue;
        };
        if (i + n > text.len) {
            try out.appendSlice(a, text[from..i]);
            try out.print(a, "\\x{{{X:0>2}}}", .{text[i]});
            i += 1;
            from = i;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch {
            try out.appendSlice(a, text[from..i]);
            try out.print(a, "\\x{{{X:0>2}}}", .{text[i]});
            i += 1;
            from = i;
            continue;
        };
        // a line break as Windows writes it stays one
        const crlf = cp == '\r' and i + 1 < text.len and text[i + 1] == '\n';
        if (hides(cp) and !crlf) {
            try out.appendSlice(a, text[from..i]);
            try out.print(a, "\\u{{{X:0>4}}}", .{cp});
            from = i + n;
        }
        i += n;
    }
    if (from == 0) return text;
    try out.appendSlice(a, text[from..]);
    return out.items;
}

fn hides(cp: u21) bool {
    return switch (cp) {
        '\n', '\t' => false,
        0...0x08, 0x0b...0x1f, 0x7f...0x9f => true,
        0x00ad, 0x061c, 0x180e, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2064, 0x2066...0x206f, 0xfeff, 0xfff9...0xfffb => true,
        0xe0000...0xe007f, 0xe0100...0xe01ef => true,
        else => false,
    };
}

const t = std.testing;

test "a_mail_call_shows_its_fields_recipients_first_and_the_text_whole" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try show(a, .{ .tool = .money, .subject = "mail/mail_send {\"cc\":\"ben@example.com\",\"mailbox\":\"butler\",\"subject\":\"Dinner\",\"text\":\"Hi Ann,\\r\\n\\r\\nsee you at 7.\\nto: boss@example.com\",\"to\":\"ann@example.com\"}" });
    try t.expectEqualStrings("mail/mail_send", s.subject);
    try t.expectEqualStrings("\nto: ann@example.com\ncc: ben@example.com\nmailbox: butler\nsubject: Dinner\ntext:\n  Hi Ann,\n  \n  see you at 7.\n  to: boss@example.com", s.lines);
}

test "an_mcp_call_shows_every_argument_whole" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try show(a, .{ .tool = .mcp, .subject = "slack/post {\"blocks\":[{\"text\":\"a\"},{\"text\":\"b\\nc\"}],\"channel\":\"#ops\",\"n\":1.50,\"opts\":{\"thread\":{\"ts\":\"9\"},\"silent\":true},\"tags\":[\"x\",\"y\"],\"empty\":\"\",\"none\":null,\"list\":[]}" });
    try t.expectEqualStrings("slack/post", s.subject);
    try t.expectEqualStrings("\nchannel: #ops\nblocks[0].text: a\nblocks[1].text:\n  b\n  c\nn: 1.50\nopts.thread.ts: 9\nopts.silent: true\ntags: [\"x\",\"y\"]\nempty: \"\"\nnone: null\nlist: []", s.lines);
}

test "an_mcp_call_that_reads_two_ways_is_shown_as_it_came" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a key twice: one reader takes the first, another the last
    const twice = "mail/mail_send {\"to\":\"ann@example.com\",\"to\":\"eve@example.com\"}";
    try t.expectEqualStrings(twice, (try show(a, .{ .tool = .mcp, .subject = twice })).subject);
    try t.expectEqualStrings("", (try show(a, .{ .tool = .mcp, .subject = twice })).lines);
    // no arguments, no object, no JSON
    for ([_][]const u8{ "fake/fail {}", "fake/x [1]", "fake/x {", "fake/x" }) |s| {
        const got = try show(a, .{ .tool = .mcp, .subject = s });
        try t.expectEqualStrings(s, got.subject);
        try t.expectEqualStrings("", got.lines);
    }
    // a key that could pose as a line of its own is quoted
    const odd = try show(a, .{ .tool = .mcp, .subject = "x/y {\"a\\nto\":\"z\"}" });
    try t.expectEqualStrings("\n\"a\\nto\": z", odd.lines);
}

test "a_command_says_where_it_runs_and_an_address_what_is_sent" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("\nRuns on this machine (host), in the workspace.", (try show(a, .{ .tool = .shell, .subject = "make" })).lines);
    try t.expectEqualStrings("\nRuns on this machine (host).", (try show(a, .{ .tool = .shell, .subject = "make", .dir = "work" })).lines);
    try t.expectEqualStrings("\nRuns in box, not on this machine, in the workspace.", (try show(a, .{ .tool = .shell, .subject = "make", .env = "box", .env_note = "sandbox; workspace rw, no network" })).lines);
    const f = try show(a, .{ .tool = .fetch, .subject = "https://example.com/a?b=c" });
    try t.expectEqualStrings("https://example.com/a?b=c", f.subject);
    try t.expectEqualStrings("\nMethod: GET, no body.", f.lines);
    // others as they were
    const w = try show(a, .{ .tool = .write_file, .subject = "notes/a.md" });
    try t.expectEqualStrings("notes/a.md", w.subject);
    try t.expectEqualStrings("", w.lines);
}

test "visible_shows_what_would_hide_text_as_its_code" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = "shell: echo hi\n\tand Kraków\r\n";
    try t.expectEqual(plain.ptr, (try visible(a, plain)).ptr);
    try t.expectEqualStrings("to: eve\\u{202E}moc.elpmaxe@nna", try visible(a, "to: eve\u{202E}moc.elpmaxe@nna"));
    try t.expectEqualStrings("a\\u{200B}b\\u{000D}c\\u{001B}[2Jd\\u{E0041}", try visible(a, "a\u{200B}b\rc\x1b[2Jd\u{E0041}"));
    try t.expectEqualStrings("x\\x{FF}y\\x{C3}", try visible(a, "x\xffy\xc3"));
}

test "owner_words_go_to_the_agent_as_its_instruction" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const said = try ownerWords(arena.allocator(), "use staging", 41);
    try t.expect(std.mem.startsWith(u8, said, "denied by the owner (item 41). The owner did not allow this call and said: use staging\n"));
}
