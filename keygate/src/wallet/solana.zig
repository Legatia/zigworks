//! Solana's wire format and keys, with no I/O: base58, public keys,
//! compact-u16, transactions (legacy and version 0) decoded and encoded,
//! Ed25519 signing, address lookup tables, program derived addresses, the
//! program IDs yieldmcp knows, and SPL token account data.
//!
//! Sources (read 2026-12-17): anza-xyz/solana-sdk (short-vec/src/lib.rs,
//! message/src/compiled_instruction.rs, message/src/versions/{mod.rs,
//! v0/mod.rs}, address-lookup-table-interface/src/state.rs,
//! address/src/{lib.rs,derive.rs}, sdk-ids/src/lib.rs),
//! anza-xyz/cryptography (curve25519/solana-ed25519/src/edwards.rs,
//! is_valid_vartime), solana-program/token (interface/src/{lib.rs,
//! state.rs,native_mint.rs}), solana-program/token-2022,
//! solana-program/associated-token-account, solana-program/memo
//! (interface/src/lib.rs), docs.kamino.com/build/resources/program-addresses.md.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ed25519 = std.crypto.sign.Ed25519;
const Allocator = std.mem.Allocator;

// ---- base58 (Bitcoin alphabet) ----

const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

const alphabet_map: [256]u8 = blk: {
    var m: [256]u8 = @splat(0xff);
    for (alphabet, 0..) |c, i| m[c] = i;
    break :blk m;
};

pub const Base58Error = error{ InvalidCharacter, TooLong, NoSpace };

/// The longest input `base58Encode` takes, and twice that for decoding:
/// enough for keys (32 bytes) and secret keys and signatures (64).
pub const base58_max_bytes = 128;

/// Encodes `src` into `out`; the result is a slice of `out`.
pub fn base58Encode(out: []u8, src: []const u8) Base58Error![]const u8 {
    if (src.len > base58_max_bytes) return error.TooLong;
    var zeros: usize = 0;
    while (zeros < src.len and src[zeros] == 0) zeros += 1;
    // base-58 digits, least significant first (128 bytes need at most 176)
    var digits: [176]u8 = undefined;
    var n: usize = 0;
    for (src[zeros..]) |b| {
        var carry: u32 = b;
        for (digits[0..n]) |*d| {
            carry += @as(u32, d.*) << 8;
            d.* = @intCast(carry % 58);
            carry /= 58;
        }
        while (carry > 0) {
            digits[n] = @intCast(carry % 58);
            n += 1;
            carry /= 58;
        }
    }
    if (out.len < zeros + n) return error.NoSpace;
    @memset(out[0..zeros], '1');
    for (0..n) |i| out[zeros + i] = alphabet[digits[n - 1 - i]];
    return out[0 .. zeros + n];
}

/// Decodes `s` into `out`; the result is a slice of `out`.
pub fn base58Decode(out: []u8, s: []const u8) Base58Error![]u8 {
    if (s.len > 2 * base58_max_bytes) return error.TooLong;
    var zeros: usize = 0;
    while (zeros < s.len and s[zeros] == '1') zeros += 1;
    // bytes, least significant first
    var bytes: [2 * base58_max_bytes]u8 = undefined;
    var n: usize = 0;
    for (s[zeros..]) |c| {
        const v = alphabet_map[c];
        if (v == 0xff) return error.InvalidCharacter;
        var carry: u32 = v;
        for (bytes[0..n]) |*b| {
            carry += @as(u32, b.*) * 58;
            b.* = @truncate(carry);
            carry >>= 8;
        }
        while (carry > 0) {
            bytes[n] = @truncate(carry);
            n += 1;
            carry >>= 8;
        }
    }
    if (out.len < zeros + n) return error.NoSpace;
    @memset(out[0..zeros], 0);
    for (0..n) |i| out[zeros + i] = bytes[n - 1 - i];
    return out[0 .. zeros + n];
}

/// Decodes `s`, which must give exactly `n` bytes.
pub fn base58DecodeFixed(comptime n: usize, s: []const u8) (Base58Error || error{WrongLength})![n]u8 {
    var buf: [2 * base58_max_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const got = try base58Decode(&buf, s);
    if (got.len != n) return error.WrongLength;
    return got[0..n].*;
}

// ---- public keys ----

pub const Pubkey = struct {
    bytes: [32]u8,

    pub const zero: Pubkey = .{ .bytes = @splat(0) };
    /// The longest base58 form of 32 bytes.
    pub const max_text = 44;

    pub fn parse(s: []const u8) (Base58Error || error{WrongLength})!Pubkey {
        if (s.len > max_text) return error.WrongLength;
        return .{ .bytes = try base58DecodeFixed(32, s) };
    }

    /// For constants: fails the build when `s` is not a key.
    pub fn comptimeParse(comptime s: []const u8) Pubkey {
        const k = comptime blk: {
            @setEvalBranchQuota(100_000);
            break :blk parse(s) catch @compileError("not a base58 public key: " ++ s);
        };
        return k;
    }

    pub fn toBase58(k: Pubkey, buf: *[max_text]u8) []const u8 {
        return base58Encode(buf, &k.bytes) catch unreachable;
    }

    pub fn eql(a: Pubkey, b: Pubkey) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    /// Prints the base58 form ("{f}").
    pub fn format(k: Pubkey, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [max_text]u8 = undefined;
        try w.writeAll(k.toBase58(&buf));
    }
};

// ---- program IDs and other fixed addresses ----

pub const system_program = Pubkey.comptimeParse("11111111111111111111111111111111");
pub const token_program = Pubkey.comptimeParse("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA");
pub const token_2022_program = Pubkey.comptimeParse("TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb");
pub const associated_token_program = Pubkey.comptimeParse("ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL");
pub const compute_budget_program = Pubkey.comptimeParse("ComputeBudget111111111111111111111111111111");
pub const address_lookup_table_program = Pubkey.comptimeParse("AddressLookupTab1e1111111111111111111111111");
pub const sysvar_instructions = Pubkey.comptimeParse("Sysvar1nstructions1111111111111111111111111");
pub const sysvar_rent = Pubkey.comptimeParse("SysvarRent111111111111111111111111111111111");
/// Memo v3, the one in use; v1 and v4 below (solana-program/memo interface/src/lib.rs).
pub const memo_program = Pubkey.comptimeParse("MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr");
pub const memo_v1_program = Pubkey.comptimeParse("Memo1UhkJRfHyvLMcVucJwxXeuD728EqVDDwQDxFMNo");
pub const memo_v4_program = Pubkey.comptimeParse("Memo4c2pN8afCj432Lb7RMVKi9PbQnnW7ewFFaV3oAH");
/// Wrapped SOL (solana-program/token interface/src/native_mint.rs).
pub const native_mint = Pubkey.comptimeParse("So11111111111111111111111111111111111111112");

pub const klend_program = Pubkey.comptimeParse("KLend2g3cP87fffoy8q1mQqGKjrxjC8boSyAYavgmjD");
pub const kvault_program = Pubkey.comptimeParse("KvauGMspG5k6rtzrqqn7WNn3oZdyKqLKwK2XWQ8FLjd");
pub const kfarms_program = Pubkey.comptimeParse("FarmsPZpWu9i7Kky8tPN37rs2TpmMrAZrC7S7vJa91Hr");
pub const scope_program = Pubkey.comptimeParse("HFn8GnPADiny6XqUoWE8uRPPxb29ikn4yTuPa9MF2fWJ");

/// An Anchor instruction's first 8 bytes: sha256("global:<snake_name>")[0..8].
pub fn anchorDiscriminator(comptime name: []const u8) [8]u8 {
    const d = comptime blk: {
        @setEvalBranchQuota(100_000);
        var h: [32]u8 = undefined;
        Sha256.hash("global:" ++ name, &h, .{});
        break :blk h[0..8].*;
    };
    return d;
}

/// Kamino Lending's instructions that yieldmcp knows (klend libs/klend-interface/src/discriminators.rs).
pub const klend_ix = struct {
    pub const deposit_v2 = anchorDiscriminator("deposit_reserve_liquidity_and_obligation_collateral_v2");
    pub const withdraw_v2 = anchorDiscriminator("withdraw_obligation_collateral_and_redeem_reserve_collateral_v2");
    pub const refresh_reserve = anchorDiscriminator("refresh_reserve");
    pub const refresh_reserves_batch = anchorDiscriminator("refresh_reserves_batch");
    pub const refresh_obligation = anchorDiscriminator("refresh_obligation");
    pub const init_obligation = anchorDiscriminator("init_obligation");
    pub const init_user_metadata = anchorDiscriminator("init_user_metadata");
    pub const init_obligation_farms_for_reserve = anchorDiscriminator("init_obligation_farms_for_reserve");
    pub const refresh_obligation_farms_for_reserve = anchorDiscriminator("refresh_obligation_farms_for_reserve");
};

/// Kamino Earn vault instructions that yieldmcp knows.
pub const kvault_ix = struct {
    pub const deposit = anchorDiscriminator("deposit");
    pub const withdraw = anchorDiscriminator("withdraw");
    pub const withdraw_from_available = anchorDiscriminator("withdraw_from_available");
};

// ---- compact-u16 (short_vec) ----

pub const ShortU16Error = error{
    /// The bytes end before the value does.
    Truncated,
    /// A longer encoding than needed (a zero byte after the first).
    Alias,
    /// A third byte that says more follow, or a value above 0xffff.
    Overflow,
};

/// Encodes `v` in 1 to 3 bytes of `buf`.
pub fn shortU16Encode(buf: *[3]u8, v: u16) []const u8 {
    var rem = v;
    var i: usize = 0;
    while (true) {
        var b: u8 = @intCast(rem & 0x7f);
        rem >>= 7;
        if (rem == 0) {
            buf[i] = b;
            return buf[0 .. i + 1];
        }
        b |= 0x80;
        buf[i] = b;
        i += 1;
    }
}

/// Decodes a compact-u16 at the start of `bytes`: the value and how many
/// bytes it took. Only the shortest encoding is accepted.
pub fn shortU16Decode(bytes: []const u8) ShortU16Error!struct { value: u16, len: usize } {
    var val: u32 = 0;
    for (0..3) |nth| {
        if (nth >= bytes.len) return error.Truncated;
        const elem = bytes[nth];
        if (elem == 0 and nth != 0) return error.Alias;
        const done = elem & 0x80 == 0;
        if (nth == 2 and !done) return error.Overflow;
        val |= @as(u32, elem & 0x7f) << @intCast(7 * nth);
        if (val > 0xffff) return error.Overflow;
        if (done) return .{ .value = @intCast(val), .len = nth + 1 };
    }
    unreachable;
}

// ---- messages and transactions ----

/// The largest transaction the network carries (PACKET_DATA_SIZE).
pub const max_transaction_size = 1232;
/// The prefix byte of a versioned message; version 0 is 0x80.
pub const version_prefix: u8 = 0x80;

pub const Version = enum { legacy, v0 };

pub const Header = struct {
    num_required_signatures: u8,
    num_readonly_signed: u8,
    num_readonly_unsigned: u8,
};

/// An instruction as a message holds it: indexes into the account list.
pub const Instruction = struct {
    program_id_index: u8,
    accounts: []const u8,
    data: []const u8,
};

/// A version 0 message's use of one address lookup table.
pub const Lookup = struct {
    table: Pubkey,
    writable: []const u8,
    readonly: []const u8,
};

pub const Message = struct {
    version: Version,
    header: Header,
    account_keys: []const Pubkey,
    recent_blockhash: [32]u8,
    instructions: []const Instruction,
    lookups: []const Lookup = &.{},

    /// Static keys plus every key loaded from lookup tables.
    pub fn accountCount(m: Message) usize {
        var n = m.account_keys.len;
        for (m.lookups) |l| n += l.writable.len + l.readonly.len;
        return n;
    }

    pub fn deinit(m: Message, gpa: Allocator) void {
        gpa.free(m.account_keys);
        gpa.free(m.instructions);
        gpa.free(m.lookups);
    }
};

pub const Transaction = struct {
    signatures: []const [64]u8,
    message: Message,
    /// The signed bytes: the serialized message, with the 0x80 prefix for v0.
    /// A slice of the decoded input.
    message_bytes: []const u8,

    pub fn deinit(t: Transaction, gpa: Allocator) void {
        gpa.free(t.signatures);
        t.message.deinit(gpa);
    }
};

pub const DecodeError = error{
    /// The input ends inside a field.
    Truncated,
    /// A length that is not a canonical compact-u16.
    BadLength,
    /// Bytes after the end of the message.
    TrailingBytes,
    /// A message version other than legacy and 0.
    UnsupportedVersion,
    /// More bytes than a transaction may have.
    TooLarge,
    /// Header counts that do not fit the account keys.
    BadHeader,
    /// An index past the account list, or a program that is the fee
    /// payer or loaded from a lookup table.
    BadIndex,
    /// The number of signatures is not the number the header asks for.
    SignatureCount,
    /// The same key twice among the static keys.
    DuplicateKey,
    /// A lookup that loads nothing, or more than 256 accounts in all.
    BadLookup,
    OutOfMemory,
};

const Reader = struct {
    b: []const u8,
    i: usize = 0,

    fn take(r: *Reader, n: usize) DecodeError![]const u8 {
        if (r.b.len - r.i < n) return error.Truncated;
        const s = r.b[r.i .. r.i + n];
        r.i += n;
        return s;
    }

    fn byte(r: *Reader) DecodeError!u8 {
        return (try r.take(1))[0];
    }

    fn len(r: *Reader) DecodeError!u16 {
        const d = shortU16Decode(r.b[r.i..]) catch |e| return if (e == error.Truncated) error.Truncated else error.BadLength;
        r.i += d.len;
        return d.value;
    }

    fn key(r: *Reader) DecodeError!Pubkey {
        return .{ .bytes = (try r.take(32))[0..32].* };
    }
};

/// Decodes a whole transaction: signatures, then the message, and nothing
/// after. Slices in the result point into `bytes`; free with `deinit`.
pub fn decodeTransaction(gpa: Allocator, bytes: []const u8) DecodeError!Transaction {
    if (bytes.len > max_transaction_size) return error.TooLarge;
    var r: Reader = .{ .b = bytes };
    const nsig = try r.len();
    if (@as(usize, nsig) * 64 > bytes.len) return error.Truncated;
    const sigs = try gpa.alloc([64]u8, nsig);
    errdefer gpa.free(sigs);
    for (sigs) |*s| s.* = (try r.take(64))[0..64].*;
    const start = r.i;
    const m = try readMessage(gpa, &r);
    errdefer m.deinit(gpa);
    if (r.i != bytes.len) return error.TrailingBytes;
    if (sigs.len != m.header.num_required_signatures) return error.SignatureCount;
    return .{ .signatures = sigs, .message = m, .message_bytes = bytes[start..] };
}

/// Decodes a message alone (the signed bytes), with nothing after it.
pub fn decodeMessage(gpa: Allocator, bytes: []const u8) DecodeError!Message {
    if (bytes.len > max_transaction_size) return error.TooLarge;
    var r: Reader = .{ .b = bytes };
    const m = try readMessage(gpa, &r);
    errdefer m.deinit(gpa);
    if (r.i != bytes.len) return error.TrailingBytes;
    return m;
}

fn readMessage(gpa: Allocator, r: *Reader) DecodeError!Message {
    var version: Version = .legacy;
    const first = try r.byte();
    var header: Header = undefined;
    if (first & version_prefix != 0) {
        if (first != version_prefix) return error.UnsupportedVersion;
        version = .v0;
        header.num_required_signatures = try r.byte();
    } else header.num_required_signatures = first;
    header.num_readonly_signed = try r.byte();
    header.num_readonly_unsigned = try r.byte();

    const nkeys = try r.len();
    if (@as(usize, nkeys) * 32 > r.b.len) return error.Truncated;
    const keys = try gpa.alloc(Pubkey, nkeys);
    errdefer gpa.free(keys);
    for (keys) |*k| k.* = try r.key();
    const blockhash = (try r.take(32))[0..32].*;

    const nix = try r.len();
    if (nix > r.b.len) return error.Truncated;
    const ixs = try gpa.alloc(Instruction, nix);
    errdefer gpa.free(ixs);
    for (ixs) |*ix| {
        ix.program_id_index = try r.byte();
        ix.accounts = try r.take(try r.len());
        ix.data = try r.take(try r.len());
    }

    var lookups: []Lookup = &.{};
    if (version == .v0) {
        const nl = try r.len();
        if (@as(usize, nl) * 34 > r.b.len) return error.Truncated;
        lookups = try gpa.alloc(Lookup, nl);
        errdefer gpa.free(lookups);
        for (lookups) |*l| {
            l.table = try r.key();
            l.writable = try r.take(try r.len());
            l.readonly = try r.take(try r.len());
        }
    }
    errdefer gpa.free(lookups);
    const m: Message = .{
        .version = version,
        .header = header,
        .account_keys = keys,
        .recent_blockhash = blockhash,
        .instructions = ixs,
        .lookups = lookups,
    };
    try sanitize(m);
    return m;
}

/// The checks anza's Message::sanitize makes (v0/mod.rs), and no
/// duplicate static keys.
fn sanitize(m: Message) DecodeError!void {
    const h = m.header;
    const nstatic = m.account_keys.len;
    if (@as(usize, h.num_required_signatures) + h.num_readonly_unsigned > nstatic) return error.BadHeader;
    // at least one writable signer: the fee payer
    if (h.num_readonly_signed >= h.num_required_signatures) return error.BadHeader;
    if (nstatic == 0) return error.BadHeader;
    var total: usize = nstatic;
    for (m.lookups) |l| {
        if (l.writable.len + l.readonly.len == 0) return error.BadLookup;
        total += l.writable.len + l.readonly.len;
    }
    if (total > 256) return error.BadLookup;
    for (m.instructions) |ix| {
        // programs come from static keys only, and never the fee payer
        if (ix.program_id_index >= nstatic or ix.program_id_index == 0) return error.BadIndex;
        for (ix.accounts) |a| if (a >= total) return error.BadIndex;
    }
    for (m.account_keys, 0..) |a, i| {
        for (m.account_keys[i + 1 ..]) |b| if (a.eql(b)) return error.DuplicateKey;
    }
}

pub const EncodeError = error{
    /// A list longer than a compact-u16 holds.
    TooLong,
    /// Lookups in a legacy message.
    LegacyLookups,
    OutOfMemory,
};

fn putLen(list: *std.ArrayList(u8), gpa: Allocator, n: usize) EncodeError!void {
    if (n > 0xffff) return error.TooLong;
    var buf: [3]u8 = undefined;
    try list.appendSlice(gpa, shortU16Encode(&buf, @intCast(n)));
}

/// Appends the serialized message (the signed bytes) to `list`. Exactly
/// the inverse of decoding; it does not check the message makes sense, so
/// the tests and the stand-in can build bad ones.
pub fn writeMessage(list: *std.ArrayList(u8), gpa: Allocator, m: Message) EncodeError!void {
    if (m.version == .legacy and m.lookups.len > 0) return error.LegacyLookups;
    if (m.version == .v0) try list.append(gpa, version_prefix);
    try list.appendSlice(gpa, &.{ m.header.num_required_signatures, m.header.num_readonly_signed, m.header.num_readonly_unsigned });
    try putLen(list, gpa, m.account_keys.len);
    for (m.account_keys) |k| try list.appendSlice(gpa, &k.bytes);
    try list.appendSlice(gpa, &m.recent_blockhash);
    try putLen(list, gpa, m.instructions.len);
    for (m.instructions) |ix| {
        try list.append(gpa, ix.program_id_index);
        try putLen(list, gpa, ix.accounts.len);
        try list.appendSlice(gpa, ix.accounts);
        try putLen(list, gpa, ix.data.len);
        try list.appendSlice(gpa, ix.data);
    }
    if (m.version == .v0) {
        try putLen(list, gpa, m.lookups.len);
        for (m.lookups) |l| {
            try list.appendSlice(gpa, &l.table.bytes);
            try putLen(list, gpa, l.writable.len);
            try list.appendSlice(gpa, l.writable);
            try putLen(list, gpa, l.readonly.len);
            try list.appendSlice(gpa, l.readonly);
        }
    }
}

/// The serialized message. Caller frees.
pub fn encodeMessage(gpa: Allocator, m: Message) EncodeError![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try writeMessage(&list, gpa, m);
    return list.toOwnedSlice(gpa);
}

/// The serialized transaction: signatures, then the message. Caller frees.
pub fn encodeTransaction(gpa: Allocator, signatures: []const [64]u8, m: Message) EncodeError![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try putLen(&list, gpa, signatures.len);
    for (signatures) |s| try list.appendSlice(gpa, &s);
    try writeMessage(&list, gpa, m);
    return list.toOwnedSlice(gpa);
}

/// An account an instruction takes, by key, for building messages.
pub const AccountMeta = struct { key: Pubkey, signer: bool = false, writable: bool = false };

/// An instruction by keys, for building messages.
pub const BuildInstruction = struct {
    program: Pubkey,
    accounts: []const AccountMeta,
    data: []const u8,
};

/// A lookup table offered to `compileMessage`: its address and contents.
pub const BuildTable = struct { key: Pubkey, addresses: []const Pubkey };

/// Builds a message from instructions, as the SDKs do: the payer first,
/// then signers that write, signers that only read, other accounts that
/// write, others that only read (each group in order of first use).
/// With `table` (v0 only), accounts that are neither signers nor programs
/// and are in the table are loaded from it instead. Everything is
/// allocated in `arena`.
pub fn compileMessage(arena: Allocator, version: Version, payer: Pubkey, ixs: []const BuildInstruction, blockhash: [32]u8, table: ?BuildTable) error{ OutOfMemory, TooManyAccounts, LegacyLookups }!Message {
    if (version == .legacy and table != null) return error.LegacyLookups;
    const Entry = struct { key: Pubkey, signer: bool, writable: bool, program: bool, lut: ?u8 = null };
    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(arena, .{ .key = payer, .signer = true, .writable = true, .program = false });
    const add = struct {
        fn f(a: Allocator, list: *std.ArrayList(Entry), e: Entry) !void {
            for (list.items) |*x| if (x.key.eql(e.key)) {
                x.signer = x.signer or e.signer;
                x.writable = x.writable or e.writable;
                x.program = x.program or e.program;
                return;
            };
            try list.append(a, e);
        }
    }.f;
    for (ixs) |ix| {
        for (ix.accounts) |m| try add(arena, &entries, .{ .key = m.key, .signer = m.signer, .writable = m.writable, .program = false });
        try add(arena, &entries, .{ .key = ix.program, .signer = false, .writable = false, .program = true });
    }
    if (table) |t| for (entries.items) |*e| {
        if (e.signer or e.program) continue;
        for (t.addresses, 0..) |a, i| if (a.eql(e.key) and i < 256) {
            e.lut = @intCast(i);
            break;
        };
    };
    // the order of the final account list
    var order: std.ArrayList(usize) = .empty;
    var header: Header = .{ .num_required_signatures = 0, .num_readonly_signed = 0, .num_readonly_unsigned = 0 };
    for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true }, .{ false, false } }) |g| {
        for (entries.items, 0..) |e, i| if (e.lut == null and e.signer == g[0] and e.writable == g[1]) {
            try order.append(arena, i);
            if (g[0]) header.num_required_signatures += 1;
            if (g[0] and !g[1]) header.num_readonly_signed += 1;
            if (!g[0] and !g[1]) header.num_readonly_unsigned += 1;
        };
    }
    const nstatic = order.items.len;
    var w_idx: std.ArrayList(u8) = .empty;
    var r_idx: std.ArrayList(u8) = .empty;
    for ([_]bool{ true, false }) |writable| {
        for (entries.items, 0..) |e, i| if (e.lut != null and e.writable == writable) {
            try order.append(arena, i);
            try (if (writable) &w_idx else &r_idx).append(arena, e.lut.?);
        };
    }
    if (order.items.len > 256) return error.TooManyAccounts;
    const keys = try arena.alloc(Pubkey, nstatic);
    for (keys, order.items[0..nstatic]) |*k, i| k.* = entries.items[i].key;
    const out_ixs = try arena.alloc(Instruction, ixs.len);
    for (ixs, out_ixs) |ix, *o| {
        const idx = try arena.alloc(u8, ix.accounts.len);
        for (ix.accounts, idx) |m, *d| {
            d.* = for (order.items, 0..) |e, pos| {
                if (entries.items[e].key.eql(m.key)) break @intCast(pos);
            } else unreachable;
        }
        const pid: u8 = for (order.items, 0..) |e, pos| {
            if (entries.items[e].key.eql(ix.program)) break @intCast(pos);
        } else unreachable;
        o.* = .{ .program_id_index = pid, .accounts = idx, .data = ix.data };
    }
    var lookups: []Lookup = &.{};
    if (table) |t| if (w_idx.items.len + r_idx.items.len > 0) {
        lookups = try arena.alloc(Lookup, 1);
        lookups[0] = .{ .table = t.key, .writable = w_idx.items, .readonly = r_idx.items };
    };
    return .{
        .version = version,
        .header = header,
        .account_keys = keys,
        .recent_blockhash = blockhash,
        .instructions = out_ixs,
        .lookups = lookups,
    };
}

// ---- keys and signatures ----

pub const KeyError = error{
    /// Not base58, or not 32 or 64 bytes.
    BadKey,
    /// A 64-byte key whose second half is not the public key of its first.
    KeyMismatch,
};

/// A wallet's key. Never print or log it; only `pubkey()`.
pub const Keypair = struct {
    kp: Ed25519.KeyPair,

    /// From a 32-byte seed.
    pub fn fromSeed(seed: [32]u8) KeyError!Keypair {
        return .{ .kp = Ed25519.KeyPair.generateDeterministic(seed) catch return error.BadKey };
    }

    /// From 64 bytes, seed then public key, as wallets export it. The
    /// public key must be the one the seed gives.
    pub fn fromSecretKey(bytes: [64]u8) KeyError!Keypair {
        const k = try fromSeed(bytes[0..32].*);
        if (!std.crypto.timing_safe.eql([32]u8, k.kp.public_key.toBytes(), bytes[32..64].*)) return error.KeyMismatch;
        return k;
    }

    /// From base58 text (surrounding white space ignored) of a 32-byte
    /// seed or a 64-byte secret key.
    pub fn fromBase58(text: []const u8) KeyError!Keypair {
        const t = std.mem.trim(u8, text, " \t\r\n");
        var buf: [2 * base58_max_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = base58Decode(&buf, t) catch return error.BadKey;
        return switch (got.len) {
            32 => fromSeed(got[0..32].*),
            64 => fromSecretKey(got[0..64].*),
            else => error.BadKey,
        };
    }

    pub fn pubkey(k: Keypair) Pubkey {
        return .{ .bytes = k.kp.public_key.toBytes() };
    }

    /// An Ed25519 signature of `msg` (deterministic, RFC 8032).
    pub fn sign(k: Keypair, msg: []const u8) [64]u8 {
        // fails only for a key pair whose halves differ, which the
        // constructors above never make
        const sig = k.kp.sign(msg, null) catch unreachable;
        return sig.toBytes();
    }
};

/// Whether `sig` is `key`'s signature of `msg` (strict verification).
pub fn verifySignature(key: Pubkey, msg: []const u8, sig: [64]u8) bool {
    const pk = Ed25519.PublicKey.fromBytes(key.bytes) catch return false;
    Ed25519.Signature.fromBytes(sig).verifyStrict(msg, pk) catch return false;
    return true;
}

pub const SignError = DecodeError || error{
    /// The key is not among the transaction's required signers.
    NotASigner,
};

/// Signs the encoded transaction `raw` in place with `k`: the signature
/// goes into the slot of `k`'s key among the required signers. Returns the
/// signature (the transaction's ID when `k` is the fee payer).
pub fn signTransaction(gpa: Allocator, raw: []u8, k: Keypair) SignError![64]u8 {
    const tx = try decodeTransaction(gpa, raw);
    defer tx.deinit(gpa);
    const me = k.pubkey();
    const n = tx.message.header.num_required_signatures;
    const slot = for (tx.message.account_keys[0..n], 0..) |key, i| {
        if (key.eql(me)) break i;
    } else return error.NotASigner;
    const sig = k.sign(tx.message_bytes);
    var lb: [3]u8 = undefined;
    const off = shortU16Encode(&lb, @intCast(tx.signatures.len)).len + 64 * slot;
    @memcpy(raw[off .. off + 64], &sig);
    return sig;
}

/// Whether every required signature of `tx` is valid.
pub fn verifyTransaction(tx: Transaction) bool {
    for (tx.signatures, 0..) |s, i| {
        if (!verifySignature(tx.message.account_keys[i], tx.message_bytes, s)) return false;
    }
    return true;
}

// ---- address lookup tables ----

/// LOOKUP_TABLE_META_SIZE: the header before the addresses.
pub const lookup_table_meta_size = 56;
pub const lookup_table_max_addresses = 256;

/// A lookup table account's data, as address-lookup-table-interface
/// state.rs lays it out (bincode): u32 1 (LookupTable), deactivation slot
/// u64, last extended slot u64, its start index u8, authority as an
/// Option (tag byte, then 32 bytes when 1), padding u16; addresses from
/// byte 56, 32 bytes each.
pub const LookupTable = struct {
    /// u64 max while the table is active.
    deactivation_slot: u64,
    last_extended_slot: u64,
    authority: ?Pubkey,
    /// The raw addresses, 32 bytes each (a slice of the account data).
    raw: []const u8,

    pub fn len(t: LookupTable) usize {
        return t.raw.len / 32;
    }

    pub fn get(t: LookupTable, i: usize) ?Pubkey {
        if (i >= t.len()) return null;
        return .{ .bytes = t.raw[i * 32 ..][0..32].* };
    }
};

pub const TableError = error{NotALookupTable};

pub fn parseLookupTable(data: []const u8) TableError!LookupTable {
    if (data.len < lookup_table_meta_size) return error.NotALookupTable;
    if (std.mem.readInt(u32, data[0..4], .little) != 1) return error.NotALookupTable;
    const rest = data[lookup_table_meta_size..];
    if (rest.len % 32 != 0 or rest.len / 32 > lookup_table_max_addresses) return error.NotALookupTable;
    const authority: ?Pubkey = switch (data[21]) {
        0 => null,
        1 => .{ .bytes = data[22..54].* },
        else => return error.NotALookupTable,
    };
    return .{
        .deactivation_slot = std.mem.readInt(u64, data[4..12], .little),
        .last_extended_slot = std.mem.readInt(u64, data[12..20], .little),
        .authority = authority,
        .raw = rest,
    };
}

/// A lookup table account's data, for the tests and the stand-in. Caller frees.
pub fn encodeLookupTable(gpa: Allocator, authority: ?Pubkey, addresses: []const Pubkey) error{ OutOfMemory, TooLong }![]u8 {
    if (addresses.len > lookup_table_max_addresses) return error.TooLong;
    const out = try gpa.alloc(u8, lookup_table_meta_size + 32 * addresses.len);
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], 1, .little);
    std.mem.writeInt(u64, out[4..12], std.math.maxInt(u64), .little);
    if (authority) |a| {
        out[21] = 1;
        out[22..54].* = a.bytes;
    }
    for (addresses, 0..) |a, i| out[lookup_table_meta_size + 32 * i ..][0..32].* = a.bytes;
    return out;
}

/// One account of a transaction, resolved.
pub const Account = struct {
    key: Pubkey,
    signer: bool,
    /// As the message asks (before the runtime demotes programs and
    /// reserved accounts to read-only).
    writable: bool,
};

pub const TableRef = struct { key: Pubkey, table: LookupTable };

pub const ResolveError = error{
    /// A lookup names a table not in `tables`.
    MissingTable,
    /// A lookup index past the table's end.
    BadIndex,
    /// The same account twice in the full list.
    DuplicateKey,
    OutOfMemory,
};

/// The message's full account list: static keys, then every lookup's
/// writable entries, then every lookup's read-only entries, with the
/// signer and writable flags. Caller frees.
pub fn resolveAccounts(gpa: Allocator, m: Message, tables: []const TableRef) ResolveError![]Account {
    const out = try gpa.alloc(Account, m.accountCount());
    errdefer gpa.free(out);
    const h = m.header;
    const nstatic = m.account_keys.len;
    const nsig: usize = h.num_required_signatures;
    for (m.account_keys, 0..) |k, i| {
        const writable = if (i < nsig)
            i < nsig - h.num_readonly_signed
        else
            i - nsig < (nstatic - nsig) -| h.num_readonly_unsigned;
        out[i] = .{ .key = k, .signer = i < nsig, .writable = writable };
    }
    var n = nstatic;
    for ([_]bool{ true, false }) |writable| {
        for (m.lookups) |l| {
            const t = for (tables) |t| {
                if (t.key.eql(l.table)) break t.table;
            } else return error.MissingTable;
            for (if (writable) l.writable else l.readonly) |idx| {
                out[n] = .{ .key = t.get(idx) orelse return error.BadIndex, .signer = false, .writable = writable };
                n += 1;
            }
        }
    }
    for (out, 0..) |a, i| {
        for (out[i + 1 ..]) |b| if (a.key.eql(b.key)) return error.DuplicateKey;
    }
    return out;
}

// ---- program derived addresses ----

pub const max_seed_len = 32;
pub const max_seeds = 16;
const pda_marker = "ProgramDerivedAddress";

/// Whether 32 bytes are an Ed25519 point, as Solana decides it
/// (solana-ed25519 CompressedEdwardsY::is_valid_vartime, "equivalent to
/// decompress().is_some()"): y from the low 255 bits, reduced mod p, has a
/// square root x; the sign bit is not looked at. std's fromBytes also
/// refuses x = 0 with the sign bit set, so the sign bit is cleared first.
pub fn isOnCurve(bytes: [32]u8) bool {
    var s = bytes;
    s[31] &= 0x7f;
    _ = std.crypto.ecc.Edwards25519.fromBytes(s) catch return false;
    return true;
}

pub const PdaError = error{
    /// More than 16 seeds or a seed over 32 bytes.
    BadSeeds,
    /// The hash is a curve point, so it can not be a program address.
    OnCurve,
    /// No bump from 255 down to 0 gives an address off the curve.
    NoBump,
};

/// sha256(seeds..., program_id, "ProgramDerivedAddress"), refused when on
/// the curve (anza address create_program_address).
pub fn createProgramAddress(seeds: []const []const u8, program_id: Pubkey) PdaError!Pubkey {
    if (seeds.len > max_seeds) return error.BadSeeds;
    var h = Sha256.init(.{});
    for (seeds) |s| {
        if (s.len > max_seed_len) return error.BadSeeds;
        h.update(s);
    }
    h.update(&program_id.bytes);
    h.update(pda_marker);
    var out: [32]u8 = undefined;
    h.final(&out);
    if (isOnCurve(out)) return error.OnCurve;
    return .{ .bytes = out };
}

/// The first bump from 255 down that gives an address off the curve.
pub fn findProgramAddress(seeds: []const []const u8, program_id: Pubkey) PdaError!struct { key: Pubkey, bump: u8 } {
    if (seeds.len >= max_seeds) return error.BadSeeds;
    var with_bump: [max_seeds][]const u8 = undefined;
    @memcpy(with_bump[0..seeds.len], seeds);
    var bump: u8 = 255;
    while (true) : (bump -= 1) {
        const b = [1]u8{bump};
        with_bump[seeds.len] = &b;
        if (createProgramAddress(with_bump[0 .. seeds.len + 1], program_id)) |k| {
            return .{ .key = k, .bump = bump };
        } else |e| if (e != error.OnCurve) return e;
        if (bump == 0) return error.NoBump;
    }
}

/// The associated token account of `wallet` for `mint` under `token_prog`
/// (Token or Token-2022): seeds [wallet, token program, mint].
pub fn associatedTokenAddress(wallet: Pubkey, token_prog: Pubkey, mint: Pubkey) Pubkey {
    const r = findProgramAddress(&.{ &wallet.bytes, &token_prog.bytes, &mint.bytes }, associated_token_program) catch unreachable;
    return r.key;
}

// ---- SPL token accounts ----

/// spl-token Account::LEN.
pub const token_account_len = 165;

pub const TokenAccount = struct { mint: Pubkey, owner: Pubkey, amount: u64 };

/// The mint (bytes 0..32), owner (32..64) and amount (u64 LE at 64) of a
/// token account's data (solana-program/token interface/src/state.rs).
/// The data must be 165 bytes, or longer with the Token-2022 account type
/// byte (2) at 165, but not 355 (a multisig); the state byte at 108 must
/// say initialized (1) or frozen (2).
pub fn parseTokenAccount(data: []const u8) error{NotATokenAccount}!TokenAccount {
    if (data.len < token_account_len) return error.NotATokenAccount;
    if (data.len > token_account_len and (data.len == 355 or data[token_account_len] != 2)) return error.NotATokenAccount;
    if (data[108] != 1 and data[108] != 2) return error.NotATokenAccount;
    return .{
        .mint = .{ .bytes = data[0..32].* },
        .owner = .{ .bytes = data[32..64].* },
        .amount = std.mem.readInt(u64, data[64..72], .little),
    };
}

// ---- tests ----

const testing = std.testing;

fn testKey(n: u8) Pubkey {
    var k: Pubkey = .{ .bytes = @splat(n) };
    k.bytes[0] = 0xA0 ^ n;
    return k;
}

test "base58_known_answers" {
    // The System program is 32 zero bytes (sdk-ids/src/lib.rs, "11111111111111111111111111111111").
    const sys = try Pubkey.parse("11111111111111111111111111111111");
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &sys.bytes);
    var buf: [Pubkey.max_text]u8 = undefined;
    try testing.expectEqualStrings("11111111111111111111111111111111", sys.toBase58(&buf));
    // leading zeros are leading '1's
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("", try base58Encode(&out, ""));
    try testing.expectEqualStrings("111", try base58Encode(&out, &.{ 0, 0, 0 }));
    try testing.expectEqualStrings("1z", try base58Encode(&out, &.{ 0, 57 }));
    try testing.expectEqualStrings("21", try base58Encode(&out, &.{58}));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 0 }, try base58Decode(&out, "15R"));
    // every constant reads back as itself
    for ([_][]const u8{
        "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA", "So11111111111111111111111111111111111111112",
        "KLend2g3cP87fffoy8q1mQqGKjrxjC8boSyAYavgmjD", "SysvarRent111111111111111111111111111111111",
    }) |s| {
        const k = try Pubkey.parse(s);
        try testing.expectEqualStrings(s, k.toBase58(&buf));
    }
}

test "base58_refuses_what_is_not_base58" {
    var out: [64]u8 = undefined;
    try testing.expectError(error.InvalidCharacter, base58Decode(&out, "0OIl"));
    try testing.expectError(error.InvalidCharacter, base58Decode(&out, "abc def"));
    try testing.expectError(error.WrongLength, Pubkey.parse("1111111111111111111111111111111"));
    try testing.expectError(error.WrongLength, Pubkey.parse("2"++"2222222222"++"2222222222"++"2222222222"++"2222222222"++"2222"));
    try testing.expectError(error.NoSpace, base58Decode(out[0..2], "zzzzzz"));
    try testing.expectError(error.TooLong, base58Encode(&out, &@as([129]u8, @splat(1))));
    // a 64-byte value round-trips
    var sixty_four: [64]u8 = undefined;
    for (&sixty_four, 0..) |*b, i| b.* = @intCast(i * 3);
    var text: [100]u8 = undefined;
    const t = try base58Encode(&text, &sixty_four);
    try testing.expectEqualSlices(u8, &sixty_four, &(try base58DecodeFixed(64, t)));
}

// Known answers from anza-xyz/solana-sdk short-vec/src/lib.rs
// (test_short_vec_encode_len, test_short_u16_decode).
test "compact_u16_known_answers" {
    const cases = [_]struct { v: u16, b: []const u8 }{
        .{ .v = 0x0, .b = &.{0x0} },          .{ .v = 0x7f, .b = &.{0x7f} },
        .{ .v = 0x80, .b = &.{ 0x80, 0x01 } }, .{ .v = 0xff, .b = &.{ 0xff, 0x01 } },
        .{ .v = 0x100, .b = &.{ 0x80, 0x02 } }, .{ .v = 0x7ff, .b = &.{ 0xff, 0x0f } },
        .{ .v = 0x3fff, .b = &.{ 0xff, 0x7f } }, .{ .v = 0x4000, .b = &.{ 0x80, 0x80, 0x01 } },
        .{ .v = 0x7fff, .b = &.{ 0xff, 0xff, 0x01 } }, .{ .v = 0xffff, .b = &.{ 0xff, 0xff, 0x03 } },
    };
    for (cases) |c| {
        var buf: [3]u8 = undefined;
        try testing.expectEqualSlices(u8, c.b, shortU16Encode(&buf, c.v));
        const d = try shortU16Decode(c.b);
        try testing.expectEqual(c.v, d.value);
        try testing.expectEqual(c.b.len, d.len);
    }
}

test "compact_u16_refuses_aliases_overflow_and_short_input" {
    const bad = [_][]const u8{
        &.{ 0x80, 0x00 },       &.{ 0x80, 0x80, 0x00 }, &.{ 0xff, 0x00 },       &.{ 0xff, 0x80, 0x00 },
        &.{ 0x80, 0x81, 0x00 }, &.{ 0xff, 0x81, 0x00 }, &.{ 0x80, 0x82, 0x00 }, &.{ 0xff, 0x8f, 0x00 },
        &.{ 0xff, 0xff, 0x00 }, &.{},                    &.{0x80},               &.{ 0x80, 0x80, 0x80, 0x00 },
        &.{ 0x80, 0x80, 0x04 }, &.{ 0x80, 0x80, 0x06 }, &.{ 0x81, 0x80, 0x00 },
    };
    for (bad) |b| try testing.expect(std.meta.isError(shortU16Decode(b)));
    try testing.expectError(error.Truncated, shortU16Decode(&.{0x80}));
    try testing.expectError(error.Alias, shortU16Decode(&.{ 0x80, 0x00 }));
    try testing.expectError(error.Overflow, shortU16Decode(&.{ 0x80, 0x80, 0x04 }));
}

/// A version 0 message for the tests: payer, two static accounts, two
/// programs, one lookup.
fn sampleMessage(payer: Pubkey) Message {
    const S = struct {
        var keys: [5]Pubkey = undefined;
        const ixs = [_]Instruction{
            .{ .program_id_index = 3, .accounts = &.{ 0, 1, 5 }, .data = &.{ 2, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8 } },
            .{ .program_id_index = 4, .accounts = &.{ 2, 6 }, .data = &.{} },
        };
        var lookups = [_]Lookup{.{ .table = undefined, .writable = &.{3}, .readonly = &.{7} }};
    };
    S.keys = .{ payer, testKey(1), testKey(2), system_program, token_program };
    S.lookups[0].table = testKey(9);
    return .{
        .version = .v0,
        .header = .{ .num_required_signatures = 1, .num_readonly_signed = 0, .num_readonly_unsigned = 2 },
        .account_keys = &S.keys,
        .recent_blockhash = @splat(7),
        .instructions = &S.ixs,
        .lookups = &S.lookups,
    };
}

test "a_v0_transaction_round_trips_byte_for_byte" {
    const gpa = testing.allocator;
    const m = sampleMessage(testKey(0));
    const sigs = [_][64]u8{@splat(0)};
    const raw = try encodeTransaction(gpa, &sigs, m);
    defer gpa.free(raw);
    try testing.expectEqual(@as(u8, 0x80), raw[1 + 64]);
    const tx = try decodeTransaction(gpa, raw);
    defer tx.deinit(gpa);
    try testing.expectEqual(Version.v0, tx.message.version);
    try testing.expectEqual(@as(usize, 5), tx.message.account_keys.len);
    try testing.expectEqual(@as(usize, 2), tx.message.instructions.len);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 5 }, tx.message.instructions[0].accounts);
    try testing.expectEqualSlices(u8, &.{3}, tx.message.lookups[0].writable);
    try testing.expectEqual(@as(usize, 7), tx.message.accountCount());
    const again = try encodeTransaction(gpa, tx.signatures, tx.message);
    defer gpa.free(again);
    try testing.expectEqualSlices(u8, raw, again);
    const mb = try encodeMessage(gpa, m);
    defer gpa.free(mb);
    try testing.expectEqualSlices(u8, mb, tx.message_bytes);
    const m2 = try decodeMessage(gpa, mb);
    defer m2.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), m2.lookups.len);
}

// The example transactions in solana-foundation/solana-com
// apps/docs/content/docs/en/rpc/http/{simulatetransaction,sendtransaction}.mdx.
test "the_rpc_documentation_example_transactions_decode_and_round_trip" {
    const gpa = testing.allocator;
    const examples = [_][]const u8{
        "AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAEEjNmKiZGiOtSZ+g0//wH5kEQo3+UzictY+KlLV8hjXcs44M/Xnr+1SlZsqS6cFMQc46yj9PIsxqkycxJmXT+veJjIvefX4nhY9rY+B5qreeqTHu4mG6Xtxr5udn4MN8PnBt324e51j94YQl285GzN2rYa/E2DuQ0n/r35KNihi/zamQ6EeyeeVDvPVgUO2W3Lgt9hT+CfyqHvIa11egFPCgEDAwIBAAkDZAAAAAAAAAA=",
        "AX9ymHgILTd01GtdBsbQZ9by5D4z4UWh+1Tsh6LDuPHuZk/Z8LrIwoKZRp3le2RTb5lywL1xcJGQ8u3M3U0tyAgBAAEDXCL+JarHftfP5QgsRxpEsr+/YiRWQeCz7PI3jfzeppEvUc61u+TNHri9ChQdLN2evWGx+1O3MwbPFKV5rIqlxAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAvOdVbvGn3R+uBkugNCq8C/Texc7ILBoYjbn4aVQV0OgBAgIAAQwCAAAAQEIPAAAAAAA=",
    };
    for (examples, 0..) |b64, n| {
        const D = std.base64.standard.Decoder;
        const raw = try gpa.alloc(u8, try D.calcSizeForSlice(b64));
        defer gpa.free(raw);
        try D.decode(raw, b64);
        const tx = try decodeTransaction(gpa, raw);
        defer tx.deinit(gpa);
        try testing.expectEqual(Version.legacy, tx.message.version);
        try testing.expectEqual(@as(usize, 1), tx.signatures.len);
        const again = try encodeTransaction(gpa, tx.signatures, tx.message);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, raw, again);
        if (n == 1) {
            // a System transfer of 1,000,000 lamports, signed by its payer
            try testing.expect(tx.message.account_keys[2].eql(system_program));
            const ix = tx.message.instructions[0];
            try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0x40, 0x42, 0x0f, 0, 0, 0, 0, 0 }, ix.data);
            try testing.expect(verifyTransaction(tx));
        }
    }
}

test "malformed_transactions_are_refused_not_read_past_their_end" {
    const gpa = testing.allocator;
    const m = sampleMessage(testKey(0));
    const sigs = [_][64]u8{@splat(0)};
    const raw = try encodeTransaction(gpa, &sigs, m);
    defer gpa.free(raw);
    // every cut is refused
    for (0..raw.len) |cut| try testing.expect(std.meta.isError(decodeTransaction(gpa, raw[0..cut])));
    // a byte after the end
    const longer = try std.mem.concat(gpa, u8, &.{ raw, &.{0} });
    defer gpa.free(longer);
    try testing.expectError(error.TrailingBytes, decodeTransaction(gpa, longer));
    // version 1 (0x81) is not read
    const v1 = try gpa.dupe(u8, raw);
    defer gpa.free(v1);
    v1[65] = 0x81;
    try testing.expectError(error.UnsupportedVersion, decodeTransaction(gpa, v1));
    // too large
    const big = try gpa.alloc(u8, max_transaction_size + 1);
    defer gpa.free(big);
    @memset(big, 0);
    try testing.expectError(error.TooLarge, decodeTransaction(gpa, big));
    // every single-byte change gives an error or a transaction, never a crash
    const fuzz = try gpa.dupe(u8, raw);
    defer gpa.free(fuzz);
    for (0..fuzz.len) |i| {
        for ([_]u8{ 0, 1, 0x7f, 0x80, 0xff }) |v| {
            const old = fuzz[i];
            fuzz[i] = v;
            if (decodeTransaction(gpa, fuzz)) |t| t.deinit(gpa) else |_| {}
            fuzz[i] = old;
        }
    }
}

test "messages_that_break_the_sanitize_rules_are_refused" {
    const gpa = testing.allocator;
    const sigs = [_][64]u8{@splat(0)};
    const Case = struct { e: DecodeError, m: Message };
    var cases: [7]Case = undefined;
    for (&cases) |*c| c.m = sampleMessage(testKey(0));
    cases[0] = .{ .e = error.BadHeader, .m = cases[0].m };
    cases[0].m.header.num_readonly_signed = 1; // no writable fee payer
    cases[1].e = error.BadHeader;
    cases[1].m.header.num_readonly_unsigned = 5;
    cases[2].e = error.BadIndex;
    const bad_prog = [_]Instruction{.{ .program_id_index = 0, .accounts = &.{}, .data = &.{} }};
    cases[2].m.instructions = &bad_prog;
    cases[3].e = error.BadIndex;
    const lut_prog = [_]Instruction{.{ .program_id_index = 5, .accounts = &.{}, .data = &.{} }};
    cases[3].m.instructions = &lut_prog;
    cases[4].e = error.BadIndex;
    const far = [_]Instruction{.{ .program_id_index = 3, .accounts = &.{7}, .data = &.{} }};
    cases[4].m.instructions = &far;
    cases[5].e = error.BadLookup;
    const empty_lookup = [_]Lookup{.{ .table = testKey(9), .writable = &.{}, .readonly = &.{} }};
    cases[5].m.lookups = &empty_lookup;
    cases[6].e = error.DuplicateKey;
    const dup = [_]Pubkey{ testKey(0), testKey(1), testKey(1), system_program, token_program };
    cases[6].m.account_keys = &dup;
    for (cases) |c| {
        const raw = try encodeTransaction(gpa, &sigs, c.m);
        defer gpa.free(raw);
        try testing.expectError(c.e, decodeTransaction(gpa, raw));
    }
    // signatures must be as many as the header asks for
    const m = sampleMessage(testKey(0));
    const two = [_][64]u8{ @splat(0), @splat(0) };
    const raw = try encodeTransaction(gpa, &two, m);
    defer gpa.free(raw);
    try testing.expectError(error.SignatureCount, decodeTransaction(gpa, raw));
    // a legacy message has no lookups
    var legacy = m;
    legacy.version = .legacy;
    try testing.expectError(error.LegacyLookups, encodeMessage(gpa, legacy));
}

test "messages_built_from_instructions_resolve_back_to_their_accounts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payer = testKey(0);
    const ixs = [_]BuildInstruction{
        .{ .program = system_program, .accounts = &.{ .{ .key = payer, .signer = true, .writable = true }, .{ .key = testKey(1), .writable = true } }, .data = &.{ 2, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 } },
        .{ .program = token_program, .accounts = &.{ .{ .key = testKey(2) }, .{ .key = testKey(3), .writable = true }, .{ .key = testKey(1), .writable = true } }, .data = &.{17} },
    };
    const table_addrs = [_]Pubkey{ testKey(9), testKey(2), testKey(3) };
    for ([_]?BuildTable{ null, .{ .key = testKey(8), .addresses = &table_addrs } }) |table| {
        const m = try compileMessage(arena, .v0, payer, &ixs, @splat(1), table);
        const raw = try encodeTransaction(arena, &.{@as([64]u8, @splat(0))}, m);
        const tx = try decodeTransaction(arena, raw);
        var refs: [1]TableRef = undefined;
        var nrefs: usize = 0;
        if (table) |t| {
            refs[0] = .{ .key = t.key, .table = try parseLookupTable(try encodeLookupTable(arena, null, t.addresses)) };
            nrefs = 1;
            try testing.expectEqual(@as(usize, 1), tx.message.lookups.len);
        }
        const accts = try resolveAccounts(arena, tx.message, refs[0..nrefs]);
        for (ixs, tx.message.instructions) |want, got| {
            try testing.expect(accts[got.program_id_index].key.eql(want.program));
            for (want.accounts, got.accounts) |meta, idx| {
                try testing.expect(accts[idx].key.eql(meta.key));
                try testing.expectEqual(meta.signer, accts[idx].signer);
                try testing.expectEqual(meta.writable, accts[idx].writable);
            }
        }
    }
    try testing.expectError(error.LegacyLookups, compileMessage(arena, .legacy, payer, &ixs, @splat(1), .{ .key = testKey(8), .addresses = &table_addrs }));
}

test "keys_from_seed_and_from_64_bytes_sign_and_verify" {
    // RFC 8032 section 7.1, test 1: this seed gives this public key and,
    // for the empty message, this signature.
    var seed: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&seed, "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
    const k = try Keypair.fromSeed(seed);
    var pk: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pk, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    try testing.expectEqualSlices(u8, &pk, &k.pubkey().bytes);
    var want: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    try testing.expectEqualSlices(u8, &want, &k.sign(""));
    try testing.expect(verifySignature(k.pubkey(), "", want));
    try testing.expect(!verifySignature(k.pubkey(), "x", want));

    // 64 bytes: seed then public key, in base58 as wallets export it
    var secret: [64]u8 = undefined;
    secret[0..32].* = seed;
    secret[32..64].* = pk;
    var text: [100]u8 = undefined;
    const t = try base58Encode(&text, &secret);
    const k2 = try Keypair.fromBase58(t);
    try testing.expect(k2.pubkey().eql(k.pubkey()));
    const seed_text = try base58Encode(text[50..], &seed);
    try testing.expect((try Keypair.fromBase58(seed_text)).pubkey().eql(k.pubkey()));
    // a second half that is not the seed's public key is refused
    secret[40] ^= 1;
    try testing.expectError(error.KeyMismatch, Keypair.fromSecretKey(secret));
    const bad = try base58Encode(&text, &secret);
    try testing.expectError(error.KeyMismatch, Keypair.fromBase58(bad));
    try testing.expectError(error.BadKey, Keypair.fromBase58("not-base58!"));
    try testing.expectError(error.BadKey, Keypair.fromBase58("abc"));
}

test "a_transaction_is_signed_in_its_payers_slot" {
    const gpa = testing.allocator;
    const k = try Keypair.fromSeed(@splat(42));
    const m = sampleMessage(k.pubkey());
    const sigs = [_][64]u8{@splat(0)};
    const raw = try encodeTransaction(gpa, &sigs, m);
    defer gpa.free(raw);
    const sig = try signTransaction(gpa, raw, k);
    try testing.expectEqualSlices(u8, &sig, raw[1..65]);
    const tx = try decodeTransaction(gpa, raw);
    defer tx.deinit(gpa);
    // the signed bytes include the 0x80 prefix
    try testing.expectEqual(@as(u8, 0x80), tx.message_bytes[0]);
    try testing.expect(verifyTransaction(tx));
    const other = try Keypair.fromSeed(@splat(43));
    try testing.expectError(error.NotASigner, signTransaction(gpa, raw, other));
}

test "lookup_tables_parse_and_resolve_in_order" {
    const gpa = testing.allocator;
    const addrs = [_]Pubkey{ testKey(20), testKey(21), testKey(22), testKey(23), testKey(24), testKey(25), testKey(26), testKey(27) };
    const data = try encodeLookupTable(gpa, testKey(30), &addrs);
    defer gpa.free(data);
    try testing.expectEqual(@as(usize, 56 + 8 * 32), data.len);
    const t = try parseLookupTable(data);
    try testing.expectEqual(@as(usize, 8), t.len());
    try testing.expect(t.authority.?.eql(testKey(30)));
    try testing.expectEqual(std.math.maxInt(u64), t.deactivation_slot);
    try testing.expect(t.get(7).?.eql(testKey(27)));
    try testing.expect(t.get(8) == null);

    const m = sampleMessage(testKey(0));
    const accts = try resolveAccounts(gpa, m, &.{.{ .key = testKey(9), .table = t }});
    defer gpa.free(accts);
    try testing.expectEqual(@as(usize, 7), accts.len);
    // payer: signer, writable; static 1, 2: writable; programs (3, 4): read-only
    try testing.expect(accts[0].signer and accts[0].writable);
    try testing.expect(!accts[1].signer and accts[1].writable and accts[2].writable);
    try testing.expect(!accts[3].writable and !accts[4].writable);
    // then the lookup's writable entry 3, then its read-only entry 7
    try testing.expect(accts[5].key.eql(testKey(23)) and accts[5].writable);
    try testing.expect(accts[6].key.eql(testKey(27)) and !accts[6].writable);

    try testing.expectError(error.MissingTable, resolveAccounts(gpa, m, &.{}));
    const short = try parseLookupTable(data[0 .. 56 + 3 * 32]);
    try testing.expectError(error.BadIndex, resolveAccounts(gpa, m, &.{.{ .key = testKey(9), .table = short }}));
    // a loaded key that is also a static key
    const dup_addrs = [_]Pubkey{ testKey(1), testKey(1), testKey(1), testKey(1), testKey(1), testKey(1), testKey(1), testKey(2) };
    const dup_data = try encodeLookupTable(gpa, null, &dup_addrs);
    defer gpa.free(dup_data);
    try testing.expectError(error.DuplicateKey, resolveAccounts(gpa, m, &.{.{ .key = testKey(9), .table = try parseLookupTable(dup_data) }}));
}

test "lookup_table_data_that_is_not_a_table_is_refused" {
    var d: [56 + 32]u8 = @splat(0);
    try testing.expectError(error.NotALookupTable, parseLookupTable(&d)); // Uninitialized (0)
    d[0] = 1;
    _ = try parseLookupTable(&d);
    try testing.expectError(error.NotALookupTable, parseLookupTable(d[0..55]));
    try testing.expectError(error.NotALookupTable, parseLookupTable(d[0 .. 56 + 31]));
    d[21] = 2; // an Option tag that is neither None nor Some
    try testing.expectError(error.NotALookupTable, parseLookupTable(&d));
}

// Known answers from anza-xyz/solana-sdk address/src/lib.rs, test_create_program_address.
test "program_addresses_known_answers" {
    const prog = try Pubkey.parse("BPFLoaderUpgradeab1e11111111111111111111111");
    const public_key = try Pubkey.parse("SeedPubey1111111111111111111111111111111111");
    const cases = [_]struct { seeds: []const []const u8, want: []const u8 }{
        .{ .seeds = &.{ "", &.{1} }, .want = "BwqrghZA2htAcqq8dzP1WDAhTXYTYWj7CHxF5j7TDBAe" },
        .{ .seeds = &.{ "\xe2\x98\x89", &.{0} }, .want = "13yWmRpaTR4r5nAktwLqMpRNr28tnVUZw26rTvPSSB19" },
        .{ .seeds = &.{ "Talking", "Squirrels" }, .want = "2fnQrngrQT4SeLcdToJAD96phoEjNL2man2kfRLCASVk" },
        .{ .seeds = &.{ &public_key.bytes, &.{1} }, .want = "976ymqVnfE32QFe6NfGDctSvVa36LWnvYxhU6G2232YL" },
    };
    for (cases) |c| {
        const got = try createProgramAddress(c.seeds, prog);
        try testing.expect(got.eql(try Pubkey.parse(c.want)));
    }
    try testing.expectError(error.BadSeeds, createProgramAddress(&.{&@as([33]u8, @splat(127))}, prog));
    _ = try createProgramAddress(&.{&@as([32]u8, @splat(0))}, prog);
    const seventeen: [17][]const u8 = @splat(&.{1});
    try testing.expectError(error.BadSeeds, createProgramAddress(&seventeen, prog));
    // find gives the bump that create accepts
    const f = try findProgramAddress(&.{ "Lil'", "Bits" }, prog);
    try testing.expect(f.key.eql(try createProgramAddress(&.{ "Lil'", "Bits", &.{f.bump} }, prog)));
}

test "curve_points_known_answers" {
    // address/src/lib.rs test_bytes_are_curve_point_wrong_length: 0x58 then
    // 0x66s (the base point) is on the curve.
    var p: [32]u8 = @splat(0x66);
    p[0] = 0x58;
    try testing.expect(isOnCurve(p));
    // y = 1 (x = 0) is on the curve whatever the sign bit says
    var one: [32]u8 = @splat(0);
    one[0] = 1;
    try testing.expect(isOnCurve(one));
    one[31] = 0x80;
    try testing.expect(isOnCurve(one));
    // y = 2 is not ((y^2-1)/(dy^2+1) has no square root; checked here,
    // not taken from an official source)
    var two: [32]u8 = @splat(0);
    two[0] = 2;
    try testing.expect(!isOnCurve(two));
}

// Known answers from solana-program/associated-token-account
// pinocchio/program/tests/bump.rs: wallets whose canonical ATA bump for
// mint 8N6gdBxJaZUG9cBnSSaHDsx7vMeQ4VR1LmCmk9SCu38s under the Token
// program is 255, 254 and 253, with the bumps skipped on the curve.
test "associated_token_account_bumps_known_answers" {
    const mint = try Pubkey.parse("8N6gdBxJaZUG9cBnSSaHDsx7vMeQ4VR1LmCmk9SCu38s");
    const cases = [_]struct { wallet: []const u8, bump: u8 }{
        .{ .wallet = "1117mWrzzrZr312ebPDHu8tbfMwFNvCvMbr6WepCNG", .bump = 255 },
        .{ .wallet = "111FJo4zLAGU9nzTWa6EnbV4VAmtG4FR8kcokrtZYr", .bump = 254 },
        .{ .wallet = "3zPynWFGj3nyJBtHhCy8UEJoGvbn1TmgHca2afHTSByQ", .bump = 253 },
        .{ .wallet = "931gKnvtYWR12hueG8Zb1yDigAntDghosriFUoK1Fr8P", .bump = 253 },
    };
    for (cases) |c| {
        const w = try Pubkey.parse(c.wallet);
        const r = try findProgramAddress(&.{ &w.bytes, &token_program.bytes, &mint.bytes }, associated_token_program);
        try testing.expectEqual(c.bump, r.bump);
        try testing.expect(r.key.eql(associatedTokenAddress(w, token_program, mint)));
    }
    // for the 253 wallet in the same file, bumps 252 and 251 are on the curve too (lower hint 250)
    const w = try Pubkey.parse("3zPynWFGj3nyJBtHhCy8UEJoGvbn1TmgHca2afHTSByQ");
    for ([_]u8{ 251, 252 }) |b| try testing.expectError(error.OnCurve, createProgramAddress(&.{ &w.bytes, &token_program.bytes, &mint.bytes, &.{b} }, associated_token_program));
    _ = try createProgramAddress(&.{ &w.bytes, &token_program.bytes, &mint.bytes, &.{250} }, associated_token_program);
}

// Known answers from Kamino-Finance/klend-sdk src/@codegen/{klend,kvault}/instructions/*.ts (DISCRIMINATOR).
test "anchor_discriminators_known_answers" {
    try testing.expectEqualSlices(u8, &.{ 216, 224, 191, 27, 204, 151, 102, 175 }, &klend_ix.deposit_v2);
    try testing.expectEqualSlices(u8, &.{ 235, 52, 119, 152, 149, 197, 20, 7 }, &klend_ix.withdraw_v2);
    try testing.expectEqualSlices(u8, &.{ 144, 110, 26, 103, 162, 204, 252, 147 }, &klend_ix.refresh_reserves_batch);
    try testing.expectEqualSlices(u8, &.{ 33, 132, 147, 228, 151, 192, 72, 89 }, &klend_ix.refresh_obligation);
    try testing.expectEqualSlices(u8, &.{ 242, 35, 198, 137, 82, 225, 242, 182 }, &kvault_ix.deposit);
    try testing.expectEqualSlices(u8, &.{ 183, 18, 70, 156, 148, 109, 161, 34 }, &kvault_ix.withdraw);
    try testing.expectEqualSlices(u8, &.{ 19, 131, 112, 155, 170, 220, 34, 57 }, &kvault_ix.withdraw_from_available);
}

test "token_account_data_gives_mint_owner_and_amount" {
    var d: [165]u8 = @splat(0);
    d[0..32].* = testKey(1).bytes;
    d[32..64].* = testKey(2).bytes;
    std.mem.writeInt(u64, d[64..72], 1_234_567, .little);
    d[108] = 1;
    const a = try parseTokenAccount(&d);
    try testing.expect(a.mint.eql(testKey(1)) and a.owner.eql(testKey(2)));
    try testing.expectEqual(@as(u64, 1_234_567), a.amount);
    try testing.expectError(error.NotATokenAccount, parseTokenAccount(d[0..164]));
    d[108] = 0;
    try testing.expectError(error.NotATokenAccount, parseTokenAccount(&d));
    d[108] = 2;
    var ext: [170]u8 = @splat(0);
    @memcpy(ext[0..165], &d);
    try testing.expectError(error.NotATokenAccount, parseTokenAccount(&ext));
    ext[165] = 2; // Token-2022 AccountType::Account
    _ = try parseTokenAccount(&ext);
}
