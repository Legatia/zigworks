//! Candles on disk: one CSV per token, `ts,open,high,low,close,volume`,
//! oldest first.
const std = @import("std");
const config = @import("config.zig");
const Candle = config.Candle;

pub fn parse(a: std.mem.Allocator, text: []const u8) ![]Candle {
    var out: std.ArrayList(Candle) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or !std.ascii.isDigit(line[0])) continue;
        var f = std.mem.splitScalar(u8, line, ',');
        var v: [6]f64 = undefined;
        var n: usize = 0;
        while (f.next()) |cell| : (n += 1) {
            if (n == 6) return error.BadCandles;
            v[n] = std.fmt.parseFloat(f64, cell) catch return error.BadCandles;
        }
        if (n != 6 or !(v[1] > 0 and v[4] > 0)) return error.BadCandles;
        try out.append(a, .{ .ts = @intFromFloat(v[0]), .o = v[1], .h = v[2], .l = v[3], .c = v[4], .v = v[5] });
    }
    return sorted(out.items);
}

pub fn render(a: std.mem.Allocator, candles: []const Candle) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "ts,open,high,low,close,volume\n");
    for (candles) |c| try out.print(a, "{d},{d},{d},{d},{d},{d}\n", .{ c.ts, c.o, c.h, c.l, c.c, c.v });
    return out.items;
}

/// Sorts by time and drops a second candle of the same hour. In place;
/// returns the shorter slice.
pub fn sorted(candles: []Candle) []Candle {
    std.mem.sort(Candle, candles, {}, struct {
        fn lt(_: void, x: Candle, y: Candle) bool {
            return x.ts < y.ts;
        }
    }.lt);
    var n: usize = 0;
    for (candles) |c| {
        if (n > 0 and candles[n - 1].ts == c.ts) continue;
        candles[n] = c;
        n += 1;
    }
    return candles[0..n];
}

const Fund = config.Fund;

/// Funding payments on disk: `ts,rate`, oldest first.
pub fn parseFunding(a: std.mem.Allocator, text: []const u8) ![]Fund {
    var out: std.ArrayList(Fund) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or !std.ascii.isDigit(line[0])) continue;
        const comma = std.mem.indexOfScalar(u8, line, ',') orelse return error.BadFunding;
        const ts = std.fmt.parseInt(i64, line[0..comma], 10) catch return error.BadFunding;
        const rate = std.fmt.parseFloat(f64, line[comma + 1 ..]) catch return error.BadFunding;
        if (!std.math.isFinite(rate) or @abs(rate) > 0.5) return error.BadFunding;
        try out.append(a, .{ .ts = ts, .rate = rate });
    }
    return sortedFunding(out.items);
}

pub fn renderFunding(a: std.mem.Allocator, list: []const Fund) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "ts,rate\n");
    for (list) |f| try out.print(a, "{d},{d}\n", .{ f.ts, f.rate });
    return out.items;
}

/// Sorts by time and drops a second payment of the same second.
pub fn sortedFunding(list: []Fund) []Fund {
    std.mem.sort(Fund, list, {}, struct {
        fn lt(_: void, x: Fund, y: Fund) bool {
            return x.ts < y.ts;
        }
    }.lt);
    var n: usize = 0;
    for (list) |f| {
        if (n > 0 and list[n - 1].ts == f.ts) continue;
        list[n] = f;
        n += 1;
    }
    return list[0..n];
}

const testing = std.testing;

test "funding_comes_back_as_written_sorted_and_once_each" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list = [_]Fund{ .{ .ts = 7200, .rate = 0.0000125 }, .{ .ts = 3600, .rate = -0.00003 }, .{ .ts = 7200, .rate = 9 } };
    const back = try parseFunding(a, try renderFunding(a, sortedFunding(&list)));
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqual(@as(f64, -0.00003), back[0].rate);
    try testing.expectEqual(@as(f64, 0.0000125), back[1].rate);
    try testing.expectError(error.BadFunding, parseFunding(a, "ts,rate\n3600,x\n"));
}

test "candles_come_back_as_written_sorted_and_once_each" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cs = [_]Candle{
        .{ .ts = 7200, .o = 2, .h = 3, .l = 1.5, .c = 2.5, .v = 10 },
        .{ .ts = 3600, .o = 1, .h = 2, .l = 0.5, .c = 2, .v = 5 },
        .{ .ts = 7200, .o = 9, .h = 9, .l = 9, .c = 9, .v = 9 },
    };
    const text = try render(a, sorted(&cs));
    const back = try parse(a, text);
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqual(@as(i64, 3600), back[0].ts);
    try testing.expectEqual(@as(f64, 2.5), back[1].c);
    try testing.expectError(error.BadCandles, parse(a, "3600,1,2\n"));
    try testing.expectError(error.BadCandles, parse(a, "3600,0,2,1,1,1\n"));
}
