//! The screen and windows on Linux: picks where pictures come from (a
//! headdesk desktop, a Wayland compositor with screencopy, or an X server),
//! and provides the C functions of src/mac/capture.h that capture.c leaves
//! to Zig: hs_screen_access, hs_windows, hs_shot, hs_ocr, and the screen half
//! of hs_stream (hs_linux_screen_stream).
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const x11 = @import("x11.zig");
const wayland = @import("wayland.zig");
const desk = @import("desk.zig");
const ocr = @import("ocr.zig");
const platform = @import("../platform.zig");
const common = @import("common.zig");

const alloc = std.heap.c_allocator;

pub const Kind = enum { desk, wayland, x11 };

/// Where pictures come from, by the environment: HEADSIGHT_DESK, then
/// WAYLAND_DISPLAY, then DISPLAY.
pub fn kindFrom(desk_name: ?[]const u8, wayland_display: ?[]const u8, display: ?[]const u8) ?Kind {
    if (desk_name != null) return .desk;
    if (wayland_display != null) return .wayland;
    if (display != null) return .x11;
    return null;
}

fn kind() ?Kind {
    return kindFrom(sys.getenv("HEADSIGHT_DESK"), sys.getenv("WAYLAND_DISPLAY"), sys.getenv("DISPLAY"));
}

pub const no_display = "no display to capture: set DISPLAY (X11), WAYLAND_DISPLAY (sway and other wlroots compositors) or HEADSIGHT_DESK=NAME (a headdesk desktop)";

/// Why the screen can't be captured here, before trying; null when a display is set.
pub fn gap() ?[]const u8 {
    return if (kind() == null) no_display else null;
}

/// Why text can't be read here, or null.
pub fn textGap() ?[]const u8 {
    return ocr.gap();
}

/// Why the last capture failed (empty when it didn't).
pub fn problem() ?[]const u8 {
    const t = why.text();
    return if (t.len == 0) null else t;
}

const Backend = union(Kind) {
    desk: desk.Desk,
    wayland: wayland.Client,
    x11: x11.Conn,

    fn open() anyerror!Backend {
        why.clear();
        return switch (kind() orelse return why.set(no_display, .{})) {
            .desk => .{ .desk = try desk.Desk.open(alloc, sys.getenv("HEADSIGHT_DESK").?) },
            .wayland => .{ .wayland = try wayland.Client.open(alloc) },
            .x11 => .{ .x11 = try x11.Conn.open(alloc) },
        };
    }

    fn close(b: *Backend) void {
        switch (b.*) {
            inline else => |*x| x.close(),
        }
    }
};

fn report(e: anyerror) c_int {
    switch (e) {
        error.Gone => return platform.GONE,
        error.Problem => {
            var buf: [512]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "headsight: {s}\n", .{why.text()}) catch return platform.FAIL;
            sys.writeAll(2, line) catch {};
            return platform.FAIL;
        },
        else => return platform.FAIL,
    }
}

export fn hs_screen_access(request: c_int) c_int {
    _ = request;
    var b = Backend.open() catch return 0;
    b.close();
    return 1;
}

export fn hs_windows(cb: platform.WindowCb, ctx: ?*anyopaque) c_int {
    var b = Backend.open() catch |e| return report(e);
    defer b.close();
    const ws = windowsOf(&b) catch |e| return report(e);
    defer common.freeWindows(alloc, ws);
    for (ws) |w| {
        const app = alloc.dupeSentinel(u8, w.app, 0) catch return platform.FAIL;
        defer alloc.free(app);
        const title = alloc.dupeSentinel(u8, w.title, 0) catch return platform.FAIL;
        defer alloc.free(title);
        cb(ctx, w.id, app.ptr, title.ptr, w.x, w.y, @intCast(w.w), @intCast(w.h));
    }
    return platform.OK;
}

pub const Pic = common.Pic;

fn grab(b: *Backend, src: *const platform.HsSource, pic: *Pic) anyerror!void {
    switch (b.*) {
        inline else => |*x| try x.grab(src.kind == 1, src.window_id, pic),
    }
}

fn windowsOf(b: *Backend) anyerror![]common.Window {
    return switch (b.*) {
        inline else => |*x| try x.windows(),
    };
}

export fn hs_shot(src: *const platform.HsSource, px: *?[*]u8, w: *c_int, h: *c_int, stride: *c_int, pixel_scale: *f64) c_int {
    var b = Backend.open() catch |e| return report(e);
    defer b.close();
    var pic: Pic = .{};
    defer pic.deinit();
    grab(&b, src, &pic) catch |e| return report(e);
    const out: [*]u8 = @ptrCast(std.c.malloc(pic.px.len) orelse return platform.FAIL);
    @memcpy(out[0..pic.px.len], pic.px);
    px.* = out;
    w.* = @intCast(pic.w);
    h.* = @intCast(pic.h);
    stride.* = @intCast(pic.w * 4);
    pixel_scale.* = pic.scale;
    return platform.OK;
}

/// The screen or a window until `cb` returns 1 or the time is up. Frames
/// equal to the one before are passed as null (no change), as on the Mac.
export fn hs_linux_screen_stream(src: *const platform.HsSource, timeout_ms: c_int, cb: platform.FrameCb, ctx: ?*anyopaque) c_int {
    var b = Backend.open() catch |e| return report(e);
    defer b.close();
    var pic: Pic = .{};
    defer pic.deinit();
    const fps: u64 = @intCast(std.math.clamp(src.fps, 1, 60));
    const interval = 1000 / fps;
    const deadline = sys.nowMs() + @as(u64, @intCast(@max(timeout_ms, 0)));
    var last_hash: ?u64 = null;
    var last_w: u32 = 0;
    var last_h: u32 = 0;
    while (true) {
        const t0 = sys.nowMs();
        if (t0 >= deadline) return platform.TIMEOUT;
        const fresh = switch (b) {
            // the compositor answers when something changed, or not at all
            .wayland => |*wl| wl.next(src.kind == 1, src.window_id, &pic, @min(interval * 4, deadline - t0)) catch |e| return report(e),
            // headdesk says when something was drawn
            .desk => |*d| d.next(src.kind == 1, src.window_id, &pic) catch |e| return report(e),
            else => blk: {
                grab(&b, src, &pic) catch |e| return report(e);
                break :blk true;
            },
        };
        var changed = false;
        if (fresh) {
            const hsh = std.hash.Wyhash.hash(0, pic.px);
            changed = last_hash == null or hsh != last_hash.? or pic.w != last_w or pic.h != last_h;
            last_hash = hsh;
            last_w = pic.w;
            last_h = pic.h;
        }
        if (changed) {
            const f = platform.HsFrame{ .px = pic.px.ptr, .w = @intCast(pic.w), .h = @intCast(pic.h), .stride = @intCast(pic.w * 4), .scale = pic.scale };
            if (cb(ctx, &f) != 0) return platform.OK;
        } else if (cb(ctx, null) != 0) return platform.OK;
        const spent = sys.nowMs() - t0;
        if (b != .wayland and spent < interval) sys.sleepMs(@min(interval - spent, deadline -| sys.nowMs()));
    }
}

export fn hs_ocr(f: *const platform.HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, accurate: c_int, cb: platform.TextCb, ctx: ?*anyopaque) c_int {
    ocr.read(alloc, f, x, y, w, h, accurate != 0, cb, ctx) catch |e| return report(e);
    return platform.OK;
}

// ---- tests ----

const testing = std.testing;

test "linux_source_order" {
    try testing.expectEqual(Kind.desk, kindFrom("demo", "wayland-1", ":0").?);
    try testing.expectEqual(Kind.wayland, kindFrom(null, "wayland-1", ":0").?);
    try testing.expectEqual(Kind.x11, kindFrom(null, null, ":0").?);
    try testing.expect(kindFrom(null, null, null) == null);
}

test {
    _ = x11;
    _ = wayland;
    _ = desk;
    _ = ocr;
}
