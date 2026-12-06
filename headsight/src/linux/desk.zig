//! A headdesk desktop (HEADSIGHT_DESK=NAME) through its control socket:
//! `shot FILE [WINDOW]` for pictures, `hash` to tell when something was
//! drawn, `windows` for the list. headdesk offers apps no screencopy.
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const common = @import("common.zig");
const pngread = @import("../pngread.zig");

pub const Error = error{ Problem, Gone, OutOfMemory };

/// headdesk's separators on the control socket (see headdesk/src/desk.zig).
const field_sep = '\x1f';

/// A desktop's name as headdesk allows it.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or name[0] == '.' or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

/// Where headdesk keeps desktop `name`'s sockets: $HEADDESK_DIR, else
/// $XDG_RUNTIME_DIR/headdesk, else $TMPDIR/headdesk-UID.
pub fn socketPath(buf: []u8, name: []const u8, headdesk_dir: ?[]const u8, runtime: ?[]const u8, tmpdir: ?[]const u8, uid: u32) ?[]const u8 {
    if (headdesk_dir) |d| return std.fmt.bufPrint(buf, "{s}/{s}/control.sock", .{ d, name }) catch null;
    if (runtime) |r| return std.fmt.bufPrint(buf, "{s}/headdesk/{s}/control.sock", .{ std.mem.trimEnd(u8, r, "/"), name }) catch null;
    const t = std.mem.trimEnd(u8, tmpdir orelse "/tmp", "/");
    return std.fmt.bufPrint(buf, "{s}/headdesk-{d}/{s}/control.sock", .{ if (t.len == 0) "/tmp" else t, uid, name }) catch null;
}

/// One line of headdesk's `windows` answer:
/// `window N KIND at=X,Y size=WxH [surface=...] [parent=N] [keyboard] [app=ID] [title="T"]`.
pub fn parseWindowLine(line: []const u8) ?struct { id: u32, app: []const u8, title: []const u8, x: i32, y: i32, w: u32, h: u32 } {
    if (!std.mem.startsWith(u8, line, "window ")) return null;
    var it = std.mem.tokenizeScalar(u8, line["window ".len..], ' ');
    const id = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    _ = it.next(); // kind
    var x: i32 = 0;
    var y: i32 = 0;
    var w: u32 = 0;
    var h: u32 = 0;
    var app: []const u8 = "";
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "at=")) {
            var p = std.mem.splitScalar(u8, tok[3..], ',');
            x = std.fmt.parseInt(i32, p.next() orelse "", 10) catch 0;
            y = std.fmt.parseInt(i32, p.next() orelse "", 10) catch 0;
        } else if (std.mem.startsWith(u8, tok, "size=")) {
            var p = std.mem.splitScalar(u8, tok[5..], 'x');
            w = std.fmt.parseInt(u32, p.next() orelse "", 10) catch 0;
            h = std.fmt.parseInt(u32, p.next() orelse "", 10) catch 0;
        } else if (std.mem.startsWith(u8, tok, "app=")) {
            app = tok[4..];
        } else if (std.mem.startsWith(u8, tok, "title=")) break;
    }
    // the title is last, quoted, and may hold spaces and quotes
    var title: []const u8 = "";
    if (std.mem.indexOf(u8, line, " title=\"")) |t| {
        const rest = line[t + " title=\"".len ..];
        title = if (std.mem.lastIndexOfScalar(u8, rest, '"')) |end| rest[0..end] else rest;
    }
    return .{ .id = id, .app = app, .title = title, .x = x, .y = y, .w = w, .h = h };
}

pub const Desk = struct {
    alloc: std.mem.Allocator,
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,
    name: []const u8 = "",
    dir_buf: [256]u8 = undefined,
    dir: ?[:0]const u8 = null,
    last_hash: [16]u8 = undefined,
    have_hash: bool = false,

    pub fn open(alloc: std.mem.Allocator, name: []const u8) Error!Desk {
        if (!validName(name)) return why.set("HEADSIGHT_DESK={s} is not a headdesk desktop's name", .{name});
        var d = Desk{ .alloc = alloc, .name = name };
        // a length, not a slice: the Desk is moved after this
        d.path_len = (socketPath(&d.path_buf, name, sys.getenv("HEADDESK_DIR"), sys.getenv("XDG_RUNTIME_DIR"), sys.getenv("TMPDIR"), sys.getuid()) orelse return why.set("the path to headdesk's socket is too long", .{})).len;
        const answer = try d.request(&.{"ping"});
        defer alloc.free(answer);
        if (!std.mem.startsWith(u8, answer, "ok ")) return why.set("headdesk desktop {s} did not answer", .{name});
        return d;
    }

    pub fn close(d: *Desk) void {
        if (d.dir) |p| sys.rmdir(p);
        d.dir = null;
    }

    /// Sends one command and returns the whole answer (caller frees).
    fn request(d: *Desk, fields: []const []const u8) Error![]u8 {
        const fd = sys.connectUnix(d.path_buf[0..d.path_len], false) catch
            return why.set("no headdesk desktop named {s} (HEADSIGHT_DESK); `headdesk list` shows them", .{d.name});
        defer sys.close(fd);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(d.alloc);
        for (fields, 0..) |f, i| {
            if (i > 0) try line.append(d.alloc, field_sep);
            try line.appendSlice(d.alloc, f);
        }
        try line.append(d.alloc, '\n');
        sys.writeAll(fd, line.items) catch return why.set("headdesk desktop {s} closed the connection", .{d.name});
        var answer: std.ArrayList(u8) = .empty;
        errdefer answer.deinit(d.alloc);
        var chunk: [8192]u8 = undefined;
        while (true) {
            if (!sys.waitReadable(fd, 10_000)) return why.set("headdesk desktop {s} did not answer", .{d.name});
            const n = sys.read(fd, &chunk) catch break;
            if (n == 0) break;
            try answer.appendSlice(d.alloc, chunk[0..n]);
        }
        return answer.toOwnedSlice(d.alloc);
    }

    pub fn windows(d: *Desk) Error![]common.Window {
        const answer = try d.request(&.{"windows"});
        defer d.alloc.free(answer);
        var list: std.ArrayList(common.Window) = .empty;
        errdefer {
            for (list.items) |x| {
                d.alloc.free(x.app);
                d.alloc.free(x.title);
            }
            list.deinit(d.alloc);
        }
        var lines = std.mem.splitScalar(u8, answer, '\n');
        while (lines.next()) |l| {
            const w = parseWindowLine(l) orelse continue;
            const app = try d.alloc.dupe(u8, w.app);
            errdefer d.alloc.free(app);
            const title = try d.alloc.dupe(u8, w.title);
            try list.append(d.alloc, .{ .id = w.id, .app = app, .title = title, .x = w.x, .y = w.y, .w = w.w, .h = w.h });
        }
        // headdesk lists oldest first; the newest is in front
        std.mem.reverse(common.Window, list.items);
        return list.toOwnedSlice(d.alloc);
    }

    /// The desktop, or window `id` alone, into `pic`.
    pub fn grab(d: *Desk, is_window: bool, id: u32, pic: *common.Pic) Error!void {
        // made here, once the Desk has its place (dir points into dir_buf)
        if (d.dir == null) d.dir = sys.tempDir(&d.dir_buf) orelse return why.set("can't make a temporary folder for headdesk's pictures", .{});
        var file_buf: [300]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/shot.png", .{d.dir.?}, 0) catch return why.set("the temporary folder's path is too long", .{});
        defer sys.unlink(file);
        var idb: [12]u8 = undefined;
        const answer = if (is_window)
            try d.request(&.{ "shot", file, std.fmt.bufPrint(&idb, "{d}", .{id}) catch unreachable })
        else
            try d.request(&.{ "shot", file });
        defer d.alloc.free(answer);
        if (!std.mem.startsWith(u8, answer, "ok ")) {
            if (is_window) return error.Gone; // "no window N", "that window has nothing drawn"
            return why.set("headdesk desktop {s}: {s}", .{ d.name, std.mem.trimEnd(u8, if (std.mem.startsWith(u8, answer, "error ")) answer[6..] else answer, "\n") });
        }
        const bytes = sys.readFile(d.alloc, file, 1 << 30) orelse return why.set("can't read headdesk's picture", .{});
        defer d.alloc.free(bytes);
        const img = pngread.decode(d.alloc, bytes) catch return why.set("headdesk's picture is not a PNG headsight reads", .{});
        defer img.deinit(d.alloc);
        @memcpy(try pic.size(img.w, img.h), img.px);
        pic.scale = 1;
    }

    /// While waiting: a new picture only when the desktop drew something.
    pub fn next(d: *Desk, is_window: bool, id: u32, pic: *common.Pic) Error!bool {
        const answer = try d.request(&.{"hash"});
        defer d.alloc.free(answer);
        const h = std.mem.trim(u8, if (std.mem.startsWith(u8, answer, "ok ")) answer[3..] else "", " \n");
        if (h.len == 16 and d.have_hash and std.mem.eql(u8, h, &d.last_hash) and pic.px.len > 0) return false;
        try d.grab(is_window, id, pic);
        if (h.len == 16) {
            @memcpy(&d.last_hash, h);
            d.have_hash = true;
        }
        return true;
    }
};

// ---- tests ----

const testing = std.testing;

test "desk_socket_path_as_headdesk_finds_it" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/d/demo/control.sock", socketPath(&b, "demo", "/d", "/run/user/5", "/t", 5).?);
    try testing.expectEqualStrings("/run/user/5/headdesk/demo/control.sock", socketPath(&b, "demo", null, "/run/user/5/", "/t", 5).?);
    try testing.expectEqualStrings("/t/headdesk-5/demo/control.sock", socketPath(&b, "demo", null, null, "/t/", 5).?);
    try testing.expectEqualStrings("/tmp/headdesk-5/demo/control.sock", socketPath(&b, "demo", null, null, null, 5).?);
    try testing.expect(validName("demo-1.a_b"));
    try testing.expect(!validName("../x"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("-x"));
}

test "desk_window_lines" {
    const w = parseWindowLine("window 2 toplevel at=0,0 size=1280x800 surface=-10,-10,1300x820 keyboard app=org.gnome.Calc title=\"Calc \"pro\" 2\"").?;
    try testing.expectEqual(@as(u32, 2), w.id);
    try testing.expectEqualStrings("org.gnome.Calc", w.app);
    try testing.expectEqualStrings("Calc \"pro\" 2", w.title);
    try testing.expectEqual(@as(u32, 1280), w.w);
    try testing.expectEqual(@as(u32, 800), w.h);
    const p = parseWindowLine("window 3 popup at=40,52 size=120x80 parent=2").?;
    try testing.expectEqual(@as(i32, 40), p.x);
    try testing.expectEqual(@as(i32, 52), p.y);
    try testing.expectEqualStrings("", p.title);
    try testing.expectEqualStrings("", p.app);
    try testing.expect(parseWindowLine("ok") == null);
    try testing.expect(parseWindowLine("window x") == null);
}
