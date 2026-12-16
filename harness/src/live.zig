//! The plain commands of a live session on a desktop (/live): a few
//! sentences the owner types or says that are done at once, with no model.
//! Pure: what a sentence means. core.zig does it through the session's
//! server (deskmcp), which keeps it in the session's app.
//!
//! Only these, word for word (capitals and a full stop at the end aside):
//!   scroll down [N]   scroll up [N]     the wheel, 3 notches unless N (1 to 100)
//!   next tab          previous tab      ctrl+tab, ctrl+shift+tab
//!   zoom in           zoom out          cmd++, cmd+-
//!   press KEYS                          one chord or several: cmd+s, Return
//!   type TEXT                           everything after "type ", as it is
//!   again                               the last of these once more
//! Anything else is the model's, as any message is.
const std = @import("std");

pub const Command = union(enum) {
    /// Wheel notches: down when positive.
    scroll: i64,
    /// Chords as deskmcp's desk_key takes them.
    keys: []const u8,
    /// Text to type, as written.
    text: []const u8,
};

pub const scroll_default = 3;
pub const scroll_max = 100;

/// `s` without spaces around it and without one full stop or exclamation
/// mark at its end (speech recognition writes sentences).
fn bare(s: []const u8) []const u8 {
    var out = std.mem.trim(u8, s, " \t\r\n");
    if (out.len > 0 and (out[out.len - 1] == '.' or out[out.len - 1] == '!')) out = std.mem.trimEnd(u8, out[0 .. out.len - 1], " \t");
    return out;
}

pub fn isAgain(s: []const u8) bool {
    return std.ascii.eqlIgnoreCase(bare(s), "again");
}

fn startsWithWord(s: []const u8, word: []const u8) bool {
    return s.len > word.len and std.ascii.eqlIgnoreCase(s[0..word.len], word) and s[word.len] == ' ';
}

/// Whether `k` reads as a key or a chord: one character, a key's name, or
/// parts joined by "+" whose last is one of those ("cmd+s", "ctrl+shift+tab").
fn isKey(k: []const u8) bool {
    const last = if (std.mem.lastIndexOfScalar(u8, k, '+')) |i| (if (i + 1 < k.len) k[i + 1 ..] else "+") else k;
    for (k) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    if (last.len == 1) return true;
    for ([_][]const u8{ "return", "enter", "tab", "escape", "esc", "space", "backspace", "delete", "up", "down", "left", "right", "home", "end", "pageup", "pagedown" }) |n| if (std.ascii.eqlIgnoreCase(last, n)) return true;
    // F1 to F12
    if (last.len <= 3 and (last[0] == 'f' or last[0] == 'F')) {
        const n = std.fmt.parseInt(u8, last[1..], 10) catch return false;
        return n >= 1 and n <= 12;
    }
    return false;
}

/// What the sentence `said` means, or null when it is none of the plain
/// commands. The slices are parts of `said`.
pub fn instant(said: []const u8) ?Command {
    // typed text is taken as it is, full stop and all
    const whole = std.mem.trim(u8, said, " \t\r\n");
    if (startsWithWord(whole, "type")) {
        const text = whole["type ".len..];
        return if (std.mem.trim(u8, text, " \t").len == 0 or std.mem.indexOfAny(u8, text, "\r\n") != null) null else .{ .text = text };
    }
    const s = bare(said);
    if (startsWithWord(s, "press")) {
        const keys = std.mem.trim(u8, s["press ".len..], " \t");
        if (keys.len == 0 or keys.len > 100) return null;
        // keys only: "press the red button" is the model's
        var it = std.mem.tokenizeAny(u8, keys, " \t");
        while (it.next()) |k| if (!isKey(k)) return null;
        return .{ .keys = keys };
    }
    const fixed = [_]struct { []const u8, Command }{
        .{ "next tab", .{ .keys = "ctrl+tab" } },
        .{ "previous tab", .{ .keys = "ctrl+shift+tab" } },
        .{ "zoom in", .{ .keys = "cmd++" } },
        .{ "zoom out", .{ .keys = "cmd+-" } },
        .{ "scroll down", .{ .scroll = scroll_default } },
        .{ "scroll up", .{ .scroll = -scroll_default } },
    };
    for (fixed) |f| if (std.ascii.eqlIgnoreCase(s, f[0])) return f[1];
    for ([_]struct { []const u8, i64 }{ .{ "scroll down", 1 }, .{ "scroll up", -1 } }) |d| {
        if (!startsWithWord(s, d[0])) continue;
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, s[d[0].len..], " \t"), 10) catch return null;
        if (n < 1 or n > scroll_max) return null;
        return .{ .scroll = n * d[1] };
    }
    return null;
}

const t = std.testing;

test "the_plain_commands_word_for_word" {
    try t.expectEqual(@as(i64, 3), instant("scroll down").?.scroll);
    try t.expectEqual(@as(i64, -3), instant("Scroll up.").?.scroll);
    try t.expectEqual(@as(i64, 12), instant("scroll down 12").?.scroll);
    try t.expectEqual(@as(i64, -100), instant(" scroll up 100 ").?.scroll);
    try t.expectEqualStrings("ctrl+tab", instant("Next tab.").?.keys);
    try t.expectEqualStrings("ctrl+shift+tab", instant("previous tab").?.keys);
    try t.expectEqualStrings("cmd++", instant("zoom in").?.keys);
    try t.expectEqualStrings("cmd+-", instant("ZOOM OUT!").?.keys);
    try t.expectEqualStrings("cmd+s", instant("press cmd+s").?.keys);
    try t.expectEqualStrings("cmd+a Return", instant("Press cmd+a Return.").?.keys);
    // typed text is as written: its capitals, its full stop
    try t.expectEqualStrings("Hello, Ada.", instant("type Hello, Ada.").?.text);
    try t.expectEqualStrings("again", instant("type again").?.text);
    try t.expect(isAgain("Again.") and isAgain(" again ") and !isAgain("again please"));
}

test "anything_else_is_the_models" {
    for ([_][]const u8{
        "",                         "scroll",                 "scroll down a bit",   "scroll down 0",     "scroll down 101",
        "scroll down -3",           "please scroll down",     "scroll down please",  "next tab please",   "next",
        "press",                    "press ",                 "press the red button", "type",             "type ",
        "typewriter",               "presses",                "zoom",                "again",             "scroll sideways",
        "press cmd+s; rm -rf",      "type a\nb",              "next tab\nand more",
        "press Save",               "press cmd+save",         "press F13",
    }) |s| {
        if (instant(s) != null) {
            std.debug.print("taken as a command: {s}\n", .{s});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "press Return", "press escape", "press F5", "press cmd++", "press a", "press ctrl+alt+Delete", "press shift+Tab Tab" }) |s| try t.expect(instant(s) != null);
}
