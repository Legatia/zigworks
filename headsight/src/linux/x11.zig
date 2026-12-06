//! An X11 client in a few requests, spoken over the server's Unix socket:
//! setup with MIT-MAGIC-COOKIE-1, atoms and properties for the window list,
//! GetImage (through MIT-SHM when the server has it) for pictures. No Xlib.
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const common = @import("common.zig");

pub const Error = error{ Problem, Gone, OutOfMemory };

pub const Display = struct { num: u32, screen: u32 };

/// ":0", ":1.0", "unix:2". TCP displays (host:N) are refused.
pub fn parseDisplay(s: []const u8) ?Display {
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    const host = s[0..colon];
    if (host.len > 0 and !std.mem.eql(u8, host, "unix")) return null;
    const rest = s[colon + 1 ..];
    const dot = std.mem.indexOfScalar(u8, rest, '.');
    const num = std.fmt.parseInt(u32, rest[0 .. dot orelse rest.len], 10) catch return null;
    const screen = if (dot) |d| std.fmt.parseInt(u32, rest[d + 1 ..], 10) catch return null else 0;
    return .{ .num = num, .screen = screen };
}

/// The MIT-MAGIC-COOKIE-1 for display `num` on `host` in an Xauthority file:
/// an entry for this host (family local) or a wildcard entry.
pub fn findCookie(file: []const u8, host: []const u8, num: u32) ?[]const u8 {
    var numbuf: [12]u8 = undefined;
    const want_num = std.fmt.bufPrint(&numbuf, "{d}", .{num}) catch return null;
    var i: usize = 0;
    var wild: ?[]const u8 = null;
    while (i + 2 <= file.len) {
        const family = std.mem.readInt(u16, file[i..][0..2], .big);
        i += 2;
        var fields: [4][]const u8 = undefined;
        for (&fields) |*f| {
            if (i + 2 > file.len) return wild;
            const n = std.mem.readInt(u16, file[i..][0..2], .big);
            i += 2;
            if (i + n > file.len) return wild;
            f.* = file[i .. i + n];
            i += n;
        }
        const addr, const number, const name, const data = fields;
        if (!std.mem.eql(u8, name, "MIT-MAGIC-COOKIE-1")) continue;
        if (number.len > 0 and !std.mem.eql(u8, number, want_num)) continue;
        if (family == 256 and std.mem.eql(u8, addr, host)) return data; // FamilyLocal
        if (family == 65535 and wild == null) wild = data; // FamilyWild
    }
    return wild;
}

pub const Setup = struct {
    root: u32,
    width: u16,
    height: u16,
    root_depth: u8,
    xid_base: u32,
    xid_mask: u32,
    /// Bits per pixel for depth 24 and 32 (0 if absent).
    bpp24: u8,
    bpp32: u8,
    lsb_first: bool,
};

/// Parses the setup reply's additional data (after the 8-byte header).
pub fn parseSetup(d: []const u8, screen: u32) ?Setup {
    if (d.len < 32) return null;
    const rd16 = struct {
        fn f(b: []const u8, o: usize) u16 {
            return std.mem.readInt(u16, b[o..][0..2], .little);
        }
    }.f;
    const rd32 = struct {
        fn f(b: []const u8, o: usize) u32 {
            return std.mem.readInt(u32, b[o..][0..4], .little);
        }
    }.f;
    const vendor_len = rd16(d, 16);
    const nscreens = d[20];
    const nformats = d[21];
    var s = Setup{ .root = 0, .width = 0, .height = 0, .root_depth = 0, .xid_base = rd32(d, 4), .xid_mask = rd32(d, 8), .bpp24 = 0, .bpp32 = 0, .lsb_first = d[22] == 0 };
    var o: usize = 32 + pad4(vendor_len);
    for (0..nformats) |_| {
        if (o + 8 > d.len) return null;
        if (d[o] == 24) s.bpp24 = d[o + 1];
        if (d[o] == 32) s.bpp32 = d[o + 1];
        o += 8;
    }
    for (0..nscreens) |si| {
        if (o + 40 > d.len) return null;
        if (si == screen) {
            s.root = rd32(d, o);
            s.width = rd16(d, o + 20);
            s.height = rd16(d, o + 22);
            s.root_depth = d[o + 38];
            return s;
        }
        const ndepths = d[o + 39];
        o += 40;
        for (0..ndepths) |_| {
            if (o + 8 > d.len) return null;
            const nvis = rd16(d, o + 2);
            o += 8 + @as(usize, nvis) * 24;
        }
    }
    return null;
}

fn pad4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

pub const Window = common.Window;

const op = struct {
    const get_window_attributes = 3;
    const get_geometry = 14;
    const query_tree = 15;
    const intern_atom = 16;
    const get_property = 20;
    const translate_coordinates = 40;
    const get_input_focus = 43;
    const get_image = 73;
    const query_extension = 98;
};

pub const Conn = struct {
    alloc: std.mem.Allocator,
    fd: sys.fd_t,
    setup: Setup,
    seq: u16 = 0,
    xid_next: u32 = 1,
    shm: ?ShmState = null,
    shm_tried: bool = false,
    shm_opcode: u8 = 0,

    const ShmState = struct { seg: u32, mem: sys.SysvShm };

    /// Connects to $DISPLAY. On failure the reason is in why.text().
    pub fn open(alloc: std.mem.Allocator) Error!Conn {
        // An X server resets when its last client leaves (Xvfb with nothing
        // in it, after headsight's own check) and drops connections while it
        // does: try again for up to a second.
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            return openOnce(alloc) catch |e| switch (e) {
                error.Resetting => if (tries < 20) {
                    sys.sleepMs(50);
                    continue;
                } else why.set("the X server at DISPLAY={s} keeps closing the connection", .{sys.getenv("DISPLAY") orelse ""}),
                else => |x| x,
            };
        }
    }

    fn openOnce(alloc: std.mem.Allocator) (Error || error{Resetting})!Conn {
        const dpy_s = sys.getenv("DISPLAY") orelse return why.set("DISPLAY is not set", .{});
        const dpy = parseDisplay(dpy_s) orelse return why.set("DISPLAY={s} is not a local display; headsight reads X11 only through the local socket (:N)", .{dpy_s});
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/tmp/.X11-unix/X{d}", .{dpy.num}) catch unreachable;
        const fd = sys.connectUnix(path, true) catch sys.connectUnix(path, false) catch
            return why.set("can't connect to the X server at DISPLAY={s} ({s} missing or refused)", .{ dpy_s, path });
        errdefer sys.close(fd);

        // the cookie, if there is an authority file
        var host_buf: [65]u8 = undefined;
        const host = sys.hostname(&host_buf);
        var auth_file: ?[]u8 = null;
        defer if (auth_file) |f| alloc.free(f);
        if (sys.getenv("XAUTHORITY")) |p| {
            const z = alloc.dupeSentinel(u8, p, 0) catch return error.OutOfMemory;
            defer alloc.free(z);
            auth_file = sys.readFile(alloc, z, 1 << 20);
        } else if (sys.getenv("HOME")) |home| {
            const z = std.fmt.allocPrintSentinel(alloc, "{s}/.Xauthority", .{home}, 0) catch return error.OutOfMemory;
            defer alloc.free(z);
            auth_file = sys.readFile(alloc, z, 1 << 20);
        }
        const cookie: []const u8 = if (auth_file) |f| findCookie(f, host, dpy.num) orelse "" else "";
        const auth_name: []const u8 = if (cookie.len > 0) "MIT-MAGIC-COOKIE-1" else "";

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, &.{ 'l', 0 });
        try put16(alloc, &req, 11);
        try put16(alloc, &req, 0);
        try put16(alloc, &req, @intCast(auth_name.len));
        try put16(alloc, &req, @intCast(cookie.len));
        try put16(alloc, &req, 0);
        try putPadded(alloc, &req, auth_name);
        try putPadded(alloc, &req, cookie);
        sys.writeAll(fd, req.items) catch return why.set("the X server at DISPLAY={s} closed the connection", .{dpy_s});

        var hdr: [8]u8 = undefined;
        sys.readAll(fd, &hdr, 5000) catch |e| return if (e == error.Closed) error.Resetting else why.set("the X server at DISPLAY={s} did not answer", .{dpy_s});
        const extra = @as(usize, std.mem.readInt(u16, hdr[6..8], .little)) * 4;
        const data = try alloc.alloc(u8, extra);
        defer alloc.free(data);
        sys.readAll(fd, data, 5000) catch return why.set("the X server at DISPLAY={s} did not answer", .{dpy_s});
        if (hdr[0] != 1) {
            const reason = if (hdr[0] == 0) data[0..@min(hdr[1], data.len)] else "it asks for more authentication";
            return why.set("the X server at DISPLAY={s} refused the connection: {s}", .{ dpy_s, std.mem.trimEnd(u8, reason, "\n") });
        }
        const setup = parseSetup(data, dpy.screen) orelse return why.set("the X server at DISPLAY={s} has no screen {d}", .{ dpy_s, dpy.screen });
        if (!setup.lsb_first or setup.bpp24 != 32 or (setup.root_depth != 24 and setup.root_depth != 32))
            return why.set("the X screen is depth {d} at {d} bits per pixel; headsight reads depth 24 or 32 at 32 bits per pixel only", .{ setup.root_depth, setup.bpp24 });
        return .{ .alloc = alloc, .fd = fd, .setup = setup };
    }

    pub fn close(c: *Conn) void {
        if (c.shm) |*s| s.mem.deinit();
        sys.close(c.fd);
    }

    fn newId(c: *Conn) u32 {
        const id = c.setup.xid_base | (c.xid_next & c.setup.xid_mask);
        c.xid_next += 1;
        return id;
    }

    /// Sends one request; returns its sequence number.
    fn send(c: *Conn, bytes: []const u8) Error!u16 {
        std.debug.assert(bytes.len % 4 == 0);
        sys.writeAll(c.fd, bytes) catch return why.set("the X server closed the connection", .{});
        c.seq +%= 1;
        return c.seq;
    }

    const Reply = struct { head: [32]u8, data: []u8 };

    /// Reads until the reply (or error) for `seq`. With `into`, the reply's
    /// data goes there when it has exactly that length.
    fn reply(c: *Conn, seq: u16, into: ?[]u8) Error!Reply {
        while (true) {
            var head: [32]u8 = undefined;
            sys.readAll(c.fd, &head, 10_000) catch return why.set("the X server stopped answering", .{});
            const got_seq = std.mem.readInt(u16, head[2..4], .little);
            switch (head[0]) {
                0 => { // error
                    if (got_seq != seq) continue; // an earlier request's, already given up
                    return switch (head[1]) {
                        3, 8, 9 => error.Gone, // BadWindow, BadMatch, BadDrawable
                        else => why.set("the X server answered error {d} to request {d}", .{ head[1], head[10] }),
                    };
                },
                1 => {
                    const extra = @as(usize, std.mem.readInt(u32, head[4..8], .little)) * 4;
                    const buf = if (into) |dst| (if (dst.len == extra and got_seq == seq) dst else try c.alloc.alloc(u8, extra)) else try c.alloc.alloc(u8, extra);
                    sys.readAll(c.fd, buf, 10_000) catch {
                        if (into == null or buf.ptr != into.?.ptr) c.alloc.free(buf);
                        return why.set("the X server stopped answering", .{});
                    };
                    if (got_seq != seq) {
                        if (into == null or buf.ptr != into.?.ptr) c.alloc.free(buf);
                        continue;
                    }
                    return .{ .head = head, .data = buf };
                },
                else => continue, // an event; none is selected, but skip any
            }
        }
    }

    fn freeReply(c: *Conn, r: Reply, into: ?[]u8) void {
        if (into) |dst| if (r.data.ptr == dst.ptr) return;
        c.alloc.free(r.data);
    }

    pub fn internAtom(c: *Conn, name: []const u8) Error!u32 {
        var b: [64]u8 = @splat(0);
        b[0] = op.intern_atom;
        b[1] = 0;
        const len = 8 + pad4(name.len);
        std.mem.writeInt(u16, b[2..4], @intCast(len / 4), .little);
        std.mem.writeInt(u16, b[4..6], @intCast(name.len), .little);
        @memcpy(b[8..][0..name.len], name);
        const r = try c.reply(try c.send(b[0..len]), null);
        defer c.freeReply(r, null);
        return std.mem.readInt(u32, r.head[8..12], .little);
    }

    pub const Prop = struct { type: u32, format: u8, value: []u8, raw: []u8 };

    /// A property's value (caller frees .value), or null when unset.
    pub fn getProperty(c: *Conn, win: u32, prop: u32, max_bytes: u32) Error!?Prop {
        var b: [24]u8 = undefined;
        b[0] = op.get_property;
        b[1] = 0;
        std.mem.writeInt(u16, b[2..4], 6, .little);
        std.mem.writeInt(u32, b[4..8], win, .little);
        std.mem.writeInt(u32, b[8..12], prop, .little);
        std.mem.writeInt(u32, b[12..16], 0, .little); // AnyPropertyType
        std.mem.writeInt(u32, b[16..20], 0, .little);
        std.mem.writeInt(u32, b[20..24], max_bytes / 4, .little);
        const r = try c.reply(try c.send(&b), null);
        const typ = std.mem.readInt(u32, r.head[8..12], .little);
        if (typ == 0) {
            c.freeReply(r, null);
            return null;
        }
        const format = r.head[1];
        const n = std.mem.readInt(u32, r.head[16..20], .little) * (@as(u32, format) / 8);
        const v = r.data;
        return .{ .type = typ, .format = format, .value = if (n <= v.len) v[0..n] else v, .raw = v };
    }

    pub fn freeProp(c: *Conn, p: Prop) void {
        c.alloc.free(p.raw);
    }

    pub fn queryTree(c: *Conn, win: u32) Error![]u32 {
        var b: [8]u8 = undefined;
        b[0] = op.query_tree;
        b[1] = 0;
        std.mem.writeInt(u16, b[2..4], 2, .little);
        std.mem.writeInt(u32, b[4..8], win, .little);
        const r = try c.reply(try c.send(&b), null);
        defer c.freeReply(r, null);
        const n = std.mem.readInt(u16, r.head[16..18], .little);
        const out = try c.alloc.alloc(u32, n);
        for (out, 0..) |*o, i| o.* = std.mem.readInt(u32, r.data[i * 4 ..][0..4], .little);
        return out;
    }

    pub const Geometry = struct { x: i32, y: i32, w: u32, h: u32 };

    pub fn geometry(c: *Conn, win: u32) Error!Geometry {
        var b: [8]u8 = undefined;
        b[0] = op.get_geometry;
        b[1] = 0;
        std.mem.writeInt(u16, b[2..4], 2, .little);
        std.mem.writeInt(u32, b[4..8], win, .little);
        const r = try c.reply(try c.send(&b), null);
        defer c.freeReply(r, null);
        return .{
            .x = std.mem.readInt(i16, r.head[12..14], .little),
            .y = std.mem.readInt(i16, r.head[14..16], .little),
            .w = std.mem.readInt(u16, r.head[16..18], .little),
            .h = std.mem.readInt(u16, r.head[18..20], .little),
        };
    }

    /// Where the window's top left corner is on the root window.
    pub fn rootPosition(c: *Conn, win: u32) Error![2]i32 {
        var b: [16]u8 = undefined;
        b[0] = op.translate_coordinates;
        b[1] = 0;
        std.mem.writeInt(u16, b[2..4], 4, .little);
        std.mem.writeInt(u32, b[4..8], win, .little);
        std.mem.writeInt(u32, b[8..12], c.setup.root, .little);
        std.mem.writeInt(i16, b[12..14], 0, .little);
        std.mem.writeInt(i16, b[14..16], 0, .little);
        const r = try c.reply(try c.send(&b), null);
        defer c.freeReply(r, null);
        return .{ std.mem.readInt(i16, r.head[12..14], .little), std.mem.readInt(i16, r.head[14..16], .little) };
    }

    pub const Attrs = struct { viewable: bool, override_redirect: bool, input_only: bool };

    pub fn attributes(c: *Conn, win: u32) Error!Attrs {
        var b: [8]u8 = undefined;
        b[0] = op.get_window_attributes;
        b[1] = 0;
        std.mem.writeInt(u16, b[2..4], 2, .little);
        std.mem.writeInt(u32, b[4..8], win, .little);
        const r = try c.reply(try c.send(&b), null);
        defer c.freeReply(r, null);
        // head[12..14] class, data starts at byte 32 of the reply
        const class = std.mem.readInt(u16, r.head[12..14], .little);
        return .{ .viewable = r.head[26] == 2, .override_redirect = r.head[27] != 0, .input_only = class == 2 };
    }

    /// A round trip: every request before it has been handled when it returns.
    fn sync(c: *Conn) Error!void {
        var b: [4]u8 = .{ op.get_input_focus, 0, 1, 0 };
        const r = try c.reply(try c.send(&b), null);
        c.freeReply(r, null);
    }

    fn setupShm(c: *Conn, size: usize) void {
        if (c.shm) |*s| {
            if (s.mem.mem.len >= size) return;
            // detach the old segment, make a bigger one
            var d: [8]u8 = undefined;
            d[0] = c.shm_opcode;
            d[1] = 2; // ShmDetach
            std.mem.writeInt(u16, d[2..4], 2, .little);
            std.mem.writeInt(u32, d[4..8], s.seg, .little);
            _ = c.send(&d) catch {};
            s.mem.deinit();
            c.shm = null;
        } else if (c.shm_tried) return;
        if (!c.shm_tried) {
            c.shm_tried = true;
            const name = "MIT-SHM";
            var b: [16]u8 = @splat(0);
            b[0] = op.query_extension;
            std.mem.writeInt(u16, b[2..4], 4, .little);
            std.mem.writeInt(u16, b[4..6], name.len, .little);
            @memcpy(b[8..][0..name.len], name);
            const r = c.reply(c.send(&b) catch return, null) catch return;
            defer c.freeReply(r, null);
            if (r.head[8] == 0) return;
            c.shm_opcode = r.head[9];
        }
        if (c.shm_opcode == 0) return;
        var mem = sys.SysvShm.init(size) catch return;
        const seg = c.newId();
        var b: [16]u8 = undefined;
        b[0] = c.shm_opcode;
        b[1] = 1; // ShmAttach
        std.mem.writeInt(u16, b[2..4], 4, .little);
        std.mem.writeInt(u32, b[4..8], seg, .little);
        std.mem.writeInt(u32, b[8..12], mem.id, .little);
        b[12] = 0; // read-write: the server writes into it
        b[13] = 0;
        b[14] = 0;
        b[15] = 0;
        _ = c.send(&b) catch {
            mem.deinit();
            return;
        };
        c.sync() catch {
            // the server could not attach (another machine, or SHM off)
            mem.deinit();
            c.shm_opcode = 0;
            return;
        };
        mem.markRemoved();
        c.shm = .{ .seg = seg, .mem = mem };
    }

    /// Reads w x h pixels at x,y of `drawable` into `out` (BGRA, w*4 per row).
    pub fn getImage(c: *Conn, drawable: u32, x: i32, y: i32, w: u32, h: u32, out: []u8) Error!void {
        const size = @as(usize, w) * h * 4;
        std.debug.assert(out.len >= size);
        if (size == 0) return;
        c.setupShm(size);
        if (c.shm) |s| {
            var b: [32]u8 = undefined;
            b[0] = c.shm_opcode;
            b[1] = 4; // ShmGetImage
            std.mem.writeInt(u16, b[2..4], 8, .little);
            std.mem.writeInt(u32, b[4..8], drawable, .little);
            std.mem.writeInt(i16, b[8..10], @intCast(x), .little);
            std.mem.writeInt(i16, b[10..12], @intCast(y), .little);
            std.mem.writeInt(u16, b[12..14], @intCast(w), .little);
            std.mem.writeInt(u16, b[14..16], @intCast(h), .little);
            std.mem.writeInt(u32, b[16..20], 0xffffffff, .little);
            b[20] = 2; // ZPixmap
            b[21] = 0;
            b[22] = 0;
            b[23] = 0;
            std.mem.writeInt(u32, b[24..28], s.seg, .little);
            std.mem.writeInt(u32, b[28..32], 0, .little);
            const r = try c.reply(try c.send(&b), null);
            c.freeReply(r, null);
            @memcpy(out[0..size], s.mem.mem[0..size]);
            return;
        }
        var b: [20]u8 = undefined;
        b[0] = op.get_image;
        b[1] = 2; // ZPixmap
        std.mem.writeInt(u16, b[2..4], 5, .little);
        std.mem.writeInt(u32, b[4..8], drawable, .little);
        std.mem.writeInt(i16, b[8..10], @intCast(x), .little);
        std.mem.writeInt(i16, b[10..12], @intCast(y), .little);
        std.mem.writeInt(u16, b[12..14], @intCast(w), .little);
        std.mem.writeInt(u16, b[14..16], @intCast(h), .little);
        std.mem.writeInt(u32, b[16..20], 0xffffffff, .little);
        const r = try c.reply(try c.send(&b), out[0..size]);
        defer c.freeReply(r, out[0..size]);
        if (r.data.ptr != out.ptr) {
            if (r.data.len < size) return why.set("the X server sent a picture of an unexpected size", .{});
            @memcpy(out[0..size], r.data[0..size]);
        }
    }

    /// The screen, or window `id`, into `pic`.
    pub fn grab(c: *Conn, is_window: bool, id: u32, pic: *common.Pic) Error!void {
        if (!is_window) return c.screen(try pic.size(c.setup.width, c.setup.height));
        const g = try c.geometry(id);
        if (g.w == 0 or g.h == 0) return error.Gone;
        try c.window(id, g, try pic.size(g.w, g.h));
    }

    /// The whole screen into `out` (width x height, BGRA).
    pub fn screen(c: *Conn, out: []u8) Error!void {
        return c.getImage(c.setup.root, 0, 0, c.setup.width, c.setup.height, out);
    }

    /// Window `win` as a w x h BGRA picture; the part outside the screen is black.
    pub fn window(c: *Conn, win: u32, g: Geometry, out: []u8) Error!void {
        const pos = try c.rootPosition(win);
        const sw: i32 = c.setup.width;
        const sh: i32 = c.setup.height;
        const x0 = @max(0, -pos[0]);
        const y0 = @max(0, -pos[1]);
        const x1 = @min(@as(i32, @intCast(g.w)), sw - pos[0]);
        const y1 = @min(@as(i32, @intCast(g.h)), sh - pos[1]);
        const size = @as(usize, g.w) * g.h * 4;
        if (x1 <= x0 or y1 <= y0) {
            @memset(out[0..size], 0);
            return;
        }
        const vw: u32 = @intCast(x1 - x0);
        const vh: u32 = @intCast(y1 - y0);
        if (vw == g.w and vh == g.h) return c.getImage(win, 0, 0, g.w, g.h, out);
        @memset(out[0..size], 0);
        const part = try c.alloc.alloc(u8, @as(usize, vw) * vh * 4);
        defer c.alloc.free(part);
        try c.getImage(win, x0, y0, vw, vh, part);
        const row = @as(usize, vw) * 4;
        for (0..vh) |yy| {
            const dst = ((@as(usize, @intCast(y0)) + yy) * g.w + @as(usize, @intCast(x0))) * 4;
            @memcpy(out[dst..][0..row], part[yy * row ..][0..row]);
        }
    }

    fn stringProp(c: *Conn, win: u32, atom: u32) Error!?[]u8 {
        if (atom == 0) return null;
        const p = (try c.getProperty(win, atom, 4096)) orelse return null;
        defer c.freeProp(p);
        if (p.format != 8) return null;
        return try c.alloc.dupe(u8, p.value);
    }

    /// App (WM_CLASS's class) and title (_NET_WM_NAME, else WM_NAME); null
    /// when the window has neither.
    fn names(c: *Conn, win: u32, at: Atoms) Error!?[2][]u8 {
        const class = try c.stringProp(win, at.wm_class);
        const title = (try c.stringProp(win, at.net_wm_name)) orelse try c.stringProp(win, at.wm_name);
        if (class == null and title == null) return null;
        var app: []u8 = class orelse try c.alloc.dupe(u8, "");
        if (class != null) {
            // "instance\0Class\0": the class is the second string
            var it = std.mem.splitScalar(u8, app, 0);
            const inst = it.next() orelse "";
            const cls = it.next() orelse inst;
            const one = try c.alloc.dupe(u8, if (cls.len > 0) cls else inst);
            c.alloc.free(app);
            app = one;
        }
        return .{ app, title orelse try c.alloc.dupe(u8, "") };
    }

    const Atoms = struct { wm_class: u32, wm_name: u32, net_wm_name: u32, wm_state: u32, stacking: u32, client_list: u32 };

    fn atoms(c: *Conn) Error!Atoms {
        return .{
            .wm_class = 67, // predefined atoms
            .wm_name = 39,
            .net_wm_name = try c.internAtom("_NET_WM_NAME"),
            .wm_state = try c.internAtom("WM_STATE"),
            .stacking = try c.internAtom("_NET_CLIENT_LIST_STACKING"),
            .client_list = try c.internAtom("_NET_CLIENT_LIST"),
        };
    }

    /// Windows that can be watched, front to back.
    pub fn windows(c: *Conn) Error![]Window {
        const at = try c.atoms();
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(c.alloc);
        // a window manager's list, bottom to top
        const list = (try c.getProperty(c.setup.root, at.stacking, 1 << 16)) orelse try c.getProperty(c.setup.root, at.client_list, 1 << 16);
        if (list) |p| {
            defer c.freeProp(p);
            if (p.format == 32) {
                var i: usize = p.value.len / 4;
                while (i > 0) {
                    i -= 1;
                    try ids.append(c.alloc, std.mem.readInt(u32, p.value[i * 4 ..][0..4], .little));
                }
            }
        }
        if (ids.items.len == 0) {
            // no window manager list: the root's children, top first, or the
            // client inside each (a frame holds one with WM_STATE)
            const kids = try c.queryTree(c.setup.root);
            defer c.alloc.free(kids);
            var i: usize = kids.len;
            while (i > 0) {
                i -= 1;
                const k = kids[i];
                const a = c.attributes(k) catch continue;
                if (!a.viewable or a.override_redirect or a.input_only) continue;
                if (try c.hasProp(k, at.wm_state) or try c.hasProp(k, at.wm_name) or try c.hasProp(k, at.wm_class)) {
                    try ids.append(c.alloc, k);
                    continue;
                }
                const inner = c.queryTree(k) catch continue;
                defer c.alloc.free(inner);
                for (inner) |w| if (try c.hasProp(w, at.wm_state)) {
                    try ids.append(c.alloc, w);
                    break;
                };
            }
        }
        var out: std.ArrayList(Window) = .empty;
        errdefer {
            for (out.items) |w| {
                c.alloc.free(w.app);
                c.alloc.free(w.title);
            }
            out.deinit(c.alloc);
        }
        for (ids.items) |id| {
            const a = c.attributes(id) catch continue;
            if (!a.viewable) continue;
            const g = c.geometry(id) catch continue;
            if (g.w == 0 or g.h == 0) continue;
            const pos = c.rootPosition(id) catch continue;
            const n = (try c.names(id, at)) orelse [2][]u8{ try c.alloc.dupe(u8, ""), try c.alloc.dupe(u8, "") };
            try out.append(c.alloc, .{ .id = id, .app = n[0], .title = n[1], .x = pos[0], .y = pos[1], .w = g.w, .h = g.h });
        }
        return out.toOwnedSlice(c.alloc);
    }

    fn hasProp(c: *Conn, win: u32, atom: u32) Error!bool {
        const p = (c.getProperty(win, atom, 4) catch |e| switch (e) {
            error.Gone => return false,
            else => return e,
        }) orelse return false;
        c.freeProp(p);
        return true;
    }
};

fn put16(alloc: std.mem.Allocator, l: *std.ArrayList(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try l.appendSlice(alloc, &b);
}

fn putPadded(alloc: std.mem.Allocator, l: *std.ArrayList(u8), s: []const u8) !void {
    try l.appendSlice(alloc, s);
    try l.appendNTimes(alloc, 0, pad4(s.len) - s.len);
}

// ---- tests ----

const testing = std.testing;

test "x11_display_names" {
    try testing.expectEqual(Display{ .num = 0, .screen = 0 }, parseDisplay(":0").?);
    try testing.expectEqual(Display{ .num = 99, .screen = 1 }, parseDisplay(":99.1").?);
    try testing.expectEqual(Display{ .num = 2, .screen = 0 }, parseDisplay("unix:2").?);
    try testing.expect(parseDisplay("localhost:10.0") == null);
    try testing.expect(parseDisplay("example.org:0") == null);
    try testing.expect(parseDisplay("") == null);
    try testing.expect(parseDisplay(":x") == null);
}

fn authEntry(alloc: std.mem.Allocator, l: *std.ArrayList(u8), family: u16, addr: []const u8, num: []const u8, name: []const u8, data: []const u8) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, family, .big);
    try l.appendSlice(alloc, &b);
    for ([_][]const u8{ addr, num, name, data }) |f| {
        std.mem.writeInt(u16, &b, @intCast(f.len), .big);
        try l.appendSlice(alloc, &b);
        try l.appendSlice(alloc, f);
    }
}

test "x11_cookie_for_this_host_and_display" {
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(testing.allocator);
    try authEntry(testing.allocator, &f, 256, "otherhost", "0", "MIT-MAGIC-COOKIE-1", "AAAA");
    try authEntry(testing.allocator, &f, 256, "box", "1", "MIT-MAGIC-COOKIE-1", "BBBB");
    try authEntry(testing.allocator, &f, 256, "box", "0", "XDM-AUTHORIZATION-1", "CCCC");
    try authEntry(testing.allocator, &f, 256, "box", "0", "MIT-MAGIC-COOKIE-1", "DDDD");
    try testing.expectEqualStrings("DDDD", findCookie(f.items, "box", 0).?);
    try testing.expectEqualStrings("BBBB", findCookie(f.items, "box", 1).?);
    try testing.expect(findCookie(f.items, "box", 7) == null);
    // a wildcard entry (xvfb-run writes these) for any host
    try authEntry(testing.allocator, &f, 65535, "", "7", "MIT-MAGIC-COOKIE-1", "WWWW");
    try testing.expectEqualStrings("WWWW", findCookie(f.items, "box", 7).?);
    // a cut-off file gives what was found so far
    try testing.expect(findCookie(f.items[0 .. f.items.len - 2], "box", 7) == null);
}

test "x11_setup_reply" {
    // the additional data of a setup reply: 32 fixed bytes, vendor "Xv" (4),
    // formats (depth 1, 24), one screen with one depth and one visual
    var d: std.ArrayList(u8) = .empty;
    defer d.deinit(testing.allocator);
    const a = testing.allocator;
    var fixed: [32]u8 = @splat(0);
    std.mem.writeInt(u32, fixed[4..8], 0x00400000, .little);
    std.mem.writeInt(u32, fixed[8..12], 0x001fffff, .little);
    std.mem.writeInt(u16, fixed[16..18], 2, .little);
    fixed[20] = 1; // screens
    fixed[21] = 2; // formats
    fixed[22] = 0; // LSBFirst
    try d.appendSlice(a, &fixed);
    try d.appendSlice(a, &.{ 'X', 'v', 0, 0 });
    try d.appendSlice(a, &.{ 1, 1, 32, 0, 0, 0, 0, 0 });
    try d.appendSlice(a, &.{ 24, 32, 32, 0, 0, 0, 0, 0 });
    var scr: [40]u8 = @splat(0);
    std.mem.writeInt(u32, scr[0..4], 0x1e3, .little);
    std.mem.writeInt(u16, scr[20..22], 1280, .little);
    std.mem.writeInt(u16, scr[22..24], 800, .little);
    scr[38] = 24;
    scr[39] = 1;
    try d.appendSlice(a, &scr);
    try d.appendSlice(a, &.{ 24, 0, 1, 0, 0, 0, 0, 0 });
    try d.appendNTimes(a, 0, 24);
    const s = parseSetup(d.items, 0).?;
    try testing.expectEqual(@as(u32, 0x1e3), s.root);
    try testing.expectEqual(@as(u16, 1280), s.width);
    try testing.expectEqual(@as(u16, 800), s.height);
    try testing.expectEqual(@as(u8, 24), s.root_depth);
    try testing.expectEqual(@as(u8, 32), s.bpp24);
    try testing.expect(s.lsb_first);
    try testing.expectEqual(@as(u32, 0x00400000), s.xid_base);
    try testing.expect(parseSetup(d.items, 1) == null);
    try testing.expect(parseSetup(d.items[0..40], 0) == null);
}
