//! Values kept from a model: config.ini's `[model] hide` (and, with
//! `hide_people = on`, the people file's names, mail addresses and phone
//! numbers) are replaced by labels (`[hidden-1]`, `[name-3]`) in every call
//! to a model other than `private_model`, and the labels in its answer are
//! put back. It is string matching, not understanding: a value is found as
//! a whole word, in any case.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Values shorter than this are not hidden: too likely to be ordinary text.
pub const min_hide = 3;

pub const Item = struct {
    value: []const u8,
    /// What stands in its place: `[hidden-1]`, `[name-3]`.
    label: []const u8,
};

/// `values` as items, `[hidden-N]` in the order given.
pub fn listed(arena: Allocator, values: []const []const u8) ![]Item {
    const out = try arena.alloc(Item, values.len);
    for (values, out, 1..) |v, *o, n| o.* = .{ .value = v, .label = try std.fmt.allocPrint(arena, "[hidden-{d}]", .{n}) };
    return out;
}

/// A phone number without its spaces, hyphens, dots and brackets; null
/// when that is the same text or too short to hide.
pub fn phoneBare(arena: Allocator, phone: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (phone) |ch| if (std.mem.indexOfScalar(u8, " -.()", ch) == null) try out.append(arena, ch);
    if (out.items.len == phone.len or out.items.len < min_hide) return null;
    return out.items;
}

/// A byte of a word: an ASCII letter or digit, or any byte of a
/// non-ASCII character (so "Jan" is not found inside "Janów").
fn wordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch >= 0x80;
}

fn key3(b: []const u8) u32 {
    return @as(u32, std.ascii.toLower(b[0])) << 16 | @as(u32, std.ascii.toLower(b[1])) << 8 | std.ascii.toLower(b[2]);
}

pub const Hide = struct {
    /// Longest value first.
    items: []const Item = &.{},
    /// A value's first three bytes (lower case) to the items that start
    /// with them, longest first.
    starts: std.AutoHashMapUnmanaged(u32, []const u32) = .empty,
    /// A label to the first item that has it.
    labels: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// `items` are copied; values under `min_hide` bytes are left out.
    pub fn init(arena: Allocator, items: []const Item) !Hide {
        var list: std.ArrayList(Item) = .empty;
        var labels: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (items) |it| {
            if (it.value.len < min_hide) continue;
            const own: Item = .{ .value = try arena.dupe(u8, it.value), .label = try arena.dupe(u8, it.label) };
            try list.append(arena, own);
            // the first value of a label is the one put back
            const got = try labels.getOrPut(arena, own.label);
            if (!got.found_existing) got.value_ptr.* = own.value;
        }
        // a stable sort: among equal lengths, the order given
        std.mem.sort(Item, list.items, {}, struct {
            fn lt(_: void, x: Item, y: Item) bool {
                return x.value.len > y.value.len;
            }
        }.lt);
        var buckets: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
        for (list.items, 0..) |it, i| {
            const got = try buckets.getOrPut(arena, key3(it.value));
            if (!got.found_existing) got.value_ptr.* = .empty;
            try got.value_ptr.append(arena, @intCast(i));
        }
        var starts: std.AutoHashMapUnmanaged(u32, []const u32) = .empty;
        var bi = buckets.iterator();
        while (bi.next()) |e| try starts.put(arena, e.key_ptr.*, e.value_ptr.items);
        return .{ .items = list.items, .starts = starts, .labels = labels };
    }

    /// `text` with each listed value replaced by its label; `text` itself
    /// when nothing matched. `hits` counts the replacements.
    pub fn hide(h: *const Hide, arena: Allocator, text: []const u8, hits: *usize) ![]const u8 {
        if (h.items.len == 0 or text.len < min_hide) return text;
        var out: std.ArrayList(u8) = .empty;
        var clean_from: usize = 0;
        var i: usize = 0;
        scan: while (i + min_hide <= text.len) {
            if (i == 0 or !wordByte(text[i - 1])) if (h.starts.get(key3(text[i..]))) |bucket| {
                for (bucket) |ix| {
                    const v = h.items[ix].value;
                    if (i + v.len > text.len) continue;
                    if (!std.ascii.eqlIgnoreCase(text[i..][0..v.len], v)) continue;
                    if (i + v.len < text.len and wordByte(text[i + v.len])) continue;
                    try out.appendSlice(arena, text[clean_from..i]);
                    try out.appendSlice(arena, h.items[ix].label);
                    hits.* += 1;
                    i += v.len;
                    clean_from = i;
                    continue :scan;
                }
            };
            i += 1;
        }
        if (clean_from == 0) return text;
        try out.appendSlice(arena, text[clean_from..]);
        return out.items;
    }

    /// `text` with each known label replaced by its value, JSON-escaped
    /// when `json` (tool arguments). A label not in the list stays.
    pub fn restore(h: *const Hide, arena: Allocator, text: []const u8, json: bool) ![]const u8 {
        if (h.items.len == 0) return text;
        var out: std.ArrayList(u8) = .empty;
        var clean_from: usize = 0;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, i, '[')) |open| {
            // a label is short: "[hidden-64]", "[phone-5000]"
            const window = text[open..@min(text.len, open + 24)];
            const close = std.mem.indexOfScalar(u8, window, ']') orelse {
                i = open + 1;
                continue;
            };
            const value = h.labels.get(window[0 .. close + 1]) orelse {
                i = open + 1;
                continue;
            };
            try out.appendSlice(arena, text[clean_from..open]);
            if (json) try jsonEscaped(&out, arena, value) else try out.appendSlice(arena, value);
            i = open + close + 1;
            clean_from = i;
        }
        if (clean_from == 0) return text;
        try out.appendSlice(arena, text[clean_from..]);
        return out.items;
    }
};

/// `s` as the inside of a JSON string.
fn jsonEscaped(out: *std.ArrayList(u8), a: Allocator, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0...8, 11, 12, 14...0x1f => try out.print(a, "\\u{x:0>4}", .{ch}),
        else => try out.append(a, ch),
    };
}

const t = std.testing;

test "listed_values_are_hidden_as_words_and_put_back" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const items = try listed(a, &.{ "Jan Kowalski", "Jan", "ab" });
    const h = try Hide.init(a, items);
    var hits: usize = 0;
    // the longer value first; inside another word, nothing; too short, never
    const out = try h.hide(a, "Jan Kowalski met jan and Janów; ab", &hits);
    try t.expectEqualStrings("[hidden-1] met [hidden-2] and Janów; ab", out);
    try t.expectEqual(2, hits);
    try t.expectEqualStrings("Jan Kowalski met Jan", try h.restore(a, "[hidden-1] met [hidden-2]", false));
    try t.expectEqualStrings("{\"to\":\"Jan Kowalski\",\"x\":\"[hidden-9]\"}", try h.restore(a, "{\"to\":\"[hidden-1]\",\"x\":\"[hidden-9]\"}", true));
    // nothing found: the text itself
    const plain = "nothing here";
    try t.expect((try h.hide(a, plain, &hits)).ptr == plain.ptr);
    try t.expectEqualStrings("48123456789", (try phoneBare(a, "+48 123-456-789")).?[1..]);
}
