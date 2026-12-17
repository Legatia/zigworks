//! yieldmcp-sim: a stand-in for Kamino's API and a Solana RPC node, for
//! trying yieldmcp without money. See sim.zig.
const std = @import("std");
const sim = @import("sim.zig");

const usage =
    \\usage: yieldmcp-sim PORT
    \\
    \\Kamino's API and a Solana JSON-RPC node (at /rpc) on 127.0.0.1:PORT (0: any
    \\free port), from a ledger of its own: a USDC and a SOL reserve in Kamino's
    \\main market, a USDC reserve in a second market, two USDC Earn vaults. A
    \\wallet it hasn't seen starts with 2 SOL and 10,000 USDC. Nothing here is
    \\real money. POST /_sim/control changes products and sets faults; GET
    \\/_sim/state says what was sent (sim.zig has the details).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return bad(io);
    const port = std.fmt.parseInt(u16, args[1], 10) catch return bad(io);
    try sim.run(init.gpa, io, .{ .port = port });
    return 0;
}

fn bad(io: std.Io) u8 {
    std.Io.File.stderr().writeStreamingAll(io, usage) catch {};
    return 2;
}
