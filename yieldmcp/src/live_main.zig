//! yieldmcp-live: the one check against the real thing that moves nothing.
//! It reads Kamino's main market and its Earn vaults, asks Kamino's API for
//! unsigned deposit and withdraw transactions for a fresh address that holds
//! nothing (its key is made here and forgotten), loads their lookup tables
//! over a public RPC, and runs yieldmcp's checks on them. It signs nothing
//! and sends nothing. What it shows: whether Kamino's real transactions pass.
const std = @import("std");
const kamino = @import("kamino.zig");
const rpc = @import("wallet").rpc;
const sol = @import("wallet").solana;
const verify = @import("wallet").verify;

const main_market = "7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const env = init.environ_map;
    const api_url = env.get("YIELD_LIVE_API") orelse "https://api.kamino.finance";
    const rpc_url = env.get("YIELD_LIVE_RPC") orelse "https://api.mainnet-beta.solana.com";
    const symbol = env.get("YIELD_LIVE_TOKEN") orelse "USDC";

    // a fresh address with nothing in it; the seed is dropped at once
    var seed: [32]u8 = undefined;
    io.random(&seed);
    const kp = try sol.Keypair.fromSeed(seed);
    @memset(&seed, 0);
    const wallet = kp.pubkey();
    var wbuf: [sol.Pubkey.max_text]u8 = undefined;
    const wallet_text = wallet.toBase58(&wbuf);
    say("an empty address made for this check: {s}", .{wallet_text});

    var api = try kamino.Client.init(init.gpa, io, api_url);
    defer api.deinit();
    var node = try rpc.Client.init(init.gpa, io, rpc_url);
    defer node.deinit();

    var failed: u32 = 0;

    // the market's reserve for the token
    const reserves = api.reserves(a, main_market) catch {
        say("not ok - reserves of the main market: {s}", .{api.why});
        return 1;
    };
    say("ok - {d} reserves in the main market", .{reserves.len});
    var reserve: ?kamino.Reserve = null;
    for (reserves) |r| if (std.mem.eql(u8, r.symbol, symbol)) {
        reserve = r;
    };
    const rs = reserve orelse {
        say("not ok - no {s} reserve in the main market", .{symbol});
        return 1;
    };
    say("    {s} reserve {s}: supply APY {d:.4}, utilization {d:.3}, supplied USD {d:.0}", .{ rs.symbol, rs.address, rs.supply_apy, rs.utilization, rs.supply_usd });
    const decimals: u8 = if (std.mem.eql(u8, symbol, "SOL")) 9 else 6;

    // a vault for the same token: the one with the most available
    const vaults = api.vaults(a) catch {
        say("not ok - Earn vaults: {s}", .{api.why});
        return 1;
    };
    say("ok - {d} Earn vaults", .{vaults.len});
    var vault: ?kamino.Vault = null;
    var best: u128 = 0;
    for (vaults) |v| if (std.mem.eql(u8, v.mint, rs.mint)) {
        const avail = kamino.parseScaled(v.token_available, 0) catch 0;
        if (vault == null or avail > best) {
            vault = v;
            best = avail;
        }
    };

    const mint = try sol.Pubkey.parse(rs.mint);
    const max_cu_price: u64 = 1_000_000;
    const rent_cap: u64 = 20_000_000;

    // klend deposit of 1 token
    {
        const body = try kamino.klendBody(a, wallet_text, main_market, rs.address, std.math.pow(u64, 10, decimals), decimals);
        failed += try probe(a, init.gpa, &api, &node, "/ktx/klend/deposit", body, .{
            .kind = .klend_deposit,
            .wallet = wallet,
            .market = try sol.Pubkey.parse(main_market),
            .reserve = try sol.Pubkey.parse(rs.address),
            .mint = mint,
            .amount = std.math.pow(u64, 10, decimals),
            .max_cu_price = max_cu_price,
            .rent_cap = rent_cap,
        });
    }
    // klend withdraw of 1 token (the empty address has no obligation: Kamino may refuse)
    {
        const body = try kamino.klendBody(a, wallet_text, main_market, rs.address, std.math.pow(u64, 10, decimals), decimals);
        failed += try probe(a, init.gpa, &api, &node, "/ktx/klend/withdraw", body, .{
            .kind = .klend_withdraw,
            .wallet = wallet,
            .market = try sol.Pubkey.parse(main_market),
            .reserve = try sol.Pubkey.parse(rs.address),
            .mint = mint,
            .amount = std.math.pow(u64, 10, decimals),
            .max_cu_price = max_cu_price,
            .rent_cap = rent_cap,
        });
    }
    if (vault) |v| {
        say("    {s} vault {s} ({s})", .{ symbol, v.address, v.name });
        const body = try kamino.kvaultDepositBody(a, wallet_text, v.address, std.math.pow(u64, 10, decimals), decimals);
        failed += try probe(a, init.gpa, &api, &node, "/ktx/kvault/deposit", body, .{
            .kind = .kvault_deposit,
            .wallet = wallet,
            .vault = try sol.Pubkey.parse(v.address),
            .shares_mint = try sol.Pubkey.parse(v.shares_mint),
            .mint = mint,
            .amount = std.math.pow(u64, 10, decimals),
            .max_cu_price = max_cu_price,
            .rent_cap = rent_cap,
        });
        // "all": the amount is a decimal Kamino multiplies by 10^decimals, so
        // u64 max is written with the decimal point; for an address holding
        // no shares Kamino withdraws u64 max shares (seen 2026-12-17)
        const wbody = try kamino.kvaultWithdrawBody(a, wallet_text, v.address, "18446744073709.551615");
        failed += try probe(a, init.gpa, &api, &node, "/ktx/kvault/withdraw", wbody, .{
            .kind = .kvault_withdraw,
            .wallet = wallet,
            .vault = try sol.Pubkey.parse(v.address),
            .shares_mint = try sol.Pubkey.parse(v.shares_mint),
            .mint = mint,
            .amount = std.math.maxInt(u64),
            .max_cu_price = max_cu_price,
            .rent_cap = rent_cap,
        });
    } else say("# no {s} Earn vault found", .{symbol});

    say("{d} refused by the checks (a refusal by Kamino is not counted)", .{failed});
    return if (failed == 0) 0 else 1;
}

/// One transaction asked of Kamino, decoded, its tables loaded, checked.
/// 1 when yieldmcp's checks refuse it.
fn probe(a: std.mem.Allocator, gpa: std.mem.Allocator, api: *kamino.Client, node: *rpc.Client, path: []const u8, body: []const u8, req: verify.Request) !u32 {
    say("{s}", .{path});
    const b64 = api.transaction(a, path, body) catch {
        say("#   Kamino did not build it: {s}", .{api.why});
        return 0;
    };
    const D = std.base64.standard.Decoder;
    const raw = try a.alloc(u8, try D.calcSizeForSlice(b64));
    try D.decode(raw, b64);
    const tx = sol.decodeTransaction(gpa, raw) catch |e| {
        say("not ok - it did not decode: {s}", .{@errorName(e)});
        return 1;
    };
    defer tx.deinit(gpa);
    const m = tx.message;
    say("    {d} bytes, {s}, {d} static keys, {d} lookup tables, {d} instructions", .{ raw.len, @tagName(m.version), m.account_keys.len, m.lookups.len, m.instructions.len });

    var keys: std.ArrayList(sol.Pubkey) = .empty;
    for (m.lookups) |l| try keys.append(a, l.table);
    var refs: std.ArrayList(sol.TableRef) = .empty;
    if (keys.items.len > 0) {
        const infos = node.getMultipleAccounts(a, keys.items) catch {
            say("not ok - the lookup tables could not be read: {s}", .{node.why()});
            return 1;
        };
        for (keys.items, infos) |k, info| {
            const i = info orelse {
                say("not ok - a lookup table does not exist", .{});
                return 1;
            };
            const table = sol.parseLookupTable(i.data) catch {
                say("not ok - an account named as a lookup table is not one", .{});
                return 1;
            };
            try refs.append(a, .{ .key = k, .table = table });
        }
    }
    const accounts = sol.resolveAccounts(gpa, m, refs.items) catch |e| {
        say("not ok - the accounts did not resolve: {s}", .{@errorName(e)});
        return 1;
    };
    defer gpa.free(accounts);
    for (m.instructions, 0..) |ix, i| {
        var pb: [sol.Pubkey.max_text]u8 = undefined;
        const prog = accounts[ix.program_id_index].key.toBase58(&pb);
        var disc: [16]u8 = undefined;
        const head = if (ix.data.len >= 8) std.fmt.bufPrint(&disc, "{x}", .{ix.data[0..8].*}) catch "" else std.fmt.bufPrint(&disc, "{x}", .{ix.data}) catch "";
        say("    [{d}] {s} {d} accounts, data {d} bytes, starts {s}", .{ i, prog, ix.accounts.len, ix.data.len, head });
    }
    const v = verify.check(tx, accounts, req);
    if (v.ok) {
        say("ok - {s} passes the checks: {s}", .{ req.kind.label(), v.text() });
        // what the node's simulation answers carry (the empty address holds
        // nothing, so the simulation itself is expected to fail); keygate
        // signs nothing without the four balance lists
        if (node.simulateTransaction(a, raw, &.{})) |sim| {
            say("    simulated: err {s}; preBalances {s}, postBalances {s}, preTokenBalances {s}, postTokenBalances {s}", .{
                sim.err orelse "none",
                if (sim.pre_balances) |l| (if (l.len > 0) "given" else "empty") else "missing or empty",
                if (sim.post_balances) |l| (if (l.len > 0) "given" else "empty") else "missing or empty",
                if (sim.pre_token_balances) |l| (if (l.len > 0) "given" else "empty") else "missing",
                if (sim.post_token_balances) |l| (if (l.len > 0) "given" else "empty") else "missing",
            });
        } else |_| say("#   the simulation couldn't be made: {s}", .{node.why()});
        return 0;
    }
    say("not ok - {s} refused: {s}", .{ req.kind.label(), v.text() });
    return 1;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}
