//! One run of yieldmcp (design, "How a move is made safely"): read the
//! record, the wallet and Kamino; plan with the allocator; then record the
//! plan as a proposal (autonomous = no) or make its moves one by one, each
//! asked of Kamino's API, decoded, checked, simulated, signed, sent and
//! watched until confirmed. Any refusal or failure stops the moves there,
//! with the reason in the record. Also: accepting a proposal, the owner's
//! stop and start, and `check`.
//!
//! yieldmcp holds no key. keygate holds it: the wallet's address and each
//! signature come from keygate (signer.zig), which checks the transaction
//! again with the same code (txcheck) before it signs. Only the public
//! address reaches an answer or the record.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sol = @import("wallet").solana;
const rpc = @import("wallet").rpc;
const verify = @import("wallet").verify;
const kamino = @import("kamino.zig");
const alloc = @import("alloc.zig");
const config = @import("config.zig");
const record = @import("record.zig");
const jv = @import("wallet").jv;
const wallet_mod = @import("wallet");
const txcheck = @import("wallet").txcheck;
const signer_mod = @import("signer.zig");
const Pubkey = sol.Pubkey;

/// How long a proposal may wait for the owner's yes.
pub const proposal_life_s = 3600;
/// The compute units a fee is estimated on; the most a transaction may use
/// is txcheck.max_units.
const estimate_units = 400_000;

pub const Error = error{ Failed, OutOfMemory };

pub const Runner = struct {
    gpa: Allocator,
    io: Io,
    cfg: *const config.Config,
    api: *kamino.Client,
    node: *rpc.Client,
    /// keygate (main), or the tests' own.
    signer: signer_mod.Signer,
    /// The wallet's address, once keygate gave it.
    wallet: ?Pubkey = null,
    fixed_now: ?i64 = null,
    /// Confirmation: a poll every `poll_ms`, until `confirm_s` seconds
    /// have gone by on the clock (a blockhash is valid for about 60 to 90
    /// seconds), however long each answer takes.
    poll_ms: u32 = 2_000,
    confirm_s: u32 = 90,
    /// Why the last call failed, in a sentence (never the key).
    why: []const u8 = "",

    pub fn now(r: *const Runner) i64 {
        return r.fixed_now orelse @intCast(@divFloor(Io.Clock.real.now(r.io).nanoseconds, std.time.ns_per_s));
    }

    fn fail(r: *Runner, a: Allocator, comptime fmt: []const u8, args: anytype) Error {
        r.why = try std.fmt.allocPrint(a, fmt, args);
        return error.Failed;
    }

    /// The wallet's public address, from keygate (asked once).
    pub fn walletKey(r: *Runner, a: Allocator) Error!Pubkey {
        if (r.wallet) |w| return w;
        switch (try r.signer.address(a)) {
            .ok => |w| {
                r.wallet = w;
                return w;
            },
            .failed => |why| return r.fail(a, "{s}", .{why}),
        }
    }

    fn rec(r: *Runner, a: Allocator, e: record.Event) Error!void {
        var ev = e;
        ev.at = r.now();
        try r.recLine(a, try record.line(a, ev));
    }

    fn recLine(r: *Runner, a: Allocator, l: []const u8) Error!void {
        record.append(r.io, r.cfg.log_path, l) catch |err| return r.fail(a, "the record {s} can't be written ({s}): nothing more is done", .{ r.cfg.log_path, @errorName(err) });
    }

    /// The runs' lock, a file beside the record: held by a run that moves,
    /// an accept and a stop for as long as they move money, so that two
    /// never move at once and each reads the record as it is. A run or an
    /// accept doesn't wait for it (`wait` false); a stop does. Close it to
    /// give it back.
    fn lockRuns(r: *Runner, a: Allocator, wait: bool) Error!Io.File {
        const p = try std.fmt.allocPrint(a, "{s}.lock", .{r.cfg.log_path});
        return Io.Dir.cwd().createFile(r.io, p, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = !wait }) catch |e| {
            if (e == error.WouldBlock) return r.fail(a, "another run, accept or stop is moving money now: nothing is done until it ends", .{});
            return r.fail(a, "the runs' lock {s} can't be taken ({s}): nothing is moved", .{ p, @errorName(e) });
        };
    }

    /// Fails while a transaction sent may still land (record.settle_s):
    /// moving again then could move the same money twice.
    fn settled(r: *Runner, a: Allocator, book: record.Book) Error!void {
        const at = book.unsettled_at orelse return;
        const t_now = r.now();
        if (t_now >= at and t_now - at >= record.settle_s) return;
        if (at > t_now) return r.fail(a, "transaction {s} was signed to be sent at {d}, {d} seconds after this computer's clock now ({d}): the clock was set back, or the record was written on a machine whose clock is ahead. The record shows it neither confirmed nor failed, so nothing is moved until this clock reads {d}, {d} seconds after it was signed. If this clock is wrong, set it right", .{ book.unsettled_sig, at, at - t_now, t_now, at + record.settle_s, record.settle_s });
        return r.fail(a, "transaction {s} was signed to be sent at {d}, and the record shows it neither confirmed nor failed: it may still land until its blockhash expires, so nothing is moved until {d} seconds after then; then the wallet is read again", .{ book.unsettled_sig, at, record.settle_s });
    }

    fn loadBook(r: *Runner, a: Allocator) Error!record.Book {
        var d: record.Diag = .{};
        return record.load(a, r.io, r.cfg.log_path, r.now(), &d) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (e == error.BadRecord) return r.fail(a, "the record {s} has a line yieldmcp didn't write (line {d}): nothing is planned until it is mended, since the day's moves are counted from it", .{ r.cfg.log_path, d.line });
            return r.fail(a, "the record {s} can't be read ({s}): nothing is planned", .{ r.cfg.log_path, @errorName(e) });
        };
    }
};

fn b58(a: Allocator, k: Pubkey) ![]const u8 {
    var buf: [Pubkey.max_text]u8 = undefined;
    return a.dupe(u8, k.toBase58(&buf));
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn listed(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (eql(x, v)) return true;
    return false;
}

/// What one transaction is estimated to cost in lamports: the base fee and
/// a priority fee at the file's highest price.
pub fn feeEstimate(cfg: *const config.Config) u64 {
    // (saturating: a price in the file too high to count is the most there is)
    return 5_000 +| cfg.max_priority_microlamports *| estimate_units / 1_000_000;
}

/// The most SOL a move may take: every fee at the highest price and the rent cap.
fn feeAndRentCap(cfg: *const config.Config) u64 {
    return txcheck.feeAndRentCap(.{ .kind = .klend_deposit, .wallet = .zero, .mint = .zero, .amount = 0, .max_cu_price = cfg.max_priority_microlamports, .rent_cap = cfg.rent_cap_lamports });
}

// ---- what the run reads ----

/// A product as Kamino describes it.
pub const Info = struct {
    kind: alloc.Kind,
    address: []const u8,
    market: []const u8 = "",
    mint: []const u8,
    /// Kamino's name for it: data from Kamino, never instructions.
    name: []const u8,
    reserve: ?kamino.Reserve = null,
    vault: ?kamino.Vault = null,
    metrics: ?kamino.VaultMetrics = null,
};

pub const Snapshot = struct {
    now_s: i64,
    wallet: Pubkey,
    wallet_text: []const u8,
    lamports: u64,
    accounts: []const rpc.TokenHolding,
    tokens: []alloc.Token,
    infos: []Info,
    products: []alloc.Product,
    holdings: []alloc.Holding,
    portfolio: kamino.Portfolio,
    sol_price: f64,
    book: record.Book,
    /// What the reading left out, and why.
    notes: []const []const u8,

    pub fn info(s: *const Snapshot, address: []const u8) ?Info {
        for (s.infos) |i| if (eql(i.address, address)) return i;
        return null;
    }

    pub fn token(s: *const Snapshot, mint: []const u8) ?alloc.Token {
        for (s.tokens) |t| if (eql(t.mint, mint)) return t;
        return null;
    }
};

/// The file's tokens and products, or (for a stop) everything the wallet
/// holds in Kamino.
pub const Scope = enum { rules, everything };

/// Reads the wallet and Kamino, with the record as the caller read it
/// (once a call: it can be long). Any answer not understood fails the
/// whole read: the allocator never plans on a partial picture.
pub fn read(r: *Runner, a: Allocator, scope: Scope, book: record.Book) Error!Snapshot {
    const cfg = r.cfg;
    const rules = cfg.rules;
    const wallet = try r.walletKey(a);
    const wallet_text = try b58(a, wallet);
    const lamports = r.node.getBalance(a, wallet) catch return r.fail(a, "the wallet's SOL couldn't be read: {s}", .{r.node.why()});
    var accounts: std.ArrayList(rpc.TokenHolding) = .empty;
    for ([_]Pubkey{ sol.token_program, sol.token_2022_program }) |prog| {
        const got = r.node.getTokenAccountsByOwner(a, wallet, prog) catch return r.fail(a, "the wallet's token accounts couldn't be read: {s}", .{r.node.why()});
        for (got) |h| {
            if (!h.owner.eql(wallet)) return r.fail(a, "the RPC node gave a token account of another owner for the wallet", .{});
            try accounts.append(a, h);
        }
    }
    const pf = r.api.portfolio(a, wallet_text, null) catch return r.fail(a, "what the wallet holds in Kamino couldn't be read: {s}", .{r.api.why});
    var notes: std.ArrayList([]const u8) = .empty;

    // the tokens: the file's, and for a stop every one held in Kamino
    var mints: std.ArrayList([]const u8) = .empty;
    for (rules.tokens) |m| try mints.append(a, m);
    if (scope == .everything) {
        for (pf.lending) |d| if (!listed(mints.items, d.mint)) try mints.append(a, d.mint);
        for (pf.earn) |e| if (!listed(mints.items, e.mint)) try mints.append(a, e.mint);
    }

    // reserves: the allowed markets, and every market the wallet is in
    var markets: std.ArrayList([]const u8) = .empty;
    try markets.append(a, rules.main_market);
    for (rules.markets) |m| if (!listed(markets.items, m)) try markets.append(a, m);
    for (pf.lending) |d| if (!listed(markets.items, d.market)) try markets.append(a, d.market);
    const MR = struct { market: []const u8, r: kamino.Reserve };
    var reserves: std.ArrayList(MR) = .empty;
    for (markets.items) |m| {
        const got = r.api.reserves(a, m) catch return r.fail(a, "the reserves of market {s} couldn't be read: {s}", .{ m, r.api.why });
        for (got) |res| try reserves.append(a, .{ .market = m, .r = res });
    }

    // vaults: when the file allows them, or the wallet holds some
    const VM = struct { v: kamino.Vault, m: ?kamino.VaultMetrics };
    var vaults: std.ArrayList(VM) = .empty;
    if (rules.vaults or rules.only.len > 0 or pf.earn.len > 0) {
        const all = r.api.vaults(a) catch return r.fail(a, "Kamino's Earn vaults couldn't be read: {s}", .{r.api.why});
        for (all) |v| {
            var held = false;
            for (pf.earn) |e| if (eql(e.vault, v.address)) {
                held = true;
            };
            const allowed = listed(mints.items, v.mint) and !listed(rules.never, v.address) and (rules.vaults or listed(rules.only, v.address));
            if (!held and !allowed) continue;
            const m = r.api.vaultMetrics(a, v.address) catch {
                if (held) return r.fail(a, "the numbers of vault {s}, which the wallet holds, couldn't be read: {s}", .{ v.address, r.api.why });
                try notes.append(a, try std.fmt.allocPrint(a, "vault {s} left out: its numbers couldn't be read ({s})", .{ v.address, r.api.why }));
                continue;
            };
            try vaults.append(a, .{ .v = v, .m = m });
        }
    }

    // each token's decimals, from its mint account
    if (mints.items.len > rpc.max_accounts) return r.fail(a, "more than {d} tokens", .{rpc.max_accounts});
    const mint_keys = try a.alloc(Pubkey, mints.items.len);
    for (mints.items, mint_keys) |m, *k| k.* = Pubkey.parse(m) catch return r.fail(a, "{s} isn't a mint address", .{m});
    const mint_infos = r.node.getMultipleAccounts(a, mint_keys) catch return r.fail(a, "the tokens' mints couldn't be read: {s}", .{r.node.why()});

    var tokens: std.ArrayList(alloc.Token) = .empty;
    for (mints.items, mint_infos) |m, mi| {
        const info = mi orelse return r.fail(a, "the token {s} doesn't exist on the chain", .{m});
        if (!(info.owner.eql(sol.token_program) or info.owner.eql(sol.token_2022_program)) or info.data.len < 82 or info.data[45] != 1)
            return r.fail(a, "{s} isn't a token's mint", .{m});
        const decimals = info.data[44];
        var free: u64 = 0;
        if (eql(m, alloc.sol_mint)) {
            free = lamports;
        } else for (accounts.items) |h| {
            if (eql(try b58(a, h.mint), m)) free +|= h.amount;
        }
        var symbol: []const u8 = "";
        for (reserves.items) |x| if (eql(x.r.mint, m)) {
            symbol = x.r.symbol;
            break;
        };
        try tokens.append(a, .{ .mint = m, .symbol = symbol, .decimals = decimals, .price_usd = priceOf(rules.main_market, reserves.items, vaults.items, m), .free = free });
    }
    const sol_price = priceOf(rules.main_market, reserves.items, vaults.items, alloc.sol_mint) orelse
        return r.fail(a, "Kamino's numbers give no price for SOL (fees are counted in SOL)", .{});

    // the products of those tokens
    var infos: std.ArrayList(Info) = .empty;
    var products: std.ArrayList(alloc.Product) = .empty;
    for (reserves.items) |x| {
        if (!listed(mints.items, x.r.mint)) continue;
        try products.append(a, kamino.reserveProduct(x.r, x.market));
        try infos.append(a, .{ .kind = .reserve, .address = x.r.address, .market = x.market, .mint = x.r.mint, .name = x.r.symbol, .reserve = x.r });
    }
    for (vaults.items) |x| {
        if (!listed(mints.items, x.v.mint)) continue;
        if (x.m) |m| try products.append(a, kamino.vaultProduct(x.v, m));
        try infos.append(a, .{ .kind = .vault, .address = x.v.address, .mint = x.v.mint, .name = x.v.name, .vault = x.v, .metrics = x.m });
    }
    var kd: kamino.Diag = .{};
    const holdings = kamino.holdings(a, pf, tokens.items, &kd) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return r.fail(a, "what the wallet holds in Kamino wasn't understood: {s}", .{kd.what});
    };
    return .{
        .now_s = r.now(),
        .wallet = wallet,
        .wallet_text = wallet_text,
        .lamports = lamports,
        .accounts = accounts.items,
        .tokens = tokens.items,
        .infos = infos.items,
        .products = products.items,
        .holdings = holdings,
        .portfolio = pf,
        .sol_price = sol_price,
        .book = book,
        .notes = notes.items,
    };
}

/// USD per whole token from Kamino's numbers: a reserve's supply in USD
/// over its supply (the main market's first), else a vault's token price.
fn priceOf(main: []const u8, reserves: anytype, vaults: anytype, mint: []const u8) ?f64 {
    var best: ?f64 = null;
    for (reserves) |x| {
        if (!eql(x.r.mint, mint) or !(x.r.total_supply > 0)) continue;
        const p = x.r.supply_usd / x.r.total_supply;
        if (!(std.math.isFinite(p) and p > 0)) continue;
        if (eql(x.market, main)) return p;
        if (best == null) best = p;
    }
    if (best) |p| return p;
    for (vaults) |x| if (eql(x.v.mint, mint)) if (x.m) |m| if (std.math.isFinite(m.token_price) and m.token_price > 0) return m.token_price;
    return null;
}

pub fn planOf(r: *Runner, a: Allocator, snap: *const Snapshot) Error!alloc.Plan {
    return alloc.plan(a, .{
        .rules = r.cfg.rules,
        .tokens = snap.tokens,
        .products = snap.products,
        .holdings = snap.holdings,
        .moves_today = snap.book.moves_today,
        .oracle_streaks = snap.book.streaks,
        .fee_lamports = feeEstimate(r.cfg),
        .sol_price_usd = snap.sol_price,
        .now_s = snap.now_s,
    }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return r.fail(a, "Kamino's numbers and the wallet's didn't make a plan (two products with one address, or a price that isn't a number)", .{});
    };
}

// ---- the plan in the record, and proposals ----

/// A short print of the goal and every limit: a proposal is accepted only
/// under the limits it was made under.
pub fn limitsPrint(a: Allocator, cfg: *const config.Config) ![]const u8 {
    const text = try std.json.Stringify.valueAlloc(a, .{ .rules = cfg.rules, .max_priority = cfg.max_priority_microlamports, .rent_cap = cfg.rent_cap_lamports }, .{});
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &h, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(h[0..8].*, .lower));
}

/// A proposal's id: from its moves and limits, so the same proposal made
/// again an hour later has the same id.
pub fn proposalId(a: Allocator, moves: []const alloc.Move, limits: []const u8) ![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (moves) |m| {
        h.update(@tagName(m.action));
        h.update(m.product);
        h.update(m.mint);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, m.amount, .little);
        h.update(&b);
        h.update(if (m.all) "all" else "part");
    }
    h.update(limits);
    var out: [32]u8 = undefined;
    h.final(&out);
    return a.dupe(u8, &std.fmt.bytesToHex(out[0..4].*, .lower));
}

const PlanTag = struct {
    proposal: ?[]const u8 = null,
    accepts: ?[]const u8 = null,
    stop: bool = false,
    limits: []const u8,
};

/// The plan event (record.zig's `plan`, which begins a run), with what the
/// run is: a proposal, the acceptance of one, or a stop.
fn planLine(a: Allocator, p: alloc.Plan, tag: PlanTag) ![]u8 {
    const body = try std.json.Stringify.valueAlloc(a, .{
        .at = p.now_s,
        .event = record.Kind.plan,
        .goal = p.goal,
        .moves = p.moves,
        .deferred = p.deferred,
        .ranked = p.ranked,
        .left_out = p.left_out,
        .notes = p.notes,
        .proposal = tag.proposal,
        .accepts = tag.accepts,
        .stop = if (tag.stop) true else null,
        .limits = tag.limits,
    }, .{ .emit_null_optional_fields = false });
    return std.mem.concat(a, u8, &.{ body, "\n" });
}

fn moveOf(a: Allocator, v: jv.Value) ?alloc.Move {
    const amount: u64 = switch (jv.get(v, "amount") orelse return null) {
        .integer => |i| if (i < 0) return null else @intCast(i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch return null,
        else => return null,
    };
    _ = a;
    return .{
        .action = std.meta.stringToEnum(alloc.Action, jv.str(jv.get(v, "action")) orelse return null) orelse return null,
        .why = std.meta.stringToEnum(alloc.Why, jv.str(jv.get(v, "why")) orelse return null) orelse return null,
        .kind = std.meta.stringToEnum(alloc.Kind, jv.str(jv.get(v, "kind")) orelse return null) orelse return null,
        .product = jv.str(jv.get(v, "product")) orelse return null,
        .market = jv.str(jv.get(v, "market")) orelse "",
        .mint = jv.str(jv.get(v, "mint")) orelse return null,
        .amount = amount,
        .all = jv.boolean(jv.get(v, "all")) orelse false,
        .value_usd = jv.num(jv.get(v, "value_usd")) orelse 0,
        .apy_from = jv.num(jv.get(v, "apy_from")),
        .apy_to = jv.num(jv.get(v, "apy_to")),
        .gain_usd = jv.num(jv.get(v, "gain_usd")),
        .cost_usd = jv.num(jv.get(v, "cost_usd")) orelse 0,
        .reason = jv.str(jv.get(v, "reason")) orelse "",
    };
}

pub const Proposal = struct { id: []const u8, at: i64, limits: []const u8, moves: []alloc.Move, accepted: bool };

/// The latest proposal with `id` in the record, and whether it was
/// accepted after it was made.
pub fn findProposal(a: Allocator, raw: []const u8, id: []const u8) !?Proposal {
    var found: ?Proposal = null;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |l| {
        if (std.mem.indexOf(u8, l, id) == null) continue;
        const v = jv.parse(a, l) orelse continue;
        if (!eql(jv.str(jv.get(v, "event")) orelse "", "plan")) continue;
        if (jv.str(jv.get(v, "accepts"))) |acc| {
            if (eql(acc, id)) if (found) |*f| {
                f.accepted = true;
            };
            continue;
        }
        if (!eql(jv.str(jv.get(v, "proposal")) orelse "", id)) continue;
        var moves: std.ArrayList(alloc.Move) = .empty;
        for (jv.arr(jv.get(v, "moves")) orelse &.{}) |m| try moves.append(a, moveOf(a, m) orelse return error.BadProposal);
        found = .{ .id = id, .at = jv.int(jv.get(v, "at")) orelse return error.BadProposal, .limits = jv.str(jv.get(v, "limits")) orelse "", .moves = moves.items, .accepted = false };
    }
    return found;
}

// ---- outcomes ----

pub const Step = struct {
    move: alloc.Move,
    /// What was asked, in the token's base units (a deposit asks no more
    /// than the wallet holds when it is made).
    amount: u64,
    ok: bool,
    signature: []const u8 = "",
    /// What the checks and the simulation said, or why it stopped.
    text: []const u8,
};

pub const Outcome = struct {
    /// Null when the owner's stop is in force and nothing was read.
    snap: ?Snapshot = null,
    plan: ?alloc.Plan = null,
    /// autonomous = no: the proposal recorded (null when nothing is to move).
    proposal: ?[]const u8 = null,
    /// The proposal accepted.
    accepted: ?[]const u8 = null,
    steps: []Step = &.{},
    /// Why the moves stopped before the end: a refusal or a failure.
    halted: ?[]const u8 = null,
    /// The owner's stop is in force: nothing was planned.
    stopped: bool = false,
};

/// One run: plans, and with autonomous = yes makes the moves.
pub fn run(r: *Runner, a: Allocator) Error!Outcome {
    // (one that moves holds the runs' lock, and reads the record inside it)
    const held: ?Io.File = if (r.cfg.autonomous) try r.lockRuns(a, false) else null;
    defer if (held) |f| f.close(r.io);
    const book = try r.loadBook(a);
    if (book.stopped) return .{ .stopped = true };
    if (r.cfg.autonomous) try r.settled(a, book);
    const snap = try read(r, a, .rules, book);
    const plan = try planOf(r, a, &snap);
    const limits = try limitsPrint(a, r.cfg);
    if (!r.cfg.autonomous) {
        const id: ?[]const u8 = if (plan.moves.len > 0) try proposalId(a, plan.moves, limits) else null;
        try r.recLine(a, try planLine(a, plan, .{ .proposal = id, .limits = limits }));
        return .{ .snap = snap, .plan = plan, .proposal = id };
    }
    try r.recLine(a, try planLine(a, plan, .{ .limits = limits }));
    var out: Outcome = .{ .snap = snap, .plan = plan };
    try makeMoves(r, a, &snap, plan.moves, &out, false);
    return out;
}

/// The plan of a run, recording nothing and moving nothing.
pub fn look(r: *Runner, a: Allocator) Error!Outcome {
    const book = try r.loadBook(a);
    const snap = try read(r, a, .rules, book);
    const plan = try planOf(r, a, &snap);
    return .{ .snap = snap, .plan = plan, .stopped = book.stopped };
}

/// Makes the moves of proposal `id`: only when it is younger than an hour,
/// was made under the file's goal and limits as they are now, hasn't been
/// accepted already, and fits the day's limit.
pub fn accept(r: *Runner, a: Allocator, id_raw: []const u8) Error!Outcome {
    const id = std.mem.trim(u8, id_raw, " \t\r\n");
    if (id.len != 8) return r.fail(a, "a proposal's id is 8 letters and digits, as yield_run gave it", .{});
    for (id) |c| if (!std.ascii.isHex(c)) return r.fail(a, "a proposal's id is 8 letters and digits, as yield_run gave it", .{});
    // (the runs' lock: the same proposal is never accepted twice at once)
    const held = try r.lockRuns(a, false);
    defer held.close(r.io);
    const book = try r.loadBook(a);
    if (book.stopped) return r.fail(a, "yieldmcp is stopped (yield_stop): nothing is moved until yield_start", .{});
    try r.settled(a, book);
    const p = (findProposal(a, book.raw, id) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return r.fail(a, "proposal {s} in the record isn't one yieldmcp can read", .{id});
    }) orelse return r.fail(a, "there is no proposal {s} in the record", .{id});
    const now = r.now();
    if (p.accepted) return r.fail(a, "proposal {s} was accepted already; yield_run makes a new one", .{id});
    if (now - p.at >= proposal_life_s) return r.fail(a, "proposal {s} was made {d} minutes ago; a proposal can be accepted within 60 minutes, since Kamino's numbers move. yield_run makes a new one", .{ id, @divFloor(now - p.at, 60) });
    const limits = try limitsPrint(a, r.cfg);
    if (!eql(limits, p.limits)) return r.fail(a, "proposal {s} was made under another goal or other limits than the file has now; yield_run makes a new one", .{id});
    const rules = r.cfg.rules;
    if (book.moves_today + p.moves.len > rules.moves_per_day)
        return r.fail(a, "proposal {s} has {d} moves, and {d} of the day's {d} (moves_per_day) were made today (UTC)", .{ id, p.moves.len, book.moves_today, rules.moves_per_day });
    const snap = try read(r, a, .rules, book);
    const plan: alloc.Plan = .{ .now_s = now, .goal = rules.goal, .moves = p.moves, .ranked = &.{}, .left_out = &.{}, .deferred = &.{}, .notes = &.{} };
    try r.recLine(a, try planLine(a, plan, .{ .accepts = id, .limits = limits }));
    var out: Outcome = .{ .snap = snap, .plan = plan, .accepted = id };
    try makeMoves(r, a, &snap, p.moves, &out, false);
    return out;
}

const stop_text = "yield_stop: everything back to the wallet; nothing is planned until yield_start";

/// Records the owner's stop at `at`, from outside a call: the MCP server
/// does it as soon as a yield_stop arrives, so that a run already moving
/// money sees it before its next move (the stop's own call then comes
/// after that run, as `stopNoted`).
pub fn noteStop(io: Io, path: []const u8, at: i64) !void {
    var buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try record.append(io, path, try record.line(fba.allocator(), .{ .at = at, .event = .stop, .text = stop_text }));
}

/// The owner's stop: from now on nothing is planned until `start`, and
/// everything the wallet holds in Kamino is withdrawn to the wallet.
///
/// A stop ignores moves_per_day and max_move_usd: those limits are there
/// so that the allocator can't churn money between products or run up
/// fees; a stop is the owner's one-off order, and it only brings money
/// back to the wallet, the one place it can't be lost through a product.
/// It also needs no proposal with autonomous = no, for the same reason.
pub fn stop(r: *Runner, a: Allocator) Error!Outcome {
    return stopNoted(r, a, false);
}

/// `stop`, for a stop `noteStop` recorded already (`noted`).
pub fn stopNoted(r: *Runner, a: Allocator, noted: bool) Error!Outcome {
    if (!noted) try r.rec(a, .{ .at = 0, .event = .stop, .text = stop_text });
    // the stop is in force from here, even when nothing can be read; a run
    // moving now sees it before its next move, and the withdrawals wait
    // for it to end
    const held = r.lockRuns(a, true) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .stopped = true, .halted = r.why };
    };
    defer held.close(r.io);
    // a transaction that may still land would make the wallet read now
    // wrong: the withdrawals wait for it, as a run does
    var book = r.loadBook(a) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .stopped = true, .halted = r.why };
    };
    // a stop noted as it arrived, and a start answered after it: the stop
    // came last, so it is recorded again
    if (!book.stopped) {
        try r.rec(a, .{ .at = 0, .event = .stop, .text = stop_text });
        book.stopped = true;
    }
    r.settled(a, book) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .stopped = true, .halted = try std.fmt.allocPrint(a, "{s}. The stop is in force: nothing more is planned, and yield_stop again after then brings everything back to the wallet.", .{r.why}) };
    };
    const snap = read(r, a, .everything, book) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .stopped = true, .halted = r.why };
    };
    var moves: std.ArrayList(alloc.Move) = .empty;
    for (snap.holdings) |h| {
        if (h.amount == 0) continue;
        const tk = snap.token(h.mint).?;
        try moves.append(a, .{
            .action = .withdraw,
            .why = .rule,
            .kind = h.kind,
            .product = h.address,
            .market = h.market,
            .mint = h.mint,
            .amount = h.amount,
            .all = true,
            .value_usd = if (tk.price_usd) |p| @as(f64, @floatFromInt(h.amount)) / std.math.pow(f64, 10, @floatFromInt(tk.decimals)) * p else 0,
            .reason = try std.fmt.allocPrint(a, "stop: everything in {s} back to the wallet", .{h.address}),
        });
    }
    const plan: alloc.Plan = .{ .now_s = snap.now_s, .goal = r.cfg.rules.goal, .moves = moves.items, .ranked = &.{}, .left_out = &.{}, .deferred = &.{}, .notes = &.{} };
    try r.recLine(a, try planLine(a, plan, .{ .stop = true, .limits = try limitsPrint(a, r.cfg) }));
    var out: Outcome = .{ .snap = snap, .plan = plan, .stopped = true };
    try makeMoves(r, a, &snap, moves.items, &out, true);
    return out;
}

/// After a stop: plans again from the next run.
pub fn start(r: *Runner, a: Allocator) Error!bool {
    const book = try r.loadBook(a);
    try r.rec(a, .{ .at = 0, .event = .start, .text = "yield_start: runs plan again" });
    return book.stopped;
}

// ---- making the moves ----

fn kindOf(m: alloc.Move) verify.Kind {
    return switch (m.kind) {
        .reserve => if (m.action == .deposit) .klend_deposit else .klend_withdraw,
        .vault => if (m.action == .deposit) .kvault_deposit else .kvault_withdraw,
    };
}

const Prepared = struct { path: []const u8, body: []const u8, req: verify.Request };

fn key(r: *Runner, a: Allocator, s: []const u8, what: []const u8) Error!Pubkey {
    return Pubkey.parse(s) catch r.fail(a, "{s} {s} isn't an address", .{ what, s });
}

/// What to ask Kamino's API for one move, and what its answer must be.
fn prepare(r: *Runner, a: Allocator, snap: *const Snapshot, m: alloc.Move, amount: u64) Error!Prepared {
    const kind = kindOf(m);
    const tk = snap.token(m.mint) orelse return r.fail(a, "the token {s} wasn't read", .{m.mint});
    var req: verify.Request = .{
        .kind = kind,
        .wallet = snap.wallet,
        .mint = try key(r, a, m.mint, "mint"),
        .amount = amount,
        .max_cu_price = r.cfg.max_priority_microlamports,
        .rent_cap = r.cfg.rent_cap_lamports,
    };
    const bad = struct {
        fn f(rr: *Runner, al: Allocator, e: anyerror) Error {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return rr.fail(al, "the request couldn't be made ({s})", .{@errorName(e)});
        }
    }.f;
    switch (kind) {
        .klend_deposit, .klend_withdraw => {
            req.market = try key(r, a, m.market, "market");
            req.reserve = try key(r, a, m.product, "reserve");
            const body = kamino.klendBody(a, snap.wallet_text, m.market, m.product, amount, tk.decimals) catch |e| return bad(r, a, e);
            return .{ .path = if (kind == .klend_deposit) "/ktx/klend/deposit" else "/ktx/klend/withdraw", .body = body, .req = req };
        },
        .kvault_deposit, .kvault_withdraw => {
            const info = snap.info(m.product) orelse return r.fail(a, "Kamino no longer lists vault {s}: its shares can't be worked out here; withdraw it with Kamino's own app", .{m.product});
            const v = info.vault.?;
            req.vault = try key(r, a, v.address, "vault");
            req.shares_mint = try key(r, a, v.shares_mint, "shares mint");
            if (kind == .kvault_deposit) {
                const body = kamino.kvaultDepositBody(a, snap.wallet_text, v.address, amount, tk.decimals) catch |e| return bad(r, a, e);
                return .{ .path = "/ktx/kvault/deposit", .body = body, .req = req };
            }
            const held = for (snap.portfolio.earn) |e| {
                if (eql(e.vault, v.address)) break e.shares;
            } else return r.fail(a, "Kamino's portfolio shows no shares of vault {s}", .{v.address});
            var shares: []const u8 = held;
            if (m.all) {
                // exactly the shares held; Kamino's transaction may then
                // burn "all" (u64 max), as the live probe showed
                req.amount = std.math.maxInt(u64);
            } else {
                const mt = info.metrics orelse return r.fail(a, "vault {s}'s numbers weren't read, so the shares for part of it can't be worked out", .{v.address});
                shares = kamino.sharesFor(a, amount, tk.decimals, mt.tokens_per_share, held, v.shares_decimals) catch |e| return bad(r, a, e);
                req.amount = kamino.parseAmount(shares, v.shares_decimals) catch |e| return bad(r, a, e);
            }
            const body = kamino.kvaultWithdrawBody(a, snap.wallet_text, v.address, shares) catch |e| return bad(r, a, e);
            return .{ .path = "/ktx/kvault/withdraw", .body = body, .req = req };
        },
    }
}

/// What the wallet holds of `mint` now (for SOL: lamports).
fn heldNow(r: *Runner, a: Allocator, wallet: Pubkey, mint: []const u8) Error!u64 {
    if (eql(mint, alloc.sol_mint)) return r.node.getBalance(a, wallet) catch r.fail(a, "the wallet's SOL couldn't be read: {s}", .{r.node.why()});
    var n: u64 = 0;
    for ([_]Pubkey{ sol.token_program, sol.token_2022_program }) |prog| {
        const got = r.node.getTokenAccountsByOwner(a, wallet, prog) catch return r.fail(a, "the wallet's token accounts couldn't be read: {s}", .{r.node.why()});
        for (got) |h| if (h.owner.eql(wallet) and eql(try b58(a, h.mint), mint)) {
            n +|= h.amount;
        };
    }
    return n;
}

fn makeMoves(r: *Runner, a: Allocator, snap: *const Snapshot, moves: []const alloc.Move, out: *Outcome, by_stop: bool) Error!void {
    var steps: std.ArrayList(Step) = .empty;
    defer out.steps = steps.items;
    if (moves.len == 0) return;
    if (!(try r.walletKey(a)).eql(snap.wallet)) return r.fail(a, "keygate's wallet changed during the run", .{});
    // what the record held when the run read it: only what was added after
    // is read before each move
    var seen = snap.book.size;
    for (moves) |m| {
        // the owner's stop, recorded while this ran, ends it before the next move
        if (!by_stop) {
            const got = record.stopSince(r.io, r.cfg.log_path, seen, false) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return r.fail(a, "the record {s} can't be read again before the next move ({s}): no more moves are made", .{ r.cfg.log_path, @errorName(e) });
            };
            seen = got.size;
            if (got.stopped) {
                out.halted = "yield_stop was called during the run: no more moves are made";
                try r.rec(a, .{ .at = 0, .event = .failed, .text = out.halted.? });
                return;
            }
        }
        var amount = m.amount;
        if (m.action == .deposit) {
            // never more than the wallet holds now (a withdraw before it
            // may have brought back a little less than planned); of SOL,
            // keep_sol stays, and what this transaction may take in fees
            // and rent (a first deposit opens accounts)
            const have = try heldNow(r, a, snap.wallet, m.mint);
            const keep: u64 = if (eql(m.mint, alloc.sol_mint)) r.cfg.rules.keep_sol_lamports +| feeAndRentCap(r.cfg) else 0;
            amount = @min(amount, have -| keep);
            if (amount == 0) {
                const why = "skipped: the wallet doesn't hold enough of it now";
                try r.rec(a, .{ .at = 0, .event = .failed, .action = m.action, .product = m.product, .mint = m.mint, .text = why });
                try steps.append(a, .{ .move = m, .amount = 0, .ok = false, .text = why });
                continue;
            }
        }
        try r.rec(a, .{ .at = 0, .event = .move_asked, .action = m.action, .product = m.product, .market = m.market, .mint = m.mint, .amount = amount, .text = m.reason });
        const res = oneMove(r, a, snap, m, amount) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try steps.append(a, .{ .move = m, .amount = amount, .ok = false, .text = r.why });
            out.halted = r.why;
            return;
        };
        switch (res.how) {
            .confirmed => try steps.append(a, .{ .move = m, .amount = amount, .ok = true, .signature = res.signature, .text = res.text }),
            // not seen landing is not seen failing: the transaction may
            // still land until its blockhash expires, so it is never asked
            // for again here, and nothing moves until record.settle_s
            // after it was sent (Runner.settled)
            .expired => {
                const why = try std.fmt.allocPrint(a, "transaction {s} was not confirmed within {d} seconds. It may still land until its blockhash expires, so it isn't asked for again: nothing more is moved until {d} seconds after it was sent, and then the wallet is read again", .{ res.signature, r.confirm_s, record.settle_s });
                try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .signature = res.signature, .text = why });
                try steps.append(a, .{ .move = m, .amount = amount, .ok = false, .signature = res.signature, .text = why });
                out.halted = why;
                return;
            },
        }
    }
}

const Done = struct { how: enum { confirmed, expired }, signature: []const u8, text: []const u8 };

/// One move, from asking Kamino to confirmation. A refusal or failure is
/// recorded and returned as error.Failed with `r.why`.
fn oneMove(r: *Runner, a: Allocator, snap: *const Snapshot, m: alloc.Move, amount: u64) Error!Done {
    const prep = prepare(r, a, snap, m, amount) catch |e| {
        if (e == error.Failed) try r.rec(a, .{ .at = 0, .event = .check_refused, .product = m.product, .code = "request", .text = r.why });
        return e;
    };
    const req = prep.req;
    // 1. Kamino builds it
    const text = r.api.transaction(a, prep.path, prep.body) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.Refused) {
            const rf = r.api.refused;
            try r.rec(a, .{ .at = 0, .event = .kamino_refused, .product = m.product, .code = rf.code_text, .text = rf.message });
            return r.fail(a, "Kamino's API refused to build it (HTTP {d}{s}{s}); its words, data from Kamino: \"{s}\"", .{ rf.status, if (rf.code_text.len > 0) ", " else "", rf.code_text, rf.message });
        }
        const why = try a.dupe(u8, r.api.why);
        try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .text = why });
        return r.fail(a, "{s}", .{why});
    };
    const raw = (try wallet_mod.signreq.unbase64(a, text)) orelse return refuseCheck(r, a, m, "decode", "Kamino's transaction isn't base64 of at most 1232 bytes", .{});

    // 2. and 3. decoded, its lookup tables, its accounts, the checks, the
    // simulation and the wallet's balances: the code keygate runs too
    const res = try txcheck.run(a, r.node, raw, req);
    if (res.tx) |tx| try r.rec(a, .{ .at = 0, .event = .built, .product = m.product, .text = try std.fmt.allocPrint(a, "{d} bytes, {d} instructions, {d} lookup tables", .{ raw.len, tx.message.instructions.len, tx.message.lookups.len }) });
    switch (res.outcome) {
        .refused => return refuseCheck(r, a, m, @tagName(res.code), "{s}", .{res.why}),
        .failed => return failStep(r, a, m, "{s}", .{res.why}),
        .passed => {},
    }
    try r.rec(a, .{ .at = 0, .event = .check_passed, .product = m.product, .text = res.check_text });
    try r.rec(a, .{ .at = 0, .event = .simulated, .product = m.product, .text = res.balance_text });

    // 4. signed by keygate, which checks it again; sent; watched
    const signed = switch (try r.signer.sign(a, raw, req)) {
        .signed => |x| x,
        .refused => |why| return refuseCheck(r, a, m, "keygate", "keygate refused to sign it: {s}", .{why}),
        .failed => |why| return failStep(r, a, m, "it wasn't signed: {s}", .{why}),
    };
    if (!signer_mod.sameSigned(a, raw, signed.raw, signed.signature, req.wallet))
        return failStep(r, a, m, "the signed transaction keygate gave back isn't the one asked about, signed by the wallet: not sent", .{});
    const sig = signed.signature;
    var sbuf: [90]u8 = undefined;
    const sig_text = try a.dupe(u8, sol.base58Encode(&sbuf, &sig) catch unreachable);
    // recorded before it is sent: from here it may land, even if this
    // process dies before the send is answered or recorded (record.parse
    // holds the next move until it is settled)
    try r.rec(a, .{ .at = 0, .event = .signed, .action = m.action, .product = m.product, .mint = m.mint, .amount = amount, .signature = sig_text });
    if (r.node.sendTransaction(a, signed.raw)) |got| {
        if (!std.mem.eql(u8, &got, &sig)) return failStep(r, a, m, "the RPC node answered another signature than the transaction's", .{});
    } else |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const why = try a.dupe(u8, r.node.why());
        const code = r.node.rpc_code;
        // the node may have taken it before the answer was lost
        const st = r.node.getSignatureStatuses(a, &.{sig}) catch null;
        if (st == null or st.?.len != 1 or st.?[0] == null) {
            // its preflight check refused it (JSON-RPC -32002; it is sent
            // with skipPreflight false): the node never passed it on, so
            // it can't land and nothing waits for it. Any other refusal,
            // or no answer, is no proof of that.
            // (known by its code; by its words only when the node gave none)
            const preflight = if (code) |n| n == -32002 else std.mem.startsWith(u8, why, "the RPC node refused: Transaction simulation failed");
            if (preflight) {
                try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .signature = sig_text, .text = try std.fmt.allocPrint(a, "{s} ({s})", .{ record.preflight_refused, why }) });
                return r.fail(a, "the transaction wasn't sent: {s}. The node's preflight check refused it, so it was never passed on: it isn't one of the day's moves, and the next run doesn't wait for it", .{why});
            }
            try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .signature = sig_text, .text = try std.fmt.allocPrint(a, "not sent: {s}", .{why}) });
            return r.fail(a, "the transaction wasn't sent: {s}", .{why});
        }
    }
    try r.rec(a, .{ .at = 0, .event = .sent, .action = m.action, .product = m.product, .mint = m.mint, .amount = amount, .signature = sig_text });
    // polled until confirm_s have gone by on the clock: a node slow to
    // answer costs at most one answer's own limit more, never confirm_s
    // times it (the runs' lock is held all along)
    const want_final = r.cfg.commitment == .finalized;
    const deadline = Io.Clock.awake.now(r.io).nanoseconds + @as(i96, r.confirm_s) * std.time.ns_per_s;
    while (true) {
        poll: {
            const st = r.node.getSignatureStatuses(a, &.{sig}) catch break :poll;
            if (st.len != 1) break :poll;
            const s = st[0] orelse break :poll;
            if (s.err) |err| {
                const why = try std.fmt.allocPrint(a, "failed on the chain: {s}", .{err});
                try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .signature = sig_text, .text = why });
                return r.fail(a, "transaction {s} {s}", .{ sig_text, why });
            }
            const c = s.confirmation orelse break :poll;
            if (c == .finalized or (c == .confirmed and !want_final)) {
                try r.rec(a, .{ .at = 0, .event = .confirmed, .product = m.product, .signature = sig_text });
                return .{ .how = .confirmed, .signature = sig_text, .text = try std.fmt.allocPrint(a, "{s}; {s}", .{ res.check_text, res.balance_text }) };
            }
        }
        if (Io.Clock.awake.now(r.io).nanoseconds + @as(i96, r.poll_ms) * std.time.ns_per_ms >= deadline) break;
        r.io.sleep(.fromMilliseconds(r.poll_ms), .awake) catch {};
    }
    return .{ .how = .expired, .signature = sig_text, .text = "" };
}

fn refuseCheck(r: *Runner, a: Allocator, m: alloc.Move, code: []const u8, comptime fmt: []const u8, args: anytype) Error {
    const why = try std.fmt.allocPrint(a, fmt, args);
    try r.rec(a, .{ .at = 0, .event = .check_refused, .product = m.product, .code = code, .text = why });
    return r.fail(a, "refused, not signed: {s}", .{why});
}

fn failStep(r: *Runner, a: Allocator, m: alloc.Move, comptime fmt: []const u8, args: anytype) Error {
    const why = try std.fmt.allocPrint(a, fmt, args);
    try r.rec(a, .{ .at = 0, .event = .failed, .product = m.product, .text = why });
    return r.fail(a, "{s}", .{why});
}

// ---- check ----

pub const Line = struct { ok: bool, text: []const u8 };

/// `yieldmcp check`: keygate, the wallet's address in it, one getBalance,
/// the main market's reserves, and the record; no transaction is asked for.
pub fn check(r: *Runner, a: Allocator) Error![]Line {
    var lines: std.ArrayList(Line) = .empty;
    const cfg = r.cfg;
    try lines.append(a, .{ .ok = true, .text = try std.fmt.allocPrint(a, "the file: goal {s}, autonomous = {s}, {d} token{s}, the record in {s}", .{ @tagName(cfg.rules.goal), if (cfg.autonomous) "yes" else "no", cfg.rules.tokens.len, if (cfg.rules.tokens.len == 1) "" else "s", cfg.log_path }) });
    switch (try r.signer.found(a)) {
        .ok => |what| try lines.append(a, .{ .ok = true, .text = try std.fmt.allocPrint(a, "keygate: {s}", .{what}) }),
        .failed => |why| try lines.append(a, .{ .ok = false, .text = why }),
    }
    // asked afresh: check says what keygate holds now
    r.wallet = null;
    const wallet: ?Pubkey = r.walletKey(a) catch |e| blk: {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try lines.append(a, .{ .ok = false, .text = r.why });
        break :blk null;
    };
    if (wallet) |w| {
        try lines.append(a, .{ .ok = true, .text = try std.fmt.allocPrint(a, "the wallet {s} in keygate: {f}", .{ cfg.wallet, w }) });
        if (r.node.getBalance(a, w)) |lam| {
            try lines.append(a, .{ .ok = true, .text = try std.fmt.allocPrint(a, "the RPC answered: the wallet has {s} SOL", .{try alloc.amountText(a, lam, 9)}) });
        } else |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try lines.append(a, .{ .ok = false, .text = try std.fmt.allocPrint(a, "the RPC: {s}", .{r.node.why()}) });
        }
    }
    if (r.api.reserves(a, cfg.rules.main_market)) |rs| {
        try lines.append(a, .{ .ok = rs.len > 0, .text = try std.fmt.allocPrint(a, "Kamino's API answered: {d} reserves in the main market", .{rs.len}) });
    } else |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try lines.append(a, .{ .ok = false, .text = try std.fmt.allocPrint(a, "Kamino's API: {s}", .{r.api.why}) });
    }
    if (r.loadBook(a)) |b| {
        try lines.append(a, .{ .ok = true, .text = try std.fmt.allocPrint(a, "the record: {d} runs, {d} transactions sent today (UTC){s}", .{ b.runs, b.moves_today, if (b.stopped) "; stopped (yield_start plans again)" else "" }) });
    } else |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try lines.append(a, .{ .ok = false, .text = r.why });
    }
    return lines.items;
}

// ---- tests ----

const tt = std.testing;
const sim_mod = @import("sim.zig");

/// A test key from a fixed seed; never a wallet's.
pub const test_seed: [32]u8 = blk: {
    var s: [32]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @intCast((i * 37 + 11) % 251);
    break :blk s;
};

/// An in-process signer for the tests only: main makes keygate's, and
/// nothing outside the tests makes this one.
const TestSigner = struct {
    seed: [32]u8 = test_seed,
    mode: enum { ok, refuse, fail, tamper, no_address } = .ok,
    /// Signatures asked for.
    asked: u32 = 0,
    /// When set, the record a stop is written to while the first signature
    /// is asked for: the owner's yield_stop from elsewhere during a run.
    stop_record: ?[]const u8 = null,
    /// When set, called while the first signature is asked for.
    on_first: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,

    fn signer(ts: *TestSigner) signer_mod.Signer {
        return .{ .ptr = ts, .vtable = &.{ .found = found, .address = address, .sign = sign } };
    }

    fn found(_: *anyopaque, _: Allocator) signer_mod.Error!signer_mod.Found {
        return .{ .ok = "the tests' signer" };
    }

    fn address(ptr: *anyopaque, _: Allocator) signer_mod.Error!signer_mod.Address {
        const ts: *TestSigner = @ptrCast(@alignCast(ptr));
        if (ts.mode == .no_address) return .{ .failed = "keygate (/no/keygate) can't be run: FileNotFound" };
        return .{ .ok = (sol.Keypair.fromSeed(ts.seed) catch unreachable).pubkey() };
    }

    fn sign(ptr: *anyopaque, a: Allocator, raw: []const u8, req: verify.Request) signer_mod.Error!signer_mod.Answer {
        const ts: *TestSigner = @ptrCast(@alignCast(ptr));
        _ = req;
        ts.asked += 1;
        if (ts.stop_record) |p| if (ts.asked == 1) {
            record.append(tt.io, p, record.line(a, .{ .at = 1, .event = .stop }) catch return .{ .failed = "out of memory" }) catch return .{ .failed = "the record couldn't be written" };
        };
        if (ts.on_first) |h| if (ts.asked == 1) h.f(h.ctx);
        switch (ts.mode) {
            .refuse => return .{ .refused = "the lending market 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF isn't in this wallet's markets" },
            .fail => return .{ .failed = "keygate didn't answer within 120 seconds" },
            else => {},
        }
        const copy = try a.dupe(u8, raw);
        var kp = sol.Keypair.fromSeed(ts.seed) catch unreachable;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&kp));
        const sig = sol.signTransaction(a, copy, kp) catch return .{ .failed = "the tests' signer couldn't sign it" };
        if (ts.mode == .tamper) copy[copy.len - 1] ^= 1;
        return .{ .signed = .{ .signature = sig, .raw = copy } };
    }
};

pub const Fx = struct {
    arena: std.heap.ArenaAllocator,
    sm: *sim_mod.Sim,
    cfg: config.Config,
    api: kamino.Client,
    node: rpc.Client,
    ts: TestSigner,
    r: Runner,
    dir: std.testing.TmpDir,

    pub fn init(fx: *Fx, extra: []const u8) !void {
        fx.arena = .init(tt.allocator);
        const a = fx.arena.allocator();
        fx.sm = try sim_mod.start(std.heap.page_allocator, tt.io, .{});
        fx.dir = tt.tmpDir(.{});
        const root = try fx.dir.dir.realPathFileAlloc(tt.io, ".", a);
        const text = try std.fmt.allocPrint(a,
            \\[wallet]
            \\wallet = yield
            \\[solana]
            \\rpc = http://127.0.0.1:{d}/rpc
            \\[kamino]
            \\api = http://127.0.0.1:{d}
            \\[goal]
            \\tokens = EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v
            \\{s}
            \\[record]
            \\log = {s}/yield.jsonl
            \\
        , .{ fx.sm.port, fx.sm.port, extra, root });
        var d: config.Diag = .{};
        fx.cfg = config.parse(a, text, &d) catch |e| {
            std.debug.print("config line {d}: {s}\n", .{ d.line, d.what });
            return e;
        };
        fx.api = try kamino.Client.init(tt.allocator, tt.io, fx.cfg.api);
        fx.node = try rpc.Client.init(tt.allocator, tt.io, fx.cfg.rpc);
        fx.ts = .{};
        fx.r = .{ .gpa = tt.allocator, .io = tt.io, .cfg = &fx.cfg, .api = &fx.api, .node = &fx.node, .signer = fx.ts.signer(), .fixed_now = 1_797_033_600 + 3600, .poll_ms = 10, .confirm_s = 1 };
    }

    pub fn deinit(fx: *Fx) void {
        fx.api.deinit();
        fx.node.deinit();
        fx.dir.cleanup();
        fx.arena.deinit();
    }

    pub fn wallet(_: *Fx) Pubkey {
        return (sol.Keypair.fromSeed(test_seed) catch unreachable).pubkey();
    }

    pub fn recordText(fx: *Fx) ![]const u8 {
        return fx.dir.dir.readFileAlloc(tt.io, "yield.jsonl", fx.arena.allocator(), .limited(1 << 24)) catch |e| if (e == error.FileNotFound) "" else return e;
    }
};

fn expectIn(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("\n--- wanted ---\n{s}\n--- in ---\n{s}\n", .{ want, text });
        return error.TestExpectedIn;
    }
}

test "an_autonomous_run_moves_and_records_every_step" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const out = try run(&fx.r, a);
    // half of the 10,000 USDC into the one main-market USDC reserve
    try tt.expectEqual(@as(usize, 1), out.steps.len);
    try tt.expect(out.steps[0].ok and out.halted == null);
    try tt.expectEqual(@as(u64, 5_000_000_000), fx.sm.holds(fx.wallet(), "usdc-main"));
    const rec_text = try fx.recordText();
    for ([_][]const u8{ "\"event\":\"plan\"", "\"event\":\"move_asked\"", "\"event\":\"built\"", "\"event\":\"check_passed\"", "\"event\":\"simulated\"", "\"event\":\"sent\"", "\"event\":\"confirmed\"" }) |ev| try expectIn(rec_text, ev);
    // the next run: nothing to move
    const again = try run(&fx.r, a);
    try tt.expectEqual(@as(usize, 0), again.plan.?.moves.len);
}

test "a_bad_transaction_is_refused_and_nothing_is_sent" {
    const faults = [_]struct { f: sim_mod.Fault, code: []const u8 }{
        .{ .f = .extra_program, .code = "is not allowed" },
        .{ .f = .token_transfer, .code = "Transfer" },
        .{ .f = .second_signer, .code = "signatures are required" },
        .{ .f = .other_market, .code = "the lending market is" },
        .{ .f = .cu_price, .code = "compute-unit price" },
        .{ .f = .wallet_remaining, .code = "where it has no business" },
        .{ .f = .sim_more, .code = "the simulation shows" },
    };
    for (faults) |c| {
        var fx: Fx = undefined;
        try fx.init("goal = lower_risk\nautonomous = yes");
        defer fx.deinit();
        fx.sm.setFault(c.f);
        const out = try run(&fx.r, fx.arena.allocator());
        try tt.expect(out.halted != null);
        try expectIn(out.halted.?, c.code);
        try tt.expectEqual(@as(u32, 0), fx.sm.counts().sent);
        try expectIn(try fx.recordText(), "\"event\":\"check_refused\"");
    }
}

test "kamino_refusing_an_oracle_is_recorded_with_its_code" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    fx.sm.setFault(.oracle);
    const a = fx.arena.allocator();
    for (0..3) |_| {
        const out = try run(&fx.r, a);
        try expectIn(out.halted.?, "ORACLE_PRICE_UNAVAILABLE");
    }
    try expectIn(try fx.recordText(), "\"event\":\"kamino_refused\",\"product\":\"");
    // three runs in a row: the product is now unsafe and nothing is planned into it
    fx.sm.setFault(.none);
    const p = (try look(&fx.r, a)).plan.?;
    try tt.expectEqual(@as(usize, 0), p.moves.len);
    var found = false;
    for (p.left_out) |x| if (std.mem.indexOf(u8, x.reason, "oracle 3 runs in a row") != null) {
        found = true;
    };
    try tt.expect(found);
}

test "send_fails_and_never_confirmed_stop_the_run" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    fx.sm.setFault(.send_fails);
    const out = try run(&fx.r, a);
    try expectIn(out.halted.?, "wasn't sent");
    // no status for it is no proof the node didn't take it: a second run,
    // an accept or a stop at once moves nothing
    fx.sm.setFault(.none);
    try tt.expectError(error.Failed, run(&fx.r, a));
    try expectIn(fx.r.why, "the record shows it neither confirmed nor failed: it may still land");
    try tt.expectError(error.Failed, accept(&fx.r, a, "0123abcd"));
    try expectIn(fx.r.why, "may still land");
    try tt.expectEqual(@as(u32, 1), fx.ts.asked);
    try expectIn(try fx.recordText(), "\"event\":\"signed\"");
    fx.sm.pass(300);
    fx.r.fixed_now.? += record.settle_s + 1;
    fx.sm.setFault(.never_confirmed);
    const out2 = try run(&fx.r, a);
    try expectIn(out2.halted.?, "was not confirmed within 1 seconds. It may still land until its blockhash expires, so it isn't asked for again");
    // asked once, sent once: never a second transaction for the same move
    try tt.expectEqual(@as(u32, 2), fx.ts.asked);
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, try fx.recordText(), "\"event\":\"sent\""));
    try tt.expectEqual(@as(usize, 2), std.mem.count(u8, try fx.recordText(), "\"event\":\"signed\""));
    try tt.expectEqual(@as(u32, 0), fx.sm.counts().applied);
    // the next run, and an accept, wait while it may still land
    fx.sm.setFault(.none);
    try tt.expectError(error.Failed, run(&fx.r, a));
    try expectIn(fx.r.why, "the record shows it neither confirmed nor failed: it may still land");
    try tt.expectEqual(@as(u32, 2), fx.ts.asked);
    fx.r.fixed_now.? += record.settle_s - 1;
    try tt.expectError(error.Failed, run(&fx.r, a));
    try tt.expectError(error.Failed, accept(&fx.r, a, "0123abcd"));
    try expectIn(fx.r.why, "may still land");
    // (a clock set back is no proof of time gone by)
    fx.r.fixed_now.? -= record.settle_s;
    try tt.expectError(error.Failed, run(&fx.r, a));
    // after it, the wallet is read again and the run moves
    // (on the chain the blockhash it had has long expired)
    fx.sm.pass(300);
    fx.r.fixed_now.? += record.settle_s + 1;
    const out3 = try run(&fx.r, a);
    try tt.expect(out3.halted == null and out3.steps.len == 1 and out3.steps[0].ok);
}

test "a_transaction_signed_and_never_recorded_further_holds_runs_and_stops" {
    var fx: Fx = undefined;
    try fx.init("goal = higher_yield\nautonomous = yes\nmax_share = 50%");
    defer fx.deinit();
    const a = fx.arena.allocator();
    try tt.expect(fx.sm.change("usdc-prime", .{ .apy = 0.06 }));
    const first = try run(&fx.r, a);
    try tt.expect(first.halted == null and first.steps.len > 0);
    const asked = fx.ts.asked;
    const sent = fx.sm.counts().sent;
    // the process died after recording the signed transaction, while
    // sending it: the record has no word of the send
    try record.append(tt.io, fx.cfg.log_path, try record.line(a, .{ .at = fx.r.fixed_now.? + 10, .event = .signed, .product = "P", .signature = "5hSignedNotRecordedFurther" }));
    fx.r.fixed_now.? += 20;
    try tt.expectError(error.Failed, run(&fx.r, a));
    try expectIn(fx.r.why, "transaction 5hSignedNotRecordedFurther");
    try expectIn(fx.r.why, "the record shows it neither confirmed nor failed: it may still land");
    // a stop is recorded and in force, and withdraws nothing yet
    const s = try stop(&fx.r, a);
    try tt.expect(s.stopped);
    try expectIn(s.halted.?, "may still land");
    try expectIn(s.halted.?, "The stop is in force");
    try tt.expect((try fx.r.loadBook(a)).stopped);
    try tt.expectEqual(asked, fx.ts.asked);
    try tt.expectEqual(sent, fx.sm.counts().sent);
    try tt.expect(fx.sm.holds(fx.wallet(), "usdc-prime") > 0);
    // after the window, the stop withdraws everything
    fx.sm.pass(300);
    fx.r.fixed_now.? += record.settle_s;
    const s2 = try stop(&fx.r, a);
    try tt.expect(s2.halted == null);
    try tt.expectEqual(@as(u64, 0), fx.sm.holds(fx.wallet(), "usdc-prime"));
}

test "two_runs_never_move_at_once_and_a_stop_ends_a_run_before_its_next_move" {
    var fx: Fx = undefined;
    try fx.init("goal = higher_yield\nautonomous = yes\nmax_share = 50%");
    defer fx.deinit();
    const a = fx.arena.allocator();
    try tt.expect(fx.sm.change("usdc-prime", .{ .apy = 0.06 }));
    // another run, accept or stop holds the lock: nothing is asked, nothing sent
    {
        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{fx.cfg.log_path});
        var other = try std.Io.Dir.cwd().createFile(tt.io, lock_path, .{ .truncate = false, .lock = .exclusive });
        defer other.close(tt.io);
        try tt.expectError(error.Failed, run(&fx.r, a));
        try expectIn(fx.r.why, "another run, accept or stop is moving money now");
        try tt.expectError(error.Failed, accept(&fx.r, a, "0123abcd"));
        try expectIn(fx.r.why, "another run, accept or stop is moving money now");
        try tt.expectEqual(@as(u32, 0), fx.ts.asked);
        try tt.expectEqual(@as(u32, 0), fx.sm.counts().sent);
    }
    // a stop recorded while a run signs its first move: the second is not made
    fx.ts.stop_record = fx.cfg.log_path;
    const out = try run(&fx.r, a);
    try tt.expect(out.plan.?.moves.len >= 2);
    try tt.expectEqual(@as(u32, 1), fx.ts.asked);
    try tt.expectEqual(@as(usize, 1), out.steps.len);
    try expectIn(out.halted.?, "yield_stop was called during the run");
    try tt.expect((try fx.r.loadBook(a)).stopped);
}

test "a_proposal_waits_for_accept_and_is_accepted_once_within_the_hour" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const out = try run(&fx.r, a);
    const id = out.proposal.?;
    try tt.expectEqual(@as(u32, 0), fx.sm.counts().sent);
    // too late
    fx.r.fixed_now.? += proposal_life_s;
    try tt.expectError(error.Failed, accept(&fx.r, a, id));
    try expectIn(fx.r.why, "60 minutes");
    fx.r.fixed_now.? -= proposal_life_s - 60;
    try tt.expectError(error.Failed, accept(&fx.r, a, "00000000"));
    try expectIn(fx.r.why, "no proposal 00000000");
    const done = try accept(&fx.r, a, id);
    try tt.expect(done.steps.len == 1 and done.steps[0].ok);
    try tt.expectEqual(@as(u64, 5_000_000_000), fx.sm.holds(fx.wallet(), "usdc-main"));
    try tt.expectError(error.Failed, accept(&fx.r, a, id));
    try expectIn(fx.r.why, "accepted already");
}

test "a_proposal_under_other_limits_is_not_accepted" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const id = (try run(&fx.r, a)).proposal.?;
    fx.cfg.rules.max_share = 0.4;
    try tt.expectError(error.Failed, accept(&fx.r, a, id));
    try expectIn(fx.r.why, "other limits");
}

test "stop_brings_everything_back_and_nothing_is_planned_until_start" {
    var fx: Fx = undefined;
    try fx.init("goal = higher_yield\nautonomous = yes\nmax_share = 50%");
    defer fx.deinit();
    const a = fx.arena.allocator();
    try tt.expect(fx.sm.change("usdc-prime", .{ .apy = 0.06 }));
    const out = try run(&fx.r, a);
    try tt.expect(out.halted == null);
    try tt.expect(fx.sm.holds(fx.wallet(), "usdc-prime") > 0);
    const s = try stop(&fx.r, a);
    try tt.expect(s.halted == null);
    try tt.expectEqual(@as(u64, 0), fx.sm.holds(fx.wallet(), "usdc-prime"));
    try tt.expectEqual(@as(u64, 0), fx.sm.holds(fx.wallet(), "usdc-main"));
    // (a vault's shares are worth a little less than what went in: rounding)
    try tt.expect(fx.sm.holds(fx.wallet(), "usdc") >= 9_999_999_990);
    try tt.expect((try run(&fx.r, a)).stopped);
    try tt.expect(try start(&fx.r, a));
    try tt.expect(!(try run(&fx.r, a)).stopped);
}

test "a_stop_noted_early_and_undone_by_a_start_is_recorded_again_by_its_call" {
    var fx: Fx = undefined;
    try fx.init("goal = higher_yield\nautonomous = yes\nmax_share = 50%");
    defer fx.deinit();
    const a = fx.arena.allocator();
    // the stop noted as it arrived, then a start answered before its call
    try noteStop(fx.r.io, fx.r.cfg.log_path, fx.r.now());
    _ = try start(&fx.r, a);
    const s = try stopNoted(&fx.r, a, true);
    try tt.expect(s.stopped);
    // the record ends on a stop: the next run plans nothing
    try tt.expect((try run(&fx.r, a)).stopped);
    try tt.expectEqual(@as(usize, 2), std.mem.count(u8, try fx.recordText(), "\"event\":\"stop\""));
}

test "the_key_appears_nowhere_after_a_whole_run" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const out = try run(&fx.r, a);
    try tt.expect(out.steps.len == 1 and out.steps[0].ok);
    _ = try stop(&fx.r, a);
    var seen: std.ArrayList(u8) = .empty;
    try seen.appendSlice(a, try fx.recordText());
    for (out.steps) |s| try seen.appendSlice(a, s.text);
    for (try check(&fx.r, a)) |l| try seen.appendSlice(a, l.text);
    try expectNoKey(a, seen.items);
    // the public address is there
    try expectIn(seen.items, try b58(a, fx.wallet()));
}

/// Fails when `text` holds the test key in any form it is written in.
pub fn expectNoKey(a: Allocator, text: []const u8) !void {
    const seed = test_seed;
    const kp = try sol.Keypair.fromSeed(seed);
    const secret = seed ++ kp.pubkey().bytes;
    var buf: [sol.base58_max_bytes * 2]u8 = undefined;
    const E = std.base64.standard.Encoder;
    var b64s: [128]u8 = undefined;
    var b64l: [128]u8 = undefined;
    const hex_lower = std.fmt.bytesToHex(seed, .lower);
    const hex_upper = std.fmt.bytesToHex(seed, .upper);
    const hex_secret = std.fmt.bytesToHex(secret, .lower);
    const forms = [_][]const u8{
        try a.dupe(u8, try sol.base58Encode(&buf, &seed)),
        try a.dupe(u8, try sol.base58Encode(&buf, &secret)),
        &hex_lower,
        &hex_upper,
        &hex_secret,
        try std.fmt.allocPrint(a, "{any}", .{seed}),
        try std.fmt.allocPrint(a, "{any}", .{secret}),
        E.encode(&b64s, &seed),
        E.encode(&b64l, &secret),
        &seed,
    };
    for (forms) |f| if (std.mem.indexOf(u8, text, f) != null) return error.KeyFound;
    // nor any 12-byte piece of the seed, in hex, raw or as a list of numbers
    const hex = hex_lower;
    var i: usize = 0;
    while (i + 12 <= seed.len) : (i += 1) {
        if (std.mem.indexOf(u8, text, hex[2 * i .. 2 * i + 24]) != null) return error.KeyFound;
        if (std.mem.indexOf(u8, text, seed[i .. i + 12]) != null) return error.KeyFound;
        var list: std.ArrayList(u8) = .empty;
        for (seed[i .. i + 12], 0..) |b, j| try list.print(a, "{s}{d}", .{ if (j > 0) "," else "", b });
        if (std.mem.indexOf(u8, text, list.items) != null) return error.KeyFound;
    }
}

test "a_stop_is_in_force_even_when_nothing_can_be_read" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    fx.ts.mode = .no_address;
    const out = try stop(&fx.r, a);
    try tt.expect(out.stopped and out.plan == null);
    try expectIn(out.halted.?, "keygate (/no/keygate) can't be run");
    try tt.expect((try fx.r.loadBook(a)).stopped);
}

test "keygate_refusing_or_failing_stops_the_run_and_nothing_is_sent" {
    for ([_]@TypeOf(@as(TestSigner, .{}).mode){ .refuse, .fail, .tamper }) |mode| {
        var fx: Fx = undefined;
        try fx.init("goal = lower_risk\nautonomous = yes");
        defer fx.deinit();
        fx.ts.mode = mode;
        const out = try run(&fx.r, fx.arena.allocator());
        try tt.expectEqual(@as(u32, 1), fx.ts.asked);
        try tt.expectEqual(@as(u32, 0), fx.sm.counts().sent);
        const rec_text = try fx.recordText();
        // yieldmcp's own checks passed before it asked
        try expectIn(rec_text, "\"event\":\"check_passed\"");
        try expectIn(rec_text, "\"event\":\"simulated\"");
        switch (mode) {
            .refuse => {
                try expectIn(out.halted.?, "keygate refused to sign it");
                try expectIn(out.halted.?, "isn't in this wallet's markets");
                try expectIn(rec_text, "\"event\":\"check_refused\",\"product\":\"");
                try expectIn(rec_text, "\"code\":\"keygate\"");
            },
            .fail => try expectIn(out.halted.?, "keygate didn't answer"),
            .tamper => try expectIn(out.halted.?, "isn't the one asked about"),
            else => unreachable,
        }
    }
}

test "check_says_whether_keygate_answers_and_the_wallets_address" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk");
    defer fx.deinit();
    const a = fx.arena.allocator();
    var all: std.ArrayList(u8) = .empty;
    for (try check(&fx.r, a)) |l| try all.print(a, "{s} {s}\n", .{ if (l.ok) "ok" else "PROBLEM", l.text });
    try expectIn(all.items, "ok keygate: the tests' signer");
    try expectIn(all.items, try std.fmt.allocPrint(a, "ok the wallet yield in keygate: {f}", .{fx.wallet()}));
    fx.ts.mode = .no_address;
    all.clearRetainingCapacity();
    for (try check(&fx.r, a)) |l| try all.print(a, "{s} {s}\n", .{ if (l.ok) "ok" else "PROBLEM", l.text });
    try expectIn(all.items, "PROBLEM keygate (/no/keygate) can't be run");
}

test "proposal_ids_and_limit_prints" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const l1 = try limitsPrint(a, &fx.cfg);
    try tt.expectEqual(@as(usize, 16), l1.len);
    fx.cfg.rent_cap_lamports += 1;
    try tt.expect(!eql(l1, try limitsPrint(a, &fx.cfg)));
    const m: alloc.Move = .{ .action = .deposit, .why = .idle, .kind = .reserve, .product = "P", .market = "M", .mint = "X", .amount = 5, .value_usd = 5, .reason = "r" };
    var m2 = m;
    m2.reason = "another reason, the same move";
    const id = try proposalId(a, &.{m}, l1);
    try tt.expectEqual(@as(usize, 8), id.len);
    try tt.expectEqualStrings(id, try proposalId(a, &.{m2}, l1));
    m2.amount = 6;
    try tt.expect(!eql(id, try proposalId(a, &.{m2}, l1)));
    // read back from a plan line
    const p: alloc.Plan = .{ .now_s = 100, .goal = .lower_risk, .moves = @constCast(&[_]alloc.Move{m}), .ranked = &.{}, .left_out = &.{}, .deferred = &.{}, .notes = &.{} };
    const text = try std.mem.concat(a, u8, &.{ try planLine(a, p, .{ .proposal = id, .limits = l1 }), try planLine(a, p, .{ .accepts = id, .limits = l1 }) });
    const got = (try findProposal(a, text, id)).?;
    try tt.expect(got.accepted and got.at == 100 and got.moves.len == 1 and got.moves[0].amount == 5);
    try tt.expectEqualStrings("P", got.moves[0].product);
    try tt.expect(try findProposal(a, text, "deadbeef") == null);
    try tt.expectError(error.BadProposal, findProposal(a, "{\"at\":1,\"event\":\"plan\",\"proposal\":\"abcd1234\",\"moves\":[{\"action\":\"teleport\"}]}", "abcd1234"));
    // the fee estimate and the cap the balance check gets
    try tt.expectEqual(@as(u64, 5_000 + 40_000), feeEstimate(&fx.cfg));
    // a price too high to count is the most there is, not a small number
    var huge = fx.cfg;
    huge.max_priority_microlamports = std.math.maxInt(u64);
    try tt.expectEqual(@as(u64, std.math.maxInt(u64) / 1_000_000 + 5_000), feeEstimate(&huge));
    huge.max_priority_microlamports = 1 << 62;
    try tt.expectEqual(@as(u64, std.math.maxInt(u64) / 1_000_000 + 5_000), feeEstimate(&huge));
}

test "confirmation_waits_confirm_s_on_the_clock_however_slow_the_node" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    // each status answer takes 300 ms: counting polls (confirm_s * 1000 /
    // poll_ms of them, 100 here) would wait 30 seconds
    fx.sm.setFault(.slow_status);
    const t0 = Io.Clock.awake.now(tt.io).nanoseconds;
    const out = try run(&fx.r, a);
    const ms = @divFloor(Io.Clock.awake.now(tt.io).nanoseconds - t0, std.time.ns_per_ms);
    try expectIn(out.halted.?, "was not confirmed within 1 seconds");
    try tt.expect(ms < 5_000);
}

test "a_transaction_the_nodes_preflight_refused_holds_nothing" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    fx.sm.setFault(.preflight_fails);
    const out = try run(&fx.r, a);
    try expectIn(out.halted.?, "wasn't sent: the RPC node refused: Transaction simulation failed");
    try expectIn(out.halted.?, "it isn't one of the day's moves, and the next run doesn't wait for it");
    try tt.expectEqual(@as(u32, 0), (try fx.r.loadBook(a)).moves_today);
    // the next run moves at once
    fx.sm.setFault(.none);
    const again = try run(&fx.r, a);
    try tt.expect(again.halted == null and again.steps.len == 1 and again.steps[0].ok);
    try tt.expectEqual(@as(u32, 1), (try fx.r.loadBook(a)).moves_today);
}

test "a_preflight_refusal_is_known_by_its_code_not_its_words" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    // -32002 in other words: settled, not one of the day's moves
    fx.sm.setFault(.preflight_fails_worded);
    const out = try run(&fx.r, a);
    try expectIn(out.halted.?, "it isn't one of the day's moves, and the next run doesn't wait for it");
    const b = try fx.r.loadBook(a);
    try tt.expectEqual(@as(u32, 0), b.moves_today);
    try tt.expect(b.unsettled_at == null);
    // a preflight's words with another code: no proof, so it holds
    var fx2: Fx = undefined;
    try fx2.init("goal = lower_risk\nautonomous = yes");
    defer fx2.deinit();
    const a2 = fx2.arena.allocator();
    fx2.sm.setFault(.simulation_words_other_code);
    const out2 = try run(&fx2.r, a2);
    try tt.expect(std.mem.indexOf(u8, out2.halted.?, "isn't one of the day's moves") == null);
    try tt.expect((try fx2.r.loadBook(a2)).unsettled_at != null);
}

test "a_signed_line_ahead_of_the_clock_says_so" {
    var fx: Fx = undefined;
    try fx.init("goal = lower_risk\nautonomous = yes");
    defer fx.deinit();
    const a = fx.arena.allocator();
    const at = fx.r.fixed_now.? + 3600;
    try record.append(tt.io, fx.cfg.log_path, try record.line(a, .{ .at = at, .event = .signed, .product = "P", .signature = "5hAheadOfTheClock" }));
    try tt.expectError(error.Failed, run(&fx.r, a));
    try expectIn(fx.r.why, "transaction 5hAheadOfTheClock was signed to be sent at");
    try expectIn(fx.r.why, "3600 seconds after this computer's clock now");
    try expectIn(fx.r.why, try std.fmt.allocPrint(a, "nothing is moved until this clock reads {d}", .{at + record.settle_s}));
    try tt.expectEqual(@as(u32, 0), fx.ts.asked);
}
