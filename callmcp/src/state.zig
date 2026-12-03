//! The state folder: what has to hold across restarts. Four files:
//!
//!   calls.log    one JSON object a line: every call, refusal and block
//!   blocked.txt  the numbers that are not called again
//!   open.json    the call that is open now, if any
//!   lock         held (an advisory file lock) by the callmcp that has a
//!                call open
//!
//! Everything here is the owner's: callmcp appends and never rewrites the
//! first two.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");
const when = @import("when.zig");

pub const log_name = "calls.log";
pub const blocked_name = "blocked.txt";
pub const open_name = "open.json";
pub const lock_name = "lock";

pub const max_calls = 3;
pub const window_ms: i64 = 30 * 24 * 3_600_000;
pub const day_ms: i64 = 24 * 3_600_000;

const blocked_head = "# Numbers that are not called again. callmcp only adds lines to this file.\n# To allow calls to a number again, delete its line by hand.\n";

/// The call that is open, as open.json holds it. `id` is the carrier's name
/// for it: empty until the carrier has given one.
pub const Marker = struct {
    call: []const u8,
    contact: []const u8,
    number: []const u8,
    at_ms: i64,
    id: []const u8,
    /// The call is to a guest: a number that is not a listed contact.
    guest: bool = false,
};

pub const Count = struct { n: u32 = 0, oldest_ms: i64 = 0 };

pub const State = struct {
    io: Io,
    dir: Io.Dir,

    /// The whole file, or "" when there is none yet.
    pub fn read(s: State, a: Allocator, name: []const u8) ![]u8 {
        return s.dir.readFileAlloc(s.io, name, a, .limited(64 << 20)) catch |e| switch (e) {
            error.FileNotFound => try a.alloc(u8, 0),
            else => e,
        };
    }

    /// Adds `text` at the end of the file, creating it with `head` first.
    fn append(s: State, name: []const u8, head: []const u8, text: []const u8) !void {
        const f = try s.dir.createFile(s.io, name, .{ .truncate = false });
        defer f.close(s.io);
        var at = try f.length(s.io);
        if (at == 0 and head.len > 0) {
            try f.writePositionalAll(s.io, head, 0);
            at = head.len;
        }
        try f.writePositionalAll(s.io, text, at);
    }

    /// One line into the log.
    pub fn log(s: State, line: []const u8) !void {
        return s.append(log_name, "", line);
    }

    /// How many calls to `number` started in the thirty days before `now_ms`,
    /// and when the oldest of them was.
    pub fn callsTo(s: State, a: Allocator, number: []const u8, now_ms: i64) !Count {
        const text = try s.read(a, log_name);
        var c: Count = .{};
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"event\":\"start\"") == null) continue;
            const v = jv.parse(a, line) orelse continue;
            if (!std.mem.eql(u8, jv.str(jv.get(v, "number")) orelse "", number)) continue;
            const at = when.parseMs(jv.str(jv.get(v, "time")) orelse continue) orelse continue;
            if (now_ms - at >= window_ms) continue;
            if (c.n == 0 or at < c.oldest_ms) c.oldest_ms = at;
            c.n += 1;
        }
        return c;
    }

    /// How many calls to guests started in the 24 hours before `now_ms`,
    /// and when the oldest of them was.
    pub fn guestCalls(s: State, a: Allocator, now_ms: i64) !Count {
        const text = try s.read(a, log_name);
        var c: Count = .{};
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"event\":\"start\"") == null) continue;
            const v = jv.parse(a, line) orelse continue;
            if (!(jv.boolean(jv.get(v, "guest")) orelse false)) continue;
            const at = when.parseMs(jv.str(jv.get(v, "time")) orelse continue) orelse continue;
            if (now_ms - at >= day_ms) continue;
            if (c.n == 0 or at < c.oldest_ms) c.oldest_ms = at;
            c.n += 1;
        }
        return c;
    }

    /// Whether the log has a call to this number as a guest.
    pub fn wasGuest(s: State, a: Allocator, number: []const u8) !bool {
        const text = try s.read(a, log_name);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"event\":\"start\"") == null) continue;
            const v = jv.parse(a, line) orelse continue;
            if (!(jv.boolean(jv.get(v, "guest")) orelse false)) continue;
            if (std.mem.eql(u8, jv.str(jv.get(v, "number")) orelse "", number)) return true;
        }
        return false;
    }

    /// Whether the number is on the list of those not called again.
    pub fn isBlocked(s: State, a: Allocator, number: []const u8) !bool {
        const text = try s.read(a, blocked_name);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
            if (std.mem.eql(u8, line[0..end], number)) return true;
        }
        return false;
    }

    /// Puts the number on that list. Nothing here takes one off.
    pub fn block(s: State, a: Allocator, number: []const u8, contact: []const u8, now_ms: i64) !void {
        var tbuf: [20]u8 = undefined;
        return s.append(blocked_name, blocked_head, try std.fmt.allocPrint(a, "{s} {s} {s}\n", .{ number, contact, when.isoTime(&tbuf, @divFloor(now_ms, 1000)) }));
    }

    /// The lock that says "this callmcp has a call open", or null when
    /// another one holds it. Closing the file gives it up; so does the
    /// process ending in any way.
    pub fn tryLock(s: State) !?Io.File {
        const f = try s.dir.createFile(s.io, lock_name, .{ .truncate = false });
        errdefer f.close(s.io);
        if (!try f.tryLock(s.io, .exclusive)) {
            f.close(s.io);
            return null;
        }
        return f;
    }

    pub fn setOpen(s: State, a: Allocator, m: Marker) !void {
        var tbuf: [20]u8 = undefined;
        try s.dir.writeFile(s.io, .{ .sub_path = open_name, .data = try std.fmt.allocPrint(a, "{{\"call\":{f},\"contact\":{f},\"number\":{f},\"time\":\"{s}\",\"id\":{f}{s}}}\n", .{
            std.json.fmt(m.call, .{}), std.json.fmt(m.contact, .{}), std.json.fmt(m.number, .{}), when.isoTime(&tbuf, @divFloor(m.at_ms, 1000)), std.json.fmt(m.id, .{}),
            if (m.guest) ",\"guest\":true" else "",
        }) });
    }

    /// The open call as the file has it; null when there is none. A file
    /// that can't be understood still counts as a call left open.
    pub fn getOpen(s: State, a: Allocator) !?Marker {
        const text = s.dir.readFileAlloc(s.io, open_name, a, .limited(1 << 16)) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        const v = jv.parse(a, text);
        return .{
            .call = jv.str(jv.get(v, "call")) orelse "",
            .contact = jv.str(jv.get(v, "contact")) orelse "",
            .number = jv.str(jv.get(v, "number")) orelse "",
            .at_ms = when.parseMs(jv.str(jv.get(v, "time")) orelse "") orelse 0,
            .id = jv.str(jv.get(v, "id")) orelse "",
            .guest = jv.boolean(jv.get(v, "guest")) orelse false,
        };
    }

    pub fn clearOpen(s: State) void {
        s.dir.deleteFile(s.io, open_name) catch {};
    }
};

const testing = std.testing;

test "calls_are_counted_per_number_over_thirty_days_from_the_log" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s: State = .{ .io = testing.io, .dir = tmp.dir };
    const now = when.parseMs("2026-12-03T10:00:00Z").?;
    try testing.expectEqual(@as(u32, 0), (try s.callsTo(a, "+38610000101", now)).n);
    try s.log("{\"time\":\"2026-11-02T10:00:00Z\",\"event\":\"start\",\"number\":\"+38610000101\"}\n");
    try s.log("{\"time\":\"2026-11-20T10:00:00Z\",\"event\":\"start\",\"number\":\"+38610000101\"}\n");
    try s.log("{\"time\":\"2026-11-21T10:00:00Z\",\"event\":\"start\",\"number\":\"+447700900123\"}\n");
    try s.log("{\"time\":\"2026-11-22T10:00:00Z\",\"event\":\"refused\",\"number\":\"+38610000101\"}\n");
    try s.log("{\"time\":\"2026-12-01T10:00:00Z\",\"event\":\"end\",\"number\":\"+38610000101\"}\n");
    try s.log("not json \"event\":\"start\"\n");
    try s.log("{\"time\":\"2026-12-02T10:00:00Z\",\"event\":\"start\",\"number\":\"+38610000101\"}\n");
    const c = try s.callsTo(a, "+38610000101", now);
    try testing.expectEqual(@as(u32, 2), c.n);
    try testing.expectEqual(when.parseMs("2026-11-20T10:00:00Z").?, c.oldest_ms);
    try testing.expectEqual(@as(u32, 1), (try s.callsTo(a, "+447700900123", now)).n);
}

test "the_blocked_list_is_a_file_that_only_grows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s: State = .{ .io = testing.io, .dir = tmp.dir };
    try testing.expect(!try s.isBlocked(a, "+38610000101"));
    try s.block(a, "+38610000101", "restaurant", when.parseMs("2026-12-03T10:00:00Z").?);
    try s.block(a, "+447700900123", "plumber", when.parseMs("2026-12-03T10:05:00Z").?);
    try testing.expect(try s.isBlocked(a, "+38610000101"));
    try testing.expect(try s.isBlocked(a, "+447700900123"));
    try testing.expect(!try s.isBlocked(a, "+3861000010"));
    try testing.expectEqualStrings(blocked_head ++ "+38610000101 restaurant 2026-12-03T10:00:00Z\n+447700900123 plumber 2026-12-03T10:05:00Z\n", try s.read(a, blocked_name));
}

test "one_holder_of_the_lock_and_the_open_call_is_written_down" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s: State = .{ .io = testing.io, .dir = tmp.dir };
    const mine = (try s.tryLock()).?;
    try testing.expect((try s.tryLock()) == null);
    mine.close(testing.io);
    const again = (try s.tryLock()).?;
    again.close(testing.io);

    try testing.expect((try s.getOpen(a)) == null);
    try s.setOpen(a, .{ .call = "c1", .contact = "restaurant", .number = "+38610000101", .at_ms = when.parseMs("2026-12-03T10:00:00Z").?, .id = "k1" });
    const m = (try s.getOpen(a)).?;
    try testing.expectEqualStrings("k1", m.id);
    try testing.expectEqualStrings("+38610000101", m.number);
    try testing.expectEqual(when.parseMs("2026-12-03T10:00:00Z").?, m.at_ms);
    s.clearOpen();
    try testing.expect((try s.getOpen(a)) == null);
    s.clearOpen();
}

test "guest_calls_are_counted_over_a_day_from_the_log_and_an_open_one_is_marked" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s: State = .{ .io = testing.io, .dir = tmp.dir };
    const now = when.parseMs("2026-12-03T10:00:00Z").?;
    try testing.expectEqual(@as(u32, 0), (try s.guestCalls(a, now)).n);
    try s.log("{\"time\":\"2026-12-02T09:00:00Z\",\"event\":\"start\",\"contact\":\"\",\"number\":\"+38610000777\",\"guest\":true,\"said_to_be\":\"a plumber\"}\n");
    try s.log("{\"time\":\"2026-12-02T11:00:00Z\",\"event\":\"start\",\"contact\":\"\",\"number\":\"+38610000778\",\"guest\":true,\"said_to_be\":\"a plumber\"}\n");
    try s.log("{\"time\":\"2026-12-03T09:00:00Z\",\"event\":\"start\",\"contact\":\"restaurant\",\"number\":\"+38610000101\"}\n");
    try s.log("{\"time\":\"2026-12-03T09:30:00Z\",\"event\":\"refused\",\"contact\":\"\",\"why\":\"x\",\"guest\":true,\"number\":\"+38610000779\"}\n");
    try s.log("{\"time\":\"2026-12-03T09:40:00Z\",\"event\":\"start\",\"contact\":\"\",\"number\":\"+38610000777\",\"guest\":true,\"said_to_be\":\"a plumber\"}\n");
    const c = try s.guestCalls(a, now);
    try testing.expectEqual(@as(u32, 2), c.n);
    try testing.expectEqual(when.parseMs("2026-12-02T11:00:00Z").?, c.oldest_ms);
    // the count per number is the same one a contact has
    try testing.expectEqual(@as(u32, 2), (try s.callsTo(a, "+38610000777", now)).n);
    try testing.expect(try s.wasGuest(a, "+38610000778"));
    try testing.expect(!try s.wasGuest(a, "+38610000101"));
    try testing.expect(!try s.wasGuest(a, "+38610000779"));
    // the open call says that it is a guest's
    try s.setOpen(a, .{ .call = "c1", .contact = "", .number = "+38610000777", .at_ms = now, .id = "k1", .guest = true });
    try testing.expect((try s.getOpen(a)).?.guest);
    try s.setOpen(a, .{ .call = "c2", .contact = "restaurant", .number = "+38610000101", .at_ms = now, .id = "k2" });
    try testing.expect(!(try s.getOpen(a)).?.guest);
    try testing.expectEqualStrings("{\"call\":\"c2\",\"contact\":\"restaurant\",\"number\":\"+38610000101\",\"time\":\"2026-12-03T10:00:00Z\",\"id\":\"k2\"}\n", try s.read(a, open_name));
}
