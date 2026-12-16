//! smsmcp: text messages through the owner's phone as a few named,
//! allowlisted tools for an AI agent, over MCP on stdio.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const backend = @import("backend.zig");
const server = @import("server.zig");
const messages = @import("messages.zig");
const signal_mod = @import("signal.zig");
const builtin = @import("builtin");

const usage =
    \\usage: smsmcp CONTACTS.ini [--sim SIM.ini]        serve MCP on stdin and stdout (what an agent starts)
    \\       smsmcp check CONTACTS.ini [--sim SIM.ini]  read the contact file and ask the phone for its texts
    \\       smsmcp version
    \\
    \\The phone is an Android one running the app "SMS Gateway for Android"
    \\with its local server started (the user name and password it shows come
    \\from the environment: SMS_GATEWAY_USER, SMS_GATEWAY_PASSWORD), or, with
    \\phone = messages, this Mac's Messages app and the iPhone behind it.
    \\--sim plays a phone from a file instead (see examples/).
    \\
    \\With [signal] in the file, contacts marked via = signal are reached on
    \\Signal through signal-cli's daemon, which you start yourself on this
    \\machine (see the README, "With Signal").
    \\
    \\With [smsmcp] guests = ask the agent may also text a number that is not
    \\listed (sms_guest): a stranger's number, which it gives itself. You are
    \\shown the number and the whole text and asked every time, and the number
    \\is not added to the contacts. Off unless the file says so.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    if (eql(args[1], "version") or eql(args[1], "--version")) {
        try out(io, "smsmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    const check = eql(args[1], "check");
    const rest = args[if (check) 2 else 1..];
    if (rest.len == 0 or rest[0].len == 0 or rest[0][0] == '-') return fail(io, usage, 2);
    const path = rest[0];
    var sim_path: ?[]const u8 = null;
    if (rest.len == 3 and eql(rest[1], "--sim")) sim_path = rest[2] else if (rest.len != 1) return fail(io, usage, 2);

    var d: config.Diag = .{};
    const cfg = config.load(a, io, path, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "smsmcp: {s}{s}: {s}\n", .{ path, where, d.what }), 1);
    };
    var sim: ?*backend.Sim = null;
    defer if (sim) |s| s.deinit();
    var gateway: ?*backend.Gateway = null;
    defer if (gateway) |g| g.deinit();
    const phone = if (sim_path) |sp| blk: {
        const body = Io.Dir.cwd().readFileAlloc(io, sp, a, .unlimited) catch |e|
            return fail(io, try std.fmt.allocPrint(a, "smsmcp: can't read {s}: {s}\n", .{ sp, @errorName(e) }), 1);
        var bad: usize = 0;
        sim = backend.Sim.init(init.gpa, body, &bad) catch
            return fail(io, try std.fmt.allocPrint(a, "smsmcp: {s} line {d}: not a made-up text (see examples/sim.ini)\n", .{ sp, bad }), 1);
        sim.?.start(io);
        break :blk sim.?.backend();
    } else if (cfg.messages) blk: {
        if (builtin.os.tag != .macos) return fail(io, "smsmcp: phone = messages is this Mac's Messages app, and this is not a Mac\n", 1);
        const env = init.environ_map;
        const db = env.get("SMSMCP_MESSAGES_DB") orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse return fail(io, "smsmcp: HOME is not set\n", 1), "Library/Messages/chat.db" });
        const m = try a.create(messages.Messages);
        m.* = .{ .io = io, .db = db, .osascript = env.get("SMSMCP_OSASCRIPT") orelse "/usr/bin/osascript", .sqlite = "/usr/bin/sqlite3" };
        break :blk m.backendOf();
    } else if (cfg.gateway.len == 0 and !cfg.needsPhone()) backend.none else blk: {
        if (cfg.gateway.len == 0) return fail(io, "smsmcp: the file names no phone: [smsmcp] gateway = http://PHONE:8080 (or use --sim SIM.ini)\n", 1);
        const user = init.environ_map.get("SMS_GATEWAY_USER") orelse "";
        const password = init.environ_map.get("SMS_GATEWAY_PASSWORD") orelse "";
        if (user.len == 0 or password.len == 0) return fail(io, "smsmcp: the phone's app shows a user name and a password; put them in SMS_GATEWAY_USER and SMS_GATEWAY_PASSWORD\n", 1);
        gateway = backend.Gateway.init(a, init.gpa, io, cfg.gateway, user, password) catch
            return fail(io, try std.fmt.allocPrint(a, "smsmcp: {s} is not an address like http://192.168.1.50:8080\n", .{cfg.gateway}), 1);
        break :blk gateway.?.backend();
    };
    var signal: ?*signal_mod.Signal = null;
    defer if (signal) |s| s.deinit();
    if (cfg.signal) |at| {
        if (at.socket.len > 0 and builtin.os.tag == .windows) return fail(io, "smsmcp: a socket file is not offered on Windows: start signal-cli's daemon with --tcp 127.0.0.1:7583 and write daemon = 127.0.0.1:7583\n", 1);
        signal = try signal_mod.Signal.init(init.gpa, io, at);
    }
    if (check) return checkFile(a, io, &cfg, phone, signal);
    // a made-up phone costs nothing to ask: look often
    server.run(init.gpa, io, &cfg, phone, if (signal) |s| s.backend() else null, if (sim != null) 200 else null) catch |e| {
        if (e == error.LogUnopenable) return 1;
        return e;
    };
    return 0;
}

fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, phone: backend.Backend, signal: ?*signal_mod.Signal) !u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{d} contact{s}, at most {d} texts a day. The phone: {s}.\n", .{ cfg.contacts.len, if (cfg.contacts.len == 1) "" else "s", cfg.max_per_day, phone.about() });
    const inbox = phone.inbox(a) catch |e| {
        try out(io, o.items);
        return fail(io, try std.fmt.allocPrint(a, "smsmcp: the phone's texts could not be read: {s}\n", .{server.problem(e)}), 1);
    };
    var strangers: usize = 0;
    for (inbox) |m| {
        if (cfg.from(m.sender) == null) strangers += 1;
    }
    for (cfg.contacts) |*c| {
        var n: usize = 0;
        for (inbox) |m| {
            if (cfg.from(m.sender) == c) n += 1;
        }
        // this is the owner's own screen: the number is theirs to see
        if (cfg.owner) |oi| if (cfg.index(c) == oi) {
            try o.print(a, "owner ({s}): your own phone. A text from it is answered with a code, at most {d} an hour, and passed on once the code comes back; the agent may text it without asking, at most {d} an hour\n", .{ c.number, cfg.owner_per_hour, c.max_per_hour });
            continue;
        };
        if (c.signal) {
            try o.print(a, "{s} ({s}, on Signal): {s}, at most {d} an hour, login codes {s}, disappearing messages {s}\n", .{ c.name, c.number, if (c.ask) "asks a person first" else "no asking", c.max_per_hour, if (c.show_codes) "shown" else "hidden", if (c.show_disappearing) "shown" else "hidden" });
            continue;
        }
        try o.print(a, "{s} ({s}): {s}, at most {d} an hour, login codes {s}; {d} of the phone's latest {d} texts\n", .{ c.name, c.number, if (c.ask) "asks a person first" else "no asking", c.max_per_hour, if (c.show_codes) "shown" else "hidden", n, inbox.len });
    }
    if (cfg.needsPhone() or inbox.len > 0) try o.print(a, "{d} of the latest {d} are from numbers not in the file; the agent is told how many, nothing else.\n", .{ strangers, inbox.len });
    if (cfg.guests == .ask) try o.print(a, "Guests: a number that is not listed may be texted (sms_guest). It is a stranger's number, given by the agent: you are shown it and the whole text and asked every time. A text message only, never Signal; never a +1, emergency, short or premium-rate number{s}; at most {d} guest texts in 24 hours and 3 to one number in 30 days; replies are read for {d} hours; not added to the contacts.\n", .{ if (cfg.blocked_path.len > 0) ", nor one in your blocked file" else "", cfg.guests_per_day, cfg.guest_reply_hours });
    if (cfg.log_path.len > 0) try o.print(a, "Log: {s}\n", .{cfg.log_path});
    try out(io, o.items);
    if (signal) |s| {
        // asks the daemon its version and nothing else: no message is read here
        const version = s.hello(a) catch |e|
            return fail(io, try std.fmt.allocPrint(a, "smsmcp: Signal: {s}: {s}. Start it yourself, for example: signal-cli -a YOUR_NUMBER daemon {s}\n", .{ s.backend().about(), server.problem(e), if (cfg.signal.?.socket.len > 0) "--socket" else try std.fmt.allocPrint(a, "--tcp 127.0.0.1:{d}", .{cfg.signal.?.port}) }), 1);
        try out(io, try std.fmt.allocPrint(a, "Signal: {s} answers{s}{s}. Messages are read from when smsmcp starts; groups and attachments are not read.\n", .{ s.backend().about(), if (version != null) ", version " else "", version orelse "" }));
    }
    return 0;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn out(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("text.zig");
    _ = @import("numbers.zig");
    _ = @import("config.zig");
    _ = @import("backend.zig");
    _ = @import("server.zig");
    _ = @import("ini.zig");
    _ = @import("jv.zig");
    _ = @import("when.zig");
    _ = @import("messages.zig");
    _ = @import("signal.zig");
    _ = @import("sock.zig");
    _ = @import("http.zig");
}
