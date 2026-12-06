//! The Linux system calls the screen backends make, with errno mapped to
//! errors (std.os.linux, as in headdesk's sys.zig).
const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;

pub const Error = error{ WouldBlock, Closed, NotFound, Refused, Denied, TooLong, NoMemory, Interrupted, TimedOut, System };

pub fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .PIPE, .CONNRESET => error.Closed,
        .NOENT => error.NotFound,
        .CONNREFUSED => error.Refused,
        .ACCES, .PERM => error.Denied,
        .NAMETOOLONG => error.TooLong,
        .NOMEM => error.NoMemory,
        else => error.System,
    };
}

pub fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn sleepMs(ms: u64) void {
    if (ms == 0) return;
    var none: [0]linux.pollfd = .{};
    _ = linux.poll(&none, 0, @intCast(@min(ms, 60_000)));
}

/// Waits until `fd` is readable or `ms` pass. True when readable (or closed).
pub fn waitReadable(fd: fd_t, ms: u64) bool {
    const end = nowMs() + ms;
    while (true) {
        var p = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const left = end -| nowMs();
        const rc = linux.poll(&p, 1, @intCast(@min(left, 60_000)));
        switch (linux.errno(rc)) {
            .SUCCESS => return rc > 0,
            .INTR => if (left > 0) continue else return false,
            else => return false,
        }
    }
}

pub fn connectUnix(path: []const u8, abstract: bool) Error!fd_t {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    const off: usize = @intFromBool(abstract);
    if (path.len + off >= addr.path.len) return error.TooLong;
    @memcpy(addr.path[off..][0..path.len], path);
    const fd: fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer close(fd);
    const len: linux.socklen_t = if (abstract) @intCast(@offsetOf(linux.sockaddr.un, "path") + off + path.len) else @sizeOf(linux.sockaddr.un);
    _ = try check(linux.connect(fd, @ptrCast(&addr), len));
    return fd;
}

pub fn write(fd: fd_t, bytes: []const u8) Error!usize {
    while (true) {
        return check(linux.write(fd, bytes.ptr, bytes.len)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => |e| return e,
        };
    }
}

pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        done += write(fd, bytes[done..]) catch |err| switch (err) {
            error.WouldBlock => {
                var p = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&p, 1, 1000);
                continue;
            },
            else => |e| return e,
        };
    }
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        return check(linux.read(fd, buf.ptr, buf.len)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => |e| return e,
        };
    }
}

/// Reads exactly buf.len bytes, waiting at most `timeout_ms` for each part.
pub fn readAll(fd: fd_t, buf: []u8, timeout_ms: u64) Error!void {
    var got: usize = 0;
    while (got < buf.len) {
        if (!waitReadable(fd, timeout_ms)) return error.TimedOut;
        const n = try read(fd, buf[got..]);
        if (n == 0) return error.Closed;
        got += n;
    }
}

fn cmsgAlign(n: usize) usize {
    return (n + linux.cmsg_align - 1) & ~@as(usize, linux.cmsg_align - 1);
}

/// Sends all of `bytes` with one file descriptor attached.
pub fn sendWithFd(fd: fd_t, bytes: []const u8, pass: fd_t) Error!void {
    const space = comptime cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(@sizeOf(fd_t));
    var control: [space]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    @memset(&control, 0);
    const hdr: *linux.cmsghdr = @ptrCast(&control);
    hdr.* = .{ .len = cmsgAlign(@sizeOf(linux.cmsghdr)) + @sizeOf(fd_t), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    std.mem.writeInt(fd_t, control[cmsgAlign(@sizeOf(linux.cmsghdr))..][0..@sizeOf(fd_t)], pass, .native);
    var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = space, .flags = 0 };
    const sent = while (true) {
        break check(linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => |e| return e,
        };
    };
    if (sent < bytes.len) try writeAll(fd, bytes[sent..]);
}

/// An anonymous file in memory of `size` bytes, mapped read/write.
pub const Shm = struct {
    fd: fd_t,
    map: []align(std.heap.page_size_min) u8,

    pub fn init(size: usize) Error!Shm {
        const fd: fd_t = @intCast(try check(linux.memfd_create("headsight", linux.MFD.CLOEXEC)));
        errdefer close(fd);
        _ = try check(linux.ftruncate(fd, @intCast(size)));
        const rc = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        _ = try check(rc);
        const p: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
        return .{ .fd = fd, .map = p[0..size] };
    }

    pub fn deinit(s: *Shm) void {
        _ = linux.munmap(s.map.ptr, s.map.len);
        close(s.fd);
    }
};

/// System V shared memory (for MIT-SHM): a private segment of `size` bytes,
/// already marked for removal so it goes away with the last user.
pub const SysvShm = struct {
    id: u32,
    mem: []u8,

    const IPC_PRIVATE = 0;
    const IPC_CREAT = 0o1000;
    const IPC_RMID = 0;

    pub fn init(size: usize) Error!SysvShm {
        const id = try check(linux.syscall3(.shmget, IPC_PRIVATE, size, IPC_CREAT | 0o600));
        const addr = linux.syscall3(.shmat, id, 0, 0);
        _ = check(addr) catch |e| {
            _ = linux.syscall3(.shmctl, id, IPC_RMID, 0);
            return e;
        };
        const p: [*]u8 = @ptrFromInt(addr);
        return .{ .id = @intCast(id), .mem = p[0..size] };
    }

    /// After the X server attached: the segment lives until both detach.
    pub fn markRemoved(s: *SysvShm) void {
        _ = linux.syscall3(.shmctl, s.id, IPC_RMID, 0);
    }

    pub fn deinit(s: *SysvShm) void {
        _ = linux.syscall1(.shmdt, @intFromPtr(s.mem.ptr));
        s.markRemoved();
    }
};

/// The machine's host name (for the X authority file).
pub fn hostname(buf: *[65]u8) []const u8 {
    var uts: linux.utsname = undefined;
    if (linux.errno(linux.uname(&uts)) != .SUCCESS) return "";
    const n = std.mem.indexOfScalar(u8, &uts.nodename, 0) orelse uts.nodename.len;
    const len = @min(n, buf.len);
    @memcpy(buf[0..len], uts.nodename[0..len]);
    return buf[0..len];
}

/// Reads a whole file (up to `max` bytes); null when it can't be read.
pub fn readFile(alloc: std.mem.Allocator, path: [:0]const u8, max: usize) ?[]u8 {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    _ = check(rc) catch return null;
    const fd: fd_t = @intCast(rc);
    defer close(fd);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (list.items.len < max) {
        const n = read(fd, &chunk) catch {
            list.deinit(alloc);
            return null;
        };
        if (n == 0) break;
        list.appendSlice(alloc, chunk[0..n]) catch {
            list.deinit(alloc);
            return null;
        };
    }
    return list.toOwnedSlice(alloc) catch null;
}

pub fn writeFile(path: [:0]const u8, bytes: []const u8) Error!void {
    const fd: fd_t = @intCast(try check(linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600)));
    defer close(fd);
    try writeAll(fd, bytes);
}

pub fn unlink(path: [:0]const u8) void {
    _ = linux.unlink(path.ptr);
}

pub fn getuid() u32 {
    return linux.getuid();
}

/// A private temporary directory (mode 0700) under $TMPDIR or /tmp.
pub fn tempDir(buf: *[256]u8) ?[:0]const u8 {
    const base = getenv("TMPDIR") orelse "/tmp";
    const trimmed = std.mem.trimEnd(u8, base, "/");
    var n: u32 = 0;
    while (n < 100) : (n += 1) {
        var rnd: [6]u8 = undefined;
        _ = linux.getrandom(&rnd, rnd.len, 0);
        const p = std.fmt.bufPrintSentinel(buf, "{s}/headsight-{x}", .{ if (trimmed.len == 0) "/tmp" else trimmed, rnd }, 0) catch return null;
        const rc = linux.mkdir(p.ptr, 0o700);
        if (linux.errno(rc) == .SUCCESS) return p;
        if (linux.errno(rc) != .EXIST) return null;
    }
    return null;
}

pub fn rmdir(path: [:0]const u8) void {
    _ = linux.rmdir(path.ptr);
}
