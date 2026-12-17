//! Where secret values are kept: the macOS Keychain, the Windows
//! Credential Manager, or (elsewhere, and in tests) one file per secret in
//! a directory only the user can read.
const std = @import("std");
const builtin = @import("builtin");
const rules = @import("rules.zig");
const Io = std.Io;

pub const Error = error{ StoreFailed, OutOfMemory };

pub const Store = union(enum) {
    /// A directory; each secret is a file in it, readable by the user only.
    dir: []const u8,
    keychain,
    wincred,

    pub fn describe(s: Store) []const u8 {
        return switch (s) {
            // Windows: keygate sets no permissions on the files (README, Limits)
            .dir => if (is_windows) "a file per secret, with its folder's permissions" else "a file per secret, readable only by you",
            .keychain => "the macOS Keychain",
            .wincred => "the Windows Credential Manager",
        };
    }

    /// A name the rules file wouldn't take is refused here too: in the
    /// directory store it is a file name.
    pub fn put(s: Store, io: Io, name: []const u8, value: []const u8) Error!void {
        if (!rules.validName(name)) return error.StoreFailed;
        switch (s) {
            .dir => |d| dirPut(io, d, name, value) catch return error.StoreFailed,
            .keychain => if (is_mac) try mac.put(name, value) else unreachable,
            .wincred => if (is_windows) try win.put(name, value) else unreachable,
        }
    }

    /// Stores `value` only when nothing is stored under `name`; never
    /// replaces. The directory store creates the file exclusively and the
    /// Keychain refuses a duplicate itself. The Credential Manager has no
    /// such write: it is read first and written after, which another
    /// process could slip between (keygate makes wallets under a lock
    /// file, so two `wallet new` don't).
    pub fn add(s: Store, io: Io, name: []const u8, value: []const u8) Error!Added {
        if (!rules.validName(name)) return error.StoreFailed;
        switch (s) {
            .dir => |d| return dirAdd(io, d, name, value) catch |e| switch (e) {
                error.PathAlreadyExists => .exists,
                else => error.StoreFailed,
            },
            .keychain => if (is_mac) return mac.add(name, value) else unreachable,
            .wincred => if (is_windows) {
                const have = try win.get(std.heap.page_allocator, name);
                if (have) |v| {
                    std.crypto.secureZero(u8, v);
                    std.heap.page_allocator.free(v);
                    return .exists;
                }
                try win.put(name, value);
                return .added;
            } else unreachable,
        }
    }

    /// The value, or null if none is stored. Caller frees.
    pub fn get(s: Store, io: Io, gpa: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        if (!rules.validName(name)) return error.StoreFailed;
        return switch (s) {
            .dir => |d| dirGet(io, gpa, d, name),
            .keychain => if (is_mac) mac.get(gpa, name) else unreachable,
            .wincred => if (is_windows) win.get(gpa, name) else unreachable,
        };
    }

    /// False if there was nothing to remove.
    pub fn remove(s: Store, io: Io, name: []const u8) Error!bool {
        if (!rules.validName(name)) return error.StoreFailed;
        return switch (s) {
            .dir => |d| {
                var dir = Io.Dir.cwd().openDir(io, d, .{}) catch |e| switch (e) {
                    error.FileNotFound => return false,
                    else => return error.StoreFailed,
                };
                defer dir.close(io);
                dir.deleteFile(io, name) catch |e| switch (e) {
                    error.FileNotFound => return false,
                    else => return error.StoreFailed,
                };
                return true;
            },
            .keychain => if (is_mac) mac.remove(name) else unreachable,
            .wincred => if (is_windows) win.remove(name) else unreachable,
        };
    }
};

pub const Added = enum { added, exists };

const is_mac = builtin.os.tag == .macos;
const is_windows = builtin.os.tag == .windows;

/// The system's store, unless `override` names a directory.
pub fn default(override: ?[]const u8, data_dir: ?[]const u8) Store {
    if (override) |d| return .{ .dir = d };
    if (is_mac) return .keychain;
    if (is_windows) return .wincred;
    return .{ .dir = data_dir orelse "keygate-secrets" };
}

fn dirPut(io: Io, path: []const u8, name: []const u8, value: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, path);
    // iterate: on Linux a plain open is O_PATH, and fchmod on it fails with EBADF
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (!is_windows) {
        // the directory too: nobody else may list it
        try dir.setPermissions(io, .fromMode(0o700));
    }
    // a new file each time, so its permissions are ours from the start
    dir.deleteFile(io, name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    var f = try dir.createFile(io, name, .{
        .exclusive = true,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    });
    defer f.close(io);
    try f.writeStreamingAll(io, value);
}

fn dirAdd(io: Io, path: []const u8, name: []const u8, value: []const u8) !Added {
    try Io.Dir.cwd().createDirPath(io, path);
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (!is_windows) try dir.setPermissions(io, .fromMode(0o700));
    var f = try dir.createFile(io, name, .{
        .exclusive = true,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    });
    defer f.close(io);
    try f.writeStreamingAll(io, value);
    return .added;
}

fn dirGet(io: Io, gpa: std.mem.Allocator, path: []const u8, name: []const u8) Error!?[]u8 {
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return error.StoreFailed,
    };
    defer dir.close(io);
    return dir.readFileAlloc(io, name, gpa, .limited(64 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        else => error.StoreFailed,
    };
}

const service = "keygate";

const mac = struct {
    const OSStatus = i32;
    const errSecItemNotFound: OSStatus = -25300;
    extern "Security" fn SecKeychainAddGenericPassword(keychain: ?*anyopaque, service_len: u32, service_name: [*]const u8, account_len: u32, account: [*]const u8, password_len: u32, password: [*]const u8, item: ?*?*anyopaque) OSStatus;
    extern "Security" fn SecKeychainFindGenericPassword(keychain: ?*anyopaque, service_len: u32, service_name: [*]const u8, account_len: u32, account: [*]const u8, password_len: ?*u32, password: ?*?[*]u8, item: ?*?*anyopaque) OSStatus;
    extern "Security" fn SecKeychainItemModifyAttributesAndData(item: *anyopaque, attrs: ?*anyopaque, len: u32, data: [*]const u8) OSStatus;
    extern "Security" fn SecKeychainItemFreeContent(attrs: ?*anyopaque, data: ?*anyopaque) OSStatus;
    extern "Security" fn SecKeychainItemDelete(item: *anyopaque) OSStatus;
    extern "CoreFoundation" fn CFRelease(cf: *anyopaque) void;

    fn find(name: []const u8, item: *?*anyopaque, len: ?*u32, data: ?*?[*]u8) OSStatus {
        return SecKeychainFindGenericPassword(null, service.len, service, @intCast(name.len), name.ptr, len, data, item);
    }

    fn put(name: []const u8, value: []const u8) Error!void {
        var item: ?*anyopaque = null;
        const st = find(name, &item, null, null);
        if (st == 0) {
            defer CFRelease(item.?);
            if (SecKeychainItemModifyAttributesAndData(item.?, null, @intCast(value.len), value.ptr) != 0) return error.StoreFailed;
            return;
        }
        if (st != errSecItemNotFound) return error.StoreFailed;
        if (SecKeychainAddGenericPassword(null, service.len, service, @intCast(name.len), name.ptr, @intCast(value.len), value.ptr, null) != 0) return error.StoreFailed;
    }

    const errSecDuplicateItem: OSStatus = -25299;

    /// Adds, never replaces: a duplicate is refused by the Keychain.
    fn add(name: []const u8, value: []const u8) Error!Added {
        const st = SecKeychainAddGenericPassword(null, service.len, service, @intCast(name.len), name.ptr, @intCast(value.len), value.ptr, null);
        if (st == errSecDuplicateItem) return .exists;
        if (st != 0) return error.StoreFailed;
        return .added;
    }

    fn get(gpa: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        var len: u32 = 0;
        var data: ?[*]u8 = null;
        const st = SecKeychainFindGenericPassword(null, service.len, service, @intCast(name.len), name.ptr, &len, &data, null);
        if (st == errSecItemNotFound) return null;
        if (st != 0) return error.StoreFailed;
        defer _ = SecKeychainItemFreeContent(null, data);
        const out = try gpa.alloc(u8, len);
        @memcpy(out, data.?[0..len]);
        return out;
    }

    fn remove(name: []const u8) Error!bool {
        var item: ?*anyopaque = null;
        const st = find(name, &item, null, null);
        if (st == errSecItemNotFound) return false;
        if (st != 0) return error.StoreFailed;
        defer CFRelease(item.?);
        if (SecKeychainItemDelete(item.?) != 0) return error.StoreFailed;
        return true;
    }
};

const win = struct {
    const windows = std.os.windows;
    const BOOL = windows.BOOL;
    const FILETIME = extern struct { lo: u32, hi: u32 };
    const CREDENTIALW = extern struct {
        Flags: u32 = 0,
        Type: u32,
        TargetName: [*:0]const u16,
        Comment: ?[*:0]const u16 = null,
        LastWritten: FILETIME = .{ .lo = 0, .hi = 0 },
        CredentialBlobSize: u32,
        CredentialBlob: ?[*]const u8,
        Persist: u32,
        AttributeCount: u32 = 0,
        Attributes: ?*anyopaque = null,
        TargetAlias: ?[*:0]const u16 = null,
        UserName: ?[*:0]const u16 = null,
    };
    const CRED_TYPE_GENERIC = 1;
    const CRED_PERSIST_LOCAL_MACHINE = 2;
    const ERROR_NOT_FOUND = 1168;
    extern "advapi32" fn CredWriteW(cred: *const CREDENTIALW, flags: u32) callconv(.winapi) BOOL;
    extern "advapi32" fn CredReadW(target: [*:0]const u16, typ: u32, flags: u32, cred: *?*CREDENTIALW) callconv(.winapi) BOOL;
    extern "advapi32" fn CredDeleteW(target: [*:0]const u16, typ: u32, flags: u32) callconv(.winapi) BOOL;
    extern "advapi32" fn CredFree(buf: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    const prefix = service ++ ":";

    /// "keygate:NAME" for the system calls; a name too long for `buf` is
    /// refused.
    fn target(buf: *[128]u16, name: []const u8) Error![*:0]const u16 {
        if (name.len > buf.len - prefix.len - 1) return error.StoreFailed;
        var i: usize = 0;
        for (prefix) |c| {
            buf[i] = c;
            i += 1;
        }
        for (name) |c| {
            buf[i] = c;
            i += 1;
        }
        buf[i] = 0;
        return buf[0..i :0].ptr;
    }

    fn put(name: []const u8, value: []const u8) Error!void {
        var tb: [128]u16 = undefined;
        const cred: CREDENTIALW = .{
            .Type = CRED_TYPE_GENERIC,
            .TargetName = try target(&tb, name),
            .CredentialBlobSize = @intCast(value.len),
            .CredentialBlob = value.ptr,
            .Persist = CRED_PERSIST_LOCAL_MACHINE,
        };
        if (CredWriteW(&cred, 0) == .FALSE) return error.StoreFailed;
    }

    fn get(gpa: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        var tb: [128]u16 = undefined;
        var cred: ?*CREDENTIALW = null;
        if (CredReadW(try target(&tb, name), CRED_TYPE_GENERIC, 0, &cred) == .FALSE) {
            if (GetLastError() == ERROR_NOT_FOUND) return null;
            return error.StoreFailed;
        }
        defer CredFree(cred.?);
        const c = cred.?;
        const out = try gpa.alloc(u8, c.CredentialBlobSize);
        if (c.CredentialBlobSize > 0) @memcpy(out, c.CredentialBlob.?[0..c.CredentialBlobSize]);
        return out;
    }

    fn remove(name: []const u8) Error!bool {
        var tb: [128]u16 = undefined;
        if (CredDeleteW(try target(&tb, name), CRED_TYPE_GENERIC, 0) == .FALSE) {
            if (GetLastError() == ERROR_NOT_FOUND) return false;
            return error.StoreFailed;
        }
        return true;
    }
};

const t = std.testing;

test "the directory store keeps, replaces and removes values" {
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(path);
    const sub = try std.fs.path.join(t.allocator, &.{ path, "secrets" });
    defer t.allocator.free(sub);
    const s: Store = .{ .dir = sub };

    try t.expectEqual(null, try s.get(io, t.allocator, "gh"));
    try s.put(io, "gh", "first-value-123");
    try s.put(io, "gh", "second-value-456");
    const got = (try s.get(io, t.allocator, "gh")).?;
    defer t.allocator.free(got);
    try t.expectEqualStrings("second-value-456", got);

    if (!is_windows) {
        const st = try Io.Dir.cwd().statFile(io, sub, .{});
        try t.expectEqual(0o700, st.permissions.toMode() & 0o777);
        var d = try Io.Dir.cwd().openDir(io, sub, .{});
        defer d.close(io);
        const fst = try d.statFile(io, "gh", .{});
        try t.expectEqual(0o600, fst.permissions.toMode() & 0o777);
    }

    try t.expect(try s.remove(io, "gh"));
    try t.expect(!try s.remove(io, "gh"));
    try t.expectEqual(null, try s.get(io, t.allocator, "gh"));
}

test "add stores a value only where none is" {
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(path);
    const sub = try std.fs.path.join(t.allocator, &.{ path, "secrets" });
    defer t.allocator.free(sub);
    const s: Store = .{ .dir = sub };
    try t.expectEqual(Added.added, try s.add(io, "wallet-a", "first-value-123"));
    try t.expectEqual(Added.exists, try s.add(io, "wallet-a", "second-value-456"));
    const got = (try s.get(io, t.allocator, "wallet-a")).?;
    defer t.allocator.free(got);
    try t.expectEqualStrings("first-value-123", got);
    if (!is_windows) {
        var d = try Io.Dir.cwd().openDir(io, sub, .{});
        defer d.close(io);
        try t.expectEqual(0o600, (try d.statFile(io, "wallet-a", .{})).permissions.toMode() & 0o777);
    }
    try t.expectError(error.StoreFailed, s.add(io, "../x", "v"));
}

test "a name that is not a secret's name never reaches the store" {
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(path);
    const sub = try std.fs.path.join(t.allocator, &.{ path, "secrets" });
    defer t.allocator.free(sub);
    const s: Store = .{ .dir = sub };
    try s.put(io, "gh", "a-value-to-keep-123");
    // a file beside the store, which "../outside" would name
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "not a secret" });

    const as: [200]u8 = @splat('a');
    const bad_names = [_][]const u8{ "../outside", "..", ".", "", "a/b", "a\\b", "GH", "g h", as[0..65], &as };
    for (bad_names) |name| {
        try t.expectError(error.StoreFailed, s.remove(io, name));
        try t.expectError(error.StoreFailed, s.get(io, t.allocator, name));
        try t.expectError(error.StoreFailed, s.put(io, name, "some-value-123456"));
    }
    const still = try tmp.dir.readFileAlloc(io, "outside", t.allocator, .limited(64));
    defer t.allocator.free(still);
    try t.expectEqualStrings("not a secret", still);

    // a good name that isn't stored, the longest name, and the one that is
    try t.expect(!try s.remove(io, "nosuch"));
    try s.put(io, as[0..64], "longest-name-value");
    try t.expect(try s.remove(io, as[0..64]));
    try t.expect(try s.remove(io, "gh"));
}

test "the Windows target name: bounded" {
    if (!is_windows) return error.SkipZigTest;
    var buf: [128]u16 = undefined;
    const as: [500]u8 = @splat('a');
    const ok = try win.target(&buf, as[0..64]);
    try t.expectEqual(@as(usize, win.prefix.len + 64), std.mem.len(ok));
    _ = try win.target(&buf, as[0 .. 128 - win.prefix.len - 1]);
    try t.expectError(error.StoreFailed, win.target(&buf, as[0 .. 128 - win.prefix.len]));
    try t.expectError(error.StoreFailed, win.target(&buf, &as));
}

fn envIs(name: []const u8, want: []const u8) bool {
    const got = t.environ.getAlloc(t.allocator, name) catch return false;
    defer t.allocator.free(got);
    return std.mem.eql(u8, got, want);
}

// The system's store is the user's own, so this runs only when asked for:
//   zig build unit -Dsystem-store-tests
// which sets KEYGATE_SYSTEM_STORE_TESTS=1 for the tests. It writes one
// entry, "keygate" / "keygate-selftest-entry", and removes it.
test "the system store keeps, replaces and removes a value (only when asked for)" {
    if (!is_mac and !is_windows) return error.SkipZigTest;
    if (!envIs("KEYGATE_SYSTEM_STORE_TESTS", "1")) return error.SkipZigTest;
    const io = t.io;
    const s = default(null, null);
    try t.expect(s != .dir);
    const name = "keygate-selftest-entry";
    _ = s.remove(io, name) catch {};
    defer _ = s.remove(io, name) catch {};

    try t.expectEqual(null, try s.get(io, t.allocator, name));
    try t.expect(!try s.remove(io, name));
    try s.put(io, name, "first-selftest-value");
    try s.put(io, name, "second-selftest-value-longer");
    const got = (try s.get(io, t.allocator, name)).?;
    defer t.allocator.free(got);
    try t.expectEqualStrings("second-selftest-value-longer", got);
    try t.expect(try s.remove(io, name));
    try t.expect(!try s.remove(io, name));
    try t.expectEqual(null, try s.get(io, t.allocator, name));
}
