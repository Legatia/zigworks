//! yieldmcp's record: one JSON line per event, only ever added to. The
//! day's moves are counted from it (moves_per_day), the runs in a row in
//! which Kamino refused a product's oracle, and whether the owner stopped
//! yieldmcp. Never the key: no event has a field for it.
//!
//!   {"at":1797000000,"event":"start"}
//!   {"at":1797000000,"event":"plan","goal":"lower_risk","moves":[...],"deferred":[],"notes":[...]}
//!   {"at":1797000001,"event":"move_asked","action":"deposit","product":"D6q6...","mint":"EPjF...","amount":1000000}
//!   {"at":1797000002,"event":"kamino_refused","product":"D6q6...","code":"ORACLE_CIRCUIT_BREAKER","text":"..."}
//!   {"at":1797000002,"event":"built","product":"D6q6..."}
//!   {"at":1797000002,"event":"check_passed","product":"D6q6..."}
//!   {"at":1797000003,"event":"simulated","product":"D6q6...","text":"USDC -1.0"}
//!   {"at":1797000003,"event":"signed","product":"D6q6...","signature":"5h..."}
//!   {"at":1797000003,"event":"sent","product":"D6q6...","signature":"5h..."}
//!   {"at":1797000010,"event":"confirmed","signature":"5h..."}
//!   {"at":1797000400,"event":"stop","text":"the owner's /money stop"}
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("wallet").jv;
const alloc = @import("alloc.zig");

pub const Kind = enum {
    start,
    stop,
    /// A run's plan; it begins a run.
    plan,
    move_asked,
    /// Kamino's API refused to build a transaction (its code and text).
    kamino_refused,
    /// Kamino's API built the transaction asked for.
    built,
    check_refused,
    check_passed,
    simulated,
    /// A transaction signed, recorded just before it is sent: from here it
    /// may land, whatever the record says after (or doesn't).
    signed,
    /// A transaction sent: one of the day's moves.
    sent,
    confirmed,
    failed,
};

/// One event. Strings that are empty and numbers that are null are left out.
pub const Event = struct {
    at: i64,
    event: Kind,
    action: ?alloc.Action = null,
    product: []const u8 = "",
    market: []const u8 = "",
    mint: []const u8 = "",
    /// In the token's base units.
    amount: ?u64 = null,
    /// A transaction's signature (public: it names the transaction).
    signature: []const u8 = "",
    /// Kamino's error code, or a check's rule.
    code: []const u8 = "",
    /// What happened, in words.
    text: []const u8 = "",
};

fn orNull(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

/// The event as one line, with its newline.
pub fn line(a: Allocator, e: Event) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .at = e.at,
        .event = e.event,
        .action = e.action,
        .product = orNull(e.product),
        .market = orNull(e.market),
        .mint = orNull(e.mint),
        .amount = e.amount,
        .signature = orNull(e.signature),
        .code = orNull(e.code),
        .text = orNull(e.text),
    }, .{ .emit_null_optional_fields = false });
    return std.mem.concat(a, u8, &.{ body, "\n" });
}

/// A run's plan as one line: the moves and their reasons, what waits for a
/// later run, the products left out and the notes.
pub fn planLine(a: Allocator, p: alloc.Plan) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .at = p.now_s,
        .event = Kind.plan,
        .goal = p.goal,
        .moves = p.moves,
        .deferred = p.deferred,
        .ranked = p.ranked,
        .left_out = p.left_out,
        .notes = p.notes,
    }, .{});
    return std.mem.concat(a, u8, &.{ body, "\n" });
}

pub const Book = struct {
    /// Transactions signed or sent on the UTC day of `now` (one signed
    /// may have been sent even when the record says nothing more of it).
    moves_today: u32 = 0,
    /// Per product, the runs in a row (the latest included) in which Kamino
    /// refused its oracle.
    streaks: []alloc.Streak = &.{},
    /// The owner stopped yieldmcp and hasn't started it again.
    stopped: bool = false,
    runs: u32 = 0,
    last_run: ?i64 = null,
    /// The latest transaction signed or sent that the record shows neither
    /// confirmed nor failed on the chain: it may still land until its
    /// blockhash expires (see `settle_s`).
    unsettled_at: ?i64 = null,
    unsettled_sig: []const u8 = "",
    /// The file as it was read.
    raw: []const u8 = "",
};

pub const Diag = struct { line: usize = 0 };

/// How long after it was sent a transaction may still land: a blockhash
/// is valid for about 60 to 90 seconds from when Kamino took it, so after
/// five minutes one that wasn't seen landing never will, and the wallet
/// read then shows whether it did.
pub const settle_s: i64 = 300;

fn day(at: i64) i64 {
    return @divFloor(at, 86_400);
}

const Streaks = struct {
    a: Allocator,
    runs: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// This run: products whose oracle Kamino refused, and products built.
    refused: std.StringArrayHashMapUnmanaged(void) = .empty,
    built: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// A run's end: a refusal counts one more run, a transaction built
    /// ends the streak, and a run that didn't ask about a product leaves it
    /// as it was.
    fn close(s: *Streaks) !void {
        for (s.refused.keys()) |p| {
            const gop = try s.runs.getOrPut(s.a, p);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        for (s.built.keys()) |p| {
            if (s.refused.contains(p)) continue;
            if (s.runs.getPtr(p)) |n| n.* = 0;
        }
        s.refused.clearRetainingCapacity();
        s.built.clearRetainingCapacity();
    }
};

/// The record read back as of `now_s`. A line that isn't one of
/// yieldmcp's stops it with the line's number: the day's moves are never
/// guessed at.
pub fn parse(a: Allocator, text: []const u8, now_s: i64, diag: *Diag) !Book {
    var b: Book = .{ .raw = text };
    var st: Streaks = .{ .a = a };
    // transactions signed or sent, by signature, until confirmed or failed
    // on the chain; and those counted among the day's moves
    var open: std.StringArrayHashMapUnmanaged(i64) = .empty;
    var counted: std.StringArrayHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        const v = jv.parse(a, l) orelse {
            diag.line = n;
            return error.BadRecord;
        };
        const at = jv.int(jv.get(v, "at")) orelse {
            diag.line = n;
            return error.BadRecord;
        };
        const kind = std.meta.stringToEnum(Kind, jv.str(jv.get(v, "event")) orelse "") orelse {
            diag.line = n;
            return error.BadRecord;
        };
        const product = jv.str(jv.get(v, "product")) orelse "";
        switch (kind) {
            .plan => {
                if (b.runs > 0) try st.close();
                b.runs += 1;
                b.last_run = at;
            },
            // (a signed line is written just before the send: a process
            // that dies sending leaves it alone, and the transaction may
            // have gone all the same)
            .signed, .sent => {
                const sig = jv.str(jv.get(v, "signature")) orelse "";
                const again = sig.len > 0 and (try counted.getOrPut(a, sig)).found_existing;
                if (!again and day(at) == day(now_s)) b.moves_today += 1;
                // (held from its latest line)
                if (sig.len > 0) try open.put(a, sig, at);
            },
            .confirmed => if (jv.str(jv.get(v, "signature"))) |sig| {
                _ = open.swapRemove(sig);
            },
            .failed => if (jv.str(jv.get(v, "signature"))) |sig| {
                // (only a failure on the chain settles it: "not confirmed" doesn't)
                if (std.mem.startsWith(u8, jv.str(jv.get(v, "text")) orelse "", "failed on the chain")) _ = open.swapRemove(sig);
            },
            .stop => b.stopped = true,
            .start => b.stopped = false,
            .kamino_refused => if (std.mem.startsWith(u8, jv.str(jv.get(v, "code")) orelse "", "ORACLE_") and product.len > 0) {
                try st.refused.put(a, product, {});
            },
            .built => if (product.len > 0) try st.built.put(a, product, {}),
            else => {},
        }
    }
    try st.close();
    for (open.keys(), open.values()) |sig, at| if (b.unsettled_at == null or at >= b.unsettled_at.?) {
        b.unsettled_at = at;
        b.unsettled_sig = sig;
    };
    var out: std.ArrayList(alloc.Streak) = .empty;
    for (st.runs.keys(), st.runs.values()) |p, runs| if (runs > 0) try out.append(a, .{ .product = p, .runs = runs });
    b.streaks = out.items;
    return b;
}

/// The record at `path`; an empty one when the file isn't there yet.
pub fn load(a: Allocator, io: Io, path: []const u8, now_s: i64, diag: *Diag) !Book {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20)) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    return parse(a, text, now_s, diag);
}

/// Adds `lines` (each ending in a newline) at the end of the file, under
/// an exclusive lock, and waits until they are on disk.
pub fn append(io: Io, path: []const u8, lines: []const u8) !void {
    if (lines.len == 0) return;
    if (lines[lines.len - 1] != '\n') return error.NotALine;
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .lock = .exclusive });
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

test "lines_and_the_book_read_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day0: i64 = 1_797_033_600; // a UTC midnight (20,799 days)
    try t.expectEqual(@as(i64, 0), @mod(day0, 86_400));
    const l = try line(a, .{ .at = day0, .event = .move_asked, .action = .deposit, .product = "P", .amount = 5 });
    try t.expectEqualStrings("{\"at\":1797033600,\"event\":\"move_asked\",\"action\":\"deposit\",\"product\":\"P\",\"amount\":5}\n", l);
    var text: std.ArrayList(u8) = .empty;
    for ([_]Event{
        .{ .at = day0 - 10, .event = .sent, .product = "P" }, // yesterday
        .{ .at = day0 + 5, .event = .sent, .product = "P" },
        .{ .at = day0 + 6, .event = .confirmed },
        .{ .at = day0 + 7, .event = .sent, .product = "Q" },
        .{ .at = day0 + 8, .event = .failed, .text = "blockhash expired" },
        .{ .at = day0 + 9, .event = .stop },
    }) |e| try text.appendSlice(a, try line(a, e));
    var d: Diag = .{};
    const b = try parse(a, text.items, day0 + 3600, &d);
    try t.expectEqual(@as(u32, 2), b.moves_today);
    try t.expect(b.stopped);
    // the next day starts at zero
    try t.expectEqual(@as(u32, 0), (try parse(a, text.items, day0 + 86_400, &d)).moves_today);
    try text.appendSlice(a, try line(a, .{ .at = day0 + 20, .event = .start }));
    try t.expect(!(try parse(a, text.items, day0 + 3600, &d)).stopped);
}

test "a_transaction_sent_is_unsettled_until_confirmed_or_failed_on_the_chain" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day0: i64 = 1_797_033_600;
    var text: std.ArrayList(u8) = .empty;
    var d: Diag = .{};
    for ([_]Event{
        .{ .at = day0 + 1, .event = .sent, .signature = "S1" },
        .{ .at = day0 + 2, .event = .confirmed, .signature = "S1" },
        .{ .at = day0 + 3, .event = .sent, .signature = "S2" },
        .{ .at = day0 + 4, .event = .failed, .signature = "S2", .text = "failed on the chain: InstructionError" },
    }) |e| try text.appendSlice(a, try line(a, e));
    try t.expect((try parse(a, text.items, day0 + 10, &d)).unsettled_at == null);
    // not confirmed in time is not settled: it may still land
    try text.appendSlice(a, try line(a, .{ .at = day0 + 5, .event = .sent, .signature = "S3" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 95, .event = .failed, .signature = "S3", .text = "not confirmed within 90 seconds" }));
    const b = try parse(a, text.items, day0 + 100, &d);
    try t.expectEqual(@as(?i64, day0 + 5), b.unsettled_at);
    try t.expectEqualStrings("S3", b.unsettled_sig);
    try text.appendSlice(a, try line(a, .{ .at = day0 + 96, .event = .confirmed, .signature = "S3" }));
    try t.expect((try parse(a, text.items, day0 + 100, &d)).unsettled_at == null);
}

test "a_transaction_signed_is_unsettled_and_a_move_until_the_chain_says_otherwise" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day0: i64 = 1_797_033_600;
    var text: std.ArrayList(u8) = .empty;
    var d: Diag = .{};
    // signed, then the process died before the send was recorded
    try text.appendSlice(a, try line(a, .{ .at = day0 + 1, .event = .signed, .signature = "S1" }));
    var b = try parse(a, text.items, day0 + 10, &d);
    try t.expectEqual(@as(?i64, day0 + 1), b.unsettled_at);
    try t.expectEqualStrings("S1", b.unsettled_sig);
    try t.expectEqual(@as(u32, 1), b.moves_today);
    // the node's answer lost and no status: "not sent" is no proof it wasn't
    try text.appendSlice(a, try line(a, .{ .at = day0 + 2, .event = .failed, .signature = "S1", .text = "not sent: Node is behind by 42 slots" }));
    b = try parse(a, text.items, day0 + 10, &d);
    try t.expectEqual(@as(?i64, day0 + 1), b.unsettled_at);
    try t.expectEqual(@as(u32, 1), b.moves_today);
    try text.appendSlice(a, try line(a, .{ .at = day0 + 3, .event = .confirmed, .signature = "S1" }));
    try t.expect((try parse(a, text.items, day0 + 10, &d)).unsettled_at == null);
    // signed and sent is one move, held from the later line
    try text.appendSlice(a, try line(a, .{ .at = day0 + 4, .event = .signed, .signature = "S2" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 5, .event = .sent, .signature = "S2" }));
    b = try parse(a, text.items, day0 + 10, &d);
    try t.expectEqual(@as(u32, 2), b.moves_today);
    try t.expectEqual(@as(?i64, day0 + 5), b.unsettled_at);
    try text.appendSlice(a, try line(a, .{ .at = day0 + 6, .event = .failed, .signature = "S2", .text = "failed on the chain: InstructionError" }));
    b = try parse(a, text.items, day0 + 10, &d);
    try t.expect(b.unsettled_at == null);
    try t.expectEqual(@as(u32, 2), b.moves_today);
}

test "a_line_that_isnt_yieldmcps_stops_the_reading" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    for ([_][]const u8{
        "{\"at\":1,\"event\":\"start\"}\n{\"at\":2,\"event\":\"sent\"\n",
        "{\"at\":1,\"event\":\"start\"}\nnot json\n",
        "{\"at\":1,\"event\":\"start\"}\n{\"event\":\"sent\"}\n",
        "{\"at\":1,\"event\":\"start\"}\n{\"at\":2,\"event\":\"teleported\"}\n",
    }) |bad| {
        try t.expectError(error.BadRecord, parse(a, bad, 0, &d));
        try t.expectEqual(@as(usize, 2), d.line);
    }
    try t.expectEqual(@as(u32, 0), (try parse(a, "", 0, &d)).runs);
}

test "oracle_refusals_counted_by_runs_in_a_row" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    const refused: Event = .{ .at = 0, .event = .kamino_refused, .product = "R", .code = "ORACLE_PRICE_UNAVAILABLE" };
    const runs = [_][]const Event{
        &.{refused},
        // refused twice in one run: one run
        &.{ refused, refused },
        // a run that didn't ask about R leaves the streak as it was
        &.{.{ .at = 0, .event = .built, .product = "S" }},
        &.{ refused, .{ .at = 0, .event = .kamino_refused, .product = "S", .code = "TRANSACTION_SIZE_ERROR" } },
    };
    for (runs, 0..) |events, i| {
        try text.appendSlice(a, try line(a, .{ .at = @intCast(i), .event = .plan }));
        for (events) |e| try text.appendSlice(a, try line(a, e));
    }
    var d: Diag = .{};
    const b = try parse(a, text.items, 0, &d);
    try t.expectEqual(@as(u32, 4), b.runs);
    try t.expectEqual(@as(usize, 1), b.streaks.len);
    try t.expectEqualStrings("R", b.streaks[0].product);
    try t.expectEqual(@as(u32, 3), b.streaks[0].runs);
    // a transaction built for R ends it
    try text.appendSlice(a, try line(a, .{ .at = 9, .event = .plan }));
    try text.appendSlice(a, try line(a, .{ .at = 9, .event = .built, .product = "R" }));
    try t.expectEqual(@as(usize, 0), (try parse(a, text.items, 0, &d)).streaks.len);
}

test "lines_are_added_to_the_file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "yield.log.jsonl" });
    var d: Diag = .{};
    try t.expectEqual(@as(u32, 0), (try load(a, t.io, path, 0, &d)).runs);
    try append(t.io, path, try line(a, .{ .at = 1, .event = .start }));
    try append(t.io, path, try line(a, .{ .at = 2, .event = .sent }));
    try t.expectEqual(@as(u32, 1), (try load(a, t.io, path, 2, &d)).moves_today);
    try t.expectError(error.NotALine, append(t.io, path, "{\"at\":3}"));
    // a line cut short by a crash stands alone, and is reported with its number
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cut.jsonl", .data = "{\"at\":1,\"event\":\"start\"}\n{\"at\":2,\"ev" });
    const cut = try std.fs.path.join(a, &.{ dir, "cut.jsonl" });
    try append(t.io, cut, try line(a, .{ .at = 3, .event = .start }));
    try t.expectError(error.BadRecord, load(a, t.io, cut, 0, &d));
    try t.expectEqual(@as(usize, 2), d.line);
    const body = try tmp.dir.readFileAlloc(t.io, "cut.jsonl", a, .limited(1 << 16));
    try t.expect(std.mem.endsWith(u8, body, "\"ev\n{\"at\":3,\"event\":\"start\"}\n"));
}

test "a_record_of_a_run_never_holds_the_key" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // no event has a place for a key
    for (std.meta.fieldNames(Event)) |name| {
        for ([_][]const u8{ "key", "secret", "seed", "private", "keypair" }) |bad|
            try t.expect(std.mem.indexOf(u8, name, bad) == null);
    }
    // a test key from a fixed seed; never a wallet's
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(200 - i);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const config = @import("config.zig");
    const wallet = try config.base58Encode(a, &kp.public_key.toBytes());
    const sig = try kp.sign("a message standing for a transaction", null);
    const sig58 = try config.base58Encode(a, &sig.toBytes());

    // a whole run, every kind of event, with the wallet's address and a signature
    const usdc = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
    var r = alloc.Rules.defaults(.lower_risk);
    r.tokens = &.{usdc};
    const p = try alloc.plan(a, .{
        .rules = r,
        .tokens = &.{.{ .mint = usdc, .symbol = "USDC", .decimals = 6, .price_usd = 1, .free = 100_000_000_000 }},
        .products = &.{.{ .kind = .reserve, .address = "D6q6wuQSrifJKZYpR1M8R4YawnLDtDsMmWM1NbBmgJ59", .market = r.main_market, .mint = usdc, .apy = 0.05, .size_usd = 1e8, .utilization = 0.5 }},
        .holdings = &.{},
        .sol_price_usd = 150,
        .now_s = 1_797_033_600,
    });
    try t.expect(p.moves.len == 1);
    var rec: std.ArrayList(u8) = .empty;
    try rec.appendSlice(a, try line(a, .{ .at = 1, .event = .start, .text = try std.fmt.allocPrint(a, "wallet {s}", .{wallet}) }));
    try rec.appendSlice(a, try planLine(a, p));
    for (std.meta.fieldNames(Kind)) |name| {
        try rec.appendSlice(a, try line(a, .{ .at = 2, .event = std.meta.stringToEnum(Kind, name).?, .action = .deposit, .product = p.moves[0].product, .market = p.moves[0].market, .mint = usdc, .amount = p.moves[0].amount, .signature = sig58, .code = "ORACLE_PRICE_UNAVAILABLE", .text = wallet }));
    }
    var d: Diag = .{};
    _ = try parse(a, rec.items, 2, &d);

    // the key's fields in every form a key is written in
    const secret = kp.secret_key.toBytes();
    const forms = [_][]const u8{
        try config.base58Encode(a, &secret),
        try config.base58Encode(a, &seed),
        try a.dupe(u8, &std.fmt.bytesToHex(seed, .lower)),
        try a.dupe(u8, &std.fmt.bytesToHex(seed, .upper)),
        try a.dupe(u8, &std.fmt.bytesToHex(secret, .lower)),
        try std.fmt.allocPrint(a, "{any}", .{seed}),
        blk: {
            const enc = std.base64.standard.Encoder;
            const out = try a.alloc(u8, enc.calcSize(seed.len));
            break :blk enc.encode(out, &seed);
        },
        blk: {
            const enc = std.base64.standard.Encoder;
            const out = try a.alloc(u8, enc.calcSize(secret.len));
            break :blk enc.encode(out, &secret);
        },
        &seed,
        secret[0..32],
    };
    for (forms) |f| try t.expect(std.mem.indexOf(u8, rec.items, f) == null);
    // and no 12-byte piece of the seed's hex either
    const hex = std.fmt.bytesToHex(seed, .lower);
    var i: usize = 0;
    while (i + 24 <= hex.len) : (i += 2) try t.expect(std.mem.indexOf(u8, rec.items, hex[i .. i + 24]) == null);
    // the public address is there, as it should be
    try t.expect(std.mem.indexOf(u8, rec.items, wallet) != null);
}
