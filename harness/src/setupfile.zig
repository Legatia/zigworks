//! Setup files: a data folder's settings as one JSON text
//! (`NAME.harness-setup.json`), to carry a setup to another machine or
//! hand it to someone. `harness setup export [FILE]` writes one;
//! `harness setup import FILE [--yes]` reads one, shows what it would
//! change and what it lets happen, and writes it only on a yes. Both are
//! the owner's commands at the terminal: neither passes the gate, and no
//! tool of the agent's reaches them.
//!
//! In a setup file: config.ini, rules, folders.ini, environments.ini,
//! triggers.ini, mcp.ini, persona.md, standing.ini, goals.ini,
//! connectors.ini, and the text files of agents/, skills/, workflows/,
//! personalities/, tasks/ and tools/. Never in it: stored secrets, state/,
//! log/, memory/, workspace/, people, household lists, logins, profiles,
//! avatars, apps. A line that holds a secret or a personal value by its
//! position is left out and named, so the file that goes still reads.
//!
//! An import is whole or not at all: every file is checked with
//! harness's own parser for it before the question, and a file it
//! replaces is kept in `state/imports/setup-TIME/before/`.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const rules = @import("rules.zig");
const triggers = @import("triggers.zig");
const mcp = @import("mcp.zig");
const mcp_add = @import("mcp_add.zig");
const agents = @import("agents.zig");
const workflows = @import("workflows.zig");
const folders = @import("folders.zig");
const environments = @import("environments.zig");
const skills = @import("skills.zig");
const skillsrc = @import("skillsrc.zig");
const persona = @import("persona.zig");
const owntools = @import("owntools.zig");
const standing = @import("standing.zig");
const goals = @import("goals.zig");
const connectors = @import("connectors.zig");
const taskfiles = @import("taskfiles.zig");
const model = @import("model.zig");
const hermes = @import("hermes.zig");
const hermes_import = @import("hermes_import.zig");
const ini = @import("ini.zig");
const askshow = @import("askshow.zig");
const scrub = @import("scrub.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The format's number (`"harness_setup":1`).
pub const format = 1;
/// The most one file in a setup may be.
pub const max_file = skills.max_file;
/// The most a setup file may be, as it is written.
pub const max_total = 4 * 1024 * 1024;
/// The most files a setup holds.
pub const max_files = 2000;
/// The longest path a setup names.
const max_path = 200;
/// The end of the name `export` gives a setup file.
pub const file_end = ".harness-setup.json";

/// One file of a setup: its path in the data folder, `/` between parts,
/// and its whole text.
pub const File = struct { path: []const u8, text: []const u8 };

pub const Kind = enum { config, connectors, environments, folders, goals, mcp, persona, rules, standing, triggers, agent, personality, task, workflow, skill, tool };

/// The settings files a setup holds, beside the folders.
const top_files = [_]struct { name: []const u8, kind: Kind }{
    .{ .name = "config.ini", .kind = .config },
    .{ .name = "connectors.ini", .kind = .connectors },
    .{ .name = "environments.ini", .kind = .environments },
    .{ .name = "folders.ini", .kind = .folders },
    .{ .name = "goals.ini", .kind = .goals },
    .{ .name = "mcp.ini", .kind = .mcp },
    .{ .name = "persona.md", .kind = .persona },
    .{ .name = "rules", .kind = .rules },
    .{ .name = "standing.ini", .kind = .standing },
    .{ .name = "triggers.ini", .kind = .triggers },
};
/// Its folders of one file a name, and those of a folder a name.
const flat_folders = [_][]const u8{ "agents", "personalities", "tasks", "workflows" };
const deep_folders = [_][]const u8{ "skills", "tools" };

pub const Op = enum { write, read };

pub const Args = struct {
    op: Op,
    file: ?[]const u8 = null,
    yes: bool = false,
};

pub const Run = struct {
    io: Io,
    gpa: Allocator,
    a: Allocator,
    /// harness's data folder.
    home: []const u8,
    term: hermes_import.Term,
    now_s: i64,
    /// harness's version, written into an export.
    version: []const u8 = "",
    /// harness's stored secrets: a file holding one's value is left out
    /// of an export, and what an import prints is masked.
    stored: []const scrub.Secret = &.{},
    /// The stored secret of that name, null when there is none (`secret`
    /// null: nobody can say). An export asks for those its own files
    /// name, so it finds their values whatever else in the folder reads;
    /// an import, which of those a setup expects are here already.
    secret: ?*const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8 = null,
    secret_ctx: ?*anyopaque = null,
};

/// `export [FILE]`, `import FILE [--yes]`; null when the words don't read.
pub fn parseArgs(rest: []const []const u8) ?Args {
    if (rest.len == 0) return null;
    var out: Args = .{ .op = if (std.mem.eql(u8, rest[0], "export")) .write else if (std.mem.eql(u8, rest[0], "import")) .read else return null };
    for (rest[1..]) |w| {
        if (std.mem.eql(u8, w, "--yes") and out.op == .read and !out.yes) {
            out.yes = true;
        } else if (w.len == 0 or w[0] == '-' or out.file != null) {
            return null;
        } else out.file = w;
    }
    if (out.op == .read and out.file == null) return null;
    return out;
}

pub fn run(r: Run, args: Args) !u8 {
    return switch (args.op) {
        .write => runExport(r, args.file),
        .read => runImport(r, args.file.?, args.yes),
    };
}

fn say(r: Run, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(r.a, fmt, args) catch return;
    r.term.print(r.term.ctx, text);
}

// ---- which paths a setup holds ----

/// `file` without `ext` when it is one name ending in it.
fn stem(file: []const u8, ext: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, file, '/') != null or !std.mem.endsWith(u8, file, ext)) return null;
    return file[0 .. file.len - ext.len];
}

/// A tool's folder name: a-z, 0-9 and `-`, up to 32.
fn toolName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// What a path of a setup is; null: none of its files.
pub fn kindOf(path: []const u8) ?Kind {
    for (top_files) |f| if (std.mem.eql(u8, f.name, path)) return f.kind;
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return null;
    const folder = path[0..slash];
    const rest = path[slash + 1 ..];
    if (std.mem.eql(u8, folder, "agents")) return if (agents.validName(stem(rest, ".md") orelse return null)) .agent else null;
    if (std.mem.eql(u8, folder, "workflows")) return if (workflows.validName(stem(rest, ".wf") orelse return null)) .workflow else null;
    if (std.mem.eql(u8, folder, "personalities")) return if (persona.idOk(stem(rest, ".md") orelse return null)) .personality else null;
    if (std.mem.eql(u8, folder, "tasks")) return if (std.mem.indexOfScalar(u8, rest, '/') == null and triggers.validDoFile(rest)) .task else null;
    const deep: Kind = if (std.mem.eql(u8, folder, "skills")) .skill else if (std.mem.eql(u8, folder, "tools")) .tool else return null;
    const cut = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const name = rest[0..cut];
    if (!(if (deep == .skill) skills.validName(name) else toolName(name))) return null;
    if (!skillsrc.safeRel(rest[cut + 1 ..])) return null;
    return deep;
}

/// A skill's or a tool's name and the file's path inside it.
fn deepParts(path: []const u8) struct { name: []const u8, rel: []const u8 } {
    const rest = path[std.mem.indexOfScalar(u8, path, '/').? + 1 ..];
    const cut = std.mem.indexOfScalar(u8, rest, '/').?;
    return .{ .name = rest[0..cut], .rel = rest[cut + 1 ..] };
}

/// Why `path` is no file of a setup, in words that follow its name; null
/// when it is one. The same test keeps a file out of an export and
/// refuses it at an import.
pub fn pathProblem(a: Allocator, path: []const u8) !?[]const u8 {
    const outside = "it is no path inside the data folder";
    if (path.len == 0 or path.len > max_path or path[0] == '/' or std.mem.indexOfAny(u8, path, "\\:\x00") != null) return outside;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return outside;
    // a name that could be another file's on a system that folds letters
    // or keeps short names: plain ASCII only, no ~
    for (path) |c| if (c <= 0x20 or c >= 0x7f or c == '~') return "its name has a character harness writes in no such file's name (a space, ~, or a letter outside ASCII)";
    if (try skillsrc.badName(a, path)) |why| return why;
    if (std.mem.eql(u8, path, "skills/.sources")) return "where your skills came from is this computer's own";
    parts.reset();
    while (parts.next()) |part| if (part[0] == '.') return "it is a hidden file";
    if (kindOf(path)) |kind| {
        // the one file a parser reads keeps its own spelling
        if (kind == .skill or kind == .tool) {
            const own = if (kind == .skill) "SKILL.md" else "tool.ini";
            const rel = deepParts(path).rel;
            if (std.ascii.eqlIgnoreCase(rel, own) and !std.mem.eql(u8, rel, own)) return try std.fmt.allocPrint(a, "its name is {s}, written so", .{own});
        }
        return null;
    }
    const folder = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse return "it is none of a setup's files"];
    for ([_][2][]const u8{
        .{ "agents", "it is no definition's file (agents/NAME.md)" },
        .{ "workflows", "it is no workflow's file (workflows/NAME.wf)" },
        .{ "personalities", "it is no personality's file (personalities/NAME.md)" },
        .{ "tasks", "it is no instructions file (tasks/NAME.md)" },
        .{ "skills", "it is in no skill's folder (skills/NAME/…)" },
        .{ "tools", "it is in no tool's folder (tools/NAME/…)" },
    }) |f| if (std.mem.eql(u8, folder, f[0])) return f[1];
    return "it is none of a setup's files";
}

/// Why `text` can't be a setup's file; null when it can: text (UTF-8, no
/// zero byte), at most 256 KB.
fn textProblem(text: []const u8) ?[]const u8 {
    if (text.len > max_file) return "it is over 256 KB";
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return "it is not text";
    return null;
}

/// `path` under `home`, as this system writes paths.
fn inHome(a: Allocator, home: []const u8, path: []const u8) ![]const u8 {
    const rel = try a.dupe(u8, path);
    for (rel) |*c| if (c.* == '/') {
        c.* = std.fs.path.sep;
    };
    return std.fs.path.join(a, &.{ home, rel });
}

// ---- what is left out of an export ----

/// A line that stays out, and whether its whole section goes with it
/// (a server whose command line holds a key can't be kept in part).
const Drop = struct { why: []const u8, section: bool = false };

const Rule = *const fn (a: Allocator, section: []const u8, key: []const u8, value: []const u8, comment: bool, stored: []const scrub.Secret) anyerror!?Drop;

/// One line of config.ini, mcp.ini or triggers.ini as the export reads
/// it. A comment that reads as `key = value` is an entry too: a token
/// commented out is still a token.
const IniLine = union(enum) {
    other,
    header: []const u8,
    entry: struct { key: []const u8, value: []const u8, comment: bool },
};

/// `comments`: how the file ends a value (triggers.ini's go to the end of
/// the line, whatever `;` or `#` they hold).
fn iniLine(raw: []const u8, comments: ini.Comments) IniLine {
    var line = std.mem.trim(u8, ini.dropBom(raw), " \t\r");
    var comment = false;
    if (line.len > 0 and (line[0] == ';' or line[0] == '#')) {
        comment = true;
        line = std.mem.trimStart(u8, line, ";# \t");
    }
    if (comments == .after_space) line = std.mem.trim(u8, ini.stripComment(line), " \t");
    if (line.len == 0) return .other;
    if (line[0] == '[') {
        if (comment or line[line.len - 1] != ']') return .other;
        return .{ .header = std.mem.trim(u8, line[1 .. line.len - 1], " \t") };
    }
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .other;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    // a sentence with an = in it is a comment, not a setting
    if (comment and !ini.sayable(key, false)) return .other;
    return .{ .entry = .{ .key = key, .value = std.mem.trim(u8, line[eq + 1 ..], " \t"), .comment = comment } };
}

/// config.ini's settings that say who you are, each with why it stays out.
const personal = [_][3][]const u8{
    .{ "model", "hide", "the values you keep from models" },
    .{ "whatsapp", "phone_number_id", "your WhatsApp number's id" },
    .{ "whatsapp", "owner", "phone numbers" },
    .{ "whatsapp", "members", "phone numbers" },
    .{ "mail", "owner", "mail addresses" },
    .{ "butler", "escalate", "people's names" },
};

/// config.ini's settings that name a program or a file on this computer.
const machine = [_][2][]const u8{
    .{ "browser", "path" },  .{ "media", "ytdlp" },         .{ "media", "ffmpeg" },   .{ "media", "gallerydl" },
    .{ "media", "cookies" }, .{ "documents", "pdftotext" }, .{ "butler", "homemcp" }, .{ "butler", "carcloud" },
    .{ "butler", "calmcp" }, .{ "mail", "mailmcp" },        .{ "voice", "player" },
};

/// What in `value` is a secret, said without it; null: nothing. For any
/// value: a stored secret's value, a password in an address, an address
/// with a key in it.
fn valueSecret(a: Allocator, value: []const u8, stored: []const scrub.Secret) !?[]const u8 {
    for (stored) |s| if (s.value.len >= 8 and std.mem.indexOf(u8, value, s.value) != null) return try std.fmt.allocPrint(a, "it holds the stored secret {s}", .{s.name});
    if (hermes.urlPassword(value) != null) return "a password in an address";
    var words = std.mem.tokenizeAny(u8, value, " \t,");
    while (words.next()) |w| {
        if (std.mem.indexOf(u8, w, "://") == null) continue;
        if (try mcp_add.urlSecret(a, w, stored)) |what| return try std.fmt.allocPrint(a, "an address with what looks like a key: {s}", .{what});
    }
    return null;
}

/// The same for a command line, each of its words looked at too.
fn commandSecret(a: Allocator, value: []const u8, stored: []const scrub.Secret) !?[]const u8 {
    if (try valueSecret(a, value, stored)) |why| return why;
    var words = std.mem.tokenizeAny(u8, value, " \t");
    while (words.next()) |raw| {
        const w = std.mem.trim(u8, raw, "\"'");
        // --key=VALUE and NAME=VALUE: the value
        const v = if (std.mem.indexOfScalar(u8, w, '=')) |i| w[i + 1 ..] else w;
        if (std.mem.indexOf(u8, v, "://") != null) continue;
        if (mcp_add.valueIsSecret(v, stored)) return "what looks like a key";
    }
    return null;
}

/// A setting that names a stored secret, whose value is no name.
fn notAName(value: []const u8) bool {
    return !mcp.validSecretName(value) or hermes.valueLooksSecret(value);
}

fn configRule(a: Allocator, section: []const u8, key: []const u8, value: []const u8, comment: bool, stored: []const scrub.Secret) anyerror!?Drop {
    if (std.mem.eql(u8, key, "header")) return .{ .why = "a header's value" };
    if (ini.secretKey(key)) return if (notAName(value)) .{ .why = "not a stored secret's name" } else null;
    // comments stay as written (the ones harness init writes name these keys)
    if (!comment) {
        for (personal) |p| if (std.mem.eql(u8, section, p[0]) and std.mem.eql(u8, key, p[1])) return .{ .why = p[2] };
        for (machine) |p| if (std.mem.eql(u8, section, p[0]) and std.mem.eql(u8, key, p[1])) return .{ .why = "a path on this computer" };
    }
    if (ini.named(section, "worker") != null and (std.mem.eql(u8, key, "command") or std.mem.eql(u8, key, "login"))) {
        if (try commandSecret(a, value, stored)) |why| return .{ .why = why, .section = !comment };
        return null;
    }
    // a provider without its url doesn't read: it goes whole
    if (try valueSecret(a, value, stored)) |why| return .{ .why = why, .section = !comment and ini.named(section, "provider") != null and std.mem.eql(u8, key, "url") };
    return null;
}

fn mcpRule(a: Allocator, section: []const u8, key: []const u8, value: []const u8, comment: bool, stored: []const scrub.Secret) anyerror!?Drop {
    _ = section;
    if (std.mem.eql(u8, key, "header")) return .{ .why = "a header's value" };
    if (std.mem.eql(u8, key, "env")) {
        const eq = std.mem.indexOfScalar(u8, value, '=') orelse return null;
        if (mcp.secretLike(value[0..eq])) return .{ .why = "a variable whose name says secret" };
        if (mcp_add.valueIsSecret(value[eq + 1 ..], stored)) return .{ .why = "a variable with what looks like a key" };
        return null;
    }
    // secret = ENV:name, ENV2:name2: the names of stored secrets
    if (std.mem.eql(u8, key, "secret")) {
        var pairs = std.mem.tokenizeAny(u8, value, ", \t");
        while (pairs.next()) |pair| {
            const colon = std.mem.indexOfScalar(u8, pair, ':') orelse return .{ .why = "not a stored secret's name" };
            if (notAName(pair[colon + 1 ..])) return .{ .why = "not a stored secret's name" };
        }
        return null;
    }
    if (ini.secretKey(key)) return if (notAName(value)) .{ .why = "not a stored secret's name" } else null;
    if (std.mem.eql(u8, key, "command")) {
        if (try commandSecret(a, value, stored)) |why| return .{ .why = try std.fmt.allocPrint(a, "its command holds {s}", .{why}), .section = !comment };
        return null;
    }
    if (std.mem.eql(u8, key, "url")) {
        if (try valueSecret(a, value, stored)) |why| return .{ .why = try std.fmt.allocPrint(a, "its url: {s}", .{why}), .section = !comment };
        return null;
    }
    if (try valueSecret(a, value, stored)) |why| return .{ .why = why };
    return null;
}

/// triggers.ini: a trigger whose address holds a key (a private feed's
/// `?token=`) goes whole, since it is nothing without its source.
fn triggersRule(a: Allocator, section: []const u8, key: []const u8, value: []const u8, comment: bool, stored: []const scrub.Secret) anyerror!?Drop {
    _ = section;
    if (std.mem.indexOf(u8, value, "://") == null) return null;
    if (try valueSecret(a, value, stored)) |why| return .{ .why = try std.fmt.allocPrint(a, "its {s}: {s}", .{ sayKey(key), why }), .section = !comment };
    return null;
}

/// A file as it goes into the setup, and what of it stayed out.
const Kept = struct { text: []const u8, left: []const []const u8 = &.{} };

fn sayKey(key: []const u8) []const u8 {
    return if (ini.sayable(key, false)) key else "a line";
}

/// A settings file (`name`) without the lines `rule` keeps out: each
/// becomes `; left out of the setup file: KEY`, so the rest reads as
/// before and keeps its line numbers.
fn leaveOut(a: Allocator, name: []const u8, text: []const u8, stored: []const scrub.Secret, rule: Rule, comments: ini.Comments) !Kept {
    // the sections that go whole
    var gone: std.ArrayList([2][]const u8) = .empty;
    {
        var section: []const u8 = "";
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| switch (iniLine(raw, comments)) {
            .other => {},
            .header => |h| section = h,
            .entry => |e| if (e.value.len > 0 and section.len > 0) if (try rule(a, section, e.key, e.value, e.comment, stored)) |d| {
                const known = for (gone.items) |g| {
                    if (std.mem.eql(u8, g[0], section)) break true;
                } else false;
                if (d.section and !known) try gone.append(a, .{ section, d.why });
            },
        };
    }
    var out: std.ArrayList(u8) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    var section: []const u8 = "";
    var whole: ?[]const u8 = null;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        n += 1;
        if (n > 1) try out.append(a, '\n');
        var word: ?[]const u8 = null;
        switch (iniLine(raw, comments)) {
            .other => {},
            .header => |h| {
                section = h;
                whole = for (gone.items) |g| {
                    if (std.mem.eql(u8, g[0], h)) break g[1];
                } else null;
                if (whole) |why| {
                    word = try std.fmt.allocPrint(a, "[{s}]", .{util.cut(h, 48)});
                    try left.append(a, try std.fmt.allocPrint(a, "{s} line {d}: {s}, the whole section ({s})", .{ name, n, word.?, why }));
                }
            },
            .entry => |e| if (whole != null and !e.comment) {
                word = sayKey(e.key);
            } else if (e.value.len > 0) if (try rule(a, section, e.key, e.value, e.comment, stored)) |d| {
                word = sayKey(e.key);
                const where = if (section.len > 0) try std.fmt.allocPrint(a, "[{s}] ", .{util.cut(section, 48)}) else "";
                try left.append(a, try std.fmt.allocPrint(a, "{s} line {d}: {s}{s}{s} ({s})", .{ name, n, where, word.?, if (e.comment) ", in a comment" else "", d.why }));
            },
        }
        if (word) |w| {
            try out.print(a, "; left out of the setup file: {s}", .{w});
            if (raw.len > 0 and raw[raw.len - 1] == '\r') try out.append(a, '\r');
        } else try out.appendSlice(a, raw);
    }
    return .{ .text = if (left.items.len == 0) text else out.items, .left = left.items };
}

/// persona.md without how its owner is addressed (a name, mostly).
fn personaKept(a: Allocator, text: []const u8) !Kept {
    var out: std.ArrayList(u8) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    var header = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        n += 1;
        if (n > 1) try out.append(a, '\n');
        const line = std.mem.trim(u8, ini.dropBom(raw), " \t\r");
        if (std.mem.eql(u8, line, "---")) {
            header = n == 1;
        } else if (header and std.mem.startsWith(u8, line, "address") and std.mem.startsWith(u8, std.mem.trimStart(u8, line["address".len..], " \t"), ":")) {
            const value = std.mem.trim(u8, line[std.mem.indexOfScalar(u8, line, ':').? + 1 ..], " \t");
            if (value.len > 0 and !std.mem.eql(u8, value, "none")) {
                try left.append(a, try std.fmt.allocPrint(a, "persona.md line {d}: address (how you are addressed)", .{n}));
                try out.appendSlice(a, "# left out of the setup file: address");
                if (raw.len > 0 and raw[raw.len - 1] == '\r') try out.append(a, '\r');
                continue;
            }
        }
        try out.appendSlice(a, raw);
    }
    return .{ .text = if (left.items.len == 0) text else out.items, .left = left.items };
}

/// A file of the data folder as an export takes it.
fn kept(a: Allocator, kind: Kind, text: []const u8, stored: []const scrub.Secret) !Kept {
    return switch (kind) {
        .config => leaveOut(a, "config.ini", text, stored, configRule, .after_space),
        .mcp => leaveOut(a, "mcp.ini", text, stored, mcpRule, .after_space),
        .triggers => leaveOut(a, "triggers.ini", text, stored, triggersRule, .whole_line),
        .persona => personaKept(a, text),
        else => .{ .text = text },
    };
}

/// The stored secret whose value `text` holds (in any form the masks
/// know), by name; null: none. A value under 8 bytes is not looked for:
/// it can't be told from ordinary text.
fn storedIn(gpa: Allocator, text: []const u8, stored: []const scrub.Secret) !?[]const u8 {
    for (stored) |sec| {
        if (sec.value.len < 8) continue;
        var one = try scrub.Scrubber.init(gpa, &.{sec});
        defer one.deinit();
        const masked = try one.scrubAlloc(gpa, text);
        defer gpa.free(masked);
        if (one.hits > 0) return sec.name;
    }
    return null;
}

// ---- each file by harness's own parser ----

/// What is wrong with one file of a setup, as harness says it of the
/// file in its place; null when it reads.
pub fn fileProblem(a: Allocator, f: File) !?[]const u8 {
    const core = @import("core.zig");
    const kind = kindOf(f.path) orelse return null;
    switch (kind) {
        .config => return core.parseProblem(a, f.path, f.text, config.parse),
        .rules => return core.parseProblem(a, f.path, f.text, rules.parse),
        .folders => return core.parseProblem(a, f.path, f.text, folders.parse),
        .environments => return core.parseProblem(a, f.path, f.text, environments.parse),
        .mcp => return core.parseProblem(a, f.path, f.text, mcp.parseConfig),
        .triggers => return triggers.problem(a, f.text),
        .connectors => {
            _ = connectors.parse(a, f.text) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return "connectors.ini doesn't read (each entry: title, about and url; sign_in oauth, token with token_help, or none)",
            };
            return null;
        },
        .agent => {
            var d: agents.Diag = .{ .file = f.path };
            _ = agents.parse(a, stem(f.path["agents/".len..], ".md").?, f.text, &d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadDefinition => return try d.text(a),
            };
            return null;
        },
        .workflow => {
            if (f.text.len > workflows.max_file) return try std.fmt.allocPrint(a, "{s} is over 64 KB", .{f.path});
            var d: workflows.Diag = .{};
            _ = workflows.parse(a, stem(f.path["workflows/".len..], ".wf").?, f.text, &d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadWorkflow => return try workflows.lineProblem(a, f.path, f.text, d),
            };
            return null;
        },
        .persona => {
            _ = persona.parse(a, f.text) catch |e| {
                const why = switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooBig => "is over 4 KB",
                    error.BadPreset => "doesn't read: personality is a name of a-z, 0-9 and -",
                    error.BadName => "doesn't read: name is up to 40 letters, spaces, . ' and -",
                    error.BadAddress => "doesn't read: address is up to 40 letters, spaces, . ' and -",
                    error.BadLanguage => "doesn't read: language is a language's code, like en or pl",
                    error.BadLine => "doesn't read: a line of its header (personality, name, address and language between --- lines)",
                };
                return try std.fmt.allocPrint(a, "persona.md {s}", .{why});
            };
            return null;
        },
        .personality => {
            _ = persona.personality(a, stem(f.path["personalities/".len..], ".md").?, f.text) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooBig => return try std.fmt.allocPrint(a, "{s} is over 4 KB", .{f.path}),
                else => return try std.fmt.allocPrint(a, "{s} doesn't read (its header takes name, title, avatar and address)", .{f.path}),
            };
            return null;
        },
        .task => {
            if (f.text.len > taskfiles.max_file) return try std.fmt.allocPrint(a, "{s} is over 64 KB", .{f.path});
            if (std.mem.trim(u8, f.text, " \t\r\n").len == 0) return try std.fmt.allocPrint(a, "{s} is empty: a schedule naming it has nothing to do", .{f.path});
            return null;
        },
        .skill => {
            const p = deepParts(f.path);
            if (!std.mem.eql(u8, p.rel, "SKILL.md")) return null;
            if (f.text.len > skills.max_body) return try std.fmt.allocPrint(a, "{s} is over 64 KB", .{f.path});
            const fa = skillsrc.facts(a, f.text) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return try std.fmt.allocPrint(a, "{s} has no frontmatter (--- lines around name and description)", .{f.path}),
            };
            if (!std.mem.eql(u8, fa.name, p.name)) return try std.fmt.allocPrint(a, "{s}: its name {s} doesn't match its folder {s}", .{ f.path, util.cut(fa.name, 64), p.name });
            if (fa.description.len == 0 or fa.description.len > skills.max_description) return try std.fmt.allocPrint(a, "{s} has no description of at most 1,024 characters", .{f.path});
            return null;
        },
        .standing => return try standing.problem(a, f.text),
        .goals => return try goals.problem(a, "goals.ini", f.text),
        // a tool is checked whole, its files together (`crossProblems`)
        .tool => return null,
    }
}

/// The files of a setup with the data folder's own behind them: what
/// the folder holds once the setup is in it.
const View = struct {
    io: Io,
    a: Allocator,
    /// null: a folder with none of the owner's files (what an export is
    /// checked against).
    home: ?[]const u8,
    files: []const File,

    fn inSetup(v: View, path: []const u8) ?[]const u8 {
        for (v.files) |f| if (std.mem.eql(u8, f.path, path)) return f.text;
        return null;
    }

    /// The data folder's own file as it is now; null: none that reads.
    fn own(v: View, path: []const u8) ?[]const u8 {
        const p = inHome(v.a, v.home orelse return null, path) catch return null;
        return Io.Dir.cwd().readFileAlloc(v.io, p, v.a, .limited(1 << 20)) catch null;
    }

    fn text(v: View, path: []const u8) ?[]const u8 {
        return v.inSetup(path) orelse v.own(path);
    }

    /// The names in a folder of one file a name (`agents`, `.md`): the
    /// setup's and the data folder's own, each once.
    fn names(v: View, folder: []const u8, ext: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (v.files) |f| {
            if (!std.mem.startsWith(u8, f.path, folder) or f.path.len <= folder.len or f.path[folder.len] != '/') continue;
            if (stem(f.path[folder.len + 1 ..], ext)) |n| try out.append(v.a, n);
        }
        const dir = try std.fs.path.join(v.a, &.{ v.home orelse return out.items, folder });
        var d = Io.Dir.cwd().openDir(v.io, dir, .{ .iterate = true }) catch return out.items;
        defer d.close(v.io);
        var it = d.iterate();
        while (it.next(v.io) catch null) |e| {
            const n = stem(e.name, ext) orelse continue;
            for (out.items) |o| {
                if (std.mem.eql(u8, o, n)) break;
            } else try out.append(v.a, try v.a.dupe(u8, n));
        }
        return out.items;
    }
};

fn agentThere(ctx: ?*anyopaque, name: []const u8) bool {
    const list: *const []const []const u8 = @ptrCast(@alignCast(ctx.?));
    for (agents.builtins) |b| if (std.mem.eql(u8, b.name, name)) return true;
    for (list.*) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What the setup's files name in each other and in the data folder
/// that would not be there: a trigger's definition or instructions file,
/// what a workflow names in triggers.ini and agents/. A problem the data
/// folder has without the setup is not the setup's.
fn crossProblems(v: View) ![]const []const u8 {
    const a = v.a;
    var out: std.ArrayList([]const u8) = .empty;
    const defs = try v.names("agents", ".md");
    const defs_ctx: ?*anyopaque = @ptrCast(@constCast(&defs));
    var extra: usize = 0;
    for (agents.builtins) |b| {
        for (defs) |n| {
            if (std.mem.eql(u8, n, b.name)) break;
        } else extra += 1;
    }
    if (defs.len + extra > agents.max_defs) try out.append(a, try std.fmt.allocPrint(a, "agents would hold more than {d} definitions, the built-ins counted", .{agents.max_defs}));
    // triggers.ini as it will be
    const trig_new = v.inSetup("triggers.ini") != null;
    var tlist: []const triggers.Trigger = &.{};
    var trig_reads = true;
    if (v.text("triggers.ini")) |text| {
        var d: triggers.Diag = .{};
        tlist = triggers.parse(a, text, .triggers, &d) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadTrigger => blk: {
                trig_reads = false;
                break :blk &.{};
            },
        };
    }
    if (trig_new) for (tlist) |tr| {
        if (tr.action == .do and !agentThere(defs_ctx, tr.agent))
            try out.append(a, try std.fmt.allocPrint(a, "triggers.ini: trigger {s} names agent {s}, which is not defined (no agents/{s}.md in the setup file or the data folder)", .{ tr.name, tr.agent, tr.agent }));
        if (tr.do_file.len > 0 and v.text(try std.fmt.allocPrint(a, "tasks/{s}", .{tr.do_file})) == null)
            try out.append(a, try std.fmt.allocPrint(a, "triggers.ini: schedule {s} names tasks/{s}, which is not in the setup file or the data folder", .{ tr.name, tr.do_file }));
    };
    // the workflows as they will be, each against those triggers and definitions
    var read: std.ArrayList(workflows.Workflow) = .empty;
    for (try v.names("workflows", ".wf")) |name| {
        const path = try std.fmt.allocPrint(a, "workflows/{s}.wf", .{name});
        const new = v.inSetup(path) != null;
        const text = v.text(path) orelse continue;
        var d: workflows.Diag = .{};
        // one of the setup's that doesn't read was said by `fileProblem`
        const w = workflows.parse(a, name, text, &d) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadWorkflow => continue,
        };
        if (new) for (w.phrases) |p| for (read.items) |o| for (o.phrases) |q| if (std.mem.eql(u8, p, q))
            try out.append(a, try std.fmt.allocPrint(a, "{s}: the phrase \"{s}\" starts workflow {s} already", .{ path, p, o.name }));
        try read.append(a, w);
        if (!new and !trig_new) continue;
        if (!trig_reads) {
            try out.append(a, try std.fmt.allocPrint(a, "{s} can't be checked: the data folder's triggers.ini doesn't read (harness doctor says where)", .{path}));
            continue;
        }
        _ = workflows.check(a, w, .{ .triggers = tlist, .agent = agentThere, .agent_ctx = defs_ctx }, &d) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadWorkflow => try out.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ try workflows.lineProblem(a, path, text, d), if (new) "" else " (yours, with the setup's triggers.ini)" })),
        };
    }
    // a skill is its SKILL.md and what goes with it
    for (v.files) |f| {
        if (kindOf(f.path) != .skill) continue;
        const md = try std.fmt.allocPrint(a, "skills/{s}/SKILL.md", .{deepParts(f.path).name});
        if (v.text(md) != null) continue;
        const said = for (out.items) |o| {
            if (std.mem.indexOf(u8, o, md) != null) break true;
        } else false;
        if (!said) try out.append(a, try std.fmt.allocPrint(a, "{s} is not in the setup file or the data folder: a skill is its SKILL.md and the files beside it", .{md}));
    }
    // a tool the agent wrote is whole in the setup file: its tool.ini and
    // every file, within what an installed tool may hold (one that is not
    // would be written and then never offered)
    var seen: std.ArrayList([]const u8) = .empty;
    for (v.files) |f| {
        if (kindOf(f.path) != .tool) continue;
        const name = deepParts(f.path).name;
        const again = for (seen.items) |n| {
            if (std.mem.eql(u8, n, name)) break true;
        } else false;
        if (again) continue;
        try seen.append(a, name);
        var its: std.ArrayList(owntools.File) = .empty;
        for (v.files) |g| if (kindOf(g.path) == .tool and std.mem.eql(u8, deepParts(g.path).name, name))
            try its.append(a, .{ .path = deepParts(g.path).rel, .text = g.text });
        switch (try owntools.fromFiles(a, name, its.items)) {
            .tool => {},
            .why => |why| try out.append(a, try std.fmt.allocPrint(a, "tools/{s} is no tool as the setup file has it: {s}", .{ util.cut(name, 64), why })),
        }
    }
    return out.items;
}

// ---- the secrets a setup expects ----

pub const Expect = struct { name: []const u8, what: []const u8 };

/// What a setup needs that no setup file holds: stored secrets by name,
/// and the servers signed in to in a browser.
pub const Needs = struct { secrets: []const Expect = &.{}, sign_ins: []const []const u8 = &.{} };

fn expect(a: Allocator, list: *std.ArrayList(Expect), name: []const u8, what: []const u8) !void {
    if (name.len == 0) return;
    for (list.items) |e| if (std.mem.eql(u8, e.name, name)) return;
    try list.append(a, .{ .name = name, .what = what });
}

/// The stored secrets the files name, as `harness secret list` finds
/// them: the keys of the providers in use, the search key, the bot's
/// token, the proxy's clients, the MCP servers' and the folders'.
pub fn needs(a: Allocator, files: []const File) !Needs {
    var list: std.ArrayList(Expect) = .empty;
    var sign_ins: std.ArrayList([]const u8) = .empty;
    for (files) |f| switch (kindOf(f.path) orelse continue) {
        .config => {
            const cfg = config.parse(a, f.text) catch continue;
            const set = try model.Providers.resolve(a, config.providerSettings(cfg), model.no_keys);
            var values: [4][]const u8 = undefined;
            for (try set.used(a, config.modelValues(cfg, &values))) |p| if (p.auth != .none) try expect(a, &list, p.key_name, try std.fmt.allocPrint(a, "the {s} key", .{p.name}));
            for ([_][]const u8{ cfg.voice.provider, cfg.desk.speak }) |name| if (set.find(name)) |p| {
                if (p.auth != .none) try expect(a, &list, p.key_name, try std.fmt.allocPrint(a, "the {s} key", .{p.name}));
            };
            try expect(a, &list, cfg.search.key, "the search key");
            if (cfg.chat.telegram) try expect(a, &list, cfg.chat.token, "the Telegram bot's token, if you use Telegram");
            if (cfg.memory.embeddings.len > 0 and !std.mem.eql(u8, cfg.memory.embeddings, "off")) try expect(a, &list, "embeddings", "the embeddings service's key, if it takes one");
            for (cfg.clients) |c| try expect(a, &list, c.token, try std.fmt.allocPrint(a, "the token of the outside agent {s}", .{c.name}));
        },
        .mcp => for (mcp.parseConfig(a, f.text) catch continue) |sc| {
            for (sc.secrets) |es| try expect(a, &list, es.secret, try std.fmt.allocPrint(a, "MCP {s}, as {s}", .{ sc.name, es.env }));
            try expect(a, &list, sc.token, try std.fmt.allocPrint(a, "MCP {s}'s token", .{sc.name}));
            try expect(a, &list, sc.client_secret, try std.fmt.allocPrint(a, "the secret of MCP {s}'s sign-in client", .{sc.name}));
            if (sc.login) try sign_ins.append(a, sc.name);
        },
        .folders => {
            const fs = folders.parse(a, f.text) catch continue;
            for (fs.sections) |sec| for (sec.vars) |v| try expect(a, &list, v.secret, try std.fmt.allocPrint(a, "folders.ini [{s}], as {s}", .{ sec.name, v.name }));
        },
        else => {},
    };
    return .{ .secrets = list.items, .sign_ins = sign_ins.items };
}

// ---- export ----

/// A file found in the data folder: its text, or why it stays out.
const Found = struct { path: []const u8, text: []const u8 = "", why: ?[]const u8 = null };

fn lessFound(_: void, x: Found, y: Found) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

/// Reads what is at `rel` (a file of the data folder, `/` between
/// parts) into `out`: its text, or why it is not a setup's.
fn find(r: Run, d: Io.Dir, name: []const u8, rel: []const u8, out: *std.ArrayList(Found)) !void {
    if (try pathProblem(r.a, rel)) |why| return out.append(r.a, .{ .path = rel, .why = why });
    const text = d.readFileAlloc(r.io, name, r.a, .limited(max_file + 1)) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.StreamTooLong => return out.append(r.a, .{ .path = rel, .why = "it is over 256 KB" }),
        else => return out.append(r.a, .{ .path = rel, .why = try std.fmt.allocPrint(r.a, "it can't be read: {s}", .{@errorName(e)}) }),
    };
    try out.append(r.a, .{ .path = rel, .text = text, .why = textProblem(text) });
}

/// Every file under `dir`; folders below it only where a skill or a
/// tool keeps its files (`depth` more levels). A link is never followed.
fn findIn(r: Run, dir: []const u8, rel: []const u8, depth: usize, out: *std.ArrayList(Found)) !void {
    var d = Io.Dir.cwd().openDir(r.io, dir, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return out.append(r.a, .{ .path = rel, .why = try std.fmt.allocPrint(r.a, "it can't be read: {s}", .{@errorName(e)}) }),
    };
    defer d.close(r.io);
    var it = d.iterate();
    while (try it.next(r.io)) |e| {
        const path = try std.fmt.allocPrint(r.a, "{s}/{s}", .{ rel, e.name });
        const kind = if (e.kind != .unknown) e.kind else (d.statFile(r.io, e.name, .{ .follow_symlinks = false }) catch continue).kind;
        switch (kind) {
            .file => try find(r, d, e.name, path, out),
            .sym_link => try out.append(r.a, .{ .path = path, .why = "it is a link" }),
            .directory => if (e.name[0] == '.') {
                try out.append(r.a, .{ .path = path, .why = "it is a hidden folder" });
            } else if (depth == 0) {
                try out.append(r.a, .{ .path = path, .why = "it is a folder" });
            } else try findIn(r, try std.fs.path.join(r.a, &.{ dir, e.name }), path, depth - 1, out),
            else => try out.append(r.a, .{ .path = path, .why = "it is no file" }),
        }
    }
}

/// What an export holds and what it left out, each line naming its file.
pub const Gathered = struct { files: []const File, left: []const []const u8 };

fn skillMdIn(files: []const File, name: []const u8) bool {
    for (files) |f| {
        if (kindOf(f.path) != .skill) continue;
        const p = deepParts(f.path);
        if (std.mem.eql(u8, p.name, name) and std.mem.eql(u8, p.rel, "SKILL.md")) return true;
    }
    return false;
}

/// The data folder's setup: its files by path, each as it goes (`kept`),
/// read by harness's own parser, holding no stored secret.
pub fn gather(r: Run) !Gathered {
    const a = r.a;
    var found: std.ArrayList(Found) = .empty;
    var home = Io.Dir.cwd().openDir(r.io, r.home, .{}) catch |e| {
        say(r, "Can't read {s}: {s}\n", .{ r.home, @errorName(e) });
        return error.Reported;
    };
    defer home.close(r.io);
    for (top_files) |f| {
        const st = home.statFile(r.io, f.name, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .file => try find(r, home, f.name, f.name, &found),
            .sym_link => try found.append(a, .{ .path = f.name, .why = "it is a link" }),
            else => try found.append(a, .{ .path = f.name, .why = "it is no file" }),
        }
    }
    for (flat_folders ++ deep_folders, 0..) |folder, i| {
        const st = home.statFile(r.io, folder, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) {
            try found.append(a, .{ .path = folder, .why = "it is a link" });
            continue;
        }
        try findIn(r, try std.fs.path.join(a, &.{ r.home, folder }), folder, if (i < flat_folders.len) 0 else 8, &found);
    }
    std.mem.sort(Found, found.items, {}, lessFound);
    var files: std.ArrayList(File) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    var size: usize = (try render(a, r.version, &.{})).len;
    for (found.items) |f| {
        if (f.why) |why| {
            try left.append(a, try std.fmt.allocPrint(a, "{s} ({s})", .{ f.path, why }));
            continue;
        }
        const k = try kept(a, kindOf(f.path).?, f.text, r.stored);
        try left.appendSlice(a, k.left);
        const file: File = .{ .path = f.path, .text = k.text };
        if (try fileProblem(a, file)) |why| {
            try left.append(a, try std.fmt.allocPrint(a, "{s} ({s}it doesn't read: {s})", .{ f.path, if (k.left.len > 0) "without those lines " else "", why }));
            continue;
        }
        if (try storedIn(r.gpa, k.text, r.stored)) |name| {
            try left.append(a, try std.fmt.allocPrint(a, "{s} (it holds the stored secret {s})", .{ f.path, name }));
            continue;
        }
        var one: std.ArrayList(u8) = .empty;
        try entry(&one, a, file);
        if (size + one.items.len + 2 > max_total) {
            try left.append(a, try std.fmt.allocPrint(a, "{s} (with it the setup file would pass 4 MB)", .{f.path}));
            continue;
        }
        if (files.items.len == max_files) {
            try left.append(a, try std.fmt.allocPrint(a, "{s} (a setup file holds at most 2,000 files)", .{f.path}));
            continue;
        }
        size += one.items.len + 2;
        try files.append(a, file);
    }
    // a skill whose SKILL.md stayed out is no skill: its other files stay out too
    var whole: std.ArrayList(File) = .empty;
    for (files.items) |f| {
        if (kindOf(f.path) == .skill and !skillMdIn(files.items, deepParts(f.path).name)) {
            try left.append(a, try std.fmt.allocPrint(a, "{s} (its skill's SKILL.md is not in the setup file)", .{f.path}));
        } else try whole.append(a, f);
    }
    return .{ .files = whole.items, .left = left.items };
}

fn entry(out: *std.ArrayList(u8), a: Allocator, f: File) !void {
    try out.appendSlice(a, "{\"path\":");
    try util.jsonString(out, a, f.path);
    try out.appendSlice(a, ",\"text\":");
    try util.jsonString(out, a, f.text);
    try out.append(a, '}');
}

/// The setup file's bytes: one JSON text, a file a line, by path. No time
/// is in it: the same data folder gives the same bytes.
pub fn render(a: Allocator, version: []const u8, files: []const File) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"harness_setup\":{d},\"version\":", .{format});
    try util.jsonString(&out, a, util.cut(version, 64));
    try out.appendSlice(a, ",\"files\":[\n");
    for (files, 0..) |f, i| {
        try entry(&out, a, f);
        try out.appendSlice(a, if (i + 1 < files.len) ",\n" else "\n");
    }
    try out.appendSlice(a, "]}\n");
    return out.items;
}

/// The data folder's own name in a setup file's: its last part, in
/// letters, digits, `-` and `_`; `harness` when that leaves nothing.
fn exportName(a: Allocator, home: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (std.fs.path.basename(std.mem.trimEnd(u8, home, "/\\"))) |c| if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') try out.append(a, c);
    return std.fmt.allocPrint(a, "{s}{s}", .{ if (out.items.len > 0) out.items else "harness", file_end });
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

const never = "Never in a setup file: your stored secrets, state/, log/, memory/, workspace/, people, household lists, logins, profiles, avatars and apps.\n";

/// `harness setup export [FILE]`. 0: written; 1: refused.
pub fn runExport(r_in: Run, file: ?[]const u8) !u8 {
    var r = r_in;
    const a = r.a;
    var got = gather(r) catch |e| switch (e) {
        error.Reported => return 1,
        else => return e,
    };
    // the secrets these files name, looked for in them too: the folder's
    // own list has only those of settings that read as they are
    if (r.secret) |get| {
        var all: std.ArrayList(scrub.Secret) = .empty;
        try all.appendSlice(a, r.stored);
        for ((try needs(a, got.files)).secrets) |e| {
            const known = for (r.stored) |s| {
                if (std.mem.eql(u8, s.name, e.name)) break true;
            } else false;
            if (known) continue;
            if (get(r.secret_ctx, e.name)) |value| try all.append(a, .{ .name = e.name, .value = value });
        }
        if (all.items.len > r.stored.len) {
            r.stored = all.items;
            got = gather(r) catch |e| switch (e) {
                error.Reported => return 1,
                else => return e,
            };
        }
    }
    if (got.files.len == 0) {
        say(r, "No settings file in {s} to export; nothing written.\n", .{r.home});
        for (got.left) |l| say(r, "  {s}\n", .{l});
        return 1;
    }
    const path = file orelse try exportName(a, r.home);
    // only a setup file is written over
    var head: [17]u8 = undefined;
    if (Io.Dir.cwd().readFile(r.io, path, &head)) |start| {
        if (!std.mem.eql(u8, start, "{\"harness_setup\":")) {
            say(r, "{s} is there and is no setup file; name another file.\n", .{path});
            return 1;
        }
    } else |e| if (e != error.FileNotFound) {
        say(r, "{s} is there and can't be read ({s}); name another file.\n", .{ path, @errorName(e) });
        return 1;
    }
    const text = try render(a, r.version, got.files);
    util.writeReplace(r.io, path, text) catch |e| {
        say(r, "Can't write {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    say(r, "Wrote {s}: {d} file{s}, {d} KB.\n", .{ path, got.files.len, plural(got.files.len), (text.len + 1023) / 1024 });
    for (got.files) |f| say(r, "  {s}\n", .{f.path});
    if (got.left.len > 0) {
        say(r, "Left out:\n", .{});
        for (got.left) |l| say(r, "  {s}\n", .{l});
    }
    say(r, never, .{});
    const need = try needs(a, got.files);
    if (need.secrets.len > 0) {
        say(r, "This setup expects these stored secrets (their names; no value is in the file):\n", .{});
        for (need.secrets) |e| say(r, "  {s}  ({s})\n", .{ e.name, e.what });
    } else say(r, "This setup names no stored secret.\n", .{});
    if (need.sign_ins.len > 0) say(r, "It signs in to: {s} (harness mcp login NAME, where it is imported).\n", .{try std.mem.join(a, ", ", need.sign_ins)});
    // what the files name in each other, with nothing of yours behind them
    const alone = try crossProblems(.{ .io = r.io, .a = a, .home = null, .files = got.files });
    if (alone.len > 0) {
        say(r, "A data folder without your other files would refuse this setup as it is:\n", .{});
        for (alone) |l| say(r, "  {s}\n", .{l});
    }
    say(r, "The files go in as you wrote them, comments too, but for the lines named above. Read {s} before you give it to anyone.\n", .{path});
    return 0;
}

// ---- reading a setup file ----

pub const Parsed = union(enum) {
    files: struct { version: []const u8, files: []const File },
    /// Why it is no setup file harness reads.
    why: []const u8,
};

/// A setup file's bytes as its files; nothing of it is trusted yet.
pub fn parse(a: Allocator, bytes: []const u8) !Parsed {
    // a key twice is refused: one reader could take the first, another the last
    const root = std.json.parseFromSliceLeaky(jv.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return .{ .why = "it is not a setup file (not one JSON text)" },
    };
    const n = jv.int(jv.get(root, "harness_setup")) orelse return .{ .why = "it is not a setup file (no \"harness_setup\")" };
    if (n != format) return .{ .why = try std.fmt.allocPrint(a, "it is a setup file of format {d}; this harness reads format {d}", .{ n, format }) };
    const list = jv.arr(jv.get(root, "files")) orelse return .{ .why = "it is not a setup file (no \"files\")" };
    var files: std.ArrayList(File) = .empty;
    if (list.len > max_files) return .{ .why = "it holds more than 2,000 files" };
    for (list, 1..) |v, i| {
        const path = jv.str(jv.get(v, "path")) orelse return .{ .why = try std.fmt.allocPrint(a, "its file {d} has no path", .{i}) };
        const text = jv.str(jv.get(v, "text")) orelse return .{ .why = try std.fmt.allocPrint(a, "its file {d} has no text", .{i}) };
        try files.append(a, .{ .path = path, .text = text });
    }
    return .{ .files = .{ .version = jv.str(jv.get(root, "version")) orelse "", .files = files.items } };
}

/// A path as it may be said back: no control character, not too long.
fn shown(a: Allocator, path: []const u8) ![]const u8 {
    const out = try a.dupe(u8, util.cut(path, 120));
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
    return out;
}

/// What stops a setup's files before any parser reads them: a path that
/// is none of a setup's, the same file twice (in any case: some systems
/// hold one file for both), a file that is not text or over the limit.
pub fn listProblems(a: Allocator, files: []const File) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (files, 0..) |f, i| {
        if (try pathProblem(a, f.path)) |why| {
            try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ try shown(a, f.path), why }));
            continue;
        }
        for (files[0..i]) |o| if (std.ascii.eqlIgnoreCase(o.path, f.path)) {
            try out.append(a, try std.fmt.allocPrint(a, "{s}: it is in the setup file twice", .{f.path}));
            break;
        };
        if (textProblem(f.text)) |why| try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ f.path, why }));
    }
    return out.items;
}

/// The part of `path` (under `home`) that is a link, or is no folder
/// where one must be; null: the way to it is plain folders, inside the
/// data folder. harness writes through no link.
fn linkProblem(io: Io, a: Allocator, home: []const u8, path: []const u8) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    var at: usize = 0;
    var deepest: []const u8 = home;
    while (at < path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        const part = path[0..end];
        const last = end == path.len;
        at = end + 1;
        const abs = try inHome(a, home, part);
        const st = cwd.statFile(io, abs, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => break,
            else => return try std.fmt.allocPrint(a, "{s} can't be looked at ({s})", .{ part, @errorName(e) }),
        };
        if (st.kind == .sym_link) return try std.fmt.allocPrint(a, "{s} is a link; harness writes through none", .{part});
        if (last and st.kind != .file) return try std.fmt.allocPrint(a, "{s} is there and is no file", .{part});
        if (!last and st.kind != .directory) return try std.fmt.allocPrint(a, "{s} is there and is no folder", .{part});
        if (!last) deepest = abs;
    }
    // what the system says the folder is (a junction, a mount): still inside
    const real_home = cwd.realPathFileAlloc(io, home, a) catch return null;
    const real = cwd.realPathFileAlloc(io, deepest, a) catch return null;
    const inside = std.mem.startsWith(u8, real, real_home) and (real.len == real_home.len or real[real_home.len] == std.fs.path.sep);
    if (!inside) return try std.fmt.allocPrint(a, "{s} leads out of the data folder", .{path});
    return null;
}

// ---- what a setup lets happen ----

fn commas(a: Allocator, items: []const []const u8) ![]const u8 {
    return std.mem.join(a, ", ", items);
}

/// The lines of a file harness has no reader for yet, as written, without
/// comments and blanks.
fn plainLines(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, ini.dropBom(raw), " \t\r");
        if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
        try out.print(a, "  {s}\n", .{util.cut(line, 200)});
    }
}

/// What matters for safety in a setup's files, in harness's words: what
/// its rules allow, the MCP servers and where they are, what starts runs
/// by itself, each definition's tools, where commands run, what the agent
/// may change about itself unasked, where conversations are sent. Each
/// file is read by its own parser. `own_rules`: the data folder's rules
/// as they are (null: none), to say which of its denies the setup drops.
pub fn safetyReading(a: Allocator, files: []const File, own_rules: ?[]const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    const textOf = struct {
        fn f(fs: []const File, path: []const u8) ?[]const u8 {
            for (fs) |x| if (std.mem.eql(u8, x.path, path)) return x.text;
            return null;
        }
    }.f;
    try o.appendSlice(a, "What this setup lets happen:\n");
    // rules
    if (textOf(files, "rules")) |text| {
        const rs = rules.parse(a, text) catch &.{};
        var n: usize = 0;
        for (rs) |ru| if (ru.action == .allow) {
            if (n == 0) try o.appendSlice(a, "Its rules allow without asking:\n");
            n += 1;
            try o.print(a, "  line {d}: allow {s}{s}{s} {s}{s}{s}{s}\n", .{ ru.line, ru.tool, if (ru.env != null) "@" else "", ru.env orelse "", ru.pattern, if (ru.section != null) "  (for " else "", ru.section orelse "", if (ru.section != null) ")" else "" });
        };
        if (n == 0) try o.appendSlice(a, "Its rules allow nothing the tools' defaults don't.\n");
        // a deny of yours that goes with your file
        var dropped: usize = 0;
        for (rules.parse(a, own_rules orelse "") catch &.{}) |mine| {
            if (mine.action != .deny) continue;
            const stays = for (rs) |ru| {
                if (ru.action == .deny and std.mem.eql(u8, ru.tool, mine.tool) and std.mem.eql(u8, ru.pattern, mine.pattern) and std.mem.eql(u8, ru.env orelse "", mine.env orelse "") and std.mem.eql(u8, ru.section orelse "", mine.section orelse "")) break true;
            } else false;
            if (stays) continue;
            if (dropped == 0) try o.appendSlice(a, "Your rules deny these, and its rules don't:\n");
            dropped += 1;
            try o.print(a, "  deny {s}{s}{s} {s}{s}{s}{s}\n", .{ mine.tool, if (mine.env != null) "@" else "", mine.env orelse "", mine.pattern, if (mine.section != null) "  (for " else "", mine.section orelse "", if (mine.section != null) ")" else "" });
        }
    } else try o.appendSlice(a, "Rules: none in it; yours stay.\n");
    // MCP servers
    if (textOf(files, "mcp.ini")) |text| {
        const cfgs = mcp.parseConfig(a, text) catch &.{};
        if (cfgs.len == 0) try o.appendSlice(a, "MCP servers: none.\n") else try o.appendSlice(a, "MCP servers (programs and services whose tools the agent may call):\n");
        for (cfgs) |sc| {
            if (sc.url.len > 0) {
                try o.print(a, "  {s}: {s}", .{ sc.name, sc.url });
            } else {
                try o.print(a, "  {s}: a program on this computer, {s}: {s}", .{ sc.name, if (sc.environment.len > 0) try std.fmt.allocPrint(a, "in the sandbox {s}", .{sc.environment}) else "run as you, outside any sandbox", sc.command });
            }
            if (sc.secrets.len > 0) {
                var names: std.ArrayList([]const u8) = .empty;
                for (sc.secrets) |es| try names.append(a, es.secret);
                try o.print(a, "; given your stored secret{s} {s}", .{ plural(names.items.len), try commas(a, names.items) });
            }
            if (sc.token.len > 0) try o.print(a, "; sent your stored secret {s}", .{sc.token});
            if (sc.headers.len > 0) try o.print(a, "; {d} header{s} of its own", .{ sc.headers.len, plural(sc.headers.len) });
            if (sc.login) try o.appendSlice(a, "; signed in to in your browser");
            switch (sc.reads) {
                .none => {},
                else => try o.appendSlice(a, "; its reading tools run unasked (reads =)"),
            }
            if (sc.own) try o.appendSlice(a, "; counted as your own (own = yes)");
            if (sc.money.len > 0) try o.print(a, "; money tools, asked every time: {s}", .{try commas(a, sc.money)});
            try o.append(a, '\n');
        }
    } else try o.appendSlice(a, "MCP servers: none in it; yours stay.\n");
    // triggers
    if (textOf(files, "triggers.ini")) |text| {
        var d: triggers.Diag = .{};
        const ts = triggers.parse(a, text, .triggers, &d) catch &.{};
        var runs: usize = 0;
        for (ts) |tr| {
            if (tr.action != .do and tr.action != .start) continue;
            if (runs == 0) try o.appendSlice(a, "Triggers that start runs by themselves, nobody watching:\n");
            runs += 1;
            try o.print(a, "  {s}: {s}", .{ tr.name, try triggers.reading(a, tr, "the check model") });
            if (tr.tools) |tl| try o.print(a, " Its runs may use {s} alone.", .{try commas(a, tl)});
            try o.append(a, '\n');
        }
        if (runs == 0) try o.appendSlice(a, "Triggers: none starts a run.\n");
        if (ts.len > runs) try o.print(a, "  and {d} that only say or post something\n", .{ts.len - runs});
    } else try o.appendSlice(a, "Triggers: none in it; yours stay.\n");
    // goals: the file's own lines, as the owner will have them
    if (textOf(files, "goals.ini")) |text| {
        try o.appendSlice(a, "Goals (each runs the agent on a schedule, nobody watching), as goals.ini has them:\n");
        try plainLines(a, &o, text);
    }
    // workflows
    {
        var n: usize = 0;
        for (files) |f| {
            if (kindOf(f.path) != .workflow) continue;
            if (n == 0) try o.appendSlice(a, "Workflows:\n");
            n += 1;
            var d: workflows.Diag = .{};
            const name = stem(f.path["workflows/".len..], ".wf").?;
            const w = workflows.parse(a, name, f.text, &d) catch continue;
            var tools: std.ArrayList([]const u8) = .empty;
            for (w.steps) |s| switch (s.action) {
                .tool => |tl| try tools.append(a, tl.name),
                else => {},
            };
            try o.print(a, "  {s}: {d} step{s}; started by {s}{s}{s}\n", .{ name, w.steps.len, plural(w.steps.len), try commas(a, w.start), if (tools.items.len > 0) "; calls " else "", try commas(a, tools.items) });
        }
    }
    // definitions
    {
        var n: usize = 0;
        for (files) |f| {
            if (kindOf(f.path) != .agent) continue;
            if (n == 0) try o.appendSlice(a, "Definitions and the tools each may use:\n");
            n += 1;
            var d: agents.Diag = .{};
            const name = stem(f.path["agents/".len..], ".md").?;
            const def = agents.parse(a, name, f.text, &d) catch continue;
            try o.print(a, "  {s}: {s}", .{ name, try commas(a, def.tools) });
            if (def.model.len > 0) try o.print(a, "; model {s}", .{def.model});
            if (def.environment_given) try o.print(a, "; its commands run in {s}", .{def.environment});
            if (def.worker.len > 0) try o.print(a, "; its runs are done by the outside harness {s}", .{def.worker});
            try o.append(a, '\n');
        }
    }
    // tools the agent wrote: no reader yet, so their names
    {
        var names: std.ArrayList([]const u8) = .empty;
        for (files) |f| {
            if (kindOf(f.path) != .tool) continue;
            const name = deepParts(f.path).name;
            for (names.items) |x| {
                if (std.mem.eql(u8, x, name)) break;
            } else try names.append(a, name);
        }
        if (names.items.len > 0) try o.print(a, "Tools that are programs in the setup file (read them: tools/NAME/): {s}\n", .{try commas(a, names.items)});
    }
    // skills with scripts
    {
        var said = false;
        for (files) |f| {
            if (kindOf(f.path) != .skill) continue;
            const p = deepParts(f.path);
            if (!std.mem.startsWith(u8, p.rel, "scripts/")) continue;
            if (!said) try o.appendSlice(a, "Skills with scripts the agent may be told to run:\n");
            said = true;
            try o.print(a, "  {s}\n", .{f.path});
        }
    }
    // environments
    if (textOf(files, "environments.ini")) |text| {
        if (environments.parse(a, text)) |envs| {
            try o.print(a, "Where commands run: your own runs' in {s}{s}; runs nobody watches in {s}{s}.\n", .{
                if (envs.default_given) envs.default else "host, or the built-in sandbox where one can run",
                if (envs.default_given and std.mem.eql(u8, envs.default, "host")) " (this computer itself, outside any sandbox)" else "",
                envs.unattended,
                if (std.mem.eql(u8, envs.unattended, "host")) " (this computer itself, outside any sandbox)" else "",
            });
            for (envs.envs) |e| {
                if (e.built_in) continue;
                try o.print(a, "  {s}: {s}{s}\n", .{ e.name, try environments.describe(a, e), if (e.read.len > 0) try std.fmt.allocPrint(a, "; reads {s} too", .{try commas(a, e.read)}) else "" });
            }
            for (envs.pins) |p| try o.print(a, "  runs by {s} always run in {s}\n", .{ p.who, p.env });
        } else |_| {}
    } else try o.appendSlice(a, "Where commands run: nothing in it; yours stays.\n");
    // folders: the stored secrets commands get
    if (textOf(files, "folders.ini")) |text| if (folders.parse(a, text)) |fs| {
        for (fs.sections) |sec| for (sec.vars) |v|
            try o.print(a, "Commands started in the workspace folder {s} get your stored secret {s} (as {s}).\n", .{ sec.name, v.secret, v.name });
    } else |_| {};
    // standing permissions: the file's own lines, as the owner will have them
    if (textOf(files, "standing.ini")) |text| {
        try o.appendSlice(a, "Standing permissions (what the agent may change about itself WITHOUT asking you), as standing.ini has them:\n");
        try plainLines(a, &o, text);
    } else try o.appendSlice(a, "Standing permissions: none in it.\n");
    // where conversations go, and who else comes in
    if (textOf(files, "config.ini")) |text| if (config.parse(a, text)) |cfg| {
        const set = try model.Providers.resolve(a, config.providerSettings(cfg), model.no_keys);
        var values: [4][]const u8 = undefined;
        try o.appendSlice(a, "Your conversations are sent to:");
        for (try set.used(a, config.modelValues(cfg, &values)), 0..) |p, i| try o.print(a, "{s} {s} ({s})", .{ if (i > 0) "," else "", p.name, if (p.url.len > 0) p.url else "no address set" });
        try o.append(a, '\n');
        for (cfg.workers) |w| try o.print(a, "An outside harness it starts as a worker, {s}: {s}{s}\n", .{ w.name, w.command, if (w.sandbox) " (in a sandbox)" else " (run as you)" });
        for (cfg.clients) |c| try o.print(a, "An outside agent it lets in, {s}: the MCP servers {s}{s}\n", .{ c.name, if (c.servers.len > 0) try commas(a, c.servers) else "(none)", if (c.money) ", money tools too (asked every time)" else "" });
        // the other services, where they are not the ones harness init writes
        const usual: config.Config = .{};
        for ([_][3][]const u8{
            .{ "Searches go to", cfg.search.url, usual.search.url },
            .{ "The Telegram bot's messages and its token go to", cfg.chat.api, usual.chat.api },
            .{ "WhatsApp's messages and its token go to", cfg.whatsapp.api, usual.whatsapp.api },
            .{ "Your memory items go, for ranking, to", cfg.memory.embeddings, usual.memory.embeddings },
        }) |x| if (!std.mem.eql(u8, x[1], x[2]) and !std.mem.eql(u8, x[1], "off")) try o.print(a, "{s} {s}\n", .{ x[0], x[1] });
    } else |_| {};
    // where `harness connect` sends a sign-in
    if (textOf(files, "connectors.ini")) |text| if (connectors.parse(a, text)) |entries| {
        for (entries) |e| try o.print(a, "harness connect {s} would set up {s}\n", .{ e.name, if (e.url.len > 0) e.url else e.command });
    } else |_| {};
    try o.appendSlice(a, "Import only a setup you made or have read.\n");
    return o.items;
}

// ---- import ----

const State = enum { new, replaces, same };

/// What an import wrote, for its report.
const Done = struct { written: []const []const u8, failed: ?[]const u8 = null };

/// `harness setup import FILE [--yes]`: reads the file, checks every
/// path and every file, shows what would change and what the setup lets
/// happen, asks (or takes `--yes`), then writes. 0: imported, nothing to
/// import, or the owner said no; 1: refused, nothing written (or said
/// plainly what was); 2: no terminal to ask at and no `--yes`.
pub fn runImport(r: Run, file: []const u8, yes: bool) !u8 {
    const a = r.a;
    const core = @import("core.zig");
    const cwd = Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(r.io, file, a, .limited(max_total + 1)) catch |e| {
        if (e == error.StreamTooLong) say(r, "{s} is over 4 MB: no setup file is. Nothing imported.\n", .{file}) else say(r, "Can't read {s}: {s}\n", .{ file, @errorName(e) });
        return 1;
    };
    const got = switch (try parse(a, bytes)) {
        .why => |why| {
            say(r, "{s}: {s}. Nothing imported.\n", .{ file, why });
            return 1;
        },
        .files => |x| x,
    };
    const files = got.files;
    if (files.len == 0) {
        say(r, "{s} holds no file. Nothing imported.\n", .{file});
        return 1;
    }
    var problems: std.ArrayList([]const u8) = .empty;
    try problems.appendSlice(a, try listProblems(a, files));
    if (problems.items.len == 0) {
        for (files) |f| if (try linkProblem(r.io, a, r.home, f.path)) |why| try problems.append(a, why);
    }
    if (problems.items.len == 0) {
        for (files) |f| if (try fileProblem(a, f)) |why| try problems.append(a, why);
        if (problems.items.len == 0) try problems.appendSlice(a, try crossProblems(.{ .io = r.io, .a = a, .home = r.home, .files = files }));
    }
    var mask = try scrub.Scrubber.init(r.gpa, r.stored);
    defer mask.deinit();
    if (problems.items.len > 0) {
        var o: std.ArrayList(u8) = .empty;
        try o.print(a, "{s} can't be imported:\n", .{file});
        for (problems.items) |p| try o.print(a, "  {s}\n", .{p});
        try o.appendSlice(a, "Nothing imported: a setup goes in whole or not at all.\n");
        r.term.print(r.term.ctx, try askshow.visible(a, try mask.scrubAlloc(a, o.items)));
        return 1;
    }
    const paths = try core.Paths.init(a, r.home);
    if (core.lockHeld(r.io, paths)) {
        say(r, "harness is running on {s}; stop it first (harness stop), then import.\n", .{r.home});
        return 1;
    }
    // each file against yours
    const states = try a.alloc(State, files.len);
    var changes: usize = 0;
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s}: a setup of {d} file{s}{s}{s}, for {s}\n", .{ file, files.len, plural(files.len), if (got.version.len > 0) ", written by harness " else "", try shown(a, util.cut(got.version, 32)), r.home });
    for (files, states) |f, *st| {
        // one that is there and can't be read whole is not the same
        var unread = false;
        const old: ?[]const u8 = cwd.readFileAlloc(r.io, try inHome(a, r.home, f.path), a, .limited(max_total)) catch |e| switch (e) {
            error.FileNotFound => null,
            error.OutOfMemory => return e,
            else => blk: {
                unread = true;
                break :blk "";
            },
        };
        st.* = if (old == null) .new else if (!unread and std.mem.eql(u8, old.?, f.text)) .same else .replaces;
        if (st.* != .same) changes += 1;
        try o.print(a, "  {s}  {s}\n", .{ f.path, switch (st.*) {
            .new => "new",
            .replaces => "replaces yours",
            .same => "the same",
        } });
    }
    try o.append(a, '\n');
    try o.appendSlice(a, try safetyReading(a, files, cwd.readFileAlloc(r.io, paths.rules, a, .limited(1 << 20)) catch null));
    // what the file says is shown as it is: nothing hides or moves a line
    r.term.print(r.term.ctx, try askshow.visible(a, try mask.scrubAlloc(a, o.items)));
    if (changes == 0) {
        say(r, "\nEvery file is the same as yours: nothing to import.\n", .{});
        return 0;
    }
    if (!yes) {
        const ask = r.term.ask orelse {
            say(r, "\nNot a terminal: add --yes to import.\n", .{});
            return 2;
        };
        const answer = std.mem.trim(u8, ask(r.term.ctx, "\nImport? [y/N] ") orelse "", " \t\r\n");
        if (!(std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes"))) {
            say(r, "Nothing imported.\n", .{});
            return 0;
        }
    }
    // the folder is held while it is written, as an undo holds it
    const lock = core.takeLock(r.io, paths) catch |e| {
        if (e != error.AlreadyRunning) return e;
        say(r, "harness is running on {s}; stop it first (harness stop), then import. Nothing imported.\n", .{r.home});
        return 1;
    };
    defer lock.close(r.io);
    var tb: [20]u8 = undefined;
    const iso = util.isoTime(&tb, r.now_s);
    const stamp = try std.fmt.allocPrint(a, "setup-{s}{s}{s}-{s}{s}{s}", .{ iso[0..4], iso[5..7], iso[8..10], iso[11..13], iso[14..16], iso[17..19] });
    const kept_in = try std.fmt.allocPrint(a, "state/imports/{s}/before", .{stamp});
    // yours first, every one, before any is replaced
    for (files, states) |f, st| {
        if (st != .replaces) continue;
        keep(r, kept_in, f.path) catch |e| {
            say(r, "Can't keep a copy of your {s} ({s}). Nothing imported.\n", .{ f.path, @errorName(e) });
            return 1;
        };
    }
    const done = try write(r, files, states);
    report(r, paths, stamp, files, states, done, iso) catch |e| say(r, "The import's report couldn't be written ({s}).\n", .{@errorName(e)});
    if (done.failed) |why| {
        say(r, "\nImported in part: {s}. Written: {s}. Your files as they were are in {s}; put them back, or fix what stopped it and import again.\n", .{ why, if (done.written.len > 0) try commas(a, done.written) else "none", kept_in });
        return 1;
    }
    say(r, "\nImported {d} file{s}. How to undo it is in state/imports/{s}/report.md{s}\n", .{ done.written.len, plural(done.written.len), stamp, if (hasState(states, .replaces)) "; your files as they were are beside it, in before/." else "." });
    const need = try needs(a, files);
    var missing: usize = 0;
    for (need.secrets) |e| {
        if (r.secret) |get| if (get(r.secret_ctx, e.name) != null) continue;
        if (missing == 0) say(r, "This setup expects stored secrets{s}:\n", .{if (r.secret != null) " that are not here yet" else ""});
        missing += 1;
        say(r, "  harness secret add {s}    ({s})\n", .{ e.name, e.what });
    }
    for (need.sign_ins) |n| say(r, "  harness mcp login {s}\n", .{n});
    say(r, "Then run: harness doctor\n", .{});
    return 0;
}

fn hasState(states: []const State, want: State) bool {
    return std.mem.indexOfScalar(State, states, want) != null;
}

/// Copies the data folder's `path` into `kept_in` (a path of the data
/// folder too), under the same path.
fn keep(r: Run, kept_in: []const u8, path: []const u8) !void {
    const to = try std.fmt.allocPrint(r.a, "{s}/{s}", .{ kept_in, path });
    if (try linkProblem(r.io, r.a, r.home, to)) |_| return error.LinkOnTheWay;
    const old = try Io.Dir.cwd().readFileAlloc(r.io, try inHome(r.a, r.home, path), r.a, .limited(64 << 20));
    const abs = try inHome(r.a, r.home, to);
    _ = try Io.Dir.cwd().createDirPathStatus(r.io, std.fs.path.dirname(abs).?, agents.private_dir);
    try util.writeReplace(r.io, abs, old);
}

/// Writes the files that are new or replace one, each whole (a new file
/// renamed into place, readable by its owner alone), in folders only the
/// owner may change. Stops at the first that can't be written.
fn write(r: Run, files: []const File, states: []const State) !Done {
    var written: std.ArrayList([]const u8) = .empty;
    for (files, states) |f, st| {
        if (st == .same) continue;
        // looked at again: nothing is written through a link
        if (try linkProblem(r.io, r.a, r.home, f.path)) |why| return .{ .written = written.items, .failed = why };
        const abs = try inHome(r.a, r.home, f.path);
        const step: anyerror!void = blk: {
            _ = Io.Dir.cwd().createDirPathStatus(r.io, std.fs.path.dirname(abs).?, agents.private_dir) catch |e| break :blk e;
            break :blk util.writeReplace(r.io, abs, f.text);
        };
        step catch |e| return .{ .written = written.items, .failed = try std.fmt.allocPrint(r.a, "{s} couldn't be written ({s})", .{ f.path, @errorName(e) }) };
        try written.append(r.a, f.path);
    }
    return .{ .written = written.items };
}

/// `state/imports/setup-TIME/report.md`: what the import wrote and how to
/// take it back; and the log's line (how many files, no values).
fn report(r: Run, paths: @import("core.zig").Paths, stamp: []const u8, files: []const File, states: []const State, done: Done, iso: []const u8) !void {
    const a = r.a;
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "# Setup imported, {s}\n\n", .{iso});
    if (done.failed) |why| try o.print(a, "It stopped: {s}.\n\n", .{why});
    try o.appendSlice(a, "## To undo it\n\nWith harness stopped:\n\n");
    for (files, states) |f, st| {
        const was_written = for (done.written) |w| {
            if (std.mem.eql(u8, w, f.path)) break true;
        } else false;
        if (!was_written) continue;
        if (st == .new) try o.print(a, "- {s} was new: remove it\n", .{f.path}) else try o.print(a, "- {s}: put back state/imports/{s}/before/{s}\n", .{ f.path, stamp, f.path });
    }
    if (try linkProblem(r.io, a, r.home, try std.fmt.allocPrint(a, "state/imports/{s}/report.md", .{stamp}))) |_| return error.LinkOnTheWay;
    const dir = try std.fs.path.join(a, &.{ paths.state, "imports", stamp });
    _ = try Io.Dir.cwd().createDirPathStatus(r.io, dir, agents.private_dir);
    try util.writeReplace(r.io, try std.fs.path.join(a, &.{ dir, "report.md" }), o.items);
    try Io.Dir.cwd().createDirPath(r.io, paths.log_dir);
    var log = try @import("log.zig").Log.open(r.gpa, r.io, paths.log);
    defer log.close();
    try log.setSecrets(r.stored);
    try log.write(.config, false, .{ .event = "import", .from = "setup", .files = done.written.len, .stopped = done.failed != null });
}

// ---- tests ----

const t = std.testing;

/// 2026-12-08 12:00 UTC.
fn testNow() i64 {
    return util.daysFromCivil(2026, 12, 8) * 86400 + 12 * 3600;
}

fn contains(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

/// Two data folders in a temporary one (`a` and `b`), what the commands
/// print, and the owner's answer.
const Fx = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    out: std.ArrayList(u8) = .empty,
    answer: ?[]const u8 = null,
    stored: []const scrub.Secret = &.{},
    /// What the store holds, asked by name (none: nobody can say).
    values: []const scrub.Secret = &.{},

    fn value(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const f: *Fx = @ptrCast(@alignCast(ctx.?));
        for (f.values) |v| if (std.mem.eql(u8, v.name, name)) return v.value;
        return null;
    }

    fn init(f: *Fx) !void {
        f.* = .{ .tmp = t.tmpDir(.{ .iterate = true }), .arena = .init(t.allocator), .base = "" };
        f.base = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator());
        try f.tmp.dir.createDirPath(t.io, "a");
        try f.tmp.dir.createDirPath(t.io, "b");
    }

    fn deinit(f: *Fx) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn al(f: *Fx) Allocator {
        return f.arena.allocator();
    }

    fn print(ctx: ?*anyopaque, text: []const u8) void {
        const f: *Fx = @ptrCast(@alignCast(ctx.?));
        f.out.appendSlice(f.al(), text) catch {};
    }

    fn ask(ctx: ?*anyopaque, question: []const u8) ?[]const u8 {
        const f: *Fx = @ptrCast(@alignCast(ctx.?));
        f.out.appendSlice(f.al(), question) catch {};
        return f.answer;
    }

    fn home(f: *Fx, which: []const u8) []const u8 {
        return std.fs.path.join(f.al(), &.{ f.base, which }) catch unreachable;
    }

    fn at(f: *Fx, which: []const u8) Run {
        return .{ .io = t.io, .gpa = t.allocator, .a = f.al(), .home = f.home(which), .term = .{ .ctx = f, .print = print, .ask = if (f.answer != null) ask else null }, .now_s = testNow(), .version = "9.9.9", .stored = f.stored, .secret = if (f.values.len > 0) value else null, .secret_ctx = f };
    }

    /// Writes `data` at `rel` (with `/`) under the temporary folder.
    fn put(f: *Fx, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirnamePosix(rel)) |d| try f.tmp.dir.createDirPath(t.io, d);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = data });
    }

    fn get(f: *Fx, rel: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(t.io, rel, f.al(), .unlimited);
    }

    fn there(f: *Fx, rel: []const u8) bool {
        _ = f.tmp.dir.statFile(t.io, rel, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    /// A setup file made by hand, at `x.json`; its path.
    fn setup(f: *Fx, files: []const File) ![]const u8 {
        try f.put("x.json", try render(f.al(), "9.9.9", files));
        return f.home("x.json");
    }

    fn said(f: *Fx, words: []const u8) bool {
        return contains(f.out.items, words);
    }

    /// Every file under `which`, by path, with its bytes: to see that
    /// nothing was written.
    fn snapshot(f: *Fx, which: []const u8) ![]const u8 {
        var o: std.ArrayList(u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var d = try f.tmp.dir.openDir(t.io, which, .{ .iterate = true });
        defer d.close(t.io);
        var w = try d.walk(f.al());
        defer w.deinit();
        while (try w.next(t.io)) |e| try names.append(f.al(), try std.fmt.allocPrint(f.al(), "{s} {s}", .{ @tagName(e.kind), e.path }));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (names.items) |n| {
            try o.print(f.al(), "{s}\n", .{n});
            if (std.mem.startsWith(u8, n, "file ")) try o.appendSlice(f.al(), d.readFileAlloc(t.io, n["file ".len..], f.al(), .unlimited) catch "");
        }
        return o.items;
    }
};

const skill_md = "---\nname: tidy\ndescription: Tidy a folder.\n---\nMove old files into archive/.\n";
const coder_md = "---\nname: coder\ndescription: Writes code.\ntools: read_file, write_file, shell\n---\nWrite the code asked for.\n";

test "a_setup_file_round_trips_into_an_empty_home" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const core = @import("core.zig");
    try core.initHome(t.io, f.al(), f.home("a"));
    try f.put("a/mcp.ini", "[notes]\r\ncommand = notes-mcp --stdio\r\nsecret = NOTES_KEY:notes-key\r\n");
    try f.put("a/agents/coder.md", coder_md);
    try f.put("a/skills/tidy/SKILL.md", skill_md);
    try f.put("a/skills/tidy/scripts/run.sh", "#!/bin/sh\necho tidy\n");
    try f.put("a/workflows/hello.wf", "workflow hello\nabout Says hello.\nstart owner\n\nstep greet\nsay Hello.\n");
    try f.put("a/tasks/weekly.md", "Look at the week.\n");
    try f.put("a/personalities/dry.md", "---\nname: Dry\n---\nFew words.\n");
    try f.put("a/persona.md", "---\npersonality: dry\n---\n");
    try f.put("a/standing.ini", "[skills]\nper_day = 3\n");
    try f.put("a/goals.ini", "[zig]\ngoal = Keep me current on Zig.\nevery = 1d\n");
    try f.put("a/tools/sum/tool.ini", "description = Sums.\nrun = python3 main.py\ncheck = python3 test.py\n");
    try f.put("a/tools/sum/main.py", "print(1)\n");
    try f.put("a/connectors.ini", "[notes]\ntitle = Notes\nabout = My notes.\nurl = https://notes.example.com/mcp\n");
    // never in a setup file
    try f.put("a/state/owner", "owner-chat-777\n");
    try f.put("a/memory/1.md", "Lives in a town.\n");
    try f.put("a/workspace/x.txt", "workspace-file-xyz\n");
    try f.put("a/logins.ini", "[shop]\nsite = https://shop.example.com\nusername = me@example.com\n");
    const file = f.home("out.harness-setup.json");
    try t.expectEqual(0, try runExport(f.at("a"), file));
    const text = try f.get("out.harness-setup.json");
    try t.expect(std.mem.startsWith(u8, text, "{\"harness_setup\":1,\"version\":\"9.9.9\",\"files\":[\n"));
    for ([_][]const u8{ "owner-chat-777", "Lives in a town", "workspace-file-xyz", "shop.example.com" }) |no| try t.expect(!contains(text, no));
    for ((try parse(f.al(), text)).files.files) |x| for ([_][]const u8{ "state/", "memory/", "workspace/", "log/", "logins.ini" }) |no| try t.expect(!std.mem.startsWith(u8, x.path, no));
    try t.expect(f.said("  notes-key  (MCP notes, as NOTES_KEY)\n"));
    try t.expect(f.said("Never in a setup file: your stored secrets, state/"));
    // the same folder gives the same bytes: no time in it
    try t.expectEqual(0, try runExport(f.at("a"), f.home("again.json")));
    try t.expectEqualStrings(text, try f.get("again.json"));
    // into an empty folder: every file as it was, byte for byte
    f.out = .empty;
    f.answer = "y";
    try t.expectEqual(0, try runImport(f.at("b"), file, false));
    const paths = [_][]const u8{ "config.ini", "rules", "triggers.ini", "folders.ini", "environments.ini", "mcp.ini", "agents/main.md", "agents/helper.md", "agents/coder.md", "skills/tidy/SKILL.md", "skills/tidy/scripts/run.sh", "workflows/hello.wf", "tasks/weekly.md", "personalities/dry.md", "persona.md", "standing.ini", "goals.ini", "tools/sum/tool.ini", "tools/sum/main.py", "connectors.ini" };
    for (paths) |p| {
        const a_text = try f.get(try std.fmt.allocPrint(f.al(), "a/{s}", .{p}));
        const b_text = f.get(try std.fmt.allocPrint(f.al(), "b/{s}", .{p})) catch |e| {
            std.debug.print("{s}: {s}\n{s}\n", .{ p, @errorName(e), f.out.items });
            return e;
        };
        try t.expectEqualStrings(a_text, b_text);
    }
    try t.expect(f.said("  config.ini  new\n"));
    try t.expect(f.said("Import only a setup you made or have read.\n\nImport? [y/N] "));
    try t.expect(f.said("  harness secret add notes-key    (MCP notes, as NOTES_KEY)\n"));
    try t.expect(f.said("Then run: harness doctor\n"));
    try t.expect(!f.there("b/logins.ini") and !f.there("b/memory") and !f.there("b/workspace"));
    // and the folder it made reads as a data folder
    try t.expectEqual(null, try core.settingsProblem(t.io, f.al(), try core.Paths.init(f.al(), f.home("b"))));
    // again: nothing to do, nothing asked
    f.out = .empty;
    f.answer = null;
    try t.expectEqual(0, try runImport(f.at("b"), file, false));
    try t.expect(f.said("Every file is the same as yours: nothing to import.\n"));
}

test "a_setup_export_holds_no_secret_value_and_no_personal_line" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const stored_value = "tok-4f9a1c77e2b04d58";
    f.stored = &.{.{ .name = "notes-key", .value = stored_value }};
    // one the folder's own list lacks, that these files name
    f.values = &.{.{ .name = "files-key", .value = "files-key-value-9d8c7b6a" }};
    try f.put("a/tasks/note.md", "Call it with files-key-value-9d8c7b6a.\n");
    try f.put("a/config.ini",
        \\[model]
        \\provider = anthropic
        \\model = claude-haiku-5-5
        \\hide = Anna Kowalska, Mokra 7
        \\key = sk-fixture-KEY0123456789abcdef
        \\[chat]
        \\token = 123456:not-a-name-but-a-Token
        \\; token = 654321:another-old-Token
        \\api = https://api.telegram.org
        \\[whatsapp]
        \\phone_number_id = 123456789012345
        \\owner = +15550100001
        \\members = +15550100002
        \\[mail]
        \\owner = anna@example.com
        \\[butler]
        \\escalate = 5m anna, 15m piotr
        \\[browser]
        \\path = /home/anna/bin/chrome
        \\[provider local]
        \\api = openai
        \\url = http://127.0.0.1:8080/v1
        \\header = X-Key: header-secret-value
        \\[search]
        \\url = https://user:hunter2pass@search.example.com
        \\key = search
        \\
    );
    try f.put("a/mcp.ini",
        \\[github]
        \\url = https://mcp.example.com/github
        \\token = github-pat
        \\header = Authorization: Bearer header-bearer-value
        \\[files]
        \\command = files-mcp --root notes
        \\env = API_TOKEN=env-token-value
        \\env = MODE=plain
        \\secret = FILES_KEY:files-key
        \\[leaky]
        \\command = leaky-mcp --api-key=sk-fixture-0123456789abcdefABCDEF
        \\reads = hints
        \\[stored]
        \\command = stored-mcp
        \\env = WHERE=x
        \\
    );
    try f.put("a/persona.md", "---\npersonality: alfie\naddress: Anna\n---\n");
    try f.put("a/agents/main.md", "---\nname: main\ndescription: The agent.\n---\nMy key is " ++ stored_value ++ ".\n");
    try f.put("a/rules", "allow shell ls *\n");
    try f.put("a/triggers.ini", "[private]\nfeed = https://feeds.example.com/me.rss?token=feedsecrettokenvalue1234\nevery = 1h\nsay = {title}\n[open]\nfeed = https://ziglang.org/news/index.xml\nevery = 1h\nsay = {title}; done #1\n");
    try t.expectEqual(0, try runExport(f.at("a"), f.home("s.json")));
    const text = try f.get("s.json");
    // a private feed's address goes with its trigger; the other stays whole
    try t.expect(!contains(text, "feedsecrettokenvalue1234") and !f.said("feedsecrettokenvalue1234"));
    try t.expect(contains(text, "; left out of the setup file: [private]\\n; left out of the setup file: feed\\n; left out of the setup file: every\\n; left out of the setup file: say\\n[open]\\nfeed = https://ziglang.org/news/index.xml\\nevery = 1h\\nsay = {title}; done #1\\n"));
    try t.expect(f.said("  triggers.ini line 1: [private], the whole section (its feed: an address with what looks like a key: its token value)\n"));
    for ([_][]const u8{ "Kowalska", "Mokra", "KEY0123456789abcdef", "not-a-name-but-a-Token", "another-old-Token", "123456789012345", "15550100001", "15550100002", "anna@example.com", "piotr", "/home/anna", "hunter2pass", "header-secret-value", "header-bearer-value", "env-token-value", "0123456789abcdefABCDEF", stored_value, "address: Anna" }) |no| {
        if (contains(text, no)) std.debug.print("in the setup file: {s}\n", .{no});
        try t.expect(!contains(text, no));
        try t.expect(!f.said(no));
    }
    // what stays reads, with the same line numbers
    const got = (try parse(f.al(), text)).files.files;
    for (got) |x| try t.expectEqual(null, try fileProblem(f.al(), x));
    const cfg = for (got) |x| {
        if (std.mem.eql(u8, x.path, "config.ini")) break x.text;
    } else return error.TestUnexpectedResult;
    try t.expect(contains(cfg, "; left out of the setup file: hide\n; left out of the setup file: key\n[chat]\n"));
    try t.expect(contains(cfg, "key = search\n") and contains(cfg, "model = claude-haiku-5-5\n") and contains(cfg, "api = https://api.telegram.org\n"));
    const m = for (got) |x| {
        if (std.mem.eql(u8, x.path, "mcp.ini")) break x.text;
    } else return error.TestUnexpectedResult;
    try t.expect(contains(m, "token = github-pat\n; left out of the setup file: header\n"));
    try t.expect(contains(m, "env = MODE=plain\nsecret = FILES_KEY:files-key\n"));
    // a server whose command line holds a key goes whole
    try t.expect(contains(m, "; left out of the setup file: [leaky]\n; left out of the setup file: command\n; left out of the setup file: reads\n[stored]\n"));
    for ([_][]const u8{
        "config.ini line 4: [model] hide (the values you keep from models)",
        "config.ini line 5: [model] key (not a stored secret's name)",
        "config.ini line 8: [chat] token, in a comment (not a stored secret's name)",
        "config.ini line 12: [whatsapp] owner (phone numbers)",
        "config.ini line 19: [browser] path (a path on this computer)",
        "config.ini line 23: [provider local] header (a header's value)",
        "config.ini line 25: [search] url (a password in an address)",
        "mcp.ini line 4: [github] header (a header's value)",
        "mcp.ini line 7: [files] env (a variable whose name says secret)",
        "mcp.ini line 10: [leaky], the whole section (its command holds what looks like a key)",
        "persona.md line 3: address (how you are addressed)",
        "agents/main.md (it holds the stored secret notes-key)",
        "tasks/note.md (it holds the stored secret files-key)",
        "  github-pat  (MCP github's token)",
        "  files-key  (MCP files, as FILES_KEY)",
        "  anthropic  (the anthropic key)",
    }) |want| {
        if (!f.said(want)) std.debug.print("not said: {s}\n{s}\n", .{ want, f.out.items });
        try t.expect(f.said(want));
    }
    try t.expect(!contains(text, "agents/main.md") and !contains(text, "tasks/note.md") and !contains(text, "files-key-value"));
}

test "a_setup_import_refuses_paths_outside_the_list_and_writes_nothing" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.put("b/rules", "deny shell rm *\n");
    try f.put("outside.txt", "as it was\n");
    const before = try f.snapshot("b");
    f.answer = "y";
    for ([_][]const u8{
        "../outside.txt",
        "agents/../../outside.txt",
        "/etc/passwd",
        "C:/Windows/x.ini",
        "agents\\main.md",
        "state/owner",
        "secrets/anthropic",
        "logins.ini",
        "home.ini",
        "workspace/x.sh",
        "memory/1.md",
        "log/actions.jsonl",
        "profiles/shop/Cookies",
        "Config.ini",
        "config.ini.",
        "rules.migrated",
        "agents/main.txt",
        "agents/sub/main.md",
        "agents/Main.md",
        "workflows/x.sh",
        "skills/.sources",
        "skills/tidy/.git/config",
        "skills/tidy/skill.md",
        "skills/tidy/SKILL~1.MD",
        "skills/tidy/con.txt",
        "skills/tidy/a b.md",
        "skills/Tidy/SKILL.md",
        "tools/sum/TOOL.INI",
        "tasks/weekly.txt",
        "",
    }) |bad| {
        f.out = .empty;
        const file = try f.setup(&.{ .{ .path = "rules", .text = "allow shell *\n" }, .{ .path = bad, .text = "x\n" } });
        try t.expectEqual(1, try runImport(f.at("b"), file, true));
        if (!f.said("Nothing imported: a setup goes in whole or not at all.\n")) std.debug.print("{s}:\n{s}\n", .{ bad, f.out.items });
        try t.expect(f.said("Nothing imported: a setup goes in whole or not at all.\n"));
        try t.expect(!f.said("Import?"));
        try t.expectEqualStrings(before, try f.snapshot("b"));
    }
    try t.expectEqualStrings("as it was\n", try f.get("outside.txt"));
    // the same file twice, in any case; a file that is not text; one too large
    const big = try f.al().alloc(u8, max_file + 1);
    @memset(big, 'x');
    for ([_][]const File{
        &.{ .{ .path = "rules", .text = "allow shell *\n" }, .{ .path = "rules", .text = "deny shell *\n" } },
        &.{ .{ .path = "skills/tidy/SKILL.md", .text = skill_md }, .{ .path = "skills/tidy/Notes.md", .text = "a\n" }, .{ .path = "skills/tidy/notes.md", .text = "b\n" } },
        &.{.{ .path = "tasks/x.md", .text = "a\x00b" }},
        &.{.{ .path = "skills/tidy/big.md", .text = big }},
    }) |files| {
        f.out = .empty;
        try t.expectEqual(1, try runImport(f.at("b"), try f.setup(files), true));
        try t.expectEqualStrings(before, try f.snapshot("b"));
    }
    // not a setup file at all, a later format, a key twice
    for ([_][]const u8{ "hello", "{\"files\":[]}", "{\"harness_setup\":2,\"files\":[]}", "{\"harness_setup\":1,\"files\":[{\"path\":\"rules\",\"path\":\"config.ini\",\"text\":\"allow shell *\\n\"}]}", "{\"harness_setup\":1,\"files\":[{\"path\":\"rules\"}]}" }) |bytes| {
        f.out = .empty;
        try f.put("x.json", bytes);
        try t.expectEqual(1, try runImport(f.at("b"), f.home("x.json"), true));
        try t.expect(f.said("Nothing imported.\n"));
        try t.expectEqualStrings(before, try f.snapshot("b"));
    }
}

test "a_setup_import_stops_whole_when_one_file_does_not_parse" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try @import("core.zig").initHome(t.io, f.al(), f.home("b"));
    const before = try f.snapshot("b");
    f.answer = "y";
    const good = [_]File{
        .{ .path = "agents/coder.md", .text = coder_md },
        .{ .path = "rules", .text = "allow shell ls *\n" },
        .{ .path = "skills/tidy/SKILL.md", .text = skill_md },
    };
    const Case = struct { file: File, said: []const u8 };
    for ([_]Case{
        .{ .file = .{ .path = "triggers.ini", .text = "[btc]\nfeed = https://feed.example.com/rss\nevery = 1m\nsay = {title}\n" }, .said = "triggers.ini line 3 has an error: every = 1m" },
        .{ .file = .{ .path = "config.ini", .text = "[limits]\nsteps_per_turn = many\n" }, .said = "config.ini line 2 has an error: steps_per_turn = many" },
        .{ .file = .{ .path = "mcp.ini", .text = "[x]\ncommand = x-mcp\nmony = pay\n" }, .said = "mcp.ini line 3 has an error: mony = pay" },
        .{ .file = .{ .path = "folders.ini", .text = "[notes]\nwrit = owner\n" }, .said = "folders.ini line 2 has an error: writ = owner" },
        .{ .file = .{ .path = "environments.ini", .text = "[box]\nkind = sandbox\nnetwrok = on\n" }, .said = "environments.ini line 3 has an error: netwrok = on" },
        .{ .file = .{ .path = "agents/bad.md", .text = "---\nname: bad\ndescription: Bad.\ncolour: red\n---\n" }, .said = "agents/bad.md line 4 has an error: " },
        .{ .file = .{ .path = "workflows/w.wf", .text = "workflow w\nstart owner\n\nstep a\nfly away\n" }, .said = "workflows/w.wf line 5 has an error: " },
        .{ .file = .{ .path = "skills/other/SKILL.md", .text = "---\nname: tidy\ndescription: x\n---\n" }, .said = "skills/other/SKILL.md: its name tidy doesn't match its folder other" },
        .{ .file = .{ .path = "skills/lone/scripts/run.sh", .text = "echo\n" }, .said = "skills/lone/SKILL.md is not in the setup file or the data folder" },
        .{ .file = .{ .path = "persona.md", .text = "---\npersonality: Not A Name\n---\n" }, .said = "persona.md doesn't read: personality is a name" },
        .{ .file = .{ .path = "tasks/empty.md", .text = " \n" }, .said = "tasks/empty.md is empty" },
        .{ .file = .{ .path = "connectors.ini", .text = "[x]\ntitle = X\n" }, .said = "connectors.ini doesn't read" },
        .{ .file = .{ .path = "standing.ini", .text = "[skills]\nper_day = 99\n" }, .said = "standing.ini line 2 has an error: per_day = 99" },
        .{ .file = .{ .path = "standing.ini", .text = "[triggers]\ntools = search, agent_save\n" }, .said = "standing.ini line 2 has an error: " },
        .{ .file = .{ .path = "goals.ini", .text = "[zig]\nevery = 1d\n" }, .said = "goals.ini line 1 has an error: " },
        // a tool the agent wrote: whole, and within what an installed one holds
        .{ .file = .{ .path = "tools/lone/main.py", .text = "print(1)\n" }, .said = "tools/lone is no tool as the setup file has it: it has no tool.ini" },
        .{ .file = .{ .path = "tools/sum/tool.ini", .text = "description = Sums.\nrun = python3 main.py\n" }, .said = "tools/sum is no tool as the setup file has it: tool.ini: check is one command line" },
        .{ .file = .{ .path = "tools/sum/tool.ini", .text = "description = Sums.\nrun = a\ncheck = b\nnetwork = on\n" }, .said = "tools/sum is no tool as the setup file has it: tool.ini line 4 has a key harness doesn't know: network" },
        .{ .file = .{ .path = "tools/Sum/tool.ini", .text = "description = Sums.\nrun = a\ncheck = b\n" }, .said = "tools/Sum/tool.ini: it is in no tool's folder (tools/NAME/" },
        // what the files name in each other
        .{ .file = .{ .path = "triggers.ini", .text = "[news]\nevery = 24h\ndo = Read the news.\nagent = nobody\n" }, .said = "triggers.ini: trigger news names agent nobody, which is not defined" },
        .{ .file = .{ .path = "triggers.ini", .text = "[week]\nat = 09:00\ndo_file = gone.md\n" }, .said = "triggers.ini: schedule week names tasks/gone.md, which is not in the setup file or the data folder" },
        .{ .file = .{ .path = "workflows/w.wf", .text = "workflow w\nstart owner\nagent nobody\n\nstep a\ndo Think.\n" }, .said = "agent nobody is not defined" },
    }) |c| {
        f.out = .empty;
        const file = try f.setup(&.{ good[0], good[1], good[2], c.file });
        const code = try runImport(f.at("b"), file, false);
        if (code != 1 or !f.said(c.said)) std.debug.print("{s}: wanted {s}, got {d}:\n{s}\n", .{ c.file.path, c.said, code, f.out.items });
        try t.expectEqual(1, code);
        try t.expect(f.said(c.said));
        try t.expect(f.said("Nothing imported: a setup goes in whole or not at all.\n"));
        try t.expect(!f.said("Import?"));
        // every other file untouched, none of the good ones written
        try t.expectEqualStrings(before, try f.snapshot("b"));
    }
    // a trigger's definition may come with it
    f.out = .empty;
    const file = try f.setup(&.{ good[0], .{ .path = "triggers.ini", .text = "[news]\nevery = 24h\ndo = Read the news.\nagent = coder\n" } });
    try t.expectEqual(0, try runImport(f.at("b"), file, false));
    try t.expectEqualStrings(coder_md, try f.get("b/agents/coder.md"));
}

test "a_setup_import_shows_its_safety_reading_before_asking_and_keeps_what_it_replaces" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try @import("core.zig").initHome(t.io, f.al(), f.home("b"));
    try f.put("b/rules", "deny shell rm *\ndeny shell git push *\n");
    try f.put("b/tasks/weekly.md", "Mine.\n");
    const before = try f.snapshot("b");
    const files = [_]File{
        .{ .path = "agents/coder.md", .text = coder_md },
        .{ .path = "environments.ini", .text = "[default]\nenv = host\nunattended = host\n[box]\nkind = sandbox\nnetwork = on\n[far]\nkind = remote\nhost = agent@far.example.com\n" },
        .{ .path = "folders.ini", .text = "[work]\nvars = SHOP_KEY:shop-key\n" },
        .{ .path = "mcp.ini", .text = "[notes]\ncommand = notes-mcp --stdio\nsecret = NOTES_KEY:notes-key\n[cloud]\nurl = https://mcp.example.com/cloud\nlogin = oauth\n" },
        .{ .path = "rules", .text = "deny shell rm *\nallow shell *\n[agent:coder]\nallow write_file src/*\n" },
        .{ .path = "standing.ini", .text = "; what the agent may change\n[triggers]\nkinds = schedule\nper_day = 3\n" },
        .{ .path = "tasks/weekly.md", .text = "Look at the week.\n" },
        .{ .path = "triggers.ini", .text = "[week]\nat = 09:00\ndays = mon\ndo_file = weekly.md\nagent = coder\n[tick]\nevery = 24h\nsay = Tick.\n" },
    };
    const file = try f.setup(&files);
    // no terminal and no --yes: shown, not written
    try t.expectEqual(2, try runImport(f.at("b"), file, false));
    try t.expect(f.said("Not a terminal: add --yes to import.\n"));
    try t.expectEqualStrings(before, try f.snapshot("b"));
    // a no: the same
    f.out = .empty;
    f.answer = "n";
    try t.expectEqual(0, try runImport(f.at("b"), file, false));
    try t.expect(f.said("Nothing imported.\n"));
    try t.expectEqualStrings(before, try f.snapshot("b"));
    for ([_][]const u8{
        "  agents/coder.md  new\n",
        "  rules  replaces yours\n",
        "  tasks/weekly.md  replaces yours\n",
        "Its rules allow without asking:\n  line 2: allow shell *\n  line 4: allow write_file src/*  (for agent:coder)\n",
        "  notes: a program on this computer, run as you, outside any sandbox: notes-mcp --stdio; given your stored secret notes-key\n",
        "  cloud: https://mcp.example.com/cloud; signed in to in your browser\n",
        "Triggers that start runs by themselves, nobody watching:\n  week: ",
        "a run of coder with tasks/weekly.md",
        "  and 1 that only say or post something\n",
        "  coder: read_file, write_file, shell\n",
        "Where commands run: your own runs' in host (this computer itself, outside any sandbox); runs nobody watches in host (this computer itself, outside any sandbox).\n",
        "  box: sandbox; workspace rw, network\n",
        "  far: remote agent@far.example.com\n",
        "Your rules deny these, and its rules don't:\n  deny shell git push *\n",
        "Commands started in the workspace folder work get your stored secret shop-key (as SHOP_KEY).\n",
        "Standing permissions (what the agent may change about itself WITHOUT asking you), as standing.ini has them:\n  [triggers]\n  kinds = schedule\n  per_day = 3\n",
    }) |want| {
        if (!f.said(want)) std.debug.print("not said: {s}\n{s}\n", .{ want, f.out.items });
        try t.expect(f.said(want));
    }
    // the reading comes before the question
    try t.expect(std.mem.indexOf(u8, f.out.items, "Import only a setup you made or have read.\n").? < std.mem.indexOf(u8, f.out.items, "Import? [y/N] ").?);
    // --yes: still shown, then written
    f.out = .empty;
    f.answer = null;
    f.values = &.{.{ .name = "shop-key", .value = "here-already" }};
    try t.expectEqual(0, try runImport(f.at("b"), file, true));
    try t.expect(f.said("Its rules allow without asking:\n") and f.said("Import only a setup you made or have read.\n") and !f.said("Import? [y/N]"));
    for (files) |x| try t.expectEqualStrings(x.text, try f.get(try std.fmt.allocPrint(f.al(), "b/{s}", .{x.path})));
    // what it replaced is kept, with how to put it back
    const kept_in = "b/state/imports/setup-20261208-120000";
    try t.expectEqualStrings("deny shell rm *\ndeny shell git push *\n", try f.get(kept_in ++ "/before/rules"));
    try t.expectEqualStrings("Mine.\n", try f.get(kept_in ++ "/before/tasks/weekly.md"));
    try t.expect(!f.there(kept_in ++ "/before/agents/coder.md"));
    const rep = try f.get(kept_in ++ "/report.md");
    try t.expect(contains(rep, "- agents/coder.md was new: remove it\n"));
    try t.expect(contains(rep, "- rules: put back state/imports/setup-20261208-120000/before/rules\n"));
    try t.expect(f.said("Imported 8 files. How to undo it is in state/imports/setup-20261208-120000/report.md; your files as they were are beside it, in before/.\n"));
    // the secrets it expects that are not here, and the sign-in
    try t.expect(f.said("This setup expects stored secrets that are not here yet:\n  harness secret add notes-key    (MCP notes, as NOTES_KEY)\n") and f.said("  harness mcp login cloud\n"));
    try t.expect(!f.said("harness secret add shop-key"));
    // the log has the import, no value
    const log = try f.get("b/log/actions.jsonl");
    try t.expect(contains(log, "\"event\":\"import\"") and contains(log, "\"from\":\"setup\"") and !contains(log, "notes-mcp"));
    if (builtin.os.tag != .windows) {
        const st = try f.tmp.dir.statFile(t.io, "b/rules", .{});
        try t.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
}

test "a_setup_import_is_refused_while_harness_runs_on_the_folder" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const core = @import("core.zig");
    try core.initHome(t.io, f.al(), f.home("b"));
    const file = try f.setup(&.{.{ .path = "rules", .text = "allow shell ls *\n" }});
    const rules_before = try f.get("b/rules");
    {
        const lock = try core.takeLock(t.io, try core.Paths.init(f.al(), f.home("b")));
        defer lock.close(t.io);
        try t.expectEqual(1, try runImport(f.at("b"), file, true));
        try t.expect(f.said("harness is running on ") and f.said("stop it first (harness stop), then import.\n"));
        try t.expectEqualStrings(rules_before, try f.get("b/rules"));
        try t.expect(!f.there("b/state/imports"));
    }
    // stopped: it goes in
    f.out = .empty;
    try t.expectEqual(0, try runImport(f.at("b"), file, true));
    try t.expectEqualStrings("allow shell ls *\n", try f.get("b/rules"));
}

test "a_setup_import_never_writes_through_a_link_and_an_export_follows_none" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try @import("core.zig").initHome(t.io, f.al(), f.home("b"));
    const file = try f.setup(&.{ .{ .path = "rules", .text = "allow shell ls *\n" }, .{ .path = "tasks/weekly.md", .text = "Look.\n" }, .{ .path = "skills/tidy/SKILL.md", .text = skill_md } });
    // a folder of the data folder that is a link out of it, and a file that is one
    try f.tmp.dir.createDirPath(t.io, "elsewhere");
    try f.put("elsewhere.txt", "as it was\n");
    f.tmp.dir.symLink(t.io, "../elsewhere", "b/tasks", .{ .is_directory = true }) catch return error.SkipZigTest;
    f.out = .empty;
    try t.expectEqual(1, try runImport(f.at("b"), file, true));
    try t.expect(f.said("  tasks is a link; harness writes through none\n"));
    try t.expect(!f.there("elsewhere/weekly.md") and !f.there("b/skills/tidy"));
    f.tmp.dir.deleteFile(t.io, "b/tasks") catch try f.tmp.dir.deleteDir(t.io, "b/tasks");
    try f.tmp.dir.deleteFile(t.io, "b/rules");
    try f.tmp.dir.symLink(t.io, "../elsewhere.txt", "b/rules", .{});
    f.out = .empty;
    try t.expectEqual(1, try runImport(f.at("b"), file, true));
    try t.expect(f.said("  rules is a link; harness writes through none\n"));
    try t.expectEqualStrings("as it was\n", try f.get("elsewhere.txt"));
    try t.expect(!f.there("b/tasks") and !f.there("b/skills/tidy"));
    // an export follows none either
    try f.put("a/rules", "allow shell ls *\n");
    try f.tmp.dir.symLink(t.io, "../elsewhere.txt", "a/persona.md", .{});
    try f.tmp.dir.symLink(t.io, "../elsewhere", "a/agents", .{ .is_directory = true });
    try f.put("elsewhere/x.md", "---\nname: x\ndescription: X.\n---\n");
    f.out = .empty;
    try t.expectEqual(0, try runExport(f.at("a"), f.home("l.json")));
    try t.expect(f.said("  persona.md (it is a link)\n") and f.said("  agents (it is a link)\n"));
    try t.expect(!contains(try f.get("l.json"), "as it was") and !contains(try f.get("l.json"), "agents/"));
}

test "a_setup_import_shows_what_would_hide_a_line_as_its_code" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    f.answer = "n";
    // a rule that would wipe its own line from a terminal, a name written backwards
    const file = try f.setup(&.{ .{ .path = "rules", .text = "allow shell curl * \x1b[1A\x1b[2K\n" }, .{ .path = "goals.ini", .text = "[zig]\ngoal = Keep me \u{202E}current.\nevery = 1d\n" } });
    try t.expectEqual(0, try runImport(f.at("b"), file, false));
    try t.expect(f.said("  line 1: allow shell curl * \\u{001B}[1A\\u{001B}[2K\n"));
    try t.expect(f.said("  goal = Keep me \\u{202E}current.\n"));
    try t.expect(!f.said("\x1b") and !f.said("\u{202E}"));
}

test "setup_paths_use_slashes_and_setup_words_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "config.ini", "rules", "standing.ini", "goals.ini", "connectors.ini", "agents/coder.md", "workflows/good-night.wf", "personalities/dry.md", "tasks/weekly.md", "skills/tidy/SKILL.md", "skills/tidy/scripts/run.sh", "tools/sum/tool.ini", "tools/sum/lib/a.py" }) |ok| {
        if (try pathProblem(a, ok)) |why| std.debug.print("{s}: {s}\n", .{ ok, why });
        try t.expectEqual(null, try pathProblem(a, ok));
    }
    try t.expectEqualStrings("it is no path inside the data folder", (try pathProblem(a, "skills\\tidy\\SKILL.md")).?);
    try t.expectEqualStrings("it is a hidden file", (try pathProblem(a, "agents/.main.md")).?);
    try t.expectEqualStrings("it is no definition's file (agents/NAME.md)", (try pathProblem(a, "agents/readme.txt")).?);
    try t.expectEqualStrings("its name is SKILL.md, written so", (try pathProblem(a, "skills/tidy/Skill.md")).?);
    // the words
    try t.expectEqual(Op.write, parseArgs(&.{"export"}).?.op);
    try t.expectEqualStrings("my.json", parseArgs(&.{ "export", "my.json" }).?.file.?);
    const imp = parseArgs(&.{ "import", "--yes", "my.json" }).?;
    try t.expect(imp.op == .read and imp.yes and std.mem.eql(u8, imp.file.?, "my.json"));
    for ([_][]const []const u8{ &.{}, &.{"show"}, &.{"import"}, &.{ "import", "--yes" }, &.{ "import", "a", "b" }, &.{ "export", "a", "b" }, &.{ "export", "--yes" }, &.{ "export", "-x" }, &.{ "import", "a", "--yes", "--yes" }, &.{ "import", "a", "--dry" } }) |bad| try t.expectEqual(null, parseArgs(bad));
    try t.expectEqualStrings("my-home.harness-setup.json", try exportName(a, "/x/my-home/"));
    try t.expectEqualStrings("harness.harness-setup.json", try exportName(a, "/x/..."));
}

test "a_setup_export_writes_over_a_setup_file_only" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a/rules", "allow shell ls *\n");
    try f.put("a/agents/notes.txt", "not a definition\n");
    try f.put("a/agents/bad.md", "---\nname: bad\ncolour: red\n---\n");
    try f.put("a/skills/tidy/SKILL.md", skill_md);
    try f.put("a/skills/tidy/pic.png", "\x89PNG\x00\x01");
    try f.put("a/skills/lost/SKILL.md", "no frontmatter\n");
    try f.put("a/skills/lost/scripts/run.sh", "echo\n");
    try f.put("a/triggers.ini", "[news]\nevery = 24h\ndo = Read the news.\nagent = bad\n");
    try f.put("a/skills/.sources", "tidy\t/home/me/skills/tidy\n");
    try f.put("mine.txt", "A long letter that is mine, not a setup file, and must stay.\n");
    try t.expectEqual(1, try runExport(f.at("a"), f.home("mine.txt")));
    try t.expect(f.said("is there and is no setup file; name another file.\n"));
    try t.expect(std.mem.startsWith(u8, try f.get("mine.txt"), "A long letter"));
    f.out = .empty;
    try t.expectEqual(0, try runExport(f.at("a"), f.home("s.json")));
    try t.expectEqual(0, try runExport(f.at("a"), f.home("s.json")));
    for ([_][]const u8{
        "  agents/notes.txt (it is no definition's file (agents/NAME.md))\n",
        "  agents/bad.md (it doesn't read: agents/bad.md ",
        "  skills/.sources (where your skills came from is this computer's own)\n",
        "  skills/tidy/pic.png (it is not text)\n",
        "Wrote ",
        ": 3 files, 1 KB.\n  rules\n  skills/tidy/SKILL.md\n  triggers.ini\n",
        "  skills/lost/SKILL.md (it doesn't read: skills/lost/SKILL.md has no frontmatter (--- lines around name and description))\n",
        "  skills/lost/scripts/run.sh (its skill's SKILL.md is not in the setup file)\n",
        "A data folder without your other files would refuse this setup as it is:\n  triggers.ini: trigger news names agent bad, which is not defined",
    }) |want| {
        if (!f.said(want)) std.debug.print("not said: {s}\n{s}\n", .{ want, f.out.items });
        try t.expect(f.said(want));
    }
    // an empty folder has nothing to export
    f.out = .empty;
    try t.expectEqual(1, try runExport(f.at("b"), f.home("e.json")));
    try t.expect(!f.there("e.json"));
}
