//! The keyboard apps get: a layout (US built in, or one read from the
//! system's XKB files), spare keys for characters the layout lacks, the
//! XKB text that is handed to apps, and how a text or a key name becomes
//! key presses.
const std = @import("std");
const Allocator = std.mem.Allocator;
const xkb = @import("xkb.zig");
const keysyms = @import("keysyms.zig");

/// A key that types no character: the same on every layout.
pub const Fixed = struct {
    /// Linux input event code; the XKB keycode is this plus 8.
    code: u8,
    /// The name on the command line, lower case.
    name: []const u8,
    /// XKB keysym names without and with Shift.
    lo: []const u8,
    hi: []const u8 = "",
};

pub const right_alt: u8 = 100;
pub const left_shift: u8 = 42;

pub const fixed = [_]Fixed{
    .{ .code = 1, .name = "escape", .lo = "Escape" },
    .{ .code = 14, .name = "backspace", .lo = "BackSpace" },
    .{ .code = 15, .name = "tab", .lo = "Tab", .hi = "ISO_Left_Tab" },
    .{ .code = 28, .name = "enter", .lo = "Return" },
    .{ .code = 29, .name = "ctrl", .lo = "Control_L" },
    .{ .code = 42, .name = "shift", .lo = "Shift_L" },
    .{ .code = 54, .name = "shift_r", .lo = "Shift_R" },
    .{ .code = 56, .name = "alt", .lo = "Alt_L" },
    .{ .code = 58, .name = "capslock", .lo = "Caps_Lock" },
    .{ .code = 59, .name = "f1", .lo = "F1" },
    .{ .code = 60, .name = "f2", .lo = "F2" },
    .{ .code = 61, .name = "f3", .lo = "F3" },
    .{ .code = 62, .name = "f4", .lo = "F4" },
    .{ .code = 63, .name = "f5", .lo = "F5" },
    .{ .code = 64, .name = "f6", .lo = "F6" },
    .{ .code = 65, .name = "f7", .lo = "F7" },
    .{ .code = 66, .name = "f8", .lo = "F8" },
    .{ .code = 67, .name = "f9", .lo = "F9" },
    .{ .code = 68, .name = "f10", .lo = "F10" },
    .{ .code = 87, .name = "f11", .lo = "F11" },
    .{ .code = 88, .name = "f12", .lo = "F12" },
    .{ .code = 97, .name = "ctrl_r", .lo = "Control_R" },
    // Alt_R, or ISO_Level3_Shift on layouts with a third level
    .{ .code = right_alt, .name = "alt_r", .lo = "Alt_R" },
    .{ .code = 102, .name = "home", .lo = "Home" },
    .{ .code = 103, .name = "up", .lo = "Up" },
    .{ .code = 104, .name = "pageup", .lo = "Prior" },
    .{ .code = 105, .name = "left", .lo = "Left" },
    .{ .code = 106, .name = "right", .lo = "Right" },
    .{ .code = 107, .name = "end", .lo = "End" },
    .{ .code = 108, .name = "down", .lo = "Down" },
    .{ .code = 109, .name = "pagedown", .lo = "Next" },
    .{ .code = 110, .name = "insert", .lo = "Insert" },
    .{ .code = 111, .name = "delete", .lo = "Delete" },
    .{ .code = 125, .name = "super", .lo = "Super_L" },
    .{ .code = 127, .name = "menu", .lo = "Menu" },
};

/// Key codes that hold, one each, characters the layout does not have:
/// F13 to F24, the Japanese RO and YEN keys, keypad keys other than Enter.
/// Chrome drops key codes it has no DOM code for; these have one.
pub const spare = [_]u8{ 183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, 89, 124, 55, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 98, 117, 121, 179 };

/// Modifier bits as apps get them (the fixed XKB order).
pub const Mods = struct {
    pub const shift: u32 = 1;
    pub const lock: u32 = 2;
    pub const ctrl: u32 = 4;
    pub const alt: u32 = 8;
    pub const super: u32 = 64;
    /// Mod5: the third level (right Alt on layouts that have one).
    pub const level3: u32 = 128;
};

pub const Modifier = struct { name: []const u8, mask: u32, code: u8 };

pub const modifiers = [_]Modifier{
    .{ .name = "shift", .mask = Mods.shift, .code = 42 },
    .{ .name = "ctrl", .mask = Mods.ctrl, .code = 29 },
    .{ .name = "control", .mask = Mods.ctrl, .code = 29 },
    .{ .name = "alt", .mask = Mods.alt, .code = 56 },
    .{ .name = "super", .mask = Mods.super, .code = 125 },
    .{ .name = "meta", .mask = Mods.super, .code = 125 },
    .{ .name = "altgr", .mask = Mods.level3, .code = right_alt },
};

/// The key called `name` that types no character (case does not matter;
/// "return", "esc", "del", "pgup" and "pgdn" are also known).
pub fn fixedByName(name: []const u8) ?Fixed {
    var buf: [16]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, name);
    const aliases = [_][2][]const u8{ .{ "return", "enter" }, .{ "esc", "escape" }, .{ "del", "delete" }, .{ "pgup", "pageup" }, .{ "pgdn", "pagedown" } };
    var wanted: []const u8 = lower;
    for (aliases) |a| {
        if (std.mem.eql(u8, lower, a[0])) wanted = a[1];
    }
    for (fixed) |k| {
        if (std.mem.eql(u8, k.name, wanted)) return k;
    }
    return null;
}

/// The character a keysym name stands for: from the table, `U20AC`, or a
/// number (`0x10020ac`). Null for dead keys, function keys and names
/// headdesk does not know.
pub fn codepoint(name: []const u8) ?u21 {
    if (name.len == 0) return null;
    var lo: usize = 0;
    var hi: usize = keysyms.table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, keysyms.table[mid].name, name)) {
            .eq => return keysyms.table[mid].cp,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    if (name.len >= 5 and name.len <= 7 and name[0] == 'U') {
        const v = std.fmt.parseInt(u32, name[1..], 16) catch return null;
        return printable(v);
    }
    if (name.len > 2 and name[0] == '0' and (name[1] == 'x' or name[1] == 'X')) {
        const v = std.fmt.parseInt(u32, name[2..], 16) catch return null;
        if (v >= 0x1000000) return printable(v - 0x1000000);
        if (v < 0x100) return printable(v);
    }
    return null;
}

fn printable(v: u32) ?u21 {
    if (v < 0x20 or (v >= 0x7f and v < 0xa0) or v > 0x10ffff) return null;
    if (v >= 0xd800 and v < 0xe000) return null;
    return @intCast(v);
}

fn validSym(name: []const u8) bool {
    if (name.len == 0 or name.len > 40) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

pub const Level = struct { sym: []const u8 = "", cp: u21 = 0 };

/// A key and the level it is pressed at: 0 plain, 1 Shift, 2 the third
/// level (right Alt), 3 both.
pub const Stroke = struct { code: u8, level: u2 };

/// The US layout as XKB symbols: what headdesk has without any files.
const us_symbols =
    \\xkb_symbols "basic" {
    \\name[Group1] = "English (US)";
    \\key <TLDE> { [ grave, asciitilde ] };
    \\key <AE01> { [ 1, exclam ] };
    \\key <AE02> { [ 2, at ] };
    \\key <AE03> { [ 3, numbersign ] };
    \\key <AE04> { [ 4, dollar ] };
    \\key <AE05> { [ 5, percent ] };
    \\key <AE06> { [ 6, asciicircum ] };
    \\key <AE07> { [ 7, ampersand ] };
    \\key <AE08> { [ 8, asterisk ] };
    \\key <AE09> { [ 9, parenleft ] };
    \\key <AE10> { [ 0, parenright ] };
    \\key <AE11> { [ minus, underscore ] };
    \\key <AE12> { [ equal, plus ] };
    \\key <AD01> { [ q, Q ] };
    \\key <AD02> { [ w, W ] };
    \\key <AD03> { [ e, E ] };
    \\key <AD04> { [ r, R ] };
    \\key <AD05> { [ t, T ] };
    \\key <AD06> { [ y, Y ] };
    \\key <AD07> { [ u, U ] };
    \\key <AD08> { [ i, I ] };
    \\key <AD09> { [ o, O ] };
    \\key <AD10> { [ p, P ] };
    \\key <AD11> { [ bracketleft, braceleft ] };
    \\key <AD12> { [ bracketright, braceright ] };
    \\key <AC01> { [ a, A ] };
    \\key <AC02> { [ s, S ] };
    \\key <AC03> { [ d, D ] };
    \\key <AC04> { [ f, F ] };
    \\key <AC05> { [ g, G ] };
    \\key <AC06> { [ h, H ] };
    \\key <AC07> { [ j, J ] };
    \\key <AC08> { [ k, K ] };
    \\key <AC09> { [ l, L ] };
    \\key <AC10> { [ semicolon, colon ] };
    \\key <AC11> { [ apostrophe, quotedbl ] };
    \\key <BKSL> { [ backslash, bar ] };
    \\key <AB01> { [ z, Z ] };
    \\key <AB02> { [ x, X ] };
    \\key <AB03> { [ c, C ] };
    \\key <AB04> { [ v, V ] };
    \\key <AB05> { [ b, B ] };
    \\key <AB06> { [ n, N ] };
    \\key <AB07> { [ m, M ] };
    \\key <AB08> { [ comma, less ] };
    \\key <AB09> { [ period, greater ] };
    \\key <AB10> { [ slash, question ] };
    \\replace key <LSGT> { [ ] };
    \\};
;

const Memory = struct {
    text: []const u8,

    fn source(m: *const Memory) xkb.Source {
        return .{ .ctx = m, .read = read };
    }

    fn read(ctx: *const anyopaque, gpa: Allocator, name: []const u8) ?[]const u8 {
        _ = gpa;
        const m: *const Memory = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, name, "us")) m.text else null;
    }
};

pub const Keyboard = struct {
    arena: std.heap.ArenaAllocator,
    /// As asked for: "us", "de(nodeadkeys)".
    name: []const u8,
    /// As the layout calls itself.
    title: []const u8,
    chars: [xkb.block.len][4]Level,
    /// Whether the layout has a third and fourth level (on right Alt).
    level3: bool,
    /// The character each spare key holds (0: none), and when it was last used.
    slots: [spare.len]u21 = @splat(0),
    used: [spare.len]u64 = @splat(0),
    clock: u64 = 0,

    /// The built-in US layout.
    pub fn us(gpa: Allocator) !Keyboard {
        const mem: Memory = .{ .text = us_symbols };
        var l = xkb.load(gpa, mem.source(), "us") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        return fromLayout(&l, "us");
    }

    /// Layout `spec` ("de", "de(nodeadkeys)"): "us" is built in, others
    /// are read from `root`/symbols.
    pub fn load(gpa: Allocator, root: []const u8, spec: []const u8) (xkb.Error)!Keyboard {
        if (std.mem.eql(u8, spec, "us")) return us(gpa);
        const dir: xkb.Dir = .{ .root = root };
        var l = try xkb.load(gpa, dir.source(), spec);
        return fromLayout(&l, spec);
    }

    fn fromLayout(l: *xkb.Layout, spec: []const u8) !Keyboard {
        var kb: Keyboard = .{ .arena = l.arena, .name = "", .title = l.title, .chars = undefined, .level3 = false };
        errdefer kb.arena.deinit();
        kb.name = try kb.arena.allocator().dupe(u8, spec);
        for (l.keys, 0..) |levels, i| {
            for (levels, 0..) |sym, j| {
                const s = if (validSym(sym)) sym else "";
                kb.chars[i][j] = .{ .sym = s, .cp = codepoint(s) orelse 0 };
                if (j >= 2 and s.len > 0) kb.level3 = true;
            }
        }
        return kb;
    }

    pub fn deinit(kb: *Keyboard) void {
        kb.arena.deinit();
    }

    fn levelCount(kb: *const Keyboard, i: usize) usize {
        var n: usize = 0;
        for (kb.chars[i], 0..) |l, j| {
            if (l.sym.len > 0) n = j + 1;
        }
        return n;
    }

    /// The key of the layout that types `cp`: the lowest level, then the
    /// first key in `xkb.block` order.
    pub fn onLayout(kb: *const Keyboard, cp: u21) ?Stroke {
        if (cp == 0) return null;
        for (0..4) |level| {
            if (level >= 2 and !kb.level3) break;
            for (kb.chars, 0..) |ls, i| {
                if (ls[level].cp == cp) return .{ .code = xkb.block[i].code, .level = @intCast(level) };
            }
        }
        return null;
    }

    pub fn slotOf(kb: *const Keyboard, cp: u21) ?usize {
        for (kb.slots, 0..) |s, i| {
            if (s == cp) return i;
        }
        return null;
    }

    fn touch(kb: *Keyboard, i: usize) void {
        kb.clock += 1;
        kb.used[i] = kb.clock;
    }

    /// A spare key to put a new character on: an empty one, else the one
    /// unused longest; never one in `locked`.
    fn pickSlot(kb: *const Keyboard, locked: []const bool) ?usize {
        var best: ?usize = null;
        for (kb.slots, 0..) |s, i| {
            if (locked[i]) continue;
            if (s == 0) return i;
            if (best == null or kb.used[i] < kb.used[best.?]) best = i;
        }
        return best;
    }

    /// The spare key that holds `cp`, given to it if needed. `changed`
    /// says whether the keymap is different now.
    pub fn spareFor(kb: *Keyboard, cp: u21, changed: *bool) u8 {
        const no_locks: [spare.len]bool = @splat(false);
        const i = kb.slotOf(cp) orelse blk: {
            const i = kb.pickSlot(&no_locks).?;
            kb.slots[i] = cp;
            changed.* = true;
            break :blk i;
        };
        kb.touch(i);
        return spare[i];
    }

    /// The keymap as XKB text, with a closing zero, as wl_keyboard.keymap
    /// wants.
    pub fn text(kb: *const Keyboard, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "xkb_keymap {\nxkb_keycodes \"headdesk\" {\nminimum = 8;\nmaximum = 255;\n");
        for (fixed) |k| try out.print(gpa, "<E{d:0>3}> = {d};\n", .{ k.code, @as(u32, k.code) + 8 });
        for (xkb.block, 0..) |k, i| {
            if (kb.levelCount(i) > 0) try out.print(gpa, "<E{d:0>3}> = {d};\n", .{ k.code, @as(u32, k.code) + 8 });
        }
        for (spare) |code| try out.print(gpa, "<E{d:0>3}> = {d};\n", .{ code, @as(u32, code) + 8 });
        try out.appendSlice(gpa,
            \\};
            \\xkb_types "headdesk" {
            \\type "ONE_LEVEL" { modifiers = none; level_name[Level1] = "Any"; };
            \\type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; level_name[Level1] = "Base"; level_name[Level2] = "Shift"; };
            \\type "ALPHABETIC" { modifiers = Shift+Lock; map[Shift] = Level2; map[Lock] = Level2; level_name[Level1] = "Base"; level_name[Level2] = "Caps"; };
            \\type "FOUR_LEVEL" { modifiers = Shift+Mod5; map[Shift] = Level2; map[Mod5] = Level3; map[Shift+Mod5] = Level4; level_name[Level1] = "Base"; level_name[Level2] = "Shift"; level_name[Level3] = "AltGr"; level_name[Level4] = "Shift AltGr"; };
            \\type "FOUR_LEVEL_ALPHABETIC" { modifiers = Shift+Lock+Mod5; map[Shift] = Level2; map[Lock] = Level2; map[Mod5] = Level3; map[Shift+Mod5] = Level4; map[Lock+Mod5] = Level4; map[Shift+Lock+Mod5] = Level3; level_name[Level1] = "Base"; level_name[Level2] = "Shift"; level_name[Level3] = "AltGr"; level_name[Level4] = "Shift AltGr"; };
            \\};
            \\xkb_compatibility "headdesk" {
            \\interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); };
            \\};
            \\xkb_symbols "headdesk" {
            \\
        );
        try out.appendSlice(gpa, "name[Group1] = \"");
        for (kb.title) |c| {
            if (c != '"' and c != '\\' and c >= 0x20) try out.append(gpa, c);
        }
        try out.appendSlice(gpa, "\";\n");
        for (fixed) |k| {
            const lo = if (k.code == right_alt and kb.level3) "ISO_Level3_Shift" else k.lo;
            if (k.hi.len == 0) {
                try out.print(gpa, "key <E{d:0>3}> {{ type = \"ONE_LEVEL\", symbols[Group1] = [ {s} ] }};\n", .{ k.code, lo });
            } else try out.print(gpa, "key <E{d:0>3}> {{ type = \"TWO_LEVEL\", symbols[Group1] = [ {s}, {s} ] }};\n", .{ k.code, lo, k.hi });
        }
        for (xkb.block, 0..) |k, i| {
            const n = kb.levelCount(i);
            if (n == 0) continue;
            const ls = kb.chars[i];
            const alpha = ls[0].sym.len > 0 and ls[1].sym.len > 0 and !std.mem.eql(u8, ls[0].sym, ls[1].sym) and std.ascii.eqlIgnoreCase(ls[0].sym, ls[1].sym);
            const kind = switch (n) {
                1 => "ONE_LEVEL",
                2 => if (alpha) "ALPHABETIC" else "TWO_LEVEL",
                else => if (alpha) "FOUR_LEVEL_ALPHABETIC" else "FOUR_LEVEL",
            };
            const count: usize = if (n > 2) 4 else n;
            try out.print(gpa, "key <E{d:0>3}> {{ type = \"{s}\", symbols[Group1] = [ ", .{ k.code, kind });
            for (ls[0..count], 0..) |l, j| {
                if (j > 0) try out.appendSlice(gpa, ", ");
                try out.appendSlice(gpa, if (l.sym.len > 0) l.sym else "NoSymbol");
            }
            try out.appendSlice(gpa, " ] };\n");
        }
        for (spare, kb.slots) |code, cp| {
            if (cp == 0) continue;
            try out.print(gpa, "key <E{d:0>3}> {{ type = \"ONE_LEVEL\", symbols[Group1] = [ U{X:0>4} ] }};\n", .{ code, @as(u32, cp) });
        }
        try out.appendSlice(gpa,
            \\modifier_map Shift { <E042>, <E054> };
            \\modifier_map Lock { <E058> };
            \\modifier_map Control { <E029>, <E097> };
            \\modifier_map Mod4 { <E125> };
            \\
        );
        if (kb.level3) {
            try out.appendSlice(gpa, "modifier_map Mod1 { <E056> };\nmodifier_map Mod5 { <E100> };\n");
        } else try out.appendSlice(gpa, "modifier_map Mod1 { <E056>, <E100> };\n");
        try out.appendSlice(gpa, "};\n};\n");
        try out.append(gpa, 0);
        return out.toOwnedSlice(gpa);
    }

    pub const Bad = union(enum) { not_utf8: usize, unprintable: u21 };

    /// Types `text`: calls `sink.stroke(code, level)` per key and
    /// `sink.keymap()` before keys whose spare key was given a new
    /// character. The layout's own keys first; spare keys for the rest, in
    /// parts of at most `spare.len` new characters. Nothing is typed if
    /// the text is not UTF-8 or holds a control character other than a
    /// line break or a tab.
    pub fn plan(kb: *Keyboard, gpa: Allocator, text_in: []const u8, sink: anytype) !?Bad {
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(gpa);
        var i: usize = 0;
        while (i < text_in.len) {
            const n = std.unicode.utf8ByteSequenceLength(text_in[i]) catch return .{ .not_utf8 = i };
            if (i + n > text_in.len) return .{ .not_utf8 = i };
            const cp = std.unicode.utf8Decode(text_in[i .. i + n]) catch return .{ .not_utf8 = i };
            i += n;
            if (cp == '\r') {
                // \r\n is one line break
                if (i < text_in.len and text_in[i] == '\n') continue;
                try cps.append(gpa, '\n');
                continue;
            }
            if (cp != '\n' and cp != '\t' and printable(cp) == null) return .{ .unprintable = cp };
            try cps.append(gpa, cp);
        }
        var pending: std.ArrayList(Stroke) = .empty;
        defer pending.deinit(gpa);
        var locked: [spare.len]bool = @splat(false);
        var dirty = false;
        for (cps.items) |cp| {
            if (cp == '\n' or cp == '\t') {
                try pending.append(gpa, .{ .code = if (cp == '\n') 28 else 15, .level = 0 });
            } else if (kb.onLayout(cp)) |st| {
                try pending.append(gpa, st);
            } else if (kb.slotOf(cp)) |s| {
                locked[s] = true;
                kb.touch(s);
                try pending.append(gpa, .{ .code = spare[s], .level = 0 });
            } else {
                const s = kb.pickSlot(&locked) orelse blk: {
                    // every spare key is taken in this part: send it
                    if (dirty) sink.keymap();
                    dirty = false;
                    for (pending.items) |st| sink.stroke(st.code, st.level);
                    pending.clearRetainingCapacity();
                    locked = @splat(false);
                    break :blk kb.pickSlot(&locked).?;
                };
                kb.slots[s] = cp;
                dirty = true;
                locked[s] = true;
                kb.touch(s);
                try pending.append(gpa, .{ .code = spare[s], .level = 0 });
            }
        }
        if (dirty) sink.keymap();
        for (pending.items) |st| sink.stroke(st.code, st.level);
        return null;
    }
};

/// A key with its modifiers.
pub const Combo = struct {
    mods: u32 = 0,
    mod_codes: [4]u8 = undefined,
    mod_count: usize = 0,
    code: u8 = 0,
    /// A character the layout does not have: it goes on a spare key
    /// first, and that key is `code`.
    spare_cp: u21 = 0,

    fn addMod(c: *Combo, mask: u32, code: u8) bool {
        if (c.mods & mask != 0) return true;
        if (c.mod_count == c.mod_codes.len) return false;
        c.mod_codes[c.mod_count] = code;
        c.mod_count += 1;
        c.mods |= mask;
        return true;
    }
};

/// "ctrl+shift+t", "Return", "alt+f4", "ctrl+z", "ä", "adiaeresis". A key
/// that types no character is found by its name; a character, or a keysym
/// name, is the key that types it on this layout, with Shift or right Alt
/// as its level needs. ASCII letters are keys whatever their case.
pub fn parseCombo(kb: *const Keyboard, spec: []const u8) ?Combo {
    var combo: Combo = .{};
    // "ctrl++" and a lone "+": the key is plus
    var mod_part: []const u8 = "";
    var name: []const u8 = spec;
    if (std.mem.eql(u8, spec, "+")) {
        name = "+";
    } else if (std.mem.endsWith(u8, spec, "++")) {
        name = "+";
        mod_part = spec[0 .. spec.len - 2];
    } else if (std.mem.findScalarLast(u8, spec, '+')) |plus| {
        name = spec[plus + 1 ..];
        mod_part = spec[0..plus];
    }
    if (name.len == 0) return null;
    if (mod_part.len > 0) {
        var it = std.mem.splitScalar(u8, mod_part, '+');
        while (it.next()) |part| {
            var buf: [16]u8 = undefined;
            if (part.len == 0 or part.len > buf.len) return null;
            const lower = std.ascii.lowerString(&buf, part);
            const m = for (modifiers) |m| {
                if (std.mem.eql(u8, m.name, lower)) break m;
            } else return null;
            if (m.mask == Mods.level3 and !kb.level3) return null;
            if (!combo.addMod(m.mask, m.code)) return null;
        }
    }
    if (fixedByName(name)) |k| {
        combo.code = k.code;
        return combo;
    }
    var cp: u21 = 0;
    const view = std.unicode.Utf8View.init(name) catch return null;
    var chars = view.iterator();
    const first = chars.nextCodepoint();
    if (first != null and chars.nextCodepoint() == null) {
        cp = first.?;
        if (cp >= 'A' and cp <= 'Z') cp += 32;
    } else {
        cp = codepoint(name) orelse return null;
    }
    if (printable(cp) == null) return null;
    if (kb.onLayout(cp)) |st| {
        combo.code = st.code;
        if (st.level & 1 != 0 and !combo.addMod(Mods.shift, left_shift)) return null;
        if (st.level & 2 != 0 and !combo.addMod(Mods.level3, right_alt)) return null;
        return combo;
    }
    combo.spare_cp = cp;
    return combo;
}

/// What key `code` types with modifiers `mods`, read from keymap text as
/// `Keyboard.text` writes it (the test client's way to see characters).
pub fn decode(keymap: []const u8, code: u32, mods: u32) ?u21 {
    var head: [16]u8 = undefined;
    const want = std.fmt.bufPrint(&head, "key <E{d:0>3}> ", .{code}) catch return null;
    var lines = std.mem.splitScalar(u8, keymap, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, want)) continue;
        const t0 = (std.mem.find(u8, line, "type = \"") orelse return null) + 8;
        const kind = line[t0 .. std.mem.findScalarPos(u8, line, t0, '"') orelse return null];
        const s0 = (std.mem.findPos(u8, line, t0, "= [") orelse return null) + 3;
        const s1 = std.mem.findScalarPos(u8, line, s0, ']') orelse return null;
        var syms: [4][]const u8 = @splat("");
        var n: usize = 0;
        var parts = std.mem.splitScalar(u8, line[s0..s1], ',');
        while (parts.next()) |p| {
            if (n == syms.len) break;
            syms[n] = std.mem.trim(u8, p, " ");
            n += 1;
        }
        const shift = mods & Mods.shift != 0;
        const caps = mods & Mods.lock != 0;
        const l3 = mods & Mods.level3 != 0;
        const level: usize = if (std.mem.eql(u8, kind, "ONE_LEVEL"))
            0
        else if (std.mem.eql(u8, kind, "TWO_LEVEL"))
            @intFromBool(shift)
        else if (std.mem.eql(u8, kind, "ALPHABETIC"))
            @intFromBool(shift != caps)
        else if (std.mem.eql(u8, kind, "FOUR_LEVEL_ALPHABETIC") and !l3)
            @intFromBool(shift != caps)
        else
            @as(usize, @intFromBool(shift)) + @as(usize, if (l3) 2 else 0);
        if (level >= n) return null;
        return codepoint(syms[level]);
    }
    return null;
}

const testing = std.testing;

/// Records what `plan` does, and what each key types by the keymap last sent.
const Recorder = struct {
    kb: *Keyboard,
    map: []u8,
    typed: std.ArrayList(u8) = .empty,
    keymaps: u32 = 0,
    strokes: std.ArrayList(Stroke) = .empty,

    fn deinit(r: *Recorder) void {
        testing.allocator.free(r.map);
        r.typed.deinit(testing.allocator);
        r.strokes.deinit(testing.allocator);
    }

    pub fn keymap(r: *Recorder) void {
        testing.allocator.free(r.map);
        r.map = r.kb.text(testing.allocator) catch unreachable;
        r.keymaps += 1;
    }

    pub fn stroke(r: *Recorder, code: u8, level: u2) void {
        r.strokes.append(testing.allocator, .{ .code = code, .level = level }) catch unreachable;
        if (code == 28) return r.typed.append(testing.allocator, '\n') catch unreachable;
        if (code == 15) return r.typed.append(testing.allocator, '\t') catch unreachable;
        const mods: u32 = (if (level & 1 != 0) Mods.shift else 0) | (if (level & 2 != 0) Mods.level3 else 0);
        const cp = decode(r.map, code, mods) orelse '?';
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        r.typed.appendSlice(testing.allocator, buf[0..n]) catch unreachable;
    }
};

fn typeAndRead(kb: *Keyboard, text_in: []const u8) !Recorder {
    var r: Recorder = .{ .kb = kb, .map = try kb.text(testing.allocator) };
    errdefer r.deinit();
    try testing.expectEqual(@as(?Keyboard.Bad, null), try kb.plan(testing.allocator, text_in, &r));
    return r;
}

test "keys are found by name, by character and by keysym name" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    try testing.expectEqual(@as(u8, 28), fixedByName("Return").?.code);
    try testing.expectEqual(@as(u8, 1), fixedByName("esc").?.code);
    try testing.expectEqual(@as(?Fixed, null), fixedByName("nosuchkey"));
    try testing.expectEqual(Stroke{ .code = 30, .level = 1 }, kb.onLayout('A').?);
    try testing.expectEqual(Stroke{ .code = 53, .level = 1 }, kb.onLayout('?').?);
    try testing.expectEqual(Stroke{ .code = 57, .level = 0 }, kb.onLayout(' ').?);
    try testing.expectEqual(@as(?Stroke, null), kb.onLayout(0xe9));
    try testing.expectEqual(@as(?u21, 0xe4), codepoint("adiaeresis"));
    try testing.expectEqual(@as(?u21, 0x20ac), codepoint("EuroSign"));
    try testing.expectEqual(@as(?u21, 0x1f600), codepoint("U1F600"));
    try testing.expectEqual(@as(?u21, null), codepoint("dead_acute"));
    try testing.expectEqual(@as(?u21, ','), codepoint("comma"));
}

test "combinations name their modifiers" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    const c = parseCombo(&kb, "ctrl+shift+t").?;
    try testing.expectEqual(Mods.ctrl | Mods.shift, c.mods);
    try testing.expectEqual(@as(usize, 2), c.mod_count);
    try testing.expectEqual(@as(u8, 20), c.code);
    try testing.expectEqual(@as(u8, 62), parseCombo(&kb, "alt+F4").?.code);
    // a character that needs Shift brings it along; a letter is a key whatever its case
    const q = parseCombo(&kb, "?").?;
    try testing.expectEqual(Mods.shift, q.mods);
    try testing.expectEqual(@as(u32, 0), parseCombo(&kb, "A").?.mods);
    try testing.expectEqual(@as(u8, 26), parseCombo(&kb, "bracketleft").?.code);
    try testing.expectEqual(@as(u8, 57), parseCombo(&kb, "space").?.code);
    try testing.expectEqual(@as(u8, 13), parseCombo(&kb, "ctrl++").?.code);
    // not on the layout: a spare key
    try testing.expectEqual(@as(u21, 0xe9), parseCombo(&kb, "ctrl+é").?.spare_cp);
    try testing.expectEqual(@as(?Combo, null), parseCombo(&kb, "hyper+x"));
    try testing.expectEqual(@as(?Combo, null), parseCombo(&kb, "altgr+x"));
    try testing.expectEqual(@as(?Combo, null), parseCombo(&kb, ""));
    try testing.expectEqual(@as(?Combo, null), parseCombo(&kb, "nosuchkey"));
}

test "the layout text names every key once and ends with a zero" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    var changed = false;
    _ = kb.spareFor(0xe9, &changed);
    try testing.expect(changed);
    const t = try kb.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(u8, 0), t[t.len - 1]);
    try testing.expect(std.mem.find(u8, t, "<E030> = 38;") != null);
    try testing.expect(std.mem.find(u8, t, "key <E030> { type = \"ALPHABETIC\", symbols[Group1] = [ a, A ] };") != null);
    try testing.expect(std.mem.find(u8, t, "key <E028> { type = \"ONE_LEVEL\", symbols[Group1] = [ Return ] };") != null);
    try testing.expect(std.mem.find(u8, t, "key <E183> { type = \"ONE_LEVEL\", symbols[Group1] = [ U00E9 ] };") != null);
    try testing.expect(std.mem.find(u8, t, "<E086>") == null);
    try testing.expect(std.mem.find(u8, t, "modifier_map Mod1 { <E056>, <E100> };") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, t, "<E057> ="));
    var codes: std.ArrayList(u8) = .empty;
    defer codes.deinit(testing.allocator);
    for (fixed) |k| try codes.append(testing.allocator, k.code);
    for (xkb.block) |k| try codes.append(testing.allocator, k.code);
    for (spare) |k| try codes.append(testing.allocator, k);
    for (codes.items, 0..) |a, i| {
        for (codes.items[i + 1 ..]) |b| try testing.expect(a != b);
        try testing.expect(a <= 247);
    }
}

test "text is typed on the layout's keys, and on spare keys for the rest" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    var r = try typeAndRead(&kb, "Hi! ~\tx\r\n");
    defer r.deinit();
    try testing.expectEqualStrings("Hi! ~\tx\n", r.typed.items);
    try testing.expectEqual(@as(u32, 0), r.keymaps);
    try testing.expectEqual(Stroke{ .code = 35, .level = 1 }, r.strokes.items[0]);

    var u = try typeAndRead(&kb, "Grüße ✓ 😀 Привет ü");
    defer u.deinit();
    try testing.expectEqualStrings("Grüße ✓ 😀 Привет ü", u.typed.items);
    try testing.expectEqual(@as(u32, 1), u.keymaps);
    // already on spare keys: no new keymap
    var again = try typeAndRead(&kb, "üß");
    defer again.deinit();
    try testing.expectEqual(@as(u32, 0), again.keymaps);
}

test "more new characters than spare keys go in parts, a keymap before each" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    // 80 different Greek and Cyrillic letters, and the first again
    var cp: u21 = 0x3b1;
    while (cp < 0x3b1 + 40) : (cp += 1) {
        var b: [4]u8 = undefined;
        try text_buf.appendSlice(testing.allocator, b[0..try std.unicode.utf8Encode(cp, &b)]);
        try text_buf.appendSlice(testing.allocator, b[0..try std.unicode.utf8Encode(cp + 0x80, &b)]);
    }
    try text_buf.appendSlice(testing.allocator, "α");
    var r = try typeAndRead(&kb, text_buf.items);
    defer r.deinit();
    try testing.expectEqualStrings(text_buf.items, r.typed.items);
    try testing.expectEqual(@as(u32, 3), r.keymaps);
}

test "text that is not UTF-8 or holds control characters types nothing" {
    var kb = try Keyboard.us(testing.allocator);
    defer kb.deinit();
    var r: Recorder = .{ .kb = &kb, .map = try kb.text(testing.allocator) };
    defer r.deinit();
    try testing.expectEqual(Keyboard.Bad{ .not_utf8 = 2 }, (try kb.plan(testing.allocator, "ab\xffc", &r)).?);
    try testing.expectEqual(Keyboard.Bad{ .unprintable = 7 }, (try kb.plan(testing.allocator, "a\x07", &r)).?);
    try testing.expectEqual(@as(usize, 0), r.strokes.items.len);
}

test "a layout read from files: its own keys, the third level on right Alt" {
    const de =
        \\default xkb_symbols "basic" {
        \\  name[Group1]="German";
        \\  key <AD06> {[ z, Z, leftarrow, yen ]};
        \\  key <AB01> {[ y, Y, guillemotright, U203A ]};
        \\  key <AD01> {[ q, Q, at, Greek_OMEGA ]};
        \\  key <AC11> {[ adiaeresis, Adiaeresis, dead_circumflex, dead_caron ]};
        \\  key <AE12> {[ dead_acute, dead_grave ]};
        \\  key <AE03> {[ 3, section, threesuperior, sterling ]};
        \\  key <AD03> {[ e, E, EuroSign, EuroSign ]};
        \\};
    ;
    const mem: Memory = .{ .text = de };
    var l = try xkb.load(testing.allocator, mem.source(), "us");
    var kb = try Keyboard.fromLayout(&l, "de");
    defer kb.deinit();
    try testing.expect(kb.level3);
    try testing.expectEqualStrings("German", kb.title);
    // ctrl+z is the key US calls Y
    try testing.expectEqual(@as(u8, 21), parseCombo(&kb, "ctrl+z").?.code);
    const at = parseCombo(&kb, "@").?;
    try testing.expectEqual(@as(u8, 16), at.code);
    try testing.expectEqual(Mods.level3, at.mods);
    try testing.expectEqual(@as(u8, 40), parseCombo(&kb, "adiaeresis").?.code);
    const t = try kb.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expect(std.mem.find(u8, t, "key <E040> { type = \"FOUR_LEVEL_ALPHABETIC\", symbols[Group1] = [ adiaeresis, Adiaeresis, dead_circumflex, dead_caron ] };") != null);
    try testing.expect(std.mem.find(u8, t, "[ ISO_Level3_Shift ]") != null);
    try testing.expect(std.mem.find(u8, t, "modifier_map Mod5 { <E100> };") != null);
    var r = try typeAndRead(&kb, "zy@Ä€£´");
    defer r.deinit();
    try testing.expectEqualStrings("zy@Ä€£´", r.typed.items);
    // only the acute accent needed a spare key: the dead key types nothing
    try testing.expectEqual(@as(u32, 1), r.keymaps);
    try testing.expectEqual(Stroke{ .code = 18, .level = 2 }, r.strokes.items[3 + 1]);
}
