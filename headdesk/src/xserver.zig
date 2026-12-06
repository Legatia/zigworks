//! Xwayland for one desktop, started on request (`start --x11`, `exec
//! --x11`): rootless, pictures in shared memory, headdesk's window manager
//! on its `-wm` socket, its Wayland connection a socket pair headdesk made.
//! It says its display number on a pipe (`-displayfd`) when it is ready.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const x11 = @import("x11.zig");
const server = @import("server.zig");
const Xwm = @import("xwm.zig").Xwm;

pub const State = enum { starting, ready, failed };

/// How long Xwayland may take to say its display number.
pub const start_timeout_ms = 10_000;

pub const XServer = struct {
    gpa: std.mem.Allocator,
    state: State = .starting,
    why: []const u8 = "",
    pid: sys.pid_t = 0,
    display: u32 = 0,
    /// Xwayland has said its display number; ready once the window
    /// manager is too.
    display_said: bool = false,
    /// The desktop has acted on `state` being ready or failed.
    settled: bool = false,
    /// Where Xwayland writes its display number, until it has.
    display_fd: sys.fd_t = -1,
    said: [16]u8 = undefined,
    said_len: usize = 0,
    wm: Xwm,
    auth_path: [:0]u8,
    started_ms: u64,

    /// What the desktop starts: the program, its environment, and the
    /// descriptors it gets as 3, 4 and 5.
    pub const Launch = struct {
        x: *XServer,
        argv: []const []const u8,
        env: []?[*:0]const u8,
        child_fds: [3]sys.fd_t,
    };

    /// Makes the cookie, the sockets and the pipe, and the window manager
    /// on the server's side. `env` is the desktop's environment for apps
    /// (null at the end).
    pub fn prepare(gpa: std.mem.Allocator, srv: *server.Server, rt_dir: []const u8, env: []const ?[*:0]const u8) !Launch {
        var cookie: [16]u8 = undefined;
        if (linux.errno(linux.getrandom(&cookie, cookie.len, 0)) != .SUCCESS) return error.NoRandom;
        const auth_path = try std.fmt.allocPrintSentinel(gpa, "{s}/xauth", .{rt_dir}, 0);
        var file_buf: [64]u8 = undefined;
        try writePrivate(auth_path, x11.authFile(&file_buf, cookie));

        const wl = try pair();
        errdefer closeBoth(wl);
        const wm = try pair();
        errdefer closeBoth(wm);
        const said = try sys.pipe();
        errdefer closeBoth(said);
        try nonBlocking(wl[0]);
        try nonBlocking(wm[0]);
        try nonBlocking(said[0]);

        const c = try srv.addClient(wl[0]);
        c.xwayland = true;
        const x = try gpa.create(XServer);
        x.* = .{ .gpa = gpa, .wm = Xwm.init(gpa, srv, wm[0], cookie), .auth_path = auth_path, .display_fd = said[0], .started_ms = sys.nowMs() };
        srv.wm = x.wm.hooks();

        var list: std.ArrayList(?[*:0]const u8) = .empty;
        for (env) |e| {
            const entry = e orelse break;
            const s = std.mem.span(entry);
            if (std.mem.startsWith(u8, s, "DISPLAY=") or std.mem.startsWith(u8, s, "XAUTHORITY=") or std.mem.startsWith(u8, s, "WAYLAND_SOCKET=")) continue;
            try list.append(gpa, entry);
        }
        try list.append(gpa, "WAYLAND_SOCKET=3");
        try list.append(gpa, null);
        const argv = try gpa.dupe([]const u8, &.{ "Xwayland", "-rootless", "-shm", "-wm", "4", "-displayfd", "5", "-auth", auth_path, "-nolisten", "tcp", "-nolisten", "local", "-noreset" });
        return .{ .x = x, .argv = argv, .env = list.items, .child_fds = .{ wl[1], wm[1], said[1] } };
    }

    /// The pipe had something: the display number once its line is whole.
    pub fn readDisplay(x: *XServer) void {
        if (x.display_fd < 0) return;
        const n = sys.read(x.display_fd, x.said[x.said_len..]) catch |err| switch (err) {
            error.WouldBlock => return,
            else => 0,
        };
        if (n == 0) {
            x.closeDisplayFd();
            if (!x.display_said) x.fail("Xwayland ended before it said its display number; see `headdesk output`");
            return;
        }
        x.said_len += n;
        const line = x.said[0..x.said_len];
        const end = std.mem.findScalar(u8, line, '\n') orelse {
            if (x.said_len == x.said.len) x.fail("Xwayland said something that is not a display number");
            return;
        };
        x.display = std.fmt.parseInt(u32, line[0..end], 10) catch return x.fail("Xwayland said something that is not a display number");
        x.display_said = true;
        x.closeDisplayFd();
    }

    /// Ready when Xwayland has said its display and the window manager
    /// has taken over, so that no app maps a window before it.
    pub fn check(x: *XServer) void {
        if (x.state != .starting) return;
        if (x.wm.dead) return x.fail("the window manager could not connect to Xwayland");
        if (!x.display_said or !x.wm.ready) return;
        x.state = .ready;
        x.wm.srv.note("x11 ready on display :{d}", .{x.display});
    }

    /// Gives up on X: what failed is in `why`.
    pub fn fail(x: *XServer, why: []const u8) void {
        if (x.state == .failed) return;
        x.state = .failed;
        x.why = why;
        x.closeDisplayFd();
        x.wm.srv.note("x11 failed: {s}", .{why});
        x.wm.srv.wm = null;
        if (!x.wm.dead) x.wm.die("Xwayland is gone");
    }

    fn closeDisplayFd(x: *XServer) void {
        if (x.display_fd >= 0) sys.close(x.display_fd);
        x.display_fd = -1;
    }

    pub fn deinit(x: *XServer) void {
        x.closeDisplayFd();
        x.wm.srv.wm = null;
        x.wm.deinit();
        sys.unlink(x.auth_path);
    }
};

fn pair() ![2]sys.fd_t {
    var fds: [2]sys.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.System;
    return fds;
}

fn closeBoth(fds: [2]sys.fd_t) void {
    sys.close(fds[0]);
    sys.close(fds[1]);
}

fn nonBlocking(fd: sys.fd_t) !void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.System;
    if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))))) != .SUCCESS) return error.System;
}

/// Writes a file only its owner can read.
fn writePrivate(path: [:0]const u8, bytes: []const u8) !void {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.CantWrite;
    const fd: sys.fd_t = @intCast(rc);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

/// In a new process, before it becomes the program: puts `fds` at 3, 4,
/// 5 ... (without close-on-exec), whatever numbers they have now.
pub fn placeFds(fds: []const sys.fd_t) void {
    var high: [8]sys.fd_t = undefined;
    for (fds, 0..) |fd, i| {
        const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 100);
        high[i] = if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    }
    for (fds, 0..) |_, i| {
        if (high[i] < 0) continue;
        _ = linux.dup2(high[i], @intCast(3 + i));
        sys.close(high[i]);
    }
}
