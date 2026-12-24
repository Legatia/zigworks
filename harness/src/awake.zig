//! Keeping this computer awake for harness's own work, and waking it for
//! a set time. A computer that has gone to sleep runs no schedule, and
//! one that falls asleep in the middle of a run leaves it half done.
//!
//! Two things, each a setting of `[computer]`:
//! - `awake` (on): while a run of the agent is going, the system is asked
//!   not to go to sleep by itself. The screen may still go dark, and the
//!   owner can put the computer to sleep at any time: that is theirs.
//! - `wake` (off): a timer wakes the computer a minute before the next set
//!   time of a trigger (core.zig keeps it at that time).
//!
//! Only `harness run` does either (`start`): a command that runs once,
//! and the tests, ask the system for nothing.
//!
//! Windows: a power request (PowerCreateRequest: `powercfg /requests`
//! names it) and a waitable timer that resumes the system (it needs
//! "Allow wake timers" in the power plan, which is Windows's to decide).
//! macOS: a power assertion, as `caffeinate -i` makes (`pmset -g
//! assertions` names it). It ends with the program, however that ends. A
//! wake time is taken from an administrator only, so none is set.
//! Elsewhere nothing is asked: a Raspberry Pi or a server does not go to
//! sleep by itself.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;
/// The systems that are asked to stay awake.
const asks = is_windows or is_macos;

/// The computer is woken this long before the set time: its network is
/// back by then.
pub const lead_s: i64 = 60;

/// What a wake timer came to.
pub const Wake = enum {
    /// None is set.
    none,
    /// Set: the system took it.
    set,
    /// This system can't be woken by a timer, or harness has no way to
    /// ask it.
    cannot,
};

/// When this computer goes to sleep by itself.
pub const Sleeps = union(enum) {
    /// Not read on this system.
    unknown,
    never,
    /// After this many seconds without use.
    after: u32,
};

var lock: std.atomic.Value(bool) = .init(false);
/// `harness run` is this process.
var live = false;
/// `[computer] awake`.
var want = true;
/// Runs going on now.
var holds: u32 = 0;
/// The system was asked and has not been told otherwise since.
var asked = false;
var request: ?*anyopaque = null;
var timer: ?*anyopaque = null;
/// macOS: the assertion that is held; 0: none.
var assertion: u32 = 0;
var wake_at: i64 = 0;
var wake_state: Wake = .none;

fn take() void {
    while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn give() void {
    lock.store(false, .release);
}

/// `harness run` begins: from now on runs hold the computer awake.
pub fn start() void {
    take();
    defer give();
    live = true;
}

/// `[computer] awake` as it reads now.
pub fn setWanted(on: bool) void {
    take();
    defer give();
    want = on;
    // switched in the middle of a run: let go, or hold, now
    if (!on and asked) osRelease();
    if (on and live and holds > 0 and !asked) osHold();
}

/// `harness run` ends: nothing is held and no timer is left.
pub fn stop() void {
    take();
    defer give();
    live = false;
    holds = 0;
    if (asked) osRelease();
    wakeOffLocked();
    if (is_windows) {
        if (request) |h| _ = win.CloseHandle(h);
        if (timer) |h| _ = win.CloseHandle(h);
    }
    request = null;
    timer = null;
}

/// A run begins. Every `hold` has its `release`.
pub fn hold() void {
    take();
    defer give();
    holds += 1;
    if (holds == 1 and live and want and !asked) osHold();
}

/// A run ended: with the last one the system may sleep again.
pub fn release() void {
    take();
    defer give();
    if (holds == 0) return;
    holds -= 1;
    if (holds == 0 and asked) osRelease();
}

/// Runs going on now.
pub fn count() u32 {
    take();
    defer give();
    return holds;
}

/// The system is asked to stay awake right now.
pub fn holding() bool {
    take();
    defer give();
    return asked;
}

fn osHold() void {
    if (is_macos) {
        const kind = mac.CFStringCreateWithCString(null, "PreventUserIdleSystemSleep", mac.utf8) orelse return;
        defer mac.CFRelease(kind);
        const why = mac.CFStringCreateWithCString(null, "harness is working", mac.utf8) orelse return;
        defer mac.CFRelease(why);
        asked = mac.IOPMAssertionCreateWithName(kind, mac.level_on, why, &assertion) == 0;
        return;
    }
    if (!is_windows) return;
    if (request == null) {
        var ctx: win.ReasonContext = .{ .version = 0, .flags = win.reason_simple_string, .reason = .{ .simple = std.unicode.utf8ToUtf16LeStringLiteral("harness is working") } };
        const h = win.PowerCreateRequest(&ctx) orelse return;
        if (h == win.invalid_handle) return;
        request = h;
    }
    // "system required" keeps it from sleeping when nobody uses it;
    // "execution required" is the same word for a computer with modern
    // standby (Windows 8 and later; before, the call fails and nothing is lost)
    const system = win.PowerSetRequest(request.?, win.request_system_required).toBool();
    const execution = win.PowerSetRequest(request.?, win.request_execution_required).toBool();
    asked = system or execution;
}

fn osRelease() void {
    asked = false;
    if (is_macos) {
        _ = mac.IOPMAssertionRelease(assertion);
        assertion = 0;
        return;
    }
    if (!is_windows) return;
    const h = request orelse return;
    _ = win.PowerClearRequest(h, win.request_system_required);
    _ = win.PowerClearRequest(h, win.request_execution_required);
}

/// A timer that wakes the computer at `unix_s`; a later call moves it.
pub fn wakeAt(unix_s: i64) Wake {
    take();
    defer give();
    if (!is_windows or !live) return .cannot;
    if (wake_at == unix_s and wake_state != .none) return wake_state;
    if (timer == null) timer = win.CreateWaitableTimerExW(null, null, 0, win.timer_all_access) orelse return .cannot;
    // above zero: a time of day, in 100 ns since 1601 (UTC)
    var due: i64 = (unix_s + 11_644_473_600) * 10_000_000;
    win.SetLastError(0);
    if (!win.SetWaitableTimer(timer.?, &due, 0, null, null, .TRUE).toBool()) return .cannot;
    // on a system that can't be woken the call still succeeds, and says so here
    wake_state = if (win.GetLastError() == win.error_not_supported) .cannot else .set;
    wake_at = unix_s;
    return wake_state;
}

/// No timer wakes the computer.
pub fn wakeOff() void {
    take();
    defer give();
    wakeOffLocked();
}

fn wakeOffLocked() void {
    if (is_windows) if (timer) |h| if (wake_state != .none) {
        _ = win.CancelWaitableTimer(h);
    };
    wake_at = 0;
    wake_state = .none;
}

/// The time the timer is set for (0: none), and what the system said.
pub fn wakeSet() struct { at: i64, state: Wake } {
    take();
    defer give();
    return .{ .at = wake_at, .state = wake_state };
}

/// When this computer goes to sleep by itself, by its power plan (on
/// mains or on battery, as it is now).
pub fn sleeps(a: std.mem.Allocator, io: std.Io) Sleeps {
    if (is_macos) {
        // The setting itself. IOKit's own call tells what is in force
        // right now: "never", as long as any program holds the Mac awake.
        const r = std.process.run(a, io, .{
            .argv = &.{ "/usr/bin/pmset", "-g" },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 12),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        }) catch return .unknown;
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        return pmsetSleeps(r.stdout);
    }
    if (!is_windows) return .unknown;
    const dll = win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("powrprof.dll"), null, win.load_system32) orelse return .unknown;
    defer _ = win.FreeLibrary(dll);
    const active: win.PowerGetActiveScheme = @ptrCast(@alignCast(win.GetProcAddress(dll, "PowerGetActiveScheme") orelse return .unknown));
    var status: win.PowerStatus = std.mem.zeroes(win.PowerStatus);
    const on_battery = win.GetSystemPowerStatus(&status).toBool() and status.ac_line == 0;
    const read: win.PowerReadValueIndex = @ptrCast(@alignCast(win.GetProcAddress(dll, if (on_battery) "PowerReadDCValueIndex" else "PowerReadACValueIndex") orelse return .unknown));
    var scheme: ?*const [16]u8 = null;
    if (active(null, &scheme) != 0) return .unknown;
    const s = scheme orelse return .unknown;
    defer _ = win.LocalFree(s);
    var secs: u32 = 0;
    if (read(null, s, &win.guid_sleep, &win.guid_sleep_after, &secs) != 0) return .unknown;
    return if (secs == 0) .never else .{ .after = secs };
}

/// The `sleep` line of `pmset -g`, in minutes: "sleep  10", or "sleep  1
/// (sleep prevented by caffeinate)". The Mac's settings as they are in use
/// on its present power, so on battery the battery's.
fn pmsetSleeps(text: []const u8) Sleeps {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        // not "disksleep", "displaysleep" or "Sleep On Power Button"
        if (!std.mem.eql(u8, it.next() orelse continue, "sleep")) continue;
        const minutes = std.fmt.parseInt(u32, it.next() orelse return .unknown, 10) catch return .unknown;
        return if (minutes == 0) .never else .{ .after = minutes *| 60 };
    }
    return .unknown;
}

/// Whether Windows counts the system as required right now, by any
/// program's asking (null: not told); on macOS whether it knows of this
/// program's asking. For the tests.
pub fn systemRequired() ?bool {
    if (is_macos) {
        const told = mac.IOPMAssertionCopyProperties(assertion) orelse return false;
        mac.CFRelease(told);
        return true;
    }
    if (!is_windows) return null;
    const dll = win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("powrprof.dll"), null, win.load_system32) orelse return null;
    defer _ = win.FreeLibrary(dll);
    const info: win.CallNtPowerInformation = @ptrCast(@alignCast(win.GetProcAddress(dll, "CallNtPowerInformation") orelse return null));
    var state: u32 = 0;
    if (info(win.system_execution_state, null, 0, &state, @sizeOf(u32)) != 0) return null;
    return state & win.es_system_required != 0;
}

/// Whether this computer sleeps the newer way, modern standby (S0 low
/// power idle), as most Windows 11 computers do (null: not Windows, or
/// not told). Microsoft's documents describe a timer that wakes for the
/// older sleep (S3) and for hibernate only.
pub fn modernStandby() ?bool {
    if (!is_windows) return null;
    const dll = win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("powrprof.dll"), null, win.load_system32) orelse return null;
    defer _ = win.FreeLibrary(dll);
    const info: win.CallNtPowerInformation = @ptrCast(@alignCast(win.GetProcAddress(dll, "CallNtPowerInformation") orelse return null));
    // SYSTEM_POWER_CAPABILITIES is 76 bytes; its byte 20 is AoAc
    var caps: [128]u8 align(8) = @splat(0);
    if (info(win.system_power_capabilities, null, 0, &caps, caps.len) != 0) return null;
    return caps[20] != 0;
}

const win = struct {
    const windows = std.os.windows;
    const invalid_handle: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
    const reason_simple_string: u32 = 0x1;
    const request_system_required: c_int = 1;
    const request_execution_required: c_int = 3;
    const timer_all_access: u32 = 0x1F0003;
    const error_not_supported: u32 = 50;
    const system_execution_state: c_int = 16;
    const system_power_capabilities: c_int = 4;
    const es_system_required: u32 = 0x1;

    /// REASON_CONTEXT: a simple string, or a module's (not used here).
    const ReasonContext = extern struct {
        version: u32,
        flags: u32,
        reason: extern union {
            detailed: extern struct { module: ?*anyopaque, id: u32, count: u32, strings: ?*anyopaque },
            simple: [*:0]const u16,
        },
    };
    /// SYSTEM_POWER_STATUS.
    const PowerStatus = extern struct { ac_line: u8, battery_flag: u8, battery_percent: u8, system_status: u8, battery_life: u32, battery_full_life: u32 };

    /// The power plan's group "Sleep" and its setting "Sleep after"
    /// (238C9FA8-0AAD-41ED-83F4-97BE242C8F20 and
    /// 29F6C1DB-86DA-48C5-9FDB-F2B67B1F44DA, as Windows lays a GUID out).
    const guid_sleep = [16]u8{ 0xA8, 0x9F, 0x8C, 0x23, 0xAD, 0x0A, 0xED, 0x41, 0x83, 0xF4, 0x97, 0xBE, 0x24, 0x2C, 0x8F, 0x20 };
    const guid_sleep_after = [16]u8{ 0xDB, 0xC1, 0xF6, 0x29, 0xDA, 0x86, 0xC5, 0x48, 0x9F, 0xDB, 0xF2, 0xB6, 0x7B, 0x1F, 0x44, 0xDA };

    extern "kernel32" fn PowerCreateRequest(ctx: *ReasonContext) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn PowerSetRequest(request: *anyopaque, kind: c_int) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn PowerClearRequest(request: *anyopaque, kind: c_int) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CreateWaitableTimerExW(attrs: ?*anyopaque, name: ?[*:0]const u16, flags: u32, access: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetWaitableTimer(timer: *anyopaque, due: *const i64, period: i32, routine: ?*anyopaque, arg: ?*anyopaque, resume_it: windows.BOOL) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CancelWaitableTimer(timer: *anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn SetLastError(code: u32) callconv(.winapi) void;
    extern "kernel32" fn GetSystemPowerStatus(status: *PowerStatus) callconv(.winapi) windows.BOOL;
    /// 0x800: from the system's own folder only, never the current one or PATH.
    const load_system32: u32 = 0x800;
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn LocalFree(memory: *const anyopaque) callconv(.winapi) ?*anyopaque;

    // powrprof.dll, by address
    const PowerGetActiveScheme = *const fn (root: ?*anyopaque, scheme: *?*const [16]u8) callconv(.winapi) u32;
    const PowerReadValueIndex = *const fn (root: ?*anyopaque, scheme: *const [16]u8, group: *const [16]u8, setting: *const [16]u8, value: *u32) callconv(.winapi) u32;
    const CallNtPowerInformation = *const fn (level: c_int, in: ?*anyopaque, in_len: u32, out: ?*anyopaque, out_len: u32) callconv(.winapi) i32;
};

/// Whether Windows takes a timer that wakes this computer (null: not
/// Windows, or no timer could be made). A timer of its own, far off and
/// taken away at once.
pub fn canWake() ?bool {
    if (!is_windows) return null;
    const h = win.CreateWaitableTimerExW(null, null, 0, win.timer_all_access) orelse return null;
    defer _ = win.CloseHandle(h);
    // 2100-01-01
    var due: i64 = (4102444800 + 11_644_473_600) * 10_000_000;
    win.SetLastError(0);
    if (!win.SetWaitableTimer(h, &due, 0, null, null, .TRUE).toBool()) return null;
    const can = win.GetLastError() != win.error_not_supported;
    _ = win.CancelWaitableTimer(h);
    return can;
}

pub const DoctorLine = struct { text: []const u8, ok: bool = true };

/// One line for `harness doctor`: when this computer goes to sleep by
/// itself and what harness does about it, by `[computer]`'s `awake` and
/// `wake`. Null where there is nothing to say. Not ok: `wake = on` where
/// nothing can wake the computer.
/// `s`: what `sleeps` read.
pub fn doctorLine(a: std.mem.Allocator, s: Sleeps, awake_on: bool, wake_on: bool) !?DoctorLine {
    if (!asks) {
        if (wake_on) return .{ .text = "[computer] wake = on does nothing on this system: waking is built for Windows only. Take the line out", .ok = false };
        return null;
    }
    if (s == .unknown and !wake_on) return null;
    var o: std.ArrayList(u8) = .empty;
    var ok = true;
    switch (s) {
        .unknown => try o.appendSlice(a, "when this computer goes to sleep could not be read"),
        .never => try o.appendSlice(a, "this computer does not go to sleep by itself"),
        .after => |secs| {
            try o.appendSlice(a, "this computer goes to sleep after ");
            if (secs >= 3600 and secs % 3600 == 0) {
                try o.print(a, "{d} hour{s}", .{ secs / 3600, if (secs == 3600) "" else "s" });
            } else try o.print(a, "{d} minute{s}", .{ @max(1, secs / 60), if (secs / 60 <= 1) "" else "s" });
            try o.appendSlice(a, " without use; ");
            try o.appendSlice(a, if (awake_on) "harness run keeps it awake while the agent works" else "[computer] awake = off: it may go to sleep in the middle of a run");
        },
    }
    if (wake_on) {
        if (is_macos) {
            ok = false;
            try o.appendSlice(a, "; [computer] wake = on does nothing here: macOS takes a wake time only from an administrator (pmset)");
        } else if (canWake() == false) {
            ok = false;
            try o.appendSlice(a, "; [computer] wake = on, but Windows says this computer can't be woken by a timer");
        } else if (modernStandby() == true) {
            // Windows takes the timer on such a computer too, and nobody has seen it wake one
            try o.appendSlice(a, "; [computer] wake = on: Windows takes the timer, but this computer has modern standby, where waking by a timer is not yet tried");
        } else try o.appendSlice(a, "; asleep, it is woken a minute before a trigger's set time ([computer] wake = on)");
    } else if (s == .after) {
        try o.appendSlice(a, "; a trigger's set time waits until it is awake");
        // no word of waking where it is untried, or can't be had
        if (!is_macos and modernStandby() != true) try o.appendSlice(a, " ([computer] wake = on wakes it)");
    }
    return .{ .text = o.items, .ok = ok };
}

const mac = struct {
    const utf8: u32 = 0x08000100;
    const level_on: u32 = 255;

    extern "CoreFoundation" fn CFStringCreateWithCString(alloc: ?*anyopaque, text: [*:0]const u8, encoding: u32) callconv(.c) ?*anyopaque;
    extern "CoreFoundation" fn CFRelease(cf: *anyopaque) callconv(.c) void;
    extern "IOKit" fn IOPMAssertionCreateWithName(kind: *anyopaque, level: u32, name: *anyopaque, id: *u32) callconv(.c) i32;
    extern "IOKit" fn IOPMAssertionRelease(id: u32) callconv(.c) i32;
    extern "IOKit" fn IOPMAssertionCopyProperties(id: u32) callconv(.c) ?*anyopaque;
};

// ---- tests ----

const t = std.testing;

test "runs_hold_the_computer_awake_only_under_harness_run_and_the_setting" {
    defer stop();
    // the setting as it is unless a test before this one left it otherwise
    setWanted(true);
    // a command that runs once, and the tests: counted, nothing asked
    hold();
    try t.expectEqual(1, count());
    try t.expect(!holding());
    release();
    try t.expectEqual(0, count());
    // a release too many changes nothing
    release();
    try t.expectEqual(0, count());

    start();
    const before = systemRequired();
    hold();
    hold();
    try t.expectEqual(2, count());
    // asked of Windows and of macOS; elsewhere there is nothing to ask
    try t.expectEqual(asks, holding());
    if (asks) try t.expectEqual(true, systemRequired().?);
    release();
    // the other run still goes
    try t.expectEqual(asks, holding());
    release();
    try t.expect(!holding());
    // let go: unless another program asks, Windows no longer counts it;
    // macOS is asked for this program's own word
    if (asks and before.? == false) try t.expectEqual(false, systemRequired().?);

    // the setting off: nothing asked, and switched off in a run it lets go
    setWanted(false);
    hold();
    try t.expect(!holding());
    release();
    setWanted(true);
    hold();
    try t.expectEqual(asks, holding());
    setWanted(false);
    try t.expect(!holding());
    // and switched on again in the same run it holds again
    setWanted(true);
    try t.expectEqual(asks, holding());
    release();
    try t.expect(!holding());
}

test "a_wake_timer_is_set_moved_and_taken_away" {
    defer stop();
    // outside harness run: none
    try t.expectEqual(Wake.cannot, wakeAt(4102444800));
    try t.expectEqual(Wake.none, wakeSet().state);
    start();
    // 2100-01-01: far off, and taken away below
    const w = wakeAt(4102444800);
    if (!is_windows) {
        try t.expectEqual(Wake.cannot, w);
        return;
    }
    // set, or this system can't be woken: Windows's word either way
    try t.expect(w == .set or w == .cannot);
    try t.expectEqual(4102444800, wakeSet().at);
    try t.expectEqual(w, wakeAt(4102444800));
    _ = wakeAt(4102444800 + 3600);
    try t.expectEqual(4102444800 + 3600, wakeSet().at);
    wakeOff();
    try t.expectEqual(0, wakeSet().at);
    try t.expectEqual(Wake.none, wakeSet().state);
}

test "doctor_says_when_this_computer_sleeps_and_a_wake_setting_that_does_nothing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (is_macos) {
        // read from this Mac, never set; a Mac that doesn't tell gets no line
        const read = sleeps(a, t.io);
        try t.expectEqual(read == .unknown, try doctorLine(a, read, true, false) == null);
        const line = (try doctorLine(a, .{ .after = 600 }, true, false)).?;
        try t.expect(line.ok);
        try t.expectEqualStrings("this computer goes to sleep after 10 minutes without use; harness run keeps it awake while the agent works; a trigger's set time waits until it is awake", line.text);
        try t.expectEqualStrings("this computer does not go to sleep by itself", (try doctorLine(a, .never, true, false)).?.text);
        const off = (try doctorLine(a, .{ .after = 60 }, false, false)).?;
        try t.expect(std.mem.indexOf(u8, off.text, "after 1 minute without use; [computer] awake = off: it may go to sleep in the middle of a run") != null);
        // no waking is offered here, and one that is asked for is named
        const woken = (try doctorLine(a, .{ .after = 600 }, true, true)).?;
        try t.expect(!woken.ok);
        try t.expect(std.mem.endsWith(u8, woken.text, "; [computer] wake = on does nothing here: macOS takes a wake time only from an administrator (pmset)"));
        return;
    }
    if (!is_windows) {
        try t.expectEqual(null, try doctorLine(a, sleeps(a, t.io), true, false));
        const off = (try doctorLine(a, sleeps(a, t.io), true, true)).?;
        try t.expect(!off.ok);
        try t.expect(std.mem.startsWith(u8, off.text, "[computer] wake = on does nothing on this system"));
        return;
    }
    // a Windows whose power plan can't be read says nothing without wake
    const line = (try doctorLine(a, sleeps(a, t.io), true, false)) orelse return;
    try t.expect(line.ok);
    try t.expect(std.mem.startsWith(u8, line.text, "this computer "));
    const woken = (try doctorLine(a, sleeps(a, t.io), false, true)).?;
    try t.expectEqual(canWake() != false, woken.ok);
    try t.expect(std.mem.indexOf(u8, woken.text, "[computer] wake = on") != null);
    // Windows always tells which kind of sleep this computer has, and the
    // line promises a waking only where the older kind is
    const modern = modernStandby().?;
    if (canWake() != false) {
        try t.expectEqual(modern, std.mem.indexOf(u8, woken.text, "modern standby, where waking by a timer is not yet tried") != null);
        try t.expectEqual(!modern, std.mem.indexOf(u8, woken.text, "asleep, it is woken a minute before") != null);
    }
    if (sleeps(a, t.io) == .after) {
        try t.expect(std.mem.indexOf(u8, line.text, "keeps it awake while the agent works") != null);
        try t.expect(std.mem.indexOf(u8, line.text, "a trigger's set time waits until it is awake") != null);
        try t.expectEqual(!modern, std.mem.indexOf(u8, line.text, "[computer] wake = on wakes it") != null);
        try t.expect(std.mem.indexOf(u8, woken.text, "[computer] awake = off") != null);
    }
}

test "the_sleep_setting_of_a_mac_is_read_from_pmset_and_not_what_holds_it_now" {
    const text =
        \\System-wide power settings:
        \\Currently in use:
        \\ standby              1
        \\ Sleep On Power Button 1
        \\ disksleep            10
        \\ sleep                {s}
        \\ displaysleep         0
        \\
    ;
    try t.expectEqual(Sleeps{ .after = 60 }, pmsetSleeps(std.fmt.comptimePrint(text, .{"1 (sleep prevented by powerd, caffeinate)"})));
    try t.expectEqual(Sleeps{ .after = 1800 }, pmsetSleeps(std.fmt.comptimePrint(text, .{"30"})));
    try t.expectEqual(Sleeps.never, pmsetSleeps(std.fmt.comptimePrint(text, .{"0"})));
    try t.expectEqual(Sleeps.unknown, pmsetSleeps(std.fmt.comptimePrint(text, .{"soon"})));
    // no such line: not told, not "never"
    try t.expectEqual(Sleeps.unknown, pmsetSleeps(" disksleep            10\n displaysleep         0\n"));
    try t.expectEqual(Sleeps.unknown, pmsetSleeps(""));
}
