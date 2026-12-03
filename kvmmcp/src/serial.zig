//! A serial device as a port: 8 data bits, no parity, one stop bit, no flow
//! control, which is how a CH9329 talks. Linux and macOS through termios;
//! Windows through the comm calls of kernel32 (`port = COM3`).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const config = @import("config.zig");
const port = @import("port.zig");

pub const built = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};
const is_windows = builtin.os.tag == .windows;

pub const Serial = struct {
    gpa: Allocator,
    io: Io,

    pub fn opener(s: *Serial) port.Opener {
        return .{ .ctx = s, .openFn = openFn };
    }

    fn openFn(ctx: *anyopaque, m: *const config.Machine) anyerror!port.Port {
        const s: *Serial = @ptrCast(@alignCast(ctx));
        if (!built) return error.SerialNotBuilt;
        return if (built) Line.open(s.gpa, s.io, m.port, m.baud) else unreachable;
    }
};

const Line = if (is_windows) WinLine else PosixLine;

const PosixLine = struct {
    gpa: Allocator,
    io: Io,
    file: Io.File,

    fn open(gpa: Allocator, io: Io, path: []const u8, baud: u32) !port.Port {
        // NONBLOCK: opening must not wait for a modem line that never comes
        const fd = try posix.openat(posix.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .NONBLOCK = true }, 0);
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        errdefer file.close(io);
        var t = try posix.tcgetattr(fd);
        t.iflag = .{};
        t.oflag = .{};
        t.lflag = .{};
        t.cflag = .{ .CSIZE = .CS8, .CREAD = true, .CLOCAL = true };
        // a read gives what is there, or nothing after a tenth of a second
        t.cc[@intFromEnum(posix.V.MIN)] = 0;
        t.cc[@intFromEnum(posix.V.TIME)] = 1;
        const speed: posix.speed_t = switch (baud) {
            9600 => .B9600,
            19200 => .B19200,
            38400 => .B38400,
            57600 => .B57600,
            115200 => .B115200,
            else => return error.BadBaud,
        };
        if (builtin.os.tag == .linux) {
            // the speed is also a field of cflag there
            const cbaud: u32 = 0o010017;
            t.cflag = @bitCast((@as(u32, @bitCast(t.cflag)) & ~cbaud) | @intFromEnum(speed));
        }
        t.ispeed = speed;
        t.ospeed = speed;
        try posix.tcsetattr(fd, .NOW, t);
        try blocking(fd);
        const l = try gpa.create(PosixLine);
        l.* = .{ .gpa = gpa, .io = io, .file = file };
        return .{ .ctx = l, .vt = &vt };
    }

    /// Takes NONBLOCK off again, so that a read waits its tenth of a second.
    fn blocking(fd: posix.fd_t) !void {
        const nb: u32 = @bitCast(posix.O{ .NONBLOCK = true });
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const fl = linux.fcntl(fd, posix.F.GETFL, 0);
            if (linux.errno(fl) != .SUCCESS) return error.PortSetup;
            if (linux.errno(linux.fcntl(fd, posix.F.SETFL, fl & ~@as(usize, nb))) != .SUCCESS) return error.PortSetup;
        } else {
            const fl = std.c.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
            if (fl < 0) return error.PortSetup;
            if (std.c.fcntl(fd, posix.F.SETFL, fl & ~@as(c_int, @intCast(nb))) < 0) return error.PortSetup;
        }
    }

    const vt: port.Port.VTable = .{ .write = writeFn, .read = readFn, .settle = settleFn, .close = closeFn };

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const l: *PosixLine = @ptrCast(@alignCast(ctx));
        try l.file.writeStreamingAll(l.io, bytes);
    }

    fn readFn(ctx: *anyopaque, buf: []u8, wait_ms: u32) anyerror!usize {
        const l: *PosixLine = @ptrCast(@alignCast(ctx));
        var tries = @max(1, wait_ms / 100);
        while (tries > 0) : (tries -= 1) {
            const n = try posix.read(l.file.handle, buf);
            if (n > 0) return n;
        }
        return 0;
    }

    fn settleFn(_: *anyopaque) void {}

    fn closeFn(ctx: *anyopaque) void {
        const l: *PosixLine = @ptrCast(@alignCast(ctx));
        l.file.close(l.io);
        l.gpa.destroy(l);
    }
};

// ---- Windows ----

/// Windows' settings of a serial line (DCB), as SetCommState takes them.
pub const Dcb = extern struct {
    length: u32 = @sizeOf(Dcb),
    baud: u32,
    /// fBinary (always set on Windows), DTR and RTS held on as a terminal
    /// program leaves them; no parity check, no flow control of either kind.
    flags: u32 = f_binary | dtr_enable | rts_enable,
    reserved: u16 = 0,
    xon_lim: u16 = 0,
    xoff_lim: u16 = 0,
    byte_size: u8 = 8,
    /// NOPARITY
    parity: u8 = 0,
    /// ONESTOPBIT
    stop_bits: u8 = 0,
    xon_char: u8 = 0,
    xoff_char: u8 = 0,
    error_char: u8 = 0,
    eof_char: u8 = 0,
    evt_char: u8 = 0,
    reserved1: u16 = 0,

    pub const f_binary: u32 = 1;
    pub const dtr_enable: u32 = 1 << 4;
    pub const rts_enable: u32 = 1 << 12;
};

/// The line's settings at `baud`: 8 data bits, no parity, one stop bit.
pub fn dcbFor(baud: u32) error{BadBaud}!Dcb {
    return switch (baud) {
        9600, 19200, 38400, 57600, 115200 => .{ .baud = baud },
        else => error.BadBaud,
    };
}

/// A port's name as CreateFileW takes it: `COM3` and `COM12` both as
/// `\\.\COM12` (the short form works only up to COM9), wide, ended with 0.
pub fn devicePath(buf: []u16, name: []const u8) error{BadPortName}![:0]const u16 {
    const prefix = "\\\\.\\";
    const bare = if (std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name;
    // a device's name, not a path: nothing that could name a file
    if (bare.len == 0 or bare.len > 64) return error.BadPortName;
    for (bare) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.BadPortName;
    if (prefix.len + bare.len + 1 > buf.len) return error.BadPortName;
    var n: usize = 0;
    for (prefix) |ch| {
        buf[n] = ch;
        n += 1;
    }
    for (bare) |ch| {
        buf[n] = ch;
        n += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

const WinLine = struct {
    gpa: Allocator,
    handle: w.HANDLE,

    const w = std.os.windows;
    const CommTimeouts = extern struct {
        read_interval: u32,
        read_multiplier: u32,
        read_constant: u32,
        write_multiplier: u32,
        write_constant: u32,
    };
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?w.HANDLE) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn SetCommState(h: w.HANDLE, dcb: *const Dcb) callconv(.winapi) w.BOOL;
    extern "kernel32" fn SetCommTimeouts(h: w.HANDLE, t: *const CommTimeouts) callconv(.winapi) w.BOOL;
    extern "kernel32" fn PurgeComm(h: w.HANDLE, flags: u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn ReadFile(h: w.HANDLE, buf: [*]u8, len: u32, got: *u32, overlapped: ?*anyopaque) callconv(.winapi) w.BOOL;
    extern "kernel32" fn WriteFile(h: w.HANDLE, buf: [*]const u8, len: u32, put: *u32, overlapped: ?*anyopaque) callconv(.winapi) w.BOOL;
    extern "kernel32" fn CloseHandle(h: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    const generic_read: u32 = 0x80000000;
    const generic_write: u32 = 0x40000000;
    const open_existing: u32 = 3;
    const max_dword: u32 = 0xFFFFFFFF;
    /// PURGE_RXCLEAR | PURGE_TXCLEAR: what an earlier program left in the line
    const purge_both: u32 = 0x0008 | 0x0004;

    fn open(gpa: Allocator, _: Io, name: []const u8, baud: u32) !port.Port {
        const dcb = try dcbFor(baud);
        var buf: [80]u16 = undefined;
        const path = try devicePath(&buf, name);
        // not shared: no other program writes to the chip meanwhile
        const h = CreateFileW(path, generic_read | generic_write, 0, null, open_existing, 0, null);
        if (h == w.INVALID_HANDLE_VALUE) return switch (GetLastError()) {
            2, 3 => error.FileNotFound,
            5 => error.AccessDenied,
            else => error.PortSetup,
        };
        errdefer _ = CloseHandle(h);
        if (!SetCommState(h, &dcb).toBool()) return error.PortSetup;
        try setWait(h);
        _ = PurgeComm(h, purge_both);
        return adopt(gpa, h);
    }

    /// A read gives what is there, or nothing after a tenth of a second
    /// (as VMIN 0 and VTIME 1 do); a write that the line does not take
    /// within a second fails.
    fn setWait(h: w.HANDLE) !void {
        const t: CommTimeouts = .{ .read_interval = max_dword, .read_multiplier = max_dword, .read_constant = 100, .write_multiplier = 0, .write_constant = 1000 };
        if (!SetCommTimeouts(h, &t).toBool()) return error.PortSetup;
    }

    fn adopt(gpa: Allocator, h: w.HANDLE) !port.Port {
        const l = try gpa.create(WinLine);
        l.* = .{ .gpa = gpa, .handle = h };
        return .{ .ctx = l, .vt = &vt };
    }

    const vt: port.Port.VTable = .{ .write = writeFn, .read = readFn, .settle = settleFn, .close = closeFn };

    fn writeFn(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const l: *WinLine = @ptrCast(@alignCast(ctx));
        var at: usize = 0;
        while (at < bytes.len) {
            var put: u32 = 0;
            if (!WriteFile(l.handle, bytes[at..].ptr, @intCast(bytes.len - at), &put, null).toBool()) return error.WriteFailed;
            // nothing taken within the write's second
            if (put == 0) return error.WriteFailed;
            at += put;
        }
    }

    fn readFn(ctx: *anyopaque, buf: []u8, wait_ms: u32) anyerror!usize {
        const l: *WinLine = @ptrCast(@alignCast(ctx));
        var tries = @max(1, wait_ms / 100);
        while (tries > 0) : (tries -= 1) {
            var got: u32 = 0;
            if (!ReadFile(l.handle, buf.ptr, @intCast(@min(buf.len, max_dword)), &got, null).toBool()) return error.ReadFailed;
            if (got > 0) return got;
        }
        return 0;
    }

    fn settleFn(_: *anyopaque) void {}

    fn closeFn(ctx: *anyopaque) void {
        const l: *WinLine = @ptrCast(@alignCast(ctx));
        _ = CloseHandle(l.handle);
        l.gpa.destroy(l);
    }
};

const testing = std.testing;

test "a_serial_line_on_windows_is_8n1_at_the_bauds_the_chip_takes" {
    try testing.expectEqual(28, @sizeOf(Dcb));
    const d = try dcbFor(9600);
    try testing.expectEqual(28, d.length);
    try testing.expectEqual(9600, d.baud);
    try testing.expectEqual(8, d.byte_size);
    try testing.expectEqual(0, d.parity);
    try testing.expectEqual(0, d.stop_bits);
    // binary, DTR and RTS on; no parity check and no flow control
    try testing.expectEqual(0x1011, d.flags);
    try testing.expectEqual(115200, (try dcbFor(115200)).baud);
    try testing.expectError(error.BadBaud, dcbFor(1200));
}

test "a_port_on_windows_is_a_devices_name_and_never_a_file" {
    var buf: [80]u16 = undefined;
    const want = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\COM12");
    try testing.expectEqualSlices(u16, want, try devicePath(&buf, "COM12"));
    try testing.expectEqualSlices(u16, want, try devicePath(&buf, "\\\\.\\COM12"));
    const long: [65]u8 = @splat('a');
    for ([_][]const u8{ "", "/dev/ttyUSB0", "C:\\notes.txt", "COM3\\..\\x", "..", "COM 3", &long }) |bad| try testing.expectError(error.BadPortName, devicePath(&buf, bad));
}

test "on_windows_a_port_that_is_not_there_is_not_found_and_bytes_pass_a_handle" {
    if (!is_windows) return error.SkipZigTest;
    // no machine has a COM250: opened, never written to
    try testing.expectError(error.FileNotFound, WinLine.open(testing.allocator, testing.io, "COM250", 9600));
    try testing.expectError(error.BadBaud, WinLine.open(testing.allocator, testing.io, "COM250", 300));
    // the bytes of a frame through the calls a port's read and write make,
    // over a pipe: no serial device is opened by this test
    const K = struct {
        extern "kernel32" fn CreatePipe(r: *std.os.windows.HANDLE, wr: *std.os.windows.HANDLE, sa: ?*anyopaque, size: u32) callconv(.winapi) std.os.windows.BOOL;
    };
    var r: std.os.windows.HANDLE = undefined;
    var wr: std.os.windows.HANDLE = undefined;
    try testing.expect(K.CreatePipe(&r, &wr, null, 0).toBool());
    const out = try WinLine.adopt(testing.allocator, wr);
    defer out.close();
    const in = try WinLine.adopt(testing.allocator, r);
    defer in.close();
    const frame = [_]u8{ 0x57, 0xAB, 0x00, 0x01, 0x00, 0x03 };
    try out.write(&frame);
    var got: [16]u8 = undefined;
    const n = try in.read(&got, 100);
    try testing.expectEqualSlices(u8, &frame, got[0..n]);
}
