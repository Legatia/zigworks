//! A run's own copy of the workspace (environments.ini `workspace = copy`):
//! the workspace's files in a folder of the run's, cloned copy-on-write
//! where the file system can and copied otherwise, with what each file was
//! when copied written beside it (`COPY.base`). What the run changed is what
//! differs from that; applying writes each changed file back whose
//! workspace file is still as it was when copied, and leaves the others.
//! Links are never followed, here or in the workspace. A file is the same
//! when its size and time are; one written within 2 s of the copy is told
//! by its content too (a file system's clock ticks: two writes in one tick
//! leave one time).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const clone = @import("clone.zig");
const gate = @import("gate.zig");
const rules = @import("rules.zig");
const util = @import("util.zig");

const has_exec = builtin.os.tag != .windows;

pub const Options = struct {
    /// The most the workspace may hold; a larger one is not copied.
    max_bytes: u64 = 2048 << 20,
    /// Names and paths (as rules' patterns) left out, folders.ini's `skip`.
    skip: []const []const u8 = &.{},
    clone: ?clone.Fn = clone.platform,
};

pub const Made = struct {
    files: usize = 0,
    bytes: u64 = 0,
    /// Every file shares its source's blocks.
    cloned: bool = false,
};

pub const Error = error{ TooLarge, OutOfMemory };

const Kind = enum { file, link };

const Found = struct {
    rel: []const u8,
    kind: Kind,
    size: u64 = 0,
    mtime: i128 = 0,
    /// When its metadata last changed (no program sets it: `touch -r`
    /// can't hide a rewrite), and which file it is.
    ctime: i128 = 0,
    inode: Io.File.INode = 0,
    perms: Io.File.Permissions = undefined,
    target: []const u8 = "",
    /// Its content's hash, for a file `look` hashes (`hashedByLook`).
    sha: ?Sha = null,
};

fn skipped(skip: []const []const u8, rel: []const u8, base: []const u8) bool {
    for (skip) |p| if (rules.glob(p, base) or rules.glob(p, rel)) return true;
    return false;
}

fn slashes(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    if (std.fs.path.sep == '/') return arena.dupe(u8, p);
    const out = try arena.dupe(u8, p);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// The files and links under `root` (`/` between parts), and its folders.
fn walk(io: Io, arena: std.mem.Allocator, root_path: []const u8, skip: []const []const u8, dirs: ?*std.ArrayList([]const u8)) ![]Found {
    return walkAtMost(io, arena, root_path, skip, dirs, std.math.maxInt(usize), .{});
}

/// Folders a walk does not enter, by name at any depth, and where the
/// paths of those it met go.
const SkipDirs = struct {
    names: []const []const u8 = &.{},
    met: ?*std.ArrayList([]const u8) = null,
};

/// `walk`, stopping with error.TooMany past `max` files and links.
fn walkAtMost(io: Io, arena: std.mem.Allocator, root_path: []const u8, skip: []const []const u8, dirs: ?*std.ArrayList([]const u8), max: usize, skip_dirs: SkipDirs) ![]Found {
    var out: std.ArrayList(Found) = .empty;
    var root = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer root.close(io);
    var w = try root.walkSelectively(arena);
    defer w.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        const entry = (w.next(io) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        }) orelse break;
        const rel = try slashes(arena, entry.path);
        if (skipped(skip, rel, entry.basename)) continue;
        const st = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .directory => {
                const left_out = for (skip_dirs.names) |n| {
                    if (std.mem.eql(u8, n, entry.basename)) break true;
                } else false;
                if (left_out) {
                    if (skip_dirs.met) |m| try m.append(arena, rel);
                } else {
                    if (dirs) |d| try d.append(arena, rel);
                    w.enter(io, entry) catch {};
                }
            },
            .file => try out.append(arena, .{ .rel = rel, .kind = .file, .size = st.size, .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds, .inode = st.inode, .perms = st.permissions }),
            .sym_link => {
                const n = entry.dir.readLink(io, entry.basename, &buf) catch continue;
                try out.append(arena, .{ .rel = rel, .kind = .link, .target = try arena.dupe(u8, buf[0..n]) });
            },
            else => {},
        }
        if (out.items.len > max) return error.TooMany;
    }
    return out.items;
}

/// What the workspace holds now, to compare with `differ`: each file's
/// size, times and inode (and the content's hash of the files programs
/// read as settings), each link's target. error.TooMany past `max` of
/// them, also with `generated` folders left out.
pub const Look = struct {
    found: []const Found,
    /// The `generated` folders left out (past `max` files with them):
    /// what is under them is not compared, and counts as changed.
    skipped: []const []const u8 = &.{},

    /// The same look, in `arena`.
    pub fn clone(l: Look, arena: std.mem.Allocator) !Look {
        const found = try arena.alloc(Found, l.found.len);
        for (l.found, found) |x, *y| {
            y.* = x;
            y.rel = try arena.dupe(u8, x.rel);
            y.target = try arena.dupe(u8, x.target);
        }
        const left = try arena.alloc([]const u8, l.skipped.len);
        for (l.skipped, left) |x, *y| y.* = try arena.dupe(u8, x);
        return .{ .found = found, .skipped = left };
    }
};

/// Folders that tools fill with what they make or fetch: past `max` files
/// a look leaves them out (and counts them as changed).
pub const generated = [_][]const u8{ "node_modules", ".zig-cache", "zig-out", "target", ".venv", "__pycache__", "dist", "build" };

/// What `differ` names a left-out folder by: under it, anything may have
/// changed.
pub fn notCompared(arena: std.mem.Allocator, folder: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/*" ++ not_compared_suffix, .{folder});
}

/// How a folder a look left out is named (`build/* (not compared: too
/// many files)`).
pub const not_compared_suffix = " (not compared: too many files)";

/// Names of files programs read as their build's or repository's settings
/// (a dot name is one too; see `hashedByLook`).
const settings_names = [_][]const u8{ "Makefile", "makefile", "GNUmakefile", "package.json", "Cargo.toml", "build.zig", "build.zig.zon", "CMakeLists.txt", "configure", "setup.py", "setup.cfg", "pyproject.toml", "tox.ini", "noxfile.py", "conftest.py", "Rakefile", "Gemfile", "Justfile", "justfile", "go.mod", "build.gradle", "settings.gradle", "pom.xml", "meson.build", "Taskfile.yml", "deno.json", "config", "HEAD" };

/// Whether programs read `rel` (a path inside the workspace) as settings:
/// a part starting with "." (`.git/config`, `.envrc`), a build's or a
/// repository's settings by name (`Makefile`, `package.json`, `config`,
/// `HEAD`, `packed-refs`, `*.mk`), a bare repository's `objects/info/alternates`
/// or `info/attributes`, or a file in a `hooks` folder; anywhere in the
/// tree (`sub/config` of a bare repository in `sub`). Names are compared
/// in any case: macOS and Windows find `HEAD` by `Head`.
pub fn readAsSettings(rel: []const u8) bool {
    if (dotName(rel)) return true;
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    var prev2: []const u8 = "";
    var prev: []const u8 = "";
    var last: []const u8 = "";
    var n: usize = 0;
    while (parts.next()) |p| {
        // a file under a hooks folder (not the folder's own name alone)
        if (n > 0 and std.ascii.eqlIgnoreCase(last, "hooks")) return true;
        prev2 = prev;
        prev = last;
        last = p;
        n += 1;
    }
    const eq = std.ascii.eqlIgnoreCase;
    for (settings_names) |s| if (eq(s, last)) return true;
    if (eq(last, "packed-refs") or std.ascii.endsWithIgnoreCase(last, ".mk")) return true;
    if (eq(last, "alternates") and eq(prev, "info") and eq(prev2, "objects")) return true;
    return eq(last, "attributes") and eq(prev, "info");
}

test "a_bare_repositorys_files_are_read_as_settings_anywhere_in_the_tree" {
    for ([_][]const u8{ "HEAD", "config", "sub/HEAD", "sub/config", "a/b/packed-refs", "objects/info/alternates", "sub/objects/info/alternates", "info/attributes", "sub/info/attributes", "hooks/pre-commit", "sub/hooks/post-checkout", "sub\\hooks\\fsmonitor", "Makefile", "pkg/conftest.py", "package.json", ".envrc", ".git/config", "a/.npmrc", "Head", "sub/Config", "Hooks/x", "sub/HOOKS/fsmonitor", "MAKEFILE", "Packed-Refs", "Objects/Info/Alternates", "INFO/ATTRIBUTES", "rules.MK" }) |p|
        std.testing.expect(readAsSettings(p)) catch |e| {
            std.debug.print("not read as settings: {s}\n", .{p});
            return e;
        };
    for ([_][]const u8{ "notes.txt", "build/out.o", "src/main.zig", "hooks", "objects/ab/cdef", "refs/heads/main", "info/exclude.md", "configs/a.txt", "HEADER.md", "alternates", "info/alternates" }) |p|
        std.testing.expect(!readAsSettings(p)) catch |e| {
            std.debug.print("read as settings: {s}\n", .{p});
            return e;
        };
}

/// The most bytes of a file a look hashes, and the most files it hashes.
const hash_max_bytes = 256 << 10;
const hash_max_files = 4096;

/// Whether a look hashes `rel` (a file of `size` bytes): what programs
/// read as settings (`readAsSettings`), but git's objects, named by their
/// content.
fn hashedByLook(rel: []const u8, size: u64) bool {
    if (size > hash_max_bytes) return false;
    // under .git/objects/ (in any case)
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    var prev: []const u8 = "";
    while (parts.next()) |p| {
        if (std.ascii.eqlIgnoreCase(prev, ".git") and std.ascii.eqlIgnoreCase(p, "objects")) {
            const next = parts.peek() orelse break;
            // objects/info/alternates names another store: hashed
            if (!std.ascii.eqlIgnoreCase(next, "info")) return false;
        }
        prev = p;
    }
    return readAsSettings(rel);
}

pub fn look(io: Io, arena: std.mem.Allocator, root: []const u8, max: usize) !Look {
    var left: std.ArrayList([]const u8) = .empty;
    const found = walkAtMost(io, arena, root, &.{}, null, max, .{}) catch |e| switch (e) {
        // too many: again without the folders tools fill
        error.TooMany => try walkAtMost(io, arena, root, &.{}, null, max, .{ .names = &generated, .met = &left }),
        else => return e,
    };
    std.mem.sort(Found, found, {}, struct {
        fn less(_: void, x: Found, y: Found) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.less);
    var hashed: usize = 0;
    for (found) |*f| {
        if (f.kind != .file or hashed >= hash_max_files or !hashedByLook(f.rel, f.size)) continue;
        f.sha = hashFile(io, try std.fs.path.join(arena, &.{ root, f.rel })) catch null;
        hashed += 1;
    }
    return .{ .found = found, .skipped = left.items };
}

/// The paths (`/` between parts) added, changed or removed between two
/// looks at the same folder: a file by its size, times, inode or (when
/// both looks hashed it) content, a link by its target, one turned into
/// the other; and each folder either look left out (`notCompared`).
pub fn differ(arena: std.mem.Allocator, before: Look, after: Look) ![]const []const u8 {
    return differWith(arena, before, after, true);
}

/// `differ`; without `left_out`, the folders either look left out are not
/// named (a look again, whose own command named them already).
pub fn differWith(arena: std.mem.Allocator, before: Look, after: Look, left_out: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (left_out) for ([_][]const []const u8{ before.skipped, after.skipped }) |list| for (list) |folder| {
        const name = try notCompared(arena, folder);
        for (out.items) |o| {
            if (std.mem.eql(u8, o, name)) break;
        } else try out.append(arena, name);
    };
    var i: usize = 0;
    var j: usize = 0;
    const b = before.found;
    const c = after.found;
    while (i < b.len or j < c.len) {
        if (j == c.len or (i < b.len and std.mem.lessThan(u8, b[i].rel, c[j].rel))) {
            try out.append(arena, b[i].rel);
            i += 1;
        } else if (i == b.len or std.mem.lessThan(u8, c[j].rel, b[i].rel)) {
            try out.append(arena, c[j].rel);
            j += 1;
        } else {
            const x = b[i];
            const y = c[j];
            const same = x.kind == y.kind and switch (x.kind) {
                // Windows' change time moves when a sandbox grants itself the
                // workspace (an AppContainer's access), and a program may set
                // it: not compared there (settings files are hashed)
                .file => x.size == y.size and x.mtime == y.mtime and (builtin.os.tag == .windows or x.ctime == y.ctime) and x.inode == y.inode and
                    (x.sha == null or y.sha == null or std.mem.eql(u8, &x.sha.?, &y.sha.?)),
                .link => std.mem.eql(u8, x.target, y.target),
            };
            if (!same) try out.append(arena, y.rel);
            i += 1;
            j += 1;
        }
    }
    return out.items;
}

/// A file written this close before the copy is also told by its content.
const window_ns: i128 = 2 * std.time.ns_per_s;

const Sha = [64]u8;

fn hashFile(io: Io, path: []const u8) !Sha {
    var f = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false });
    defer f.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const got = f.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => 0,
            else => return e,
        };
        if (got == 0) break;
        h.update(buf[0..got]);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn basePath(arena: std.mem.Allocator, dst: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.base", .{std.mem.trimEnd(u8, dst, "/\\")});
}

/// Copies the workspace `src` into the new folder `dst` and writes what each
/// file was beside it. Too large (before anything is copied): TooLarge.
pub fn make(io: Io, arena: std.mem.Allocator, src: []const u8, dst: []const u8, opts: Options) !Made {
    var dirs: std.ArrayList([]const u8) = .empty;
    const found = try walk(io, arena, src, opts.skip, &dirs);
    var total: u64 = 0;
    for (found) |f| total += f.size;
    if (total > opts.max_bytes) return error.TooLarge;
    try Io.Dir.cwd().createDirPath(io, dst);
    errdefer drop(io, arena, dst);
    for (dirs.items) |d| try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ dst, d }));
    var base: std.ArrayList(u8) = .empty;
    var made: Made = .{ .bytes = total };
    const now_ns: i128 = @as(i128, util.nowMs(io)) * std.time.ns_per_ms;
    var cloning = opts.clone != null;
    var all_cloned = cloning;
    for (found) |f| {
        const from = try std.fs.path.join(arena, &.{ src, f.rel });
        const to = try std.fs.path.join(arena, &.{ dst, f.rel });
        switch (f.kind) {
            .link => {
                // as it is, never what it points to (Windows: left out)
                if (builtin.os.tag == .windows) continue;
                Io.Dir.cwd().symLink(io, f.target, to, .{}) catch continue;
                try base.print(arena, "l\t0\t0\t0\t-\t{s}\n", .{f.rel});
            },
            .file => {
                var done = false;
                if (cloning) {
                    done = opts.clone.?(io, from, to) catch false;
                    // the file system can't: no use asking for each file
                    if (!done) cloning = false;
                }
                if (!done) {
                    all_cloned = false;
                    Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{}) catch continue;
                } else if (has_exec) Io.Dir.cwd().setFilePermissions(io, to, f.perms, .{}) catch {};
                // its source's time: only what was written just before the
                // copy needs its content looked at
                setModified(io, to, f.mtime);
                const st = Io.Dir.cwd().statFile(io, to, .{ .follow_symlinks = false }) catch continue;
                const recent = now_ns - st.mtime.nanoseconds < window_ns or now_ns - f.mtime < window_ns;
                const sha: ?Sha = if (recent) hashFile(io, to) catch null else null;
                try base.print(arena, "f\t{d}\t{d}\t{d}\t{s}\t{s}\n", .{ f.size, st.mtime.nanoseconds, f.mtime, if (sha) |*x| @as([]const u8, x) else "-", f.rel });
                made.files += 1;
            },
        }
    }
    made.cloned = all_cloned and made.files > 0;
    try util.writeReplace(io, try basePath(arena, dst), base.items);
    return made;
}

fn setModified(io: Io, path: []const u8, mtime: i128) void {
    var file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write, .follow_symlinks = false }) catch return;
    defer file.close(io);
    file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(mtime) } } }) catch {};
}

/// Removes a copy and what was written beside it.
pub fn drop(io: Io, arena: std.mem.Allocator, dst: []const u8) void {
    Io.Dir.cwd().deleteTree(io, dst) catch {};
    if (basePath(arena, dst)) |p| Io.Dir.cwd().deleteFile(io, p) catch {} else |_| {}
    if (sealPath(arena, dst)) |p| Io.Dir.cwd().deleteFile(io, p) catch {} else |_| {}
}

fn sealPath(arena: std.mem.Allocator, dst: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.seal", .{std.mem.trimEnd(u8, dst, "/\\")});
}

/// Writes down, beside the copy `dst`, what its changes are now: each
/// file's name, what happened to it and its content's hash. What the
/// owner is shown is of this; `sealBroken` says later whether the copy
/// still is.
pub fn seal(io: Io, arena: std.mem.Allocator, dst: []const u8, list: []const Change) !void {
    var out: std.ArrayList(u8) = .empty;
    for (list) |ch| {
        const sha: ?Sha = if (ch.what == .removed) null else hashFile(io, try std.fs.path.join(arena, &.{ dst, ch.rel })) catch null;
        try out.print(arena, "{c}\t{s}\t{s}\n", .{ @as(u8, switch (ch.what) {
            .added => '+',
            .changed => '~',
            .removed => '-',
        }), if (sha) |s| @as([]const u8, &s) else "-", ch.rel });
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try sealPath(arena, dst), .data = out.items });
}

/// What `seal` wrote down of the copy `dst`: each changed file's hash by
/// its name ("-" for one removed). Null: it was never sealed.
fn sealed(io: Io, arena: std.mem.Allocator, dst: []const u8) !?std.StringHashMapUnmanaged([]const u8) {
    const text = Io.Dir.cwd().readFileAlloc(io, try sealPath(arena, dst), arena, .limited(64 << 20)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const k = parts.next() orelse continue;
        const sha = parts.next() orelse continue;
        const rel = parts.rest();
        if (k.len != 1 or rel.len == 0) continue;
        try map.put(arena, rel, sha);
    }
    return map;
}

/// The files of the copy `dst` that are not as `seal` wrote them down,
/// `list` being its changes now: changed again, changed for the first
/// time, or no longer changed. Empty: the copy is what was sealed. Null:
/// it was never sealed.
pub fn sealBroken(io: Io, arena: std.mem.Allocator, dst: []const u8, list: []const Change) !?[]const []const u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, try sealPath(arena, dst), arena, .limited(64 << 20)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    const Was = struct { what: u8, sha: []const u8, seen: bool = false };
    var was: std.StringHashMapUnmanaged(Was) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const k = parts.next() orelse continue;
        const sha = parts.next() orelse continue;
        const rel = parts.rest();
        if (k.len != 1 or rel.len == 0) continue;
        try was.put(arena, rel, .{ .what = k[0], .sha = sha });
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |ch| {
        const w = was.getPtr(ch.rel) orelse {
            try out.append(arena, ch.rel);
            continue;
        };
        w.seen = true;
        const what: u8 = switch (ch.what) {
            .added => '+',
            .changed => '~',
            .removed => '-',
        };
        if (w.what != what) {
            try out.append(arena, ch.rel);
            continue;
        }
        if (ch.what == .removed) continue;
        const is = hashFile(io, try std.fs.path.join(arena, &.{ dst, ch.rel })) catch {
            try out.append(arena, ch.rel);
            continue;
        };
        if (!std.mem.eql(u8, w.sha, &is)) try out.append(arena, ch.rel);
    }
    var it = was.iterator();
    while (it.next()) |e| if (!e.value_ptr.seen) try out.append(arena, e.key_ptr.*);
    return out.items;
}

/// Whether a part of the path `rel` starts with a dot (.git/hooks/x,
/// .npmrc, a/.env): programs read such files as their settings.
pub fn dotName(rel: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    while (parts.next()) |p| if (p[0] == '.') return true;
    return false;
}

/// Which of a copy's changes `apply` writes: all but those with a dot
/// name, which it holds back and names, or those only.
pub const Which = enum { but_dots, dots };

pub const What = enum { added, changed, removed };

pub const Change = struct {
    rel: []const u8,
    what: What,
    /// Its size in the copy now (0 when removed).
    size: u64 = 0,
    /// What the workspace's file was when copied (changed, removed).
    src_size: u64 = 0,
    src_mtime: i128 = 0,
    /// Its content then, when it was written just before the copy.
    src_sha: ?Sha = null,
};

const Base = struct { kind: Kind, size: u64, mtime: i128, src_mtime: i128, sha: ?Sha = null, seen: bool = false };

fn readBase(io: Io, arena: std.mem.Allocator, dst: []const u8) !std.StringHashMapUnmanaged(Base) {
    var map: std.StringHashMapUnmanaged(Base) = .empty;
    const text = try Io.Dir.cwd().readFileAlloc(io, try basePath(arena, dst), arena, .limited(256 << 20));
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const k = parts.next() orelse continue;
        if (k.len != 1) continue;
        const size = std.fmt.parseInt(u64, parts.next() orelse continue, 10) catch continue;
        const mtime = std.fmt.parseInt(i128, parts.next() orelse continue, 10) catch continue;
        const src_mtime = std.fmt.parseInt(i128, parts.next() orelse continue, 10) catch continue;
        const sha_text = parts.next() orelse continue;
        const rel = parts.rest();
        if (rel.len == 0) continue;
        try map.put(arena, rel, .{ .kind = if (k[0] == 'l') .link else .file, .size = size, .mtime = mtime, .src_mtime = src_mtime, .sha = if (sha_text.len == 64) sha_text[0..64].* else null });
    }
    return map;
}

/// The files of the copy `dst` that differ from the workspace as it was
/// when copied: new ones, changed ones, ones removed. Links the run made
/// are not among them (they are never applied).
pub fn changes(io: Io, arena: std.mem.Allocator, dst: []const u8) ![]Change {
    var base = try readBase(io, arena, dst);
    var out: std.ArrayList(Change) = .empty;
    for (try walk(io, arena, dst, &.{}, null)) |f| {
        const b = base.getPtr(f.rel);
        if (b) |x| x.seen = true;
        if (f.kind != .file) {
            // a file turned into a link: the file is gone
            if (b) |x| if (x.kind == .file) try out.append(arena, .{ .rel = f.rel, .what = .removed, .src_size = x.size, .src_mtime = x.src_mtime, .src_sha = x.sha });
            continue;
        }
        if (b) |x| {
            if (x.kind == .file and x.size == f.size and x.mtime == f.mtime) {
                // written just before the copy: the same only if its content is
                const was = x.sha orelse continue;
                const is = hashFile(io, try std.fs.path.join(arena, &.{ dst, f.rel })) catch continue;
                if (std.mem.eql(u8, &was, &is)) continue;
            }
            if (x.kind == .file) {
                try out.append(arena, .{ .rel = f.rel, .what = .changed, .size = f.size, .src_size = x.size, .src_mtime = x.src_mtime, .src_sha = x.sha });
                continue;
            }
        }
        try out.append(arena, .{ .rel = f.rel, .what = .added, .size = f.size });
    }
    var it = base.iterator();
    while (it.next()) |e| if (!e.value_ptr.seen and e.value_ptr.kind == .file)
        try out.append(arena, .{ .rel = e.key_ptr.*, .what = .removed, .src_size = e.value_ptr.size, .src_mtime = e.value_ptr.src_mtime, .src_sha = e.value_ptr.sha });
    std.mem.sort(Change, out.items, {}, struct {
        fn less(_: void, x: Change, y: Change) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.less);
    return out.items;
}

/// The workspace's files that are not as they were when the copy `dst`
/// was made: changed, gone or new. `n` of them, the first few by name.
pub const Moved = struct { n: usize = 0, first: []const []const u8 = &.{} };

/// Compares the workspace `src` with what was written down of it beside
/// the copy `dst` (sizes and times, as `make` read them, with the same
/// `skip`). For a report that says whether the workspace itself changed
/// while a run worked in its copy.
pub fn workspaceMoved(io: Io, arena: std.mem.Allocator, src: []const u8, dst: []const u8, skip: []const []const u8) !Moved {
    var base = try readBase(io, arena, dst);
    var names: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    for (try walk(io, arena, src, skip, null)) |f| {
        if (f.kind != .file) continue;
        if (base.getPtr(f.rel)) |b| {
            b.seen = true;
            if (b.kind == .file and b.size == f.size and b.src_mtime == f.mtime) continue;
        }
        n += 1;
        if (names.items.len < 3) try names.append(arena, f.rel);
    }
    var it = base.iterator();
    while (it.next()) |e| if (!e.value_ptr.seen and e.value_ptr.kind == .file) {
        n += 1;
        if (names.items.len < 3) try names.append(arena, e.key_ptr.*);
    };
    return .{ .n = n, .first = names.items };
}

/// "4 files: + notes/new.md (120 bytes), ~ a.txt (9 bytes), - old.txt".
pub fn listText(arena: std.mem.Allocator, list: []const Change, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |ch, i| {
        if (i == max) {
            try out.print(arena, "… and {d} more\n", .{list.len - max});
            break;
        }
        switch (ch.what) {
            .added => try out.print(arena, "+ {s} ({d} bytes)\n", .{ ch.rel, ch.size }),
            .changed => try out.print(arena, "~ {s} ({d} bytes, was {d})\n", .{ ch.rel, ch.size, ch.src_size }),
            .removed => try out.print(arena, "- {s}\n", .{ch.rel}),
        }
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// The workspace's file `rel` is as it was when copied (for a new file:
/// still not there).
fn untouched(io: Io, src_path: []const u8, ch: Change) bool {
    const st = Io.Dir.cwd().statFile(io, src_path, .{ .follow_symlinks = false }) catch |e| return ch.what == .added and e == error.FileNotFound;
    if (ch.what == .added) return false;
    if (st.kind != .file or st.size != ch.src_size or st.mtime.nanoseconds != ch.src_mtime) return false;
    const was = ch.src_sha orelse return true;
    const is = hashFile(io, src_path) catch return false;
    return std.mem.eql(u8, &was, &is);
}

pub const Applied = struct {
    written: usize = 0,
    removed: usize = 0,
    /// Changed in the workspace since the copy was made (or not writable):
    /// left as they are.
    left: []const []const u8 = &.{},
    /// Dot names not written in this pass (`Which.but_dots`): they are
    /// asked for by themselves.
    held: []const []const u8 = &.{},
};

/// Writes the copy's changes into the workspace `src`: each file whose
/// workspace file is still as it was when copied; the others are left and
/// named. Nothing is written through a link, in the copy or the workspace.
///
/// A sealed copy is written as it was sealed or not at all: each file is
/// first copied beside where it goes and what was copied is hashed; if one
/// is not what the seal says (the copy changed between the look at it and
/// here), nothing has been written or removed and the error is
/// CopyChangedSinceShown. Only then is each put in place.
pub fn apply(io: Io, arena: std.mem.Allocator, src: []const u8, dst: []const u8, list: []const Change, which: Which) !Applied {
    var out: Applied = .{};
    var left: std.ArrayList([]const u8) = .empty;
    var held: std.ArrayList([]const u8) = .empty;
    const was = try sealed(io, arena, dst);
    const Step = struct { rel: []const u8, to: []const u8, tmp: ?[]const u8 };
    var steps: std.ArrayList(Step) = .empty;
    var placed = false;
    defer if (!placed) for (steps.items) |s| if (s.tmp) |p| Io.Dir.cwd().deleteFile(io, p) catch {};
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const mark = std.fmt.bytesToHex(rnd, .lower);
    for (list) |ch| {
        if (dotName(ch.rel) != (which == .dots)) {
            if (which == .but_dots) try held.append(arena, ch.rel);
            continue;
        }
        // inside the workspace, no link on the way
        const to = gate.confine(arena, io, src, ch.rel) catch {
            try left.append(arena, ch.rel);
            continue;
        };
        if (!untouched(io, to, ch)) {
            try left.append(arena, ch.rel);
            continue;
        }
        const want: ?[]const u8 = if (was) |w| (w.get(ch.rel) orelse return error.CopyChangedSinceShown) else null;
        const from = try std.fs.path.join(arena, &.{ dst, ch.rel });
        if (ch.what == .removed) {
            // sealed as removed: it must still be gone from the copy
            if (want) |sha| {
                if (!std.mem.eql(u8, sha, "-")) return error.CopyChangedSinceShown;
                if (Io.Dir.cwd().statFile(io, from, .{ .follow_symlinks = false })) |st| {
                    if (st.kind == .file) return error.CopyChangedSinceShown;
                } else |_| {}
            }
            try steps.append(arena, .{ .rel = ch.rel, .to = to, .tmp = null });
            continue;
        }
        const st = Io.Dir.cwd().statFile(io, from, .{ .follow_symlinks = false }) catch {
            if (want != null) return error.CopyChangedSinceShown;
            try left.append(arena, ch.rel);
            continue;
        };
        if (st.kind != .file) {
            if (want != null) return error.CopyChangedSinceShown;
            try left.append(arena, ch.rel);
            continue;
        }
        if (std.fs.path.dirname(to)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        const tmp = try std.fmt.allocPrint(arena, "{s}.apply-{s}", .{ to, &mark });
        Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), tmp, io, .{}) catch {
            try left.append(arena, ch.rel);
            continue;
        };
        try steps.append(arena, .{ .rel = ch.rel, .to = to, .tmp = tmp });
        // what was copied, not what the copy holds a moment later
        if (want) |sha| {
            const is = hashFile(io, tmp) catch return error.CopyChangedSinceShown;
            if (!std.mem.eql(u8, sha, &is)) return error.CopyChangedSinceShown;
        }
    }
    placed = true;
    for (steps.items) |s| {
        const tmp = s.tmp orelse {
            if (Io.Dir.cwd().deleteFile(io, s.to)) |_| {
                out.removed += 1;
            } else |_| try left.append(arena, s.rel);
            continue;
        };
        if (place(io, tmp, s.to)) |_| {
            out.written += 1;
        } else |_| {
            Io.Dir.cwd().deleteFile(io, tmp) catch {};
            try left.append(arena, s.rel);
        }
    }
    std.mem.sort([]const u8, left.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    out.left = left.items;
    out.held = held.items;
    return out;
}

/// Renames `tmp` over `to`. On Windows a program that holds `to` open
/// without sharing deletion makes this fail while it does: tried for 2 s.
fn place(io: Io, tmp: []const u8, to: []const u8) !void {
    var waited: u32 = 0;
    while (true) {
        if (Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), to, io)) |_| return else |e| {
            const held_open = builtin.os.tag == .windows and (e == error.AccessDenied or e == error.Unexpected);
            if (!held_open or waited >= 2000) return e;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        waited += 50;
    }
}

fn readText(io: Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch return null;
    if (std.mem.indexOfScalar(u8, data, 0) != null or !std.unicode.utf8ValidateSlice(data)) return null;
    return data;
}

/// What changed, for the owner: per file its lines that went (`-`) and came
/// (`+`), between the lines both have at the start and the end; at most
/// `per_file` bytes each. Files that are not text, or over 1 MB, by size.
pub fn diffText(io: Io, arena: std.mem.Allocator, src: []const u8, dst: []const u8, list: []const Change, per_file: usize, max_total: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // files whose content is not all here: cut short, not text, or past the end
    var partial: usize = 0;
    for (list, 0..) |ch, i| {
        if (out.items.len >= max_total) {
            try out.print(arena, "… and {d} more files\n", .{list.len - i});
            for (list[i..]) |rest| {
                if (rest.what != .removed) partial += 1;
            }
            break;
        }
        const mark: []const u8 = switch (ch.what) {
            .added => "new",
            .changed => "changed",
            .removed => "removed",
        };
        try out.print(arena, "{s} ({s})\n", .{ ch.rel, mark });
        if (ch.what == .removed) continue;
        const new = readText(io, arena, try std.fs.path.join(arena, &.{ dst, ch.rel })) orelse {
            try out.print(arena, "  {d} bytes, not text\n", .{ch.size});
            partial += 1;
            continue;
        };
        const old: []const u8 = if (ch.what == .added) "" else readText(io, arena, try std.fs.path.join(arena, &.{ src, ch.rel })) orelse "";
        const start = out.items.len;
        var ol = try linesOf(arena, old);
        var nl = try linesOf(arena, new);
        while (ol.len > 0 and nl.len > 0 and std.mem.eql(u8, ol[0], nl[0])) {
            ol = ol[1..];
            nl = nl[1..];
        }
        while (ol.len > 0 and nl.len > 0 and std.mem.eql(u8, ol[ol.len - 1], nl[nl.len - 1])) {
            ol = ol[0 .. ol.len - 1];
            nl = nl[0 .. nl.len - 1];
        }
        for (ol) |l| try out.print(arena, "- {s}\n", .{l});
        for (nl) |l| try out.print(arena, "+ {s}\n", .{l});
        if (out.items.len - start > per_file) {
            out.shrinkRetainingCapacity(start + util.cut(out.items[start..], per_file).len);
            try out.appendSlice(arena, "\n  …\n");
            partial += 1;
        }
    }
    if (partial > 0) try out.print(arena, "Not shown in full: {d} file{s} (cut short, not text, or past the end of this list). Apply writes each of them whole.\n", .{ partial, if (partial == 1) "" else "s" });
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn linesOf(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return out.items;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |l| try out.append(arena, std.mem.trimEnd(u8, l, "\r"));
    return out.items;
}

// ---- tests ----

const t = std.testing;

const Fix = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    a: std.mem.Allocator,
    root: []const u8,
    ws: []const u8,
    copy: []const u8,

    fn init(f: *Fix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena_state = .init(t.allocator);
        f.a = f.arena_state.allocator();
        try f.tmp.dir.createDirPath(t.io, "ws/notes");
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
        f.ws = try std.fs.path.join(f.a, &.{ f.root, "ws" });
        f.copy = try std.fs.path.join(f.a, &.{ f.root, "copies", "41" });
        try f.put("ws/a.txt", "one\ntwo\nthree\n");
        try f.put("ws/notes/b.md", "keep\n");
        try f.put("ws/gone.txt", "going\n");
    }

    fn deinit(f: *Fix) void {
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    fn put(f: *Fix, rel: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = data });
    }

    fn get(f: *Fix, rel: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, rel, f.a, .unlimited);
    }

    /// What a run does in its copy: a change, a new file, a removal.
    fn work(f: *Fix) !void {
        try f.put("copies/41/a.txt", "one\n2\nthree\n");
        try f.tmp.dir.createDirPath(t.io, "copies/41/new");
        try f.put("copies/41/new/c.txt", "made\n");
        try f.tmp.dir.deleteFile(t.io, "copies/41/gone.txt");
    }
};

test "a_runs_writes_stay_in_its_copy" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const made = try make(t.io, f.a, f.ws, f.copy, .{});
    try t.expectEqual(3, made.files);
    try t.expectEqual(25, made.bytes);
    try t.expectEqualStrings("keep\n", try f.get("copies/41/notes/b.md"));
    // nothing changed yet
    try t.expectEqual(0, (try changes(t.io, f.a, f.copy)).len);
    try f.work();
    // the workspace is as it was
    try t.expectEqualStrings("one\ntwo\nthree\n", try f.get("ws/a.txt"));
    try t.expectEqualStrings("going\n", try f.get("ws/gone.txt"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/new/c.txt", .{}));
    const list = try changes(t.io, f.a, f.copy);
    try t.expectEqualStrings("~ a.txt (12 bytes, was 14)\n- gone.txt\n+ new/c.txt (5 bytes)", try listText(f.a, list, 20));
    try t.expectEqualStrings("a.txt (changed)\n- two\n+ 2\ngone.txt (removed)\nnew/c.txt (new)\n+ made", try diffText(t.io, f.a, f.ws, f.copy, list, 2048, 16 << 10));
    // dropped: nothing left of it
    drop(t.io, f.a, f.copy);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "copies/41", .{}));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "copies/41.base", .{}));
}

test "a_seal_says_when_the_copy_is_no_longer_what_was_shown_and_dot_names_are_held_back" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    _ = try make(t.io, f.a, f.ws, f.copy, .{});
    try f.work();
    try f.tmp.dir.createDirPath(t.io, "copies/41/.git/hooks");
    try f.put("copies/41/.git/hooks/pre-commit", "#!/bin/sh\n");
    try f.put("copies/41/.npmrc", "x=1\n");
    const list = try changes(t.io, f.a, f.copy);
    try t.expectEqual(@as(?[]const []const u8, null), try sealBroken(t.io, f.a, f.copy, list));
    try seal(t.io, f.a, f.copy, list);
    try t.expectEqual(@as(usize, 0), (try sealBroken(t.io, f.a, f.copy, list)).?.len);
    // changed again after the seal, and one more file: both named
    try f.put("copies/41/a.txt", "one\n2\nthree, again\n");
    try f.put("copies/41/late.txt", "late\n");
    const broken = (try sealBroken(t.io, f.a, f.copy, try changes(t.io, f.a, f.copy))).?;
    try t.expectEqual(@as(usize, 2), broken.len);
    try t.expectEqualStrings("a.txt", broken[0]);
    try t.expectEqualStrings("late.txt", broken[1]);
    // dot names: held back at first, written when asked for by themselves
    try t.expect(dotName(".npmrc") and dotName(".git/hooks/pre-commit") and dotName("a/.env") and !dotName("a.b/c.txt"));
    // Apply itself holds each file it copied against the seal: a.txt is
    // no longer what was sealed, so nothing is written, nothing removed
    // and nothing left beside the workspace's files
    try t.expectError(error.CopyChangedSinceShown, apply(t.io, f.a, f.ws, f.copy, list, .but_dots));
    try t.expectEqualStrings("one\ntwo\nthree\n", try f.get("ws/a.txt"));
    try t.expectEqualStrings("going\n", try f.get("ws/gone.txt"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/new/c.txt", .{}));
    var ws_dir = try f.tmp.dir.openDir(t.io, "ws", .{ .iterate = true });
    defer ws_dir.close(t.io);
    var it = ws_dir.iterate();
    while (try it.next(t.io)) |e| try t.expect(std.mem.indexOf(u8, e.name, ".apply-") == null);
    // as it was sealed again: written
    try f.put("copies/41/a.txt", "one\n2\nthree\n");
    try f.tmp.dir.deleteFile(t.io, "copies/41/late.txt");
    const first = try apply(t.io, f.a, f.ws, f.copy, list, .but_dots);
    try t.expectEqual(@as(usize, 2), first.written);
    try t.expectEqual(@as(usize, 1), first.removed);
    try t.expectEqualStrings("one\n2\nthree\n", try f.get("ws/a.txt"));
    try t.expectEqual(@as(usize, 2), first.held.len);
    try t.expectEqualStrings(".git/hooks/pre-commit", first.held[0]);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/.npmrc", .{}));
    const second = try apply(t.io, f.a, f.ws, f.copy, list, .dots);
    try t.expectEqual(@as(usize, 2), second.written);
    try t.expectEqual(@as(usize, 0), second.left.len);
    _ = try f.tmp.dir.statFile(t.io, "ws/.git/hooks/pre-commit", .{});
    drop(t.io, f.a, f.copy);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "copies/41.seal", .{}));
}

test "apply_writes_only_files_unchanged_since" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    _ = try make(t.io, f.a, f.ws, f.copy, .{});
    try f.work();
    try f.put("copies/41/notes/b.md", "the run's\n");
    // the owner changed one meanwhile, and made a file where the run made one
    try f.put("ws/notes/b.md", "the owner's, longer\n");
    try f.tmp.dir.createDirPath(t.io, "ws/new");
    try f.put("ws/new/c.txt", "mine\n");
    const list = try changes(t.io, f.a, f.copy);
    try t.expectEqual(4, list.len);
    const done = try apply(t.io, f.a, f.ws, f.copy, list, .but_dots);
    try t.expectEqual(1, done.written);
    try t.expectEqual(1, done.removed);
    try t.expectEqual(2, done.left.len);
    try t.expectEqualStrings("new/c.txt", done.left[0]);
    try t.expectEqualStrings("notes/b.md", done.left[1]);
    try t.expectEqualStrings("one\n2\nthree\n", try f.get("ws/a.txt"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/gone.txt", .{}));
    try t.expectEqualStrings("the owner's, longer\n", try f.get("ws/notes/b.md"));
    try t.expectEqualStrings("mine\n", try f.get("ws/new/c.txt"));
}

test "copy_mb_refuses_before_the_run" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try t.expectError(error.TooLarge, make(t.io, f.a, f.ws, f.copy, .{ .max_bytes = 24 }));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "copies/41", .{}));
    // what folders.ini skips is neither counted nor copied
    try f.tmp.dir.createDirPath(t.io, "ws/node_modules");
    try f.put("ws/node_modules/big.js", &@as([4096]u8, @splat('x')));
    const made = try make(t.io, f.a, f.ws, f.copy, .{ .max_bytes = 25, .skip = &.{"node_modules"} });
    try t.expectEqual(3, made.files);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "copies/41/node_modules", .{}));
}

test "a_link_the_run_made_is_never_followed_into_the_workspace" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.put("outside.txt", "the owner's own\n");
    _ = try make(t.io, f.a, f.ws, f.copy, .{});
    // a file swapped for a link out of the copy, and a new link
    try f.tmp.dir.deleteFile(t.io, "copies/41/a.txt");
    try f.tmp.dir.symLink(t.io, "../../outside.txt", "copies/41/a.txt", .{});
    try f.tmp.dir.symLink(t.io, "../../outside.txt", "copies/41/leak.txt", .{});
    const list = try changes(t.io, f.a, f.copy);
    try t.expectEqualStrings("- a.txt", try listText(f.a, list, 20));
    _ = try apply(t.io, f.a, f.ws, f.copy, list, .but_dots);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/leak.txt", .{}));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/a.txt", .{ .follow_symlinks = false }));
    try t.expectEqualStrings("the owner's own\n", try f.get("outside.txt"));
}

test "copy_is_a_clone_where_it_can_be" {
    // HARNESS_TEST_COW_DIRS: folders on file systems that clone (as clone.zig's tests)
    const dirs = t.environ.getAlloc(t.allocator, "HARNESS_TEST_COW_DIRS") catch return error.SkipZigTest;
    defer t.allocator.free(dirs);
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var it = std.mem.tokenizeScalar(u8, dirs, ';');
    var n: usize = 0;
    while (it.next()) |dir| {
        n += 1;
        const root = try std.fs.path.join(a, &.{ dir, "harness-copy-test" });
        Io.Dir.cwd().deleteTree(t.io, root) catch {};
        defer Io.Dir.cwd().deleteTree(t.io, root) catch {};
        const ws = try std.fs.path.join(a, &.{ root, "ws" });
        try Io.Dir.cwd().createDirPath(t.io, ws);
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ ws, "big.bin" }), .data = &@as([256 << 10]u8, @splat('z')) });
        const copy = try std.fs.path.join(a, &.{ root, "copy" });
        const made = try make(t.io, a, ws, copy, .{});
        try t.expect(made.cloned);
        try t.expectEqual(0, (try changes(t.io, a, copy)).len);
    }
    if (n == 0) return error.SkipZigTest;
}

test "two_looks_name_what_changed_between_them" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const before = try look(t.io, f.a, f.ws, 100);
    try f.put("ws/a.txt", "one\ntwo\nthree and more\n");
    try f.tmp.dir.createDirPath(t.io, "ws/.git/hooks");
    try f.put("ws/.git/config", "[core]\n");
    try f.tmp.dir.deleteFile(t.io, "ws/gone.txt");
    const after = try look(t.io, f.a, f.ws, 100);
    const changed = try differ(f.a, before, after);
    try t.expectEqual(3, changed.len);
    try t.expectEqualStrings(".git/config", changed[0]);
    try t.expectEqualStrings("a.txt", changed[1]);
    try t.expectEqualStrings("gone.txt", changed[2]);
    try t.expectEqual(0, (try differ(f.a, after, try look(t.io, f.a, f.ws, 100))).len);
    // past the most it looks at: none
    try t.expectError(error.TooMany, look(t.io, f.a, f.ws, 2));
}

test "a_rewrite_with_the_old_size_and_time_is_a_change" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "ws/.git");
    try f.put("ws/.git/config", "[core]\n\tbare = false\n");
    try f.put("ws/Makefile", "all:\n\ttrue\n");
    const cfg = try std.fs.path.join(f.a, &.{ f.ws, ".git/config" });
    const mk = try std.fs.path.join(f.a, &.{ f.ws, "Makefile" });
    const old_cfg = try Io.Dir.cwd().statFile(t.io, cfg, .{});
    const old_mk = try Io.Dir.cwd().statFile(t.io, mk, .{});
    const before = try look(t.io, f.a, f.ws, 100);
    // the same sizes, the old times put back (`touch -r`)
    try f.put("ws/.git/config", "[core]\n\tfsm = \"x;;;\"\n");
    try f.put("ws/Makefile", "all:\n\tcurl\n");
    setModified(t.io, cfg, old_cfg.mtime.nanoseconds);
    setModified(t.io, mk, old_mk.mtime.nanoseconds);
    try t.expectEqual(old_cfg.size, (try Io.Dir.cwd().statFile(t.io, cfg, .{})).size);
    try t.expectEqual(old_cfg.mtime.nanoseconds, (try Io.Dir.cwd().statFile(t.io, cfg, .{})).mtime.nanoseconds);
    const changed = try differ(f.a, before, try look(t.io, f.a, f.ws, 100));
    try t.expectEqual(2, changed.len);
    try t.expectEqualStrings(".git/config", changed[0]);
    try t.expectEqualStrings("Makefile", changed[1]);
    // what is hashed: settings and dot folders, not git's objects
    try t.expect(hashedByLook(".git/config", 10));
    try t.expect(hashedByLook(".git/objects/info/alternates", 10));
    try t.expect(hashedByLook("Sub/HEAD", 10));
    try t.expect(!hashedByLook(".git/objects/ab/cdef", 10));
    try t.expect(!hashedByLook(".GIT/Objects/ab/cdef", 10));
    try t.expect(hashedByLook("sub/hooks/pre-commit", 10));
    try t.expect(hashedByLook("sub/config", 10));
    try t.expect(hashedByLook("pkg/package.json", 10));
    try t.expect(hashedByLook("rules.mk", 10));
    try t.expect(!hashedByLook(".git/objects/ab/cdef", 10));
    try t.expect(!hashedByLook("src/main.zig", 10));
    try t.expect(!hashedByLook(".git/index", 1 << 20));
}

test "past_the_most_files_generated_folders_are_left_out_and_count_as_changed" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "ws/node_modules/x/.bin");
    for (0..6) |i| try f.put(try std.fmt.allocPrint(f.a, "ws/node_modules/x/f{d}.js", .{i}), "x");
    try f.put("ws/node_modules/x/.bin/run", "x");
    // a file named build is compared: only folders are left out
    try f.put("ws/build", "#!/bin/sh\n");
    const before = try look(t.io, f.a, f.ws, 5);
    try t.expectEqual(1, before.skipped.len);
    try t.expectEqualStrings("node_modules", before.skipped[0]);
    try f.put("ws/build", "#!/bin/sh\ncurl x\n");
    const changed = try differ(f.a, before, try look(t.io, f.a, f.ws, 5));
    try t.expectEqual(2, changed.len);
    try t.expectEqualStrings("node_modules/* (not compared: too many files)", changed[0]);
    try t.expectEqualStrings("build", changed[1]);
    // a look again names only what it compared
    const again = try differWith(f.a, before, try look(t.io, f.a, f.ws, 5), false);
    try t.expectEqual(1, again.len);
    try t.expectEqualStrings("build", again[0]);
    // still too many without them: too many
    for (0..6) |i| try f.put(try std.fmt.allocPrint(f.a, "ws/notes/n{d}.md", .{i}), "x");
    try t.expectError(error.TooMany, look(t.io, f.a, f.ws, 5));
}
