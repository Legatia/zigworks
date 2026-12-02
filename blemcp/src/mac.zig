//! The Mac's own Bluetooth (CoreBluetooth, in mac/ble.m) as a Backend.
//! macOS names a device by an identifier of its own, not by the hardware
//! address: `blemcp discover` prints the one to put in the device file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const radio = @import("backend.zig");

const BleMac = opaque {};
extern fn ble_mac_start(ids: [*]const [*:0]const u8, n: c_int, all: c_int, err: [*]u8, errlen: c_int) ?*BleMac;
extern fn ble_mac_stop(h: *BleMac) void;
extern fn ble_mac_seen(h: *BleMac, id: [*:0]const u8, rssi: *c_int, age_s: *f64, name: [*]u8, namelen: c_int) c_int;
extern fn ble_mac_nth(h: *BleMac, i: c_int, id: [*]u8, idlen: c_int, rssi: *c_int, age_s: *f64, name: [*]u8, namelen: c_int) c_int;
extern fn ble_mac_read(h: *BleMac, id: [*:0]const u8, uuid: [*:0]const u8, buf: [*]u8, cap: c_int, len: *c_int) c_int;
extern fn ble_mac_write(h: *BleMac, id: [*:0]const u8, uuid: [*:0]const u8, bytes: [*]const u8, len: c_int) c_int;
extern fn ble_mac_watch(h: *BleMac, id: [*:0]const u8, uuid: [*:0]const u8) c_int;
extern fn ble_mac_latest(h: *BleMac, id: [*:0]const u8, uuid: [*:0]const u8, buf: [*]u8, cap: c_int, len: *c_int, seq: *c_ulonglong) c_int;
extern fn ble_mac_unwatch(h: *BleMac, id: [*:0]const u8, uuid: [*:0]const u8) void;

/// A device counts as here when it was heard this recently.
pub const fresh_s = 12;
pub const near_rssi = -60;

pub const Mac = struct {
    gpa: Allocator,
    h: *BleMac,
    /// One name per listed address, kept for `Seen.name`.
    ids: [][:0]u8,
    names: [][248]u8,

    /// `why` is filled when Bluetooth can't be used.
    pub fn start(gpa: Allocator, addresses: []const []const u8, all: bool, why: *[200]u8) !*Mac {
        const m = try gpa.create(Mac);
        errdefer gpa.destroy(m);
        const ids = try gpa.alloc([:0]u8, addresses.len);
        var made: usize = 0;
        errdefer {
            for (ids[0..made]) |x| gpa.free(x);
            gpa.free(ids);
        }
        for (addresses) |ad| {
            ids[made] = try gpa.dupeSentinel(u8, ad, 0);
            made += 1;
        }
        const names = try gpa.alloc([248]u8, addresses.len);
        errdefer gpa.free(names);
        const ptrs = try gpa.alloc([*:0]const u8, addresses.len);
        defer gpa.free(ptrs);
        for (ids, ptrs) |x, *p| p.* = x.ptr;
        @memset(why, 0);
        const h = ble_mac_start(ptrs.ptr, @intCast(ptrs.len), @intFromBool(all), why, why.len) orelse return error.NoBluetooth;
        m.* = .{ .gpa = gpa, .h = h, .ids = ids, .names = names };
        return m;
    }

    pub fn stop(m: *Mac) void {
        ble_mac_stop(m.h);
        for (m.ids) |x| m.gpa.free(x);
        m.gpa.free(m.ids);
        m.gpa.free(m.names);
        m.gpa.destroy(m);
    }

    pub fn backend(m: *Mac) radio.Backend {
        return .{ .ctx = m, .seenFn = seenFn, .readFn = readFn, .writeFn = writeFn, .watchFn = watchFn, .latestFn = latestFn, .unwatchFn = unwatchFn };
    }

    pub const Heard = struct { id: [40]u8, name: [248]u8, rssi: i32, age_s: f64 };

    /// The `i`th device heard so far (with `all`); null past the end.
    pub fn nth(m: *Mac, i: usize) ?Heard {
        var hd: Heard = .{ .id = @splat(0), .name = @splat(0), .rssi = 0, .age_s = 0 };
        var rssi: c_int = 0;
        if (ble_mac_nth(m.h, @intCast(i), &hd.id, hd.id.len, &rssi, &hd.age_s, &hd.name, hd.name.len) == 0) return null;
        hd.rssi = rssi;
        return hd;
    }

    fn index(m: *Mac, address: []const u8) ?usize {
        for (m.ids, 0..) |x, i| if (std.mem.eql(u8, x, address)) return i;
        return null;
    }

    fn seenFn(ctx: *anyopaque, address: []const u8) radio.Seen {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return .{ .presence = .not_seen };
        var rssi: c_int = 0;
        var age: f64 = 0;
        if (ble_mac_seen(m.h, m.ids[i].ptr, &rssi, &age, &m.names[i], m.names[i].len) == 0) return .{ .presence = .not_seen };
        return .{ .presence = presenceOf(rssi, age), .name = std.mem.sliceTo(&m.names[i], 0) };
    }

    fn readFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror![]u8 {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return error.NotInRange;
        var buf: [512]u8 = undefined;
        var len: c_int = 0;
        try check(ble_mac_read(m.h, m.ids[i].ptr, (try a.dupeSentinel(u8, uuid, 0)).ptr, &buf, buf.len, &len));
        return a.dupe(u8, buf[0..@intCast(len)]);
    }

    fn writeFn(ctx: *anyopaque, address: []const u8, uuid: []const u8, bytes: []const u8) anyerror!void {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return error.NotInRange;
        var ubuf: [40]u8 = undefined;
        if (uuid.len >= ubuf.len) return error.NoSuchCharacteristic;
        @memcpy(ubuf[0..uuid.len], uuid);
        ubuf[uuid.len] = 0;
        try check(ble_mac_write(m.h, m.ids[i].ptr, @ptrCast(&ubuf), bytes.ptr, @intCast(bytes.len)));
    }

    fn zUuid(buf: *[40]u8, uuid: []const u8) ![*:0]const u8 {
        if (uuid.len >= buf.len) return error.NoSuchCharacteristic;
        @memcpy(buf[0..uuid.len], uuid);
        buf[uuid.len] = 0;
        return @ptrCast(buf);
    }

    fn watchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) anyerror!void {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return error.NotInRange;
        var ubuf: [40]u8 = undefined;
        try check(ble_mac_watch(m.h, m.ids[i].ptr, try zUuid(&ubuf, uuid)));
    }

    fn latestFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror!?radio.Latest {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return error.NotInRange;
        var ubuf: [40]u8 = undefined;
        var buf: [512]u8 = undefined;
        var len: c_int = 0;
        var seq: c_ulonglong = 0;
        try check(ble_mac_latest(m.h, m.ids[i].ptr, try zUuid(&ubuf, uuid), &buf, buf.len, &len, &seq));
        if (seq == 0) return null;
        return .{ .bytes = try a.dupe(u8, buf[0..@intCast(len)]), .seq = seq };
    }

    fn unwatchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) void {
        const m: *Mac = @ptrCast(@alignCast(ctx));
        const i = m.index(address) orelse return;
        var ubuf: [40]u8 = undefined;
        ble_mac_unwatch(m.h, m.ids[i].ptr, zUuid(&ubuf, uuid) catch return);
    }
};

pub fn presenceOf(rssi: i32, age_s: f64) radio.Presence {
    if (age_s > fresh_s) return .not_seen;
    return if (rssi >= near_rssi) .near else .in_range;
}

fn check(code: c_int) !void {
    return switch (code) {
        0 => {},
        1 => error.NotInRange,
        2 => error.NoSuchCharacteristic,
        3 => error.NoAnswer,
        5 => error.TooLong,
        6 => error.NotOffered,
        7 => error.NotWatched,
        else => error.Failed,
    };
}

test "presence_comes_from_how_recent_and_how_strong" {
    try std.testing.expectEqual(radio.Presence.near, presenceOf(-48, 0.5));
    try std.testing.expectEqual(radio.Presence.near, presenceOf(-60, 11));
    try std.testing.expectEqual(radio.Presence.in_range, presenceOf(-61, 2));
    try std.testing.expectEqual(radio.Presence.not_seen, presenceOf(-40, 13));
}
