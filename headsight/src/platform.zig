//! Zig side of the capture layer: src/mac/capture.m on macOS; on Linux
//! src/linux/capture.c (the camera) and src/linux/screen.zig (the screen,
//! windows and text); on Windows src/windows/screen.zig (the screen,
//! windows and text; no camera), all behind src/mac/capture.h. Elsewhere
//! every function reports error.Unsupported.
const std = @import("std");
const builtin = @import("builtin");
const frame = @import("frame.zig");
const watch = @import("watch.zig");
const Rect = frame.Rect;
const Frame = frame.Frame;

const png = @import("png.zig");

comptime {
    // src/linux/capture.c calls hs_yuyv_to_bgra, exported from yuv.zig, and
    // the screen functions exported from linux/screen.zig.
    if (builtin.os.tag == .linux) {
        _ = @import("yuv.zig");
        _ = linux_screen;
    }
}
const linux_screen = if (builtin.os.tag == .linux) @import("linux/screen.zig") else struct {};
const windows_screen = if (builtin.os.tag == .windows) @import("windows/screen.zig") else struct {};
const windows_ocr = @import("windows/ocr.zig");

comptime {
    // the C functions of capture.h, exported from windows/screen.zig
    if (builtin.os.tag == .windows) _ = windows_screen;
}

const is_mac = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;
const is_windows = builtin.os.tag == .windows;
/// Capture works here: the screen and windows (on Linux: X11, wlroots
/// Wayland, headdesk) and text recognition (Apple Vision; tesseract on
/// Linux; Windows's own).
pub const supported = is_mac or is_linux or is_windows;
/// The camera's permission is the host app's (macOS); on Linux it is the
/// device file's.
pub const camera_by_host = is_mac;

/// What a program run from here needs (Windows: the text recognition is
/// another program). Set by main at its start, and by the tests.
pub const Process = struct { io: std.Io, environ: std.process.Environ };
pub var process: ?Process = null;

/// Why the camera can't be read here at all, or null.
pub fn cameraGap() ?[]const u8 {
    return if (is_windows) "the camera is not read on Windows yet: the screen and windows are" else null;
}
/// A captured window includes a title bar that changes with focus (macOS).
pub const window_title_bar = is_mac;

/// Why the screen can't be captured here, known before trying (Linux: no
/// display set), or null.
pub fn screenGap() ?[]const u8 {
    return if (is_linux) linux_screen.gap() else null;
}

/// Why text can't be read here (Linux: no tesseract), or null.
pub fn textGap() ?[]const u8 {
    if (is_windows) return windows_ocr.gap();
    return if (is_linux) linux_screen.textGap() else null;
}

/// Linux: why the last screen access failed, or null.
pub fn screenProblem() ?[]const u8 {
    return if (is_linux) linux_screen.problem() else null;
}

pub const OK = 0;
pub const TIMEOUT = 1;
pub const PERMISSION = 3;
pub const FAIL = 4;
pub const GONE = 5;
pub const NO_HOST = 6;
pub const NOT_FOUND = 8;

pub const HsFrame = extern struct { px: ?[*]const u8, w: c_int, h: c_int, stride: c_int, scale: f32 = 1 };
pub const HsSource = extern struct { kind: c_int, window_id: u32, camera_name: ?[*:0]const u8, fps: c_int };
pub const WindowCb = *const fn (?*anyopaque, u32, [*:0]const u8, [*:0]const u8, c_int, c_int, c_int, c_int) callconv(.c) void;
pub const FrameCb = *const fn (?*anyopaque, ?*const HsFrame) callconv(.c) c_int;
pub const TextCb = *const fn (?*anyopaque, [*:0]const u8, f32, c_int, c_int, c_int, c_int) callconv(.c) void;

const c = struct {
    extern fn hs_host_app(buf: [*]u8, len: c_int) c_int;
    extern fn hs_screen_access(request: c_int) c_int;
    extern fn hs_camera_access() c_int;
    extern fn hs_screen_locked() c_int;
    extern fn hs_windows(cb: WindowCb, ctx: ?*anyopaque) c_int;
    extern fn hs_shot(src: *const HsSource, px: *?[*]u8, w: *c_int, h: *c_int, stride: *c_int, pixel_scale: *f64) c_int;
    extern fn hs_stream(src: *const HsSource, timeout_ms: c_int, cb: FrameCb, ctx: ?*anyopaque) c_int;
    extern fn hs_ocr(f: *const HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, accurate: c_int, cb: TextCb, ctx: ?*anyopaque) c_int;
    extern fn hs_write_png(path: [*:0]const u8, f: *const HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, max_side: c_int, scale_out: *f64) c_int;
    extern fn hs_load_image(path: [*:0]const u8, px: *?[*]u8, w: *c_int, h: *c_int, stride: *c_int) c_int;
    extern fn hs_free(p: ?*anyopaque) void;
    extern fn hs_test_render_text(w: c_int, h: c_int, text: [*:0]const u8) ?[*]u8;
    extern fn hs_linux_last_device() [*:0]const u8;
};

/// Linux: the camera device the last capture opened or was refused ("" if none).
pub fn lastDevice() []const u8 {
    if (!is_linux) return "";
    return std.mem.span(c.hs_linux_last_device());
}

pub const Error = error{ Unsupported, Failed, Permission, Gone, NotFound };

fn hsFrame(f: Frame) HsFrame {
    return .{ .px = f.px.ptr, .w = @intCast(f.w), .h = @intCast(f.h), .stride = @intCast(f.stride) };
}

fn ci(v: u32) c_int {
    return @intCast(v);
}

/// Name of the app that started this process, or null (ssh, launchd).
pub fn hostApp(buf: []u8) ?[]const u8 {
    if (!supported) return null;
    if (c.hs_host_app(buf.ptr, @intCast(buf.len)) != 1) return null;
    return std.mem.sliceTo(buf, 0);
}

pub fn screenAccess(request: bool) bool {
    if (!supported) return false;
    return c.hs_screen_access(@intFromBool(request)) == 1;
}

/// True while the Mac shows the login screen; windows are not redrawn then.
pub fn screenLocked() bool {
    if (!supported) return false;
    return c.hs_screen_locked() == 1;
}

pub fn cameraAccess() c_int {
    if (!supported) return FAIL;
    return c.hs_camera_access();
}

pub fn windows(cb: WindowCb, ctx: ?*anyopaque) Error!void {
    if (!supported) return error.Unsupported;
    if (c.hs_windows(cb, ctx) != OK) return error.Failed;
}

pub const Shot = struct {
    frame: Frame,
    pixel_scale: f64,
    raw: [*]u8,

    pub fn deinit(s: *Shot) void {
        if (supported) c.hs_free(s.raw);
    }
};

pub fn shot(src: HsSource) Error!Shot {
    if (!supported) return error.Unsupported;
    var px: ?[*]u8 = null;
    var w: c_int = 0;
    var h: c_int = 0;
    var stride: c_int = 0;
    var scale: f64 = 1;
    switch (c.hs_shot(&src, &px, &w, &h, &stride, &scale)) {
        OK => {},
        PERMISSION => return error.Permission,
        GONE, NOT_FOUND => return error.Gone,
        else => return error.Failed,
    }
    const p = px orelse return error.Failed;
    const wu: u32 = @intCast(w);
    const hu: u32 = @intCast(h);
    const su: u32 = @intCast(stride);
    return .{ .frame = .{ .px = p[0 .. @as(usize, su) * hu], .w = wu, .h = hu, .stride = su }, .pixel_scale = scale, .raw = p };
}

/// Why an image file can't be read here, or null. macOS reads them with
/// ImageIO; Linux and Windows read a PNG themselves, with tesseract or
/// Windows's own recognition for the text.
pub fn fileGap() ?[]const u8 {
    if (is_mac) return null;
    if (is_linux or is_windows) return textGap();
    return "--file is not read on this system; run tesseract on the file: tesseract FILE stdout";
}

/// The kinds of image file `loadImage` reads here.
pub const file_kinds = if (is_mac) "PNG, JPEG, GIF, WebP, HEIC, TIFF" else "PNG (8-bit colour, not interlaced)";

/// The most a PNG file may be on Linux.
const png_file_max = 256 << 20;

/// A whole file, or null where it can't be read. Windows: through
/// `process`'s io (set by main).
fn readWhole(alloc: std.mem.Allocator, path: [:0]const u8) ?[]u8 {
    if (is_linux) return @import("linux/sys.zig").readFile(alloc, path, png_file_max);
    const p = process orelse return null;
    return std.Io.Dir.cwd().readFileAlloc(p.io, path, alloc, .limited(png_file_max)) catch null;
}

/// Linux and Windows: a PNG file as a frame. The pixels are malloc's, as
/// `hs_free` frees them.
fn loadPng(path: [:0]const u8) Error!Shot {
    const pngread = @import("pngread.zig");
    const alloc = std.heap.c_allocator;
    const bytes = readWhole(alloc, path) orelse return error.NotFound;
    defer alloc.free(bytes);
    const img = pngread.decode(alloc, bytes) catch return error.Failed;
    defer img.deinit(alloc);
    if (img.w == 0 or img.h == 0) return error.Failed;
    const raw: [*]u8 = @ptrCast(std.c.malloc(img.px.len) orelse return error.Failed);
    @memcpy(raw[0..img.px.len], img.px);
    return .{ .frame = .{ .px = raw[0..img.px.len], .w = img.w, .h = img.h, .stride = img.w * 4 }, .pixel_scale = 1, .raw = raw };
}

/// An image file as a frame. macOS: PNG, JPEG, GIF, WebP, HEIC or TIFF,
/// upright as its camera recorded it, its long side at most 8000 pixels.
/// Linux and Windows: a PNG (8-bit colour, not interlaced).
/// error.NotFound: no such file; error.Failed: not an image read here.
pub fn loadImage(path: [:0]const u8) Error!Shot {
    if (is_linux or is_windows) return loadPng(path);
    if (!is_mac) return error.Unsupported;
    var px: ?[*]u8 = null;
    var w: c_int = 0;
    var h: c_int = 0;
    var stride: c_int = 0;
    switch (c.hs_load_image(path.ptr, &px, &w, &h, &stride)) {
        OK => {},
        NOT_FOUND => return error.NotFound,
        else => return error.Failed,
    }
    const p = px orelse return error.Failed;
    const wu: u32 = @intCast(w);
    const hu: u32 = @intCast(h);
    const su: u32 = @intCast(stride);
    return .{ .frame = .{ .px = p[0 .. @as(usize, su) * hu], .w = wu, .h = hu, .stride = su }, .pixel_scale = 1, .raw = p };
}

/// Runs the source until `cb` returns 1, the timeout passes, or the source goes away.
/// Returns OK, TIMEOUT, GONE, PERMISSION or FAIL.
pub fn stream(src: HsSource, timeout_ms: u32, cb: FrameCb, ctx: ?*anyopaque) Error!c_int {
    if (!supported) return error.Unsupported;
    return c.hs_stream(&src, ci(timeout_ms), cb, ctx);
}

pub fn toFrame(f: *const HsFrame) Frame {
    const w: u32 = @intCast(f.w);
    const h: u32 = @intCast(f.h);
    const s: u32 = @intCast(f.stride);
    return .{ .px = f.px.?[0 .. @as(usize, s) * h], .w = w, .h = h, .stride = s };
}

const OcrCtx = struct { alloc: std.mem.Allocator, out: *std.ArrayList(watch.TextLine), err: ?anyerror = null };

fn onText(ctx: ?*anyopaque, text: [*:0]const u8, conf: f32, x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
    const o: *OcrCtx = @ptrCast(@alignCast(ctx.?));
    if (o.err != null) return;
    const t = o.alloc.dupe(u8, std.mem.span(text)) catch |e| {
        o.err = e;
        return;
    };
    const clampU = struct {
        fn f(v: c_int) u32 {
            return @intCast(@max(v, 0));
        }
    }.f;
    o.out.append(o.alloc, .{ .text = t, .box = .{ .x = clampU(x), .y = clampU(y), .w = clampU(w), .h = clampU(h) }, .confidence = conf }) catch |e| {
        o.alloc.free(t);
        o.err = e;
    };
}

/// Reads text in `r` of `f`; line boxes are in the frame's coordinates.
pub fn ocr(alloc: std.mem.Allocator, f: Frame, r: Rect, accurate: bool, out: *std.ArrayList(watch.TextLine)) !void {
    if (!supported) return error.Unsupported;
    var ctx = OcrCtx{ .alloc = alloc, .out = out };
    const hf = hsFrame(f);
    if (c.hs_ocr(&hf, ci(r.x), ci(r.y), ci(r.w), ci(r.h), @intFromBool(accurate), onText, &ctx) != OK) return error.Failed;
    if (ctx.err) |e| return e;
}

/// Writes `r` of `f` as a PNG, downscaled so the long side is at most `max_side`. Returns the scale.
pub fn writePng(io: std.Io, path: [:0]const u8, f: Frame, r: Rect, max_side: u32) !f64 {
    if (!supported) return error.Unsupported;
    // Errors such as a full disk keep their name, so the message says what happened.
    if (!is_mac) return png.write(std.heap.page_allocator, io, path, f, r, max_side);
    var scale: f64 = 1;
    const hf = hsFrame(f);
    if (c.hs_write_png(path.ptr, &hf, ci(r.x), ci(r.y), ci(r.w), ci(r.h), ci(max_side), &scale) != OK) return error.Failed;
    return scale;
}

// ---- tests (macOS; none needs Screen Recording or the camera) ----

const testing = std.testing;

test "png_roundtrip_size" {
    if (!supported) return error.SkipZigTest;
    const w: u32 = 2000;
    const h: u32 = 500;
    const px = try testing.allocator.alloc(u8, w * h * 4);
    defer testing.allocator.free(px);
    @memset(px, 128);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try testing.allocator.printSentinel("{s}/a.png", .{dir}, 0);
    defer testing.allocator.free(path);
    const scale = try writePng(io, path, .{ .px = px, .w = w, .h = h, .stride = w * 4 }, .{ .x = 0, .y = 0, .w = w, .h = h }, 1024);
    try testing.expectApproxEqAbs(@as(f64, 0.512), scale, 0.001);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expect(st.size > 0);
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var hdr: [24]u8 = undefined;
    _ = try f.readPositionalAll(io, &hdr, 0);
    try testing.expectEqualSlices(u8, "\x89PNG", hdr[0..4]);
    try testing.expectEqual(@as(u32, 1024), std.mem.readInt(u32, hdr[16..20], .big));
    try testing.expectEqual(@as(u32, 256), std.mem.readInt(u32, hdr[20..24], .big));
}

test "ocr_synthetic" {
    if (!is_mac) return error.SkipZigTest;
    const w: u32 = 1200;
    const h: u32 = 300;
    const raw = c.hs_test_render_text(ci(w), ci(h), "Export Done 42") orelse return error.TestUnexpectedResult;
    defer c.hs_free(raw);
    const f = Frame{ .px = raw[0 .. w * h * 4], .w = w, .h = h, .stride = w * 4 };
    var lines: std.ArrayList(watch.TextLine) = .empty;
    defer {
        for (lines.items) |l| testing.allocator.free(l.text);
        lines.deinit(testing.allocator);
    }
    try ocr(testing.allocator, f, .{ .x = 0, .y = 0, .w = w, .h = h }, false, &lines);
    var found = false;
    for (lines.items) |l| {
        if (std.ascii.findIgnoreCase(l.text, "Export Done") != null) {
            found = true;
            try testing.expect(l.box.w > 100 and l.box.x < w and l.box.y < h);
        }
    }
    try testing.expect(found);
    // a region that excludes the text finds nothing
    for (lines.items) |l| testing.allocator.free(l.text);
    lines.clearRetainingCapacity();
    try ocr(testing.allocator, f, .{ .x = 0, .y = 0, .w = 100, .h = 40 }, false, &lines);
    try testing.expectEqual(@as(usize, 0), lines.items.len);
}

/// A made-up invoice as a picture (640x210): "Invoice 4821", "Total due:
/// 40.00", "Pay by 14 January".
const invoice_png = @embedFile("testdata/invoice.png");

test "a_png_file_is_loaded_and_its_text_read_on_linux_and_windows" {
    if (!is_linux and !is_windows) return error.SkipZigTest;
    const io = testing.io;
    process = .{ .io = io, .environ = testing.environ };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "invoice.png", .data = invoice_png });
    try tmp.dir.writeFile(io, .{ .sub_path = "words.png", .data = "plain words, not a picture" });
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/invoice.png", .{dir}, 0);
    defer testing.allocator.free(path);
    var img = try loadImage(path);
    defer img.deinit();
    try testing.expectEqual(640, img.frame.w);
    try testing.expectEqual(210, img.frame.h);
    // white paper, black letters: the corner is white (BGRA)
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, img.frame.px[0..3]);
    const missing = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/missing.png", .{dir}, 0);
    defer testing.allocator.free(missing);
    try testing.expectError(error.NotFound, loadImage(missing));
    const words = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/words.png", .{dir}, 0);
    defer testing.allocator.free(words);
    try testing.expectError(error.Failed, loadImage(words));
    // the text, where tesseract is installed (Windows's own recognition
    // has its test in windows/ocr.zig)
    if (is_windows or fileGap() != null) return;
    var lines: std.ArrayList(watch.TextLine) = .empty;
    defer {
        for (lines.items) |l| testing.allocator.free(l.text);
        lines.deinit(testing.allocator);
    }
    try ocr(testing.allocator, img.frame, img.frame.full(), false, &lines);
    var found = false;
    for (lines.items) |l| {
        if (std.ascii.findIgnoreCase(l.text, "Invoice 4821") != null) found = true;
    }
    if (!found) for (lines.items) |l| std.debug.print("read: \"{s}\"\n", .{l.text});
    try testing.expect(found);
}

test "an_image_file_is_loaded_and_its_text_read" {
    if (!is_mac) return error.SkipZigTest;
    const io = testing.io;
    const w: u32 = 1200;
    const h: u32 = 300;
    const raw = c.hs_test_render_text(ci(w), ci(h), "Invoice 4821") orelse return error.TestUnexpectedResult;
    defer c.hs_free(raw);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/scan.png", .{dir}, 0);
    defer testing.allocator.free(path);
    _ = try writePng(io, path, .{ .px = raw[0 .. w * h * 4], .w = w, .h = h, .stride = w * 4 }, .{ .x = 0, .y = 0, .w = w, .h = h }, 0);
    var img = try loadImage(path);
    defer img.deinit();
    try testing.expectEqual(w, img.frame.w);
    try testing.expectEqual(h, img.frame.h);
    var lines: std.ArrayList(watch.TextLine) = .empty;
    defer {
        for (lines.items) |l| testing.allocator.free(l.text);
        lines.deinit(testing.allocator);
    }
    try ocr(testing.allocator, img.frame, img.frame.full(), true, &lines);
    var found = false;
    for (lines.items) |l| {
        if (std.ascii.findIgnoreCase(l.text, "Invoice 4821") != null) found = true;
    }
    try testing.expect(found);
    // no such file, and a file that is no image
    const missing = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/missing.png", .{dir}, 0);
    defer testing.allocator.free(missing);
    try testing.expectError(error.NotFound, loadImage(missing));
    try tmp.dir.writeFile(io, .{ .sub_path = "words.png", .data = "plain words, not a picture" });
    const words = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/words.png", .{dir}, 0);
    defer testing.allocator.free(words);
    try testing.expectError(error.Failed, loadImage(words));
}

test "host_app_found_from_a_terminal" {
    if (!is_mac) return error.SkipZigTest;
    var buf: [256]u8 = undefined;
    const name = hostApp(&buf);
    if (name) |n| try testing.expect(n.len > 0);
    // Set HEADSIGHT_EXPECT_HOST=1 when running the tests from a terminal app;
    // the parent chain goes through root-owned `login`.
    if (testing.environ.getPosix("HEADSIGHT_EXPECT_HOST") != null) try testing.expect(name != null);
}
