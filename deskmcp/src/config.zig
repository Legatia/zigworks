//! The desks file: which desktops there are, how each is reached, and
//! what may be done on it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const keys = @import("keys.zig");
const words = @import("words.zig");
const png = @import("png.zig");

pub const default_max_type = 200;
pub const most_max_type = 2000;
pub const default_actions_per_minute = 60;
pub const most_actions_per_minute = 600;

pub const Backend = enum {
    /// the headdesk CLI on this machine (Linux)
    headdesk,
    /// the headdesk CLI inside a Lima VM
    vm,
    /// headsight on the owner's own Mac
    mac,
};

pub const Desk = struct {
    name: []const u8,
    backend: Backend = .headdesk,
    /// The command deskmcp starts the desktop with, in words. Empty: a
    /// desktop the owner starts; deskmcp attaches to it by name.
    app: []const []const u8 = &.{},
    width: u32 = 1280,
    height: u32 = 800,
    sandbox: bool = true,
    /// The box's name; "" is the desktop's name.
    box: []const u8 = "",
    network: bool = true,
    frozen: bool = true,
    /// Start the app under dbus-run-session, so that it can describe itself.
    names: bool = true,
    /// Start Xwayland first, for an app that speaks X11 (`headdesk start --x11`).
    x11: bool = false,
    /// The keyboard layout the apps get, an XKB name ("": headdesk's own, us).
    layout: []const u8 = "",
    /// Where headdesk keeps its own recording ("": none), as the headdesk
    /// program sees it (inside the VM for backend vm).
    record: []const u8 = "",
    /// The headdesk or headsight program ("": by its name on PATH).
    program: []const u8 = "",
    /// The Lima instance (backend vm).
    vm: []const u8 = "",
    act: bool = false,
    max_type: u32 = default_max_type,
    actions_per_minute: u32 = default_actions_per_minute,
    allow: []const keys.Chord = &.{},

    pub fn boxName(d: *const Desk) []const u8 {
        return if (d.box.len > 0) d.box else d.name;
    }

    pub fn prog(d: *const Desk) []const u8 {
        if (d.program.len > 0) return d.program;
        return if (d.backend == .mac) "headsight" else "headdesk";
    }

    /// A desktop deskmcp starts and ends itself.
    pub fn starts(d: *const Desk) bool {
        return d.app.len > 0;
    }

    /// Frozen desktops are stepped; the Mac's screen is never frozen.
    pub fn isFrozen(d: *const Desk) bool {
        return d.frozen and d.backend != .mac;
    }
};

pub const Config = struct {
    /// Whether the acting tools say that a person has to be asked.
    ask: bool = true,
    /// The data folder: frames and the action log. "" until resolved.
    data: []const u8 = "",
    /// Whether actions are written to DATA/actions.log.
    log: bool = true,
    irreversible: []const words.Word = &.{},
    /// The limactl program ("": found by main).
    limactl: []const u8 = "",
    desks: []Desk = &.{},

    pub fn desk(c: *const Config, name: []const u8) ?*const Desk {
        for (c.desks) |*d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    pub fn index(c: *const Config, d: *const Desk) usize {
        return (@intFromPtr(d) - @intFromPtr(c.desks.ptr)) / @sizeOf(Desk);
    }

    pub fn anyAct(c: *const Config) bool {
        for (c.desks) |d| if (d.act) return true;
        return false;
    }

    /// Whether this Mac's own screen may be acted on: live sessions are there.
    pub fn anyMacAct(c: *const Config) bool {
        for (c.desks) |d| if (d.act and d.backend == .mac) return true;
        return false;
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    return parse(a, body, diag);
}

pub fn parse(a: Allocator, body: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, body, &bad) catch return fail(diag, bad, "not a section or key = value");
    var cfg: Config = .{ .irreversible = try words.parseList(a, words.default_list) };
    var desks: std.ArrayList(Desk) = .empty;
    var first_line: std.ArrayList(usize) = .empty;
    var backend_set: std.ArrayList(bool) = .empty;
    for (entries) |e| {
        if (eql(e.section, "deskmcp") and e.name.len == 0) {
            if (e.key.len == 0) continue;
            if (eql(e.key, "ask")) {
                cfg.ask = yesNo(e.value) orelse return fail(diag, e.line, "ask is yes or no");
            } else if (eql(e.key, "data")) {
                if (e.value.len == 0) return fail(diag, e.line, "data is a folder");
                cfg.data = e.value;
            } else if (eql(e.key, "log")) {
                cfg.log = yesNo(e.value) orelse return fail(diag, e.line, "log is yes (DATA/actions.log) or no");
            } else if (eql(e.key, "irreversible")) {
                cfg.irreversible = words.parseList(a, e.value) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return fail(diag, e.line, "irreversible is a list of words, with commas between; word* also takes its endings"),
                };
            } else if (eql(e.key, "limactl")) {
                if (e.value.len == 0) return fail(diag, e.line, "limactl is a program");
                cfg.limactl = e.value;
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[deskmcp] has no key called {s}", .{e.key}));
            continue;
        }
        if (!eql(e.section, "desk")) return fail(diag, e.line, "sections are [deskmcp] and [desk NAME]");
        if (!word(e.name)) return fail(diag, e.line, "a desktop is named in lower-case letters, digits and _: [desk gtk]");
        const i = for (desks.items, 0..) |x, k| {
            if (eql(x.name, e.name)) break k;
        } else blk: {
            try desks.append(a, .{ .name = e.name });
            try first_line.append(a, e.line);
            try backend_set.append(a, false);
            break :blk desks.items.len - 1;
        };
        const d = &desks.items[i];
        if (e.key.len == 0) continue;
        if (eql(e.key, "backend")) {
            d.backend = std.meta.stringToEnum(Backend, e.value) orelse return fail(diag, e.line, "backend is headdesk (this Linux machine), vm (a Lima VM) or mac (this Mac's own screen)");
            backend_set.items[i] = true;
        } else if (eql(e.key, "app")) {
            d.app = splitWords(a, e.value) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return fail(diag, e.line, "app is a command; a \" that opens has to close"),
            };
        } else if (eql(e.key, "size")) {
            const s = png.parseSize(e.value) orelse return fail(diag, e.line, "size is WIDTHxHEIGHT, from 64x64 to 8192x8192");
            d.width = s[0];
            d.height = s[1];
        } else if (eql(e.key, "sandbox")) {
            d.sandbox = yesNo(e.value) orelse return fail(diag, e.line, "sandbox is yes or no");
        } else if (eql(e.key, "box")) {
            if (!headdeskName(e.value)) return fail(diag, e.line, "a box is named in letters, digits, _, - and .");
            d.box = e.value;
        } else if (eql(e.key, "network")) {
            d.network = yesNo(e.value) orelse return fail(diag, e.line, "network is yes or no");
        } else if (eql(e.key, "frozen")) {
            d.frozen = yesNo(e.value) orelse return fail(diag, e.line, "frozen is yes or no");
        } else if (eql(e.key, "names")) {
            d.names = yesNo(e.value) orelse return fail(diag, e.line, "names is yes or no");
        } else if (eql(e.key, "x11")) {
            d.x11 = yesNo(e.value) orelse return fail(diag, e.line, "x11 is yes or no");
        } else if (eql(e.key, "layout")) {
            if (!layoutName(e.value)) return fail(diag, e.line, "layout is an XKB layout name, such as us, de or de(nodeadkeys)");
            d.layout = e.value;
        } else if (eql(e.key, "record")) {
            if (e.value.len == 0 or e.value[0] != '/') return fail(diag, e.line, "record is a folder, written from the root (/...)");
            d.record = e.value;
        } else if (eql(e.key, "program")) {
            if (e.value.len == 0) return fail(diag, e.line, "program is the headdesk or headsight program");
            d.program = e.value;
        } else if (eql(e.key, "vm")) {
            if (!headdeskName(e.value)) return fail(diag, e.line, "vm is the name of a Lima instance");
            d.vm = e.value;
        } else if (eql(e.key, "may")) {
            d.act = if (eql(e.value, "act")) true else if (eql(e.value, "look")) false else return fail(diag, e.line, "may is look (see the desktop) or act (see it, click and type)");
        } else if (eql(e.key, "max_type")) {
            d.max_type = number(e.value, 1, most_max_type) orelse return fail(diag, e.line, "max_type is the most characters one desk_type may carry, from 1 to 2000");
        } else if (eql(e.key, "actions_per_minute")) {
            d.actions_per_minute = number(e.value, 1, most_actions_per_minute) orelse return fail(diag, e.line, "actions_per_minute is from 1 to 600");
        } else if (eql(e.key, "allow_keys")) {
            var list: std.ArrayList(keys.Chord) = .empty;
            var it = std.mem.splitScalar(u8, e.value, ',');
            while (it.next()) |raw| {
                const part = std.mem.trim(u8, raw, " \t");
                if (part.len == 0) continue;
                const c = keys.parse(part) catch return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} is not a chord such as ctrl+alt+delete", .{part}));
                if (keys.guarded(&c) == null) return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} is not refused in the first place; allow_keys lists only chords that are", .{part}));
                try list.append(a, c);
            }
            d.allow = list.items;
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a desk has no key called {s}", .{e.key}));
    }
    for (desks.items, first_line.items) |d, line| {
        if (d.backend == .vm and d.vm.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is in a VM but names none: vm = INSTANCE (limactl list shows them)", .{d.name}));
        if (d.backend != .vm and d.vm.len > 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} names a vm but its backend is not vm", .{d.name}));
        if (d.backend == .mac and d.app.len > 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is this Mac's own screen: deskmcp starts no app there", .{d.name}));
        if (d.backend == .mac and d.record.len > 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is this Mac's own screen: headsight keeps no recording", .{d.name}));
        if (d.record.len > 0 and d.app.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s}: record is for a desktop deskmcp starts (app =)", .{d.name}));
        // headdesk takes both when it starts a desktop, and not after
        if (d.x11 and d.app.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s}: x11 is for a desktop deskmcp starts (app =)", .{d.name}));
        if (d.layout.len > 0 and d.app.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s}: layout is for a desktop deskmcp starts (app =)", .{d.name}));
    }
    if (desks.items.len == 0) return fail(diag, 0, "the file lists no desk");
    cfg.desks = desks.items;
    return cfg;
}

/// Splits a command into words at blanks. Double quotes keep blanks in a
/// word. Nothing else is special: no shell reads the line.
pub fn splitWords(a: Allocator, s: []const u8) ![]const []const u8 {
    var ws: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quoted = false;
    for (s) |c| {
        if (c == '"') {
            quoted = !quoted;
            in_word = true;
        } else if ((c == ' ' or c == '\t') and !quoted) {
            if (in_word) try ws.append(a, try cur.toOwnedSlice(a));
            in_word = false;
        } else {
            try cur.append(a, c);
            in_word = true;
        }
    }
    if (quoted) return error.OpenQuote;
    if (in_word) try ws.append(a, try cur.toOwnedSlice(a));
    if (ws.items.len == 0 or ws.items[0].len == 0) return error.NoCommand;
    return ws.items;
}

fn number(s: []const u8, least: u32, most: u32) ?u32 {
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (n >= least and n <= most) n else null;
}

fn yesNo(s: []const u8) ?bool {
    return if (eql(s, "yes")) true else if (eql(s, "no")) false else null;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

/// A name headdesk takes for a desktop or a box (and Lima for an instance).
fn headdeskName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32 or s[0] == '.' or s[0] == '-') return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    return true;
}

/// An XKB layout as headdesk's --layout takes it: us, de, de(nodeadkeys).
fn layoutName(s: []const u8) bool {
    if (s.len == 0 or s.len > 40 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '(' or c == ')')) return false;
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
    \\[deskmcp]
    \\irreversible = pay, delete*, send
    \\
    \\[desk gtk]
    \\app = env GSK_RENDERER=cairo gtk4-widget-factory
    \\size = 1024x700
    \\may = act
    \\allow_keys = ctrl+alt+delete
    \\
    \\[desk work]
    \\backend = vm
    \\vm = zigtest
    \\app = xterm
    \\x11 = yes
    \\layout = de(nodeadkeys)
    \\network = no
    \\program = /opt/headdesk/bin/headdesk
    \\
    \\[desk mine]
    \\backend = mac
    \\
;

test "the_example_reads_as_three_desks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const c = try parse(arena.allocator(), example, &d);
    try testing.expect(c.ask);
    try testing.expect(c.log);
    try testing.expectEqual(@as(usize, 3), c.irreversible.len);
    try testing.expectEqual(@as(usize, 3), c.desks.len);
    const gtk = c.desk("gtk").?;
    try testing.expect(gtk.act);
    try testing.expectEqual(config_backend(.headdesk), gtk.backend);
    try testing.expectEqual(@as(usize, 3), gtk.app.len);
    try testing.expectEqual(@as(u32, 1024), gtk.width);
    try testing.expect(gtk.sandbox and gtk.frozen and gtk.names and gtk.network);
    try testing.expectEqualStrings("gtk", gtk.boxName());
    try testing.expectEqualStrings("headdesk", gtk.prog());
    try testing.expectEqual(@as(usize, 1), gtk.allow.len);
    const work = c.desk("work").?;
    try testing.expect(!work.act);
    try testing.expect(!work.network);
    // xterm speaks X11: the desktop is started with Xwayland
    try testing.expect(work.x11 and !gtk.x11);
    try testing.expectEqualStrings("de(nodeadkeys)", work.layout);
    try testing.expectEqualStrings("", gtk.layout);
    try testing.expectEqualStrings("zigtest", work.vm);
    try testing.expectEqualStrings("/opt/headdesk/bin/headdesk", work.prog());
    const mine = c.desk("mine").?;
    try testing.expectEqualStrings("headsight", mine.prog());
    try testing.expect(!mine.isFrozen());
    try testing.expect(!mine.starts());
    try testing.expectEqual(@as(usize, 2), c.index(mine));
    try testing.expect(c.anyAct());
}

fn config_backend(b: Backend) Backend {
    return b;
}

test "looking_only_asking_and_the_default_words_are_the_defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const c = try parse(arena.allocator(), "[desk a]\n", &d);
    try testing.expect(!c.desks[0].act);
    try testing.expect(c.ask);
    try testing.expect(c.irreversible.len > 10);
    try testing.expect(words.match(c.irreversible, "Pay now") != null);
}

fn expectBad(body: []const u8, line: usize, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    try testing.expectError(error.BadConfig, parse(arena.allocator(), body, &d));
    if (line != d.line or std.mem.indexOf(u8, d.what, needle) == null) {
        std.debug.print("wanted line {d} \"{s}\", got line {d} \"{s}\"\n", .{ line, needle, d.line, d.what });
        return error.TestUnexpectedResult;
    }
}

test "a_wrong_file_says_where_and_why" {
    try expectBad("", 0, "lists no desk");
    try expectBad("[desk Gtk]\n", 1, "lower-case");
    try expectBad("[desk a]\nbackend = wayland\n", 2, "backend is headdesk");
    try expectBad("[desk a]\nbackend = vm\n", 1, "names none");
    try expectBad("[desk a]\nvm = x\n", 1, "its backend is not vm");
    try expectBad("[desk a]\nbackend = mac\napp = xterm\n", 1, "starts no app there");
    try expectBad("[desk a]\nrecord = /tmp/r\n", 1, "record is for a desktop deskmcp starts");
    try expectBad("[desk a]\nrecord = rec\n", 2, "written from the root");
    try expectBad("[desk a]\napp = \"x\n", 2, "has to close");
    try expectBad("[desk a]\nsize = 10x10\n", 2, "from 64x64");
    try expectBad("[desk a]\nmay = everything\n", 2, "may is look");
    try expectBad("[desk a]\nmax_type = 2001\n", 2, "from 1 to 2000");
    try expectBad("[desk a]\nallow_keys = ctrl+c\n", 2, "not refused in the first place");
    try expectBad("[desk a]\npassword = x\n", 2, "no key called password");
    try expectBad("[deskmcp]\nirreversible = pay-now\n", 2, "a list of words");
    try expectBad("[deskmcp]\nshell = yes\n", 2, "no key called shell");
    try expectBad("[hosts]\nx = y\n", 1, "sections are");
    try expectBad("[desk a]\nbox = a/b\n", 2, "a box is named");
    try expectBad("[desk a]\napp = xterm\nx11 = maybe\n", 3, "x11 is yes or no");
    try expectBad("[desk a]\nx11 = yes\n", 1, "x11 is for a desktop deskmcp starts");
    try expectBad("[desk a]\nbackend = mac\nlayout = de\n", 1, "layout is for a desktop deskmcp starts");
    try expectBad("[desk a]\napp = xterm\nlayout = --x11\n", 3, "layout is an XKB layout name");
    try expectBad("[desk a]\napp = xterm\nlayout = de us\n", 3, "layout is an XKB layout name");
}
