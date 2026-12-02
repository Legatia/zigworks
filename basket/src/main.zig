//! basket: trading rules for tokenized stocks and for perp markets, tried
//! on past prices before they trade anything. This version only reads
//! prices and reports; it holds no key and signs nothing.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const store = @import("store.zig");
const fetch = @import("fetch.zig");
const sim = @import("sim.zig");
const perp = @import("perp.zig");
const venue = @import("venue.zig");

const usage =
    \\usage: basket check FILE.ini                 read the file and say what it holds
    \\       basket fetch FILE.ini [--data DIR]    download each market's hourly candles into DIR
    \\       basket backtest FILE.ini [--data DIR] run the rules over the candles in DIR and
    \\                                             compare each with holding
    \\       basket version
    \\
    \\FILE.ini is a basket of tokens (spot) or, with a [perp] section, a set of
    \\perp markets (long and short). DIR is `data` beside the file unless given.
    \\fetch reads the public price service for tokens (with COINGECKO_KEY set,
    \\CoinGecko's paid one) and the perp venue's for perp markets. Nothing
    \\here trades.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return fail(io, usage, 2);
    const word = args[1];
    if (eql(word, "version") or eql(word, "--version")) {
        try out(io, "basket " ++ build_options.version ++ "\n");
        return 0;
    }
    const known = eql(word, "check") or eql(word, "fetch") or eql(word, "backtest");
    if (!known or args.len < 3) return fail(io, usage, 2);
    const path = args[2];
    var data_dir: []const u8 = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", "data" });
    if (args.len == 5 and eql(args[3], "--data") and !eql(word, "check")) {
        data_dir = args[4];
    } else if (args.len != 3) return fail(io, usage, 2);

    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        return fail(io, try std.fmt.allocPrint(a, "basket: {s} can't be read ({s})\n", .{ path, @errorName(e) }), 1);
    };
    var problem: config.Problem = .{};
    const cfg = config.parse(a, text, &problem) catch |e| {
        if (e == error.OutOfMemory) return e;
        const where = if (problem.line > 0) try std.fmt.allocPrint(a, " line {d}", .{problem.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "basket: {s}{s}: {s}\n", .{ path, where, problem.why }), 1);
    };

    if (eql(word, "check") and cfg.perp) {
        var o: std.ArrayList(u8) = .empty;
        for (cfg.tokens) |t| {
            try o.print(a, "{s}: {d:.1}% of the account{s}{s}\n", .{ t.name, t.weight * 100, if (t.symbol.len == 0) ", no symbol to fetch by" else "", if (t.drift) "" else ", no drift trades" });
        }
        try o.print(a, "perp markets at {s}: {d:.1} bps a trade (fee {d:.1}, slippage {d:.1}), funding {d:.1}% a year where no history is read, at most {d:.1}x the account, {s}\n", .{ @tagName(cfg.venue), cfg.fee_bps + cfg.slippage_bps, cfg.fee_bps, cfg.slippage_bps, cfg.funding_apr * 100, cfg.max_leverage, if (cfg.weekends) "every day" else "weekdays" });
        try o.print(a, "trend {s} ({d} days), drift {s}, pair {s} ({d} days)\n", .{ onOff(cfg.trend_on), cfg.trend_days, onOff(cfg.drift_on), onOff(cfg.pair_on), cfg.pair_days });
        try out(io, o.items);
        return 0;
    }

    if (eql(word, "check")) {
        var o: std.ArrayList(u8) = .empty;
        var held: f64 = 0;
        for (cfg.tokens) |t| {
            held += t.weight;
            try o.print(a, "{s}: {d:.1}% of the basket{s}{s}\n", .{ t.name, t.weight * 100, if (t.pool.len == 0) ", no pool to fetch from" else "", if (t.drift) "" else ", no drift trades" });
        }
        try o.print(a, "USDC: {d:.1}%\n", .{(1 - held) * 100});
        try o.print(a, "band {d:.1}%, fee {d:.0} bps a swap; drift {s}, trend {s}, stop {s}\n", .{ cfg.band * 100, cfg.fee_bps, onOff(cfg.drift_on), onOff(cfg.trend_on), onOff(cfg.stop_on) });
        try out(io, o.items);
        return 0;
    }

    if (eql(word, "fetch")) {
        Io.Dir.cwd().createDirPath(io, data_dir) catch |e| {
            return fail(io, try std.fmt.allocPrint(a, "basket: {s} can't be made ({s})\n", .{ data_dir, @errorName(e) }), 1);
        };
        const src = fetch.source(init.environ_map.get("COINGECKO_KEY") orelse "");
        var bad: u8 = 0;
        const now: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        for (cfg.tokens) |t| {
            if ((if (cfg.perp) t.symbol.len else t.pool.len) == 0) {
                try out(io, try std.fmt.allocPrint(a, "{s}: no {s} in the file, skipped\n", .{ t.name, if (cfg.perp) "symbol" else "pool" }));
                continue;
            }
            const file = try candleFile(a, data_dir, t.name);
            var failure: fetch.Failure = .{};
            const fetched = if (cfg.perp and cfg.venue == .binance)
                venue.binanceCandles(init.gpa, a, io, t.symbol, now, cfg.pages, &failure)
            else if (cfg.perp)
                fetch.perp(init.gpa, a, io, t.symbol, now, cfg.pages, &failure)
            else
                fetch.pool(init.gpa, a, io, src, cfg.network, t.pool, cfg.pages, &failure);
            const got = fetched catch |e| {
                if (e == error.OutOfMemory) return e;
                try out(io, try std.fmt.allocPrint(a, "{s}: not fetched: {s}\n", .{ t.name, if (failure.why.len > 0) failure.why else @errorName(e) }));
                bad = 1;
                continue;
            };
            // What a file already has is kept; a newer reading of an hour wins.
            var all: std.ArrayList(config.Candle) = .empty;
            try all.appendSlice(a, got);
            if (Io.Dir.cwd().readFileAlloc(io, file, a, .limited(256 << 20))) |old| {
                try all.appendSlice(a, store.parse(a, old) catch &.{});
            } else |_| {}
            const merged = store.sorted(all.items);
            Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try store.render(a, merged) }) catch |e| {
                return fail(io, try std.fmt.allocPrint(a, "basket: {s} can't be written ({s})\n", .{ file, @errorName(e) }), 1);
            };
            const note = if (failure.why.len > 0) try std.fmt.allocPrint(a, " (stopped early: {s})", .{failure.why}) else "";
            try out(io, try std.fmt.allocPrint(a, "{s}: {d} hours in {s}{s}\n", .{ t.name, merged.len, file, note }));
            if (failure.why.len > 0) bad = 1;
            if (!cfg.perp) continue;

            // The market's funding payments, beside its candles.
            const ffile = try fundingFile(a, data_dir, t.name);
            var ffailure: fetch.Failure = .{};
            const funded = if (cfg.venue == .binance)
                venue.binanceFunding(init.gpa, a, io, t.symbol, now, cfg.pages, &ffailure)
            else
                venue.pacificaFunding(init.gpa, a, io, t.symbol, cfg.pages, &ffailure);
            const fgot = funded catch |e| {
                if (e == error.OutOfMemory) return e;
                try out(io, try std.fmt.allocPrint(a, "{s}: funding not fetched: {s}\n", .{ t.name, if (ffailure.why.len > 0) ffailure.why else @errorName(e) }));
                bad = 1;
                continue;
            };
            var fall: std.ArrayList(config.Fund) = .empty;
            try fall.appendSlice(a, fgot);
            if (Io.Dir.cwd().readFileAlloc(io, ffile, a, .limited(256 << 20))) |old| {
                try fall.appendSlice(a, store.parseFunding(a, old) catch &.{});
            } else |_| {}
            const fmerged = store.sortedFunding(fall.items);
            Io.Dir.cwd().writeFile(io, .{ .sub_path = ffile, .data = try store.renderFunding(a, fmerged) }) catch |e| {
                return fail(io, try std.fmt.allocPrint(a, "basket: {s} can't be written ({s})\n", .{ ffile, @errorName(e) }), 1);
            };
            const fnote = if (ffailure.why.len > 0) try std.fmt.allocPrint(a, " (stopped early: {s})", .{ffailure.why}) else "";
            try out(io, try std.fmt.allocPrint(a, "{s}: {d} funding payments in {s}{s}\n", .{ t.name, fmerged.len, ffile, fnote }));
            if (ffailure.why.len > 0) bad = 1;
        }
        return bad;
    }

    // backtest
    const series = try a.alloc([]const config.Candle, cfg.tokens.len);
    for (cfg.tokens, 0..) |t, i| {
        const file = try candleFile(a, data_dir, t.name);
        const body = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(256 << 20)) catch |e| {
            return fail(io, try std.fmt.allocPrint(a, "basket: {s} can't be read ({s}); `basket fetch` downloads it\n", .{ file, @errorName(e) }), 1);
        };
        series[i] = store.parse(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            return fail(io, try std.fmt.allocPrint(a, "basket: {s} isn't a file of candles\n", .{file}), 1);
        };
        if (series[i].len == 0) return fail(io, try std.fmt.allocPrint(a, "basket: {s} has no candles\n", .{file}), 1);
    }
    // A perp market's funding history is used when its file is there.
    const funding = try a.alloc([]const config.Fund, cfg.tokens.len);
    for (cfg.tokens, 0..) |t, i| {
        funding[i] = &.{};
        if (!cfg.perp) continue;
        const ffile = try fundingFile(a, data_dir, t.name);
        const body = Io.Dir.cwd().readFileAlloc(io, ffile, a, .limited(256 << 20)) catch continue;
        funding[i] = store.parseFunding(a, body) catch |e| {
            if (e == error.OutOfMemory) return e;
            return fail(io, try std.fmt.allocPrint(a, "basket: {s} isn't a file of funding payments\n", .{ffile}), 1);
        };
    }
    const g = sim.gridFunded(a, &cfg, series, funding) catch |e| {
        if (e == error.OutOfMemory) return e;
        return fail(io, "basket: the tokens' candles share no hours\n", 1);
    };
    if (g.ts.len < 2) return fail(io, "basket: the tokens' candles share no hours\n", 1);
    try out(io, if (cfg.perp) try perp.report(a, &cfg, &g) else try sim.report(a, &cfg, &g));
    return 0;
}

fn candleFile(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.csv", .{name}) });
}

fn fundingFile(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}.funding.csv", .{name}) });
}

fn onOff(b: bool) []const u8 {
    return if (b) "on" else "off";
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

test {
    _ = @import("clock.zig");
    _ = @import("config.zig");
    _ = @import("store.zig");
    _ = @import("fetch.zig");
    _ = @import("sim.zig");
    _ = @import("perp.zig");
    _ = @import("venue.zig");
    _ = @import("ini.zig");
    _ = @import("http.zig");
}
