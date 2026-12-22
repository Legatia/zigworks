//! What outlives a restart: who joined, the texts, and the certificate, in
//! one folder. `kept.jsonl` takes a line for each person and each text;
//! at the start it is read, and written again with only what is still held.
//! A call for help, who is here and the steps of calls are not kept.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const node_mod = @import("node.zig");
const tls = @import("tls.zig");

const max_file = 16 << 20;

const Line = struct {
    /// A person: id, name, SHA-256 of the phone's secret in hex.
    p: ?struct { id: u32, name: []const u8, h: []const u8 } = null,
    m: ?struct { from: u32, to: u32, at: i64, text: []const u8 } = null,
};

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    file: Io.File,
    mutex: Io.Mutex = .init,
    end: u64,

    /// Opens (or makes) the folder and fills `n` with what it holds.
    pub fn open(gpa: Allocator, io: Io, path: []const u8, n: *node_mod.Node) !Store {
        const cwd = Io.Dir.cwd();
        // (it may be a link to a folder, as systemd's StateDirectory is)
        var dir = cwd.openDir(io, path, .{}) catch |e| made: {
            if (e != error.FileNotFound) return e;
            try cwd.createDirPath(io, path);
            break :made try cwd.openDir(io, path, .{});
        };
        errdefer dir.close(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (dir.readFileAlloc(io, "kept.jsonl", a, .limited(max_file))) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |l| {
                // a line cut by a power cut is left out
                const v = std.json.parseFromSliceLeaky(Line, a, l, .{ .ignore_unknown_fields = true }) catch continue;
                if (v.p) |p| {
                    var h: [32]u8 = undefined;
                    if (p.h.len != 64) continue;
                    _ = std.fmt.hexToBytes(&h, p.h) catch continue;
                    try n.restorePerson(p.id, p.name, h);
                }
                if (v.m) |m| try n.restoreMessage(m.from, m.to, m.at, m.text);
            }
        } else |e| if (e != error.FileNotFound) return e;
        // written whole beside the old one, then put in its place
        var out: std.ArrayList(u8) = .empty;
        for (n.people.items) |p| try personLine(&out, a, p.id, p.name, p.token);
        for (n.messages.items) |m| try messageLine(&out, a, m);
        try dir.writeFile(io, .{ .sub_path = "kept.new", .data = out.items });
        try dir.rename("kept.new", dir, "kept.jsonl", io);
        const file = try dir.openFile(io, "kept.jsonl", .{ .mode = .write_only });
        return .{ .io = io, .dir = dir, .file = file, .end = out.items.len };
    }

    pub fn close(s: *Store) void {
        s.file.close(s.io);
        s.dir.close(s.io);
    }

    fn add(s: *Store, line: []const u8) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.file.writePositionalAll(s.io, line, s.end);
        s.end += line.len;
    }

    pub fn person(s: *Store, a: Allocator, id: u32, name: []const u8, token: []const u8) !void {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(token, &h, .{});
        var out: std.ArrayList(u8) = .empty;
        try personLine(&out, a, id, name, h);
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
        try s.dir.writeFile(s.io, .{ .sub_path = "identity", .data = id.save(&buf), .flags = .{ .permissions = private } });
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

fn messageLine(out: *std.ArrayList(u8), a: Allocator, m: node_mod.Message) !void {
    try out.print(a, "{{\"m\":{{\"from\":{d},\"to\":{d},\"at\":{d},\"text\":", .{ m.from, m.to, m.at_ms });
    try node_mod.jsonString(out, a, m.text);
    try out.appendSlice(a, "}}\n");
}

const t = std.testing;

test "people and texts are there after a restart, and a half line is left out" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "state" });
    var cert: []const u8 = "";
    {
        var n: node_mod.Node = .init(t.allocator, t.io);
        defer n.deinit();
        var s = try Store.open(t.allocator, t.io, path, &n);
        defer s.close();
        const p = try n.join("Żaneta \"Z\"", "secret", 5);
        try s.person(a, p.id, p.name, "secret");
        try s.message(a, try n.say(p.id, 0, "line\none", 0, 6));
        cert = try a.dupe(u8, (try s.identity()).cert());
        try s.add("{\"m\":{\"from\":1,\"to\":0,\"at\":7,\"te");
    }
    var n: node_mod.Node = .init(t.allocator, t.io);
    defer n.deinit();
    var s = try Store.open(t.allocator, t.io, path, &n);
    defer s.close();
    try t.expectEqual(1, n.people.items.len);
    try t.expectEqualStrings("Żaneta \"Z\"", n.people.items[0].name);
    try t.expectEqual(1, n.who("secret", 10, null).?);
    try t.expectEqual(1, n.messages.items.len);
    try t.expectEqualStrings("line\none", n.messages.items[0].text);
    try t.expectEqual(2, (try n.join("Ola", "other", 11)).id);
    try t.expectEqualSlices(u8, cert, (try s.identity()).cert());
    // reached by a link, it is the same folder
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(t.io, "state", "link", .{ .is_directory = true });
        var again: node_mod.Node = .init(t.allocator, t.io);
        defer again.deinit();
        var linked = try Store.open(t.allocator, t.io, try std.fs.path.join(a, &.{ path, "..", "link" }), &again);
        defer linked.close();
        try t.expectEqual(1, again.messages.items.len);
    }
    const text = try s.dir.readFileAlloc(t.io, "kept.jsonl", a, .limited(4096));
    try t.expect(std.mem.indexOf(u8, text, "secret") == null and std.mem.indexOf(u8, text, "\"te\n") == null);
}
