//! headdesk's answers, read: its window lines, the lines of `tree` and
//! `find`, and a hash. headsight answers in the same words.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn holds(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    pub fn area(r: Rect) i64 {
        return @as(i64, r.w) * @as(i64, r.h);
    }
};

/// `window 2 popup at=20,60 size=120x80 parent=1 keyboard app=x title="t"`
pub const Window = struct {
    n: u32,
    kind: []const u8,
    rect: Rect,
    keyboard: bool = false,
    title: []const u8 = "",
    /// headsight: the app the window is of.
    app: []const u8 = "",
};

pub fn parseWindows(a: Allocator, text: []const u8) ![]Window {
    var out: std.ArrayList(Window) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        // headsight: id=N app="..." title="..." size=WxH at=X,Y
        if (std.mem.startsWith(u8, line, "id=")) {
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
            var w: Window = .{ .n = std.fmt.parseInt(u32, line[3..sp], 10) catch continue, .kind = "window", .rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
            if (std.mem.lastIndexOf(u8, line, " size=")) |s| {
                const end = std.mem.indexOfScalarPos(u8, line, s + 1, ' ') orelse line.len;
                if (size(line[s + 6 .. end])) |z| {
                    w.rect.w = z[0];
                    w.rect.h = z[1];
                }
            }
            if (std.mem.lastIndexOf(u8, line, " at=")) |s| {
                const end = std.mem.indexOfScalarPos(u8, line, s + 1, ' ') orelse line.len;
                if (point(line[s + 4 .. end])) |p| {
                    w.rect.x = p[0];
                    w.rect.y = p[1];
                }
            }
            if (std.mem.indexOf(u8, line, " title=\"")) |t| {
                const rest = line[t + 8 ..];
                w.title = rest[0 .. std.mem.lastIndexOf(u8, rest, "\" size=") orelse rest.len];
                // the app stands before the title, in quotes too
                if (std.mem.indexOf(u8, line[0..t], " app=\"")) |p| w.app = std.mem.trimEnd(u8, line[p + 6 .. t], "\"");
            }
            try out.append(a, w);
            continue;
        }
        if (!std.mem.startsWith(u8, line, "window ")) continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        _ = words.next();
        const n = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        var w: Window = .{ .n = n, .kind = words.next() orelse "", .rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        while (words.next()) |word| {
            if (std.mem.startsWith(u8, word, "at=")) {
                const p = point(word[3..]) orelse continue;
                w.rect.x = p[0];
                w.rect.y = p[1];
            } else if (std.mem.startsWith(u8, word, "size=")) {
                const s = size(word[5..]) orelse continue;
                w.rect.w = s[0];
                w.rect.h = s[1];
            } else if (std.mem.eql(u8, word, "keyboard")) w.keyboard = true;
        }
        if (std.mem.indexOf(u8, line, "title=\"")) |t| {
            const rest = line[t + 7 ..];
            w.title = rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '"') orelse rest.len];
        }
        try out.append(a, w);
    }
    return out.items;
}

pub fn findWindow(ws: []const Window, n: u32) ?Window {
    for (ws) |w| if (w.n == n) return w;
    return null;
}

/// One thing an app describes: a line of `tree` (indented) or of `find`
/// (with `click=X,Y` first).
pub const Thing = struct {
    depth: usize = 0,
    role: []const u8,
    name: []const u8,
    text: []const u8 = "",
    /// Desktop pixels; null when the app does not say where it is.
    rect: ?Rect = null,
    window: ?u32 = null,
    /// The point `find` says to click.
    click: ?[2]i32 = null,
    /// The state words: focused, checked, selected, expanded, editable, disabled.
    states: []const u8 = "",

    pub fn has(t: Thing, state: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, t.states, ' ');
        while (it.next()) |w| if (std.mem.eql(u8, w, state)) return true;
        return false;
    }

    /// `push button "OK"`, as headdesk writes it.
    pub fn describe(t: Thing, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s} \"{s}\"", .{ t.role, t.name });
    }
};

const state_words = [_][]const u8{ "focused", "checked", "selected", "expanded", "editable", "disabled" };

/// Whether what follows a closing quote at `rest` ends the quoted part.
fn endsQuote(rest: []const u8) bool {
    if (rest.len == 0) return true;
    if (rest[0] != ' ') return false;
    const r = rest[1..];
    if (std.mem.startsWith(u8, r, "text=\"") or std.mem.startsWith(u8, r, "at=") or std.mem.startsWith(u8, r, "in-window=")) return true;
    for (state_words) |w| if (std.mem.startsWith(u8, r, w) and (r.len == w.len or r[w.len] == ' ')) return true;
    return false;
}

/// The quoted text that starts at `s` (just after its opening quote) and
/// what comes after its closing quote.
fn quoted(s: []const u8) ?struct { []const u8, []const u8 } {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '"')) |q| {
        if (endsQuote(s[q + 1 ..])) return .{ s[0..q], s[q + 1 ..] };
        i = q + 1;
    }
    return null;
}

pub fn parseThing(raw: []const u8) ?Thing {
    const trimmed_end = std.mem.trimEnd(u8, raw, " \r");
    var depth: usize = 0;
    while (depth < trimmed_end.len and trimmed_end[depth] == ' ') depth += 1;
    var line = trimmed_end[depth..];
    var t: Thing = .{ .depth = depth / 2, .role = "", .name = "" };
    if (std.mem.startsWith(u8, line, "click=")) {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
        t.click = point(line[6..sp]) orelse return null;
        line = line[sp + 1 ..];
    }
    const open = std.mem.indexOf(u8, line, " \"") orelse return null;
    t.role = line[0..open];
    if (t.role.len == 0 or std.mem.eql(u8, t.role, "app")) return null;
    const name = quoted(line[open + 2 ..]) orelse return null;
    t.name = name[0];
    var rest = name[1];
    if (std.mem.startsWith(u8, rest, " text=\"")) {
        const tx = quoted(rest[7..]) orelse return null;
        t.text = tx[0];
        rest = tx[1];
    }
    var states_start: ?usize = null;
    var words = std.mem.tokenizeScalar(u8, rest, ' ');
    var x: ?i32 = null;
    var y: i32 = 0;
    var placed = false;
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "at=")) {
            const p = point(word[3..]) orelse continue;
            x = p[0];
            y = p[1];
            placed = true;
        } else if (std.mem.startsWith(u8, word, "in-window=")) {
            placed = false;
        } else if (std.mem.startsWith(u8, word, "size=")) {
            const s = size(word[5..]) orelse continue;
            if (placed and x != null) t.rect = .{ .x = x.?, .y = y, .w = s[0], .h = s[1] };
        } else if (std.mem.startsWith(u8, word, "window=")) {
            t.window = std.fmt.parseInt(u32, word[7..], 10) catch null;
        } else if (states_start == null) {
            states_start = @intFromPtr(word.ptr) - @intFromPtr(rest.ptr);
        }
    }
    if (states_start) |s| t.states = std.mem.trim(u8, rest[s..], " ");
    return t;
}

/// The things of a `tree` or `find` answer, in order.
pub fn parseThings(a: Allocator, text: []const u8) ![]Thing {
    var out: std.ArrayList(Thing) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (parseThing(l)) |t| try out.append(a, t);
    return out.items;
}

/// Roles a person acts on. A label inside a button is the button.
fn isControl(role: []const u8) bool {
    const kinds = [_][]const u8{ "button", "menu item", "link", "tab", "check", "radio", "toggle", "combo box", "switch", "slider", "spin" };
    for (kinds) |k| if (std.mem.indexOf(u8, role, k) != null) return true;
    return false;
}

pub const At = struct {
    /// The smallest named thing that holds the point.
    named: ?Thing = null,
    /// The smallest control that holds the point.
    control: ?Thing = null,

    /// What a click there is on: the control, else the named thing.
    pub fn target(x: At) ?Thing {
        return x.control orelse x.named;
    }
};

/// What is at a desktop point, as the apps describe it.
pub fn at(things: []const Thing, x: i32, y: i32) At {
    var r: At = .{};
    for (things) |t| {
        const rect = t.rect orelse continue;
        if (!rect.holds(x, y)) continue;
        if (t.name.len > 0 or t.text.len > 0) {
            if (r.named == null or rect.area() < r.named.?.rect.?.area()) r.named = t;
        }
        if (isControl(t.role)) {
            if (r.control == null or rect.area() < r.control.?.rect.?.area()) r.control = t;
        }
    }
    return r;
}

/// The thing that has the keyboard, the deepest one.
pub fn focused(things: []const Thing) ?Thing {
    var f: ?Thing = null;
    for (things) |t| if (t.has("focused")) {
        f = t;
    };
    return f;
}

/// A hash as headdesk writes it: 16 hex digits on a line.
pub fn parseHash(text: []const u8) ?[16]u8 {
    const t = std.mem.trim(u8, text, " \r\n\t");
    if (t.len != 16) return null;
    for (t) |c| if (!std.ascii.isHex(c)) return null;
    var h: [16]u8 = undefined;
    for (t, 0..) |c, i| h[i] = std.ascii.toLower(c);
    return h;
}

fn point(s: []const u8) ?[2]i32 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    return .{ std.fmt.parseInt(i32, s[0..comma], 10) catch return null, std.fmt.parseInt(i32, s[comma + 1 ..], 10) catch return null };
}

fn size(s: []const u8) ?[2]i32 {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse return null;
    return .{ std.fmt.parseInt(i32, s[0..x], 10) catch return null, std.fmt.parseInt(i32, s[x + 1 ..], 10) catch return null };
}

const testing = std.testing;

// Real answers of headdesk 0.1.0 with gtk4-widget-factory (Ubuntu 24.04, aarch64).
const tree_sample =
    \\app "gtk4-widget-factory"
    \\  application "GTK Widget Factory" at=0,0 size=1337x800 window=1
    \\    tab panel "Page _1" at=10,57 size=1317x733 window=1
    \\      combo box "" at=10,57 size=403x34 window=1
    \\        text box "" at=19,58 size=367x34 window=1 focused editable
    \\        toggle button "" at=387,62 size=36x34 window=1
    \\      checkbox "checkbutton" at=14,413 size=107x27 window=1 checked
    \\        label "checkbutton" at=34,413 size=79x19 window=1
    \\      checkbox "radiobutton" at=139,512 size=104x27 window=1 checked disabled
    \\      push button "Say "hi" now" text="a "quoted" text" at=500,500 size=80x20 window=2
    \\      label "somewhere" in-window=3,4 size=10x10
    \\... more than 30 things: the rest is left out (--max N)
    \\
;

test "tree_lines_are_read_with_role_name_place_window_and_states" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const things = try parseThings(arena.allocator(), tree_sample);
    try testing.expectEqual(@as(usize, 10), things.len);
    try testing.expectEqualStrings("application", things[0].role);
    try testing.expectEqualStrings("GTK Widget Factory", things[0].name);
    try testing.expectEqual(@as(i32, 1337), things[0].rect.?.w);
    try testing.expectEqualStrings("text box", things[3].role);
    try testing.expectEqualStrings("", things[3].name);
    try testing.expect(things[3].has("focused"));
    try testing.expect(things[3].has("editable"));
    try testing.expect(!things[3].has("checked"));
    try testing.expectEqualStrings("checked disabled", things[7].states);
    try testing.expectEqualStrings("Say \"hi\" now", things[8].name);
    try testing.expectEqualStrings("a \"quoted\" text", things[8].text);
    try testing.expectEqual(@as(?u32, 2), things[8].window);
    try testing.expect(things[9].rect == null);
    try testing.expectEqual(@as(usize, 4), things[3].depth);
}

test "a_find_line_has_the_point_to_click_first" {
    const t = parseThing("click=674,23 label \"Page 2\" at=646,11 size=56x24 window=1").?;
    try testing.expectEqual([2]i32{ 674, 23 }, t.click.?);
    try testing.expectEqualStrings("label", t.role);
    try testing.expectEqualStrings("Page 2", t.name);
    try testing.expect(parseThing("nothing is called that") == null);
    try testing.expect(parseThing("app \"x\"") == null);
}

test "at_a_point_is_the_smallest_named_thing_and_the_control_around_it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const things = try parseThings(a, tree_sample);
    const x = at(things, 50, 420);
    try testing.expectEqualStrings("label \"checkbutton\"", try x.named.?.describe(a));
    try testing.expectEqualStrings("checkbox \"checkbutton\"", try x.target().?.describe(a));
    // over the empty text box: the nearest named thing is the page's tab panel
    const y = at(things, 100, 70);
    try testing.expectEqualStrings("Page _1", y.named.?.name);
    try testing.expectEqualStrings("combo box", y.control.?.role);
    try testing.expect(at(things, 5000, 5000).target() == null);
    try testing.expectEqualStrings("text box", focused(things).?.role);
}

test "window_lines_are_read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ws = try parseWindows(arena.allocator(),
        \\window 1 toplevel at=0,0 size=1337x800 keyboard app=org.gtk.WidgetFactory4 title="GTK Widget Factory"
        \\window 2 popup at=20,60 size=120x80 surface=10,50,140x100 parent=1
        \\
    );
    try testing.expectEqual(@as(usize, 2), ws.len);
    try testing.expect(ws[0].keyboard);
    try testing.expectEqualStrings("GTK Widget Factory", ws[0].title);
    try testing.expectEqualStrings("popup", ws[1].kind);
    try testing.expectEqual(@as(i32, 60), findWindow(ws, 2).?.rect.y);
    try testing.expect(findWindow(ws, 3) == null);
    // headsight's own format
    const mac = try parseWindows(arena.allocator(), "id=4211 app=\"Safari\" title=\"Start \"Page\"\" size=1440x900 at=0,25\n");
    try testing.expectEqualStrings("Safari", mac[0].app);
    try testing.expectEqual(@as(u32, 4211), mac[0].n);
    try testing.expectEqualStrings("Start \"Page\"", mac[0].title);
    try testing.expectEqual(@as(i32, 25), mac[0].rect.y);
    try testing.expectEqual(@as(i32, 1440), mac[0].rect.w);
}

test "a_hash_is_sixteen_hex_digits" {
    try testing.expectEqualStrings("1898a2630e888602", &parseHash("1898A2630E888602\n").?);
    try testing.expect(parseHash("1898a2630e88860") == null);
    try testing.expect(parseHash("1898a2630e88860z") == null);
}
