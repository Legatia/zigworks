//! headrun: runs computer-use tasks on a deskmcp desktop (and headterm),
//! planned and judged by models. See docs/superpowers/specs/2026-12-20-headrun-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const store = @import("store.zig");
const jv = @import("jv.zig");

test {
    _ = @import("tools.zig");
    _ = @import("model.zig");
    _ = @import("plan.zig");
    _ = @import("prompts.zig");
    _ = @import("runner.zig");
}

pub const exit_ok: u8 = 0;
pub const exit_usage: u8 = 1;
pub const exit_refused: u8 = 2;
pub const exit_failed: u8 = 3;

const usage_text =
    "headrun run --target T [--id ID] [--approve-tools] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST | " ++
    "status ID | result ID | list | events ID [--after SEQ] [--limit N] | " ++
    "respond ID --request R (--approve | --deny | --answer TEXT) | resume ID | pause ID | stop ID | " ++
    "replan ID -- TEXT | verify ID | version | help";

const commands = [_][]const u8{ "run", "status", "result", "list", "events", "respond", "resume", "pause", "stop", "replan", "verify" };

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
    for (commands) |c| if (std.mem.eql(u8, cmd, c)) {
        try out(w, .{ .@"error" = "not yet" });
        return exit_failed;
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

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(init.io, &buf);
    const home = config.home(a, init.environ_map) catch "";
    const ctx: Ctx = .{ .io = init.io, .gpa = init.gpa, .arena = a, .home = home };
    const code = try dispatch(ctx, args[1..], &fw.interface);
    try fw.interface.flush();
    return code;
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

test "commands_not_built_yet_say_so_and_exit_3" {
    for ([_][]const u8{ "run", "respond", "resume", "replan" }) |c| {
        var code: u8 = 99;
        const s = try runCapture(&.{c}, &code);
        defer std.testing.allocator.free(s);
        try std.testing.expectEqual(exit_failed, code);
        try std.testing.expectEqualStrings("{\"error\":\"not yet\"}\n", s);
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
