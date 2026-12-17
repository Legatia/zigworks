//! Where the wallet commands find keygate's rules, log and store.
//!
//! In a normal build these are fixed: the home folder from the system's
//! user records (getpwuid on macOS, /etc/passwd on Linux; never $HOME) and
//! on Windows the known folders (SHGetKnownFolderPath: Roaming and Local
//! AppData; never %APPDATA%). KEYGATE_RULES, KEYGATE_LOG, KEYGATE_STORE and
//! the XDG variables are ignored, so that whoever starts `keygate wallet
//! sign` can't hand it other rules (another RPC, which could fake the
//! lookup tables and the simulation) or another log (which would empty
//! per_day). A build made with -Dtest-paths honours the variables, for the
//! tests and the smoke scripts only.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;
const is_mac = builtin.os.tag == .macos;

/// The folders the fixed paths are made from.
pub const Base = struct {
    /// macOS and Linux: the home folder.
    home: []const u8 = "",
    /// Windows: Roaming AppData (the rules) and Local AppData (the log).
    roaming: []const u8 = "",
    local: []const u8 = "",
};

pub const Where = struct {
    rules: []const u8,
    log: []const u8,
    /// A directory store, or null: the system's (Keychain, Credential Manager).
    store_dir: ?[]const u8,
};

fn envPath(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const v = env.get(name) orelse return null;
    return if (v.len > 0) v else null;
}

/// The wallet commands' paths. With `honour_env` (a -Dtest-paths build),
/// KEYGATE_RULES, KEYGATE_LOG and KEYGATE_STORE are taken when set.
pub fn walletWhere(a: Allocator, env: *const std.process.Environ.Map, honour_env: bool, os: std.Target.Os.Tag, base: Base) !Where {
    var w: Where = switch (os) {
        .windows => .{
            .rules = try std.fs.path.join(a, &.{ base.roaming, "keygate", "rules" }),
            .log = try std.fs.path.join(a, &.{ base.local, "keygate", "log.jsonl" }),
            .store_dir = null,
        },
        .macos => .{
            .rules = try std.fs.path.join(a, &.{ base.home, ".config", "keygate", "rules" }),
            .log = try std.fs.path.join(a, &.{ base.home, ".local", "state", "keygate", "log.jsonl" }),
            .store_dir = null,
        },
        else => .{
            .rules = try std.fs.path.join(a, &.{ base.home, ".config", "keygate", "rules" }),
            .log = try std.fs.path.join(a, &.{ base.home, ".local", "state", "keygate", "log.jsonl" }),
            .store_dir = try std.fs.path.join(a, &.{ base.home, ".local", "share", "keygate", "secrets" }),
        },
    };
    if (honour_env) {
        if (envPath(env, "KEYGATE_RULES")) |p| w.rules = p;
        if (envPath(env, "KEYGATE_LOG")) |p| w.log = p;
        if (envPath(env, "KEYGATE_STORE")) |p| w.store_dir = p;
    }
    return w;
}

pub const Error = error{ NoHomeDirectory, OutOfMemory };

/// The folders from the system, never from the environment.
pub fn systemBase(a: Allocator, io: Io) Error!Base {
    if (is_windows) return .{ .roaming = try win.knownFolder(a, &win.roaming_app_data), .local = try win.knownFolder(a, &win.local_app_data) };
    if (is_mac) {
        const pw = std.c.getpwuid(myUid()) orelse return error.NoHomeDirectory;
        const dir = pw.dir orelse return error.NoHomeDirectory;
        const home = std.mem.span(dir);
        if (home.len == 0 or home[0] != '/') return error.NoHomeDirectory;
        return .{ .home = try a.dupe(u8, home) };
    }
    // Linux, without libc: the user's line in /etc/passwd, as getpwuid
    // reads it from files
    const text = Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", a, .limited(4 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoHomeDirectory,
    };
    return .{ .home = homeFromPasswd(text, myUid()) orelse return error.NoHomeDirectory };
}

/// The home folder of `uid` in /etc/passwd's text (name:pw:uid:gid:gecos:dir:shell).
pub fn homeFromPasswd(text: []const u8, uid: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const u = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        if (u != uid) continue;
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const dir = f.next() orelse continue;
        if (dir.len == 0 or dir[0] != '/') return null;
        return dir;
    }
    return null;
}

/// Whether the file at `path` belongs to this process's user (macOS and
/// Linux; on Windows true: there is no such check there).
pub fn ownedByMe(io: Io, path: []const u8) !bool {
    if (is_windows) return true;
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    if (is_mac) {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(f.handle, &st) != 0) return error.StatFailed;
        return st.uid == myUid();
    }
    const linux = std.os.linux;
    var sx: linux.Statx = undefined;
    const rc = linux.statx(f.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &sx);
    if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
    return sx.uid == myUid();
}

/// This process's user id (macOS and Linux).
pub fn myUid() u32 {
    if (is_mac) return std.c.getuid();
    if (builtin.os.tag == .linux) return std.os.linux.getuid();
    return 0;
}

const win = struct {
    const GUID = std.os.windows.GUID;
    // KNOWNFOLDERID values from the Windows SDK's KnownFolders.h
    const roaming_app_data: GUID = .{ .Data1 = 0x3EB685DB, .Data2 = 0x65F9, .Data3 = 0x4CF6, .Data4 = .{ 0xA0, 0x3A, 0xE3, 0xEF, 0x65, 0x72, 0x9F, 0x3D } };
    const local_app_data: GUID = .{ .Data1 = 0xF1B32785, .Data2 = 0x6FBA, .Data3 = 0x4FCF, .Data4 = .{ 0x9D, 0x55, 0x7B, 0x8E, 0x7F, 0x15, 0x70, 0x91 } };
    extern "shell32" fn SHGetKnownFolderPath(rfid: *const GUID, flags: u32, token: ?std.os.windows.HANDLE, path: *?[*:0]u16) callconv(.winapi) i32;
    extern "ole32" fn CoTaskMemFree(pv: ?*anyopaque) callconv(.winapi) void;

    fn knownFolder(a: Allocator, id: *const GUID) Error![]const u8 {
        var p: ?[*:0]u16 = null;
        const hr = SHGetKnownFolderPath(id, 0, null, &p);
        defer CoTaskMemFree(p);
        if (hr != 0 or p == null) return error.NoHomeDirectory;
        return std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(p.?)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NoHomeDirectory,
        };
    }
};

// ---- tests ----

const t = std.testing;

test "a normal build ignores the variables; a -Dtest-paths build takes them" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("KEYGATE_RULES", "/tmp/other-rules");
    try env.put("KEYGATE_LOG", "/dev/null");
    try env.put("KEYGATE_STORE", "/tmp/other-store");
    try env.put("HOME", "/tmp/other-home");
    try env.put("XDG_CONFIG_HOME", "/tmp/other-config");
    try env.put("APPDATA", "C:\\other");
    try env.put("LOCALAPPDATA", "C:\\other-local");
    const base: Base = .{ .home = "/home/owner", .roaming = "C:\\Users\\owner\\AppData\\Roaming", .local = "C:\\Users\\owner\\AppData\\Local" };
    for ([_]std.Target.Os.Tag{ .macos, .linux, .windows }) |os| {
        const w = try walletWhere(a, &env, false, os, base);
        for ([_][]const u8{ w.rules, w.log, w.store_dir orelse "" }) |p|
            try t.expect(std.mem.indexOf(u8, p, "other") == null and !std.mem.eql(u8, p, "/dev/null"));
        const tw = try walletWhere(a, &env, true, os, base);
        try t.expectEqualStrings("/tmp/other-rules", tw.rules);
        try t.expectEqualStrings("/dev/null", tw.log);
        try t.expectEqualStrings("/tmp/other-store", tw.store_dir.?);
    }
    const lw = try walletWhere(a, &env, false, .linux, base);
    try t.expectEqualStrings("/home/owner/.config/keygate/rules", lw.rules);
    try t.expectEqualStrings("/home/owner/.local/state/keygate/log.jsonl", lw.log);
    try t.expectEqualStrings("/home/owner/.local/share/keygate/secrets", lw.store_dir.?);
    try t.expect((try walletWhere(a, &env, false, .macos, base)).store_dir == null);
}

test "the home folder comes from the user records" {
    const passwd =
        \\root:x:0:0:root:/root:/bin/sh
        \\# a comment
        \\owner:x:1000:1000:The Owner:/home/owner:/bin/zsh
        \\odd:x:1001:1001::relative:/bin/sh
    ;
    try t.expectEqualStrings("/home/owner", homeFromPasswd(passwd, 1000).?);
    try t.expectEqualStrings("/root", homeFromPasswd(passwd, 0).?);
    try t.expect(homeFromPasswd(passwd, 1001) == null);
    try t.expect(homeFromPasswd(passwd, 4242) == null);
    if (!is_windows) {
        const b = try systemBase(t.allocator, t.io);
        defer t.allocator.free(b.home);
        try t.expect(std.fs.path.isAbsolute(b.home));
    }
}

test "a file is owned by this user" {
    if (is_windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rules", .data = "" });
    const p = try tmp.dir.realPathFileAlloc(t.io, "rules", t.allocator);
    defer t.allocator.free(p);
    try t.expect(try ownedByMe(t.io, p));
    // a file of the system's: owned by root
    try t.expect(!try ownedByMe(t.io, "/etc/hosts") or myUid() == 0);
}
