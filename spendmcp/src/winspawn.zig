//! Windows: `keygate checkout` started outside the job spendmcp may be in
//! (harness puts each MCP server in a job and ends the job when it stops
//! the server). Its window then stays when spendmcp is ended; keygate's
//! answer is lost, its log has the outcome. std.process.spawn has no way to
//! ask for CREATE_BREAKAWAY_FROM_JOB, so the process is made here, with a
//! pipe for its standard input and one for its standard output (its
//! standard error is NUL), those its only inherited handles. A job that
//! doesn't let processes leave it (Windows answers access denied) gets
//! keygate in it as before.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const windows = std.os.windows;

const is_windows = builtin.os.tag == .windows;

/// `"program" checkout` started outside spendmcp's job where Windows
/// allows it; `env` null: spendmcp's own environment.
pub fn spawnDetached(io: Io, a: std.mem.Allocator, program: []const u8, args: []const []const u8, env: ?*const std.process.Environ.Map) !std.process.Child {
    if (!is_windows) return error.Unsupported;
    var line: std.ArrayList(u8) = .empty;
    try line.print(a, "\"{s}\"", .{program});
    for (args) |x| try line.print(a, " {s}", .{x});
    const cmd = try std.unicode.utf8ToUtf16LeAllocZ(a, line.items);
    const block: ?[]u16 = if (env) |m| try envBlock(a, m) else null;

    const in = try Pipe.open();
    errdefer in.write.close(io);
    defer in.read.close(io);
    const out = try Pipe.open();
    errdefer out.read.close(io);
    defer out.write.close(io);
    var sa: win.SECURITY_ATTRIBUTES = .{ .length = @sizeOf(win.SECURITY_ATTRIBUTES), .descriptor = null, .inherit = .TRUE };
    const nul = win.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), win.GENERIC_READ | win.GENERIC_WRITE, 3, &sa, win.OPEN_EXISTING, 0, null);
    if (nul == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
    defer windows.CloseHandle(nul);
    for ([_]windows.HANDLE{ in.read.handle, out.write.handle }) |h| {
        if (!win.SetHandleInformation(h, win.HANDLE_FLAG_INHERIT, win.HANDLE_FLAG_INHERIT).toBool()) return error.Unexpected;
    }
    var handles = [3]windows.HANDLE{ in.read.handle, out.write.handle, nul };

    var size: usize = 0;
    _ = win.InitializeProcThreadAttributeList(null, 1, 0, &size);
    const list = try a.alignedAlloc(u8, .of(usize), size);
    if (!win.InitializeProcThreadAttributeList(list.ptr, 1, 0, &size).toBool()) return error.Unexpected;
    defer win.DeleteProcThreadAttributeList(list.ptr);
    if (!win.UpdateProcThreadAttribute(list.ptr, 0, win.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &handles, @sizeOf(@TypeOf(handles)), null, null).toBool()) return error.Unexpected;

    var si: win.STARTUPINFOEXW = std.mem.zeroes(win.STARTUPINFOEXW);
    si.si.cb = @sizeOf(win.STARTUPINFOEXW);
    si.si.dwFlags = win.STARTF_USESTDHANDLES;
    si.si.hStdInput = in.read.handle;
    si.si.hStdOutput = out.write.handle;
    si.si.hStdError = nul;
    si.attribute_list = list.ptr;
    var pi: win.PROCESS_INFORMATION = undefined;
    const base = win.EXTENDED_STARTUPINFO_PRESENT | win.CREATE_NO_WINDOW | win.CREATE_UNICODE_ENVIRONMENT;
    const env_ptr: ?*anyopaque = if (block) |b| @ptrCast(b.ptr) else null;
    if (!win.CreateProcessW(null, cmd, null, null, .TRUE, base | win.CREATE_BREAKAWAY_FROM_JOB, env_ptr, null, &si, &pi).toBool()) {
        // in a job that keeps its processes: started in it after all
        if (win.GetLastError() != 5 or !win.CreateProcessW(null, cmd, null, null, .TRUE, base, env_ptr, null, &si, &pi).toBool()) {
            return switch (win.GetLastError()) {
                5 => error.AccessDenied,
                2, 3, 267 => error.FileNotFound,
                else => error.Unexpected,
            };
        }
    }
    return .{
        .id = pi.process,
        .thread_handle = pi.thread,
        .stdin = in.write,
        .stdout = out.read,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}

/// KEY=VALUE\0...\0\0 in UTF-16, sorted by name as Windows keeps one.
fn envBlock(a: std.mem.Allocator, m: *const std.process.Environ.Map) ![]u16 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = m.iterator();
    while (it.next()) |e| try names.append(a, e.key_ptr.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(x, y);
        }
    }.lt);
    var out: std.ArrayList(u16) = .empty;
    for (names.items) |n| {
        const l = try std.fmt.allocPrint(a, "{s}={s}", .{ n, m.get(n).? });
        try out.appendSlice(a, try std.unicode.utf8ToUtf16LeAlloc(a, l));
        try out.append(a, 0);
    }
    if (names.items.len == 0) try out.append(a, 0);
    try out.append(a, 0);
    return out.items;
}

const Pipe = struct {
    read: Io.File,
    write: Io.File,

    fn open() !Pipe {
        var r: windows.HANDLE = undefined;
        var w: windows.HANDLE = undefined;
        if (!win.CreatePipe(&r, &w, null, 0).toBool()) return error.Unexpected;
        return .{ .read = .{ .handle = r, .flags = .{ .nonblocking = false } }, .write = .{ .handle = w, .flags = .{ .nonblocking = false } } };
    }
};

const win = struct {
    const PROC_THREAD_ATTRIBUTE_HANDLE_LIST: usize = 0x20002;
    const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x00080000;
    const CREATE_NO_WINDOW: u32 = 0x08000000;
    const CREATE_UNICODE_ENVIRONMENT: u32 = 0x400;
    const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x01000000;
    const STARTF_USESTDHANDLES: u32 = 0x100;
    const HANDLE_FLAG_INHERIT: u32 = 0x1;
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;

    const SECURITY_ATTRIBUTES = extern struct { length: u32, descriptor: ?*anyopaque, inherit: windows.BOOL };
    const STARTUPINFOW = extern struct {
        cb: u32,
        lpReserved: ?[*:0]u16,
        lpDesktop: ?[*:0]u16,
        lpTitle: ?[*:0]u16,
        dwX: u32,
        dwY: u32,
        dwXSize: u32,
        dwYSize: u32,
        dwXCountChars: u32,
        dwYCountChars: u32,
        dwFillAttribute: u32,
        dwFlags: u32,
        wShowWindow: u16,
        cbReserved2: u16,
        lpReserved2: ?*u8,
        hStdInput: ?windows.HANDLE,
        hStdOutput: ?windows.HANDLE,
        hStdError: ?windows.HANDLE,
    };
    const STARTUPINFOEXW = extern struct { si: STARTUPINFOW, attribute_list: ?*anyopaque };
    const PROCESS_INFORMATION = extern struct { process: windows.HANDLE, thread: windows.HANDLE, pid: u32, tid: u32 };

    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn CreatePipe(read: *windows.HANDLE, write: *windows.HANDLE, attributes: ?*anyopaque, size: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: u32, flags: u32, size: *usize) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: u32, attribute: usize, value: *const anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: windows.BOOL, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *win.STARTUPINFOEXW, pi: *win.PROCESS_INFORMATION) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetHandleInformation(h: windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*win.SECURITY_ATTRIBUTES, disposition: u32, flags: u32, template: ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
};
