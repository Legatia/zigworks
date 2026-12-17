//! keygate-standin: a stand-in Solana RPC on 127.0.0.1 for the smoke tests
//! (wallet/standin.zig). Prints its port, then serves until it is stopped.
const std = @import("std");
const standin = @import("wallet").standin;

pub fn main(init: std.process.Init) !void {
    const s = try standin.start(std.heap.smp_allocator, init.io, 0);
    var buf: [16]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buf, "{d}\n", .{s.port}));
    while (true) init.io.sleep(.fromSeconds(3600), .awake) catch {};
}
