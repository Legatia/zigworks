//! Whether the owner is at the computer before `keygate wallet export`
//! prints a key or `remove` removes one. A terminal alone doesn't show it:
//! a program can make a pseudo-terminal (`script -q /dev/null keygate ...`).
//!
//! - macOS: LocalAuthentication's LAPolicyDeviceOwnerAuthentication (Touch
//!   ID, a watch, or the account's password), with a reason naming the
//!   wallet and what is done. Reached through the Objective-C runtime:
//!   objc_msgSend, a block made by hand, a dispatch semaphore to wait for
//!   the answer.
//! - Windows: CredUIPromptForWindowsCredentialsW for the account's name
//!   and password, checked with LogonUserW. keygate holds the password for
//!   that moment, in buffers it wipes; it keeps it nowhere.
//! - Linux: the system has no such check, and the key is a file the user
//!   can read anyway: the terminal check is all there is.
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
        .windows => win.check(a, reason),
        // the terminal was checked before; Linux has nothing more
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

const win = struct {
    const windows = std.os.windows;
    const BOOL = windows.BOOL;
    const HANDLE = windows.HANDLE;
    const CREDUI_INFOW = extern struct {
        cbSize: u32,
        hwndParent: ?*anyopaque = null,
        pszMessageText: ?[*:0]const u16 = null,
        pszCaptionText: ?[*:0]const u16 = null,
        hbmBanner: ?*anyopaque = null,
    };
    const CREDUIWIN_GENERIC: u32 = 0x1;
    const CRED_PACK_GENERIC_CREDENTIALS: u32 = 0x4;
    const LOGON32_LOGON_INTERACTIVE: u32 = 2;
    const LOGON32_PROVIDER_DEFAULT: u32 = 0;
    extern "credui" fn CredUIPromptForWindowsCredentialsW(info: *const CREDUI_INFOW, auth_error: u32, package: *u32, in_buf: ?*const anyopaque, in_size: u32, out_buf: *?*anyopaque, out_size: *u32, save: ?*BOOL, flags: u32) callconv(.winapi) u32;
    extern "credui" fn CredPackAuthenticationBufferW(flags: u32, user: [*:0]const u16, pass: [*:0]const u16, packed_buf: ?[*]u8, packed_size: *u32) callconv(.winapi) BOOL;
    extern "credui" fn CredUnPackAuthenticationBufferW(flags: u32, buf: *const anyopaque, size: u32, user: [*]u16, user_len: *u32, domain: ?[*]u16, domain_len: ?*u32, pass: [*]u16, pass_len: *u32) callconv(.winapi) BOOL;
    extern "advapi32" fn LogonUserW(user: [*:0]const u16, domain: ?[*:0]const u16, pass: [*:0]const u16, logon_type: u32, provider: u32, token: *?HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn GetUserNameW(buf: [*]u16, len: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "ole32" fn CoTaskMemFree(pv: ?*anyopaque) callconv(.winapi) void;

    fn wipe16(b: []u16) void {
        std.crypto.secureZero(u16, b);
    }

    fn check(a: Allocator, reason: []const u8) wallets.Allowed {
        var me: [257]u16 = undefined;
        var me_len: u32 = me.len;
        if (GetUserNameW(&me, &me_len) == .FALSE or me_len == 0) return .{ .no = "the account's name couldn't be read" };
        const me_z: [:0]const u16 = me[0 .. me_len - 1 :0];
        const msg = std.unicode.utf8ToUtf16LeAllocZ(a, std.fmt.allocPrint(a, "keygate wants to {s}. Enter your Windows password to go on.", .{reason}) catch return .{ .no = "out of memory" }) catch return .{ .no = "out of memory" };
        const caption = std.unicode.utf8ToUtf16LeStringLiteral("keygate");
        const info: CREDUI_INFOW = .{ .cbSize = @sizeOf(CREDUI_INFOW), .pszMessageText = msg.ptr, .pszCaptionText = caption };
        // the account's name filled in
        var in_size: u32 = 0;
        const empty = std.unicode.utf8ToUtf16LeStringLiteral("");
        _ = CredPackAuthenticationBufferW(CRED_PACK_GENERIC_CREDENTIALS, me_z.ptr, empty, null, &in_size);
        const in_buf = a.alloc(u8, in_size) catch return .{ .no = "out of memory" };
        if (CredPackAuthenticationBufferW(CRED_PACK_GENERIC_CREDENTIALS, me_z.ptr, empty, in_buf.ptr, &in_size) == .FALSE) return .{ .no = "the account's name couldn't be put in the prompt" };
        var package: u32 = 0;
        var out: ?*anyopaque = null;
        var out_size: u32 = 0;
        const rc = CredUIPromptForWindowsCredentialsW(&info, 0, &package, in_buf.ptr, in_size, &out, &out_size, null, CREDUIWIN_GENERIC);
        if (rc != 0 or out == null) return .{ .no = "the owner's check was cancelled" };
        defer {
            std.crypto.secureZero(u8, @as([*]u8, @ptrCast(out.?))[0..out_size]);
            CoTaskMemFree(out);
        }
        var user: [514]u16 = undefined;
        var user_len: u32 = user.len;
        var pass: [514]u16 = undefined;
        var pass_len: u32 = pass.len;
        defer wipe16(&pass);
        if (CredUnPackAuthenticationBufferW(CRED_PACK_GENERIC_CREDENTIALS, out.?, out_size, &user, &user_len, null, null, &pass, &pass_len) == .FALSE or user_len == 0 or pass_len == 0)
            return .{ .no = "the owner's check gave no name and password" };
        // only this account: "name" or "DOMAIN\name"
        const typed = user[0 .. user_len - 1];
        const bare = if (std.mem.lastIndexOfScalar(u16, typed, '\\')) |i| typed[i + 1 ..] else typed;
        if (!eqlIgnoreCase16(bare, me_z)) return .{ .no = "that is another account than the one keygate runs as" };
        user[user_len - 1] = 0;
        pass[pass_len - 1] = 0;
        var token: ?HANDLE = null;
        const ok = LogonUserW(@ptrCast(&user), null, @ptrCast(&pass), LOGON32_LOGON_INTERACTIVE, LOGON32_PROVIDER_DEFAULT, &token);
        if (token) |t| _ = CloseHandle(t);
        return if (ok != .FALSE) .yes else .{ .no = "Windows didn't take that password" };
    }

    fn eqlIgnoreCase16(x: []const u16, y: []const u16) bool {
        if (x.len != y.len) return false;
        for (x, y) |p, q| {
            const lp = if (p >= 'A' and p <= 'Z') p + 32 else p;
            const lq = if (q >= 'A' and q <= 'Z') q + 32 else q;
            if (lp != lq) return false;
        }
        return true;
    }
};
