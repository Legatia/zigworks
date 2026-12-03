//! Keys: which key code a character or a key's name has on a US keyboard,
//! chords such as ctrl+alt+t, and the chords that are refused unless the
//! owner's file lists them.
//!
//! The codes are USB HID keyboard usage numbers. Only a US layout is
//! mapped: on a target set to another layout some characters come out
//! wrong.
const std = @import("std");
const ch = @import("ch9329.zig");

pub const key_enter: u8 = 0x28;
pub const key_tab: u8 = 0x2B;
pub const key_backspace: u8 = 0x2A;
pub const key_delete: u8 = 0x4C;
pub const key_printscreen: u8 = 0x46;
pub const key_f1: u8 = 0x3A;
pub const key_f12: u8 = 0x45;
pub const key_power: u8 = 0x66;

pub const Stroke = struct { code: u8, shift: bool = false };

/// The unshifted and shifted character of each key from 0x2D to 0x38
/// (0x32 is not on a US keyboard).
const symbols = [_]struct { u8, u8, u8 }{
    .{ 0x2D, '-', '_' },  .{ 0x2E, '=', '+' }, .{ 0x2F, '[', '{' }, .{ 0x30, ']', '}' },
    .{ 0x31, '\\', '|' }, .{ 0x33, ';', ':' }, .{ 0x34, '\'', '"' }, .{ 0x35, '`', '~' },
    .{ 0x36, ',', '<' },  .{ 0x37, '.', '>' }, .{ 0x38, '/', '?' },
};
/// What shift gives on the keys 1 to 9 and 0.
const digit_shift = "!@#$%^&*()";

/// The key for one character of typed text: printable ASCII, Enter for a
/// line feed, Tab. Null for anything else.
pub fn stroke(c: u8) ?Stroke {
    return switch (c) {
        'a'...'z' => .{ .code = 0x04 + (c - 'a') },
        'A'...'Z' => .{ .code = 0x04 + (c - 'A'), .shift = true },
        '1'...'9' => .{ .code = 0x1E + (c - '1') },
        '0' => .{ .code = 0x27 },
        '\n' => .{ .code = key_enter },
        '\t' => .{ .code = key_tab },
        ' ' => .{ .code = 0x2C },
        else => {
            if (std.mem.indexOfScalar(u8, digit_shift, c)) |i| return .{ .code = 0x1E + @as(u8, @intCast(i)), .shift = true };
            for (symbols) |s| {
                if (s[1] == c) return .{ .code = s[0] };
                if (s[2] == c) return .{ .code = s[0], .shift = true };
            }
            return null;
        },
    };
}

/// The character a key gives, with or without shift; null when it gives
/// none (Enter and Tab count as none here: they are keys, not text).
pub fn charOf(code: u8, shift: bool) ?u8 {
    return switch (code) {
        0x04...0x1D => (if (shift) @as(u8, 'A') else 'a') + (code - 0x04),
        0x1E...0x26 => if (shift) digit_shift[code - 0x1E] else '1' + (code - 0x1E),
        0x27 => if (shift) ')' else '0',
        0x2C => ' ',
        else => {
            for (symbols) |s| if (s[0] == code) return if (shift) s[2] else s[1];
            return null;
        },
    };
}

const Named = struct { []const u8, u8 };
/// The first name of a code is the one it is written with.
const names = [_]Named{
    .{ "enter", key_enter },   .{ "return", key_enter },      .{ "esc", 0x29 },         .{ "escape", 0x29 },
    .{ "backspace", 0x2A },    .{ "tab", key_tab },           .{ "space", 0x2C },       .{ "capslock", 0x39 },
    .{ "printscreen", 0x46 },  .{ "sysrq", 0x46 },            .{ "scrolllock", 0x47 },  .{ "pause", 0x48 },
    .{ "insert", 0x49 },       .{ "home", 0x4A },             .{ "pageup", 0x4B },      .{ "delete", key_delete },
    .{ "del", key_delete },    .{ "end", 0x4D },              .{ "pagedown", 0x4E },    .{ "right", 0x4F },
    .{ "left", 0x50 },         .{ "down", 0x51 },             .{ "up", 0x52 },          .{ "numlock", 0x53 },
    .{ "menu", 0x65 },         .{ "power", key_power },       .{ "plus", 0x2E },
};
const mod_names = [_]Named{
    .{ "ctrl", ch.mod_ctrl },   .{ "control", ch.mod_ctrl }, .{ "shift", ch.mod_shift }, .{ "alt", ch.mod_alt },
    .{ "option", ch.mod_alt },  .{ "gui", ch.mod_gui },      .{ "win", ch.mod_gui },     .{ "cmd", ch.mod_gui },
    .{ "super", ch.mod_gui },   .{ "meta", ch.mod_gui },     .{ "rctrl", ch.mod_rctrl }, .{ "rshift", ch.mod_rshift },
    .{ "ralt", ch.mod_ralt },   .{ "altgr", ch.mod_ralt },   .{ "rgui", ch.mod_rgui },
};

/// Keys pressed together: modifiers and up to six other keys.
pub const Chord = struct {
    mods: u8 = 0,
    keys: [6]u8 = @splat(0),
    n: u8 = 0,

    pub fn slice(c: *const Chord) []const u8 {
        return c.keys[0..c.n];
    }

    pub fn has(c: *const Chord, code: u8) bool {
        return std.mem.indexOfScalar(u8, c.slice(), code) != null;
    }

    /// The modifiers with left and right taken as one: ctrl, shift, alt, gui.
    pub fn sides(c: *const Chord) u8 {
        return (c.mods | (c.mods >> 4)) & 0x0F;
    }

    /// Whether both press the same keys, whatever the order or the side of
    /// a modifier.
    pub fn same(x: *const Chord, y: *const Chord) bool {
        if (x.sides() != y.sides() or x.n != y.n) return false;
        for (x.slice()) |k| if (!y.has(k)) return false;
        return true;
    }

    /// "ctrl+alt+delete": as it is written in a file and in the log.
    pub fn write(c: *const Chord, buf: *[96]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var first = true;
        const s = c.sides();
        inline for (.{ .{ ch.mod_ctrl, "ctrl" }, .{ ch.mod_shift, "shift" }, .{ ch.mod_alt, "alt" }, .{ ch.mod_gui, "gui" } }) |m| {
            if (s & m[0] != 0) {
                w.print("{s}{s}", .{ if (first) "" else "+", m[1] }) catch unreachable;
                first = false;
            }
        }
        for (c.slice()) |k| {
            if (!first) w.writeByte('+') catch unreachable;
            first = false;
            writeKey(&w, k) catch unreachable;
        }
        return w.buffered();
    }
};

fn writeKey(w: *std.Io.Writer, code: u8) !void {
    for (names) |n| if (n[1] == code and code != 0x2E) return w.writeAll(n[0]);
    if (code >= key_f1 and code <= key_f12) return w.print("f{d}", .{code - key_f1 + 1});
    if (charOf(code, false)) |c| return w.writeByte(c);
    return w.print("0x{x:0>2}", .{code});
}

pub const ChordError = error{ Empty, UnknownKey, TooManyKeys, Repeated };

/// Reads "ctrl+alt+t". Names are case-blind; a single character names its
/// key, and one that needs shift on a US keyboard adds shift ("ctrl+?").
/// The plus key is written "plus".
pub fn parseChord(text: []const u8) ChordError!Chord {
    var c: Chord = .{};
    var any = false;
    var it = std.mem.splitScalar(u8, text, '+');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        if (part.len == 0) return if (any or it.peek() != null) error.UnknownKey else error.Empty;
        any = true;
        if (find(&mod_names, part)) |m| {
            c.mods |= m;
            continue;
        }
        const code = find(&names, part) orelse fkey(part) orelse blk: {
            if (part.len != 1) return error.UnknownKey;
            const s = stroke(part[0]) orelse return error.UnknownKey;
            if (part[0] == '\n' or part[0] == '\t') return error.UnknownKey;
            if (s.shift and !std.ascii.isUpper(part[0])) c.mods |= ch.mod_shift;
            break :blk s.code;
        };
        if (c.has(code)) return error.Repeated;
        if (c.n == 6) return error.TooManyKeys;
        c.keys[c.n] = code;
        c.n += 1;
    }
    if (!any) return error.Empty;
    return c;
}

fn find(table: []const Named, part: []const u8) ?u8 {
    for (table) |n| if (std.ascii.eqlIgnoreCase(n[0], part)) return n[1];
    return null;
}

fn fkey(part: []const u8) ?u8 {
    if (part.len < 2 or (part[0] != 'f' and part[0] != 'F')) return null;
    const n = std.fmt.parseInt(u8, part[1..], 10) catch return null;
    if (n < 1 or n > 12 or part[1] == '0' or part[1] == '+') return null;
    return key_f1 + n - 1;
}

/// Why a chord is refused unless the owner's file lists it, or null. A
/// chord is refused when it contains one of these, so that an extra key
/// does not get around it.
pub fn guarded(c: *const Chord) ?[]const u8 {
    const s = c.sides();
    if (c.has(key_power)) return "it presses the power key";
    const ctrl_alt = s & ch.mod_ctrl != 0 and s & ch.mod_alt != 0;
    if (ctrl_alt and (c.has(key_delete) or c.has(key_backspace))) return "Ctrl+Alt with Delete or Backspace restarts a machine or ends its session";
    if (ctrl_alt) for (c.slice()) |k| {
        if (k >= key_f1 and k <= key_f12) return "Ctrl+Alt with a function key switches to another console, away from the screen";
    };
    if (s & ch.mod_alt != 0 and c.has(key_printscreen)) return "Alt with Print Screen is SysRq, which can restart a Linux machine";
    return null;
}

/// Whether the chord may be pressed: not guarded, or exactly one of the
/// chords the file lists.
pub fn refused(c: *const Chord, allowed: []const Chord) ?[]const u8 {
    const why = guarded(c) orelse return null;
    for (allowed) |*a| if (a.same(c)) return null;
    return why;
}

const testing = std.testing;

test "letters_and_digits_have_their_us_key_codes" {
    try testing.expectEqual(Stroke{ .code = 0x04 }, stroke('a').?);
    try testing.expectEqual(Stroke{ .code = 0x1D }, stroke('z').?);
    try testing.expectEqual(Stroke{ .code = 0x0B, .shift = true }, stroke('H').?);
    try testing.expectEqual(Stroke{ .code = 0x1E }, stroke('1').?);
    try testing.expectEqual(Stroke{ .code = 0x26 }, stroke('9').?);
    try testing.expectEqual(Stroke{ .code = 0x27 }, stroke('0').?);
    try testing.expectEqual(Stroke{ .code = 0x2C }, stroke(' ').?);
    try testing.expectEqual(Stroke{ .code = 0x28 }, stroke('\n').?);
    try testing.expectEqual(Stroke{ .code = 0x2B }, stroke('\t').?);
}

test "symbols_need_shift_where_a_us_keyboard_needs_it" {
    try testing.expectEqual(Stroke{ .code = 0x1E, .shift = true }, stroke('!').?);
    try testing.expectEqual(Stroke{ .code = 0x1F, .shift = true }, stroke('@').?);
    try testing.expectEqual(Stroke{ .code = 0x20, .shift = true }, stroke('#').?);
    try testing.expectEqual(Stroke{ .code = 0x27, .shift = true }, stroke(')').?);
    try testing.expectEqual(Stroke{ .code = 0x2D }, stroke('-').?);
    try testing.expectEqual(Stroke{ .code = 0x2D, .shift = true }, stroke('_').?);
    try testing.expectEqual(Stroke{ .code = 0x2E, .shift = true }, stroke('+').?);
    try testing.expectEqual(Stroke{ .code = 0x31 }, stroke('\\').?);
    try testing.expectEqual(Stroke{ .code = 0x31, .shift = true }, stroke('|').?);
    try testing.expectEqual(Stroke{ .code = 0x33, .shift = true }, stroke(':').?);
    try testing.expectEqual(Stroke{ .code = 0x34, .shift = true }, stroke('"').?);
    try testing.expectEqual(Stroke{ .code = 0x35, .shift = true }, stroke('~').?);
    try testing.expectEqual(Stroke{ .code = 0x38 }, stroke('/').?);
    try testing.expectEqual(Stroke{ .code = 0x38, .shift = true }, stroke('?').?);
}

test "every_printable_ascii_character_has_a_key_and_comes_back_from_it" {
    var c: u8 = 0x20;
    while (c < 0x7F) : (c += 1) {
        const s = stroke(c) orelse {
            std.debug.print("no key for {c}\n", .{c});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(c, charOf(s.code, s.shift).?);
    }
}

test "nothing_outside_ascii_text_has_a_key" {
    try testing.expect(stroke(0x00) == null);
    try testing.expect(stroke(0x1B) == null);
    try testing.expect(stroke('\r') == null);
    try testing.expect(stroke(0x7F) == null);
    try testing.expect(stroke(0xC3) == null);
}

fn written(text: []const u8) ![]const u8 {
    const S = struct {
        threadlocal var buf: [96]u8 = undefined;
    };
    const c = try parseChord(text);
    return c.write(&S.buf);
}

test "a_chord_is_read_from_names_and_written_one_way" {
    const c = try parseChord("Ctrl+Alt+T");
    try testing.expectEqual(ch.mod_ctrl | ch.mod_alt, c.mods);
    try testing.expectEqualSlices(u8, &.{0x17}, c.slice());
    try testing.expectEqualStrings("ctrl+alt+t", try written("alt + CONTROL + t"));
    try testing.expectEqualStrings("ctrl+alt+delete", try written("ralt+rctrl+del"));
    try testing.expectEqualStrings("gui", try written("win"));
    try testing.expectEqualStrings("gui+l", try written("cmd+l"));
    try testing.expectEqualStrings("f5", try written("F5"));
    try testing.expectEqualStrings("alt+f12", try written("alt+f12"));
    try testing.expectEqualStrings("enter", try written("return"));
    try testing.expectEqualStrings("ctrl+shift+/", try written("ctrl+?"));
    try testing.expectEqualStrings("ctrl+=", try written("ctrl+plus"));
    try testing.expectEqualStrings("ctrl+a+c", try written("ctrl+a+c"));
    try testing.expectEqualStrings("up", try written("up"));
    try testing.expectEqualStrings("space", try written("space"));
}

test "the_right_hand_modifiers_keep_their_own_bits" {
    try testing.expectEqual(ch.mod_ralt, (try parseChord("altgr+e")).mods);
    try testing.expectEqual(ch.mod_rctrl | ch.mod_shift, (try parseChord("rctrl+shift+a")).mods);
}

test "what_is_not_a_chord_is_refused" {
    try testing.expectError(error.Empty, parseChord(""));
    try testing.expectError(error.Empty, parseChord("  "));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+"));
    try testing.expectError(error.UnknownKey, parseChord("ctrl++"));
    try testing.expectError(error.UnknownKey, parseChord("hyper+a"));
    try testing.expectError(error.UnknownKey, parseChord("f13"));
    try testing.expectError(error.UnknownKey, parseChord("f0"));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+\n"));
    try testing.expectError(error.Repeated, parseChord("a+a"));
    try testing.expectError(error.Repeated, parseChord("del+delete"));
    try testing.expectError(error.TooManyKeys, parseChord("a+b+c+d+e+f+g"));
}

fn whyNot(text: []const u8, allowed: []const Chord) !?[]const u8 {
    const c = try parseChord(text);
    return refused(&c, allowed);
}

test "chords_that_restart_or_leave_the_screen_are_refused" {
    try testing.expect(std.mem.indexOf(u8, (try whyNot("ctrl+alt+delete", &.{})).?, "restarts") != null);
    try testing.expect((try whyNot("ctrl+alt+backspace", &.{})) != null);
    try testing.expect((try whyNot("rctrl+ralt+del", &.{})) != null);
    try testing.expect((try whyNot("ctrl+alt+f1", &.{})) != null);
    try testing.expect((try whyNot("ctrl+alt+f12", &.{})) != null);
    try testing.expect((try whyNot("alt+sysrq+b", &.{})) != null);
    try testing.expect((try whyNot("alt+printscreen", &.{})) != null);
    try testing.expect((try whyNot("power", &.{})) != null);
}

test "an_extra_key_does_not_get_around_it" {
    try testing.expect((try whyNot("ctrl+alt+shift+delete", &.{})) != null);
    try testing.expect((try whyNot("ctrl+alt+a+delete", &.{})) != null);
    try testing.expect((try whyNot("gui+power", &.{})) != null);
}

test "ordinary_chords_pass" {
    try testing.expect((try whyNot("ctrl+c", &.{})) == null);
    try testing.expect((try whyNot("alt+tab", &.{})) == null);
    try testing.expect((try whyNot("ctrl+alt+t", &.{})) == null);
    try testing.expect((try whyNot("delete", &.{})) == null);
    try testing.expect((try whyNot("ctrl+delete", &.{})) == null);
    try testing.expect((try whyNot("alt+f4", &.{})) == null);
    try testing.expect((try whyNot("printscreen", &.{})) == null);
    try testing.expect((try whyNot("f1", &.{})) == null);
}

test "a_listed_chord_is_allowed_only_exactly_as_listed" {
    const allowed = [_]Chord{ try parseChord("ctrl+alt+delete"), try parseChord("power") };
    try testing.expect((try whyNot("ctrl+alt+delete", &allowed)) == null);
    try testing.expect((try whyNot("delete+alt+rctrl", &allowed)) == null);
    try testing.expect((try whyNot("power", &allowed)) == null);
    try testing.expect((try whyNot("ctrl+alt+shift+delete", &allowed)) != null);
    try testing.expect((try whyNot("ctrl+alt+backspace", &allowed)) != null);
    try testing.expect((try whyNot("ctrl+alt+f2", &allowed)) != null);
    try testing.expect((try whyNot("shift+power", &allowed)) != null);
}
