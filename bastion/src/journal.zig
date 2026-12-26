//! The log: one JSON line for each thing the gate decided or saw, in
//! log.jsonl of the state folder. A call's arguments are in it as their
//! size and the beginning of their digest; their text only where the
//! server's section says `log = arguments`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Event = struct {
    time: []const u8 = "",
    server: []const u8 = "",
    /// "call", "answer", "held", "dropped", "refused", "start", "pins",
    /// "alarm" (a call that walked into a trap), "cleared".
    event: []const u8,
    /// A tool's name, or a method's for what is no tool call.
    tool: ?[]const u8 = null,
    /// Of a call: allowed, approved (by the owner's yes), asked, denied,
    /// held (its tool is), unknown (no tool of that name was shown),
    /// trapped.
    result: ?[]const u8 = null,
    /// The line of the rules file that decided; none: the default did.
    rule: ?usize = null,
    /// The code a call waits under.
    code: ?[]const u8 = null,
    digest: ?[]const u8 = null,
    size: ?usize = null,
    arguments: ?[]const u8 = null,
    is_error: ?bool = null,
    bytes: ?usize = null,
    ms: ?u64 = null,
    note: ?[]const u8 = null,
};

pub const Log = struct {
    file: Io.File,
    mutex: Io.Mutex = .init,

    pub fn open(io: Io, path: []const u8) !Log {
        // the owner's alone, as the folders beside it (state.zig)
        if (std.fs.path.dirname(path)) |d| _ = try Io.Dir.cwd().createDirPathStatus(io, d, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700));
        const f = try Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .truncate = false,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
        });
        return .{ .file = f };
    }

    pub fn close(l: *Log, io: Io) void {
        l.file.close(io);
    }

    /// One line; what can't be written is not (the gate goes on).
    pub fn write(l: *Log, io: Io, gpa: Allocator, e: Event) void {
        const body = std.json.Stringify.valueAlloc(gpa, e, .{ .emit_null_optional_fields = false }) catch return;
        defer gpa.free(body);
        const line = std.mem.concat(gpa, u8, &.{ body, "\n" }) catch return;
        defer gpa.free(line);
        l.writeBytes(io, line) catch {};
    }

    /// Added at the file's end, under the file's lock (several gates
    /// write one log); on a line of its own when the last one was cut
    /// short.
    fn writeBytes(l: *Log, io: Io, bytes: []const u8) !void {
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        try l.file.lock(io, .exclusive);
        defer l.file.unlock(io);
        var at = try l.file.length(io);
        if (at > 0) {
            var last: [1]u8 = undefined;
            if (try l.file.readPositionalAll(io, &last, at - 1) == 1 and last[0] != '\n') {
                try l.file.writePositionalAll(io, "\n", at);
                at += 1;
            }
        }
        try l.file.writePositionalAll(io, bytes, at);
    }
};

/// "2026-11-19T10:04:05Z"
pub fn isoTime(buf: *[20]u8, secs: i64) []const u8 {
    const days = @divFloor(secs, 86400);
    const sod: u64 = @intCast(secs - days * 86400);
    // Howard Hinnant's civil_from_days
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u64, @intCast(y)), @as(u64, @intCast(m)), @as(u64, @intCast(d)), sod / 3600, sod / 60 % 60, sod % 60,
    }) catch unreachable;
}

// ---- tests ----

const t = std.testing;

test "a_line_per_event_with_only_what_it_has" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const path = try std.fs.path.join(t.allocator, &.{ dir, "state", "log.jsonl" });
    defer t.allocator.free(path);

    var tb: [20]u8 = undefined;
    try t.expectEqualStrings("2026-11-19T10:04:05Z", isoTime(&tb, 1795082645));
    try t.expectEqualStrings("1970-01-01T00:00:00Z", isoTime(&tb, 0));
    try t.expectEqualStrings("2024-02-29T23:59:59Z", isoTime(&tb, 1709251199));

    var l = try Log.open(t.io, path);
    l.write(t.io, t.allocator, .{ .time = "2026-11-19T10:04:05Z", .server = "files", .event = "call", .tool = "read \"x\"\n", .result = "allowed", .rule = 3, .digest = "0123456789abcdef", .size = 21 });
    l.close(t.io);
    const first = "{\"time\":\"2026-11-19T10:04:05Z\",\"server\":\"files\",\"event\":\"call\",\"tool\":\"read \\\"x\\\"\\n\",\"result\":\"allowed\",\"rule\":3,\"digest\":\"0123456789abcdef\",\"size\":21}\n";
    const one = try tmp.dir.readFileAlloc(t.io, "state/log.jsonl", t.allocator, .limited(1 << 20));
    defer t.allocator.free(one);
    try t.expectEqualStrings(first, one);
    // opened again: added to, not begun anew; after a line cut short, on a line of its own
    try tmp.dir.writeFile(t.io, .{ .sub_path = "state/log.jsonl", .data = first ++ "{\"cut" });
    var again = try Log.open(t.io, path);
    again.write(t.io, t.allocator, .{ .time = "2026-11-19T10:04:06Z", .server = "files", .event = "answer", .tool = "read", .is_error = false, .bytes = 40, .ms = 7 });
    again.close(t.io);
    const got = try tmp.dir.readFileAlloc(t.io, "state/log.jsonl", t.allocator, .limited(1 << 20));
    defer t.allocator.free(got);
    try t.expectEqualStrings(first ++
        "{\"cut\n" ++
        "{\"time\":\"2026-11-19T10:04:06Z\",\"server\":\"files\",\"event\":\"answer\",\"tool\":\"read\",\"is_error\":false,\"bytes\":40,\"ms\":7}\n", got);
}
