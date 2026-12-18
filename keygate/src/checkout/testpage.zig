//! Test pages for the checkout tests, served on 127.0.0.1 only, each role
//! on its own free port:
//!
//! - shop (`http://127.0.0.1:SHOP`): `/checkout` frames the provider's card
//!   form (`http://localhost:PROVIDER/card`, another site, so an
//!   out-of-process frame); `/checkout-own` has the card fields in its own
//!   page; `/to-provider` links to the provider's hosted page.
//! - provider (`http://localhost:PROVIDER`): `/card`, a card form to be
//!   framed; `/hosted`, a hosted checkout page with the fields on top.
//! - attacker (`http://127.0.0.1:ATTACKER`): `/` frames the provider's card
//!   form as the shop does.
//!
//! Every page answers under any Host name. Used by the unit tests and, as
//! `keygate-testshop`, by the smoke tests.
const std = @import("std");
const sock = @import("../sock.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Role = enum { shop, provider, attacker };

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    shop: u16,
    provider: u16,
    attacker: u16,
    listeners: [3]sock.Listener,
    threads: [3]?std.Thread = .{ null, null, null },
    stopping: std.atomic.Value(bool) = .init(false),
    /// Connections being answered (each on a thread of its own, so one a
    /// browser opened and never used holds up no other).
    active: std.atomic.Value(u32) = .init(0),

    /// Listens on three free ports and answers from threads until `stop`.
    pub fn start(gpa: Allocator, io: Io) !*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        var ls: [3]sock.Listener = undefined;
        var opened: usize = 0;
        errdefer for (ls[0..opened]) |l| l.close();
        while (opened < 3) : (opened += 1) ls[opened] = try sock.Listener.open(0);
        s.* = .{ .gpa = gpa, .io = io, .shop = ls[0].port, .provider = ls[1].port, .attacker = ls[2].port, .listeners = ls };
        errdefer s.stopThreads();
        for (&s.threads, 0..) |*th, i| th.* = try std.Thread.spawn(.{}, acceptLoop, .{ s, @as(Role, @fromBackingInt(@intCast(i))) });
        return s;
    }

    /// Stops listening, waits for the connections under way, and frees.
    pub fn stop(s: *Server) void {
        s.stopThreads();
        for (s.listeners) |l| l.close();
        while (s.active.load(.acquire) > 0) s.io.sleep(.fromMilliseconds(10), .awake) catch {};
        s.gpa.destroy(s);
    }

    fn stopThreads(s: *Server) void {
        s.stopping.store(true, .release);
        for (s.threads, s.listeners) |th, l| if (th) |x| {
            // a connection of our own wakes the accept up
            if (sock.connect(s.io, "127.0.0.1", l.port, 1000)) |h| sock.closeHandle(h) else |_| {}
            x.join();
        };
        s.threads = .{ null, null, null };
    }

    fn acceptLoop(s: *Server, role: Role) void {
        const l = s.listeners[@backingInt(role)];
        while (!s.stopping.load(.acquire)) {
            const h = l.accept() catch {
                s.io.sleep(.fromMilliseconds(10), .awake) catch {};
                continue;
            };
            if (s.stopping.load(.acquire)) {
                sock.closeHandle(h);
                break;
            }
            _ = s.active.fetchAdd(1, .acq_rel);
            if (std.Thread.spawn(.{}, serve, .{ s, role, h })) |th| th.detach() else |_| serve(s, role, h);
        }
    }

    fn serve(s: *Server, role: Role, h: sock.Handle) void {
        defer _ = s.active.fetchSub(1, .acq_rel);
        defer sock.closeHandle(h);
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(s.io, h, &rbuf, &wbuf, 2000);
        var server = std.http.Server.init(&sk.reader, &sk.writer);
        var req = server.receiveHead() catch return;
        var body: [4096]u8 = undefined;
        const html = s.page(role, req.head.target, &body) orelse {
            req.respond("not found\n", .{ .status = .not_found, .keep_alive = false }) catch {};
            return;
        };
        req.respond(html, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} }) catch {};
    }

    /// The page at `path` for `role`, in `buf`; null: none.
    fn page(s: *const Server, role: Role, path: []const u8, buf: []u8) ?[]const u8 {
        const target = if (std.mem.indexOfScalar(u8, path, '?')) |q| path[0..q] else path;
        const p = struct {
            fn eq(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        };
        return switch (role) {
            .shop => if (p.eq(target, "/checkout"))
                std.fmt.bufPrint(buf, head ++ "<title>Checkout</title><h1>Checkout</h1><p id=total>Total 42.00 EUR</p>" ++
                    "<input id=email autocomplete=email><iframe id=pay src=\"http://localhost:{d}/card\" width=420 height=160></iframe>" ++
                    "<button id=paybtn>Pay</button>", .{s.provider}) catch null
            else if (p.eq(target, "/checkout-own"))
                std.fmt.bufPrint(buf, head ++ "<title>Checkout</title><h1>Checkout</h1><p id=total>Total 42.00 EUR</p>" ++
                    card_fields ++ "<button id=paybtn>Pay</button>", .{}) catch null
            else if (p.eq(target, "/to-provider"))
                std.fmt.bufPrint(buf, head ++ "<title>Checkout</title><h1>Checkout</h1><p id=total>Total 42.00 EUR</p>" ++
                    "<a id=go href=\"http://localhost:{d}/hosted\">Pay by card</a>", .{s.provider}) catch null
            else
                null,
            .provider => if (p.eq(target, "/card"))
                head ++ "<title>Card</title>" ++ card_fields
            else if (p.eq(target, "/hosted"))
                head ++ "<title>Pay</title><h1>Pay</h1>" ++ card_fields ++ "<button id=paybtn>Pay</button>"
            else
                null,
            .attacker => if (p.eq(target, "/"))
                std.fmt.bufPrint(buf, head ++ "<title>Checkout</title><h1>Checkout</h1>" ++
                    "<iframe id=pay src=\"http://localhost:{d}/card\" width=420 height=160></iframe>" ++
                    "<button id=paybtn>Pay</button>", .{s.provider}) catch null
            else
                null,
        };
    }
};

const head = "<!doctype html><meta charset=utf-8>";
const card_fields = "<input id=number autocomplete=cc-number><input id=exp autocomplete=cc-exp>" ++
    "<input id=csc autocomplete=cc-csc><input id=name autocomplete=cc-name>";

/// GET `path` from 127.0.0.1:`port`; the whole answer (head and body) in `buf`.
pub fn get(io: Io, port: u16, path: []const u8, buf: []u8) ![]const u8 {
    const h = try sock.connect(io, "127.0.0.1", port, 2000);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(io, h, &rbuf, &wbuf, 2000);
    defer sk.close();
    try sk.writer.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{path});
    try sk.writer.flush();
    const n = try sk.reader.readSliceShort(buf);
    return buf[0..n];
}

const t = std.testing;

test "the test pages: the shop frames the provider on another site, and each page is where it says" {
    const s = try Server.start(t.allocator, t.io);
    defer s.stop();
    var buf: [8192]u8 = undefined;
    var want: [64]u8 = undefined;
    const frame = try std.fmt.bufPrint(&want, "src=\"http://localhost:{d}/card\"", .{s.provider});
    try t.expect(std.mem.indexOf(u8, try get(t.io, s.shop, "/checkout", &buf), frame) != null);
    try t.expect(std.mem.indexOf(u8, try get(t.io, s.attacker, "/", &buf), frame) != null);
    try t.expect(std.mem.indexOf(u8, try get(t.io, s.shop, "/checkout-own", &buf), "autocomplete=cc-number") != null);
    try t.expect(std.mem.indexOf(u8, try get(t.io, s.provider, "/card", &buf), "autocomplete=cc-csc") != null);
    const link = try std.fmt.bufPrint(&want, "href=\"http://localhost:{d}/hosted\"", .{s.provider});
    try t.expect(std.mem.indexOf(u8, try get(t.io, s.shop, "/to-provider", &buf), link) != null);
    try t.expect(std.mem.startsWith(u8, try get(t.io, s.provider, "/checkout", &buf), "HTTP/1.1 404"));
    // three ports, none the same
    try t.expect(s.shop != s.provider and s.provider != s.attacker and s.shop != s.attacker);
}
