//! What a file has beside its content and its permission bits: its owner
//! and group, its extended attributes and its access list (ACL). A file
//! that undo or restore puts back is a new one, renamed into the old one's
//! place; `carry` gives it what the old one had, on macOS and Linux. On
//! Windows `replace` puts it there, by a call that keeps the old one's ACL.
const std = @import("std");
const builtin = @import("builtin");
const clone = @import("clone.zig");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const mac = builtin.os.tag == .macos;

/// The signature of `carry`.
pub const Fn = *const fn (gpa: std.mem.Allocator, io: Io, from: Io.File, to: Io.File) anyerror!bool;

/// Gives the open file `to`, which harness made just now, the owner and
/// group, the extended attributes and the access list of the open file
/// `from`: no more and no less, so an access list that `to` has from its
/// folder goes. False: all but the group, which the process isn't in.
/// error.NotAsItWas when another of them can't be had (another account's
/// file): `to` is not used then. Its permission bits are the caller's to
/// set, after this (on Linux an access list brings its own).
pub fn carry(gpa: std.mem.Allocator, io: Io, from: Io.File, to: Io.File) anyerror!bool {
    if (!mac and builtin.os.tag != .linux) return true;
    const own = try ids(from);
    const now = try ids(to);
    if (own.uid != now.uid) to.setOwner(io, own.uid, null) catch return error.NotAsItWas;
    const group = if (own.gid == now.gid) true else if (to.setOwner(io, null, own.gid)) true else |_| false;
    const all = try names(gpa, from);
    defer gpa.free(all);
    var it = std.mem.tokenizeScalar(u8, all, 0);
    while (it.next()) |part| {
        const name = try gpa.dupeSentinel(u8, part, 0);
        defer gpa.free(name);
        const value = try get(gpa, from, name) orelse continue;
        defer gpa.free(value);
        if (try get(gpa, to, name)) |has| {
            defer gpa.free(has);
            if (std.mem.eql(u8, has, value)) continue;
        }
        set(to, name, value) catch |e| if (!systems(name)) return e;
    }
    if (mac) {
        try macList(from, to);
        return group;
    }
    if (std.mem.indexOf(u8, all, linux_list) == null) if (try get(gpa, to, linux_list)) |has| {
        gpa.free(has);
        if (linux.errno(linux.fremovexattr(to.handle, linux_list)) != .SUCCESS) return error.NotAsItWas;
    };
    return group;
}

/// The signature of `replace`.
pub const ReplaceFn = *const fn (a: std.mem.Allocator, io: Io, dir: Io.Dir, tmp: []const u8, name: []const u8, aside: []const u8) anyerror!void;

/// On Windows: puts the file `tmp` in the open folder `dir` in the place of
/// its file `name`, which it keeps the ACL, the attributes and the other
/// streams of. The old file is `aside` then, in the same folder, and the
/// caller's to delete.
pub const replace: ?ReplaceFn = if (builtin.os.tag == .windows) windowsReplace else null;

/// ReplaceFileW, with a name for the old file: without one it is gone from
/// the disk when the new one can't be renamed (1176), or has a name nobody
/// knows (1177).
fn windowsReplace(a: std.mem.Allocator, io: Io, dir: Io.Dir, tmp: []const u8, name: []const u8, aside: []const u8) anyerror!void {
    if (builtin.os.tag != .windows) return;
    // (the call takes paths: that of the open folder, as it is now)
    const at = try dir.realPathFileAlloc(io, ".", a);
    const size = std.os.windows.PATH_MAX_WIDE + 8;
    var paths: [3][*:0]const u16 = undefined;
    for ([_][]const u8{ name, tmp, aside }, &paths) |x, *p| p.* = try clone.longPath(try a.alloc(u16, size), try std.fs.path.join(a, &.{ at, x }));
    if (ReplaceFileW(paths[0], paths[1], paths[2], 0, null, null).toBool()) return;
    return replaceError(GetLastError());
}

/// What an error of ReplaceFileW means where the old file has a name to go
/// to (its documentation): it has that name now (1177: error.PlaceEmpty), or
/// both files are under their own (1175, 1176 and all others).
pub fn replaceError(code: u32) anyerror {
    return switch (code) {
        1177 => error.PlaceEmpty,
        5, 32, 33, 1175, 1176 => error.AccessDenied,
        112 => error.NoSpaceLeft,
        2, 3 => error.FileNotFound,
        else => error.NotReplaced,
    };
}

extern "kernel32" fn ReplaceFileW(replaced: [*:0]const u16, replacement: [*:0]const u16, backup: ?[*:0]const u16, flags: u32, exclude: ?*anyopaque, reserved: ?*anyopaque) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

/// The access list of a file on Linux, as an extended attribute.
const linux_list = "system.posix_acl_access";

/// Attributes that macOS itself keeps of a file and lets no program set:
/// which app made it, and which it was opened with.
fn systems(name: []const u8) bool {
    return mac and (std.mem.eql(u8, name, "com.apple.provenance") or std.mem.eql(u8, name, "com.apple.macl"));
}

pub const Ids = struct { uid: posix.uid_t, gid: posix.gid_t };

/// The owner and group of an open file.
pub fn ids(f: Io.File) !Ids {
    switch (builtin.os.tag) {
        .macos => {
            var st: std.c.Stat = undefined;
            if (std.c.fstat(f.handle, &st) != 0) return error.NotAsItWas;
            return .{ .uid = st.uid, .gid = st.gid };
        },
        .linux => {
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(f.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &st)) != .SUCCESS) return error.NotAsItWas;
            return .{ .uid = st.uid, .gid = st.gid };
        },
        else => return error.NotAsItWas,
    }
}

/// The names of an open file's extended attributes, each with a 0 behind
/// it; empty where the file system has none.
fn names(gpa: std.mem.Allocator, f: Io.File) ![]u8 {
    return try sized(gpa, f, null) orelse try gpa.alloc(u8, 0);
}

/// The value of extended attribute `name` of an open file; null: it has
/// none of that name.
pub fn get(gpa: std.mem.Allocator, f: Io.File, name: [:0]const u8) !?[]u8 {
    return sized(gpa, f, name);
}

/// The names (`name` null) or one value, asked for its size first.
fn sized(gpa: std.mem.Allocator, f: Io.File, name: ?[:0]const u8) !?[]u8 {
    // (it can grow between the two)
    for (0..4) |_| {
        var none: [1]u8 = undefined;
        const want = switch (call(f, name, &none, 0)) {
            .n => |n| n,
            .none => return null,
            .failed => return error.NotAsItWas,
        };
        const buf = try gpa.alloc(u8, want);
        errdefer gpa.free(buf);
        if (want == 0) return buf;
        switch (call(f, name, buf.ptr, buf.len)) {
            .n => |n| if (n == want) return buf,
            .none => {
                gpa.free(buf);
                return null;
            },
            .failed => {},
        }
        gpa.free(buf);
    }
    return error.NotAsItWas;
}

const Got = union(enum) { n: usize, none, failed };

fn call(f: Io.File, name: ?[:0]const u8, buf: [*]u8, len: usize) Got {
    const e: posix.E = if (mac) e: {
        const into: ?[*]u8 = if (len == 0) null else buf;
        const n = if (name) |x| fgetxattr(f.handle, x, into, len, 0, 0) else flistxattr(f.handle, into, len, 0);
        if (n >= 0) return .{ .n = @intCast(n) };
        break :e posix.errno(n);
    } else e: {
        const n = if (name) |x| linux.fgetxattr(f.handle, x, buf, len) else linux.flistxattr(f.handle, buf, len);
        const e = linux.errno(n);
        if (e == .SUCCESS) return .{ .n = n };
        break :e e;
    };
    return switch (e) {
        // no attribute of that name (ENOATTR, ENODATA), or none on this
        // file system
        .OPNOTSUPP => .none,
        else => if (@backingInt(e) == if (mac) 93 else 61) .none else .failed,
    };
}

/// Sets extended attribute `name` of an open file.
pub fn set(f: Io.File, name: [:0]const u8, value: []const u8) !void {
    const e = if (mac)
        posix.errno(fsetxattr(f.handle, name, value.ptr, value.len, 0, 0))
    else
        linux.errno(linux.fsetxattr(f.handle, name, value.ptr, value.len, 0));
    return switch (e) {
        .SUCCESS => {},
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        else => error.NotAsItWas,
    };
}

/// The access list on macOS, which is no extended attribute there.
fn macList(from: Io.File, to: Io.File) !void {
    if (!mac) return;
    const had = acl_get_fd_np(from.handle, acl_extended);
    defer if (had) |x| {
        _ = acl_free(x);
    };
    if (had) |x| {
        if (acl_set_fd_np(to.handle, x, acl_extended) != 0) return error.NotAsItWas;
        return;
    }
    // (none, or a file system without them)
    switch (posix.errno(@as(c_int, -1))) {
        .NOENT, .OPNOTSUPP => {},
        else => return error.NotAsItWas,
    }
    try bare(to);
}

/// Takes the access list off an open file, on macOS.
pub fn bare(f: Io.File) !void {
    if (!mac) return;
    const got = acl_get_fd_np(f.handle, acl_extended) orelse return;
    _ = acl_free(got);
    const empty = acl_init(1) orelse return error.OutOfMemory;
    defer _ = acl_free(empty);
    if (acl_set_fd_np(f.handle, empty, acl_extended) != 0) return error.NotAsItWas;
}

/// Whether an open file has an access list.
pub fn hasList(gpa: std.mem.Allocator, f: Io.File) !bool {
    if (mac) {
        const got = acl_get_fd_np(f.handle, acl_extended) orelse return false;
        _ = acl_free(got);
        return true;
    }
    if (builtin.os.tag != .linux) return false;
    gpa.free(try get(gpa, f, linux_list) orelse return false);
    return true;
}

const acl_extended: c_int = 0x100;
extern "c" fn acl_get_fd_np(fd: c_int, kind: c_int) ?*anyopaque;
extern "c" fn acl_set_fd_np(fd: c_int, acl: *anyopaque, kind: c_int) c_int;
extern "c" fn acl_init(count: c_int) ?*anyopaque;
extern "c" fn acl_free(obj: *anyopaque) c_int;
extern "c" fn flistxattr(fd: c_int, names: ?[*]u8, size: usize, options: c_int) isize;
extern "c" fn fgetxattr(fd: c_int, name: [*:0]const u8, value: ?[*]u8, size: usize, position: u32, options: c_int) isize;
extern "c" fn fsetxattr(fd: c_int, name: [*:0]const u8, value: [*]const u8, size: usize, position: u32, options: c_int) c_int;

// ---- tests ----

const t = std.testing;

test "a_new_file_takes_the_attributes_and_the_access_list_of_the_one_it_replaces_and_no_others" {
    if (!mac and builtin.os.tag != .linux) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old", .data = "1" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "2" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bare", .data = "3" });
    var old = try tmp.dir.openFile(t.io, "old", .{});
    defer old.close(t.io);
    var new = try tmp.dir.openFile(t.io, "new", .{ .mode = .read_write });
    defer new.close(t.io);
    var plain = try tmp.dir.openFile(t.io, "bare", .{});
    defer plain.close(t.io);
    // (a file system that keeps none: nothing to carry, and no failure)
    set(old, "user.harness.test", "a value") catch {
        _ = try carry(t.allocator, t.io, old, new);
        return error.SkipZigTest;
    };
    try set(old, "user.harness.empty", "");
    if (mac) {
        const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(dir);
        const r = try std.process.run(t.allocator, t.io, .{ .argv = &.{ "/bin/chmod", "+a", "everyone deny delete", "old" }, .cwd = .{ .path = dir } });
        t.allocator.free(r.stdout);
        t.allocator.free(r.stderr);
        try t.expect(r.term == .exited and r.term.exited == 0);
    }
    _ = try carry(t.allocator, t.io, old, new);
    const one = (try get(t.allocator, new, "user.harness.test")).?;
    defer t.allocator.free(one);
    try t.expectEqualStrings("a value", one);
    const two = (try get(t.allocator, new, "user.harness.empty")).?;
    defer t.allocator.free(two);
    try t.expectEqual(0, two.len);
    if (!mac) return;
    try t.expect(try hasList(t.allocator, new));
    // from one without a list: the one it had goes
    _ = try carry(t.allocator, t.io, plain, new);
    try t.expect(!try hasList(t.allocator, new));
}
