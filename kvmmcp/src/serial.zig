//! A serial device as a port: 8 data bits, no parity, one stop bit, no flow
//! control, which is how a CH9329 talks. Linux and macOS. Not built for
//! Windows: there `--sim` is the only port.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const config = @import("config.zig");
const port = @import("port.zig");

pub const built = switch (builtin.os.tag) {
    .linux, .macos => true,
    else => false,
};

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

const Line = struct {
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
        const l = try gpa.create(Line);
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
        const l: *Line = @ptrCast(@alignCast(ctx));
        try l.file.writeStreamingAll(l.io, bytes);
    }

    fn readFn(ctx: *anyopaque, buf: []u8, wait_ms: u32) anyerror!usize {
        const l: *Line = @ptrCast(@alignCast(ctx));
        var tries = @max(1, wait_ms / 100);
        while (tries > 0) : (tries -= 1) {
            const n = try posix.read(l.file.handle, buf);
            if (n > 0) return n;
        }
        return 0;
    }

    fn settleFn(_: *anyopaque) void {}

    fn closeFn(ctx: *anyopaque) void {
        const l: *Line = @ptrCast(@alignCast(ctx));
        l.file.close(l.io);
        l.gpa.destroy(l);
    }
};
