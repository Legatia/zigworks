//! Text read from pictures by a program on this computer (README:
//! Documents, "Text in pictures"). harness holds no recognition of its
//! own: it runs tesseract, on macOS headsight (Apple's text recognition),
//! or on Windows the system's own recognition through Windows PowerShell,
//! on a file and takes what the program prints. Nothing is
//! sent anywhere. What comes back is a stranger's words like the picture
//! itself, and it holds misreadings: `holds` looks for a stored secret in
//! it as written and with the letters recognition confuses folded
//! together.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const scrub = @import("scrub.zig");
const jv = @import("jv.zig");
const proc = @import("proc.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { tesseract, headsight, windows };

/// The program that reads pictures here.
pub const Engine = struct {
    path: []const u8,
    kind: Kind,

    /// As doctor and `harness ocr` name it.
    pub fn label(e: Engine) []const u8 {
        return switch (e.kind) {
            .tesseract => "tesseract",
            .headsight => "headsight (Apple's text recognition)",
            .windows => "Windows's own text recognition (through Windows PowerShell)",
        };
    }
};

/// `[documents] ocr = off`.
pub const off = "off";
/// Most seconds one picture may take.
pub const seconds = 30;
/// Most text one picture gives.
pub const text_max = 256 * 1024;

/// Whether `s` may be the language to read in: tesseract's names with `+`
/// between them (`eng`, `pol+eng`, `chi_sim`), or for Windows a language
/// tag (`pl`, `en-US`); nothing that reads as a path or an option.
pub fn validLang(s: []const u8) bool {
    if (s.len > 32) return false;
    for (s, 0..) |c, i| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '_' and !(c == '-' and i > 0)) return false;
    return true;
}

fn kindOf(path: []const u8) Kind {
    const base = std.fs.path.basename(path);
    if (std.ascii.startsWithIgnoreCase(base, "headsight")) return .headsight;
    if (std.ascii.startsWithIgnoreCase(base, "powershell")) return .windows;
    return .tesseract;
}

/// The program for `set` (`[documents] ocr`): `off` is none; a path is
/// that program when its file is there (headsight and powershell by their
/// file names, else run as tesseract is); empty is looked for: on macOS
/// headsight beside harness or on `path_var`, when it reads files, else
/// tesseract on `path_var` (an owner who installed it meant it), else on
/// Windows the system's own recognition.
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
    if (builtin.os.tag == .windows) {
        if (windowsPowerShell(io, a)) |p| return .{ .path = p, .kind = .windows };
    }
    return null;
}

/// Windows PowerShell 5.1, which every Windows 10 and 11 has: the one
/// that reaches Windows's own recognition (PowerShell 7 does not).
fn windowsPowerShell(io: Io, a: Allocator) ?[]const u8 {
    const sys = proc.systemDir(a) catch return null;
    const p = std.fs.path.join(a, &.{ sys, "WindowsPowerShell", "v1.0", "powershell.exe" }) catch return null;
    _ = Io.Dir.cwd().statFile(io, p, .{}) catch return null;
    return p;
}

/// What Windows PowerShell runs to read a picture with Windows.Media.Ocr.
/// The file's path and the language come in variables, never in the
/// command line. It prints the picture's lines as UTF-8. Exit 3: Windows
/// has no language to read with. With no file it only says, by its exit
/// code, whether there is one (doctor's question).
const windows_script =
    \\$ErrorActionPreference = 'Stop'
    \\[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    \\Add-Type -AssemblyName System.Runtime.WindowsRuntime
    \\$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    \\$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
    \\$null = [Windows.Foundation.IAsyncOperation`1, Windows.Foundation, ContentType = WindowsRuntime]
    \\$null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType = WindowsRuntime]
    \\$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime]
    \\$null = [Windows.Storage.Streams.RandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
    \\$null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]
    \\$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
    \\function Await($op, $type) {
    \\    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    \\    $task.Wait(-1) | Out-Null
    \\    $task.Result
    \\}
    \\if ($env:HARNESS_OCR_LANG) {
    \\    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage((New-Object Windows.Globalization.Language $env:HARNESS_OCR_LANG))
    \\} else {
    \\    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    \\}
    \\if ($null -eq $engine) { exit 3 }
    \\if (-not $env:HARNESS_OCR_FILE) { exit 0 }
    \\$path = [System.IO.Path]::GetFullPath($env:HARNESS_OCR_FILE)
    \\$file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($path)) ([Windows.Storage.StorageFile])
    \\$stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    \\$decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
    \\$bitmap = $null
    \\try {
    \\    # upright as the camera recorded it, and no larger than the engine takes
    \\    $max = [double][Windows.Media.Ocr.OcrEngine]::MaxImageDimension
    \\    $w = [double]$decoder.OrientedPixelWidth
    \\    $h = [double]$decoder.OrientedPixelHeight
    \\    $scale = [Math]::Min(1.0, [Math]::Min($max / $w, $max / $h))
    \\    $transform = New-Object Windows.Graphics.Imaging.BitmapTransform
    \\    if ($scale -lt 1.0) {
    \\        $transform.ScaledWidth = [uint32][Math]::Floor($decoder.PixelWidth * $scale)
    \\        $transform.ScaledHeight = [uint32][Math]::Floor($decoder.PixelHeight * $scale)
    \\    }
    \\    $bitmap = Await ($decoder.GetSoftwareBitmapAsync([Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8, [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied, $transform, [Windows.Graphics.Imaging.ExifOrientationMode]::RespectExifOrientation, [Windows.Graphics.Imaging.ColorManagementMode]::DoNotColorManage)) ([Windows.Graphics.Imaging.SoftwareBitmap])
    \\} catch {
    \\    $bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    \\}
    \\$result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
    \\foreach ($line in $result.Lines) { [Console]::Out.WriteLine($line.Text) }
    \\
;

/// `script` as PowerShell's -EncodedCommand takes it: base64 of UTF-16LE.
fn encodedCommand(a: Allocator, script: []const u8) error{OutOfMemory}![]const u8 {
    // (harness's own scripts: ASCII)
    const wide = std.unicode.utf8ToUtf16LeAlloc(a, script) catch return error.OutOfMemory;
    const bytes = std.mem.sliceAsBytes(wide);
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(out, bytes);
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
    /// Where the program's own complaint goes when it fails (its first
    /// 400 bytes of stderr), for doctor and the tests.
    said: ?*[]const u8 = null,
    /// headsight: Apple's slower reading (`--accurate`). It is not the
    /// better one for print: on a clean page it merged and dropped lines
    /// the fast one kept, so it is the second reading, for `second`.
    accurate: bool = false,
};

pub const Error = error{ Failed, NoLanguage, OutOfMemory };

/// The text of the image at `path`, a line of the picture a line: empty
/// when the program found none. error.Failed: it did not run, ended badly
/// or took too long. error.NoLanguage: Windows's own recognition has no
/// language installed to read with.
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
        .windows => {
            try argv.appendSlice(a, &.{ r.engine.path, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", try encodedCommand(a, windows_script) });
            vars.put("HARNESS_OCR_FILE", path) catch return error.OutOfMemory;
            if (r.lang.len > 0) vars.put("HARNESS_OCR_LANG", r.lang) catch return error.OutOfMemory;
        },
    }
    const got = std.process.run(a, r.io, .{
        .argv = argv.items,
        .environ_map = &vars,
        .stdout_limit = .limited(text_max * 4),
        .stderr_limit = .limited(1 << 14),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(r.seconds), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const code: ?u32 = switch (got.term) {
        .exited => |c| c,
        else => null,
    };
    if (code == null or code.? != 0) {
        if (r.said) |w| w.* = util.cut(std.mem.trim(u8, got.stderr, " \t\r\n"), 400);
        return if (r.engine.kind == .windows and code != null and code.? == 3) error.NoLanguage else error.Failed;
    }
    const text = switch (r.engine.kind) {
        .tesseract, .windows => got.stdout,
        .headsight => try headsightLines(a, got.stdout),
    };
    return util.cut(try tidy(a, text), text_max);
}

/// Whether Windows's own recognition has a language to read with (the
/// script run with no file): null when it has, else why not.
pub fn windowsGap(a: Allocator, r: Run) error{OutOfMemory}!?[]const u8 {
    var said: []const u8 = "";
    var run = r;
    run.said = &said;
    _ = read(a, run, "") catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoLanguage => if (r.lang.len > 0) try std.fmt.allocPrint(a, "Windows has no text recognition installed for the language {s}", .{r.lang}) else "Windows has no language installed for text recognition",
        error.Failed => if (said.len > 0) try std.fmt.allocPrint(a, "Windows PowerShell did not run it ({s})", .{util.cut(said, 160)}) else "Windows PowerShell did not run it",
    };
    return null;
}

/// What the program itself can say stands in the way of a reading:
/// Windows's own recognition without a language, tesseract without the
/// data of a language. null: nothing known, which is not to say it reads.
pub fn gap(a: Allocator, r: Run) error{OutOfMemory}!?[]const u8 {
    return switch (r.engine.kind) {
        .windows => windowsGap(a, r),
        .tesseract => tesseractGap(a, r),
        .headsight => null,
    };
}

/// The languages asked of tesseract that it has no data for, with the
/// ones it has (`tesseract --list-langs`); with none asked for it reads
/// with English. null when all are there, or tesseract did not say.
pub fn tesseractGap(a: Allocator, r: Run) error{OutOfMemory}!?[]const u8 {
    var vars = std.process.Environ.Map.init(a);
    for (r.system_vars) |v| vars.put(v.name, v.value) catch return error.OutOfMemory;
    vars.put("PATH", r.path_var) catch return error.OutOfMemory;
    vars.put("LANG", "C.UTF-8") catch return error.OutOfMemory;
    const got = std.process.run(a, r.io, .{
        .argv = &.{ r.engine.path, "--list-langs" },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    switch (got.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    // a name a line, after a sentence that says where the data is (older
    // versions print the list as errors)
    var have: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ got.stdout, got.stderr }) |said| {
        var it = std.mem.tokenizeAny(u8, said, "\r\n");
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len > 0 and validLang(name) and std.mem.indexOfScalar(u8, name, '+') == null) try have.append(a, name);
        }
    }
    if (have.items.len == 0) return null;
    var missing: std.ArrayList([]const u8) = .empty;
    var want = std.mem.tokenizeScalar(u8, if (r.lang.len > 0) r.lang else "eng", '+');
    next: while (want.next()) |w| {
        for (have.items) |h| if (std.mem.eql(u8, h, w)) continue :next;
        try missing.append(a, w);
    }
    if (missing.items.len == 0) return null;
    const shown = have.items[0..@min(have.items.len, 12)];
    const more = if (have.items.len > shown.len) try std.fmt.allocPrint(a, " and {d} more", .{have.items.len - shown.len}) else "";
    return try std.fmt.allocPrint(a, "tesseract has no data for the language{s} {s} (it has {s}{s})", .{
        if (missing.items.len == 1) "" else "s",
        try std.mem.join(a, ", ", missing.items),
        try std.mem.join(a, ", ", shown),
        more,
    });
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

/// The picture at `path` read and searched for the stored secrets and for
/// a card number. Where the program has a second way of reading
/// (headsight) and the first showed no stored secret, the second is
/// searched too: two readings miss less than one. (Only where secrets are
/// stored: a card number alone doesn't make every picture read twice.)
/// null: the program did not read it.
pub fn readChecked(a: Allocator, r: Run, secrets: []const scrub.Secret, path: []const u8) error{OutOfMemory}!?Checked {
    const text = read(a, r, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const first = check(a, secrets, text) catch return error.OutOfMemory;
    if (first.found or first.card or secrets.len == 0 or r.engine.kind != .headsight or r.accurate) return first;
    var again = r;
    again.accurate = true;
    const second = read(a, again, path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else first;
    const c2 = check(a, secrets, second) catch return error.OutOfMemory;
    if (c2.card) return .{ .text = card_said, .found = c2.found, .card = true };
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
    /// Whether a card number was found (`hasCard`): then `text` is
    /// `card_said` alone, since the expiry and the security code stand
    /// near the number.
    card: bool = false,
};

// ---- a card number in read text ----

/// What stands for the whole text of a picture that shows a card number:
/// nothing of it is kept (the expiry and the security code are nearby).
pub const card_said = "[the text is left out: the picture shows a card number]";

/// The most digits of a card number, and the fewest.
const card_max = 19;
const card_min = 13;

/// Whether `digits` pass the Luhn check (a card number's last digit).
fn luhn(digits: []const u8) bool {
    var sum: u32 = 0;
    var i: usize = digits.len;
    var double = false;
    while (i > 0) {
        i -= 1;
        var d: u32 = digits[i] - '0';
        if (double) {
            d *= 2;
            if (d > 9) d -= 9;
        }
        sum += d;
        double = !double;
    }
    return sum % 10 == 0;
}

/// The digit a reading may put a letter in place of, as `fold` takes
/// them: O and o for 0, l, I, i and | for 1, Z and z for 2, S and s for
/// 5, G and b for 6, B for 8.
fn folded(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c,
        'O', 'o' => '0',
        'l', 'I', 'i', '|' => '1',
        'Z', 'z' => '2',
        'S', 's' => '5',
        'G', 'b' => '6',
        'B' => '8',
        else => null,
    };
}

/// Whether `text[i]` is a digit as read: one, or a letter `folded` takes
/// that stands among digits (a run of digits and such letters, looked at
/// 20 bytes either way, holds a digit).
fn digitAt(text: []const u8, i: usize) bool {
    const c = text[i];
    if (std.ascii.isDigit(c)) return true;
    if (folded(c) == null) return false;
    var l = i;
    while (l > 0 and i - l < 20 and folded(text[l - 1]) != null) l -= 1;
    var r = i + 1;
    while (r < text.len and r - i < 20 and folded(text[r]) != null) r += 1;
    for (text[l..r]) |x| if (std.ascii.isDigit(x)) return true;
    return false;
}

/// Where the first card number in `text` stands: groups of digits with
/// one kind of separator between them (a dash, a dot, or one to three
/// spaces or line ends: a number broken over lines),
/// 13 to 19 digits in all, every group but the last of 4 digits or more
/// (a card's own groups are 4, 5 or 6, and a reading may drop a space:
/// 4242 4242 42424242), the last of any length (4-4-4-3, 4-4-4-1), one
/// run of them alone too; that starts with 2 to 6 (the card networks'
/// first digits; one that starts with 2 with 2200 to 2720, Mir's and
/// Mastercard's: no year 2000 to 2099 starts one) and passes the Luhn
/// check. Letters a reading puts for
/// digits count as them (`folded`), and a run's first or last such letters
/// may be a border instead (`I4242 …`, `… 4242l`). A calendar's or a
/// table's numbers, in groups of 1 to 3, never fit, nor a year before
/// them; the digits end where a group does, so "4242 4242 4242 4242
/// 12/34" holds one (the expiry is a group of its own).
fn findCard(text: []const u8) ?[2]usize {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!digitAt(text, i) or (i > 0 and digitAt(text, i - 1))) continue;
        // a run's start, then past each letter it starts with
        var s = i;
        while (s < text.len and digitAt(text, s)) : (s += 1) {
            if (cardAt(text, s)) |end| return .{ s, end };
            if (std.ascii.isDigit(text[s])) break;
        }
    }
    return null;
}

/// The end of the longest card number that starts at `start`, or null.
fn cardAt(text: []const u8, start: usize) ?usize {
    const first = folded(text[start]).?;
    if (first < '2' or first > '6') return null;
    var digits: [card_max]u8 = undefined;
    var count: usize = 0;
    var p = start;
    var sep: u8 = 0;
    var found: ?usize = null;
    while (true) {
        var q = p;
        while (q < text.len and digitAt(text, q)) q += 1;
        if (q == p) break;
        // the group as read, and without the letters it ends with (a
        // border): either may be the number's last
        var last_digit = q;
        while (last_digit > p and !std.ascii.isDigit(text[last_digit - 1])) last_digit -= 1;
        for ([_]usize{ last_digit, q }) |end| {
            if (end == p) continue;
            const n = count + (end - p);
            if (n < card_min or n > card_max) continue;
            var all = digits;
            for (text[p..end], count..) |c, k| all[k] = folded(c).?;
            if (luhn(all[0..n]) and network(all[0..n])) found = end;
        }
        if (q - p < 4 or count + (q - p) >= card_max) break;
        for (text[p..q]) |c| {
            digits[count] = folded(c).?;
            count += 1;
        }
        // the next group, after the separator the first one set
        if (q >= text.len) break;
        const kind = separator(text[q]) orelse break;
        if (sep == 0) sep = kind else if (sep != kind) break;
        p = q + 1;
        // spaces and line ends: up to three in all
        if (kind == ' ') {
            var more: usize = 0;
            while (more < 2 and p < text.len and separator(text[p]) == ' ') : (more += 1) p += 1;
        }
        if (p >= text.len or !digitAt(text, p)) break;
    }
    return found;
}

/// The kind of separator `c` is between a card number's groups: a space
/// (spaces, tabs and line ends alike; `cardText` writes other spaces as
/// spaces), a dash or a dot; null: none.
fn separator(c: u8) ?u8 {
    return switch (c) {
        ' ', '\t', '\r', '\n' => ' ',
        '-' => '-',
        '.' => '.',
        else => null,
    };
}

/// Whether `digits` (13 to 19) start as a card network's: one that starts
/// with 2 with 2200 to 2720 (Mir, Mastercard's 2-series).
fn network(digits: []const u8) bool {
    if (digits[0] != '2') return true;
    const four = std.fmt.parseInt(u16, digits[0..4], 10) catch return false;
    return four >= 2200 and four <= 2720;
}

/// Whether `text` holds a card number (see `findCard`), as `cardText`
/// writes it.
pub fn hasCard(a: Allocator, text: []const u8) error{OutOfMemory}!bool {
    const plain = try cardText(a, text);
    defer {
        // it may hold a card's digits
        std.crypto.secureZero(u8, plain);
        a.free(plain);
    }
    return findCard(plain) != null;
}

/// `text` as `findCard` reads it, into `a` (as long as `text`): what a
/// picture's reading may write for digits and separators written as
/// ASCII (full-width digits, no-break, narrow, thin and full-width
/// spaces, dashes and minus signs),
/// and every IBAN (`DE89 3704 0044 0532 0130 00`: two letters, two
/// digits, then 11 to 30 letters and digits, in fours or not) made x's:
/// its digits in fours look like a card's.
fn cardText(a: Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const out = try a.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (i + len <= text.len and len > 1) {
                if (std.unicode.utf8Decode(text[i .. i + len])) |cp| {
                    const ascii: ?u8 = switch (cp) {
                        0xFF10...0xFF19 => @intCast('0' + (cp - 0xFF10)),
                        0x00A0, 0x2007, 0x2009, 0x200A, 0x202F, 0x3000 => ' ',
                        0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2212, 0xFF0D => '-',
                        else => null,
                    };
                    if (ascii) |x| {
                        out[n] = x;
                        n += 1;
                        i += len;
                        continue;
                    }
                } else |_| {}
            }
        }
        out[n] = c;
        n += 1;
        i += 1;
    }
    // what was shortened: spaces at the end (the whole is freed as made)
    @memset(out[n..], ' ');
    maskIbans(out);
    return out;
}

/// Every IBAN in `text` made x's (`cardText`): two capital letters that
/// name a country of the IBAN registry and two digits at a word's start,
/// then capitals and digits, in groups of four or not, exactly as many as
/// that country's IBANs have (ISO 13616: `DE` 22, `BE` 16, `PL` 28), when
/// they pass the IBAN's own check (mod 97). Exactly so long: a card
/// number written right after an IBAN (`BE68 5390 0754 7034 4242 4242
/// …`) stays a card's. A card number a reading starts with two letters
/// (`SS55 5555 …`) is no IBAN but one time in a hundred.
fn maskIbans(text: []u8) void {
    var i: usize = 0;
    while (i + 4 <= text.len) : (i += 1) {
        if (i > 0 and std.ascii.isAlphanumeric(text[i - 1])) continue;
        if (!(std.ascii.isUpper(text[i]) and std.ascii.isUpper(text[i + 1]) and std.ascii.isDigit(text[i + 2]) and std.ascii.isDigit(text[i + 3]))) continue;
        const want = ibanLength(text[i .. i + 2]) orelse continue;
        var chars: [34]u8 = undefined;
        @memcpy(chars[0..4], text[i .. i + 4]);
        var n: usize = 4;
        var j = i + 4;
        var group: usize = 4;
        while (j < text.len and n < want) {
            const c = text[j];
            if (std.ascii.isDigit(c) or std.ascii.isUpper(c)) {
                chars[n] = c;
                n += 1;
                group += 1;
                j += 1;
            } else if (c == ' ' and group == 4 and j + 1 < text.len and (std.ascii.isDigit(text[j + 1]) or std.ascii.isUpper(text[j + 1]))) {
                group = 0;
                j += 1;
            } else break;
        }
        if (n != want or !ibanValid(chars[0..n])) continue;
        @memset(text[i..j], 'x');
        i = j;
    }
}

/// The length of a country's IBANs (the IBAN registry, ISO 13616), or
/// null for a pair of letters that names none.
fn ibanLength(country: []const u8) ?usize {
    const Entry = struct { []const u8, u8 };
    const table = [_]Entry{
        .{ "AD", 24 }, .{ "AE", 23 }, .{ "AL", 28 }, .{ "AT", 20 }, .{ "AZ", 28 }, .{ "BA", 20 }, .{ "BE", 16 }, .{ "BG", 22 },
        .{ "BH", 22 }, .{ "BI", 27 }, .{ "BR", 29 }, .{ "BY", 28 }, .{ "CH", 21 }, .{ "CR", 22 }, .{ "CY", 28 }, .{ "CZ", 24 },
        .{ "DE", 22 }, .{ "DJ", 27 }, .{ "DK", 18 }, .{ "DO", 28 }, .{ "EE", 20 }, .{ "EG", 29 }, .{ "ES", 24 }, .{ "FI", 18 },
        .{ "FK", 18 }, .{ "FO", 18 }, .{ "FR", 27 }, .{ "GB", 22 }, .{ "GE", 22 }, .{ "GI", 23 }, .{ "GL", 18 }, .{ "GR", 27 },
        .{ "GT", 28 }, .{ "HN", 28 }, .{ "HR", 21 }, .{ "HU", 28 }, .{ "IE", 22 }, .{ "IL", 23 }, .{ "IQ", 23 }, .{ "IS", 26 },
        .{ "IT", 27 }, .{ "JO", 30 }, .{ "KW", 30 }, .{ "KZ", 20 }, .{ "LB", 28 }, .{ "LC", 32 }, .{ "LI", 21 }, .{ "LT", 20 },
        .{ "LU", 20 }, .{ "LV", 21 }, .{ "LY", 25 }, .{ "MC", 27 }, .{ "MD", 24 }, .{ "ME", 22 }, .{ "MK", 19 }, .{ "MN", 20 },
        .{ "MR", 27 }, .{ "MT", 31 }, .{ "MU", 30 }, .{ "NI", 28 }, .{ "NL", 18 }, .{ "NO", 15 }, .{ "OM", 23 }, .{ "PK", 24 },
        .{ "PL", 28 }, .{ "PS", 29 }, .{ "PT", 25 }, .{ "QA", 29 }, .{ "RO", 24 }, .{ "RS", 22 }, .{ "RU", 33 }, .{ "SA", 24 },
        .{ "SC", 31 }, .{ "SD", 18 }, .{ "SE", 24 }, .{ "SI", 19 }, .{ "SK", 24 }, .{ "SM", 27 }, .{ "SO", 23 }, .{ "ST", 25 },
        .{ "SV", 28 }, .{ "TL", 23 }, .{ "TN", 24 }, .{ "TR", 26 }, .{ "UA", 29 }, .{ "VA", 22 }, .{ "VG", 24 }, .{ "XK", 20 },
        .{ "YE", 30 },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], country)) return e[1];
    return null;
}

/// Whether `iban` (no spaces) passes its check: its first four moved to
/// the end, letters as 10 to 35, the number mod 97 is 1.
fn ibanValid(iban: []const u8) bool {
    var r: u32 = 0;
    for (0..iban.len) |k| {
        const c = iban[(k + 4) % iban.len];
        if (std.ascii.isDigit(c)) {
            r = (r * 10 + (c - '0')) % 97;
        } else r = (r * 100 + (c - 'A' + 10)) % 97;
    }
    return r == 1;
}

pub fn check(a: Allocator, secrets: []const scrub.Secret, text: []const u8) !Checked {
    const c = try checkSecrets(a, secrets, text);
    if (!try hasCard(a, text)) return c;
    return .{ .text = card_said, .found = c.found, .card = true };
}

fn checkSecrets(a: Allocator, secrets: []const scrub.Secret, text: []const u8) !Checked {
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
    for ([_][]const u8{ "tesseract", "headsight", "powershell" }) |name| {
        const e = try testEngine(a, t.io, dir, name);
        try t.expectEqual(switch (name[0]) {
            't' => Kind.tesseract,
            'h' => Kind.headsight,
            else => Kind.windows,
        }, e.kind);
        try t.expectEqualStrings("Invoice 12\n\nTotal: 40.00 zl", try read(a, try testRun(a, e), file));
    }
    // Windows's own: the language goes in a variable, and no language to
    // read with is told apart from a failure
    const ps = try testEngine(a, t.io, dir, "powershell");
    var pr = try testRun(a, ps);
    pr.lang = "pl";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "wl.png", .data = "FAKE-OCR:LANG\\nFAKE-END" });
    try t.expectEqualStrings("lang pl", try read(a, pr, try std.fs.path.join(a, &.{ dir, "wl.png" })));
    try t.expect((try windowsGap(a, try testRun(a, ps))) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "no-ocr-language", .data = "" });
    try t.expectError(error.NoLanguage, read(a, try testRun(a, ps), file));
    try t.expectEqualStrings("Windows has no language installed for text recognition", (try windowsGap(a, try testRun(a, ps))).?);
    // asked for by name: the name is said
    try t.expectEqualStrings("Windows has no text recognition installed for the language pl", (try windowsGap(a, pr)).?);
    try tmp.dir.deleteFile(t.io, "no-ocr-language");
    // the script is whole in what PowerShell is given
    const enc = try encodedCommand(a, "exit 3");
    try t.expectEqualStrings("ZQB4AGkAdAAgADMA", enc);
    // a language reads as one, and never as an option or a path
    for ([_][]const u8{ "eng", "pol+eng", "chi_sim", "en-US", "" }) |l| try t.expect(validLang(l));
    for ([_][]const u8{ "-l", "../x", "eng x", "a/b" }) |l| try t.expect(!validLang(l));
    // a language reaches tesseract (the stand-in says which it was given)
    const e = try testEngine(a, t.io, dir, "tesseract");
    var r = try testRun(a, e);
    r.lang = "pol+eng";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "l.png", .data = "FAKE-OCR:LANG\\nFAKE-END" });
    try t.expectEqualStrings("lang pol+eng", try read(a, r, try std.fs.path.join(a, &.{ dir, "l.png" })));
    // a language tesseract has no data for: the reading fails, and what
    // is missing is said by name with what is there
    try t.expect((try gap(a, r)) == null);
    r.lang = "pol+deu";
    try t.expectError(error.Failed, read(a, r, try std.fs.path.join(a, &.{ dir, "l.png" })));
    try t.expectEqualStrings("tesseract has no data for the language deu (it has eng, osd, pol)", (try gap(a, r)).?);
    r.lang = "nld+deu";
    try t.expectEqualStrings("tesseract has no data for the languages nld, deu (it has eng, osd, pol)", (try gap(a, r)).?);
    // none asked for: it reads with English, which the stand-in has
    try t.expect((try gap(a, try testRun(a, e))) == null);
    // headsight takes no language, and Windows's own is asked its own way
    try t.expect((try gap(a, try testRun(a, try testEngine(a, t.io, dir, "headsight")))) == null);
    try t.expect((try gap(a, pr)) == null);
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
    // a card number only the second reading shows: none of the text, from either reading
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pay.png", .data = "FAKE-OCR:Pay with card\\nExpiry 12 / 34\\nCVC 123\\nFAKE-END FAKE-2ND:Pay with card\\n4242 4242 4242 4242\\nExpiry 12 / 34\\nCVC 123\\nFAKE-END" });
    const pay = (try readChecked(a, hs, &secrets, try std.fs.path.join(a, &.{ dir, "pay.png" }))).?;
    try t.expect(pay.card);
    try t.expect(!pay.found);
    try t.expectEqualStrings(card_said, pay.text);
    for ([_][]const u8{ "4242", "12 / 34", "CVC", "123" }) |no| try t.expect(std.mem.indexOf(u8, pay.text, no) == null);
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
    // nothing installed: none, but on Windows its own is always there
    const bare = find(t.io, a, "", "", dir);
    if (builtin.os.tag == .windows) try t.expect(bare == null or bare.?.kind == .windows) else try t.expect(bare == null);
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
    try t.expectEqual(Kind.windows, find(t.io, a, (try testEngine(a, t.io, dir, "powershell")).path, "", "").?.kind);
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

test "a_card_number_in_read_text_is_found_by_its_check_digit" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Stripe's test number, as a form shows it, with spaces, dashes, none,
    // and the expiry after it
    for ([_][]const u8{ "4242 4242 4242 4242", "4242-4242-4242-4242", "4242424242424242", "Card 4242 4242 4242 4242 12/34", "4242  4242 4242 4242 12 34", "no. 4242 4242 4242 4242 34" }) |line| {
        try t.expect(try hasCard(t.allocator, line));
        const got = try check(a, &.{}, try std.fmt.allocPrint(a, "Pay\n{s}\nTotal 42.00", .{line}));
        try t.expect(got.card);
        try t.expect(!got.found);
        try t.expectEqualStrings(card_said, got.text);
    }
    // check digit wrong, too short, too long, or cut by a letter: passes
    for ([_][]const u8{ "1234 5678 9012 3456", "4242 4242 4242 4241", "4242 4242 424", "42424242424242424242", "4242 4242 x 4242 4242", "Order 2026-12-18 14:03", "+48 600 123 456", "4242 4242-4242 4242", "4242 4242 4242 42424" }) |line| {
        try t.expect(!try hasCard(t.allocator, line));
        const got = try check(a, &.{}, line);
        try t.expect(!got.card);
        try t.expectEqualStrings(line, got.text);
    }
    // with a stored secret on another line: both found
    const both = try check(a, &.{.{ .name = "bank", .value = "Zx0lI5-Qb81OsS2k" }}, "key Zx0lI5-Qb81OsS2k\n4242 4242 4242 4242");
    try t.expect(both.found and both.card);
    try t.expectEqualStrings(card_said, both.text);
}

test "card_numbers_are_found_in_every_shape_a_card_or_a_form_writes_them" {
    // the networks' test numbers: 16 in fours, American Express 4-6-5,
    // Diners Club 4-6-4, spaced, dashed, run together
    for ([_][]const u8{
        "5555 5555 5555 4444",   "5555-5555-5555-4444", "3782 822463 10005", "3782-822463-10005", "378282246310005",
        "3056 930902 5904",      "6011 1111 1111 1117", "2223 0031 2200 3222", "6011  1111  1111  1117",
        // a reading's letters for digits: O, l, I, S, B
        "3782 822463 1OOO5",     "5S55 5555 5555 4444", "4242 4242 4242 4242 O5/27",
        // and |, Z, o, as `fold` takes them
        "Z223 0031 2200 3222",   "3782 822463 1ooo5",   "4242 4242 4242 4Z4Z",
        // American Express in fours (4-4-4-3), 14 digits in 4-4-4-2, 13
        // in 4-4-4-1, and a reading that dropped a space
        "3782 8224 6310 005",    "3056 9309 0259 04",   "4222 2222 2222 2",
        "4242 4242 42424242",    "42424242 42424242",   "4242 42424242 4242",
        // a border read as a letter against the number
        "I4242 4242 4242 4242",  "4242 4242 4242 4242l", "|4242 4242 4242 4242|",
        "l3782 8224 6310 005I",
    }) |line| {
        if (!try hasCard(t.allocator, line)) {
            std.debug.print("not found: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
    // a first digit no network uses, separators mixed, a letter that
    // stands alone
    for ([_][]const u8{ "7992 7398 7130", "0000 0000 0000 0000", "8000 0000 0000 0002", "5555 5555-5555 4444", "SSSS SSSS SSSS 4444" }) |line| {
        if (try hasCard(t.allocator, line)) {
            std.debug.print("found: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
    // groups shorter than four before the last one: a year and a table's
    // numbers, whatever their check digit says
    for ([_][]const u8{ "2026 15 300 42 7 99 1", "4242 42 4242 4242 42", "3782 1 8224 6310 005" }) |line| {
        if (try hasCard(t.allocator, line)) {
            std.debug.print("found: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
}

test "a_card_number_broken_over_lines_or_written_in_other_spaces_dashes_digits_or_letters_is_found" {
    // 2026-12-20 audit: each of these was missed
    for ([_][]const u8{
        "4242 4242\n4242 4242",
        "4242\n4242\n4242\n4242",
        "4242 4242\r\n4242 4242",
        "G011 1111 1111 1117",
        "s555 5555 5555 4444",
        "SS55 5555 5555 4444",
        "4242 4242 4242 4z4z",
        "4242\u{00A0}4242\u{00A0}4242\u{00A0}4242",
        "4242\u{202F}4242\u{202F}4242\u{202F}4242",
        "4242\u{2013}4242\u{2013}4242\u{2013}4242",
        "\u{FF14}\u{FF12}\u{FF14}\u{FF12} \u{FF14}\u{FF12}\u{FF14}\u{FF12} \u{FF14}\u{FF12}\u{FF14}\u{FF12} \u{FF14}\u{FF12}\u{FF14}\u{FF12}",
        "4242.4242.4242.4242",
        "4242   4242   4242   4242",
        "Card number\n5555 5555\n5555 4444\nExpires 12/34",
    }) |line| {
        if (!try hasCard(t.allocator, line)) {
            std.debug.print("not found: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
}

test "an_iban_or_a_list_of_years_is_no_card_number" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        "IBAN DE89 3704 0044 0532 0130 00",
        "DE89370400440532013000",
        "GB29 NWBK 6016 1331 9268 19",
        "PL61 1090 1014 0000 0712 1981 2874",
        "2021\n2022\n2023\n2024",
        "2024 2025 2026 2027",
        "Years: 2001 2002 2003 2004 2005",
    }) |line| {
        if (try hasCard(a, line)) {
            std.debug.print("found: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
    // German IBANs at random, with their right check digits: none (the
    // audit found 14 in 100 read as a card)
    var prng: std.Random.DefaultPrng = .init(1220);
    const rnd = prng.random();
    var found: usize = 0;
    for (0..20_000) |_| {
        var bban: [18]u8 = undefined;
        for (&bban) |*d| d.* = '0' + rnd.intRangeAtMost(u8, 0, 9);
        var r: u32 = 0;
        for (bban) |d| r = (r * 10 + (d - '0')) % 97;
        for ("131400") |d| r = (r * 10 + (d - '0')) % 97;
        const line = try std.fmt.allocPrint(a, "IBAN: DE{d:0>2} {s} {s} {s} {s} {s}", .{ 98 - r, bban[0..4], bban[4..8], bban[8..12], bban[12..16], bban[16..18] });
        if (try hasCard(a, line)) found += 1;
    }
    try t.expectEqual(0, found);
}

test "a_card_number_written_right_after_an_iban_is_found" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // a Belgian IBAN (16 long) and then a card's number: the IBAN's mask
    // stops at 16, so the card stays (the review found 9 in 100 hidden
    // when the mask ran on to the longest that passed mod 97)
    var prng: std.Random.DefaultPrng = .init(1221);
    const rnd = prng.random();
    var missed: usize = 0;
    for (0..2_000) |_| {
        var bban: [12]u8 = undefined;
        for (&bban) |*d| d.* = '0' + rnd.intRangeAtMost(u8, 0, 9);
        var r: u32 = 0;
        for (bban) |d| r = (r * 10 + (d - '0')) % 97;
        for ("111400") |d| r = (r * 10 + (d - '0')) % 97;
        const line = try std.fmt.allocPrint(a, "BE{d:0>2} {s} {s} {s} 4242 4242 4242 4242", .{ 98 - r, bban[0..4], bban[4..8], bban[8..12] });
        if (!try hasCard(a, line)) missed += 1;
    }
    try t.expectEqual(0, missed);
    // the IBAN alone is still no card
    try t.expect(!try hasCard(a, "BE68 5390 0754 7034"));
    // a pair of letters no country's IBANs have is never masked
    try t.expect(ibanLength("ZZ") == null);
    try t.expectEqual(28, ibanLength("PL").?);
}

test "a_calendars_or_a_tables_numbers_are_no_card_number" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // every month of 2026 to 2028 as a calendar shows it, weeks in rows
    var months: usize = 0;
    var year: u32 = 2026;
    while (year <= 2028) : (year += 1) {
        var month: u32 = 1;
        while (month <= 12) : (month += 1) {
            const days: u32 = switch (month) {
                2 => if (year % 4 == 0) 29 else 28,
                4, 6, 9, 11 => 30,
                else => 31,
            };
            var text: std.ArrayList(u8) = .empty;
            try text.print(a, "{d} {d}\nMo Tu We Th Fr Sa Su\n", .{ month, year });
            const lead = (month * 3 + year) % 7;
            for (0..lead) |_| try text.appendSlice(a, "   ");
            var d: u32 = 1;
            while (d <= days) : (d += 1) {
                try text.print(a, "{d:>2} ", .{d});
                if ((lead + d) % 7 == 0) try text.append(a, '\n');
            }
            if (try hasCard(t.allocator, text.items)) {
                std.debug.print("a calendar read as a card:\n{s}\n", .{text.items});
                return error.TestUnexpectedResult;
            }
            months += 1;
        }
    }
    try t.expectEqual(36, months);
    // a table's rows of eight numbers of 1 to 999, spaced and dashed, every
    // other one after a year
    var prng: std.Random.DefaultPrng = .init(1219);
    const rnd = prng.random();
    for (0..4000) |row| {
        var text: std.ArrayList(u8) = .empty;
        if (row % 2 == 1) try text.print(a, "{d} ", .{rnd.intRangeAtMost(u32, 2000, 2099)});
        for (0..8) |k| {
            if (k > 0) try text.appendSlice(a, if (row % 3 == 0) "-" else if (row % 3 == 1) " " else "  ");
            try text.print(a, "{d}", .{rnd.intRangeAtMost(u32, 1, 999)});
        }
        if (try hasCard(t.allocator, text.items)) {
            std.debug.print("a table row read as a card: {s}\n", .{text.items});
            return error.TestUnexpectedResult;
        }
    }
}

/// What Windows PowerShell runs to draw the picture the next test reads.
const draw_script =
    \\$ErrorActionPreference = 'Stop'
    \\Add-Type -AssemblyName System.Drawing
    \\$b = New-Object System.Drawing.Bitmap 1200, 300
    \\$g = [System.Drawing.Graphics]::FromImage($b)
    \\$g.Clear([System.Drawing.Color]::White)
    \\$f = New-Object System.Drawing.Font 'Arial', 64
    \\$g.DrawString('Invoice 4821', $f, [System.Drawing.Brushes]::Black, 40, 80)
    \\$b.Save($env:HARNESS_OCR_FILE, [System.Drawing.Imaging.ImageFormat]::Png)
    \\
;

// The real thing, on Windows only: a picture drawn by Windows PowerShell
// and read back by Windows's own recognition. It says what the machine
// gave (a line on stderr) and is skipped where the picture is not drawn
// or not read (a machine may have no language for it); a reading without
// the drawn words fails. It read them on GitHub's Windows machine
// (Windows Server 2025) on 2026-12-15.
/// A made-up invoice as a picture (640x210, drawn once on a Mac): three
/// printed lines, "Invoice 4821", "Total due: 40.00", "Pay by 14 January".
pub const invoice_png = @embedFile("testdata/invoice.png");

test "the_programs_installed_on_this_machine_read_a_real_picture" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "invoice.png", .data = invoice_png });
    const file = try std.fs.path.join(a, &.{ dir, "invoice.png" });
    const path_var = t.environ.getAlloc(a, "PATH") catch return error.SkipZigTest;
    var engines: std.ArrayList(Engine) = .empty;
    if (util.findProgram(t.io, a, "tesseract", "", "", path_var)) |p| try engines.append(a, .{ .path = p, .kind = .tesseract });
    if (builtin.os.tag == .macos) if (util.findProgram(t.io, a, "headsight", "", "", path_var)) |p| {
        if (readsFiles(t.io, a, p)) try engines.append(a, .{ .path = p, .kind = .headsight });
    };
    // neither is installed here: nothing to run (Windows's own has its test below)
    if (engines.items.len == 0) return error.SkipZigTest;
    for (engines.items) |e| {
        var said: []const u8 = "";
        var run = try testRun(a, e);
        run.path_var = path_var;
        run.said = &said;
        const text = read(a, run, file) catch |err| {
            std.debug.print("{s} did not read the picture ({s}): {s}\n", .{ e.path, @errorName(err), said });
            return err;
        };
        for ([_][]const u8{ "Invoice 4821", "Total due: 40.00", "Pay by 14 January" }) |line| {
            if (std.mem.indexOf(u8, text, line) == null) {
                std.debug.print("{s} read \"{s}\", without the line \"{s}\"\n", .{ e.path, text, line });
                return error.TestUnexpectedResult;
            }
        }
        // a stored secret in it is found by the same reading
        const c = (try readChecked(a, run, &.{.{ .name = "invoice", .value = "4821" }}, file)).?;
        try t.expect(c.found);
        try t.expect(std.mem.indexOf(u8, c.text, "Invoice [secret:invoice]") != null);
        // the real tesseract asked for a language nobody has: what it
        // says of its languages is understood here
        if (e.kind == .tesseract) {
            try t.expect((try gap(a, run)) == null);
            var other = run;
            other.lang = "zzz";
            try t.expectError(error.Failed, read(a, other, file));
            const why = (try gap(a, other)) orelse {
                std.debug.print("{s} --list-langs was not understood\n", .{e.path});
                return error.TestUnexpectedResult;
            };
            if (!std.mem.startsWith(u8, why, "tesseract has no data for the language zzz (it has ") or std.mem.indexOf(u8, why, "eng") == null) {
                std.debug.print("said of the language zzz: {s}\n", .{why});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "windows_own_recognition_reads_a_picture_drawn_here" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const ps = windowsPowerShell(t.io, a) orelse {
        std.debug.print("windows ocr: no Windows PowerShell\n", .{});
        return error.SkipZigTest;
    };
    const file = try std.fs.path.join(a, &.{ dir, "drawn.png" });
    var m = try t.environ.createMap(a);
    var vars = std.process.Environ.Map.init(a);
    for (try util.pickVars(a, &m, util.system_var_names)) |v| try vars.put(v.name, v.value);
    try vars.put("HARNESS_OCR_FILE", file);
    const drawn = std.process.run(a, t.io, .{
        .argv = &.{ ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", try encodedCommand(a, draw_script) },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 14),
        .stderr_limit = .limited(1 << 14),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    }) catch |e| {
        std.debug.print("windows ocr: the picture was not drawn ({s})\n", .{@errorName(e)});
        return error.SkipZigTest;
    };
    _ = Io.Dir.cwd().statFile(t.io, file, .{}) catch {
        std.debug.print("windows ocr: the picture was not drawn: {s}\n", .{util.cut(drawn.stderr, 400)});
        return error.SkipZigTest;
    };
    var said: []const u8 = "";
    var run = try testRun(a, .{ .path = ps, .kind = .windows });
    run.said = &said;
    run.seconds = 60;
    const text = read(a, run, file) catch |e| {
        std.debug.print("windows ocr: not read ({s}): {s}\n", .{ @errorName(e), said });
        return error.SkipZigTest;
    };
    std.debug.print("windows ocr: read \"{s}\"\n", .{util.cut(text, 200)});
    try t.expect(std.mem.indexOf(u8, try fold(a, text), try fold(a, "Invoice 4821")) != null);
}
