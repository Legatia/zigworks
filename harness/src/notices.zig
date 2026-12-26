//! One-time notices owed to the owner: what an upgrade moved or could not
//! move (briefs and tasks, medication reminders, the evening message,
//! people's notes, memory pins, `[route]`, learned rules), and lines the
//! log lost while harness was stopped. Each is kept in
//! `state/notices` until it has been delivered to main, so a stop before
//! the chat is attached, or a send that fails, loses none; and each text is
//! said once: `state/notices-told` keeps a digest of every one delivered.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Notice = struct {
    /// Who it is from, as a run's `by` ("harness:upgrade", "harness:log").
    by: []const u8,
    /// What it is about, for the log ("triggers", "meds").
    label: []const u8,
    text: []const u8,
    /// Its text is kept out of the log (it may name a medicine).
    private: bool = false,
};

pub const Pending = struct {
    io: Io,
    /// state/notices: one JSON object a line.
    path: []const u8,
    /// state/notices-told: the SHA-256 of each text delivered, a line each.
    told_path: []const u8,
    /// state/upgrades/notices.txt: every notice as it was added, kept after
    /// it was delivered (a block each: its time and label, then its text);
    /// "": none kept.
    record_path: []const u8 = "",
    mutex: Io.Mutex = .init,

    /// Keeps `n` until it is delivered, and in the record for good. False
    /// when the same text is waiting already or was delivered before.
    pub fn add(p: *Pending, a: Allocator, n: Notice) !bool {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (try p.toldLocked(a, n.text)) return false;
        const now = try p.listLocked(a);
        for (now) |x| if (std.mem.eql(u8, x.text, n.text)) return false;
        var out: std.ArrayList(u8) = .empty;
        for (now) |x| try line(&out, a, x);
        try line(&out, a, n);
        if (std.fs.path.dirname(p.path)) |d| try Io.Dir.cwd().createDirPath(p.io, d);
        try util.writeReplace(p.io, p.path, out.items);
        // a copy: one not written still waits above and is said
        p.recordLocked(a, n) catch {};
        return true;
    }

    /// `n` added to the record.
    fn recordLocked(p: *Pending, a: Allocator, n: Notice) !void {
        if (p.record_path.len == 0) return;
        const before = Io.Dir.cwd().readFileAlloc(p.io, p.record_path, a, .limited(4 << 20)) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        var tb: [20]u8 = undefined;
        const text = try std.fmt.allocPrint(a, "{s}{s} {s}\n{s}\n\n", .{ before, util.isoTime(&tb, util.nowSeconds(p.io)), n.label, n.text });
        if (std.fs.path.dirname(p.record_path)) |d| try Io.Dir.cwd().createDirPath(p.io, d);
        try util.writeReplaceOwnerOnly(p.io, p.record_path, text);
    }

    /// The notices waiting, oldest first.
    pub fn list(p: *Pending, a: Allocator) ![]Notice {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        return p.listLocked(a);
    }

    /// `text` was delivered: no longer waiting, and never added again.
    pub fn done(p: *Pending, a: Allocator, text: []const u8) !void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        var told: std.ArrayList(u8) = .empty;
        const before = Io.Dir.cwd().readFileAlloc(p.io, p.told_path, a, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        try told.appendSlice(a, before);
        if (told.items.len > 0 and told.items[told.items.len - 1] != '\n') try told.append(a, '\n');
        try told.appendSlice(a, &digest(text));
        try told.append(a, '\n');
        // told first: a stop between the two writes says it never twice
        try util.writeReplace(p.io, p.told_path, told.items);
        var out: std.ArrayList(u8) = .empty;
        for (try p.listLocked(a)) |x| if (!std.mem.eql(u8, x.text, text)) try line(&out, a, x);
        try util.writeReplace(p.io, p.path, out.items);
    }

    fn listLocked(p: *Pending, a: Allocator) ![]Notice {
        const text = Io.Dir.cwd().readFileAlloc(p.io, p.path, a, .limited(4 << 20)) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        var out: std.ArrayList(Notice) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            const v = jv.parse(a, l) orelse continue;
            const said = jv.str(jv.get(v, "text")) orelse continue;
            try out.append(a, .{
                .by = jv.str(jv.get(v, "by")) orelse "harness:upgrade",
                .label = jv.str(jv.get(v, "label")) orelse "",
                .text = said,
                .private = jv.boolean(jv.get(v, "private")) orelse false,
            });
        }
        return out.items;
    }

    fn toldLocked(p: *Pending, a: Allocator, text: []const u8) !bool {
        const told = Io.Dir.cwd().readFileAlloc(p.io, p.told_path, a, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return false,
            else => return e,
        };
        const d = digest(text);
        var it = std.mem.splitScalar(u8, told, '\n');
        while (it.next()) |l| if (std.mem.eql(u8, std.mem.trim(u8, l, " \r"), &d)) return true;
        return false;
    }
};

fn line(out: *std.ArrayList(u8), a: Allocator, n: Notice) !void {
    try out.appendSlice(a, "{\"by\":");
    try util.jsonString(out, a, n.by);
    try out.appendSlice(a, ",\"label\":");
    try util.jsonString(out, a, n.label);
    try out.print(a, ",\"private\":{s},\"text\":", .{if (n.private) "true" else "false"});
    try util.jsonString(out, a, n.text);
    try out.appendSlice(a, "}\n");
}

fn digest(text: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

const t = std.testing;

test "a_notice_waits_until_it_is_delivered_and_is_said_once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var p: Pending = .{ .io = t.io, .path = try std.fs.path.join(a, &.{ dir, "notices" }), .told_path = try std.fs.path.join(a, &.{ dir, "notices-told" }) };
    try t.expectEqual(0, (try p.list(a)).len);
    try t.expect(try p.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    try t.expect(try p.add(a, .{ .by = "harness:meds", .label = "meds", .text = "Line \"2\"\nof meds.", .private = true }));
    // the same text again: not twice
    try t.expect(!try p.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    // a new reader (a restart) finds both, in order
    var again: Pending = .{ .io = t.io, .path = p.path, .told_path = p.told_path };
    const both = try again.list(a);
    try t.expectEqual(2, both.len);
    try t.expectEqualStrings("briefs.ini is in triggers.ini now.", both[0].text);
    try t.expectEqualStrings("Line \"2\"\nof meds.", both[1].text);
    try t.expect(both[1].private);
    try t.expectEqualStrings("harness:meds", both[1].by);
    try again.done(a, both[0].text);
    const left = try again.list(a);
    try t.expectEqual(1, left.len);
    try t.expectEqualStrings("meds", left[0].label);
    // delivered once: never added again
    try t.expect(!try again.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    try t.expectEqual(1, (try again.list(a)).len);
}

test "what_an_upgrade_said_is_kept_in_state_upgrades_after_it_was_delivered" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const record = try std.fs.path.join(a, &.{ dir, "upgrades", "notices.txt" });
    var p: Pending = .{ .io = t.io, .path = try std.fs.path.join(a, &.{ dir, "notices" }), .told_path = try std.fs.path.join(a, &.{ dir, "notices-told" }), .record_path = record };
    try t.expect(try p.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    try t.expect(try p.add(a, .{ .by = "harness:meds", .label = "meds", .text = "Your 2 medication reminders\nare workflows now." }));
    // not twice
    try t.expect(!try p.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    for (try p.list(a)) |n| try p.done(a, n.text);
    try t.expectEqual(0, (try p.list(a)).len);
    // the delivered notices are gone from state/notices, kept here: a
    // block each, its time and label, then its text
    const kept = try Io.Dir.cwd().readFileAlloc(t.io, record, a, .unlimited);
    var blocks = std.mem.splitSequence(u8, kept, "\n\n");
    const first = blocks.next().?;
    try t.expect(std.mem.endsWith(u8, first, "Z triggers\nbriefs.ini is in triggers.ini now."));
    try t.expect(std.mem.startsWith(u8, first, "20"));
    const second = blocks.next().?;
    try t.expect(std.mem.endsWith(u8, second, "Z meds\nYour 2 medication reminders\nare workflows now."));
    try t.expectEqualStrings("", blocks.rest());
    // added again after it was told: nothing more kept
    try t.expect(!try p.add(a, .{ .by = "harness:upgrade", .label = "triggers", .text = "briefs.ini is in triggers.ini now." }));
    try t.expectEqualStrings(kept, try Io.Dir.cwd().readFileAlloc(t.io, record, a, .unlimited));
}
