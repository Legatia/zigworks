//! planmcp: planning for an AI agent over MCP on stdio: places, public
//! transport with live delays, walking, cycling and driving times, sights
//! and offices with their opening hours, travel guides, the weather and
//! public holidays, from free public services that need no key. It only
//! reads.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const config = @import("config.zig");
const fetch = @import("fetch.zig");
const live = @import("live.zig");
const env = @import("env.zig");
const tools = @import("tools.zig");
const server = @import("server.zig");
const when = @import("when.zig");
const jv = @import("jv.zig");

const usage =
    \\usage: planmcp [serve] [FILE]          MCP on stdio (the default)
    \\       planmcp check [FILE]            read the file (or the defaults) and say what planmcp would use
    \\       planmcp call TOOL JSON [FILE]   one tool call; prints the answer text; exit 1 when it is an error
    \\       planmcp tools                   the tools/list answer
    \\       planmcp version
    \\
    \\FILE is the optional config file (INI): see examples/plan.ini. planmcp needs no
    \\key and no account. The environment: PLANMCP_FIXTURES=DIR answers from recorded
    \\files in DIR with no network; PLANMCP_NOW=TIME fixes the clock (an instant with
    \\an offset, or Unix seconds); PLANMCP_RECORD=DIR also writes live answers to DIR.
    \\
;

const user_agent_base = "planmcp/" ++ build_options.version ++ " (+https://github.com/Legatia/zigworks";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const word: []const u8 = if (args.len > 1) args[1] else "serve";
    if (eql(word, "version") or eql(word, "--version")) {
        if (args.len > 2) return fail(io, usage, 2);
        try out(io, "planmcp " ++ build_options.version ++ "\n");
        return 0;
    }
    if (eql(word, "help") or eql(word, "--help") or eql(word, "-h")) {
        try out(io, usage);
        return 0;
    }
    if (eql(word, "tools")) {
        if (args.len > 2) return fail(io, usage, 2);
        try out(io, try tools.listJson(a));
        try out(io, "\n");
        return 0;
    }

    const Cmd = enum { serve, check, call };
    var cmd: Cmd = .serve;
    var file: []const u8 = "";
    var tool_name: []const u8 = "";
    var tool_json: []const u8 = "";
    if (eql(word, "serve")) {
        if (args.len > 3) return fail(io, usage, 2);
        if (args.len == 3) file = args[2];
    } else if (eql(word, "check")) {
        if (args.len > 3) return fail(io, usage, 2);
        cmd = .check;
        if (args.len == 3) file = args[2];
    } else if (eql(word, "call")) {
        if (args.len != 4 and args.len != 5) return fail(io, usage, 2);
        cmd = .call;
        tool_name = args[2];
        tool_json = args[3];
        if (args.len == 5) file = args[4];
    } else {
        if (args.len > 2 or word.len == 0 or word[0] == '-') return fail(io, usage, 2);
        file = word;
    }

    var cfg: config.Config = .{};
    if (file.len > 0) {
        var d: config.Diag = .{};
        cfg = config.load(a, io, file, &d) catch {
            const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
            return fail(io, try std.fmt.allocPrint(a, "planmcp: {s}{s}: {s}\n", .{ file, where, d.what }), 1);
        };
    }

    // the environment
    const vars = init.environ_map;
    const fixtures = vars.get("PLANMCP_FIXTURES") orelse "";
    const record = vars.get("PLANMCP_RECORD") orelse "";
    const now_text = vars.get("PLANMCP_NOW") orelse "";
    if (fixtures.len > 0 and record.len > 0) return fail(io, "planmcp: PLANMCP_RECORD and PLANMCP_FIXTURES can't be used together: a replay asks no service, so there is nothing to record.\n", 1);
    var fixed_now: ?i64 = null;
    if (now_text.len > 0) fixed_now = parseNow(now_text) orelse
        return fail(io, try std.fmt.allocPrint(a, "planmcp: PLANMCP_NOW is {s}: give an instant with an offset (2026-12-07T07:30:00+01:00) or Unix seconds.\n", .{now_text}), 1);
    for ([_]struct { name: []const u8, dir: []const u8 }{ .{ .name = "PLANMCP_FIXTURES", .dir = fixtures }, .{ .name = "PLANMCP_RECORD", .dir = record } }) |v| {
        if (v.dir.len == 0) continue;
        var dir = Io.Dir.cwd().openDir(io, v.dir, .{}) catch
            return fail(io, try std.fmt.allocPrint(a, "planmcp: {s} is {s}, which isn't a folder planmcp can open.\n", .{ v.name, v.dir }), 1);
        dir.close(io);
    }

    const user_agent = if (cfg.contact.len > 0)
        try std.fmt.allocPrint(a, "{s}; {s})", .{ user_agent_base, cfg.contact })
    else
        user_agent_base ++ ")";

    if (cmd == .check) {
        try out(io, try checkText(a, &cfg, file, user_agent, fixtures, now_text, record));
        return 0;
    }

    // the fetcher: a replay, or the live one behind the cache (and the recorder)
    var replay: ?fetch.Replay = null;
    defer if (replay) |*r| r.deinit();
    var lv = live.Live.init(init.gpa, io, &cfg, user_agent);
    defer lv.deinit();
    var recorder: fetch.Recorder = undefined;
    var cache: fetch.Cache = undefined;
    var cache_made = false;
    defer if (cache_made) cache.deinit();
    const fetcher: fetch.Fetcher = blk: {
        if (fixtures.len > 0) {
            replay = fetch.Replay.init(init.gpa, io, fixtures) catch |e|
                return fail(io, try std.fmt.allocPrint(a, "planmcp: PLANMCP_FIXTURES: can't read {s}/index.txt ({s}).\n", .{ fixtures, @errorName(e) }), 1);
            break :blk replay.?.fetcher();
        }
        var inner = lv.fetcher();
        if (record.len > 0) {
            recorder = fetch.Recorder.init(init.gpa, io, inner, record);
            inner = recorder.fetcher();
        }
        cache = fetch.Cache.init(init.gpa, io, inner);
        cache_made = true;
        break :blk cache.fetcher();
    };

    switch (cmd) {
        .serve => {
            try server.run(init.gpa, io, &cfg, fetcher, fixed_now);
            return 0;
        },
        .call => {
            const v = jv.parse(a, tool_json) orelse return fail(io, try std.fmt.allocPrint(a, "planmcp: call {s}: {s} isn't JSON.\n", .{ tool_name, tool_json }), 2);
            var e: env.Env = .{ .gpa = init.gpa, .io = io, .fetcher = fetcher, .cfg = &cfg, .fixed_now = fixed_now };
            const r = try tools.call(&e, a, tool_name, v);
            try out(io, r.text);
            try out(io, "\n");
            return if (r.is_error) 1 else 0;
        },
        .check => unreachable,
    }
}

/// PLANMCP_NOW: an instant with an offset, or Unix seconds.
fn parseNow(text: []const u8) ?i64 {
    if (when.parseInstant(text)) |t| return t;
    return std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 10) catch null;
}

/// What `check` prints: the settings planmcp would use, the User-Agent,
/// and which of its environment variables are set.
fn checkText(a: Allocator, cfg: *const config.Config, file: []const u8, user_agent: []const u8, fixtures: []const u8, now: []const u8, record: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (file.len > 0) try o.print(a, "{s}: planmcp would use these settings.\n", .{file}) else try o.appendSlice(a, "No config file: planmcp would use the defaults.\n");
    try o.print(a, "[planmcp]\nlanguage = {s}\nmax_output = {d}\ncontact = {s}\n[sources]\n", .{ cfg.language, cfg.max_output, cfg.contact });
    for ([_]fetch.Source{ .transitous, .osrm, .overpass, .nominatim, .open_meteo, .open_meteo_geo, .wikivoyage, .wikipedia, .wikidata, .nager }) |src| {
        if (src == .overpass) {
            try o.print(a, "overpass = {s}\n", .{try std.mem.join(a, ", ", cfg.overpass)});
        } else try o.print(a, "{s} = {s}\n", .{ @tagName(src), cfg.base(src) });
    }
    try o.print(a, "User-Agent: {s}\n", .{user_agent});
    for ([_]struct { name: []const u8, value: []const u8, what: []const u8 }{
        .{ .name = "PLANMCP_FIXTURES", .value = fixtures, .what = "answers from recorded files, no network" },
        .{ .name = "PLANMCP_NOW", .value = now, .what = "the clock is fixed" },
        .{ .name = "PLANMCP_RECORD", .value = record, .what = "live answers are also written there" },
    }) |v| {
        if (v.value.len > 0) try o.print(a, "{s} = {s} ({s})\n", .{ v.name, v.value, v.what }) else try o.print(a, "{s} is not set\n", .{v.name});
    }
    return o.items;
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

test "planmcp_now_takes_an_instant_or_unix_seconds" {
    try std.testing.expectEqual(@as(?i64, 1796625000), parseNow("2026-12-07T07:30:00+01:00"));
    try std.testing.expectEqual(@as(?i64, 1796625000), parseNow("1796625000"));
    try std.testing.expect(parseNow("tomorrow") == null);
    try std.testing.expect(parseNow("2026-12-07T07:30:00") == null);
}

test {
    _ = @import("http.zig");
    _ = @import("sock.zig");
    _ = @import("jv.zig");
    _ = @import("ini.zig");
    _ = @import("tz.zig");
    _ = @import("config.zig");
    _ = @import("when.zig");
    _ = @import("geo.zig");
    _ = @import("out.zig");
    _ = @import("fetch.zig");
    _ = @import("live.zig");
    _ = @import("env.zig");
    _ = @import("tools.zig");
    _ = @import("server.zig");
    _ = @import("geocode.zig");
    _ = @import("transit.zig");
    _ = @import("commute.zig");
    _ = @import("roads.zig");
    _ = @import("places.zig");
    _ = @import("hours.zig");
    _ = @import("sun.zig");
    _ = @import("guide.zig");
    _ = @import("weather.zig");
    _ = @import("holidays.zig");
}
