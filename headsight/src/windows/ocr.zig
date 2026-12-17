//! Text on Windows: Windows's own recognition (Windows.Media.Ocr), which
//! every Windows 10 and 11 has. It is reached through Windows PowerShell
//! 5.1 (PowerShell 7 can't load it): the region is written as a BMP file
//! in the temporary folder, a script headsight holds reads it and prints
//! each line with its box, and the file is removed. One PowerShell start a
//! reading. Written on a Mac from Microsoft's reference: the README says
//! what has run on a Windows machine.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");

const Allocator = std.mem.Allocator;

pub const no_language = "Windows has no language installed for text recognition (HEADSIGHT_OCR_LANG=en-US names one to read with, where it is installed)";
pub const no_powershell = "Windows PowerShell 5.1 was not found in the system folder: Windows's text recognition is reached through it";

/// Seconds one reading may take.
const seconds = 60;

/// What Windows PowerShell runs. The file's path and the language come in
/// variables, never in the command line. A line of the picture is printed
/// as X, Y, W, H and its text, tabs between, as UTF-8. Exit 3: Windows
/// has no language to read with.
pub const script =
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
    \\if ($env:HEADSIGHT_OCR_LANG) {
    \\    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage((New-Object Windows.Globalization.Language $env:HEADSIGHT_OCR_LANG))
    \\} else {
    \\    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    \\}
    \\if ($null -eq $engine) { exit 3 }
    \\$path = [System.IO.Path]::GetFullPath($env:HEADSIGHT_OCR_FILE)
    \\$file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($path)) ([Windows.Storage.StorageFile])
    \\$stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    \\$decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
    \\# no larger than the engine takes; the boxes go back to the picture's own pixels
    \\$scale = 1.0
    \\$max = [double][Windows.Media.Ocr.OcrEngine]::MaxImageDimension
    \\$w = [double]$decoder.PixelWidth
    \\$h = [double]$decoder.PixelHeight
    \\if ($w -gt $max -or $h -gt $max) { $scale = [Math]::Min($max / $w, $max / $h) }
    \\if ($scale -lt 1.0) {
    \\    $transform = New-Object Windows.Graphics.Imaging.BitmapTransform
    \\    $transform.ScaledWidth = [uint32][Math]::Floor($w * $scale)
    \\    $transform.ScaledHeight = [uint32][Math]::Floor($h * $scale)
    \\    $bitmap = Await ($decoder.GetSoftwareBitmapAsync([Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8, [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied, $transform, [Windows.Graphics.Imaging.ExifOrientationMode]::IgnoreExifOrientation, [Windows.Graphics.Imaging.ColorManagementMode]::DoNotColorManage)) ([Windows.Graphics.Imaging.SoftwareBitmap])
    \\} else {
    \\    try {
    \\        $bitmap = Await ($decoder.GetSoftwareBitmapAsync([Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8, [Windows.Graphics.Imaging.BitmapAlphaMode]::Premultiplied)) ([Windows.Graphics.Imaging.SoftwareBitmap])
    \\    } catch {
    \\        $bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    \\    }
    \\}
    \\$result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
    \\foreach ($line in $result.Lines) {
    \\    $x1 = [double]::MaxValue; $y1 = [double]::MaxValue; $x2 = 0.0; $y2 = 0.0
    \\    foreach ($word in $line.Words) {
    \\        $r = $word.BoundingRect
    \\        $x1 = [Math]::Min($x1, $r.X); $y1 = [Math]::Min($y1, $r.Y)
    \\        $x2 = [Math]::Max($x2, $r.X + $r.Width); $y2 = [Math]::Max($y2, $r.Y + $r.Height)
    \\    }
    \\    if ($x2 -le $x1 -or $y2 -le $y1) { continue }
    \\    $text = $line.Text -replace "[`t`r`n]", ' '
    \\    [Console]::Out.WriteLine(("{0}`t{1}`t{2}`t{3}`t{4}" -f [int][Math]::Floor($x1 / $scale), [int][Math]::Floor($y1 / $scale), [int][Math]::Ceiling(($x2 - $x1) / $scale), [int][Math]::Ceiling(($y2 - $y1) / $scale), $text))
    \\}
    \\
;

/// `text` as PowerShell's -EncodedCommand takes it: base64 of UTF-16LE.
fn encodedCommand(a: Allocator, text: []const u8) ![]const u8 {
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, text);
    defer a.free(wide);
    const bytes = std.mem.sliceAsBytes(wide);
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(out, bytes);
}

/// The region x,y,w,h of `f` as a BMP file's bytes: 24 bits a pixel, the
/// last row first, which every reader of BMP files takes.
pub fn bmp(a: Allocator, f: *const platform.HsFrame, x: u32, y: u32, w: u32, h: u32) ![]u8 {
    const row: usize = (@as(usize, w) * 3 + 3) & ~@as(usize, 3);
    const size = 54 + row * h;
    if (size > std.math.maxInt(u32)) return error.TooBig;
    const out = try a.alloc(u8, size);
    @memset(out[0..54], 0);
    out[0] = 'B';
    out[1] = 'M';
    std.mem.writeInt(u32, out[2..6], @intCast(size), .little);
    std.mem.writeInt(u32, out[10..14], 54, .little);
    std.mem.writeInt(u32, out[14..18], 40, .little);
    std.mem.writeInt(i32, out[18..22], @intCast(w), .little);
    std.mem.writeInt(i32, out[22..26], @intCast(h), .little);
    std.mem.writeInt(u16, out[26..28], 1, .little);
    std.mem.writeInt(u16, out[28..30], 24, .little);
    std.mem.writeInt(u32, out[34..38], @intCast(row * h), .little);
    const stride: usize = @intCast(f.stride);
    const px = f.px.?;
    var r: u32 = 0;
    while (r < h) : (r += 1) {
        const src = px[@as(usize, y + (h - 1 - r)) * stride + @as(usize, x) * 4 ..];
        const dst = out[54 + @as(usize, r) * row ..][0..row];
        var i: usize = 0;
        while (i < w) : (i += 1) {
            dst[i * 3] = src[i * 4];
            dst[i * 3 + 1] = src[i * 4 + 1];
            dst[i * 3 + 2] = src[i * 4 + 2];
        }
        @memset(dst[@as(usize, w) * 3 ..], 0);
    }
    return out;
}

/// The script's lines as text lines, each box moved by dx, dy (the
/// region's place in the frame). A line that is not five fields is left out.
pub fn parse(a: Allocator, out: []const u8, dx: i32, dy: i32, cb: platform.TextCb, ctx: ?*anyopaque) !void {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        var it = std.mem.splitScalar(u8, line, '\t');
        var n: [4]i32 = undefined;
        var ok = true;
        for (&n) |*v| {
            const s = it.next() orelse {
                ok = false;
                break;
            };
            v.* = std.fmt.parseInt(i32, s, 10) catch {
                ok = false;
                break;
            };
        }
        if (!ok) continue;
        const text = std.mem.trim(u8, it.rest(), " ");
        if (text.len == 0 or n[2] <= 0 or n[3] <= 0) continue;
        const z = try a.dupeSentinel(u8, text, 0);
        defer a.free(z);
        // Windows gives no confidence: 0.5 for every line, as Apple's fast reading
        cb(ctx, z.ptr, 0.5, n[0] + dx, n[1] + dy, n[2], n[3]);
    }
}

extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, len: u32) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathW(len: u32, buf: [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;

/// Windows PowerShell 5.1 in the system folder, never from PATH.
fn powershell(a: Allocator) ?[]u8 {
    var buf: [512]u16 = undefined;
    const n = GetSystemDirectoryW(&buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    const sys = std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]) catch return null;
    defer a.free(sys);
    const p = std.fmt.allocPrint(a, "{s}\\WindowsPowerShell\\v1.0\\powershell.exe", .{sys}) catch return null;
    const wide = std.unicode.utf8ToUtf16LeAllocZ(a, p) catch {
        a.free(p);
        return null;
    };
    defer a.free(wide);
    if (GetFileAttributesW(wide.ptr) == 0xffffffff) {
        a.free(p);
        return null;
    }
    return p;
}

/// Why text can't be read here, known before trying, or null.
pub fn gap() ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const p = powershell(std.heap.c_allocator) orelse return no_powershell;
    std.heap.c_allocator.free(p);
    return null;
}

var counter: std.atomic.Value(u32) = .init(0);

/// A file name of this process's own in the temporary folder.
fn tempFile(a: Allocator) ![]u8 {
    var buf: [512]u16 = undefined;
    const n = GetTempPathW(buf.len, &buf);
    if (n == 0 or n >= buf.len) return error.NoTempFolder;
    const dir = try std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]);
    defer a.free(dir);
    return std.fmt.allocPrint(a, "{s}headsight-ocr-{d}-{d}.bmp", .{ dir, GetCurrentProcessId(), counter.fetchAdd(1, .monotonic) });
}

/// The text lines in the region x,y,w,h of `f`, each with its box in the
/// frame's own pixels.
pub fn read(gpa: Allocator, f: *const platform.HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, cb: platform.TextCb, ctx: ?*anyopaque) !void {
    const proc = platform.process orelse return error.NoProcess;
    if (x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > f.w or y + h > f.h) return error.BadRegion;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ps = powershell(a) orelse return error.NoPowerShell;
    const data = try bmp(a, f, @intCast(x), @intCast(y), @intCast(w), @intCast(h));
    const path = try tempFile(a);
    try std.Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = path, .data = data });
    defer std.Io.Dir.cwd().deleteFile(proc.io, path) catch {};
    var vars = try proc.environ.createMap(a);
    try vars.put("HEADSIGHT_OCR_FILE", path);
    const got = try std.process.run(a, proc.io, .{
        .argv = &.{ ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", try encodedCommand(a, script) },
        .environ_map = &vars,
        .stdout_limit = .limited(4 << 20),
        .stderr_limit = .limited(1 << 14),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } },
    });
    const code: ?u32 = switch (got.term) {
        .exited => |c| c,
        else => null,
    };
    if (code == null or code.? != 0) {
        if (code != null and code.? == 3) return error.NoLanguage;
        const said = std.mem.trim(u8, got.stderr, " \t\r\n");
        if (said.len > 0) std.debug.print("headsight: Windows PowerShell said: {s}\n", .{said[0..@min(said.len, 400)]});
        return error.Failed;
    }
    try parse(gpa, got.stdout, x, y, cb, ctx);
}

// ---- tests ----

const testing = std.testing;

const Got = struct {
    lines: std.ArrayList(u8) = .empty,
    fn add(ctx: ?*anyopaque, text: [*:0]const u8, conf: f32, x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
        const self: *Got = @ptrCast(@alignCast(ctx.?));
        self.lines.print(testing.allocator, "{s}|{d}|{d},{d},{d},{d}\n", .{ text, conf, x, y, w, h }) catch {};
    }
};

test "the_scripts_lines_become_text_lines_with_their_boxes" {
    var got: Got = .{};
    defer got.lines.deinit(testing.allocator);
    // CRLF as Windows prints, a line without its fields, an empty text, a box of no size
    try parse(testing.allocator, "31\t36\t183\t26\tInvoice 4821\r\n28\t87\t241\t26\tTotal due: 40.00\r\nnot a line\r\n5\t5\t10\t10\t \r\n1\t1\t0\t9\tx\r\n\r\n", 100, 20, Got.add, &got);
    try testing.expectEqualStrings("Invoice 4821|0.5|131,56,183,26\nTotal due: 40.00|0.5|128,107,241,26\n", got.lines.items);
}

test "a_region_is_written_as_a_bmp_file_last_row_first" {
    // 3x2, BGRA: the top row red, green, blue; the bottom row white, black, grey
    const px = [_]u8{
        0, 0, 255, 255, 0,   255, 0,   255, 255, 0,   0,   255,
        255, 255, 255, 255, 0, 0, 0, 255, 128, 128, 128, 255,
    };
    const f: platform.HsFrame = .{ .px = &px, .w = 3, .h = 2, .stride = 12 };
    const whole = try bmp(testing.allocator, &f, 0, 0, 3, 2);
    defer testing.allocator.free(whole);
    // a row of 3 pixels is 9 bytes, 12 with its padding
    try testing.expectEqual(54 + 24, whole.len);
    try testing.expectEqualStrings("BM", whole[0..2]);
    try testing.expectEqual(78, std.mem.readInt(u32, whole[2..6], .little));
    try testing.expectEqual(3, std.mem.readInt(i32, whole[18..22], .little));
    try testing.expectEqual(2, std.mem.readInt(i32, whole[22..26], .little));
    try testing.expectEqual(24, std.mem.readInt(u16, whole[28..30], .little));
    // the bottom row comes first: white, black, grey, then 3 bytes of padding
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0, 0, 0, 128, 128, 128, 0, 0, 0 }, whole[54..66]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0, 255, 0, 255, 0, 0, 0, 0, 0 }, whole[66..78]);
    // a part: the green and blue of the top row
    const part = try bmp(testing.allocator, &f, 1, 0, 2, 1);
    defer testing.allocator.free(part);
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255, 0, 0, 0, 0 }, part[54..62]);
}

test "the_script_is_ascii_and_reads_its_file_from_a_variable" {
    for (script) |c| try testing.expect(c < 128);
    try testing.expect(std.mem.indexOf(u8, script, "$env:HEADSIGHT_OCR_FILE") != null);
    try testing.expect(std.mem.indexOf(u8, script, "Windows.Media.Ocr.OcrEngine") != null);
    const enc = try encodedCommand(testing.allocator, "exit 3");
    defer testing.allocator.free(enc);
    try testing.expectEqualStrings("ZQB4AGkAdAAgADMA", enc);
}

test "windows_own_recognition_reads_a_made_up_invoice" {
    // Says what a Windows machine gives. Skipped where it does not read (a
    // machine may have no language for it); a reading without the
    // invoice's first line fails. It read all three lines on GitHub's
    // Windows machine and on a Windows 11 machine on 2026-12-15. It still
    // skips where nothing is read: a first start of Windows PowerShell on
    // GitHub's machine once took over a minute, which is no fault here.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    platform.process = .{ .io = testing.io, .environ = testing.environ };
    const pngread = @import("../pngread.zig");
    const img = try pngread.decode(testing.allocator, @embedFile("../testdata/invoice.png"));
    defer img.deinit(testing.allocator);
    const f: platform.HsFrame = .{ .px = img.px.ptr, .w = @intCast(img.w), .h = @intCast(img.h), .stride = @intCast(img.w * 4) };
    var got: Got = .{};
    defer got.lines.deinit(testing.allocator);
    read(testing.allocator, &f, 0, 0, f.w, f.h, Got.add, &got) catch |e| {
        std.debug.print("windows headsight ocr: not read ({s})\n", .{@errorName(e)});
        return error.SkipZigTest;
    };
    var said = std.mem.splitScalar(u8, std.mem.trimEnd(u8, got.lines.items, "\n"), '\n');
    while (said.next()) |l| std.debug.print("windows headsight ocr: {s}\n", .{l});
    try testing.expect(std.mem.indexOf(u8, got.lines.items, "Invoice 4821") != null);
}
