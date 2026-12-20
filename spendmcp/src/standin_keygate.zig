//! A stand-in for `keygate checkout`, for spendmcp's tests only: it opens
//! no window and holds no card. `checkout` reads the request on standard
//! input, adds it as a line to the file STANDIN_KEYGATE_STDIN names (if
//! set), waits STANDIN_KEYGATE_MS milliseconds (200 by default) and answers
//! STANDIN_KEYGATE_ANSWER (by default {"ok":true,"outcome":"paid"}), with
//! exit 1 when that answer starts {"ok":false. `checkout status` answers
//! as STANDIN_KEYGATE_STATUS says: `none` (exit 1, the default), `open`
//! (`open 4242`, exit 0), anything else an error (nothing on standard
//! output, exit 1); `version` says what it is.
//!
//! POSIX, STANDIN_KEYGATE_ON_TERM: `close` catches SIGTERM as keygate does
//! with a window open (it stops waiting, writes "closed" to the file
//! STANDIN_KEYGATE_TERM_FILE names, then ends by the signal, with no
//! answer); `answer` does the same but answers closed before it ends by
//! the signal; `ignore` ignores it (a keygate that doesn't end when told
//! to).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

var termed: std.atomic.Value(bool) = .init(false);

fn onTerm(_: std.posix.SIG) callconv(.c) void {
    termed.store(true, .release);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const out = Io.File.stdout();
    if (args.len == 2 and eql(args[1], "version")) {
        try out.writeStreamingAll(io, "keygate 0.0.0 (spendmcp's stand-in)\n");
        return 0;
    }
    if (args.len == 3 and eql(args[1], "checkout") and eql(args[2], "status")) {
        const st = init.environ_map.get("STANDIN_KEYGATE_STATUS") orelse "none";
        if (eql(st, "open")) {
            try out.writeStreamingAll(io, "open 4242\n");
            return 0;
        }
        if (eql(st, "none")) {
            try out.writeStreamingAll(io, "none\n");
            return 1;
        }
        try Io.File.stderr().writeStreamingAll(io, "keygate: something went wrong\n");
        return 1;
    }
    if (args.len != 2 or !eql(args[1], "checkout")) {
        try Io.File.stderr().writeStreamingAll(io, "usage: spendmcp-standin-keygate checkout < request.json | checkout status | version\n");
        return 2;
    }
    const env = init.environ_map;
    const on_term = env.get("STANDIN_KEYGATE_ON_TERM") orelse "";
    if (builtin.os.tag != .windows and on_term.len > 0) {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = if (eql(on_term, "ignore")) std.posix.SIG.IGN else onTerm },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };
        std.posix.sigaction(.TERM, &act, null);
    }
    const buf = try a.alloc(u8, 2 << 20);
    var n: usize = 0;
    while (n < buf.len) {
        const got = Io.File.stdin().readStreaming(io, &.{buf[n..]}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (got == 0) break;
        n += got;
    }
    if (env.get("STANDIN_KEYGATE_STDIN")) |path| {
        const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .lock = .exclusive });
        defer f.close(io);
        const end = try f.length(io);
        try f.writePositionalAll(io, buf[0..n], end);
        try f.writePositionalAll(io, "\n", end + n);
    }
    const ms = std.fmt.parseInt(u32, env.get("STANDIN_KEYGATE_MS") orelse "200", 10) catch 200;
    var waited: u32 = 0;
    while (waited < ms and !termed.load(.acquire)) {
        const step = @min(10, ms - waited);
        io.sleep(.fromMilliseconds(step), .awake) catch {};
        waited += step;
    }
    if (termed.load(.acquire)) {
        if (env.get("STANDIN_KEYGATE_TERM_FILE")) |path| try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "closed" });
        if (eql(on_term, "answer")) try out.writeStreamingAll(io, "{\"ok\":true,\"outcome\":\"closed\"}\n");
        if (builtin.os.tag != .windows) {
            const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.TERM, &dfl, null);
            std.posix.raise(.TERM) catch {};
        }
        return 1;
    }
    const answer = env.get("STANDIN_KEYGATE_ANSWER") orelse "{\"ok\":true,\"outcome\":\"paid\"}";
    try out.writeStreamingAll(io, answer);
    try out.writeStreamingAll(io, "\n");
    return if (std.mem.startsWith(u8, answer, "{\"ok\":false")) 1 else 0;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
