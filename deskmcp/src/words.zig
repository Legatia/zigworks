//! The owner's list of words that mark a target as irreversible ("Pay",
//! "Delete", "Send"). A listed word matches a whole word of a name, case
//! aside; `word*` also matches words that start with it ("confirm*":
//! Confirm, Confirmation).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const default_list = "confirm*, pay, payment*, send, submit*, delete*, buy, transfer*, sign, purchase*, order, checkout, remove*, erase*, publish*, withdraw*, approve*";

pub const Word = struct {
    /// As the owner wrote it, without the star.
    text: []const u8,
    prefix: bool,
};

/// Words with commas or blanks between them. error.BadWord: one that is
/// not letters and digits (with a star at its end).
pub fn parseList(a: Allocator, text: []const u8) ![]Word {
    var out: std.ArrayList(Word) = .empty;
    var it = std.mem.tokenizeAny(u8, text, ", \t");
    while (it.next()) |raw| {
        const prefix = raw.len > 1 and raw[raw.len - 1] == '*';
        const w = if (prefix) raw[0 .. raw.len - 1] else raw;
        if (w.len == 0 or w.len > 40) return error.BadWord;
        for (w) |ch| if (!isWordByte(ch)) return error.BadWord;
        try out.append(a, .{ .text = w, .prefix = prefix });
    }
    return out.items;
}

fn isWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch >= 0x80;
}

/// The first listed word that `text` holds, or null.
pub fn match(list: []const Word, text: []const u8) ?Word {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !isWordByte(text[i])) i += 1;
        const start = i;
        while (i < text.len and isWordByte(text[i])) i += 1;
        const w = text[start..i];
        if (w.len == 0) continue;
        for (list) |l| {
            if (l.prefix) {
                if (w.len >= l.text.len and std.ascii.eqlIgnoreCase(w[0..l.text.len], l.text)) return l;
            } else if (std.ascii.eqlIgnoreCase(w, l.text)) return l;
        }
    }
    return null;
}

const testing = std.testing;

test "a_listed_word_matches_whole_words_and_a_star_takes_endings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try parseList(arena.allocator(), default_list);
    try testing.expectEqualStrings("pay", match(list, "Pay now").?.text);
    try testing.expectEqualStrings("confirm", match(list, "Confirmation").?.text);
    try testing.expectEqualStrings("delete", match(list, "push button \"Delete file\"").?.text);
    try testing.expectEqualStrings("send", match(list, "SEND").?.text);
    try testing.expect(match(list, "Payroll report") == null);
    try testing.expect(match(list, "Sender") == null);
    try testing.expect(match(list, "checkbutton") == null);
    try testing.expect(match(list, "") == null);
    try testing.expectEqualStrings("order", match(list, "Place order").?.text);
    try testing.expectError(error.BadWord, parseList(arena.allocator(), "pay, *"));
    try testing.expectError(error.BadWord, parseList(arena.allocator(), "pay-now"));
    try testing.expectEqual(@as(usize, 0), (try parseList(arena.allocator(), "  ")).len);
}
