//! Who signs for yieldmcp. yieldmcp holds no key: keygate does. Its address
//! comes from `keygate wallet address NAME`, and each signature from
//! `keygate wallet sign NAME` (one JSON request on standard input, one
//! answer on standard output; keygate's wallet/signreq.zig), after keygate
//! has checked the transaction itself. `Signer` is the interface the run
//! uses; `Keygate` is the one main makes. (The unit tests make an
//! in-process one of their own, in run.zig's tests.)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wallet = @import("wallet");
const sol = wallet.solana;
const verify = wallet.verify;
const signreq = wallet.signreq;
const Pubkey = sol.Pubkey;

pub const Error = error{OutOfMemory};

pub const Found = union(enum) {
    /// What answered, in a few words.
    ok: []const u8,
    failed: []const u8,
};

pub const Address = union(enum) {
    ok: Pubkey,
    failed: []const u8,
};

pub const Answer = union(enum) {
    signed: struct { signature: [64]u8, raw: []u8 },
    /// The signer checked it and said no.
    refused: []const u8,
    /// The signer couldn't be asked, or its answer wasn't one.
    failed: []const u8,
};

pub const Signer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        found: *const fn (ptr: *anyopaque, a: Allocator) Error!Found,
        address: *const fn (ptr: *anyopaque, a: Allocator) Error!Address,
        sign: *const fn (ptr: *anyopaque, a: Allocator, raw: []const u8, req: verify.Request) Error!Answer,
    };

    pub fn found(s: Signer, a: Allocator) Error!Found {
        return s.vtable.found(s.ptr, a);
    }

    pub fn address(s: Signer, a: Allocator) Error!Address {
        return s.vtable.address(s.ptr, a);
    }

    /// `raw`, unsigned, signed; `req` is what was asked (its wallet and
    /// limits are not sent: keygate has its own).
    pub fn sign(s: Signer, a: Allocator, raw: []const u8, req: verify.Request) Error!Answer {
        return s.vtable.sign(s.ptr, a, raw, req);
    }
};

/// keygate, run once per question.
pub const Keygate = struct {
    io: Io,
    /// keygate's program: a path, or a name on PATH.
    program: []const u8,
    /// The wallet's name in keygate.
    wallet: []const u8,
    /// How long keygate may take to answer (a signature reads lookup
    /// tables and simulates over its RPC).
    timeout_s: i64 = 120,

    pub fn signer(k: *Keygate) Signer {
        return .{ .ptr = k, .vtable = &.{ .found = found, .address = address, .sign = sign } };
    }

    const Ran = struct { code: ?u8, out: []const u8, err: []const u8 };

    /// keygate run with `args`, `input` on its standard input; null when it
    /// couldn't be run, with `why` said.
    fn run(k: *Keygate, a: Allocator, args: []const []const u8, input: []const u8, why: *[]const u8) Error!?Ran {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, k.program);
        try argv.appendSlice(a, args);
        var child = std.process.spawn(k.io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |e| {
            why.* = try std.fmt.allocPrint(a, "keygate ({s}) can't be run: {s}", .{ k.program, @errorName(e) });
            return null;
        };
        defer child.kill(k.io);
        // a request is a few kilobytes: it fits in the pipe before keygate reads it
        child.stdin.?.writeStreamingAll(k.io, input) catch {};
        child.stdin.?.close(k.io);
        child.stdin = null;

        var mbuf: Io.File.MultiReader.Buffer(2) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(a, k.io, mbuf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(k.timeout_s), .clock = .awake } };
        while (mr.fill(64, timeout)) |_| {
            if (mr.reader(0).buffered().len > 64 * 1024 or mr.reader(1).buffered().len > 64 * 1024) {
                why.* = "keygate's answer is longer than any answer it gives";
                return null;
            }
        } else |e| switch (e) {
            error.EndOfStream => {},
            error.Timeout => {
                why.* = try std.fmt.allocPrint(a, "keygate didn't answer within {d} seconds", .{k.timeout_s});
                return null;
            },
            else => {
                why.* = try std.fmt.allocPrint(a, "keygate's answer couldn't be read: {s}", .{@errorName(e)});
                return null;
            },
        }
        mr.checkAnyError() catch |e| {
            why.* = try std.fmt.allocPrint(a, "keygate's answer couldn't be read: {s}", .{@errorName(e)});
            return null;
        };
        const term = child.wait(k.io) catch |e| {
            why.* = try std.fmt.allocPrint(a, "keygate's end couldn't be read: {s}", .{@errorName(e)});
            return null;
        };
        const out = try a.dupe(u8, mr.reader(0).buffered());
        const err = try a.dupe(u8, mr.reader(1).buffered());
        return .{ .code = switch (term) {
            .exited => |c| c,
            else => null,
        }, .out = out, .err = err };
    }

    fn firstLine(s: []const u8) []const u8 {
        const t = std.mem.trim(u8, s, " \t\r\n");
        const nl = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
        const line = std.mem.trim(u8, t[0..nl], " \t\r");
        return if (line.len > 300) line[0..300] else line;
    }

    fn found(ptr: *anyopaque, a: Allocator) Error!Found {
        const k: *Keygate = @ptrCast(@alignCast(ptr));
        var why: []const u8 = "";
        const r = (try k.run(a, &.{"version"}, "", &why)) orelse return .{ .failed = why };
        if (r.code != 0 or !std.mem.startsWith(u8, r.out, "keygate ")) return .{ .failed = try std.fmt.allocPrint(a, "{s} isn't keygate (keygate version didn't answer)", .{k.program}) };
        return .{ .ok = try std.fmt.allocPrint(a, "{s} at {s}", .{ firstLine(r.out), k.program }) };
    }

    fn address(ptr: *anyopaque, a: Allocator) Error!Address {
        const k: *Keygate = @ptrCast(@alignCast(ptr));
        var why: []const u8 = "";
        const r = (try k.run(a, &.{ "wallet", "address", k.wallet }, "", &why)) orelse return .{ .failed = why };
        if (r.code != 0) return .{ .failed = try std.fmt.allocPrint(a, "keygate has no wallet {s}: {s}", .{ k.wallet, firstLine(r.err) }) };
        const key = Pubkey.parse(firstLine(r.out)) catch return .{ .failed = try std.fmt.allocPrint(a, "keygate wallet address {s} didn't answer an address", .{k.wallet}) };
        return .{ .ok = key };
    }

    fn sign(ptr: *anyopaque, a: Allocator, raw: []const u8, req: verify.Request) Error!Answer {
        const k: *Keygate = @ptrCast(@alignCast(ptr));
        var why: []const u8 = "";
        const request = try signreq.encode(a, raw, req);
        const r = (try k.run(a, &.{ "wallet", "sign", k.wallet }, request, &why)) orelse return .{ .failed = why };
        return switch (try signreq.parseAnswer(a, r.out)) {
            .signed => |s| .{ .signed = .{ .signature = s.signature, .raw = s.raw } },
            .refused => |w| .{ .refused = w },
            .bad => .{ .failed = try std.fmt.allocPrint(a, "keygate wallet sign gave no answer (exit {?d}): {s}", .{ r.code, firstLine(r.err) }) },
        };
    }
};

/// Whether `signed` is `asked` signed by `wallet`, and nothing else: the
/// same message byte for byte, one signature, the wallet's, valid.
pub fn sameSigned(a: Allocator, asked: []const u8, signed: []const u8, signature: [64]u8, w: Pubkey) bool {
    const x = sol.decodeTransaction(a, asked) catch return false;
    const y = sol.decodeTransaction(a, signed) catch return false;
    if (!std.mem.eql(u8, x.message_bytes, y.message_bytes)) return false;
    if (y.signatures.len != 1 or !std.mem.eql(u8, &y.signatures[0], &signature)) return false;
    return sol.verifySignature(w, y.message_bytes, signature);
}
