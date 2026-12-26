//! Receipts: the log lines of one tool call, copied out of the action log
//! as they are and signed with this install's Ed25519 key, so the owner can
//! hand one action to someone else in a form that can be checked.
//!
//! A receipt proves that the holder of the key signed these lines with the
//! log at `head`. It does not prove the lines are true: harness wrote them,
//! and someone who can write the data folder can write a log and sign it.
//!
//! The only inputs are the log file and the key, so a receipt holds nothing
//! the log doesn't: a private conversation's texts stay sizes and keyed
//! hashes, a masked secret stays masked.
//!
//! What is signed (each line ended by one `\n`):
//!
//!     harness receipt 1
//!     action N
//!     issued 2026-12-03T10:00:00Z
//!     head SEQ HASH
//!     key PUBLIC_KEY
//!     line ROLE LOG_LINE        (once per line, in the receipt's order)
//!
//! Every other field of the JSON is read from the lines; `verify` rebuilds
//! them and compares.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const log_mod = @import("log.zig");
const Io = std.Io;
const Ed = std.crypto.sign.Ed25519;

/// The key's file in the data folder's `state`: the seed, hex.
pub const key_file = "receipt-key";

/// What a line is to its call.
pub const Role = enum { start, decision, also, result };

pub const Entry = struct { role: Role, line: []const u8 };

/// What the signature covers besides the lines.
pub const Meta = struct {
    action: u64,
    issued: []const u8,
    head_seq: u64,
    head_hash: []const u8,
    key_hex: []const u8,
};

pub const Issued = union(enum) {
    receipt: struct {
        text: []const u8,
        /// The conversation the action's run reported to; "": none.
        conversation: []const u8,
    },
    /// Why none was issued, as the owner reads it.
    problem: []const u8,
};

/// Where `verify` finds this install's log and key.
pub const Local = struct { log: []const u8, state: []const u8 };

pub const Checked = struct { ok: bool, text: []const u8 };

/// This install's key from `state/receipt-key`; with `make`, one is made
/// there when there is none (readable by the owner only; on Windows with an
/// access list of its own). Null: none, and none was to be made.
pub fn keyPair(a: std.mem.Allocator, io: Io, state: []const u8, make: bool) !?Ed.KeyPair {
    const path = try std.fs.path.join(a, &.{ state, key_file });
    for (0..2) |_| {
        var buf: [80]u8 = undefined;
        if (Io.Dir.cwd().readFile(io, path, &buf)) |got| {
            var seed: [Ed.KeyPair.seed_length]u8 = undefined;
            const hex = std.mem.trim(u8, got, " \r\n");
            if (hex.len != 64) return error.BadReceiptKey;
            _ = std.fmt.hexToBytes(&seed, hex) catch return error.BadReceiptKey;
            return Ed.KeyPair.generateDeterministic(seed) catch error.BadReceiptKey;
        } else |e| if (e != error.FileNotFound) return e;
        if (!make) return null;
        var seed: [Ed.KeyPair.seed_length]u8 = undefined;
        try io.randomSecure(&seed);
        const kp = Ed.KeyPair.generateDeterministic(seed) catch continue;
        var f = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = util.private_file }) catch |e| switch (e) {
            // made by another process meanwhile: read that one
            error.PathAlreadyExists => continue,
            else => return e,
        };
        {
            defer f.close(io);
            errdefer Io.Dir.cwd().deleteFile(io, path) catch {};
            try util.ownerOnly(f, path);
            const hex = std.fmt.bytesToHex(seed, .lower);
            try f.writeStreamingAll(io, &hex ++ "\n");
        }
        return kp;
    }
    return error.BadReceiptKey;
}

/// The public key as the receipt and `harness receipt key` show it.
pub fn keyHex(kp: Ed.KeyPair) [64]u8 {
    return std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
}

/// How the gate came to its decision, read from the words of `why`.
pub fn basisOf(why: []const u8) []const u8 {
    if (std.mem.startsWith(u8, why, "rule on line ")) return "rule";
    if (std.mem.startsWith(u8, why, "a grant covers it")) return "grant";
    if (std.mem.indexOf(u8, why, "by the owner") != null) return "owner";
    if (std.mem.startsWith(u8, why, "default for this tool")) return "default";
    return "other";
}

/// The bytes the signature covers (the file's head has the form).
pub fn signedBytes(a: std.mem.Allocator, m: Meta, entries: []const Entry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "harness receipt 1\naction {d}\nissued {s}\nhead {d} {s}\nkey {s}\n", .{ m.action, m.issued, m.head_seq, m.head_hash, m.key_hex });
    for (entries) |e| try out.print(a, "line {s} {s}\n", .{ @tagName(e.role), e.line });
    return out.items;
}

/// One parsed log line.
const Line = struct {
    seq: u64,
    raw: []const u8,
    v: jv.Value,

    fn str(l: Line, name: []const u8) ?[]const u8 {
        return jv.str(jv.get(l.v, name));
    }

    /// The tool a line is about: a `send` line is the send tool's.
    fn tool(l: Line) []const u8 {
        if (std.mem.eql(u8, l.str("kind") orelse "", "send")) return "send";
        return l.str("tool") orelse "";
    }
};

fn parseLine(a: std.mem.Allocator, raw: []const u8) ?Line {
    const v = jv.parse(a, raw) orelse return null;
    const seq = jv.int(jv.get(v, "seq")) orelse return null;
    if (seq < 0) return null;
    return .{ .seq = @intCast(seq), .raw = raw, .v = v };
}

/// A field's value as JSON, as the line has it; `null` when it has none.
fn putValue(out: *std.ArrayList(u8), a: std.mem.Allocator, v: ?jv.Value) !void {
    if (v) |x| try jv.writeCanonical(out, a, x) else try out.appendSlice(a, "null");
}

fn putField(out: *std.ArrayList(u8), a: std.mem.Allocator, l: ?Line, name: []const u8) !void {
    try putValue(out, a, if (l) |x| jv.get(x.v, name) else null);
}

/// The receipt's JSON from what is signed and the signature: every field
/// but `action`, `issued`, `head`, the key and the signature is read from
/// the lines. `error.BadLine`: a line that is no log line.
pub fn render(a: std.mem.Allocator, m: Meta, entries: []const Entry, sig_hex: []const u8) ![]const u8 {
    var start: ?Line = null;
    var decision: ?Line = null;
    var result: ?Line = null;
    const lines = try a.alloc(Line, entries.len);
    for (entries, lines) |e, *l| {
        l.* = parseLine(a, e.line) orelse return error.BadLine;
        switch (e.role) {
            .start => start = start orelse l.*,
            .decision => decision = decision orelse l.*,
            .result => result = result orelse l.*,
            .also => {},
        }
    }
    // the line that says what the call was: the gate's, else the result's
    const call = decision orelse result orelse return error.BadLine;
    const first = start orelse call;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"format\":1,\"what\":\"harness receipt\",\"action\":{d},\"issued\":", .{m.action});
    try util.jsonString(&out, a, m.issued);
    try out.appendSlice(a, ",\n\"principal\":");
    try putField(&out, a, first, "by");
    try out.appendSlice(a, ",\n\"run\":{\"id\":");
    try putField(&out, a, call, "rid");
    try out.appendSlice(a, ",\"label\":");
    try putField(&out, a, call, "run");
    try out.appendSlice(a, ",\"agent\":");
    try putValue(&out, a, jv.get(first.v, "agent") orelse jv.get(call.v, "agent"));
    try out.appendSlice(a, ",\"conversation\":");
    try putValue(&out, a, jv.get(first.v, "conversation") orelse jv.get(call.v, "conversation"));
    try out.appendSlice(a, ",\"parent\":");
    try putField(&out, a, start, "parent");
    try out.appendSlice(a, ",\"started\":");
    try putField(&out, a, start, "time");
    try out.appendSlice(a, "},\n\"asked\":");
    try putField(&out, a, start, "text");
    try out.appendSlice(a, ",\n\"tool\":");
    try util.jsonString(&out, a, call.tool());
    try out.appendSlice(a, ",\"arg\":");
    try putField(&out, a, call, "arg");
    try out.appendSlice(a, ",\n\"decision\":");
    try putField(&out, a, decision, "decision");
    try out.appendSlice(a, ",\"why\":");
    try putField(&out, a, decision, "why");
    try out.appendSlice(a, ",\"basis\":");
    if (decision) |d| try util.jsonString(&out, a, basisOf(d.str("why") orelse "")) else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\n\"result\":");
    if (result) |r| {
        try out.print(a, "{{\"seq\":{d},\"kind\":", .{r.seq});
        try putField(&out, a, r, "kind");
        inline for (.{ "is_error", "output", "bytes" }) |name| {
            try out.appendSlice(a, ",\"" ++ name ++ "\":");
            try putField(&out, a, r, name);
        }
        try out.append(a, '}');
    } else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\n\"times\":{\"asked\":");
    try putField(&out, a, start, "time");
    try out.appendSlice(a, ",\"decided\":");
    try putField(&out, a, decision, "time");
    try out.appendSlice(a, ",\"done\":");
    try putField(&out, a, result, "time");
    // an action in a live session (/live): when the look it could go by
    // came back, the model was asked and had answered, and the desktop's
    // server was called and had answered, in milliseconds since 1970
    if (result) |r| if (jv.get(r.v, "called_ms") != null) {
        try out.appendSlice(a, ",\"live\":{");
        inline for (.{ "looked", "sent", "answered", "called", "returned" }, 0..) |name, i| {
            try out.appendSlice(a, (if (i > 0) "," else "") ++ "\"" ++ name ++ "\":");
            try putField(&out, a, r, name ++ "_ms");
        }
        try out.append(a, '}');
    };
    try out.appendSlice(a, "},\n\"lines\":[");
    for (entries, lines, 0..) |e, l, i| {
        try out.print(a, "{s}\n{{\"role\":\"{s}\",\"seq\":{d},\"hash\":\"{s}\",\"line\":", .{ if (i > 0) "," else "", @tagName(e.role), l.seq, &log_mod.hashLine(e.line) });
        try util.jsonString(&out, a, e.line);
        try out.append(a, '}');
    }
    try out.print(a, "\n],\n\"head\":{{\"seq\":{d},\"hash\":", .{m.head_seq});
    try util.jsonString(&out, a, m.head_hash);
    try out.appendSlice(a, "},\n\"algorithm\":\"ed25519\",\"public_key\":");
    try util.jsonString(&out, a, m.key_hex);
    try out.appendSlice(a, ",\"signature\":");
    try util.jsonString(&out, a, sig_hex);
    try out.appendSlice(a, "}\n");
    return out.items;
}

/// The receipt as JSON: the fields read from `entries`, signed with `kp`.
pub fn sealed(a: std.mem.Allocator, kp: Ed.KeyPair, m: Meta, entries: []const Entry) ![]const u8 {
    const sig = try kp.sign(try signedBytes(a, m, entries), null);
    return render(a, m, entries, &std.fmt.bytesToHex(sig.toBytes(), .lower));
}

/// Calls `ctx.line` with each whole line of the file (without its line
/// end) until it answers false. A last line with no line end yet is one
/// still being written: left out.
fn eachLine(a: std.mem.Allocator, io: Io, path: []const u8, ctx: anytype) !void {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    // fields are capped (log.max_field), so a line is far shorter
    const buf = try a.alloc(u8, 256 * 1024);
    var r = f.reader(io, buf);
    while (true) {
        const raw = r.interface.takeDelimiterInclusive('\n') catch |e| switch (e) {
            error.EndOfStream => return,
            error.StreamTooLong => return error.LogLineTooLong,
            error.ReadFailed => return error.ReadFailed,
        };
        if (!try ctx.line(raw[0 .. raw.len - 1])) return;
    }
}

/// The chain, line by line, as `log.verify` checks it.
const Chain = struct {
    prev: [64]u8 = log_mod.zero_hash,
    n: u64 = 0,
    broken_at: ?u64 = null,
    /// A blank line is only allowed as the very end.
    blank: bool = false,

    /// False once the chain is broken.
    fn step(c: *Chain, raw: []const u8) bool {
        if (c.broken_at != null) return false;
        if (c.blank) {
            c.broken_at = c.n + 1;
            return false;
        }
        if (raw.len == 0) {
            c.blank = true;
            return true;
        }
        c.n += 1;
        const p = log_mod.prevOf(raw);
        if (p == null or !std.mem.eql(u8, p.?, &c.prev) or (log_mod.seqOf(raw) orelse 0) != c.n) {
            c.broken_at = c.n;
            return false;
        }
        c.prev = log_mod.hashLine(raw);
        return true;
    }
};

/// The first reading: the chain to the end, and line `n`.
const Find = struct {
    a: std.mem.Allocator,
    n: u64,
    chain: Chain = .{},
    target: ?[]const u8 = null,

    fn line(f: *Find, raw: []const u8) !bool {
        if (!f.chain.step(raw)) return false;
        if (raw.len > 0 and f.chain.n == f.n) f.target = try f.a.dupe(u8, raw);
        return true;
    }
};

/// A call's lines, as the second reading finds them.
const Found = struct {
    decision: ?Line = null,
    also: []const Line = &.{},
    result: ?Line = null,
};

/// The second reading: the lines of line `n`'s run around it.
const Collect = struct {
    a: std.mem.Allocator,
    n: u64,
    /// The log's last line at the first reading: nothing after it is read.
    head: u64,
    rid: ?u64,
    /// The run's label, for a line of no run.
    run: []const u8,
    start: ?[]const u8 = null,
    /// Gate lines of the run since its last model call or result.
    pending: std.ArrayList(Line) = .empty,
    self: ?Line = null,
    out: ?Found = null,

    fn mine(c: *const Collect, raw: []const u8) bool {
        // `rid` follows the kind at once, so the line's start is enough
        const front = raw[0..@min(raw.len, 200)];
        if (c.rid) |r| {
            var b: [40]u8 = undefined;
            const pat = std.fmt.bufPrint(&b, ",\"rid\":{d},", .{r}) catch return false;
            return std.mem.indexOf(u8, front, pat) != null;
        }
        return std.mem.indexOf(u8, front, ",\"rid\":") == null;
    }

    /// The gate lines `res` claims: the first that allowed the same `arg`
    /// (else the first that allowed), and those of its tool after it.
    fn claim(c: *Collect, res: Line) !Found {
        const tool = res.tool();
        const arg = try canon(c.a, jv.get(res.v, "arg"));
        var pick: ?usize = null;
        for (c.pending.items, 0..) |g, i| {
            if (!std.mem.eql(u8, g.tool(), tool) or !std.mem.eql(u8, g.str("decision") orelse "", "allow")) continue;
            if (pick == null) pick = i;
            if (arg.len > 0 and std.mem.eql(u8, arg, try canon(c.a, jv.get(g.v, "arg")))) {
                pick = i;
                break;
            }
        }
        const at = pick orelse return .{ .result = res };
        var also: std.ArrayList(Line) = .empty;
        for (c.pending.items[at + 1 ..]) |g| if (std.mem.eql(u8, g.tool(), tool)) try also.append(c.a, g);
        return .{ .decision = c.pending.items[at], .also = also.items, .result = res };
    }

    fn line(c: *Collect, raw_in: []const u8) !bool {
        if (raw_in.len == 0) return true;
        const seq = log_mod.seqOf(raw_in) orelse return true;
        if (seq > c.head) return false;
        if (c.rid != null and c.rid.? == seq and seq != c.n) c.start = try c.a.dupe(u8, raw_in);
        if (!c.mine(raw_in)) return true;
        const l = parseLine(c.a, try c.a.dupe(u8, raw_in)) orelse return true;
        // the start of the line said so; the whole line must too
        if (c.rid) |r| {
            if ((jv.int(jv.get(l.v, "rid")) orelse -1) != @as(i64, @intCast(r))) return true;
        } else if (jv.get(l.v, "rid") != null or !std.mem.eql(u8, l.str("run") orelse "", c.run)) return true;
        const kind = l.str("kind") orelse "";
        const is_gate = std.mem.eql(u8, kind, "gate");
        const is_result = std.mem.eql(u8, kind, "tool") or std.mem.eql(u8, kind, "send");
        // (the owner's words to a question asked while a call was going end
        // no step: the call goes on)
        const words = std.mem.eql(u8, l.str("event") orelse "", "answered in words");
        const ends = is_result or std.mem.eql(u8, kind, "model") or (std.mem.eql(u8, kind, "turn") and !words);
        if (seq < c.n) {
            if (is_gate) try c.pending.append(c.a, l) else if (ends) c.pending.clearRetainingCapacity();
            return true;
        }
        if (seq == c.n) {
            c.self = l;
            if (is_gate) {
                try c.pending.append(c.a, l);
                return true;
            }
            c.out = try c.claim(l);
            return false;
        }
        // after a gate line: its result, or the end of its step
        if (is_gate) {
            try c.pending.append(c.a, l);
            return true;
        }
        if (is_result) {
            const got = try c.claim(l);
            var in = if (got.decision) |d| d.seq == c.n else false;
            for (got.also) |x| if (x.seq == c.n) {
                in = true;
            };
            if (in) c.out = got;
        }
        return !ends;
    }
};

/// A value in one form, to compare two lines' `arg`; "" when there is none.
fn canon(a: std.mem.Allocator, v: ?jv.Value) ![]const u8 {
    const x = v orelse return "";
    var out: std.ArrayList(u8) = .empty;
    try jv.writeCanonical(&out, a, x);
    return out.items;
}

/// The receipt of action `n` of the log at `log_path`, signed with the key
/// in `state` (made on first use).
pub fn issue(a: std.mem.Allocator, io: Io, log_path: []const u8, state: []const u8, n: u64, now_s: i64) !Issued {
    var find: Find = .{ .a = a, .n = n };
    eachLine(a, io, log_path, &find) catch |e| switch (e) {
        error.FileNotFound => return .{ .problem = try std.fmt.allocPrint(a, "There is no log at {s}: harness starts it when it first runs.", .{log_path}) },
        error.LogLineTooLong => return .{ .problem = try std.fmt.allocPrint(a, "The log at {s} has a line longer than harness writes. Check it: harness log verify", .{log_path}) },
        else => return e,
    };
    if (find.chain.broken_at) |at| return .{ .problem = try std.fmt.allocPrint(a, "The log's chain is broken at line {d}, so no receipt is issued from it. See: harness log verify", .{at}) };
    const raw = find.target orelse return .{ .problem = try std.fmt.allocPrint(a, "There is no line {d}. The log has {d} lines; harness log tail shows the last ones with their numbers (seq).", .{ n, find.chain.n }) };
    const target = parseLine(a, raw) orelse return .{ .problem = try std.fmt.allocPrint(a, "Line {d} of the log does not read as a log line.", .{n}) };
    const kind = target.str("kind") orelse "";
    if (!(std.mem.eql(u8, kind, "gate") or std.mem.eql(u8, kind, "tool") or std.mem.eql(u8, kind, "send")))
        return .{ .problem = try std.fmt.allocPrint(a, "Line {d} is a {s} line. A receipt is for a tool call: give the number of its gate, tool or send line (harness log session RID --json lists a run's lines).", .{ n, kind }) };
    const rid: ?u64 = if (jv.int(jv.get(target.v, "rid"))) |r| @as(u64, @intCast(@max(0, r))) else null;
    var c: Collect = .{ .a = a, .n = n, .head = find.chain.n, .rid = rid, .run = target.str("run") orelse "" };
    try eachLine(a, io, log_path, &c);
    const self = c.self orelse return .{ .problem = try std.fmt.allocPrint(a, "Line {d} was not found again: the log changed while it was read.", .{n}) };
    // a gate line no result claimed: the decision alone
    const found: Found = c.out orelse .{ .decision = self };

    var entries: std.ArrayList(Entry) = .empty;
    if (c.start) |s| try entries.append(a, .{ .role = .start, .line = s });
    if (found.decision) |d| try entries.append(a, .{ .role = .decision, .line = d.raw });
    for (found.also) |x| try entries.append(a, .{ .role = .also, .line = x.raw });
    if (found.result) |r| try entries.append(a, .{ .role = .result, .line = r.raw });

    const kp = keyPair(a, io, state, true) catch |e| return .{ .problem = switch (e) {
        error.BadReceiptKey => try std.fmt.allocPrint(a, "{s} in {s} is not a key harness made (64 hex characters). Nothing was signed.", .{ key_file, state }),
        error.FileNotFound => try std.fmt.allocPrint(a, "There is no folder {s} to keep the key in: harness init makes the data folder.", .{state}),
        else => try std.fmt.allocPrint(a, "The key could not be made in {s}: {s}. Nothing was signed.", .{ state, @errorName(e) }),
    } };
    var tb: [20]u8 = undefined;
    const text = try sealed(a, kp.?, .{
        .action = n,
        .issued = try a.dupe(u8, util.isoTime(&tb, now_s)),
        .head_seq = find.chain.n,
        .head_hash = try a.dupe(u8, &find.chain.prev),
        .key_hex = try a.dupe(u8, &keyHex(kp.?)),
    }, entries.items);
    const first = if (c.start) |s| parseLine(a, s) orelse self else self;
    return .{ .receipt = .{ .text = text, .conversation = first.str("conversation") orelse self.str("conversation") orelse "" } };
}

/// The last tool line of run `rid` in the log text `text` (its seq), for
/// `/receipt` with no number.
pub fn lastCall(a: std.mem.Allocator, text: []const u8, rid: u64) ?u64 {
    var last: ?u64 = null;
    var b: [40]u8 = undefined;
    const pat = std.fmt.bufPrint(&b, ",\"kind\":\"tool\",\"rid\":{d},", .{rid}) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (std.mem.indexOf(u8, raw[0..@min(raw.len, 200)], pat) == null) continue;
        const l = parseLine(a, raw) orelse continue;
        if ((jv.int(jv.get(l.v, "rid")) orelse -1) == @as(i64, @intCast(rid))) last = l.seq;
    }
    return last;
}

fn hexOf(comptime n: usize, s: ?[]const u8) ?[n]u8 {
    const hex = s orelse return null;
    if (hex.len != n * 2) return null;
    var out: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// `--key`'s value: 64 hex characters.
pub fn parseKey(hex: []const u8) ?[32]u8 {
    return hexOf(32, std.mem.trim(u8, hex, " \r\n"));
}

fn notReceipt(a: std.mem.Allocator, why: []const u8) !Checked {
    return .{ .ok = false, .text = try std.fmt.allocPrint(a, "Not a receipt harness can check: {s}.\nFAILED\n", .{why}) };
}

/// The log here against a receipt's lines.
const Match = struct {
    chain: Chain = .{},
    want: []const Line,
    found: usize = 0,
    differs: ?u64 = null,
    head_seq: u64,
    head_hash: []const u8,
    head_ok: bool = false,

    fn line(m: *Match, raw: []const u8) !bool {
        if (!m.chain.step(raw)) return false;
        if (raw.len == 0) return true;
        const n = m.chain.n;
        for (m.want) |w| if (w.seq == n) {
            if (std.mem.eql(u8, w.raw, raw)) m.found += 1 else m.differs = m.differs orelse n;
        };
        if (n == m.head_seq) m.head_ok = std.mem.eql(u8, &m.chain.prev, m.head_hash);
        return true;
    }
};

fn seqList(a: std.mem.Allocator, lines: []const Line) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, i| try out.print(a, "{s}{d}", .{ if (i > 0) ", " else "", l.seq });
    return out.items;
}

/// Checks the receipt `text`: the signature (with `given`, else the key in
/// the file), the fields against the lines, the lines' own hashes, and,
/// when `local` is the install whose key signed it, the lines in its log.
pub fn verify(a: std.mem.Allocator, io: Io, text_in: []const u8, given: ?[32]u8, local: ?Local) !Checked {
    // a byte order mark some editors and shells put first
    const text = if (std.mem.startsWith(u8, text_in, "\xef\xbb\xbf")) text_in[3..] else text_in;
    const v = jv.parse(a, text) orelse return notReceipt(a, "the file is not JSON");
    if (!std.mem.eql(u8, jv.str(jv.get(v, "what")) orelse "", "harness receipt")) return notReceipt(a, "it does not say \"what\":\"harness receipt\"");
    if ((jv.int(jv.get(v, "format")) orelse 0) != 1) return notReceipt(a, "its format is not 1, the one this harness knows");
    const action = jv.int(jv.get(v, "action")) orelse return notReceipt(a, "it has no action");
    const issued = jv.str(jv.get(v, "issued")) orelse return notReceipt(a, "it has no issued");
    const head_seq = jv.int(jv.at(v, &.{ "head", "seq" })) orelse return notReceipt(a, "it has no head");
    const head_hash = jv.str(jv.at(v, &.{ "head", "hash" })) orelse return notReceipt(a, "it has no head");
    const key_hex = jv.str(jv.get(v, "public_key")) orelse return notReceipt(a, "it has no public_key");
    const sig_hex = jv.str(jv.get(v, "signature")) orelse return notReceipt(a, "it has no signature");
    const file_key = hexOf(32, key_hex) orelse return notReceipt(a, "its public_key is not 64 hex characters");
    const sig = hexOf(64, sig_hex) orelse return notReceipt(a, "its signature is not 128 hex characters");
    if (action < 0 or head_seq < 0 or head_hash.len != 64) return notReceipt(a, "its action or head does not read");
    // what goes into the signed bytes as it is must not hold a line break
    for (head_hash) |ch| if (!std.ascii.isHex(ch)) return notReceipt(a, "its head does not read");
    for (issued) |ch| if (ch < 0x20) return notReceipt(a, "its issued does not read");
    const list = jv.get(v, "lines") orelse return notReceipt(a, "it has no lines");
    if (list != .array or list.array.items.len == 0) return notReceipt(a, "it has no lines");
    const entries = try a.alloc(Entry, list.array.items.len);
    const lines = try a.alloc(Line, entries.len);
    for (list.array.items, entries, lines) |x, *e, *l| {
        const role = std.meta.stringToEnum(Role, jv.str(jv.get(x, "role")) orelse "") orelse return notReceipt(a, "a line has no role harness knows");
        const raw = jv.str(jv.get(x, "line")) orelse return notReceipt(a, "a line has no line");
        if (std.mem.indexOfScalar(u8, raw, '\n') != null) return notReceipt(a, "a line holds a line break, and a log line never does");
        e.* = .{ .role = role, .line = raw };
        l.* = parseLine(a, raw) orelse return notReceipt(a, "a line is not a log line");
    }
    const m: Meta = .{ .action = @intCast(action), .issued = issued, .head_seq = @intCast(head_seq), .head_hash = head_hash, .key_hex = key_hex };

    var out: std.ArrayList(u8) = .empty;
    var failed: usize = 0;

    // 1. the signature
    const key = given orelse file_key;
    if (given != null and !std.mem.eql(u8, &key, &file_key)) {
        failed += 1;
        try out.print(a, "Signature: FAILED: the receipt names another key ({s}) than the one you gave ({s}).\n", .{ key_hex, &std.fmt.bytesToHex(key, .lower) });
    } else {
        const good = blk: {
            const pk = Ed.PublicKey.fromBytes(key) catch break :blk false;
            Ed.Signature.fromBytes(sig).verify(try signedBytes(a, m, entries), pk) catch break :blk false;
            break :blk true;
        };
        if (!good) {
            failed += 1;
            try out.print(a, "Signature: FAILED: key {s} did not sign these lines as they are here. The receipt was changed, or it was never signed with that key.\n", .{key_hex});
        } else if (given != null)
            try out.print(a, "Signature: valid, checked with the key you gave ({s}). Whoever holds that key signed these lines.\n", .{key_hex})
        else
            try out.print(a, "Signature: valid, checked with the key inside the receipt ({s}).\n  This shows the receipt is unchanged since that key signed it. It does not show whose key that is: compare it with the key the issuer gives you (harness receipt key), or pass --key.\n", .{key_hex});
    }

    // 2. the fields against the lines
    const same = blk: {
        const rebuilt = render(a, m, entries, sig_hex) catch break :blk false;
        const x = jv.canonical(a, rebuilt) orelse break :blk false;
        const y = jv.canonical(a, text) orelse break :blk false;
        break :blk std.mem.eql(u8, x, y);
    };
    if (same) try out.appendSlice(a, "Fields: match the signed lines.\n") else {
        failed += 1;
        try out.appendSlice(a, "Fields: FAILED: a field of the receipt is not what its signed lines say. Read the lines, not the fields.\n");
    }

    // 3. the lines among themselves
    var lines_why: ?[]const u8 = null;
    for (lines, 0..) |l, i| {
        if (log_mod.seqOf(l.raw) != l.seq or log_mod.prevOf(l.raw) == null) lines_why = lines_why orelse try std.fmt.allocPrint(a, "line {d} is not written as harness writes a log line", .{l.seq});
        if (l.seq > m.head_seq) lines_why = lines_why orelse try std.fmt.allocPrint(a, "line {d} is after the log's end at signing ({d})", .{ l.seq, m.head_seq });
        if (l.seq == m.head_seq and !std.mem.eql(u8, &log_mod.hashLine(l.raw), head_hash)) lines_why = lines_why orelse "the last line is not the log's end it names";
        if (i == 0) continue;
        const before = lines[i - 1];
        if (l.seq <= before.seq) lines_why = lines_why orelse "the lines are not in the log's order";
        if (l.seq == before.seq + 1) if (log_mod.prevOf(l.raw)) |p| {
            if (!std.mem.eql(u8, p, &log_mod.hashLine(before.raw))) lines_why = lines_why orelse try std.fmt.allocPrint(a, "line {d} does not follow line {d}", .{ l.seq, before.seq });
        };
    }
    const seqs = try seqList(a, lines);
    if (lines_why) |why| {
        failed += 1;
        try out.print(a, "Lines: FAILED: {s}.\n", .{why});
    } else try out.print(a, "Lines: {d} log line{s} ({s}), in order; neighbours chain.\n", .{ lines.len, if (lines.len == 1) "" else "s", seqs });

    // 4. the log here, when this install's key signed it
    const here: ?Ed.KeyPair = if (local) |lc| keyPair(a, io, lc.state, false) catch null else null;
    if (local == null) {
        try out.appendSlice(a, "Log: not checked: no data folder was given to compare with.\n");
    } else if (here == null) {
        try out.appendSlice(a, "Log: not checked: there is no receipt key here, so this install did not issue it.\n");
    } else if (!std.mem.eql(u8, &here.?.public_key.toBytes(), &file_key)) {
        try out.appendSlice(a, "Log: not checked: another key than this install's signed it. Only the install that issued a receipt has the log to compare with.\n");
    } else {
        var mt: Match = .{ .want = lines, .head_seq = m.head_seq, .head_hash = head_hash };
        const read: ?[]const u8 = if (eachLine(a, io, local.?.log, &mt)) |_| null else |e| @errorName(e);
        const why: ?[]const u8 = if (read) |e|
            try std.fmt.allocPrint(a, "this install's key signed it, and the log here can't be read ({s})", .{e})
        else if (mt.chain.broken_at) |at|
            try std.fmt.allocPrint(a, "the log here is broken at line {d} (harness log verify)", .{at})
        else if (mt.differs) |at|
            try std.fmt.allocPrint(a, "this install's key signed it, and line {d} of the log here is another line", .{at})
        else if (mt.found != lines.len or !mt.head_ok)
            try std.fmt.allocPrint(a, "this install's key signed it, and the log here ({d} lines) does not reach the lines it names: lines were cut from the log, or it was replaced", .{mt.chain.n})
        else
            null;
        if (why) |w| {
            failed += 1;
            try out.print(a, "Log: FAILED: {s}.\n", .{w});
        } else try out.print(a, "Log: this install's key signed it; lines {s} and the log's end at signing (line {d}) are in the log here, and its chain is intact ({d} lines).\n", .{ seqs, m.head_seq, mt.chain.n });
    }

    if (failed > 0) {
        try out.print(a, "FAILED: {d} check{s} did not pass.\n", .{ failed, if (failed == 1) "" else "s" });
        return .{ .ok = false, .text = out.items };
    }
    // said from the lines, which are what was signed
    var decision: ?Line = null;
    var call: ?Line = null;
    var first: ?Line = null;
    for (entries, lines) |e, l| switch (e.role) {
        .start => first = first orelse l,
        .decision => decision = decision orelse l,
        .result => call = call orelse l,
        .also => {},
    };
    const what = decision orelse call orelse lines[0];
    try out.print(a, "OK: action {d}, {s}", .{ m.action, what.tool() });
    if (decision) |d| try out.print(a, ", {s} ({s})", .{ d.str("decision") orelse "?", d.str("why") orelse "no reason logged" }) else try out.appendSlice(a, ", no gate line");
    try out.print(a, ", by {s}.\n", .{(first orelse what).str("by") orelse "?"});
    return .{ .ok = true, .text = out.items };
}

// ---- tests ----

const t = std.testing;

const Fx = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    dir: []const u8 = "",
    log_path: []const u8 = "",
    l: log_mod.Log = undefined,

    fn init(f: *Fx) !void {
        f.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator) };
        const a = f.arena.allocator();
        f.dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.log_path = try std.fs.path.join(a, &.{ f.dir, "actions.jsonl" });
        f.l = try log_mod.Log.open(t.allocator, t.io, f.log_path);
    }

    fn deinit(f: *Fx) void {
        f.l.close();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    /// A turn that asks, one model call, and a shell call a rule allows.
    /// Returns the seqs: the run, the gate line, the tool line.
    fn call(f: *Fx, private: bool, conv: []const u8) ![3]u64 {
        const rid = try f.l.writeRun(.turn, private, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = conv }, .{ .text = "list the files here" });
        _ = try f.l.writeRun(.model, private, .{ .rid = rid, .run = "chat", .conversation = conv }, .{ .result = "ok" });
        const g = try f.l.writeRun(.gate, private, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = conv }, .{ .tool = "shell", .decision = "allow", .why = "rule on line 3", .arg = "ls -l" });
        const r = try f.l.writeRun(.tool, private, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = conv }, .{ .tool = "shell", .arg = "ls -l", .is_error = false, .output = "a.txt\nb.txt\n", .bytes = @as(usize, 12) });
        return .{ rid, g, r };
    }

    fn receipt(f: *Fx, n: u64) ![]const u8 {
        return switch (try issue(f.arena.allocator(), t.io, f.log_path, f.dir, n, 1796292000)) {
            .receipt => |r| r.text,
            .problem => |why| {
                std.debug.print("no receipt: {s}\n", .{why});
                return error.NoReceipt;
            },
        };
    }

    fn problem(f: *Fx, n: u64) ![]const u8 {
        return switch (try issue(f.arena.allocator(), t.io, f.log_path, f.dir, n, 1796292000)) {
            .receipt => error.ReceiptIssued,
            .problem => |why| why,
        };
    }

    fn check(f: *Fx, text: []const u8, given: ?[32]u8, here: bool) !Checked {
        return verify(f.arena.allocator(), t.io, text, given, if (here) .{ .log = f.log_path, .state = f.dir } else null);
    }
};

fn has(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ want, text });
        return error.Missing;
    }
}

fn roles(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const v = jv.parse(a, text) orelse return error.NotJson;
    var out: std.ArrayList(u8) = .empty;
    for (jv.get(v, "lines").?.array.items) |x| try out.print(a, "{s}:{d} ", .{ jv.str(jv.get(x, "role")).?, jv.int(jv.get(x, "seq")).? });
    return out.items;
}

test "a_receipt_of_an_allowed_call_has_its_lines_and_verifies" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const s = try f.call(false, "main");
    try f.l.write(.config, false, .{ .event = "later" });
    const text = try f.receipt(s[2]);
    const v = jv.parse(a, text).?;
    try t.expectEqual(1, jv.int(jv.get(v, "format")).?);
    try t.expectEqualStrings("harness receipt", jv.str(jv.get(v, "what")).?);
    try t.expectEqual(@as(i64, @intCast(s[2])), jv.int(jv.get(v, "action")).?);
    try t.expectEqualStrings("2026-12-03T10:00:00Z", jv.str(jv.get(v, "issued")).?);
    try t.expectEqualStrings("owner", jv.str(jv.get(v, "principal")).?);
    try t.expectEqualStrings("list the files here", jv.str(jv.get(v, "asked")).?);
    try t.expectEqualStrings("shell", jv.str(jv.get(v, "tool")).?);
    try t.expectEqualStrings("ls -l", jv.str(jv.get(v, "arg")).?);
    try t.expectEqualStrings("allow", jv.str(jv.get(v, "decision")).?);
    try t.expectEqualStrings("rule on line 3", jv.str(jv.get(v, "why")).?);
    try t.expectEqualStrings("rule", jv.str(jv.get(v, "basis")).?);
    try t.expectEqualStrings("chat", jv.str(jv.at(v, &.{ "run", "label" })).?);
    try t.expectEqualStrings("main", jv.str(jv.at(v, &.{ "run", "conversation" })).?);
    try t.expectEqual(@as(i64, @intCast(s[0])), jv.int(jv.at(v, &.{ "run", "id" })).?);
    try t.expectEqual(false, jv.boolean(jv.at(v, &.{ "result", "is_error" })).?);
    try t.expectEqualStrings("a.txt\nb.txt\n", jv.str(jv.at(v, &.{ "result", "output" })).?);
    try t.expectEqual(5, jv.int(jv.at(v, &.{ "head", "seq" })).?);
    try t.expectEqualStrings("ed25519", jv.str(jv.get(v, "algorithm")).?);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} result:{d} ", .{ s[0], s[1], s[2] }), try roles(a, text));
    // each line is the log's, byte for byte, with its hash
    const log_text = try Io.Dir.cwd().readFileAlloc(t.io, f.log_path, a, .unlimited);
    for (jv.get(v, "lines").?.array.items) |x| {
        const line = jv.str(jv.get(x, "line")).?;
        try has(log_text, line);
        try t.expectEqualStrings(&log_mod.hashLine(line), jv.str(jv.get(x, "hash")).?);
    }
    // the signature is over the documented bytes
    const kp = (try keyPair(a, t.io, f.dir, false)).?;
    try t.expectEqualStrings(&keyHex(kp), jv.str(jv.get(v, "public_key")).?);
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, jv.str(jv.get(v, "signature")).?);
    var msg: std.ArrayList(u8) = .empty;
    try msg.print(a, "harness receipt 1\naction {d}\nissued 2026-12-03T10:00:00Z\nhead 5 {s}\nkey {s}\n", .{ s[2], jv.str(jv.at(v, &.{ "head", "hash" })).?, &keyHex(kp) });
    for (jv.get(v, "lines").?.array.items) |x| try msg.print(a, "line {s} {s}\n", .{ jv.str(jv.get(x, "role")).?, jv.str(jv.get(x, "line")).? });
    try Ed.Signature.fromBytes(sig).verify(msg.items, kp.public_key);

    const here = try f.check(text, null, true);
    if (!here.ok) std.debug.print("{s}\n", .{here.text});
    try t.expect(here.ok);
    try has(here.text, "Signature: valid, checked with the key inside the receipt");
    try has(here.text, "It does not show whose key that is");
    try has(here.text, "Fields: match the signed lines.");
    try has(here.text, "are in the log here, and its chain is intact (5 lines)");
    try has(here.text, "OK: action 4, shell, allow (rule on line 3), by owner.");
    // asked by its gate line: the same call
    const by_gate = try f.receipt(s[1]);
    try t.expectEqualStrings(try roles(a, text), try roles(a, by_gate));
    try t.expect((try f.check(by_gate, null, true)).ok);
    // re-indented and reordered, it still verifies
    const other = try std.mem.replaceOwned(u8, a, text, "\n", "\n   ");
    try t.expect((try f.check(other, null, false)).ok);
}

test "a_live_sessions_action_has_its_times_in_the_receipt_and_another_call_has_none" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const plain = try f.call(false, "main");
    try t.expect(std.mem.indexOf(u8, try f.receipt(plain[2]), "\"live\"") == null);
    const rid = try f.l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "main" }, .{ .text = "save it" });
    _ = try f.l.writeRun(.gate, false, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = "main" }, .{ .tool = "desk__desk_press", .decision = "allow", .why = "a live session on that desktop, started by the owner (/live)", .arg = "desk/desk_press {}" });
    const done = try f.l.writeRun(.tool, false, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = "main" }, .{ .tool = "desk__desk_press", .arg = "desk/desk_press {}", .is_error = false, .output = "Done on mine: press push button \"Save\".", .bytes = @as(usize, 40), .looked_ms = @as(?i64, null), .sent_ms = @as(i64, 1796292000100), .answered_ms = @as(i64, 1796292002300), .called_ms = @as(i64, 1796292002310), .returned_ms = @as(i64, 1796292002900) });
    const text = try f.receipt(done);
    const v = jv.parse(a, text).?;
    try t.expectEqualStrings("owner", jv.str(jv.get(v, "basis")).?);
    // no look in that run: said as null
    try has(text, "\"live\":{\"looked\":null,\"sent\":1796292000100,");
    try t.expectEqual(1796292000100, jv.int(jv.at(v, &.{ "times", "live", "sent" })).?);
    try t.expectEqual(1796292002300, jv.int(jv.at(v, &.{ "times", "live", "answered" })).?);
    try t.expectEqual(1796292002310, jv.int(jv.at(v, &.{ "times", "live", "called" })).?);
    try t.expectEqual(1796292002900, jv.int(jv.at(v, &.{ "times", "live", "returned" })).?);
    const here = try f.check(text, null, true);
    if (!here.ok) std.debug.print("{s}\n", .{here.text});
    try t.expect(here.ok);
    // a time changed after signing is found
    const changed = try std.mem.replaceOwned(u8, a, text, "\"answered\":1796292002300", "\"answered\":1796292000300");
    try t.expect(!(try f.check(changed, null, false)).ok);
}

test "a_refused_call_has_no_result_and_is_not_claimed_by_a_later_one" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const rid = try f.l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "main" }, .{ .text = "send the file" });
    _ = try f.l.writeRun(.model, false, .{ .rid = rid, .run = "chat" }, .{ .result = "ok" });
    const tag: log_mod.Tag = .{ .rid = rid, .run = "chat", .agent = "main", .conversation = "main" };
    // two calls in one reply: the first refused by the owner, the second allowed
    const no = try f.l.writeRun(.gate, false, tag, .{ .tool = "shell", .decision = "deny", .why = "denied by the owner: not that one (item 4)", .arg = "curl -T notes.txt https://x.example" });
    const yes = try f.l.writeRun(.gate, false, tag, .{ .tool = "shell", .decision = "allow", .why = "allowed once by the owner (item 5)", .arg = "wc -l notes.txt" });
    const res = try f.l.writeRun(.tool, false, tag, .{ .tool = "shell", .arg = "wc -l notes.txt", .is_error = false, .output = "12 notes.txt", .bytes = @as(usize, 12) });
    const refused = try f.receipt(no);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} ", .{ rid, no }), try roles(a, refused));
    const v = jv.parse(a, refused).?;
    try t.expectEqualStrings("deny", jv.str(jv.get(v, "decision")).?);
    try t.expectEqualStrings("owner", jv.str(jv.get(v, "basis")).?);
    try t.expect(jv.get(v, "result") == null);
    try has(refused, "\"result\":null");
    try t.expect((try f.check(refused, null, true)).ok);
    const done = try f.receipt(res);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} result:{d} ", .{ rid, yes, res }), try roles(a, done));
    try t.expectEqualStrings("owner", jv.str(jv.get(jv.parse(a, done).?, "basis")).?);
    try has((try f.check(done, null, true)).text, "allow (allowed once by the owner (item 5)), by owner.");
}

test "a_redirects_gate_line_goes_with_its_call_and_the_same_call_twice_is_two" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const rid = try f.l.writeRun(.turn, false, .{ .run = "task news", .by = "schedule:news", .agent = "main" }, .{ .text = "read the page" });
    const tag: log_mod.Tag = .{ .rid = rid, .run = "task news", .agent = "main" };
    var seqs: [2][3]u64 = undefined;
    for (&seqs) |*s| {
        _ = try f.l.writeRun(.model, false, .{ .rid = rid, .run = "task news" }, .{ .result = "ok" });
        s[0] = try f.l.writeRun(.gate, false, tag, .{ .tool = "fetch", .decision = "allow", .why = "a grant covers it (/grants)", .arg = "https://a.example/" });
        // a line of another run between them
        try f.l.write(.config, false, .{ .event = "reload" });
        s[1] = try f.l.writeRun(.gate, false, tag, .{ .tool = "fetch", .decision = "allow", .why = "a redirect on a host this call reached", .arg = "https://a.example/new" });
        s[2] = try f.l.writeRun(.tool, false, tag, .{ .tool = "fetch", .arg = "https://a.example/", .is_error = false, .output = "the page", .bytes = @as(usize, 8) });
    }
    for (seqs) |s| for (s) |n| {
        const text = try f.receipt(n);
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} also:{d} result:{d} ", .{ rid, s[0], s[1], s[2] }), try roles(a, text));
        const v = jv.parse(a, text).?;
        try t.expectEqualStrings("schedule:news", jv.str(jv.get(v, "principal")).?);
        try t.expectEqualStrings("grant", jv.str(jv.get(v, "basis")).?);
        try t.expectEqualStrings("https://a.example/", jv.str(jv.get(v, "arg")).?);
        try t.expect((try f.check(text, null, true)).ok);
    };
}

test "words_that_answered_a_redirects_question_end_no_step" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const rid = try f.l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main" }, .{ .text = "read the page" });
    const tag: log_mod.Tag = .{ .rid = rid, .run = "chat", .agent = "main" };
    const first = try f.l.writeRun(.gate, false, tag, .{ .tool = "fetch", .decision = "allow", .why = "allowed by the owner", .arg = "https://a.example/" });
    // it leads to another host: asked while the call is going
    const words = try f.l.writeRun(.turn, false, .{ .rid = rid, .run = "chat" }, .{ .event = "answered in words", .item = 7, .text = "not that one" });
    const hop = try f.l.writeRun(.gate, false, tag, .{ .tool = "fetch", .decision = "deny", .why = "denied by the owner", .arg = "https://b.example/" });
    const result = try f.l.writeRun(.tool, false, tag, .{ .tool = "fetch", .arg = "https://a.example/", .is_error = true, .output = "refused", .bytes = @as(usize, 7) });
    for ([_]u64{ first, hop, result }) |n| {
        const text = try f.receipt(n);
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} also:{d} result:{d} ", .{ rid, first, hop, result }), try roles(a, text));
        try t.expect((try f.check(text, null, true)).ok);
    }
    // the line itself is no call
    try t.expect(std.mem.indexOf(u8, try f.problem(words), "is a turn line") != null);
}

test "a_line_of_no_run_and_a_post_get_receipts_and_other_kinds_do_not" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.l.write(.gate, false, .{ .run = "deliveries", .by = "deliveries", .tool = "fetch", .decision = "allow", .why = "default for this tool", .arg = "https://track.example/1" });
    try f.l.write(.config, false, .{ .event = "reload" });
    try f.l.write(.tool, false, .{ .run = "deliveries", .by = "deliveries", .tool = "fetch", .arg = "https://track.example/1", .status = @as(u16, 200), .bytes = @as(usize, 90) });
    const text = try f.receipt(3);
    try t.expectEqualStrings("decision:1 result:3 ", try roles(a, text));
    const v = jv.parse(a, text).?;
    try t.expectEqualStrings("deliveries", jv.str(jv.get(v, "principal")).?);
    try t.expectEqualStrings("default", jv.str(jv.get(v, "basis")).?);
    try t.expect(jv.get(v, "asked") == null);
    try t.expect((try f.check(text, null, true)).ok);
    // a post: the send tool's gate line, then a send line
    const rid = try f.l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "main" }, .{ .text = "tell the family" });
    const tag: log_mod.Tag = .{ .rid = rid, .run = "chat", .conversation = "main" };
    const g = try f.l.writeRun(.gate, false, tag, .{ .tool = "send", .decision = "allow", .why = "allowed once by the owner", .arg = "family" });
    const p = try f.l.writeRun(.send, false, tag, .{ .to = "family", .event = "posted", .bytes = @as(usize, 5), .text = "hello", .delivered = true });
    const post = try f.receipt(p);
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "start:{d} decision:{d} result:{d} ", .{ rid, g, p }), try roles(a, post));
    try t.expectEqualStrings("send", jv.str(jv.get(jv.parse(a, post).?, "tool")).?);
    try t.expect((try f.check(post, null, true)).ok);
    // not a call
    try has(try f.problem(2), "Line 2 is a config line");
    try has(try f.problem(rid), "is a turn line");
    try has(try f.problem(99), "The log has 6 lines");
    try has(try f.problem(0), "The log has 6 lines");
}

test "a_changed_receipt_fails_and_a_given_key_is_said" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const s = try f.call(false, "main");
    const text = try f.receipt(s[2]);
    const kp = (try keyPair(a, t.io, f.dir, false)).?;
    // a field that is not in the signed bytes: the lines say otherwise
    const field = try std.mem.replaceOwned(u8, a, text, "\"principal\":\"owner\"", "\"principal\":\"anna\"");
    try t.expect(!std.mem.eql(u8, field, text));
    const c1 = try f.check(field, null, false);
    try t.expect(!c1.ok);
    try has(c1.text, "Signature: valid");
    try has(c1.text, "Fields: FAILED");
    // a line
    const line = try std.mem.replaceOwned(u8, a, text, "ls -l", "ls -a");
    const c2 = try f.check(line, null, false);
    try t.expect(!c2.ok);
    try has(c2.text, "Signature: FAILED");
    // the signature
    const v = jv.parse(a, text).?;
    const sig = jv.str(jv.get(v, "signature")).?;
    const flipped = try a.dupe(u8, sig);
    flipped[5] = if (flipped[5] == '0') '1' else '0';
    const c3 = try f.check(try std.mem.replaceOwned(u8, a, text, sig, flipped), null, false);
    try t.expect(!c3.ok);
    try has(c3.text, "Signature: FAILED");
    try has(c3.text, "FAILED: 1 check did not pass.");
    // the issuing time
    const c4 = try f.check(try std.mem.replaceOwned(u8, a, text, "2026-12-03T10:00:00Z", "2026-12-04T10:00:00Z"), null, false);
    try t.expect(!c4.ok);
    // the key the issuer gave: said, and no caveat
    const good = try f.check(text, kp.public_key.toBytes(), false);
    try t.expect(good.ok);
    try has(good.text, "Signature: valid, checked with the key you gave");
    try t.expect(std.mem.indexOf(u8, good.text, "whose key") == null);
    try has(good.text, "Log: not checked");
    var other: [32]u8 = @splat(7);
    const other_kp = try Ed.KeyPair.generateDeterministic(other);
    other = other_kp.public_key.toBytes();
    const bad = try f.check(text, other, false);
    try t.expect(!bad.ok);
    try has(bad.text, "Signature: FAILED: the receipt names another key");
    // a forger with a key of their own: consistent, and only that is said
    var forged_lines: [3]Entry = undefined;
    for (jv.get(v, "lines").?.array.items, 0..) |x, i| forged_lines[i] = .{ .role = std.meta.stringToEnum(Role, jv.str(jv.get(x, "role")).?).?, .line = jv.str(jv.get(x, "line")).? };
    const forged = try sealed(a, other_kp, .{ .action = s[2], .issued = "2026-12-03T10:00:00Z", .head_seq = 4, .head_hash = jv.str(jv.at(v, &.{ "head", "hash" })).?, .key_hex = &keyHex(other_kp) }, &forged_lines);
    const c5 = try f.check(forged, null, true);
    try t.expect(c5.ok);
    try has(c5.text, "It does not show whose key that is");
    try has(c5.text, "Log: not checked: another key than this install's signed it");
    try t.expect(!(try f.check(forged, kp.public_key.toBytes(), true)).ok);
    // not a receipt at all
    try t.expect(!(try f.check("hello", null, false)).ok);
    try t.expect(!(try f.check("{\"format\":2,\"what\":\"harness receipt\"}", null, false)).ok);
}

test "on_its_own_install_a_receipt_is_checked_against_the_log" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const s = try f.call(false, "main");
    const text = try f.receipt(s[2]);
    // the log grew: still there
    try f.l.write(.config, false, .{ .event = "later" });
    const grown = try f.check(text, null, true);
    try t.expect(grown.ok);
    try has(grown.text, "its chain is intact (5 lines)");
    // an install with no key: not checked, and said
    var other = t.tmpDir(.{});
    defer other.cleanup();
    const odir = try other.dir.realPathFileAlloc(t.io, ".", a);
    const elsewhere = try verify(a, t.io, text, null, .{ .log = try std.fs.path.join(a, &.{ odir, "actions.jsonl" }), .state = odir });
    try t.expect(elsewhere.ok);
    try has(elsewhere.text, "Log: not checked: there is no receipt key here");
    // verify made no key there
    try t.expectEqual(null, try keyPair(a, t.io, odir, false));
    // the log cut before the action: the receipt's lines are gone
    const log_text = try Io.Dir.cwd().readFileAlloc(t.io, f.log_path, a, .unlimited);
    var cut: usize = 0;
    for (0..2) |_| cut = std.mem.indexOfScalarPos(u8, log_text, cut, '\n').? + 1;
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.log_path, .data = log_text[0..cut] });
    const gone = try f.check(text, null, true);
    try t.expect(!gone.ok);
    try has(gone.text, "Log: FAILED");
    // another log written in its place, chained and all
    try Io.Dir.cwd().deleteFile(t.io, f.log_path);
    var l2 = try log_mod.Log.open(t.allocator, t.io, f.log_path);
    for (0..6) |_| try l2.write(.tool, false, .{ .tool = "shell", .arg = "rm -rf build" });
    l2.close();
    const replaced = try f.check(text, null, true);
    try t.expect(!replaced.ok);
    try has(replaced.text, "Log: FAILED");
    // and no log at all
    try Io.Dir.cwd().deleteFile(t.io, f.log_path);
    try t.expect(!(try f.check(text, null, true)).ok);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.log_path, .data = log_text });
}

test "a_private_conversations_receipt_holds_what_the_log_holds_and_no_more" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.l.useKey(t.io, try std.fs.path.join(a, &.{ f.dir, "log-key" }));
    try f.l.setSecrets(&.{.{ .name = "bank", .value = "pw-4711-very-secret" }});
    const s = try f.call(true, "diary");
    const text = try f.receipt(s[2]);
    for ([_][]const u8{ "list the files", "ls -l", "a.txt" }) |plain| try t.expect(std.mem.indexOf(u8, text, plain) == null);
    const v = jv.parse(a, text).?;
    // sizes and keyed hashes, as the log has them
    try t.expectEqual(19, jv.int(jv.at(v, &.{ "asked", "bytes" })).?);
    try t.expectEqual(64, jv.str(jv.at(v, &.{ "asked", "hmac" })).?.len);
    try t.expectEqual(5, jv.int(jv.at(v, &.{ "arg", "bytes" })).?);
    try t.expectEqual(12, jv.int(jv.at(v, &.{ "result", "output", "bytes" })).?);
    // the labels the log keeps readable
    try t.expectEqualStrings("shell", jv.str(jv.get(v, "tool")).?);
    try t.expectEqualStrings("diary", jv.str(jv.at(v, &.{ "run", "conversation" })).?);
    try t.expectEqualStrings("rule on line 3", jv.str(jv.get(v, "why")).?);
    try t.expect((try f.check(text, null, true)).ok);
    // nothing in the receipt that is not in the log: every line is the log's
    const log_text = try Io.Dir.cwd().readFileAlloc(t.io, f.log_path, a, .unlimited);
    for (jv.get(v, "lines").?.array.items) |x| try has(log_text, jv.str(jv.get(x, "line")).?);
    // a secret masked in the log stays masked
    const rid = try f.l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = "main" }, .{ .text = "log in with pw-4711-very-secret" });
    const tag: log_mod.Tag = .{ .rid = rid, .run = "chat", .conversation = "main" };
    _ = try f.l.writeRun(.gate, false, tag, .{ .tool = "shell", .decision = "allow", .why = "rule on line 3", .arg = "login --password pw-4711-very-secret" });
    const r = try f.l.writeRun(.tool, false, tag, .{ .tool = "shell", .arg = "login --password pw-4711-very-secret", .is_error = false, .output = "welcome, pw-4711-very-secret" });
    const masked = try f.receipt(r);
    try t.expect(std.mem.indexOf(u8, masked, "pw-4711") == null);
    try has(masked, "\"arg\":\"login --password [secret:bank]\"");
    try has(masked, "\"asked\":\"log in with [secret:bank]\"");
    // the key file holds the private part; the receipt and the log never do
    const seed = std.mem.trim(u8, try Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(a, &.{ f.dir, key_file }), a, .unlimited), "\n");
    try t.expectEqual(64, seed.len);
    try t.expect(std.mem.indexOf(u8, masked, seed) == null);
}

test "the_key_is_made_once_for_the_owner_only_and_read_back" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try t.expectEqual(null, try keyPair(a, t.io, dir, false));
    const made = (try keyPair(a, t.io, dir, true)).?;
    const again = (try keyPair(a, t.io, dir, true)).?;
    const read = (try keyPair(a, t.io, dir, false)).?;
    try t.expectEqualSlices(u8, &keyHex(made), &keyHex(again));
    try t.expectEqualSlices(u8, &keyHex(made), &keyHex(read));
    const path = try std.fs.path.join(a, &.{ dir, key_file });
    if (@import("builtin").os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(t.io, path, .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    // the file is the seed; the public key is not it
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    try t.expectEqual(65, text.len);
    try t.expect(!std.mem.eql(u8, text[0..64], &keyHex(made)));
    // a file that is no key is an error, and is left as it is
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = "not a key\n" });
    try t.expectError(error.BadReceiptKey, keyPair(a, t.io, dir, true));
    try t.expectEqualStrings("not a key\n", try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited));
}

test "no_receipt_from_a_broken_log_or_none" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const s = try f.call(false, "main");
    const log_text = try Io.Dir.cwd().readFileAlloc(t.io, f.log_path, a, .unlimited);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.log_path, .data = try std.mem.replaceOwned(u8, a, log_text, "list the files here", "list the files then") });
    try has(try f.problem(s[2]), "The log's chain is broken at line 2");
    // nothing was signed, and no key was made for it
    try t.expectEqual(null, try keyPair(a, t.io, f.dir, false));
    // a last line still being written is left out
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.log_path, .data = try std.mem.concat(a, u8, &.{ log_text, "{\"seq\":5,\"time\":\"2026" }) });
    try has(try f.receipt(s[2]), "\"head\":{\"seq\":4,");
    try Io.Dir.cwd().deleteFile(t.io, f.log_path);
    try has(try f.problem(s[2]), "There is no log at ");
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.log_path, .data = log_text });
}

test "the_basis_is_read_from_the_gates_words" {
    try t.expectEqualStrings("rule", basisOf("rule on line 12"));
    try t.expectEqualStrings("grant", basisOf("a grant covers it (/grants)"));
    try t.expectEqualStrings("owner", basisOf("allowed once by the owner (item 41)"));
    try t.expectEqualStrings("owner", basisOf("allowed for 24 hours by the owner"));
    try t.expectEqualStrings("owner", basisOf("denied by the owner: use staging (item 41)"));
    try t.expectEqualStrings("default", basisOf("default for this tool"));
    try t.expectEqualStrings("other", basisOf("outside text: asked by default"));
}
