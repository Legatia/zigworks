//! What `keygate wallet sign NAME` reads on standard input and writes on
//! standard output, both one JSON object. yieldmcp writes requests and
//! reads answers with this file; keygate reads requests and writes answers
//! with it.
//!
//! Request:
//!   {"transaction": "<base64 of the unsigned transaction>",
//!    "intent": {"kind": "klend_deposit", "market": "...", "reserve": "...",
//!               "vault": "...", "shares_mint": "...", "mint": "...",
//!               "amount": "1000000"}}
//! kind is klend_deposit, klend_withdraw, kvault_deposit or kvault_withdraw;
//! a klend kind needs market and reserve, a kvault kind vault and
//! shares_mint; amount is a decimal string of base units (shares for
//! kvault_withdraw). There is no wallet and no limit in a request: keygate
//! takes those from its rules.
//!
//! Answer: {"ok": true, "signature": "<base58>", "transaction": "<base64 of
//! the signed transaction>"} or {"ok": false, "why": "..."}.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sol = @import("solana.zig");
const verify = @import("verify.zig");
const jv = @import("jv.zig");
const Pubkey = sol.Pubkey;

/// The longest request read (a transaction is at most 1232 bytes).
pub const max_request = 16 * 1024;

fn b58(a: Allocator, k: Pubkey) ![]const u8 {
    var buf: [Pubkey.max_text]u8 = undefined;
    return a.dupe(u8, k.toBase58(&buf));
}

fn b64(a: Allocator, bytes: []const u8) ![]const u8 {
    const E = std.base64.standard.Encoder;
    const out = try a.alloc(u8, E.calcSize(bytes.len));
    return E.encode(out, bytes);
}

/// Base64 decoded, or null when it isn't base64 or is longer than a
/// transaction can be.
pub fn unbase64(a: Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
    const D = std.base64.standard.Decoder;
    const n = D.calcSizeForSlice(text) catch return null;
    if (n == 0 or n > sol.max_transaction_size) return null;
    const out = try a.alloc(u8, n);
    D.decode(out, text) catch return null;
    return out;
}

/// The request for `raw` (an unsigned transaction) and what was asked.
pub fn encode(a: Allocator, raw: []const u8, req: verify.Request) error{OutOfMemory}![]u8 {
    var amount_buf: [24]u8 = undefined;
    const amount = std.fmt.bufPrint(&amount_buf, "{d}", .{req.amount}) catch unreachable;
    const klend = req.kind == .klend_deposit or req.kind == .klend_withdraw;
    const Intent = struct {
        kind: []const u8,
        market: ?[]const u8 = null,
        reserve: ?[]const u8 = null,
        vault: ?[]const u8 = null,
        shares_mint: ?[]const u8 = null,
        mint: []const u8,
        amount: []const u8,
    };
    var intent: Intent = .{ .kind = @tagName(req.kind), .mint = try b58(a, req.mint), .amount = amount };
    if (klend) {
        intent.market = try b58(a, req.market);
        intent.reserve = try b58(a, req.reserve);
    } else {
        intent.vault = try b58(a, req.vault);
        intent.shares_mint = try b58(a, req.shares_mint);
    }
    return std.json.Stringify.valueAlloc(a, .{ .transaction = try b64(a, raw), .intent = intent }, .{ .emit_null_optional_fields = false });
}

pub const Decoded = struct {
    /// The transaction's bytes.
    raw: []u8,
    /// What was asked. Its wallet is zero and its limits 0: the signer
    /// fills them in from its own rules.
    req: verify.Request,
};

/// A request read, or null with `why` said.
pub fn decode(a: Allocator, text: []const u8, why: *[]const u8) error{OutOfMemory}!?Decoded {
    const v = jv.parse(a, text) orelse return no(why, "the request isn't a JSON object");
    if (v != .object) return no(why, "the request isn't a JSON object");
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!(eql(k, "transaction") or eql(k, "intent"))) return no(why, "the request has a field other than transaction and intent");
    }
    const t = jv.str(jv.get(v, "transaction")) orelse return no(why, "the request has no transaction (base64 text)");
    const raw = (try unbase64(a, t)) orelse return no(why, "the transaction isn't base64 of at most 1232 bytes");
    const intent = jv.get(v, "intent") orelse return no(why, "the request has no intent");
    if (intent != .object) return no(why, "intent isn't an object");
    var iit = intent.object.iterator();
    const known = [_][]const u8{ "kind", "market", "reserve", "vault", "shares_mint", "mint", "amount" };
    while (iit.next()) |e| {
        for (known) |k| {
            if (eql(k, e.key_ptr.*)) break;
        } else return no(why, "intent has a field keygate doesn't take (the wallet and the limits come from keygate's rules)");
    }
    const kind = std.meta.stringToEnum(verify.Kind, jv.str(jv.get(intent, "kind")) orelse "") orelse
        return no(why, "intent.kind is klend_deposit, klend_withdraw, kvault_deposit or kvault_withdraw");
    const amount_text = jv.str(jv.get(intent, "amount")) orelse return no(why, "intent.amount is a decimal string of base units");
    for (amount_text) |c| if (!std.ascii.isDigit(c)) return no(why, "intent.amount is a decimal string of base units");
    const amount = std.fmt.parseInt(u64, amount_text, 10) catch return no(why, "intent.amount is a decimal string of base units");
    var req: verify.Request = .{ .kind = kind, .wallet = .zero, .mint = .zero, .amount = amount, .max_cu_price = 0, .rent_cap = 0 };
    const fields = [_]struct { name: []const u8, at: *Pubkey }{
        .{ .name = "mint", .at = &req.mint },
        .{ .name = "market", .at = &req.market },
        .{ .name = "reserve", .at = &req.reserve },
        .{ .name = "vault", .at = &req.vault },
        .{ .name = "shares_mint", .at = &req.shares_mint },
    };
    const klend = kind == .klend_deposit or kind == .klend_withdraw;
    for (fields) |f| {
        const needed = eql(f.name, "mint") or (klend and (eql(f.name, "market") or eql(f.name, "reserve"))) or
            (!klend and (eql(f.name, "vault") or eql(f.name, "shares_mint")));
        const val = jv.get(intent, f.name);
        if (val == null) {
            if (needed) {
                why.* = try std.fmt.allocPrint(a, "intent.{s} is missing: a {s} needs it", .{ f.name, @tagName(kind) });
                return null;
            }
            continue;
        }
        const s = jv.str(val) orelse "";
        f.at.* = Pubkey.parse(s) catch {
            why.* = try std.fmt.allocPrint(a, "intent.{s} isn't an address", .{f.name});
            return null;
        };
    }
    return .{ .raw = raw, .req = req };
}

fn no(why: *[]const u8, text: []const u8) ?Decoded {
    why.* = text;
    return null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The answer for a signed transaction.
pub fn signedAnswer(a: Allocator, signature: [64]u8, raw: []const u8) error{OutOfMemory}![]u8 {
    var buf: [90]u8 = undefined;
    const sig = sol.base58Encode(&buf, &signature) catch unreachable;
    return std.json.Stringify.valueAlloc(a, .{ .ok = true, .signature = sig, .transaction = try b64(a, raw) }, .{});
}

/// The answer for a refusal.
pub fn refusedAnswer(a: Allocator, why: []const u8) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .ok = false, .why = why }, .{});
}

pub const Answer = union(enum) {
    signed: struct { signature: [64]u8, raw: []u8 },
    refused: []const u8,
    /// Not an answer this file writes.
    bad,
};

pub fn parseAnswer(a: Allocator, text: []const u8) error{OutOfMemory}!Answer {
    const v = jv.parse(a, std.mem.trim(u8, text, " \t\r\n")) orelse return .bad;
    const ok = jv.boolean(jv.get(v, "ok")) orelse return .bad;
    if (!ok) return .{ .refused = jv.str(jv.get(v, "why")) orelse return .bad };
    const sig = sol.base58DecodeFixed(64, jv.str(jv.get(v, "signature")) orelse return .bad) catch return .bad;
    const raw = (try unbase64(a, jv.str(jv.get(v, "transaction")) orelse return .bad)) orelse return .bad;
    return .{ .signed = .{ .signature = sig, .raw = raw } };
}

// ---- tests ----

const tt = std.testing;

fn key(n: u8) Pubkey {
    return .{ .bytes = @splat(n) };
}

test "a_request_reads_back_as_written_for_each_kind" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = [_]u8{ 1, 2, 3, 4, 5 };
    for ([_]verify.Kind{ .klend_deposit, .klend_withdraw, .kvault_deposit, .kvault_withdraw }) |k| {
        const req: verify.Request = .{ .kind = k, .wallet = key(9), .market = key(1), .reserve = key(2), .vault = key(3), .shares_mint = key(4), .mint = key(5), .amount = 18_446_744_073_709_551_615, .max_cu_price = 7, .rent_cap = 8 };
        const text = try encode(a, &raw, req);
        // the wallet and the limits are not in it
        try tt.expect(std.mem.indexOf(u8, text, "wallet") == null and std.mem.indexOf(u8, text, "cu_price") == null);
        var why: []const u8 = "";
        const d = (try decode(a, text, &why)) orelse return error.TestUnexpectedResult;
        try tt.expectEqualSlices(u8, &raw, d.raw);
        try tt.expectEqual(k, d.req.kind);
        try tt.expect(d.req.wallet.eql(.zero) and d.req.max_cu_price == 0 and d.req.rent_cap == 0);
        try tt.expect(d.req.mint.eql(key(5)) and d.req.amount == req.amount);
        const klend = k == .klend_deposit or k == .klend_withdraw;
        try tt.expect(d.req.market.eql(if (klend) key(1) else .zero));
        try tt.expect(d.req.vault.eql(if (klend) .zero else key(3)));
        try tt.expect(d.req.shares_mint.eql(if (klend) .zero else key(4)));
    }
}

test "a_request_that_isnt_one_is_refused_with_why" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
    const cases = [_]struct { text: []const u8, says: []const u8 }{
        .{ .text = "not json", .says = "isn't a JSON object" },
        .{ .text = "[1]", .says = "isn't a JSON object" },
        .{ .text = "{\"intent\":{}}", .says = "no transaction" },
        .{ .text = "{\"transaction\":\"!!\",\"intent\":{}}", .says = "isn't base64" },
        .{ .text = "{\"transaction\":\"AQID\"}", .says = "no intent" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"swap\"}}", .says = "intent.kind" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"mint\":\"" ++ m ++ "\",\"amount\":1}}", .says = "intent.amount" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"mint\":\"" ++ m ++ "\",\"amount\":\"-1\"}}", .says = "intent.amount" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"mint\":\"" ++ m ++ "\",\"amount\":\"99999999999999999999\"}}", .says = "intent.amount" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"mint\":\"" ++ m ++ "\",\"amount\":\"1\"}}", .says = "intent.market is missing" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"kvault_deposit\",\"mint\":\"" ++ m ++ "\",\"vault\":\"" ++ m ++ "\",\"amount\":\"1\"}}", .says = "intent.shares_mint is missing" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"mint\":\"x\",\"market\":\"" ++ m ++ "\",\"reserve\":\"" ++ m ++ "\",\"amount\":\"1\"}}", .says = "intent.mint isn't an address" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{\"kind\":\"klend_deposit\",\"wallet\":\"" ++ m ++ "\"}}", .says = "come from keygate's rules" },
        .{ .text = "{\"transaction\":\"AQID\",\"intent\":{},\"max_cu_price\":5}", .says = "other than transaction and intent" },
    };
    for (cases) |c| {
        var why: []const u8 = "";
        try tt.expect((try decode(a, c.text, &why)) == null);
        if (std.mem.indexOf(u8, why, c.says) == null) {
            std.debug.print("{s}: said {s}\n", .{ c.text, why });
            return error.TestUnexpectedResult;
        }
    }
}

test "answers_read_back_and_anything_else_is_bad" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sig: [64]u8 = @splat(7);
    const raw = [_]u8{ 1, 9, 9 };
    switch (try parseAnswer(a, try signedAnswer(a, sig, &raw))) {
        .signed => |s| {
            try tt.expectEqualSlices(u8, &sig, &s.signature);
            try tt.expectEqualSlices(u8, &raw, s.raw);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parseAnswer(a, try refusedAnswer(a, "per_day: 8 signatures today"))) {
        .refused => |w| try tt.expectEqualStrings("per_day: 8 signatures today", w),
        else => return error.TestUnexpectedResult,
    }
    for ([_][]const u8{ "", "{}", "{\"ok\":true}", "{\"ok\":false}", "{\"ok\":true,\"signature\":\"x\",\"transaction\":\"AQID\"}" }) |t|
        try tt.expect(try parseAnswer(a, t) == .bad);
}
