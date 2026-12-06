//! Keys: chords such as ctrl+alt+t, read and written with a machine's
//! keyboard layout, and the chords that are refused unless the owner's
//! file lists them.
//!
//! The codes are USB HID keyboard usage numbers. Characters are found in
//! the machine's layout (layouts.zig); keys with names are the same on all.
const std = @import("std");
const ch = @import("ch9329.zig");
const layouts = @import("layouts.zig");
const Layout = layouts.Layout;

pub const key_enter: u8 = 0x28;
pub const key_tab: u8 = 0x2B;
pub const key_backspace: u8 = 0x2A;
pub const key_delete: u8 = 0x4C;
pub const key_printscreen: u8 = 0x46;
pub const key_f1: u8 = 0x3A;
pub const key_f12: u8 = 0x45;
pub const key_power: u8 = 0x66;

const Named = struct { []const u8, u8 };
/// The first name of a code is the one it is written with.
const names = [_]Named{
    .{ "enter", key_enter },   .{ "return", key_enter },      .{ "esc", 0x29 },         .{ "escape", 0x29 },
    .{ "backspace", 0x2A },    .{ "tab", key_tab },           .{ "space", 0x2C },       .{ "capslock", 0x39 },
    .{ "printscreen", 0x46 },  .{ "sysrq", 0x46 },            .{ "scrolllock", 0x47 },  .{ "pause", 0x48 },
    .{ "insert", 0x49 },       .{ "home", 0x4A },             .{ "pageup", 0x4B },      .{ "delete", key_delete },
    .{ "del", key_delete },    .{ "end", 0x4D },              .{ "pagedown", 0x4E },    .{ "right", 0x4F },
    .{ "left", 0x50 },         .{ "down", 0x51 },             .{ "up", 0x52 },          .{ "numlock", 0x53 },
    .{ "menu", 0x65 },         .{ "power", key_power },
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

    /// "ctrl+alt+delete": as it is written in a file and in the log. A key
    /// with no name is written as the character it gives in the layout.
    pub fn write(c: *const Chord, buf: *[96]u8, l: *const Layout) []const u8 {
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
            writeKey(&w, k, l) catch unreachable;
        }
        return w.buffered();
    }
};

fn writeKey(w: *std.Io.Writer, code: u8, l: *const Layout) !void {
    for (names) |n| if (n[1] == code) return w.writeAll(n[0]);
    if (code >= key_f1 and code <= key_f12) return w.print("f{d}", .{code - key_f1 + 1});
    if (layouts.charOf(l, code, 0)) |c| {
        if (c == '+') return w.writeAll("plus");
        if (c > ' ') return w.print("{u}", .{c});
    }
    return w.print("0x{x:0>2}", .{code});
}

pub const ChordError = error{ Empty, UnknownKey, TooManyKeys, Repeated, NotOneKey };

/// Reads "ctrl+alt+t". Names are case-blind; a single character names the
/// key that gives it in the layout, and one that needs Shift there adds
/// Shift ("ctrl+?"); a capital letter names its letter's key. The plus key
/// is written "plus". A character that needs AltGr or a dead key is no key
/// of a chord (NotOneKey).
pub fn parseChord(text: []const u8, l: *const Layout) ChordError!Chord {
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
            if (std.ascii.eqlIgnoreCase(part, "plus")) break :blk layouts.keyWith(l, '+') orelse return error.NotOneKey;
            const n = std.unicode.utf8ByteSequenceLength(part[0]) catch return error.UnknownKey;
            if (n != part.len) return error.UnknownKey;
            var cp = std.unicode.utf8Decode(part) catch return error.UnknownKey;
            if (cp <= ' ' or cp == 0x7F) return error.UnknownKey;
            if (cp < 0x80 and std.ascii.isUpper(@intCast(cp))) cp = std.ascii.toLower(@intCast(cp));
            const p = layouts.chordKey(l, cp) orelse return if (layouts.strokes(l, cp) != null) error.NotOneKey else error.UnknownKey;
            c.mods |= p.mods;
            break :blk p.key;
        };
        if (c.has(code)) return error.Repeated;
        if (c.n == 6) return error.TooManyKeys;
        c.keys[c.n] = code;
        c.n += 1;
    }
    if (!any) return error.Empty;
    return c;
}

/// "shift+ctrl": modifiers held through a click or a drag. Null when a
/// part is no modifier, or there is none.
pub fn parseMods(text: []const u8) ?u8 {
    var mods: u8 = 0;
    var it = std.mem.splitScalar(u8, text, '+');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        mods |= find(&mod_names, part) orelse return null;
    }
    return if (mods == 0) null else mods;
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

fn written(text: []const u8) ![]const u8 {
    const S = struct {
        threadlocal var buf: [96]u8 = undefined;
    };
    const c = try parseChord(text, layouts.us);
    return c.write(&S.buf, layouts.us);
}

test "a_chord_is_read_from_names_and_written_one_way" {
    const c = try parseChord("Ctrl+Alt+T", layouts.us);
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
    try testing.expectEqualStrings("ctrl+=", try written("ctrl+="));
    try testing.expectEqualStrings("ctrl+a+c", try written("ctrl+a+c"));
    try testing.expectEqualStrings("up", try written("up"));
    try testing.expectEqualStrings("space", try written("space"));
}

test "the_right_hand_modifiers_keep_their_own_bits" {
    try testing.expectEqual(ch.mod_ralt, (try parseChord("altgr+e", layouts.us)).mods);
    try testing.expectEqual(ch.mod_rctrl | ch.mod_shift, (try parseChord("rctrl+shift+a", layouts.us)).mods);
}

test "what_is_not_a_chord_is_refused" {
    try testing.expectError(error.Empty, parseChord("", layouts.us));
    try testing.expectError(error.Empty, parseChord("  ", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("ctrl++", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("hyper+a", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("f13", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("f0", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+\n", layouts.us));
    try testing.expectError(error.Repeated, parseChord("a+a", layouts.us));
    try testing.expectError(error.Repeated, parseChord("del+delete", layouts.us));
    try testing.expectError(error.TooManyKeys, parseChord("a+b+c+d+e+f+g", layouts.us));
}

fn whyNot(text: []const u8, allowed: []const Chord) !?[]const u8 {
    const c = try parseChord(text, layouts.us);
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
    const allowed = [_]Chord{ try parseChord("ctrl+alt+delete", layouts.us), try parseChord("power", layouts.us) };
    try testing.expect((try whyNot("ctrl+alt+delete", &allowed)) == null);
    try testing.expect((try whyNot("delete+alt+rctrl", &allowed)) == null);
    try testing.expect((try whyNot("power", &allowed)) == null);
    try testing.expect((try whyNot("ctrl+alt+shift+delete", &allowed)) != null);
    try testing.expect((try whyNot("ctrl+alt+backspace", &allowed)) != null);
    try testing.expect((try whyNot("ctrl+alt+f2", &allowed)) != null);
    try testing.expect((try whyNot("shift+power", &allowed)) != null);
}

test "a_character_in_a_chord_is_the_key_that_gives_it_on_the_machine's_layout" {
    const de = layouts.find("de").?;
    var buf: [96]u8 = undefined;
    const z = try parseChord("ctrl+z", de);
    try testing.expectEqualSlices(u8, &.{0x1C}, z.slice());
    try testing.expectEqualStrings("ctrl+z", z.write(&buf, de));
    // the same key is y on a US keyboard
    try testing.expectEqualStrings("ctrl+y", z.write(&buf, layouts.us));
    const u = try parseChord("ctrl+\u{fc}", de);
    try testing.expectEqualSlices(u8, &.{0x2F}, u.slice());
    try testing.expectEqualStrings("ctrl+\u{fc}", u.write(&buf, de));
    const p = try parseChord("ctrl+plus", de);
    try testing.expectEqualSlices(u8, &.{0x30}, p.slice());
    try testing.expectEqualStrings("ctrl+plus", p.write(&buf, de));
    try testing.expectEqualStrings("ctrl+shift+7", (try parseChord("ctrl+/", de)).write(&buf, de));
    try testing.expectError(error.NotOneKey, parseChord("ctrl+@", de));
    try testing.expectError(error.NotOneKey, parseChord("ctrl+\u{ea}", de));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+\u{fc}", layouts.us));
    try testing.expectError(error.UnknownKey, parseChord("ctrl+ab", de));
}

test "modifiers_for_a_click_are_read_by_name" {
    try testing.expectEqual(ch.mod_shift, parseMods("shift").?);
    try testing.expectEqual(ch.mod_ctrl | ch.mod_shift, parseMods("Ctrl + shift").?);
    try testing.expectEqual(ch.mod_gui, parseMods("cmd").?);
    try testing.expectEqual(ch.mod_alt, parseMods("option").?);
    try testing.expect(parseMods("") == null);
    try testing.expect(parseMods("shift+a") == null);
    try testing.expect(parseMods("shift+") == null);
    try testing.expect(parseMods("hyper") == null);
}
