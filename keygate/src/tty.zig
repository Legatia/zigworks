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
/// end. A line too long for `buf` is read to its end all the same, with
/// the echo still off, so that none of it is left for the shell to read
/// after keygate exits; then error.TooLong.
pub fn readHidden(io: Io, prompt: []const u8, buf: []u8) ![]u8 {
    try Io.File.stderr().writeStreamingAll(io, prompt);
    const stdin = Io.File.stdin();
    var echo = Echo.off(stdin);
    defer {
        echo.restore();
        Io.File.stderr().writeStreamingAll(io, "\n") catch {};
    }
    var src: FileSource = .{ .io = io, .file = stdin };
    return readLine(&src, buf);
}

const FileSource = struct {
    io: Io,
    file: Io.File,

    /// Some bytes into `dst`; 0 at the end of input.
    fn read(s: *FileSource, dst: []u8) !usize {
        return s.file.readStreaming(s.io, &.{dst}) catch |e| switch (e) {
            error.EndOfStream => 0,
            else => e,
        };
    }
};

/// One line from `src` (anything with `read(dst) !usize`, 0 at the end)
/// into `buf`, without its line end. What a read brings after the line end
/// is dropped (a terminal's read ends at it). A line longer than `buf` is
/// read and dropped to its end, then error.TooLong.
fn readLine(src: anytype, buf: []u8) ![]u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const got = try src.read(buf[n..]);
        if (got == 0) return trimEnd(buf[0..n]);
        if (std.mem.indexOfScalar(u8, buf[n .. n + got], '\n')) |nl| return trimEnd(buf[0 .. n + nl]);
        n += got;
    }
    // full, and no line end yet: the rest of the line, dropped
    var rest: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &rest);
    var more = false;
    while (true) {
        const got = try src.read(&rest);
        if (got == 0) break;
        const end = std.mem.indexOfScalar(u8, rest[0..got], '\n') orelse got;
        for (rest[0..end]) |c| if (c != '\r') {
            more = true;
        };
        if (end < got) break;
    }
    if (more) return error.TooLong;
    return trimEnd(buf);
}

fn trimEnd(line: []u8) []u8 {
    var n = line.len;
    while (n > 0 and (line[n - 1] == '\r' or line[n - 1] == '\n')) n -= 1;
    return line[0..n];
}

/// A terminal as `readLine` sees one: each read brings at most one line.
const FakeTerminal = struct {
    data: []const u8,
    pos: usize = 0,

    fn read(t: *FakeTerminal, dst: []u8) !usize {
        const left = t.data[t.pos..];
        const line = if (std.mem.indexOfScalar(u8, left, '\n')) |nl| left[0 .. nl + 1] else left;
        const n = @min(line.len, dst.len);
        @memcpy(dst[0..n], line[0..n]);
        t.pos += n;
        return n;
    }

    /// What is left unread: what the shell would read after keygate.
    fn unread(t: *FakeTerminal) []const u8 {
        return t.data[t.pos..];
    }
};

const tt = std.testing;

test "a line is read to its end and no further" {
    var buf: [8]u8 = undefined;
    var t: FakeTerminal = .{ .data = "4242\r\nnext\n" };
    try tt.expectEqualStrings("4242", try readLine(&t, &buf));
    try tt.expectEqualStrings("next\n", t.unread());
    // a line that fills the buffer exactly fits
    t = .{ .data = "12345678\nnext\n" };
    try tt.expectEqualStrings("12345678", try readLine(&t, &buf));
    try tt.expectEqualStrings("next\n", t.unread());
    // the end of input
    t = .{ .data = "abc" };
    try tt.expectEqualStrings("abc", try readLine(&t, &buf));
    t = .{ .data = "" };
    try tt.expectEqualStrings("", try readLine(&t, &buf));
}

test "a line too long is read to its end, none of it left for the shell" {
    var buf: [8]u8 = undefined;
    const long: [700]u8 = @splat('x');
    var t: FakeTerminal = .{ .data = "123456789\nnext\n" };
    try tt.expectError(error.TooLong, readLine(&t, &buf));
    try tt.expectEqualStrings("next\n", t.unread());
    t = .{ .data = long ++ "\r\nnext\n" };
    try tt.expectError(error.TooLong, readLine(&t, &buf));
    try tt.expectEqualStrings("next\n", t.unread());
    t = .{ .data = &long };
    try tt.expectError(error.TooLong, readLine(&t, &buf));
    try tt.expectEqualStrings("", t.unread());
}
