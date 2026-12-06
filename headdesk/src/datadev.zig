//! The clipboard, the primary selection, and drag and drop:
//! wl_data_device_manager (version 3) and
//! zwp_primary_selection_device_manager_v1. headdesk passes the apps' pipes
//! between them, and can itself hold the clipboard (`copy`) and read it
//! (`paste`).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const wire = @import("wire.zig");
const server = @import("server.zig");
const Server = server.Server;
const Client = server.Client;
const Surface = server.Surface;

pub const Which = enum(u1) { clipboard, primary };

/// Drag actions.
pub const copy_action: u32 = 1;
pub const move_action: u32 = 2;
pub const ask_action: u32 = 4;

/// An app's wl_data_source or primary selection source.
pub const Source = struct {
    client: *Client,
    id: u32,
    which: Which,
    version: u32,
    mimes: std.ArrayList([]u8) = .empty,
    /// What a drag of it may do (version 3).
    actions: u32 = 0,
};

/// What an app was offered: a selection (as it was when offered), or the
/// drag over it.
pub const Offer = struct {
    client: *Client,
    id: u32,
    which: Which,
    version: u32,
    dnd: bool,
    /// The selection it was made from (its number).
    gen: u64 = 0,
    /// What the app said it can do with a drop, and likes best.
    actions: u32 = 0,
    preferred: u32 = 0,
};

const Selection = struct {
    /// Counts every change: an offer of an older one is stale.
    gen: u64 = 0,
    source: ?*Source = null,
    /// headdesk's own (`copy`): the bytes and the types they are offered as.
    text: ?[]u8 = null,
    mimes: std.ArrayList([]u8) = .empty,
};

const Drag = struct {
    client: *Client,
    source: ?*Source,
    origin_win: u32,
    icon: ?*Surface,
    /// The surface under the pointer, its client's data device, the offer it got.
    focus: ?*Surface = null,
    device: u32 = 0,
    offer: ?*Offer = null,
    mime: ?[]u8 = null,
    action: u32 = 0,
};

/// A drop whose data has not been read yet.
const Dropped = struct { source: ?*Source, offer: *Offer };

pub const Outcome = struct {
    kind: enum { none, dropped, cancelled } = .none,
    win: u32 = 0,
    mime_buf: [80]u8 = undefined,
    mime_len: usize = 0,
    action: u32 = 0,

    pub fn mime(o: *const Outcome) []const u8 {
        return o.mime_buf[0..o.mime_len];
    }
};

/// Bytes headdesk writes into an app's pipe, a bit at a time.
const Writer = struct { fd: sys.fd_t, data: []u8, pos: usize = 0 };

pub const State = struct {
    sel: [2]Selection = .{ .{}, .{} },
    next_gen: u64 = 1,
    drag: ?Drag = null,
    dropped: ?Dropped = null,
    /// Drags started so far, and how the last one ended.
    started: u32 = 0,
    last: Outcome = .{},
    /// Mouse buttons held down.
    buttons: u32 = 0,
    writers: std.ArrayList(Writer) = .empty,
    /// Descriptors sent in messages not flushed yet: closed after the flush.
    closing: std.ArrayList(sys.fd_t) = .empty,
};

/// The types headdesk's own text is offered as.
const text_mimes = [_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT" };

// ---------------------------------------------------------------------
// Small helpers

fn send(s: *Server, c: *Client, object: u32, opcode: u16, args: anytype) void {
    c.out.msg(s.gpa, object, opcode, args);
}

fn nextSerial(s: *Server) u32 {
    s.serial +%= 1;
    return s.serial;
}

/// An object id from the server's range (the client never frees these
/// with delete_id).
fn newId(c: *Client) u32 {
    const id = c.next_id;
    c.next_id +%= 1;
    return id;
}

fn forget(s: *Server, c: *Client, id: u32) void {
    _ = c.objects.remove(id);
    if (id < 0xff000000) send(s, c, 1, 1, .{id});
}

fn takeFd(c: *Client) ?sys.fd_t {
    if (c.in_fds.items.len == 0) return null;
    return c.in_fds.orderedRemove(0);
}

/// The number of the window a surface belongs to (0: none).
pub fn winOf(surf: *const Surface) u32 {
    var root = surf;
    while (root.parent) |p| root = p;
    return if (root.xdg) |x| x.win else 0;
}

fn sourceOf(c: *Client, id: u32, which: Which) ?*Source {
    if (id == 0) return null;
    const o = c.objects.get(id) orelse return null;
    const ok = if (which == .clipboard) o.iface == .data_source else o.iface == .primary_source;
    if (!ok) return null;
    return @ptrFromInt(o.data);
}

fn surfaceOf(c: *Client, id: u32) ?*Surface {
    if (id == 0) return null;
    const o = c.objects.get(id) orelse return null;
    if (o.iface != .surface) return null;
    return @ptrFromInt(o.data);
}

fn dupMime(s: *Server, mime: []const u8) ![]u8 {
    return s.gpa.dupe(u8, mime[0..@min(mime.len, 255)]);
}

// ---------------------------------------------------------------------
// Requests

pub fn request(s: *Server, c: *Client, object: u32, o: anytype, opcode: u16, r: *wire.Reader) error{ Malformed, OutOfMemory }!void {
    switch (o.iface) {
        .data_device_manager, .primary_manager => {
            const which: Which = if (o.iface == .data_device_manager) .clipboard else .primary;
            switch (opcode) {
                0 => {
                    const id = try r.uint();
                    const src = try s.gpa.create(Source);
                    src.* = .{ .client = c, .id = id, .which = which, .version = o.version };
                    errdefer s.gpa.destroy(src);
                    try c.objects.put(s.gpa, id, .{ .iface = if (which == .clipboard) .data_source else .primary_source, .version = o.version, .data = @intFromPtr(src) });
                },
                1 => {
                    const id = try r.uint();
                    _ = try r.uint(); // the seat: there is one
                    try c.objects.put(s.gpa, id, .{ .iface = if (which == .clipboard) .data_device else .primary_device, .version = o.version, .data = 0 });
                    if (s.keyboard_focus) |f| {
                        if (f.client == c) sendSelection(s, c, which, id);
                    }
                },
                2 => if (which == .primary) forget(s, c, object),
                else => {},
            }
        },
        .data_source, .primary_source => {
            const src: *Source = @ptrFromInt(o.data);
            switch (opcode) {
                0 => {
                    const mime = (try r.string()) orelse return;
                    if (src.mimes.items.len < 64) try src.mimes.append(s.gpa, try dupMime(s, mime));
                },
                1 => {
                    sourceGone(s, src);
                    freeSource(s, src);
                    forget(s, c, object);
                },
                2 => if (o.iface == .data_source) {
                    src.actions = (try r.uint()) & 7;
                },
                else => {},
            }
        },
        .data_device => switch (opcode) {
            0 => {
                const source = sourceOf(c, try r.uint(), .clipboard);
                const origin = surfaceOf(c, try r.uint());
                const icon = surfaceOf(c, try r.uint());
                _ = try r.uint();
                startDrag(s, c, object, source, origin, icon);
            },
            1 => {
                const source = sourceOf(c, try r.uint(), .clipboard);
                _ = try r.uint();
                setSelection(s, .clipboard, source);
            },
            2 => forget(s, c, object),
            else => {},
        },
        .primary_device => switch (opcode) {
            0 => {
                const source = sourceOf(c, try r.uint(), .primary);
                _ = try r.uint();
                setSelection(s, .primary, source);
            },
            1 => forget(s, c, object),
            else => {},
        },
        .data_offer, .primary_offer => {
            const offer: *Offer = @ptrFromInt(o.data);
            const destroy_op: u16 = if (o.iface == .data_offer) 2 else 1;
            const receive_op: u16 = if (o.iface == .data_offer) 1 else 0;
            if (opcode == destroy_op) {
                offerGone(s, offer);
                s.gpa.destroy(offer);
                forget(s, c, object);
            } else if (opcode == receive_op) {
                const mime = (try r.string()) orelse "";
                const fd = takeFd(c) orelse return error.Malformed;
                receive(s, offer, mime, fd);
            } else if (o.iface == .data_offer) switch (opcode) {
                0 => {
                    _ = try r.uint();
                    accept(s, offer, try r.string());
                },
                3 => finish(s, offer),
                4 => {
                    offer.actions = (try r.uint()) & 7;
                    offer.preferred = (try r.uint()) & 7;
                    negotiate(s, offer);
                },
                else => {},
            };
        },
        else => {},
    }
}

fn freeSource(s: *Server, src: *Source) void {
    for (src.mimes.items) |m| s.gpa.free(m);
    src.mimes.deinit(s.gpa);
    s.gpa.destroy(src);
}

/// An app's source is gone: the selection it held is empty now, and a
/// drag of it ends.
fn sourceGone(s: *Server, src: *Source) void {
    const sel = &s.dd.sel[@intFromEnum(src.which)];
    if (sel.source == src) {
        sel.source = null;
        sel.gen = s.dd.next_gen;
        s.dd.next_gen += 1;
        if (s.keyboard_focus) |f| sendSelection(s, f.client, src.which, null);
    }
    if (s.dd.drag) |*d| {
        if (d.source == src) {
            d.source = null;
            endDrag(s, false);
        }
    }
    if (s.dd.dropped) |*d| {
        if (d.source == src) d.source = null;
    }
}

fn offerGone(s: *Server, offer: *Offer) void {
    if (s.dd.drag) |*d| {
        if (d.offer == offer) d.offer = null;
    }
    if (s.dd.dropped) |d| {
        if (d.offer == offer) {
            // a target of version 1 or 2 never says finish: this is the end
            if (offer.version < 3) {
                if (d.source) |src| {
                    if (src.version >= 3) send(s, src.client, src.id, 4, .{});
                }
            }
            s.dd.dropped = null;
        }
    }
}

/// An app went away: its sources and offers with it.
pub fn clientGone(s: *Server, c: *Client) void {
    if (s.dd.drag) |d| {
        if (d.client == c) endDrag(s, false);
    }
    if (s.dd.drag) |*d| {
        if (d.focus) |f| {
            if (f.client == c) {
                d.focus = null;
                d.offer = null;
            }
        }
    }
    var it = c.objects.iterator();
    while (it.next()) |e| switch (e.value_ptr.iface) {
        .data_source, .primary_source => {
            const src: *Source = @ptrFromInt(e.value_ptr.data);
            sourceGone(s, src);
            freeSource(s, src);
        },
        .data_offer, .primary_offer => {
            const offer: *Offer = @ptrFromInt(e.value_ptr.data);
            offerGone(s, offer);
            s.gpa.destroy(offer);
        },
        else => {},
    };
}

/// A surface went away: a drag no longer points at it.
pub fn surfaceGone(s: *Server, surf: *Surface) void {
    if (s.dd.drag) |*d| {
        if (d.icon == surf) d.icon = null;
        if (d.focus == surf) {
            d.focus = null;
            d.offer = null;
        }
    }
}

// ---------------------------------------------------------------------
// Selections

/// Tells app `c` what the selection is, on each of its devices (or on
/// device `only`): a fresh offer, or none.
fn sendSelection(s: *Server, c: *Client, which: Which, only: ?u32) void {
    const sel = &s.dd.sel[@intFromEnum(which)];
    const mimes: []const []u8 = if (sel.source) |src| src.mimes.items else if (sel.text != null) sel.mimes.items else &.{};
    const empty = sel.source == null and sel.text == null;
    const selection_op: u16 = if (which == .clipboard) 5 else 1;
    // ids first: the object table must not change while it is walked
    var devices: [8]struct { id: u32, version: u32 } = undefined;
    var n: usize = 0;
    var it = c.objects.iterator();
    while (it.next()) |e| {
        const is_device = if (which == .clipboard) e.value_ptr.iface == .data_device else e.value_ptr.iface == .primary_device;
        if (!is_device) continue;
        if (only) |o| {
            if (e.key_ptr.* != o) continue;
        }
        if (n == devices.len) break;
        devices[n] = .{ .id = e.key_ptr.*, .version = e.value_ptr.version };
        n += 1;
    }
    for (devices[0..n]) |dev| {
        if (empty) {
            send(s, c, dev.id, selection_op, .{@as(u32, 0)});
            continue;
        }
        const offer = s.gpa.create(Offer) catch continue;
        offer.* = .{ .client = c, .id = newId(c), .which = which, .version = dev.version, .dnd = false, .gen = sel.gen };
        c.objects.put(s.gpa, offer.id, .{ .iface = if (which == .clipboard) .data_offer else .primary_offer, .version = dev.version, .data = @intFromPtr(offer) }) catch {
            s.gpa.destroy(offer);
            continue;
        };
        send(s, c, dev.id, 0, .{offer.id});
        for (mimes) |m| send(s, c, offer.id, 0, .{@as([]const u8, m)});
        send(s, c, dev.id, selection_op, .{offer.id});
    }
}

/// The app with the keyboard is now `c`: it learns the selections.
pub fn focus(s: *Server, c: *Client) void {
    sendSelection(s, c, .clipboard, null);
    sendSelection(s, c, .primary, null);
}

fn clearSelection(s: *Server, which: Which, keep: ?*Source) void {
    const sel = &s.dd.sel[@intFromEnum(which)];
    if (sel.source) |old| {
        if (old != keep) send(s, old.client, old.id, if (which == .clipboard) 2 else 1, .{});
    }
    sel.source = null;
    if (sel.text) |t| s.gpa.free(t);
    sel.text = null;
    for (sel.mimes.items) |m| s.gpa.free(m);
    sel.mimes.clearRetainingCapacity();
}

fn setSelection(s: *Server, which: Which, src: ?*Source) void {
    clearSelection(s, which, src);
    const sel = &s.dd.sel[@intFromEnum(which)];
    sel.source = src;
    sel.gen = s.dd.next_gen;
    s.dd.next_gen += 1;
    if (src) |x| {
        s.note("{s} set by client {d}: {d} types", .{ @tagName(which), x.client.num, x.mimes.items.len });
    } else s.note("{s} emptied", .{@tagName(which)});
    if (s.keyboard_focus) |f| sendSelection(s, f.client, which, null);
}

/// headdesk holds the selection itself: `text`, offered as `mime` or as
/// the text types.
pub fn copy(s: *Server, which: Which, text: []const u8, mime: ?[]const u8) !void {
    const owned = try s.gpa.dupe(u8, text);
    errdefer s.gpa.free(owned);
    var mimes: std.ArrayList([]u8) = .empty;
    errdefer {
        for (mimes.items) |m| s.gpa.free(m);
        mimes.deinit(s.gpa);
    }
    if (mime) |m| {
        try mimes.append(s.gpa, try dupMime(s, m));
    } else for (text_mimes) |m| try mimes.append(s.gpa, try dupMime(s, m));
    clearSelection(s, which, null);
    const sel = &s.dd.sel[@intFromEnum(which)];
    sel.mimes.deinit(s.gpa);
    sel.mimes = mimes;
    sel.text = owned;
    sel.gen = s.dd.next_gen;
    s.dd.next_gen += 1;
    s.note("copy {d} bytes to the {s}", .{ text.len, @tagName(which) });
    if (s.keyboard_focus) |f| sendSelection(s, f.client, which, null);
}

/// The types the selection is offered as.
pub fn types(s: *Server, which: Which) []const []u8 {
    const sel = &s.dd.sel[@intFromEnum(which)];
    if (sel.source) |src| return src.mimes.items;
    if (sel.text != null) return sel.mimes.items;
    return &.{};
}

pub const Paste = union(enum) {
    empty,
    no_such_type,
    /// headdesk's own text.
    text: []const u8,
    /// A pipe the app writes the selection into; read it to the end.
    pipe: sys.fd_t,
};

/// Starts reading the selection: as `mime`, or the best text type offered.
pub fn paste(s: *Server, which: Which, mime: ?[]const u8) !Paste {
    const sel = &s.dd.sel[@intFromEnum(which)];
    const offered = types(s, which);
    if (offered.len == 0) return .empty;
    const chosen: []const u8 = if (mime) |m| blk: {
        for (offered) |o| {
            if (std.mem.eql(u8, o, m)) break :blk o;
        }
        return .no_such_type;
    } else blk: {
        const order = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT" };
        for (order) |want| {
            for (offered) |o| {
                if (std.mem.eql(u8, o, want)) break :blk o;
            }
        }
        break :blk offered[0];
    };
    if (sel.text) |t| return .{ .text = t };
    const src = sel.source.?;
    const fds = try sys.pipe();
    setNonblocking(fds[0]);
    send(s, src.client, src.id, if (which == .clipboard) 1 else 0, .{ @as([]const u8, chosen), wire.Fd{ .fd = fds[1] } });
    s.dd.closing.append(s.gpa, fds[1]) catch sys.close(fds[1]);
    s.note("paste from client {d} as {s}", .{ src.client.num, chosen });
    return .{ .pipe = fds[0] };
}

fn setNonblocking(fd: sys.fd_t) void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    _ = linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
}

/// An app asks for the data of `offer` into `fd`.
fn receive(s: *Server, offer: *Offer, mime: []const u8, fd: sys.fd_t) void {
    if (offer.dnd) {
        const d = s.dd.dropped orelse {
            // asked while the drag is still over it: allowed, from the source
            if (s.dd.drag) |dr| {
                if (dr.offer == offer) {
                    if (dr.source) |src| return forwardSend(s, src, mime, fd);
                }
            }
            return sys.close(fd);
        };
        if (d.offer != offer) return sys.close(fd);
        const src = d.source orelse return sys.close(fd);
        return forwardSend(s, src, mime, fd);
    }
    const sel = &s.dd.sel[@intFromEnum(offer.which)];
    if (sel.gen != offer.gen) return sys.close(fd);
    if (sel.source) |src| return forwardSend(s, src, mime, fd);
    const text = sel.text orelse return sys.close(fd);
    for (sel.mimes.items) |m| {
        if (!std.mem.eql(u8, m, mime)) continue;
        const data = s.gpa.dupe(u8, text) catch return sys.close(fd);
        setNonblocking(fd);
        s.dd.writers.append(s.gpa, .{ .fd = fd, .data = data }) catch {
            s.gpa.free(data);
            sys.close(fd);
        };
        return;
    }
    sys.close(fd);
}

fn forwardSend(s: *Server, src: *Source, mime: []const u8, fd: sys.fd_t) void {
    send(s, src.client, src.id, if (src.which == .clipboard) 1 else 0, .{ mime, wire.Fd{ .fd = fd } });
    s.dd.closing.append(s.gpa, fd) catch sys.close(fd);
}

/// Writes what headdesk owes apps' pipes, as far as they take it.
pub fn pump(s: *Server) void {
    var i: usize = 0;
    while (i < s.dd.writers.items.len) {
        const w = &s.dd.writers.items[i];
        var done = false;
        while (w.pos < w.data.len) {
            const n = sys.write(w.fd, w.data[w.pos..]) catch |err| {
                if (err != error.WouldBlock) done = true;
                break;
            };
            w.pos += n;
        }
        if (w.pos >= w.data.len) done = true;
        if (done) {
            sys.close(w.fd);
            s.gpa.free(w.data);
            _ = s.dd.writers.swapRemove(i);
        } else i += 1;
    }
}

/// After a flush: the descriptors that went out are ours to close.
pub fn flushed(s: *Server) void {
    for (s.dd.closing.items) |fd| sys.close(fd);
    s.dd.closing.clearRetainingCapacity();
}

// ---------------------------------------------------------------------
// Drag and drop

fn startDrag(s: *Server, c: *Client, device: u32, source: ?*Source, origin: ?*Surface, icon: ?*Surface) void {
    _ = device;
    // only while a button is held in that app
    const pf = s.pointer_focus;
    if (s.dd.buttons == 0 or s.dd.drag != null or pf == null or pf.?.client != c) {
        if (source) |src| send(s, c, src.id, 2, .{});
        return;
    }
    if (icon) |i| {
        if (i.role == .none) i.role = .cursor;
    }
    s.dd.drag = .{ .client = c, .source = source, .origin_win = if (origin) |o| winOf(o) else 0, .icon = icon };
    s.dd.started += 1;
    s.dd.last = .{};
    s.note("drag starts in window {d}: {d} types", .{ s.dd.drag.?.origin_win, if (source) |src| src.mimes.items.len else 0 });
    // the pointer leaves the app; the drag has it now
    const old = pf.?;
    eachPointer(s, old.client, 1, .{ nextSerial(s), old.id });
    s.pointer_focus = null;
    dragTo(s, s.pointer_x, s.pointer_y, false);
}

fn eachPointer(s: *Server, c: *Client, opcode: u16, args: anytype) void {
    var it = c.objects.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.iface != .pointer) continue;
        send(s, c, e.key_ptr.*, opcode, args);
        if (e.value_ptr.version >= 5) send(s, c, e.key_ptr.*, 5, .{});
    }
}

/// The first data device of `c`, and its version.
fn deviceOf(c: *Client) ?struct { id: u32, version: u32 } {
    var it = c.objects.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.iface == .data_device) return .{ .id = e.key_ptr.*, .version = e.value_ptr.version };
    }
    return null;
}

/// The pointer moved during a drag: enter, leave or motion for the
/// surface under it.
pub fn dragTo(s: *Server, x: f64, y: f64, moved: bool) void {
    const d = &(s.dd.drag orelse return);
    const hit = s.pick(x, y);
    var target: ?*Surface = if (hit) |h| h.surface else null;
    // a drag without a source stays in its app
    if (target) |t| {
        if (d.source == null and t.client != d.client) target = null;
        if (deviceOf(t.client) == null) target = null;
    }
    if (target != d.focus) {
        leaveFocus(s);
        if (target) |t| enter(s, t, hit.?.x, hit.?.y);
    } else if (moved) {
        if (d.focus) |f| send(s, f.client, d.device, 3, .{ s.clockMs(), wire.Fixed.from(hit.?.x), wire.Fixed.from(hit.?.y) });
    }
}

fn leaveFocus(s: *Server) void {
    const d = &(s.dd.drag orelse return);
    const f = d.focus orelse return;
    send(s, f.client, d.device, 2, .{});
    if (d.source) |src| {
        if (d.mime != null) send(s, src.client, src.id, 0, .{@as(?[]const u8, null)});
    }
    d.focus = null;
    d.offer = null;
    d.device = 0;
    d.action = 0;
    if (d.mime) |m| s.gpa.free(m);
    d.mime = null;
}

fn enter(s: *Server, t: *Surface, x: f64, y: f64) void {
    const d = &s.dd.drag.?;
    const c = t.client;
    const dev = deviceOf(c).?;
    d.focus = t;
    d.device = dev.id;
    var offer_id: u32 = 0;
    if (d.source) |src| {
        const offer = s.gpa.create(Offer) catch return;
        offer.* = .{ .client = c, .id = newId(c), .which = .clipboard, .version = dev.version, .dnd = true };
        c.objects.put(s.gpa, offer.id, .{ .iface = .data_offer, .version = dev.version, .data = @intFromPtr(offer) }) catch {
            s.gpa.destroy(offer);
            return;
        };
        send(s, c, dev.id, 0, .{offer.id});
        for (src.mimes.items) |m| send(s, c, offer.id, 0, .{@as([]const u8, m)});
        if (dev.version >= 3) send(s, c, offer.id, 1, .{src.actions});
        d.offer = offer;
        offer_id = offer.id;
    }
    send(s, c, dev.id, 1, .{ nextSerial(s), t.id, wire.Fixed.from(x), wire.Fixed.from(y), offer_id });
    s.note("drag over window {d}", .{winOf(t)});
}

fn accept(s: *Server, offer: *Offer, mime: ?[]const u8) void {
    const d = &(s.dd.drag orelse return);
    if (d.offer != offer) return;
    if (d.mime) |m| s.gpa.free(m);
    d.mime = if (mime) |m| (dupMime(s, m) catch null) else null;
    if (d.source) |src| send(s, src.client, src.id, 0, .{@as(?[]const u8, if (d.mime) |m| m else null)});
}

/// The action a drop will have: the target's preferred one if the source
/// allows it, else the first both allow (copy, move, ask).
pub fn choose(source_actions: u32, target_actions: u32, preferred: u32) u32 {
    const both = source_actions & target_actions;
    if (preferred & both != 0 and @popCount(preferred) == 1) return preferred;
    for ([_]u32{ copy_action, move_action, ask_action }) |a| {
        if (both & a != 0) return a;
    }
    return 0;
}

fn negotiate(s: *Server, offer: *Offer) void {
    const d = &(s.dd.drag orelse return);
    if (d.offer != offer) return;
    const src = d.source orelse return;
    const chosen = choose(src.actions, offer.actions, offer.preferred);
    if (chosen == d.action) return;
    d.action = chosen;
    if (offer.version >= 3) send(s, offer.client, offer.id, 2, .{chosen});
    if (src.version >= 3) send(s, src.client, src.id, 5, .{chosen});
}

fn finish(s: *Server, offer: *Offer) void {
    const d = s.dd.dropped orelse return;
    if (d.offer != offer) return;
    if (d.source) |src| {
        if (src.version >= 3) send(s, src.client, src.id, 4, .{});
    }
    s.dd.dropped = null;
    s.note("drop finished", .{});
}

/// A mouse button went down or up. True when it ended a drag: the server
/// then sends the button to no one and looks again at what is under the
/// pointer.
pub fn button(s: *Server, pressed: bool) bool {
    if (pressed) {
        s.dd.buttons += 1;
        return false;
    }
    if (s.dd.buttons > 0) s.dd.buttons -= 1;
    if (s.dd.drag == null or s.dd.buttons > 0) return false;
    endDrag(s, true);
    return true;
}

/// Ends the drag: a drop if `drop` and the target took it, else a cancel.
fn endDrag(s: *Server, drop: bool) void {
    const d = &(s.dd.drag orelse return);
    var out: Outcome = .{ .kind = .cancelled };
    const src_v3 = if (d.source) |src| src.version >= 3 else false;
    const offer_v3 = if (d.offer) |o| o.version >= 3 else false;
    const taken = if (d.focus == null)
        false
    else if (d.source == null)
        true
    else
        d.mime != null and d.offer != null and (d.action != 0 or !src_v3 or !offer_v3);
    if (drop and taken) {
        const f = d.focus.?;
        send(s, f.client, d.device, 4, .{});
        out = .{ .kind = .dropped, .win = winOf(f), .action = d.action };
        if (d.mime) |m| {
            const n = @min(m.len, out.mime_buf.len);
            @memcpy(out.mime_buf[0..n], m[0..n]);
            out.mime_len = n;
        }
        if (d.source) |src| {
            if (src_v3) send(s, src.client, src.id, 3, .{});
        }
        if (d.offer) |o| s.dd.dropped = .{ .source = d.source, .offer = o };
        s.note("drop on window {d}: {s} action {d}", .{ out.win, out.mime(), out.action });
        d.focus = null;
    } else {
        if (d.focus) |f| send(s, f.client, d.device, 2, .{});
        d.focus = null;
        if (d.source) |src| send(s, src.client, src.id, 2, .{});
        s.note("drag cancelled", .{});
    }
    if (d.mime) |m| s.gpa.free(m);
    s.dd.drag = null;
    s.dd.last = out;
}

const testing = std.testing;

test "a drop's action: the target's choice if the source allows it, else the first both allow" {
    try testing.expectEqual(move_action, choose(copy_action | move_action, copy_action | move_action, move_action));
    try testing.expectEqual(copy_action, choose(copy_action | move_action, copy_action | move_action, ask_action));
    try testing.expectEqual(move_action, choose(move_action, copy_action | move_action, copy_action));
    try testing.expectEqual(@as(u32, 0), choose(copy_action, move_action, move_action));
    try testing.expectEqual(ask_action, choose(ask_action | move_action, ask_action, 0));
}
