//! Tools the agent writes (`tools/NAME/` in the data folder): `tool.ini`
//! and the tool's files. `tool_save` checks one before the owner is asked:
//! its `check` runs in a sandbox without the network, in a scratch folder
//! that holds the tool's files and nothing else. A call runs `run` the
//! same way, in a fresh scratch copy, with the call's params as JSON on its
//! standard input; what it writes there goes with the folder. The sandbox
//! is the one environments use (sandbox.zig), made for that one run: it
//! sees no workspace, no data folder and no network. Where no sandbox can
//! run nothing is saved, and a call is asked first.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const jv = @import("jv.zig");
const model = @import("model.zig");
const tools = @import("tools.zig");
const sandbox = @import("sandbox.zig");
const environments = @import("environments.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// Tools installed at once.
pub const max_tools = 20;
/// A tool's files beside `tool.ini`, the largest, and all of them with
/// `tool.ini`.
pub const max_files = 20;
pub const max_file = 256 * 1024;
pub const max_tool = 1 << 20;
pub const max_name = 32;
/// The longest a check or a call may take, and what a tool that doesn't
/// say gets.
pub const max_seconds = 120;
pub const default_seconds = 20;
pub const max_params = 16;
pub const max_description = 300;
/// `run` and `check`: one line each.
pub const max_command = 1000;
pub const max_param_description = 120;
/// A file's path, and how many folders deep it may be.
pub const max_path = 100;
pub const max_depth = 4;
/// A call's params, as JSON.
pub const max_input = 256 * 1024;
/// Replaced tools kept (`state/tools/NAME/versions/`).
pub const keep_versions = 10;

pub const ini_name = "tool.ini";
/// The call's params in the scratch folder, which `run` reads as its
/// standard input. No file of a tool has a name starting with ".".
pub const input_name = ".input.json";
/// What the model's name for a tool starts with (`own__csv-sum`), as an
/// MCP tool's starts with its server; definitions name it `own/csv-sum`.
pub const model_prefix = "own__";

/// What the question, the docs and the model are told of where it runs.
pub const sandbox_line = "It runs in a sandbox without the network and sees only its own files and what it is given.";

/// Where the tools are (`tools/`), where a replaced one is kept
/// (`state/tools/`), and where scratch folders are made
/// (`state/toolruns/`). `dir` "": no tools here.
pub const Setup = struct {
    dir: []const u8 = "",
    state: []const u8 = "",
    runs: []const u8 = "",
};

pub const File = struct { path: []const u8, text: []const u8 };
pub const Param = struct { name: []const u8, description: []const u8 };

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    run: []const u8,
    check: []const u8,
    params: []const Param = &.{},
    seconds: u32 = default_seconds,
    /// Its files as they are written: `tool.ini` first, then the rest in
    /// the order of their paths.
    files: []const File = &.{},

    pub fn ini(tl: Tool) []const u8 {
        return if (tl.files.len > 0) tl.files[0].text else "";
    }
};

/// A tool that reads, or why it doesn't.
pub const Read = union(enum) { tool: Tool, why: []const u8 };

/// One process installs or removes a tool at a time.
var lock: Io.Mutex = .init;

/// Tests: putting a new tool's folder in place fails.
var put_in_place_fails = false;

/// a-z, 0-9 and `-`, up to 32, a letter or a digit first.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (name[0] == '-') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

const name_rule = "a tool's name is 1 to 32 of a-z, 0-9 and -, a letter or a digit first";

/// `own__NAME`, as the model calls it.
pub fn modelName(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, model_prefix ++ "{s}", .{name});
}

/// Whether `patterns` (a definition's `tools`, a task's narrowing) take
/// the tool `name`: `own/NAME`, `own/*` or `*`. (`*/*` is every MCP tool,
/// and no tool of the agent's own.)
pub fn takes(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |p| {
        if (std.mem.eql(u8, p, "*") or std.mem.eql(u8, p, "own/*")) return true;
        if (std.mem.startsWith(u8, p, "own/") and std.mem.eql(u8, p["own/".len..], name)) return true;
    }
    return false;
}

/// One line: no line break, tab or other control character.
fn oneLine(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Names Windows keeps for its devices, whatever comes after a dot.
fn deviceName(part: []const u8) bool {
    const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |r| if (std.ascii.eqlIgnoreCase(stem, r)) return true;
    if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9')
        return std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt");
    return false;
}

/// Why `path` can't be a file of a tool; null: it can. A path inside the
/// tool's folder, `/` between its parts, each part of letters, digits,
/// `.`, `_` and `-`: no absolute path, no `..`, no name starting with ".".
pub fn pathWhy(a: Allocator, path: []const u8) !?[]const u8 {
    const shown = util.cut(path, 120);
    if (path.len == 0) return "a file needs a name";
    if (path.len > max_path) return try std.fmt.allocPrint(a, "the path {s} is longer than {d} bytes", .{ shown, max_path });
    if (path[0] == '/' or path[0] == '\\' or (path.len > 1 and path[1] == ':')) return try std.fmt.allocPrint(a, "{s} is an absolute path: a tool's files are inside its own folder", .{shown});
    var depth: usize = 0;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        depth += 1;
        if (std.mem.eql(u8, part, "..")) return try std.fmt.allocPrint(a, "{s} has a .. part: a tool's files are inside its own folder", .{shown});
        if (part.len == 0 or part.len > 64) return try std.fmt.allocPrint(a, "{s}: each part of a path is 1 to 64 characters", .{shown});
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-'))
            return try std.fmt.allocPrint(a, "{s}: a file's name is letters, digits, . _ and -, with / between folders", .{shown});
        if (part[0] == '.') return try std.fmt.allocPrint(a, "{s}: no part of a path starts with \".\"", .{shown});
        if (part[part.len - 1] == '.') return try std.fmt.allocPrint(a, "{s}: no part of a path ends with \".\"", .{shown});
        if (deviceName(part)) return try std.fmt.allocPrint(a, "{s}: Windows keeps that name for a device", .{shown});
    }
    if (depth > max_depth) return try std.fmt.allocPrint(a, "{s} is more than {d} folders deep", .{ shown, max_depth - 1 });
    return null;
}

/// Whether a command for cmd.exe has a `)` outside double quotes: it
/// would close the block its input is given to.
fn closesBlock(command: []const u8) bool {
    var quoted = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) switch (command[i]) {
        '"' => quoted = !quoted,
        '^' => if (!quoted) {
            i += 1;
        },
        ')' => if (!quoted) return true,
        else => {},
    };
    return false;
}

/// A param's name: a-z, 0-9 and `_`, up to 32, a letter first.
fn paramName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

/// Why the tool's own lines can't be kept; null: they can.
fn fieldsWhy(a: Allocator, tl: Tool) !?[]const u8 {
    if (!validName(tl.name)) return name_rule;
    const desc = std.mem.trim(u8, tl.description, " ");
    if (desc.len == 0 or desc.len > max_description or !oneLine(desc)) return try std.fmt.allocPrint(a, "description is one line of 1 to {d} bytes", .{max_description});
    inline for (.{ "run", "check" }) |k| {
        const v = std.mem.trim(u8, @field(tl, k), " ");
        if (v.len == 0 or v.len > max_command or !oneLine(v)) return try std.fmt.allocPrint(a, k ++ " is one command line of 1 to {d} bytes (put longer code in one of the tool's files)", .{max_command});
    }
    if (is_windows and closesBlock(tl.run)) return "on Windows a run command with a ) outside double quotes can't be given its input: put that code in one of the tool's files";
    if (tl.seconds < 1 or tl.seconds > max_seconds) return try std.fmt.allocPrint(a, "seconds is 1 to {d}", .{max_seconds});
    if (tl.params.len > max_params) return try std.fmt.allocPrint(a, "a tool has at most {d} params", .{max_params});
    for (tl.params, 0..) |p, i| {
        if (!paramName(p.name)) return try std.fmt.allocPrint(a, "a param's name is 1 to 32 of a-z, 0-9 and _, a letter first (not {s})", .{util.cut(p.name, 40)});
        if (p.description.len > max_param_description or !oneLine(p.description)) return try std.fmt.allocPrint(a, "what param {s} is: one line of at most {d} bytes", .{ p.name, max_param_description });
        for (tl.params[0..i]) |q| if (std.mem.eql(u8, q.name, p.name)) return try std.fmt.allocPrint(a, "param {s} is there twice", .{p.name});
    }
    return null;
}

/// `tool.ini` for `tl`, as harness writes it.
pub fn iniText(a: Allocator, tl: Tool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "description = {s}\nrun = {s}\ncheck = {s}\n", .{ std.mem.trim(u8, tl.description, " "), std.mem.trim(u8, tl.run, " "), std.mem.trim(u8, tl.check, " ") });
    for (tl.params) |p| try out.print(a, "param {s} = {s}\n", .{ p.name, std.mem.trim(u8, p.description, " ") });
    try out.print(a, "seconds = {d}\n", .{tl.seconds});
    return out.items;
}

/// Reads `tool.ini`: `key = value` lines (`description`, `run`, `check`,
/// `seconds`, `param NAME`), a value to its line's end; a line starting
/// with `;` or `#` is a comment. The tool without its files, or the line
/// that doesn't read.
pub fn parseIni(a: Allocator, name: []const u8, text: []const u8) !Read {
    var tl: Tool = .{ .name = name, .description = "", .run = "", .check = "" };
    var params: std.ArrayList(Param) = .empty;
    var seen: [4]bool = @splat(false);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .{ .why = try std.fmt.allocPrint(a, "tool.ini line {d} is no key = value line", .{n}) };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.startsWith(u8, key, "param ")) {
            try params.append(a, .{ .name = std.mem.trim(u8, key["param ".len..], " \t"), .description = value });
            continue;
        }
        const at: usize = for ([_][]const u8{ "description", "run", "check", "seconds" }, 0..) |k, i| {
            if (std.mem.eql(u8, key, k)) break i;
        } else return .{ .why = try std.fmt.allocPrint(a, "tool.ini line {d} has a key harness doesn't know: {s} (description, run, check, seconds, param NAME)", .{ n, util.cut(key, 40) }) };
        if (seen[at]) return .{ .why = try std.fmt.allocPrint(a, "tool.ini line {d} gives {s} a second time", .{ n, key }) };
        seen[at] = true;
        switch (at) {
            0 => tl.description = value,
            1 => tl.run = value,
            2 => tl.check = value,
            else => tl.seconds = std.fmt.parseInt(u32, value, 10) catch return .{ .why = try std.fmt.allocPrint(a, "tool.ini line {d}: seconds is a number from 1 to {d}", .{ n, max_seconds }) },
        }
    }
    tl.params = params.items;
    if (try fieldsWhy(a, tl)) |why| return .{ .why = try std.fmt.allocPrint(a, "tool.ini: {s}", .{why}) };
    return .{ .tool = tl };
}

fn lessFile(_: void, x: File, y: File) bool {
    return std.mem.order(u8, x.path, y.path) == .lt;
}

/// Why these files (beside `tool.ini`) can't be a tool's; null: they can.
fn filesWhy(a: Allocator, ini_len: usize, files: []const File) !?[]const u8 {
    if (files.len > max_files) return try std.fmt.allocPrint(a, "a tool has at most {d} files beside tool.ini ({d} here)", .{ max_files, files.len });
    var total: usize = ini_len;
    for (files, 0..) |f, i| {
        if (try pathWhy(a, f.path)) |why| return why;
        if (std.ascii.eqlIgnoreCase(f.path, ini_name)) return "harness writes tool.ini itself, from description, run, check, params and seconds";
        if (f.text.len > max_file) return try std.fmt.allocPrint(a, "{s} is {d} bytes: a file is at most {d} KB", .{ f.path, f.text.len, max_file / 1024 });
        total += f.text.len;
        for (files[0..i]) |g| {
            // one file on a volume that ignores case
            if (std.ascii.eqlIgnoreCase(g.path, f.path)) return try std.fmt.allocPrint(a, "{s} is there twice", .{f.path});
            // a file can't be a folder too
            const short, const long = if (g.path.len < f.path.len) .{ g.path, f.path } else .{ f.path, g.path };
            if (long.len > short.len and long[short.len] == '/' and std.ascii.eqlIgnoreCase(long[0..short.len], short))
                return try std.fmt.allocPrint(a, "{s} is a file and a folder at once", .{short});
        }
    }
    if (total > max_tool) return try std.fmt.allocPrint(a, "the tool is {d} bytes in all: at most 1 MB", .{total});
    return null;
}

/// A tool from `tool_save`'s input (`name`, `description`, `run`, `check`,
/// `params`, `files`, `seconds`), with `tool.ini` written and the files in
/// the order they are kept; or why it can't be saved.
pub fn fromInput(a: Allocator, input_json: []const u8) !Read {
    const v = std.json.parseFromSliceLeaky(jv.Value, a, input_json, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch
        return .{ .why = "the tool's input must be JSON with each field once" };
    if (v != .object) return .{ .why = "the tool's input must be a JSON object" };
    var tl: Tool = .{
        .name = jv.str(jv.get(v, "name")) orelse return .{ .why = "tool_save needs name" },
        .description = jv.str(jv.get(v, "description")) orelse return .{ .why = "tool_save needs description: one line, what the tool does" },
        .run = jv.str(jv.get(v, "run")) orelse return .{ .why = "tool_save needs run: the command that runs the tool" },
        .check = jv.str(jv.get(v, "check")) orelse return .{ .why = "tool_save needs check: a command that tests the tool and exits 0 when it works" },
    };
    if (jv.get(v, "seconds")) |s| {
        const n = jv.int(s) orelse return .{ .why = try std.fmt.allocPrint(a, "seconds is 1 to {d}", .{max_seconds}) };
        if (n < 1 or n > max_seconds) return .{ .why = try std.fmt.allocPrint(a, "seconds is 1 to {d}", .{max_seconds}) };
        tl.seconds = @intCast(n);
    }
    var params: std.ArrayList(Param) = .empty;
    if (jv.get(v, "params")) |p| {
        if (p != .object) return .{ .why = "params is an object: each param's name and one line saying what it is" };
        var it = p.object.iterator();
        while (it.next()) |e| try params.append(a, .{ .name = e.key_ptr.*, .description = jv.str(e.value_ptr.*) orelse return .{ .why = "params is an object: each param's name and one line saying what it is" } });
    }
    tl.params = params.items;
    if (try fieldsWhy(a, tl)) |why| return .{ .why = why };
    var files: std.ArrayList(File) = .empty;
    if (jv.get(v, "files")) |f| {
        if (f != .object) return .{ .why = "files is an object: each file's path and its text" };
        var it = f.object.iterator();
        while (it.next()) |e| try files.append(a, .{ .path = e.key_ptr.*, .text = jv.str(e.value_ptr.*) orelse return .{ .why = "files is an object: each file's path and its text" } });
    }
    const ini_text = try iniText(a, tl);
    if (try filesWhy(a, ini_text.len, files.items)) |why| return .{ .why = why };
    std.mem.sort(File, files.items, {}, lessFile);
    try files.insert(a, 0, .{ .path = ini_name, .text = ini_text });
    tl.files = files.items;
    return .{ .tool = tl };
}

/// The SHA-256 (hex) of a tool's files: each one's path, length and bytes,
/// in the order of the paths. Two folders that hold the same files have
/// the same one; a file changed, added or gone gives another.
pub fn digest(a: Allocator, files: []const File) ![64]u8 {
    const sorted = try a.dupe(File, files);
    std.mem.sort(File, sorted, {}, lessFile);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted) |f| {
        h.update(f.path);
        h.update(&.{0});
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, f.text.len, .little);
        h.update(&len);
        h.update(f.text);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// A folder's files, or why it is no tool's folder.
const Folder = union(enum) { files: []File, why: []const u8 };

/// Every file under `folder` (`/` between the parts of its path). A link,
/// or anything else that is neither a file nor a folder, a file over 256
/// KB, more than a tool may hold: why, and nothing is read further.
fn readFolder(io: Io, a: Allocator, folder: []const u8) !Folder {
    return readFolderAs(io, a, folder, true);
}

/// `readFolder` without the files' bytes (each `text` is empty): the same
/// folders are refused, by each file's kind and size.
fn readShape(io: Io, a: Allocator, folder: []const u8) !Folder {
    return readFolderAs(io, a, folder, false);
}

fn readFolderAs(io: Io, a: Allocator, folder: []const u8, contents: bool) !Folder {
    const top = Io.Dir.cwd().statFile(io, folder, .{ .follow_symlinks = false }) catch return .{ .why = "its folder is not there" };
    if (top.kind != .directory) return .{ .why = "its folder is a link or a file: a tool is a folder of its own" };
    var out: std.ArrayList(File) = .empty;
    var total: usize = 0;
    if (try readInto(io, a, folder, "", 1, &out, &total, contents)) |why| return .{ .why = why };
    std.mem.sort(File, out.items, {}, lessFile);
    return .{ .files = out.items };
}

fn readInto(io: Io, a: Allocator, folder: []const u8, prefix: []const u8, depth: usize, out: *std.ArrayList(File), total: *usize, contents: bool) !?[]const u8 {
    var d = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |e| return try std.fmt.allocPrint(a, "its folder {s} can't be read ({s})", .{ prefix, @errorName(e) });
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch |e| return try std.fmt.allocPrint(a, "its folder {s} can't be read ({s})", .{ prefix, @errorName(e) })) |e| {
        const rel = if (prefix.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, e.name });
        // as it is, never what a link points to
        const st = d.statFile(io, e.name, .{ .follow_symlinks = false }) catch |err| return try std.fmt.allocPrint(a, "{s} can't be read ({s})", .{ rel, @errorName(err) });
        switch (st.kind) {
            .directory => {
                if (depth >= max_depth) return try std.fmt.allocPrint(a, "{s} is more than {d} folders deep", .{ rel, max_depth - 1 });
                if (try pathWhy(a, rel)) |why| return why;
                if (try readInto(io, a, try std.fs.path.join(a, &.{ folder, e.name }), rel, depth + 1, out, total, contents)) |why| return why;
            },
            .file => {
                if (!std.mem.eql(u8, rel, ini_name)) if (try pathWhy(a, rel)) |why| return why;
                if (st.size > max_file) return try std.fmt.allocPrint(a, "{s} is {d} bytes: a file is at most {d} KB", .{ rel, st.size, max_file / 1024 });
                if (out.items.len > max_files) return try std.fmt.allocPrint(a, "it holds more than {d} files beside tool.ini", .{max_files});
                const text: []const u8 = if (!contents) "" else d.readFileAlloc(io, e.name, a, .limited(max_file)) catch |err| return try std.fmt.allocPrint(a, "{s} can't be read ({s})", .{ rel, @errorName(err) });
                total.* += if (contents) text.len else @as(usize, @intCast(st.size));
                if (total.* > max_tool) return "it is over 1 MB in all";
                try out.append(a, .{ .path = rel, .text = text });
            },
            else => return try std.fmt.allocPrint(a, "{s} is a link (or no file at all): a tool holds only files and folders of its own", .{rel}),
        }
    }
    return null;
}

/// Writes `files` into the new folder `folder` (it must not be there), as
/// they are: the bytes given, no more. A file that starts with `#!` may be
/// run as a program.
fn writeFiles(io: Io, a: Allocator, folder: []const u8, files: []const File) !void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(folder)) |up| try cwd.createDirPath(io, up);
    try cwd.createDir(io, folder, private_dir);
    for (files) |f| {
        const native = try a.dupe(u8, f.path);
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
        const p = try std.fs.path.join(a, &.{ folder, native });
        if (std.fs.path.dirname(p)) |up| try cwd.createDirPath(io, up);
        const script = !is_windows and std.mem.startsWith(u8, f.text, "#!");
        var file = try cwd.createFile(io, p, .{ .exclusive = true, .permissions = if (script) private_dir else util.private_file });
        defer file.close(io);
        try file.writeStreamingAll(io, f.text);
    }
}

/// Only the owner reads the tools' folders (as `agents/`).
const private_dir: Io.File.Permissions = if (is_windows) .default_dir else .fromMode(0o700);

/// The tool `name` as it is installed: its lines and every file, within a
/// tool's limits; or why it is none.
pub fn load(io: Io, a: Allocator, dir: []const u8, name: []const u8) !Read {
    if (!validName(name)) return .{ .why = name_rule };
    const files = switch (try readFolder(io, a, try std.fs.path.join(a, &.{ dir, name }))) {
        .why => |w| return .{ .why = w },
        .files => |f| f,
    };
    return ofFiles(a, name, files);
}

/// The tool `name` from its files as a setup file carries them (`tool.ini`
/// among them, each path inside the tool's folder): what `load` says of
/// the same files in a folder, without the disk.
pub fn fromFiles(a: Allocator, name: []const u8, given: []const File) !Read {
    if (!validName(name)) return .{ .why = name_rule };
    const files = try a.dupe(File, given);
    std.mem.sort(File, files, {}, lessFile);
    return ofFiles(a, name, files);
}

/// `files` (sorted by path) as the tool `name`: `tool.ini` first, the
/// others within a tool's limits.
fn ofFiles(a: Allocator, name: []const u8, files: []File) !Read {
    const at = for (files, 0..) |f, i| {
        if (std.mem.eql(u8, f.path, ini_name)) break i;
    } else return .{ .why = "it has no tool.ini" };
    var tl = switch (try parseIni(a, name, files[at].text)) {
        .why => |w| return .{ .why = w },
        .tool => |x| x,
    };
    const first = files[at];
    std.mem.copyBackwards(File, files[1 .. at + 1], files[0..at]);
    files[0] = first;
    if (try filesWhy(a, first.text.len, files[1..])) |why| return .{ .why = why };
    tl.files = files;
    return .{ .tool = tl };
}

/// Why a tool a setup file brought in is not offered (`{s}`: its name).
pub const unchecked_why = "a setup file brought it in and its check has not run here (harness tool check {s} runs it)";

/// Where the digests of a tool's unchecked files are kept:
/// `state/tools/NAME/unchecked`, one to a line. A setup file's import
/// (setupfile.zig) writes the digest of each tool it brings in; while the
/// tool's files are one of those it is not offered. Its check passing in
/// the sandbox (`harness tool check NAME`, or a save) takes it out.
pub fn uncheckedPath(a: Allocator, s: Setup, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ s.state, name, "unchecked" });
}

fn uncheckedList(io: Io, a: Allocator, s: Setup, name: []const u8) []const []const u8 {
    if (s.state.len == 0 or !validName(name)) return &.{};
    const p = uncheckedPath(a, s, name) catch return &.{};
    const text = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(64 * 1024)) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |d| out.append(a, d) catch return out.items;
    return out.items;
}

/// Whether the tool `name` is one a setup file brought in that no check
/// passed for here: its files as they are now are one of the unchecked
/// sets (or can't be read to tell).
pub fn unchecked(io: Io, a: Allocator, s: Setup, name: []const u8) bool {
    const all = uncheckedList(io, a, s, name);
    if (all.len == 0) return false;
    const now = (installedDigest(io, a, s.dir, name) catch return true) orelse return true;
    for (all) |d| if (std.mem.eql(u8, d, &now)) return true;
    return false;
}

/// Adds `sha` (a digest of the tool's files) to `name`'s unchecked sets.
pub fn markUnchecked(io: Io, a: Allocator, s: Setup, name: []const u8, sha: []const u8) !void {
    const p = try uncheckedPath(a, s, name);
    _ = try Io.Dir.cwd().createDirPathStatus(io, std.fs.path.dirname(p).?, private_dir);
    const all = uncheckedList(io, a, s, name);
    for (all) |d| if (std.mem.eql(u8, d, sha)) return;
    var out: std.ArrayList(u8) = .empty;
    for (all) |d| try out.print(a, "{s}\n", .{d});
    try out.print(a, "{s}\n", .{sha});
    try util.writeReplace(io, p, out.items);
}

/// Takes `sha` out of `name`'s unchecked sets: its check passed.
pub fn clearUnchecked(io: Io, a: Allocator, s: Setup, name: []const u8, sha: []const u8) !void {
    const all = uncheckedList(io, a, s, name);
    if (all.len == 0) return;
    var out: std.ArrayList(u8) = .empty;
    for (all) |d| if (!std.mem.eql(u8, d, sha)) try out.print(a, "{s}\n", .{d});
    const p = try uncheckedPath(a, s, name);
    if (out.items.len == 0) return Io.Dir.cwd().deleteFile(io, p) catch |e| if (e != error.FileNotFound) return e;
    try util.writeReplace(io, p, out.items);
}

/// What `harness tool check NAME` found.
pub const Checked = struct { passed: bool, said: []const u8 };

/// Runs the installed tool `name`'s check in its sandbox, as `tool_save`
/// runs it before a save: in a scratch folder that holds its files and
/// nothing else, without the network. Passed, those files are no longer
/// unchecked, and the tool is offered.
pub fn checkInstalled(tenv: tools.Env, a: Allocator, s: Setup, data: []const u8, owner_home: []const u8, name: []const u8) !Checked {
    const io = tenv.io;
    const tl = switch (try load(io, a, s.dir, name)) {
        .why => |w| return .{ .passed = false, .said = try std.fmt.allocPrint(a, "tools/{s} does not read as a tool: {s}", .{ util.cut(name, 64), w }) },
        .tool => |x| x,
    };
    if (try sandbox.unavailable(io, a)) |why| return .{ .passed = false, .said = try std.fmt.allocPrint(a, "No sandbox can run on this machine ({s}), and a tool's check runs only in one: tools/{s} stays not offered.", .{ why, name }) };
    const sha = try digest(a, tl.files);
    var env = tenv;
    env.shell_seconds = tl.seconds;
    const out = try runBoxed(env, a, .{ .runs = s.runs, .data = data, .owner_home = owner_home, .files = tl.files, .command = tl.check, .seconds = tl.seconds });
    const tail = lastLines(out.text, 20, 1500);
    if (out.is_error) return .{ .passed = false, .said = try std.fmt.allocPrint(a, "The check of {s} ({s}) did not pass: it is not offered. It said:\n{s}", .{ name, tl.check, tail }) };
    try clearUnchecked(io, a, s, name, &sha);
    return .{ .passed = true, .said = try std.fmt.allocPrint(a, "The check of {s} ({s}) passed in the sandbox: it is offered from the next run. Its last lines:\n{s}", .{ name, tl.check, tail }) };
}

/// Whether there is a folder for the tool `name` (one that reads or not).
pub fn installed(io: Io, a: Allocator, dir: []const u8, name: []const u8) !bool {
    if (!validName(name)) return false;
    _ = Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ dir, name }), .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// The digest of the tool `name` as it is installed; null: there is none
/// that reads as a folder of files.
pub fn installedDigest(io: Io, a: Allocator, dir: []const u8, name: []const u8) !?[64]u8 {
    if (!validName(name)) return null;
    return switch (try readFolder(io, a, try std.fs.path.join(a, &.{ dir, name }))) {
        .why => null,
        .files => |f| try digest(a, f),
    };
}

/// The folders of `dir` with a tool's name, in the order of their names.
fn toolNames(io: Io, a: Allocator, dir: []const u8) ![]const []const u8 {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (!validName(e.name)) continue;
        const st = d.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) try out.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

/// Why no tool `name` can be added now (the most are installed and it
/// would be one more); null: it can.
pub fn fullWhy(io: Io, a: Allocator, dir: []const u8, name: []const u8) !?[]const u8 {
    const all = try toolNames(io, a, dir);
    for (all) |n| if (std.mem.eql(u8, n, name)) return null;
    if (all.len < max_tools) return null;
    return try std.fmt.allocPrint(a, "there are {d} tools already, the most there can be: /owntool rm NAME removes one", .{all.len});
}

/// A tool as `/owntools` lists it: one that doesn't read says why.
pub const Listed = struct {
    name: []const u8,
    description: []const u8 = "",
    files: usize = 0,
    bytes: usize = 0,
    seconds: u32 = 0,
    why: []const u8 = "",
};

/// Every tool's folder, in the order of the names.
pub fn list(io: Io, a: Allocator, s: Setup) ![]const Listed {
    const dir = s.dir;
    const all = try toolNames(io, a, dir);
    const out = try a.alloc(Listed, all.len);
    for (all, out, 0..) |n, *o, i| {
        o.* = switch (try load(io, a, dir, n)) {
            .why => |w| .{ .name = n, .why = w },
            .tool => |tl| blk: {
                var bytes: usize = 0;
                for (tl.files) |f| bytes += f.text.len;
                break :blk .{ .name = n, .description = tl.description, .files = tl.files.len - 1, .bytes = bytes, .seconds = tl.seconds };
            },
        };
        // past the most there can be (a folder put there by hand)
        if (i >= max_tools and o.why.len == 0) o.why = try std.fmt.allocPrint(a, "it is past the {d} tools there can be: not offered", .{max_tools});
        if (o.why.len == 0 and unchecked(io, a, s, n)) o.why = try std.fmt.allocPrint(a, unchecked_why, .{n});
    }
    return out;
}

/// A tool as a run's model is offered it.
pub const Offered = struct {
    name: []const u8,
    def: model.ToolDef,
};

/// What the model is told a tool takes: each param a string.
fn schemaOf(a: Allocator, tl: Tool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"type\":\"object\",\"properties\":{");
    for (tl.params, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        try util.jsonString(&out, a, p.name);
        try out.appendSlice(a, ":{\"type\":\"string\",\"description\":");
        try util.jsonString(&out, a, p.description);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "}}");
    return out.items;
}

/// The tools installed now that read, the first 20 by name, as the model
/// is offered them (`own__NAME`, with what `tool.ini` says). One whose
/// folder a call would refuse (a link in it, a file past a limit, a
/// `tool.ini` that doesn't read) is not offered: the folder is looked at
/// as `load` reads it, without reading the files' bytes. A folder that
/// can't be listed offers none.
pub fn offered(io: Io, a: Allocator, s: Setup) []const Offered {
    const dir = s.dir;
    if (dir.len == 0) return &.{};
    const all = toolNames(io, a, dir) catch return &.{};
    var out: std.ArrayList(Offered) = .empty;
    for (all[0..@min(all.len, max_tools)]) |n| {
        const folder = std.fs.path.join(a, &.{ dir, n }) catch continue;
        const files = switch (readShape(io, a, folder) catch continue) {
            .why => continue,
            .files => |f| f,
        };
        var rest: std.ArrayList(File) = .empty;
        for (files) |f| if (!std.mem.eql(u8, f.path, ini_name)) rest.append(a, f) catch continue;
        if (rest.items.len == files.len) continue;
        const text = Io.Dir.cwd().readFileAlloc(io, std.fs.path.join(a, &.{ folder, ini_name }) catch continue, a, .limited(max_file)) catch continue;
        const tl = switch (parseIni(a, n, text) catch continue) {
            .why => continue,
            .tool => |x| x,
        };
        if ((filesWhy(a, text.len, rest.items) catch continue) != null) continue;
        // brought in by a setup file, and never checked here
        if (unchecked(io, a, s, n)) continue;
        out.append(a, .{ .name = n, .def = .{
            .name = modelName(a, n) catch continue,
            .description = std.fmt.allocPrint(a, "{s} (A tool you wrote. It gets these params as JSON on its standard input, sees only its own files, and answers with what it prints.)", .{tl.description}) catch continue,
            .schema_json = schemaOf(a, tl) catch continue,
        } }) catch continue;
    }
    return out.items;
}

fn versionsDir(a: Allocator, state: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ state, name, "versions" });
}

/// The kept versions of `name` (folders of `state/tools/NAME/versions/`),
/// oldest first.
pub fn versions(io: Io, a: Allocator, state: []const u8, name: []const u8) ![]const []const u8 {
    return folderNames(io, a, try versionsDir(a, state, name));
}

/// The folders of `dir`, in the order of their names.
fn folderNames(io: Io, a: Allocator, dir: []const u8) ![]const []const u8 {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| if (e.kind == .directory) try out.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

/// Moves the folder `from` into `state/tools/NAME/versions/` as its newest
/// (`20261208T140211Z-001`, so the names sort in time order). Returns where
/// it is now. None is dropped here: `pruneVersions` does that once the
/// change it was kept for is done (a version moved back stays one).
fn keepVersion(io: Io, a: Allocator, state: []const u8, name: []const u8, from: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const vdir = try versionsDir(a, state, name);
    try cwd.createDirPath(io, vdir);
    var tb: [20]u8 = undefined;
    const iso = util.isoTime(&tb, util.nowSeconds(io));
    var stamp: [16]u8 = undefined;
    var n: usize = 0;
    for (iso) |c| if (c != '-' and c != ':') {
        stamp[n] = c;
        n += 1;
    };
    const before = try folderNames(io, a, vdir);
    // after the last of this second
    var last: u32 = 0;
    for (before) |v| {
        if (!std.mem.startsWith(u8, v, stamp[0..n]) or v.len <= n + 1) continue;
        last = @max(last, std.fmt.parseInt(u32, v[n + 1 ..], 10) catch 0);
    }
    const to = try std.fs.path.join(a, &.{ vdir, try std.fmt.allocPrint(a, "{s}-{d:0>3}", .{ stamp[0..n], last + 1 }) });
    try renameWaiting(io, from, to);
    return to;
}

/// Drops all but the last 10 versions of `name`.
fn pruneVersions(io: Io, a: Allocator, state: []const u8, name: []const u8) void {
    const vdir = versionsDir(a, state, name) catch return;
    const all = folderNames(io, a, vdir) catch return;
    if (all.len <= keep_versions) return;
    for (all[0 .. all.len - keep_versions]) |old| Io.Dir.cwd().deleteTree(io, std.fs.path.join(a, &.{ vdir, old }) catch return) catch {};
}

/// The folders a save or an undo writes beside the tools before they are
/// put in place (`.new-…`): any there while the lock is held were left by
/// one that did not end (harness stopped mid-way), and go.
fn sweepNew(io: Io, a: Allocator, dir: []const u8) void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var left: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .directory and std.mem.startsWith(u8, e.name, ".new-")) left.append(a, a.dupe(u8, e.name) catch return) catch return;
    }
    for (left.items) |n| d.deleteTree(io, n) catch {};
}

/// The lock across processes (the daemon, and `harness tool rm` at a
/// terminal), on `state/tools/.lock`, taken after `lock`: held, or null
/// when another holds it for longer than 2 s.
fn takeFileLock(io: Io, a: Allocator, s: Setup) ?Io.File {
    const cwd = Io.Dir.cwd();
    _ = cwd.createDirPathStatus(io, s.state, private_dir) catch return null;
    const path = std.fs.path.join(a, &.{ s.state, ".lock" }) catch return null;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        return cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = util.private_file }) catch |e| switch (e) {
            error.WouldBlock => {
                if (tries >= 100) return null;
                io.sleep(.fromMilliseconds(20), .awake) catch {};
                continue;
            },
            else => return null,
        };
    }
}

const busy = "another harness process is changing the tools; try again in a moment";

/// A rename, tried again for up to 2 s on Windows while another program
/// holds a file of the folder open.
fn renameWaiting(io: Io, from: []const u8, to: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var waited: u32 = 0;
    while (true) {
        if (cwd.rename(from, cwd, to, io)) |_| return else |e| {
            const held = is_windows and (e == error.AccessDenied or e == error.Unexpected);
            if (!held or waited >= 2000) return e;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        waited += 50;
    }
}

fn randomName(io: Io, a: Allocator, comptime prefix: []const u8) ![]const u8 {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    return std.fmt.allocPrint(a, prefix ++ "{s}", .{&std.fmt.bytesToHex(rnd, .lower)});
}

/// What installing a tool did, or why it did nothing.
pub const Installed = struct {
    why: ?[]const u8 = null,
    /// It took the place of one, now in `state/tools/NAME/versions/`.
    replaced: bool = false,
    /// The digest of the one it replaced; "" when that one did not read.
    was: []const u8 = "",
};

/// Writes `tl`'s files as `tools/NAME/` when what is then on the disk has
/// the digest `sha` (the files that were checked): written beside it
/// first, read back, and only then put in place. One it replaces is kept
/// in its versions first. Anything else: nothing is installed, and what
/// was there stays.
pub fn install(io: Io, a: Allocator, s: Setup, tl: Tool, sha: []const u8) !Installed {
    const cwd = Io.Dir.cwd();
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const held = takeFileLock(io, a, s) orelse return .{ .why = busy ++ ": nothing is installed" };
    defer held.close(io);
    _ = cwd.createDirPathStatus(io, s.dir, private_dir) catch |e| return .{ .why = try std.fmt.allocPrint(a, "the tools' folder could not be made ({s})", .{@errorName(e)}) };
    sweepNew(io, a, s.dir);
    if (try fullWhy(io, a, s.dir, tl.name)) |why| return .{ .why = why };
    // a name no tool has, so no run lists it
    const tmp = try std.fs.path.join(a, &.{ s.dir, try randomName(io, a, ".new-") });
    writeFiles(io, a, tmp, tl.files) catch |e| {
        cwd.deleteTree(io, tmp) catch {};
        return .{ .why = try std.fmt.allocPrint(a, "its files could not be written ({s})", .{@errorName(e)}) };
    };
    const written: ?[64]u8 = switch (try readFolder(io, a, tmp)) {
        .why => null,
        .files => |f| try digest(a, f),
    };
    if (written == null or !std.mem.eql(u8, &written.?, sha)) {
        cwd.deleteTree(io, tmp) catch {};
        return .{ .why = "what was written is not what was checked: nothing is installed" };
    }
    const place = try std.fs.path.join(a, &.{ s.dir, tl.name });
    var done: Installed = .{};
    var kept: []const u8 = "";
    if (cwd.statFile(io, place, .{ .follow_symlinks = false })) |_| {
        done.replaced = true;
        if (try installedDigest(io, a, s.dir, tl.name)) |d| done.was = try a.dupe(u8, &d);
        kept = keepVersion(io, a, s.state, tl.name, place) catch |e| {
            cwd.deleteTree(io, tmp) catch {};
            return .{ .why = try std.fmt.allocPrint(a, "the tool it replaces could not be kept ({s}): nothing is installed", .{@errorName(e)}) };
        };
    } else |_| {}
    putInPlace(io, tmp, place) catch |e| {
        cwd.deleteTree(io, tmp) catch {};
        // the one it replaced comes back
        if (kept.len > 0) renameWaiting(io, kept, place) catch {};
        return .{ .why = try std.fmt.allocPrint(a, "it could not be put in place ({s}): nothing is installed", .{@errorName(e)}) };
    };
    if (kept.len > 0) pruneVersions(io, a, s.state, tl.name);
    // these files' check passed: they are no setup file's unchecked ones
    clearUnchecked(io, a, s, tl.name, sha) catch {};
    return done;
}

/// The rename that puts a new tool's folder in place.
fn putInPlace(io: Io, tmp: []const u8, place: []const u8) !void {
    if (builtin.is_test and put_in_place_fails) return error.AccessDenied;
    return renameWaiting(io, tmp, place);
}

/// Removes the tool `name`: its folder goes to its versions (the last 10
/// are kept). Null, or why nothing was removed.
pub fn remove(io: Io, a: Allocator, s: Setup, name: []const u8) !?[]const u8 {
    if (!validName(name)) return "No such tool.";
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const held = takeFileLock(io, a, s) orelse return "Not removed: " ++ busy ++ ".";
    defer held.close(io);
    const place = try std.fs.path.join(a, &.{ s.dir, name });
    _ = Io.Dir.cwd().statFile(io, place, .{ .follow_symlinks = false }) catch return "No such tool.";
    _ = keepVersion(io, a, s.state, name, place) catch |e| return try std.fmt.allocPrint(a, "Not removed: its folder could not be moved to state/tools/{s}/versions/ ({s}).", .{ name, @errorName(e) });
    pruneVersions(io, a, s.state, name);
    return null;
}

/// Puts back the kept version of `name` whose digest is `was` (the newest
/// such): written beside the tool, read back, then put in place, the
/// folder there now kept as a version too. Null, or why nothing changed.
pub fn restore(io: Io, a: Allocator, s: Setup, name: []const u8, was: []const u8) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const held = takeFileLock(io, a, s) orelse return "Nothing undone: " ++ busy ++ ".";
    defer held.close(io);
    sweepNew(io, a, s.dir);
    const vdir = try versionsDir(a, s.state, name);
    const all = try folderNames(io, a, vdir);
    var i = all.len;
    const files: []File = while (i > 0) : (i -= 1) {
        switch (try readFolder(io, a, try std.fs.path.join(a, &.{ vdir, all[i - 1] }))) {
            .why => {},
            .files => |f| if (std.mem.eql(u8, &(try digest(a, f)), was)) break f,
        }
    } else return try std.fmt.allocPrint(a, "The tool that save replaced is not kept any more (state/tools/{s}/versions/ holds the last {d}): nothing undone.", .{ name, keep_versions });
    const tmp = try std.fs.path.join(a, &.{ s.dir, try randomName(io, a, ".new-") });
    writeFiles(io, a, tmp, files) catch |e| {
        cwd.deleteTree(io, tmp) catch {};
        return try std.fmt.allocPrint(a, "Nothing undone: its files could not be written ({s}).", .{@errorName(e)});
    };
    const written: ?[64]u8 = switch (try readFolder(io, a, tmp)) {
        .why => null,
        .files => |f| try digest(a, f),
    };
    if (written == null or !std.mem.eql(u8, &written.?, was)) {
        cwd.deleteTree(io, tmp) catch {};
        return "Nothing undone: what was written is not the tool that save replaced.";
    }
    const place = try std.fs.path.join(a, &.{ s.dir, name });
    const kept = keepVersion(io, a, s.state, name, place) catch |e| {
        cwd.deleteTree(io, tmp) catch {};
        return try std.fmt.allocPrint(a, "Nothing undone: the tool as it is now could not be kept ({s}).", .{@errorName(e)});
    };
    putInPlace(io, tmp, place) catch |e| {
        cwd.deleteTree(io, tmp) catch {};
        renameWaiting(io, kept, place) catch {};
        return try std.fmt.allocPrint(a, "Nothing undone: it could not be put in place ({s}).", .{@errorName(e)});
    };
    pruneVersions(io, a, s.state, name);
    return null;
}

/// One tool in full, as `/owntool NAME` and `harness tool show NAME` give
/// it: `tool.ini`, each file's name and size, its kept versions.
pub fn showText(io: Io, a: Allocator, s: Setup, name: []const u8) ![]const u8 {
    const tl = switch (try load(io, a, s.dir, name)) {
        .why => |w| {
            if (validName(name)) if (Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ s.dir, name }), .{ .follow_symlinks = false })) |_|
                return std.fmt.allocPrint(a, "tools/{s} does not read as a tool: {s}. It is not offered. /owntool rm {s} removes it.", .{ name, w, name })
            else |_| {};
            return "No such tool. /owntools lists them.";
        },
        .tool => |x| x,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} (the model calls it " ++ model_prefix ++ "{s}; a definition's tools name it own/{s})\ntool.ini:\n{s}", .{ name, name, name, tl.ini() });
    try out.appendSlice(a, try filesText(a, tl));
    if (unchecked(io, a, s, name)) try out.print(a, "\nNot offered: " ++ unchecked_why ++ ".", .{name});
    const kept = try versions(io, a, s.state, name);
    if (kept.len > 0) try out.print(a, "\n{d} earlier version{s} in state/tools/{s}/versions/.", .{ kept.len, if (kept.len == 1) "" else "s", name });
    return out.items;
}

/// "Files:" and each file beside `tool.ini` with its size, one to a line.
pub fn filesText(a: Allocator, tl: Tool) ![]const u8 {
    if (tl.files.len <= 1) return "Files: none beside tool.ini.";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Files:");
    for (tl.files[1..]) |f| try out.print(a, "\n  {s}, {d} bytes", .{ f.path, f.text.len });
    return out.items;
}

/// The list as `/owntools` and `harness tool list` give it.
pub fn listText(io: Io, a: Allocator, s: Setup) ![]const u8 {
    const all = try list(io, a, s);
    if (all.len == 0) return "No tools yet. The agent saves one with tool_save: harness runs its check in a sandbox first, then asks you.";
    var out: std.ArrayList(u8) = .empty;
    for (all) |l| {
        if (l.why.len > 0)
            try out.print(a, "{s}: not offered: {s}\n", .{ l.name, l.why })
        else
            try out.print(a, "{s}: {s} ({d} file{s}, {d} bytes, {d} s at most)\n", .{ l.name, l.description, l.files, if (l.files == 1) "" else "s", l.bytes, l.seconds });
    }
    return out.items;
}

/// The sandbox a tool's check and its calls run in: no network, nothing to
/// read but the system's programs, its scratch folder as its workspace and
/// a home made for that one run.
pub const box: environments.Env = .{ .name = "own-tool", .line = 0, .kind = .sandbox, .workspace = .rw, .network = false };

/// `command` with the call's input on its standard input, as the sandbox's
/// shell reads it (/bin/sh; cmd.exe on Windows).
pub fn withInput(a: Allocator, command: []const u8) ![]const u8 {
    if (is_windows) return std.fmt.allocPrint(a, "({s}) < " ++ input_name, .{command});
    return std.fmt.allocPrint(a, "exec < " ++ input_name ++ "\n{s}", .{command});
}

/// One run of a tool's `check` or `run`.
pub const Boxed = struct {
    /// Where its scratch folder is made (`state/toolruns`).
    runs: []const u8,
    /// The data folder: never seen from inside (on Windows the sandbox's
    /// name is made from it).
    data: []const u8,
    owner_home: []const u8 = "",
    /// The tool's files: all the scratch folder holds.
    files: []const File,
    /// One command line: the tool's `check`, or its `run`.
    command: []const u8,
    /// What `command` reads on its standard input; null: nothing.
    input: ?[]const u8 = null,
    seconds: u32,
};

/// A scratch folder left by a run that did not end (harness was stopped)
/// is removed once it is this old.
const stale_ms = 30 * 60 * 1000;

/// Runs `o.command` in a new scratch folder that holds `o.files` and
/// nothing else, under `tenv`'s limits (output size, masking, stop) and
/// `o.seconds`, in the sandbox `box`: an environment of its own, made for
/// this run and removed after it, with what the command wrote. The files
/// written are read back first: a scratch folder that is not what was
/// asked for runs nothing.
pub fn runBoxed(tenv: tools.Env, a: Allocator, o: Boxed) !tools.Output {
    const io = tenv.io;
    const cwd = Io.Dir.cwd();
    _ = cwd.createDirPathStatus(io, o.runs, private_dir) catch |e| return .{ .text = try std.fmt.allocPrint(a, "not run: its scratch folder could not be made ({s})", .{@errorName(e)}), .is_error = true };
    sweepStale(io, a, o.runs, o.data);
    const id = try randomName(io, a, "r");
    const made = try std.fs.path.join(a, &.{ o.runs, id });
    const profile = try sandbox.profileName(a, o.data, try std.fmt.allocPrint(a, "own-{s}", .{id}));
    defer drop(io, a, made, profile);
    const files_dir = try std.fs.path.join(a, &.{ made, "files" });
    writeFiles(io, a, files_dir, o.files) catch |e| return .{ .text = try std.fmt.allocPrint(a, "not run: its files could not be written to a scratch folder ({s})", .{@errorName(e)}), .is_error = true };
    const want = try digest(a, o.files);
    const got: ?[64]u8 = switch (try readFolder(io, a, files_dir)) {
        .why => null,
        .files => |f| try digest(a, f),
    };
    if (got == null or !std.mem.eql(u8, &got.?, &want)) return .{ .text = "not run: its scratch folder does not hold the tool's files as they are", .is_error = true };
    var command = o.command;
    if (o.input) |in| {
        cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ files_dir, input_name }), .data = in, .flags = .{ .exclusive = true, .permissions = util.private_file } }) catch |e|
            return .{ .text = try std.fmt.allocPrint(a, "not run: its input could not be written ({s})", .{@errorName(e)}), .is_error = true };
        command = try withInput(a, o.command);
    }
    var env = tenv;
    env.workspace = cwd.realPathFileAlloc(io, files_dir, a) catch files_dir;
    env.shell_seconds = @min(tenv.shell_seconds, o.seconds);
    env.read_outside = null;
    env.vars = &.{};
    return sandbox.run(env, a, .{
        .env = &box,
        .command = command,
        .workspace = env.workspace,
        .dir = cwd.realPathFileAlloc(io, made, a) catch made,
        .path_var = tenv.path_var,
        .system_vars = tenv.system_vars,
        .owner_home = o.owner_home,
        .profile = profile,
        .data = o.data,
    });
}

/// Removes a run's scratch folder with all in it (on Windows its sandbox's
/// profile and what that was given too); a file still held is tried again
/// for up to 2 s.
fn drop(io: Io, a: Allocator, dir: []const u8, profile: []const u8) void {
    var waited: u32 = 0;
    while (true) : (waited += 100) {
        if (sandbox.remove(io, a, dir, profile)) |_| return else |_| {}
        if (waited >= 2000) return;
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
}

/// Removes the scratch folders of runs that never ended.
fn sweepStale(io: Io, a: Allocator, runs: []const u8, data: []const u8) void {
    const all = folderNames(io, a, runs) catch return;
    const now_ns: i128 = @as(i128, util.nowMs(io)) * std.time.ns_per_ms;
    for (all) |n| {
        const dir = std.fs.path.join(a, &.{ runs, n }) catch return;
        const st = Io.Dir.cwd().statFile(io, dir, .{ .follow_symlinks = false }) catch continue;
        if (now_ns - st.mtime.nanoseconds < @as(i128, stale_ms) * std.time.ns_per_ms) continue;
        const profile = sandbox.profileName(a, data, std.fmt.allocPrint(a, "own-{s}", .{n}) catch return) catch return;
        sandbox.remove(io, a, dir, profile) catch {};
    }
}

/// The last `n` lines of `text`, at most `max` bytes of them (its end).
pub fn lastLines(text: []const u8, n: usize, max: usize) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    var from: usize = 0;
    var i = trimmed.len;
    var seen: usize = 0;
    while (i > 0) : (i -= 1) if (trimmed[i - 1] == '\n') {
        seen += 1;
        if (seen == n) {
            from = i;
            break;
        }
    };
    if (trimmed.len - from > max) {
        from = trimmed.len - max;
        // never inside a UTF-8 sequence
        while (from < trimmed.len and (trimmed[from] & 0xC0) == 0x80) from += 1;
    }
    return trimmed[from..];
}

const t = std.testing;
const proc = @import("proc.zig");

const Fix = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// tmp's real path.
    root: []const u8 = "",
    /// A data folder: workspace, rules, state.
    data: []const u8 = "",
    setup: Setup = .{},
    stop: std.atomic.Value(bool) = .init(false),
    path_var: []const u8 = "",
    system_vars: []const util.Var = &.{},
    output_bytes: u32 = 16384,

    fn init(f: *Fix) !void {
        f.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator) };
        const a = f.arena.allocator();
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.data = try std.fs.path.join(a, &.{ f.root, "data" });
        for ([_][]const u8{ "data/workspace", "data/state", "owner" }) |d| try f.tmp.dir.createDirPath(t.io, d);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/rules", .data = "allow shell *\n" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/state/grants", .data = "secret-grant-line\n" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/workspace/a.txt", .data = "in the workspace\n" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "owner/private.txt", .data = "the owner's own\n" });
        f.setup = .{
            .dir = try std.fs.path.join(a, &.{ f.data, "tools" }),
            .state = try std.fs.path.join(a, &.{ f.data, "state", "tools" }),
            .runs = try std.fs.path.join(a, &.{ f.data, "state", "toolruns" }),
        };
        if (is_windows) {
            // as the sandbox's own tests: the programs of Windows itself
            const sys = try proc.systemDir(a);
            f.path_var = try std.fmt.allocPrint(a, "{s};{s}", .{ sys, std.fs.path.dirname(sys).? });
            var map = try t.environ.createMap(a);
            f.system_vars = try util.pickVars(a, &map, util.system_var_names);
        } else f.path_var = "/usr/local/bin:/usr/bin:/bin";
    }

    fn deinit(f: *Fix) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn tenv(f: *Fix) tools.Env {
        return .{ .gpa = t.allocator, .io = t.io, .workspace = f.data, .stop = &f.stop, .path_var = f.path_var, .system_vars = f.system_vars, .tool_output_bytes = f.output_bytes };
    }

    /// One run in the tool's sandbox.
    fn run(f: *Fix, files: []const File, command: []const u8, input: ?[]const u8, seconds: u32) !tools.Output {
        return runBoxed(f.tenv(), f.arena.allocator(), .{ .runs = f.setup.runs, .data = f.data, .owner_home = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "owner" }), .files = files, .command = command, .input = input, .seconds = seconds });
    }

    /// No scratch folder is left.
    fn expectNoScratch(f: *Fix) !void {
        const left = try folderNames(t.io, f.arena.allocator(), f.setup.runs);
        if (left.len > 0) std.debug.print("a scratch folder is left: {s}\n", .{left[0]});
        try t.expectEqual(0, left.len);
    }
};

/// Skips where no sandbox can run (Linux without bwrap, a Mac where
/// sandbox-exec can't make one).
fn needSandbox(f: *Fix) !void {
    if (try sandbox.unavailable(t.io, f.arena.allocator())) |_| return error.SkipZigTest;
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ part, text });
        return error.TestExpectedEqual;
    }
}

fn expectNot(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) {
        std.debug.print("did not expect {s} in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

/// Why `tool_save` with this input saves nothing ("": it would).
fn whyNot(a: Allocator, input: []const u8) ![]const u8 {
    return switch (try fromInput(a, input)) {
        .why => |w| w,
        .tool => "",
    };
}

/// `tool_save`'s input for a tool `name`, with `more` after its first fields.
fn inputOf(a: Allocator, name: []const u8, more: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"description\":\"Says hello.\",\"run\":\"echo hello\",\"check\":\"echo checked\"{s}}}", .{ name, more });
}

test "a_tools_input_is_read_into_tool_ini_and_its_files_in_the_order_of_their_paths" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tl = (try fromInput(a,
        \\{"name":"csv-sum","description":" Sums one column of CSV text. ","run":"python3 main.py","check":"python3 test.py","params":{"text":"The CSV text.","column":"The column's name."},"files":{"test.py":"import main\n","main.py":"print(1)\n","lib/util.py":"x = 1\n"},"seconds":30}
    )).tool;
    try t.expectEqualStrings("csv-sum", tl.name);
    try t.expectEqualStrings("description = Sums one column of CSV text.\nrun = python3 main.py\ncheck = python3 test.py\nparam text = The CSV text.\nparam column = The column's name.\nseconds = 30\n", tl.ini());
    try t.expectEqual(4, tl.files.len);
    try t.expectEqualStrings("tool.ini", tl.files[0].path);
    try t.expectEqualStrings("lib/util.py", tl.files[1].path);
    try t.expectEqualStrings("main.py", tl.files[2].path);
    try t.expectEqualStrings("test.py", tl.files[3].path);
    try t.expectEqualStrings("Files:\n  lib/util.py, 6 bytes\n  main.py, 9 bytes\n  test.py, 12 bytes", try filesText(a, tl));
    // tool.ini reads back as the same tool
    const back = (try parseIni(a, "csv-sum", tl.ini())).tool;
    try t.expectEqualStrings("python3 main.py", back.run);
    try t.expectEqualStrings("python3 test.py", back.check);
    try t.expectEqual(30, back.seconds);
    try t.expectEqual(2, back.params.len);
    try t.expectEqualStrings("column", back.params[1].name);
    try t.expectEqualStrings(tl.ini(), try iniText(a, back));
    // the model is told its name and its params, each a string
    try t.expectEqualStrings("own__csv-sum", try modelName(a, tl.name));
    try t.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"description\":\"The CSV text.\"},\"column\":{\"type\":\"string\",\"description\":\"The column's name.\"}}}", try schemaOf(a, tl));
    // without seconds: 20; without files: tool.ini alone
    const plain = (try fromInput(a, try inputOf(a, "hello", ""))).tool;
    try t.expectEqual(default_seconds, plain.seconds);
    try t.expectEqual(1, plain.files.len);
    try t.expectEqualStrings("Files: none beside tool.ini.", try filesText(a, plain));
}

test "a_tool_over_a_limit_is_refused_with_the_limit_named" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the name
    const long_name: [33]u8 = @splat('a');
    for ([_][]const u8{ "", "Sum", "a_b", "-a", "a.b", "a/b", &long_name, "../x" }) |n|
        try t.expectEqualStrings(name_rule, try whyNot(a, try inputOf(a, n, "")));
    for ([_][]const u8{ "a", "csv-sum", long_name[0..32], "2fa" }) |n| try t.expectEqualStrings("", try whyNot(a, try inputOf(a, n, "")));
    // seconds: 1 to 120
    for ([_][]const u8{ "0", "121", "-1", "\"20\"", "1.5" }) |s|
        try t.expectEqualStrings("seconds is 1 to 120", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"seconds\":{s}", .{s}))));
    for ([_][]const u8{ "1", "120" }) |s| try t.expectEqualStrings("", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"seconds\":{s}", .{s}))));
    // no absolute paths or `..`; no name programs read as settings
    const bad = [_][2][]const u8{
        .{ "/etc/passwd", "/etc/passwd is an absolute path: a tool's files are inside its own folder" },
        .{ "C:/x.txt", "C:/x.txt is an absolute path: a tool's files are inside its own folder" },
        .{ "../x.txt", "../x.txt has a .. part: a tool's files are inside its own folder" },
        .{ "a/../../x.txt", "a/../../x.txt has a .. part: a tool's files are inside its own folder" },
        .{ "a\\\\b.txt", "a\\b.txt: a file's name is letters, digits, . _ and -, with / between folders" },
        .{ ".env", ".env: no part of a path starts with \".\"" },
        .{ "a/.git/config", "a/.git/config: no part of a path starts with \".\"" },
        .{ "a//b", "a//b: each part of a path is 1 to 64 characters" },
        .{ "nul.txt", "nul.txt: Windows keeps that name for a device" },
        .{ "a/b/c/d/e.txt", "a/b/c/d/e.txt is more than 3 folders deep" },
        .{ "tool.ini", "harness writes tool.ini itself, from description, run, check, params and seconds" },
    };
    for (bad) |b| try t.expectEqualStrings(b[1], try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"files\":{{\"{s}\":\"x\"}}", .{b[0]}))));
    try t.expectEqualStrings("A.py is there twice", try whyNot(a, try inputOf(a, "x", ",\"files\":{\"a.py\":\"x\",\"A.py\":\"y\"}")));
    try t.expectEqualStrings("lib is a file and a folder at once", try whyNot(a, try inputOf(a, "x", ",\"files\":{\"lib\":\"x\",\"lib/a.py\":\"y\"}")));
    try t.expectEqualStrings("the tool's input must be JSON with each field once", try whyNot(a, try inputOf(a, "x", ",\"files\":{\"a.py\":\"x\",\"a.py\":\"y\"}")));
    // 20 files, 256 KB a file, 1 MB a tool
    var many: std.ArrayList(u8) = .empty;
    for (0..21) |i| try many.print(a, "{s}\"f{d}.txt\":\"x\"", .{ if (i > 0) "," else "", i });
    try t.expectEqualStrings("a tool has at most 20 files beside tool.ini (21 here)", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"files\":{{{s}}}", .{many.items}))));
    const big = try a.alloc(u8, max_file + 1);
    @memset(big, 'x');
    try t.expectEqualStrings("big.txt is 262145 bytes: a file is at most 256 KB", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"files\":{{\"big.txt\":\"{s}\"}}", .{big}))));
    try t.expectEqualStrings("", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"files\":{{\"big.txt\":\"{s}\"}}", .{big[0..max_file]}))));
    var five: std.ArrayList(u8) = .empty;
    for (0..5) |i| try five.print(a, "{s}\"f{d}.txt\":\"{s}\"", .{ if (i > 0) "," else "", i, big[0..max_file] });
    try expectHas(try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"files\":{{{s}}}", .{five.items}))), "bytes in all: at most 1 MB");
    // its own lines: one line each, a check there must be
    try t.expectEqualStrings("tool_save needs check: a command that tests the tool and exits 0 when it works", try whyNot(a, "{\"name\":\"x\",\"description\":\"d\",\"run\":\"echo\"}"));
    try expectHas(try whyNot(a, "{\"name\":\"x\",\"description\":\"d\",\"run\":\"echo a\\necho b\",\"check\":\"echo\"}"), "run is one command line of 1 to 1000 bytes");
    try expectHas(try whyNot(a, "{\"name\":\"x\",\"description\":\"d\",\"run\":\"echo\",\"check\":\" \"}"), "check is one command line of 1 to 1000 bytes");
    try t.expectEqualStrings("description is one line of 1 to 300 bytes", try whyNot(a, "{\"name\":\"x\",\"description\":\"a\\nrun = evil\",\"run\":\"echo\",\"check\":\"echo\"}"));
    try expectHas(try whyNot(a, try inputOf(a, "x", ",\"params\":{\"Text\":\"x\"}")), "a param's name is 1 to 32 of a-z, 0-9 and _, a letter first");
    try expectHas(try whyNot(a, try inputOf(a, "x", ",\"params\":{\"text\":\"a\\nseconds = 120\"}")), "what param text is: one line of at most 120 bytes");
    var seventeen: std.ArrayList(u8) = .empty;
    for (0..17) |i| try seventeen.print(a, "{s}\"p{d}\":\"x\"", .{ if (i > 0) "," else "", i });
    try t.expectEqualStrings("a tool has at most 16 params", try whyNot(a, try inputOf(a, "x", try std.fmt.allocPrint(a, ",\"params\":{{{s}}}", .{seventeen.items}))));
    // a line of tool.ini that doesn't read is named
    try t.expectEqualStrings("tool.ini line 2 has a key harness doesn't know: network (description, run, check, seconds, param NAME)", (try parseIni(a, "x", "description = d\nnetwork = on\n")).why);
    try t.expectEqualStrings("tool.ini line 3 gives run a second time", (try parseIni(a, "x", "description = d\nrun = a\nrun = b\n")).why);
    try t.expectEqualStrings("tool.ini line 1 is no key = value line", (try parseIni(a, "x", "hello\n")).why);
    try t.expectEqualStrings("tool.ini: seconds is 1 to 120", (try parseIni(a, "x", "description = d\nrun = a\ncheck = b\nseconds = 500\n")).why);
}

test "a_tools_digest_is_of_all_its_files_whatever_their_order" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try digest(a, &.{ .{ .path = "a.py", .text = "x" }, .{ .path = "b.py", .text = "y" } });
    const other_order = try digest(a, &.{ .{ .path = "b.py", .text = "y" }, .{ .path = "a.py", .text = "x" } });
    try t.expectEqualStrings(&one, &other_order);
    // a byte changed, a file more, a name changed, bytes moved between a
    // name and a text, a file gone
    for ([_][]const File{
        &.{ .{ .path = "a.py", .text = "x" }, .{ .path = "b.py", .text = "z" } },
        &.{ .{ .path = "a.py", .text = "x" }, .{ .path = "b.py", .text = "y" }, .{ .path = "c.py", .text = "" } },
        &.{ .{ .path = "a.py", .text = "x" }, .{ .path = "c.py", .text = "y" } },
        &.{ .{ .path = "a.p", .text = "yx" }, .{ .path = "b.py", .text = "y" } },
        &.{.{ .path = "a.py", .text = "x" }},
    }) |files| try t.expect(!std.mem.eql(u8, &one, &(try digest(a, files))));
}

test "a_tool_is_installed_only_as_the_files_that_were_checked_and_a_replaced_one_is_kept" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const v1 = (try fromInput(a, try inputOf(a, "hello", ",\"files\":{\"main.txt\":\"one\\n\",\"lib/x.txt\":\"lib\\n\"}"))).tool;
    const sha1 = try digest(a, v1.files);
    // another digest than what is written: nothing is installed, nothing left
    const other = try digest(a, &.{.{ .path = "main.txt", .text = "two\n" }});
    const no = try install(t.io, a, f.setup, v1, &other);
    try t.expectEqualStrings("what was written is not what was checked: nothing is installed", no.why.?);
    try t.expectEqual(0, (try list(t.io, a, f.setup)).len);
    {
        var d = try Io.Dir.cwd().openDir(t.io, f.setup.dir, .{ .iterate = true });
        defer d.close(t.io);
        var it = d.iterate();
        try t.expectEqual(null, try it.next(t.io));
    }
    // the digest of what was checked: installed, byte for byte
    const yes = try install(t.io, a, f.setup, v1, &sha1);
    try t.expectEqual(null, yes.why);
    try t.expect(!yes.replaced);
    try t.expectEqualStrings("one\n", try f.tmp.dir.readFileAlloc(t.io, "data/tools/hello/main.txt", a, .unlimited));
    try t.expectEqualStrings("lib\n", try f.tmp.dir.readFileAlloc(t.io, "data/tools/hello/lib/x.txt", a, .unlimited));
    try t.expectEqualStrings(v1.ini(), try f.tmp.dir.readFileAlloc(t.io, "data/tools/hello/tool.ini", a, .unlimited));
    try t.expectEqualStrings(&sha1, &(try installedDigest(t.io, a, f.setup.dir, "hello")).?);
    const loaded = (try load(t.io, a, f.setup.dir, "hello")).tool;
    try t.expectEqualStrings("tool.ini", loaded.files[0].path);
    try t.expectEqual(3, loaded.files.len);
    try t.expectEqualStrings("echo hello", loaded.run);
    // offered to the model by its name, with what tool.ini says
    const offer = offered(t.io, a, f.setup);
    try t.expectEqual(1, offer.len);
    try t.expectEqualStrings("own__hello", offer[0].def.name);
    try expectHas(offer[0].def.description, "Says hello. (A tool you wrote.");
    try expectHas(try listText(t.io, a, f.setup), "hello: Says hello. (2 files, ");
    // a second save replaces it: the first is kept, with its digest
    const v2 = (try fromInput(a, try inputOf(a, "hello", ",\"files\":{\"main.txt\":\"two\\n\"}"))).tool;
    const sha2 = try digest(a, v2.files);
    const again = try install(t.io, a, f.setup, v2, &sha2);
    try t.expectEqual(null, again.why);
    try t.expect(again.replaced);
    try t.expectEqualStrings(&sha1, again.was);
    try t.expectEqualStrings("two\n", try f.tmp.dir.readFileAlloc(t.io, "data/tools/hello/main.txt", a, .unlimited));
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/tools/hello/lib/x.txt", .{}));
    const kept = try versions(t.io, a, f.setup.state, "hello");
    try t.expectEqual(1, kept.len);
    try expectHas(try showText(t.io, a, f.setup, "hello"), "hello (the model calls it own__hello; a definition's tools name it own/hello)\ntool.ini:\ndescription = Says hello.\nrun = echo hello\ncheck = echo checked\nseconds = 20\nFiles:\n  main.txt, 4 bytes\n1 earlier version in state/tools/hello/versions/.");
    // put back: exactly the one that was replaced, the newer one kept too
    try t.expectEqual(null, try restore(t.io, a, f.setup, "hello", &sha1));
    try t.expectEqualStrings(&sha1, &(try installedDigest(t.io, a, f.setup.dir, "hello")).?);
    try t.expectEqualStrings("lib\n", try f.tmp.dir.readFileAlloc(t.io, "data/tools/hello/lib/x.txt", a, .unlimited));
    try t.expectEqual(2, (try versions(t.io, a, f.setup.state, "hello")).len);
    try expectHas((try restore(t.io, a, f.setup, "hello", &other)).?, "The tool that save replaced is not kept any more");
    // removed: its folder goes to its versions
    try t.expectEqual(null, try remove(t.io, a, f.setup, "hello"));
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/tools/hello", .{}));
    try t.expectEqual(3, (try versions(t.io, a, f.setup.state, "hello")).len);
    try t.expectEqualStrings("No such tool.", (try remove(t.io, a, f.setup, "hello")).?);
    try t.expectEqualStrings("No such tool.", (try remove(t.io, a, f.setup, "../hello")).?);
    try t.expectEqualStrings("No such tool. /owntools lists them.", try showText(t.io, a, f.setup, "hello"));
    try expectHas(try listText(t.io, a, f.setup), "No tools yet.");
}

test "no_more_than_20_tools_are_installed_and_only_ten_versions_of_one_are_kept" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for (0..max_tools) |i| {
        const tl = (try fromInput(a, try inputOf(a, try std.fmt.allocPrint(a, "t{d:0>2}", .{i}), ""))).tool;
        try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why);
    }
    try t.expectEqual(null, try fullWhy(t.io, a, f.setup.dir, "t05"));
    try t.expectEqualStrings("there are 20 tools already, the most there can be: /owntool rm NAME removes one", (try fullWhy(t.io, a, f.setup.dir, "one-more")).?);
    const more = (try fromInput(a, try inputOf(a, "one-more", ""))).tool;
    try t.expectEqualStrings("there are 20 tools already, the most there can be: /owntool rm NAME removes one", (try install(t.io, a, f.setup, more, &(try digest(a, more.files)))).why.?);
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/tools/one-more", .{}));
    try t.expectEqual(max_tools, offered(t.io, a, f.setup).len);
    // one that is there may still be replaced, and keeps its last 10
    for (0..keep_versions + 2) |i| {
        const tl = (try fromInput(a, try inputOf(a, "t05", try std.fmt.allocPrint(a, ",\"files\":{{\"n.txt\":\"{d}\"}}", .{i})))).tool;
        try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why);
    }
    try t.expectEqual(keep_versions, (try versions(t.io, a, f.setup.state, "t05")).len);
    try t.expectEqualStrings("11", try f.tmp.dir.readFileAlloc(t.io, "data/tools/t05/n.txt", a, .unlimited));
}

test "an_install_that_fails_keeps_every_version_and_leftover_new_folders_are_swept" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for (0..keep_versions + 1) |i| {
        const tl = (try fromInput(a, try inputOf(a, "t05", try std.fmt.allocPrint(a, ",\"files\":{{\"n.txt\":\"{d}\"}}", .{i})))).tool;
        try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why);
    }
    const before = try versions(t.io, a, f.setup.state, "t05");
    try t.expectEqual(keep_versions, before.len);
    // a crash mid-install left one beside the tools
    try f.tmp.dir.createDirPath(t.io, "data/tools/.new-0123456789ab");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/.new-0123456789ab/n.txt", .data = "half" });
    // the new one can't be put in place: the old comes back, and no version is lost
    put_in_place_fails = true;
    defer put_in_place_fails = false;
    const tl = (try fromInput(a, try inputOf(a, "t05", ",\"files\":{\"n.txt\":\"new\"}"))).tool;
    try expectHas((try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why.?, "it could not be put in place");
    try t.expectEqualStrings("10", try f.tmp.dir.readFileAlloc(t.io, "data/tools/t05/n.txt", a, .unlimited));
    const after = try versions(t.io, a, f.setup.state, "t05");
    try t.expectEqual(before.len, after.len);
    for (before, after) |x, y| try t.expectEqualStrings(x, y);
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/tools/.new-0123456789ab", .{}));
}

test "a_tool_is_not_removed_while_another_harness_process_changes_the_tools" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const tl = (try fromInput(a, try inputOf(a, "hello", ""))).tool;
    try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why);
    // another process (the daemon, or a terminal's harness tool rm) holds the lock
    try Io.Dir.cwd().createDirPath(t.io, f.setup.state);
    const held = try Io.Dir.cwd().createFile(t.io, try std.fs.path.join(a, &.{ f.setup.state, ".lock" }), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    try expectHas((try remove(t.io, a, f.setup, "hello")).?, "another harness process is changing the tools");
    try t.expect((try load(t.io, a, f.setup.dir, "hello")) == .tool);
    held.close(t.io);
    try t.expectEqual(null, try remove(t.io, a, f.setup, "hello"));
}

test "a_tool_a_setup_file_brought_in_is_offered_only_once_its_check_passed_here" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // as an import writes it: the files, and their digest as unchecked
    const tl = (try fromInput(a, try inputOf(a, "hello", ",\"files\":{\"main.txt\":\"one\\n\"}"))).tool;
    const sha = try digest(a, tl.files);
    try markUnchecked(t.io, a, f.setup, "hello", &sha);
    try writeFiles(t.io, a, try std.fs.path.join(a, &.{ f.setup.dir, "hello" }), tl.files);
    try t.expect(unchecked(t.io, a, f.setup, "hello"));
    try t.expectEqual(0, offered(t.io, a, f.setup).len);
    try expectHas(try listText(t.io, a, f.setup), "hello: not offered: a setup file brought it in and its check has not run here (harness tool check hello runs it)\n");
    try expectHas(try showText(t.io, a, f.setup, "hello"), "Not offered: a setup file brought it in");
    // a check that fails leaves it so
    {
        const bad = (try fromInput(a, "{\"name\":\"bad\",\"description\":\"Fails.\",\"run\":\"echo run\",\"check\":\"exit 3\"}")).tool;
        const bad_sha = try digest(a, bad.files);
        try markUnchecked(t.io, a, f.setup, "bad", &bad_sha);
        try writeFiles(t.io, a, try std.fs.path.join(a, &.{ f.setup.dir, "bad" }), bad.files);
        const failed = try checkInstalled(f.tenv(), a, f.setup, f.data, "", "bad");
        try t.expect(!failed.passed);
        try t.expect(unchecked(t.io, a, f.setup, "bad"));
    }
    // a save whose check passed takes its files out of the unchecked ones
    try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &sha)).why);
    try t.expect(!unchecked(t.io, a, f.setup, "hello"));
    try t.expectEqual(1, offered(t.io, a, f.setup).len);
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/state/tools/hello/unchecked", .{}));
    // brought in again, it waits for `harness tool check`, which runs it in the sandbox
    try markUnchecked(t.io, a, f.setup, "hello", &sha);
    try t.expectEqual(0, offered(t.io, a, f.setup).len);
    if (try sandbox.unavailable(t.io, a)) |_| {
        const none = try checkInstalled(f.tenv(), a, f.setup, f.data, "", "hello");
        try t.expect(!none.passed);
        try expectHas(none.said, "No sandbox can run on this machine");
        try t.expect(unchecked(t.io, a, f.setup, "hello"));
        return;
    }
    const got = try checkInstalled(f.tenv(), a, f.setup, f.data, "", "hello");
    try expectHas(got.said, "passed in the sandbox");
    try t.expect(got.passed and !unchecked(t.io, a, f.setup, "hello"));
    try t.expectEqual(1, offered(t.io, a, f.setup).len);
}

test "a_tools_folder_changed_by_hand_past_a_limit_or_with_a_link_is_not_run" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const tl = (try fromInput(a, try inputOf(a, "hello", ",\"files\":{\"main.txt\":\"one\\n\"}"))).tool;
    const sha = try digest(a, tl.files);
    try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &sha)).why);
    // a file added by hand: another digest, still a tool
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/hello/more.txt", .data = "x" });
    try t.expect(!std.mem.eql(u8, &sha, &(try installedDigest(t.io, a, f.setup.dir, "hello")).?));
    try t.expectEqual(3, (try load(t.io, a, f.setup.dir, "hello")).tool.files.len);
    // a name a tool's files never have
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/hello/.env", .data = "x" });
    try t.expectEqualStrings(".env: no part of a path starts with \".\"", (try load(t.io, a, f.setup.dir, "hello")).why);
    try expectHas(try listText(t.io, a, f.setup), "hello: not offered: .env: no part of a path starts with \".\"\n");
    try f.tmp.dir.deleteFile(t.io, "data/tools/hello/.env");
    // a file over 256 KB
    const big = try a.alloc(u8, max_file + 1);
    @memset(big, 'x');
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/hello/big.txt", .data = big });
    try t.expectEqualStrings("big.txt is 262145 bytes: a file is at most 256 KB", (try load(t.io, a, f.setup.dir, "hello")).why);
    try f.tmp.dir.deleteFile(t.io, "data/tools/hello/big.txt");
    // tool.ini with a line that doesn't read, or gone
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/hello/tool.ini", .data = "description = d\nrun = echo\ncheck = echo\nnetwork = on\n" });
    try expectHas((try load(t.io, a, f.setup.dir, "hello")).why, "tool.ini line 4 has a key harness doesn't know: network");
    try t.expectEqual(0, offered(t.io, a, f.setup).len);
    try f.tmp.dir.deleteFile(t.io, "data/tools/hello/tool.ini");
    try t.expectEqualStrings("it has no tool.ini", (try load(t.io, a, f.setup.dir, "hello")).why);
    try expectHas(try showText(t.io, a, f.setup, "hello"), "tools/hello does not read as a tool: it has no tool.ini. It is not offered.");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/tools/hello/tool.ini", .data = tl.ini() });
    try t.expectEqual(3, (try load(t.io, a, f.setup.dir, "hello")).tool.files.len);
    // a link in it, or in its place: never followed
    if (!is_windows) {
        try f.tmp.dir.symLink(t.io, "../../workspace/a.txt", "data/tools/hello/link.txt", .{});
        try t.expectEqualStrings("link.txt is a link (or no file at all): a tool holds only files and folders of its own", (try load(t.io, a, f.setup.dir, "hello")).why);
        try t.expectEqual(null, try installedDigest(t.io, a, f.setup.dir, "hello"));
        try f.tmp.dir.symLink(t.io, "../workspace", "data/tools/linked", .{});
        try t.expectEqualStrings("its folder is a link or a file: a tool is a folder of its own", (try load(t.io, a, f.setup.dir, "linked")).why);
        try t.expectEqual(0, offered(t.io, a, f.setup).len);
    }
}

test "a_definitions_tools_take_an_own_tool_by_own_name_own_star_or_star" {
    try t.expect(takes(&.{"*"}, "csv-sum"));
    try t.expect(takes(&.{ "shell", "own/*" }, "csv-sum"));
    try t.expect(takes(&.{ "shell", "own/csv-sum" }, "csv-sum"));
    try t.expect(!takes(&.{ "shell", "own/csv" }, "csv-sum"));
    try t.expect(!takes(&.{ "shell", "own/csv-sum-2" }, "csv-sum"));
    // every MCP tool is no tool of the agent's own; nor is a kind's name
    try t.expect(!takes(&.{ "*/*", "own", "tool_save", "csv-sum" }, "csv-sum"));
    try t.expect(!takes(&.{}, "csv-sum"));
}

/// The command that prints the file `path` there.
fn readCmd(a: Allocator, path: []const u8) ![]const u8 {
    return if (is_windows) std.fmt.allocPrint(a, "type \"{s}\"", .{path}) else std.fmt.allocPrint(a, "cat '{s}'", .{path});
}

/// Prints what it reads on its standard input.
const echo_input = if (is_windows) "findstr \"^\"" else "cat";

test "a_tools_run_gets_its_input_on_standard_input_in_a_fresh_scratch_copy_that_is_gone_after" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try needSandbox(&f);
    const files = [_]File{ .{ .path = "tool.ini", .text = "description = d\n" }, .{ .path = "data/words.txt", .text = "from its own file\n" } };
    // its params, as JSON, on standard input; its own files beside it
    const first = try f.run(&files, echo_input ++ (if (is_windows) " & type data\\words.txt & echo made> made.txt & echo changed> data\\words.txt" else "; cat data/words.txt; echo made > made.txt; echo changed > data/words.txt"), "{\"column\":\"price\",\"text\":\"a,b\"}", 30);
    if (first.is_error) std.debug.print("the run said:\n{s}\n", .{first.text});
    try t.expect(!first.is_error);
    try expectHas(first.text, "exit code 0\n");
    try expectHas(first.text, "{\"column\":\"price\",\"text\":\"a,b\"}");
    try expectHas(first.text, "from its own file");
    try f.expectNoScratch();
    // what that run wrote or changed is not there for the next
    const second = try f.run(&files, if (is_windows) "(if exist made.txt (echo STILL) else (echo GONE)) & type data\\words.txt" else "if [ -e made.txt ]; then echo STILL; else echo GONE; fi; cat data/words.txt", null, 30);
    try expectHas(second.text, "GONE");
    try expectNot(second.text, "STILL");
    try expectHas(second.text, "from its own file");
    try expectNot(second.text, "changed");
    try f.expectNoScratch();
    // without input it is given none
    const none = try f.run(&files, if (is_windows) "if exist .input.json (echo GIVEN) else (echo NONE)" else "if [ -e .input.json ]; then echo GIVEN; else echo NONE; fi", null, 30);
    try expectHas(none.text, "NONE");
    // a command that fails: its exit code and what it said
    const failed = try f.run(&files, if (is_windows) "echo broke & exit 3" else "echo broke; exit 3", null, 30);
    try t.expect(failed.is_error);
    try expectHas(failed.text, "exit code 3\nbroke");
    // a program that is not there says so
    const missing = try f.run(&files, "no-such-program-here --x", null, 30);
    try t.expect(missing.is_error);
    try expectHas(missing.text, "no-such-program-here");
    try f.expectNoScratch();
}

test "a_tools_run_sees_no_workspace_no_data_folder_and_no_home_of_the_owners" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try needSandbox(&f);
    const a = f.arena.allocator();
    const tl = (try fromInput(a, try inputOf(a, "hello", ",\"files\":{\"main.txt\":\"its own\\n\"}"))).tool;
    try t.expectEqual(null, (try install(t.io, a, f.setup, tl, &(try digest(a, tl.files)))).why);
    // its own file, by its name
    const own = try f.run(tl.files, try readCmd(a, "main.txt"), null, 30);
    try t.expect(!own.is_error);
    try expectHas(own.text, "its own");
    // the workspace, the rules, the state, the installed tools and the
    // owner's home: no
    for ([_][]const []const u8{ &.{ f.data, "workspace", "a.txt" }, &.{ f.data, "rules" }, &.{ f.data, "state", "grants" }, &.{ f.data, "tools", "hello", "main.txt" }, &.{ f.root, "owner", "private.txt" } }) |parts| {
        const o = try f.run(tl.files, try readCmd(a, try std.fs.path.join(a, parts)), null, 30);
        if (!o.is_error) std.debug.print("it read {s}:\n{s}\n", .{ parts[parts.len - 1], o.text });
        try t.expect(o.is_error);
        for ([_][]const u8{ "in the workspace", "allow shell", "secret-grant-line", "its own", "the owner's own" }) |text| try expectNot(o.text, text);
    }
    // nor does it write there
    const w = try f.run(tl.files, try std.fmt.allocPrint(a, "echo planted> \"{s}\"", .{try std.fs.path.join(a, &.{ f.data, "workspace", "planted.txt" })}), null, 30);
    try t.expect(w.is_error);
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "data/workspace/planted.txt", .{}));
    try f.expectNoScratch();
}

const Stub = struct {
    l: @import("sock.zig").Listener,
    hits: std.atomic.Value(u32) = .init(0),
    done: std.atomic.Value(bool) = .init(false),

    fn serve(s: *Stub) void {
        const sock = @import("sock.zig");
        while (!s.done.load(.acquire)) {
            const h = s.l.accept() catch return;
            if (s.done.load(.acquire)) {
                sock.closeHandle(h);
                return;
            }
            _ = s.hits.fetchAdd(1, .acq_rel);
            sock.closeHandle(h);
        }
    }
};

test "a_tools_run_reaches_no_network" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try needSandbox(&f);
    const a = f.arena.allocator();
    var stub: Stub = .{ .l = try @import("sock.zig").Listener.open(0) };
    const th = try std.Thread.spawn(.{}, Stub.serve, .{&stub});
    defer {
        stub.done.store(true, .release);
        // wake the accept
        const h = @import("sock.zig").connect(t.io, "127.0.0.1", stub.l.port, 2000) catch null;
        if (h) |x| @import("sock.zig").closeHandle(x);
        th.join();
        stub.l.close();
    }
    // as the sandbox's own test asks: this machine's stand-in is not reached
    const probe = if (is_windows)
        try std.fmt.allocPrint(a, "curl.exe -s -m 3 -o NUL http://127.0.0.1:{d}/ && echo REACHED || echo BLOCKED", .{stub.l.port})
    else
        try std.fmt.allocPrint(a, "if command -v curl >/dev/null; then curl -s -m 3 -o /dev/null http://127.0.0.1:{d}/; else exit 9; fi; c=$?; if [ $c = 9 ]; then echo NOCURL; elif [ $c = 0 ] || [ $c = 52 ]; then echo REACHED; else echo BLOCKED; fi", .{stub.l.port});
    const before = stub.hits.load(.acquire);
    const off = try f.run(&.{.{ .path = "tool.ini", .text = "description = d\n" }}, probe, null, 30);
    if (std.mem.indexOf(u8, off.text, "NOCURL") != null) return error.SkipZigTest;
    try expectHas(off.text, "BLOCKED");
    try t.expectEqual(before, stub.hits.load(.acquire));
    if (builtin.os.tag == .macos) {
        // an outside address too (192.0.2.1 reaches no one): refused by the sandbox
        const out = try f.run(&.{.{ .path = "tool.ini", .text = "description = d\n" }}, "nc -v -z -G 2 -w 2 192.0.2.1 9 2>&1; true", null, 30);
        try expectHas(out.text, "not permitted");
    }
    // the environment it runs in says so itself
    try t.expect(!box.network and box.hosts.len == 0 and box.read.len == 0);
}

test "a_tools_run_ends_at_its_seconds_and_its_output_is_capped_and_masked_like_a_commands" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try needSandbox(&f);
    const a = f.arena.allocator();
    const long = try a.alloc(u8, 3000);
    @memset(long, 'y');
    const files = [_]File{ .{ .path = "tool.ini", .text = "description = d\n" }, .{ .path = "long.txt", .text = long } };
    const slow = try f.run(&files, if (is_windows) "for /l %i in (1,1,2000000000) do @rem" else "sleep 30", null, 1);
    try t.expect(slow.is_error);
    try expectHas(slow.text, "[time limit reached]");
    try f.expectNoScratch();
    // more than a command's output may be: cut, and it says so
    f.output_bytes = 200;
    const loud = try f.run(&files, try readCmd(a, "long.txt"), null, 30);
    try expectHas(loud.text, "[output cut at 200 bytes of 3000]");
    try t.expect(loud.text.len < 400);
    // a stored secret in what it prints is masked
    f.output_bytes = 16384;
    var env = f.tenv();
    env.secrets = &.{.{ .name = "api-key", .value = "sk-test-0123456789abcdef" }};
    const said = try runBoxed(env, a, .{ .runs = f.setup.runs, .data = f.data, .files = &.{ .{ .path = "tool.ini", .text = "description = d\n" }, .{ .path = "k.txt", .text = "key sk-test-0123456789abcdef\n" } }, .command = try readCmd(a, "k.txt"), .seconds = 30 });
    try expectHas(said.text, "key [secret:api-key]");
    try expectNot(said.text, "sk-test-0123456789abcdef");
    try f.expectNoScratch();
}

test "the_last_lines_of_a_checks_output_are_its_end_and_never_cut_a_character" {
    try t.expectEqualStrings("b\nc", lastLines("a\nb\nc\n", 2, 100));
    try t.expectEqualStrings("a\nb\nc", lastLines("a\nb\nc\r\n", 20, 100));
    try t.expectEqualStrings("bc", lastLines("abc", 20, 2));
    // "é" is two bytes: cut inside it, what comes after it is kept
    try t.expectEqualStrings("z", lastLines("\xc3\xa9z", 20, 2));
    try t.expectEqualStrings("", lastLines("", 20, 2));
}

test "a_run_command_for_cmd_with_a_closing_bracket_outside_quotes_is_seen" {
    try t.expect(!closesBlock("python main.py"));
    try t.expect(!closesBlock("python -c \"print(1)\""));
    try t.expect(!closesBlock("echo a^) b"));
    try t.expect(closesBlock("echo (a) b"));
    try t.expect(closesBlock("python -c \"x\" )"));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (is_windows) {
        try t.expectEqualStrings("(python main.py) < .input.json", try withInput(a, "python main.py"));
        try expectHas(try whyNot(a, "{\"name\":\"x\",\"description\":\"d\",\"run\":\"echo (a)\",\"check\":\"echo\"}"), "on Windows a run command with a ) outside double quotes");
    } else try t.expectEqualStrings("exec < .input.json\npython3 main.py", try withInput(a, "python3 main.py"));
}
