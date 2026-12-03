//! callmcp: phone calls for the owner as a few named, allowlisted tools for
//! an AI agent, over MCP on stdio: the rules, the contact list, the
//! limits, the log and the tools, and two carriers under them. One is a
//! stand-in that places no call; the other carries a call over SIP and
//! speaks through two speech services.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const carrier_mod = @import("carrier.zig");
const state_mod = @import("state.zig");
const server = @import("server.zig");
const rules = @import("rules.zig");
const sip_mod = @import("sip.zig");
const speech_mod = @import("speech.zig");

const usage =
    \\usage: callmcp CALLS.ini          serve MCP on stdin and stdout (what an agent starts)
    \\       callmcp check CALLS.ini    read the call file, say who may be called, ask the carrier what it is
    \\       callmcp version
    \\       callmcp --help
    \\
    \\The call file names one of two carriers.
    \\
    \\carrier = http://127.0.0.1:PORT is scripts/carrier.py, a stand-in on this
    \\machine that plays the other side from a script. No real call is placed by it:
    \\a call is turns of text, with no speech and no audio.
    \\
    \\carrier = sip places a real call through the SIP provider that [sip] names
    \\(UDP, not encrypted), with a synthetic voice and speech recognition from the
    \\two services that [speech] names. The password and keys come from environment
    \\variables the file names. It has never met a real provider or a real phone.
    \\
    \\With [answer] on = yes (and carrier = sip) callmcp also signs in at the provider
    \\and answers calls by the file's rules: it says that an AI assistant is
    \\answering, takes a message with a fixed script and no model, and writes it into
    \\the log. Off unless the file says so.
    \\
    \\With [callmcp] guests = ask the agent may also phone a number that is not
    \\listed (call_guest): a stranger's number, which it gives itself. You are shown
    \\the number and asked every time, every rule of a call holds, and the number
    \\is not added to the contacts. Off unless the file says so.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    if (eql(args[1], "--help") or eql(args[1], "-h") or eql(args[1], "help")) {
        try out(io, usage);
        return 0;
    }
    if (eql(args[1], "version") or eql(args[1], "--version")) {
        try out(io, "callmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    const check = eql(args[1], "check");
    const rest = args[if (check) 2 else 1..];
    if (rest.len != 1 or rest[0].len == 0 or rest[0][0] == '-') return fail(io, usage, 2);
    const path = rest[0];

    var d: config.Diag = .{};
    const cfg = config.load(a, io, path, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "callmcp: {s}{s}: {s}\n", .{ path, where, d.what }), 1);
    };
    var http: ?*carrier_mod.Http = null;
    defer if (http) |h| h.deinit();
    var speech: speech_mod.Speech = undefined;
    var sip: ?sip_mod.Sip = null;
    defer if (sip) |*x| {
        x.deinit();
        speech.deinit();
    };
    if (cfg.overSip()) {
        const env = init.environ_map;
        const sp = cfg.speech;
        var keys: [2]?[]const u8 = .{ null, null };
        for ([_][]const u8{ sp.tts_key, sp.stt_key }, [_][]const u8{ "tts_key", "stt_key" }, &keys) |name, key, *slot| {
            if (name.len == 0) continue;
            slot.* = env.get(name) orelse return fail(io, try std.fmt.allocPrint(a, "callmcp: the environment variable {s}, which [speech] {s} names, is not set\n", .{ name, key }), 1);
        }
        // check goes on without the password, and says that it is missing
        const password = env.get(cfg.sip.secret) orelse "";
        if (!check and password.len == 0) return fail(io, try std.fmt.allocPrint(a, "callmcp: the environment variable {s}, which [sip] secret names, is not set\n", .{cfg.sip.secret}), 1);
        speech = speech_mod.Speech.init(init.gpa, io, .{ .tts = sp.tts, .tts_model = sp.tts_model, .tts_voice = sp.tts_voice, .stt = sp.stt, .stt_model = sp.stt_model, .language = sp.language }, keys[0], keys[1]) catch
            return fail(io, "callmcp: [speech] tts or stt is not an address\n", 1);
        sip = sip_mod.Sip.init(init.gpa, io, .{
            .server = cfg.sip.server,
            .port = cfg.sip.port,
            .user = cfg.sip.user,
            .password = password,
            .caller_id = cfg.sip.caller_id,
            .ring_ms = cfg.sip.ring_s * 1000,
            .max_ms = cfg.sip.max_minutes * 60_000,
            .trace = cfg.sip.trace,
            .cut = .{ .level = sp.level, .pause_ms = sp.pause_ms, .longest_ms = sp.longest_s * 1000 },
            .agent = "callmcp/" ++ build_options.version,
        }, &speech, null);
        sip.?.speech_note = try speechNote(a, &cfg);
    } else if (cfg.carrier.len > 0) http = carrier_mod.Http.init(a, init.gpa, io, cfg.carrier) catch
        return fail(io, try std.fmt.allocPrint(a, "callmcp: {s} is not an address like http://127.0.0.1:8377\n", .{cfg.carrier}), 1);
    const carrier: ?carrier_mod.Carrier = if (sip) |*x| x.carrier() else if (http) |h| h.carrier() else null;
    if (check) return checkFile(a, io, &cfg, carrier);

    const c = carrier orelse return fail(io, "callmcp: the file names no carrier: [callmcp] carrier = sip, or carrier = http://127.0.0.1:PORT for the stand-in (see scripts/carrier.py)\n", 1);
    var dir = Io.Dir.cwd().createDirPathOpen(io, cfg.state_path, .{}) catch |e|
        return fail(io, try std.fmt.allocPrint(a, "callmcp: can't open the state folder {s}: {s}\n", .{ cfg.state_path, @errorName(e) }), 1);
    defer dir.close(io);
    if (sip) |*x| x.dir = dir;
    // before the state folder is closed: signing out is written to the trace
    defer if (sip) |*x| x.leave();
    try server.run(init.gpa, io, &cfg, c, dir);
    return 0;
}

/// Where the two speech services are, and what goes to one that is not on
/// this machine.
fn speechNote(a: std.mem.Allocator, cfg: *const config.Config) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    const sp = cfg.speech;
    for ([_][]const u8{ sp.tts, sp.stt }, [_][]const u8{ "Text-to-speech", "Speech-to-text" }, [_][]const u8{ "every sentence spoken in a call is sent there as text", "what the other person says is sent there as sound" }) |url, what, leaves| {
        const here = !std.mem.startsWith(u8, url, "https://");
        try o.print(a, "{s}{s} at {s}: {s}{s}.", .{ if (o.items.len > 0) " " else "", what, url, if (here) "on this machine" else "NOT on this machine, ", if (here) "" else leaves });
    }
    return o.items;
}

/// The owner's own screen: numbers are theirs to see here.
fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, carrier: ?carrier_mod.Carrier) !u8 {
    var o: std.ArrayList(u8) = .empty;
    var bad = false;
    try o.print(a, "{d} contact{s}. ", .{ cfg.contacts.len, if (cfg.contacts.len == 1) "" else "s" });
    if (cfg.owner.len > 0 and cfg.callback.len > 0) {
        try o.print(a, "Every call opens with: \"{s}\"\n", .{try rules.opening(a, cfg.owner, cfg.callback)});
    } else {
        bad = true;
        try o.print(a, "No call can start: {s}.\n", .{server.no_owner});
    }
    // check writes nothing: a state folder that is not there yet is an empty one
    var dir: ?Io.Dir = Io.Dir.cwd().openDir(io, cfg.state_path, .{}) catch null;
    defer if (dir) |*x| x.close(io);
    const now: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    for (cfg.contacts) |*c| {
        const st: server.Standing = if (dir) |x| try server.standing(a, .{ .io = io, .dir = x }, c) else if (rules.neverCalled(c.number)) |why| .{ .never = why } else if (rules.plusOne(c.number) and !c.us_consent) .needs_consent else .ok;
        try o.print(a, "{s} ({s}): ", .{ c.name, c.number });
        switch (st) {
            .never => |why| try o.print(a, "never called: {s}\n", .{why}),
            .needs_consent => try o.appendSlice(a, "not called: a +1 number is called only with us_consent = yes, your statement that this person agreed to be called\n"),
            .blocked => try o.print(a, "not called: asked not to be called again (to undo, delete its line in {s})\n", .{state_mod.blocked_name}),
            .ok => {
                const n: u32 = if (dir) |x| (try (state_mod.State{ .io = io, .dir = x }).callsTo(a, c.number, now)).n else 0;
                try o.print(a, "may be called, after a person was asked; {d} of {d} calls in the last 30 days{s}\n", .{ n, state_mod.max_calls, if (rules.plusOne(c.number)) "; us_consent = yes is your statement that this person agreed" else "" });
            },
        }
    }
    if (cfg.guests == .ask) {
        const n: u32 = if (dir) |x| (try (state_mod.State{ .io = io, .dir = x }).guestCalls(a, now)).n else 0;
        try o.print(a, "Guests: a number that is not listed may be called (call_guest). It is a stranger's number, given by the agent: you are shown it and asked every time. Never a +1, emergency, short, premium-rate or blocked number; at most {d} guest calls in 24 hours ({d} used); not added to the contacts.\n", .{ cfg.guests_per_day, n });
    }
    try o.print(a, "State: {s} ({s}, {s})\n", .{ cfg.state_path, state_mod.log_name, state_mod.blocked_name });
    if (cfg.answer.on) {
        // check does not sign in: it changes nothing at the provider
        try o.print(a, "Calls coming in are answered: {s}. Every answered call opens with: \"{s}\"\n", .{ try server.answerRules(a, &cfg.answer), try rules.answering(a, if (cfg.answer.name) cfg.owner else null, cfg.answer.notes) });
    }
    if (carrier) |c| {
        if (c.about(a)) |what| {
            if (cfg.overSip()) try o.print(a, "The carrier is {s}\n", .{what}) else try o.print(a, "The carrier at {s} says it is: {s}\n", .{ cfg.carrier, what });
        } else |e| {
            bad = true;
            if (cfg.overSip()) try o.print(a, "The carrier (SIP, {s}): {s}\n", .{ cfg.sip.server, carrier_mod.problem(e) }) else try o.print(a, "The carrier at {s}: {s}\n", .{ cfg.carrier, carrier_mod.problem(e) });
        }
    } else {
        bad = true;
        try o.appendSlice(a, "The file names no carrier: [callmcp] carrier = sip, or carrier = http://127.0.0.1:PORT for the stand-in (see scripts/carrier.py)\n");
    }
    try out(io, o.items);
    return if (bad) 1 else 0;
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
    _ = @import("rules.zig");
    _ = @import("config.zig");
    _ = @import("carrier.zig");
    _ = @import("state.zig");
    _ = @import("server.zig");
    _ = @import("ini.zig");
    _ = @import("jv.zig");
    _ = @import("when.zig");
    _ = @import("ulaw.zig");
    _ = @import("wav.zig");
    _ = @import("rtp.zig");
    _ = @import("sdp.zig");
    _ = @import("digest.zig");
    _ = @import("sipmsg.zig");
    _ = @import("turns.zig");
    _ = @import("speech.zig");
    _ = @import("sip.zig");
    _ = @import("sock.zig");
    _ = @import("http.zig");
}
