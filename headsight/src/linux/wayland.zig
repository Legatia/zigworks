//! A Wayland client that takes pictures through wlroots' screencopy protocol
//! (zwlr_screencopy_manager_v1), written over the socket: no libwayland.
//! Windows come from sway's IPC (sway.zig) and are captured as their
//! rectangle of the output.
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const common = @import("common.zig");
const sway = @import("sway.zig");

pub const Error = error{ Problem, Gone, OutOfMemory };

/// One message: the object, the opcode and the arguments as bytes.
pub const Msg = struct { id: u32, op: u16, args: []const u8 };

/// Splits the first whole message off `buf`; null until it is all there.
pub fn nextMsg(buf: []const u8) ?struct { msg: Msg, len: usize } {
    if (buf.len < 8) return null;
    const id = std.mem.readInt(u32, buf[0..4], .native);
    const word = std.mem.readInt(u32, buf[4..8], .native);
    const size: usize = word >> 16;
    if (size < 8 or buf.len < size) return null;
    return .{ .msg = .{ .id = id, .op = @truncate(word), .args = buf[8..size] }, .len = size };
}

/// Reads arguments of a message in order.
pub const Args = struct {
    b: []const u8,
    i: usize = 0,

    pub fn uint(a: *Args) u32 {
        if (a.i + 4 > a.b.len) return 0;
        defer a.i += 4;
        return std.mem.readInt(u32, a.b[a.i..][0..4], .native);
    }
    pub fn int(a: *Args) i32 {
        return @bitCast(a.uint());
    }
    pub fn string(a: *Args) []const u8 {
        const n = a.uint();
        if (n == 0 or a.i + n > a.b.len) return "";
        defer a.i += (n + 3) & ~@as(usize, 3);
        return a.b[a.i .. a.i + n - 1]; // without the NUL
    }
};

pub const Arg = union(enum) { uint: u32, int: i32, string: []const u8 };

/// Encodes a request into `out`.
pub fn encode(out: []u8, id: u32, opcode: u16, args: []const Arg) []u8 {
    var i: usize = 8;
    for (args) |a| switch (a) {
        .uint => |v| {
            std.mem.writeInt(u32, out[i..][0..4], v, .native);
            i += 4;
        },
        .int => |v| {
            std.mem.writeInt(i32, out[i..][0..4], v, .native);
            i += 4;
        },
        .string => |s| {
            std.mem.writeInt(u32, out[i..][0..4], @intCast(s.len + 1), .native);
            i += 4;
            @memcpy(out[i..][0..s.len], s);
            const padded = (s.len + 1 + 3) & ~@as(usize, 3);
            @memset(out[i + s.len .. i + padded], 0);
            i += padded;
        },
    };
    std.mem.writeInt(u32, out[0..4], id, .native);
    std.mem.writeInt(u32, out[4..8], (@as(u32, @intCast(i)) << 16) | opcode, .native);
    return out[0..i];
}

// wl_shm formats
const ARGB8888 = 0;
const XRGB8888 = 1;
const ABGR8888 = 0x34324241;
const XBGR8888 = 0x34324258;

fn formatOk(f: u32) bool {
    return f == ARGB8888 or f == XRGB8888 or f == ABGR8888 or f == XBGR8888;
}

const Output = struct { id: u32, name: [64]u8 = undefined, name_len: usize = 0, scale: i32 = 1 };

const Frame = struct {
    id: u32,
    format: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    stride: u32 = 0,
    have_buffer: bool = false,
    buffer_done: bool = false,
    copied: bool = false,
    y_invert: bool = false,
    ready: bool = false,
    failed: bool = false,
};

const Buffer = struct { shm: sys.Shm, pool: u32, buffer: u32, format: u32, w: u32, h: u32, stride: u32 };

pub const Client = struct {
    alloc: std.mem.Allocator,
    fd: sys.fd_t,
    next_id: u32 = 2,
    rbuf: std.ArrayList(u8) = .empty,
    registry: u32 = 0,
    shm: u32 = 0,
    mgr: u32 = 0,
    mgr_version: u32 = 0,
    ext_capture: bool = false,
    outputs: std.ArrayList(Output) = .empty,
    pending_cb: u32 = 0,
    cb_done: bool = false,
    frame: ?Frame = null,
    buf: ?Buffer = null,
    /// The window being watched: where it is on its output.
    win: ?sway.Placed = null,
    win_checked_ms: u64 = 0,

    /// Connects to $WAYLAND_DISPLAY. On failure the reason is in why.text().
    pub fn open(alloc: std.mem.Allocator) Error!Client {
        const name = sys.getenv("WAYLAND_DISPLAY") orelse "wayland-0";
        var path_buf: [256]u8 = undefined;
        const path = if (name[0] == '/') name else std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ sys.getenv("XDG_RUNTIME_DIR") orelse return why.set("WAYLAND_DISPLAY is set but XDG_RUNTIME_DIR is not, so the compositor's socket can't be found", .{}), name }) catch return why.set("the Wayland socket's path is too long", .{});
        const fd = sys.connectUnix(path, false) catch return why.set("can't connect to the Wayland compositor at {s}", .{path});
        var c = Client{ .alloc = alloc, .fd = fd };
        errdefer c.close();
        c.registry = c.newId();
        try c.send(1, 1, &.{.{ .uint = c.registry }}); // wl_display.get_registry
        try c.roundtrip();
        if (c.mgr == 0) {
            const desktop = sys.getenv("XDG_CURRENT_DESKTOP") orelse "this Wayland compositor";
            return why.set("{s} offers no wlroots screencopy{s}, so headsight can't capture its screen. GNOME and KDE need the xdg-desktop-portal ScreenCast, which headsight doesn't use yet; sway and other wlroots compositors work, and X11 sessions work through DISPLAY", .{ desktop, if (c.ext_capture) " (only ext-image-copy-capture, not read yet)" else "" });
        }
        if (c.shm == 0 or c.outputs.items.len == 0) return why.set("the Wayland compositor offers no shared memory buffers or no output", .{});
        try c.roundtrip(); // the outputs' names and scales
        return c;
    }

    pub fn close(c: *Client) void {
        c.dropBuffer();
        c.rbuf.deinit(c.alloc);
        c.outputs.deinit(c.alloc);
        sys.close(c.fd);
    }

    fn newId(c: *Client) u32 {
        defer c.next_id += 1;
        return c.next_id;
    }

    fn send(c: *Client, id: u32, opcode: u16, args: []const Arg) Error!void {
        var b: [512]u8 = undefined;
        sys.writeAll(c.fd, encode(&b, id, opcode, args)) catch return why.set("the Wayland compositor closed the connection", .{});
    }

    fn roundtrip(c: *Client) Error!void {
        c.pending_cb = c.newId();
        c.cb_done = false;
        try c.send(1, 0, &.{.{ .uint = c.pending_cb }}); // wl_display.sync
        const deadline = sys.nowMs() + 5000;
        while (!c.cb_done) {
            const now = sys.nowMs();
            if (now >= deadline) return why.set("the Wayland compositor did not answer", .{});
            try c.dispatch(deadline - now);
        }
    }

    /// Reads what is there (waiting up to `ms` for the first bytes) and handles it.
    fn dispatch(c: *Client, ms: u64) Error!void {
        if (!sys.waitReadable(c.fd, ms)) return;
        var chunk: [65536]u8 = undefined;
        const n = sys.read(c.fd, &chunk) catch |e| switch (e) {
            error.WouldBlock => return,
            else => return why.set("lost the connection to the Wayland compositor", .{}),
        };
        if (n == 0) return why.set("the Wayland compositor closed the connection", .{});
        try c.rbuf.appendSlice(c.alloc, chunk[0..n]);
        var off: usize = 0;
        while (nextMsg(c.rbuf.items[off..])) |m| {
            off += m.len;
            try c.handle(m.msg);
        }
        const rest = c.rbuf.items.len - off;
        std.mem.copyForwards(u8, c.rbuf.items[0..rest], c.rbuf.items[off..]);
        c.rbuf.shrinkRetainingCapacity(rest);
    }

    fn handle(c: *Client, m: Msg) Error!void {
        var a = Args{ .b = m.args };
        if (m.id == 1) {
            if (m.op == 0) { // wl_display.error
                _ = a.uint();
                _ = a.uint();
                return why.set("the Wayland compositor reported an error: {s}", .{a.string()});
            }
            return; // delete_id
        }
        if (m.id == c.pending_cb) {
            c.cb_done = true;
            return;
        }
        if (m.id == c.registry) {
            if (m.op != 0) return; // global_remove
            const name = a.uint();
            const iface = a.string();
            const version = a.uint();
            if (std.mem.eql(u8, iface, "wl_shm")) {
                c.shm = c.newId();
                try c.bind(name, iface, 1, c.shm);
            } else if (std.mem.eql(u8, iface, "zwlr_screencopy_manager_v1")) {
                c.mgr = c.newId();
                c.mgr_version = @min(version, 3);
                try c.bind(name, iface, c.mgr_version, c.mgr);
            } else if (std.mem.eql(u8, iface, "wl_output")) {
                const id = c.newId();
                try c.bind(name, iface, @min(version, 4), id);
                try c.outputs.append(c.alloc, .{ .id = id });
            } else if (std.mem.eql(u8, iface, "ext_image_copy_capture_manager_v1")) {
                c.ext_capture = true;
            }
            return;
        }
        for (c.outputs.items) |*o| if (o.id == m.id) {
            switch (m.op) {
                3 => o.scale = @max(1, a.int()),
                4 => {
                    const s = a.string();
                    o.name_len = @min(s.len, o.name.len);
                    @memcpy(o.name[0..o.name_len], s[0..o.name_len]);
                },
                else => {},
            }
            return;
        };
        if (c.frame) |*f| if (f.id == m.id) {
            switch (m.op) {
                0 => { // buffer: one shm format offered (the first we read is kept)
                    const format = a.uint();
                    if (!f.have_buffer or (!formatOk(f.format) and formatOk(format))) {
                        f.format = format;
                        f.w = a.uint();
                        f.h = a.uint();
                        f.stride = a.uint();
                        f.have_buffer = true;
                    }
                },
                1 => f.y_invert = a.uint() & 1 != 0,
                2 => f.ready = true,
                3 => f.failed = true,
                6 => f.buffer_done = true,
                else => {},
            }
            return;
        };
        // wl_shm formats, buffer releases: nothing to do
    }

    fn bind(c: *Client, name: u32, iface: []const u8, version: u32, id: u32) Error!void {
        try c.send(c.registry, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = version }, .{ .uint = id } });
    }

    /// The output named `name`, or the first one.
    fn output(c: *Client, name: ?[]const u8) Error!*Output {
        if (name) |n| {
            for (c.outputs.items) |*o| if (std.mem.eql(u8, o.name[0..o.name_len], n)) return o;
            return error.Gone;
        }
        return &c.outputs.items[0];
    }

    fn dropFrame(c: *Client) void {
        if (c.frame) |f| c.send(f.id, 1, &.{}) catch {}; // zwlr_screencopy_frame_v1.destroy
        c.frame = null;
    }

    fn dropBuffer(c: *Client) void {
        c.dropFrame();
        if (c.buf) |*b| {
            c.send(b.buffer, 0, &.{}) catch {}; // wl_buffer.destroy
            c.send(b.pool, 1, &.{}) catch {}; // wl_shm_pool.destroy
            b.shm.deinit();
        }
        c.buf = null;
    }

    /// Asks for the next picture of the screen or the watched window.
    fn request(c: *Client) Error!void {
        const f = Frame{ .id = c.newId() };
        if (c.win) |w| {
            const o = try c.output(w.outputName());
            try c.send(c.mgr, 1, &.{ .{ .uint = f.id }, .{ .int = 0 }, .{ .uint = o.id }, .{ .int = w.x }, .{ .int = w.y }, .{ .int = w.w }, .{ .int = w.h } });
        } else {
            const o = try c.output(null);
            try c.send(c.mgr, 0, &.{ .{ .uint = f.id }, .{ .int = 0 }, .{ .uint = o.id } });
        }
        c.frame = f;
    }

    /// Once the compositor has said what buffer it wants: make it and copy.
    fn copyWhenReady(c: *Client, damage: bool) Error!void {
        const f = c.frame orelse return;
        if (f.copied or !f.have_buffer) return;
        if (c.mgr_version >= 3 and !f.buffer_done) return;
        if (!formatOk(f.format)) return why.set("the Wayland compositor offers pictures in format 0x{x}, which headsight doesn't read", .{f.format});
        if (c.buf) |b| if (b.w != f.w or b.h != f.h or b.stride != f.stride or b.format != f.format) {
            const keep = c.frame;
            c.frame = null;
            c.dropBuffer();
            c.frame = keep;
        };
        if (c.buf == null) {
            const size = @as(usize, f.stride) * f.h;
            var shm = sys.Shm.init(size) catch return why.set("can't make a shared memory buffer of {d} bytes", .{size});
            errdefer shm.deinit();
            const pool = c.newId();
            const buffer = c.newId();
            var b: [32]u8 = undefined;
            sys.sendWithFd(c.fd, encode(&b, c.shm, 0, &.{ .{ .uint = pool }, .{ .int = @intCast(size) } }), shm.fd) catch return why.set("the Wayland compositor closed the connection", .{});
            try c.send(pool, 0, &.{ .{ .uint = buffer }, .{ .int = 0 }, .{ .int = @intCast(f.w) }, .{ .int = @intCast(f.h) }, .{ .int = @intCast(f.stride) }, .{ .uint = f.format } });
            c.buf = .{ .shm = shm, .pool = pool, .buffer = buffer, .format = f.format, .w = f.w, .h = f.h, .stride = f.stride };
        }
        // copy (0), or copy_with_damage (2): answered after the next change
        try c.send(f.id, if (damage and c.mgr_version >= 2) 2 else 0, &.{.{ .uint = c.buf.?.buffer }});
        c.frame.?.copied = true;
    }

    /// The frame's pixels into `pic`, as BGRA.
    fn take(c: *Client, pic: *common.Pic) Error!void {
        const f = c.frame.?;
        const b = c.buf.?;
        const out = try pic.size(f.w, f.h);
        const o = c.output(if (c.win) |w| w.outputName() else null) catch null;
        pic.scale = @floatFromInt(if (o) |x| x.scale else 1);
        const row = @as(usize, f.w) * 4;
        for (0..f.h) |y| {
            const sy = if (f.y_invert) f.h - 1 - y else y;
            const dst = out[y * row ..][0..row];
            @memcpy(dst, b.shm.map[sy * @as(usize, f.stride) ..][0..row]);
            if (f.format == ABGR8888 or f.format == XBGR8888) {
                var i: usize = 0;
                while (i < row) : (i += 4) std.mem.swap(u8, &dst[i], &dst[i + 2]);
            }
        }
    }

    /// Finds window `id` through sway and keeps where it is. True when it
    /// moved; Gone when it isn't shown any more.
    fn placeWindow(c: *Client, id: u32) Error!bool {
        const p = (try sway.place(c.alloc, id)) orelse return error.Gone;
        const moved = if (c.win) |w| !w.same(p) else true;
        c.win = p;
        c.win_checked_ms = sys.nowMs();
        return moved;
    }

    /// One picture of the screen or window `id`.
    pub fn grab(c: *Client, is_window: bool, id: u32, pic: *common.Pic) Error!void {
        if (is_window) _ = try c.placeWindow(id) else c.win = null;
        c.dropFrame();
        try c.request();
        const deadline = sys.nowMs() + 5000;
        while (true) {
            try c.copyWhenReady(false);
            const f = c.frame.?;
            if (f.ready) break;
            if (f.failed) return why.set("the Wayland compositor could not copy the {s}", .{if (is_window) "window" else "screen"});
            const now = sys.nowMs();
            if (now >= deadline) return why.set("the Wayland compositor sent no picture", .{});
            try c.dispatch(deadline - now);
        }
        try c.take(pic);
        c.dropFrame();
    }

    /// While waiting: true with a new picture in `pic`, false when nothing
    /// came within `ms`. After the first picture the compositor answers only
    /// when something changed.
    pub fn next(c: *Client, is_window: bool, id: u32, pic: *common.Pic, ms: u64) Error!bool {
        if (is_window and (c.win == null or sys.nowMs() - c.win_checked_ms > 500)) {
            if (try c.placeWindow(id)) c.dropFrame(); // moved: ask again for the new place
        }
        const first = pic.px.len == 0;
        if (c.frame == null) try c.request();
        const deadline = sys.nowMs() + ms;
        while (true) {
            try c.copyWhenReady(!first);
            const f = c.frame.?;
            if (f.ready) {
                try c.take(pic);
                c.dropFrame();
                return true;
            }
            if (f.failed) {
                c.dropFrame();
                if (is_window) return error.Gone;
                return why.set("the Wayland compositor could not copy the screen", .{});
            }
            const now = sys.nowMs();
            if (now >= deadline) return false;
            try c.dispatch(deadline - now);
        }
    }

    pub fn windows(c: *Client) Error![]common.Window {
        return sway.windows(c.alloc);
    }
};

// ---- tests ----

const testing = std.testing;

test "wayland_message_roundtrip" {
    var b: [128]u8 = undefined;
    const m = encode(&b, 2, 0, &.{ .{ .uint = 7 }, .{ .string = "wl_shm" }, .{ .uint = 1 }, .{ .uint = 3 } });
    // header 8 + uint 4 + string (4 + "wl_shm\0" padded to 8) + 2 uints
    try testing.expectEqual(@as(usize, 8 + 4 + 12 + 8), m.len);
    const got = nextMsg(m).?;
    try testing.expectEqual(m.len, got.len);
    try testing.expectEqual(@as(u32, 2), got.msg.id);
    try testing.expectEqual(@as(u16, 0), got.msg.op);
    var a = Args{ .b = got.msg.args };
    try testing.expectEqual(@as(u32, 7), a.uint());
    try testing.expectEqualStrings("wl_shm", a.string());
    try testing.expectEqual(@as(u32, 1), a.uint());
    try testing.expectEqual(@as(u32, 3), a.uint());
    // a message cut short is not taken
    try testing.expect(nextMsg(m[0 .. m.len - 1]) == null);
    try testing.expect(nextMsg(m[0..4]) == null);
}

test "wayland_negative_ints_and_empty_string" {
    var b: [64]u8 = undefined;
    const m = encode(&b, 9, 1, &.{ .{ .int = -5 }, .{ .string = "" } });
    var a = Args{ .b = nextMsg(m).?.msg.args };
    try testing.expectEqual(@as(i32, -5), a.int());
    try testing.expectEqualStrings("", a.string());
}
