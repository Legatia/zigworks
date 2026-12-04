//! gweyn.si's gate in the page: harness's own gate.zig, rules.zig, log.zig
//! and receipt.zig, unchanged, behind a few exported functions for the
//! page's JavaScript. agent/build.sh copies harness/src beside this file and
//! compiles both to wasm32-wasi; the page stubs every WASI import (the gate
//! makes no system call for an `mcp` decision).
//!
//! Each function takes one JSON text (pointer and length in this module's
//! memory, from `gw_alloc`) and leaves its answer in the output buffer
//! (`gw_out_ptr`, `gw_out_len`). It returns 0 when it worked and 1 when it
//! did not; the output then holds {"error": "..."}.
const std = @import("std");
const gate = @import("gate.zig");
const rules = @import("rules.zig");
const receipt = @import("receipt.zig");
const log = @import("log.zig");
const util = @import("util.zig");
const jv = @import("jv.zig");

const gpa = std.heap.wasm_allocator;

/// The rules file, as loaded, and what it parsed into.
var rules_arena: std.heap.ArenaAllocator = .init(std.heap.wasm_allocator);
var loaded: []const rules.Rule = &.{};
var grants: ?gate.Grants = null;
/// The last answer.
var out: []u8 = &.{};

export fn gw_alloc(n: usize) ?[*]u8 {
    const s = gpa.alloc(u8, n) catch return null;
    return s.ptr;
}

export fn gw_free(p: [*]u8, n: usize) void {
    gpa.free(p[0..n]);
}

export fn gw_out_ptr() [*]const u8 {
    return out.ptr;
}

export fn gw_out_len() usize {
    return out.len;
}

fn setOut(bytes: []const u8) void {
    if (out.len > 0) gpa.free(out);
    out = gpa.dupe(u8, bytes) catch &.{};
}

fn fail(a: std.mem.Allocator, why: []const u8) i32 {
    var o: std.ArrayList(u8) = .empty;
    o.appendSlice(a, "{\"error\":") catch return 1;
    util.jsonString(&o, a, why) catch return 1;
    o.append(a, '}') catch return 1;
    setOut(o.items);
    return 1;
}

/// The input text a function was given.
fn input(p: [*]const u8, n: usize) []const u8 {
    return p[0..n];
}

/// Loads the rules file (its text, not JSON). On a line that does not read,
/// the answer names it: {"error": "line N: ..."}.
export fn gw_rules(p: [*]const u8, n: usize) i32 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    _ = rules_arena.reset(.free_all);
    const ra = rules_arena.allocator();
    const text = ra.dupe(u8, input(p, n)) catch return fail(sa, "out of memory");
    loaded = rules.parse(ra, text) catch |e| {
        loaded = &.{};
        // the first line that does not read, with the lines before it
        var end: usize = 0;
        var line_no: usize = 0;
        while (end <= text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse text.len;
            line_no += 1;
            if (rules.parse(sa, text[0..nl])) |_| {} else |_| break;
            if (nl == text.len) break;
            end = nl + 1;
        }
        const why = rules.reason(e) orelse "a rule is `allow|ask|deny TOOL PATTERN`";
        return fail(sa, std.fmt.allocPrint(sa, "line {d}: {s}", .{ line_no, why }) catch "a line does not read");
    };
    if (grants == null) grants = gate.Grants.init(gpa);
    var o: std.ArrayList(u8) = .empty;
    o.print(sa, "{{\"rules\":{d}}}", .{loaded.len}) catch return fail(sa, "out of memory");
    setOut(o.items);
    return 0;
}

const DecideIn = struct {
    /// "site" for this page's actions, "partner" for a call to another site.
    server: []const u8 = "site",
    /// The action's name, or for a partner HOST/NETWORK.
    tool: []const u8,
    args: std.json.Value = .null,
    /// read, write or irreversible.
    effect: []const u8 = "write",
    /// The partner whose reply entered the conversation ("" none).
    outside: []const u8 = "",
    /// In another site's bridge frame: no one to ask.
    frame: bool = false,
    now: i64 = 0,
};

/// One decision: harness's gate on `mcp` with SERVER/TOOL {ARGS}, then this
/// site's two additions. Answers {"action", "why", "rule_action", "rule",
/// "outside", "arg"}: `rule_action` and `rule` are harness's own decision,
/// `action` and `why` the final one.
export fn gw_decide(p: [*]const u8, n: usize) i32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in = std.json.parseFromSliceLeaky(DecideIn, a, input(p, n), .{ .ignore_unknown_fields = false, .allocate = .alloc_always }) catch return fail(a, "the decision's input does not read");
    if (grants == null) grants = gate.Grants.init(gpa);
    var args_text: std.ArrayList(u8) = .empty;
    jv.writeCanonical(&args_text, a, in.args) catch return fail(a, "out of memory");
    const arg = std.fmt.allocPrint(a, "{s}/{s} {s}", .{ in.server, in.tool, args_text.items }) catch return fail(a, "out of memory");
    const read = std.mem.eql(u8, in.effect, "read");
    const g: gate.Gate = .{ .io = undefined, .rules = loaded, .grants = &grants.?, .workspace = "/" };
    const d = g.decide(a, .mcp, arg, in.now, .{ .mcp_read = read, .outside = in.outside.len > 0 });
    var action = d.action;
    var why: []const u8 = d.why;
    var by_outside = false;
    // Outside text: once a partner's reply is in the conversation, every
    // write and irreversible action of this page is asked, whatever the
    // rules say. A deny stays a deny; reads stay as the rules say.
    if (in.outside.len > 0 and !read and std.mem.eql(u8, in.server, "site") and action != .deny) {
        action = .ask;
        by_outside = true;
        why = std.fmt.allocPrint(a, "a reply from {s} entered this conversation (the rules: {s}, {s})", .{ in.outside, @tagName(d.action), d.why }) catch return fail(a, "out of memory");
    }
    // In another site's bridge frame there is no one to ask.
    if (in.frame and action == .ask) {
        action = .deny;
        why = std.fmt.allocPrint(a, "no one to ask in another site's frame ({s})", .{why}) catch return fail(a, "out of memory");
    }
    var o: std.ArrayList(u8) = .empty;
    o.print(a, "{{\"action\":\"{s}\",\"why\":", .{@tagName(action)}) catch return fail(a, "out of memory");
    util.jsonString(&o, a, why) catch return fail(a, "out of memory");
    o.print(a, ",\"rule_action\":\"{s}\",\"rule\":", .{@tagName(d.action)}) catch return fail(a, "out of memory");
    util.jsonString(&o, a, d.why) catch return fail(a, "out of memory");
    o.print(a, ",\"outside\":{s},\"arg\":", .{if (by_outside) "true" else "false"}) catch return fail(a, "out of memory");
    util.jsonString(&o, a, arg) catch return fail(a, "out of memory");
    o.append(a, '}') catch return fail(a, "out of memory");
    setOut(o.items);
    return 0;
}

const LineIn = struct {
    seq: u64,
    now: i64,
    kind: []const u8,
    /// The run's id (its first line's seq); 0 for that first line itself.
    rid: u64 = 0,
    run: []const u8 = "chat",
    by: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    /// [name, value] pairs, in order: strings, integers, booleans or null.
    fields: []const [2]std.json.Value = &.{},
    outside: []const []const u8 = &.{},
    prev: []const u8,
};

/// A field's value as log.zig writes it: a string cut at `max_field` with
/// "…", a number, a boolean or null.
fn putValue(o: *std.ArrayList(u8), a: std.mem.Allocator, v: std.json.Value) !void {
    switch (v) {
        .null => try o.appendSlice(a, "null"),
        .bool => |b| try o.appendSlice(a, if (b) "true" else "false"),
        .integer => |x| try o.print(a, "{d}", .{x}),
        .string => |s| {
            if (s.len > log.max_field) {
                try util.jsonString(o, a, util.cut(s, log.max_field));
                o.items.len -= 1; // reopen the string to add the mark
                try o.appendSlice(a, "…\"");
            } else try util.jsonString(o, a, s);
        },
        else => return error.BadField,
    }
}

/// One action-log line in log.zig's form (`Log.writeLine`): seq, time,
/// kind, the run's tag, the fields, the outside text, prev. Answers
/// {"line": ..., "hash": ...}, the line without its line end.
export fn gw_line(p: [*]const u8, n: usize) i32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in = std.json.parseFromSliceLeaky(LineIn, a, input(p, n), .{ .allocate = .alloc_always }) catch return fail(a, "the line's input does not read");
    if (std.meta.stringToEnum(log.Kind, in.kind) == null) return fail(a, "no such kind of log line");
    if (in.prev.len != 64) return fail(a, "prev is 64 hex characters");
    var line: std.ArrayList(u8) = .empty;
    build: {
        var tb: [20]u8 = undefined;
        line.print(a, "{{\"seq\":{d},\"time\":\"{s}\",\"kind\":\"{s}\"", .{ in.seq, util.isoTime(&tb, in.now), in.kind }) catch break :build;
        line.print(a, ",\"rid\":{d}", .{if (in.rid == 0) in.seq else in.rid}) catch break :build;
        line.appendSlice(a, ",\"run\":") catch break :build;
        util.jsonString(&line, a, in.run) catch break :build;
        if (in.by) |b| {
            line.appendSlice(a, ",\"by\":") catch break :build;
            util.jsonString(&line, a, b) catch break :build;
        }
        if (in.agent) |ag| {
            line.appendSlice(a, ",\"agent\":") catch break :build;
            util.jsonString(&line, a, ag) catch break :build;
        }
        for (in.fields) |f| {
            const name = switch (f[0]) {
                .string => |s| s,
                else => return fail(a, "a field's name is a string"),
            };
            line.appendSlice(a, ",") catch break :build;
            util.jsonString(&line, a, name) catch break :build;
            line.append(a, ':') catch break :build;
            putValue(&line, a, f[1]) catch return fail(a, "a field's value is a string, a whole number, true, false or null");
        }
        // a gate line's outside text: where it came from, never the text
        if (in.outside.len > 0) {
            line.appendSlice(a, ",\"outside\":[") catch break :build;
            for (in.outside, 0..) |s, i| {
                if (i > 0) line.append(a, ',') catch break :build;
                util.jsonString(&line, a, s) catch break :build;
            }
            line.append(a, ']') catch break :build;
        }
        line.print(a, ",\"prev\":\"{s}\"}}", .{in.prev}) catch break :build;
        const h = log.hashLine(line.items);
        var o: std.ArrayList(u8) = .empty;
        o.appendSlice(a, "{\"line\":") catch break :build;
        util.jsonString(&o, a, line.items) catch break :build;
        o.print(a, ",\"hash\":\"{s}\"}}", .{&h}) catch break :build;
        setOut(o.items);
        return 0;
    }
    return fail(a, "out of memory");
}

const ReceiptIn = struct {
    action: u64,
    now: i64,
    head_seq: u64,
    head_hash: []const u8,
    key: []const u8,
    entries: []const struct { role: []const u8, line: []const u8 },
    sig: []const u8 = "",
};

fn meta(a: std.mem.Allocator, in: ReceiptIn) !struct { m: receipt.Meta, e: []receipt.Entry } {
    var tb: [20]u8 = undefined;
    const entries = try a.alloc(receipt.Entry, in.entries.len);
    for (in.entries, entries) |x, *e| {
        const role = std.meta.stringToEnum(receipt.Role, x.role) orelse return error.BadRole;
        e.* = .{ .role = role, .line = x.line };
    }
    return .{ .m = .{
        .action = in.action,
        .issued = try a.dupe(u8, util.isoTime(&tb, in.now)),
        .head_seq = in.head_seq,
        .head_hash = in.head_hash,
        .key_hex = in.key,
    }, .e = entries };
}

/// The bytes a receipt's signature covers (receipt.signedBytes), for the
/// page to sign.
export fn gw_receipt_bytes(p: [*]const u8, n: usize) i32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in = std.json.parseFromSliceLeaky(ReceiptIn, a, input(p, n), .{ .allocate = .alloc_always }) catch return fail(a, "the receipt's input does not read");
    const mm = meta(a, in) catch return fail(a, "a line has no role harness knows");
    const bytes = receipt.signedBytes(a, mm.m, mm.e) catch return fail(a, "out of memory");
    setOut(bytes);
    return 0;
}

/// The receipt's JSON (receipt.render) with the page's signature.
export fn gw_receipt_render(p: [*]const u8, n: usize) i32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in = std.json.parseFromSliceLeaky(ReceiptIn, a, input(p, n), .{ .allocate = .alloc_always }) catch return fail(a, "the receipt's input does not read");
    if (in.sig.len != 128) return fail(a, "the signature is 128 hex characters");
    const mm = meta(a, in) catch return fail(a, "a line has no role harness knows");
    const text = receipt.render(a, mm.m, mm.e, in.sig) catch return fail(a, "a line is not a log line");
    setOut(text);
    return 0;
}
