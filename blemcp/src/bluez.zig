//! Linux's Bluetooth (BlueZ, spoken to over D-Bus on the system bus socket)
//! as a Backend. BlueZ names a device by its hardware address.
//!
//! One thread reads the bus: answers to calls, and BlueZ's signals (who was
//! heard and how strong, a connection that came or went, a value a watched
//! characteristic sent). Every call waits for its answer with a time limit.
//! Nothing is kept about a device the file does not list, except for
//! `discover`.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const dbus = @import("dbus.zig");
const radio = @import("backend.zig");

pub const default_bus = "/run/dbus/system_bus_socket";

const bluez = "org.bluez";
const dev_iface = "org.bluez.Device1";
const char_iface = "org.bluez.GattCharacteristic1";
const props_iface = "org.freedesktop.DBus.Properties";
const om_iface = "org.freedesktop.DBus.ObjectManager";

const connect_ms = 15_000;
const resolve_ms = 15_000;
const call_ms = 10_000;

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn sleepMs(ms: u32) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}

fn failed(rc: usize) bool {
    return linux.errno(rc) != .SUCCESS;
}

/// A connected socket, read and written with time limits.
const Sock = struct {
    fd: linux.fd_t,

    fn connect(path: []const u8) !Sock {
        var addr: linux.sockaddr.un = .{ .path = @splat(0) };
        if (path.len >= addr.path.len) return error.NoBus;
        @memcpy(addr.path[0..path.len], path);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (failed(rc)) return error.NoBus;
        const fd: linux.fd_t = @intCast(rc);
        if (failed(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
            _ = linux.close(fd);
            return error.NoBus;
        }
        return .{ .fd = fd };
    }

    fn ready(s: Sock, events: i16, ms: i32) bool {
        var fds = [1]linux.pollfd{.{ .fd = s.fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&fds, 1, ms);
        return !failed(rc) and rc > 0;
    }

    fn writeAll(s: Sock, bytes: []const u8, ms: i32) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            if (!s.ready(linux.POLL.OUT, ms)) return error.NoAnswer;
            const rc = linux.write(s.fd, bytes[done..].ptr, bytes.len - done);
            switch (linux.errno(rc)) {
                .SUCCESS => done += rc,
                .INTR, .AGAIN => {},
                else => return error.BusGone,
            }
        }
    }

    /// Some bytes within `ms`; 0: none came in that time.
    fn readSome(s: Sock, buf: []u8, ms: i32) !usize {
        if (!s.ready(linux.POLL.IN, ms)) return 0;
        const rc = linux.read(s.fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) error.BusGone else rc,
            .INTR, .AGAIN => return 0,
            else => return error.BusGone,
        }
    }

    fn close(s: Sock) void {
        _ = linux.close(s.fd);
    }
};

const Path = struct {
    buf: [160]u8 = undefined,
    len: u8 = 0,

    fn set(p: *Path, s: []const u8) void {
        p.len = if (s.len <= p.buf.len) @intCast(s.len) else 0;
        @memcpy(p.buf[0..p.len], s[0..p.len]);
    }
    fn get(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }
};

const Uuid = [36]u8;

fn uuidOf(text: []const u8) ?Uuid {
    if (text.len != 36) return null;
    var u: Uuid = undefined;
    for (text, &u) |ch, *o| o.* = std.ascii.toLower(ch);
    return u;
}

const Char = struct { uuid: Uuid, path: Path, notifies: bool };
const Watch = struct { uuid: Uuid, path: Path, bytes: [512]u8 = undefined, len: u16 = 0, seq: u64 = 0, dropped: bool = false };

const Dev = struct {
    /// As the file has it: lower case.
    address: []u8,
    /// BlueZ's object for it, once BlueZ has heard of it.
    path: Path = .{},
    name: [248]u8 = undefined,
    name_len: u8 = 0,
    rssi: i32 = 0,
    has_rssi: bool = false,
    /// When BlueZ last said something of what it advertises (0: never).
    heard_ms: i64 = 0,
    connected: bool = false,
    resolved: bool = false,
    /// This program connected it, so this program lets go of it.
    ours: bool = false,
    used_ms: i64 = 0,
    chars: std.ArrayList(Char) = .empty,
    chars_known: bool = false,
    watches: std.ArrayList(Watch) = .empty,
    /// The characteristic a read is under way on: BlueZ says its value
    /// as it does one the device sent, and that is not one it sent.
    reading: Path = .{},
};

/// The answer to a call, waited for by its serial.
const Wait = struct { serial: u32 = 0, done: bool = false, bytes: ?[]u8 = null };

pub const Options = struct {
    /// The bus socket; "": the system's.
    bus: []const u8 = "",
    /// A connection is let go this long after the last call (no watch).
    idle_ms: u32 = 5000,
};

pub const Bluez = struct {
    gpa: Allocator,
    io: std.Io,
    sock: Sock,
    lock: std.Io.Mutex = .init,
    out_lock: std.Io.Mutex = .init,
    serial: u32 = 1,
    adapter: Path = .{},
    devs: []Dev,
    all: bool,
    /// `discover` only: everything heard.
    heard: std.ArrayList(Dev) = .empty,
    waits: [16]Wait = @splat(.{}),
    stopping: std.atomic.Value(bool) = .init(false),
    gone: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    idle_ms: u32,

    /// `why` is filled when Bluetooth can't be used.
    pub fn start(gpa: Allocator, io: std.Io, addresses: []const []const u8, all: bool, opts: Options, why: *[200]u8) !*Bluez {
        @memset(why, 0);
        const bus = if (opts.bus.len > 0) opts.bus else default_bus;
        const sock = Sock.connect(bus) catch {
            say(why, "the system's D-Bus is not there ({s}): BlueZ is reached through it", .{bus});
            return error.NoBluetooth;
        };
        const b = gpa.create(Bluez) catch |e| {
            sock.close();
            return e;
        };
        b.* = .{ .gpa = gpa, .io = io, .sock = sock, .devs = &.{}, .all = all, .idle_ms = opts.idle_ms };
        errdefer b.stop();
        // from here `stop` frees them
        b.devs = try listed(gpa, addresses);
        b.signIn() catch {
            say(why, "the system's D-Bus did not let this user in", .{});
            return error.NoBluetooth;
        };
        b.thread = try std.Thread.spawn(.{}, readLoop, .{b});

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        _ = b.call(a, .{ .kind = .call, .dest = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .iface = "org.freedesktop.DBus", .member = "Hello" }, call_ms) catch {
            say(why, "the system's D-Bus did not answer", .{});
            return error.NoBluetooth;
        };
        var w: dbus.Writer = .{ .a = a };
        try w.string("type='signal',sender='org.bluez'");
        _ = b.call(a, .{ .kind = .call, .dest = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .iface = "org.freedesktop.DBus", .member = "AddMatch", .sig = "s", .body = w.buf.items }, call_ms) catch {};
        const objects = b.call(a, .{ .kind = .call, .dest = bluez, .path = "/", .iface = om_iface, .member = "GetManagedObjects" }, call_ms) catch {
            say(why, "the system's D-Bus did not answer for BlueZ", .{});
            return error.NoBluetooth;
        };
        if (objects.kind == .err) {
            if (denied(objects.error_name)) {
                say(why, "{s}", .{not_allowed});
            } else say(why, "BlueZ is not running (the bluetooth service): {s}", .{objects.error_name});
            return error.NoBluetooth;
        }
        var powered: ?bool = null;
        {
            b.lock.lockUncancelable(io);
            defer b.lock.unlock(io);
            const vals = dbus.parse(a, objects.sig, objects.body) catch &.{};
            if (vals.len == 1 and vals[0] == .array) for (vals[0].array) |obj| {
                if (obj != .fields or obj.fields.len != 2 or obj.fields[0] != .str) continue;
                const path = obj.fields[0].str;
                if (obj.fields[1].get("org.bluez.Adapter1")) |ad| {
                    if (b.adapter.len == 0) {
                        b.adapter.set(path);
                        powered = dbus.Value.flag(ad.get("Powered"));
                    }
                }
                // known to BlueZ from before: not heard now
                if (obj.fields[1].get(dev_iface)) |props| b.takeDevice(path, props, false);
            };
        }
        if (b.adapter.len == 0) {
            say(why, "BlueZ knows no Bluetooth adapter on this machine", .{});
            return error.NoBluetooth;
        }
        if (powered == false) {
            say(why, "Bluetooth is off (bluetoothctl power on)", .{});
            return error.NoBluetooth;
        }
        // low energy only, and every advertisement passed on: presence is
        // how lately one came
        var f: dbus.Writer = .{ .a = a };
        const m = try f.arrayBegin(8);
        try f.entryStr("Transport", "le");
        try f.entryBool("DuplicateData", true);
        f.arrayEnd(m);
        _ = b.call(a, .{ .kind = .call, .dest = bluez, .path = b.adapter.get(), .iface = "org.bluez.Adapter1", .member = "SetDiscoveryFilter", .sig = "a{sv}", .body = f.buf.items }, call_ms) catch {};
        const scan = b.call(a, .{ .kind = .call, .dest = bluez, .path = b.adapter.get(), .iface = "org.bluez.Adapter1", .member = "StartDiscovery" }, call_ms) catch {
            say(why, "BlueZ did not answer when asked to listen", .{});
            return error.NoBluetooth;
        };
        if (scan.kind == .err and !std.mem.endsWith(u8, scan.error_name, ".InProgress")) {
            if (denied(scan.error_name)) {
                say(why, "{s}", .{not_allowed});
            } else if (std.mem.endsWith(u8, scan.error_name, ".NotReady")) {
                say(why, "Bluetooth is off (bluetoothctl power on)", .{});
            } else say(why, "BlueZ would not listen for devices: {s}", .{scan.error_name});
            return error.NoBluetooth;
        }
        return b;
    }

    fn listed(gpa: Allocator, addresses: []const []const u8) ![]Dev {
        const devs = try gpa.alloc(Dev, addresses.len);
        var made: usize = 0;
        errdefer {
            for (devs[0..made]) |d| gpa.free(d.address);
            gpa.free(devs);
        }
        for (addresses) |ad| {
            devs[made] = .{ .address = try std.ascii.allocLowerString(gpa, ad) };
            made += 1;
        }
        return devs;
    }

    const not_allowed = "this user may not use Bluetooth: add it to the bluetooth group (sudo usermod -aG bluetooth $USER, then sign in again) or allow org.bluez for it with a polkit rule";

    fn denied(name: []const u8) bool {
        return std.mem.endsWith(u8, name, ".AccessDenied") or std.mem.endsWith(u8, name, ".NotAuthorized") or std.mem.endsWith(u8, name, ".AuthFailed");
    }

    fn say(why: *[200]u8, comptime fmt: []const u8, args: anytype) void {
        _ = std.fmt.bufPrint(why[0 .. why.len - 1], fmt, args) catch {
            // too long for the buffer: what fits of it
            const text = std.fmt.comptimePrint("{s}", .{fmt});
            const n = @min(text.len, why.len - 1);
            @memcpy(why[0..n], text[0..n]);
        };
    }

    pub fn stop(b: *Bluez) void {
        if (b.thread != null and !b.gone.load(.acquire)) {
            // let go of what this program connected, and stop listening
            for (b.devs) |*d| if (d.ours and d.connected and d.path.len > 0) b.tell(d.path.get(), dev_iface, "Disconnect");
            if (b.adapter.len > 0) b.tell(b.adapter.get(), "org.bluez.Adapter1", "StopDiscovery");
        }
        b.stopping.store(true, .release);
        _ = linux.shutdown(b.sock.fd, linux.SHUT.RDWR);
        if (b.thread) |th| th.join();
        b.sock.close();
        for (&b.waits) |*w| if (w.bytes) |x| b.gpa.free(x);
        for (b.devs) |*d| {
            d.chars.deinit(b.gpa);
            d.watches.deinit(b.gpa);
            b.gpa.free(d.address);
        }
        b.gpa.free(b.devs);
        for (b.heard.items) |*d| b.gpa.free(d.address);
        b.heard.deinit(b.gpa);
        b.gpa.destroy(b);
    }

    pub fn backend(b: *Bluez) radio.Backend {
        return .{ .ctx = b, .seenFn = seenFn, .readFn = readFn, .writeFn = writeFn, .watchFn = watchFn, .latestFn = latestFn, .unwatchFn = unwatchFn };
    }

    pub const Heard = struct { id: [40]u8, name: [248]u8, rssi: i32, age_s: f64 };

    /// The `i`th device heard so far (with `all`); null past the end.
    pub fn nth(b: *Bluez, i: usize) ?Heard {
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        var n: usize = 0;
        for (b.heard.items) |*d| {
            if (d.heard_ms == 0) continue;
            if (n == i) {
                var hd: Heard = .{ .id = @splat(0), .name = @splat(0), .rssi = d.rssi, .age_s = @as(f64, @floatFromInt(nowMs() - d.heard_ms)) / 1000.0 };
                const len = @min(d.address.len, hd.id.len - 1);
                @memcpy(hd.id[0..len], d.address[0..len]);
                @memcpy(hd.name[0..d.name_len], d.name[0..d.name_len]);
                return hd;
            }
            n += 1;
        }
        return null;
    }

    // ---- the bus ----

    fn signIn(b: *Bluez) !void {
        var line: [64]u8 = undefined;
        try b.sock.writeAll("\x00", 3000);
        try b.sock.writeAll(dbus.authLine(&line, linux.getuid()), 3000);
        var buf: [256]u8 = undefined;
        var got: usize = 0;
        const until = nowMs() + 3000;
        while (std.mem.indexOf(u8, buf[0..got], "\r\n") == null) {
            if (got == buf.len or nowMs() > until) return error.NoAnswer;
            // a byte at a time: nothing of the first message may be taken here
            got += try b.sock.readSome(buf[got..][0..1], 200);
        }
        if (!std.mem.startsWith(u8, buf[0..got], "OK ")) return error.Refused;
        try b.sock.writeAll("BEGIN\r\n", 3000);
    }

    fn send(b: *Bluez, bytes: []const u8) !void {
        b.out_lock.lockUncancelable(b.io);
        defer b.out_lock.unlock(b.io);
        try b.sock.writeAll(bytes, 3000);
    }

    /// A call nobody waits for the answer of.
    fn tell(b: *Bluez, path: []const u8, iface: []const u8, member: []const u8) void {
        var buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        b.lock.lockUncancelable(b.io);
        const serial = b.nextSerial();
        b.lock.unlock(b.io);
        const bytes = dbus.encode(fba.allocator(), .{ .kind = .call, .serial = serial, .no_reply = true, .dest = bluez, .path = path, .iface = iface, .member = member }) catch return;
        b.send(bytes) catch {};
    }

    fn nextSerial(b: *Bluez) u32 {
        defer b.serial = if (b.serial == std.math.maxInt(u32)) 1 else b.serial + 1;
        return b.serial;
    }

    /// One call and its answer (an error answer too: look at `kind`), in
    /// `a`. error.NoAnswer when none came within `ms`.
    fn call(b: *Bluez, a: Allocator, msg: dbus.Msg, ms: u32) !dbus.Msg {
        if (b.gone.load(.acquire)) return error.NoAnswer;
        var m = msg;
        var slot: usize = 0;
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            m.serial = b.nextSerial();
            slot = for (&b.waits, 0..) |*w, i| {
                if (w.serial == 0) break i;
            } else return error.Busy;
            b.waits[slot] = .{ .serial = m.serial };
        }
        defer {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            if (b.waits[slot].bytes) |x| b.gpa.free(x);
            b.waits[slot] = .{};
        }
        try b.send(try dbus.encode(a, m));
        const until = nowMs() + ms;
        while (true) {
            {
                b.lock.lockUncancelable(b.io);
                defer b.lock.unlock(b.io);
                if (b.waits[slot].done) {
                    const bytes = try a.dupe(u8, b.waits[slot].bytes orelse return error.NoAnswer);
                    return dbus.decode(bytes) catch error.NoAnswer;
                }
            }
            if (nowMs() > until or b.gone.load(.acquire)) return error.NoAnswer;
            sleepMs(2);
        }
    }

    fn readLoop(b: *Bluez) void {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(b.gpa);
        var chunk: [16384]u8 = undefined;
        defer b.gone.store(true, .release);
        while (!b.stopping.load(.acquire)) {
            const got = b.sock.readSome(&chunk, 200) catch return;
            if (got > 0) pending.appendSlice(b.gpa, chunk[0..got]) catch return;
            while (true) {
                const total = (dbus.need(pending.items) catch return) orelse break;
                if (pending.items.len < total) break;
                b.take(pending.items[0..total]);
                const rest = pending.items.len - total;
                std.mem.copyForwards(u8, pending.items[0..rest], pending.items[total..]);
                pending.shrinkRetainingCapacity(rest);
            }
            b.letGo();
        }
    }

    /// One message off the bus.
    fn take(b: *Bluez, bytes: []const u8) void {
        const m = dbus.decode(bytes) catch return;
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        switch (m.kind) {
            .ret, .err => for (&b.waits) |*w| if (w.serial != 0 and w.serial == m.reply_serial and !w.done) {
                w.bytes = b.gpa.dupe(u8, bytes) catch null;
                w.done = true;
            },
            .signal => {
                var arena_state: std.heap.ArenaAllocator = .init(b.gpa);
                defer arena_state.deinit();
                const vals = dbus.parse(arena_state.allocator(), m.sig, m.body) catch return;
                if (std.mem.eql(u8, m.member, "InterfacesAdded") and vals.len == 2 and vals[0] == .str) {
                    if (vals[1].get(dev_iface)) |props| b.takeDevice(vals[0].str, props, true);
                } else if (std.mem.eql(u8, m.member, "InterfacesRemoved") and vals.len == 2 and vals[0] == .str and vals[1] == .array) {
                    for (vals[1].array) |x| if (x == .str and std.mem.eql(u8, x.str, dev_iface)) b.forget(vals[0].str);
                } else if (std.mem.eql(u8, m.member, "PropertiesChanged") and std.mem.eql(u8, m.iface, props_iface) and vals.len >= 2 and vals[0] == .str) {
                    if (std.mem.eql(u8, vals[0].str, dev_iface)) {
                        if (b.byPath(m.path)) |d| applyDevice(d, vals[1], true);
                        if (vals.len == 3 and vals[2] == .array) for (vals[2].array) |x| {
                            if (x == .str and std.mem.eql(u8, x.str, "RSSI")) if (b.byPath(m.path)) |d| {
                                d.has_rssi = false;
                            };
                        };
                    } else if (std.mem.eql(u8, vals[0].str, char_iface)) {
                        const value = dbus.Value.raw(vals[1].get("Value")) orelse return;
                        for (b.devs) |*d| {
                            if (std.mem.eql(u8, d.reading.get(), m.path)) continue;
                            for (d.watches.items) |*w| if (std.mem.eql(u8, w.path.get(), m.path) and !w.dropped) {
                                w.len = @intCast(@min(value.len, w.bytes.len));
                                @memcpy(w.bytes[0..w.len], value[0..w.len]);
                                w.seq += 1;
                            };
                        }
                    }
                }
            },
            .call => {},
        }
    }

    fn byPath(b: *Bluez, path: []const u8) ?*Dev {
        for (b.devs) |*d| if (d.path.len > 0 and std.mem.eql(u8, d.path.get(), path)) return d;
        for (b.heard.items) |*d| if (std.mem.eql(u8, d.path.get(), path)) return d;
        return null;
    }

    /// BlueZ has an object for a device. One the file does not list is
    /// not kept (but for `discover`).
    fn takeDevice(b: *Bluez, path: []const u8, props: dbus.Value, now: bool) void {
        const address = dbus.Value.text(props.get("Address")) orelse return;
        if (address.len > 40) return;
        var low_buf: [40]u8 = undefined;
        const low = std.ascii.lowerString(&low_buf, address);
        const d: *Dev = for (b.devs) |*x| {
            if (std.mem.eql(u8, x.address, low)) break x;
        } else blk: {
            if (!b.all) return;
            for (b.heard.items) |*x| if (std.mem.eql(u8, x.address, low)) break :blk x;
            const owned = b.gpa.dupe(u8, low) catch return;
            b.heard.append(b.gpa, .{ .address = owned }) catch {
                b.gpa.free(owned);
                return;
            };
            break :blk &b.heard.items[b.heard.items.len - 1];
        };
        d.path.set(path);
        applyDevice(d, props, now);
    }

    /// What BlueZ says of a device. `now`: it says so as it happens (a
    /// signal), so what it advertises was heard just now.
    fn applyDevice(d: *Dev, props: dbus.Value, now: bool) void {
        if (dbus.Value.text(props.get("Name"))) |name| {
            d.name_len = @intCast(@min(name.len, d.name.len - 1));
            @memcpy(d.name[0..d.name_len], name[0..d.name_len]);
        }
        if (dbus.Value.number(props.get("RSSI"))) |rssi| {
            d.rssi = @intCast(std.math.clamp(rssi, -200, 100));
            d.has_rssi = true;
            if (now) d.heard_ms = nowMs();
        }
        // an advertisement that changed no signal strength is one all the same
        if (now and d.has_rssi and (props.get("ManufacturerData") != null or props.get("ServiceData") != null or props.get("TxPower") != null)) d.heard_ms = nowMs();
        if (dbus.Value.flag(props.get("Connected"))) |on| {
            d.connected = on;
            if (!on) {
                d.resolved = false;
                d.ours = false;
                d.chars_known = false;
                d.chars.clearRetainingCapacity();
                // a dropped connection ends every watch on it
                for (d.watches.items) |*w| w.dropped = true;
            }
        }
        if (dbus.Value.flag(props.get("ServicesResolved"))) |on| d.resolved = on;
    }

    fn forget(b: *Bluez, path: []const u8) void {
        const d = b.byPath(path) orelse return;
        d.path = .{};
        d.has_rssi = false;
        d.heard_ms = 0;
        d.connected = false;
        d.resolved = false;
        d.ours = false;
        d.chars_known = false;
        d.chars.clearRetainingCapacity();
        for (d.watches.items) |*w| w.dropped = true;
    }

    /// Lets go of a device this program connected, a while after the last
    /// call, so that other things can connect and it advertises again. A
    /// watched device stays.
    fn letGo(b: *Bluez) void {
        var paths: [8]Path = undefined;
        var n: usize = 0;
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const now = nowMs();
            for (b.devs) |*d| {
                if (!d.connected or !d.ours or d.path.len == 0 or n == paths.len) continue;
                var watched = false;
                for (d.watches.items) |w| watched = watched or !w.dropped;
                if (watched or now - d.used_ms < b.idle_ms) continue;
                d.ours = false;
                paths[n] = d.path;
                n += 1;
            }
        }
        for (paths[0..n]) |*p| b.tell(p.get(), dev_iface, "Disconnect");
    }

    // ---- what the Backend asks ----

    fn find(b: *Bluez, address: []const u8) ?*Dev {
        for (b.devs) |*d| if (std.mem.eql(u8, d.address, address)) return d;
        return null;
    }

    fn seenFn(ctx: *anyopaque, address: []const u8) radio.Seen {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        const d = b.find(address) orelse return .{ .presence = .not_seen };
        const name = d.name[0..d.name_len];
        // a connected device is here; it does not advertise meanwhile
        if (d.connected) return .{ .presence = if (d.has_rssi) radio.presenceOf(d.rssi, 0) else .in_range, .name = name };
        if (!d.has_rssi or d.heard_ms == 0) return .{ .presence = .not_seen, .name = name };
        const age = @as(f64, @floatFromInt(nowMs() - d.heard_ms)) / 1000.0;
        return .{ .presence = radio.presenceOf(d.rssi, age), .name = name };
    }

    /// The device connected and its services known; the path of its
    /// characteristic `uuid`, and whether that one can be watched.
    fn reach(b: *Bluez, a: Allocator, address: []const u8, uuid: []const u8) !Char {
        const want = uuidOf(uuid) orelse return error.NoSuchCharacteristic;
        var path: Path = .{};
        var connected = false;
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const d = b.find(address) orelse return error.NotInRange;
            if (d.path.len == 0) return error.NotInRange;
            path = d.path;
            connected = d.connected;
            d.used_ms = nowMs();
        }
        if (!connected) {
            const r = b.call(a, .{ .kind = .call, .dest = bluez, .path = path.get(), .iface = dev_iface, .member = "Connect" }, connect_ms) catch return error.NotInRange;
            if (r.kind == .err and !std.mem.endsWith(u8, r.error_name, ".AlreadyConnected")) return error.NotInRange;
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const d = b.find(address) orelse return error.NotInRange;
            d.ours = true;
            d.connected = true;
            d.used_ms = nowMs();
        }
        // its services: BlueZ says when it has read them
        const until = nowMs() + resolve_ms;
        while (true) {
            {
                b.lock.lockUncancelable(b.io);
                defer b.lock.unlock(b.io);
                const d = b.find(address) orelse return error.NotInRange;
                if (!d.connected) return error.NotInRange;
                if (d.resolved) break;
            }
            if (nowMs() > until) return error.NoAnswer;
            sleepMs(20);
        }
        var known = false;
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            known = (b.find(address) orelse return error.NotInRange).chars_known;
        }
        if (!known) {
            const r = b.call(a, .{ .kind = .call, .dest = bluez, .path = "/", .iface = om_iface, .member = "GetManagedObjects" }, call_ms) catch return error.NoAnswer;
            if (r.kind == .err) return error.Failed;
            const vals = dbus.parse(a, r.sig, r.body) catch return error.Failed;
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const d = b.find(address) orelse return error.NotInRange;
            d.chars.clearRetainingCapacity();
            if (vals.len == 1 and vals[0] == .array) for (vals[0].array) |obj| {
                if (obj != .fields or obj.fields.len != 2 or obj.fields[0] != .str) continue;
                const p = obj.fields[0].str;
                if (p.len <= path.len or !std.mem.startsWith(u8, p, path.get()) or p[path.len] != '/') continue;
                const props = obj.fields[1].get(char_iface) orelse continue;
                var ch: Char = .{ .uuid = uuidOf(dbus.Value.text(props.get("UUID")) orelse continue) orelse continue, .path = .{}, .notifies = false };
                ch.path.set(p);
                if (ch.path.len == 0) continue;
                if (props.get("Flags")) |flags| if (flags == .array) for (flags.array) |fl| {
                    if (fl == .str and (std.mem.eql(u8, fl.str, "notify") or std.mem.eql(u8, fl.str, "indicate"))) ch.notifies = true;
                };
                try d.chars.append(b.gpa, ch);
            };
            d.chars_known = true;
        }
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        const d = b.find(address) orelse return error.NotInRange;
        d.used_ms = nowMs();
        for (d.chars.items) |ch| if (std.mem.eql(u8, &ch.uuid, &want)) return ch;
        return error.NoSuchCharacteristic;
    }

    /// What an error answer of BlueZ's is, for the server.
    fn refusal(b: *Bluez, address: []const u8, r: dbus.Msg) anyerror {
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        if (b.find(address)) |d| if (!d.connected) return error.NotInRange;
        if (std.mem.endsWith(u8, r.error_name, ".NotSupported")) return error.NotOffered;
        return error.Failed;
    }

    fn touch(b: *Bluez, address: []const u8) void {
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        if (b.find(address)) |d| d.used_ms = nowMs();
    }

    fn noOptions(a: Allocator, w: *dbus.Writer) !void {
        _ = a;
        const m = try w.arrayBegin(8);
        w.arrayEnd(m);
    }

    fn readFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror![]u8 {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        const ch = try b.reach(a, address, uuid);
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            if (b.find(address)) |d| d.reading = ch.path;
        }
        defer {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            if (b.find(address)) |d| d.reading = .{};
        }
        var w: dbus.Writer = .{ .a = a };
        try noOptions(a, &w);
        const r = try b.call(a, .{ .kind = .call, .dest = bluez, .path = ch.path.get(), .iface = char_iface, .member = "ReadValue", .sig = "a{sv}", .body = w.buf.items }, call_ms);
        b.touch(address);
        if (r.kind == .err) return b.refusal(address, r);
        const vals = dbus.parse(a, r.sig, r.body) catch return error.Failed;
        if (vals.len != 1 or vals[0] != .bytes) return error.Failed;
        if (vals[0].bytes.len > 512) return error.TooLong;
        return a.dupe(u8, vals[0].bytes);
    }

    fn writeFn(ctx: *anyopaque, address: []const u8, uuid: []const u8, bytes: []const u8) anyerror!void {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        if (bytes.len > 512) return error.TooLong;
        var arena_state: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const ch = try b.reach(a, address, uuid);
        var w: dbus.Writer = .{ .a = a };
        try w.bytes(bytes);
        try noOptions(a, &w);
        const r = try b.call(a, .{ .kind = .call, .dest = bluez, .path = ch.path.get(), .iface = char_iface, .member = "WriteValue", .sig = "aya{sv}", .body = w.buf.items }, call_ms);
        b.touch(address);
        if (r.kind == .err) return b.refusal(address, r);
    }

    fn watchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) anyerror!void {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        var arena_state: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const ch = try b.reach(a, address, uuid);
        if (!ch.notifies) return error.NotOffered;
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const d = b.find(address) orelse return error.NotInRange;
            // watching twice is not an error
            for (d.watches.items) |w| if (std.mem.eql(u8, &w.uuid, &ch.uuid) and !w.dropped) return;
            var i: usize = 0;
            while (i < d.watches.items.len) {
                if (std.mem.eql(u8, &d.watches.items[i].uuid, &ch.uuid)) _ = d.watches.swapRemove(i) else i += 1;
            }
            // before it is asked for: a value may come ahead of the answer
            try d.watches.append(b.gpa, .{ .uuid = ch.uuid, .path = ch.path });
        }
        const r = b.call(a, .{ .kind = .call, .dest = bluez, .path = ch.path.get(), .iface = char_iface, .member = "StartNotify" }, call_ms) catch |e| {
            b.dropWatch(address, &ch.uuid);
            return e;
        };
        if (r.kind == .err and !std.mem.endsWith(u8, r.error_name, ".InProgress")) {
            b.dropWatch(address, &ch.uuid);
            return b.refusal(address, r);
        }
    }

    fn dropWatch(b: *Bluez, address: []const u8, uuid: *const Uuid) void {
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        const d = b.find(address) orelse return;
        for (d.watches.items, 0..) |w, i| if (std.mem.eql(u8, &w.uuid, uuid)) {
            _ = d.watches.swapRemove(i);
            return;
        };
    }

    fn latestFn(ctx: *anyopaque, a: Allocator, address: []const u8, uuid: []const u8) anyerror!?radio.Latest {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        const want = uuidOf(uuid) orelse return error.NotWatched;
        b.lock.lockUncancelable(b.io);
        defer b.lock.unlock(b.io);
        const d = b.find(address) orelse return error.NotInRange;
        for (d.watches.items, 0..) |*w, i| {
            if (!std.mem.eql(u8, &w.uuid, &want)) continue;
            if (w.dropped) {
                // said once; after that it is not watched
                _ = d.watches.swapRemove(i);
                return error.NotInRange;
            }
            if (w.seq == 0) return null;
            return .{ .bytes = try a.dupe(u8, w.bytes[0..w.len]), .seq = w.seq };
        }
        return error.NotWatched;
    }

    fn unwatchFn(ctx: *anyopaque, address: []const u8, uuid: []const u8) void {
        const b: *Bluez = @ptrCast(@alignCast(ctx));
        const want = uuidOf(uuid) orelse return;
        var path: Path = .{};
        {
            b.lock.lockUncancelable(b.io);
            defer b.lock.unlock(b.io);
            const d = b.find(address) orelse return;
            for (d.watches.items, 0..) |w, i| if (std.mem.eql(u8, &w.uuid, &want)) {
                if (!w.dropped and d.connected) path = w.path;
                _ = d.watches.swapRemove(i);
                break;
            };
            d.used_ms = nowMs();
        }
        if (path.len > 0) b.tell(path.get(), char_iface, "StopNotify");
    }
};

// ---- tests: against a stand-in for the bus and BlueZ on a socket of its own ----

const t = std.testing;

/// A bus with BlueZ behind it, as much as the backend asks of them: one
/// strap that is near, with a battery level (read), a heart rate (sent on
/// its own) and a switch (read and written), and one lamp that was heard
/// once and does not connect.
const Fake = struct {
    listen_fd: linux.fd_t,
    sock: ?Sock = null,
    thread: std.Thread = undefined,
    out_lock: std.Io.Mutex = .init,
    lock: std.Io.Mutex = .init,
    serial: u32 = 1,
    connected: bool = false,
    switch_value: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 },
    switch_len: usize = 1,
    notifying: bool = false,
    /// What was asked, a member name a line.
    asked: [2048]u8 = undefined,
    asked_len: usize = 0,
    refuse_scan: bool = false,
    no_adapter: bool = false,
    path_buf: [108]u8 = undefined,
    path_len: usize = 0,

    const strap = "/org/bluez/hci0/dev_C4_7C_8D_12_34_56";
    const lamp = "/org/bluez/hci0/dev_A4_C1_38_AA_BB_CC";
    const battery = strap ++ "/service000a/char000b";
    const heart = strap ++ "/service000c/char000d";
    const toggle = strap ++ "/service000e/char000f";

    fn init(f: *Fake, dir: []const u8) !void {
        f.* = .{ .listen_fd = undefined };
        const p = try std.fmt.bufPrint(&f.path_buf, "{s}/bus", .{dir});
        f.path_len = p.len;
        var addr: linux.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(addr.path[0..p.len], p);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (failed(rc)) return error.NoSocket;
        f.listen_fd = @intCast(rc);
        if (failed(linux.bind(f.listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) return error.NoSocket;
        if (failed(linux.listen(f.listen_fd, 1))) return error.NoSocket;
        f.thread = try std.Thread.spawn(.{}, run, .{f});
    }

    fn path(f: *const Fake) []const u8 {
        return f.path_buf[0..f.path_len];
    }

    fn deinit(f: *Fake) void {
        _ = linux.shutdown(f.listen_fd, linux.SHUT.RDWR);
        if (f.sock) |s| _ = linux.shutdown(s.fd, linux.SHUT.RDWR);
        f.thread.join();
        _ = linux.close(f.listen_fd);
        if (f.sock) |s| s.close();
    }

    fn wasAsked(f: *Fake, member: []const u8) usize {
        f.lock.lockUncancelable(t.io);
        defer f.lock.unlock(t.io);
        return std.mem.count(u8, f.asked[0..f.asked_len], member);
    }

    fn put(f: *Fake, m: dbus.Msg) void {
        var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena_state.deinit();
        var msg = m;
        f.out_lock.lockUncancelable(t.io);
        defer f.out_lock.unlock(t.io);
        msg.serial = f.serial;
        f.serial += 1;
        msg.sender = ":1.4";
        const bytes = dbus.encode(arena_state.allocator(), msg) catch return;
        if (f.sock) |s| s.writeAll(bytes, 3000) catch {};
    }

    /// PropertiesChanged of `iface` at `at`, with what `fill` writes.
    fn changed(f: *Fake, at: []const u8, iface: []const u8, ctx: anytype, comptime fill: fn (@TypeOf(ctx), *dbus.Writer) anyerror!void) void {
        var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena_state.deinit();
        var w: dbus.Writer = .{ .a = arena_state.allocator() };
        w.string(iface) catch return;
        const m = w.arrayBegin(8) catch return;
        fill(ctx, &w) catch return;
        w.arrayEnd(m);
        const none = w.arrayBegin(4) catch return;
        w.arrayEnd(none);
        f.put(.{ .kind = .signal, .path = at, .iface = props_iface, .member = "PropertiesChanged", .sig = "sa{sv}as", .body = w.buf.items });
    }

    fn rssi(v: i16, w: *dbus.Writer) !void {
        try w.entryI16("RSSI", v);
    }
    fn link(on: bool, w: *dbus.Writer) !void {
        try w.entryBool("Connected", on);
    }
    fn resolved(on: bool, w: *dbus.Writer) !void {
        try w.entryBool("ServicesResolved", on);
    }
    fn value(v: []const u8, w: *dbus.Writer) !void {
        try w.entryBytes("Value", v);
    }

    /// The strap goes out of reach, as BlueZ says it.
    fn drop(f: *Fake) void {
        f.lock.lockUncancelable(t.io);
        f.connected = false;
        f.notifying = false;
        f.lock.unlock(t.io);
        f.changed(strap, dev_iface, false, link);
    }

    fn run(f: *Fake) void {
        const rc = linux.accept4(f.listen_fd, null, null, linux.SOCK.CLOEXEC);
        if (failed(rc)) return;
        const s: Sock = .{ .fd = @intCast(rc) };
        f.sock = s;
        // the sign-in: a zero byte, AUTH, then BEGIN
        var buf: [16384]u8 = undefined;
        var got: usize = 0;
        while (std.mem.indexOf(u8, buf[0..got], "\r\n") == null) got += s.readSome(buf[got..][0..1], 1000) catch return;
        if (!std.mem.eql(u8, buf[0..got], "\x00AUTH EXTERNAL " ++ "") and std.mem.indexOf(u8, buf[0..got], "AUTH EXTERNAL ") == null) return;
        s.writeAll("OK 1234deadbeef\r\n", 1000) catch return;
        got = 0;
        while (std.mem.indexOf(u8, buf[0..got], "BEGIN\r\n") == null) got += s.readSome(buf[got..][0..1], 1000) catch return;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(t.allocator);
        while (true) {
            const n = s.readSome(&buf, 200) catch return;
            pending.appendSlice(t.allocator, buf[0..n]) catch return;
            while (true) {
                const total = (dbus.need(pending.items) catch return) orelse break;
                if (pending.items.len < total) break;
                f.answer(pending.items[0..total]);
                const rest = pending.items.len - total;
                std.mem.copyForwards(u8, pending.items[0..rest], pending.items[total..]);
                pending.shrinkRetainingCapacity(rest);
            }
        }
    }

    fn ok(f: *Fake, to: dbus.Msg, sig: []const u8, body: []const u8) void {
        if (to.no_reply) return;
        f.put(.{ .kind = .ret, .reply_serial = to.serial, .dest = ":1.9", .sig = sig, .body = body });
    }

    fn no(f: *Fake, to: dbus.Msg, name: []const u8) void {
        if (to.no_reply) return;
        f.put(.{ .kind = .err, .reply_serial = to.serial, .dest = ":1.9", .error_name = name });
    }

    fn answer(f: *Fake, bytes: []const u8) void {
        var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const m = dbus.decode(bytes) catch return;
        {
            f.lock.lockUncancelable(t.io);
            defer f.lock.unlock(t.io);
            const line = std.fmt.bufPrint(f.asked[f.asked_len..], "{s}\n", .{m.member}) catch "";
            f.asked_len += line.len;
        }
        var w: dbus.Writer = .{ .a = a };
        const is = struct {
            fn is(msg: dbus.Msg, member: []const u8) bool {
                return std.mem.eql(u8, msg.member, member);
            }
        }.is;
        if (is(m, "Hello")) {
            w.string(":1.9") catch return;
            return f.ok(m, "s", w.buf.items);
        }
        if (is(m, "AddMatch") or is(m, "SetDiscoveryFilter") or is(m, "StopDiscovery") or is(m, "StopNotify")) return f.ok(m, "", "");
        if (is(m, "GetManagedObjects")) {
            f.objects(&w) catch return;
            return f.ok(m, "a{oa{sa{sv}}}", w.buf.items);
        }
        if (is(m, "StartDiscovery")) {
            if (f.refuse_scan) return f.no(m, "org.freedesktop.DBus.Error.AccessDenied");
            f.ok(m, "", "");
            // the strap is heard, strongly
            return f.changed(strap, dev_iface, @as(i16, -50), rssi);
        }
        if (is(m, "Connect")) {
            if (!std.mem.eql(u8, m.path, strap)) return f.no(m, "org.bluez.Error.Failed");
            f.lock.lockUncancelable(t.io);
            f.connected = true;
            f.lock.unlock(t.io);
            f.changed(strap, dev_iface, true, link);
            f.ok(m, "", "");
            return f.changed(strap, dev_iface, true, resolved);
        }
        if (is(m, "Disconnect")) {
            f.drop();
            return f.ok(m, "", "");
        }
        if (is(m, "ReadValue")) {
            const v: []const u8 = if (std.mem.eql(u8, m.path, battery)) &.{0x5a} else if (std.mem.eql(u8, m.path, toggle)) f.switch_value[0..f.switch_len] else return f.no(m, "org.bluez.Error.NotPermitted");
            w.bytes(v) catch return;
            // BlueZ says the value it read as a change of the property too
            f.changed(m.path, char_iface, v, value);
            return f.ok(m, "ay", w.buf.items);
        }
        if (is(m, "WriteValue")) {
            if (!std.mem.eql(u8, m.path, toggle)) return f.no(m, "org.bluez.Error.NotPermitted");
            const vals = dbus.parse(a, m.sig, m.body) catch return f.no(m, "org.bluez.Error.InvalidArguments");
            if (vals.len != 2 or vals[0] != .bytes or vals[0].bytes.len > f.switch_value.len) return f.no(m, "org.bluez.Error.InvalidArguments");
            f.switch_len = vals[0].bytes.len;
            @memcpy(f.switch_value[0..f.switch_len], vals[0].bytes);
            return f.ok(m, "", "");
        }
        if (is(m, "StartNotify")) {
            if (!std.mem.eql(u8, m.path, heart)) return f.no(m, "org.bluez.Error.NotSupported");
            f.lock.lockUncancelable(t.io);
            f.notifying = true;
            f.lock.unlock(t.io);
            f.ok(m, "", "");
            f.changed(heart, char_iface, @as([]const u8, &.{ 0, 0x3e }), value);
            return f.changed(heart, char_iface, @as([]const u8, &.{ 0, 0x3e }), value);
        }
        f.no(m, "org.freedesktop.DBus.Error.UnknownMethod");
    }

    fn objects(f: *Fake, w: *dbus.Writer) !void {
        const all = try w.arrayBegin(8);
        if (!f.no_adapter) {
            try w.pad(8);
            try w.string("/org/bluez/hci0");
            const ifaces = try w.arrayBegin(8);
            try w.pad(8);
            try w.string("org.bluez.Adapter1");
            const props = try w.arrayBegin(8);
            try w.entryBool("Powered", true);
            w.arrayEnd(props);
            w.arrayEnd(ifaces);
        }
        inline for (.{ .{ strap, "C4:7C:8D:12:34:56", "Polar H10" }, .{ lamp, "A4:C1:38:AA:BB:CC", "Lamp" }, .{ "/org/bluez/hci0/dev_11_22_33_44_55_66", "11:22:33:44:55:66", "A neighbour's" } }) |d| {
            try w.pad(8);
            try w.string(d[0]);
            const ifaces = try w.arrayBegin(8);
            try w.pad(8);
            try w.string(dev_iface);
            const props = try w.arrayBegin(8);
            try w.entryStr("Address", d[1]);
            try w.entryStr("Name", d[2]);
            try w.entryI16("RSSI", -70);
            try w.entryBool("Connected", f.connected and std.mem.eql(u8, d[0], strap));
            w.arrayEnd(props);
            w.arrayEnd(ifaces);
        }
        if (f.connected) inline for (.{ .{ battery, "00002a19-0000-1000-8000-00805f9b34fb", "read" }, .{ heart, "00002A37-0000-1000-8000-00805F9B34FB", "notify" }, .{ toggle, "0000ff01-0000-1000-8000-00805f9b34fb", "write" } }) |c| {
            try w.pad(8);
            try w.string(c[0]);
            const ifaces = try w.arrayBegin(8);
            try w.pad(8);
            try w.string(char_iface);
            const props = try w.arrayBegin(8);
            try w.entryStr("UUID", c[1]);
            try w.entryPath("Service", strap ++ "/service000a");
            try w.entryStrs("Flags", &.{ "read", c[2] });
            w.arrayEnd(props);
            w.arrayEnd(ifaces);
        };
        w.arrayEnd(all);
    }
};

const strap_addr = "c4:7c:8d:12:34:56";
const lamp_addr = "a4:c1:38:aa:bb:cc";
const battery_uuid = "00002a19-0000-1000-8000-00805f9b34fb";
const heart_uuid = "00002a37-0000-1000-8000-00805f9b34fb";
const toggle_uuid = "0000ff01-0000-1000-8000-00805f9b34fb";

fn waitFor(comptime what: []const u8, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 10) {
        if (cond(ctx)) return;
        sleepMs(10);
    }
    std.debug.print("never: {s}\n", .{what});
    return error.TestExpectedCondition;
}

const TestBus = struct {
    tmp: t.TmpDir,
    fake: Fake = undefined,
    dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,

    fn init(tb: *TestBus) !void {
        tb.* = .{ .tmp = t.tmpDir(.{}) };
        const n = try tb.tmp.dir.realPath(t.io, &tb.dir_buf);
        try tb.fake.init(tb.dir_buf[0..n]);
    }
    fn deinit(tb: *TestBus) void {
        tb.fake.deinit();
        tb.tmp.cleanup();
    }
};

test "a_listed_device_is_seen_read_written_and_let_go_and_an_unlisted_one_is_not_kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tb: TestBus = undefined;
    try tb.init();
    defer tb.deinit();
    var why: [200]u8 = undefined;
    const b = try Bluez.start(t.allocator, t.io, &.{ "C4:7C:8D:12:34:56", lamp_addr }, false, .{ .bus = tb.fake.path(), .idle_ms = 300 }, &why);
    defer b.stop();
    const r = b.backend();
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // heard once the bus says so; BlueZ knowing a device from before is not hearing it
    try waitFor("the strap is near", r, struct {
        fn f(x: radio.Backend) bool {
            return x.seen(strap_addr).presence == .near;
        }
    }.f);
    try t.expectEqualStrings("Polar H10", r.seen(strap_addr).name);
    try t.expectEqual(radio.Presence.not_seen, r.seen(lamp_addr).presence);
    try t.expectEqual(radio.Presence.not_seen, r.seen("11:22:33:44:55:66").presence);
    // nothing is kept of the neighbour's
    try t.expectEqual(@as(usize, 0), b.heard.items.len);
    try t.expect(b.nth(0) == null);

    // a read connects, learns the services and reads
    try t.expectEqualSlices(u8, &.{0x5a}, try r.read(a, strap_addr, battery_uuid));
    try t.expectEqual(@as(usize, 1), tb.fake.wasAsked("Connect"));
    // a write, read back
    try r.write(strap_addr, toggle_uuid, &.{ 0, 7 });
    try t.expectEqualSlices(u8, &.{ 0, 7 }, try r.read(a, strap_addr, toggle_uuid));
    // one connection for the three calls; a connected device is here
    try t.expectEqual(@as(usize, 1), tb.fake.wasAsked("Connect"));
    try t.expectEqual(radio.Presence.near, r.seen(strap_addr).presence);
    // what the device does not have, and what it will not give
    try t.expectError(error.NoSuchCharacteristic, r.read(a, strap_addr, "0000aaaa-0000-1000-8000-00805f9b34fb"));
    try t.expectError(error.Failed, r.read(a, strap_addr, heart_uuid));
    // a device that was never heard, and one that does not connect
    try t.expectError(error.NotInRange, r.read(a, "11:22:33:44:55:66", battery_uuid));
    try t.expectError(error.NotInRange, r.read(a, lamp_addr, battery_uuid));

    // let go a while after the last call
    try waitFor("the strap is let go", &tb.fake, struct {
        fn f(x: *Fake) bool {
            return x.wasAsked("Disconnect") == 1;
        }
    }.f);
    // and connected again for the next
    try t.expectEqualSlices(u8, &.{0x5a}, try r.read(a, strap_addr, battery_uuid));
    // (the lamp was asked once, in vain)
    try t.expectEqual(@as(usize, 3), tb.fake.wasAsked("Connect"));
}

test "a_watched_characteristic_keeps_the_connection_until_it_drops" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tb: TestBus = undefined;
    try tb.init();
    defer tb.deinit();
    var why: [200]u8 = undefined;
    const b = try Bluez.start(t.allocator, t.io, &.{strap_addr}, false, .{ .bus = tb.fake.path(), .idle_ms = 150 }, &why);
    defer b.stop();
    const r = b.backend();
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try t.expectError(error.NotWatched, r.latest(a, strap_addr, heart_uuid));
    // one that neither notifies nor indicates
    try t.expectError(error.NotOffered, r.watch(strap_addr, battery_uuid));
    try r.watch(strap_addr, heart_uuid);
    try r.watch(strap_addr, heart_uuid);
    try t.expectEqual(@as(usize, 1), tb.fake.wasAsked("StartNotify"));
    // two equal values in a row are two
    try waitFor("two values came", r, struct {
        fn f(x: radio.Backend) bool {
            var buf: [600]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            const got = (x.latest(fba.allocator(), strap_addr, heart_uuid) catch return false) orelse return false;
            return got.seq == 2;
        }
    }.f);
    try t.expectEqualSlices(u8, &.{ 0, 0x3e }, (try r.latest(a, strap_addr, heart_uuid)).?.bytes);
    // a read's own answer is not a value the device sent
    _ = try r.read(a, strap_addr, battery_uuid);
    try t.expectEqual(@as(u64, 2), (try r.latest(a, strap_addr, heart_uuid)).?.seq);
    // watched: not let go
    sleepMs(500);
    try t.expectEqual(@as(usize, 0), tb.fake.wasAsked("Disconnect"));
    // the connection drops: said once, then the watch is over
    tb.fake.drop();
    try waitFor("the drop is known", r, struct {
        fn f(x: radio.Backend) bool {
            var buf: [600]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&buf);
            _ = x.latest(fba.allocator(), strap_addr, heart_uuid) catch |e| return e == error.NotInRange;
            return false;
        }
    }.f);
    try t.expectError(error.NotWatched, r.latest(a, strap_addr, heart_uuid));
    // watched again, and unwatched: then it is let go
    try r.watch(strap_addr, heart_uuid);
    r.unwatch(strap_addr, heart_uuid);
    try t.expectError(error.NotWatched, r.latest(a, strap_addr, heart_uuid));
    try waitFor("let go after the unwatch", &tb.fake, struct {
        fn f(x: *Fake) bool {
            return x.wasAsked("StopNotify") == 1 and x.wasAsked("Disconnect") >= 1;
        }
    }.f);
}

test "why_bluetooth_cannot_be_used_is_said_and_discover_hears_everything" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var why: [200]u8 = undefined;
    // no bus at all
    try t.expectError(error.NoBluetooth, Bluez.start(t.allocator, t.io, &.{}, false, .{ .bus = "/nonexistent/bus" }, &why));
    try t.expect(std.mem.startsWith(u8, std.mem.sliceTo(&why, 0), "the system's D-Bus is not there (/nonexistent/bus)"));
    {
        var tb: TestBus = undefined;
        try tb.init();
        defer tb.deinit();
        tb.fake.no_adapter = true;
        // with devices listed: what was made for them is freed, once
        try t.expectError(error.NoBluetooth, Bluez.start(t.allocator, t.io, &.{ strap_addr, lamp_addr }, false, .{ .bus = tb.fake.path() }, &why));
        try t.expectEqualStrings("BlueZ knows no Bluetooth adapter on this machine", std.mem.sliceTo(&why, 0));
    }
    {
        var tb: TestBus = undefined;
        try tb.init();
        defer tb.deinit();
        tb.fake.refuse_scan = true;
        try t.expectError(error.NoBluetooth, Bluez.start(t.allocator, t.io, &.{}, false, .{ .bus = tb.fake.path() }, &why));
        try t.expect(std.mem.startsWith(u8, std.mem.sliceTo(&why, 0), "this user may not use Bluetooth: add it to the bluetooth group"));
    }
    {
        // `discover`: the owner's own look at everything in range
        var tb: TestBus = undefined;
        try tb.init();
        defer tb.deinit();
        const b = try Bluez.start(t.allocator, t.io, &.{}, true, .{ .bus = tb.fake.path() }, &why);
        defer b.stop();
        try waitFor("the strap was heard", b, struct {
            fn f(x: *Bluez) bool {
                return x.nth(0) != null;
            }
        }.f);
        const hd = b.nth(0).?;
        try t.expectEqualStrings(strap_addr, std.mem.sliceTo(&hd.id, 0));
        try t.expectEqualStrings("Polar H10", std.mem.sliceTo(&hd.name, 0));
        try t.expectEqual(@as(i32, -50), hd.rssi);
        // known to BlueZ, not heard now: not listed
        try t.expect(b.nth(1) == null);
    }
}
