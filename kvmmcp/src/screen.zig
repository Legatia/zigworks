//! One frame of a machine's screen: the owner's command is run, with a
//! time limit, and what it writes to its standard output is the frame.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const image = @import("image.zig");

/// A frame is at most this many bytes.
pub const max_bytes = 16 << 20;

pub const Shot = struct { bytes: []const u8, size: image.Size };

pub const Result = union(enum) {
    shot: Shot,
    /// Why there is no frame, for the owner and the agent. It holds none of
    /// the command's own output.
    problem: []const u8,
};

/// Gets frames. The real one runs the command; tests have their own.
pub const Grabber = struct {
    ctx: *anyopaque,
    grabFn: *const fn (ctx: *anyopaque, a: Allocator, m: *const config.Machine) Allocator.Error!Result,

    pub fn grab(g: Grabber, a: Allocator, m: *const config.Machine) Allocator.Error!Result {
        return g.grabFn(g.ctx, a, m);
    }
};

pub const Command = struct {
    io: Io,

    pub fn grabber(c: *Command) Grabber {
        return .{ .ctx = c, .grabFn = grabFn };
    }

    fn grabFn(ctx: *anyopaque, a: Allocator, m: *const config.Machine) Allocator.Error!Result {
        const c: *Command = @ptrCast(@alignCast(ctx));
        return run(a, c.io, m.screen, m.screen_timeout_s);
    }
};

/// Everything is allocated in `a`, which should be an arena.
pub fn run(a: Allocator, io: Io, argv: []const []const u8, timeout_s: u32) Allocator.Error!Result {
    const r = std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_bytes),
        .stderr_limit = .limited(64 << 10),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } },
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => .{ .problem = try std.fmt.allocPrint(a, "the screen command did not finish within {d} s and was stopped", .{timeout_s}) },
        error.StreamTooLong => .{ .problem = "the screen command wrote more than a frame may hold (16 MB, or 64 KB of messages)" },
        else => .{ .problem = try std.fmt.allocPrint(a, "the screen command could not be run ({s})", .{@errorName(e)}) },
    };
    switch (r.term) {
        .exited => |code| if (code != 0) return .{ .problem = try std.fmt.allocPrint(a, "the screen command ended with code {d}", .{code}) },
        else => return .{ .problem = "the screen command was ended by a signal" },
    }
    return check(r.stdout);
}

/// Whether what a command wrote is a frame.
pub fn check(bytes: []const u8) Result {
    if (bytes.len == 0) return .{ .problem = "the screen command wrote nothing" };
    const size = image.sniff(bytes) orelse return .{ .problem = "the screen command did not write a PNG or JPEG" };
    return .{ .shot = .{ .bytes = bytes, .size = size } };
}

const testing = std.testing;

test "what_a_command_wrote_is_a_frame_or_a_reason" {
    const png = try image.testPng(testing.allocator, 64, 48);
    defer testing.allocator.free(png);
    const ok = check(png);
    try testing.expectEqual(@as(u32, 64), ok.shot.size.width);
    try testing.expectEqual(@as(u32, 48), ok.shot.size.height);
    try testing.expectEqualStrings("the screen command wrote nothing", check("").problem);
    try testing.expectEqualStrings("the screen command did not write a PNG or JPEG", check("ffmpeg: no such device\n").problem);
}

test "a_command_that_is_not_there_is_a_reason_not_a_crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const r = try run(arena_state.allocator(), testing.io, &.{"kvmmcp-no-such-command-anywhere"}, 5);
    try testing.expect(std.mem.indexOf(u8, r.problem, "could not be run") != null);
}
