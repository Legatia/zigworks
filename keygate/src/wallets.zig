//! keygate's wallets: a Solana key made here, kept in the store as
//! "wallet-NAME", never shown except by `export` at a terminal, and used
//! only to sign transactions that pass the checks of the wallet module
//! (txcheck) and the wallet's section in the rules. Every new, sign
//! (signed or refused, with why), export and remove is a line in the log;
//! the key never is.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const wallet = @import("wallet");
const sol = wallet.solana;
const verify = wallet.verify;
const rules = @import("rules.zig");
const store_mod = @import("store.zig");
const gate = @import("gate.zig");
const Pubkey = sol.Pubkey;

pub const Ctx = struct {
    /// For what the store hands back (wiped and freed here).
    gpa: Allocator,
    io: Io,
    store: store_mod.Store,
    log_path: []const u8,
    /// Seconds since 1970, UTC.
    now: i64,
};

/// The seed's length; the store keeps the 32 bytes as they are.
const seed_len = 32;

fn wipe(kp: *sol.Keypair) void {
    std.crypto.secureZero(u8, std.mem.asBytes(kp));
}

/// The wallet's key, or null when none is stored. Wipe it after use.
fn loadKey(ctx: Ctx, name: []const u8) !?sol.Keypair {
    var nb: [64]u8 = undefined;
    const v = (try ctx.store.get(ctx.io, ctx.gpa, rules.storeName(&nb, name))) orelse return null;
    defer {
        std.crypto.secureZero(u8, v);
        ctx.gpa.free(v);
    }
    if (v.len != seed_len) return error.NotAWalletKey;
    return sol.Keypair.fromSeed(v[0..seed_len].*) catch error.NotAWalletKey;
}

// ---- the log ----

const Line = struct {
    action: []const u8,
    result: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    address: ?Pubkey = null,
    kind: ?[]const u8 = null,
    amount: ?u64 = null,
    signature: ?[64]u8 = null,
};

/// `{"time":...,"wallet":NAME,"action":...}`: the order `countSigned` reads.
fn formatLine(w: *Io.Writer, now: i64, name: []const u8, l: Line) !void {
    var tb: [20]u8 = undefined;
    try w.print("{{\"time\":\"{s}\",\"wallet\":", .{gate.isoTime(&tb, now)});
    try gate.jsonString(w, name);
    try w.writeAll(",\"action\":");
    try gate.jsonString(w, l.action);
    if (l.result) |r| {
        try w.writeAll(",\"result\":");
        try gate.jsonString(w, r);
    }
    if (l.kind) |k| try w.print(",\"kind\":\"{s}\"", .{k});
    if (l.amount) |n| try w.print(",\"amount\":\"{d}\"", .{n});
    if (l.address) |k| try w.print(",\"address\":\"{f}\"", .{k});
    if (l.signature) |s| {
        var buf: [90]u8 = undefined;
        try w.print(",\"signature\":\"{s}\"", .{sol.base58Encode(&buf, &s) catch unreachable});
    }
    if (l.reason) |r| {
        try w.writeAll(",\"reason\":");
        try gate.jsonString(w, gate.cut(r, 600));
    }
    try w.writeAll("}\n");
}

fn logLine(ctx: Ctx, name: []const u8, l: Line) !void {
    var lg = try gate.Log.open(ctx.io, ctx.log_path);
    defer lg.close(ctx.io);
    // as long as the line is: escaped, a reason is up to six times its length
    var w: Io.Writer.Allocating = .init(ctx.gpa);
    defer w.deinit();
    try formatLine(&w.writer, ctx.now, name, l);
    try lg.writeBytes(ctx.io, w.written());
}

/// One line of the log read through a reader: its text, or `long` for a
/// line longer than the reader's buffer (no writer of keygate's makes one;
/// a damaged or hand-edited log can), with whether `marker` is in it. The
/// long line is read to its end and skipped, so the lines after it are
/// still read. Null at the log's end. A marker that is empty or longer
/// than `max_log_marker` is an error (MarkerLength), not a wrong count.
pub const LogLine = union(enum) { line: []const u8, long: bool };

pub const max_log_marker = 256;

pub fn nextLogLine(r: *Io.Reader, marker: []const u8) !?LogLine {
    if (marker.len == 0 or marker.len > max_log_marker) return error.MarkerLength;
    if (r.takeDelimiter('\n')) |got| {
        return if (got) |l| .{ .line = l } else null;
    } else |e| switch (e) {
        error.StreamTooLong => {},
        else => |x| return x,
    }
    // the reader's buffer is full of the line's start: read it a buffer
    // at a time to its end, looking for the marker (also where two reads
    // meet: the last marker.len - 1 bytes are kept)
    var found = false;
    var tail: [max_log_marker]u8 = undefined;
    var tail_len: usize = 0;
    const keep = marker.len - 1;
    while (true) {
        const chunk = r.buffered();
        if (chunk.len == 0) {
            r.fillMore() catch |e| switch (e) {
                error.EndOfStream => return .{ .long = found },
                else => |x| return x,
            };
            continue;
        }
        const nl = std.mem.indexOfScalar(u8, chunk, '\n');
        const part = chunk[0 .. nl orelse chunk.len];
        if (!found) {
            if (std.mem.indexOf(u8, part, marker) != null) {
                found = true;
            } else if (tail_len > 0) {
                var joined: [2 * max_log_marker]u8 = undefined;
                const head_n = @min(part.len, keep);
                @memcpy(joined[0..tail_len], tail[0..tail_len]);
                @memcpy(joined[tail_len..][0..head_n], part[0..head_n]);
                if (std.mem.indexOf(u8, joined[0 .. tail_len + head_n], marker) != null) found = true;
            }
            // the last `keep` bytes of what was seen so far
            if (part.len >= keep) {
                @memcpy(tail[0..keep], part[part.len - keep ..]);
                tail_len = keep;
            } else {
                const from_old = @min(tail_len, keep - part.len);
                std.mem.copyForwards(u8, tail[0..from_old], tail[tail_len - from_old .. tail_len]);
                @memcpy(tail[from_old..][0..part.len], part);
                tail_len = from_old + part.len;
            }
        }
        if (nl) |i| {
            r.toss(i + 1);
            return .{ .long = found };
        }
        r.toss(part.len);
    }
}

/// The wallet's signatures today (UTC), from the log.
pub fn countSigned(ctx: Ctx, a: Allocator, name: []const u8) !u32 {
    var tb: [20]u8 = undefined;
    const day = gate.isoTime(&tb, ctx.now)[0..10];
    const head = try std.fmt.allocPrint(a, "{{\"time\":\"{s}T", .{day});
    const mark = try std.fmt.allocPrint(a, "\"wallet\":\"{s}\",\"action\":\"sign\",\"result\":\"signed\"", .{name});
    // shared: no writer adds a line while it is read
    var f = Io.Dir.cwd().openFile(ctx.io, ctx.log_path, .{ .lock = .shared }) catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer f.close(ctx.io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.reader(ctx.io, &buf);
    var n: u32 = 0;
    while (try nextLogLine(&r.interface, mark)) |got| switch (got) {
        .line => |line| if (std.mem.startsWith(u8, line, head) and std.mem.indexOf(u8, line, mark) != null) {
            n += 1;
        },
        // a long line with this wallet's signed mark counts: per_day errs
        // toward fewer signatures, never more
        .long => |has| if (has) {
            n += 1;
        },
    };
    return n;
}

// ---- the commands ----

pub const Made = union(enum) { made: Pubkey, exists };

/// A new key from the system's secure random numbers, stored as
/// "wallet-NAME". Never over one that is stored.
pub fn create(ctx: Ctx, a: Allocator, name: []const u8) !Made {
    _ = a;
    // under the wallets' lock, and with a store write that never replaces
    var held = try lockWallets(ctx);
    defer held.close(ctx.io);
    if (try address(ctx, name) != null) return .exists;
    var seed: [seed_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    try ctx.io.randomSecure(&seed);
    var kp = try sol.Keypair.fromSeed(seed);
    defer wipe(&kp);
    const k = kp.pubkey();
    var nb: [64]u8 = undefined;
    if (try ctx.store.add(ctx.io, rules.storeName(&nb, name), &seed) == .exists) return .exists;
    try logLine(ctx, name, .{ .action = "new", .address = k });
    return .{ .made = k };
}

/// The wallet's address, or null when no key is stored.
pub fn address(ctx: Ctx, name: []const u8) !?Pubkey {
    var kp = (try loadKey(ctx, name)) orelse return null;
    defer wipe(&kp);
    return kp.pubkey();
}

/// The key as wallet apps import it: base58 of the 64-byte secret key
/// (seed, then public key). Null when none is stored. Logged first: with
/// no log line there is no copy of the key. The caller prints it once
/// and wipes it.
pub fn exportKey(ctx: Ctx, a: Allocator, name: []const u8) !?[]u8 {
    var kp = (try loadKey(ctx, name)) orelse return null;
    defer wipe(&kp);
    try logLine(ctx, name, .{ .action = "export", .address = kp.pubkey() });
    var secret = kp.kp.secret_key.toBytes();
    defer std.crypto.secureZero(u8, &secret);
    var buf: [sol.base58_max_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    return try a.dupe(u8, sol.base58Encode(&buf, &secret) catch unreachable);
}

/// Removes the key; false when none was stored. Logged.
pub fn remove(ctx: Ctx, a: Allocator, name: []const u8) !bool {
    _ = a;
    const k = (try address(ctx, name)) orelse return false;
    var nb: [64]u8 = undefined;
    if (!try ctx.store.remove(ctx.io, rules.storeName(&nb, name))) return false;
    try logLine(ctx, name, .{ .action = "remove", .address = k });
    return true;
}

/// The wallets' and cards' lock, a file beside the log: held while a key
/// is made or signs, and while a card is added, listed or removed. Close
/// it to give it back.
pub fn lockWallets(ctx: Ctx) !Io.File {
    if (std.fs.path.dirname(ctx.log_path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    const p = try std.fmt.allocPrint(ctx.gpa, "{s}.wallet-lock", .{ctx.log_path});
    defer ctx.gpa.free(p);
    return Io.Dir.cwd().createFile(ctx.io, p, .{ .truncate = false, .lock = .exclusive, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
}

/// A refusal said before anything was read: logged, then answered.
pub fn refusedLogged(ctx: Ctx, a: Allocator, name: []const u8, why: []const u8) !Signed {
    logLine(ctx, name, .{ .action = "sign", .result = "refused", .reason = why }) catch {};
    return .{ .ok = false, .answer = try wallet.signreq.refusedAnswer(a, why) };
}

/// Whether the owner is there: the system's own check (presence.zig),
/// or in the tests one of their own. The real one is never reached from a
/// test: they pass theirs.
pub const Allowed = union(enum) { yes, no: []const u8 };
pub const Presence = struct {
    ptr: ?*anyopaque = null,
    check: *const fn (ptr: ?*anyopaque, a: Allocator, io: Io, reason: []const u8) Allowed,
};

pub const Asked = union(enum) {
    /// export: the key's text (wipe it after printing); remove: "".
    done: []u8,
    refused: []const u8,
};

/// `keygate wallet export`, once the terminal has been checked: the name
/// typed again, then the owner's check, then the key.
pub fn exportAsked(ctx: Ctx, a: Allocator, name: []const u8, typed: []const u8, presence: Presence) !Asked {
    if (try address(ctx, name) == null) return .{ .refused = try std.fmt.allocPrint(a, "no key is stored for wallet {s}", .{name}) };
    if (!std.mem.eql(u8, typed, name)) return .{ .refused = "that isn't the wallet's name; nothing shown" };
    const reason = try std.fmt.allocPrint(a, "show the secret key of wallet {s}", .{name});
    switch (presence.check(presence.ptr, a, ctx.io, reason)) {
        .yes => {},
        .no => |why| {
            logLine(ctx, name, .{ .action = "export", .result = "refused", .reason = why }) catch {};
            return .{ .refused = try std.fmt.allocPrint(a, "{s}; nothing shown", .{why}) };
        },
    }
    return .{ .done = (try exportKey(ctx, a, name)) orelse return .{ .refused = "the key is gone" } };
}

/// `keygate wallet remove`, once the terminal has been checked: the
/// address typed again, then the owner's check, then the removal.
pub fn removeAsked(ctx: Ctx, a: Allocator, name: []const u8, typed: []const u8, presence: Presence) !Asked {
    const k = (try address(ctx, name)) orelse return .{ .refused = try std.fmt.allocPrint(a, "no key is stored for wallet {s}", .{name}) };
    var ab: [Pubkey.max_text]u8 = undefined;
    if (!std.mem.eql(u8, typed, k.toBase58(&ab))) return .{ .refused = "that isn't the wallet's address; nothing removed" };
    const reason = try std.fmt.allocPrint(a, "remove the key of wallet {s}", .{name});
    switch (presence.check(presence.ptr, a, ctx.io, reason)) {
        .yes => {},
        .no => |why| {
            logLine(ctx, name, .{ .action = "remove", .result = "refused", .reason = why }) catch {};
            return .{ .refused = try std.fmt.allocPrint(a, "{s}; nothing removed", .{why}) };
        },
    }
    if (!try remove(ctx, a, name)) return .{ .refused = "the key is gone" };
    return .{ .done = "" };
}

pub const Signed = struct {
    ok: bool,
    /// The answer for standard output (signreq.zig).
    answer: []const u8,
};

/// One `keygate wallet sign NAME`: the request read, checked against the
/// wallet's section `rule` (null: the rules have none) and by txcheck,
/// signed when everything passes. Signed or refused, it is a line in the
/// log. The key is read only after the request has passed every check
/// that needs no key.
pub fn sign(ctx: Ctx, a: Allocator, rule: ?rules.Wallet, name: []const u8, request: []const u8) !Signed {
    // One sign at a time per log, from counting the day's signatures to
    // the line of this one: otherwise two at once could both pass per_day.
    // The lock is a file beside the log, so the gateway's lines aren't
    // held up while a transaction is checked.
    var held = lockWallets(ctx) catch |e| return refusedLogged(ctx, a, name, try std.fmt.allocPrint(a, "the log's lock can't be taken ({s}): nothing is signed without it", .{@errorName(e)}));
    defer held.close(ctx.io);
    var why: []const u8 = "";
    const outcome = signChecked(ctx, a, rule, name, request, &why) catch |e| switch (e) {
        error.Refused => null,
        else => |x| return x,
    };
    if (outcome) |o| {
        logLine(ctx, name, .{ .action = "sign", .result = "signed", .kind = @tagName(o.req.kind), .amount = o.req.amount, .address = o.req.wallet, .signature = o.signature }) catch {
            // signed but not in the log: the day's count would be wrong, so
            // the signature is not handed out
            return .{ .ok = false, .answer = try wallet.signreq.refusedAnswer(a, "the log can't be written: nothing is signed without a line in it") };
        };
        return .{ .ok = true, .answer = try wallet.signreq.signedAnswer(a, o.signature, o.raw) };
    }
    logLine(ctx, name, .{ .action = "sign", .result = "refused", .reason = why }) catch {};
    return .{ .ok = false, .answer = try wallet.signreq.refusedAnswer(a, why) };
}

const Outcome = struct { req: verify.Request, signature: [64]u8, raw: []u8 };

fn refuse(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) error{ Refused, OutOfMemory } {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.Refused;
}

fn signChecked(ctx: Ctx, a: Allocator, rule: ?rules.Wallet, name: []const u8, request: []const u8, why: *[]const u8) !Outcome {
    const r = rule orelse return refuse(a, why, "the rules file has no [wallet:{s}] section, which says what may be signed", .{name});
    if (r.expires) |e| if (ctx.now >= e) return refuse(a, why, "the rule for wallet {s} has expired: nothing is signed", .{name});
    const today = countSigned(ctx, a, name) catch |e| return refuse(a, why, "the log can't be read ({s}): the day's signatures are counted from it", .{@errorName(e)});
    if (today >= r.per_day) return refuse(a, why, "per_day: {d} signatures today (UTC) already, the most the rules allow", .{today});

    var dwhy: []const u8 = "";
    const d = (try wallet.signreq.decode(a, request, &dwhy)) orelse return refuse(a, why, "{s}", .{dwhy});
    var req = d.req;
    // The lists bound where money may go. A withdrawal only brings money
    // back to the wallet (the checks refuse anything else), so it is signed
    // from any market or vault: a stop still works after a list is narrowed.
    switch (req.kind) {
        .klend_deposit => {
            if (!rules.Wallet.allows(r.mints, req.mint)) return refuse(a, why, "the token {f} isn't in this wallet's mints", .{req.mint});
            if (!rules.Wallet.allows(r.markets, req.market))
                return refuse(a, why, "the lending market {f} isn't in this wallet's markets", .{req.market});
        },
        .kvault_deposit => {
            if (!rules.Wallet.allows(r.mints, req.mint)) return refuse(a, why, "the token {f} isn't in this wallet's mints", .{req.mint});
            if (!rules.Wallet.allows(r.vaults, req.vault))
                return refuse(a, why, "the vault {f} isn't in this wallet's vaults", .{req.vault});
        },
        .klend_withdraw, .kvault_withdraw => {},
    }

    var kp = (loadKey(ctx, name) catch |e| return refuse(a, why, "the key of wallet {s} can't be read ({s})", .{ name, @errorName(e) })) orelse
        return refuse(a, why, "no key is stored for wallet {s}; run: keygate wallet new {s}", .{ name, name });
    defer wipe(&kp);
    req.wallet = kp.pubkey();
    req.max_cu_price = r.max_cu_price;
    req.rent_cap = r.rent_cap;

    var node = wallet.rpc.Client.init(ctx.gpa, ctx.io, r.rpc) catch return refuse(a, why, "the rules' rpc for wallet {s} isn't an address keygate can reach", .{name});
    defer node.deinit();
    node.hc.user_agent = "keygate";
    const res = try wallet.txcheck.run(a, &node, d.raw, req);
    switch (res.outcome) {
        .passed => {},
        .refused => return refuse(a, why, "{s}", .{res.why}),
        .failed => return refuse(a, why, "it couldn't be checked, so it isn't signed: {s}", .{res.why}),
    }
    const tx = res.tx.?;
    // the checks said so already; signing depends on it, so again here
    if (tx.message.header.num_required_signatures != 1 or tx.signatures.len != 1)
        return refuse(a, why, "it needs {d} signatures; keygate signs only what the wallet alone signs", .{tx.message.header.num_required_signatures});
    if (!tx.message.account_keys[0].eql(req.wallet)) return refuse(a, why, "the fee payer isn't the wallet", .{});
    const signature = kp.sign(tx.message_bytes);
    // one signature: its count is one byte, then the 64 bytes of slot 0
    if (d.raw.len < 65 or d.raw[0] != 1) return refuse(a, why, "the transaction's signature slots aren't one", .{});
    @memcpy(d.raw[1..65], &signature);
    return .{ .req = req, .signature = signature, .raw = d.raw };
}

// ---- tests ----

const tt = std.testing;
const standin = wallet.standin;

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    dir: std.testing.TmpDir,
    ctx: Ctx,
    server: *standin.Server,
    rule: rules.Wallet,

    fn init(fx: *Fx) !void {
        fx.arena = .init(tt.allocator);
        const a = fx.arena.allocator();
        fx.dir = tt.tmpDir(.{});
        const root = try fx.dir.dir.realPathFileAlloc(tt.io, ".", a);
        fx.server = try standin.start(std.heap.page_allocator, tt.io, 0);
        fx.ctx = .{
            .gpa = tt.allocator,
            .io = tt.io,
            .store = .{ .dir = try std.fs.path.join(a, &.{ root, "store" }) },
            .log_path = try std.fs.path.join(a, &.{ root, "log.jsonl" }),
            .now = 1_797_033_600 + 3600, // 2026-12-14T01:00:00Z
        };
        fx.rule = .{ .name = "yield", .rpc = try standin.url(a, fx.server), .markets = &.{rules.main_market}, .vaults = &.{standin.vault} };
    }

    fn deinit(fx: *Fx) void {
        fx.dir.cleanup();
        fx.arena.deinit();
    }

    fn logText(fx: *Fx) ![]const u8 {
        return fx.dir.dir.readFileAlloc(tt.io, "log.jsonl", fx.arena.allocator(), .limited(1 << 20)) catch |e| if (e == error.FileNotFound) "" else return e;
    }

    /// The seed as the store keeps it (the test reads the file).
    fn seed(fx: *Fx) ![32]u8 {
        var d = try fx.dir.dir.openDir(tt.io, "store", .{});
        defer d.close(tt.io);
        const got = try d.readFileAlloc(tt.io, "wallet-yield", fx.arena.allocator(), .limited(64));
        if (got.len != 32) return error.TestUnexpectedResult;
        return got[0..32].*;
    }

    fn request(fx: *Fx, w: Pubkey, b0: standin.Build) ![]const u8 {
        var b = b0;
        b.wallet = w;
        const a = fx.arena.allocator();
        return wallet.signreq.encode(a, try standin.transaction(a, b), standin.request(b));
    }
};

fn expectIn(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("\n--- wanted ---\n{s}\n--- in ---\n{s}\n", .{ want, text });
        return error.TestExpectedIn;
    }
}

test "a_wallet_is_made_once_its_address_read_and_it_is_removed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    try tt.expect(try address(fx.ctx, "yield") == null);
    const w = switch (try create(fx.ctx, a, "yield")) {
        .made => |k| k,
        else => return error.TestUnexpectedResult,
    };
    try tt.expect((try address(fx.ctx, "yield")).?.eql(w));
    // the address is the seed's
    try tt.expect((try sol.Keypair.fromSeed(try fx.seed())).pubkey().eql(w));
    // never made twice: the first key stays
    try tt.expect(try create(fx.ctx, a, "yield") == .exists);
    try tt.expect((try address(fx.ctx, "yield")).?.eql(w));
    // a second wallet is another key
    const w2 = (try create(fx.ctx, a, "other")).made;
    try tt.expect(!w2.eql(w));
    try tt.expect(try remove(fx.ctx, a, "yield"));
    try tt.expect(try address(fx.ctx, "yield") == null);
    try tt.expect(!try remove(fx.ctx, a, "yield"));
    const log = try fx.logText();
    try expectIn(log, "\"wallet\":\"yield\",\"action\":\"new\",\"address\":\"");
    try expectIn(log, "\"wallet\":\"yield\",\"action\":\"remove\"");
}

test "export_gives_the_secret_key_as_wallet_apps_take_it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    try tt.expect(try exportKey(fx.ctx, a, "yield") == null);
    const w = (try create(fx.ctx, a, "yield")).made;
    const text = (try exportKey(fx.ctx, a, "yield")).?;
    var buf: [sol.base58_max_bytes]u8 = undefined;
    const bytes = try sol.base58Decode(&buf, text);
    try tt.expectEqual(@as(usize, 64), bytes.len);
    try tt.expect((try sol.Keypair.fromSecretKey(bytes[0..64].*)).pubkey().eql(w));
    try expectIn(try fx.logText(), "\"wallet\":\"yield\",\"action\":\"export\"");
}

test "an_export_that_cant_be_logged_leaves_no_copy_of_the_key" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    _ = (try create(fx.ctx, a, "yield")).made;
    // the log can't be written: a folder where the file was
    try fx.dir.dir.deleteFile(tt.io, "log.jsonl");
    try fx.dir.dir.createDir(tt.io, "log.jsonl", .default_dir);
    // (the testing allocator fails the test if a copy is left behind)
    if (exportKey(fx.ctx, tt.allocator, "yield")) |got| {
        if (got) |text| {
            std.crypto.secureZero(u8, text);
            tt.allocator.free(text);
        }
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "good_requests_of_every_kind_are_signed_in_slot_0_and_nothing_else_changes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    for ([_]verify.Kind{ .klend_deposit, .klend_withdraw, .kvault_deposit, .kvault_withdraw }) |k| {
        const req_text = try fx.request(w, .{ .kind = k, .wallet = w });
        const out = try sign(fx.ctx, a, fx.rule, "yield", req_text);
        if (!out.ok) std.debug.print("{s}: {s}\n", .{ @tagName(k), out.answer });
        try tt.expect(out.ok);
        const got = try wallet.signreq.parseAnswer(a, out.answer);
        const s = got.signed;
        const tx = try sol.decodeTransaction(a, s.raw);
        try tt.expectEqual(@as(usize, 1), tx.signatures.len);
        try tt.expectEqualSlices(u8, &s.signature, &tx.signatures[0]);
        try tt.expect(sol.verifySignature(w, tx.message_bytes, s.signature));
        // the message is the one asked about, byte for byte
        var why: []const u8 = "";
        const asked = (try wallet.signreq.decode(a, req_text, &why)).?;
        try tt.expectEqualSlices(u8, asked.raw[65..], s.raw[65..]);
    }
    const log = try fx.logText();
    try tt.expectEqual(@as(usize, 4), std.mem.count(u8, log, "\"action\":\"sign\",\"result\":\"signed\""));
    try tt.expectEqual(@as(u32, 4), try countSigned(fx.ctx, a, "yield"));
}

test "each_bad_request_is_refused_said_why_logged_and_not_signed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    const cases = [_]struct { f: standin.Fault, kind: verify.Kind = .klend_deposit, says: []const u8 }{
        .{ .f = .extra_program, .says = "is not allowed" },
        .{ .f = .token_transfer, .says = "Transfer" },
        .{ .f = .second_signer, .says = "signatures are required" },
        .{ .f = .fee_payer, .says = "the fee payer is" },
        .{ .f = .other_market, .says = "the lending market is" },
        .{ .f = .cu_price, .says = "compute-unit price" },
        .{ .f = .sim_more, .says = "the simulation shows" },
        .{ .f = .foreign_table, .says = "isn't a lookup table (its owner is" },
        .{ .f = .old_table, .says = "being deactivated" },
    };
    for (cases) |c| {
        const out = try sign(fx.ctx, a, fx.rule, "yield", try fx.request(w, .{ .kind = c.kind, .wallet = w, .fault = c.f }));
        try tt.expect(!out.ok);
        try expectIn(out.answer, "\"ok\":false");
        try expectIn(out.answer, c.says);
    }
    const log = try fx.logText();
    try tt.expectEqual(@as(usize, cases.len), std.mem.count(u8, log, "\"action\":\"sign\",\"result\":\"refused\""));
    try tt.expectEqual(@as(usize, 0), std.mem.count(u8, log, "\"result\":\"signed\""));
}

test "the_rules_refuse_what_the_checks_would_pass" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    const good = try fx.request(w, .{ .kind = .klend_deposit, .wallet = w });
    const vault_good = try fx.request(w, .{ .kind = .kvault_deposit, .wallet = w });
    // no section for it
    try expectIn((try sign(fx.ctx, a, null, "yield", good)).answer, "no [wallet:yield] section");
    // another market only
    var r = fx.rule;
    r.markets = &.{standin.other_market};
    try expectIn((try sign(fx.ctx, a, r, "yield", good)).answer, "isn't in this wallet's markets");
    // no vaults line: no vault deposit
    r = fx.rule;
    r.vaults = &.{};
    try expectIn((try sign(fx.ctx, a, r, "yield", vault_good)).answer, "isn't in this wallet's vaults");
    // another vault only
    r = fx.rule;
    r.vaults = &.{standin.other_vault};
    try expectIn((try sign(fx.ctx, a, r, "yield", vault_good)).answer, "isn't in this wallet's vaults");
    // another token only
    r = fx.rule;
    r.mints = &.{standin.shares_mint};
    try expectIn((try sign(fx.ctx, a, r, "yield", good)).answer, "isn't in this wallet's mints");
    // a withdrawal is signed from a market, vault or token the lists leave out
    r = fx.rule;
    r.markets = &.{standin.other_market};
    r.mints = &.{standin.shares_mint};
    const back = try fx.request(w, .{ .kind = .klend_withdraw, .wallet = w });
    try expectIn((try sign(fx.ctx, a, r, "yield", back)).answer, "\"ok\":true");
    // expired
    r = fx.rule;
    r.expires = fx.ctx.now - 1;
    try expectIn((try sign(fx.ctx, a, r, "yield", good)).answer, "expired");
    // a request that isn't one
    try expectIn((try sign(fx.ctx, a, fx.rule, "yield", "{}")).answer, "no transaction");
    // a section but no key
    try expectIn((try sign(fx.ctx, a, fx.rule, "nokey", good)).answer, "keygate wallet new nokey");
    // the RPC can't be reached: not signed
    r = fx.rule;
    r.rpc = "http://127.0.0.1:1/rpc";
    try expectIn((try sign(fx.ctx, a, r, "yield", good)).answer, "couldn't be checked");
    // only the withdrawal was signed
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, try fx.logText(), "\"result\":\"signed\""));
}

test "too_many_signatures_today_are_refused_and_tomorrow_counts_afresh" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    _ = try create(fx.ctx, a, "other");
    var r = fx.rule;
    r.per_day = 2;
    const good = try fx.request(w, .{ .kind = .klend_deposit, .wallet = w });
    try tt.expect((try sign(fx.ctx, a, r, "yield", good)).ok);
    // a refusal doesn't count
    _ = try sign(fx.ctx, a, r, "yield", try fx.request(w, .{ .kind = .klend_deposit, .wallet = w, .fault = .cu_price }));
    try tt.expect((try sign(fx.ctx, a, r, "yield", good)).ok);
    const third = try sign(fx.ctx, a, r, "yield", good);
    try tt.expect(!third.ok);
    try expectIn(third.answer, "per_day");
    // another wallet's signatures are its own
    try tt.expectEqual(@as(u32, 0), try countSigned(fx.ctx, a, "other"));
    // the next UTC day
    fx.ctx.now += 86_400;
    try tt.expectEqual(@as(u32, 0), try countSigned(fx.ctx, a, "yield"));
    try tt.expect((try sign(fx.ctx, a, r, "yield", good)).ok);
}

test "the_key_is_in_no_answer_and_no_log_line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    var seen: std.ArrayList(u8) = .empty;
    for ([_]standin.Fault{ .none, .cu_price, .sim_more }) |f| {
        try seen.appendSlice(a, (try sign(fx.ctx, a, fx.rule, "yield", try fx.request(w, .{ .kind = .kvault_withdraw, .wallet = w, .fault = f }))).answer);
    }
    try seen.appendSlice(a, (try sign(fx.ctx, a, null, "yield", "{}")).answer);
    _ = try remove(fx.ctx, a, "other");
    try seen.appendSlice(a, try fx.logText());
    const seed = try fx.seed();
    const kp = try sol.Keypair.fromSeed(seed);
    const secret = seed ++ kp.pubkey().bytes;
    var b1: [sol.base58_max_bytes]u8 = undefined;
    var b2: [sol.base58_max_bytes]u8 = undefined;
    var e1: [64]u8 = undefined;
    var e2: [128]u8 = undefined;
    const E = std.base64.standard.Encoder;
    const hex = std.fmt.bytesToHex(seed, .lower);
    const forms = [_][]const u8{ try sol.base58Encode(&b1, &seed), try sol.base58Encode(&b2, &secret), &hex, &std.fmt.bytesToHex(seed, .upper), E.encode(&e1, &seed), E.encode(&e2, &secret), seed[0..12], hex[0..24] };
    for (forms) |f| try tt.expect(std.mem.indexOf(u8, seen.items, f) == null);
    // the address is there
    var ab: [Pubkey.max_text]u8 = undefined;
    try expectIn(seen.items, w.toBase58(&ab));
}

test "a_reason_is_cut_at_a_characters_boundary_and_the_line_is_kept" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    var why: std.ArrayList(u8) = .empty;
    // control bytes, escaped six times longer, then a character cut by the limit
    for (0..599) |_| try why.append(a, 1);
    for (0..700) |_| try why.appendSlice(a, "\xc3\xa9");
    try logLine(fx.ctx, "yield", .{ .action = "sign", .result = "refused", .reason = why.items });
    const log = try fx.logText();
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\n"));
    try tt.expect(std.unicode.utf8ValidateSlice(log));
}

const Racer = struct {
    fn go(fx: *Fx, r: rules.Wallet, req: []const u8, ok: *std.atomic.Value(u32)) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const out = sign(fx.ctx, arena.allocator(), r, "yield", req) catch return;
        if (out.ok) _ = ok.fetchAdd(1, .monotonic);
    }
};

test "signs_at_the_same_moment_keep_to_per_day" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    var r = fx.rule;
    r.per_day = 1;
    const req = try fx.request(w, .{ .kind = .klend_deposit, .wallet = w });
    var ok: std.atomic.Value(u32) = .init(0);
    var threads: [6]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Racer.go, .{ &fx, r, req, &ok });
    for (threads) |th| th.join();
    try tt.expectEqual(@as(u32, 1), ok.load(.monotonic));
    try tt.expectEqual(@as(u32, 1), try countSigned(fx.ctx, a, "yield"));
}

const Maker = struct {
    fn go(fx: *Fx, made: *std.atomic.Value(u32)) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const r = create(fx.ctx, arena.allocator(), "yield") catch return;
        if (r == .made) _ = made.fetchAdd(1, .monotonic);
    }
};

test "wallets_made_at_the_same_moment_make_one_key" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var made: std.atomic.Value(u32) = .init(0);
    var threads: [6]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Maker.go, .{ &fx, &made });
    for (threads) |th| th.join();
    try tt.expectEqual(@as(u32, 1), made.load(.monotonic));
    const k = (try address(fx.ctx, "yield")).?;
    try tt.expect((try sol.Keypair.fromSeed(try fx.seed())).pubkey().eql(k));
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, try fx.logText(), "\"action\":\"new\""));
}

const FakePresence = struct {
    answer: bool,
    asked: u32 = 0,
    reason: []const u8 = "",
    buf: [200]u8 = undefined,

    fn presence(f: *FakePresence) Presence {
        return .{ .ptr = f, .check = check };
    }

    fn check(ptr: ?*anyopaque, _: Allocator, _: Io, reason: []const u8) Allowed {
        const f: *FakePresence = @ptrCast(@alignCast(ptr.?));
        f.asked += 1;
        const n = @min(reason.len, f.buf.len);
        @memcpy(f.buf[0..n], reason[0..n]);
        f.reason = f.buf[0..n];
        return if (f.answer) .yes else .{ .no = "the owner's check was cancelled" };
    }
};

test "export_shows_the_key_only_to_the_owner_after_the_name_is_typed" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    var no: FakePresence = .{ .answer = false };
    try expectIn((try exportAsked(fx.ctx, a, "yield", "yield", no.presence())).refused, "no key is stored");
    const w = (try create(fx.ctx, a, "yield")).made;
    // the wrong name: the owner isn't even asked
    try expectIn((try exportAsked(fx.ctx, a, "yield", "yeild", no.presence())).refused, "isn't the wallet's name");
    try tt.expectEqual(@as(u32, 0), no.asked);
    // the owner says no
    try expectIn((try exportAsked(fx.ctx, a, "yield", "yield", no.presence())).refused, "cancelled");
    try tt.expectEqual(@as(u32, 1), no.asked);
    try expectIn(no.reason, "yield");
    try expectIn(no.reason, "secret key");
    // the owner says yes
    var yes: FakePresence = .{ .answer = true };
    const text = (try exportAsked(fx.ctx, a, "yield", "yield", yes.presence())).done;
    var buf: [sol.base58_max_bytes]u8 = undefined;
    const bytes = try sol.base58Decode(&buf, text);
    try tt.expect((try sol.Keypair.fromSecretKey(bytes[0..64].*)).pubkey().eql(w));
    const log = try fx.logText();
    try expectIn(log, "\"action\":\"export\",\"result\":\"refused\"");
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\"action\":\"export\",\"address\""));
}

test "remove_needs_the_address_typed_and_the_owner" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const w = (try create(fx.ctx, a, "yield")).made;
    var ab: [Pubkey.max_text]u8 = undefined;
    const addr = w.toBase58(&ab);
    var no: FakePresence = .{ .answer = false };
    try expectIn((try removeAsked(fx.ctx, a, "yield", "yield", no.presence())).refused, "isn't the wallet's address");
    try tt.expectEqual(@as(u32, 0), no.asked);
    try expectIn((try removeAsked(fx.ctx, a, "yield", addr, no.presence())).refused, "cancelled");
    try expectIn(no.reason, "remove");
    try tt.expect((try address(fx.ctx, "yield")) != null);
    var yes: FakePresence = .{ .answer = true };
    _ = (try removeAsked(fx.ctx, a, "yield", addr, yes.presence())).done;
    try tt.expect((try address(fx.ctx, "yield")) == null);
}

test "a_marker_split_across_two_reads_of_a_long_line_is_found_wherever_it_is_split" {
    var tmp = tt.tmpDir(.{});
    defer tmp.cleanup();
    const marker = "\"result\":\"opened\"";
    const buf_len = 64;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tt.allocator);
    // for each place the reader's buffer can end inside the marker: a long
    // line with the marker split there, then a short line
    var split: usize = 1;
    while (split < marker.len) : (split += 1) {
        text.clearRetainingCapacity();
        try text.appendNTimes(tt.allocator, 'x', buf_len - split);
        try text.appendSlice(tt.allocator, marker);
        try text.appendNTimes(tt.allocator, 'y', 3 * buf_len);
        try text.appendSlice(tt.allocator, "\nshort\n");
        try tmp.dir.writeFile(tt.io, .{ .sub_path = "log", .data = text.items });
        var f = try tmp.dir.openFile(tt.io, "log", .{});
        defer f.close(tt.io);
        var b: [buf_len]u8 = undefined;
        var r = f.reader(tt.io, &b);
        try tt.expectEqual(LogLine{ .long = true }, (try nextLogLine(&r.interface, marker)).?);
        try tt.expectEqualStrings("short", (try nextLogLine(&r.interface, marker)).?.line);
        try tt.expect((try nextLogLine(&r.interface, marker)) == null);
    }
    // a long line with only part of the marker at a read's end: not found
    text.clearRetainingCapacity();
    try text.appendNTimes(tt.allocator, 'x', buf_len - 5);
    try text.appendSlice(tt.allocator, marker[0 .. marker.len - 1]);
    try text.appendNTimes(tt.allocator, 'y', 3 * buf_len);
    try text.append(tt.allocator, '\n');
    try tmp.dir.writeFile(tt.io, .{ .sub_path = "log", .data = text.items });
    var f = try tmp.dir.openFile(tt.io, "log", .{});
    defer f.close(tt.io);
    var b: [buf_len]u8 = undefined;
    var r = f.reader(tt.io, &b);
    try tt.expectEqual(LogLine{ .long = false }, (try nextLogLine(&r.interface, marker)).?);
    // a marker the reader can't look for: an error, not a count
    try tt.expectError(error.MarkerLength, nextLogLine(&r.interface, ""));
    try tt.expectError(error.MarkerLength, nextLogLine(&r.interface, &(@as([max_log_marker + 1]u8, @splat('m')))));
}

test "a_log_line_longer_than_the_readers_buffer_doesnt_stop_counting_and_a_long_signed_one_counts" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    _ = try create(fx.ctx, a, "yield");
    var tb: [20]u8 = undefined;
    const now = gate.isoTime(&tb, fx.ctx.now);
    const pad = try a.alloc(u8, 70 * 1024);
    @memset(pad, 'x');
    const signed = try std.fmt.allocPrint(a, "{{\"time\":\"{s}\",\"wallet\":\"yield\",\"action\":\"sign\",\"result\":\"signed\"}}\n", .{now});
    const long_other = try std.fmt.allocPrint(a, "{{\"time\":\"{s}\",\"key\":\"svc\",\"reason\":\"{s}\"}}\n", .{ now, pad });
    const long_signed = try std.fmt.allocPrint(a, "{{\"time\":\"{s}\",\"wallet\":\"yield\",\"action\":\"sign\",\"result\":\"signed\",\"reason\":\"{s}\"}}\n", .{ now, pad });
    const text = try std.mem.concat(a, u8, &.{ signed, long_other, signed, long_signed });
    try Io.Dir.cwd().writeFile(tt.io, .{ .sub_path = fx.ctx.log_path, .data = text });
    // the long line of something else skipped, the long signed one counted
    try tt.expectEqual(@as(u32, 3), try countSigned(fx.ctx, a, "yield"));
}
