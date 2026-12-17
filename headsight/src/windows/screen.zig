//! The screen and windows on Windows, through GDI and the desktop window
//! manager, and the C functions of src/mac/capture.h that capture.m gives
//! on the Mac: hs_host_app, hs_screen_access, hs_screen_locked,
//! hs_camera_access, hs_windows, hs_shot, hs_stream, hs_ocr and hs_free.
//! The camera is not read here. Written on a Mac from Microsoft's
//! reference: the README says what has run on a Windows machine.
const std = @import("std");
const platform = @import("../platform.zig");
const ocr = @import("ocr.zig");

const alloc = std.heap.c_allocator;

const BOOL = c_int;
const HANDLE = ?*anyopaque;
const HWND = ?*anyopaque;
const HDC = ?*anyopaque;
const LPARAM = isize;
const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
const BITMAPINFOHEADER = extern struct {
    biSize: u32,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: u32 = 0,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};
const BITMAPINFO = extern struct { bmiHeader: BITMAPINFOHEADER, bmiColors: [1]u32 = .{0} };

const SM_CXSCREEN = 0;
const SM_CYSCREEN = 1;
const SRCCOPY: u32 = 0x00CC0020;
const CAPTUREBLT: u32 = 0x40000000;
const PW_RENDERFULLCONTENT: u32 = 2;
const GWL_EXSTYLE = -20;
const WS_EX_TOOLWINDOW: u32 = 0x80;
const DWMWA_EXTENDED_FRAME_BOUNDS: u32 = 9;
const DWMWA_CLOAKED: u32 = 14;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const DESKTOP_SWITCHDESKTOP: u32 = 0x0100;
/// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
const per_monitor_v2: isize = -4;

extern "user32" fn GetDC(hwnd: HWND) callconv(.winapi) HDC;
extern "user32" fn ReleaseDC(hwnd: HWND, dc: HDC) callconv(.winapi) c_int;
extern "user32" fn GetSystemMetrics(index: c_int) callconv(.winapi) c_int;
extern "user32" fn EnumWindows(cb: *const fn (HWND, LPARAM) callconv(.winapi) BOOL, lp: LPARAM) callconv(.winapi) BOOL;
extern "user32" fn IsWindow(hwnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn IsWindowVisible(hwnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn IsIconic(hwnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn GetShellWindow() callconv(.winapi) HWND;
extern "user32" fn GetWindowTextW(hwnd: HWND, buf: [*]u16, max: c_int) callconv(.winapi) c_int;
extern "user32" fn GetWindowRect(hwnd: HWND, rect: *RECT) callconv(.winapi) BOOL;
extern "user32" fn GetWindowLongW(hwnd: HWND, index: c_int) callconv(.winapi) i32;
extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, pid: ?*u32) callconv(.winapi) u32;
extern "user32" fn PrintWindow(hwnd: HWND, dc: HDC, flags: u32) callconv(.winapi) BOOL;
extern "user32" fn SetProcessDpiAwarenessContext(context: isize) callconv(.winapi) BOOL;
extern "user32" fn SetProcessDPIAware() callconv(.winapi) BOOL;
extern "user32" fn OpenInputDesktop(flags: u32, inherit: BOOL, access: u32) callconv(.winapi) HANDLE;
extern "user32" fn CloseDesktop(desk: HANDLE) callconv(.winapi) BOOL;
extern "gdi32" fn CreateCompatibleDC(dc: HDC) callconv(.winapi) HDC;
extern "gdi32" fn DeleteDC(dc: HDC) callconv(.winapi) BOOL;
extern "gdi32" fn CreateDIBSection(dc: HDC, info: *const BITMAPINFO, usage: u32, bits: *?*anyopaque, section: HANDLE, offset: u32) callconv(.winapi) HANDLE;
extern "gdi32" fn SelectObject(dc: HDC, obj: HANDLE) callconv(.winapi) HANDLE;
extern "gdi32" fn DeleteObject(obj: HANDLE) callconv(.winapi) BOOL;
extern "gdi32" fn BitBlt(dst: HDC, x: c_int, y: c_int, w: c_int, h: c_int, src: HDC, sx: c_int, sy: c_int, rop: u32) callconv(.winapi) BOOL;
extern "gdi32" fn GdiFlush() callconv(.winapi) BOOL;
extern "dwmapi" fn DwmGetWindowAttribute(hwnd: HWND, attr: u32, value: *anyopaque, size: u32) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(access: u32, inherit: BOOL, pid: u32) callconv(.winapi) HANDLE;
extern "kernel32" fn QueryFullProcessImageNameW(process: HANDLE, flags: u32, name: [*]u16, len: *u32) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

pub fn nowMs() u64 {
    return GetTickCount64();
}

var aware_done: bool = false;

/// Sizes and places in real pixels on every monitor: asked once, before
/// the first size is read.
fn aware() void {
    if (aware_done) return;
    aware_done = true;
    if (SetProcessDpiAwarenessContext(per_monitor_v2) == 0) _ = SetProcessDPIAware();
}

fn say(comptime fmt: []const u8, v: anytype) void {
    std.debug.print("headsight: " ++ fmt ++ "\n", v);
}

/// A picture to fill: BGRA, w*4 bytes a row.
const Pic = struct {
    px: []u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,

    fn size(p: *Pic, w: u32, h: u32) error{OutOfMemory}![]u8 {
        const n = @as(usize, w) * h * 4;
        if (p.px.len != n) {
            if (p.px.len > 0) alloc.free(p.px);
            p.px = &.{};
            p.px = try alloc.alloc(u8, n);
        }
        p.w = w;
        p.h = h;
        return p.px;
    }

    fn deinit(p: *Pic) void {
        if (p.px.len > 0) alloc.free(p.px);
        p.* = .{};
    }
};

/// A 32-bit bitmap, its first row the top one, in a memory DC to draw into.
const Canvas = struct {
    dc: HDC,
    bmp: HANDLE,
    old: HANDLE,
    bits: [*]u8,
    w: u32,
    h: u32,

    fn init(w: u32, h: u32) ?Canvas {
        const screen = GetDC(null) orelse return null;
        defer _ = ReleaseDC(null, screen);
        const dc = CreateCompatibleDC(screen) orelse return null;
        const info: BITMAPINFO = .{ .bmiHeader = .{
            .biSize = @sizeOf(BITMAPINFOHEADER),
            .biWidth = @intCast(w),
            .biHeight = -@as(i32, @intCast(h)),
            .biPlanes = 1,
            .biBitCount = 32,
        } };
        var bits: ?*anyopaque = null;
        const bmp = CreateDIBSection(dc, &info, 0, &bits, null, 0) orelse {
            _ = DeleteDC(dc);
            return null;
        };
        const p = bits orelse {
            _ = DeleteObject(bmp);
            _ = DeleteDC(dc);
            return null;
        };
        return .{ .dc = dc, .bmp = bmp, .old = SelectObject(dc, bmp), .bits = @ptrCast(p), .w = w, .h = h };
    }

    fn deinit(c: *Canvas) void {
        _ = SelectObject(c.dc, c.old);
        _ = DeleteObject(c.bmp);
        _ = DeleteDC(c.dc);
    }

    /// The part at x,y of w x h into `pic`, every pixel opaque (GDI leaves
    /// the fourth byte 0).
    fn copyTo(c: *const Canvas, pic: *Pic, x: u32, y: u32, w: u32, h: u32) error{OutOfMemory}!void {
        _ = GdiFlush();
        const out = try pic.size(w, h);
        var row: u32 = 0;
        while (row < h) : (row += 1) {
            const src = c.bits[(@as(usize, y + row) * c.w + x) * 4 ..][0 .. @as(usize, w) * 4];
            const dst = out[@as(usize, row) * w * 4 ..][0 .. @as(usize, w) * 4];
            @memcpy(dst, src);
            var i: usize = 3;
            while (i < dst.len) : (i += 4) dst[i] = 255;
        }
    }
};

const Error = error{ Gone, Failed, OutOfMemory };

/// The main display.
fn grabScreen(pic: *Pic) Error!void {
    aware();
    const w = GetSystemMetrics(SM_CXSCREEN);
    const h = GetSystemMetrics(SM_CYSCREEN);
    if (w <= 0 or h <= 0) return error.Failed;
    var c = Canvas.init(@intCast(w), @intCast(h)) orelse return error.Failed;
    defer c.deinit();
    const screen = GetDC(null) orelse return error.Failed;
    defer _ = ReleaseDC(null, screen);
    if (BitBlt(c.dc, 0, 0, w, h, screen, 0, 0, SRCCOPY | CAPTUREBLT) == 0) return error.Failed;
    try c.copyTo(pic, 0, 0, @intCast(w), @intCast(h));
}

fn handleOf(id: u32) HWND {
    return @ptrFromInt(@as(usize, id));
}

fn idOf(hwnd: HWND) u32 {
    return @truncate(@intFromPtr(hwnd));
}

/// A window's frame as it is drawn: without the unseen border Windows 10
/// and 11 keep around it for resizing.
fn frameOf(hwnd: HWND) ?RECT {
    var r: RECT = .{};
    if (DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &r, @sizeOf(RECT)) != 0) {
        if (GetWindowRect(hwnd, &r) == 0) return null;
    }
    if (r.right <= r.left or r.bottom <= r.top) return null;
    return r;
}

/// One window, drawn by itself (covered parts too) where it can be.
fn grabWindow(hwnd: HWND, pic: *Pic) Error!void {
    aware();
    if (IsWindow(hwnd) == 0 or IsWindowVisible(hwnd) == 0 or IsIconic(hwnd) != 0) return error.Gone;
    var wr: RECT = .{};
    if (GetWindowRect(hwnd, &wr) == 0) return error.Gone;
    const fr = frameOf(hwnd) orelse return error.Gone;
    const ww = wr.right - wr.left;
    const wh = wr.bottom - wr.top;
    if (ww <= 0 or wh <= 0) return error.Gone;
    var c = Canvas.init(@intCast(ww), @intCast(wh)) orelse return error.Failed;
    defer c.deinit();
    if (PrintWindow(hwnd, c.dc, PW_RENDERFULLCONTENT) == 0) {
        // not drawn by itself: what the screen shows at its place
        const screen = GetDC(null) orelse return error.Failed;
        defer _ = ReleaseDC(null, screen);
        if (BitBlt(c.dc, 0, 0, ww, wh, screen, wr.left, wr.top, SRCCOPY | CAPTUREBLT) == 0) return error.Failed;
    }
    // the drawn frame within the window's rectangle
    const ox: u32 = @intCast(std.math.clamp(fr.left - wr.left, 0, ww - 1));
    const oy: u32 = @intCast(std.math.clamp(fr.top - wr.top, 0, wh - 1));
    const cw: u32 = @intCast(@max(1, @min(fr.right - fr.left, ww - @as(i32, @intCast(ox)))));
    const ch: u32 = @intCast(@max(1, @min(fr.bottom - fr.top, wh - @as(i32, @intCast(oy)))));
    try c.copyTo(pic, ox, oy, cw, ch);
}

fn grab(src: *const platform.HsSource, pic: *Pic) Error!void {
    return switch (src.kind) {
        0 => grabScreen(pic),
        1 => grabWindow(handleOf(src.window_id), pic),
        else => error.Failed,
    };
}

fn report(e: Error) c_int {
    return switch (e) {
        error.Gone => platform.GONE,
        else => platform.FAIL,
    };
}

const camera_gap = "the camera is not read on Windows yet: the screen and windows are";

// ---- the C functions ----

export fn hs_host_app(buf: [*]u8, len: c_int) c_int {
    _ = buf;
    _ = len;
    return 0;
}

export fn hs_screen_access(request: c_int) c_int {
    _ = request;
    aware();
    const dc = GetDC(null) orelse return 0;
    _ = ReleaseDC(null, dc);
    return 1;
}

/// 1 while the lock screen or another secure desktop is up: the desktop
/// that takes input can't be opened then.
export fn hs_screen_locked() c_int {
    const d = OpenInputDesktop(0, 0, DESKTOP_SWITCHDESKTOP) orelse return 1;
    _ = CloseDesktop(d);
    return 0;
}

export fn hs_camera_access() c_int {
    return platform.FAIL;
}

export fn hs_free(p: ?*anyopaque) void {
    std.c.free(p);
}

fn onWindow(hwnd: HWND, lp: LPARAM) callconv(.winapi) BOOL {
    const list: *std.ArrayList(HWND) = @ptrFromInt(@as(usize, @bitCast(lp)));
    list.append(alloc, hwnd) catch return 0;
    return 1;
}

/// Whether a top-level window is one a person sees as a window: shown,
/// not minimized, with a title, not a tool window, not the desktop
/// itself, and not hidden by Windows ("cloaked": an app's window on
/// another virtual desktop, a suspended store app).
fn shown(hwnd: HWND) bool {
    if (IsWindowVisible(hwnd) == 0 or IsIconic(hwnd) != 0) return false;
    if (hwnd == GetShellWindow()) return false;
    if (@as(u32, @bitCast(GetWindowLongW(hwnd, GWL_EXSTYLE))) & WS_EX_TOOLWINDOW != 0) return false;
    var cloaked: u32 = 0;
    if (DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, @sizeOf(u32)) == 0 and cloaked != 0) return false;
    return true;
}

/// UTF-16 as UTF-8, ending in 0; "" where it is not valid.
fn narrow(wide: []const u16) [:0]u8 {
    return std.unicode.utf16LeToUtf8AllocZ(alloc, wide) catch (alloc.dupeSentinel(u8, "", 0) catch unreachable);
}

/// The name of the program that owns a window, without its folder and
/// ".exe"; "" where Windows does not say (a program of another user).
fn appOf(hwnd: HWND) [:0]u8 {
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(hwnd, &pid);
    const none = alloc.dupeSentinel(u8, "", 0) catch unreachable;
    if (pid == 0) return none;
    const p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return none;
    defer _ = CloseHandle(p);
    var buf: [1024]u16 = undefined;
    var len: u32 = buf.len;
    if (QueryFullProcessImageNameW(p, 0, &buf, &len) == 0 or len == 0) return none;
    var name: []const u16 = buf[0..len];
    if (std.mem.lastIndexOfScalar(u16, name, '\\')) |i| name = name[i + 1 ..];
    const full = narrow(name);
    alloc.free(none);
    if (full.len > 4 and std.ascii.eqlIgnoreCase(full[full.len - 4 ..], ".exe")) {
        defer alloc.free(full);
        return alloc.dupeSentinel(u8, full[0 .. full.len - 4], 0) catch unreachable;
    }
    return full;
}

/// The windows on screen, front to back (EnumWindows goes in that order).
export fn hs_windows(cb: platform.WindowCb, ctx: ?*anyopaque) c_int {
    aware();
    var list: std.ArrayList(HWND) = .empty;
    defer list.deinit(alloc);
    if (EnumWindows(onWindow, @bitCast(@intFromPtr(&list))) == 0) return platform.FAIL;
    for (list.items) |hwnd| {
        if (!shown(hwnd)) continue;
        var wide: [512]u16 = undefined;
        const n = GetWindowTextW(hwnd, &wide, wide.len);
        if (n <= 0) continue;
        const fr = frameOf(hwnd) orelse continue;
        const title = narrow(wide[0..@intCast(n)]);
        defer alloc.free(title);
        const app = appOf(hwnd);
        defer alloc.free(app);
        cb(ctx, idOf(hwnd), app.ptr, title.ptr, fr.left, fr.top, fr.right - fr.left, fr.bottom - fr.top);
    }
    return platform.OK;
}

export fn hs_shot(src: *const platform.HsSource, px: *?[*]u8, w: *c_int, h: *c_int, stride: *c_int, pixel_scale: *f64) c_int {
    if (src.kind == 2) {
        say("{s}", .{camera_gap});
        return platform.FAIL;
    }
    var pic: Pic = .{};
    defer pic.deinit();
    grab(src, &pic) catch |e| return report(e);
    const out: [*]u8 = @ptrCast(std.c.malloc(pic.px.len) orelse return platform.FAIL);
    @memcpy(out[0..pic.px.len], pic.px);
    px.* = out;
    w.* = @intCast(pic.w);
    h.* = @intCast(pic.h);
    stride.* = @intCast(pic.w * 4);
    // places are in pixels here: one pixel a point
    pixel_scale.* = 1;
    return platform.OK;
}

/// The screen or a window until `cb` returns 1 or the time is up. A
/// picture equal to the one before is passed as null (no change), as on
/// the Mac.
export fn hs_stream(src: *const platform.HsSource, timeout_ms: c_int, cb: platform.FrameCb, ctx: ?*anyopaque) c_int {
    if (src.kind == 2) {
        say("{s}", .{camera_gap});
        return platform.FAIL;
    }
    var pic: Pic = .{};
    defer pic.deinit();
    const fps: u64 = @intCast(std.math.clamp(src.fps, 1, 60));
    const interval = 1000 / fps;
    const deadline = nowMs() + @as(u64, @intCast(@max(timeout_ms, 0)));
    var last_hash: ?u64 = null;
    var last_w: u32 = 0;
    var last_h: u32 = 0;
    while (true) {
        const t0 = nowMs();
        if (t0 >= deadline) return platform.TIMEOUT;
        grab(src, &pic) catch |e| return report(e);
        const hsh = std.hash.Wyhash.hash(0, pic.px);
        const changed = last_hash == null or hsh != last_hash.? or pic.w != last_w or pic.h != last_h;
        last_hash = hsh;
        last_w = pic.w;
        last_h = pic.h;
        if (changed) {
            const f = platform.HsFrame{ .px = pic.px.ptr, .w = @intCast(pic.w), .h = @intCast(pic.h), .stride = @intCast(pic.w * 4), .scale = 1 };
            if (cb(ctx, &f) != 0) return platform.OK;
        } else if (cb(ctx, null) != 0) return platform.OK;
        const spent = nowMs() - t0;
        if (spent < interval) Sleep(@intCast(@min(interval - spent, deadline -| nowMs())));
    }
}

export fn hs_ocr(f: *const platform.HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, accurate: c_int, cb: platform.TextCb, ctx: ?*anyopaque) c_int {
    _ = accurate;
    ocr.read(alloc, f, x, y, w, h, cb, ctx) catch |e| {
        switch (e) {
            error.NoLanguage => say("{s}", .{ocr.no_language}),
            error.NoPowerShell => say("{s}", .{ocr.no_powershell}),
            else => say("Windows's text recognition did not run ({s})", .{@errorName(e)}),
        }
        return platform.FAIL;
    };
    return platform.OK;
}

// ---- tests (run on Windows only: this file is not compiled elsewhere) ----

const testing = std.testing;

test "the_screen_is_captured_and_the_windows_listed" {
    // Says what a machine gives. The screen was captured on GitHub's
    // Windows machine and on a Windows 11 machine with a person's desktop
    // (2026-12-15), so a capture that fails is a failure.
    var pic: Pic = .{};
    defer pic.deinit();
    grabScreen(&pic) catch |e| {
        std.debug.print("windows screen: not captured ({s})\n", .{@errorName(e)});
        return e;
    };
    try testing.expect(pic.w > 0 and pic.h > 0);
    try testing.expectEqual(@as(usize, pic.w) * pic.h * 4, pic.px.len);
    try testing.expectEqual(255, pic.px[3]);
    const Ctx = struct {
        n: u32 = 0,
        first: u32 = 0,
        fn add(ctx: ?*anyopaque, id: u32, app: [*:0]const u8, title: [*:0]const u8, x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.n == 0) self.first = id;
            self.n += 1;
            std.debug.print("windows window: id={d} app=\"{s}\" title=\"{s}\" {d},{d} {d}x{d}\n", .{ id, app, title, x, y, w, h });
        }
    };
    var ctx: Ctx = .{};
    try testing.expectEqual(platform.OK, hs_windows(Ctx.add, &ctx));
    std.debug.print("windows screen: {d}x{d}, {d} windows, locked={d}\n", .{ pic.w, pic.h, ctx.n, hs_screen_locked() });
    if (ctx.n > 0) {
        var one: Pic = .{};
        defer one.deinit();
        grabWindow(handleOf(ctx.first), &one) catch |e| {
            std.debug.print("windows window: the first was not captured ({s})\n", .{@errorName(e)});
            return;
        };
        std.debug.print("windows window: the first captured at {d}x{d}\n", .{ one.w, one.h });
        try testing.expect(one.w > 0 and one.h > 0);
    }
    // a window that is not there is gone, not a failure
    try testing.expectError(error.Gone, grabWindow(handleOf(0xfffffff0), &pic));
}
