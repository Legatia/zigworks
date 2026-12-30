//! The research loop: harness, not the model, drives scope, gather, choose,
//! read, extract, saturation and gap steps, and the write, so a run can't
//! end early on the model's say. It ends in a report whose every finding
//! cites a page that was read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const research = @import("research.zig");
const tools = @import("tools.zig");
const model = @import("model.zig");
const config = @import("config.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const prompts = @import("research_prompts.zig");
const errwords = @import("errwords.zig");

/// A page read: its text (as `page.extract` gives it), or why not.
pub const Fetched = struct { ok: bool, text: []const u8, why: []const u8, final_url: []const u8, title: []const u8 = "" };

/// What a run reaches the world through. `fetch`, `now_ms` and the model's
/// provider are called from up to `Budget.parallel` threads at once;
/// `search` and `progress` from the run's own thread only.
pub const Seams = struct {
    ctx: *anyopaque,
    /// One result page of `engine` for `wording`. For "brave", `page` is
    /// Brave's page index (20 results a page); other engines get page 0 only.
    search: *const fn (ctx: *anyopaque, arena: Allocator, engine: []const u8, wording: []const u8, page: u32) anyerror![]tools.SearchResult,
    /// The engines by name: "brave" (Brave's result pages), or an MCP
    /// search tool's SERVER/TOOL (one list a wording).
    engines: []const []const u8,
    fetch: *const fn (ctx: *anyopaque, arena: Allocator, url: []const u8) anyerror!Fetched,
    /// Copied: the run opens its own connections and closes them.
    model: model.Client,
    now_ms: *const fn (ctx: *anyopaque) i64,
    stop: *std.atomic.Value(bool),
    progress: ?*const fn (ctx: *anyopaque, line: []const u8) void,
    /// Ends even the write that follows a stop (harness ending, a second
    /// stop): the report is then harness's own, from the claims kept.
    /// Null: a stop during the write ends it, and the write after a stop
    /// runs its grace out.
    hard_stop: ?*std.atomic.Value(bool) = null,
    /// Told of each model request as it ends: what it was for (scope,
    /// extract, gap, write), and "ok" or the error's name. From the thread
    /// that made it.
    on_model: ?*const fn (ctx: *anyopaque, purpose: []const u8, provider: []const u8, model: []const u8, input_tokens: u64, output_tokens: u64, result: []const u8) void = null,
    /// The owner's offset from UTC, in minutes: the report's day is theirs.
    utc_offset_min: i32 = 0,
};

pub const Budget = struct {
    minutes: u32 = 30,
    pages: u32 = 150,
    requests: u32 = 400,
    per_round: u32 = 24,
    per_domain: u32 = 4,
    parallel: u32 = 6,
    engine_pages: u32 = 3,
    page_bytes: u32 = 60000,
    dry: u32 = 2,
    progress_s: u32 = 120,
    /// Search calls in all: a Brave result page or an MCP search call each.
    searches: u32 = 300,

    pub fn of(r: config.Config.Research) Budget {
        return .{
            .minutes = r.minutes,
            .pages = r.pages,
            .requests = r.requests,
            .per_round = r.per_round,
            .per_domain = r.per_domain,
            .parallel = r.parallel,
            .engine_pages = r.engine_pages,
            .page_bytes = r.page_bytes,
            .dry = r.dry,
            .progress_s = r.progress_s,
            .searches = r.searches,
        };
    }
};

pub const Stopped = enum { saturated, no_results, nothing_left, minutes, pages, requests, searches, by_person, model_error };

pub const Counts = struct { found: u32 = 0, read: u32 = 0, cited: u32 = 0, claims: u32 = 0, cut: u32 = 0, requests: u32 = 0 };

pub const Outcome = struct { report_md: []const u8, stopped: Stopped, counts: Counts, summary: []const u8 };

/// One research run on `question`, start to report. Everything it returns
/// is in `arena`. It ends on saturation, nothing left to read, a budget,
/// the stop flag or a model error, and in each case writes the report from
/// what was kept.
pub fn run(arena: Allocator, question: []const u8, b: Budget, s: Seams) !Outcome {
    var r: Run = .{
        .a = arena,
        .question = question,
        .b = b,
        .s = s,
        .client = cloneClient(s.model),
        .domains = .init(arena, b.per_domain),
    };
    defer r.client.deinit();
    defer r.domains.deinit();
    r.start_ms = s.now_ms(s.ctx);
    r.deadline_ms = r.start_ms + @as(i64, b.minutes) * 60_000;
    r.last_progress_ms = r.start_ms;

    try r.scope();
    var initial: std.ArrayList(Wording) = .empty;
    for (r.subs.items, 0..) |sub, i| for (sub.wordings.items) |w| try initial.append(arena, .{ .sub = @intCast(i), .text = w });
    try r.gather(initial.items);

    var stopped: ?Stopped = null;
    while (true) {
        if (r.checkHalt()) break;
        if (r.pages_read >= b.pages) {
            stopped = .pages;
            break;
        }
        const chosen = try r.round();
        r.progressMaybe();
        // a stop during the reads (a read it ended): the stop, not a limit
        if (r.s.stop.load(.acquire)) r.setHalt(.by_person);
        if (r.halted() != .none) break;
        // pages were read but no claim could be asked for: the model, not
        // the pages, ended it
        if (r.extract_ok == 0 and r.extract_failed > 0) {
            if (r.model_failure.len == 0) r.model_failure = r.last_extract_failure;
            stopped = .model_error;
            break;
        }
        r.recent_chosen[r.rounds % dry_rounds] = chosen;
        if (r.saturated()) {
            // dry because nothing was read in those rounds: not saturation
            var read_dry: usize = 0;
            for (r.recent_chosen) |n| read_dry += n;
            stopped = if (r.sources.items.len == 0) .no_results else if (read_dry > 0) .saturated else if (r.search_limited) .searches else .nothing_left;
            break;
        }
        if (r.pages_read >= b.pages) {
            stopped = .pages;
            break;
        }
        if (r.requests.load(.monotonic) >= r.loopCap()) {
            stopped = .requests;
            break;
        }
        if (r.search_limited) {
            // no search is left for a gap step's wordings: the rounds go on
            // over what was found
            if (chosen == 0) {
                stopped = .searches;
                break;
            }
            continue;
        }
        try r.gap();
    }
    return r.finish(stopped orelse switch (r.halted()) {
        .none, .minutes => .minutes,
        .requests => .requests,
        .by_person => .by_person,
        .model_error => .model_error,
    });
}

/// The first JSON object in `text`: from its first "{" to the "}" that
/// closes it, strings and their escapes minded. Null when there is none.
pub fn jsonObject(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    for (text[start..], start..) |c, i| {
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return text[start .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

fn parseObject(a: Allocator, text: []const u8) ?jv.Value {
    const v = jv.parse(a, jsonObject(text) orelse return null) orelse return null;
    return if (v == .object) v else null;
}

/// A copy of `c` with no connection of its own yet: each thread that asks
/// the model gets one, and closes it with `deinit`.
fn cloneClient(c: model.Client) model.Client {
    var out = c;
    if (c.http) |h| {
        var hc = h;
        hc.conn = null;
        hc.ca = null;
        hc.ca_lock = .init;
        hc.detail = null;
        out.http = hc;
    }
    return out;
}

const max_subs = 8;
const max_wordings = 8;
const max_claims_page = 12;
const max_follow_page = 5;
const max_gap_wordings = 3;
const max_notes = 12;
/// Rounds in a row with fewer than `dry` new claims, for every sub-question.
const dry_rounds = 2;
/// The write request's time after a stop or the time limit (from when it is
/// sent), and its least time otherwise: a run that ran out of time still
/// gets its report, and a stopped one gets it soon.
const write_grace_s = 120;
/// The most of the kept claims put in one write request, shared among the
/// sub-questions (small in tests, to see the sharing).
const write_claims_bytes: usize = if (@import("builtin").is_test) 1500 else 200_000;

const Sub = struct { q: []const u8, wordings: std.ArrayList([]const u8) = .empty, new: u32 = 0, dry_streak: u32 = 0 };
const Wording = struct { sub: u32, text: []const u8 };
/// A distinct claim, and the other sources holding the same one.
const Kept = struct { claim: research.Claim, also: std.ArrayList(u32) = .empty };
const Extra = struct { seen: std.ArrayList(research.Seen) = .empty, hop: u8 = 0 };
const Halt = enum(u8) { none, minutes, requests, by_person, model_error };
const Failed = struct {
    why: []const u8,
    /// A failure every request would meet (the key, the budget, the
    /// provider down after the client's retries): the run ends on it.
    systemic: bool,
};
const Asked = union(enum) { text: []const u8, halted, failed: Failed };

fn systemic(e: anyerror) bool {
    return switch (e) {
        error.KeyRefused, error.BudgetSpent, error.NoKey, error.NoUrl, error.SpeechOnly, error.RateLimited, error.Upstream, error.ConnectFailed, error.TlsFailed, error.CertificateRejected, error.BadUrl => true,
        else => false,
    };
}

const Job = struct {
    idx: u32,
    url: []const u8,
    tried: bool = false,
    fetch_err: ?anyerror = null,
    fetched: ?Fetched = null,
    text: []const u8 = "",
    reply: ?[]const u8 = null,
    failed: ?Failed = null,
};

const Worker = struct {
    r: *Run,
    jobs: []Job,
    next: *std.atomic.Value(usize),
    arena: std.heap.ArenaAllocator,
    client: model.Client,

    fn work(w: *Worker) void {
        while (true) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.jobs.len) return;
            w.r.doJob(&w.jobs[i], w.arena.allocator(), &w.client);
        }
    }
};

const Run = struct {
    a: Allocator,
    question: []const u8,
    b: Budget,
    s: Seams,
    client: model.Client,
    domains: research.DomainCounts,
    start_ms: i64 = 0,
    deadline_ms: i64 = 0,
    last_progress_ms: i64 = 0,
    subs: std.ArrayList(Sub) = .empty,
    sources: std.ArrayList(research.Source) = .empty,
    extra: std.ArrayList(Extra) = .empty,
    by_url: std.StringHashMapUnmanaged(u32) = .empty,
    kept: std.ArrayList(Kept) = .empty,
    requests: std.atomic.Value(u32) = .init(0),
    halt: std.atomic.Value(Halt) = .init(.none),
    model_failure: []const u8 = "",
    /// The write request was cut off by the stop flag.
    write_stopped: bool = false,
    /// Claims of each sub-question left out of the write request.
    left_out: []u32 = &.{},
    pages_read: u32 = 0,
    rounds: u32 = 0,
    gaps: u32 = 0,
    searches: u32 = 0,
    search_failures: u32 = 0,
    /// `searches` reached `Budget.searches`: no more are made.
    search_limited: bool = false,
    /// Pages chosen in the last `dry_rounds` rounds.
    recent_chosen: [dry_rounds]usize = @splat(0),
    /// Pages whose claims were asked for: answered, or failed (and why,
    /// the last time).
    extract_ok: u32 = 0,
    extract_failed: u32 = 0,
    last_extract_failure: []const u8 = "",
    bad_quotes: u32 = 0,
    bad_answers: u32 = 0,
    notes: std.ArrayList([]const u8) = .empty,
    more_notes: u32 = 0,

    fn note(r: *Run, comptime fmt: []const u8, args: anytype) !void {
        if (r.notes.items.len >= max_notes) {
            r.more_notes += 1;
            return;
        }
        try r.notes.append(r.a, try std.fmt.allocPrint(r.a, fmt, args));
    }

    fn halted(r: *const Run) Halt {
        return r.halt.load(.acquire);
    }

    fn setHalt(r: *Run, h: Halt) void {
        _ = r.halt.cmpxchgStrong(.none, h, .acq_rel, .acquire);
    }

    /// Whether the run is to end: the stop flag, the clock, or an earlier halt.
    fn checkHalt(r: *Run) bool {
        if (r.s.stop.load(.acquire)) r.setHalt(.by_person);
        if (r.s.now_ms(r.s.ctx) >= r.deadline_ms) r.setHalt(.minutes);
        return r.halted() != .none;
    }

    /// Requests the loop may use: one is kept for the write.
    fn loopCap(r: *const Run) u32 {
        return r.b.requests -| 1;
    }

    fn reserve(r: *Run, write: bool) bool {
        const cap = if (write) r.b.requests else r.loopCap();
        const n = r.requests.fetchAdd(1, .monotonic);
        if (n < cap) return true;
        _ = r.requests.fetchSub(1, .monotonic);
        return false;
    }

    /// One model request for `purpose`, counted and checked against the
    /// budget, the clock and the stop flag first. A failure only systemic
    /// errors turn into a halt; others cost the one request. The write is
    /// sent even after a stop or the time limit, then with `write_grace_s`
    /// from now; the hard stop cuts it off (without one, a stop during a
    /// write that no stop came before).
    fn ask(r: *Run, c: *model.Client, a: Allocator, purpose: []const u8, system: []const u8, user: []const u8, write: bool) Asked {
        if (!write and r.checkHalt()) return .halted;
        if (write) if (r.s.hard_stop) |hs| if (hs.load(.acquire)) {
            r.write_stopped = true;
            return .{ .failed = .{ .why = "stopped", .systemic = false } };
        };
        const h = r.halted();
        const left_s = @divFloor(r.deadline_ms - r.s.now_ms(r.s.ctx), 1000);
        const allowed: i64 = if (!write) left_s else if (h == .by_person or h == .minutes) write_grace_s else @max(left_s, write_grace_s);
        if (allowed < 1) {
            r.setHalt(.minutes);
            return .halted;
        }
        if (!r.reserve(write)) {
            if (!write) r.setHalt(.requests);
            return .halted;
        }
        const msgs = [_]model.Message{.{ .role = .user, .blocks = &.{.{ .text = user }} }};
        // the write: the hard stop where there is one; else after a stop
        // none (the flag is still set: the write would end at once)
        const stop: ?*std.atomic.Value(bool) = if (!write) r.s.stop else if (r.s.hard_stop) |hs| hs else if (h == .by_person) null else r.s.stop;
        const reply = c.sendParts(a, system, "", &msgs, &.{}, .{
            .stop = stop,
            .deadline_s = util.nowSeconds(c.io) + allowed,
        }) catch |e| {
            if (r.s.on_model) |told| told(r.s.ctx, purpose, c.provider, c.model, 0, 0, @errorName(e));
            const sys = systemic(e);
            if (write) {
                if (e == error.Stopped) r.write_stopped = true;
            } else switch (e) {
                error.Stopped => r.setHalt(.by_person),
                error.TimeUp => r.setHalt(.minutes),
                else => if (sys) r.setHalt(.model_error),
            }
            return .{ .failed = .{ .why = c.failure(a, e) catch @errorName(e), .systemic = sys } };
        };
        if (r.s.on_model) |told| told(r.s.ctx, purpose, c.provider, c.model, reply.input_tokens, reply.output_tokens, "ok");
        return .{ .text = reply.text(a) catch return .{ .failed = .{ .why = "out of memory", .systemic = false } } };
    }

    fn progressMaybe(r: *Run) void {
        const post = r.s.progress orelse return;
        const now = r.s.now_ms(r.s.ctx);
        if (now - r.last_progress_ms < @as(i64, r.b.progress_s) * 1000) return;
        r.last_progress_ms = now;
        var buf: [200]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "Research: round {d}, {d} found, {d} read, {d} claims kept.", .{ r.rounds, r.sources.items.len, r.readCount(), r.kept.items.len }) catch return;
        post(r.s.ctx, line);
    }

    fn readCount(r: *const Run) u32 {
        var n: u32 = 0;
        for (r.sources.items) |src| {
            if (src.status == .read) n += 1;
        }
        return n;
    }

    // ---- scope

    fn scope(r: *Run) !void {
        const a = r.a;
        const user = try std.fmt.allocPrint(a, "Today is {s}.\n\nQuestion: {s}", .{ try r.date(), r.question });
        switch (r.ask(&r.client, a, "scope", prompts.scope, user, false)) {
            .text => |txt| if (parseObject(a, txt)) |v| {
                for (jv.arr(jv.get(v, "subs")) orelse &.{}) |sv| {
                    if (r.subs.items.len >= max_subs) break;
                    const q = try oneLine(a, jv.str(jv.get(sv, "q")) orelse continue);
                    if (q.len == 0) continue;
                    var sub: Sub = .{ .q = q };
                    for (jv.arr(jv.get(sv, "wordings")) orelse &.{}) |wv| {
                        if (sub.wordings.items.len >= max_wordings) break;
                        const w = try oneLine(a, jv.str(wv) orelse continue);
                        if (w.len > 0 and !hasWording(sub.wordings.items, w)) try sub.wordings.append(a, w);
                    }
                    if (sub.wordings.items.len == 0) try sub.wordings.append(a, q);
                    try r.subs.append(a, sub);
                }
            } else try r.note("The scope answer was not JSON; the question itself was searched.", .{}),
            .failed => |f| {
                if (f.systemic) r.model_failure = f.why;
                try r.note("The scope request failed: {s}", .{f.why});
            },
            .halted => {},
        }
        if (r.subs.items.len == 0) {
            var sub: Sub = .{ .q = try oneLine(a, r.question) };
            try sub.wordings.append(a, sub.q);
            try r.subs.append(a, sub);
        }
    }

    /// Today in the owner's zone.
    fn date(r: *Run) ![]const u8 {
        const d = util.civil(@divFloor(r.s.now_ms(r.s.ctx) + @as(i64, r.s.utc_offset_min) * 60_000, std.time.ms_per_day));
        return std.fmt.allocPrint(r.a, "{d}-{d:0>2}-{d:0>2}", .{ d.y, d.m, d.d });
    }

    // ---- gather

    /// Sends every wording to every engine: Brave's first `engine_pages`
    /// pages (fewer when a page comes back short), one list from the others.
    fn gather(r: *Run, wordings: []const Wording) !void {
        for (wordings) |w| for (r.s.engines) |engine| {
            const brave = std.mem.eql(u8, engine, "brave");
            const pages: u32 = if (brave) @min(r.b.engine_pages, 10) else 1;
            var page: u32 = 0;
            while (page < pages) : (page += 1) {
                if (r.checkHalt()) return;
                if (r.searches >= r.b.searches) {
                    if (!r.search_limited) try r.note("The search limit ({d}) was reached: no more searches were made.", .{r.b.searches});
                    r.search_limited = true;
                    return;
                }
                r.searches += 1;
                const results = r.s.search(r.s.ctx, r.a, engine, w.text, page) catch |e| {
                    r.search_failures += 1;
                    try r.note("A search on {s} failed for \"{s}\": {s}.", .{ engine, w.text, searchWhy(e) });
                    break;
                };
                for (results, 0..) |res, i| {
                    const rank: u32 = if (brave) res.rank else @intCast(i + 1);
                    _ = try r.addSource(res.url, res.title, .{ .engine = engine, .wording = w.text, .sub = w.sub, .rank = rank }, 0);
                }
                if (results.len < 20) break;
            }
        };
        r.progressMaybe();
    }

    /// The source at `raw`'s normalized address, new or known, with one
    /// more sighting. Null when the address isn't http(s).
    fn addSource(r: *Run, raw: []const u8, title: []const u8, seen: research.Seen, hop: u8) !?u32 {
        const a = r.a;
        const url = research.normalizeUrl(a, raw) orelse return null;
        if (r.by_url.get(url)) |i| {
            const x = &r.extra.items[i];
            for (x.seen.items) |sn| {
                if (sn.sub == seen.sub and std.mem.eql(u8, sn.engine, seen.engine) and std.mem.eql(u8, sn.wording, seen.wording)) return i;
            }
            try x.seen.append(a, seen);
            if (r.sources.items[i].title.len == 0) r.sources.items[i].title = try oneLine(a, title);
            return i;
        }
        const i: u32 = @intCast(r.sources.items.len);
        try r.sources.append(a, .{
            .id = i + 1,
            .url = url,
            .title = try oneLine(a, title),
            .domain = research.domainOf(url),
            .seen = &.{},
            .status = .found,
            .why = "",
        });
        try r.extra.append(a, .{ .hop = hop });
        try r.extra.items[i].seen.append(a, seen);
        try r.by_url.put(a, url, i);
        return i;
    }

    fn syncSeen(r: *Run) void {
        for (r.sources.items, r.extra.items) |*src, x| src.seen = x.seen.items;
    }

    // ---- choose, read, extract

    /// One round: its pages chosen, read and extracted. How many were chosen.
    fn round(r: *Run) !usize {
        r.rounds += 1;
        for (r.subs.items) |*sub| sub.new = 0;
        r.syncSeen();
        const per = @min(r.b.per_round, r.b.pages - r.pages_read);
        const ids = try research.choose(r.a, r.sources.items, @intCast(r.subs.items.len), per, &r.domains, 1, 3);
        const jobs = try r.a.alloc(Job, ids.len);
        for (ids, jobs) |id, *j| j.* = .{ .idx = id - 1, .url = r.sources.items[id - 1].url };

        var next: std.atomic.Value(usize) = .init(0);
        const n_workers: usize = @max(1, @min(r.b.parallel, jobs.len));
        const workers = try r.a.alloc(Worker, n_workers);
        for (workers) |*w| w.* = .{ .r = r, .jobs = jobs, .next = &next, .arena = .init(std.heap.smp_allocator), .client = cloneClient(r.client) };
        defer for (workers) |*w| {
            w.client.deinit();
            w.arena.deinit();
        };
        if (n_workers == 1) {
            workers[0].work();
        } else {
            const threads = try r.a.alloc(?std.Thread, n_workers);
            for (workers, threads) |*w, *th| th.* = std.Thread.spawn(.{}, Worker.work, .{w}) catch null;
            // a thread that didn't start: its share is done by the others,
            // or here
            for (workers, threads) |*w, th| if (th == null) w.work();
            for (threads) |th| if (th) |x| x.join();
        }
        for (jobs) |*j| try r.takeJob(j);
        return jobs.len;
    }

    /// One page: read it, then ask for its claims. On a worker's thread:
    /// it writes only to `j`, and allocates in `a`.
    fn doJob(r: *Run, j: *Job, a: Allocator, c: *model.Client) void {
        if (r.checkHalt()) return;
        j.tried = true;
        const f = r.s.fetch(r.s.ctx, a, j.url) catch |e| {
            j.fetch_err = e;
            return;
        };
        j.fetched = f;
        if (!f.ok) return;
        j.text = util.cut(f.text, r.b.page_bytes);
        const user = r.extractPrompt(a, j.url, f.title, j.text) catch {
            j.failed = .{ .why = "out of memory", .systemic = false };
            return;
        };
        switch (r.ask(c, a, "extract", prompts.extract, user, false)) {
            .text => |txt| j.reply = txt,
            .failed => |fl| j.failed = fl,
            .halted => {},
        }
    }

    fn extractPrompt(r: *const Run, a: Allocator, url: []const u8, title: []const u8, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "Question: {s}\n\nSub-questions:\n", .{r.question});
        for (r.subs.items, 1..) |sub, n| try out.print(a, "{d}. {s}\n", .{ n, sub.q });
        try out.print(a, "\nPage: {s}\nTitle: {s}\n\n<page>\n{s}\n</page>", .{ url, title, text });
        return out.items;
    }

    /// What a worker brought back, taken into the run on its own thread.
    fn takeJob(r: *Run, j: *const Job) !void {
        const a = r.a;
        if (!j.tried) return; // never read: stays found
        r.pages_read += 1;
        const src = &r.sources.items[j.idx];
        if (j.fetch_err) |e| {
            src.status = .failed;
            src.why = try errwords.say(a, @errorName(e));
            return;
        }
        const f = j.fetched.?;
        if (!f.ok) {
            src.status = if (saysRefused(f.why)) .refused else .failed;
            src.why = try a.dupe(u8, f.why);
            return;
        }
        src.status = .read;
        src.text = try a.dupe(u8, j.text);
        if (src.title.len == 0) src.title = try oneLine(a, f.title);
        if (j.failed) |fl| {
            r.extract_failed += 1;
            r.last_extract_failure = try a.dupe(u8, fl.why);
            try r.note("Reading [{d}] failed at the model: {s}", .{ src.id, fl.why });
            if (fl.systemic and r.model_failure.len == 0) r.model_failure = r.last_extract_failure;
        }
        const reply = j.reply orelse return;
        r.extract_ok += 1;
        const v = parseObject(a, reply) orelse {
            r.bad_answers += 1;
            try r.note("The model's answer for [{d}] was not JSON; its claims were not taken.", .{src.id});
            return;
        };
        const base = try a.dupe(u8, if (f.final_url.len > 0) f.final_url else src.url);
        var first_sub: ?u32 = null;
        for (jv.arr(jv.get(v, "claims")) orelse &.{}, 0..) |cv, n| {
            if (n >= max_claims_page) break;
            const sub = r.subOf(jv.get(cv, "sub")) orelse continue;
            const quote = jv.str(jv.get(cv, "quote")) orelse continue;
            const text = try oneLine(a, jv.str(jv.get(cv, "text")) orelse quote);
            if (!research.quoteIn(src.text, quote)) {
                r.bad_quotes += 1;
                continue;
            }
            if (first_sub == null) first_sub = sub;
            try r.addClaim(.{ .sub = sub, .text = text, .quote = try oneLine(a, quote), .source = src.id });
        }
        // one hop: links from a followed page are not followed
        if (r.extra.items[j.idx].hop > 0) return;
        const seen0 = r.extra.items[j.idx].seen.items[0];
        const by = try std.fmt.allocPrint(a, "followed from {d}", .{src.id});
        var n_follow: u32 = 0;
        for (jv.arr(jv.get(v, "follow")) orelse &.{}) |lv| {
            if (n_follow >= max_follow_page) break;
            const link = resolve(a, base, jv.str(lv) orelse continue) orelse continue;
            if (std.mem.eql(u8, link, r.sources.items[j.idx].url)) continue;
            n_follow += 1;
            _ = try r.addSource(link, "", .{ .engine = by, .wording = seen0.wording, .sub = first_sub orelse seen0.sub, .rank = n_follow }, 1);
        }
    }

    /// A claim's sub-question (1-based in the JSON) as an index; with one
    /// sub-question a missing number means it.
    fn subOf(r: *const Run, v: ?jv.Value) ?u32 {
        const n = jv.int(v) orelse return if (r.subs.items.len == 1) 0 else null;
        if (n < 1 or n > r.subs.items.len) return null;
        return @intCast(n - 1);
    }

    fn addClaim(r: *Run, c: research.Claim) !void {
        for (r.kept.items) |*k| {
            if (k.claim.sub != c.sub or research.isNew(&.{k.claim}, c)) continue;
            if (k.claim.source != c.source and std.mem.indexOfScalar(u32, k.also.items, c.source) == null) try k.also.append(r.a, c.source);
            return;
        }
        try r.kept.append(r.a, .{ .claim = c });
        r.subs.items[c.sub].new += 1;
    }

    fn saturated(r: *Run) bool {
        var all = true;
        for (r.subs.items) |*sub| {
            if (sub.new < r.b.dry) sub.dry_streak += 1 else sub.dry_streak = 0;
            if (sub.dry_streak < dry_rounds) all = false;
        }
        return all;
    }

    // ---- gap

    fn gap(r: *Run) !void {
        const a = r.a;
        var user: std.ArrayList(u8) = .empty;
        try user.print(a, "Question: {s}\n\nSub-questions so far:\n", .{r.question});
        for (r.subs.items, 0..) |sub, i| {
            var claims: u32 = 0;
            var sources: std.ArrayList(u32) = .empty;
            for (r.kept.items) |k| if (k.claim.sub == i) {
                claims += 1;
                if (std.mem.indexOfScalar(u32, sources.items, k.claim.source) == null) try sources.append(a, k.claim.source);
                for (k.also.items) |id| if (std.mem.indexOfScalar(u32, sources.items, id) == null) try sources.append(a, id);
            };
            try user.print(a, "\n{d}. {s} ({d} sources, {d} claims)\nWordings used:", .{ i + 1, sub.q, sources.items.len, claims });
            for (sub.wordings.items) |w| try user.print(a, " \"{s}\";", .{w});
            try user.appendSlice(a, "\nClaims:\n");
            var listed: u32 = 0;
            for (r.kept.items) |k| if (k.claim.sub == i and listed < 15) {
                listed += 1;
                try user.print(a, "- {s} [{d}]\n", .{ util.cut(k.claim.text, 300), k.claim.source });
            };
        }
        r.gaps += 1;
        const txt = switch (r.ask(&r.client, a, "gap", prompts.gap, user.items, false)) {
            .text => |x| x,
            .failed => |f| {
                if (f.systemic) r.model_failure = f.why;
                return r.note("A gap step failed: {s}", .{f.why});
            },
            .halted => return,
        };
        const v = parseObject(a, txt) orelse {
            r.bad_answers += 1;
            return r.note("A gap step's answer was not JSON; it added no wordings.", .{});
        };
        var fresh: std.ArrayList(Wording) = .empty;
        const added = try a.alloc(u32, r.subs.items.len);
        @memset(added, 0);
        for (jv.arr(jv.get(v, "wordings")) orelse &.{}) |wv| {
            const sub = r.subOf(jv.get(wv, "sub")) orelse continue;
            const w = try oneLine(a, jv.str(jv.get(wv, "wording")) orelse continue);
            const list = &r.subs.items[sub].wordings;
            if (w.len == 0 or added[sub] >= max_gap_wordings or hasWording(list.items, w)) continue;
            added[sub] += 1;
            try list.append(a, w);
            try fresh.append(a, .{ .sub = sub, .text = w });
        }
        try r.gather(fresh.items);
    }

    // ---- write

    fn readable(r: *Run) ![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (r.kept.items) |k| {
            if (std.mem.indexOfScalar(u32, out.items, k.claim.source) == null) try out.append(r.a, k.claim.source);
            for (k.also.items) |id| if (std.mem.indexOfScalar(u32, out.items, id) == null) try out.append(r.a, id);
        }
        return out.items;
    }

    fn citeList(r: *Run, out: *std.ArrayList(u8), k: Kept) !void {
        try out.print(r.a, "[{d}]", .{k.claim.source});
        for (k.also.items) |id| try out.print(r.a, "[{d}]", .{id});
    }

    fn finish(r: *Run, stopped_in: Stopped) !Outcome {
        const a = r.a;
        var stopped = stopped_in;
        r.syncSeen();
        // every source not read says why
        const budget: ?[]const u8 = switch (stopped) {
            .minutes => "the time limit",
            .pages => "the page limit",
            .requests => "the model request limit",
            .searches => "the search limit",
            else => null,
        };
        for (r.sources.items) |*src| if (src.status == .found) {
            if (r.domains.left(src.domain) == 0) {
                src.status = .skipped_domain;
                src.why = try std.fmt.allocPrint(a, "{d} page{s} tried from {s}", .{ r.b.per_domain, if (r.b.per_domain == 1) "" else "s", src.domain });
            } else if (budget) |which| {
                src.status = .skipped_budget;
                src.why = which;
            } else src.why = "the run ended";
        };

        // nothing kept: nothing to write from, and the model would answer
        // from memory
        var body: ?[]const u8 = null;
        var answer: []const u8 = if (r.readCount() == 0)
            "No page was read."
        else if (r.extract_ok == 0 and r.extract_failed > 0)
            "No claim was taken from the pages read: the model requests for them failed."
        else
            "No page read held a claim on this question.";
        if (r.kept.items.len > 0) {
            const unwritten = "No answer was written: {s}. The claims kept are below, by sub-question.";
            switch (r.ask(&r.client, a, "write", prompts.write, try r.writePrompt(), true)) {
                .text => |txt| if (parseObject(a, txt)) |v| {
                    body = try r.modelSections(v);
                } else {
                    answer = try std.fmt.allocPrint(a, unwritten, .{"the model's answer was not JSON"});
                },
                .failed => |f| if (r.write_stopped) {
                    stopped = .by_person;
                    answer = try std.fmt.allocPrint(a, unwritten, .{"it was stopped"});
                } else {
                    answer = try std.fmt.allocPrint(a, unwritten, .{if (stopped == .model_error) "a model request failed" else "the write request failed"});
                    try r.note("The write request failed: {s}", .{f.why});
                },
                .halted => answer = try std.fmt.allocPrint(a, unwritten, .{"no model request was left for it"}),
            }
        }
        const sections = body orelse try r.plainSections(answer);
        const checked = try research.checkCitations(a, sections, try r.readable());

        var cited: std.ArrayList(u32) = .empty;
        try citedIn(a, checked.text, &cited);

        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "# Research: {s}\n\n{s}\n\n{s}\n\n## How this was searched\n", .{ try oneLine(a, r.question), try r.date(), std.mem.trimEnd(u8, checked.text, "\n") });
        try r.howSearched(&out, stopped, checked.cut, @intCast(cited.items.len));
        try out.appendSlice(a, "\n\n## Sources\n\n");
        try out.appendSlice(a, try research.sourceList(a, r.sources.items, cited.items));
        try out.append(a, '\n');

        const counts: Counts = .{
            .found = @intCast(r.sources.items.len),
            .read = r.readCount(),
            .cited = @intCast(cited.items.len),
            .claims = @intCast(r.kept.items.len),
            .cut = checked.cut,
            .requests = r.requests.load(.monotonic),
        };
        const summary = try std.fmt.allocPrint(a, "{s}\n\n{d} found, {d} read, {d} cited, {d} claims kept. {s}.", .{
            firstParagraph(checked.text), counts.found, counts.read, counts.cited, counts.claims, try r.stopLine(stopped),
        });
        return .{ .report_md = out.items, .stopped = stopped, .counts = counts, .summary = summary };
    }

    /// The write request: the kept claims by sub-question, taken in turn
    /// from each sub-question while they fit in `write_claims_bytes`, so
    /// no sub-question's claims crowd out another's. What didn't fit is
    /// counted in `left_out`.
    fn writePrompt(r: *Run) ![]const u8 {
        const a = r.a;
        const n_subs = r.subs.items.len;
        const lines = try a.alloc([]const u8, r.kept.items.len);
        const by_sub = try a.alloc(std.ArrayList(usize), n_subs);
        for (by_sub) |*l| l.* = .empty;
        for (r.kept.items, lines, 0..) |k, *line, i| {
            var l: std.ArrayList(u8) = .empty;
            try l.print(a, "- {s} (quote: \"{s}\") ", .{ util.cut(k.claim.text, 400), util.cut(k.claim.quote, 400) });
            try r.citeList(&l, k);
            try l.append(a, '\n');
            line.* = l.items;
            try by_sub[k.claim.sub].append(a, i);
        }
        const taken = try a.alloc(usize, n_subs);
        @memset(taken, 0);
        const full = try a.alloc(bool, n_subs);
        @memset(full, false);
        var used: usize = 0;
        var more = true;
        while (more) {
            more = false;
            for (by_sub, taken, full) |list, *n, *f| {
                if (f.* or n.* >= list.items.len) continue;
                const line = lines[list.items[n.*]];
                if (used + line.len > write_claims_bytes) {
                    f.* = true;
                    continue;
                }
                used += line.len;
                n.* += 1;
                more = true;
            }
        }
        r.left_out = try a.alloc(u32, n_subs);
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "Question: {s}\n\nClaims by sub-question, each with its sources:\n", .{r.question});
        for (r.subs.items, by_sub, taken, r.left_out, 1..) |sub, list, n, *left, num| {
            try out.print(a, "\nSub-question {d}: {s}\n", .{ num, sub.q });
            for (list.items[0..n]) |i| try out.appendSlice(a, lines[i]);
            left.* = @intCast(list.items.len - n);
        }
        return out.items;
    }

    fn leftOutTotal(r: *const Run) u32 {
        var n: u32 = 0;
        for (r.left_out) |x| n += x;
        return n;
    }

    fn modelSections(r: *Run, v: jv.Value) ![]const u8 {
        const a = r.a;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "## Answer\n");
        try appendBlock(&out, a, jv.str(jv.get(v, "answer")) orelse "");
        try out.appendSlice(a, "\n## Findings\n");
        for (r.subs.items, 0..) |sub, i| {
            try out.print(a, "\n### {s}\n", .{sub.q});
            for (jv.arr(jv.get(v, "findings")) orelse &.{}) |fv| {
                if (r.subOf(jv.get(fv, "sub")) != @as(u32, @intCast(i))) continue;
                try appendBlock(&out, a, jv.str(jv.get(fv, "text")) orelse "");
            }
        }
        try out.appendSlice(a, "\n## Disagreements\n");
        try appendBlock(&out, a, jv.str(jv.get(v, "disagreements")) orelse "None found.");
        try out.appendSlice(a, "\n## Gaps\n");
        try appendBlock(&out, a, jv.str(jv.get(v, "gaps")) orelse "");
        try r.emptySubs(&out);
        for (r.subs.items, r.left_out) |sub, n| if (n > 0) {
            try out.print(a, "- {d} claims for {s} were left out of the write request (size limit).\n", .{ n, sub.q });
        };
        return out.items;
    }

    /// The report without a write request: `answer`, then the kept claims
    /// by sub-question. A claim's own brackets become parentheses, so its
    /// text can't cite a source; only harness's list after it does.
    fn plainSections(r: *Run, answer: []const u8) ![]const u8 {
        const a = r.a;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "## Answer\n{s}\n\n## Findings\n", .{answer});
        for (r.subs.items, 0..) |sub, i| {
            try out.print(a, "\n### {s}\n", .{sub.q});
            for (r.kept.items) |k| if (k.claim.sub == i) {
                const text = try a.dupe(u8, k.claim.text);
                for (text) |*c| switch (c.*) {
                    '[' => c.* = '(',
                    ']' => c.* = ')',
                    else => {},
                };
                try out.print(a, "- {s} ", .{text});
                try r.citeList(&out, k);
                try out.append(a, '\n');
            };
        }
        try out.appendSlice(a, "\n## Disagreements\nNot assessed.\n\n## Gaps\n");
        try r.emptySubs(&out);
        return out.items;
    }

    fn emptySubs(r: *Run, out: *std.ArrayList(u8)) !void {
        for (r.subs.items, 0..) |sub, i| {
            const any = for (r.kept.items) |k| {
                if (k.claim.sub == i) break true;
            } else false;
            if (!any) try out.print(r.a, "- No page read held a claim for: {s}\n", .{sub.q});
        }
    }

    /// "Stopped by you", or "Stopped: " and why.
    fn stopLine(r: *Run, stopped: Stopped) ![]const u8 {
        if (stopped == .by_person) return "Stopped by you";
        return std.fmt.allocPrint(r.a, "Stopped: {s}", .{try r.whyStopped(stopped)});
    }

    fn whyStopped(r: *Run, stopped: Stopped) ![]const u8 {
        return switch (stopped) {
            .saturated => try std.fmt.allocPrint(r.a, "new pages stopped adding claims ({d} rounds in a row with fewer than {d} new claims for every sub-question)", .{ dry_rounds, r.b.dry }),
            .no_results => "no search returned results",
            .nothing_left => "nothing was left to read",
            .searches => try std.fmt.allocPrint(r.a, "the search limit ({d}) was reached", .{r.b.searches}),
            .minutes => try std.fmt.allocPrint(r.a, "the time limit ({d} min) was reached", .{r.b.minutes}),
            .pages => try std.fmt.allocPrint(r.a, "the page limit ({d}) was reached", .{r.b.pages}),
            .requests => try std.fmt.allocPrint(r.a, "the model request limit ({d}) was reached", .{r.b.requests}),
            .by_person => "by you",
            .model_error => try std.fmt.allocPrint(r.a, "a model request failed ({s})", .{if (r.model_failure.len > 0) r.model_failure else "no answer"}),
        };
    }

    /// The "How this was searched" section's body, written by harness.
    fn howSearched(r: *Run, out: *std.ArrayList(u8), stopped: Stopped, cut: u32, cited: u32) !void {
        const a = r.a;
        try out.print(a, "- {s}.\n- Sub-questions and wordings:\n", .{try r.stopLine(stopped)});
        for (r.subs.items, 1..) |sub, n| {
            try out.print(a, "  {d}. {s}:", .{ n, sub.q });
            for (sub.wordings.items, 0..) |w, i| try out.print(a, "{s} \"{s}\"", .{ if (i > 0) ";" else "", w });
            try out.append(a, '\n');
        }
        try out.appendSlice(a, "- Engines:");
        for (r.s.engines, 0..) |engine, i| {
            const sep = if (i > 0) "," else "";
            if (std.mem.eql(u8, engine, "brave")) {
                try out.print(a, "{s} brave (up to {d} pages of 20 results a wording)", .{ sep, @min(r.b.engine_pages, 10) });
            } else try out.print(a, "{s} {s} (one list a wording)", .{ sep, engine });
        }
        var failed: u32 = 0;
        var refused: u32 = 0;
        for (r.sources.items) |src| switch (src.status) {
            .failed => failed += 1,
            .refused => refused += 1,
            else => {},
        };
        const elapsed_min = @divFloor(r.s.now_ms(r.s.ctx) - r.start_ms, 60_000);
        try out.print(a, ".\n- Searches: {d} of {d} ({d} failed).\n- Rounds: {d}; gap steps: {d}.\n", .{ r.searches, r.b.searches, r.search_failures, r.rounds, r.gaps });
        try out.print(a, "- Found {d}, read {d} ({d} failed, {d} refused), cited {d}.\n", .{ r.sources.items.len, r.readCount(), failed, refused, cited });
        try out.print(a, "- Claims kept: {d}. Quotes not found on their page: {d}. Model answers that were not JSON: {d}. Sentences cut for citing nothing read: {d}.\n", .{ r.kept.items.len, r.bad_quotes, r.bad_answers, cut });
        if (r.leftOutTotal() > 0) try out.print(a, "- Claims left out of the write request (size limit): {d}.\n", .{r.leftOutTotal()});
        try out.print(a, "- Model requests: {d} of {d}. Pages read: {d} of {d}. Time: {d} of {d} min.", .{ r.requests.load(.monotonic), r.b.requests, r.pages_read, r.b.pages, elapsed_min, r.b.minutes });
        for (r.notes.items) |n| try out.print(a, "\n- {s}", .{n});
        if (r.more_notes > 0) try out.print(a, "\n- And {d} more like these.", .{r.more_notes});
    }
};

/// A copy of `s` on one line: line breaks as spaces, trimmed.
fn oneLine(a: Allocator, s: []const u8) ![]const u8 {
    const buf = try a.dupe(u8, std.mem.trim(u8, s, " \t\r\n"));
    for (buf) |*c| {
        if (c.* == '\r' or c.* == '\n') c.* = ' ';
    }
    return buf;
}

/// Why a search failed, as the report says it.
fn searchWhy(e: anyerror) []const u8 {
    return switch (e) {
        error.SearchRateLimited => "the engine said too many requests (429)",
        error.SearchRateLimitedAgain => "the engine said too many requests (429), after one wait",
        error.SearchFailed => "the engine answered an error",
        error.SearchNotJson => "the engine's answer was not JSON",
        error.SearchRedirectStopped => "the engine redirected elsewhere",
        error.RefusedByRule => "refused by a deny mcp rule",
        error.NoSuchTool => "no such MCP tool is running",
        error.MoneyTool => "it is a money tool, never used for search",
        else => errwords.of(@errorName(e)) orelse "it failed",
    };
}

fn saysRefused(why: []const u8) bool {
    var i: usize = 0;
    while (i + 7 <= why.len) : (i += 1) if (std.ascii.eqlIgnoreCase(why[i .. i + 7], "refused")) return true;
    return false;
}

fn hasWording(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, w)) return true;
    return false;
}

/// The model's markdown under a heading of harness's: its own heading
/// marks dropped, so the report's sections stay harness's.
fn appendBlock(out: *std.ArrayList(u8), a: Allocator, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '\n');
    var any = false;
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "#")) line = std.mem.trimStart(u8, line, " \t#");
        try out.appendSlice(a, line);
        try out.append(a, '\n');
        any = true;
    }
    if (!any) try out.append(a, '\n');
}

/// The numbers cited in `text`, a report that passed checkCitations: every
/// bracket with a digit in it, not right before "(" and not in a heading,
/// is "n", "n, m" or a range "n-m" / "n–m".
fn citedIn(a: Allocator, text: []const u8, out: *std.ArrayList(u32)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (isHeading(line)) continue;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, i, '[')) |open| {
            const close = std.mem.indexOfScalarPos(u8, line, open, ']') orelse break;
            i = open + 1;
            if (close + 1 < line.len and line[close + 1] == '(') continue; // a link
            const inner = line[open + 1 .. close];
            if (std.mem.indexOfAny(u8, inner, "0123456789") == null) continue;
            var items = std.mem.splitScalar(u8, inner, ',');
            while (items.next()) |item| {
                var lo_s = item;
                var hi_s = item;
                if (std.mem.indexOfScalar(u8, item, '-')) |d| {
                    lo_s = item[0..d];
                    hi_s = item[d + 1 ..];
                } else if (std.mem.indexOf(u8, item, "\u{2013}")) |d| {
                    lo_s = item[0..d];
                    hi_s = item[d + 3 ..];
                }
                const lo = std.fmt.parseInt(u32, std.mem.trim(u8, lo_s, " "), 10) catch continue;
                const hi = std.fmt.parseInt(u32, std.mem.trim(u8, hi_s, " "), 10) catch continue;
                if (hi < lo or hi - lo > 1000) continue;
                var n = lo;
                while (true) : (n += 1) {
                    if (std.mem.indexOfScalar(u32, out.items, n) == null) try out.append(a, n);
                    if (n == hi) break;
                }
            }
        }
    }
}

/// A Markdown heading: one to six "#" and a space.
fn isHeading(line: []const u8) bool {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    return n > 0 and n <= 6 and n < line.len and line[n] == ' ';
}

/// The first paragraph under "## Answer".
fn firstParagraph(sections: []const u8) []const u8 {
    const head = "## Answer\n";
    const at = (std.mem.indexOf(u8, sections, head) orelse return "") + head.len;
    const rest = sections[at..];
    const end = std.mem.indexOf(u8, rest, "\n\n") orelse rest.len;
    return std.mem.trim(u8, rest[0..end], " \n");
}

/// `link` as an absolute, normalized address: absolute ones as they are,
/// "//host/..." and "/path" against `base`. Null for anything else.
fn resolve(a: Allocator, base: []const u8, link_raw: []const u8) ?[]const u8 {
    const link = std.mem.trim(u8, link_raw, " \t\r\n");
    if (std.mem.indexOf(u8, link, "://") != null) return research.normalizeUrl(a, link);
    const sep = std.mem.indexOf(u8, base, "://") orelse return null;
    if (std.mem.startsWith(u8, link, "//")) {
        return research.normalizeUrl(a, std.fmt.allocPrint(a, "{s}:{s}", .{ base[0..sep], link }) catch return null);
    }
    if (std.mem.startsWith(u8, link, "/")) {
        const rest = base[sep + 3 ..];
        const origin = base[0 .. sep + 3 + (std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len)];
        return research.normalizeUrl(a, std.fmt.allocPrint(a, "{s}{s}", .{ origin, link }) catch return null);
    }
    return null;
}

// ---- tests

const t = std.testing;

/// 2026-12-20 10:00 UTC.
const test_now_ms: i64 = 1_797_724_800_000 + 10 * 3_600_000;

const FakeList = struct { engine: []const u8, wording: []const u8 = "", page: u32 = 0, urls: []const []const u8 };
const FakePage = struct { url: []const u8, text: []const u8 };

/// In-process seams: result lists by engine, wording and page; page texts
/// from a table; a clock that moves `step` each time it is read.
const Fake = struct {
    a: Allocator,
    lists: []const FakeList = &.{},
    pages: []const FakePage = &.{},
    any_text: ?[]const u8 = null,
    clock: i64 = test_now_ms,
    step: i64 = 0,
    stop_after: usize = 0,
    stop: std.atomic.Value(bool) = .init(false),
    fetched: std.ArrayList([]const u8) = .empty,
    searched: std.ArrayList([]const u8) = .empty,
    lines: u32 = 0,
    mu: std.Io.Mutex = .init,
    /// Passed as the run's hard stop when set.
    with_hard: bool = false,
    hard: std.atomic.Value(bool) = .init(false),
    utc_offset_min: i32 = 0,
    /// "purpose:result" of each model request, in the order they ended.
    asked: std.ArrayList([]const u8) = .empty,

    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }

    fn search(ctx: *anyopaque, arena: Allocator, engine: []const u8, wording: []const u8, page: u32) anyerror![]tools.SearchResult {
        const f = of(ctx);
        try f.searched.append(f.a, try std.fmt.allocPrint(f.a, "{s}|{s}|{d}", .{ engine, wording, page }));
        for (f.lists) |l| {
            if (!std.mem.eql(u8, l.engine, engine) or l.page != page) continue;
            if (l.wording.len > 0 and !std.mem.eql(u8, l.wording, wording)) continue;
            const out = try arena.alloc(tools.SearchResult, l.urls.len);
            for (l.urls, out, 0..) |u, *r, i| r.* = .{
                .title = try std.fmt.allocPrint(arena, "Page {d}", .{i}),
                .url = u,
                .description = "",
                .rank = page * 20 + @as(u32, @intCast(i)) + 1,
            };
            return out;
        }
        return &.{};
    }

    fn fetch(ctx: *anyopaque, arena: Allocator, url: []const u8) anyerror!Fetched {
        _ = arena;
        const f = of(ctx);
        f.mu.lockUncancelable(t.io);
        defer f.mu.unlock(t.io);
        try f.fetched.append(f.a, try f.a.dupe(u8, url));
        if (f.stop_after > 0 and f.fetched.items.len >= f.stop_after) f.stop.store(true, .release);
        for (f.pages) |p| if (std.mem.eql(u8, p.url, url)) return .{ .ok = true, .text = p.text, .why = "", .final_url = url };
        if (f.any_text) |x| return .{ .ok = true, .text = x, .why = "", .final_url = url };
        return .{ .ok = false, .text = "", .why = "not found", .final_url = url };
    }

    fn now(ctx: *anyopaque) i64 {
        const f = of(ctx);
        f.mu.lockUncancelable(t.io);
        defer f.mu.unlock(t.io);
        const n = f.clock;
        f.clock += f.step;
        return n;
    }

    fn progress(ctx: *anyopaque, line: []const u8) void {
        _ = line;
        of(ctx).lines += 1;
    }

    fn onModel(ctx: *anyopaque, purpose: []const u8, provider: []const u8, _: []const u8, input_tokens: u64, output_tokens: u64, result: []const u8) void {
        _ = provider;
        _ = input_tokens;
        _ = output_tokens;
        const f = of(ctx);
        f.mu.lockUncancelable(t.io);
        defer f.mu.unlock(t.io);
        f.asked.append(f.a, std.fmt.allocPrint(f.a, "{s}:{s}", .{ purpose, result }) catch return) catch {};
    }

    fn times(f: *const Fake, url: []const u8) u32 {
        var n: u32 = 0;
        for (f.fetched.items) |u| {
            if (std.mem.eql(u8, u, url)) n += 1;
        }
        return n;
    }

    fn didSearch(f: *const Fake, line: []const u8) bool {
        for (f.searched.items) |x| if (std.mem.eql(u8, x, line)) return true;
        return false;
    }
};

/// Scripts the n-th model answer as `text`.
fn say(e: *model.TestEnv, n: u32, text: []const u8) !void {
    const body = try std.fmt.allocPrint(e.arena.allocator(), "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}", .{std.json.fmt(text, .{})});
    try e.script(n, body);
}

fn runWith(e: *model.TestEnv, f: *Fake, question: []const u8, b: Budget, engines: []const []const u8) !Outcome {
    var c = try e.client();
    defer c.deinit();
    return run(f.a, question, b, .{
        .ctx = f,
        .search = Fake.search,
        .engines = engines,
        .fetch = Fake.fetch,
        .model = c,
        .now_ms = Fake.now,
        .stop = &f.stop,
        .hard_stop = if (f.with_hard) &f.hard else null,
        .progress = Fake.progress,
        .on_model = Fake.onModel,
        .utc_offset_min = f.utc_offset_min,
    });
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const brave_only: []const []const u8 = &.{"brave"};
const scope_sky = "Here is the plan: {\"subs\":[{\"q\":\"Why is the sky blue?\",\"wordings\":[\"sky blue\"],\"covered\":\"the cause\"}]}";
const no_claims = "{\"claims\":[],\"follow\":[]}";
const sky_text = "Rayleigh scattering makes the daytime sky look blue to us. Sunsets look red because the light crosses much more air.";
const sky_claims = "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes the sky blue.\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"},{\"sub\":1,\"text\":\"Sunsets are red.\",\"quote\":\"Sunsets look red because the light crosses much more air\"}],\"follow\":[]}";
const write_sky = "{\"answer\":\"Scattering of sunlight makes the sky blue [1].\",\"findings\":[{\"sub\":1,\"text\":\"- Rayleigh scattering makes it blue [1].\"}],\"disagreements\":\"None found.\",\"gaps\":\"Nothing on other planets.\"}";
/// Fits every kind of request after the scope: no claims, no wordings, a short report.
const any_answer = "{\"claims\":[],\"follow\":[],\"wordings\":[],\"answer\":\"Nothing yet.\",\"findings\":[],\"disagreements\":\"None found.\",\"gaps\":\"All of it.\"}";
/// The same, with a claim on sky_text.
const any_with_claims = "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes the sky blue.\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"}],\"follow\":[],\"wordings\":[],\"answer\":\"Scattering makes the sky blue [1].\",\"findings\":[{\"sub\":1,\"text\":\"- Rayleigh scattering makes it blue [1].\"}],\"disagreements\":\"None found.\",\"gaps\":\"None.\"}";
const four: []const []const u8 = &.{ "https://a.com/1", "https://b.com/2", "https://c.com/3", "https://d.com/4" };

test "research_jsonObject_finds_the_first_object_minding_strings" {
    try t.expectEqualStrings("{\"a\":\"}{\\\"\",\"b\":{\"c\":1}}", jsonObject("Sure! {\"a\":\"}{\\\"\",\"b\":{\"c\":1}} and more }").?);
    try t.expect(jsonObject("no json here") == null);
    try t.expect(jsonObject("{\"open\":") == null);
}

test "a_run_reads_past_the_top_ten_across_domains_and_engines" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p0: [20][]const u8 = undefined;
    var p1: [20][]const u8 = undefined;
    var x: [5][]const u8 = undefined;
    for (0..20) |i| {
        p0[i] = try std.fmt.allocPrint(a, "https://d{d}.com/p{d}", .{ i % 5, i }); // rank i+1
        p1[i] = try std.fmt.allocPrint(a, "https://e{d}.com/q{d}", .{ i % 5, i }); // rank 21+i
    }
    for (0..5) |i| x[i] = try std.fmt.allocPrint(a, "https://x{d}.org/r{d}", .{ i, i });
    var f: Fake = .{ .a = a, .any_text = "Nothing on this page bears on it.", .lists = &.{
        .{ .engine = "brave", .page = 0, .urls = &p0 },
        .{ .engine = "brave", .page = 1, .urls = &p1 },
        .{ .engine = "exa", .urls = &x },
    } };
    try say(&e, 1, "{\"subs\":[{\"q\":\"What is w?\",\"wordings\":[\"w\"]}]}");
    for (2..11) |n| try say(&e, @intCast(n), no_claims);
    const out = try runWith(&e, &f, "What is w?", .{ .parallel = 1, .pages = 9, .per_round = 9, .per_domain = 2, .engine_pages = 2 }, &.{ "brave", "exa" });
    try t.expectEqual(Stopped.pages, out.stopped);
    try t.expectEqual(@as(usize, 9), f.fetched.items.len);
    var deep: u32 = 0;
    var exa: u32 = 0;
    var per_host = std.StringHashMap(u32).init(a);
    for (f.fetched.items) |u| {
        if (has(u, ".org/")) exa += 1;
        if (has(u, "/q")) deep += 1;
        if (std.mem.indexOf(u8, u, "/p")) |i| {
            if ((try std.fmt.parseInt(u32, u[i + 2 ..], 10)) + 1 > 10) deep += 1;
        }
        const host = u["https://".len..std.mem.indexOfScalarPos(u8, u, "https://".len, '/').?];
        const g = try per_host.getOrPut(host);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
        try t.expect(g.value_ptr.* <= 2);
    }
    try t.expect(deep >= 3);
    try t.expect(exa >= 1);
    try t.expect(f.didSearch("brave|w|0") and f.didSearch("brave|w|1") and f.didSearch("exa|w|0"));
    try t.expect(!f.didSearch("brave|w|2") and !f.didSearch("exa|w|1"));
    try t.expectEqual(@as(u32, 45), out.counts.found);
    try t.expectEqual(@as(u32, 9), out.counts.read);
    // no claims kept: no write request
    try t.expectEqual(@as(u32, 10), out.counts.requests);
    try t.expectEqual(@as(u32, 10), e.server.modelRequests());
    try t.expect(has(out.report_md, "skipped, domain limit: 2 pages tried from "));
}

test "quotes_not_in_their_page_are_dropped" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes it blue.\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"},{\"sub\":1,\"text\":\"The sky is green.\",\"quote\":\"the daytime sky looks green to everyone\"}],\"follow\":[]}");
    // an answer that is not JSON costs its page's claims, not the run
    try say(&e, 3, "I can't read this page.");
    try say(&e, 4, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 2 }, brave_only);
    try t.expectEqual(Stopped.pages, out.stopped);
    try t.expectEqual(@as(u32, 1), out.counts.claims);
    try t.expectEqual(@as(u32, 2), out.counts.read);
    const write_req = try e.request(4);
    try t.expect(has(write_req, "Rayleigh scattering makes the daytime sky look blue"));
    try t.expect(!has(write_req, "looks green"));
    try t.expect(has(out.report_md, "Quotes not found on their page: 1"));
    try t.expect(has(out.report_md, "not JSON"));
}

test "the_same_results_for_every_wording_stop_on_saturation_quickly" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try say(&e, 3, sky_claims);
    try say(&e, 4, "{\"wordings\":[{\"sub\":1,\"wording\":\"sky colour physics\"}]}");
    try say(&e, 5, sky_claims);
    try say(&e, 6, sky_claims);
    try say(&e, 7, "{\"wordings\":[{\"sub\":1,\"wording\":\"blue sky cause\"}]}");
    try say(&e, 8, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .per_round = 2 }, brave_only);
    try t.expectEqual(Stopped.saturated, out.stopped);
    try t.expectEqual(@as(u32, 8), e.server.modelRequests());
    try t.expect(has(out.report_md, "gap steps: 2"));
    try t.expect(f.didSearch("brave|sky colour physics|0") and f.didSearch("brave|blue sky cause|0"));
    try t.expectEqual(@as(usize, 4), f.fetched.items.len);
    try t.expectEqual(@as(u32, 2), out.counts.claims);
}

fn budgetRun(a: Allocator, b: Budget, step: i64, requests_seen: *u32) !Outcome {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var f: Fake = .{ .a = a, .any_text = sky_text, .step = step, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    for (2..12) |n| try say(&e, @intCast(n), any_with_claims);
    const out = try runWith(&e, &f, "Why is the sky blue?", b, brave_only);
    requests_seen.* = e.server.modelRequests();
    return out;
}

test "each_budget_stops_the_run_and_says_why" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var n: u32 = 0;
    // the clock moves 20 s each time it is read
    const by_time = try budgetRun(a, .{ .parallel = 1, .minutes = 1 }, 20_000, &n);
    try t.expectEqual(Stopped.minutes, by_time.stopped);
    try t.expect(has(by_time.report_md, "the time limit (1 min) was reached"));
    // nothing was read, so nothing was asked to be written from memory
    try t.expect(has(by_time.report_md, "## Answer\nNo page was read."));
    try t.expect(!has(by_time.report_md, "Scattering makes the sky blue [1]."));
    const by_pages = try budgetRun(a, .{ .parallel = 1, .pages = 2 }, 0, &n);
    try t.expectEqual(Stopped.pages, by_pages.stopped);
    try t.expectEqual(@as(u32, 2), by_pages.counts.read);
    try t.expect(has(by_pages.report_md, "the page limit (2) was reached"));
    const by_requests = try budgetRun(a, .{ .parallel = 1, .requests = 3 }, 0, &n);
    try t.expectEqual(Stopped.requests, by_requests.stopped);
    try t.expectEqual(@as(u32, 3), n);
    try t.expectEqual(@as(u32, 3), by_requests.counts.requests);
    try t.expect(has(by_requests.report_md, "the model request limit (3) was reached"));
}

test "a_stop_writes_what_was_kept" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .stop_after = 2, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try say(&e, 3, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.by_person, out.stopped);
    try t.expectEqual(@as(usize, 2), f.fetched.items.len);
    try t.expectEqual(@as(u32, 3), e.server.modelRequests());
    try t.expect(has(out.report_md, "- Rayleigh scattering makes it blue [1]."));
    try t.expect(has(out.report_md, "- Stopped by you."));
    try t.expect(has(out.summary, "Stopped by you."));
    try t.expect(has(out.summary, "Scattering of sunlight makes the sky blue [1]."));
}

test "followed_citations_are_read_once" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = &.{ "https://a.com/1", "https://b.com/2" } }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, "{\"claims\":[],\"follow\":[\"https://Primary.org/study?utm_source=a#top\"]}");
    try say(&e, 3, "{\"claims\":[],\"follow\":[\"https://primary.org/study\"]}");
    try say(&e, 4, "{\"wordings\":[]}");
    // a link from a followed page is past the one hop
    try say(&e, 5, "{\"claims\":[],\"follow\":[\"https://deeper.org/x\"]}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(@as(u32, 1), f.times("https://primary.org/study"));
    try t.expectEqual(@as(u32, 0), f.times("https://deeper.org/x"));
    try t.expectEqual(@as(usize, 3), f.fetched.items.len);
    try t.expectEqual(@as(u32, 3), out.counts.found);
    try t.expect(has(out.report_md, "followed from 1"));
    try t.expect(has(out.report_md, "followed from 2"));
    try t.expectEqual(@as(u32, 5), e.server.modelRequests());
}

test "the_report_has_its_sections_and_source_lists" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four[0..3] }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try say(&e, 3, no_claims);
    try say(&e, 4, "{\"answer\":\"Scattering makes the sky blue [1].\",\"findings\":[{\"sub\":1,\"text\":\"Rayleigh scattering makes it blue [1]. The moon is cheese [9].\"}],\"disagreements\":\"None found.\",\"gaps\":\"## Nothing on Mars.\"}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 2 }, brave_only);
    const r = out.report_md;
    try t.expect(std.mem.startsWith(u8, r, "# Research: Why is the sky blue?\n"));
    try t.expect(has(r, "2026-12-20"));
    const order = [_][]const u8{ "\n## Answer\n", "\n## Findings\n", "\n### Why is the sky blue?\n", "\n## Disagreements\n", "\n## Gaps\n", "\n## How this was searched\n", "\n## Sources\n", "\n### Read and cited\n", "\n### Read, not cited\n", "\n### Found, not read\n" };
    var at: usize = 0;
    for (order) |h| {
        const i = std.mem.indexOfPos(u8, r, at, h) orelse {
            std.debug.print("missing or out of order: {s}\n{s}\n", .{ h, r });
            return error.TestUnexpectedResult;
        };
        at = i + 1;
    }
    // the model's own heading marks don't make sections
    try t.expect(!has(r, "## Nothing on Mars"));
    try t.expect(has(r, "Nothing on Mars."));
    try t.expect(!has(r, "cheese"));
    try t.expectEqual(@as(u32, 1), out.counts.cut);
    try t.expectEqual(@as(u32, 1), out.counts.cited);
    try t.expectEqual(@as(u32, 2), out.counts.claims);
    try t.expect(has(r, "Rayleigh scattering makes it blue [1]."));
    try t.expect(has(r, "the page limit (2) was reached"));
}

test "a_model_error_ends_with_a_report_of_what_was_kept" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    // a claim's own text can't cite a source: its brackets go
    try say(&e, 2, "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes the sky blue [2].\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"},{\"sub\":1,\"text\":\"Sunsets are red.\",\"quote\":\"Sunsets look red because the light crosses much more air\"}],\"follow\":[]}");
    // the third request and the write have no script: the stand-in answers 500
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.model_error, out.stopped);
    try t.expectEqual(@as(u32, 4), e.server.modelRequests());
    const r = out.report_md;
    try t.expect(has(r, "\n## Findings\n"));
    try t.expect(has(r, "- Scattering makes the sky blue (2). [1]"));
    try t.expect(!has(r, "blue [2]"));
    try t.expect(has(r, "No answer was written"));
    try t.expect(has(r, "a model request failed"));
    try t.expectEqual(@as(u32, 2), out.counts.claims);
}

test "research_pages_are_read_and_extracted_in_parallel" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    // which page gets which answer is up to the threads: all say the same
    for (2..6) |n| try say(&e, @intCast(n), sky_claims);
    try say(&e, 6, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 3, .pages = 4 }, brave_only);
    try t.expectEqual(Stopped.pages, out.stopped);
    try t.expectEqual(@as(usize, 4), f.fetched.items.len);
    for (four) |u| try t.expectEqual(@as(u32, 1), f.times(u));
    try t.expectEqual(@as(u32, 4), out.counts.read);
    try t.expectEqual(@as(u32, 2), out.counts.claims);
    try t.expectEqual(@as(u32, 6), e.server.modelRequests());
    try t.expect(has(out.report_md, "- Rayleigh scattering makes it blue [1]."));
}

test "research_with_no_claims_kept_nothing_is_written_from_memory" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, no_claims);
    try say(&e, 3, no_claims);
    try say(&e, 4, "{\"answer\":\"The sky is blue, as everyone knows.\",\"findings\":[],\"disagreements\":\"None.\",\"gaps\":\"None.\"}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 2 }, brave_only);
    try t.expectEqual(@as(u32, 3), e.server.modelRequests());
    try t.expect(has(out.report_md, "## Answer\nNo page read held a claim on this question."));
    try t.expect(!has(out.report_md, "everyone knows"));
    try t.expect(!has(out.summary, "everyone knows"));
}

fn stopWhenWriting(e: *model.TestEnv, flag: *std.atomic.Value(bool)) void {
    while (e.server.modelRequests() < 3) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    flag.store(true, .release);
}

test "research_a_stop_during_the_write_ends_it_with_the_claims_kept" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try e.script(3, "{\"delay_ms\":8000,\"content\":[{\"type\":\"text\",\"text\":\"too late\"}],\"stop_reason\":\"end_turn\"}");
    const th = try std.Thread.spawn(.{}, stopWhenWriting, .{ &e, &f.stop });
    defer th.join();
    const start = std.Io.Clock.awake.now(t.io);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 1 }, brave_only);
    try t.expect(start.durationTo(std.Io.Clock.awake.now(t.io)).toMilliseconds() < 4000);
    try t.expectEqual(Stopped.by_person, out.stopped);
    try t.expect(has(out.report_md, "- Scattering makes the sky blue. [1]"));
    try t.expect(has(out.report_md, "- Stopped by you."));
    try t.expect(has(out.summary, "Stopped by you."));
}

test "research_a_failed_page_request_costs_only_that_page" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try e.script(2, "{\"status\":400}"); // refused: that page's request only
    try say(&e, 3, sky_claims);
    try say(&e, 4, no_claims);
    try say(&e, 5, "{\"answer\":\"Scattering [2].\",\"findings\":[{\"sub\":1,\"text\":\"- Rayleigh scattering makes it blue [2].\"}],\"disagreements\":\"None found.\",\"gaps\":\"None.\"}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 3 }, brave_only);
    try t.expectEqual(Stopped.pages, out.stopped);
    try t.expectEqual(@as(u32, 5), e.server.modelRequests());
    try t.expectEqual(@as(u32, 2), out.counts.claims);
    try t.expect(has(out.report_md, "Reading [1] failed at the model"));
    try t.expect(has(out.report_md, "- Rayleigh scattering makes it blue [2]."));
}

test "research_a_model_error_after_claims_were_kept_still_writes" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try e.script(3, "{\"status\":503}"); // the provider is down: every request would fail
    try say(&e, 4, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.model_error, out.stopped);
    try t.expectEqual(@as(u32, 4), e.server.modelRequests());
    try t.expect(has(out.report_md, "- Rayleigh scattering makes it blue [1]."));
    try t.expect(has(out.report_md, "a model request failed"));
}

test "research_the_write_request_shares_its_size_among_sub_questions" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    var reply: std.ArrayList(u8) = .empty;
    try reply.appendSlice(a, "{\"claims\":[");
    for (0..11) |i| {
        const q = try std.fmt.allocPrint(a, "Item{d} reads lorem{d} ipsum{d} dolor{d} sitamet{d} consect{d} adipis{d} elitsed{d} doeius{d} tempor{d} incidid{d} utlabore{d}", .{ i, i, i, i, i, i, i, i, i, i, i, i });
        try page.print(a, "{s}. ", .{q});
        try reply.print(a, "{{\"sub\":1,\"text\":\"Claim {d}.\",\"quote\":\"{s}\"}},", .{ i, q });
    }
    try page.appendSlice(a, "The second matter is settled by the late survey of the northern fields.");
    try reply.appendSlice(a, "{\"sub\":2,\"text\":\"The second is settled.\",\"quote\":\"The second matter is settled by the late survey\"}],\"follow\":[]}");
    var f: Fake = .{ .a = a, .any_text = page.items, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, "{\"subs\":[{\"q\":\"First?\",\"wordings\":[\"first\"]},{\"q\":\"Second?\",\"wordings\":[\"second\"]}]}");
    try say(&e, 2, reply.items);
    try say(&e, 3, write_sky);
    const out = try runWith(&e, &f, "Two things?", .{ .parallel = 1, .pages = 1 }, brave_only);
    try t.expectEqual(@as(u32, 12), out.counts.claims);
    const req = try e.request(3);
    // the second sub-question's claim is in, though the first's fill the limit
    try t.expect(has(req, "The second is settled."));
    try t.expect(!has(req, "Claim 10."));
    try t.expect(has(out.report_md, "Claims left out of the write request (size limit): "));
    try t.expect(has(out.report_md, "claims for First? were left out of the write request (size limit)"));
}

test "research_no_search_results_say_so_as_the_stop" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator() };
    try say(&e, 1, scope_sky);
    try say(&e, 2, "{\"wordings\":[{\"sub\":1,\"wording\":\"blue sky\"}]}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.no_results, out.stopped);
    try t.expectEqual(@as(u32, 2), e.server.modelRequests());
    try t.expect(has(out.report_md, "Stopped: no search returned results."));
}

test "research_citedIn_skips_headings_and_ends_ranges_at_their_end" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var got: std.ArrayList(u32) = .empty;
    try citedIn(ar.allocator(), "### Topic [3]\nText [1-2]. More [5\u{2013}5] and [x](https://a.com/9).\nLast [4294967295-4294967295].", &got);
    try t.expectEqualSlices(u32, &.{ 1, 2, 5, 4294967295 }, got.items);
}

test "research_budget_comes_from_the_research_settings" {
    const b = Budget.of(.{ .minutes = 5, .pages = 7, .parallel = 2 });
    try t.expectEqual(@as(u32, 5), b.minutes);
    try t.expectEqual(@as(u32, 7), b.pages);
    try t.expectEqual(@as(u32, 2), b.parallel);
    try t.expectEqual(@as(u32, 400), b.requests);
}

test "research_every_model_request_is_told_with_its_purpose" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try say(&e, 3, "I can't read this page.");
    try say(&e, 4, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .pages = 2 }, brave_only);
    try t.expectEqual(@as(u32, 4), out.counts.requests);
    try t.expectEqual(@as(usize, 4), f.asked.items.len);
    for (f.asked.items, [_][]const u8{ "scope:ok", "extract:ok", "extract:ok", "write:ok" }) |got, want| try t.expectEqualStrings(want, got);
}

fn hardWhenWriting(e: *model.TestEnv, flag: *std.atomic.Value(bool)) void {
    while (e.server.modelRequests() < 3) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    flag.store(true, .release);
}

test "research_a_hard_stop_cuts_the_write_after_a_stop" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    // stopped at the second page; the write after it waits for the hard stop
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .stop_after = 2, .with_hard = true, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try e.script(3, "{\"delay_ms\":8000,\"content\":[{\"type\":\"text\",\"text\":\"too late\"}],\"stop_reason\":\"end_turn\"}");
    const th = try std.Thread.spawn(.{}, hardWhenWriting, .{ &e, &f.hard });
    defer th.join();
    const start = std.Io.Clock.awake.now(t.io);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expect(start.durationTo(std.Io.Clock.awake.now(t.io)).toMilliseconds() < 4000);
    try t.expectEqual(Stopped.by_person, out.stopped);
    try t.expect(has(out.report_md, "No answer was written: it was stopped."));
    try t.expect(has(out.report_md, "- Scattering makes the sky blue. [1]"));
    try t.expectEqualStrings("write:Stopped", f.asked.items[f.asked.items.len - 1]);
    // set before the write: it isn't sent
    var e2: model.TestEnv = undefined;
    try e2.init();
    defer e2.deinit();
    var f2: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .stop_after = 2, .with_hard = true, .lists = &.{.{ .engine = "brave", .urls = four }} };
    f2.hard.store(true, .release);
    try say(&e2, 1, scope_sky);
    try say(&e2, 2, sky_claims);
    const out2 = try runWith(&e2, &f2, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(@as(u32, 2), e2.server.modelRequests());
    try t.expect(has(out2.report_md, "No answer was written: it was stopped."));
}

test "research_every_extraction_failing_ends_as_a_model_error_not_saturation" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    // each page's request refused (not a failure every request would meet)
    for (2..6) |n| try e.script(@intCast(n), "{\"status\":400,\"message\":\"page too odd\"}");
    try say(&e, 6, "{\"wordings\":[]}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.model_error, out.stopped);
    try t.expectEqual(@as(u32, 5), e.server.modelRequests());
    try t.expect(has(out.report_md, "Stopped: a model request failed ("));
    try t.expect(!has(out.report_md, "new pages stopped adding claims"));
    // pages were read: the answer doesn't say none held a claim
    try t.expect(has(out.report_md, "## Answer\nNo claim was taken from the pages read: the model requests for them failed."));
    try t.expect(systemic(error.TlsFailed) and systemic(error.CertificateRejected) and systemic(error.BadUrl));
}

test "research_every_unread_source_says_why" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .stop_after = 2, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    try say(&e, 3, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expectEqual(Stopped.by_person, out.stopped);
    try t.expect(has(out.report_md, "https://c.com/3 (brave, \"sky blue\", 3) — not read: the run ended"));
    try t.expect(has(out.report_md, "https://d.com/4 (brave, \"sky blue\", 4) — not read: the run ended"));
    // no line of the list ends with a bare label
    var lines = std.mem.splitScalar(u8, out.report_md, '\n');
    while (lines.next()) |l| try t.expect(!std.mem.endsWith(u8, l, "— not read"));
}

test "research_with_no_page_read_says_so" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator() };
    try say(&e, 1, scope_sky);
    try say(&e, 2, "{\"wordings\":[]}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expect(has(out.report_md, "## Answer\nNo page was read."));
    try t.expect(!has(out.report_md, "No page read held a claim on this question."));
}

test "research_nothing_left_to_read_is_its_own_stop" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    // one result, and its page gives claims: then nothing is left to read
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four[0..1] }} };
    try say(&e, 1, scope_sky);
    try say(&e, 2, sky_claims);
    for (3..5) |n| try say(&e, @intCast(n), "{\"wordings\":[]}");
    try say(&e, 5, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expect(has(out.report_md, "Stopped: nothing was left to read."));
    try t.expect(!has(out.report_md, "new pages stopped adding claims"));
    try t.expect(has(out.summary, "Stopped: nothing was left to read."));
}

test "research_the_search_limit_ends_gathering_with_its_own_stop" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var f: Fake = .{ .a = ar.allocator(), .any_text = sky_text, .lists = &.{.{ .engine = "brave", .urls = four }} };
    try say(&e, 1, "{\"subs\":[{\"q\":\"Why is the sky blue?\",\"wordings\":[\"a\",\"b\",\"c\"]}]}");
    for (2..6) |n| try say(&e, @intCast(n), sky_claims);
    try say(&e, 6, write_sky);
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1, .searches = 2 }, brave_only);
    try t.expectEqual(Stopped.searches, out.stopped);
    // two searches, then none: what they found is read, and no gap step asks for more
    try t.expectEqual(@as(usize, 2), f.searched.items.len);
    try t.expect(!f.didSearch("brave|c|0"));
    try t.expectEqual(@as(usize, 4), f.fetched.items.len);
    try t.expectEqual(@as(u32, 6), e.server.modelRequests());
    try t.expect(has(out.report_md, "- Stopped: the search limit (2) was reached."));
    try t.expect(has(out.report_md, "- Searches: 2 of 2 (0 failed)."));
    try t.expect(has(out.report_md, "The search limit (2) was reached: no more searches were made."));
    try t.expect(has(out.summary, "Stopped: the search limit (2) was reached."));
}

test "research_budget_has_the_search_limit" {
    try t.expectEqual(@as(u32, 300), (Budget{}).searches);
    try t.expectEqual(@as(u32, 40), Budget.of(.{ .searches = 40 }).searches);
}

test "research_the_reports_date_is_the_owners_day" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    // 10:00 UTC on the 20th is 23:00 on the 19th at UTC-11
    var f: Fake = .{ .a = ar.allocator(), .utc_offset_min = -660 };
    try say(&e, 1, scope_sky);
    try say(&e, 2, "{\"wordings\":[]}");
    const out = try runWith(&e, &f, "Why is the sky blue?", .{ .parallel = 1 }, brave_only);
    try t.expect(has(out.report_md, "# Research: Why is the sky blue?\n\n2026-12-19\n"));
    try t.expect(has(try e.request(1), "Today is 2026-12-19."));
}
