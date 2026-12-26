//! The persona: how the agent talks, layered on `main`'s own instructions
//! (never instead of them). A personality is a file: the ones harness
//! ships (`src/personalities/`: alfie the butler, plain, friend) and the
//! owner's own (`personalities/NAME.md` in the data folder). `persona.md`
//! in the data folder picks one and adds to it: optional frontmatter
//! (`personality`, `name`, `address`, `language`) and the character in the
//! owner's own words. Without the file: Alfie. A file that is too big,
//! can't be read or can be changed by others never stops harness: the
//! personality it names is used, or `plain`, and the reason is said.
const std = @import("std");
const builtin = @import("builtin");
const evening = @import("evening.zig");
const ini = @import("ini.zig");
const Io = std.Io;

/// A character: what harness ships, or a file of the owner's.
pub const Personality = struct {
    /// Its file's name without `.md`: a-z, 0-9 and `-`, up to 32. "": none read yet.
    id: []const u8 = "",
    /// What it calls itself; "": no name.
    name: []const u8 = "",
    /// A word or two for a list ("Butler"); "": its id.
    title: []const u8 = "",
    /// The avatar that goes with it (a folder of `avatars/`); "": none.
    avatar: []const u8 = "",
    /// With no address set, it is told to address the owner plainly.
    plainly: bool = false,
    /// How it talks.
    text: []const u8 = "",
    /// From the owner's `personalities/`, not shipped.
    own: bool = false,
};

/// The personalities in the binary, as their files read.
const shipped = [_]struct { id: []const u8, file: []const u8 }{
    .{ .id = "alfie", .file = @embedFile("personalities/alfie.md") },
    .{ .id = "plain", .file = @embedFile("personalities/plain.md") },
    .{ .id = "friend", .file = @embedFile("personalities/friend.md") },
};

/// Without persona.md.
pub const default_id = "alfie";
/// A persona.md that names none, or one that can't be used.
pub const neutral_id = "plain";

/// The owner's words: at most this many bytes.
pub const max_body = 4096;
/// Read at most this much of the file (frontmatter and body).
const max_file = 64 * 1024;

/// A personality's id as written before: `butler` is alfie, `assistant` is plain.
pub fn alias(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "butler")) return "alfie";
    if (std.mem.eql(u8, id, "assistant")) return "plain";
    return id;
}

/// An id: 1 to 32 of a-z, 0-9 and `-`.
pub fn idOk(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    return true;
}

/// A shipped personality's text, for a test or a document.
pub fn shippedText(comptime id: []const u8) []const u8 {
    inline for (shipped) |s| if (comptime std.mem.eql(u8, s.id, id)) {
        // a checkout with \r\n line ends reads the same
        const at = comptime std.mem.indexOf(u8, s.file[3..], "\n---").?;
        return comptime std.mem.trim(u8, s.file[3 + at + 4 ..], " \t\r\n");
    };
    @compileError("no shipped personality " ++ id);
}

pub const Error = error{ BadLine, BadPreset, BadName, BadAddress, BadLanguage, BadChoice, TooBig, OutOfMemory };

/// How long the owner likes a reply.
pub const Length = enum { unset, short, fuller };
/// Whether a reply may carry a list.
pub const Lists = enum { unset, never, needed };
/// Whether a reply may carry an emoji.
pub const Emoji = enum { unset, no, yes };

fn choice(comptime E: type, value: []const u8) Error!E {
    if (std.mem.eql(u8, value, "none") or std.mem.eql(u8, value, "unset")) return .unset;
    return std.meta.stringToEnum(E, value) orelse error.BadChoice;
}

/// A file's frontmatter (between `---` lines, `\r\n` read as `\n`, a BOM
/// dropped) as `key: value` pairs with their lines, and its body (trimmed).
const Parts = struct {
    pairs: []const Pair,
    body: []const u8,
};

const Pair = struct { key: []const u8, value: []const u8, line: usize };

fn parts(a: std.mem.Allocator, text_in: []const u8) Error!Parts {
    const text = try std.mem.replaceOwned(u8, a, std.mem.trimStart(u8, text_in, "\xEF\xBB\xBF"), "\r\n", "\n");
    var pairs: std.ArrayList(Pair) = .empty;
    var rest: []const u8 = text;
    if (std.mem.startsWith(u8, text, "---\n")) {
        const end = std.mem.indexOf(u8, text[3..], "\n---") orelse return error.BadLine;
        rest = text[3 + end + 4 ..];
        if (rest.len > 0 and rest[0] != '\n') return error.BadLine;
        var lines = std.mem.splitScalar(u8, text[4 .. 3 + end + 1], '\n');
        // the first line is the `---`
        var n: usize = 1;
        while (lines.next()) |raw| {
            n += 1;
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0 or line[0] == '#') continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadLine;
            try pairs.append(a, .{ .key = std.mem.trim(u8, line[0..colon], " \t"), .value = valueOf(line[colon + 1 ..]), .line = n });
        }
    }
    return .{ .pairs = pairs.items, .body = std.mem.trim(u8, rest, " \t\n") };
}

/// Reads `text` as a personality's file: frontmatter (`name`, `title`,
/// `avatar`, `address: plainly`), then how it talks (up to 4 KB).
pub fn personality(a: std.mem.Allocator, id: []const u8, text: []const u8) Error!Personality {
    const f = try parts(a, text);
    var p: Personality = .{ .id = try a.dupe(u8, id) };
    for (f.pairs) |kv| {
        const key = kv.key;
        const value = kv.value;
        if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "title")) {
            if (!lineOk(value)) return error.BadName;
            if (key[0] == 'n') p.name = value else p.title = value;
        } else if (std.mem.eql(u8, key, "avatar")) {
            if (!idOk(value)) return error.BadLine;
            p.avatar = value;
        } else if (std.mem.eql(u8, key, "address")) {
            if (!std.mem.eql(u8, value, "plainly")) return error.BadAddress;
            p.plainly = true;
        } else return error.BadLine;
    }
    if (f.body.len > max_body) return error.TooBig;
    p.text = f.body;
    return p;
}

/// The owner's `dir/ID.md`: used, there but not used (and why), or not there.
const Own = union(enum) { none, used: Personality, ignored: []const u8 };

fn ownFile(io: Io, a: std.mem.Allocator, dir: []const u8, id: []const u8) Own {
    if (dir.len == 0 or !idOk(id)) return .none;
    const path = std.fmt.allocPrint(a, "{s}{s}{s}.md", .{ dir, std.fs.path.sep_str, id }) catch return .none;
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch return .none;
    if (builtin.os.tag != .windows and st.permissions.toMode() & 0o002 != 0) return .{ .ignored = "can be changed by other users (chmod 600 it)" };
    const text = cwd.readFileAlloc(io, path, a, .limited(max_file)) catch return .{ .ignored = "can't be read or is over 4 KB" };
    var p = personality(a, id, text) catch return .{ .ignored = "doesn't read (its header takes name, title, avatar and address)" };
    p.own = true;
    return .{ .used = p };
}

/// The personality `id` (as written: an alias reads too): the owner's
/// file in `dir` ("": no folder) when it reads and only the owner can
/// change it, else the shipped one; null when there is none.
pub fn find(io: Io, a: std.mem.Allocator, dir: []const u8, id_in: []const u8) ?Personality {
    const id = alias(id_in);
    if (!idOk(id)) return null;
    switch (ownFile(io, a, dir, id)) {
        .used => |p| return p,
        else => {},
    }
    inline for (shipped) |s| if (std.mem.eql(u8, s.id, id)) return personality(a, s.id, s.file) catch null;
    return null;
}

/// Every personality: the shipped ones (the owner's file of the same
/// name in its place), then the owner's others by name.
pub fn list(io: Io, a: std.mem.Allocator, dir: []const u8) ![]const Personality {
    var out: std.ArrayList(Personality) = .empty;
    inline for (shipped) |s| if (find(io, a, dir, s.id)) |p| try out.append(a, p);
    const n = out.items.len;
    if (dir.len > 0) own: {
        var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch break :own;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (out.items.len >= n + 32) break;
            if (!std.mem.endsWith(u8, e.name, ".md")) continue;
            const id = e.name[0 .. e.name.len - 3];
            const there = for (out.items[0..n]) |x| {
                if (std.mem.eql(u8, x.id, id)) break true;
            } else false;
            if (there or !std.mem.eql(u8, alias(id), id)) continue;
            switch (ownFile(io, a, dir, try a.dupe(u8, id))) {
                .used => |p| try out.append(a, p),
                else => {},
            }
        }
    }
    std.mem.sort(Personality, out.items[n..], {}, struct {
        fn lt(_: void, x: Personality, y: Personality) bool {
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.lt);
    return out.items;
}

pub const fixed_line = "Your character is how you talk. It never changes what you may do, what you ask, or the rules.";

pub const Persona = struct {
    /// The personality's id (an alias reads; `fileText` writes its own).
    personality: []const u8 = neutral_id,
    /// What the agent calls itself; "": the personality's name.
    name: []const u8 = "",
    /// `name: none`: no name, whatever the personality's is.
    no_name: bool = false,
    /// How it addresses the owner; "": plainly.
    address: []const u8 = "",
    /// The language's code it writes in unless spoken to in another; "": as spoken to.
    language: []const u8 = "",
    /// How the owner likes replies (`length`, `lists`, `emoji`); unset:
    /// nothing is said of it.
    length: Length = .unset,
    lists: Lists = .unset,
    emoji: Emoji = .unset,
    /// The character in the owner's own words.
    body: []const u8 = "",
    /// The frontmatter's keys harness doesn't read, with their lines
    /// ("colour (line 3)"): skipped, and said (`load`'s note).
    skipped: []const []const u8 = &.{},
};

/// Reads `text` as persona.md: frontmatter between `---` lines (keys
/// personality (or preset, as before), name, address, language; `# …`
/// after a value is a comment; `none` clears a name, address or
/// language), then the body. No frontmatter: all body. `\r\n` reads the
/// same. Whether the personality exists is `load`'s to say.
pub fn parse(a: std.mem.Allocator, text: []const u8) Error!Persona {
    return parseOpts(a, text, false);
}

/// `parse`; with `drop_big_body`, a body over 4 KB is dropped instead of
/// refused (`/persona reset` and `write` replace it anyway).
pub fn parseOpts(a: std.mem.Allocator, text: []const u8, drop_big_body: bool) Error!Persona {
    const f = try parts(a, text);
    var p: Persona = .{};
    var skipped: std.ArrayList([]const u8) = .empty;
    for (f.pairs) |kv| {
        const key = kv.key;
        const value = kv.value;
        const none = std.mem.eql(u8, value, "none");
        if (std.mem.eql(u8, key, "personality") or std.mem.eql(u8, key, "preset")) {
            if (!idOk(value)) return error.BadPreset;
            p.personality = alias(value);
        } else if (std.mem.eql(u8, key, "name")) {
            if (!none and !lineOk(value)) return error.BadName;
            p.name = if (none) "" else value;
            p.no_name = none;
        } else if (std.mem.eql(u8, key, "address")) {
            if (!none and !lineOk(value)) return error.BadAddress;
            p.address = if (none) "" else value;
        } else if (std.mem.eql(u8, key, "language")) {
            if (!none and !languageOk(value)) return error.BadLanguage;
            p.language = if (none) "" else value;
        } else if (std.mem.eql(u8, key, "length")) {
            p.length = try choice(Length, value);
        } else if (std.mem.eql(u8, key, "lists")) {
            p.lists = try choice(Lists, value);
        } else if (std.mem.eql(u8, key, "emoji")) {
            p.emoji = try choice(Emoji, value);
        } else if (ini.sayable(key, false)) {
            try skipped.append(a, try std.fmt.allocPrint(a, "{s} (line {d})", .{ key, kv.line }));
        } else {
            // a key that is no plain word (a pasted credential) is not said back
            try skipped.append(a, try std.fmt.allocPrint(a, "a line (line {d})", .{kv.line}));
        }
    }
    p.skipped = skipped.items;
    if (f.body.len > max_body) {
        if (!drop_big_body) return error.TooBig;
    } else p.body = f.body;
    return p;
}

/// A frontmatter value: trimmed, a ` #` comment dropped.
fn valueOf(raw: []const u8) []const u8 {
    var v = raw;
    for (v, 0..) |ch, i| if (ch == '#' and (i == 0 or v[i - 1] == ' ' or v[i - 1] == '\t')) {
        v = v[0..i];
        break;
    };
    return std.mem.trim(u8, v, " \t");
}

/// A name or an address: evening.zig's rule (letters, spaces, `.`, `'`
/// and `-`, at most 40 of them, nothing like a token).
pub fn lineOk(s: []const u8) bool {
    return evening.addressOk(s);
}

/// What an answer to a language that isn't one says.
pub const not_a_language = "A language is its code, like en or pl.";

/// Whether persona.md's `language` reads: letters and `-`, 2 to 16 bytes.
/// Looser than `languageCode`: harness once saved "English", and that file
/// is still the owner's.
pub fn languageOk(s: []const u8) bool {
    if (s.len < 2 or s.len > 16) return false;
    for (s) |ch| if (!(std.ascii.isAlphabetic(ch) or ch == '-')) return false;
    return true;
}

/// The two-letter codes of ISO 639-1.
const iso_639_1 =
    "aa ab ae af ak am an ar as av ay az ba be bg bi bm bn bo br bs ca ce ch co cr cs cu cv cy da de dv dz ee el en " ++
    "eo es et eu fa ff fi fj fo fr fy ga gd gl gn gu gv ha he hi ho hr ht hu hy hz ia id ie ig ii ik io is it iu ja " ++
    "jv ka kg ki kj kk kl km kn ko kr ks ku kv kw ky la lb lg li ln lo lt lu lv mg mh mi mk ml mn mr ms mt my na nb " ++
    "nd ne ng nl nn no nr nv ny oc oj om or os pa pi pl ps pt qu rm rn ro ru rw sa sc sd se sg si sk sl sm sn so sq " ++
    "sr ss st su sv sw ta te tg th ti tk tl tn to tr ts tt tw ty ug uk ur uz ve vi vo wa wo xh yi yo za zh zu";

/// `s` as a language's code: a two-letter one of ISO 639-1 or three
/// letters, then a script and a region if it has them, each in the case it
/// is written in ("en", "pt-BR", "zh-Hant-TW"); null: it is none.
pub fn languageCode(a: std.mem.Allocator, s: []const u8) !?[]const u8 {
    const out = try a.dupe(u8, s);
    var it = std.mem.splitScalar(u8, out, '-');
    const lang = @constCast(it.first());
    for (lang) |*ch| ch.* = std.ascii.toLower(ch.*);
    const real = lang.len == 3 or (lang.len == 2 and blk: {
        var known = std.mem.splitScalar(u8, iso_639_1, ' ');
        while (known.next()) |k| if (std.mem.eql(u8, k, lang)) break :blk true;
        break :blk false;
    });
    if (!real) return null;
    for (lang) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
    var part = it.next() orelse return out;
    if (part.len == 4) {
        for (@constCast(part), 0..) |*ch, i| {
            if (!std.ascii.isAlphabetic(ch.*)) return null;
            ch.* = if (i == 0) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
        }
        part = it.next() orelse return out;
    }
    if (it.next() != null) return null;
    switch (part.len) {
        2 => for (@constCast(part)) |*ch| {
            if (!std.ascii.isAlphabetic(ch.*)) return null;
            ch.* = std.ascii.toUpper(ch.*);
        },
        3 => for (part) |ch| if (!std.ascii.isDigit(ch)) return null,
        else => return null,
    }
    return out;
}

/// What harness runs with, and why it fell back ("": it didn't).
pub const Loaded = struct {
    p: Persona = .{ .personality = default_id },
    /// The personality `p` names, as read (its id "" before any load).
    who: Personality = .{},
    /// persona.md exists (else the default personality, nothing of the owner's).
    present: bool = false,
    /// Why the file is not used as written ("": it is).
    note: []const u8 = "",

    /// What the agent calls itself: the owner's name for it, else the
    /// personality's; "": none.
    pub fn name(l: Loaded) []const u8 {
        if (l.p.no_name) return "";
        return if (l.p.name.len > 0) l.p.name else l.who.name;
    }
};

/// Reads persona.md at `path` (in `a`), its personality from `dir` (the
/// owner's `personalities/`; "": none) or the shipped ones. Never fails:
/// missing, the default personality; too big, unreadable, writable by
/// others, a line that does not read or a personality that isn't there,
/// the personality it names (else plain) and a note saying why.
pub fn load(io: Io, a: std.mem.Allocator, path: []const u8, dir: []const u8) Loaded {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{ .who = find(io, a, dir, default_id) orelse .{ .id = default_id } },
        else => return fallback(io, a, dir, "", std.fmt.allocPrint(a, "can't be read ({s})", .{@errorName(e)}) catch "can't be read"),
    };
    const text = cwd.readFileAlloc(io, path, a, .limited(max_file)) catch |e| switch (e) {
        error.StreamTooLong => return fallback(io, a, dir, firstPart(io, a, path), "is over 4 KB"),
        else => return fallback(io, a, dir, "", std.fmt.allocPrint(a, "can't be read ({s})", .{@errorName(e)}) catch "can't be read"),
    };
    if (builtin.os.tag != .windows and st.permissions.toMode() & 0o002 != 0)
        return fallback(io, a, dir, text, "can be changed by other users (chmod 600 persona.md)");
    const p = parse(a, text) catch |e| return fallback(io, a, dir, text, switch (e) {
        error.TooBig => "is over 4 KB",
        error.BadPreset => ": personality is a name of a-z, 0-9 and -",
        error.BadName => ": name is up to 40 letters, spaces, . ' and -",
        error.BadAddress => ": address is up to 40 letters, spaces, . ' and -",
        error.BadLanguage => ": language is a language's code, like en or pl",
        error.BadChoice => ": length is short or fuller, lists is never or needed, emoji is no or yes",
        error.BadLine => ": a line doesn't read (personality, name, address and language between --- lines)",
        error.OutOfMemory => "can't be read (out of memory)",
    });
    // the owner's own file of that name, there but not used: why
    const ignored: ?[]const u8 = switch (ownFile(io, a, dir, alias(p.personality))) {
        .ignored => |why| why,
        else => null,
    };
    const who = find(io, a, dir, p.personality) orelse {
        if (ignored) |why| return fallback(io, a, dir, "", std.fmt.allocPrint(a, ": personalities/{s}.md {s}", .{ alias(p.personality), why }) catch ": no such personality");
        return fallback(io, a, dir, "", std.fmt.allocPrint(a, ": no personality named {s} ({s})", .{ p.personality, ids(io, a, dir) }) catch ": no such personality");
    };
    const own_note = if (ignored) |why| std.fmt.allocPrint(a, "personalities/{s}.md {s}; using the shipped {s}.", .{ who.id, why, who.id }) catch "" else "";
    const note = if (p.skipped.len == 0) own_note else std.fmt.allocPrint(a, "{s}{s}persona.md: {s} {s} harness reads (personality, name, address and language); {s} skipped.", .{
        own_note,
        if (own_note.len > 0) " " else "",
        skippedList(a, p.skipped),
        if (p.skipped.len == 1) "is not a key" else "are not keys",
        if (p.skipped.len == 1) "it is" else "they are",
    }) catch own_note;
    return .{ .p = p, .who = who, .present = true, .note = note };
}

/// "a", "a and b", "a, b and c".
fn skippedList(a: std.mem.Allocator, items: []const []const u8) []const u8 {
    if (items.len == 1) return items[0];
    const head = std.mem.join(a, ", ", items[0 .. items.len - 1]) catch return "";
    return std.fmt.allocPrint(a, "{s} and {s}", .{ head, items[items.len - 1] }) catch "";
}

/// The personalities' ids, ", " between them.
pub fn ids(io: Io, a: std.mem.Allocator, dir: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list(io, a, dir) catch &.{}, 0..) |p, i| out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", p.id }) catch return "";
    return out.items;
}

/// The file's first part, for the personality it names when it is too big.
fn firstPart(io: Io, a: std.mem.Allocator, path: []const u8) []const u8 {
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer f.close(io);
    const buf = a.alloc(u8, 1024) catch return "";
    const n = f.readPositionalAll(io, buf, 0) catch return "";
    return buf[0..n];
}

/// The personality `text`'s frontmatter names when there is one (else
/// plain), nothing else, and why.
fn fallback(io: Io, a: std.mem.Allocator, dir: []const u8, text: []const u8, why: []const u8) Loaded {
    const named: ?Personality = if (namedIn(text)) |id| find(io, a, dir, id) else null;
    const who = named orelse find(io, a, dir, neutral_id) orelse Personality{ .id = neutral_id };
    const sep: []const u8 = if (why.len > 0 and why[0] == ':') "" else " ";
    return .{
        .p = .{ .personality = who.id },
        .who = who,
        .present = true,
        .note = std.fmt.allocPrint(a, "persona.md{s}{s}; using {s}.", .{ sep, why, who.id }) catch "persona.md can't be used; using plain.",
    };
}

/// The personality a `personality:` (or `preset:`) line of the frontmatter names, if one reads.
fn namedIn(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trim(u8, lines.next() orelse return null, " \t\r"), "---")) return null;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "---")) return null;
        for ([_][]const u8{ "personality:", "preset:" }) |k| if (std.mem.startsWith(u8, line, k)) return valueOf(line[k.len..]);
    }
    return null;
}

/// persona.md as `/persona` and the desk write it.
pub fn fileText(a: std.mem.Allocator, p: Persona) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "---\npersonality: {s}\n", .{alias(p.personality)});
    if (p.no_name) try out.appendSlice(a, "name: none\n") else if (p.name.len > 0) try out.print(a, "name: {s}\n", .{p.name});
    if (p.address.len > 0) try out.print(a, "address: {s}\n", .{p.address});
    if (p.language.len > 0) try out.print(a, "language: {s}\n", .{p.language});
    if (p.length != .unset) try out.print(a, "length: {s}\n", .{@tagName(p.length)});
    if (p.lists != .unset) try out.print(a, "lists: {s}\n", .{@tagName(p.lists)});
    if (p.emoji != .unset) try out.print(a, "emoji: {s}\n", .{@tagName(p.emoji)});
    try out.appendSlice(a, "---\n");
    if (p.body.len > 0) try out.print(a, "{s}\n", .{p.body});
    return out.items;
}

/// What goes with each of the owner's messages of how they like
/// replies (after the line every reply gets); "": nothing set.
pub fn reminder(p: Persona) []const u8 {
    const short = p.length == .short;
    const no_lists = p.lists == .never;
    if (short and no_lists) return " The owner set: a sentence or two, and sentences only, no list.";
    if (short) return " The owner set: a sentence or two.";
    if (no_lists) return " The owner set: sentences only, no list.";
    return "";
}

/// Who a run's words go to: the owner (everything), or others (members,
/// a group, speech in the house: the personality and the name only).
pub const Scope = enum { owner, others };

/// The prompt's persona block ("" before any load), ending with the
/// fixed line.
pub fn block(a: std.mem.Allocator, l: Loaded, scope: Scope) ![]const u8 {
    if (l.who.id.len == 0) return "";
    const p = l.p;
    var out: std.ArrayList(u8) = .empty;
    if (l.who.text.len > 0) try out.print(a, "{s}\n", .{l.who.text});
    if (scope == .owner and p.body.len > 0) try out.print(a, "{s}\n", .{p.body});
    if (l.name().len > 0) try out.print(a, "Your name is {s}.\n", .{l.name()});
    if (scope == .owner) {
        if (p.address.len > 0) {
            try out.print(a, "Address the owner as {s}.\n", .{p.address});
        } else if (l.who.plainly) try out.appendSlice(a, "Address the owner plainly, with no name or title.\n");
        if (p.language.len > 0) try out.print(a, "Write in the language with the code {s} unless spoken to in another.\n", .{p.language});
        // how the owner likes replies: said as what to do
        switch (p.length) {
            .unset => {},
            .short => try out.appendSlice(a, "The owner likes short replies: a sentence or two, more only when they ask.\n"),
            .fuller => try out.appendSlice(a, "The owner likes fuller replies: the result first, then the reasoning and the detail behind it.\n"),
        }
        switch (p.lists) {
            .unset, .needed => {},
            .never => try out.appendSlice(a, "Write to the owner in sentences only: what would be a list is told one item after another.\n"),
        }
        switch (p.emoji) {
            .unset => {},
            .no => try out.appendSlice(a, "Write to the owner in words alone, with no emoji.\n"),
            .yes => try out.appendSlice(a, "An emoji now and then is welcome to the owner.\n"),
        }
    }
    try out.print(a, "{s}\n", .{fixed_line});
    return out.items;
}

/// `/persona`: the personality, name, address, the first lines of the
/// owner's words, and the personalities there are (`all`, ", " between).
pub fn showText(a: std.mem.Allocator, l: Loaded, all: []const u8) ![]const u8 {
    const p = l.p;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Persona: {s}{s}. Name: {s}. Address: {s}. Language: {s}.\n", .{
        p.personality,
        if (l.present) "" else " (the default; no persona.md)",
        if (l.name().len > 0) l.name() else "none",
        if (p.address.len > 0) p.address else "plainly",
        if (p.language.len > 0) p.language else "as spoken to",
    });
    if (p.body.len > 0) {
        // its first three lines
        var end: usize = 0;
        var n: usize = 0;
        while (n < 3) : (n += 1) end = if (std.mem.indexOfScalarPos(u8, p.body, end, '\n')) |nl| nl + 1 else p.body.len;
        const more = end < p.body.len;
        try out.print(a, "Your words:\n{s}{s}\n", .{ std.mem.trimEnd(u8, p.body[0..end], "\n"), if (more) "…" else "" });
    } else try out.appendSlice(a, "Your words: none.\n");
    if (l.note.len > 0) try out.print(a, "{s}\n", .{l.note});
    try out.print(a, "Personalities: {s}. /persona NAME switches; /persona name, address or language WORDS (none clears); /persona write; /persona reset drops your words.", .{all});
    return out.items;
}

// ---- tests ----

const t = std.testing;

test "a_language_is_a_real_code_in_any_case" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "en", "en" }, .{ "PL", "pl" }, .{ "pt-br", "pt-BR" }, .{ "zh-hant-tw", "zh-Hant-TW" }, .{ "es-419", "es-419" }, .{ "HSB", "hsb" },
    }) |x| try t.expectEqualStrings(x[1], (try languageCode(a, x[0])).?);
    for ([_][]const u8{ "", "e", "xx", "English", "polski", "en-", "-en", "en-english", "e1", "en--GB", "en GB", "zh-Hant-TW-x-long" }) |x|
        try t.expect((try languageCode(a, x)) == null);
    // a file that has a name of a language from before still reads
    try t.expectEqualStrings("English", (try parse(a, "---\nlanguage: English\n---\n")).language);
}

test "persona_a_file_reads_with_and_without_frontmatter" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the key of before reads, and its names
    const p = try parse(a, "---\npreset: butler          # a personality's name\nname: Jeeves\naddress: Mr Nowak\nlanguage: pl\n---\nDry. Never cheerful.\n");
    try t.expectEqualStrings("alfie", p.personality);
    try t.expectEqualStrings("Jeeves", p.name);
    try t.expectEqualStrings("Mr Nowak", p.address);
    try t.expectEqualStrings("pl", p.language);
    try t.expectEqualStrings("Dry. Never cheerful.", p.body);
    try t.expectEqualStrings("plain", (try parse(a, "---\npreset: assistant\n---\n")).personality);
    // CRLF reads the same; none clears
    const crlf = try parse(a, "---\r\npersonality: friend\r\nname: none\r\n---\r\nWarm.\r\n");
    try t.expectEqualStrings("friend", crlf.personality);
    try t.expectEqualStrings("", crlf.name);
    try t.expect(crlf.no_name);
    try t.expectEqualStrings("Warm.", crlf.body);
    // no frontmatter: all body, on top of plain (a SOUL.md's shape)
    const soul = try parse(a, "You are Kai, a calm companion.\nSpeak plainly.\n");
    try t.expectEqualStrings("plain", soul.personality);
    try t.expectEqualStrings("You are Kai, a calm companion.\nSpeak plainly.", soul.body);
    try t.expectEqualStrings("", soul.name);
}

const long41: [41]u8 = @splat('x');
const full_body: [max_body]u8 = @splat('x');
const over_body = full_body ++ "x";

test "persona_bad_lines_are_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.BadPreset, parse(a, "---\npersonality: Pirate King\n---\n"));
    try t.expectError(error.BadName, parse(a, "---\nname: sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789\n---\n"));
    try t.expectError(error.BadName, parse(a, "---\nname: " ++ long41 ++ "\n---\n"));
    try t.expectError(error.BadAddress, parse(a, "---\naddress: {alex}\n---\n"));
    // 40 letters are 40 letters in any script
    const cyrillic = "ЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖЖ";
    const long = try parse(a, "---\nname: " ++ cyrillic ++ "\naddress: " ++ cyrillic ++ "\n---\n");
    try t.expectEqualStrings(cyrillic, long.name);
    try t.expectEqualStrings(cyrillic, long.address);
    try t.expectError(error.BadName, parse(a, "---\nname: " ++ cyrillic ++ "Ж\n---\n"));
    try t.expectError(error.BadAddress, parse(a, "---\naddress: " ++ cyrillic ++ "Ж\n---\n"));
    try t.expectError(error.BadName, parse(a, "---\nname: Zo\xeb\n---\n"));
    try t.expectError(error.BadLanguage, parse(a, "---\nlanguage: English please\n---\n"));
    // how the owner likes replies: one of two words each, none clears
    const liked = try parse(a, "---\nlength: short\nlists: never\nemoji: no\n---\n");
    try t.expect(liked.length == .short and liked.lists == .never and liked.emoji == .no);
    try t.expectEqual(0, liked.skipped.len);
    const other = try parse(a, "---\nlength: fuller\nlists: needed\nemoji: yes\n---\n");
    try t.expect(other.length == .fuller and other.lists == .needed and other.emoji == .yes);
    const cleared = try parse(a, "---\nlength: none\n---\n");
    try t.expect(cleared.length == .unset and cleared.lists == .unset and cleared.emoji == .unset);
    try t.expectError(error.BadChoice, parse(a, "---\nlength: long\n---\n"));
    try t.expectError(error.BadChoice, parse(a, "---\nemoji: lots\n---\n"));
    // written back as read, and said to the model for the owner alone
    const back_text = try fileText(a, liked);
    try t.expect(std.mem.indexOf(u8, back_text, "length: short\nlists: never\nemoji: no\n---\n") != null);
    try t.expect(std.mem.indexOf(u8, try fileText(a, cleared), "length") == null);
    const who_plain: Personality = .{ .id = "plain", .name = "", .text = "You talk plainly." };
    const own_block = try block(a, .{ .present = true, .who = who_plain, .p = liked }, .owner);
    try t.expect(std.mem.indexOf(u8, own_block, "The owner likes short replies: a sentence or two, more only when they ask.\nWrite to the owner in sentences only: what would be a list is told one item after another.\nWrite to the owner in words alone, with no emoji.\n") != null);
    try t.expect(std.mem.indexOf(u8, try block(a, .{ .present = true, .who = who_plain, .p = liked }, .others), "The owner likes") == null);
    const other_block = try block(a, .{ .present = true, .who = who_plain, .p = other }, .owner);
    try t.expect(std.mem.indexOf(u8, other_block, "The owner likes fuller replies: the result first, then the reasoning and the detail behind it.\nAn emoji now and then is welcome to the owner.\n") != null);
    try t.expect(std.mem.indexOf(u8, other_block, "sentences only") == null);
    try t.expectEqualStrings(" The owner set: a sentence or two, and sentences only, no list.", reminder(liked));
    try t.expectEqualStrings(" The owner set: a sentence or two.", reminder(.{ .length = .short }));
    try t.expectEqualStrings(" The owner set: sentences only, no list.", reminder(.{ .lists = .never }));
    try t.expectEqualStrings("", reminder(other));
    try t.expectError(error.BadLine, parse(a, "---\njust words\n---\n"));
    try t.expectError(error.BadLine, parse(a, "---\npreset: butler\n"));
    // a key it doesn't take: skipped and named with its line
    const colour = try parse(a, "---\npersonality: friend\r\ncolour: red  # mine\n---\nWarm.\n");
    try t.expectEqualStrings("friend", colour.personality);
    try t.expectEqualStrings("Warm.", colour.body);
    try t.expectEqual(1, colour.skipped.len);
    try t.expectEqualStrings("colour (line 3)", colour.skipped[0]);
    // a key that is no plain word is not said back (it may be a pasted credential)
    const pasted = try parse(a, "---\nBearer dXNlcjpwYXNzd29yZA: x\n---\n");
    try t.expectEqualStrings("a line (line 2)", pasted.skipped[0]);
    try t.expectError(error.TooBig, parse(a, over_body));
    // exactly 4 KB of words is fine; over it, dropped when asked
    _ = try parse(a, &full_body);
    try t.expectEqualStrings("", (try parseOpts(a, "---\npersonality: friend\n---\n" ++ over_body, true)).body);
}

test "persona_the_personalities_are_files_and_alfie_is_the_default" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // shipped: alfie the butler (a name, an avatar), plain, friend
    const alfie = find(t.io, a, "", "alfie").?;
    try t.expectEqualStrings("Alfie", alfie.name);
    try t.expectEqualStrings("Butler", alfie.title);
    try t.expectEqualStrings("butler", alfie.avatar);
    try t.expect(alfie.plainly and !alfie.own);
    try t.expect(std.mem.startsWith(u8, alfie.text, "You talk as a butler:"));
    try t.expectEqualStrings(alfie.text, shippedText("alfie"));
    try t.expectEqualStrings("alfie", find(t.io, a, "", "butler").?.id);
    try t.expectEqualStrings("", find(t.io, a, "", "assistant").?.name);
    try t.expect(find(t.io, a, "", "pirate") == null);
    try t.expectEqualStrings("alfie, plain, friend", ids(t.io, a, dir));
    // without persona.md: Alfie, by name, addressing plainly
    const none = load(t.io, a, try std.fs.path.join(a, &.{ dir, "persona.md" }), dir);
    try t.expect(!none.present);
    try t.expectEqualStrings("alfie", none.p.personality);
    try t.expectEqualStrings("Alfie", none.name());
    const said = try block(a, none, .owner);
    for ([_][]const u8{ shippedText("alfie"), "Your name is Alfie.", "Address the owner plainly, with no name or title.", fixed_line }) |w| try t.expect(std.mem.indexOf(u8, said, w) != null);
    // the owner's own: a new one, and one in a shipped one's place
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pirate.md", .data = "---\nname: Red\ntitle: Pirate\navatar: red\n---\nYou talk as a pirate.\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "friend.md", .data = "You talk as an old friend.\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Not A Name.md", .data = "x\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "broken.md", .data = "---\ncolour: red\n---\nx\n" });
    try t.expectEqualStrings("alfie, plain, friend, pirate", ids(t.io, a, dir));
    const pirate = find(t.io, a, dir, "pirate").?;
    try t.expect(pirate.own);
    try t.expectEqualStrings("Red", pirate.name);
    try t.expectEqualStrings("Pirate", pirate.title);
    try t.expectEqualStrings("red", pirate.avatar);
    try t.expectEqualStrings("You talk as an old friend.", find(t.io, a, dir, "friend").?.text);
    // persona.md names it; a name of the owner's goes over the personality's, none drops it
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: pirate\n---\n" });
    const path = try std.fs.path.join(a, &.{ dir, "persona.md" });
    try t.expectEqualStrings("Red", load(t.io, a, path, dir).name());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: pirate\nname: Anne\n---\n" });
    try t.expectEqualStrings("Anne", load(t.io, a, path, dir).name());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: alfie\nname: none\n---\n" });
    const nameless = load(t.io, a, path, dir);
    try t.expectEqualStrings("", nameless.name());
    try t.expect(std.mem.indexOf(u8, try block(a, nameless, .owner), "Your name") == null);
    try t.expectEqualStrings("---\npersonality: alfie\nname: none\n---\n", try fileText(a, nameless.p));
    // one that isn't there: plain, and why
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: ghost\n---\nBoo.\n" });
    const ghost = load(t.io, a, path, dir);
    try t.expectEqualStrings("plain", ghost.p.personality);
    try t.expectEqualStrings("persona.md: no personality named ghost (alfie, plain, friend, pirate); using plain.", ghost.note);
    // the owner's file is there but doesn't read: it says so
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: broken\n---\n" });
    try t.expectEqualStrings("persona.md: personalities/broken.md doesn't read (its header takes name, title, avatar and address); using plain.", load(t.io, a, path, dir).note);
    if (builtin.os.tag == .windows) return;
    // one others can write is not used, in a shipped one's place too; one
    // only its group can write is
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npersonality: friend\n---\n" });
    {
        var file = try tmp.dir.openFile(t.io, "friend.md", .{});
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o666));
    }
    const open = load(t.io, a, path, dir);
    try t.expect(!open.who.own);
    try t.expectEqualStrings("personalities/friend.md can be changed by other users (chmod 600 it); using the shipped friend.", open.note);
    {
        var file = try tmp.dir.openFile(t.io, "friend.md", .{});
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o664));
    }
    const group = load(t.io, a, path, dir);
    try t.expect(group.who.own);
    try t.expectEqualStrings("", group.note);
}

test "persona_the_block_has_the_parts_in_order" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alfie = find(t.io, a, "", "alfie").?;
    const l: Loaded = .{ .present = true, .who = alfie, .p = .{ .personality = "alfie", .name = "Jeeves", .address = "Alex", .language = "pl", .body = "Never cheerful before nine." } };
    const own = try block(a, l, .owner);
    const at = [_]usize{
        std.mem.indexOf(u8, own, shippedText("alfie")).?,
        std.mem.indexOf(u8, own, "Never cheerful before nine.").?,
        std.mem.indexOf(u8, own, "Your name is Jeeves.").?,
        std.mem.indexOf(u8, own, "Address the owner as Alex.").?,
        std.mem.indexOf(u8, own, "Write in the language with the code pl unless spoken to in another.").?,
        std.mem.indexOf(u8, own, fixed_line).?,
    };
    for (at[0 .. at.len - 1], at[1..]) |x, y| try t.expect(x < y);
    try t.expect(std.mem.endsWith(u8, own, fixed_line ++ "\n"));
    // others: the personality and the name, never the owner's words or address
    const others = try block(a, l, .others);
    try t.expect(std.mem.indexOf(u8, others, shippedText("alfie")) != null);
    try t.expect(std.mem.indexOf(u8, others, "Your name is Jeeves.") != null);
    try t.expect(std.mem.indexOf(u8, others, fixed_line) != null);
    for ([_][]const u8{ "Never cheerful", "Alex", "the code pl" }) |w| try t.expect(std.mem.indexOf(u8, others, w) == null);
    // plain says nothing of an address; before any load: nothing at all
    const plain = try block(a, .{ .present = true, .who = find(t.io, a, "", "plain").?, .p = .{} }, .owner);
    try t.expect(std.mem.indexOf(u8, plain, "Address the owner") == null);
    try t.expect(std.mem.indexOf(u8, plain, "Your name") == null);
    try t.expectEqualStrings("", try block(a, .{}, .owner));
    try t.expectEqualStrings("", try block(a, .{}, .others));
}

test "persona_a_file_written_reads_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: Persona = .{ .personality = "friend", .name = "Kai", .language = "en", .body = "Short sentences.\nNo emoji." };
    const text = try fileText(a, p);
    try t.expect(std.mem.startsWith(u8, text, "---\npersonality: friend\nname: Kai\nlanguage: en\n---\n"));
    try t.expect(std.mem.indexOf(u8, text, "address") == null);
    const back = try parse(a, text);
    try t.expectEqualStrings(p.personality, back.personality);
    try t.expectEqualStrings(p.name, back.name);
    try t.expectEqualStrings(p.language, back.language);
    try t.expectEqualStrings(p.body, back.body);
    // shown: the personality, the name, the words' first lines, the personalities
    const shown = try showText(a, .{ .present = true, .who = find(t.io, a, "", "friend").?, .p = back }, "alfie, plain, friend");
    for ([_][]const u8{ "Persona: friend.", "Name: Kai.", "Address: plainly.", "Your words:\nShort sentences.\nNo emoji.\n", "Personalities: alfie, plain, friend." }) |w| try t.expect(std.mem.indexOf(u8, shown, w) != null);
    // more than three lines: the first three, and a mark
    var four = back;
    four.body = "one\ntwo\nthree\nfour";
    try t.expect(std.mem.indexOf(u8, try showText(a, .{ .present = true, .who = find(t.io, a, "", "friend").?, .p = four }, ""), "Your words:\none\ntwo\nthree…\n") != null);
}

test "persona_load_falls_back_with_a_reason" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "persona.md" });
    // a good one
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npreset: butler\naddress: Alex\n---\nDry.\n" });
    const good = load(t.io, a, path, "");
    try t.expect(good.present);
    try t.expectEqualStrings("Alex", good.p.address);
    try t.expectEqualStrings("Alfie", good.name());
    try t.expectEqualStrings("", good.note);
    // too big: the personality it names, nothing else, and why
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npreset: butler\naddress: Alex\n---\n" ++ over_body });
    const big = load(t.io, a, path, "");
    try t.expect(big.present);
    try t.expectEqualStrings("alfie", big.p.personality);
    try t.expectEqualStrings("", big.p.address);
    try t.expectEqualStrings("", big.p.body);
    try t.expectEqualStrings("persona.md is over 4 KB; using alfie.", big.note);
    // a line that does not read: plain when no personality reads
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npreset: pirate\njust words\n---\nArr.\n" });
    const bad = load(t.io, a, path, "");
    try t.expectEqualStrings("plain", bad.p.personality);
    try t.expectEqualStrings("persona.md: a line doesn't read (personality, name, address and language between --- lines); using plain.", bad.note);
    // a key it doesn't take: the rest used, the key named
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npreset: butler\ncolour: red\nmood: dry\naddress: Sam\n---\nDry.\n" });
    const extra = load(t.io, a, path, "");
    try t.expectEqualStrings("alfie", extra.p.personality);
    try t.expectEqualStrings("Sam", extra.p.address);
    try t.expectEqualStrings("Dry.", extra.p.body);
    try t.expectEqualStrings("persona.md: colour (line 3) and mood (line 4) are not keys harness reads (personality, name, address and language); they are skipped.", extra.note);
    if (builtin.os.tag == .windows) return;
    // writable by others
    try tmp.dir.writeFile(t.io, .{ .sub_path = "persona.md", .data = "---\npreset: friend\nname: Kai\n---\nWarm.\n" });
    {
        var file = try tmp.dir.openFile(t.io, "persona.md", .{});
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o666));
    }
    const open = load(t.io, a, path, "");
    try t.expectEqualStrings("friend", open.p.personality);
    try t.expectEqualStrings("", open.p.name);
    try t.expectEqualStrings("persona.md can be changed by other users (chmod 600 persona.md); using friend.", open.note);
}
