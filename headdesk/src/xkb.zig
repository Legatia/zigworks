//! A reader for XKB symbols files (/usr/share/X11/xkb/symbols): enough of
//! the format to know what the keys of the main block type on a layout.
//! Group 1 only, levels 1 to 4; key types, actions and other groups are
//! skipped.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const BlockKey = struct { name: []const u8, code: u8 };

/// The keys read, in the order `type` prefers them: the rows from the
/// top, then the keys at their ends.
pub const block = blk: {
    @setEvalBranchQuota(100000);
    var keys: [49]BlockKey = undefined;
    var n: usize = 0;
    const rows = [_]struct { prefix: []const u8, count: u8, first: u8 }{
        .{ .prefix = "AE", .count = 12, .first = 2 },
        .{ .prefix = "AD", .count = 12, .first = 16 },
        .{ .prefix = "AC", .count = 11, .first = 30 },
        .{ .prefix = "AB", .count = 10, .first = 44 },
    };
    for (rows) |row| {
        for (0..row.count) |i| {
            keys[n] = .{ .name = std.fmt.comptimePrint("{s}{d:0>2}", .{ row.prefix, i + 1 }), .code = row.first + i };
            n += 1;
        }
    }
    for ([_]BlockKey{
        .{ .name = "BKSL", .code = 43 },
        .{ .name = "LSGT", .code = 86 },
        .{ .name = "TLDE", .code = 41 },
        .{ .name = "SPCE", .code = 57 },
    }) |k| {
        keys[n] = k;
        n += 1;
    }
    break :blk keys;
};

pub fn blockIndex(name: []const u8) ?usize {
    for (block, 0..) |k, i| {
        if (std.mem.eql(u8, k.name, name)) return i;
    }
    return null;
}

/// Keysym names per key of `block` and level; "" where there is none.
pub const Keys = [block.len][4][]const u8;

pub const Layout = struct {
    arena: std.heap.ArenaAllocator,
    /// As the layout calls itself ("German"), or the name asked for.
    title: []const u8,
    keys: Keys,

    pub fn deinit(l: *Layout) void {
        l.arena.deinit();
    }
};

/// Where the files come from: a directory, or (for tests) memory.
pub const Source = struct {
    ctx: *const anyopaque,
    /// The text of symbols file `name`, or null if there is none.
    read: *const fn (ctx: *const anyopaque, gpa: Allocator, name: []const u8) ?[]const u8,
};

pub const Error = error{ NoSuchLayout, BadName, OutOfMemory };

/// Whether `spec` ("de", "de(nodeadkeys)") is a name this reader takes: a
/// file name of letters, digits, '_' and '-', and a section name.
pub fn validName(spec: []const u8) bool {
    const file, const section = split(spec) orelse return false;
    return validWord(file) and (section == null or validWord(section.?));
}

fn validWord(w: []const u8) bool {
    if (w.len == 0 or w.len > 64) return false;
    for (w) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

fn validPath(w: []const u8) bool {
    if (w.len == 0 or w.len > 64 or w[0] == '/' or std.mem.find(u8, w, "..") != null) return false;
    for (w) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '/') return false;
    }
    return true;
}

/// "file(section)" or "file" into its parts.
fn split(spec: []const u8) ?struct { []const u8, ?[]const u8 } {
    const open = std.mem.findScalar(u8, spec, '(') orelse return .{ spec, null };
    if (spec.len < open + 2 or spec[spec.len - 1] != ')') return null;
    return .{ spec[0..open], spec[open + 1 .. spec.len - 1] };
}

/// Reads layout `spec` from the files of `src`. The main block starts as
/// the pc file has it (space; less, greater, bar, brokenbar on LSGT).
pub fn load(gpa: Allocator, src: Source, spec: []const u8) Error!Layout {
    if (!validName(spec)) return error.BadName;
    var l: Layout = .{ .arena = std.heap.ArenaAllocator.init(gpa), .title = "", .keys = @splat(@splat("")) };
    errdefer l.arena.deinit();
    l.keys[blockIndex("SPCE").?][0] = "space";
    l.keys[blockIndex("LSGT").?] = .{ "less", "greater", "bar", "brokenbar" };
    var r: Reader = .{ .gpa = l.arena.allocator(), .src = src, .layout = &l };
    const file, const section = split(spec).?;
    if (!try r.section(file, section, .override, 0)) return error.NoSuchLayout;
    if (l.title.len == 0) l.title = try l.arena.allocator().dupe(u8, spec);
    return l;
}

/// Files read from `root`/symbols.
pub const Dir = struct {
    root: []const u8,

    pub fn source(d: *const Dir) Source {
        return .{ .ctx = d, .read = readFile };
    }

    fn readFile(ctx: *const anyopaque, gpa: Allocator, name: []const u8) ?[]const u8 {
        const d: *const Dir = @ptrCast(@alignCast(ctx));
        const linux = std.os.linux;
        var buf: [512]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/symbols/{s}", .{ d.root, name }, 0) catch return null;
        const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var all: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (all.items.len < 4 << 20) {
            const n = linux.read(fd, &chunk, chunk.len);
            if (linux.errno(n) != .SUCCESS) return null;
            if (n == 0) break;
            all.appendSlice(gpa, chunk[0..n]) catch return null;
        }
        return all.items;
    }
};

const Merge = enum { override, augment, replace };

const Tok = struct {
    kind: enum { ident, string, keyname, punct, end },
    text: []const u8,

    fn is(t: Tok, c: u8) bool {
        return t.kind == .punct and t.text[0] == c;
    }

    fn word(t: Tok, w: []const u8) bool {
        return t.kind == .ident and std.mem.eql(u8, t.text, w);
    }
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn identChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn next(l: *Lexer) Tok {
        const s = l.src;
        while (l.pos < s.len) {
            const c = s[l.pos];
            if (std.ascii.isWhitespace(c)) {
                l.pos += 1;
            } else if (c == '#' or (c == '/' and l.pos + 1 < s.len and s[l.pos + 1] == '/')) {
                l.pos = std.mem.findScalarPos(u8, s, l.pos, '\n') orelse s.len;
            } else if (c == '/' and l.pos + 1 < s.len and s[l.pos + 1] == '*') {
                l.pos = if (std.mem.findPos(u8, s, l.pos + 2, "*/")) |e| e + 2 else s.len;
            } else break;
        }
        if (l.pos >= s.len) return .{ .kind = .end, .text = "" };
        const start = l.pos;
        const c = s[l.pos];
        if (c == '"' or c == '<') {
            const close: u8 = if (c == '"') '"' else '>';
            const end = std.mem.findScalarPos(u8, s, l.pos + 1, close) orelse s.len;
            l.pos = @min(s.len, end + 1);
            return .{ .kind = if (c == '"') .string else .keyname, .text = s[start + 1 .. @min(end, s.len)] };
        }
        if (identChar(c)) {
            while (l.pos < s.len and identChar(s[l.pos])) l.pos += 1;
            return .{ .kind = .ident, .text = s[start..l.pos] };
        }
        l.pos += 1;
        return .{ .kind = .punct, .text = s[start..l.pos] };
    }

    fn peek(l: *Lexer) Tok {
        const at = l.pos;
        defer l.pos = at;
        return l.next();
    }

    /// Skips to the end of a statement: the `;` (eaten) or the `}` that
    /// closes the body it is in (left), outside any brackets.
    fn skipStatement(l: *Lexer) void {
        var depth: usize = 0;
        while (true) {
            const at = l.pos;
            const t = l.next();
            switch (t.kind) {
                .end => return,
                .punct => switch (t.text[0]) {
                    '{', '[', '(' => depth += 1,
                    '}', ']', ')' => {
                        if (depth == 0) {
                            l.pos = at;
                            return;
                        }
                        depth -= 1;
                    },
                    ';' => if (depth == 0) return,
                    else => {},
                },
                else => {},
            }
        }
    }

    /// Skips to the `,` (left) or the closer that ends an item of a list.
    fn skipItem(l: *Lexer) void {
        var depth: usize = 0;
        while (true) {
            const at = l.pos;
            const t = l.next();
            switch (t.kind) {
                .end => return,
                .punct => switch (t.text[0]) {
                    '{', '[', '(' => depth += 1,
                    '}', ']', ')' => {
                        if (depth == 0) {
                            l.pos = at;
                            return;
                        }
                        depth -= 1;
                    },
                    ',' => if (depth == 0) {
                        l.pos = at;
                        return;
                    },
                    else => {},
                },
                else => {},
            }
        }
    }
};

const Reader = struct {
    gpa: Allocator,
    src: Source,
    layout: *Layout,

    const max_depth = 12;

    /// Applies section `name` (or the file's default) of `file`. False if
    /// the file or the section is not there.
    fn section(r: *Reader, file: []const u8, name: ?[]const u8, mode: Merge, depth: u32) Error!bool {
        if (depth > max_depth or !validPath(file)) return false;
        const text = r.src.read(r.src.ctx, r.gpa, file) orelse return false;
        var lx: Lexer = .{ .src = text };
        var first: ?usize = null;
        var default: ?usize = null;
        var flagged_default = false;
        while (true) {
            const t = lx.next();
            if (t.kind == .end) break;
            if (t.word("default")) flagged_default = true;
            if (!t.word("xkb_symbols")) continue;
            const n = lx.next();
            if (n.kind != .string) continue;
            if (!lx.next().is('{')) continue;
            const body_at = lx.pos;
            if (name) |want| {
                if (std.mem.eql(u8, want, n.text)) {
                    try r.body(text, body_at, mode, depth);
                    return true;
                }
            }
            if (first == null) first = body_at;
            if (flagged_default and default == null) default = body_at;
            flagged_default = false;
            // over the body to the next section
            var lvl: usize = 1;
            while (lvl > 0) {
                const b = lx.next();
                if (b.kind == .end) break;
                if (b.is('{')) lvl += 1;
                if (b.is('}')) lvl -= 1;
            }
        }
        if (name != null) return false;
        const at = default orelse first orelse return false;
        try r.body(text, at, mode, depth);
        return true;
    }

    fn body(r: *Reader, text: []const u8, at: usize, mode: Merge, depth: u32) Error!void {
        var lx: Lexer = .{ .src = text, .pos = at };
        while (true) {
            var t = lx.next();
            if (t.kind == .end or t.is('}')) return;
            if (t.is(';')) continue;
            var stmt_mode = mode;
            const merge_words = [_]struct { w: []const u8, m: Merge }{
                .{ .w = "include", .m = .override },
                .{ .w = "override", .m = .override },
                .{ .w = "augment", .m = .augment },
                .{ .w = "replace", .m = .replace },
            };
            for (merge_words) |mw| {
                if (!t.word(mw.w)) continue;
                const after = lx.peek();
                if (after.kind == .string) {
                    _ = lx.next();
                    try r.include(after.text, if (mode == .augment) .augment else mw.m, depth);
                    t = .{ .kind = .punct, .text = ";" };
                } else {
                    stmt_mode = if (mode == .augment) .augment else mw.m;
                    t = lx.next();
                }
                break;
            }
            if (t.is(';')) continue;
            if (t.word("key") and lx.peek().kind == .keyname) {
                const key_name = lx.next().text;
                try r.key(&lx, key_name, stmt_mode);
            } else if (t.word("name")) {
                // name[Group1] = "German";
                var title: ?[]const u8 = null;
                var group1 = false;
                while (true) {
                    const p = lx.peek();
                    if (p.kind == .end or p.is(';') or p.is('}')) break;
                    _ = lx.next();
                    if (p.kind == .ident and isGroup1(p.text)) group1 = true;
                    if (p.kind == .string) title = p.text;
                }
                if (group1) {
                    if (title) |tt| {
                        if (stmt_mode != .augment or r.layout.title.len == 0) r.layout.title = try r.gpa.dupe(u8, tt);
                    }
                }
            } else lx.skipStatement();
        }
    }

    /// "latin(type4)", "pc+de", "us|fr": each part applied in turn; `+`
    /// overrides, `|` augments.
    fn include(r: *Reader, spec: []const u8, mode: Merge, depth: u32) Error!void {
        var part_mode = mode;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= spec.len) : (i += 1) {
            if (i < spec.len and spec[i] != '+' and spec[i] != '|') continue;
            const part = spec[start..i];
            if (part.len > 0) {
                if (split(part)) |fs| _ = try r.section(fs[0], fs[1], part_mode, depth + 1);
            }
            if (i < spec.len) part_mode = if (spec[i] == '|') .augment else .override;
            start = i + 1;
        }
    }

    /// `{ [ a, A ], type[Group1] = "..." }` after `key <NAME>`.
    fn key(r: *Reader, lx: *Lexer, name: []const u8, mode: Merge) Error!void {
        if (!lx.next().is('{')) {
            lx.skipStatement();
            return;
        }
        var syms: [8][]const u8 = undefined;
        var count: usize = 0;
        var have = false;
        while (true) {
            const t = lx.next();
            if (t.kind == .end) return;
            if (t.is('}')) break;
            if (t.is(',')) continue;
            if (t.is('[')) {
                // the first list without a name is group 1
                if (!have) {
                    count = list(lx, &syms);
                    have = true;
                } else _ = list(lx, &syms);
                continue;
            }
            if (t.word("symbols")) {
                // symbols[Group1] = [ ... ]
                var group1 = false;
                while (true) {
                    const p = lx.next();
                    if (p.kind == .end or p.is('}')) return;
                    if (p.kind == .ident and isGroup1(p.text)) group1 = true;
                    if (p.is('=')) break;
                }
                if (lx.next().is('[')) {
                    if (group1) {
                        count = list(lx, &syms);
                        have = true;
                    } else {
                        var scratch: [8][]const u8 = undefined;
                        _ = list(lx, &scratch);
                    }
                }
                continue;
            }
            // type, actions, vmods, repeat, ...
            lx.skipItem();
        }
        if (lx.peek().is(';')) _ = lx.next();
        const index = blockIndex(name) orelse return;
        if (!have) return;
        const levels = &r.layout.keys[index];
        if (mode == .replace) levels.* = @splat("");
        for (syms[0..@min(count, 4)], 0..) |s, i| {
            // "any" keeps what an earlier definition gave the level
            if (s.len == 0 or std.mem.eql(u8, s, "NoSymbol") or std.ascii.eqlIgnoreCase(s, "any")) continue;
            if (mode == .augment and levels[i].len > 0) continue;
            levels[i] = try r.gpa.dupe(u8, s);
        }
    }

    /// The keysym names of a list, up to its `]` (eaten). A level with
    /// several keysyms (`{ a, b }`) counts as one with none.
    fn list(lx: *Lexer, out: *[8][]const u8) usize {
        var n: usize = 0;
        var current: []const u8 = "";
        var any = false;
        while (true) {
            const t = lx.next();
            switch (t.kind) {
                .end => break,
                .ident => {
                    current = t.text;
                    any = true;
                },
                .punct => switch (t.text[0]) {
                    ',' => {
                        if (n < out.len) out[n] = current;
                        n += 1;
                        current = "";
                    },
                    ']' => {
                        if (any or n > 0) {
                            if (n < out.len) out[n] = current;
                            n += 1;
                        }
                        break;
                    },
                    '{' => {
                        while (true) {
                            const b = lx.next();
                            if (b.kind == .end or b.is('}')) break;
                        }
                        current = "";
                        any = true;
                    },
                    else => {},
                },
                else => {},
            }
        }
        return @min(n, out.len);
    }
};

fn isGroup1(w: []const u8) bool {
    return std.ascii.eqlIgnoreCase(w, "group1") or std.mem.eql(u8, w, "1");
}

const testing = std.testing;

const Files = struct {
    names: []const []const u8,
    texts: []const []const u8,

    fn source(f: *const Files) Source {
        return .{ .ctx = f, .read = read };
    }

    fn read(ctx: *const anyopaque, gpa: Allocator, name: []const u8) ?[]const u8 {
        _ = gpa;
        const f: *const Files = @ptrCast(@alignCast(ctx));
        for (f.names, f.texts) |n, t| {
            if (std.mem.eql(u8, n, name)) return t;
        }
        return null;
    }
};

const latin =
    \\// common
    \\default partial
    \\xkb_symbols "basic" {
    \\    key <AE01> { [ 1, exclam, onesuperior, exclamdown ] };
    \\    key <AE02> { [ 2, at, twosuperior, oneeighth ] };
    \\    key <AD01> { [ q, Q, at, Greek_OMEGA ] };
    \\    key <AD06> { [ y, Y, leftarrow, yen ] };
    \\    key <AB01> { [ z, Z, guillemotleft, less ] };
    \\};
    \\partial
    \\xkb_symbols "type4" {
    \\    include "latin"
    \\    key <AD01> { [ q, Q, at, Greek_OMEGA ] };
    \\};
;

const de =
    \\default
    \\xkb_symbols "basic" {
    \\    include "latin(type4)"
    \\    name[Group1]="German";
    \\    key <AE02>    {[          2,   quotedbl,      twosuperior,      oneeighth ]};
    \\    key <AE11>    {[     ssharp,   question,        backslash,   questiondown,    U1E9E ], type[group1]="FOUR_LEVEL_PLUS_LOCK" };
    \\    key <AD06>    {[          z,          Z,        leftarrow,            yen ]};
    \\    key <AB01>    {[          y,          Y,   guillemotright,          U203A ]}; // » ›
    \\    key.type[Group1] = "FOUR_LEVEL";
    \\    key <RALT> { type[Group1]="ONE_LEVEL", symbols[Group1] = [ ISO_Level3_Shift ], actions[Group1] = [ SetMods(modifiers=LevelThree) ] };
    \\    modifier_map Mod5 { <RALT> };
    \\    include "kpdl(comma)"
    \\};
    \\partial alphanumeric_keys
    \\xkb_symbols "nodeadkeys" {
    \\    include "de(basic)"
    \\    name[Group1]="German (no dead keys)";
    \\    key <AE11> { symbols[Group1] = [ ssharp, question ] };
    \\    replace key <AD06> { [ zcaron ] };
    \\    augment key <AE01> { [ one, two, three, four ] };
    \\};
;

test "a layout is read with its includes, overrides and variants" {
    const files: Files = .{ .names = &.{ "latin", "de" }, .texts = &.{ latin, de } };
    var l = try load(testing.allocator, files.source(), "de");
    defer l.deinit();
    try testing.expectEqualStrings("German", l.title);
    const ae01 = l.keys[blockIndex("AE01").?];
    try testing.expectEqualStrings("exclam", ae01[1]);
    const ae02 = l.keys[blockIndex("AE02").?];
    try testing.expectEqualStrings("quotedbl", ae02[1]);
    // five levels given: four are kept
    const ae11 = l.keys[blockIndex("AE11").?];
    try testing.expectEqualStrings("questiondown", ae11[3]);
    try testing.expectEqualStrings("z", l.keys[blockIndex("AD06").?][0]);
    try testing.expectEqualStrings("y", l.keys[blockIndex("AB01").?][0]);
    try testing.expectEqualStrings("at", l.keys[blockIndex("AD01").?][2]);
    // what the pc file gives every layout
    try testing.expectEqualStrings("space", l.keys[blockIndex("SPCE").?][0]);
    try testing.expectEqualStrings("bar", l.keys[blockIndex("LSGT").?][2]);

    var v = try load(testing.allocator, files.source(), "de(nodeadkeys)");
    defer v.deinit();
    try testing.expectEqualStrings("German (no dead keys)", v.title);
    // two levels given: the others stay
    const v11 = v.keys[blockIndex("AE11").?];
    try testing.expectEqualStrings("question", v11[1]);
    try testing.expectEqualStrings("backslash", v11[2]);
    // replace: only what is given
    const v06 = v.keys[blockIndex("AD06").?];
    try testing.expectEqualStrings("zcaron", v06[0]);
    try testing.expectEqualStrings("", v06[1]);
    // augment: only what was empty
    try testing.expectEqualStrings("1", v.keys[blockIndex("AE01").?][0]);
}

test "unknown layouts and names that are not file names are refused" {
    const files: Files = .{ .names = &.{"de"}, .texts = &.{de} };
    try testing.expectError(error.NoSuchLayout, load(testing.allocator, files.source(), "fr"));
    try testing.expectError(error.NoSuchLayout, load(testing.allocator, files.source(), "de(nosuch)"));
    try testing.expectError(error.BadName, load(testing.allocator, files.source(), "../etc/passwd"));
    try testing.expectError(error.BadName, load(testing.allocator, files.source(), "de(x"));
    try testing.expect(validName("de(nodeadkeys)"));
    try testing.expect(!validName(""));
}

test "the main block has 49 keys, each once" {
    try testing.expectEqual(@as(usize, 49), block.len);
    for (block, 0..) |a, i| {
        for (block[i + 1 ..]) |b| {
            try testing.expect(a.code != b.code);
            try testing.expect(!std.mem.eql(u8, a.name, b.name));
        }
    }
    try testing.expectEqual(@as(u8, 30), block[blockIndex("AC01").?].code);
    try testing.expectEqual(@as(u8, 53), block[blockIndex("AB10").?].code);
}
