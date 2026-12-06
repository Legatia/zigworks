//! The X window manager: headdesk's own connection to Xwayland (its `-wm`
//! socket). It decides where X apps' top-level windows go, gives each
//! mapped X window a headdesk window once Xwayland has said which Wayland
//! surface shows it, and passes focus, raising and closing back to X.
//!
//! It never waits for X: requests go out at once, and each reply is matched
//! to what asked for it by its sequence number. Xwayland itself waits on the
//! Wayland side at times, and a desktop that waited on Xwayland then would
//! hang.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sys = @import("sys.zig");
const x11 = @import("x11.zig");
const server = @import("server.zig");
const Server = server.Server;

/// The atoms the window manager asks X for by name.
pub const Atom = enum {
    WM_PROTOCOLS,
    WM_DELETE_WINDOW,
    WM_TAKE_FOCUS,
    WM_STATE,
    WL_SURFACE_ID,
    WL_SURFACE_SERIAL,
    UTF8_STRING,
    _NET_WM_NAME,
    _NET_SUPPORTED,
    _NET_SUPPORTING_WM_CHECK,
    _NET_ACTIVE_WINDOW,
    _NET_WM_WINDOW_TYPE,
    _NET_WM_WINDOW_TYPE_DIALOG,
    _NET_WM_STATE,
    _NET_WM_STATE_MAXIMIZED_VERT,
    _NET_WM_STATE_MAXIMIZED_HORZ,
};

/// The properties of a window that are read.
const Prop = enum { name, net_name, class, transient, protocols, hints, normal_hints, window_type };

const Want = union(enum) {
    atom: Atom,
    prop: struct { win: u32, which: Prop },
    /// The properties asked for before it are in: place and map the window.
    map: u32,
    /// X has done what was asked before it: Xwayland's input may go.
    barrier,
    /// Whether X has Composite, and its opcode.
    composite,
    /// Everything at the start is done: apps may come.
    ready,
};

const Pending = struct { seq: u32, want: Want };

/// What the window manager knows of one top-level X window.
pub const XWin = struct {
    id: u32,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 1,
    h: i32 = 1,
    border: i32 = 0,
    /// Menus, tooltips: placed by the app, never asked about.
    override: bool = false,
    /// Viewable in X (MapNotify seen, no UnmapNotify since).
    mapped: bool = false,
    /// Placed by the window manager since its last MapRequest.
    placed: bool = false,
    fill: bool = false,

    wm_name: []u8 = &.{},
    net_name: []u8 = &.{},
    class: []u8 = &.{},
    transient_for: u32 = 0,
    delete_window: bool = false,
    take_focus: bool = false,
    input: bool = true,
    dialog: bool = false,
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,

    /// Which Wayland surface shows it: Xwayland's serial, or the surface's
    /// object id from an Xwayland without xwayland_shell_v1.
    serial: u64 = 0,
    surface_id: u32 = 0,
    /// Its headdesk window, once there is one.
    xdg: ?*server.Xdg = null,

    pub fn title(w: *const XWin) []const u8 {
        return if (w.net_name.len > 0) w.net_name else w.wm_name;
    }

    fn free(w: *XWin, gpa: Allocator) void {
        gpa.free(w.wm_name);
        gpa.free(w.net_name);
        gpa.free(w.class);
    }
};

pub const Place = struct { x: i32, y: i32, w: i32, h: i32, fill: bool };

/// Where a managed window goes on a `dw` x `dh` desktop, as Wayland
/// windows do: a main window fills the desktop (within its maximum size);
/// a dialog, a window for another, or one of fixed size keeps its size
/// and is centred.
pub fn placement(dw: i32, dh: i32, w: *const XWin) Place {
    const fixed = w.min_w > 0 and w.min_w == w.max_w and w.min_h > 0 and w.min_h == w.max_h;
    const fill = w.transient_for == 0 and !w.dialog and !fixed;
    var pw: i32 = undefined;
    var ph: i32 = undefined;
    if (fill) {
        pw = if (w.max_w > 0) @min(dw, w.max_w) else dw;
        ph = if (w.max_h > 0) @min(dh, w.max_h) else dh;
    } else {
        pw = std.math.clamp(w.w, 1, dw);
        ph = std.math.clamp(w.h, 1, dh);
    }
    return .{ .x = @divTrunc(dw - pw, 2), .y = @divTrunc(dh - ph, 2), .w = pw, .h = ph, .fill = fill };
}

/// How long Xwayland's input waits for X to have raised or focused a
/// window, at most.
const barrier_timeout_ms = 500;

pub const Xwm = struct {
    gpa: Allocator,
    srv: *Server,
    fd: sys.fd_t,
    cookie: [16]u8,
    out: x11.Out = .{},
    /// Bytes of `out` already written.
    sent: usize = 0,
    in: std.ArrayList(u8) = .empty,
    setup: ?x11.Setup = null,
    dead: bool = false,
    atoms: [@typeInfo(Atom).@"enum".field_names.len]u32 = @splat(0),
    atoms_left: usize = @typeInfo(Atom).@"enum".field_names.len,
    pending: std.ArrayList(Pending) = .empty,
    wins: std.AutoHashMapUnmanaged(u32, *XWin) = .empty,
    check_win: u32 = 0,
    next_id: u32 = 1,
    /// Set up (root taken over, windows redirected): apps may connect.
    ready: bool = false,
    focused: u32 = 0,
    /// The newest barrier asked for, while Xwayland's input waits for it.
    barrier: ?u32 = null,
    barrier_ms: u64 = 0,

    pub fn init(gpa: Allocator, srv: *Server, fd: sys.fd_t, cookie: [16]u8) Xwm {
        var w: Xwm = .{ .gpa = gpa, .srv = srv, .fd = fd, .cookie = cookie };
        var buf: [64]u8 = undefined;
        w.out.bytes.appendSlice(gpa, x11.setupRequest(&buf, cookie)) catch {
            w.dead = true;
        };
        return w;
    }

    pub fn deinit(w: *Xwm) void {
        w.release();
        var it = w.wins.valueIterator();
        while (it.next()) |xw| {
            if (xw.*.xdg) |x| w.srv.dropX11Window(x);
            xw.*.free(w.gpa);
            w.gpa.destroy(xw.*);
        }
        w.wins.deinit(w.gpa);
        w.pending.deinit(w.gpa);
        w.in.deinit(w.gpa);
        w.out.deinit(w.gpa);
        sys.close(w.fd);
    }

    pub fn hooks(w: *Xwm) server.WmHooks {
        return .{ .ctx = w, .focus = hookFocus, .raise = hookRaise, .close = hookClose, .gone = hookGone };
    }

    fn atom(w: *const Xwm, a: Atom) u32 {
        return w.atoms[@backingInt(a)];
    }

    /// X windows that have a headdesk window.
    pub fn windowCount(w: *const Xwm) usize {
        var n: usize = 0;
        var it = w.wins.valueIterator();
        while (it.next()) |xw| n += @intFromBool(xw.*.xdg != null);
        return n;
    }

    // -----------------------------------------------------------------
    // The connection

    pub fn wantsWrite(w: *const Xwm) bool {
        return !w.dead and w.out.bytes.items.len > w.sent;
    }

    /// Writes what it can of what is waiting, without blocking.
    pub fn flush(w: *Xwm) void {
        if (w.dead) return;
        if (w.out.failed) return w.die("out of memory");
        while (w.sent < w.out.bytes.items.len) {
            const n = sys.write(w.fd, w.out.bytes.items[w.sent..]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return w.die("the connection to Xwayland broke"),
            };
            w.sent += n;
        }
        w.out.bytes.clearRetainingCapacity();
        w.sent = 0;
    }

    pub fn die(w: *Xwm, why: []const u8) void {
        if (w.dead) return;
        w.dead = true;
        w.srv.note("x11 window manager stops: {s}", .{why});
        w.release();
        var it = w.wins.valueIterator();
        while (it.next()) |xw| {
            if (xw.*.xdg) |x| w.srv.dropX11Window(x);
            xw.*.xdg = null;
        }
    }

    /// Reads what Xwayland sent and acts on every whole message.
    pub fn read(w: *Xwm) void {
        if (w.dead) return;
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = sys.read(w.fd, &chunk) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return w.die("the connection to Xwayland broke"),
            };
            if (n == 0) return w.die("Xwayland closed the connection");
            w.in.appendSlice(w.gpa, chunk[0..n]) catch return w.die("out of memory");
            if (n < chunk.len) break;
        }
        var pos: usize = 0;
        if (w.setup == null) {
            const len = x11.setupLength(w.in.items) orelse return;
            if (w.in.items.len < len) return;
            const s = x11.parseSetup(w.in.items[0..len]) catch return w.die("X refused the window manager's connection");
            pos = len;
            w.setup = s;
            w.begin();
        }
        while (x11.messageLength(w.in.items[pos..])) |len| {
            w.message(w.in.items[pos .. pos + len]);
            pos += len;
            if (w.dead) return;
        }
        std.mem.copyForwards(u8, w.in.items[0 .. w.in.items.len - pos], w.in.items[pos..]);
        w.in.shrinkRetainingCapacity(w.in.items.len - pos);
    }

    fn ask(w: *Xwm, seq: u32, want: Want) void {
        w.pending.append(w.gpa, .{ .seq = seq, .want = want }) catch w.die("out of memory");
    }

    /// Connected: learn the atoms, take over the root's children, and put
    /// up the window that says a window manager runs.
    fn begin(w: *Xwm) void {
        const s = w.setup.?;
        for (std.enums.values(Atom)) |a| w.ask(w.out.internAtom(w.gpa, @tagName(a)), .{ .atom = a });
        w.ask(w.out.queryExtension(w.gpa, "Composite"), .composite);
        _ = w.out.changeWindowAttributes(w.gpa, s.root, x11.cw.event_mask, &.{x11.mask.substructure_redirect | x11.mask.substructure_notify | x11.mask.property_change});
        w.check_win = w.newId();
        _ = w.out.createWindow(w.gpa, .{ .id = w.check_win, .parent = s.root, .x = -100, .y = -100, .class = x11.input_only });
        w.srv.note("x11 window manager connected: screen {d}x{d}", .{ s.width, s.height });
    }

    fn newId(w: *Xwm) u32 {
        const s = w.setup.?;
        defer w.next_id += 1;
        return s.id_base | (w.next_id & s.id_mask);
    }

    /// All atoms are known: say what is supported.
    fn atomsKnown(w: *Xwm) void {
        const root = w.setup.?.root;
        const check = [_]u32{w.check_win};
        _ = w.out.changePropertyWords(w.gpa, root, w.atom(._NET_SUPPORTING_WM_CHECK), x11.atom.WINDOW, &check);
        _ = w.out.changePropertyWords(w.gpa, w.check_win, w.atom(._NET_SUPPORTING_WM_CHECK), x11.atom.WINDOW, &check);
        _ = w.out.changeProperty(w.gpa, w.check_win, w.atom(._NET_WM_NAME), w.atom(.UTF8_STRING), 8, "headdesk");
        const supported = [_]u32{ w.atom(._NET_SUPPORTING_WM_CHECK), w.atom(._NET_ACTIVE_WINDOW), w.atom(._NET_WM_NAME) };
        _ = w.out.changePropertyWords(w.gpa, root, w.atom(._NET_SUPPORTED), x11.atom.ATOM, &supported);
    }

    fn message(w: *Xwm, m: []const u8) void {
        const code = m[0] & 0x7f;
        switch (code) {
            0 => w.answer(x11.u16At(m, 2), null, m),
            1 => w.answer(x11.u16At(m, 2), m, null),
            x11.ev.create_notify => {
                if (x11.u32At(m, 4) != w.setup.?.root) return;
                const xw = w.win(x11.u32At(m, 8)) orelse return;
                xw.x = x11.i16At(m, 12);
                xw.y = x11.i16At(m, 14);
                xw.w = x11.u16At(m, 16);
                xw.h = x11.u16At(m, 18);
                xw.border = x11.u16At(m, 20);
                xw.override = m[22] != 0;
                // titles that change later
                _ = w.out.changeWindowAttributes(w.gpa, xw.id, x11.cw.event_mask, &.{x11.mask.property_change});
            },
            x11.ev.map_request => {
                const xw = w.win(x11.u32At(m, 8)) orelse return;
                xw.override = false;
                // read what the window says of itself, then place and map it
                for (std.enums.values(Prop)) |p| w.fetch(xw, p);
                w.ask(w.out.sync(w.gpa), .{ .map = xw.id });
            },
            x11.ev.map_notify => {
                const xw = w.known(x11.u32At(m, 8)) orelse return;
                xw.mapped = true;
                if (m[12] != 0) xw.override = true;
                w.attach(xw);
            },
            x11.ev.unmap_notify => {
                const xw = w.known(x11.u32At(m, 8)) orelse return;
                w.unmapped(xw);
                if (!xw.override) {
                    const state = [_]u32{ 0, 0 }; // withdrawn
                    _ = w.out.changePropertyWords(w.gpa, xw.id, w.atom(.WM_STATE), w.atom(.WM_STATE), &state);
                }
            },
            x11.ev.destroy_notify => w.forget(x11.u32At(m, 8)),
            x11.ev.reparent_notify => {
                // a window that is no longer a child of the root is not ours
                if (x11.u32At(m, 12) != w.setup.?.root) w.forget(x11.u32At(m, 8));
            },
            x11.ev.configure_notify => {
                const xw = w.known(x11.u32At(m, 8)) orelse return;
                xw.x = x11.i16At(m, 16);
                xw.y = x11.i16At(m, 18);
                xw.w = x11.u16At(m, 20);
                xw.h = x11.u16At(m, 22);
                xw.border = x11.u16At(m, 24);
                if (xw.xdg) |x| w.srv.moveX11Window(x, xw.x + xw.border, xw.y + xw.border);
            },
            x11.ev.configure_request => w.configureRequest(m),
            x11.ev.property_notify => {
                const xw = w.known(x11.u32At(m, 4)) orelse return;
                const a = x11.u32At(m, 8);
                const which: ?Prop = if (a == x11.atom.WM_NAME) .name else if (a == w.atom(._NET_WM_NAME)) .net_name else if (a == x11.atom.WM_CLASS) .class else if (a == x11.atom.WM_HINTS) .hints else if (a == x11.atom.WM_NORMAL_HINTS) .normal_hints else if (a == w.atom(.WM_PROTOCOLS)) .protocols else null;
                if (which) |p| w.fetch(xw, p);
            },
            x11.ev.client_message => {
                const xw = w.known(x11.u32At(m, 4)) orelse return;
                const kind = x11.u32At(m, 8);
                if (kind == w.atom(.WL_SURFACE_SERIAL)) {
                    xw.serial = @as(u64, x11.u32At(m, 12)) | (@as(u64, x11.u32At(m, 16)) << 32);
                    w.attach(xw);
                } else if (kind == w.atom(.WL_SURFACE_ID)) {
                    xw.surface_id = x11.u32At(m, 12);
                    w.attach(xw);
                } else if (kind == w.atom(._NET_ACTIVE_WINDOW)) {
                    // the app asks for its window to come to the front
                    if (xw.xdg) |x| w.srv.raise(x);
                }
            },
            else => {},
        }
    }

    /// A reply or an error for request `seq16`.
    fn answer(w: *Xwm, seq16: u16, reply: ?[]const u8, err: ?[]const u8) void {
        const i = for (w.pending.items, 0..) |p, i| {
            if (@as(u16, @truncate(p.seq)) == seq16) break i;
        } else {
            if (err) |e| {
                // BadWindow and the like for windows already gone are normal
                if (e[1] != 3 and e[1] != 9) w.srv.note("x11 error {d} for request {d}", .{ e[1], e[10] });
            }
            return;
        };
        const p = w.pending.orderedRemove(i);
        switch (p.want) {
            .atom => |a| {
                if (reply) |r| w.atoms[@backingInt(a)] = x11.u32At(r, 8);
                w.atoms_left -= 1;
                if (w.atoms_left == 0) w.atomsKnown();
            },
            .prop => |pr| {
                const xw = w.known(pr.win) orelse return;
                if (reply) |r| w.property(xw, pr.which, x11.parseProperty(r));
            },
            .map => |id| {
                const xw = w.known(id) orelse return;
                w.place(xw);
            },
            .barrier => {
                if (w.barrier == p.seq) w.release();
            },
            .composite => {
                const r = reply orelse return w.die("X has no Composite extension");
                if (r[8] == 0) return w.die("X has no Composite extension");
                _ = w.out.redirectSubwindows(w.gpa, r[9], w.setup.?.root);
                w.ask(w.out.sync(w.gpa), .ready);
            },
            .ready => {
                w.ready = true;
                w.srv.note("x11 window manager ready", .{});
            },
        }
    }

    // -----------------------------------------------------------------
    // Windows

    /// The window `id`, made if it is new.
    fn win(w: *Xwm, id: u32) ?*XWin {
        if (w.wins.get(id)) |xw| return xw;
        const xw = w.gpa.create(XWin) catch return null;
        xw.* = .{ .id = id };
        w.wins.put(w.gpa, id, xw) catch {
            w.gpa.destroy(xw);
            return null;
        };
        return xw;
    }

    fn known(w: *Xwm, id: u32) ?*XWin {
        return w.wins.get(id);
    }

    fn forget(w: *Xwm, id: u32) void {
        const xw = w.known(id) orelse return;
        w.unmapped(xw);
        _ = w.wins.remove(id);
        xw.free(w.gpa);
        w.gpa.destroy(xw);
    }

    fn unmapped(w: *Xwm, xw: *XWin) void {
        xw.mapped = false;
        xw.placed = false;
        xw.serial = 0;
        xw.surface_id = 0;
        if (w.focused == xw.id) w.focused = 0;
        if (xw.xdg) |x| {
            w.srv.dropX11Window(x);
            xw.xdg = null;
        }
    }

    fn fetch(w: *Xwm, xw: *XWin, p: Prop) void {
        const a: u32 = switch (p) {
            .name => x11.atom.WM_NAME,
            .net_name => w.atom(._NET_WM_NAME),
            .class => x11.atom.WM_CLASS,
            .transient => x11.atom.WM_TRANSIENT_FOR,
            .protocols => w.atom(.WM_PROTOCOLS),
            .hints => x11.atom.WM_HINTS,
            .normal_hints => x11.atom.WM_NORMAL_HINTS,
            .window_type => w.atom(._NET_WM_WINDOW_TYPE),
        };
        w.ask(w.out.getProperty(w.gpa, xw.id, a, 1024), .{ .prop = .{ .win = xw.id, .which = p } });
    }

    fn property(w: *Xwm, xw: *XWin, which: Prop, p: x11.Property) void {
        switch (which) {
            .name => {
                const text = if (p.kind == x11.atom.STRING) x11.latin1ToUtf8(w.gpa, p.value) catch return else w.gpa.dupe(u8, p.value) catch return;
                w.gpa.free(xw.wm_name);
                xw.wm_name = text;
            },
            .net_name => {
                const text = w.gpa.dupe(u8, p.value) catch return;
                w.gpa.free(xw.net_name);
                xw.net_name = text;
            },
            .class => {
                // "instance\0Class\0": the class names the app
                var parts = std.mem.splitScalar(u8, p.value, 0);
                const instance = parts.next() orelse "";
                const class = parts.next() orelse "";
                const text = w.gpa.dupe(u8, if (class.len > 0) class else instance) catch return;
                w.gpa.free(xw.class);
                xw.class = text;
            },
            .transient => xw.transient_for = p.word(0) orelse 0,
            .protocols => {
                xw.delete_window = false;
                xw.take_focus = false;
                for (0..p.words()) |i| {
                    const a = p.word(i).?;
                    if (a == w.atom(.WM_DELETE_WINDOW)) xw.delete_window = true;
                    if (a == w.atom(.WM_TAKE_FOCUS)) xw.take_focus = true;
                }
            },
            .hints => {
                const flags = p.word(0) orelse 0;
                xw.input = if (flags & 1 != 0) (p.word(1) orelse 1) != 0 else true;
            },
            .normal_hints => {
                const flags = p.word(0) orelse 0;
                if (flags & 16 != 0) {
                    xw.min_w = @intCast(@min(p.word(5) orelse 0, 16384));
                    xw.min_h = @intCast(@min(p.word(6) orelse 0, 16384));
                }
                if (flags & 32 != 0) {
                    xw.max_w = @intCast(@min(p.word(7) orelse 0, 16384));
                    xw.max_h = @intCast(@min(p.word(8) orelse 0, 16384));
                }
            },
            .window_type => {
                xw.dialog = false;
                for (0..p.words()) |i| {
                    if (p.word(i).? == w.atom(._NET_WM_WINDOW_TYPE_DIALOG)) xw.dialog = true;
                }
            },
        }
        if (which == .name or which == .net_name or which == .class) {
            if (xw.xdg) |x| w.srv.setX11Title(x, xw.title(), xw.class);
        }
    }

    /// After a MapRequest, with the window's properties read: its place,
    /// its state, and on to the screen and to the top.
    fn place(w: *Xwm, xw: *XWin) void {
        const p = placement(w.srv.width, w.srv.height, xw);
        xw.fill = p.fill;
        xw.placed = true;
        w.configure(xw, p);
        const state = [_]u32{ 1, 0 }; // normal, no icon
        _ = w.out.changePropertyWords(w.gpa, xw.id, w.atom(.WM_STATE), w.atom(.WM_STATE), &state);
        if (p.fill) {
            const max = [_]u32{ w.atom(._NET_WM_STATE_MAXIMIZED_VERT), w.atom(._NET_WM_STATE_MAXIMIZED_HORZ) };
            _ = w.out.changePropertyWords(w.gpa, xw.id, w.atom(._NET_WM_STATE), x11.atom.ATOM, &max);
        }
        _ = w.out.window(w.gpa, x11.op.map_window, xw.id);
        _ = w.out.configureWindow(w.gpa, xw.id, x11.config.stack_mode, &.{x11.stack_above});
    }

    fn configure(w: *Xwm, xw: *XWin, p: Place) void {
        _ = w.out.configureWindow(w.gpa, xw.id, x11.config.x | x11.config.y | x11.config.width | x11.config.height | x11.config.border_width, &.{ @bitCast(p.x), @bitCast(p.y), @intCast(p.w), @intCast(p.h), 0 });
    }

    /// An app asks to move or resize its window. Before it is placed it
    /// gets what it asks; after, a main window keeps filling the desktop
    /// and any other keeps its new size, centred. Either way it is told
    /// where it is.
    fn configureRequest(w: *Xwm, m: []const u8) void {
        const id = x11.u32At(m, 8);
        const bits = x11.u16At(m, 26);
        const xw = w.win(id) orelse return;
        if (!xw.placed) {
            var values: [5]u32 = undefined;
            var n: usize = 0;
            var keep: u16 = 0;
            const fields = [_]struct { bit: u16, at: usize, signed: bool }{
                .{ .bit = x11.config.x, .at = 16, .signed = true },
                .{ .bit = x11.config.y, .at = 18, .signed = true },
                .{ .bit = x11.config.width, .at = 20, .signed = false },
                .{ .bit = x11.config.height, .at = 22, .signed = false },
                .{ .bit = x11.config.border_width, .at = 24, .signed = false },
            };
            for (fields) |f| {
                if (bits & f.bit == 0) continue;
                values[n] = if (f.signed) @bitCast(@as(i32, x11.i16At(m, f.at))) else x11.u16At(m, f.at);
                n += 1;
                keep |= f.bit;
            }
            if (bits & x11.config.width != 0) xw.w = x11.u16At(m, 20);
            if (bits & x11.config.height != 0) xw.h = x11.u16At(m, 22);
            if (n > 0) _ = w.out.configureWindow(w.gpa, id, keep, values[0..n]);
            return;
        }
        if (bits & x11.config.width != 0) xw.w = x11.u16At(m, 20);
        if (bits & x11.config.height != 0) xw.h = x11.u16At(m, 22);
        const p = placement(w.srv.width, w.srv.height, xw);
        w.configure(xw, p);
        _ = w.out.sendEvent(w.gpa, id, x11.mask.structure_notify, x11.configureNotify(id, @intCast(p.x), @intCast(p.y), @intCast(p.w), @intCast(p.h)));
    }

    /// Gives a mapped X window its headdesk window, once Xwayland's surface
    /// for it is known.
    fn attach(w: *Xwm, xw: *XWin) void {
        if (xw.xdg != null or !xw.mapped) return;
        if (xw.serial == 0 and xw.surface_id == 0) return;
        const surf = w.srv.xwaylandSurface(xw.serial, xw.surface_id) orelse return;
        xw.xdg = w.srv.addX11Window(surf, .{
            .x11 = xw.id,
            .kind = if (xw.override) .popup else .toplevel,
            .x = xw.x + xw.border,
            .y = xw.y + xw.border,
            .title = xw.title(),
            .app = xw.class,
            .parent = w.parentOf(xw),
        }) catch null;
    }

    /// The window another is for: WM_TRANSIENT_FOR, or for a menu the
    /// topmost window of the same X client.
    fn parentOf(w: *Xwm, xw: *const XWin) ?*server.Xdg {
        if (xw.transient_for != 0) {
            if (w.known(xw.transient_for)) |t| {
                if (t.xdg) |x| return x;
            }
        }
        if (!xw.override) return null;
        const client = xw.id & ~w.setup.?.id_mask;
        var i = w.srv.windows.items.len;
        while (i > 0) {
            i -= 1;
            const x = w.srv.windows.items[i];
            if (x.x11 != 0 and x.kind == .toplevel and x.mapped and x.x11 & ~w.setup.?.id_mask == client) return x;
        }
        return null;
    }

    /// Looks for surfaces that got their serial since the last look.
    pub fn tick(w: *Xwm) void {
        if (w.dead) return;
        if (w.srv.xwl_changed) {
            w.srv.xwl_changed = false;
            var it = w.wins.valueIterator();
            while (it.next()) |xw| w.attach(xw.*);
        }
        if (w.barrier != null and sys.nowMs() - w.barrier_ms > barrier_timeout_ms) {
            w.srv.note("x11 did not answer in {d} ms: input goes on", .{barrier_timeout_ms});
            w.release();
        }
    }

    // -----------------------------------------------------------------
    // Holding Xwayland's input until X has caught up

    /// Input for Xwayland waits until X has done what was just asked.
    fn hold(w: *Xwm) void {
        if (w.dead or w.setup == null) return;
        const seq = w.out.sync(w.gpa);
        w.ask(seq, .barrier);
        w.barrier = seq;
        w.barrier_ms = sys.nowMs();
        if (w.srv.xwaylandClient()) |c| c.hold = true;
        w.flush();
    }

    fn release(w: *Xwm) void {
        w.barrier = null;
        if (w.srv.xwaylandClient()) |c| c.hold = false;
    }

    // -----------------------------------------------------------------
    // What headdesk tells it

    fn focus(w: *Xwm, id: u32) void {
        if (w.dead or w.setup == null or id == w.focused) return;
        w.focused = id;
        const root = w.setup.?.root;
        if (w.known(id)) |xw| {
            if (xw.input or !xw.take_focus) _ = w.out.setInputFocus(w.gpa, id, 0);
            if (xw.take_focus) _ = w.out.sendEvent(w.gpa, id, 0, x11.clientMessage(id, w.atom(.WM_PROTOCOLS), .{ w.atom(.WM_TAKE_FOCUS), 0, 0, 0, 0 }));
            const active = [_]u32{id};
            _ = w.out.changePropertyWords(w.gpa, root, w.atom(._NET_ACTIVE_WINDOW), x11.atom.WINDOW, &active);
        } else {
            // a Wayland window has the keyboard: no X window has it
            _ = w.out.setInputFocus(w.gpa, 0, 0);
            const none = [_]u32{0};
            _ = w.out.changePropertyWords(w.gpa, root, w.atom(._NET_ACTIVE_WINDOW), x11.atom.WINDOW, &none);
        }
        w.hold();
    }

    fn raise(w: *Xwm, id: u32) void {
        if (w.dead or w.setup == null) return;
        _ = w.out.configureWindow(w.gpa, id, x11.config.stack_mode, &.{x11.stack_above});
        w.hold();
    }

    fn close(w: *Xwm, id: u32) void {
        if (w.dead or w.setup == null) return;
        const xw = w.known(id) orelse return;
        if (xw.delete_window) {
            _ = w.out.sendEvent(w.gpa, id, 0, x11.clientMessage(id, w.atom(.WM_PROTOCOLS), .{ w.atom(.WM_DELETE_WINDOW), 0, 0, 0, 0 }));
        } else {
            _ = w.out.window(w.gpa, x11.op.kill_client, id);
        }
        w.flush();
    }

    fn hookFocus(ctx: *anyopaque, id: u32) void {
        const w: *Xwm = @ptrCast(@alignCast(ctx));
        w.focus(id);
    }

    fn hookRaise(ctx: *anyopaque, id: u32) void {
        const w: *Xwm = @ptrCast(@alignCast(ctx));
        w.raise(id);
    }

    fn hookClose(ctx: *anyopaque, id: u32) void {
        const w: *Xwm = @ptrCast(@alignCast(ctx));
        w.close(id);
    }

    fn hookGone(ctx: *anyopaque, x: *server.Xdg) void {
        const w: *Xwm = @ptrCast(@alignCast(ctx));
        var it = w.wins.valueIterator();
        while (it.next()) |xw| {
            if (xw.*.xdg == x) xw.*.xdg = null;
        }
    }
};

const testing = std.testing;

test "a main window fills the desktop; a dialog or a fixed-size window is centred at its size" {
    var main: XWin = .{ .id = 1, .w = 300, .h = 200 };
    try testing.expectEqual(Place{ .x = 0, .y = 0, .w = 640, .h = 400, .fill = true }, placement(640, 400, &main));
    main.max_w = 500;
    main.max_h = 300;
    try testing.expectEqual(Place{ .x = 70, .y = 50, .w = 500, .h = 300, .fill = true }, placement(640, 400, &main));
    var dialog: XWin = .{ .id = 2, .w = 300, .h = 200, .transient_for = 1 };
    try testing.expectEqual(Place{ .x = 170, .y = 100, .w = 300, .h = 200, .fill = false }, placement(640, 400, &dialog));
    var fixed: XWin = .{ .id = 3, .w = 900, .h = 200, .min_w = 900, .max_w = 900, .min_h = 200, .max_h = 200 };
    // larger than the desktop: cut to it
    try testing.expectEqual(Place{ .x = 0, .y = 100, .w = 640, .h = 200, .fill = false }, placement(640, 400, &fixed));
    var typed: XWin = .{ .id = 4, .w = 100, .h = 50, .dialog = true };
    try testing.expectEqual(Place{ .x = 270, .y = 175, .w = 100, .h = 50, .fill = false }, placement(640, 400, &typed));
}
