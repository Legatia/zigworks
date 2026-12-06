//! What the Linux screen backends share: a picture to fill and a window entry.
const std = @import("std");

const alloc = std.heap.c_allocator;

/// A picture the backends fill: BGRA, w*4 bytes per row.
pub const Pic = struct {
    px: []u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    /// Pixels per point (Wayland output scale; 1 elsewhere).
    scale: f32 = 1,

    /// Makes room for w x h; the contents are undefined.
    pub fn size(p: *Pic, w: u32, h: u32) error{OutOfMemory}![]u8 {
        const n = @as(usize, w) * h * 4;
        if (p.px.len != n) {
            if (p.px.len > 0) alloc.free(p.px);
            p.px = &.{};
            p.px = try alloc.alloc(u8, n);
        }
        p.w = w;
        p.h = h;
        return p.px;
    }

    pub fn deinit(p: *Pic) void {
        if (p.px.len > 0) alloc.free(p.px);
        p.* = .{};
    }
};

pub const Window = struct { id: u32, app: []u8, title: []u8, x: i32, y: i32, w: u32, h: u32 };

pub fn freeWindows(a: std.mem.Allocator, ws: []Window) void {
    for (ws) |w| {
        a.free(w.app);
        a.free(w.title);
    }
    a.free(ws);
}
