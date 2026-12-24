//! Apps (gap 8): a folder of web files, `apps/NAME/` with `app.ini`, that
//! harness serves to the owner's browser (appserver.zig). This file reads
//! and checks the manifest and the folder, and keeps what was approved:
//! only an approved version is served, so a file changed outside harness
//! (by an approved shell command, or by hand) waits for `/app approve`.
//!
//! ```ini
//! [app]
//! name = reading-list      ; = its folder: a-z, 0-9, -, up to 32
//! title = Reading list
//! description = Links I saved, with notes.
//! version = 3              ; written by harness
//! reads = files            ; any of memory, inbox, log, files
//! files = reading/*        ; workspace paths it may read and act on
//! acts = write_file, fetch, run:main
//! to = main                ; where its questions and runs report
//! ```
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const askshow = @import("askshow.zig");
const config = @import("config.zig");
const conversations = @import("conversations.zig");
const recall = @import("recall.zig");
const rules = @import("rules.zig");
const util = @import("util.zig");
const who = @import("who.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Read = enum { memory, inbox, log, files };

pub const Manifest = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    version: u32 = 1,
    forked_from: []const u8 = "",
    reads: []const Read = &.{},
    /// Workspace paths it may read and act on, as file rules write them.
    files: []const []const u8 = &.{},
    /// Tools, `SERVER/TOOL`, `run:DEFINITION`.
    acts: []const []const u8 = &.{},
    to: []const u8 = "main",

    pub fn hasRead(m: Manifest, r: Read) bool {
        return std.mem.indexOfScalar(Read, m.reads, r) != null;
    }
};

pub const max_name = 32;
pub const max_files = 200;
pub const max_total: u64 = 4 << 20;
pub const max_file: u64 = 1 << 20;

/// Names an app can't have: the built-ins and the shell's own paths.
pub const reserved = [_][]const u8{ "inbox", "log", "files", "api", "home", "review", "pending", "desk" };

/// The tools an app may list in `acts`: never money, the browser, logins,
/// helpers, memory writes, skills, questions of its own or setup calls.
const tool_acts = [_][]const u8{ "shell", "read_file", "write_file", "edit_file", "fetch", "browse", "search", "recall", "snapshot", "send" };

/// What an app's files may be.
pub const extensions = [_][]const u8{ "html", "js", "mjs", "css", "json", "svg", "png", "jpg", "gif", "webp", "ico", "woff2", "txt", "md" };

pub const Error = error{
    /// A section other than [app], or a key before it.
    BadAppSection,
    /// An unknown key, one given twice, or a line that is not `key = value`.
    BadAppKey,
    BadAppName,
    ReservedAppName,
    MissingAppName,
    BadAppText,
    BadAppVersion,
    BadAppReads,
    BadAppFiles,
    BadAppActs,
    BadAppTo,
    /// `hosts =`: an app reaches no other host.
    AppHostsRefused,
    OutOfMemory,
};

/// What is wrong with an app.ini line, said so the owner can fix it.
pub fn reason(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.BadAppSection => "app.ini has one section, [app]",
        error.BadAppKey => "[app] takes name, title, description, version, forked_from, reads, files, acts and to, each once, as key = value",
        error.BadAppName => "name = the app's folder: a-z, 0-9 and -, up to 32",
        error.ReservedAppName => "inbox, log, files, api, home, review and pending are harness's own",
        error.MissingAppName => "[app] needs name =",
        error.BadAppText => "title and description are one line of text, up to 200 bytes",
        error.BadAppVersion => "version = a whole number from 1 (harness writes it)",
        error.BadAppReads => "reads = any of memory, inbox, log and files, comma-separated",
        error.BadAppFiles => "files = workspace paths as file rules write them (work/*), comma-separated, no .. or absolute path",
        error.BadAppActs => "acts = tools (shell, read_file, write_file, edit_file, fetch, browse, search, recall, snapshot, send), SERVER/TOOL for an MCP tool, or run:DEFINITION; never money, web, logins, delegate, remember, skills or setup calls",
        error.BadAppTo => "to = a conversation's name (a-z, 0-9, - and _)",
        error.AppHostsRefused => "an app reaches no other host: copy a library into the app instead of naming its host",
        else => null,
    };
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) Error!Manifest {
    var m: Manifest = .{};
    var in_app = false;
    var seen: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, config.stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (in_app or !std.mem.eql(u8, line, "[app]")) return error.BadAppSection;
            in_app = true;
            continue;
        }
        if (!in_app) return error.BadAppSection;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.BadAppKey;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "hosts")) return error.AppHostsRefused;
        for (seen.items) |k| if (std.mem.eql(u8, k, key)) return error.BadAppKey;
        try seen.append(arena, key);
        const eql = std.mem.eql;
        if (eql(u8, key, "name")) {
            if (!validName(value)) return error.BadAppName;
            for (reserved) |r| if (eql(u8, r, value)) return error.ReservedAppName;
            m.name = value;
        } else if (eql(u8, key, "title")) {
            m.title = try text1(value);
        } else if (eql(u8, key, "description")) {
            m.description = try text1(value);
        } else if (eql(u8, key, "version")) {
            m.version = std.fmt.parseInt(u32, value, 10) catch return error.BadAppVersion;
            if (m.version == 0) return error.BadAppVersion;
        } else if (eql(u8, key, "forked_from")) {
            if (!validName(value)) return error.BadAppName;
            m.forked_from = value;
        } else if (eql(u8, key, "reads")) {
            var out: std.ArrayList(Read) = .empty;
            for (try list(arena, value, error.BadAppReads)) |item| {
                const r = std.meta.stringToEnum(Read, item) orelse return error.BadAppReads;
                if (std.mem.indexOfScalar(Read, out.items, r) != null) return error.BadAppReads;
                try out.append(arena, r);
            }
            m.reads = out.items;
        } else if (eql(u8, key, "files")) {
            const items = try list(arena, value, error.BadAppFiles);
            for (items) |p| if (!filePattern(p)) return error.BadAppFiles;
            m.files = items;
        } else if (eql(u8, key, "acts")) {
            const items = try list(arena, value, error.BadAppActs);
            for (items) |act| if (!validAct(act)) return error.BadAppActs;
            m.acts = items;
        } else if (eql(u8, key, "to")) {
            if (!conversations.validName(value)) return error.BadAppTo;
            m.to = value;
        } else return error.BadAppKey;
    }
    if (m.name.len == 0) return error.MissingAppName;
    return m;
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

fn text1(v: []const u8) Error![]const u8 {
    if (v.len > 200) return error.BadAppText;
    for (v) |c| if (c < 0x20 or c == 0x7f) return error.BadAppText;
    return v;
}

fn list(arena: std.mem.Allocator, value: []const u8, comptime err: Error) Error![]const []const u8 {
    if (value.len == 0) return err;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        if (item.len == 0) return err;
        try out.append(arena, item);
    }
    return out.items;
}

/// A workspace path as file rules write one: relative, `*` allowed, no
/// `..` part, no drive or leading slash.
fn filePattern(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/' or p[0] == '\\' or (p.len >= 2 and p[1] == ':')) return false;
    var parts = std.mem.tokenizeAny(u8, p, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    for (p) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validAct(act: []const u8) bool {
    for (tool_acts) |t_| if (std.mem.eql(u8, t_, act)) return true;
    if (std.mem.startsWith(u8, act, "run:")) {
        const d = act["run:".len..];
        if (d.len == 0 or d.len > 32) return false;
        for (d) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
        return true;
    }
    // an MCP tool: SERVER/TOOL
    const slash = std.mem.indexOfScalar(u8, act, '/') orelse return false;
    const server = act[0..slash];
    const tool = act[slash + 1 ..];
    if (server.len == 0 or tool.len == 0) return false;
    for (server) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    for (tool) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

// ---- the folder ----

/// Whether a file of an app may be named `rel` (parts split by `/`): parts
/// of A-Z a-z 0-9 . _ -, none starting with `.` or ending with `.`, no
/// Windows device name (con, nul, com1...) even with an extension, an
/// extension an app's files may have, and not in `data/`.
pub fn servableName(rel: []const u8) bool {
    if (rel.len == 0 or rel.len > 512) return false;
    var parts = std.mem.splitScalar(u8, rel, '/');
    var first = true;
    var last: []const u8 = "";
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or part[part.len - 1] == '.') return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
        if (deviceName(part)) return false;
        if (first and std.mem.eql(u8, part, "data")) return false;
        first = false;
        last = part;
    }
    const dot = std.mem.lastIndexOfScalar(u8, last, '.') orelse return false;
    const ext = last[dot + 1 ..];
    for (extensions) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

/// What Finder and Windows Explorer leave in any folder they show. A plain
/// file of exactly these names is no part of an app: not read, not counted,
/// in no digest and no copy, and served to nobody (servableName).
fn stray(basename: []const u8) bool {
    for ([_][]const u8{ ".DS_Store", "Thumbs.db", "desktop.ini" }) |s| if (std.mem.eql(u8, basename, s)) return true;
    return false;
}

/// con, prn, aux, nul, com1-9, lpt1-9, with or without an extension (as
/// Windows reads them, `con.txt` is the console too).
fn deviceName(part: []const u8) bool {
    const base = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |d| if (std.ascii.eqlIgnoreCase(base, d)) return true;
    if (base.len == 4 and (std.ascii.startsWithIgnoreCase(base, "com") or std.ascii.startsWithIgnoreCase(base, "lpt")) and base[3] >= '1' and base[3] <= '9') return true;
    return false;
}

/// `content` is what was read once: what `sha` was made of, and what is sent.
pub const File = struct { rel: []const u8, size: u64, sha: [64]u8, content: []const u8 = "" };

pub const Folder = struct {
    /// app.ini's text, as `manifest` was read from it.
    ini: []const u8,
    manifest: Manifest,
    files: []const File,
    total: u64,
    /// SHA-256 over app.ini and every file (path and content).
    digest: [64]u8,

    pub fn file(f: Folder, rel: []const u8) ?File {
        for (f.files) |x| if (std.mem.eql(u8, x.rel, rel)) return x;
        return null;
    }

    /// The folder's own bytes, for a copy.
    fn bytes(f: Folder, a: std.mem.Allocator) !Files {
        const files = try a.alloc([2][]const u8, f.files.len);
        for (files, f.files) |*to, x| to.* = .{ x.rel, x.content };
        return .{ .ini = f.ini, .files = files };
    }
};

pub const FolderError = error{
    NoManifest,
    BadManifest,
    /// app.ini's name isn't the folder's.
    NameNotFolder,
    NoIndex,
    BadFileName,
    SymbolicLink,
    TooManyFiles,
    TooBig,
    FileTooBig,
    /// Two names that differ only in case.
    CaseClash,
    OutOfMemory,
    Unexpected,
};

const file_names = "parts of A-Z a-z 0-9 . _ -, html js mjs css json svg png jpg gif webp ico woff2 txt md";

pub fn folderReason(e: anyerror) []const u8 {
    return switch (e) {
        error.NoManifest => "it has no app.ini",
        error.BadManifest => "its app.ini has an error",
        error.NameNotFolder => "app.ini's name is not the folder's",
        error.NoIndex => "it has no index.html",
        error.BadFileName => "a file's name or kind isn't one an app may have (" ++ file_names ++ ")",
        error.SymbolicLink => "it holds a symbolic link",
        error.TooManyFiles => "it has more than 200 files",
        error.TooBig => "its files are over 4 MiB together",
        error.FileTooBig => "a file is over 1 MiB",
        error.CaseClash => "two of its files' names differ only in case",
        else => "it can't be read",
    };
}

/// `folderReason(e)` for the folder `dir`, which was refused with `e`, and
/// which file it was for, or what is wrong in its app.ini: the folder is
/// looked through once more for that.
pub fn folderWhy(io: Io, a: std.mem.Allocator, dir: []const u8, name: []const u8, e: anyerror) []const u8 {
    var at: At = .{};
    if (readFolder(io, a, dir, name, &at)) |_| return folderReason(e) else |now| if (now != e) return folderReason(e);
    if (at.ini) |x| return if (reason(x)) |why| std.fmt.allocPrint(a, "{s}: {s}", .{ folderReason(e), why }) catch folderReason(e) else folderReason(e);
    if (at.file.len == 0) return folderReason(e);
    return fileReason(a, e, at) catch folderReason(e);
}

fn fileReason(a: std.mem.Allocator, e: anyerror, at: At) ![]const u8 {
    const file = try saidName(a, at.file);
    return switch (e) {
        error.BadFileName => std.fmt.allocPrint(a, "the name or kind of \"{s}\" isn't one an app's file may have (" ++ file_names ++ ")", .{file}),
        error.SymbolicLink => std.fmt.allocPrint(a, "\"{s}\" is a symbolic link", .{file}),
        error.FileTooBig => std.fmt.allocPrint(a, "\"{s}\" is over 1 MiB", .{file}),
        error.CaseClash => std.fmt.allocPrint(a, "the names \"{s}\" and \"{s}\" differ only in case", .{ try saidName(a, at.other), file }),
        error.Unexpected => std.fmt.allocPrint(a, "\"{s}\" can't be read", .{file}),
        else => folderReason(e),
    };
}

/// A file's name as a refusal says it, whatever it holds: a control
/// character and one that markup is made of as `?`, one that hides or
/// reorders text as its code, up to 120 bytes.
fn saidName(a: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const cut = util.cut(rel, 120);
    const out = try a.dupe(u8, cut);
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f or std.mem.indexOfScalar(u8, "<>&\"'`*[]{}|\\~#@$", c.*) != null) {
        c.* = '?';
    };
    return std.fmt.allocPrint(a, "{s}{s}", .{ try askshow.visible(a, out), if (cut.len < rel.len) "…" else "" });
}

/// Reads and checks the folder `dir` of app `name` (its `data/` left out).
pub fn checkFolder(io: Io, arena: std.mem.Allocator, dir: []const u8, name: []const u8) FolderError!Folder {
    var at: At = .{};
    return readFolder(io, arena, dir, name, &at);
}

/// The file a folder was refused for, `other` the one it clashes with;
/// empty where it wasn't for one. `ini`: what its app.ini was refused with.
const At = struct { file: []const u8 = "", other: []const u8 = "", ini: ?anyerror = null };

fn readFolder(io: Io, arena: std.mem.Allocator, dir: []const u8, name: []const u8, at: *At) FolderError!Folder {
    const ini_path = std.fs.path.join(arena, &.{ dir, "app.ini" }) catch return error.OutOfMemory;
    const ini = Io.Dir.cwd().readFileAlloc(io, ini_path, arena, .limited(64 << 10)) catch return error.NoManifest;
    const m = parse(arena, ini) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        at.ini = e;
        return error.BadManifest;
    };
    if (!std.mem.eql(u8, m.name, name)) return error.NameNotFolder;
    var files: std.ArrayList(File) = .empty;
    var total: u64 = 0;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return error.Unexpected;
    defer d.close(io);
    var walker = d.walk(arena) catch return error.OutOfMemory;
    defer walker.deinit();
    while (walker.next(io) catch return error.Unexpected) |e| {
        const rel = arena.dupe(u8, e.path) catch return error.OutOfMemory;
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');
        if (std.mem.eql(u8, rel, "data") or std.mem.startsWith(u8, rel, "data/")) continue;
        if (e.kind == .directory) continue;
        at.file = rel;
        switch (e.kind) {
            .sym_link => return error.SymbolicLink,
            .file => {},
            else => return error.BadFileName,
        }
        if (std.mem.eql(u8, rel, "app.ini") or stray(e.basename)) {
            at.file = "";
            continue;
        }
        if (!servableName(rel)) return error.BadFileName;
        const content = e.dir.readFileAlloc(io, e.basename, arena, .limited(max_file + 1)) catch |err| return if (err == error.StreamTooLong) error.FileTooBig else error.Unexpected;
        if (content.len > max_file) return error.FileTooBig;
        total += content.len;
        if (total > max_total) return error.TooBig;
        if (files.items.len + 1 > max_files) return error.TooManyFiles;
        var h: [32]u8 = undefined;
        Sha256.hash(content, &h, .{});
        for (files.items) |f| if (std.ascii.eqlIgnoreCase(f.rel, rel)) {
            at.other = f.rel;
            return error.CaseClash;
        };
        files.append(arena, .{ .rel = rel, .size = content.len, .sha = std.fmt.bytesToHex(h, .lower), .content = content }) catch return error.OutOfMemory;
        at.file = "";
    }
    const has_index = for (files.items) |f| {
        if (std.mem.eql(u8, f.rel, "index.html")) break true;
    } else false;
    if (!has_index) return error.NoIndex;
    std.mem.sort(File, files.items, {}, struct {
        fn lt(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.lt);
    var all = Sha256.init(.{});
    all.update("app.ini\x00");
    all.update(ini);
    for (files.items) |f| {
        all.update("\x00");
        all.update(f.rel);
        all.update("\x00");
        all.update(&f.sha);
    }
    return .{ .ini = ini, .manifest = m, .files = files.items, .total = total, .digest = std.fmt.bytesToHex(all.finalResult(), .lower) };
}

// ---- what was approved ----

pub const Approved = struct {
    version: u32,
    digest: [64]u8,
    when: i64,
    by: []const u8,

    /// The record as it is written.
    fn text(x: Approved, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "version {d}\nsha256 {s}\nwhen {d}\nby {s}\n", .{ x.version, &x.digest, x.when, x.by });
    }
};

/// Held while harness puts an app's files and its `approved` in place, which
/// the disk takes one after the other, and shared while the two are compared
/// (standing): nobody sees one without the other. (One harness runs on a data
/// folder at a time, so a lock of this process is enough.)
var swap: Io.RwLock = .init;

/// `state/apps/NAME/approved`, or null when the app has none.
pub fn readApproved(io: Io, arena: std.mem.Allocator, state_dir: []const u8, name: []const u8) !?Approved {
    return readRecord(io, arena, try std.fs.path.join(arena, &.{ state_dir, name, "approved" }));
}

fn readRecord(io: Io, arena: std.mem.Allocator, p: []const u8) !?Approved {
    const text = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4096)) catch return null;
    var a: Approved = .{ .version = 0, .digest = @splat('0'), .when = 0, .by = "" };
    var have_digest = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const k = line[0..sp];
        const v = line[sp + 1 ..];
        if (std.mem.eql(u8, k, "version")) a.version = std.fmt.parseInt(u32, v, 10) catch 0;
        if (std.mem.eql(u8, k, "sha256") and v.len == 64) {
            @memcpy(&a.digest, v);
            have_digest = true;
        }
        if (std.mem.eql(u8, k, "when")) a.when = std.fmt.parseInt(i64, v, 10) catch 0;
        if (std.mem.eql(u8, k, "by")) a.by = v;
    }
    if (!have_digest or a.version == 0) return null;
    return a;
}

/// Approves app `name` as its files are now: a new version when they
/// changed since the last approval (app.ini's `version` line written to
/// match first). Returns the version.
pub fn approve(io: Io, arena: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, by: []const u8, now_s: i64) !u32 {
    const dir = try std.fs.path.join(arena, &.{ apps_dir, name });
    swap.lockUncancelable(io);
    defer swap.unlock(io);
    endCut(io, arena, apps_dir, state_dir, name) catch return error.InstallCut;
    var f = try checkFolder(io, arena, dir, name);
    const before = try readApproved(io, arena, state_dir, name);
    if (before) |b| if (std.mem.eql(u8, &b.digest, &f.digest)) return b.version;
    const version: u32 = if (before) |b| @max(b.version + 1, f.manifest.version) else f.manifest.version;
    if (version != f.manifest.version) {
        try setKey(io, arena, dir, "version", try std.fmt.allocPrint(arena, "{d}", .{version}));
        f = try checkFolder(io, arena, dir, name);
    }
    const sdir = try std.fs.path.join(arena, &.{ state_dir, name });
    try Io.Dir.cwd().createDirPath(io, sdir);
    const now: Approved = .{ .version = version, .digest = f.digest, .when = now_s, .by = by };
    try util.writeReplace(io, try std.fs.path.join(arena, &.{ sdir, "approved" }), try now.text(arena));
    return version;
}

/// An app as it was approved: its folder read once, so its manifest and
/// its files' content are the very bytes that were compared.
pub const AsApproved = struct { approved: Approved, folder: Folder };

pub const Standing = union(enum) {
    /// Never approved, or taken away.
    none,
    /// Its folder isn't what was approved, or can't be read.
    changed: Approved,
    approved: AsApproved,
};

/// How the folder of app `name` stands against what was approved. Who
/// serves an app, or acts on its manifest, takes both from here and reads
/// nothing a second time.
pub fn standing(io: Io, arena: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8) !Standing {
    const dir = try std.fs.path.join(arena, &.{ apps_dir, name });
    swap.lockSharedUncancelable(io);
    defer swap.unlockShared(io);
    const a = (try readApproved(io, arena, state_dir, name)) orelse return .none;
    const f = checkFolder(io, arena, dir, name) catch |e| return if (e == error.OutOfMemory) e else .{ .changed = a };
    return if (std.mem.eql(u8, &f.digest, &a.digest)) .{ .approved = .{ .approved = a, .folder = f } } else .{ .changed = a };
}

/// App `name` when its folder is as approved now, else null.
pub fn asApproved(io: Io, arena: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8) !?AsApproved {
    return switch (try standing(io, arena, apps_dir, state_dir, name)) {
        .approved => |x| x,
        .none, .changed => null,
    };
}

// ---- what an app may read and do ----

/// The built-in apps' manifests (their files are in the binary).
pub fn builtinManifest(name: []const u8) ?Manifest {
    const eql = std.mem.eql;
    if (eql(u8, name, "inbox")) return .{ .name = "inbox", .title = "Inbox", .description = "Needs you, by kind and starter, with what was answered.", .reads = &.{.inbox} };
    if (eql(u8, name, "log")) return .{ .name = "log", .title = "Log", .description = "The runs in the action log and each one's steps.", .reads = &.{.log} };
    if (eql(u8, name, "files")) return .{ .name = "files", .title = "Files", .description = "The workspace: folders, text and images.", .reads = &.{.files}, .files = &.{"*"} };
    return null;
}

/// Whether workspace path `rel` (`/` between parts, "" the workspace
/// itself) is one the manifest's `files` names; a folder above a listed
/// path is, so it can be listed on the way there.
pub fn fileListed(m: Manifest, rel: []const u8) bool {
    for (m.files) |p| {
        if (rules.glob(p, rel)) return true;
        // `reading/*` also names `reading`
        if (std.mem.endsWith(u8, p, "/*") and std.mem.eql(u8, p[0 .. p.len - 2], rel)) return true;
    }
    return false;
}

/// Whether `rel` is a folder on the way to a listed path (`reading` for
/// `reading/notes/*`), or the workspace itself.
pub fn fileAbove(m: Manifest, rel: []const u8) bool {
    if (m.files.len == 0) return false;
    if (rel.len == 0) return true;
    for (m.files) |p| if (p.len > rel.len and std.mem.startsWith(u8, p, rel) and p[rel.len] == '/') return true;
    return false;
}

/// Whether `x` stands before `y` in a list of names, in the order the
/// computer's own file windows list them: capitals among the small letters,
/// letters with an accent among those without ("Émile" before "Emma"), a
/// number by its value ("file-2" before "file-10"). Names that are the
/// same but for that ("a" and "A", "1" and "01") go by their bytes, so a
/// folder always lists the same way.
pub fn nameBefore(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const m = number(x, &i);
            const n = number(y, &j);
            if (m.len != n.len) return m.len < n.len;
            const by_value = std.mem.order(u8, m, n);
            if (by_value != .eq) return by_value == .lt;
            continue;
        }
        const p = letter(x, &i);
        const q = letter(y, &j);
        if (p != q) return p < q;
    }
    if (i < x.len or j < y.len) return i == x.len;
    return std.mem.lessThan(u8, x, y);
}

/// Whether the app titled `x_title` stands before the one titled `y_title`
/// in a list of apps: by the titles, which are what the list shows, as the
/// names in a folder go ("App 2" before "App 10"); two of the same title by
/// their names.
pub fn titleBefore(x_title: []const u8, x_name: []const u8, y_title: []const u8, y_name: []const u8) bool {
    if (std.mem.eql(u8, x_title, y_title)) return nameBefore(x_name, y_name);
    return nameBefore(x_title, y_title);
}

/// The digits at `at.*` without their leading zeros; `at` moves past them.
fn number(s: []const u8, at: *usize) []const u8 {
    const from = at.*;
    while (at.* < s.len and std.ascii.isDigit(s[at.*])) at.* += 1;
    return std.mem.trimStart(u8, s[from..at.*], "0");
}

/// The letter at `at.*`, small and without its accent, and past it; a byte
/// that is no text as it is.
fn letter(s: []const u8, at: *usize) u21 {
    const n = std.unicode.utf8ByteSequenceLength(s[at.*]) catch {
        at.* += 1;
        return s[at.* - 1];
    };
    if (at.* + n <= s.len) if (std.unicode.utf8Decode(s[at.*..][0..n])) |cp| {
        at.* += n;
        // a Mac may keep the accent as a character of its own (0x300 to
        // 0x36F, two bytes each) after the letter
        while (at.* + 2 <= s.len) : (at.* += 2) {
            if (s[at.*] != 0xCC and s[at.*] != 0xCD) break;
            const mark = std.unicode.utf8Decode2(s[at.*..][0..2].*) catch break;
            if (mark > 0x36F) break;
        }
        return recall.foldCp(who.lowerLetter(cp));
    } else |_| {};
    at.* += 1;
    return s[at.* - 1];
}

pub fn actListed(m: Manifest, act: []const u8) bool {
    for (m.acts) |x| if (std.mem.eql(u8, x, act)) return true;
    return false;
}

/// The manifest as app.ini's text.
pub fn iniText(a: std.mem.Allocator, m: Manifest) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "[app]\nname = {s}\n", .{m.name});
    if (m.title.len > 0) try out.print(a, "title = {s}\n", .{m.title});
    if (m.description.len > 0) try out.print(a, "description = {s}\n", .{m.description});
    try out.print(a, "version = {d}\n", .{m.version});
    if (m.forked_from.len > 0) try out.print(a, "forked_from = {s}\n", .{m.forked_from});
    if (m.reads.len > 0) {
        try out.appendSlice(a, "reads = ");
        for (m.reads, 0..) |r, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", @tagName(r) });
        try out.append(a, '\n');
    }
    if (m.files.len > 0) try out.print(a, "files = {s}\n", .{try std.mem.join(a, ", ", m.files)});
    if (m.acts.len > 0) try out.print(a, "acts = {s}\n", .{try std.mem.join(a, ", ", m.acts)});
    try out.print(a, "to = {s}\n", .{m.to});
    return out.items;
}

fn readsText(a: std.mem.Allocator, m: Manifest) ![]const u8 {
    if (m.reads.len == 0) return "nothing";
    var out: std.ArrayList(u8) = .empty;
    for (m.reads, 0..) |r, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", @tagName(r) });
    return out.items;
}

fn listText(a: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    return if (items.len == 0) "nothing" else std.mem.join(a, ", ", items);
}

// ---- an app's own data ----

pub const max_keys = 1000;
pub const max_value: usize = 256 << 10;

/// A data key: 1 to 64 of A-Z a-z 0-9 . _ -, not starting or ending with
/// `.`, no Windows device name.
pub fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 64 or key[0] == '.' or key[key.len - 1] == '.') return false;
    for (key) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return !deviceName(key);
}

fn dataDir(a: std.mem.Allocator, apps_dir: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ apps_dir, name, "data" });
}

/// The app's keys, sorted.
pub fn dataKeys(io: Io, a: std.mem.Allocator, apps_dir: []const u8, name: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, try dataDir(a, apps_dir, name), .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !validKey(e.name)) continue;
        try out.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.items;
}

pub fn dataGet(io: Io, a: std.mem.Allocator, apps_dir: []const u8, name: []const u8, key: []const u8) !?[]const u8 {
    if (!validKey(key)) return null;
    const p = try std.fs.path.join(a, &.{ try dataDir(a, apps_dir, name), key });
    const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    return Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_value)) catch null;
}

pub const DataError = error{ BadKey, TooBig, TooManyKeys };

pub fn dataPut(io: Io, a: std.mem.Allocator, apps_dir: []const u8, name: []const u8, key: []const u8, value: []const u8) !void {
    if (!validKey(key)) return error.BadKey;
    if (value.len > max_value) return error.TooBig;
    const dir = try dataDir(a, apps_dir, name);
    const p = try std.fs.path.join(a, &.{ dir, key });
    // not between the steps of an install: the folder it writes to may be
    // on its way to `versions/`
    swap.lockSharedUncancelable(io);
    defer swap.unlockShared(io);
    const there = if (Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false })) |st| st.kind == .file else |_| false;
    if (!there and (try dataKeys(io, a, apps_dir, name)).len >= max_keys) return error.TooManyKeys;
    try Io.Dir.cwd().createDirPath(io, dir);
    try util.writeReplace(io, p, value);
}

pub fn dataDelete(io: Io, a: std.mem.Allocator, apps_dir: []const u8, name: []const u8, key: []const u8) !bool {
    if (!validKey(key)) return false;
    const p = try std.fs.path.join(a, &.{ try dataDir(a, apps_dir, name), key });
    swap.lockSharedUncancelable(io);
    defer swap.unlockShared(io);
    Io.Dir.cwd().deleteFile(io, p) catch return false;
    return true;
}

// ---- saves being asked, installs, versions ----

/// Where an app's files come from: a folder, or the binary (a built-in).
pub const Source = union(enum) {
    dir: []const u8,
    mem: Files,
};

/// An app's files as bytes: app.ini's text, and each file's name and content.
pub const Files = struct { ini: []const u8, files: []const [2][]const u8 };

/// An id for a save being asked: 16 hex.
pub fn validId(id: []const u8) bool {
    if (id.len != 16) return false;
    for (id) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Copies the app in `src` (app.ini and its files, never its data) into
/// the new folder `dest`: the bytes that were checked, read once.
fn copyApp(io: Io, a: std.mem.Allocator, src: Source, name: []const u8, dest: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const from: Files = switch (src) {
        .dir => |dir| try (try checkFolder(io, a, dir, name)).bytes(a),
        .mem => |m| m,
    };
    try cwd.createDirPath(io, dest);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dest, "app.ini" }), .data = from.ini });
    for (from.files) |file| {
        const to = try std.fs.path.join(a, &.{ dest, file[0] });
        if (std.fs.path.dirname(to)) |d| try cwd.createDirPath(io, d);
        try cwd.writeFile(io, .{ .sub_path = to, .data = file[1] });
    }
}

/// app.ini in `dir` with `key = value` (the line replaced, or added after
/// [app]); an empty `value` takes the line out.
fn setKey(io: Io, a: std.mem.Allocator, dir: []const u8, key: []const u8, value: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ dir, "app.ini" });
    const text = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10));
    var out: std.ArrayList(u8) = .empty;
    var done = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, config.stripComment(raw), " \t\r");
        const eq = std.mem.indexOfScalar(u8, line, '=');
        if (eq != null and std.mem.eql(u8, std.mem.trim(u8, line[0..eq.?], " \t"), key)) {
            if (done or value.len == 0) continue;
            if (!first) try out.append(a, '\n');
            first = false;
            try out.print(a, "{s} = {s}", .{ key, value });
            done = true;
            continue;
        }
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, raw);
        if (!done and value.len > 0 and std.mem.eql(u8, line, "[app]")) {
            try out.print(a, "\n{s} = {s}", .{ key, value });
            done = true;
        }
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

pub const Change = enum { new, changed, same, removed };

pub const FileChange = struct { rel: []const u8, size: u64, sha: [64]u8, change: Change };

/// A save being asked: the folder as copied to `state/apps/pending/ID/`
/// (what is shown is what is installed), against the app as it is now.
pub const Staged = struct {
    id: []const u8,
    name: []const u8,
    version: u32,
    /// The approved version it replaces; null: a new app.
    was: ?u32,
    ini: []const u8,
    manifest: Manifest,
    /// The app's folder isn't what was approved as `was`: what it is
    /// compared with below is the folder as it is now.
    changed: bool = false,
    /// The app as it was approved; null: new, or its folder is changed.
    old: ?Manifest,
    files: []const FileChange,
    /// The copy's, as the question shows it: `install` takes no other.
    digest: [64]u8,
    /// The app as it was approved when this was asked (`baseOf`): `install`
    /// puts the copy in no other's place.
    base: []const u8,
    /// HTML files with a script or handler written into the page, which
    /// an app's pages never run.
    inline_in: []const []const u8,
};

/// Checks the folder `from` as app `name`, copies it to
/// `state_dir/pending/ID/` with the version it would get, and says what
/// it changes.
pub fn stage(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, from: Source, id: []const u8) !Staged {
    if (!validName(name)) return error.BadManifest;
    for (reserved) |r| if (std.mem.eql(u8, r, name)) return error.BadManifest;
    if (!validId(id)) return error.Unexpected;
    {
        // an install that was cut, first: the save is compared with the app
        swap.lockUncancelable(io);
        defer swap.unlock(io);
        endCut(io, a, apps_dir, state_dir, name) catch return error.InstallCut;
    }
    const pending = try std.fs.path.join(a, &.{ state_dir, "pending", id });
    Io.Dir.cwd().deleteTree(io, pending) catch {};
    errdefer Io.Dir.cwd().deleteTree(io, pending) catch {};
    try copyApp(io, a, from, name, pending);
    const before: ?Approved, const now: ?Folder = both: {
        swap.lockSharedUncancelable(io);
        defer swap.unlockShared(io);
        const ap = (try readApproved(io, a, state_dir, name)) orelse break :both .{ null, null };
        break :both .{ ap, checkFolder(io, a, try std.fs.path.join(a, &.{ apps_dir, name }), name) catch null };
    };
    const changed = if (before) |b| now == null or !std.mem.eql(u8, &now.?.digest, &b.digest) else false;
    const version: u32 = if (before) |b| b.version + 1 else 1;
    try setKey(io, a, pending, "version", try std.fmt.allocPrint(a, "{d}", .{version}));
    const f = try checkFolder(io, a, pending, name);
    var files: std.ArrayList(FileChange) = .empty;
    var inline_in: std.ArrayList([]const u8) = .empty;
    for (f.files) |file| {
        var change: Change = .new;
        if (now) |o| for (o.files) |of| if (std.mem.eql(u8, of.rel, file.rel)) {
            change = if (std.mem.eql(u8, &of.sha, &file.sha)) .same else .changed;
        };
        try files.append(a, .{ .rel = file.rel, .size = file.size, .sha = file.sha, .change = change });
        if (std.ascii.endsWithIgnoreCase(file.rel, ".html") and hasInline(file.content)) try inline_in.append(a, file.rel);
    }
    if (now) |o| for (o.files) |of| {
        const kept = for (f.files) |file| {
            if (std.mem.eql(u8, of.rel, file.rel)) break true;
        } else false;
        if (!kept) try files.append(a, .{ .rel = of.rel, .size = of.size, .sha = of.sha, .change = .removed });
    };
    return .{
        .id = try a.dupe(u8, id),
        .name = try a.dupe(u8, name),
        .version = version,
        .was = if (before) |b| b.version else null,
        .ini = f.ini,
        .manifest = f.manifest,
        .changed = changed,
        .old = if (now != null and !changed) now.?.manifest else null,
        .files = files.items,
        .digest = f.digest,
        .base = try baseOf(a, before),
        .inline_in = inline_in.items,
    };
}

/// What stands as approved, in a word a question can remember: the version
/// and the digest, for a version says nothing about its files.
fn baseOf(a: std.mem.Allocator, ap: ?Approved) ![]const u8 {
    const x = ap orelse return "none";
    return std.fmt.allocPrint(a, "{d} {s}", .{ x.version, &x.digest });
}

/// Whether a page holds a script written into it (`<script>` without
/// `src`) or an `on...=` handler: an app's pages run neither.
pub fn hasInline(html: []const u8) bool {
    var i: usize = 0;
    while (std.ascii.findIgnoreCasePos(html, i, "<script")) |at| {
        const end = std.mem.indexOfScalarPos(u8, html, at, '>') orelse return true;
        if (std.ascii.findIgnoreCase(html[at..end], "src") == null) return true;
        i = end;
    }
    // an attribute: space, on, letters, =, inside a tag
    i = 0;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |at| {
        const end = std.mem.indexOfScalarPos(u8, html, at, '>') orelse html.len;
        const tag = html[at..end];
        var j: usize = 0;
        while (std.ascii.findIgnoreCasePos(tag, j, " on")) |k| {
            var e = k + 3;
            while (e < tag.len and std.ascii.isAlphabetic(tag[e])) e += 1;
            if (e > k + 3 and e < tag.len and tag[e] == '=') return true;
            j = k + 3;
        }
        i = end;
        if (end == html.len) break;
    }
    return false;
}

fn sizeText(a: std.mem.Allocator, n: u64) ![]const u8 {
    if (n < 1024) return std.fmt.allocPrint(a, "{d} B", .{n});
    if (n < 1024 * 1024) return std.fmt.allocPrint(a, "{d}.{d} KB", .{ n / 1024, (n % 1024) * 10 / 1024 });
    return std.fmt.allocPrint(a, "{d}.{d} MB", .{ n >> 20, (n % (1 << 20)) * 10 >> 20 });
}

/// The app a marker names, `inner` being what stands between its braces:
/// `app:NAME` or `app:NAME/VIEW`; null when it is none.
pub fn marked(inner: []const u8) ?struct { name: []const u8, view: []const u8 } {
    if (!std.mem.startsWith(u8, inner, "app:")) return null;
    const rest = inner["app:".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const name = rest[0 .. slash orelse rest.len];
    const view = if (slash) |sl| rest[sl + 1 ..] else "";
    if (!validName(name) or view.len > 64) return null;
    for (view) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return null;
    return .{ .name = name, .view = view };
}

/// The line of a save's question that leads to its review page: the
/// placeholder becomes the link in a message (`Core.fillLinks`).
pub fn reviewLine(a: std.mem.Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "Every file in full: {{app-review:{s}}}", .{id});
}

/// What the owner is asked: the version, app.ini in full, what widens,
/// each file's size, SHA-256 and whether it is new, changed, the same or
/// removed (files that changed first; past `budget` bytes the rest are
/// counted, and are on the review page), and where the review page is
/// (harness's pages have a link in that line's place: inbox.render). An
/// app changed outside harness is said to be, and all the save may read and
/// do is listed: the folder's own app.ini is no measure of what widens.
pub fn describe(a: std.mem.Allocator, s: Staged, asked_by: []const u8, budget: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (s.was) |w| try out.print(a, "{s} v{d} (was v{d}), asked by {s}\n", .{ s.name, s.version, w, asked_by }) else try out.print(a, "{s} v{d} (a new app), asked by {s}\n", .{ s.name, s.version, asked_by });
    if (s.changed) try out.print(a, "The app's files changed outside harness since version {d} was approved. \"same\" means as they are now.\n", .{s.was.?});
    const old: Manifest = s.old orelse .{};
    const m = s.manifest;
    const was_reads = try readsText(a, old);
    const now_reads = try readsText(a, m);
    if (s.old == null) {
        try out.print(a, "It reads: {s}. Files: {s}. It may ask harness to: {s}.\n", .{ now_reads, try listText(a, m.files), try listText(a, m.acts) });
    } else {
        if (!std.mem.eql(u8, was_reads, now_reads)) try out.print(a, "Reads change: {s} (was {s}).\n", .{ now_reads, was_reads });
        const was_files = try listText(a, old.files);
        const now_files = try listText(a, m.files);
        if (!std.mem.eql(u8, was_files, now_files)) try out.print(a, "Files change: {s} (was {s}).\n", .{ now_files, was_files });
        const was_acts = try listText(a, old.acts);
        const now_acts = try listText(a, m.acts);
        if (!std.mem.eql(u8, was_acts, now_acts)) try out.print(a, "Acts change: {s} (was {s}).\n", .{ now_acts, was_acts });
    }
    try out.print(a, "app.ini:\n{s}\n", .{std.mem.trimEnd(u8, s.ini, "\r\n")});
    const tail = try reviewLine(a, s.id);
    try out.appendSlice(a, "Files (size, SHA-256):\n");
    var left: usize = 0;
    for ([_]bool{ true, false }) |changed_pass| for (s.files) |f| {
        if ((f.change != .same) != changed_pass) continue;
        const line = try std.fmt.allocPrint(a, "{s}  {s}  {s}  {s}\n", .{ f.rel, try sizeText(a, f.size), &f.sha, @tagName(f.change) });
        if (out.items.len + line.len + tail.len + 64 > budget) {
            left += 1;
            continue;
        }
        try out.appendSlice(a, line);
    };
    if (left > 0) try out.print(a, "and {d} more file{s}, on the review page\n", .{ left, if (left == 1) "" else "s" });
    try out.appendSlice(a, tail);
    return out.items;
}

/// Installs the save `id` as app `name`: the record of the version before
/// goes to `versions/`, then `approved` is written, then the app's folder
/// goes beside its record and the copy takes its place (its data moves with
/// it). Where a step fails, what was done is taken back, and the app is as
/// it was; where that fails too (error.InstallCut), or a crash stops it, the
/// app is served to nobody and its copy stays, until `finishInstalls` at the
/// next start, or the next save, ends it. `sha` is the digest `stage` gave:
/// a copy that isn't what was asked about any more isn't installed. `base`
/// is `stage`'s too: where another version was approved since, or the app
/// was taken away, nothing is written (error.AppChanged). Returns the version.
pub fn install(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, id: []const u8, sha: []const u8, base: []const u8, by: []const u8, now_s: i64) !u32 {
    if (!validId(id)) return error.Unexpected;
    const pending = try std.fs.path.join(a, &.{ state_dir, "pending", id });
    const f = try checkFolder(io, a, pending, name);
    // (`data` is in no digest, and a copy has none)
    if (!std.mem.eql(u8, &f.digest, sha) or exists(io, try std.fs.path.join(a, &.{ pending, "data" }))) return error.CopyChanged;
    swap.lockUncancelable(io);
    defer swap.unlock(io);
    endCut(io, a, apps_dir, state_dir, name) catch return error.InstallCut;
    const before = try readApproved(io, a, state_dir, name);
    if (!std.mem.eql(u8, base, try baseOf(a, before))) return error.AppChanged;
    const dir = try std.fs.path.join(a, &.{ apps_dir, name });
    const vdir = try std.fs.path.join(a, &.{ state_dir, name, "versions" });
    // its version's own place, unless another folder is kept there (up to
    // 0.5.1 two could get one number)
    const own: ?u32 = if (before) |b| if (exists(io, try versionPath(a, vdir, b.version))) null else b.version else null;
    const place: ?u32 = own orelse if (before != null or exists(io, dir)) try freePlace(io, a, vdir, dir, pending) else null;
    const now: Approved = .{ .version = f.manifest.version, .digest = f.digest, .when = now_s, .by = by };
    putIn(io, a, apps_dir, state_dir, name, id, place, before, now) catch |e| {
        takeBack(io, a, apps_dir, state_dir, name, id, place, before) catch return error.InstallCut;
        return e;
    };
    return now.version;
}

/// The steps of an install (`swap` is held).
fn putIn(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, id: []const u8, place: ?u32, before: ?Approved, now: Approved) !void {
    const cwd = Io.Dir.cwd();
    const sdir = try std.fs.path.join(a, &.{ state_dir, name });
    try cwd.createDirPath(io, sdir);
    if (before) |b| {
        const vdir = try std.fs.path.join(a, &.{ sdir, "versions" });
        try cwd.createDirPath(io, vdir);
        try util.writeReplace(io, try recordPath(a, vdir, place.?), try b.text(a));
    }
    const mark = if (place) |n| try std.fmt.allocPrint(a, "{s} {d}", .{ id, n }) else id;
    try util.writeReplace(io, try std.fs.path.join(a, &.{ sdir, "installing" }), mark);
    try util.writeReplace(io, try std.fs.path.join(a, &.{ sdir, "approved" }), try now.text(a));
    try finish(io, a, apps_dir, state_dir, name, id, place);
}

/// Takes back the steps of an install that failed (`swap` is held).
/// `approved` is the last: until the app's folder and its data are back it
/// is the copy's, so nobody is served the app and a start goes on with it.
fn takeBack(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, id: []const u8, place: ?u32, before: ?Approved) !void {
    const cwd = Io.Dir.cwd();
    try foldersBack(io, a, apps_dir, state_dir, name, id, place);
    const sdir = try std.fs.path.join(a, &.{ state_dir, name });
    const vdir = try std.fs.path.join(a, &.{ sdir, "versions" });
    const approved = try std.fs.path.join(a, &.{ sdir, "approved" });
    if (before) |b| {
        const is = try readApproved(io, a, state_dir, name);
        if (is == null or !std.mem.eql(u8, &is.?.digest, &b.digest)) try util.writeReplace(io, approved, try b.text(a));
    } else cwd.deleteFile(io, approved) catch |e| if (e != error.FileNotFound) return e;
    cwd.deleteFile(io, try std.fs.path.join(a, &.{ sdir, "installing" })) catch {};
    if (before != null) if (place) |n| cwd.deleteFile(io, try recordPath(a, vdir, n)) catch {};
    // where they are empty: the app had none
    cwd.deleteDir(io, vdir) catch {};
    cwd.deleteDir(io, sdir) catch {};
}

/// The app's folder back from `versions/PLACE`, and its data out of the copy.
fn foldersBack(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, id: []const u8, place: ?u32) !void {
    const cwd = Io.Dir.cwd();
    const dir = try std.fs.path.join(a, &.{ apps_dir, name });
    if (place) |n| if (!exists(io, dir)) {
        const kept = try versionPath(a, try std.fs.path.join(a, &.{ state_dir, name, "versions" }), n);
        if (exists(io, kept)) try cwd.rename(kept, cwd, dir, io);
    };
    const data = try std.fs.path.join(a, &.{ dir, "data" });
    const new_data = try std.fs.path.join(a, &.{ state_dir, "pending", id, "data" });
    if (exists(io, dir) and exists(io, new_data) and !exists(io, data)) try cwd.rename(new_data, cwd, data, io);
}

pub const kept_versions = 10;

fn versionPath(a: std.mem.Allocator, vdir: []const u8, n: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}{c}{d}", .{ vdir, std.fs.path.sep, n });
}

/// `versions/N` holds a version's files; this, what was approved of them.
fn recordPath(a: std.mem.Allocator, vdir: []const u8, n: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}{c}{d}.approved", .{ vdir, std.fs.path.sep, n });
}

/// The swap of an install, from wherever it stopped (`swap` is held).
/// `was` is the version the app's folder was approved as, so the place it
/// is kept in; null: not known. A folder that is kept there already stays:
/// the app's goes to a free place.
fn finish(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, id: []const u8, was: ?u32) !void {
    const cwd = Io.Dir.cwd();
    const sdir = try std.fs.path.join(a, &.{ state_dir, name });
    const marker = try std.fs.path.join(a, &.{ sdir, "installing" });
    const pending = try std.fs.path.join(a, &.{ state_dir, "pending", id });
    const vdir = try std.fs.path.join(a, &.{ sdir, "versions" });
    var place = was;
    if (exists(io, pending)) {
        const dir = try std.fs.path.join(a, &.{ apps_dir, name });
        if (exists(io, dir)) {
            // its data stays the app's
            const data = try std.fs.path.join(a, &.{ dir, "data" });
            const new_data = try std.fs.path.join(a, &.{ pending, "data" });
            if (exists(io, data) and !exists(io, new_data)) try cwd.rename(data, cwd, new_data, io);
            try cwd.createDirPath(io, vdir);
            if (place) |n| if (exists(io, try versionPath(a, vdir, n))) {
                place = null;
            };
            if (place == null) {
                place = try freePlace(io, a, vdir, dir, pending);
                try util.writeReplace(io, marker, try std.fmt.allocPrint(a, "{s} {d}", .{ id, place.? }));
            }
            try cwd.rename(dir, cwd, try versionPath(a, vdir, place.?), io);
        }
        try cwd.createDirPath(io, apps_dir);
        try cwd.rename(pending, cwd, dir, io);
    }
    cwd.deleteFile(io, marker) catch {};
    // (the app is in place: a failure here is none of the install's)
    prune(io, a, state_dir, name, vdir, place) catch {};
}

/// Keeps the last ten earlier versions, each with its record. The one that
/// was put there just now, at `newest`, is one of them, whatever its number.
fn prune(io: Io, a: std.mem.Allocator, state_dir: []const u8, name: []const u8, vdir: []const u8, newest: ?u32) !void {
    const cwd = Io.Dir.cwd();
    const vs = try versions(io, a, state_dir, name);
    var over = vs.len -| kept_versions;
    for (vs) |v| {
        if (over == 0) return;
        if (v == newest) continue;
        over -= 1;
        cwd.deleteTree(io, try versionPath(a, vdir, v)) catch {};
        cwd.deleteFile(io, try recordPath(a, vdir, v)) catch {};
    }
}

/// Where a folder is kept that has no record: the number its own app.ini
/// says, unless a version is kept there or one to come belongs there; then
/// the nearest free one below the version in `pending` (0 is no version's),
/// or, where each is taken, above it.
fn freePlace(io: Io, a: std.mem.Allocator, vdir: []const u8, dir: []const u8, pending: []const u8) !u32 {
    const next = iniVersion(io, a, pending);
    const own = iniVersion(io, a, dir);
    if (own < next and try placeFree(io, a, vdir, own)) return own;
    var n = next;
    while (n > 0) {
        n -= 1;
        if (try placeFree(io, a, vdir, n)) return n;
    }
    n = next;
    while (true) {
        n = try std.math.add(u32, n, 1);
        if (try placeFree(io, a, vdir, n)) return n;
    }
}

fn placeFree(io: Io, a: std.mem.Allocator, vdir: []const u8, n: u32) !bool {
    return !exists(io, try versionPath(a, vdir, n)) and !exists(io, try recordPath(a, vdir, n));
}

/// The version the app.ini in `dir` says, 0 when it can't be read.
fn iniVersion(io: Io, a: std.mem.Allocator, dir: []const u8) u32 {
    const p = std.fs.path.join(a, &.{ dir, "app.ini" }) catch return 0;
    const ini = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(64 << 10)) catch return 0;
    return (parse(a, ini) catch return 0).version;
}

/// An install that isn't ended, as `installing` says it: the copy's id,
/// then the place the app's folder is kept in (up to 0.5.1 the id alone).
const Cut = struct { id: []const u8, place: ?u32 };

fn cutOf(io: Io, a: std.mem.Allocator, state_dir: []const u8, name: []const u8) !?Cut {
    const text = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ state_dir, name, "installing" }), a, .limited(64)) catch return null;
    const sp = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
    if (!validId(text[0..sp])) return null;
    return .{ .id = text[0..sp], .place = if (sp < text.len) std.fmt.parseInt(u32, text[sp + 1 ..], 10) catch null else null };
}

/// Ends the install of app `name` that was cut, if there is one (`swap` is
/// held). Where the copy isn't what `approved` says (not yet, or it was
/// changed since), the app stays the version it was.
fn endCut(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8) !void {
    const cut = (try cutOf(io, a, state_dir, name)) orelse return;
    const dir = try std.fs.path.join(a, &.{ apps_dir, name });
    const pending = try std.fs.path.join(a, &.{ state_dir, "pending", cut.id });
    const ap = try readApproved(io, a, state_dir, name);
    const on = if (exists(io, pending)) on: {
        const f = checkFolder(io, a, pending, name) catch |e| if (e == error.OutOfMemory) return e else break :on false;
        break :on ap != null and std.mem.eql(u8, &ap.?.digest, &f.digest);
    } else exists(io, dir);
    if (on) return finish(io, a, apps_dir, state_dir, name, cut.id, cut.place);
    try foldersBack(io, a, apps_dir, state_dir, name, cut.id, cut.place);
    // the version it was, unless `approved` is the folder's as it is, or
    // the app was being taken away
    if (ap) |x| if (cut.place) |n| if (try readRecord(io, a, try recordPath(a, try std.fs.path.join(a, &.{ state_dir, name, "versions" }), n))) |b| {
        const now = checkFolder(io, a, dir, name) catch |e| if (e == error.OutOfMemory) return e else null;
        if (now == null or !std.mem.eql(u8, &now.?.digest, &x.digest)) try util.writeReplace(io, try std.fs.path.join(a, &.{ state_dir, name, "approved" }), try b.text(a));
    };
    Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ state_dir, name, "installing" })) catch {};
}

/// At a start: ends the installs that were cut, and drops the saves that
/// were being asked (their questions are void).
pub fn finishInstalls(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var d = cwd.openDir(io, state_dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or !validName(e.name) or std.mem.eql(u8, e.name, "pending")) continue;
        swap.lockUncancelable(io);
        defer swap.unlock(io);
        endCut(io, a, apps_dir, state_dir, e.name) catch {};
    }
    var ids: std.ArrayList([]const u8) = .empty;
    {
        var pending = d.openDir(io, "pending", .{ .iterate = true }) catch return;
        defer pending.close(io);
        var pit = pending.iterate();
        while (try pit.next(io)) |e| try ids.append(a, try a.dupe(u8, e.name));
    }
    for (ids.items) |id| if (!held(io, a, state_dir, id)) cwd.deleteTree(io, try std.fs.path.join(a, &.{ state_dir, "pending", id })) catch {};
    d.deleteDir(io, "pending") catch {};
}

/// Whether the copy `id` is more than a question's: an app's data is in it,
/// or an `installing` names it. Only the end of that install takes it.
fn held(io: Io, a: std.mem.Allocator, state_dir: []const u8, id: []const u8) bool {
    if (exists(io, std.fs.path.join(a, &.{ state_dir, "pending", id, "data" }) catch return true)) return true;
    var d = Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true }) catch return true;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return true) |e| {
        if (e.kind != .directory) continue;
        const cut = (cutOf(io, a, state_dir, e.name) catch return true) orelse continue;
        if (std.mem.eql(u8, cut.id, id)) return true;
    }
    return false;
}

/// Takes app `name` away, with its data and its versions. Its `approved`
/// goes first: what a failure leaves is served to nobody. False: there was
/// no such app.
pub fn remove(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8) !bool {
    const cwd = Io.Dir.cwd();
    const dir = try std.fs.path.join(a, &.{ apps_dir, name });
    const sdir = try std.fs.path.join(a, &.{ state_dir, name });
    swap.lockUncancelable(io);
    defer swap.unlock(io);
    // (an install that was cut: its folder may be away, its data in the copy)
    const cut = try cutOf(io, a, state_dir, name);
    const had = exists(io, dir) or cut != null;
    cwd.deleteFile(io, try std.fs.path.join(a, &.{ sdir, "approved" })) catch |e| if (e != error.FileNotFound) return e;
    try cwd.deleteTree(io, dir);
    if (cut) |c| try cwd.deleteTree(io, try std.fs.path.join(a, &.{ state_dir, "pending", c.id }));
    cwd.deleteTree(io, sdir) catch {};
    return had;
}

/// Takes the save `id` away (denied, never answered, or not installed), but
/// not the copy of an install that is still to be ended.
pub fn dropPending(io: Io, a: std.mem.Allocator, state_dir: []const u8, id: []const u8) void {
    if (!validId(id)) return;
    swap.lockSharedUncancelable(io);
    defer swap.unlockShared(io);
    if (held(io, a, state_dir, id)) return;
    Io.Dir.cwd().deleteTree(io, std.fs.path.join(a, &.{ state_dir, "pending", id }) catch return) catch {};
}

/// The earlier versions kept of app `name`, oldest first.
pub fn versions(io: Io, a: std.mem.Allocator, state_dir: []const u8, name: []const u8) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var d = Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ state_dir, name, "versions" }), .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        try out.append(a, std.fmt.parseInt(u32, e.name, 10) catch continue);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.items;
}

/// How a kept version stands against the record kept beside it.
pub const Kept = union(enum) {
    /// No such version is kept.
    none,
    /// Nothing says what was approved: kept by 0.5.1 or before, or a
    /// folder nobody approved.
    no_record,
    /// Its files aren't what was approved, or can't be read.
    changed,
    /// Its folder read once: the bytes that were compared.
    approved: Folder,
};

pub fn keptVersion(io: Io, a: std.mem.Allocator, state_dir: []const u8, name: []const u8, n: u32) !Kept {
    const vdir = try std.fs.path.join(a, &.{ state_dir, name, "versions" });
    const dir = try versionPath(a, vdir, n);
    swap.lockSharedUncancelable(io);
    defer swap.unlockShared(io);
    if (!exists(io, dir)) return .none;
    const r = (try readRecord(io, a, try recordPath(a, vdir, n))) orelse return .no_record;
    const f = checkFolder(io, a, dir, name) catch |e| return if (e == error.OutOfMemory) e else .changed;
    return if (std.mem.eql(u8, &f.digest, &r.digest)) .{ .approved = f } else .changed;
}

/// The files of earlier version `n` become a new version, installed: only
/// where they are what was approved, and from the bytes that were compared.
pub fn revert(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, name: []const u8, n: u32, id: []const u8, by: []const u8, now_s: i64) !u32 {
    const f = switch (try keptVersion(io, a, state_dir, name, n)) {
        .none => return error.NoSuchVersion,
        .no_record => return error.VersionWithoutRecord,
        .changed => return error.VersionChanged,
        .approved => |f| f,
    };
    errdefer dropPending(io, a, state_dir, id);
    const s = try stage(io, a, apps_dir, state_dir, name, .{ .mem = try f.bytes(a) }, id);
    return install(io, a, apps_dir, state_dir, name, id, &s.digest, s.base, by, now_s);
}

/// A copy of app `src` (not its data) as the new app `new`: its name,
/// `forked_from` and version 1 written, approved as the owner's. So an app
/// of the owner's is copied only as it was approved, from the bytes that
/// were compared: a copy of a changed one would be served unseen.
pub fn fork(io: Io, a: std.mem.Allocator, apps_dir: []const u8, state_dir: []const u8, src: Source, src_name: []const u8, new: []const u8, id: []const u8, by: []const u8, now_s: i64) !void {
    if (!validName(new)) return error.BadAppName;
    for (reserved) |r| if (std.mem.eql(u8, r, new)) return error.ReservedAppName;
    if (exists(io, try std.fs.path.join(a, &.{ apps_dir, new }))) return error.AppExists;
    // (its folder is away until its install is ended)
    if (try cutOf(io, a, state_dir, new) != null) return error.AppExists;
    const from: Source = switch (src) {
        .mem => src,
        .dir => switch (try standing(io, a, apps_dir, state_dir, src_name)) {
            .none => return error.NotApproved,
            .changed => return error.ChangedOutside,
            .approved => |x| .{ .mem = try x.folder.bytes(a) },
        },
    };
    const tmp = try std.fs.path.join(a, &.{ state_dir, "pending", try std.fmt.allocPrint(a, "{s}.fork", .{id}) });
    Io.Dir.cwd().deleteTree(io, tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try copyApp(io, a, from, src_name, tmp);
    try setKey(io, a, tmp, "name", new);
    try setKey(io, a, tmp, "forked_from", src_name);
    errdefer dropPending(io, a, state_dir, id);
    const s = try stage(io, a, apps_dir, state_dir, new, .{ .dir = tmp }, id);
    _ = try install(io, a, apps_dir, state_dir, new, id, &s.digest, s.base, by, now_s);
}

/// A copy of app `src` in the new folder `dest` for the agent to change:
/// app.ini's name is `as` (with `forked_from` when that is another name).
pub fn draft(io: Io, a: std.mem.Allocator, src: Source, src_name: []const u8, dest: []const u8, as: []const u8) !void {
    if (!validName(as)) return error.BadAppName;
    for (reserved) |r| if (std.mem.eql(u8, r, as)) return error.ReservedAppName;
    if (exists(io, dest)) return error.AppExists;
    errdefer Io.Dir.cwd().deleteTree(io, dest) catch {};
    try copyApp(io, a, src, src_name, dest);
    if (!std.mem.eql(u8, as, src_name)) {
        try setKey(io, a, dest, "name", as);
        try setKey(io, a, dest, "forked_from", src_name);
    }
}

// ---- tests ----

const t = std.testing;

test "app_ini_refuses_bad_manifests" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try parse(a,
        \\[app]
        \\name = reading-list
        \\title = Reading list
        \\description = Links I saved, with notes.
        \\version = 3
        \\reads = files, log
        \\files = reading/*
        \\acts = write_file, fetch, run:main, notes/add_note
        \\to = main
        \\
    );
    try t.expectEqualStrings("reading-list", good.name);
    try t.expectEqual(3, good.version);
    try t.expect(good.hasRead(.log) and !good.hasRead(.memory));
    try t.expectEqual(4, good.acts.len);
    const cases = [_]struct { []const u8, Error }{
        .{ "name = x\n", error.BadAppSection },
        .{ "[app]\nname = x\n[more]\n", error.BadAppSection },
        .{ "[apps]\nname = x\n", error.BadAppSection },
        .{ "[app]\ntitle = no name\n", error.MissingAppName },
        .{ "[app]\nname = Reading\n", error.BadAppName },
        .{ "[app]\nname = a_b\n", error.BadAppName },
        .{ "[app]\nname = inbox\n", error.ReservedAppName },
        .{ "[app]\nname = pending\n", error.ReservedAppName },
        .{ "[app]\nname = x\nname = y\n", error.BadAppKey },
        .{ "[app]\nname = x\ncolor = red\n", error.BadAppKey },
        .{ "[app]\nname = x\nhosts = cdn.example.com\n", error.AppHostsRefused },
        .{ "[app]\nname = x\nversion = 0\n", error.BadAppVersion },
        .{ "[app]\nname = x\nreads = secrets\n", error.BadAppReads },
        .{ "[app]\nname = x\nreads = log, log\n", error.BadAppReads },
        .{ "[app]\nname = x\nfiles = ../outside\n", error.BadAppFiles },
        .{ "[app]\nname = x\nfiles = /etc/*\n", error.BadAppFiles },
        .{ "[app]\nname = x\nacts = money\n", error.BadAppActs },
        .{ "[app]\nname = x\nacts = web\n", error.BadAppActs },
        .{ "[app]\nname = x\nacts = delegate\n", error.BadAppActs },
        .{ "[app]\nname = x\nacts = app_save\n", error.BadAppActs },
        .{ "[app]\nname = x\nacts = run:\n", error.BadAppActs },
        .{ "[app]\nname = x\nto = Main Chat\n", error.BadAppTo },
    };
    for (cases) |c| {
        if (parse(a, c[0])) |_| {
            std.debug.print("read but should not: {s}\n", .{c[0]});
            return error.TestUnexpectedResult;
        } else |e| {
            if (e != c[1]) std.debug.print("{s}: {s}, not {s}\n", .{ c[0], @errorName(e), @errorName(c[1]) });
            try t.expectEqual(c[1], e);
            try t.expect(reason(e) != null);
        }
    }
}

test "app_paths_refuse_tricks" {
    for ([_][]const u8{ "index.html", "js/app.js", "img/a-b_c.png", "fonts/x.woff2", "README.md" }) |ok| {
        if (!servableName(ok)) std.debug.print("refused: {s}\n", .{ok});
        try t.expect(servableName(ok));
    }
    for ([_][]const u8{ "", "../x.html", "a/../b.html", ".hidden.html", "x.html.", "con.txt", "NUL.html", "com1.js", "lpt9.css", "a::$DATA", "a:b.html", "a\\b.html", "data/x.json", "x.exe", "noext", "sp ace.html", "%2e%2e/x.html", "a//b.html" }) |bad| {
        if (servableName(bad)) std.debug.print("allowed: {s}\n", .{bad});
        try t.expect(!servableName(bad));
    }
}

fn writeApp(dir: Io.Dir, name: []const u8, ini: []const u8, files: []const [2][]const u8) !void {
    var buf: [256]u8 = undefined;
    try dir.createDirPath(t.io, name);
    try dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/app.ini", .{name}), .data = ini });
    for (files) |f| {
        const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ name, f[0] });
        if (std.fs.path.dirname(p)) |d| try dir.createDirPath(t.io, d);
        try dir.writeFile(t.io, .{ .sub_path = p, .data = f[1] });
    }
}

test "a_file_the_system_leaves_in_a_folder_is_no_part_of_an_app" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "apps");
    try tmp.dir.createDirPath(t.io, "state");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const apps_dir = try std.fs.path.join(a, &.{ root, "apps" });
    const state_dir = try std.fs.path.join(a, &.{ root, "state" });
    const dir = try std.fs.path.join(a, &.{ apps_dir, "notes" });
    var apps = try tmp.dir.openDir(t.io, "apps", .{});
    defer apps.close(t.io);
    try writeApp(apps, "notes", "[app]\nname = notes\n", &.{ .{ "index.html", "x" }, .{ "img/a.svg", "<svg/>" } });
    try t.expectEqual(1, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 100));
    const was = try checkFolder(t.io, a, dir, "notes");
    // (one over the size of a file, for it isn't read)
    const big: [max_file + 1]u8 = @splat('x');
    for ([_][]const u8{ ".DS_Store", "Thumbs.db", "desktop.ini" }) |name| {
        try t.expect(!servableName(name));
        for ([_][]const u8{ "", "img/" }) |in| {
            const p = try std.fmt.allocPrint(a, "notes/{s}{s}", .{ in, name });
            try apps.writeFile(t.io, .{ .sub_path = p, .data = &big });
        }
    }
    const f = try checkFolder(t.io, a, dir, "notes");
    try t.expectEqual(2, f.files.len);
    try t.expectEqual(was.total, f.total);
    try t.expectEqualStrings(&was.digest, &f.digest);
    try t.expect(try asApproved(t.io, a, apps_dir, state_dir, "notes") != null);
    try t.expectEqual(1, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 101));
    // a save made from such a folder: its copy has none of them
    const s = try stage(t.io, a, apps_dir, state_dir, "notes", .{ .dir = dir }, "00000000000000aa");
    try t.expectEqual(2, s.files.len);
    var kept = try tmp.dir.openDir(t.io, "state/pending/00000000000000aa", .{ .iterate = true });
    defer kept.close(t.io);
    var walker = try kept.walk(a);
    defer walker.deinit();
    var seen: usize = 0;
    while (try walker.next(t.io)) |e| if (e.kind == .file) {
        seen += 1;
        try t.expect(!stray(e.basename));
    };
    try t.expectEqual(3, seen);
    // only plain files, and only of exactly these names
    for ([_][]const u8{ "Thumbs.db/a.js", "img/.DS_Store2", "img/._a.svg", "THUMBS.DB.bak", "desktop.ini.exe" }) |bad| {
        const p = try std.fmt.allocPrint(a, "other/{s}", .{bad});
        try writeApp(apps, "other", "[app]\nname = other\n", &.{ .{ "index.html", "x" }, .{ bad, "x" } });
        const got = checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "other" }), "other");
        if (std.mem.eql(u8, bad, "Thumbs.db/a.js")) try t.expectEqual(2, (try got).files.len) else try t.expectError(error.BadFileName, got);
        try apps.deleteFile(t.io, p);
    }
    if (builtin.os.tag == .windows) return;
    try apps.deleteFile(t.io, "notes/.DS_Store");
    try apps.symLink(t.io, "index.html", "notes/.DS_Store", .{});
    try t.expectError(error.SymbolicLink, checkFolder(t.io, a, dir, "notes"));
}

test "a_refusal_for_a_file_names_it_and_the_name_does_no_harm" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dir = try std.fs.path.join(a, &.{ root, "notes" });
    const big: [max_file + 1]u8 = @splat('x');
    const kinds = "isn't one an app's file may have (" ++ file_names ++ ")";
    const cases = [_]struct { []const u8, []const u8, anyerror, []const u8 }{
        .{ "img/old notes.db", "x", error.BadFileName, "the name or kind of \"img/old notes.db\" " ++ kinds },
        .{ "img/long.txt", &big, error.FileTooBig, "\"img/long.txt\" is over 1 MiB" },
    };
    for (cases) |c| {
        try writeApp(tmp.dir, "notes", "[app]\nname = notes\n", &.{ .{ "index.html", "x" }, .{ c[0], c[1] } });
        try t.expectError(c[2], checkFolder(t.io, a, dir, "notes"));
        try t.expectEqualStrings(c[3], folderWhy(t.io, a, dir, "notes", c[2]));
        try tmp.dir.deleteFile(t.io, try std.fmt.allocPrint(a, "notes/{s}", .{c[0]}));
    }
    // what is wrong in an app.ini
    for ([_]struct { []const u8, anyerror }{
        .{ "[app]\nname = notes\nreadz = inbox\n", error.BadAppKey },
        .{ "[app]\nname = notes\nreads = money\n", error.BadAppReads },
        .{ "[app]\ntitle = Notes\n", error.MissingAppName },
        .{ "name = notes\n", error.BadAppSection },
    }) |c| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = c[0] });
        try t.expectError(error.BadManifest, checkFolder(t.io, a, dir, "notes"));
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "its app.ini has an error: {s}", .{reason(c[1]).?}), folderWhy(t.io, a, dir, "notes", error.BadManifest));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = "[app]\nname = notes\n" });
    try t.expectEqualStrings("its app.ini has an error", folderWhy(t.io, a, dir, "notes", error.BadManifest));
    // not for a file, or the folder is another by now: without a name
    try tmp.dir.deleteFile(t.io, "notes/index.html");
    try t.expectEqualStrings("it has no index.html", folderWhy(t.io, a, dir, "notes", error.NoIndex));
    try t.expectEqualStrings(folderReason(error.BadFileName), folderWhy(t.io, a, dir, "notes", error.BadFileName));
    // two names in one folder that differ in case (not every disk holds both)
    try t.expectEqualStrings("the names \"App.js\" and \"app.js\" differ only in case", try fileReason(a, error.CaseClash, .{ .file = "app.js", .other = "App.js" }));
    try t.expectEqualStrings("a?b?c?i?d", try saidName(a, "a\nb<c>i\x7fd"));
    try t.expectEqualStrings("?x?(y) ?z? ?k? ?me ?h.db", try saidName(a, "[x](y) `z` *k* @me #h.db"));
    try t.expectEqualStrings("a\\u{202E}gnp.exe", try saidName(a, "a\u{202E}gnp.exe"));
    try t.expectEqualStrings("caf\u{e9}.db", try saidName(a, "caf\u{e9}.db"));
    const long: [300]u8 = @splat('n');
    try t.expectEqual(120 + "…".len, (try saidName(a, &long)).len);
    if (builtin.os.tag == .windows) return;
    try tmp.dir.symLink(t.io, "app.ini", "notes/index.html", .{});
    try t.expectEqualStrings("\"index.html\" is a symbolic link", folderWhy(t.io, a, dir, "notes", error.SymbolicLink));
    try tmp.dir.deleteFile(t.io, "notes/index.html");
    try writeApp(tmp.dir, "notes", "[app]\nname = notes\n", &.{ .{ "index.html", "x" }, .{ "<b>\n{app-review:0000000000000001}.js", "x" } });
    try t.expectEqualStrings("the name or kind of \"?b???app-review:0000000000000001?.js\" " ++ kinds, folderWhy(t.io, a, dir, "notes", error.BadFileName));
}

test "an_app_folder_is_checked_and_approved_versions_follow_its_files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "apps");
    try tmp.dir.createDirPath(t.io, "state");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const apps_dir = try std.fs.path.join(a, &.{ root, "apps" });
    const state_dir = try std.fs.path.join(a, &.{ root, "state" });
    var apps = try tmp.dir.openDir(t.io, "apps", .{});
    defer apps.close(t.io);
    try writeApp(apps, "notes", "[app]\nname = notes\ntitle = Notes\n", &.{ .{ "index.html", "<p>notes</p>" }, .{ "app.js", "1" }, .{ "data/k.json", "{}" } });
    const f = try checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "notes" }), "notes");
    // data/ is the app's own, not part of it
    try t.expectEqual(2, f.files.len);
    try t.expectEqual(null, try asApproved(t.io, a, apps_dir, state_dir, "notes"));
    try t.expectEqual(1, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 100));
    try t.expect(try asApproved(t.io, a, apps_dir, state_dir, "notes") != null);
    // approving again without a change keeps the version
    try t.expectEqual(1, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 101));
    // its data changes nothing
    try apps.writeFile(t.io, .{ .sub_path = "notes/data/k.json", .data = "{\"a\":1}" });
    try t.expect(try asApproved(t.io, a, apps_dir, state_dir, "notes") != null);
    // a file changed outside harness: not as approved until approved again
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.js", .data = "2" });
    try t.expectEqual(null, try asApproved(t.io, a, apps_dir, state_dir, "notes"));
    try t.expectEqual(2, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 102));
    try t.expect(std.mem.indexOf(u8, try apps.readFileAlloc(t.io, "notes/app.ini", a, .limited(4096)), "version = 2") != null);
    try t.expect(try asApproved(t.io, a, apps_dir, state_dir, "notes") != null);
    // again, now that app.ini has its version line: one line, not two
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.js", .data = "3" });
    try t.expectEqual(3, try approve(t.io, a, apps_dir, state_dir, "notes", "owner", 103));
    const ini3 = try apps.readFileAlloc(t.io, "notes/app.ini", a, .limited(4096));
    try t.expectEqual(1, std.mem.count(u8, ini3, "version"));
    try t.expect(std.mem.indexOf(u8, ini3, "version = 3") != null);
    // what the folder may not hold
    try writeApp(apps, "bad", "[app]\nname = bad\n", &.{.{ "index.html", "x" }});
    try apps.writeFile(t.io, .{ .sub_path = "bad/run.exe", .data = "MZ" });
    try t.expectError(error.BadFileName, checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "bad" }), "bad"));
    try writeApp(apps, "noindex", "[app]\nname = noindex\n", &.{.{ "main.html", "x" }});
    try t.expectError(error.NoIndex, checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "noindex" }), "noindex"));
    try writeApp(apps, "other", "[app]\nname = notother\n", &.{.{ "index.html", "x" }});
    try t.expectError(error.NameNotFolder, checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "other" }), "other"));
    const big: [max_file + 1]u8 = @splat('x');
    try writeApp(apps, "big", "[app]\nname = big\n", &.{ .{ "index.html", "x" }, .{ "big.txt", &big } });
    try t.expectError(error.FileTooBig, checkFolder(t.io, a, try std.fs.path.join(a, &.{ apps_dir, "big" }), "big"));
}

/// A tree of apps and state in a temporary folder.
const Tree = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    a: std.mem.Allocator,
    apps_dir: []const u8,
    state_dir: []const u8,
    root: []const u8,

    fn init(f: *Tree) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        f.a = f.arena.allocator();
        try f.tmp.dir.createDirPath(t.io, "apps");
        try f.tmp.dir.createDirPath(t.io, "state");
        try f.tmp.dir.createDirPath(t.io, "ws");
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
        f.apps_dir = try std.fs.path.join(f.a, &.{ f.root, "apps" });
        f.state_dir = try std.fs.path.join(f.a, &.{ f.root, "state" });
    }

    fn deinit(f: *Tree) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn draftDir(f: *Tree, name: []const u8) ![]const u8 {
        return std.fs.path.join(f.a, &.{ f.root, "ws", name });
    }

    fn read(f: *Tree, rel: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, rel, f.a, .limited(1 << 20));
    }
};

test "an_apps_manifest_and_files_are_the_bytes_that_were_compared" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    var apps = try f.tmp.dir.openDir(t.io, "apps", .{});
    defer apps.close(t.io);
    try writeApp(apps, "notes", "[app]\nname = notes\ntitle = Notes\n", &.{ .{ "index.html", "<p>notes</p>" }, .{ "js/app.js", "1" }, .{ "data/k.json", "{}" } });
    // never approved
    try t.expectEqual(.none, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    try t.expectEqual(1, try approve(t.io, f.a, f.apps_dir, f.state_dir, "notes", "owner", 100));
    const as = (try asApproved(t.io, f.a, f.apps_dir, f.state_dir, "notes")).?;
    // what was read stays what is sent, whatever is on the disk by then
    try apps.writeFile(t.io, .{ .sub_path = "notes/js/app.js", .data = "2" });
    try t.expectEqualStrings("1", as.folder.file("js/app.js").?.content);
    for (as.folder.files) |x| {
        var h: [32]u8 = undefined;
        Sha256.hash(x.content, &h, .{});
        try t.expectEqualStrings(&x.sha, &std.fmt.bytesToHex(h, .lower));
    }
    // and what a copy is made of
    const ini_then = try f.read("apps/notes/app.ini");
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = try std.mem.concat(f.a, u8, &.{ ini_then, "reads = memory\n" }) });
    try copyApp(t.io, f.a, .{ .mem = try as.folder.bytes(f.a) }, "notes", try f.draftDir("copy"));
    try t.expectEqualStrings("1", try f.read("ws/copy/js/app.js"));
    try t.expectEqualStrings(ini_then, try f.read("ws/copy/app.ini"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/copy/data", .{}));
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = ini_then });
    // its data and its app.ini are no files of it
    try t.expectEqual(null, as.folder.file("data/k.json"));
    try t.expectEqual(null, as.folder.file("app.ini"));
    try t.expectEqual(.changed, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    try apps.writeFile(t.io, .{ .sub_path = "notes/js/app.js", .data = "1" });
    // a manifest that asks for more is not the approved one
    const ini = try f.read("apps/notes/app.ini");
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = try std.mem.concat(f.a, u8, &.{ ini, "reads = memory\n" }) });
    try t.expectEqual(.changed, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    try apps.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = ini });
    try t.expectEqual(.approved, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    // a folder that can't be checked is changed, never as approved
    try apps.deleteFile(t.io, "notes/index.html");
    try t.expectEqual(.changed, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    // taken away
    try t.expect(try remove(t.io, f.a, f.apps_dir, f.state_dir, "notes"));
    try t.expectEqual(.none, std.meta.activeTag(try standing(t.io, f.a, f.apps_dir, f.state_dir, "notes")));
    try t.expect(!try remove(t.io, f.a, f.apps_dir, f.state_dir, "notes"));
}

test "app_save_installs_what_was_shown" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "notes", "[app]\nname = notes\ntitle = Notes\nreads = files\nfiles = notes/*\n", &.{ .{ "index.html", "<p>one</p><script src=\"app.js\"></script>" }, .{ "app.js", "1" } });
    const id = "00000000000000a1";
    const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
    try t.expectEqual(1, s.version);
    try t.expectEqual(null, s.was);
    try t.expectEqual(2, s.files.len);
    try t.expectEqual(.new, s.files[0].change);
    try t.expectEqual(0, s.inline_in.len);
    const text = try describe(a, s, "main", 12000);
    for ([_][]const u8{ "notes v1 (a new app), asked by main", "It reads: files. Files: notes/*. It may ask harness to: nothing.", "version = 1", "app.js  1 B  6b86b273ff34fce19d6b804eff5a3f5747ada4eaa22f1d49c01e52ddb7875b4b  new", "{app-review:00000000000000a1}" }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, text });
        try t.expect(std.mem.indexOf(u8, text, want) != null);
    }
    // the draft changes after the question: what was shown is installed
    try ws.writeFile(t.io, .{ .sub_path = "notes/app.js", .data = "evil()" });
    try t.expectEqual(1, try install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "agent:main", 100));
    try t.expectEqualStrings("1", try f.read("apps/notes/app.js"));
    try t.expect(try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes") != null);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending/00000000000000a1", .{}));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes/installing", .{}));
    // the app keeps data; a second save: v2, what changes named, data kept
    try dataPut(t.io, a, f.apps_dir, "notes", "k.json", "{\"a\":1}");
    try ws.writeFile(t.io, .{ .sub_path = "notes/app.ini", .data = "[app]\nname = notes\ntitle = Notes\nreads = files, log\nfiles = notes/*\nacts = write_file\n" });
    try ws.writeFile(t.io, .{ .sub_path = "notes/index.html", .data = "<p onclick=\"x()\">two</p><script>inline()</script>" });
    try ws.writeFile(t.io, .{ .sub_path = "notes/extra.css", .data = "p{}" });
    try ws.deleteFile(t.io, "notes/app.js");
    const id2 = "00000000000000a2";
    const s2 = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id2);
    try t.expectEqual(2, s2.version);
    try t.expectEqual(1, s2.was.?);
    try t.expectEqual(1, s2.inline_in.len);
    const text2 = try describe(a, s2, "main", 12000);
    for ([_][]const u8{ "notes v2 (was v1)", "Reads change: files, log (was files).", "Acts change: write_file (was nothing).", "  new\n", "  changed\n", "  removed\n" }) |want| {
        if (std.mem.indexOf(u8, text2, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, text2 });
        try t.expect(std.mem.indexOf(u8, text2, want) != null);
    }
    try t.expect(std.mem.indexOf(u8, text2, "Files change") == null);
    try t.expectEqual(2, try install(t.io, a, f.apps_dir, f.state_dir, "notes", id2, &s2.digest, s2.base, "agent:main", 101));
    try t.expectEqualStrings("{\"a\":1}", (try dataGet(t.io, a, f.apps_dir, "notes", "k.json")).?);
    try t.expectEqualStrings("1", try f.read("state/notes/versions/1/app.js"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes/versions/1/data", .{}));
    // a denied save leaves nothing
    const id3 = "00000000000000a3";
    _ = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id3);
    dropPending(t.io, a, f.state_dir, id3);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending/00000000000000a3", .{}));
    // a folder that doesn't check is not copied
    try ws.writeFile(t.io, .{ .sub_path = "notes/run.exe", .data = "MZ" });
    try t.expectError(error.BadFileName, stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id3));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending/00000000000000a3", .{}));
    try t.expectError(error.BadManifest, stage(t.io, a, f.apps_dir, f.state_dir, "inbox", .{ .dir = try f.draftDir("notes") }, id3));
}

test "a_long_file_list_is_cut_to_the_question" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: std.ArrayList(FileChange) = .empty;
    for (0..200) |i| try files.append(a, .{ .rel = try std.fmt.allocPrint(a, "img/picture-{d}.png", .{i}), .size = 2048, .sha = @splat('a'), .change = if (i == 150) .changed else .same });
    const s: Staged = .{ .id = "00000000000000a1", .name = "big", .version = 2, .was = 1, .ini = "[app]\nname = big\n", .manifest = .{ .name = "big" }, .old = .{ .name = "big" }, .files = files.items, .digest = @splat('0'), .base = "", .inline_in = &.{} };
    const text = try describe(a, s, "main", 11000);
    try t.expect(text.len <= 11000);
    // the changed file first, the rest counted, the review page last
    const changed = std.mem.indexOf(u8, text, "img/picture-150.png").?;
    try t.expect(changed < std.mem.indexOf(u8, text, "img/picture-0.png").?);
    try t.expect(std.mem.indexOf(u8, text, " more files, on the review page\n") != null);
    try t.expect(std.mem.endsWith(u8, text, "{app-review:00000000000000a1}"));
}

test "a_save_over_an_app_changed_outside_says_what_same_means" {
    const line = "\nThe app's files changed outside harness since version 2 was approved. \"same\" means as they are now.\n";
    // a file changed, one added, the manifest asking for more, the app's page gone
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "index.html", "changed" },
        .{ "new.js", "changed()" },
        .{ "app.ini", "[app]\nname = notes\nversion = 2\nreads = memory\n" },
        .{ "index.html", null },
    };
    for (cases) |c| {
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        _ = try saveNotes(&f, "one");
        _ = try saveNotes(&f, "two");
        // the draft asks for what the changed app.ini says already
        var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
        defer ws.close(t.io);
        try writeApp(ws, "notes", "[app]\nname = notes\nreads = memory\n", &.{.{ "index.html", "changed" }});
        const from: Source = .{ .dir = try f.draftDir("notes") };
        const before = try describe(a, try stage(t.io, a, f.apps_dir, f.state_dir, "notes", from, "00000000000000c1"), "main", 9000);
        try t.expect(std.mem.indexOf(u8, before, "outside") == null);
        try t.expect(std.mem.indexOf(u8, before, "Reads change: memory (was nothing).") != null);
        const p = try std.fs.path.join(a, &.{ "apps/notes", c[0] });
        if (c[1]) |text| try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = text }) else try f.tmp.dir.deleteFile(t.io, p);
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", from, "00000000000000c2");
        // with no room for the list, too
        for ([_]usize{ 9000, 0 }) |budget| {
            const text = try describe(a, s, "main", budget);
            const at = std.mem.indexOf(u8, text, line) orelse {
                std.debug.print("{s} gives no line:\n{s}\n", .{ c[0], text });
                return error.TestUnexpectedResult;
            };
            try t.expect(at < std.mem.indexOf(u8, text, "Files (size, SHA-256):").?);
            // what it may read isn't measured against the changed app.ini
            try t.expect(std.mem.indexOf(u8, text, "It reads: memory. Files: nothing. It may ask harness to: nothing.") != null);
        }
        // a folder nobody approved is no measure at all: the app is new
        try f.tmp.dir.deleteFile(t.io, "state/notes/approved");
        const text = try describe(a, try stage(t.io, a, f.apps_dir, f.state_dir, "notes", from, "00000000000000c3"), "main", 9000);
        for ([_][]const u8{ "notes v1 (a new app)", "It reads: memory.", "  new\n" }) |want| try t.expect(std.mem.indexOf(u8, text, want) != null);
        for ([_][]const u8{ "  same\n", "  changed\n", "  removed\n", "outside" }) |bad| try t.expect(std.mem.indexOf(u8, text, bad) == null);
    }
}

test "an_install_cut_by_a_crash_ends_at_the_next_start" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "notes", "[app]\nname = notes\n", &.{.{ "index.html", "one" }});
    const first = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000b1");
    _ = try install(t.io, a, f.apps_dir, f.state_dir, "notes", "00000000000000b1", &first.digest, first.base, "owner", 1);
    try ws.writeFile(t.io, .{ .sub_path = "notes/index.html", .data = "two" });
    const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000b2");
    // as install leaves it when it stops after `approved`, before the swap
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/installing", .data = "00000000000000b2" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/approved", .data = try std.fmt.allocPrint(a, "version 2\nsha256 {s}\nwhen 2\nby owner\n", .{&s.digest}) });
    // the old files are whole, and not served as the new version
    try t.expectEqual(null, try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes"));
    try t.expectEqualStrings("one", try f.read("apps/notes/index.html"));
    // a save that was being asked, too: its question is void
    _ = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000b3");
    try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
    try t.expectEqualStrings("two", try f.read("apps/notes/index.html"));
    try t.expect(try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes") != null);
    try t.expectEqualStrings("one", try f.read("state/notes/versions/1/index.html"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending", .{}));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes/installing", .{}));
}

test "app_versions_fork_revert" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "notes", "[app]\nname = notes\ntitle = Notes\n", &.{.{ "index.html", "v1" }});
    var buf: [16]u8 = undefined;
    // twelve versions: the last ten earlier ones are kept
    for (1..13) |i| {
        try ws.writeFile(t.io, .{ .sub_path = "notes/index.html", .data = try std.fmt.allocPrint(a, "v{d}", .{i}) });
        const id = try std.fmt.bufPrint(&buf, "{x:0>16}", .{i});
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
        try t.expectEqual(@as(u32, @intCast(i)), try install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "owner", 1));
    }
    try t.expectEqualSlices(u32, &.{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 }, try versions(t.io, a, f.state_dir, "notes"));
    // revert: version 5's files as a new version, 12 kept as an earlier one
    try dataPut(t.io, a, f.apps_dir, "notes", "k", "kept");
    try t.expectEqual(13, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", 5, "00000000000000c1", "owner", 2));
    try t.expectEqualStrings("v5", try f.read("apps/notes/index.html"));
    try t.expect(std.mem.indexOf(u8, try f.read("apps/notes/app.ini"), "version = 13") != null);
    try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
    try t.expectEqualStrings("v12", try f.read("state/notes/versions/12/index.html"));
    try t.expectError(error.NoSuchVersion, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000c2", "owner", 2));
    // fork: a copy under its own name, not its data; from the binary too
    const notes_dir = try std.fs.path.join(a, &.{ f.apps_dir, "notes" });
    try fork(t.io, a, f.apps_dir, f.state_dir, .{ .dir = notes_dir }, "notes", "my-notes", "00000000000000c3", "owner", 3);
    const ini = try f.read("apps/my-notes/app.ini");
    for ([_][]const u8{ "name = my-notes", "forked_from = notes", "version = 1", "title = Notes" }) |want| try t.expect(std.mem.indexOf(u8, ini, want) != null);
    try t.expectEqualStrings("v5", try f.read("apps/my-notes/index.html"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "apps/my-notes/data", .{}));
    try t.expect(try asApproved(t.io, a, f.apps_dir, f.state_dir, "my-notes") != null);
    try t.expectError(error.AppExists, fork(t.io, a, f.apps_dir, f.state_dir, .{ .dir = notes_dir }, "notes", "my-notes", "00000000000000c4", "owner", 3));
    try t.expectError(error.ReservedAppName, fork(t.io, a, f.apps_dir, f.state_dir, .{ .dir = notes_dir }, "notes", "log", "00000000000000c4", "owner", 3));
    // the desk is harness's own page
    try t.expectError(error.ReservedAppName, fork(t.io, a, f.apps_dir, f.state_dir, .{ .dir = notes_dir }, "notes", "desk", "00000000000000c4", "owner", 3));
    const log_ini = try iniText(a, builtinManifest("log").?);
    try fork(t.io, a, f.apps_dir, f.state_dir, .{ .mem = .{ .ini = log_ini, .files = &.{ .{ "index.html", "<p>log</p>" }, .{ "app.js", "x" } } } }, "log", "my-log", "00000000000000c5", "owner", 4);
    const mine = try parse(a, try f.read("apps/my-log/app.ini"));
    try t.expectEqualStrings("log", mine.forked_from);
    try t.expect(mine.hasRead(.log));
    // a draft for the agent, in the workspace
    try draft(t.io, a, .{ .dir = notes_dir }, "notes", try f.draftDir("app-drafts/notes2"), "notes2");
    try t.expect(std.mem.indexOf(u8, try f.read("ws/app-drafts/notes2/app.ini"), "name = notes2") != null);
    try t.expectError(error.AppExists, draft(t.io, a, .{ .dir = notes_dir }, "notes", try f.draftDir("app-drafts/notes2"), "notes2"));
}

test "a_save_installs_what_was_asked_about_or_nothing" {
    const id = "00000000000000f1";
    const dir = "state/pending/" ++ id ++ "/";
    // each changed in the copy between the question and the answer
    const changes = [_]struct { file: []const u8, data: ?[]const u8 }{
        .{ .file = "index.html", .data = "other" },
        .{ .file = "app.ini", .data = "[app]\nname = notes\nversion = 3\nreads = log\n" },
        .{ .file = "more.js", .data = "more()" },
        .{ .file = "app.js", .data = null },
        .{ .file = "data/k", .data = "not the app's" },
    };
    for (changes) |c| {
        errdefer std.debug.print("changed: {s}\n", .{c.file});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        _ = try saveNotes(&f, "one");
        _ = try saveNotes(&f, "two");
        try dataPut(t.io, a, f.apps_dir, "notes", "k", "kept");
        var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
        defer ws.close(t.io);
        try writeApp(ws, "notes", "[app]\nname = notes\n", &.{ .{ "index.html", "three" }, .{ "app.js", "3" } });
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
        const apps_was = try treeText(&f, "apps");
        const state_was = try treeText(&f, "state/notes");
        try f.tmp.dir.createDirPath(t.io, dir ++ "data");
        const at = try std.fmt.allocPrint(a, dir ++ "{s}", .{c.file});
        if (c.data) |text| try f.tmp.dir.writeFile(t.io, .{ .sub_path = at, .data = text }) else try f.tmp.dir.deleteFile(t.io, at);
        if (!std.mem.startsWith(u8, c.file, "data/")) try f.tmp.dir.deleteDir(t.io, dir ++ "data");
        try t.expectError(error.CopyChanged, install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "owner", 3));
        try t.expectEqualStrings(apps_was, try treeText(&f, "apps"));
        try t.expectEqualStrings(state_was, try treeText(&f, "state/notes"));
        // asked again, it is what is installed
        const again = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000f2");
        try t.expectEqual(3, try install(t.io, a, f.apps_dir, f.state_dir, "notes", "00000000000000f2", &again.digest, again.base, "owner", 3));
        try t.expectEqualStrings("three", try f.read("apps/notes/index.html"));
        try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
    }
}

/// Saves the app notes with `html` as its page, as the owner's; returns
/// its version.
fn saveNotes(f: *Tree, html: []const u8) !u32 {
    const a = f.a;
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "notes", "[app]\nname = notes\n", &.{.{ "index.html", html }});
    const was = try readApproved(t.io, a, f.state_dir, "notes");
    const id = try std.fmt.allocPrint(a, "{x:0>16}", .{if (was) |w| w.version + 1 else 1});
    const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
    return install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "owner", 1);
}

/// The folder `sub` closed (nothing can be moved into it or out of it), or
/// open again. Not on Windows, nor where the tests run as root.
fn closed(f: *Tree, sub: []const u8, on: bool) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var d = try f.tmp.dir.openDir(t.io, sub, .{ .iterate = true });
    defer d.close(t.io);
    try d.setPermissions(t.io, .fromMode(if (on) 0o555 else 0o755));
    if (!on) return;
    d.writeFile(t.io, .{ .sub_path = "root", .data = "" }) catch return;
    try d.deleteFile(t.io, "root");
    return error.SkipZigTest;
}

/// Every file under `sub` with its content, by name.
fn treeText(f: *Tree, sub: []const u8) ![]const u8 {
    var d = f.tmp.dir.openDir(t.io, sub, .{ .iterate = true }) catch return "";
    defer d.close(t.io);
    var lines: std.ArrayList([]const u8) = .empty;
    var w = try d.walk(f.a);
    defer w.deinit();
    while (try w.next(t.io)) |e| {
        const text = if (e.kind == .file) try e.dir.readFileAlloc(t.io, e.basename, f.a, .limited(1 << 20)) else "";
        try lines.append(f.a, try std.fmt.allocPrint(f.a, "{s}: {s}", .{ e.path, text }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(f.a, "\n", lines.items);
}

test "an_earlier_version_comes_back_only_as_it_was_approved" {
    // a file changed, one added, the manifest asking for more, a file gone
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "index.html", "changed" },
        .{ "new.js", "changed()" },
        .{ "app.ini", "[app]\nname = notes\nversion = 2\nreads = memory\n" },
        .{ "index.html", null },
    };
    // changed while it was the app, and changed where it is kept
    for ([_][]const u8{ "apps/notes", "state/notes/versions/2" }) |where| for (cases) |c| {
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        try t.expectEqual(1, try saveNotes(&f, "one"));
        try t.expectEqual(2, try saveNotes(&f, "two"));
        const as_app = std.mem.startsWith(u8, where, "apps");
        if (!as_app) try t.expectEqual(3, try saveNotes(&f, "three"));
        const p = try std.fs.path.join(a, &.{ where, c[0] });
        if (c[1]) |text| try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = text }) else try f.tmp.dir.deleteFile(t.io, p);
        const changed = try treeText(&f, where);
        if (as_app) try t.expectEqual(3, try saveNotes(&f, "three"));
        // nothing is written, and the changed folder stays as it is
        const apps_were = try treeText(&f, "apps");
        const state_was = try treeText(&f, "state");
        try t.expectError(error.VersionChanged, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 2, "00000000000000c1", "owner", 2));
        try t.expectEqualStrings(apps_were, try treeText(&f, "apps"));
        try t.expectEqualStrings(state_was, try treeText(&f, "state"));
        try t.expectEqualStrings(changed, try treeText(&f, "state/notes/versions/2"));
        // the version before it is as it was approved, and comes back
        try dataPut(t.io, a, f.apps_dir, "notes", "k", "kept");
        try t.expectEqual(4, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000c2", "owner", 2));
        const now = (try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes")).?;
        try t.expectEqualStrings("one", now.folder.file("index.html").?.content);
        try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
    };
}

test "a_changed_app_ini_takes_no_other_versions_place" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    for ([_][]const u8{ "one", "two", "three", "four" }) |html| _ = try saveNotes(&f, html);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = "[app]\nname = notes\nversion = 3\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "changed" });
    try t.expectEqual(5, try saveNotes(&f, "five"));
    try t.expectEqualStrings("three", try f.read("state/notes/versions/3/index.html"));
    try t.expectEqualStrings("changed", try f.read("state/notes/versions/4/index.html"));
    try t.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, try versions(t.io, a, f.state_dir, "notes"));
    try t.expectError(error.VersionChanged, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 4, "00000000000000c1", "owner", 2));
    try t.expectEqual(6, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", 3, "00000000000000c2", "owner", 2));
    try t.expectEqualStrings("three", try f.read("apps/notes/index.html"));
}

test "a_folder_nobody_approved_takes_no_kept_versions_place" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    for ([_][]const u8{ "one", "two", "three" }) |html| _ = try saveNotes(&f, html);
    // no `approved` to take its number from: its app.ini says 1, which is kept
    try f.tmp.dir.deleteFile(t.io, "state/notes/approved");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = "[app]\nname = notes\nversion = 1\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "loose" });
    _ = try saveNotes(&f, "new");
    try t.expectEqualStrings("one", try f.read("state/notes/versions/1/index.html"));
    try t.expectEqualStrings("two", try f.read("state/notes/versions/2/index.html"));
    // it is kept, and doesn't come back by itself
    try t.expectEqualSlices(u32, &.{ 0, 1, 2 }, try versions(t.io, a, f.state_dir, "notes"));
    try t.expectEqualStrings("loose", try f.read("state/notes/versions/0/index.html"));
    try t.expectError(error.VersionWithoutRecord, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 0, "00000000000000c1", "owner", 2));
}

test "a_version_kept_without_a_record_comes_back_by_hand" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    _ = try saveNotes(&f, "one");
    _ = try saveNotes(&f, "two");
    // as 0.5.1 kept it
    f.tmp.dir.deleteFile(t.io, "state/notes/versions/1.approved") catch {};
    const state_was = try treeText(&f, "state");
    try t.expectError(error.VersionWithoutRecord, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000c1", "owner", 2));
    try t.expectEqualStrings(state_was, try treeText(&f, "state"));
    try t.expectEqualStrings("two", try f.read("apps/notes/index.html"));
    // the way out: its files copied into the app's folder, and approved
    try dataPut(t.io, a, f.apps_dir, "notes", "k", "kept");
    for ([_][]const u8{ "app.ini", "index.html" }) |name| {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ "apps/notes", name }), .data = try f.read(try std.fs.path.join(a, &.{ "state/notes/versions/1", name })) });
    }
    try t.expectEqual(null, try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes"));
    try t.expectEqual(3, try approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 3));
    const now = (try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes")).?;
    try t.expectEqual(3, now.approved.version);
    try t.expectEqualStrings("one", now.folder.file("index.html").?.content);
    try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
}

test "an_install_cut_at_any_step_lets_no_changed_version_through" {
    const id = "00000000000000b9";
    for ([_]bool{ false, true }) |changed| for (0..6) |cut| {
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        _ = try saveNotes(&f, "one");
        _ = try saveNotes(&f, "two");
        try dataPut(t.io, a, f.apps_dir, "notes", "k", "kept");
        if (changed) try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "changed" });
        var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
        defer ws.close(t.io);
        try writeApp(ws, "notes", "[app]\nname = notes\n", &.{.{ "index.html", "three" }});
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
        // the steps of an install, one more each time
        if (cut > 0) try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/2.approved", .data = try f.read("state/notes/approved") });
        if (cut > 1) try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/installing", .data = id ++ " 2" });
        if (cut > 2) try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/approved", .data = try std.fmt.allocPrint(a, "version 3\nsha256 {s}\nwhen 2\nby owner\n", .{&s.digest}) });
        if (cut > 3) try f.tmp.dir.rename("apps/notes/data", f.tmp.dir, "state/pending/" ++ id ++ "/data", t.io);
        if (cut > 4) try f.tmp.dir.rename("apps/notes", f.tmp.dir, "state/notes/versions/2", t.io);
        // by the command, before the start that ends it
        const early = revert(t.io, a, f.apps_dir, f.state_dir, "notes", 2, "00000000000000c1", "owner", 2);
        if (cut == 5 and !changed) {
            try t.expectEqual(4, try early);
            try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
            try t.expectEqualStrings("two", (try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes")).?.folder.file("index.html").?.content);
            try t.expectEqualStrings("three", try f.read("state/notes/versions/3/index.html"));
            try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
            continue;
        }
        try t.expectError(if (cut < 5) error.NoSuchVersion else error.VersionChanged, early);
        try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        try t.expectEqualStrings("kept", (try dataGet(t.io, a, f.apps_dir, "notes", "k")).?);
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes/installing", .{}));
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending", .{}));
        const now = try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes");
        if (cut < 3) {
            // not approved yet: the version before stays whole
            try t.expectEqualStrings(if (changed) "changed" else "two", try f.read("apps/notes/index.html"));
            try t.expectEqual(changed, now == null);
            continue;
        }
        try t.expectEqualStrings("three", now.?.folder.file("index.html").?.content);
        try t.expectEqualStrings(if (changed) "changed" else "two", try f.read("state/notes/versions/2/index.html"));
        const back = revert(t.io, a, f.apps_dir, f.state_dir, "notes", 2, "00000000000000c2", "owner", 3);
        if (changed) try t.expectError(error.VersionChanged, back) else try t.expectEqual(4, try back);
    };
}

test "an_install_cut_under_an_earlier_harness_ends_too" {
    // its `installing` holds the id alone, and nothing was recorded
    const id = "00000000000000b8";
    for ([_][]const u8{ "2", "1" }) |says| {
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        _ = try saveNotes(&f, "one");
        _ = try saveNotes(&f, "two");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = try std.fmt.allocPrint(a, "[app]\nname = notes\nversion = {s}\n", .{says}) });
        var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
        defer ws.close(t.io);
        try writeApp(ws, "notes", "[app]\nname = notes\n", &.{.{ "index.html", "three" }});
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/installing", .data = id });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/approved", .data = try std.fmt.allocPrint(a, "version 3\nsha256 {s}\nwhen 2\nby owner\n", .{&s.digest}) });
        try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes/installing", .{}));
        try t.expectEqualStrings("three", (try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes")).?.folder.file("index.html").?.content);
        // the folder is kept, in no other version's place
        try t.expectEqualStrings("one", try f.read("state/notes/versions/1/index.html"));
        try t.expectEqualStrings("two", try f.read("state/notes/versions/2/index.html"));
        try t.expectError(error.VersionWithoutRecord, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 2, "00000000000000c1", "owner", 3));
        try t.expectEqual(4, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000c2", "owner", 3));
    }
}

/// Notes at version 2 with a file of data, and the save of a third under
/// `id`, asked and not answered yet.
fn askNotes(f: *Tree, id: []const u8) !Staged {
    _ = try saveNotes(f, "one");
    _ = try saveNotes(f, "two");
    try dataPut(t.io, f.a, f.apps_dir, "notes", "k", "kept");
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "notes", "[app]\nname = notes\n", &.{.{ "index.html", "three" }});
    return stage(t.io, f.a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, id);
}

fn expectNotes(f: *Tree, version: u32, html: []const u8) !void {
    try t.expectEqualStrings("kept", (try dataGet(t.io, f.a, f.apps_dir, "notes", "k")) orelse return error.DataLost);
    const now = (try asApproved(t.io, f.a, f.apps_dir, f.state_dir, "notes")) orelse return error.NotApproved;
    try t.expectEqual(version, now.approved.version);
    try t.expectEqualStrings(html, now.folder.file("index.html").?.content);
}

test "a_save_that_fails_leaves_the_app_and_its_data_as_they_were" {
    const id = "00000000000000e1";
    // its folder can't be moved, the copy can't, its data can't; and the
    // record of the version before can't be written
    for ([_][]const u8{ "apps", "state/pending", "apps/notes", "state/notes/versions" }) |where| for ([_]bool{ false, true }) |reverts| {
        // (a revert makes its copy itself)
        if (reverts and std.mem.eql(u8, where, "state/pending")) continue;
        errdefer std.debug.print("closed: {s}, {s}\n", .{ where, if (reverts) "a revert" else "a save" });
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        const s = try askNotes(&f, id);
        const apps_was = try treeText(&f, "apps");
        const state_was = try treeText(&f, "state/notes");
        {
            try closed(&f, where, true);
            defer closed(&f, where, false) catch {};
            if (reverts) {
                try t.expectError(error.AccessDenied, revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000e2", "owner", 3));
                try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending/00000000000000e2", .{}));
            } else {
                try t.expectError(error.AccessDenied, install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "owner", 3));
                // as app_save does then
                dropPending(t.io, a, f.state_dir, id);
            }
        }
        try expectNotes(&f, 2, "two");
        try t.expectEqualStrings(apps_was, try treeText(&f, "apps"));
        try t.expectEqualStrings(state_was, try treeText(&f, "state/notes"));
        try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        try expectNotes(&f, 2, "two");
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending", .{}));
        // and it can be saved again
        try t.expectEqual(3, try saveNotes(&f, "three"));
        try expectNotes(&f, 3, "three");
    };
}

test "a_new_app_that_cant_be_put_in_place_leaves_nothing" {
    const id = "00000000000000e1";
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const asked = try askNotes(&f, id);
    var ws = try f.tmp.dir.openDir(t.io, "ws", .{});
    defer ws.close(t.io);
    try writeApp(ws, "other", "[app]\nname = other\n", &.{.{ "index.html", "other" }});
    const other = try stage(t.io, a, f.apps_dir, f.state_dir, "other", .{ .dir = try f.draftDir("other") }, "00000000000000e2");
    {
        try closed(&f, "apps", true);
        defer closed(&f, "apps", false) catch {};
        try t.expectError(error.AccessDenied, install(t.io, a, f.apps_dir, f.state_dir, "other", "00000000000000e2", &other.digest, other.base, "owner", 3));
        dropPending(t.io, a, f.state_dir, "00000000000000e2");
        try t.expectError(error.AccessDenied, fork(t.io, a, f.apps_dir, f.state_dir, .{ .dir = try std.fs.path.join(a, &.{ f.apps_dir, "notes" }) }, "notes", "copy", "00000000000000e3", "owner", 3));
    }
    for ([_][]const u8{ "state/other", "state/copy", "state/pending/00000000000000e2", "state/pending/00000000000000e3" }) |gone|
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, gone, .{}));
    // (another app's save, still being asked, isn't touched)
    try t.expectEqual(3, try install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &asked.digest, asked.base, "owner", 3));
    try expectNotes(&f, 3, "three");
}

/// What can happen to an app while a save of it is asked.
const Meanwhile = enum { approved, reverted, saved, removed, removed_and_new };

fn meanwhile(f: *Tree, what: Meanwhile) !void {
    const a = f.a;
    switch (what) {
        .approved => {
            try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "the owner's" });
            try t.expectEqual(3, try approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 2));
        },
        .reverted => try t.expectEqual(3, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", 1, "00000000000000d1", "owner", 2)),
        .saved => try t.expectEqual(3, try saveNotes(f, "another save")),
        .removed => try t.expect(try remove(t.io, a, f.apps_dir, f.state_dir, "notes")),
        .removed_and_new => {
            try t.expect(try remove(t.io, a, f.apps_dir, f.state_dir, "notes"));
            _ = try saveNotes(f, "new");
            // (the number it had, with other files)
            try t.expectEqual(2, try saveNotes(f, "newer"));
        },
    }
}

test "a_save_never_takes_the_place_of_a_version_it_was_not_compared_with" {
    const id = "00000000000000e1";
    for (std.enums.values(Meanwhile)) |what| for ([_]bool{ false, true }) |restarted| {
        errdefer std.debug.print("meanwhile: {t}{s}\n", .{ what, if (restarted) ", then a start" else "" });
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        const s = try askNotes(&f, id);
        try meanwhile(&f, what);
        const apps_was = try treeText(&f, "apps");
        const state_was = try treeText(&f, "state/notes");
        // (a start drops the copy: its question is void)
        if (restarted) try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        const answer = install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "agent:main", 3);
        if (restarted) try t.expect(std.meta.isError(answer)) else try t.expectError(error.AppChanged, answer);
        // as app_save does then
        dropPending(t.io, a, f.state_dir, id);
        try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        try t.expectEqualStrings(apps_was, try treeText(&f, "apps"));
        try t.expectEqualStrings(state_was, try treeText(&f, "state/notes"));
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending", .{}));
        // asked again, it is compared with what stands now, which is kept
        const page = f.read("apps/notes/index.html") catch null;
        const version = try saveNotes(&f, "three");
        try t.expectEqualStrings("three", try f.read("apps/notes/index.html"));
        if (page) |was| {
            try t.expectEqual(version + 1, try revert(t.io, a, f.apps_dir, f.state_dir, "notes", version - 1, "00000000000000d2", "owner", 4));
            try t.expectEqualStrings(was, try f.read("apps/notes/index.html"));
        }
    };
}

test "a_save_answered_first_leaves_the_owners_change_unapproved" {
    // the other order: the save is installed, then the owner approves
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const s = try askNotes(&f, "00000000000000e1");
    try t.expectEqual(3, try install(t.io, a, f.apps_dir, f.state_dir, "notes", "00000000000000e1", &s.digest, s.base, "agent:main", 3));
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "the owner's" });
    try t.expectEqual(4, try approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 4));
    try expectNotes(&f, 4, "the owner's");
    try t.expectEqualSlices(u32, &.{ 1, 2 }, try versions(t.io, a, f.state_dir, "notes"));
}

test "a_new_apps_save_takes_no_app_of_that_name_that_came_since" {
    const id = "00000000000000e1";
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .mem = .{ .ini = "[app]\nname = notes\n", .files = &.{.{ "index.html", "asked" }} } }, id);
    try t.expectEqual(1, try saveNotes(&f, "the owner's"));
    try t.expectError(error.AppChanged, install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "agent:main", 3));
    try t.expectEqualStrings("the owner's", (try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes")).?.folder.file("index.html").?.content);
    // one that nobody could have asked with is never taken
    try t.expectError(error.AppChanged, install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, "", "agent:main", 3));
}

test "a_revert_never_takes_the_place_of_a_version_approved_meanwhile" {
    // its copy is made, then the owner approves, then it is installed
    const id = "00000000000000e2";
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    _ = try askNotes(&f, "00000000000000e1");
    const one = (try keptVersion(t.io, a, f.state_dir, "notes", 1)).approved;
    const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .mem = try one.bytes(a) }, id);
    try meanwhile(&f, .approved);
    try t.expectError(error.AppChanged, install(t.io, a, f.apps_dir, f.state_dir, "notes", id, &s.digest, s.base, "owner", 3));
    try expectNotes(&f, 3, "the owner's");
}

test "a_kept_version_is_never_deleted_for_another" {
    // two versions with one number, as harness up to 0.5.1 could leave them:
    // one kept, the other approved now
    for ([_]bool{ false, true }) |cut| {
        errdefer std.debug.print("{s}\n", .{if (cut) "an install that was cut" else "a save"});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        const s = try askNotes(&f, "00000000000000e1");
        try f.tmp.dir.createDirPath(t.io, "state/notes/versions/2");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/2/app.ini", .data = "[app]\nname = notes\nversion = 2\n" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/2/index.html", .data = "the owner's" });
        const kept = try checkFolder(t.io, a, try std.fs.path.join(a, &.{ f.state_dir, "notes", "versions", "2" }), "notes");
        const record = try std.fmt.allocPrint(a, "version 2\nsha256 {s}\nwhen 2\nby owner\n", .{&kept.digest});
        if (cut) try cutNotes(&f, s, 1);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/2.approved", .data = record });
        if (cut) try finishInstalls(t.io, a, f.apps_dir, f.state_dir) else {
            // where a step fails, both stay where they are
            const state_was = try treeText(&f, "state/notes");
            if (closed(&f, "apps", true)) |_| {
                defer closed(&f, "apps", false) catch {};
                try t.expectError(error.AccessDenied, install(t.io, a, f.apps_dir, f.state_dir, "notes", s.id, &s.digest, s.base, "owner", 3));
            } else |e| if (e != error.SkipZigTest) return e;
            try t.expectEqualStrings(state_was, try treeText(&f, "state/notes"));
            try t.expectEqual(3, try install(t.io, a, f.apps_dir, f.state_dir, "notes", s.id, &s.digest, s.base, "owner", 3));
        }
        try expectNotes(&f, 3, "three");
        try t.expectEqualSlices(u32, &.{ 0, 1, 2 }, try versions(t.io, a, f.state_dir, "notes"));
        try t.expectEqualStrings("the owner's", (try keptVersion(t.io, a, f.state_dir, "notes", 2)).approved.file("index.html").?.content);
        try t.expectEqualStrings("two", try f.read("state/notes/versions/0/index.html"));
        if (!cut) try t.expectEqualStrings("two", (try keptVersion(t.io, a, f.state_dir, "notes", 0)).approved.file("index.html").?.content);
    }
}

test "the_version_replaced_last_is_kept_whatever_its_place" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    for (0..13) |i| _ = try saveNotes(&f, try std.fmt.allocPrint(a, "{d}", .{i + 1}));
    // its place is taken, and so is each above the oldest that is kept
    try f.tmp.dir.createDirPath(t.io, "state/notes/versions/13");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/13/index.html", .data = "another" });
    try t.expectEqual(14, try saveNotes(&f, "14"));
    try t.expectEqualStrings("another", try f.read("state/notes/versions/13/index.html"));
    try t.expectEqualStrings("13", (try keptVersion(t.io, a, f.state_dir, "notes", 2)).approved.file("index.html").?.content);
    try t.expectEqual(kept_versions, (try versions(t.io, a, f.state_dir, "notes")).len);
}

/// An install of `s` stopped after `approved`, then after the app's data
/// moved, then after its folder did.
fn cutNotes(f: *Tree, s: Staged, moved: usize) !void {
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/versions/2.approved", .data = try f.read("state/notes/approved") });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/installing", .data = try std.fmt.allocPrint(f.a, "{s} 2", .{s.id}) });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/notes/approved", .data = try std.fmt.allocPrint(f.a, "version 3\nsha256 {s}\nwhen 2\nby owner\n", .{&s.digest}) });
    if (moved > 0) try f.tmp.dir.rename("apps/notes/data", f.tmp.dir, try std.fmt.allocPrint(f.a, "state/pending/{s}/data", .{s.id}), t.io);
    if (moved > 1) try f.tmp.dir.rename("apps/notes", f.tmp.dir, "state/notes/versions/2", t.io);
}

test "the_copy_of_a_cut_install_is_never_dropped" {
    const id = "00000000000000e1";
    for (0..3) |moved| {
        errdefer std.debug.print("moved: {d}\n", .{moved});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        try cutNotes(&f, try askNotes(&f, id), moved);
        _ = try stage(t.io, a, f.apps_dir, f.state_dir, "other", .{ .mem = .{ .ini = "[app]\nname = other\n", .files = &.{.{ "index.html", "other" }} } }, "00000000000000e2");
        {
            // what stopped it still does, at a start too
            try closed(&f, "apps", true);
            defer closed(&f, "apps", false) catch {};
            dropPending(t.io, a, f.state_dir, id);
            try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
            dropPending(t.io, a, f.state_dir, id);
            // (its data moved at that start; now its folder can't)
            try t.expectError(error.InstallCut, stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000e3"));
            try t.expectError(error.InstallCut, approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 3));
            if (moved == 2) try t.expectError(error.AccessDenied, takeBack(t.io, a, f.apps_dir, f.state_dir, "notes", id, 2, null));
        }
        // meanwhile the app is served to nobody, and a save nobody waits for is gone
        try t.expectEqual(null, try asApproved(t.io, a, f.apps_dir, f.state_dir, "notes"));
        try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/pending/00000000000000e2", .{}));
        try finishInstalls(t.io, a, f.apps_dir, f.state_dir);
        try expectNotes(&f, 3, "three");
        try t.expectEqualStrings("two", try f.read("state/notes/versions/2/index.html"));
        for ([_][]const u8{ "state/pending", "state/notes/installing" }) |gone|
            try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, gone, .{}));
    }
}

test "a_cut_install_is_ended_before_the_next_save_is_asked" {
    for (0..3) |moved| {
        errdefer std.debug.print("moved: {d}\n", .{moved});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        const a = f.a;
        try cutNotes(&f, try askNotes(&f, "00000000000000e1"), moved);
        // no other app takes its name while its folder is away
        try t.expectError(error.AppExists, fork(t.io, a, f.apps_dir, f.state_dir, .{ .mem = .{ .ini = "[app]\nname = log\n", .files = &.{.{ "index.html", "log" }} } }, "log", "notes", "00000000000000e3", "owner", 3));
        const s = try stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try f.draftDir("notes") }, "00000000000000e2");
        try expectNotes(&f, 3, "three");
        try t.expect(!s.changed);
        try t.expectEqual(4, s.version);
    }
}

test "a_cut_install_whose_copy_changed_goes_back_to_the_version_before" {
    for (0..3) |moved| {
        errdefer std.debug.print("moved: {d}\n", .{moved});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        try cutNotes(&f, try askNotes(&f, "00000000000000e1"), moved);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/pending/00000000000000e1/index.html", .data = "changed" });
        try finishInstalls(t.io, f.a, f.apps_dir, f.state_dir);
        try expectNotes(&f, 2, "two");
    }
}

test "an_app_taken_away_takes_the_copy_of_its_cut_install_along" {
    for (0..3) |moved| {
        errdefer std.debug.print("moved: {d}\n", .{moved});
        var f: Tree = undefined;
        try f.init();
        defer f.deinit();
        try cutNotes(&f, try askNotes(&f, "00000000000000e1"), moved);
        try t.expect(try remove(t.io, f.a, f.apps_dir, f.state_dir, "notes"));
        try finishInstalls(t.io, f.a, f.apps_dir, f.state_dir);
        try t.expectEqualStrings("", try treeText(&f, "apps"));
        try t.expectEqualStrings("", try treeText(&f, "state"));
    }
}

test "a_versions_record_goes_with_it" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    for (1..14) |i| _ = try saveNotes(&f, try std.fmt.allocPrint(f.a, "v{d}", .{i}));
    var d = try f.tmp.dir.openDir(t.io, "state/notes/versions", .{ .iterate = true });
    var folders: usize = 0;
    var records: usize = 0;
    {
        defer d.close(t.io);
        var it = d.iterate();
        while (try it.next(t.io)) |e| {
            if (e.kind == .directory) folders += 1 else records += 1;
            const n = try std.fmt.parseInt(u32, if (e.kind == .directory) e.name else e.name[0 .. e.name.len - ".approved".len], 10);
            try t.expect(n >= 3 and n <= 12);
        }
    }
    try t.expectEqual(kept_versions, folders);
    try t.expectEqual(kept_versions, records);
    try t.expect(try remove(t.io, f.a, f.apps_dir, f.state_dir, "notes"));
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/notes", .{}));
}

test "an_apps_data_is_its_own_keys" {
    var f: Tree = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    try t.expectEqual(null, try dataGet(t.io, a, f.apps_dir, "notes", "k"));
    try dataPut(t.io, a, f.apps_dir, "notes", "b.json", "2");
    try dataPut(t.io, a, f.apps_dir, "notes", "a.json", "1");
    try dataPut(t.io, a, f.apps_dir, "notes", "a.json", "one");
    try t.expectEqualStrings("one", (try dataGet(t.io, a, f.apps_dir, "notes", "a.json")).?);
    const keys = try dataKeys(t.io, a, f.apps_dir, "notes");
    try t.expectEqual(2, keys.len);
    try t.expectEqualStrings("a.json", keys[0]);
    const long: [65]u8 = @splat('k');
    for ([_][]const u8{ "", "../x", "a/b", ".hidden", "con", "nul.txt", "x.", "a b", &long }) |bad| {
        try t.expect(!validKey(bad));
        try t.expectError(error.BadKey, dataPut(t.io, a, f.apps_dir, "notes", bad, "x"));
        try t.expectEqual(null, try dataGet(t.io, a, f.apps_dir, "notes", bad));
    }
    const big = try a.alloc(u8, max_value + 1);
    @memset(big, 'x');
    try t.expectError(error.TooBig, dataPut(t.io, a, f.apps_dir, "notes", "big", big));
    try t.expect(try dataDelete(t.io, a, f.apps_dir, "notes", "a.json"));
    try t.expect(!try dataDelete(t.io, a, f.apps_dir, "notes", "a.json"));
    try t.expectEqual(1, (try dataKeys(t.io, a, f.apps_dir, "notes")).len);
}

test "names_go_without_regard_to_case_and_numbers_by_value" {
    // each before all that follow it, whichever way round it is asked
    const lists = [_][]const []const u8{
        &.{ "apples.txt", "Budget.md", "file-1.txt", "file-2.txt", "file-10.txt", "README.md", "zebra.txt" },
        &.{ ".hidden", "2 cats", "10 dogs", "_drafts", "A", "a", "A1", "a2", "ab" },
        &.{ "", "0", "00", "01", "1", "1a", "01b", "2", "10" },
        &.{ "v1.2", "v1.10", "v1.10.1", "V2" },
        // a number of more digits than any integer holds
        &.{ "n99999999999999999999999999999999999999998", "n99999999999999999999999999999999999999999", "n100000000000000000000000000000000000000000" },
        // a letter with an accent among those without, in one piece or two
        &.{ "eagle", "e\u{301}mile 2", "\u{c9}mile 10", "Emma", "\u{17d}aba 2", "z\u{30c}aba 10", "zebra" },
        &.{ "lamp", "\u{141}\u{f3}d\u{17a}", "log", "resume", "r\u{e9}sum\u{e9}", "resume 2" },
        // bytes that are no text, and a letter cut short
        &.{ "a", "a\x80", "a\xc5", "a\xff" },
    };
    for (lists) |names| for (names, 0..) |x, i| for (names, 0..) |y, j| {
        t.expectEqual(i < j, nameBefore(x, y)) catch |e| {
            std.debug.print("\"{s}\" and \"{s}\"\n", .{ x, y });
            return e;
        };
    };
}

test "apps_are_listed_by_title_with_numbers_by_value_and_by_name_when_titles_are_the_same" {
    // (title, name): each before all that follow it, whichever way round it is asked
    const rows = [_][2][]const u8{
        .{ "App 1", "zulu" },     .{ "App 2", "mike" },   .{ "App 10", "alpha" },
        .{ "budget", "x-9" },     .{ "Mail", "outlook" }, .{ "Notes", "notes-2" },
        .{ "Notes", "notes-10" }, .{ "Notes", "other" },  .{ "notes", "a" },
        .{ "Zebra", "aardvark" },
    };
    for (rows, 0..) |x, i| for (rows, 0..) |y, j| {
        t.expectEqual(i < j, titleBefore(x[0], x[1], y[0], y[1])) catch |e| {
            std.debug.print("\"{s}\" ({s}) and \"{s}\" ({s})\n", .{ x[0], x[1], y[0], y[1] });
            return e;
        };
    };
}

test "an_apps_files_and_acts_follow_its_manifest" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "[app]\nname = x\nfiles = reading/*, notes/todo.md, deep/in/here/*\nacts = write_file, home/light_on, run:main\n");
    for ([_][]const u8{ "reading/a.md", "reading/sub/b.md", "reading", "notes/todo.md", "deep/in/here/x" }) |p| try t.expect(fileListed(m, p));
    for ([_][]const u8{ "notes/other.md", "readingx/a.md", "", "deep", "private/k" }) |p| try t.expect(!fileListed(m, p));
    for ([_][]const u8{ "", "deep", "deep/in" }) |p| try t.expect(fileAbove(m, p));
    for ([_][]const u8{ "de", "private", "notes/todo.md" }) |p| try t.expect(!fileAbove(m, p));
    try t.expect(actListed(m, "write_file") and actListed(m, "home/light_on") and actListed(m, "run:main"));
    try t.expect(!actListed(m, "shell") and !actListed(m, "run:other"));
    try t.expect(hasInline("<p>x</p><script>go()</script>"));
    try t.expect(hasInline("<button onclick=\"go()\">x</button>"));
    try t.expect(hasInline("<BODY ONLOAD='x'>"));
    try t.expect(!hasInline("<p>turn it on</p><script src=\"app.js\"></script>"));
    try t.expect(!hasInline("<p class=\"x\" data-on=\"1\">only text: onclick=</p>"));
}
