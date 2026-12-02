//! Funding history of perp markets, and a second source of perp candles
//! with years of history (Binance's public futures API), for testing a
//! rule over more kinds of market than a young venue has seen. It only reads.
const std = @import("std");
const http = @import("http.zig");
const jv = @import("jv.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const fetch = @import("fetch.zig");
const Io = std.Io;
const Candle = config.Candle;
const Fund = config.Fund;
const Failure = fetch.Failure;

pub const binance_url = "https://fapi.binance.com";

/// One GET, waiting out "too many requests". Null with `failure` set when
/// there is no answer to read.
fn ask(hc: *http.Client, a: std.mem.Allocator, io: Io, path: []const u8, failure: *Failure) !?[]u8 {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        const ans = http.fetch(hc, a, .{ .method = .GET, .path = path, .accept = "application/json", .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 } }) catch |e| {
            if (e == error.OutOfMemory) return e;
            if (tries < 3) {
                io.sleep(.fromMilliseconds(2000), .awake) catch {};
                continue;
            }
            failure.why = try std.fmt.allocPrint(a, "the venue wasn't reached ({s})", .{@errorName(e)});
            return null;
        };
        if (ans.status == 200) return ans.body;
        if ((ans.status == 429 or ans.status == 418) and tries < 6) {
            io.sleep(.fromMilliseconds(25_000), .awake) catch {};
            continue;
        }
        failure.why = try std.fmt.allocPrint(a, "the venue answered {d}", .{ans.status});
        return null;
    }
}

fn text(v: ?jv.Value) ?f64 {
    return jv.num(v) orelse (std.fmt.parseFloat(f64, jv.str(v) orelse return null) catch null);
}

/// Binance klines: rows of [open time (ms), open, high, low, close, volume, ...].
pub fn parseBinanceKlines(a: std.mem.Allocator, body: []const u8) ![]Candle {
    const list = jv.arr(jv.parse(a, body) orelse return error.BadAnswer) orelse return error.BadAnswer;
    var out: std.ArrayList(Candle) = .empty;
    for (list) |row| {
        const cells = jv.arr(row) orelse continue;
        if (cells.len < 6) continue;
        const t = jv.int(cells[0]) orelse continue;
        const o = text(cells[1]) orelse continue;
        const h = text(cells[2]) orelse continue;
        const l = text(cells[3]) orelse continue;
        const c = text(cells[4]) orelse continue;
        const v = text(cells[5]) orelse continue;
        if (!(o > 0 and c > 0)) continue;
        try out.append(a, .{ .ts = @divFloor(t, 1000), .o = o, .h = h, .l = l, .c = c, .v = v });
    }
    return out.items;
}

/// Up to `pages` requests of 1,500 hours each, going back from `now`.
pub fn binanceCandles(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, symbol: []const u8, now: i64, pages: u32, failure: *Failure) ![]Candle {
    const target = http.Target.parse(binance_url) catch return error.BadUrl;
    var hc: http.Client = .init(gpa, io, target);
    hc.user_agent = "basket";
    defer hc.deinit();
    var all: std.ArrayList(Candle) = .empty;
    var end = now;
    var page: u32 = 0;
    while (page < pages) : (page += 1) {
        const path = try std.fmt.allocPrint(a, "/fapi/v1/klines?symbol={s}&interval=1h&limit=1500&endTime={d}000", .{ symbol, end });
        const body = (try ask(&hc, a, io, path, failure)) orelse break;
        const got = parseBinanceKlines(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            failure.why = "the venue's answer wasn't candles";
            break;
        };
        if (got.len == 0) break;
        try all.appendSlice(a, got);
        var oldest = got[0].ts;
        for (got) |c| oldest = @min(oldest, c.ts);
        end = oldest - 1;
        if (got.len < 1500) break;
        io.sleep(.fromMilliseconds(400), .awake) catch {};
    }
    if (all.items.len == 0) {
        if (failure.why.len == 0) failure.why = "the venue has no candles for this symbol";
        return error.NotFetched;
    }
    return store.sorted(all.items);
}

/// Binance funding: rows of {fundingTime (ms), fundingRate}.
pub fn parseBinanceFunding(a: std.mem.Allocator, body: []const u8) ![]Fund {
    const list = jv.arr(jv.parse(a, body) orelse return error.BadAnswer) orelse return error.BadAnswer;
    var out: std.ArrayList(Fund) = .empty;
    for (list) |row| {
        const t = jv.int(jv.get(row, "fundingTime")) orelse continue;
        const r = text(jv.get(row, "fundingRate")) orelse continue;
        try out.append(a, .{ .ts = @divFloor(t, 1000), .rate = r });
    }
    return out.items;
}

pub fn binanceFunding(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, symbol: []const u8, now: i64, pages: u32, failure: *Failure) ![]Fund {
    const target = http.Target.parse(binance_url) catch return error.BadUrl;
    var hc: http.Client = .init(gpa, io, target);
    hc.user_agent = "basket";
    defer hc.deinit();
    var all: std.ArrayList(Fund) = .empty;
    var end = now;
    var page: u32 = 0;
    while (page < pages) : (page += 1) {
        const path = try std.fmt.allocPrint(a, "/fapi/v1/fundingRate?symbol={s}&limit=1000&endTime={d}000", .{ symbol, end });
        const body = (try ask(&hc, a, io, path, failure)) orelse break;
        const got = parseBinanceFunding(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            failure.why = "the venue's answer wasn't funding";
            break;
        };
        if (got.len == 0) break;
        try all.appendSlice(a, got);
        var oldest = got[0].ts;
        for (got) |f| oldest = @min(oldest, f.ts);
        end = oldest - 1;
        // A page can be shorter than asked for; only an empty one is the end.
        io.sleep(.fromMilliseconds(700), .awake) catch {};
    }
    if (all.items.len == 0) {
        if (failure.why.len == 0) failure.why = "the venue has no funding for this symbol";
        return error.NotFetched;
    }
    return store.sortedFunding(all.items);
}

pub const FundingPage = struct { list: []Fund, next: []const u8 };

/// Pacifica funding: `data`, rows of {funding_rate, created_at (ms)}, and
/// `next_cursor` while `has_more`.
pub fn parsePacificaFunding(a: std.mem.Allocator, body: []const u8) !FundingPage {
    const root = jv.parse(a, body) orelse return error.BadAnswer;
    const list = jv.arr(jv.get(root, "data")) orelse return error.BadAnswer;
    var out: std.ArrayList(Fund) = .empty;
    for (list) |row| {
        const t = jv.int(jv.get(row, "created_at")) orelse continue;
        const r = text(jv.get(row, "funding_rate")) orelse continue;
        try out.append(a, .{ .ts = @divFloor(t, 1000), .rate = r });
    }
    const more = jv.boolean(jv.get(root, "has_more")) orelse false;
    const next = if (more) jv.str(jv.get(root, "next_cursor")) orelse "" else "";
    for (next) |ch| if (!std.ascii.isAlphanumeric(ch)) return .{ .list = out.items, .next = "" };
    return .{ .list = out.items, .next = next };
}

pub fn pacificaFunding(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, symbol: []const u8, pages: u32, failure: *Failure) ![]Fund {
    const target = http.Target.parse(fetch.perp_url) catch return error.BadUrl;
    var hc: http.Client = .init(gpa, io, target);
    hc.user_agent = "basket";
    defer hc.deinit();
    var all: std.ArrayList(Fund) = .empty;
    var cursor: []const u8 = "";
    var page: u32 = 0;
    while (page < pages) : (page += 1) {
        const path = if (cursor.len > 0)
            try std.fmt.allocPrint(a, "/api/v1/funding_rate/history?symbol={s}&limit=4000&cursor={s}", .{ symbol, cursor })
        else
            try std.fmt.allocPrint(a, "/api/v1/funding_rate/history?symbol={s}&limit=4000", .{symbol});
        const body = (try ask(&hc, a, io, path, failure)) orelse break;
        const got = parsePacificaFunding(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            failure.why = "the venue's answer wasn't funding";
            break;
        };
        try all.appendSlice(a, got.list);
        if (got.next.len == 0) break;
        cursor = got.next;
        io.sleep(.fromMilliseconds(5000), .awake) catch {};
    }
    if (all.items.len == 0) {
        if (failure.why.len == 0) failure.why = "the venue has no funding for this symbol";
        return error.NotFetched;
    }
    return store.sortedFunding(all.items);
}

const testing = std.testing;

test "binance_candles_and_funding_are_read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try parseBinanceKlines(a,
        \\[[1796202000000,"60064.60","60064.70","59624.00","59686.50","6640.724",1796205599999,"397284068.7",174147,"2893.9","173162200.3","0"],[1796205600000,"x","1","1","1","1"],[1]]
    );
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqual(@as(i64, 1796202000), cs[0].ts);
    try testing.expectEqual(@as(f64, 59624), cs[0].l);
    const fs = try parseBinanceFunding(a,
        \\[{"symbol":"BTCUSDT","fundingTime":1796169600000,"fundingRate":"0.00002097","markPrice":"59673.0"},{"symbol":"BTCUSDT","fundingRate":"1"}]
    );
    try testing.expectEqual(@as(usize, 1), fs.len);
    try testing.expectEqual(@as(f64, 0.00002097), fs[0].rate);
    try testing.expectError(error.BadAnswer, parseBinanceKlines(a, "{\"code\":-1121,\"msg\":\"Invalid symbol.\"}"));
}

test "pacifica_funding_is_read_with_its_cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try parsePacificaFunding(a,
        \\{"success":true,"data":[{"oracle_price":"59708.28","funding_rate":"0.00000832","next_funding_rate":"0.0000105","created_at":1796205602161},{"funding_rate":"-0.00003368","created_at":1796202002161}],"next_cursor":"1111i3nPH","has_more":true}
    );
    try testing.expectEqual(@as(usize, 2), page.list.len);
    try testing.expectEqual(@as(i64, 1796205602), page.list[0].ts);
    try testing.expectEqual(@as(f64, -0.00003368), page.list[1].rate);
    try testing.expectEqualStrings("1111i3nPH", page.next);
    const last = try parsePacificaFunding(a, "{\"success\":true,\"data\":[],\"next_cursor\":\"x\",\"has_more\":false}");
    try testing.expectEqualStrings("", last.next);
}
