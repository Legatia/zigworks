//! headrun: runs computer-use tasks on a deskmcp desktop (and headterm),
//! planned and judged by models. See docs/superpowers/specs/2026-12-20-headrun-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const store = @import("store.zig");
const jv = @import("jv.zig");
const model = @import("model.zig");
const tools = @import("tools.zig");
const runner = @import("runner.zig");
const drive = @import("drive.zig");

test {
    _ = @import("tools.zig");
    _ = @import("model.zig");
    _ = @import("plan.zig");
    _ = @import("prompts.zig");
    _ = @import("runner.zig");
    _ = @import("assess.zig");
    _ = @import("drive.zig");
}

pub const exit_ok: u8 = 0;
pub const exit_usage: u8 = 1;
pub const exit_refused: u8 = 2;
pub const exit_failed: u8 = 3;

const usage_text =
    "headrun run --target T [--id ID] [--approve-tools] [--unattended] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST | " ++
    "status ID | result ID | list | events ID [--after SEQ] [--limit N] | " ++
    "respond ID --request R (--approve | --deny | --answer TEXT) | resume ID [--max-steps N] [--max-turns N] [--max-requests N] | pause ID | stop ID | " ++
    "replan ID -- TEXT | verify ID | version | help";

/// Writes `value` as one JSON object and a newline.
pub fn out(w: *Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
}

fn usageError(w: *Io.Writer, why: []const u8) !u8 {
    try out(w, .{ .@"error" = why, .usage = usage_text });
    return exit_usage;
}

/// What a command needs from the process: the Io, allocators and the state folder.
pub const Ctx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    /// Lives as long as the command.
    arena: std.mem.Allocator,
    /// `$HEADRUN_HOME`; empty when neither it nor HOME is set.
    home: []const u8,
    /// The environment (model keys are read from it at request time); null
    /// in tests that start no runner.
    env_map: ?*const std.process.Environ.Map = null,

    fn db(c: Ctx) store.Store {
        return .{ .io = c.io, .gpa = c.gpa, .home = c.home };
    }
};

fn refused(w: *Io.Writer, why: []const u8) !u8 {
    try out(w, .{ .@"error" = why });
    return exit_refused;
}

/// Runs one command (`args` without the program name); returns the exit code.
pub fn dispatch(ctx: Ctx, args: []const []const u8, w: *Io.Writer) !u8 {
    if (args.len == 0) return usageError(w, "no command");
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try out(w, .{ .version = build_options.version });
        return exit_ok;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out(w, .{ .usage = usage_text });
        return exit_ok;
    }
    if (std.mem.eql(u8, cmd, "list")) {
        if (args.len != 1) return usageError(w, "list takes no arguments");
        return cmdList(ctx, w);
    }
    const with_id = [_][]const u8{ "status", "result", "events", "pause", "stop", "verify" };
    for (with_id) |c| if (std.mem.eql(u8, cmd, c)) {
        if (args.len < 2) return usageError(w, "this command needs a task ID");
        if (ctx.home.len == 0) return refused(w, "neither HEADRUN_HOME nor HOME is set");
        const id = args[1];
        if (!store.Store.validId(id)) return refused(w, "bad task id");
        const rest = args[2..];
        if (!std.mem.eql(u8, c, "events") and rest.len != 0) return usageError(w, "too many arguments");
        return taskCommand(ctx, c, id, rest, w) catch |e| switch (e) {
            error.NotFound => refused(w, "no such task"),
            error.BadTask => refused(w, "task.json is not readable"),
            error.Stale => refused(w, "the task changed meanwhile; try again"),
            error.BadMove => refused(w, "that state change is not allowed"),
            else => refused(w, try std.fmt.allocPrint(ctx.arena, "the task store failed: {s}", .{@errorName(e)})),
        };
    };
    const runners = [_][]const u8{ "run", "resume", "respond", "replan" };
    for (runners) |c| if (std.mem.eql(u8, cmd, c)) {
        if (ctx.home.len == 0) return refused(w, "neither HEADRUN_HOME nor HOME is set");
        const rest = args[1..];
        const r = if (std.mem.eql(u8, c, "run"))
            cmdRun(ctx, rest, w)
        else if (std.mem.eql(u8, c, "resume"))
            cmdResume(ctx, rest, w)
        else if (std.mem.eql(u8, c, "respond"))
            cmdRespond(ctx, rest, w)
        else
            cmdReplan(ctx, rest, w);
        return r catch |e| switch (e) {
            error.NotFound => refused(w, "no such task"),
            error.BadTask => refused(w, "task.json is not readable"),
            error.Stale => refused(w, "the task changed meanwhile; try again"),
            error.BadMove => refused(w, "that state change is not allowed"),
            error.Busy => refused(w, "a runner holds this task"),
            else => refused(w, try std.fmt.allocPrint(ctx.arena, "the task store failed: {s}", .{@errorName(e)})),
        };
    };
    return usageError(w, "unknown command");
}

fn hexStr(h: *const [64]u8) []const u8 {
    return h;
}

fn cmdList(ctx: Ctx, w: *Io.Writer) !u8 {
    if (ctx.home.len == 0) return refused(w, "neither HEADRUN_HOME nor HOME is set");
    const l = try ctx.db().list(ctx.arena);
    const Row = struct { id: []const u8, state: []const u8, updated: []const u8 };
    const rows = try ctx.arena.alloc(Row, l.len);
    for (l, rows) |e, *r| r.* = .{ .id = e.id, .state = @tagName(e.state), .updated = e.updated };
    try out(w, .{ .tasks = rows });
    return exit_ok;
}

fn taskCommand(ctx: Ctx, cmd: []const u8, id: []const u8, rest: []const []const u8, w: *Io.Writer) !u8 {
    const s = ctx.db();
    const a = ctx.arena;
    if (std.mem.eql(u8, cmd, "events")) return cmdEvents(ctx, id, rest, w);
    var t = try s.load(a, id);
    if (std.mem.eql(u8, cmd, "status")) {
        const Step = struct { id: []const u8, status: []const u8 };
        const steps = try a.alloc(Step, t.steps.len);
        for (t.steps, steps) |x, *o| o.* = .{ .id = x.id, .status = @tagName(x.status) };
        var open: ?struct { id: []const u8, kind: []const u8, step_id: []const u8, tool: []const u8, args_sha256: []const u8, text: []const u8 } = null;
        for (t.human) |*r| if (r.open) {
            open = .{ .id = r.id, .kind = @tagName(r.kind), .step_id = r.step_id, .tool = r.tool, .args_sha256 = hexStr(&r.args_sha256), .text = r.text };
            break;
        };
        try out(w, .{ .id = t.id, .state = @tagName(t.state), .revision = t.revision, .steps = steps, .open_request = open });
        return exit_ok;
    }
    if (std.mem.eql(u8, cmd, "result")) {
        if (t.result_json == null and t.failure == null) {
            try out(w, .{ .@"error" = "no result yet", .state = @tagName(t.state) });
            return exit_refused;
        }
        const result: ?jv.Value = if (t.result_json) |r| jv.parse(a, r) else null;
        try out(w, .{ .id = t.id, .state = @tagName(t.state), .result = result, .failure = t.failure });
        return exit_ok;
    }
    if (std.mem.eql(u8, cmd, "verify")) {
        const v = try s.verify(a, id);
        const art: ?[]const u8 = if (v.bad_artifact) |*h| hexStr(h) else null;
        try out(w, .{ .ok = v.ok, .bad_seq = v.bad_seq, .bad_artifact = art });
        return if (v.ok) exit_ok else exit_failed;
    }
    // pause, stop
    const want: store.Control = if (std.mem.eql(u8, cmd, "pause")) .pause else .stop;
    if (store.final(t.state)) {
        try out(w, .{ .@"error" = "the task has ended", .state = @tagName(t.state) });
        return exit_refused;
    }
    var lock = s.lock(id) catch |e| switch (e) {
        error.Busy => {
            // a runner holds it: it acts on the control file before its next model request
            try s.writeControl(id, want);
            try out(w, .{ .id = id, .control = @tagName(want), .state = @tagName(t.state) });
            return exit_ok;
        },
        else => return e,
    };
    defer lock.release();
    t = try s.load(a, id); // as it is now that nothing else runs
    if (store.final(t.state)) {
        try out(w, .{ .@"error" = "the task has ended", .state = @tagName(t.state) });
        return exit_refused;
    }
    const to: store.State = switch (want) {
        .stop => .stopped,
        .pause => if (t.state == .running or t.state == .planning) .paused else {
            try out(w, .{ .@"error" = "only a running or planning task can pause", .state = @tagName(t.state) });
            return exit_refused;
        },
    };
    t.state = to;
    try s.save(a, &t);
    _ = try s.event(a, id, if (want == .pause) "paused" else "stopped", "{}");
    try out(w, .{ .id = id, .state = @tagName(t.state), .revision = t.revision });
    return exit_ok;
}

fn cmdEvents(ctx: Ctx, id: []const u8, rest: []const []const u8, w: *Io.Writer) !u8 {
    var after: u64 = 0;
    var limit: u32 = 100;
    var i: usize = 0;
    while (i < rest.len) : (i += 2) {
        if (i + 1 >= rest.len) return usageError(w, "an option needs a value");
        if (std.mem.eql(u8, rest[i], "--after")) {
            after = std.fmt.parseInt(u64, rest[i + 1], 10) catch return usageError(w, "--after is a whole number");
        } else if (std.mem.eql(u8, rest[i], "--limit")) {
            limit = std.fmt.parseInt(u32, rest[i + 1], 10) catch return usageError(w, "--limit is a whole number");
        } else return usageError(w, "events takes --after SEQ and --limit N");
    }
    const s = ctx.db();
    _ = try s.load(ctx.arena, id);
    const lines = try s.events(ctx.arena, id, after, limit);
    const vals = try ctx.arena.alloc(jv.Value, lines.len);
    for (lines, vals) |l, *v| v.* = jv.parse(ctx.arena, l) orelse .null;
    try out(w, .{ .events = vals, .next = after + lines.len });
    return exit_ok;
}

// ---- run, resume, respond, replan ----

/// What a task runs with: the configuration, its target and their SHA-256.
const Setup = struct { cfg: config.Config, target: config.Target, sha: [64]u8 };
const SetupResult = union(enum) { ok: Setup, refused: []const u8 };

/// Reads `$HEADRUN_HOME/headrun.ini` (its text lives in the command's arena,
/// as the Config borrows it) and finds `target`.
fn loadSetup(ctx: Ctx, target: []const u8) !SetupResult {
    const a = ctx.arena;
    const path = try std.fs.path.join(a, &.{ ctx.home, "headrun.ini" });
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return .{ .refused = try std.fmt.allocPrint(a, "there is no {s}", .{path}) },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(a, "{s} cannot be read: {s}", .{ path, @errorName(e) }) },
    };
    const cfg = switch (config.parse(a, text)) {
        .ok => |c| c,
        .bad => |b| return .{ .refused = if (b.line == 0)
            try std.fmt.allocPrint(a, "headrun.ini: {s}", .{b.why})
        else
            try std.fmt.allocPrint(a, "headrun.ini line {d}: {s}", .{ b.line, b.why }) },
    };
    const t = config.target(cfg, target) orelse return .{ .refused = try std.fmt.allocPrint(a, "headrun.ini has no [target {s}]", .{target}) };
    return .{ .ok = .{ .cfg = cfg, .target = t, .sha = try config.configSha(a, cfg, t) } };
}

/// A runner's clients: the two models over HTTP (each request counted by
/// `runner.onRequest`) and the target's MCP servers.
const Live = struct {
    env: runner.Env,
    planner: model.Http,
    executor: model.Http,
    desktop: ?*tools.Mcp = null,
    terminal: ?*tools.Mcp = null,
    ctx: Ctx,
    target: config.Target,
    /// The environment the target's servers start with (`serverEnv`).
    server_env: *const std.process.Environ.Map,

    fn init(l: *Live, ctx: Ctx, env_map: *const std.process.Environ.Map, server_env: *const std.process.Environ.Map, db: *store.Store, setup: Setup) void {
        l.* = .{
            .env = .{
                .io = ctx.io,
                .gpa = ctx.gpa,
                .store = db,
                .planner = undefined,
                .executor = undefined,
                .servers = .{},
                .desk = setup.target.desk,
                .revive = .{ .ctx = l, .func = reviveImpl },
                .planner_max_tokens = setup.cfg.planner.max_tokens,
                .executor_max_tokens = setup.cfg.executor.max_tokens,
                .model_message = .{ .ctx = l, .func = modelMessageImpl },
            },
            .planner = model.Http.init(ctx.io, ctx.gpa, setup.cfg.planner, env_map, runner.onRequest, &l.env),
            .executor = model.Http.init(ctx.io, ctx.gpa, setup.cfg.executor, env_map, runner.onRequest, &l.env),
            .ctx = ctx,
            .target = setup.target,
            .server_env = server_env,
        };
        l.env.planner = l.planner.client();
        l.env.executor = l.executor.client();
    }

    fn modelMessageImpl(ctx: *anyopaque) ?[]const u8 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        return l.modelMessage();
    }

    /// A server that got no answer once (a broken pipe, a timeout) or whose
    /// output ended is dead: it is closed and started again from the
    /// target's command line (the runner calls this at a step's start only).
    fn reviveImpl(ctx: *anyopaque, env: *runner.Env, profile: []const u8) runner.Revived {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const desktop = std.mem.eql(u8, profile, "desktop");
        if (!desktop and !std.mem.eql(u8, profile, "terminal")) return .alive;
        const slot = if (desktop) &l.desktop else &l.terminal;
        const m = slot.* orelse return .alive;
        if (!m.dead and !m.eof.load(.acquire)) return .alive;
        m.server().close();
        slot.* = null;
        const cmd = (if (desktop) l.target.desktop else l.target.terminal) orelse return .failed;
        const fresh = tools.startMcp(l.ctx.io, l.ctx.gpa, cmd, l.server_env) catch {
            if (desktop) env.servers.desktop = null else env.servers.terminal = null;
            return .failed;
        };
        slot.* = fresh;
        if (desktop) env.servers.desktop = fresh.server() else env.servers.terminal = fresh.server();
        return .restarted;
    }

    /// Starts the target's servers; the name of one that did not start, or null.
    fn startServers(l: *Live, ctx: Ctx, setup: Setup) ?[]const u8 {
        if (setup.target.desktop) |cmd| {
            l.desktop = tools.startMcp(ctx.io, ctx.gpa, cmd, l.server_env) catch return "desktop";
            l.env.servers.desktop = l.desktop.?.server();
        }
        if (setup.target.terminal) |cmd| {
            l.terminal = tools.startMcp(ctx.io, ctx.gpa, cmd, l.server_env) catch return "terminal";
            l.env.servers.terminal = l.terminal.?.server();
        }
        return null;
    }

    fn close(l: *Live) void {
        if (l.desktop) |m| m.server().close();
        if (l.terminal) |m| m.server().close();
        l.desktop = null;
        l.terminal = null;
    }

    /// The provider's words for the last failed request, without the key.
    fn modelMessage(l: *const Live) ?[]const u8 {
        if (l.planner.message().len > 0) return l.planner.message();
        if (l.executor.message().len > 0) return l.executor.message();
        return null;
    }
};

/// Our environment without the variables that hold the model keys: what
/// the target's servers get (headterm hands its environment on to the
/// programs it runs, where a terminal step could read it).
fn serverEnv(a: std.mem.Allocator, env_map: *const std.process.Environ.Map, cfg: config.Config) !std.process.Environ.Map {
    var m = try env_map.clone(a);
    _ = m.swapRemove(cfg.planner.key_env);
    _ = m.swapRemove(cfg.executor.key_env);
    return m;
}

/// Starts a runner's clients; on failure prints why and gives the exit
/// code. A model key that is not set (or empty) is refused before anything
/// starts or is written.
fn startLive(ctx: Ctx, l: *Live, db: *store.Store, setup: Setup, w: *Io.Writer) !?u8 {
    const env_map = ctx.env_map orelse return try refused(w, "no environment to read model keys from");
    for ([_][]const u8{ setup.cfg.planner.key_env, setup.cfg.executor.key_env }) |k| {
        const v = env_map.get(k) orelse "";
        if (v.len == 0) return try refused(w, try std.fmt.allocPrint(ctx.arena, "the model key variable {s} is not set or is empty", .{k}));
    }
    const server_env = try ctx.arena.create(std.process.Environ.Map);
    server_env.* = try serverEnv(ctx.arena, env_map, setup.cfg);
    l.init(ctx, env_map, server_env, db, setup);
    if (l.startServers(ctx, setup)) |which| {
        l.close();
        try out(w, .{ .@"error" = try std.fmt.allocPrint(ctx.arena, "the target's {s} server did not start", .{which}) });
        return exit_failed;
    }
    return null;
}

const OpenRequest = struct {
    id: []const u8,
    kind: []const u8,
    step_id: []const u8,
    call_id: []const u8,
    tool: []const u8,
    args: ?jv.Value,
    args_sha256: []const u8,
    frame: []const u8,
    text: []const u8,
};

fn openRequest(a: std.mem.Allocator, t: *const store.Task) ?OpenRequest {
    for (t.human) |*r| if (r.open) return .{
        .id = r.id,
        .kind = @tagName(r.kind),
        .step_id = r.step_id,
        .call_id = r.call_id,
        .tool = r.tool,
        .args = jv.parse(a, r.args_redacted_json),
        .args_sha256 = hexStr(&r.args_sha256),
        .frame = r.frame,
        .text = r.text,
    };
    return null;
}

/// Where a runner left the task: exit 3 when it failed, else 0. The
/// provider's words come along when a model error failed it, or when the
/// model did not answer and it paused.
fn report(ctx: Ctx, w: *Io.Writer, t: *const store.Task, live: *const Live) !u8 {
    const result: ?jv.Value = if (t.result_json) |r| jv.parse(ctx.arena, r) else null;
    const failed = t.state == .failed;
    const model_failed = failed and t.failure != null and std.mem.startsWith(u8, t.failure.?, "model_error");
    const msg: ?[]const u8 = if (model_failed or t.state == .paused) live.modelMessage() else null;
    try out(w, .{
        .id = t.id,
        .state = @tagName(t.state),
        .failure = t.failure,
        .open_request = openRequest(ctx.arena, t),
        .result = result,
        .model_message = msg,
    });
    return if (failed) exit_failed else exit_ok;
}

/// The runner stopped on an error of its own (the store, memory): the task
/// is left as it was saved; `resume` recovers it.
fn stoppedOut(w: *Io.Writer, id: []const u8, e: anyerror) !u8 {
    try out(w, .{ .id = id, .@"error" = "the runner stopped", .reason = @errorName(e) });
    return exit_failed;
}

const LimitFlag = enum { ok, bad_value, not_a_limit };

fn limitFlag(l: *store.Limits, name: []const u8, value: []const u8) LimitFlag {
    const n = std.fmt.parseInt(u32, value, 10) catch return .bad_value;
    if (n == 0) return .bad_value;
    if (std.mem.eql(u8, name, "--max-steps")) {
        l.max_steps = n;
    } else if (std.mem.eql(u8, name, "--max-turns")) {
        l.max_turns = n;
    } else if (std.mem.eql(u8, name, "--max-requests")) {
        l.max_requests = n;
    } else return .not_a_limit;
    return .ok;
}

fn isLimit(name: []const u8) bool {
    return std.mem.eql(u8, name, "--max-steps") or std.mem.eql(u8, name, "--max-turns") or std.mem.eql(u8, name, "--max-requests");
}

fn cmdRun(ctx: Ctx, args: []const []const u8, w: *Io.Writer) !u8 {
    const a = ctx.arena;
    var target: ?[]const u8 = null;
    var id: ?[]const u8 = null;
    var approve = false;
    var unattended = false;
    var limits: store.Limits = .{};
    var request: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--")) {
            request = try std.mem.join(a, " ", args[i + 1 ..]);
            break;
        } else if (std.mem.eql(u8, x, "--approve-tools")) {
            approve = true;
        } else if (std.mem.eql(u8, x, "--unattended")) {
            unattended = true;
        } else if (std.mem.eql(u8, x, "--target") or std.mem.eql(u8, x, "--id") or isLimit(x)) {
            if (i + 1 >= args.len) return usageError(w, "an option needs a value");
            i += 1;
            if (std.mem.eql(u8, x, "--target")) {
                target = args[i];
            } else if (std.mem.eql(u8, x, "--id")) {
                id = args[i];
            } else if (limitFlag(&limits, x, args[i]) != .ok) return usageError(w, "--max-steps, --max-turns and --max-requests take a whole number of at least 1");
        } else return usageError(w, "run takes --target T [--id ID] [--approve-tools] [--unattended] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST");
    }
    const tname = target orelse return usageError(w, "run needs --target T");
    const req = request orelse return usageError(w, "run needs -- REQUEST");
    if (std.mem.trim(u8, req, " \t\r\n").len == 0) return usageError(w, "the request is empty");
    const setup = switch (try loadSetup(ctx, tname)) {
        .ok => |x| x,
        .refused => |why| return refused(w, why),
    };
    var db = ctx.db();
    const tid = id orelse try db.newId(a);
    if (!store.Store.validId(tid)) return refused(w, "bad task id");
    if (db.load(a, tid)) |_| return refused(w, "a task with this id exists") else |e| if (e != error.NotFound) return e;

    var live: Live = undefined;
    if (try startLive(ctx, &live, &db, setup, w)) |code| return code;
    var t: store.Task = .{
        .id = tid,
        .request = req,
        .target = tname,
        .approve_tools = approve,
        .unattended = unattended,
        .config_sha = setup.sha,
        .limits = limits,
    };
    db.create(a, &t) catch |e| {
        live.close();
        return switch (e) {
            error.Exists => refused(w, "a task with this id exists"),
            else => e,
        };
    };
    // the lock right after the folder exists, held until the servers are gone
    var lock = db.lock(tid) catch |e| {
        live.close();
        return e;
    };
    defer lock.release();
    defer live.close(); // runs before the release
    drive.drive(&live.env, a, &t) catch |e| return stoppedOut(w, tid, e);
    return report(ctx, w, &t, &live);
}

fn cmdResume(ctx: Ctx, args: []const []const u8, w: *Io.Writer) !u8 {
    const a = ctx.arena;
    if (args.len < 1) return usageError(w, "resume needs a task ID");
    const id = args[0];
    if (!store.Store.validId(id)) return refused(w, "bad task id");
    var db = ctx.db();
    var t = try db.load(a, id);
    var limits = t.limits;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len or !isLimit(args[i])) return usageError(w, "resume takes ID [--max-steps N] [--max-turns N] [--max-requests N]");
        if (limitFlag(&limits, args[i], args[i + 1]) != .ok) return usageError(w, "--max-steps, --max-turns and --max-requests take a whole number of at least 1");
    }
    if (store.final(t.state)) {
        try out(w, .{ .@"error" = "the task has ended", .state = @tagName(t.state) });
        return exit_refused;
    }
    const setup = switch (try loadSetup(ctx, t.target)) {
        .ok => |x| x,
        .refused => |why| return refused(w, why),
    };
    if (!std.mem.eql(u8, &setup.sha, &t.config_sha)) return refused(w, "the configuration changed since the task was made (models or target)");
    var lock = try db.lock(id);
    defer lock.release();
    t = try db.load(a, id); // as it is now that nothing else runs
    if (drive.needsAnswer(&t) != null) {
        try out(w, .{ .@"error" = "the open request has no answer yet: respond first", .open_request = openRequest(a, &t) });
        return exit_refused;
    }
    var live: Live = undefined;
    if (try startLive(ctx, &live, &db, setup, w)) |code| return code;
    defer live.close();
    drive.resumeTask(&live.env, a, &t, setup.sha, limits) catch |e| switch (e) {
        error.Final => return refused(w, "the task has ended"),
        error.ConfigChanged => return refused(w, "the configuration changed since the task was made (models or target)"),
        error.NotAnswered => return refused(w, "the open request has no answer yet: respond first"),
        else => return stoppedOut(w, id, e),
    };
    return report(ctx, w, &t, &live);
}

fn cmdRespond(ctx: Ctx, args: []const []const u8, w: *Io.Writer) !u8 {
    const a = ctx.arena;
    if (args.len < 1) return usageError(w, "respond needs a task ID");
    const id = args[0];
    var req: ?[]const u8 = null;
    var answer: ?drive.Response = null;
    var i: usize = 1;
    const shape = "respond takes ID --request R and one of --approve, --deny, --answer TEXT";
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (std.mem.eql(u8, x, "--request") or std.mem.eql(u8, x, "--answer")) {
            if (i + 1 >= args.len) return usageError(w, shape);
            i += 1;
            if (std.mem.eql(u8, x, "--request")) {
                req = args[i];
                continue;
            }
            if (answer != null) return usageError(w, shape);
            answer = .{ .text = args[i] };
        } else if (std.mem.eql(u8, x, "--approve") or std.mem.eql(u8, x, "--deny")) {
            if (answer != null) return usageError(w, shape);
            answer = if (std.mem.eql(u8, x, "--approve")) .approve else .deny;
        } else return usageError(w, shape);
    }
    const rid = req orelse return usageError(w, shape);
    const ans = answer orelse return usageError(w, shape);
    if (!store.Store.validId(id)) return refused(w, "bad task id");
    var db = ctx.db();
    _ = try db.load(a, id);
    var lock = try db.lock(id);
    defer lock.release();
    var t = try db.load(a, id);
    // respond writes the answer only; nothing runs
    var env: runner.Env = .{ .io = ctx.io, .gpa = ctx.gpa, .store = &db, .planner = undefined, .executor = undefined, .servers = .{} };
    drive.respond(&env, a, &t, rid, ans) catch |e| switch (e) {
        error.NotOpen => return refused(w, "that request is not open, or it has an answer already"),
        error.WrongKind => return refused(w, "an approval takes --approve or --deny; any other request takes --answer TEXT (not empty)"),
        else => return e,
    };
    try out(w, .{ .id = id, .request = rid, .answer = @tagName(ans), .state = @tagName(t.state) });
    return exit_ok;
}

fn cmdReplan(ctx: Ctx, args: []const []const u8, w: *Io.Writer) !u8 {
    const a = ctx.arena;
    if (args.len < 3 or !std.mem.eql(u8, args[1], "--")) return usageError(w, "replan takes ID -- TEXT");
    const id = args[0];
    const text = try std.mem.join(a, " ", args[2..]);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return usageError(w, "the text is empty");
    if (!store.Store.validId(id)) return refused(w, "bad task id");
    var db = ctx.db();
    _ = try db.load(a, id);
    var lock = db.lock(id) catch |e| switch (e) {
        error.Busy => return refused(w, "a runner holds this task: pause it, then replan"),
        else => return e,
    };
    defer lock.release();
    var t = try db.load(a, id);
    if (store.final(t.state)) {
        try out(w, .{ .@"error" = "the task has ended", .state = @tagName(t.state) });
        return exit_refused;
    }
    t.replan_text = if (t.replan_text) |old| try std.fmt.allocPrint(a, "{s}\n{s}", .{ old, text }) else text;
    try db.save(a, &t);
    _ = try db.event(a, id, "replan_asked", try std.fmt.allocPrint(a, "{{\"text\":{s}}}", .{try runner.jsonString(a, text)}));
    try out(w, .{ .id = id, .state = @tagName(t.state), .replan = "pending: the next resume replans" });
    return exit_ok;
}

/// `dispatch`, with any error it lets out printed as one JSON object (exit 3).
fn entry(ctx: Ctx, args: []const []const u8, w: *Io.Writer) u8 {
    return dispatch(ctx, args, w) catch |e| fatal(w, e);
}

fn fatal(w: *Io.Writer, e: anyerror) u8 {
    out(w, .{ .@"error" = @errorName(e) }) catch {};
    return exit_failed;
}

fn probe() void {}

/// Whether `io` runs work concurrently (the MCP reader thread and the model
/// request deadline need it).
fn concurrencyWorks(io: Io) bool {
    var f = io.concurrent(probe, .{}) catch return false;
    f.await(io);
    return true;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    // thread-safe: the MCP client reads on a thread of its own
    const gpa = std.heap.smp_allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .argv0 = .init(init.args), .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var buf: [4096]u8 = undefined;
    // streaming: appended to a file stdout is redirected to, never written at offset 0
    var fw = Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    const code = mainInner(init, io, gpa, arena_state.allocator(), w) catch |e| fatal(w, e);
    w.flush() catch {};
    return code;
}

fn mainInner(init: std.process.Init.Minimal, io: Io, gpa: std.mem.Allocator, a: std.mem.Allocator, w: *Io.Writer) !u8 {
    if (!concurrencyWorks(io)) {
        try out(w, .{ .@"error" = "this system runs no work concurrently (threads); headrun needs it" });
        return exit_failed;
    }
    const env_map = try a.create(std.process.Environ.Map);
    env_map.* = try init.environ.createMap(a);
    const args = try init.args.toSlice(a);
    const home = config.home(a, env_map) catch "";
    const ctx: Ctx = .{ .io = io, .gpa = gpa, .arena = a, .home = home, .env_map = env_map };
    return entry(ctx, args[1..], w);
}

fn runIn(home: []const u8, args: []const []const u8, code: *u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer aw.deinit();
    const ctx: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = arena.allocator(), .home = home };
    code.* = try dispatch(ctx, args, &aw.writer);
    return aw.toOwnedSlice();
}

fn runCapture(args: []const []const u8, code: *u8) ![]u8 {
    return runIn("", args, code);
}

test "version_prints_one_json_object" {
    var code: u8 = 99;
    const s = try runCapture(&.{"version"}, &code);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqual(exit_ok, code);
    try std.testing.expectEqualStrings("{\"version\":\"0.1.0-dev\"}\n", s);
}

test "a_missing_or_unknown_command_is_a_usage_error_in_json" {
    for ([_][]const []const u8{ &.{}, &.{"frobnicate"} }) |args| {
        var code: u8 = 99;
        const s = try runCapture(args, &code);
        defer std.testing.allocator.free(s);
        try std.testing.expectEqual(exit_usage, code);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, s, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("error") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\n"));
    }
}

test {
    _ = @import("jv.zig");
    _ = @import("ini.zig");
    _ = @import("config.zig");
    _ = @import("store.zig");
}

const Home = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    fn init(h: *Home) !void {
        h.tmp = std.testing.tmpDir(.{});
        h.arena = .init(std.testing.allocator);
        h.path = try h.tmp.dir.realPathFileAlloc(std.testing.io, ".", h.arena.allocator());
    }
    fn deinit(h: *Home) void {
        h.arena.deinit();
        h.tmp.cleanup();
    }
    fn db(h: *Home) store.Store {
        return .{ .io = std.testing.io, .gpa = std.testing.allocator, .home = h.path, .now_s = 1_000_000_000 };
    }
};

fn expectJson(want: []const u8, got: []const u8) !void {
    try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, got, "\n"));
}

test "a_bad_task_id_is_refused_with_exit_2_and_nothing_is_written" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    for ([_][]const u8{ "status", "result", "events", "pause", "stop", "verify" }) |c| {
        for ([_][]const u8{ "../x", "a/b", "", "-x" }) |id| {
            var code: u8 = 99;
            const s = try runIn(h.path, &.{ c, id }, &code);
            defer std.testing.allocator.free(s);
            try std.testing.expectEqual(exit_refused, code);
            try expectJson("{\"error\":\"bad task id\"}", s);
        }
    }
    var d = try h.tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer d.close(std.testing.io);
    var it = d.iterate();
    try std.testing.expect((try it.next(std.testing.io)) == null);
}

test "status_result_list_events_read_the_store" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try s.create(a, &t);
    _ = try s.event(a, "t1", "note", "{\"n\":1}");

    var code: u8 = 99;
    var o = try runIn(h.path, &.{ "status", "t1" }, &code);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"id\":\"t1\",\"state\":\"planning\",\"revision\":1,\"steps\":[],\"open_request\":null}", o);
    std.testing.allocator.free(o);

    o = try runIn(h.path, &.{ "result", "t1" }, &code);
    try std.testing.expectEqual(exit_refused, code);
    std.testing.allocator.free(o);
    t.result_json = "{\"answer\":42}";
    try s.save(a, &t);
    o = try runIn(h.path, &.{ "result", "t1" }, &code);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"id\":\"t1\",\"state\":\"planning\",\"result\":{\"answer\":42},\"failure\":null}", o);
    std.testing.allocator.free(o);

    o = try runIn(h.path, &.{"list"}, &code);
    try expectJson("{\"tasks\":[{\"id\":\"t1\",\"state\":\"planning\",\"updated\":\"2001-09-09T01:46:40Z\"}]}", o);
    std.testing.allocator.free(o);

    o = try runIn(h.path, &.{ "events", "t1", "--after", "1", "--limit", "5" }, &code);
    defer std.testing.allocator.free(o);
    try std.testing.expect(std.mem.startsWith(u8, o, "{\"events\":[{\"seq\":2,\"time\":\"2001-09-09T01:46:40Z\",\"kind\":\"note\",\"data\":{\"n\":1},\"prev\":\""));
    try std.testing.expect(std.mem.endsWith(u8, o, "}],\"next\":2}\n"));

    var c2: u8 = 99;
    const none = try runIn(h.path, &.{ "status", "nope" }, &c2);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(exit_refused, c2);
    try expectJson("{\"error\":\"no such task\"}", none);
}

test "pause_and_stop_move_a_task_with_no_runner_and_refuse_a_final_one" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try s.create(a, &t);
    var code: u8 = 99;
    var o = try runIn(h.path, &.{ "pause", "t1" }, &code);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"id\":\"t1\",\"state\":\"paused\",\"revision\":2}", o);
    std.testing.allocator.free(o);
    o = try runIn(h.path, &.{ "pause", "t1" }, &code); // already paused
    try std.testing.expectEqual(exit_refused, code);
    std.testing.allocator.free(o);
    o = try runIn(h.path, &.{ "stop", "t1" }, &code);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"id\":\"t1\",\"state\":\"stopped\",\"revision\":3}", o);
    std.testing.allocator.free(o);
    o = try runIn(h.path, &.{ "stop", "t1" }, &code);
    try std.testing.expectEqual(exit_refused, code);
    std.testing.allocator.free(o);
    o = try runIn(h.path, &.{ "verify", "t1" }, &code);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"ok\":true,\"bad_seq\":null,\"bad_artifact\":null}", o);
    std.testing.allocator.free(o);
}

test "pause_with_a_runner_writes_the_control_file" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try s.create(a, &t);
    var l = try s.lock("t1");
    defer l.release();
    var code: u8 = 99;
    const o = try runIn(h.path, &.{ "pause", "t1" }, &code);
    defer std.testing.allocator.free(o);
    try std.testing.expectEqual(exit_ok, code);
    try expectJson("{\"id\":\"t1\",\"control\":\"pause\",\"state\":\"planning\"}", o);
    try std.testing.expectEqual(store.Control.pause, s.takeControl("t1").?);
    try std.testing.expectEqual(store.State.planning, (try s.load(a, "t1")).state);
}

test "a_store_error_in_pause_is_one_json_object_with_exit_2" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try s.create(a, &t);
    // events.jsonl becomes a folder: appending the `paused` event fails
    const ev = try std.fs.path.join(a, &.{ h.path, "tasks", "t1", "events.jsonl" });
    try Io.Dir.cwd().deleteFile(std.testing.io, ev);
    try Io.Dir.cwd().createDir(std.testing.io, ev, .default_dir);
    var code: u8 = 99;
    const o = try runIn(h.path, &.{ "pause", "t1" }, &code);
    defer std.testing.allocator.free(o);
    try std.testing.expectEqual(exit_refused, code);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "\n"));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, o, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("error") != null);
}

fn writeHome(h: *Home, name: []const u8, text: []const u8) !void {
    const p = try std.fs.path.join(h.arena.allocator(), &.{ h.path, name });
    try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = p, .data = text });
}

fn expectCode(h: *Home, want: u8, args: []const []const u8) ![]u8 {
    var code: u8 = 99;
    const o = try runIn(h.path, args, &code);
    errdefer std.testing.allocator.free(o);
    if (code != want) {
        std.debug.print("{s}: exit {d}, wanted {d}: {s}", .{ args[0], code, want, o });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "\n"));
    return o;
}

test "respond_and_replan_from_the_command_line" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try s.create(a, &t);
    t.human = try a.dupe(store.Request, &.{.{ .id = "req-1", .kind = .approval, .step_id = "s1", .call_id = "c1" }});
    t.state = .awaiting_input;
    try s.save(a, &t);

    var o = try expectCode(&h, exit_ok, &.{ "respond", "t1", "--request", "req-1", "--approve" });
    try expectJson("{\"id\":\"t1\",\"request\":\"req-1\",\"answer\":\"approve\",\"state\":\"awaiting_input\"}", o);
    std.testing.allocator.free(o);
    const rev = (try s.load(a, "t1")).revision;
    // the same answer again, or another kind of answer: refused, nothing written
    o = try expectCode(&h, exit_refused, &.{ "respond", "t1", "--request", "req-1", "--approve" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_refused, &.{ "respond", "t1", "--request", "req-1", "--answer", "yes" });
    std.testing.allocator.free(o);
    try std.testing.expectEqual(rev, (try s.load(a, "t1")).revision);
    o = try expectCode(&h, exit_usage, &.{ "respond", "t1", "--request", "req-1" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_usage, &.{ "respond", "t1", "--approve", "--deny", "--request", "req-1" });
    std.testing.allocator.free(o);

    o = try expectCode(&h, exit_ok, &.{ "replan", "t1", "--", "use", "the pdf printer" });
    std.testing.allocator.free(o);
    try std.testing.expectEqualStrings("use the pdf printer", (try s.load(a, "t1")).replan_text.?);
    o = try expectCode(&h, exit_usage, &.{ "replan", "t1" });
    std.testing.allocator.free(o);
}

const test_ini =
    \\[model planner]
    \\api = anthropic
    \\url = http://127.0.0.1:9
    \\model = m
    \\key_env = HEADRUN_TEST_KEY
    \\
    \\[target lab]
    \\desktop = no-such-program-here
    \\desk = lab
    \\
;

test "run_and_resume_refuse_with_exit_2" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    // no headrun.ini
    var o = try expectCode(&h, exit_refused, &.{ "run", "--target", "lab", "--", "do it" });
    std.testing.allocator.free(o);
    try writeHome(&h, "headrun.ini", test_ini);
    o = try expectCode(&h, exit_refused, &.{ "run", "--target", "nope", "--", "do it" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_refused, &.{ "run", "--target", "lab", "--id", "../x", "--", "do it" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_usage, &.{ "run", "--target", "lab" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_usage, &.{ "run", "--target", "lab", "--max-steps", "many", "--", "x" });
    std.testing.allocator.free(o);
    try std.testing.expectEqual(@as(usize, 0), (try s.list(a)).len);

    // made under another configuration
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab", .state = .planning };
    try s.create(a, &t);
    t.state = .paused;
    try s.save(a, &t);
    o = try expectCode(&h, exit_refused, &.{ "resume", "t1" });
    try std.testing.expect(std.mem.indexOf(u8, o, "configuration") != null);
    std.testing.allocator.free(o);
    // the same configuration, but a runner holds the task
    const cfg = config.parse(a, test_ini).ok;
    t.config_sha = try config.configSha(a, cfg, config.target(cfg, "lab").?);
    try s.save(a, &t);
    var l = try s.lock("t1");
    o = try expectCode(&h, exit_refused, &.{ "resume", "t1" });
    std.testing.allocator.free(o);
    o = try expectCode(&h, exit_refused, &.{ "respond", "t1", "--request", "req-1", "--approve" });
    std.testing.allocator.free(o);
    l.release();
    try std.testing.expectEqual(store.State.paused, (try s.load(a, "t1")).state);
}

test "an_error_that_escapes_dispatch_is_one_json_object_with_exit_3" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab" };
    try h.db().create(h.arena.allocator(), &t);
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const ctx: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = failing.allocator(), .home = h.path };
    const code = entry(ctx, &.{"list"}, &aw.writer);
    try std.testing.expectEqual(exit_failed, code);
    try expectJson("{\"error\":\"OutOfMemory\"}", aw.written());
}

fn runEnv(home: []const u8, env_map: *const std.process.Environ.Map, args: []const []const u8, code: *u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer aw.deinit();
    const ctx: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = arena.allocator(), .home = home, .env_map = env_map };
    code.* = try dispatch(ctx, args, &aw.writer);
    return aw.toOwnedSlice();
}

test "the_servers_get_our_environment_without_the_model_keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", "/bin");
    try env.put("PLANNER_KEY", "p-secret");
    try env.put("EXECUTOR_KEY", "e-secret");
    const cfg = config.parse(a,
        \\[model planner]
        \\api = anthropic
        \\url = http://127.0.0.1:9
        \\model = m
        \\key_env = PLANNER_KEY
        \\
        \\[model executor]
        \\api = openai
        \\url = http://127.0.0.1:9
        \\model = m
        \\key_env = EXECUTOR_KEY
        \\
        \\[target lab]
        \\desktop = x
        \\desk = lab
        \\
    ).ok;
    const child = try serverEnv(a, &env, cfg);
    try std.testing.expect(child.get("PLANNER_KEY") == null);
    try std.testing.expect(child.get("EXECUTOR_KEY") == null);
    try std.testing.expectEqualStrings("/bin", child.get("PATH").?);
    // ours is left as it was: the models read their keys from it
    try std.testing.expectEqualStrings("p-secret", env.get("PLANNER_KEY").?);
}

test "a_started_or_restarted_desk_cannot_see_the_key_and_max_tokens_reach_the_clients" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const py = try tools.pythonName();
    const ini = try std.fmt.allocPrint(a,
        \\[model planner]
        \\api = anthropic
        \\url = http://127.0.0.1:9
        \\model = m
        \\key_env = HEADRUN_TEST_KEY
        \\max_tokens = 777
        \\
        \\[model executor]
        \\api = anthropic
        \\url = http://127.0.0.1:9
        \\model = m
        \\key_env = HEADRUN_TEST_EXEC_KEY
        \\max_tokens = 555
        \\
        \\[target lab]
        \\desktop = {s} -I "{s}"
        \\desk = lab
        \\
    , .{ py, @import("test_options").standin_desk });
    try writeHome(&h, "headrun.ini", ini);
    var env = try std.testing.environ.createMap(a);
    try env.put("HEADRUN_TEST_KEY", "k-planner");
    try env.put("HEADRUN_TEST_EXEC_KEY", "k-executor");
    try env.put("STANDIN_DESK_REPORT_ENV", "HEADRUN_TEST_KEY");
    const ctx: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = a, .home = h.path, .env_map = &env };
    const setup = (try loadSetup(ctx, "lab")).ok;
    var db = ctx.db();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var live: Live = undefined;
    try std.testing.expect((try startLive(ctx, &live, &db, setup, &aw.writer)) == null);
    defer live.close();
    try std.testing.expectEqual(@as(u32, 777), live.env.planner_max_tokens);
    try std.testing.expectEqual(@as(u32, 555), live.env.executor_max_tokens);
    const first = try live.env.servers.desktop.?.call(a, "desk_look", "{}", 5000);
    try std.testing.expect(std.mem.indexOf(u8, first.text, "env HEADRUN_TEST_KEY: absent") != null);
    // the server died: it is started again, from the same environment
    live.desktop.?.dead = true;
    try std.testing.expectEqual(runner.Revived.restarted, Live.reviveImpl(&live, &live.env, "desktop"));
    const again = try live.env.servers.desktop.?.call(a, "desk_look", "{}", 5000);
    try std.testing.expect(std.mem.indexOf(u8, again.text, "env HEADRUN_TEST_KEY: absent") != null);
}

test "run_and_resume_refuse_with_exit_2_when_a_model_key_is_unset_or_empty" {
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const s = h.db();
    try writeHome(&h, "headrun.ini", test_ini);
    var unset: std.process.Environ.Map = .init(a);
    try unset.put("PATH", "/bin");
    var empty: std.process.Environ.Map = .init(a);
    try empty.put("HEADRUN_TEST_KEY", "");
    for ([_]*std.process.Environ.Map{ &unset, &empty }) |env| {
        var code: u8 = 99;
        const o = try runEnv(h.path, env, &.{ "run", "--target", "lab", "--id", "k1", "--", "do it" }, &code);
        defer std.testing.allocator.free(o);
        try std.testing.expectEqual(exit_refused, code);
        try std.testing.expect(std.mem.indexOf(u8, o, "HEADRUN_TEST_KEY") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), (try s.list(a)).len);
    // a paused task made under this configuration: untouched
    var t: store.Task = .{ .id = "t1", .request = "r", .target = "lab", .state = .planning };
    const cfg = config.parse(a, test_ini).ok;
    t.config_sha = try config.configSha(a, cfg, config.target(cfg, "lab").?);
    try s.create(a, &t);
    t.state = .paused;
    try s.save(a, &t);
    const rev = (try s.load(a, "t1")).revision;
    for ([_]*std.process.Environ.Map{ &unset, &empty }) |env| {
        var code: u8 = 99;
        const o = try runEnv(h.path, env, &.{ "resume", "t1" }, &code);
        defer std.testing.allocator.free(o);
        try std.testing.expectEqual(exit_refused, code);
    }
    const after = try s.load(a, "t1");
    try std.testing.expectEqual(store.State.paused, after.state);
    try std.testing.expectEqual(rev, after.revision);
}
