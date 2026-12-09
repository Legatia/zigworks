//! A Hermes setup (github.com/NousResearch/hermes-agent, as of v0.23.4),
//! read for `harness import hermes`: where its home is, its keys' names
//! (and values, held only to mask them), `SOUL.md`, the memory files,
//! the skills with what Hermes knows of each (bundled, from its hub,
//! disabled), how many cron jobs there are, and the parts of
//! `config.yaml` the import names.
//! Nothing here writes; Hermes's files are only read.
const std = @import("std");
const builtin = @import("builtin");
const yaml = @import("yaml.zig");
const scrub = @import("scrub.zig");
const Io = std.Io;
const Map = std.process.Environ.Map;
const skills_mod = @import("skills.zig");

// ---- where the home is ----

/// The Hermes home read: its root (`HERMES_HOME` or the default), the
/// profile's own folder in it, and the profile's name.
pub const Home = struct { root: []const u8, dir: []const u8, profile: []const u8 };

/// Hermes's default root: `~/.hermes`, or `%LOCALAPPDATA%\hermes` on
/// Windows (`%USERPROFILE%\AppData\Local\hermes` without LOCALAPPDATA).
pub fn defaultRoot(a: std.mem.Allocator, env: *const Map, os: std.Target.Os.Tag) ?[]const u8 {
    if (os == .windows) {
        if (env.get("LOCALAPPDATA")) |l| if (std.mem.trim(u8, l, " ").len > 0) return std.fs.path.join(a, &.{ std.mem.trim(u8, l, " "), "hermes" }) catch null;
        const up = env.get("USERPROFILE") orelse return null;
        return std.fs.path.join(a, &.{ up, "AppData", "Local", "hermes" }) catch null;
    }
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fs.path.join(a, &.{ home, ".hermes" }) catch null;
}

/// A path as Hermes expands HERMES_HOME: a leading `~` (the home folder),
/// `$NAME`, `${NAME}` and, on Windows, `%NAME%`; an unknown name is left.
pub fn expand(a: std.mem.Allocator, env: *const Map, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    if (text.len > 0 and text[0] == '~' and (text.len == 1 or text[1] == '/' or text[1] == '\\')) {
        const home = env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse env.get("HOME") orelse "";
        try out.appendSlice(a, home);
        i = 1;
    }
    while (i < text.len) {
        const c = text[i];
        if (c == '$' or (c == '%' and builtin.os.tag == .windows)) {
            var name_start = i + 1;
            var name_end = name_start;
            var close: usize = 0;
            if (c == '$' and name_start < text.len and text[name_start] == '{') {
                name_start += 1;
                name_end = std.mem.indexOfScalarPos(u8, text, name_start, '}') orelse text.len;
                close = 1;
            } else if (c == '%') {
                name_end = std.mem.indexOfScalarPos(u8, text, name_start, '%') orelse text.len;
                close = 1;
            } else {
                while (name_end < text.len and (std.ascii.isAlphanumeric(text[name_end]) or text[name_end] == '_')) name_end += 1;
            }
            if (name_end > name_start and name_end <= text.len) if (env.get(text[name_start..name_end])) |v| {
                try out.appendSlice(a, v);
                i = @min(text.len, name_end + close);
                continue;
            };
        }
        try out.append(a, c);
        i += 1;
    }
    return out.items;
}

fn isDir(io: Io, p: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return st.kind == .directory;
}

/// A profile's name as Hermes makes them: letters, digits, `-`, `_`, `.`
/// (not first), at most 64.
fn validProfile(p: []const u8) bool {
    if (p.len == 0 or p.len > 64 or p[0] == '.' or p[0] == '-') return false;
    for (p) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

/// Finds the Hermes home: `from`, else HERMES_HOME, else the default; the
/// profile `profile` names ("default" is the root), else the one in
/// `active_profile`, as plain `hermes` does. A HERMES_HOME that is a
/// profile's folder (`…/profiles/NAME`) is that profile.
pub fn locate(io: Io, a: std.mem.Allocator, env: *const Map, from: ?[]const u8, profile: ?[]const u8) !Home {
    const root = from orelse blk: {
        if (env.get("HERMES_HOME")) |h| {
            const x = std.mem.trim(u8, h, " ");
            if (x.len > 0) break :blk try expand(a, env, x);
        }
        break :blk defaultRoot(a, env, builtin.os.tag) orelse return error.NoHermes;
    };
    if (!isDir(io, root)) return error.NoHermes;
    if (profile) |p| {
        if (std.mem.eql(u8, p, "default")) return .{ .root = root, .dir = root, .profile = "default" };
        if (!validProfile(p)) return error.NoProfile;
        const d = try std.fs.path.join(a, &.{ root, "profiles", p });
        if (!isDir(io, d)) return error.NoProfile;
        return .{ .root = root, .dir = d, .profile = p };
    }
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (std.fs.path.dirname(trimmed)) |parent| if (std.mem.eql(u8, std.fs.path.basename(parent), "profiles"))
        return .{ .root = std.fs.path.dirname(parent) orelse root, .dir = root, .profile = std.fs.path.basename(trimmed) };
    const ap = try std.fs.path.join(a, &.{ root, "active_profile" });
    const raw = Io.Dir.cwd().readFileAlloc(io, ap, a, .limited(4096)) catch "";
    const active = std.mem.trim(u8, raw, " \t\r\n");
    if (active.len == 0 or std.mem.eql(u8, active, "default")) return .{ .root = root, .dir = root, .profile = "default" };
    if (!validProfile(active)) return error.NoProfile;
    const d = try std.fs.path.join(a, &.{ root, "profiles", active });
    if (!isDir(io, d)) return error.NoProfile;
    return .{ .root = root, .dir = d, .profile = active };
}

// ---- what is in it ----

pub const EnvLine = struct { name: []const u8, value: []const u8, line: usize };
pub const KV = struct { name: []const u8, value: []const u8 };
pub const MemEntry = struct { file: enum { memory, user }, text: []const u8 };

pub const FileInfo = struct {
    /// Path in the skill's folder, with `/`.
    rel: []const u8,
    size: u64,
    exec: bool = false,
    /// A link: never followed or copied.
    link: bool = false,
};

pub const Bundled = struct {
    /// Its files differ from what Hermes put there.
    edited: bool,
    /// The manifest has its hash (an old manifest has names alone).
    known: bool,
};
pub const Hub = struct { source: []const u8, identifier: []const u8 };

pub const SkillDir = struct {
    /// Its folder under skills/, with `/` (`research/arxiv`).
    rel: []const u8,
    /// The folder it sits in (`research`), or "".
    category: []const u8,
    /// Its folder's full path.
    folder: []const u8,
    /// Hermes's name for it: its frontmatter's `name`, else its folder's.
    name: []const u8,
    /// SKILL.md's text, when it is within harness's 64 KB.
    skill_md: []const u8,
    skill_md_bytes: u64,
    files: []const FileInfo,
    bytes: u64,
    bundled: ?Bundled = null,
    hub: ?Hub = null,
    disabled: bool = false,
};

/// The model and providers: named in the checklist, their keys masked.
pub const Model = struct { provider: []const u8 = "", name: []const u8 = "", api_key: []const u8 = "" };
pub const Provider = struct { name: []const u8, api_key: []const u8 = "" };
pub const Mcp = struct {
    name: []const u8,
    line: usize = 0,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const KV = &.{},
    url: []const u8 = "",
    headers: []const KV = &.{},
    auth: []const u8 = "",
    transport: []const u8 = "",
    include: ?[]const []const u8 = null,
    exclude: []const []const u8 = &.{},
    enabled: bool = true,
    /// Why it can't come over as it is read (args or env that are not plain values).
    problem: ?[]const u8 = null,
};
/// A top-level key of config.yaml that didn't read, and the line.
pub const Problem = struct { key: []const u8, line: usize };

pub const Config = struct {
    model: Model = .{},
    providers: []const Provider = &.{},
    mcp: []const Mcp = &.{},
    deny: []const []const u8 = &.{},
    allowlist: []const []const u8 = &.{},
    disabled: []const []const u8 = &.{},
    external_dirs: []const []const u8 = &.{},
    skill_config: []const KV = &.{},
    memory_provider: []const u8 = "",
    problems: []const Problem = &.{},
};

/// A part of Hermes that stays where it is, and where it is (a path in
/// the home, or the file that names it).
pub const Other = struct { what: []const u8, rel: []const u8 };

/// A link under skills/ to a folder elsewhere: its path there and where it points.
pub const Linked = struct { rel: []const u8, target: []const u8 };

pub const Setup = struct {
    home: Home,
    env: []const EnvLine = &.{},
    has_config: bool = false,
    config: Config = .{},
    soul: ?[]const u8 = null,
    memory: []const MemEntry = &.{},
    skills: []const SkillDir = &.{},
    /// How many jobs `cron/jobs.json` holds.
    jobs: usize = 0,
    /// Why `cron/jobs.json` didn't read, when it didn't.
    jobs_problem: ?[]const u8 = null,
    others: []const Other = &.{},
    /// Skill folders under skills/ that are links: named, never followed.
    linked_skills: []const Linked = &.{},
    /// Every key value found (`.env`, literal keys in config.yaml), to mask
    /// them wherever they turn up; never written or printed.
    secrets: []const scrub.Secret = &.{},
};

fn readOpt(io: Io, a: std.mem.Allocator, dir: []const u8, rel: []const []const u8, max: usize) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, dir);
    try parts.appendSlice(a, rel);
    const p = try std.fs.path.join(a, parts.items);
    return Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max)) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => null,
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Reads the profile's folder: what `harness import hermes` may bring over.
pub fn read(io: Io, a: std.mem.Allocator, home: Home) !Setup {
    var s: Setup = .{ .home = home };
    var secrets: std.ArrayList(scrub.Secret) = .empty;
    if (try readOpt(io, a, home.dir, &.{".env"}, 1 << 20)) |text| {
        s.env = try parseEnv(a, text);
        for (s.env) |e| if (maskable(e.name, e.value)) try secrets.append(a, .{ .name = e.name, .value = e.value });
    }
    if (try readOpt(io, a, home.dir, &.{"config.yaml"}, 4 << 20)) |text| {
        s.has_config = true;
        s.config = try readConfig(a, text);
        try configSecrets(a, s.config, &secrets);
    }
    if (try readOpt(io, a, home.dir, &.{"SOUL.md"}, 1 << 20)) |text| s.soul = text;
    var mem: std.ArrayList(MemEntry) = .empty;
    inline for (.{ .{ "MEMORY.md", .memory }, .{ "USER.md", .user } }) |m| {
        if (try readOpt(io, a, home.dir, &.{ "memories", m[0] }, 1 << 20)) |text| {
            for (try splitEntries(a, text)) |e| try mem.append(a, .{ .file = m[1], .text = e });
        }
    }
    s.memory = mem.items;
    s.skills = try readSkills(io, a, home.dir, s.config.disabled, &s.linked_skills);
    if (try readOpt(io, a, home.dir, &.{ "cron", "jobs.json" }, 16 << 20)) |text| {
        s.jobs = countJobs(a, text) catch blk: {
            s.jobs_problem = "cron/jobs.json doesn't read as Hermes writes it";
            break :blk 0;
        };
    }
    s.others = try readOthers(io, a, home.dir, s.config);
    s.secrets = secrets.items;
    return s;
}

/// The parts that stay in Hermes, when they hold something.
fn readOthers(io: Io, a: std.mem.Allocator, dir: []const u8, cfg: Config) ![]const Other {
    var out: std.ArrayList(Other) = .empty;
    const items = [_][2][]const u8{
        .{ "conversations", "state.db" },
        .{ "conversation files", "sessions" },
        .{ "plugins", "plugins" },
        .{ "pairing data", "pairing" },
        .{ "pairing data", "platforms" ++ std.fs.path.sep_str ++ "pairing" },
        .{ "kanban", "kanban.db" },
        .{ "kanban", "kanban" },
        .{ "plans", "plans" },
        .{ "skins", "skins" },
        .{ "workspace", "workspace" },
    };
    for (items) |it| {
        const p = try std.fs.path.join(a, &.{ dir, it[1] });
        const st = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        if (st.kind == .directory and !hasEntries(io, p)) continue;
        try out.append(a, .{ .what = it[0], .rel = it[1] });
    }
    if (cfg.memory_provider.len > 0) try out.append(a, .{ .what = try std.fmt.allocPrint(a, "external memory, {s}", .{cfg.memory_provider}), .rel = "config.yaml" });
    return out.items;
}

fn hasEntries(io: Io, p: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    return (it.next(io) catch null) != null;
}

// ---- .env ----

/// `.env`'s `NAME=VALUE` lines (`export` before, quotes, ` #` comments,
/// `\r\n`); other lines are left out.
pub fn parseEnv(a: std.mem.Allocator, text: []const u8) ![]const EnvLine {
    var out: std.ArrayList(EnvLine) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line["export ".len..], " \t");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..eq], " \t");
        if (!envName(name)) continue;
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
            const close = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse value.len;
            value = value[1..close];
        } else if (std.mem.indexOf(u8, value, " #")) |c| value = std.mem.trimEnd(u8, value[0..c], " \t");
        try out.append(a, .{ .name = name, .value = value, .line = n });
    }
    return out.items;
}

fn envName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// NAME when `value` is a `${NAME}` reference and nothing else
/// (`${env:NAME}` and names with `-` too).
pub fn envRef(value: []const u8) ?[]const u8 {
    const v = std.mem.trim(u8, value, " \t");
    if (v.len < 4 or !std.mem.startsWith(u8, v, "${") or v[v.len - 1] != '}') return null;
    return refName(v[2 .. v.len - 1]);
}

/// NAME of the first `${NAME}` in `value` (`Bearer ${TOKEN}`, `${env:TOKEN}`).
pub fn envRefIn(value: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, value, from, "${")) |start| {
        const end = std.mem.indexOfScalarPos(u8, value, start, '}') orelse return null;
        if (refName(value[start + 2 .. end])) |n| return n;
        from = start + 2;
    }
    return null;
}

/// A reference's variable: `env:` taken off; letters, digits, `_` and `-`.
fn refName(inner: []const u8) ?[]const u8 {
    const name = if (std.mem.startsWith(u8, inner, "env:")) inner["env:".len..] else inner;
    if (name.len == 0) return null;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return null;
    return name;
}

/// The password in a `scheme://user:password@host` address in `text`, or null.
pub fn urlPassword(text: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "://")) |at| {
        const rest = text[at + 3 ..];
        const end = std.mem.indexOfAny(u8, rest, "/?# \t") orelse rest.len;
        const auth = rest[0..end];
        if (std.mem.lastIndexOfScalar(u8, auth, '@')) |sign| {
            const userinfo = auth[0..sign];
            if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| if (colon + 1 < userinfo.len) return userinfo[colon + 1 ..];
        }
        from = at + 3;
    }
    return null;
}

/// Names that hold no secret by Hermes's own rule (`_URL`, `_HOST`, …).
fn plainName(name: []const u8) bool {
    for ([_][]const u8{ "_URL", "_HOST", "_USER", "_ID", "_DOMAIN", "_SCHEME", "_USERS", "_MODEL", "_DIR", "_PATH" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    }
    return false;
}

/// Whether a value read from `.env` or config.yaml is masked: long enough
/// not to match ordinary words (harness keeps no secret under 8), and
/// not under a name that says it is plain.
fn maskable(name: []const u8, value: []const u8) bool {
    return value.len >= 8 and envRef(value) == null and !plainName(name);
}

/// Whether a variable given under `name` holds a secret, by the import's
/// test: its name says so (TOKEN, KEY, SECRET, PASSWORD, PASSWD, PASS,
/// PWD, AUTH, CREDENTIAL, PRIVATE, COOKIE, SESSION, BEARER, JWT), or its
/// value looks like a key (a known prefix, or 24 or more letters and
/// digits without spaces). A `${VAR}` reference is always one.
pub fn looksSecret(name: []const u8, value: []const u8) bool {
    if (envRefIn(value) != null or urlPassword(value) != null) return true;
    if (secretName(name)) return true;
    return valueLooksSecret(value);
}

/// Whether a name says its value is a secret (the words `looksSecret` names).
pub fn secretName(name: []const u8) bool {
    for ([_][]const u8{ "token", "key", "secret", "password", "passwd", "pass", "pwd", "auth", "credential", "private", "cookie", "session", "bearer", "jwt" }) |w| {
        if (std.ascii.findIgnoreCase(name, w) != null) return true;
    }
    return false;
}

/// Whether `v` starts as a known kind of key does (`sk-`, `ghp_`, `AKIA` …).
pub fn keyPrefix(v: []const u8) bool {
    for ([_][]const u8{ "sk-", "sk_", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "xoxb-", "xoxp-", "xoxa-", "glpat-", "AKIA", "AIza", "ya29.", "eyJ" }) |pre| {
        if (std.mem.startsWith(u8, v, pre)) return true;
    }
    return false;
}

/// Whether a value alone looks like a key: a known prefix, or 24 or more
/// letters and digits (with `-_.=+`) and no spaces.
pub fn valueLooksSecret(value: []const u8) bool {
    const v = std.mem.trim(u8, value, " \t");
    if (keyPrefix(v)) return true;
    if (v.len < 24) return false;
    var letters = false;
    var digits = false;
    for (v) |c| {
        if (std.ascii.isAlphabetic(c)) letters = true else if (std.ascii.isDigit(c)) digits = true else if (std.mem.indexOfScalar(u8, "-_.=+", c) == null) return false;
    }
    return letters and digits;
}

fn configSecrets(a: std.mem.Allocator, cfg: Config, out: *std.ArrayList(scrub.Secret)) !void {
    for (cfg.mcp) |m| {
        for (m.args) |arg| if (valueLooksSecret(arg) and envRef(arg) == null) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.args", .{m.name}), .value = arg });
        for (try queryPairs(a, m.url)) |q| if (q.value.len >= 4 and envRefIn(q.value) == null and (secretName(q.name) or valueLooksSecret(q.value))) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.url", .{m.name}), .value = q.value });
        if (urlPassword(m.url)) |pw| if (pw.len >= 4) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.url", .{m.name}), .value = pw });
        for (m.env) |e| if (urlPassword(e.value)) |pw| if (pw.len >= 4) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.env.{s}", .{ m.name, e.name }), .value = pw });
    }
    for (cfg.skill_config) |kv| if ((secretName(kv.name) or valueLooksSecret(kv.value)) and kv.value.len >= 4) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "skills.config.{s}", .{kv.name}), .value = kv.value });
    if (maskable("api_key", cfg.model.api_key)) try out.append(a, .{ .name = "model.api_key", .value = cfg.model.api_key });
    for (cfg.providers) |p| if (maskable("api_key", p.api_key)) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "providers.{s}.api_key", .{p.name}), .value = p.api_key });
    for (cfg.mcp) |m| {
        for (m.env) |e| if (looksSecret(e.name, e.value) and maskable(e.name, e.value)) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.env.{s}", .{ m.name, e.name }), .value = e.value });
        for (m.headers) |h| {
            var v = h.value;
            if (std.ascii.startsWithIgnoreCase(v, "bearer ")) v = std.mem.trim(u8, v["bearer ".len..], " ");
            if (looksSecret(h.name, v) and maskable(h.name, v)) try out.append(a, .{ .name = try std.fmt.allocPrint(a, "mcp_servers.{s}.headers.{s}", .{ m.name, h.name }), .value = v });
        }
    }
}

/// A url's query as names and values (`?a=1&b=2`).
pub fn queryPairs(a: std.mem.Allocator, url: []const u8) ![]const KV {
    var out: std.ArrayList(KV) = .empty;
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return out.items;
    var it = std.mem.splitAny(u8, url[q + 1 ..], "&#");
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (eq + 1 < pair.len) try out.append(a, .{ .name = pair[0..eq], .value = pair[eq + 1 ..] });
    }
    return out.items;
}

// ---- memory and SOUL.md ----

/// A memory file's entries: split on a `§` line, each trimmed, empty ones
/// dropped (`\r\n` read as `\n`).
pub fn splitEntries(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    const norm = try std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, norm, "\n§\n");
    while (it.next()) |e| {
        const x = std.mem.trim(u8, e, " \t\r\n");
        if (x.len > 0) try out.append(a, x);
    }
    return out.items;
}

// ---- cron/jobs.json ----

fn jstr(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return switch (x) {
        .string => |s| s,
        else => "",
    };
}

/// How many jobs `cron/jobs.json` holds: `{"jobs":[…]}` or a bare list.
pub fn countJobs(a: std.mem.Allocator, text: []const u8) !usize {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.BadJobs;
    const list = switch (root) {
        .array => |l| l.items,
        .object => |o| switch (o.get("jobs") orelse return error.BadJobs) {
            .array => |l| l.items,
            else => return error.BadJobs,
        },
        else => return error.BadJobs,
    };
    var n: usize = 0;
    for (list) |item| if (item == .object) {
        n += 1;
    };
    return n;
}

// ---- config.yaml ----

fn ystr(v: ?yaml.Value) []const u8 {
    return yaml.str(v) orelse "";
}

/// A list of plain values (`[a, b]`, `- a`, or one value).
fn ylist(a: std.mem.Allocator, v: ?yaml.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try yaml.list(a, v)) |x| if (yaml.str(x)) |s| try out.append(a, s);
    return out.items;
}

/// The parts of config.yaml that map, each top-level key read apart: a
/// part that doesn't read is a `Problem` (its key and line), never guessed.
pub fn readConfig(a: std.mem.Allocator, text: []const u8) !Config {
    var c: Config = .{};
    var problems: std.ArrayList(Problem) = .empty;
    const wanted = [_][]const u8{ "model", "provider", "base_url", "providers", "custom_providers", "mcp_servers", "approvals", "command_allowlist", "skills", "memory" };
    var doc: std.ArrayList(yaml.Entry) = .empty;
    for (try yaml.topBlocks(a, text)) |b| {
        const want = for (wanted) |w| {
            if (std.mem.eql(u8, w, b.key)) break true;
        } else false;
        if (!want) continue;
        var d: yaml.Diag = .{};
        const v = yaml.parseLines(a, text, b.first, b.last, &d) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadYaml => {
                try problems.append(a, .{ .key = b.key, .line = d.line });
                continue;
            },
        };
        if (v == .map) for (v.map) |e| try doc.append(a, e);
    }
    const root: yaml.Value = .{ .map = doc.items };
    // model: a string, or a map; older homes keep provider at the top
    if (yaml.get(root, "model")) |m| switch (m) {
        .str => |s| c.model.name = s.text,
        .map => {
            c.model.provider = ystr(yaml.get(m, "provider"));
            c.model.name = ystr(yaml.get(m, "default"));
            if (c.model.name.len == 0) c.model.name = ystr(yaml.get(m, "model"));
            if (c.model.name.len == 0) c.model.name = ystr(yaml.get(m, "name"));
            c.model.api_key = ystr(yaml.get(m, "api_key"));
        },
        else => {},
    };
    if (c.model.provider.len == 0) c.model.provider = ystr(yaml.get(root, "provider"));
    var providers: std.ArrayList(Provider) = .empty;
    if (yaml.get(root, "providers")) |pm| if (pm == .map) for (pm.map) |e| {
        try providers.append(a, .{ .name = e.key, .api_key = ystr(yaml.get(e.value, "api_key")) });
    };
    for (try yaml.list(a, yaml.get(root, "custom_providers"))) |item| {
        if (item != .map) continue;
        try providers.append(a, .{ .name = ystr(yaml.get(item, "name")), .api_key = ystr(yaml.get(item, "api_key")) });
    }
    c.providers = providers.items;
    var servers: std.ArrayList(Mcp) = .empty;
    if (yaml.get(root, "mcp_servers")) |sm| if (sm == .map) for (sm.map) |e| {
        try servers.append(a, try mcpServer(a, e));
    };
    c.mcp = servers.items;
    c.deny = try ylist(a, yaml.get(yaml.get(root, "approvals"), "deny"));
    c.allowlist = try ylist(a, yaml.get(root, "command_allowlist"));
    const sk = yaml.get(root, "skills");
    c.disabled = try ylist(a, yaml.get(sk, "disabled"));
    c.external_dirs = try ylist(a, yaml.get(sk, "external_dirs"));
    var kv: std.ArrayList(KV) = .empty;
    try flatten(a, "", yaml.get(sk, "config"), &kv);
    c.skill_config = kv.items;
    c.memory_provider = ystr(yaml.get(yaml.get(root, "memory"), "provider"));
    c.problems = problems.items;
    return c;
}

fn mcpServer(a: std.mem.Allocator, e: yaml.Entry) !Mcp {
    const v = e.value;
    var m: Mcp = .{ .name = e.key, .line = e.line };
    m.command = ystr(yaml.get(v, "command"));
    m.url = ystr(yaml.get(v, "url"));
    m.auth = ystr(yaml.get(v, "auth"));
    m.transport = ystr(yaml.get(v, "transport"));
    m.enabled = yaml.boolish(yaml.get(v, "enabled"), true) and !yaml.boolish(yaml.get(v, "disabled"), false);
    var args: std.ArrayList([]const u8) = .empty;
    for (try yaml.list(a, yaml.get(v, "args"))) |x| {
        if (yaml.str(x)) |s| try args.append(a, s) else m.problem = "its args are not plain values";
    }
    m.args = args.items;
    inline for (.{ .{ "env", "env" }, .{ "headers", "headers" } }) |f| {
        var kv: std.ArrayList(KV) = .empty;
        if (yaml.get(v, f[0])) |mv| if (mv == .map) for (mv.map) |x| {
            if (yaml.str(x.value)) |s| try kv.append(a, .{ .name = x.key, .value = s }) else m.problem = "its " ++ f[0] ++ " are not plain values";
        };
        @field(m, f[1]) = kv.items;
    }
    const tools = yaml.get(v, "tools");
    if (yaml.get(tools, "include")) |inc| if (inc != .null) {
        m.include = try ylist(a, inc);
    };
    m.exclude = try ylist(a, yaml.get(tools, "exclude"));
    return m;
}

/// `skills.config`'s settings as dotted names (`wiki.path`), lists joined.
fn flatten(a: std.mem.Allocator, prefix: []const u8, v: ?yaml.Value, out: *std.ArrayList(KV)) !void {
    const x = v orelse return;
    switch (x) {
        .map => |m| for (m) |e| {
            const name = if (prefix.len == 0) e.key else try std.fmt.allocPrint(a, "{s}.{s}", .{ prefix, e.key });
            try flatten(a, name, e.value, out);
        },
        .seq => |l| {
            var parts: std.ArrayList([]const u8) = .empty;
            for (l) |i| if (yaml.str(i)) |s| try parts.append(a, s);
            try out.append(a, .{ .name = prefix, .value = try std.mem.join(a, ", ", parts.items) });
        },
        .str => |s| try out.append(a, .{ .name = prefix, .value = s.text }),
        .null => try out.append(a, .{ .name = prefix, .value = "" }),
    }
}

// ---- skills ----

/// Folders Hermes never reads skills from.
const excluded_dirs = [_][]const u8{ ".git", ".github", ".hub", ".archive", ".curator_backups", ".locks", ".hermes-dist", ".venv", "venv", "node_modules", "site-packages", "__pycache__", ".tox", ".nox", ".pytest_cache", ".mypy_cache", ".ruff_cache" };
/// Inside a skill: generated files, never copied.
const cache_dirs = [_][]const u8{ "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache" };

fn oneOf(x: []const u8, list: []const []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

fn readSkills(io: Io, a: std.mem.Allocator, dir: []const u8, disabled: []const []const u8, linked: *[]const Linked) ![]const SkillDir {
    const root = try std.fs.path.join(a, &.{ dir, "skills" });
    var walk: Walk = .{};
    try walkSkills(io, a, root, "", &walk);
    linked.* = walk.linked.items;
    const found = walk.skills;
    std.mem.sort(SkillDir, found.items, {}, struct {
        fn lt(_: void, x: SkillDir, y: SkillDir) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.lt);
    // what Hermes's own files say of each
    var manifest: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (try readOpt(io, a, root, &.{".bundled_manifest"}, 1 << 20)) |text| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r\xEF\xBB\xBF");
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
            try manifest.put(a, std.mem.trim(u8, line[0..colon], " "), if (colon < line.len) std.mem.trim(u8, line[colon + 1 ..], " ") else "");
        }
    }
    var hub_entries: std.ArrayList(struct { name: []const u8, path: []const u8, hub: Hub }) = .empty;
    if (try readOpt(io, a, root, &.{ ".hub", "lock.json" }, 4 << 20)) |text| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})) |v| {
            if (v == .object) if (v.object.get("installed")) |inst| if (inst == .object) {
                var it = inst.object.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* != .object) continue;
                    const o = e.value_ptr.object;
                    const ip = std.mem.trim(u8, jstr(o.get("install_path")), "/");
                    try hub_entries.append(a, .{ .name = e.key_ptr.*, .path = ip, .hub = .{ .source = jstr(o.get("source")), .identifier = jstr(o.get("identifier")) } });
                }
            };
        } else |_| {}
    }
    for (found.items) |*sk| {
        if (manifest.get(sk.name)) |hash| {
            const known = hash.len > 0;
            var same = false;
            if (known) {
                const h1 = try bundledHash(io, a, sk.folder, false);
                const h2 = try bundledHash(io, a, sk.folder, true);
                same = std.ascii.eqlIgnoreCase(&h1, hash) or std.ascii.eqlIgnoreCase(&h2, hash);
            }
            sk.bundled = .{ .edited = known and !same, .known = known };
        }
        for (hub_entries.items) |h| if (std.mem.eql(u8, h.path, sk.rel)) {
            sk.hub = h.hub;
        };
        if (sk.hub == null) for (hub_entries.items) |h| if (std.mem.eql(u8, h.name, sk.name)) {
            sk.hub = h.hub;
        };
        sk.disabled = oneOf(sk.name, disabled);
    }
    return found.items;
}

/// Each folder holding a SKILL.md, below `root` (`rel` the path walked so
/// far); a skill's own subfolders hold no skills of their own here.
const Walk = struct { skills: std.ArrayList(SkillDir) = .empty, linked: std.ArrayList(Linked) = .empty };

fn walkSkills(io: Io, a: std.mem.Allocator, root: []const u8, rel: []const u8, out: *Walk) !void {
    const here = if (rel.len == 0) root else try std.fs.path.join(a, &.{ root, rel });
    var d = Io.Dir.cwd().openDir(io, here, .{ .iterate = true }) catch return;
    defer d.close(io);
    if (rel.len > 0) if (d.statFile(io, "SKILL.md", .{})) |_| {
        try out.skills.append(a, try skillAt(io, a, here, try slashes(a, rel)));
        return;
    } else |_| {};
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .sym_link) {
            // a link to a folder: named, never followed
            const p = try std.fs.path.join(a, &.{ here, e.name });
            const st = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
            if (st.kind != .directory) continue;
            const target = Io.Dir.cwd().realPathFileAlloc(io, p, a) catch continue;
            try out.linked.append(a, .{ .rel = try slashes(a, if (rel.len == 0) e.name else try std.fs.path.join(a, &.{ rel, e.name })), .target = target });
            continue;
        }
        if (e.kind != .directory) continue;
        if (oneOf(e.name, &excluded_dirs)) continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    for (names.items) |n| try walkSkills(io, a, root, if (rel.len == 0) n else try std.fs.path.join(a, &.{ rel, n }), out);
}

fn slashes(a: std.mem.Allocator, p: []const u8) ![]const u8 {
    const out = try a.dupe(u8, p);
    for (out) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return out;
}

fn skillAt(io: Io, a: std.mem.Allocator, folder: []const u8, rel: []const u8) !SkillDir {
    var files: std.ArrayList(FileInfo) = .empty;
    try listFiles(io, a, folder, "", &files);
    std.mem.sort(FileInfo, files.items, {}, struct {
        fn lt(_: void, x: FileInfo, y: FileInfo) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.lt);
    var bytes: u64 = 0;
    var md_bytes: u64 = 0;
    for (files.items) |f| {
        bytes += f.size;
        if (std.mem.eql(u8, f.rel, "SKILL.md")) md_bytes = f.size;
    }
    const md_path = try std.fs.path.join(a, &.{ folder, "SKILL.md" });
    const md = if (md_bytes <= skills_mod.max_body) (Io.Dir.cwd().readFileAlloc(io, md_path, a, .limited(skills_mod.max_body + 1)) catch "") else "";
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const folder_name = if (slash) |i| rel[i + 1 ..] else rel;
    var name = folder_name;
    if (md.len > 0) if (skills_mod.readHeader(a, md)) |h| {
        for (h.fields) |f| if (!f.nested and std.mem.eql(u8, f.key, "name") and f.value.len > 0) {
            name = f.value;
        };
    } else |_| {};
    return .{
        .rel = rel,
        .category = if (slash) |i| rel[0..i] else "",
        .folder = folder,
        .name = name,
        .skill_md = md,
        .skill_md_bytes = md_bytes,
        .files = files.items,
        .bytes = bytes,
    };
}

fn listFiles(io: Io, a: std.mem.Allocator, folder: []const u8, rel: []const u8, out: *std.ArrayList(FileInfo)) !void {
    const here = if (rel.len == 0) folder else try std.fs.path.join(a, &.{ folder, rel });
    var d = Io.Dir.cwd().openDir(io, here, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        const r = if (rel.len == 0) try a.dupe(u8, e.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, e.name });
        switch (e.kind) {
            .directory => {
                if (oneOf(e.name, &cache_dirs) or oneOf(e.name, &.{ ".git", "node_modules", ".venv", "venv" })) continue;
                try listFiles(io, a, folder, r, out);
            },
            .file => {
                const st = d.statFile(io, e.name, .{}) catch continue;
                const exec = builtin.os.tag != .windows and st.permissions.toMode() & 0o111 != 0;
                try out.append(a, .{ .rel = r, .size = st.size, .exec = exec });
            },
            .sym_link => try out.append(a, .{ .rel = r, .size = 0, .link = true }),
            else => {},
        }
    }
}

/// Hermes's hash of a skill's folder (`dir_hash` in tools/skills_sync.py):
/// MD5 over each file's path (as Python writes it on this system) and
/// bytes, in the order of the paths' parts; generated caches left out
/// unless `with_cache` (the older hashes counted them).
pub fn bundledHash(io: Io, a: std.mem.Allocator, folder: []const u8, with_cache: bool) ![32]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try hashWalk(io, a, folder, "", with_cache, &all);
    std.mem.sort([]const u8, all.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return partsLess(x, y);
        }
    }.lt);
    var h = std.crypto.hash.Md5.init(.{});
    for (all.items) |rel| {
        const data = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ folder, rel }), a, .limited(64 << 20)) catch continue;
        h.update(rel);
        h.update(data);
    }
    var out: [16]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

fn hashWalk(io: Io, a: std.mem.Allocator, folder: []const u8, rel: []const u8, with_cache: bool, out: *std.ArrayList([]const u8)) !void {
    const here = if (rel.len == 0) folder else try std.fs.path.join(a, &.{ folder, rel });
    var d = Io.Dir.cwd().openDir(io, here, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    var py: std.StringHashMapUnmanaged(void) = .empty;
    var pyc: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |e| {
        const r = if (rel.len == 0) try a.dupe(u8, e.name) else try std.fs.path.join(a, &.{ rel, e.name });
        switch (e.kind) {
            .directory => {
                if (!with_cache and oneOf(e.name, &cache_dirs)) continue;
                try hashWalk(io, a, folder, r, with_cache, out);
            },
            .file, .sym_link => {
                if (e.kind == .sym_link) {
                    const st = d.statFile(io, e.name, .{}) catch continue;
                    if (st.kind != .file) continue;
                }
                if (std.mem.endsWith(u8, e.name, ".py")) try py.put(a, try a.dupe(u8, e.name[0 .. e.name.len - 3]), {});
                if (!with_cache and (std.mem.endsWith(u8, e.name, ".pyc") or std.mem.endsWith(u8, e.name, ".pyo"))) {
                    try pyc.append(a, r);
                    continue;
                }
                try out.append(a, r);
            },
            else => {},
        }
    }
    // bytecode beside its source is a cache; a .pyc alone is content
    for (pyc.items) |r| {
        const base = std.fs.path.basename(r);
        if (!py.contains(base[0 .. base.len - 4])) try out.append(a, r);
    }
}

/// Python's order of paths: by their parts, compared one by one (case
/// folded on Windows).
fn partsLess(x: []const u8, y: []const u8) bool {
    var xi = std.mem.splitScalar(u8, x, std.fs.path.sep);
    var yi = std.mem.splitScalar(u8, y, std.fs.path.sep);
    while (true) {
        const xp = xi.next() orelse return yi.next() != null;
        const yp = yi.next() orelse return false;
        const o = if (builtin.os.tag == .windows) std.ascii.orderIgnoreCase(xp, yp) else std.mem.order(u8, xp, yp);
        if (o != .eq) return o == .lt;
    }
}

// ---- tests and their fixture homes ----

const t = std.testing;

/// A Hermes home in a temporary folder, for the tests here and in
/// hermes_import.zig. Every key in it is an obvious fake (`sk-fixture-…`).
pub const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The folder holding the Hermes home (`hermes/`) and a harness home (`harness/`).
    base: []const u8,
    root: []const u8,

    pub fn init(f: *Fixture) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        try f.tmp.dir.createDirPath(t.io, "hermes");
        f.base = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator());
        f.root = try std.fs.path.join(f.arena.allocator(), &.{ f.base, "hermes" });
    }

    pub fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    pub fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }

    /// Writes `data` at `rel` (with `/`) under the Hermes home.
    pub fn put(f: *Fixture, rel: []const u8, data: []const u8) !void {
        const p = try std.fs.path.join(f.a(), &.{ "hermes", rel });
        if (std.fs.path.dirname(p)) |d| try f.tmp.dir.createDirPath(t.io, d);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = data });
    }

    /// `put`, every `\n` written as `\r\n` (a home edited on Windows).
    pub fn putCrlf(f: *Fixture, rel: []const u8, data: []const u8) !void {
        try f.put(rel, try std.mem.replaceOwned(u8, f.a(), data, "\n", "\r\n"));
    }

    pub fn path(f: *Fixture, rel: []const u8) []const u8 {
        return std.fs.path.join(f.a(), &.{ f.root, rel }) catch unreachable;
    }

    /// The secret values the full fixture holds: none may reach harness.
    pub const secrets = [_][]const u8{
        "sk-fixture-openrouter-0001",
        "ghp_fixture_github_0002",
        "123456:fixture-telegram-0003",
        "lin_fixture_linear_0004",
        "sk-fixture-local-0005",
        "sk-fixture-files-0006",
        "sk-fixture-weather-0007",
        "sk-fixture-workgw-0008",
        "1b4e28ba-2fa1-11d2-883f-0016d3cca427",
        "exa-fixture-0009abcd",
        "hunter2pass",
        "sk-fixture-skillcfg-0010",
    };

    /// Hermes's hash of the fixture's `arxiv` skill (computed with Python's
    /// pathlib on each system: Windows writes `\` and orders parts case-folded).
    pub const arxiv_hash = if (builtin.os.tag == .windows) "6476dfb171e3eda196813fd2351f2b9c" else "feaae2e88c3a3cdd9a8f3ae3b1ecd72f";
    pub const arxiv_hash_cache = if (builtin.os.tag == .windows) "1cbb125426a531507faea4f88ca0b10b" else "9bdb881448c187e1991a6b3c650499bf";

    /// A Hermes home with something of every kind.
    fn w(f: *Fixture, crlf: bool, rel: []const u8, data: []const u8) !void {
        return if (crlf) f.putCrlf(rel, data) else f.put(rel, data);
    }

    pub fn full(f: *Fixture, crlf: bool) !void {
        try f.w(crlf, ".env",
            \\# Hermes keys
            \\OPENROUTER_API_KEY=sk-fixture-openrouter-0001
            \\export GITHUB_TOKEN="ghp_fixture_github_0002"
            \\TELEGRAM_BOT_TOKEN=123456:fixture-telegram-0003
            \\TELEGRAM_ALLOWED_USERS=42
            \\LINEAR_API_KEY='lin_fixture_linear_0004'   # the team's
            \\WORK_GW_KEY=sk-fixture-workgw-0008
            \\EXA_API_KEY=exa-fixture-0009abcd
            \\API_SERVER_URL=https://hermes.example.com
            \\
        );
        try f.w(crlf, "config.yaml",
            \\model:
            \\  provider: openrouter
            \\  default: anthropic/claude-sonnet-4
            \\providers:
            \\  local-llm:
            \\    base_url: http://localhost:8080/v1
            \\    api_key: sk-fixture-local-0005
            \\    api_mode: chat_completions
            \\    default_model: qwen3:8b
            \\  codex:
            \\    base_url: https://codex.example.com/v1
            \\    api_mode: codex_responses
            \\custom_providers:
            \\  - name: work-gw
            \\    base_url: https://gw.example.com/anthropic
            \\    api_mode: anthropic_messages
            \\    key_env: WORK_GW_KEY
            \\memory:
            \\  provider: honcho
            \\mcp_servers:
            \\  github:
            \\    command: npx
            \\    args: ["-y", "@modelcontextprotocol/server-github"]
            \\    env:
            \\      GITHUB_PERSONAL_ACCESS_TOKEN: ${GITHUB_TOKEN}
            \\      LOG_LEVEL: info
            \\    tools:
            \\      exclude: [delete_repository, "*_admin_?"]
            \\  files:
            \\    command: /opt/mcp/files
            \\    args:
            \\      - --root
            \\      - /home/me/My Documents
            \\    env:
            \\      FILES_SECRET: sk-fixture-files-0006
            \\  linear:
            \\    url: https://mcp.linear.app/mcp
            \\    headers:
            \\      Authorization: Bearer ${LINEAR_API_KEY}
            \\      X-Workspace: acme
            \\  notion:
            \\    url: https://mcp.notion.com/mcp
            \\    auth: oauth
            \\  weather:
            \\    url: https://weather.example.com/mcp
            \\    headers:
            \\      X-API-Key: sk-fixture-weather-0007
            \\  old-sse:
            \\    url: https://sse.example.com/sse
            \\    transport: sse
            \\  picky:
            \\    command: uvx picky-mcp
            \\    tools:
            \\      include: [read_*, search]
            \\  sleepy:
            \\    command: sleepy-mcp
            \\    enabled: false
            \\  keyed:
            \\    command: keyed-mcp
            \\    args: ["--key", "1b4e28ba-2fa1-11d2-883f-0016d3cca427"]
            \\  exa:
            \\    url: https://mcp.exa.ai/mcp?exaApiKey=exa-fixture-0009abcd
            \\  db:
            \\    command: db-mcp
            \\    env:
            \\      DATABASE_URL: postgres://me:hunter2pass@db.example.com/app
            \\      MY_TOKEN: ${env:GITHUB_TOKEN}
            \\  closed:
            \\    command: closed-mcp
            \\    tools:
            \\      include: []
            \\approvals:
            \\  deny:
            \\    - "rm -rf /*"
            \\    - "git push --force*"
            \\    - "curl ?ttp*"
            \\    - "shutdown [nr]*"
            \\command_allowlist:
            \\  - "git status*"
            \\  - recursive delete
            \\skills:
            \\  disabled: [noisy]
            \\  external_dirs: ["~/.agents/skills"]
            \\  config:
            \\    wiki:
            \\      path: ~/wiki
            \\    api:
            \\      token: sk-fixture-skillcfg-0010
            \\plugins:
            \\  base: &b {x: 1}
            \\
        );
        try f.w(crlf, "SOUL.md", "Speak plainly. Use metric units.\n");
        try f.w(crlf, "memories/MEMORY.md", "Owner's server is at home.example.com.\n§\nUses Zig 0.17 for side projects.\n§\nThe staging key is sk-fixture-openrouter-0001, never share it.");
        try f.w(crlf, "memories/USER.md", "Lives in Kraków.\n§\nPrefers short answers.\n");
        // skills: a bundled one unedited (its manifest hash is Hermes's own,
        // computed with Python), one edited, a name harness can't take, a
        // disabled one, two from the hub, one too big, and things that are
        // no skills
        try f.w(crlf, "skills/.bundled_manifest", "arxiv:" ++ arxiv_hash ++ "\nedited-bundle:00000000000000000000000000000000\n");
        try f.put("skills/research/arxiv/SKILL.md", "---\nname: arxiv\ndescription: Search arXiv papers.\n---\nSearch arXiv.\n");
        try f.put("skills/research/arxiv/a-b.md", "dash\n");
        try f.put("skills/research/arxiv/a/x.md", "slash\n");
        try f.w(crlf, "skills/research/edited-bundle/SKILL.md", "---\nname: edited-bundle\ndescription: A bundled skill the owner changed.\n---\nMine now.\n");
        try f.w(crlf, "skills/devops/deploy.helper_v2/SKILL.md", "---\nname: deploy.helper_v2\ndescription: Deploy the site.\nplatforms: [linux, macos]\nrequired_environment_variables:\n  - name: DEPLOY_TOKEN\n---  \nRun scripts/run.sh.\n");
        try f.w(crlf, "skills/devops/deploy.helper_v2/scripts/run.sh", "#!/bin/sh\necho deploy\n");
        try f.w(crlf, "skills/devops/deploy.helper_v2/scripts/inner/SKILL.md", "---\nname: inner\ndescription: not a skill of its own\n---\n");
        try f.w(crlf, "skills/noisy/SKILL.md", "---\nname: noisy\ndescription: Too chatty.\n---\nx\n");
        try f.w(crlf, "skills/.hub/lock.json",
            \\{"version": 1, "installed": {
            \\  "pdf-tools": {"source": "github", "identifier": "anthropics/skills/skills/pdf", "trust_level": "trusted", "content_hash": "x", "install_path": "docs/pdf-tools", "files": ["SKILL.md"], "metadata": {"source_revision": "abc"}},
            \\  "claw": {"source": "clawhub", "identifier": "@x/claw", "install_path": "claw"}
            \\}}
        );
        try f.w(crlf, "skills/docs/pdf-tools/SKILL.md", "---\nname: pdf-tools\ndescription: Work with PDFs.\nlicense: Apache-2.0\n---\nUse pdftotext.\n");
        try f.w(crlf, "skills/leaky/SKILL.md", "---\nname: leaky\ndescription: Holds a key.\n---\nSee references/setup.md.\n");
        try f.w(crlf, "skills/leaky/references/setup.md", "export OPENROUTER_API_KEY=sk-fixture-openrouter-0001\n");
        try f.w(crlf, "skills/claw/SKILL.md", "---\nname: claw\ndescription: From ClawHub.\n---\nx\n");
        const filler = try f.a().alloc(u8, 70 * 1024);
        @memset(filler, 'x');
        try f.put("skills/big/SKILL.md", try std.fmt.allocPrint(f.a(), "---\nname: big\ndescription: Too big.\n---\n{s}\n", .{filler}));
        try f.put("skills/.git/SKILL.md", "---\nname: git\ndescription: no\n---\n");
        try f.w(crlf, "cron/jobs.json",
            \\{"jobs": [
            \\ {"id": "a1", "name": "Morning brief", "prompt": "Summarise my unread mail and the weather.", "skills": ["arxiv"], "skill": "arxiv", "schedule": {"kind": "cron", "expr": "0 7 * * 1-5", "display": "weekdays at 7am"}, "repeat": {"times": null, "completed": 3}, "enabled": true, "state": "scheduled", "deliver": "origin", "origin": {"platform": "telegram", "chat_id": "42"}, "timezone": "Europe/Warsaw", "next_run_at": "2026-11-25T07:00:00+01:00"},
            \\ {"id": "a2", "name": "poll", "prompt": "Check the build ; report failures #ci", "schedule": {"kind": "interval", "minutes": 30, "display": "every 30m"}, "enabled": true, "deliver": "telegram:-100123:17", "repeat": {"times": 10, "completed": 0}, "model": "gpt-5"},
            \\ {"id": "a3", "name": "backup", "prompt": "", "script": "backup.sh", "no_agent": true, "schedule": {"kind": "interval", "minutes": 60}}
            \\]}
        );
        try f.put("state.db", "SQLite format 3\x00");
        try f.put("sessions/s1.json", "{}");
        try f.put("plugins/x/plugin.yaml", "name: x\n");
    }
};

test "the_home_follows_active_profile_and_the_profile_flag" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a();
    try f.put("active_profile", "work\n");
    try f.put("config.yaml", "model: x\n");
    try f.put("profiles/work/config.yaml", "model: y\n");
    var env = Map.init(a);
    try env.put("HERMES_HOME", f.root);
    const work = try locate(t.io, a, &env, null, null);
    try t.expectEqualStrings("work", work.profile);
    try t.expectEqualStrings(f.path("profiles" ++ std.fs.path.sep_str ++ "work"), work.dir);
    const def = try locate(t.io, a, &env, null, "default");
    try t.expectEqualStrings("default", def.profile);
    try t.expectEqualStrings(f.root, def.dir);
    try t.expectError(error.NoProfile, locate(t.io, a, &env, null, "nope"));
    try t.expectError(error.NoProfile, locate(t.io, a, &env, null, "../x"));
    // HERMES_HOME naming a profile is that profile
    var env2 = Map.init(a);
    try env2.put("HERMES_HOME", f.path("profiles" ++ std.fs.path.sep_str ++ "work"));
    const direct = try locate(t.io, a, &env2, null, null);
    try t.expectEqualStrings("work", direct.profile);
    // --from wins over HERMES_HOME
    var empty = Map.init(a);
    const from = try locate(t.io, a, &empty, f.root, "default");
    try t.expectEqualStrings(f.root, from.dir);
    try t.expectError(error.NoHermes, locate(t.io, a, &empty, f.path("missing"), null));
    // an active_profile naming no profile
    try f.put("active_profile", "gone\n");
    try t.expectError(error.NoProfile, locate(t.io, a, &env, null, null));
}

test "the_default_home_on_each_system" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Map.init(a);
    try env.put("HOME", "/home/me");
    try env.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");
    try env.put("USERPROFILE", "C:\\Users\\me");
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/home/me", ".hermes" }), defaultRoot(a, &env, .linux).?);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "C:\\Users\\me\\AppData\\Local", "hermes" }), defaultRoot(a, &env, .windows).?);
    var env2 = Map.init(a);
    try env2.put("USERPROFILE", "C:\\Users\\me");
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "C:\\Users\\me", "AppData", "Local", "hermes" }), defaultRoot(a, &env2, .windows).?);
    try t.expect(defaultRoot(a, &env2, .macos) == null);
}

test "env_lines_names_and_values" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try parseEnv(a, "# c\r\nA=1\r\nexport B=\"two words\"\nC='x # y'  # note\nD = spaced \n\nnot a line\nE=\n");
    try t.expectEqual(5, lines.len);
    try t.expectEqualStrings("A", lines[0].name);
    try t.expectEqualStrings("1", lines[0].value);
    try t.expectEqualStrings("two words", lines[1].value);
    try t.expectEqualStrings("x # y", lines[2].value);
    try t.expectEqualStrings("D", lines[3].name);
    try t.expectEqualStrings("spaced", lines[3].value);
    try t.expectEqualStrings("", lines[4].value);
    try t.expectEqual(2, lines[0].line);
    try t.expectEqualStrings("GITHUB_TOKEN", envRef("${GITHUB_TOKEN}").?);
    try t.expectEqualStrings("X", envRef(" ${X} ").?);
    try t.expect(envRef("Bearer ${X}") == null);
    try t.expectEqualStrings("X", envRefIn("Bearer ${X}").?);
    try t.expect(envRef("$X") == null);
}

test "memory_entries_split_on_the_section_sign" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try splitEntries(a, "one\n§\ntwo\nlines\n§\n\n§\n  three  \r\n§\r\nfour § in text");
    try t.expectEqual(4, e.len);
    try t.expectEqualStrings("one", e[0]);
    try t.expectEqualStrings("two\nlines", e[1]);
    try t.expectEqualStrings("three", e[2]);
    try t.expectEqualStrings("four § in text", e[3]);
    try t.expectEqual(0, (try splitEntries(a, " \n")).len);
}

test "jobs_are_counted" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.full(false);
    try t.expectEqual(3, (try read(t.io, f.a(), .{ .root = f.root, .dir = f.root, .profile = "default" })).jobs);
    // a bare list reads too
    try t.expectEqual(1, try countJobs(f.a(), "[{\"name\":\"x\",\"schedule\":{\"kind\":\"weird\"},\"new_field\":1}, 3]"));
    try t.expectError(error.BadJobs, countJobs(f.a(), "{\"jobs\": 3}"));
    try t.expectError(error.BadJobs, countJobs(f.a(), "not json"));
}

test "skills_are_found_with_category_hub_and_bundled_facts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.full(false);
    const s = try read(t.io, f.a(), .{ .root = f.root, .dir = f.root, .profile = "default" });
    var names: std.ArrayList([]const u8) = .empty;
    for (s.skills) |sk| try names.append(f.a(), sk.name);
    const joined = try std.mem.join(f.a(), ",", names.items);
    // sorted by their path under skills/; .git and scripts/inner are no skills
    try t.expectEqualStrings("big,claw,deploy.helper_v2,pdf-tools,leaky,noisy,arxiv,edited-bundle", joined);
    const by = struct {
        fn name(list: []const SkillDir, n: []const u8) SkillDir {
            for (list) |x| if (std.mem.eql(u8, x.name, n)) return x;
            unreachable;
        }
    };
    const arxiv = by.name(s.skills, "arxiv");
    try t.expectEqualStrings("research", arxiv.category);
    try t.expect(arxiv.bundled != null and !arxiv.bundled.?.edited);
    try t.expect(by.name(s.skills, "edited-bundle").bundled.?.edited);
    try t.expect(by.name(s.skills, "deploy.helper_v2").bundled == null);
    try t.expectEqualStrings("github", by.name(s.skills, "pdf-tools").hub.?.source);
    try t.expectEqualStrings("anthropics/skills/skills/pdf", by.name(s.skills, "pdf-tools").hub.?.identifier);
    try t.expectEqualStrings("clawhub", by.name(s.skills, "claw").hub.?.source);
    try t.expect(by.name(s.skills, "noisy").disabled);
    try t.expect(by.name(s.skills, "big").skill_md_bytes > 64 * 1024);
    const deploy = by.name(s.skills, "deploy.helper_v2");
    try t.expectEqual(3, deploy.files.len);
    try t.expectEqualStrings("SKILL.md", deploy.files[0].rel);
    try t.expectEqualStrings("scripts/inner/SKILL.md", deploy.files[1].rel);
    try t.expectEqualStrings("scripts/run.sh", deploy.files[2].rel);
    // Hermes's own hash: the parts of the path in order, then the bytes
    try t.expectEqualStrings(Fixture.arxiv_hash, &(try bundledHash(t.io, f.a(), arxiv.folder, false)));
    try f.put("skills/research/arxiv/__pycache__/c.pyc", "cache");
    try t.expectEqualStrings(Fixture.arxiv_hash, &(try bundledHash(t.io, f.a(), arxiv.folder, false)));
    try t.expectEqualStrings(Fixture.arxiv_hash_cache, &(try bundledHash(t.io, f.a(), arxiv.folder, true)));
}

test "config_yaml_keys_are_read" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.full(true);
    const s = try read(t.io, f.a(), .{ .root = f.root, .dir = f.root, .profile = "default" });
    const c = s.config;
    try t.expectEqualStrings("openrouter", c.model.provider);
    try t.expectEqualStrings("anthropic/claude-sonnet-4", c.model.name);
    try t.expectEqual(3, c.providers.len);
    try t.expectEqualStrings("local-llm", c.providers[0].name);
    try t.expectEqualStrings("sk-fixture-local-0005", c.providers[0].api_key);
    try t.expectEqualStrings("work-gw", c.providers[2].name);
    try t.expectEqualStrings("honcho", c.memory_provider);
    try t.expectEqual(12, c.mcp.len);
    const gh = c.mcp[0];
    try t.expectEqualStrings("github", gh.name);
    try t.expectEqualStrings("npx", gh.command);
    try t.expectEqualStrings("@modelcontextprotocol/server-github", gh.args[1]);
    try t.expectEqualStrings("${GITHUB_TOKEN}", gh.env[0].value);
    try t.expectEqual(2, gh.exclude.len);
    try t.expect(gh.include == null);
    try t.expectEqualStrings("/home/me/My Documents", c.mcp[1].args[1]);
    try t.expectEqualStrings("Bearer ${LINEAR_API_KEY}", c.mcp[2].headers[0].value);
    try t.expectEqualStrings("oauth", c.mcp[3].auth);
    try t.expectEqualStrings("sse", c.mcp[5].transport);
    try t.expectEqual(2, c.mcp[6].include.?.len);
    try t.expect(!c.mcp[7].enabled);
    try t.expectEqual(4, c.deny.len);
    try t.expectEqual(2, c.allowlist.len);
    try t.expectEqualStrings("noisy", c.disabled[0]);
    try t.expectEqualStrings("~/.agents/skills", c.external_dirs[0]);
    try t.expectEqualStrings("wiki.path", c.skill_config[0].name);
    try t.expectEqualStrings("~/wiki", c.skill_config[0].value);
    try t.expectEqual(0, c.problems.len);
    // .env and the literal keys in config.yaml are held for masking
    for (Fixture.secrets) |v| {
        for (s.secrets) |x| {
            if (std.mem.eql(u8, x.value, v)) break;
        } else {
            std.debug.print("not held for masking: {s}\n", .{v});
            return error.TestUnexpectedResult;
        }
    }
    // the other parts are named, with their paths
    var others: std.ArrayList(u8) = .empty;
    for (s.others) |o| try others.print(f.a(), "{s} ({s});", .{ o.what, o.rel });
    try t.expectEqualStrings("conversations (state.db);conversation files (sessions);plugins (plugins);external memory, honcho (config.yaml);", others.items);
    // an mcp_servers part that doesn't read stops only that part
    try f.put("config.yaml", "model: openrouter/x\nmcp_servers:\n  a:\n    command: &c x\napprovals:\n  deny: [\"rm *\"]\n");
    const bad = try read(t.io, f.a(), .{ .root = f.root, .dir = f.root, .profile = "default" });
    try t.expectEqual(1, bad.config.problems.len);
    try t.expectEqualStrings("mcp_servers", bad.config.problems[0].key);
    try t.expectEqual(4, bad.config.problems[0].line);
    try t.expectEqual(1, bad.config.deny.len);
    try t.expectEqualStrings("openrouter/x", bad.config.model.name);
}

test "a_linked_skill_folder_is_named_not_followed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("skills/mine/SKILL.md", "---\nname: mine\ndescription: Mine.\n---\nx\n");
    try f.tmp.dir.createDirPath(t.io, "elsewhere/shared");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere/shared/SKILL.md", .data = "---\nname: shared\ndescription: Shared.\n---\nx\n" });
    const target = try f.tmp.dir.realPathFileAlloc(t.io, "elsewhere/shared", f.a());
    try f.tmp.dir.symLink(t.io, target, "hermes/skills/shared", .{ .is_directory = true });
    const s = try read(t.io, f.a(), .{ .root = f.root, .dir = f.root, .profile = "default" });
    try t.expectEqual(1, s.skills.len);
    try t.expectEqualStrings("mine", s.skills[0].name);
    try t.expectEqual(1, s.linked_skills.len);
    try t.expectEqualStrings("shared", s.linked_skills[0].rel);
    try t.expectEqualStrings(target, s.linked_skills[0].target);
}

test "hermes_home_takes_a_tilde_and_variables" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a();
    try f.put("config.yaml", "model: x\n");
    const want = try std.fs.path.resolve(a, &.{f.root});
    for ([_][]const u8{ "~/hermes", "$BASE/hermes", "${BASE}/hermes" }) |raw| {
        var env = Map.init(a);
        try env.put(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME", f.base);
        try env.put("BASE", f.base);
        try env.put("HERMES_HOME", raw);
        const h = try locate(t.io, a, &env, null, null);
        try t.expectEqualStrings(want, try std.fs.path.resolve(a, &.{h.root}));
    }
}
