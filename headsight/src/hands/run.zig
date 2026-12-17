//! Runs headsight's hands: shot, tree, find, act, hash, check, guard. What
//! decides anything is in cli.zig, ax.zig and keys.zig (and tested there);
//! this file asks macOS and prints.
const std = @import("std");
const cli = @import("cli.zig");
const ax = @import("ax.zig");
const keys = @import("keys.zig");
const ears = @import("guard.zig");
const sys = @import("sys.zig");
const platform = @import("../platform.zig");
const Writer = std.Io.Writer;

pub const Exit = enum(u8) { ok = 0, not_reached = 1, usage = 2, permission = 3, failed = 4 };

/// `argv` starts with the command word.
pub fn main(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, out: *Writer, err: *Writer) u8 {
    var d = cli.Diag{};
    const cmd = cli.parse(argv, &d) catch {
        err.print("headsight: {s}\n", .{d.msg()}) catch {};
        return @intFromEnum(Exit.usage);
    };
    if (!sys.supported) {
        err.writeAll("headsight: shot, tree, find, act, hash, check and guard work on macOS only; on this system headsight watches and reads (snap, wait, diff, text, windows)\n") catch {};
        return @intFromEnum(Exit.failed);
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var r = Run{ .a = arena.allocator(), .io = io, .out = out, .err = err };
    defer r.releaseAll();
    const code = r.run(cmd) catch |e| blk: {
        err.print("headsight: {s}\n", .{switch (e) {
            error.OutOfMemory => "out of memory",
            error.Failed => "macOS refused the request",
            else => @errorName(e),
        }}) catch {};
        break :blk Exit.failed;
    };
    return @intFromEnum(code);
}

const Seen = struct {
    nodes: []ax.Node,
    cut: bool,
    display: ax.Display,
    wins: []ax.CgWin,
    /// How many apps were read.
    apps: usize,
};

const Grab = union(enum) { shot: platform.Shot, code: Exit };

const Run = struct {
    a: std.mem.Allocator,
    io: std.Io,
    out: *Writer,
    err: *Writer,
    handles: std.ArrayList(?*anyopaque) = .empty,

    fn releaseAll(r: *Run) void {
        for (r.handles.items) |h| sys.release(h);
    }

    fn fail(r: *Run, code: Exit, comptime fmt: []const u8, args: anytype) !Exit {
        try r.err.print("headsight: " ++ fmt ++ "\n", args);
        return code;
    }

    fn host(r: *Run) ?[]const u8 {
        const buf = r.a.alloc(u8, 256) catch return null;
        return platform.hostApp(buf);
    }

    fn permissionLine(r: *Run, what: []const u8) !Exit {
        if (r.host()) |h| {
            try r.err.print("permission: {s} is off for \"{s}\". System Settings > Privacy & Security > {s}.\n", .{ what, h, what });
        } else try r.err.print("permission: no app on this Mac started this process (ssh or launchd?), so macOS has nowhere to grant {s}. Run the agent from a terminal app on this Mac.\n", .{what});
        return .permission;
    }

    fn run(r: *Run, cmd: cli.Cmd) !Exit {
        switch (cmd) {
            .check => return r.check(),
            .shot, .hash => if (!sys.screenPreflight()) return r.permissionLine("Screen Recording"),
            .tree, .find => if (!sys.axTrusted()) return r.permissionLine("Accessibility"),
            .guard => if (!sys.listenAccess()) return r.permissionLine("Input Monitoring"),
            else => if (!sys.axTrusted() or !sys.postAccess()) return r.permissionLine("Accessibility"),
        }
        if (cmd.isInput() and platform.screenLocked())
            return r.fail(.failed, "the screen is locked: input would go to the login window, so nothing was sent", .{});
        return switch (cmd) {
            .check => unreachable,
            .guard => r.guard(),
            .shot => |s| r.shot(s.file, s.window),
            .hash => |h| r.hash(h.window),
            .tree => |t| r.tree(t.app, t.all, t.max),
            .find => |f| r.find(f.text, f.role, f.app),
            .click => |c| r.atPlace(c.x, c.y, c.window, c.button, c.double, true),
            .move => |m| r.atPlace(m.x, m.y, m.window, .left, false, false),
            .click_name => |c| r.clickName(c.target, c.button, c.double),
            .scroll => |s| r.scroll(s),
            .key => |k| r.key(k),
            .type_text => |t| r.typeText(t),
            .press => |t| r.press(t),
            .fill => |f| r.fill(f.target, f.text),
            .focus => |id| r.focus(id),
        };
    }

    fn check(r: *Run) !Exit {
        const ok = try cli.writeCheck(r.out, .{ .host = r.host(), .ax = sys.axTrusted(), .post = sys.postAccess(), .screen = sys.screenPreflight(), .listen = sys.listenAccess(), .locked = platform.screenLocked() });
        return if (ok) .ok else .not_reached;
    }

    // ---- the guard ----

    const Listening = struct {
        ears: ears.Ears = .{},
        out: *Writer,
        lost: bool = false,

        fn heard(ctx: ?*anyopaque, what: c_int, ms: i64) callconv(.c) void {
            const l: *Listening = @ptrCast(@alignCast(ctx.?));
            const line = switch (@as(sys.Heard, @enumFromInt(what))) {
                .ready => ears.ready_line,
                .key => l.ears.hear(.key, ms),
                .escape => l.ears.hear(.escape, ms),
                .mouse => l.ears.hear(.mouse, ms),
                .secure_on => l.ears.hear(.secure_on, ms),
                .secure_off => l.ears.hear(.secure_off, ms),
                .lost => blk: {
                    l.lost = true;
                    break :blk l.ears.hear(.lost, ms);
                },
                _ => null,
            } orelse return;
            // a line nobody can read any more: the reader is gone, so is the guard
            l.say(line) catch sys.guardStop();
        }

        fn say(l: *Listening, line: []const u8) !void {
            try l.out.writeAll(line);
            try l.out.writeAll("\n");
            try l.out.flush();
        }
    };

    fn guard(r: *Run) !Exit {
        var l = Listening{ .out = r.out };
        sys.guardRun(Listening.heard, &l) catch |e| switch (e) {
            error.Permission => return r.permissionLine("Input Monitoring"),
            else => {
                if (l.lost) return r.fail(.failed, "macOS turned the listening off, and it did not come back", .{});
                return r.fail(.failed, "macOS did not let the keyboard and the mouse be listened to, though Input Monitoring is on", .{});
            },
        };
        return .ok;
    }

    // ---- pictures ----

    fn grab(r: *Run, window: ?u32) !Grab {
        const src = platform.HsSource{ .kind = if (window != null) 1 else 0, .window_id = window orelse 0, .camera_name = null, .fps = 30 };
        const s = platform.shot(src) catch |e| return .{ .code = switch (e) {
            error.Permission => try r.permissionLine("Screen Recording"),
            error.Gone, error.NotFound => if (window) |id| try r.fail(.usage, "no window {d} on screen (see `headsight windows`)", .{id}) else try r.fail(.failed, "capturing the display failed", .{}),
            else => try r.fail(.failed, "capturing the {s} failed", .{if (window != null) "window" else "display"}),
        } };
        return .{ .shot = s };
    }

    fn shot(r: *Run, file: []const u8, window: ?u32) !Exit {
        const path = if (std.fs.path.isAbsolute(file)) file else blk: {
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(r.io, ".", r.a);
            break :blk try std.fs.path.join(r.a, &.{ cwd, file });
        };
        var g = try r.grab(window);
        if (g == .code) return g.code;
        defer g.shot.deinit();
        const f = g.shot.frame;
        const z = try r.a.dupeSentinel(u8, path, 0);
        _ = platform.writePng(r.io, z, f, f.full(), 0) catch return r.fail(.usage, "can't write {s}", .{path});
        const st = std.Io.Dir.cwd().statFile(r.io, path, .{}) catch return r.fail(.usage, "can't write {s}", .{path});
        try r.out.print("shot file={s} size={d}x{d} bytes={d}\n", .{ path, f.w, f.h, st.size });
        return .ok;
    }

    fn hash(r: *Run, window: ?u32) !Exit {
        var g = try r.grab(window);
        if (g == .code) return g.code;
        defer g.shot.deinit();
        const f = g.shot.frame;
        try r.out.print("{x:0>16}\n", .{pixelHash(f.px, f.w, f.h, f.stride)});
        return .ok;
    }

    // ---- names ----

    /// Reads what the apps say: the frontmost app first, then every app
    /// with a window on screen; with `app_filter`, the apps whose name
    /// holds it.
    fn see(r: *Run, app_filter: ?[]const u8, max: usize) !Seen {
        const display = try sys.mainDisplay();
        const wins = try sys.cgWindows(r.a);
        const apps = try sys.apps(r.a);
        var order: std.ArrayList(sys.App) = .empty;
        for (apps) |app| if (app.front and wanted(app, app_filter)) try order.append(r.a, app);
        if (app_filter != null) {
            for (apps) |app| if (!app.front and wanted(app, app_filter)) try order.append(r.a, app);
        } else {
            // in the order of their frontmost window
            for (wins) |w| {
                if (!ax.listedLayer(w.layer)) continue;
                const seen_already = for (order.items) |o| {
                    if (o.pid == w.pid) break true;
                } else false;
                if (seen_already) continue;
                for (apps) |app| if (app.pid == w.pid) {
                    try order.append(r.a, app);
                    break;
                };
            }
        }
        var raws: std.ArrayList(ax.Raw) = .empty;
        var cut = false;
        for (order.items) |app| {
            if (raws.items.len >= max) {
                cut = true;
                break;
            }
            const start = raws.items.len;
            const walked = try sys.walk(r.a, app.pid, max - raws.items.len, app.front, &raws);
            for (raws.items[start..]) |x| try r.handles.append(r.a, x.handle);
            if (walked.count == 0) {
                // the app did not answer its first question
                try raws.append(r.a, .{ .role = "AXApplication", .title = app.name, .depth = 1, .pid = app.pid, .silent = true });
                continue;
            }
            // the app line: its name as the Dock shows it, and whether it is hidden
            raws.items[start].hidden = app.hidden;
            if (raws.items[start].title.len == 0) raws.items[start].title = app.name;
            if (walked.cut) cut = true;
        }
        return .{ .nodes = try ax.build(r.a, raws.items, wins, display), .cut = cut, .display = display, .wins = wins, .apps = order.items.len };
    }

    fn wanted(app: sys.App, filter: ?[]const u8) bool {
        const f = filter orelse return true;
        return std.ascii.findIgnoreCase(app.name, f) != null;
    }

    fn tree(r: *Run, app: ?[]const u8, all: bool, max: usize) !Exit {
        const s = try r.see(app, max);
        if (s.apps == 0) {
            if (app) |name| return r.fail(.not_reached, "no running app is called \"{s}\"", .{name});
            try r.out.writeAll("no app on screen describes itself\n");
            return .not_reached;
        }
        try ax.writeTree(r.out, s.nodes, all);
        if (s.cut) try r.out.print("... more than {d} things: the rest is left out (--max N)\n", .{max});
        return .ok;
    }

    fn find(r: *Run, text: []const u8, role: ?[]const u8, app: ?[]const u8) !Exit {
        const s = try r.see(app, 5000);
        const picks = try ax.pick(r.a, s.nodes, text, role);
        try ax.writeFind(r.out, s.nodes, picks);
        if (picks.len == 0) {
            try r.out.writeAll("nothing is called that\n");
            return .not_reached;
        }
        return .ok;
    }

    const Found = union(enum) { node: ax.Node, code: Exit };

    /// The one thing `t` means, or the exit code after saying why not.
    fn one(r: *Run, s: Seen, t: cli.Target) !Found {
        switch (try ax.pickOne(r.a, s.nodes, t.text, t.role, t.nth)) {
            .one => |i| return .{ .node = s.nodes[i] },
            .none => return .{ .code = try r.fail(.not_reached, "nothing on screen is called \"{s}\" (see `headsight tree`)", .{t.text}) },
            .nth_past => |n| return .{ .code = try r.fail(.not_reached, "there are {d} such things on screen, not {d}", .{ n, t.nth.? }) },
            .several => |idx| {
                try r.err.print("headsight: {d} things on screen are called \"{s}\"; say which with --role or --nth, or click by position:", .{ idx.len, t.text });
                for (idx[0..@min(idx.len, 8)]) |i| {
                    try r.err.writeAll("\n  ");
                    try ax.describe(r.err, s.nodes[i]);
                }
                try r.err.writeAll("\n");
                return .{ .code = .usage };
            },
        }
    }

    // ---- input ----

    /// Clicks (or moves to) the pixel x,y of the main display.
    fn clickAt(r: *Run, d: ax.Display, wins: []const ax.CgWin, x: i32, y: i32, button: cli.Button, double: bool, click: bool) !Exit {
        if (x < 0 or y < 0 or x >= d.w or y >= d.h) return r.fail(.usage, "that point is off the display ({d}x{d})", .{ d.w, d.h });
        const under = ax.windowAt(wins, d, x, y);
        const px = (@as(f64, @floatFromInt(x)) + 0.5) / d.scale;
        const py = (@as(f64, @floatFromInt(y)) + 0.5) / d.scale;
        if (click) {
            try sys.postClick(px, py, @intFromEnum(button), if (double) 2 else 1);
        } else try sys.postMove(px, py);
        if (under != 0) try r.out.print("at={d},{d} window={d}\n", .{ x, y, under }) else try r.out.print("at={d},{d} window=none\n", .{ x, y });
        return .ok;
    }

    fn atPlace(r: *Run, fx: f64, fy: f64, window: ?u32, button: cli.Button, double: bool, click: bool) !Exit {
        const d = try sys.mainDisplay();
        const wins = try sys.cgWindows(r.a);
        var x = fx;
        var y = fy;
        if (window) |id| {
            const w = for (wins) |w| {
                if (w.id == id) break w;
            } else return r.fail(.usage, "no window {d} on screen (see `headsight windows`)", .{id});
            x += @round(w.frame.x * d.scale);
            y += @round(w.frame.y * d.scale);
        }
        return r.clickAt(d, wins, @intFromFloat(std.math.clamp(@floor(x), -1e9, 1e9)), @intFromFloat(std.math.clamp(@floor(y), -1e9, 1e9)), button, double, click);
    }

    fn clickName(r: *Run, t: cli.Target, button: cli.Button, double: bool) !Exit {
        const s = try r.see(t.app, 5000);
        const f = try r.one(s, t);
        if (f == .code) return f.code;
        const n = f.node;
        if (!n.has_rect) return r.fail(.usage, "the app does not say where {s} \"{s}\" is", .{ n.role, n.name });
        const c = n.center();
        return r.clickAt(s.display, s.wins, c[0], c[1], button, double, true);
    }

    fn scroll(r: *Run, steps: i32) !Exit {
        _ = r;
        try sys.postScroll(steps);
        return .ok;
    }

    fn key(r: *Run, specs: []const []const u8) !Exit {
        // parsed again with the layout; cli.parse refused unknown and refused chords
        var chords: std.ArrayList(keys.Chord) = .empty;
        for (specs) |spec| {
            const c = keys.parse(spec, sys.layoutLookup) catch return r.fail(.usage, "no such key: {s}", .{spec});
            if (keys.refused(c)) |why| return r.fail(.usage, "{s} was not pressed: {s}", .{ spec, why });
            try chords.append(r.a, c);
        }
        for (chords.items) |c| try sys.postChord(c);
        return .ok;
    }

    fn typeText(r: *Run, text: []const u8) !Exit {
        _ = r;
        var steps = keys.Steps{ .text = text };
        while (steps.next()) |s| try sys.postStep(s);
        return .ok;
    }

    fn press(r: *Run, t: cli.Target) !Exit {
        const s = try r.see(t.app, 5000);
        const f = try r.one(s, t);
        if (f == .code) return f.code;
        const n = f.node;
        if (!sys.canPress(n.handle)) return r.fail(.usage, "{s} \"{s}\" can't be pressed that way; click it by position (`headsight find`)", .{ n.role, n.name });
        sys.press(n.handle) catch return r.fail(.not_reached, "the app did not do it", .{});
        try r.out.print("pressed {s} \"{s}\"\n", .{ n.role, n.name });
        return .ok;
    }

    fn fill(r: *Run, t: cli.Target, text: []const u8) !Exit {
        const s = try r.see(t.app, 5000);
        const f = try r.one(s, t);
        if (f == .code) return f.code;
        const n = f.node;
        if (sys.valueSettable(n.handle)) {
            if (sys.setValue(r.a, n.handle, text)) |_| {
                const back = sys.value(r.a, n.handle, text.len + 16);
                if (back != null and std.mem.eql(u8, back.?, text)) {
                    try r.out.print("filled {s} \"{s}\"\n", .{ n.role, n.name });
                    return .ok;
                }
            } else |_| {}
        }
        // The app does not take the text directly: click the field, select
        // what it holds and type over it.
        if (platform.screenLocked()) return r.fail(.failed, "{s} \"{s}\" does not take text directly, and typing would go to the login window while the screen is locked; nothing was typed", .{ n.role, n.name });
        if (!n.has_rect) return r.fail(.not_reached, "{s} \"{s}\" does not take text directly, and the app does not say where it is", .{ n.role, n.name });
        const c = n.center();
        if (c[0] < 0 or c[1] < 0 or c[0] >= s.display.w or c[1] >= s.display.h) return r.fail(.not_reached, "{s} \"{s}\" does not take text directly, and it is off the display", .{ n.role, n.name });
        try sys.postClick((@as(f64, @floatFromInt(c[0])) + 0.5) / s.display.scale, (@as(f64, @floatFromInt(c[1])) + 0.5) / s.display.scale, 0, 1);
        try sys.postChord(try keys.parse("cmd+a", sys.layoutLookup));
        if (text.len == 0) {
            try sys.postChord(try keys.parse("backspace", null));
        } else {
            var steps = keys.Steps{ .text = text };
            while (steps.next()) |st| try sys.postStep(st);
        }
        try r.out.print("typed into {s} \"{s}\"\n", .{ n.role, n.name });
        return .ok;
    }

    fn focus(r: *Run, id: u32) !Exit {
        const w = sys.cgWindow(id) catch |e| switch (e) {
            error.NotFound => return r.fail(.usage, "no window {d} (see `headsight windows`)", .{id}),
            else => return e,
        };
        const wins = sys.axWindows(r.a, w.pid) catch |e| switch (e) {
            error.Permission => return r.permissionLine("Accessibility"),
            else => return r.fail(.failed, "the app of window {d} does not answer", .{id}),
        };
        for (wins) |x| try r.handles.append(r.a, x.handle);
        // the same rule as tree's: pid and frame within 2 points
        const listed = try r.a.alloc(ax.CgWin, wins.len);
        for (wins, listed, 0..) |x, *l, i| l.* = .{ .id = @intCast(i + 1), .pid = w.pid, .layer = 0, .frame = x.frame };
        const k = ax.matchWindow(listed, w.pid, w.frame);
        if (k == 0) return r.fail(.failed, "window {d} is not among the windows its app lists through Accessibility", .{id});
        sys.raise(w.pid, wins[k - 1].handle) catch return r.fail(.not_reached, "the app did not raise window {d}", .{id});
        return .ok;
    }
};

/// A number for a picture: Wyhash of its rows, without row padding.
pub fn pixelHash(px: []const u8, w: u32, h: u32, stride: u32) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const row = @as(usize, w) * 4;
    for (0..h) |y| hasher.update(px[y * @as(usize, stride) ..][0..row]);
    return hasher.final();
}

test "the_hash_is_of_the_pixels_not_the_padding" {
    // two pictures 2x2, one with 8 bytes of padding per row
    const a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const b = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 9, 10, 11, 12, 13, 14, 15, 16, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB };
    try std.testing.expectEqual(pixelHash(&a, 2, 2, 8), pixelHash(&b, 2, 2, 16));
    var c = a;
    c[15] = 0;
    try std.testing.expect(pixelHash(&a, 2, 2, 8) != pixelHash(&c, 2, 2, 8));
}
