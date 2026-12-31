//! Snapshots of workspace folders, and of a sandbox's home (`env:NAME`):
//! the one way harness keeps versions of the workspace. The store is
//! `snapshots/` in the data folder, where no file tool reaches:
//! `objects/ab/<sha256>` holds each content once, and `folders/<key>/<id>`
//! is one snapshot: a JSON header line, then a line a kept file
//! (`sha256 TAB size TAB exec TAB mtime TAB path TAB mode`, `exec` `x` or
//! `-`, `mtime` in nanoseconds, `mode` its permission bits in octal, not
//! there on Windows and in snapshots of before 0.5.2), a line a skipped
//! one (`- TAB why TAB path`) and a line a folder that files were looked
//! for in (`- TAB dir MODE TAB path/`: a skipped line to an older harness,
//! which no path matches), paths with `\`, tab, CR and LF escaped. The
//! folder's own mode is `mode` in the header. `key` is the first 16
//! hex digits of the SHA-256 of the folder's name (`/`, `work/shop`,
//! `env:box`; case folded where volumes ignore it); `id` counts up per
//! folder. One mutex: takes, restores and prunes never overlap.
const std = @import("std");
const builtin = @import("builtin");
const folders = @import("folders.zig");
const log_mod = @import("log.zig");
const rules = @import("rules.zig");
const gate = @import("gate.zig");
const util = @import("util.zig");
const jv = @import("jv.zig");
const masks_mod = @import("masks.zig");
const fileattrs = @import("fileattrs.zig");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const fold = builtin.os.tag == .macos or builtin.os.tag == .windows;
/// How the name begins that a file has while it is written back, beside
/// its place (`Store.writeBack`), followed by `beside_digits` hex digits.
const beside_prefix = ".harness-tmp-";
const beside_digits = 16;
const mac_lists = builtin.os.tag == .macos;
/// How the reason of a folder's line in a snapshot begins; its mode in
/// octal follows.
const folder_why = "dir ";
const has_exec = Io.File.Permissions.has_executable_bit;
const untouchedSince = fileattrs.untouchedSince;

/// Makes `dst`, a new file, share the blocks of `src`, a file open for
/// reading, where the file system can (`fclonefileat` on APFS, `FICLONE`
/// on btrfs and XFS, block cloning on ReFS and Dev Drives); false where it
/// can't, and then the store copies. The store hashes what `dst` holds and
/// names the object by that, so a helper never hashes. (By the open file,
/// never by its path: a path could lead through a link.)
pub const CloneFn = *const fn (io: Io, src: Io.File, dst: []const u8) anyerror!bool;

/// Whether `name` is one `Store.writeBeside` gives a file while it writes.
fn isBeside(name: []const u8) bool {
    if (name.len != beside_prefix.len + beside_digits or !std.mem.startsWith(u8, name, beside_prefix)) return false;
    for (name[beside_prefix.len..]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

/// This platform's clone helper, where one is built (clone.zig: FICLONE on
/// Linux, block cloning on Windows, fclonefileat on macOS); null: every
/// object is copied.
pub const platform_clone: ?CloneFn = @import("clone.zig").platform_from;

/// A `skip` pattern of the section for `folder` (inside the workspace):
/// it matches an entry in that folder by its name or by its path from it.
pub const Skip = struct { folder: []const u8, pattern: []const u8 };

/// The `skip` patterns that apply to a snapshot of `base` (a folder inside
/// the workspace): those of every section holding it or inside it.
pub fn skipsFor(f: folders.Folders, arena: std.mem.Allocator, base: []const u8) ![]const Skip {
    var out: std.ArrayList(Skip) = .empty;
    for (f.sections) |s| {
        if (s.skip.len == 0) continue;
        if (!folders.inFolder(base, s.folder) and !folders.inFolder(s.folder, base)) continue;
        for (s.skip) |p| try out.append(arena, .{ .folder = s.folder, .pattern = p });
    }
    return out.items;
}

/// What to snapshot.
pub const Source = struct {
    /// What the owner and the log call it: `/`, `work/shop`, `env:NAME`.
    name: []const u8,
    /// Its absolute path.
    path: []const u8,
    /// Its folder inside the workspace ("" for `/` and `env:NAME`), from
    /// which `skip` patterns are read.
    base: []const u8 = "",
    skip: []const Skip = &.{},
};

/// Why a snapshot was taken: before a run's first change of the folder,
/// when that run ended, by the owner (`/snapshot`, `harness snapshot take`,
/// before a restore), or by the agent's `snapshot` tool.
pub const When = enum { before, after, hand, tool };

/// Who took it: the run (its id, label and definition) and what started
/// it; a run's also the conversation it reports to, and a delegated run's
/// the run that delegated it (`parent`), whose snapshots these are.
pub const By = struct {
    rid: u64 = 0,
    run: []const u8 = "",
    agent: []const u8 = "",
    by: []const u8 = "owner",
    conversation: []const u8 = "",
    parent: u64 = 0,

    /// Its `parent` in the log's lines; null: it is no helper's.
    pub fn helperOf(b: By) ?u64 {
        return if (b.parent > 0) b.parent else null;
    }

    /// Its `conversation` in the log's lines; null: none.
    pub fn in(b: By) ?[]const u8 {
        return if (b.conversation.len > 0) b.conversation else null;
    }
};

pub const Take = struct {
    when: When,
    label: []const u8 = "",
    by: By = .{},
    /// A folder that isn't there is an error (by hand, the tool), not an
    /// empty snapshot (before and after a run).
    must_exist: bool = false,
    /// An undo or a restore takes it for itself (`Header.own`).
    own: bool = false,
};

pub const Taken = struct {
    id: u64 = 0,
    files: usize = 0,
    /// Files added, changed or removed since the folder's last snapshot.
    changed: usize = 0,
    /// Bytes of new objects it stored.
    bytes: u64 = 0,
    /// Why none was taken (the folder is too big).
    refused: ?[]const u8 = null,
};

/// One snapshot as `/snapshots` lists it.
pub const Info = struct {
    id: u64,
    time: i64,
    when: When,
    label: []const u8,
    run: []const u8,
    agent: []const u8,
    by: []const u8,
    files: usize,
    changed: usize,
};

/// What changed from the snapshot before (`before`; null: none) to one.
pub const Changes = struct {
    before: ?u64,
    added: []const []const u8,
    changed: []const []const u8,
    removed: []const []const u8,
};

/// `remove`: it was to be deleted (a file the run made, or one the
/// snapshot doesn't have), not put back.
pub const Failed = struct { path: []const u8, why: []const u8, remove: bool = false };

/// What a restore or an undo leaves as it is: there now, and not in the
/// snapshot it takes first (`skip`, too big, not readable), so nothing
/// would have what it wrote over.
pub const Stays = struct {
    /// The file (the database for its side files too), or the folder left
    /// out that it is in, with a `/` at its end.
    path: []const u8,
    why: []const u8,
    /// How many it stands for (a database with its side files as one).
    files: usize = 1,
};

pub const Restored = struct {
    /// The snapshot taken first: restoring it undoes this.
    before_id: u64,
    written: []const []const u8,
    deleted: []const []const u8,
    /// Files that could not be written or deleted, and why.
    failed: []const Failed,
    /// One of `failed` isn't as it was all the same: what stood in its place
    /// is gone, or it was begun.
    begun: bool = false,
    /// Files there now that the snapshot had left out (a `skip` pattern of
    /// then, a file too big then): they stay.
    left_out: usize = 0,
    kept: []const Stays = &.{},
    /// Why nothing was put back: the folder is gone and can't be made.
    refused: ?[]const u8 = null,
};

pub const Pruned = struct { snapshots: usize = 0, objects: usize = 0 };

/// What an undo did in one folder the run changed.
pub const UndoFolder = struct {
    /// The folder as the store names it (`/`, `notes`).
    name: []const u8,
    /// The snapshot taken before it wrote (restoring it takes the undo
    /// back); 0: nothing was put back, or begun.
    snapshot: u64 = 0,
    /// The files put back (old content, made again, or removed), from the
    /// workspace (`notes/a.md`).
    undone: []const []const u8 = &.{},
    /// Those of `undone` the run had made, so removed.
    removed: []const []const u8 = &.{},
    /// The files changed since the run, left as they are (a database is
    /// named for its side files too).
    left: []const []const u8 = &.{},
    /// The files the run put a symbolic link in the place of, or of the
    /// folder they were in (`Linked`), still there: left as they are.
    links: []const Linked = &.{},
    /// The run's "before", that a restore puts those files back from.
    before: u64 = 0,
    /// The files that are, without this run's change, what a run undone
    /// before had made of them (`Theirs`): as before that run now, and left so.
    theirs: []const Theirs = &.{},
    /// The files that could not be put back, and why.
    failed: []const Failed = &.{},
    kept: []const Stays = &.{},
    /// Why nothing in it was put back (a symbolic link, too big to
    /// snapshot first).
    refused: ?[]const u8 = null,
};

/// What a snapshot could not see (`Store.take_fails`).
pub const Unseen = enum { list, look };

/// A symbolic link where the run found a file (`file`), or a folder.
pub const Linked = struct { path: []const u8, file: bool };

/// A file a run changed or removed that an earlier run, `run`, undone
/// since, had made (`made`) or changed: it is as before that run.
pub const Theirs = struct { path: []const u8, run: u64, made: bool };

/// A run taken back before, whose changes no restore brought again, and
/// for each folder the newest snapshot it had when that undo began (the
/// first of them, where it took several): `seen`. Only what was snapshotted
/// by then can hold what the run had made; a "before" taken after the undo
/// holds the owner's own, whatever its words.
pub const UndoneRun = struct {
    run: u64,
    seen: []const Seen = &.{},

    pub const Seen = struct { folder: []const u8, id: u64 };

    /// The newest snapshot of `folder` at its undo; 0: none is known.
    fn at(u: UndoneRun, folder: []const u8) u64 {
        for (u.seen) |x| if (std.mem.eql(u8, x.folder, folder)) return x.id;
        return 0;
    }
};

/// A folder a run wrote in with no "after" snapshot of it, or not even a
/// "before".
pub const Cut = struct {
    name: []const u8,
    /// The "before": restoring it puts the whole folder back. 0: none.
    before: u64 = 0,
    /// When it was taken.
    time: i64 = 0,
    why: Why = .unknown,
    /// Its `/restore` is named, with the time in the owner's words; null:
    /// not known whether the run changed files there.
    way: ?[]const u8 = null,

    /// Why there is no "after"; the log knows it, not the store: harness
    /// stopped before, or it was refused or failed (and why), or the
    /// "before" was.
    pub const Why = union(enum) { unknown, stopped, refused: []const u8, no_before: []const u8 };
};

/// A folder a run that was cut off may have changed files in.
pub const Maybe = struct {
    name: []const u8,
    /// The run's "before" there; 0: none was taken.
    before: u64,
    /// Its `/restore` is named: files had changed, or all are gone, and no
    /// later snapshot's work goes back with them.
    way: bool,
    /// The folder isn't there now, or can't be read: whether it changed any
    /// is seen once it is.
    missing: bool = false,
};

/// A folder now, beside a snapshot of it (`Store.stands`): `empty` when
/// the snapshot's files are gone and no other is there; `missing` when
/// the folder isn't, or can't be read.
pub const Stands = enum { same, differ, empty, missing };

/// What `Store.undo` did.
pub const Undone = struct {
    /// Some snapshot of the run is kept.
    found: bool = false,
    /// The folders the run changed files in.
    folders: []const UndoFolder = &.{},
    /// Those of `cut` whose files were as the "before" has them when harness
    /// looked: what the run changed there isn't known all the same.
    same: []const Cut = &.{},
    /// The folders whose "before" is gone: too old to undo.
    pruned: []const []const u8 = &.{},
    /// Those that have a "before" and no "after": what the run changed
    /// isn't known.
    cut: []const Cut = &.{},
    /// The files (a database with its side files as one) already as
    /// before the run.
    already: usize = 0,
    /// An undo before this one put some of it back, or all.
    partly: bool = false,
    /// One did, and a restore since brought the run's changes again.
    once: bool = false,
};

/// The files that go with a database file: SQLite's write-ahead log, its
/// index and its rollback journal.
const side_suffixes = [_][]const u8{ "-wal", "-shm", "-journal" };

/// `mode`: its permission bits (`bitsOf`); null: not known (Windows, an
/// older snapshot), and then `exec` is all that is known of them.
const File = struct { path: []const u8, sha: [64]u8, size: u64, exec: bool, mtime: i128, mode: ?Bits = null };
const Skipped = struct { path: []const u8, why: []const u8 };
/// The permission bits of a file or folder: read, write and execute for
/// its owner, its group and all others (the low 9 bits of its mode).
const Bits = u16;
/// A folder a snapshot looked for files in, and its permission bits.
const Folder = struct { path: []const u8, mode: Bits };
/// The modes of a snapshot's folders, by path.
const Modes = std.StringHashMapUnmanaged(Bits);

fn bitsOf(st: Io.File.Stat) ?Bits {
    return if (has_exec) @intCast(st.permissions.toMode() & 0o777) else null;
}

fn execOf(st: Io.File.Stat) bool {
    return if (has_exec) st.permissions.toMode() & 0o111 != 0 else false;
}

/// A folder's permission bits with its setuid, setgid and sticky bits: no
/// snapshot keeps those, but where harness sets a folder's bits for a while
/// they stay as they are.
fn modeBits(st: Io.File.Stat) Bits {
    return if (has_exec) @intCast(st.permissions.toMode() & 0o7777) else 0;
}

/// `bits` with the executable bit an older snapshot has (`exec`): for all
/// who may read, or for none.
fn withExec(bits: Bits, exec: bool) Bits {
    return if (exec) bits | ((bits & 0o444) >> 2) else bits & ~@as(Bits, 0o111);
}

/// Whether two entries have the same permission bits, as far as both are
/// known: else by their executable bit.
fn sameBits(x_mode: ?Bits, x_exec: bool, y_mode: ?Bits, y_exec: bool) bool {
    if (x_mode) |x| if (y_mode) |y| return x == y;
    return x_exec == y_exec;
}
/// Whether a folder is there, and whether a drive is mounted at it.
const Place = enum { missing, plain, mounted };
const Header = struct {
    folder: []const u8 = "",
    time: i64 = 0,
    label: []const u8 = "",
    rid: u64 = 0,
    run: []const u8 = "",
    agent: []const u8 = "",
    by: []const u8 = "",
    conversation: []const u8 = "",
    parent: u64 = 0,
    when: When = .hand,
    files: usize = 0,
    changed: usize = 0,
    bytes: u64 = 0,
    /// null: an older snapshot, or a system that doesn't tell.
    place: ?Place = null,
    /// The folder's own permission bits; null: not known, or it wasn't there.
    mode: ?Bits = null,
    /// An undo or a restore took it for itself, and has changed nothing or
    /// was cut off (`Store.isWayBack`): with nothing changed at the next one
    /// either it is no version (`Store.surplus`).
    own: bool = false,
};
const Snap = struct {
    header: Header,
    files: []const File,
    skipped: []const Skipped,
    folders: []const Folder = &.{},

    /// Its folders' modes by path, the folder's own under "".
    fn modes(snap: Snap, arena: std.mem.Allocator) !Modes {
        var out: Modes = .empty;
        for (snap.folders) |d| try out.put(arena, d.path, d.mode);
        if (snap.header.mode) |m| try out.put(arena, "", m);
        return out;
    }
};

/// What `folder` names: `env:NAME`, an environment's home (error.NoSuchEnv
/// when the name can't be one); `/` the workspace; else a folder inside
/// it, read like a file path (error.OutsideWorkspace). Its skip patterns
/// come from `f`.
pub fn sourceFor(arena: std.mem.Allocator, io: Io, s: *const Store, workspace: []const u8, f: ?*const folders.Folders, folder: []const u8) !Source {
    if (std.mem.startsWith(u8, folder, "env:")) {
        const name = folder["env:".len..];
        if (s.env_root.len == 0 or !rules.envName(name)) return error.NoSuchEnv;
        return .{ .name = folder, .path = try std.fs.path.join(arena, &.{ s.env_root, name, "home" }) };
    }
    const rel = if (std.mem.eql(u8, folder, "/")) "" else (gate.confined(arena, io, workspace, folder) catch return error.OutsideWorkspace).rel;
    return .{
        .name = if (rel.len == 0) "/" else rel,
        .path = if (rel.len == 0) workspace else try std.fs.path.join(arena, &.{ workspace, try native(arena, rel) }),
        .base = rel,
        .skip = if (f) |fs| try skipsFor(fs.*, arena, rel) else &.{},
    };
}

/// Whether `folder`, which `sourceFor` took for one outside the workspace,
/// is a link in it that leads to nothing. For the owner alone: it tells what
/// is there outside.
pub fn leadsNowhere(arena: std.mem.Allocator, io: Io, workspace: []const u8, folder: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, folder, "/\\");
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    if (std.fs.path.isAbsolute(folder)) return false;
    const abs = std.fs.path.join(arena, &.{ workspace, native(arena, folder) catch return false }) catch return false;
    if (!isLink(io, abs)) return false;
    _ = Io.Dir.cwd().statFile(io, abs, .{}) catch |e| return notThere(e);
    return false;
}

/// The store's folder name for `name`: the first 16 hex digits of its
/// SHA-256, case folded where volumes ignore case.
pub fn folderKey(name: []const u8) [16]u8 {
    var h = Sha256.init(.{});
    if (fold) {
        for (name) |c| h.update(&.{std.ascii.toLower(c)});
    } else h.update(name);
    const d = h.finalResult();
    return std.fmt.bytesToHex(d[0..8].*, .lower);
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// `snapshots/` in the data folder.
    dir: []const u8,
    /// `state/env` in the data folder: `env:NAME` is `NAME/home` there (a
    /// sandbox's home, gap 2). "": no environments.
    env_root: []const u8 = "",
    log: ?*log_mod.Log = null,
    /// (a test's own stands in for a drive)
    place_of: *const fn (Io, []const u8, usize) ?Place = placeOf,
    /// Stored secrets, masked in labels before they are written.
    masks: ?*masks_mod.List = null,
    clone: ?CloneFn = platform_clone,
    /// Writes the next bytes of a file that is put back, at `at` in it (a
    /// test's own stands in for a full disk).
    write_out: *const fn (io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void = writeOut,
    /// Sets the bits of an open folder's mode (`modeBits`; a test's own
    /// stands in for a folder that isn't harness's to change).
    set_dir_bits: *const fn (io: Io, dir: Io.Dir, mode: Bits) anyerror!void = setDirBits,
    /// Gives a file that takes the place of another what that one had beside
    /// its content and bits; false: but for its group (a test's own stands
    /// in for a file that has what harness may not give).
    carry: fileattrs.Fn = fileattrs.carry,
    /// How a whole file takes the place of another: null, by a rename; on
    /// Windows by one that gives it what the old one had. (A test's own
    /// stands in for that where it fails.)
    replace: ?fileattrs.ReplaceFn = fileattrs.replace,
    /// Called while a snapshot is taken, with a folder's path before it is
    /// gone into and a file's before it is read (a test's own stands in for
    /// something else at work in the folder meanwhile).
    take_hook: ?*const fn (rel: []const u8) void = null,
    /// Whether, while a snapshot is taken, the entries of folder `rel` can't
    /// be read on (`list`), or entry `rel` can't be looked at (`look`): a
    /// test's own stands in for a disk that answers with an error.
    take_fails: ?*const fn (what: Unseen, rel: []const u8) bool = null,
    /// `[limits] snapshot_mb`: the objects all snapshots name, at most.
    total_mb: u32 = 5120,
    /// A folder with more files, or more bytes, gets no snapshot.
    max_files: u32 = 20_000,
    max_bytes: u64 = 1 << 30,
    /// Files larger than this are not kept (and named).
    max_file: u64 = 100 << 20,
    mutex: Io.Mutex = .init,
    /// Folders whose last snapshot was refused, and why (for /status).
    refused: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn deinit(s: *Store) void {
        var it = s.refused.iterator();
        while (it.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            s.gpa.free(e.value_ptr.*);
        }
        s.refused.deinit(s.gpa);
    }

    /// Takes a snapshot of `src`: see the file's comment and `Take`.
    pub fn take(s: *Store, arena: std.mem.Allocator, src: Source, opts: Take) !Taken {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.takeLocked(arena, src, opts);
    }

    fn takeLocked(s: *Store, arena: std.mem.Allocator, src: Source, opts: Take) !Taken {
        const time = util.nowSeconds(s.io);
        // the folder itself as it is, never what a link there points to
        if (isLink(s.io, src.path)) return error.LinkOnTheWay;
        const fdir = try s.folderDir(arena, src.name);
        const known = try s.ids(arena, fdir);
        const prev: ?Snap = if (known.len > 0) s.load(arena, fdir, known[known.len - 1]) catch null else null;
        // open, from the workspace down and through no link: all that is
        // looked at and read for the snapshot is reached from this handle
        const top: ?Io.Dir = s.openRoot(arena, src.name, src.path, null) catch |e| switch (@as(anyerror, e)) {
            error.OutOfMemory => return error.OutOfMemory,
            // (a link over it, and nothing where it leads: nothing to read)
            error.LinkOnTheWay => if (isGone(s.io, src.path)) null else return error.LinkOnTheWay,
            // not there, or a file is where it or a folder over it should be
            error.FileNotFound, error.NotAFolder, error.NotDir => null,
            else => return e,
        };
        defer if (top) |d| d.close(s.io);
        var found: Found = if (top) |d| try s.walk(arena, src, d) else .{ .missing = true };
        if (found.missing and opts.must_exist) return error.NoSuchFolder;
        if (found.refused) |why| {
            try s.setRefused(src.name, why);
            s.logLine(.{ .event = "snapshot skipped", .folder = src.name, .why = why, .when = opts.when, .rid = opts.by.rid, .parent = opts.by.helperOf(), .conversation = opts.by.in() });
            return .{ .refused = why };
        }
        var before: std.StringHashMapUnmanaged(File) = .empty;
        if (prev) |p| for (p.files) |pf| try before.put(arena, pf.path, pf);
        // a file whose size and time are as they were is not read again,
        // unless something was done to it since 2 s before the last snapshot
        // (file systems that keep times to 2 s, or a write in the same moment)
        const window: i128 = if (prev) |p| @as(i128, p.header.time - 2) * std.time.ns_per_s else 0;
        var files: std.ArrayList(File) = .empty;
        var bytes: u64 = 0;
        var changed: usize = 0;
        var reading: Reading = .{};
        defer reading.close(s.io);
        for (found.files.items) |ff| {
            const old = before.get(ff.path);
            if (old) |pf| if (pf.size == ff.size and pf.mtime == ff.mtime and ff.since < window and s.hasObject(arena, pf.sha, pf.size)) {
                try files.append(arena, .{ .path = ff.path, .sha = pf.sha, .size = ff.size, .exec = ff.exec, .mtime = ff.mtime, .mode = ff.mode });
                if (!sameBits(pf.mode, pf.exec, ff.mode, ff.exec)) changed += 1;
                continue;
            };
            const stored = s.storeAt(arena, top.?, &reading, ff.path) catch |e| switch (@as(anyerror, e)) {
                error.OutOfMemory, error.NoSpaceLeft, error.DiskQuota => return e,
                // gone or unreadable since the walk: not kept, and named
                else => {
                    try found.skipped.append(arena, .{ .path = ff.path, .why = "unreadable" });
                    continue;
                },
            };
            const is: File = .{ .path = ff.path, .sha = stored.sha, .size = stored.size, .exec = execOf(stored.st), .mtime = stored.st.mtime.nanoseconds, .mode = bitsOf(stored.st) };
            try files.append(arena, is);
            bytes += stored.new_bytes;
            if (!sameFile(old, is)) changed += 1;
        }
        if (prev) |p| {
            var now: std.StringHashMapUnmanaged(void) = .empty;
            for (files.items) |nf| try now.put(arena, nf.path, {});
            for (p.files) |pf| if (!now.contains(pf.path)) {
                changed += 1;
            };
        }
        std.mem.sort(File, files.items, {}, struct {
            fn lt(_: void, x: File, y: File) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.lt);
        std.mem.sort(Skipped, found.skipped.items, {}, struct {
            fn lt(_: void, x: Skipped, y: Skipped) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.lt);
        const id = if (known.len > 0) known[known.len - 1] + 1 else 1;
        // a label is typed by the owner or the model: no secret value in it
        const short = util.cut(opts.label, 200);
        const label = if (s.masks) |m| m.scrubAlloc(arena, short) catch short else short;
        var out: std.ArrayList(u8) = .empty;
        try writeHeader(&out, arena, .{ .folder = src.name, .time = time, .label = label, .rid = opts.by.rid, .run = opts.by.run, .agent = opts.by.agent, .by = opts.by.by, .conversation = opts.by.conversation, .parent = opts.by.parent, .when = opts.when, .files = files.items.len, .changed = changed, .bytes = bytes, .place = if (found.missing) .missing else s.place_of(s.io, src.path, depth(src.name)), .mode = found.mode, .own = opts.own });
        for (files.items) |nf| {
            try out.print(arena, "{s}\t{d}\t{s}\t{d}\t", .{ &nf.sha, nf.size, if (nf.exec) "x" else "-", nf.mtime });
            try util.escapeField(&out, arena, nf.path);
            if (nf.mode) |m| try out.print(arena, "\t{o}", .{m});
            try out.append(arena, '\n');
        }
        for (found.folders.items) |d| {
            try out.print(arena, "-\t" ++ folder_why ++ "{o}\t", .{d.mode});
            try util.escapeField(&out, arena, d.path);
            try out.appendSlice(arena, "/\n");
        }
        for (found.skipped.items) |sk| {
            try out.print(arena, "-\t{s}\t", .{sk.why});
            try util.escapeField(&out, arena, sk.path);
            try out.append(arena, '\n');
        }
        // written whole under another name, then renamed: never half a snapshot
        try Io.Dir.cwd().createDirPath(s.io, fdir);
        const tmp = try std.fmt.allocPrint(arena, "{s}{c}.tmp-{d}", .{ fdir, std.fs.path.sep, id });
        const final = try std.fmt.allocPrint(arena, "{s}{c}{d}", .{ fdir, std.fs.path.sep, id });
        try Io.Dir.cwd().writeFile(s.io, .{ .sub_path = tmp, .data = out.items, .flags = .{ .permissions = util.private_file } });
        try Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), final, s.io);
        s.clearRefused(src.name);
        s.logLine(.{ .event = "snapshot", .folder = src.name, .id = id, .when = opts.when, .label = label, .files = files.items.len, .changed = changed, .bytes = bytes, .rid = opts.by.rid, .agent = opts.by.agent, .by = opts.by.by, .parent = opts.by.helperOf(), .conversation = opts.by.in() });
        return .{ .id = id, .files = files.items.len, .changed = changed, .bytes = bytes };
    }

    /// The snapshots of `name`, oldest first.
    pub fn list(s: *Store, arena: std.mem.Allocator, name: []const u8) ![]const Info {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, name);
        const known = try s.ids(arena, fdir);
        var out: std.ArrayList(Info) = .empty;
        for (known) |id| {
            const h = s.header(arena, fdir, id) catch continue;
            try out.append(arena, .{ .id = id, .time = h.time, .when = h.when, .label = h.label, .run = h.run, .agent = h.agent, .by = h.by, .files = h.files, .changed = h.changed });
        }
        return out.items;
    }

    /// The folders that have snapshots, by name.
    pub fn names(s: *Store, arena: std.mem.Allocator) ![]const []const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: std.ArrayList([]const u8) = .empty;
        const root = try std.fs.path.join(arena, &.{ s.dir, "folders" });
        var d = Io.Dir.cwd().openDir(s.io, root, .{ .iterate = true }) catch return out.items;
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .directory) continue;
            const fdir = try std.fs.path.join(arena, &.{ root, e.name });
            const known = try s.ids(arena, fdir);
            if (known.len == 0) continue;
            const h = s.header(arena, fdir, known[known.len - 1]) catch continue;
            try out.append(arena, h.folder);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        return out.items;
    }

    /// What changed from the snapshot before `id` to `id`.
    pub fn changes(s: *Store, arena: std.mem.Allocator, name: []const u8, id: u64) !Changes {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, name);
        const now = try s.load(arena, fdir, id);
        var before: ?u64 = null;
        for (try s.ids(arena, fdir)) |k| {
            if (k < id) before = k;
        }
        const old: []const File = if (before) |b| (try s.load(arena, fdir, b)).files else &.{};
        return changesBetween(arena, before, old, now.files);
    }

    /// What changed from snapshot `from` of `name` to its snapshot `to`
    /// (`before` is `from`): a run's changes, from its "before" and
    /// "after".
    pub fn diff(s: *Store, arena: std.mem.Allocator, name: []const u8, from: u64, to: u64) !Changes {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, name);
        const old = try s.load(arena, fdir, from);
        const now = try s.load(arena, fdir, to);
        return changesBetween(arena, from, old.files, now.files);
    }

    /// Those of `rels` (paths inside `name`'s folder) its snapshot `id`
    /// doesn't hold: left out by skip, in a `.git`, too big, not readable.
    pub fn lacks(s: *Store, arena: std.mem.Allocator, name: []const u8, id: u64, rels: []const []const u8) ![]const []const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const snap = try s.load(arena, try s.folderDir(arena, name), id);
        var held: std.StringHashMapUnmanaged(void) = .empty;
        for (snap.files) |sf| try held.put(arena, sf.path, {});
        var out: std.ArrayList([]const u8) = .empty;
        for (rels) |rel| if (!held.contains(try relOf(arena, rel))) try out.append(arena, rel);
        return out.items;
    }

    /// The snapshots of `name`, oldest first, that have a file at `rel` in
    /// its folder, or files in a folder of that path.
    pub fn having(s: *Store, arena: std.mem.Allocator, name: []const u8, rel: []const u8) ![]const u64 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, name);
        var out: std.ArrayList(u64) = .empty;
        for (try s.ids(arena, fdir)) |id| {
            // (a damaged one is passed over: it has nothing to give back)
            const snap = s.load(arena, fdir, id) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
            const has = for (snap.files) |x| {
                if (std.mem.startsWith(u8, x.path, rel) and (x.path.len == rel.len or x.path[rel.len] == '/')) break true;
            } else false;
            if (has) try out.append(arena, id);
        }
        return out.items;
    }

    /// Why snapshot `id` of `src` has nothing at `rel`, in words; "": that
    /// isn't known. `later`: a newer one has it.
    pub fn whyLacks(s: *Store, arena: std.mem.Allocator, src: Source, id: u64, rel: []const u8, later: bool) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const snap = s.load(arena, try s.folderDir(arena, src.name), id) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
        const m = try mapsOf(arena, &.{}, snap.skipped);
        if (m.out(rel)) |at| return s.whyOut(arena, m.skipped.get(at).?, "");
        const abs = try std.fs.path.join(arena, &.{ src.path, try native(arena, rel) });
        const st: ?Io.File.Stat = Io.Dir.cwd().statFile(s.io, abs, .{ .follow_symlinks = false }) catch null;
        // (which folders were there isn't kept on Windows: of one there now
        // it isn't known whether it was empty then or made later)
        if (has_exec) {
            if ((try snap.modes(arena)).contains(rel)) return "it had no file to keep";
        } else if (st) |x| if (x.kind == .directory) return "";
        if (later) return "it was made later";
        if (st == null) return "it was not there then";
        // (found by another spelling than its own: it may well have it)
        var looks: Looks = .{};
        return if (try s.spelled(arena, &looks, src.path, rel)) "it was made later" else "";
    }

    /// Takes back run `rid`'s changes file by file, from its "before" and
    /// "after" snapshot of each folder (a helper's "before" names the run
    /// as its `parent`). A file now as the run left it gets its old
    /// content and executable bit back (removed if the run made it, made
    /// again if the run removed it); one now as before the run needs
    /// nothing; one changed since is left and named. A database's `-wal`,
    /// `-shm` and `-journal` files go with it, and are left with it. Before
    /// it writes in a folder it snapshots it (by the owner), so a restore
    /// of that snapshot takes the undo back; it never writes through a
    /// symbolic link. `workspace` holds the folders; `f` gives their skip
    /// patterns for that snapshot.
    pub fn undo(s: *Store, arena: std.mem.Allocator, rid: u64, workspace: []const u8, f: ?*const folders.Folders) !Undone {
        return s.undoIn(arena, rid, workspace, f, null, &.{});
    }

    /// `undo`, of a run undone whole before when `only` is given: in these
    /// folders, which a restore put back to what the run left; in all others
    /// it is undone (`already`), whatever other undos did with its files.
    /// `undone_runs`: the runs taken back before, whose changes no restore
    /// brought again (the log knows them). What one of them had made of a
    /// file is no part of this run's "before": such a file goes back to what
    /// it was before that run, or is left when it is so already
    /// (`UndoFolder.theirs`). One counts in a folder only when its undo came
    /// after this run's "before" there was taken (`UndoneRun.seen`): undone
    /// earlier, its doing was gone by then, and what this run found is the
    /// owner's or another run's, also with the same words.
    pub fn undoIn(s: *Store, arena: std.mem.Allocator, rid: u64, workspace: []const u8, f: ?*const folders.Folders, only: ?[]const []const u8, undone_runs: []const UndoneRun) !Undone {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const table = try s.headsLocked(arena);
        const pairs = try pairsIn(arena, table, rid);
        var out: Undone = .{ .found = pairs.len > 0 };
        var done: std.ArrayList(UndoFolder) = .empty;
        var pruned: std.ArrayList([]const u8) = .empty;
        var cut: std.ArrayList(Cut) = .empty;
        var seen: std.ArrayList([]const u8) = .empty;
        var into: std.ArrayList([]const u8) = .empty;
        var line: UndoLine = .{ .run = rid };
        var undone: usize = 0;
        var left: usize = 0;
        var links: usize = 0;
        var theirs: usize = 0;
        var kept: usize = 0;
        var failed: usize = 0;
        var unremoved: usize = 0;
        var refused: usize = 0;
        var why: std.ArrayList(u8) = .empty;
        // From the first folder that is written in on no error ends this:
        // what was done has to be told. So the lists have their room now,
        // and a folder that can't be undone for an error is `refused`.
        inline for (.{ &done, &pruned, &cut, &seen, &into }) |l| try l.ensureTotalCapacity(arena, pairs.len);
        for (pairs) |p| {
            if (only) |those| if (p.after != null and !holds(those, p.name)) {
                if (p.changed == 0) continue;
                out.already += p.changed;
                done.appendAssumeCapacity(.{ .name = p.name });
                seen.appendAssumeCapacity(p.name);
                continue;
            };
            var as_before: usize = 0;
            var uf = switch (s.undoPair(arena, table, rid, workspace, f, p, undone_runs, &as_before) catch |e| Pairs{ .undone = .{ .name = p.name, .refused = whyNot(e) } }) {
                .nothing => {
                    out.already += as_before;
                    continue;
                },
                .cut => |x| {
                    cut.appendAssumeCapacity(x);
                    seen.appendAssumeCapacity(p.name);
                    continue;
                },
                .pruned => {
                    pruned.appendAssumeCapacity(p.name);
                    seen.appendAssumeCapacity(p.name);
                    continue;
                },
                .undone => |x| x,
            };
            out.already += as_before;
            uf.before = p.before orelse 0;
            undone += uf.undone.len;
            theirs += uf.theirs.len;
            if (uf.undone.len > 0) into.appendAssumeCapacity(p.name);
            left += uf.left.len;
            links += uf.links.len;
            if (uf.links.len > 0) notUndone(&why, arena, p.name, if (uf.links.len == 1) "1 is a link now" else std.fmt.allocPrint(arena, "{d} are links now", .{uf.links.len}) catch "some are links now");
            kept += keptFiles(uf.kept);
            failed += uf.failed.len;
            for (uf.failed) |x| unremoved += @intFromBool(x.remove);
            if (uf.refused) |w| {
                refused += 1;
                notUndone(&why, arena, p.name, w);
            }
            done.appendAssumeCapacity(uf);
            seen.appendAssumeCapacity(p.name);
        }
        out.folders = done.items;
        out.pruned = pruned.items;
        out.cut = cut.items;
        // (why there is no "after" is not known here: `Cut.why`)
        for (pruned.items) |n| notUndone(&why, arena, n, "its snapshots were pruned");
        for (cut.items) |x| notUndone(&why, arena, x.name, "no snapshot was taken after the run");
        const where = if (into.items.len > 0) into.items else seen.items;
        if (where.len > 0) line.folders = std.mem.join(arena, ", ", where) catch where[0];
        for ([_]*?usize{ &line.undone, &line.left, &line.links, &line.kept, &line.already, &line.theirs, &line.failed, &line.unremoved, &line.refused }, [_]usize{ undone, left, links, kept, out.already, theirs, failed, unremoved, refused }) |to, n| {
            if (n > 0) to.* = n;
        }
        if (why.items.len > 0) line.why = why.items;
        if (out.found) s.logLine(line);
        return out;
    }

    /// An undo's line in the log; what is 0 or empty isn't in it.
    const UndoLine = struct {
        event: []const u8 = "undo",
        run: u64,
        /// Those files were put back in; with none put back, all the run
        /// may have changed files in.
        folders: ?[]const u8 = null,
        /// The files put back; those changed since; those that are links
        /// now (`UndoFolder.links`, in `why` too); those left because no
        /// snapshot holds what is there now (`UndoFolder.kept`); those that
        /// were as before the run already; those that couldn't be put back.
        undone: ?usize = null,
        left: ?usize = null,
        links: ?usize = null,
        kept: ?usize = null,
        already: ?usize = null,
        /// Those left as they are because a run undone before had made them
        /// what this run found (`UndoFolder.theirs`).
        theirs: ?usize = null,
        failed: ?usize = null,
        /// Those of `failed` that were to be removed, not put back.
        unremoved: ?usize = null,
        /// The folders harness undid nothing in though it could be tried
        /// again (`UndoFolder.refused`).
        refused: ?usize = null,
        /// The folders nothing was undone in, or not all, each with
        /// harness's reason.
        why: ?[]const u8 = null,

        pub const leave_out_null = {};
    };

    fn holds(all: []const []const u8, name: []const u8) bool {
        for (all) |x| if (std.mem.eql(u8, x, name)) return true;
        return false;
    }

    /// (for the log's line alone, so what there is no room for is left out)
    fn notUndone(why: *std.ArrayList(u8), arena: std.mem.Allocator, name: []const u8, reason: []const u8) void {
        why.print(arena, "{s}{s}: {s}", .{ if (why.items.len > 0) "; " else "", if (std.mem.eql(u8, name, "/")) "the workspace" else name, reason }) catch {};
    }

    /// What came of one folder of the run: `nothing` was changed there, or
    /// a snapshot of it is missing (`cut`: the "after").
    const Pairs = union(enum) { nothing, cut: Cut, pruned, undone: UndoFolder };

    /// The undo of the run's pair `p`. An error: nothing was changed.
    fn undoPair(s: *Store, arena: std.mem.Allocator, table: []const Heads, rid: u64, workspace: []const u8, f: ?*const folders.Folders, p: Pair, undone_runs: []const UndoneRun, already: *usize) !Pairs {
        const fdir = try s.folderDir(arena, p.name);
        // (none: gone since its header was read, or never there)
        var two: [2]?Snap = .{ null, null };
        for ([_]?u64{ p.before, p.after }, &two) |which, *to| to.* = s.load(arena, fdir, which orelse continue) catch |e| switch (@as(anyerror, e)) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSuchSnapshot => null,
            else => return .{ .undone = .{ .name = p.name, .refused = "its snapshots can't be read" } },
        };
        const b, const af = two;
        if (b != null and p.after == null) return .{ .cut = .{ .name = p.name, .before = p.before.?, .time = b.?.header.time } };
        if (b == null or af == null) return .pruned;
        // the runs undone before that ended in this folder before this one
        // began, and were undone after it had begun
        var earlier: std.ArrayList(Earlier) = .empty;
        for (undone_runs) |u| if (u.run != rid and u.at(p.name) >= p.before.?) for (try pairsIn(arena, table, u.run)) |q| {
            if (!std.mem.eql(u8, q.name, p.name)) continue;
            const q_after = q.after orelse continue;
            if (q_after <= p.before.?) try earlier.append(arena, .{ .run = u.run, .before = q.before orelse continue, .after = q_after });
        };
        std.mem.sort(Earlier, earlier.items, {}, struct {
            fn lt(_: void, x: Earlier, y: Earlier) bool {
                return x.after > y.after;
            }
        }.lt);
        return if (try s.undoFolder(arena, rid, workspace, f, p.name, b.?, af.?, already, earlier.items)) |uf| .{ .undone = uf } else .nothing;
    }

    /// The undo of one folder the run snapshotted; null when the run
    /// changed no file in it. An error: nothing was changed there. From the
    /// first file that is on its way back all that goes wrong is told in
    /// what it returns.
    fn undoFolder(s: *Store, arena: std.mem.Allocator, rid: u64, workspace: []const u8, f: ?*const folders.Folders, name: []const u8, b: Snap, af: Snap, already: *usize, earlier: []Earlier) !?UndoFolder {
        const ch = try changesBetween(arena, null, b.files, af.files);
        if (ch.added.len + ch.changed.len + ch.removed.len == 0) return null;
        const base = if (std.mem.eql(u8, name, "/")) "" else name;
        const root = if (base.len == 0) workspace else try std.fs.path.join(arena, &.{ workspace, try native(arena, base) });
        var res: UndoFolder = .{ .name = name };
        // the folder itself as it is, never what a link there points to
        if (isLink(s.io, root)) {
            res.refused = "it is a symbolic link";
            return res;
        }
        // a drive mounted during the run: its files are not the run's
        if (s.mountedSince(b, root)) {
            res.refused = "it was not mounted before the run";
            return res;
        }
        // one that is gone: written back they would lie where it is mounted
        if (b.header.place == .mounted) if (s.place_of(s.io, root, depth(name))) |x| if (x != .mounted) {
            res.refused = "it is not mounted now";
            return res;
        };
        var was: std.StringHashMapUnmanaged(File) = .empty;
        for (b.files) |x| try was.put(arena, x.path, x);
        var is: std.StringHashMapUnmanaged(File) = .empty;
        for (af.files) |x| try is.put(arena, x.path, x);
        // What the "before" had left out (a link then, a file it could not
        // read, one over the size) may be in the "after" as if the run had
        // made it. What the run did there isn't known: it stays, and is
        // named, and with it its whole group (below).
        const was_all = try mapsOf(arena, b.files, b.skipped);
        const is_all = try mapsOf(arena, af.files, af.skipped);
        var kept: KeptNames = .empty;
        // each changed file, or a database with its side files, is one group:
        // also where a snapshot only names the database as left out
        var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        for ([_][]const []const u8{ ch.added, ch.changed, ch.removed }) |paths| for (paths) |p| try keys.put(arena, groupOf(p, &was_all, &is_all), {});
        var cur: Looks = .{};
        const Write = struct { key: []const u8, path: []const u8, from: ?File, shown: []const u8 };
        var writes: std.ArrayList(Write) = .empty;
        var left: std.ArrayList([]const u8) = .empty;
        var links: std.ArrayList(Linked) = .empty;
        var theirs: std.ArrayList(Theirs) = .empty;
        const fdir = try s.folderDir(arena, name);
        const out_after = try mapsOf(arena, &.{}, af.skipped);
        for (keys.keys()) |key| {
            var members: std.ArrayList([]const u8) = .empty;
            try members.append(arena, key);
            // a file's side files: those either snapshot has, or there now
            if (was_all.has(key) or is_all.has(key)) for (side_suffixes) |sfx| {
                const side = try std.mem.concat(arena, u8, &.{ key, sfx });
                if (was.contains(side) or is.contains(side) or try s.nowCached(arena, &cur, root, side) != .absent) try members.append(arena, side);
            };
            // A member that stands there and that the "before" had left out
            // (itself, or a folder it is in): nothing of the group is written
            // or removed, as a restore does it. A database never goes back
            // without its side files, nor they without it.
            const unknown: ?[]const u8 = for (members.items) |m| {
                if (was.contains(m) or was_all.out(m) == null) continue;
                if (try s.nowCached(arena, &cur, root, m) != .absent) break m;
            } else null;
            if (unknown) |m| {
                const at = was_all.out(m).?;
                const why = "not in the snapshot taken before the run";
                if (at.len < m.len) {
                    try keptAdd(arena, &kept, try std.fmt.allocPrint(arena, "{s}/", .{try shownPath(arena, base, at)}), why);
                } else try keptAdd(arena, &kept, try shownPath(arena, base, key), if (std.mem.eql(u8, m, key)) why else try std.fmt.allocPrint(arena, "its {s} is " ++ why, .{std.fs.path.basenamePosix(m)}));
                continue;
            }
            var as_left = true;
            var as_before = true;
            for (members.items) |m| {
                if (!try s.standsAs(arena, &cur, root, m, &is)) as_left = false;
                if (!try s.standsAs(arena, &cur, root, m, &was)) as_before = false;
            }
            if (as_before) {
                already.* += 1;
                continue;
            }
            // without what runs undone before had made of it: what it goes
            // back to, and when it is that already it stays
            var based: std.StringHashMapUnmanaged(File) = .empty;
            var by: ?Based = null;
            // the members that stay for that: they are as an undone run found
            // them, and not as this one did
            var as_found: std.ArrayList(Theirs) = .empty;
            for (members.items) |m| {
                const from = try s.baseOf(arena, fdir, earlier, m, was.get(m));
                if (by == null) by = from;
                if (from) |x| if (sameFile(x.file, is.get(m))) try as_found.append(arena, .{ .path = try shownPath(arena, base, m), .run = x.run, .made = x.file == null });
                if (if (from) |x| x.file else was.get(m)) |file| try based.put(arena, m, file);
            }
            if (by) |from| {
                var as_based = true;
                for (members.items) |m| {
                    if (!try s.standsAs(arena, &cur, root, m, &based)) as_based = false;
                }
                if (as_based) {
                    try theirs.append(arena, .{ .path = try shownPath(arena, base, key), .run = from.run, .made = from.file == null });
                    continue;
                }
            }
            if (!as_left) {
                const link = for (members.items) |m| {
                    if (was.contains(m) and !is.contains(m)) if (s.linkFor(arena, root, m, &out_after)) |x| break x;
                } else null;
                if (link) |x| {
                    const shown = try shownPath(arena, base, x.path);
                    const known = for (links.items) |y| {
                        if (std.mem.eql(u8, y.path, shown)) break true;
                    } else false;
                    if (!known) try links.append(arena, .{ .path = shown, .file = x.file });
                    // (a database stays as it is for its side file's link)
                    if (x.file and !std.mem.eql(u8, x.path, key)) try keptAdd(arena, &kept, try shownPath(arena, base, key), try std.fmt.allocPrint(arena, "its {s} is a link now", .{std.fs.path.basenamePosix(x.path)}));
                } else try left.append(arena, try shownPath(arena, base, key));
                continue;
            }
            try theirs.appendSlice(arena, as_found.items);
            for (members.items) |m| if (!sameFile(based.get(m), is.get(m))) try writes.append(arena, .{ .key = key, .path = m, .from = based.get(m), .shown = try shownPath(arena, base, m) });
        }
        res.left = try sorted(arena, left.items);
        std.mem.sort(Theirs, theirs.items, {}, struct {
            fn lt(_: void, x: Theirs, y: Theirs) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.lt);
        res.theirs = theirs.items;
        std.mem.sort(Linked, links.items, {}, struct {
            fn lt(_: void, x: Linked, y: Linked) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.lt);
        res.links = links.items;
        res.kept = try keptList(arena, &kept);
        if (writes.items.len == 0) return res;
        const n_left = left.items.len;
        // snapshotted first, so a restore of it takes the undo back
        const src: Source = .{ .name = name, .path = root, .base = base, .skip = if (f) |fs| try skipsFor(fs.*, arena, base) else &.{} };
        const first = s.takeLocked(arena, src, .{ .when = .hand, .label = try std.fmt.allocPrint(arena, "before undoing run {d}", .{rid}), .own = true }) catch |e| {
            res.refused = whyNot(e);
            return res;
        };
        if (first.refused) |why| {
            res.refused = try std.fmt.allocPrint(arena, "it is {s}, so the undo could not be taken back", .{why});
            return res;
        }
        // what that one leaves out since (`skip`, grown too big) stays: a
        // restore of it could not bring it back
        const now = try s.load(arena, try s.folderDir(arena, name), first.id);
        const safe = try mapsOf(arena, now.files, now.skipped);
        var stay: std.StringHashMapUnmanaged(void) = .empty;
        for (writes.items) |w| {
            // (one the run took away isn't there: a look may find another,
            // whose name differs in its capitals)
            if (is.get(w.path) == null) continue;
            if (stay.contains(w.key) or safe.files.contains(w.path) or try s.thereNow(arena, root, w.path, null) == .none) continue;
            try stay.put(arena, w.key, {});
            try s.keepAsIs(arena, &kept, base, w.key, w.path, &safe);
        }
        res.kept = try keptList(arena, &kept);
        var n: usize = 0;
        for (writes.items) |w| if (!stay.contains(w.key)) {
            writes.items[n] = w;
            n += 1;
        };
        writes.shrinkRetainingCapacity(n);
        if (n == 0) return res;
        // (room for all there will be to tell: see above)
        var undone: std.ArrayList([]const u8) = .empty;
        var removed: std.ArrayList([]const u8) = .empty;
        var failed: std.ArrayList(Failed) = .empty;
        var back: std.ArrayList([]const u8) = .empty;
        inline for (.{ &undone, &removed, &back }) |l| try l.ensureTotalCapacity(arena, n);
        try left.ensureUnusedCapacity(arena, n);
        try failed.ensureTotalCapacity(arena, 2 * n + 1);
        for (writes.items) |w| if (w.from != null) back.appendAssumeCapacity(w.path);
        // the folder itself, open: all that is taken away, made or written
        // is reached from it (with the folder gone it is made again)
        var made: Back = .{ .modes = try b.modes(arena), .stood = &safe, .stood_at = now.header.time };
        try made.roomFor(arena, n);
        for (writes.items) |w| made.goes.putAssumeCapacity(w.path, w.from);
        const gone = isGone(s.io, root);
        var top = s.openRoot(arena, name, root, &made) catch |e| {
            // (the errors it can end in differ by system)
            const err: anyerror = e;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            res.refused = if (gone) try cantMake(arena, err) else if (err == error.LinkOnTheWay) "it is a symbolic link" else whyNot(err);
            return res;
        };
        defer top.close(s.io);
        defer s.seal(arena, top, &made);
        var begun = false;
        // what the run made goes first, so a file can become a folder
        for (writes.items) |w| if (w.from == null) {
            s.deleteBack(arena, &cur, root, top, w.path, &was, &made) catch |e| {
                failed.appendAssumeCapacity(.{ .path = w.shown, .why = whyNot(e), .remove = true });
                made.stays.putAssumeCapacity(dbOf(w.path), {});
                continue;
            };
            undone.appendAssumeCapacity(w.shown);
            removed.appendAssumeCapacity(w.shown);
        };
        s.respell(arena, root, top, back.items);
        for (writes.items) |w| if (w.from) |file| {
            // one made since, or a name in other capitals that stays
            const made_since = is.get(w.path) == null and (s.thereNow(arena, root, w.path, null) catch |e| {
                failed.appendAssumeCapacity(.{ .path = w.shown, .why = whyNot(e) });
                made.stays.putAssumeCapacity(dbOf(w.path), {});
                continue;
            }) != .none;
            if (made_since) {
                left.appendAssumeCapacity(w.shown);
                made.stays.putAssumeCapacity(dbOf(w.path), {});
                continue;
            }
            s.writeBack(arena, top, file, &begun, &made) catch |e| {
                failed.appendAssumeCapacity(.{ .path = w.shown, .why = whyNotBack(e) });
                made.stays.putAssumeCapacity(dbOf(w.path), {});
                continue;
            };
            made.done.putAssumeCapacity(w.path, {});
            undone.appendAssumeCapacity(w.shown);
        };
        s.seal(arena, top, &made);
        made.looseTo(arena, base, &failed);
        if (left.items.len > n_left) res.left = sorted(arena, left.items) catch left.items;
        res.undone = sorted(arena, undone.items) catch undone.items;
        res.removed = sorted(arena, removed.items) catch removed.items;
        res.failed = failed.items;
        if (undone.items.len > 0 or begun) {
            res.snapshot = first.id;
            s.isWayBack(arena, fdir, first.id) catch {};
        }
        return res;
    }

    /// A run undone before, in one folder: its "before" and "after" there,
    /// each read when first asked for (`bad`: one can't be).
    const Earlier = struct {
        run: u64,
        before: u64,
        after: u64,
        read: enum { no, yes, bad } = .no,
        was: std.StringHashMapUnmanaged(File) = .empty,
        is: std.StringHashMapUnmanaged(File) = .empty,
    };

    /// What a file goes back to (null: nothing was there), and the run
    /// undone before that made of it what was found.
    const Based = struct { run: u64, file: ?File };

    /// What `state`, a path's file in a run's "before" (null: none), goes
    /// back to once the doings of the runs undone before (`earlier`, the
    /// newest first, all ended before that "before") are taken off it: the
    /// run that left it so had it otherwise before, and so on from there.
    /// Null: none of them made it what it was.
    fn baseOf(s: *Store, arena: std.mem.Allocator, fdir: []const u8, earlier: []Earlier, path: []const u8, state: ?File) !?Based {
        var out: ?Based = null;
        var now = state;
        var bound: u64 = std.math.maxInt(u64);
        for (earlier) |*e| {
            if (e.after > bound) continue;
            if (e.read == .no) {
                e.read = .bad;
                const b = s.load(arena, fdir, e.before) catch continue;
                const af = s.load(arena, fdir, e.after) catch continue;
                for (b.files) |x| try e.was.put(arena, x.path, x);
                for (af.files) |x| try e.is.put(arena, x.path, x);
                e.read = .yes;
            }
            if (e.read != .yes) continue;
            if (!sameFile(e.is.get(path), now) or sameFile(e.was.get(path), e.is.get(path))) continue;
            now = e.was.get(path);
            bound = e.before;
            out = .{ .run = e.run, .file = now };
        }
        return out;
    }

    /// A folder's "before" and "after" of a run, and how many files its
    /// "after" counted as changed since the snapshot before it.
    const Pair = struct { name: []const u8, before: ?u64 = null, after: ?u64 = null, changed: usize = 0 };

    /// The newest run (the highest number) of `conversation` whose
    /// snapshots show it changed files: by its pair, or, when its
    /// "before" is gone, by what its "after" counted. Null: none kept.
    pub fn newestRun(s: *Store, arena: std.mem.Allocator, conversation: []const u8) !?u64 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (conversation.len == 0) return null;
        const table = try s.headsLocked(arena);
        var runs: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        for (table) |fo| for (fo.heads) |hd| {
            if (hd.h.when == .after and hd.h.rid > 0 and std.mem.eql(u8, hd.h.conversation, conversation)) try runs.put(arena, hd.h.rid, {});
        };
        const rids = try arena.dupe(u64, runs.keys());
        std.mem.sort(u64, rids, {}, std.sort.desc(u64));
        for (rids) |rid| for (try pairsIn(arena, table, rid)) |p| if (try s.changedIn(arena, p)) return rid;
        return null;
    }

    /// The folders run `rid` has a "before" of and no "after"
    /// (`Undone.cut`), nothing undone.
    pub fn cutOf(s: *Store, arena: std.mem.Allocator, rid: u64) ![]const Cut {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: std.ArrayList(Cut) = .empty;
        for (try s.pairsLocked(arena, rid)) |p| {
            if (p.after != null) continue;
            const id = p.before orelse continue;
            const h = s.header(arena, try s.folderDir(arena, p.name), id) catch continue;
            try out.append(arena, .{ .name = p.name, .before = id, .time = h.time });
        }
        return out.items;
    }

    /// How many files run `rid` changed in the folder `name`; null when
    /// its "before" or "after" of it is gone.
    pub fn filesChanged(s: *Store, arena: std.mem.Allocator, rid: u64, name: []const u8) !?usize {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (try s.pairsLocked(arena, rid)) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            const fdir = try s.folderDir(arena, p.name);
            const b = try s.load(arena, fdir, p.before orelse return null);
            const af = try s.load(arena, fdir, p.after orelse return null);
            const ch = try changesBetween(arena, null, b.files, af.files);
            return ch.added.len + ch.changed.len + ch.removed.len;
        }
        return null;
    }

    /// Whether snapshot `id` is the folder `name`'s newest.
    pub fn isLast(s: *Store, arena: std.mem.Allocator, name: []const u8, id: u64) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const got = s.ids(arena, s.folderDir(arena, name) catch return false) catch return false;
        return got.len > 0 and got[got.len - 1] == id;
    }

    /// How the folder `name` stands beside its snapshot `id`. A file with
    /// the size and time it had is not read (see `takeLocked`); nothing is
    /// written or copied.
    pub fn stands(s: *Store, arena: std.mem.Allocator, name: []const u8, id: u64, workspace: []const u8, f: ?*const folders.Folders) !Stands {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const b = try s.load(arena, try s.folderDir(arena, name), id);
        const src: Source = if (std.mem.startsWith(u8, name, "env:")) try sourceFor(arena, s.io, s, workspace, f, name) else blk: {
            const base = if (std.mem.eql(u8, name, "/")) "" else name;
            break :blk .{
                .name = name,
                .path = if (base.len == 0) workspace else try std.fs.path.join(arena, &.{ workspace, try native(arena, base) }),
                .base = base,
                .skip = if (f) |fs| try skipsFor(fs.*, arena, base) else &.{},
            };
        };
        const root = src.path;
        if (isLink(s.io, root)) return error.LinkOnTheWay;
        const top: ?Io.Dir = s.openRoot(arena, src.name, root, null) catch |e| switch (@as(anyerror, e)) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LinkOnTheWay => return error.LinkOnTheWay,
            error.FileNotFound, error.NotAFolder, error.NotDir => null,
            else => return .missing,
        };
        defer if (top) |d| d.close(s.io);
        const found: Found = if (top) |d| s.walk(arena, src, d) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return .missing,
        } else .{ .missing = true };
        // (a folder that wasn't there then either is as it was)
        if (found.missing and b.files.len + b.skipped.len > 0) return .missing;
        if (found.refused != null) return error.TooBig;
        const window: i128 = @as(i128, b.header.time - 2) * std.time.ns_per_s;
        var was: std.StringArrayHashMapUnmanaged(File) = .empty;
        for (b.files) |x| try was.put(arena, x.path, x);
        const left_out = try mapsOf(arena, &.{}, b.skipped);
        for (found.files.items) |ff| {
            const old = (was.fetchSwapRemove(ff.path) orelse {
                if (left_out.out(ff.path) != null) continue;
                return .differ;
            }).value;
            if (old.size != ff.size or !sameBits(old.mode, old.exec, ff.mode, ff.exec)) return .differ;
            if (old.mtime == ff.mtime and ff.since < window) continue;
            const h = try hashFile(s.io, try std.fs.path.join(arena, &.{ root, try native(arena, ff.path) }));
            if (!std.mem.eql(u8, &h.sha, &old.sha)) return .differ;
        }
        // those the walk leaves out now (their pattern came since) or gone
        const bare = found.files.items.len + found.skipped.items.len == 0;
        var gone: usize = 0;
        for (was.values()) |x| {
            const now = try s.nowOf(arena, root, x.path);
            if (sameAs(now, x)) continue;
            if (now != .absent or !bare) return .differ;
            gone += 1;
        }
        if (gone == 0) return .same;
        return if (gone == b.files.len) .empty else .differ;
    }

    /// Those of `rids` that can still be undone: a folder they changed
    /// files in has their "before" and "after".
    pub fn undoable(s: *Store, arena: std.mem.Allocator, rids: []const u64) ![]const u64 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const table = try s.headsLocked(arena);
        var out: std.ArrayList(u64) = .empty;
        for (rids) |rid| for (try pairsIn(arena, table, rid)) |p| if (p.before != null and try s.changedIn(arena, p)) {
            try out.append(arena, rid);
            break;
        };
        return out.items;
    }

    /// Whether the run of `p` changed files in its folder.
    fn changedIn(s: *Store, arena: std.mem.Allocator, p: Pair) !bool {
        const after = p.after orelse return false;
        // its "after" counted what changed since the snapshot just before
        // it: the run's own "before", or one gone or between
        const before = p.before orelse return p.changed > 0;
        if (before + 1 == after) return p.changed > 0;
        const fdir = try s.folderDir(arena, p.name);
        const b = s.load(arena, fdir, before) catch return false;
        const af = s.load(arena, fdir, after) catch return false;
        const ch = try changesBetween(arena, null, b.files, af.files);
        return ch.added.len + ch.changed.len + ch.removed.len > 0;
    }

    /// The folders run `rid` snapshotted, by name: its "before" (its own,
    /// or one a helper of it took) and its "after" in each, null where
    /// gone. A helper's own number finds nothing.
    fn pairsLocked(s: *Store, arena: std.mem.Allocator, rid: u64) ![]const Pair {
        return pairsIn(arena, try s.headsLocked(arena), rid);
    }

    /// A snapshot's header and id.
    const Head = struct { id: u64, h: Header };
    /// A folder's snapshot headers, oldest first.
    const Heads = struct { heads: []const Head };

    /// Every folder's snapshot headers, read once.
    fn headsLocked(s: *Store, arena: std.mem.Allocator) ![]const Heads {
        var out: std.ArrayList(Heads) = .empty;
        const root = try std.fs.path.join(arena, &.{ s.dir, "folders" });
        var d = Io.Dir.cwd().openDir(s.io, root, .{ .iterate = true }) catch return out.items;
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .directory) continue;
            const fdir = try std.fs.path.join(arena, &.{ root, e.name });
            var heads: std.ArrayList(Head) = .empty;
            for (try s.ids(arena, fdir)) |id| try heads.append(arena, .{ .id = id, .h = s.header(arena, fdir, id) catch continue });
            if (heads.items.len > 0) try out.append(arena, .{ .heads = heads.items });
        }
        return out.items;
    }

    /// What an undo looks at in the folder, each read once.
    const Looks = struct {
        now: std.StringHashMapUnmanaged(Now) = .empty,
        /// The names in each folder, spelled as they are; null: not readable.
        names: std.StringHashMapUnmanaged(?std.StringHashMapUnmanaged(void)) = .empty,
        /// `onNewDrive` of each folder.
        new_drive: std.StringHashMapUnmanaged(bool) = .empty,
    };

    /// `nowOf`, read once per path. Where a volume ignores case, a file
    /// found under a name it doesn't have is not there.
    fn nowCached(s: *Store, arena: std.mem.Allocator, looks: *Looks, root: []const u8, rel: []const u8) !Now {
        if (looks.now.get(rel)) |n| return n;
        var n = try s.nowOf(arena, root, rel);
        if (fold and n == .file and !try s.spelled(arena, looks, root, rel)) n = .absent;
        try looks.now.put(arena, rel, n);
        return n;
    }

    /// Whether `rel`, which a look finds, has just that name on the disk,
    /// and every folder on its way too (yes where that can't be read).
    fn spelled(s: *Store, arena: std.mem.Allocator, looks: *Looks, root: []const u8, rel: []const u8) !bool {
        var from: usize = 0;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, rel, from, '/') orelse rel.len;
            const dir = rel[0..from -| 1];
            if (!looks.names.contains(dir)) try looks.names.put(arena, dir, s.namesIn(arena, root, dir) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else null);
            if (looks.names.get(dir).?) |there| if (!there.contains(rel[from..end])) return false;
            if (end == rel.len) return true;
            from = end + 1;
        }
    }

    fn namesIn(s: *Store, arena: std.mem.Allocator, root: []const u8, dir: []const u8) !std.StringHashMapUnmanaged(void) {
        var out: std.StringHashMapUnmanaged(void) = .empty;
        var d = try Io.Dir.cwd().openDir(s.io, try std.fs.path.join(arena, &.{ root, try native(arena, dir) }), .{ .iterate = true });
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |e| try out.put(arena, try arena.dupe(u8, e.name), {});
        return out;
    }

    /// Whether `m` stands now as snapshot `snap` has it. Where it has no
    /// file `m`, a file of it on the way to `m` and a folder it has files
    /// in are no change: a file that became a folder, or the reverse.
    fn standsAs(s: *Store, arena: std.mem.Allocator, looks: *Looks, root: []const u8, m: []const u8, snap: *const std.StringHashMapUnmanaged(File)) !bool {
        const now = try s.nowCached(arena, looks, root, m);
        if (now != .other or snap.contains(m)) return sameAs(now, snap.get(m));
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, m, from, '/')) |at| : (from = at + 1) {
            if (snap.get(m[0..at])) |x| return sameAs(try s.nowCached(arena, looks, root, m[0..at]), x);
        }
        s.checkWay(arena, root, m) catch return false;
        const abs = try std.fs.path.join(arena, &.{ root, try native(arena, m) });
        const st = Io.Dir.cwd().statFile(s.io, abs, .{ .follow_symlinks = false }) catch return false;
        return st.kind == .directory and hasBeneath(snap, m);
    }

    /// The symbolic link that is now where file `m` was, or a folder it was
    /// in, as the run left it (`left_out`: what its "after" left out).
    fn linkFor(s: *Store, arena: std.mem.Allocator, root: []const u8, m: []const u8, left_out: *const Maps) ?Linked {
        const at = left_out.out(m) orelse return null;
        if (!std.mem.eql(u8, left_out.skipped.get(at).?, "link")) return null;
        s.checkWay(arena, root, at) catch return null;
        const abs = std.fs.path.join(arena, &.{ root, native(arena, at) catch return null }) catch return null;
        return if (isLink(s.io, abs)) .{ .path = at, .file = at.len == m.len } else null;
    }

    /// Whether `snap`, of a folder that was missing or had nothing in it,
    /// is of the time before a drive was mounted there: the files in it
    /// now are the drive's.
    fn mountedSince(s: *Store, snap: Snap, root: []const u8) bool {
        const then = snap.header.place orelse return false;
        if (then == .mounted or snap.files.len + snap.skipped.len > 0) return false;
        return (s.place_of(s.io, root, depth(snap.header.folder)) orelse return false) == .mounted;
    }

    /// Whether `rel`, which `snap` doesn't have, is on a drive mounted
    /// inside the folder that `snap` has no file of: it may have been
    /// mounted since, and then its files are the owner's.
    fn onNewDrive(s: *Store, arena: std.mem.Allocator, looks: *Looks, root: []const u8, rel: []const u8, snap: *const std.StringHashMapUnmanaged(File)) !bool {
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rel, from, '/')) |at| : (from = at + 1) {
            const dir = rel[0..at];
            const got = try looks.new_drive.getOrPut(arena, dir);
            if (!got.found_existing) {
                const abs = try std.fs.path.join(arena, &.{ root, try native(arena, dir) });
                got.value_ptr.* = s.place_of(s.io, abs, 1) == .mounted and !hasBeneath(snap, dir);
            }
            if (got.value_ptr.*) return true;
        }
        return false;
    }

    fn hasBeneath(snap: *const std.StringHashMapUnmanaged(File), dir: []const u8) bool {
        var it = snap.keyIterator();
        while (it.next()) |k| if (k.len > dir.len and k.*[dir.len] == '/' and std.mem.startsWith(u8, k.*, dir)) return true;
        return false;
    }

    /// The folders on the way to `paths` whose names differ in their
    /// capitals only, and that have nothing in them by now, go: `writeBack`
    /// makes them anew, spelled as the files' paths are. One that can't be
    /// taken away keeps its spelling: the files go into it all the same.
    fn respell(s: *Store, arena: std.mem.Allocator, root: []const u8, top: Io.Dir, paths: []const []const u8) void {
        s.respellAll(arena, root, top, paths) catch {};
    }

    fn respellAll(s: *Store, arena: std.mem.Allocator, root: []const u8, top: Io.Dir, paths: []const []const u8) !void {
        if (!fold) return;
        var looks: Looks = .{};
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (paths) |p| {
            const dir = std.fs.path.dirnamePosix(p) orelse continue;
            if ((try seen.getOrPut(arena, dir)).found_existing) continue;
            var from: usize = 0;
            while (from <= dir.len) {
                const end = std.mem.indexOfScalarPos(u8, dir, from, '/') orelse dir.len;
                const abs = try std.fs.path.join(arena, &.{ root, try native(arena, dir[0..end]) });
                const st = Io.Dir.cwd().statFile(s.io, abs, .{ .follow_symlinks = false }) catch break;
                if (st.kind != .directory) break;
                if (!try s.spelled(arena, &looks, root, dir[0..end])) {
                    const up = s.openDown(arena, top, std.fs.path.dirnamePosix(dir[0..end]) orelse "", null) catch break;
                    defer up.close(s.io);
                    s.deleteEmpty(arena, up.dir, std.fs.path.basenamePosix(dir[0..end])) catch {};
                    break;
                }
                from = end + 1;
            }
        }
    }

    /// Deletes the folder `name` in the open folder `in` when there is
    /// nothing but folders in it; none is reached through a symbolic link.
    fn deleteEmpty(s: *Store, arena: std.mem.Allocator, in: Io.Dir, name: []const u8) !void {
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(arena, name);
        var i: usize = 0;
        while (i < dirs.items.len) : (i += 1) {
            const rel = dirs.items[i];
            const up = s.openDown(arena, in, std.fs.path.dirnamePosix(rel) orelse "", null) catch return error.FolderInTheWay;
            defer up.close(s.io);
            var d = s.stepInto(up.dir, std.fs.path.basenamePosix(rel), true) catch return error.FolderInTheWay;
            defer d.close(s.io);
            var it = d.iterate();
            while (try it.next(s.io)) |e| {
                if (e.kind != .directory) return error.FolderInTheWay;
                try dirs.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, e.name }));
            }
        }
        while (i > 0) : (i -= 1) {
            const rel = dirs.items[i - 1];
            const up = s.openDown(arena, in, std.fs.path.dirnamePosix(rel) orelse "", null) catch return error.FolderInTheWay;
            defer up.close(s.io);
            up.dir.deleteDir(s.io, std.fs.path.basenamePosix(rel)) catch return error.FolderInTheWay;
        }
    }

    /// What `rel` under `root` is now: absent, a file (its content's hash
    /// and executable bit), or something else (a folder, a symbolic link,
    /// or one on the way).
    fn nowOf(s: *Store, arena: std.mem.Allocator, root: []const u8, rel: []const u8) error{OutOfMemory}!Now {
        s.checkWay(arena, root, rel) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else if (notThere(e)) .absent else .other;
        const abs = try std.fs.path.join(arena, &.{ root, try native(arena, rel) });
        const st = Io.Dir.cwd().statFile(s.io, abs, .{ .follow_symlinks = false }) catch |e| return if (notThere(e)) .absent else .other;
        if (st.kind != .file) return .other;
        const h = hashFile(s.io, abs) catch return .other;
        return .{ .file = .{ .sha = h.sha, .size = h.size, .exec = execOf(st), .mode = bitsOf(st) } };
    }

    /// Puts `src` back as at snapshot `id`. It takes a snapshot first, so
    /// it can be undone (none possible: error.CannotUndo); deletes the
    /// files that `id` neither kept nor left out (itself, or a folder it is
    /// in), and counts those it had left out; writes back each file of
    /// `id` that is missing or differs (`writeBack`: an existing file keeps
    /// what it was given beside its content and bits, on Windows its own
    /// ACL; a new one inherits its folder's), never through a symbolic link: a link where `id` has a file
    /// is replaced, a file behind a linked folder is named and not
    /// written. A file that can't be written or deleted (held open on
    /// Windows) is named and the rest go on. What the snapshot taken first
    /// left out is in no snapshot: where such a file is there now it stays
    /// as it is, and is named (`kept`). A database goes back with its side
    /// files, or stays with them.
    pub fn restore(s: *Store, arena: std.mem.Allocator, src: Source, id: u64, by: By) !Restored {
        return s.restoreWhile(arena, src, id, by, &.{});
    }

    /// `restore` while a command of each of the runs `going` may still write
    /// there: the log's line names them, so that none counts as put back.
    pub fn restoreWhile(s: *Store, arena: std.mem.Allocator, src: Source, id: u64, by: By, going: []const u64) !Restored {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, src.name);
        const target = try s.load(arena, fdir, id);
        if (s.mountedSince(target, src.path)) return error.NotMountedThen;
        const gone = isGone(s.io, src.path);
        // a drive's: made, the folder would lie where it is mounted
        if (gone and target.header.place == .mounted) return .{ .before_id = 0, .written = &.{}, .deleted = &.{}, .failed = &.{}, .refused = "it is not mounted now" };
        // (takeLocked refuses a folder that is a symbolic link)
        const first = try s.takeLocked(arena, src, .{ .when = .hand, .label = try std.fmt.allocPrint(arena, "before restoring {d}", .{id}), .by = by, .own = true });
        if (first.refused != null) return error.CannotUndo;
        // (always made anew, so what it left out is as the folder is now)
        const now = try s.load(arena, fdir, first.id);
        const was = try mapsOf(arena, target.files, target.skipped);
        const cur = try mapsOf(arena, now.files, now.skipped);
        // each file that differs, or a database with its side files, is one group
        var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (now.files) |f| if (!was.files.contains(f.path)) try keys.put(arena, groupOf(f.path, &was, &cur), {});
        for (target.files) |f| if (!sameFile(f, cur.files.get(f.path))) try keys.put(arena, groupOf(f.path, &was, &cur), {});
        var left_out: usize = 0;
        var kept: KeptNames = .empty;
        var deletes: std.ArrayList([]const u8) = .empty;
        var writes: std.ArrayList(File) = .empty;
        for (keys.keys()) |key| {
            const n_deletes = deletes.items.len;
            const n_writes = writes.items.len;
            var out_then: ?[]const u8 = null;
            var out_now: ?[]const u8 = null;
            var n_out: usize = 0;
            for ([_][]const u8{""} ++ side_suffixes) |sfx| {
                const m = if (sfx.len == 0) key else try std.mem.concat(arena, u8, &.{ key, sfx });
                const want = was.files.get(m);
                if (cur.files.get(m)) |c| {
                    if (want) |w| {
                        if (!sameFile(w, c)) try writes.append(arena, w);
                    } else if (was.out(m) == null) {
                        try deletes.append(arena, m);
                    } else {
                        n_out += 1;
                        if (out_then == null) out_then = m;
                    }
                } else if (cur.out(m) == null) {
                    if (want) |w| try writes.append(arena, w);
                } else switch (try s.thereNow(arena, src.path, m, want)) {
                    .none => if (want) |w| try writes.append(arena, w),
                    .same => {},
                    .other => {
                        if (out_now == null) out_now = m;
                        if (want) |w| try writes.append(arena, w);
                    },
                }
            }
            if (deletes.items.len == n_deletes and writes.items.len == n_writes) {
                left_out += n_out;
                continue;
            }
            if (out_now == null and out_then == null) continue;
            deletes.shrinkRetainingCapacity(n_deletes);
            writes.shrinkRetainingCapacity(n_writes);
            if (out_now) |m| {
                try s.keepAsIs(arena, &kept, "", key, m, &cur);
            } else try keptAdd(arena, &kept, key, if (std.mem.eql(u8, out_then.?, key)) "the snapshot had left it out" else try std.fmt.allocPrint(arena, "the snapshot had left out its {s}", .{std.fs.path.basenamePosix(out_then.?)}));
        }
        // From the first file on no error ends this: all is told in what it
        // returns. So the lists have their room now.
        var written: std.ArrayList([]const u8) = .empty;
        var deleted: std.ArrayList([]const u8) = .empty;
        var failed: std.ArrayList(Failed) = .empty;
        var back: std.ArrayList([]const u8) = .empty;
        inline for (.{ &written, &back }) |l| try l.ensureTotalCapacity(arena, writes.items.len);
        try deleted.ensureTotalCapacity(arena, deletes.items.len);
        try failed.ensureTotalCapacity(arena, deletes.items.len + 2 * writes.items.len + 1);
        for (writes.items) |f| back.appendAssumeCapacity(f.path);
        // the folder itself, open: all that is deleted, made or written is
        // reached from it (gone, it is made again for what goes back)
        var made: Back = .{ .modes = try target.modes(arena), .stood = &cur, .stood_at = now.header.time };
        try made.roomFor(arena, deletes.items.len + writes.items.len);
        for (deletes.items) |p| made.goes.putAssumeCapacity(p, null);
        for (writes.items) |f| made.goes.putAssumeCapacity(f.path, f);
        var top: ?Io.Dir = null;
        defer if (top) |d| d.close(s.io);
        defer s.seal(arena, top, &made);
        if (deletes.items.len + writes.items.len > 0) top = s.openRoot(arena, src.name, src.path, &made) catch |e| {
            if (!gone) return e;
            return .{ .before_id = first.id, .written = &.{}, .deleted = &.{}, .failed = &.{}, .refused = try cantMake(arena, e) };
        };
        // (cut off, it has no other line: a run it brings back is not undone)
        if (top != null) s.logLine(.{ .event = "restore begun", .folder = src.name, .id = id, .before_id = first.id, .going = if (going.len > 0) going else null });
        var begun = false;
        // what `id` has no place for goes first, so a file can become a folder
        var looks: Looks = .{};
        for (deletes.items) |p| {
            s.deleteBack(arena, &looks, src.path, top.?, p, &was.files, &made) catch |e| {
                failed.appendAssumeCapacity(.{ .path = p, .why = whyNot(e), .remove = true });
                made.stays.putAssumeCapacity(dbOf(p), {});
                continue;
            };
            deleted.appendAssumeCapacity(p);
        }
        if (top) |d| s.respell(arena, src.path, d, back.items);
        for (writes.items) |f| {
            // one it neither kept nor named (another program made it since,
            // a name in another case)
            if (!cur.files.contains(f.path)) switch (s.thereNow(arena, src.path, f.path, f) catch |e| {
                failed.appendAssumeCapacity(.{ .path = f.path, .why = whyNot(e) });
                made.stays.putAssumeCapacity(dbOf(f.path), {});
                continue;
            }) {
                .none => {},
                .same => continue,
                .other => {
                    s.keepAsIs(arena, &kept, "", f.path, f.path, &cur) catch failed.appendAssumeCapacity(.{ .path = f.path, .why = "not in the snapshot taken first" });
                    made.stays.putAssumeCapacity(dbOf(f.path), {});
                    continue;
                },
            };
            s.writeBack(arena, top.?, f, &begun, &made) catch |e| {
                failed.appendAssumeCapacity(.{ .path = f.path, .why = whyNotBack(e) });
                made.stays.putAssumeCapacity(dbOf(f.path), {});
                continue;
            };
            made.done.putAssumeCapacity(f.path, {});
            written.appendAssumeCapacity(f.path);
        }
        s.seal(arena, top, &made);
        made.looseTo(arena, "", &failed);
        const stays = keptList(arena, &kept) catch kept.values();
        if (written.items.len + deleted.items.len > 0 or begun) s.isWayBack(arena, fdir, first.id) catch {};
        s.logLine(.{ .event = "restore", .folder = src.name, .id = id, .before_id = first.id, .written = written.items.len, .deleted = deleted.items.len, .left = keptFiles(stays), .going = if (going.len > 0) going else null });
        return .{ .before_id = first.id, .written = sorted(arena, written.items) catch written.items, .deleted = sorted(arena, deleted.items) catch deleted.items, .failed = failed.items, .begun = begun, .left_out = left_out, .kept = stays };
    }

    const There = enum { none, same, other };

    /// Whether a file is at `rel` under `root` now, and whether it is as
    /// `want` has it. A link, a folder and what is behind a link are no
    /// file: `writeBack` sees to those, and nothing is lost by it. What
    /// can't be looked at counts as another file, never as none.
    fn thereNow(s: *Store, arena: std.mem.Allocator, root: []const u8, rel: []const u8, want: ?File) error{OutOfMemory}!There {
        s.checkWay(arena, root, rel) catch |e| return switch (@as(anyerror, e)) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound, error.NotDir, error.LinkOnTheWay, error.NotAFolder => .none,
            else => .other,
        };
        const abs = try std.fs.path.join(arena, &.{ root, try native(arena, rel) });
        const st = Io.Dir.cwd().statFile(s.io, abs, .{ .follow_symlinks = false }) catch |e| return if (notThere(e)) .none else .other;
        if (st.kind != .file) return .none;
        const w = want orelse return .other;
        return if (st.size == w.size and sameAs(try s.nowOf(arena, root, rel), w)) .same else .other;
    }

    /// Names in `kept` that the group `key` stays, because snapshot `cur`
    /// doesn't have its file `m`: by the folder it left out, else by `key`.
    fn keepAsIs(s: *Store, arena: std.mem.Allocator, kept: *KeptNames, base: []const u8, key: []const u8, m: []const u8, cur: *const Maps) !void {
        const by = cur.out(m);
        const why = if (by) |b| try s.whyOut(arena, cur.skipped.get(b).?, " now") else "not in the snapshot taken first";
        if (by) |b| if (b.len < m.len) return keptAdd(arena, kept, try std.fmt.allocPrint(arena, "{s}/", .{try shownPath(arena, base, b)}), why);
        const shown = try shownPath(arena, base, key);
        if (std.mem.eql(u8, m, key)) return keptAdd(arena, kept, shown, why);
        try keptAdd(arena, kept, shown, try std.fmt.allocPrint(arena, "its {s} is {s}", .{ std.fs.path.basenamePosix(m), why }));
    }

    /// Why a snapshot left something out, in words for the owner; `now`:
    /// " now" of one just taken.
    fn whyOut(s: *Store, arena: std.mem.Allocator, why: []const u8, now: []const u8) ![]const u8 {
        if (std.mem.eql(u8, why, "big")) return if (s.max_file % (1 << 20) == 0) std.fmt.allocPrint(arena, "over {d} MiB{s}", .{ s.max_file >> 20, now }) else std.fmt.allocPrint(arena, "over {d} bytes{s}", .{ s.max_file, now });
        const says = if (std.mem.eql(u8, why, "skip")) "left out by skip" else if (std.mem.eql(u8, why, "unreadable")) "not readable" else if (std.mem.eql(u8, why, "link")) "a symbolic link" else "left out";
        return std.mem.concat(arena, u8, &.{ says, now });
    }

    /// Keeps each folder's newest snapshots (its section's `snapshots`,
    /// else 50; `f` null: 50; which count and which go: `surplus`), then
    /// drops the oldest while the objects named exceed `total_mb` (each
    /// folder keeps its newest), then deletes the objects and temporary
    /// files nothing names. While something of the store can't be read, it
    /// isn't known what is named: no object goes then, so none is dropped
    /// for the size either; the folders that can be read keep their count,
    /// and the log says what can't.
    pub fn prune(s: *Store, arena: std.mem.Allocator, f: ?*const folders.Folders) !Pruned {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: Pruned = .{};
        const Kept = struct { fdir: []const u8, id: u64, time: i64, newest: bool, files: []const File };
        var kept: std.ArrayList(Kept) = .empty;
        var unread: std.ArrayList([]const u8) = .empty;
        for (try s.allKnown(arena, &unread)) |k| {
            const goes = try surplus(arena, k.heads, keepFor(f, k.name));
            for (k.ids, goes) |id, gone| {
                if (gone and s.deleteSnapshot(arena, k.fdir, id)) {
                    out.snapshots += 1;
                    continue;
                }
                const snap = s.load(arena, k.fdir, id) catch |err| switch (@as(anyerror, err)) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NoSuchSnapshot => continue,
                    // (damaged: what can still be read of it is named)
                    error.BadSnapshot => Snap{ .header = .{}, .files = try s.legible(arena, k.fdir, id), .skipped = &.{} },
                    else => {
                        try unread.append(arena, try unreadName(arena, k.fdir, id, k.name));
                        continue;
                    },
                };
                try kept.append(arena, .{ .fdir = k.fdir, .id = id, .time = snap.header.time, .newest = id == k.ids[k.ids.len - 1], .files = snap.files });
            }
        }
        const cap = @as(u64, s.total_mb) * (1 << 20);
        if (unread.items.len > 0) {
            const over: ?[]const u8 = if (s.heldBytes(arena) > cap) "over the size limit until they can be read" else null;
            s.logLine(.{ .event = "prune", .snapshots = out.snapshots, .objects = out.objects, .unread = try std.mem.join(arena, ", ", unread.items), .why = over });
            return out;
        }
        // the objects the snapshots left name, and how many name each
        const Ref = struct { count: u32, size: u64 };
        var refs: std.StringHashMapUnmanaged(Ref) = .empty;
        var total: u64 = 0;
        // (keys point into the loaded snapshots, which outlive the map)
        for (kept.items) |k| for (k.files) |*file| {
            const gop = try refs.getOrPut(arena, &file.sha);
            if (gop.found_existing) {
                gop.value_ptr.count += 1;
            } else {
                gop.value_ptr.* = .{ .count = 1, .size = file.size };
                total += file.size;
            }
        };
        if (total > cap) {
            std.mem.sort(Kept, kept.items, {}, struct {
                fn lt(_: void, x: Kept, y: Kept) bool {
                    return x.time < y.time or (x.time == y.time and x.id < y.id);
                }
            }.lt);
            for (kept.items) |k| {
                if (total <= cap) break;
                if (k.newest or !s.deleteSnapshot(arena, k.fdir, k.id)) continue;
                out.snapshots += 1;
                for (k.files) |file| if (refs.getPtr(&file.sha)) |r| {
                    r.count -= 1;
                    if (r.count == 0) {
                        total -= r.size;
                        _ = refs.remove(&file.sha);
                    }
                };
            }
        }
        out.objects = try s.deleteUnnamed(arena, &refs);
        if (out.snapshots + out.objects > 0) s.logLine(.{ .event = "prune", .snapshots = out.snapshots, .objects = out.objects });
        return out;
    }

    /// What of the store can't be read now, by its path in the data folder.
    pub fn unreadable(s: *Store, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        _ = try s.allKnown(arena, &out);
        return out.items;
    }

    /// A folder's snapshots, oldest first, and the first line of each (null:
    /// damaged). `name`: as the newest that can be read has it.
    const Known = struct { name: []const u8, fdir: []const u8, ids: []const u64, heads: []const ?Header };

    /// The folders with snapshots. One that can't be read, or has a snapshot
    /// that can't, is not among them; what can't be is added to `unread`.
    fn allKnown(s: *Store, arena: std.mem.Allocator, unread: *std.ArrayList([]const u8)) ![]const Known {
        var out: std.ArrayList(Known) = .empty;
        const root = try std.fs.path.join(arena, &.{ s.dir, "folders" });
        var d = Io.Dir.cwd().openDir(s.io, root, .{ .iterate = true }) catch |e| {
            if (e != error.FileNotFound) try unread.append(arena, "snapshots/folders");
            return out.items;
        };
        defer d.close(s.io);
        var it = d.iterate();
        while (it.next(s.io) catch x: {
            try unread.append(arena, "snapshots/folders");
            break :x null;
        }) |e| {
            if (e.kind != .directory) continue;
            const fdir = try std.fs.path.join(arena, &.{ root, e.name });
            const known = s.ids(arena, fdir) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try unread.append(arena, try unreadName(arena, fdir, null, ""));
                continue;
            };
            if (known.len == 0) continue;
            var name: []const u8 = "";
            var bad: std.ArrayList(u64) = .empty;
            const heads = try arena.alloc(?Header, known.len);
            for (known, heads) |id, *h| {
                h.* = s.header(arena, fdir, id) catch |err| switch (@as(anyerror, err)) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NoSuchSnapshot, error.BadSnapshot => null,
                    else => x: {
                        try bad.append(arena, id);
                        break :x null;
                    },
                };
                if (h.*) |x| name = x.folder;
            }
            for (bad.items) |id| try unread.append(arena, try unreadName(arena, fdir, id, name));
            if (bad.items.len == 0) try out.append(arena, .{ .name = name, .fdir = fdir, .ids = known, .heads = heads });
        }
        return out.items;
    }

    fn unreadName(arena: std.mem.Allocator, fdir: []const u8, id: ?u64, name: []const u8) ![]const u8 {
        const key = std.fs.path.basename(fdir);
        const n = id orelse return std.fmt.allocPrint(arena, "snapshots/folders/{s}", .{key});
        if (name.len == 0) return std.fmt.allocPrint(arena, "snapshots/folders/{s}/{d}", .{ key, n });
        return std.fmt.allocPrint(arena, "snapshots/folders/{s}/{d} ({s})", .{ key, n, name });
    }

    /// The bytes of all kept copies, named or not.
    fn heldBytes(s: *Store, arena: std.mem.Allocator) u64 {
        var n: u64 = 0;
        const objects = std.fs.path.join(arena, &.{ s.dir, "objects" }) catch return 0;
        var d = Io.Dir.cwd().openDir(s.io, objects, .{ .iterate = true }) catch return 0;
        defer d.close(s.io);
        var w = d.walk(arena) catch return 0;
        while (w.next(s.io) catch null) |e| {
            if (e.kind == .file) n += (e.dir.statFile(s.io, e.basename, .{}) catch continue).size;
        }
        return n;
    }

    /// Which of a folder's snapshots go when it keeps `n`, by their first
    /// lines `heads` (oldest first; null: damaged). The count is of
    /// versions, not of runs: a run that changed nothing there (its "after", its "before" and all between them found
    /// nothing changed since the one before) takes no place, and its pair
    /// goes. Of the rest the newest `n` that count stay: one taken by hand
    /// or by the tool, and one that found something changed. With them stay
    /// all that are newer than the oldest of those, and the "before" of each
    /// "after" that stays, so that a run with changes can be undone until
    /// `n` newer versions are there. No version is a "before" with no
    /// "after" (a run that is going, or was cut off) that found nothing
    /// changed, nor one that an undo or a restore took for itself and then
    /// changed nothing (a full disk). They push out no version, but are not
    /// kept for ever either: each goes once `n` are newer of versions and of
    /// others like it. The newest of all always stays: the next one's number
    /// goes on from it.
    fn surplus(arena: std.mem.Allocator, heads: []const ?Header, n: usize) ![]const bool {
        const goes = try arena.alloc(bool, heads.len);
        @memset(goes, false);
        const last = heads.len - 1;
        // each "after" with its run's "before" (as `pairsIn`)
        const before_of = try arena.alloc(?usize, heads.len);
        @memset(before_of, null);
        var open: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        for (heads, 0..) |head, i| {
            const h = head orelse continue;
            if (h.rid == 0) continue;
            switch (h.when) {
                .before => try open.put(arena, if (h.parent > 0) h.parent else h.rid, i),
                .after => if (open.fetchRemove(h.rid)) |kv| {
                    before_of[i] = kv.value;
                },
                .hand, .tool => {},
            }
        }
        for (heads, 0..) |head, i| {
            const h = head orelse continue;
            if (h.when != .after or h.rid == 0 or h.changed != 0) continue;
            // (its "before" gone: it says nothing by itself)
            const b = before_of[i] orelse {
                goes[i] = i != last;
                continue;
            };
            const same = for (heads[b..i]) |x| {
                if ((x orelse break false).changed != 0) break false;
            } else true;
            if (!same) continue;
            goes[b] = true;
            goes[i] = i != last;
        }
        const paired = try arena.alloc(bool, heads.len);
        @memset(paired, false);
        for (before_of) |b| if (b) |at| {
            paired[at] = true;
        };
        var counted: usize = 0;
        var alone: usize = 0;
        var cut: usize = 0;
        var i = heads.len;
        while (i > 0) : (i -= 1) {
            if (goes[i - 1]) continue;
            // (one whose first line can't be read counts, as each did)
            if (heads[i - 1]) |h| {
                // (cut off, it had no time to say what it changed: the next
                // snapshot found it)
                const idle = h.own and (i == heads.len or if (heads[i]) |x| x.changed == 0 else false);
                if (idle or h.rid > 0 and h.changed == 0 and (h.when == .before or h.when == .after)) {
                    if (h.when == .after or paired[i - 1]) continue;
                    if (counted + alone >= n) goes[i - 1] = true else alone += 1;
                    continue;
                }
            }
            counted += 1;
            if (counted < n) continue;
            cut = i - 1;
            break;
        }
        for (goes[0..cut]) |*g| g.* = true;
        for (before_of, 0..) |b, k| {
            const at = b orelse continue;
            if (!goes[k] and at < cut and heads[k].?.changed != 0) goes[at] = false;
        }
        goes[last] = false;
        return goes;
    }

    /// Deletes every snapshot of `name` (an environment that was removed);
    /// prune then deletes the objects nothing names any more. How many went.
    pub fn drop(s: *Store, arena: std.mem.Allocator, name: []const u8) !usize {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const fdir = try s.folderDir(arena, name);
        const known = try s.ids(arena, fdir);
        for (known) |id| _ = s.deleteSnapshot(arena, fdir, id);
        Io.Dir.cwd().deleteTree(s.io, fdir) catch {};
        if (known.len > 0) s.logLine(.{ .event = "drop", .folder = name, .snapshots = known.len });
        return known.len;
    }

    /// `name: none (why)` lines for the folders whose last snapshot was
    /// refused.
    pub fn note(s: *Store, arena: std.mem.Allocator) ![]const u8 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var out: std.ArrayList(u8) = .empty;
        var it = s.refused.iterator();
        while (it.next()) |e| try out.print(arena, "{s}: none ({s})\n", .{ e.key_ptr.*, e.value_ptr.* });
        return out.items;
    }

    fn setRefused(s: *Store, name: []const u8, why: []const u8) !void {
        const w = try s.gpa.dupe(u8, why);
        errdefer s.gpa.free(w);
        if (s.refused.getPtr(name)) |old| {
            s.gpa.free(old.*);
            old.* = w;
            return;
        }
        const k = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(k);
        try s.refused.put(s.gpa, k, w);
    }

    fn clearRefused(s: *Store, name: []const u8) void {
        const kv = s.refused.fetchOrderedRemove(name) orelse return;
        s.gpa.free(kv.key);
        s.gpa.free(kv.value);
    }

    fn logLine(s: *Store, fields: anytype) void {
        if (s.log) |l| l.write(.files, false, fields) catch {};
    }

    fn folderDir(s: *Store, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        const key = folderKey(name);
        return std.fs.path.join(arena, &.{ s.dir, "folders", &key });
    }

    /// The ids of the snapshots in `fdir`, in order.
    fn ids(s: *Store, arena: std.mem.Allocator, fdir: []const u8) ![]u64 {
        var d = Io.Dir.cwd().openDir(s.io, fdir, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        defer d.close(s.io);
        var out: std.ArrayList(u64) = .empty;
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .file) continue;
            const id = std.fmt.parseInt(u64, e.name, 10) catch continue;
            try out.append(arena, id);
        }
        std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
        return out.items;
    }

    fn snapPath(arena: std.mem.Allocator, fdir: []const u8, id: u64) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}{c}{d}", .{ fdir, std.fs.path.sep, id });
    }

    /// A snapshot's header alone (its first line).
    fn header(s: *Store, arena: std.mem.Allocator, fdir: []const u8, id: u64) !Header {
        var f = Io.Dir.cwd().openFile(s.io, try snapPath(arena, fdir, id), .{}) catch |e| switch (e) {
            error.FileNotFound => return error.NoSuchSnapshot,
            else => return e,
        };
        defer f.close(s.io);
        const buf = try arena.alloc(u8, 8192);
        const n = try f.readPositionalAll(s.io, buf, 0);
        const line = buf[0 .. std.mem.indexOfScalar(u8, buf[0..n], '\n') orelse n];
        return parseHeader(arena, line);
    }

    fn load(s: *Store, arena: std.mem.Allocator, fdir: []const u8, id: u64) !Snap {
        const text = Io.Dir.cwd().readFileAlloc(s.io, try snapPath(arena, fdir, id), arena, .limited(256 << 20)) catch |e| switch (e) {
            error.FileNotFound => return error.NoSuchSnapshot,
            else => return e,
        };
        var it = std.mem.splitScalar(u8, text, '\n');
        const head = try parseHeader(arena, it.next() orelse return error.BadSnapshot);
        var files: std.ArrayList(File) = .empty;
        var skipped: std.ArrayList(Skipped) = .empty;
        var dirs: std.ArrayList(Folder) = .empty;
        while (it.next()) |line| {
            if (line.len == 0) continue;
            var parts = std.mem.splitScalar(u8, line, '\t');
            const first = parts.next().?;
            if (std.mem.eql(u8, first, "-")) {
                const why = parts.next() orelse return error.BadSnapshot;
                const path = try util.unescapeField(arena, parts.rest());
                if (std.mem.startsWith(u8, why, folder_why)) {
                    // (one whose mode can't be read is as one of an older snapshot)
                    const mode = std.fmt.parseInt(Bits, why[folder_why.len..], 8) catch continue;
                    if (path.len > 1 and path[path.len - 1] == '/') try dirs.append(arena, .{ .path = path[0 .. path.len - 1], .mode = mode & 0o777 });
                    continue;
                }
                try skipped.append(arena, .{ .why = why, .path = path });
                continue;
            }
            if (first.len != 64) return error.BadSnapshot;
            const size = std.fmt.parseInt(u64, parts.next() orelse return error.BadSnapshot, 10) catch return error.BadSnapshot;
            const exec = std.mem.eql(u8, parts.next() orelse return error.BadSnapshot, "x");
            const mtime = std.fmt.parseInt(i128, parts.next() orelse return error.BadSnapshot, 10) catch return error.BadSnapshot;
            const path = try util.unescapeField(arena, parts.next() orelse return error.BadSnapshot);
            const mode: ?Bits = if (parts.next()) |m| (std.fmt.parseInt(Bits, m, 8) catch return error.BadSnapshot) & 0o777 else null;
            try files.append(arena, .{ .path = path, .sha = first[0..64].*, .size = size, .exec = exec, .mtime = mtime, .mode = mode });
        }
        return .{ .header = head, .files = files.items, .skipped = skipped.items, .folders = dirs.items };
    }

    /// Snapshot `id`, which an undo or a restore took first, is what brings
    /// back what that one changed: a version like any other from now on.
    /// (Where it can't be written so, it pushes out none.)
    fn isWayBack(s: *Store, arena: std.mem.Allocator, fdir: []const u8, id: u64) !void {
        const path = try snapPath(arena, fdir, id);
        const text = try Io.Dir.cwd().readFileAlloc(s.io, path, arena, .limited(256 << 20));
        const at = std.mem.indexOf(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse return], own_mark ++ "}") orelse return;
        try util.writeReplace(s.io, path, try std.mem.concat(arena, u8, &.{ text[0..at], text[at + own_mark.len ..] }));
    }

    /// Whether it is gone now.
    fn deleteSnapshot(s: *Store, arena: std.mem.Allocator, fdir: []const u8, id: u64) bool {
        const p = snapPath(arena, fdir, id) catch return false;
        Io.Dir.cwd().deleteFile(s.io, p) catch |e| return e == error.FileNotFound;
        return true;
    }

    /// The files a damaged snapshot still names, for `prune` alone: each
    /// line of it that begins as a file's does.
    fn legible(s: *Store, arena: std.mem.Allocator, fdir: []const u8, id: u64) ![]const File {
        const text = try Io.Dir.cwd().readFileAlloc(s.io, try snapPath(arena, fdir, id), arena, .limited(256 << 20));
        var out: std.ArrayList(File) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        lines: while (it.next()) |line| {
            if (line.len < 65 or line[64] != '\t') continue;
            for (line[0..64]) |c| if (!std.ascii.isHex(c)) continue :lines;
            const size = line[65 .. std.mem.indexOfScalarPos(u8, line, 65, '\t') orelse line.len];
            try out.append(arena, .{ .path = "", .sha = line[0..64].*, .size = std.fmt.parseInt(u64, size, 10) catch 0, .exec = false, .mtime = 0 });
        }
        return out.items;
    }

    fn objectPath(s: *Store, arena: std.mem.Allocator, sha: [64]u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ s.dir, "objects", sha[0..2], &sha });
    }

    /// Whether the store has object `sha`, of `size` bytes. (One that is
    /// damaged and has another size is stored anew.)
    fn hasObject(s: *Store, arena: std.mem.Allocator, sha: [64]u8, size: u64) bool {
        const p = s.objectPath(arena, sha) catch return false;
        const st = Io.Dir.cwd().statFile(s.io, p, .{}) catch return false;
        return st.size == size;
    }

    const Stored = struct { sha: [64]u8, size: u64, new_bytes: u64 };
    /// An object, and what the open file it was read from is.
    const StoredFile = struct { sha: [64]u8, size: u64, new_bytes: u64, st: Io.File.Stat };

    /// The folder the file read last for a snapshot is in, kept open for
    /// the next (files come folder by folder).
    const Reading = struct {
        dir: []const u8 = "",
        held: ?Held = null,

        fn close(r: *Reading, io: Io) void {
            if (r.held) |h| h.close(io);
            r.held = null;
        }
    };

    /// Stores the file `rel` of the kept folder open as `top` as an object.
    /// It is opened from its folder's handle as what it is, and that folder
    /// is reached from `top` through no symbolic link (`openDown`): what is
    /// swapped for a link while the snapshot is taken is not read. Its time
    /// and permission bits are those of the very file that is read: another
    /// may have taken its place since it was looked at.
    fn storeAt(s: *Store, arena: std.mem.Allocator, top: Io.Dir, reading: *Reading, rel: []const u8) !StoredFile {
        if (s.take_hook) |hook| hook(rel);
        const dir = std.fs.path.dirnamePosix(rel) orelse "";
        if (reading.held == null or !std.mem.eql(u8, reading.dir, dir)) {
            reading.close(s.io);
            reading.held = try s.openDown(arena, top, dir, null);
            reading.dir = dir;
        }
        const name = std.fs.path.basenamePosix(rel);
        // (Windows opens what a link leads to: a look first, as for a folder)
        if (builtin.os.tag == .windows and s.linkAt(reading.held.?.dir, name)) return error.LinkOnTheWay;
        var in = try reading.held.?.dir.openFile(s.io, name, .{ .follow_symlinks = false, .allow_directory = false });
        defer in.close(s.io);
        const st = try in.stat(s.io);
        if (st.kind != .file) return error.NotAFile;
        const got = try s.storeObject(arena, in);
        return .{ .sha = got.sha, .size = got.size, .new_bytes = got.new_bytes, .st = st };
    }

    /// Stores the open file `in` as an object: cloned where the file system
    /// can, then hashed from the clone; else copied while hashing what is
    /// copied. Either way the name is the hash of what was stored.
    fn storeObject(s: *Store, arena: std.mem.Allocator, in: Io.File) !Stored {
        const objects = try std.fs.path.join(arena, &.{ s.dir, "objects" });
        try Io.Dir.cwd().createDirPath(s.io, objects);
        var rnd: [8]u8 = undefined;
        s.io.random(&rnd);
        const tmp = try std.fmt.allocPrint(arena, "{s}{c}.tmp-{s}", .{ objects, std.fs.path.sep, &std.fmt.bytesToHex(rnd, .lower) });
        var kept = false;
        defer if (!kept) Io.Dir.cwd().deleteFile(s.io, tmp) catch {};
        const cloned = if (s.clone) |c| c(s.io, in, tmp) catch false else false;
        const h = if (cloned) try hashFile(s.io, tmp) else try copyHashing(s.io, in, tmp);
        const dst = try s.objectPath(arena, h.sha);
        if (s.hasObject(arena, h.sha, h.size)) return .{ .sha = h.sha, .size = h.size, .new_bytes = 0 };
        try Io.Dir.cwd().createDirPath(s.io, std.fs.path.dirname(dst).?);
        try Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), dst, s.io);
        kept = true;
        return .{ .sha = h.sha, .size = h.size, .new_bytes = h.size };
    }

    /// Deletes the objects `refs` does not name, and temporary files.
    fn deleteUnnamed(s: *Store, arena: std.mem.Allocator, refs: anytype) !usize {
        const objects = try std.fs.path.join(arena, &.{ s.dir, "objects" });
        var d = Io.Dir.cwd().openDir(s.io, objects, .{ .iterate = true }) catch return 0;
        defer d.close(s.io);
        var n: usize = 0;
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind == .file) {
                // a take cut off before it renamed its object
                if (std.mem.startsWith(u8, e.name, ".tmp-")) d.deleteFile(s.io, e.name) catch {};
                continue;
            }
            if (e.kind != .directory or e.name.len != 2) continue;
            var sub = d.openDir(s.io, e.name, .{ .iterate = true }) catch continue;
            defer sub.close(s.io);
            var sit = sub.iterate();
            var gone: std.ArrayList([]const u8) = .empty;
            while (try sit.next(s.io)) |o| {
                if (o.kind != .file or refs.contains(o.name)) continue;
                try gone.append(arena, try arena.dupe(u8, o.name));
            }
            for (gone.items) |name| {
                sub.deleteFile(s.io, name) catch continue;
                n += 1;
            }
        }
        return n;
    }

    /// Whether the plain file `name` in the open folder `dir`, seen there as
    /// `st`, is the one the snapshot taken first has at `rel`: written over
    /// or deleted, only that snapshot has it. Told by its size and time; by
    /// its content when they differ, or when something was done to it so
    /// late that they say nothing (as for a take).
    fn asTaken(s: *Store, dir: Io.Dir, name: []const u8, rel: []const u8, st: Io.File.Stat, made: *const Back) !void {
        const had = (if (made.stood) |x| x.files.get(rel) else null) orelse return error.ChangedMeanwhile;
        const window: i128 = @as(i128, made.stood_at - 2) * std.time.ns_per_s;
        if (st.size == had.size and st.mtime.nanoseconds == had.mtime and untouchedSince(st) < window) return;
        var in = try s.openSeen(dir, name, st);
        defer in.close(s.io);
        if (!std.mem.eql(u8, &(try hashOpen(s.io, in)).sha, &had.sha)) return error.ChangedMeanwhile;
    }

    /// Whether the other files of the database `rel` is of, in the open
    /// folder `dir`, are as the snapshot taken first has them, by size and
    /// time, but for those that went back by now: a program that writes its
    /// newest into one of them has a database that is neither the old one
    /// nor its own when the others go back. And whether each that is to go
    /// too can (`canGo`): one that stays keeps all that is still there.
    fn othersStill(s: *Store, arena: std.mem.Allocator, dir: Io.Dir, rel: []const u8, made: *const Back) !void {
        const stood = made.stood orelse return;
        const key = dbOf(rel);
        if (key.len == 0 or key[key.len - 1] == '/') return;
        var all: [1 + side_suffixes.len][]const u8 = undefined;
        var n: usize = 0;
        for (&all, [_][]const u8{""} ++ side_suffixes) |*m, sfx| {
            m.* = try std.mem.concat(arena, u8, &.{ key, sfx });
            n += @intFromBool(made.goes.contains(m.*));
        }
        if (n > 1) {
            // (its own reason before that of another)
            try s.canGo(arena, dir, rel, made);
            if (made.stays.contains(key)) return error.DatabaseStays;
        }
        for (all) |m| {
            if (std.mem.eql(u8, m, rel) or made.done.contains(m)) continue;
            s.canGo(arena, dir, m, made) catch return error.DatabaseStays;
            if (stood.out(m) != null) continue;
            const had = stood.files.get(m);
            const st = dir.statFile(s.io, std.fs.path.basenamePosix(m), .{ .follow_symlinks = false }) catch |e| {
                if (had == null and e == error.FileNotFound) continue;
                return error.DatabaseChanged;
            };
            if (had) |x| {
                if (st.kind == .file and st.size == x.size and st.mtime.nanoseconds == x.mtime) continue;
            } else if (st.kind != .file) continue;
            return error.DatabaseChanged;
        }
    }

    /// Whether the file `rel`, in the open folder `dir`, can go where it is to
    /// (`Back.goes`), as far as that is known before: its kept copy is there,
    /// and nothing keeps what stands there (`fileattrs.mayGo`).
    fn canGo(s: *Store, arena: std.mem.Allocator, dir: Io.Dir, rel: []const u8, made: *const Back) !void {
        const to = made.goes.get(rel) orelse return;
        if (to) |f| {
            var in = try s.openKept(arena, f.sha);
            in.close(s.io);
        }
        const name = std.fs.path.basenamePosix(rel);
        const st = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) {} else e;
        if (st.kind == .file) try fileattrs.mayGo(arena, s.io, dir, name, to == null);
    }

    /// Deletes the file `rel` in the kept folder open as `top` (at `root`),
    /// never through a link on the way.
    fn deleteBack(s: *Store, arena: std.mem.Allocator, looks: *Looks, root: []const u8, top: Io.Dir, rel: []const u8, snap: *const std.StringHashMapUnmanaged(File), made: *Back) !void {
        if (try s.onNewDrive(arena, looks, root, rel, snap)) return error.NewDrive;
        const up = try s.openDown(arena, top, std.fs.path.dirnamePosix(rel) orelse "", null);
        defer up.close(s.io);
        const name = std.fs.path.basenamePosix(rel);
        const st = try up.dir.statFile(s.io, name, .{ .follow_symlinks = false });
        if (st.kind != .file) return error.NotAFile;
        try s.asTaken(up.dir, name, rel, st, made);
        try s.othersStill(arena, up.dir, rel, made);
        try s.stillThere(up.dir, name, st);
        if (fileattrs.remove) |remove| try remove(s.gpa, s.io, up.dir, name, st) else try up.dir.deleteFile(s.io, name);
        made.done.putAssumeCapacity(rel, {});
    }

    /// Once more, right before what stood at `name` in the open folder `dir`
    /// (`there`; null: nothing) is deleted or another file takes its place:
    /// what was typed into it, or moved there, since that look is in no
    /// snapshot. (Between this look and the next call nothing can tell. On
    /// Windows `fileattrs.replace` and `fileattrs.remove` look again, with the
    /// file closed to writers.)
    fn stillThere(s: *Store, dir: Io.Dir, name: []const u8, there: ?Io.File.Stat) !void {
        const now = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| return if (there == null and e == error.FileNotFound) {} else error.ChangedMeanwhile;
        if (there == null or !fileattrs.same(now, there.?)) return error.ChangedMeanwhile;
    }

    /// Writes file `f` of a snapshot back into the kept folder open as
    /// `top`: whole under another name beside its place, then renamed into
    /// it (`writeBeside`). So its own name never has half of it, and what
    /// stood there stays as it was when the write fails (a full disk); the
    /// other file goes then. Its folder is reached from `top` through no
    /// symbolic link (`openDown`), and the file is made, given its mode and
    /// renamed by that folder's handle and its own, never by a path: what is
    /// swapped for a link meanwhile is not gone through. The folders made on
    /// its way get their modes from `made`. Nothing there is touched before
    /// the copy is whole; `begun`: something was, and the file did not get
    /// there.
    ///
    /// A folder that takes no new file: where a plain file stands in the
    /// place (it could always be written over), or the folder is read-only
    /// as the snapshot has it (a file of it is missing), harness lets its
    /// owner write in it for that moment, on the folder's own handle, and
    /// takes that back on every way out; nothing for its group or others.
    /// Where the folder isn't harness's to change the file is not put back.
    fn writeBack(s: *Store, arena: std.mem.Allocator, top: Io.Dir, f: File, begun: *bool, made: *Back) !void {
        // (its kept copy first: without it nothing is made or touched)
        {
            var in = try s.openKept(arena, f.sha);
            in.close(s.io);
        }
        const in_dir = std.fs.path.dirnamePosix(f.path) orelse "";
        const up = try s.openDown(arena, top, in_dir, made);
        defer up.close(s.io);
        const name = std.fs.path.basenamePosix(f.path);
        // a link where the file was is replaced by the file, never followed;
        // a folder there only when no file is in it
        const there: ?Io.File.Stat = up.dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch |e| if (e == error.FileNotFound) null else return e;
        if (there) |st| switch (st.kind) {
            .file, .sym_link, .directory => {},
            else => return error.NotAFile,
        };
        const plain = if (there) |st| st.kind == .file else false;
        if (plain) try s.asTaken(up.dir, name, f.path, there.?, made);
        s.writeBeside(up.dir, f, there, begun, made) catch |e| {
            if (!has_exec or !notAllowed(e)) return e;
            var own = s.stepInto(up.dir, ".", true) catch return e;
            defer own.close(s.io);
            const all = modeBits(own.stat(s.io) catch return e);
            const now = all & 0o777;
            // (it can be written in: the refusal is of something else)
            if (now & 0o300 == 0o300) return e;
            const as_kept = if (made.modes.get(in_dir)) |m| m == now else false;
            if (!plain and !as_kept) return e;
            try made.roomForOne(arena);
            s.set_dir_bits(s.io, own, all | 0o300) catch return e;
            defer s.set_dir_bits(s.io, own, all) catch made.keepsBits(in_dir);
            return s.writeBeside(up.dir, f, there, begun, made);
        };
    }

    fn notAllowed(e: anyerror) bool {
        return e == error.AccessDenied or e == error.PermissionDenied;
    }

    /// Writes the file whole under another name in its folder `dir`, then
    /// puts it in its place. The file is a new one. It ends with the
    /// permission bits the snapshot has for it; where the snapshot has none
    /// (an older one), with those of the file it replaces and the snapshot's
    /// executable bit. Until it is whole it is its owner's alone. Of a file
    /// it replaces it has the owner, group, attributes and access list,
    /// before its first byte (`fileattrs.carry`; error.NotAsItWas when it
    /// can't have them). Where it is the group alone that can't be given (a
    /// file that was made in /tmp and moved here), it has the one the system
    /// gives it, and that may do no more than all others may, who are now
    /// those of the old group too. Where no file is replaced the snapshot's
    /// bits stay whole, for the group the system gives: a snapshot has none.
    fn writeBeside(s: *Store, dir: Io.Dir, f: File, there: ?Io.File.Stat, begun: *bool, made: *const Back) !void {
        // (what one file needs is given back before the next)
        var one: std.heap.ArenaAllocator = .init(s.gpa);
        defer one.deinit();
        const arena = one.allocator();
        const name = std.fs.path.basenamePosix(f.path);
        const plain = if (there) |st| st.kind == .file else false;
        const old: ?Io.File = if (has_exec and plain) try s.openSeen(dir, name, there.?) else null;
        defer if (old) |x| x.close(s.io);
        const had: ?Bits = if (old) |x| bitsOf(try x.stat(s.io)) else null;
        const known = f.mode orelse had;
        var rnd: [beside_digits / 2]u8 = undefined;
        s.io.random(&rnd);
        const beside = beside_prefix.* ++ std.fmt.bytesToHex(rnd, .lower);
        const tmp: []const u8 = &beside;
        // (a new file of that name alone: nothing that is there is opened)
        var out = try dir.createFile(s.io, tmp, .{ .exclusive = true, .permissions = if (has_exec) if (known) |m| .fromMode(m & 0o700 | 0o600) else .default_file else .default_file });
        var stays = false;
        defer if (!stays) s.discard(dir, tmp) catch {};
        // (on Windows it goes by this handle, whatever the old one's access
        // list forbids: it has that list before its first byte)
        var new: ?Io.File = null;
        defer if (new) |x| {
            if (!stays) fileattrs.drop(x);
            x.close(s.io);
        };
        {
            defer out.close(s.io);
            if (plain) if (fileattrs.begin) |begin| {
                new = try begin(arena, s.io, dir, tmp, name);
            };
            var group = true;
            if (old) |x| {
                group = try s.carry(s.gpa, s.io, x, out);
                // (an access list may have brought bits of its own)
                if (known) |m| try s.bitsTo(out, m & 0o700 | 0o600);
            }
            try s.fill(arena, out, f.sha);
            if (has_exec) {
                const want = f.mode orelse withExec(had orelse bitsOf(try out.stat(s.io)).?, f.exec);
                try s.bitsTo(out, if (group) want else want & (0o707 | (want & 0o007) << 3));
            }
        }
        try s.othersStill(arena, dir, f.path, made);
        if (there == null or there.?.kind != .directory) try s.stillThere(dir, name, there);
        if (there) |st| switch (st.kind) {
            .directory => {
                try s.deleteEmpty(arena, dir, name);
                begun.* = true;
            },
            // (Windows renames no file onto a link to a folder)
            .sym_link => if (builtin.os.tag == .windows) {
                try dir.deleteFile(s.io, name);
                begun.* = true;
            },
            else => {},
        };
        if (plain) if (s.replace) |replace| {
            // (nothing of either is changed on an error)
            try replace(arena, s.io, dir, new, tmp, name, there.?);
            stays = true;
            return;
        };
        // Where nothing was, or a folder that is gone by now, a file that
        // was made there within that one call is not replaced either, where
        // the file system can tell.
        if (there == null or there.?.kind == .directory) {
            if (Io.Dir.renamePreserve(dir, tmp, dir, name, s.io)) {
                stays = true;
                return;
            } else |e| if (e == error.PathAlreadyExists) return error.ChangedMeanwhile;
        }
        try Io.Dir.rename(dir, tmp, dir, name, s.io);
        stays = true;
    }

    /// Deletes harness's own file `tmp` in the open folder `dir`; an access
    /// list it took over may forbid that, and goes first.
    fn discard(s: *Store, dir: Io.Dir, tmp: []const u8) !void {
        if (dir.deleteFile(s.io, tmp)) return else |e| if (!mac_lists) return e;
        {
            var f = try dir.openFile(s.io, tmp, .{ .follow_symlinks = false, .allow_directory = false });
            defer f.close(s.io);
            try fileattrs.bare(f);
        }
        try dir.deleteFile(s.io, tmp);
    }

    /// Sets the permission bits of the open file `out`, where it has others.
    fn bitsTo(s: *Store, out: Io.File, bits: Bits) !void {
        if (bitsOf(try out.stat(s.io)) != bits) try out.setPermissions(s.io, .fromMode(bits));
    }

    /// Writes the kept copy `sha` into the open file `out`, from its start.
    /// error.CopyDamaged: it is not what its name says any more, and so not
    /// what is to go back.
    fn fill(s: *Store, arena: std.mem.Allocator, out: Io.File, sha: [64]u8) !void {
        var in = try s.openKept(arena, sha);
        defer in.close(s.io);
        var h = Sha256.init(.{});
        var at: u64 = 0;
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const got = try readSome(in, s.io, &buf);
            if (got == 0) break;
            h.update(buf[0..got]);
            try s.write_out(s.io, out, buf[0..got], at);
            at += got;
        }
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(h.finalResult(), .lower), &sha)) return error.CopyDamaged;
    }

    /// Opens the kept copy `sha`.
    fn openKept(s: *Store, arena: std.mem.Allocator, sha: [64]u8) !Io.File {
        return Io.Dir.cwd().openFile(s.io, try s.objectPath(arena, sha), .{}) catch |e| if (e == error.FileNotFound) error.NotKept else e;
    }

    /// Opens the plain file `name` in the open folder `dir`: the one `seen`
    /// there, and nothing that a link leads to.
    fn openSeen(s: *Store, dir: Io.Dir, name: []const u8, seen: Io.File.Stat) !Io.File {
        var out = try dir.openFile(s.io, name, .{ .follow_symlinks = false, .allow_directory = false });
        errdefer out.close(s.io);
        const st = try out.stat(s.io);
        if (st.kind != .file or st.inode != seen.inode) return error.NotTheSame;
        return out;
    }

    /// What goes back from one snapshot: its folders' modes (`Snap.modes`),
    /// for those that are made again, and of those the ones harness could
    /// not get into or write in with the mode they had: they get it when
    /// all is written (`seal`).
    const Back = struct {
        modes: Modes = .empty,
        late: std.ArrayList(Late) = .empty,
        /// The files as the snapshot taken first has them: what stood there.
        stood: ?*const Maps = null,
        /// What each file is to become, by path; null: it is to be deleted.
        goes: std.StringHashMapUnmanaged(?File) = .empty,
        /// The files that went back or were deleted by now, by path.
        done: std.StringHashMapUnmanaged(void) = .empty,
        /// The databases (`dbOf`) that a file of could not go back.
        stays: std.StringHashMapUnmanaged(void) = .empty,
        /// When that one was taken.
        stood_at: i64 = 0,
        /// The folders, by path, that have other permission bits now than
        /// they had: harness set them for the write, and could not set them
        /// back (`looseTo` says so).
        loose: std.StringArrayHashMapUnmanaged(void) = .empty,

        /// Room for what is told of `n` files.
        fn roomFor(b: *Back, arena: std.mem.Allocator, n: usize) !void {
            inline for (.{ &b.goes, &b.done, &b.stays }) |m| try m.ensureTotalCapacity(arena, @intCast(n));
        }

        /// Room in `loose` for one more, and for each of `late`: before
        /// the bits of a folder are touched.
        fn roomForOne(b: *Back, arena: std.mem.Allocator) !void {
            try b.loose.ensureUnusedCapacity(arena, b.late.items.len + 1);
        }

        fn keepsBits(b: *Back, path: []const u8) void {
            b.loose.putAssumeCapacity(path, {});
        }

        /// Names those folders among what `failed`; `base`: the kept folder
        /// as the paths there begin.
        fn looseTo(b: *Back, arena: std.mem.Allocator, base: []const u8, failed: *std.ArrayList(Failed)) void {
            for (b.loose.keys()) |path| {
                const above = if (base.len > 0 and path.len > 0) "/" else "";
                const shown = std.fmt.allocPrint(arena, "{s}{s}{s}/", .{ if (base.len + path.len > 0) base else ".", above, path }) catch path;
                failed.append(arena, .{ .path = shown, .why = "its permission bits could not be set back" }) catch return;
            }
        }

        /// A folder that was made, by its path in the kept folder ("": that
        /// folder itself), the mode it is to end with, and what the system
        /// knows it by: only that very folder gets the mode.
        const Late = struct { path: []const u8, mode: Bits, inode: Io.File.INode };
    };

    /// A folder's handle, and whether it is the holder's to close (the kept
    /// folder's own stays open for all that goes back into it).
    const Held = struct {
        dir: Io.Dir,
        own: bool = true,

        fn close(h: Held, io: Io) void {
            if (h.own) h.dir.close(io);
        }
    };

    /// Whether `name` in the open folder `in` is a symbolic link.
    fn linkAt(s: *Store, in: Io.Dir, name: []const u8) bool {
        const st = in.statFile(s.io, name, .{ .follow_symlinks = false }) catch return false;
        return st.kind == .sym_link;
    }

    /// Opens the folder `name` in the open folder `in` as what it is: a
    /// symbolic link there is never followed (error.LinkOnTheWay), a file is
    /// error.NotAFolder. `whole`: to read its entries or set its mode.
    fn stepInto(s: *Store, in: Io.Dir, name: []const u8, whole: bool) !Io.Dir {
        // Windows opens the link itself as a folder when told not to follow
        // it, so there a look comes first, as it did before there were
        // handles here: a link put there between the look and the opening
        // is not told from a folder on Windows.
        if (builtin.os.tag == .windows and s.linkAt(in, name)) return error.LinkOnTheWay;
        return in.openDir(s.io, name, .{ .follow_symlinks = false, .iterate = whole }) catch |e| switch (e) {
            // (macOS and Linux say it differently of a link: told from a file
            // for the words alone)
            error.SymLinkLoop, error.NotDir => if (s.linkAt(in, name)) error.LinkOnTheWay else error.NotAFolder,
            else => e,
        };
    }

    /// Opens the folder `rel` (`/` between its parts; "": `top` itself)
    /// under the open folder `top`, a part at a time and through no
    /// symbolic link. With `made`, a part that is missing is made, with the
    /// mode it has for it, and so are those under it.
    fn openDown(s: *Store, arena: std.mem.Allocator, top: Io.Dir, rel: []const u8, made: ?*Back) !Held {
        var at: Held = .{ .dir = top, .own = false };
        errdefer at.close(s.io);
        if (rel.len == 0) return at;
        var from: usize = 0;
        while (from <= rel.len) {
            const end = std.mem.indexOfScalarPos(u8, rel, from, '/') orelse rel.len;
            const next = s.stepInto(at.dir, rel[from..end], false) catch |e| switch (e) {
                error.FileNotFound => try s.makeFolder(arena, made orelse return e, at.dir, rel[from..end], rel[0..end]),
                else => return e,
            };
            at.close(s.io);
            at = .{ .dir = next };
            from = end + 1;
        }
        return at;
    }

    /// Makes the folder `name`, which is not there, in the open folder `in`
    /// and opens it. Where `made` has a mode for `rel`, its path in the
    /// snapshot, it gets those bits, at no time more: set on the handle
    /// of the folder that was made, never by its path.
    fn makeFolder(s: *Store, arena: std.mem.Allocator, made: *Back, in: Io.Dir, name: []const u8, rel: []const u8) !Io.Dir {
        if (has_exec) if (made.modes.get(rel)) |m| {
            // harness has to get in and write there: what it adds for that is
            // its owner's alone, and goes again in `seal`
            const open = m | 0o700;
            const path = try arena.dupe(u8, rel);
            try made.late.ensureUnusedCapacity(arena, 1);
            try made.roomForOne(arena);
            try in.createDir(s.io, name, .fromMode(open));
            // (one that can't be given its bits is not left there: the next
            // try would take it for one that is there, and leave them. One
            // that can't go either is named)
            errdefer in.deleteDir(s.io, name) catch made.keepsBits(path);
            var dir = try s.stepInto(in, name, true);
            errdefer dir.close(s.io);
            const st = try dir.stat(s.io);
            // (what it has from the folder over it, its setgid bit on Linux)
            const from = modeBits(st) & 0o7000;
            // (the process's mask may have taken bits from it)
            try s.set_dir_bits(s.io, dir, from | open);
            if (open != m) made.late.appendAssumeCapacity(.{ .path = path, .mode = from | m, .inode = st.inode });
            return dir;
        };
        try in.createDir(s.io, name, .default_dir);
        return s.stepInto(in, name, false);
    }

    /// The folders made with more than they had (`makeFolder`) get their
    /// own mode, the innermost first: each found again from `top` through
    /// no symbolic link, and only when it is the folder that was made. One
    /// that can't get it is named (`Back.loose`).
    fn seal(s: *Store, arena: std.mem.Allocator, top: ?Io.Dir, made: *Back) void {
        defer made.late.clearRetainingCapacity();
        const dir = top orelse return;
        if (has_exec) {
            var i = made.late.items.len;
            while (i > 0) : (i -= 1) s.sealOne(arena, dir, made.late.items[i - 1]) catch made.keepsBits(made.late.items[i - 1].path);
        }
    }

    fn sealOne(s: *Store, arena: std.mem.Allocator, top: Io.Dir, d: Back.Late) !void {
        if (d.path.len == 0) {
            if ((try top.stat(s.io)).inode != d.inode) return error.NotAFolder;
            return s.set_dir_bits(s.io, top, d.mode);
        }
        const up = try s.openDown(arena, top, std.fs.path.dirnamePosix(d.path) orelse "", null);
        defer up.close(s.io);
        var dir = try s.stepInto(up.dir, std.fs.path.basenamePosix(d.path), true);
        defer dir.close(s.io);
        if ((try dir.stat(s.io)).inode != d.inode) return error.NotAFolder;
        try s.set_dir_bits(s.io, dir, d.mode);
    }

    /// Opens the kept folder `name`, at `root`, as what it is: from the
    /// workspace down a folder at a time and through no symbolic link (the
    /// workspace itself and an environment's home, harness's own, from the
    /// folder over them). With `made`, it is made again where it is gone,
    /// with those over it and the mode `made` has for it. All that undo and
    /// restore make, write, delete or change the mode of is reached from
    /// this handle. The caller closes it.
    fn openRoot(s: *Store, arena: std.mem.Allocator, name: []const u8, root: []const u8, made: ?*Back) !Io.Dir {
        const below = if (std.mem.eql(u8, name, "/") or std.mem.startsWith(u8, name, "env:")) std.fs.path.basename(root) else name;
        var over: []const u8 = root;
        for (0..1 + std.mem.count(u8, below, "/")) |_| over = std.fs.path.dirname(over) orelse return error.NotAFolder;
        if (made != null) try Io.Dir.cwd().createDirPath(s.io, over);
        var from = try Io.Dir.cwd().openDir(s.io, over, .{});
        defer from.close(s.io);
        // (those over it are no folders of the snapshot's)
        var plain: Back = .{};
        const up = try s.openDown(arena, from, std.fs.path.dirnamePosix(below) orelse "", if (made != null) &plain else null);
        defer up.close(s.io);
        const last = std.fs.path.basenamePosix(below);
        return s.stepInto(up.dir, last, true) catch |e| switch (e) {
            error.FileNotFound => s.makeFolder(arena, made orelse return e, up.dir, last, ""),
            else => e,
        };
    }

    /// What is said of a folder `openRoot` couldn't make.
    fn cantMake(arena: std.mem.Allocator, e: anyerror) ![]const u8 {
        return std.fmt.allocPrint(arena, "the folder is gone and can't be made: {s}", .{switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AccessDenied, error.PermissionDenied => "not allowed",
            else => whyNot(e),
        }});
    }

    /// Every folder from `root` to `rel`'s must be a folder, never a
    /// symbolic link. For a look alone: what is changed goes by handles
    /// (`openDown`).
    fn checkWay(s: *Store, arena: std.mem.Allocator, root: []const u8, rel: []const u8) !void {
        const parent = std.fs.path.dirnamePosix(rel) orelse return;
        var at: []const u8 = root;
        var parts = std.mem.splitScalar(u8, parent, '/');
        while (parts.next()) |part| {
            at = try std.fs.path.join(arena, &.{ at, part });
            const st = try Io.Dir.cwd().statFile(s.io, at, .{ .follow_symlinks = false });
            if (st.kind == .sym_link) return error.LinkOnTheWay;
            if (st.kind != .directory) return error.NotAFolder;
        }
    }

    const Found = struct {
        files: std.ArrayList(FoundFile) = .empty,
        skipped: std.ArrayList(Skipped) = .empty,
        refused: ?[]const u8 = null,
        missing: bool = false,
        /// The folders gone into, and the folder's own mode.
        folders: std.ArrayList(Folder) = .empty,
        mode: ?Bits = null,
    };
    const FoundFile = struct { path: []const u8, size: u64, mtime: i128, since: i128, exec: bool, mode: ?Bits };

    fn unseen(s: *Store, what: Unseen, rel: []const u8) bool {
        return if (s.take_fails) |fails| fails(what, rel) else false;
    }

    /// What entry `name` of the open folder `dir` is (`rel` in the kept
    /// folder), itself and not what a link there leads to.
    fn lookAt(s: *Store, dir: Io.Dir, name: []const u8, rel: []const u8) !Io.File.Stat {
        if (s.unseen(.look, rel)) return error.InputOutput;
        return dir.statFile(s.io, name, .{ .follow_symlinks = false });
    }

    /// The files a snapshot of `src`, open as `top`, keeps, and those it
    /// names as skipped. Links are never followed: every folder is opened
    /// from its parent's handle as what it is (`stepInto`), so one that is
    /// a link by then (something else at work there) is named as a link and
    /// not gone into.
    fn walk(s: *Store, arena: std.mem.Allocator, src: Source, top: Io.Dir) !Found {
        var found: Found = .{};
        found.mode = bitsOf(top.stat(s.io) catch return error.CantBeRead);
        var total: u64 = 0;
        try s.walkIn(arena, src, top, "", &found, &total);
        return found;
    }

    /// `walk`, of the open folder `dir` (`rel` in the kept folder; "": it)
    /// and the folders in it. Nothing is passed over in silence: what can't
    /// be looked at is named as left out with why ("unreadable"; "link" or
    /// "other" for what is no file by the time it is looked at), and a
    /// folder whose entries can't be read on is named itself, so that all
    /// in it counts as left out. An undo compares with this: a file the
    /// snapshot does not know of would be taken for one a run made. When it
    /// is the kept folder's own entries that can't be read, there is no
    /// snapshot (error.CantBeRead), not a part of one.
    ///
    /// A file that harness was writing back when it was killed
    /// (`isBeside`) is no one's: it is deleted, by the folder's handle and
    /// once the folder is read, or named as left out where it can't be. (One
    /// process at a time holds the store, so none is being written now.)
    fn walkIn(s: *Store, arena: std.mem.Allocator, src: Source, dir: Io.Dir, rel: []const u8, found: *Found, total: *u64) !void {
        var ours: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (true) {
            const read_on: anyerror!?Io.Dir.Entry = if (s.unseen(.list, rel)) error.InputOutput else it.next(s.io);
            const entry = (read_on catch {
                if (rel.len == 0) return error.CantBeRead;
                try found.skipped.append(arena, .{ .path = rel, .why = "unreadable" });
                return;
            }) orelse break;
            const path = if (rel.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, entry.name });
            const name = std.fs.path.basenamePosix(path);
            const kind = if (entry.kind != .unknown) entry.kind else (s.lookAt(dir, name, path) catch {
                try found.skipped.append(arena, .{ .path = path, .why = "unreadable" });
                continue;
            }).kind;
            switch (kind) {
                .directory => {
                    if (std.mem.eql(u8, name, ".git")) {
                        try found.skipped.append(arena, .{ .path = path, .why = "git" });
                        continue;
                    }
                    if (try skippedBy(arena, src, path, name)) {
                        try found.skipped.append(arena, .{ .path = path, .why = "skip" });
                        continue;
                    }
                    if (s.take_hook) |hook| hook(path);
                    var sub = s.stepInto(dir, name, true) catch |e| {
                        const err: anyerror = e;
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try found.skipped.append(arena, .{ .path = path, .why = if (err == error.LinkOnTheWay) "link" else "unreadable" });
                        continue;
                    };
                    defer sub.close(s.io);
                    if (has_exec) {
                        // (without its bits it could be made again open to more)
                        const st = sub.stat(s.io) catch {
                            try found.skipped.append(arena, .{ .path = path, .why = "unreadable" });
                            continue;
                        };
                        try found.folders.append(arena, .{ .path = path, .mode = bitsOf(st).? });
                    }
                    try s.walkIn(arena, src, sub, path, found, total);
                    if (found.refused != null) return;
                },
                .sym_link => try found.skipped.append(arena, .{ .path = path, .why = "link" }),
                .file => {
                    if (isBeside(name)) {
                        try ours.append(arena, path);
                        continue;
                    }
                    if (try skippedBy(arena, src, path, name)) {
                        try found.skipped.append(arena, .{ .path = path, .why = "skip" });
                        continue;
                    }
                    const st = s.lookAt(dir, name, path) catch {
                        try found.skipped.append(arena, .{ .path = path, .why = "unreadable" });
                        continue;
                    };
                    // (no file any more since the folder was read)
                    if (st.kind != .file) {
                        try found.skipped.append(arena, .{ .path = path, .why = if (st.kind == .sym_link) "link" else "other" });
                        continue;
                    }
                    if (st.size > s.max_file) {
                        try found.skipped.append(arena, .{ .path = path, .why = "big" });
                        continue;
                    }
                    total.* += st.size;
                    try found.files.append(arena, .{ .path = path, .size = st.size, .mtime = st.mtime.nanoseconds, .since = untouchedSince(st), .exec = execOf(st), .mode = bitsOf(st) });
                    if (found.files.items.len > s.max_files) {
                        found.refused = try std.fmt.allocPrint(arena, "over {d} files", .{s.max_files});
                        return;
                    }
                    if (total.* > s.max_bytes) {
                        found.refused = if (s.max_bytes % (1 << 20) == 0) try std.fmt.allocPrint(arena, "over {d} MiB", .{s.max_bytes >> 20}) else try std.fmt.allocPrint(arena, "over {d} bytes", .{s.max_bytes});
                        return;
                    }
                },
                else => try found.skipped.append(arena, .{ .path = path, .why = "other" }),
            }
        }
        for (ours.items) |path| {
            const name = std.fs.path.basenamePosix(path);
            // (a plain file, by a look of its own; a link put there since is
            // none, and is never gone through)
            if (s.lookAt(dir, name, path)) |st| {
                if (st.kind == .file) if (s.discard(dir, name)) continue else |_| {};
            } else |e| if (e == error.FileNotFound) continue;
            try found.skipped.append(arena, .{ .path = path, .why = "temporary" });
        }
    }
};

/// A file as it is now: absent, a file, or something else.
const Now = union(enum) {
    absent,
    file: struct { sha: [64]u8, size: u64, exec: bool, mode: ?Bits = null },
    other,
};

/// A snapshot's files, and what it left out with why, by path.
const Maps = struct {
    files: std.StringHashMapUnmanaged(File) = .empty,
    skipped: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// What the snapshot left out that covers `path`: itself, or a folder
    /// it is in.
    fn out(m: *const Maps, path: []const u8) ?[]const u8 {
        if (m.skipped.count() == 0) return null;
        var end = path.len;
        while (true) {
            if (m.skipped.contains(path[0..end])) return path[0..end];
            end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse return null;
        }
    }

    fn has(m: *const Maps, path: []const u8) bool {
        return m.files.contains(path) or m.skipped.contains(path);
    }
};

fn mapsOf(arena: std.mem.Allocator, files: []const File, skipped: []const Skipped) !Maps {
    var m: Maps = .{};
    for (files) |f| try m.files.put(arena, f.path, f);
    for (skipped) |x| try m.skipped.put(arena, x.path, x.why);
    return m;
}

/// The database that the side file `path` would be of, by its name; else
/// `path` itself.
fn dbOf(path: []const u8) []const u8 {
    for (side_suffixes) |sfx| if (std.mem.endsWith(u8, path, sfx)) return path[0 .. path.len - sfx.len];
    return path;
}

/// The group a path is restored with: the database file a side file belongs
/// to, when either snapshot has it or names it as left out; else the path
/// itself.
fn groupOf(path: []const u8, was: *const Maps, cur: *const Maps) []const u8 {
    for (side_suffixes) |sfx| {
        if (path.len <= sfx.len or !std.mem.endsWith(u8, path, sfx)) continue;
        const base = path[0 .. path.len - sfx.len];
        if (was.has(base) or cur.has(base)) return base;
    }
    return path;
}

/// What stays as it is, by the path it is named by.
const KeptNames = std.StringArrayHashMapUnmanaged(Stays);

fn keptAdd(arena: std.mem.Allocator, kept: *KeptNames, path: []const u8, why: []const u8) !void {
    const e = try kept.getOrPut(arena, path);
    if (e.found_existing) e.value_ptr.files += 1 else e.value_ptr.* = .{ .path = path, .why = why };
}

fn keptList(arena: std.mem.Allocator, kept: *const KeptNames) ![]const Stays {
    const out = try arena.dupe(Stays, kept.values());
    std.mem.sort(Stays, out, {}, struct {
        fn lt(_: void, x: Stays, y: Stays) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return out;
}

fn keptFiles(kept: []const Stays) usize {
    var n: usize = 0;
    for (kept) |k| n += k.files;
    return n;
}

/// Whether `now` is what a snapshot has for its path (null: none).
fn sameAs(now: Now, entry: ?File) bool {
    const e = entry orelse return now == .absent;
    return switch (now) {
        .file => |x| std.mem.eql(u8, &x.sha, &e.sha) and sameBits(x.mode, x.exec, e.mode, e.exec),
        .absent, .other => false,
    };
}

/// Whether two snapshots have the same for a path (null: none).
fn sameFile(x: ?File, y: ?File) bool {
    const a = x orelse return y == null;
    const b = y orelse return false;
    return std.mem.eql(u8, &a.sha, &b.sha) and sameBits(a.mode, a.exec, b.mode, b.exec);
}

/// A path in folder `base` ("" the workspace) as the workspace has it.
fn shownPath(arena: std.mem.Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    if (base.len == 0) return rel;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ base, rel });
}

fn sorted(arena: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const out = try arena.dupe([]const u8, names);
    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out;
}

/// Run `rid`'s pair in each folder of `table` (see `Store.pairsLocked`),
/// by folder name.
fn pairsIn(arena: std.mem.Allocator, table: []const Store.Heads, rid: u64) ![]const Store.Pair {
    var out: std.ArrayList(Store.Pair) = .empty;
    if (rid == 0) return out.items;
    for (table) |fo| {
        var p: Store.Pair = .{ .name = "" };
        for (fo.heads) |hd| {
            const h = hd.h;
            const mine = switch (h.when) {
                .after => h.rid == rid,
                .before => (h.rid == rid and h.parent == 0) or h.parent == rid,
                .hand, .tool => false,
            };
            if (!mine) continue;
            p.name = h.folder;
            if (h.when == .after) {
                p.after = hd.id;
                p.changed = h.changed;
            } else if (p.after == null) p.before = hd.id;
        }
        if (p.name.len > 0) try out.append(arena, p);
    }
    std.mem.sort(Store.Pair, out.items, {}, struct {
        fn lt(_: void, x: Store.Pair, y: Store.Pair) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out.items;
}

/// What changed from `old` to `now` (`before`: `old`'s id).
fn changesBetween(arena: std.mem.Allocator, before: ?u64, old: []const File, now: []const File) !Changes {
    var was: std.StringHashMapUnmanaged(File) = .empty;
    for (old) |f| try was.put(arena, f.path, f);
    var is: std.StringHashMapUnmanaged(void) = .empty;
    var added: std.ArrayList([]const u8) = .empty;
    var changed: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    for (now) |f| {
        try is.put(arena, f.path, {});
        if (was.get(f.path)) |o| {
            if (!std.mem.eql(u8, &o.sha, &f.sha) or !sameBits(o.mode, o.exec, f.mode, f.exec)) try changed.append(arena, f.path);
        } else try added.append(arena, f.path);
    }
    for (old) |f| if (!is.contains(f.path)) try removed.append(arena, f.path);
    return .{ .before = before, .added = added.items, .changed = changed.items, .removed = removed.items };
}

/// The snapshots a folder keeps: its section's `snapshots`, else 50.
fn keepFor(f: ?*const folders.Folders, name: []const u8) usize {
    const fs = f orelse return folders.default_keep;
    const folder = if (std.mem.eql(u8, name, "/")) "" else name;
    for (fs.sections) |s| {
        const n = s.snapshots orelse continue;
        if (n == 0) continue;
        if (if (fold) std.ascii.eqlIgnoreCase(s.folder, folder) else std.mem.eql(u8, s.folder, folder)) return n;
    }
    return folders.default_keep;
}

/// Whether a `skip` pattern matches the entry `rel` (from the snapshot's
/// folder) by its name or by its path from the pattern's section.
fn skippedBy(arena: std.mem.Allocator, src: Source, rel: []const u8, name: []const u8) !bool {
    if (src.skip.len == 0) return false;
    const full = if (src.base.len == 0) rel else try std.fmt.allocPrint(arena, "{s}/{s}", .{ src.base, rel });
    for (src.skip) |sk| {
        if (!folders.inFolder(full, sk.folder) or (sk.folder.len > 0 and full.len <= sk.folder.len)) continue;
        const from = if (sk.folder.len == 0) full else full[sk.folder.len + 1 ..];
        if (rules.globCase(sk.pattern, name, fold) or rules.globCase(sk.pattern, from, fold)) return true;
    }
    return false;
}

const own_mark = ",\"own\":true";

fn writeHeader(out: *std.ArrayList(u8), arena: std.mem.Allocator, h: Header) !void {
    try out.appendSlice(arena, "{\"folder\":");
    try util.jsonString(out, arena, h.folder);
    try out.print(arena, ",\"time\":{d},\"label\":", .{h.time});
    try util.jsonString(out, arena, h.label);
    try out.print(arena, ",\"rid\":{d},\"run\":", .{h.rid});
    try util.jsonString(out, arena, h.run);
    try out.appendSlice(arena, ",\"agent\":");
    try util.jsonString(out, arena, h.agent);
    try out.appendSlice(arena, ",\"by\":");
    try util.jsonString(out, arena, h.by);
    if (h.conversation.len > 0) {
        try out.appendSlice(arena, ",\"conversation\":");
        try util.jsonString(out, arena, h.conversation);
    }
    if (h.parent > 0) try out.print(arena, ",\"parent\":{d}", .{h.parent});
    try out.print(arena, ",\"when\":\"{s}\",\"files\":{d},\"changed\":{d},\"bytes\":{d}", .{ @tagName(h.when), h.files, h.changed, h.bytes });
    if (h.place) |x| try out.print(arena, ",\"place\":\"{s}\"", .{@tagName(x)});
    if (h.mode) |m| try out.print(arena, ",\"mode\":\"{o}\"", .{m});
    if (h.own) try out.appendSlice(arena, own_mark);
    try out.appendSlice(arena, "}\n");
}

fn parseHeader(arena: std.mem.Allocator, line: []const u8) !Header {
    const v = jv.parse(arena, line) orelse return error.BadSnapshot;
    const num = struct {
        fn of(x: ?jv.Value) u64 {
            const n = jv.int(x) orelse return 0;
            return if (n > 0) @intCast(n) else 0;
        }
    }.of;
    return .{
        .folder = jv.str(jv.get(v, "folder")) orelse return error.BadSnapshot,
        .time = jv.int(jv.get(v, "time")) orelse 0,
        .label = jv.str(jv.get(v, "label")) orelse "",
        .rid = num(jv.get(v, "rid")),
        .run = jv.str(jv.get(v, "run")) orelse "",
        .agent = jv.str(jv.get(v, "agent")) orelse "",
        .by = jv.str(jv.get(v, "by")) orelse "",
        .conversation = jv.str(jv.get(v, "conversation")) orelse "",
        .parent = num(jv.get(v, "parent")),
        .when = std.meta.stringToEnum(When, jv.str(jv.get(v, "when")) orelse "") orelse .hand,
        .files = @intCast(num(jv.get(v, "files"))),
        .changed = @intCast(num(jv.get(v, "changed"))),
        .bytes = num(jv.get(v, "bytes")),
        .place = std.meta.stringToEnum(Place, jv.str(jv.get(v, "place")) orelse ""),
        .mode = if (jv.str(jv.get(v, "mode"))) |m| if (std.fmt.parseInt(Bits, m, 8)) |x| x & 0o777 else |_| null else null,
        .own = jv.boolean(jv.get(v, "own")) orelse false,
    };
}

/// A walked entry's path with `/` between the parts.
fn relOf(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, p);
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, out, std.fs.path.sep, '/');
    return out;
}

/// A stored path (`/` between parts) as this system writes paths.
fn native(arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    if (std.fs.path.sep == '/') return rel;
    const out = try arena.dupe(u8, rel);
    std.mem.replaceScalar(u8, out, '/', std.fs.path.sep);
    return out;
}

/// How many folders below the workspace a folder's name says it is; the
/// workspace itself counts as one.
fn depth(name: []const u8) usize {
    return 1 + if (std.mem.eql(u8, name, "/")) 0 else std.mem.count(u8, name, "/");
}

/// Whether `p` is there, and whether a drive is mounted at it or at one of
/// the `up` - 1 folders over it. null: not known.
fn placeOf(io: Io, p: []const u8, up: usize) ?Place {
    _ = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch |e| return if (notThere(e)) .missing else null;
    const own = volumeOf(p) orelse return null;
    var over = p;
    for (0..up) |_| {
        over = std.fs.path.dirname(over) orelse break;
        if (own != volumeOf(over) orelse return null) return .mounted;
    }
    return .plain;
}

/// The number of the volume `p` is on; null: not known. (On Windows a drive
/// mounted at a folder is a link, and those are never gone through.)
fn volumeOf(p: []const u8) ?u64 {
    const z = std.posix.toPosixPath(p) catch return null;
    switch (builtin.os.tag) {
        .macos => {
            var st: std.c.Stat = undefined;
            if (std.c.fstatat(std.c.AT.FDCWD, &z, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
            return @as(u32, @bitCast(st.dev));
        },
        .linux => {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(linux.AT.FDCWD, &z, linux.AT.SYMLINK_NOFOLLOW, .{}, &st)) != .SUCCESS) return null;
            return (@as(u64, st.dev_major) << 32) | st.dev_minor;
        },
        else => return null,
    }
}

/// Whether nothing is at `p`, not even a link.
fn isGone(io: Io, p: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch |e| return notThere(e);
    return false;
}

/// Whether `e` says that nothing is at a path. A path that leads through a
/// file is not there either: macOS says FileNotFound for it, Linux NotDir.
fn notThere(e: anyerror) bool {
    return e == error.FileNotFound or e == error.NotDir;
}

fn isLink(io: Io, p: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

test "a_full_disk_is_told_in_words" {
    try std.testing.expectEqualStrings("the disk is full", whyNot(error.NoSpaceLeft));
    try std.testing.expectEqualStrings("the disk is full", whyNot(error.DiskQuota));
}

test "why_a_file_wasn_t_put_back_is_never_an_error_s_name" {
    for ([_]anyerror{ error.FileNotFound, error.NotKept, error.ReadOnlyFileSystem, error.NameTooLong, error.InputOutput, error.Unexpected, error.OutOfMemory, error.NoSuchThing }) |e| {
        const said = whyNot(e);
        try std.testing.expect(std.mem.indexOfScalar(u8, said, ' ') != null);
        try std.testing.expect(std.mem.indexOf(u8, said, @errorName(e)) == null);
    }
    try std.testing.expectEqualStrings("its kept copy is gone", whyNot(error.NotKept));
    try std.testing.expectEqualStrings("the disk is read-only", whyNot(error.ReadOnlyFileSystem));
}

/// Why a file could not be written back over what stands there.
fn whyNotBack(e: anyerror) []const u8 {
    return if (e == error.ChangedMeanwhile) "changed while it was being put back; left as it is" else whyNot(e);
}

/// Why a file could not be put back, in words for the owner.
pub fn whyNot(e: anyerror) []const u8 {
    return switch (e) {
        error.LinkOnTheWay, error.SymLinkLoop => "a symbolic link on the way",
        error.NotAFolder, error.NotDir => "a file is where a folder should be",
        error.FolderInTheWay, error.IsDir => "a folder is in the way",
        error.NewDrive => "on a drive the snapshot has no files of",
        error.NotAFile => "not a file",
        error.NotAsItWas => "a new file can't have its owner, attributes or access list",
        error.NotTheSame => "another file stands there now",
        error.ChangedMeanwhile => "changed meanwhile; left as it is",
        error.DatabaseChanged => "another file of its database changed meanwhile; left as it is",
        error.DatabaseStays => "another file of its database can't go back; left as it is",
        error.AccessDenied, error.PermissionDenied, error.FileBusy => "in use or not allowed",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full",
        error.CantBeRead => "it can't be read",
        error.NotKept => "its kept copy is gone",
        error.CopyDamaged => "its kept copy is damaged",
        error.BadSnapshot => "its file is damaged",
        error.FileNotFound => "it is not there",
        error.ReadOnlyFileSystem => "the disk is read-only",
        error.NameTooLong, error.BadPathName => "the disk can't take its name",
        error.FileTooBig => "the disk takes no file that big",
        error.InputOutput => "the disk answers with an error",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "too many files are open",
        error.OutOfMemory, error.SystemResources => "not enough memory",
        else => "the system answers with an error",
    };
}

/// Reads what comes next of `f` into `buf`; 0 at its end.
fn readSome(f: Io.File, io: Io, buf: []u8) !usize {
    return f.readStreaming(io, &.{buf}) catch |e| switch (e) {
        error.EndOfStream => 0,
        else => e,
    };
}

fn setDirBits(io: Io, dir: Io.Dir, mode: Bits) anyerror!void {
    if (has_exec) try dir.setPermissions(io, .fromMode(mode));
}

fn writeOut(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
    try out.writePositionalAll(io, bytes, at);
}

const Hashed = struct { sha: [64]u8, size: u64 };

fn hashFile(io: Io, path: []const u8) !Hashed {
    var f = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false });
    defer f.close(io);
    return hashOpen(io, f);
}

/// The same of a file that was opened just now.
fn hashOpen(io: Io, f: Io.File) !Hashed {
    var h = Sha256.init(.{});
    var size: u64 = 0;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const got = try readSome(f, io, &buf);
        if (got == 0) break;
        h.update(buf[0..got]);
        size += got;
    }
    return .{ .sha = std.fmt.bytesToHex(h.finalResult(), .lower), .size = size };
}

/// Copies the open file `in` to the new file `dst`, hashing what it copies.
fn copyHashing(io: Io, in: Io.File, dst: []const u8) !Hashed {
    var out = try Io.Dir.cwd().createFile(io, dst, .{ .truncate = true, .permissions = util.private_file });
    defer out.close(io);
    var h = Sha256.init(.{});
    var size: u64 = 0;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const got = try readSome(in, io, &buf);
        if (got == 0) break;
        h.update(buf[0..got]);
        try out.writeStreamingAll(io, buf[0..got]);
        size += got;
    }
    return .{ .sha = std.fmt.bytesToHex(h.finalResult(), .lower), .size = size };
}

// ---- tests ----

const t = std.testing;
const posix = builtin.os.tag != .windows;

const Fx = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    src: []const u8,
    log: log_mod.Log,
    store: Store,

    fn init(f: *Fx) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        try f.tmp.dir.createDirPath(t.io, "src");
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.src = try std.fs.path.join(a, &.{ f.root, "src" });
        f.log = try log_mod.Log.open(t.allocator, t.io, try std.fs.path.join(a, &.{ f.root, "actions.jsonl" }));
        f.store = .{ .gpa = t.allocator, .io = t.io, .dir = try std.fs.path.join(a, &.{ f.root, "store" }), .log = &f.log };
    }

    fn deinit(f: *Fx) void {
        f.store.deinit();
        f.log.close();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn source(f: *Fx) Source {
        return .{ .name = "src", .path = f.src };
    }

    fn put(f: *Fx, sub: []const u8, data: []const u8) !void {
        const p = try std.fs.path.join(f.arena.allocator(), &.{ "src", sub });
        if (std.fs.path.dirname(p)) |d| try f.tmp.dir.createDirPath(t.io, d);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = data });
    }

    fn get(f: *Fx, sub: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, try std.fs.path.join(f.arena.allocator(), &.{ "src", sub }), f.arena.allocator(), .unlimited);
    }

    fn gone(f: *Fx, sub: []const u8) bool {
        _ = f.tmp.dir.statFile(t.io, sub, .{ .follow_symlinks = false }) catch |e| return e == error.FileNotFound;
        return false;
    }

    fn take(f: *Fx, label: []const u8) !Taken {
        return f.store.take(f.arena.allocator(), f.source(), .{ .when = .hand, .label = label });
    }

    /// How many objects the store holds.
    fn objects(f: *Fx) !usize {
        var dir = f.tmp.dir.openDir(t.io, "store/objects", .{ .iterate = true }) catch return 0;
        defer dir.close(t.io);
        var n: usize = 0;
        var w = try dir.walk(f.arena.allocator());
        defer w.deinit();
        while (try w.next(t.io)) |e| {
            if (e.kind == .file and e.depth() == 2) n += 1;
        }
        return n;
    }

    fn logText(f: *Fx) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, "actions.jsonl", f.arena.allocator(), .unlimited);
    }

    fn snapText(f: *Fx, name: []const u8, id: u64) ![]const u8 {
        const a = f.arena.allocator();
        const key = folderKey(name);
        return f.tmp.dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "store/folders/{s}/{d}", .{ &key, id }), a, .unlimited);
    }
};

fn expectNames(want: []const []const u8, got: []const []const u8) !void {
    if (want.len != got.len) {
        std.debug.print("want {d} names, got:", .{want.len});
        for (got) |g| std.debug.print(" {s}", .{g});
        std.debug.print("\n", .{});
    }
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ part, text });
        return error.TestExpectedPart;
    }
}

test "a_snapshot_keeps_each_content_once_and_unchanged_files_are_not_stored_again" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.txt", "x");
    try f.put("b/c.txt", "x");
    try f.put("d.sh", "#!/bin/sh\n");
    if (posix) try f.tmp.dir.setFilePermissions(t.io, "src/d.sh", .fromMode(0o755), .{});
    const one = try f.take("first");
    try t.expectEqual(1, one.id);
    try t.expectEqual(3, one.files);
    // "x" once, and the script
    try t.expectEqual(2, try f.objects());
    const two = try f.take("");
    try t.expectEqual(2, two.id);
    try t.expectEqual(0, two.changed);
    try t.expectEqual(0, two.bytes);
    try t.expectEqual(2, try f.objects());
    const infos = try f.store.list(a, "src");
    try t.expectEqual(2, infos.len);
    try t.expectEqual(1, infos[0].id);
    try t.expectEqualStrings("first", infos[0].label);
    try t.expectEqual(.hand, infos[0].when);
    try t.expectEqual(3, infos[0].files);
    try t.expectEqual(2, infos[1].id);
    // a line a file: sha256, size, exec, mtime, path and, where the system
    // has them, its permission bits; a line a folder that was gone into
    var lines = std.mem.splitScalar(u8, try f.snapText("src", 1), '\n');
    const head = lines.next().?;
    try t.expect(std.mem.startsWith(u8, head, "{\"folder\":\"src\""));
    if (posix) try expectHas(head, try std.fmt.allocPrint(a, ",\"mode\":\"{o}\"}}", .{try modeOf(&f, "")}));
    var paths: std.ArrayList([]const u8) = .empty;
    var gone_into: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const first = parts.next().?;
        if (std.mem.eql(u8, first, "-")) {
            if (!posix) return error.TestUnexpectedResult;
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "dir {o}", .{try modeOf(&f, "b")}), parts.next().?);
            try t.expectEqualStrings("b/", parts.rest());
            gone_into += 1;
            continue;
        }
        try t.expectEqual(64, first.len);
        _ = try std.fmt.parseInt(u64, parts.next().?, 10);
        const exec = parts.next().?;
        _ = try std.fmt.parseInt(i128, parts.next().?, 10);
        const path = parts.next().?;
        try paths.append(a, path);
        if (posix) {
            try t.expectEqualStrings(if (std.mem.eql(u8, path, "d.sh")) "x" else "-", exec);
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "{o}", .{try modeOf(&f, path)}), parts.next().?);
        }
        try t.expect(parts.next() == null);
    }
    try t.expectEqual(@as(usize, if (posix) 1 else 0), gone_into);
    // (a folder's line is no skipped file's)
    try t.expectEqual(0, (try f.store.load(a, try f.store.folderDir(a, "src"), 1)).skipped.len);
    try expectNames(&.{ "a.txt", "b/c.txt", "d.sh" }, paths.items);
    try expectHas(try f.logText(), "\"kind\":\"files\",\"event\":\"snapshot\",\"folder\":\"src\",\"id\":1,\"when\":\"hand\",\"label\":\"first\",\"files\":3,\"changed\":3");
}

/// Sets a file's modification time through an open handle: std sets it by
/// path only on POSIX (on Windows that is a TODO panic in std).
fn setModified(dir: Io.Dir, path: []const u8, when: Io.Timestamp) !void {
    var file = try dir.openFile(t.io, path, .{ .mode = .read_write });
    defer file.close(t.io);
    try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = when } });
}

test "the_2_s_rule" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.put("n.txt", "old");
    _ = try f.take("");
    // rewritten at once with the same size and time: within 2 s of the
    // snapshot, so it is read again
    const st = try f.tmp.dir.statFile(t.io, "src/n.txt", .{});
    try f.put("n.txt", "new");
    try setModified(f.tmp.dir, "src/n.txt", st.mtime);
    try t.expectEqual(1, (try f.take("")).changed);
    // an older one whose content changes keeping its size and time is read
    // again too: the system has a time of its own for that
    const old: Io.Timestamp = .{ .nanoseconds = st.mtime.nanoseconds - 100 * std.time.ns_per_s };
    try setModified(f.tmp.dir, "src/n.txt", old);
    try t.expectEqual(0, (try f.take("")).changed);
    try f.put("n.txt", "xyz");
    try setModified(f.tmp.dir, "src/n.txt", old);
    try t.expectEqual(1, (try f.take("")).changed);
    // one that can't be read any more, of that size and time, is as it was
    if (!posix) return;
    try setMode(&f, "n.txt", 0);
    const shut = try f.take("");
    try t.expectEqual(1, shut.changed);
    try t.expectEqual(1, shut.files);
    try setMode(&f, "n.txt", 0o600);
}

/// Another file of its size and its time comes in the place of `src/a.md`:
/// moved there, it keeps both.
const Moved = struct {
    var dir: ?Io.Dir = null;

    fn act() !void {
        const d = dir orelse return;
        dir = null;
        try d.rename("mine.md", d, "src/a.md", t.io);
    }
    fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
        try act();
        try writeOut(io, out, bytes, at);
    }
};

test "a_file_moved_over_one_of_its_size_and_time_is_read_again" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const old: Io.Timestamp = .{ .nanoseconds = Io.Clock.real.now(t.io).nanoseconds - 100 * std.time.ns_per_s };
    try f.put("a.md", "words 1");
    const first = try f.take("");
    try f.put("a.md", "words 2");
    try setModified(f.tmp.dir, "src/a.md", old);
    const second = try f.take("");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "mine.md", .data = "words 3" });
    try setModified(f.tmp.dir, "mine.md", old);
    Moved.dir = f.tmp.dir;
    try Moved.act();
    try t.expectEqual(.differ, try f.store.stands(a, "src", second.id, f.root, null));
    const third = try f.take("");
    try t.expectEqual(1, third.changed);
    // and moved there while the old one goes back
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "mine.md", .data = "words 4" });
    try setModified(f.tmp.dir, "mine.md", old);
    Moved.dir = f.tmp.dir;
    f.store.write_out = Moved.write;
    const r = try f.store.restore(a, f.source(), first.id, .{});
    f.store.write_out = writeOut;
    try t.expect(Moved.dir == null);
    try t.expectEqual(0, r.written.len);
    try t.expectEqualStrings("words 4", try f.get("a.md"));
    try expectNames(&.{"a.md"}, (try f.store.restore(a, f.source(), third.id, .{})).written);
    try t.expectEqualStrings("words 3", try f.get("a.md"));
}

test "skipped_files_are_named_and_a_huge_folder_gets_none" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put(".git/config", "[core]");
    try f.put("node_modules/m.js", "x");
    try f.put("logs/a.log", "log");
    if (posix) try f.tmp.dir.symLink(t.io, "keep.txt", "src/l", .{});
    try f.put("big.bin", "0123456789");
    try f.put("keep.txt", "k");
    f.store.max_file = 8;
    const src: Source = .{ .name = "src", .path = f.src, .skip = &.{ .{ .folder = "", .pattern = "node_modules" }, .{ .folder = "", .pattern = "*.log" } } };
    const one = try f.store.take(a, src, .{ .when = .hand });
    try t.expectEqual(1, one.files);
    const text = try f.snapText("src", 1);
    for ([_][]const u8{ "-\tgit\t.git\n", "-\tskip\tnode_modules\n", "-\tskip\tlogs/a.log\n", "-\tbig\tbig.bin\n" }) |line| try expectHas(text, line);
    if (posix) try expectHas(text, "-\tlink\tl\n");
    // over the limit: none, and /status says why
    f.store.max_files = 1;
    try f.put("more.txt", "m");
    const huge = try f.store.take(a, src, .{ .when = .hand });
    try t.expectEqualStrings("over 1 files", huge.refused.?);
    try t.expectEqual(1, (try f.store.list(a, "src")).len);
    try t.expectEqualStrings("src: none (over 1 files)\n", try f.store.note(a));
    try expectHas(try f.logText(), "\"event\":\"snapshot skipped\",\"folder\":\"src\",\"why\":\"over 1 files\"");
    f.store.max_files = 20_000;
    _ = try f.store.take(a, src, .{ .when = .hand });
    try t.expectEqualStrings("", try f.store.note(a));
}

test "old_snapshots_and_their_objects_are_deleted" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 2\n");
    for ([_][]const u8{ "one", "two", "three" }) |c| {
        try f.put("a.txt", c);
        _ = try f.take("");
    }
    try t.expectEqual(3, try f.objects());
    // a temporary file left by a take that was cut off
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "store/objects/.tmp-0011223344556677", .data = "x" });
    const p = try f.store.prune(a, &fs);
    try t.expectEqual(1, p.snapshots);
    try t.expectEqual(1, p.objects);
    const left = try f.store.list(a, "src");
    try t.expectEqual(2, left.len);
    try t.expectEqual(2, left[0].id);
    try t.expectEqual(2, try f.objects());
    try t.expect(f.gone("store/objects/.tmp-0011223344556677"));
    try expectHas(try f.logText(), "\"event\":\"prune\",\"snapshots\":1,\"objects\":1");
    // over the cap the oldest go, but a folder keeps its newest
    f.store.total_mb = 0;
    try t.expectEqual(1, (try f.store.prune(a, &fs)).snapshots);
    const last = try f.store.list(a, "src");
    try t.expectEqual(1, last.len);
    try t.expectEqual(3, last[0].id);
}

test "kept_copies_are_never_deleted_because_a_snapshot_could_not_be_read" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try f.put("b.md", "2");
    const one = try f.take("");
    try f.put("a.md", "3");
    const two = try f.take("");
    const mode = struct {
        fn set(fx: *Fx, sub: []const u8, bits: std.posix.mode_t) !void {
            try fx.tmp.dir.setFilePermissions(t.io, sub, .fromMode(bits), .{});
        }
    };
    const place = try std.fmt.allocPrint(a, "store/folders/{s}", .{&folderKey("src")});
    // the list of folders, a folder's, the newest snapshot of it, an older one
    for ([_][]const u8{ "store/folders", place, try std.fmt.allocPrint(a, "{s}/{d}", .{ place, two.id }), try std.fmt.allocPrint(a, "{s}/{d}", .{ place, one.id }) }) |sub| {
        errdefer std.debug.print("{s}\n", .{sub});
        try mode.set(&f, sub, 0o000);
        const got = f.store.prune(a, null);
        try mode.set(&f, sub, if (std.mem.count(u8, sub, "/") == 3) 0o600 else 0o700);
        if (got) |p| try t.expectEqual(0, p.objects + p.snapshots) else |_| {}
        try t.expectEqual(3, try f.objects());
    }
    // a newest one that is damaged: its files and the older one's stay
    const newest = try std.fmt.allocPrint(a, "{s}/{d}", .{ place, two.id });
    const whole = try f.snapText("src", two.id);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = newest, .data = whole[std.mem.indexOfScalar(u8, whole, '\n').? - 3 ..] });
    try t.expectEqual(0, (try f.store.prune(a, null)).objects);
    try t.expectEqual(3, try f.objects());
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = newest, .data = whole });
    // one that should go and can't be deleted keeps its copies too
    f.store.total_mb = 0;
    try mode.set(&f, place, 0o500);
    _ = try f.store.prune(a, null);
    try mode.set(&f, place, 0o700);
    try t.expectEqual(3, try f.objects());
    try t.expectEqual(1, (try f.store.prune(a, null)).snapshots);
    try t.expectEqual(2, try f.objects());
}

test "what_can_t_be_read_is_named_and_stops_no_other_folder_s_count" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 2\n");
    try f.tmp.dir.createDirPath(t.io, "quiet");
    const quiet: Source = .{ .name = "quiet", .path = try std.fs.path.join(a, &.{ f.root, "quiet" }) };
    for (0..2) |i| {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "quiet/a.md", .data = &.{'a' + @as(u8, @intCast(i))} });
        _ = try f.store.take(a, quiet, .{ .when = .hand });
    }
    const place = try std.fmt.allocPrint(a, "store/folders/{s}", .{&folderKey("quiet")});
    f.store.total_mb = 1;
    const big = try a.alloc(u8, 600 << 10);
    // a snapshot of a quiet folder, then the whole of it: what is changed
    // elsewhere has its count all the same, and no copy goes
    for ([_][]const u8{ try std.fmt.allocPrint(a, "{s}/1", .{place}), place }, 1..) |sub, round| {
        try t.expectEqual(0, (try f.store.unreadable(a)).len);
        try f.tmp.dir.setFilePermissions(t.io, sub, .fromMode(0), .{});
        defer f.tmp.dir.setFilePermissions(t.io, sub, .fromMode(0o700), .{}) catch {};
        for (0..4) |i| {
            @memset(big, @intCast(round * 10 + i));
            try f.put("a.md", big);
            _ = try f.take("");
            try t.expectEqual(0, (try f.store.prune(a, &fs)).objects);
        }
        try t.expectEqual(2, (try f.store.list(a, "src")).len);
        const says = (try f.store.unreadable(a));
        try t.expectEqual(1, says.len);
        const at = sub["store/".len..];
        try t.expectEqualStrings(if (round == 1) try std.fmt.allocPrint(a, "snapshots/{s} (quiet)", .{at}) else try std.fmt.allocPrint(a, "snapshots/{s}", .{at}), says[0]);
        const log = try f.logText();
        const last = log[std.mem.lastIndexOf(u8, log, "\"event\":\"prune\"").?..];
        try expectHas(last, says[0]);
        try expectHas(last, "over the size limit until they can be read");
    }
    // it reads again: the copies nothing names go, and the limit is met
    try t.expect((try f.store.prune(a, &fs)).objects > 0);
    try t.expectEqual(1, (try f.store.list(a, "src")).len);
    try t.expect((try f.store.list(a, "quiet")).len > 0);
}

test "a_run_that_changed_nothing_takes_no_place_among_the_snapshots_kept" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 3\n");
    const ids = struct {
        fn of(fx: *Fx, want: []const u64) !void {
            const got = try fx.store.list(fx.arena.allocator(), "src");
            errdefer {
                std.debug.print("snapshots:", .{});
                for (got) |x| std.debug.print(" {d}", .{x.id});
                std.debug.print("\n", .{});
            }
            try t.expectEqual(want.len, got.len);
            for (want, got) |w, g| try t.expectEqual(w, g.id);
        }
    };
    try f.put("a.md", "1");
    // run 41 changes a file: 1, 2
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // ten runs that only look, old snapshots going after each as after a run
    for (50..60) |rid| {
        _ = try runSnap(&f, .before, rid, 0);
        try t.expectEqual(0, (try runSnap(&f, .after, rid, 0)).changed);
        _ = try f.store.prune(a, &fs);
    }
    // none of them stands in the way of run 41: only the newest is there,
    // so that the next one's number goes on from it
    try ids.of(&f, &.{ 1, 2, 22 });
    try t.expectEqual(1, (try f.store.undoable(a, &.{41})).len);
    // one taken by hand has its place, changed or not; a run that is going
    // (no "after" yet) keeps its "before"
    try t.expectEqual(23, (try f.take("mine")).id);
    try t.expectEqual(24, (try runSnap(&f, .before, 60, 0)).id);
    _ = try f.store.prune(a, &fs);
    try ids.of(&f, &.{ 1, 2, 23, 24 });
    // two runs at once that change nothing: neither pair stays
    _ = try runSnap(&f, .before, 61, 0);
    _ = try runSnap(&f, .after, 60, 0);
    _ = try runSnap(&f, .after, 61, 0);
    _ = try f.store.prune(a, &fs);
    try ids.of(&f, &.{ 1, 2, 23, 27 });
    // the count is of versions: with three newer ones run 41's go, and each
    // "after" that stays has its "before"
    for (70..72) |rid| {
        _ = try runSnap(&f, .before, rid, 0);
        try f.put("a.md", try std.fmt.allocPrint(a, "{d}", .{rid}));
        _ = try runSnap(&f, .after, rid, 0);
        _ = try f.store.prune(a, &fs);
    }
    // (the one by hand, and runs 70 and 71)
    try ids.of(&f, &.{ 23, 28, 29, 30, 31 });
    try t.expectEqual(0, (try f.store.undoable(a, &.{41})).len);
    try t.expectEqual(2, (try f.store.undoable(a, &.{ 70, 71 })).len);
    // a run that found the folder changed by hand, and changed nothing: its
    // "before" is a version, and its pair stays whole
    try f.put("a.md", "by hand");
    try t.expectEqual(1, (try runSnap(&f, .before, 80, 0)).changed);
    _ = try runSnap(&f, .after, 80, 0);
    _ = try f.store.prune(a, &fs);
    try ids.of(&f, &.{ 28, 29, 30, 31, 32, 33 });
    const u = try f.store.undo(a, 80, f.root, &fs);
    try t.expect(u.found);
    try t.expectEqual(0, u.folders.len + u.cut.len + u.pruned.len);
}

test "undos_that_change_nothing_push_out_no_version" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 2\n");
    try f.put("a.md", "as it was before the run");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // a full disk, and ten tries: each takes a snapshot first, and then
    // nothing goes back
    f.store.write_out = SmallDisk.write;
    SmallDisk.room = 0;
    for (0..10) |i| {
        if (i % 2 == 0) {
            const u = (try f.store.undo(a, 41, f.root, &fs)).folders[0];
            try t.expectEqualStrings("the disk is full", u.failed[0].why);
        } else try t.expectEqual(1, (try f.store.restore(a, f.source(), before.id, .{})).failed.len);
        _ = try f.store.prune(a, &fs);
    }
    // they push out each other, and the run can still be undone
    try t.expectEqual(2 + 2, (try f.store.list(a, "src")).len);
    f.store.write_out = writeOut;
    try expectNames(&.{"src/a.md"}, (try f.store.undo(a, 41, f.root, &fs)).folders[0].undone);
    try t.expectEqualStrings("as it was before the run", try f.get("a.md"));
    // one after which something changed is a version, as ever: the way back
    const back = (try f.store.list(a, "src"));
    const first = back[back.len - 1].id;
    for (0..2) |i| {
        try f.put("a.md", try std.fmt.allocPrint(a, "mine {d}", .{i}));
        _ = try f.take("");
        _ = try f.store.prune(a, &fs);
        const has = for (try f.store.list(a, "src")) |x| {
            if (x.id == first) break true;
        } else false;
        try t.expectEqual(i == 0, has);
    }
}

test "the_way_back_of_a_restore_that_was_cut_off_is_a_version" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 3\n");
    try f.put("a.md", "1");
    const one = try f.take("");
    // the owner's, which no other snapshot has; killed once a.md was back
    try f.put("a.md", "typed since");
    const first = try f.store.take(a, f.source(), .{ .when = .hand, .label = "before restoring 1", .own = true });
    try f.put("a.md", "1");
    // tried again on a full disk, thrice: they push out each other alone
    try f.put("b.md", "2");
    f.store.write_out = SmallDisk.write;
    SmallDisk.room = 0;
    for (0..3) |_| {
        try f.tmp.dir.deleteFile(t.io, "src/a.md");
        try t.expectEqual(1, (try f.store.restore(a, f.source(), one.id, .{})).failed.len);
        _ = try f.store.prune(a, &fs);
        try f.put("a.md", "1");
    }
    const has = for (try f.store.list(a, "src")) |x| {
        if (x.id == first.id) break true;
    } else false;
    try t.expect(has);
}

test "runs_cut_off_in_a_folder_nobody_changes_keep_no_more_than_the_limit" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs = try folders.parse(a, "[src]\nsnapshots = 3\n");
    const ids = struct {
        fn of(fx: *Fx, want: []const u64) !void {
            const got = try fx.store.list(fx.arena.allocator(), "src");
            errdefer {
                std.debug.print("snapshots:", .{});
                for (got) |x| std.debug.print(" {d}", .{x.id});
                std.debug.print("\n", .{});
            }
            try t.expectEqual(want.len, got.len);
            for (want, got) |w, g| try t.expectEqual(w, g.id);
        }
    };
    try f.put("a.md", "1");
    // run 41 changes a file: 1, 2
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // forty runs that harness was killed in: a "before" each, no "after"
    for (50..90) |rid| {
        _ = try runSnap(&f, .before, rid, 0);
        _ = try f.store.prune(a, &fs);
    }
    // they push out each other, not the run that changed something
    try ids.of(&f, &.{ 1, 2, 40, 41, 42 });
    try t.expectEqual(1, (try f.store.undoable(a, &.{41})).len);
    // and newer versions push out both
    for (90..93) |rid| {
        _ = try runSnap(&f, .before, rid, 0);
        try f.put("a.md", try std.fmt.allocPrint(a, "{d}", .{rid}));
        _ = try runSnap(&f, .after, rid, 0);
        _ = try f.store.prune(a, &fs);
    }
    try ids.of(&f, &.{ 43, 44, 45, 46, 47, 48 });
}

test "restore_puts_back_deletes_added_files_and_can_be_undone" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const src: Source = .{ .name = "src", .path = f.src, .skip = &.{.{ .folder = "", .pattern = "*.log" }} };
    try f.put("a", "1");
    try f.put("b", "2");
    _ = try f.store.take(a, src, .{ .when = .hand });
    try f.put("a", "9");
    try f.tmp.dir.deleteFile(t.io, "src/b");
    try f.put("c", "3");
    try f.put("logs/x.log", "kept");
    const r = try f.store.restore(a, src, 1, .{});
    try t.expectEqual(2, r.before_id);
    try expectNames(&.{ "a", "b" }, r.written);
    try expectNames(&.{"c"}, r.deleted);
    try t.expectEqual(0, r.failed.len);
    try t.expectEqualStrings("1", try f.get("a"));
    try t.expectEqualStrings("2", try f.get("b"));
    try t.expect(f.gone("src/c"));
    try t.expectEqualStrings("kept", try f.get("logs/x.log"));
    // and undone
    const u = try f.store.restore(a, src, 2, .{});
    try t.expectEqual(3, u.before_id);
    try t.expectEqualStrings("9", try f.get("a"));
    try t.expectEqualStrings("3", try f.get("c"));
    try t.expect(f.gone("src/b"));
    try expectHas(try f.logText(), "\"event\":\"restore\",\"folder\":\"src\",\"id\":1,\"before_id\":2,\"written\":2,\"deleted\":1");
    try t.expectError(error.NoSuchSnapshot, f.store.restore(a, src, 99, .{}));
}

test "restore_leaves_what_the_snapshot_had_left_out" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const src: Source = .{ .name = "src", .path = f.src, .skip = &.{ .{ .folder = "", .pattern = "cache" }, .{ .folder = "", .pattern = "*.log" } } };
    for ([_][]const u8{ "a", "cache/one", "cache/deep/two", "x.log" }) |p| try f.put(p, "1");
    _ = try f.store.take(a, src, .{ .when = .hand });
    // kept from now on, which changed none of them: the folder is as it was
    try t.expectEqual(.same, try f.store.stands(a, "src", 1, f.root, null));
    try f.put("cache.txt", "3");
    try f.put("c", "3");
    try t.expectEqual(.differ, try f.store.stands(a, "src", 1, f.root, null));
    const r = try f.store.restore(a, f.source(), 1, .{});
    try expectNames(&.{ "c", "cache.txt" }, r.deleted);
    try t.expectEqual(0, r.written.len);
    for ([_][]const u8{ "a", "cache/one", "cache/deep/two", "x.log" }) |p| try t.expectEqualStrings("1", try f.get(p));
}

/// `kept` as "path: why (files)", a line each.
fn expectKept(f: *Fx, want: []const u8, kept: []const Stays) !void {
    var out: std.ArrayList(u8) = .empty;
    for (kept) |k| try out.print(f.arena.allocator(), "{s}: {s} ({d})\n", .{ k.path, k.why, k.files });
    try t.expectEqualStrings(want, out.items);
}

test "restore_leaves_what_its_own_snapshot_leaves_out" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][]const u8{ "a", "big.bin", "cache/deep/two", "cache/gone", "cache/one", "cache/same", "x.log" }) |p| try f.put(p, "1");
    _ = try f.take("");
    // since: two `skip` patterns, and a file grown over the limit
    const src: Source = .{ .name = "src", .path = f.src, .skip = &.{ .{ .folder = "", .pattern = "cache" }, .{ .folder = "", .pattern = "*.log" } } };
    f.store.max_file = 4;
    try f.put("a", "2");
    for ([_][]const u8{ "big.bin", "cache/deep/two", "cache/one", "x.log" }) |p| try f.put(p, "today's");
    try f.tmp.dir.deleteFile(t.io, "src/cache/gone");
    const r = try f.store.restore(a, src, 1, .{});
    try t.expectEqual(2, r.before_id);
    for ([_][]const u8{ "big.bin", "cache/deep/two", "cache/one", "x.log" }) |p| try t.expectEqualStrings("today's", try f.get(p));
    // what isn't there now is written back: nothing is lost by it
    try expectNames(&.{ "a", "cache/gone" }, r.written);
    try t.expectEqualStrings("1", try f.get("cache/gone"));
    try expectKept(&f,
        \\big.bin: over 4 bytes now (1)
        \\cache/: left out by skip now (2)
        \\x.log: left out by skip now (1)
        \\
    , r.kept);
    try t.expectEqual(0, r.deleted.len + r.failed.len);
    try expectHas(try f.logText(), "\"event\":\"restore\",\"folder\":\"src\",\"id\":1,\"before_id\":2,\"written\":2,\"deleted\":0,\"left\":4");
    // and undone
    _ = try f.store.restore(a, src, 2, .{});
    try t.expectEqualStrings("2", try f.get("a"));
    // the list is the one of now, also where no file kept has changed
    f.store.max_file = 100 << 20;
    const last = (try f.store.take(a, src, .{ .when = .hand })).id;
    try f.put("more", "1");
    _ = try f.store.take(a, src, .{ .when = .hand });
    try f.put("more", "today's");
    const more: Source = .{ .name = "src", .path = f.src, .skip = &.{ .{ .folder = "", .pattern = "cache" }, .{ .folder = "", .pattern = "*.log" }, .{ .folder = "", .pattern = "more" } } };
    try expectKept(&f, "more: left out by skip now (1)\n", (try f.store.restore(a, more, last + 1, .{})).kept);
    try t.expectEqualStrings("today's", try f.get("more"));
}

test "restore_leaves_files_in_a_folder_that_can_t_be_read" {
    if (!posix) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/x", "1");
    _ = try f.take("");
    try f.put("d/x", "today's");
    try f.tmp.dir.setFilePermissions(t.io, "src/d", .fromMode(0o300), .{});
    const got = f.store.restore(a, f.source(), 1, .{});
    try f.tmp.dir.setFilePermissions(t.io, "src/d", .fromMode(0o700), .{});
    const r = try got;
    // an account that reads everything keeps it
    if (std.mem.indexOf(u8, try f.snapText("src", 2), "-\tunreadable\td\n") == null) return error.SkipZigTest;
    try t.expectEqualStrings("today's", try f.get("d/x"));
    try expectKept(&f, "d/: not readable now (1)\n", r.kept);
}

test "restore_in_a_folder_that_became_a_git_repository" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("work/a", "1");
    try f.put("work/.git", "gitdir: elsewhere");
    _ = try f.take("");
    try f.tmp.dir.deleteFile(t.io, "src/work/.git");
    try f.put("work/.git/config", "[core]");
    try f.put("work/a", "today's");
    const r = try f.store.restore(a, f.source(), 1, .{});
    // only `.git` is left out: a file beside it is in the snapshot taken first
    try expectNames(&.{"work/a"}, r.written);
    try t.expectEqualStrings("[core]", try f.get("work/.git/config"));
    try t.expectEqual(1, r.failed.len);
    try t.expectEqualStrings("work/.git", r.failed[0].path);
    try t.expectEqualStrings("a folder is in the way", r.failed[0].why);
    _ = try f.store.restore(a, f.source(), r.before_id, .{});
    try t.expectEqualStrings("today's", try f.get("work/a"));
}

test "restore_puts_a_database_back_with_its_side_files_or_not_at_all" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const no_wal: Source = .{ .name = "src", .path = f.src, .skip = &.{.{ .folder = "", .pattern = "*-wal" }} };
    const own = struct {
        fn put(x: *Fx) !void {
            try x.put("app.db", "pages 9");
            try x.put("app.db-wal", "wal 9");
            try x.put("app.db-shm", "index");
            try x.put("n", "2");
        }
        fn there(x: *Fx) !void {
            try t.expectEqualStrings("pages 9", try x.get("app.db"));
            try t.expectEqualStrings("wal 9", try x.get("app.db-wal"));
            try t.expectEqualStrings("index", try x.get("app.db-shm"));
            try t.expectEqualStrings("1", try x.get("n"));
        }
    };
    try f.put("app.db", "pages");
    try f.put("app.db-wal", "wal");
    try f.put("n", "1");
    _ = try f.take("");
    // the database grew over the limit: its WAL and index are its own of now
    try own.put(&f);
    f.store.max_file = 6;
    const big = try f.store.restore(a, f.source(), 1, .{});
    try own.there(&f);
    try expectKept(&f, "app.db: over 6 bytes now (1)\n", big.kept);
    try expectNames(&.{"n"}, big.written);
    try t.expectEqual(0, big.deleted.len);
    // its WAL is left out now, or was then
    f.store.max_file = 100 << 20;
    try own.put(&f);
    const now = try f.store.restore(a, no_wal, 1, .{});
    try own.there(&f);
    try expectKept(&f, "app.db: its app.db-wal is left out by skip now (1)\n", now.kept);
    try f.put("app.db", "pages");
    const then = (try f.store.take(a, no_wal, .{ .when = .hand })).id;
    try own.put(&f);
    const was = try f.store.restore(a, f.source(), then, .{});
    try own.there(&f);
    try expectKept(&f, "app.db: the snapshot had left out its app.db-wal (1)\n", was.kept);
    // with no WAL there it is put back
    try f.tmp.dir.deleteFile(t.io, "src/app.db-wal");
    const closed = try f.store.restore(a, no_wal, then, .{});
    try t.expectEqual(0, closed.kept.len);
    try t.expectEqualStrings("pages", try f.get("app.db"));
}

test "restore_knows_a_name_written_in_another_case" {
    if (!fold) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("Notes.md", "1");
    try f.put("Cache/x", "1");
    _ = try f.take("");
    try f.tmp.dir.deleteFile(t.io, "src/Notes.md");
    try f.put("notes.md", "2");
    try f.tmp.dir.deleteTree(t.io, "src/Cache");
    try f.put("cache/x", "today's");
    const src: Source = .{ .name = "src", .path = f.src, .skip = &.{.{ .folder = "", .pattern = "cache" }} };
    const r = try f.store.restore(a, src, 1, .{});
    try expectNames(&.{"Notes.md"}, r.written);
    try t.expectEqualStrings("1", try f.get("Notes.md"));
    try t.expectEqualStrings("today's", try f.get("cache/x"));
    try expectKept(&f, "Cache/x: not in the snapshot taken first (1)\n", r.kept);
}

test "restore_never_writes_through_a_symbolic_link" {
    if (!posix) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/f", "1");
    try f.put("g", "file");
    _ = try f.take("");
    // d becomes a link to a folder outside; g a link to a file outside
    try f.tmp.dir.createDirPath(t.io, "outside");
    try f.tmp.dir.deleteTree(t.io, "src/d");
    try f.tmp.dir.symLink(t.io, "../outside", "src/d", .{ .is_directory = true });
    try f.tmp.dir.deleteFile(t.io, "src/g");
    try f.tmp.dir.symLink(t.io, "../outside/g-target", "src/g", .{});
    const r = try f.store.restore(a, f.source(), 1, .{});
    try t.expect(f.gone("outside/f"));
    try t.expect(f.gone("outside/g-target"));
    try t.expectEqual(1, r.failed.len);
    try t.expectEqualStrings("d/f", r.failed[0].path);
    try t.expectEqualStrings("a symbolic link on the way", r.failed[0].why);
    // the link where the snapshot had a file is replaced by the file
    try t.expectEqual(.file, (try f.tmp.dir.statFile(t.io, "src/g", .{ .follow_symlinks = false })).kind);
    try t.expectEqualStrings("file", try f.get("g"));
}

test "a_folder_that_is_a_symbolic_link_is_neither_snapshotted_nor_restored" {
    if (!posix) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a", "1");
    _ = try f.take("");
    try f.tmp.dir.createDirPath(t.io, "elsewhere");
    try f.tmp.dir.deleteTree(t.io, "src");
    try f.tmp.dir.symLink(t.io, "elsewhere", "src", .{ .is_directory = true });
    try t.expectError(error.LinkOnTheWay, f.take(""));
    try t.expectError(error.LinkOnTheWay, f.store.restore(a, f.source(), 1, .{}));
    try t.expect(f.gone("elsewhere/a"));
}

var clones: std.atomic.Value(u32) = .init(0);

/// A stand-in clone helper: copies, and counts.
fn cloneCopy(io: Io, src: Io.File, dst: []const u8) anyerror!bool {
    _ = clones.fetchAdd(1, .monotonic);
    _ = try copyHashing(io, src, dst);
    return true;
}

/// A file system that can't clone.
fn cloneNever(io: Io, src: Io.File, dst: []const u8) anyerror!bool {
    _ = io;
    _ = src;
    _ = dst;
    return false;
}

test "objects_are_cloned_where_the_file_system_can" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    clones.store(0, .monotonic);
    f.store.clone = cloneCopy;
    try f.put("a", "alpha");
    try f.put("b", "beta");
    _ = try f.take("");
    try t.expectEqual(2, clones.load(.monotonic));
    try t.expectEqual(2, try f.objects());
    // a file read again is cloned again; its object is kept once
    try f.put("a", "gamma!");
    _ = try f.take("");
    try t.expect(clones.load(.monotonic) >= 3);
    try t.expectEqual(3, try f.objects());
    // where it can't, a plain copy
    f.store.clone = cloneNever;
    const before = clones.load(.monotonic);
    try f.put("b", "delta!!");
    _ = try f.take("");
    try t.expectEqual(before, clones.load(.monotonic));
    try t.expectEqual(4, try f.objects());
    _ = try f.store.restore(a, f.source(), 1, .{});
    try t.expectEqualStrings("alpha", try f.get("a"));
    try t.expectEqualStrings("beta", try f.get("b"));
    _ = try f.store.restore(a, f.source(), 3, .{});
    try t.expectEqualStrings("gamma!", try f.get("a"));
    try t.expectEqualStrings("delta!!", try f.get("b"));
}

test "changes_lists_added_changed_and_removed" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a", "1");
    try f.put("b", "2");
    _ = try f.take("");
    try f.put("a", "10");
    try f.tmp.dir.deleteFile(t.io, "src/b");
    try f.put("c", "3");
    _ = try f.take("");
    const c2 = try f.store.changes(a, "src", 2);
    try t.expectEqual(1, c2.before.?);
    try expectNames(&.{"c"}, c2.added);
    try expectNames(&.{"a"}, c2.changed);
    try expectNames(&.{"b"}, c2.removed);
    const c1 = try f.store.changes(a, "src", 1);
    try t.expectEqual(null, c1.before);
    try expectNames(&.{ "a", "b" }, c1.added);
    try t.expectError(error.NoSuchSnapshot, f.store.changes(a, "src", 7));
}

// ---- undo ----

/// A snapshot of `src` for run `rid` (a helper's names its run in `parent`).
fn runSnap(f: *Fx, when: When, rid: u64, parent: u64) !Taken {
    return f.store.take(f.arena.allocator(), f.source(), .{ .when = when, .by = .{ .rid = rid, .parent = parent, .run = "chat", .agent = "main", .conversation = "main" } });
}

fn isExec(f: *Fx, sub: []const u8) !bool {
    const st = try f.tmp.dir.statFile(t.io, try std.fs.path.join(f.arena.allocator(), &.{ "src", sub }), .{});
    return st.permissions.toMode() & 0o111 != 0;
}

test "undo_takes_back_only_that_runs_changes" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try f.put("b.md", "2");
    try f.put("x.sh", "#!/bin/sh\n");
    if (posix) try f.tmp.dir.setFilePermissions(t.io, "src/x.sh", .fromMode(0o755), .{});
    try f.put("keep.md", "k");
    // run 41: its "before" taken by its helper, run 44
    const before = try runSnap(&f, .before, 44, 41);
    try f.put("a.md", "9");
    try f.tmp.dir.deleteFile(t.io, "src/b.md");
    try f.put("c/new.md", "made");
    if (posix) try f.tmp.dir.setFilePermissions(t.io, "src/x.sh", .fromMode(0o644), .{});
    _ = try runSnap(&f, .after, 41, 0);
    // the helper's "before" names its run and the run's conversation
    try expectHas(try f.snapText("src", before.id), "\"by\":\"owner\",\"conversation\":\"main\",\"parent\":41,\"when\":\"before\"");
    // another run, after it
    _ = try runSnap(&f, .before, 50, 0);
    try f.put("d.md", "the other run's");
    _ = try runSnap(&f, .after, 50, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expect(u.found);
    try t.expectEqual(1, u.folders.len);
    const uf = u.folders[0];
    try t.expectEqualStrings("src", uf.name);
    if (posix) try expectNames(&.{ "src/a.md", "src/b.md", "src/c/new.md", "src/x.sh" }, uf.undone) else try expectNames(&.{ "src/a.md", "src/b.md", "src/c/new.md" }, uf.undone);
    try expectNames(&.{"src/c/new.md"}, uf.removed);
    try t.expectEqual(0, uf.left.len);
    try t.expectEqual(0, uf.failed.len);
    try t.expectEqual(0, u.pruned.len);
    try t.expectEqualStrings("1", try f.get("a.md"));
    try t.expectEqualStrings("2", try f.get("b.md"));
    try t.expect(f.gone("src/c/new.md"));
    if (posix) try t.expect(try isExec(&f, "x.sh"));
    try t.expectEqualStrings("the other run's", try f.get("d.md"));
    try t.expectEqualStrings("k", try f.get("keep.md"));
    // a snapshot was taken first, by the owner
    const infos = try f.store.list(a, "src");
    const last = infos[infos.len - 1];
    try t.expectEqual(uf.snapshot, last.id);
    try t.expectEqual(.hand, last.when);
    try t.expectEqualStrings("before undoing run 41", last.label);
    try t.expectEqualStrings("owner", last.by);
    try expectHas(try f.logText(), try std.fmt.allocPrint(a, "\"event\":\"undo\",\"run\":41,\"folders\":\"src\",\"undone\":{d},\"prev\":", .{uf.undone.len}));
    // again: undone already, and nothing is snapshotted for it
    const again = try f.store.undo(a, 41, f.root, null);
    try t.expect(again.found);
    try t.expectEqual(uf.undone.len, again.already);
    try t.expectEqual(0, again.folders[0].undone.len);
    try t.expectEqual(0, again.folders[0].snapshot);
    try expectHas(try f.logText(), try std.fmt.allocPrint(a, "\"event\":\"undo\",\"run\":41,\"folders\":\"src\",\"already\":{d},\"prev\":", .{again.already}));
    try t.expectEqual(infos.len, (try f.store.list(a, "src")).len);
    // a helper's own number finds nothing: its changes are its run's
    try t.expect(!(try f.store.undo(a, 44, f.root, null)).found);
}

test "what_a_run_undone_before_had_made_is_no_part_of_a_later_run_s_before" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("list.md", "old");
    // run 41 makes the draft and changes the list; run 42 removes the draft
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("draft.md", "a draft");
    try f.put("list.md", "new");
    _ = try runSnap(&f, .after, 41, 0);
    _ = try runSnap(&f, .before, 42, 0);
    try f.tmp.dir.deleteFile(t.io, "src/draft.md");
    _ = try runSnap(&f, .after, 42, 0);
    // run 41 undone first: its draft is away already
    const one = try f.store.undo(a, 41, f.root, null);
    try expectNames(&.{"src/list.md"}, one.folders[0].undone);
    try t.expectEqual(1, one.already);
    // then run 42: the draft it removed was run 41's, so it stays away
    // (run 41 was undone when the folder had five snapshots, its own
    // "before undoing" the newest: after run 42's "before", the third)
    const late: []const UndoneRun = &.{.{ .run = 41, .seen = &.{.{ .folder = "src", .id = 5 }} }};
    for (0..2) |_| {
        const two = try f.store.undoIn(a, 42, f.root, null, null, late);
        try t.expectEqual(0, two.folders[0].undone.len);
        try t.expectEqual(0, two.folders[0].left.len);
        try t.expectEqual(0, two.folders[0].snapshot);
        try t.expectEqual(0, two.already);
        try t.expectEqual(1, two.folders[0].theirs.len);
        try t.expectEqualStrings("src/draft.md", two.folders[0].theirs[0].path);
        try t.expectEqual(41, two.folders[0].theirs[0].run);
        try t.expect(two.folders[0].theirs[0].made);
        try t.expect(f.gone("src/draft.md"));
    }
    try expectHas(try f.logText(), "\"event\":\"undo\",\"run\":42,\"folders\":\"src\",\"theirs\":1,\"prev\":");
    // with run 41 not undone (a restore took its undo back) it comes back
    const plain = try f.store.undoIn(a, 42, f.root, null, null, &.{});
    try expectNames(&.{"src/draft.md"}, plain.folders[0].undone);
    try t.expectEqualStrings("a draft", try f.get("draft.md"));
    // a run that changed what an undone run had made: its undo takes the
    // file back to before both
    _ = try runSnap(&f, .before, 43, 0);
    try f.put("draft.md", "a better draft");
    try f.put("list.md", "newer");
    _ = try runSnap(&f, .after, 43, 0);
    // (run 41 undone after run 43's "before", the seventh)
    const later: []const UndoneRun = &.{.{ .run = 41, .seen = &.{ .{ .folder = "other", .id = 99 }, .{ .folder = "src", .id = 7 } } }};
    const three = try f.store.undoIn(a, 43, f.root, null, null, later);
    try expectNames(&.{ "src/draft.md", "src/list.md" }, three.folders[0].undone);
    try expectNames(&.{"src/draft.md"}, three.folders[0].removed);
    try t.expect(f.gone("src/draft.md"));
    // (the list was not as run 41 left it when run 43 began: its own "before")
    try t.expectEqualStrings("old", try f.get("list.md"));
    // a later run's number in the list, or the run's own, changes nothing
    try f.put("draft.md", "a better draft");
    try f.put("list.md", "newer");
    const own = try f.store.undoIn(a, 43, f.root, null, null, &.{ .{ .run = 43, .seen = &.{.{ .folder = "src", .id = 99 }} }, .{ .run = 99, .seen = &.{.{ .folder = "src", .id = 99 }} } });
    try expectNames(&.{ "src/draft.md", "src/list.md" }, own.folders[0].undone);
    try t.expectEqualStrings("a draft", try f.get("draft.md"));
    // and so does run 41 where it was undone before run 43 began (its
    // "before" is the seventh), or when that isn't known: the draft that
    // run 43 found was made again by somebody else, with the same words
    for ([_][]const UndoneRun.Seen{ &.{.{ .folder = "src", .id = 6 }}, &.{.{ .folder = "other", .id = 9 }}, &.{} }) |seen| {
        try f.put("draft.md", "a better draft");
        try f.put("list.md", "newer");
        const early = try f.store.undoIn(a, 43, f.root, null, null, &.{.{ .run = 41, .seen = seen }});
        try expectNames(&.{ "src/draft.md", "src/list.md" }, early.folders[0].undone);
        try t.expectEqual(0, early.folders[0].removed.len + early.folders[0].theirs.len);
        try t.expectEqualStrings("a draft", try f.get("draft.md"));
    }
}

test "a_side_file_an_undone_run_had_made_is_named_beside_its_database_that_goes_back" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("app.db", "rows");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("app.db-wal", "run 41's rows");
    _ = try runSnap(&f, .after, 41, 0);
    _ = try runSnap(&f, .before, 42, 0);
    try f.tmp.dir.deleteFile(t.io, "src/app.db-wal");
    try f.put("app.db", "run 42's rows");
    _ = try runSnap(&f, .after, 42, 0);
    const u = (try f.store.undoIn(a, 42, f.root, null, null, &.{.{ .run = 41, .seen = &.{.{ .folder = "src", .id = 4 }} }})).folders[0];
    try expectNames(&.{"src/app.db"}, u.undone);
    try t.expect(f.gone("src/app.db-wal"));
    // run 42 took it away, and it does not come back: that is said
    try t.expectEqual(1, u.theirs.len);
    try t.expectEqualStrings("src/app.db-wal", u.theirs[0].path);
    try t.expectEqual(41, u.theirs[0].run);
    try t.expect(u.theirs[0].made);
}

test "a_file_changed_since_is_left_and_listed" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try f.put("b.md", "1");
    try f.put("r.md", "removed by the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    try f.put("b.md", "2");
    try f.put("m.md", "made by the run");
    try f.tmp.dir.deleteFile(t.io, "src/r.md");
    _ = try runSnap(&f, .after, 41, 0);
    // since: b.md changed again, r.md made again with other words, and
    // m.md deleted (as before the run: nothing to do)
    try f.put("b.md", "3, by hand");
    try f.put("r.md", "made again by hand");
    try f.tmp.dir.deleteFile(t.io, "src/m.md");
    const u = try f.store.undo(a, 41, f.root, null);
    try expectNames(&.{"src/a.md"}, u.folders[0].undone);
    try expectNames(&.{ "src/b.md", "src/r.md" }, u.folders[0].left);
    try t.expectEqual(1, u.already);
    try t.expectEqualStrings("1", try f.get("a.md"));
    try t.expectEqualStrings("3, by hand", try f.get("b.md"));
    try t.expectEqualStrings("made again by hand", try f.get("r.md"));
    try t.expect(f.gone("src/m.md"));
    try expectHas(try f.logText(), "\"event\":\"undo\",\"run\":41,\"folders\":\"src\",\"undone\":1,\"left\":2,\"already\":1,\"prev\":");
    // a link where the run left a file is changed since, never written through
    if (posix) {
        _ = try runSnap(&f, .before, 60, 0);
        try f.put("l.md", "the run's");
        _ = try runSnap(&f, .after, 60, 0);
        try f.tmp.dir.deleteFile(t.io, "src/l.md");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside.md", .data = "outside" });
        try f.tmp.dir.symLink(t.io, "../outside.md", "src/l.md", .{});
        const v = try f.store.undo(a, 60, f.root, null);
        try expectNames(&.{"src/l.md"}, v.folders[0].left);
        try t.expectEqualStrings("outside", try f.tmp.dir.readFileAlloc(t.io, "outside.md", a, .unlimited));
    }
}

test "a_database_goes_with_its_wal_and_shm" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("app.db", "pages");
    try f.put("app.db-wal", "wal 1");
    // a side file's name with no file of its own name: a file of its own
    try f.put("notes-journal", "a plain file");
    _ = try runSnap(&f, .before, 41, 0);
    // the run writes the database: its WAL grows, its index is made
    try f.put("app.db-wal", "wal 1 2");
    try f.put("app.db-shm", "index");
    try f.put("notes-journal", "changed");
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try expectNames(&.{ "src/app.db-shm", "src/app.db-wal", "src/notes-journal" }, u.folders[0].undone);
    try t.expectEqualStrings("pages", try f.get("app.db"));
    try t.expectEqualStrings("wal 1", try f.get("app.db-wal"));
    try t.expect(f.gone("src/app.db-shm"));
    try t.expectEqualStrings("a plain file", try f.get("notes-journal"));
    // a database used since the run: all of it is left, named by the database
    _ = try runSnap(&f, .before, 60, 0);
    try f.put("app.db", "pages 2");
    try f.put("app.db-wal", "wal 3");
    _ = try runSnap(&f, .after, 60, 0);
    try f.put("app.db-journal", "a transaction since");
    const v = try f.store.undo(a, 60, f.root, null);
    try t.expectEqual(0, v.folders[0].undone.len);
    try expectNames(&.{"src/app.db"}, v.folders[0].left);
    try t.expectEqual(0, v.folders[0].snapshot);
    try t.expectEqualStrings("pages 2", try f.get("app.db"));
    try t.expectEqualStrings("wal 3", try f.get("app.db-wal"));
    // and one whose WAL alone changed since
    try f.tmp.dir.deleteFile(t.io, "src/app.db-journal");
    try f.put("app.db-wal", "wal 3 4");
    const w = try f.store.undo(a, 60, f.root, null);
    try expectNames(&.{"src/app.db"}, w.folders[0].left);
    try t.expectEqualStrings("pages 2", try f.get("app.db"));
}

test "undo_of_a_rename_that_changes_only_capitals" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("Foo.txt", "the owner's");
    try f.put("Papers/One.md", "1");
    try f.put("Edited.md", "before");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.rename("src/Foo.txt", f.tmp.dir, "src/foo.txt", t.io);
    try f.tmp.dir.rename("src/Papers", f.tmp.dir, "src/papers", t.io);
    try f.tmp.dir.rename("src/Edited.md", f.tmp.dir, "src/edited.md", t.io);
    try f.put("edited.md", "after");
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(0, u.folders[0].failed.len);
    try t.expectEqualStrings("the owner's", try f.get("Foo.txt"));
    try t.expectEqualStrings("1", try f.get("Papers/One.md"));
    try t.expectEqualStrings("before", try f.get("Edited.md"));
    // under the names they had
    const now = try f.take("");
    const c = try f.store.load(a, try f.store.folderDir(a, "src"), now.id);
    var names: std.ArrayList([]const u8) = .empty;
    for (c.files) |x| try names.append(a, x.path);
    try expectNames(&.{ "Edited.md", "Foo.txt", "Papers/One.md" }, names.items);
}

test "undo_where_a_file_became_a_folder_or_a_folder_a_file" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("notes", "a file");
    try f.put("plans/one.md", "1");
    try f.put("plans/deep/two.md", "2");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/notes");
    try f.put("notes/today.md", "made");
    try f.put("notes/deep/more.md", "made");
    try f.tmp.dir.deleteTree(t.io, "src/plans");
    try f.put("plans", "now a file");
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(0, u.folders[0].failed.len);
    try t.expectEqualStrings("a file", try f.get("notes"));
    try t.expectEqualStrings("1", try f.get("plans/one.md"));
    try t.expectEqualStrings("2", try f.get("plans/deep/two.md"));
}

test "a_file_whose_kept_copy_is_gone_costs_nothing_that_stands_in_its_place" {
    // an empty folder there, or a link
    for ([_]bool{ false, true }) |link| {
        if (link and !posix) continue;
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("e.md", "the plan");
        try f.put("g.md", "1");
        const before = try runSnap(&f, .before, 41, 0);
        try f.tmp.dir.deleteFile(t.io, "src/e.md");
        if (link) try f.tmp.dir.symLink(t.io, "g.md", "src/e.md", .{}) else try f.tmp.dir.createDirPath(t.io, "src/e.md");
        _ = try runSnap(&f, .after, 41, 0);
        const object = try keptAt(&f, "the plan");
        try Io.Dir.cwd().deleteFile(t.io, object);
        // no undo and no restore takes it away before the copy is open, and
        // there is nothing to take back
        const u = try f.store.undo(a, 41, f.root, null);
        try t.expectEqual(0, u.folders[0].undone.len);
        try t.expectEqual(0, u.folders[0].snapshot);
        const r = try f.store.restore(a, f.source(), before.id, .{});
        try t.expectEqual(1, r.failed.len);
        try t.expectEqualStrings("e.md", r.failed[0].path);
        try t.expectEqualStrings("its kept copy is gone", r.failed[0].why);
        try t.expectEqual(0, r.written.len + r.deleted.len);
        try t.expect(!r.begun);
        const st = try f.tmp.dir.statFile(t.io, "src/e.md", .{ .follow_symlinks = false });
        try t.expectEqual(@as(Io.File.Kind, if (link) .sym_link else .directory), st.kind);
        // one that is there and can't be read: the same, for nothing there
        // is touched before the file is whole beside it
        if (!posix) continue;
        try Io.Dir.cwd().createDirPath(t.io, object);
        const half = try f.store.restore(a, f.source(), before.id, .{});
        try t.expectEqual(1, half.failed.len);
        try t.expectEqual(0, half.written.len + half.deleted.len);
        try t.expect(!half.begun);
        const still = try f.tmp.dir.statFile(t.io, "src/e.md", .{ .follow_symlinks = false });
        try t.expectEqual(@as(Io.File.Kind, if (link) .sym_link else .directory), still.kind);
        try expectNames(&.{ "e.md", "g.md" }, try namesInSrc(&f));
    }
}

test "an_undo_that_wrote_nothing_has_no_way_back_and_a_copy_that_can_t_be_read_costs_nothing" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "the plan");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    const object = try keptAt(&f, "the plan");
    try Io.Dir.cwd().deleteFile(t.io, object);
    const none = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(1, none.failed.len);
    try t.expectEqual(0, none.undone.len);
    try t.expectEqual(0, none.snapshot);
    try t.expectEqualStrings("the run's", try f.get("a.md"));
    if (!posix) return;
    // it is there and can't be read: the file stays as the run left it
    try Io.Dir.cwd().createDirPath(t.io, object);
    const half = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(1, half.failed.len);
    try t.expectEqual(0, half.undone.len);
    try t.expectEqual(0, half.snapshot);
    try t.expectEqualStrings("the run's", try f.get("a.md"));
    try expectNames(&.{"a.md"}, try namesInSrc(&f));
}

/// A disk that takes `room` bytes more and then is full.
const SmallDisk = struct {
    var room: usize = 0;

    fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
        const fits = @min(room, bytes.len);
        try out.writePositionalAll(io, bytes[0..fits], at);
        room -= fits;
        if (fits < bytes.len) return error.NoSpaceLeft;
    }
};

/// The names in `src`, sorted.
fn namesInSrc(f: *Fx) ![]const []const u8 {
    const a = f.arena.allocator();
    var dir = try f.tmp.dir.openDir(t.io, "src", .{ .iterate = true });
    defer dir.close(t.io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(t.io)) |e| try out.append(a, try a.dupe(u8, e.name));
    return sorted(a, out.items);
}

test "a_file_that_can_t_be_written_whole_stays_as_it_was_and_the_next_undo_puts_it_back" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const one: []const u8 = &@as([900]u8, @splat('1'));
    const two: []const u8 = &@as([900]u8, @splat('2'));
    try f.put("big1", one);
    try f.put("big2", two);
    try f.put("plan.md", "the plan, as it was before the run");
    const before = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/big1");
    try f.tmp.dir.deleteFile(t.io, "src/big2");
    try f.put("plan.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // the disk takes plan.md, big1 and half of big2
    f.store.write_out = SmallDisk.write;
    SmallDisk.room = "the plan, as it was before the run".len + 900 + 450;
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{ "src/big1", "src/plan.md" }, u.undone);
    try t.expectEqual(1, u.failed.len);
    try t.expectEqualStrings("src/big2", u.failed[0].path);
    try t.expectEqualStrings("the disk is full", u.failed[0].why);
    // no half of big2, under its name or another
    try expectNames(&.{ "big1", "plan.md" }, try namesInSrc(&f));
    try t.expectEqualStrings(one, try f.get("big1"));
    // with room again the same undo puts it back
    f.store.write_out = writeOut;
    const more = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/big2"}, more.undone);
    try t.expectEqual(0, more.failed.len + more.left.len);
    try t.expectEqualStrings(two, try f.get("big2"));
    // a restore the same, and a file that is there stays as it is
    try f.tmp.dir.deleteFile(t.io, "src/big2");
    try f.put("plan.md", "mine now");
    f.store.write_out = SmallDisk.write;
    SmallDisk.room = 10;
    const r = try f.store.restore(a, f.source(), before.id, .{});
    try t.expectEqual(2, r.failed.len);
    try t.expectEqual(0, r.written.len);
    try t.expect(!r.begun);
    try expectNames(&.{ "big1", "plan.md" }, try namesInSrc(&f));
    try t.expectEqualStrings("mine now", try f.get("plan.md"));
    f.store.write_out = writeOut;
    const again = try f.store.restore(a, f.source(), before.id, .{});
    try expectNames(&.{ "big2", "plan.md" }, again.written);
    try t.expectEqualStrings(two, try f.get("big2"));
    try t.expectEqualStrings("the plan, as it was before the run", try f.get("plan.md"));
}

/// The permission bits of `sub` in `src`.
fn modeOf(f: *Fx, sub: []const u8) !std.posix.mode_t {
    const st = try f.tmp.dir.statFile(t.io, try std.fs.path.join(f.arena.allocator(), &.{ "src", sub }), .{ .follow_symlinks = false });
    return st.permissions.toMode() & 0o777;
}

fn setMode(f: *Fx, sub: []const u8, mode: std.posix.mode_t) !void {
    try f.tmp.dir.setFilePermissions(t.io, try std.fs.path.join(f.arena.allocator(), &.{ "src", sub }), .fromMode(mode), .{});
}

/// What a file that is being put back lets group and others do, while it
/// is written: all the bits seen, in `seen`.
const Watched = struct {
    var seen: std.posix.mode_t = 0;

    fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
        seen |= (try out.stat(io)).permissions.toMode() & 0o077;
        try out.writePositionalAll(io, bytes, at);
    }
};

test "undo_and_restore_put_back_the_permission_bits_a_file_and_a_folder_had" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const Was = struct { []const u8, std.posix.mode_t };
    const files = [_]Was{ .{ "key.pem", 0o600 }, .{ "readonly.txt", 0o444 }, .{ "tool", 0o700 }, .{ "secret", 0o600 }, .{ "private/deep/note.md", 0o640 }, .{ "shared.md", 0o664 } };
    const dirs = [_]Was{ .{ "private", 0o700 }, .{ "private/deep", 0o750 } };
    for (files) |x| try f.put(x[0], x[0]);
    for (files) |x| try setMode(&f, x[0], x[1]);
    for (dirs) |x| try setMode(&f, x[0], x[1]);
    try setMode(&f, "", 0o750);
    const before = try runSnap(&f, .before, 41, 0);
    // the run removes them, and lets everyone read `secret`
    const away = struct {
        fn all(fx: *Fx) !void {
            for ([_][]const u8{ "key.pem", "readonly.txt", "tool", "shared.md" }) |name| try fx.tmp.dir.deleteFile(t.io, try std.fs.path.join(fx.arena.allocator(), &.{ "src", name }));
            try fx.tmp.dir.deleteTree(t.io, "src/private");
            try setMode(fx, "secret", 0o644);
        }
    };
    try away.all(&f);
    _ = try runSnap(&f, .after, 41, 0);
    const same = struct {
        fn all(fx: *Fx, fs: []const Was, ds: []const Was) !void {
            for (fs) |x| {
                try t.expectEqual(x[1], try modeOf(fx, x[0]));
                try t.expectEqualStrings(x[0], try fx.get(x[0]));
            }
            for (ds) |x| try t.expectEqual(x[1], try modeOf(fx, x[0]));
        }
    };
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{ "src/key.pem", "src/private/deep/note.md", "src/readonly.txt", "src/secret", "src/shared.md", "src/tool" }, u.undone);
    try t.expectEqual(0, u.failed.len);
    try same.all(&f, &files, &dirs);
    // again as before the run: nothing more to undo
    const none = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(files.len, none.already);
    // a restore the same, and its way back gives the modes of before it
    try away.all(&f);
    try setMode(&f, "secret", 0o640);
    const r = try f.store.restore(a, f.source(), before.id, .{});
    try expectNames(&.{ "key.pem", "private/deep/note.md", "readonly.txt", "secret", "shared.md", "tool" }, r.written);
    try same.all(&f, &files, &dirs);
    _ = try f.store.restore(a, f.source(), r.before_id, .{});
    try t.expectEqual(0o640, try modeOf(&f, "secret"));
    try t.expect(f.gone("src/key.pem"));
    // the folder itself, made again
    try f.tmp.dir.deleteTree(t.io, "src");
    _ = try f.store.restore(a, f.source(), before.id, .{});
    try t.expectEqual(0o750, try modeOf(&f, ""));
    try same.all(&f, &files, &dirs);
    // no file that only its owner could read is open to others while it is
    // written, nor is one in a folder that was the owner's alone
    for ([_][]const u8{ "shared.md", "readonly.txt" }) |name| try f.tmp.dir.deleteFile(t.io, try std.fs.path.join(a, &.{ "src", name }));
    _ = try f.store.take(a, f.source(), .{ .when = .hand });
    try setMode(&f, "private/deep", 0o700);
    try setMode(&f, "private/deep/note.md", 0o600);
    const narrow = try f.store.take(a, f.source(), .{ .when = .hand });
    for ([_][]const u8{ "key.pem", "tool", "secret" }) |name| try f.tmp.dir.deleteFile(t.io, try std.fs.path.join(a, &.{ "src", name }));
    try f.tmp.dir.deleteTree(t.io, "src/private");
    f.store.write_out = Watched.write;
    Watched.seen = 0;
    const w = try f.store.restore(a, f.source(), narrow.id, .{});
    try t.expectEqual(4, w.written.len);
    try t.expectEqual(0, Watched.seen);
}

/// Something else at work in the folder while a restore writes: at the
/// first bytes written, `src/ro` is moved away and a link to `outside`
/// (`link`), or another folder, stands in its place.
const Swapped = struct {
    var dir: ?Io.Dir = null;
    var link = true;

    fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
        if (dir) |d| {
            dir = null;
            try Io.Dir.rename(d, "src/ro", d, "src/ro-moved", io);
            if (link) try d.symLink(io, "../outside", "src/ro", .{ .is_directory = true }) else try d.createDir(io, "src/ro", .fromMode(0o755));
        }
        try out.writePositionalAll(io, bytes, at);
    }
};

test "a_folder_swapped_for_a_link_while_files_go_back_changes_nothing_outside" {
    if (!posix) return;
    for ([_]bool{ true, false }) |link| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("ro/one.md", "1");
        try f.put("ro/two.md", "2");
        try setMode(&f, "ro", 0o500);
        const before = try f.take("");
        try setMode(&f, "ro", 0o700);
        try f.tmp.dir.deleteTree(t.io, "src/ro");
        try f.tmp.dir.createDirPath(t.io, "outside");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/keep", .data = "kept" });
        try f.tmp.dir.setFilePermissions(t.io, "outside", .fromMode(0o755), .{});
        f.store.write_out = Swapped.write;
        Swapped.dir = f.tmp.dir;
        Swapped.link = link;
        const r = try f.store.restore(a, f.source(), before.id, .{});
        try t.expect(Swapped.dir == null);
        // nothing outside has another mode, or a file more
        try t.expectEqual(0o755, (try f.tmp.dir.statFile(t.io, "outside", .{})).permissions.toMode() & 0o777);
        var out = try f.tmp.dir.openDir(t.io, "outside", .{ .iterate = true });
        defer out.close(t.io);
        var it = out.iterate();
        while (try it.next(t.io)) |e| try t.expectEqualStrings("keep", e.name);
        // the file that was being written is where its folder went
        try t.expectEqualStrings("1", try f.get("ro-moved/one.md"));
        if (link) {
            // and the next one is not written through the link
            try t.expectEqual(2, r.failed.len);
            try t.expectEqualStrings("ro/two.md", r.failed[0].path);
            try t.expectEqualStrings("a symbolic link on the way", r.failed[0].why);
            try t.expectEqual(.sym_link, (try f.tmp.dir.statFile(t.io, "src/ro", .{ .follow_symlinks = false })).kind);
        } else {
            // another folder there is not the one that was made: it keeps its mode
            try t.expectEqual(1, r.failed.len);
            try t.expectEqualStrings("2", try f.get("ro/two.md"));
            try t.expectEqual(0o755, try modeOf(&f, "ro"));
        }
        // the one that was made could not get the bits it had: it is named
        try t.expectEqualStrings("ro/", r.failed[r.failed.len - 1].path);
        try t.expectEqualStrings("its permission bits could not be set back", r.failed[r.failed.len - 1].why);
        try setMode(&f, "ro-moved", 0o700);
    }
}

/// Something else at work in the folder while a snapshot is taken: when
/// the take comes to `at` (a folder it is about to go into, or a file it
/// is about to read), `src/zsub` is moved away and a link to `outside`
/// stands in its place.
const Flipped = struct {
    var dir: ?Io.Dir = null;
    var at: []const u8 = "";

    fn hook(rel: []const u8) void {
        const d = dir orelse return;
        if (!std.mem.eql(u8, rel, at)) return;
        dir = null;
        Io.Dir.rename(d, "src/zsub", d, "src/zsub-moved", t.io) catch return;
        d.symLink(t.io, "../outside", "src/zsub", .{ .is_directory = true }) catch {};
    }
};

test "a_snapshot_reads_nothing_through_a_link_put_in_a_folder_s_place_while_it_is_taken" {
    if (!posix) return;
    // the link comes just before the folder is gone into; or after its
    // files were seen, before one of them is read (the last form: before
    // the first of them is, so the folder is not open yet)
    for ([_]struct { []const u8, bool }{ .{ "zsub", false }, .{ "zsub/secret", false }, .{ "zsub/secret", true } }) |form| {
        const at, const alone = form;
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("a.md", "x");
        if (!alone) try f.put("zsub/in.md", "inside");
        try f.put("zsub/secret", "a secret of the folder's own");
        try f.tmp.dir.createDirPath(t.io, "outside");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/secret", .data = "the owner's key" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/in.md", .data = "outside" });
        f.store.take_hook = Flipped.hook;
        Flipped.dir = f.tmp.dir;
        Flipped.at = at;
        // a run's "before", taken while the folder is swapped
        const before = try runSnap(&f, .before, 41, 0);
        try t.expect(Flipped.dir == null);
        f.store.take_hook = null;
        errdefer std.debug.print("swapped at {s}:\n{s}\n", .{ at, f.snapText("src", before.id) catch "" });
        // nothing of the folder outside is in the store, under any name
        const outside = try keptAt(&f, "the owner's key");
        try t.expectError(error.FileNotFound, Io.Dir.cwd().statFile(t.io, outside, .{}));
        try t.expectError(error.FileNotFound, Io.Dir.cwd().statFile(t.io, try keptAt(&f, "outside"), .{}));
        // the snapshot says that a link is there; or it has the file as the
        // folder itself has it (read by the folder's handle, opened before it
        // was moved away), or says that it could not read it
        const text = try f.snapText("src", before.id);
        const own = std.mem.indexOf(u8, text, "\tzsub/secret\t") != null;
        if (alone) try t.expect(!own);
        if (std.mem.eql(u8, at, "zsub")) {
            try expectHas(text, "\n-\tlink\tzsub\n");
            try t.expect(std.mem.indexOf(u8, text, "\tzsub/") == null);
        } else if (own) {
            _ = try Io.Dir.cwd().statFile(t.io, try keptAt(&f, "a secret of the folder's own"), .{});
            try expectHas(text, "\t28\t-\t");
        } else try expectHas(text, "\n-\tunreadable\tzsub/secret\n");
        // the run goes on with the folder as it was, and removes the secret;
        // its undo puts back what the folder had, never what was outside
        try f.tmp.dir.deleteFile(t.io, "src/zsub");
        try Io.Dir.rename(f.tmp.dir, "src/zsub-moved", f.tmp.dir, "src/zsub", t.io);
        try f.tmp.dir.deleteFile(t.io, "src/zsub/secret");
        try f.put("a.md", "y");
        _ = try runSnap(&f, .after, 41, 0);
        const u = try f.store.undo(a, 41, f.root, null);
        try t.expectEqual(0, u.folders[0].removed.len);
        if (own) {
            try expectNames(&.{ "src/a.md", "src/zsub/secret" }, u.folders[0].undone);
            try t.expectEqualStrings("a secret of the folder's own", try f.get("zsub/secret"));
        } else {
            try expectNames(&.{"src/a.md"}, u.folders[0].undone);
            try t.expect(f.gone("src/zsub/secret"));
        }
        // (what the "before" could not look at is not taken for the run's)
        if (!alone) try t.expectEqualStrings("inside", try f.get("zsub/in.md"));
        try t.expectEqualStrings("the owner's key", try f.tmp.dir.readFileAlloc(t.io, "outside/secret", a, .unlimited));
        // and a restore of that snapshot writes nothing from out there either
        _ = try f.store.restore(a, f.source(), before.id, .{});
        try t.expect(f.gone("src/zsub/secret") or !std.mem.eql(u8, "the owner's key", try f.get("zsub/secret")));
    }
}

/// A disk that answers with an error: for the entries of folder `at`, or
/// for a look at entry `at`.
const Unread = struct {
    var what: Unseen = .list;
    var at: []const u8 = "";

    fn fails(w: Unseen, rel: []const u8) bool {
        return w == what and std.mem.eql(u8, rel, at);
    }
};

test "what_a_snapshot_could_not_look_at_is_named_as_left_out_never_passed_over" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try f.put("other.md", "the owner's");
    try f.put("sub/one.md", "1");
    try f.put("sub/deep/two.md", "2");
    f.store.take_fails = Unread.fails;
    // an entry that can't be looked at: named, with why
    Unread.what = .look;
    Unread.at = "other.md";
    const one = try f.take("");
    try t.expectEqual(3, one.files);
    try expectHas(try f.snapText("src", one.id), "\n-\tunreadable\tother.md\n");
    // a folder whose entries can't be read on: the folder itself is named,
    // and so all that is in it counts as left out
    Unread.what = .list;
    Unread.at = "sub";
    const two = try f.take("");
    try t.expectEqual(2, two.files);
    try expectHas(try f.snapText("src", two.id), "\n-\tunreadable\tsub\n");
    // the kept folder itself: no snapshot, not a part of one
    Unread.at = "";
    try t.expectError(error.CantBeRead, f.take(""));
    try t.expectEqual(2, (try f.store.list(a, "src")).len);
    try t.expectEqualStrings("it can't be read", whyNot(error.CantBeRead));
    // a run's "before" that could not read a folder and a file: its undo
    // removes or writes over nothing of them
    Unread.at = "sub";
    const before = try runSnap(&f, .before, 41, 0);
    try expectHas(try f.snapText("src", before.id), "\n-\tunreadable\tsub\n");
    f.store.take_fails = null;
    try f.put("a.md", "2");
    try f.put("sub/one.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try t.expectEqual(0, u.removed.len);
    try t.expectEqual(1, u.kept.len);
    try t.expectEqualStrings("src/sub/", u.kept[0].path);
    try t.expectEqual(2, u.kept[0].files);
    try t.expectEqualStrings("the run's", try f.get("sub/one.md"));
    try t.expectEqualStrings("2", try f.get("sub/deep/two.md"));
}

test "a_database_whose_file_or_side_file_the_before_had_left_out_stays_whole" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.max_file = 20;
    const big = "more than twenty bytes of it";
    // the database left out (over the size), its -wal kept
    try f.put("one.db", big ++ ", one");
    try f.put("one.db-wal", "wal 1");
    // the reverse: the database kept, its -wal left out
    try f.put("two.db", "db 1");
    try f.put("two.db-wal", big ++ ", two");
    // and one whose left-out -wal the run takes away
    try f.put("three.db", "db 1");
    try f.put("three.db-wal", big ++ ", three");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("one.db-wal", "wal 2");
    try f.put("two.db", "db 2");
    try f.put("three.db", "db 2");
    try f.tmp.dir.deleteFile(t.io, "src/three.db-wal");
    _ = try runSnap(&f, .after, 41, 0);
    for (0..2) |n| {
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        // a group goes back whole or not at all: the first two stay as the
        // run left them, each named with why
        if (n == 0) try expectNames(&.{"src/three.db"}, u.undone) else try t.expectEqual(0, u.undone.len);
        try t.expectEqual(0, u.removed.len + u.left.len + u.failed.len);
        try t.expectEqual(2, u.kept.len);
        try t.expectEqualStrings("src/one.db", u.kept[0].path);
        try t.expectEqualStrings("not in the snapshot taken before the run", u.kept[0].why);
        try t.expectEqualStrings("src/two.db", u.kept[1].path);
        try t.expectEqualStrings("its two.db-wal is not in the snapshot taken before the run", u.kept[1].why);
        try t.expectEqualStrings("wal 2", try f.get("one.db-wal"));
        try t.expectEqualStrings("db 2", try f.get("two.db"));
        try t.expectEqualStrings(big ++ ", two", try f.get("two.db-wal"));
        try t.expectEqualStrings("db 1", try f.get("three.db"));
    }
}

test "what_the_snapshot_before_a_run_had_left_out_is_not_the_run_s_to_take_back" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.max_file = 10;
    try f.put("a.md", "1");
    try f.put("big.bin", "more than ten bytes of the owner's");
    try f.tmp.dir.createDirPath(t.io, "elsewhere");
    try f.tmp.dir.symLink(t.io, "../elsewhere", "src/linked", .{ .is_directory = true });
    _ = try runSnap(&f, .before, 41, 0);
    // the run makes the big file a small one, puts a folder with a file in
    // the link's place, and changes a.md
    try f.put("big.bin", "small");
    try f.tmp.dir.deleteFile(t.io, "src/linked");
    try f.put("linked/in.md", "the run's");
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    for (0..2) |n| {
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        // only what the "before" had is put back; the rest stays, and is named
        if (n == 0) try expectNames(&.{"src/a.md"}, u.undone) else try t.expectEqual(0, u.undone.len);
        try t.expectEqual(0, u.removed.len + u.left.len + u.failed.len);
        try t.expectEqual(2, u.kept.len);
        try t.expectEqualStrings("src/big.bin", u.kept[0].path);
        try t.expectEqualStrings("src/linked/", u.kept[1].path);
        for (u.kept) |k| try t.expectEqualStrings("not in the snapshot taken before the run", k.why);
        try t.expectEqualStrings("small", try f.get("big.bin"));
        try t.expectEqualStrings("the run's", try f.get("linked/in.md"));
        try t.expectEqualStrings("1", try f.get("a.md"));
    }
}

test "a_link_where_a_folder_or_a_file_should_be_is_never_gone_through" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a/b/deep.md", "deep");
    try f.put("a/made.md", "of before");
    try f.put("key", "mine");
    try setMode(&f, "key", 0o600);
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/a/b/deep.md");
    try f.put("a/b/new.md", "the run's");
    try f.tmp.dir.deleteFile(t.io, "src/key");
    _ = try runSnap(&f, .after, 41, 0);
    // since the run: a/b is a link to a folder outside that has the run's
    // file too, and key a link to a file outside
    try f.tmp.dir.createDirPath(t.io, "outside");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/new.md", .data = "the run's" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/theirs", .data = "theirs" });
    try f.tmp.dir.setFilePermissions(t.io, "outside/theirs", .fromMode(0o644), .{});
    try f.tmp.dir.deleteTree(t.io, "src/a/b");
    try f.tmp.dir.symLink(t.io, "../../outside", "src/a/b", .{ .is_directory = true });
    try f.tmp.dir.symLink(t.io, "../outside/theirs", "src/key", .{});
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    // nothing is made, deleted or changed in its mode out there
    try t.expect(f.gone("outside/deep.md"));
    try t.expectEqualStrings("the run's", try f.tmp.dir.readFileAlloc(t.io, "outside/new.md", a, .unlimited));
    try t.expectEqualStrings("theirs", try f.tmp.dir.readFileAlloc(t.io, "outside/theirs", a, .unlimited));
    try t.expectEqual(0o644, (try f.tmp.dir.statFile(t.io, "outside/theirs", .{})).permissions.toMode() & 0o777);
    try t.expectEqual(0, u.undone.len);
    // a restore replaces the link that is where a file was, by the file with
    // its own mode, and leaves what the link led to
    const r = try f.store.restore(a, f.source(), 1, .{});
    try expectNames(&.{"key"}, r.written);
    try t.expectEqual(1, r.failed.len);
    try t.expectEqualStrings("a/b/deep.md", r.failed[0].path);
    try t.expectEqualStrings("a symbolic link on the way", r.failed[0].why);
    try t.expectEqual(.file, (try f.tmp.dir.statFile(t.io, "src/key", .{ .follow_symlinks = false })).kind);
    try t.expectEqual(0o600, try modeOf(&f, "key"));
    try t.expectEqualStrings("theirs", try f.tmp.dir.readFileAlloc(t.io, "outside/theirs", a, .unlimited));
    try t.expectEqual(0o644, (try f.tmp.dir.statFile(t.io, "outside/theirs", .{})).permissions.toMode() & 0o777);
    try t.expect(f.gone("outside/deep.md"));
    try t.expectEqualStrings("the run's", try f.tmp.dir.readFileAlloc(t.io, "outside/new.md", a, .unlimited));
}

/// A group of this process's that `src/a.md` isn't in; null: none.
fn otherGroup(f: *Fx, gid: std.posix.gid_t) ?std.posix.gid_t {
    const r = std.process.run(f.arena.allocator(), t.io, .{ .argv = &.{ "id", "-G" } }) catch return null;
    var it = std.mem.tokenizeAny(u8, r.stdout, " \n");
    while (it.next()) |x| {
        const g = std.fmt.parseInt(std.posix.gid_t, x, 10) catch continue;
        if (g != gid) return g;
    }
    return null;
}

test "a_file_put_back_keeps_the_group_the_attributes_and_the_access_list_of_the_one_it_replaces" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try setMode(&f, "a.md", 0o640);
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    var old = try f.tmp.dir.openFile(t.io, "src/a.md", .{ .mode = .read_write });
    defer old.close(t.io);
    const own = try fileattrs.ids(old);
    // (an account in one group alone has no other to give it)
    const group = otherGroup(&f, own.gid) orelse own.gid;
    if (group != own.gid) try old.setOwner(t.io, null, group);
    const kept = if (fileattrs.set(old, "user.harness.test", "mine")) true else |_| false;
    // files made in the folder from now on can be read by everyone
    if (builtin.os.tag == .macos) {
        const r = try std.process.run(a, t.io, .{ .argv = &.{ "/bin/chmod", "+a", "everyone allow read,file_inherit", f.src } });
        try t.expect(r.term == .exited and r.term.exited == 0);
    }
    if (builtin.os.tag == .linux) {
        var dir = try f.tmp.dir.openDir(t.io, "src", .{ .iterate = true });
        defer dir.close(t.io);
        // version 2, then tag, bits and id of each entry: a user (12345)
        // may read
        const list = "\x02\x00\x00\x00" ++ "\x01\x00\x07\x00\xff\xff\xff\xff" ++ "\x02\x00\x04\x00\x39\x30\x00\x00" ++
            "\x04\x00\x04\x00\xff\xff\xff\xff" ++ "\x10\x00\x04\x00\xff\xff\xff\xff" ++ "\x20\x00\x00\x00\xff\xff\xff\xff";
        // (a file system without them has nothing to hand down)
        if (fileattrs.set(.{ .handle = dir.handle, .flags = .{ .nonblocking = false } }, "system.posix_acl_default", list)) {
            try f.put("new.md", "");
            var new = try f.tmp.dir.openFile(t.io, "src/new.md", .{});
            defer new.close(t.io);
            try t.expect(try fileattrs.hasList(a, new));
        } else |_| {}
    }
    for ([_]bool{ true, false }) |undo| {
        try f.put("a.md", "2");
        if (undo) {
            const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
            try expectNames(&.{"src/a.md"}, u.undone);
        } else try expectNames(&.{"a.md"}, (try f.store.restore(a, f.source(), before.id, .{})).written);
        try t.expectEqualStrings("1", try f.get("a.md"));
        try t.expectEqual(0o640, try modeOf(&f, "a.md"));
        var new = try f.tmp.dir.openFile(t.io, "src/a.md", .{});
        defer new.close(t.io);
        try t.expectEqual(group, (try fileattrs.ids(new)).gid);
        if (kept) try t.expectEqualStrings("mine", (try fileattrs.get(a, new, "user.harness.test")).?);
        // no more than the old one had: nothing from the folder
        try t.expect(!try fileattrs.hasList(a, new));
    }
}

test "a_file_harness_left_half_written_beside_its_place_is_removed_and_never_taken_for_the_owner_s" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const left = beside_prefix ++ "0123456789abcdef";
    try f.put("a.md", "1");
    try f.put("sub/b.md", "2");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // harness was killed while it wrote: here, in a folder, and in the run
    try f.put(left, "1 as it wa");
    try f.put("sub/" ++ left, "2 as it wa");
    // names that are not quite so are the owner's, and so is a folder
    try f.put(beside_prefix ++ "0123456789abcdeg", "mine");
    try f.put(beside_prefix ++ "ABCDEF0123456789", "mine");
    try f.put("sub/" ++ beside_prefix ++ "0123456789abcdef0", "mine");
    try f.put("dir/" ++ left ++ "/c.md", "mine");
    try f.tmp.dir.createDirPath(t.io, "outside");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "outside/" ++ left, .data = "theirs" });
    if (posix) {
        try f.tmp.dir.symLink(t.io, "../outside", "src/link", .{ .is_directory = true });
        try f.tmp.dir.createDirPath(t.io, "src/dir2");
        try f.tmp.dir.symLink(t.io, "../../outside/" ++ left, "src/dir2/" ++ left, .{});
    }
    const taken = try f.take("");
    // the owner's four new ones and the two there were
    try t.expectEqual(6, taken.files);
    try t.expectEqual(4, taken.changed);
    try t.expect(f.gone("src/" ++ left));
    try t.expect(f.gone("src/sub/" ++ left));
    try t.expectEqualStrings("mine", try f.get("dir/" ++ left ++ "/c.md"));
    try t.expect(!f.gone("outside/" ++ left));
    if (posix) try t.expect(!f.gone("src/dir2/" ++ left));
    // an undo does not name it, and takes it away before it writes
    try f.put(left, "1 as it wa");
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try t.expectEqual(0, u.left.len + u.failed.len + u.kept.len);
    try t.expect(f.gone("src/" ++ left));
    if (!posix) return;
    // one that can't be removed is in no snapshot as a file either, and is
    // named there as left out
    try f.put("ro/c.md", "3");
    _ = try f.take("");
    try f.put("ro/" ++ left, "3 as");
    try setMode(&f, "ro", 0o555);
    defer setMode(&f, "ro", 0o755) catch {};
    const still = try f.take("");
    try t.expectEqual(0, still.changed);
    try t.expect(!f.gone("src/ro/" ++ left));
    try expectHas(try f.snapText("src", still.id), "-\ttemporary\tro/" ++ left ++ "\n");
}

/// A file that has what harness may not give to another; or its group alone.
const Carry = struct {
    fn none(gpa: std.mem.Allocator, io: Io, from: Io.File, to: Io.File) anyerror!bool {
        _ = .{ gpa, io, from, to };
        return error.NotAsItWas;
    }
    fn noGroup(gpa: std.mem.Allocator, io: Io, from: Io.File, to: Io.File) anyerror!bool {
        _ = try fileattrs.carry(gpa, io, from, to);
        return false;
    }
};

test "a_file_that_a_new_one_can_t_be_like_is_not_put_back_but_for_its_group_alone" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const bits = [_][2]std.posix.mode_t{ .{ 0o640, 0o600 }, .{ 0o664, 0o644 }, .{ 0o755, 0o755 }, .{ 0o770, 0o700 } };
    var names: [bits.len][]const u8 = undefined;
    for (bits, &names) |b, *n| {
        n.* = try std.fmt.allocPrint(a, "{o}", .{b[0]});
        try f.put(n.*, "as it was before the run");
        try setMode(&f, n.*, b[0]);
    }
    _ = try runSnap(&f, .before, 41, 0);
    for (names) |n| try f.put(n, "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    f.store.carry = Carry.none;
    const no = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(0, no.undone.len);
    try t.expectEqual(0, no.snapshot);
    for (no.failed) |x| try t.expectEqualStrings("a new file can't have its owner, attributes or access list", x.why);
    for (names, bits) |n, b| {
        try t.expectEqualStrings("the run's", try f.get(n));
        try t.expectEqual(b[0], try modeOf(&f, n));
    }
    // its group is one the owner isn't in: whoever is in the new one may do
    // no more than all others
    f.store.carry = Carry.noGroup;
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(bits.len, u.undone.len);
    try t.expectEqual(0, u.failed.len);
    for (names, bits) |n, b| {
        try t.expectEqualStrings("as it was before the run", try f.get(n));
        try t.expectEqual(b[1], try modeOf(&f, n));
    }
    try t.expectEqual(bits.len, (try namesInSrc(&f)).len);
}

test "a_file_made_in_tmp_and_one_nobody_may_delete" {
    if (builtin.os.tag != .macos) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // what is made in /tmp has the group wheel, which an owner is rarely in
    const made = try std.fmt.allocPrint(a, "/private/tmp/harness-test-{x}", .{Io.Clock.real.now(t.io).nanoseconds});
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = made, .data = "as it was before the run", .flags = .{ .permissions = .fromMode(0o640) } });
    Io.Dir.rename(Io.Dir.cwd(), made, f.tmp.dir, "src/a.md", t.io) catch return Io.Dir.cwd().deleteFile(t.io, made);
    try f.put("kept.md", "as it was before the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    try f.put("kept.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    const list = [_][]const u8{ "/bin/chmod", "+a", "everyone deny delete", try std.fs.path.join(a, &.{ f.src, "kept.md" }) };
    const r = try std.process.run(a, t.io, .{ .argv = &list });
    try t.expect(r.term == .exited and r.term.exited == 0);
    defer _ = std.process.run(a, t.io, .{ .argv = &.{ "/bin/chmod", "-N", list[3] } }) catch {};
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try t.expectEqualStrings("as it was before the run", try f.get("a.md"));
    try t.expect(try modeOf(&f, "a.md") & 0o077 & ~@as(std.posix.mode_t, 0o040) == 0);
    // the list forbids it to be replaced, and harness's own file beside it,
    // which has the list too, goes all the same
    try t.expectEqualStrings("in use or not allowed", u.failed[0].why);
    try t.expectEqualStrings("the run's", try f.get("kept.md"));
    try expectNames(&.{ "a.md", "kept.md" }, try namesInSrc(&f));
}

/// Stands in for Windows' way to put a file in another's place, where it
/// fails.
const Replace = struct {
    var fails: anyerror = error.AccessDenied;

    fn call(_: std.mem.Allocator, _: Io, _: Io.Dir, _: ?Io.File, _: []const u8, _: []const u8, _: Io.File.Stat) anyerror!void {
        return fails;
    }
};

test "a_file_that_does_not_get_into_its_place_leaves_the_old_one_there_and_nothing_beside_it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    const is = (try f.tmp.dir.statFile(t.io, "src/a.md", .{})).inode;
    _ = try runSnap(&f, .after, 41, 0);
    f.store.replace = Replace.call;
    for ([_]struct { anyerror, []const u8 }{
        .{ error.AccessDenied, "in use or not allowed" },
        .{ error.ChangedMeanwhile, "changed while it was being put back; left as it is" },
        .{ error.NotAsItWas, "a new file can't have its owner, attributes or access list" },
        .{ error.NoSpaceLeft, "the disk is full" },
        .{ error.NotReplaced, "the system answers with an error" },
    }) |x| {
        Replace.fails, const why = x;
        const no = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expectEqual(0, no.undone.len);
        try t.expectEqualStrings(why, no.failed[0].why);
        // (nothing was touched: no way back is named)
        try t.expectEqual(0, no.snapshot);
        try t.expectEqualStrings("the run's", try f.get("a.md"));
        try t.expectEqual(is, (try f.tmp.dir.statFile(t.io, "src/a.md", .{})).inode);
        try expectNames(&.{"a.md"}, try namesInSrc(&f));
    }
}

test "what_one_file_needs_is_given_back_before_the_next" {
    const Way = struct {
        /// (as much as Windows' way needs for a file's other streams)
        fn replace(al: std.mem.Allocator, io: Io, dir: Io.Dir, _: ?Io.File, tmp: []const u8, name: []const u8, _: Io.File.Stat) anyerror!void {
            @memset(try al.alloc(u8, 64 * 1024), 0);
            try Io.Dir.rename(dir, tmp, dir, name, io);
        }
    };
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const n = 40;
    for ([_][]const u8{ "1", "2" }, [_]When{ .before, .after }) |data, when| {
        for (0..n) |i| try f.put(try std.fmt.allocPrint(a, "{d}.md", .{i}), data);
        _ = try runSnap(&f, when, 41, 0);
    }
    f.store.replace = Way.replace;
    var undos: std.heap.ArenaAllocator = .init(t.allocator);
    defer undos.deinit();
    const u = (try f.store.undo(undos.allocator(), 41, f.root, null)).folders[0];
    try t.expectEqual(n, u.undone.len);
    try t.expect(undos.queryCapacity() < n * 32 * 1024);
}

test "a_file_put_back_on_windows_keeps_its_own_access_list" {
    if (builtin.os.tag != .windows) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const file = try std.fs.path.join(a, &.{ f.src, "a.md" });
    try f.put("a.md", "as it was before the run");
    // (everyone's own entry in place of what the folder hands down)
    _ = try printed(a, &.{ "icacls.exe", file, "/inheritance:r", "/grant", "*S-1-1-0:(F)" });
    const own = try printed(a, &.{ "icacls.exe", file });
    // another stream, hidden, and the time it was made
    const other = try std.mem.concat(a, u8, &.{ file, ":from" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = other, .data = "the web" });
    _ = try printed(a, &.{ "attrib.exe", "+h", file });
    // (when it was made and its attributes: not its size and last change)
    const look = [_][]const u8{ "powershell.exe", "-NoProfile", "-Command", try std.fmt.allocPrint(a, "$f = Get-Item -Force -LiteralPath '{s}'; $f.CreationTimeUtc.Ticks; [int]$f.Attributes", .{file}) };
    const was = try printed(a, &look);
    _ = try runSnap(&f, .before, 41, 0);
    {
        // (a hidden file is written over, not made anew)
        var out = try f.tmp.dir.openFile(t.io, "src/a.md", .{ .mode = .read_write });
        defer out.close(t.io);
        try out.setLength(t.io, 0);
        try out.writePositionalAll(t.io, "the run's", 0);
    }
    _ = try runSnap(&f, .after, 41, 0);
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try t.expectEqualStrings("as it was before the run", try f.get("a.md"));
    try t.expectEqualStrings(own, try printed(a, &.{ "icacls.exe", file }));
    try t.expectEqualStrings("the web", try Io.Dir.cwd().readFileAlloc(t.io, other, a, .unlimited));
    try t.expectEqualStrings(was, try printed(a, &look));
    try expectNames(&.{"a.md"}, try namesInSrc(&f));
}

/// What a program prints (`args`), for the tests of what Windows keeps.
fn printed(a: std.mem.Allocator, args: []const []const u8) ![]const u8 {
    const r = try std.process.run(a, t.io, .{ .argv = args });
    if (r.term == .exited and r.term.exited == 0) return r.stdout;
    std.debug.print("\n{s} ended with {any}: {s}{s}\n", .{ args[args.len - 1], r.term, r.stdout, r.stderr });
    return error.CommandFailed;
}

/// The access list of the file `name` in `src`, as text, with its marks.
fn listOn(f: *Fx, name: []const u8) ![]const u8 {
    const a = f.arena.allocator();
    const out = try printed(a, &.{ "powershell.exe", "-NoProfile", "-Command", try std.fmt.allocPrint(a, "(Get-Acl -LiteralPath '{s}\\{s}').GetSecurityDescriptorSddlForm('Access')", .{ f.src, name }) });
    try t.expectStringStartsWith(out, "D:");
    return out;
}

test "a_file_put_back_has_its_access_list_before_its_first_byte_on_windows" {
    if (builtin.os.tag != .windows) return;
    const Seen = struct {
        var fx: *Fx = undefined;
        var list: []const u8 = "";

        fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
            if (at == 0) for (try namesInSrc(fx)) |name| if (isBeside(name)) {
                list = try listOn(fx, name);
            };
            return writeOut(io, out, bytes, at);
        }
    };
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    const file = try std.fs.path.join(a, &.{ f.src, "a.md" });
    _ = try printed(a, &.{ "icacls.exe", file, "/inheritance:r", "/grant", "*S-1-5-32-545:(R)", "/grant", "*S-1-1-0:(F)" });
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    const own = try listOn(&f, "a.md");
    Seen.fx = &f;
    Seen.list = "";
    f.store.write_out = Seen.write;
    try expectNames(&.{"src/a.md"}, (try f.store.undo(a, 41, f.root, null)).folders[0].undone);
    try t.expectEqualStrings(own, Seen.list);
}

test "the_marks_of_an_access_list_stay_on_windows" {
    if (builtin.os.tag != .windows) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("closed.md", "1");
    try f.put("open.md", "1");
    // one that takes nothing from its folder any more, and one that does
    _ = try printed(a, &.{ "icacls.exe", try std.fs.path.join(a, &.{ f.src, "closed.md" }), "/inheritance:r", "/grant", "*S-1-1-0:(F)" });
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("closed.md", "2");
    try f.put("open.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    const closed = try listOn(&f, "closed.md");
    const open = try listOn(&f, "open.md");
    try t.expectEqual(2, (try f.store.undo(a, 41, f.root, null)).folders[0].undone.len);
    try t.expectEqualStrings(closed, try listOn(&f, "closed.md"));
    try t.expectEqualStrings(open, try listOn(&f, "open.md"));
}

test "a_new_file_goes_also_when_the_list_it_took_forbids_that_on_windows" {
    if (builtin.os.tag != .windows) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // neither the file's list nor the folder's lets anyone delete it, so it
    // can't be replaced, and nor could the new one be deleted by its name
    const file = try std.fs.path.join(a, &.{ f.src, "a.md" });
    defer _ = printed(a, &.{ "icacls.exe", f.src, "/reset", "/T", "/C" }) catch "";
    _ = try printed(a, &.{ "icacls.exe", file, "/inheritance:r", "/grant", "*S-1-1-0:(RX,W)" });
    _ = try printed(a, &.{ "icacls.exe", f.src, "/deny", "*S-1-1-0:(DC)" });
    const no = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(0, no.undone.len);
    try t.expectEqualStrings("in use or not allowed", no.failed[0].why);
    try t.expectEqualStrings("the run's", try f.get("a.md"));
    try expectNames(&.{"a.md"}, try namesInSrc(&f));
}

test "a_file_that_a_program_has_open_for_writing_is_not_put_back_on_windows" {
    if (builtin.os.tag != .windows) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    {
        // (it lets others do all to the file, as Node and Rust programs do:
        // what it wrote next would go into a file without a name)
        var held = try f.tmp.dir.openFile(t.io, "src/a.md", .{ .mode = .read_write });
        defer held.close(t.io);
        const no = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expectEqual(0, no.undone.len);
        try t.expectEqualStrings("in use or not allowed", no.failed[0].why);
        try t.expectEqualStrings("the run's", try f.get("a.md"));
        try expectNames(&.{"a.md"}, try namesInSrc(&f));
    }
    // one that reads it is no hindrance, and reads on in the old one
    var reads = try f.tmp.dir.openFile(t.io, "src/a.md", .{});
    defer reads.close(t.io);
    try expectNames(&.{"src/a.md"}, (try f.store.undo(a, 41, f.root, null)).folders[0].undone);
    try t.expectEqualStrings("as it was before the run", try f.get("a.md"));
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("the run's", buf[0..try readSome(reads, t.io, &buf)]);
}

test "a_file_that_a_program_has_open_for_writing_is_not_removed_on_windows" {
    if (builtin.os.tag != .windows) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "the owner's");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("made.md", "the run's");
    try f.put("shut.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    {
        // (as above: it lets others do all to the file)
        var held = try f.tmp.dir.openFile(t.io, "src/made.md", .{ .mode = .read_write });
        defer held.close(t.io);
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try expectNames(&.{"src/shut.md"}, u.undone);
        try t.expectEqual(1, u.failed.len);
        try t.expectEqualStrings("src/made.md", u.failed[0].path);
        try t.expectEqualStrings("in use or not allowed", u.failed[0].why);
        try held.writePositionalAll(t.io, "its", 0);
        try t.expectEqualStrings("its run's", try f.get("made.md"));
        try held.writePositionalAll(t.io, "the", 0);
    }
    // one that reads it is no hindrance and reads on, nor is a read-only mark
    _ = try printed(a, &.{ "attrib.exe", "+r", try std.fs.path.join(a, &.{ f.src, "made.md" }) });
    var reads = try f.tmp.dir.openFile(t.io, "src/made.md", .{});
    defer reads.close(t.io);
    try expectNames(&.{"src/made.md"}, (try f.store.undo(a, 41, f.root, null)).folders[0].undone);
    try expectNames(&.{"a.md"}, try namesInSrc(&f));
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("the run's", buf[0..try readSome(reads, t.io, &buf)]);
}

test "a_changed_file_in_a_folder_that_takes_no_new_file_is_put_back_all_the_same" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/a.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("d/a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // the owner made the folder read-only since: the file itself can be written
    try setMode(&f, "d", 0o555);
    defer setMode(&f, "d", 0o755) catch {};
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/d/a.md"}, u.undone);
    try t.expectEqual(0, u.failed.len);
    try t.expectEqualStrings("1", try f.get("d/a.md"));
    // the folder is as the owner made it, and has no other file
    try t.expectEqual(0o555, try modeOf(&f, "d"));
    var dir = try f.tmp.dir.openDir(t.io, "src/d", .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    while (try it.next(t.io)) |e| try t.expectEqualStrings("a.md", e.name);
    // a file that is to be removed there, or made, is still refused: the
    // folder was not so when the snapshot was taken
    _ = try runSnap(&f, .before, 42, 0);
    try setMode(&f, "d", 0o755);
    try f.put("d/made.md", "the run's");
    try f.tmp.dir.deleteFile(t.io, "src/d/a.md");
    _ = try runSnap(&f, .after, 42, 0);
    try setMode(&f, "d", 0o500);
    const v = (try f.store.undo(a, 42, f.root, null)).folders[0];
    try t.expectEqual(0, v.undone.len);
    try t.expectEqual(2, v.failed.len);
    for (v.failed) |x| try t.expectEqualStrings("in use or not allowed", x.why);
    try t.expectEqual(0o500, try modeOf(&f, "d"));
    // nor is a changed one put back where the folder isn't harness's to open
    try setMode(&f, "d", 0o755);
    try f.put("d/a.md", "2");
    try setMode(&f, "d", 0o555);
    f.store.set_dir_bits = NoDirBits.set;
    NoDirBits.calls = 0;
    NoDirBits.fails_at = 1;
    const no = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(0, no.undone.len);
    try t.expectEqualStrings("in use or not allowed", no.failed[0].why);
    try t.expectEqualStrings("2", try f.get("d/a.md"));
}

test "a_folder_made_again_that_gets_no_bits_and_can_t_go_is_named" {
    if (!posix) return;
    const Stuck = struct {
        var vt: Io.VTable = undefined;

        fn deleteDir(_: ?*anyopaque, _: Io.Dir, _: []const u8) Io.Dir.DeleteDirError!void {
            return error.AccessDenied;
        }
        fn noBits(_: Io, _: Io.Dir, _: Bits) anyerror!void {
            return error.InputOutput;
        }
    };
    for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("d/a.md", "1");
        try setMode(&f, "d", 0o777);
        const before = try runSnap(&f, .before, 41, 0);
        try f.tmp.dir.deleteTree(t.io, "src/d");
        _ = try runSnap(&f, .after, 41, 0);
        Stuck.vt = t.io.vtable.*;
        Stuck.vt.dirDeleteDir = Stuck.deleteDir;
        f.store.io = .{ .userdata = t.io.userdata, .vtable = &Stuck.vt };
        f.store.set_dir_bits = Stuck.noBits;
        const failed = if (restore) (try f.store.restore(a, f.source(), before.id, .{})).failed else (try f.store.undo(a, 41, f.root, null)).folders[0].failed;
        try t.expectEqual(2, failed.len);
        try t.expectEqualStrings("the disk answers with an error", failed[0].why);
        try t.expectEqualStrings(if (restore) "d/" else "src/d/", failed[1].path);
        try t.expectEqualStrings("its permission bits could not be set back", failed[1].why);
    }
}

test "a_file_that_has_another_name_outside_leaves_that_one_as_it_is" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/a.md", "as it was before the run");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("d/a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    try f.tmp.dir.createDirPath(t.io, "outside");
    if (builtin.os.tag == .windows) {
        // (Zig's Io makes none there)
        const r = try std.process.run(a, t.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/H", try std.fs.path.join(a, &.{ f.root, "outside", "also" }), try std.fs.path.join(a, &.{ f.root, "src", "d", "a.md" }) } });
        try t.expect(r.term == .exited and r.term.exited == 0);
    } else try Io.Dir.hardLink(f.tmp.dir, "src/d/a.md", f.tmp.dir, "outside/also", t.io, .{});
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/d/a.md"}, u.undone);
    try t.expectEqualStrings("as it was before the run", try f.get("d/a.md"));
    try t.expectEqualStrings("the run's", try f.tmp.dir.readFileAlloc(t.io, "outside/also", a, .unlimited));
    try expectNames(&.{"d/a.md"}, (try f.store.restore(a, f.source(), u.snapshot, .{})).written);
    try t.expectEqual(1, (try f.store.restore(a, f.source(), before.id, .{})).written.len);
    try t.expectEqualStrings("the run's", try f.tmp.dir.readFileAlloc(t.io, "outside/also", a, .unlimited));
}

/// A folder whose bits can't be set at the `fails_at`th try (from 1).
const NoDirBits = struct {
    var fails_at: usize = 0;
    var calls: usize = 0;

    fn set(io: Io, dir: Io.Dir, mode: Bits) anyerror!void {
        calls += 1;
        if (calls == fails_at) return error.AccessDenied;
        try dir.setPermissions(io, .fromMode(mode));
    }
};

test "a_folder_that_keeps_other_bits_than_it_had_is_named" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/a.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("d/a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // the sticky bit is the folder's own: it stays, though it is not one a
    // snapshot keeps
    try setMode(&f, "d", 0o1555);
    defer setMode(&f, "d", 0o755) catch {};
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/d/a.md"}, u.undone);
    try t.expectEqual(0, u.failed.len);
    try t.expectEqual(0o1555, (try f.tmp.dir.statFile(t.io, "src/d", .{})).permissions.toMode() & 0o7777);
    // it was opened up for the write, and can't be closed again
    try f.put("d/a.md", "2");
    f.store.set_dir_bits = NoDirBits.set;
    NoDirBits.calls = 0;
    NoDirBits.fails_at = 2;
    const v = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/d/a.md"}, v.undone);
    try t.expectEqual(1, v.failed.len);
    try t.expectEqualStrings("src/d/", v.failed[0].path);
    try t.expectEqualStrings("its permission bits could not be set back", v.failed[0].why);
    try t.expectEqual(0o755, try modeOf(&f, "d"));
    // one that is made again and can't be given its bits is not left there
    f.store.set_dir_bits = setDirBits;
    try f.put("ro/one.md", "1");
    try setMode(&f, "ro", 0o555);
    const before = try f.take("");
    try setMode(&f, "ro", 0o755);
    try f.tmp.dir.deleteTree(t.io, "src/ro");
    f.store.set_dir_bits = NoDirBits.set;
    NoDirBits.calls = 0;
    NoDirBits.fails_at = 1;
    const no = try f.store.restore(a, f.source(), before.id, .{});
    try t.expectEqual(0, no.written.len);
    try t.expectEqualStrings("ro/one.md", no.failed[0].path);
    try t.expect(f.gone("src/ro"));
}

test "a_folder_that_is_made_again_keeps_what_it_has_from_the_one_over_it" {
    // (on Linux a folder made in one with the setgid bit has it too, so what
    // is made there is the group's)
    if (builtin.os.tag != .linux) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("d/a.md", "1");
    try setMode(&f, "d", 0o500);
    try f.tmp.dir.setFilePermissions(t.io, "src", .fromMode(0o2755), .{});
    const before = try f.take("");
    try setMode(&f, "d", 0o700);
    try f.tmp.dir.deleteTree(t.io, "src/d");
    try expectNames(&.{"d/a.md"}, (try f.store.restore(a, f.source(), before.id, .{})).written);
    try t.expectEqual(0o2500, (try f.tmp.dir.statFile(t.io, "src/d", .{})).permissions.toMode() & 0o7777);
    try setMode(&f, "d", 0o700);
}

test "a_read_only_folder_that_was_made_again_takes_the_rest_at_the_next_try" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("ro/one.md", "1");
    try f.put("ro/two.md", "22");
    try setMode(&f, "ro", 0o555);
    const before = try f.take("");
    try setMode(&f, "ro", 0o755);
    try f.tmp.dir.deleteTree(t.io, "src/ro");
    defer setMode(&f, "ro", 0o755) catch {};
    // the disk takes one of the two
    f.store.write_out = SmallDisk.write;
    SmallDisk.room = 1;
    const first = try f.store.restore(a, f.source(), before.id, .{});
    try expectNames(&.{"ro/one.md"}, first.written);
    try t.expectEqual(1, first.failed.len);
    try t.expectEqualStrings("the disk is full", first.failed[0].why);
    try t.expectEqual(0o555, try modeOf(&f, "ro"));
    // with room again the same restore puts the other back, and the folder
    // is read-only as it was
    f.store.write_out = writeOut;
    const again = try f.store.restore(a, f.source(), before.id, .{});
    try expectNames(&.{"ro/two.md"}, again.written);
    try t.expectEqual(0, again.failed.len);
    try t.expectEqualStrings("22", try f.get("ro/two.md"));
    try t.expectEqual(0o555, try modeOf(&f, "ro"));
}

test "a_snapshot_of_before_modes_were_kept_puts_the_executable_bit_back_as_it_did" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("run.sh", "#!/bin/sh\n");
    try f.put("d/plain.md", "plain");
    try setMode(&f, "run.sh", 0o700);
    const before = try runSnap(&f, .before, 41, 0);
    // as harness 0.5.1 wrote it: no mode behind the path, no line for a folder
    const key = folderKey("src");
    const at = try std.fmt.allocPrint(a, "store/folders/{s}/{d}", .{ &key, before.id });
    var old: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, try f.snapText("src", before.id), '\n');
    try old.appendSlice(a, lines.next().?);
    try old.append(a, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "-\t")) continue;
        try t.expectEqual(5, std.mem.count(u8, line, "\t"));
        try old.appendSlice(a, line[0..std.mem.lastIndexOfScalar(u8, line, '\t').?]);
        try old.append(a, '\n');
    }
    try t.expect(std.mem.indexOf(u8, old.items, "\tx\t") != null);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = at, .data = old.items });
    try f.tmp.dir.deleteFile(t.io, "src/run.sh");
    try f.tmp.dir.deleteTree(t.io, "src/d");
    _ = try runSnap(&f, .after, 41, 0);
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{ "src/d/plain.md", "src/run.sh" }, u.undone);
    try t.expect(try isExec(&f, "run.sh"));
    try t.expect(!try isExec(&f, "d/plain.md"));
    // and it is as before the run by that snapshot's lights
    try t.expectEqual(2, (try f.store.undo(a, 41, f.root, null)).already);
}

/// Where the store keeps the text `data`.
fn keptAt(f: *Fx, data: []const u8) ![]const u8 {
    var sum: [32]u8 = undefined;
    Sha256.hash(data, &sum, .{});
    return f.store.objectPath(f.arena.allocator(), std.fmt.bytesToHex(sum, .lower));
}

/// The name of the folder a drive is mounted at, in `testPlace`; "" for none.
threadlocal var test_drive: []const u8 = "";

fn testPlace(io: Io, p: []const u8, up: usize) ?Place {
    _ = Io.Dir.cwd().statFile(io, p, .{}) catch return .missing;
    var over = p;
    for (0..up) |_| {
        if (std.mem.eql(u8, std.fs.path.basename(over), test_drive)) return .mounted;
        over = std.fs.path.dirname(over) orelse break;
    }
    return .plain;
}

test "a_drive_is_told_from_a_folder" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try t.expectEqual(1, depth("/"));
    try t.expectEqual(1, depth("photos"));
    try t.expectEqual(3, depth("photos/disk/2026"));
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
    try f.put("deep/one.md", "1");
    const src = try std.fs.path.join(a, &.{ f.root, "src" });
    try t.expectEqual(Place.plain, placeOf(t.io, src, 1).?);
    try t.expectEqual(Place.plain, placeOf(t.io, try std.fs.path.join(a, &.{ src, "deep" }), 2).?);
    try t.expectEqual(Place.missing, placeOf(t.io, try std.fs.path.join(a, &.{ src, "none" }), 1).?);
    // the system's own: a volume of its own, and a folder in it
    try t.expectEqual(Place.mounted, placeOf(t.io, "/dev", 1).?);
    try t.expectEqual(Place.mounted, placeOf(t.io, "/dev/fd", 2).?);
}

test "undo_leaves_the_files_of_a_drive_mounted_during_the_run" {
    for ([_]bool{ true, false }) |there| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        f.store.place_of = testPlace;
        defer test_drive = "";
        // the folder a drive is mounted at: gone without it, or empty
        try f.tmp.dir.deleteTree(t.io, "src");
        if (there) try f.tmp.dir.createDirPath(t.io, "src");
        const before = try runSnap(&f, .before, 41, 0);
        try f.put("photos/one.jpg", "the owner's");
        test_drive = "src";
        _ = try runSnap(&f, .after, 41, 0);
        const u = try f.store.undo(a, 41, f.root, null);
        try t.expectEqualStrings("it was not mounted before the run", u.folders[0].refused orelse "");
        try t.expectError(error.NotMountedThen, f.store.restore(a, f.source(), before.id, .{}));
        try t.expectEqualStrings("the owner's", try f.get("photos/one.jpg"));
    }
}

test "undo_leaves_the_files_of_a_drive_mounted_inside_the_folder" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.place_of = testPlace;
    defer test_drive = "";
    try f.put("a.md", "1");
    try f.tmp.dir.createDirPath(t.io, "src/usb");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    try f.put("made/b.md", "by the run");
    try f.put("usb/photos/one.jpg", "the owner's");
    test_drive = "usb";
    const after = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(1, u.folders[0].failed.len);
    try t.expectEqualStrings("on a drive the snapshot has no files of", u.folders[0].failed[0].why);
    // the run's own work is undone all the same
    try t.expectEqualStrings("1", try f.get("a.md"));
    try t.expect(f.gone("src/made/b.md"));
    const r = try f.store.restore(a, f.source(), before.id, .{});
    try t.expectEqual(1, r.failed.len);
    try t.expectEqualStrings("the owner's", try f.get("usb/photos/one.jpg"));
    // where the snapshot knows the drive, a file made on it since goes
    try f.put("usb/two.jpg", "made since");
    const back = try f.store.restore(a, f.source(), after.id, .{});
    try t.expectEqual(0, back.failed.len);
    try t.expect(f.gone("src/usb/two.jpg"));
    try t.expectEqualStrings("the owner's", try f.get("usb/photos/one.jpg"));
}

test "undo_writes_nothing_where_a_drive_was_that_is_gone" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.place_of = testPlace;
    defer test_drive = "";
    try f.put("one.jpg", "the owner's");
    test_drive = "src";
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/one.jpg");
    test_drive = "";
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqualStrings("it is not mounted now", u.folders[0].refused orelse "");
    try t.expect(f.gone("src/one.jpg"));
}

/// A snapshot of `src`, or of the folder `name` of `f.root`, around run `rid`.
fn runSnapOf(f: *Fx, name: []const u8, when: When, rid: u64) !Taken {
    const a = f.arena.allocator();
    const src: Source = .{ .name = name, .path = try std.fs.path.join(a, &.{ f.root, try native(a, name) }), .base = name };
    return f.store.take(a, src, .{ .when = when, .by = .{ .rid = rid, .run = "chat", .agent = "main", .conversation = "main" } });
}

test "an_undo_and_a_restore_make_the_folder_itself_again_when_it_is_gone" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // files right in it, none in a folder of its own; and one below
    // another folder that goes with it
    for ([_][]const u8{ "src", "work/shop" }, [_][]const u8{ "src", "work" }, [_]u64{ 41, 42 }) |name, top, rid| {
        const at = try std.fs.path.join(a, &.{ f.root, try native(a, name) });
        try Io.Dir.cwd().createDirPath(t.io, at);
        const one = try std.fs.path.join(a, &.{ at, "a.md" });
        const two = try std.fs.path.join(a, &.{ at, "b.md" });
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = one, .data = "x\r\n\x00y" });
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = two, .data = "" });
        const before = try runSnapOf(&f, name, .before, rid);
        try f.tmp.dir.deleteTree(t.io, top);
        const after = try runSnapOf(&f, name, .after, rid);
        const u = try f.store.undo(a, rid, f.root, null);
        try t.expectEqual(null, u.folders[0].refused);
        try t.expectEqual(0, u.folders[0].failed.len);
        try t.expectEqual(2, u.folders[0].undone.len);
        try t.expectEqualStrings("x\r\n\x00y", try Io.Dir.cwd().readFileAlloc(t.io, one, a, .unlimited));
        try t.expectEqualStrings("", try Io.Dir.cwd().readFileAlloc(t.io, two, a, .unlimited));
        // gone again: a restore does the same, and tells what it wrote
        try f.tmp.dir.deleteTree(t.io, top);
        const src: Source = .{ .name = name, .path = at, .base = name };
        const r = try f.store.restore(a, src, before.id, .{});
        try t.expectEqual(null, r.refused);
        try expectNames(&.{ "a.md", "b.md" }, r.written);
        try t.expectEqual(0, r.failed.len);
        try t.expectEqualStrings("x\r\n\x00y", try Io.Dir.cwd().readFileAlloc(t.io, one, a, .unlimited));
        // to a snapshot without a file it makes nothing
        try f.tmp.dir.deleteTree(t.io, top);
        _ = try f.store.restore(a, src, after.id, .{});
        try t.expect(f.gone(top));
    }
}

test "a_folder_that_is_gone_and_can_t_be_made_is_told_in_words" {
    if (!posix) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.tmp.dir.createDirPath(t.io, "work/shop");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "work/shop/a.md", .data = "1" });
    const before = try runSnapOf(&f, "work/shop", .before, 41);
    try f.tmp.dir.deleteTree(t.io, "work/shop");
    _ = try runSnapOf(&f, "work/shop", .after, 41);
    const src: Source = .{ .name = "work/shop", .path = try std.fs.path.join(a, &.{ f.root, "work/shop" }), .base = "work/shop" };
    {
        var shut = try f.tmp.dir.openDir(t.io, "work", .{ .iterate = true });
        defer shut.close(t.io);
        try shut.setPermissions(t.io, .fromMode(0o555));
        defer shut.setPermissions(t.io, .fromMode(0o755)) catch {};
        const words = "the folder is gone and can't be made: not allowed";
        const u = try f.store.undo(a, 41, f.root, null);
        try t.expectEqualStrings(words, u.folders[0].refused orelse "");
        try t.expectEqual(0, u.folders[0].failed.len);
        try t.expectEqual(0, u.folders[0].snapshot);
        try expectHas(try f.logText(), "\"refused\":1,\"why\":\"work/shop: " ++ words ++ "\"");
        const r = try f.store.restore(a, src, before.id, .{});
        try t.expectEqualStrings(words, r.refused orelse "");
        try t.expectEqual(0, r.failed.len);
    }
    // a file, or a link to another folder, where the folder over it was:
    // nothing is written through it
    try f.tmp.dir.deleteTree(t.io, "work");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "work", .data = "a file" });
    try t.expectEqualStrings("the folder is gone and can't be made: a file is where a folder should be", (try f.store.undo(a, 41, f.root, null)).folders[0].refused orelse "");
    try f.tmp.dir.deleteFile(t.io, "work");
    try f.tmp.dir.createDirPath(t.io, "elsewhere");
    try f.tmp.dir.symLink(t.io, "elsewhere", "work", .{ .is_directory = true });
    const link = "the folder is gone and can't be made: a symbolic link on the way";
    try t.expectEqualStrings(link, (try f.store.undo(a, 41, f.root, null)).folders[0].refused orelse "");
    try t.expectEqualStrings(link, (try f.store.restore(a, src, before.id, .{})).refused orelse "");
    try t.expect(f.gone("elsewhere/shop"));
}

test "a_restore_makes_no_folder_where_a_drive_was_that_is_gone" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.place_of = testPlace;
    defer test_drive = "";
    try f.put("one.jpg", "the owner's");
    test_drive = "src";
    const one = try f.take("");
    test_drive = "";
    try f.tmp.dir.deleteTree(t.io, "src");
    try t.expectEqualStrings("it is not mounted now", (try f.store.restore(a, f.source(), one.id, .{})).refused orelse "");
    try t.expect(f.gone("src"));
}

test "undo_takes_away_what_a_run_made_in_a_folder_it_made" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.tmp.dir.deleteTree(t.io, "src");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("made.md", "by the run");
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(null, u.folders[0].refused);
    try t.expect(f.gone("src/made.md"));
}

test "undo_leaves_a_file_renamed_in_its_capitals_and_edited_since" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("Foo.txt", "1");
    try f.put("Bar.txt", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.rename("src/Foo.txt", f.tmp.dir, "src/foo.txt", t.io);
    try f.tmp.dir.rename("src/Bar.txt", f.tmp.dir, "src/bar.txt", t.io);
    _ = try runSnap(&f, .after, 41, 0);
    // one edited since; the other put back by hand
    try f.put("foo.txt", "the owner's own");
    try f.tmp.dir.rename("src/bar.txt", f.tmp.dir, "src/Bar.txt", t.io);
    _ = try f.store.undo(a, 41, f.root, null);
    try t.expectEqualStrings("the owner's own", try f.get("foo.txt"));
    try t.expectEqualStrings("1", try f.get("Bar.txt"));
}

test "undo_of_a_file_that_became_a_folder_leaves_what_was_put_there_since" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("notes", "a file");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/notes");
    try f.put("notes/today.md", "made");
    _ = try runSnap(&f, .after, 41, 0);
    try f.put("notes/mine.md", "the owner's");
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqualStrings("the owner's", try f.get("notes/mine.md"));
    try t.expectEqual(1, u.folders[0].failed.len);
    try t.expectEqualStrings("a folder is in the way", u.folders[0].failed[0].why);
}

test "undo_can_be_restored" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    try f.put("n.md", "new");
    _ = try runSnap(&f, .after, 41, 0);
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqualStrings("1", try f.get("a.md"));
    try t.expect(f.gone("src/n.md"));
    _ = try f.store.restore(a, f.source(), u.folders[0].snapshot, .{});
    try t.expectEqualStrings("2", try f.get("a.md"));
    try t.expectEqualStrings("new", try f.get("n.md"));
}

test "an_undo_leaves_what_its_own_snapshot_leaves_out" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][]const u8{ "a.md", "app.db", "cache/old", "cache/gone" }) |p| try f.put(p, "1");
    _ = try runSnap(&f, .before, 41, 0);
    for ([_][]const u8{ "a.md", "app.db", "app.db-wal", "cache/old", "cache/new" }) |p| try f.put(p, "the run's");
    try f.tmp.dir.deleteFile(t.io, "src/cache/gone");
    _ = try runSnap(&f, .after, 41, 0);
    const fs = try folders.parse(a, "[src]\nskip = cache, *-wal\n");
    const u = try f.store.undo(a, 41, f.root, &fs);
    const uf = u.folders[0];
    for ([_][]const u8{ "app.db", "app.db-wal", "cache/old", "cache/new" }) |p| try t.expectEqualStrings("the run's", try f.get(p));
    try expectNames(&.{ "src/a.md", "src/cache/gone" }, uf.undone);
    try expectKept(&f,
        \\src/app.db: its app.db-wal is left out by skip now (1)
        \\src/cache/: left out by skip now (2)
        \\
    , uf.kept);
    try t.expect(uf.snapshot > 0);
    try expectHas(try f.logText(), "\"event\":\"undo\",\"run\":41,\"folders\":\"src\",\"undone\":2,\"kept\":3,\"prev\":");
    // nothing but those: no snapshot to take it back with
    const again = (try f.store.undo(a, 41, f.root, &fs)).folders[0];
    try t.expectEqual(0, again.undone.len);
    try t.expectEqual(2, again.kept.len);
    try t.expectEqual(0, again.snapshot);
    // kept again, they are undone
    const all = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{ "src/app.db", "src/app.db-wal", "src/cache/new", "src/cache/old" }, all.undone);
    try t.expectEqualStrings("1", try f.get("app.db"));
    try t.expect(f.gone("src/app.db-wal"));
}

test "a_run_whose_snapshots_were_pruned_is_too_old" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // (by its count a folder keeps the "before" of an "after" that stays;
    // over the size, the oldest go)
    const fs = try folders.parse(a, "[src]\nsnapshots = 1\n");
    try t.expectEqual(0, (try f.store.prune(a, &fs)).snapshots);
    f.store.total_mb = 0;
    try t.expectEqual(1, (try f.store.prune(a, &fs)).snapshots);
    const u = try f.store.undo(a, 41, f.root, &fs);
    try t.expect(u.found);
    try expectNames(&.{"src"}, u.pruned);
    try t.expectEqual(0, u.folders.len);
    try t.expectEqualStrings("2", try f.get("a.md"));
    // a run never snapshotted
    try t.expect(!(try f.store.undo(a, 77, f.root, &fs)).found);
}

test "a_link_the_run_put_in_a_file_s_place_is_not_changed_since" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "a");
    try f.put("e", "e");
    try f.put("d/o.txt", "o");
    try f.put("d/p.txt", "p");
    try f.put("g", "g");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "b");
    for ([_][]const u8{ "src/e", "src/g" }) |p| {
        try f.tmp.dir.deleteFile(t.io, p);
        try f.tmp.dir.symLink(t.io, "a.md", p, .{});
    }
    try f.tmp.dir.deleteTree(t.io, "src/d");
    try f.tmp.dir.createDirPath(t.io, "elsewhere");
    try f.tmp.dir.symLink(t.io, "../elsewhere", "src/d", .{ .is_directory = true });
    _ = try runSnap(&f, .after, 41, 0);
    // the owner's own since then
    try f.tmp.dir.deleteFile(t.io, "src/g");
    try f.put("g", "mine");
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try expectNames(&.{"src/g"}, u.left);
    try t.expectEqual(1, u.before);
    try t.expectEqual(2, u.links.len);
    try t.expectEqualStrings("src/d", u.links[0].path);
    try t.expect(!u.links[0].file);
    try t.expectEqualStrings("src/e", u.links[1].path);
    try t.expect(u.links[1].file);
    try expectHas(try f.logText(), "\"left\":1,\"links\":2,\"why\":\"src: 2 are links now\"");
    // taken away, the undo puts the file back
    try f.tmp.dir.deleteFile(t.io, "src/e");
    const more = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/e"}, more.undone);
    try t.expectEqual(1, more.links.len);
}

test "a_database_that_stays_for_its_side_file_s_link_is_named_too" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("old.db", "the old rows");
    try f.put("app.db", "the rows");
    try f.put("app.db-wal", "more rows");
    _ = try runSnap(&f, .before, 41, 0);
    try Io.Dir.rename(f.tmp.dir, "src/app.db", f.tmp.dir, "src/old.db", t.io);
    try f.tmp.dir.deleteFile(t.io, "src/app.db-wal");
    try f.tmp.dir.symLink(t.io, "old.db", "src/app.db-wal", .{});
    _ = try runSnap(&f, .after, 41, 0);
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/old.db"}, u.undone);
    try t.expectEqualStrings("src/app.db-wal", u.links[0].path);
    // its rows are nowhere in the folder now
    try t.expectEqual(1, u.kept.len);
    try t.expectEqualStrings("src/app.db", u.kept[0].path);
    try t.expectEqualStrings("its app.db-wal is a link now", u.kept[0].why);
}

test "a_run_whose_after_was_refused_says_why_it_can_t_be_undone" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.max_files = 1;
    try f.put("a.md", "one");
    _ = try runSnap(&f, .before, 61, 0);
    try f.put("b.md", "two");
    _ = try runSnap(&f, .after, 61, 0);
    // the store names its "before", and the log says why
    const res = try f.store.undo(a, 61, f.root, null);
    try t.expectEqual(0, res.folders.len + res.pruned.len);
    try t.expectEqual(1, res.cut.len);
    try t.expectEqualStrings("src", res.cut[0].name);
    try t.expectEqual(1, res.cut[0].before);
    try expectHas(try f.logText(), "\"event\":\"snapshot skipped\",\"folder\":\"src\",\"why\":\"over 1 files\",\"when\":\"after\",\"rid\":61");
}

/// Something else at work in the folder: `src/a.md` becomes another file,
/// its owner's alone, once a take has looked at it and before it is read.
const Replaced = struct {
    var dir: ?Io.Dir = null;

    fn hook(rel: []const u8) void {
        if (!std.mem.eql(u8, rel, "a.md")) return;
        const d = dir orelse return;
        dir = null;
        d.writeFile(t.io, .{ .sub_path = "src/other", .data = "a key", .flags = .{ .permissions = .fromMode(0o600) } }) catch return;
        Io.Dir.rename(d, "src/other", d, "src/a.md", t.io) catch return;
    }
};

test "a_file_that_becomes_another_while_a_snapshot_is_taken_is_kept_with_its_own_bits" {
    if (!posix) return;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "for all");
    try setMode(&f, "a.md", 0o644);
    f.store.take_hook = Replaced.hook;
    Replaced.dir = f.tmp.dir;
    const taken = try f.take("");
    f.store.take_hook = null;
    try t.expect(Replaced.dir == null);
    try f.tmp.dir.deleteFile(t.io, "src/a.md");
    try expectNames(&.{"a.md"}, (try f.store.restore(a, f.source(), taken.id, .{})).written);
    try t.expectEqualStrings("a key", try f.get("a.md"));
    try t.expectEqual(0o600, try modeOf(&f, "a.md"));
}

/// Something else at work in the folder: it writes `src/` `name` once the
/// snapshot that is taken first has it (`place`, asked at its end), or at
/// the first bytes that go back (`write`).
const Meddled = struct {
    var dir: ?Io.Dir = null;
    var name: []const u8 = "";
    var read = false;

    fn meddle() void {
        const d = dir orelse return;
        dir = null;
        d.writeFile(t.io, .{ .sub_path = name, .data = "mine now" }) catch {};
    }
    fn hook(rel: []const u8) void {
        if (std.mem.endsWith(u8, name, rel)) read = true;
    }
    fn place(io: Io, p: []const u8, up: usize) ?Place {
        if (read) meddle();
        return placeOf(io, p, up);
    }
    fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
        meddle();
        try writeOut(io, out, bytes, at);
    }
};

test "a_file_that_is_changed_after_the_snapshot_taken_first_is_left_as_it_is" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    try f.put("b.md", "2");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    try f.put("b.md", "the run's");
    try f.put("made.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // one that is to be put back, while another is
    f.store.write_out = Meddled.write;
    Meddled.dir = f.tmp.dir;
    Meddled.name = "src/b.md";
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{ "src/a.md", "src/made.md" }, u.undone);
    try t.expectEqual(1, u.failed.len);
    try t.expectEqualStrings("src/b.md", u.failed[0].path);
    try t.expectEqualStrings("changed while it was being put back; left as it is", u.failed[0].why);
    try t.expectEqualStrings("mine now", try f.get("b.md"));
    f.store.write_out = writeOut;
    // one that is to be removed
    try f.put("made.md", "the run's");
    f.store.take_hook = Meddled.hook;
    f.store.place_of = Meddled.place;
    Meddled.read = false;
    Meddled.dir = f.tmp.dir;
    Meddled.name = "src/made.md";
    const r = try f.store.restore(a, f.source(), before.id, .{});
    try t.expect(Meddled.dir == null);
    try expectNames(&.{"b.md"}, r.written);
    try t.expectEqual(0, r.deleted.len);
    try t.expectEqual(1, r.failed.len);
    try t.expectEqualStrings("changed meanwhile; left as it is", r.failed[0].why);
    try t.expect(r.failed[0].remove);
    try t.expectEqualStrings("mine now", try f.get("made.md"));
}

/// Something else that acts once a file of `src/` was read to its end after
/// snapshot `after` was there: between the look at its content and what is
/// done by it. (An Io, so the store has no hook for it.)
const ReadOut = struct {
    var base: Io = undefined;
    var vt: Io.VTable = undefined;
    var dir: ?Io.Dir = null;
    var inode: Io.File.INode = 0;
    var after: [64]u8 = undefined;
    var after_len: usize = 0;
    var act: *const fn (Io.Dir) anyerror!void = undefined;
    /// The disk can't rename a file only where nothing is.
    var no_preserve = false;

    fn arm(f: *Fx, read: []const u8, id: u64, what: *const fn (Io.Dir) anyerror!void) !void {
        base = t.io;
        vt = base.vtable.*;
        vt.operate = operate;
        vt.dirRenamePreserve = renamePreserve;
        f.store.io = .{ .userdata = base.userdata, .vtable = &vt };
        dir = f.tmp.dir;
        inode = (try f.tmp.dir.statFile(t.io, read, .{})).inode;
        after_len = (try std.fmt.bufPrint(&after, "store/folders/{s}/{d}", .{ &folderKey("src"), id })).len;
        act = what;
    }
    fn operate(u: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const r = try base.vtable.operate(u, op);
        const d = dir orelse return r;
        if (op != .file_read_streaming) return r;
        const at_end = if (r.file_read_streaming) |n| n == 0 else |e| e == error.EndOfStream;
        const st = base.vtable.fileStat(u, op.file_read_streaming.file) catch return r;
        if (!at_end or st.inode != inode) return r;
        _ = d.statFile(base, after[0..after_len], .{}) catch return r;
        dir = null;
        act(d) catch |e| std.debug.print("\nwhat was to happen meanwhile failed: {t}\n", .{e});
        return r;
    }
    fn renamePreserve(u: ?*anyopaque, a: Io.Dir, from: []const u8, b: Io.Dir, to: []const u8) Io.Dir.RenamePreserveError!void {
        return if (no_preserve) error.OperationUnsupported else base.vtable.dirRenamePreserve(u, a, from, b, to);
    }

    /// As an editor saves: beside its place, and then moved into it.
    fn save(d: Io.Dir) anyerror!void {
        try d.writeFile(t.io, .{ .sub_path = "src/saving", .data = "mine now" });
        try d.rename("src/saving", d, "src/made.md", t.io);
    }
    /// Other words, as many, and the time it had: the system's own time of
    /// the change alone tells. (On Linux that goes in steps of some ms.)
    fn quiet(d: Io.Dir) anyerror!void {
        const st = try d.statFile(t.io, "src/made.md", .{});
        try t.io.sleep(.fromMilliseconds(20), .awake);
        try d.writeFile(t.io, .{ .sub_path = "src/made.md", .data = "mine now" });
        try setModified(d, "src/made.md", st.mtime);
    }
};

test "what_is_saved_over_a_file_while_an_undo_removes_it_stays" {
    try savedOver(false);
}

test "what_is_saved_over_a_file_while_a_restore_removes_it_stays" {
    try savedOver(true);
}

fn savedOver(restore: bool) !void {
    for ([_]*const fn (Io.Dir) anyerror!void{ ReadOut.save, ReadOut.quiet }) |act| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("a.md", "1");
        const before = try runSnap(&f, .before, 41, 0);
        try f.put("made.md", "the runs");
        const last = try runSnap(&f, .after, 41, 0);
        try ReadOut.arm(&f, "src/made.md", last.id + 1, act);
        const failed = if (restore) got: {
            const r = try f.store.restore(a, f.source(), before.id, .{});
            try t.expectEqual(0, r.deleted.len);
            break :got r.failed;
        } else got: {
            const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
            try t.expectEqual(0, u.undone.len);
            break :got u.failed;
        };
        try t.expect(ReadOut.dir == null);
        try t.expectEqualStrings("mine now", try f.get("made.md"));
        try t.expectEqual(1, failed.len);
        try t.expect(failed[0].remove);
        try t.expectEqualStrings("changed meanwhile; left as it is", failed[0].why);
    }
}

test "a_database_stays_whole_when_one_of_its_files_changes_while_it_goes_back" {
    const Program = struct {
        fn writesDb(d: Io.Dir) anyerror!void {
            try d.writeFile(t.io, .{ .sub_path = "src/app.db", .data = "mine now" });
        }
        fn writesWal(d: Io.Dir) anyerror!void {
            try d.writeFile(t.io, .{ .sub_path = "src/app.db-wal", .data = "mine now" });
        }
    };
    // the run made the -wal: it is about to go as the database gets new words
    for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("app.db", "1");
        const before = try runSnap(&f, .before, 41, 0);
        try f.put("app.db", "the run's");
        try f.put("app.db-wal", "the run's too");
        const last = try runSnap(&f, .after, 41, 0);
        try ReadOut.arm(&f, "src/app.db-wal", last.id + 1, Program.writesDb);
        const failed = if (restore) (try f.store.restore(a, f.source(), before.id, .{})).failed else (try f.store.undo(a, 41, f.root, null)).folders[0].failed;
        try t.expect(ReadOut.dir == null);
        try t.expectEqualStrings("mine now", try f.get("app.db"));
        try t.expectEqualStrings("the run's too", try f.get("app.db-wal"));
        try t.expectEqual(2, failed.len);
        try t.expectEqualStrings("another file of its database changed meanwhile; left as it is", failed[0].why);
    }
    // both had been there, and the -wal gets new words as the old database
    // is about to go back; and one that wasn't there
    for ([_]bool{ true, false }) |had_wal| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("app.db", "1");
        if (had_wal) try f.put("app.db-wal", "1");
        _ = try runSnap(&f, .before, 41, 0);
        try f.put("app.db", "the run's");
        if (had_wal) try f.put("app.db-wal", "the run's too");
        const last = try runSnap(&f, .after, 41, 0);
        try ReadOut.arm(&f, "src/app.db", last.id + 1, Program.writesWal);
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expect(ReadOut.dir == null);
        try t.expectEqual(0, u.undone.len);
        try t.expectEqualStrings("the run's", try f.get("app.db"));
        try t.expectEqualStrings("mine now", try f.get("app.db-wal"));
        try t.expectEqualStrings("src/app.db", u.failed[0].path);
        try t.expectEqualStrings("another file of its database changed meanwhile; left as it is", u.failed[0].why);
        // left alone, it goes back whole
        try f.put("app.db-wal", "the run's too");
        if (!had_wal) try f.tmp.dir.deleteFile(t.io, "src/app.db-wal");
        f.store.io = t.io;
        const whole = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expectEqual(@as(usize, if (had_wal) 2 else 1), whole.undone.len);
        try t.expectEqualStrings("1", try f.get("app.db"));
    }
}

test "a_file_made_within_the_last_call_is_not_replaced" {
    const Made = struct {
        var vt: Io.VTable = undefined;

        fn renamePreserve(u: ?*anyopaque, x: Io.Dir, from: []const u8, y: Io.Dir, to: []const u8) Io.Dir.RenamePreserveError!void {
            y.writeFile(t.io, .{ .sub_path = to, .data = "mine now" }) catch {};
            return t.io.vtable.dirRenamePreserve(u, x, from, y, to);
        }
    };
    for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("gone.md", "1");
        const before = try runSnap(&f, .before, 41, 0);
        try f.tmp.dir.deleteFile(t.io, "src/gone.md");
        _ = try runSnap(&f, .after, 41, 0);
        Made.vt = t.io.vtable.*;
        Made.vt.dirRenamePreserve = Made.renamePreserve;
        f.store.io = .{ .userdata = t.io.userdata, .vtable = &Made.vt };
        const failed = if (restore) (try f.store.restore(a, f.source(), before.id, .{})).failed else (try f.store.undo(a, 41, f.root, null)).folders[0].failed;
        try t.expectEqual(1, failed.len);
        try t.expectEqualStrings("changed while it was being put back; left as it is", failed[0].why);
        try t.expectEqualStrings("mine now", try f.get("gone.md"));
        try expectNames(&.{"gone.md"}, try namesInSrc(&f));
    }
}

/// Keeps `name` in `src` from being replaced or deleted, as Finder's
/// "Locked" does, on Windows by a program that has it open for writing.
const Locked = struct {
    path: []const u8,
    held: ?Io.File = null,

    fn on(f: *Fx, name: []const u8) !Locked {
        const a = f.arena.allocator();
        var out: Locked = .{ .path = try std.fs.path.join(a, &.{ f.src, name }) };
        if (builtin.os.tag == .windows) out.held = try Io.Dir.cwd().openFile(t.io, out.path, .{ .mode = .read_write }) else _ = try printed(a, &.{ "/usr/bin/chflags", "uchg", out.path });
        return out;
    }
    fn off(l: Locked, f: *Fx) void {
        if (l.held) |h| h.close(t.io) else _ = printed(f.arena.allocator(), &.{ "/usr/bin/chflags", "nouchg", l.path }) catch "";
    }
};

test "a_database_stays_whole_when_one_of_its_files_is_locked_or_its_copy_gone" {
    // changed both, or made the -wal; which of the two can't go; how
    for ([_]bool{ true, false }) |had_wal| for ([_][]const u8{ "app.db", "app.db-wal" }) |which| for ([_]bool{ false, true }) |copy| for ([_]bool{ false, true }) |restore| {
        // (nobody but root locks a file on Linux)
        if (!copy and builtin.os.tag != .macos and builtin.os.tag != .windows) continue;
        const is_wal = std.mem.eql(u8, which, "app.db-wal");
        if (copy and is_wal and !had_wal) continue;
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("app.db", "1");
        if (had_wal) try f.put("app.db-wal", "1 too");
        const before = try runSnap(&f, .before, 41, 0);
        try f.put("app.db", "the run's");
        try f.put("app.db-wal", "the run's too");
        _ = try runSnap(&f, .after, 41, 0);
        var sum: [32]u8 = undefined;
        Sha256.hash(if (is_wal) "1 too" else "1", &sum, .{});
        const kept = try f.store.objectPath(a, std.fmt.bytesToHex(sum, .lower));
        const lock: ?Locked = if (copy) null else try .on(&f, which);
        if (copy) try Io.Dir.cwd().deleteFile(t.io, kept);
        const undone, const failed, const way = if (restore) x: {
            const r = try f.store.restore(a, f.source(), before.id, .{});
            break :x .{ r.written.len + r.deleted.len, r.failed, r.begun };
        } else x: {
            const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
            break :x .{ u.undone.len, u.failed, u.snapshot > 0 };
        };
        if (lock) |l| l.off(&f);
        try t.expectEqual(0, undone);
        try t.expect(!way);
        try t.expectEqualStrings("the run's", try f.get("app.db"));
        try t.expectEqualStrings("the run's too", try f.get("app.db-wal"));
        // both are named, each with its reason
        try t.expectEqual(2, failed.len);
        for (failed) |x| try t.expectEqualStrings(if (std.mem.endsWith(u8, x.path, which)) (if (copy) "its kept copy is gone" else "in use or not allowed") else "another file of its database can't go back; left as it is", x.why);
        if (copy) continue;
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expectEqual(2, u.undone.len);
        try t.expectEqualStrings("1", try f.get("app.db"));
    };
}

test "a_database_goes_back_though_another_file_of_the_folder_can_t" {
    for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        // (one that comes before the database, one after it)
        try f.put("a.md", "words");
        try f.put("app.db", "1");
        try f.put("app.db-wal", "1 too");
        try f.put("b.md", "more words");
        const before = try runSnap(&f, .before, 41, 0);
        for ([_][]const u8{ "a.md", "app.db", "app.db-wal", "b.md" }) |name| try f.put(name, "the run's");
        _ = try runSnap(&f, .after, 41, 0);
        for ([_][]const u8{ "words", "more words" }) |had| {
            var sum: [32]u8 = undefined;
            Sha256.hash(had, &sum, .{});
            try Io.Dir.cwd().deleteFile(t.io, try f.store.objectPath(a, std.fmt.bytesToHex(sum, .lower)));
        }
        const failed = if (restore)
            (try f.store.restore(a, f.source(), before.id, .{})).failed
        else
            (try f.store.undo(a, 41, f.root, null)).folders[0].failed;
        try t.expectEqual(2, failed.len);
        for (failed) |x| {
            try t.expect(std.mem.endsWith(u8, x.path, ".md"));
            try t.expectEqualStrings("its kept copy is gone", x.why);
        }
        try t.expectEqualStrings("the run's", try f.get("a.md"));
        try t.expectEqualStrings("1", try f.get("app.db"));
        try t.expectEqualStrings("1 too", try f.get("app.db-wal"));
    }
}

test "a_database_in_a_read_only_folder_goes_back_whole_or_stays_whole" {
    if (!posix) return;
    // (a file can be put back there, but none deleted)
    for ([_]bool{ true, false }) |had_wal| for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.put("ro/app.db", "1");
        if (had_wal) try f.put("ro/app.db-wal", "1 too");
        const before = try runSnap(&f, .before, 41, 0);
        try f.put("ro/app.db", "the run's");
        try f.put("ro/app.db-wal", "the run's too");
        _ = try runSnap(&f, .after, 41, 0);
        try setMode(&f, "ro", 0o500);
        defer setMode(&f, "ro", 0o700) catch {};
        const gone, const failed = if (restore) x: {
            const r = try f.store.restore(a, f.source(), before.id, .{});
            break :x .{ r.written.len + r.deleted.len, r.failed };
        } else x: {
            const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
            break :x .{ u.undone.len, u.failed };
        };
        try t.expectEqual(0o500, try modeOf(&f, "ro"));
        try t.expectEqualStrings(if (had_wal) "1" else "the run's", try f.get("ro/app.db"));
        try t.expectEqualStrings(if (had_wal) "1 too" else "the run's too", try f.get("ro/app.db-wal"));
        try t.expectEqual(@as(usize, if (had_wal) 2 else 0), gone);
        try t.expectEqual(@as(usize, if (had_wal) 0 else 2), failed.len);
        for (failed) |x| try t.expectEqualStrings(if (std.mem.endsWith(u8, x.path, "-wal")) "in use or not allowed" else "another file of its database can't go back; left as it is", x.why);
    };
}

test "once_a_file_of_a_database_failed_the_rest_stays_and_the_way_back_has_all" {
    const Full = struct {
        fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
            return if (std.mem.eql(u8, bytes, "1 wal")) error.NoSpaceLeft else writeOut(io, out, bytes, at);
        }
    };
    for ([_]bool{ false, true }) |restore| {
        var f: Fx = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();
        const names = [_][]const u8{ "app.db", "app.db-shm", "app.db-wal" };
        for (names, [_][]const u8{ "1", "1 shm", "1 wal" }) |name, data| try f.put(name, data);
        const before = try runSnap(&f, .before, 41, 0);
        for (names) |name| try f.put(name, name);
        _ = try runSnap(&f, .after, 41, 0);
        f.store.write_out = Full.write;
        const back, const failed, const way = if (restore) x: {
            const r = try f.store.restore(a, f.source(), before.id, .{});
            break :x .{ r.written, r.failed, r.before_id };
        } else x: {
            const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
            break :x .{ u.undone, u.failed, u.snapshot };
        };
        // the database went before the disk was full: it is named, and so
        // are both that stay
        try expectNames(&.{if (restore) "app.db" else "src/app.db"}, back);
        try t.expectEqual(2, failed.len);
        for (failed) |x| try t.expectEqualStrings(if (std.mem.endsWith(u8, x.path, "-wal")) "the disk is full" else "another file of its database can't go back; left as it is", x.why);
        try t.expectEqualStrings("app.db-shm", try f.get("app.db-shm"));
        try t.expectEqualStrings("app.db-wal", try f.get("app.db-wal"));
        f.store.write_out = writeOut;
        _ = try f.store.restore(a, f.source(), way, .{});
        for (names) |name| try t.expectEqualStrings(name, try f.get(name));
    }
}

test "a_file_made_since_is_not_replaced_on_a_disk_that_can_t_tell" {
    const Made = struct {
        var dir: ?Io.Dir = null;
        fn write(io: Io, out: Io.File, bytes: []const u8, at: u64) anyerror!void {
            if (dir) |d| try d.writeFile(t.io, .{ .sub_path = "src/a.md", .data = "mine now" });
            try writeOut(io, out, bytes, at);
        }
    };
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/a.md");
    const last = try runSnap(&f, .after, 41, 0);
    try f.put("other", "");
    try ReadOut.arm(&f, "src/other", last.id + 100, ReadOut.save);
    ReadOut.no_preserve = true;
    defer ReadOut.no_preserve = false;
    Made.dir = f.tmp.dir;
    f.store.write_out = Made.write;
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(0, u.undone.len);
    try t.expectEqualStrings("mine now", try f.get("a.md"));
    try t.expectEqualStrings("changed while it was being put back; left as it is", u.failed[0].why);
    // and where nothing was made it goes back there too
    Made.dir = null;
    try f.tmp.dir.deleteFile(t.io, "src/a.md");
    try expectNames(&.{"src/a.md"}, (try f.store.undo(a, 41, f.root, null)).folders[0].undone);
    try t.expectEqualStrings("1", try f.get("a.md"));
}

test "an_edit_made_while_that_very_file_goes_back_stays" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    // typed at the first bytes of the old content: that is written beside
    f.store.write_out = Meddled.write;
    Meddled.name = "src/a.md";
    Meddled.dir = f.tmp.dir;
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expect(Meddled.dir == null);
    try t.expectEqual(0, u.undone.len);
    try t.expectEqual(0, u.snapshot);
    try t.expectEqualStrings("changed while it was being put back; left as it is", u.failed[0].why);
    try t.expectEqualStrings("mine now", try f.get("a.md"));
    try f.put("a.md", "the run's");
    Meddled.dir = f.tmp.dir;
    const r = try f.store.restore(a, f.source(), before.id, .{});
    try t.expectEqual(0, r.written.len);
    try t.expectEqualStrings("changed while it was being put back; left as it is", r.failed[0].why);
    try t.expectEqualStrings("mine now", try f.get("a.md"));
    try expectNames(&.{"a.md"}, try namesInSrc(&f));
}

test "a_file_that_is_made_while_the_old_one_goes_back_is_left_as_it_is" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("gone.md", "1");
    _ = try runSnap(&f, .before, 41, 0);
    try f.tmp.dir.deleteFile(t.io, "src/gone.md");
    _ = try runSnap(&f, .after, 41, 0);
    // it is made again, by something else, while its old content is written
    f.store.write_out = Meddled.write;
    Meddled.dir = f.tmp.dir;
    Meddled.name = "src/gone.md";
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try t.expectEqual(0, u.undone.len);
    try t.expectEqualStrings("changed while it was being put back; left as it is", u.failed[0].why);
    try t.expectEqualStrings("mine now", try f.get("gone.md"));
    try expectNames(&.{"gone.md"}, try namesInSrc(&f));
}

test "a_kept_copy_that_is_damaged_is_never_put_back" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "as it was before the run");
    _ = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "the run's");
    _ = try runSnap(&f, .after, 41, 0);
    const object = try keptAt(&f, "as it was before the run");
    // other bytes, or fewer
    for ([_][]const u8{ "as it was before the ruX", "as it was" }) |bytes| {
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = object, .data = bytes });
        const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
        try t.expectEqual(0, u.undone.len);
        try t.expectEqualStrings("its kept copy is damaged", u.failed[0].why);
        try t.expectEqual(0, u.snapshot);
        try t.expectEqualStrings("the run's", try f.get("a.md"));
    }
    // a file with that content, when it is next kept, mends one that is
    // too short
    try f.put("b.md", "as it was before the run");
    _ = try f.take("");
    const u = (try f.store.undo(a, 41, f.root, null)).folders[0];
    try expectNames(&.{"src/a.md"}, u.undone);
    try t.expectEqualStrings("as it was before the run", try f.get("a.md"));
}

test "a_snapshot_that_can_t_be_read_is_not_one_that_was_pruned" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "1");
    const before = try runSnap(&f, .before, 41, 0);
    try f.put("a.md", "2");
    _ = try runSnap(&f, .after, 41, 0);
    // its first line is whole, what follows isn't
    const text = try f.snapText("src", before.id);
    const end = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "store/folders/{s}/{d}", .{ &folderKey("src"), before.id }), .data = try std.mem.concat(a, u8, &.{ text[0..end], "torn" }) });
    const u = try f.store.undo(a, 41, f.root, null);
    try t.expectEqual(0, u.pruned.len);
    try t.expectEqualStrings("its snapshots can't be read", u.folders[0].refused.?);
    try t.expectEqualStrings("2", try f.get("a.md"));
}

test "an_undo_or_a_restore_that_ends_in_an_error_has_changed_nothing_and_else_all_is_told" {
    // memory runs out at each step in turn, the first time and from then on
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const dirs = [_][]const u8{ "src", "web" };
    const names = [_][]const u8{ "made.md", "changed.md", "sub/gone.md" };
    const state = struct {
        /// As before the run, or as it left it.
        fn put(fx: *Fx, before: bool) !void {
            const al = fx.arena.allocator();
            for (dirs) |d| for (names, 0..) |name, i| {
                const p = try std.fs.path.join(al, &.{ d, name });
                try fx.tmp.dir.createDirPath(t.io, std.fs.path.dirname(p).?);
                if (i == if (before) @as(usize, 0) else 2) {
                    fx.tmp.dir.deleteFile(t.io, p) catch |e| if (e != error.FileNotFound) return e;
                } else try fx.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = if (before) "before" else "the run's" });
            };
            // (only the run's two snapshots stay)
            for (dirs) |d| {
                const fdir = try fx.store.folderDir(al, d);
                for (try fx.store.ids(al, fdir)) |id| if (id > 2) try t.expect(fx.store.deleteSnapshot(al, fdir, id));
            }
        }
        /// Whether file `i` of `d` is as before the run.
        fn back(fx: *Fx, d: []const u8, i: usize) !bool {
            const al = fx.arena.allocator();
            const text = fx.tmp.dir.readFileAlloc(t.io, try std.fs.path.join(al, &.{ d, names[i] }), al, .unlimited) catch |e| if (e == error.FileNotFound) return i == 0 else return e;
            const before = std.mem.eql(u8, text, "before");
            // (whole, the one or the other)
            try t.expect(before or std.mem.eql(u8, text, "the run's"));
            return before;
        }
        fn has(list: []const []const u8, d: []const u8, name: []const u8, whole: bool) bool {
            for (list) |x| if (std.mem.endsWith(u8, x, name) and (!whole or std.mem.startsWith(u8, x, d))) return true;
            return false;
        }
    };
    try state.put(&f, true);
    for (dirs) |d| _ = try runSnapOf(&f, d, .before, 41);
    try state.put(&f, false);
    for (dirs) |d| _ = try runSnapOf(&f, d, .after, 41);
    for ([_]bool{ true, false }) |undo| {
        var n: usize = 0;
        while (true) : (n += 1) {
            errdefer std.debug.print("{s}, allocation {d}\n", .{ if (undo) "undo" else "restore", n });
            try state.put(&f, false);
            var arena: std.heap.ArenaAllocator = .init(t.allocator);
            defer arena.deinit();
            var failing: t.FailingAllocator = .init(arena.allocator(), .{ .fail_index = n });
            if (undo) {
                if (f.store.undo(failing.allocator(), 41, f.root, null)) |u| {
                    for (dirs) |d| for (names, 0..) |name, i| {
                        const uf = for (u.folders) |x| {
                            if (std.mem.eql(u8, x.name, d)) break x;
                        } else return error.TestUnexpectedResult;
                        if (try state.back(&f, d, i)) try t.expect(state.has(uf.undone, d, name, true)) else {
                            const told = for (uf.failed) |x| {
                                if (std.mem.endsWith(u8, x.path, name)) break true;
                            } else uf.refused != null;
                            try t.expect(told);
                        }
                    };
                } else |_| for (dirs) |d| for (0..names.len) |i| try t.expect(!try state.back(&f, d, i));
            } else if (f.store.restore(failing.allocator(), f.source(), 1, .{})) |r| {
                for (names, 0..) |name, i| if (r.refused == null) {
                    if (try state.back(&f, "src", i)) try t.expect(state.has(r.written, "", name, false) or state.has(r.deleted, "", name, false)) else {
                        const told = for (r.failed) |x| {
                            if (std.mem.eql(u8, x.path, name)) break true;
                        } else false;
                        try t.expect(told);
                    }
                };
            } else |_| for (0..names.len) |i| try t.expect(!try state.back(&f, "src", i));
            if (!failing.has_induced_failure) break;
        }
    }
}

test "an_undo_s_line_says_what_was_not_undone_and_why" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const names = [_][]const u8{ "cut", "link", "old", "site", "src" };
    const taken = struct {
        fn of(fx: *Fx, name: []const u8, when: When, rid: u64) !void {
            const al = fx.arena.allocator();
            _ = try fx.store.take(al, try sourceFor(al, t.io, &fx.store, fx.root, null, name), .{ .when = when, .by = .{ .rid = rid, .run = "chat", .agent = "main" } });
        }
    }.of;
    for (names) |n| {
        try f.tmp.dir.createDirPath(t.io, try std.fs.path.join(a, &.{ n, "d" }));
        for ([_][]const u8{ "a.md", "d/b.md" }) |p| try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ n, p }), .data = "1" });
        try taken(&f, n, .before, 41);
    }
    for (names) |n| {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ n, "a.md" }), .data = "2" });
        try f.tmp.dir.deleteTree(t.io, try std.fs.path.join(a, &.{ n, "d" }));
        if (!std.mem.eql(u8, n, "cut")) try taken(&f, n, .after, 41);
    }
    // a link in the folder's place, a "before" pruned, and a folder of
    // src/ that can't be written in
    if (posix) {
        try f.tmp.dir.rename("link", f.tmp.dir, "moved", t.io);
        try f.tmp.dir.symLink(t.io, "moved", "link", .{ .is_directory = true });
    }
    try f.tmp.dir.createDirPath(t.io, "src/d");
    var shut = try f.tmp.dir.openDir(t.io, "src/d", .{ .iterate = true });
    defer shut.close(t.io);
    if (posix) try shut.setPermissions(t.io, .fromMode(0o555));
    defer if (posix) shut.setPermissions(t.io, .fromMode(0o755)) catch {};
    const gone = try f.store.folderDir(a, "old");
    try Io.Dir.cwd().deleteFile(t.io, try std.fs.path.join(a, &.{ gone, "1" }));
    // site/ is as before the run
    try f.tmp.dir.createDirPath(t.io, "site/d");
    for ([_][]const u8{ "site/a.md", "site/d/b.md" }) |p| try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "1" });
    const u = try f.store.undo(a, 41, f.root, null);
    // (on Windows src/d can be written in)
    try expectNames(if (posix) &.{"src/a.md"} else &.{ "src/a.md", "src/d/b.md" }, u.folders[u.folders.len - 1].undone);
    if (posix) try expectHas(try f.logText(), "\"event\":\"undo\",\"run\":41,\"folders\":\"src\",\"undone\":1,\"already\":2,\"failed\":1,\"refused\":1,\"why\":\"link: it is a symbolic link; old: its snapshots were pruned; cut: no snapshot was taken after the run\",\"prev\":");
    // a folder too big to be snapshotted first; the workspace by its name
    try f.put("a.md", "2");
    f.store.max_files = 0;
    _ = try f.store.undo(a, 41, f.root, null);
    try expectHas(try f.logText(), "src: it is over 0 files, so the undo could not be taken back; ");
    f.store.max_files = 20_000;
    try taken(&f, "/", .before, 60);
    _ = try f.store.undo(a, 60, f.root, null);
    try expectHas(try f.logText(), "\"run\":60,\"folders\":\"/\",\"why\":\"the workspace: no snapshot was taken after the run\",\"prev\":");
    // a run that changed nothing: its number alone
    try taken(&f, "src", .before, 70);
    try taken(&f, "src", .after, 70);
    _ = try f.store.undo(a, 70, f.root, null);
    try expectHas(try f.logText(), "\"event\":\"undo\",\"run\":70,\"prev\":");
}

test "how_a_folder_stands_beside_a_snapshot" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("a.md", "one");
    try f.put("sub/b.md", "two");
    const id = (try f.store.take(a, f.source(), .{ .when = .hand })).id;
    const is = struct {
        fn as(fx: *Fx, n: u64) !Stands {
            return fx.store.stands(fx.arena.allocator(), "src", n, fx.root, null);
        }
    }.as;
    const log = try f.logText();
    try t.expectEqual(.same, try is(&f, id));
    // written again as it was, with another time
    try f.put("a.md", "one");
    try setModified(f.tmp.dir, "src/a.md", .{ .nanoseconds = 5 * std.time.ns_per_s });
    try t.expectEqual(.same, try is(&f, id));
    // changed, made, removed
    try f.put("a.md", "two");
    try t.expectEqual(.differ, try is(&f, id));
    try f.put("a.md", "one");
    try f.put("c.md", "new");
    try t.expectEqual(.differ, try is(&f, id));
    try f.tmp.dir.deleteFile(t.io, "src/c.md");
    try f.tmp.dir.deleteTree(t.io, "src/sub");
    try t.expectEqual(.differ, try is(&f, id));
    // too big to compare now
    f.store.max_files = 0;
    if (is(&f, id)) |_| return error.TestUnexpectedResult else |_| {}
    f.store.max_files = 20_000;
    // nothing written of it
    try t.expectEqualStrings(log, try f.logText());
    try t.expect(f.store.isLast(a, "src", id));
    // an environment's home, which is none of the workspace's folders
    f.store.env_root = try std.fs.path.join(a, &.{ f.root, "env" });
    const box = try sourceFor(a, t.io, &f.store, f.root, null, "env:box");
    try Io.Dir.cwd().createDirPath(t.io, box.path);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ box.path, "x" }), .data = "1" });
    const boxed = (try f.store.take(a, box, .{ .when = .hand })).id;
    try t.expectEqual(.same, try f.store.stands(a, "env:box", boxed, f.root, null));
    try Io.Dir.cwd().deleteFile(t.io, try std.fs.path.join(a, &.{ box.path, "x" }));
    try t.expectEqual(.empty, try f.store.stands(a, "env:box", boxed, f.root, null));
    try Io.Dir.cwd().deleteTree(t.io, box.path);
    try t.expectEqual(.missing, try f.store.stands(a, "env:box", boxed, f.root, null));
    // the whole folder gone
    const next = (try f.store.take(a, f.source(), .{ .when = .hand })).id;
    try f.tmp.dir.deleteTree(t.io, "src");
    try t.expectEqual(.missing, try is(&f, next));
    // there, and all of its files gone; not with one that no snapshot
    // keeps, or one of its own that is left out now
    try f.tmp.dir.createDirPath(t.io, "src/sub");
    try t.expectEqual(.empty, try is(&f, next));
    try f.put(".git/HEAD", "x");
    try t.expectEqual(.differ, try is(&f, next));
    try f.tmp.dir.deleteTree(t.io, "src/.git");
    try f.put("a.md", "two");
    const skips = try folders.parse(a, "[src]\nskip = *.md\n");
    try t.expectEqual(.differ, try f.store.stands(a, "src", next, f.root, &skips));
    // it can't be read: as if it wasn't there
    if (has_exec) {
        const shut = try f.tmp.dir.openDir(t.io, "src", .{ .iterate = true });
        defer shut.close(t.io);
        try shut.setPermissions(t.io, .fromMode(0));
        defer shut.setPermissions(t.io, .fromMode(0o755)) catch {};
        try t.expectEqual(.missing, try is(&f, next));
    }
    // it wasn't there either when the snapshot was taken
    try f.tmp.dir.deleteTree(t.io, "src");
    const none = (try f.store.take(a, f.source(), .{ .when = .hand })).id;
    try t.expectEqual(.same, try is(&f, none));
    try f.tmp.dir.createDirPath(t.io, "src");
    try t.expectEqual(.same, try is(&f, none));
    try t.expect(f.store.isLast(a, "src", none));
    try t.expect(!f.store.isLast(a, "src", next));
    try t.expect(!f.store.isLast(a, "elsewhere", 1));
}

test "the_newest_run_with_changes_of_a_conversation" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const in = struct {
        fn snap(fx: *Fx, when: When, rid: u64, conv: []const u8) !void {
            _ = try fx.store.take(fx.arena.allocator(), fx.source(), .{ .when = when, .by = .{ .rid = rid, .conversation = conv } });
        }
    };
    try f.put("a.md", "1");
    // run 41 in main changes a file; run 45 in main changes nothing; run
    // 43 in a topic changes one
    try in.snap(&f, .before, 41, "main");
    try f.put("a.md", "2");
    try in.snap(&f, .after, 41, "main");
    try in.snap(&f, .before, 43, "house-search");
    try f.put("h.md", "h");
    try in.snap(&f, .after, 43, "house-search");
    try in.snap(&f, .before, 45, "main");
    try in.snap(&f, .after, 45, "main");
    try t.expectEqual(41, (try f.store.newestRun(a, "main")).?);
    try t.expectEqual(43, (try f.store.newestRun(a, "house-search")).?);
    try t.expectEqual(null, try f.store.newestRun(a, "elsewhere"));
    // runs that overlap: run 51's pair falls between run 50's halves, so
    // 50's "after" counts nothing new, yet 50's pair holds a change
    try in.snap(&f, .before, 50, "main");
    try in.snap(&f, .before, 51, "house-search");
    try f.put("b.md", "b");
    try in.snap(&f, .after, 51, "house-search");
    try in.snap(&f, .after, 50, "main");
    try t.expectEqual(50, (try f.store.newestRun(a, "main")).?);
    // a run whose "before" is gone still counts by its "after"
    try in.snap(&f, .before, 60, "main");
    try f.put("a.md", "3");
    try in.snap(&f, .after, 60, "main");
    const fs = try folders.parse(a, "[src]\nsnapshots = 1\n");
    _ = try f.store.prune(a, &fs);
    try t.expectEqual(60, (try f.store.newestRun(a, "main")).?);
}
