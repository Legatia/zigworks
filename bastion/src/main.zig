//! bastion: stands between an agent and the MCP servers it uses.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Job = @import("job.zig").Job;
const policy = @import("policy.zig");
const state = @import("state.zig");
const journal = @import("journal.zig");
const gates = @import("gate.zig");
const wire = @import("wire.zig");
const usual = @import("usual.zig");
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;

const usage =
    \\bastion: stands between an agent and the MCP servers it uses.
    \\
    \\  bastion mcp NAME -- COMMAND [ARGS]
    \\                         Run an MCP server behind the gate: put this where the
    \\                         agent's settings have the server's own command
    \\  bastion yes CODE       At a terminal: allow the one call that waits under CODE
    \\  bastion pending        The calls that wait for your yes
    \\  bastion tools NAME     NAME's tools as bastion holds them: taken, changed, new
    \\  bastion pin NAME [TOOL...]
    \\                         At a terminal: take NAME's changed and new tools as they
    \\                         are now (all of them, or the named ones)
    \\  bastion usual NAME     What the agent usually asks of a server, where the
    \\                         rules keep that (unusual = ask)
    \\  bastion alarms         The calls that walked into a trap you set
    \\  bastion clear          At a terminal: clear the alarms, once you have looked
    \\  bastion watch          Stay and say what needs you as it happens: an alarm,
    \\                         a call that waits, a tool held back (Ctrl-C ends it)
    \\  bastion check          Read the rules file: what each server gets, or what is
    \\                         wrong in it
    \\  bastion version
    \\
    \\Files (another place with the variable in brackets):
    \\  rules  ~/.config/bastion/rules; on Windows %APPDATA%\bastion\rules [BASTION_RULES]
    \\  state  ~/.local/state/bastion; on Windows %LOCALAPPDATA%\bastion [BASTION_STATE]:
    \\         log.jsonl, each server's tools as you took them, the calls that wait,
    \\         the alarms, what is usual
    \\
;

const Exit = enum(u8) { ok = 0, failed = 1, usage = 2 };

const App = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,

    /// error.NoHomeDirectory: an agent may start its servers with few
    /// variables, and then nothing names the owner's folders.
    fn place(app: *App, override: []const u8, xdg: []const u8, win_var: []const u8, win_fallback: []const []const u8, fallback: []const []const u8, leaf: []const []const u8) ![]const u8 {
        if (app.env.get(override)) |p| if (p.len > 0) return p;
        var parts: std.ArrayList([]const u8) = .empty;
        if (is_windows) {
            if (app.env.get(win_var)) |v| {
                try parts.append(app.arena, v);
            } else {
                // the same folder by its usual place
                try parts.append(app.arena, app.env.get("USERPROFILE") orelse return error.NoHomeDirectory);
                try parts.appendSlice(app.arena, win_fallback);
            }
        } else if (app.env.get(xdg)) |x| {
            try parts.append(app.arena, x);
        } else {
            try parts.append(app.arena, app.env.get("HOME") orelse return error.NoHomeDirectory);
            try parts.appendSlice(app.arena, fallback);
        }
        try parts.append(app.arena, "bastion");
        try parts.appendSlice(app.arena, leaf);
        return std.fs.path.join(app.arena, parts.items);
    }

    fn rulesPath(app: *App) ![]const u8 {
        return app.place("BASTION_RULES", "XDG_CONFIG_HOME", "APPDATA", &.{ "AppData", "Roaming" }, &.{".config"}, &.{"rules"});
    }

    fn stateDir(app: *App) ![]const u8 {
        return app.place("BASTION_STATE", "XDG_STATE_HOME", "LOCALAPPDATA", &.{ "AppData", "Local" }, &.{ ".local", "state" }, &.{});
    }

    fn seconds(app: *App) i64 {
        return @intCast(@divFloor(Io.Clock.real.now(app.io).nanoseconds, std.time.ns_per_s));
    }

    /// The rules at `path`: none when there is no file; null after saying
    /// what is wrong.
    fn loadRules(app: *App, path: []const u8) !?policy.Rules {
        const body = Io.Dir.cwd().readFileAlloc(app.io, path, app.arena, .limited(4 << 20)) catch |e| switch (e) {
            error.FileNotFound => return policy.Rules{},
            else => {
                complain("can't read {s}: {s}", .{ path, @errorName(e) });
                return null;
            },
        };
        switch (try policy.parse(app.arena, body)) {
            .ok => |r| return r,
            .err => |p| {
                complain("{s}:{d}: {s}", .{ path, p.line, p.msg });
                return null;
            },
        }
    }

    /// Whether whoever answers sits at a terminal. The owner's yes is
    /// taken nowhere else: a program that runs bastion gives it a pipe.
    fn atTerminal(app: *App) bool {
        // the tests' own build only (-Dtest-seams): a pipe counts when told to
        if (build_options.test_seams) {
            if (app.env.get("BASTION_TEST_TERMINAL")) |v| if (eql(v, "1")) return true;
        }
        return Io.File.stdin().isTty(app.io) catch false;
    }

    fn out(app: *App, comptime fmt: []const u8, args: anytype) !void {
        try Io.File.stdout().writeStreamingAll(app.io, try std.fmt.allocPrint(app.arena, fmt, args));
    }

    /// `s` as the terminal may show it (wire.forScreen).
    fn plain(app: *App, s: []const u8) ![]const u8 {
        return wire.forScreen(app.arena, s);
    }
};

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const raw = init.minimal.args.toSlice(arena) catch return @backingInt(Exit.failed);
    const argv = arena.alloc([]const u8, raw.len) catch return @backingInt(Exit.failed);
    for (argv, raw) |*to, from| to.* = from;
    var app: App = .{ .gpa = std.heap.smp_allocator, .arena = arena, .io = init.io, .env = init.environ_map };
    const exit = run(&app, argv[@min(1, argv.len)..]) catch |e| blk: {
        if (e == error.NoHomeDirectory) {
            complain("nothing here names your home folder (a program may start this one with few variables). Name both places in its settings: BASTION_RULES (the rules file) and BASTION_STATE (a folder)", .{});
        } else complain("{s}", .{@errorName(e)});
        break :blk Exit.failed;
    };
    return @backingInt(exit);
}

fn run(app: *App, args: []const []const u8) !Exit {
    if (args.len == 0) {
        try app.out("{s}", .{usage});
        return .usage;
    }
    const cmd = args[0];
    const rest = args[1..];
    if (eql(cmd, "help") or eql(cmd, "--help") or eql(cmd, "-h")) {
        try app.out("{s}", .{usage});
        return .ok;
    }
    if (eql(cmd, "version") or eql(cmd, "--version")) {
        try app.out("bastion {s}\n", .{build_options.version});
        return .ok;
    }
    if (eql(cmd, "mcp")) return mcpCmd(app, rest);
    if (eql(cmd, "yes")) return yesCmd(app, rest);
    if (eql(cmd, "pending")) return pendingCmd(app, rest);
    if (eql(cmd, "tools")) return toolsCmd(app, rest);
    if (eql(cmd, "pin")) return pinCmd(app, rest);
    if (eql(cmd, "usual")) return usualCmd(app, rest);
    if (eql(cmd, "alarms")) return alarmsCmd(app, rest);
    if (eql(cmd, "clear")) return clearCmd(app, rest);
    if (eql(cmd, "watch")) return watchCmd(app, rest);
    if (eql(cmd, "check")) return checkCmd(app, rest);
    complain("unknown command: {s}\nSee `bastion help`.", .{cmd});
    return .usage;
}

// ---- bastion mcp ----

/// The longest line of either side; a longer one goes nowhere.
const max_line = 32 << 20;
/// How long the server has to end by itself once the agent is done.
const grace_ms = 5000;
/// Answers to the server that wait to be written, at most.
const max_late = 64;

fn mcpCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len < 3 or !eql(args[1], "--")) {
        complain("usage: bastion mcp NAME -- COMMAND [ARGS]", .{});
        return .usage;
    }
    const name = args[0];
    if (!policy.validName(name)) {
        complain("a server's name is made of a-z, 0-9, - and _, up to 32", .{});
        return .usage;
    }
    const cmd = args[2..];
    const rules_path = try app.rulesPath();
    const rules = (try app.loadRules(rules_path)) orelse return .failed;
    const none: policy.Server = .{ .name = name };
    const section = rules.find(name) orelse blk: {
        std.debug.print("bastion: {s} has no section in {s}: every call waits for your yes (bastion yes CODE)\n", .{ name, rules_path });
        break :blk &none;
    };
    const dir = try app.stateDir();
    var log = journal.Log.open(app.io, try std.fs.path.join(app.arena, &.{ dir, "log.jsonl" })) catch |e| {
        // no call goes unwritten: without the log there is no gate
        complain("can't open the log in {s}: {s}", .{ dir, @errorName(e) });
        return .failed;
    };
    var g = gates.Gate.init(app.gpa, app.io, name, section, dir) catch |e| {
        if (e == error.BadPins) {
            complain("{s}'s tools as you took them do not read ({s}). Remove that file to take them anew.", .{ name, state.Pins.pathOf(app.arena, dir, name) catch "" });
        } else complain("can't read {s}'s tools: {s}", .{ name, @errorName(e) });
        return .failed;
    };
    g.log = &log;
    g.notes = Io.File.stderr();
    if (section.unusual) {
        _ = usual.load(app.arena, app.io, dir, name) catch |e| {
            complain("what is usual of {s} does not read ({s}: {s}). Remove that file to begin anew.", .{ name, usual.pathOf(app.arena, dir, name) catch "", @errorName(e) });
            return .failed;
        };
    }

    if (!ownPipesKept()) {
        complain("can't keep this program's own input and output from the server, so it is not started", .{});
        return .failed;
    }
    // What the server starts ends with it: a job on Windows (it ends when
    // bastion does, too), a process group elsewhere.
    var job = Job.create();
    usualEndings(app);
    var child = std.process.spawn(app.io, .{
        .argv = cmd,
        // the variables bastion was given, and no other
        .environ_map = app.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .pgid = if (is_windows) null else 0,
        .start_suspended = is_windows,
        .create_no_window = true,
    }) catch |e| {
        complain("can't start {s}: {s}", .{ cmd[0], @errorName(e) });
        return .failed;
    };
    job.adopt(&child);
    if (!is_windows) endWithSignals(child.id.?);
    var p: Pump = .{ .io = app.io, .gpa = app.gpa, .gate = &g, .server_in = child.stdin.?, .pid = child.id.?, .job = &job };
    const server_out = child.stdout.?;
    // the pipes are the pump's: `wait` must not close them under it
    child.stdin = null;
    child.stdout = null;
    g.record(.{ .event = "start", .note = std.fs.path.basename(cmd[0]) });

    const agent_side = std.Thread.spawn(.{}, Pump.agentSide, .{&p}) catch |e| {
        p.end();
        complain("can't start a thread: {s}", .{@errorName(e)});
        return .failed;
    };
    agent_side.detach();
    eachLine(&p, server_out, Pump.serverLine);
    // the server's output has ended: it is over, or the agent's end will end it
    const term = child.wait(app.io) catch {
        p.end();
        std.process.exit(1);
    };
    p.exited.store(true, .release);
    // what the server started and left behind ends with it: on Windows
    // the job closes with this program, elsewhere its group is ended here
    if (!is_windows) {
        // a signal that comes from here on has no group left to end
        server_group.store(0, .release);
        std.posix.kill(-p.pid, .KILL) catch {};
    }
    std.process.exit(switch (term) {
        .exited => |c| c,
        else => 1,
    });
}

/// Elsewhere than Windows: an agent that is done with a server closes its
/// input and, when that was not enough, sends it a signal. bastion stands
/// where the server stood, so the signal comes to bastion alone, and the
/// server is in a group of its own. The signal ends that group; bastion
/// then ends as it does whenever the server has ended. A second signal
/// ends bastion on the spot. (Windows has no such signal: an agent ends
/// bastion outright there, and the job ends with it.)
var server_group: std.atomic.Value(i32) = .init(0);

fn endWithSignals(pid: std.posix.pid_t) void {
    server_group.store(pid, .release);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.RESETHAND,
    };
    for ([_]std.posix.SIG{ .TERM, .INT, .HUP }) |s| std.posix.sigaction(s, &act, null);
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    const pid = server_group.load(.acquire);
    if (pid > 0) std.posix.kill(-pid, .KILL) catch {};
}

/// Windows: a program gets every handle of its parent that may be handed
/// on, under the same number, and bastion's own input and output (the
/// agent's pipes) came to it that way. Handed on once more, a server could
/// write to the agent past the gate. So that is switched off for the two;
/// false when it can't be. Elsewhere a started program has only the pipes
/// made for it in their place.
fn ownPipesKept() bool {
    if (!is_windows) return true;
    for ([_]Io.File{ Io.File.stdin(), Io.File.stdout() }) |f| {
        if (!win.SetHandleInformation(f.handle, win.HANDLE_FLAG_INHERIT, 0).toBool()) return false;
    }
    return true;
}

/// Windows: an agent may start its servers with few variables, and
/// PATHEXT is often not among them (the MCP SDKs pass on a short list
/// without it). A command such as `node` or `npx` would then be looked
/// for under that exact name, and not found. So the search goes by the
/// usual endings; the server itself gets the variables bastion was given.
fn usualEndings(app: *App) void {
    if (!is_windows) return;
    if (app.env.get("PATHEXT") != null) return;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    _ = win.SetEnvironmentVariableW(L("PATHEXT"), L(".COM;.EXE;.BAT;.CMD"));
}

const win = struct {
    const HANDLE_FLAG_INHERIT: u32 = 1;
    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn SetHandleInformation(h: std.os.windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) std.os.windows.BOOL;
};

const Pump = struct {
    io: Io,
    gpa: std.mem.Allocator,
    gate: *gates.Gate,
    server_in: Io.File,
    pid: std.process.Child.Id,
    job: *Job,
    in_mutex: Io.Mutex = .init,
    in_open: bool = true,
    out_mutex: Io.Mutex = .init,
    exited: std.atomic.Value(bool) = .init(false),
    late: std.atomic.Value(u32) = .init(0),

    /// The agent's lines, until it is done; then the server's end.
    fn agentSide(p: *Pump) void {
        eachLine(p, Io.File.stdin(), agentLine);
        p.in_mutex.lockUncancelable(p.io);
        if (p.in_open) {
            p.server_in.close(p.io);
            p.in_open = false;
        }
        p.in_mutex.unlock(p.io);
        var waited: u32 = 0;
        while (waited < grace_ms and !p.exited.load(.acquire)) : (waited += 50) p.io.sleep(.fromMilliseconds(50), .awake) catch {};
        if (!p.exited.load(.acquire)) p.end();
    }

    /// Ends the server and everything it started.
    fn end(p: *Pump) void {
        if (is_windows) {
            p.job.kill(p.pid);
        } else {
            std.posix.kill(-p.pid, .KILL) catch {};
            std.posix.kill(p.pid, .KILL) catch {};
        }
    }

    fn agentLine(p: *Pump, line: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(p.gpa);
        defer arena_state.deinit();
        // a line that can't be judged goes nowhere
        const made = p.gate.fromAgent(arena_state.allocator(), line) catch return;
        if (made.to_server) |s| p.toServer(s);
        if (made.to_agent) |s| p.toAgent(s);
    }

    fn serverLine(p: *Pump, line: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(p.gpa);
        defer arena_state.deinit();
        const made = p.gate.fromServer(arena_state.allocator(), line) catch return;
        if (made.to_agent) |s| p.toAgent(s);
        // not from this thread: it goes on reading the server, which may
        // not be reading at this moment
        if (made.to_server) |s| p.later(s);
    }

    fn toServer(p: *Pump, s: []const u8) void {
        p.in_mutex.lockUncancelable(p.io);
        defer p.in_mutex.unlock(p.io);
        if (!p.in_open) return;
        p.server_in.writeStreamingAll(p.io, s) catch return;
        p.server_in.writeStreamingAll(p.io, "\n") catch return;
    }

    fn toAgent(p: *Pump, s: []const u8) void {
        p.out_mutex.lockUncancelable(p.io);
        defer p.out_mutex.unlock(p.io);
        const f = Io.File.stdout();
        f.writeStreamingAll(p.io, s) catch return p.gone();
        f.writeStreamingAll(p.io, "\n") catch return p.gone();
    }

    /// The agent no longer reads: there is nobody left to stand before.
    fn gone(p: *Pump) void {
        p.end();
        std.process.exit(1);
    }

    fn later(p: *Pump, s: []const u8) void {
        if (p.late.load(.acquire) >= max_late) return;
        const own = p.gpa.dupe(u8, s) catch return;
        _ = p.late.fetchAdd(1, .acq_rel);
        const th = std.Thread.spawn(.{}, lateWrite, .{ p, own }) catch {
            _ = p.late.fetchSub(1, .acq_rel);
            p.gpa.free(own);
            return;
        };
        th.detach();
    }

    fn lateWrite(p: *Pump, own: []u8) void {
        defer {
            p.gpa.free(own);
            _ = p.late.fetchSub(1, .acq_rel);
        }
        p.toServer(own);
    }
};

/// Hands each line of `from` to `handle` until `from` ends. A line longer
/// than `max_line` is handed to nobody.
fn eachLine(p: *Pump, from: Io.File, comptime handle: fn (*Pump, []const u8) void) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(p.gpa);
    var skipping = false;
    var idle: u32 = 0;
    var chunk: [64 << 10]u8 = undefined;
    while (true) {
        const got = from.readStreaming(p.io, &.{&chunk}) catch break;
        if (got == 0) {
            // not the end (that is an error here): a pipe may hand over
            // nothing now and then, but not for ever
            idle += 1;
            if (idle > 2000) break;
            p.io.sleep(.fromMilliseconds(1), .awake) catch {};
            continue;
        }
        idle = 0;
        var rest: []const u8 = chunk[0..got];
        while (true) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const part = rest[0 .. nl orelse rest.len];
            if (!skipping) {
                if (line.items.len + part.len > max_line) {
                    skipping = true;
                    line.clearAndFree(p.gpa);
                    p.gate.record(.{ .event = "dropped", .note = "a line longer than 32 MiB" });
                } else line.appendSlice(p.gpa, part) catch {
                    skipping = true;
                    line.clearAndFree(p.gpa);
                };
            }
            const at = nl orelse break;
            if (!skipping) handle(p, line.items);
            line.clearRetainingCapacity();
            skipping = false;
            rest = rest[at + 1 ..];
        }
    }
    // a last line without its line end
    if (!skipping and line.items.len > 0) handle(p, line.items);
}

// ---- the owner's commands ----

fn yesCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 1) {
        complain("usage: bastion yes CODE", .{});
        return .usage;
    }
    if (!app.atTerminal()) {
        complain("bastion yes is answered by you, at a terminal. Here its input is no terminal, so nothing was allowed.", .{});
        return .usage;
    }
    const dir = try app.stateDir();
    const x = (try state.find(app.arena, app.io, dir, args[0], app.seconds())) orelse {
        complain("no call waits under {s}. `bastion pending` lists those that do; a question is kept for an hour.", .{try app.plain(wire.cut(args[0], 40))});
        return .failed;
    };
    try app.out("{s}: {s}\n  {s}\n", .{ try app.plain(x.server), try app.plain(x.tool), try app.plain(x.arguments) });
    if (x.size > x.arguments.len) try app.out("  (the arguments are {d} bytes long; this is their beginning)\n", .{x.size});
    if (x.approved != null) {
        try app.out("It has your yes already.\n", .{});
        return .ok;
    }
    if (x.why) |why| try app.out("The rules allow this call. It waits here because {s}.\n", .{try app.plain(why)});
    if (state.alarmed(app.arena, app.io, dir)) try app.out("An alarm is open: read it first (bastion alarms).\n", .{});
    try app.out("Allow this one call? Type yes: ", .{});
    const answer = readLine(app, Io.File.stdin()) catch "";
    if (!eql(std.mem.trim(u8, answer, " \t\r\n"), "yes")) {
        try app.out("Not allowed.\n", .{});
        return .failed;
    }
    if ((try state.approve(app.arena, app.io, dir, x.code, app.seconds())) == null) {
        complain("the call no longer waits", .{});
        return .failed;
    }
    try app.out("Allowed, once: the agent can make this call again within ten minutes.\n", .{});
    return .ok;
}

fn pendingCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: bastion pending", .{});
        return .usage;
    }
    const dir = try app.stateDir();
    if (state.alarmed(app.arena, app.io, dir)) try app.out("An alarm is open (bastion alarms). Until you clear it, every call the rules allow waits for your yes.\n", .{});
    const list = try state.all(app.arena, app.io, dir, app.seconds());
    if (list.len == 0) {
        try app.out("No call waits for your yes.\n", .{});
        return .ok;
    }
    for (list) |x| {
        try app.out("{s}  {s}  {s}: {s}  {s}{s}\n", .{
            x.code,
            if (x.approved != null) "has your yes" else "waits",
            try app.plain(x.server),
            try app.plain(x.tool),
            try app.plain(wire.cut(x.arguments, 200)),
            if (x.why) |why| try std.fmt.allocPrint(app.arena, "  ({s})", .{try app.plain(why)}) else "",
        });
    }
    return .ok;
}

// ---- what is usual ----

fn usualCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 1) {
        complain("usage: bastion usual NAME", .{});
        return .usage;
    }
    const name = args[0];
    if (!policy.validName(name)) {
        complain("a server's name is made of a-z, 0-9, - and _, up to 32", .{});
        return .usage;
    }
    const dir = try app.stateDir();
    const path = try usual.pathOf(app.arena, dir, name);
    const book = usual.load(app.arena, app.io, dir, name) catch |e| {
        complain("what is usual of {s} does not read ({s}: {s}). Remove that file to begin anew.", .{ name, path, @errorName(e) });
        return .failed;
    };
    if (book.calls == 0) {
        try app.out("bastion has kept nothing of what the agent asks of {s}. It does where the server's section says unusual = ask.\n", .{name});
        return .ok;
    }
    if (book.learns()) {
        try app.out("{s}: {d} of the first {d} calls are taken in. Until all are, no call counts as unusual.\n", .{ name, book.calls, usual.learning });
    } else {
        try app.out("{s}: {d} calls are taken in. A call the rules allow that is unlike them waits for your yes, and with it is taken in too.\n", .{ name, book.calls });
    }
    for (book.tools) |tl| {
        try app.out("{s}\n", .{try app.plain(tl.name)});
        for (tl.keys) |k| {
            try app.out("  {s}: ", .{try app.plain(k.name)});
            if (k.free()) {
                try app.out("anything (its values kept differing, so a new one says nothing)\n", .{});
            } else if (k.shapes.len == 0) {
                try app.out("any number\n", .{});
            } else {
                for (k.shapes, 0..) |s, i| try app.out("{s}{s}", .{ if (i == 0) "" else ", ", if (s.len == 0) "(empty)" else try app.plain(s) });
                try app.out("\n", .{});
            }
        }
    }
    try app.out("Kept in {s}. Remove that file to begin anew.\n", .{path});
    return .ok;
}

// ---- the alarms ----

/// The open alarms as the owner reads them; how many there are, with the
/// files that do not read.
fn showAlarms(app: *App, dir: []const u8) !usize {
    const got = try state.alarms(app.arena, app.io, dir);
    var tb: [20]u8 = undefined;
    for (got.list) |x| {
        try app.out("ALARM  {s}  {s}: {s}  ({s})", .{ journal.isoTime(&tb, x.first), try app.plain(x.server), try app.plain(wire.cut(x.tool, 100)), try app.plain(x.what) });
        if (x.times > 1) try app.out(", tried {d} times, last {s}", .{ x.times, journal.isoTime(&tb, x.last) });
        try app.out("\n  {s}\n", .{try app.plain(x.arguments)});
        if (x.size > x.arguments.len) try app.out("  (the arguments are {d} bytes long; this is their beginning)\n", .{x.size});
    }
    if (got.unread > 0) try app.out("{d} {s} among the alarms {s} not read as one: it counts as an alarm all the same.\n", .{ got.unread, word(got.unread == 1, "file", "files"), word(got.unread == 1, "does", "do") });
    return got.list.len + got.unread;
}

fn alarmsCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: bastion alarms", .{});
        return .usage;
    }
    const n = try showAlarms(app, try app.stateDir());
    if (n == 0) {
        try app.out("No alarm is open.\n", .{});
        return .ok;
    }
    try app.out("Nothing was called. Until you clear {s} (bastion clear), every call the rules allow waits for your yes.\n", .{word(n == 1, "it", "them")});
    return .ok;
}

fn clearCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: bastion clear", .{});
        return .usage;
    }
    if (!app.atTerminal()) {
        complain("bastion clear is answered by you, at a terminal. Here its input is no terminal, so nothing was cleared.", .{});
        return .usage;
    }
    const dir = try app.stateDir();
    const n = try showAlarms(app, dir);
    if (n == 0) {
        try app.out("No alarm is open.\n", .{});
        return .ok;
    }
    try app.out("Clear {s}? Type yes: ", .{word(n == 1, "it", "them")});
    const answer = readLine(app, Io.File.stdin()) catch "";
    if (!eql(std.mem.trim(u8, answer, " \t\r\n"), "yes")) {
        try app.out("Not cleared.\n", .{});
        return .failed;
    }
    const gone = state.clear(app.arena, app.io, dir) catch |e| {
        complain("an alarm could not be removed ({s}): it stays open", .{@errorName(e)});
        return .failed;
    };
    // in the log, so that what was cleared when can be read later
    if (journal.Log.open(app.io, try std.fs.path.join(app.arena, &.{ dir, "log.jsonl" }))) |opened| {
        var log = opened;
        defer log.close(app.io);
        var tb: [20]u8 = undefined;
        log.write(app.io, app.gpa, .{ .time = journal.isoTime(&tb, app.seconds()), .event = "cleared", .note = try std.fmt.allocPrint(app.arena, "{d} {s}", .{ gone, word(gone == 1, "alarm", "alarms") }) });
    } else |_| {}
    try app.out("Cleared. The rules decide alone again.\n", .{});
    return .ok;
}

// ---- bastion watch ----

/// The most of the log that is read at a time.
const watch_chunk = 1 << 20;

/// Stays and says what needs the owner as it happens. An agent that
/// walked into a trap has no reason to pass the word on, so the word
/// comes from here: this reads the log as the gates write it.
fn watchCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: bastion watch", .{});
        return .usage;
    }
    const dir = try app.stateDir();
    const path = try std.fs.path.join(app.arena, &.{ dir, "log.jsonl" });
    // what is open already
    _ = try showAlarms(app, dir);
    for (try state.all(app.arena, app.io, dir, app.seconds())) |x| {
        if (x.approved == null) try app.out("waits  {s}  {s}: {s}   bastion yes {s}\n", .{ x.code, try app.plain(x.server), try app.plain(wire.cut(x.tool, 100)), x.code });
    }
    try app.out("Watching {s}. Ctrl-C ends it.\n", .{path});
    var at: u64 = logLength(app.io, path);
    var poll_state = std.heap.ArenaAllocator.init(app.gpa);
    defer poll_state.deinit();
    // a line that has begun and not ended yet
    var carry: std.ArrayList(u8) = .empty;
    defer carry.deinit(app.gpa);
    while (true) {
        app.io.sleep(.fromMilliseconds(300), .awake) catch return .ok;
        _ = poll_state.reset(.retain_capacity);
        const a = poll_state.allocator();
        const f = Io.Dir.cwd().openFile(app.io, path, .{}) catch continue;
        defer f.close(app.io);
        const len = f.length(app.io) catch continue;
        if (len < at) {
            // begun anew
            at = 0;
            carry.clearRetainingCapacity();
        }
        if (len == at) continue;
        const buf = try a.alloc(u8, @intCast(@min(len - at, watch_chunk)));
        const got = f.readPositionalAll(app.io, buf, at) catch continue;
        at += got;
        try carry.appendSlice(app.gpa, buf[0..got]);
        var rest: []const u8 = carry.items;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            if (try watched(a, rest[0..nl])) |line| Io.File.stdout().writeStreamingAll(app.io, line) catch return .ok;
            rest = rest[nl + 1 ..];
        }
        // a line longer than this is no line of the log
        if (rest.len > watch_chunk) rest = rest[rest.len..];
        const left = try a.dupe(u8, rest);
        carry.clearRetainingCapacity();
        try carry.appendSlice(app.gpa, left);
    }
}

fn logLength(io: Io, path: []const u8) u64 {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer f.close(io);
    return f.length(io) catch 0;
}

/// What a line of the log says to the owner who watches; null: nothing.
fn watched(a: std.mem.Allocator, line: []const u8) !?[]const u8 {
    const v = wire.parse(a, line) orelse return null;
    const event = wire.str(wire.get(v, "event")) orelse return null;
    const server = try wire.forScreen(a, wire.str(wire.get(v, "server")) orelse "");
    const tool = try wire.forScreen(a, wire.cut(wire.str(wire.get(v, "tool")) orelse "", 100));
    const time = try wire.forScreen(a, wire.str(wire.get(v, "time")) orelse "");
    const result = wire.str(wire.get(v, "result")) orelse "";
    const note: ?[]const u8 = if (wire.str(wire.get(v, "note"))) |n| try wire.forScreen(a, n) else null;
    if (eql(event, "alarm")) {
        return try std.fmt.allocPrint(a, "ALARM  {s}  {s}: {s}  ({s})   bastion alarms\n", .{ time, server, tool, note orelse "a trap" });
    }
    if (eql(event, "call") and eql(result, "asked")) {
        const code = try wire.forScreen(a, wire.str(wire.get(v, "code")) orelse return null);
        const why = if (note) |n| try std.fmt.allocPrint(a, "  ({s})", .{n}) else "";
        return try std.fmt.allocPrint(a, "waits  {s}  {s}: {s}{s}   bastion yes {s}\n", .{ code, server, tool, why, code });
    }
    if (eql(event, "held")) {
        return try std.fmt.allocPrint(a, "held   {s}: {s}  ({s})   bastion tools {s}\n", .{ server, tool, result, server });
    }
    return null;
}

/// What the owner reads of a tool: its description, or all of it when the
/// difference to `beside` is not in the description. As JSON writes it,
/// so that a line break in it is "\n" and can't pass for a line of
/// bastion's own.
fn told(app: *App, canon: []const u8, beside: ?[]const u8) ![]const u8 {
    const mine = wire.str(wire.get(wire.parse(app.arena, canon), "description")) orelse "";
    const theirs: ?[]const u8 = if (beside) |b| (wire.str(wire.get(wire.parse(app.arena, b), "description")) orelse "") else null;
    if (mine.len == 0 or (theirs != null and eql(theirs.?, mine))) return app.plain(wire.cut(canon, 4000));
    return app.plain(wire.cut(try wire.quoted(app.arena, mine), 4000));
}

fn showTool(app: *App, tl: state.Tool) !void {
    const mark: []const u8 = switch (tl.seen()) {
        .ok => "taken",
        .changed => "CHANGED",
        .new => "NEW",
    };
    try app.out("{s}  {s}\n", .{ try app.plain(tl.name), mark });
    const label: []const u8 = if (tl.offered != null) "taken:   " else "";
    if (tl.pinned) |x| try app.out("    {s}{s}\n", .{ label, try told(app, x, tl.offered) });
    if (tl.offered) |x| try app.out("    offered: {s}\n", .{try told(app, x, tl.pinned)});
}

fn loadPins(app: *App, name: []const u8) !?state.Pins {
    if (!policy.validName(name)) {
        complain("a server's name is made of a-z, 0-9, - and _, up to 32", .{});
        return null;
    }
    const dir = try app.stateDir();
    return state.Pins.load(app.gpa, app.io, dir, name) catch |e| {
        if (e == error.BadPins) {
            complain("{s}'s tools as you took them do not read ({s}). Remove that file to take them anew.", .{ name, state.Pins.pathOf(app.arena, dir, name) catch "" });
        } else complain("can't read {s}'s tools: {s}", .{ name, @errorName(e) });
        return null;
    };
}

fn toolsCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 1) {
        complain("usage: bastion tools NAME", .{});
        return .usage;
    }
    var pins = (try loadPins(app, args[0])) orelse return .failed;
    defer pins.deinit();
    if (pins.tools.items.len == 0) {
        try app.out("bastion has not seen {s}'s tools yet.\n", .{args[0]});
        return .ok;
    }
    for (pins.tools.items) |tl| try showTool(app, tl);
    return .ok;
}

fn pinCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len == 0) {
        complain("usage: bastion pin NAME [TOOL...]", .{});
        return .usage;
    }
    if (!app.atTerminal()) {
        complain("bastion pin is answered by you, at a terminal. Here its input is no terminal, so nothing was taken.", .{});
        return .usage;
    }
    const name = args[0];
    const wanted = args[1..];
    var pins = (try loadPins(app, name)) orelse return .failed;
    defer pins.deinit();
    var n: usize = 0;
    for (pins.tools.items) |tl| {
        if (tl.offered == null) continue;
        if (wanted.len > 0 and !among(wanted, tl.name)) continue;
        try showTool(app, tl);
        n += 1;
    }
    if (n == 0) {
        const which: []const u8 = if (wanted.len > 0) " under these names" else "";
        try app.out("Nothing of {s} is held back{s}.\n", .{ name, which });
        return .ok;
    }
    const what: []const u8 = if (n == 1) "it" else "them";
    try app.out("Take {s} as offered? Type yes: ", .{what});
    const answer = readLine(app, Io.File.stdin()) catch "";
    if (!eql(std.mem.trim(u8, answer, " \t\r\n"), "yes")) {
        try app.out("Not taken.\n", .{});
        return .failed;
    }
    _ = pins.accept(wanted);
    try pins.save(app.io, try app.stateDir(), name);
    try app.out("Taken. The agent sees {s} when it next asks {s} for its tools (a new session does).\n", .{ what, name });
    return .ok;
}

fn among(names: []const []const u8, name: []const u8) bool {
    for (names) |x| {
        if (eql(x, name)) return true;
    }
    return false;
}

fn checkCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 0) {
        complain("usage: bastion check", .{});
        return .usage;
    }
    const path = try app.rulesPath();
    const rules = (try app.loadRules(path)) orelse return .failed;
    // the two places, to name in an agent's settings where it starts its
    // servers without the variables these are found by
    try app.out("rules: {s}\nstate: {s}\n", .{ path, try app.stateDir() });
    if (rules.servers.len == 0) {
        try app.out("{s}: no server has a section. Every call of every server waits for your yes.\n", .{path});
        return .ok;
    }
    for (rules.servers) |s| {
        try app.out("{s}: {d} {s}, a call none of them names: {s}; the server's own questions to the model: {s}, to you: {s}; the log holds the arguments' {s}\n", .{
            s.name,
            s.lines.len,
            word(s.lines.len == 1, "line", "lines"),
            @tagName(s.default),
            word(s.sampling, "passed", "refused"),
            word(s.elicitation, "passed", "refused"),
            word(s.log_arguments, "text", "size and digest"),
        });
        var traps: usize = 0;
        for (s.lines) |l| traps += @intFromBool(l.action == .trap);
        if (s.unusual) try app.out("{s}: after its first {d} calls, a call the rules allow that is unlike them waits for your yes\n", .{ s.name, usual.learning });
        if (traps + s.decoys.len > 0) try app.out("{s}: {d} trap {s} and {d} {s}: a call that walks into one is refused and kept as an alarm\n", .{
            s.name,
            traps,
            word(traps == 1, "line", "lines"),
            s.decoys.len,
            word(s.decoys.len == 1, "decoy", "decoys"),
        });
    }
    return .ok;
}

test "what_the_log_says_to_the_owner_who_watches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = std.testing;
    try t.expectEqualStrings(
        "ALARM  2027-01-15T08:00:00Z  files: read_file  (line 6 of the rules)   bastion alarms\n",
        (try watched(a, "{\"time\":\"2027-01-15T08:00:00Z\",\"server\":\"files\",\"event\":\"alarm\",\"tool\":\"read_file\",\"result\":\"trapped\",\"rule\":6,\"note\":\"line 6 of the rules\"}")).?,
    );
    try t.expectEqualStrings(
        "waits  ABCDEF  files: write_file   bastion yes ABCDEF\n",
        (try watched(a, "{\"server\":\"files\",\"event\":\"call\",\"tool\":\"write_file\",\"result\":\"asked\",\"rule\":4,\"code\":\"ABCDEF\"}")).?,
    );
    try t.expectEqualStrings(
        "waits  ABCDEF  files: read_file  (an alarm is open)   bastion yes ABCDEF\n",
        (try watched(a, "{\"server\":\"files\",\"event\":\"call\",\"tool\":\"read_file\",\"result\":\"asked\",\"code\":\"ABCDEF\",\"note\":\"an alarm is open\"}")).?,
    );
    try t.expectEqualStrings(
        "held   files: echo  (changed)   bastion tools files\n",
        (try watched(a, "{\"server\":\"files\",\"event\":\"held\",\"tool\":\"echo\",\"result\":\"changed\"}")).?,
    );
    // what needs nobody, and what is no line of the log
    try t.expect((try watched(a, "{\"server\":\"files\",\"event\":\"call\",\"tool\":\"read_file\",\"result\":\"allowed\"}")) == null);
    try t.expect((try watched(a, "{\"server\":\"files\",\"event\":\"call\",\"tool\":\"x\",\"result\":\"asked\"}")) == null);
    try t.expect((try watched(a, "{\"server\":\"files\",\"event\":\"answer\",\"tool\":\"read_file\"}")) == null);
    try t.expect((try watched(a, "{\"cut")) == null);
    try t.expect((try watched(a, "[1,2]")) == null);
    // a name is another's text: what would move the cursor is shown, not done
    const moved = (try watched(a, "{\"server\":\"files\",\"event\":\"alarm\",\"tool\":\"x\\u001b[2Jy\",\"note\":\"a decoy tool\"}")).?;
    try t.expect(std.mem.indexOfScalar(u8, moved, 0x1b) == null);
}

fn readLine(app: *App, f: Io.File) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [512]u8 = undefined;
    while (buf.items.len < 64 * 1024) {
        const got = f.readStreaming(app.io, &.{&chunk}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (std.mem.indexOfScalar(u8, chunk[0..got], '\n')) |nl| {
            try buf.appendSlice(app.arena, chunk[0..nl]);
            break;
        }
        try buf.appendSlice(app.arena, chunk[0..got]);
    }
    return buf.items;
}

fn word(which: bool, yes: []const u8, no: []const u8) []const u8 {
    return if (which) yes else no;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn complain(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("bastion: " ++ fmt ++ "\n", args);
}

test {
    _ = @import("wire.zig");
    _ = @import("policy.zig");
    _ = @import("state.zig");
    _ = @import("journal.zig");
    _ = @import("gate.zig");
    _ = @import("usual.zig");
}
