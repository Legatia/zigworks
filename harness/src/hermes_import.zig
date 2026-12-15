//! `harness import hermes`: memory, skills and MCP servers from a Hermes
//! setup, as a plan the owner reads first (Will import, Needs you, Not
//! imported); then mcp.ini, copied beforehand, the memory and the skills,
//! and a report. The rest of Hermes (scheduled jobs, SOUL.md, rules, the
//! model) is a checklist line under Not imported, for the owner to set
//! up by hand. No key or token is ever copied: each one is a `harness
//! secret add NAME` line for the owner to run.
const std = @import("std");
const builtin = @import("builtin");
const hermes = @import("hermes.zig");
const config = @import("config.zig");
const mcp = @import("mcp.zig");
const memory = @import("memory.zig");
const skills = @import("skills.zig");
const skillsrc = @import("skillsrc.zig");
const scrub = @import("scrub.zig");
const util = @import("util.zig");
const Io = std.Io;

pub const Group = enum { will, needs, not };
pub const Line = struct { group: Group, text: []const u8 };

pub const NewMemory = struct { body: []const u8, from: []const u8, hash: []const u8 = "" };
pub const NewSkill = struct {
    name: []const u8,
    /// Where it was in Hermes (under skills/).
    rel: []const u8,
    files: []const skillsrc.File,
    hash: [64]u8,
    /// `skills/.sources`'s source: `OWNER/REPO/PATH` for a GitHub hub
    /// install, else `hermes` (nothing to update from).
    source: []const u8,
    /// Its name in Hermes when harness renamed it ("" when it didn't).
    upstream: []const u8 = "",
};
pub const SecretLine = struct { name: []const u8, where: []const u8 };

pub const Plan = struct {
    lines: std.ArrayList(Line) = .empty,
    memory: std.ArrayList(NewMemory) = .empty,
    /// When every new memory item's one mention is: 60 days before the import.
    mention_s: i64 = 0,
    skills: std.ArrayList(NewSkill) = .empty,
    mcp: std.ArrayList(u8) = .empty,
    server_names: std.ArrayList([]const u8) = .empty,
    server_count: usize = 0,
    server_commented: usize = 0,
    secrets: std.ArrayList(SecretLine) = .empty,

    pub fn has(p: *const Plan, group: Group, needle: []const u8) bool {
        for (p.lines.items) |l| if (l.group == group and std.mem.indexOf(u8, l.text, needle) != null) return true;
        return false;
    }
};

/// A skill installed in harness: its name and its hash now.
pub const Installed = struct { name: []const u8, hash: []const u8 };

/// harness's side, as it is before the import.
pub const Harness = struct {
    mcp_text: []const u8 = "",
    memory: ?*memory.Store = null,
    skills: []const Installed = &.{},
    /// harness's stored secrets: masked too.
    stored: []const scrub.Secret = &.{},
    /// The hashes of memory entries imported before (state/imports/hermes-entries).
    imported: []const []const u8 = &.{},
};

pub const Opts = struct {
    now_s: i64,
    /// `--bundled`: Hermes's own skills come over too.
    bundled: bool = false,
};

/// Imported memory is dated this many days back.
pub const back_days = 60;

/// A memory item is at most this long; a longer entry is split.
const memory_cap = 2000;

/// Makes the plan: what of `s` comes over onto harness as `h` is now,
/// and a checklist line for each other part. Reads the skills' files;
/// writes nothing.
pub fn makePlan(io: Io, a: std.mem.Allocator, s: hermes.Setup, h: Harness, o: Opts) !Plan {
    var p: Plan = .{ .mention_s = o.now_s - back_days * 86400 };
    var all: std.ArrayList(scrub.Secret) = .empty;
    try all.appendSlice(a, s.secrets);
    try all.appendSlice(a, h.stored);
    var c: Ctx = .{ .io = io, .a = a, .s = s, .h = h, .o = o, .p = &p, .sc = try scrub.Scrubber.init(a, all.items) };
    try c.planMemory();
    if (c.skipped_imported > 0) try c.line(.not, "memory: {d} entr{s} imported before {s} skipped, forgotten ones too (state/imports/hermes-entries keeps what was imported once)", .{ c.skipped_imported, if (c.skipped_imported == 1) "y" else "ies", if (c.skipped_imported == 1) "is" else "are" });
    try c.planSkills();
    try c.planServers();
    try c.planRest();
    for (p.secrets.items) |sl| try c.line(.needs, "harness secret add {s}    ({s})", .{ sl.name, sl.where });
    return p;
}

const Ctx = struct {
    io: Io,
    a: std.mem.Allocator,
    s: hermes.Setup,
    h: Harness,
    o: Opts,
    p: *Plan,
    sc: scrub.Scrubber,
    /// .env names a part that comes over uses.
    used_env: std.StringHashMapUnmanaged(void) = .empty,
    /// Each secret name given, and what it holds (`env:VAR`, a config path).
    secret_ids: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Memory entries skipped as imported before.
    skipped_imported: usize = 0,

    fn line(c: *Ctx, g: Group, comptime fmt: []const u8, args: anytype) !void {
        try c.p.lines.append(c.a, .{ .group = g, .text = try c.mask(try std.fmt.allocPrint(c.a, fmt, args)) });
    }

    /// `text` with every Hermes and harness secret value masked.
    fn mask(c: *Ctx, text: []const u8) ![]const u8 {
        return c.sc.scrubAlloc(c.a, text);
    }

    /// A text on one line, cut at 160 bytes.
    fn shown(c: *Ctx, text: []const u8) ![]const u8 {
        const one = try std.mem.replaceOwned(u8, c.a, text, "\n", " ");
        const cut = util.cut(one, 160);
        return if (cut.len < one.len) std.fmt.allocPrint(c.a, "{s}…", .{cut}) else cut;
    }

    // ---- memory ----

    fn planMemory(c: *Ctx) !void {
        for (c.s.memory) |e| {
            const from = if (e.file == .memory) "MEMORY.md" else "USER.md";
            for (try splitParts(c.a, try c.mask(e.text), memory_cap)) |part| {
                const hash = try entryHash(c.a, part);
                if (inList(c.h.imported, hash)) {
                    c.skipped_imported += 1;
                    continue;
                }
                if (c.h.memory) |store| if (try store.repeatOf(c.a, part)) |it| {
                    try c.line(.not, "memory: {s} ({s}): already in memory as {s}", .{ try c.shown(part), from, it.id });
                    continue;
                };
                try c.p.memory.append(c.a, .{ .body = part, .from = from, .hash = hash });
                try c.line(.will, "memory: {s} ({s})", .{ try c.shown(part), from });
            }
        }
    }

    // ---- skills ----

    fn planSkills(c: *Ctx) !void {
        var bundled: std.ArrayList([]const u8) = .empty;
        var planned: std.StringHashMapUnmanaged(void) = .empty;
        for (c.s.skills) |sk| {
            if (sk.bundled) |b| if (!b.edited and !c.o.bundled) {
                try bundled.append(c.a, sk.name);
                continue;
            };
            if (sk.disabled) {
                try c.line(.not, "skill {s} ({s}): disabled in Hermes; harness has no off switch for a skill", .{ sk.name, sk.rel });
                continue;
            }
            const name = harnessName(c.a, sk.name) orelse {
                try c.line(.not, "skill {s} ({s}): its name can't be made a harness name (a-z, 0-9 and single -, up to 64)", .{ sk.name, sk.rel });
                continue;
            };
            if (try c.skillTooBig(sk, name)) continue;
            // a file name harness can't write here (on any system it runs on)
            const bad = for (sk.files) |fi| {
                if (try skillsrc.badName(c.a, fi.rel)) |why| break .{ fi.rel, why };
            } else null;
            if (bad) |b| {
                try c.line(.not, "skill {s} ({s}): its file {s} can't be written here ({s})", .{ name, sk.rel, b[0], b[1] });
                continue;
            }
            var files: std.ArrayList(skillsrc.File) = .empty;
            for (sk.files) |fi| {
                const path = try std.fs.path.join(c.a, &.{ sk.folder, fi.rel });
                const data = Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .limited(skills.max_file + 1)) catch |e| {
                    try c.line(.not, "skill {s} ({s}): {s} can't be read ({s})", .{ name, sk.rel, fi.rel, @errorName(e) });
                    break;
                };
                try files.append(c.a, .{ .rel = fi.rel, .data = data, .exec = fi.exec });
            } else {
                if (try c.secretInFiles(files.items)) |hit| {
                    try c.line(.needs, "skill {s} ({s}): {s} holds the value of {s}, so it isn't imported; take the value out, then harness skill add the folder", .{ name, sk.rel, hit[0], hit[1] });
                    continue;
                }
                try c.planSkill(sk, name, files.items, &planned);
            }
        }
        for (c.s.linked_skills) |l| try c.line(.not, "skill folder {s} is a link to {s}; to bring it over: harness skill add {s}", .{ l.rel, l.target, l.target });
        if (bundled.items.len > 0)
            try c.line(.not, "Hermes's own skills, never edited ({d}): {s} (harness import hermes --bundled brings them)", .{ bundled.items.len, try std.mem.join(c.a, ", ", bundled.items) });
    }

    /// The first file holding a secret value (Hermes's or harness's), with
    /// the value's name; never the value.
    fn secretInFiles(c: *Ctx, files: []const skillsrc.File) !?[2][]const u8 {
        for (files) |f| {
            for (c.s.secrets) |sec| if (sec.value.len >= 8 and std.mem.indexOf(u8, f.data, sec.value) != null) return .{ f.rel, sec.name };
            for (c.h.stored) |sec| if (sec.value.len >= 8 and std.mem.indexOf(u8, f.data, sec.value) != null) return .{ f.rel, sec.name };
        }
        return null;
    }

    /// Whether a skill is over harness's limits (said in the plan with its sizes).
    fn skillTooBig(c: *Ctx, sk: hermes.SkillDir, name: []const u8) !bool {
        for (sk.files) |f| if (f.link) {
            try c.line(.not, "skill {s} ({s}): {s} is a link; harness copies none", .{ name, sk.rel, f.rel });
            return true;
        };
        if (sk.skill_md_bytes > skills.max_body) {
            try c.line(.not, "skill {s} ({s}): SKILL.md is {s} bytes; harness takes at most 65,536", .{ name, sk.rel, try thousands(c.a, sk.skill_md_bytes) });
            return true;
        }
        for (sk.files) |f| if (f.size > skills.max_file) {
            try c.line(.not, "skill {s} ({s}): {s} is {s} bytes; harness takes at most 262,144 a file", .{ name, sk.rel, f.rel, try thousands(c.a, f.size) });
            return true;
        };
        if (sk.files.len > skillsrc.max_files or sk.bytes > skillsrc.max_total) {
            try c.line(.not, "skill {s} ({s}): {d} files, {s} bytes; harness takes at most 300 files and 10 MB a skill", .{ name, sk.rel, sk.files.len, try thousands(c.a, sk.bytes) });
            return true;
        }
        return false;
    }

    fn planSkill(c: *Ctx, sk: hermes.SkillDir, name: []const u8, files: []skillsrc.File, planned: *std.StringHashMapUnmanaged(void)) !void {
        var md_index: ?usize = null;
        for (files, 0..) |f, i| if (std.mem.eql(u8, f.rel, "SKILL.md")) {
            md_index = i;
        };
        const mi = md_index orelse return c.line(.not, "skill {s} ({s}): it has no SKILL.md", .{ name, sk.rel });
        const header = skills.readHeader(c.a, files[mi].data) catch
            return c.line(.not, "skill {s} ({s}): its SKILL.md has no frontmatter harness reads", .{ name, sk.rel });
        var desc: []const u8 = "";
        var fm_name: []const u8 = "";
        var hermes_fields: std.ArrayList([]const u8) = .empty;
        for (header.fields) |f| {
            if (f.nested or f.key.len == 0) continue;
            if (std.mem.eql(u8, f.key, "description")) desc = f.value;
            if (std.mem.eql(u8, f.key, "name")) fm_name = f.value;
            const standard = for ([_][]const u8{ "name", "description", "license", "compatibility", "metadata", "allowed-tools" }) |k| {
                if (std.mem.eql(u8, k, f.key)) break true;
            } else false;
            if (!standard) try hermes_fields.append(c.a, f.key);
        }
        if (desc.len == 0 or desc.len > skills.max_description)
            return c.line(.not, "skill {s} ({s}): its SKILL.md has no description of at most 1,024 characters; harness needs one", .{ name, sk.rel });
        if (!std.mem.eql(u8, fm_name, name)) files[mi].data = try skillsrc.renameSkill(c.a, files[mi].data, name);
        const hash = try skillsrc.hashFiles(c.a, files);
        for (c.h.skills) |ins| if (std.mem.eql(u8, ins.name, name)) {
            if (std.mem.eql(u8, ins.hash, &hash)) return c.line(.not, "skill {s} ({s}): already there", .{ name, sk.rel });
            return c.line(.not, "skill {s} ({s}): a skill {s} is in harness already", .{ name, sk.rel, name });
        };
        if (planned.contains(name)) return c.line(.not, "skill {s} ({s}): its name becomes {s}, which another Hermes skill takes", .{ sk.name, sk.rel, name });
        try planned.put(c.a, name, {});
        var notes: std.ArrayList([]const u8) = .empty;
        if (!std.mem.eql(u8, name, sk.name)) try notes.append(c.a, try std.fmt.allocPrint(c.a, "renamed from {s}", .{sk.name}));
        if (hermes_fields.items.len > 0) try notes.append(c.a, try std.fmt.allocPrint(c.a, "Hermes's fields kept in it: {s}", .{try std.mem.join(c.a, ", ", hermes_fields.items)}));
        if (sk.bundled) |b| try notes.append(c.a, if (b.edited) "one of Hermes's own, edited" else "one of Hermes's own");
        var source: []const u8 = "hermes";
        if (sk.hub) |hub| {
            if (std.mem.eql(u8, hub.source, "github") and githubId(hub.identifier)) {
                source = hub.identifier;
                try notes.append(c.a, try std.fmt.allocPrint(c.a, "from {s}; harness skill update works on it", .{hub.identifier}));
            } else try notes.append(c.a, try std.fmt.allocPrint(c.a, "from {s}; harness can't update it", .{hub.source}));
        }
        try c.p.skills.append(c.a, .{ .name = name, .rel = sk.rel, .files = files, .hash = hash, .source = source, .upstream = if (std.mem.eql(u8, name, sk.name)) "" else sk.name });
        if (notes.items.len == 0) return c.line(.will, "skill {s} ({s})", .{ name, sk.rel });
        try c.line(.will, "skill {s} ({s}): {s}", .{ name, sk.rel, try std.mem.join(c.a, "; ", notes.items) });
    }

    // ---- MCP servers ----

    fn planServers(c: *Ctx) !void {
        const existing = mcp.parseConfig(c.a, c.h.mcp_text) catch &.{};
        var names: std.ArrayList([]const u8) = .empty;
        try headers(c.a, c.h.mcp_text, &names);
        for (c.s.config.mcp) |m| try c.planServer(m, existing, &names);
    }

    fn planServer(c: *Ctx, m: hermes.Mcp, existing: []const mcp.ServerConfig, names: *std.ArrayList([]const u8)) !void {
        const name = mcpName(c.a, m.name) orelse return c.line(.not, "server {s}: its name can't be made an mcp.ini name", .{m.name});
        for (names.items) |n| if (std.mem.eql(u8, n, name)) {
            for (existing) |e| if (std.mem.eql(u8, e.name, name) and ((m.url.len > 0 and std.mem.eql(u8, e.url, m.url)) or (m.url.len == 0 and e.command.len > 0 and std.mem.eql(u8, e.command, (try quoteArgs(c.a, m.command, m.args)) orelse ""))))
                return c.line(.not, "server {s}: already there", .{name});
            return c.line(.not, "server {s}: a server {s} is in mcp.ini already", .{ name, name });
        };
        if (m.problem) |why| return c.line(.not, "server {s}: {s}", .{ name, why });
        var sec: std.ArrayList(u8) = .empty;
        var commented: ?[]const u8 = null;
        var secrets_line: std.ArrayList(u8) = .empty;
        var needs: std.ArrayList([]const u8) = .empty;
        try sec.print(c.a, "[{s}]\n", .{name});
        if (m.url.len > 0) {
            if (std.ascii.eqlIgnoreCase(m.transport, "sse")) return c.line(.not, "server {s}: it speaks SSE; harness speaks Streamable HTTP only", .{name});
            if (try c.secretIn(m.url)) |hit| {
                commented = try std.fmt.allocPrint(c.a, "its url holds a secret ({s}); mcp.ini has no place for a secret in a url", .{hit.why});
                _ = try c.hitSecret(hit, m.name, name, "url", "url");
                try sec.print(c.a, "url = {s}\n", .{try hide(c.a, m.url, hit)});
            } else try sec.print(c.a, "url = {s}\n", .{m.url});
            for (m.headers) |hd| {
                if (std.ascii.eqlIgnoreCase(hd.name, "authorization")) {
                    const v = std.mem.trim(u8, hd.value, " ");
                    if (!std.ascii.startsWithIgnoreCase(v, "bearer ")) {
                        commented = "its Authorization header isn't a bearer token";
                        continue;
                    }
                    const tok = std.mem.trim(u8, v["bearer ".len..], " ");
                    const sname = if (hermes.envRef(tok)) |ref|
                        try c.secretFor(try std.fmt.allocPrint(c.a, "env:{s}", .{ref}), ref, name, try c.envWhere(ref))
                    else
                        try c.secretFor(try std.fmt.allocPrint(c.a, "lit:{s}.authorization", .{m.name}), try std.fmt.allocPrint(c.a, "{s}-token", .{name}), name, try std.fmt.allocPrint(c.a, "the bearer token in mcp_servers.{s}.headers.Authorization in Hermes's config.yaml", .{m.name}));
                    try sec.print(c.a, "token = {s}\n", .{sname});
                } else if (hermes.looksSecret(hd.name, hd.value) or isEnvValue(c.s, hd.value)) {
                    commented = try std.fmt.allocPrint(c.a, "it needs header {s}, a secret, and mcp.ini has no secret header", .{hd.name});
                } else if (!fitsOneLine(hd.value)) {
                    commented = try std.fmt.allocPrint(c.a, "its header {s} can't be written in mcp.ini", .{hd.name});
                } else try sec.print(c.a, "header = {s}: {s}\n", .{ hd.name, hd.value });
            }
            if (m.auth.len > 0) {
                if (!std.ascii.eqlIgnoreCase(m.auth, "oauth")) return c.line(.not, "server {s}: auth {s} isn't one harness has", .{ name, m.auth });
                try sec.appendSlice(c.a, "login = oauth\n");
                try needs.append(c.a, try std.fmt.allocPrint(c.a, "harness mcp login {s}    (server {s} signs in with oauth)", .{ name, name }));
            }
        } else if (m.command.len > 0) {
            // the command line: a secret in it comes over masked, the server commented out
            const shown_args = try c.a.dupe([]const u8, m.args);
            var command = m.command;
            var hit_at: ?[]const u8 = null;
            if (try c.secretIn(m.command)) |hit| {
                hit_at = try std.fmt.allocPrint(c.a, "the command, {s}", .{hit.why});
                _ = try c.hitSecret(hit, m.name, name, "command", "key");
                command = try hide(c.a, m.command, hit);
            }
            for (m.args, 0..) |arg, i| {
                // a flag alone (--verbose) isn't tested for a key; its value after = is
                const val = if (arg.len > 0 and arg[0] == '-') if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[eq + 1 ..] else "" else arg;
                const hit = (try c.secretIn(arg)) orelse (if (val.len > 0 and val.len < arg.len) try c.secretIn(val) else null) orelse continue;
                if (!(hit.ref != null or hit.env != null or hit.stored != null) and val.len == 0) continue;
                const n = i + 2;
                if (hit_at == null) hit_at = try std.fmt.allocPrint(c.a, "argument {d}{s}{s}", .{ n - 1, if (hit.kind == .found) ", " else "", if (hit.kind == .found) hit.why else "" });
                const flag = if (i > 0 and m.args[i - 1].len > 1 and m.args[i - 1][0] == '-') std.mem.trimStart(u8, m.args[i - 1], "-") else if (arg[0] == '-') std.mem.trimStart(u8, arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len], "-") else "arg";
                _ = try c.hitSecret(hit, m.name, name, try std.fmt.allocPrint(c.a, "args[{d}]", .{i}), flag);
                shown_args[i] = try hide(c.a, arg, hit);
            }
            if (hit_at) |where| commented = try std.fmt.allocPrint(c.a, "its command line holds a secret ({s}); harness gives a program secrets only as variables", .{where});
            if (try quoteArgs(c.a, command, shown_args)) |cmd| {
                try sec.print(c.a, "command = {s}\n", .{cmd});
            } else {
                if (commented == null) commented = "an argument can't be written in mcp.ini (a \", ; or # in it, or a new line)";
                try sec.print(c.a, "command = {s}\n", .{command});
            }
            var plain: std.ArrayList(u8) = .empty;
            for (m.env) |e| {
                const ref = hermes.envRefIn(e.value);
                const env_name = envNameOf(c.s, e.value);
                const hit = try c.secretIn(e.value);
                if (hit) |h| if (h.env) |en| if (env_name == null) {
                    // a .env value inside it: the whole value is stored
                    try c.used_env.put(c.a, en, {});
                };
                if (hit != null or hermes.looksSecret(e.name, e.value) or mcp.secretLike(e.name)) {
                    const sname = if (ref) |r| blk: {
                        if (hermes.envRef(e.value) == null) try needs.append(c.a, try std.fmt.allocPrint(c.a, "{s}: env {s} is built from ${{{s}}}; store its whole value", .{ name, e.name, r }));
                        break :blk try c.secretFor(try std.fmt.allocPrint(c.a, "env:{s}", .{r}), r, name, try c.envWhere(r));
                    } else if (env_name) |en|
                        try c.secretFor(try std.fmt.allocPrint(c.a, "env:{s}", .{en}), en, name, try c.envWhere(en))
                    else
                        try c.secretFor(try std.fmt.allocPrint(c.a, "lit:{s}.env.{s}", .{ m.name, e.name }), e.name, name, try std.fmt.allocPrint(c.a, "the value at mcp_servers.{s}.env.{s} in Hermes's config.yaml", .{ m.name, e.name }));
                    try secrets_line.print(c.a, "{s}{s}:{s}", .{ if (secrets_line.items.len > 0) ", " else "", e.name, sname });
                } else if (!fitsOneLine(e.value)) {
                    commented = try std.fmt.allocPrint(c.a, "env {s}'s value can't be written in mcp.ini", .{e.name});
                } else try plain.print(c.a, "env = {s}={s}\n", .{ e.name, e.value });
            }
            if (secrets_line.items.len > 0) try sec.print(c.a, "secret = {s}\n", .{secrets_line.items});
            try sec.appendSlice(c.a, plain.items);
        } else return c.line(.not, "server {s}: it has neither a command nor a url", .{name});
        if (m.include) |inc| if (inc.len == 0) {
            commented = "Hermes offered none of its tools (include: [])";
        };
        // tools Hermes hid: harness would offer them, so it waits for your deny rules
        if (m.exclude.len > 0) commented = try std.fmt.allocPrint(c.a, "Hermes hid its tools {s}; add a deny mcp {s}/TOOL * rule for each (README: The gate), then take out the ;", .{ try std.mem.join(c.a, ", ", m.exclude), name });
        if (!m.enabled) commented = "disabled in Hermes";
        // it reads as mcp.ini, or it comes over commented out with the reason
        if (commented == null) _ = mcp.parseConfig(c.a, sec.items) catch |e| {
            commented = mcp.configReason(e) orelse "it doesn't read as mcp.ini";
        };
        if (m.include) |inc| if (inc.len > 0) try needs.append(c.a, try std.fmt.allocPrint(c.a, "{s}: Hermes offered only its tools {s}; harness offers all of them: add a deny rule for each other one (deny mcp {s}/TOOL *)", .{ name, try std.mem.join(c.a, ", ", inc), name }));
        const body = if (commented != null) try commentOut(c.a, try c.mask(sec.items)) else sec.items;
        if (commented != null and std.mem.indexOf(u8, c.h.mcp_text, body) != null) return c.line(.not, "server {s}: already there", .{name});
        try c.p.mcp.appendSlice(c.a, try c.mask(try std.fmt.allocPrint(c.a, "\n; from Hermes: mcp_servers.{s}{s}\n{s}", .{ m.name, if (commented) |why| try std.fmt.allocPrint(c.a, " (commented out: {s})", .{why}) else "", body })));
        try names.append(c.a, name);
        try c.p.server_names.append(c.a, name);
        c.p.server_count += 1;
        if (commented) |why| {
            c.p.server_commented += 1;
            try c.line(.will, "server {s} (commented out: {s})", .{ name, why });
        } else try c.line(.will, "server {s}: {s}", .{ name, if (m.url.len > 0) m.url else m.command });
        for (needs.items) |n| try c.line(.needs, "{s}", .{n});
    }

    /// The secret test for a value in a server's command line, url or env:
    /// a `${VAR}` reference; a .env value (any length when it is the whole
    /// value, 8 or more inside it); a value harness stores; a password in
    /// an address; a key-like value or query value.
    fn secretIn(c: *Ctx, v: []const u8) !?Hit {
        if (v.len == 0) return null;
        if (hermes.envRefIn(v)) |r| return .{ .why = try std.fmt.allocPrint(c.a, "${{{s}}}", .{r}), .ref = r, .kind = .ref };
        for (c.s.env) |e| if (e.value.len > 0 and std.mem.eql(u8, e.value, v)) return .{ .why = try std.fmt.allocPrint(c.a, "the value of {s}", .{e.name}), .env = e.name, .value = e.value };
        for (c.s.env) |e| if (e.value.len >= 8 and std.mem.indexOf(u8, v, e.value) != null) return .{ .why = try std.fmt.allocPrint(c.a, "the value of {s}", .{e.name}), .env = e.name, .value = e.value };
        for (c.h.stored) |sec| if (sec.value.len >= 8 and std.mem.indexOf(u8, v, sec.value) != null) return .{ .why = try std.fmt.allocPrint(c.a, "the value of harness's secret {s}", .{sec.name}), .stored = sec.name, .value = sec.value };
        if (hermes.urlPassword(v)) |pw| return .{ .why = "a password", .value = pw, .kind = .password };
        if (hermes.valueLooksSecret(v)) return .{ .why = "a key", .value = v, .kind = .key };
        for (try hermes.queryPairs(c.a, v)) |q| if (hermes.secretName(q.name) or hermes.valueLooksSecret(q.value)) return .{ .why = try std.fmt.allocPrint(c.a, "its {s}", .{q.name}), .value = q.value, .kind = .key };
        return null;
    }

    /// The stored secret a hit needs (its `harness secret add` line).
    fn hitSecret(c: *Ctx, hit: Hit, server: []const u8, name: []const u8, field: []const u8, want: []const u8) ![]const u8 {
        if (hit.ref) |r| return c.secretFor(try std.fmt.allocPrint(c.a, "env:{s}", .{r}), r, name, try c.envWhere(r));
        if (hit.env) |e| return c.secretFor(try std.fmt.allocPrint(c.a, "env:{s}", .{e}), e, name, try c.envWhere(e));
        if (hit.stored) |sn| return sn;
        return c.secretFor(try std.fmt.allocPrint(c.a, "lit:{s}.{s}", .{ server, field }), try std.fmt.allocPrint(c.a, "{s}-{s}", .{ name, want }), name, try std.fmt.allocPrint(c.a, "the {s} in mcp_servers.{s}.{s} in Hermes's config.yaml", .{ if (hit.kind == .password) "password" else "key", server, field }));
    }

    /// The stored secret's name for a value (`id` says which), given once;
    /// `want` names it, the server's name in front when another value took it.
    fn secretFor(c: *Ctx, id: []const u8, want: []const u8, server: []const u8, where: []const u8) ![]const u8 {
        var name = secretName(c.a, want);
        if (c.secret_ids.get(name)) |other| {
            if (std.mem.eql(u8, other, id)) return name;
            name = secretName(c.a, try std.fmt.allocPrint(c.a, "{s}-{s}", .{ server, want }));
            if (c.secret_ids.get(name)) |o2| if (std.mem.eql(u8, o2, id)) return name;
        }
        try c.secret_ids.put(c.a, name, id);
        try c.p.secrets.append(c.a, .{ .name = name, .where = where });
        return name;
    }

    /// Where the owner finds the value of a variable Hermes reads.
    fn envWhere(c: *Ctx, name: []const u8) ![]const u8 {
        try c.used_env.put(c.a, name, {});
        for (c.s.env) |e| if (std.mem.eql(u8, e.name, name)) return std.fmt.allocPrint(c.a, "the value of {s} in Hermes's .env", .{name});
        return std.fmt.allocPrint(c.a, "{s}, which Hermes takes from its environment (it isn't in its .env)", .{name});
    }

    // ---- the rest: a checklist ----

    fn planRest(c: *Ctx) !void {
        const cfg = c.s.config;
        if (c.s.jobs_problem) |why| try c.line(.not, "scheduled jobs: {s}", .{why});
        if (c.s.jobs > 0) try c.line(.not, "{d} scheduled job{s} (cron/jobs.json): not imported; add them as schedules of triggers.ini yourself (README: Triggers)", .{ c.s.jobs, plural(c.s.jobs) });
        if (c.s.soul) |soul| if (std.mem.trim(u8, soul, " \t\r\n").len > 0)
            try c.line(.not, "SOUL.md: not imported; to keep its words, put them in persona.md yourself (README: Persona)", .{});
        if (cfg.model.name.len > 0 or cfg.model.provider.len > 0 or cfg.providers.len > 0)
            try c.line(.not, "the model and providers (config.yaml): not imported; set [model] and [provider NAME] in config.ini yourself (README: Models and providers)", .{});
        if (cfg.deny.len > 0) try c.line(.not, "{d} deny pattern{s} (approvals.deny): not imported; add them to rules as deny shell lines yourself (README: The gate)", .{ cfg.deny.len, plural(cfg.deny.len) });
        if (cfg.allowlist.len > 0) try c.line(.not, "{d} always-allowed command{s} (command_allowlist): not imported; harness asks for each until you add an allow rule (README: The gate)", .{ cfg.allowlist.len, plural(cfg.allowlist.len) });
        var token = false;
        for (c.s.env) |e| if (std.mem.startsWith(u8, e.name, "TELEGRAM_")) {
            try c.used_env.put(c.a, e.name, {});
            if (std.mem.eql(u8, e.name, "TELEGRAM_BOT_TOKEN")) token = true;
        };
        if (token) try c.line(.not, "Telegram bot: not moved; one bot can't serve two agents: make a new one for harness, or stop Hermes's gateway, then harness secret add telegram", .{});
        for (c.s.config.problems) |pr| try c.line(.not, "config.yaml near line {d} ({s}): couldn't read it; add it by hand", .{ pr.line, pr.key });
        if (c.s.config.external_dirs.len > 0)
            try c.line(.not, "skills in other folders Hermes read: {s} (harness reads its own skills/ alone: copy any you want with harness skill add FOLDER)", .{try std.mem.join(c.a, ", ", c.s.config.external_dirs)});
        for (c.s.config.skill_config) |kv| {
            const secret = hermes.secretName(kv.name) or hermes.valueLooksSecret(kv.value) or (try c.secretIn(kv.value)) != null;
            try c.line(.not, "skill settings (skills.config): {s} = {s}; harness has no store for these", .{ kv.name, if (secret) "(a secret, not shown)" else kv.value });
        }
        for (c.s.others) |o| {
            if (std.mem.eql(u8, o.rel, "config.yaml")) {
                try c.line(.not, "{s}: not brought over", .{o.what});
            } else try c.line(.not, "{s}: {s} stays in Hermes", .{ o.what, try std.fs.path.join(c.a, &.{ c.s.home.dir, o.rel }) });
        }
        // other profiles
        const pdir = try std.fs.path.join(c.a, &.{ c.s.home.root, "profiles" });
        if (Io.Dir.cwd().openDir(c.io, pdir, .{ .iterate = true })) |d_| {
            var d = d_;
            defer d.close(c.io);
            var it = d.iterate();
            var others: std.ArrayList([]const u8) = .empty;
            while (try it.next(c.io)) |e| {
                if (e.kind != .directory or e.name[0] == '.' or std.mem.eql(u8, e.name, c.s.home.profile)) continue;
                try others.append(c.a, try c.a.dupe(u8, e.name));
            }
            if (!std.mem.eql(u8, c.s.home.profile, "default")) try others.insert(c.a, 0, "default");
            if (others.items.len > 0) try c.line(.not, "other Hermes profiles: {s} (harness import hermes --profile NAME)", .{try std.mem.join(c.a, ", ", others.items)});
        } else |_| {}
        var unused: std.ArrayList([]const u8) = .empty;
        for (c.s.env) |e| if (!c.used_env.contains(e.name)) try unused.append(c.a, e.name);
        if (unused.items.len > 0) try c.line(.not, ".env keys nothing here uses: {s} (their values stay in Hermes)", .{try std.mem.join(c.a, ", ", unused.items)});
    }
};

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// A secret found in a value: why (said in the plan, never the value),
/// where it comes from, and the bytes to mask ("" for a reference).
const Hit = struct {
    why: []const u8,
    ref: ?[]const u8 = null,
    env: ?[]const u8 = null,
    stored: ?[]const u8 = null,
    value: []const u8 = "",
    kind: enum { found, ref, password, key } = .found,
};

/// `text` with a hit's value as `[secret]`.
fn hide(a: std.mem.Allocator, text: []const u8, hit: Hit) ![]const u8 {
    if (hit.value.len == 0) return text;
    return std.mem.replaceOwned(u8, a, text, hit.value, "[secret]");
}

/// Whether `value` is the value of a variable in Hermes's .env.
fn isEnvValue(s: hermes.Setup, value: []const u8) bool {
    return envNameOf(s, value) != null;
}

/// The .env variable holding `value` (8 characters or more), if one does.
fn envNameOf(s: hermes.Setup, value: []const u8) ?[]const u8 {
    if (value.len < 8) return null;
    for (s.env) |e| if (std.mem.eql(u8, e.value, value)) return e.name;
    return null;
}

/// `OWNER/REPO[/PATH]`, as a GitHub hub install names its skill.
fn githubId(id: []const u8) bool {
    var it = std.mem.splitScalar(u8, id, '/');
    var n: usize = 0;
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
        n += 1;
    }
    return n >= 2;
}

/// A memory entry's hash, as state/imports/hermes-entries keeps it.
fn entryHash(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &h, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(h, .lower));
}

/// The `[NAME]` headers of an INI text, added to `out`.
fn headers(a: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len > 2 and l[0] == '[' and l[l.len - 1] == ']') try out.append(a, std.mem.trim(u8, l[1 .. l.len - 1], " \t"));
    }
}

/// Every line of `text` behind "; ".
fn commentOut(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |l| try out.print(a, "; {s}\n", .{l});
    return out.items;
}

/// The command line mcp.ini's `command =` takes: each part quoted when it
/// has a space; null when one can't be written (a `"`, a new line, or a
/// `;` or `#` that mcp.ini would read as a comment).
pub fn quoteArgs(a: std.mem.Allocator, command: []const u8, args: []const []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, command);
    try parts.appendSlice(a, args);
    for (parts.items, 0..) |part, i| {
        if (std.mem.indexOfAny(u8, part, "\"\r\n") != null) return null;
        if (i > 0) try out.append(a, ' ');
        if (part.len == 0 or std.mem.indexOfAny(u8, part, " \t") != null) {
            try out.print(a, "\"{s}\"", .{part});
        } else try out.appendSlice(a, part);
    }
    if (config.stripComment(out.items).len != out.items.len) return null;
    if (out.items.len == 0) return null;
    return out.items;
}

/// A stored secret's name for `want`: lower case, a-z, 0-9, `-` and `_`,
/// starting with a letter or digit, at most 64.
pub fn secretName(a: std.mem.Allocator, want: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (want) |ch| {
        const l = std.ascii.toLower(ch);
        const ok = std.ascii.isLower(l) or std.ascii.isDigit(l) or l == '-' or l == '_';
        if (!ok and out.items.len == 0) continue;
        out.append(a, if (ok) l else '-') catch return "hermes";
    }
    var s = std.mem.trimStart(u8, out.items, "-_");
    if (s.len > 64) s = s[0..64];
    return if (s.len == 0) "hermes" else s;
}

/// A name for mcp.ini: a-z, 0-9, `-` and `_`, up to 32, no `__`.
fn mcpName(a: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |ch| {
        const l = std.ascii.toLower(ch);
        const c = if (std.ascii.isLower(l) or std.ascii.isDigit(l) or l == '-' or l == '_') l else '-';
        if (c == '_' and out.items.len > 0 and out.items[out.items.len - 1] == '_') continue;
        out.append(a, c) catch return null;
    }
    const n = if (out.items.len > 32) out.items[0..32] else out.items;
    return if (mcp.validName(n)) n else null;
}

/// A Hermes skill's name as harness takes it: lower case, `.` and `_` as
/// `-`, runs of `-` as one, none at the ends; null when that is still no
/// skill name (skills.zig).
pub fn harnessName(a: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |ch| {
        var c = std.ascii.toLower(ch);
        if (c == '.' or c == '_') c = '-';
        if (c == '-' and (out.items.len == 0 or out.items[out.items.len - 1] == '-')) continue;
        out.append(a, c) catch return null;
    }
    const n = std.mem.trimEnd(u8, out.items, "-");
    return if (skills.validName(n)) n else null;
}

fn inList(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// Whether `text` can be a `do =` line or an mcp.ini value as it is: one
/// line, no ` ;` or ` #` (which start a comment), no space at either end.
pub fn fitsOneLine(text: []const u8) bool {
    if (text.len == 0 or std.mem.indexOfAny(u8, text, "\r\n") != null) return false;
    if (std.mem.trim(u8, text, " \t").len != text.len) return false;
    return config.stripComment(text).len == text.len;
}

/// 12345 → "12,345".
fn thousands(a: std.mem.Allocator, n: u64) ![]const u8 {
    const digits = try std.fmt.allocPrint(a, "{d}", .{n});
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, d);
    }
    return out.items;
}

/// A text cut into parts of at most `max` bytes: at paragraph breaks (a
/// blank line), else at line breaks, else at spaces, else anywhere but
/// inside a UTF-8 character; nothing is left out (the breaks between
/// parts are the only bytes dropped).
pub fn splitParts(a: std.mem.Allocator, text: []const u8, max: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try splitAt(a, text, max, 0, &out);
    return out.items;
}

const seps = [_][]const u8{ "\n\n", "\n", " " };

fn splitAt(a: std.mem.Allocator, text: []const u8, max: usize, level: usize, out: *std.ArrayList([]const u8)) !void {
    if (text.len <= max) return out.append(a, text);
    if (level == seps.len) {
        // no break left: at `max`, never inside a character
        var i: usize = 0;
        while (i < text.len) {
            var end = @min(i + max, text.len);
            while (end < text.len and end > i and (text[end] & 0xC0) == 0x80) end -= 1;
            try out.append(a, text[i..end]);
            i = end;
        }
        return;
    }
    const sep = seps[level];
    var start: usize = 0;
    var cur_end: usize = 0;
    var have = false;
    var it = std.mem.splitSequence(u8, text, sep);
    while (it.next()) |piece| {
        const p_start = @intFromPtr(piece.ptr) - @intFromPtr(text.ptr);
        const p_end = p_start + piece.len;
        if (!have) {
            start = p_start;
            cur_end = p_end;
            have = true;
            continue;
        }
        if (p_end - start <= max) {
            cur_end = p_end;
            continue;
        }
        try splitAt(a, text[start..cur_end], max, level + 1, out);
        start = p_start;
        cur_end = p_end;
    }
    if (have) try splitAt(a, text[start..cur_end], max, level + 1, out);
}

/// The plan as the owner reads it: where the Hermes home is, then Will
/// import (counts, then a line each), Needs you, and Not imported, a
/// checklist.
pub fn planText(a: std.mem.Allocator, s: hermes.Setup, p: *const Plan) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Hermes at {s} (profile {s}).\n", .{ s.home.dir, s.home.profile });
    try out.appendSlice(a, "\nWill import\n");
    var counts: std.ArrayList([]const u8) = .empty;
    if (p.memory.items.len > 0) try counts.append(a, try std.fmt.allocPrint(a, "{d} memory item{s}", .{ p.memory.items.len, plural(p.memory.items.len) }));
    if (p.skills.items.len > 0) try counts.append(a, try std.fmt.allocPrint(a, "{d} skill{s}", .{ p.skills.items.len, plural(p.skills.items.len) }));
    if (p.server_count > 0) try counts.append(a, try std.fmt.allocPrint(a, "{d} MCP server{s}{s}", .{ p.server_count, plural(p.server_count), if (p.server_commented > 0) try std.fmt.allocPrint(a, " ({d} commented out)", .{p.server_commented}) else "" }));
    if (counts.items.len == 0) try out.appendSlice(a, "  Nothing.\n") else try out.print(a, "  {s}\n", .{try std.mem.join(a, ", ", counts.items)});
    for (p.lines.items) |l| if (l.group == .will) try out.print(a, "  {s}\n", .{l.text});
    try out.appendSlice(a, "\nNeeds you\n");
    var any = false;
    // the secret lines first: they are the steps
    for ([_]bool{ true, false }) |secret_first| for (p.lines.items) |l| if (l.group == .needs and std.mem.startsWith(u8, l.text, "harness secret add") == secret_first) {
        try out.print(a, "  {s}\n", .{l.text});
        any = true;
    };
    if (!any) try out.appendSlice(a, "  Nothing.\n");
    try out.appendSlice(a, "\nNot imported\n");
    any = false;
    for (p.lines.items) |l| if (l.group == .not) {
        try out.print(a, "  - {s}\n", .{l.text});
        any = true;
    };
    if (!any) try out.appendSlice(a, "  Nothing.\n");
    return out.items;
}

// ---- the command ----

/// The terminal: where the plan is printed, and the question asked
/// (`ask` null: there is no terminal to ask at).
pub const Term = struct {
    ctx: ?*anyopaque,
    print: *const fn (ctx: ?*anyopaque, text: []const u8) void,
    ask: ?*const fn (ctx: ?*anyopaque, question: []const u8) ?[]const u8 = null,
};

pub const Args = struct {
    from: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    dry_run: bool = false,
    yes: bool = false,
    bundled: bool = false,
};

pub const Run = struct {
    io: Io,
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    /// harness's data folder.
    home: []const u8,
    env: *const std.process.Environ.Map,
    term: Term,
    now_s: i64,
    /// harness's stored secrets: masked too.
    stored: []const scrub.Secret = &.{},
};

/// `harness import hermes`: finds and reads the Hermes home, prints the
/// plan, asks (or takes `--yes`), then writes it. 0: done, a dry run, or
/// the owner said no; 1: refused (no Hermes, harness running, …); 2: no
/// terminal to ask at and no `--yes`.
pub fn runImport(r: Run, args: Args) !u8 {
    const a = r.a;
    const core = @import("core.zig");
    const paths = try core.Paths.init(a, r.home);
    if (Io.Dir.cwd().statFile(r.io, paths.config, .{})) |_| {} else |_| {
        say(r, try std.fmt.allocPrint(a, "No data folder at {s}; run: harness init\n", .{r.home}));
        return 1;
    }
    const home = hermes.locate(r.io, a, r.env, args.from, args.profile) catch |e| {
        say(r, switch (e) {
            error.NoHermes => if (args.from) |d| try std.fmt.allocPrint(a, "No Hermes setup at {s}.\n", .{d}) else "No Hermes setup found (HERMES_HOME, or ~/.hermes; or say where: --from DIR).\n",
            error.NoProfile => if (args.profile) |p| try std.fmt.allocPrint(a, "No Hermes profile {s} (its folder is profiles/{s}).\n", .{ p, p }) else "Hermes's active_profile names a profile that isn't in profiles/; say which: --profile NAME (default is the main one).\n",
            else => try std.fmt.allocPrint(a, "Can't read the Hermes setup: {s}\n", .{@errorName(e)}),
        });
        return 1;
    };
    // a real import holds the folder, as undo does: not while harness runs
    var lock: ?Io.File = null;
    defer if (lock) |f| f.close(r.io);
    if (!args.dry_run) {
        lock = core.takeLock(r.io, paths) catch |e| {
            if (e == error.AlreadyRunning) {
                say(r, try std.fmt.allocPrint(a, "harness is running on {s}; stop it first, then import (harness import hermes --dry-run works while it runs).\n", .{r.home}));
                return 1;
            }
            return e;
        };
    }
    // an mcp.ini that is there but doesn't read (over 1 MB, no access)
    // stops it: the plan would take it for empty, the write lose it
    if (unreadable(r.io, a, paths)) |why| {
        say(r, try std.fmt.allocPrint(a, "{s}; nothing imported.\n", .{why}));
        return 1;
    }
    const s = try hermes.read(r.io, a, home);
    var store = try memory.Store.load(r.gpa, r.io, paths.memory);
    defer store.deinit();
    // items of before written in the new form here: the owner is told at
    // the next start, as there (kept in state/notices until then)
    const moved = try store.movedNote(a);
    if (moved.len > 0) {
        var pending: @import("notices.zig").Pending = .{ .io = r.io, .path = try std.fs.path.join(a, &.{ paths.state, "notices" }), .told_path = try std.fs.path.join(a, &.{ paths.state, "notices-told" }) };
        _ = pending.add(a, .{ .by = "harness:upgrade", .label = "memory", .text = moved, .private = true }) catch {};
    }
    store.secrets = r.stored;
    const h = try loadHarness(r.io, a, paths, &store, r.stored);
    var tb: [20]u8 = undefined;
    const iso = util.isoTime(&tb, r.now_s);
    const stamp = try std.fmt.allocPrint(a, "hermes-{s}{s}{s}-{s}{s}{s}", .{ iso[0..4], iso[5..7], iso[8..10], iso[11..13], iso[14..16], iso[17..19] });
    const p = try makePlan(r.io, a, s, h, .{ .now_s = r.now_s, .bundled = args.bundled });
    const text = try planText(a, s, &p);
    say(r, text);
    if (!writesAnything(&p)) {
        say(r, "\nNothing new to import.\n");
        return 0;
    }
    if (args.dry_run) {
        say(r, "\nA dry run: nothing written.\n");
        return 0;
    }
    if (!args.yes) {
        const ask = r.term.ask orelse {
            say(r, "\nNot a terminal: add --yes to import.\n");
            return 2;
        };
        const answer = ask(r.term.ctx, "\nImport? [y/N] ") orelse "";
        const w = std.mem.trim(u8, answer, " \t\r\n");
        if (!(std.ascii.eqlIgnoreCase(w, "y") or std.ascii.eqlIgnoreCase(w, "yes"))) {
            say(r, "Nothing imported.\n");
            return 0;
        }
    }
    const dir = try std.fs.path.join(a, &.{ paths.state, "imports", stamp });
    const done = try apply(r, paths, dir, &p, &store, text, iso);
    if (done.failed.len > 0) {
        say(r, try std.fmt.allocPrint(a, "\nImported in part: these weren't written: {s}. The report says what was, and how to undo it: {s}\n", .{ try std.mem.join(a, "; ", done.failed), done.report }));
        return 1;
    }
    say(r, try std.fmt.allocPrint(a, "\nImported. The report, with how to undo it: {s}\n", .{done.report}));
    return 0;
}

/// state/imports/hermes-entries: the hashes of memory entries imported once.
fn entriesPath(a: std.mem.Allocator, paths: @import("core.zig").Paths) ![]const u8 {
    return std.fs.path.join(a, &.{ paths.state, "imports", "hermes-entries" });
}

/// "mcp.ini can't be read (StreamTooLong)" when mcp.ini is there but
/// doesn't read as the import reads it; null when it reads or isn't there.
fn unreadable(io: Io, a: std.mem.Allocator, paths: @import("core.zig").Paths) ?[]const u8 {
    _ = Io.Dir.cwd().readFileAlloc(io, paths.mcp, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return std.fmt.allocPrint(a, "mcp.ini can't be read ({s})", .{@errorName(e)}) catch "mcp.ini can't be read",
    };
    return null;
}

fn say(r: Run, text: []const u8) void {
    r.term.print(r.term.ctx, text);
}

/// Whether the plan changes anything in harness.
fn writesAnything(p: *const Plan) bool {
    return p.memory.items.len > 0 or p.skills.items.len > 0 or p.mcp.items.len > 0;
}

/// harness's side as it is now: mcp.ini, its memory and its skills with
/// their hashes.
pub fn loadHarness(io: Io, a: std.mem.Allocator, paths: @import("core.zig").Paths, store: *memory.Store, stored: []const scrub.Secret) !Harness {
    const read = struct {
        fn f(i: Io, al: std.mem.Allocator, p: []const u8) []const u8 {
            return Io.Dir.cwd().readFileAlloc(i, p, al, .limited(1 << 20)) catch "";
        }
    }.f;
    var h: Harness = .{ .mcp_text = read(io, a, paths.mcp), .memory = store, .stored = stored };
    var imported: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, read(io, a, try entriesPath(a, paths)), "\r\n");
    while (lines.next()) |l| if (l.len == 64) try imported.append(a, l);
    h.imported = imported.items;
    var installed: std.ArrayList(Installed) = .empty;
    for (skills.list(a, io, paths.skills) catch &.{}) |sk| {
        const hash = skillsrc.hashFolder(io, a, try std.fs.path.join(a, &.{ paths.skills, sk.name })) catch continue;
        try installed.append(a, .{ .name = sk.name, .hash = try a.dupe(u8, &hash) });
    }
    // a folder harness can't list (no frontmatter) still takes its name
    if (Io.Dir.cwd().openDir(io, paths.skills, .{ .iterate = true })) |d_| {
        var d = d_;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory or e.name[0] == '.') continue;
            for (installed.items) |ins| {
                if (std.mem.eql(u8, ins.name, e.name)) break;
            } else try installed.append(a, .{ .name = try a.dupe(u8, e.name), .hash = "" });
        }
    } else |_| {}
    h.skills = installed.items;
    return h;
}

/// What an import wrote: its report, and what it couldn't write.
const Done = struct { report: []const u8, failed: []const []const u8 };

/// Writes the plan: mcp.ini (copied first), the memory items, the
/// skills, the log line and the report. A part that fails is listed and
/// the rest written; the report says which.
fn apply(r: Run, paths: @import("core.zig").Paths, dir: []const u8, p: *const Plan, store: *memory.Store, plan_text: []const u8, iso: []const u8) !Done {
    const a = r.a;
    const before = try std.fs.path.join(a, &.{ dir, "before" });
    try Io.Dir.cwd().createDirPath(r.io, before);
    var undo: std.ArrayList(u8) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;
    // mcp.ini copied as it was; one that can't be copied isn't changed
    var servers_ok = false;
    if (p.mcp.items.len > 0) servers: {
        var mcp_undo: []const u8 = "";
        copyBefore(r, before, dir, paths.mcp, "mcp.ini", &mcp_undo) catch |e| {
            try failed.append(a, try std.fmt.allocPrint(a, "mcp.ini (its copy couldn't be made: {s})", .{@errorName(e)}));
            break :servers;
        };
        writeChange(r, paths.mcp, p.mcp.items) catch |e| {
            try failed.append(a, try std.fmt.allocPrint(a, "mcp.ini ({s})", .{@errorName(e)}));
            break :servers;
        };
        try undo.appendSlice(a, mcp_undo);
        servers_ok = true;
    }
    // memory: the agent's words, dated back; each entry's
    // hash kept so a rerun never brings back one the owner forgot
    var ids: std.ArrayList([]const u8) = .empty;
    var hashes: std.ArrayList(u8) = .empty;
    var memory_failed: usize = 0;
    for (p.memory.items) |m| {
        const res = store.add(m.body, p.mention_s) catch |e| switch (e) {
            error.EmptyMemory => continue,
            else => {
                memory_failed += 1;
                continue;
            },
        };
        try hashes.print(a, "{s}\n", .{m.hash});
        if (res.merged) continue;
        store.stamp(res.id, .{ .by = .import, .outside = "hermes" }) catch {};
        try ids.append(a, try a.dupe(u8, res.id));
        try undo.print(a, "- harness memory forget {s}\n", .{res.id});
    }
    if (memory_failed > 0) try failed.append(a, try std.fmt.allocPrint(a, "{d} memory item{s}", .{ memory_failed, if (memory_failed == 1) "" else "s" }));
    if (hashes.items.len > 0) appendFile(r.io, a, try entriesPath(a, paths), hashes.items) catch |e| {
        try failed.append(a, try std.fmt.allocPrint(a, "state{s}imports{s}hermes-entries ({s}): a rerun may bring forgotten entries back", .{ std.fs.path.sep_str, std.fs.path.sep_str, @errorName(e) }));
    };
    // skills, each with its source line
    var skill_names: std.ArrayList([]const u8) = .empty;
    for (p.skills.items) |sk| {
        skillsrc.install(r.io, a, paths.skills, sk.name, sk.files) catch |e| switch (e) {
            error.Exists => continue,
            else => {
                try failed.append(a, try std.fmt.allocPrint(a, "skill {s} ({s})", .{ sk.name, @errorName(e) }));
                continue;
            },
        };
        try skill_names.append(a, sk.name);
        try undo.print(a, "- harness skill rm {s}\n", .{sk.name});
        skillsrc.putSource(r.io, a, paths.skills, .{ .name = sk.name, .source = sk.source, .pin = "-", .hash = &sk.hash, .time = iso, .upstream = sk.upstream }) catch |e| {
            try failed.append(a, try std.fmt.allocPrint(a, "skill {s}'s line in skills{s}.sources ({s})", .{ sk.name, std.fs.path.sep_str, @errorName(e) }));
        };
    }
    // the log: what kind of things and how many, no values
    logImport(r, paths, p, ids.items.len, skill_names.items.len, failed.items.len) catch |e| {
        try failed.append(a, try std.fmt.allocPrint(a, "the log line ({s})", .{@errorName(e)}));
    };
    // the report, always
    var rep: std.ArrayList(u8) = .empty;
    try rep.print(a, "# Imported from Hermes, {s}\n\n```\n{s}```\n\n", .{ iso, plan_text });
    for (failed.items) |f| try rep.print(a, "Not written: {s}\n", .{f});
    if (failed.items.len > 0) try rep.appendSlice(a, "\n");
    try rep.print(a, "New memory items: {s}\n", .{if (ids.items.len > 0) try std.mem.join(a, ", ", ids.items) else "none"});
    try rep.print(a, "New skills: {s}\n", .{if (skill_names.items.len > 0) try std.mem.join(a, ", ", skill_names.items) else "none"});
    try rep.print(a, "New MCP servers: {s}\n\n", .{if (p.server_names.items.len > 0 and servers_ok) try std.mem.join(a, ", ", p.server_names.items) else "none"});
    try rep.print(a, "## To undo it\n\nWith harness stopped:\n\n{s}", .{undo.items});
    const report = try std.fs.path.join(a, &.{ dir, "report.md" });
    try util.writeReplace(r.io, report, rep.items);
    return .{ .report = report, .failed = failed.items };
}

/// Copies a settings file into before/ and says how to put it back.
fn copyBefore(r: Run, before: []const u8, dir: []const u8, path: []const u8, name: []const u8, undo: *[]const u8) !void {
    const a = r.a;
    if (Io.Dir.cwd().readFileAlloc(r.io, path, a, .limited(1 << 20))) |old| {
        try util.writeReplace(r.io, try std.fs.path.join(a, &.{ before, name }), old);
        undo.* = try std.fmt.allocPrint(a, "- {s}: put back {s}{s}before{s}{s}\n", .{ name, dir, std.fs.path.sep_str, std.fs.path.sep_str, name });
    } else |e| switch (e) {
        error.FileNotFound => undo.* = try std.fmt.allocPrint(a, "- {s} didn't exist before: remove it\n", .{name}),
        else => return e,
    }
}

/// A settings file with `add` at its end.
fn writeChange(r: Run, path: []const u8, add: []const u8) !void {
    const old = Io.Dir.cwd().readFileAlloc(r.io, path, r.a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    try util.writeReplace(r.io, path, try std.fmt.allocPrint(r.a, "{s}{s}{s}", .{ old, if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "", add }));
}

/// `data` added at the end of a file (made when it isn't there).
fn appendFile(io: Io, a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const old = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    try util.writeReplace(io, path, try std.mem.concat(a, u8, &.{ old, data }));
}

fn logImport(r: Run, paths: @import("core.zig").Paths, p: *const Plan, memory_n: usize, skills_n: usize, failed_n: usize) !void {
    var log = try @import("log.zig").Log.open(r.gpa, r.io, paths.log);
    defer log.close();
    try log.setSecrets(r.stored);
    try log.write(.config, false, .{ .event = "import", .from = "hermes", .memory = memory_n, .skills = skills_n, .servers = p.server_names.items.len, .not_written = failed_n });
}

/// What `harness init` says when there is a Hermes setup to import, or null.
pub fn noticeFor(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    const home = hermes.locate(io, a, env, null, null) catch |e| switch (e) {
        error.NoProfile => blk: {
            const root = env.get("HERMES_HOME") orelse hermes.defaultRoot(a, env, builtin.os.tag) orelse return null;
            break :blk hermes.Home{ .root = root, .dir = root, .profile = "default" };
        },
        else => return null,
    };
    for ([_][]const u8{ "config.yaml", "memories", "SOUL.md", "cron", "skills" }) |n| {
        const p = std.fs.path.join(a, &.{ home.dir, n }) catch return null;
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| {
            return std.fmt.allocPrint(a, "Hermes is set up at {s}. To see what would come over: harness import hermes --dry-run", .{home.root}) catch null;
        } else |_| {}
    }
    return null;
}

/// `import hermes [--from DIR] [--profile NAME] [--dry-run] [--yes] [--bundled]`; null when the words don't read.
pub fn parseArgs(rest: []const []const u8) ?Args {
    if (rest.len == 0 or !std.mem.eql(u8, rest[0], "hermes")) return null;
    var out: Args = .{};
    var i: usize = 1;
    while (i < rest.len) : (i += 1) {
        const w = rest[i];
        if (std.mem.eql(u8, w, "--dry-run")) {
            out.dry_run = true;
        } else if (std.mem.eql(u8, w, "--yes")) {
            out.yes = true;
        } else if (std.mem.eql(u8, w, "--bundled")) {
            out.bundled = true;
        } else if (std.mem.eql(u8, w, "--from") or std.mem.eql(u8, w, "--profile")) {
            i += 1;
            if (i >= rest.len or rest[i].len == 0 or rest[i][0] == '-') return null;
            if (std.mem.eql(u8, w, "--from")) {
                if (out.from != null) return null;
                out.from = rest[i];
            } else {
                if (out.profile != null) return null;
                out.profile = rest[i];
            }
        } else return null;
    }
    return out;
}

// ---- tests ----

const t = std.testing;

fn contains(h: []const u8, n: []const u8) bool {
    return std.mem.indexOf(u8, h, n) != null;
}

/// 2026-11-24 12:00 UTC.
fn testNow() i64 {
    return util.daysFromCivil(2026, 11, 24) * 86400 + 12 * 3600;
}

/// The full fixture home and an empty memory.
pub const Tf = struct {
    f: hermes.Fixture,
    store: memory.Store,

    pub fn init(tf: *Tf, crlf: bool) !void {
        try tf.f.init();
        try tf.f.full(crlf);
        tf.store = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(tf.f.a(), &.{ tf.f.base, "harness-memory" }));
    }

    pub fn deinit(tf: *Tf) void {
        tf.store.deinit();
        tf.f.deinit();
    }

    pub fn setup(tf: *Tf) !hermes.Setup {
        return hermes.read(t.io, tf.f.a(), .{ .root = tf.f.root, .dir = tf.f.root, .profile = "default" });
    }

    pub fn plan(tf: *Tf, h: Harness, bundled: bool) !Plan {
        var hh = h;
        hh.memory = &tf.store;
        return makePlan(t.io, tf.f.a(), try tf.setup(), hh, .{ .now_s = testNow(), .bundled = bundled });
    }
};

test "entries_become_items_dated_60_days_back" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    try t.expectEqual(5, p.memory.items.len);
    try t.expectEqualStrings("Owner's server is at home.example.com.", p.memory.items[0].body);
    try t.expectEqualStrings("MEMORY.md", p.memory.items[0].from);
    try t.expect(contains(p.memory.items[2].body, "[secret:OPENROUTER_API_KEY]"));
    try t.expect(!contains(p.memory.items[2].body, "sk-fixture"));
    try t.expectEqualStrings("Lives in Kraków.", p.memory.items[3].body);
    try t.expectEqualStrings("USER.md", p.memory.items[3].from);
    try t.expectEqual(testNow() - back_days * 86400, p.mention_s);
    try t.expect(p.has(.will, "memory: Lives in Kraków. (USER.md)"));
}

test "a_long_entry_is_split_at_paragraphs_never_cut" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const para = struct {
        fn make(al: std.mem.Allocator, c: u8, n: usize) ![]u8 {
            const b = try al.alloc(u8, n);
            for (b, 0..) |*x, i| x.* = if (i % 50 == 49) ' ' else c;
            return b;
        }
    }.make;
    // three paragraphs of 1,500 bytes: one each
    const text = try std.mem.join(a, "\n\n", &.{ try para(a, 'a', 1500), try para(a, 'b', 1500), try para(a, 'c', 1500) });
    const parts = try splitParts(a, text, 2000);
    try t.expectEqual(3, parts.len);
    try t.expectEqualStrings(text, try std.mem.join(a, "\n\n", parts));
    // small paragraphs go together
    const small = try std.mem.join(a, "\n\n", &.{ try para(a, 'a', 600), try para(a, 'b', 600), try para(a, 'c', 1500) });
    const two = try splitParts(a, small, 2000);
    try t.expectEqual(2, two.len);
    try t.expectEqualStrings(small, try std.mem.join(a, "\n\n", two));
    // one paragraph over the cap: at its line breaks, then at spaces; nothing lost
    var lines: std.ArrayList(u8) = .empty;
    for (0..45) |_| {
        try lines.appendSlice(a, try para(a, 'x', 99));
        try lines.append(a, '\n');
    }
    const long = std.mem.trimEnd(u8, lines.items, "\n");
    const lp = try splitParts(a, long, 2000);
    for (lp) |x| try t.expect(x.len <= 2000);
    try t.expectEqualStrings(long, try std.mem.join(a, "\n", lp));
    const word = try a.alloc(u8, 4100);
    @memset(word, 'w');
    const wp = try splitParts(a, word, 2000);
    try t.expectEqual(3, wp.len);
    try t.expectEqualStrings(word, try std.mem.concat(a, u8, wp));
    // never inside a UTF-8 character
    const ls = try std.mem.concat(a, u8, &.{ try a.dupe(u8, word[0..1999]), "ł", "abc" });
    for (try splitParts(a, ls, 2000)) |x| try t.expect(std.unicode.utf8ValidateSlice(x));
}

test "entries_already_in_memory_are_already_there" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const kept = try tf.store.add("The owner lives in Kraków", testNow() - 86400);
    const p = try tf.plan(.{}, false);
    try t.expectEqual(4, p.memory.items.len);
    for (p.memory.items) |m| try t.expect(!contains(m.body, "Lives in Kraków"));
    try t.expect(p.has(.not, try std.fmt.allocPrint(tf.f.a(), "memory: Lives in Kraków. (USER.md): already in memory as {s}", .{kept.id})));
}

test "skills_are_flattened_renamed_and_filtered" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    var p = try tf.plan(.{ .skills = &.{.{ .name = "claw", .hash = "different" }} }, false);
    var names: std.ArrayList([]const u8) = .empty;
    for (p.skills.items) |sk| try names.append(tf.f.a(), sk.name);
    try t.expectEqualStrings("deploy-helper-v2,pdf-tools,edited-bundle", try std.mem.join(tf.f.a(), ",", names.items));
    const deploy = p.skills.items[0];
    try t.expectEqualStrings("hermes", deploy.source);
    for (deploy.files) |fl| if (std.mem.eql(u8, fl.rel, "SKILL.md")) try t.expect(contains(fl.data, "name: deploy-helper-v2\n"));
    try t.expect(p.has(.will, "skill deploy-helper-v2 (devops/deploy.helper_v2): renamed from deploy.helper_v2; Hermes's fields kept in it: platforms, required_environment_variables"));
    try t.expectEqualStrings("anthropics/skills/skills/pdf", p.skills.items[1].source);
    try t.expect(p.has(.will, "skill pdf-tools (docs/pdf-tools): from anthropics/skills/skills/pdf; harness skill update works on it"));
    try t.expect(p.has(.not, "skill claw (claw): a skill claw is in harness already"));
    try t.expect(p.has(.not, "skill noisy (noisy): disabled in Hermes; harness has no off switch for a skill"));
    try t.expect(p.has(.not, "skill big (big): SKILL.md is "));
    try t.expect(p.has(.not, "Hermes's own skills, never edited (1): arxiv (harness import hermes --bundled brings them)"));
    // the same skill already there; --bundled brings Hermes's own
    const claw_hash = blk: {
        const s = try tf.setup();
        for (s.skills) |sk| if (std.mem.eql(u8, sk.name, "claw")) break :blk try skillsrc.hashFolder(t.io, tf.f.a(), sk.folder);
        unreachable;
    };
    p = try tf.plan(.{ .skills = &.{.{ .name = "claw", .hash = &claw_hash }} }, true);
    try t.expect(p.has(.not, "skill claw (claw): already there"));
    try t.expect(p.has(.will, "skill arxiv (research/arxiv): one of Hermes's own"));
    // from a hub that isn't GitHub: no source to update from
    p = try tf.plan(.{}, false);
    try t.expect(p.has(.will, "skill claw (claw): from clawhub; harness can't update it"));
}

test "every_mcp_server_shape_maps" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{ .mcp_text = "[sleepy]\ncommand = other\n" }, false);
    const m = p.mcp.items;
    // tools Hermes hid: commented out until you have deny rules for them
    try t.expect(contains(m, "; [github]\n; command = npx -y @modelcontextprotocol/server-github\n; secret = GITHUB_PERSONAL_ACCESS_TOKEN:github_token\n; env = LOG_LEVEL=info\n"));
    try t.expect(p.has(.will, "server github (commented out: Hermes hid its tools delete_repository, *_admin_?; add a deny mcp github/TOOL * rule for each (README: The gate), then take out the ;)"));
    try t.expect(contains(m, "[files]\ncommand = /opt/mcp/files --root \"/home/me/My Documents\"\nsecret = FILES_SECRET:files_secret\n"));
    try t.expect(contains(m, "[linear]\nurl = https://mcp.linear.app/mcp\ntoken = linear_api_key\nheader = X-Workspace: acme\n"));
    try t.expect(contains(m, "[notion]\nurl = https://mcp.notion.com/mcp\nlogin = oauth\n"));
    try t.expect(contains(m, "; [weather]\n; url = https://weather.example.com/mcp\n"));
    try t.expect(!contains(m, "sk-fixture-weather"));
    try t.expect(p.has(.will, "server weather (commented out: it needs header X-API-Key, a secret, and mcp.ini has no secret header)"));
    try t.expect(p.has(.not, "server old-sse: it speaks SSE; harness speaks Streamable HTTP only"));
    try t.expect(p.has(.needs, "picky: Hermes offered only its tools read_*, search; harness offers all of them"));
    try t.expect(p.has(.not, "server sleepy: a server sleepy is in mcp.ini already"));
    try t.expect(p.has(.needs, "harness mcp login notion"));
    try t.expect(p.has(.needs, "harness secret add github_token"));
    try t.expect(p.has(.needs, "the value of GITHUB_TOKEN in Hermes's .env"));
    try t.expect(p.has(.needs, "harness secret add files_secret"));
    try t.expect(p.has(.needs, "mcp_servers.files.env.FILES_SECRET in Hermes's config.yaml"));
    try t.expect(p.has(.needs, "harness secret add linear_api_key"));
    // every section reads as mcp.ini
    _ = try mcp.parseConfig(tf.f.a(), m);
}

test "telegram_is_explained_not_moved" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, "Telegram bot: not moved; one bot can't serve two agents"));
    for (p.secrets.items) |sl| try t.expect(!std.mem.eql(u8, sl.name, "telegram"));
}

test "external_dirs_and_skill_config_are_listed" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, "skills in other folders Hermes read: ~/.agents/skills"));
    try t.expect(p.has(.not, "skill settings (skills.config): wiki.path = ~/wiki"));
}

test "other_hermes_parts_are_named_with_their_paths" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, try std.fmt.allocPrint(tf.f.a(), "conversations: {s} stays in Hermes", .{tf.f.path("state.db")})));
    try t.expect(p.has(.not, "external memory, honcho"));
    try t.expect(p.has(.not, ".env keys nothing here uses: OPENROUTER_API_KEY, WORK_GW_KEY, API_SERVER_URL (their values stay in Hermes)"));
}

test "what_isnt_imported_is_a_checklist" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    var p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, "3 scheduled jobs (cron/jobs.json): not imported; add them as schedules of triggers.ini yourself (README: Triggers)"));
    try t.expect(p.has(.not, "SOUL.md: not imported; to keep its words, put them in persona.md yourself (README: Persona)"));
    try t.expect(p.has(.not, "the model and providers (config.yaml): not imported; set [model] and [provider NAME] in config.ini yourself (README: Models and providers)"));
    try t.expect(p.has(.not, "4 deny patterns (approvals.deny): not imported; add them to rules as deny shell lines yourself (README: The gate)"));
    try t.expect(p.has(.not, "2 always-allowed commands (command_allowlist): not imported; harness asks for each until you add an allow rule (README: The gate)"));
    // nothing for them is asked: no secret line for a provider's key
    for (p.secrets.items) |sl| for ([_][]const u8{ "openrouter", "local-llm", "work-gw" }) |n| try t.expect(!std.mem.eql(u8, sl.name, n));
    // a jobs file that doesn't read is said so
    try tf.f.put("cron/jobs.json", "not json");
    p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, "scheduled jobs: cron/jobs.json doesn't read as Hermes writes it"));
}

test "a_value_fits_one_line_or_not" {
    for ([_][]const u8{ "plain line", "two words" }) |ok| try t.expect(fitsOneLine(ok));
    for ([_][]const u8{ "a ;b", "a #b", "a\tb ;", "two\nlines", " lead", "trail ", ";start", "#start", "" }) |bad| try t.expect(!fitsOneLine(bad));
}

test "the_plan_has_three_groups_in_order" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const s = try tf.setup();
    const p = try makePlan(t.io, tf.f.a(), s, .{ .memory = &tf.store }, .{ .now_s = testNow() });
    const text = try planText(tf.f.a(), s, &p);
    const will = std.mem.indexOf(u8, text, "\nWill import\n").?;
    const needs = std.mem.indexOf(u8, text, "\nNeeds you\n").?;
    const not = std.mem.indexOf(u8, text, "\nNot imported\n").?;
    try t.expect(will < needs and needs < not);
    try t.expect(contains(text, "5 memory items, 4 skills, 11 MCP servers (6 commented out)"));
    try t.expect(contains(text[not..], "\n  - 3 scheduled jobs (cron/jobs.json): not imported;"));
    for (hermes.Fixture.secrets) |v| try t.expect(!contains(text, v));
}

// ---- writing it: tests ----

/// What the command says and is answered, for the tests.
const Talk = struct {
    out: std.ArrayList(u8) = .empty,
    answer: ?[]const u8 = null,
    a: std.mem.Allocator,

    fn print(ctx: ?*anyopaque, text: []const u8) void {
        const tk: *Talk = @ptrCast(@alignCast(ctx.?));
        tk.out.appendSlice(tk.a, text) catch {};
    }

    fn ask(ctx: ?*anyopaque, question: []const u8) ?[]const u8 {
        const tk: *Talk = @ptrCast(@alignCast(ctx.?));
        tk.out.appendSlice(tk.a, question) catch {};
        return tk.answer;
    }

    fn term(tk: *Talk) Term {
        return .{ .ctx = tk, .print = print, .ask = if (tk.answer != null) ask else null };
    }
};

/// A harness home beside the fixture's Hermes home, and a run in it.
const Rx = struct {
    tf: Tf,
    home: []const u8,
    env: std.process.Environ.Map,
    talk: Talk,

    fn init(rx: *Rx, crlf: bool) !void {
        try rx.tf.init(crlf);
        const a = rx.tf.f.a();
        rx.home = try std.fs.path.join(a, &.{ rx.tf.f.base, "harness" });
        try @import("core.zig").initHome(t.io, a, rx.home);
        rx.env = std.process.Environ.Map.init(a);
        rx.talk = .{ .a = a };
    }

    fn deinit(rx: *Rx) void {
        rx.tf.deinit();
    }

    fn run(rx: *Rx, args: Args) !u8 {
        var x = args;
        if (x.from == null) x.from = rx.tf.f.root;
        return runImport(.{ .io = t.io, .gpa = t.allocator, .a = rx.tf.f.a(), .home = rx.home, .env = &rx.env, .term = rx.talk.term(), .now_s = testNow() }, x);
    }

    fn file(rx: *Rx, rel: []const u8) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, rel }), rx.tf.f.a(), .unlimited);
    }

    fn exists(rx: *Rx, rel: []const u8) bool {
        _ = Io.Dir.cwd().statFile(t.io, std.fs.path.join(rx.tf.f.a(), &.{ rx.home, rel }) catch return false, .{}) catch return false;
        return true;
    }

    /// The import's own folder (state/imports/hermes-…).
    fn importDir(rx: *Rx) ![]const u8 {
        const p = try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "state", "imports" });
        var d = try Io.Dir.cwd().openDir(t.io, p, .{ .iterate = true });
        defer d.close(t.io);
        var it = d.iterate();
        // the import's folder, not `hermes-entries` beside it (a file): a
        // listing's order differs between systems
        while (try it.next(t.io)) |e| if (e.kind == .directory and std.mem.startsWith(u8, e.name, "hermes-")) return std.fs.path.join(rx.tf.f.a(), &.{ "state", "imports", try rx.tf.f.a().dupe(u8, e.name) });
        return error.FileNotFound;
    }

    fn memoryCount(rx: *Rx) !usize {
        var s = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "memory" }));
        defer s.deinit();
        return s.items.items.len;
    }
};

/// Every file under `dir`, read whole into one text (to look for values in).
fn allText(a: std.mem.Allocator, dir: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var d = try Io.Dir.cwd().openDir(t.io, dir, .{ .iterate = true });
    defer d.close(t.io);
    var w = try d.walk(a);
    defer w.deinit();
    while (try w.next(t.io)) |e| {
        if (e.kind != .file) continue;
        const data = d.readFileAlloc(t.io, e.path, a, .unlimited) catch continue;
        try out.appendSlice(a, data);
    }
    return out.items;
}

test "import_writes_what_maps_and_leaves_a_report" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    // the rest is a checklist: these stay as they are
    var before: [3][]const u8 = undefined;
    for ([_][]const u8{ "triggers.ini", "rules", "config.ini" }, 0..) |n, i| before[i] = try rx.file(n);
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "Will import"));
    try t.expect(contains(try rx.file("mcp.ini"), "[linear]\n"));
    for ([_][]const u8{ "triggers.ini", "rules", "config.ini" }, 0..) |n, i| try t.expectEqualStrings(before[i], try rx.file(n));
    try t.expect(!rx.exists("persona.md"));
    try t.expect(contains(try rx.file("skills" ++ std.fs.path.sep_str ++ "deploy-helper-v2" ++ std.fs.path.sep_str ++ "SKILL.md"), "name: deploy-helper-v2\n"));
    try t.expect(rx.exists("skills" ++ std.fs.path.sep_str ++ "deploy-helper-v2" ++ std.fs.path.sep_str ++ "scripts" ++ std.fs.path.sep_str ++ "run.sh"));
    const sources = try rx.file("skills" ++ std.fs.path.sep_str ++ ".sources");
    try t.expect(contains(sources, "pdf-tools\tanthropics/skills/skills/pdf\t-\t"));
    try t.expect(contains(sources, "deploy-helper-v2\thermes\t-\t"));
    try t.expect(contains(sources, "\tdeploy.helper_v2\n"));
    try t.expectEqual(5, try rx.memoryCount());
    // the report
    const dir = try rx.importDir();
    const report = try rx.file(try std.fs.path.join(rx.tf.f.a(), &.{ dir, "report.md" }));
    try t.expect(contains(report, "harness memory forget "));
    try t.expect(contains(report, "harness skill rm deploy-helper-v2"));
    try t.expect(contains(report, "mcp.ini didn't exist before: remove it"));
    try t.expect(contains(rx.talk.out.items, "report.md"));
    const core_mod = @import("core.zig");
    try t.expect(try core_mod.settingsProblem(t.io, rx.tf.f.a(), try core_mod.Paths.init(rx.tf.f.a(), rx.home)) == null);
    // the log says it, counts only
    try t.expect(contains(try rx.file("log" ++ std.fs.path.sep_str ++ "actions.jsonl"), "\"event\":\"import\""));
}

test "running_it_again_adds_nothing_twice" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    const mcp_text = try rx.file("mcp.ini");
    const count = try rx.memoryCount();
    rx.talk.out = .empty;
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "Nothing new to import"));
    // and no folder for an import that didn't happen
    var d = try Io.Dir.cwd().openDir(t.io, try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "state", "imports" }), .{ .iterate = true });
    defer d.close(t.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |e| if (e.kind == .directory) {
        n += 1;
    };
    try t.expectEqual(1, n);
    try t.expectEqualStrings(mcp_text, try rx.file("mcp.ini"));
    try t.expectEqual(count, try rx.memoryCount());
}

test "the_import_refuses_while_harness_runs_but_dry_run_works" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    const core_mod = @import("core.zig");
    const held = try core_mod.takeLock(t.io, try core_mod.Paths.init(rx.tf.f.a(), rx.home));
    defer held.close(t.io);
    try t.expectEqual(1, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "harness is running on"));
    try t.expect(contains(rx.talk.out.items, "stop it first"));
    rx.talk.out = .empty;
    try t.expectEqual(0, try rx.run(.{ .dry_run = true }));
    try t.expect(contains(rx.talk.out.items, "Will import"));
    try t.expect(!rx.exists("mcp.ini"));
}

test "without_a_terminal_or_yes_it_exits_2" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    try t.expectEqual(2, try rx.run(.{}));
    try t.expect(contains(rx.talk.out.items, "add --yes"));
    try t.expect(!rx.exists("mcp.ini"));
    try t.expectEqual(0, try rx.memoryCount());
}

test "a_terminal_answer_of_no_writes_nothing" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    rx.talk.answer = "n";
    try t.expectEqual(0, try rx.run(.{}));
    try t.expect(contains(rx.talk.out.items, "Import? [y/N] "));
    try t.expect(contains(rx.talk.out.items, "Nothing imported."));
    try t.expect(!rx.exists("mcp.ini"));
    rx.talk.answer = "y";
    try t.expectEqual(0, try rx.run(.{}));
    try t.expect(rx.exists("mcp.ini"));
}

test "fifty_imported_entries_leave_the_owners_items_in_the_prompt" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    const a = rx.tf.f.a();
    var entries: std.ArrayList(u8) = .empty;
    for (0..50) |i| try entries.print(a, "{s}Fact number {d}: the {s} {d} likes item{d}zz.", .{ if (i > 0) "\n§\n" else "", i, "neighbour", i * 7, i });
    try rx.tf.f.put("memories/MEMORY.md", entries.items);
    try rx.tf.f.put("SOUL.md", "");
    // the owner's own items, touched in the last days
    var store = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ rx.home, "memory" }));
    const now = testNow();
    const owner = [_][]const u8{ "Dentist on Thursday at 14:00", "The boiler code is behind the door", "Anna's birthday is in March", "Prefers trains to planes", "The car is due for service" };
    var ids: std.ArrayList([]const u8) = .empty;
    for (owner, 0..) |o, i| {
        const r = try store.add(o, now - @as(i64, @intCast(i + 1)) * 86400);
        try store.touch(store.find(r.id).?, now - 3600);
        try ids.append(a, try a.dupe(u8, r.id));
    }
    store.deinit();
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    var after_store = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ rx.home, "memory" }));
    defer after_store.deinit();
    try t.expect(after_store.items.items.len >= 55);
    // the imported ones are dated back: with room for a few, the owner's
    // five stay in the prompt
    var room: usize = 0;
    for (owner) |o| room += o.len + 3;
    // past the cap, three quarters of it are for the items touched last
    room = room * 4 / 3 + 2;
    const shown = try after_store.inPrompt(a, room);
    try t.expectEqual(5, shown.items.len);
    for (shown.items) |it| {
        const mine = for (ids.items) |id| {
            if (std.mem.eql(u8, id, it.id)) break true;
        } else false;
        try t.expect(mine);
    }
}

test "a_profile_and_windows_line_endings_import" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    // the root's own setup is the default profile; the active one is work
    try rx.tf.f.put("active_profile", "work\r\n");
    try rx.tf.f.putCrlf("profiles/work/memories/MEMORY.md", "Works at the harbour.\n§\nBoss is Ewa.\n");
    try rx.tf.f.putCrlf("profiles/work/cron/jobs.json", "{\"jobs\": [{\"id\": \"w1\", \"name\": \"Shift\", \"prompt\": \"Check the rota\", \"schedule\": {\"kind\": \"cron\", \"expr\": \"0 6 * * 1-5\"}}]}\n");
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "(profile work)"));
    try t.expect(contains(rx.talk.out.items, "other Hermes profiles: default"));
    try t.expect(contains(rx.talk.out.items, "  - 1 scheduled job (cron/jobs.json): not imported;"));
    try t.expectEqual(2, try rx.memoryCount());
    try t.expect(!contains(try allText(rx.tf.f.a(), try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "memory" })), "\r"));
}

test "no_secret_value_reaches_any_file_output_or_log" {
    var rx: Rx = undefined;
    try rx.init(true);
    defer rx.deinit();
    try t.expectEqual(0, try rx.run(.{ .dry_run = true }));
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    const everything = try allText(rx.tf.f.a(), rx.home);
    for (hermes.Fixture.secrets) |v| {
        if (contains(everything, v) or contains(rx.talk.out.items, v)) {
            std.debug.print("found {s}\n", .{v});
            return error.TestUnexpectedResult;
        }
    }
    // the memory entry that held one says where it was
    try t.expect(contains(everything, "[secret:OPENROUTER_API_KEY]"));
}

test "an_mcp_ini_it_cant_read_stops_the_import_before_anything_is_written" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    // an mcp.ini over what is read (harness itself would refuse it): kept whole
    const big = try rx.tf.f.a().alloc(u8, (1 << 20) + 10);
    @memset(big, ';');
    big[big.len - 1] = '\n';
    const path = try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "mcp.ini" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = big });
    try t.expectEqual(1, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "mcp.ini can't be read"));
    try t.expectEqual(big.len, (try rx.file("mcp.ini")).len);
    try t.expectEqual(0, try rx.memoryCount());
}

test "mcp_secrets_in_command_url_and_env_never_reach_mcp_ini" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    const m = p.mcp.items;
    for ([_][]const u8{ "1b4e28ba-2fa1-11d2-883f-0016d3cca427", "exa-fixture-0009abcd", "hunter2pass" }) |v| try t.expect(!contains(m, v));
    // an argument that is a secret: commented out, the argument masked
    try t.expect(contains(m, "; [keyed]\n; command = keyed-mcp --key [secret]\n"));
    try t.expect(p.has(.will, "server keyed (commented out: its command line holds a secret (argument 2); harness gives a program secrets only as variables)"));
    // a url holding a .env value: commented out, the query masked, the key named
    try t.expect(contains(m, "; [exa]\n; url = https://mcp.exa.ai/mcp?exaApiKey=[secret]\n"));
    try t.expect(p.has(.will, "server exa (commented out: its url holds a secret (the value of EXA_API_KEY)"));
    try t.expect(p.has(.needs, "harness secret add exa_api_key"));
    try t.expect(!p.has(.not, "EXA_API_KEY"));
    // a password in a url, ${env:VAR}: stored secrets, never env =
    try t.expect(contains(m, "[db]\ncommand = db-mcp\nsecret = DATABASE_URL:database_url, MY_TOKEN:github_token\n"));
    try t.expect(p.has(.needs, "harness secret add database_url"));
    // include: [] offered no tool at all
    try t.expect(contains(m, "; [closed]\n"));
    try t.expect(p.has(.will, "server closed (commented out: Hermes offered none of its tools (include: []))"));
    _ = try mcp.parseConfig(tf.f.a(), m);
}

test "a_skill_holding_a_secret_is_not_imported" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    for (p.skills.items) |sk| try t.expect(!std.mem.eql(u8, sk.name, "leaky"));
    try t.expect(p.has(.needs, "skill leaky (leaky): references/setup.md holds the value of OPENROUTER_API_KEY, so it isn't imported; take the value out, then harness skill add the folder"));
    for (p.lines.items) |l| try t.expect(!contains(l.text, "sk-fixture-openrouter-0001"));
}

test "a_skill_file_name_harness_cant_write_is_listed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    try tf.f.put("skills/notes/SKILL.md", "---\nname: notes\ndescription: Notes.\n---\nx\n");
    try tf.f.put("skills/notes/notes:2024.md", "x\n");
    const p = try tf.plan(.{}, false);
    for (p.skills.items) |sk| try t.expect(!std.mem.eql(u8, sk.name, "notes"));
    try t.expect(p.has(.not, "skill notes (notes): its file notes:2024.md can't be written here"));
}

test "a_linked_skill_folder_is_listed_with_skill_add" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    try tf.f.tmp.dir.createDirPath(t.io, "elsewhere/shared");
    try tf.f.tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere/shared/SKILL.md", .data = "---\nname: shared\ndescription: Shared.\n---\nx\n" });
    const target = try tf.f.tmp.dir.realPathFileAlloc(t.io, "elsewhere/shared", tf.f.a());
    try tf.f.tmp.dir.symLink(t.io, target, "hermes/skills/shared", .{ .is_directory = true });
    const p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, try std.fmt.allocPrint(tf.f.a(), "skill folder shared is a link to {s}; to bring it over: harness skill add {s}", .{ target, target })));
}

test "a_failure_while_writing_is_reported_and_the_rest_written" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    // skills/ is a file: no skill can be installed
    const skills_dir = try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "skills" });
    try Io.Dir.cwd().deleteTree(t.io, skills_dir);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = skills_dir, .data = "not a folder" });
    try t.expectEqual(1, try rx.run(.{ .yes = true }));
    try t.expect(contains(rx.talk.out.items, "weren't written"));
    // the rest was written, and the report says what wasn't
    try t.expect(contains(try rx.file("mcp.ini"), "[linear]\n"));
    try t.expectEqual(5, try rx.memoryCount());
    const report = try rx.file(try std.fs.path.join(rx.tf.f.a(), &.{ try rx.importDir(), "report.md" }));
    try t.expect(contains(report, "Not written: skill deploy-helper-v2"));
    try t.expect(contains(try rx.file("log" ++ std.fs.path.sep_str ++ "actions.jsonl"), "\"event\":\"import\""));
}

test "skill_settings_that_hold_secrets_are_not_shown" {
    var tf: Tf = undefined;
    try tf.init(false);
    defer tf.deinit();
    const p = try tf.plan(.{}, false);
    try t.expect(p.has(.not, "skill settings (skills.config): api.token = (a secret, not shown)"));
    try t.expect(p.has(.not, "skill settings (skills.config): wiki.path = ~/wiki"));
}

test "a_rerun_doesnt_bring_back_forgotten_memory" {
    var rx: Rx = undefined;
    try rx.init(false);
    defer rx.deinit();
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    {
        var store = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(rx.tf.f.a(), &.{ rx.home, "memory" }));
        defer store.deinit();
        for (store.items.items) |it| if (contains(it.body, "Kraków")) {
            _ = try store.forget(it.id);
            break;
        };
    }
    try t.expectEqual(4, try rx.memoryCount());
    rx.talk.out = .empty;
    try t.expectEqual(0, try rx.run(.{ .yes = true }));
    try t.expectEqual(4, try rx.memoryCount());
    try t.expect(contains(rx.talk.out.items, "memory: 5 entries imported before are skipped"));
}
