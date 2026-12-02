//! The D-Bus wire format, as much of it as talking to BlueZ takes: messages
//! in little-endian, encoded and decoded here with nothing but the standard
//! library. Version 1 of the protocol; a big-endian message is refused.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum(u8) { call = 1, ret = 2, err = 3, signal = 4 };

/// One message. Strings point into what `decode` was given.
pub const Msg = struct {
    kind: Kind,
    serial: u32 = 0,
    reply_serial: u32 = 0,
    no_reply: bool = false,
    path: []const u8 = "",
    iface: []const u8 = "",
    member: []const u8 = "",
    error_name: []const u8 = "",
    dest: []const u8 = "",
    sender: []const u8 = "",
    sig: []const u8 = "",
    body: []const u8 = "",
};

pub const max_message = 64 << 20;
const max_depth = 32;

pub const Error = error{ BadMessage, BigEndian, OutOfMemory };

/// Bytes of one kind after another, each at its alignment from the start.
pub const Writer = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub const Mark = struct { len_at: usize, start: usize };

    pub fn pad(w: *Writer, n: usize) !void {
        while (w.buf.items.len % n != 0) try w.buf.append(w.a, 0);
    }
    pub fn byte(w: *Writer, v: u8) !void {
        try w.buf.append(w.a, v);
    }
    pub fn u32v(w: *Writer, v: u32) !void {
        try w.pad(4);
        try w.buf.appendSlice(w.a, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
    }
    pub fn i16v(w: *Writer, v: i16) !void {
        try w.pad(2);
        try w.buf.appendSlice(w.a, &std.mem.toBytes(std.mem.nativeToLittle(i16, v)));
    }
    pub fn boolean(w: *Writer, v: bool) !void {
        try w.u32v(@intFromBool(v));
    }
    /// A string or an object path.
    pub fn string(w: *Writer, s: []const u8) !void {
        try w.u32v(@intCast(s.len));
        try w.buf.appendSlice(w.a, s);
        try w.buf.append(w.a, 0);
    }
    pub fn signature(w: *Writer, s: []const u8) !void {
        try w.buf.append(w.a, @intCast(s.len));
        try w.buf.appendSlice(w.a, s);
        try w.buf.append(w.a, 0);
    }
    /// An array whose elements are aligned to `elem_align`; `arrayEnd`
    /// writes its length.
    pub fn arrayBegin(w: *Writer, elem_align: usize) !Mark {
        try w.u32v(0);
        const len_at = w.buf.items.len - 4;
        try w.pad(elem_align);
        return .{ .len_at = len_at, .start = w.buf.items.len };
    }
    pub fn arrayEnd(w: *Writer, m: Mark) void {
        const n: u32 = @intCast(w.buf.items.len - m.start);
        @memcpy(w.buf.items[m.len_at..][0..4], &std.mem.toBytes(std.mem.nativeToLittle(u32, n)));
    }
    pub fn bytes(w: *Writer, v: []const u8) !void {
        try w.u32v(@intCast(v.len));
        try w.buf.appendSlice(w.a, v);
    }
    /// One entry of an `a{sv}` whose value is a string, a boolean or bytes.
    pub fn entryStr(w: *Writer, key: []const u8, v: []const u8) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("s");
        try w.string(v);
    }
    pub fn entryBool(w: *Writer, key: []const u8, v: bool) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("b");
        try w.boolean(v);
    }
    pub fn entryI16(w: *Writer, key: []const u8, v: i16) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("n");
        try w.i16v(v);
    }
    pub fn entryBytes(w: *Writer, key: []const u8, v: []const u8) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("ay");
        try w.bytes(v);
    }
    pub fn entryPath(w: *Writer, key: []const u8, v: []const u8) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("o");
        try w.string(v);
    }
    /// An entry whose value is a list of strings.
    pub fn entryStrs(w: *Writer, key: []const u8, list: []const []const u8) !void {
        try w.pad(8);
        try w.string(key);
        try w.signature("as");
        const m = try w.arrayBegin(4);
        for (list) |s| try w.string(s);
        w.arrayEnd(m);
    }
};

/// The whole message `m` as bytes.
pub fn encode(a: Allocator, m: Msg) ![]u8 {
    var w: Writer = .{ .a = a };
    try w.byte('l');
    try w.byte(@backingInt(m.kind));
    try w.byte(if (m.no_reply) 1 else 0);
    try w.byte(1);
    try w.u32v(@intCast(m.body.len));
    try w.u32v(m.serial);
    const fields = try w.arrayBegin(8);
    const Field = struct { code: u8, sig: []const u8, text: []const u8 };
    for ([_]Field{
        .{ .code = 1, .sig = "o", .text = m.path },
        .{ .code = 2, .sig = "s", .text = m.iface },
        .{ .code = 3, .sig = "s", .text = m.member },
        .{ .code = 4, .sig = "s", .text = m.error_name },
        .{ .code = 6, .sig = "s", .text = m.dest },
        .{ .code = 7, .sig = "s", .text = m.sender },
    }) |f| {
        if (f.text.len == 0) continue;
        try w.pad(8);
        try w.byte(f.code);
        try w.signature(f.sig);
        try w.string(f.text);
    }
    if (m.reply_serial != 0) {
        try w.pad(8);
        try w.byte(5);
        try w.signature("u");
        try w.u32v(m.reply_serial);
    }
    if (m.sig.len > 0) {
        try w.pad(8);
        try w.byte(8);
        try w.signature("g");
        try w.signature(m.sig);
    }
    w.arrayEnd(fields);
    try w.pad(8);
    try w.buf.appendSlice(a, m.body);
    return w.buf.items;
}

fn u32at(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// How long the first message in `bytes` is, once enough of it is there
/// to say (its first 16 bytes).
pub fn need(bytes: []const u8) Error!?usize {
    if (bytes.len < 16) return null;
    if (bytes[0] != 'l') return if (bytes[0] == 'B') error.BigEndian else error.BadMessage;
    const body: u64 = u32at(bytes, 4);
    const fields: u64 = u32at(bytes, 12);
    const total = 16 + ((fields + 7) & ~@as(u64, 7)) + body;
    if (total > max_message) return error.BadMessage;
    return @intCast(total);
}

/// The message that is exactly `bytes`.
pub fn decode(bytes: []const u8) Error!Msg {
    const total = (try need(bytes)) orelse return error.BadMessage;
    if (total != bytes.len or bytes[3] != 1) return error.BadMessage;
    const kind: Kind = switch (bytes[1]) {
        1 => .call,
        2 => .ret,
        3 => .err,
        4 => .signal,
        else => return error.BadMessage,
    };
    var m: Msg = .{ .kind = kind, .serial = u32at(bytes, 8), .no_reply = bytes[2] & 1 != 0 };
    const fields_end = 16 + @as(usize, u32at(bytes, 12));
    const body_at = (fields_end + 7) & ~@as(usize, 7);
    if (body_at > bytes.len) return error.BadMessage;
    m.body = bytes[body_at..];
    var r: Reader = .{ .buf = bytes[0..fields_end], .pos = 16 };
    while (r.pos < fields_end) {
        try r.pad(8);
        if (r.pos >= fields_end) break;
        const code = try r.byte();
        const sig = try r.sigText();
        if (sig.len == 1 and (sig[0] == 's' or sig[0] == 'o')) {
            const text = try r.str();
            switch (code) {
                1 => m.path = text,
                2 => m.iface = text,
                3 => m.member = text,
                4 => m.error_name = text,
                6 => m.dest = text,
                7 => m.sender = text,
                else => {},
            }
        } else if (sig.len == 1 and sig[0] == 'u') {
            const v = try r.u32v();
            if (code == 5) m.reply_serial = v;
        } else if (sig.len == 1 and sig[0] == 'g') {
            const v = try r.sigText();
            if (code == 8) m.sig = v;
        } else {
            // a field this does not know: stepped over by its signature
            var i: usize = 0;
            try r.skip(sig, &i, 0);
        }
    }
    return m;
}

/// What a body holds, read by its signature.
pub const Value = union(enum) {
    byte: u8,
    boolean: bool,
    int: i64,
    uint: u64,
    double: f64,
    /// A string, an object path or a signature.
    str: []const u8,
    /// An array of bytes.
    bytes: []const u8,
    /// Any other array; an `a{..}`'s entries are `fields` of two.
    array: []const Value,
    /// A struct's or a dictionary entry's members.
    fields: []const Value,
    variant: *const Value,

    /// The value under `key` in an `a{s?}` (a variant unwrapped), or null.
    pub fn get(v: Value, key: []const u8) ?Value {
        if (v != .array) return null;
        for (v.array) |e| {
            if (e != .fields or e.fields.len != 2 or e.fields[0] != .str) continue;
            if (std.mem.eql(u8, e.fields[0].str, key)) return e.fields[1].plain();
        }
        return null;
    }
    pub fn plain(v: Value) Value {
        return if (v == .variant) v.variant.* else v;
    }
    pub fn text(v: ?Value) ?[]const u8 {
        const x = (v orelse return null).plain();
        return if (x == .str) x.str else null;
    }
    pub fn flag(v: ?Value) ?bool {
        const x = (v orelse return null).plain();
        return if (x == .boolean) x.boolean else null;
    }
    pub fn number(v: ?Value) ?i64 {
        const x = (v orelse return null).plain();
        return switch (x) {
            .int => |i| i,
            .uint => |u| std.math.cast(i64, u),
            .byte => |b| b,
            else => null,
        };
    }
    pub fn raw(v: ?Value) ?[]const u8 {
        const x = (v orelse return null).plain();
        return if (x == .bytes) x.bytes else null;
    }
};

/// The values of `body`, one for each complete type of `sig`.
pub fn parse(a: Allocator, sig: []const u8, body: []const u8) Error![]Value {
    var r: Reader = .{ .buf = body, .pos = 0 };
    var out: std.ArrayList(Value) = .empty;
    var i: usize = 0;
    while (i < sig.len) try out.append(a, try r.value(a, sig, &i, 0));
    return out.items;
}

fn alignOf(c: u8) usize {
    return switch (c) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 's', 'o', 'a', 'h' => 4,
        else => 8,
    };
}

/// Where the complete type that starts at `sig[i]` ends.
fn typeEnd(sig: []const u8, i: usize, depth: usize) Error!usize {
    if (i >= sig.len or depth > max_depth) return error.BadMessage;
    switch (sig[i]) {
        'a' => return typeEnd(sig, i + 1, depth + 1),
        '(', '{' => {
            const close: u8 = if (sig[i] == '(') ')' else '}';
            var j = i + 1;
            while (j < sig.len and sig[j] != close) j = try typeEnd(sig, j, depth + 1);
            if (j >= sig.len or j == i + 1) return error.BadMessage;
            return j + 1;
        },
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'v', 'h' => return i + 1,
        else => return error.BadMessage,
    }
}

const Reader = struct {
    buf: []const u8,
    pos: usize,

    fn pad(r: *Reader, n: usize) Error!void {
        const at = (r.pos + n - 1) / n * n;
        if (at > r.buf.len) return error.BadMessage;
        r.pos = at;
    }
    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.buf.len - r.pos) return error.BadMessage;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }
    fn byte(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }
    fn u32v(r: *Reader) Error!u32 {
        try r.pad(4);
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
    fn str(r: *Reader) Error![]const u8 {
        const n = try r.u32v();
        const s = try r.take(n);
        if (try r.byte() != 0) return error.BadMessage;
        return s;
    }
    fn sigText(r: *Reader) Error![]const u8 {
        const n = try r.byte();
        const s = try r.take(n);
        if (try r.byte() != 0) return error.BadMessage;
        return s;
    }
    fn int(r: *Reader, comptime T: type) Error!T {
        try r.pad(@sizeOf(T));
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn skip(r: *Reader, sig: []const u8, i: *usize, depth: usize) Error!void {
        var scratch: [0]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = r.value(fba.allocator(), sig, i, depth) catch |e| switch (e) {
            // nothing is kept of it: an array that could not be listed is still stepped over
            error.OutOfMemory => return error.BadMessage,
            else => return e,
        };
    }

    /// The value of the complete type at `sig[i.*]`; `i` moves past it.
    fn value(r: *Reader, a: Allocator, sig: []const u8, i: *usize, depth: usize) Error!Value {
        if (depth > max_depth) return error.BadMessage;
        const end = try typeEnd(sig, i.*, depth);
        const c = sig[i.*];
        defer i.* = end;
        switch (c) {
            'y' => return .{ .byte = try r.byte() },
            'b' => return .{ .boolean = (try r.u32v()) != 0 },
            'n' => return .{ .int = try r.int(i16) },
            'q' => return .{ .uint = try r.int(u16) },
            'i' => return .{ .int = try r.int(i32) },
            'u', 'h' => return .{ .uint = try r.int(u32) },
            'x' => return .{ .int = try r.int(i64) },
            't' => return .{ .uint = try r.int(u64) },
            'd' => return .{ .double = @bitCast(try r.int(u64)) },
            's', 'o' => return .{ .str = try r.str() },
            'g' => return .{ .str = try r.sigText() },
            'v' => {
                const inner = try r.sigText();
                var j: usize = 0;
                const got = try a.create(Value);
                got.* = try r.value(a, inner, &j, depth + 1);
                if (j != inner.len) return error.BadMessage;
                return .{ .variant = got };
            },
            'a' => {
                const n = try r.u32v();
                if (n > max_message) return error.BadMessage;
                const elem = sig[i.* + 1 .. end];
                try r.pad(alignOf(elem[0]));
                if (n > r.buf.len - r.pos) return error.BadMessage;
                const stop = r.pos + n;
                if (elem.len == 1 and elem[0] == 'y') return .{ .bytes = try r.take(n) };
                var list: std.ArrayList(Value) = .empty;
                while (r.pos < stop) {
                    var j: usize = 0;
                    try list.append(a, try r.value(a, elem, &j, depth + 1));
                }
                if (r.pos != stop) return error.BadMessage;
                return .{ .array = list.items };
            },
            '(', '{' => {
                try r.pad(8);
                var list: std.ArrayList(Value) = .empty;
                var j = i.* + 1;
                while (j < end - 1) try list.append(a, try r.value(a, sig, &j, depth + 1));
                return .{ .fields = list.items };
            },
            else => return error.BadMessage,
        }
    }
};

/// The client's side of the sign-in on a bus socket: the line to send
/// after the first zero byte. A bus takes the user it reads off the socket
/// itself; the number is sent as the protocol asks, in hex of its digits.
pub fn authLine(buf: *[64]u8, uid: u32) []const u8 {
    var digits: [12]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{uid}) catch unreachable;
    const head = "AUTH EXTERNAL ";
    @memcpy(buf[0..head.len], head);
    var n: usize = head.len;
    for (text) |ch| {
        buf[n] = "0123456789abcdef"[ch >> 4];
        buf[n + 1] = "0123456789abcdef"[ch & 15];
        n += 2;
    }
    buf[n] = 13;
    buf[n + 1] = 10;
    return buf[0 .. n + 2];
}

// ---- tests ----

const t = std.testing;

test "a_call_is_encoded_as_the_reference_implementation_writes_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try encode(a, .{ .kind = .call, .serial = 1, .path = "/org/freedesktop/DBus", .iface = "org.freedesktop.DBus", .member = "Hello", .dest = "org.freedesktop.DBus" });
    // the fixed part: little-endian, a call, no flags, version 1, no body,
    // serial 1, 109 bytes of header fields
    try t.expectEqualSlices(u8, &.{ 'l', 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0x6d, 0, 0, 0 }, got[0..16]);
    // the path: field 1, an object path of 21 bytes, then padding to 8
    try t.expectEqualSlices(u8, &.{ 1, 1, 'o', 0, 21, 0, 0, 0 }, got[16..24]);
    try t.expectEqualStrings("/org/freedesktop/DBus", got[24..45]);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0 }, got[45..48]);
    try t.expectEqualSlices(u8, &.{ 2, 1, 's', 0, 20, 0, 0, 0 }, got[48..56]);
    try t.expectEqual(@as(usize, 128), got.len);
    try t.expectEqual(@as(?usize, 128), try need(got));
    const back = try decode(got);
    try t.expectEqual(Kind.call, back.kind);
    try t.expectEqualStrings("Hello", back.member);
    try t.expectEqualStrings("org.freedesktop.DBus", back.dest);
    try t.expectEqualStrings("/org/freedesktop/DBus", back.path);
    try t.expectEqual(@as(usize, 0), back.body.len);
}

test "a_body_is_read_by_its_signature_alignment_and_all" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // what BlueZ's GetManagedObjects answers with, in small: a{oa{sa{sv}}}
    var w: Writer = .{ .a = a };
    const objects = try w.arrayBegin(8);
    try w.pad(8);
    try w.string("/org/bluez/hci0/dev_C4_7C_8D_12_34_56");
    const ifaces = try w.arrayBegin(8);
    try w.pad(8);
    try w.string("org.bluez.Device1");
    const props = try w.arrayBegin(8);
    try w.entryStr("Address", "C4:7C:8D:12:34:56");
    try w.entryI16("RSSI", -52);
    try w.entryBool("Connected", true);
    try w.entryBytes("Value", &.{ 0, 0x3e });
    try w.entryStrs("Flags", &.{ "read", "notify" });
    w.arrayEnd(props);
    w.arrayEnd(ifaces);
    w.arrayEnd(objects);
    const vals = try parse(a, "a{oa{sa{sv}}}", w.buf.items);
    try t.expectEqual(@as(usize, 1), vals.len);
    const obj = vals[0].array[0].fields;
    try t.expectEqualStrings("/org/bluez/hci0/dev_C4_7C_8D_12_34_56", obj[0].str);
    const dev = obj[1].get("org.bluez.Device1").?;
    try t.expectEqualStrings("C4:7C:8D:12:34:56", Value.text(dev.get("Address")).?);
    try t.expectEqual(@as(?i64, -52), Value.number(dev.get("RSSI")));
    try t.expectEqual(@as(?bool, true), Value.flag(dev.get("Connected")));
    try t.expectEqualSlices(u8, &.{ 0, 0x3e }, Value.raw(dev.get("Value")).?);
    try t.expectEqualStrings("notify", dev.get("Flags").?.array[1].str);
    try t.expect(dev.get("Name") == null);

    // a whole message round: a signal with that body
    const sent = try encode(a, .{ .kind = .signal, .serial = 7, .path = "/", .iface = "org.freedesktop.DBus.ObjectManager", .member = "InterfacesAdded", .sender = ":1.4", .sig = "a{oa{sa{sv}}}", .body = w.buf.items });
    const m = try decode(sent);
    try t.expectEqualStrings("a{oa{sa{sv}}}", m.sig);
    try t.expectEqualStrings(":1.4", m.sender);
    try t.expectEqualSlices(u8, w.buf.items, m.body);
    // half a message is not one yet, and its length is known from 16 bytes
    try t.expectEqual(@as(?usize, null), try need(sent[0..15]));
    try t.expectEqual(@as(?usize, sent.len), try need(sent[0..16]));
}

test "what_does_not_read_is_refused_not_followed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // an array that says it is longer than the body
    try t.expectError(error.BadMessage, parse(a, "ay", &.{ 9, 0, 0, 0, 1, 2 }));
    // a string with no end
    try t.expectError(error.BadMessage, parse(a, "s", &.{ 2, 0, 0, 0, 'h', 'i' }));
    // a signature that does not close, and one nested without end
    try t.expectError(error.BadMessage, parse(a, "a{sv", &.{ 0, 0, 0, 0 }));
    const nested: [41]u8 = @as([40]u8, @splat('a')) ++ "y".*;
    try t.expectError(error.BadMessage, parse(a, &nested, &.{ 0, 0, 0, 0 }));
    // a variant inside a variant inside ... : bounded
    var deep: std.ArrayList(u8) = .empty;
    for (0..40) |_| try deep.appendSlice(a, &.{ 1, 'v', 0 });
    try t.expectError(error.BadMessage, parse(a, "v", deep.items));
    var big: [16]u8 = @splat(0);
    big[0] = 'B';
    try t.expectError(error.BigEndian, need(&big));
    var line: [64]u8 = undefined;
    try t.expectEqualStrings("AUTH EXTERNAL 31303030\r\n", authLine(&line, 1000));
}
