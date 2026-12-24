//! This computer, read: how full its disks are, its free memory, its
//! Wi-Fi signal, how long it has run, and where the system tells: its
//! temperature, a power supply too weak for it (a Raspberry Pi) and a
//! restart that waits. Only reads: nothing here changes a setting, and
//! nothing is said of the network's name or of any address.
//!
//! Reached as the server `computer` inside harness (core.zig): `state`
//! for a person or the model, `attention` as a JSON list a trigger can
//! watch (`mcp = computer/attention`); `harness doctor` shows a line of
//! it.
//!
//! What is read where:
//! - Windows: every fixed disk, memory, running time, the Wi-Fi signal
//!   (wlanapi.dll, loaded only when it is there), a restart that waits
//!   for Windows Update. No temperature: Windows gives none without
//!   administrator rights or the maker's own interface.
//! - Linux: the disks of `/`, harness's data folder and the workspace
//!   (`df -Pk`), /proc for memory, running time and the Wi-Fi signal,
//!   /sys for the temperature, a Raspberry Pi's word on power and heat,
//!   /var/run/reboot-required.
//! - Elsewhere (macOS): the disks, by `df -Pk`. The rest is not read yet.
const std = @import("std");
const builtin = @import("builtin");
const jv = @import("jv.zig");
const util = @import("util.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;

/// The server's name (`computer/state`, `mcp = computer/attention`).
pub const server_name = "computer";

pub const ToolDef = struct { name: []const u8, description: []const u8, schema_json: []const u8 };

/// The server's tools; both only read.
pub const tools = [_]ToolDef{
    .{ .name = "state", .description = "This computer now: free space on its disks, free memory, Wi-Fi signal, how long it has run, its temperature where that can be read, and what needs attention (a disk nearly full, a restart that waits, too much heat, a power supply too weak). Only reads.", .schema_json = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "attention", .description = "For a trigger (mcp = computer/attention): what `state` says needs attention, as a JSON list of {id, text}, [] when nothing does. disk_gb: a disk counts as nearly full under this many GB free (default: under a tenth of it and under 50 GB). Only reads.", .schema_json = "{\"type\":\"object\",\"properties\":{\"disk_gb\":{\"type\":\"number\"}}}" },
};

pub const Disk = struct {
    /// `C:` on Windows, where it is mounted elsewhere (`/`).
    name: []const u8,
    /// Bytes.
    total: u64,
    /// Bytes a program of the owner's can still take.
    free: u64,
};

pub const Wifi = struct {
    /// 0 to 100.
    quality: u8,
    dbm: ?i32 = null,
};

/// A Raspberry Pi's firmware on power and heat (its `get_throttled`).
pub const Throttled = struct {
    pub const under_voltage_now: u32 = 1 << 0;
    pub const slowed_now: u32 = (1 << 1) | (1 << 2) | (1 << 3);
    pub const under_voltage_before: u32 = 1 << 16;
};

pub const Reading = struct {
    disks: []const Disk = &.{},
    /// The disks were asked for and none could be read.
    disks_unread: bool = false,
    /// Bytes; 0: not read.
    mem_total: u64 = 0,
    mem_free: u64 = 0,
    /// Seconds since it started.
    up_s: ?u64 = null,
    wifi: ?Wifi = null,
    /// Thousandths of a degree Celsius.
    temp_mc: ?i64 = null,
    throttled: ?u32 = null,
    restart_waits: bool = false,
};

pub const Env = struct {
    io: Io,
    /// harness's data folder and the workspace: their disks are read
    /// (Windows reads every fixed disk instead).
    data: []const u8 = "",
    workspace: []const u8 = "",
    now_s: i64 = 0,
    /// For the tests: this reading in place of the computer's own.
    fixed: ?Reading = null,
};

/// When a disk counts as nearly full.
pub const Limits = struct {
    /// Under this many GB free; null: under a tenth of the disk and under
    /// 50 GB.
    disk_gb: ?f64 = null,
};

pub const Item = struct { id: []const u8, text: []const u8 };

pub const Out = struct { text: []const u8, is_error: bool = false };

const gb: u64 = 1 << 30;

/// One call of the `computer` server.
pub fn call(env: Env, a: Allocator, tool: []const u8, args_json: []const u8) !Out {
    const v = jv.parse(a, if (std.mem.trim(u8, args_json, " \t\r\n").len == 0) "{}" else args_json) orelse return .{ .text = "the input is not JSON", .is_error = true };
    var limits: Limits = .{};
    if (jv.get(v, "disk_gb")) |d| {
        const n = jv.num(d) orelse return .{ .text = "disk_gb is a number of GB", .is_error = true };
        if (!(n > 0) or n > 1e6) return .{ .text = "disk_gb is a number of GB above 0", .is_error = true };
        limits.disk_gb = n;
    }
    if (std.mem.eql(u8, tool, "state")) return .{ .text = try stateText(a, read(a, env), limits, env.now_s) };
    if (std.mem.eql(u8, tool, "attention")) return .{ .text = try attentionJson(a, try attention(a, read(a, env), limits, env.now_s)) };
    return .{ .text = "its tools: state, attention", .is_error = true };
}

/// This computer now. What can't be read is left out, never guessed.
pub fn read(a: Allocator, env: Env) Reading {
    if (env.fixed) |fixed| return fixed;
    var r: Reading = .{};
    if (is_windows) {
        r.disks = winDisks(a) catch &.{};
        r.disks_unread = r.disks.len == 0;
        winMemory(&r);
        r.up_s = win.GetTickCount64() / 1000;
        r.wifi = winWifi();
        r.restart_waits = winRestartWaits();
        return r;
    }
    r.disks = dfDisks(a, env) catch &.{};
    r.disks_unread = r.disks.len == 0;
    if (!is_linux) return r;
    const meminfo = readSmall(a, env.io, "/proc/meminfo");
    r.mem_total = (meminfoKb(meminfo, "MemTotal") orelse 0) * 1024;
    r.mem_free = (meminfoKb(meminfo, "MemAvailable") orelse 0) * 1024;
    r.up_s = parseUptime(readSmall(a, env.io, "/proc/uptime"));
    r.wifi = parseWireless(readSmall(a, env.io, "/proc/net/wireless"));
    r.temp_mc = parseTemp(readSmall(a, env.io, "/sys/class/thermal/thermal_zone0/temp"));
    r.throttled = parseThrottled(readSmall(a, env.io, "/sys/devices/platform/soc/soc:firmware/get_throttled"));
    r.restart_waits = if (Io.Dir.cwd().access(env.io, "/var/run/reboot-required", .{})) |_| true else |_| false;
    return r;
}

/// A small file of /proc or /sys, or "". Into a buffer: such a file says
/// its size is 0, so a read sized by it gets nothing.
fn readSmall(a: Allocator, io: Io, path: []const u8) []const u8 {
    const buf = a.alloc(u8, 1 << 14) catch return "";
    return Io.Dir.cwd().readFile(io, path, buf) catch "";
}

// ---- what it says ----

/// "28 GB", "3.2 GB", "640 MB".
fn sizeText(a: Allocator, bytes: u64) ![]const u8 {
    if (bytes >= 10 * gb) return std.fmt.allocPrint(a, "{d} GB", .{(bytes +| gb / 2) / gb});
    if (bytes >= gb) {
        const tenths = (bytes * 10 + gb / 2) / gb;
        return std.fmt.allocPrint(a, "{d}.{d} GB", .{ tenths / 10, tenths % 10 });
    }
    return std.fmt.allocPrint(a, "{d} MB", .{bytes >> 20});
}

fn percent(part: u64, whole: u64) u64 {
    if (whole == 0) return 0;
    // in thousandths first: no overflow for any disk there is
    return ((part / 1024) * 1000 / @max(1, whole / 1024) + 5) / 10;
}

/// "3 days 4 hours", "2 hours 5 minutes", "12 minutes".
fn spanText(a: Allocator, s: u64) ![]const u8 {
    const d = s / 86400;
    const h = s % 86400 / 3600;
    const m = s % 3600 / 60;
    if (d > 0) return std.fmt.allocPrint(a, "{d} day{s} {d} hour{s}", .{ d, plural(d), h, plural(h) });
    if (h > 0) return std.fmt.allocPrint(a, "{d} hour{s} {d} minute{s}", .{ h, plural(h), m, plural(m) });
    return std.fmt.allocPrint(a, "{d} minute{s}", .{ m, plural(m) });
}

fn plural(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}

fn diskText(a: Allocator, d: Disk) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} {s} free of {s}", .{ d.name, try sizeText(a, d.free), try sizeText(a, d.total) });
}

/// The reading as lines for a person or the model.
pub fn stateText(a: Allocator, r: Reading, limits: Limits, now_s: i64) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (r.disks) |d| try o.print(a, "Disk {s} ({d} %)\n", .{ try diskText(a, d), percent(d.free, d.total) });
    if (r.disks.len == 0) try o.appendSlice(a, "Disks: not read\n");
    if (r.mem_total > 0) try o.print(a, "Memory: {s} free of {s}\n", .{ try sizeText(a, r.mem_free), try sizeText(a, r.mem_total) });
    if (r.wifi) |w| {
        try o.print(a, "Wi-Fi signal: {d} %", .{w.quality});
        if (w.dbm) |x| try o.print(a, " ({d} dBm)", .{x});
        try o.append(a, '\n');
    }
    if (r.temp_mc) |mc| try o.print(a, "Temperature: {d} °C\n", .{@divFloor(mc + 500, 1000)});
    if (r.up_s) |s| try o.print(a, "Running for {s}\n", .{try spanText(a, s)});
    const items = try attention(a, r, limits, now_s);
    if (items.len == 0) try o.appendSlice(a, "Nothing needs attention.\n");
    for (items) |it| try o.print(a, "Needs attention: {s}\n", .{it.text});
    return o.items;
}

/// One line for `harness doctor`: the disks (a nearly full one says so),
/// memory, the Wi-Fi signal and the temperature, then what else needs
/// attention.
pub fn doctorText(a: Allocator, r: Reading, now_s: i64) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (r.disks, 0..) |d, i| try o.print(a, "{s}{s}{s}", .{ if (i == 0) "disk " else ", ", try diskText(a, d), switch (diskLevel(d, .{})) {
        .fine => "",
        .low => " (nearly full)",
        .full => " (almost full)",
    } });
    if (r.disks.len == 0) try o.appendSlice(a, "disks not read");
    if (r.mem_total > 0) try o.print(a, "; memory {s} free of {s}", .{ try sizeText(a, r.mem_free), try sizeText(a, r.mem_total) });
    if (r.wifi) |w| try o.print(a, "; Wi-Fi signal {d} %", .{w.quality});
    if (r.temp_mc) |mc| try o.print(a, "; {d} °C", .{@divFloor(mc + 500, 1000)});
    for (try attention(a, r, .{}, now_s)) |it| if (!std.mem.startsWith(u8, it.id, "disk")) try o.print(a, ". {s}", .{std.mem.trimEnd(u8, it.text, ".")});
    return o.items;
}

const DiskLevel = enum { fine, low, full };

/// How full a disk is: `full` with nearly nothing left (under half a GB,
/// or under a hundredth of it and under 5 GB), `low` under the owner's
/// line or, with none, under a tenth of it and under 50 GB.
fn diskLevel(d: Disk, limits: Limits) DiskLevel {
    if (d.total == 0) return .fine;
    if (d.free < gb / 2 or (d.free < d.total / 100 and d.free < 5 * gb)) return .full;
    const low = if (limits.disk_gb) |g| @as(f64, @floatFromInt(d.free)) < g * @as(f64, @floatFromInt(gb)) else d.free < d.total / 10 and d.free < 50 * gb;
    return if (low) .low else .fine;
}

/// What needs the owner's attention. An id holds the month, so a thing
/// that stays as it is, or comes back, is said again the next month and
/// not before (a trigger says an id once).
pub fn attention(a: Allocator, r: Reading, limits: Limits, now_s: i64) ![]const Item {
    var out: std.ArrayList(Item) = .empty;
    const day = util.civil(@divFloor(now_s, 86400));
    const month = try std.fmt.allocPrint(a, "{d}-{d:0>2}", .{ @as(u64, @intCast(@max(0, day.y))), day.m });
    for (r.disks) |d| switch (diskLevel(d, limits)) {
        .fine => {},
        .low => try out.append(a, .{ .id = try std.fmt.allocPrint(a, "disk {s} low {s}", .{ d.name, month }), .text = try std.fmt.allocPrint(a, "Disk {s} is nearly full: {s} free of {s}.", .{ d.name, try sizeText(a, d.free), try sizeText(a, d.total) }) }),
        // another id: said even after "nearly full" was
        .full => try out.append(a, .{ .id = try std.fmt.allocPrint(a, "disk {s} full {s}", .{ d.name, month }), .text = try std.fmt.allocPrint(a, "Disk {s} is almost full: {s} free of {s}.", .{ d.name, try sizeText(a, d.free), try sizeText(a, d.total) }) }),
    };
    // a read that fails must not pass for "all is well"
    if (r.disks_unread) try out.append(a, .{ .id = try std.fmt.allocPrint(a, "disks unread {s}", .{month}), .text = "This computer's disks could not be read this time, so a full one would go unnoticed." });
    if (r.restart_waits) try out.append(a, .{ .id = try std.fmt.allocPrint(a, "restart {s}", .{month}), .text = "This computer waits for a restart to finish its updates." });
    if (r.throttled) |bits| {
        if (bits & Throttled.under_voltage_now != 0) {
            try out.append(a, .{ .id = try std.fmt.allocPrint(a, "power {s}", .{month}), .text = "The power supply is too weak for this computer right now (under-voltage)." });
        } else if (bits & Throttled.under_voltage_before != 0)
            try out.append(a, .{ .id = try std.fmt.allocPrint(a, "power {s}", .{month}), .text = "The power supply was too weak for this computer at some time since it started (under-voltage)." });
    }
    const slowed = if (r.throttled) |bits| bits & Throttled.slowed_now != 0 else false;
    const hot = if (r.temp_mc) |mc| mc >= 85_000 else false;
    if (slowed or hot) {
        const text = if (r.temp_mc) |mc|
            try std.fmt.allocPrint(a, "This computer is too hot{s}: {d} °C.", .{ if (slowed) " and has slowed itself down" else "", @divFloor(mc + 500, 1000) })
        else
            "This computer is too hot and has slowed itself down.";
        try out.append(a, .{ .id = try std.fmt.allocPrint(a, "hot {s}", .{month}), .text = text });
    }
    return out.items;
}

/// The list as JSON: `[{"id":…,"text":…}]`.
pub fn attentionJson(a: Allocator, items: []const Item) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '[');
    for (items, 0..) |it, i| {
        if (i > 0) try o.append(a, ',');
        try o.appendSlice(a, "{\"id\":");
        try util.jsonString(&o, a, it.id);
        try o.appendSlice(a, ",\"text\":");
        try util.jsonString(&o, a, it.text);
        try o.append(a, '}');
    }
    try o.append(a, ']');
    return o.items;
}

// ---- reading what the system writes ----

/// `df -Pk`'s lines as disks: each mount once, and a volume that shares
/// another's space once (the same size and the same free space: macOS's
/// `/` and `/System/Volumes/Data`).
pub fn parseDf(a: Allocator, text: []const u8) ![]const Disk {
    var out: std.ArrayList(Disk) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        // "source blocks used available capacity% mount": the source and
        // the mount may hold spaces, so the columns are counted back from
        // the first word that ends in % and has three numbers before it
        var ends: [64]usize = undefined;
        var words: [64][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        while (n < words.len) : (n += 1) {
            words[n] = it.next() orelse break;
            ends[n] = it.index;
        }
        const cap = for (4..@max(4, n)) |i| {
            if (!std.mem.endsWith(u8, words[i], "%")) continue;
            _ = std.fmt.parseInt(u64, words[i - 3], 10) catch continue;
            _ = std.fmt.parseInt(u64, words[i - 2], 10) catch continue;
            _ = std.fmt.parseInt(i64, words[i - 1], 10) catch continue;
            break i;
        } else continue;
        const blocks = std.fmt.parseInt(u64, words[cap - 3], 10) catch continue;
        // below zero: more is taken than the owner's programs may take
        const avail: u64 = @intCast(@max(@as(i64, 0), std.fmt.parseInt(i64, words[cap - 1], 10) catch continue));
        const mount = std.mem.trim(u8, line[ends[cap]..], " \t");
        if (mount.len == 0 or blocks == 0) continue;
        // a size no disk has is not told as one
        const total = std.math.mul(u64, blocks, 1024) catch continue;
        const free = @min(total, std.math.mul(u64, avail, 1024) catch continue);
        const known = for (out.items) |d| {
            if (std.mem.eql(u8, d.name, mount) or (d.total == total and d.free == free)) break true;
        } else false;
        if (known) continue;
        try out.append(a, .{ .name = try a.dupe(u8, mount), .total = total, .free = free });
    }
    return out.items;
}

/// The disks `/`, the data folder and the workspace are on. `df` by its
/// place in the system, never by PATH.
fn dfDisks(a: Allocator, env: Env) ![]const Disk {
    for ([_][]const u8{ "/bin/df", "/usr/bin/df" }) |df| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ df, "-Pk", "/" });
        for ([_][]const u8{ env.data, env.workspace }) |p| if (p.len > 0 and p[0] == '/') try argv.append(a, p);
        const r = std.process.run(a, env.io, .{
            .argv = argv.items,
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 12),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        }) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        // a path that is gone makes df fail and still print the others
        return parseDf(a, r.stdout);
    }
    return &.{};
}

/// A line of /proc/meminfo, in kB.
pub fn meminfoKb(text: []const u8, name: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, name) or line.len <= name.len or line[name.len] != ':') continue;
        var it = std.mem.tokenizeAny(u8, line[name.len + 1 ..], " \t");
        return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
    }
    return null;
}

/// /proc/uptime: seconds, then idle seconds.
pub fn parseUptime(text: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const first = it.next() orelse return null;
    const whole = first[0 .. std.mem.indexOfScalar(u8, first, '.') orelse first.len];
    return std.fmt.parseInt(u64, whole, 10) catch null;
}

/// /proc/net/wireless: the first card that is linked. Its link quality is
/// out of 70; a level below 0 is dBm.
pub fn parseWireless(text: []const u8) ?Wifi {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var it = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        _ = it.next() orelse continue;
        const link = std.fmt.parseInt(u32, std.mem.trimEnd(u8, it.next() orelse continue, "."), 10) catch continue;
        if (link == 0) continue;
        const level = std.fmt.parseInt(i32, std.mem.trimEnd(u8, it.next() orelse "", "."), 10) catch 0;
        return .{ .quality = @intCast(@min(100, link * 100 / 70)), .dbm = if (level < 0) level else null };
    }
    return null;
}

/// A thermal zone's file: thousandths of a degree.
pub fn parseTemp(text: []const u8) ?i64 {
    const mc = std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t\r\n"), 10) catch return null;
    // a sensor that is not there reads 0 or far below
    return if (mc > 0 and mc < 150_000) mc else null;
}

/// A Raspberry Pi's get_throttled: hexadecimal, with or without 0x.
pub fn parseThrottled(text: []const u8) ?u32 {
    var s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return null;
    if (std.mem.indexOfScalar(u8, s, '=')) |i| s = s[i + 1 ..];
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) s = s[2..];
    return std.fmt.parseInt(u32, s, 16) catch null;
}

// ---- Windows ----

const win = struct {
    const windows = std.os.windows;
    const drive_fixed: u32 = 3;
    const key_read: u32 = 0x20019;
    const MemoryStatusEx = extern struct { length: u32, load: u32, total_phys: u64, avail_phys: u64, total_page: u64, avail_page: u64, total_virtual: u64, avail_virtual: u64, avail_extended: u64 };

    extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;
    extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn GetDiskFreeSpaceExW(dir: [*:0]const u16, free_for_caller: ?*u64, total: ?*u64, free: ?*u64) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GlobalMemoryStatusEx(st: *MemoryStatusEx) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    /// 0x800: from the system's own folder only, never the current one or PATH.
    const load_system32: u32 = 0x800;
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn RegOpenKeyExW(key: windows.HKEY, sub: [*:0]const u16, options: u32, sam: u32, out: *windows.HKEY) callconv(.winapi) u32;
    extern "advapi32" fn RegCloseKey(key: windows.HKEY) callconv(.winapi) u32;

    // wlanapi.dll, by address: a Windows without the wireless service has no such file
    const WlanOpenHandle = *const fn (version: u32, reserved: ?*anyopaque, negotiated: *u32, handle: *?*anyopaque) callconv(.winapi) u32;
    const WlanCloseHandle = *const fn (handle: ?*anyopaque, reserved: ?*anyopaque) callconv(.winapi) u32;
    const WlanEnumInterfaces = *const fn (handle: ?*anyopaque, reserved: ?*anyopaque, list: *?[*]const u8) callconv(.winapi) u32;
    const WlanQueryInterface = *const fn (handle: ?*anyopaque, guid: *const [16]u8, opcode: u32, reserved: ?*anyopaque, size: *u32, data: *?[*]const u8, value_type: ?*u32) callconv(.winapi) u32;
    const WlanFreeMemory = *const fn (memory: *const anyopaque) callconv(.winapi) void;
    const opcode_current_connection: u32 = 7;
    /// WLAN_INTERFACE_INFO_LIST: two counts, then entries of a GUID, a
    /// description of 256 wide characters and a state.
    const list_head: usize = 8;
    const entry_size: usize = 16 + 512 + 4;
    const state_connected: u32 = 1;
    /// WLAN_CONNECTION_ATTRIBUTES: where wlanSignalQuality is (after the
    /// state, the mode, a profile name of 256 wide characters, and of the
    /// association: the SSID, the BSS type, the address, the PHY type and
    /// index).
    const signal_at: usize = 4 + 4 + 512 + 36 + 4 + 8 + 4 + 4;
};

fn winDisks(a: Allocator) ![]const Disk {
    var out: std.ArrayList(Disk) = .empty;
    const drives = win.GetLogicalDrives();
    var i: u5 = 0;
    while (i < 26) : (i += 1) {
        if (drives & (@as(u32, 1) << i) == 0) continue;
        const letter: u8 = 'A' + @as(u8, i);
        const root = [_:0]u16{ letter, ':', '\\' };
        // the disks built in: a stick, a network folder or a disc is not this computer's
        if (win.GetDriveTypeW(&root) != win.drive_fixed) continue;
        var free: u64 = 0;
        var total: u64 = 0;
        if (!win.GetDiskFreeSpaceExW(&root, &free, &total, null).toBool() or total == 0) continue;
        try out.append(a, .{ .name = try std.fmt.allocPrint(a, "{c}:", .{letter}), .total = total, .free = free });
    }
    return out.items;
}

fn winMemory(r: *Reading) void {
    var st: win.MemoryStatusEx = std.mem.zeroes(win.MemoryStatusEx);
    st.length = @sizeOf(win.MemoryStatusEx);
    if (!win.GlobalMemoryStatusEx(&st).toBool()) return;
    r.mem_total = st.total_phys;
    r.mem_free = st.avail_phys;
}

/// The signal of the Wi-Fi link, when there is one.
fn winWifi() ?Wifi {
    if (!is_windows) return null;
    const dll = win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("wlanapi.dll"), null, win.load_system32) orelse return null;
    defer _ = win.FreeLibrary(dll);
    const open: win.WlanOpenHandle = @ptrCast(@alignCast(win.GetProcAddress(dll, "WlanOpenHandle") orelse return null));
    const close: win.WlanCloseHandle = @ptrCast(@alignCast(win.GetProcAddress(dll, "WlanCloseHandle") orelse return null));
    const list_fn: win.WlanEnumInterfaces = @ptrCast(@alignCast(win.GetProcAddress(dll, "WlanEnumInterfaces") orelse return null));
    const query: win.WlanQueryInterface = @ptrCast(@alignCast(win.GetProcAddress(dll, "WlanQueryInterface") orelse return null));
    const free: win.WlanFreeMemory = @ptrCast(@alignCast(win.GetProcAddress(dll, "WlanFreeMemory") orelse return null));
    var negotiated: u32 = 0;
    var handle: ?*anyopaque = null;
    if (open(2, null, &negotiated, &handle) != 0) return null;
    defer _ = close(handle, null);
    var list: ?[*]const u8 = null;
    if (list_fn(handle, null, &list) != 0) return null;
    const l = list orelse return null;
    defer free(l);
    const n = std.mem.readInt(u32, l[0..4], .little);
    var i: usize = 0;
    while (i < n and i < 16) : (i += 1) {
        const entry = l + win.list_head + i * win.entry_size;
        if (std.mem.readInt(u32, entry[16 + 512 ..][0..4], .little) != win.state_connected) continue;
        var size: u32 = 0;
        var data: ?[*]const u8 = null;
        if (query(handle, entry[0..16], win.opcode_current_connection, null, &size, &data, null) != 0) continue;
        const d = data orelse continue;
        defer free(d);
        if (size < win.signal_at + 4) continue;
        const q = std.mem.readInt(u32, d[win.signal_at..][0..4], .little);
        return .{ .quality = @intCast(@min(100, q)) };
    }
    return null;
}

/// Windows Update, or the servicing of Windows, waits for a restart.
fn winRestartWaits() bool {
    if (!is_windows) return false;
    const keys = [_][*:0]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\WindowsUpdate\\Auto Update\\RebootRequired"),
        std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Component Based Servicing\\RebootPending"),
    };
    for (keys) |k| {
        var h: win.windows.HKEY = undefined;
        if (win.RegOpenKeyExW(win.windows.HKEY_LOCAL_MACHINE, k, 0, win.key_read, &h) != 0) continue;
        _ = win.RegCloseKey(h);
        return true;
    }
    return false;
}

// ---- tests ----

const t = std.testing;

test "df_lines_become_disks_each_mount_once" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\Filesystem     1024-blocks      Used Available Capacity Mounted on
        \\/dev/sdc        1055762868  24096136 977963260       3% /
        \\/dev/sdc        1055762868  24096136 977963260       3% /
        \\D:\             665846780 271986772 393860008      41% /mnt/d
        \\/dev/sdb1          1048576    524288    524288      50% /media/my stick
    ;
    const disks = try parseDf(a, text);
    try t.expectEqual(3, disks.len);
    try t.expectEqualStrings("/", disks[0].name);
    try t.expectEqual(1055762868 * 1024, disks[0].total);
    try t.expectEqual(977963260 * 1024, disks[0].free);
    try t.expectEqualStrings("/mnt/d", disks[1].name);
    try t.expectEqualStrings("/media/my stick", disks[2].name);
    try t.expectEqual(0, (try parseDf(a, "df: /gone: No such file or directory\n")).len);
    // a source with spaces, free space below zero (told as none), a size
    // no disk has (left out, never a crash), and a mount with a % in it
    const odd =
        \\Filesystem           1024-blocks      Used Available Capacity Mounted on
        \\map auto_home                  0         0         0     100% /System/Volumes/Data/home
        \\//anna@nas.example/My Share 1000000  400000    600000      40% /Volumes/My Share
        \\/dev/root              30000000  29990000   -120000     101% /
        \\huge             18014398509481984         0 18014398509481984   0% /mnt/huge
        \\/dev/sdd1               2000000   1500000    500000      75% /media/50% off
    ;
    const more = try parseDf(a, odd);
    try t.expectEqual(3, more.len);
    try t.expectEqualStrings("/Volumes/My Share", more[0].name);
    try t.expectEqual(600000 * 1024, more[0].free);
    try t.expectEqualStrings("/", more[1].name);
    try t.expectEqual(0, more[1].free);
    try t.expectEqual(DiskLevel.full, diskLevel(more[1], .{}));
    try t.expectEqualStrings("/media/50% off", more[2].name);
    try t.expectEqual(2000000 * 1024, more[2].total);
    // macOS: the system's volume and the data volume share one space, told once
    const mac =
        \\Filesystem     1024-blocks      Used Available Capacity  Mounted on
        \\/dev/disk3s1s1   239362496  10485760  52428800    17%    /
        \\/dev/disk3s5     239362496 170000000  52428800    77%    /System/Volumes/Data
        \\/dev/disk5s1     976762584 500000000 476762584    52%    /Volumes/Backup
    ;
    const two = try parseDf(a, mac);
    try t.expectEqual(2, two.len);
    try t.expectEqualStrings("/", two[0].name);
    try t.expectEqualStrings("/Volumes/Backup", two[1].name);
    // and the largest size there is prints without a crash
    try t.expectEqualStrings("17179869183 GB", try sizeText(a, std.math.maxInt(u64)));
}

test "proc_and_sys_files_are_read_and_what_is_missing_is_left_out" {
    const meminfo = "MemTotal:        1895692 kB\nMemFree:          112340 kB\nMemAvailable:     903212 kB\n";
    try t.expectEqual(1895692, meminfoKb(meminfo, "MemTotal").?);
    try t.expectEqual(903212, meminfoKb(meminfo, "MemAvailable").?);
    try t.expectEqual(null, meminfoKb(meminfo, "Mem"));
    try t.expectEqual(null, meminfoKb("", "MemTotal"));
    try t.expectEqual(273912, parseUptime("273912.44 1008211.10\n").?);
    try t.expectEqual(null, parseUptime(""));
    const wireless =
        \\Inter-| sta-|   Quality        |   Discarded packets               | Missed | WE
        \\ face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22
        \\ wlan0: 0000   54.  -56.  -256        0      0      0      0      0        0
    ;
    const w = parseWireless(wireless).?;
    try t.expectEqual(77, w.quality);
    try t.expectEqual(-56, w.dbm.?);
    // no card, or one that is not linked
    try t.expectEqual(null, parseWireless("Inter-| sta-|   Quality\n face | tus | link level noise\n"));
    try t.expectEqual(null, parseWireless(" wlan0: 0000    0.    0.     0        0      0      0      0      0        0\n"));
    try t.expectEqual(54321, parseTemp("54321\n").?);
    try t.expectEqual(null, parseTemp(""));
    try t.expectEqual(null, parseTemp("0\n"));
    try t.expectEqual(0x50005, parseThrottled("50005\n").?);
    try t.expectEqual(0x50005, parseThrottled("throttled=0x50005\n").?);
    try t.expectEqual(0, parseThrottled("0x0").?);
    try t.expectEqual(null, parseThrottled(""));
}

test "a_disk_nearly_full_a_restart_heat_and_weak_power_need_attention" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 2026-12-24
    const now: i64 = 1798070400;
    const fine: Reading = .{ .disks = &.{ .{ .name = "D:", .total = 931 * gb, .free = 410 * gb }, .{ .name = "E:", .total = 2000 * gb, .free = 60 * gb } }, .mem_total = 32 * gb, .mem_free = 19 * gb };
    try t.expectEqual(0, (try attention(a, fine, .{}, now)).len);
    try t.expectEqualStrings("[]", try attentionJson(a, &.{}));
    // under a tenth and under 50 GB
    const low: Reading = .{ .disks = &.{ .{ .name = "C:", .total = 237 * gb, .free = 21 * gb }, .{ .name = "D:", .total = 931 * gb, .free = 410 * gb } }, .restart_waits = true };
    const items = try attention(a, low, .{}, now);
    try t.expectEqual(2, items.len);
    try t.expectEqualStrings("disk C: low 2026-12", items[0].id);
    try t.expectEqualStrings("Disk C: is nearly full: 21 GB free of 237 GB.", items[0].text);
    try t.expectEqualStrings("restart 2026-12", items[1].id);
    try t.expectEqualStrings("[{\"id\":\"disk C: low 2026-12\",\"text\":\"Disk C: is nearly full: 21 GB free of 237 GB.\"},{\"id\":\"restart 2026-12\",\"text\":\"This computer waits for a restart to finish its updates.\"}]", try attentionJson(a, items));
    // the same thing a month later has a new id: said again then
    try t.expectEqualStrings("disk C: low 2027-01", (try attention(a, low, .{}, now + 10 * 86400))[0].id);
    // the owner's own line: under 500 GB
    const mine = try attention(a, fine, .{ .disk_gb = 500 }, now);
    try t.expectEqual(2, mine.len);
    try t.expectEqualStrings("disk D: low 2026-12", mine[0].id);
    // above the owner's line of 20 GB: only the restart is left
    const above = try attention(a, low, .{ .disk_gb = 20 }, now + 40 * 86400);
    try t.expectEqual(1, above.len);
    try t.expectEqualStrings("restart 2027-02", above[0].id);
    // almost nothing left: another id, so it is said even after "nearly full"
    const full: Reading = .{ .disks = &.{.{ .name = "/", .total = 29 * gb, .free = 200 << 20 }} };
    const f = try attention(a, full, .{}, now);
    try t.expectEqual(1, f.len);
    try t.expectEqualStrings("disk / full 2026-12", f[0].id);
    // a big disk: 19 GB of 2000 GB is nearly full, 4 GB almost; 60 GB of 8000 GB is neither
    try t.expectEqual(DiskLevel.low, diskLevel(.{ .name = "D:", .total = 2000 * gb, .free = 19 * gb }, .{}));
    try t.expectEqual(DiskLevel.full, diskLevel(.{ .name = "D:", .total = 2000 * gb, .free = 4 * gb }, .{}));
    try t.expectEqual(DiskLevel.fine, diskLevel(.{ .name = "D:", .total = 8000 * gb, .free = 60 * gb }, .{}));
    try t.expectEqualStrings("Disk / is almost full: 200 MB free of 29 GB.", f[0].text);
    // a Raspberry Pi: under-voltage now, before, and slowed by heat
    const pi_now = try attention(a, .{ .throttled = 0x50005, .temp_mc = 82400 }, .{}, now);
    try t.expectEqual(2, pi_now.len);
    try t.expectEqualStrings("The power supply is too weak for this computer right now (under-voltage).", pi_now[0].text);
    try t.expectEqualStrings("This computer is too hot and has slowed itself down: 82 °C.", pi_now[1].text);
    const pi_before = try attention(a, .{ .throttled = 0x50000, .temp_mc = 51000 }, .{}, now);
    try t.expectEqual(1, pi_before.len);
    try t.expectEqualStrings("power 2026-12", pi_before[0].id);
    try t.expectEqualStrings("The power supply was too weak for this computer at some time since it started (under-voltage).", pi_before[0].text);
    try t.expectEqualStrings("This computer is too hot: 91 °C.", (try attention(a, .{ .temp_mc = 91000 }, .{}, now))[0].text);
    try t.expectEqual(0, (try attention(a, .{ .throttled = 0, .temp_mc = 60000 }, .{}, now)).len);
    // disks that could not be read are not "all is well"; doctor says it once
    const unread = try attention(a, .{ .disks_unread = true }, .{}, now);
    try t.expectEqual(1, unread.len);
    try t.expectEqualStrings("disks unread 2026-12", unread[0].id);
    try t.expectEqualStrings("This computer's disks could not be read this time, so a full one would go unnoticed.", unread[0].text);
    try t.expectEqualStrings("disks not read", try doctorText(a, .{ .disks_unread = true }, now));
    try t.expect(std.mem.indexOf(u8, try stateText(a, .{ .disks_unread = true }, .{}, now), "Nothing needs attention") == null);
}

test "the_state_reads_as_lines_and_doctor_gets_one" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1798070400;
    const r: Reading = .{
        .disks = &.{ .{ .name = "C:", .total = 237 * gb, .free = 21 * gb }, .{ .name = "D:", .total = 931 * gb, .free = 410 * gb } },
        .mem_total = 32 * gb,
        .mem_free = 3 * gb + gb / 5,
        .up_s = 3 * 86400 + 4 * 3600 + 120,
        .wifi = .{ .quality = 93 },
        .temp_mc = 54321,
    };
    try t.expectEqualStrings(
        \\Disk C: 21 GB free of 237 GB (9 %)
        \\Disk D: 410 GB free of 931 GB (44 %)
        \\Memory: 3.2 GB free of 32 GB
        \\Wi-Fi signal: 93 %
        \\Temperature: 54 °C
        \\Running for 3 days 4 hours
        \\Needs attention: Disk C: is nearly full: 21 GB free of 237 GB.
        \\
    , try stateText(a, r, .{}, now));
    try t.expectEqualStrings("disk C: 21 GB free of 237 GB (nearly full), D: 410 GB free of 931 GB; memory 3.2 GB free of 32 GB; Wi-Fi signal 93 %; 54 °C", try doctorText(a, r, now));
    try t.expectEqualStrings("disk / 200 MB free of 29 GB (almost full). This computer waits for a restart to finish its updates", try doctorText(a, .{ .disks = &.{.{ .name = "/", .total = 29 * gb, .free = 200 << 20 }}, .restart_waits = true }, now));
    try t.expectEqualStrings("disks not read", try doctorText(a, .{}, now));
    try t.expectEqualStrings("Disks: not read\nNothing needs attention.\n", try stateText(a, .{}, .{}, now));
    try t.expectEqualStrings("Disks: not read\nRunning for 1 hour 1 minute\nNothing needs attention.\n", try stateText(a, .{ .up_s = 3660 }, .{}, now));
    try t.expectEqualStrings("12 minutes", try spanText(a, 12 * 60 + 5));
}

test "the_server_answers_state_and_attention_on_this_computer" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: Env = .{ .io = t.io, .now_s = 1798070400 };
    const r = read(a, env);
    // a computer that runs this has a disk, and on Windows and Linux its memory is read
    try t.expect(r.disks.len > 0);
    for (r.disks) |d| try t.expect(d.total > 0 and d.free <= d.total);
    if (is_windows or is_linux) {
        try t.expect(r.mem_total > 0 and r.mem_free <= r.mem_total);
        try t.expect(r.up_s != null);
    }
    const state = try call(env, a, "state", "");
    try t.expect(!state.is_error);
    try t.expect(std.mem.startsWith(u8, state.text, "Disk "));
    const list = try call(env, a, "attention", "{\"disk_gb\": 1000000}");
    try t.expect(!list.is_error);
    // every disk is under a million GB free: each is named
    try t.expect(jv.parse(a, list.text).?.array.items.len >= r.disks.len);
    try t.expect((try call(env, a, "attention", "{\"disk_gb\": \"much\"}")).is_error);
    try t.expect((try call(env, a, "attention", "{\"disk_gb\": 0}")).is_error);
    try t.expect((try call(env, a, "state", "not json")).is_error);
    try t.expect((try call(env, a, "restart", "{}")).is_error);
}
