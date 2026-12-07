// Does an AppContainer with no capabilities reach (1) a loopback listener
// of its own, (1b) the same listener from a second process in the same
// container, (2) a loopback listener outside it, (3) a named pipe whose
// DACL names its SID? One exe: no argument = launcher ("nolabel" drops
// the pipe's low-integrity label); "probe PORT PIPE" = the child inside
// the container; "second PORT" = its own child. Not part of the build:
//
//   zig build-exe door-probe.zig -O ReleaseSafe -lws2_32 -luserenv -ladvapi32 -femit-bin=bin/door-probe.exe
//   icacls bin /grant "*S-1-15-2-1:(OI)(CI)RX"     (ALL APPLICATION PACKAGES may read it)
//   bin\door-probe.exe
//
// It makes and deletes the AppContainer profile "harness-loopback-probe".
const std = @import("std");

const BOOL = i32;
const HANDLE = ?*anyopaque;
const PSID = *anyopaque;
const SOCKET = usize;
const INVALID_SOCKET: SOCKET = ~@as(usize, 0);

const SockAddrIn = extern struct { family: u16 = 2, port: u16 = 0, addr: u32 = 0, zero: [8]u8 = @splat(0) };
const TimeVal = extern struct { sec: i32, usec: i32 };
const FdSet = extern struct { count: u32, fds: [64]SOCKET };

extern "ws2_32" fn WSAStartup(ver: u16, data: *[512]u8) callconv(.winapi) i32;
extern "ws2_32" fn socket(af: i32, kind: i32, proto: i32) callconv(.winapi) SOCKET;
extern "ws2_32" fn bind(s: SOCKET, a: *const SockAddrIn, len: i32) callconv(.winapi) i32;
extern "ws2_32" fn listen(s: SOCKET, n: i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(s: SOCKET, a: *SockAddrIn, len: *i32) callconv(.winapi) i32;
extern "ws2_32" fn connect(s: SOCKET, a: *const SockAddrIn, len: i32) callconv(.winapi) i32;
extern "ws2_32" fn accept(s: SOCKET, a: ?*SockAddrIn, len: ?*i32) callconv(.winapi) SOCKET;
extern "ws2_32" fn send(s: SOCKET, b: [*]const u8, n: i32, f: i32) callconv(.winapi) i32;
extern "ws2_32" fn recv(s: SOCKET, b: [*]u8, n: i32, f: i32) callconv(.winapi) i32;
extern "ws2_32" fn select(n: i32, r: ?*FdSet, w: ?*FdSet, e: ?*FdSet, t: ?*const TimeVal) callconv(.winapi) i32;
extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: i32, arg: *u32) callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;

extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) HANDLE;
extern "kernel32" fn WriteFile(h: HANDLE, b: [*]const u8, n: u32, w: ?*u32, o: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, b: [*]u8, n: u32, r: ?*u32, o: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]u16;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CreateFileW(n: [*:0]const u16, acc: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn CreateNamedPipeW(n: [*:0]const u16, open: u32, mode: u32, max: u32, outb: u32, inb: u32, timeout: u32, sa: ?*SecAttr) callconv(.winapi) HANDLE;
extern "kernel32" fn ConnectNamedPipe(h: HANDLE, o: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CreateThread(sa: ?*anyopaque, stack: usize, f: *const fn (?*anyopaque) callconv(.winapi) u32, p: ?*anyopaque, flags: u32, id: ?*u32) callconv(.winapi) HANDLE;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(.winapi) BOOL;
extern "kernel32" fn InitializeProcThreadAttributeList(l: ?*anyopaque, n: u32, f: u32, size: *usize) callconv(.winapi) BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(l: *anyopaque, f: u32, attr: usize, v: *anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *StartupInfoEx, pi: *ProcInfo) callconv(.winapi) BOOL;
extern "kernel32" fn GetModuleFileNameW(m: HANDLE, b: [*]u16, n: u32) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "userenv" fn CreateAppContainerProfile(name: [*:0]const u16, display: [*:0]const u16, description: [*:0]const u16, caps: ?*anyopaque, count: u32, sid: *?PSID) callconv(.winapi) i32;
extern "userenv" fn DeriveAppContainerSidFromAppContainerName(name: [*:0]const u16, sid: *?PSID) callconv(.winapi) i32;
extern "userenv" fn DeleteAppContainerProfile(name: [*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(sid: PSID, s: *?[*:0]u16) callconv(.winapi) BOOL;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(s: [*:0]const u16, rev: u32, sd: *?*anyopaque, len: ?*u32) callconv(.winapi) BOOL;

const SecAttr = extern struct { len: u32 = @sizeOf(SecAttr), sd: ?*anyopaque, inherit: BOOL = 0 };
const StartupInfo = extern struct {
    cb: u32,
    reserved: ?*anyopaque = null,
    desktop: ?*anyopaque = null,
    title: ?*anyopaque = null,
    x: u32 = 0,
    y: u32 = 0,
    xs: u32 = 0,
    ys: u32 = 0,
    xc: u32 = 0,
    yc: u32 = 0,
    fill: u32 = 0,
    flags: u32 = 0,
    show: u16 = 0,
    r2: u16 = 0,
    r3: ?*anyopaque = null,
    stdin: HANDLE = null,
    stdout: HANDLE = null,
    stderr: HANDLE = null,
};
const StartupInfoEx = extern struct { si: StartupInfo, attrs: ?*anyopaque };
const ProcInfo = extern struct { process: HANDLE = null, thread: HANDLE = null, pid: u32 = 0, tid: u32 = 0 };
const SecurityCapabilities = extern struct { sid: PSID, caps: ?*anyopaque = null, count: u32 = 0, reserved: u32 = 0 };

var out_buf: [512]u8 = undefined;
fn say(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&out_buf, fmt ++ "\n", args) catch return;
    _ = WriteFile(GetStdHandle(@bitCast(@as(i32, -11))), s.ptr, @intCast(s.len), null, null);
}

fn loopAddr(port: u16) SockAddrIn {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
}

/// Connects to 127.0.0.1:port with a 3 s limit; 0 or the WSA error (-1 = timeout).
fn tryConnect(port: u16) struct { s: SOCKET, err: i32 } {
    const s = socket(2, 1, 6);
    if (s == INVALID_SOCKET) return .{ .s = s, .err = WSAGetLastError() };
    var nb: u32 = 1;
    _ = ioctlsocket(s, @bitCast(@as(u32, 0x8004667E)), &nb);
    const a = loopAddr(port);
    if (connect(s, &a, @sizeOf(SockAddrIn)) != 0) {
        const e = WSAGetLastError();
        if (e != 10035) return .{ .s = s, .err = e };
        var w: FdSet = .{ .count = 1, .fds = undefined };
        w.fds[0] = s;
        var ex: FdSet = .{ .count = 1, .fds = undefined };
        ex.fds[0] = s;
        const tv: TimeVal = .{ .sec = 3, .usec = 0 };
        const n = select(0, null, &w, &ex, &tv);
        if (n == 0) return .{ .s = s, .err = -1 };
        if (ex.count > 0) return .{ .s = s, .err = -2 };
    }
    nb = 0;
    _ = ioctlsocket(s, @bitCast(@as(u32, 0x8004667E)), &nb);
    return .{ .s = s, .err = 0 };
}

fn probe(outside_port: u16, pipe: [*:0]const u16) u8 {
    var data: [512]u8 = undefined;
    if (WSAStartup(0x0202, &data) != 0) {
        say("probe: WSAStartup failed", .{});
        return 1;
    }
    // 1. a listener of its own
    const l = socket(2, 1, 6);
    var a = loopAddr(0);
    if (l == INVALID_SOCKET or bind(l, &a, @sizeOf(SockAddrIn)) != 0 or listen(l, 4) != 0) {
        say("1 own listener: bind/listen refused, WSA {d}", .{WSAGetLastError()});
    } else {
        var len: i32 = @sizeOf(SockAddrIn);
        _ = getsockname(l, &a, &len);
        const port = std.mem.bigToNative(u16, a.port);
        const c = tryConnect(port);
        if (c.err != 0) {
            say("1 own listener on {d}: connect FAILED, WSA {d} (-1 timeout)", .{ port, c.err });
        } else {
            const s2 = accept(l, null, null);
            _ = send(c.s, "ping", 4, 0);
            var b: [8]u8 = undefined;
            const n = recv(s2, &b, 8, 0);
            say("1 own listener on {d}: connect OK, accepted, read {d} bytes '{s}'", .{ port, n, if (n > 0) b[0..@intCast(n)] else "" });
        }
        // 1b: another process in the same container (started from this one)
        var exe: [512]u16 = undefined;
        const el = GetModuleFileNameW(null, &exe, 512);
        var exe8: [1024]u8 = undefined;
        const e8 = std.unicode.utf16LeToUtf8(&exe8, exe[0..el]) catch unreachable;
        var cb: [1100]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cb, "\"{s}\" second {d} ", .{ exe8[0..e8], port }) catch unreachable;
        var c16: [1100:0]u16 = undefined;
        const n16 = std.unicode.utf8ToUtf16Le(&c16, cmd) catch unreachable;
        c16[n16] = 0;
        var si: StartupInfoEx = .{ .si = .{ .cb = @sizeOf(StartupInfo), .flags = 0x100, .stdout = GetStdHandle(@bitCast(@as(i32, -11))), .stderr = GetStdHandle(@bitCast(@as(i32, -12))) }, .attrs = null };
        var pi: ProcInfo = .{};
        if (CreateProcessW(null, &c16, null, null, 1, 0, null, null, &si, &pi) == 0) {
            say("1b second process: CreateProcess FAILED {d}", .{GetLastError()});
        } else {
            const s3 = accept(l, null, null);
            var b3: [8]u8 = undefined;
            const n3 = recv(s3, &b3, 8, 0);
            _ = WaitForSingleObject(pi.process, 10000);
            say("1b listener got {d} bytes from the second process", .{n3});
        }
    }
    // 2. a listener outside the container
    const c2 = tryConnect(outside_port);
    if (c2.err != 0) say("2 outside listener on {d}: connect FAILED, WSA {d} (-1 timeout)", .{ outside_port, c2.err }) else {
        _ = send(c2.s, "ping", 4, 0);
        var b: [8]u8 = undefined;
        const n = recv(c2.s, &b, 8, 0);
        say("2 outside listener on {d}: connect OK, read {d} bytes", .{ outside_port, n });
    }
    // 3. the pipe
    const h = CreateFileW(pipe, 0x80000000 | 0x40000000, 0, null, 3, 0, null);
    if (h == null or @intFromPtr(h) == ~@as(usize, 0)) {
        say("3 named pipe: open FAILED, error {d}", .{GetLastError()});
    } else {
        var w: u32 = 0;
        _ = WriteFile(h, "ping", 4, &w, null);
        var b: [8]u8 = undefined;
        var r: u32 = 0;
        const ok = ReadFile(h, &b, 8, &r, null);
        say("3 named pipe: open OK, wrote {d}, read ok={d} '{s}'", .{ w, ok, b[0..r] });
    }
    return 0;
}

var pipe_h: HANDLE = null;
fn pipeServer(_: ?*anyopaque) callconv(.winapi) u32 {
    _ = ConnectNamedPipe(pipe_h, null);
    var b: [8]u8 = undefined;
    var r: u32 = 0;
    _ = ReadFile(pipe_h, &b, 8, &r, null);
    var w: u32 = 0;
    _ = WriteFile(pipe_h, "pong", 4, &w, null);
    return 0;
}
var outside_l: SOCKET = 0;
fn tcpServer(_: ?*anyopaque) callconv(.winapi) u32 {
    const s = accept(outside_l, null, null);
    if (s == INVALID_SOCKET) return 0;
    var b: [8]u8 = undefined;
    _ = recv(s, &b, 8, 0);
    _ = send(s, "pong", 4, 0);
    return 0;
}

fn w16(comptime s: []const u8) [*:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

pub fn main() u8 {
    const cl = GetCommandLineW();
    var len: usize = 0;
    while (cl[len] != 0) len += 1;
    const line = cl[0..len];
    // probe mode: "... probe PORT PIPE"
    const key2 = std.unicode.utf8ToUtf16LeStringLiteral(" second ");
    if (std.mem.indexOf(u16, line, key2)) |i| {
        var data2: [512]u8 = undefined;
        _ = WSAStartup(0x0202, &data2);
        const rest = line[i + key2.len ..];
        var port: u16 = 0;
        for (rest) |ch| {
            if (ch == ' ') break;
            port = port * 10 + @as(u16, @intCast(ch - '0'));
        }
        const c = tryConnect(port);
        if (c.err != 0) say("1b second process: connect FAILED, WSA {d}", .{c.err}) else {
            _ = send(c.s, "ping", 4, 0);
            say("1b second process: connect OK", .{});
        }
        return 0;
    }
    const key = std.unicode.utf8ToUtf16LeStringLiteral(" probe ");
    if (std.mem.indexOf(u16, line, key)) |i| {
        var rest = line[i + key.len ..];
        const sp = std.mem.indexOfScalar(u16, rest, ' ').?;
        var port: u16 = 0;
        for (rest[0..sp]) |ch| port = port * 10 + @as(u16, @intCast(ch - '0'));
        rest = rest[sp + 1 ..];
        return probe(port, @ptrCast(cl + (len - rest.len)));
    }

    var data: [512]u8 = undefined;
    _ = WSAStartup(0x0202, &data);
    const name = w16("harness-loopback-probe");
    var sid: ?PSID = null;
    const hr = CreateAppContainerProfile(name, name, name, null, 0, &sid);
    if (hr < 0 and DeriveAppContainerSidFromAppContainerName(name, &sid) < 0) {
        say("profile failed {x}", .{@as(u32, @bitCast(hr))});
        return 1;
    }
    var sid_s: ?[*:0]u16 = null;
    _ = ConvertSidToStringSidW(sid.?, &sid_s);
    var sid_utf8: [200]u8 = undefined;
    var sl: usize = 0;
    var k: usize = 0;
    while (sid_s.?[k] != 0) : (k += 1) {
        sid_utf8[sl] = @intCast(sid_s.?[k]);
        sl += 1;
    }
    say("container SID {s}", .{sid_utf8[0..sl]});

    // the pipe: owner full, the container read/write, low integrity may write
    var sddl_buf: [400]u8 = undefined;
    const label: []const u8 = if (std.mem.indexOf(u16, line, std.unicode.utf8ToUtf16LeStringLiteral("nolabel")) != null) "" else "S:(ML;;NW;;;LW)";
    say("pipe label: '{s}'", .{label});
    const sddl = std.fmt.bufPrint(&sddl_buf, "D:P(A;;GA;;;OW)(A;;GA;;;SY)(A;;GRGW;;;{s}){s}", .{ sid_utf8[0..sl], label }) catch unreachable;
    var sddl16: [400:0]u16 = undefined;
    const n16 = std.unicode.utf8ToUtf16Le(&sddl16, sddl) catch unreachable;
    sddl16[n16] = 0;
    var sd: ?*anyopaque = null;
    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(&sddl16, 1, &sd, null) == 0) {
        say("sddl failed {d}", .{GetLastError()});
        return 1;
    }
    var pipe_name_buf: [80]u8 = undefined;
    const pipe_name = std.fmt.bufPrint(&pipe_name_buf, "\\\\.\\pipe\\harness-probe-{d}", .{GetCurrentProcessId()}) catch unreachable;
    var pipe16: [80:0]u16 = undefined;
    const p16 = std.unicode.utf8ToUtf16Le(&pipe16, pipe_name) catch unreachable;
    pipe16[p16] = 0;
    var sa: SecAttr = .{ .sd = sd };
    pipe_h = CreateNamedPipeW(&pipe16, 3, 0, 1, 512, 512, 0, &sa);
    if (@intFromPtr(pipe_h) == ~@as(usize, 0)) {
        say("pipe failed {d}", .{GetLastError()});
        return 1;
    }
    _ = CreateThread(null, 0, pipeServer, null, 0, null);

    // a listener outside the container
    outside_l = socket(2, 1, 6);
    var a = loopAddr(0);
    _ = bind(outside_l, &a, @sizeOf(SockAddrIn));
    _ = listen(outside_l, 4);
    var alen: i32 = @sizeOf(SockAddrIn);
    _ = getsockname(outside_l, &a, &alen);
    const port = std.mem.bigToNative(u16, a.port);
    _ = CreateThread(null, 0, tcpServer, null, 0, null);

    // the child: no capabilities at all
    var exe: [512]u16 = undefined;
    const el = GetModuleFileNameW(null, &exe, 512);
    var cmd_buf: [1024]u8 = undefined;
    var exe8: [1024]u8 = undefined;
    const e8 = std.unicode.utf16LeToUtf8(&exe8, exe[0..el]) catch unreachable;
    const cmd = std.fmt.bufPrint(&cmd_buf, "\"{s}\" probe {d} {s}", .{ exe8[0..e8], port, pipe_name }) catch unreachable;
    var cmd16: [1024:0]u16 = undefined;
    const c16 = std.unicode.utf8ToUtf16Le(&cmd16, cmd) catch unreachable;
    cmd16[c16] = 0;

    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
    var attr_buf: [256]u8 align(16) = undefined;
    if (InitializeProcThreadAttributeList(&attr_buf, 1, 0, &size) == 0) return 1;
    var caps: SecurityCapabilities = .{ .sid = sid.? };
    if (UpdateProcThreadAttribute(&attr_buf, 0, 0x20009, &caps, @sizeOf(SecurityCapabilities), null, null) == 0) {
        say("attr failed {d}", .{GetLastError()});
        return 1;
    }
    var si: StartupInfoEx = .{ .si = .{ .cb = @sizeOf(StartupInfoEx), .flags = 0x100, .stdout = GetStdHandle(@bitCast(@as(i32, -11))), .stderr = GetStdHandle(@bitCast(@as(i32, -12))) }, .attrs = &attr_buf };
    var pi: ProcInfo = .{};
    // EXTENDED_STARTUPINFO_PRESENT
    if (CreateProcessW(null, &cmd16, null, null, 1, 0x00080000, null, null, &si, &pi) == 0) {
        say("CreateProcess failed {d}", .{GetLastError()});
        return 1;
    }
    _ = WaitForSingleObject(pi.process, 30000);
    var code: u32 = 0;
    _ = GetExitCodeProcess(pi.process, &code);
    say("probe exited {d}", .{code});
    _ = DeleteAppContainerProfile(name);
    return 0;
}
