//! A small Wayland client for the tests: what an app does, without an app.
//!
//! It opens one window (blue) with a button (red, at 20,20, 100x40). A
//! left click on the button opens a menu below it (green, 120x80, a popup
//! with a grab); a click in the menu closes it and turns the button
//! yellow. A key press paints a white bar along the top, one notch wider
//! per key. `--frames` makes it move a marker along the bottom on every
//! frame the server lets through. Everything it is told is printed, one line each.
//!
//! It reads the keymap it is given and prints what its keys type
//! (`typed "..."`; Escape starts again). ctrl+c puts what was typed on the
//! clipboard, ctrl+v prints what is there (`pasted "..."`). A drag that
//! starts on the purple square (20,80, 40x40) offers text and a uri-list;
//! a drop on it is read and printed (`dropped "..."`). `--size WxH` keeps
//! that size whatever the server says; `--accept-uris` takes a uri-list
//! from a drop instead of text, `--refuse` takes nothing. `--keymap-out
//! FILE` writes each keymap it gets to FILE.
//!
//! `--x11` is the same window in X11 (testclient_x11.zig). `--dmabuf` hands
//! its pictures over through zwp_linux_dmabuf_v1 (a memfd in place of a
//! dma-buf), `--udmabuf` in a real dma-buf from /dev/udmabuf, and
//! `--dmabuf-tiled` with a tiled modifier, which the server must refuse.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const wire = @import("wire.zig");
const x11_client = @import("testclient_x11.zig");
const keymap = @import("keymap.zig");

const gpa = std.heap.page_allocator;

var fd: sys.fd_t = undefined;
var out: wire.Out = .{};
var next_id: u32 = 3;

var compositor: u32 = 0;
var shm: u32 = 0;
var seat: u32 = 0;
var wm_base: u32 = 0;
var pointer: u32 = 0;
var keyboard: u32 = 0;
var dmabuf: u32 = 0;
var sync_cb: u32 = 0;
var registry_done = false;

const BufferKind = enum { shm, memfd_dmabuf, udmabuf, tiled };
var buffer_kind: BufferKind = .shm;
var params: u32 = 0;

var ddm: u32 = 0;
var data_device: u32 = 0;

var fixed_size = false;
var accept_uris = false;
var refuse = false;
var keymap_out: ?[]const u8 = null;
var title: []const u8 = "testclient";
/// Descriptors that came with events, in order.
var fd_queue: [16]sys.fd_t = undefined;
var fd_count: usize = 0;
var map_text: []u8 = &.{};
var mods: u32 = 0;
var key_serial: u32 = 0;
var typed_buf: [400]u8 = undefined;
var typed_len: usize = 0;

/// Offers the server made, with the types each holds.
const OfferInfo = struct { id: u32 = 0, mimes: [8][64]u8 = undefined, lens: [8]usize = @splat(0), count: usize = 0 };
var offers: [8]OfferInfo = @splat(.{});
var selection_offer: u32 = 0;
var dnd_offer: u32 = 0;
var dnd_mime: []const u8 = "";
var copy_source: u32 = 0;
var copy_data: [400]u8 = undefined;
var copy_len: usize = 0;
var drag_source: u32 = 0;
var drag_armed = false;
var drag_serial: u32 = 0;
var drag_x: i32 = 0;
var drag_y: i32 = 0;
/// A pipe being read: a paste or a drop.
var read_fd: sys.fd_t = -1;
var read_what: []const u8 = "";
var read_buf: [4096]u8 = undefined;
var read_len: usize = 0;

var surface: u32 = 0;
var xdg_surface: u32 = 0;
var toplevel: u32 = 0;
var width: i32 = 400;
var height: i32 = 300;
var button_yellow = false;
var keys_seen: u32 = 0;
var frames_seen: u32 = 0;
var animate = false;
var frame_cb: u32 = 0;
var last_frame_at: u32 = 0;

var popup_surface: u32 = 0;
var popup_xdg: u32 = 0;
var popup: u32 = 0;

var pointer_surface: u32 = 0;
var pointer_x: i32 = 0;
var pointer_y: i32 = 0;
var last_serial: u32 = 0;

const Buf = struct { id: u32 = 0, map: ?sys.Mapping = null, w: i32 = 0, h: i32 = 0 };
var window_buf: Buf = .{};
var popup_buf: Buf = .{};

fn say(comptime fmt: []const u8, args: anytype) void {
    var b: [256]u8 = undefined;
    sys.writeAll(1, std.fmt.bufPrint(&b, fmt ++ "\n", args) catch return) catch {};
}

fn newId() u32 {
    defer next_id += 1;
    return next_id;
}

fn send(object: u32, opcode: u16, args: anytype) void {
    out.msg(gpa, object, opcode, args);
}

fn flush() void {
    if (out.bytes.items.len == 0) return;
    sys.sendWithFds(fd, out.bytes.items, out.fds.items) catch sys.exit(3);
    for (out.fds.items) |f| sys.close(f);
    out.bytes.clearRetainingCapacity();
    out.fds.clearRetainingCapacity();
}

const xrgb8888: u32 = 0x34325258;

/// A dma-buf of `size` bytes made from a memfd by /dev/udmabuf, and the
/// memfd to draw in. Exits with 4 when this system can't make one.
fn udmabuf(size: usize) [2]sys.fd_t {
    const mem_rc = linux.memfd_create("testclient-udmabuf", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    if (linux.errno(mem_rc) != .SUCCESS) noUdmabuf("memfd_create");
    const mem: sys.fd_t = @intCast(mem_rc);
    if (linux.errno(linux.ftruncate(mem, @intCast(size))) != .SUCCESS) noUdmabuf("ftruncate");
    if (linux.errno(linux.fcntl(mem, 1033, 2)) != .SUCCESS) noUdmabuf("sealing the memfd"); // F_ADD_SEALS, F_SEAL_SHRINK
    const dev_rc = linux.open("/dev/udmabuf", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(dev_rc) != .SUCCESS) noUdmabuf(@tagName(linux.errno(dev_rc)));
    const dev: sys.fd_t = @intCast(dev_rc);
    defer sys.close(dev);
    var create = extern struct { memfd: u32, flags: u32, offset: u64, size: u64 }{ .memfd = @intCast(mem), .flags = 1, .offset = 0, .size = size };
    const rc = linux.ioctl(dev, 0x40187542, @intFromPtr(&create)); // UDMABUF_CREATE
    if (linux.errno(rc) != .SUCCESS) noUdmabuf("UDMABUF_CREATE");
    return .{ @intCast(rc), mem };
}

fn noUdmabuf(why: []const u8) noreturn {
    say("no udmabuf: {s}", .{why});
    sys.exit(4);
}

/// A fresh buffer of `w` x `h`, replacing `b`: shared memory, or a dma-buf.
fn makeBuffer(b: *Buf, w: i32, h: i32) void {
    if (buffer_kind != .shm and dmabuf != 0) return makeDmabuf(b, w, h);
    if (b.id != 0) send(b.id, 0, .{});
    if (b.map) |m| sys.unmap(m);
    const size: usize = @intCast(w * h * 4);
    const mem = sys.memfd("testclient", size) catch sys.exit(3);
    b.map = sys.mapShared(mem, size, true) catch sys.exit(3);
    const pool = newId();
    send(shm, 0, .{ pool, wire.Fd{ .fd = mem }, @as(i32, @intCast(size)) });
    b.id = newId();
    send(pool, 0, .{ b.id, @as(i32, 0), w, h, w * 4, @as(u32, 1) });
    send(pool, 1, .{});
    b.w = w;
    b.h = h;
}

fn makeDmabuf(b: *Buf, w: i32, h: i32) void {
    if (b.id != 0) send(b.id, 0, .{});
    if (b.map) |m| sys.unmap(m);
    const page = 4096;
    const size: usize = (@as(usize, @intCast(w * h * 4)) + page - 1) / page * page;
    var fd_sent: sys.fd_t = undefined;
    var fd_drawn: sys.fd_t = undefined;
    if (buffer_kind == .udmabuf) {
        const both = udmabuf(size);
        fd_sent = both[0];
        fd_drawn = both[1];
    } else {
        fd_drawn = sys.memfd("testclient", size) catch sys.exit(3);
        fd_sent = fd_drawn;
    }
    b.map = sys.mapShared(fd_drawn, size, true) catch sys.exit(3);
    if (fd_drawn != fd_sent) sys.close(fd_drawn);
    const modifier: u64 = if (buffer_kind == .tiled) 0x0100000000000001 else 0;
    params = newId();
    send(dmabuf, 1, .{params});
    send(params, 1, .{ wire.Fd{ .fd = fd_sent }, @as(u32, 0), @as(u32, 0), @as(u32, @intCast(w * 4)), @as(u32, @truncate(modifier >> 32)), @as(u32, @truncate(modifier)) });
    b.id = newId();
    send(params, 3, .{ b.id, w, h, xrgb8888, @as(u32, 0) });
    b.w = w;
    b.h = h;
    say("dmabuf {d}x{d} sent{s}", .{ w, h, if (buffer_kind == .udmabuf) " (udmabuf)" else "" });
}

fn fill(b: *Buf, x0: i32, y0: i32, w: i32, h: i32, color: u32) void {
    const px: []u32 = @alignCast(std.mem.bytesAsSlice(u32, b.map.?));
    var y = @max(0, y0);
    while (y < @min(b.h, y0 + h)) : (y += 1) {
        var x = @max(0, x0);
        while (x < @min(b.w, x0 + w)) : (x += 1) px[@intCast(y * b.w + x)] = color;
    }
}

/// Paints over what is there, part by part: the buffer is shared with the
/// server, which must never read a half-painted picture.
fn drawWindow() void {
    if (window_buf.w != width or window_buf.h != height) {
        makeBuffer(&window_buf, width, height);
        fill(&window_buf, 0, 0, width, height, 0xff2040c0);
    }
    fill(&window_buf, 20, 20, 100, 40, if (button_yellow) 0xffe0d020 else 0xffc02020);
    fill(&window_buf, 20, 80, 40, 40, 0xff9020c0);
    fill(&window_buf, 0, 0, @intCast(@min(@as(u32, @intCast(width)), keys_seen * 10)), 6, 0xffffffff);
    // a marker that moves one notch per frame, round and round
    const notches: u32 = @intCast(@divTrunc(width, 10));
    if (frames_seen > 0) fill(&window_buf, @intCast(((frames_seen - 1) % notches) * 10), height - 6, 10, 6, 0xff2040c0);
    fill(&window_buf, @intCast((frames_seen % notches) * 10), height - 6, 10, 6, 0xff20e0e0);
    send(surface, 1, .{ window_buf.id, @as(i32, 0), @as(i32, 0) });
    send(surface, 2, .{ @as(i32, 0), @as(i32, 0), width, height });
    if (animate) {
        frame_cb = newId();
        send(surface, 3, .{frame_cb});
    }
    send(surface, 6, .{});
}

fn openPopup() void {
    if (popup != 0) return;
    const positioner = newId();
    send(wm_base, 1, .{positioner});
    send(positioner, 1, .{ @as(i32, 120), @as(i32, 80) });
    send(positioner, 2, .{ @as(i32, 20), @as(i32, 20), @as(i32, 100), @as(i32, 40) });
    send(positioner, 3, .{@as(u32, 6)}); // anchor: bottom left
    send(positioner, 4, .{@as(u32, 8)}); // gravity: bottom right
    popup_surface = newId();
    send(compositor, 0, .{popup_surface});
    popup_xdg = newId();
    send(wm_base, 2, .{ popup_xdg, popup_surface });
    popup = newId();
    send(popup_xdg, 2, .{ popup, xdg_surface, positioner });
    send(popup, 1, .{ seat, last_serial });
    send(positioner, 0, .{});
    send(popup_surface, 6, .{});
    say("popup asked", .{});
}

fn closePopup() void {
    if (popup == 0) return;
    send(popup, 0, .{});
    send(popup_xdg, 0, .{});
    send(popup_surface, 0, .{});
    popup = 0;
    popup_xdg = 0;
    popup_surface = 0;
    say("popup closed", .{});
}

fn takeFd() ?sys.fd_t {
    if (fd_count == 0) return null;
    const f = fd_queue[0];
    std.mem.copyForwards(sys.fd_t, fd_queue[0 .. fd_count - 1], fd_queue[1..fd_count]);
    fd_count -= 1;
    return f;
}

fn offerInfo(id: u32) ?*OfferInfo {
    for (&offers) |*o| {
        if (o.id == id and id != 0) return o;
    }
    return null;
}

fn hasMime(o: *const OfferInfo, mime: []const u8) bool {
    for (0..o.count) |i| {
        if (std.mem.eql(u8, o.mimes[i][0..o.lens[i]], mime)) return true;
    }
    return false;
}

fn forgetOffer(id: u32) void {
    if (offerInfo(id)) |o| o.* = .{};
}

/// Asks for the data of an offer and reads it into `read_buf`.
fn receive(offer: u32, mime: []const u8, what: []const u8) void {
    if (read_fd >= 0) return;
    const fds = sys.pipe() catch return;
    send(offer, 1, .{ mime, wire.Fd{ .fd = fds[1] } });
    read_fd = fds[0];
    read_what = what;
    read_len = 0;
}

/// Prints `label "text"` with the text on one line.
fn sayText(label: []const u8, text: []const u8) void {
    var b: [512]u8 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (n + 2 >= b.len) break;
        if (c == '\n' or c == '\r') {
            b[n] = '\\';
            b[n + 1] = if (c == '\n') 'n' else 'r';
            n += 2;
        } else {
            b[n] = c;
            n += 1;
        }
    }
    say("{s} \"{s}\"", .{ label, b[0..n] });
}

fn sendData(out_fd: sys.fd_t, mime: []const u8, data: []const u8) void {
    sys.writeAll(out_fd, data) catch {};
    sys.close(out_fd);
    say("sent {s}", .{mime});
}

fn copyTyped() void {
    if (ddm == 0 or data_device == 0) return;
    if (copy_source != 0) send(copy_source, 1, .{});
    copy_source = newId();
    send(ddm, 0, .{copy_source});
    send(copy_source, 0, .{@as([]const u8, "text/plain;charset=utf-8")});
    send(copy_source, 0, .{@as([]const u8, "UTF8_STRING")});
    @memcpy(copy_data[0..typed_len], typed_buf[0..typed_len]);
    copy_len = typed_len;
    send(data_device, 1, .{ copy_source, key_serial });
    sayText("copied", copy_data[0..copy_len]);
}

fn startDrag() void {
    if (ddm == 0 or data_device == 0 or drag_source != 0) return;
    drag_source = newId();
    send(ddm, 0, .{drag_source});
    send(drag_source, 0, .{@as([]const u8, "text/plain;charset=utf-8")});
    send(drag_source, 0, .{@as([]const u8, "text/uri-list")});
    send(drag_source, 2, .{@as(u32, 3)}); // copy and move
    send(data_device, 0, .{ drag_source, surface, @as(u32, 0), drag_serial });
    drag_armed = false;
    say("drag started", .{});
}

fn event(object: u32, opcode: u16, r: *wire.Reader) !void {
    if (object == 1) {
        if (opcode == 0) {
            _ = try r.uint();
            _ = try r.uint();
            say("error from the server: {s}", .{(try r.string()) orelse ""});
            flush();
            sys.exit(3);
        }
        return; // delete_id
    }
    if (object == 2) {
        if (opcode != 0) return;
        const name = try r.uint();
        const iface = (try r.string()) orelse "";
        const version = try r.uint();
        const want = [_]struct { n: []const u8, v: u32, id: *u32 }{
            .{ .n = "wl_compositor", .v = 4, .id = &compositor },
            .{ .n = "wl_shm", .v = 1, .id = &shm },
            .{ .n = "wl_seat", .v = 5, .id = &seat },
            .{ .n = "xdg_wm_base", .v = 2, .id = &wm_base },
            .{ .n = "zwp_linux_dmabuf_v1", .v = 3, .id = &dmabuf },
            .{ .n = "wl_data_device_manager", .v = 3, .id = &ddm },
        };
        for (want) |w| {
            if (!std.mem.eql(u8, iface, w.n)) continue;
            w.id.* = newId();
            send(2, 0, .{ name, w.n, @min(version, w.v), w.id.* });
        }
        return;
    }
    if (params != 0 and object == params) {
        if (opcode == 1) say("dmabuf failed", .{});
        return;
    }
    if (object == wm_base) {
        if (opcode == 0) send(wm_base, 3, .{try r.uint()});
        return;
    }
    if (object == seat) {
        if (opcode == 0) {
            const caps = try r.uint();
            if (caps & 1 != 0 and pointer == 0) {
                pointer = newId();
                send(seat, 0, .{pointer});
            }
            if (caps & 2 != 0 and keyboard == 0) {
                keyboard = newId();
                send(seat, 1, .{keyboard});
            }
            if (ddm != 0 and data_device == 0) {
                data_device = newId();
                send(ddm, 1, .{ data_device, seat });
            }
        }
        return;
    }
    if (object == toplevel) {
        switch (opcode) {
            0 => {
                const w = try r.int();
                const h = try r.int();
                if (w > 0 and h > 0 and !fixed_size) {
                    width = w;
                    height = h;
                }
                say("configure {d}x{d}", .{ w, h });
            },
            1 => {
                say("close", .{});
                flush();
                sys.exit(0);
            },
            else => {},
        }
        return;
    }
    if (object == xdg_surface) {
        if (opcode == 0) {
            send(xdg_surface, 4, .{try r.uint()});
            drawWindow();
        }
        return;
    }
    if (popup != 0 and object == popup) {
        switch (opcode) {
            0 => say("popup configure {d},{d} {d}x{d}", .{ try r.int(), try r.int(), try r.int(), try r.int() }),
            1 => {
                say("popup done", .{});
                closePopup();
            },
            else => {},
        }
        return;
    }
    if (popup_xdg != 0 and object == popup_xdg) {
        if (opcode == 0) {
            send(popup_xdg, 4, .{try r.uint()});
            if (popup_buf.w != 120) makeBuffer(&popup_buf, 120, 80);
            fill(&popup_buf, 0, 0, 120, 80, 0xff20a040);
            send(popup_surface, 1, .{ popup_buf.id, @as(i32, 0), @as(i32, 0) });
            send(popup_surface, 2, .{ @as(i32, 0), @as(i32, 0), @as(i32, 120), @as(i32, 80) });
            send(popup_surface, 6, .{});
            say("popup drawn", .{});
        }
        return;
    }
    if (sync_cb != 0 and object == sync_cb) {
        registry_done = true;
        sync_cb = 0;
        return;
    }
    if (frame_cb != 0 and object == frame_cb) {
        frame_cb = 0;
        frames_seen += 1;
        const at = try r.uint();
        say("frame {d} +{d}", .{ frames_seen, if (frames_seen == 1) 0 else at -% last_frame_at });
        last_frame_at = at;
        drawWindow();
        return;
    }
    if (data_device != 0 and object == data_device) {
        switch (opcode) {
            0 => {
                const id = try r.uint();
                for (&offers) |*o| {
                    if (o.id == 0) {
                        o.* = .{ .id = id };
                        break;
                    }
                }
            },
            1 => {
                const serial = try r.uint();
                _ = try r.uint();
                const x: i32 = @intFromFloat((try r.fixed()).toFloat());
                const y: i32 = @intFromFloat((try r.fixed()).toFloat());
                dnd_offer = try r.uint();
                say("drag enter {d},{d}", .{ x, y });
                const o = offerInfo(dnd_offer) orelse return;
                const want: []const u8 = if (accept_uris) "text/uri-list" else "text/plain;charset=utf-8";
                dnd_mime = if (hasMime(o, want) and !refuse) want else "";
                send(dnd_offer, 0, .{ serial, @as(?[]const u8, if (dnd_mime.len > 0) dnd_mime else null) });
                send(dnd_offer, 4, .{ @as(u32, 3), @as(u32, 1) }); // copy or move; copy preferred
            },
            2 => {
                say("drag leave", .{});
                if (dnd_offer != 0) {
                    send(dnd_offer, 2, .{});
                    forgetOffer(dnd_offer);
                }
                dnd_offer = 0;
            },
            4 => {
                say("drop", .{});
                if (dnd_offer != 0 and dnd_mime.len > 0) receive(dnd_offer, dnd_mime, "dropped");
            },
            5 => {
                const id = try r.uint();
                if (selection_offer != 0 and selection_offer != id) {
                    send(selection_offer, 2, .{});
                    forgetOffer(selection_offer);
                }
                selection_offer = id;
                if (offerInfo(id)) |o| {
                    say("selection offered: {d} types", .{o.count});
                } else say("selection empty", .{});
            },
            else => {},
        }
        return;
    }
    if (offerInfo(object)) |o| {
        switch (opcode) {
            0 => {
                const mime = (try r.string()) orelse "";
                if (o.count < o.mimes.len and mime.len <= 64) {
                    @memcpy(o.mimes[o.count][0..mime.len], mime);
                    o.lens[o.count] = mime.len;
                    o.count += 1;
                }
            },
            2 => say("drop action {d}", .{try r.uint()}),
            else => {},
        }
        return;
    }
    if (copy_source != 0 and object == copy_source) {
        switch (opcode) {
            1 => {
                const mime = (try r.string()) orelse "";
                const f = takeFd() orelse return;
                sendData(f, mime, copy_data[0..copy_len]);
            },
            2 => {
                say("copy cancelled", .{});
                send(copy_source, 1, .{});
                copy_source = 0;
            },
            else => {},
        }
        return;
    }
    if (drag_source != 0 and object == drag_source) {
        switch (opcode) {
            0 => say("drag target {s}", .{(try r.string()) orelse "none"}),
            1 => {
                const mime = (try r.string()) orelse "";
                const f = takeFd() orelse return;
                var b: [300]u8 = undefined;
                const data = if (std.mem.eql(u8, mime, "text/uri-list"))
                    std.fmt.bufPrint(&b, "file:///tmp/{s}.txt\r\n", .{title}) catch ""
                else
                    std.fmt.bufPrint(&b, "dragged from {s}", .{title}) catch "";
                sendData(f, mime, data);
            },
            2, 4 => {
                say("drag {s}", .{if (opcode == 2) "cancelled" else "finished"});
                send(drag_source, 1, .{});
                drag_source = 0;
            },
            3 => say("drag drop performed", .{}),
            5 => say("drag action {d}", .{try r.uint()}),
            else => {},
        }
        return;
    }
    if (object == pointer) {
        switch (opcode) {
            0 => {
                last_serial = try r.uint();
                pointer_surface = try r.uint();
                pointer_x = @intFromFloat((try r.fixed()).toFloat());
                pointer_y = @intFromFloat((try r.fixed()).toFloat());
                say("enter {s} {d},{d}", .{ if (pointer_surface == surface) "window" else "popup", pointer_x, pointer_y });
            },
            1 => {
                say("leave", .{});
                pointer_surface = 0;
            },
            2 => {
                _ = try r.uint();
                pointer_x = @intFromFloat((try r.fixed()).toFloat());
                pointer_y = @intFromFloat((try r.fixed()).toFloat());
                if (drag_armed and (@abs(pointer_x - drag_x) > 4 or @abs(pointer_y - drag_y) > 4)) startDrag();
            },
            3 => {
                last_serial = try r.uint();
                _ = try r.uint();
                const button = try r.uint();
                const state = try r.uint();
                say("button 0x{x} {s} at {d},{d}", .{ button, if (state == 1) "down" else "up", pointer_x, pointer_y });
                if (button == 0x110 and state == 0) drag_armed = false;
                if (state != 1 or button != 0x110) return;
                if (popup == 0 and pointer_surface == surface and pointer_x >= 20 and pointer_x < 60 and pointer_y >= 80 and pointer_y < 120) {
                    drag_armed = true;
                    drag_serial = last_serial;
                    drag_x = pointer_x;
                    drag_y = pointer_y;
                    return;
                }
                if (popup != 0 and pointer_surface == popup_surface) {
                    closePopup();
                    button_yellow = true;
                    drawWindow();
                } else if (popup != 0) {
                    closePopup();
                } else if (pointer_surface == surface and pointer_x >= 20 and pointer_x < 120 and pointer_y >= 20 and pointer_y < 60) {
                    openPopup();
                }
            },
            4 => {
                _ = try r.uint();
                const axis = try r.uint();
                say("scroll axis {d} by {d}", .{ axis, @as(i32, @intFromFloat((try r.fixed()).toFloat())) });
            },
            else => {},
        }
        return;
    }
    if (object == keyboard) {
        switch (opcode) {
            0 => {
                const format = try r.uint();
                const size = try r.uint();
                say("keymap format {d}, {d} bytes", .{ format, size });
                const f = takeFd() orelse return;
                defer sys.close(f);
                const m = sys.mapShared(f, size, false) catch return;
                defer sys.unmap(m);
                gpa.free(map_text);
                map_text = gpa.dupe(u8, m) catch &.{};
                if (keymap_out) |path| {
                    var pb: [512]u8 = undefined;
                    const z = std.fmt.bufPrintSentinel(&pb, "{s}", .{path}, 0) catch return;
                    const out_fd = sys.create(z) catch return;
                    defer sys.close(out_fd);
                    sys.writeAll(out_fd, std.mem.sliceTo(map_text, 0)) catch {};
                }
            },
            1 => say("keyboard enter", .{}),
            2 => say("keyboard leave", .{}),
            3 => {
                key_serial = try r.uint();
                _ = try r.uint();
                const code = try r.uint();
                const state = try r.uint();
                say("key {d} {s}", .{ code, if (state == 1) "down" else "up" });
                if (state == 1) {
                    keys_seen += 1;
                    drawWindow();
                    if (code == 1) {
                        typed_len = 0;
                        say("typed cleared", .{});
                        return;
                    }
                    const cp = keymap.decode(map_text, code, mods) orelse (if (code == 28) @as(u21, '\n') else if (code == 15) @as(u21, '\t') else return);
                    if (mods & keymap.Mods.ctrl != 0) {
                        if (cp == 'c') copyTyped();
                        if (cp == 'v' and selection_offer != 0) {
                            if (offerInfo(selection_offer)) |o| {
                                if (hasMime(o, "text/plain;charset=utf-8")) receive(selection_offer, "text/plain;charset=utf-8", "pasted");
                            }
                        }
                        return;
                    }
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &b) catch return;
                    if (typed_len + n <= typed_buf.len) {
                        @memcpy(typed_buf[typed_len..][0..n], b[0..n]);
                        typed_len += n;
                    }
                    sayText("typed", typed_buf[0..typed_len]);
                }
            },
            4 => {
                _ = try r.uint();
                const depressed = try r.uint();
                const latched = try r.uint();
                const locked = try r.uint();
                mods = depressed | latched | locked;
                say("modifiers {d}", .{depressed});
            },
            else => {},
        }
        return;
    }
    // buffer releases, surface enter, callbacks of sync: nothing to do
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var runtime: []const u8 = "";
    var display: []const u8 = "wayland-0";
    for (init.environ.block.slice) |entry| {
        const e = std.mem.span(entry.?);
        if (std.mem.startsWith(u8, e, "XDG_RUNTIME_DIR=")) runtime = e["XDG_RUNTIME_DIR=".len..];
        if (std.mem.startsWith(u8, e, "WAYLAND_DISPLAY=")) display = e["WAYLAND_DISPLAY=".len..];
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const args = init.args.toSlice(arena_state.allocator()) catch return 3;
    var x11_mode = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--frames")) {
            animate = true;
        } else if (std.mem.eql(u8, a, "--x11")) {
            x11_mode = true;
        } else if (std.mem.eql(u8, a, "--dmabuf")) {
            buffer_kind = .memfd_dmabuf;
        } else if (std.mem.eql(u8, a, "--udmabuf")) {
            buffer_kind = .udmabuf;
        } else if (std.mem.eql(u8, a, "--dmabuf-tiled")) {
            buffer_kind = .tiled;
        } else if (std.mem.eql(u8, a, "--accept-uris")) {
            accept_uris = true;
        } else if (std.mem.eql(u8, a, "--refuse")) {
            refuse = true;
        } else if (std.mem.eql(u8, a, "--keymap-out") and i + 1 < args.len) {
            i += 1;
            keymap_out = args[i];
        } else if (std.mem.eql(u8, a, "--size") and i + 1 < args.len) {
            i += 1;
            const sz: []const u8 = args[i];
            const x = std.mem.findScalar(u8, sz, 'x') orelse return 3;
            width = std.fmt.parseInt(i32, sz[0..x], 10) catch return 3;
            height = std.fmt.parseInt(i32, sz[x + 1 ..], 10) catch return 3;
            fixed_size = true;
        } else title = a;
    }
    if (x11_mode) {
        var x_display: []const u8 = "";
        var x_auth: []const u8 = "";
        for (init.environ.block.slice) |entry| {
            const e = std.mem.span(entry.?);
            if (std.mem.startsWith(u8, e, "DISPLAY=")) x_display = e["DISPLAY=".len..];
            if (std.mem.startsWith(u8, e, "XAUTHORITY=")) x_auth = e["XAUTHORITY=".len..];
        }
        return x11_client.main(x_display, x_auth, title, animate);
    }
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ runtime, display }) catch return 3;
    fd = sys.connectUnix(path) catch {
        say("can't connect to {s}", .{path});
        return 3;
    };
    send(1, 1, .{@as(u32, 2)}); // get_registry
    sync_cb = newId();
    send(1, 0, .{sync_cb}); // the registry has been sent when this is done

    var in: [wire.max_message * 2]u8 = undefined;
    var in_len: usize = 0;
    var fds: [sys.max_fds]sys.fd_t = undefined;
    var started = false;
    while (true) {
        // the dma-buf modes wait for the registry's end (a sync) to know whether there is dmabuf
        if (!started and compositor != 0 and shm != 0 and wm_base != 0 and seat != 0 and (buffer_kind == .shm or registry_done)) {
            if (buffer_kind != .shm and dmabuf == 0) {
                say("no zwp_linux_dmabuf_v1", .{});
                flush();
                return 3;
            }
            started = true;
            surface = newId();
            send(compositor, 0, .{surface});
            xdg_surface = newId();
            send(wm_base, 2, .{ xdg_surface, surface });
            toplevel = newId();
            send(xdg_surface, 1, .{toplevel});
            send(toplevel, 2, .{title});
            send(toplevel, 3, .{@as([]const u8, "headdesk.testclient")});
            send(surface, 6, .{});
        }
        flush();
        var items = [_]sys.PollItem{ sys.pollIn(fd), sys.pollIn(if (read_fd >= 0) read_fd else -1) };
        sys.poll(&items, -1);
        if (read_fd >= 0 and sys.readable(items[1])) {
            const n = sys.read(read_fd, read_buf[read_len..]) catch 0;
            read_len += n;
            if (n == 0 or read_len == read_buf.len) {
                sys.close(read_fd);
                read_fd = -1;
                sayText(read_what, read_buf[0..read_len]);
                if (std.mem.eql(u8, read_what, "dropped") and dnd_offer != 0) {
                    send(dnd_offer, 3, .{}); // finish
                    send(dnd_offer, 2, .{});
                    forgetOffer(dnd_offer);
                    dnd_offer = 0;
                }
            }
        }
        if (!sys.readable(items[0])) continue;
        const got = sys.recvWithFds(fd, in[in_len..], &fds) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return 3,
        };
        for (fds[0..got.fds]) |f| {
            if (fd_count < fd_queue.len) {
                fd_queue[fd_count] = f;
                fd_count += 1;
            } else sys.close(f);
        }
        if (got.bytes == 0) {
            say("the server went away", .{});
            return 0;
        }
        in_len += got.bytes;
        var pos: usize = 0;
        while (wire.header(in[pos..in_len])) |h| {
            if (h.size < wire.header_len or pos + h.size > in_len) break;
            var r: wire.Reader = .{ .data = in[pos + wire.header_len .. pos + h.size] };
            event(h.object, h.opcode, &r) catch return 3;
            pos += h.size;
        }
        std.mem.copyForwards(u8, in[0 .. in_len - pos], in[pos..in_len]);
        in_len -= pos;
    }
}
