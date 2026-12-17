//! Whether the owner is at the computer before `keygate wallet export`
//! prints a key or `remove` removes one. A terminal alone doesn't show it:
//! a program can make a pseudo-terminal (`script -q /dev/null keygate ...`).
//!
//! - macOS: LocalAuthentication's LAPolicyDeviceOwnerAuthentication (Touch
//!   ID, a watch, or the account's password), with a reason naming the
//!   wallet and what is done. Reached through the Objective-C runtime:
//!   objc_msgSend, a block made by hand, a dispatch semaphore to wait for
//!   the answer.
//! - Windows and Linux: the system offers keygate no such check. A
//!   password prompt keygate drew itself would be no help: on Windows it
//!   isn't on a secure desktop, so any program running as the user could
//!   read the password typed into it, and such a program can take the key
//!   from the Credential Manager with no prompt anyway; on Linux the key
//!   is a file the user can read. The terminal check and the name or
//!   address typed again are all there is.
//!
//! In a -Dtest-paths build (the tests and smoke scripts) no system check
//! is ever made: `check` says yes only when KEYGATE_TEST_PRESENCE is 1.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const wallets = @import("wallets.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The check keygate makes: the system's, or the stand-in of a test build.
pub fn presence(env: *const std.process.Environ.Map) wallets.Presence {
    if (build_options.test_paths) return .{ .ptr = @constCast(env), .check = testCheck };
    return .{ .check = systemCheck };
}

fn testCheck(ptr: ?*anyopaque, _: Allocator, _: Io, _: []const u8) wallets.Allowed {
    const env: *const std.process.Environ.Map = @ptrCast(@alignCast(ptr.?));
    const v = env.get("KEYGATE_TEST_PRESENCE") orelse "";
    return if (std.mem.eql(u8, v, "1")) .yes else .{ .no = "the owner's check said no (a test build: KEYGATE_TEST_PRESENCE isn't 1)" };
}

fn systemCheck(_: ?*anyopaque, a: Allocator, io: Io, reason: []const u8) wallets.Allowed {
    _ = io;
    return switch (builtin.os.tag) {
        .macos => mac.check(a, reason),
        // the terminal was checked before; Windows and Linux have nothing more
        else => .yes,
    };
}

const mac = struct {
    const Id = ?*anyopaque;
    const Sel = ?*anyopaque;
    extern "objc" fn objc_getClass(name: [*:0]const u8) Id;
    extern "objc" fn sel_registerName(name: [*:0]const u8) Sel;
    extern "objc" fn objc_msgSend() void;
    extern "c" fn dispatch_semaphore_create(value: isize) ?*anyopaque;
    extern "c" fn dispatch_semaphore_wait(sem: ?*anyopaque, timeout: u64) isize;
    extern "c" fn dispatch_semaphore_signal(sem: ?*anyopaque) isize;
    extern "c" fn dispatch_release(obj: ?*anyopaque) void;
    extern "c" var _NSConcreteStackBlock: [32]usize;

    /// LAPolicy.deviceOwnerAuthentication
    const policy_device_owner: isize = 2;
    const forever: u64 = std.math.maxInt(u64);

    fn send0(obj: Id, sel: [*:0]const u8) Id {
        const f: *const fn (Id, Sel) callconv(.c) Id = @ptrCast(&objc_msgSend);
        return f(obj, sel_registerName(sel));
    }

    fn sendStr(obj: Id, sel: [*:0]const u8, s: [*:0]const u8) Id {
        const f: *const fn (Id, Sel, [*:0]const u8) callconv(.c) Id = @ptrCast(&objc_msgSend);
        return f(obj, sel_registerName(sel), s);
    }

    const Descriptor = extern struct { reserved: c_ulong, size: c_ulong };

    /// A block ^(BOOL success, NSError *error), with what it captured.
    const Block = extern struct {
        isa: ?*anyopaque,
        flags: c_int,
        reserved: c_int,
        invoke: *const fn (*Block, bool, ?*anyopaque) callconv(.c) void,
        descriptor: *const Descriptor,
        sem: ?*anyopaque,
        result: *std.atomic.Value(u8),
    };

    const descriptor: Descriptor = .{ .reserved = 0, .size = @sizeOf(Block) };

    fn reply(b: *Block, success: bool, err: ?*anyopaque) callconv(.c) void {
        _ = err;
        b.result.store(if (success) 1 else 2, .release);
        _ = dispatch_semaphore_signal(b.sem);
    }

    fn check(a: Allocator, reason: []const u8) wallets.Allowed {
        const text = std.fmt.allocPrintSentinel(a, "keygate wants to {s}", .{reason}, 0) catch return .{ .no = "out of memory" };
        const cls = objc_getClass("LAContext") orelse return .{ .no = "macOS's LocalAuthentication isn't there" };
        const ctx = send0(send0(cls, "alloc"), "init") orelse return .{ .no = "macOS's LocalAuthentication couldn't be used" };
        defer _ = send0(ctx, "release");
        const ns = sendStr(objc_getClass("NSString"), "stringWithUTF8String:", text.ptr) orelse return .{ .no = "the reason couldn't be made" };
        const sem = dispatch_semaphore_create(0) orelse return .{ .no = "a semaphore couldn't be made" };
        defer dispatch_release(sem);
        var result: std.atomic.Value(u8) = .init(0);
        var block: Block = .{
            .isa = @ptrCast(&_NSConcreteStackBlock),
            .flags = 0,
            .reserved = 0,
            .invoke = reply,
            .descriptor = &descriptor,
            .sem = sem,
            .result = &result,
        };
        const evaluate: *const fn (Id, Sel, isize, Id, *Block) callconv(.c) void = @ptrCast(&objc_msgSend);
        evaluate(ctx, sel_registerName("evaluatePolicy:localizedReason:reply:"), policy_device_owner, ns, &block);
        _ = dispatch_semaphore_wait(sem, forever);
        return if (result.load(.acquire) == 1) .yes else .{ .no = "the owner's check (Touch ID or the account's password) was cancelled or failed" };
    }
};
