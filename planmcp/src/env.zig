//! What a tool call has to work with (Env): the fetcher, the config, the
//! clock and the call's deadline; its answer (Result); reading its input
//! into the module's input struct; and the failure sentences of requests.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const fetch = @import("fetch.zig");
const config = @import("config.zig");
const jv = @import("jv.zig");
const when = @import("when.zig");
const tz = @import("tz.zig");
const out = @import("out.zig");

pub const Result = struct { text: []const u8, is_error: bool = false };

pub const Error = error{ Failed, OutOfMemory };

/// Whether a day is a public holiday at a place (hours.zig, holidays.zig).
pub const Holiness = enum { yes, no, unknown };
/// A day's answer: `name` is the holiday's name when `is` is yes (and
/// for a regional day when unknown), "" otherwise.
pub const HolidayAnswer = struct { is: Holiness, name: []const u8 = "" };

pub const Env = struct {
    gpa: Allocator,
    io: Io,
    fetcher: fetch.Fetcher,
    cfg: *const config.Config,
    /// Unix seconds when the clock is fixed (PLANMCP_NOW, tests).
    fixed_now: ?i64 = null,
    /// End of this call's time budget on the awake clock (ns); null: none.
    deadline_ns: ?i128 = null,
    /// The sentence of the last failure; allocated in the call's arena.
    why: []const u8 = "",

    /// Unix seconds now.
    pub fn now(e: *const Env) i64 {
        return e.fixed_now orelse @intCast(@divFloor(Io.Clock.real.now(e.io).nanoseconds, std.time.ns_per_s));
    }

    /// One request, with `req.deadline_ns` set to `e.deadline_ns`.
    /// Transport failures, refusals and a passed deadline set `why` and
    /// return error.Failed. Any HTTP status is returned.
    pub fn get(e: *Env, a: Allocator, req: fetch.Request) Error!fetch.Answer {
        if (e.deadline_ns) |d| if (Io.Clock.awake.now(e.io).nanoseconds >= d) return e.fail(a, "The call took too long; ask for less or try again.", .{});
        var r = req;
        r.deadline_ns = e.deadline_ns;
        var why: []const u8 = "";
        return e.fetcher.fetch(a, r, &why) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Failed => {
                e.why = if (why.len > 0) why else try std.fmt.allocPrint(a, "{s} couldn't be reached. Try again in a minute.", .{fetch.label(req.source)});
                return error.Failed;
            },
        };
    }

    /// get, then status 200 and a JSON body (jv.parse); otherwise
    /// error.Failed with why "LABEL answered HTTP STATUS." or "LABEL's
    /// answer wasn't JSON.".
    pub fn getJson(e: *Env, a: Allocator, req: fetch.Request) Error!jv.Value {
        const ans = try e.get(a, req);
        if (ans.status != 200) return e.fail(a, "{s} answered HTTP {d}.", .{ fetch.label(req.source), ans.status });
        return jv.parse(a, ans.body) orelse e.fail(a, "{s}'s answer wasn't JSON.", .{fetch.label(req.source)});
    }

    /// Sets why to the formatted sentence and returns error.Failed.
    pub fn fail(e: *Env, a: Allocator, comptime fmt: []const u8, args: anytype) Error {
        e.why = try std.fmt.allocPrint(a, fmt, args);
        return error.Failed;
    }

    /// The base URL for a source (config, `{lang}` filled).
    pub fn base(e: *const Env, a: Allocator, source: fetch.Source, lang: []const u8) Error![]const u8 {
        return config.fillLang(a, e.cfg.base(source), if (lang.len > 0) lang else "en") catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadLang => error.Failed,
        };
    }
};

/// The tool's input as T (std.json.parseFromValueLeaky, unknown fields
/// refused). Names and types were checked by tools.zig before; a
/// failure here is "TOOL: a field has a value of the wrong kind."
pub fn input(comptime T: type, e: *Env, a: Allocator, tool: []const u8, args: ?jv.Value) Error!T {
    const v: jv.Value = args orelse .{ .object = .empty };
    return std.json.parseFromValueLeaky(T, a, v, .{ .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => e.fail(a, "{s}: a field has a value of the wrong kind.", .{tool}),
    };
}

/// For tests: an Env over `f` with the given config, std.testing.io and
/// the clock fixed at `now`.
pub fn testEnv(f: fetch.Fetcher, cfg: *const config.Config, now: i64) Env {
    return .{ .gpa = std.testing.allocator, .io = std.testing.io, .fetcher = f, .cfg = cfg, .fixed_now = now };
}

// ---- tests ----

const tt = std.testing;

test "get_passes_answers_and_names_failures" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .has = "/PL/", .body = "[{\"date\":\"2026-12-25\"}]" },
        .{ .op = "nager.holidays", .has = "/XX/", .body = "", .status = 404 },
        .{ .op = "nominatim.search", .body = "<html>", .content_type = "text/html" },
    } };
    defer c.deinit();
    const cfg: config.Config = .{};
    var e = testEnv(c.fetcher(), &cfg, 1796625000);
    const v = try e.getJson(a, .{ .source = .nager, .op = "holidays", .path = "/api/v4/Holidays/PL/2026" });
    try tt.expectEqualStrings("2026-12-25", jv.str(jv.at(v, &.{ "0", "date" })).?);
    const ans = try e.get(a, .{ .source = .nager, .op = "holidays", .path = "/api/v4/Holidays/XX/2026" });
    try tt.expectEqual(@as(u16, 404), ans.status);
    try tt.expectError(error.Failed, e.getJson(a, .{ .source = .nager, .op = "holidays", .path = "/api/v4/Holidays/XX/2026" }));
    try tt.expectEqualStrings("Nager.Date answered HTTP 404.", e.why);
    try tt.expectError(error.Failed, e.getJson(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=x" }));
    try tt.expectEqualStrings("Nominatim's answer wasn't JSON.", e.why);
    try tt.expectError(error.Failed, e.get(a, .{ .source = .osrm, .op = "route", .path = "/x" }));
    try tt.expectEqualStrings("no canned answer for GET osrm /x", e.why);
    // a deadline already passed: nothing is asked
    e.deadline_ns = Io.Clock.awake.now(tt.io).nanoseconds - 1;
    const asked = c.calls.items.len;
    try tt.expectError(error.Failed, e.get(a, .{ .source = .nager, .op = "holidays", .path = "/api/v4/Holidays/PL/2026" }));
    try tt.expectEqualStrings("The call took too long; ask for less or try again.", e.why);
    try tt.expectEqual(asked, c.calls.items.len);
    try tt.expectEqual(@as(i64, 1796625000), e.now());
}

test "input_reads_the_fields_into_a_struct" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{} };
    defer c.deinit();
    var e = testEnv(c.fetcher(), &cfg, 0);
    const In = struct { stop: []const u8, limit: u8 = 12, modes: []const []const u8 = &.{}, lat: ?f64 = null, arrivals: bool = false };
    const in = try input(In, &e, a, "departures", jv.parse(a, "{\"stop\":\"Kraków Główny\",\"modes\":[\"tram\"],\"lat\":50,\"arrivals\":true}"));
    try tt.expectEqualStrings("Kraków Główny", in.stop);
    try tt.expectEqual(@as(u8, 12), in.limit);
    try tt.expectEqualStrings("tram", in.modes[0]);
    try tt.expectEqual(@as(?f64, 50), in.lat);
    try tt.expect(in.arrivals);
    try tt.expectError(error.Failed, input(In, &e, a, "departures", jv.parse(a, "{\"stop\":\"x\",\"modes\":\"tram\"}")));
    try tt.expectEqualStrings("departures: a field has a value of the wrong kind.", e.why);
    try tt.expectError(error.Failed, input(In, &e, a, "departures", jv.parse(a, "{\"stop\":\"x\",\"other\":1}")));
}

test "the_base_url_of_a_source_with_its_language" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{} };
    defer c.deinit();
    const e = testEnv(c.fetcher(), &cfg, 0);
    try tt.expectEqualStrings("https://pl.wikivoyage.org", try e.base(a, .wikivoyage, "pl"));
    try tt.expectEqualStrings("https://en.wikipedia.org", try e.base(a, .wikipedia, ""));
    try tt.expectEqualStrings("https://api.transitous.org", try e.base(a, .transitous, ""));
    try tt.expectError(error.Failed, e.base(a, .wikipedia, "x/y"));
}
