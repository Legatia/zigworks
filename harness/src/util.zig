//! Small helpers shared by the modules: the clock and UTC dates.
const std = @import("std");
const Io = std.Io;

/// Files only the owner can read (POSIX); the default on Windows.
pub const private_file: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);

/// `p` (absolute) with each Windows short name (`RUNNER~1`, `PROGRA~1`)
/// as its long name, for the parts that exist; the rest as written.
/// Real paths keep the names they were given, so two names of one folder
/// compare equal only after this. Elsewhere `p` as it is.
pub fn longPath(arena: std.mem.Allocator, p: []const u8) []const u8 {
    if (@import("builtin").os.tag != .windows) return p;
    if (std.mem.indexOfScalar(u8, p, '~') == null) return p;
    return longPathWindows(arena, p, 0) catch p;
}

fn longPathWindows(arena: std.mem.Allocator, p: []const u8, depth: u32) ![]const u8 {
    const k32 = struct {
        extern "kernel32" fn GetLongPathNameW(short: [*:0]const u16, long: [*]u16, len: u32) callconv(.winapi) u32;
    };
    if (depth > 64 or p.len == 0) return error.NotFound;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(arena, p);
    const buf = try arena.alloc(u16, std.os.windows.PATH_MAX_WIDE + 1);
    const n = k32.GetLongPathNameW(wide.ptr, buf.ptr, @intCast(buf.len));
    if (n > 0 and n < buf.len) return std.unicode.utf16LeToUtf8Alloc(arena, buf[0..n]);
    // not there (a file not made yet): its folder's long name, then the rest
    const sep = std.mem.lastIndexOfAny(u8, std.mem.trimEnd(u8, p, "/\\"), "/\\") orelse return error.NotFound;
    if (sep == 0 or p[sep - 1] == ':') return error.NotFound;
    const head = try longPathWindows(arena, p[0..sep], depth + 1);
    return std.mem.concat(arena, u8, &.{ head, p[sep..] });
}

/// Writes `data` as the file `path` (readable by the owner only), whole or
/// not at all: into a new file beside it, synced to disk, then renamed over
/// it. A reader, in this process or another, gets the old content or the
/// new, never a part, and a crash leaves one of them. On Windows a program
/// that holds the file open without letting it be deleted (a virus
/// scanner, an editor, a backup) makes the rename fail while it does: it is
/// tried again for up to 2 s, then the error, the old file kept and no
/// temporary one left.
pub fn writeReplace(io: Io, path: []const u8, data: []const u8) !void {
    return replace(io, path, data, 2000, false);
}

pub fn writeReplaceWaiting(io: Io, path: []const u8, data: []const u8, wait_ms: u32) !void {
    return replace(io, path, data, wait_ms, false);
}

/// writeReplace for a file nobody but the user may read, wherever its
/// folder is. On Windows a file otherwise takes its folder's access list:
/// the user's own under their profile, whatever was set on another drive or
/// a shared folder. Here the new file gets a list of its own with one
/// entry, the user, before anything is written to it, and keeps it through
/// the rename. A volume that keeps no access lists (FAT, some shares) is
/// written as writeReplace does, as a mode is lost there on other systems;
/// a volume that keeps them and refuses this one is an error, and nothing
/// is written.
pub fn writeReplaceOwnerOnly(io: Io, path: []const u8, data: []const u8) !void {
    return replace(io, path, data, 2000, true);
}

fn replace(io: Io, path: []const u8, data: []const u8, wait_ms: u32, owner_only: bool) !void {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}.tmp-{s}", .{ path, &std.fmt.bytesToHex(rnd, .lower) });
    const cwd = Io.Dir.cwd();
    {
        var f = try cwd.createFile(io, tmp, .{ .exclusive = true, .permissions = private_file });
        defer f.close(io);
        errdefer cwd.deleteFile(io, tmp) catch {};
        if (owner_only) try ownerOnly(f, tmp);
        try f.writeStreamingAll(io, data);
        try f.sync(io);
    }
    errdefer cwd.deleteFile(io, tmp) catch {};
    var waited: u32 = 0;
    while (true) {
        if (cwd.rename(tmp, cwd, path, io)) |_| return else |e| {
            // held open by a program that doesn't share deletion: Windows
            // says access denied, or a sharing violation std doesn't name
            const held = @import("builtin").os.tag == .windows and (e == error.AccessDenied or e == error.Unexpected);
            if (!held or waited >= wait_ms) return e;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        waited += 50;
    }
}

/// Windows: gives the open file `f` at `path` an access list of its own
/// with one entry, the user this program runs as, and none inherited.
pub fn ownerOnly(f: Io.File, path: []const u8) !void {
    if (@import("builtin").os.tag != .windows) return;
    const w = winacl;
    var flags: u32 = 0;
    const told = w.GetVolumeInformationByHandleW(f.handle, null, 0, null, null, &flags, null, 0).toBool();
    if (told and flags & w.FILE_PERSISTENT_ACLS == 0) return;
    var buf: [std.os.windows.PATH_MAX_WIDE + 8]u16 = undefined;
    const p16 = try winPath(&buf, path);
    var ea = [1]w.EXPLICIT_ACCESS_W{.{
        .permissions = w.FILE_ALL_ACCESS,
        .mode = w.SET_ACCESS,
        .inheritance = 0,
        .trustee = .{ .form = w.TRUSTEE_IS_NAME, .kind = w.TRUSTEE_IS_USER, .name = @constCast(std.unicode.utf8ToUtf16LeStringLiteral("CURRENT_USER")) },
    }};
    var acl: ?*anyopaque = null;
    if (w.SetEntriesInAclW(1, &ea, null, &acl) != 0) return error.AccessDenied;
    defer _ = w.LocalFree(acl);
    if (w.SetNamedSecurityInfoW(p16, w.SE_FILE_OBJECT, w.DACL_SECURITY_INFORMATION | w.PROTECTED_DACL_SECURITY_INFORMATION, null, null, acl, null) != 0) return error.AccessDenied;
}

/// `path` for Windows' own calls: wide, ended with 0, and a full path
/// (C:\…) in the form that may be longer than 260 characters.
fn winPath(buf: []u16, path: []const u8) ![:0]u16 {
    const full = path.len >= 3 and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
    if (path.len + 8 > buf.len) return error.NameTooLong;
    var n: usize = 0;
    if (full) for ("\\\\?\\") |c| {
        buf[n] = c;
        n += 1;
    };
    n += std.unicode.wtf8ToWtf16Le(buf[n..], path) catch return error.BadPathName;
    if (full) for (buf[0..n]) |*c| {
        if (c.* == '/') c.* = '\\';
    };
    buf[n] = 0;
    return buf[0..n :0];
}

/// Windows: the access list of the file at `path` as Windows writes one
/// (`D:P(A;;FA;;;S-1-5-…)`: protected from the folder's, one entry giving
/// all access to that account).
pub fn accessListText(a: std.mem.Allocator, path: []const u8) ![]u8 {
    if (@import("builtin").os.tag != .windows) return error.Unsupported;
    const w = winacl;
    var buf: [std.os.windows.PATH_MAX_WIDE + 8]u16 = undefined;
    const p16 = try winPath(&buf, path);
    var dacl: ?*anyopaque = null;
    var sd: ?*anyopaque = null;
    if (w.GetNamedSecurityInfoW(p16, w.SE_FILE_OBJECT, w.DACL_SECURITY_INFORMATION, null, null, &dacl, null, &sd) != 0) return error.AccessDenied;
    defer _ = w.LocalFree(sd);
    var text: ?[*:0]u16 = null;
    if (!w.ConvertSecurityDescriptorToStringSecurityDescriptorW(sd.?, 1, w.DACL_SECURITY_INFORMATION, &text, null).toBool()) return error.Unexpected;
    defer _ = w.LocalFree(text);
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(text.?));
}

const winacl = struct {
    const windows = std.os.windows;
    const SE_FILE_OBJECT: c_int = 1;
    const DACL_SECURITY_INFORMATION: u32 = 0x4;
    const PROTECTED_DACL_SECURITY_INFORMATION: u32 = 0x80000000;
    const FILE_PERSISTENT_ACLS: u32 = 0x8;
    const FILE_ALL_ACCESS: u32 = 0x1F01FF;
    const SET_ACCESS: c_int = 2;
    const TRUSTEE_IS_NAME: c_int = 1;
    const TRUSTEE_IS_USER: c_int = 1;
    const TRUSTEE_W = extern struct {
        multiple: ?*anyopaque = null,
        multiple_op: c_int = 0,
        form: c_int,
        kind: c_int,
        name: ?*anyopaque,
    };
    const EXPLICIT_ACCESS_W = extern struct {
        permissions: u32,
        mode: c_int,
        inheritance: u32,
        trustee: TRUSTEE_W,
    };
    extern "kernel32" fn GetVolumeInformationByHandleW(file: windows.HANDLE, name: ?[*]u16, name_len: u32, serial: ?*u32, max_component: ?*u32, flags: ?*u32, fs: ?[*]u16, fs_len: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn SetEntriesInAclW(count: u32, entries: [*]EXPLICIT_ACCESS_W, old: ?*anyopaque, new: *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn SetNamedSecurityInfoW(name: [*:0]u16, kind: c_int, info: u32, owner: ?*anyopaque, group: ?*anyopaque, dacl: ?*anyopaque, sacl: ?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetNamedSecurityInfoW(name: [*:0]const u16, kind: c_int, info: u32, owner: ?*?*anyopaque, group: ?*?*anyopaque, dacl: *?*anyopaque, sacl: ?*?*anyopaque, sd: *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn ConvertSecurityDescriptorToStringSecurityDescriptorW(sd: *anyopaque, rev: u32, info: u32, text: *?[*:0]u16, len: ?*u32) callconv(.winapi) windows.BOOL;
};

/// One environment variable.
pub const Var = struct { name: []const u8, value: []const u8 };

/// Variables of the system itself that programs on Windows cannot do
/// without, and that hold no secrets: without SystemRoot name lookups fail
/// (so nothing reaches the network), without PATHEXT and ComSpec commands
/// are not found, and without the profile folders npm, node and others
/// have nowhere to keep their files. Other systems need none.
pub const system_var_names: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{
    "SystemRoot",   "SystemDrive",       "windir",            "ComSpec",
    "PATHEXT",      "TEMP",              "TMP",               "USERPROFILE",
    "HOMEDRIVE",    "HOMEPATH",          "APPDATA",           "LOCALAPPDATA",
    "ProgramData",  "ProgramFiles",      "ProgramFiles(x86)", "ProgramW6432",
    "CommonProgramFiles", "CommonProgramFiles(x86)", "CommonProgramW6432", "USERNAME",
    "USERDOMAIN",   "COMPUTERNAME",      "OS",                "PROCESSOR_ARCHITECTURE",
    "NUMBER_OF_PROCESSORS",
} else &.{};

/// A Linux desktop's display, for the MCP servers harness starts (a
/// server that opens a window, as keygate's checkout under spendmcp does,
/// needs it): where the X or Wayland display is, and its key. No secrets.
/// Other systems need none.
pub const linux_display_var_names: []const []const u8 = &.{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XAUTHORITY" };
pub const display_var_names: []const []const u8 = if (@import("builtin").os.tag == .linux) linux_display_var_names else &.{};

test "a_linux_desktops_display_variables_go_to_mcp_servers_there_only" {
    try std.testing.expectEqual(4, linux_display_var_names.len);
    try std.testing.expectEqual(@import("builtin").os.tag == .linux, display_var_names.len == 4);
}

/// The named variables that are set in `map`, in the order named.
/// A program harness starts: `set` when a setting names it (null when no
/// file is there), else `name` beside harness (`exe_dir`), else on
/// `path_var`; null: not found. On Windows `name` gets `.exe`.
pub fn findProgram(io: Io, a: std.mem.Allocator, name: []const u8, set: []const u8, exe_dir: []const u8, path_var: []const u8) ?[]const u8 {
    const windows = @import("builtin").os.tag == .windows;
    if (set.len > 0) return if (Io.Dir.cwd().statFile(io, set, .{})) |_| set else |_| null;
    const exe = if (windows) std.fmt.allocPrint(a, "{s}.exe", .{name}) catch return null else name;
    if (exe_dir.len > 0) {
        const p = std.fs.path.join(a, &.{ exe_dir, exe }) catch return null;
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| return p else |_| {}
    }
    var it = std.mem.tokenizeScalar(u8, path_var, if (windows) ';' else ':');
    while (it.next()) |dir| {
        const p = std.fs.path.join(a, &.{ dir, exe }) catch continue;
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| return p else |_| {}
    }
    return null;
}

/// A program looked for on PATH: its file name, and whether a folder of
/// that name counts (findProgram takes one; the browser search does not).
pub const Wanted = struct { name: []const u8, folders: bool = true };

/// For each of `wanted`, the first folder of `path_var` (not on Windows:
/// `:` between them) that has it, or "" when none has: what looking for
/// each in turn finds, in one pass. A folder named twice is looked at
/// once, and with 16 or more folders the pass runs on up to 8 threads:
/// under WSL the Windows folders on PATH (62 on one machine) take about
/// 1 ms a look, and seven names took 0.3 s at every start.
pub fn pathFolders(io: Io, a: std.mem.Allocator, wanted: []const Wanted, path_var: []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path_var, ':');
    next: while (it.next()) |d| {
        for (dirs.items) |seen| if (std.mem.eql(u8, seen, d)) continue :next;
        try dirs.append(a, d);
    }
    const out = try a.alloc([]const u8, wanted.len);
    @memset(out, "");
    if (dirs.items.len == 0 or wanted.len == 0) return out;
    const workers: usize = if (dirs.items.len < 16) 1 else 8;
    // each worker's own row: the index of the first folder it found each in
    const none = std.math.maxInt(usize);
    const rows = try a.alloc(usize, workers * wanted.len);
    @memset(rows, none);
    const Pass = struct {
        fn run(pio: Io, all: []const []const u8, want: []const Wanted, row: []usize, first: usize, step: usize) void {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            var i = first;
            while (i < all.len) : (i += step) {
                for (want, row) |w, *at| {
                    if (at.* != none) continue;
                    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ all[i], w.name }) catch continue;
                    const st = Io.Dir.cwd().statFile(pio, p, .{}) catch continue;
                    if (st.kind == .directory and !w.folders) continue;
                    at.* = i;
                }
            }
        }
    };
    var threads: [8]?std.Thread = @splat(null);
    for (1..workers) |k| {
        threads[k] = std.Thread.spawn(.{}, Pass.run, .{ io, dirs.items, wanted, rows[k * wanted.len ..][0..wanted.len], k, workers }) catch null;
    }
    Pass.run(io, dirs.items, wanted, rows[0..wanted.len], 0, workers);
    for (1..workers) |k| {
        if (threads[k]) |th| th.join() else Pass.run(io, dirs.items, wanted, rows[k * wanted.len ..][0..wanted.len], k, workers);
    }
    for (out, 0..) |*o, n| {
        var best: usize = none;
        for (0..workers) |k| best = @min(best, rows[k * wanted.len + n]);
        if (best != none) o.* = dirs.items[best];
    }
    return out;
}

/// Whether the program at `path` runs: null when `path -version` ends
/// well within 10 s, else why not, in a few words (its first line of
/// error, or how it ended). For ffmpeg, which can be there and not run
/// when a library it was built against has been updated away.
pub fn programFails(io: Io, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const r = std.process.run(a, io, .{
        .argv = &.{ path, "-version" },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) e else @errorName(e);
    switch (r.term) {
        .exited => |c| if (c == 0) return null,
        else => {},
    }
    const err = std.mem.trim(u8, r.stderr, " \t\r\n");
    if (err.len > 0) return cut(err[0 .. std.mem.indexOfScalar(u8, err, '\n') orelse err.len], 200);
    return switch (r.term) {
        .exited => |c| try std.fmt.allocPrint(a, "exit code {d}", .{c}),
        else => "it was ended",
    };
}

pub fn pickVars(arena: std.mem.Allocator, map: *const std.process.Environ.Map, names: []const []const u8) ![]const Var {
    var out: std.ArrayList(Var) = .empty;
    for (names) |n| {
        if (map.get(n)) |v| try out.append(arena, .{ .name = n, .value = try arena.dupe(u8, v) });
    }
    return out.items;
}

pub fn nowSeconds(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

pub fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// "2026-11-19T08:12:00Z".
pub fn isoTime(buf: *[20]u8, secs: i64) []const u8 {
    const days = @divFloor(secs, 86400);
    const sod: u64 = @intCast(secs - days * 86400);
    // Howard Hinnant's civil_from_days
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u64, @intCast(std.math.clamp(y, 0, 9999))), @as(u64, @intCast(m)), @as(u64, @intCast(d)), sod / 3600, sod / 60 % 60, sod % 60,
    }) catch unreachable;
}

/// Days since 1970-01-01 → (year, month, day).
pub fn civil(days: i64) struct { y: i64, m: u8, d: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = @intCast(m), .d = @intCast(d) };
}

/// (year, month, day) → seconds at midnight UTC.
pub fn daysFromCivil(y0: i64, m: u8, d: u8) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Parses "2026-11-19T08:12:00Z" (as written by isoTime) to seconds.
pub fn parseIso(s: []const u8) ?i64 {
    if (s.len != 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const se = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or se > 60) return null;
    return daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + se;
}

/// Monday = 0 … Sunday = 6, for a day number since 1970-01-01 (a Thursday).
pub fn weekday(days: i64) u3 {
    return @intCast(@mod(days + 3, 7));
}

/// Appends `s` as a JSON string (with quotes). JSON is UTF-8: bytes that
/// are not go in as U+FFFD, so the result is always valid.
pub fn jsonString(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            i += try appendUtf8Seq(out, gpa, s[i..]);
            continue;
        }
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try out.print(gpa, "\\u{x:0>4}", .{c}),
            else => try out.append(gpa, c),
        }
        i += 1;
    }
    try out.append(gpa, '"');
}

const replacement = "\u{fffd}";

/// `s` with each run of bytes that is not UTF-8 replaced by U+FFFD; `s`
/// itself when it is valid.
pub fn validUtf8(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len + 16);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            try out.append(arena, s[i]);
            i += 1;
        } else i += try appendUtf8Seq(&out, arena, s[i..]);
    }
    return out.items;
}

/// Appends the sequence `s` starts with (its first byte is 0x80 or more),
/// or U+FFFD for as many bytes as could have begun one (the "maximal
/// subpart"); returns how many bytes of `s` it took.
fn appendUtf8Seq(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !usize {
    const need: usize = switch (s[0]) {
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => {
            try out.appendSlice(gpa, replacement);
            return 1;
        },
    };
    var k: usize = 1;
    while (k < need and k < s.len and isCont(s[k])) : (k += 1) {
        // the second byte's narrower ranges: no overlong forms, no
        // surrogate halves, nothing above U+10FFFF
        if (k == 1) {
            const ok = switch (s[0]) {
                0xe0 => s[1] >= 0xa0,
                0xed => s[1] <= 0x9f,
                0xf0 => s[1] >= 0x90,
                0xf4 => s[1] <= 0x8f,
                else => true,
            };
            if (!ok) break;
        }
    }
    if (k == need) {
        try out.appendSlice(gpa, s[0..k]);
    } else {
        try out.appendSlice(gpa, replacement);
    }
    return k;
}

/// A command's first word and what follows it. They are split at a line
/// break too: a phone's keyboard may put one after the word.
pub fn splitWord(text: []const u8) struct { word: []const u8, rest: []const u8 } {
    const s = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, s, " \t\r\n") orelse s.len;
    return .{ .word = s[0..end], .rest = std.mem.trim(u8, s[end..], " \t\r\n") };
}

/// Cuts `s` to at most `max` bytes without splitting a UTF-8 sequence.
/// Where the bytes are not UTF-8 (no sequence starts in the 3 bytes before
/// the cut), it is a hard cut at `max`, so cutting parts off a text always
/// moves on.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and max - n < 3 and isCont(s[n])) n -= 1;
    if (n == 0 or isCont(s[n])) return s[0..max];
    return s[0..n];
}

fn isCont(c: u8) bool {
    return c & 0xc0 == 0x80;
}

/// `text` as a tab-separated field holds it: `\`, tab, CR and LF as `\\`,
/// `\t`, `\r`, `\n`, so it can't end its line or its field.
pub fn escapeField(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        else => try out.append(gpa, c),
    };
}

/// The text an `escapeField` field holds; error.BadEscape for one it
/// could not have written.
pub fn unescapeField(gpa: std.mem.Allocator, field: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < field.len) : (i += 1) {
        if (field[i] != '\\') {
            try out.append(gpa, field[i]);
            continue;
        }
        i += 1;
        if (i == field.len) return error.BadEscape;
        try out.append(gpa, switch (field[i]) {
            '\\' => '\\',
            't' => '\t',
            'r' => '\r',
            'n' => '\n',
            else => return error.BadEscape,
        });
    }
    return out.toOwnedSlice(gpa);
}

const t = std.testing;

test "systemVars_takes_only_the_named_ones_that_are_set" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var map = std.process.Environ.Map.init(arena.allocator());
    try map.put("SystemRoot", "C:\\Windows");
    try map.put("TEMP", "C:\\Temp");
    try map.put("MY_API_KEY", "secret");
    const got = try pickVars(arena.allocator(), &map, &.{ "SystemRoot", "ComSpec", "TEMP" });
    try t.expectEqual(2, got.len);
    try t.expectEqualStrings("SystemRoot", got[0].name);
    try t.expectEqualStrings("C:\\Windows", got[0].value);
    try t.expectEqualStrings("TEMP", got[1].name);
}

test "dates_round_trip" {
    var buf: [20]u8 = undefined;
    const s = isoTime(&buf, 1795996800 + 86400 + 3723);
    try t.expectEqualStrings("2026-12-01T01:02:03Z", s);
    try t.expectEqual(1795996800 + 86400 + 3723, parseIso(s).?);
    try t.expectEqual(null, parseIso("2026-13-01T00:00:00Z"));
    // 2026-11-19 is a Thursday
    try t.expectEqual(3, weekday(@divFloor(parseIso("2026-11-19T12:00:00Z").?, 86400)));
}

test "json_strings_are_escaped" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try jsonString(&out, t.allocator, "a\"b\\c\nd\x01");
    try t.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001\"", out.items);
    try t.expectEqualStrings("ab", cut("ab\xc3\xa9", 3));
}

test "bytes_that_are_not_utf8_become_replacement_characters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = "plain, caf\xc3\xa9, \xf0\x9f\x98\x80";
    try t.expectEqual(ok.ptr, (try validUtf8(a, ok)).ptr);
    // a lone continuation byte, an overlong form, a surrogate half, too large, a cut-off sequence
    try t.expectEqualStrings("a\u{fffd}b", try validUtf8(a, "a\x80b"));
    try t.expectEqualStrings("\u{fffd}\u{fffd}x", try validUtf8(a, "\xc0\x80x"));
    try t.expectEqualStrings("\u{fffd}\u{fffd}\u{fffd}", try validUtf8(a, "\xed\xa0\x80"));
    try t.expectEqualStrings("\u{fffd}\u{fffd}\u{fffd}\u{fffd}", try validUtf8(a, "\xf4\x90\x80\x80"));
    try t.expectEqualStrings("ok \u{fffd}", try validUtf8(a, "ok \xf0\x9f\x98"));
    // JSON strings come out valid whatever they were given
    var out: std.ArrayList(u8) = .empty;
    try jsonString(&out, a, "a\x80b\xc3 \xc3\xa9");
    try t.expectEqualStrings("\"a\u{fffd}b\u{fffd} \xc3\xa9\"", out.items);
    try t.expect(std.unicode.utf8ValidateSlice(out.items));
}

test "cut_moves_on_through_bytes_that_are_not_utf8" {
    // no sequence starts anywhere near the cut: a hard cut at the limit
    const junk: [5000]u8 = @splat(0x80);
    try t.expectEqual(4096, cut(&junk, 4096).len);
    // so cutting parts off a text, as telegram.split does, always ends
    var rest: []const u8 = &junk;
    var parts: usize = 0;
    while (rest.len > 4096) : (parts += 1) rest = rest[cut(rest, 4096).len..];
    try t.expectEqual(1, parts);
    // a character is still never split
    try t.expectEqualStrings("a", cut("a\xf0\x9f\x98\x80", 4));
    try t.expectEqualStrings("a\xf0\x9f\x98\x80", cut("a\xf0\x9f\x98\x80b", 5));
}

test "a_replaced_file_is_the_old_or_the_new_never_a_part" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "state" });
    // two whole versions, large enough that a write takes a while
    const one = try a.alloc(u8, 256 * 1024);
    @memset(one, 'a');
    const two = try a.alloc(u8, 200 * 1024);
    @memset(two, 'b');
    try writeReplace(t.io, path, one);
    const Reader = struct {
        fn run(p: []const u8, x: []const u8, y: []const u8, done: *std.atomic.Value(bool), bad: *std.atomic.Value(u32), reads: *std.atomic.Value(u32)) void {
            var buf: [300 * 1024]u8 = undefined;
            while (!done.load(.acquire)) {
                const got = Io.Dir.cwd().readFile(t.io, p, &buf) catch {
                    _ = bad.fetchAdd(1, .acq_rel);
                    continue;
                };
                _ = reads.fetchAdd(1, .acq_rel);
                if (!std.mem.eql(u8, got, x) and !std.mem.eql(u8, got, y)) _ = bad.fetchAdd(1, .acq_rel);
            }
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var bad: std.atomic.Value(u32) = .init(0);
    var reads: std.atomic.Value(u32) = .init(0);
    const th = try std.Thread.spawn(.{}, Reader.run, .{ path, one, two, &done, &bad, &reads });
    for (0..60) |i| try writeReplace(t.io, path, if (i % 2 == 0) two else one);
    done.store(true, .release);
    th.join();
    try t.expect(reads.load(.acquire) > 0);
    try t.expectEqual(0, bad.load(.acquire));
    // nothing left beside it
    var d = try tmp.dir.openDir(t.io, ".", .{ .iterate = true });
    defer d.close(t.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |_| n += 1;
    try t.expectEqual(1, n);
}

test "an_owner_only_file_has_one_entry_of_its_own_windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // a file written the usual way has what its folder gives it
    const plain = try std.fs.path.join(a, &.{ dir, "plain" });
    try writeReplace(t.io, plain, "x");
    const usual = try accessListText(a, plain);
    try t.expect(!std.mem.startsWith(u8, usual, "D:P"));
    // owner only: protected from the folder's list, one entry, all access
    const path = try std.fs.path.join(a, &.{ dir, "code" });
    for ([_][]const u8{ "first", "second" }) |data| {
        try writeReplaceOwnerOnly(t.io, path, data);
        const text = try accessListText(a, path);
        errdefer std.debug.print("access list: {s}\n", .{text});
        try t.expect(std.mem.startsWith(u8, text, "D:P"));
        try t.expectEqual(1, std.mem.count(u8, text, "("));
        // (the account is written as its number, S-1-5-21-…, or by a short
        // name where Windows has one: LA is the built-in Administrator, as
        // on GitHub's runners. Never a group everyone is in.)
        try t.expect(std.mem.indexOf(u8, text, "(A;;FA;;;") != null);
        for ([_][]const u8{ ";;;WD)", ";;;AU)", ";;;BU)", ";;;IU)", ";;;AC)" }) |wide| try t.expect(std.mem.indexOf(u8, text, wide) == null);
        try t.expectEqualStrings(data, try tmp.dir.readFileAlloc(t.io, "code", a, .unlimited));
    }
    // (forward slashes in a full path are taken too)
    const slashed = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    try writeReplaceOwnerOnly(t.io, slashed, "third");
    try t.expect(std.mem.startsWith(u8, try accessListText(a, path), "D:P"));
}

test "a_replace_waits_for_a_program_that_holds_the_file_windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    const k = struct {
        extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "state" });
    try writeReplace(t.io, path, "old");
    // as many programs open a file: reading, sharing reads alone
    const hold = struct {
        fn open(p: []const u8, al: std.mem.Allocator) !windows.HANDLE {
            const h = k.CreateFileW(try std.unicode.utf8ToUtf16LeAllocZ(al, p), 0x80000000, 0x1, null, 3, 0, null);
            if (h == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
            return h;
        }
        fn closeLater(h: windows.HANDLE) void {
            t.io.sleep(.fromMilliseconds(400), .awake) catch {};
            windows.CloseHandle(h);
        }
    };
    const h = try hold.open(path, a);
    const th = try std.Thread.spawn(.{}, hold.closeLater, .{h});
    const started = Io.Clock.awake.now(t.io);
    try writeReplace(t.io, path, "new");
    th.join();
    try t.expect(started.durationTo(Io.Clock.awake.now(t.io)).toMilliseconds() >= 300);
    try t.expectEqualStrings("new", try tmp.dir.readFileAlloc(t.io, "state", a, .limited(16)));
    // one that doesn't let go: an error, the old content, no temporary file
    const h2 = try hold.open(path, a);
    defer windows.CloseHandle(h2);
    try t.expect(if (writeReplaceWaiting(t.io, path, "newer", 300)) |_| false else |_| true);
    try t.expectEqualStrings("new", try tmp.dir.readFileAlloc(t.io, "state", a, .limited(16)));
    var d = try tmp.dir.openDir(t.io, ".", .{ .iterate = true });
    defer d.close(t.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |_| n += 1;
    try t.expectEqual(1, n);
}

test "one_pass_over_PATH_finds_what_looking_for_each_program_in_turn_finds" {
    // (`:` between PATH's folders: a Windows path has one of its own)
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // 40 folders; a program in a few, one as a folder, one folder missing
    var path: std.ArrayList(u8) = .empty;
    for (0..40) |i| {
        const d = try std.fmt.allocPrint(a, "d{d}", .{i});
        if (i != 7) try tmp.dir.createDirPath(t.io, d);
        if (i == 33 or i == 12) try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/yt-dlp", .{d}), .data = "x" });
        if (i == 9) try tmp.dir.createDirPath(t.io, try std.fmt.allocPrint(a, "{s}/chromium", .{d}));
        if (i == 9) try tmp.dir.createDirPath(t.io, try std.fmt.allocPrint(a, "{s}/ffmpeg", .{d}));
        if (i == 30) try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/chromium", .{d}), .data = "x" });
        if (i == 39) try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/ffmpeg", .{d}), .data = "x" });
        try path.print(a, "{s}/{s}:", .{ root, d });
        // a folder named twice, and an empty entry
        if (i == 12) try path.print(a, "{s}/d33::", .{root});
    }
    const wanted = [_]Wanted{ .{ .name = "yt-dlp" }, .{ .name = "ffmpeg" }, .{ .name = "gallery-dl" }, .{ .name = "chromium", .folders = false } };
    for ([_][]const u8{ path.items, path.items[0 .. (root.len + 4) * 5], "" }) |pv| {
        const got = try pathFolders(t.io, a, &wanted, pv);
        for (wanted[0..3], got[0..3]) |w, folder| {
            const each = findProgram(t.io, a, w.name, "", "", pv);
            const one = findProgram(t.io, a, w.name, "", "", folder);
            try t.expectEqualStrings(each orelse "", one orelse "");
        }
        if (pv.len == path.items.len) {
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/d12", .{root}), got[0]);
            // a folder of the name: findProgram takes it, the browser search does not
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/d9", .{root}), got[1]);
            try t.expectEqualStrings("", got[2]);
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/d30", .{root}), got[3]);
        } else for (got) |g| try t.expectEqualStrings("", g);
    }
}
