//! lantern: a local network's node. Phones that join its Wi-Fi open its
//! page, and text and call each other through it, with no internet.
//! See README.md and docs/superpowers/specs/2026-12-22-telecom-robot-proposal.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const node_mod = @import("node.zig");
const web = @import("web.zig");
const sock = @import("sock.zig");
const Store = @import("store.zig").Store;

const usage =
    \\usage: lantern serve [options]    the node; Ctrl-C ends it
    \\       lantern version
    \\
    \\  --listen IP          the address it listens on (127.0.0.1)
    \\  --http PORT          the page (8080); texts work here
    \\  --https PORT         the page for calls (8443)
    \\  --host NAME          what phones type instead of the address (IP)
    \\  --seen-http PORT     the ports as phones see them, when the system
    \\  --seen-https PORT    passes 80 and 443 on to the two above
    \\  --state DIR          keep who joined and the texts there; without it
    \\                       nothing outlives a stop
    \\  --plain link         the plain page only leads to the https one, and
    \\                       nothing goes over it (texts: it is a page too)
    \\  --title NAME         the name on the page (Lantern)
    \\  --wifi NAME          the Wi-Fi's name and password, for the sign
    \\  --password TEXT      (http://ADDRESS/sign)
    \\  --password-file FILE the password's first line of a file instead, so
    \\                       that it is in no list of running programs
    \\
;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn say(io: Io, file: Io.File, text: []const u8) void {
    file.writeStreamingAll(io, text) catch {};
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(a);
    const cmd: []const u8 = if (args.len > 1) args[1] else "help";
    if (eql(cmd, "version")) {
        say(io, .stdout(), "lantern " ++ build_options.version ++ "\n");
        return 0;
    }
    if (!eql(cmd, "serve")) {
        say(io, if (eql(cmd, "help")) .stdout() else .stderr(), usage);
        return if (eql(cmd, "help")) 0 else 2;
    }
    var o: struct { listen: []const u8 = "127.0.0.1", http: u16 = 8080, https: u16 = 8443, host: []const u8 = "", @"seen-http": u16 = 0, @"seen-https": u16 = 0, state: []const u8 = "", plain: []const u8 = "texts", title: []const u8 = "Lantern", wifi: []const u8 = "", password: []const u8 = "", @"password-file": []const u8 = "" } = .{};
    var i: usize = 2;
    next: while (i + 1 < args.len) : (i += 2) {
        inline for (comptime std.meta.fieldNames(@TypeOf(o))) |name| if (eql(args[i], "--" ++ name)) {
            @field(o, name) = if (@TypeOf(@field(o, name)) == u16) std.fmt.parseInt(u16, args[i + 1], 10) catch return bad(io, a, args[i]) else args[i + 1];
            continue :next;
        };
        return bad(io, a, args[i]);
    }
    if (i < args.len) return bad(io, a, args[i]);
    if (!eql(o.plain, "texts") and !eql(o.plain, "link")) return bad(io, a, "--plain");

    if (o.@"password-file".len > 0) {
        const text = Io.Dir.cwd().readFileAlloc(io, o.@"password-file", a, .limited(4096)) catch |e| {
            say(io, .stderr(), try std.fmt.allocPrint(a, "lantern: {s} can't be read: {t}\n", .{ o.@"password-file", e }));
            return 1;
        };
        o.password = std.mem.trimEnd(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], "\r");
    }

    var n: node_mod.Node = .init(gpa, io);
    var store: ?Store = null;
    if (o.state.len > 0) store = Store.open(gpa, io, o.state, &n) catch |e| {
        say(io, .stderr(), try std.fmt.allocPrint(a, "lantern: {s} can't be used: {t}\n", .{ o.state, e }));
        return 1;
    };
    var listeners: [2]sock.Listener = undefined;
    for (&listeners, [_]u16{ o.http, o.https }) |*l, port| {
        const ip = Io.net.IpAddress.parse(o.listen, port) catch return bad(io, a, "--listen");
        l.* = sock.Listener.openOn(ip) catch |e| {
            say(io, .stderr(), try std.fmt.allocPrint(a, "lantern: can't listen on {s}, port {d}: {t}\n", .{ o.listen, port, e }));
            return 1;
        };
    }
    var s: web.Server = .{
        .gpa = gpa,
        .io = io,
        .node = &n,
        .store = if (store) |*x| x else null,
        .site = .{
            .title = o.title,
            .host = if (o.host.len > 0) o.host else o.listen,
            .http = if (o.@"seen-http" > 0) o.@"seen-http" else listeners[0].port,
            .https = if (o.@"seen-https" > 0) o.@"seen-https" else listeners[1].port,
            .wifi = o.wifi,
            .password = o.password,
            .only_https = eql(o.plain, "link"),
        },
        .identity = if (store) |*x| try x.identity() else try .generate(io),
    };
    _ = try std.Thread.spawn(.{}, web.Server.run, .{ &s, listeners[0], false });
    _ = try std.Thread.spawn(.{}, web.Server.run, .{ &s, listeners[1], true });
    say(io, .stdout(), try std.fmt.allocPrint(a, "lantern: {s} {s}, {s} for {s}calls\n", .{ try s.address(a, false), if (s.site.only_https) "leads on" else "for texts", try s.address(a, true), if (s.site.only_https) "texts and " else "" }));
    while (true) {
        io.sleep(.fromMilliseconds(2000), .awake) catch return 0;
        n.sweep(Io.Clock.real.now(io).toMilliseconds());
    }
}

fn bad(io: Io, a: std.mem.Allocator, what: []const u8) !u8 {
    say(io, .stderr(), try std.fmt.allocPrint(a, "lantern: {s}: not understood\n\n{s}", .{ what, usage }));
    return 2;
}

test {
    _ = node_mod;
    _ = web;
    _ = sock;
    _ = @import("store.zig");
    _ = @import("tls.zig");
    _ = @import("httpguard.zig");
}
