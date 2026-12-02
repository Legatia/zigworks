//! The device file: which devices the agent may see, what each reading is
//! called, and what may be written.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const gatt = @import("gatt.zig");

pub const Reading = struct {
    name: []const u8,
    uuid: []const u8,
    kind: gatt.Kind,
};

pub const Write = struct {
    name: []const u8,
    uuid: []const u8,
    kind: gatt.WKind,
    /// After the write, this reading should say this word.
    expect_reading: []const u8 = "",
    expect_word: []const u8 = "",
};

pub const Device = struct {
    key: []const u8,
    address: []const u8,
    /// What the device should call itself; empty: not checked.
    name: []const u8 = "",
    guarded: bool = false,
    readings: []Reading = &.{},
    writes: []Write = &.{},
    max_connect_per_hour: u32 = 60,
    writes_per_minute: u32 = 6,

    pub fn reading(d: *const Device, name: []const u8) ?*const Reading {
        for (d.readings) |*r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    pub fn write(d: *const Device, name: []const u8) ?*const Write {
        for (d.writes) |*w| if (std.mem.eql(u8, w.name, name)) return w;
        return null;
    }
};

pub const Config = struct {
    devices: []Device = &.{},
    log_path: []const u8 = "",

    pub fn device(c: *const Config, key: []const u8) ?*const Device {
        for (c.devices) |*d| if (std.mem.eql(u8, d.key, key)) return d;
        return null;
    }

    pub fn index(c: *const Config, d: *const Device) usize {
        return (@intFromPtr(d) - @intFromPtr(c.devices.ptr)) / @sizeOf(Device);
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, text, diag);
    if (c.log_path.len > 0 and !std.fs.path.isAbsolute(c.log_path))
        c.log_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.log_path });
    return c;
}

const Pending = struct {
    dev: Device,
    line: usize,
    readings: std.ArrayList(Reading) = .empty,
    writes: std.ArrayList(Write) = .empty,
};

pub fn parse(a: Allocator, text: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, text, &bad) catch {
        diag.* = .{ .line = bad, .what = "not a section or key = value" };
        return error.BadConfig;
    };
    var cfg: Config = .{};
    var pending: std.ArrayList(Pending) = .empty;
    for (entries) |e| {
        if (e.section.len == 0) return fail(diag, e.line, "a key before any [section]");
        if (e.name.len > 0) return fail(diag, e.line, "a section is one word: [strap]");
        if (eql(e.section, "blemcp")) {
            if (eql(e.key, "log")) cfg.log_path = e.value else return fail(diag, e.line, try std.fmt.allocPrint(a, "[blemcp] has no key called {s}", .{e.key}));
            continue;
        }
        if (!word(e.section)) return fail(diag, e.line, "a device is named in lower-case letters, digits and _");
        const p = for (pending.items) |*x| {
            if (eql(x.dev.key, e.section)) break x;
        } else blk: {
            try pending.append(a, .{ .dev = .{ .key = e.section, .address = "" }, .line = e.line });
            break :blk &pending.items[pending.items.len - 1];
        };
        if (eql(e.key, "address")) {
            if (e.value.len == 0) return fail(diag, e.line, "address is empty");
            p.dev.address = try std.ascii.allocLowerString(a, e.value);
        } else if (eql(e.key, "name")) {
            p.dev.name = e.value;
        } else if (eql(e.key, "guarded")) {
            p.dev.guarded = yes(e.value) orelse return fail(diag, e.line, "guarded is true or false");
        } else if (eql(e.key, "max_connect_per_hour")) {
            p.dev.max_connect_per_hour = count(e.value) orelse return fail(diag, e.line, "max_connect_per_hour is a number from 1 to 3600");
        } else if (eql(e.key, "writes_per_minute")) {
            p.dev.writes_per_minute = count(e.value) orelse return fail(diag, e.line, "writes_per_minute is a number from 1 to 3600");
        } else if (std.mem.startsWith(u8, e.key, "reading.")) {
            const name = e.key["reading.".len..];
            if (!word(name)) return fail(diag, e.line, "a reading is named in lower-case letters, digits and _");
            for (p.readings.items) |r| if (eql(r.name, name)) return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} has two readings called {s}", .{ e.section, name }));
            try p.readings.append(a, try readingOf(a, name, e.value, e.line, diag));
        } else if (std.mem.startsWith(u8, e.key, "write.")) {
            const name = e.key["write.".len..];
            if (!word(name)) return fail(diag, e.line, "a write is named in lower-case letters, digits and _");
            for (p.writes.items) |w| if (eql(w.name, name)) return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} has two writes called {s}", .{ e.section, name }));
            try p.writes.append(a, try writeOf(a, name, e.value, e.line, diag));
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a device has no key called {s}", .{e.key}));
    }
    var devices: std.ArrayList(Device) = .empty;
    for (pending.items) |*p| {
        if (p.dev.address.len == 0) return fail(diag, p.line, try std.fmt.allocPrint(a, "{s} has no address", .{p.dev.key}));
        for (devices.items) |d| if (eql(d.address, p.dev.address)) return fail(diag, p.line, try std.fmt.allocPrint(a, "{s} and {s} have the same address", .{ d.key, p.dev.key }));
        for (p.writes.items) |w| {
            if (w.expect_reading.len == 0) continue;
            for (p.readings.items) |r| {
                if (eql(r.name, w.expect_reading)) break;
            } else return fail(diag, p.line, try std.fmt.allocPrint(a, "{s}: write.{s} expects a reading called {s}, and there is none", .{ p.dev.key, w.name, w.expect_reading }));
        }
        p.dev.readings = p.readings.items;
        p.dev.writes = p.writes.items;
        try devices.append(a, p.dev);
    }
    if (devices.items.len == 0) return fail(diag, 0, "the file lists no device");
    cfg.devices = devices.items;
    return cfg;
}

/// "heart_rate", or "UUID, format" with a unit ("percent", "0.1 °C") or,
/// for a map, its words ("0=locked 1=unlocked").
fn readingOf(a: Allocator, name: []const u8, value: []const u8, line: usize, diag: *Diag) !Reading {
    var parts: [3][]const u8 = .{ "", "", "" };
    const n = split(value, &parts);
    if (n == 1) {
        const s = std.meta.stringToEnum(gatt.Std, parts[0]) orelse
            return fail(diag, line, try std.fmt.allocPrint(a, "no standard reading called {s}; a reading of your own is: UUID, format, unit", .{parts[0]}));
        return .{ .name = name, .uuid = (try gatt.uuid(a, s.short())).?, .kind = .{ .standard = s } };
    }
    const id = (try gatt.uuid(a, parts[0])) orelse return fail(diag, line, try std.fmt.allocPrint(a, "{s} is not a UUID", .{parts[0]}));
    const format = std.meta.stringToEnum(gatt.Format, parts[1]) orelse
        return fail(diag, line, try std.fmt.allocPrint(a, "no format called {s}; there are: u8, u16le, s16le, u32le, f32le, utf8, map, hex", .{parts[1]}));
    var c: gatt.Custom = .{ .format = format };
    if (format == .map) {
        var map: std.ArrayList(gatt.MapEntry) = .empty;
        var it = std.mem.tokenizeAny(u8, parts[2], " \t");
        while (it.next()) |tok| {
            const eq = std.mem.indexOfScalar(u8, tok, '=') orelse return fail(diag, line, "a map is written 0=locked 1=unlocked");
            const v = std.fmt.parseInt(u32, tok[0..eq], 10) catch return fail(diag, line, "a map is written 0=locked 1=unlocked");
            if (!word(tok[eq + 1 ..])) return fail(diag, line, "a map's words are lower-case letters, digits and _");
            try map.append(a, .{ .value = v, .word = tok[eq + 1 ..] });
        }
        if (map.items.len == 0) return fail(diag, line, "a map needs its words: 0=locked 1=unlocked");
        c.map = map.items;
    } else if (parts[2].len > 0) {
        if (format == .utf8 or format == .hex) return fail(diag, line, "utf8 and hex take no unit");
        const sp = std.mem.indexOfAny(u8, parts[2], " \t");
        const first = parts[2][0 .. sp orelse parts[2].len];
        if (std.fmt.parseFloat(f64, first)) |scale| {
            if (!std.math.isFinite(scale) or scale == 0) return fail(diag, line, "a scale is a number other than 0");
            c.scale = scale;
            c.unit = if (sp) |i| std.mem.trim(u8, parts[2][i..], " \t") else "";
        } else |_| c.unit = parts[2];
        if (c.unit.len > 16) return fail(diag, line, "a unit is at most 16 bytes");
    }
    return .{ .name = name, .uuid = id, .kind = .{ .custom = c } };
}

/// "UUID, u8, 0..100" or "UUID, const, 01", and after either, optionally,
/// what a reading should say once it took: "state=locked".
fn writeOf(a: Allocator, name: []const u8, value: []const u8, line: usize, diag: *Diag) !Write {
    var parts: [4][]const u8 = .{ "", "", "", "" };
    const n = split(value, &parts);
    if (n < 3) return fail(diag, line, "a write is: UUID, u8, 0..100 or UUID, const, 01");
    const id = (try gatt.uuid(a, parts[0])) orelse return fail(diag, line, try std.fmt.allocPrint(a, "{s} is not a UUID", .{parts[0]}));
    var w: Write = .{ .name = name, .uuid = id, .kind = undefined };
    if (eql(parts[1], "const")) {
        const bytes = (try gatt.unhex(a, parts[2])) orelse return fail(diag, line, "a const write is hex bytes: 01 or 01 ff");
        if (bytes.len > 20) return fail(diag, line, "a const write is at most 20 bytes");
        w.kind = .{ .fixed = bytes };
    } else {
        const format = std.meta.stringToEnum(gatt.WFormat, parts[1]) orelse
            return fail(diag, line, try std.fmt.allocPrint(a, "a write can't be {s}; it is u8, u16le, s16le or const", .{parts[1]}));
        const dots = std.mem.indexOf(u8, parts[2], "..") orelse return fail(diag, line, "a write's range is written 0..100");
        const min = std.fmt.parseFloat(f64, std.mem.trim(u8, parts[2][0..dots], " ")) catch return fail(diag, line, "a write's range is written 0..100");
        const max = std.fmt.parseFloat(f64, std.mem.trim(u8, parts[2][dots + 2 ..], " ")) catch return fail(diag, line, "a write's range is written 0..100");
        if (!(min <= max)) return fail(diag, line, "a write's range runs from the smaller number to the larger");
        w.kind = .{ .number = .{ .format = format, .min = min, .max = max } };
    }
    if (parts[3].len > 0) {
        const eq = std.mem.indexOfScalar(u8, parts[3], '=') orelse return fail(diag, line, "what a write should leave is written reading=word");
        w.expect_reading = parts[3][0..eq];
        w.expect_word = parts[3][eq + 1 ..];
        if (!word(w.expect_reading) or !word(w.expect_word)) return fail(diag, line, "what a write should leave is written reading=word");
    }
    return w;
}

/// Splits at commas into at most `out.len` trimmed parts; the last keeps
/// any further commas.
fn split(s: []const u8, out: [][]const u8) usize {
    var rest = s;
    var n: usize = 0;
    while (n < out.len) {
        if (n + 1 == out.len) {
            out[n] = std.mem.trim(u8, rest, " \t");
            return n + 1;
        }
        const c = std.mem.indexOfScalar(u8, rest, ',') orelse {
            out[n] = std.mem.trim(u8, rest, " \t");
            return n + 1;
        };
        out[n] = std.mem.trim(u8, rest[0..c], " \t");
        rest = rest[c + 1 ..];
        n += 1;
    }
    return n;
}

fn fail(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn yes(s: []const u8) ?bool {
    if (eql(s, "true") or eql(s, "yes")) return true;
    if (eql(s, "false") or eql(s, "no")) return false;
    return null;
}

fn count(s: []const u8) ?u32 {
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v >= 1 and v <= 3600) v else null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const testing = std.testing;

pub const example =
    \\[blemcp]
    \\log = ble.log
    \\
    \\[strap]
    \\address = C4:7C:8D:12:34:56
    \\name = Polar H10
    \\reading.heart_rate = heart_rate
    \\reading.battery = battery
    \\max_connect_per_hour = 30
    \\
    \\[desk_lamp]
    \\address = F0:99:19:AA:BB:CC
    \\reading.level = 0000ff01-1212-efde-1523-785feabcd123, u8, percent
    \\write.level = 0000ff01-1212-efde-1523-785feabcd123, u8, 0..100
    \\writes_per_minute = 3
    \\
    \\[front_door]
    \\address = D0:03:DF:11:22:33
    \\guarded = true
    \\reading.state = 0000a001-1212-efde-1523-785feabcd123, map, 0=locked 1=unlocked
    \\write.lock = 0000a002-1212-efde-1523-785feabcd123, const, 01, state=locked
    \\
;

test "the_example_file_reads_as_three_devices" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const c = try parse(a, example, &d);
    try testing.expectEqual(@as(usize, 3), c.devices.len);
    try testing.expectEqualStrings("ble.log", c.log_path);
    const strap = c.device("strap").?;
    try testing.expectEqualStrings("c4:7c:8d:12:34:56", strap.address);
    try testing.expectEqualStrings("Polar H10", strap.name);
    try testing.expectEqual(@as(u32, 30), strap.max_connect_per_hour);
    try testing.expectEqualStrings("00002a37-0000-1000-8000-00805f9b34fb", strap.reading("heart_rate").?.uuid);
    const lamp = c.device("desk_lamp").?;
    try testing.expectEqualStrings("percent", lamp.reading("level").?.kind.custom.unit);
    try testing.expectEqual(@as(f64, 100), lamp.write("level").?.kind.number.max);
    try testing.expectEqual(@as(u32, 3), lamp.writes_per_minute);
    const door = c.device("front_door").?;
    try testing.expect(door.guarded);
    try testing.expectEqualSlices(u8, &.{0x01}, door.write("lock").?.kind.fixed);
    try testing.expectEqualStrings("state", door.write("lock").?.expect_reading);
    try testing.expectEqualStrings("locked", door.write("lock").?.expect_word);
    try testing.expectEqual(@as(usize, 2), door.reading("state").?.kind.custom.map.len);
    try testing.expect(c.device("nobody") == null);
}

fn expectBad(text: []const u8, line: usize, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    try testing.expectError(error.BadConfig, parse(arena_state.allocator(), text, &d));
    try testing.expectEqual(line, d.line);
    if (std.mem.indexOf(u8, d.what, needle) == null) {
        std.debug.print("wanted \"{s}\" in \"{s}\"\n", .{ needle, d.what });
        return error.TestUnexpectedResult;
    }
}

test "a_file_that_is_wrong_says_where_and_why" {
    try expectBad("", 0, "lists no device");
    try expectBad("address = x\n", 1, "before any [section]");
    try expectBad("[strap]\nreading.battery = battery\n", 2, "has no address");
    try expectBad("[Strap]\naddress = x\n", 2, "lower-case");
    try expectBad("[a]\naddress = x\n[b]\naddress = X\n", 4, "same address");
    try expectBad("[a]\naddress = x\nreading.r = heartrate\n", 3, "no standard reading called heartrate");
    try expectBad("[a]\naddress = x\nreading.r = 2a19, u9\n", 3, "no format called u9");
    try expectBad("[a]\naddress = x\nreading.r = nope, u8\n", 3, "not a UUID");
    try expectBad("[a]\naddress = x\nreading.r = 2a19, map\n", 3, "needs its words");
    try expectBad("[a]\naddress = x\nreading.r = battery\nreading.r = battery\n", 4, "two readings called r");
    try expectBad("[a]\naddress = x\nwrite.w = 2a19, u8\n", 3, "a write is");
    try expectBad("[a]\naddress = x\nwrite.w = 2a19, u8, 9..1\n", 3, "smaller number");
    try expectBad("[a]\naddress = x\nwrite.w = 2a19, f32le, 0..1\n", 3, "can't be f32le");
    try expectBad("[a]\naddress = x\nwrite.w = 2a19, const, zz\n", 3, "hex bytes");
    try expectBad("[a]\naddress = x\nwrite.w = 2a19, const, 01, state=locked\n", 2, "expects a reading called state");
    try expectBad("[a]\naddress = x\nguarded = maybe\n", 3, "true or false");
    try expectBad("[a]\naddress = x\nmax_connect_per_hour = 0\n", 3, "1 to 3600");
    try expectBad("[a]\naddress = x\ncolour = red\n", 3, "no key called colour");
    try expectBad("[blemcp]\nlogs = x\n", 2, "no key called logs");
}

test "a_scale_before_the_unit_is_applied" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const c = try parse(a, "[t]\naddress = x\nreading.temp = 2a6e, s16le, 0.1 °C\nreading.raw = 2a19, hex\n", &d);
    const r = c.devices[0].reading("temp").?;
    try testing.expectEqual(@as(f64, 0.1), r.kind.custom.scale);
    try testing.expectEqualStrings("°C", r.kind.custom.unit);
    try testing.expectEqualStrings("21.5 °C", (try gatt.decode(a, r.kind, &.{ 0xd7, 0x00 })).text);
}
