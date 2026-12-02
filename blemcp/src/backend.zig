//! What blemcp needs from a radio, and the stand-in that plays one.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ini = @import("ini.zig");
const gatt = @import("gatt.zig");

pub const Presence = enum {
    near,
    in_range,
    not_seen,

    pub fn words(p: Presence) []const u8 {
        return switch (p) {
            .near => "near",
            .in_range => "in range",
            .not_seen => "not seen",
        };
    }
};

/// A device counts as here when it was heard this recently, and as near
/// when it was heard this strongly. Every radio says so with these.
pub const fresh_s = 12;
pub const near_rssi = -60;

pub fn presenceOf(rssi: i32, age_s: f64) Presence {
    if (age_s > fresh_s) return .not_seen;
    return if (rssi >= near_rssi) .near else .in_range;
}

/// How a device looks from here now. `name` is what it calls itself
/// (empty when it doesn't say) and lives as long as the backend.
pub const Seen = struct { presence: Presence, name: []const u8 = "" };

/// What a watched characteristic last sent. `seq` counts what has come
/// since the watch began, so two equal values in a row can be told apart.
pub const Latest = struct { bytes: []u8, seq: u64 };

pub const Backend = struct {
    ctx: *anyopaque,
    seenFn: *const fn (*anyopaque, []const u8) Seen,
    readFn: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror![]u8,
    writeFn: *const fn (*anyopaque, []const u8, []const u8, []const u8) anyerror!void,
    watchFn: *const fn (*anyopaque, []const u8, []const u8) anyerror!void,
    latestFn: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror!?Latest,
    unwatchFn: *const fn (*anyopaque, []const u8, []const u8) void,

    pub fn seen(b: Backend, address: []const u8) Seen {
        return b.seenFn(b.ctx, address);
    }
    /// The bytes of characteristic `uuid` on the device at `address`.
    pub fn read(b: Backend, a: Allocator, address: []const u8, uuid: []const u8) ![]u8 {
        return b.readFn(b.ctx, a, address, uuid);
    }
    pub fn write(b: Backend, address: []const u8, uuid: []const u8, bytes: []const u8) !void {
        return b.writeFn(b.ctx, address, uuid, bytes);
    }
    /// Asks the device to send characteristic `uuid` whenever it changes,
    /// and keeps the connection for it. error.NotOffered when the
    /// characteristic can't do that.
    pub fn watch(b: Backend, address: []const u8, uuid: []const u8) !void {
        return b.watchFn(b.ctx, address, uuid);
    }
    /// What a watched characteristic last sent; null when nothing has come
    /// yet. error.NotInRange when the connection is gone: the watch is over.
    pub fn latest(b: Backend, a: Allocator, address: []const u8, uuid: []const u8) !?Latest {
        return b.latestFn(b.ctx, a, address, uuid);
    }
    pub fn unwatch(b: Backend, address: []const u8, uuid: []const u8) void {
        b.unwatchFn(b.ctx, address, uuid);
    }
};

/// Made-up devices from a file. Each section is an address:
///
///     [c4:7c:8d:12:34:56]
///     name = Polar H10
///     rssi = -50                 ; -60 and above is near; no rssi: not seen
///     char.2a37 = 00 3e
///     sticky.ff01 = yes          ; writes are accepted and change nothing
///     link.a002 = a001           ; a write to a002 lands in a001
///     notify.2a19 = yes          ; it can be watched
///     play.2a37 = 00 3e | 00 46  ; once watched it sends these, one a step
///     step_ms = 200              ; how long a step is
pub const Sim = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    devices: std.ArrayList(Dev) = .empty,
    lock: std.Io.Mutex = .init,
    io: std.Io,

    const Char = struct {
        uuid: []const u8,
        value: []u8,
        sticky: bool = false,
        link: []const u8 = "",
        notifies: bool = false,
        play: []const []u8 = &.{},
        watched: bool = false,
        seq: u64 = 0,
        /// When the watch began (ms); what has been played follows from it.
        since_ms: i64 = 0,
    };
    const Dev = struct { address: []const u8, name: []const u8 = "", rssi: ?i32 = null, step_ms: u32 = 200, chars: std.ArrayList(Char) = .empty };

    pub fn init(gpa: Allocator, io: std.Io, text: []const u8, bad_line: *usize) !*Sim {
        const s = try gpa.create(Sim);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer s.arena.deinit();
        const a = s.arena.allocator();
        const entries = try ini.parse(a, try a.dupe(u8, text), bad_line);
        for (entries) |e| {
            bad_line.* = e.line;
            if (e.section.len == 0) return error.BadIni;
            const address = try std.ascii.allocLowerString(a, e.section);
            const d = s.find(address) orelse blk: {
                try s.devices.append(a, .{ .address = address });
                break :blk &s.devices.items[s.devices.items.len - 1];
            };
            if (eql(e.key, "name")) {
                d.name = e.value;
            } else if (eql(e.key, "rssi")) {
                d.rssi = std.fmt.parseInt(i32, e.value, 10) catch return error.BadIni;
            } else if (std.mem.startsWith(u8, e.key, "char.")) {
                const c = try s.char(d, e.key["char.".len..]);
                c.value = (try gatt.unhex(a, e.value)) orelse return error.BadIni;
            } else if (std.mem.startsWith(u8, e.key, "sticky.")) {
                (try s.char(d, e.key["sticky.".len..])).sticky = eql(e.value, "yes");
            } else if (std.mem.startsWith(u8, e.key, "link.")) {
                (try s.char(d, e.key["link.".len..])).link = (try gatt.uuid(a, e.value)) orelse return error.BadIni;
            } else if (std.mem.startsWith(u8, e.key, "notify.")) {
                (try s.char(d, e.key["notify.".len..])).notifies = eql(e.value, "yes");
            } else if (std.mem.startsWith(u8, e.key, "play.")) {
                const c = try s.char(d, e.key["play.".len..]);
                var steps: std.ArrayList([]u8) = .empty;
                var it = std.mem.splitScalar(u8, e.value, '|');
                while (it.next()) |part| try steps.append(a, (try gatt.unhex(a, std.mem.trim(u8, part, " \t"))) orelse return error.BadIni);
                if (steps.items.len == 0) return error.BadIni;
                c.play = steps.items;
                c.notifies = true;
            } else if (eql(e.key, "step_ms")) {
                d.step_ms = std.fmt.parseInt(u32, e.value, 10) catch return error.BadIni;
                if (d.step_ms == 0) return error.BadIni;
            } else return error.BadIni;
        }
        return s;
    }

    pub fn deinit(s: *Sim) void {
        const gpa = s.gpa;
        s.arena.deinit();
        gpa.destroy(s);
    }

    pub fn backend(s: *Sim) Backend {
        return .{ .ctx = s, .seenFn = seenFn, .readFn = readFn, .writeFn = writeFn, .watchFn = watchFn, .latestFn = latestFn, .unwatchFn = unwatchFn };
    }

    /// Tests: move a device (null: out of range) or change what it says.
    pub fn setRssi(s: *Sim, address: []const u8, rssi: ?i32) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.find(address).?.rssi = rssi;
    }
    pub fn setChar(s: *Sim, address: []const u8, short: []const u8, bytes: []const u8) !void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const c = try s.char(s.find(address).?, short);
        c.value = try s.arena.allocator().dupe(u8, bytes);
        if (c.watched) c.seq += 1;
    }

    pub fn find(s: *Sim, address: []const u8) ?*Dev {
        for (s.devices.items) |*d| if (eql(d.address, address)) return d;
        return null;
    }

    fn char(s: *Sim, d: *Dev, raw: []const u8) !*Char {
        const a = s.arena.allocator();
        const id = (try gatt.uuid(a, raw)) orelse return error.BadIni;
        for (d.chars.items) |*c| if (eql(c.uuid, id)) return c;
        try d.chars.append(a, .{ .uuid = id, .value = &.{} });
        return &d.chars.items[d.chars.items.len - 1];
    }

    fn seenFn(ctx: *anyopaque, address: []const u8) Seen {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return .{ .presence = .not_seen };
        const rssi = d.rssi orelse return .{ .presence = .not_seen };
        return .{ .presence = if (rssi >= -60) .near else .in_range, .name = d.name };
    }

    fn readFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror![]u8 {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return error.NotInRange;
        if (d.rssi == null) return error.NotInRange;
        for (d.chars.items) |*c| if (eql(c.uuid, uuid)) {
            s.played(d, c);
            return a.dupe(u8, c.value);
        };
        return error.NoSuchCharacteristic;
    }

    /// A watched characteristic with a `play` line has sent one value a
    /// step since the watch began, and stays at the last.
    fn played(s: *Sim, d: *const Dev, c: *Char) void {
        if (!c.watched or c.play.len == 0) return;
        const now: i64 = @intCast(std.Io.Clock.awake.now(s.io).toMilliseconds());
        const due: u64 = @min(c.play.len, @as(u64, @intCast(@divFloor(now - c.since_ms, d.step_ms))) + 1);
        if (due <= c.seq) return;
        c.seq = due;
        c.value = c.play[due - 1];
    }

    fn watchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) anyerror!void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return error.NotInRange;
        if (d.rssi == null) return error.NotInRange;
        for (d.chars.items) |*c| if (eql(c.uuid, uuid)) {
            if (!c.notifies) return error.NotOffered;
            if (c.watched) return;
            c.watched = true;
            c.seq = 0;
            c.since_ms = @intCast(std.Io.Clock.awake.now(s.io).toMilliseconds());
            return;
        };
        return error.NoSuchCharacteristic;
    }

    fn latestFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror!?Latest {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return error.NotInRange;
        for (d.chars.items) |*c| if (eql(c.uuid, uuid)) {
            if (!c.watched) return error.NotWatched;
            if (d.rssi == null) {
                // out of range: the connection, and the watch with it, is gone
                c.watched = false;
                return error.NotInRange;
            }
            s.played(d, c);
            if (c.seq == 0) return null;
            return .{ .bytes = try a.dupe(u8, c.value), .seq = c.seq };
        };
        return error.NoSuchCharacteristic;
    }

    fn unwatchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return;
        for (d.chars.items) |*c| if (eql(c.uuid, uuid)) {
            c.watched = false;
        };
    }

    fn writeFn(ctx: *anyopaque, address: []const u8, uuid: []const u8, bytes: []const u8) anyerror!void {
        const s: *Sim = @ptrCast(@alignCast(ctx));
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const d = s.find(address) orelse return error.NotInRange;
        if (d.rssi == null) return error.NotInRange;
        for (d.chars.items) |*c| if (eql(c.uuid, uuid)) {
            if (c.sticky) return;
            const copy = try s.arena.allocator().dupe(u8, bytes);
            if (c.link.len == 0) {
                c.value = copy;
                if (c.watched) c.seq += 1;
                return;
            }
            for (d.chars.items) |*t| if (eql(t.uuid, c.link)) {
                // a lock's command 01 leaves its state 00 (locked)
                t.value = if (copy.len == 1 and copy[0] == 1) try s.arena.allocator().dupe(u8, &.{0}) else copy;
                if (t.watched) t.seq += 1;
                return;
            };
            return error.NoSuchCharacteristic;
        };
        return error.NoSuchCharacteristic;
    }
};

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const testing = std.testing;

pub const example_sim =
    \\[C4:7C:8D:12:34:56]
    \\name = Polar H10
    \\rssi = -48
    \\char.2a37 = 00 3e
    \\char.2a19 = 5a
    \\notify.2a37 = yes
    \\
    \\[F0:99:19:AA:BB:CC]
    \\name = Desk Lamp
    \\rssi = -72
    \\char.0000ff01-1212-efde-1523-785feabcd123 = 14
    \\
    \\[D0:03:DF:11:22:33]
    \\name = Front Door
    \\rssi = -55
    \\char.0000a001-1212-efde-1523-785feabcd123 = 01
    \\notify.0000a001-1212-efde-1523-785feabcd123 = yes
    \\char.0000a002-1212-efde-1523-785feabcd123 = 00
    \\link.0000a002-1212-efde-1523-785feabcd123 = 0000a001-1212-efde-1523-785feabcd123
    \\
;

test "the_stand_in_plays_presence_reads_and_writes" {
    var bad: usize = 0;
    const s = try Sim.init(testing.allocator, testing.io, example_sim, &bad);
    defer s.deinit();
    const b = s.backend();
    try testing.expectEqual(Presence.near, b.seen("c4:7c:8d:12:34:56").presence);
    try testing.expectEqualStrings("Polar H10", b.seen("c4:7c:8d:12:34:56").name);
    try testing.expectEqual(Presence.in_range, b.seen("f0:99:19:aa:bb:cc").presence);
    try testing.expectEqual(Presence.not_seen, b.seen("00:00:00:00:00:00").presence);
    const hr = try b.read(testing.allocator, "c4:7c:8d:12:34:56", "00002a37-0000-1000-8000-00805f9b34fb");
    defer testing.allocator.free(hr);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x3e }, hr);
    try testing.expectError(error.NoSuchCharacteristic, b.read(testing.allocator, "c4:7c:8d:12:34:56", "00002a6e-0000-1000-8000-00805f9b34fb"));
    // the lock: writing 01 to a002 leaves a001 at 00
    try b.write("d0:03:df:11:22:33", "0000a002-1212-efde-1523-785feabcd123", &.{0x01});
    const st = try b.read(testing.allocator, "d0:03:df:11:22:33", "0000a001-1212-efde-1523-785feabcd123");
    defer testing.allocator.free(st);
    try testing.expectEqualSlices(u8, &.{0x00}, st);
    s.setRssi("c4:7c:8d:12:34:56", null);
    try testing.expectEqual(Presence.not_seen, b.seen("c4:7c:8d:12:34:56").presence);
    try testing.expectError(error.NotInRange, b.read(testing.allocator, "c4:7c:8d:12:34:56", "00002a37-0000-1000-8000-00805f9b34fb"));
}

test "a_watched_characteristic_says_what_came_and_ends_out_of_range" {
    var bad: usize = 0;
    const s = try Sim.init(testing.allocator, testing.io, example_sim, &bad);
    defer s.deinit();
    const b = s.backend();
    const strap = "c4:7c:8d:12:34:56";
    const hr = "00002a37-0000-1000-8000-00805f9b34fb";
    // the battery was not marked as notifying
    try testing.expectError(error.NotOffered, b.watch(strap, "00002a19-0000-1000-8000-00805f9b34fb"));
    try testing.expectError(error.NotWatched, b.latest(testing.allocator, strap, hr));
    try b.watch(strap, hr);
    try testing.expectEqual(@as(?Latest, null), try b.latest(testing.allocator, strap, hr));
    try s.setChar(strap, "2a37", &.{ 0x00, 0x46 });
    const one = (try b.latest(testing.allocator, strap, hr)).?;
    defer testing.allocator.free(one.bytes);
    try testing.expectEqual(@as(u64, 1), one.seq);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x46 }, one.bytes);
    // the same value again is still something that came
    try s.setChar(strap, "2a37", &.{ 0x00, 0x46 });
    const two = (try b.latest(testing.allocator, strap, hr)).?;
    defer testing.allocator.free(two.bytes);
    try testing.expectEqual(@as(u64, 2), two.seq);
    s.setRssi(strap, null);
    try testing.expectError(error.NotInRange, b.latest(testing.allocator, strap, hr));
    s.setRssi(strap, -48);
    try testing.expectError(error.NotWatched, b.latest(testing.allocator, strap, hr));
    try b.watch(strap, hr);
    b.unwatch(strap, hr);
    try testing.expectError(error.NotWatched, b.latest(testing.allocator, strap, hr));
}

test "a_play_line_sends_one_value_a_step" {
    var bad: usize = 0;
    const s = try Sim.init(testing.allocator, testing.io, "[aa:bb:cc:dd:ee:ff]\nrssi = -50\nstep_ms = 5\nchar.2a37 = 00 3e\nplay.2a37 = 00 46 | 00 9b\n", &bad);
    defer s.deinit();
    const b = s.backend();
    const hr = "00002a37-0000-1000-8000-00805f9b34fb";
    try b.watch("aa:bb:cc:dd:ee:ff", hr);
    const first = (try b.latest(testing.allocator, "aa:bb:cc:dd:ee:ff", hr)).?;
    defer testing.allocator.free(first.bytes);
    try testing.expect(first.seq >= 1);
    testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
    const last = (try b.latest(testing.allocator, "aa:bb:cc:dd:ee:ff", hr)).?;
    defer testing.allocator.free(last.bytes);
    try testing.expectEqual(@as(u64, 2), last.seq);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x9b }, last.bytes);
    try testing.expectError(error.BadIni, Sim.init(testing.allocator, testing.io, "[aa:bb:cc:dd:ee:ff]\nplay.2a37 = zz\n", &bad));
}
