//! A transaction checked before it is signed, in one function that
//! yieldmcp runs before it asks for a signature and keygate runs before it
//! signs: decoded; its lookup tables read over RPC (each must be owned by
//! the Address Lookup Table program and not being deactivated); its
//! accounts resolved; every instruction checked (verify.zig); simulated;
//! and the wallet's balances before and after compared with what was asked
//! (rpc.balanceCheck).
const std = @import("std");
const Allocator = std.mem.Allocator;
const sol = @import("solana.zig");
const rpc = @import("rpc.zig");
const verify = @import("verify.zig");
const Pubkey = sol.Pubkey;

/// The most compute units a transaction may use (Solana's limit).
pub const max_units = 1_400_000;

/// The most SOL a transaction may take from the wallet: the base fee, the
/// priority fee at the highest price for every unit, and the rent cap.
pub fn feeAndRentCap(req: verify.Request) u64 {
    return 5_000 +| req.max_cu_price *| max_units / 1_000_000 +| req.rent_cap;
}

/// Where a refusal came from.
pub const Code = enum { decode, table, accounts, check, simulation, balances };

pub const Outcome = enum {
    /// Every check passed: it may be signed.
    passed,
    /// The transaction is not what was asked: it is not signed.
    refused,
    /// The RPC could not be asked; nothing is known about the transaction.
    failed,
};

pub const Result = struct {
    outcome: Outcome,
    /// refused: which step.
    code: Code = .decode,
    /// refused or failed: why, in a sentence.
    why: []const u8 = "",
    /// The transaction, once it decoded.
    tx: ?sol.Transaction = null,
    /// passed: what the instruction checks and the balance check said.
    check_text: []const u8 = "",
    balance_text: []const u8 = "",
};

/// Checks `raw` (an encoded transaction) against `req`. `watch`: accounts
/// the simulation gives back as they would be after it (may be empty; the
/// balance check reads the simulation's token balances). Everything is
/// allocated in `a`, an arena.
pub fn run(a: Allocator, node: *rpc.Client, raw: []const u8, req: verify.Request, watch: []const Pubkey) error{OutOfMemory}!Result {
    // 1. decoded
    const tx = sol.decodeTransaction(a, raw) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return refuse(a, null, .decode, "the transaction doesn't decode ({s})", .{@errorName(e)});
    };

    // 2. its lookup tables, its accounts, the checks
    var table_keys: std.ArrayList(Pubkey) = .empty;
    for (tx.message.lookups) |l| try table_keys.append(a, l.table);
    var refs: std.ArrayList(sol.TableRef) = .empty;
    if (table_keys.items.len > 0) {
        const infos = node.getMultipleAccounts(a, table_keys.items) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return fail(a, tx, "the lookup tables couldn't be read: {s}", .{node.why()});
        };
        for (table_keys.items, infos) |k, info| {
            const i = info orelse return refuse(a, tx, .table, "lookup table {f} doesn't exist", .{k});
            if (!i.owner.eql(sol.address_lookup_table_program)) return refuse(a, tx, .table, "{f} isn't a lookup table (its owner is {f})", .{ k, i.owner });
            const t = sol.parseLookupTable(i.data) catch return refuse(a, tx, .table, "{f} isn't a lookup table", .{k});
            if (t.deactivation_slot != std.math.maxInt(u64)) return refuse(a, tx, .table, "lookup table {f} is being deactivated", .{k});
            try refs.append(a, .{ .key = k, .table = t });
        }
    }
    const accts = sol.resolveAccounts(a, tx.message, refs.items) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return refuse(a, tx, .accounts, "its accounts don't resolve ({s})", .{@errorName(e)});
    };
    const v = verify.check(tx, accts, req);
    if (!v.ok) return refuse(a, tx, .check, "{s}", .{v.text()});
    const check_text = try a.dupe(u8, v.text());

    // 3. the simulation, and what it shows of the wallet's balances
    const sim = node.simulateTransaction(a, raw, watch) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return fail(a, tx, "the simulation couldn't be made: {s}", .{node.why()});
    };
    if (sim.err) |err| return refuse(a, tx, .simulation, "the simulation failed: {s}", .{err});
    const sol_pre: ?u64 = if (sim.pre_balances) |b| (if (b.len > 0) b[0] else null) else null;
    const sol_post: ?u64 = if (sim.post_balances) |b| (if (b.len > 0) b[0] else null) else null;
    const kvault = req.kind == .kvault_withdraw or req.kind == .kvault_deposit;
    const bc = rpc.balanceCheck(.{
        .wallet = req.wallet,
        .pre = sim.pre_token_balances,
        .post = sim.post_token_balances,
        .sol_pre = sol_pre,
        .sol_post = sol_post,
        .kind = req.kind,
        .mint = req.mint,
        .shares_mint = if (kvault) req.shares_mint else null,
        .amount = req.amount,
        .fee_and_rent_cap = feeAndRentCap(req),
    });
    if (!bc.ok) return refuse(a, tx, .balances, "the simulation shows {s}", .{bc.text()});
    return .{ .outcome = .passed, .tx = tx, .check_text = check_text, .balance_text = try a.dupe(u8, bc.text()) };
}

fn refuse(a: Allocator, tx: ?sol.Transaction, code: Code, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .outcome = .refused, .code = code, .tx = tx, .why = try std.fmt.allocPrint(a, fmt, args) };
}

fn fail(a: Allocator, tx: sol.Transaction, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .outcome = .failed, .tx = tx, .why = try std.fmt.allocPrint(a, fmt, args) };
}

// ---- tests ----

const tt = std.testing;
const standin = @import("standin.zig");

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    server: *standin.Server,
    node: rpc.Client,

    fn init(fx: *Fx) !void {
        fx.arena = .init(tt.allocator);
        fx.server = try standin.start(std.heap.page_allocator, tt.io, 0);
        fx.node = try rpc.Client.init(tt.allocator, tt.io, try standin.url(fx.arena.allocator(), fx.server));
    }

    fn deinit(fx: *Fx) void {
        fx.node.deinit();
        fx.arena.deinit();
    }

    fn check(fx: *Fx, b: standin.Build) !Result {
        const a = fx.arena.allocator();
        return run(a, &fx.node, try standin.transaction(a, b), standin.request(b), &.{});
    }
};

const test_wallet = standin.made("keygate txcheck test wallet");

test "well_formed_moves_of_every_kind_pass" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    for ([_]verify.Kind{ .klend_deposit, .klend_withdraw, .kvault_deposit, .kvault_withdraw }) |k| {
        const r = try fx.check(.{ .kind = k, .wallet = test_wallet });
        if (r.outcome != .passed) std.debug.print("{s}: {s} {s}\n", .{ @tagName(k), @tagName(r.code), r.why });
        try tt.expectEqual(Outcome.passed, r.outcome);
        try tt.expect(r.tx != null and r.check_text.len > 0 and r.balance_text.len > 0);
    }
}

test "each_bad_transaction_is_refused_at_its_step" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const cases = [_]struct { f: standin.Fault, kind: verify.Kind = .klend_deposit, code: Code, says: []const u8 }{
        .{ .f = .extra_program, .code = .check, .says = "is not allowed" },
        .{ .f = .token_transfer, .code = .check, .says = "Transfer" },
        .{ .f = .second_signer, .code = .check, .says = "signatures are required" },
        .{ .f = .fee_payer, .code = .check, .says = "the fee payer is" },
        .{ .f = .other_market, .code = .check, .says = "the lending market is" },
        .{ .f = .other_market, .kind = .kvault_deposit, .code = .check, .says = "the vault is" },
        .{ .f = .cu_price, .code = .check, .says = "compute-unit price" },
        .{ .f = .foreign_table, .code = .table, .says = "isn't a lookup table (its owner is" },
        .{ .f = .old_table, .code = .table, .says = "being deactivated" },
        .{ .f = .sim_more, .code = .balances, .says = "falls by" },
        .{ .f = .sim_more, .kind = .klend_withdraw, .code = .balances, .says = "SOL falls by" },
    };
    for (cases) |c| {
        const r = try fx.check(.{ .kind = c.kind, .wallet = test_wallet, .fault = c.f });
        if (r.outcome != .refused or r.code != c.code or std.mem.indexOf(u8, r.why, c.says) == null) {
            std.debug.print("{s} {s}: {s} {s} {s}\n", .{ @tagName(c.f), @tagName(c.kind), @tagName(r.outcome), @tagName(r.code), r.why });
            return error.TestUnexpectedResult;
        }
    }
}

test "what_doesnt_decode_is_refused_and_an_unreachable_rpc_is_a_failure" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const b: standin.Build = .{ .kind = .klend_deposit, .wallet = test_wallet };
    const bad = try run(a, &fx.node, "\x01\x02\x03", standin.request(b), &.{});
    try tt.expect(bad.outcome == .refused and bad.code == .decode and bad.tx == null);
    // a port nobody listens on: the listener is closed straight away
    const l = try @import("sock.zig").Listener.open(0);
    const dead_port = l.port;
    l.close();
    var dead = try rpc.Client.init(tt.allocator, tt.io, try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/rpc", .{dead_port}));
    defer dead.deinit();
    const r = try run(a, &dead, try standin.transaction(a, b), standin.request(b), &.{});
    try tt.expectEqual(Outcome.failed, r.outcome);
    try tt.expect(r.tx != null and std.mem.indexOf(u8, r.why, "lookup tables") != null);
}

test "the_fee_and_rent_cap_is_every_unit_at_the_highest_price_and_the_rent_cap" {
    const req = standin.request(.{ .kind = .klend_deposit, .wallet = test_wallet });
    try tt.expectEqual(@as(u64, 5_000 + 1_400_000 + 20_000_000), feeAndRentCap(req));
}
