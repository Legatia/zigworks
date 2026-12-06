//! What apps on the Mac say about themselves through Accessibility, as
//! headdesk shows what Linux apps say over AT-SPI: things by role and
//! name, where each one is, and which one a name means. Pure: the walk of
//! the apps is in src/mac/hands.m and hands its findings over as `Raw`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Points, global, origin top left of the main display.
pub const PtRect = struct { x: f64 = 0, y: f64 = 0, w: f64 = 0, h: f64 = 0 };
/// Pixels of the main display, as `headsight shot` writes them.
pub const Rect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

/// One thing as the walk found it.
pub const Raw = struct {
    role: []const u8,
    subrole: []const u8 = "",
    title: []const u8 = "",
    desc: []const u8 = "",
    value: ?[]const u8 = null,
    value_num: ?f64 = null,
    /// The title or value of the thing that labels this one.
    label: []const u8 = "",
    frame: ?PtRect = null,
    enabled: ?bool = null,
    focused: ?bool = null,
    selected: ?bool = null,
    expanded: ?bool = null,
    minimized: ?bool = null,
    /// 1 an app, 2 a window or menu bar of it, and so on.
    depth: u32,
    pid: i32 = 0,
    /// Apps only: hidden (cmd+h), or did not answer.
    hidden: bool = false,
    silent: bool = false,
    handle: ?*anyopaque = null,
};

pub const State = struct {
    pub const focused: u8 = 1;
    pub const checked: u8 = 2;
    pub const selected: u8 = 4;
    pub const expanded: u8 = 8;
    pub const editable: u8 = 16;
    pub const disabled: u8 = 32;
};

pub const Node = struct {
    role: []const u8,
    name: []const u8,
    text: []const u8 = "",
    rect: Rect = .{},
    pt: PtRect = .{},
    has_rect: bool = false,
    states: u8 = 0,
    depth: u32,
    /// The index of the window (or menu bar) this one is in; an app's own.
    top: usize,
    /// The window server's id of that window, 0 if none.
    window: u32 = 0,
    shown: bool = false,
    pid: i32 = 0,
    silent: bool = false,
    handle: ?*anyopaque = null,

    pub fn is(n: Node, bit: u8) bool {
        return n.states & bit != 0;
    }

    /// The point to click: the middle, in pixels.
    pub fn center(n: Node) [2]i32 {
        return .{ n.rect.x + @divTrunc(n.rect.w, 2), n.rect.y + @divTrunc(n.rect.h, 2) };
    }
};

/// The main display: pixels per point, and its size in pixels.
pub const Display = struct { scale: f64, w: i32, h: i32 };

/// A window as the window server lists it (no permission needed).
pub const CgWin = struct { id: u32, pid: i32, layer: i32, frame: PtRect };

/// Normal, floating and panel windows; not the Dock, the menu bar or
/// status items (layers from the Dock's, 20, up).
pub fn listedLayer(layer: i32) bool {
    return layer >= 0 and layer < 20;
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) <= 2;
}

/// The id of the frontmost listed window of `pid` with frame `f` (within
/// 2 points), or 0.
pub fn matchWindow(wins: []const CgWin, pid: i32, f: PtRect) u32 {
    for (wins) |w| {
        if (w.pid != pid or !listedLayer(w.layer)) continue;
        if (near(w.frame.x, f.x) and near(w.frame.y, f.y) and near(w.frame.w, f.w) and near(w.frame.h, f.h)) return w.id;
    }
    return 0;
}

/// The id of the frontmost listed window under the pixel x,y, or 0.
/// `wins` are front to back.
pub fn windowAt(wins: []const CgWin, d: Display, x: i32, y: i32) u32 {
    const fx = (@as(f64, @floatFromInt(x)) + 0.5) / d.scale;
    const fy = (@as(f64, @floatFromInt(y)) + 0.5) / d.scale;
    for (wins) |w| {
        if (!listedLayer(w.layer)) continue;
        if (fx >= w.frame.x and fy >= w.frame.y and fx < w.frame.x + w.frame.w and fy < w.frame.y + w.frame.h) return w.id;
    }
    return 0;
}

/// "AXPopUpButton" as "pop up button", "AXURLField" as "url field".
/// Anything not starting with "AX" stays as it is.
pub fn roleWords(gpa: Allocator, ax: []const u8) ![]const u8 {
    if (ax.len < 3 or !std.mem.startsWith(u8, ax, "AX")) return ax;
    const s = ax[2..];
    var out: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        if (i > 0 and std.ascii.isUpper(c)) {
            const prev_lower = std.ascii.isLower(s[i - 1]) or std.ascii.isDigit(s[i - 1]);
            const next_lower = i + 1 < s.len and std.ascii.isLower(s[i + 1]);
            if (prev_lower or (std.ascii.isUpper(s[i - 1]) and next_lower)) try out.append(gpa, ' ');
        }
        try out.append(gpa, std.ascii.toLower(c));
    }
    return out.items;
}

/// A role as --role gives it: "AXButton" is "button".
pub fn roleWanted(gpa: Allocator, r: []const u8) ![]const u8 {
    return roleWords(gpa, r);
}

/// Control characters as spaces, trimmed, at most 200 bytes and not cut
/// in the middle of a character.
pub fn clean(gpa: Allocator, s: []const u8) ![]const u8 {
    var end = @min(s.len, 200);
    if (end < s.len) {
        // back to the start of the character the cut falls in
        while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    }
    const out = try gpa.alloc(u8, end);
    for (s[0..end], out) |c, *o| o.* = if (c < 0x20 or c == 0x7f) ' ' else c;
    return std.mem.trim(u8, out, " ");
}

/// Roles that only hold other things: left out of `tree` when unnamed.
pub fn isContainer(role: []const u8) bool {
    const plain = [_][]const u8{ "", "group", "scroll area", "split group", "layout area", "layout item", "unknown", "splitter", "matte", "grow area" };
    for (plain) |p| if (std.mem.eql(u8, role, p)) return true;
    return false;
}

fn meets(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

fn px(v: f64, scale: f64) i32 {
    const r = @round(v * scale);
    return @intFromFloat(std.math.clamp(r, -1e9, 1e9));
}

fn oneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn fromRaw(gpa: Allocator, r: Raw, d: Display) !Node {
    var n = Node{ .role = try roleWords(gpa, r.role), .name = "", .depth = r.depth, .top = 0, .pid = r.pid, .silent = r.silent, .handle = r.handle };
    const secure = std.mem.eql(u8, r.subrole, "AXSecureTextField");
    const static = std.mem.eql(u8, r.role, "AXStaticText");
    const value: []const u8 = if (secure) "" else r.value orelse "";
    const name_src = if (r.title.len > 0) r.title else if (r.desc.len > 0) r.desc else if (r.label.len > 0) r.label else if (static) value else "";
    n.name = try clean(gpa, name_src);
    if (!static) {
        const t = try clean(gpa, value);
        if (!std.mem.eql(u8, t, n.name)) n.text = t;
    }
    if (r.frame) |f| {
        n.pt = f;
        n.rect = .{ .x = px(f.x, d.scale), .y = px(f.y, d.scale), .w = px(f.w, d.scale), .h = px(f.h, d.scale) };
        n.has_rect = n.rect.w > 0 and n.rect.h > 0;
    }
    if (r.focused orelse false) n.states |= State.focused;
    const checkable = oneOf(r.role, &.{ "AXCheckBox", "AXRadioButton" }) or oneOf(r.subrole, &.{ "AXSwitch", "AXToggle" });
    if (checkable and (r.value_num orelse 0) == 1) n.states |= State.checked;
    if (r.selected orelse false) n.states |= State.selected;
    if (r.expanded orelse false) n.states |= State.expanded;
    if (oneOf(r.role, &.{ "AXTextField", "AXTextArea", "AXComboBox" })) n.states |= State.editable;
    if (!(r.enabled orelse true)) n.states |= State.disabled;
    return n;
}

/// The things as a flat list, depth first, with their windows and what is
/// on screen: a thing is when it has a size, meets the main display and
/// the window it is in, its window is not minimised, its app not hidden,
/// and what it is in is on screen.
pub fn build(gpa: Allocator, raws: []const Raw, wins: []const CgWin, d: Display) ![]Node {
    const nodes = try gpa.alloc(Node, raws.len);
    const screen = Rect{ .x = 0, .y = 0, .w = d.w, .h = d.h };
    var parents: [64]usize = undefined;
    for (raws, 0..) |r, i| {
        var n = try fromRaw(gpa, r, d);
        const depth = @min(r.depth, 63);
        const parent: ?usize = if (depth >= 2) parents[depth - 1] else null;
        parents[depth] = i;
        if (depth <= 2 or parent == null) {
            n.top = i;
        } else n.top = nodes[parent.?].top;
        if (depth == 2 and std.mem.eql(u8, r.role, "AXWindow")) n.window = matchWindow(wins, r.pid, n.pt);
        if (depth > 2) n.window = nodes[n.top].window;
        const parent_shown = if (parent) |p| nodes[p].shown else true;
        n.shown = switch (depth) {
            0, 1 => !r.hidden and !r.silent,
            2 => parent_shown and n.has_rect and !(r.minimized orelse false) and meets(n.rect, screen),
            else => parent_shown and n.has_rect and meets(n.rect, screen) and (!nodes[n.top].has_rect or meets(n.rect, nodes[n.top].rect)),
        };
        nodes[i] = n;
    }
    return nodes;
}

pub const Fit = enum(u8) { same = 0, same_but_case = 1, holds = 2, none = 3 };

/// How well a name fits what was asked for; lower is better.
pub fn fit(name: []const u8, wanted: []const u8) Fit {
    if (wanted.len == 0) return .none;
    if (std.mem.eql(u8, name, wanted)) return .same;
    if (std.ascii.eqlIgnoreCase(name, wanted)) return .same_but_case;
    if (std.ascii.findIgnoreCase(name, wanted) != null) return .holds;
    return .none;
}

/// The index of the thing `i` is directly in, if any.
pub fn parentOf(nodes: []const Node, i: usize) ?usize {
    const d = nodes[i].depth;
    if (d <= 1) return null;
    var j = i;
    while (j > 0) {
        j -= 1;
        if (nodes[j].depth == d - 1) return j;
        if (nodes[j].depth < d - 1) return null;
    }
    return null;
}

pub const Pick = struct { index: usize, fit: Fit };

/// The things on screen called `text` (and of role `role`), the best fits
/// first. A label inside a button of the same name is the button. With
/// an empty `text`, every thing of the role.
pub fn pick(gpa: Allocator, nodes: []const Node, text: []const u8, role_in: ?[]const u8) ![]Pick {
    const role: ?[]const u8 = if (role_in) |r| try roleWanted(gpa, r) else null;
    var found: std.ArrayList(Pick) = .empty;
    for ([_]Fit{ .same, .same_but_case, .holds }) |want| {
        for (nodes, 0..) |n, i| {
            if (n.depth < 2 or !n.shown) continue;
            if (role) |r| if (fit(n.role, r) == .none) continue;
            if (text.len == 0) {
                if (role == null or want != .same) continue;
                try found.append(gpa, .{ .index = i, .fit = .same });
                continue;
            }
            const by_name = fit(n.name, text);
            const by_text = if (n.text.len > 0) fit(n.text, text) else Fit.none;
            const best = if (@intFromEnum(by_text) < @intFromEnum(by_name)) by_text else by_name;
            if (best != want) continue;
            // inside something that fits as well: that is the thing
            var inside = false;
            var up = parentOf(nodes, i);
            while (up) |pi| : (up = parentOf(nodes, pi)) {
                const pn = nodes[pi];
                if (pn.depth >= 2 and pn.shown and @intFromEnum(fit(pn.name, text)) <= @intFromEnum(want)) {
                    if (role == null or fit(pn.role, role.?) != .none) inside = true;
                }
            }
            if (inside) continue;
            // an app may list one thing twice
            const twice = for (found.items) |f| {
                const o = nodes[f.index];
                if (std.mem.eql(u8, o.role, n.role) and std.mem.eql(u8, o.name, n.name) and std.meta.eql(o.rect, n.rect)) break true;
            } else false;
            if (twice) continue;
            try found.append(gpa, .{ .index = i, .fit = want });
        }
    }
    return found.items;
}

pub const One = union(enum) {
    one: usize,
    none,
    /// The best fits, all equally good.
    several: []const usize,
    /// --nth was past the end; how many there are.
    nth_past: usize,
};

/// The one thing meant: the only best fit, or the `nth` (from 1) as
/// `find` lists them.
pub fn pickOne(gpa: Allocator, nodes: []const Node, text: []const u8, role: ?[]const u8, nth: ?usize) !One {
    const all = try pick(gpa, nodes, text, role);
    if (all.len == 0) return .none;
    if (nth) |k| {
        if (k == 0 or k > all.len) return .{ .nth_past = all.len };
        return .{ .one = all[k - 1].index };
    }
    var best: usize = 0;
    for (all) |p| best += @intFromBool(p.fit == all[0].fit);
    if (best == 1) return .{ .one = all[0].index };
    const idx = try gpa.alloc(usize, best);
    for (all[0..best], idx) |p, *x| x.* = p.index;
    return .{ .several = idx };
}

/// `ROLE "NAME" text="…" at=X,Y size=WxH window=ID states`, as headdesk.
pub fn describe(w: *Writer, n: Node) !void {
    try w.print("{s} \"{s}\"", .{ if (n.role.len > 0) n.role else "thing", n.name });
    if (n.text.len > 0) try w.print(" text=\"{s}\"", .{n.text});
    if (n.has_rect) {
        try w.print(" at={d},{d} size={d}x{d}", .{ n.rect.x, n.rect.y, n.rect.w, n.rect.h });
        if (n.window != 0) try w.print(" window={d}", .{n.window});
    }
    const words = [_]struct { u8, []const u8 }{
        .{ State.focused, " focused" },   .{ State.checked, " checked" },   .{ State.selected, " selected" },
        .{ State.expanded, " expanded" }, .{ State.editable, " editable" }, .{ State.disabled, " disabled" },
    };
    for (words) |x| if (n.is(x[0])) try w.writeAll(x[1]);
}

/// The tree as headdesk prints it: an `app` line per app, then its things
/// indented by the things above them that were printed. Unnamed
/// containers are left out (their things move up), and without `all`
/// what is not on screen.
pub fn writeTree(w: *Writer, nodes: []const Node, all: bool) !void {
    var level: [64]u32 = @splat(0);
    var hidden_below: u32 = 0;
    for (nodes) |n| {
        const d = @max(1, @min(n.depth, 62));
        if (hidden_below != 0 and d > hidden_below) continue;
        hidden_below = 0;
        if (d == 1) {
            if (n.silent) {
                try w.print("app \"{s}\" does not answer\n", .{n.name});
                hidden_below = 1;
                continue;
            }
            if (!all and !n.shown) {
                try w.print("app \"{s}\" is hidden (--all lists its things)\n", .{n.name});
                hidden_below = 1;
                continue;
            }
            level[1] = 1;
            try w.print("app \"{s}\"\n", .{n.name});
            continue;
        }
        if (!all and !n.shown) {
            hidden_below = d;
            continue;
        }
        const plain = n.name.len == 0 and n.text.len == 0 and isContainer(n.role);
        level[d] = level[d - 1] + @intFromBool(!plain);
        if (plain) continue;
        const indent: [128]u8 = @splat(' ');
        try w.writeAll(indent[0..@min(indent.len, (level[d] - 1) * 2)]);
        try describe(w, n);
        try w.writeAll("\n");
    }
}

/// `find`'s lines: the point to click, then the thing.
pub fn writeFind(w: *Writer, nodes: []const Node, picks: []const Pick) !void {
    for (picks) |p| {
        const n = nodes[p.index];
        if (n.has_rect) {
            const c = n.center();
            try w.print("click={d},{d} ", .{ c[0], c[1] });
        }
        try describe(w, n);
        try w.writeAll("\n");
    }
}

// ---- tests ----

const testing = std.testing;

const disp = Display{ .scale = 2, .w = 3024, .h = 1964 };

/// TextEdit in front with a window and its menu bar; Notes hidden.
const sample = [_]Raw{
    .{ .role = "AXApplication", .title = "TextEdit", .depth = 1, .pid = 10 },
    .{ .role = "AXWindow", .title = "Untitled", .frame = .{ .x = 100, .y = 50, .w = 800, .h = 600 }, .depth = 2, .pid = 10, .minimized = false },
    .{ .role = "AXButton", .title = "Save", .frame = .{ .x = 120, .y = 600, .w = 80, .h = 30 }, .depth = 3, .pid = 10, .enabled = true },
    .{ .role = "AXStaticText", .value = "Save", .frame = .{ .x = 130, .y = 605, .w = 40, .h = 20 }, .depth = 4, .pid = 10 },
    .{ .role = "AXTextField", .desc = "Name", .value = "draft\none", .frame = .{ .x = 120, .y = 100, .w = 300, .h = 24 }, .depth = 3, .pid = 10, .focused = true },
    .{ .role = "AXGroup", .frame = .{ .x = 110, .y = 200, .w = 400, .h = 300 }, .depth = 3, .pid = 10 },
    .{ .role = "AXButton", .title = "Save As…", .frame = .{ .x = 120, .y = 210, .w = 90, .h = 30 }, .depth = 4, .pid = 10 },
    .{ .role = "AXCheckBox", .title = "Bold", .value_num = 1, .frame = .{ .x = 120, .y = 250, .w = 60, .h = 20 }, .depth = 4, .pid = 10 },
    .{ .role = "AXButton", .title = "Scrolled", .frame = .{ .x = 120, .y = 900, .w = 80, .h = 30 }, .depth = 4, .pid = 10 },
    .{ .role = "AXButton", .title = "Off", .enabled = false, .frame = .{ .x = 300, .y = 250, .w = 60, .h = 20 }, .depth = 4, .pid = 10 },
    .{ .role = "AXTextField", .subrole = "AXSecureTextField", .title = "Password", .value = "hunter2", .frame = .{ .x = 120, .y = 140, .w = 300, .h = 24 }, .depth = 3, .pid = 10 },
    .{ .role = "AXMenuBar", .frame = .{ .x = 0, .y = 0, .w = 1512, .h = 24 }, .depth = 2, .pid = 10 },
    .{ .role = "AXMenuBarItem", .title = "File", .frame = .{ .x = 60, .y = 0, .w = 40, .h = 24 }, .depth = 3, .pid = 10, .selected = false },
    .{ .role = "AXApplication", .title = "Notes", .depth = 1, .pid = 20, .hidden = true },
    .{ .role = "AXWindow", .title = "Notes", .frame = .{ .x = 0, .y = 30, .w = 500, .h = 500 }, .depth = 2, .pid = 20 },
    .{ .role = "AXButton", .title = "Save", .frame = .{ .x = 10, .y = 40, .w = 80, .h = 30 }, .depth = 3, .pid = 20 },
};

const sample_wins = [_]CgWin{
    .{ .id = 900, .pid = 99, .layer = 25, .frame = .{ .x = 0, .y = 0, .w = 1512, .h = 982 } }, // a panel above the Dock level
    .{ .id = 77, .pid = 10, .layer = 0, .frame = .{ .x = 100.4, .y = 49.6, .w = 800, .h = 600 } },
    .{ .id = 78, .pid = 10, .layer = 0, .frame = .{ .x = 100, .y = 50, .w = 800, .h = 600 } },
    .{ .id = 12, .pid = 30, .layer = 0, .frame = .{ .x = 0, .y = 0, .w = 1000, .h = 900 } },
};

fn sampleNodes(arena: Allocator) ![]Node {
    return build(arena, &sample, &sample_wins, disp);
}

fn printed(comptime f: anytype, args: anytype) ![]const u8 {
    const S = struct {
        var buf: [4096]u8 = undefined;
    };
    var w: Writer = .fixed(&S.buf);
    try @call(.auto, f, .{&w} ++ args);
    return w.buffered();
}

test "roles_are_macos_roles_in_words" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("button", try roleWords(a, "AXButton"));
    try testing.expectEqualStrings("text field", try roleWords(a, "AXTextField"));
    try testing.expectEqualStrings("pop up button", try roleWords(a, "AXPopUpButton"));
    try testing.expectEqualStrings("menu bar item", try roleWords(a, "AXMenuBarItem"));
    try testing.expectEqualStrings("url field", try roleWords(a, "AXURLField"));
    try testing.expectEqualStrings("", try roleWords(a, ""));
    try testing.expectEqualStrings("custom thing", try roleWords(a, "custom thing"));
    // --role takes both forms
    try testing.expectEqualStrings("button", try roleWanted(a, "AXButton"));
    try testing.expectEqualStrings("push button", try roleWanted(a, "push button"));
}

test "names_and_texts_are_cleaned_and_cut" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a b", try clean(a, " a\nb\t"));
    const long: [300]u8 = @splat('x');
    try testing.expectEqual(@as(usize, 200), (try clean(a, &long)).len);
    // not in the middle of a character: 199 x and then a two-byte é
    const mixed = @as([199]u8, @splat('x')) ++ "éé".*;
    try testing.expectEqual(@as(usize, 199), (try clean(a, &mixed)).len);
}

test "a_thing_gets_its_name_text_place_states_and_window" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const n = try sampleNodes(arena.allocator());
    try testing.expectEqual(sample.len, n.len);
    try testing.expectEqualStrings("application", n[0].role);
    try testing.expectEqualStrings("TextEdit", n[0].name);
    // the window: pixels, matched to the frontmost window of that pid and frame
    try testing.expectEqual(Rect{ .x = 200, .y = 100, .w = 1600, .h = 1200 }, n[1].rect);
    try testing.expectEqual(@as(u32, 77), n[1].window);
    try testing.expectEqual(@as(u32, 77), n[2].window);
    try testing.expectEqual(@as(usize, 1), n[2].top);
    // static text is named by its value
    try testing.expectEqualStrings("Save", n[3].name);
    try testing.expectEqualStrings("", n[3].text);
    // a field: name from the description, text from the value
    try testing.expectEqualStrings("Name", n[4].name);
    try testing.expectEqualStrings("draft one", n[4].text);
    try testing.expect(n[4].is(State.focused) and n[4].is(State.editable));
    try testing.expect(n[7].is(State.checked));
    try testing.expect(n[9].is(State.disabled));
    try testing.expect(!n[2].is(State.disabled));
    // a secure field's value is never kept
    try testing.expectEqualStrings("", n[10].text);
    try testing.expect(n[10].is(State.editable));
    // the menu bar is in no window
    try testing.expectEqual(@as(u32, 0), n[12].window);
}

test "what_is_on_screen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const n = try sampleNodes(arena.allocator());
    try testing.expect(n[0].shown and n[1].shown and n[2].shown and n[12].shown);
    // below the window's frame: scrolled out of view
    try testing.expect(!n[8].shown);
    // a hidden app and all in it
    try testing.expect(!n[13].shown and !n[14].shown and !n[15].shown);
}

test "a_minimised_window_and_all_in_it_are_not_on_screen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raws = [_]Raw{
        .{ .role = "AXApplication", .title = "A", .depth = 1, .pid = 1 },
        .{ .role = "AXWindow", .title = "W", .minimized = true, .frame = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .depth = 2, .pid = 1 },
        .{ .role = "AXButton", .title = "B", .frame = .{ .x = 10, .y = 10, .w = 10, .h = 10 }, .depth = 3, .pid = 1 },
        .{ .role = "AXWindow", .title = "Far", .frame = .{ .x = 5000, .y = 0, .w = 100, .h = 100 }, .depth = 2, .pid = 1 },
    };
    const n = try build(arena.allocator(), &raws, &.{}, disp);
    try testing.expect(!n[1].shown and !n[2].shown);
    // off the main display
    try testing.expect(!n[3].shown);
}

test "windows_by_pid_and_frame_frontmost_first" {
    try testing.expectEqual(@as(u32, 77), matchWindow(&sample_wins, 10, .{ .x = 100, .y = 50, .w = 800, .h = 600 }));
    try testing.expectEqual(@as(u32, 77), matchWindow(&sample_wins, 10, .{ .x = 101.5, .y = 51, .w = 799, .h = 601 }));
    try testing.expectEqual(@as(u32, 0), matchWindow(&sample_wins, 10, .{ .x = 104, .y = 50, .w = 800, .h = 600 }));
    try testing.expectEqual(@as(u32, 0), matchWindow(&sample_wins, 11, .{ .x = 100, .y = 50, .w = 800, .h = 600 }));
    try testing.expect(listedLayer(0) and listedLayer(3) and !listedLayer(20) and !listedLayer(-1));
}

test "the_window_under_a_point" {
    // pixels: 300,200 is the point 150,100, inside window 77 (in front of 12)
    try testing.expectEqual(@as(u32, 77), windowAt(&sample_wins, disp, 300, 200));
    // outside 77, inside 12; the panel above the Dock level does not count
    try testing.expectEqual(@as(u32, 12), windowAt(&sample_wins, disp, 10, 10));
    try testing.expectEqual(@as(u32, 0), windowAt(&sample_wins, disp, 3020, 1960));
}

test "fits" {
    try testing.expectEqual(Fit.same, fit("Save", "Save"));
    try testing.expectEqual(Fit.same_but_case, fit("Save", "SAVE"));
    try testing.expectEqual(Fit.holds, fit("Save As…", "save"));
    try testing.expectEqual(Fit.none, fit("Open", "save"));
    try testing.expectEqual(Fit.none, fit("Open", ""));
}

test "find_ranks_best_fits_first_and_counts_a_label_as_its_button" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try sampleNodes(a);
    const p = try pick(a, n, "save", null);
    // "Save" (same but case) before "Save As…" (holds); the label inside
    // the button is the button; the hidden app's Save is not on screen
    try testing.expectEqual(@as(usize, 2), p.len);
    try testing.expectEqual(@as(usize, 2), p[0].index);
    try testing.expectEqual(Fit.same_but_case, p[0].fit);
    try testing.expectEqual(@as(usize, 6), p[1].index);
    // --role narrows, in either form
    const b = try pick(a, n, "", "AXCheckBox");
    try testing.expectEqual(@as(usize, 1), b.len);
    try testing.expectEqual(@as(usize, 7), b[0].index);
    try testing.expectEqual(@as(usize, 0), (try pick(a, n, "Save", "menu")).len);
    // a field's text counts too
    try testing.expectEqual(@as(usize, 4), (try pick(a, n, "draft", null))[0].index);
    try testing.expectEqual(@as(usize, 0), (try pick(a, n, "Scrolled", null)).len);
}

test "an_app_that_lists_one_thing_twice_gives_one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raws = [_]Raw{
        .{ .role = "AXApplication", .title = "A", .depth = 1, .pid = 1 },
        .{ .role = "AXWindow", .title = "W", .frame = .{ .x = 0, .y = 0, .w = 500, .h = 500 }, .depth = 2, .pid = 1 },
        .{ .role = "AXButton", .title = "OK", .frame = .{ .x = 10, .y = 10, .w = 50, .h = 20 }, .depth = 3, .pid = 1 },
        .{ .role = "AXButton", .title = "OK", .frame = .{ .x = 10, .y = 10, .w = 50, .h = 20 }, .depth = 3, .pid = 1 },
        .{ .role = "AXButton", .title = "OK", .frame = .{ .x = 100, .y = 10, .w = 50, .h = 20 }, .depth = 3, .pid = 1 },
    };
    const a = arena.allocator();
    const n = try build(a, &raws, &.{}, disp);
    try testing.expectEqual(@as(usize, 2), (try pick(a, n, "OK", null)).len);
}

test "the_one_thing_meant" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try sampleNodes(a);
    try testing.expectEqual(One{ .one = 2 }, try pickOne(a, n, "Save", null, null));
    try testing.expectEqual(One{ .one = 6 }, try pickOne(a, n, "Save", null, 2));
    try testing.expectEqual(One{ .nth_past = 2 }, try pickOne(a, n, "Save", null, 3));
    try testing.expectEqual(One.none, try pickOne(a, n, "Nothing like it", null, null));
    // two equally good: listed, nothing chosen
    const s = try pickOne(a, n, "", "button", null);
    try testing.expectEqual(@as(usize, 3), s.several.len);
    try testing.expectEqual(One{ .one = 7 }, try pickOne(a, n, "", "check box", null));
}

test "a_thing_line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const n = try sampleNodes(arena.allocator());
    try testing.expectEqualStrings("button \"Save\" at=240,1200 size=160x60 window=77", try printed(describe, .{n[2]}));
    try testing.expectEqualStrings("text field \"Name\" text=\"draft one\" at=240,200 size=600x48 window=77 focused editable", try printed(describe, .{n[4]}));
    try testing.expectEqualStrings("check box \"Bold\" at=240,500 size=120x40 window=77 checked", try printed(describe, .{n[7]}));
    try testing.expectEqualStrings("button \"Off\" at=600,500 size=120x40 window=77 disabled", try printed(describe, .{n[9]}));
    try testing.expectEqualStrings("menu bar item \"File\" at=120,0 size=80x48", try printed(describe, .{n[12]}));
    const bare = Node{ .role = "", .name = "x", .depth = 3, .top = 0 };
    try testing.expectEqualStrings("thing \"x\"", try printed(describe, .{bare}));
}

test "find_lines_have_the_point_to_click" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try sampleNodes(a);
    const p = try pick(a, n, "save", null);
    try testing.expectEqualStrings(
        "click=320,1230 button \"Save\" at=240,1200 size=160x60 window=77\n" ++
            "click=330,450 button \"Save As…\" at=240,420 size=180x60 window=77\n",
        try printed(writeFind, .{ n, p }),
    );
}

test "the_tree_as_text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const n = try sampleNodes(arena.allocator());
    // the unnamed group is left out and its things move up; what is not
    // on screen and the hidden app are left out
    try testing.expectEqualStrings(
        \\app "TextEdit"
        \\  window "Untitled" at=200,100 size=1600x1200 window=77
        \\    button "Save" at=240,1200 size=160x60 window=77
        \\      static text "Save" at=260,1210 size=80x40 window=77
        \\    text field "Name" text="draft one" at=240,200 size=600x48 window=77 focused editable
        \\    button "Save As…" at=240,420 size=180x60 window=77
        \\    check box "Bold" at=240,500 size=120x40 window=77 checked
        \\    button "Off" at=600,500 size=120x40 window=77 disabled
        \\    text field "Password" at=240,280 size=600x48 window=77 editable
        \\  menu bar "" at=0,0 size=3024x48
        \\    menu bar item "File" at=120,0 size=80x48
        \\app "Notes" is hidden (--all lists its things)
        \\
    , try printed(writeTree, .{ n, false }));
    const all = try printed(writeTree, .{ n, true });
    try testing.expect(std.mem.find(u8, all, "button \"Scrolled\"") != null);
    try testing.expect(std.mem.find(u8, all, "app \"Notes\"") != null);
}

test "an_app_that_does_not_answer_says_so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raws = [_]Raw{.{ .role = "AXApplication", .title = "Stuck", .depth = 1, .pid = 5, .silent = true }};
    const n = try build(arena.allocator(), &raws, &.{}, disp);
    try testing.expectEqualStrings("app \"Stuck\" does not answer\n", try printed(writeTree, .{ n, false }));
}

test "containers" {
    try testing.expect(isContainer("group"));
    try testing.expect(isContainer("scroll area"));
    try testing.expect(isContainer(""));
    try testing.expect(!isContainer("button"));
    try testing.expect(!isContainer("menu bar"));
}
