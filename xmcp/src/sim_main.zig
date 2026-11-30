//! xmcp-sim: a stand-in for X's API v2, for trying xmcp without an account.
const std = @import("std");
const sim = @import("sim.zig");

const usage =
    \\usage: xmcp-sim PORT TOKEN [--limit N] [--not-enrolled]
    \\
    \\A small business's X account (@fernhillco), with mentions, its own posts and
    \\a few other accounts, behind a stand-in for X's API v2 on 127.0.0.1:PORT
    \\(0: any free port). It answers GETs sent with TOKEN as the bearer token and
    \\refuses everything else. --limit N: answer 429 after N requests.
    \\--not-enrolled: answer every read 403 client-not-enrolled.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return bad(io);
    var opts: sim.Options = .{ .token = args[2] };
    opts.port = std.fmt.parseInt(u16, args[1], 10) catch return bad(io);
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--limit") and i + 1 < args.len) {
            i += 1;
            opts.limit = std.fmt.parseInt(u32, args[i], 10) catch return bad(io);
        } else if (std.mem.eql(u8, args[i], "--not-enrolled")) {
            opts.not_enrolled = true;
        } else return bad(io);
    }
    try sim.run(init.gpa, io, opts);
    return 0;
}

fn bad(io: std.Io) u8 {
    std.Io.File.stderr().writeStreamingAll(io, usage) catch {};
    return 2;
}
