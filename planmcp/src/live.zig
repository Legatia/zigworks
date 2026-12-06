//! The live fetcher: one http client per server, kept for the life of the
//! process; pacing per source (Wikimedia's three share one clock), the
//! OSRM table rule and the Action API's wait after a slow answer; daily
//! caps per policy row; one retry; Overpass's endpoints in order; and
//! every wait and limit kept inside the call's deadline (the spec's
//! section 5.2). The pacing and the caps are the pure Pacer, so they are
//! tested without a socket.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const fetch = @import("fetch.zig");
const config = @import("config.zig");
const http = @import("http.zig");
const jv = @import("jv.zig");

const n_sources = std.meta.fieldNames(fetch.Source).len;
/// The most Overpass endpoints the config may list that are kept track of.
const max_endpoints = 8;
const down_ms = 5 * 60 * 1000;

pub const too_long = "The call took too long; ask for less or try again.";

// ---- pacing and caps (pure) ----

pub const Pacer = struct {
    /// When each pacing clock (fetch.paceKey) last started a request (ms).
    last: [n_sources]?i64 = @splat(null),
    /// osrm: no request before this (ms): the table rule.
    osrm_after: i64 = std.math.minInt(i64),
    /// Action API: no request before this (ms): 5 s after a slow answer.
    action_after: i64 = std.math.minInt(i64),
    /// Requests counted per policy row on `day` (UTC days since 1970).
    counts: [fetch.rows]u32 = @splat(0),
    day: i64 = 0,
    /// Overpass endpoints (by their place in the config's list) marked
    /// down until then (ms).
    down_until: [max_endpoints]i64 = @splat(std.math.minInt(i64)),

    pub const Admit = union(enum) {
        /// Wait this long, then send.
        wait_ms: u32,
        /// Don't send; the sentence says why.
        refuse: Refusal,
    };
    pub const Refusal = union(enum) {
        /// a daily cap: the row's label and count
        cap: struct { label: []const u8, n: u32, commute: bool },
        /// the OSRM table rule: seconds to wait
        tables: u32,
        /// the wait would end after the call's deadline
        deadline,
    };

    /// What to do before sending `req` at `now_ms` on UTC day `day`, with
    /// the call's deadline (ms on the same clock; null: none).
    pub fn admit(p: *Pacer, req: fetch.Request, now_ms: i64, day: i64, deadline_ms: ?i64) Admit {
        if (day != p.day) {
            p.day = day;
            p.counts = @splat(0);
        }
        const pol = fetch.policy(req.source, req.op);
        const weight = @max(req.weight, 1);
        if (p.counts[pol.row] + weight > pol.per_day) return .{ .refuse = .{ .cap = .{ .label = fetch.label(req.source), .n = pol.per_day, .commute = false } } };
        if (std.mem.eql(u8, req.tag, "commute") and p.counts[fetch.commute_policy.row] + 1 > fetch.commute_policy.per_day)
            return .{ .refuse = .{ .cap = .{ .label = "commute checks", .n = fetch.commute_policy.per_day, .commute = true } } };
        var earliest = now_ms;
        if (p.last[@backingInt(fetch.paceKey(req.source))]) |l| earliest = @max(earliest, l + pol.gap_ms);
        if (req.source == .osrm) earliest = @max(earliest, p.osrm_after);
        if (fetch.isActionApi(req.source)) earliest = @max(earliest, p.action_after);
        const wait: i64 = earliest - now_ms;
        if (req.source == .osrm and std.mem.eql(u8, req.op, "table") and wait > 20_000)
            return .{ .refuse = .{ .tables = @intCast(@divFloor(wait + 999, 1000)) } };
        if (deadline_ms) |d| if (now_ms + wait >= d) return .{ .refuse = .deadline };
        return .{ .wait_ms = @intCast(wait) };
    }

    /// `req` is sent at `start_ms`: its pacing clock and its counts.
    pub fn started(p: *Pacer, req: fetch.Request, start_ms: i64) void {
        p.last[@backingInt(fetch.paceKey(req.source))] = start_ms;
        const pol = fetch.policy(req.source, req.op);
        p.counts[pol.row] += @max(req.weight, 1);
        if (std.mem.eql(u8, req.tag, "commute")) p.counts[fetch.commute_policy.row] += 1;
    }

    /// `req`'s answer came at `end_ms`: the table rule and the Action
    /// API's wait after a slow answer.
    pub fn ended(p: *Pacer, req: fetch.Request, start_ms: i64, end_ms: i64) void {
        if (req.source == .osrm and std.mem.eql(u8, req.op, "table"))
            p.osrm_after = end_ms + @max(@as(i64, 10_000), @as(i64, @max(req.weight, 1)) * 1000);
        if (fetch.isActionApi(req.source) and end_ms - start_ms > 1000) p.action_after = end_ms + 5000;
    }

    /// The Overpass endpoints to try, in order (places in `list`): the
    /// dresel extract only for points in Europe (or no point), and none
    /// marked down. When every one is down, the ones the point allows.
    pub fn overpassOrder(p: *const Pacer, list: []const []const u8, hint: ?Point, now_ms: i64, out: *[max_endpoints]usize) []usize {
        var n: usize = 0;
        for (list, 0..) |url, i| {
            if (i >= max_endpoints) break;
            if (isDresel(url) and hint != null and !inEurope(hint.?)) continue;
            if (p.down_until[i] > now_ms) continue;
            out[n] = i;
            n += 1;
        }
        if (n > 0) return out[0..n];
        for (list, 0..) |url, i| {
            if (i >= max_endpoints) break;
            if (isDresel(url) and hint != null and !inEurope(hint.?)) continue;
            out[n] = i;
            n += 1;
        }
        return out[0..n];
    }

    pub fn markDown(p: *Pacer, i: usize, now_ms: i64) void {
        if (i < max_endpoints) p.down_until[i] = now_ms + down_ms;
    }
};

const Point = struct { lat: f64, lon: f64 };

fn inEurope(p: Point) bool {
    return p.lat >= 34 and p.lat <= 72 and p.lon >= -25 and p.lon <= 45;
}

/// ovp.dresel.systems serves the Europe extract.
pub fn isDresel(url: []const u8) bool {
    return std.mem.indexOf(u8, url, "://ovp.dresel.systems") != null;
}

/// The sentence of a refusal.
pub fn refusalText(a: Allocator, r: Pacer.Refusal) ![]const u8 {
    return switch (r) {
        .cap => |c| if (c.commute)
            std.fmt.allocPrint(a, "planmcp's daily limit for commute checks ({d}) is reached; it starts again at midnight UTC.", .{c.n})
        else
            std.fmt.allocPrint(a, "planmcp's daily limit for {s} ({d} requests) is reached; it starts again at midnight UTC.", .{ c.label, c.n }),
        .tables => |s| std.fmt.allocPrint(a, "The routing service allows few tables a minute; try again in {d} s.", .{s}),
        .deadline => a.dupe(u8, too_long),
    };
}

/// The status codes and errors worth one more try.
fn retryStatus(status: u16) bool {
    return status == 429 or status == 500 or status == 502 or status == 503 or status == 504;
}

fn retryError(e: http.Error) bool {
    return e == error.Timeout or e == error.ConnectionClosed or e == error.ConnectFailed;
}

// ---- the fetcher ----

pub const SendError = http.Error;

pub const Live = struct {
    gpa: Allocator,
    io: Io,
    cfg: *const config.Config,
    user_agent: []const u8,
    pacer: Pacer = .{},
    /// One client per server, by its base URL (gpa's).
    clients: std.StringHashMapUnmanaged(*http.Client) = .empty,
    /// Tests: the clock and sleep, so pacing can be tested without waiting.
    clock: ?*const fn (ctx: ?*anyopaque) i64 = null, // ms
    sleeper: ?*const fn (ctx: ?*anyopaque, ms: u32) void = null,
    test_ctx: ?*anyopaque = null,
    /// Tests: answers instead of the network (`url` is the base URL).
    sender: ?*const fn (ctx: ?*anyopaque, a: Allocator, url: []const u8, req: fetch.Request, limits: http.Limits) SendError!fetch.Answer = null,

    pub fn init(gpa: Allocator, io: Io, cfg: *const config.Config, user_agent: []const u8) Live {
        return .{ .gpa = gpa, .io = io, .cfg = cfg, .user_agent = user_agent };
    }

    pub fn deinit(l: *Live) void {
        var it = l.clients.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.deinit();
            l.gpa.destroy(e.value_ptr.*);
            l.gpa.free(e.key_ptr.*);
        }
        l.clients.deinit(l.gpa);
    }

    pub fn fetcher(l: *Live) fetch.Fetcher {
        return .{ .ctx = l, .fetchFn = fetchLive };
    }

    fn nowMs(l: *const Live) i64 {
        if (l.clock) |c| return c(l.test_ctx);
        return @intCast(@divFloor(Io.Clock.awake.now(l.io).nanoseconds, std.time.ns_per_ms));
    }

    fn today(l: *const Live) i64 {
        return @intCast(@divFloor(@divFloor(Io.Clock.real.now(l.io).nanoseconds, std.time.ns_per_s), 86400));
    }

    fn sleep(l: *Live, ms: u32) void {
        if (ms == 0) return;
        if (l.sleeper) |s| return s(l.test_ctx, ms);
        l.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    fn deadlineMs(req: fetch.Request) ?i64 {
        const d = req.deadline_ns orelse return null;
        return @intCast(@divFloor(d, std.time.ns_per_ms));
    }

    /// Waits for `req`'s turn and counts it; error.Failed with the sentence
    /// when it may not be sent.
    fn pace(l: *Live, a: Allocator, req: fetch.Request, why: *[]const u8) fetch.Error!void {
        switch (l.pacer.admit(req, l.nowMs(), l.today(), deadlineMs(req))) {
            .refuse => |r| {
                why.* = try refusalText(a, r);
                return error.Failed;
            },
            .wait_ms => |ms| l.sleep(ms),
        }
        l.pacer.started(req, l.nowMs());
    }

    /// The policy's limits, each cut to the time left before the deadline;
    /// null when none is left.
    fn limits(l: *const Live, req: fetch.Request) ?http.Limits {
        const pol = fetch.policy(req.source, req.op);
        var idle = pol.idle_ms;
        var total = pol.total_ms;
        if (deadlineMs(req)) |d| {
            const left = d - l.nowMs();
            if (left <= 0) return null;
            const cap: u32 = @intCast(@min(left, std.math.maxInt(u32)));
            idle = @min(idle, cap);
            total = @min(total, cap);
        }
        return .{ .idle_ms = idle, .total_ms = total };
    }

    /// Sleeps `ms` before a retry, unless it would end past the deadline.
    fn retryWait(l: *Live, a: Allocator, req: fetch.Request, ms: u32, why: *[]const u8) fetch.Error!void {
        if (deadlineMs(req)) |d| if (l.nowMs() + ms >= d) {
            why.* = try a.dupe(u8, too_long);
            return error.Failed;
        };
        l.sleep(ms);
    }

    fn send(l: *Live, a: Allocator, url: []const u8, req: fetch.Request, lim: http.Limits) SendError!fetch.Answer {
        if (l.sender) |s| return s(l.test_ctx, a, url, req, lim);
        const c = try l.client(url);
        const ans = try http.fetch(c, a, .{
            .method = if (req.method == .POST) .POST else .GET,
            .path = req.path,
            .body = req.body,
            .content_type = req.content_type,
            .accept = req.accept,
            .limits = lim,
        });
        return .{ .status = ans.status, .body = ans.body, .content_type = ans.content_type, .retry_after_s = ans.retry_after_s };
    }

    fn client(l: *Live, url: []const u8) SendError!*http.Client {
        if (l.clients.get(url)) |c| return c;
        const key = try l.gpa.dupe(u8, url);
        errdefer l.gpa.free(key);
        const target = try http.Target.parse(key);
        const c = try l.gpa.create(http.Client);
        errdefer l.gpa.destroy(c);
        c.* = http.Client.init(l.gpa, l.io, target);
        c.user_agent = l.user_agent;
        try l.clients.put(l.gpa, key, c);
        return c;
    }

    fn fetchLive(ctx: *anyopaque, a: Allocator, req: fetch.Request, why: *[]const u8) fetch.Error!fetch.Answer {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (req.source == .overpass) return l.overpass(a, req, why);
        const label = fetch.label(req.source);
        const url = config.fillLang(a, l.cfg.base(req.source), if (req.lang.len > 0) req.lang else "en") catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadLang => {
                why.* = try std.fmt.allocPrint(a, "{s}: {s} isn't a language code.", .{ label, req.lang });
                return error.Failed;
            },
        };
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            try l.pace(a, req, why);
            const lim = l.limits(req) orelse {
                why.* = try a.dupe(u8, too_long);
                return error.Failed;
            };
            const start = l.nowMs();
            const got = l.send(a, url, req, lim);
            l.pacer.ended(req, start, l.nowMs());
            if (got) |ans| {
                if (!retryStatus(ans.status) or attempt > 0) return ans;
                const after = ans.retry_after_s;
                if (ans.status == 429 and after != null and after.? > 10) {
                    why.* = try std.fmt.allocPrint(a, "{s} is busy; try again in {d} s.", .{ label, after.? });
                    return error.Failed;
                }
                try l.retryWait(a, req, if (after) |s| @as(u32, @min(s, 10)) * 1000 else 2000, why);
            } else |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                if (!retryError(e) or attempt > 0) {
                    why.* = try std.fmt.allocPrint(a, "{s} couldn't be reached ({s}). Try again in a minute.", .{ label, @errorName(e) });
                    return error.Failed;
                }
                try l.retryWait(a, req, 2000, why);
            }
        }
    }

    /// The endpoints in order; a failure marks one down for 5 minutes and
    /// tries the next at once; an empty answer from dresel asks the next
    /// too, and is the answer when every later one fails.
    fn overpass(l: *Live, a: Allocator, req: fetch.Request, why: *[]const u8) fetch.Error!fetch.Answer {
        const list = l.cfg.overpass;
        var buf: [max_endpoints]usize = undefined;
        const hint: ?Point = if (req.region_hint) |h| .{ .lat = h.lat, .lon = h.lon } else null;
        const order = l.pacer.overpassOrder(list, hint, l.nowMs(), &buf);
        var tried: usize = 0;
        var empty: ?fetch.Answer = null;
        for (order) |i| {
            const url = list[i];
            l.pace(a, req, why) catch |e| {
                if (e == error.OutOfMemory) return e;
                if (empty) |ans| return ans;
                return e;
            };
            const lim = l.limits(req) orelse break;
            tried += 1;
            const start = l.nowMs();
            const got = l.send(a, url, req, lim);
            l.pacer.ended(req, start, l.nowMs());
            const ans = got catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                l.pacer.markDown(i, l.nowMs());
                continue;
            };
            if (retryStatus(ans.status)) {
                l.pacer.markDown(i, l.nowMs());
                continue;
            }
            if (ans.status != 200) return ans;
            const v = if (std.ascii.findIgnoreCase(ans.content_type, "json") != null) jv.parse(a, ans.body) else null;
            const doc = v orelse {
                l.pacer.markDown(i, l.nowMs());
                continue;
            };
            if (jv.str(jv.get(doc, "remark"))) |remark| if (std.mem.indexOf(u8, remark, "runtime error") != null) {
                l.pacer.markDown(i, l.nowMs());
                continue;
            };
            if (isDresel(url)) if (jv.arr(jv.get(doc, "elements"))) |els| if (els.len == 0) {
                empty = ans;
                continue;
            };
            return ans;
        }
        if (empty) |ans| return ans;
        if (tried == 0 and order.len > 0) {
            why.* = try a.dupe(u8, too_long);
            return error.Failed;
        }
        why.* = try std.fmt.allocPrint(a, "The OpenStreetMap places service couldn't answer (tried {d} server{s}). Try again in a few minutes.", .{ tried, if (tried == 1) "" else "s" });
        return error.Failed;
    }
};

// ---- tests ----

const tt = std.testing;

/// A clock that moves only when slept on or when an answer takes time,
/// and a network that answers from a list.
const Fake = struct {
    now: i64 = 1_000_000,
    /// How long each request takes (ms).
    takes: i64 = 0,
    sent: std.ArrayList(Sent) = .empty,
    /// Answers by the base URL's substring; the first that matches, else 200 {}.
    answers: []const Canned = &.{},

    const Sent = struct { at: i64, url: []const u8, op: []const u8, total_ms: ?u32 };
    const Canned = struct { url_has: []const u8, status: u16 = 200, body: []const u8 = "{}", content_type: []const u8 = "application/json", err: ?SendError = null };

    fn clock(ctx: ?*anyopaque) i64 {
        const f: *Fake = @ptrCast(@alignCast(ctx.?));
        return f.now;
    }

    fn sleeper(ctx: ?*anyopaque, ms: u32) void {
        const f: *Fake = @ptrCast(@alignCast(ctx.?));
        f.now += ms;
    }

    fn sender(ctx: ?*anyopaque, a: Allocator, url: []const u8, req: fetch.Request, lim: http.Limits) SendError!fetch.Answer {
        const f: *Fake = @ptrCast(@alignCast(ctx.?));
        f.sent.append(tt.allocator, .{ .at = f.now, .url = url, .op = req.op, .total_ms = lim.total_ms }) catch return error.OutOfMemory;
        f.now += f.takes;
        for (f.answers) |c| if (std.mem.indexOf(u8, url, c.url_has) != null) {
            if (c.err) |e| return e;
            return .{ .status = c.status, .body = try a.dupe(u8, c.body), .content_type = c.content_type };
        };
        return .{ .status = 200, .body = "{}", .content_type = "application/json" };
    }

    fn live(f: *Fake, cfg: *const config.Config) Live {
        var l = Live.init(tt.allocator, tt.io, cfg, "planmcp/test");
        l.clock = clock;
        l.sleeper = sleeper;
        l.sender = sender;
        l.test_ctx = f;
        return l;
    }

    fn deinit(f: *Fake) void {
        f.sent.deinit(tt.allocator);
    }
};

fn get(l: *Live, a: Allocator, req: fetch.Request) !fetch.Answer {
    var why: []const u8 = "";
    return l.fetcher().fetch(a, req, &why);
}

fn refusal(l: *Live, a: Allocator, req: fetch.Request) ![]const u8 {
    var why: []const u8 = "";
    _ = l.fetcher().fetch(a, req, &why) catch return why;
    return error.TestExpectedRefusal;
}

test "two_nominatim_requests_are_1100_ms_apart" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{};
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    _ = try get(&l, a, .{ .source = .nominatim, .op = "search", .path = "/search?q=Wawel" });
    _ = try get(&l, a, .{ .source = .nominatim, .op = "search", .path = "/search?q=Vienna" });
    try tt.expectEqual(@as(i64, 1100), f.sent.items[1].at - f.sent.items[0].at);
    try tt.expectEqualStrings("https://nominatim.openstreetmap.org", f.sent.items[0].url);
}

test "the_osrm_table_rule" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{};
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    _ = try get(&l, a, .{ .source = .osrm, .op = "table", .path = "/routed-foot/table/v1/foot/x", .weight = 16 });
    _ = try get(&l, a, .{ .source = .osrm, .op = "route", .path = "/routed-foot/route/v1/foot/x" });
    try tt.expectEqual(@as(i64, 16_000), f.sent.items[1].at - f.sent.items[0].at);
    // a table after a table of 25 entries would wait 25 s: refused
    var p: Pacer = .{};
    const table25: fetch.Request = .{ .source = .osrm, .op = "table", .path = "/t", .weight = 25 };
    try tt.expectEqual(@as(u32, 0), p.admit(table25, 0, 0, null).wait_ms);
    p.started(table25, 0);
    p.ended(table25, 0, 0);
    const r = p.admit(table25, 0, 0, null);
    try tt.expectEqual(@as(u32, 25), r.refuse.tables);
    try tt.expectEqualStrings("The routing service allows few tables a minute; try again in 25 s.", try refusalText(a, r.refuse));
    // a small table waits at least 10 s
    var q: Pacer = .{};
    const table4: fetch.Request = .{ .source = .osrm, .op = "table", .path = "/t", .weight = 4 };
    q.started(table4, 0);
    q.ended(table4, 0, 500);
    try tt.expectEqual(@as(u32, 10_000), q.admit(table4, 500, 0, null).wait_ms);
}

test "daily_caps_per_row" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Pacer = .{};
    const plan: fetch.Request = .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan" };
    const geocode: fetch.Request = .{ .source = .transitous, .op = "geocode", .path = "/api/v1/geocode" };
    var t: i64 = 0;
    for (0..2000) |_| {
        try tt.expect(p.admit(geocode, t, 20000, null) == .wait_ms);
        p.started(geocode, t);
        t += 1000;
    }
    for (0..500) |_| {
        try tt.expect(p.admit(plan, t, 20000, null) == .wait_ms);
        p.started(plan, t);
        t += 1000;
    }
    const r = p.admit(plan, t, 20000, null);
    try tt.expectEqualStrings("planmcp's daily limit for Transitous (500 requests) is reached; it starts again at midnight UTC.", try refusalText(a, r.refuse));
    try tt.expect(p.admit(geocode, t, 20000, null) == .refuse);
    // a new UTC day starts the counts again
    try tt.expect(p.admit(plan, t, 20001, null) == .wait_ms);

    var c: Pacer = .{};
    const commute: fetch.Request = .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan", .tag = "commute" };
    for (0..20) |_| {
        try tt.expect(c.admit(commute, t, 20000, null) == .wait_ms);
        c.started(commute, t);
        t += 1000;
    }
    const cr = c.admit(commute, t, 20000, null);
    try tt.expectEqualStrings("planmcp's daily limit for commute checks (20) is reached; it starts again at midnight UTC.", try refusalText(a, cr.refuse));
    // the commute plans count in plan's row too; a plain plan still goes
    try tt.expectEqual(@as(u32, 20), c.counts[1]);
    try tt.expect(c.admit(plan, t, 20000, null) == .wait_ms);
}

test "overpass_endpoints_by_region_and_down_marks" {
    const cfg: config.Config = .{};
    var p: Pacer = .{};
    var buf: [max_endpoints]usize = undefined;
    try tt.expectEqualSlices(usize, &.{ 0, 1 }, p.overpassOrder(cfg.overpass, .{ .lat = 50.05, .lon = 19.93 }, 0, &buf));
    try tt.expectEqualSlices(usize, &.{ 0, 1 }, p.overpassOrder(cfg.overpass, null, 0, &buf));
    // New York: not dresel's extract
    try tt.expectEqualSlices(usize, &.{1}, p.overpassOrder(cfg.overpass, .{ .lat = 40.71, .lon = -74.0 }, 0, &buf));
    p.markDown(0, 0);
    try tt.expectEqualSlices(usize, &.{1}, p.overpassOrder(cfg.overpass, .{ .lat = 50.05, .lon = 19.93 }, 1000, &buf));
    try tt.expectEqualSlices(usize, &.{ 0, 1 }, p.overpassOrder(cfg.overpass, .{ .lat = 50.05, .lon = 19.93 }, down_ms + 1, &buf));
}

test "an_empty_dresel_answer_asks_the_next_endpoint_and_leaves_dresel_up" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{ .answers = &.{
        .{ .url_has = "dresel", .body = "{\"elements\":[]}" },
        .{ .url_has = "vk.com", .body = "{\"elements\":[{\"type\":\"node\"}]}" },
    } };
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    const q: fetch.Request = .{ .source = .overpass, .op = "interpreter", .method = .POST, .path = "", .body = "data=x", .region_hint = .{ .lat = 36.8, .lon = 10.18 } };
    const ans = try get(&l, a, q);
    try tt.expect(std.mem.indexOf(u8, ans.body, "node") != null);
    try tt.expectEqual(@as(usize, 2), f.sent.items.len);
    try tt.expect(l.pacer.down_until[0] < f.now);
    // a failing endpoint is marked down and the next tried at once
    var g: Fake = .{ .answers = &.{
        .{ .url_has = "dresel", .status = 504, .body = "<html>", .content_type = "text/html" },
        .{ .url_has = "vk.com", .body = "{\"remark\":\"runtime error: Query timed out\",\"elements\":[]}" },
    } };
    defer g.deinit();
    var m = g.live(&cfg);
    defer m.deinit();
    const why = try refusal(&m, a, q);
    try tt.expectEqualStrings("The OpenStreetMap places service couldn't answer (tried 2 servers). Try again in a few minutes.", why);
    try tt.expect(m.pacer.down_until[0] > g.now and m.pacer.down_until[1] > g.now);
}

test "wikimedia_shares_one_clock_and_waits_after_a_slow_action_api_answer" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{};
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    _ = try get(&l, a, .{ .source = .wikivoyage, .op = "opensearch", .lang = "en", .path = "/w/api.php?x" });
    f.now += 100;
    _ = try get(&l, a, .{ .source = .wikipedia, .op = "summary", .lang = "en", .path = "/api/rest_v1/page/summary/X" });
    try tt.expectEqual(@as(i64, 300), f.sent.items[1].at - f.sent.items[0].at);
    try tt.expectEqualStrings("https://en.wikipedia.org", f.sent.items[1].url);
    // a wikivoyage answer that took 1200 ms: the next Action API request
    // waits until 5000 ms after it ended
    f.takes = 1200;
    _ = try get(&l, a, .{ .source = .wikivoyage, .op = "extract", .lang = "pl", .path = "/w/api.php?y" });
    const ended = f.now;
    f.takes = 0;
    _ = try get(&l, a, .{ .source = .wikidata, .op = "sitelinks", .path = "/w/api.php?z" });
    try tt.expectEqual(ended + 5000, f.sent.items[3].at);
}

test "waits_and_limits_stay_inside_the_deadline" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{ .answers = &.{.{ .url_has = "transitous", .status = 503 }} };
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    // 5 s left: the total limit is 5 s
    const deadline_ns: i128 = @as(i128, f.now + 5000) * std.time.ns_per_ms;
    const plan: fetch.Request = .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan", .deadline_ns = deadline_ns };
    // the first answer is a 503 and takes 4 s: a retry in 2 s would end after the deadline
    f.takes = 4000;
    try tt.expectEqualStrings(too_long, try refusal(&l, a, plan));
    try tt.expectEqual(@as(usize, 1), f.sent.items.len);
    try tt.expectEqual(@as(?u32, 5000), f.sent.items[0].total_ms);
    // a pacing wait that would end after the deadline is not started
    var p: Pacer = .{};
    const nom: fetch.Request = .{ .source = .nominatim, .op = "search", .path = "/search" };
    p.started(nom, 0);
    try tt.expect(p.admit(nom, 100, 0, 1000) == .refuse);
    try tt.expectEqual(@as(u32, 1000), p.admit(nom, 100, 0, 1200).wait_ms);
}

test "one_retry_after_a_busy_answer_then_the_answer_as_it_is" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{ .answers = &.{.{ .url_has = "nager", .status = 503 }} };
    defer f.deinit();
    const cfg: config.Config = .{};
    var l = f.live(&cfg);
    defer l.deinit();
    const ans = try get(&l, a, .{ .source = .nager, .op = "holidays", .path = "/api/v4/Holidays/PL/2026" });
    try tt.expectEqual(@as(u16, 503), ans.status);
    try tt.expectEqual(@as(usize, 2), f.sent.items.len);
    try tt.expectEqual(@as(i64, 2000), f.sent.items[1].at - f.sent.items[0].at);
    var g: Fake = .{ .answers = &.{.{ .url_has = "nominatim", .err = error.ConnectFailed }} };
    defer g.deinit();
    var m = g.live(&cfg);
    defer m.deinit();
    try tt.expectEqualStrings("Nominatim couldn't be reached (ConnectFailed). Try again in a minute.", try refusal(&m, a, .{ .source = .nominatim, .op = "search", .path = "/search" }));
    try tt.expectEqual(@as(usize, 2), g.sent.items.len);
}
