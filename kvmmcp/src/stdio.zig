//! Standard output. On Windows the handle a parent passes may be open for
//! overlapped I/O (a pipe from Git's bash is; an MCP client's may be). The
//! standard library writes every standard handle as a synchronous one and
//! stops the program when a write is left pending, which a full pipe does.
//! Such a handle is written here with an event, waiting for each write.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub fn writeOut(io: Io, bytes: []const u8) !void {
    const out = Io.File.stdout();
    if (builtin.os.tag == .windows) {
        if (!win.synchronous(out.handle)) return win.writeOverlapped(out.handle, bytes);
    }
    return out.writeStreamingAll(io, bytes);
}

const win = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const ntdll = windows.ntdll;

    // FILE_MODE_INFORMATION flags (wdm.h)
    const sync_io_alert: u32 = 0x10;
    const sync_io_nonalert: u32 = 0x20;
    // EVENT_ALL_ACCESS
    const event_all_access: u32 = 0x1F0003;
    // FILE_WRITE_TO_END_OF_FILE: ignored by pipes, an append for a file
    const to_end: windows.LARGE_INTEGER = -1;

    var event: ?windows.HANDLE = null;

    /// Whether the handle was opened for synchronous I/O. When that cannot
    /// be told, it is taken as synchronous, as the standard library does.
    fn synchronous(h: windows.HANDLE) bool {
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var mode: u32 = 0;
        if (ntdll.NtQueryInformationFile(h, &iosb, &mode, @sizeOf(u32), .Mode) != .SUCCESS) return true;
        return mode & (sync_io_alert | sync_io_nonalert) != 0;
    }

    fn writeOverlapped(h: windows.HANDLE, bytes: []const u8) !void {
        if (event == null) {
            var e: windows.HANDLE = undefined;
            if (ntdll.NtCreateEvent(&e, @bitCast(event_all_access), null, .Synchronization, .FALSE) != .SUCCESS) return error.SystemResources;
            event = e;
        }
        var at: usize = 0;
        var idle: u32 = 0;
        while (at < bytes.len) {
            var iosb: windows.IO_STATUS_BLOCK = undefined;
            const n: u32 = @intCast(@min(bytes.len - at, 1 << 20));
            // the event is cleared by the call and set when the write is done
            var status = ntdll.NtWriteFile(h, event, null, null, &iosb, bytes[at..].ptr, n, &to_end, null);
            if (status == .PENDING) {
                _ = ntdll.NtWaitForSingleObject(event.?, .FALSE, null);
                status = iosb.u.Status;
            }
            switch (status) {
                .SUCCESS => {},
                .PIPE_BROKEN, .PIPE_CLOSING => return error.BrokenPipe,
                else => return error.Unexpected,
            }
            if (iosb.Information == 0) {
                // a pipe in non-blocking mode that is full: wait a millisecond
                idle += 1;
                if (idle > 60_000) return error.WouldBlock;
                const ms: windows.LARGE_INTEGER = -10_000;
                _ = ntdll.NtDelayExecution(.FALSE, &ms);
                continue;
            }
            idle = 0;
            at += iosb.Information;
        }
    }
} else struct {};
