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
            // the app and the title stand in quotes, as headsight escapes
            // them: \" for a quote, \\ for a backslash
            var from: usize = sp;
            if (std.mem.startsWith(u8, line[from..], " app=\"")) {
                const q = try unquote(a, line[from + 6 ..]);
                w.app = q.text;
                from += 6 + q.len;
            }
            if (std.mem.startsWith(u8, line[from..], " title=\"")) w.title = (try unquote(a, line[from + 8 ..])).text;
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

/// The quoted text that starts at `s` (just after its opening quote), with
/// headsight's escapes undone, and how many bytes of `s` it took, closing
/// quote included. A text that never closes runs to the end.
fn unquote(a: Allocator, s: []const u8) !struct { text: []const u8, len: usize } {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"') return .{ .text = out.items, .len = i + 1 };
        if (c != '\\' or i + 1 == s.len) {
            try out.append(a, c);
            continue;
        }
        i += 1;
        switch (s[i]) {
            // a line end or a tab in a name is a blank here
            'n', 'r', 't' => try out.append(a, ' '),
            'u' => {
                // \u00XX, a control character: a blank too
                try out.append(a, ' ');
                i += @min(4, s.len - 1 - i);
            },
            else => |x| try out.append(a, x),
        }
    }
    return .{ .text = out.items, .len = s.len };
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

/// The roles a person acts on, each a whole role as the backends write
/// it: AT-SPI's names as GTK 3, GTK 4, Qt and the browsers give them
/// (headdesk), and macOS's roles in words (headsight). A role that only
/// holds other things is not among them, whatever word it shares with one:
/// "tab panel", "page tab list", "tab group", "table", "radio group".
const control_roles = [_][]const u8{
    "button",    "push button",     "toggle button",   "radio button",      "spin button",        "pop up button",   "menu button",   "split button", "push button menu", "disclosure triangle",
    "menu item", "check menu item", "radio menu item", "tearoff menu item", "menu item checkbox", "menu item radio", "menu bar item", "check box",    "checkbox",         "radio",
    "switch",    "toggle",          "link",            "tab",               "page tab",           "combo box",       "slider",        "spin box",     "incrementor",
};

/// Whether a role is one a person acts on. A label inside a button is the
/// button.
pub fn isControl(role: []const u8) bool {
    for (control_roles) |k| if (std.ascii.eqlIgnoreCase(role, k)) return true;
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

    /// The smallest named thing, when a control was found and it is not
    /// that control. A click there is on both: what may not be undone is
    /// asked of each, so that the one around never hides the one inside.
    pub fn inside(x: At) ?Thing {
        const c = x.control orelse return null;
        const n = x.named orelse return null;
        if (std.mem.eql(u8, c.role, n.role) and std.mem.eql(u8, c.name, n.name) and std.meta.eql(c.rect, n.rect)) return null;
        return n;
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
    // a label in a check box: both are looked at
    try testing.expectEqualStrings("label \"checkbutton\"", try x.inside().?.describe(a));
    // over the empty text box: the nearest named thing is the page's tab panel
    const y = at(things, 100, 70);
    try testing.expectEqualStrings("Page _1", y.named.?.name);
    try testing.expectEqualStrings("combo box", y.control.?.role);
    try testing.expectEqualStrings("tab panel \"Page _1\"", try y.inside().?.describe(a));
    try testing.expect(at(things, 5000, 5000).target() == null);
    try testing.expectEqualStrings("text box", focused(things).?.role);
    // GTK puts a whole page in a tab panel: it holds things and is no
    // control, so a point on the page and on nothing else is on the page
    const z = at(things, 700, 300);
    try testing.expect(z.control == null);
    try testing.expectEqualStrings("tab panel \"Page _1\"", try z.target().?.describe(a));
    try testing.expect(z.inside() == null);
}

test "a_control_is_a_whole_role_and_never_a_part_of_one" {
    for ([_][]const u8{ "button", "push button", "toggle button", "radio button", "pop up button", "menu button", "menu item", "check menu item", "menu item checkbox", "menu bar item", "check box", "checkbox", "radio", "switch", "link", "tab", "page tab", "combo box", "slider", "spin button", "Push Button" }) |r| {
        if (!isControl(r)) {
            std.debug.print("{s} is a control\n", .{r});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "tab panel", "table", "table cell", "table row", "page tab list", "tab list", "tab group", "radio group", "menu", "menu bar", "tool bar", "button bar", "label", "text box", "text field", "application", "panel", "link bar", "" }) |r| {
        if (isControl(r)) {
            std.debug.print("{s} is not a control\n", .{r});
            return error.TestUnexpectedResult;
        }
    }
}

// Roles as GTK 3 and Qt write them (AT-SPI's own names).
const files_sample =
    \\app "files"
    \\  application "Files" at=0,0 size=800x600 window=1
    \\    page tab list "" at=0,0 size=800x40 window=1
    \\      page tab "Trash" at=0,0 size=100x40 window=1
    \\    tab panel "Trash" at=0,40 size=800x560 window=1
    \\      table "Files" at=0,40 size=800x400 window=1
    \\        table cell "Delete forever" at=10,50 size=200x30 window=1
    \\      label "Empty the trash" at=10,460 size=200x30 window=1
    \\      push button "Restore" at=300,460 size=100x30 window=1
    \\        image "Delete icon" at=310,465 size=20x20 window=1
    \\
;

test "a_tab_panel_or_a_table_around_a_point_is_not_what_is_clicked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const things = try parseThings(a, files_sample);
    // a cell of a table in a tab panel: none of the three is a control
    const cell = at(things, 20, 60);
    try testing.expect(cell.control == null);
    try testing.expectEqualStrings("table cell \"Delete forever\"", try cell.target().?.describe(a));
    // a label on the page
    const label = at(things, 20, 470);
    try testing.expect(label.control == null);
    try testing.expectEqualStrings("label \"Empty the trash\"", try label.target().?.describe(a));
    // the table where it has no cell
    try testing.expectEqualStrings("table \"Files\"", try at(things, 500, 300).target().?.describe(a));
    // a tab itself is a control, and it is the named thing too
    const tab = at(things, 50, 20);
    try testing.expectEqualStrings("page tab \"Trash\"", try tab.target().?.describe(a));
    try testing.expect(tab.inside() == null);
    // a picture with a name of its own in a button: the button, and the picture
    const icon = at(things, 315, 470);
    try testing.expectEqualStrings("push button \"Restore\"", try icon.target().?.describe(a));
    try testing.expectEqualStrings("image \"Delete icon\"", try icon.inside().?.describe(a));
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
    const mac = try parseWindows(arena.allocator(), "id=4211 app=\"Safari\" title=\"Start Page\" size=1440x900 at=0,25\n");
    try testing.expectEqualStrings("Safari", mac[0].app);
    try testing.expectEqual(@as(u32, 4211), mac[0].n);
    try testing.expectEqualStrings("Start Page", mac[0].title);
    try testing.expectEqual(@as(i32, 25), mac[0].rect.y);
    try testing.expectEqual(@as(i32, 1440), mac[0].rect.w);
}

test "headsight's_quotes_and_backslashes_in_an_app's_name_and_a_title_are_undone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // as headsight 0.3.0 writes an app called `Say "hi"` with a window called `C:\new "one" size=1x1`
    const ws = try parseWindows(arena.allocator(), "id=12 app=\"Say \\\"hi\\\"\" title=\"C:\\\\new \\\"one\\\" size=1x1\" size=640x400 at=-5,30\n" ++
        "id=13 app=\"Notes\" title=\"two\\nlines\\u0007\" size=300x200 at=0,0\n" ++
        "id=14 app=\"title=\\\"x\\\"\" title=\"\" size=10x20 at=1,2\n");
    try testing.expectEqual(@as(usize, 3), ws.len);
    try testing.expectEqualStrings("Say \"hi\"", ws[0].app);
    try testing.expectEqualStrings("C:\\new \"one\" size=1x1", ws[0].title);
    try testing.expectEqual(@as(i32, 640), ws[0].rect.w);
    try testing.expectEqual(@as(i32, -5), ws[0].rect.x);
    try testing.expectEqualStrings("two lines ", ws[1].title);
    // an app's name that looks like a title is its name
    try testing.expectEqualStrings("title=\"x\"", ws[2].app);
    try testing.expectEqualStrings("", ws[2].title);
    try testing.expectEqual(@as(i32, 20), ws[2].rect.h);
}

test "a_hash_is_sixteen_hex_digits" {
    try testing.expectEqualStrings("1898a2630e888602", &parseHash("1898A2630E888602\n").?);
    try testing.expect(parseHash("1898a2630e88860") == null);
    try testing.expect(parseHash("1898a2630e88860z") == null);
}
