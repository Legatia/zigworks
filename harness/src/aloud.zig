//! What is never said aloud on the house's speakers (the house-voice
//! design, Calls 5, 6 and 8). Anyone may be in a room, so every speaker
//! counts as shared: a private conversation, mail, and money amounts stay
//! on the owner's phone. Fixed patterns, no model. Pure.
const std = @import("std");
const jv = @import("jv.zig");

/// The longest message said (bytes), as homemcp's own cap.
pub const max_message = 300;

/// What the run that wants to speak is.
pub const Facts = struct {
    /// Its conversation is private (`/private`).
    private: bool = false,
    /// Its conversation is `email`.
    email: bool = false,
    /// It read mail (`mail_list`, `mail_read`) earlier in this turn.
    read_mail: bool = false,
};

pub const why_private = "said aloud to anyone in the room: nothing from a private conversation";
pub const why_mail = "said aloud to anyone in the room: nothing from a run that read mail";
pub const why_amount = "said aloud to anyone in the room: no money amounts";
pub const why_long = "a message for the speakers is one line of at most 300 bytes";

/// The `message` of an announce call's input; "" when it has none.
pub fn messageOf(a: std.mem.Allocator, input_json: []const u8) []const u8 {
    return jv.str(jv.get(jv.parse(a, input_json), "message")) orelse "";
}

/// Why `message` is not said aloud by a run of `f`; null: it may be.
pub fn refusal(message: []const u8, f: Facts) ?[]const u8 {
    if (f.private) return why_private;
    if (f.email or f.read_mail) return why_mail;
    return lineRefusal(message);
}

/// The checks of the text alone (a trigger's own line, filled).
pub fn lineRefusal(message: []const u8) ?[]const u8 {
    if (message.len > max_message or std.mem.indexOfAny(u8, message, "\r\n") != null) return why_long;
    if (hasAmount(message)) return why_amount;
    return null;
}

const signs = [_][]const u8{ "€", "$", "£", "zł" };
const codes = [_][]const u8{ "PLN", "EUR", "USD", "GBP", "CHF", "CZK", "SEK", "NOK", "DKK", "zl", "zlotych", "złotych", "złote", "złoty", "euro", "euros", "dollars", "dollar", "pounds" };

/// Whether `text` carries a money amount: a number with a currency sign
/// or code right before or after it ("240 zł", "€12.50", "PLN 30",
/// "12 euros"). A number alone ("21 degrees", "at 8:10") is none.
pub fn hasAmount(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (!std.ascii.isDigit(text[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and (std.ascii.isDigit(text[i]) or ((text[i] == '.' or text[i] == ',' or text[i] == ' ') and i + 1 < text.len and std.ascii.isDigit(text[i + 1])))) i += 1;
        if (unitAfter(text[i..]) or unitBefore(text[0..start])) return true;
    }
    return false;
}

fn unitAfter(rest_in: []const u8) bool {
    const rest = std.mem.trimStart(u8, rest_in, " \u{a0}");
    for (signs) |s| if (std.mem.startsWith(u8, rest, s)) return true;
    for (codes) |c| if (startsWord(rest, c)) return true;
    return false;
}

fn unitBefore(before_in: []const u8) bool {
    const before = std.mem.trimEnd(u8, before_in, " ");
    for (signs) |s| if (std.mem.endsWith(u8, before, s)) return true;
    for (codes) |c| if (before.len >= c.len and std.ascii.eqlIgnoreCase(before[before.len - c.len ..], c) and (before.len == c.len or !std.ascii.isAlphabetic(before[before.len - c.len - 1]))) return true;
    return false;
}

fn startsWord(s: []const u8, w: []const u8) bool {
    if (s.len < w.len or !std.ascii.eqlIgnoreCase(s[0..w.len], w)) return false;
    return s.len == w.len or !(std.ascii.isAlphabetic(s[w.len]) or s[w.len] >= 0x80 or s[w.len] == '-');
}

const t = std.testing;

test "money_amounts_are_found_by_their_sign_or_code" {
    for ([_][]const u8{ "The gas bill is 240 zł.", "You owe €12.50 today", "PLN 30 for the parcel", "it cost 1 200,50 PLN", "12 euros left", "Rachunek: 89,99 zł", "$5", "5 USD.", "about 20 złotych" }) |x| {
        if (!hasAmount(x)) {
            std.debug.print("no amount seen: {s}\n", .{x});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "It's 21 degrees.", "Leave by 8:10.", "Dinner is ready.", "3 parcels come today", "The 2 euro-pallets are here", "Platform 5 zone B", "Bus 175 leaves in 4 minutes" }) |x| {
        if (hasAmount(x)) {
            std.debug.print("an amount seen: {s}\n", .{x});
            return error.TestUnexpectedResult;
        }
    }
}

test "what_is_private_is_refused_with_its_reason" {
    try t.expectEqual(null, refusal("Dinner is ready.", .{}));
    try t.expectEqualStrings(why_private, refusal("Dinner is ready.", .{ .private = true }).?);
    try t.expectEqualStrings(why_mail, refusal("Tomek wrote.", .{ .email = true }).?);
    try t.expectEqualStrings(why_mail, refusal("Tomek wrote.", .{ .read_mail = true }).?);
    try t.expectEqualStrings(why_amount, refusal("The rent is 2400 zł.", .{}).?);
    const long: [301]u8 = @splat('a');
    try t.expectEqualStrings(why_long, refusal(&long, .{}).?);
    try t.expectEqualStrings(why_long, refusal("one\ntwo", .{}).?);
    try t.expectEqual(null, refusal(long[0..300], .{}));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("Hi.", messageOf(arena.allocator(), "{\"room\":\"Hall\",\"message\":\"Hi.\"}"));
    try t.expectEqualStrings("", messageOf(arena.allocator(), "not json"));
}
