//! MCP server over stdio: newline-delimited JSON-RPC 2.0 on stdin/stdout. Exposes
//! trigrep_search, trigrep_index and trigrep_status. Nothing but protocol messages is
//! ever written to stdout.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const engine = @import("engine.zig");
const search = @import("search.zig");
const watch = @import("watch.zig");
const plat = @import("plat.zig");
const version = @import("main.zig").version;

const Value = std.json.Value;

const known_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };
const default_version = "2025-06-18";
const default_max_results = 200;

const search_schema =
    \\{"type":"object","properties":{
    \\"pattern":{"type":"string","description":"Regex (ripgrep syntax: classes, \\b, \\w, alternation, repetition; no lookaround or backreferences). Use fixed_strings for literal text."},
    \\"path":{"type":"string","description":"Directory or file to search. Default: the server's working directory."},
    \\"ignore_case":{"type":"boolean"},
    \\"fixed_strings":{"type":"boolean","description":"Treat pattern as literal text."},
    \\"word":{"type":"boolean","description":"Whole words only."},
    \\"glob":{"type":"array","items":{"type":"string"},"description":"Only paths matching these globs, e.g. [\"*.ts\", \"!*.test.ts\"]."},
    \\"output":{"type":"string","enum":["lines","files","count"],"description":"lines: path:line:text (default); files: matching paths; count: path:count."},
    \\"max_results":{"type":"integer","minimum":1,"description":"Stop after this many output lines (default 200)."},
    \\"max_per_file":{"type":"integer","minimum":1,"description":"At most this many matching lines per file."},
    \\"type":{"type":"array","items":{"type":"string"},"description":"Only these file types, e.g. [\"rust\"] or [\"ts\", \"js\"] (ripgrep's names)."},
    \\"only_matching":{"type":"boolean","description":"Print only the matched text (like rg -o), one match per line."},
    \\"context":{"type":"integer","minimum":0,"description":"Lines of context before and after each match (like rg -C). Context lines are path-N-text; groups are separated by --."}
    \\},"required":["pattern"]}
;

const path_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Directory. Default: the server's working directory."}}}
;

const tools_json = "{\"tools\":[" ++
    "{\"name\":\"trigrep_search\",\"description\":\"Search file contents by regex, ripgrep-style, using a trigram index: much faster than grep or rg on large repos, and results always include edits made since indexing. Returns path:line:text lines. The first search in a repo builds the index (seconds on very large repos). Respects .gitignore; skips hidden and binary files.\",\"inputSchema\":" ++ oneLine(search_schema) ++ "}," ++
    "{\"name\":\"trigrep_index\",\"description\":\"Rebuild the search index for a directory, e.g. after switching branches or a large pull. Optional: searches stay correct without it, they just slow down when many files changed.\",\"inputSchema\":" ++ oneLine(path_schema) ++ "}," ++
    "{\"name\":\"trigrep_status\",\"description\":\"Show which index covers a directory and how many files changed since it was built.\",\"inputSchema\":" ++ oneLine(path_schema) ++ "}" ++
    "]}";

/// Messages are newline-delimited, so the schemas written above across lines must not
/// contain raw newlines.
fn oneLine(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var buf: [text.len]u8 = undefined;
        var n: usize = 0;
        for (text) |c| {
            if (c != '\n') {
                buf[n] = c;
                n += 1;
            }
        }
        const final = buf[0..n].*;
        return &final;
    }
}

/// Watchers started by this server, one per searched root. The first search of a root
/// walks the tree and seeds its watcher; later searches only re-check what changed.
pub const Registry = struct {
    gpa: Allocator,
    watchers: std.StringHashMapUnmanaged(*watch.Watcher) = .empty,

    pub fn deinit(r: *Registry) void {
        var it = r.watchers.valueIterator();
        while (it.next()) |w| w.*.destroy();
        r.watchers.deinit(r.gpa);
    }

    pub fn hook(r: *Registry) engine.WatchHook {
        return .{ .ptr = r, .changes = changes, .seeded = seeded, .rebased = rebased, .auto_update = true };
    }

    fn get(r: *Registry, root: []const u8) ?*watch.Watcher {
        return r.watchers.get(root);
    }

    fn changes(ptr: *anyopaque, arena: Allocator, io: Io, root: []const u8, _: []const u8, build_id: u64) ?watch.Changes {
        if (!watch.supported) return null;
        const r: *Registry = @ptrCast(@alignCast(ptr));
        const w = r.watchers.get(root) orelse blk: {
            const nw = watch.Watcher.create(r.gpa, io, root, true) catch return null;
            r.watchers.put(r.gpa, nw.root, nw) catch {
                nw.destroy();
                return null;
            };
            break :blk nw;
        };
        const ch = w.changes(arena, build_id) catch return null;
        if (ch.full) w.beginSeed();
        return ch;
    }

    fn seeded(ptr: *anyopaque, root: []const u8, build_id: u64, changed: []const []const u8) u64 {
        const r: *Registry = @ptrCast(@alignCast(ptr));
        if (r.watchers.get(root)) |w| return w.seed(build_id, changed);
        return 0;
    }

    fn rebased(ptr: *anyopaque, root: []const u8, seq: u64, new_state: u64) void {
        const r: *Registry = @ptrCast(@alignCast(ptr));
        if (r.watchers.get(root)) |w| w.rebased(seq, new_state);
    }
};

const RpcError = struct { code: i32, message: []const u8 };

const ToolResult = struct { text: []const u8, is_error: bool = false };

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Reads a tool's arguments. One of the wrong type or out of range is
/// error.BadArgument, with `message` saying which; JSON null counts as left out.
const Args = struct {
    obj: std.json.ObjectMap,
    arena: Allocator,
    message: []const u8 = "",

    const Error = error{ BadArgument, OutOfMemory };

    fn bad(a: *Args, comptime fmt: []const u8, args: anytype) Error {
        a.message = try std.fmt.allocPrint(a.arena, fmt, args);
        return error.BadArgument;
    }

    fn get(a: *Args, key: []const u8) ?Value {
        const v = a.obj.get(key) orelse return null;
        return if (v == .null) null else v;
    }

    fn string(a: *Args, key: []const u8) Error!?[]const u8 {
        const v = a.get(key) orelse return null;
        return if (v == .string) v.string else a.bad("{s} must be a string", .{key});
    }

    fn boolean(a: *Args, key: []const u8) Error!bool {
        const v = a.get(key) orelse return false;
        return if (v == .bool) v.bool else a.bad("{s} must be true or false", .{key});
    }

    /// A whole number, `min` or more.
    fn int(a: *Args, key: []const u8, min: usize) Error!?usize {
        const v = a.get(key) orelse return null;
        if (v == .integer and v.integer >= min) return @intCast(v.integer);
        return a.bad("{s} must be a whole number, {d} or more", .{ key, min });
    }

    /// An array of strings; one string is taken as an array of one.
    fn strings(a: *Args, key: []const u8) Error![]const []const u8 {
        const v = a.get(key) orelse return &.{};
        var list: std.ArrayList([]const u8) = .empty;
        switch (v) {
            .string => |one| try list.append(a.arena, one),
            .array => |arr| for (arr.items) |it| {
                if (it != .string) return a.bad("{s} must be an array of strings", .{key});
                try list.append(a.arena, it.string);
            },
            else => return a.bad("{s} must be an array of strings", .{key}),
        }
        return list.items;
    }
};

/// The search a `trigrep_search` call asks for.
fn searchRequest(a: *Args) Args.Error!engine.Request {
    const pattern = (try a.string("pattern")) orelse return a.bad("missing argument: pattern", .{});
    const mode: search.Mode = if (try a.string("output")) |o|
        (if (std.mem.eql(u8, o, "lines")) .lines else if (std.mem.eql(u8, o, "files")) .files_with_matches else if (std.mem.eql(u8, o, "count")) .count else return a.bad("output must be \"lines\", \"files\" or \"count\"", .{}))
    else
        .lines;
    return .{
        .pattern = pattern,
        .path = try a.string("path"),
        .opts = .{ .ignore_case = try a.boolean("ignore_case"), .fixed_string = try a.boolean("fixed_strings"), .word = try a.boolean("word") },
        .mode = mode,
        .max_count = try a.int("max_per_file", 1),
        .context = if (try a.int("context", 0)) |c| .{ .before = c, .after = c } else .{},
        .globs = try a.strings("glob"),
        .types = try a.strings("type"),
        .only_matching = try a.boolean("only_matching"),
        .limit = (try a.int("max_results", 1)) orelse default_max_results,
    };
}

fn toolSearch(gpa: Allocator, arena: Allocator, io: Io, env: Environ, reg: ?*Registry, args: std.json.ObjectMap) !ToolResult {
    var a = Args{ .obj = args, .arena = arena };
    var req = searchRequest(&a) catch |err| switch (err) {
        error.BadArgument => return .{ .text = a.message, .is_error = true },
        error.OutOfMemory => return err,
    };
    req.watch = if (reg) |r| r.hook() else null;
    var aw = std.Io.Writer.Allocating.init(arena);
    var diag = engine.Diag{};
    const outcome = engine.run(gpa, arena, io, env, req, &aw.writer, &diag) catch |err| {
        return .{ .text = if (err == error.Failed) diag.message else @errorName(err), .is_error = true };
    };
    const w = &aw.writer;
    if (outcome.totals.lines_written == 0) try w.writeAll("No matches.\n");
    if (outcome.totals.truncated)
        try w.print("[stopped at {d} lines; narrow the pattern, add a glob or path, or raise max_results]\n", .{req.limit.?});
    if (outcome.built_index) |b| try w.print("[{s}]\n", .{b});
    if (outcome.updated_index) |u| try w.print("[{s}]\n", .{u});
    if (outcome.note) |n| try w.print("[{s}]\n", .{n});
    return .{ .text = aw.written() };
}

/// The `path` argument of `trigrep_index` and `trigrep_status`, resolved.
/// Null after putting the reason in `problem`.
fn pathArg(arena: Allocator, io: Io, args: std.json.ObjectMap, problem: *[]const u8) !?[]const u8 {
    var a = Args{ .obj = args, .arena = arena };
    const path = a.string("path") catch |err| switch (err) {
        error.BadArgument => {
            problem.* = a.message;
            return null;
        },
        error.OutOfMemory => return err,
    };
    var diag = engine.Diag{};
    return engine.resolve(arena, io, path, &diag) catch {
        problem.* = diag.message;
        return null;
    };
}

fn toolIndex(gpa: Allocator, arena: Allocator, io: Io, env: Environ, reg: ?*Registry, args: std.json.ObjectMap) !ToolResult {
    var problem: []const u8 = "";
    const target = (try pathArg(arena, io, args, &problem)) orelse return .{ .text = problem, .is_error = true };
    const w = if (reg) |r| r.get(target) else null;
    const at = if (w) |x| x.mark() else 0;
    const b = engine.buildIndex(gpa, arena, io, env, target, null) catch |err|
        return .{ .text = try std.fmt.allocPrint(arena, "indexing failed: {s}", .{@errorName(err)}), .is_error = true };
    // Changes the rebuild saw are in the new index; keep only what happened after it began.
    if (w) |x| x.rebased(at, b.stats.build_id);
    return .{ .text = try engine.describeBuild(arena, target, b) };
}

fn toolStatus(arena: Allocator, io: Io, env: Environ, args: std.json.ObjectMap) !ToolResult {
    var problem: []const u8 = "";
    const target = (try pathArg(arena, io, args, &problem)) orelse return .{ .text = problem, .is_error = true };
    const st = (try engine.status(arena, io, env, target)) orelse
        return .{ .text = try std.fmt.allocPrint(arena, "No index covers {s} yet; the first trigrep_search there builds one.", .{target}) };
    return .{ .text = try engine.describeStatus(arena, st) };
}

fn writeResponse(w: *std.Io.Writer, id: Value, result_json: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":");
    try w.writeAll(result_json);
    try w.writeAll("}");
}

fn writeError(w: *std.Io.Writer, id: Value, e: RpcError) !void {
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = e.code, .message = e.message },
    }, .{}, w);
}

/// Handles one JSON-RPC message and writes the reply (if any) to `w`. Returns false
/// when the message was a notification (nothing written).
pub fn handle(gpa: Allocator, arena: Allocator, io: Io, env: Environ, reg: ?*Registry, line: []const u8, w: *std.Io.Writer) !bool {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch {
        try writeError(w, .null, .{ .code = -32700, .message = "parse error" });
        return true;
    };
    if (parsed != .object) {
        try writeError(w, .null, .{ .code = -32600, .message = "invalid request" });
        return true;
    }
    const msg = parsed.object;
    const id = msg.get("id") orelse return false; // notification: no reply
    const method = str(msg, "method") orelse {
        try writeError(w, id, .{ .code = -32600, .message = "invalid request" });
        return true;
    };
    const params: std.json.ObjectMap = if (msg.get("params")) |p| (if (p == .object) p.object else .empty) else .empty;

    if (std.mem.eql(u8, method, "initialize")) {
        var proto: []const u8 = default_version;
        if (str(params, "protocolVersion")) |v| for (known_versions) |k| {
            if (std.mem.eql(u8, v, k)) proto = k;
        };
        const result = try std.fmt.allocPrint(arena,
            \\{{"protocolVersion":"{s}","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"trigrep","version":"{s}"}},"instructions":"trigrep_search is a fast, index-backed replacement for grep/rg over the repository; prefer it for content searches."}}
        , .{ proto, version });
        try writeResponse(w, id, result);
    } else if (std.mem.eql(u8, method, "ping")) {
        try writeResponse(w, id, "{}");
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try writeResponse(w, id, tools_json);
    } else if (std.mem.eql(u8, method, "tools/call")) {
        const name = str(params, "name") orelse {
            try writeError(w, id, .{ .code = -32602, .message = "missing tool name" });
            return true;
        };
        const args: std.json.ObjectMap = if (params.get("arguments")) |a| (if (a == .object) a.object else .empty) else .empty;
        const result: ToolResult = if (std.mem.eql(u8, name, "trigrep_search"))
            try toolSearch(gpa, arena, io, env, reg, args)
        else if (std.mem.eql(u8, name, "trigrep_index"))
            try toolIndex(gpa, arena, io, env, reg, args)
        else if (std.mem.eql(u8, name, "trigrep_status"))
            try toolStatus(arena, io, env, args)
        else {
            try writeError(w, id, .{ .code = -32602, .message = "unknown tool" });
            return true;
        };
        var aw = std.Io.Writer.Allocating.init(arena);
        try std.json.Stringify.value(.{
            .content = .{.{ .type = "text", .text = result.text }},
            .isError = result.is_error,
        }, .{}, &aw.writer);
        try writeResponse(w, id, aw.written());
    } else {
        try writeError(w, id, .{ .code = -32601, .message = "method not found" });
    }
    return true;
}

pub fn serve(gpa: Allocator, io: Io, env: Environ) !void {
    const in_buf = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(in_buf);
    var reader = Io.File.stdin().readerStreaming(io, in_buf);
    const r = &reader.interface;
    var out_buf: [1 << 16]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &writer.interface;
    var reg = Registry{ .gpa = gpa };
    defer reg.deinit();

    while (true) {
        const raw = (r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Skip the rest of an oversized line and report it.
                _ = r.discardDelimiterInclusive('\n') catch return;
                try writeError(w, .null, .{ .code = -32700, .message = "message too long" });
                try w.writeByte('\n');
                try w.flush();
                continue;
            },
            else => return err,
        }) orelse return;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const replied = handle(gpa, arena_state.allocator(), io, env, &reg, line, w) catch |err| blk: {
            std.debug.print("trigrep mcp: {s}\n", .{@errorName(err)});
            break :blk false;
        };
        if (replied) {
            try w.writeByte('\n');
            try w.flush();
        }
    }
}

// ---------------------------------------------------------------------------
// Tests

fn call(line: []const u8) ![]u8 {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    _ = try handle(gpa, arena.allocator(), std.testing.io, std.testing.environ, null, line, &aw.writer);
    return gpa.dupe(u8, aw.written());
}

test "initialize echoes a known protocol version" {
    const gpa = std.testing.allocator;
    const a = try call(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}
    );
    defer gpa.free(a);
    try std.testing.expect(std.mem.find(u8, a, "\"protocolVersion\":\"2025-03-26\"") != null);
    try std.testing.expect(std.mem.find(u8, a, "\"id\":1") != null);
    try std.testing.expect(std.mem.find(u8, a, "\"capabilities\":{\"tools\":{}}") != null);
    const b = try call(
        \\{"jsonrpc":"2.0","id":"x","method":"initialize","params":{"protocolVersion":"1999-01-01"}}
    );
    defer gpa.free(b);
    try std.testing.expect(std.mem.find(u8, b, "\"protocolVersion\":\"" ++ default_version ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, b, "\"id\":\"x\"") != null);
}

test "notifications get no reply; errors are JSON-RPC errors" {
    const gpa = std.testing.allocator;
    const a = try call(
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    );
    defer gpa.free(a);
    try std.testing.expectEqualStrings("", a);
    const b = try call("{not json");
    defer gpa.free(b);
    try std.testing.expect(std.mem.find(u8, b, "-32700") != null);
    const c = try call(
        \\{"jsonrpc":"2.0","id":2,"method":"nope"}
    );
    defer gpa.free(c);
    try std.testing.expect(std.mem.find(u8, c, "-32601") != null);
}

test "tools/list is valid JSON with three tools" {
    const gpa = std.testing.allocator;
    const a = try call(
        \\{"jsonrpc":"2.0","id":3,"method":"tools/list"}
    );
    defer gpa.free(a);
    const parsed = try std.json.parseFromSlice(Value, gpa, a, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.findScalar(u8, a, '\n') == null);
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array;
    try std.testing.expectEqual(@as(usize, 3), tools.items.len);
    for (tools.items) |t| try std.testing.expect(t.object.get("inputSchema").? == .object);
}

/// An environment for tests: indexes go to `dir`, never to the user's cache directory.
const TestEnv = struct {
    env: Environ,

    const key = "TRIGREP_INDEX_DIR";
    const win = struct {
        extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) std.os.windows.BOOL;
    };

    fn init(arena: Allocator, dir: []const u8) !TestEnv {
        if (plat.windows) {
            // The environment there is the process's own: set the variable for
            // this test and take it away again in `deinit`.
            const value = try std.unicode.wtf8ToWtf16LeAllocZ(arena, dir);
            if (win.SetEnvironmentVariableW(std.unicode.wtf8ToWtf16LeStringLiteral(key), value) == .FALSE) return error.SkipZigTest;
            return .{ .env = std.testing.environ };
        }
        const entry = try std.fmt.allocPrintSentinel(arena, key ++ "={s}", .{dir}, 0);
        const block = try arena.allocSentinel(?[*:0]const u8, 1, null);
        block[0] = entry.ptr;
        return .{ .env = .{ .block = .{ .slice = block } } };
    }

    fn deinit(_: TestEnv) void {
        if (plat.windows) _ = win.SetEnvironmentVariableW(std.unicode.wtf8ToWtf16LeStringLiteral(key), null);
    }
};

/// A temporary folder with a `repo` to search and an `idx` for its index.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    repo: []const u8 = "",
    test_env: TestEnv = undefined,
    reg: Registry,

    fn init(f: *Fixture) !void {
        const io = std.testing.io;
        f.* = .{
            .tmp = std.testing.tmpDir(.{ .iterate = true }),
            .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator),
            .reg = .{ .gpa = std.testing.allocator },
        };
        errdefer f.tmp.cleanup();
        errdefer f.arena_state.deinit();
        const arena = f.arena_state.allocator();
        try f.tmp.dir.createDirPath(io, "idx");
        // .git: without it the index would be of the repository these tests run in.
        try f.tmp.dir.createDirPath(io, "repo/.git");
        try f.tmp.dir.createDirPath(io, "repo/sub");
        try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "one needle\ntwo\nneedle three \"quoted\"\n" });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/b.txt", .data = "needle in b\n" });
        // With forward slashes on Windows too, as `engine.resolve` gives paths.
        f.repo = plat.slashes(try f.tmp.dir.realPathFileAlloc(io, "repo", arena));
        f.test_env = try TestEnv.init(arena, try f.tmp.dir.realPathFileAlloc(io, "idx", arena));
    }

    fn deinit(f: *Fixture) void {
        // The watchers first: they hold the folder open.
        f.reg.deinit();
        f.test_env.deinit();
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    const Reply = struct { text: []const u8, is_error: bool };

    /// One `tools/call` through `handle`, as a client sends it. `args` is a
    /// struct that becomes the JSON `arguments`.
    fn tool(f: *Fixture, name: []const u8, args: anytype) !Reply {
        const arena = f.arena_state.allocator();
        const line = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 7,
            .method = "tools/call",
            .params = .{ .name = name, .arguments = args },
        }, .{});
        var aw = std.Io.Writer.Allocating.init(arena);
        try std.testing.expect(try handle(std.testing.allocator, arena, std.testing.io, f.test_env.env, &f.reg, line, &aw.writer));
        const reply = try std.json.parseFromSliceLeaky(Value, arena, aw.written(), .{});
        const result = reply.object.get("result") orelse {
            std.debug.print("no result: {s}\n", .{aw.written()});
            return error.TestUnexpectedResult;
        };
        return .{
            .text = result.object.get("content").?.array.items[0].object.get("text").?.string,
            .is_error = result.object.get("isError").?.bool,
        };
    }
};

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "tools/call trigrep_search: builds the index, sees later edits, limits and output kinds" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    const arena = f.arena_state.allocator();

    try std.testing.expect((try engine.findIndex(arena, io, f.test_env.env, f.repo)) == null);
    const first = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo });
    try std.testing.expect(!first.is_error);
    try std.testing.expect(has(first.text, "/a.txt:1:one needle\n"));
    try std.testing.expect(has(first.text, "/a.txt:3:needle three \"quoted\"\n"));
    try std.testing.expect(has(first.text, "/sub/b.txt:1:needle in b\n"));
    try std.testing.expect(has(first.text, "[indexed "));
    try std.testing.expect((try engine.findIndex(arena, io, f.test_env.env, f.repo)) != null);

    // A file written after indexing is found, and the index is not rebuilt for it.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/c.txt", .data = "fresh needle\n" });
    const second = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo });
    try std.testing.expect(has(second.text, "/c.txt:1:fresh needle\n"));
    try std.testing.expect(has(second.text, "/a.txt:1:one needle\n"));
    try std.testing.expect(!has(second.text, "[indexed "));

    const one = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .max_results = 1 });
    try std.testing.expect(has(one.text, "[stopped at 1 lines"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, one.text, "\n"));

    const files = try f.tool("trigrep_search", .{ .pattern = "NEEDLE", .path = f.repo, .ignore_case = true, .output = "files", .glob = .{"*.txt"} });
    try std.testing.expect(has(files.text, "/sub/b.txt\n") and !has(files.text, "b.txt:"));
    const count = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .output = "count" });
    try std.testing.expect(has(count.text, "/a.txt:2\n"));
    const sub = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .glob = .{"sub/**"}, .max_per_file = 1, .context = 0 });
    try std.testing.expect(has(sub.text, "/sub/b.txt:1:") and !has(sub.text, "/a.txt"));

    const none = try f.tool("trigrep_search", .{ .pattern = "zzzqqq", .path = f.repo });
    try std.testing.expect(!none.is_error);
    try std.testing.expectEqualStrings("No matches.\n", none.text);

    const bad = try f.tool("trigrep_search", .{ .pattern = "(", .path = f.repo });
    try std.testing.expect(bad.is_error);
    try std.testing.expectEqualStrings("invalid pattern: missing )", bad.text);
    const nowhere = try f.tool("trigrep_search", .{ .pattern = "needle", .path = try std.fmt.allocPrint(arena, "{s}/missing", .{f.repo}) });
    try std.testing.expect(nowhere.is_error);
}

test "tools/call trigrep_index and trigrep_status" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;

    const before = try f.tool("trigrep_status", .{ .path = f.repo });
    try std.testing.expect(!before.is_error);
    try std.testing.expect(has(before.text, "No index covers "));

    const built = try f.tool("trigrep_index", .{ .path = f.repo });
    try std.testing.expect(!built.is_error);
    try std.testing.expect(std.mem.startsWith(u8, built.text, "indexed "));
    try std.testing.expect(has(built.text, ": 2 files (0 binary)"));

    const clean = try f.tool("trigrep_status", .{ .path = f.repo });
    try std.testing.expect(has(clean.text, "files:    2 indexed"));
    try std.testing.expect(has(clean.text, "changed:  0 modified, 0 new, 0 deleted"));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "a longer file than before\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/new.txt", .data = "new\n" });
    try f.tmp.dir.deleteFile(io, "repo/sub/b.txt");
    const dirty = try f.tool("trigrep_status", .{ .path = f.repo });
    try std.testing.expect(has(dirty.text, "changed:  1 modified, 1 new, 1 deleted"));

    // A rebuild takes the changes in; a search right after it uses the new index.
    const rebuilt = try f.tool("trigrep_index", .{ .path = f.repo });
    try std.testing.expect(has(rebuilt.text, ": 2 files (0 binary)"));
    const found = try f.tool("trigrep_search", .{ .pattern = "longer", .path = f.repo });
    try std.testing.expect(has(found.text, "/a.txt:1:a longer file than before\n"));
    try std.testing.expect(!has(found.text, "[indexed "));

    const missing = try f.tool("trigrep_index", .{ .path = try std.fmt.allocPrint(f.arena_state.allocator(), "{s}/missing", .{f.repo}) });
    try std.testing.expect(missing.is_error);
}

test "tools/call: an argument of the wrong type or out of range is a tool error" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Case = struct { reply: Fixture.Reply, want: []const u8 };
    const cases = [_]Case{
        .{ .reply = try f.tool("trigrep_search", .{ .path = f.repo }), .want = "missing argument: pattern" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = 5, .path = f.repo }), .want = "pattern must be a string" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = 5 }), .want = "path must be a string" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .max_results = 0 }), .want = "max_results must be a whole number, 1 or more" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .max_results = "50" }), .want = "max_results must be a whole number, 1 or more" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .max_per_file = -1 }), .want = "max_per_file must be a whole number, 1 or more" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .context = -1 }), .want = "context must be a whole number, 0 or more" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .context = 1.5 }), .want = "context must be a whole number, 0 or more" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .output = "json" }), .want = "output must be \"lines\", \"files\" or \"count\"" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .glob = .{ "*.txt", 1 } }), .want = "glob must be an array of strings" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .type = true }), .want = "type must be an array of strings" },
        .{ .reply = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .ignore_case = "yes" }), .want = "ignore_case must be true or false" },
        .{ .reply = try f.tool("trigrep_index", .{ .path = 5 }), .want = "path must be a string" },
        .{ .reply = try f.tool("trigrep_status", .{ .path = .{"x"} }), .want = "path must be a string" },
    };
    for (cases) |c| {
        try std.testing.expect(c.reply.is_error);
        try std.testing.expectEqualStrings(c.want, c.reply.text);
    }
    // null is the same as leaving the argument out.
    const ok = try f.tool("trigrep_search", .{ .pattern = "needle", .path = f.repo, .max_results = null, .glob = null, .output = null });
    try std.testing.expect(!ok.is_error);
    try std.testing.expect(has(ok.text, "/a.txt:1:one needle\n"));
}
