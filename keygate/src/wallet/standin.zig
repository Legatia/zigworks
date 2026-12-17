//! A stand-in Solana RPC on 127.0.0.1, and the transactions it knows, for
//! the tests of txcheck and keygate's `wallet sign` and for keygate's smoke
//! (`keygate-standin`). Nothing here touches a real network or a real key.
//!
//! The transactions are built with this module's encoder in the shapes of
//! yieldmcp's stand-in, which follows what Kamino's real API gave on
//! 2026-12-17: a lending deposit or withdrawal on the main market, an Earn
//! vault deposit or withdrawal, every non-signer account loaded from one
//! lookup table. `Fault` makes one bad in a way the checks must refuse.
//!
//! The RPC answers getMultipleAccounts (the lookup tables: one good, one
//! owned by another program, one being deactivated; and the USDC and vault
//! share accounts of every wallet it has simulated for) and
//! simulateTransaction (the wallet's USDC, vault shares and SOL before and
//! after the move, and the accounts asked for as they would be after it).
//! A transaction's compute-unit limit picks a misbehaving simulation: see
//! `SimFault`.
//!
//! For the smoke, `GET /tx?kind=K&wallet=W[&fault=F][&amount=N]` answers a
//! request for `keygate wallet sign` (signreq.zig) with such a transaction.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sol = @import("solana.zig");
const sock = @import("sock.zig");
const jv = @import("jv.zig");
const verify = @import("verify.zig");
const signreq = @import("signreq.zig");
const Pubkey = sol.Pubkey;

pub const usdc_mint = Pubkey.comptimeParse("EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v");
pub const main_market = Pubkey.comptimeParse("7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF");

/// A made-up address: sha256 of a name. It belongs to nobody.
pub fn made(name: []const u8) Pubkey {
    @setEvalBranchQuota(100_000);
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &h, .{});
    return .{ .bytes = h };
}

fn sub(base: Pubkey, tag: []const u8) Pubkey {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(&base.bytes);
    h.update(tag);
    var out: [32]u8 = undefined;
    h.final(&out);
    return .{ .bytes = out };
}

pub const other_market = made("keygate-standin another market");
pub const reserve = made("keygate-standin reserve usdc-main");
pub const vault = made("keygate-standin vault usdc");
pub const shares_mint = made("keygate-standin shares usdc");
pub const other_vault = made("keygate-standin another vault");
pub const table = made("keygate-standin lookup table");
pub const foreign_table = made("keygate-standin table owned by another program");
pub const old_table = made("keygate-standin table being deactivated");
pub const someone_else = made("keygate-standin someone else");
const event_authority = made("keygate-standin kvault event authority");
const global_config = made("keygate-standin kvault global config");

/// Compute-unit limits that make the simulation misbehave.
pub const SimFault = enum(u32) {
    /// It takes 1 SOL more than asked, and of a deposit 1 USDC more.
    more = 399_999,
    /// Its answer has no token balance lists.
    no_token_lists = 399_998,
    /// Its answer has no SOL balance lists.
    no_sol_lists = 399_997,
    /// Its token lists leave out the wallet's USDC account.
    uncovered = 399_996,
    /// What is withdrawn doesn't arrive.
    nothing_arrives = 399_995,
};
/// What the wallet holds before any move, in the simulation.
pub const start_usdc: u64 = 10_000_000_000;
pub const start_shares: u64 = 5_000_000_000;
pub const start_lamports: u64 = 2_000_000_000;

pub const Fault = enum {
    none,
    /// A Memo instruction is added.
    extra_program,
    /// A token Transfer out of the wallet is added.
    token_transfer,
    /// A transfer signed by another key is added.
    second_signer,
    /// The deposit or withdraw names another market (or vault).
    other_market,
    /// A compute-unit price of 50,000,000 micro-lamports.
    cu_price,
    /// Another key pays the fee and signs; the wallet doesn't.
    fee_payer,
    /// The accounts come from a table owned by another program.
    foreign_table,
    /// The accounts come from a table being deactivated.
    old_table,
    /// The simulation takes 1 SOL more than asked, and of a deposit 1 USDC more.
    sim_more,
    /// The simulation's answer has no token balance lists.
    sim_no_token_lists,
    /// The simulation's answer has no SOL balance lists.
    sim_no_sol_lists,
    /// The simulation's token lists leave out the wallet's USDC account.
    sim_uncovered,
    /// The simulation shows nothing withdrawn arriving.
    sim_nothing_arrives,
};

fn cuLimit(f: Fault) u32 {
    return switch (f) {
        .sim_more => @intFromEnum(SimFault.more),
        .sim_no_token_lists => @intFromEnum(SimFault.no_token_lists),
        .sim_no_sol_lists => @intFromEnum(SimFault.no_sol_lists),
        .sim_uncovered => @intFromEnum(SimFault.uncovered),
        .sim_nothing_arrives => @intFromEnum(SimFault.nothing_arrives),
        else => 400_000,
    };
}

/// One transaction to build.
pub const Build = struct {
    kind: verify.Kind,
    wallet: Pubkey,
    /// Base units of USDC; shares for a vault withdrawal.
    amount: u64 = 1_000_000,
    fault: Fault = .none,
};

/// What was asked for `b`, as yieldmcp would ask it: the limits are
/// keygate's defaults.
pub fn request(b: Build) verify.Request {
    var r: verify.Request = .{ .kind = b.kind, .wallet = b.wallet, .mint = usdc_mint, .amount = b.amount, .max_cu_price = 1_000_000, .rent_cap = 20_000_000 };
    switch (b.kind) {
        .klend_deposit, .klend_withdraw => {
            r.market = main_market;
            r.reserve = reserve;
        },
        .kvault_deposit, .kvault_withdraw => {
            r.vault = vault;
            r.shares_mint = shares_mint;
        },
    }
    return r;
}

fn marketAuthority(m: Pubkey) Pubkey {
    return sub(m, "authority");
}

fn ata(w: Pubkey, mint: Pubkey) Pubkey {
    return sol.associatedTokenAddress(w, sol.token_program, mint);
}

/// The lookup table's addresses: the accounts every transaction names.
pub fn tableAddresses(a: Allocator) ![]Pubkey {
    var list: std.ArrayList(Pubkey) = .empty;
    try list.appendSlice(a, &.{ sol.sysvar_instructions, sol.sysvar_rent, sol.kfarms_program, marketAuthority(main_market), marketAuthority(other_market) });
    try list.appendSlice(a, &.{ sub(reserve, "supply"), sub(reserve, "collateral mint"), sub(reserve, "collateral supply"), sub(reserve, "farm"), sub(reserve, "oracle") });
    for ([_]Pubkey{ vault, other_vault }) |v| try list.appendSlice(a, &.{ sub(v, "token vault"), sub(v, "authority"), sub(v, "ctoken vault") });
    try list.appendSlice(a, &.{ global_config, event_authority });
    return list.items;
}

fn ro(k: Pubkey) sol.AccountMeta {
    return .{ .key = k };
}

fn wr(k: Pubkey) sol.AccountMeta {
    return .{ .key = k, .writable = true };
}

fn signer(k: Pubkey) sol.AccountMeta {
    return .{ .key = k, .signer = true, .writable = true };
}

fn le(comptime N: usize, v: anytype) [N]u8 {
    var b: [N]u8 = undefined;
    std.mem.writeInt(@Int(.unsigned, N * 8), &b, v, .little);
    return b;
}

const Builder = struct {
    a: Allocator,
    ixs: std.ArrayList(sol.BuildInstruction) = .empty,

    fn add(b: *Builder, program: Pubkey, metas: []const sol.AccountMeta, data: []const u8) !void {
        try b.ixs.append(b.a, .{ .program = program, .accounts = try b.a.dupe(sol.AccountMeta, metas), .data = try b.a.dupe(u8, data) });
    }
};

/// The blockhash every transaction names (the simulation replaces it).
pub const blockhash: [32]u8 = made("keygate-standin blockhash").bytes;

/// An unsigned transaction for `b`: encoded, its signatures zero.
pub fn transaction(a: Allocator, b: Build) ![]u8 {
    var bld: Builder = .{ .a = a };
    const w = b.wallet;
    // who signs: the wallet, or with fee_payer another key in its place
    const me = if (b.fault == .fee_payer) someone_else else w;
    const f = b.fault;
    try bld.add(sol.compute_budget_program, &.{}, &([_]u8{2} ++ le(4, cuLimit(f))));
    try bld.add(sol.compute_budget_program, &.{}, &([_]u8{3} ++ le(8, @as(u64, if (f == .cu_price) 50_000_000 else 10_000))));
    const user_ata = ata(w, usdc_mint);
    switch (b.kind) {
        .klend_deposit, .klend_withdraw => {
            const deposit = b.kind == .klend_deposit;
            const obligation = sub(sub(w, "obligation"), &main_market.bytes);
            const ofarm = sub(obligation, "farm");
            if (!deposit) try bld.add(sol.associated_token_program, &.{ signer(me), wr(user_ata), ro(w), ro(usdc_mint), ro(sol.system_program), ro(sol.token_program) }, &.{1});
            try bld.add(sol.klend_program, &.{ wr(reserve), ro(main_market), ro(sol.klend_program), ro(sol.klend_program), ro(sol.klend_program), ro(sub(reserve, "oracle")) }, &sol.klend_ix.refresh_reserve);
            try bld.add(sol.klend_program, &.{ ro(main_market), wr(obligation) }, &sol.klend_ix.refresh_obligation);
            const named = if (f == .other_market) other_market else main_market;
            const disc = if (deposit) sol.klend_ix.deposit_v2 else sol.klend_ix.withdraw_v2;
            try bld.add(sol.klend_program, &.{
                signer(me),                            wr(obligation),              ro(named),                  ro(marketAuthority(main_market)),
                wr(reserve),                           ro(usdc_mint),               wr(sub(reserve, "supply")), wr(sub(reserve, "collateral mint")),
                wr(sub(reserve, "collateral supply")), wr(user_ata),                ro(sol.klend_program),      ro(sol.token_program),
                ro(sol.token_program),                 ro(sol.sysvar_instructions), wr(ofarm),                  wr(sub(reserve, "farm")),
                ro(sol.kfarms_program),
            }, &(disc ++ le(8, b.amount)));
        },
        .kvault_deposit, .kvault_withdraw => {
            const named = if (f == .other_market) other_vault else vault;
            const shares_ata = ata(w, shares_mint);
            try bld.add(sol.klend_program, &.{ wr(reserve), ro(main_market), ro(sol.klend_program), ro(sol.klend_program), ro(sol.klend_program), ro(sub(reserve, "oracle")) }, &sol.klend_ix.refresh_reserve);
            if (b.kind == .kvault_deposit) {
                try bld.add(sol.kvault_program, &.{
                    signer(me),                wr(named),             wr(sub(vault, "token vault")), ro(usdc_mint),
                    ro(sub(vault, "authority")), wr(shares_mint),       wr(user_ata),                  wr(shares_ata),
                    ro(sol.klend_program),      ro(sol.token_program), ro(sol.token_program),         ro(event_authority),
                    ro(sol.kvault_program),     wr(reserve),           ro(main_market),
                }, &(sol.kvault_ix.deposit ++ le(8, b.amount)));
            } else {
                try bld.add(sol.associated_token_program, &.{ signer(me), wr(user_ata), ro(w), ro(usdc_mint), ro(sol.system_program), ro(sol.token_program) }, &.{1});
                try bld.add(sol.kvault_program, &.{
                    signer(me),                          wr(named),             ro(global_config),               wr(sub(vault, "token vault")),
                    ro(sub(vault, "authority")),          wr(user_ata),          wr(usdc_mint),                   wr(shares_ata),
                    wr(shares_mint),                     ro(sol.token_program), ro(sol.token_program),           ro(sol.klend_program),
                    ro(event_authority),                 ro(sol.kvault_program), wr(named),                      wr(reserve),
                    wr(sub(vault, "ctoken vault")),       ro(main_market),       ro(marketAuthority(main_market)), wr(sub(reserve, "supply")),
                    wr(sub(reserve, "collateral mint")), ro(sol.token_program), ro(sol.sysvar_instructions),     ro(event_authority),
                    ro(sol.kvault_program),              wr(reserve),           ro(main_market),
                }, &(sol.kvault_ix.withdraw ++ le(8, b.amount)));
            }
        },
    }
    switch (f) {
        .extra_program => try bld.add(sol.memo_program, &.{}, "thanks"),
        .token_transfer => try bld.add(sol.token_program, &.{ wr(user_ata), wr(ata(someone_else, usdc_mint)), signer(w) }, &([_]u8{3} ++ le(8, @as(u64, 1_000_000)))),
        .second_signer => try bld.add(sol.system_program, &.{ signer(someone_else), wr(made("keygate-standin a third party")) }, &(le(4, @as(u32, 2)) ++ le(8, @as(u64, 1)))),
        else => {},
    }
    const tkey = switch (f) {
        .foreign_table => foreign_table,
        .old_table => old_table,
        else => table,
    };
    const msg = try sol.compileMessage(a, .v0, me, bld.ixs.items, blockhash, .{ .key = tkey, .addresses = try tableAddresses(a) });
    const sigs = try a.alloc([64]u8, msg.header.num_required_signatures);
    for (sigs) |*s| s.* = @splat(0);
    return sol.encodeTransaction(a, sigs, msg);
}

// ---- the RPC ----

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    listener: sock.Listener,
    port: u16,
    /// simulateTransaction calls answered (tests).
    simulations: std.atomic.Value(u32) = .init(0),
    lock: Io.Mutex = .init,
    /// The wallets simulated for: their token accounts exist.
    wallets: std.ArrayList(Pubkey) = .empty,

    fn known(s: *Server, k: Pubkey) ?struct { wallet: Pubkey, mint: Pubkey, amount: u64 } {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        for (s.wallets.items) |w| {
            if (k.eql(ata(w, usdc_mint))) return .{ .wallet = w, .mint = usdc_mint, .amount = start_usdc };
            if (k.eql(ata(w, shares_mint))) return .{ .wallet = w, .mint = shares_mint, .amount = start_shares };
        }
        return null;
    }

    fn remember(s: *Server, w: Pubkey) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        for (s.wallets.items) |x| if (x.eql(w)) return;
        s.wallets.append(s.gpa, w) catch {};
    }
};

/// A token account's data: the mint, the owner, the amount, initialized.
pub fn tokenAccountData(mint: Pubkey, owner: Pubkey, amount: u64) [sol.token_account_len]u8 {
    var d: [sol.token_account_len]u8 = @splat(0);
    d[0..32].* = mint.bytes;
    d[32..64].* = owner.bytes;
    std.mem.writeInt(u64, d[64..72], amount, .little);
    d[108] = 1;
    return d;
}

fn tokenAccountJson(a: Allocator, mint: Pubkey, owner: Pubkey, amount: u64) ![]const u8 {
    const d = tokenAccountData(mint, owner, amount);
    return std.fmt.allocPrint(a, "{{\"data\":[\"{s}\",\"base64\"],\"executable\":false,\"lamports\":2039280,\"owner\":\"{s}\",\"rentEpoch\":0,\"space\":165}}", .{ try b64(a, &d), try b58(a, sol.token_program) });
}

/// Starts the stand-in on 127.0.0.1 (`port` 0: any free one). It runs until
/// the process ends.
pub fn start(gpa: Allocator, io: Io, port: u16) !*Server {
    const s = try gpa.create(Server);
    const l = try sock.Listener.open(port);
    s.* = .{ .gpa = gpa, .io = io, .listener = l, .port = l.port };
    const th = try std.Thread.spawn(.{}, acceptLoop, .{s});
    th.detach();
    return s;
}

/// The RPC's URL.
pub fn url(a: Allocator, s: *const Server) ![]const u8 {
    return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/rpc", .{s.port});
}

fn acceptLoop(s: *Server) void {
    while (true) {
        const conn = s.listener.accept() catch continue;
        const th = std.Thread.spawn(.{}, serve, .{ s, conn }) catch {
            sock.closeHandle(conn);
            continue;
        };
        th.detach();
    }
}

const Req = struct { method: []const u8, path: []const u8, query: []const u8, body: []const u8 = "" };
const Res = struct { status: u16, body: []const u8 = "" };

fn serve(s: *Server, conn: sock.Handle) void {
    defer sock.closeHandle(conn);
    var rbuf: [64 * 1024]u8 = undefined;
    var wbuf: [64 * 1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(s.io, conn, &rbuf, &wbuf, 60_000);
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const req = readRequest(a, &sk.reader) catch return orelse return;
        const res = handle(s, a, req) catch Res{ .status = 500, .body = "{\"error\":\"stand-in error\"}" };
        sk.writer.print("HTTP/1.1 {d} {s}\r\nContent-Length: {d}\r\nConnection: keep-alive\r\nContent-Type: application/json\r\n\r\n", .{ res.status, if (res.status == 200) "OK" else "Error", res.body.len }) catch return;
        sk.writer.writeAll(res.body) catch return;
        sk.writer.flush() catch return;
    }
}

fn readRequest(a: Allocator, r: *Io.Reader) !?Req {
    const line = (try r.takeDelimiter('\n')) orelse return null;
    const first = std.mem.trimEnd(u8, line, "\r");
    if (first.len == 0) return null;
    var parts = std.mem.splitScalar(u8, first, ' ');
    const method = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    const target = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    const qm = std.mem.indexOfScalar(u8, target, '?');
    var req: Req = .{ .method = method, .path = target[0 .. qm orelse target.len], .query = if (qm) |i| target[i + 1 ..] else "" };
    var length: usize = 0;
    while (true) {
        const h = std.mem.trimEnd(u8, (try r.takeDelimiter('\n')) orelse return error.BadRequest, "\r");
        if (h.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..colon], " "), "content-length"))
            length = std.fmt.parseInt(usize, std.mem.trim(u8, h[colon + 1 ..], " \t"), 10) catch 0;
    }
    if (length > 1 << 20) return error.BadRequest;
    if (length > 0) {
        const body = try a.alloc(u8, length);
        try r.readSliceAll(body);
        req.body = body;
    }
    return req;
}

fn queryValue(query: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
    }
    return null;
}

fn handle(s: *Server, a: Allocator, req: Req) !Res {
    if (std.mem.eql(u8, req.method, "POST") and (std.mem.eql(u8, req.path, "/rpc") or std.mem.eql(u8, req.path, "/"))) return rpcAnswer(s, a, req.body);
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/tx")) {
        const bad: Res = .{ .status = 400, .body = "{\"error\":\"/tx?kind=K&wallet=W[&fault=F][&amount=N]\"}" };
        const kind = std.meta.stringToEnum(verify.Kind, queryValue(req.query, "kind") orelse return bad) orelse return bad;
        const w = Pubkey.parse(queryValue(req.query, "wallet") orelse return bad) catch return bad;
        const fault = if (queryValue(req.query, "fault")) |f| std.meta.stringToEnum(Fault, f) orelse return bad else Fault.none;
        const amount = if (queryValue(req.query, "amount")) |n| std.fmt.parseInt(u64, n, 10) catch return bad else 1_000_000;
        const b: Build = .{ .kind = kind, .wallet = w, .amount = amount, .fault = fault };
        return .{ .status = 200, .body = try signreq.encode(a, try transaction(a, b), request(b)) };
    }
    return .{ .status = 404, .body = "{\"error\":\"not found\"}" };
}

fn b58(a: Allocator, k: Pubkey) ![]const u8 {
    var buf: [Pubkey.max_text]u8 = undefined;
    return a.dupe(u8, k.toBase58(&buf));
}

fn b64(a: Allocator, bytes: []const u8) ![]const u8 {
    const E = std.base64.standard.Encoder;
    const out = try a.alloc(u8, E.calcSize(bytes.len));
    return E.encode(out, bytes);
}

fn rpcResult(a: Allocator, id: []const u8, result: []const u8) !Res {
    return .{ .status = 200, .body = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"result\":{s},\"id\":{s}}}", .{ result, id }) };
}

fn rpcError(a: Allocator, id: []const u8, code: i32, message: []const u8) !Res {
    return .{ .status = 200, .body = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":{d},\"message\":{f}}},\"id\":{s}}}", .{ code, std.json.fmt(message, .{}), id }) };
}

/// A lookup table's data as the stand-in serves it.
fn tableData(a: Allocator, deactivated: bool) ![]u8 {
    const data = try sol.encodeLookupTable(a, null, try tableAddresses(a));
    if (deactivated) std.mem.writeInt(u64, data[4..12], 380_000_000, .little);
    return data;
}

fn accountJson(s: *Server, a: Allocator, k: Pubkey) ![]const u8 {
    if (s.known(k)) |t| return tokenAccountJson(a, t.mint, t.wallet, t.amount);
    const owner = if (k.eql(table) or k.eql(old_table)) sol.address_lookup_table_program else if (k.eql(foreign_table)) sol.system_program else return "null";
    const data = try tableData(a, k.eql(old_table));
    return std.fmt.allocPrint(a, "{{\"data\":[\"{s}\",\"base64\"],\"executable\":false,\"lamports\":10000000,\"owner\":\"{s}\",\"rentEpoch\":0,\"space\":{d}}}", .{ try b64(a, data), try b58(a, owner), data.len });
}

fn rpcAnswer(s: *Server, a: Allocator, body: []const u8) !Res {
    const v = jv.parse(a, body) orelse return rpcError(a, "null", -32700, "Parse error");
    const id = try std.json.Stringify.valueAlloc(a, jv.get(v, "id") orelse jv.Value{ .null = {} }, .{});
    const method = jv.str(jv.get(v, "method")) orelse return rpcError(a, id, -32600, "Invalid request");
    const params = jv.arr(jv.get(v, "params")) orelse &.{};
    const ctx = "{\"apiVersion\":\"keygate-standin\",\"slot\":380000000}";
    if (std.mem.eql(u8, method, "getMultipleAccounts")) {
        const keys = jv.arr(if (params.len > 0) params[0] else null) orelse return rpcError(a, id, -32602, "Invalid params");
        var o: std.ArrayList(u8) = .empty;
        for (keys, 0..) |kv, i| {
            if (i > 0) try o.append(a, ',');
            const k = Pubkey.parse(jv.str(kv) orelse "") catch return rpcError(a, id, -32602, "Invalid params");
            try o.appendSlice(a, try accountJson(s, a, k));
        }
        return rpcResult(a, id, try std.fmt.allocPrint(a, "{{\"context\":{s},\"value\":[{s}]}}", .{ ctx, o.items }));
    }
    if (std.mem.eql(u8, method, "simulateTransaction")) {
        _ = s.simulations.fetchAdd(1, .monotonic);
        const text = jv.str(if (params.len > 0) params[0] else null) orelse return rpcError(a, id, -32602, "Invalid params");
        const D = std.base64.standard.Decoder;
        const raw = try a.alloc(u8, D.calcSizeForSlice(text) catch return rpcError(a, id, -32602, "invalid base64"));
        D.decode(raw, text) catch return rpcError(a, id, -32602, "invalid base64");
        const tx = sol.decodeTransaction(a, raw) catch return rpcError(a, id, -32602, "failed to deserialize the transaction");
        // the accounts asked back, as they would be after it
        var asked: std.ArrayList(Pubkey) = .empty;
        const cfg = if (params.len > 1) params[1] else null;
        for (jv.arr(jv.at(cfg, &.{ "accounts", "addresses" })) orelse &.{}) |kv|
            try asked.append(a, Pubkey.parse(jv.str(kv) orelse "") catch return rpcError(a, id, -32602, "Invalid params"));
        if (asked.items.len > 0 and asked.items.len > tx.message.accountCount()) return rpcError(a, id, -32602, "Too many accounts provided");
        s.remember(tx.message.account_keys[0]);
        return rpcResult(a, id, try simulate(a, tx, ctx, asked.items));
    }
    return rpcError(a, id, -32601, "Method not found");
}

fn simulate(a: Allocator, tx: sol.Transaction, ctx: []const u8, asked: []const Pubkey) ![]const u8 {
    var refs: std.ArrayList(sol.TableRef) = .empty;
    for (tx.message.lookups) |l| {
        if (!(l.table.eql(table) or l.table.eql(foreign_table) or l.table.eql(old_table))) return failedSim(a, ctx, "the stand-in doesn't know this lookup table");
        try refs.append(a, .{ .key = l.table, .table = try sol.parseLookupTable(try tableData(a, false)) });
    }
    const accts = sol.resolveAccounts(a, tx.message, refs.items) catch return failedSim(a, ctx, "the stand-in can't load this transaction's accounts");
    const m = tx.message;
    const w = m.account_keys[0];
    var kind: ?verify.Kind = null;
    var amount: u64 = 0;
    var cu_limit: u32 = 200_000;
    var atas: u64 = 0;
    for (m.instructions) |ix| {
        const p = m.account_keys[ix.program_id_index];
        if (p.eql(sol.compute_budget_program) and ix.data.len == 5 and ix.data[0] == 2) cu_limit = std.mem.readInt(u32, ix.data[1..5], .little);
        if (p.eql(sol.associated_token_program)) atas += 1;
        if (ix.data.len != 16) continue;
        const d = ix.data[0..8].*;
        const n = std.mem.readInt(u64, ix.data[8..16], .little);
        if (p.eql(sol.klend_program)) {
            if (std.mem.eql(u8, &d, &sol.klend_ix.deposit_v2)) kind = .klend_deposit;
            if (std.mem.eql(u8, &d, &sol.klend_ix.withdraw_v2)) kind = .klend_withdraw;
        } else if (p.eql(sol.kvault_program)) {
            if (std.mem.eql(u8, &d, &sol.kvault_ix.deposit)) kind = .kvault_deposit;
            if (std.mem.eql(u8, &d, &sol.kvault_ix.withdraw)) kind = .kvault_withdraw;
        }
        if (kind != null) amount = n;
    }
    const k = kind orelse return failedSim(a, ctx, "the stand-in doesn't understand this transaction");
    const fault = std.enums.fromInt(SimFault, cu_limit);
    var usdc_after: u64 = start_usdc;
    var shares_after: u64 = start_shares;
    switch (k) {
        .klend_deposit => usdc_after -|= amount,
        .klend_withdraw => usdc_after += if (fault == .nothing_arrives) 0 else amount,
        .kvault_deposit => {
            usdc_after -|= amount;
            shares_after += amount;
        },
        .kvault_withdraw => {
            const burned = @min(amount, start_shares);
            shares_after -= burned;
            usdc_after += burned;
        },
    }
    var lamports_after = start_lamports - 10_000 - atas * 2_039_280;
    if (fault == .more) {
        // a deposit takes more of the token; any move more SOL
        if (k == .klend_deposit or k == .kvault_deposit) usdc_after -|= 1_000_000;
        lamports_after -= 1_000_000_000;
    }
    var pre: std.ArrayList(u8) = .empty;
    var post: std.ArrayList(u8) = .empty;
    const kvault = k == .kvault_deposit or k == .kvault_withdraw;
    for ([_]struct { mint: Pubkey, before: u64, after: u64, decimals: u8 }{
        .{ .mint = usdc_mint, .before = start_usdc, .after = usdc_after, .decimals = 6 },
        .{ .mint = shares_mint, .before = start_shares, .after = shares_after, .decimals = 6 },
    }) |t| {
        if (t.mint.eql(shares_mint) and !kvault) continue;
        if (fault == .uncovered and t.mint.eql(usdc_mint)) continue;
        const addr = ata(w, t.mint);
        const idx = for (accts, 0..) |ac, i| {
            if (ac.key.eql(addr)) break i;
        } else continue;
        try balanceJson(a, &pre, idx, t.mint, w, t.before, t.decimals);
        try balanceJson(a, &post, idx, t.mint, w, t.after, t.decimals);
    }
    var pre_l: std.ArrayList(u8) = .empty;
    var post_l: std.ArrayList(u8) = .empty;
    for (accts, 0..) |_, i| {
        if (i > 0) {
            try pre_l.append(a, ',');
            try post_l.append(a, ',');
        }
        try pre_l.print(a, "{d}", .{if (i == 0) start_lamports else 0});
        try post_l.print(a, "{d}", .{if (i == 0) lamports_after else 0});
    }
    var after: std.ArrayList(u8) = .empty;
    try after.append(a, '[');
    for (asked, 0..) |k2, i| {
        if (i > 0) try after.append(a, ',');
        if (k2.eql(ata(w, usdc_mint))) {
            try after.appendSlice(a, try tokenAccountJson(a, usdc_mint, w, usdc_after));
        } else if (kvault and k2.eql(ata(w, shares_mint))) {
            try after.appendSlice(a, try tokenAccountJson(a, shares_mint, w, shares_after));
        } else try after.appendSlice(a, "null");
    }
    try after.append(a, ']');
    const sol_lists = if (fault == .no_sol_lists) "" else try std.fmt.allocPrint(a, ",\"preBalances\":[{s}],\"postBalances\":[{s}]", .{ pre_l.items, post_l.items });
    const token_lists = if (fault == .no_token_lists) "" else try std.fmt.allocPrint(a, ",\"preTokenBalances\":[{s}],\"postTokenBalances\":[{s}]", .{ pre.items, post.items });
    return std.fmt.allocPrint(a, "{{\"context\":{s},\"value\":{{\"err\":null,\"accounts\":{s},\"logs\":[\"Program log: stand-in\"],\"unitsConsumed\":120000,\"fee\":5000{s}{s}}}}}", .{ ctx, if (asked.len > 0) after.items else "null", sol_lists, token_lists });
}

fn balanceJson(a: Allocator, o: *std.ArrayList(u8), idx: usize, mint: Pubkey, owner: Pubkey, amount: u64, d: u8) !void {
    if (o.items.len > 0) try o.append(a, ',');
    try o.print(a, "{{\"accountIndex\":{d},\"mint\":\"{s}\",\"owner\":\"{s}\",\"programId\":\"{s}\",\"uiTokenAmount\":{{\"amount\":\"{d}\",\"decimals\":{d}}}}}", .{ idx, try b58(a, mint), try b58(a, owner), try b58(a, sol.token_program), amount, d });
}

fn failedSim(a: Allocator, ctx: []const u8, why: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"context\":{s},\"value\":{{\"err\":{{\"InstructionError\":[0,{{\"Custom\":1}}]}},\"accounts\":null,\"logs\":[{f}],\"unitsConsumed\":0}}}}", .{ ctx, std.json.fmt(why, .{}) });
}

// ---- tests ----

const tt = std.testing;

test "the_stand_ins_transactions_decode_to_what_was_asked" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = made("keygate-standin test wallet");
    for ([_]verify.Kind{ .klend_deposit, .klend_withdraw, .kvault_deposit, .kvault_withdraw }) |k| {
        const raw = try transaction(a, .{ .kind = k, .wallet = w });
        const tx = try sol.decodeTransaction(a, raw);
        try tt.expectEqual(@as(usize, 1), tx.signatures.len);
        try tt.expect(tx.message.account_keys[0].eql(w));
        try tt.expectEqual(@as(usize, 1), tx.message.lookups.len);
        try tt.expect(tx.message.lookups[0].table.eql(table));
    }
    const two = try sol.decodeTransaction(a, try transaction(a, .{ .kind = .klend_deposit, .wallet = w, .fault = .second_signer }));
    try tt.expectEqual(@as(usize, 2), two.signatures.len);
    const other = try sol.decodeTransaction(a, try transaction(a, .{ .kind = .klend_deposit, .wallet = w, .fault = .fee_payer }));
    try tt.expect(other.message.account_keys[0].eql(someone_else));
}
