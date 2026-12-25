//! JSON as the gate reads and writes it.
//!
//! A message is read strictly and written out anew, so that the server
//! (or the agent) gets exactly what was judged: a line that two readers
//! could take two ways (a key twice in one object) is no message here.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;

/// Lists and objects inside one another, at most.
pub const max_depth = 64;

/// `bytes` as one JSON value, numbers kept as written. Null when it is no
/// JSON, nests deeper than `max_depth`, or an object holds a key twice.
/// Everything is allocated in `a` (an arena).
pub fn parse(a: Allocator, bytes: []const u8) ?Value {
    if (tooDeep(bytes)) return null;
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch null;
}

fn tooDeep(bytes: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return true;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// `v` on one line.
pub fn text(a: Allocator, v: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

/// `s` as a JSON string, quotes and all.
pub fn quoted(a: Allocator, s: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, s, .{});
}

/// `v` on one line, the same however it was written: an object's keys in
/// byte order.
pub fn canonical(a: Allocator, v: Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeCanonical(&out, a, v);
    return out.toOwnedSlice(a);
}

fn writeCanonical(out: *std.ArrayList(u8), a: Allocator, v: Value) !void {
    switch (v) {
        .array => |list| {
            try out.append(a, '[');
            for (list.items, 0..) |x, i| {
                if (i > 0) try out.append(a, ',');
                try writeCanonical(out, a, x);
            }
            try out.append(a, ']');
        },
        .object => |obj| {
            const keys = try a.alloc([]const u8, obj.count());
            var it = obj.iterator();
            var n: usize = 0;
            while (it.next()) |e| : (n += 1) keys[n] = e.key_ptr.*;
            std.mem.sort([]const u8, keys, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
            try out.append(a, '{');
            for (keys, 0..) |k, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, try quoted(a, k));
                try out.append(a, ':');
                try writeCanonical(out, a, obj.get(k).?);
            }
            try out.append(a, '}');
        },
        else => try out.appendSlice(a, try text(a, v)),
    }
}

/// The field `key` of an object; null for a JSON null too, and for what
/// is no object.
pub fn get(v: ?Value, key: []const u8) ?Value {
    const x = v orelse return null;
    if (x != .object) return null;
    const got = x.object.get(key) orelse return null;
    return if (got == .null) null else got;
}

pub fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

/// Whether `v` can be a message's id: a string or a number.
pub fn isId(v: Value) bool {
    return switch (v) {
        .string, .integer, .float, .number_string => true,
        else => false,
    };
}

/// What a message's id is known by. A number by its value: 1, 1.0 and
/// 1e0 are one id to a reader that takes numbers as such, and so are two
/// long numbers that such a reader can't tell apart. A text by its text.
pub fn idKey(a: Allocator, id: Value) ![]u8 {
    const x: f64 = switch (id) {
        .string => |s| return std.fmt.allocPrint(a, "s{s}", .{s}),
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return std.fmt.allocPrint(a, "r{s}", .{s}),
        else => return std.fmt.allocPrint(a, "o{s}", .{try text(a, id)}),
    };
    if (x == 0) return a.dupe(u8, "n0");
    return std.fmt.allocPrint(a, "n{d}", .{x});
}

/// SHA-256 of `parts`, each followed by a zero byte, in hex.
pub fn digest(parts: []const []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (parts) |p| {
        h.update(p);
        h.update(&.{0});
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

/// `s`, at most `max` bytes of it, ending at a character's end.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

/// `s` for a terminal: a character that moves the cursor, changes what is
/// shown or turns the reading order (the control characters, the marks for
/// right-to-left text, the ones without width) is a "?", and so is a byte
/// that is no character. What the owner is asked to allow must read as it
/// is.
pub fn forScreen(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            try out.append(a, if (c < 0x20 or c == 0x7f) '?' else c);
            i += 1;
            continue;
        }
        const n: usize = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const cp: ?u21 = if (n == 0 or i + n > s.len) null else std.unicode.utf8Decode(s[i..][0..n]) catch null;
        const point = cp orelse {
            try out.append(a, '?');
            i += 1;
            continue;
        };
        const hidden = (point >= 0x80 and point <= 0x9f) or (point >= 0x200b and point <= 0x200f) or
            (point >= 0x202a and point <= 0x202e) or (point >= 0x2066 and point <= 0x2069) or point == 0xfeff;
        if (hidden) try out.append(a, '?') else try out.appendSlice(a, s[i..][0..n]);
        i += n;
    }
    return out.toOwnedSlice(a);
}

// ---- tests ----

const t = std.testing;

test "a_line_is_read_strictly_and_written_the_same_however_it_came" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v = parse(a, " {\"b\": 1.50, \"a\": [true, null, \"x\\ny\"], \"n\": 12345678901234567890} ").?;
    // numbers as they were written; no line break inside a line
    try t.expectEqualStrings("{\"b\":1.50,\"a\":[true,null,\"x\\ny\"],\"n\":12345678901234567890}", try text(a, v));
    try t.expectEqualStrings("{\"a\":[true,null,\"x\\ny\"],\"b\":1.50,\"n\":12345678901234567890}", try canonical(a, v));
    try t.expectEqualStrings(try canonical(a, parse(a, "{\"x\":{\"q\":1,\"p\":2},\"w\":\"\\u00e9\"}").?), try canonical(a, parse(a, "{ \"w\": \"é\", \"x\": { \"p\": 2, \"q\": 1 } }").?));
    // a key twice: one reader could take the first and another the last
    try t.expect(parse(a, "{\"method\":\"tools/list\",\"method\":\"tools/call\"}") == null);
    try t.expect(parse(a, "{\"a\":{\"k\":1,\"k\":2}}") == null);
    try t.expect(parse(a, "not json") == null);
    try t.expect(parse(a, "{\"a\":1} {\"b\":2}") == null);
    try t.expect(parse(a, "") == null);

    const deep = try a.alloc(u8, 2 * (max_depth + 1));
    @memset(deep[0 .. max_depth + 1], '[');
    @memset(deep[max_depth + 1 ..], ']');
    try t.expect(parse(a, deep) == null);
    try t.expect(parse(a, deep[1 .. deep.len - 1]) != null);
    // brackets inside a string are text
    try t.expect(!tooDeep("\"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[\\\"[[\""));

    try t.expect(get(v, "a") != null and get(v, "zz") == null and get(parse(a, "{\"a\":null}").?, "a") == null and get(parse(a, "[1]").?, "a") == null);
    try t.expectEqualStrings("x", str(parse(a, "\"x\"").?).?);
    try t.expect(str(parse(a, "1").?) == null and str(null) == null);
    try t.expect(isId(parse(a, "1").?) and isId(parse(a, "\"a\"").?) and !isId(parse(a, "null").?) and !isId(parse(a, "[1]").?));

    // an id by its value
    const one = try idKey(a, parse(a, "1").?);
    for ([_][]const u8{ "1.0", "1e0", "10e-1", "1.000" }) |same| try t.expectEqualStrings(one, try idKey(a, parse(a, same).?));
    try t.expectEqualStrings(one, try idKey(a, .{ .integer = 1 }));
    try t.expectEqualStrings(one, try idKey(a, .{ .float = 1.0 }));
    try t.expect(!std.mem.eql(u8, one, try idKey(a, parse(a, "\"1\"").?)));
    try t.expect(!std.mem.eql(u8, one, try idKey(a, parse(a, "2").?)));
    try t.expectEqualStrings(try idKey(a, parse(a, "0").?), try idKey(a, parse(a, "-0.0").?));
    try t.expectEqualStrings(try idKey(a, parse(a, "9007199254740992").?), try idKey(a, parse(a, "9007199254740993").?));
    try t.expectEqualStrings(try idKey(a, parse(a, "\"a\\u0031\"").?), try idKey(a, parse(a, "\"a1\"").?));
}

test "what_is_shown_at_a_terminal_cannot_move_or_hide_text" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("{\"path\":\"za\xc5\xbc\xc3\xb3\xc5\x82\xc4\x87.md\"}", try forScreen(a, "{\"path\":\"za\xc5\xbc\xc3\xb3\xc5\x82\xc4\x87.md\"}"));
    // an escape sequence that would clear the line, a carriage return that would write over it
    try t.expectEqualStrings("rm -rf ~?[2K?ls", try forScreen(a, "rm -rf ~\x1b[2K\rls"));
    // the mark that turns the reading order, the eight-bit control characters, a character without width
    try t.expectEqualStrings("a?b?c?d", try forScreen(a, "a\u{202e}b\u{9b}c\u{200b}d"));
    // bytes that are no character
    try t.expectEqualStrings("a??b?", try forScreen(a, "a\xff\xfeb\xc3"));
    try t.expectEqualStrings("", try forScreen(a, ""));
}

test "digest_and_cut" {
    // "ab" + "c" and "a" + "bc" are two things
    try t.expect(!std.mem.eql(u8, &digest(&.{ "ab", "c" }), &digest(&.{ "a", "bc" })));
    try t.expectEqualStrings(&digest(&.{ "a", "b" }), &digest(&.{ "a", "b" }));
    try t.expectEqualStrings("ab", cut("abc", 2));
    try t.expectEqualStrings("abc", cut("abc", 3));
    // never half a character
    try t.expectEqualStrings("a", cut("a\xc3\xa9b", 2));
    try t.expectEqualStrings("a\xc3\xa9", cut("a\xc3\xa9b", 3));
}
