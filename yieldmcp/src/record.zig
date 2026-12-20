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
    /// Its length: `stopSince` reads what was added after it.
    size: u64 = 0,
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

/// The fields of a line the book reads; a plan's moves and ranked
/// products are skipped over unread.
const Fields = struct {
    at: i64,
    event: []const u8,
    product: ?[]const u8 = null,
    signature: ?[]const u8 = null,
    code: ?[]const u8 = null,
    text: ?[]const u8 = null,
};

/// One line read in `scratch`; null when it isn't one of yieldmcp's.
fn fieldsOf(scratch: Allocator, l: []const u8) ?struct { f: Fields, kind: Kind } {
    const f = std.json.parseFromSliceLeaky(Fields, scratch, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch return null;
    const kind = std.meta.stringToEnum(Kind, f.event) orelse return null;
    return .{ .f = f, .kind = kind };
}

/// The text a "failed" line has when the node refused the transaction in
/// its preflight check (JSON-RPC -32002, "Transaction simulation failed",
/// sent with skipPreflight false): the node never passed it on, so it
/// never lands. That alone settles a signed transaction and takes it out
/// of the day's moves.
pub const preflight_refused = "not sent: the node's preflight check refused it";

/// The record read back as of `now_s`. A line that isn't one of
/// yieldmcp's stops it with the line's number: the day's moves are never
/// guessed at. Each line is read in a scratch arena of its own; only what
/// the book keeps is copied to `a`, so reading a year's record costs about
/// its own size, never ten times it.
pub fn parse(a: Allocator, text: []const u8, now_s: i64, diag: *Diag) !Book {
    var b: Book = .{ .raw = text, .size = text.len };
    var st: Streaks = .{ .a = a };
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    // the names kept, each once
    var names: std.StringHashMapUnmanaged(void) = .empty;
    const keep = struct {
        fn f(al: Allocator, set: *std.StringHashMapUnmanaged(void), s: []const u8) ![]const u8 {
            const gop = try set.getOrPut(al, s);
            if (!gop.found_existing) gop.key_ptr.* = try al.dupe(u8, s);
            return gop.key_ptr.*;
        }
    }.f;
    // transactions signed or sent, by signature, until confirmed or failed
    // on the chain; and, of those near today, whether one was counted
    // among the day's moves (a signed and a sent line are one move)
    var open: std.StringArrayHashMapUnmanaged(i64) = .empty;
    var counted: std.StringArrayHashMapUnmanaged(bool) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        _ = scratch_state.reset(.retain_capacity);
        const got = fieldsOf(scratch_state.allocator(), l) orelse {
            diag.line = n;
            return error.BadRecord;
        };
        const at = got.f.at;
        const product = got.f.product orelse "";
        switch (got.kind) {
            .plan => {
                if (b.runs > 0) try st.close();
                b.runs += 1;
                b.last_run = at;
            },
            // (a signed line is written just before the send: a process
            // that dies sending leaves it alone, and the transaction may
            // have gone all the same)
            .signed, .sent => {
                const sig = got.f.signature orelse "";
                const today = day(at) == day(now_s);
                if (sig.len == 0) {
                    if (today) b.moves_today += 1;
                } else {
                    // (only signatures of today and yesterday are kept for
                    // this: a move's lines are seconds apart)
                    const again = if (day(at) + 1 >= day(now_s)) blk: {
                        const gop = try counted.getOrPut(a, try keep(a, &names, sig));
                        if (gop.found_existing) break :blk true;
                        gop.value_ptr.* = today;
                        break :blk false;
                    } else false;
                    if (!again and today) b.moves_today += 1;
                    // (held from its latest line)
                    try open.put(a, try keep(a, &names, sig), at);
                }
            },
            .confirmed => if (got.f.signature) |sig| {
                _ = open.swapRemove(sig);
            },
            .failed => if (got.f.signature) |sig| {
                const why = got.f.text orelse "";
                // (only a failure on the chain settles it: "not confirmed"
                // doesn't; nor does "not sent", unless the node's preflight
                // check refused it and so never passed it on)
                if (std.mem.startsWith(u8, why, "failed on the chain")) _ = open.swapRemove(sig);
                if (std.mem.startsWith(u8, why, preflight_refused)) {
                    _ = open.swapRemove(sig);
                    // (the same transaction signed again later, as the next
                    // run may make it, is a move of its own)
                    if (counted.fetchSwapRemove(sig)) |kv| if (kv.value) {
                        b.moves_today -|= 1;
                    };
                }
            },
            .stop => b.stopped = true,
            .start => b.stopped = false,
            .kamino_refused => if (std.mem.startsWith(u8, got.f.code orelse "", "ORACLE_") and product.len > 0) {
                try st.refused.put(a, try keep(a, &names, product), {});
            },
            .built => if (product.len > 0) try st.built.put(a, try keep(a, &names, product), {}),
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
    // under a shared lock, as `stopSince`: a line `append` is adding (the
    // reading thread notes a stop at any time) is never read half written
    const f = Io.Dir.cwd().openFile(io, path, .{ .lock = .shared }) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    defer f.close(io);
    const size = try f.length(io);
    if (size > 256 << 20) return error.FileTooBig;
    const text = try a.alloc(u8, @intCast(size));
    if (try f.readPositionalAll(io, text, 0) != text.len) return error.BadRecord;
    return parse(a, text, now_s, diag);
}

/// Whether the owner's stop (or a start after it) was added to the record
/// after its first `from` bytes, and the record's length now: a run checks
/// it before each move without reading the whole record again. A line it
/// can't read fails it, as `parse` would.
pub fn stopSince(io: Io, path: []const u8, from: u64, was: bool) !struct { stopped: bool, size: u64 } {
    const f = try Io.Dir.cwd().openFile(io, path, .{ .lock = .shared });
    defer f.close(io);
    const size = try f.length(io);
    if (size < from) return error.BadRecord;
    if (size == from) return .{ .stopped = was, .size = size };
    if (size - from > 64 << 20) return error.BadRecord;
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const added = try scratch.alloc(u8, @intCast(size - from));
    if (try f.readPositionalAll(io, added, from) != added.len) return error.BadRecord;
    var stopped = was;
    var it = std.mem.splitScalar(u8, added, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        // (only a line that names a stop or a start is read whole)
        if (std.mem.indexOf(u8, l, "stop") == null and std.mem.indexOf(u8, l, "start") == null) continue;
        const got = fieldsOf(scratch, l) orelse return error.BadRecord;
        switch (got.kind) {
            .stop => stopped = true,
            .start => stopped = false,
            else => {},
        }
    }
    return .{ .stopped = stopped, .size = size };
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

/// The bytes a test's allocations held at most.
const Counting = struct {
    child: Allocator,
    now: usize = 0,
    peak: usize = 0,
    fn allocator(c: *Counting) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = al, .resize = rs, .remap = rm, .free = fr } };
    }
    fn al(p: *anyopaque, n: usize, al_: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        const r = c.child.rawAlloc(n, al_, ra) orelse return null;
        c.now += n;
        c.peak = @max(c.peak, c.now);
        return r;
    }
    fn rs(p: *anyopaque, m: []u8, al_: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(p));
        if (!c.child.rawResize(m, al_, n, ra)) return false;
        c.now = c.now - m.len + n;
        c.peak = @max(c.peak, c.now);
        return true;
    }
    fn rm(p: *anyopaque, m: []u8, al_: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        const r = c.child.rawRemap(m, al_, n, ra) orelse return null;
        c.now = c.now - m.len + n;
        c.peak = @max(c.peak, c.now);
        return r;
    }
    fn fr(p: *anyopaque, m: []u8, al_: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(p));
        c.child.rawFree(m, al_, ra);
        c.now -= m.len;
    }
};

test "reading_a_long_record_costs_about_its_size_in_memory" {
    // a month of hourly runs, each plan line ranking eight products, and a
    // move every third run with its seven lines
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    const start_at: i64 = 1_765_000_000;
    var sig_n: u32 = 0;
    for (0..30 * 24) |h| {
        const at = start_at + @as(i64, @intCast(h)) * 3600;
        try text.print(t.allocator, "{{\"at\":{d},\"event\":\"plan\",\"goal\":\"higher_yield\",\"moves\":[],\"deferred\":[],\"ranked\":[", .{at});
        for (0..8) |k| {
            if (k > 0) try text.append(t.allocator, ',');
            try text.print(t.allocator, "{{\"product\":\"Prod{d}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"market\":\"Mkt{d}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"mint\":\"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v\",\"kind\":\"reserve\",\"name\":\"USDC product {d}\",\"apy\":0.0{d}1234,\"apy_7d\":0.0{d}5678,\"tvl_usd\":12345678,\"utilization\":0.{d}5,\"score\":0.{d}25}}", .{ k, k, k, k + 1, k + 1, k, k });
        }
        try text.appendSlice(t.allocator, "],\"left_out\":[],\"notes\":[\"Kamino's numbers as read at the run\"],\"limits\":\"goal=higher_yield\"}\n");
        if (h % 3 == 0) {
            sig_n += 1;
            for ([_][]const u8{ "move_asked", "built", "check_passed", "simulated", "signed", "sent", "confirmed" }) |ev|
                try text.print(t.allocator, "{{\"at\":{d},\"event\":\"{s}\",\"product\":\"Prod1xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"signature\":\"Sig{d}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"text\":\"1180 bytes, 9 instructions, 1 lookup tables\"}}\n", .{ at + 1, ev, sig_n });
        }
    }
    var cnt: Counting = .{ .child = std.heap.page_allocator };
    var arena: std.heap.ArenaAllocator = .init(cnt.allocator());
    defer arena.deinit();
    var d: Diag = .{};
    const b = try parse(arena.allocator(), text.items, start_at + 30 * 86_400, &d);
    try t.expectEqual(@as(u32, 30 * 24), b.runs);
    // the arena's own heap (the record itself is the caller's): a small
    // part of the record's size, where reading every line whole held ten
    // times it
    try t.expect(cnt.peak < text.items.len / 2);
}

test "a_transaction_the_nodes_preflight_refused_is_settled_and_not_one_of_the_days_moves" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day0: i64 = 1_797_033_600;
    var text: std.ArrayList(u8) = .empty;
    var d: Diag = .{};
    try text.appendSlice(a, try line(a, .{ .at = day0 + 1, .event = .signed, .signature = "S1" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 2, .event = .failed, .signature = "S1", .text = "not sent: the node's preflight check refused it (the RPC node refused: Transaction simulation failed: Blockhash not found)" }));
    var b = try parse(a, text.items, day0 + 10, &d);
    try t.expect(b.unsettled_at == null);
    try t.expectEqual(@as(u32, 0), b.moves_today);
    // any other "not sent" holds it, and it stays one of the day's moves
    try text.appendSlice(a, try line(a, .{ .at = day0 + 3, .event = .signed, .signature = "S2" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 4, .event = .failed, .signature = "S2", .text = "not sent: the RPC node refused: Node is behind by 42 slots" }));
    b = try parse(a, text.items, day0 + 10, &d);
    try t.expectEqualStrings("S2", b.unsettled_sig);
    try t.expectEqual(@as(u32, 1), b.moves_today);
    // the refused transaction signed again and sent (the same blockhash
    // makes the same signature) is a move
    try text.appendSlice(a, try line(a, .{ .at = day0 + 5, .event = .signed, .signature = "S1" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 6, .event = .sent, .signature = "S1" }));
    try text.appendSlice(a, try line(a, .{ .at = day0 + 7, .event = .confirmed, .signature = "S1" }));
    b = try parse(a, text.items, day0 + 10, &d);
    try t.expectEqual(@as(u32, 2), b.moves_today);
}

test "a_reading_waits_for_a_line_being_added_and_never_sees_half_of_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "yield.jsonl" });
    try append(t.io, path, try line(a, .{ .at = 1, .event = .start }));
    // a writer holds the record (as `append` does) and has written half a stop
    const stop_line = try line(a, .{ .at = 2, .event = .stop });
    const f = try Io.Dir.cwd().createFile(t.io, path, .{ .truncate = false, .read = true, .lock = .exclusive });
    const end = try f.length(t.io);
    const half = stop_line.len / 2;
    try f.writePositionalAll(t.io, stop_line[0..half], end);
    const Reader = struct {
        path: []const u8,
        stopped: bool = false,
        failed: ?anyerror = null,
        fn go(r: *@This()) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            var d: Diag = .{};
            const b = load(ar.allocator(), t.io, r.path, 2, &d) catch |e| {
                r.failed = e;
                return;
            };
            r.stopped = b.stopped;
        }
    };
    var rd: Reader = .{ .path = path };
    const th = try std.Thread.spawn(.{}, Reader.go, .{&rd});
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try f.writePositionalAll(t.io, stop_line[half..], end + half);
    try f.sync(t.io);
    f.close(t.io);
    th.join();
    try t.expectEqual(@as(?anyerror, null), rd.failed);
    try t.expect(rd.stopped);
}

test "a_stop_added_after_a_reading_is_seen_without_reading_the_record_again" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "yield.jsonl" });
    try append(t.io, path, try line(a, .{ .at = 1, .event = .start }));
    var d: Diag = .{};
    const b = try load(a, t.io, path, 1, &d);
    try t.expect(!(try stopSince(t.io, path, b.size, false)).stopped);
    // a line that only quotes the words is no stop
    try append(t.io, path, try line(a, .{ .at = 2, .event = .move_asked, .text = "\"event\":\"stop\"" }));
    var got = try stopSince(t.io, path, b.size, false);
    try t.expect(!got.stopped);
    try append(t.io, path, try line(a, .{ .at = 3, .event = .stop }));
    got = try stopSince(t.io, path, got.size, false);
    try t.expect(got.stopped);
    try append(t.io, path, try line(a, .{ .at = 4, .event = .start }));
    try t.expect(!(try stopSince(t.io, path, got.size, true)).stopped);
    // a record shorter than what was read fails it
    try t.expectError(error.BadRecord, stopSince(t.io, path, 1 << 30, false));
}
