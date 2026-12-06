//! Why the last screen capture could not run, as a sentence for the user.
const std = @import("std");

var buf: [400]u8 = undefined;
var len: usize = 0;

/// Keeps the reason and returns error.Problem.
pub fn set(comptime fmt: []const u8, args: anytype) error{Problem} {
    const s = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        @memcpy(buf[buf.len - 3 ..], "...");
        break :blk buf[0..];
    };
    len = s.len;
    return error.Problem;
}

pub fn text() []const u8 {
    return buf[0..len];
}

pub fn clear() void {
    len = 0;
}
