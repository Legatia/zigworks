//! Windows: a sandbox's way to its door. An AppContainer with no
//! capabilities reaches no listener of this machine outside itself, but it
//! opens a named pipe whose access list names its SID, and it reaches a
//! loopback listener of its own. So the door (netproxy.zig) listens on
//! 127.0.0.1 as on macOS, a pipe outside the box leads to it (`Server`),
//! and `harness net-relay` inside the box listens on a free port of
//! 127.0.0.1 and passes each connection to the pipe (`relay`).
//!
//! A pipe has no end of sending apart from its close: when either side
//! has sent all it had, what is on its way is delivered and the
//! connection ends both ways.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sock = @import("sock.zig");

const is_windows = builtin.os.tag == .windows;
const windows = std.os.windows;
const HANDLE = windows.HANDLE;

/// A new pipe name no other program can guess.
pub fn newName(io: Io, buf: *[64]u8) []const u8 {
    var rnd: [16]u8 = undefined;
    io.random(&rnd);
    return std.fmt.bufPrint(buf, "\\\\.\\pipe\\harness-door-{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch unreachable;
}

/// The pipe `name`, open to the AppContainer `sid` (its SID as text) and
/// to nobody else but its owner and the system: each connection is passed
/// to 127.0.0.1:`port` of this machine.
pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    name16: [:0]u16,
    sd: ?*anyopaque,
    port: u16,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    mutex: Io.Mutex = .init,
    live: std.ArrayList(Live) = .empty,
    /// The instance waiting for the next connection.
    waiting: HANDLE,

    const Live = struct { pipe: HANDLE, s: sock.Handle };

    pub fn open(gpa: std.mem.Allocator, io: Io, name: []const u8, sid: []const u8, port: u16) !*Server {
        if (!is_windows) return error.Unsupported;
        const name16 = try std.unicode.utf8ToUtf16LeAllocZ(gpa, name);
        errdefer gpa.free(name16);
        var sddl_buf: [300]u8 = undefined;
        const sddl = try std.fmt.bufPrint(&sddl_buf, "D:P(A;;GA;;;OW)(A;;GA;;;SY)(A;;GRGW;;;{s})", .{sid});
        var sddl16: [300:0]u16 = undefined;
        const n = try std.unicode.utf8ToUtf16Le(&sddl16, sddl);
        sddl16[n] = 0;
        var sd: ?*anyopaque = null;
        if (!win.ConvertStringSecurityDescriptorToSecurityDescriptorW(&sddl16, 1, &sd, null).toBool()) return error.BadSid;
        errdefer _ = win.LocalFree(sd);
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .name16 = name16, .sd = sd, .port = port, .waiting = undefined };
        // the first of its name: one that is there already is not ours
        s.waiting = s.instance(true) orelse return error.PipeNotMade;
        errdefer windows.CloseHandle(s.waiting);
        s.thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        return s;
    }

    pub fn close(s: *Server) void {
        if (!is_windows) return;
        s.stopping.store(true, .release);
        if (s.thread) |th| th.join();
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            for (s.live.items) |l| {
                sock.shutdown(l.s);
                _ = win.CancelIoEx(l.pipe, null);
            }
        }
        while (s.active.load(.acquire) > 0) s.io.sleep(.fromMilliseconds(5), .awake) catch {};
        s.live.deinit(s.gpa);
        _ = win.LocalFree(s.sd);
        s.gpa.free(s.name16);
        s.gpa.destroy(s);
    }

    fn instance(s: *Server, first: bool) ?HANDLE {
        var sa: win.SECURITY_ATTRIBUTES = .{ .descriptor = s.sd };
        const open_mode: u32 = win.PIPE_ACCESS_DUPLEX | win.FILE_FLAG_OVERLAPPED | (if (first) win.FILE_FLAG_FIRST_PIPE_INSTANCE else 0);
        const h = win.CreateNamedPipeW(s.name16, open_mode, win.PIPE_REJECT_REMOTE_CLIENTS, 255, 64 << 10, 64 << 10, 0, &sa);
        return if (h == windows.INVALID_HANDLE_VALUE) null else h;
    }

    fn acceptLoop(s: *Server) void {
        const ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return;
        defer windows.CloseHandle(ev);
        defer windows.CloseHandle(s.waiting);
        while (!s.stopping.load(.acquire)) {
            var ov: win.OVERLAPPED = .{ .event = ev };
            _ = win.ResetEvent(ev);
            var connected = win.ConnectNamedPipe(s.waiting, &ov).toBool();
            if (!connected) switch (win.GetLastError()) {
                win.ERROR_PIPE_CONNECTED => connected = true,
                win.ERROR_IO_PENDING => {
                    while (!s.stopping.load(.acquire)) {
                        if (win.WaitForSingleObject(ev, 200) != 0) continue;
                        var got: u32 = 0;
                        connected = win.GetOverlappedResult(s.waiting, &ov, &got, .FALSE).toBool();
                        break;
                    }
                    if (!connected) _ = win.CancelIoEx(s.waiting, &ov);
                },
                else => {},
            };
            if (s.stopping.load(.acquire)) return;
            const pipe = s.waiting;
            // the next one waits before this one is served
            s.waiting = s.instance(false) orelse {
                s.waiting = pipe;
                _ = win.DisconnectNamedPipe(pipe);
                s.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (!connected) {
                windows.CloseHandle(pipe);
                continue;
            }
            _ = s.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ s, pipe }) catch {
                _ = s.active.fetchSub(1, .acq_rel);
                windows.CloseHandle(pipe);
                continue;
            };
            th.detach();
        }
    }

    fn serve(s: *Server, pipe: HANDLE) void {
        defer _ = s.active.fetchSub(1, .acq_rel);
        defer windows.CloseHandle(pipe);
        const h = sock.connectUnless(s.io, "127.0.0.1", s.port, 3000, &s.stopping) catch return;
        defer sock.closeHandle(h);
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.stopping.load(.acquire)) return;
            s.live.append(s.gpa, .{ .pipe = pipe, .s = h }) catch return;
        }
        bridge(pipe, h, &s.stopping);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.live.items, 0..) |l, i| if (l.pipe == pipe) {
            _ = s.live.swapRemove(i);
            break;
        };
    }
};

/// Inside the box: each connection to `l` is passed to the pipe `name`.
/// Does not return while `l` is open.
pub fn relay(gpa: std.mem.Allocator, l: sock.Listener, name: []const u8) void {
    if (!is_windows) return;
    const name16 = std.unicode.utf8ToUtf16LeAllocZ(gpa, name) catch return;
    defer gpa.free(name16);
    while (true) {
        const h = l.accept() catch return;
        const th = std.Thread.spawn(.{}, relayOne, .{ h, name16 }) catch {
            sock.closeHandle(h);
            continue;
        };
        th.detach();
    }
}

fn relayOne(h: sock.Handle, name16: [:0]const u16) void {
    defer sock.closeHandle(h);
    var tries: u32 = 0;
    const pipe = while (true) : (tries += 1) {
        const p = win.CreateFileW(name16, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, win.FILE_FLAG_OVERLAPPED, null);
        if (p != windows.INVALID_HANDLE_VALUE) break p;
        // every instance taken: the door makes the next one at once
        if (win.GetLastError() != win.ERROR_PIPE_BUSY or tries >= 20) return;
        _ = win.WaitNamedPipeW(name16, 500);
    };
    defer windows.CloseHandle(pipe);
    var never: std.atomic.Value(bool) = .init(false);
    bridge(pipe, h, &never);
}

const Bridge = struct {
    pipe: HANDLE,
    s: sock.Handle,
    done: std.atomic.Value(bool) = .init(false),
};

/// Passes bytes both ways between the pipe and the socket until one side
/// has sent all it had, one breaks, or `stop` is set.
fn bridge(pipe: HANDLE, s: sock.Handle, stop: *const std.atomic.Value(bool)) void {
    var b: Bridge = .{ .pipe = pipe, .s = s };
    const th = std.Thread.spawn(.{}, pipeToSocket, .{&b}) catch return;
    const ev = win.CreateEventW(null, .TRUE, .FALSE, null);
    defer if (ev) |e| windows.CloseHandle(e);
    var buf: [16 << 10]u8 = undefined;
    while (ev != null and !stop.load(.acquire) and !b.done.load(.acquire)) {
        const got = sock.recvWithin(s, &buf, 200) catch break;
        const n = got orelse continue;
        if (n == 0) {
            // all it had: what is in the pipe is read by the other end first
            _ = win.FlushFileBuffers(pipe);
            break;
        }
        if (!writeAll(pipe, ev.?, buf[0..n])) break;
    }
    b.done.store(true, .release);
    _ = win.CancelIoEx(pipe, null);
    th.join();
    sock.shutdown(s);
}

fn pipeToSocket(b: *Bridge) void {
    defer b.done.store(true, .release);
    const ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return;
    defer windows.CloseHandle(ev);
    var buf: [16 << 10]u8 = undefined;
    while (!b.done.load(.acquire)) {
        var ov: win.OVERLAPPED = .{ .event = ev };
        _ = win.ResetEvent(ev);
        var n: u32 = 0;
        if (!win.ReadFile(b.pipe, &buf, buf.len, &n, &ov).toBool()) {
            if (win.GetLastError() != win.ERROR_IO_PENDING) break;
            if (!win.GetOverlappedResult(b.pipe, &ov, &n, .TRUE).toBool()) break;
        }
        if (n == 0) break;
        sock.sendAll(b.s, buf[0..n], 60_000) catch break;
    }
    // the pipe's end: the socket's other side is told, and what it still
    // sends has nowhere to go
    sock.shutdownSend(b.s);
}

fn writeAll(pipe: HANDLE, ev: HANDLE, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        var ov: win.OVERLAPPED = .{ .event = ev };
        _ = win.ResetEvent(ev);
        var n: u32 = 0;
        if (!win.WriteFile(pipe, rest.ptr, @intCast(rest.len), &n, &ov).toBool()) {
            if (win.GetLastError() != win.ERROR_IO_PENDING) return false;
            if (!win.GetOverlappedResult(pipe, &ov, &n, .TRUE).toBool()) return false;
        }
        if (n == 0) return false;
        rest = rest[n..];
    }
    return true;
}

/// Inside the box: starts `command_line` (as CreateProcess takes it) with
/// this process's own input and outputs, waits for it and returns its exit
/// code; null: it could not be started.
pub fn runInherited(gpa: std.mem.Allocator, command_line: []const u16) ?u32 {
    if (!is_windows) return null;
    const cmd = gpa.allocSentinel(u16, command_line.len, 0) catch return null;
    defer gpa.free(cmd);
    @memcpy(cmd, command_line);
    var si: win.STARTUPINFOW = .{};
    si.flags = win.STARTF_USESTDHANDLES;
    si.std_in = win.GetStdHandle(win.STD_INPUT_HANDLE);
    si.std_out = win.GetStdHandle(win.STD_OUTPUT_HANDLE);
    si.std_err = win.GetStdHandle(win.STD_ERROR_HANDLE);
    var pi: win.PROCESS_INFORMATION = undefined;
    if (!win.CreateProcessW(null, cmd.ptr, null, null, .TRUE, 0, null, null, &si, &pi).toBool()) return null;
    windows.CloseHandle(pi.thread);
    defer windows.CloseHandle(pi.process);
    _ = win.WaitForSingleObject(pi.process, win.INFINITE);
    var code: u32 = 1;
    _ = win.GetExitCodeProcess(pi.process, &code);
    return code;
}

/// This process's command line after its first ` -- `, as it was given.
pub fn afterDashes() ?[]const u16 {
    if (!is_windows) return null;
    const line = std.mem.span(win.GetCommandLineW());
    const mark = std.unicode.utf8ToUtf16LeStringLiteral(" -- ");
    const at = std.mem.indexOf(u16, line, mark) orelse return null;
    const rest = line[at + mark.len ..];
    return if (rest.len == 0) null else rest;
}

/// Sets a variable of this process (its children get it).
pub fn setVar(name: []const u8, value: []const u8) void {
    if (!is_windows) return;
    var n16: [64:0]u16 = undefined;
    var v16: [128:0]u16 = undefined;
    const nn = std.unicode.utf8ToUtf16Le(&n16, name) catch return;
    const vn = std.unicode.utf8ToUtf16Le(&v16, value) catch return;
    n16[nn] = 0;
    v16[vn] = 0;
    _ = win.SetEnvironmentVariableW(&n16, &v16);
}

/// Ends this process with `code` (all 32 bits of it).
pub fn exit(code: u32) noreturn {
    if (is_windows) win.ExitProcess(code);
    std.process.exit(@truncate(code));
}

const win = struct {
    const BOOL = windows.BOOL;
    const PIPE_ACCESS_DUPLEX: u32 = 0x3;
    const FILE_FLAG_OVERLAPPED: u32 = 0x40000000;
    const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x00080000;
    const PIPE_REJECT_REMOTE_CLIENTS: u32 = 0x8;
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;
    const ERROR_IO_PENDING: u32 = 997;
    const ERROR_PIPE_CONNECTED: u32 = 535;
    const ERROR_PIPE_BUSY: u32 = 231;
    const STARTF_USESTDHANDLES: u32 = 0x100;
    const STD_INPUT_HANDLE: u32 = @bitCast(@as(i32, -10));
    const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
    const STD_ERROR_HANDLE: u32 = @bitCast(@as(i32, -12));
    const INFINITE: u32 = 0xFFFFFFFF;

    const SECURITY_ATTRIBUTES = extern struct {
        length: u32 = @sizeOf(SECURITY_ATTRIBUTES),
        descriptor: ?*anyopaque,
        inherit: BOOL = .FALSE,
    };
    const OVERLAPPED = extern struct {
        internal: usize = 0,
        internal_high: usize = 0,
        offset: u32 = 0,
        offset_high: u32 = 0,
        event: ?HANDLE = null,
    };
    const STARTUPINFOW = extern struct {
        cb: u32 = @sizeOf(STARTUPINFOW),
        reserved: ?*anyopaque = null,
        desktop: ?*anyopaque = null,
        title: ?*anyopaque = null,
        x: u32 = 0,
        y: u32 = 0,
        x_size: u32 = 0,
        y_size: u32 = 0,
        x_chars: u32 = 0,
        y_chars: u32 = 0,
        fill: u32 = 0,
        flags: u32 = 0,
        show: u16 = 0,
        reserved2: u16 = 0,
        reserved3: ?*anyopaque = null,
        std_in: ?HANDLE = null,
        std_out: ?HANDLE = null,
        std_err: ?HANDLE = null,
    };
    const PROCESS_INFORMATION = extern struct { process: HANDLE, thread: HANDLE, pid: u32, tid: u32 };

    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max: u32, out_size: u32, in_size: u32, timeout: u32, sa: ?*SECURITY_ATTRIBUTES) callconv(.winapi) HANDLE;
    extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn DisconnectNamedPipe(pipe: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, ms: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: u32, got: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, len: u32, put: ?*u32, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn GetOverlappedResult(h: HANDLE, ov: *OVERLAPPED, n: *u32, wait: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushFileBuffers(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn ResetEvent(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn LocalFree(p: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(text: [*:0]const u16, revision: u32, sd: *?*anyopaque, size: ?*u32) callconv(.winapi) BOOL;
};

const t = std.testing;

test "a_pipe_leads_to_a_port_of_this_machine_both_ways_and_ends_when_a_side_does" {
    if (!is_windows) return error.SkipZigTest;
    // an echo that answers each line once and ends when its peer does
    const Echo = struct {
        l: sock.Listener,
        fn run(e: *@This()) void {
            while (true) {
                const h = e.l.accept() catch return;
                defer sock.closeHandle(h);
                var buf: [4096]u8 = undefined;
                while (true) {
                    const n = (sock.recvWithin(h, &buf, 5000) catch break) orelse break;
                    if (n == 0) break;
                    sock.sendAll(h, buf[0..n], 5000) catch break;
                }
            }
        }
    };
    var echo: Echo = .{ .l = try sock.Listener.open(0) };
    const eth = try std.Thread.spawn(.{}, Echo.run, .{&echo});
    defer eth.join();
    defer echo.l.close();
    var nb: [64]u8 = undefined;
    const name = newName(t.io, &nb);
    // the SID of this test's own user would do; "everyone" stands in for a box
    const server = try Server.open(t.allocator, t.io, name, "WD", echo.l.port);
    defer server.close();
    // the relay's side: a listener of its own, passed to the pipe
    const inside = try sock.Listener.open(0);
    const rth = try std.Thread.spawn(.{}, relay, .{ t.allocator, inside, name });
    defer rth.join();
    defer inside.close();
    for (0..3) |round| {
        const c = try sock.connect(t.io, "127.0.0.1", inside.port, 3000);
        defer sock.closeHandle(c);
        // more than a pipe's buffer, to see it is passed in pieces
        const big = try t.allocator.alloc(u8, 300_000);
        defer t.allocator.free(big);
        for (big, 0..) |*x, i| x.* = @truncate(i *% 31 +% round);
        const Send = struct {
            fn run(h: sock.Handle, bytes: []const u8) void {
                sock.sendAll(h, bytes, 10_000) catch {};
            }
        };
        const sth = try std.Thread.spawn(.{}, Send.run, .{ c, big });
        var got: usize = 0;
        var buf: [8192]u8 = undefined;
        while (got < big.len) {
            const n = (try sock.recvWithin(c, &buf, 10_000)) orelse return error.TestUnexpectedResult;
            if (n == 0) break;
            try t.expectEqualSlices(u8, big[got..][0..n], buf[0..n]);
            got += n;
        }
        sth.join();
        try t.expectEqual(big.len, got);
    }
    // a second pipe of the same name is not made by another server
    try t.expectError(error.PipeNotMade, Server.open(t.allocator, t.io, name, "WD", echo.l.port));
}
