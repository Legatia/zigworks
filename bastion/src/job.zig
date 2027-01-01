//! Windows: a job object for the server bastion starts, so that the
//! server and every program it starts end together, and end when bastion
//! does (the job's handle closes with it).
//!
//! The server is created suspended, put in the job, and only then let
//! run: nothing it starts can be outside the job. Elsewhere a process
//! group does this, and `Job` is empty.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const is_windows = builtin.os.tag == .windows;

pub const Job = struct {
    handle: if (is_windows) ?windows.HANDLE else void = if (is_windows) null else {},

    /// A job that ends all its processes when it is terminated or closed.
    /// Without one (Windows refused) a server still runs; then only the
    /// server itself can be ended.
    pub fn create() Job {
        if (!is_windows) return .{};
        const h = win.CreateJobObjectW(null, null) orelse return .{};
        var info: win.ExtendedLimit = .{};
        info.basic.limit_flags = win.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!win.SetInformationJobObject(h, win.JobObjectExtendedLimitInformation, &info, @sizeOf(win.ExtendedLimit)).toBool()) {
            windows.CloseHandle(h);
            return .{};
        }
        return .{ .handle = h };
    }

    /// Puts `child`, started with `.start_suspended = true`, in the job
    /// and lets it run. If it can't go in the job it runs anyway, and the
    /// job is let go.
    pub fn adopt(j: *Job, child: *const std.process.Child) void {
        if (!is_windows) return;
        if (j.handle) |h| {
            if (!win.AssignProcessToJobObject(h, child.id.?).toBool()) {
                windows.CloseHandle(h);
                j.handle = null;
            }
        }
        _ = win.ResumeThread(child.thread_handle);
    }

    /// Ends every process in the job; without a job, `process` alone.
    /// Safe from any thread, as often as needed.
    pub fn kill(j: *const Job, process: std.process.Child.Id) void {
        if (!is_windows) return;
        if (j.handle) |h| {
            _ = win.TerminateJobObject(h, 1);
        } else _ = win.TerminateProcess(process, 1);
    }
};

const win = struct {
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
    const JobObjectExtendedLimitInformation: c_int = 9;

    const BasicLimit = extern struct {
        per_process_user_time_limit: i64 = 0,
        per_job_user_time_limit: i64 = 0,
        limit_flags: u32 = 0,
        minimum_working_set_size: usize = 0,
        maximum_working_set_size: usize = 0,
        active_process_limit: u32 = 0,
        affinity: usize = 0,
        priority_class: u32 = 0,
        scheduling_class: u32 = 0,
    };

    const IoCounters = extern struct {
        read_operations: u64 = 0,
        write_operations: u64 = 0,
        other_operations: u64 = 0,
        read_bytes: u64 = 0,
        write_bytes: u64 = 0,
        other_bytes: u64 = 0,
    };

    const ExtendedLimit = extern struct {
        basic: BasicLimit = .{},
        io: IoCounters = .{},
        process_memory_limit: usize = 0,
        job_memory_limit: usize = 0,
        peak_process_memory_used: usize = 0,
        peak_job_memory_used: usize = 0,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, code: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateProcess(process: windows.HANDLE, code: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) u32;
};
