//! xmcp's own list of drafted replies: one file of lines beside the x file,
//! only ever added to. A draft is text for a person to read, change and
//! post themselves: xmcp has no way to post. Each draft has a link that
//! opens X's own compose box with the reply filled in (the "intent" link),
//! so posting it is one click and the person's own.
//!
//!   {"at":1795900000,"event":"drafted","id":"d7a1c3","in_reply_to":"1863...","to":"someone","text":"..."}
//!   {"at":1795900100,"event":"dropped","id":"d7a1c3"}
//!   {"at":1795900200,"event":"posted","id":"d7a1c3"}
//!
//! "posted" is the person's word that they posted it; xmcp can't see it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");

pub const State = enum { open, dropped, posted };

pub const Draft = struct {
    id: []const u8,
    at: i64,
    in_reply_to: []const u8 = "",
    to: []const u8 = "",
    text: []const u8,
    state: State = .open,
};

/// The most a draft may be (X's limit for most accounts is 280 characters;
/// longer drafts are kept, and said to be long).
pub const max_bytes = 4000;
pub const x_limit_chars = 280;

pub const Book = struct {
    drafts: std.ArrayList(Draft) = .empty,
    raw: []const u8 = "",

    pub fn find(b: *Book, id: []const u8) ?*Draft {
        for (b.drafts.items) |*d| if (std.mem.eql(u8, d.id, id)) return d;
        return null;
    }
};

pub const Kept = struct { book: ?Book = null, problem: ?[]const u8 = null };

/// The list read back; an empty one when the file isn't there yet. A line
/// xmcp didn't write stops it, and the problem says which.
pub fn open(a: Allocator, io: Io, path: []const u8) !Kept {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch |e| switch (e) {
        error.FileNotFound => return .{ .book = .{} },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = try std.fmt.allocPrint(a, "xmcp's drafts {s} couldn't be read ({s})", .{ path, @errorName(e) }) },
    };
    var b: Book = .{ .raw = body };
    var it = std.mem.splitScalar(u8, body, '\n');
    var n: usize = 0;
    while (it.next()) |raw_line| {
        n += 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const v = jv.parse(a, line) orelse return .{ .problem = try std.fmt.allocPrint(a, "xmcp's drafts {s} line {d} isn't a line xmcp wrote: the file was left as it is", .{ path, n }) };
        const event = jv.str(jv.get(v, "event")) orelse "";
        const id = jv.str(jv.get(v, "id")) orelse "";
        if (std.mem.eql(u8, event, "drafted")) {
            try b.drafts.append(a, .{
                .id = id,
                .at = jv.int(jv.get(v, "at")) orelse 0,
                .in_reply_to = jv.str(jv.get(v, "in_reply_to")) orelse "",
                .to = jv.str(jv.get(v, "to")) orelse "",
                .text = jv.str(jv.get(v, "text")) orelse "",
            });
        } else if (std.mem.eql(u8, event, "dropped") or std.mem.eql(u8, event, "posted")) {
            const d = b.find(id) orelse return .{ .problem = try std.fmt.allocPrint(a, "xmcp's drafts {s} line {d} names a draft it doesn't have", .{ path, n }) };
            d.state = if (event[0] == 'd') .dropped else .posted;
        } else return .{ .problem = try std.fmt.allocPrint(a, "xmcp's drafts {s} line {d} isn't a line xmcp wrote: the file was left as it is", .{ path, n }) };
    }
    return .{ .book = b };
}

/// Adds `line` (which ends with a newline) to the file: the whole file is
/// written again beside it and renamed over, as it is small.
pub fn save(a: Allocator, io: Io, path: []const u8, b: *Book, line: []const u8) !?[]const u8 {
    const sep: []const u8 = if (b.raw.len > 0 and b.raw[b.raw.len - 1] != '\n') "\n" else "";
    const all = try std.mem.concat(a, u8, &.{ b.raw, sep, line });
    @import("state.zig").replace(io, path, all) catch |e|
        return try std.fmt.allocPrint(a, "xmcp's drafts {s} couldn't be written ({s})", .{ path, @errorName(e) });
    b.raw = all;
    return null;
}

/// Control characters other than line breaks become spaces; at most `max_bytes`.
pub fn clean(a: Allocator, v: []const u8) ![]const u8 {
    const cut = if (v.len > max_bytes) v[0..max_bytes] else v;
    const out = try a.dupe(u8, std.mem.trim(u8, cut, " \t\r\n"));
    for (out) |*ch| if ((ch.* < 0x20 and ch.* != '\n') or ch.* == 0x7f) {
        ch.* = ' ';
    };
    return out;
}

/// A draft's id: six hex characters from its time, text and the post it answers.
pub fn newId(at: i64, in_reply_to: []const u8, text: []const u8, b: *Book) [6]u8 {
    var salt: u32 = 0;
    while (true) : (salt += 1) {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [32]u8 = undefined;
        h.update(std.fmt.bufPrint(&buf, "{d}:{d}", .{ at, salt }) catch unreachable);
        h.update(in_reply_to);
        h.update(text);
        var out: [32]u8 = undefined;
        h.final(&out);
        const id = std.fmt.bytesToHex(out[0..3].*, .lower);
        if (b.find(&id) == null) return id;
    }
}

/// The line that adds a draft.
pub fn draftedLine(a: Allocator, d: Draft) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"at\":{d},\"event\":\"drafted\",\"id\":\"{s}\",\"in_reply_to\":{f},\"to\":{f},\"text\":{f}}}\n", .{
        d.at, d.id, std.json.fmt(d.in_reply_to, .{}), std.json.fmt(d.to, .{}), std.json.fmt(d.text, .{}),
    });
}

pub fn stateLine(a: Allocator, id: []const u8, state: State, at: i64) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"at\":{d},\"event\":\"{s}\",\"id\":\"{s}\"}}\n", .{ at, @tagName(state), id });
}

/// X's compose box with the reply filled in: opened by the person, posted
/// by the person. https://x.com/intent/tweet?in_reply_to=ID&text=...
pub fn intentUrl(a: Allocator, d: Draft) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "https://x.com/intent/tweet?");
    if (d.in_reply_to.len > 0) try o.print(a, "in_reply_to={s}&", .{d.in_reply_to});
    try o.appendSlice(a, "text=");
    for (d.text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try o.append(a, c);
        } else try o.print(a, "%{X:0>2}", .{c});
    }
    return o.items;
}

/// Characters, as code points (X counts some, as links and emoji, its own way).
pub fn chars(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

const t = std.testing;

test "drafts_kept_dropped_and_marked_posted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(a, &.{ try dir.dir.realPathFileAlloc(t.io, ".", a), "x.drafts.jsonl" });

    var kept = try open(a, t.io, path);
    const b = &kept.book.?;
    try t.expectEqual(@as(usize, 0), b.drafts.items.len);
    const text = try clean(a, "  Thanks, we'll look at it today & reply here.\x07\n");
    try t.expectEqualStrings("Thanks, we'll look at it today & reply here. ", text);
    const id = newId(100, "1863", text, b);
    const d: Draft = .{ .id = &id, .at = 100, .in_reply_to = "1863", .to = "someone", .text = text };
    try t.expect((try save(a, t.io, path, b, try draftedLine(a, d))) == null);
    try t.expect((try save(a, t.io, path, b, try stateLine(a, &id, .posted, 200))) == null);

    var again = try open(a, t.io, path);
    const got = again.book.?.find(&id).?;
    try t.expectEqual(State.posted, got.state);
    try t.expectEqualStrings("someone", got.to);
    const url = try intentUrl(a, got.*);
    try t.expect(std.mem.startsWith(u8, url, "https://x.com/intent/tweet?in_reply_to=1863&text=Thanks%2C%20we%27ll"));
    try t.expect(std.mem.indexOf(u8, url, "%26") != null);

    try dir.dir.writeFile(t.io, .{ .sub_path = "x.drafts.jsonl", .data = "not json\n" });
    const broken = try open(a, t.io, path);
    try t.expect(broken.book == null and std.mem.indexOf(u8, broken.problem.?, "line 1") != null);
    try t.expectEqual(@as(usize, 3), chars("aé€"));
}
