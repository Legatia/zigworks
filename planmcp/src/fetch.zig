//! One request to a source and its answer, and the fetchers that answer
//! them: Replay (recorded answers from a folder, no network), Canned
//! (answers given in a test), Cache (in memory, in front of the live
//! fetcher) and Recorder (writes live answers to a folder). The live
//! fetcher is live.zig. Also the policy table of the spec's section 2.2.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");

pub const Source = enum { transitous, osrm, overpass, nominatim, open_meteo, open_meteo_geo, wikivoyage, wikipedia, wikidata, nager };

pub const Request = struct {
    source: Source,
    /// The request's kind: fixtures, cache TTLs and caps go by it
    /// ("plan", "stoptimes", ... as in section 2.1).
    op: []const u8,
    method: enum { GET, POST } = .GET,
    /// wikivoyage, wikipedia: the host's language ("en"); "" otherwise.
    lang: []const u8 = "",
    /// After the base URL, query included and percent-encoded:
    /// "/api/v6/plan?fromPlace=...". "" for overpass (the base is the
    /// interpreter's URL).
    path: []const u8,
    body: ?[]const u8 = null,
    content_type: []const u8 = "application/x-www-form-urlencoded",
    accept: []const u8 = "application/json",
    /// Counted as this many requests for pacing and caps (an OSRM table:
    /// rows x columns).
    weight: u32 = 1,
    /// Skip the cache (live data).
    fresh: bool = false,
    /// overpass: the query's point, to choose endpoints.
    region_hint: ?struct { lat: f64, lon: f64 } = null,
    /// "commute" on commute_check's plan request: also counted in
    /// section 2.2's row 2 (its own cap). "" otherwise.
    tag: []const u8 = "",
    /// End of the call's time budget on the awake clock (ns), set by
    /// Env.get; null: none. The live fetcher keeps every wait, limit,
    /// retry and next endpoint inside it (section 5.2).
    deadline_ns: ?i128 = null,
};

pub const Answer = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "",
    retry_after_s: ?u32 = null,
};

pub const Error = error{ Failed, OutOfMemory };

pub const Fetcher = struct {
    ctx: *anyopaque,
    fetchFn: *const fn (ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer,

    /// One request. On error.Failed, `why` holds the sentence (in `a`).
    pub fn fetch(f: Fetcher, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        return f.fetchFn(f.ctx, a, req, why);
    }
};

// ---- the policy table (section 2.2) ----

/// `row` is section 2.2's row number: daily counts are kept per row.
pub const Policy = struct { row: u8, gap_ms: u32, idle_ms: u32, total_ms: u32, per_day: u32, ttl_s: u32 };

const minute = 60;
const hour = 60 * minute;
const day = 24 * hour;

/// Row 2: transitous plan with tag "commute", counted in row 1 as well.
pub const commute_policy: Policy = .{ .row = 2, .gap_ms = 300, .idle_ms = 10000, .total_ms = 25000, .per_day = 20, .ttl_s = 60 };

/// The number of rows in section 2.2's table.
pub const rows = 14;

/// Section 2.2's table (row 2 only through `tag`; see Request.tag).
pub fn policy(source: Source, op: []const u8) Policy {
    return switch (source) {
        .transitous => if (eql(op, "plan"))
            .{ .row = 1, .gap_ms = 300, .idle_ms = 10000, .total_ms = 25000, .per_day = 500, .ttl_s = 60 }
        else if (eql(op, "stoptimes"))
            .{ .row = 3, .gap_ms = 300, .idle_ms = 10000, .total_ms = 20000, .per_day = 2000, .ttl_s = 60 }
        else
            // geocode, reverse, stopinfo
            .{ .row = 0, .gap_ms = 300, .idle_ms = 10000, .total_ms = 20000, .per_day = 2000, .ttl_s = 7 * day },
        .osrm => if (eql(op, "table"))
            .{ .row = 5, .gap_ms = 1100, .idle_ms = 10000, .total_ms = 20000, .per_day = 600, .ttl_s = 6 * hour }
        else
            .{ .row = 4, .gap_ms = 1100, .idle_ms = 10000, .total_ms = 15000, .per_day = 1000, .ttl_s = 6 * hour },
        .overpass => .{ .row = 6, .gap_ms = 1000, .idle_ms = 35000, .total_ms = 35000, .per_day = 1000, .ttl_s = 6 * hour },
        .nominatim => .{ .row = 7, .gap_ms = 1100, .idle_ms = 10000, .total_ms = 15000, .per_day = 1000, .ttl_s = 7 * day },
        .open_meteo => .{ .row = 8, .gap_ms = 200, .idle_ms = 10000, .total_ms = 15000, .per_day = 2000, .ttl_s = 30 * minute },
        .open_meteo_geo => .{ .row = 9, .gap_ms = 200, .idle_ms = 10000, .total_ms = 15000, .per_day = 2000, .ttl_s = day },
        .wikivoyage => .{ .row = 10, .gap_ms = 500, .idle_ms = 10000, .total_ms = 20000, .per_day = 1000, .ttl_s = day },
        .wikipedia => .{ .row = 11, .gap_ms = 300, .idle_ms = 10000, .total_ms = 15000, .per_day = 1000, .ttl_s = day },
        .wikidata => .{ .row = 12, .gap_ms = 500, .idle_ms = 10000, .total_ms = 15000, .per_day = 1000, .ttl_s = day },
        .nager => .{ .row = 13, .gap_ms = 200, .idle_ms = 10000, .total_ms = 15000, .per_day = 200, .ttl_s = 7 * day },
    };
}

/// The source whose pacing clock a request waits on: .wikivoyage for
/// wikivoyage, wikipedia and wikidata (Wikimedia's limits are global);
/// the source itself otherwise.
pub fn paceKey(source: Source) Source {
    return switch (source) {
        .wikivoyage, .wikipedia, .wikidata => .wikivoyage,
        else => source,
    };
}

/// wikivoyage (every op) and wikidata: the Action API, for the 5 s wait
/// after a slow answer (section 2.2).
pub fn isActionApi(source: Source) bool {
    return source == .wikivoyage or source == .wikidata;
}

/// The source's name in sentences.
pub fn label(source: Source) []const u8 {
    return switch (source) {
        .transitous => "Transitous",
        .osrm => "The routing service (routing.openstreetmap.de)",
        .overpass => "The OpenStreetMap places service",
        .nominatim => "Nominatim",
        .open_meteo => "Open-Meteo",
        .open_meteo_geo => "Open-Meteo's place search",
        .wikivoyage => "Wikivoyage",
        .wikipedia => "Wikipedia",
        .wikidata => "Wikidata",
        .nager => "Nager.Date",
    };
}

// ---- keys and fixture names ----

/// "GET transitous /api/v6/plan?..." ("wikivoyage.en" with a lang; for
/// a POST, "\n" and the body follow).
pub fn key(a: Allocator, req: Request) Error![]const u8 {
    const dot = if (req.lang.len > 0) "." else "";
    if (req.method == .POST)
        return std.fmt.allocPrint(a, "POST {s}{s}{s} {s}\n{s}", .{ @tagName(req.source), dot, req.lang, req.path, req.body orelse "" });
    return std.fmt.allocPrint(a, "GET {s}{s}{s} {s}", .{ @tagName(req.source), dot, req.lang, req.path });
}

/// FNV-1a 32-bit (std.hash.Fnv1a_32) of key, 8 lower-case hex digits.
pub fn hash8(k: []const u8) [8]u8 {
    const h = std.hash.Fnv1a_32.hash(k);
    var out: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>8}", .{h}) catch unreachable;
    return out;
}

/// "transitous.plan"
pub fn opName(a: Allocator, req: Request) Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}.{s}", .{ @tagName(req.source), req.op });
}

/// A fixture file's text as an Answer (section 5.3): header lines that
/// start with `#` (`#status 429`, `#content-type text/html`,
/// `#retry-after 3`), then the body. `\r\n` line ends read as `\n`.
pub fn parseFixture(text: []const u8) Answer {
    var ans: Answer = .{ .status = 200, .body = "", .content_type = "application/json" };
    var i: usize = 0;
    while (i < text.len and text[i] == '#') {
        const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const line = std.mem.trim(u8, text[i + 1 .. end], " \t\r");
        const sp = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        const name = line[0..sp];
        const value = std.mem.trim(u8, line[sp..], " \t");
        if (eql(name, "status")) {
            ans.status = std.fmt.parseInt(u16, value, 10) catch ans.status;
        } else if (eql(name, "content-type")) {
            ans.content_type = value;
        } else if (eql(name, "retry-after")) {
            ans.retry_after_s = std.fmt.parseInt(u32, value, 10) catch null;
        }
        i = if (end < text.len) end + 1 else text.len;
    }
    ans.body = text[i..];
    return ans;
}

fn isJsonType(content_type: []const u8) bool {
    return std.ascii.findIgnoreCase(content_type, "json") != null;
}

/// The fixture file text of an answer: header lines when the status isn't
/// 200 or the type isn't JSON, then the body.
pub fn fixtureText(a: Allocator, ans: Answer) Error![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (ans.status != 200) try o.print(a, "#status {d}\n", .{ans.status});
    if (!isJsonType(ans.content_type) and ans.content_type.len > 0) try o.print(a, "#content-type {s}\n", .{ans.content_type});
    if (ans.retry_after_s) |s| if (ans.status != 200) try o.print(a, "#retry-after {d}\n", .{s});
    try o.appendSlice(a, ans.body);
    return o.items;
}

// ---- Replay: answers from a folder (PLANMCP_FIXTURES) ----

pub const Replay = struct {
    gpa: Allocator,
    io: Io,
    dir: []const u8,
    rules: std.ArrayList(Rule) = .empty,
    /// index.txt's text, which the rules point into.
    index: []const u8 = "",

    const Rule = struct { op: []const u8, has: []const u8, file: []const u8 };

    /// Reads DIR/index.txt when present.
    pub fn init(gpa: Allocator, io: Io, dir: []const u8) !Replay {
        var r: Replay = .{ .gpa = gpa, .io = io, .dir = try gpa.dupe(u8, dir) };
        errdefer r.deinit();
        const path = try std.fs.path.join(gpa, &.{ dir, "index.txt" });
        defer gpa.free(path);
        r.index = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return r,
            else => return e,
        };
        var lines = std.mem.splitScalar(u8, r.index, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const op = words.next() orelse continue;
            const has = words.next() orelse return error.BadIndex;
            const file = words.next() orelse return error.BadIndex;
            try r.rules.append(gpa, .{ .op = op, .has = if (eql(has, "*")) "" else has, .file = file });
        }
        return r;
    }

    pub fn deinit(r: *Replay) void {
        r.rules.deinit(r.gpa);
        r.gpa.free(r.index);
        r.gpa.free(r.dir);
        r.* = undefined;
    }

    pub fn fetcher(r: *Replay) Fetcher {
        return .{ .ctx = r, .fetchFn = fetchReplay };
    }

    fn fetchReplay(ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        const r: *Replay = @ptrCast(@alignCast(ctx));
        const op = try opName(a, req);
        const seen = if (req.method == .POST) try std.fmt.allocPrint(a, "{s}\n{s}", .{ req.path, req.body orelse "" }) else req.path;
        // 1. a rule of index.txt
        for (r.rules.items) |rule| {
            if (!eql(rule.op, op)) continue;
            if (rule.has.len > 0 and std.mem.indexOf(u8, seen, rule.has) == null) continue;
            if (try r.read(a, rule.file)) |text| return parseFixture(text);
        }
        // 2. SOURCE.OP.HASH8.json, 3. SOURCE.OP.json
        const h = hash8(try key(a, req));
        const hashed = try std.fmt.allocPrint(a, "{s}.{s}.json", .{ op, &h });
        if (try r.read(a, hashed)) |text| return parseFixture(text);
        const plain = try std.fmt.allocPrint(a, "{s}.json", .{op});
        if (try r.read(a, plain)) |text| return parseFixture(text);
        why.* = try std.fmt.allocPrint(a, "no fixture for {s} (looked for {s} and {s} in {s})", .{ op, hashed, plain, r.dir });
        return error.Failed;
    }

    /// The file's text in `a`; null when it isn't there.
    fn read(r: *Replay, a: Allocator, name: []const u8) Error!?[]const u8 {
        const path = try std.fs.path.join(a, &.{ r.dir, name });
        return Io.Dir.cwd().readFileAlloc(r.io, path, a, .limited(16 << 20)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
};

// ---- Canned: answers given in a test ----

pub const Canned = struct {
    /// `op` is "SOURCE.OP" ("transitous.plan"); `has` is matched against
    /// `fetch.key(req)` ("" matches any). The first matching rule answers;
    /// none is error.Failed "no canned answer for KEY".
    pub const Rule = struct { op: []const u8, has: []const u8 = "", body: []const u8, status: u16 = 200, content_type: []const u8 = "application/json" };
    gpa: Allocator,
    rules: []const Rule,
    /// Each request's key, in order, for tests to check.
    calls: std.ArrayList([]const u8) = .empty,
    /// The requests themselves (their strings point into the callers'
    /// arenas), in order, for tests that check fields such as `fresh`.
    requests: std.ArrayList(Request) = .empty,

    pub fn fetcher(c: *Canned) Fetcher {
        return .{ .ctx = c, .fetchFn = fetchCanned };
    }

    pub fn deinit(c: *Canned) void {
        for (c.calls.items) |k| c.gpa.free(k);
        c.calls.deinit(c.gpa);
        c.requests.deinit(c.gpa);
    }

    fn fetchCanned(ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        const c: *Canned = @ptrCast(@alignCast(ctx));
        const k = try key(a, req);
        try c.calls.append(c.gpa, try c.gpa.dupe(u8, k));
        try c.requests.append(c.gpa, req);
        const op = try opName(a, req);
        for (c.rules) |rule| {
            if (!eql(rule.op, op)) continue;
            if (rule.has.len > 0 and std.mem.indexOf(u8, k, rule.has) == null) continue;
            return .{ .status = rule.status, .body = rule.body, .content_type = rule.content_type };
        }
        why.* = try std.fmt.allocPrint(a, "no canned answer for {s}", .{k});
        return error.Failed;
    }
};

// ---- Cache: in memory, in front of the live fetcher ----

pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    inner: Fetcher,
    entries: std.ArrayList(Entry) = .empty,
    /// Bytes of bodies kept.
    bytes: usize = 0,
    tick: u64 = 0,
    /// Tests: Unix seconds instead of the clock.
    now_override: ?*const i64 = null,

    pub const max_entries = 128;
    pub const max_bytes = 8 << 20;

    const Entry = struct { key: []u8, body: []u8, content_type: []u8, stored: i64, ttl_s: u32, used: u64 };

    pub fn init(gpa: Allocator, io: Io, inner: Fetcher) Cache {
        return .{ .gpa = gpa, .io = io, .inner = inner };
    }

    pub fn deinit(c: *Cache) void {
        for (c.entries.items) |e| c.free(e);
        c.entries.deinit(c.gpa);
    }

    pub fn fetcher(c: *Cache) Fetcher {
        return .{ .ctx = c, .fetchFn = fetchCached };
    }

    fn free(c: *Cache, e: Entry) void {
        c.gpa.free(e.key);
        c.gpa.free(e.body);
        c.gpa.free(e.content_type);
    }

    fn now(c: *const Cache) i64 {
        if (c.now_override) |p| return p.*;
        return @intCast(@divFloor(Io.Clock.real.now(c.io).nanoseconds, std.time.ns_per_s));
    }

    fn find(c: *const Cache, k: []const u8) ?usize {
        for (c.entries.items, 0..) |e, i| if (eql(e.key, k)) return i;
        return null;
    }

    fn remove(c: *Cache, i: usize) void {
        const e = c.entries.swapRemove(i);
        c.bytes -= e.body.len;
        c.free(e);
    }

    fn fetchCached(ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        const c: *Cache = @ptrCast(@alignCast(ctx));
        const k = try key(a, req);
        const t = c.now();
        c.tick += 1;
        if (!req.fresh) if (c.find(k)) |i| {
            const e = &c.entries.items[i];
            if (t < e.stored + @as(i64, e.ttl_s)) {
                e.used = c.tick;
                return .{ .status = 200, .body = try a.dupe(u8, e.body), .content_type = try a.dupe(u8, e.content_type) };
            }
            c.remove(i);
        };
        const ans = try c.inner.fetch(a, req, why);
        if (ans.status == 200) try c.store(k, ans, policy(req.source, req.op).ttl_s, t);
        return ans;
    }

    fn store(c: *Cache, k: []const u8, ans: Answer, ttl_s: u32, t: i64) Error!void {
        if (ans.body.len > max_bytes) return;
        if (c.find(k)) |i| c.remove(i);
        const e: Entry = .{
            .key = try c.gpa.dupe(u8, k),
            .body = try c.gpa.dupe(u8, ans.body),
            .content_type = try c.gpa.dupe(u8, ans.content_type),
            .stored = t,
            .ttl_s = ttl_s,
            .used = c.tick,
        };
        try c.entries.append(c.gpa, e);
        c.bytes += e.body.len;
        // the least recently used out first
        while (c.entries.items.len > max_entries or c.bytes > max_bytes) {
            var oldest: usize = 0;
            for (c.entries.items, 0..) |x, i| if (x.used < c.entries.items[oldest].used) {
                oldest = i;
            };
            c.remove(oldest);
        }
    }
};

// ---- Recorder: live answers written to a folder (PLANMCP_RECORD) ----

pub const Recorder = struct {
    gpa: Allocator,
    io: Io,
    inner: Fetcher,
    dir: []const u8,

    pub fn init(gpa: Allocator, io: Io, inner: Fetcher, dir: []const u8) Recorder {
        return .{ .gpa = gpa, .io = io, .inner = inner, .dir = dir };
    }

    pub fn fetcher(r: *Recorder) Fetcher {
        return .{ .ctx = r, .fetchFn = fetchRecorded };
    }

    fn fetchRecorded(ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        const ans = try r.inner.fetch(a, req, why);
        const h = hash8(try key(a, req));
        const name = try std.fmt.allocPrint(a, "{s}.{s}.json", .{ try opName(a, req), &h });
        const path = try std.fs.path.join(a, &.{ r.dir, name });
        // (a file that can't be written is no reason to fail the call)
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = try fixtureText(a, ans) }) catch {};
        return ans;
    }
};

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// ---- tests ----

const tt = std.testing;

const plan_req: Request = .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan?fromPlace=pl-Polish-Trains_80416&toPlace=pl-Polish-Trains_241960&detailedLegs=false" };

test "key_and_hash8_of_a_known_request" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = try key(a, plan_req);
    try tt.expectEqualStrings("GET transitous /api/v6/plan?fromPlace=pl-Polish-Trains_80416&toPlace=pl-Polish-Trains_241960&detailedLegs=false", k);
    var want: [8]u8 = undefined;
    _ = try std.fmt.bufPrint(&want, "{x:0>8}", .{std.hash.Fnv1a_32.hash(k)});
    try tt.expectEqualStrings(&want, &hash8(k));
    // FNV-1a 32 of "" is its offset basis
    try tt.expectEqualStrings("811c9dc5", &hash8(""));
    try tt.expectEqualStrings("GET wikivoyage.en /w/api.php?action=opensearch", try key(a, .{ .source = .wikivoyage, .op = "opensearch", .lang = "en", .path = "/w/api.php?action=opensearch" }));
    try tt.expectEqualStrings("POST overpass \ndata=x", try key(a, .{ .source = .overpass, .op = "interpreter", .method = .POST, .path = "", .body = "data=x" }));
    try tt.expectEqualStrings("transitous.plan", try opName(a, plan_req));
}

test "a_fixture_with_and_without_header_lines" {
    const plain = parseFixture("{\"a\":1}");
    try tt.expectEqual(@as(u16, 200), plain.status);
    try tt.expectEqualStrings("application/json", plain.content_type);
    try tt.expectEqualStrings("{\"a\":1}", plain.body);
    const headed = parseFixture("#status 429\r\n#content-type text/html\r\n#retry-after 3\r\n<html>busy</html>\r\n");
    try tt.expectEqual(@as(u16, 429), headed.status);
    try tt.expectEqualStrings("text/html", headed.content_type);
    try tt.expectEqual(@as(?u32, 3), headed.retry_after_s);
    try tt.expectEqualStrings("<html>busy</html>\r\n", headed.body);
    const status_only = parseFixture("#status 404\n{\"status\":404}");
    try tt.expectEqual(@as(u16, 404), status_only.status);
    try tt.expectEqualStrings("{\"status\":404}", status_only.body);
}

test "replay_picks_an_index_rule_then_a_hash_file_then_the_plain_file" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = tt.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(tt.io, ".", a);
    const k = try key(a, plan_req);
    const hashed = try std.fmt.allocPrint(a, "transitous.plan.{s}.json", .{&hash8(k)});
    try dir.dir.writeFile(tt.io, .{ .sub_path = "index.txt", .data = "# comment\r\ntransitous.geocode   text=Wieliczka   geocode.wieliczka.json\r\n" });
    try dir.dir.writeFile(tt.io, .{ .sub_path = "geocode.wieliczka.json", .data = "{\"from\":\"index\"}" });
    try dir.dir.writeFile(tt.io, .{ .sub_path = "transitous.geocode.json", .data = "{\"from\":\"plain geocode\"}" });
    try dir.dir.writeFile(tt.io, .{ .sub_path = hashed, .data = "{\"from\":\"hash\"}" });
    try dir.dir.writeFile(tt.io, .{ .sub_path = "transitous.plan.json", .data = "{\"from\":\"plain plan\"}" });

    var r = try Replay.init(tt.allocator, tt.io, root);
    defer r.deinit();
    const f = r.fetcher();
    var why: []const u8 = "";
    try tt.expectEqualStrings("{\"from\":\"index\"}", (try f.fetch(a, .{ .source = .transitous, .op = "geocode", .path = "/api/v1/geocode?text=Wieliczka&type=STOP" }, &why)).body);
    try tt.expectEqualStrings("{\"from\":\"plain geocode\"}", (try f.fetch(a, .{ .source = .transitous, .op = "geocode", .path = "/api/v1/geocode?text=Wawel" }, &why)).body);
    try tt.expectEqualStrings("{\"from\":\"hash\"}", (try f.fetch(a, plan_req, &why)).body);
    try tt.expectEqualStrings("{\"from\":\"plain plan\"}", (try f.fetch(a, .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan?other" }, &why)).body);
    try tt.expectError(error.Failed, f.fetch(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=Wawel" }, &why));
    try tt.expect(std.mem.startsWith(u8, why, "no fixture for nominatim.search (looked for nominatim.search."));
    try tt.expect(std.mem.indexOf(u8, why, ".json and nominatim.search.json in ") != null);
}

test "canned_matches_op_and_has_and_records_calls" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "transitous.plan", .has = "toPlace=pl-Polish-Trains_241960", .body = "{\"n\":1}" },
        .{ .op = "transitous.plan", .body = "{\"n\":2}", .status = 400 },
    } };
    defer c.deinit();
    const f = c.fetcher();
    var why: []const u8 = "";
    const first = try f.fetch(a, plan_req, &why);
    try tt.expectEqualStrings("{\"n\":1}", first.body);
    const other = try f.fetch(a, .{ .source = .transitous, .op = "plan", .path = "/api/v6/plan?toPlace=x", .fresh = true }, &why);
    try tt.expectEqual(@as(u16, 400), other.status);
    try tt.expectError(error.Failed, f.fetch(a, .{ .source = .osrm, .op = "route", .path = "/x" }, &why));
    try tt.expectEqualStrings("no canned answer for GET osrm /x", why);
    try tt.expectEqual(@as(usize, 3), c.calls.items.len);
    try tt.expectEqualStrings("GET transitous /api/v6/plan?toPlace=x", c.calls.items[1]);
    try tt.expect(c.requests.items[1].fresh);
}

/// A fetcher that counts its calls and answers with the status it is set to.
const Counter = struct {
    n: u32 = 0,
    status: u16 = 200,

    fn fetcher(c: *Counter) Fetcher {
        return .{ .ctx = c, .fetchFn = fetchCounted };
    }

    fn fetchCounted(ctx: *anyopaque, a: Allocator, req: Request, why: *[]const u8) Error!Answer {
        _ = why;
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.n += 1;
        return .{ .status = c.status, .body = try std.fmt.allocPrint(a, "{{\"n\":{d},\"path\":\"{s}\"}}", .{ c.n, req.path }), .content_type = "application/json" };
    }
};

test "the_cache_keeps_answers_for_their_ttl_and_never_a_503" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inner: Counter = .{};
    var clock: i64 = 1796625000;
    var c = Cache.init(tt.allocator, tt.io, inner.fetcher());
    defer c.deinit();
    c.now_override = &clock;
    const f = c.fetcher();
    var why: []const u8 = "";
    const geo: Request = .{ .source = .transitous, .op = "geocode", .path = "/api/v1/geocode?text=Wawel" };
    _ = try f.fetch(a, geo, &why);
    const again = try f.fetch(a, geo, &why);
    try tt.expectEqual(@as(u32, 1), inner.n);
    try tt.expect(std.mem.indexOf(u8, again.body, "\"n\":1") != null);
    // the plan's TTL is 60 s
    _ = try f.fetch(a, plan_req, &why);
    clock += 59;
    _ = try f.fetch(a, plan_req, &why);
    try tt.expectEqual(@as(u32, 2), inner.n);
    clock += 2;
    _ = try f.fetch(a, plan_req, &why);
    try tt.expectEqual(@as(u32, 3), inner.n);
    // fresh skips the lookup and still stores
    var fresh = plan_req;
    fresh.fresh = true;
    _ = try f.fetch(a, fresh, &why);
    try tt.expectEqual(@as(u32, 4), inner.n);
    const stored = try f.fetch(a, plan_req, &why);
    try tt.expectEqual(@as(u32, 4), inner.n);
    try tt.expect(std.mem.indexOf(u8, stored.body, "\"n\":4") != null);
    // a 503 is never kept
    inner.status = 503;
    const busy: Request = .{ .source = .nominatim, .op = "search", .path = "/search?q=x" };
    _ = try f.fetch(a, busy, &why);
    _ = try f.fetch(a, busy, &why);
    try tt.expectEqual(@as(u32, 6), inner.n);
}

test "the_cache_drops_the_least_recently_used_past_128_entries" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inner: Counter = .{};
    var clock: i64 = 1796625000;
    var c = Cache.init(tt.allocator, tt.io, inner.fetcher());
    defer c.deinit();
    c.now_override = &clock;
    const f = c.fetcher();
    var why: []const u8 = "";
    var i: u32 = 0;
    while (i < 128) : (i += 1) _ = try f.fetch(a, .{ .source = .nominatim, .op = "search", .path = try std.fmt.allocPrint(a, "/search?q={d}", .{i}) }, &why);
    // q=0 used again: q=1 is now the least recently used
    _ = try f.fetch(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=0" }, &why);
    try tt.expectEqual(@as(u32, 128), inner.n);
    _ = try f.fetch(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=128" }, &why);
    try tt.expectEqual(@as(usize, 128), c.entries.items.len);
    _ = try f.fetch(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=0" }, &why);
    try tt.expectEqual(@as(u32, 129), inner.n);
    _ = try f.fetch(a, .{ .source = .nominatim, .op = "search", .path = "/search?q=1" }, &why);
    try tt.expectEqual(@as(u32, 130), inner.n);
}

test "policy_rows_and_pacing_keys" {
    try tt.expectEqual(@as(u8, 0), policy(.transitous, "geocode").row);
    try tt.expectEqual(@as(u8, 0), policy(.transitous, "reverse").row);
    try tt.expectEqual(@as(u8, 0), policy(.transitous, "stopinfo").row);
    try tt.expectEqual(@as(u8, 1), policy(.transitous, "plan").row);
    try tt.expectEqual(@as(u32, 500), policy(.transitous, "plan").per_day);
    try tt.expectEqual(@as(u8, 3), policy(.transitous, "stoptimes").row);
    try tt.expectEqual(@as(u8, 5), policy(.osrm, "table").row);
    try tt.expectEqual(@as(u8, 4), policy(.osrm, "route").row);
    try tt.expectEqual(@as(u32, 35000), policy(.overpass, "interpreter").idle_ms);
    try tt.expectEqual(@as(u8, 13), policy(.nager, "holidays").row);
    try tt.expectEqual(Source.wikivoyage, paceKey(.wikipedia));
    try tt.expectEqual(Source.wikivoyage, paceKey(.wikidata));
    try tt.expectEqual(Source.osrm, paceKey(.osrm));
    try tt.expect(isActionApi(.wikidata) and isActionApi(.wikivoyage) and !isActionApi(.wikipedia));
}

test "a_recorded_answer_reads_back_as_the_same_answer" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try fixtureText(a, .{ .status = 429, .body = "<html>slow down</html>", .content_type = "text/html", .retry_after_s = 3 });
    try tt.expectEqualStrings("#status 429\n#content-type text/html\n#retry-after 3\n<html>slow down</html>", text);
    const back = parseFixture(text);
    try tt.expectEqual(@as(u16, 429), back.status);
    try tt.expectEqual(@as(?u32, 3), back.retry_after_s);
    try tt.expectEqualStrings("<html>slow down</html>", back.body);
    try tt.expectEqualStrings("{}", try fixtureText(a, .{ .status = 200, .body = "{}", .content_type = "application/json; charset=utf-8" }));
}
