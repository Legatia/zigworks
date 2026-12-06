//! Keyboard layouts: which key, with which modifiers and after which dead
//! key, gives a character on a target set to a layout, and back.
//!
//! The tables are in layout_tables.zig, written by scripts/layouts.py from
//! xkeyboard-config, the layouts as a Linux machine has them. Keys are USB
//! HID usages; modifiers are the chip's bits (0x02 Shift, 0x40 AltGr).
const std = @import("std");
const tables = @import("layout_tables.zig");

pub const Layout = tables.Table;
pub const Entry = tables.Entry;

pub const shift: u8 = 0x02;
pub const altgr: u8 = 0x40;
const rshift: u8 = 0x20;

pub const key_enter: u8 = 0x28;
pub const key_tab: u8 = 0x2B;

pub const us: *const Layout = &tables.all[0];

/// Other names a layout is found by.
const aliases = [_]struct { []const u8, []const u8 }{ .{ "bs", "ba" }, .{ "gb", "uk" } };

pub fn find(name: []const u8) ?*const Layout {
    var n = name;
    for (aliases) |al| if (std.mem.eql(u8, al[0], name)) {
        n = al[1];
    };
    for (&tables.all) |*l| if (std.mem.eql(u8, l.name, n)) return l;
    return null;
}

/// The layouts' names, with ", " between, for messages.
pub const names: []const u8 = blk: {
    var s: []const u8 = "";
    for (tables.all, 0..) |l, i| s = s ++ (if (i > 0) ", " else "") ++ l.name;
    break :blk s;
};

/// One key pressed with modifiers, then let go.
pub const Press = struct { key: u8, mods: u8 = 0 };

/// What gives one character: a dead key first, where one is needed.
pub const Strokes = struct {
    presses: [2]Press = undefined,
    n: u8 = 0,

    pub fn slice(s: *const Strokes) []const Press {
        return s.presses[0..s.n];
    }
};

fn entry(l: *const Layout, cp: u21) ?Entry {
    const Ctx = struct {
        fn order(want: u21, e: Entry) std.math.Order {
            return std.math.order(want, e.cp);
        }
    };
    const i = std.sort.binarySearch(Entry, l.entries, cp, Ctx.order) orelse return null;
    return l.entries[i];
}

/// The keys for one character of typed text: what the layout makes, Enter
/// for a line feed, Tab. Null for anything else.
pub fn strokes(l: *const Layout, cp: u21) ?Strokes {
    var s: Strokes = .{};
    switch (cp) {
        '\n' => s.presses[0] = .{ .key = key_enter },
        '\t' => s.presses[0] = .{ .key = key_tab },
        else => {
            const e = entry(l, cp) orelse return null;
            if (e.dead != 0) {
                s.presses[0] = .{ .key = e.dead, .mods = e.dead_mods };
                s.presses[1] = .{ .key = e.key, .mods = e.mods };
                s.n = 2;
                return s;
            }
            s.presses[0] = .{ .key = e.key, .mods = e.mods };
        },
    }
    s.n = 1;
    return s;
}

/// Shift on either side is Shift here; only Shift and AltGr count.
fn plain(mods: u8) ?u8 {
    var m = mods;
    if (m & rshift != 0) m = (m & ~rshift) | shift;
    if (m & ~(shift | altgr) != 0) return null;
    return m;
}

/// The character a key gives with these modifiers and no dead key before
/// it; null when it gives none (or the layout reaches that character
/// another way, which kvmmcp then never sends).
pub fn charOf(l: *const Layout, key: u8, mods: u8) ?u21 {
    const m = plain(mods) orelse return null;
    for (l.entries) |e| if (e.dead == 0 and e.key == key and e.mods == m) return e.cp;
    return null;
}

/// Whether the key, with these modifiers, is a dead key kvmmcp uses.
pub fn isDead(l: *const Layout, key: u8, mods: u8) bool {
    const m = plain(mods) orelse return false;
    for (l.entries) |e| if (e.dead == key and e.dead_mods == m) return true;
    return false;
}

/// The character a dead key and then a key give.
pub fn composed(l: *const Layout, dead: Press, key: u8, mods: u8) ?u21 {
    const dm = plain(dead.mods) orelse return null;
    const m = plain(mods) orelse return null;
    for (l.entries) |e| if (e.dead == dead.key and e.dead_mods == dm and e.key == key and e.mods == m) return e.cp;
    return null;
}

/// The key that gives the character with no dead key and no AltGr, and
/// whether Shift is part of it. For a single character in a chord.
pub fn chordKey(l: *const Layout, cp: u21) ?Press {
    const e = entry(l, cp) orelse return null;
    if (e.dead != 0 or e.mods & altgr != 0) return null;
    return .{ .key = e.key, .mods = e.mods };
}

/// The key that gives the character at any level without AltGr and dead
/// key, Shift or not: `plus` in a chord names the key with + on it.
pub fn keyWith(l: *const Layout, cp: u21) ?u8 {
    const p = chordKey(l, cp) orelse return null;
    return p.key;
}

const testing = std.testing;

fn one(l: *const Layout, cp: u21) !Press {
    const s = strokes(l, cp) orelse {
        std.debug.print("{s}: no key for U+{X:0>4}\n", .{ l.name, cp });
        return error.TestUnexpectedResult;
    };
    if (s.n != 1) return error.TestUnexpectedResult;
    return s.presses[0];
}

fn twoPresses(l: *const Layout, cp: u21) ![2]Press {
    const s = strokes(l, cp) orelse return error.TestUnexpectedResult;
    if (s.n != 2) return error.TestUnexpectedResult;
    return s.presses;
}

test "every_table_is_sorted_and_has_each_character_once" {
    for (tables.all) |l| {
        for (l.entries[1..], 0..) |e, i| try testing.expect(l.entries[i].cp < e.cp);
    }
}

test "the_layouts_are_found_by_name_and_by_their_other_names" {
    try testing.expectEqualStrings("de", find("de").?.name);
    try testing.expectEqualStrings("ba", find("bs").?.name);
    try testing.expectEqualStrings("uk", find("gb").?.name);
    try testing.expectEqualStrings("ch-de", find("ch-de").?.name);
    try testing.expect(find("DE") == null);
    try testing.expect(find("dvorak") == null);
    for ([_][]const u8{ "us", "uk", "de", "fr", "it", "es", "si", "hr", "ba", "cz", "pl", "se", "no", "dk", "fi", "ch-de", "ch-fr" }) |n|
        try testing.expect(find(n) != null);
    try testing.expect(std.mem.startsWith(u8, names, "us, uk, de, fr"));
}

/// The US table as it was written by hand before the tables were generated,
/// from memory of the HID usage tables: the generated one must agree.
fn usByHand(c: u8) ?Press {
    const symbols = [_]struct { u8, u8, u8 }{
        .{ 0x2D, '-', '_' },  .{ 0x2E, '=', '+' }, .{ 0x2F, '[', '{' }, .{ 0x30, ']', '}' },
        .{ 0x31, '\\', '|' }, .{ 0x33, ';', ':' }, .{ 0x34, '\'', '"' }, .{ 0x35, '`', '~' },
        .{ 0x36, ',', '<' },  .{ 0x37, '.', '>' }, .{ 0x38, '/', '?' },
    };
    const digit_shift = "!@#$%^&*()";
    return switch (c) {
        'a'...'z' => .{ .key = 0x04 + (c - 'a') },
        'A'...'Z' => .{ .key = 0x04 + (c - 'A'), .mods = shift },
        '1'...'9' => .{ .key = 0x1E + (c - '1') },
        '0' => .{ .key = 0x27 },
        ' ' => .{ .key = 0x2C },
        else => {
            if (std.mem.indexOfScalar(u8, digit_shift, c)) |i| return .{ .key = 0x1E + @as(u8, @intCast(i)), .mods = shift };
            for (symbols) |s| {
                if (s[1] == c) return .{ .key = s[0] };
                if (s[2] == c) return .{ .key = s[0], .mods = shift };
            }
            return null;
        },
    };
}

test "the_generated_us_table_is_the_one_written_by_hand_before" {
    try testing.expectEqual(@as(usize, 95), us.entries.len);
    var c: u8 = 0x20;
    while (c < 0x7F) : (c += 1) try testing.expectEqual(usByHand(c).?, try one(us, c));
    try testing.expect(us.dead_keys.len == 0);
}

test "enter_and_tab_are_keys_on_every_layout_and_nothing_else_outside_text" {
    for (&tables.all) |*l| {
        try testing.expectEqual(Press{ .key = key_enter }, try one(l, '\n'));
        try testing.expectEqual(Press{ .key = key_tab }, try one(l, '\t'));
        try testing.expect(strokes(l, '\r') == null);
        try testing.expect(strokes(l, 0x1B) == null);
        try testing.expect(strokes(l, 0x7F) == null);
        try testing.expect(strokes(l, 0x4E2D) == null); // a Chinese character
    }
}

// Spot checks written by hand from the layouts as they are printed on the
// keyboards; the tables were generated, these were not.

test "german_swaps_y_and_z_and_has_umlauts_and_altgr" {
    const de = find("de").?;
    try testing.expectEqual(Press{ .key = 0x1D }, try one(de, 'y'));
    try testing.expectEqual(Press{ .key = 0x1C }, try one(de, 'z'));
    try testing.expectEqual(Press{ .key = 0x2F }, try one(de, 0xFC)); // ü
    try testing.expectEqual(Press{ .key = 0x33 }, try one(de, 0xF6)); // ö
    try testing.expectEqual(Press{ .key = 0x34 }, try one(de, 0xE4)); // ä
    try testing.expectEqual(Press{ .key = 0x2D }, try one(de, 0xDF)); // ß
    try testing.expectEqual(Press{ .key = 0x14, .mods = altgr }, try one(de, '@'));
    try testing.expectEqual(Press{ .key = 0x08, .mods = altgr }, try one(de, 0x20AC)); // €
    try testing.expectEqual(Press{ .key = 0x30 }, try one(de, '+'));
    try testing.expectEqual(Press{ .key = 0x24, .mods = shift }, try one(de, '/'));
    try testing.expectEqual(Press{ .key = 0x64 }, try one(de, '<'));
    try testing.expectEqual(Press{ .key = 0x64, .mods = altgr }, try one(de, '|'));
    // ^ is a dead key: ^ then e is ê, ^ then space is ^
    try testing.expectEqual([2]Press{ .{ .key = 0x35 }, .{ .key = 0x08 } }, try twoPresses(de, 0xEA));
    try testing.expectEqual([2]Press{ .{ .key = 0x35 }, .{ .key = 0x2C } }, try twoPresses(de, '^'));
    // ´ (the key left of Backspace) then e is é
    try testing.expectEqual([2]Press{ .{ .key = 0x2E }, .{ .key = 0x08 } }, try twoPresses(de, 0xE9));
}

test "french_is_azerty_with_digits_on_shift" {
    const fr = find("fr").?;
    try testing.expectEqual(Press{ .key = 0x14 }, try one(fr, 'a'));
    try testing.expectEqual(Press{ .key = 0x04 }, try one(fr, 'q'));
    try testing.expectEqual(Press{ .key = 0x1A }, try one(fr, 'z'));
    try testing.expectEqual(Press{ .key = 0x1D }, try one(fr, 'w'));
    try testing.expectEqual(Press{ .key = 0x33 }, try one(fr, 'm'));
    try testing.expectEqual(Press{ .key = 0x1E, .mods = shift }, try one(fr, '1'));
    try testing.expectEqual(Press{ .key = 0x1F }, try one(fr, 0xE9)); // é
    try testing.expectEqual(Press{ .key = 0x27 }, try one(fr, 0xE0)); // à
    try testing.expectEqual(Press{ .key = 0x27, .mods = altgr }, try one(fr, '@'));
    try testing.expectEqual([2]Press{ .{ .key = 0x2F }, .{ .key = 0x08 } }, try twoPresses(fr, 0xEA)); // ^ then e
}

test "the_other_layouts_put_their_own_letters_where_their_keyboards_have_them" {
    const P = Press;
    const cases = [_]struct { []const u8, u21, P }{
        .{ "uk", '"', .{ .key = 0x1F, .mods = shift } },
        .{ "uk", '@', .{ .key = 0x34, .mods = shift } },
        .{ "uk", 0xA3, .{ .key = 0x20, .mods = shift } }, // £
        .{ "uk", '#', .{ .key = 0x31 } },
        .{ "it", 0xE8, .{ .key = 0x2F } }, // è
        .{ "it", 0xF2, .{ .key = 0x33 } }, // ò
        .{ "es", 0xF1, .{ .key = 0x33 } }, // ñ
        .{ "es", 0xE7, .{ .key = 0x31 } }, // ç
        .{ "si", 0x10D, .{ .key = 0x33 } }, // č
        .{ "si", 0x161, .{ .key = 0x2F } }, // š
        .{ "si", 0x17E, .{ .key = 0x31 } }, // ž
        .{ "si", 'z', .{ .key = 0x1C } },
        .{ "hr", 0x111, .{ .key = 0x30 } }, // đ
        .{ "cz", 0x11B, .{ .key = 0x1F } }, // ě
        .{ "cz", 0x159, .{ .key = 0x22 } }, // ř
        .{ "cz", 'z', .{ .key = 0x1C } },
        .{ "pl", 0x105, .{ .key = 0x04, .mods = altgr } }, // ą
        .{ "pl", 0x142, .{ .key = 0x0F, .mods = altgr } }, // ł
        .{ "pl", 'z', .{ .key = 0x1D } },
        .{ "se", 0xE5, .{ .key = 0x2F } }, // å
        .{ "se", 0xF6, .{ .key = 0x33 } }, // ö
        .{ "no", 0xF8, .{ .key = 0x33 } }, // ø
        .{ "no", 0xE6, .{ .key = 0x34 } }, // æ
        .{ "dk", 0xE6, .{ .key = 0x33 } }, // æ
        .{ "dk", 0xF8, .{ .key = 0x34 } }, // ø
        .{ "fi", 0xE4, .{ .key = 0x34 } }, // ä
        .{ "ch-de", 'z', .{ .key = 0x1C } },
        .{ "ch-de", 0xFC, .{ .key = 0x2F } }, // ü
        .{ "ch-fr", 0xE8, .{ .key = 0x2F } }, // è
    };
    for (cases) |c| {
        const got = try one(find(c[0]).?, c[1]);
        if (!std.meta.eql(got, c[2])) {
            std.debug.print("{s} U+{X:0>4}: wanted {any}, got {any}\n", .{ c[0], c[1], c[2], got });
            return error.TestUnexpectedResult;
        }
    }
}

test "keys_read_back_as_the_characters_they_type" {
    for (&tables.all) |*l| for (l.entries) |e| {
        if (e.dead == 0) {
            try testing.expectEqual(e.cp, charOf(l, e.key, e.mods).?);
        } else {
            try testing.expect(isDead(l, e.dead, e.dead_mods));
            try testing.expectEqual(e.cp, composed(l, .{ .key = e.dead, .mods = e.dead_mods }, e.key, e.mods).?);
        }
    };
    const de = find("de").?;
    try testing.expectEqual(@as(u21, 'Z'), charOf(de, 0x1C, rshift).?);
    try testing.expect(charOf(de, 0x1C, 0x01) == null); // with Ctrl it is no character
    try testing.expect(!isDead(us, 0x35, 0));
}

test "a_chord_takes_a_character_typed_without_altgr_or_a_dead_key" {
    const de = find("de").?;
    try testing.expectEqual(Press{ .key = 0x1C }, chordKey(de, 'z').?);
    try testing.expectEqual(Press{ .key = 0x24, .mods = shift }, chordKey(de, '/').?);
    try testing.expect(chordKey(de, '@') == null);
    try testing.expect(chordKey(de, 0xEA) == null);
    try testing.expectEqual(@as(u8, 0x30), keyWith(de, '+').?);
    try testing.expectEqual(@as(u8, 0x2E), keyWith(us, '+').?);
}
