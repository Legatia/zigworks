//! Zig side of src/mac/hands.m. Elsewhere than macOS nothing here works,
//! and `supported` says so.
const std = @import("std");
const builtin = @import("builtin");
const ax = @import("ax.zig");
const keys = @import("keys.zig");

pub const supported = builtin.os.tag == .macos;

pub const OK = 0;
pub const TIMEOUT = 1;
pub const PERMISSION = 3;
pub const FAIL = 4;
pub const NOT_FOUND = 8;

pub const RawC = extern struct {
    role: ?[*:0]const u8,
    subrole: ?[*:0]const u8,
    title: ?[*:0]const u8,
    desc: ?[*:0]const u8,
    value: ?[*:0]const u8,
    label: ?[*:0]const u8,
    has_value_num: c_int,
    value_num: f64,
    has_frame: c_int,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    enabled: c_int,
    focused: c_int,
    selected: c_int,
    expanded: c_int,
    minimized: c_int,
    depth: c_int,
    handle: ?*anyopaque,
};

const CgWinCb = *const fn (?*anyopaque, u32, c_int, c_int, f64, f64, f64, f64) callconv(.c) void;
const AppCb = *const fn (?*anyopaque, c_int, [*:0]const u8, c_int, c_int, c_int) callconv(.c) void;
const AxCb = *const fn (?*anyopaque, *const RawC) callconv(.c) c_int;
const AxWinCb = *const fn (?*anyopaque, ?*anyopaque, f64, f64, f64, f64) callconv(.c) void;
pub const GuardCb = *const fn (?*anyopaque, c_int, i64) callconv(.c) void;

/// What the guard's callback is told (hands.h).
pub const Heard = enum(c_int) { ready, key, escape, mouse, secure_on, secure_off, lost, _ };

const c = struct {
    extern fn hs_ax_trusted() c_int;
    extern fn hs_post_access() c_int;
    extern fn hs_screen_preflight() c_int;
    extern fn hs_listen_access() c_int;
    extern fn hs_secure_input() c_int;
    extern fn hs_guard_run(cb: GuardCb, ctx: ?*anyopaque) c_int;
    extern fn hs_guard_stop() void;
    extern fn hs_main_display(scale: *f64, w: *c_int, h: *c_int) c_int;
    extern fn hs_cg_windows(cb: CgWinCb, ctx: ?*anyopaque) c_int;
    extern fn hs_cg_window(id: u32, pid: *c_int, x: *f64, y: *f64, w: *f64, h: *f64) c_int;
    extern fn hs_apps(cb: AppCb, ctx: ?*anyopaque) c_int;
    extern fn hs_ax_walk(pid: c_int, max: c_int, with_menubar: c_int, cb: AxCb, ctx: ?*anyopaque) c_int;
    extern fn hs_ax_release(h: ?*anyopaque) void;
    extern fn hs_ax_can_press(h: ?*anyopaque) c_int;
    extern fn hs_ax_press(h: ?*anyopaque) c_int;
    extern fn hs_ax_value_settable(h: ?*anyopaque) c_int;
    extern fn hs_ax_set_value(h: ?*anyopaque, utf8: [*:0]const u8) c_int;
    extern fn hs_ax_value(h: ?*anyopaque, buf: [*]u8, len: c_int) c_int;
    extern fn hs_ax_windows(pid: c_int, cb: AxWinCb, ctx: ?*anyopaque) c_int;
    extern fn hs_ax_raise(pid: c_int, win: ?*anyopaque) c_int;
    extern fn hs_key_for_char(ch: u32, code: *u16, shift: *c_int) c_int;
    extern fn hs_post_move(x: f64, y: f64) c_int;
    extern fn hs_post_click(x: f64, y: f64, button: c_int, count: c_int) c_int;
    extern fn hs_post_scroll(steps: c_int) c_int;
    extern fn hs_post_chord(code: u16, mods: c_int) c_int;
    extern fn hs_post_unicode(units: [*]const u16, len: c_int) c_int;
};

pub const Error = error{ Unsupported, Failed, Permission, NotFound, Timeout };

fn check(rc: c_int) Error!void {
    return switch (rc) {
        OK => {},
        PERMISSION => error.Permission,
        NOT_FOUND => error.NotFound,
        TIMEOUT => error.Timeout,
        else => error.Failed,
    };
}

/// Accessibility is on for the calling app. Never prompts.
pub fn axTrusted() bool {
    return supported and c.hs_ax_trusted() == 1;
}

/// Input may be posted. Never prompts.
pub fn postAccess() bool {
    return supported and c.hs_post_access() == 1;
}

/// Screen Recording is on. Never prompts.
pub fn screenPreflight() bool {
    return supported and c.hs_screen_preflight() == 1;
}

/// Input Monitoring is on. Never prompts.
pub fn listenAccess() bool {
    return supported and c.hs_listen_access() == 1;
}

/// A password field has the keyboard, and no listener is passed a key.
pub fn secureInput() bool {
    return supported and c.hs_secure_input() == 1;
}

/// Listens until standard input ends or `guardStop`; `cb` is told what the
/// person at the Mac does. error.Permission without Input Monitoring.
pub fn guardRun(cb: GuardCb, ctx: ?*anyopaque) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_guard_run(cb, ctx));
}

pub fn guardStop() void {
    if (supported) c.hs_guard_stop();
}

pub fn mainDisplay() Error!ax.Display {
    if (!supported) return error.Unsupported;
    var scale: f64 = 1;
    var w: c_int = 0;
    var h: c_int = 0;
    try check(c.hs_main_display(&scale, &w, &h));
    return .{ .scale = if (scale > 0) scale else 1, .w = w, .h = h };
}

/// On-screen windows, front to back.
pub fn cgWindows(gpa: std.mem.Allocator) Error![]ax.CgWin {
    if (!supported) return error.Unsupported;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        list: std.ArrayList(ax.CgWin) = .empty,
        failed: bool = false,
        fn add(ctx: ?*anyopaque, id: u32, pid: c_int, layer: c_int, x: f64, y: f64, w: f64, h: f64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.list.append(self.gpa, .{ .id = id, .pid = pid, .layer = layer, .frame = .{ .x = x, .y = y, .w = w, .h = h } }) catch {
                self.failed = true;
            };
        }
    };
    var ctx = Ctx{ .gpa = gpa };
    try check(c.hs_cg_windows(Ctx.add, &ctx));
    if (ctx.failed) return error.Failed;
    return ctx.list.items;
}

pub const OneWindow = struct { pid: i32, frame: ax.PtRect };

/// One window by id, on screen or not.
pub fn cgWindow(id: u32) Error!OneWindow {
    if (!supported) return error.Unsupported;
    var pid: c_int = 0;
    var f: ax.PtRect = .{};
    try check(c.hs_cg_window(id, &pid, &f.x, &f.y, &f.w, &f.h));
    return .{ .pid = pid, .frame = f };
}

pub const App = struct { pid: i32, name: []const u8, front: bool, hidden: bool, regular: bool };

pub fn apps(gpa: std.mem.Allocator) Error![]App {
    if (!supported) return error.Unsupported;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        list: std.ArrayList(App) = .empty,
        failed: bool = false,
        fn add(ctx: ?*anyopaque, pid: c_int, name: [*:0]const u8, front: c_int, hidden: c_int, regular: c_int) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = self.gpa.dupe(u8, std.mem.span(name)) catch {
                self.failed = true;
                return;
            };
            self.list.append(self.gpa, .{ .pid = pid, .name = n, .front = front == 1, .hidden = hidden == 1, .regular = regular == 1 }) catch {
                self.failed = true;
            };
        }
    };
    var ctx = Ctx{ .gpa = gpa };
    try check(c.hs_apps(Ctx.add, &ctx));
    if (ctx.failed) return error.Failed;
    return ctx.list.items;
}

fn str(gpa: std.mem.Allocator, p: ?[*:0]const u8) ![]const u8 {
    return gpa.dupe(u8, std.mem.span(p orelse return ""));
}

fn tri(v: c_int) ?bool {
    return if (v < 0) null else v == 1;
}

/// Raw from what the walk handed over; strings copied into `gpa`.
pub fn rawFrom(gpa: std.mem.Allocator, r: *const RawC, pid: i32) !ax.Raw {
    return .{
        .role = try str(gpa, r.role),
        .subrole = try str(gpa, r.subrole),
        .title = try str(gpa, r.title),
        .desc = try str(gpa, r.desc),
        .value = if (r.value) |v| try gpa.dupe(u8, std.mem.span(v)) else null,
        .value_num = if (r.has_value_num != 0) r.value_num else null,
        .label = try str(gpa, r.label),
        .frame = if (r.has_frame != 0) .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h } else null,
        .enabled = tri(r.enabled),
        .focused = tri(r.focused),
        .selected = tri(r.selected),
        .expanded = tri(r.expanded),
        .minimized = tri(r.minimized),
        .depth = @intCast(@max(r.depth, 1)),
        .pid = pid,
        .handle = r.handle,
    };
}

pub const Walked = struct { count: usize, cut: bool, rc: c_int };

/// Appends what app `pid` says about itself to `out`, at most `max` things.
pub fn walk(gpa: std.mem.Allocator, pid: i32, max: usize, with_menubar: bool, out: *std.ArrayList(ax.Raw)) Error!Walked {
    if (!supported) return error.Unsupported;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        out: *std.ArrayList(ax.Raw),
        pid: i32,
        n: usize = 0,
        failed: bool = false,
        fn add(ctx: ?*anyopaque, r: *const RawC) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const raw = rawFrom(self.gpa, r, self.pid) catch {
                c.hs_ax_release(r.handle);
                self.failed = true;
                return 1;
            };
            self.out.append(self.gpa, raw) catch {
                c.hs_ax_release(r.handle);
                self.failed = true;
                return 1;
            };
            self.n += 1;
            return 0;
        }
    };
    var ctx = Ctx{ .gpa = gpa, .out = out, .pid = pid };
    const limit: c_int = @intCast(@min(max, 1_000_000));
    const rc = c.hs_ax_walk(pid, limit, @intFromBool(with_menubar), Ctx.add, &ctx);
    if (ctx.failed) return error.Failed;
    return .{ .count = ctx.n, .cut = ctx.n >= max, .rc = rc };
}

pub fn release(handle: ?*anyopaque) void {
    if (supported and handle != null) c.hs_ax_release(handle);
}

pub fn canPress(handle: ?*anyopaque) bool {
    return supported and c.hs_ax_can_press(handle) == 1;
}

pub fn press(handle: ?*anyopaque) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_ax_press(handle));
}

pub fn valueSettable(handle: ?*anyopaque) bool {
    return supported and c.hs_ax_value_settable(handle) == 1;
}

pub fn setValue(gpa: std.mem.Allocator, handle: ?*anyopaque, text: []const u8) Error!void {
    if (!supported) return error.Unsupported;
    const z = gpa.dupeSentinel(u8, text, 0) catch return error.Failed;
    defer gpa.free(z);
    try check(c.hs_ax_set_value(handle, z.ptr));
}

/// The string value, read back; null if the app gives none.
pub fn value(gpa: std.mem.Allocator, handle: ?*anyopaque, max: usize) ?[]const u8 {
    if (!supported) return null;
    const buf = gpa.alloc(u8, max + 1) catch return null;
    if (c.hs_ax_value(handle, buf.ptr, @intCast(buf.len)) != OK) return null;
    return std.mem.sliceTo(buf, 0);
}

pub const AxWin = struct { handle: ?*anyopaque, frame: ax.PtRect };

/// An app's windows as Accessibility lists them; release each handle.
pub fn axWindows(gpa: std.mem.Allocator, pid: i32) Error![]AxWin {
    if (!supported) return error.Unsupported;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        list: std.ArrayList(AxWin) = .empty,
        fn add(ctx: ?*anyopaque, h: ?*anyopaque, x: f64, y: f64, w: f64, hh: f64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.list.append(self.gpa, .{ .handle = h, .frame = .{ .x = x, .y = y, .w = w, .h = hh } }) catch c.hs_ax_release(h);
        }
    };
    var ctx = Ctx{ .gpa = gpa };
    try check(c.hs_ax_windows(pid, Ctx.add, &ctx));
    return ctx.list.items;
}

pub fn raise(pid: i32, window: ?*anyopaque) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_ax_raise(pid, window));
}

/// The current keyboard layout's key for a character (keys.Lookup).
pub fn layoutLookup(ch: u21) ?keys.Stroke {
    if (!supported) return null;
    var code: u16 = 0;
    var shift: c_int = 0;
    if (c.hs_key_for_char(ch, &code, &shift) != OK) return null;
    return .{ .code = code, .shift = shift == 1 };
}

// ---- input (posted to whatever is in front; never called by the tests) ----

pub fn postMove(x: f64, y: f64) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_post_move(x, y));
}

pub fn postClick(x: f64, y: f64, button: u2, count: u8) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_post_click(x, y, button, count));
}

pub fn postScroll(steps: i32) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_post_scroll(steps));
}

pub fn postChord(chord: keys.Chord) Error!void {
    if (!supported) return error.Unsupported;
    try check(c.hs_post_chord(chord.code, chord.mods));
}

pub fn postStep(step: keys.Step) Error!void {
    if (!supported) return error.Unsupported;
    switch (step) {
        .key => |code| try check(c.hs_post_chord(code, 0)),
        .unicode => |u| try check(c.hs_post_unicode(&u.units, u.len)),
    }
}

// ---- tests: only what needs no permission and changes nothing ----

const testing = std.testing;

test "the_permission_checks_answer_without_a_prompt" {
    if (!supported) return error.SkipZigTest;
    // whatever the answer, it comes back at once
    _ = axTrusted();
    _ = postAccess();
    _ = screenPreflight();
    _ = listenAccess();
    _ = secureInput();
}

test "the_main_display_has_a_scale" {
    if (!supported) return error.SkipZigTest;
    const d = mainDisplay() catch return error.SkipZigTest; // no display at all
    try testing.expect(d.scale >= 1 and d.w > 0 and d.h > 0);
}

test "the_window_server_list_can_be_read" {
    if (!supported) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const wins = try cgWindows(arena.allocator());
    for (wins) |w| try testing.expect(w.id != 0);
    if (wins.len > 0) {
        const one = try cgWindow(wins[0].id);
        try testing.expectEqual(wins[0].pid, one.pid);
    }
    try testing.expectError(error.NotFound, cgWindow(0xFFFF_FFF0));
}

test "the_layout_has_a_key_for_a" {
    if (!supported) return error.SkipZigTest;
    const s = layoutLookup('a') orelse return error.SkipZigTest; // a layout without Latin letters
    try testing.expect(s.code < 0x41 and !s.shift);
    // and the chord parser uses it
    const ch = try keys.parse("cmd+a", layoutLookup);
    try testing.expectEqual(s.code, ch.code);
}
