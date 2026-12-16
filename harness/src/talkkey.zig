//! `[desk] hold_to_talk`: the key held to talk in a live session, for the
//! whole system (the Mac desk app registers it). Pure.
//!
//! Modifiers and one key with `+` between them: `control+option+space`.
//! At least one modifier, so no plain key is taken from every other
//! program. The key is `space` or `f1` to `f19`: where they sit does not
//! change with the keyboard's layout, as a letter's place does.
const std = @import("std");

pub const default = "control+option+space";

pub const Key = struct {
    /// Bits: 1 control, 2 option, 4 shift, 8 command.
    mods: u8,
    /// 0: space; 1 to 19: F1 to F19.
    code: u8,
};

pub const control = 1;
pub const option = 2;
pub const shift = 4;
pub const command = 8;

const mod_names = [_]struct { []const u8, u8 }{
    .{ "control", control }, .{ "ctrl", control },
    .{ "option", option },   .{ "alt", option },
    .{ "shift", shift },     .{ "command", command },
    .{ "cmd", command },
};

/// The key `text` names, or null when it names none: an unknown word, no
/// modifier, no key or two, a word twice.
pub fn parse(text: []const u8) ?Key {
    var mods: u8 = 0;
    var code: ?u8 = null;
    var it = std.mem.splitScalar(u8, text, '+');
    words: while (it.next()) |raw| {
        const w = std.mem.trim(u8, raw, " \t");
        if (w.len == 0) return null;
        for (mod_names) |m| if (std.ascii.eqlIgnoreCase(w, m[0])) {
            if (mods & m[1] != 0) return null;
            mods |= m[1];
            continue :words;
        };
        if (code != null) return null;
        if (std.ascii.eqlIgnoreCase(w, "space")) {
            code = 0;
        } else if (w.len >= 2 and w.len <= 3 and (w[0] == 'f' or w[0] == 'F')) {
            // "f01" and "f+1" are not names of a key
            if (w[1] == '0' or !std.ascii.isDigit(w[1])) return null;
            const n = std.fmt.parseInt(u8, w[1..], 10) catch return null;
            if (n < 1 or n > 19) return null;
            code = n;
        } else return null;
    }
    if (mods == 0) return null;
    return .{ .mods = mods, .code = code orelse return null };
}

/// `k` as the settings write it: control, option, shift, command, the key.
pub fn write(buf: *[40]u8, k: Key) []const u8 {
    var n: usize = 0;
    for ([_]struct { []const u8, u8 }{ .{ "control", control }, .{ "option", option }, .{ "shift", shift }, .{ "command", command } }) |m| {
        if (k.mods & m[1] == 0) continue;
        @memcpy(buf[n..][0..m[0].len], m[0]);
        n += m[0].len;
        buf[n] = '+';
        n += 1;
    }
    const key = if (k.code == 0) "space" else std.fmt.bufPrint(buf[n..], "f{d}", .{k.code}) catch unreachable;
    if (k.code == 0) @memcpy(buf[n..][0..key.len], key);
    return buf[0 .. n + key.len];
}

const t = std.testing;

test "the_talk_key_is_modifiers_and_space_or_an_f_key" {
    const d = parse(default).?;
    try t.expectEqual(control | option, d.mods);
    try t.expectEqual(0, d.code);
    const k = parse(" Cmd + shift+F5 ").?;
    try t.expectEqual(command | shift, k.mods);
    try t.expectEqual(5, k.code);
    try t.expectEqual(19, parse("f19+ctrl").?.code);
    try t.expectEqual(option, parse("alt+space").?.mods);
    // no modifier, no key, two keys, a word twice, a word that is none
    for ([_][]const u8{ "", "space", "f5", "control", "control+option", "control+space+f1", "control+ctrl+space", "control+a", "control+f0", "control+f20", "control+f01", "control+f", "control++space", "control+enter", "hyper+space" }) |bad|
        try t.expect(parse(bad) == null);
}

test "the_talk_key_is_written_one_way" {
    var buf: [40]u8 = undefined;
    try t.expectEqualStrings("control+option+space", write(&buf, parse("alt+ctrl+SPACE").?));
    try t.expectEqualStrings("shift+command+f12", write(&buf, parse("cmd+f12+shift").?));
    try t.expectEqualStrings("control+option+shift+command+f19", write(&buf, parse("f19+cmd+shift+alt+ctrl").?));
    // what is written reads back as the same key
    const k = parse("option+f7").?;
    try t.expectEqual(k, parse(write(&buf, k)).?);
}
