//! The checkout test pages (checkout/testpage.zig) as a program, for the
//! smoke tests: prints "SHOP PROVIDER ATTACKER" (the three ports) and
//! serves until it is ended.
const std = @import("std");
const testpage = @import("checkout/testpage.zig");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const s = try testpage.Server.start(std.heap.smp_allocator, io);
    defer s.stop();
    var pbuf: [32]u8 = undefined;
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&pbuf, "{d} {d} {d}\n", .{ s.shop, s.provider, s.attacker }));
    while (true) io.sleep(.fromSeconds(3600), .awake) catch {};
}
