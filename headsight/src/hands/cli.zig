//! The command lines of headsight's hands (shot, tree, find, act, hash,
//! check, guard) to a `Cmd`, their help, and the lines of `check`. Pure.
const std = @import("std");
const keys = @import("keys.zig");
const Writer = std.Io.Writer;

pub const commands = [_][]const u8{ "shot", "tree", "find", "act", "hash", "check", "guard" };

pub fn isCommand(s: []const u8) bool {
    for (commands) |c| if (std.mem.eql(u8, c, s)) return true;
    return false;
}

pub const Diag = struct {
    buf: [400]u8 = undefined,
    len: usize = 0,

    pub fn set(d: *Diag, comptime fmt: []const u8, a: anytype) void {
        const s = std.fmt.bufPrint(&d.buf, fmt, a) catch d.buf[0..];
        d.len = s.len;
    }
    pub fn msg(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }
};

pub const Button = enum { left, right, middle };

/// A thing by name, as `find` lists them.
pub const Target = struct { text: []const u8, role: ?[]const u8 = null, nth: ?usize = null, app: ?[]const u8 = null };

pub const max_scroll = 100;

pub const Cmd = union(enum) {
    shot: struct { file: []const u8, window: ?u32 = null },
    tree: struct { app: ?[]const u8 = null, all: bool = false, max: usize = 1500 },
    find: struct { text: []const u8, role: ?[]const u8 = null, app: ?[]const u8 = null },
    hash: struct { window: ?u32 = null },
    check,
    guard,
    click: struct { x: f64, y: f64, window: ?u32 = null, button: Button = .left, double: bool = false },
    click_name: struct { target: Target, button: Button = .left, double: bool = false },
    move: struct { x: f64, y: f64, window: ?u32 = null },
    scroll: i32,
    key: []const []const u8,
    type_text: []const u8,
    press: Target,
    fill: struct { target: Target, text: []const u8 },
    focus: u32,

    /// Input that would reach the login window while the screen is locked.
    pub fn isInput(c: Cmd) bool {
        return switch (c) {
            .click, .click_name, .move, .scroll, .key, .type_text => true,
            else => false,
        };
    }
};

const Flag = enum { window, app, all, max, role, nth, name, button, double };

/// Options and words of one command, as headdesk reads them: `--x VALUE`,
/// switches `--all` and `--double`; a negative number is not an option.
/// A lone `--` ends the options: what follows is a word, also `--x`.
const Parsed = struct {
    words: [3][]const u8 = undefined,
    count: usize = 0,
    window: ?[]const u8 = null,
    app: ?[]const u8 = null,
    all: bool = false,
    max: ?[]const u8 = null,
    role: ?[]const u8 = null,
    nth: ?[]const u8 = null,
    name: ?[]const u8 = null,
    button: ?[]const u8 = null,
    double: bool = false,
};

fn read(what: []const u8, args: []const []const u8, flags: []const Flag, max_words: usize, d: *Diag) error{Usage}!Parsed {
    var p = Parsed{};
    var options_ended = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!options_ended and std.mem.eql(u8, a, "--")) {
            options_ended = true;
            continue;
        }
        if (!options_ended and a.len > 2 and std.mem.startsWith(u8, a, "--")) {
            const f = std.meta.stringToEnum(Flag, a[2..]) orelse {
                d.set("unknown option {s} for '{s}'", .{ a, what });
                return error.Usage;
            };
            if (std.mem.findScalar(Flag, flags, f) == null) {
                d.set("{s} does not apply to '{s}'", .{ a, what });
                return error.Usage;
            }
            switch (f) {
                .all => p.all = true,
                .double => p.double = true,
                else => {
                    i += 1;
                    if (i >= args.len) {
                        d.set("{s} needs a value", .{a});
                        return error.Usage;
                    }
                    const v = args[i];
                    switch (f) {
                        .window => p.window = v,
                        .app => p.app = v,
                        .max => p.max = v,
                        .role => p.role = v,
                        .nth => p.nth = v,
                        .name => p.name = v,
                        .button => p.button = v,
                        .all, .double => unreachable,
                    }
                },
            }
            continue;
        }
        if (p.count == max_words) {
            d.set("unexpected argument '{s}' for '{s}'", .{ a, what });
            return error.Usage;
        }
        p.words[p.count] = a;
        p.count += 1;
    }
    return p;
}

fn need(p: *const Parsed, i: usize, what: []const u8, d: *Diag) error{Usage}![]const u8 {
    if (i >= p.count) {
        d.set("{s} is missing; run 'headsight help {s}'", .{ what, "act" });
        return error.Usage;
    }
    return p.words[i];
}

fn windowId(v: ?[]const u8, d: *Diag) error{Usage}!?u32 {
    const s = v orelse return null;
    const id = std.fmt.parseInt(u32, s, 10) catch 0;
    if (id == 0) {
        d.set("--window takes a window's id, the number `headsight windows` lists as id=, not '{s}'", .{s});
        return error.Usage;
    }
    return id;
}

fn count(flag: []const u8, v: ?[]const u8, d: *Diag) error{Usage}!?usize {
    const s = v orelse return null;
    const n = std.fmt.parseInt(usize, s, 10) catch 0;
    if (n == 0) {
        d.set("{s} is a number, 1 or more", .{flag});
        return error.Usage;
    }
    return n;
}

fn coord(what: []const u8, s: []const u8, d: *Diag) error{Usage}!f64 {
    const v = std.fmt.parseFloat(f64, s) catch std.math.nan(f64);
    if (!std.math.isFinite(v)) {
        d.set("{s} is not a number: '{s}'", .{ what, s });
        return error.Usage;
    }
    return v;
}

fn target(text: []const u8, p: *const Parsed, d: *Diag) error{Usage}!Target {
    if (text.len == 0 and p.role == null) {
        d.set("an empty name needs --role (then: any thing of that role)", .{});
        return error.Usage;
    }
    return .{ .text = text, .role = p.role, .nth = try count("--nth", p.nth, d), .app = p.app };
}

fn button(v: ?[]const u8, d: *Diag) error{Usage}!Button {
    const s = v orelse return .left;
    return std.meta.stringToEnum(Button, s) orelse {
        d.set("the button is left, right or middle, not '{s}'", .{s});
        return error.Usage;
    };
}

fn checkTyped(text: []const u8, d: *Diag) error{Usage}!void {
    const problem = keys.checkText(text) orelse return;
    switch (problem) {
        .too_long => |n| d.set("the text is {d} bytes; at most {d} are typed in one call; nothing was typed", .{ n, keys.max_text }),
        .not_utf8 => d.set("the text is not UTF-8; nothing was typed", .{}),
        .control => |c| d.set("byte {d} of the text is a control character (0x{x:0>2}); only line feeds and tabs are typed (as Return and Tab); nothing was typed", .{ c.index + 1, c.byte }),
    }
    return error.Usage;
}

/// Checks a chord as `act key` would press it (unknown and refused keys).
pub fn checkChord(spec: []const u8, d: *Diag) error{Usage}!void {
    const c = keys.parse(spec, null) catch |e| {
        switch (e) {
            error.NoSuchKey => d.set("no such key: {s}", .{spec}),
            error.NotOnMac => d.set("a Mac has no {s} key", .{spec}),
        }
        return error.Usage;
    };
    if (keys.refused(c)) |why| {
        d.set("{s} was not pressed: {s}. headsight never presses it; that is for the owner's own hands", .{ spec, why });
        return error.Usage;
    }
}

/// `argv` starts with the command word: `act click 10 20`.
pub fn parse(argv: []const []const u8, d: *Diag) error{Usage}!Cmd {
    const cmd = argv[0];
    const rest = argv[1..];
    if (std.mem.eql(u8, cmd, "shot")) {
        const p = try read("shot", rest, &.{.window}, 1, d);
        if (p.count == 0) {
            d.set("shot needs the file to write, e.g. headsight shot screen.png", .{});
            return error.Usage;
        }
        return .{ .shot = .{ .file = p.words[0], .window = try windowId(p.window, d) } };
    }
    if (std.mem.eql(u8, cmd, "hash")) {
        const p = try read("hash", rest, &.{.window}, 0, d);
        return .{ .hash = .{ .window = try windowId(p.window, d) } };
    }
    if (std.mem.eql(u8, cmd, "check")) {
        _ = try read("check", rest, &.{}, 0, d);
        return .check;
    }
    if (std.mem.eql(u8, cmd, "guard")) {
        _ = try read("guard", rest, &.{}, 0, d);
        return .guard;
    }
    if (std.mem.eql(u8, cmd, "tree")) {
        const p = try read("tree", rest, &.{ .app, .all, .max }, 0, d);
        return .{ .tree = .{ .app = p.app, .all = p.all, .max = (try count("--max", p.max, d)) orelse 1500 } };
    }
    if (std.mem.eql(u8, cmd, "find")) {
        const p = try read("find", rest, &.{ .role, .app }, 1, d);
        if (p.count == 0) {
            d.set("find needs the text to look for", .{});
            return error.Usage;
        }
        const t = try target(p.words[0], &p, d);
        return .{ .find = .{ .text = t.text, .role = t.role, .app = t.app } };
    }
    if (!std.mem.eql(u8, cmd, "act")) {
        d.set("unknown command '{s}'; run 'headsight help'", .{cmd});
        return error.Usage;
    }
    if (rest.len == 0) {
        d.set("act needs one of click, move, scroll, key, type, press, fill, focus", .{});
        return error.Usage;
    }
    const sub = rest[0];
    const args = rest[1..];
    if (std.mem.eql(u8, sub, "key")) {
        // every word is a key, "-" and "--x" too; "--" ends no options here
        if (args.len == 0) {
            d.set("act key needs a key, e.g. act key cmd+s", .{});
            return error.Usage;
        }
        for (args) |k| try checkChord(k, d);
        return .{ .key = args };
    }
    if (std.mem.eql(u8, sub, "type")) {
        // the one word is the text as it is, "--" and "--x" too
        if (args.len != 1) {
            d.set("act type takes one text (quote it)", .{});
            return error.Usage;
        }
        try checkTyped(args[0], d);
        return .{ .type_text = args[0] };
    }
    if (std.mem.eql(u8, sub, "click")) {
        const p = try read("act click", args, &.{ .window, .button, .double, .name, .role, .nth, .app }, 2, d);
        if (p.name) |text| {
            if (p.count > 0) {
                d.set("act click takes --name TEXT or X Y, not both", .{});
                return error.Usage;
            }
            if (p.window != null) {
                d.set("--window goes with X Y; a thing found by --name is clicked where it is", .{});
                return error.Usage;
            }
            return .{ .click_name = .{ .target = try target(text, &p, d), .button = try button(p.button, d), .double = p.double } };
        }
        if (p.role != null or p.nth != null or p.app != null) {
            d.set("--role, --nth and --app go with --name", .{});
            return error.Usage;
        }
        const x = try coord("X", try need(&p, 0, "X", d), d);
        const y = try coord("Y", try need(&p, 1, "Y", d), d);
        return .{ .click = .{ .x = x, .y = y, .window = try windowId(p.window, d), .button = try button(p.button, d), .double = p.double } };
    }
    if (std.mem.eql(u8, sub, "move")) {
        const p = try read("act move", args, &.{.window}, 2, d);
        const x = try coord("X", try need(&p, 0, "X", d), d);
        const y = try coord("Y", try need(&p, 1, "Y", d), d);
        return .{ .move = .{ .x = x, .y = y, .window = try windowId(p.window, d) } };
    }
    if (std.mem.eql(u8, sub, "scroll")) {
        const p = try read("act scroll", args, &.{}, 1, d);
        const s = if (p.count == 1) p.words[0] else "";
        const steps = std.fmt.parseInt(i32, s, 10) catch {
            d.set("act scroll needs the steps, a whole number: down, or up when negative", .{});
            return error.Usage;
        };
        if (@abs(steps) > max_scroll) {
            d.set("act scroll takes at most {d} steps each way in one call", .{max_scroll});
            return error.Usage;
        }
        return .{ .scroll = steps };
    }
    if (std.mem.eql(u8, sub, "press")) {
        const p = try read("act press", args, &.{ .role, .nth, .app }, 1, d);
        return .{ .press = try target(try need(&p, 0, "the thing's name", d), &p, d) };
    }
    if (std.mem.eql(u8, sub, "fill")) {
        const p = try read("act fill", args, &.{ .role, .nth, .app }, 2, d);
        const field = try need(&p, 0, "the field's name", d);
        const text = try need(&p, 1, "the text to put in", d);
        try checkTyped(text, d);
        return .{ .fill = .{ .target = try target(field, &p, d), .text = text } };
    }
    if (std.mem.eql(u8, sub, "focus")) {
        const p = try read("act focus", args, &.{}, 1, d);
        if (p.count == 0) {
            d.set("act focus needs a window's id from `headsight windows`", .{});
            return error.Usage;
        }
        return .{ .focus = (try windowId(p.words[0], d)).? };
    }
    d.set("unknown act '{s}': act takes click, move, scroll, key, type, press, fill, focus", .{sub});
    return error.Usage;
}

pub const CheckState = struct { host: ?[]const u8, ax: bool, post: bool, screen: bool, listen: bool, locked: bool };

/// `check`'s lines. True when Accessibility and Screen Recording are on;
/// Input Monitoring is for `guard` alone and does not count.
pub fn writeCheck(w: *Writer, s: CheckState) !bool {
    if (s.host) |h| try w.print("host app=\"{s}\"\n", .{h}) else try w.writeAll("host none: no app on this Mac started this process (ssh or launchd?)\n");
    const ax = s.ax and s.post;
    if (ax) {
        try w.writeAll("accessibility yes\n");
    } else if (s.host) |h| {
        try w.print("accessibility no: turn on \"{s}\" in System Settings > Privacy & Security > Accessibility (tree, find and act need it)\n", .{h});
    } else try w.writeAll("accessibility no: there is no app to turn on; run the agent from a terminal app on this Mac (tree, find and act need it)\n");
    if (s.screen) {
        try w.writeAll("screen-recording yes\n");
    } else if (s.host) |h| {
        try w.print("screen-recording no: turn on \"{s}\" in System Settings > Privacy & Security > Screen Recording, then quit and reopen \"{s}\" (shot, hash, windows, snap, wait and text need it)\n", .{ h, h });
    } else try w.writeAll("screen-recording no: there is no app to turn on; run the agent from a terminal app on this Mac (shot, hash, windows, snap, wait and text need it)\n");
    if (s.listen) {
        try w.writeAll("input-monitoring yes\n");
    } else if (s.host) |h| {
        try w.print("input-monitoring no: turn on \"{s}\" in System Settings > Privacy & Security > Input Monitoring, then quit and reopen \"{s}\" if it stays off (only guard needs it)\n", .{ h, h });
    } else try w.writeAll("input-monitoring no: there is no app to turn on; run the agent from a terminal app on this Mac (only guard needs it)\n");
    if (s.locked) try w.writeAll("screen locked: act sends no pointer or keyboard input until it is unlocked\n") else try w.writeAll("screen unlocked\n");
    return ax and s.screen;
}

/// Lines for `headsight help`.
pub const usage_lines =
    \\  shot     write the main display or one window to a PNG file, full size
    \\  tree     what the apps say is on screen: buttons, fields, menus by role and name
    \\  find     the things called TEXT, each with the point to click
    \\  act      click, move, scroll, key, type, press, fill, focus
    \\  hash     a number for how the display or a window looks now
    \\  check    whether Accessibility and Screen Recording are on, and how to turn them on
    \\  guard    listen for the owner: Esc twice, and their own keys and mouse
    \\
;

const Help = struct { []const u8, []const u8 };
pub const help_texts = [_]Help{
    .{ "shot",
    \\usage: headsight shot FILE.png [--window ID]
    \\
    \\Writes the main display, or the window ID (from 'headsight windows') alone
    \\whatever covers it, to FILE.png at full size, and prints
    \\  shot file=/abs/FILE.png size=WxH bytes=N
    \\Its pixels are the coordinates of tree, find and act.
    \\Needs Screen Recording.
    \\
    },
    .{ "tree",
    \\usage: headsight tree [--app NAME] [--all] [--max N]
    \\
    \\What the apps say is on screen (Accessibility): every button, field, menu
    \\and label by role and name, with its place in display pixels and the
    \\window it is in:
    \\  app "TextEdit"
    \\    window "Untitled" at=200,100 size=1600x1200 window=4512
    \\      button "Save" at=240,1200 size=160x60 window=4512
    \\Without --app: the frontmost app (with its menu bar), then every app with
    \\a window on screen. --app NAME: the apps whose name holds NAME. --all also
    \\lists what is not on screen. --max: at most N things (1500).
    \\Needs Accessibility.
    \\
    },
    .{ "find",
    \\usage: headsight find TEXT [--role ROLE] [--app NAME]
    \\
    \\The things on screen whose name (or text) holds TEXT, best fits first
    \\(the same, the same but for case, holding it), each with the point to
    \\click:
    \\  click=320,1230 button "Save" at=240,1200 size=160x60 window=4512
    \\Exit 1 and "nothing is called that" if there are none. TEXT "" with
    \\--role lists every thing of that role. A TEXT that starts with -- goes
    \\after a lone --, the options before it: find --role button -- --force.
    \\Needs Accessibility.
    \\
    },
    .{ "act",
    \\usage: headsight act click X Y [--window ID] [--button left|right|middle] [--double]
    \\       headsight act click --name TEXT [--role ROLE] [--nth N] [--app NAME]
    \\       headsight act move X Y [--window ID]
    \\       headsight act scroll STEPS          wheel notches down (negative: up), at most 100
    \\       headsight act key KEY...            Return, Tab, Escape, F5, a, cmd+s, ctrl+shift+t
    \\       headsight act type TEXT             any text, whatever the keyboard layout
    \\       headsight act press TEXT [--role ROLE] [--nth N] [--app NAME]
    \\       headsight act fill FIELD TEXT [--role ROLE] [--nth N] [--app NAME]
    \\       headsight act focus ID
    \\
    \\X Y are pixels of the main display as 'shot' writes it, or with --window
    \\pixels of that window. click and move print "at=X,Y window=ID" (or
    \\window=none); press prints "pressed ROLE "NAME"", fill "filled ..." or
    \\"typed into ..."; the rest print nothing. By name: as 'find' lists them;
    \\if several fit equally, they are listed and nothing is done (exit 2).
    \\A name or a text that starts with -- goes after a lone --, the options
    \\before it: act fill --role "text field" -- FIELD --text. --name takes
    \\its TEXT as it is. type and key take their words as they are: -- is
    \\typed, and is no key.
    \\cmd, command, super, meta mean Command; alt, option, opt mean Option.
    \\Never pressed: cmd+shift+q (log out), ctrl+cmd+q (lock), cmd+alt+escape
    \\(Force Quit), with any further keys. While the screen is locked,
    \\pointer and keyboard input is refused (exit 4). Needs Accessibility.
    \\
    },
    .{ "hash",
    \\usage: headsight hash [--window ID]
    \\
    \\A number for how the main display (or the window ID) looks now: the same
    \\picture, the same number (16 hex digits). Needs Screen Recording.
    \\
    },
    .{ "check",
    \\usage: headsight check
    \\
    \\Whether Accessibility and Screen Recording are on for the app that runs
    \\this (Terminal, iTerm2, ...), how to turn on what is off, and whether
    \\the screen is locked. Also whether Input Monitoring is on, which only
    \\'guard' needs. Exit 0 when the first two are on, 1 when not. Never asks
    \\macOS to show a prompt.
    \\
    },
    .{ "guard",
    \\usage: headsight guard
    \\
    \\Listens to the keyboard and the mouse while an agent uses this Mac, and
    \\prints a line for what the person at it does:
    \\  ready           it is listening
    \\  stop            Esc was pressed twice within one second
    \\  touched key     a key went down (at most one line in half a second)
    \\  touched mouse   a button went down or the wheel turned (the same)
    \\  deaf            a password field has the keyboard: macOS passes no key
    \\                  on to any listener, so Esc is not heard until 'hearing'
    \\  hearing         keys are heard again
    \\  lost            macOS turned the listening off; guard ends (exit 4)
    \\What 'headsight act' sends is not counted: it is marked when sent.
    \\Which key was pressed is looked at only to tell Esc; it is not printed
    \\or kept, and no event is changed or held back. Runs until its standard
    \\input ends (so it ends with the program that started it) or it is
    \\interrupted. Needs Input Monitoring; without it guard prints how to
    \\turn it on and exits 3, and never asks macOS to show a prompt.
    \\
    },
};

pub fn help(topic: []const u8) ?[]const u8 {
    for (help_texts) |h| if (std.mem.eql(u8, h[0], topic)) return h[1];
    return null;
}

// ---- tests ----

const testing = std.testing;

fn ok(argv: []const []const u8) !Cmd {
    var d = Diag{};
    return parse(argv, &d) catch |e| {
        std.debug.print("unexpected usage error: {s}\n", .{d.msg()});
        return e;
    };
}

fn bad(argv: []const []const u8) ![]const u8 {
    const S = struct {
        var d = Diag{};
    };
    if (parse(argv, &S.d)) |_| return error.TestExpectedError else |_| return S.d.msg();
}

fn expectBad(argv: []const []const u8, part: []const u8) !void {
    const m = try bad(argv);
    if (std.mem.find(u8, m, part) == null) {
        std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ m, part });
        return error.TestExpectedMessage;
    }
}

test "the_new_commands_are_known" {
    for (commands) |c| try testing.expect(isCommand(c));
    try testing.expect(!isCommand("snap"));
    try testing.expect(!isCommand("click"));
}

test "shot_and_hash" {
    const s = try ok(&.{ "shot", "a.png" });
    try testing.expectEqualStrings("a.png", s.shot.file);
    try testing.expect(s.shot.window == null);
    try testing.expectEqual(@as(?u32, 4512), (try ok(&.{ "shot", "a.png", "--window", "4512" })).shot.window);
    try testing.expectEqual(@as(?u32, 7), (try ok(&.{ "hash", "--window", "7" })).hash.window);
    try testing.expect((try ok(&.{"hash"})).hash.window == null);
    try expectBad(&.{"shot"}, "file");
    try expectBad(&.{ "shot", "a.png", "--window", "Safari" }, "headsight windows");
    try expectBad(&.{ "shot", "a.png", "--window", "0" }, "headsight windows");
    try expectBad(&.{ "shot", "a.png", "b.png" }, "unexpected");
    try expectBad(&.{ "hash", "--all" }, "--all");
}

test "tree_and_find" {
    const t = try ok(&.{ "tree", "--app", "Safari", "--all", "--max", "20" });
    try testing.expectEqualStrings("Safari", t.tree.app.?);
    try testing.expect(t.tree.all);
    try testing.expectEqual(@as(usize, 20), t.tree.max);
    try testing.expectEqual(@as(usize, 1500), (try ok(&.{"tree"})).tree.max);
    try expectBad(&.{ "tree", "--max", "0" }, "--max");
    try expectBad(&.{ "tree", "--max", "x" }, "--max");
    const f = try ok(&.{ "find", "Save", "--role", "button" });
    try testing.expectEqualStrings("Save", f.find.text);
    try testing.expectEqualStrings("button", f.find.role.?);
    try expectBad(&.{"find"}, "text");
    try expectBad(&.{ "find", "" }, "--role");
    _ = try ok(&.{ "find", "", "--role", "button" });
    try expectBad(&.{ "find", "x", "--nth", "2" }, "--nth");
}

test "act_click_by_place_and_by_name" {
    const c = try ok(&.{ "act", "click", "100", "200.5", "--button", "right", "--double", "--window", "9" });
    try testing.expectEqual(@as(f64, 100), c.click.x);
    try testing.expectEqual(@as(f64, 200.5), c.click.y);
    try testing.expectEqual(Button.right, c.click.button);
    try testing.expect(c.click.double);
    try testing.expectEqual(@as(?u32, 9), c.click.window);
    const n = try ok(&.{ "act", "click", "--name", "Save", "--role", "button", "--nth", "2", "--app", "TextEdit" });
    try testing.expectEqualStrings("Save", n.click_name.target.text);
    try testing.expectEqual(@as(?usize, 2), n.click_name.target.nth);
    try testing.expectEqualStrings("TextEdit", n.click_name.target.app.?);
    try expectBad(&.{ "act", "click", "1" }, "Y");
    try expectBad(&.{ "act", "click", "a", "2" }, "X");
    try expectBad(&.{ "act", "click", "1", "2", "--button", "side" }, "left, right or middle");
    try expectBad(&.{ "act", "click", "--name", "Save", "1", "2" }, "--name");
    try expectBad(&.{ "act", "click", "--name", "Save", "--window", "3" }, "--window");
    try expectBad(&.{ "act", "click", "1", "2", "--role", "button" }, "--role");
    try expectBad(&.{ "act", "click", "--name", "Save", "--nth", "0" }, "--nth");
    try expectBad(&.{ "act", "click", "--name", "" }, "--role");
    try expectBad(&.{ "act", "click", "1", "2", "--speed", "3" }, "unknown option --speed");
}

test "act_move_scroll_focus" {
    const m = try ok(&.{ "act", "move", "-5", "10" });
    try testing.expectEqual(@as(f64, -5), m.move.x);
    try testing.expectEqual(@as(i32, -3), (try ok(&.{ "act", "scroll", "-3" })).scroll);
    try testing.expectEqual(@as(i32, 100), (try ok(&.{ "act", "scroll", "100" })).scroll);
    try expectBad(&.{ "act", "scroll", "101" }, "100");
    try expectBad(&.{ "act", "scroll" }, "steps");
    try expectBad(&.{ "act", "scroll", "1.5" }, "steps");
    try testing.expectEqual(@as(u32, 4512), (try ok(&.{ "act", "focus", "4512" })).focus);
    try expectBad(&.{ "act", "focus", "Safari" }, "headsight windows");
    try expectBad(&.{"act"}, "click, move");
    try expectBad(&.{ "act", "drag" }, "unknown");
}

test "act_key_checks_every_chord_before_anything_is_pressed" {
    const k = try ok(&.{ "act", "key", "cmd+s", "Return", "-" });
    try testing.expectEqual(@as(usize, 3), k.key.len);
    try expectBad(&.{ "act", "key" }, "a key");
    try expectBad(&.{ "act", "key", "Return", "hyper+x" }, "no such key: hyper+x");
    try expectBad(&.{ "act", "key", "Insert" }, "no Insert key");
    try expectBad(&.{ "act", "key", "Tab", "cmd+shift+q" }, "logs the owner out");
    try expectBad(&.{ "act", "key", "ctrl+cmd+q" }, "never presses");
}

test "act_type_takes_one_text_and_refuses_it_whole" {
    try testing.expectEqualStrings("héllo ✓\n", (try ok(&.{ "act", "type", "héllo ✓\n" })).type_text);
    try testing.expectEqualStrings("--x", (try ok(&.{ "act", "type", "--x" })).type_text);
    try expectBad(&.{ "act", "type" }, "one text");
    try expectBad(&.{ "act", "type", "a", "b" }, "one text");
    try expectBad(&.{ "act", "type", "a\x1bb" }, "0x1b");
    try expectBad(&.{ "act", "type", "a\x1bb" }, "nothing was typed");
    try expectBad(&.{ "act", "type", "a\xffb" }, "UTF-8");
    const long: [keys.max_text + 1]u8 = @splat('a');
    try expectBad(&.{ "act", "type", &long }, "10000");
}

test "act_press_and_fill" {
    const p = try ok(&.{ "act", "press", "OK", "--role", "AXButton" });
    try testing.expectEqualStrings("OK", p.press.text);
    try testing.expectEqualStrings("AXButton", p.press.role.?);
    const f = try ok(&.{ "act", "fill", "", "héllo", "--role", "text field", "--nth", "3" });
    try testing.expectEqualStrings("", f.fill.target.text);
    try testing.expectEqualStrings("héllo", f.fill.text);
    try testing.expectEqual(@as(?usize, 3), f.fill.target.nth);
    _ = try ok(&.{ "act", "fill", "Name", "" });
    try expectBad(&.{ "act", "fill", "Name" }, "text to put in");
    try expectBad(&.{ "act", "fill", "", "x" }, "--role");
    try expectBad(&.{ "act", "press" }, "name");
    try expectBad(&.{ "act", "fill", "Name", "a\x07" }, "0x07");
}

test "a_lone_double_dash_ends_the_options" {
    // names and texts that start with -- go after it
    const f = try ok(&.{ "find", "--role", "button", "--app", "Notes", "--", "--force" });
    try testing.expectEqualStrings("--force", f.find.text);
    try testing.expectEqualStrings("button", f.find.role.?);
    try testing.expectEqualStrings("Notes", f.find.app.?);
    try expectBad(&.{ "find", "--force" }, "unknown option --force for 'find'");
    const p = try ok(&.{ "act", "press", "--role", "button", "--nth", "2", "--", "--all" });
    try testing.expectEqualStrings("--all", p.press.text);
    try testing.expectEqual(@as(?usize, 2), p.press.nth);
    const fl = try ok(&.{ "act", "fill", "--app", "Notes", "--", "--name", "--role x" });
    try testing.expectEqualStrings("--name", fl.fill.target.text);
    try testing.expectEqualStrings("--role x", fl.fill.text);
    try testing.expectEqualStrings("Notes", fl.fill.target.app.?);
    try testing.expect(fl.fill.target.role == null);
    // nothing after it is an option
    try expectBad(&.{ "find", "--", "Save", "--role" }, "unexpected argument '--role' for 'find'");
    try expectBad(&.{ "act", "press", "--", "OK", "--nth", "2" }, "unexpected argument '--nth'");
    // a second -- is a word; the first alone is no word
    try testing.expectEqualStrings("--", (try ok(&.{ "find", "--", "--" })).find.text);
    try expectBad(&.{ "find", "--" }, "find needs the text");
    try expectBad(&.{ "act", "press", "--" }, "name");
    // plain words and numbers after it are read as before
    const c = try ok(&.{ "act", "click", "--button", "right", "--", "-5", "10" });
    try testing.expectEqual(@as(f64, -5), c.click.x);
    try testing.expectEqual(Button.right, c.click.button);
    try testing.expectEqualStrings("--x.png", (try ok(&.{ "shot", "--window", "7", "--", "--x.png" })).shot.file);
    try testing.expectEqual(@as(u32, 9), (try ok(&.{ "act", "focus", "--", "9" })).focus);
    _ = try ok(&.{ "tree", "--all", "--" });
    try expectBad(&.{ "tree", "--", "--all" }, "unexpected argument '--all' for 'tree'");
    // click by name: the name is an option's value, taken as it is
    try testing.expectEqualStrings("--force", (try ok(&.{ "act", "click", "--name", "--force" })).click_name.target.text);
}

test "type_and_key_take_their_words_as_they_are" {
    // no end of options here: "--" is typed
    try testing.expectEqualStrings("--", (try ok(&.{ "act", "type", "--" })).type_text);
    try testing.expectEqualStrings("--x", (try ok(&.{ "act", "type", "--x" })).type_text);
    try expectBad(&.{ "act", "type", "--", "x" }, "one text");
    try expectBad(&.{ "act", "key", "--", "Return" }, "no such key: --");
}

test "check_takes_nothing" {
    try testing.expect((try ok(&.{"check"})) == .check);
    try expectBad(&.{ "check", "x" }, "unexpected");
}

test "guard_takes_nothing_and_is_not_input" {
    try testing.expect((try ok(&.{"guard"})) == .guard);
    try expectBad(&.{ "guard", "--app", "Notes" }, "--app does not apply to 'guard'");
    try expectBad(&.{ "guard", "now" }, "unexpected");
    try testing.expect(!(try ok(&.{"guard"})).isInput());
    try testing.expect(help("guard") != null);
}

test "which_commands_are_input" {
    try testing.expect((try ok(&.{ "act", "type", "x" })).isInput());
    try testing.expect((try ok(&.{ "act", "click", "--name", "x" })).isInput());
    try testing.expect(!(try ok(&.{ "act", "press", "x" })).isInput());
    try testing.expect(!(try ok(&.{ "act", "focus", "1" })).isInput());
    try testing.expect(!(try ok(&.{ "act", "fill", "a", "b" })).isInput());
}

fn checkText(s: CheckState) ![]const u8 {
    const S = struct {
        var buf: [2048]u8 = undefined;
    };
    var w: Writer = .fixed(&S.buf);
    _ = try writeCheck(&w, s);
    return w.buffered();
}

test "check_lines" {
    var buf: [2048]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try testing.expect(try writeCheck(&w, .{ .host = "Terminal", .ax = true, .post = true, .screen = true, .listen = true, .locked = false }));
    try testing.expectEqualStrings("host app=\"Terminal\"\naccessibility yes\nscreen-recording yes\ninput-monitoring yes\nscreen unlocked\n", w.buffered());

    w = .fixed(&buf);
    try testing.expect(!try writeCheck(&w, .{ .host = "iTerm2", .ax = false, .post = false, .screen = false, .listen = false, .locked = true }));
    try testing.expectEqualStrings(
        \\host app="iTerm2"
        \\accessibility no: turn on "iTerm2" in System Settings > Privacy & Security > Accessibility (tree, find and act need it)
        \\screen-recording no: turn on "iTerm2" in System Settings > Privacy & Security > Screen Recording, then quit and reopen "iTerm2" (shot, hash, windows, snap, wait and text need it)
        \\input-monitoring no: turn on "iTerm2" in System Settings > Privacy & Security > Input Monitoring, then quit and reopen "iTerm2" if it stays off (only guard needs it)
        \\screen locked: act sends no pointer or keyboard input until it is unlocked
        \\
    , w.buffered());

    // Input Monitoring is guard's alone: off, and the answer is still yes
    w = .fixed(&buf);
    try testing.expect(try writeCheck(&w, .{ .host = "Terminal", .ax = true, .post = true, .screen = true, .listen = false, .locked = false }));
    try testing.expect(std.mem.find(u8, w.buffered(), "input-monitoring no: turn on \"Terminal\"") != null);

    // trusted for Accessibility but not for posting input: still off
    const half = try checkText(.{ .host = "Terminal", .ax = true, .post = false, .screen = true, .listen = true, .locked = false });
    try testing.expect(std.mem.find(u8, half, "accessibility no:") != null);

    const none = try checkText(.{ .host = null, .ax = false, .post = false, .screen = true, .listen = false, .locked = false });
    try testing.expect(std.mem.startsWith(u8, none, "host none: no app on this Mac started this process (ssh or launchd?)\n"));
    try testing.expect(std.mem.find(u8, none, "accessibility no: there is no app to turn on; run the agent from a terminal app on this Mac") != null);
    try testing.expect(std.mem.find(u8, none, "input-monitoring no: there is no app to turn on") != null);
}
