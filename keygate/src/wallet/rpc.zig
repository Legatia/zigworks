//! A small Solana JSON-RPC 2.0 client over http.zig, for the calls
//! yieldmcp makes, and the balance check of the design's step 3. Every
//! request is built and every answer read by a pure function, tested on
//! JSON text; only `Client` touches the network.
//!
//! Parameter and result names from solana-foundation/solana-com
//! apps/docs/content/docs/en/rpc/http/<method>.mdx (read 2026-12-17):
//! getlatestblockhash, getbalance, getmultipleaccounts,
//! gettokenaccountsbyowner, simulatetransaction, sendtransaction,
//! getsignaturestatuses.
const std = @import("std");
const Allocator = std.mem.Allocator;
const http = @import("http.zig");
const jv = @import("jv.zig");
const sol = @import("solana.zig");
const Pubkey = sol.Pubkey;

/// The commitment every read and the preflight use.
pub const commitment = "confirmed";
/// getMultipleAccounts takes at most 100 keys; getSignatureStatuses 256.
pub const max_accounts = 100;
pub const max_signatures = 256;

pub const ParseError = error{
    /// The answer is a JSON-RPC error; `errorMessage` says which.
    Rpc,
    /// The answer is not what the method returns.
    BadAnswer,
    OutOfMemory,
};

// ---- requests ----

fn request(arena: Allocator, id: u32, method: []const u8, params: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{});
}

fn b58(arena: Allocator, k: Pubkey) error{OutOfMemory}![]const u8 {
    var buf: [Pubkey.max_text]u8 = undefined;
    return arena.dupe(u8, k.toBase58(&buf));
}

fn b58Sig(arena: Allocator, s: [64]u8) error{OutOfMemory}![]const u8 {
    var buf: [90]u8 = undefined;
    return arena.dupe(u8, sol.base58Encode(&buf, &s) catch unreachable);
}

fn b64(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    const E = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, E.calcSize(bytes.len));
    return E.encode(out, bytes);
}

pub fn latestBlockhashRequest(arena: Allocator, id: u32) error{OutOfMemory}![]u8 {
    return request(arena, id, "getLatestBlockhash", .{.{ .commitment = commitment }});
}

pub fn balanceRequest(arena: Allocator, id: u32, key: Pubkey) error{OutOfMemory}![]u8 {
    return request(arena, id, "getBalance", .{ try b58(arena, key), .{ .commitment = commitment } });
}

pub fn multipleAccountsRequest(arena: Allocator, id: u32, keys: []const Pubkey) error{OutOfMemory}![]u8 {
    const texts = try arena.alloc([]const u8, keys.len);
    for (keys, texts) |k, *t| t.* = try b58(arena, k);
    return request(arena, id, "getMultipleAccounts", .{ texts, .{ .commitment = commitment, .encoding = "base64" } });
}

/// One token program's accounts of `owner` (call once for Token, once for Token-2022).
pub fn tokenAccountsByOwnerRequest(arena: Allocator, id: u32, owner: Pubkey, program: Pubkey) error{OutOfMemory}![]u8 {
    return request(arena, id, "getTokenAccountsByOwner", .{ try b58(arena, owner), .{ .programId = try b58(arena, program) }, .{ .commitment = commitment, .encoding = "jsonParsed" } });
}

/// Simulation without signature checks, on the latest blockhash, giving
/// back `accounts` (at most as many as the transaction has) as they would
/// be after it.
pub fn simulateRequest(arena: Allocator, id: u32, tx: []const u8, accounts: []const Pubkey) error{OutOfMemory}![]u8 {
    const texts = try arena.alloc([]const u8, accounts.len);
    for (accounts, texts) |k, *t| t.* = try b58(arena, k);
    return request(arena, id, "simulateTransaction", .{ try b64(arena, tx), .{
        .commitment = commitment,
        .encoding = "base64",
        .sigVerify = false,
        .replaceRecentBlockhash = true,
        .accounts = .{ .encoding = "base64", .addresses = texts },
    } });
}

/// Preflight on, and no retries by the node: yieldmcp watches and decides.
pub fn sendRequest(arena: Allocator, id: u32, tx: []const u8) error{OutOfMemory}![]u8 {
    return request(arena, id, "sendTransaction", .{ try b64(arena, tx), .{
        .encoding = "base64",
        .skipPreflight = false,
        .preflightCommitment = commitment,
        .maxRetries = 0,
    } });
}

/// searchTransactionHistory is always sent: nodes before Agave 4.4 refuse
/// a config without it.
pub fn signatureStatusesRequest(arena: Allocator, id: u32, sigs: []const [64]u8) error{OutOfMemory}![]u8 {
    const texts = try arena.alloc([]const u8, sigs.len);
    for (sigs, texts) |s, *t| t.* = try b58Sig(arena, s);
    return request(arena, id, "getSignatureStatuses", .{ texts, .{ .searchTransactionHistory = false } });
}

// ---- answers ----

/// The message of a JSON-RPC error answer, if it is one.
pub fn errorMessage(arena: Allocator, body: []const u8) ?[]const u8 {
    const v = jv.parse(arena, body) orelse return null;
    const e = jv.get(v, "error") orelse return null;
    return jv.str(jv.get(e, "message")) orelse "error without a message";
}

/// The JSON-RPC error code of an answer that is an error, when it has one.
pub fn errorCode(arena: Allocator, body: []const u8) ?i64 {
    const v = jv.parse(arena, body) orelse return null;
    const e = jv.get(v, "error") orelse return null;
    const c = jv.get(e, "code") orelse return null;
    return switch (c) {
        .integer => |n| n,
        else => null,
    };
}

fn result(arena: Allocator, body: []const u8) ParseError!jv.Value {
    const v = jv.parse(arena, body) orelse return error.BadAnswer;
    if (jv.get(v, "error") != null) return error.Rpc;
    if (v != .object or v.object.get("result") == null) return error.BadAnswer;
    return v.object.get("result").?;
}

fn u64Of(v: ?jv.Value) ParseError!u64 {
    const val = v orelse return error.BadAnswer;
    return switch (val) {
        .integer => |i| if (i < 0) error.BadAnswer else @intCast(i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch error.BadAnswer,
        else => error.BadAnswer,
    };
}

fn u64Text(v: ?jv.Value) ParseError!u64 {
    const s = jv.str(v) orelse return error.BadAnswer;
    return std.fmt.parseInt(u64, s, 10) catch error.BadAnswer;
}

fn keyOf(v: ?jv.Value) ParseError!Pubkey {
    return Pubkey.parse(jv.str(v) orelse return error.BadAnswer) catch error.BadAnswer;
}

fn jsonText(arena: Allocator, v: jv.Value) ParseError![]const u8 {
    return std.json.Stringify.valueAlloc(arena, v, .{});
}

pub const Blockhash = struct { hash: [32]u8, last_valid_block_height: u64 };

pub fn parseLatestBlockhash(arena: Allocator, body: []const u8) ParseError!Blockhash {
    const value = jv.get(try result(arena, body), "value");
    const text = jv.str(jv.get(value, "blockhash")) orelse return error.BadAnswer;
    return .{
        .hash = sol.base58DecodeFixed(32, text) catch return error.BadAnswer,
        .last_valid_block_height = try u64Of(jv.get(value, "lastValidBlockHeight")),
    };
}

pub fn parseBalance(arena: Allocator, body: []const u8) ParseError!u64 {
    return u64Of(jv.get(try result(arena, body), "value"));
}

pub const AccountInfo = struct {
    lamports: u64,
    /// The program that owns the account.
    owner: Pubkey,
    executable: bool,
    data: []const u8,
};

/// An account object with base64 data ([text, "base64"]).
fn accountOf(arena: Allocator, v: jv.Value) ParseError!AccountInfo {
    const data = jv.arr(jv.get(v, "data")) orelse return error.BadAnswer;
    if (data.len != 2 or !std.mem.eql(u8, jv.str(data[1]) orelse "", "base64")) return error.BadAnswer;
    const text = jv.str(data[0]) orelse return error.BadAnswer;
    const D = std.base64.standard.Decoder;
    const out = try arena.alloc(u8, D.calcSizeForSlice(text) catch return error.BadAnswer);
    D.decode(out, text) catch return error.BadAnswer;
    return .{
        .lamports = try u64Of(jv.get(v, "lamports")),
        .owner = try keyOf(jv.get(v, "owner")),
        .executable = jv.boolean(jv.get(v, "executable")) orelse false,
        .data = out,
    };
}

/// One entry per key asked; null for an account that does not exist.
pub fn parseMultipleAccounts(arena: Allocator, body: []const u8) ParseError![]?AccountInfo {
    const list = jv.arr(jv.get(try result(arena, body), "value")) orelse return error.BadAnswer;
    const out = try arena.alloc(?AccountInfo, list.len);
    for (list, out) |item, *o| o.* = if (item == .null) null else try accountOf(arena, item);
    return out;
}

pub const TokenHolding = struct {
    /// The token account.
    address: Pubkey,
    mint: Pubkey,
    owner: Pubkey,
    amount: u64,
    decimals: u8,
    /// Token or Token-2022.
    program: Pubkey,
};

pub fn parseTokenAccountsByOwner(arena: Allocator, body: []const u8) ParseError![]TokenHolding {
    const list = jv.arr(jv.get(try result(arena, body), "value")) orelse return error.BadAnswer;
    const out = try arena.alloc(TokenHolding, list.len);
    for (list, out) |item, *o| {
        const account = jv.get(item, "account");
        const info = jv.at(account, &.{ "data", "parsed", "info" });
        const amount = jv.get(info, "tokenAmount");
        const decimals = try u64Of(jv.get(amount, "decimals"));
        if (decimals > 255) return error.BadAnswer;
        o.* = .{
            .address = try keyOf(jv.get(item, "pubkey")),
            .mint = try keyOf(jv.get(info, "mint")),
            .owner = try keyOf(jv.get(info, "owner")),
            .amount = try u64Text(jv.get(amount, "amount")),
            .decimals = @intCast(decimals),
            .program = try keyOf(jv.get(account, "owner")),
        };
    }
    return out;
}

/// A token balance in a simulation's (or transaction's) meta.
pub const TokenBalance = struct {
    account_index: u8,
    mint: Pubkey,
    /// Omitted by some validators; then not attributable to anyone.
    owner: ?Pubkey,
    amount: u64,
};

pub const Simulation = struct {
    /// The error as JSON text; null when the simulation succeeded.
    err: ?[]const u8,
    logs: []const []const u8,
    units_consumed: ?u64,
    fee: ?u64,
    /// null: the answer has no such list (an empty list is a list).
    pre_token_balances: ?[]const TokenBalance,
    post_token_balances: ?[]const TokenBalance,
    /// Lamports per account of the transaction, when the node gives them.
    pre_balances: ?[]const u64,
    post_balances: ?[]const u64,
    /// The accounts asked for, after the transaction; null: none there.
    accounts: []const ?AccountInfo,
};

fn tokenBalances(arena: Allocator, v: ?jv.Value) ParseError!?[]TokenBalance {
    if (v == null or v.? == .null) return null;
    const list = jv.arr(v) orelse return error.BadAnswer;
    const out = try arena.alloc(TokenBalance, list.len);
    for (list, out) |item, *o| {
        const idx = try u64Of(jv.get(item, "accountIndex"));
        if (idx > 255) return error.BadAnswer;
        const owner = jv.get(item, "owner");
        o.* = .{
            .account_index = @intCast(idx),
            .mint = try keyOf(jv.get(item, "mint")),
            .owner = if (owner == null) null else try keyOf(owner),
            .amount = try u64Text(jv.at(item, &.{ "uiTokenAmount", "amount" })),
        };
    }
    return out;
}

fn lamportList(arena: Allocator, v: ?jv.Value) ParseError!?[]u64 {
    const list = jv.arr(v) orelse return null;
    // an empty list (as the documentation's example shows) says nothing
    if (list.len == 0) return null;
    const out = try arena.alloc(u64, list.len);
    for (list, out) |item, *o| o.* = try u64Of(item);
    return out;
}

pub fn parseSimulation(arena: Allocator, body: []const u8) ParseError!Simulation {
    const value = jv.get(try result(arena, body), "value") orelse return error.BadAnswer;
    var logs: [][]const u8 = &.{};
    if (jv.arr(jv.get(value, "logs"))) |list| {
        logs = try arena.alloc([]const u8, list.len);
        for (list, logs) |l, *o| o.* = jv.str(l) orelse return error.BadAnswer;
    }
    var accounts: []?AccountInfo = &.{};
    if (jv.arr(jv.get(value, "accounts"))) |list| {
        accounts = try arena.alloc(?AccountInfo, list.len);
        for (list, accounts) |item, *o| o.* = if (item == .null) null else try accountOf(arena, item);
    }
    const err = jv.get(value, "err");
    return .{
        .err = if (err) |e| try jsonText(arena, e) else null,
        .logs = logs,
        .units_consumed = if (jv.get(value, "unitsConsumed")) |u| try u64Of(u) else null,
        .fee = if (jv.get(value, "fee")) |f| try u64Of(f) else null,
        .pre_token_balances = try tokenBalances(arena, jv.get(value, "preTokenBalances")),
        .post_token_balances = try tokenBalances(arena, jv.get(value, "postTokenBalances")),
        .pre_balances = try lamportList(arena, jv.get(value, "preBalances")),
        .post_balances = try lamportList(arena, jv.get(value, "postBalances")),
        .accounts = accounts,
    };
}

/// The transaction's signature (its ID).
pub fn parseSend(arena: Allocator, body: []const u8) ParseError![64]u8 {
    const text = jv.str(try result(arena, body)) orelse return error.BadAnswer;
    return sol.base58DecodeFixed(64, text) catch error.BadAnswer;
}

pub const Confirmation = enum { processed, confirmed, finalized };

pub const SignatureStatus = struct {
    slot: u64,
    confirmation: ?Confirmation,
    /// The error as JSON text; null when the transaction succeeded.
    err: ?[]const u8,
};

/// One entry per signature asked; null: not known to the node (yet).
pub fn parseSignatureStatuses(arena: Allocator, body: []const u8) ParseError![]?SignatureStatus {
    const list = jv.arr(jv.get(try result(arena, body), "value")) orelse return error.BadAnswer;
    const out = try arena.alloc(?SignatureStatus, list.len);
    for (list, out) |item, *o| {
        if (item == .null) {
            o.* = null;
            continue;
        }
        const conf = jv.str(jv.get(item, "confirmationStatus"));
        const err = jv.get(item, "err");
        o.* = .{
            .slot = try u64Of(jv.get(item, "slot")),
            .confirmation = if (conf) |c| std.meta.stringToEnum(Confirmation, c) orelse return error.BadAnswer else null,
            .err = if (err) |e| try jsonText(arena, e) else null,
        };
    }
    return out;
}

// ---- the client ----

pub const Error = ParseError || error{
    /// The node could not be reached or did not answer HTTP; see `why`.
    Unreachable,
    /// Too many keys or signatures for one call.
    TooMany,
};

pub const Client = struct {
    hc: http.Client,
    /// The path and query of the RPC URL ("/" when it has none); providers
    /// put keys there, so it is never printed.
    path: []const u8,
    id: u32 = 0,
    /// Why the last call failed, in a sentence.
    why_buf: [200]u8 = undefined,
    why_len: usize = 0,
    /// The JSON-RPC error code of the last call the node refused (null for
    /// any other failure, and after a call that went through).
    rpc_code: ?i64 = null,

    /// `url` is http(s)://host[:port][/path][?query]; it must outlive the client.
    pub fn init(gpa: Allocator, io: std.Io, url: []const u8) error{BadUrl}!Client {
        const split = splitUrl(url) orelse return error.BadUrl;
        const target = http.Target.parse(split.base) catch return error.BadUrl;
        var hc: http.Client = .init(gpa, io, target);
        hc.user_agent = "yieldmcp";
        return .{ .hc = hc, .path = split.path };
    }

    pub fn deinit(c: *Client) void {
        c.hc.deinit();
    }

    pub fn why(c: *const Client) []const u8 {
        return c.why_buf[0..c.why_len];
    }

    fn setWhy(c: *Client, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&c.why_buf);
        w.print(fmt, args) catch {};
        c.why_len = w.end;
    }

    fn nextId(c: *Client) u32 {
        c.id +%= 1;
        return c.id;
    }

    /// Sends a request body and returns the answer's body.
    fn call(c: *Client, arena: Allocator, body: []const u8) Error![]const u8 {
        c.why_len = 0;
        c.rpc_code = null;
        const ans = http.fetch(&c.hc, arena, .{
            .method = .POST,
            .path = c.path,
            .body = body,
            .accept = "application/json",
            .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 },
        }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            c.setWhy("the RPC node did not answer ({s})", .{@errorName(e)});
            return error.Unreachable;
        };
        if (ans.status != 200) {
            c.setWhy("the RPC node answered HTTP {d}", .{ans.status});
            return error.Unreachable;
        }
        return ans.body;
    }

    fn parse(c: *Client, arena: Allocator, body: []const u8, comptime f: anytype) Error!@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload {
        return f(arena, body) catch |e| {
            switch (e) {
                error.Rpc => {
                    c.setWhy("the RPC node refused: {s}", .{errorMessage(arena, body) orelse "?"});
                    c.rpc_code = errorCode(arena, body);
                },
                error.BadAnswer => c.setWhy("the RPC node's answer was not understood", .{}),
                error.OutOfMemory => {},
            }
            return e;
        };
    }

    pub fn getLatestBlockhash(c: *Client, arena: Allocator) Error!Blockhash {
        return c.parse(arena, try c.call(arena, try latestBlockhashRequest(arena, c.nextId())), parseLatestBlockhash);
    }

    pub fn getBalance(c: *Client, arena: Allocator, key: Pubkey) Error!u64 {
        return c.parse(arena, try c.call(arena, try balanceRequest(arena, c.nextId(), key)), parseBalance);
    }

    pub fn getMultipleAccounts(c: *Client, arena: Allocator, keys: []const Pubkey) Error![]?AccountInfo {
        if (keys.len > max_accounts) return error.TooMany;
        const got = try c.parse(arena, try c.call(arena, try multipleAccountsRequest(arena, c.nextId(), keys)), parseMultipleAccounts);
        if (got.len != keys.len) {
            c.setWhy("the RPC node gave {d} accounts for {d} keys", .{ got.len, keys.len });
            return error.BadAnswer;
        }
        return got;
    }

    pub fn getTokenAccountsByOwner(c: *Client, arena: Allocator, owner: Pubkey, program: Pubkey) Error![]TokenHolding {
        return c.parse(arena, try c.call(arena, try tokenAccountsByOwnerRequest(arena, c.nextId(), owner, program)), parseTokenAccountsByOwner);
    }

    pub fn simulateTransaction(c: *Client, arena: Allocator, tx: []const u8, accounts: []const Pubkey) Error!Simulation {
        return c.parse(arena, try c.call(arena, try simulateRequest(arena, c.nextId(), tx, accounts)), parseSimulation);
    }

    pub fn sendTransaction(c: *Client, arena: Allocator, tx: []const u8) Error![64]u8 {
        return c.parse(arena, try c.call(arena, try sendRequest(arena, c.nextId(), tx)), parseSend);
    }

    pub fn getSignatureStatuses(c: *Client, arena: Allocator, sigs: []const [64]u8) Error![]?SignatureStatus {
        if (sigs.len > max_signatures) return error.TooMany;
        return c.parse(arena, try c.call(arena, try signatureStatusesRequest(arena, c.nextId(), sigs)), parseSignatureStatuses);
    }
};

/// Splits an RPC URL into the part http.Target reads (scheme, host, port)
/// and the path with its query ("/" when there is none).
pub fn splitUrl(url: []const u8) ?struct { base: []const u8, path: []const u8 } {
    const scheme_end = (std.mem.indexOf(u8, url, "://") orelse return null) + 3;
    const slash = std.mem.indexOfAnyPos(u8, url, scheme_end, "/?") orelse url.len;
    var path = url[slash..];
    if (path.len == 0) path = "/";
    if (path[0] == '?') return null;
    for (path) |ch| if (ch <= ' ' or ch >= 0x7f or ch == '#') return null;
    return .{ .base = url[0..slash], .path = path };
}

// ---- the balance check (design step 3) ----

/// The move, as verify.zig's Request names it.
pub const Kind = @import("verify.zig").Kind;

pub const BalanceInput = struct {
    wallet: Pubkey,
    /// The simulation's token balances (all owners; the wallet's are picked out).
    pre: []const TokenBalance,
    post: []const TokenBalance,
    /// The wallet's lamports before and after, when the node gives them.
    sol_pre: ?u64 = null,
    sol_post: ?u64 = null,
    kind: Kind,
    /// The token moved (the reserve's or vault's liquidity token).
    mint: Pubkey,
    /// The vault's shares mint; required for a kvault withdraw.
    shares_mint: ?Pubkey = null,
    /// As in verify.Request: for a deposit, the most of `mint` that may
    /// leave; for a kvault withdraw, the most shares that may be burned
    /// (u64 max: all); unused for a klend withdraw.
    amount: u64,
    /// The most SOL that fees and new accounts may take, in lamports.
    fee_and_rent_cap: u64,
};

pub const BalanceVerdict = struct {
    ok: bool,
    buf: [240]u8 = undefined,
    len: usize = 0,

    pub fn text(v: *const BalanceVerdict) []const u8 {
        return v.buf[0..v.len];
    }

    fn make(ok: bool, comptime fmt: []const u8, args: anytype) BalanceVerdict {
        var v: BalanceVerdict = .{ .ok = ok };
        var w: std.Io.Writer = .fixed(&v.buf);
        w.print(fmt, args) catch {};
        v.len = w.end;
        return v;
    }
};

/// The wallet's total of `mint` in `list` (u128: no overflow).
fn total(list: []const TokenBalance, wallet: Pubkey, mint: Pubkey) u128 {
    var t: u128 = 0;
    for (list) |b| if (b.mint.eql(mint) and b.owner != null and b.owner.?.eql(wallet)) {
        t += b.amount;
    };
    return t;
}

/// Says whether a simulation's balances fit the move. The rules, thought
/// through:
///
/// - Only token accounts the wallet owns count, summed per mint, before
///   and after. A token account that disappears (closed) or changes owner
///   counts as its tokens leaving. A balance without an owner can not be
///   attributed, so it refuses.
/// - SOL and wrapped SOL are one asset: wrapping moves SOL into the
///   wrapped account and CloseAccount moves it back, so wrapped SOL is
///   checked together with SOL, never alone. Without the SOL balances the
///   check refuses.
/// - At most one mint may fall, and only by a bounded amount:
///   - klend or kvault deposit: the moved mint, by at most `amount` (with
///     the v2 deposit the collateral stays in the obligation; a vault's
///     shares arrive, so they rise);
///   - kvault withdraw: the vault's shares mint, burned by at most
///     `amount` shares; the moved token arrives, so it may not fall;
///   - klend withdraw: none; the moved token arrives.
/// - SOL with wrapped SOL may fall by at most the fee-and-rent cap, plus
///   `amount` on a deposit of wrapped SOL.
pub fn balanceCheck(in: BalanceInput) BalanceVerdict {
    for ([_][]const TokenBalance{ in.pre, in.post }) |list| {
        for (list) |b| if (b.owner == null)
            return .make(false, "the token balance of account {d} has no owner", .{b.account_index});
    }
    const deposit = in.kind == .klend_deposit or in.kind == .kvault_deposit;
    // the one mint that may fall, if any
    const may_fall: ?Pubkey = switch (in.kind) {
        .klend_deposit, .kvault_deposit => in.mint,
        .kvault_withdraw => in.shares_mint orelse return .make(false, "a kvault withdraw is checked without the vault's shares mint", .{}),
        .klend_withdraw => null,
    };
    // without the SOL balances nothing bounds what fees and new accounts
    // take: refused
    if (in.sol_pre == null or in.sol_post == null) return .make(false, "the simulation gave no SOL balances: what the transaction takes in SOL can't be checked", .{});
    const native = sol.native_mint;
    for ([_][]const TokenBalance{ in.pre, in.post }) |list| {
        for (list) |b| {
            if (!b.owner.?.eql(in.wallet)) continue;
            if (b.mint.eql(native)) continue;
            const before = total(in.pre, in.wallet, b.mint);
            const after = total(in.post, in.wallet, b.mint);
            if (after >= before) continue;
            const fall = before - after;
            if (may_fall != null and b.mint.eql(may_fall.?)) {
                if (fall > in.amount) return .make(false, "the wallet's {f} falls by {d}, more than the {d} asked", .{ b.mint, fall, in.amount });
                continue;
            }
            return .make(false, "the wallet's {f} falls by {d}", .{ b.mint, fall });
        }
    }
    const before = total(in.pre, in.wallet, in.mint);
    const after = total(in.post, in.wallet, in.mint);
    const dir = if (after > before) "rises" else "falls";
    const change = if (after > before) after - before else before - after;
    // what is withdrawn must arrive, and a vault deposit's shares too:
    // without this a withdrawal paid to anyone else would pass as long as
    // nothing of the wallet's fell
    const withdraw = in.kind == .klend_withdraw or in.kind == .kvault_withdraw;
    const native_before: u128 = @as(u128, in.sol_pre.?) + total(in.pre, in.wallet, native);
    const native_after: u128 = @as(u128, in.sol_post.?) + total(in.post, in.wallet, native);
    if (withdraw) {
        // SOL arrives as SOL once its wrapped account is closed
        const rose = if (in.mint.eql(native)) native_after > native_before else after > before;
        if (!rose) return .make(false, "the wallet's {f} doesn't rise: nothing withdrawn arrives in the wallet", .{in.mint});
    }
    if (in.kind == .kvault_deposit) {
        const sm = in.shares_mint orelse return .make(false, "a kvault deposit is checked without the vault's shares mint", .{});
        if (total(in.post, in.wallet, sm) <= total(in.pre, in.wallet, sm)) return .make(false, "the wallet's shares {f} don't rise: the deposit gives the wallet nothing", .{sm});
    }
    const native_fall = if (native_after >= native_before) 0 else native_before - native_after;
    var cap: u128 = in.fee_and_rent_cap;
    if (deposit and in.mint.eql(native)) cap += in.amount;
    if (native_fall > cap) return .make(false, "SOL falls by {d} lamports, more than the {d} allowed", .{ native_fall, cap });
    return .make(true, "{f} {s} by {d}; SOL falls by {d} lamports (at most {d})", .{ in.mint, dir, change, native_fall, cap });
}

// ---- tests ----

const testing = std.testing;

test "requests_carry_the_documented_parameter_names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"method":"getLatestBlockhash","params":[{"commitment":"confirmed"}]}
    , try latestBlockhashRequest(a, 1));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"method":"getBalance","params":["11111111111111111111111111111111",{"commitment":"confirmed"}]}
    , try balanceRequest(a, 2, sol.system_program));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"method":"getMultipleAccounts","params":[["11111111111111111111111111111111","So11111111111111111111111111111111111111112"],{"commitment":"confirmed","encoding":"base64"}]}
    , try multipleAccountsRequest(a, 3, &.{ sol.system_program, sol.native_mint }));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":4,"method":"getTokenAccountsByOwner","params":["11111111111111111111111111111111",{"programId":"TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"},{"commitment":"confirmed","encoding":"jsonParsed"}]}
    , try tokenAccountsByOwnerRequest(a, 4, sol.system_program, sol.token_program));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":5,"method":"simulateTransaction","params":["AQID",{"commitment":"confirmed","encoding":"base64","sigVerify":false,"replaceRecentBlockhash":true,"accounts":{"encoding":"base64","addresses":["So11111111111111111111111111111111111111112"]}}]}
    , try simulateRequest(a, 5, &.{ 1, 2, 3 }, &.{sol.native_mint}));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":6,"method":"sendTransaction","params":["AQID",{"encoding":"base64","skipPreflight":false,"preflightCommitment":"confirmed","maxRetries":0}]}
    , try sendRequest(a, 6, &.{ 1, 2, 3 }));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"method":"getSignatureStatuses","params":[["1111111111111111111111111111111111111111111111111111111111111111"],{"searchTransactionHistory":false}]}
    , try signatureStatusesRequest(a, 7, &.{@as([64]u8, @splat(0))}));
}

// The answers below are the documentation's examples (solana-com rpc/http/*.mdx).
test "answers_are_read_as_documented" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const bh = try parseLatestBlockhash(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":2792},"value":{"blockhash":"EkSnNWid2cvwEVnVx9aBqawnmiCNiDgp3gUdkDPTKN1N","lastValidBlockHeight":3090}},"id":1}
    );
    try testing.expectEqual(@as(u64, 3090), bh.last_valid_block_height);
    try testing.expectEqualSlices(u8, &bh.hash, &(try Pubkey.parse("EkSnNWid2cvwEVnVx9aBqawnmiCNiDgp3gUdkDPTKN1N")).bytes);

    try testing.expectEqual(@as(u64, 0), try parseBalance(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":1},"value":0},"id":1}
    ));

    const accts = try parseMultipleAccounts(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":341197247},"value":[{"data":["","base64"],"executable":false,"lamports":88849814690250,"owner":"11111111111111111111111111111111","rentEpoch":18446744073709551615,"space":0},{"data":["AQID","base64"],"executable":false,"lamports":998763433,"owner":"2WRuhE4GJFoE23DYzp2ij6ZnuQ8p9mJeU6gDgfsjR4or","rentEpoch":18446744073709551615,"space":0},null]},"id":1}
    );
    try testing.expectEqual(@as(usize, 3), accts.len);
    try testing.expectEqual(@as(u64, 88849814690250), accts[0].?.lamports);
    try testing.expect(accts[0].?.owner.eql(sol.system_program));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, accts[1].?.data);
    try testing.expect(accts[2] == null);

    const held = try parseTokenAccountsByOwner(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":341197933},"value":[{"pubkey":"BGocb4GEpbTFm8UFV2VsDSaBXHELPfAXrvd4vtt8QWrA","account":{"data":{"program":"spl-token","parsed":{"info":{"isNative":false,"mint":"2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR","owner":"A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd","state":"initialized","tokenAmount":{"amount":"420000000000000","decimals":6,"uiAmount":420000000.0,"uiAmountString":"420000000"}},"type":"account"},"space":165},"executable":false,"lamports":2039280,"owner":"TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA","rentEpoch":18446744073709551615,"space":165}}]},"id":1}
    );
    try testing.expectEqual(@as(usize, 1), held.len);
    try testing.expectEqual(@as(u64, 420000000000000), held[0].amount);
    try testing.expectEqual(@as(u8, 6), held[0].decimals);
    try testing.expect(held[0].mint.eql(try Pubkey.parse("2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR")));
    try testing.expect(held[0].owner.eql(try Pubkey.parse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd")));
    try testing.expect(held[0].program.eql(sol.token_program));

    const sig = try parseSend(a,
        \\{"jsonrpc":"2.0","result":"2id3YC2jK9G5Wo2phDx4gJVAew8DcY5NAojnVuao8rkxwPYPe8cSwE5GzhEgJA2y8fVjDEo6iR6ykBvDxrTQrtpb","id":1}
    );
    var buf: [90]u8 = undefined;
    try testing.expectEqualStrings("2id3YC2jK9G5Wo2phDx4gJVAew8DcY5NAojnVuao8rkxwPYPe8cSwE5GzhEgJA2y8fVjDEo6iR6ykBvDxrTQrtpb", try sol.base58Encode(&buf, &sig));

    const st = try parseSignatureStatuses(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":82},"value":[{"slot":48,"confirmations":null,"err":null,"status":{"Ok":null},"confirmationStatus":"finalized"},null,{"slot":49,"confirmations":0,"err":{"InstructionError":[2,{"Custom":6017}]},"status":{"Err":{"InstructionError":[2,{"Custom":6017}]}},"confirmationStatus":"confirmed"}]},"id":1}
    );
    try testing.expectEqual(Confirmation.finalized, st[0].?.confirmation.?);
    try testing.expect(st[0].?.err == null);
    try testing.expect(st[1] == null);
    try testing.expectEqualStrings("{\"InstructionError\":[2,{\"Custom\":6017}]}", st[2].?.err.?);
}

test "a_simulation_gives_its_error_logs_units_and_balances" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // the documentation's example
    const ok = try parseSimulation(a,
        \\{"jsonrpc":"2.0","result":{"context":{"apiVersion":"4.3.2","slot":393226680},"value":{"accounts":null,"err":null,"innerInstructions":null,"loadedAccountsDataSize":413,"logs":["Program TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb invoke [1]","Program log: Instruction: Transfer","Program TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb consumed 1714 of 200000 compute units","Program TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb success"],"replacementBlockhash":{"blockhash":"6oFLsE7kmgJx9PjR4R63VRNtpAVJ648gCTr3nq5Hihit","lastValidBlockHeight":381186895},"returnData":null,"unitsConsumed":1714,"fee":5000,"preBalances":[],"postBalances":[],"preTokenBalances":[],"postTokenBalances":[],"loadedAddresses":{"readonly":[],"writable":[]}}},"id":1}
    );
    try testing.expect(ok.err == null);
    try testing.expectEqual(@as(usize, 4), ok.logs.len);
    try testing.expectEqual(@as(u64, 1714), ok.units_consumed.?);
    try testing.expectEqual(@as(u64, 5000), ok.fee.?);
    // empty SOL lists say nothing; empty token lists are lists
    try testing.expect(ok.pre_balances == null);
    try testing.expectEqual(@as(usize, 0), ok.pre_token_balances.?.len);
    // lists left out are missing, not empty
    const bare = try parseSimulation(a, "{\"result\":{\"value\":{\"err\":null}}}");
    try testing.expect(bare.pre_token_balances == null and bare.post_token_balances == null);
    try testing.expect(bare.pre_balances == null and bare.post_balances == null);
    // a failed one with balances, owners and returned accounts
    const failed = try parseSimulation(a,
        \\{"jsonrpc":"2.0","result":{"context":{"slot":1},"value":{"err":{"InstructionError":[3,"InsufficientFunds"]},"logs":["x"],"unitsConsumed":10,
        \\"preBalances":[1000,2],"postBalances":[900,2],
        \\"preTokenBalances":[{"accountIndex":4,"mint":"So11111111111111111111111111111111111111112","owner":"11111111111111111111111111111111","programId":"TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA","uiTokenAmount":{"amount":"18446744073709551615","decimals":9,"uiAmount":1.0,"uiAmountString":"1"}}],
        \\"postTokenBalances":[{"accountIndex":4,"mint":"So11111111111111111111111111111111111111112","uiTokenAmount":{"amount":"5","decimals":9,"uiAmount":0.0,"uiAmountString":"0"}}],
        \\"accounts":[null,{"data":["AAEC","base64"],"executable":false,"lamports":3,"owner":"TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA","rentEpoch":0,"space":3}]}},"id":1}
    );
    try testing.expectEqualStrings("{\"InstructionError\":[3,\"InsufficientFunds\"]}", failed.err.?);
    try testing.expectEqual(@as(u64, 900), failed.post_balances.?[0]);
    try testing.expectEqual(std.math.maxInt(u64), failed.pre_token_balances.?[0].amount);
    try testing.expect(failed.pre_token_balances.?[0].owner.?.eql(sol.system_program));
    try testing.expect(failed.post_token_balances.?[0].owner == null);
    try testing.expect(failed.accounts[0] == null);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, failed.accounts[1].?.data);
}

test "error_answers_and_answers_of_another_shape_are_refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rpc_err =
        \\{"jsonrpc":"2.0","error":{"code":-32602,"message":"Invalid params"},"id":1}
    ;
    try testing.expectError(error.Rpc, parseBalance(a, rpc_err));
    try testing.expectEqualStrings("Invalid params", errorMessage(a, rpc_err).?);
    try testing.expect(errorMessage(a, "{\"result\":1}") == null);
    try testing.expectEqual(@as(?i64, -32602), errorCode(a, rpc_err));
    try testing.expect(errorCode(a, "{\"result\":1}") == null);
    try testing.expect(errorCode(a, "{\"error\":{\"code\":\"x\",\"message\":\"m\"}}") == null);
    try testing.expectError(error.BadAnswer, parseBalance(a, "not json"));
    try testing.expectError(error.BadAnswer, parseBalance(a, "{\"result\":{\"value\":-1}}"));
    try testing.expectError(error.BadAnswer, parseBalance(a, "{\"result\":{\"value\":\"7\"}}"));
    try testing.expectError(error.BadAnswer, parseLatestBlockhash(a, "{\"result\":{\"value\":{\"blockhash\":\"0OIl\",\"lastValidBlockHeight\":1}}}"));
    try testing.expectError(error.BadAnswer, parseSend(a, "{\"result\":\"abc\"}"));
    try testing.expectError(error.BadAnswer, parseMultipleAccounts(a, "{\"result\":{\"value\":[{\"data\":[\"AQID\",\"base58\"],\"lamports\":1,\"owner\":\"11111111111111111111111111111111\"}]}}"));
    try testing.expectError(error.BadAnswer, parseMultipleAccounts(a, "{\"result\":{\"value\":[{\"data\":[\"A!==\",\"base64\"],\"lamports\":1,\"owner\":\"11111111111111111111111111111111\"}]}}"));
    try testing.expectError(error.BadAnswer, parseSignatureStatuses(a, "{\"result\":{\"value\":[{\"slot\":1,\"confirmationStatus\":\"rooted\"}]}}"));
    try testing.expectError(error.BadAnswer, parseSimulation(a, "{\"result\":{\"value\":{\"preTokenBalances\":[{\"accountIndex\":300,\"mint\":\"11111111111111111111111111111111\",\"uiTokenAmount\":{\"amount\":\"1\"}}]}}}"));
    try testing.expectError(error.BadAnswer, parseTokenAccountsByOwner(a, "{\"result\":{\"value\":[{\"pubkey\":\"x\"}]}}"));
}

test "a_client_is_made_from_a_url_without_connecting" {
    var c = try Client.init(testing.allocator, testing.io, "http://127.0.0.1:1/?api-key=x");
    defer c.deinit();
    try testing.expectEqualStrings("/?api-key=x", c.path);
    try testing.expectError(error.BadUrl, Client.init(testing.allocator, testing.io, "rpc.example.com"));
    // every call is compiled
    _ = &Client.getLatestBlockhash;
    _ = &Client.getBalance;
    _ = &Client.getMultipleAccounts;
    _ = &Client.getTokenAccountsByOwner;
    _ = &Client.simulateTransaction;
    _ = &Client.sendTransaction;
    _ = &Client.getSignatureStatuses;
}

test "rpc_urls_split_into_server_and_path" {
    const s = splitUrl("https://rpc.example.com/?api-key=abc").?;
    try testing.expectEqualStrings("https://rpc.example.com", s.base);
    try testing.expectEqualStrings("/?api-key=abc", s.path);
    const t = splitUrl("http://127.0.0.1:8899").?;
    try testing.expectEqualStrings("http://127.0.0.1:8899", t.base);
    try testing.expectEqualStrings("/", t.path);
    try testing.expect(splitUrl("https://h/a b") == null);
    try testing.expect(splitUrl("h/x") == null);
    try testing.expect(splitUrl("https://h?x=1") == null);
}

fn tb(idx: u8, mint: Pubkey, owner: ?Pubkey, amount: u64) TokenBalance {
    return .{ .account_index = idx, .mint = mint, .owner = owner, .amount = amount };
}

test "balance_check_into_kamino" {
    const w = sol.Pubkey.comptimeParse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd");
    const usdc = sol.Pubkey.comptimeParse("2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR");
    const other = sol.token_program;
    const base: BalanceInput = .{
        .wallet = w,
        .pre = &.{ tb(3, usdc, w, 5_000_000), tb(4, other, w, 7) },
        .post = &.{ tb(3, usdc, w, 4_000_000), tb(4, other, w, 7), tb(5, other, sol.system_program, 100) },
        .sol_pre = 1_000_000_000,
        .sol_post = 999_990_000,
        .kind = .klend_deposit,
        .mint = usdc,
        .amount = 1_000_000,
        .fee_and_rent_cap = 20_000,
    };
    try testing.expect(balanceCheck(base).ok);
    // more of the moved mint than asked
    var more = base;
    more.amount = 999_999;
    try testing.expect(!balanceCheck(more).ok);
    // another of the wallet's tokens falls
    var another = base;
    another.post = &.{ tb(3, usdc, w, 4_000_000), tb(4, other, w, 6) };
    try testing.expect(!balanceCheck(another).ok);
    // a token account handed to someone else counts as leaving
    var handed = base;
    handed.post = &.{ tb(3, usdc, w, 4_000_000), tb(4, other, sol.system_program, 7) };
    try testing.expect(!balanceCheck(handed).ok);
    // SOL beyond the cap
    var fees = base;
    fees.sol_post = 999_979_999;
    const v = balanceCheck(fees);
    try testing.expect(!v.ok);
    try testing.expect(std.mem.indexOf(u8, v.text(), "SOL falls by 20001") != null);
    // a balance without an owner
    var unknown = base;
    unknown.post = &.{ tb(3, usdc, w, 4_000_000), tb(4, other, null, 7) };
    try testing.expect(!balanceCheck(unknown).ok);
    // no SOL balances: tokens still checked, SOL said not checked
    // no SOL balances: refused, whatever the tokens say
    var no_sol = base;
    no_sol.sol_pre = null;
    const ns = balanceCheck(no_sol);
    try testing.expect(!ns.ok);
    try testing.expect(std.mem.indexOf(u8, ns.text(), "no SOL balances") != null);
    no_sol.sol_pre = base.sol_pre;
    no_sol.sol_post = null;
    try testing.expect(!balanceCheck(no_sol).ok);
}

test "balance_check_wrapping_sol_counts_sol_and_wrapped_sol_together" {
    const w = sol.Pubkey.comptimeParse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd");
    const shares = sol.token_2022_program;
    // deposit 1 SOL: wrapped in a new account, deposited, the account closed
    const in: BalanceInput = .{
        .wallet = w,
        .pre = &.{},
        .post = &.{tb(7, shares, w, 990)},
        .sol_pre = 5_000_000_000,
        .sol_post = 3_999_995_000,
        .kind = .kvault_deposit,
        .mint = sol.native_mint,
        .shares_mint = shares,
        .amount = 1_000_000_000,
        .fee_and_rent_cap = 10_000,
    };
    try testing.expect(balanceCheck(in).ok);
    var too_much = in;
    too_much.sol_post = 3_999_989_999;
    try testing.expect(!balanceCheck(too_much).ok);
    // wrapped SOL left in its account is still the wallet's
    var left = in;
    left.post = &.{ tb(7, shares, w, 990), tb(8, sol.native_mint, w, 500_000_000) };
    left.sol_post = 3_499_995_000;
    try testing.expect(balanceCheck(left).ok);
}

test "balance_check_out_of_a_vault_lets_only_its_shares_fall" {
    const w = sol.Pubkey.comptimeParse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd");
    const usdc = sol.Pubkey.comptimeParse("2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR");
    const shares = sol.token_2022_program;
    const out: BalanceInput = .{
        .wallet = w,
        .pre = &.{ tb(3, usdc, w, 0), tb(4, shares, w, 1000) },
        .post = &.{ tb(3, usdc, w, 1_050_000), tb(4, shares, w, 0) },
        .sol_pre = 1_000_000,
        .sol_post = 995_000,
        .kind = .kvault_withdraw,
        .mint = usdc,
        .shares_mint = shares,
        .amount = 1000,
        .fee_and_rent_cap = 10_000,
    };
    try testing.expect(balanceCheck(out).ok);
    // all shares (u64 max)
    var all = out;
    all.amount = std.math.maxInt(u64);
    try testing.expect(balanceCheck(all).ok);
    // more shares burned than asked
    var more = out;
    more.amount = 999;
    try testing.expect(std.mem.indexOf(u8, balanceCheck(more).text(), "more than the 999 asked") != null);
    // without the shares mint it is not checked at all
    var no_shares = out;
    no_shares.shares_mint = null;
    try testing.expect(!balanceCheck(no_shares).ok);
    // another mint the wallet holds falls
    var other = out;
    other.pre = &.{ tb(3, usdc, w, 10), tb(4, shares, w, 1000) };
    other.post = &.{ tb(3, usdc, w, 0), tb(4, shares, w, 0) };
    try testing.expect(!balanceCheck(other).ok);
    // SOL beyond fees
    var fees = out;
    fees.sol_post = 989_999;
    try testing.expect(!balanceCheck(fees).ok);
    // withdrawing SOL: wrapped SOL arrives and is unwrapped on close
    var sol_out = out;
    sol_out.mint = sol.native_mint;
    sol_out.pre = &.{tb(4, shares, w, 1000)};
    sol_out.post = &.{tb(4, shares, w, 0)};
    sol_out.sol_post = 2_000_000;
    try testing.expect(balanceCheck(sol_out).ok);
}

test "balance_check_out_of_klend_lets_nothing_fall" {
    const w = sol.Pubkey.comptimeParse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd");
    const usdc = sol.Pubkey.comptimeParse("2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR");
    const other = sol.token_2022_program;
    const out: BalanceInput = .{
        .wallet = w,
        .pre = &.{ tb(3, usdc, w, 0), tb(4, other, w, 1000) },
        .post = &.{ tb(3, usdc, w, 1_050_000), tb(4, other, w, 1000) },
        .sol_pre = 1_000_000,
        .sol_post = 995_000,
        .kind = .klend_withdraw,
        .mint = usdc,
        .amount = 0,
        .fee_and_rent_cap = 10_000,
    };
    try testing.expect(balanceCheck(out).ok);
    // even with a shares mint named, nothing may fall in a klend withdraw
    var falls = out;
    falls.shares_mint = other;
    falls.post = &.{ tb(3, usdc, w, 1_050_000), tb(4, other, w, 999) };
    try testing.expect(!balanceCheck(falls).ok);
    // the moved token may not fall either
    var moved = out;
    moved.pre = &.{ tb(3, usdc, w, 5), tb(4, other, w, 1000) };
    moved.post = &.{ tb(3, usdc, w, 4), tb(4, other, w, 1000) };
    try testing.expect(!balanceCheck(moved).ok);
    // a deposit's shares rise; a kvault deposit lets only the moved mint fall
    var dep = out;
    dep.kind = .kvault_deposit;
    dep.shares_mint = other;
    dep.amount = 1;
    dep.pre = &.{ tb(3, usdc, w, 1), tb(4, other, w, 0) };
    dep.post = &.{ tb(3, usdc, w, 0), tb(4, other, w, 5) };
    try testing.expect(balanceCheck(dep).ok);
}

test "balance_check_requires_what_is_withdrawn_or_bought_to_arrive" {
    const w = sol.Pubkey.comptimeParse("A1TMhSGzQxMr1TboBKtgixKz1sS6REASMxPo1qsyTSJd");
    const usdc = sol.Pubkey.comptimeParse("2cHr7QS3xfuSV8wdxo3ztuF4xbiarF6Nrgx3qpx3HzXR");
    const shares = sol.token_2022_program;
    // a klend withdrawal from which nothing arrives
    const kl: BalanceInput = .{
        .wallet = w,
        .pre = &.{tb(3, usdc, w, 7)},
        .post = &.{tb(3, usdc, w, 7)},
        .sol_pre = 1_000_000,
        .sol_post = 995_000,
        .kind = .klend_withdraw,
        .mint = usdc,
        .amount = 0,
        .fee_and_rent_cap = 10_000,
    };
    const v = balanceCheck(kl);
    try testing.expect(!v.ok);
    try testing.expect(std.mem.indexOf(u8, v.text(), "doesn't rise") != null);
    // a kvault withdrawal that burns shares and pays nothing
    var kv = kl;
    kv.kind = .kvault_withdraw;
    kv.shares_mint = shares;
    kv.amount = 10;
    kv.pre = &.{ tb(3, usdc, w, 7), tb(4, shares, w, 10) };
    kv.post = &.{ tb(3, usdc, w, 7), tb(4, shares, w, 0) };
    try testing.expect(!balanceCheck(kv).ok);
    // a kvault deposit that gives no shares
    var dep = kl;
    dep.kind = .kvault_deposit;
    dep.shares_mint = shares;
    dep.amount = 5;
    dep.pre = &.{ tb(3, usdc, w, 7), tb(4, shares, w, 3) };
    dep.post = &.{ tb(3, usdc, w, 2), tb(4, shares, w, 3) };
    const dv = balanceCheck(dep);
    try testing.expect(!dv.ok);
    try testing.expect(std.mem.indexOf(u8, dv.text(), "shares") != null or std.mem.indexOf(u8, dv.text(), "doesn't rise") != null);
    dep.post = &.{ tb(3, usdc, w, 2), tb(4, shares, w, 4) };
    try testing.expect(balanceCheck(dep).ok);
    // ... and one checked without its shares mint
    dep.shares_mint = null;
    try testing.expect(!balanceCheck(dep).ok);
    // SOL withdrawn arrives as SOL: SOL and wrapped SOL together must rise
    var so = kl;
    so.mint = sol.native_mint;
    so.pre = &.{};
    so.post = &.{};
    so.sol_post = 1_000_000;
    try testing.expect(!balanceCheck(so).ok);
    so.sol_post = 1_500_000;
    try testing.expect(balanceCheck(so).ok);
}
