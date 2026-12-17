//! Whether a person is at a terminal: standard input and standard output
//! both a terminal. `keygate wallet export` and `remove` run only then, so
//! that a program can't read a key or remove one through a pipe.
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
