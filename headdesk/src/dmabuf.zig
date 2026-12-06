//! zwp_linux_dmabuf_v1, version 3: pictures in dma-bufs. With no GPU in
//! the server, a dma-buf is read the way shared memory is: mapped, in
//! plain rows. That works for memory any CPU can map and whose layout is
//! LINEAR (udmabuf, vgem, a GPU driver asked for LINEAR); everything else
//! is refused when the buffer is made, with a reason in `status`.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const wire = @import("wire.zig");
const server = @import("server.zig");
const Server = server.Server;

/// DRM format codes ("fourcc").
pub const fourcc = struct {
    pub const argb8888: u32 = 0x34325241; // AR24
    pub const xrgb8888: u32 = 0x34325258; // XR24
    pub const abgr8888: u32 = 0x34324241; // AB24
    pub const xbgr8888: u32 = 0x34324258; // XB24
};

/// What is offered, each with the LINEAR modifier only.
pub const formats = [_]u32{ fourcc.argb8888, fourcc.xrgb8888, fourcc.abgr8888, fourcc.xbgr8888 };

pub const mod_linear: u64 = 0;

/// The format a buffer gets in the server: wl_shm's numbers for the two
/// formats wl_shm has (0 and 1), the DRM code for the others.
pub fn shmFormat(code: u32) u32 {
    return switch (code) {
        fourcc.argb8888 => 0,
        fourcc.xrgb8888 => 1,
        else => code,
    };
}

pub const Plane = struct {
    fd: sys.fd_t = -1,
    offset: u32 = 0,
    stride: u32 = 0,
    modifier: u64 = 0,
};

/// A zwp_linux_buffer_params_v1: the planes added so far.
pub const Params = struct {
    planes: [4]?Plane = @splat(null),
    used: bool = false,

    fn closeAll(p: *Params) void {
        for (&p.planes) |*pl| {
            if (pl.*) |one| {
                if (one.fd >= 0) sys.close(one.fd);
            }
            pl.* = null;
        }
    }
};

/// Why a buffer with these planes can't be read, or null when it can.
/// `size` is the size of the first plane's dma-buf.
pub fn check(p: *const Params, w: i32, h: i32, format: u32, flags: u32, size: usize) ?[]const u8 {
    const first = p.planes[0] orelse return "no plane was added";
    for (p.planes[1..]) |pl| {
        if (pl != null) return "more than one plane (only one-plane RGB formats are read)";
    }
    if (std.mem.findScalar(u32, &formats, format) == null) return "a format that was not offered";
    if (first.modifier != mod_linear) return "a modifier other than LINEAR (that layout can't be read without the GPU that made it)";
    if (flags != 0) return "flags (y-invert, interlaced, bottom first) are not read";
    if (w <= 0 or h <= 0 or w > 16384 or h > 16384) return "a size of 0 or over 16384";
    if (size == 0) return "the dma-buf's size can't be told";
    const row: u64 = @as(u64, @intCast(w)) * 4;
    if (first.stride < row) return "rows shorter than the width";
    const need = @as(u64, first.offset) + @as(u64, first.stride) * @as(u64, @intCast(h - 1)) + row;
    if (need > size) return "the rows do not fit in the dma-buf";
    return null;
}

const DMA_BUF_IOCTL_SYNC: u32 = 0x40086200;
const sync_read: u64 = 1;
const sync_end: u64 = 4;

/// Brackets a read of a mapped dma-buf, so that a driver's caches are
/// right. Fails silently where there is no dma-buf behind the descriptor.
pub fn syncRead(fd: sys.fd_t, start: bool) void {
    var flags: u64 = sync_read | (if (start) 0 else sync_end);
    _ = linux.ioctl(fd, DMA_BUF_IOCTL_SYNC, @intFromPtr(&flags));
}

/// Sent to a client when it binds zwp_linux_dmabuf_v1.
pub fn announce(s: *Server, c: *server.Client, id: u32) void {
    for (formats) |f| {
        s.send(c, id, 0, .{f}); // format (for version 1 and 2)
        s.send(c, id, 1, .{ f, @as(u32, @truncate(mod_linear >> 32)), @as(u32, @truncate(mod_linear)) });
    }
}

pub fn request(s: *Server, c: *server.Client, o: server.Object, object: u32, opcode: u16, r: *wire.Reader) Server.DispatchError!void {
    switch (o.iface) {
        .dmabuf => switch (opcode) {
            0 => s.remove(c, object),
            1 => {
                const p = try s.gpa.create(Params);
                p.* = .{};
                try s.add(c, try r.uint(), .dmabuf_params, 1, @intFromPtr(p));
            },
            else => s.complain("zwp_linux_dmabuf_v1 request {d}", .{opcode}),
        },
        .dmabuf_params => {
            const p: *Params = @ptrFromInt(o.data);
            switch (opcode) {
                0 => {
                    p.closeAll();
                    s.gpa.destroy(p);
                    s.remove(c, object);
                },
                1 => {
                    const fd = Server.takeFd(c) orelse return error.Malformed;
                    const index = try r.uint();
                    const offset = try r.uint();
                    const stride = try r.uint();
                    const hi = try r.uint();
                    const lo = try r.uint();
                    if (index >= p.planes.len or p.planes[index] != null) {
                        sys.close(fd);
                        s.refuse("a plane given twice or out of range", .{});
                        return;
                    }
                    p.planes[index] = .{ .fd = fd, .offset = offset, .stride = stride, .modifier = (@as(u64, hi) << 32) | lo };
                },
                2 => {
                    const w = try r.int();
                    const h = try r.int();
                    const format = try r.uint();
                    const flags = try r.uint();
                    try make(s, c, p, object, null, w, h, format, flags);
                },
                3 => {
                    const id = try r.uint();
                    const w = try r.int();
                    const h = try r.int();
                    const format = try r.uint();
                    const flags = try r.uint();
                    try make(s, c, p, object, id, w, h, format, flags);
                },
                else => s.complain("zwp_linux_buffer_params_v1 request {d}", .{opcode}),
            }
        },
        else => {},
    }
}

/// Makes the wl_buffer, or says `failed`. `immediate` is the id the
/// client chose (create_immed); null for `create`, where the server
/// chooses it and sends `created`.
fn make(s: *Server, c: *server.Client, p: *Params, params_id: u32, immediate: ?u32, w: i32, h: i32, format: u32, flags: u32) Server.DispatchError!void {
    var reason: ?[]const u8 = null;
    var map: ?sys.Mapping = null;
    var size: usize = 0;
    if (p.used) reason = "a params object used twice";
    if (reason == null) {
        if (p.planes[0]) |first| size = sys.fileSize(first.fd) catch 0;
        reason = check(p, w, h, format, flags, size);
    }
    if (reason == null) {
        map = sys.mapShared(p.planes[0].?.fd, size, false) catch blk: {
            reason = "the dma-buf can't be mapped (its driver does not allow it)";
            break :blk null;
        };
    }
    p.used = true;
    if (reason) |why| {
        s.refuse("{s}", .{why});
        s.note("client {d}: dmabuf {d}x{d} refused: {s}", .{ c.num, w, h, why });
        s.send(c, params_id, 1, .{});
        // create_immed: the id exists from now on, as a buffer with nothing in it
        if (immediate) |id| try addBuffer(s, c, id, -1, null, 0, 0, 0, 0, 0);
        return;
    }
    const first = p.planes[0].?;
    p.planes[0] = null; // the pool owns the descriptor now
    const id = immediate orelse c.serverId();
    try addBuffer(s, c, id, first.fd, map, first.offset, first.stride, w, h, shmFormat(format));
    s.note("client {d}: dmabuf {d}x{d} format {x:0>8} taken", .{ c.num, w, h, format });
    if (immediate == null) s.send(c, params_id, 0, .{id});
}

fn addBuffer(s: *Server, c: *server.Client, id: u32, fd: sys.fd_t, map: ?sys.Mapping, offset: u32, stride: u32, w: i32, h: i32, format: u32) Server.DispatchError!void {
    const pool = try s.gpa.create(server.Pool);
    pool.* = .{ .fd = fd, .map = map, .dmabuf = true };
    const b = try s.gpa.create(server.Buffer);
    b.* = .{ .id = id, .pool = pool, .offset = @intCast(@min(offset, std.math.maxInt(i32))), .w = w, .h = h, .stride = @intCast(@min(stride, std.math.maxInt(i32))), .format = format };
    try s.add(c, id, .buffer, 1, @intFromPtr(b));
}

const testing = std.testing;

fn plane(offset: u32, stride: u32, modifier: u64) Plane {
    return .{ .fd = -1, .offset = offset, .stride = stride, .modifier = modifier };
}

test "a dma-buf is taken when it is one LINEAR plane of an offered format that fits" {
    var p: Params = .{};
    try testing.expectEqualStrings("no plane was added", check(&p, 10, 10, fourcc.xrgb8888, 0, 400).?);
    p.planes[0] = plane(0, 40, mod_linear);
    try testing.expectEqual(@as(?[]const u8, null), check(&p, 10, 10, fourcc.xrgb8888, 0, 400));
    try testing.expectEqual(@as(?[]const u8, null), check(&p, 10, 10, fourcc.abgr8888, 0, 400));
    try testing.expectEqualStrings("the rows do not fit in the dma-buf", check(&p, 10, 11, fourcc.xrgb8888, 0, 400).?);
    try testing.expectEqualStrings("a format that was not offered", check(&p, 10, 10, 0x3231564e, 0, 400).?); // NV12
    try testing.expectEqualStrings("flags (y-invert, interlaced, bottom first) are not read", check(&p, 10, 10, fourcc.xrgb8888, 1, 400).?);
    p.planes[0] = plane(0, 40, 0x0100000000000001); // Intel X-tiled
    try testing.expect(std.mem.startsWith(u8, check(&p, 10, 10, fourcc.xrgb8888, 0, 400).?, "a modifier other than LINEAR"));
    p.planes[0] = plane(0, 36, mod_linear);
    try testing.expectEqualStrings("rows shorter than the width", check(&p, 10, 10, fourcc.xrgb8888, 0, 400).?);
    p.planes[0] = plane(0, 40, mod_linear);
    p.planes[1] = plane(400, 40, mod_linear);
    try testing.expect(std.mem.startsWith(u8, check(&p, 10, 10, fourcc.xrgb8888, 0, 800).?, "more than one plane"));
}

test "the two formats wl_shm has get wl_shm's numbers" {
    try testing.expectEqual(@as(u32, 0), shmFormat(fourcc.argb8888));
    try testing.expectEqual(@as(u32, 1), shmFormat(fourcc.xrgb8888));
    try testing.expectEqual(fourcc.abgr8888, shmFormat(fourcc.abgr8888));
}
