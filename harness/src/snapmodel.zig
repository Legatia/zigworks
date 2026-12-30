//! Tests alone: the snapshot store against a small model of what it
//! promises. Random runs, edits, undos, restores and clean-ups in one kept
//! folder, with a kill or an error of the disk at any call the store makes;
//! and something else at work in the folder before any call. After each step
//! nothing of the owner's may be gone that no snapshot has, nothing may have
//! changed that isn't named, and nothing outside the folder at all.
//!
//! `zig build unit` plays a few hundred sequences, always the same ones.
//! `-Dsnapshot-model=20000` plays that many, `=20000,500` from seed 500 on,
//! and every race; the tests' program by itself reads the same from
//! HARNESS_SNAPSHOT_MODEL. A sequence that breaks a promise is cut down to
//! the steps it takes, and printed.
const std = @import("std");
const builtin = @import("builtin");
const clone = @import("clone.zig");
const fileattrs = @import("fileattrs.zig");
const folders = @import("folders.zig");
const jv = @import("jv.zig");
const log_mod = @import("log.zig");
const snapshots = @import("snapshots.zig");
const undo_mod = @import("undo.zig");
const util = @import("util.zig");
const RunSnaps = @import("core.zig").Core.RunSnaps;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const t = std.testing;

/// An Io that counts the store's calls, and at one of them is killed (from
/// then on nothing reaches the disk), fails, or lets something else act.
const disk = struct {
    const Kind = enum { full, denied, io };
    var base: Io = undefined;
    var vt: Io.VTable = undefined;
    var clock_add: i96 = 0;
    /// When it was moved, by the system's own clock, and what it adds since.
    var moves: [128]struct { at: i96, add: i96 } = undefined;
    var n_moves: usize = 0;
    var on = false;
    /// All calls since `arm`, and those of them that change something.
    var calls: usize = 0;
    var changes: usize = 0;
    var kill_at: usize = 0;
    var fail_at: usize = 0;
    var fail_n: usize = 1;
    var kind: Kind = .full;
    /// How many bytes of the write it is killed or fails at still get there.
    var part: usize = 0;
    var dead = false;
    /// It was killed, or failed.
    var fired = false;
    /// What acts before call `n`, and whether it did.
    var other: ?*const fn (n: usize) bool = null;
    /// How the stand-in for Windows' call that replaces a file ends, by turns.
    var ends: []const End = &.{.done};
    var n_ends: usize = 0;
    /// A file of harness's own could not be deleted: that was the call that
    /// failed.
    var held_back = false;
    /// The next move back of an old file, or its deletion, is refused.
    var stuck = false;
    /// A new file can't be given the group of the old one.
    var no_group = false;
    /// The call it acted before.
    var met_buf: [256]u8 = undefined;
    var met: []const u8 = "";

    fn io() Io {
        return .{ .userdata = base.userdata, .vtable = &vt };
    }

    fn init(b: Io) void {
        base = b;
        vt = b.vtable.*;
        vt.dirCreateDir = createDir;
        vt.dirCreateDirPath = createDirPath;
        vt.dirCreateFile = createFile;
        vt.dirDeleteFile = deleteFile;
        vt.dirDeleteDir = deleteDir;
        vt.dirRename = rename;
        vt.dirRenamePreserve = renamePreserve;
        vt.dirSetPermissions = dirSetPermissions;
        vt.fileSetPermissions = fileSetPermissions;
        vt.fileSetOwner = setOwner;
        vt.fileWritePositional = writePositional;
        vt.operate = operate;
        vt.dirOpenDir = openDir;
        vt.dirOpenFile = openFile;
        vt.dirStatFile = statFile;
        vt.dirStat = dirStat;
        vt.fileStat = fileStat;
        vt.dirRead = dirRead;
        vt.now = now;
    }

    fn moveClock(by: i96) void {
        clock_add += by;
        // (a file's time can be some milliseconds behind the clock)
        moves[n_moves] = .{ .at = Io.Clock.real.now(base).nanoseconds - 20 * std.time.ns_per_ms, .add = clock_add };
        n_moves += 1;
    }

    /// The time a file was last changed is the system's, and nobody can set
    /// it: here it is told by the store's clock.
    fn told(st: Io.File.Stat) Io.File.Stat {
        var out = st;
        var i = n_moves;
        while (i > 0) : (i -= 1) if (moves[i - 1].at <= st.ctime.nanoseconds) {
            out.ctime.nanoseconds += moves[i - 1].add;
            break;
        };
        return out;
    }

    fn arm() void {
        on = true;
        calls = 0;
        changes = 0;
        kill_at = 0;
        fail_at = 0;
        fail_n = 1;
        dead = false;
        fired = false;
        held_back = false;
        met = "";
    }

    fn disarm() void {
        on = false;
        dead = false;
        other = null;
    }

    fn look(what: []const u8, path: []const u8) void {
        if (!on) return;
        calls += 1;
        const act = other orelse return;
        on = false;
        defer on = true;
        if (act(calls)) met = std.fmt.bufPrint(&met_buf, "{s} {s}", .{ what, if (isTemp(path)) "(a temporary file)" else std.fs.path.basename(path) }) catch what;
    }

    fn change(what: []const u8, path: []const u8) error{ Dead, Fails }!void {
        if (!on) return;
        if (dead) return error.Dead;
        look(what, path);
        changes += 1;
        if (changes == kill_at) {
            dead = true;
            fired = true;
            return error.Dead;
        }
        if (fail_at != 0 and changes >= fail_at and changes < fail_at + fail_n) {
            fired = true;
            return error.Fails;
        }
    }

    /// The error a call ends in, of those it can end in.
    fn as(comptime E: type, e: error{ Dead, Fails }) E {
        const want: anyerror = if (e == error.Dead) error.Unexpected else switch (kind) {
            .full => error.NoSpaceLeft,
            .denied => error.AccessDenied,
            .io => error.InputOutput,
        };
        inline for (@typeInfo(E).error_set.error_names.?) |name| if (want == @field(anyerror, name)) return @field(E, name);
        return error.Unexpected;
    }

    fn createDir(u: ?*anyopaque, d: Io.Dir, p: []const u8, m: Io.Dir.Permissions) Io.Dir.CreateDirError!void {
        change("mkdir", p) catch |e| return as(Io.Dir.CreateDirError, e);
        return base.vtable.dirCreateDir(u, d, p, m);
    }
    fn createDirPath(u: ?*anyopaque, d: Io.Dir, p: []const u8, m: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
        // (counted only where it has one to make)
        if (base.vtable.dirStatFile(u, d, p, .{})) |_| {} else |_| change("mkdir", p) catch |e| return as(Io.Dir.CreateDirPathError, e);
        return base.vtable.dirCreateDirPath(u, d, p, m);
    }
    fn createFile(u: ?*anyopaque, d: Io.Dir, p: []const u8, o: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
        change("create", p) catch |e| return as(Io.File.OpenError, e);
        return base.vtable.dirCreateFile(u, d, p, o);
    }
    fn deleteFile(u: ?*anyopaque, d: Io.Dir, p: []const u8) Io.Dir.DeleteFileError!void {
        change("unlink", p) catch |e| {
            held_back = held_back or isTemp(p);
            return as(Io.Dir.DeleteFileError, e);
        };
        if (isAside(p) and wasStuck()) return error.AccessDenied;
        return base.vtable.dirDeleteFile(u, d, p);
    }
    fn deleteDir(u: ?*anyopaque, d: Io.Dir, p: []const u8) Io.Dir.DeleteDirError!void {
        change("rmdir", p) catch |e| return as(Io.Dir.DeleteDirError, e);
        return base.vtable.dirDeleteDir(u, d, p);
    }
    fn rename(u: ?*anyopaque, a: Io.Dir, from: []const u8, b: Io.Dir, to: []const u8) Io.Dir.RenameError!void {
        change("rename", to) catch |e| return as(Io.Dir.RenameError, e);
        return base.vtable.dirRename(u, a, from, b, to);
    }
    fn renamePreserve(u: ?*anyopaque, a: Io.Dir, from: []const u8, b: Io.Dir, to: []const u8) Io.Dir.RenamePreserveError!void {
        change("rename", to) catch |e| return as(Io.Dir.RenamePreserveError, e);
        if (isAside(from) and wasStuck()) return error.AccessDenied;
        return base.vtable.dirRenamePreserve(u, a, from, b, to);
    }
    fn dirSetPermissions(u: ?*anyopaque, d: Io.Dir, m: Io.Dir.Permissions) Io.Dir.SetPermissionsError!void {
        change("chmod", "") catch |e| return as(Io.Dir.SetPermissionsError, e);
        return base.vtable.dirSetPermissions(u, d, m);
    }
    fn fileSetPermissions(u: ?*anyopaque, f: Io.File, m: Io.File.Permissions) Io.File.SetPermissionsError!void {
        change("chmod", "") catch |e| return as(Io.File.SetPermissionsError, e);
        return base.vtable.fileSetPermissions(u, f, m);
    }
    fn setOwner(u: ?*anyopaque, f: Io.File, uid: ?Io.File.Uid, gid: ?Io.File.Gid) Io.File.SetOwnerError!void {
        change("chown", "") catch |e| return as(Io.File.SetOwnerError, e);
        return base.vtable.fileSetOwner(u, f, uid, gid);
    }
    fn writePositional(u: ?*anyopaque, f: Io.File, header: []const u8, data: []const []const u8, splat: usize, at: u64) Io.File.WritePositionalError!usize {
        change("write", "") catch |e| {
            const all = if (header.len > 0) header else if (data.len > 0) data[0] else "";
            const some = all[0..@min(part, all.len -| 1)];
            // (dead, only the very call it was killed at)
            if (some.len > 0 and changes == @max(kill_at, fail_at)) _ = base.vtable.fileWritePositional(u, f, some, &.{""}, 0, at) catch {};
            return as(Io.File.WritePositionalError, e);
        };
        return base.vtable.fileWritePositional(u, f, header, data, splat, at);
    }
    fn operate(u: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        switch (op) {
            .file_write_streaming => change("write", "") catch |e| return .{ .file_write_streaming = if (e == error.Dead) error.Unexpected else switch (kind) {
                .full => error.NoSpaceLeft,
                .denied => error.AccessDenied,
                .io => error.InputOutput,
            } },
            .file_read_streaming => look("read", ""),
            else => {},
        }
        return base.vtable.operate(u, op);
    }
    fn openDir(u: ?*anyopaque, d: Io.Dir, p: []const u8, o: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
        look("open", p);
        return base.vtable.dirOpenDir(u, d, p, o);
    }
    fn openFile(u: ?*anyopaque, d: Io.Dir, p: []const u8, o: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
        look("open", p);
        return base.vtable.dirOpenFile(u, d, p, o);
    }
    fn statFile(u: ?*anyopaque, d: Io.Dir, p: []const u8, o: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        look("stat", p);
        return told(try base.vtable.dirStatFile(u, d, p, o));
    }
    fn dirStat(u: ?*anyopaque, d: Io.Dir) Io.Dir.StatError!Io.Dir.Stat {
        look("stat", "");
        return base.vtable.dirStat(u, d);
    }
    fn fileStat(u: ?*anyopaque, f: Io.File) Io.File.StatError!Io.File.Stat {
        look("stat", "");
        return told(try base.vtable.fileStat(u, f));
    }
    fn dirRead(u: ?*anyopaque, r: *Io.Dir.Reader, e: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
        look("readdir", "");
        return base.vtable.dirRead(u, r, e);
    }
    fn now(u: ?*anyopaque, c: Io.Clock) Io.Timestamp {
        const x = base.vtable.now(u, c);
        return if (c == .real) .{ .nanoseconds = x.nanoseconds + clock_add } else x;
    }

    // what the store asks of the system without an Io

    fn carry(gpa: Allocator, i: Io, from: Io.File, to: Io.File) anyerror!bool {
        change("carry", "") catch return error.NotAsItWas;
        return try fileattrs.carry(gpa, i, from, to) and !no_group;
    }
    /// (a folder that isn't harness's to change)
    fn notOurs(_: Io, _: Io.Dir, _: u16) anyerror!void {
        return error.AccessDenied;
    }
    fn replace(_: Allocator, _: Io, dir: Io.Dir, tmp: []const u8, name: []const u8, aside: []const u8) anyerror!void {
        change("replace", name) catch |e| return if (e == error.Dead) error.Unexpected else error.AccessDenied;
        defer n_ends += 1;
        switch (ends[n_ends % ends.len]) {
            .done, .held => |x| {
                try Io.Dir.rename(dir, name, dir, aside, base);
                try Io.Dir.rename(dir, tmp, dir, name, base);
                stuck = x == .held;
            },
            .refused => return fileattrs.replaceError(1175),
            .kept => return fileattrs.replaceError(1176),
            .moved, .lost => |x| {
                try Io.Dir.rename(dir, name, dir, aside, base);
                stuck = x == .lost;
                return fileattrs.replaceError(1177);
            },
        }
    }
    fn wasStuck() bool {
        defer stuck = false;
        return stuck;
    }
    fn cloneFrom(i: Io, src: Io.File, dst: []const u8) anyerror!bool {
        change("clone", dst) catch |e| return if (e == error.Dead) error.Unexpected else false;
        return clone.platform_from.?(i, src, dst);
    }
};

/// How a call to replace a file ends: as asked; so, but the old file can't
/// be deleted; 1175; 1176; 1177; 1177 and the old file can't go back.
const End = enum { done, held, refused, kept, moved, lost };

fn isTemp(p: []const u8) bool {
    return std.mem.indexOf(u8, p, ".harness-tmp-") != null or isAside(p);
}

/// The file that stood in a place, beside it.
fn isAside(p: []const u8) bool {
    return std.mem.startsWith(u8, std.fs.path.basename(p), ".harness-old-");
}

/// Whether anything of `s` has the place that the old file `aside` is of.
fn placeTaken(s: *const Tree, aside: []const u8) bool {
    const at = std.fs.path.dirname(aside) orelse "";
    for (s.keys()) |p| {
        if (isTemp(p) or p.len == 0 or !std.mem.eql(u8, std.fs.path.dirname(p) orelse "", at)) continue;
        if (std.mem.eql(u8, snapshots.folderKey(std.fs.path.basename(p))[0..8], std.fs.path.basename(aside)[13..21])) return true;
    }
    return false;
}

fn shaOf(data: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

const Entry = struct { kind: Io.File.Kind, mode: u16, inode: Io.File.INode, data: []const u8 = "" };
/// What is in a folder, by path; "": the folder itself.
const Tree = std.StringArrayHashMapUnmanaged(Entry);
const Names = std.StringArrayHashMapUnmanaged(void);

/// A snapshot, read by the format its file has and not by the store.
const Snap = struct {
    const Kept = struct { data: []const u8, mode: u16, sha: [64]u8 };

    id: u64,
    changed: usize = 0,
    own: bool = false,
    when: snapshots.When = .hand,
    rid: u64 = 0,
    files: std.StringArrayHashMapUnmanaged(Kept) = .empty,
    skipped: Names = .empty,
    dirs: std.StringArrayHashMapUnmanaged(u16) = .empty,

    /// Whether it names `p`, or a folder it is in, as left out.
    fn leftOut(s: *const Snap, p: []const u8) bool {
        var end = p.len;
        while (true) {
            if (s.skipped.contains(p[0..end])) return true;
            end = std.mem.lastIndexOfScalar(u8, p[0..end], '/') orelse return false;
        }
    }
};

/// `pause`: the seconds between two steps. (A file written less than 2 s
/// before a look is read again; an older one is told by its size and time.)
/// `way`: what the store can do there. `caps`: the names differ in their
/// capitals only; where the volume takes those for one, so does the model.
/// (The store doesn't: `d/b` gone and `d/B` made since are two to it. So of
/// those the model asks that nothing is lost, not that each is named.)
const Opts = struct { keep: u32 = 50, pause: i96 = 0, max_file: u64 = 64, way: Way = .usual, ends: [7]End = @splat(.done), caps: bool = false };
const Way = enum {
    usual,
    /// Windows' call puts files in their places, and ends in all its ways.
    replace,
    /// The folders are not harness's to change.
    not_ours,
    /// A new file can't have the group of the old one.
    no_group,
};
const folds = builtin.os.tag == .macos;

/// A workspace with one kept folder (`ws/src`), a folder outside (`out`), a
/// store and its log; and the acts of an owner or a run, which go to the
/// disk directly.
const World = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    dir: Io.Dir,
    log: log_mod.Log,
    store: snapshots.Store,
    opts: Opts,
    sections: [1]folders.Section,
    roles: folders.Folders,

    fn al(w: *World) Allocator {
        return w.arena.allocator();
    }

    fn init(w: *World, root: []const u8, o: Opts) !void {
        w.arena = .init(std.heap.page_allocator);
        w.root = root;
        w.opts = o;
        try Io.Dir.cwd().createDirPath(t.io, root);
        w.dir = try Io.Dir.cwd().openDir(t.io, root, .{});
        for ([_][]const u8{ "ws/src", "out/d", "twins" }) |p| try w.dir.createDirPath(t.io, p);
        for ([_][]const u8{ "secret", "a", "d/a", "d/n", "d/gone" }) |p| {
            const at = try std.fmt.allocPrint(w.al(), "out/{s}", .{p});
            try w.dir.writeFile(t.io, .{ .sub_path = at, .data = try std.fmt.allocPrint(w.al(), "outside {s}", .{p}) });
            try w.dir.setFilePermissions(t.io, at, .fromMode(0o640), .{});
        }
        w.sections = .{.{ .name = "src", .folder = "src", .line = 1, .snapshots = o.keep, .skip = &.{ "*.skip", "s" } }};
        w.roles = .{ .sections = &w.sections };
        disk.clock_add = 0;
        disk.n_moves = 0;
        disk.ends = &w.opts.ends;
        disk.n_ends = 0;
        disk.stuck = false;
        disk.no_group = o.way == .no_group;
        try w.open();
    }

    fn open(w: *World) !void {
        w.log = try log_mod.Log.open(t.allocator, disk.io(), try std.fs.path.join(w.al(), &.{ w.root, "actions.jsonl" }));
        w.store = .{ .gpa = t.allocator, .io = disk.io(), .dir = try std.fs.path.join(w.al(), &.{ w.root, "store" }), .log = &w.log, .carry = disk.carry, .clone = if (clone.platform_from != null) disk.cloneFrom else null, .max_file = w.opts.max_file };
        if (w.opts.way == .replace) w.store.replace = disk.replace;
        if (w.opts.way == .not_ours) w.store.set_dir_bits = disk.notOurs;
    }

    /// A name as the model has it.
    fn low(w: *World, p: []const u8) ![]const u8 {
        return if (folds and w.opts.caps) std.ascii.allocLowerString(w.al(), p) else p;
    }

    /// Harness is gone, and started again.
    fn reopen(w: *World) !void {
        w.store.deinit();
        w.log.close();
        try w.open();
    }

    fn deinit(w: *World) void {
        w.store.deinit();
        w.log.close();
        w.dir.close(t.io);
        openUp(w.al(), w.root);
        Io.Dir.cwd().deleteTree(t.io, w.root) catch {};
        w.arena.deinit();
    }

    fn openUp(a: Allocator, path: []const u8) void {
        Io.Dir.cwd().setFilePermissions(t.io, path, .fromMode(0o700), .{}) catch return;
        var d = Io.Dir.cwd().openDir(t.io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer d.close(t.io);
        var it = d.iterate();
        while (it.next(t.io) catch null) |e| if (e.kind == .directory) openUp(a, std.fs.path.join(a, &.{ path, e.name }) catch return);
    }

    fn source(w: *World) !snapshots.Source {
        return .{ .name = "src", .path = try std.fs.path.join(w.al(), &.{ w.root, "ws/src" }), .base = "src", .skip = try snapshots.skipsFor(w.roles, w.al(), "src") };
    }

    fn take(w: *World, when: snapshots.When, rid: u64) !snapshots.Taken {
        return w.store.take(w.al(), try w.source(), .{ .when = when, .by = .{ .rid = rid } });
    }

    fn restore(w: *World, id: u64) !snapshots.Restored {
        return w.store.restore(w.al(), try w.source(), id, .{});
    }

    /// As `/undo` does it (`Core.undoRun`): what was undone before is read
    /// from the log.
    fn undo(w: *World, rid: u64) !snapshots.Undone {
        const a = w.al();
        var snaps: RunSnaps = .{ .c = undefined, .a = a };
        var it = std.mem.splitScalar(u8, try w.dir.readFileAlloc(t.io, "actions.jsonl", a, .unlimited), '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"files\"") == null) continue;
            const v = jv.parse(a, line) orelse continue;
            snaps.read(v, jv.str(jv.get(v, "event")) orelse continue);
        }
        const was = snaps.undoneOnce(rid);
        return w.store.undoIn(a, rid, try std.fs.path.join(a, &.{ w.root, "ws" }), &w.roles, if (was) |x| if (x.whole) x.back.items else null else null, try snaps.undoneRuns());
    }

    /// How many lines of `event` the log has.
    fn logged(w: *World, comptime event: []const u8) !usize {
        return std.mem.count(u8, try w.dir.readFileAlloc(t.io, "actions.jsonl", w.al(), .unlimited), "\"event\":\"" ++ event ++ "\"");
    }

    fn ids(w: *World) ![]const u64 {
        const got = try w.store.list(w.al(), "src");
        const out = try w.al().alloc(u64, got.len);
        for (got, out) |g, *o| o.* = g.id;
        return out;
    }

    fn snap(w: *World, id: u64) !Snap {
        const a = w.al();
        const text = try w.dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "store/folders/{s}/{d}", .{ &snapshots.folderKey("src"), id }), a, .unlimited);
        var it = std.mem.splitScalar(u8, text, '\n');
        const head = jv.parse(a, it.next().?).?;
        var out: Snap = .{
            .id = id,
            .changed = @intCast(jv.int(jv.get(head, "changed")) orelse 0),
            .own = jv.boolean(jv.get(head, "own")) orelse false,
            .when = std.meta.stringToEnum(snapshots.When, jv.str(jv.get(head, "when")).?).?,
            .rid = @intCast(jv.int(jv.get(head, "rid")) orelse 0),
        };
        if (jv.str(jv.get(head, "mode"))) |m| try out.dirs.put(a, "", try std.fmt.parseInt(u16, m, 8));
        while (it.next()) |line| {
            if (line.len == 0) continue;
            var p = std.mem.splitScalar(u8, line, '\t');
            const first = p.next().?;
            if (std.mem.eql(u8, first, "-")) {
                const why = p.next().?;
                const path = try w.low(try util.unescapeField(a, p.rest()));
                if (std.mem.startsWith(u8, why, "dir ")) try out.dirs.put(a, path[0 .. path.len - 1], try std.fmt.parseInt(u16, why[4..], 8)) else try out.skipped.put(a, path, {});
                continue;
            }
            for (0..3) |_| _ = p.next();
            const path = try w.low(try util.unescapeField(a, p.next().?));
            const sha = first[0..64].*;
            const copy = w.dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "store/objects/{s}/{s}", .{ sha[0..2], &sha }), a, .unlimited) catch "";
            if (!std.mem.eql(u8, &shaOf(copy), &sha)) return bad("copy-gone", "snapshot {d} names a copy of {s} that is gone or damaged", .{ id, path });
            try out.files.put(a, path, .{ .data = copy, .mode = try std.fmt.parseInt(u16, p.next().?, 8), .sha = sha });
        }
        return out;
    }

    fn scan(w: *World, sub: []const u8) !Tree {
        var out: Tree = .empty;
        try w.scanIn(&out, try std.fs.path.join(w.al(), &.{ w.root, sub }), "");
        return out;
    }

    /// (what has no permission to be read gets it for that moment)
    fn scanIn(w: *World, out: *Tree, base: []const u8, rel: []const u8) !void {
        const a = w.al();
        const abs = try std.fs.path.join(a, &.{ base, rel });
        const st = Io.Dir.cwd().statFile(t.io, abs, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) {} else e;
        var e: Entry = .{ .kind = st.kind, .mode = @intCast(st.permissions.toMode() & 0o7777), .inode = st.inode };
        const need: u16 = if (st.kind == .directory) 0o500 else 0o400;
        const open_up = st.kind != .sym_link and e.mode & need != need;
        if (open_up) try Io.Dir.cwd().setFilePermissions(t.io, abs, .fromMode(e.mode | need), .{});
        defer if (open_up) Io.Dir.cwd().setFilePermissions(t.io, abs, .fromMode(e.mode), .{}) catch {};
        switch (st.kind) {
            .file => e.data = try Io.Dir.cwd().readFileAlloc(t.io, abs, a, .unlimited),
            .sym_link => {
                const buf = try a.alloc(u8, 1024);
                e.data = buf[0..try Io.Dir.cwd().readLink(t.io, abs, buf)];
            },
            else => {},
        }
        try out.put(a, try w.low(rel), e);
        if (st.kind != .directory) return;
        var d = try Io.Dir.cwd().openDir(t.io, abs, .{ .iterate = true, .follow_symlinks = false });
        defer d.close(t.io);
        var it = d.iterate();
        while (try it.next(t.io)) |x| try w.scanIn(out, base, if (rel.len == 0) try a.dupe(u8, x.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, x.name }));
    }

    /// A file of the size and the time that `ws/src/` `p` had at first.
    fn twinOf(w: *World, p: []const u8) ![]const u8 {
        const out = try std.fmt.allocPrint(w.al(), "twins/{s}", .{p});
        std.mem.replaceScalar(u8, out["twins/".len..], '/', '_');
        return out;
    }

    fn inSrc(w: *World, sub: []const u8) ![]const u8 {
        return std.fs.path.join(w.al(), &.{ "ws/src", sub });
    }

    fn put(w: *World, sub: []const u8, data: []const u8) !void {
        const p = try w.inSrc(sub);
        try w.dir.createDirPath(t.io, std.fs.path.dirname(p).?);
        try w.write(p, data);
    }

    fn wait(w: *World) void {
        disk.moveClock(w.opts.pause * std.time.ns_per_s);
    }

    /// The file has the time of the clock the store goes by. (Linux keeps a
    /// file's time in steps of some milliseconds: two writes in one of them
    /// would be a pause apart by that clock, and look like one.)
    fn write(w: *World, p: []const u8, data: []const u8) !void {
        try w.dir.writeFile(t.io, .{ .sub_path = p, .data = data });
        try w.dir.setTimestamps(t.io, p, .{ .modify_timestamp = .{ .new = Io.Clock.real.now(disk.io()) } });
    }

    /// As an editor saves: beside its place, then moved into it.
    fn save(w: *World, sub: []const u8, data: []const u8) !void {
        const p = try w.inSrc(sub);
        try w.dir.createDirPath(t.io, std.fs.path.dirname(p).?);
        const beside = try std.fmt.allocPrint(w.al(), "{s}.saving", .{p});
        try w.write(beside, data);
        errdefer w.dir.deleteFile(t.io, beside) catch {};
        try w.dir.rename(beside, w.dir, p, t.io);
    }

    fn get(w: *World, sub: []const u8) ?[]const u8 {
        return w.dir.readFileAlloc(t.io, w.inSrc(sub) catch return null, w.al(), .unlimited) catch null;
    }

    fn chmod(w: *World, sub: []const u8, mode: u16) !void {
        try w.dir.setFilePermissions(t.io, try w.inSrc(sub), .fromMode(mode), .{});
    }

    fn kindAt(w: *World, sub: []const u8) !?Io.File.Kind {
        return (w.dir.statFile(t.io, try w.inSrc(sub), .{ .follow_symlinks = false }) catch return null).kind;
    }

    /// Away with whatever is there, where its folder lets it.
    fn remove(w: *World, sub: []const u8) !void {
        const p = try w.inSrc(sub);
        const kind = try w.kindAt(sub) orelse return;
        if (kind == .directory) try w.dir.deleteTree(t.io, p) else try w.dir.deleteFile(t.io, p);
    }
};

/// The promise that was broken, and how.
var said_buf: [4096]u8 = undefined;
var said: []const u8 = "";
var broken: []const u8 = "";

fn bad(comptime which: []const u8, comptime text: []const u8, args: anytype) anyerror {
    broken = which;
    said = std.fmt.bufPrint(&said_buf, which ++ ": " ++ text, args) catch which;
    return error.Broken;
}

const Op = enum { edit, back, begin, end, cut, undo, restore, hand, prune, reopen, clock };
/// One step, with its own random number: any part of a sequence plays alike.
const Step = struct { op: Op, r: u64, how: enum { whole, kill, fail, fails } = .whole, at: usize = 0, kind: disk.Kind = .full, part: usize = 0 };

const all_paths = [_][]const u8{ "a", "b", "d/a", "d/b", "d/e/c", "db", "db-wal", "db-shm", "d", "x.skip", "s/y", "t\tb", "e", "e/f" };

const capitals = [_][]const u8{ "a", "A", "d/a", "D/a", "d/B", "d/b", "D", "d" };

const Run = struct {
    rid: u64,
    before: ?Snap = null,
    after: ?Snap = null,
    open: bool = true,
    /// The newest snapshot when it was undone whole.
    undone_at: ?u64 = null,
    /// The log may not have what became of it, or of one before it: a line
    /// could not be written.
    unsure: bool = false,
};

/// What was played, for the long form.
const Played = enum { undos, @"undos killed", restores, @"restores killed", @"files put back", @"not put back", @"left for an undone run" };
var played: std.EnumArray(Played, usize) = .initFill(0);

const Model = struct {
    w: *World,
    pick: []const []const u8,
    runs: std.ArrayList(Run) = .empty,
    /// The snapshots, as they were when they were taken.
    snaps: std.AutoArrayHashMapUnmanaged(u64, Snap) = .empty,
    aloud: bool = false,
    /// The log lacks a snapshot: which runs are undone can't be told from it.
    blind: bool = false,

    fn say(m: *Model, comptime text: []const u8, args: anytype) void {
        if (m.aloud) std.debug.print("  " ++ text ++ "\n", args);
    }

    fn openRun(m: *Model) ?*Run {
        if (m.runs.items.len == 0) return null;
        const r = &m.runs.items[m.runs.items.len - 1];
        return if (r.open) r else null;
    }

    fn arm(st: Step) void {
        disk.arm();
        disk.kind = st.kind;
        disk.part = st.part;
        switch (st.how) {
            .whole => {},
            .kill => disk.kill_at = st.at,
            .fail, .fails => {
                disk.fail_at = st.at;
                disk.fail_n = if (st.how == .fail) 1 else 1000;
            },
        }
    }

    // ---- what is promised ----

    /// Snapshot `id` has every file as `s` has it, or names it as left out,
    /// and nothing else.
    fn checkTake(m: *Model, id: u64, s: *const Tree) !void {
        const sn = try m.w.snap(id);
        try m.snaps.put(m.w.al(), id, sn);
        for (s.keys(), s.values()) |p, e| {
            if (p.len == 0 or isTemp(p) and !sn.files.contains(p)) continue;
            if (e.kind == .file) if (sn.files.get(p)) |x| {
                if (!sameWords(e, x)) return bad("take-content", "snapshot {d} has {s} with other words than '{s}'", .{ id, p, e.data });
                if (x.mode != e.mode & 0o777) return bad("take-mode", "snapshot {d}: {s} has mode {o}, was {o}", .{ id, p, x.mode, e.mode });
                continue;
            };
            if (!sn.leftOut(p) and !(e.kind == .directory and sn.dirs.contains(p))) return bad("take-missing", "snapshot {d} says nothing of {s}", .{ id, p });
        }
        for (sn.files.keys()) |p| {
            if (isTemp(p)) return bad("take-temporary", "snapshot {d} keeps harness's own {s}", .{ id, p });
            const e = s.get(p) orelse return bad("take-extra", "snapshot {d} has {s}, which was not there", .{ id, p });
            if (e.kind != .file) return bad("take-extra", "snapshot {d} has {s} as a file", .{ id, p });
        }
    }

    /// The snapshots taken since `ids0` have the folder as it was then.
    fn checkNew(m: *Model, ids0: []const u64, s: *const Tree) !void {
        for (try m.w.ids()) |id| if (ids0.len == 0 or id > ids0[ids0.len - 1]) try m.checkTake(id, s);
    }

    /// All that is listed can be read, with every copy it names.
    fn checkStore(m: *Model) !void {
        for (try m.w.ids()) |id| _ = try m.w.snap(id);
    }

    fn checkOutside(m: *Model, was: *const Tree) !void {
        const now = try m.w.scan("out");
        for (was.keys(), was.values()) |p, e| if (!eql(e, now.get(p))) return bad("outside", "{s} outside changed", .{p});
        if (now.count() != was.count()) return bad("outside", "something is new outside", .{});
    }

    fn eql(x: ?Entry, y: ?Entry) bool {
        const a = x orelse return y == null;
        const b = y orelse return false;
        return a.kind == b.kind and a.mode == b.mode and std.mem.eql(u8, a.data, b.data);
    }

    fn sameTree(x: *const Tree, y: *const Tree) bool {
        for (x.keys(), x.values()) |p, e| if (!isTemp(p) and !eql(e, y.get(p))) return false;
        for (y.keys()) |p| if (!isTemp(p) and !x.contains(p)) return false;
        return true;
    }

    /// `e` is what a snapshot has as `want` (none: no file is there).
    fn isAs(e: ?Entry, want: ?Snap.Kept) bool {
        const x = e orelse return want == null;
        const k = want orelse return x.kind == .directory;
        return x.kind == .file and sameWords(x, k) and k.mode == x.mode & 0o777;
    }

    /// A file nobody may read goes by its size and time (see the docs), so
    /// its twin (`Sequence.play`) is taken for it.
    fn sameWords(x: Entry, k: Snap.Kept) bool {
        return if (x.mode & 0o400 == 0) std.ascii.eqlIgnoreCase(x.data, k.data) else std.mem.eql(u8, x.data, k.data);
    }

    /// `want`, as it ends in the place of `was`: a file that can't have the
    /// group of the one it replaces has bits for its group that all have.
    fn inPlaceOf(m: *Model, was: ?Entry, want: ?Snap.Kept) ?Snap.Kept {
        var out = want orelse return null;
        if (m.w.opts.way == .no_group and was != null and was.?.kind == .file) out.mode &= 0o707 | (out.mode & 0o007) << 3;
        return out;
    }

    fn isDir(e: ?Entry) bool {
        return if (e) |x| x.kind == .directory else true;
    }

    fn same(x: ?Snap.Kept, y: ?Snap.Kept) bool {
        const a = x orelse return y == null;
        const b = y orelse return false;
        return a.mode == b.mode and std.mem.eql(u8, &a.sha, &b.sha);
    }

    /// Whether a snapshot that is still there has these words at `p`.
    fn isKept(m: *Model, p: []const u8, data: []const u8) !bool {
        for (try m.w.ids()) |id| if ((try m.w.snap(id)).files.get(p)) |x| if (std.mem.eql(u8, x.data, data)) return true;
        return false;
    }

    /// The database a side file belongs to; else the path itself.
    fn groupOf(p: []const u8) []const u8 {
        for ([_][]const u8{ "-wal", "-shm", "-journal" }) |sfx| if (std.mem.endsWith(u8, p, sfx)) return p[0 .. p.len - sfx.len];
        return p;
    }

    /// Whether the answer's `names` have `p`: itself, its database, a folder
    /// it is in, or a file in it.
    fn named(names: []const []const u8, p: []const u8) bool {
        for (names) |name| {
            const n = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, name, "src/")) name[4..] else name, "/");
            if (std.mem.eql(u8, n, p) or std.mem.eql(u8, n, groupOf(p))) return true;
            if (std.mem.eql(u8, n, ".") and p.len == 0) return true;
            if (n.len > 0 and p.len > n.len and p[n.len] == '/' and std.mem.startsWith(u8, p, n)) return true;
        }
        return false;
    }

    /// What `p` was before run `r` without the runs undone since `r` began:
    /// what an undo of `r` puts back.
    fn without(m: *Model, r: *const Run, p: []const u8) !?Snap.Kept {
        var now = r.before.?.files.get(p);
        var bound: u64 = std.math.maxInt(u64);
        const there = try m.w.ids();
        var i = m.runs.items.len;
        while (i > 0) : (i -= 1) {
            const u = &m.runs.items[i - 1];
            if (u.rid == r.rid) continue;
            const b = u.before orelse continue;
            const af = u.after orelse continue;
            const at = u.undone_at orelse continue;
            // (what it made is known while its snapshots are there)
            if (std.mem.indexOfScalar(u64, there, b.id) == null or std.mem.indexOfScalar(u64, there, af.id) == null) continue;
            if (at < r.before.?.id or af.id > r.before.?.id or af.id > bound) continue;
            const made = af.files.get(p);
            const found = b.files.get(p);
            if (!same(made, now) or same(made, found)) continue;
            now = found;
            bound = b.id;
        }
        return now;
    }

    /// No file is open to more than what went back has, no folder to other
    /// than it was; `r`: for its undo.
    fn checkBits(m: *Model, s0: *const Tree, s1: *const Tree, target: *const Snap, r: ?*const Run, loose: []const []const u8) !void {
        for (s1.keys(), s1.values()) |p, e| {
            if (isTemp(p)) continue;
            const was = s0.get(p);
            if (was) |x| if (x.kind == e.kind and x.mode == e.mode and x.inode == e.inode) continue;
            switch (e.kind) {
                .directory => {
                    if (named(loose, p)) continue;
                    const want = if (was) |x| if (x.kind == .directory and x.inode == e.inode) x.mode else null else null;
                    if ((want orelse target.dirs.get(p) orelse continue) != if (want == null) e.mode & 0o777 else e.mode) return bad("folder-bits", "folder '{s}' has {o} now", .{ p, e.mode });
                },
                .file => {
                    const want = if (r) |x| try m.without(x, p) else target.files.get(p);
                    var may = if (want) |x| x.mode else if (was) |x| x.mode else 0;
                    // (the log lost that a run before it was undone)
                    if (r) |x| if (x.unsure) if (target.files.get(p)) |y| {
                        may |= y.mode;
                    };
                    if (e.mode & ~may & 0o777 != 0) return bad("file-wider", "{s} has {o}, may have {o}", .{ p, e.mode, may });
                },
                else => {},
            }
        }
    }

    /// After a kill nothing the owner had is gone for good, and each file is
    /// whole: as it was, or as a snapshot has it.
    fn checkKilled(m: *Model, s0: *const Tree, ids0: []const u64) !void {
        try m.w.reopen();
        const s1 = try m.w.scan("ws/src");
        try m.checkNew(ids0, s0);
        for (s0.keys(), s0.values()) |p, e| {
            if (isTemp(p) or e.kind != .file or eql(e, s1.get(p))) continue;
            if (!try m.isKept(p, e.data)) return bad("kill-lost", "{s} ('{s}') is gone after the kill, and in no snapshot", .{ p, e.data });
        }
        for (s1.keys(), s1.values()) |p, e| {
            if (isTemp(p) or e.kind != .file) continue;
            if (s0.get(p)) |x| if (std.mem.eql(u8, x.data, e.data)) continue;
            if (!try m.isKept(p, e.data)) return bad("kill-half", "{s} is '{s}' after the kill, which it never was", .{ p, e.data });
        }
    }

    /// `/restore` of the snapshot the answer names brings all of `s0` back.
    fn checkWayBack(m: *Model, id: u64, s0: *const Tree, s1: *const Tree) !void {
        const ids0 = try m.w.ids();
        const back = try m.w.restore(id);
        const s2 = try m.w.scan("ws/src");
        if (back.failed.len == 0 and back.kept.len == 0) for (s0.keys(), s0.values()) |p, e| {
            // (with its group's bits cut twice where the group can't be given)
            if (e.kind == .file and !isTemp(p) and !eql(e, s2.get(p)) and !(m.w.opts.way == .no_group and s2.contains(p) and std.mem.eql(u8, s2.get(p).?.data, e.data))) return bad("way-back", "/restore {d} did not bring {s} back", .{ id, p });
        };
        m.say("restore {d} took it back", .{id});
        m.isBack(id);
        try m.checkNew(ids0, s1);
    }

    /// A restore to `id` brought back what runs undone since had made.
    fn isBack(m: *Model, id: u64) void {
        for (m.runs.items) |*u| if (u.undone_at) |at| {
            if (u.before != null and id > u.before.?.id and id <= at) u.undone_at = null;
        };
    }

    fn unsure(m: *Model) void {
        for (m.runs.items) |*u| u.unsure = true;
    }

    /// (the snapshot is there, and its line is not: a kill between the two,
    /// or a log that could not be written)
    fn lacksLine(m: *Model) void {
        m.blind = true;
        m.unsure();
    }

    // ---- the steps ----

    /// What an undo or a restore says, put together: the files it wrote or
    /// deleted, those it names as left, and the folders whose bits it could
    /// not set back.
    const Told = struct {
        done: Names = .empty,
        names: std.ArrayList([]const u8) = .empty,
        loose: std.ArrayList([]const u8) = .empty,
        /// Where the answer says that the old file of a path is.
        asides: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

        fn add(told: *Told, w: *World, p: []const u8) !void {
            try told.names.append(w.al(), try w.low(p));
        }
    };

    /// `s0`: the folder as it stood; `alone`: nothing went wrong on the disk.
    fn failedOnes(m: *Model, told: *Told, failed: []const snapshots.Failed, s0: *const Tree, alone: bool) !void {
        const w = m.w;
        played.getPtr(.@"not put back").* += failed.len;
        for (failed) |x| {
            m.say("  not put back: {s} ({s})", .{ x.path, x.why });
            try told.add(w, x.path);
            const p = try w.low(if (std.mem.startsWith(u8, x.path, "src/")) x.path[4..] else x.path);
            if (std.mem.indexOf(u8, x.why, "bits could not be set back") != null) try told.loose.append(w.al(), try w.low(x.path));
            const is_in = "; it is in ";
            if (std.mem.indexOf(u8, x.why, is_in)) |at| {
                const where = x.why[at + is_in.len ..];
                try told.asides.put(w.al(), p, if (std.mem.startsWith(u8, where, "src/")) where[4..] else where);
            }
            if (!alone) continue;
            // nobody else is there (but a database's file that was moved aside
            // is a change to the others)
            const by_us = for (told.asides.keys()) |q| {
                if (std.mem.eql(u8, groupOf(q), groupOf(p))) break true;
            } else false;
            if (!by_us) for ([_][]const u8{ "changed", "another file" }) |no| if (std.mem.startsWith(u8, x.why, no)) return bad("refuses-changed", "{s}: '{s}', and nobody was there", .{ p, x.why });
            // (one that can't be read is not looked at, and stays)
            const unread = if (s0.get(p)) |e| e.kind == .file and e.mode & 0o400 == 0 else false;
            if (w.opts.way == .usual and std.mem.eql(u8, x.why, "in use or not allowed") and !unread and !shut(s0, p)) return bad("refuses-allowed", "{s} is not put back, and nothing forbids it", .{p});
        }
    }

    /// Whether a folder over `p` can't be written in.
    fn shut(s: *const Tree, p: []const u8) bool {
        var up: []const u8 = p;
        while (up.len > 0) {
            up = std.fs.path.dirnamePosix(up) orelse "";
            if (s.get(up)) |d| if (d.kind == .directory and d.mode & 0o300 != 0o300) return true;
        }
        return false;
    }

    /// Whether run `r` left `g`, or the database `g` with its side files, as
    /// it is in `s`, where that can be read.
    fn asLeft(r: *const Run, s: *const Tree, g: []const u8) bool {
        var buf: [64]u8 = undefined;
        for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |sfx| {
            const q = std.fmt.bufPrint(&buf, "{s}{s}", .{ g, sfx }) catch return false;
            const e = s.get(q);
            if (!isAs(e, r.after.?.files.get(q))) return false;
            if (e) |x| if (x.kind != .file or x.mode & 0o400 == 0) return false;
            // (something else stands where its folder was)
            var up = std.fs.path.dirnamePosix(q);
            while (up) |d| : (up = std.fs.path.dirnamePosix(d)) if (s.get(d)) |x| if (x.kind != .directory) return false;
        }
        return true;
    }

    /// The snapshot `id`, that an undo or a restore took first, is a version
    /// when something was changed, and counts for nothing when not.
    fn checkMark(m: *Model, id: u64, changed: bool) !void {
        const own = (try m.w.snap(id)).own;
        if (changed and own) return bad("mark-stays", "snapshot {d} is a way back, and is marked as if nothing had been changed", .{id});
        if (!changed and !own) return bad("mark-gone", "snapshot {d} counts as a version, and nothing was changed", .{id});
    }

    /// Where `p` was gone from its place and nothing went back (`told` names
    /// where the old file is): it is there, itself.
    fn isAsideNow(told: *const Told, s1: *const Tree, p: []const u8, was: Entry) !bool {
        const at = told.asides.get(p) orelse return false;
        const x = s1.get(at) orelse return bad("aside-gone", "{s} is said to be in {s}, and nothing is there", .{ p, at });
        if (!eql(was, x) or was.inode != x.inode) return bad("aside-other", "{s}, where {s} is said to be, is '{s}'", .{ at, p, x.data });
        return true;
    }

    /// No old file beside its place goes while it is the only one there.
    fn checkAsides(s0: *const Tree, s1: *const Tree) !void {
        for (s0.keys(), s0.values()) |p, e| if (isAside(p) and !eql(e, s1.get(p)) and !placeTaken(s0, p)) return bad("aside-lost", "{s} ('{s}') is gone, and nothing stands in its place", .{ p, e.data });
    }

    /// Nothing of harness's own is left beside, but an old file: one the
    /// answer names, or one that could not be deleted, and then the next
    /// snapshot does it.
    fn checkLeft(told: *const Told, s0: *const Tree, s1: *const Tree) !void {
        for (s1.keys()) |p| {
            if (!isTemp(p) or s0.contains(p) or disk.held_back) continue;
            if (!isAside(p)) return bad("temporary-left", "{s} is left behind", .{p});
            if (placeTaken(s1, p)) continue;
            for (told.asides.values()) |x| {
                if (std.mem.eql(u8, x, p)) break;
            } else return bad("aside-untold", "{s} is left where nothing stands in its place, and nothing says so", .{p});
        }
    }

    fn undo(m: *Model, r: *Run, st: Step) !void {
        const w = m.w;
        const a = w.al();
        const s0 = try w.scan("ws/src");
        const out0 = try w.scan("out");
        const ids0 = try w.ids();
        const lines = try w.logged("undo");
        arm(st);
        const got = w.undo(r.rid);
        const killed = disk.dead;
        const hit = disk.fired;
        disk.disarm();
        try m.checkOutside(&out0);
        if (killed) {
            played.getPtr(.@"undos killed").* += 1;
            m.say("undo {d}: killed at change {d}", .{ r.rid, st.at });
            return m.checkKilled(&s0, ids0);
        }
        if (hit and try w.logged("undo") == lines) m.unsure();
        const s1 = try w.scan("ws/src");
        try checkAsides(&s0, &s1);
        const res = got catch |e| {
            m.say("undo {d}: {t}", .{ r.rid, e });
            return if (sameTree(&s0, &s1)) {} else bad("undo-error", "an undo that ended in {t} changed something", .{e});
        };
        try m.checkNew(ids0, &s0);
        m.say("undo {d}: {s}", .{ r.rid, try undo_mod.outcomeFor(a, r.rid, res, false, false) });
        const there = try w.ids();
        const paired = r.before != null and r.after != null and std.mem.indexOfScalar(u64, there, r.before.?.id) != null and std.mem.indexOfScalar(u64, there, r.after.?.id) != null;
        if (!paired or res.folders.len > 0 and res.folders[0].refused != null)
            return if (sameTree(&s0, &s1)) {} else bad("undo-refused", "an undo that is refused changed something", .{});
        played.getPtr(.undos).* += 1;
        var told: Told = .{};
        var theirs: Names = .empty;
        var way_back: u64 = 0;
        for (res.folders) |uf| {
            way_back = uf.snapshot;
            played.getPtr(.@"files put back").* += uf.undone.len;
            for (uf.undone) |p| try told.done.put(a, try w.low(p[4..]), {});
            for (uf.left) |p| {
                try told.add(w, p);
                if (!r.unsure and asLeft(r, &s0, try w.low(p[4..]))) return bad("undo-refuses", "{s} is as the run left it, and is called changed since", .{p});
            }
            for (uf.links) |x| try told.add(w, x.path);
            for (uf.kept) |x| try told.add(w, x.path);
            played.getPtr(.@"left for an undone run").* += uf.theirs.len;
            for (uf.theirs) |x| try theirs.put(a, try w.low(x.path[4..]), {});
            try m.failedOnes(&told, uf.failed, &s0, !hit);
        }
        try checkLeft(&told, &s0, &s1);
        if (!hit) if (way_back > 0) try m.checkMark(way_back, true) else if (there.len > ids0.len) try m.checkMark(there[there.len - 1], false);
        const names = told.names.items;
        const first: ?Snap = if (way_back > 0) try w.snap(way_back) else null;
        const b = r.before.?;
        const af = r.after.?;
        var all: Names = .empty;
        for ([_]*const Tree{ &s0, &s1 }) |s| for (s.keys()) |p| try all.put(a, p, {});
        for ([_]*const Snap{ &b, &af }) |s| for (s.files.keys()) |p| try all.put(a, p, {});
        for (all.keys()) |p| {
            if (isTemp(p)) continue;
            const x0 = s0.get(p);
            const x1 = s1.get(p);
            const did = told.done.contains(p);
            if (!eql(x0, x1) and !(isDir(x0) and isDir(x1))) {
                // (an empty folder went, and then its file didn't get there)
                if (!did and named(names, p) and x0 != null and x0.?.kind == .directory and x1 == null) continue;
                if (!did and x0 != null and x1 == null and try isAsideNow(&told, &s1, p, x0.?)) {
                    const from = first orelse return bad("undo-no-way", "{s} was moved aside, and no way back is named", .{p});
                    if (!isAs(x0, from.files.get(p))) return bad("undo-lost", "{s} as it stood is not in the snapshot taken first", .{p});
                    continue;
                }
                if (!did) return bad("undo-silent", "{s} changed, and nothing says so", .{p});
                if (same(b.files.get(p), af.files.get(p)) and !w.opts.caps) return bad("undo-not-its", "{s} was no change of run {d}", .{ p, r.rid });
                if (!isAs(x0, af.files.get(p)) and !(w.opts.caps and x0 == null)) return bad("undo-owners", "{s} was changed since the run ('{s}'), and is written over", .{ p, if (x0) |x| x.data else "(none)" });
                if (x0 != null and x0.?.kind == .file) {
                    const from = first orelse return bad("undo-no-way", "{s} was written over, and no way back is named", .{p});
                    if (!isAs(x0, from.files.get(p))) return bad("undo-lost", "{s} as it stood is not in the snapshot taken first", .{p});
                }
            }
            const anew = did and x0 != null and x1 != null and x0.?.inode != x1.?.inode;
            const want = m.inPlaceOf(if (anew) x0 else null, try m.without(r, p));
            if (did) {
                if (w.opts.caps and named(names, p)) continue;
                if (isAs(x1, want) or r.unsure and (isAs(x1, b.files.get(p)) or x1 != null and try m.isKept(p, x1.?.data))) continue;
                return bad("undo-wrong", "{s} is '{s}' {o}, should be '{s}'", .{ p, if (x1) |x| x.data else "(none)", if (x1) |x| x.mode else 0, if (want) |x| x.data else "(none)" });
            }
            if (same(b.files.get(p), af.files.get(p)) or named(names, p)) continue;
            // a change of the run: undone already, or named
            if (theirs.contains(p) or theirs.contains(groupOf(p))) {
                if (r.unsure) continue;
                if (!isAs(x1, want)) return bad("theirs-wrong", "{s} is said to be as an undone run found it, and is not", .{p});
                if (same(want, b.files.get(p)) and theirs.contains(p) and !std.mem.eql(u8, p, "db")) return bad("theirs-none", "{s} is said to be an undone run's, and none made it so", .{p});
                continue;
            }
            if (isAs(x1, b.files.get(p)) or af.files.get(p) == null and x1 != null and x1.?.kind != .file) continue;
            // (undone whole before: what is changed there since is the owner's)
            if ((r.unsure or r.undone_at != null) and told.done.count() == 0 and names.len == 0) continue;
            if (!w.opts.caps) return bad("undo-untold", "{s} is not as before the run, and nothing says so", .{p});
        }
        // a database goes back whole or not at all
        const group = [_][]const u8{ "db", "db-wal", "db-shm" };
        if (b.files.contains("db") or b.leftOut("db") or af.files.contains("db") or af.leftOut("db")) for (group) |p| if (told.done.contains(p)) for (group) |q| {
            if (told.done.contains(q) or named(names, q)) continue;
            if (!isAs(s1.get(q), b.files.get(q)) and !isAs(s1.get(q), try m.without(r, q))) return bad("database-split", "{s} went back without {s}", .{ p, q });
        };
        try m.checkBits(&s0, &s1, &b, r, told.loose.items);
        // (the first undo of it, unless a restore came between)
        if (names.len == 0 and told.done.count() + res.already + theirs.count() > 0 and r.undone_at == null) r.undone_at = if (there.len > 0) there[there.len - 1] else 0;
        if (first != null and st.r % 5 == 0 and !hit) try m.checkWayBack(way_back, &s0, &s1);
        try m.prune(.{ .op = .prune, .r = 0 });
    }

    fn restore(m: *Model, id: u64, st: Step) !void {
        const w = m.w;
        const a = w.al();
        const target = try w.snap(id);
        const s0 = try w.scan("ws/src");
        const out0 = try w.scan("out");
        const ids0 = try w.ids();
        const begun = try w.logged("restore begun");
        const ended = try w.logged("restore");
        arm(st);
        const got = w.restore(id);
        const killed = disk.dead;
        const hit = disk.fired;
        disk.disarm();
        try m.checkOutside(&out0);
        const s1 = try w.scan("ws/src");
        const in_log = try w.logged("restore begun") > begun or try w.logged("restore") > ended;
        if (killed) {
            played.getPtr(.@"restores killed").* += 1;
            m.say("restore {d}: killed at change {d}", .{ id, st.at });
            if (in_log) m.isBack(id) else if (!sameTree(&s0, &s1)) return bad("restore-unlogged", "a restore that was cut off changed something, and the log doesn't have it", .{});
            return m.checkKilled(&s0, ids0);
        }
        if (hit and !in_log) m.unsure();
        try checkAsides(&s0, &s1);
        const res = got catch |e| {
            m.say("restore {d}: {t}", .{ id, e });
            return if (sameTree(&s0, &s1)) {} else bad("restore-error", "a restore that ended in {t} changed something", .{e});
        };
        try m.checkNew(ids0, &s0);
        m.say("restore {d}: wrote {d}, deleted {d}", .{ id, res.written.len, res.deleted.len });
        if (res.refused != null) return if (sameTree(&s0, &s1)) {} else bad("restore-refused", "a restore that is refused changed something", .{});
        played.getPtr(.restores).* += 1;
        played.getPtr(.@"files put back").* += res.written.len + res.deleted.len;
        var told: Told = .{};
        for (res.written) |p| try told.done.put(a, try w.low(p), {});
        for (res.deleted) |p| try told.done.put(a, try w.low(p), {});
        for (res.kept) |x| {
            m.say("  kept: {s} ({s})", .{ x.path, x.why });
            try told.add(w, x.path);
        }
        try m.failedOnes(&told, res.failed, &s0, !hit);
        try checkLeft(&told, &s0, &s1);
        if (!hit) try m.checkMark(res.before_id, res.written.len + res.deleted.len > 0 or res.begun);
        const names = told.names.items;
        const first = try w.snap(res.before_id);
        var all: Names = .empty;
        for ([_]*const Tree{ &s0, &s1 }) |s| for (s.keys()) |p| try all.put(a, p, {});
        for (target.files.keys()) |p| try all.put(a, p, {});
        for (all.keys()) |p| {
            if (isTemp(p)) continue;
            const x0 = s0.get(p);
            const x1 = s1.get(p);
            const want = m.inPlaceOf(if (told.done.contains(p)) x0 else null, target.files.get(p));
            if (want == null and isDir(x0) and isDir(x1)) continue;
            if (!eql(x0, x1)) {
                if (!told.done.contains(p)) {
                    if (named(names, p) and x0 != null and x0.?.kind == .directory and x1 == null) continue;
                    if (x0 != null and x1 == null and try isAsideNow(&told, &s1, p, x0.?)) {
                        if (!res.begun) return bad("restore-no-word", "{s} is gone from its place, and the answer does not say it began", .{p});
                        if (!isAs(x0, first.files.get(p))) return bad("restore-lost", "{s} is not in the snapshot taken first", .{p});
                        continue;
                    }
                    return bad("restore-silent", "{s} changed, and nothing says so", .{p});
                }
                if (x0 != null and x0.?.kind == .file and !isAs(x0, first.files.get(p))) return bad("restore-lost", "{s} ('{s}') is not in the snapshot taken first", .{ p, x0.?.data });
                if (want == null and target.leftOut(p) and !w.opts.caps) return bad("restore-left-out", "{s}, which the snapshot had left out, was deleted", .{p});
            }
            if (named(names, p)) continue;
            if (want) |x| {
                if (!isAs(x1, want)) return bad("restore-wrong", "{s} is '{s}' {o}, should be '{s}' {o}", .{ p, if (x1) |y| y.data else "(none)", if (x1) |y| y.mode else 0, x.data, x.mode });
            } else if (x1 != null and x1.?.kind == .file and !target.leftOut(p) and !first.leftOut(p)) return bad("restore-stays", "{s} is not in snapshot {d}, stays, and is not named", .{ p, id });
        }
        try m.checkBits(&s0, &s1, &target, null, told.loose.items);
        m.isBack(id);
        if (st.r % 5 == 0 and !hit and told.done.count() > 0) try m.checkWayBack(res.before_id, &s0, &s1);
        try m.prune(.{ .op = .prune, .r = 0 });
    }

    fn take(m: *Model, when: snapshots.When, rid: u64, st: Step) !?Snap {
        const w = m.w;
        const s0 = try w.scan("ws/src");
        const out0 = try w.scan("out");
        const ids0 = try w.ids();
        const lines = try w.logged("snapshot");
        arm(st);
        const got = w.take(when, rid);
        const killed = disk.dead;
        disk.disarm();
        try m.checkOutside(&out0);
        const s1 = try w.scan("ws/src");
        if (!sameTree(&s0, &s1)) return bad("take-changes", "taking a snapshot changed the folder", .{});
        if ((try w.ids()).len > ids0.len and try w.logged("snapshot") == lines) m.lacksLine();
        if (killed) {
            m.say("{t} {d}: killed at change {d}", .{ when, rid, st.at });
            try w.reopen();
            try m.checkNew(ids0, &s0);
            const there = try w.ids();
            return if (there.len > ids0.len) m.snaps.get(there[there.len - 1]) else null;
        }
        const x = got catch |e| {
            m.say("{t} {d}: {t}", .{ when, rid, e });
            return null;
        };
        if (x.refused != null) return null;
        try m.checkTake(x.id, &s1);
        try checkAsides(&s0, &s1);
        const sn = m.snaps.get(x.id).?;
        for (s1.keys()) |p| if (isTemp(p) and !sn.leftOut(p)) return bad("temporary-left", "{s} outlives a snapshot", .{p});
        m.say("{t} {d}: snapshot {d}, {d} files, {d} changed", .{ when, rid, x.id, x.files, x.changed });
        return sn;
    }

    /// The newest `keep` versions stay, each "after" with its "before".
    fn prune(m: *Model, st: Step) !void {
        const w = m.w;
        const s0 = try w.scan("ws/src");
        const ids0 = try w.ids();
        var were: std.ArrayList(Snap) = .empty;
        for (ids0) |id| try were.append(w.al(), try w.snap(id));
        arm(st);
        const got = w.store.prune(w.al(), &w.roles);
        const killed = disk.dead;
        disk.disarm();
        if (killed) try w.reopen();
        if (got) |x| {
            if (x.snapshots + x.objects > 0) m.say("clean-up: {d} snapshots, {d} copies", .{ x.snapshots, x.objects });
        } else |e| m.say("clean-up: {t}", .{e});
        const s1 = try w.scan("ws/src");
        if (!sameTree(&s0, &s1)) return bad("prune-changes", "the clean-up changed the folder", .{});
        try m.checkStore();
        const ids1 = try w.ids();
        if (ids0.len > 0 and (ids1.len == 0 or ids1[ids1.len - 1] != ids0[ids0.len - 1])) return bad("prune-newest", "the clean-up took the newest", .{});
        var n: usize = 0;
        var i = were.items.len;
        while (i > 0 and n < w.opts.keep) : (i -= 1) {
            const sn = were.items[i - 1];
            const idle = sn.own and (i == were.items.len or were.items[i].changed == 0);
            if (idle or sn.when != .hand and sn.changed == 0) continue;
            n += 1;
            if (std.mem.indexOfScalar(u64, ids1, sn.id) == null) return bad("prune-version", "the clean-up took version {d}, among the newest {d}", .{ sn.id, w.opts.keep });
            if (sn.when == .after) for (m.runs.items) |r| if (r.rid == sn.rid) if (r.before) |b| if (std.mem.indexOfScalar(u64, ids0, b.id) != null and std.mem.indexOfScalar(u64, ids1, b.id) == null) return bad("prune-before", "the clean-up took the before {d} of after {d}", .{ b.id, sn.id });
        }
    }

    /// One act of whoever is at work in the folder.
    fn edit(m: *Model, seed: u64) !void {
        const w = m.w;
        const a = w.al();
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        const p = m.pick[r.uintLessThan(usize, m.pick.len)];
        const q = m.pick[r.uintLessThan(usize, m.pick.len)];
        if (r.uintLessThan(u32, 9) == 0) return m.quietly(p, r);
        const what = r.uintLessThan(u32, 100);
        if (what < 45) {
            const data: []const u8 = switch (r.uintLessThan(u32, 16)) {
                0 => if (w.get(p)) |h| h[0 .. h.len / 2] else "",
                1 => try std.mem.concat(a, u8, &.{ w.get(p) orelse "", " more" }),
                2 => "same words",
                3 => try std.fmt.allocPrint(a, "big {x} {s}", .{ seed, &@as([90]u8, @splat('.')) }),
                4 => "",
                5, 6 => "w1",
                7 => "w2",
                else => try std.fmt.allocPrint(a, "words {x:0>16}", .{seed}),
            };
            (if (r.boolean()) w.put(p, data) else w.save(p, data)) catch return;
            m.say("write {s} '{s}'", .{ p, data });
        } else if (what < 60) {
            w.remove(p) catch return;
            m.say("rm {s}", .{p});
        } else if (what < 70) {
            if (std.ascii.startsWithIgnoreCase(q, p)) return;
            w.dir.rename(try w.inSrc(p), w.dir, try w.inSrc(q), t.io) catch return;
            m.say("mv {s} {s}", .{ p, q });
        } else if (what < 86) {
            const d = if (what < 82) p else ([_][]const u8{ "", "d", "d/e", "e", "s" })[r.uintLessThan(usize, 5)];
            const kind = try w.kindAt(d) orelse return;
            if (kind == .sym_link) return;
            const mode = if (kind == .directory) ([_]u16{ 0o755, 0o700, 0o555, 0o500, 0o775, 0o777 })[r.uintLessThan(usize, 6)] else ([_]u16{ 0o600, 0o644, 0o755, 0o444, 0o400, 0o640, 0o664, 0o604, 0o000 })[r.uintLessThan(usize, 9)];
            w.chmod(d, mode) catch return;
            m.say("chmod {o} '{s}'", .{ mode, d });
        } else if (what < 90) {
            w.remove(p) catch return;
            w.dir.createDirPath(t.io, try w.inSrc(p)) catch return;
            m.say("mkdir {s}", .{p});
        } else if (what < 96) {
            const to = ([_][]const u8{ "../../out/d", "../../out/a", "../../../out/d", "nowhere", "a", "../../out" })[r.uintLessThan(usize, 6)];
            w.remove(p) catch return;
            w.dir.symLink(t.io, to, try w.inSrc(p), .{}) catch return;
            m.say("ln -s {s} {s}", .{ to, p });
        } else {
            const from = if (r.boolean()) "out/a" else try w.inSrc(q);
            const st = w.dir.statFile(t.io, from, .{ .follow_symlinks = false }) catch return;
            if (st.kind != .file or std.mem.eql(u8, p, q)) return;
            w.remove(p) catch return;
            Io.Dir.hardLink(w.dir, from, w.dir, try w.inSrc(p), t.io, .{}) catch return;
            m.say("ln {s} {s}", .{ from, p });
        }
    }

    /// What changes a file, or nothing of it, without its size and time
    /// saying so.
    fn quietly(m: *Model, p: []const u8, r: std.Random) !void {
        const w = m.w;
        const at = try w.inSrc(p);
        const st = w.dir.statFile(t.io, at, .{ .follow_symlinks = false }) catch return;
        if (st.kind != .file) return;
        switch (r.uintLessThan(u32, 4)) {
            0, 1 => {
                w.dir.rename(try w.twinOf(p), w.dir, at, t.io) catch return;
                m.say("mv {s} here, of the same size and time", .{p});
            },
            2 => {
                w.dir.setFilePermissions(t.io, at, st.permissions, .{}) catch return;
                m.say("chmod {s} to what it is", .{p});
            },
            else => {
                Io.Dir.hardLink(w.dir, at, w.dir, "twins/link", t.io, .{}) catch return;
                w.dir.deleteFile(t.io, "twins/link") catch {};
                m.say("ln {s} outside, and rm that", .{p});
            },
        }
    }

    /// What `edit` did with the same number, by hand: the file is again as
    /// the run before this one found it.
    fn byHand(m: *Model, seed: u64) !void {
        if (m.runs.items.len < 2) return;
        const found = m.runs.items[m.runs.items.len - 2].before orelse return;
        var prng: std.Random.DefaultPrng = .init(seed);
        const p = m.pick[prng.random().uintLessThan(usize, m.pick.len)];
        const was = found.files.get(try m.w.low(p));
        (if (was) |x| m.w.save(p, x.data) else m.w.remove(p)) catch return;
        if (was) |x| m.w.chmod(p, x.mode) catch return;
        m.say("{s} as it was: '{s}'", .{ p, if (was) |x| x.data else "(none)" });
    }

    fn step(m: *Model, st: Step) !void {
        switch (st.op) {
            .edit => try m.edit(st.r),
            .back => try m.byHand(st.r),
            .begin => {
                if (m.openRun() != null) return;
                const rid = 100 + m.runs.items.len;
                const before = try m.take(.before, rid, st);
                try m.runs.append(m.w.al(), .{ .rid = rid, .before = before, .unsure = m.blind });
            },
            .end => {
                const r = m.openRun() orelse return;
                r.open = false;
                if (r.before == null) return;
                r.after = try m.take(.after, r.rid, st);
                try m.prune(.{ .op = .prune, .r = 0 });
            },
            .cut => {
                const r = m.openRun() orelse return;
                r.open = false;
                m.say("run {d} is cut off", .{r.rid});
                try m.w.reopen();
            },
            .undo => {
                if (m.openRun() != null or m.runs.items.len == 0) return;
                try m.undo(&m.runs.items[m.runs.items.len - 1 - @as(usize, @intCast(st.r % @min(m.runs.items.len, 4)))], st);
            },
            .restore => {
                if (m.openRun() != null) return;
                const got = try m.w.ids();
                if (got.len > 0) try m.restore(got[@intCast(st.r % got.len)], st);
            },
            .hand => _ = try m.take(.hand, 0, st),
            .prune => try m.prune(st),
            .reopen => try m.w.reopen(),
            .clock => disk.moveClock(@as(i96, @intCast(st.r % 5)) * std.time.ns_per_s),
        }
    }
};

const Sequence = struct {
    steps: []const Step,
    opts: Opts,
    pick: []const []const u8,

    /// `harm`: its steps can be killed or fail.
    fn random(a: Allocator, seed: u64, harm: bool) !Sequence {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var steps: std.ArrayList(Step) = .empty;
        for (0..r.intRangeAtMost(usize, 3, 12)) |_| switch (r.uintLessThan(u32, 100)) {
            0...39 => {
                try steps.append(a, .{ .op = .begin, .r = r.int(u64) });
                for (0..r.intRangeAtMost(usize, 1, 3)) |_| try steps.append(a, .{ .op = .edit, .r = r.int(u64) });
                if (r.uintLessThan(u32, 12) == 0) try steps.append(a, .{ .op = .hand, .r = r.int(u64) });
                try steps.append(a, .{ .op = if (r.uintLessThan(u32, 15) == 0) .cut else .end, .r = r.int(u64) });
            },
            40...52 => try steps.append(a, .{ .op = .edit, .r = r.int(u64) }),
            53...76 => try steps.append(a, .{ .op = .undo, .r = r.int(u64) }),
            77...82 => {
                // a run that takes back what the one before it did, and both
                // undone, that one first
                const same = r.int(u64);
                for ([_]Step{ .{ .op = .begin, .r = 1 }, .{ .op = .edit, .r = same }, .{ .op = .end, .r = 1 }, .{ .op = .begin, .r = 1 }, .{ .op = .back, .r = same } }) |s| try steps.append(a, s);
                if (r.boolean()) try steps.append(a, .{ .op = .edit, .r = r.int(u64) });
                for ([_]Step{ .{ .op = .end, .r = 1 }, .{ .op = .undo, .r = 1 }, .{ .op = .undo, .r = 12 } }) |s| try steps.append(a, s);
            },
            83...92 => try steps.append(a, .{ .op = .restore, .r = r.int(u64) }),
            else => try steps.append(a, .{ .op = ([_]Op{ .hand, .prune, .reopen, .clock })[r.uintLessThan(usize, 4)], .r = r.int(u64) }),
        };
        if (harm) for (steps.items) |*s| {
            const often: u32 = switch (s.op) {
                .undo, .restore => 50,
                .begin, .end, .hand, .prune => 12,
                else => continue,
            };
            if (r.uintLessThan(u32, 100) >= often) continue;
            s.how = switch (r.uintLessThan(u32, 10)) {
                0...5 => .kill,
                6...8 => .fail,
                else => .fails,
            };
            s.at = r.intRangeAtMost(usize, 1, 32);
            s.kind = r.enumValue(disk.Kind);
            s.part = r.uintLessThan(usize, 9);
        };
        const pick = try a.alloc([]const u8, r.intRangeAtMost(usize, 2, 6));
        const caps = r.uintLessThan(u32, 8) == 0;
        for (pick) |*x| x.* = if (caps) capitals[r.uintLessThan(usize, capitals.len)] else all_paths[r.uintLessThan(usize, all_paths.len)];
        var ends: [7]End = undefined;
        for (&ends) |*x| x.* = if (r.boolean()) .done else r.enumValue(End);
        const keep = ([_]u32{ 1, 2, 3, 5, 50, 50 })[r.uintLessThan(usize, 6)];
        const pause: i96 = if (r.boolean()) 10 else 0;
        const way: Way = if (r.uintLessThan(u32, 5) < 2) .usual else r.enumValue(Way);
        return .{
            .steps = steps.items,
            .pick = pick,
            .opts = .{
                .keep = keep,
                .pause = pause,
                // (which bits a file ends with that had the other spelling's place
                // is not the model's to say)
                .way = if (caps and way == .no_group) .usual else way,
                .ends = ends,
                .caps = caps,
            },
        };
    }

    fn play(q: Sequence, steps: []const Step, root: []const u8, aloud: bool) !void {
        var w: World = undefined;
        try w.init(root, q.opts);
        defer w.deinit();
        for ([_][]const u8{ "a", "b", "d/a", "d/e/c", "db", "db-wal" }) |p| try w.put(p, try std.fmt.allocPrint(w.al(), "first {s}", .{p}));
        for ([_][]const u8{ "a", "b", "d/a", "d/e/c", "db", "db-wal" }) |p| {
            const twin = try w.twinOf(p);
            try w.dir.writeFile(t.io, .{ .sub_path = twin, .data = try std.fmt.allocPrint(w.al(), "FIRST {s}", .{p}) });
            try w.dir.setTimestamps(t.io, twin, .{ .modify_timestamp = .{ .new = (try w.dir.statFile(t.io, try w.inSrc(p), .{})).mtime } });
        }
        try w.chmod("b", 0o600);
        // (its group may more than all others: where it can't be given that is
        // cut)
        try w.chmod("a", 0o640);
        var m: Model = .{ .w = &w, .pick = q.pick, .aloud = aloud };
        for (steps, 0..) |st, i| {
            if (aloud) std.debug.print("{d}. {t} {x} {t} {d} {t}\n", .{ i, st.op, st.r, st.how, st.at, st.kind });
            w.wait();
            try m.step(st);
        }
    }

    /// The steps it takes for the same promise to be broken.
    fn shrink(q: Sequence, a: Allocator, root: []const u8) ![]const Step {
        const want = broken;
        var now: std.ArrayList(Step) = .empty;
        try now.appendSlice(a, q.steps);
        var i: usize = now.items.len;
        while (i > 0) {
            i -= 1;
            const was = now.orderedRemove(i);
            if (q.breaks(now.items, root, want)) {
                i = now.items.len;
                continue;
            }
            try now.insert(a, i, was);
        }
        return now.items;
    }

    fn breaks(q: Sequence, steps: []const Step, root: []const u8, want: []const u8) bool {
        q.play(steps, root, false) catch |e| return e == error.Broken and std.mem.eql(u8, broken, want);
        return false;
    }
};

/// How much to play: `HARNESS_SNAPSHOT_MODEL` as "N" or "N,FIRST SEED".
const Long = struct { n: u64, from: u64 };
fn long(a: Allocator) !?Long {
    const text = t.environ.getAlloc(a, "HARNESS_SNAPSHOT_MODEL") catch return null;
    var it = std.mem.splitScalar(u8, text, ',');
    const n = try std.fmt.parseInt(u64, it.first(), 10);
    return .{ .n = n, .from = if (it.next()) |x| try std.fmt.parseInt(u64, x, 10) else 1 };
}

const posix = builtin.os.tag != .windows;

test "whatever_runs_undos_restores_and_kills_come_nothing_of_the_owner_s_is_lost" {
    // (it plays with permission bits and symbolic links)
    if (!posix) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "w" });
    disk.init(t.io);
    const more = try long(a);
    const q: Long = more orelse .{ .n = 200, .from = 1 };
    played = .initFill(0);
    var n_bad: usize = 0;
    var n: usize = 0;
    for (q.from..q.from + q.n) |seed| {
        n += 1;
        // every third without a kill or an error: then all goes back
        const s = try Sequence.random(a, seed, seed % 3 != 0);
        s.play(s.steps, root, false) catch |e| {
            n_bad += 1;
            if (e != error.Broken) {
                std.debug.print("seed {d}: {t}\n", .{ seed, e });
                return e;
            }
            const steps = try s.shrink(a, root);
            std.debug.print("\n=== seed {d}: {t}, keep {d}, {d} s between steps ===\n", .{ seed, s.opts.way, s.opts.keep, s.opts.pause });
            s.play(steps, root, true) catch {};
            std.debug.print("*** {s}\n", .{said});
            if (n_bad >= 5) break;
        };
    }
    if (more != null) {
        std.debug.print("\n{d} sequences from seed {d}:", .{ n, q.from });
        for (std.enums.values(Played)) |k| std.debug.print(" {d} {t};", .{ played.get(k), k });
        std.debug.print("\n", .{});
    }
    try t.expectEqual(0, n_bad);
}

/// Something else that acts in the folder while the store is at work there.
const Other = struct {
    const Act = enum { edit_a, edit_da, save_a, save_da, same_size, edit_made, save_made, same_made, make_gone, swap_d, swap_src, link_da, hard_link_da, move_d_out };
    const typed = "MINE, typed just now";
    var w: *World = undefined;
    var act: Act = .edit_a;
    var at: usize = 0;

    fn before(n: usize) bool {
        if (n != at) return false;
        // (a file's time goes in ticks of 4 ms there, and nobody types that
        // soon after the run's last write)
        if (builtin.os.tag == .linux) t.io.sleep(.fromMilliseconds(9), .awake) catch {};
        (switch (act) {
            .edit_a => w.put("a", typed),
            .edit_da => w.put("d/a", typed),
            .save_a => w.save("a", typed),
            .save_da => w.save("d/a", typed),
            .same_size => w.put("d/a", "RUN's d/a"),
            .edit_made => w.put("d/n", typed),
            .save_made => w.save("d/n", typed),
            .same_made => w.put("d/n", "RUN's d/n"),
            .make_gone => w.put("d/gone", typed),
            .swap_d => swap("ws/src/d", "../../out/d"),
            .swap_src => swap("ws/src", "../out"),
            .link_da => relink(false),
            .hard_link_da => relink(true),
            .move_d_out => w.dir.rename("ws/src/d", w.dir, "out/moved", t.io),
        }) catch return false;
        return true;
    }

    fn swap(p: []const u8, to: []const u8) !void {
        try w.dir.rename(p, w.dir, try std.fmt.allocPrint(w.al(), "{s}.aside", .{p}), t.io);
        try w.dir.symLink(t.io, to, p, .{});
    }

    fn relink(hard: bool) !void {
        try w.dir.deleteFile(t.io, "ws/src/d/a");
        if (hard) try Io.Dir.hardLink(w.dir, "out/d/a", w.dir, "ws/src/d/a", t.io, .{}) else try w.dir.symLink(t.io, "../../../out/d/a", "ws/src/d/a", .{});
    }
};

test "something_else_at_work_in_the_folder_loses_nothing_and_leads_nowhere_outside" {
    if (!posix) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const root = try std.fs.path.join(arena.allocator(), &.{ try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator()), "w" });
    disk.init(t.io);
    const every: usize = if (try long(arena.allocator()) != null) 1 else 17;
    var races: usize = 0;
    for ([_]enum { take, undo, restore }{ .take, .undo, .restore }) |what| for (std.enums.values(Way)) |way| for (std.enums.values(Other.Act), 0..) |act, k| {
        if (what == .take and way != .usual) continue;
        var n: usize = 1 + (k + 5 * @as(usize, @backingInt(way))) % every;
        while (true) : (n += every) {
            var w: World = undefined;
            try w.init(root, .{ .pause = if (n % 2 == 0) 10 else 0, .way = way });
            defer w.deinit();
            for ([_][]const u8{ "a", "d/a", "d/gone" }) |p| try w.put(p, try std.fmt.allocPrint(w.al(), "owner's {s}", .{p}));
            w.wait();
            _ = try w.take(.before, 1);
            w.wait();
            for ([_][]const u8{ "a", "d/a", "d/n" }) |p| try w.put(p, try std.fmt.allocPrint(w.al(), "run's {s}", .{p}));
            try w.remove("d/gone");
            w.wait();
            _ = try w.take(.after, 1);
            w.wait();
            // (a folder that takes no new file, and is not harness's to open)
            if (way == .not_ours) try w.chmod("d", 0o555);
            const out0 = try w.scan("out");
            Other.w = &w;
            Other.act = act;
            Other.at = n;
            disk.arm();
            disk.other = Other.before;
            // (each says what it could not do; here only the folder counts)
            switch (what) {
                .take => _ = w.take(.hand, 0) catch {},
                .undo => _ = w.undo(1) catch {},
                .restore => _ = w.restore(1) catch {},
            }
            const calls = disk.calls;
            const met = disk.met;
            disk.disarm();
            if (n > calls) break;
            if (met.len == 0) continue;
            races += 1;
            errdefer std.debug.print("{t}, {t}, {t} before call {d}: {s}\n", .{ what, way, act, n, met });
            const out1 = try w.scan("out");
            for (out0.keys(), out0.values()) |p, e| try t.expect(Model.eql(e, out1.get(p)));
            // (a folder that is moved out while harness has it open takes its
            // files along: no handle tells)
            for (out1.keys()) |p| try t.expect(out0.contains(p) or act == .move_d_out and std.mem.startsWith(u8, p, "moved"));
            const ws = try w.scan("ws");
            for (ws.keys()) |p| try t.expect(!isTemp(p));
            const typed = switch (act) {
                .same_size => "RUN's d/a",
                .same_made => "RUN's d/n",
                else => Other.typed,
            };
            var have = @backingInt(act) > @backingInt(Other.Act.make_gone);
            for (ws.values()) |e| have = have or std.mem.eql(u8, e.data, typed);
            for (try w.ids()) |id| for ((try w.snap(id)).files.values()) |x| {
                try t.expect(act == .hard_link_da or !std.mem.startsWith(u8, x.data, "outside"));
                have = have or std.mem.eql(u8, x.data, typed);
            };
            // what was typed is there, or in a snapshot; but for the one call
            // after the last look
            if (!have) for ([_][]const u8{ "rename ", "replace ", "unlink " }) |last| {
                if (std.mem.startsWith(u8, met, last)) break;
            } else return error.TypedAndLost;
        }
    };
    if (every == 1) std.debug.print("\n{d} races\n", .{races});
}

/// A look at the folder before each call the store makes.
const Look = struct {
    const secret = "the owner's secret words";
    var w: *World = undefined;
    var n: usize = 0;
    var seen: usize = 0;
    var why_buf: [200]u8 = undefined;
    var why: []const u8 = "";

    fn before(_: usize) bool {
        look() catch |e| {
            if (why.len == 0) why = @errorName(e);
        };
        return false;
    }

    /// The owner's words, or a part of them, are nobody else's, and neither
    /// is a folder that was not; one that was read-only is so to others.
    fn look() !void {
        n += 1;
        const s = try w.scan("ws/src");
        for (s.keys(), s.values()) |p, e| {
            const open = switch (e.kind) {
                .file => e.data.len > 0 and std.mem.startsWith(u8, secret, e.data) and e.mode & 0o077 != 0,
                .directory => std.mem.eql(u8, p, "priv") and e.mode & 0o077 != 0 or std.mem.eql(u8, p, "d") and e.mode & 0o077 != 0o055,
                else => false,
            };
            seen += @intFromBool(e.kind == .file and e.data.len > 0 and std.mem.startsWith(u8, secret, e.data));
            if (open and why.len == 0) why = std.fmt.bufPrint(&why_buf, "{s} has {o} at look {d}", .{ p, e.mode, n }) catch "";
        }
    }
};

test "at_no_call_is_a_private_file_or_folder_open_to_others" {
    if (!posix) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(t.allocator, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", std.heap.page_allocator), "w" });
    defer t.allocator.free(root);
    disk.init(t.io);
    for (std.enums.values(Way)) |way| for ([_]bool{ false, true }) |restore| {
        var w: World = undefined;
        try w.init(root, .{ .way = way });
        defer w.deinit();
        for ([_][]const u8{ "key", "gone", "priv/key", "d/key" }) |p| {
            try w.put(p, Look.secret);
            try w.chmod(p, 0o600);
        }
        try w.chmod("priv", 0o700);
        try w.chmod("d", 0o555);
        try w.put("team", "for the group too");
        try w.chmod("team", 0o640);
        _ = try w.take(.before, 1);
        // the run opens it all
        try w.put("team", "changed");
        try w.put("key", "open to all");
        try w.chmod("key", 0o644);
        try w.remove("gone");
        try w.remove("priv");
        try w.put("d/key", "open to all");
        try w.chmod("d/key", 0o666);
        _ = try w.take(.after, 1);
        Look.w = &w;
        Look.n = 0;
        Look.seen = 0;
        Look.why = "";
        disk.arm();
        disk.other = Look.before;
        const put_back = if (restore) (try w.restore(1)).written.len else (try w.undo(1)).folders[0].undone.len;
        disk.disarm();
        try Look.look();
        errdefer std.debug.print("{t}, {s}: {d} put back, {d} looks, {s}\n", .{ way, if (restore) "restore" else "undo", put_back, Look.n, Look.why });
        try t.expectEqualStrings("", Look.why);
        try t.expect(Look.n > 20 and Look.seen > 0);
        try t.expectEqual(@as(usize, if (way == .not_ours) 3 else 5), put_back);
        // another group than it was for may do what all may
        try t.expectEqual(@as(u16, if (way == .no_group) 0o600 else 0o640), (try w.scan("ws/src")).get("team").?.mode & 0o777);
    };
}
