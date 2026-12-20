//! Standard output that can be written to whatever it is.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// Standard output. On Windows a pipe can be open for asynchronous I/O
/// (Git Bash's are): Zig's blocking write then meets a write that has to
/// wait, once the pipe is full, and panics. Such a handle is marked
/// asynchronous, so that Zig waits for each write to finish.
pub fn stdout() Io.File {
    var f = Io.File.stdout();
    if (builtin.os.tag == .windows and isAsync(f.handle)) f.flags.nonblocking = true;
    return f;
}

/// Standard input, the same way: a read from an asynchronous pipe that has
/// to wait would otherwise panic just as a write does.
pub fn stdin() Io.File {
    var f = Io.File.stdin();
    if (builtin.os.tag == .windows and isAsync(f.handle)) f.flags.nonblocking = true;
    return f;
}

/// Whether a Windows handle is open for asynchronous I/O (neither of the
/// synchronous modes). False when that can't be read.
fn isAsync(h: std.os.windows.HANDLE) bool {
    const w = std.os.windows;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    var info: w.FILE.MODE.INFORMATION = undefined;
    const rc = w.ntdll.NtQueryInformationFile(h, &iosb, &info, @sizeOf(w.FILE.MODE.INFORMATION), .Mode);
    return rc == .SUCCESS and info.Mode.IO == .ASYNCHRONOUS;
}
