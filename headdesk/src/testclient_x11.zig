//! The test client's X11 mode (`headdesk-testclient --x11`): the same
//! window as its Wayland mode, spoken in X11 through `x11.zig`. A blue
//! window with a red button at 20,20 (100x40); a left click on the button
//! maps a green menu (an override-redirect window, 120x80) under it; a
//! click in the menu unmaps it and turns the button yellow; a key press
//! paints a white bar along the top, one notch wider per key. With
//! `--frames` a marker moves along the bottom every 16 ms. Everything that
//! happens is printed, one line each, starting with "x11".
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const x11 = @import("x11.zig");

const gpa = std.heap.page_allocator;

var fd: sys.fd_t = undefined;
var out: x11.Out = .{};
var setup: x11.Setup = undefined;
var win: u32 = 0;
var menu: u32 = 0;
var gc: u32 = 0;
var wm_protocols: u32 = 0;
var wm_delete: u32 = 0;
var width: i32 = 400;
var height: i32 = 300;
var win_x: i32 = 0;
var win_y: i32 = 0;
var menu_open = false;
var button_yellow = false;
var keys_seen: u32 = 0;
var frames_seen: u32 = 0;

fn say(comptime fmt: []const u8, args: anytype) void {
    var b: [256]u8 = undefined;
    sys.writeAll(1, std.fmt.bufPrint(&b, "x11 " ++ fmt ++ "\n", args) catch return) catch {};
}

fn flush() void {
    if (out.bytes.items.len == 0) return;
    sys.writeAll(fd, out.bytes.items) catch sys.exit(3);
    out.bytes.clearRetainingCapacity();
}

fn fill(drawable: u32, x: i32, y: i32, w: i32, h: i32, color: u32) void {
    if (w <= 0 or h <= 0) return;
    _ = out.changeGc(gpa, gc, x11.gc_foreground, &.{color & 0xffffff});
    _ = out.fillRect(gpa, drawable, gc, @intCast(x), @intCast(y), @intCast(w), @intCast(h));
}

/// Paints the window as the Wayland mode does, pixel for pixel.
fn draw() void {
    fill(win, 0, 0, width, height, 0x2040c0);
    fill(win, 20, 20, 100, 40, if (button_yellow) 0xe0d020 else 0xc02020);
    fill(win, 20, 80, 40, 40, 0x9020c0);
    fill(win, 0, 0, @intCast(@min(@as(u32, @intCast(width)), keys_seen * 10)), 6, 0xffffff);
    const notches: u32 = @intCast(@max(1, @divTrunc(width, 10)));
    fill(win, @intCast((frames_seen % notches) * 10), height - 6, 10, 6, 0x20e0e0);
}

fn drawMenu() void {
    fill(menu, 0, 0, 120, 80, 0x20a040);
}

fn openMenu() void {
    if (menu_open) return;
    menu_open = true;
    if (menu == 0) {
        menu = setup.id_base | 3;
        _ = out.createWindow(gpa, .{
            .id = menu,
            .parent = setup.root,
            .w = 120,
            .h = 80,
            .depth = setup.root_depth,
            .visual = setup.root_visual,
            .bits = x11.cw.back_pixel | x11.cw.override_redirect | x11.cw.event_mask,
            .values = &.{ 0x20a040, 1, x11.mask.exposure | x11.mask.button_press },
        });
    }
    _ = out.configureWindow(gpa, menu, x11.config.x | x11.config.y | x11.config.stack_mode, &.{ @bitCast(win_x + 20), @bitCast(win_y + 60), x11.stack_above });
    _ = out.window(gpa, x11.op.map_window, menu);
    say("menu opens", .{});
}

fn closeMenu() void {
    if (!menu_open) return;
    menu_open = false;
    _ = out.window(gpa, x11.op.unmap_window, menu);
    say("menu closes", .{});
}

/// Reads until `want` bytes are in `buf` (blocking), for the setup.
fn readAtLeast(buf: *std.ArrayList(u8), want: usize) void {
    var chunk: [4096]u8 = undefined;
    while (buf.items.len < want) {
        var items = [_]sys.PollItem{sys.pollIn(fd)};
        sys.poll(&items, 5000);
        const n = sys.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => sys.exit(3),
        };
        if (n == 0) {
            say("the X server went away", .{});
            sys.exit(3);
        }
        buf.appendSlice(gpa, chunk[0..n]) catch sys.exit(3);
    }
}

fn readFile(path: []const u8, buf: []u8) []const u8 {
    var z: [512]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return "";
    const f = sys.openRead(p) catch return "";
    defer sys.close(f);
    const n = sys.read(f, buf) catch 0;
    return buf[0..n];
}

pub fn main(display: []const u8, auth: []const u8, title: []const u8, animate: bool) u8 {
    const number = x11.displayNumber(display) orelse {
        say("DISPLAY is not set to a local display: \"{s}\"", .{display});
        return 3;
    };
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/.X11-unix/X{d}", .{number}) catch return 3;
    fd = sys.connectUnix(path) catch {
        say("can't connect to {s}", .{path});
        return 3;
    };
    var file_buf: [4096]u8 = undefined;
    const cookie = x11.findCookie(readFile(auth, &file_buf), number);
    var setup_buf: [64]u8 = undefined;
    sys.writeAll(fd, x11.setupRequest(&setup_buf, cookie)) catch return 3;

    var in: std.ArrayList(u8) = .empty;
    readAtLeast(&in, 8);
    const len = x11.setupLength(in.items).?;
    readAtLeast(&in, len);
    setup = x11.parseSetup(in.items[0..len]) catch {
        say("the X server refused the connection", .{});
        return 3;
    };
    in.replaceRange(gpa, 0, len, &.{}) catch return 3;
    say("connected screen {d}x{d}", .{ setup.width, setup.height });

    const s_protocols = out.internAtom(gpa, "WM_PROTOCOLS");
    const s_delete = out.internAtom(gpa, "WM_DELETE_WINDOW");
    win = setup.id_base | 1;
    gc = setup.id_base | 2;
    _ = out.createWindow(gpa, .{
        .id = win,
        .parent = setup.root,
        .w = @intCast(width),
        .h = @intCast(height),
        .depth = setup.root_depth,
        .visual = setup.root_visual,
        .bits = x11.cw.back_pixel | x11.cw.event_mask,
        .values = &.{ 0x2040c0, x11.mask.exposure | x11.mask.button_press | x11.mask.key_press | x11.mask.key_release | x11.mask.structure_notify | x11.mask.focus_change },
    });
    _ = out.changeProperty(gpa, win, x11.atom.WM_NAME, x11.atom.STRING, 8, title);
    _ = out.changeProperty(gpa, win, x11.atom.WM_CLASS, x11.atom.STRING, 8, "headdesk-testclient\x00HeaddeskTest\x00");
    _ = out.createGc(gpa, gc, win, 0, &.{});
    flush();

    var pos: usize = 0;
    var mapped = false;
    var last_frame = sys.nowMs();
    while (true) {
        // the two atoms, then the window goes up with WM_DELETE_WINDOW
        if (!mapped and wm_protocols != 0 and wm_delete != 0) {
            mapped = true;
            _ = out.changePropertyWords(gpa, win, wm_protocols, x11.atom.ATOM, &.{wm_delete});
            _ = out.window(gpa, x11.op.map_window, win);
        }
        flush();
        var items = [_]sys.PollItem{sys.pollIn(fd)};
        sys.poll(&items, if (animate) 16 else -1);
        if (animate and sys.nowMs() - last_frame >= 16) {
            last_frame = sys.nowMs();
            frames_seen += 1;
            if (mapped) draw();
        }
        if (!sys.readable(items[0])) continue;
        var chunk: [8192]u8 = undefined;
        const n = sys.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return 3,
        };
        if (n == 0) {
            say("the X server went away", .{});
            return 0;
        }
        in.appendSlice(gpa, chunk[0..n]) catch return 3;
        pos = 0;
        while (x11.messageLength(in.items[pos..])) |m_len| {
            const m = in.items[pos .. pos + m_len];
            pos += m_len;
            switch (m[0] & 0x7f) {
                0 => say("error {d} for request {d}", .{ m[1], m[10] }),
                1 => {
                    const seq = x11.u16At(m, 2);
                    if (seq == @as(u16, @truncate(s_protocols))) wm_protocols = x11.u32At(m, 8);
                    if (seq == @as(u16, @truncate(s_delete))) wm_delete = x11.u32At(m, 8);
                },
                x11.ev.expose => {
                    if (x11.u16At(m, 16) != 0) continue;
                    if (x11.u32At(m, 4) == win) draw() else drawMenu();
                },
                x11.ev.configure_notify => {
                    if (x11.u32At(m, 8) != win) continue;
                    win_x = x11.i16At(m, 16);
                    win_y = x11.i16At(m, 18);
                    const w: i32 = x11.u16At(m, 20);
                    const h: i32 = x11.u16At(m, 22);
                    if (w != width or h != height) {
                        width = w;
                        height = h;
                        say("configure {d}x{d} at {d},{d}", .{ w, h, win_x, win_y });
                        draw();
                    }
                },
                x11.ev.map_notify => if (x11.u32At(m, 8) == win) say("mapped", .{}),
                x11.ev.button_press => {
                    const target = x11.u32At(m, 12);
                    const ex: i32 = x11.i16At(m, 24);
                    const ey: i32 = x11.i16At(m, 26);
                    say("button {d} down at {d},{d} in {s}", .{ m[1], ex, ey, if (target == win) "window" else "menu" });
                    if (m[1] != 1) continue;
                    if (target == menu and menu_open) {
                        closeMenu();
                        button_yellow = true;
                        draw();
                    } else if (menu_open) {
                        closeMenu();
                    } else if (target == win and ex >= 20 and ex < 120 and ey >= 20 and ey < 60) {
                        openMenu();
                    }
                },
                x11.ev.key_press => {
                    say("key {d} down", .{m[1]});
                    keys_seen += 1;
                    draw();
                },
                x11.ev.focus_in => say("focus in", .{}),
                x11.ev.focus_out => say("focus out", .{}),
                x11.ev.client_message => {
                    if (x11.u32At(m, 8) == wm_protocols and x11.u32At(m, 12) == wm_delete) {
                        say("closed by the window manager", .{});
                        flush();
                        return 0;
                    }
                },
                else => {},
            }
        }
        in.replaceRange(gpa, 0, pos, &.{}) catch return 3;
    }
}
