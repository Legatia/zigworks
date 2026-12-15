//! Text read from pictures by a program on this computer (README:
//! Documents, "Text in pictures"). harness holds no recognition of its
//! own: it runs tesseract, or on macOS headsight (Apple's text
//! recognition), on a file and takes what the program prints. Nothing is
//! sent anywhere. What comes back is a stranger's words like the picture
//! itself, and it holds misreadings: `holds` looks for a stored secret in
//! it as written and with the letters recognition confuses folded
//! together.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const scrub = @import("scrub.zig");
const jv = @import("jv.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { tesseract, headsight };

/// The program that reads pictures here.
pub const Engine = struct {
    path: []const u8,
    kind: Kind,

    /// As doctor and `harness ocr` name it.
    pub fn label(e: Engine) []const u8 {
        return switch (e.kind) {
            .tesseract => "tesseract",
            .headsight => "headsight (Apple's text recognition)",
        };
    }
};

/// `[documents] ocr = off`.
pub const off = "off";
/// Most seconds one picture may take.
pub const seconds = 30;
/// Most text one picture gives.
pub const text_max = 256 * 1024;

/// Whether `s` may be tesseract's language: its names with `+` between
/// them (`eng`, `pol+eng`, `chi_sim`), nothing that reads as a path or an
/// option.
pub fn validLang(s: []const u8) bool {
    if (s.len > 32) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '_') return false;
    return true;
}

fn kindOf(path: []const u8) Kind {
    const base = std.fs.path.basename(path);
    return if (std.ascii.startsWithIgnoreCase(base, "headsight")) .headsight else .tesseract;
}

/// The program for `set` (`[documents] ocr`): `off` is none; a path is
/// that program when its file is there (headsight by its file name, else
/// run as tesseract is); empty is looked for: on macOS headsight beside
/// harness or on `path_var`, when it reads files, else tesseract on
/// `path_var`.
pub fn find(io: Io, a: Allocator, set: []const u8, exe_dir: []const u8, path_var: []const u8) ?Engine {
    if (std.mem.eql(u8, set, off)) return null;
    if (set.len > 0) {
        _ = Io.Dir.cwd().statFile(io, set, .{}) catch return null;
        return .{ .path = set, .kind = kindOf(set) };
    }
    if (builtin.os.tag == .macos) {
        if (util.findProgram(io, a, "headsight", "", exe_dir, path_var)) |p| {
            if (readsFiles(io, a, p)) return .{ .path = p, .kind = .headsight };
        }
    }
    if (util.findProgram(io, a, "tesseract", "", "", path_var)) |p| return .{ .path = p, .kind = .tesseract };
    return null;
}

/// Whether this headsight reads an image file (`text --file`, which its
/// help for `text` names; a headsight of before has none).
pub fn readsFiles(io: Io, a: Allocator, path: []const u8) bool {
    const r = std.process.run(a, io, .{
        .argv = &.{ path, "help", "text" },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return false;
    return std.mem.indexOf(u8, r.stdout, "--file") != null or std.mem.indexOf(u8, r.stderr, "--file") != null;
}

/// What a run needs beside the picture.
pub const Run = struct {
    io: Io,
    engine: Engine,
    /// tesseract's `-l` (`eng`, `pol+eng`); empty: its own default.
    lang: []const u8 = "",
    /// The only PATH the program gets.
    path_var: []const u8 = "/usr/local/bin:/usr/bin:/bin",
    /// Windows: the system's own variables (util.system_var_names).
    system_vars: []const util.Var = &.{},
    seconds: u32 = seconds,
    /// headsight: Apple's slower reading (`--accurate`). It is not the
    /// better one for print: on a clean page it merged and dropped lines
    /// the fast one kept, so it is the second reading, for `second`.
    accurate: bool = false,
};

pub const Error = error{ Failed, OutOfMemory };

/// The text of the image at `path`, a line of the picture a line: empty
/// when the program found none. error.Failed: it did not run, ended badly
/// or took too long.
pub fn read(a: Allocator, r: Run, path: []const u8) Error![]const u8 {
    var vars = std.process.Environ.Map.init(a);
    for (r.system_vars) |v| vars.put(v.name, v.value) catch return error.OutOfMemory;
    vars.put("PATH", r.path_var) catch return error.OutOfMemory;
    vars.put("LANG", "C.UTF-8") catch return error.OutOfMemory;
    var argv: std.ArrayList([]const u8) = .empty;
    switch (r.engine.kind) {
        .tesseract => {
            try argv.appendSlice(a, &.{ r.engine.path, path, "stdout" });
            if (r.lang.len > 0) try argv.appendSlice(a, &.{ "-l", r.lang });
        },
        .headsight => {
            try argv.appendSlice(a, &.{ r.engine.path, "text", "--file", path });
            if (r.accurate) try argv.append(a, "--accurate");
            try argv.append(a, "--json");
        },
    }
    const got = std.process.run(a, r.io, .{
        .argv = argv.items,
        .environ_map = &vars,
        .stdout_limit = .limited(text_max * 4),
        .stderr_limit = .limited(1 << 14),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(r.seconds), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const ok = switch (got.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.Failed;
    const text = switch (r.engine.kind) {
        .tesseract => got.stdout,
        .headsight => try headsightLines(a, got.stdout),
    };
    return util.cut(try tidy(a, text), text_max);
}

/// headsight's `--json` answer (`{"lines":[{"text":..},..]}`) as lines.
fn headsightLines(a: Allocator, json: []const u8) Error![]const u8 {
    const v = jv.parse(a, json) orelse return error.Failed;
    const lines = jv.get(v, "lines") orelse return error.Failed;
    if (lines != .array) return error.Failed;
    var out: std.ArrayList(u8) = .empty;
    for (lines.array.items) |l| {
        const s = jv.str(jv.get(l, "text")) orelse continue;
        try out.appendSlice(a, s);
        try out.append(a, '\n');
    }
    return out.items;
}

/// Valid UTF-8, no form feeds (tesseract ends a page with one), no
/// control bytes but line ends and tabs, no spaces at a line's end, and no
/// empty lines at the start, the end or more than one in a row.
fn tidy(a: Allocator, raw: []const u8) Error![]const u8 {
    const valid = util.validUtf8(a, raw) catch return error.OutOfMemory;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, valid, '\n');
    var blank = true;
    while (it.next()) |ln0| {
        var line: std.ArrayList(u8) = .empty;
        for (ln0) |c| {
            if (c == '\t') try line.append(a, ' ') else if (c >= 0x20 and c != 0x7f) try line.append(a, c);
        }
        const ln = std.mem.trim(u8, line.items, " ");
        if (ln.len == 0) {
            if (!blank) try out.append(a, '\n');
            blank = true;
            continue;
        }
        blank = false;
        try out.appendSlice(a, ln);
        try out.append(a, '\n');
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// What stands for a picture's text when only its second reading holds a
/// stored secret: where it stood in the first is not known.
pub const second_said = "[the text is left out: read a second way, the picture holds a stored secret]";

/// The picture at `path` read and searched for the stored secrets. Where
/// the program has a second way of reading (headsight) and the first
/// showed no secret, the second is searched too: two readings miss less
/// than one. null: the program did not read it.
pub fn readChecked(a: Allocator, r: Run, secrets: []const scrub.Secret, path: []const u8) error{OutOfMemory}!?Checked {
    const text = read(a, r, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const first = check(a, secrets, text) catch return error.OutOfMemory;
    if (first.found or secrets.len == 0 or r.engine.kind != .headsight or r.accurate) return first;
    var again = r;
    again.accurate = true;
    const second = read(a, again, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else first;
    const c2 = check(a, secrets, second) catch return error.OutOfMemory;
    return if (c2.found) .{ .text = second_said, .found = true } else first;
}

// ---- a stored secret in read text ----

/// Shorter values than this are not looked for folded: too likely to
/// match ordinary words.
pub const fold_min = 8;

/// One byte as recognition may have meant it: letters lowercased, and the
/// look-alikes as one letter each. 0: a byte that is left out (spaces and
/// line ends, which recognition adds and drops).
fn foldByte(c0: u8) u8 {
    const c = std.ascii.toLower(c0);
    return switch (c) {
        ' ', '\t', '\r', '\n' => 0,
        '0', 'o' => 'o',
        '1', 'l', 'i', '|', '!' => 'l',
        '5', 's' => 's',
        '8', 'b' => 'b',
        '2', 'z' => 'z',
        '6', 'g' => 'g',
        else => c,
    };
}

const Folded = struct { bytes: []const u8, at: []const usize };

/// `s` folded, and for each folded byte where it stood in `s`.
fn foldWith(a: Allocator, s: []const u8) !Folded {
    var bytes: std.ArrayList(u8) = .empty;
    var at: std.ArrayList(usize) = .empty;
    for (s, 0..) |c, i| {
        const f = foldByte(c);
        if (f == 0) continue;
        try bytes.append(a, f);
        try at.append(a, i);
    }
    return .{ .bytes = bytes.items, .at = at.items };
}

pub fn fold(a: Allocator, s: []const u8) ![]const u8 {
    return (try foldWith(a, s)).bytes;
}

pub const Checked = struct {
    /// The text as it may be shown: a secret found as written is its
    /// label, a line that reads like one is left out and said.
    text: []const u8,
    /// Whether a stored secret was found, either way.
    found: bool = false,
};

/// `text` (read from a picture) searched for the stored secrets: as
/// written (scrub.zig's forms), then folded.
pub fn check(a: Allocator, secrets: []const scrub.Secret, text: []const u8) !Checked {
    if (secrets.len == 0 or text.len == 0) return .{ .text = text };
    var s = try scrub.Scrubber.init(a, secrets);
    const masked = try s.scrubAlloc(a, text);
    var found = !std.mem.eql(u8, masked, text);
    // folded: the lines a hit stands in go
    const f = try foldWith(a, masked);
    const Cut = struct { from: usize, to: usize, name: []const u8 };
    var cuts: std.ArrayList(Cut) = .empty;
    for (secrets) |sec| {
        if (sec.value.len < fold_min) continue;
        const want = try fold(a, sec.value);
        if (want.len < fold_min) continue;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, f.bytes, from, want)) |i| {
            const first = f.at[i];
            const last = f.at[i + want.len - 1];
            const line_from = if (std.mem.lastIndexOfScalar(u8, masked[0..first], '\n')) |n| n + 1 else 0;
            const line_to = std.mem.indexOfScalarPos(u8, masked, last, '\n') orelse masked.len;
            try cuts.append(a, .{ .from = line_from, .to = line_to, .name = sec.name });
            from = i + want.len;
        }
    }
    if (cuts.items.len == 0) return .{ .text = masked, .found = found };
    found = true;
    std.mem.sort(Cut, cuts.items, {}, struct {
        fn lt(_: void, x: Cut, y: Cut) bool {
            return x.from < y.from;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    for (cuts.items) |c| {
        if (c.to <= pos) continue;
        if (c.from > pos) try out.appendSlice(a, masked[pos..c.from]);
        try out.print(a, "[a line left out: it reads like the stored secret {s}]", .{c.name});
        pos = c.to;
    }
    try out.appendSlice(a, masked[pos..]);
    return .{ .text = out.items, .found = true };
}

// ---- tests ----

const t = std.testing;

/// harness-fake under `name` in `dir`: the stand-in for tesseract and for
/// headsight (fake_main.zig, `ocr`).
pub fn testEngine(a: Allocator, io: Io, dir: []const u8, name: []const u8) !Engine {
    const exe = if (builtin.os.tag == .windows) ".exe" else "";
    const p = try std.fmt.allocPrint(a, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, exe });
    try Io.Dir.cwd().copyFile(@import("build_options").fake_path, Io.Dir.cwd(), p, io, .{});
    return .{ .path = p, .kind = kindOf(p) };
}

/// A run of the stand-in: on Windows it needs the system's own variables.
pub fn testRun(a: Allocator, e: Engine) !Run {
    var m = try t.environ.createMap(a);
    return .{ .io = t.io, .engine = e, .system_vars = try util.pickVars(a, &m, util.system_var_names) };
}

test "tesseract_and_headsight_are_run_on_the_file_and_their_answers_are_lines" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "scan.png", .data = "\x89PNG\r\n\x1a\nFAKE-OCR:Invoice 12\\n\\n\\n  Total: 40.00 zl  \\nFAKE-END" });
    const file = try std.fs.path.join(a, &.{ dir, "scan.png" });
    for ([_][]const u8{ "tesseract", "headsight" }) |name| {
        const e = try testEngine(a, t.io, dir, name);
        try t.expectEqual(if (name[0] == 't') Kind.tesseract else Kind.headsight, e.kind);
        try t.expectEqualStrings("Invoice 12\n\nTotal: 40.00 zl", try read(a, try testRun(a, e), file));
    }
    // a language reaches tesseract (the stand-in says which it was given)
    const e = try testEngine(a, t.io, dir, "tesseract");
    var r = try testRun(a, e);
    r.lang = "pol+eng";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "l.png", .data = "FAKE-OCR:LANG\\nFAKE-END" });
    try t.expectEqualStrings("lang pol+eng", try read(a, r, try std.fs.path.join(a, &.{ dir, "l.png" })));
    // a picture with no text is empty, not an error; a program that fails is
    try tmp.dir.writeFile(t.io, .{ .sub_path = "blank.png", .data = "\x89PNG" });
    try t.expectEqualStrings("", try read(a, try testRun(a, e), try std.fs.path.join(a, &.{ dir, "blank.png" })));
    try t.expectError(error.Failed, read(a, try testRun(a, e), try std.fs.path.join(a, &.{ dir, "missing.png" })));
    try t.expectError(error.Failed, read(a, try testRun(a, .{ .path = try std.fs.path.join(a, &.{ dir, "no-such-program" }), .kind = .tesseract }), file));
}

test "a_second_reading_is_searched_where_the_first_shows_no_secret" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const secrets = [_]scrub.Secret{.{ .name = "bank", .value = "Zx0lI5-Qb81OsS2k" }};
    // the first reading lost the line; the second has it
    try tmp.dir.writeFile(t.io, .{ .sub_path = "note.png", .data = "FAKE-OCR:my key\\nkeep safe\\nFAKE-END FAKE-2ND:my key\\nZxOl15-Qb8l0sS2k\\nFAKE-END" });
    const file = try std.fs.path.join(a, &.{ dir, "note.png" });
    const hs = try testRun(a, try testEngine(a, t.io, dir, "headsight"));
    const got = (try readChecked(a, hs, &secrets, file)).?;
    try t.expect(got.found);
    try t.expectEqualStrings(second_said, got.text);
    // no secrets stored: one reading, as it is
    const none = (try readChecked(a, hs, &.{}, file)).?;
    try t.expect(!none.found);
    try t.expectEqualStrings("my key\nkeep safe", none.text);
    // both readings clean: the first is the text
    try tmp.dir.writeFile(t.io, .{ .sub_path = "list.png", .data = "FAKE-OCR:milk\\nFAKE-END FAKE-2ND:mi1k\\nFAKE-END" });
    const clean = (try readChecked(a, hs, &secrets, try std.fs.path.join(a, &.{ dir, "list.png" }))).?;
    try t.expect(!clean.found);
    try t.expectEqualStrings("milk", clean.text);
    // tesseract has one way of reading
    const tess = try testRun(a, try testEngine(a, t.io, dir, "tesseract"));
    try t.expect(!(try readChecked(a, tess, &secrets, file)).?.found);
    // a program that did not read it
    try t.expect((try readChecked(a, tess, &secrets, try std.fs.path.join(a, &.{ dir, "missing.png" }))) == null);
}

test "the_program_is_the_one_set_else_found_and_off_is_none" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try t.expect(find(t.io, a, "", "", dir) == null);
    const tess = try testEngine(a, t.io, dir, "tesseract");
    // found on PATH
    const found = find(t.io, a, "", "", dir).?;
    try t.expectEqual(Kind.tesseract, found.kind);
    try t.expectEqualStrings(tess.path, found.path);
    // off, and a path that is not there
    try t.expect(find(t.io, a, off, "", dir) == null);
    try t.expect(find(t.io, a, try std.fs.path.join(a, &.{ dir, "nothing" }), "", dir) == null);
    // set: by its file name
    const hs = try testEngine(a, t.io, dir, "headsight");
    try t.expectEqual(Kind.headsight, find(t.io, a, hs.path, "", "").?.kind);
    try t.expectEqual(Kind.tesseract, find(t.io, a, tess.path, "", "").?.kind);
    // the stand-in reads files, as a headsight of this build says in its help
    try t.expect(readsFiles(t.io, a, hs.path));
    try t.expect(!readsFiles(t.io, a, try std.fs.path.join(a, &.{ dir, "nothing" })));
    // macOS: headsight comes before tesseract when both are there
    if (builtin.os.tag == .macos) try t.expectEqual(Kind.headsight, find(t.io, a, "", "", dir).?.kind);
}

test "a_stored_secret_is_found_in_read_text_as_written_and_as_recognition_misreads_it" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const secrets = [_]scrub.Secret{ .{ .name = "bank", .value = "Zx0lI5-Qb81OsS2k" }, .{ .name = "pin", .value = "4821" } };
    // nothing stored, nothing read, nothing found
    try t.expect(!(try check(a, &.{}, "Zx0lI5-Qb81OsS2k")).found);
    try t.expect(!(try check(a, &secrets, "")).found);
    const plain = try check(a, &secrets, "Dear holder,\nyour invoice is ready.");
    try t.expect(!plain.found);
    try t.expectEqualStrings("Dear holder,\nyour invoice is ready.", plain.text);
    // as written: masked in place
    const exact = try check(a, &secrets, "key: Zx0lI5-Qb81OsS2k\nkeep it safe");
    try t.expect(exact.found);
    try t.expectEqualStrings("key: [secret:bank]\nkeep it safe", exact.text);
    // misread (0 for O, 1 for l, S for 5), with a space and a line end in it
    const misread = try check(a, &secrets, "first line\nkey: ZxOl15-Qb8 l0s\nS2k end\nlast line");
    try t.expect(misread.found);
    try t.expectEqualStrings("first line\n[a line left out: it reads like the stored secret bank]\nlast line", misread.text);
    try t.expect(std.mem.indexOf(u8, misread.text, "S2k") == null);
    // as Apple's text recognition read a printed key on 2026-12-15: five
    // pictures of one page, two ways each, and not one read as written
    const printed = [_]scrub.Secret{.{ .name = "api", .value = "sk-test-Zx0lI5Qb81OsS2kO0Il1" }};
    for ([_][]const u8{ "ZxOl15Qb810sS2kOOIII", "Zx0LI5Qb810sS2k00Il1", "Zx0l15Qb810sS2k001II", "Zx0115Qb810sS2k001II", "Zx0115Qb810s52k001L1" }) |seen| {
        const got = try check(a, &printed, try std.fmt.allocPrint(a, "Dear holder,\nAPI key: sk-test-{s}\nTotal due: 1,240.50 zl", .{seen}));
        try t.expect(got.found);
        try t.expectEqualStrings("Dear holder,\n[a line left out: it reads like the stored secret api]\nTotal due: 1,240.50 zl", got.text);
    }
    // a short value is looked for as written only
    try t.expect((try check(a, &secrets, "PIN 4821")).found);
    try t.expect(!(try check(a, &secrets, "PIN 48 2l")).found);
    // look-alikes fold together, other letters only by case
    try t.expectEqualStrings(try fold(a, "O0 l1I| S5 B8 Z2"), try fold(a, "oo ll ll ss bb zz"));
    try t.expect(!std.mem.eql(u8, try fold(a, "abcdefgh"), try fold(a, "abcdefgx")));
}
