//! headrun.ini: the planner and executor models and the targets.
const std = @import("std");
const ini = @import("ini.zig");

pub const Api = enum { anthropic, openai };

pub const Model = struct {
    api: Api,
    url: []const u8,
    model: []const u8,
    /// The environment variable holding the key; the key itself is never stored.
    key_env: []const u8,
    max_tokens: u32 = 8192,
};

/// Command lines as written. `desk` is set whenever `desktop` is.
pub const Target = struct {
    name: []const u8,
    desktop: ?[]const u8,
    desk: ?[]const u8,
    terminal: ?[]const u8,
};

/// The executor is the planner's when the file has no `[model executor]`.
pub const Config = struct {
    planner: Model,
    executor: Model,
    targets: []const Target,
};

pub const Bad = struct { line: u32, why: []const u8 };
/// `bad.line` is 0 when the fault is a whole-file one (a missing section).
pub const Parsed = union(enum) { ok: Config, bad: Bad };

fn bad(line: usize, why: []const u8) Parsed {
    return .{ .bad = .{ .line = @intCast(line), .why = why } };
}

const Group = struct { kind: []const u8, name: []const u8, line: usize, fields: []const ini.Entry };

/// Reads the text of headrun.ini. Everything is allocated in `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Parsed {
    return parseInner(arena, text) catch |e| switch (e) {
        error.OutOfMemory => bad(0, "out of memory"),
    };
}

fn parseInner(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    var bad_line: usize = 0;
    const entries = ini.parse(arena, text, &bad_line) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadIni => return bad(bad_line, "not a [section] or key = value line"),
    };
    var groups: std.ArrayList(Group) = .empty;
    for (entries, 0..) |en, i| {
        if (en.key.len != 0) continue; // a header marker starts a group
        var end = i + 1;
        while (end < entries.len and entries[end].key.len != 0) end += 1;
        try groups.append(arena, .{ .kind = en.section, .name = en.name, .line = en.line, .fields = entries[i + 1 .. end] });
    }

    var planner: ?Model = null;
    var executor: ?Model = null;
    var targets: std.ArrayList(Target) = .empty;
    for (groups.items) |g| {
        if (std.mem.eql(u8, g.kind, "model")) {
            const is_planner = std.mem.eql(u8, g.name, "planner");
            if (!is_planner and !std.mem.eql(u8, g.name, "executor")) return bad(g.line, "a model section is [model planner] or [model executor]");
            if ((is_planner and planner != null) or (!is_planner and executor != null)) return bad(g.line, "this model section appears twice");
            switch (try parseModel(g)) {
                .bad => |b| return .{ .bad = b },
                .ok => |m| if (is_planner) {
                    planner = m;
                } else {
                    executor = m;
                },
            }
        } else if (std.mem.eql(u8, g.kind, "target")) {
            for (targets.items) |t| if (std.mem.eql(u8, t.name, g.name)) return bad(g.line, "this target appears twice");
            switch (try parseTarget(g)) {
                .bad => |b| return .{ .bad = b },
                .ok => |t| try targets.append(arena, t),
            }
        } else return bad(g.line, "a section is [model planner], [model executor] or [target NAME]");
    }
    const p = planner orelse return bad(0, "no [model planner] section");
    if (targets.items.len == 0) return bad(0, "no [target NAME] section");
    return .{ .ok = .{ .planner = p, .executor = executor orelse p, .targets = targets.items } };
}

const ModelResult = union(enum) { ok: Model, bad: Bad };

fn parseModel(g: Group) error{OutOfMemory}!ModelResult {
    var api: ?Api = null;
    var url: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var key_env: ?[]const u8 = null;
    var max_tokens: u32 = 8192;
    for (g.fields) |f| {
        if (std.mem.eql(u8, f.key, "api")) {
            api = std.meta.stringToEnum(Api, f.value) orelse return badModel(f.line, "api is anthropic or openai");
        } else if (std.mem.eql(u8, f.key, "url")) {
            url = f.value;
        } else if (std.mem.eql(u8, f.key, "model")) {
            model = f.value;
        } else if (std.mem.eql(u8, f.key, "key_env")) {
            if (!validEnvName(f.value)) return badModel(f.line, "key_env is an environment variable name: A-Z, 0-9 and _, not starting with a digit");
            key_env = f.value;
        } else if (std.mem.eql(u8, f.key, "max_tokens")) {
            max_tokens = std.fmt.parseInt(u32, f.value, 10) catch return badModel(f.line, "max_tokens is a whole number");
            if (max_tokens == 0) return badModel(f.line, "max_tokens is at least 1");
        } else return badModel(f.line, "unknown key in a model section (api, url, model, key_env, max_tokens)");
    }
    const a = api orelse return badModel(g.line, "the model section needs api");
    const m = model orelse return badModel(g.line, "the model section needs model");
    if (m.len == 0) return badModel(g.line, "model is empty");
    const k = key_env orelse return badModel(g.line, "the model section needs key_env");
    const u = url orelse switch (a) {
        .anthropic => "https://api.anthropic.com",
        .openai => return badModel(g.line, "the model section needs url"),
    };
    return .{ .ok = .{ .api = a, .url = u, .model = m, .key_env = k, .max_tokens = max_tokens } };
}

fn badModel(line: usize, why: []const u8) ModelResult {
    return .{ .bad = .{ .line = @intCast(line), .why = why } };
}

const TargetResult = union(enum) { ok: Target, bad: Bad };

fn parseTarget(g: Group) error{OutOfMemory}!TargetResult {
    if (!validName(g.name)) return badTarget(g.line, "a target name is 1 to 32 of a-z, 0-9, - and _");
    var desktop: ?[]const u8 = null;
    var desk: ?[]const u8 = null;
    var terminal: ?[]const u8 = null;
    for (g.fields) |f| {
        const slot: *?[]const u8 = if (std.mem.eql(u8, f.key, "desktop"))
            &desktop
        else if (std.mem.eql(u8, f.key, "desk"))
            &desk
        else if (std.mem.eql(u8, f.key, "terminal"))
            &terminal
        else
            return badTarget(f.line, "unknown key in a target section (desktop, desk, terminal)");
        if (f.value.len == 0) return badTarget(f.line, "this value is empty");
        slot.* = f.value;
    }
    if (desktop == null and terminal == null) return badTarget(g.line, "a target needs desktop or terminal");
    if (desktop != null and desk == null) return badTarget(g.line, "desktop needs desk, the desktop's name in deskmcp's desks.ini");
    return .{ .ok = .{ .name = g.name, .desktop = desktop, .desk = desk, .terminal = terminal } };
}

fn badTarget(line: usize, why: []const u8) TargetResult {
    return .{ .bad = .{ .line = @intCast(line), .why = why } };
}

fn validEnvName(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

pub fn target(c: Config, name: []const u8) ?Target {
    for (c.targets) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// Hex SHA-256 over what a task's behaviour depends on: both models' api,
/// url and model, and the target's fields. Not key_env, not max_tokens.
pub fn configSha(arena: std.mem.Allocator, c: Config, t: Target) ![64]u8 {
    _ = arena;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    inline for (.{ c.planner, c.executor }) |m| {
        feed(&h, @tagName(m.api));
        feed(&h, m.url);
        feed(&h, m.model);
    }
    feed(&h, t.name);
    feed(&h, t.desktop orelse "");
    feed(&h, t.desk orelse "");
    feed(&h, t.terminal orelse "");
    // an absent command and an empty one must not collide
    feed(&h, if (t.desktop == null) "-" else "+");
    feed(&h, if (t.terminal == null) "-" else "+");
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// Each field with its length in front, so no two sets of fields give one input.
fn feed(h: *std.crypto.hash.sha2.Sha256, s: []const u8) void {
    var n: [8]u8 = undefined;
    std.mem.writeInt(u64, &n, s.len, .little);
    h.update(&n);
    h.update(s);
}

/// The state folder: `$HEADRUN_HOME`, else `~/.config/headrun`
/// (Windows: `%APPDATA%\headrun`).
pub fn home(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("HEADRUN_HOME")) |h| if (h.len > 0) return h;
    if (@import("builtin").os.tag == .windows) {
        const ad = env.get("APPDATA") orelse return error.NoHome;
        return std.fs.path.join(arena, &.{ ad, "headrun" });
    }
    const hm = env.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(arena, &.{ hm, ".config", "headrun" });
}

const testing = std.testing;

const good =
    \\[model planner]
    \\api = anthropic
    \\url = https://api.anthropic.com
    \\model = claude-opus-5-5
    \\key_env = ANTHROPIC_API_KEY
    \\
    \\[target lab]
    \\desktop = deskmcp
    \\desk = lab
    \\
;

test "a_config_with_a_planner_and_a_target_parses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = parse(arena.allocator(), good);
    const c = p.ok;
    try testing.expectEqual(Api.anthropic, c.planner.api);
    try testing.expectEqualStrings("claude-opus-5-5", c.planner.model);
    try testing.expectEqual(@as(u32, 8192), c.planner.max_tokens);
    try testing.expectEqualStrings(c.planner.model, c.executor.model);
    try testing.expectEqualStrings(c.planner.key_env, c.executor.key_env);
    try testing.expectEqual(@as(usize, 1), c.targets.len);
    const t = target(c, "lab").?;
    try testing.expectEqualStrings("deskmcp", t.desktop.?);
    try testing.expectEqualStrings("lab", t.desk.?);
    try testing.expect(t.terminal == null);
    try testing.expect(target(c, "other") == null);
}

test "an_executor_section_and_a_terminal_target_parse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = good ++
        \\[model executor]
        \\api = openai
        \\url = http://127.0.0.1:9/v1
        \\model = small
        \\key_env = OPENAI_API_KEY
        \\max_tokens = 1000
        \\[target box]
        \\terminal = headterm mcp
        \\
    ;
    const c = parse(arena.allocator(), text).ok;
    try testing.expectEqual(Api.openai, c.executor.api);
    try testing.expectEqual(@as(u32, 1000), c.executor.max_tokens);
    try testing.expectEqual(Api.anthropic, c.planner.api);
    try testing.expectEqualStrings("headterm mcp", target(c, "box").?.terminal.?);
}

fn expectBad(text: []const u8, line: u32) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    switch (parse(arena.allocator(), text)) {
        .ok => return error.ParsedButShouldNot,
        .bad => |b| {
            try testing.expectEqual(line, b.line);
            try testing.expect(b.why.len > 0);
        },
    }
}

test "a_bad_config_names_its_line" {
    // unknown section kind
    try expectBad(good ++ "[colour red]\nx = 1\n", 10);
    // unknown model name
    try expectBad(good ++ "[model critic]\nx = 1\n", 10);
    // api = gemini
    try expectBad(
        \\[model planner]
        \\api = gemini
        \\model = m
        \\key_env = K
        \\
    , 2);
    // missing model (reported at the section's header)
    try expectBad(
        \\; comment
        \\[model planner]
        \\api = anthropic
        \\url = https://x
        \\key_env = K
        \\
    , 2);
    // desktop without desk
    try expectBad(good ++ "[target a]\ndesktop = deskmcp\n", 10);
    // a target with neither desktop nor terminal
    try expectBad(good ++ "[target a]\n", 10);
    // key_env with a lowercase or `=` char
    try expectBad(
        \\[model planner]
        \\api = anthropic
        \\model = m
        \\key_env = my_key
        \\
    , 4);
    try expectBad(
        \\[model planner]
        \\api = anthropic
        \\model = m
        \\key_env = A=B
        \\
    , 4);
    // a line that is not key = value
    try expectBad("[model planner]\nnonsense\n", 2);
}

test "no_planner_and_no_target_are_bad" {
    try expectBad("", 0);
    try expectBad(
        \\[model planner]
        \\api = anthropic
        \\model = m
        \\key_env = K
        \\
    , 0);
}

test "the_config_sha_ignores_key_env_and_changes_with_the_model" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = parse(a, good).ok;
    const sha = try configSha(a, c, target(c, "lab").?);
    try testing.expectEqual(@as(usize, 64), sha.len);
    for (sha) |ch| try testing.expect(std.ascii.isHex(ch));

    var other_key = c;
    other_key.planner.key_env = "SOMETHING_ELSE";
    try testing.expectEqualSlices(u8, &sha, &(try configSha(a, other_key, target(c, "lab").?)));

    var other_model = c;
    other_model.planner.model = "claude-other";
    try testing.expect(!std.mem.eql(u8, &sha, &(try configSha(a, other_model, target(c, "lab").?))));

    var other_exec = c;
    other_exec.executor.url = "http://elsewhere";
    try testing.expect(!std.mem.eql(u8, &sha, &(try configSha(a, other_exec, target(c, "lab").?))));

    var other_target = target(c, "lab").?;
    other_target.desk = "lab2";
    try testing.expect(!std.mem.eql(u8, &sha, &(try configSha(a, c, other_target))));
}

test "home_is_headrun_home_or_the_config_folder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("HOME", "/h/u");
    try env.put("APPDATA", "C:\\Users\\u\\AppData\\Roaming");
    const builtin = @import("builtin");
    const expect_default = if (builtin.os.tag == .windows) "C:\\Users\\u\\AppData\\Roaming\\headrun" else "/h/u/.config/headrun";
    try testing.expectEqualStrings(expect_default, try home(a, &env));
    try env.put("HEADRUN_HOME", "/tmp/hh");
    try testing.expectEqualStrings("/tmp/hh", try home(a, &env));
}
