//! The task store: one folder per task under `$HEADRUN_HOME/tasks/ID/` with
//! `task.json` (rewritten whole, atomically, guarded by a revision),
//! `events.jsonl` (appended, hash-chained), `artifacts/SHA256.png`, `lock`
//! (a runner holds it exclusively) and `control` (pause or stop, taken once).
const std = @import("std");
const Io = std.Io;
const jv = @import("jv.zig");

pub const State = enum { planning, running, paused, awaiting_input, interrupted, succeeded, failed, stopped };

pub fn final(s: State) bool {
    return s == .succeeded or s == .failed or s == .stopped;
}

/// The state diagram's table. A task stays in its state without a move.
pub fn canMove(from: State, to: State) bool {
    const S = State;
    const allowed: []const S = switch (from) {
        .planning => &.{ S.running, S.paused, S.awaiting_input, S.failed, S.stopped, S.interrupted },
        .running => &.{ S.planning, S.paused, S.awaiting_input, S.succeeded, S.failed, S.stopped, S.interrupted },
        .paused => &.{ S.running, S.planning, S.stopped },
        .awaiting_input => &.{ S.running, S.planning, S.stopped, S.failed },
        .interrupted => &.{ S.running, S.planning, S.awaiting_input, S.stopped, S.failed },
        .succeeded, .failed, .stopped => &.{},
    };
    for (allowed) |s| if (s == to) return true;
    return false;
}

pub const ObsStatus = enum { read, in_flight, done, failed, denied, uncertain };

pub const Obs = struct {
    id: []const u8,
    step_id: []const u8,
    tool: []const u8,
    args_redacted_json: []const u8,
    args_sha256: [64]u8,
    text: []const u8,
    artifacts: []const [64]u8 = &.{},
    status: ObsStatus,
    frame_before: ?[]const u8 = null,
    frame_after: ?[]const u8 = null,
    history: bool = false,
    /// The model's id for the call this observation records (empty: none).
    call_id: []const u8 = "",
    /// The plan version the call was made under.
    plan_version: u32 = 0,
};

pub const StepStatus = enum { pending, running, done, failed, interrupted };

pub const StepRec = struct {
    id: []const u8,
    description: []const u8,
    profile: []const u8,
    depends_on: []const []const u8 = &.{},
    status: StepStatus = .pending,
    state_left: []const u8 = "",
    facts_json: []const u8 = "[]",
    turns: u32 = 0,
    /// The executor's message list so far, for resume.
    transcript_json: []const u8 = "[]",
    /// Why the step failed when headrun ended it (e.g. turn_budget_exhausted).
    failure: ?[]const u8 = null,
    /// The plan version the step was started under (a done step a replan
    /// keeps keeps it); its observations carry the same version.
    plan_version: u32 = 0,
};

pub const RequestKind = enum { approval, question, recovery, assessment_invalid };
pub const Answer = enum { approve, deny, text };

pub const Request = struct {
    id: []const u8,
    kind: RequestKind,
    step_id: []const u8 = "",
    call_id: []const u8 = "",
    tool: []const u8 = "",
    args_redacted_json: []const u8 = "{}",
    args_sha256: [64]u8 = @splat('0'),
    frame: []const u8 = "",
    plan_version: u32 = 0,
    text: []const u8 = "",
    open: bool = true,
    answer: ?Answer = null,
    answer_text: ?[]const u8 = null,
};

pub const Limits = struct {
    max_steps: u32 = 50,
    max_turns: u32 = 40,
    max_requests: ?u32 = null,
};

/// The smaller of each limit (no limit counts as the larger).
pub fn stricter(a: Limits, b: Limits) Limits {
    return .{
        .max_steps = @min(a.max_steps, b.max_steps),
        .max_turns = @min(a.max_turns, b.max_turns),
        .max_requests = if (a.max_requests) |x| (if (b.max_requests) |y| @min(x, y) else x) else b.max_requests,
    };
}

pub const Task = struct {
    id: []const u8,
    state: State = .planning,
    revision: u64 = 0,
    request: []const u8,
    target: []const u8,
    approve_tools: bool = false,
    unattended: bool = false,
    config_sha: [64]u8 = @splat('0'),
    limits: Limits = .{},
    requests_used: u32 = 0,
    /// Steps started, across replans (counted against `max_steps`).
    steps_started: u32 = 0,
    plan_version: u32 = 0,
    plan_json: ?[]const u8 = null,
    requirements_json: ?[]const u8 = null,
    steps: []StepRec = &.{},
    observations: []Obs = &.{},
    human: []Request = &.{},
    replans: u32 = 0,
    reconciles: u32 = 0,
    plan_corrections: u32 = 0,
    assess_corrections: u32 = 0,
    replan_text: ?[]const u8 = null,
    result_json: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    created: []const u8 = "",
    updated: []const u8 = "",
};

// ---- task.json: a small reflective writer and reader ----
// Hex SHA-256 fields ([64]u8) are 64-character strings; enums are their
// names; a missing field takes the struct's default (null for optionals).

fn put(w: *Io.Writer, v: anytype) Io.Writer.Error!void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool => try w.writeAll(if (v) "true" else "false"),
        .int, .comptime_int => try w.print("{d}", .{v}),
        .@"enum" => try std.json.Stringify.value(@tagName(v), .{}, w),
        .optional => if (v) |x| try put(w, x) else try w.writeAll("null"),
        .array => |arr| if (arr.child == u8) {
            try std.json.Stringify.value(@as([]const u8, &v), .{}, w);
        } else {
            try putSeq(w, &v);
        },
        .pointer => |p| if (p.child == u8) {
            try std.json.Stringify.value(@as([]const u8, v), .{}, w);
        } else {
            try putSeq(w, v);
        },
        .@"struct" => |st| {
            try w.writeByte('{');
            inline for (st.field_names, 0..) |name, i| {
                if (i != 0) try w.writeByte(',');
                try std.json.Stringify.value(name, .{}, w);
                try w.writeByte(':');
                try put(w, @field(v, name));
            }
            try w.writeByte('}');
        },
        else => @compileError("store: no JSON writer for " ++ @typeName(T)),
    }
}

fn putSeq(w: *Io.Writer, items: anytype) Io.Writer.Error!void {
    try w.writeByte('[');
    for (items, 0..) |x, i| {
        if (i != 0) try w.writeByte(',');
        try put(w, x);
    }
    try w.writeByte(']');
}

const ReadError = error{ BadTask, OutOfMemory };

fn take(comptime T: type, a: std.mem.Allocator, v: jv.Value) ReadError!T {
    switch (@typeInfo(T)) {
        .bool => return jv.boolean(v) orelse error.BadTask,
        .int => {
            const n = jv.int(v) orelse return error.BadTask;
            return std.math.cast(T, n) orelse error.BadTask;
        },
        .@"enum" => return std.meta.stringToEnum(T, jv.str(v) orelse return error.BadTask) orelse error.BadTask,
        .optional => |o| return if (v == .null) null else try take(o.child, a, v),
        .array => |arr| {
            if (arr.child != u8) @compileError("store: only byte arrays are read");
            const s = jv.str(v) orelse return error.BadTask;
            if (s.len != arr.len) return error.BadTask;
            return s[0..arr.len].*;
        },
        .pointer => |p| {
            if (p.child == u8) return try a.dupe(u8, jv.str(v) orelse return error.BadTask);
            const items = jv.arr(v) orelse return error.BadTask;
            const out = try a.alloc(p.child, items.len);
            for (items, out) |x, *o| o.* = try take(p.child, a, x);
            return out;
        },
        .@"struct" => |st| {
            if (v != .object) return error.BadTask;
            var out: T = undefined;
            inline for (st.field_names, st.field_types, st.field_attrs) |name, FT, attrs| {
                if (v.object.get(name)) |fv| {
                    @field(out, name) = try take(FT, a, fv);
                } else if (attrs.defaultValue(FT)) |d| {
                    @field(out, name) = d;
                } else if (@typeInfo(FT) == .optional) {
                    @field(out, name) = null;
                } else return error.BadTask;
            }
            return out;
        },
        else => @compileError("store: no JSON reader for " ++ @typeName(T)),
    }
}

pub fn writeTask(w: *Io.Writer, t: Task) Io.Writer.Error!void {
    try put(w, t);
}

// ---- time and ids ----

/// `YYYY-MM-DDThh:mm:ssZ` for seconds since the epoch (UTC).
fn isoTime(buf: *[20]u8, secs: i64) []const u8 {
    const days = @divFloor(secs, 86400);
    const sod: u64 = @intCast(secs - days * 86400);
    // Howard Hinnant's civil_from_days
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u64, @intCast(y)), @as(u64, @intCast(m)), @as(u64, @intCast(d)), sod / 3600, sod / 60 % 60, sod % 60,
    }) catch unreachable;
}

fn hex(d: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(d, .lower);
}

fn sha256(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return hex(d);
}

pub const Control = enum { pause, stop };

pub const Lock = struct {
    file: Io.File,
    io: Io,
    pub fn release(l: *Lock) void {
        l.file.unlock(l.io);
        l.file.close(l.io);
    }
};

pub const Verified = struct { ok: bool, bad_seq: ?u64, bad_artifact: ?[64]u8 };
pub const ListEntry = struct { id: []const u8, state: State, updated: []const u8 };

pub const Store = struct {
    io: Io,
    gpa: std.mem.Allocator,
    home: []const u8,
    /// Fixed clock (seconds since the epoch) for tests.
    now_s: ?i64 = null,

    pub fn validId(id: []const u8) bool {
        if (id.len == 0 or id.len > 64 or id[0] == '-') return false;
        for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
        return true;
    }

    fn now(s: Store) i64 {
        return s.now_s orelse @intCast(@divFloor(Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
    }

    fn timeString(s: Store, arena: std.mem.Allocator) ![]const u8 {
        var b: [20]u8 = undefined;
        return arena.dupe(u8, isoTime(&b, s.now()));
    }

    /// `YYYYMMDDThhmmssZ-xxxx`, xxxx random hex.
    pub fn newId(s: Store, arena: std.mem.Allocator) ![]const u8 {
        var b: [20]u8 = undefined;
        const t = isoTime(&b, s.now());
        var r: [2]u8 = undefined;
        s.io.random(&r);
        const rh = std.fmt.bytesToHex(r, .lower);
        return std.fmt.allocPrint(arena, "{c}{c}{c}{c}{c}{c}{c}{c}T{c}{c}{c}{c}{c}{c}Z-{s}", .{
            t[0],  t[1],  t[2],  t[3],  t[5],  t[6],  t[8],                 t[9],
            t[11], t[12], t[14], t[15], t[17], t[18], @as([]const u8, &rh),
        });
    }

    fn dirPath(s: Store, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
        if (!validId(id)) return error.BadId;
        return std.fs.path.join(arena, &.{ s.home, "tasks", id });
    }

    fn filePath(s: Store, arena: std.mem.Allocator, id: []const u8, name: []const u8) ![]const u8 {
        if (!validId(id)) return error.BadId;
        return std.fs.path.join(arena, &.{ s.home, "tasks", id, name });
    }

    fn private(comptime dir: bool) Io.File.Permissions {
        if (@import("builtin").os.tag == .windows) return .default_file;
        return .fromMode(if (dir) 0o700 else 0o600);
    }

    /// Flushes a folder's entries to disk. Windows has no way to: skipped there.
    fn syncDir(s: Store, path: []const u8) void {
        if (@import("builtin").os.tag == .windows) return;
        const f = Io.Dir.cwd().openFile(s.io, path, .{}) catch return;
        defer f.close(s.io);
        f.sync(s.io) catch {};
    }

    /// Writes `bytes` to `path` whole: a temp file beside it, synced, renamed over.
    fn writeAtomic(s: Store, arena: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
        const cwd = Io.Dir.cwd();
        {
            const f = try cwd.createFile(s.io, tmp, .{ .permissions = private(false) });
            defer f.close(s.io);
            try f.writePositionalAll(s.io, bytes, 0);
            try f.sync(s.io);
        }
        try Io.Dir.rename(cwd, tmp, cwd, path, s.io);
        s.syncDir(std.fs.path.dirname(path) orelse ".");
    }

    fn render(arena: std.mem.Allocator, t: Task) ![]const u8 {
        var aw: Io.Writer.Allocating = .init(arena);
        try writeTask(&aw.writer, t);
        try aw.writer.writeByte('\n');
        return aw.written();
    }

    /// Makes the folder and writes task.json (revision 1) and the `created` event.
    pub fn create(s: Store, arena: std.mem.Allocator, t: *Task) !void {
        const dir = try s.dirPath(arena, t.id);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(s.io, try std.fs.path.join(arena, &.{ s.home, "tasks" }));
        cwd.createDir(s.io, dir, private(true)) catch |e| switch (e) {
            error.PathAlreadyExists => return error.Exists,
            else => return e,
        };
        const stamp = try s.timeString(arena);
        var w = t.*;
        w.revision = 1;
        w.created = stamp;
        w.updated = stamp;
        try s.writeAtomic(arena, try s.filePath(arena, t.id, "task.json"), try render(arena, w));
        t.* = w;
        _ = try s.event(arena, t.id, "created", "{}");
    }

    pub fn load(s: Store, arena: std.mem.Allocator, id: []const u8) !Task {
        const path = try s.filePath(arena, id, "task.json");
        const bytes = Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(256 << 20)) catch |e| switch (e) {
            error.FileNotFound => return error.NotFound,
            else => return e,
        };
        const v = jv.parse(arena, bytes) orelse return error.BadTask;
        return take(Task, arena, v);
    }

    /// Writes `t` as revision + 1. Stale when the file's revision isn't `t`'s;
    /// BadMove (nothing written) when the state move isn't in the table.
    pub fn save(s: Store, arena: std.mem.Allocator, t: *Task) !void {
        const disk = try s.load(arena, t.id);
        if (disk.revision != t.revision) return error.Stale;
        if (disk.state != t.state and !canMove(disk.state, t.state)) return error.BadMove;
        var w = t.*;
        w.revision += 1;
        w.updated = try s.timeString(arena);
        try s.writeAtomic(arena, try s.filePath(arena, t.id, "task.json"), try render(arena, w));
        t.* = w;
        // a final task keeps no call's real arguments
        if (final(w.state)) s.dropPending(t.id);
    }

    /// Writes `pending.json`: the real arguments of calls still waiting to
    /// run (task.json keeps only their redacted form).
    pub fn putPending(s: Store, arena: std.mem.Allocator, id: []const u8, bytes: []const u8) !void {
        try s.writeAtomic(arena, try s.filePath(arena, id, "pending.json"), bytes);
    }

    /// `pending.json`, or null when there is none.
    pub fn getPending(s: Store, arena: std.mem.Allocator, id: []const u8) ?[]u8 {
        const path = s.filePath(arena, id, "pending.json") catch return null;
        return Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(64 << 20)) catch null;
    }

    /// Removes `pending.json`, and the temp file a crash in its write can
    /// leave (it can hold typed text too).
    pub fn dropPending(s: Store, id: []const u8) void {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        for ([_][]const u8{ "pending.json", "pending.json.tmp" }) |name| {
            const path = s.filePath(ar.allocator(), id, name) catch return;
            Io.Dir.cwd().deleteFile(s.io, path) catch {};
        }
    }

    /// Appends one event line; returns its seq.
    pub fn event(s: Store, arena: std.mem.Allocator, id: []const u8, kind: []const u8, data_json: []const u8) !u64 {
        const path = try s.filePath(arena, id, "events.jsonl");
        if (jv.parse(arena, data_json) == null) return error.BadJson;
        const f = try Io.Dir.cwd().createFile(s.io, path, .{ .truncate = false, .read = true, .permissions = private(false) });
        defer f.close(s.io);
        try f.lock(s.io, .exclusive);
        defer f.unlock(s.io);
        const len = try f.length(s.io);
        const old = try arena.alloc(u8, len);
        const got = try f.readPositionalAll(s.io, old, 0);
        var text: []const u8 = old[0..got];
        var at: u64 = got;
        if (text.len > 0 and text[text.len - 1] != '\n') { // a line cut short stays its own line
            try f.writePositionalAll(s.io, "\n", at);
            at += 1;
        }
        text = std.mem.trimEnd(u8, text, "\n");
        var seq: u64 = 1;
        var prev = sha256(id);
        if (text.len > 0) {
            const nl = std.mem.lastIndexOfScalar(u8, text, '\n');
            const last = if (nl) |n| text[n + 1 ..] else text;
            prev = sha256(last);
            // the count, not the last line's own seq: a torn line has none
            seq = 2; // lines = newlines + 1, and this is the next
            for (text) |c| {
                if (c == '\n') seq += 1;
            }
        }
        var aw: Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        var tb: [20]u8 = undefined;
        try w.print("{{\"seq\":{d},\"time\":\"{s}\",\"kind\":", .{ seq, isoTime(&tb, s.now()) });
        try std.json.Stringify.value(kind, .{}, w);
        try w.print(",\"data\":{s},\"prev\":\"{s}\"}}\n", .{ data_json, &prev });
        try f.writePositionalAll(s.io, aw.written(), at);
        try f.sync(s.io);
        // events.head: where the log ends, so cutting or editing the last lines shows
        const line = aw.written();
        const head = try std.fmt.allocPrint(arena, "{{\"seq\":{d},\"sha256\":\"{s}\"}}\n", .{ seq, &sha256(line[0 .. line.len - 1]) });
        try s.writeAtomic(arena, try s.filePath(arena, id, "events.head"), head);
        return seq;
    }

    /// The lines with seq greater than `after`, at most `limit`.
    pub fn events(s: Store, arena: std.mem.Allocator, id: []const u8, after: u64, limit: u32) ![]const []const u8 {
        const path = try s.filePath(arena, id, "events.jsonl");
        const text = Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(1 << 30)) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        var out: std.ArrayList([]const u8) = .empty;
        var seq: u64 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            seq += 1;
            if (seq <= after) continue;
            if (out.items.len >= limit) break;
            try out.append(arena, line);
        }
        return out.items;
    }

    /// Stores a picture as artifacts/SHA256.png; returns its hash.
    pub fn putArtifact(s: Store, id: []const u8, bytes: []const u8) ![64]u8 {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const h = sha256(bytes);
        const dir = try s.filePath(a, id, "artifacts");
        try Io.Dir.cwd().createDirPath(s.io, dir);
        const name = try std.fmt.allocPrint(a, "{s}.png", .{&h});
        const path = try std.fs.path.join(a, &.{ dir, name });
        if (Io.Dir.cwd().statFile(s.io, path, .{})) |_| {
            if (s.artifactOk(id, h)) return h;
        } else |_| {}
        try s.writeAtomic(a, path, bytes);
        return h;
    }

    /// The artifact's bytes; error.BadArtifact when they no longer hash to its name.
    pub fn getArtifact(s: Store, arena: std.mem.Allocator, id: []const u8, h: [64]u8) ![]u8 {
        const path = try std.fmt.allocPrint(arena, "{s}/artifacts/{s}.png", .{ try s.dirPath(arena, id), &h });
        const bytes = try Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(1 << 30));
        if (!std.mem.eql(u8, &sha256(bytes), &h)) return error.BadArtifact;
        return bytes;
    }

    /// Whether the artifact exists and still hashes to its name.
    pub fn artifactOk(s: Store, id: []const u8, h: [64]u8) bool {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const path = std.fmt.allocPrint(a, "{s}/artifacts/{s}.png", .{ s.dirPath(a, id) catch return false, &h }) catch return false;
        const bytes = Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(1 << 30)) catch return false;
        return std.mem.eql(u8, &sha256(bytes), &h);
    }

    /// The runner's exclusive lock; error.Busy when another holds it.
    pub fn lock(s: Store, id: []const u8) !Lock {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const path = try s.filePath(ar.allocator(), id, "lock");
        const f = try Io.Dir.cwd().createFile(s.io, path, .{ .truncate = false, .read = true, .permissions = private(false) });
        const got = f.tryLock(s.io, .exclusive) catch |e| {
            f.close(s.io);
            return e;
        };
        if (!got) {
            f.close(s.io);
            return error.Busy;
        }
        return .{ .file = f, .io = s.io };
    }

    /// Whether a runner holds the lock now.
    pub fn locked(s: Store, id: []const u8) bool {
        var l = s.lock(id) catch |e| return e == error.Busy;
        l.release();
        return false;
    }

    pub fn writeControl(s: Store, id: []const u8, c: Control) !void {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const path = try s.filePath(a, id, "control");
        if (c == .pause) if (s.readControl(path)) |old| if (old == .stop) return;
        try s.writeAtomic(a, path, @tagName(c));
    }

    fn readControl(s: Store, path: []const u8) ?Control {
        var b: [16]u8 = undefined;
        const f = Io.Dir.cwd().openFile(s.io, path, .{}) catch return null;
        defer f.close(s.io);
        const n = f.readPositionalAll(s.io, &b, 0) catch return null;
        return std.meta.stringToEnum(Control, std.mem.trim(u8, b[0..n], " \r\n"));
    }

    /// The pending control request, deleted as it is read.
    pub fn takeControl(s: Store, id: []const u8) ?Control {
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const path = s.filePath(ar.allocator(), id, "control") catch return null;
        const c = s.readControl(path);
        Io.Dir.cwd().deleteFile(s.io, path) catch {};
        return c;
    }

    /// Checks the event chain and every artifact's hash. `bad_seq` is the
    /// edited line: a line is found out by the next line's `prev` (the last
    /// line's own edit shows only if it breaks the JSON or its `seq`).
    pub fn verify(s: Store, arena: std.mem.Allocator, id: []const u8) !Verified {
        _ = try s.load(arena, id);
        const lines = try s.events(arena, id, 0, std.math.maxInt(u32));
        var prev = sha256(id);
        for (lines, 1..) |line, n| {
            const v = jv.parse(arena, line);
            const seq = jv.int(jv.get(v, "seq")) orelse return .{ .ok = false, .bad_seq = n, .bad_artifact = null };
            const p = jv.str(jv.get(v, "prev")) orelse "";
            if (seq != n) return .{ .ok = false, .bad_seq = n, .bad_artifact = null };
            if (!std.mem.eql(u8, p, &prev)) return .{ .ok = false, .bad_seq = if (n == 1) 1 else n - 1, .bad_artifact = null };
            prev = sha256(line);
        }
        // the head must agree with the log (it may trail by one append a crash cut short)
        const head_bytes: ?[]const u8 = Io.Dir.cwd().readFileAlloc(s.io, try s.filePath(arena, id, "events.head"), arena, .limited(4096)) catch null;
        if (head_bytes) |hb| {
            const hv = jv.parse(arena, hb);
            const hseq: u64 = @intCast(@max(0, jv.int(jv.get(hv, "seq")) orelse 0));
            const hsha = jv.str(jv.get(hv, "sha256")) orelse "";
            const n = lines.len;
            const ok = (n >= 1 and hseq == n and std.mem.eql(u8, hsha, &sha256(lines[n - 1]))) or
                (n >= 2 and hseq + 1 == n and std.mem.eql(u8, hsha, &sha256(lines[n - 2])));
            if (!ok) return .{ .ok = false, .bad_seq = hseq, .bad_artifact = null };
        } else if (lines.len > 0) return .{ .ok = false, .bad_seq = lines.len, .bad_artifact = null };
        const task = try s.load(arena, id);
        for (task.observations) |o| for (o.artifacts) |h| {
            if (!s.artifactOk(id, h)) return .{ .ok = false, .bad_seq = null, .bad_artifact = h };
        };
        const dir = try s.filePath(arena, id, "artifacts");
        var d = Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return .{ .ok = true, .bad_seq = null, .bad_artifact = null },
            else => return e,
        };
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |en| {
            if (en.kind != .file or !std.mem.endsWith(u8, en.name, ".png") or en.name.len != 68) continue;
            const h: [64]u8 = en.name[0..64].*;
            if (!s.artifactOk(id, h)) return .{ .ok = false, .bad_seq = null, .bad_artifact = h };
        }
        return .{ .ok = true, .bad_seq = null, .bad_artifact = null };
    }

    /// Every readable task, by id.
    pub fn list(s: Store, arena: std.mem.Allocator) ![]const ListEntry {
        const dir = try std.fs.path.join(arena, &.{ s.home, "tasks" });
        var d = Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        defer d.close(s.io);
        var out: std.ArrayList(ListEntry) = .empty;
        var it = d.iterate();
        while (try it.next(s.io)) |en| {
            if (en.kind != .directory or !validId(en.name)) continue;
            const id = try arena.dupe(u8, en.name);
            const t = s.load(arena, id) catch continue;
            try out.append(arena, .{ .id = id, .state = t.state, .updated = t.updated });
        }
        std.mem.sort(ListEntry, out.items, {}, struct {
            fn less(_: void, x: ListEntry, y: ListEntry) bool {
                return std.mem.lessThan(u8, x.id, y.id);
            }
        }.less);
        return out.items;
    }
};

/// `args_json` with the string values of `text`, `value`, `keys` and `send`
/// (at any depth) replaced by `{"length":N}`, N in bytes; any other value
/// under those names by `{"redacted":true}`. `send` is headterm_run's keys
/// (`steps[].send`); headterm_send's are `keys`.
pub fn redactArgs(arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
    const v = jv.parse(arena, args_json) orelse return error.BadJson;
    var aw: Io.Writer.Allocating = .init(arena);
    try redactValue(&aw.writer, v, false);
    return aw.written();
}

fn redactValue(w: *Io.Writer, v: jv.Value, hide: bool) Io.Writer.Error!void {
    switch (v) {
        .string => |str| if (hide) try w.print("{{\"length\":{d}}}", .{str.len}) else try std.json.Stringify.value(v, .{}, w),
        else => if (hide) try w.writeAll("{\"redacted\":true}") else try redactPlain(w, v),
    }
}

fn redactPlain(w: *Io.Writer, v: jv.Value) Io.Writer.Error!void {
    switch (v) {
        .array => |items| {
            try w.writeByte('[');
            for (items.items, 0..) |x, i| {
                if (i != 0) try w.writeByte(',');
                try redactValue(w, x, false);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            var i: usize = 0;
            var it = o.iterator();
            while (it.next()) |e| : (i += 1) {
                if (i != 0) try w.writeByte(',');
                try std.json.Stringify.value(e.key_ptr.*, .{}, w);
                try w.writeByte(':');
                const k = e.key_ptr.*;
                const secret = std.mem.eql(u8, k, "text") or std.mem.eql(u8, k, "value") or std.mem.eql(u8, k, "keys") or std.mem.eql(u8, k, "send");
                try redactValue(w, e.value_ptr.*, secret);
            }
            try w.writeByte('}');
        },
        else => try std.json.Stringify.value(v, .{}, w),
    }
}

// ---- tests ----

const testing = std.testing;

const Fx = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    s: Store,

    fn init(fx: *Fx) !void {
        fx.tmp = testing.tmpDir(.{});
        fx.arena = .init(testing.allocator);
        const home = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", fx.arena.allocator());
        fx.s = .{ .io = testing.io, .gpa = testing.allocator, .home = home, .now_s = 1_000_000_000 };
    }
    fn deinit(fx: *Fx) void {
        fx.arena.deinit();
        fx.tmp.cleanup();
    }
    fn a(fx: *Fx) std.mem.Allocator {
        return fx.arena.allocator();
    }
    fn read(fx: *Fx, id: []const u8, name: []const u8) ![]u8 {
        const p = try std.fs.path.join(fx.a(), &.{ fx.s.home, "tasks", id, name });
        return Io.Dir.cwd().readFileAlloc(testing.io, p, fx.a(), .limited(1 << 20));
    }
    fn write(fx: *Fx, id: []const u8, name: []const u8, bytes: []const u8) !void {
        const p = try std.fs.path.join(fx.a(), &.{ fx.s.home, "tasks", id, name });
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = p, .data = bytes });
    }
};

fn sha(c: u8) [64]u8 {
    return @splat(c);
}

const test_steps = [_]StepRec{.{
    .id = "s1",
    .description = "open \"the\" app\n",
    .profile = "desktop",
    .depends_on = &.{"s0"},
    .status = .running,
    .state_left = "app open",
    .facts_json = "[{\"text\":\"a\"}]",
    .turns = 3,
    .transcript_json = "[]",
}};
const test_obs = [_]Obs{.{
    .id = "obs-1",
    .step_id = "s1",
    .tool = "click",
    .args_redacted_json = "{\"text\":{\"length\":3}}",
    .args_sha256 = sha('a'),
    .text = "héllo",
    .artifacts = &.{ sha('b'), sha('c') },
    .status = .uncertain,
    .frame_before = "f1",
    .frame_after = null,
    .history = true,
}};
const test_human = [_]Request{.{
    .id = "req-1",
    .kind = .approval,
    .step_id = "s1",
    .call_id = "c1",
    .tool = "click",
    .args_redacted_json = "{}",
    .args_sha256 = sha('d'),
    .frame = "f1",
    .plan_version = 1,
    .text = "ok?",
    .open = false,
    .answer = .text,
    .answer_text = "yes",
}};

fn fullTask(id: []const u8) Task {
    return .{
        .id = id,
        .state = .planning,
        .request = "do the thing",
        .target = "lab",
        .approve_tools = true,
        .config_sha = sha('e'),
        .limits = .{ .max_requests = 7 },
        .requests_used = 2,
        .plan_version = 1,
        .plan_json = "{\"steps\":[]}",
        .steps = @constCast(&test_steps),
        .observations = @constCast(&test_obs),
        .human = @constCast(&test_human),
        .replan_text = "also x",
        .failure = "none",
    };
}

fn dump(a: std.mem.Allocator, t: Task) ![]u8 {
    var aw: Io.Writer.Allocating = .init(a);
    try writeTask(&aw.writer, t);
    return aw.toOwnedSlice();
}

test "a_task_round_trips_and_its_revision_guards_a_stale_save" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t1");
    try fx.s.create(a, &t);
    try testing.expectEqual(@as(u64, 1), t.revision);
    try testing.expectEqualStrings("2001-09-09T01:46:40Z", t.created);

    var l1 = try fx.s.load(a, "t1");
    try testing.expectEqualStrings(try dump(a, t), try dump(a, l1));
    try testing.expectEqualStrings("héllo", l1.observations[0].text);
    try testing.expectEqualSlices(u8, &sha('c'), &l1.observations[0].artifacts[1]);
    try testing.expect(l1.observations[0].frame_after == null);
    try testing.expectEqual(@as(?u32, 7), l1.limits.max_requests);

    var l2 = try fx.s.load(a, "t1");
    l1.requests_used = 3;
    try fx.s.save(a, &l1);
    try testing.expectEqual(@as(u64, 2), l1.revision);
    l2.requests_used = 9;
    try testing.expectError(error.Stale, fx.s.save(a, &l2));
    const again = try fx.s.load(a, "t1");
    try testing.expectEqual(@as(u32, 3), again.requests_used);
    try testing.expectError(error.Exists, fx.s.create(a, &t));
}

test "a_move_the_table_refuses_changes_nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t2");
    try fx.s.create(a, &t);
    t.state = .running;
    try fx.s.save(a, &t);
    t.state = .succeeded;
    try fx.s.save(a, &t);
    const before = try fx.read("t2", "task.json");
    const rev = t.revision;
    t.state = .running;
    try testing.expectError(error.BadMove, fx.s.save(a, &t));
    try testing.expectEqual(rev, t.revision);
    try testing.expectEqualStrings(before, try fx.read("t2", "task.json"));
    try testing.expect(final(.stopped) and !final(.paused));
    try testing.expect(canMove(.running, .planning) and !canMove(.paused, .succeeded));
}

test "bad_task_ids_are_refused" {
    const long: [65]u8 = @splat('a');
    for ([_][]const u8{ "../x", "a/b", "", &long, "-x", "a b", "a\\b", ".." }) |id| try testing.expect(!Store.validId(id));
    for ([_][]const u8{ "a", "20261220T100000Z-ab12", "x_y-z", &(@as([64]u8, @splat('a'))) }) |id| try testing.expect(Store.validId(id));
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectError(error.BadId, fx.s.load(fx.a(), "../x"));
    try testing.expectError(error.BadId, fx.s.event(fx.a(), "a/b", "k", "{}"));
    try testing.expectError(error.BadId, fx.s.lock("-x"));
}

test "a_new_id_has_the_time_and_four_hex_digits" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const id = try fx.s.newId(fx.a());
    try testing.expectEqual(@as(usize, 21), id.len);
    try testing.expectEqualStrings("20010909T014640Z-", id[0..17]);
    for (id[17..]) |c| try testing.expect(std.ascii.isHex(c));
    try testing.expect(Store.validId(id));
}

test "events_chain_and_verify_finds_an_edited_line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t3");
    t.observations = &.{}; // the fixture's pictures are not stored
    try fx.s.create(a, &t);
    try testing.expectEqual(@as(u64, 2), try fx.s.event(a, "t3", "step", "{\"n\":1}"));
    try testing.expectEqual(@as(u64, 3), try fx.s.event(a, "t3", "step", "{\"n\":2}"));
    try testing.expectEqual(@as(u64, 4), try fx.s.event(a, "t3", "step", "{\"n\":3}"));
    const v = try fx.s.verify(a, "t3");
    try testing.expect(v.ok and v.bad_seq == null and v.bad_artifact == null);

    const all = try fx.s.events(a, "t3", 0, 100);
    try testing.expectEqual(@as(usize, 4), all.len);
    try testing.expect(std.mem.startsWith(u8, all[0], "{\"seq\":1,\"time\":\"2001-09-09T01:46:40Z\",\"kind\":\"created\",\"data\":"));
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("t3", &h, .{});
    const want = try std.fmt.allocPrint(a, "\"prev\":\"{x}\"}}", .{&h});
    try testing.expect(std.mem.endsWith(u8, all[0], want));
    const page = try fx.s.events(a, "t3", 1, 2);
    try testing.expectEqual(@as(usize, 2), page.len);
    try testing.expect(std.mem.startsWith(u8, page[0], "{\"seq\":2,"));

    const text = try fx.read("t3", "events.jsonl");
    const edited = try std.mem.replaceOwned(u8, a, text, "{\"n\":1}", "{\"n\":9}");
    try fx.write("t3", "events.jsonl", edited);
    const bad = try fx.s.verify(a, "t3");
    try testing.expect(!bad.ok);
    try testing.expectEqual(@as(?u64, 2), bad.bad_seq);
}

test "verify_finds_a_changed_artifact" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t4");
    t.observations = &.{}; // the fixture's pictures are not stored
    try fx.s.create(a, &t);
    const h = try fx.s.putArtifact("t4", "picture bytes");
    try testing.expect(fx.s.artifactOk("t4", h));
    try testing.expect(!fx.s.artifactOk("t4", sha('0')));
    try testing.expect((try fx.s.verify(a, "t4")).ok);
    const name = try std.fmt.allocPrint(a, "artifacts/{s}.png", .{&h});
    try fx.write("t4", name, "other bytes");
    try testing.expect(!fx.s.artifactOk("t4", h));
    const v = try fx.s.verify(a, "t4");
    try testing.expect(!v.ok);
    try testing.expectEqualSlices(u8, &h, &v.bad_artifact.?);
}

test "a_second_lock_is_busy" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var t = fullTask("t5");
    try fx.s.create(fx.a(), &t);
    try testing.expect(!fx.s.locked("t5"));
    var l = try fx.s.lock("t5");
    try testing.expect(fx.s.locked("t5"));
    try testing.expectError(error.Busy, fx.s.lock("t5"));
    l.release();
    try testing.expect(!fx.s.locked("t5"));
    var l2 = try fx.s.lock("t5");
    l2.release();
}

test "control_is_taken_once" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var t = fullTask("t6");
    try fx.s.create(fx.a(), &t);
    try testing.expect(fx.s.takeControl("t6") == null);
    try fx.s.writeControl("t6", .pause);
    try testing.expectEqual(Control.pause, fx.s.takeControl("t6").?);
    try testing.expect(fx.s.takeControl("t6") == null);
    try fx.s.writeControl("t6", .stop);
    try fx.s.writeControl("t6", .pause); // a stop is not downgraded
    try testing.expectEqual(Control.stop, fx.s.takeControl("t6").?);
}

test "redaction_keeps_only_lengths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "{\"text\":{\"length\":6},\"x\":{\"keys\":{\"length\":2}},\"n\":1}",
        try redactArgs(a, "{\"text\":\"héllo\",\"x\":{\"keys\":\"ab\"},\"n\":1}"),
    );
    try testing.expectEqualStrings(
        "{\"a\":[{\"value\":{\"length\":1}},\"keep\"]}",
        try redactArgs(a, "{\"a\":[{\"value\":\"x\"},\"keep\"]}"),
    );
    try testing.expectError(error.BadJson, redactArgs(a, "nope"));
    // a secret that is not a string is hidden too
    try testing.expectEqualStrings(
        "{\"value\":{\"redacted\":true},\"keys\":{\"redacted\":true},\"text\":{\"redacted\":true},\"n\":2}",
        try redactArgs(a, "{\"value\":1234,\"keys\":[\"ctrl\",\"a\"],\"text\":{\"x\":\"y\"},\"n\":2}"),
    );
}

test "headterm_run_keys_under_steps_send_are_redacted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // headterm_run: steps[].send is a list of keys, or a string with "literal"
    try testing.expectEqualStrings(
        "{\"name\":\"s\",\"command\":[\"sudo\",\"-k\"],\"steps\":[{\"send\":{\"redacted\":true}},{\"send\":{\"length\":7},\"literal\":true},{\"wait\":{\"text\":{\"length\":2}}}]}",
        try redactArgs(a, "{\"name\":\"s\",\"command\":[\"sudo\",\"-k\"],\"steps\":[{\"send\":[\"hunter2pass\",\"<Enter>\"]},{\"send\":\"pin1234\",\"literal\":true},{\"wait\":{\"text\":\"ok\"}}]}"),
    );
    // headterm_send: keys, a list
    try testing.expectEqualStrings(
        "{\"name\":\"s\",\"keys\":{\"redacted\":true}}",
        try redactArgs(a, "{\"name\":\"s\",\"keys\":[\"hunter2pass\",\"<Enter>\"]}"),
    );
}

test "pending_calls_are_kept_aside_and_gone_once_the_task_is_final" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("p1");
    t.observations = &.{};
    try fx.s.create(a, &t);
    try testing.expect(fx.s.getPending(a, "p1") == null);
    try fx.s.putPending(a, "p1", "{\"calls\":{}}");
    try testing.expectEqualStrings("{\"calls\":{}}", fx.s.getPending(a, "p1").?);
    t.state = .running;
    try fx.s.save(a, &t);
    try testing.expect(fx.s.getPending(a, "p1") != null);
    t.state = .stopped;
    try fx.s.save(a, &t);
    try testing.expect(fx.s.getPending(a, "p1") == null);
    try fx.s.putPending(a, "p1", "{}");
    // a temp file a crash left behind (it can hold typed text) goes too
    try fx.write("p1", "pending.json.tmp", "{\"calls\":{\"c1\":\"typed\"}}");
    fx.s.dropPending("p1");
    try testing.expect(fx.s.getPending(a, "p1") == null);
    try testing.expectError(error.FileNotFound, fx.read("p1", "pending.json.tmp"));
}

test "list_gives_ids_states_and_times_and_limits_take_the_stricter" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("b1");
    try fx.s.create(a, &t);
    var u = fullTask("a1");
    try fx.s.create(a, &u);
    u.state = .failed;
    try fx.s.save(a, &u);
    const l = try fx.s.list(a);
    try testing.expectEqual(@as(usize, 2), l.len);
    try testing.expectEqualStrings("a1", l[0].id);
    try testing.expectEqual(State.failed, l[0].state);
    const m = stricter(.{ .max_steps = 10, .max_requests = null }, .{ .max_turns = 5, .max_requests = 3 });
    try testing.expectEqual(@as(u32, 10), m.max_steps);
    try testing.expectEqual(@as(u32, 5), m.max_turns);
    try testing.expectEqual(@as(?u32, 3), m.max_requests);
}

test "a_torn_append_is_repaired_and_the_seq_stays_contiguous" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t7");
    try fx.s.create(a, &t);
    _ = try fx.s.event(a, "t7", "step", "{\"n\":1}");
    const text = try fx.read("t7", "events.jsonl");
    try fx.write("t7", "events.jsonl", try std.fmt.allocPrint(a, "{s}{{\"seq\":3,\"time\":\"2001", .{text}));
    try testing.expectEqual(@as(u64, 4), try fx.s.event(a, "t7", "step", "{\"n\":2}"));
    try testing.expectEqual(@as(u64, 5), try fx.s.event(a, "t7", "step", "{\"n\":3}"));
    const lines = try fx.s.events(a, "t7", 2, 100);
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expect(std.mem.startsWith(u8, lines[1], "{\"seq\":4,"));
    const v = try fx.s.verify(a, "t7");
    try testing.expect(!v.ok);
    try testing.expectEqual(@as(?u64, 3), v.bad_seq);
}

test "verify_finds_a_deleted_artifact_the_task_refers_to" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t8");
    try fx.s.create(a, &t);
    const pic = try fx.s.putArtifact("t8", "a picture");
    var obs = [_]Obs{test_obs[0]};
    const refs = [_][64]u8{pic};
    obs[0].artifacts = &refs;
    t.observations = &obs;
    try fx.s.save(a, &t);
    try testing.expect((try fx.s.verify(a, "t8")).ok);
    const name = try std.fmt.allocPrint(a, "{s}/tasks/t8/artifacts/{s}.png", .{ fx.s.home, &pic });
    try Io.Dir.cwd().deleteFile(testing.io, name);
    const v = try fx.s.verify(a, "t8");
    try testing.expect(!v.ok);
    try testing.expectEqualSlices(u8, &pic, &v.bad_artifact.?);
}

test "verify_finds_an_edited_or_cut_off_last_line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    var t = fullTask("t9");
    try fx.s.create(a, &t);
    _ = try fx.s.event(a, "t9", "step", "{\"n\":1}");
    _ = try fx.s.event(a, "t9", "step", "{\"n\":2}");
    const text = try fx.read("t9", "events.jsonl");
    try fx.write("t9", "events.jsonl", try std.mem.replaceOwned(u8, a, text, "{\"n\":2}", "{\"n\":7}"));
    var v = try fx.s.verify(a, "t9");
    try testing.expect(!v.ok);
    try testing.expectEqual(@as(?u64, 3), v.bad_seq);
    // cut the last line off
    const cut = std.mem.lastIndexOf(u8, std.mem.trimEnd(u8, text, "\n"), "\n").?;
    try fx.write("t9", "events.jsonl", text[0 .. cut + 1]);
    v = try fx.s.verify(a, "t9");
    try testing.expect(!v.ok);
    try testing.expectEqual(@as(?u64, 3), v.bad_seq);
}
