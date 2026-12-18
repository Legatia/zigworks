//! Whether a person is at a terminal: standard input and standard output
//! both a terminal. `keygate wallet export` and `remove`, and `keygate
//! card add` and `remove`, run only then, so that a program can't read a
//! key, store a card or remove either through a pipe.
//!
//! On macOS and Linux: isatty on both. On Windows: GetConsoleMode on both
//! handles, which succeeds only for a real console; the terminals of MSYS2
//! and Cygwin are pipes to a program and don't count (std's isTty would
//! take them).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const k32 = struct {
    extern "kernel32" fn GetConsoleMode(h: std.os.windows.HANDLE, mode: *u32) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn SetConsoleMode(h: std.os.windows.HANDLE, mode: u32) callconv(.winapi) std.os.windows.BOOL;
};

fn isConsole(f: Io.File, io: Io) bool {
    if (builtin.os.tag == .windows) {
        var mode: u32 = 0;
        return k32.GetConsoleMode(f.handle, &mode) != .FALSE;
    }
    return f.isTty(io) catch false;
}

pub fn interactive(io: Io) bool {
    return isConsole(Io.File.stdin(), io) and isConsole(Io.File.stdout(), io);
}

/// Terminal echo, off while a value is typed.
pub const Echo = struct {
    saved: Saved,
    file: Io.File,
    const Saved = if (builtin.os.tag == .windows) u32 else ?std.posix.termios;

    pub fn off(f: Io.File) Echo {
        if (builtin.os.tag == .windows) {
            var mode: u32 = 0;
            _ = k32.GetConsoleMode(f.handle, &mode);
            _ = k32.SetConsoleMode(f.handle, mode & ~@as(u32, 0x0004)); // ENABLE_ECHO_INPUT
            return .{ .saved = mode, .file = f };
        }
        const old = std.posix.tcgetattr(f.handle) catch return .{ .saved = null, .file = f };
        var tio = old;
        tio.lflag.ECHO = false;
        std.posix.tcsetattr(f.handle, .FLUSH, tio) catch {};
        return .{ .saved = old, .file = f };
    }

    pub fn restore(e: *Echo) void {
        if (builtin.os.tag == .windows) {
            _ = k32.SetConsoleMode(e.file.handle, e.saved);
            return;
        }
        if (e.saved) |old| std.posix.tcsetattr(e.file.handle, .FLUSH, old) catch {};
    }
};

/// `prompt` on standard error, then one line from standard input typed
/// with the echo off, into `buf` (the caller wipes it), without its line
/// end. error.TooLong when the line doesn't fit.
pub fn readHidden(io: Io, prompt: []const u8, buf: []u8) ![]u8 {
    try Io.File.stderr().writeStreamingAll(io, prompt);
    const stdin = Io.File.stdin();
    var echo = Echo.off(stdin);
    defer {
        echo.restore();
        Io.File.stderr().writeStreamingAll(io, "\n") catch {};
    }
    var n: usize = 0;
    while (true) {
        if (n == buf.len) return error.TooLong;
        const got = stdin.readStreaming(io, &.{buf[n..]}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (std.mem.indexOfScalar(u8, buf[n .. n + got], '\n')) |nl| {
            n += nl;
            break;
        }
        n += got;
    }
    while (n > 0 and (buf[n - 1] == '\r' or buf[n - 1] == '\n')) n -= 1;
    return buf[0..n];
}
