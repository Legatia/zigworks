//! The X11 wire format, the part that headdesk's window manager and its
//! test client speak: the connection setup, a few requests, and the
//! replies, errors and events that come back. Little-endian only (the
//! client says so in its first byte), no libxcb.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------
// Numbers from the protocol

/// Atoms every X server has without asking.
pub const atom = struct {
    pub const any: u32 = 0;
    pub const ATOM: u32 = 4;
    pub const CARDINAL: u32 = 6;
    pub const STRING: u32 = 31;
    pub const WINDOW: u32 = 33;
    pub const WM_HINTS: u32 = 35;
    pub const WM_NAME: u32 = 39;
    pub const WM_NORMAL_HINTS: u32 = 40;
    pub const WM_SIZE_HINTS: u32 = 41;
    pub const WM_CLASS: u32 = 67;
    pub const WM_TRANSIENT_FOR: u32 = 68;
};

pub const op = struct {
    pub const create_window: u8 = 1;
    pub const change_window_attributes: u8 = 2;
    pub const destroy_window: u8 = 4;
    pub const map_window: u8 = 8;
    pub const unmap_window: u8 = 10;
    pub const configure_window: u8 = 12;
    pub const intern_atom: u8 = 16;
    pub const change_property: u8 = 18;
    pub const get_property: u8 = 20;
    pub const send_event: u8 = 25;
    pub const set_input_focus: u8 = 42;
    pub const get_input_focus: u8 = 43;
    pub const create_gc: u8 = 55;
    pub const change_gc: u8 = 56;
    pub const poly_fill_rectangle: u8 = 70;
    pub const query_extension: u8 = 98;
    pub const kill_client: u8 = 113;
};

/// The Composite extension's requests (after its major opcode).
pub const composite = struct {
    pub const query_version: u8 = 0;
    pub const redirect_subwindows: u8 = 2;
    pub const redirect_manual: u8 = 1;
};

pub const ev = struct {
    pub const key_press: u8 = 2;
    pub const key_release: u8 = 3;
    pub const button_press: u8 = 4;
    pub const button_release: u8 = 5;
    pub const motion_notify: u8 = 6;
    pub const enter_notify: u8 = 7;
    pub const leave_notify: u8 = 8;
    pub const focus_in: u8 = 9;
    pub const focus_out: u8 = 10;
    pub const expose: u8 = 12;
    pub const create_notify: u8 = 16;
    pub const destroy_notify: u8 = 17;
    pub const unmap_notify: u8 = 18;
    pub const map_notify: u8 = 19;
    pub const map_request: u8 = 20;
    pub const reparent_notify: u8 = 21;
    pub const configure_notify: u8 = 22;
    pub const configure_request: u8 = 23;
    pub const property_notify: u8 = 28;
    pub const client_message: u8 = 33;
    pub const generic: u8 = 35;
};

/// Event masks, for a window's event-mask attribute.
pub const mask = struct {
    pub const key_press: u32 = 1 << 0;
    pub const key_release: u32 = 1 << 1;
    pub const button_press: u32 = 1 << 2;
    pub const button_release: u32 = 1 << 3;
    pub const enter_window: u32 = 1 << 4;
    pub const pointer_motion: u32 = 1 << 6;
    pub const exposure: u32 = 1 << 15;
    pub const structure_notify: u32 = 1 << 17;
    pub const substructure_notify: u32 = 1 << 19;
    pub const substructure_redirect: u32 = 1 << 20;
    pub const focus_change: u32 = 1 << 21;
    pub const property_change: u32 = 1 << 22;
};

/// Window attribute bits (CreateWindow, ChangeWindowAttributes).
pub const cw = struct {
    pub const back_pixel: u32 = 1 << 1;
    pub const border_pixel: u32 = 1 << 3;
    pub const override_redirect: u32 = 1 << 9;
    pub const event_mask: u32 = 1 << 11;
};

/// ConfigureWindow bits.
pub const config = struct {
    pub const x: u16 = 1 << 0;
    pub const y: u16 = 1 << 1;
    pub const width: u16 = 1 << 2;
    pub const height: u16 = 1 << 3;
    pub const border_width: u16 = 1 << 4;
    pub const sibling: u16 = 1 << 5;
    pub const stack_mode: u16 = 1 << 6;
};

pub const gc_foreground: u32 = 1 << 2;
pub const input_output: u16 = 1;
pub const input_only: u16 = 2;
pub const prop_replace: u8 = 0;
pub const revert_to_pointer_root: u8 = 1;
pub const stack_above: u32 = 0;

// ---------------------------------------------------------------------
// Requests

/// Requests waiting to be sent, and the sequence number of the last one.
pub const Out = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// The number the server will give the last request queued.
    seq: u32 = 0,
    failed: bool = false,

    pub fn deinit(o: *Out, gpa: Allocator) void {
        o.bytes.deinit(gpa);
    }

    /// Appends one request: opcode, the byte after it, and `body` (padded
    /// to whole words). Returns its sequence number.
    pub fn request(o: *Out, gpa: Allocator, opcode: u8, data: u8, body: []const u8) u32 {
        const len = 4 + body.len;
        const padded = (len + 3) & ~@as(usize, 3);
        o.tryRequest(gpa, opcode, data, body, padded) catch {
            o.failed = true;
        };
        o.seq +%= 1;
        return o.seq;
    }

    fn tryRequest(o: *Out, gpa: Allocator, opcode: u8, data: u8, body: []const u8, padded: usize) !void {
        try o.bytes.ensureUnusedCapacity(gpa, padded);
        o.bytes.appendAssumeCapacity(opcode);
        o.bytes.appendAssumeCapacity(data);
        var w: [2]u8 = undefined;
        std.mem.writeInt(u16, &w, @intCast(padded / 4), .little);
        o.bytes.appendSliceAssumeCapacity(&w);
        o.bytes.appendSliceAssumeCapacity(body);
        o.bytes.appendNTimesAssumeCapacity(0, padded - 4 - body.len);
    }

    pub fn internAtom(o: *Out, gpa: Allocator, name: []const u8) u32 {
        var b: Body = .{};
        b.u16_(@intCast(name.len));
        b.u16_(0);
        b.bytes(name);
        return o.request(gpa, op.intern_atom, 0, b.slice());
    }

    pub fn queryExtension(o: *Out, gpa: Allocator, name: []const u8) u32 {
        var b: Body = .{};
        b.u16_(@intCast(name.len));
        b.u16_(0);
        b.bytes(name);
        return o.request(gpa, op.query_extension, 0, b.slice());
    }

    /// Composite: X keeps the pictures of the root's children off screen,
    /// which is what makes rootless Xwayland give each its own surface.
    pub fn redirectSubwindows(o: *Out, gpa: Allocator, major: u8, root: u32) u32 {
        var v: Body = .{};
        v.u32_(0);
        v.u32_(4);
        _ = o.request(gpa, major, composite.query_version, v.slice());
        var b: Body = .{};
        b.u32_(root);
        b.u8_(composite.redirect_manual);
        b.u8_(0);
        b.u16_(0);
        return o.request(gpa, major, composite.redirect_subwindows, b.slice());
    }

    pub fn changeWindowAttributes(o: *Out, gpa: Allocator, win: u32, bits: u32, values: []const u32) u32 {
        var b: Body = .{};
        b.u32_(win);
        b.u32_(bits);
        for (values) |v| b.u32_(v);
        return o.request(gpa, op.change_window_attributes, 0, b.slice());
    }

    pub const NewWindow = struct {
        id: u32,
        parent: u32,
        x: i16 = 0,
        y: i16 = 0,
        w: u16 = 1,
        h: u16 = 1,
        border: u16 = 0,
        class: u16 = input_output,
        depth: u8 = 0,
        visual: u32 = 0,
        bits: u32 = 0,
        /// One value per bit set in `bits`, lowest bit first.
        values: []const u32 = &.{},
    };

    pub fn createWindow(o: *Out, gpa: Allocator, w: NewWindow) u32 {
        var b: Body = .{};
        b.u32_(w.id);
        b.u32_(w.parent);
        b.u16_(@bitCast(w.x));
        b.u16_(@bitCast(w.y));
        b.u16_(w.w);
        b.u16_(w.h);
        b.u16_(w.border);
        b.u16_(w.class);
        b.u32_(w.visual);
        b.u32_(w.bits);
        for (w.values) |v| b.u32_(v);
        return o.request(gpa, op.create_window, w.depth, b.slice());
    }

    pub fn window(o: *Out, gpa: Allocator, opcode: u8, win: u32) u32 {
        var b: Body = .{};
        b.u32_(win);
        return o.request(gpa, opcode, 0, b.slice());
    }

    /// `values` hold one value per bit of `bits`, lowest bit first.
    pub fn configureWindow(o: *Out, gpa: Allocator, win: u32, bits: u16, values: []const u32) u32 {
        var b: Body = .{};
        b.u32_(win);
        b.u16_(bits);
        b.u16_(0);
        for (values) |v| b.u32_(v);
        return o.request(gpa, op.configure_window, 0, b.slice());
    }

    /// Replaces a property. `format` is 8, 16 or 32; `data` holds whole items.
    pub fn changeProperty(o: *Out, gpa: Allocator, win: u32, prop: u32, kind: u32, format: u8, data: []const u8) u32 {
        var b: Body = .{};
        b.u32_(win);
        b.u32_(prop);
        b.u32_(kind);
        b.u8_(format);
        b.u8_(0);
        b.u16_(0);
        b.u32_(@intCast(data.len / (format / 8)));
        b.bytes(data);
        return o.request(gpa, op.change_property, prop_replace, b.slice());
    }

    pub fn changePropertyWords(o: *Out, gpa: Allocator, win: u32, prop: u32, kind: u32, words: []const u32) u32 {
        return o.changeProperty(gpa, win, prop, kind, 32, std.mem.sliceAsBytes(words));
    }

    /// Asks for up to `words` 32-bit words of a property, any type.
    pub fn getProperty(o: *Out, gpa: Allocator, win: u32, prop: u32, words: u32) u32 {
        var b: Body = .{};
        b.u32_(win);
        b.u32_(prop);
        b.u32_(atom.any);
        b.u32_(0);
        b.u32_(words);
        return o.request(gpa, op.get_property, 0, b.slice());
    }

    pub fn sendEvent(o: *Out, gpa: Allocator, dest: u32, event_mask: u32, event: [32]u8) u32 {
        var b: Body = .{};
        b.u32_(dest);
        b.u32_(event_mask);
        b.bytes(&event);
        return o.request(gpa, op.send_event, 0, b.slice());
    }

    pub fn setInputFocus(o: *Out, gpa: Allocator, win: u32, time: u32) u32 {
        var b: Body = .{};
        b.u32_(win);
        b.u32_(time);
        return o.request(gpa, op.set_input_focus, revert_to_pointer_root, b.slice());
    }

    /// A request with a reply and nothing else to do: when its reply
    /// comes, everything sent before it has been done.
    pub fn sync(o: *Out, gpa: Allocator) u32 {
        return o.request(gpa, op.get_input_focus, 0, &.{});
    }

    pub fn createGc(o: *Out, gpa: Allocator, gc: u32, drawable: u32, bits: u32, values: []const u32) u32 {
        var b: Body = .{};
        b.u32_(gc);
        b.u32_(drawable);
        b.u32_(bits);
        for (values) |v| b.u32_(v);
        return o.request(gpa, op.create_gc, 0, b.slice());
    }

    pub fn changeGc(o: *Out, gpa: Allocator, gc: u32, bits: u32, values: []const u32) u32 {
        var b: Body = .{};
        b.u32_(gc);
        b.u32_(bits);
        for (values) |v| b.u32_(v);
        return o.request(gpa, op.change_gc, 0, b.slice());
    }

    pub fn fillRect(o: *Out, gpa: Allocator, drawable: u32, gc: u32, x: i16, y: i16, w: u16, h: u16) u32 {
        var b: Body = .{};
        b.u32_(drawable);
        b.u32_(gc);
        b.u16_(@bitCast(x));
        b.u16_(@bitCast(y));
        b.u16_(w);
        b.u16_(h);
        return o.request(gpa, op.poly_fill_rectangle, 0, b.slice());
    }
};

/// A request's body, built in place (requests here are small).
const Body = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn u8_(b: *Body, v: u8) void {
        if (b.len < b.buf.len) {
            b.buf[b.len] = v;
            b.len += 1;
        }
    }
    fn u16_(b: *Body, v: u16) void {
        var w: [2]u8 = undefined;
        std.mem.writeInt(u16, &w, v, .little);
        b.bytes(&w);
    }
    fn u32_(b: *Body, v: u32) void {
        var w: [4]u8 = undefined;
        std.mem.writeInt(u32, &w, v, .little);
        b.bytes(&w);
    }
    fn bytes(b: *Body, s: []const u8) void {
        const n = @min(s.len, b.buf.len - b.len);
        @memcpy(b.buf[b.len..][0..n], s[0..n]);
        b.len += n;
    }
    fn slice(b: *const Body) []const u8 {
        return b.buf[0..b.len];
    }
};

/// The first thing a client sends: little-endian, protocol 11.0, and an
/// MIT-MAGIC-COOKIE-1 when there is a cookie.
pub fn setupRequest(buf: *[64]u8, cookie: ?[16]u8) []const u8 {
    @memset(buf, 0);
    buf[0] = 'l';
    std.mem.writeInt(u16, buf[2..4], 11, .little);
    std.mem.writeInt(u16, buf[4..6], 0, .little);
    if (cookie) |c| {
        const name = "MIT-MAGIC-COOKIE-1";
        std.mem.writeInt(u16, buf[6..8], name.len, .little);
        std.mem.writeInt(u16, buf[8..10], 16, .little);
        @memcpy(buf[12..][0..name.len], name);
        @memcpy(buf[32..48], &c);
        return buf[0..48];
    }
    return buf[0..12];
}

// ---------------------------------------------------------------------
// What comes back

pub const Setup = struct {
    id_base: u32,
    id_mask: u32,
    root: u32,
    root_visual: u32,
    root_depth: u8,
    width: u16,
    height: u16,
};

pub const SetupError = error{ Refused, Malformed };

/// The length of the setup reply at the start of `bytes`, once its first
/// eight bytes are there.
pub fn setupLength(bytes: []const u8) ?usize {
    if (bytes.len < 8) return null;
    return 8 + @as(usize, std.mem.readInt(u16, bytes[6..8], .little)) * 4;
}

/// Reads a whole setup reply (`setupLength` bytes): the first screen.
pub fn parseSetup(bytes: []const u8) SetupError!Setup {
    if (bytes.len < 8) return error.Malformed;
    if (bytes[0] != 1) return error.Refused;
    if (bytes.len < 40) return error.Malformed;
    const vendor_len = std.mem.readInt(u16, bytes[24..26], .little);
    const n_formats = bytes[29];
    const screen = 40 + ((@as(usize, vendor_len) + 3) & ~@as(usize, 3)) + @as(usize, n_formats) * 8;
    if (bytes[28] == 0 or bytes.len < screen + 40) return error.Malformed;
    const s = bytes[screen..];
    return .{
        .id_base = std.mem.readInt(u32, bytes[12..16], .little),
        .id_mask = std.mem.readInt(u32, bytes[16..20], .little),
        .root = std.mem.readInt(u32, s[0..4], .little),
        .width = std.mem.readInt(u16, s[20..22], .little),
        .height = std.mem.readInt(u16, s[22..24], .little),
        .root_visual = std.mem.readInt(u32, s[32..36], .little),
        .root_depth = s[38],
    };
}

/// The length of the reply, error or event at the start of `bytes`, or
/// null if not all of it is there yet.
pub fn messageLength(bytes: []const u8) ?usize {
    if (bytes.len < 32) return null;
    const code = bytes[0] & 0x7f;
    const len: usize = if (code == 1 or code == ev.generic) 32 + @as(usize, std.mem.readInt(u32, bytes[4..8], .little)) * 4 else 32;
    return if (bytes.len >= len) len else null;
}

pub fn u16At(m: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, m[at..][0..2], .little);
}

pub fn i16At(m: []const u8, at: usize) i16 {
    return @bitCast(u16At(m, at));
}

pub fn u32At(m: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, m[at..][0..4], .little);
}

/// A GetProperty reply: its type, item size and value.
pub const Property = struct {
    kind: u32,
    format: u8,
    value: []const u8,

    /// The value as 32-bit items (empty unless the format is 32).
    pub fn word(p: Property, i: usize) ?u32 {
        if (p.format != 32 or (i + 1) * 4 > p.value.len) return null;
        return u32At(p.value, i * 4);
    }

    pub fn words(p: Property) usize {
        return if (p.format == 32) p.value.len / 4 else 0;
    }
};

pub fn parseProperty(reply: []const u8) Property {
    if (reply.len < 32) return .{ .kind = 0, .format = 0, .value = &.{} };
    const format = reply[1];
    const items = u32At(reply, 16);
    const size: usize = @as(usize, items) * (@as(usize, format) / 8);
    const end = @min(reply.len, 32 + size);
    return .{ .kind = u32At(reply, 8), .format = format, .value = reply[32..end] };
}

/// A ClientMessage event of format 32.
pub fn clientMessage(win: u32, kind: u32, data: [5]u32) [32]u8 {
    var e: [32]u8 = @splat(0);
    e[0] = ev.client_message;
    e[1] = 32;
    std.mem.writeInt(u32, e[4..8], win, .little);
    std.mem.writeInt(u32, e[8..12], kind, .little);
    for (data, 0..) |d, i| std.mem.writeInt(u32, e[12 + i * 4 ..][0..4], d, .little);
    return e;
}

/// A ConfigureNotify event, as a window manager sends one to tell a window
/// where it is when it did not move it.
pub fn configureNotify(win: u32, x: i16, y: i16, w: u16, h: u16) [32]u8 {
    var e: [32]u8 = @splat(0);
    e[0] = ev.configure_notify;
    std.mem.writeInt(u32, e[4..8], win, .little);
    std.mem.writeInt(u32, e[8..12], win, .little);
    std.mem.writeInt(u16, e[16..18], @bitCast(x), .little);
    std.mem.writeInt(u16, e[18..20], @bitCast(y), .little);
    std.mem.writeInt(u16, e[20..22], w, .little);
    std.mem.writeInt(u16, e[22..24], h, .little);
    return e;
}

/// Text in Latin-1 (a STRING property) as UTF-8.
pub fn latin1ToUtf8(gpa: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text) |c| {
        if (c < 0x80) {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, 0xc0 | (c >> 6));
            try out.append(gpa, 0x80 | (c & 0x3f));
        }
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------
// Where the server is, and the cookie

/// The display number in DISPLAY (":1", ":1.0", "unix:1").
pub fn displayNumber(display: []const u8) ?u32 {
    const colon = std.mem.findScalarLast(u8, display, ':') orelse return null;
    const host = display[0..colon];
    if (host.len > 0 and !std.mem.eql(u8, host, "unix")) return null;
    var rest = display[colon + 1 ..];
    if (std.mem.findScalar(u8, rest, '.')) |dot| rest = rest[0..dot];
    return std.fmt.parseInt(u32, rest, 10) catch null;
}

pub const cookie_name = "MIT-MAGIC-COOKIE-1";
const family_wild: u16 = 0xffff;

/// An Xauthority file with one entry: the cookie, for any host and any
/// display number.
pub fn authFile(buf: *[64]u8, cookie: [16]u8) []const u8 {
    var len: usize = 0;
    const put16 = struct {
        fn f(b: *[64]u8, l: *usize, v: u16) void {
            std.mem.writeInt(u16, b[l.*..][0..2], v, .big);
            l.* += 2;
        }
    }.f;
    put16(buf, &len, family_wild);
    put16(buf, &len, 0); // address
    put16(buf, &len, 0); // display number: any
    put16(buf, &len, cookie_name.len);
    @memcpy(buf[len..][0..cookie_name.len], cookie_name);
    len += cookie_name.len;
    put16(buf, &len, 16);
    @memcpy(buf[len..][0..16], &cookie);
    len += 16;
    return buf[0..len];
}

/// The MIT cookie for display `number` in an Xauthority file's bytes.
pub fn findCookie(file: []const u8, number: u32) ?[16]u8 {
    var pos: usize = 0;
    var num_buf: [12]u8 = undefined;
    const want = std.fmt.bufPrint(&num_buf, "{d}", .{number}) catch return null;
    while (pos + 2 <= file.len) {
        pos += 2; // family
        var fields: [4][]const u8 = undefined;
        for (&fields) |*f| {
            if (pos + 2 > file.len) return null;
            const n = std.mem.readInt(u16, file[pos..][0..2], .big);
            pos += 2;
            if (pos + n > file.len) return null;
            f.* = file[pos .. pos + n];
            pos += n;
        }
        const num = fields[1];
        if ((num.len == 0 or std.mem.eql(u8, num, want)) and std.mem.eql(u8, fields[2], cookie_name) and fields[3].len == 16)
            return fields[3][0..16].*;
    }
    return null;
}

const testing = std.testing;

test "a request is its opcode, a byte, its length in words, and a padded body" {
    var o: Out = .{};
    defer o.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), o.internAtom(testing.allocator, "WM_STATE"));
    // 4 header + 4 (length, unused) + 8 name = 16 bytes, 4 words
    try testing.expectEqualSlices(u8, &.{ 16, 0, 4, 0, 8, 0, 0, 0, 'W', 'M', '_', 'S', 'T', 'A', 'T', 'E' }, o.bytes.items);
    o.bytes.clearRetainingCapacity();
    // a name of 5 bytes is padded to 8
    try testing.expectEqual(@as(u32, 2), o.internAtom(testing.allocator, "ABCDE"));
    try testing.expectEqual(@as(usize, 16), o.bytes.items.len);
    try testing.expectEqual(@as(u16, 4), u16At(o.bytes.items, 2));
}

test "configure and property requests carry their values in order" {
    var o: Out = .{};
    defer o.deinit(testing.allocator);
    _ = o.configureWindow(testing.allocator, 0x200001, config.x | config.y | config.width | config.height, &.{ 0, 0, 640, 400 });
    const m = o.bytes.items;
    try testing.expectEqual(op.configure_window, m[0]);
    try testing.expectEqual(@as(u16, 7), u16At(m, 2));
    try testing.expectEqual(@as(u32, 0x200001), u32At(m, 4));
    try testing.expectEqual(@as(u16, 15), u16At(m, 8));
    try testing.expectEqual(@as(u32, 640), u32At(m, 20));
    o.bytes.clearRetainingCapacity();
    _ = o.changeProperty(testing.allocator, 5, atom.WM_NAME, atom.STRING, 8, "title");
    const p = o.bytes.items;
    // 24 fixed bytes + "title" padded to 8
    try testing.expectEqual(@as(usize, 32), p.len);
    try testing.expectEqual(@as(u32, 5), u32At(p, 20));
    try testing.expectEqualStrings("title", p[24..29]);
}

test "the setup reply gives the first screen" {
    var b: [128]u8 = @splat(0);
    b[0] = 1;
    std.mem.writeInt(u16, b[2..4], 11, .little);
    std.mem.writeInt(u32, b[12..16], 0x00200000, .little);
    std.mem.writeInt(u32, b[16..20], 0x001fffff, .little);
    std.mem.writeInt(u16, b[24..26], 5, .little); // vendor "Xorg?" padded to 8
    b[28] = 1; // screens
    b[29] = 1; // one pixmap format
    const screen = 40 + 8 + 8;
    std.mem.writeInt(u32, b[screen..][0..4], 0x3f6, .little);
    std.mem.writeInt(u16, b[screen + 20 ..][0..2], 1280, .little);
    std.mem.writeInt(u16, b[screen + 22 ..][0..2], 800, .little);
    std.mem.writeInt(u32, b[screen + 32 ..][0..4], 0x21, .little);
    b[screen + 38] = 24;
    std.mem.writeInt(u16, b[6..8], (screen + 40 - 8) / 4, .little);
    const len = setupLength(&b).?;
    try testing.expectEqual(@as(usize, screen + 40), len);
    const s = try parseSetup(b[0..len]);
    try testing.expectEqual(@as(u32, 0x3f6), s.root);
    try testing.expectEqual(@as(u32, 0x00200000), s.id_base);
    try testing.expectEqual(@as(u16, 1280), s.width);
    try testing.expectEqual(@as(u8, 24), s.root_depth);
    try testing.expectEqual(@as(u32, 0x21), s.root_visual);
    b[0] = 0;
    try testing.expectError(error.Refused, parseSetup(b[0..len]));
}

test "replies are as long as they say, events are 32 bytes" {
    var b: [64]u8 = @splat(0);
    b[0] = ev.map_request;
    try testing.expectEqual(@as(?usize, 32), messageLength(&b));
    try testing.expectEqual(@as(?usize, null), messageLength(b[0..31]));
    b[0] = 1;
    std.mem.writeInt(u32, b[4..8], 2, .little);
    try testing.expectEqual(@as(?usize, 40), messageLength(&b));
    try testing.expectEqual(@as(?usize, null), messageLength(b[0..39]));
    // a property reply of 5 bytes of format 8
    b[1] = 8;
    std.mem.writeInt(u32, b[8..12], atom.STRING, .little);
    std.mem.writeInt(u32, b[16..20], 5, .little);
    @memcpy(b[32..37], "xterm");
    const p = parseProperty(b[0..40]);
    try testing.expectEqualStrings("xterm", p.value);
    try testing.expectEqual(atom.STRING, p.kind);
    try testing.expectEqual(@as(?u32, null), p.word(0));
}

test "the cookie file names any display, and the cookie is found again" {
    const cookie: [16]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var buf: [64]u8 = undefined;
    const file = authFile(&buf, cookie);
    try testing.expectEqual(@as(usize, 2 + 2 + 2 + 2 + cookie_name.len + 2 + 16), file.len);
    try testing.expectEqual(cookie, findCookie(file, 7).?);
    try testing.expectEqual(@as(?[16]u8, null), findCookie(file[0 .. file.len - 1], 7));
    var setup_buf: [64]u8 = undefined;
    const s = setupRequest(&setup_buf, cookie);
    try testing.expectEqual(@as(usize, 48), s.len);
    try testing.expectEqual(@as(u8, 'l'), s[0]);
    try testing.expectEqualSlices(u8, &cookie, s[32..48]);
}

test "display names" {
    try testing.expectEqual(@as(?u32, 1), displayNumber(":1"));
    try testing.expectEqual(@as(?u32, 12), displayNumber(":12.0"));
    try testing.expectEqual(@as(?u32, 0), displayNumber("unix:0"));
    try testing.expectEqual(@as(?u32, null), displayNumber("host:0"));
    try testing.expectEqual(@as(?u32, null), displayNumber("wayland-0"));
}

test "Latin-1 titles become UTF-8" {
    const t = try latin1ToUtf8(testing.allocator, "caf\xe9");
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("café", t);
}
