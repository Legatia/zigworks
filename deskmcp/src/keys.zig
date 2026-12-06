//! Chords as headdesk and headsight take them (`ctrl+s`, `Return`,
//! `cmd+q`), read only to tell which are guarded. The key itself is passed
//! on as written: the desktop knows its key names.
const std = @import("std");

pub const ctrl: u8 = 1;
pub const shift: u8 = 2;
pub const alt: u8 = 4;
/// Super on Linux, Command on a Mac.
pub const super: u8 = 8;

pub const Chord = struct {
    mods: u8,
    /// The key, lower-case, with common other names made one.
    key_buf: [24]u8 = undefined,
    key_len: usize = 0,

    pub fn key(c: *const Chord) []const u8 {
        return c.key_buf[0..c.key_len];
    }

    pub fn eql(c: *const Chord, o: *const Chord) bool {
        return c.mods == o.mods and std.mem.eql(u8, c.key(), o.key());
    }
};

pub const Error = error{ Empty, UnknownModifier, TooLong };

/// `ctrl+alt+Delete` and the like. The last part is the key; every part
/// before it a modifier.
pub fn parse(text: []const u8) Error!Chord {
    if (text.len == 0) return error.Empty;
    var c: Chord = .{ .mods = 0 };
    // "ctrl++" and "+": the key is plus
    var mods_part: []const u8 = "";
    var last: []const u8 = text;
    if (std.mem.eql(u8, text, "+")) {
        last = "plus";
    } else if (std.mem.endsWith(u8, text, "++")) {
        mods_part = text[0 .. text.len - 2];
        last = "plus";
    } else if (std.mem.lastIndexOfScalar(u8, text, '+')) |p| {
        mods_part = text[0..p];
        last = text[p + 1 ..];
    }
    if (mods_part.len > 0) {
        var it = std.mem.splitScalar(u8, mods_part, '+');
        while (it.next()) |part| try modifier(&c, part);
    }
    if (last.len == 0) return error.Empty;
    if (last.len > c.key_buf.len) return error.TooLong;
    var lower: [24]u8 = undefined;
    const l = std.ascii.lowerString(&lower, last);
    const name: []const u8 = for (aliases) |al| {
        if (std.mem.eql(u8, l, al[0])) break al[1];
    } else l;
    @memcpy(c.key_buf[0..name.len], name);
    c.key_len = name.len;
    return c;
}

const aliases = [_][2][]const u8{
    .{ "del", "delete" },    .{ "esc", "escape" },      .{ "enter", "return" },  .{ "kp_enter", "return" },
    .{ "print", "sysrq" },   .{ "prtsc", "sysrq" },     .{ "printscreen", "sysrq" }, .{ "back", "backspace" },
    .{ "poweroff", "power" }, .{ "xf86poweroff", "power" }, .{ "suspend", "sleep" }, .{ "xf86sleep", "sleep" },
};

fn modifier(c: *Chord, part: []const u8) Error!void {
    var buf: [16]u8 = undefined;
    if (part.len == 0 or part.len > buf.len) return error.UnknownModifier;
    const l = std.ascii.lowerString(&buf, part);
    const names = [_]struct { n: []const u8, m: u8 }{
        .{ .n = "ctrl", .m = ctrl },   .{ .n = "control", .m = ctrl }, .{ .n = "shift", .m = shift },
        .{ .n = "alt", .m = alt },     .{ .n = "option", .m = alt },   .{ .n = "opt", .m = alt },
        .{ .n = "super", .m = super }, .{ .n = "meta", .m = super },   .{ .n = "cmd", .m = super },
        .{ .n = "command", .m = super }, .{ .n = "win", .m = super },  .{ .n = "logo", .m = super },
    };
    for (names) |x| if (std.mem.eql(u8, l, x.n)) {
        c.mods |= x.m;
        return;
    };
    return error.UnknownModifier;
}

/// Why a chord is guarded, or null. A chord is guarded when it holds one
/// of these, so an extra modifier does not get around it.
pub fn guarded(c: *const Chord) ?[]const u8 {
    const k = c.key();
    const m = c.mods;
    if (m & ctrl != 0 and m & alt != 0 and (eql(k, "delete") or eql(k, "backspace")))
        return "Ctrl+Alt with Delete or Backspace restarts a machine or ends a session";
    if (m & ctrl != 0 and m & alt != 0 and k.len >= 2 and k.len <= 3 and k[0] == 'f' and std.ascii.isDigit(k[1]))
        return "Ctrl+Alt with a function key switches to another console";
    if (m & alt != 0 and eql(k, "sysrq"))
        return "Alt with Print Screen is SysRq, which the kernel acts on";
    if (eql(k, "power") or eql(k, "sleep"))
        return "it presses the power or sleep key";
    if (m & super != 0 and m & alt != 0 and eql(k, "escape"))
        return "Cmd+Option+Esc opens Force Quit on a Mac";
    if (m & super != 0 and m & ctrl != 0 and eql(k, "q"))
        return "Ctrl+Cmd+Q locks a Mac's screen";
    if (m & super != 0 and m & shift != 0 and eql(k, "q"))
        return "Cmd+Shift+Q logs out of a Mac";
    return null;
}

/// Why `c` is refused: guarded, and not exactly one of `allow`.
pub fn refused(c: *const Chord, allow: []const Chord) ?[]const u8 {
    const why = guarded(c) orelse return null;
    for (allow) |*x| if (x.eql(c)) return null;
    return why;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const testing = std.testing;

test "a_chord_is_its_modifiers_and_one_key" {
    const c = try parse("Ctrl+Shift+T");
    try testing.expectEqual(ctrl | shift, c.mods);
    try testing.expectEqualStrings("t", c.key());
    try testing.expectEqualStrings("return", (try parse("Return")).key());
    try testing.expectEqualStrings("return", (try parse("enter")).key());
    try testing.expectEqualStrings("plus", (try parse("ctrl++")).key());
    try testing.expectEqual(ctrl, (try parse("ctrl++")).mods);
    try testing.expectEqual(super, (try parse("cmd+q")).mods);
    try testing.expectError(error.UnknownModifier, parse("hyper+x"));
    try testing.expectError(error.Empty, parse(""));
    try testing.expectError(error.Empty, parse("ctrl+"));
}

test "guarded_chords_are_found_with_extra_keys_too" {
    for ([_][]const u8{ "ctrl+alt+delete", "ctrl+alt+shift+Del", "ctrl+alt+F2", "alt+sysrq", "alt+Print", "power", "XF86PowerOff", "cmd+alt+esc", "ctrl+cmd+q", "cmd+shift+q" }) |s| {
        const c = try parse(s);
        if (guarded(&c) == null) {
            std.debug.print("{s} was not guarded\n", .{s});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "ctrl+s", "alt+F4", "Return", "cmd+q", "ctrl+alt+t", "F5" }) |s| try testing.expect(guarded(&(try parse(s))) == null);
}

test "a_listed_chord_is_allowed_exactly_as_written" {
    const allow = [_]Chord{try parse("ctrl+alt+delete")};
    try testing.expect(refused(&(try parse("Ctrl+Alt+Del")), &allow) == null);
    try testing.expect(refused(&(try parse("ctrl+alt+shift+delete")), &allow) != null);
    try testing.expect(refused(&(try parse("ctrl+alt+backspace")), &allow) != null);
}
