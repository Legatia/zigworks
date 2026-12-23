//! What outlives a restart: who joined, the texts, calls for help, and the
//! certificate, in one folder. `kept.jsonl` takes a line for each of them;
//! at the start, and once it has grown, it is written anew with only what
//! the node still holds. Who is here and the steps of calls are not kept.
//!
//! Who writes takes `hold` before the node is changed and `release` after
//! the line is written: a file written anew in between would have it twice.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");
const tls = @import("tls.zig");

/// Longer than any line is; a longer one is left out.
const max_line = 32 * 1024;
/// The file is written anew at twice the size it last had then, and at
/// this size or more.
const least_anew = 1 << 20;
/// The numbers left out at each start. What was written last is gone after a
/// power cut, and with it who joined last; a phone may still have a text for
/// that person, and nobody else may get their number.
const left_out = 10_000;

const Line = struct {
    /// The node: its own number in hex, and the next person's number.
    n: ?struct { id: []const u8, next: u32 } = null,
    /// A person: id, name, SHA-256 of the phone's secret in hex.
    p: ?struct { id: u32, name: []const u8, h: []const u8 } = null,
    /// Someone forgotten to make room.
    g: ?u32 = null,
    /// When all were asked whether they are OK: what was tapped before
    /// doesn't answer that, after a restart either.
    a: ?i64 = null,
    /// A call for help, or its end.
    s: ?struct { id: u32, help: bool, at: i64 } = null,
    m: ?struct { from: u32, to: u32, at: i64, n: u64 = 0, text: []const u8 } = null,
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    file: Io.File,
    node: *node_mod.Node,
    mutex: Io.Mutex = .init,
    end: u64 = 0,
    anew_at: u64 = 0,

    /// Opens (or makes) the folder and fills `n` with what it holds.
    pub fn open(gpa: Allocator, io: Io, path: []const u8, n: *node_mod.Node) !Store {
        const cwd = Io.Dir.cwd();
        // (it may be a link to a folder, as systemd's StateDirectory is)
        // ("iterate": or Linux gives one that can't be synced)
        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |e| made: {
            if (e != error.FileNotFound) return e;
            try cwd.createDirPath(io, path);
            break :made try cwd.openDir(io, path, .{ .iterate = true });
        };
        errdefer dir.close(io);
        if (dir.openFile(io, "kept.jsonl", .{})) |file| {
            defer file.close(io);
            try read(gpa, io, file, n);
            n.givenOut(n.next_id +| left_out - 1);
        } else |e| if (e != error.FileNotFound) return e;
        var s: Store = .{ .gpa = gpa, .io = io, .dir = dir, .file = undefined, .node = n };
        try s.write();
        s.file = try dir.openFile(io, "kept.jsonl", .{ .mode = .write_only });
        n.started();
        return s;
    }

    fn read(gpa: Allocator, io: Io, file: Io.File, n: *node_mod.Node) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const buf = try gpa.alloc(u8, max_line);
        defer gpa.free(buf);
        var r = file.reader(io, buf);
        while (true) {
            const l = r.interface.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => {
                    _ = r.interface.discardDelimiterInclusive('\n') catch return;
                    continue;
                },
                error.ReadFailed => return r.err orelse e,
            } orelse return;
            _ = arena.reset(.retain_capacity);
            // a line cut by a power cut is left out
            const v = std.json.parseFromSliceLeaky(Line, arena.allocator(), l, .{ .ignore_unknown_fields = true }) catch continue;
            if (v.n) |x| {
                n.lasting = std.fmt.parseInt(u64, x.id, 16) catch n.lasting;
                n.givenOut(x.next -| 1);
            }
            if (v.p) |p| {
                n.givenOut(p.id);
                var h: [32]u8 = undefined;
                if (p.h.len != 64) continue;
                _ = std.fmt.hexToBytes(&h, p.h) catch continue;
                try n.restorePerson(p.id, p.name, h);
            }
            if (v.g) |id| n.restoreGone(id);
            if (v.a) |at| n.asked_ms = at;
            if (v.s) |x| n.restoreHelp(x.id, x.help, x.at);
            if (v.m) |m| try n.restoreMessage(m.from, m.to, m.at, m.text, m.n);
        }
    }

    /// A file written whole beside the old one and put in its place: a power
    /// cut leaves the one or the other, and once this is done the new one
    /// (where the system can write a folder out, as Linux can).
    fn replace(s: *Store, name: []const u8, beside: []const u8, bytes: []const u8) !void {
        {
            const file = try s.dir.createFile(s.io, beside, .{ .permissions = private });
            defer file.close(s.io);
            try file.writePositionalAll(s.io, bytes, 0);
            try file.sync(s.io);
        }
        try s.dir.rename(beside, s.dir, name, s.io);
        if (@import("builtin").os.tag == .windows) return;
        const folder: Io.File = .{ .handle = s.dir.handle, .flags = .{ .nonblocking = false } };
        // (no error: the new file is in its place, and has to be the one used)
        folder.sync(s.io) catch {};
    }

    /// What the node holds, as a new file.
    fn write(s: *Store) !void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        {
            const n = s.node;
            n.mutex.lockUncancelable(s.io);
            defer n.mutex.unlock(s.io);
            try out.print(a, "{{\"n\":{{\"id\":\"{x:0>16}\",\"next\":{d}}}}}\n", .{ n.lasting, n.next_id });
            if (n.asked_ms != 0) try askedLine(&out, a, n.asked_ms);
            for (n.people.items) |p| {
                try personLine(&out, a, p.id, p.name, p.token);
                if (p.state == .help) try helpLine(&out, a, p.id, true, p.state_ms);
            }
            for (n.messages.items) |m| try messageLine(&out, a, m);
        }
        try s.replace("kept.jsonl", "kept.new", out.items);
        s.end = out.items.len;
        s.anew_at = @max(least_anew, 2 * s.end);
    }

    pub fn close(s: *Store) void {
        s.file.close(s.io);
        s.dir.close(s.io);
    }

    pub fn hold(s: *Store) void {
        s.mutex.lockUncancelable(s.io);
    }

    pub fn release(s: *Store) void {
        s.mutex.unlock(s.io);
    }

    fn add(s: *Store, line: []const u8) !void {
        try s.file.writePositionalAll(s.io, line, s.end);
        s.end += line.len;
        return s.grown();
    }

    /// Writes the file anew when it has grown enough for that.
    fn grown(s: *Store) !void {
        if (s.end < s.anew_at) return;
        // (tried again only when it has grown as much once more)
        s.anew_at = s.end + least_anew;
        const old = s.file;
        s.write() catch return;
        s.file = s.dir.openFile(s.io, "kept.jsonl", .{ .mode = .write_only }) catch |e| {
            // the old file has no name any more: all again with the next line
            s.anew_at = 0;
            return e;
        };
        old.close(s.io);
    }

    pub fn person(s: *Store, a: Allocator, j: *const node_mod.Joined, token: []const u8) !void {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(token, &h, .{});
        var out: std.ArrayList(u8) = .empty;
        if (j.forgot != 0) try out.print(a, "{{\"g\":{d}}}\n", .{j.forgot});
        try personLine(&out, a, j.id, j.name(), h);
        try s.add(out.items);
    }

    /// Somebody's new secret. When this returns it is on the disk, or it is
    /// an error and the file is as it was: after a restart, the old one that
    /// may have been overheard would be good again.
    pub fn renewed(s: *Store, a: Allocator, j: *const node_mod.Joined, token: []const u8) !void {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(token, &h, .{});
        var out: std.ArrayList(u8) = .empty;
        try personLine(&out, a, j.id, j.name(), h);
        {
            errdefer s.file.setLength(s.io, s.end) catch {};
            try s.file.writePositionalAll(s.io, out.items, s.end);
            try s.file.sync(s.io);
        }
        s.end += out.items.len;
        s.grown() catch {};
    }

    pub fn help(s: *Store, a: Allocator, id: u32, needed: bool, at_ms: i64) !void {
        var out: std.ArrayList(u8) = .empty;
        try helpLine(&out, a, id, needed, at_ms);
        try s.add(out.items);
    }

    pub fn asked(s: *Store, a: Allocator, at_ms: i64) !void {
        var out: std.ArrayList(u8) = .empty;
        try askedLine(&out, a, at_ms);
        try s.add(out.items);
    }

    pub fn message(s: *Store, a: Allocator, m: node_mod.Message) !void {
        var out: std.ArrayList(u8) = .empty;
        try messageLine(&out, a, m);
        try s.add(out.items);
    }

    /// The certificate this node has had since its first start.
    pub fn identity(s: *Store) !tls.Identity {
        var buf: [32 + 512]u8 = undefined;
        if (s.dir.readFile(s.io, "identity", &buf)) |bytes| {
            if (tls.Identity.load(bytes)) |id| return id else |_| {}
        } else |e| if (e != error.FileNotFound) return e;
        const id = try tls.Identity.generate(s.io);
        try s.replace("identity", "identity.new", id.save(&buf));
        return id;
    }
};

/// For its owner only, where the system has such a thing.
const private: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;

fn personLine(out: *std.ArrayList(u8), a: Allocator, id: u32, name: []const u8, token: [32]u8) !void {
    try out.print(a, "{{\"p\":{{\"id\":{d},\"name\":", .{id});
    try node_mod.jsonString(out, a, name);
    try out.print(a, ",\"h\":\"{x}\"}}}}\n", .{&token});
}

fn helpLine(out: *std.ArrayList(u8), a: Allocator, id: u32, needed: bool, at_ms: i64) !void {
    try out.print(a, "{{\"s\":{{\"id\":{d},\"help\":{},\"at\":{d}}}}}\n", .{ id, needed, at_ms });
}

fn askedLine(out: *std.ArrayList(u8), a: Allocator, at_ms: i64) !void {
    try out.print(a, "{{\"a\":{d}}}\n", .{at_ms});
}

fn messageLine(out: *std.ArrayList(u8), a: Allocator, m: node_mod.Message) !void {
    try out.print(a, "{{\"m\":{{\"from\":{d},\"to\":{d},\"at\":{d},\"n\":{d},\"text\":", .{ m.from, m.to, m.at_ms, m.nonce });
    try node_mod.jsonString(out, a, m.text);
    try out.appendSlice(a, "}}\n");
}

// ---- tests ----

const t = std.testing;

const Fix = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    n: node_mod.Node,
    s: Store,

    fn init(f: *Fix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        f.path = try std.fs.path.join(a, &.{ try f.tmp.dir.realPathFileAlloc(t.io, ".", a), "state" });
        try f.start();
    }
    fn start(f: *Fix) !void {
        f.n = .init(t.allocator, t.io);
        f.s = try .open(t.allocator, t.io, f.path, &f.n);
    }
    fn stop(f: *Fix) void {
        f.s.close();
        f.n.deinit();
    }
    fn deinit(f: *Fix) void {
        f.stop();
        f.arena.deinit();
        f.tmp.cleanup();
    }
    fn join(f: *Fix, name: []const u8, secret: []const u8, from: u8, now: i64) !u32 {
        const j = try f.n.join(name, secret, @splat(from), now);
        try f.s.person(f.arena.allocator(), &j, secret);
        return j.id;
    }
    fn say(f: *Fix, from: u32, to: u32, text: []const u8, now: i64) !void {
        try f.s.message(f.arena.allocator(), try f.n.say(from, to, text, 0, now));
    }
};

test "people and texts are there after a restart, and a half line is left out" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const z = try f.join("Żaneta \"Z\"", "secret", 1, 5);
    try f.say(z, 0, "line\none", 6);
    // (the secret changed, and the later one is what counts)
    const renewed = try f.n.renew("secret", "newer", 6);
    try f.s.renewed(a, &renewed, "newer");
    _ = try f.n.setState(z, .help, 7, 0, null);
    try f.s.help(a, z, true, 7);
    const cert = try a.dupe(u8, (try f.s.identity()).cert());
    const lasting = f.n.lasting;
    try f.s.add("{\"m\":{\"from\":1,\"to\":0,\"at\":7,\"te");
    f.stop();
    try f.start();
    try t.expectEqual(1, f.n.people.items.len);
    try t.expectEqualStrings("Żaneta \"Z\"", f.n.people.items[0].name);
    try t.expectEqual(1, f.n.who("newer", @splat(1), 10, null).?);
    try t.expect(f.n.who("secret", @splat(1), 10, null) == null);
    try t.expectEqual(.help, f.n.people.items[0].state);
    try t.expectEqual(1, f.n.messages.items.len);
    try t.expectEqualStrings("line\none", f.n.messages.items[0].text);
    try t.expectEqual(lasting, f.n.lasting);
    try t.expectEqual(2 + left_out, try f.join("Ola", "other", 1, 11));
    try t.expectEqualSlices(u8, cert, (try f.s.identity()).cert());
    try f.s.help(a, z, false, 12);
    // reached by a link, it is the same folder
    if (@import("builtin").os.tag != .windows) {
        try f.tmp.dir.symLink(t.io, "state", "link", .{ .is_directory = true });
        var again: node_mod.Node = .init(t.allocator, t.io);
        defer again.deinit();
        var linked = try Store.open(t.allocator, t.io, try std.fs.path.join(a, &.{ f.path, "..", "link" }), &again);
        defer linked.close();
        try t.expectEqual(1, again.messages.items.len);
        try t.expectEqual(.none, again.people.items[0].state);
        const st = try f.s.dir.statFile(t.io, "kept.jsonl", .{});
        try t.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
    const text = try f.s.dir.readFileAlloc(t.io, "kept.jsonl", a, .limited(4096));
    try t.expect(std.mem.indexOf(u8, text, "secret") == null and std.mem.indexOf(u8, text, "newer") == null and std.mem.indexOf(u8, text, "\"te\n") == null);
}

test "after a restart only an I'm OK tapped since then answers an older question, and nobody is asked again" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const z = try f.join("Zoe", "secret", 1, 5);
    const hour = 3_600_000;
    // (asked by a clock that was right, or behind, or ahead of the one now)
    for ([_]i64{ 0, -2 * hour, 2 * hour }) |ahead| {
        const asked = Io.Clock.real.now(t.io).toMilliseconds() + ahead;
        try t.expect(try f.n.askAll(z, asked));
        try f.s.asked(a, asked);
        // (twice, for the file is written anew at each start)
        for (0..2) |_| {
            f.stop();
            try f.start();
            const start = f.n.time();
            try t.expect(start > asked);
            try t.expect(std.mem.indexOf(u8, (try f.n.news(a, z, 0, start)).?, "\"asked\":{\"at\":0,\"by\":0}") != null);
            // before the question, or after it and before the start
            for ([_]i64{ 3 * hour, 1000 }) |ago| try t.expectError(error.Old, f.n.setState(z, .ok, start, ago, null));
            _ = try f.n.setState(z, .ok, start + 5, 0, null);
            try t.expectEqual(.ok, f.n.people.items[0].state);
        }
    }
    // a question right after the start is a new one
    try t.expect(try f.n.askAll(z, f.n.time()));
}

test "what comes in after a start is later than all that was kept" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const day = 86_400_000;
    var last = f.n.time();
    const z = try f.join("Zoe", "secret", 1, last);
    // (a Pi without a clock battery starts behind: here by a day, each time)
    for (0..2) |i| {
        last += day;
        if (i == 0) try f.say(z, 0, "hello", last) else {
            _ = try f.n.setState(z, .help, last, 0, null);
            try f.s.help(f.arena.allocator(), z, true, last);
        }
        f.stop();
        try f.start();
        try t.expect(f.n.time() > last and f.n.time() < last + day / 2);
    }
    // nobody was asked, so an answer from before counts
    _ = try f.n.setState(z, .ok, f.n.time(), 1000, 0);
    try t.expectEqual(.ok, f.n.people.items[0].state);
}

test "a text sent once more comes in once after a restart too" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const z = try f.join("Zoe", "secret", 1, 5);
    try f.s.message(a, try f.n.say(z, node_mod.everyone, "hello", 1 << 50, 10));
    for (0..2) |_| {
        f.stop();
        try f.start();
        try t.expectError(error.Again, f.n.say(z, node_mod.everyone, "hello", 1 << 50, 20));
    }
}

test "a number is given out once, whoever was forgotten and however often it starts" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const anna = try f.join("Anna", "anna", 200, 1);
    var last: u32 = 0;
    var secret: [16]u8 = undefined;
    // more than there is room for: the first ones are gone, and forgotten
    for (0..node_mod.max_people + 60) |i| {
        const now: i64 = @intCast(1 + i * (node_mod.here_ms + 1));
        f.n.sweep(now);
        _ = f.n.who("anna", @splat(200), now, null);
        last = try f.join("p", try std.fmt.bufPrint(&secret, "s{d}", .{i}), @intCast(i % 100), now);
    }
    const now: i64 = 1 << 40;
    try f.say(anna, last, "for the last one only", now);
    for (0..3) |i| {
        f.stop();
        try f.start();
        try t.expectEqual(node_mod.max_people, f.n.people.items.len);
        try t.expect(f.n.who("s0", @splat(1), now, null) == null);
        try t.expectEqual(last, f.n.who(secret[0..4], @splat(1), now, null).?);
        f.n.sweep(now + node_mod.here_ms + 1);
        const new = try f.join("new", try std.fmt.allocPrint(a, "new{d}", .{i}), 201, now);
        try t.expectEqual(last + (1 + i) * (1 + left_out), new);
        const got = (try f.n.news(a, new, 0, now)).?;
        try t.expect(std.mem.indexOf(u8, got, "for the last one") == null);
    }
}

test "after a power cut nobody gets the number of who had just joined" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const anna = try f.join("Anna", "anna", 1, 1);
    const before = f.s.end;
    const lost = try f.join("Marek", "marek", 2, 2);
    // what was written last never got to the disk
    try f.s.file.setLength(t.io, before);
    f.stop();
    try f.start();
    try t.expect(f.n.who("marek", @splat(2), 3, null) == null);
    try t.expect(try f.join("Ola", "ola", 3, 3) != lost);
    // Anna's phone still had a text for Marek
    _ = f.n.who("anna", @splat(1), 3, null);
    try t.expectError(error.NoOne, f.n.say(anna, lost, "Only for you", 1, 4));
    // and a certificate cut short, or of another key, is made anew
    const key = (try f.s.identity()).key.public_key.toUncompressedSec1();
    const bytes = try f.s.dir.readFileAlloc(t.io, "identity", a, .limited(4096));
    const other = try a.dupe(u8, bytes);
    other[5] ^= 1;
    for ([_][]const u8{ bytes[0 .. bytes.len - 1], bytes[0 .. 32 + 64], bytes[0..20], "", other }) |bad| {
        try f.s.dir.writeFile(t.io, .{ .sub_path = "identity", .data = bad });
        const id = try f.s.identity();
        const new = id.key.public_key.toUncompressedSec1();
        try t.expect(!std.mem.eql(u8, &key, &new) and std.mem.indexOf(u8, id.cert(), &new) != null);
        try t.expectEqualSlices(u8, id.cert(), (try f.s.identity()).cert());
    }
}

test "the file is written anew when it has grown, and a long line is passed over" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const text = try a.alloc(u8, node_mod.max_text);
    @memset(text, '"');
    const z = try f.join("Z", "z", 1, 1);
    // four times what is held
    var now: i64 = 1;
    var most: u64 = 0;
    for (0..4 * node_mod.max_messages) |_| {
        now += 1000;
        try f.say(z, 0, text, now);
        most = @max(most, f.s.end);
    }
    try t.expect(most < 10 << 20);
    const long = try a.alloc(u8, 3 * max_line);
    @memset(long, 'x');
    long[long.len - 1] = '\n';
    try f.s.add(long);
    try f.say(z, 0, "the last", now + 1000);
    f.stop();
    try f.start();
    const held = f.n.messages.items;
    try t.expectEqual(node_mod.max_messages, held.len);
    try t.expectEqualStrings("the last", held[held.len - 1].text);
    try t.expectEqual(now, held[held.len - 2].at_ms);
}
