//! spendmcp's record: one JSON line per event, only ever added to, in
//! `record.jsonl` in the state folder. A request's status is read from its
//! last line. No event has a field for a cookie's value or a card's
//! number: a checkout line holds how many cookies were handed over.
//!
//!   {"at":1797000000,"event":"request","id":"r1a2b3c4d","payee":"Shop","domain":"shop.example","amount":"42.00","currency":"EUR","reason":"...","outside":[]}
//!   {"at":1797000060,"event":"checkout","id":"r1a2b3c4d","card":"shop","url":"https://shop.example/checkout","pid":4242,"cookies":3}
//!   {"at":1797000400,"event":"outcome","id":"r1a2b3c4d","outcome":"paid"}
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");

pub const Kind = enum { request, checkout, outcome };

/// One event. Strings that are empty, lists that are empty (but a
/// request's `outside`) and numbers that are null are left out.
pub const Event = struct {
    at: i64,
    event: Kind,
    id: []const u8,
    // a request
    payee: []const u8 = "",
    domain: []const u8 = "",
    /// In the currency's decimals: "42.00".
    amount: []const u8 = "",
    currency: []const u8 = "",
    reason: []const u8 = "",
    items: []const []const u8 = &.{},
    reference: []const u8 = "",
    outside: []const []const u8 = &.{},
    // a checkout
    card: []const u8 = "",
    url: []const u8 = "",
    /// The spendmcp process that waits for keygate's answer.
    pid: ?u32 = null,
    /// How many cookies were handed over to keygate (never their values).
    cookies: ?u32 = null,
    // an outcome: paid, closed or refused
    outcome: []const u8 = "",
    why: []const u8 = "",
};

fn orNull(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

fn listOrNull(l: []const []const u8) ?[]const []const u8 {
    return if (l.len > 0) l else null;
}

/// The event as one line, with its newline.
pub fn line(a: Allocator, e: Event) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .at = e.at,
        .event = e.event,
        .id = e.id,
        .payee = orNull(e.payee),
        .domain = orNull(e.domain),
        .amount = orNull(e.amount),
        .currency = orNull(e.currency),
        .reason = orNull(e.reason),
        .items = listOrNull(e.items),
        .reference = orNull(e.reference),
        // a request's and a checkout's list is always written (empty: within the rules)
        .outside = if (e.event == .request or e.event == .checkout) e.outside else listOrNull(e.outside),
        .card = orNull(e.card),
        .url = orNull(e.url),
        .pid = e.pid,
        .cookies = e.cookies,
        .outcome = orNull(e.outcome),
        .why = orNull(e.why),
    }, .{ .emit_null_optional_fields = false });
    return std.mem.concat(a, u8, &.{ body, "\n" });
}

pub const Status = enum {
    waiting,
    open,
    paid,
    closed,
    refused,
    /// A checkout line with no outcome, and nobody waiting for keygate.
    unknown,

    pub fn word(s: Status) []const u8 {
        return switch (s) {
            .unknown => "unknown (see keygate's log)",
            else => @tagName(s),
        };
    }
};

/// A request as the record has it now.
pub const Request = struct {
    id: []const u8,
    at: i64,
    payee: []const u8,
    domain: []const u8,
    amount: []const u8,
    currency: []const u8,
    reason: []const u8,
    outside: []const []const u8,
    /// The last event for it.
    last: Kind = .request,
    /// Each checkout opened for it: when, and whether keygate refused it
    /// (no window).
    checkouts: std.ArrayList(Checkout) = .empty,
    /// Its last checkout's.
    checkout_at: ?i64 = null,
    card: []const u8 = "",
    pid: ?u32 = null,
    /// paid, closed, refused; "" before an outcome.
    outcome: []const u8 = "",
    why: []const u8 = "",
};

pub const Checkout = struct { at: i64, refused: bool = false };

pub const Diag = struct { line: usize = 0 };

/// The requests in the record, in the order they were made. A line that
/// can't be read (not JSON, no time, event or id, an event this spendmcp
/// doesn't know) is skipped: a crash can cut the last line short, and the
/// next line added after it stands alone. A request's own line that can't
/// be read, an event for a request the record doesn't have, and a request
/// twice stop the reading with the line's number: an amount counted
/// toward a budget is never guessed at.
///
/// Each line is parsed in a scratch arena of its own, reset after it;
/// only what a request keeps is copied into `a` (a long record would
/// otherwise hold every line's parsed tree at once).
pub fn parse(a: Allocator, text: []const u8, diag: *Diag) ![]Request {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var out: std.ArrayList(Request) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        errdefer diag.line = n;
        _ = scratch.reset(.retain_capacity);
        const h = head(scratch.allocator(), l) orelse {
            if (std.mem.indexOf(u8, l, "\"event\":\"request\"") != null) return error.BadRecord;
            continue;
        };
        const v = h.v;
        const at = h.at;
        const kind = h.kind;
        const s = struct {
            fn f(al: Allocator, x: jv.Value, k: []const u8) ![]const u8 {
                const got = jv.str(jv.get(x, k)) orelse return "";
                return if (got.len == 0) "" else al.dupe(u8, got);
            }
        }.f;
        switch (kind) {
            .request => {
                if (index.contains(h.id)) return error.BadRecord;
                const id = try a.dupe(u8, h.id);
                var outside: std.ArrayList([]const u8) = .empty;
                for (jv.arr(jv.get(v, "outside")) orelse &.{}) |o| if (jv.str(o)) |x| try outside.append(a, try a.dupe(u8, x));
                try index.put(a, id, out.items.len);
                try out.append(a, .{
                    .id = id,
                    .at = at,
                    .payee = try s(a, v, "payee"),
                    .domain = try s(a, v, "domain"),
                    .amount = try s(a, v, "amount"),
                    .currency = try s(a, v, "currency"),
                    .reason = try s(a, v, "reason"),
                    .outside = outside.items,
                });
            },
            .checkout, .outcome => {
                const r = &out.items[index.get(h.id) orelse return error.BadRecord];
                r.last = kind;
                if (kind == .checkout) {
                    r.checkout_at = at;
                    r.card = try s(a, v, "card");
                    r.pid = if (jv.int(jv.get(v, "pid"))) |p| std.math.cast(u32, p) else null;
                    r.outcome = "";
                    r.why = "";
                    // the rules it was outside when its window opened
                    if (jv.arr(jv.get(v, "outside"))) |list| {
                        var outside: std.ArrayList([]const u8) = .empty;
                        for (list) |o| if (jv.str(o)) |x| try outside.append(a, try a.dupe(u8, x));
                        r.outside = outside.items;
                    }
                    try r.checkouts.append(a, .{ .at = at });
                } else {
                    r.outcome = try s(a, v, "outcome");
                    r.why = try s(a, v, "why");
                    // before 2026-12-19 keygate's silence was written as
                    // refused: what came of that window is not known
                    if (std.mem.eql(u8, r.outcome, "refused") and oldUnknown(r.why))
                        r.outcome = "unknown";
                    if (std.mem.eql(u8, r.outcome, "refused") and r.checkouts.items.len > 0)
                        r.checkouts.items[r.checkouts.items.len - 1].refused = true;
                }
            },
        }
    }
    return out.items;
}

/// A line's JSON, time, event and id; null when it has not all of them.
fn head(a: Allocator, l: []const u8) ?struct { v: jv.Value, at: i64, kind: Kind, id: []const u8 } {
    const v = jv.parse(a, l) orelse return null;
    return .{
        .v = v,
        .at = jv.int(jv.get(v, "at")) orelse return null,
        .kind = std.meta.stringToEnum(Kind, jv.str(jv.get(v, "event")) orelse "") orelse return null,
        .id = jv.str(jv.get(v, "id")) orelse return null,
    };
}

pub fn find(reqs: []Request, id: []const u8) ?*Request {
    for (reqs) |*r| if (std.mem.eql(u8, r.id, id)) return r;
    return null;
}

/// The status of `r`; `waiting_for` says whether a spendmcp process is
/// still waiting for keygate's answer to its checkout.
pub fn status(r: *const Request, ctx: anytype, comptime waiting_for: fn (@TypeOf(ctx), *const Request) bool) Status {
    return switch (r.last) {
        .request => .waiting,
        .checkout => if (waiting_for(ctx, r)) .open else .unknown,
        .outcome => std.meta.stringToEnum(Status, r.outcome) orelse .unknown,
    };
}

fn month(at: i64) struct { u16, u4 } {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, at)) };
    const yd = es.getEpochDay().calculateYearDay();
    return .{ yd.year, yd.calculateMonthDay().month.numeric() };
}

/// The amounts, in minor units of `currency`, of the checkouts opened in
/// the calendar month (UTC) of `now_s`, whatever came of them; those
/// keygate refused opened no window and are not counted. The request
/// `except` (its id; "" for none) is left out: its own amount is added by
/// the caller once, however many windows it opened.
pub fn spentThisMonth(reqs: []const Request, currency: []const u8, now_s: i64, except: []const u8) u64 {
    const rules = @import("rules.zig");
    if (currency.len != 3) return 0;
    const now_m = month(now_s);
    var total: u64 = 0;
    for (reqs) |r| {
        if (!std.mem.eql(u8, r.currency, currency)) continue;
        if (std.mem.eql(u8, r.id, except)) continue;
        const minor = rules.parseAmount(r.amount, currency[0..3].*) orelse continue;
        for (r.checkouts.items) |c| {
            if (c.refused) continue;
            const m = month(c.at);
            if (m[0] == now_m[0] and m[1] == now_m[1]) total = std.math.add(u64, total, minor) catch std.math.maxInt(u64);
        }
    }
    return total;
}

/// The record at `path`; none when the file isn't there yet.
/// Read under a shared lock, so that a line being added (under the
/// exclusive one) is read whole or not at all; on Windows a file under
/// another handle's exclusive lock can't be read at all.
pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) ![]Request {
    const f = Io.Dir.cwd().openFile(io, path, .{ .lock = .shared }) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    defer f.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var r = f.reader(io, &buf);
    // the file's text only while it is parsed: what a request keeps is
    // copied into `a`
    const text = r.interface.allocRemaining(std.heap.page_allocator, .limited(256 << 20)) catch |e| switch (e) {
        error.ReadFailed => return r.err orelse error.ReadFailed,
        else => |x| return x,
    };
    defer std.heap.page_allocator.free(text);
    return parse(a, text, diag);
}

/// Adds `lines` (each ending in a newline) at the end of the file, made
/// readable by its owner only, under an exclusive lock, and waits until
/// they are on disk.
pub fn append(io: Io, path: []const u8, lines: []const u8) !void {
    if (lines.len == 0) return;
    if (lines[lines.len - 1] != '\n') return error.NotALine;
    const f = try Io.Dir.cwd().createFile(io, path, .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer f.close(io);
    var end = try f.length(io);
    // a line cut short (a crash while writing) is left to stand alone
    if (end > 0) {
        var last: [1]u8 = undefined;
        if (try f.readPositionalAll(io, &last, end - 1) == 1 and last[0] != '\n') {
            try f.writePositionalAll(io, "\n", end);
            end += 1;
        }
    }
    try f.writePositionalAll(io, lines, end);
    try f.sync(io);
}

// ---- tests ----

const t = std.testing;

fn noOne(_: void, _: *const Request) bool {
    return false;
}

fn everyone(_: void, _: *const Request) bool {
    return true;
}

test "lines_and_statuses_read_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try line(a, .{ .at = 5, .event = .outcome, .id = "r00000001", .outcome = "paid" });
    try t.expectEqualStrings("{\"at\":5,\"event\":\"outcome\",\"id\":\"r00000001\",\"outcome\":\"paid\"}\n", l);
    // a request keeps its (empty) outside list
    const rq = try line(a, .{ .at = 1, .event = .request, .id = "r00000001", .payee = "Shop", .domain = "shop.example", .amount = "42.00", .currency = "EUR", .reason = "socks" });
    try t.expectEqualStrings("{\"at\":1,\"event\":\"request\",\"id\":\"r00000001\",\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"socks\",\"outside\":[]}\n", rq);

    var text: std.ArrayList(u8) = .empty;
    for ([_]Event{
        .{ .at = 1, .event = .request, .id = "r00000001", .payee = "Shop", .domain = "shop.example", .amount = "42.00", .currency = "EUR", .reason = "socks", .items = &.{"socks"}, .outside = &.{"over your monthly budget"} },
        .{ .at = 2, .event = .request, .id = "r00000002", .payee = "B", .domain = "b.example", .amount = "5.00", .currency = "USD", .reason = "a book", .reference = "order 7" },
        .{ .at = 3, .event = .checkout, .id = "r00000001", .card = "shop", .url = "https://shop.example/c", .pid = 77, .cookies = 2, .outside = &.{"over your monthly budget"} },
        .{ .at = 4, .event = .request, .id = "r00000003", .payee = "C", .domain = "c.example", .amount = "1.00", .currency = "EUR", .reason = "x" },
        .{ .at = 5, .event = .checkout, .id = "r00000003", .card = "shop", .url = "https://c.example/", .pid = 77 },
        .{ .at = 6, .event = .outcome, .id = "r00000003", .outcome = "refused", .why = "over the card's limit" },
    }) |e| try text.appendSlice(a, try line(a, e));
    var d: Diag = .{};
    const reqs = try parse(a, text.items, &d);
    try t.expectEqual(3, reqs.len);
    const r1 = find(reqs, "r00000001").?;
    try t.expectEqualStrings("Shop", r1.payee);
    try t.expectEqualStrings("42.00", r1.amount);
    try t.expectEqualStrings("over your monthly budget", r1.outside[0]);
    try t.expectEqual(Kind.checkout, r1.last);
    try t.expectEqualStrings("shop", r1.card);
    try t.expectEqual(77, r1.pid.?);
    // a checkout with no outcome: open while someone waits for keygate, else unknown
    try t.expectEqual(Status.open, status(r1, {}, everyone));
    try t.expectEqual(Status.unknown, status(r1, {}, noOne));
    try t.expectEqualStrings("unknown (see keygate's log)", Status.unknown.word());
    try t.expectEqual(Status.waiting, status(find(reqs, "r00000002").?, {}, noOne));
    const r3 = find(reqs, "r00000003").?;
    try t.expectEqual(Status.refused, status(r3, {}, everyone));
    try t.expectEqualStrings("over the card's limit", r3.why);
    try t.expectEqual(null, find(reqs, "r00000009"));

    // an outcome comes in
    try text.appendSlice(a, try line(a, .{ .at = 9, .event = .outcome, .id = "r00000001", .outcome = "paid" }));
    const again = try parse(a, text.items, &d);
    try t.expectEqual(Status.paid, status(find(again, "r00000001").?, {}, noOne));
}

test "the_months_checkouts_count_toward_the_monthly_budget" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dec1: i64 = 1_796_083_200; // 2026-12-01 00:00 UTC
    var text: std.ArrayList(u8) = .empty;
    for ([_]Event{
        // November: not counted
        .{ .at = dec1 - 10, .event = .request, .id = "r0000000a", .payee = "A", .domain = "a.example", .amount = "10.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 - 5, .event = .checkout, .id = "r0000000a", .pid = 1 },
        // December, opened: counted whatever came of it
        .{ .at = dec1 + 1, .event = .request, .id = "r0000000b", .payee = "B", .domain = "b.example", .amount = "20.50", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 2, .event = .checkout, .id = "r0000000b", .pid = 1 },
        .{ .at = dec1 + 3, .event = .outcome, .id = "r0000000b", .outcome = "closed" },
        // keygate refused it: no window, not counted
        .{ .at = dec1 + 4, .event = .request, .id = "r0000000c", .payee = "C", .domain = "c.example", .amount = "30.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 5, .event = .checkout, .id = "r0000000c", .pid = 1 },
        .{ .at = dec1 + 6, .event = .outcome, .id = "r0000000c", .outcome = "refused", .why = "no" },
        // never checked out: not counted
        .{ .at = dec1 + 7, .event = .request, .id = "r0000000d", .payee = "D", .domain = "d.example", .amount = "40.00", .currency = "EUR", .reason = "x" },
        // another currency
        .{ .at = dec1 + 8, .event = .request, .id = "r0000000e", .payee = "E", .domain = "e.example", .amount = "1.00", .currency = "USD", .reason = "x" },
        .{ .at = dec1 + 9, .event = .checkout, .id = "r0000000e", .pid = 1 },
    }) |e| try text.appendSlice(a, try line(a, e));
    var d: Diag = .{};
    const reqs = try parse(a, text.items, &d);
    try t.expectEqual(2050, spentThisMonth(reqs, "EUR", dec1 + 100, ""));
    try t.expectEqual(100, spentThisMonth(reqs, "USD", dec1 + 100, ""));
    try t.expectEqual(1000, spentThisMonth(reqs, "EUR", dec1 - 1, ""));
    // a request's own windows left out
    try t.expectEqual(0, spentThisMonth(reqs, "EUR", dec1 + 100, "r0000000b"));
}

/// Whether `why` is one of the ends written as refused before 2026-12-19
/// while keygate had been asked, so a window may have been open: keygate
/// gave no answer, answered ok without an outcome, its end couldn't be
/// read, or spendmcp ran out of memory while waiting for it. ("spendmcp
/// ran out of memory" alone came before keygate was asked: refused.)
fn oldUnknown(why: []const u8) bool {
    return std.mem.startsWith(u8, why, "keygate gave no answer") or
        std.mem.eql(u8, why, "keygate's answer named no outcome") or
        std.mem.startsWith(u8, why, "keygate's end couldn't be read") or
        std.mem.eql(u8, why, "spendmcp ran out of memory while waiting for keygate");
}

test "audit_an_old_refused_for_keygates_silence_reads_as_unknown_and_counts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dec1: i64 = 1_796_083_200; // 2026-12-01 00:00 UTC
    var text: std.ArrayList(u8) = .empty;
    // written before 2026-12-19, when keygate's silence was recorded as refused
    for ([_]Event{
        .{ .at = dec1 + 1, .event = .request, .id = "r0000000a", .payee = "A", .domain = "a.example", .amount = "10.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 2, .event = .checkout, .id = "r0000000a", .pid = 1 },
        .{ .at = dec1 + 3, .event = .outcome, .id = "r0000000a", .outcome = "refused", .why = "keygate gave no answer (exit 3)" },
        .{ .at = dec1 + 4, .event = .request, .id = "r0000000b", .payee = "B", .domain = "b.example", .amount = "20.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 5, .event = .checkout, .id = "r0000000b", .pid = 1 },
        .{ .at = dec1 + 6, .event = .outcome, .id = "r0000000b", .outcome = "refused", .why = "keygate gave no answer (no exit code)" },
        // keygate's own refusal stays refused, and not counted
        .{ .at = dec1 + 7, .event = .request, .id = "r0000000c", .payee = "C", .domain = "c.example", .amount = "30.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 8, .event = .checkout, .id = "r0000000c", .pid = 1 },
        .{ .at = dec1 + 9, .event = .outcome, .id = "r0000000c", .outcome = "refused", .why = "over the card's limit" },
        // the other ends that were written as refused while a window may
        // have been open: keygate answered ok without an outcome, its end
        // couldn't be read, spendmcp ran out of memory while waiting
        .{ .at = dec1 + 10, .event = .request, .id = "r0000000d", .payee = "D", .domain = "d.example", .amount = "1.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 11, .event = .checkout, .id = "r0000000d", .pid = 1 },
        .{ .at = dec1 + 12, .event = .outcome, .id = "r0000000d", .outcome = "refused", .why = "keygate's answer named no outcome" },
        .{ .at = dec1 + 13, .event = .request, .id = "r0000000e", .payee = "E", .domain = "e.example", .amount = "2.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 14, .event = .checkout, .id = "r0000000e", .pid = 1 },
        .{ .at = dec1 + 15, .event = .outcome, .id = "r0000000e", .outcome = "refused", .why = "keygate's end couldn't be read (Unexpected)" },
        .{ .at = dec1 + 16, .event = .request, .id = "r0000000f", .payee = "F", .domain = "f.example", .amount = "4.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 17, .event = .checkout, .id = "r0000000f", .pid = 1 },
        .{ .at = dec1 + 18, .event = .outcome, .id = "r0000000f", .outcome = "refused", .why = "spendmcp ran out of memory while waiting for keygate" },
        // ran out of memory before keygate was asked: no window, refused
        .{ .at = dec1 + 19, .event = .request, .id = "r00000010", .payee = "G", .domain = "g.example", .amount = "8.00", .currency = "EUR", .reason = "x" },
        .{ .at = dec1 + 20, .event = .checkout, .id = "r00000010", .pid = 1 },
        .{ .at = dec1 + 21, .event = .outcome, .id = "r00000010", .outcome = "refused", .why = "spendmcp ran out of memory" },
    }) |e| try text.appendSlice(a, try line(a, e));
    var d: Diag = .{};
    const reqs = try parse(a, text.items, &d);
    try t.expectEqual(Status.unknown, status(find(reqs, "r0000000a").?, {}, noOne));
    try t.expectEqual(Status.unknown, status(find(reqs, "r0000000b").?, {}, noOne));
    try t.expectEqualStrings("keygate gave no answer (exit 3)", find(reqs, "r0000000a").?.why);
    try t.expectEqual(Status.refused, status(find(reqs, "r0000000c").?, {}, noOne));
    try t.expectEqual(Status.unknown, status(find(reqs, "r0000000d").?, {}, noOne));
    try t.expectEqual(Status.unknown, status(find(reqs, "r0000000e").?, {}, noOne));
    try t.expectEqual(Status.unknown, status(find(reqs, "r0000000f").?, {}, noOne));
    try t.expectEqual(Status.refused, status(find(reqs, "r00000010").?, {}, noOne));
    try t.expectEqual(3700, spentThisMonth(reqs, "EUR", dec1 + 100, ""));
}

test "a_line_that_isnt_spendmcps_stops_the_reading" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "{\"at\":1,\"event\":\"request\",\"id\":\"r00000001\",\"payee\":\"S\",\"domain\":\"s.example\",\"amount\":\"1.00\",\"currency\":\"EUR\",\"reason\":\"x\",\"outside\":[]}\n";
    var d: Diag = .{};
    for ([_][]const u8{
        // a request's line that can't be read: its amount could count
        first ++ "{\"at\":2,\"event\":\"request\",\"id\":\"r000\n",
        first ++ "{\"event\":\"request\",\"id\":\"r00000002\"}\n",
        // an event for a request the record doesn't have
        first ++ "{\"at\":2,\"event\":\"outcome\",\"id\":\"r00000002\",\"outcome\":\"paid\"}\n",
        // a request twice
        first ++ first,
    }) |bad| {
        d = .{};
        try t.expectError(error.BadRecord, parse(a, bad, &d));
        try t.expectEqual(2, d.line);
    }
    try t.expectEqual(0, (try parse(a, "", &d)).len);
}

test "a_line_that_cant_be_read_and_isnt_a_requests_is_skipped" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "{\"at\":1,\"event\":\"request\",\"id\":\"r00000001\",\"payee\":\"S\",\"domain\":\"s.example\",\"amount\":\"1.00\",\"currency\":\"EUR\",\"reason\":\"x\",\"outside\":[]}\n";
    var d: Diag = .{};
    for ([_][]const u8{
        first ++ "not json\n",
        first ++ "{\"at\":2,\"event\":\"teleported\",\"id\":\"r00000001\"}\n",
        first ++ "{\"event\":\"outcome\",\"id\":\"r00000001\",\"outcome\":\"paid\"}\n",
    }) |odd| {
        const reqs = try parse(a, odd, &d);
        try t.expectEqual(1, reqs.len);
        try t.expectEqual(Status.waiting, status(&reqs[0], {}, noOne));
    }
    // a crash cut the last line short; the next line written after it
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "record.jsonl" });
    try append(t.io, path, first);
    try append(t.io, path, "{\"at\":2,\"event\":\"checkout\",\"id\":\"r00000001\",\"card\":\"shop\",\"pid\":1}\n");
    {
        const f = try tmp.dir.openFile(t.io, "record.jsonl", .{ .mode = .read_write });
        defer f.close(t.io);
        const end = try f.length(t.io);
        try f.writePositionalAll(t.io, "{\"at\":3,\"event\":\"outco", end);
    }
    const before = try load(a, t.io, path, &d);
    try t.expectEqual(Kind.checkout, before[0].last);
    try append(t.io, path, try line(a, .{ .at = 4, .event = .outcome, .id = "r00000001", .outcome = "closed" }));
    const after = try load(a, t.io, path, &d);
    try t.expectEqual(1, after.len);
    try t.expectEqual(Status.closed, status(&after[0], {}, noOne));
}

test "lines_are_added_to_the_file_only_the_owner_reads" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "record.jsonl" });
    var d: Diag = .{};
    try t.expectEqual(0, (try load(a, t.io, path, &d)).len);
    try append(t.io, path, try line(a, .{ .at = 1, .event = .request, .id = "r00000001", .payee = "S", .domain = "s.example", .amount = "1.00", .currency = "EUR", .reason = "x" }));
    try append(t.io, path, try line(a, .{ .at = 2, .event = .checkout, .id = "r00000001", .pid = 1 }));
    try t.expectEqual(Kind.checkout, (try load(a, t.io, path, &d))[0].last);
    try t.expectError(error.NotALine, append(t.io, path, "{\"at\":3}"));
    if (@import("builtin").os.tag != .windows) {
        const st = try tmp.dir.statFile(t.io, "record.jsonl", .{});
        try t.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
}

test "no_event_has_a_place_for_a_cookie_or_a_card" {
    for (std.meta.fieldNames(Event)) |name| {
        for ([_][]const u8{ "value", "number", "pan", "cvc", "csc", "expiry", "secret" }) |bad|
            try t.expect(std.mem.indexOf(u8, name, bad) == null);
    }
}
