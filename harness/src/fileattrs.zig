//! What a file has beside its content and its permission bits: its owner
//! and group, its extended attributes and its access list (ACL). A file
//! that undo or restore puts back is a new one, renamed into the old one's
//! place; `carry` gives it what the old one had, on macOS and Linux. On
//! Windows `replace` does both.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const windows = std.os.windows;
const mac = builtin.os.tag == .macos;

/// Since when nothing was done to a file. Its own time says so only of a
/// write: one moved or copied here with its time (`mv`, `cp -p`, `tar`) has
/// an old one. The system's time of the last change does say it, and nobody
/// sets that; but what can't be read is told by its own time alone.
pub fn untouchedSince(st: Io.File.Stat) i128 {
    const shut = if (Io.File.Permissions.has_executable_bit) st.permissions.toMode() & 0o400 == 0 else false;
    return if (shut) st.mtime.nanoseconds else @max(st.mtime.nanoseconds, st.ctime.nanoseconds);
}

/// Whether `now` is the file seen as `seen`, with nothing done to it since.
pub fn same(now: Io.File.Stat, seen: Io.File.Stat) bool {
    return now.kind == seen.kind and now.inode == seen.inode and now.size == seen.size and
        now.mtime.nanoseconds == seen.mtime.nanoseconds and untouchedSince(now) == untouchedSince(seen);
}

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

/// The signature of `begin`.
pub const BeginFn = *const fn (a: std.mem.Allocator, io: Io, dir: Io.Dir, tmp: []const u8, name: []const u8) anyerror!Io.File;

/// On Windows: gives the new file `tmp` in the open folder `dir`, still
/// empty, the access list of the file `name` whose place it is to take, so
/// that nobody reads in it who can't read the old one. What it returns is
/// for `replace` and `drop`: it was opened under the folder's list, so it
/// may do both whatever the old file's forbids.
pub const begin: ?BeginFn = if (builtin.os.tag == .windows) windowsBegin else null;

fn windowsBegin(a: std.mem.Allocator, io: Io, dir: Io.Dir, tmp: []const u8, name: []const u8) anyerror!Io.File {
    if (builtin.os.tag != .windows) return error.NotAsItWas;
    const wtmp = try std.unicode.wtf8ToWtf16LeAlloc(a, tmp);
    const change = win.read | win.write | win.DELETE | win.WRITE_DAC;
    const h = win.openNew(io, dir.handle, wtmp, change | win.WRITE_OWNER) catch |e| if (e == error.FileBusy) return e else try win.openNew(io, dir.handle, wtmp, change);
    const new: Io.File = .{ .handle = h, .flags = .{ .nonblocking = false } };
    errdefer {
        drop(new);
        new.close(io);
    }
    var tries: u6 = 0;
    const old = try win.hold(io, dir.handle, try std.unicode.wtf8ToWtf16LeAlloc(a, name), win.read, &tries);
    defer windows.CloseHandle(old);
    try windowsLists(a, old, h);
    return new;
}

/// Whether the file `name` in the open folder `dir` can be replaced, or
/// deleted (`goes`), as far as the system says so beforehand: not one that
/// is locked, that a program has open so that it can't go (Windows), or
/// that its access list keeps there (macOS, Windows).
pub fn mayGo(a: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, goes: bool) !void {
    switch (builtin.os.tag) {
        .macos => {
            const delete_ok = 1 << 12; // _DELETE_OK of sys/unistd.h
            if (std.c.faccessat(dir.handle, try a.dupeSentinel(u8, name, 0), delete_ok, 0) != 0) return error.AccessDenied;
        },
        .linux => {
            var st: linux.Statx = undefined;
            const rc = linux.statx(dir.handle, try a.dupeSentinel(u8, name, 0), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
            // STATX_ATTR_IMMUTABLE, STATX_ATTR_APPEND (std has both one bit off)
            if (linux.errno(rc) == .SUCCESS and @as(u64, @bitCast(st.attributes)) & (0x10 | 0x20) != 0) return error.AccessDenied;
        },
        .windows => {
            var tries: u6 = 0;
            const h = try win.hold(io, dir.handle, try std.unicode.wtf8ToWtf16LeAlloc(a, name), win.DELETE | win.look, &tries);
            defer windows.CloseHandle(h);
            var has: win.Basic = undefined;
            if (!goes and win.GetFileInformationByHandleEx(h, win.FileBasicInfo, &has, @sizeOf(win.Basic)).toBool() and has.attributes & win.READONLY != 0) return error.AccessDenied;
        },
        else => {},
    }
}

/// Deletes the file `new` that `begin` returned, when it is closed.
pub fn drop(new: Io.File) void {
    if (builtin.os.tag == .windows) win.delete(new.handle) catch {};
}

/// The signature of `replace`.
pub const ReplaceFn = *const fn (a: std.mem.Allocator, io: Io, dir: Io.Dir, new: ?Io.File, tmp: []const u8, name: []const u8, was: Io.File.Stat) anyerror!void;

/// On Windows: puts the file `tmp` in the open folder `dir` (`new`: as
/// `begin` returned it) in the place of its file `name`, seen there as
/// `was`, which it takes the attributes, the time it was made and the other
/// streams of. One rename does it: whatever happens, `name` is the old file
/// or the new one, whole. On an error both are as they were, but for what
/// `tmp` took over.
pub const replace: ?ReplaceFn = if (builtin.os.tag == .windows) windowsReplace else null;

/// (ReplaceFileW does it in two renames, and leaves the place empty and the
/// old file as `name~RFxxxx.TMP` when it is killed between them.)
fn windowsReplace(a: std.mem.Allocator, io: Io, dir: Io.Dir, new: ?Io.File, _: []const u8, name: []const u8, was: Io.File.Stat) anyerror!void {
    if (builtin.os.tag != .windows) return;
    const wide = try std.unicode.wtf8ToWtf16LeAlloc(a, name);
    var how: windows.FILE.INFORMATION_CLASS = .RenameEx;
    var carried = false;
    var tries: u6 = 0;
    while (true) {
        {
            const old = try win.hold(io, dir.handle, wide, win.read, &tries);
            defer windows.CloseHandle(old);
            try win.still(io, old, was);
            if (!carried) try windowsCarry(a, old, new.?.handle);
            carried = true;
            if (how == .RenameEx) switch (try win.rename(io, new.?.handle, dir.handle, wide, how, was)) {
                .done => return,
                .refused => {},
                .unknown => how = .Rename,
            };
        }
        // (a file system without it replaces no file that is open)
        if (how == .Rename) switch (try win.rename(io, new.?.handle, dir.handle, wide, how, was)) {
            .done => return,
            .refused => {},
            .unknown => return error.NotReplaced,
        };
        try win.whenFree(io, dir.handle, wide, win.DELETE | win.look, if (how == .RenameEx) win.all else .{}, &tries);
    }
}

/// The signature of `remove`.
pub const RemoveFn = *const fn (a: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, was: Io.File.Stat) anyerror!void;

/// On Windows: deletes the file `name` in the open folder `dir`, seen there
/// as `was`, but not one that a program has open for writing: what it wrote
/// next would go into a file without a name.
pub const remove: ?RemoveFn = if (builtin.os.tag == .windows) windowsRemove else null;

fn windowsRemove(a: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, was: Io.File.Stat) anyerror!void {
    if (builtin.os.tag != .windows) return;
    const wide = try std.unicode.wtf8ToWtf16LeAlloc(a, name);
    defer a.free(wide);
    var tries: u6 = 0;
    const old = try win.hold(io, dir.handle, wide, win.DELETE | win.look, &tries);
    defer windows.CloseHandle(old);
    try win.still(io, old, was);
    _ = win.moment(.looked);
    try win.delete(old);
}

/// What a file has beside its content on Windows, as far as its file system
/// keeps it, but for what `windowsLists` gives. Not its owner, which only an
/// administrator can give away.
fn windowsCarry(a: std.mem.Allocator, from: windows.HANDLE, to: windows.HANDLE) !void {
    var has: win.Basic = undefined;
    var now: win.Basic = undefined;
    for ([_]*win.Basic{ &has, &now }, [_]windows.HANDLE{ from, to }) |b, h|
        if (!win.GetFileInformationByHandleEx(h, win.FileBasicInfo, b, @sizeOf(win.Basic)).toBool()) return error.NotAsItWas;
    if (has.attributes & win.READONLY != 0) return error.AccessDenied;
    if (has.attributes & ~now.attributes & win.ENCRYPTED != 0) return error.NotAsItWas;
    var keeps: u32 = 0;
    if (!win.GetVolumeInformationByHandleW(from, null, 0, null, null, &keeps, null, 0).toBool()) return error.NotAsItWas;
    if (keeps & win.FILE_NAMED_STREAMS != 0) try windowsStreams(a, from, to);
    // (a matter of room on the disk alone: no failure)
    if ((has.attributes ^ now.attributes) & win.COMPRESSED != 0) {
        const format: u16 = @intFromBool(has.attributes & win.COMPRESSED != 0);
        var ret: u32 = 0;
        _ = win.DeviceIoControl(to, win.FSCTL_SET_COMPRESSION, &format, 2, null, 0, &ret, null);
    }
    // (0: the times that stay as they are)
    const set_to: win.Basic = .{ .created = has.created, .attributes = has.attributes & win.given | win.ARCHIVE };
    if (!win.SetFileInformationByHandle(to, win.FileBasicInfo, &set_to, @sizeOf(win.Basic)).toBool()) return error.NotAsItWas;
}

/// Gives the file `to` the access list and the integrity label of `from`,
/// where the file system has them.
fn windowsLists(a: std.mem.Allocator, from: windows.HANDLE, to: windows.HANDLE) !void {
    var keeps: u32 = 0;
    if (!win.GetVolumeInformationByHandleW(from, null, 0, null, null, &keeps, null, 0).toBool()) return error.NotAsItWas;
    if (keeps & win.FILE_PERSISTENT_ACLS == 0) return;
    try windowsSecurity(a, from, to, win.DACL_SECURITY_INFORMATION);
    // (a label takes a right that not every folder gives. Without a low one,
    // as a command in the sandbox leaves it, the file is like any that
    // harness writes; a higher one is not dropped)
    windowsSecurity(a, from, to, win.LABEL_SECURITY_INFORMATION) catch |e| {
        const label = try win.security(a, from, win.LABEL_SECURITY_INFORMATION);
        if (label[label.len - 1] >= win.SECURITY_MANDATORY_MEDIUM_RID) return e;
    };
}

/// One part of a file's security: its access list, or its integrity label.
fn windowsSecurity(a: std.mem.Allocator, from: windows.HANDLE, to: windows.HANDLE, part: u32) !void {
    const has = try win.security(a, from, part);
    if (std.mem.eql(u32, has, try win.security(a, to, part))) return;
    // As it is written there, inherited entries and all: the system keeps
    // the mark that they are inherited only when it is asked to.
    const control = &std.mem.sliceAsBytes(has)[2..4].*;
    const bits = std.mem.readInt(u16, control, .little);
    if (bits & win.SE_DACL_AUTO_INHERITED != 0) std.mem.writeInt(u16, control, bits | win.SE_DACL_AUTO_INHERIT_REQ, .little);
    if (!win.SetKernelObjectSecurity(to, part, has.ptr).toBool()) return error.NotAsItWas;
}

/// Copies the other streams of a file (where a download came from, say).
fn windowsStreams(a: std.mem.Allocator, from: windows.HANDLE, to: windows.HANDLE) !void {
    var list = try a.alignedAlloc(u8, .@"8", 4096);
    while (!win.GetFileInformationByHandleEx(from, win.FileStreamInfo, list.ptr, @intCast(list.len)).toBool()) switch (GetLastError()) {
        38 => return, // none at all
        122, 234 => list = try a.alignedAlloc(u8, .@"8", list.len * 4),
        else => return error.NotAsItWas,
    };
    const buf = try a.alloc(u8, 64 * 1024);
    var at: usize = 0;
    while (true) {
        const s: *const win.Stream = @ptrCast(@alignCast(list.ptr + at));
        const name = @as([*]const u16, @ptrCast(@alignCast(list.ptr + at + @sizeOf(win.Stream))))[0 .. s.name_length / 2];
        if (!std.mem.startsWith(u16, name, &.{ ':', ':' })) {
            const in = try win.open(from, name, win.read, win.all, .OPEN);
            defer windows.CloseHandle(in);
            const out = try win.open(to, name, win.write, win.all, .OVERWRITE_IF);
            defer windows.CloseHandle(out);
            while (true) {
                var got: u32 = 0;
                if (!win.ReadFile(in, buf.ptr, @intCast(buf.len), &got, null).toBool()) return error.NotAsItWas;
                if (got == 0) break;
                var put: u32 = 0;
                if (!win.WriteFile(out, buf.ptr, got, &put, null).toBool()) return if (GetLastError() == 112) error.NoSpaceLeft else error.NotAsItWas;
                if (put != got) return error.NoSpaceLeft;
            }
        }
        if (s.next == 0) return;
        at += s.next;
    }
}

const win = struct {
    const DELETE: u32 = 0x10000;
    const WRITE_DAC: u32 = 0x40000;
    const WRITE_OWNER: u32 = 0x80000;
    /// FILE_GENERIC_READ and FILE_GENERIC_WRITE
    const read: u32 = 0x120089;
    const write: u32 = 0x120116;
    /// SYNCHRONIZE and FILE_READ_ATTRIBUTES
    const look: u32 = 0x100080;
    /// Lets others do all to a file meanwhile.
    const all: windows.FILE.SHARE = .{ .READ = true, .WRITE = true, .DELETE = true };
    const READONLY: u32 = 0x1;
    const ARCHIVE: u32 = 0x20;
    const COMPRESSED: u32 = 0x800;
    const ENCRYPTED: u32 = 0x4000;
    /// The attributes a program can give a file: hidden, system, archive,
    /// temporary, offline, not indexed, kept on this device or not.
    const given: u32 = 0x2 | 0x4 | 0x20 | 0x100 | 0x1000 | 0x2000 | 0x80000 | 0x100000;
    const FILE_PERSISTENT_ACLS: u32 = 0x8;
    const FILE_NAMED_STREAMS: u32 = 0x40000;
    const DACL_SECURITY_INFORMATION: u32 = 0x4;
    const LABEL_SECURITY_INFORMATION: u32 = 0x10;
    /// (a label's level is the last word of what `security` gives of it)
    const SECURITY_MANDATORY_MEDIUM_RID: u32 = 0x2000;
    const SE_DACL_AUTO_INHERIT_REQ: u16 = 0x100;
    const SE_DACL_AUTO_INHERITED: u16 = 0x400;
    const FSCTL_SET_COMPRESSION: u32 = 0x9C040;
    const FileBasicInfo: c_int = 0;
    const FileStreamInfo: c_int = 7;

    const Basic = extern struct { created: i64 = 0, read: i64 = 0, written: i64 = 0, changed: i64 = 0, attributes: u32 = 0 };
    /// (its name is right behind it)
    const Stream = extern struct { next: u32, name_length: u32, size: i64, room: i64 };

    /// Opens `name` in the open folder `in`, or the stream `name` of the open
    /// file `in`: itself, and nothing that a link leads to.
    fn open(in: windows.HANDLE, name: []const u16, access: u32, share: windows.FILE.SHARE, how: windows.FILE.CREATE_DISPOSITION) !windows.HANDLE {
        var h: windows.HANDLE = undefined;
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        const at: windows.OBJECT.ATTRIBUTES = .{ .RootDirectory = in, .ObjectName = @constCast(&windows.UNICODE_STRING.init(name)) };
        const rc = windows.ntdll.NtCreateFile(&h, @bitCast(access), &at, &iosb, null, .{ .NORMAL = true }, share, how, .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true }, null, 0);
        return if (rc == .SUCCESS) h else failed(rc);
    }

    /// Opens the file `name` so that nobody writes in it from here on: a
    /// program that has it open for writing is a sharing violation
    /// (`whenFree`), one that wants to is refused.
    fn hold(io: Io, dir: windows.HANDLE, name: []const u16, access: u32, tries: *u6) !windows.HANDLE {
        const share: windows.FILE.SHARE = .{ .READ = true, .DELETE = true };
        while (true) return open(dir, name, access, share, .OPEN) catch |e| switch (e) {
            error.FileNotFound, error.IsDir => error.ChangedMeanwhile,
            error.FileBusy => {
                try whenFree(io, dir, name, access, share, tries);
                continue;
            },
            else => e,
        };
    }

    /// After a refusal: waits until the file `name` can be opened with
    /// `access`, and then `settle` ms more. A virus scanner, the indexer or a
    /// sync program may have it open just now: it is tried `max_tries` times,
    /// with 63 ms between them in all. But who closed it may also be an
    /// editor that saves next, over the file or into it, and waits end at the
    /// same tick of the clock for all: what harness does then must not come
    /// in the same breath. It has nothing open here that is in the way of it.
    fn whenFree(io: Io, dir: windows.HANDLE, name: []const u16, access: u32, share: windows.FILE.SHARE, tries: *u6) !void {
        while (tries.* < max_tries) {
            sleep(io, @as(i64, 1) << tries.*);
            tries.* += 1;
            if (open(dir, name, access, share, .OPEN)) |h| windows.CloseHandle(h) else |e| {
                // (what else stands there now is for the next look)
                if (e == error.FileBusy or e == error.AccessDenied) continue;
            }
            return sleep(io, settle);
        }
        return error.FileBusy;
    }

    /// Opens the new file `name`, which is not in its place yet. A scanner that
    /// opens each file as it appears may have it just now: it is tried for as
    /// long as an old one is. (Nobody saves in it, so nothing is waited for
    /// once it is free.)
    fn openNew(io: Io, dir: windows.HANDLE, name: []const u16, access: u32) !windows.HANDLE {
        var tries: u6 = 0;
        while (true) : (tries += 1) return open(dir, name, access, all, .OPEN) catch |e| {
            if (e != error.FileBusy or tries == max_tries) return e;
            sleep(io, @as(i64, 1) << tries);
            continue;
        };
    }

    const max_tries = 6;
    /// Two ticks of the clock that ends the waits (15.6 ms).
    const settle = 32;

    fn sleep(io: Io, ms: i64) void {
        if (moment(.waits)) return;
        Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
    }

    /// For the tests: what another program does while harness waits, when
    /// all but the name is the new file's, and right after the last look.
    /// (With it no time passes.)
    const Moment = enum { waits, carried, looked };
    var meanwhile: if (builtin.is_test) ?*const fn (Moment) void else void = if (builtin.is_test) null else {};

    inline fn moment(which: Moment) bool {
        if (builtin.is_test) if (meanwhile) |does| {
            does(which);
            return true;
        };
        return false;
    }

    /// Whether the open file `f` is still the one seen as `was`.
    fn still(io: Io, f: windows.HANDLE, was: Io.File.Stat) !void {
        const st = (Io.File{ .handle = f, .flags = .{ .nonblocking = false } }).stat(io) catch return error.ChangedMeanwhile;
        if (!same(st, was)) return error.ChangedMeanwhile;
    }

    /// Whether the name `name` in the open folder `dir` is still that file's.
    fn stillNamed(io: Io, dir: windows.HANDLE, name: []const u16, was: Io.File.Stat) !void {
        const f = open(dir, name, look, all, .OPEN) catch |e| return if (e == error.FileNotFound or e == error.IsDir) error.ChangedMeanwhile else e;
        defer windows.CloseHandle(f);
        try still(io, f, was);
    }

    /// What became of a rename; `unknown`: this file system has no such one.
    const Went = enum { done, refused, unknown };

    /// Renames the open file `f` to `name` in the open folder `dir`, over
    /// the file there, seen as `was`.
    fn rename(io: Io, f: windows.HANDLE, dir: windows.HANDLE, name: []const u16, class: windows.FILE.INFORMATION_CLASS, was: Io.File.Stat) !Went {
        var to: windows.FILE.RENAME_INFORMATION = .init(.{ .Flags = .{ .REPLACE_IF_EXISTS = true, .POSIX_SEMANTICS = class == .RenameEx }, .RootDirectory = dir, .FileName = name });
        const buf = to.toBuffer();
        _ = moment(.carried);
        // (whoever holds the old file keeps it from being written, not its
        // name: an editor may have moved a new one there by now)
        try stillNamed(io, dir, name, was);
        _ = moment(.looked);
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        const rc = windows.ntdll.NtSetInformationFile(f, &iosb, buf.ptr, @intCast(buf.len), class);
        switch (rc) {
            .SUCCESS => return .done,
            .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED, .INVALID_DEVICE_REQUEST => return .unknown,
            .ACCESS_DENIED, .SHARING_VIOLATION => return .refused,
            else => {
                // (two renames to one name at once, say)
                try stillNamed(io, dir, name, was);
                return failed(rc);
            },
        }
    }

    /// Deletes the open file `f`, as `Io.Dir.deleteFile` does it: its name
    /// goes at once, a read-only one's too, or else, where the file system
    /// can't, when all have closed it.
    fn delete(f: windows.HANDLE) !void {
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var now: windows.FILE.DISPOSITION.INFORMATION.EX = .{ .Flags = .{ .DELETE = true, .POSIX_SEMANTICS = true, .IGNORE_READONLY_ATTRIBUTE = true } };
        var rc = windows.ntdll.NtSetInformationFile(f, &iosb, &now, @sizeOf(@TypeOf(now)), .DispositionEx);
        if (rc == .INVALID_PARAMETER or rc == .INVALID_INFO_CLASS or rc == .NOT_SUPPORTED) {
            var later: windows.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
            rc = windows.ntdll.NtSetInformationFile(f, &iosb, &later, @sizeOf(@TypeOf(later)), .Disposition);
        }
        if (rc != .SUCCESS) return failed(rc);
    }

    fn failed(rc: windows.NTSTATUS) anyerror {
        return switch (rc) {
            .SHARING_VIOLATION => error.FileBusy,
            .ACCESS_DENIED, .FILE_LOCK_CONFLICT, .CANNOT_DELETE, .DELETE_PENDING, .USER_MAPPED_FILE => error.AccessDenied,
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
            .FILE_IS_A_DIRECTORY => error.IsDir,
            .DISK_FULL => error.NoSpaceLeft,
            .QUOTA_EXCEEDED => error.DiskQuota,
            .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
            else => error.NotReplaced,
        };
    }

    /// (as words, since a security descriptor begins at one)
    fn security(a: std.mem.Allocator, f: windows.HANDLE, part: u32) ![]u32 {
        var need: u32 = 0;
        _ = GetKernelObjectSecurity(f, part, null, 0, &need);
        const out = try a.alloc(u32, (need + 3) / 4);
        if (need < 20 or !GetKernelObjectSecurity(f, part, out.ptr, need, &need).toBool()) return error.NotAsItWas;
        return out;
    }

    extern "kernel32" fn GetFileInformationByHandleEx(f: windows.HANDLE, class: c_int, info: *anyopaque, size: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetFileInformationByHandle(f: windows.HANDLE, class: c_int, info: *const anyopaque, size: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetVolumeInformationByHandleW(f: windows.HANDLE, name: ?[*]u16, name_size: u32, serial: ?*u32, max_component: ?*u32, flags: *u32, fs_name: ?[*]u16, fs_name_size: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn DeviceIoControl(f: windows.HANDLE, code: u32, in: ?*const anyopaque, in_size: u32, out: ?*anyopaque, out_size: u32, ret: *u32, overlapped: ?*anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ReadFile(f: windows.HANDLE, buf: [*]u8, size: u32, got: *u32, overlapped: ?*anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn WriteFile(f: windows.HANDLE, buf: [*]const u8, size: u32, put: *u32, overlapped: ?*anyopaque) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn GetKernelObjectSecurity(f: windows.HANDLE, part: u32, sd: ?*anyopaque, size: u32, need: *u32) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn SetKernelObjectSecurity(f: windows.HANDLE, part: u32, sd: *anyopaque) callconv(.winapi) windows.BOOL;
};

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

/// Puts `new` in the place of `x`, as the store does it on Windows.
fn putIn(a: std.mem.Allocator, dir: Io.Dir, was: Io.File.Stat) !void {
    const new = try begin.?(a, t.io, dir, "new", "x");
    defer new.close(t.io);
    try replace.?(a, t.io, dir, new, "new", "x", was);
}

/// Looks for the file `x` again and again, as a kill in the middle would
/// find it.
const Looker = struct {
    dir: Io.Dir,
    stop: std.atomic.Value(bool) = .init(false),
    looks: std.atomic.Value(usize) = .init(0),
    gone: usize = 0,

    fn run(l: *Looker) void {
        while (!l.stop.load(.acquire)) {
            _ = l.dir.statFile(t.io, "x", .{}) catch |e| if (e == error.FileNotFound) {
                l.gone += 1;
            };
            _ = l.looks.fetchAdd(1, .release);
        }
    }
};

test "the_place_of_a_file_that_is_put_back_is_never_empty_on_windows" {
    if (replace == null) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "0" });
    var looker: Looker = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, Looker.run, .{&looker});
    {
        defer thread.join();
        defer looker.stop.store(true, .release);
        while (looker.looks.load(.acquire) == 0) std.Thread.yield() catch {};
        for (0..300) |_| {
            try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "1" });
            try putIn(arena.allocator(), tmp.dir, try tmp.dir.statFile(t.io, "x", .{}));
        }
    }
    try t.expectEqual(0, looker.gone);
}

test "a_file_that_changed_since_it_was_seen_is_neither_replaced_nor_removed_on_windows" {
    if (replace == null) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "seen" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "new" });
    const was = try tmp.dir.statFile(t.io, "x", .{});
    try Io.sleep(t.io, .fromMilliseconds(50), .awake);
    {
        // as long as it was, and with the time of its last change set back
        var f = try tmp.dir.openFile(t.io, "x", .{ .mode = .read_write });
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "typed"[0..4], 0);
        try f.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = was.mtime } });
    }
    const is = try tmp.dir.statFile(t.io, "x", .{});
    try t.expectEqual(was.mtime.nanoseconds, is.mtime.nanoseconds);
    try t.expectError(error.ChangedMeanwhile, putIn(a, tmp.dir, was));
    try t.expectError(error.ChangedMeanwhile, remove.?(a, t.io, tmp.dir, "x", was));
    try t.expectEqualStrings("type", try tmp.dir.readFileAlloc(t.io, "x", a, .unlimited));
    try remove.?(a, t.io, tmp.dir, "x", is);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "x", .{}));
}

test "a_new_file_that_a_scanner_reads_for_a_moment_takes_its_place_on_windows" {
    if (replace == null) return;
    const Scanner = struct {
        // (it lets nobody delete the file meanwhile, nor rename it)
        fn run(dir: Io.Dir, has: *std.atomic.Value(bool)) void {
            const f = win.open(dir.handle, std.unicode.utf8ToUtf16LeStringLiteral("new"), win.read, .{ .READ = true, .WRITE = true }, .OPEN);
            has.store(true, .release);
            Io.sleep(t.io, .fromMilliseconds(15), .awake) catch {};
            windows.CloseHandle(f catch return);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "old" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "new" });
    var has: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Scanner.run, .{ tmp.dir, &has });
    defer thread.join();
    while (!has.load(.acquire)) {}
    try putIn(a, tmp.dir, try tmp.dir.statFile(t.io, "x", .{}));
    try t.expectEqualStrings("new", try tmp.dir.readFileAlloc(t.io, "x", a, .unlimited));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "new", .{}));
}

/// Reads the file `x` for a while so that nobody can delete it (a viewer, a
/// copy). Right after that the owner's editor saves: beside it, and moved
/// over it.
const Saver = struct {
    dir: Io.Dir,
    ms: i64,
    reads: std.atomic.Value(bool) = .init(false),
    saved: bool = false,

    fn run(s: *Saver) void {
        const f = win.open(s.dir.handle, &.{'x'}, win.read, .{ .READ = true, .WRITE = true }, .OPEN);
        s.reads.store(true, .release);
        Io.sleep(t.io, .fromMilliseconds(s.ms), .awake) catch {};
        windows.CloseHandle(f catch return);
        s.dir.rename("saving", s.dir, "x", t.io) catch return;
        s.saved = true;
    }
};

test "what_an_editor_saves_while_the_rename_is_tried_again_is_not_replaced_on_windows" {
    if (replace == null) return;
    var lost: usize = 0;
    var saved: usize = 0;
    var says: [40][]const u8 = undefined;
    for (&says, 0..) |*said, n| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "the run's" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "as it was before" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "saving", .data = "saved just now" });
        const was = try tmp.dir.statFile(t.io, "x", .{});
        var saver: Saver = .{ .dir = tmp.dir, .ms = @intCast(n + 1) };
        const thread = try std.Thread.spawn(.{}, Saver.run, .{&saver});
        while (!saver.reads.load(.acquire)) {}
        const got = putIn(arena.allocator(), tmp.dir, was);
        thread.join();
        said.* = if (got) |_| "put back" else |e| @errorName(e);
        if (!saver.saved) continue;
        saved += 1;
        if (!std.mem.eql(u8, "saved just now", try tmp.dir.readFileAlloc(t.io, "x", arena.allocator(), .unlimited))) lost += 1;
    }
    // The first try has no wait before it: a save that falls between its look
    // and its rename is lost, by chance and rarely. Two of 40 are no chance:
    // then harness's tries and the saves come at the same moment again.
    var fine = saved > 0 and lost <= 1;
    for (says) |x| {
        const known = for ([_][]const u8{ "put back", "ChangedMeanwhile", "FileBusy", "AccessDenied" }) |k| {
            if (std.mem.eql(u8, x, k)) break true;
        } else false;
        fine = fine and known;
    }
    if (fine) return;
    std.debug.print("\n{d} of 40 saved, {d} of them lost; the calls, for 1 to 40 ms:\n", .{ saved, lost });
    for (says) |x| std.debug.print(" {s}", .{x});
    std.debug.print("\n", .{});
    return error.TestUnexpectedResult;
}

/// Another program that has the file `x` open, played at the moments that
/// `win.meanwhile` tells of: so in one thread, and the same every time.
const Other = struct {
    /// That it closes the file at (0: the first wait), and what it does
    /// then: at once, or at the next moment, whichever that is.
    at: usize,
    does: enum { nothing, moves_one_there, writes_in_it, opens_it_again } = .nothing,
    at_once: bool = false,
    access: u32,
    share: windows.FILE.SHARE,

    has: ?windows.HANDLE = null,
    waits: usize = 0,
    done: bool = false,
    failed: ?anyerror = null,

    var dir: Io.Dir = undefined;
    var now: Other = undefined;

    fn moment(which: win.Moment) void {
        const o = &now;
        if (which == .waits) o.waits += 1;
        if (o.has) |h| {
            if (which != .waits or o.waits <= o.at) return;
            windows.CloseHandle(h);
            o.has = null;
            if (!o.at_once) return;
        }
        if (o.done or which == .carried) return;
        o.done = o.does != .opens_it_again;
        o.then() catch |e| {
            o.failed = e;
        };
    }

    fn then(o: *Other) !void {
        switch (o.does) {
            .nothing => {},
            .moves_one_there => try dir.rename("saving", dir, "x", t.io),
            .writes_in_it => {
                var f = try dir.openFile(t.io, "x", .{ .mode = .read_write });
                defer f.close(t.io);
                try f.writePositionalAll(t.io, "saved just now", 0);
            },
            .opens_it_again => o.has = try win.open(dir.handle, &.{'x'}, o.access, o.share, .OPEN),
        }
    }

    const Ended = struct { got: anyerror!void, is: []const u8 };

    /// Puts `new` in the place of `x`, or deletes `x` (`goes`), with that
    /// program there. `is`: what `x` holds then.
    fn play(a: std.mem.Allocator, in: Io.Dir, o: Other, goes: bool) !Ended {
        dir = in;
        for ([_][]const u8{ "x", "new", "saving" }, [_][]const u8{ "the run's", "as before", "saved just now" }) |name, data| try in.writeFile(t.io, .{ .sub_path = name, .data = data });
        const was = try in.statFile(t.io, "x", .{});
        now = o;
        now.has = try win.open(in.handle, &.{'x'}, o.access, o.share, .OPEN);
        win.meanwhile = moment;
        const got = if (goes) remove.?(a, t.io, in, "x", was) else putIn(a, in, was);
        win.meanwhile = null;
        if (now.has) |h| windows.CloseHandle(h);
        now.has = null;
        return .{ .got = got, .is = in.readFileAlloc(t.io, "x", a, .unlimited) catch |e| @errorName(e) };
    }

    /// (each way to have it open that a rename or a deletion is refused for)
    const ways = [_]struct { u32, windows.FILE.SHARE }{
        .{ win.read | win.write, win.all },
        .{ win.read, .{ .READ = true, .WRITE = true } },
    };
};

test "what_is_saved_right_after_the_file_came_free_is_there_every_time_on_windows" {
    if (replace == null) return;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var bad: usize = 0;
    all: for ([_]bool{ false, true }) |goes| for (Other.ways) |way| for (0..win.max_tries) |at| for ([_]bool{ true, false }) |at_once| for ([_]@FieldType(Other, "does"){ .moves_one_there, .writes_in_it }) |does| {
        const e = try Other.play(a, tmp.dir, .{ .at = at, .does = does, .at_once = at_once, .access = way[0], .share = way[1] }, goes);
        const said = if (e.got) |_| "done" else |x| @errorName(x);
        if (Other.now.done and Other.now.failed == null and std.mem.eql(u8, e.is, "saved just now") and std.mem.eql(u8, said, "ChangedMeanwhile")) continue;
        bad += 1;
        // (one that is refused tries for seconds)
        if (bad > 4) break :all;
        std.debug.print("\ncase: {s}, open to {s}, closed at wait {d}, {t} {s}: the call says {s}, x is '{s}', the save {s}\n", .{ if (goes) "deleted" else "replaced", if (way[0] == win.read) "read" else "write", at + 1, does, if (at_once) "at once" else "at the next moment", said, e.is, if (Other.now.failed) |x| @errorName(x) else if (Other.now.done) "went" else "never came" });
    };
    try t.expectEqual(0, bad);
}

test "what_is_saved_while_the_new_file_gets_its_attributes_is_not_replaced_on_windows" {
    if (replace == null) return;
    const Editor = struct {
        var dir: Io.Dir = undefined;
        var save: anyerror!void = error.NotYet;
        fn moment(which: win.Moment) void {
            if (which != .carried) return;
            // (without the newer rename it can't while the old file is held)
            if (save) |_| {} else |_| save = dir.rename("saving", dir, "x", t.io);
        }
    };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "x", "new", "saving" }, [_][]const u8{ "the run's", "as before", "saved just now" }) |name, data| try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
    const was = try tmp.dir.statFile(t.io, "x", .{});
    Editor.dir = tmp.dir;
    Editor.save = error.NotYet;
    win.meanwhile = Editor.moment;
    const got = putIn(arena.allocator(), tmp.dir, was);
    win.meanwhile = null;
    try Editor.save;
    try t.expectError(error.ChangedMeanwhile, got);
    try t.expectEqualStrings("saved just now", try tmp.dir.readFileAlloc(t.io, "x", arena.allocator(), .unlimited));
}

test "a_file_that_a_scanner_has_open_for_a_moment_is_replaced_and_removed_on_windows" {
    if (replace == null) return;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |goes| for (Other.ways) |way| {
        for (0..win.max_tries) |at| {
            const e = try Other.play(a, tmp.dir, .{ .at = at, .access = way[0], .share = way[1] }, goes);
            try t.expectEqual({}, e.got);
            try t.expectEqualStrings(if (goes) "FileNotFound" else "as before", e.is);
            // (one more, for who closed it)
            try t.expectEqual(at + 2, Other.now.waits);
        }
        // one that keeps it, and one that opens it again and again: the
        // file stays, and the waits come to an end
        for ([_]Other{
            .{ .at = 99, .access = way[0], .share = way[1] },
            .{ .at = 0, .does = .opens_it_again, .access = way[0], .share = way[1] },
        }, [_]usize{ win.max_tries, 2 * win.max_tries }) |o, most| {
            const e = try Other.play(a, tmp.dir, o, goes);
            try t.expectError(error.FileBusy, e.got);
            try t.expectEqualStrings("the run's", e.is);
            try t.expect(Other.now.waits <= most);
        }
    };
}
