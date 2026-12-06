//! Keys on a Mac: headdesk's chord syntax ("Return", "ctrl+s",
//! "cmd+shift+t") to virtual key codes and modifiers, the chords headsight
//! never presses, and typed text turned into key events. Pure: the
//! keyboard layout is asked through a function, so tests stand in for it.
const std = @import("std");

pub const Mods = struct {
    pub const shift: u8 = 1;
    pub const ctrl: u8 = 2;
    pub const alt: u8 = 4;
    pub const cmd: u8 = 8;
};

/// A key and whether Shift is needed for the character it stands for.
pub const Stroke = struct { code: u16, shift: bool = false };

/// Where the current keyboard layout has the character `ch`, or null.
pub const Lookup = *const fn (ch: u21) ?Stroke;

pub const Chord = struct {
    mods: u8,
    code: u16,
    /// What the key is, whatever the layout: the character it types
    /// ("q", "+") or its name ("escape", "f5").
    what: []const u8,
};

pub const Error = error{ NoSuchKey, NotOnMac };

const Named = struct { name: []const u8, code: u16 };

/// Keys with a fixed code on every layout (macOS virtual key codes).
const named = [_]Named{
    .{ .name = "escape", .code = 0x35 },
    .{ .name = "backspace", .code = 0x33 },
    .{ .name = "tab", .code = 0x30 },
    .{ .name = "enter", .code = 0x24 },
    .{ .name = "space", .code = 0x31 },
    .{ .name = "capslock", .code = 0x39 },
    .{ .name = "f1", .code = 0x7A },
    .{ .name = "f2", .code = 0x78 },
    .{ .name = "f3", .code = 0x63 },
    .{ .name = "f4", .code = 0x76 },
    .{ .name = "f5", .code = 0x60 },
    .{ .name = "f6", .code = 0x61 },
    .{ .name = "f7", .code = 0x62 },
    .{ .name = "f8", .code = 0x64 },
    .{ .name = "f9", .code = 0x65 },
    .{ .name = "f10", .code = 0x6D },
    .{ .name = "f11", .code = 0x67 },
    .{ .name = "f12", .code = 0x6F },
    .{ .name = "f13", .code = 0x69 },
    .{ .name = "f14", .code = 0x6B },
    .{ .name = "f15", .code = 0x71 },
    .{ .name = "f16", .code = 0x6A },
    .{ .name = "f17", .code = 0x40 },
    .{ .name = "f18", .code = 0x4F },
    .{ .name = "f19", .code = 0x50 },
    .{ .name = "f20", .code = 0x5A },
    .{ .name = "home", .code = 0x73 },
    .{ .name = "end", .code = 0x77 },
    .{ .name = "pageup", .code = 0x74 },
    .{ .name = "pagedown", .code = 0x79 },
    .{ .name = "up", .code = 0x7E },
    .{ .name = "down", .code = 0x7D },
    .{ .name = "left", .code = 0x7B },
    .{ .name = "right", .code = 0x7C },
    .{ .name = "delete", .code = 0x75 },
    .{ .name = "help", .code = 0x72 },
    .{ .name = "shift", .code = 0x38 },
    .{ .name = "ctrl", .code = 0x3B },
    .{ .name = "alt", .code = 0x3A },
    .{ .name = "cmd", .code = 0x37 },
    .{ .name = "shift_r", .code = 0x3C },
    .{ .name = "ctrl_r", .code = 0x3E },
    .{ .name = "alt_r", .code = 0x3D },
    .{ .name = "cmd_r", .code = 0x36 },
};

const aliases = [_][2][]const u8{
    .{ "return", "enter" },  .{ "esc", "escape" },   .{ "del", "delete" },
    .{ "pgup", "pageup" },   .{ "pgdn", "pagedown" }, .{ "control", "ctrl" },
    .{ "option", "alt" },    .{ "opt", "alt" },       .{ "command", "cmd" },
    .{ "super", "cmd" },     .{ "meta", "cmd" },      .{ "win", "cmd" },
};

/// Punctuation keys by headdesk's names, as the character they type.
const punct = [_]struct { []const u8, u8 }{
    .{ "minus", '-' },      .{ "equal", '=' },    .{ "bracketleft", '[' }, .{ "bracketright", ']' },
    .{ "semicolon", ';' },  .{ "apostrophe", '\'' }, .{ "grave", '`' },    .{ "backslash", '\\' },
    .{ "comma", ',' },      .{ "period", '.' },   .{ "slash", '/' },       .{ "plus", '+' },
};

/// The characters each key of a US layout types, without and with Shift.
const us = [_]struct { u16, u8, u8 }{
    .{ 0x00, 'a', 'A' }, .{ 0x01, 's', 'S' }, .{ 0x02, 'd', 'D' }, .{ 0x03, 'f', 'F' },
    .{ 0x04, 'h', 'H' }, .{ 0x05, 'g', 'G' }, .{ 0x06, 'z', 'Z' }, .{ 0x07, 'x', 'X' },
    .{ 0x08, 'c', 'C' }, .{ 0x09, 'v', 'V' }, .{ 0x0B, 'b', 'B' }, .{ 0x0C, 'q', 'Q' },
    .{ 0x0D, 'w', 'W' }, .{ 0x0E, 'e', 'E' }, .{ 0x0F, 'r', 'R' }, .{ 0x10, 'y', 'Y' },
    .{ 0x11, 't', 'T' }, .{ 0x12, '1', '!' }, .{ 0x13, '2', '@' }, .{ 0x14, '3', '#' },
    .{ 0x15, '4', '$' }, .{ 0x16, '6', '^' }, .{ 0x17, '5', '%' }, .{ 0x18, '=', '+' },
    .{ 0x19, '9', '(' }, .{ 0x1A, '7', '&' }, .{ 0x1B, '-', '_' }, .{ 0x1C, '8', '*' },
    .{ 0x1D, '0', ')' }, .{ 0x1E, ']', '}' }, .{ 0x1F, 'o', 'O' }, .{ 0x20, 'u', 'U' },
    .{ 0x21, '[', '{' }, .{ 0x22, 'i', 'I' }, .{ 0x23, 'p', 'P' }, .{ 0x25, 'l', 'L' },
    .{ 0x26, 'j', 'J' }, .{ 0x27, '\'', '"' }, .{ 0x28, 'k', 'K' }, .{ 0x29, ';', ':' },
    .{ 0x2A, '\\', '|' }, .{ 0x2B, ',', '<' }, .{ 0x2C, '/', '?' }, .{ 0x2D, 'n', 'N' },
    .{ 0x2E, 'm', 'M' }, .{ 0x2F, '.', '>' }, .{ 0x32, '`', '~' },
};

/// The US position of an ASCII character.
pub fn usStroke(ch: u8) ?Stroke {
    for (us) |k| {
        if (k[1] == ch) return .{ .code = k[0] };
        if (k[2] == ch) return .{ .code = k[0], .shift = true };
    }
    return null;
}

/// The one-character strings, for `Chord.what`.
const chars: [128]u8 = blk: {
    var c: [128]u8 = undefined;
    for (&c, 0..) |*x, i| x.* = i;
    break :blk c;
};

fn canonical(buf: []u8, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > buf.len) return null;
    const lower = std.ascii.lowerString(buf, name);
    for (aliases) |a| if (std.mem.eql(u8, a[0], lower)) return a[1];
    return lower;
}

fn modifier(name: []const u8) ?u8 {
    var buf: [16]u8 = undefined;
    const n = canonical(&buf, name) orelse return null;
    if (std.mem.eql(u8, n, "shift")) return Mods.shift;
    if (std.mem.eql(u8, n, "ctrl")) return Mods.ctrl;
    if (std.mem.eql(u8, n, "alt")) return Mods.alt;
    if (std.mem.eql(u8, n, "cmd")) return Mods.cmd;
    return null;
}

/// "ctrl+shift+t", "Return", "cmd++", "alt+F4".
pub fn parse(spec: []const u8, lookup: ?Lookup) Error!Chord {
    // the key is the last part; "cmd++" and a lone "+" press plus
    var key_part: []const u8 = undefined;
    var mod_part: []const u8 = "";
    if (std.mem.eql(u8, spec, "+")) {
        key_part = "+";
    } else if (std.mem.endsWith(u8, spec, "++")) {
        key_part = "+";
        mod_part = spec[0 .. spec.len - 2];
    } else if (std.mem.findScalarLast(u8, spec, '+')) |i| {
        key_part = spec[i + 1 ..];
        mod_part = spec[0..i];
    } else key_part = spec;
    if (key_part.len == 0) return error.NoSuchKey;

    var mods: u8 = 0;
    if (mod_part.len > 0) {
        var it = std.mem.splitScalar(u8, mod_part, '+');
        while (it.next()) |m| mods |= modifier(m) orelse return error.NoSuchKey;
    }

    var buf: [16]u8 = undefined;
    const name = canonical(&buf, key_part) orelse return error.NoSuchKey;
    if (std.mem.eql(u8, name, "insert") or std.mem.eql(u8, name, "menu")) return error.NotOnMac;
    for (named) |k| if (std.mem.eql(u8, k.name, name)) return .{ .mods = mods, .code = k.code, .what = k.name };

    // a character: by headdesk's punctuation names, or itself
    var ch: u8 = 0;
    for (punct) |p| if (std.mem.eql(u8, p[0], name)) {
        ch = p[1];
    };
    if (ch == 0) {
        if (name.len != 1 or name[0] < 0x21 or name[0] > 0x7e) return error.NoSuchKey;
        // an upper case letter is its letter's key (name is lower case)
        ch = name[0];
    }
    const stroke = (if (lookup) |l| l(ch) else null) orelse usStroke(ch) orelse return error.NoSuchKey;
    if (stroke.shift) mods |= Mods.shift;
    return .{ .mods = mods, .code = stroke.code, .what = chars[ch .. ch + 1] };
}

/// Why headsight never presses this chord, or null. A chord is refused
/// when it holds one of these, so an extra modifier does not get around it.
pub fn refused(c: Chord) ?[]const u8 {
    const has = struct {
        fn f(m: u8, want: u8) bool {
            return m & want == want;
        }
    }.f;
    if (std.mem.eql(u8, c.what, "q")) {
        if (has(c.mods, Mods.cmd | Mods.shift)) return "Command-Shift-Q logs the owner out of macOS";
        if (has(c.mods, Mods.ctrl | Mods.cmd)) return "Control-Command-Q locks the screen";
    }
    if (std.mem.eql(u8, c.what, "escape") and has(c.mods, Mods.cmd | Mods.alt)) return "Command-Option-Escape opens Force Quit";
    return null;
}

/// One step of typing a text.
pub const Step = union(enum) {
    /// A character set on the event, in UTF-16.
    unicode: struct { units: [2]u16, len: u2 },
    /// A key pressed for it (Return for a line feed, Tab for a tab).
    key: u16,
};

pub const max_text = 10_000;

pub const TextProblem = union(enum) {
    too_long: usize,
    not_utf8,
    control: struct { index: usize, byte: u8 },
};

/// Why a text can't be typed, or null. Line feeds and tabs are typed as
/// Return and Tab; other control characters refuse the whole text.
pub fn checkText(text: []const u8) ?TextProblem {
    if (text.len > max_text) return .{ .too_long = text.len };
    if (!std.unicode.utf8ValidateSlice(text)) return .not_utf8;
    for (text, 0..) |b, i| {
        if (b == '\n' or b == '\t') continue;
        if (b < 0x20 or b == 0x7f) return .{ .control = .{ .index = i, .byte = b } };
    }
    return null;
}

/// The events for a text that passed `checkText`, one character at a time.
pub const Steps = struct {
    text: []const u8,
    i: usize = 0,

    pub fn next(s: *Steps) ?Step {
        if (s.i >= s.text.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(s.text[s.i]) catch 1;
        const end = @min(s.text.len, s.i + n);
        const cp = std.unicode.utf8Decode(s.text[s.i..end]) catch 0xFFFD;
        s.i = end;
        if (cp == '\n') return .{ .key = 0x24 };
        if (cp == '\t') return .{ .key = 0x30 };
        if (cp < 0x10000) return .{ .unicode = .{ .units = .{ @intCast(cp), 0 }, .len = 1 } };
        const v = cp - 0x10000;
        return .{ .unicode = .{ .units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) }, .len = 2 } };
    }
};

// ---- tests ----

const testing = std.testing;

fn expectChord(want: Chord, got: Chord) !void {
    try testing.expectEqual(want.mods, got.mods);
    try testing.expectEqual(want.code, got.code);
    try testing.expectEqualStrings(want.what, got.what);
}

fn qwertz(ch: u21) ?Stroke {
    // a German layout: y and z swapped, '?' is Shift+ß
    return switch (ch) {
        'z' => .{ .code = 0x10 },
        'y' => .{ .code = 0x06 },
        'a' => .{ .code = 0x00 },
        'q' => .{ .code = 0x0C },
        '?' => .{ .code = 0x1B, .shift = true },
        else => null,
    };
}

test "named_keys_have_fixed_codes" {
    try expectChord(Chord{ .mods = 0, .code = 0x24, .what = "enter" }, try parse("Return", null));
    try testing.expectEqual(@as(u16, 0x24), (try parse("enter", null)).code);
    try testing.expectEqual(@as(u16, 0x30), (try parse("Tab", null)).code);
    try testing.expectEqual(@as(u16, 0x35), (try parse("esc", null)).code);
    try testing.expectEqual(@as(u16, 0x60), (try parse("F5", null)).code);
    try testing.expectEqual(@as(u16, 0x5A), (try parse("f20", null)).code);
    try testing.expectEqual(@as(u16, 0x7E), (try parse("Up", null)).code);
    try testing.expectEqual(@as(u16, 0x79), (try parse("pgdn", null)).code);
    try testing.expectEqual(@as(u16, 0x31), (try parse("space", null)).code);
}

test "backspace_deletes_left_and_delete_right" {
    try testing.expectEqual(@as(u16, 0x33), (try parse("backspace", null)).code);
    try testing.expectEqual(@as(u16, 0x75), (try parse("Delete", null)).code);
    try testing.expectEqual(@as(u16, 0x75), (try parse("del", null)).code);
}

test "modifiers_and_their_mac_names" {
    const c = try parse("ctrl+shift+t", null);
    try testing.expectEqual(Mods.ctrl | Mods.shift, c.mods);
    try testing.expectEqual(@as(u16, 0x11), c.code);
    try testing.expectEqualStrings("t", c.what);
    for ([_][]const u8{ "cmd+s", "command+s", "super+s", "meta+s", "win+s", "CMD+S" }) |s|
        try expectChord(Chord{ .mods = Mods.cmd, .code = 0x01, .what = "s" }, try parse(s, null));
    for ([_][]const u8{ "alt+F4", "option+f4", "opt+f4" }) |s|
        try expectChord(Chord{ .mods = Mods.alt, .code = 0x76, .what = "f4" }, try parse(s, null));
    try testing.expectEqual(Mods.ctrl, (try parse("control+c", null)).mods);
}

test "a_character_that_needs_shift_brings_it_along" {
    const q = try parse("?", null);
    try testing.expectEqual(Mods.shift, q.mods);
    try testing.expectEqual(@as(u16, 0x2C), q.code);
    try testing.expectEqual(Mods.cmd | Mods.shift, (try parse("cmd+?", null)).mods);
    // an upper case letter is the letter's key, as in headdesk
    try expectChord(Chord{ .mods = 0, .code = 0x00, .what = "a" }, try parse("A", null));
}

test "punctuation_by_name_and_plus" {
    try testing.expectEqual(@as(u16, 0x1B), (try parse("minus", null)).code);
    try testing.expectEqual(@as(u16, 0x2F), (try parse("cmd+period", null)).code);
    const p = try parse("plus", null);
    try testing.expectEqual(@as(u16, 0x18), p.code);
    try testing.expectEqual(Mods.shift, p.mods);
    try testing.expectEqualStrings("+", p.what);
    const cp = try parse("cmd++", null);
    try testing.expectEqual(Mods.cmd | Mods.shift, cp.mods);
    try testing.expectEqualStrings("+", cp.what);
    try testing.expectEqualStrings("+", (try parse("+", null)).what);
}

test "letters_follow_the_current_layout" {
    // cmd+z is Command-Z on a German layout, where Z sits at the US Y
    try expectChord(Chord{ .mods = Mods.cmd, .code = 0x10, .what = "z" }, try parse("cmd+z", qwertz));
    try testing.expectEqual(@as(u16, 0x06), (try parse("y", qwertz)).code);
    try testing.expectEqual(Mods.shift, (try parse("?", qwertz)).mods);
    try testing.expectEqual(@as(u16, 0x1B), (try parse("?", qwertz)).code);
    // not in the layout: the US position
    try testing.expectEqual(@as(u16, 0x2E), (try parse("m", qwertz)).code);
    // named keys never ask the layout
    try testing.expectEqual(@as(u16, 0x24), (try parse("Return", qwertz)).code);
}

test "unknown_and_missing_keys" {
    try testing.expectError(error.NoSuchKey, parse("", null));
    try testing.expectError(error.NoSuchKey, parse("hyper+x", null));
    try testing.expectError(error.NoSuchKey, parse("ctrl+", null));
    try testing.expectError(error.NoSuchKey, parse("nosuchkey", null));
    try testing.expectError(error.NoSuchKey, parse("é", null));
    try testing.expectError(error.NotOnMac, parse("Insert", null));
    try testing.expectError(error.NotOnMac, parse("menu", null));
    try testing.expectError(error.NoSuchKey, parse("ctrl+abcdefghijklmnopqrstuvwxyz", null));
}

test "lone_modifiers_are_keys" {
    try testing.expectEqual(@as(u16, 0x37), (try parse("cmd", null)).code);
    try testing.expectEqual(@as(u16, 0x38), (try parse("shift", null)).code);
}

test "chords_that_end_the_session_are_refused_with_extra_keys_too" {
    for ([_][]const u8{ "cmd+shift+q", "shift+cmd+Q", "cmd+alt+shift+q", "ctrl+cmd+shift+q", "ctrl+cmd+q", "cmd+alt+escape", "cmd+option+esc", "cmd+alt+shift+escape" }) |s| {
        const c = try parse(s, null);
        if (refused(c) == null) {
            std.debug.print("not refused: {s}\n", .{s});
            return error.TestExpectedRefusal;
        }
    }
    try testing.expect(std.mem.find(u8, refused(try parse("cmd+shift+q", null)).?, "log") != null);
    try testing.expect(std.mem.find(u8, refused(try parse("ctrl+cmd+q", null)).?, "lock") != null);
    try testing.expect(std.mem.find(u8, refused(try parse("cmd+alt+esc", null)).?, "Force Quit") != null);
}

test "refusal_follows_the_letter_not_its_position" {
    // AZERTY: Q is where the US A is; cmd+shift+q is still refused, and
    // cmd+shift+a (at the US Q position) is not
    const azerty = struct {
        fn f(ch: u21) ?Stroke {
            return switch (ch) {
                'q' => .{ .code = 0x00 },
                'a' => .{ .code = 0x0C },
                else => null,
            };
        }
    }.f;
    try testing.expect(refused(try parse("cmd+shift+q", azerty)) != null);
    try testing.expect(refused(try parse("cmd+shift+a", azerty)) == null);
}

test "ordinary_chords_pass" {
    for ([_][]const u8{ "cmd+q", "cmd+w", "cmd+shift+t", "ctrl+c", "Return", "cmd+tab", "alt+F4", "Escape", "cmd+escape", "ctrl+q" }) |s|
        try testing.expect(refused(try parse(s, null)) == null);
}

test "typed_text_checks" {
    try testing.expect(checkText("héllo wörld ✓ 漢字 🙂\n\tend") == null);
    try testing.expectEqual(TextProblem{ .control = .{ .index = 3, .byte = 0x1b } }, checkText("abc\x1bdef").?);
    try testing.expectEqual(TextProblem{ .control = .{ .index = 0, .byte = 0x0d } }, checkText("\r\n").?);
    try testing.expectEqual(TextProblem.not_utf8, checkText("a\xffb").?);
    const long: [max_text + 1]u8 = @splat('a');
    try testing.expectEqual(TextProblem{ .too_long = max_text + 1 }, checkText(&long).?);
    try testing.expect(checkText(long[0..max_text]) == null);
    try testing.expectEqual(TextProblem{ .control = .{ .index = 1, .byte = 0x7f } }, checkText("a\x7f").?);
}

test "typed_text_steps" {
    var s = Steps{ .text = "aé\n🙂\t" };
    try testing.expectEqual(Step{ .unicode = .{ .units = .{ 'a', 0 }, .len = 1 } }, s.next().?);
    try testing.expectEqual(Step{ .unicode = .{ .units = .{ 0xe9, 0 }, .len = 1 } }, s.next().?);
    try testing.expectEqual(Step{ .key = 0x24 }, s.next().?);
    try testing.expectEqual(Step{ .unicode = .{ .units = .{ 0xD83D, 0xDE42 }, .len = 2 } }, s.next().?);
    try testing.expectEqual(Step{ .key = 0x30 }, s.next().?);
    try testing.expect(s.next() == null);
}
