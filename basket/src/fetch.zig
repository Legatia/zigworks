//! Hourly candles of a pool, from CoinGecko's onchain API. Without a key
//! it reads the public one (GeckoTerminal's, slow and limited); with
//! COINGECKO_KEY, the paid one. It only reads.
const std = @import("std");
const http = @import("http.zig");
const jv = @import("jv.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const Io = std.Io;
const Candle = config.Candle;

pub const Source = struct {
    url: []const u8,
    prefix: []const u8,
    key: []const u8,
    /// The pause between two requests.
    pause_ms: i64,
};

pub fn source(key: []const u8) Source {
    if (key.len > 0) return .{ .url = "https://pro-api.coingecko.com", .prefix = "/api/v3/onchain", .key = key, .pause_ms = 300 };
    return .{ .url = "https://api.geckoterminal.com", .prefix = "/api/v2", .key = "", .pause_ms = 2500 };
}

/// One answer's candles: `data.attributes.ohlcv_list`, rows of
/// [time, open, high, low, close, volume]. A row that isn't one is left out.
pub fn parsePage(a: std.mem.Allocator, body: []const u8) ![]Candle {
    const root = jv.parse(a, body) orelse return error.BadAnswer;
    const list = jv.arr(jv.at(root, &.{ "data", "attributes", "ohlcv_list" })) orelse return error.BadAnswer;
    var out: std.ArrayList(Candle) = .empty;
    for (list) |row| {
        const cells = jv.arr(row) orelse continue;
        if (cells.len < 6) continue;
        var v: [6]f64 = undefined;
        var ok = true;
        for (0..6) |k| v[k] = jv.num(cells[k]) orelse {
            ok = false;
            break;
        };
        if (!ok or !(v[1] > 0 and v[4] > 0)) continue;
        try out.append(a, .{ .ts = @intFromFloat(v[0]), .o = v[1], .h = v[2], .l = v[3], .c = v[4], .v = v[5] });
    }
    return out.items;
}

pub const Failure = struct { why: []const u8 = "" };

/// Up to `pages` pages of 1,000 candles, newest first, going back. What
/// came before a failure is still returned when a page was read.
pub fn pool(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, src: Source, network: []const u8, address: []const u8, pages: u32, failure: *Failure) ![]Candle {
    const target = http.Target.parse(src.url) catch return error.BadUrl;
    var hc: http.Client = .init(gpa, io, target);
    hc.user_agent = "basket";
    defer hc.deinit();
    var all: std.ArrayList(Candle) = .empty;
    var before: i64 = 0;
    var page: u32 = 0;
    while (page < pages) : (page += 1) {
        const path = if (before > 0)
            try std.fmt.allocPrint(a, "{s}/networks/{s}/pools/{s}/ohlcv/hour?aggregate=1&limit=1000&currency=usd&before_timestamp={d}", .{ src.prefix, network, address, before })
        else
            try std.fmt.allocPrint(a, "{s}/networks/{s}/pools/{s}/ohlcv/hour?aggregate=1&limit=1000&currency=usd", .{ src.prefix, network, address });
        var tries: u32 = 0;
        const maybe: ?[]u8 = while (true) : (tries += 1) {
            const headers: []const std.http.Header = if (src.key.len > 0) &.{.{ .name = "x-cg-pro-api-key", .value = src.key }} else &.{};
            const ans = http.fetch(&hc, a, .{ .method = .GET, .path = path, .accept = "application/json", .headers = headers, .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 } }) catch |e| {
                if (e == error.OutOfMemory) return e;
                if (tries < 3) {
                    io.sleep(.fromMilliseconds(2000), .awake) catch {};
                    continue;
                }
                failure.why = try std.fmt.allocPrint(a, "the price service wasn't reached ({s})", .{@errorName(e)});
                break null;
            };
            if (ans.status == 200) break ans.body;
            if (ans.status == 429 and tries < 6) {
                io.sleep(.fromMilliseconds(20_000), .awake) catch {};
                continue;
            }
            failure.why = try std.fmt.allocPrint(a, "the price service answered {d}", .{ans.status});
            break null;
        };
        const body = maybe orelse break;
        const got = parsePage(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            failure.why = "the price service's answer wasn't candles";
            break;
        };
        if (got.len == 0) break;
        try all.appendSlice(a, got);
        var oldest = got[0].ts;
        for (got) |c| oldest = @min(oldest, c.ts);
        before = oldest;
        if (got.len < 1000) break;
        io.sleep(.fromMilliseconds(src.pause_ms), .awake) catch {};
    }
    if (all.items.len == 0 and failure.why.len > 0) return error.NotFetched;
    return store.sorted(all.items);
}

/// A perp market's hourly candles from Pacifica's public API:
/// `data`, rows of {t (ms), o, h, l, c, v}, the prices as text.
pub fn parseKlines(a: std.mem.Allocator, body: []const u8) ![]Candle {
    const root = jv.parse(a, body) orelse return error.BadAnswer;
    const list = jv.arr(jv.get(root, "data")) orelse return error.BadAnswer;
    var out: std.ArrayList(Candle) = .empty;
    for (list) |row| {
        const t = jv.int(jv.get(row, "t")) orelse continue;
        var v: [5]f64 = undefined;
        var ok = true;
        for ([_][]const u8{ "o", "h", "l", "c", "v" }, 0..) |key, k| {
            const cell = jv.get(row, key);
            v[k] = jv.num(cell) orelse (std.fmt.parseFloat(f64, jv.str(cell) orelse "") catch {
                ok = false;
                break;
            });
        }
        if (!ok or !(v[0] > 0 and v[3] > 0)) continue;
        try out.append(a, .{ .ts = @divFloor(t, 1000), .o = v[0], .h = v[1], .l = v[2], .c = v[3], .v = v[4] });
    }
    return out.items;
}

pub const perp_url = "https://api.pacifica.fi";
/// Hours asked for in one request (the service allows 4,000).
const perp_span: i64 = 3900;

/// Up to `pages` requests of 3,900 hours each, going back from `now`.
pub fn perp(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, symbol: []const u8, now: i64, pages: u32, failure: *Failure) ![]Candle {
    const target = http.Target.parse(perp_url) catch return error.BadUrl;
    var hc: http.Client = .init(gpa, io, target);
    hc.user_agent = "basket";
    defer hc.deinit();
    var all: std.ArrayList(Candle) = .empty;
    var end = now;
    var page: u32 = 0;
    while (page < pages) : (page += 1) {
        const start = end - perp_span * 3600;
        const path = try std.fmt.allocPrint(a, "/api/v1/kline?symbol={s}&interval=1h&start_time={d}000&end_time={d}000", .{ symbol, start, end });
        var tries: u32 = 0;
        const maybe: ?[]u8 = while (true) : (tries += 1) {
            const ans = http.fetch(&hc, a, .{ .method = .GET, .path = path, .accept = "application/json", .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 } }) catch |e| {
                if (e == error.OutOfMemory) return e;
                if (tries < 3) {
                    io.sleep(.fromMilliseconds(2000), .awake) catch {};
                    continue;
                }
                failure.why = try std.fmt.allocPrint(a, "the perp venue wasn't reached ({s})", .{@errorName(e)});
                break null;
            };
            if (ans.status == 200) break ans.body;
            if (ans.status == 429 and tries < 6) {
                io.sleep(.fromMilliseconds(25_000), .awake) catch {};
                continue;
            }
            failure.why = try std.fmt.allocPrint(a, "the perp venue answered {d}", .{ans.status});
            break null;
        };
        const body = maybe orelse break;
        const got = parseKlines(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            failure.why = "the perp venue's answer wasn't candles";
            break;
        };
        try all.appendSlice(a, got);
        // A page with few candles is where the market's history starts.
        if (got.len < 100) break;
        end = start;
        io.sleep(.fromMilliseconds(5000), .awake) catch {};
    }
    if (all.items.len == 0) {
        if (failure.why.len == 0) failure.why = "the perp venue has no candles for this symbol";
        return error.NotFetched;
    }
    return store.sorted(all.items);
}

const testing = std.testing;

test "a_perp_venues_candles_are_read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parseKlines(a,
        \\{"success":true,"data":[{"t":1782165600000,"T":1782169200000,"s":"NVDA","i":"1h","o":"208.18","c":"207.93","h":"208.4","l":"207.67","v":"7.832","n":361},{"t":1782169200000,"o":"x","c":"1","h":"1","l":"1","v":"1"},{"t":1782172800000,"o":207.77,"c":208.29,"h":208.66,"l":207.43,"v":0.84}]}
    );
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@as(i64, 1782165600), got[0].ts);
    try testing.expectEqual(@as(f64, 207.93), got[0].c);
    try testing.expectEqual(@as(f64, 208.29), got[1].c);
    try testing.expectError(error.BadAnswer, parseKlines(a, "{\"success\":false,\"data\":null}"));
}

test "a_page_of_candles_is_read_and_a_broken_row_left_out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parsePage(a,
        \\{"data":{"id":"x","attributes":{"ohlcv_list":[[1764547200,156.1,157,155.5,156.6,120000.5],[1764543600,155,156.2,154.9,156.1,90000],[1764540000,"n/a",1,1,1,1],[1764536400,0,1,1,1,1]]}}}
    );
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@as(i64, 1764547200), got[0].ts);
    try testing.expectEqual(@as(f64, 156.6), got[0].c);
    try testing.expectError(error.BadAnswer, parsePage(a, "{\"errors\":[{\"status\":\"404\"}]}"));
    try testing.expectError(error.BadAnswer, parsePage(a, "<html>"));
}

test "the_key_picks_the_paid_service" {
    try testing.expectEqualStrings("https://api.geckoterminal.com", source("").url);
    const paid = source("abc");
    try testing.expectEqualStrings("https://pro-api.coingecko.com", paid.url);
    try testing.expectEqualStrings("/api/v3/onchain", paid.prefix);
}
