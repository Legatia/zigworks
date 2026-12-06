//! The machine file: which machines there are, how each is seen and
//! reached, and what may be done on it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const keys = @import("keys.zig");
const layouts = @import("layouts.zig");

pub const default_max_type = 200;
pub const most_max_type = 2000;
pub const default_actions_per_minute = 60;
pub const most_actions_per_minute = 600;
pub const default_screen_timeout_s = 10;
pub const most_screen_timeout_s = 60;
pub const bauds = [_]u32{ 9600, 19200, 38400, 57600, 115200 };
pub const default_frame_max_age_s = 60;
pub const most_frame_max_age_s = 600;
/// In tenths of a percent of a frame's pixels.
pub const default_frame_change_max = 5;
pub const default_after_ms = 500;
pub const most_after_ms = 5000;

pub const Machine = struct {
    name: []const u8,
    /// The serial device the CH9329 is on. Empty: none.
    port: []const u8 = "",
    baud: u32 = 9600,
    /// The command that writes one frame to its standard output, in words.
    screen: []const []const u8 = &.{},
    screen_timeout_s: u32 = default_screen_timeout_s,
    /// Whether typing and clicking are allowed. Otherwise looking only.
    act: bool = false,
    max_type: u32 = default_max_type,
    actions_per_minute: u32 = default_actions_per_minute,
    /// Guarded chords the owner allows, exactly as listed.
    allow: []const keys.Chord = &.{},
    /// The keyboard layout the target is set to.
    layout: *const layouts.Layout = layouts.us,
    /// How old a frame an act names may be.
    frame_max_age_s: u32 = default_frame_max_age_s,
    /// How much of a fresh frame may differ from the one named, in tenths
    /// of a percent of its pixels.
    frame_change_max: u32 = default_frame_change_max,
    /// How long after an act the frame after it is taken.
    after_ms: u32 = default_after_ms,
};

pub const Config = struct {
    /// Whether the acting tools say that a person has to be asked.
    ask: bool = true,
    /// Where actions are written down. Empty: nowhere.
    log_path: []const u8 = "",
    /// Where every frame taken is kept, by its id. Empty: nowhere.
    frames_dir: []const u8 = "",
    machines: []Machine = &.{},

    pub fn machine(c: *const Config, name: []const u8) ?*const Machine {
        for (c.machines) |*m| if (std.mem.eql(u8, m.name, name)) return m;
        return null;
    }

    pub fn index(c: *const Config, m: *const Machine) usize {
        return (@intFromPtr(m) - @intFromPtr(c.machines.ptr)) / @sizeOf(Machine);
    }

    pub fn anyAct(c: *const Config) bool {
        for (c.machines) |m| if (m.act) return true;
        return false;
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, body, diag);
    if (c.log_path.len > 0 and !std.fs.path.isAbsolute(c.log_path))
        c.log_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.log_path });
    if (c.frames_dir.len > 0 and !std.fs.path.isAbsolute(c.frames_dir))
        c.frames_dir = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.frames_dir });
    return c;
}

pub fn parse(a: Allocator, body: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, body, &bad) catch return fail(diag, bad, "not a section or key = value");
    var cfg: Config = .{};
    var machines: std.ArrayList(Machine) = .empty;
    var first_line: std.ArrayList(usize) = .empty;
    // allow_keys is read once the machine's layout is known
    var allow_lines: std.ArrayList(struct { name: []const u8, line: usize, value: []const u8 }) = .empty;
    for (entries) |e| {
        if (eql(e.section, "kvmmcp") and e.name.len == 0) {
            if (eql(e.key, "ask")) {
                cfg.ask = yesNo(e.value) orelse return fail(diag, e.line, "ask is yes or no");
            } else if (eql(e.key, "log")) {
                if (e.value.len == 0) return fail(diag, e.line, "log is a file");
                cfg.log_path = e.value;
            } else if (eql(e.key, "frames")) {
                if (e.value.len == 0) return fail(diag, e.line, "frames is a folder");
                cfg.frames_dir = e.value;
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[kvmmcp] has no key called {s}", .{e.key}));
            continue;
        }
        if (!eql(e.section, "machine")) return fail(diag, e.line, "sections are [kvmmcp] and [machine NAME]");
        if (!word(e.name)) return fail(diag, e.line, "a machine is named in lower-case letters, digits and _: [machine desk]");
        const m = for (machines.items) |*x| {
            if (eql(x.name, e.name)) break x;
        } else blk: {
            try machines.append(a, .{ .name = e.name });
            try first_line.append(a, e.line);
            break :blk &machines.items[machines.items.len - 1];
        };
        if (eql(e.key, "port")) {
            if (e.value.len == 0 or e.value.len > 200) return fail(diag, e.line, "port is a serial device, such as /dev/ttyUSB0");
            m.port = e.value;
        } else if (eql(e.key, "baud")) {
            const n = std.fmt.parseInt(u32, e.value, 10) catch 0;
            if (std.mem.indexOfScalar(u32, &bauds, n) == null) return fail(diag, e.line, "baud is 9600 (the chip's own setting), 19200, 38400, 57600 or 115200");
            m.baud = n;
        } else if (eql(e.key, "screen")) {
            m.screen = splitWords(a, e.value) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return fail(diag, e.line, "screen is a command that writes one PNG or JPEG frame to its standard output; a \" that opens has to close"),
            };
        } else if (eql(e.key, "screen_timeout_s")) {
            m.screen_timeout_s = number(e.value, 1, most_screen_timeout_s) orelse return fail(diag, e.line, "screen_timeout_s is a number of seconds from 1 to 60");
        } else if (eql(e.key, "may")) {
            m.act = if (eql(e.value, "act")) true else if (eql(e.value, "look")) false else return fail(diag, e.line, "may is look (see the screen) or act (see it, type and click)");
        } else if (eql(e.key, "max_type")) {
            m.max_type = number(e.value, 1, most_max_type) orelse return fail(diag, e.line, "max_type is the most characters one kvm_type may carry, from 1 to 2000");
        } else if (eql(e.key, "actions_per_minute")) {
            m.actions_per_minute = number(e.value, 1, most_actions_per_minute) orelse return fail(diag, e.line, "actions_per_minute is from 1 to 600");
        } else if (eql(e.key, "allow_keys")) {
            try allow_lines.append(a, .{ .name = m.name, .line = e.line, .value = e.value });
        } else if (eql(e.key, "layout")) {
            m.layout = layouts.find(e.value) orelse return fail(diag, e.line, "layout is one of: " ++ layouts.names);
        } else if (eql(e.key, "frame_max_age_s")) {
            m.frame_max_age_s = number(e.value, 1, most_frame_max_age_s) orelse return fail(diag, e.line, "frame_max_age_s is a number of seconds from 1 to 600");
        } else if (eql(e.key, "frame_change_max")) {
            m.frame_change_max = tenths(e.value) orelse return fail(diag, e.line, "frame_change_max is a percent of the frame's pixels from 0 to 100, with at most one decimal, such as 0.5");
        } else if (eql(e.key, "after_ms")) {
            m.after_ms = number(e.value, 0, most_after_ms) orelse return fail(diag, e.line, "after_ms is a number of milliseconds from 0 to 5000");
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a machine has no key called {s}", .{e.key}));
    }
    for (allow_lines.items) |al| {
        const m = for (machines.items) |*x| {
            if (eql(x.name, al.name)) break x;
        } else unreachable;
        var list: std.ArrayList(keys.Chord) = .empty;
        list.appendSlice(a, m.allow) catch return error.OutOfMemory;
        var it = std.mem.splitScalar(u8, al.value, ',');
        while (it.next()) |raw| {
            const part = std.mem.trim(u8, raw, " \t");
            if (part.len == 0) continue;
            const c = keys.parseChord(part, m.layout) catch return fail(diag, al.line, try std.fmt.allocPrint(a, "{s} is not a chord such as ctrl+alt+delete", .{part}));
            // Listing a chord that is never refused would read as if the list were what is allowed.
            if (keys.guarded(&c) == null) return fail(diag, al.line, try std.fmt.allocPrint(a, "{s} is not refused in the first place; allow_keys lists only chords that are", .{part}));
            try list.append(a, c);
        }
        m.allow = list.items;
    }
    for (machines.items, first_line.items) |m, line| {
        if (m.screen.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} has no screen command", .{m.name}));
        if (m.act and m.port.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} may act but has no port", .{m.name}));
    }
    if (machines.items.len == 0) return fail(diag, 0, "the file lists no machine");
    cfg.machines = machines.items;
    return cfg;
}

/// Splits a command into words at blanks. Double quotes keep blanks in a
/// word. Nothing else is special: no shell reads the line.
pub fn splitWords(a: Allocator, s: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quoted = false;
    for (s) |c| {
        if (c == '"') {
            quoted = !quoted;
            in_word = true;
        } else if ((c == ' ' or c == '\t') and !quoted) {
            if (in_word) try words.append(a, try cur.toOwnedSlice(a));
            in_word = false;
        } else {
            try cur.append(a, c);
            in_word = true;
        }
    }
    if (quoted) return error.OpenQuote;
    if (in_word) try words.append(a, try cur.toOwnedSlice(a));
    if (words.items.len == 0 or words.items[0].len == 0) return error.NoCommand;
    return words.items;
}

fn number(s: []const u8, least: u32, most: u32) ?u32 {
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (n >= least and n <= most) n else null;
}

/// "0.5" as 5, "12" as 120: tenths, from 0 to 1000.
fn tenths(s: []const u8) ?u32 {
    const dot = std.mem.indexOfScalar(u8, s, '.');
    const whole = number(if (dot) |d| s[0..d] else s, 0, 100) orelse return null;
    var t = whole * 10;
    if (dot) |d| {
        if (s.len != d + 2 or !std.ascii.isDigit(s[d + 1])) return null;
        t += s[d + 1] - '0';
    }
    return if (t <= 1000) t else null;
}

fn yesNo(s: []const u8) ?bool {
    return if (eql(s, "yes")) true else if (eql(s, "no")) false else null;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn fail(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

const testing = std.testing;

pub const example =
    \\[kvmmcp]
    \\log = kvm.log
    \\
    \\[machine desk]
    \\port = /dev/ttyUSB0
    \\screen = ffmpeg -loglevel error -f v4l2 -i /dev/video0 -frames:v 1 -f image2pipe -c:v mjpeg -
    \\may = act
    \\allow_keys = ctrl+alt+delete, power
    \\
    \\[machine wall]
    \\screen = "/opt/grab frame" --png
    \\screen_timeout_s = 5
    \\
;

test "the_example_reads_as_two_machines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), example, &d);
    try testing.expect(c.ask);
    try testing.expectEqualStrings("kvm.log", c.log_path);
    try testing.expectEqual(@as(usize, 2), c.machines.len);
    const desk = c.machine("desk").?;
    try testing.expect(desk.act);
    try testing.expectEqualStrings("/dev/ttyUSB0", desk.port);
    try testing.expectEqual(@as(u32, 9600), desk.baud);
    try testing.expectEqual(@as(usize, 14), desk.screen.len);
    try testing.expectEqualStrings("ffmpeg", desk.screen[0]);
    try testing.expectEqualStrings("-", desk.screen[13]);
    try testing.expectEqual(@as(u32, 200), desk.max_type);
    try testing.expectEqual(@as(u32, 60), desk.actions_per_minute);
    try testing.expectEqual(@as(u32, 10), desk.screen_timeout_s);
    try testing.expectEqual(@as(usize, 2), desk.allow.len);
    const wall = c.machine("wall").?;
    try testing.expect(!wall.act);
    try testing.expectEqualStrings("/opt/grab frame", wall.screen[0]);
    try testing.expectEqualStrings("--png", wall.screen[1]);
    try testing.expectEqual(@as(u32, 5), wall.screen_timeout_s);
    try testing.expect(c.anyAct());
    try testing.expect(c.machine("attic") == null);
    try testing.expectEqual(@as(usize, 1), c.index(wall));
}

test "looking_only_is_the_default_and_asking_is_the_default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), "[machine a]\nscreen = grab\nport = COM3\n", &d);
    try testing.expect(!c.machines[0].act);
    try testing.expect(!c.anyAct());
    try testing.expect(c.ask);
    try testing.expectEqualStrings("", c.log_path);
    const quiet = try parse(arena_state.allocator(), "[kvmmcp]\nask = no\n[machine a]\nscreen = grab\n", &d);
    try testing.expect(!quiet.ask);
}

test "a_command_is_split_at_blanks_and_quotes_keep_them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const w = try splitWords(a, "  \"C:\\Program Files\\grab.exe\"  -o -   \"\" a\"b c\"d ");
    try testing.expectEqual(@as(usize, 5), w.len);
    try testing.expectEqualStrings("C:\\Program Files\\grab.exe", w[0]);
    try testing.expectEqualStrings("-o", w[1]);
    try testing.expectEqualStrings("-", w[2]);
    try testing.expectEqualStrings("", w[3]);
    try testing.expectEqualStrings("ab cd", w[4]);
    // nothing a shell would do is done
    const s = try splitWords(a, "grab $HOME | tee x; rm 'a b'");
    try testing.expectEqual(@as(usize, 8), s.len);
    try testing.expectEqualStrings("$HOME", s[1]);
    try testing.expectEqualStrings("|", s[2]);
    try testing.expectEqualStrings("'a", s[6]);
    try testing.expectError(error.OpenQuote, splitWords(a, "grab \"x"));
    try testing.expectError(error.NoCommand, splitWords(a, "   "));
    try testing.expectError(error.NoCommand, splitWords(a, "\"\" x"));
}

fn expectBad(body: []const u8, line: usize, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    try testing.expectError(error.BadConfig, parse(arena_state.allocator(), body, &d));
    if (line != d.line or std.mem.indexOf(u8, d.what, needle) == null) {
        std.debug.print("wanted line {d} \"{s}\", got line {d} \"{s}\"\n", .{ line, needle, d.line, d.what });
        return error.TestUnexpectedResult;
    }
}

test "a_machine_needs_a_screen_and_to_act_it_needs_a_port" {
    try expectBad("[machine a]\nport = /dev/ttyUSB0\n", 2, "a has no screen command");
    try expectBad("[machine a]\nscreen = grab\nmay = act\n", 2, "a may act but has no port");
    try expectBad("", 0, "lists no machine");
}

test "a_machine_has_a_layout_and_frame_limits_with_defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), "[kvmmcp]\nframes = shots\n[machine a]\nscreen = grab\n[machine b]\nscreen = grab\nlayout = de\nframe_max_age_s = 5\nframe_change_max = 2.5\nafter_ms = 0\n", &d);
    try testing.expectEqualStrings("shots", c.frames_dir);
    const m = c.machines[0];
    try testing.expectEqualStrings("us", m.layout.name);
    try testing.expectEqual(@as(u32, 60), m.frame_max_age_s);
    try testing.expectEqual(@as(u32, 5), m.frame_change_max);
    try testing.expectEqual(@as(u32, 500), m.after_ms);
    const n = c.machines[1];
    try testing.expectEqualStrings("de", n.layout.name);
    try testing.expectEqual(@as(u32, 5), n.frame_max_age_s);
    try testing.expectEqual(@as(u32, 25), n.frame_change_max);
    try testing.expectEqual(@as(u32, 0), n.after_ms);
    const bs = try parse(arena_state.allocator(), "[machine a]\nscreen = grab\nlayout = bs\nframe_change_max = 100\n", &d);
    try testing.expectEqualStrings("ba", bs.machines[0].layout.name);
    try testing.expectEqual(@as(u32, 1000), bs.machines[0].frame_change_max);
}

test "allow_keys_is_read_with_the_machine's_layout_wherever_the_layout_line_is" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    // on fr the key labelled q is the US a
    const c = try parse(arena_state.allocator(), "[machine a]\nscreen = grab\nallow_keys = alt+sysrq+q\nlayout = fr\n", &d);
    try testing.expectEqualSlices(u8, &.{ keys.key_printscreen, 0x04 }, c.machines[0].allow[0].slice());
}

test "a_wrong_layout_or_frame_limit_is_refused" {
    try expectBad("[machine a]\nscreen = grab\nlayout = dvorak\n", 3, "layout is one of: us, uk, de");
    try expectBad("[machine a]\nscreen = grab\nframe_max_age_s = 0\n", 3, "from 1 to 600");
    try expectBad("[machine a]\nscreen = grab\nframe_max_age_s = 601\n", 3, "from 1 to 600");
    try expectBad("[machine a]\nscreen = grab\nframe_change_max = 100.1\n", 3, "from 0 to 100");
    try expectBad("[machine a]\nscreen = grab\nframe_change_max = 0.25\n", 3, "at most one decimal");
    try expectBad("[machine a]\nscreen = grab\nframe_change_max = .5\n", 3, "such as 0.5");
    try expectBad("[machine a]\nscreen = grab\nafter_ms = 5001\n", 3, "from 0 to 5000");
    try expectBad("[kvmmcp]\nframes =\n[machine a]\nscreen = grab\n", 2, "frames is a folder");
}

test "limits_have_a_ceiling_the_file_cannot_lift" {
    try expectBad("[machine a]\nscreen = grab\nmax_type = 2001\n", 3, "from 1 to 2000");
    try expectBad("[machine a]\nscreen = grab\nmax_type = 0\n", 3, "from 1 to 2000");
    try expectBad("[machine a]\nscreen = grab\nmax_type = unlimited\n", 3, "from 1 to 2000");
    try expectBad("[machine a]\nscreen = grab\nactions_per_minute = 601\n", 3, "from 1 to 600");
    try expectBad("[machine a]\nscreen = grab\nscreen_timeout_s = 61\n", 3, "from 1 to 60");
    try expectBad("[machine a]\nscreen = grab\nscreen_timeout_s = 0\n", 3, "from 1 to 60");
}

test "allow_keys_takes_only_chords_that_are_refused_otherwise" {
    try expectBad("[machine a]\nscreen = grab\nallow_keys = ctrl+alt+delete, ctrl+c\n", 3, "ctrl+c is not refused in the first place");
    try expectBad("[machine a]\nscreen = grab\nallow_keys = all\n", 3, "all is not a chord");
    try expectBad("[machine a]\nscreen = grab\nallow_keys = *\n", 3, "* is not refused in the first place");
}

test "a_wrong_file_says_where_and_why" {
    try expectBad("[machine Desk]\nscreen = grab\n", 2, "lower-case");
    try expectBad("[machine a]\nscreen = grab \"x\n", 2, "has to close");
    try expectBad("[machine a]\nscreen = \n", 2, "screen is a command");
    try expectBad("[machine a]\nscreen = grab\nmay = everything\n", 3, "may is look");
    try expectBad("[machine a]\nscreen = grab\nbaud = 12345\n", 3, "baud is 9600");
    try expectBad("[machine a]\nscreen = grab\npassword = x\n", 3, "no key called password");
    try expectBad("[kvmmcp]\nask = maybe\n", 2, "ask is yes or no");
    try expectBad("[kvmmcp]\nshell = yes\n", 2, "no key called shell");
    try expectBad("[hosts]\nx = y\n", 2, "sections are");
    try expectBad("[machine a]\nno equals\n", 2, "not a section or key = value");
}
