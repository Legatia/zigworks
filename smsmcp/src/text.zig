//! Phone numbers and the text of messages: what may be sent, and how what
//! came in is shown.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_send_bytes = 480;
pub const max_shown_bytes = 1000;

/// "+48 600-100-200" as "+48600100200"; null when it isn't a number in
/// international form (a + and 8 to 15 digits).
pub fn number(a: Allocator, raw: []const u8) !?[]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (std.mem.trim(u8, raw, " \t")) |c| switch (c) {
        ' ', '-', '(', ')', '.' => {},
        '+' => if (o.items.len == 0) try o.append(a, c) else return null,
        '0'...'9' => try o.append(a, c),
        else => return null,
    };
    if (o.items.len < 9 or o.items.len > 16 or o.items[0] != '+') return null;
    return o.items;
}

/// Whether a sender, as the phone reports it, is this contact. Phones
/// report some senders without the country code; then the last digits
/// have to agree, at least seven of them.
pub fn sameNumber(contact: []const u8, sender_raw: []const u8) bool {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (sender_raw) |c| {
        if (c == '+' and n == 0 or std.ascii.isDigit(c)) {
            if (n == buf.len) return false;
            buf[n] = c;
            n += 1;
        } else if (c != ' ' and c != '-' and c != '(' and c != ')') return false;
    }
    const sender = buf[0..n];
    if (sender.len == 0) return false;
    if (sender[0] == '+') return std.mem.eql(u8, contact, sender);
    const digits = if (sender[0] == '0') std.mem.trimStart(u8, sender, "0") else sender;
    return digits.len >= 7 and std.mem.endsWith(u8, contact, digits);
}

/// Why a text may not be sent, or null.
pub fn unsendable(s: []const u8) ?[]const u8 {
    if (std.mem.trim(u8, s, " \t\r\n").len == 0) return "the text is empty";
    if (s.len > max_send_bytes) return "the text is longer than 480 bytes (about three messages)";
    const view = std.unicode.Utf8View.init(s) catch return "the text is not valid UTF-8";
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (!plain(c) and c != '\n') return "the text has control or invisible characters in it";
    return null;
}

fn plain(c: u21) bool {
    return c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0) and !(c >= 0x200b and c <= 0x200f) and
        !(c >= 0x2028 and c <= 0x202e) and !(c >= 0x2066 and c <= 0x2069) and c != 0xfeff;
}

/// Whether `s` is a short printable mark, such as an emoji: valid UTF-8,
/// at most `max` bytes, nothing invisible, no brackets or quotes.
pub fn mark(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (!plain(c) or c == '[' or c == ']' or c == '"' or c == ' ') return false;
    return true;
}

/// A message that came in, as text about the message: in quotes, on one
/// line, at most 1000 bytes, with nothing that isn't plainly printable.
pub fn shown(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '"');
    if (std.unicode.Utf8View.init(s)) |view| {
        var it = view.iterator();
        while (it.nextCodepointSlice()) |cp| {
            if (o.items.len + cp.len > max_shown_bytes) {
                try o.appendSlice(a, "…");
                break;
            }
            const c = std.unicode.utf8Decode(cp) catch unreachable;
            if (c == '\n') try o.appendSlice(a, " / ") else if (c == '"') try o.append(a, '\'') else if (c == '\r') {} else try o.appendSlice(a, if (plain(c)) cp else "?");
        }
    } else |_| try o.appendSlice(a, "(not text)");
    try o.append(a, '"');
    return o.items;
}

/// A login code, a PIN or a password in a message: a run of 4 to 8 digits
/// beside a word that says so. Such a message is a key, not a letter.
pub fn hasCode(s: []const u8) bool {
    var run: usize = 0;
    var found = false;
    for (s, 0..) |c, i| {
        if (std.ascii.isDigit(c)) {
            run += 1;
            if (i + 1 < s.len) continue;
        }
        if (run >= 4 and run <= 8) found = true;
        run = 0;
    }
    if (!found) return false;
    var buf: [2048]u8 = undefined;
    const low = std.ascii.lowerString(buf[0..@min(s.len, buf.len)], s[0..@min(s.len, buf.len)]);
    for ([_][]const u8{ "code", "kod", "otp", "pin", "password", "passcode", "hasło", "haslo", "verif", "2fa", "login", "token", "tan" }) |w|
        if (std.mem.indexOf(u8, low, w) != null) return true;
    return false;
}

const testing = std.testing;

test "numbers_are_international_or_refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("+48600100200", (try number(a, "+48 600-100-200")).?);
    try testing.expect((try number(a, "600100200")) == null);
    try testing.expect((try number(a, "+48 600 ext 2")) == null);
    try testing.expect((try number(a, "+1234")) == null);
    try testing.expect((try number(a, "+48+600100200")) == null);
}

test "a_sender_is_matched_whole_or_by_its_last_digits" {
    try testing.expect(sameNumber("+48600100200", "+48600100200"));
    try testing.expect(sameNumber("+48600100200", "600 100 200"));
    try testing.expect(sameNumber("+48600100200", "0600100200"));
    try testing.expect(!sameNumber("+48600100200", "+49600100200"));
    try testing.expect(!sameNumber("+48600100200", "100200"));
    try testing.expect(!sameNumber("+48600100200", "InfoSMS"));
    try testing.expect(!sameNumber("+48600100200", ""));
}

test "what_may_be_sent" {
    try testing.expect(unsendable("Running ten minutes late.\nSorry!") == null);
    try testing.expect(unsendable("  \n") != null);
    try testing.expect(unsendable(&@as([481]u8, @splat('a'))) != null);
    try testing.expect(unsendable("hidden\u{202e}text") != null);
    try testing.expect(unsendable(&.{ 0xff, 0xfe }) != null);
}

test "what_came_in_is_quoted_on_one_line_and_cut" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("\"See you at 5 / Mum\"", try shown(a, "See you at 5\r\nMum"));
    try testing.expectEqualStrings("\"say 'ok' ?\"", try shown(a, "say \"ok\" \x07"));
    const long = try shown(a, &@as([3000]u8, @splat('x')));
    try testing.expect(long.len < 1010 and std.mem.endsWith(u8, long, "…\""));
    try testing.expectEqualStrings("\"(not text)\"", try shown(a, &.{ 0xff, 0xfe }));
}

test "a_mark_is_short_and_printable" {
    try testing.expect(mark("👍", 32));
    try testing.expect(mark("❤️", 32));
    try testing.expect(!mark("", 32));
    try testing.expect(!mark("a]", 32));
    try testing.expect(!mark("two words", 32));
    try testing.expect(!mark("x\ny", 32));
    try testing.expect(!mark(&@as([33]u8, @splat('a')), 32));
    try testing.expect(!mark(&.{ 0xff, 0xfe }, 32));
}

test "login_codes_are_recognised_and_ordinary_numbers_are_not" {
    try testing.expect(hasCode("Your verification code is 482913"));
    try testing.expect(hasCode("Kod: 4821. Nie podawaj go nikomu."));
    try testing.expect(hasCode("123456 is your Acme login"));
    try testing.expect(!hasCode("Meet at 1730 by the station"));
    try testing.expect(!hasCode("Call me on 600100200"));
    try testing.expect(!hasCode("The code word is banana"));
}
