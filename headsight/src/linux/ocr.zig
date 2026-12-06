//! Text recognition on Linux: tesseract, run as a separate program when it
//! is installed. The region goes to it as a grey PGM file scaled up (screen
//! text is small for tesseract); its TSV answer is turned into lines with a
//! box each, in source pixels.
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const platform = @import("../platform.zig");

pub const not_installed = "text recognition on Linux runs tesseract, which is not installed: sudo apt install tesseract-ocr (or set HEADSIGHT_TESSERACT to the program)";

fn executable(path: [:0]const u8) bool {
    return std.os.linux.errno(std.os.linux.access(path.ptr, 1)) == .SUCCESS; // X_OK
}

/// The tesseract program: $HEADSIGHT_TESSERACT, else `tesseract` on PATH.
pub fn program(buf: *[4096]u8) ?[:0]const u8 {
    if (sys.getenv("HEADSIGHT_TESSERACT")) |p| {
        const z = std.fmt.bufPrintSentinel(buf, "{s}", .{p}, 0) catch return null;
        return if (executable(z)) z else null;
    }
    var it = std.mem.splitScalar(u8, sys.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const z = std.fmt.bufPrintSentinel(buf, "{s}/tesseract", .{dir}, 0) catch continue;
        if (executable(z)) return z;
    }
    return null;
}

pub fn gap() ?[]const u8 {
    var buf: [4096]u8 = undefined;
    return if (program(&buf) == null) not_installed else null;
}

pub const Line = struct { text: []u8, conf: f32, x: i32, y: i32, w: i32, h: i32 };

/// Lines from tesseract's TSV: the words (level 5) of each block, paragraph
/// and line joined with spaces, their boxes united. Lines whose mean
/// confidence is under 30 are left out (borders and icons read as letters).
pub fn parseTsv(alloc: std.mem.Allocator, tsv: []const u8, out: *std.ArrayList(Line)) !void {
    var key: [4]i32 = .{ -1, -1, -1, -1 };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var conf_sum: f32 = 0;
    var words: u32 = 0;
    var box: [4]i32 = undefined; // x0 y0 x1 y1
    var rows = std.mem.splitScalar(u8, tsv, '\n');
    _ = rows.next(); // header
    while (true) {
        const row_opt = rows.next();
        var cols: [12][]const u8 = undefined;
        var n: usize = 0;
        var level: i32 = 0;
        if (row_opt) |row| {
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, row, "\r"), '\t');
            while (it.next()) |c| : (n += 1) {
                if (n == 12) break;
                cols[n] = c;
            }
            if (n < 12) continue;
            level = std.fmt.parseInt(i32, cols[0], 10) catch continue;
            if (level != 5) continue;
        }
        const word = if (row_opt != null) std.mem.trim(u8, cols[11], " ") else "";
        const conf: f32 = if (row_opt != null) std.fmt.parseFloat(f32, cols[10]) catch -1 else -1;
        var this: [4]i32 = .{ -1, -1, -1, -1 };
        if (row_opt != null) for (0..4) |k| {
            this[k] = std.fmt.parseInt(i32, cols[1 + k], 10) catch -1;
        };
        // a new line (or the end): hand over the one collected
        if (row_opt == null or !std.mem.eql(i32, &this, &key)) {
            if (words > 0 and conf_sum / @as(f32, @floatFromInt(words)) >= 30) {
                const t = try alloc.dupe(u8, text.items);
                errdefer alloc.free(t);
                try out.append(alloc, .{ .text = t, .conf = conf_sum / @as(f32, @floatFromInt(words)) / 100, .x = box[0], .y = box[1], .w = box[2] - box[0], .h = box[3] - box[1] });
            }
            text.clearRetainingCapacity();
            conf_sum = 0;
            words = 0;
            key = this;
        }
        if (row_opt == null) break;
        if (word.len == 0 or conf < 0) continue;
        const l = std.fmt.parseInt(i32, cols[6], 10) catch continue;
        const t = std.fmt.parseInt(i32, cols[7], 10) catch continue;
        const w = std.fmt.parseInt(i32, cols[8], 10) catch continue;
        const h = std.fmt.parseInt(i32, cols[9], 10) catch continue;
        if (words == 0) {
            box = .{ l, t, l + w, t + h };
        } else {
            try text.append(alloc, ' ');
            box = .{ @min(box[0], l), @min(box[1], t), @max(box[2], l + w), @max(box[3], t + h) };
        }
        try text.appendSlice(alloc, word);
        conf_sum += conf;
        words += 1;
    }
}

/// Grey PGM of region x,y,w,h of `f`, `scale` times larger, dark text on a
/// light ground (a dark region is inverted: tesseract reads that better).
pub fn pgm(alloc: std.mem.Allocator, f: *const platform.HsFrame, x: u32, y: u32, w: u32, h: u32, scale: u32) ![]u8 {
    const ow = w * scale;
    const oh = h * scale;
    var head_buf: [48]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "P5\n{d} {d}\n255\n", .{ ow, oh }) catch unreachable;
    const out = try alloc.alloc(u8, head.len + @as(usize, ow) * oh);
    @memcpy(out[0..head.len], head);
    const body = out[head.len..];
    const px = f.px.?;
    const stride: usize = @intCast(f.stride);
    var sum: u64 = 0;
    const row = try alloc.alloc(u8, w);
    defer alloc.free(row);
    for (0..h) |yy| {
        for (0..w) |xx| {
            const p = px[(y + yy) * stride + (x + xx) * 4 ..][0..4]; // B G R A
            const g: u8 = @intCast((@as(u32, p[2]) * 299 + @as(u32, p[1]) * 587 + @as(u32, p[0]) * 114) / 1000);
            row[xx] = g;
            sum += g;
        }
        for (0..scale) |sy| {
            const dst = body[(yy * scale + sy) * ow ..][0..ow];
            for (0..w) |xx| @memset(dst[xx * scale ..][0..scale], row[xx]);
        }
    }
    if (w * h > 0 and sum / (@as(u64, w) * h) < 128) for (body) |*b| {
        b.* = 255 - b.*;
    };
    return out;
}

/// Runs `argv` with stdout and stderr to /dev/null; true when it exits 0.
fn run(argv: [*:null]const ?[*:0]const u8, timeout_ms: u64) bool {
    // tesseract's OpenMP threads cost more than they give on small pictures
    var env: std.ArrayList(?[*:0]const u8) = .empty;
    defer env.deinit(std.heap.c_allocator);
    var have_omp = false;
    var i: usize = 0;
    while (std.c.environ[i]) |e| : (i += 1) {
        if (std.mem.startsWith(u8, std.mem.span(e), "OMP_THREAD_LIMIT=")) have_omp = true;
        env.append(std.heap.c_allocator, e) catch return false;
    }
    if (!have_omp) env.append(std.heap.c_allocator, "OMP_THREAD_LIMIT=1") catch return false;
    env.append(std.heap.c_allocator, null) catch return false;
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(env.items.ptr);

    const pid = std.c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        const linux = std.os.linux;
        const nul = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(nul) == .SUCCESS) {
            _ = linux.dup2(@intCast(nul), 1);
            _ = linux.dup2(@intCast(nul), 2);
        }
        _ = std.c.execve(argv[0].?, argv, envp);
        linux.exit(127);
    }
    const deadline = sys.nowMs() + timeout_ms;
    var status: c_int = 0;
    while (true) {
        const r = std.c.waitpid(pid, &status, 1); // WNOHANG
        if (r == pid) break;
        if (r < 0) return false;
        if (sys.nowMs() > deadline) {
            _ = std.c.kill(pid, .KILL);
            _ = std.c.waitpid(pid, &status, 0);
            return false;
        }
        sys.sleepMs(10);
    }
    const st: u32 = @bitCast(status);
    return st & 0x7f == 0 and (st >> 8) & 0xff == 0;
}

/// Reads the text in x,y,w,h of `f` and hands each line to `cb`, in frame coordinates.
pub fn read(alloc: std.mem.Allocator, f: *const platform.HsFrame, x: c_int, y: c_int, w: c_int, h: c_int, accurate: bool, cb: platform.TextCb, ctx: ?*anyopaque) !void {
    var prog_buf: [4096]u8 = undefined;
    const prog = program(&prog_buf) orelse return why.set(not_installed, .{});
    if (w <= 0 or h <= 0) return;
    const uw: u32 = @intCast(w);
    const uh: u32 = @intCast(h);
    // 3 times (4 with --accurate), less for large regions: at most about 40 megapixels
    var scale: u32 = if (accurate) 4 else 3;
    while (scale > 1 and @as(u64, uw) * uh * scale * scale > 40_000_000) scale -= 1;

    var dir_buf: [256]u8 = undefined;
    const dir = sys.tempDir(&dir_buf) orelse return why.set("can't make a temporary folder for tesseract", .{});
    defer sys.rmdir(dir);
    var in_buf: [300]u8 = undefined;
    const in_path = std.fmt.bufPrintSentinel(&in_buf, "{s}/in.pgm", .{dir}, 0) catch unreachable;
    var base_buf: [300]u8 = undefined;
    const base = std.fmt.bufPrintSentinel(&base_buf, "{s}/out", .{dir}, 0) catch unreachable;
    var tsv_buf: [300]u8 = undefined;
    const tsv_path = std.fmt.bufPrintSentinel(&tsv_buf, "{s}/out.tsv", .{dir}, 0) catch unreachable;
    defer sys.unlink(in_path);
    defer sys.unlink(tsv_path);

    const img = try pgm(alloc, f, @intCast(x), @intCast(y), uw, uh, scale);
    defer alloc.free(img);
    sys.writeFile(in_path, img) catch return why.set("can't write the picture for tesseract", .{});
    // page segmentation 11: sparse text, as on a screen
    const argv = [_:null]?[*:0]const u8{ prog.ptr, in_path.ptr, base.ptr, "--psm", "11", "tsv" };
    if (!run(&argv, 60_000)) return why.set("tesseract ({s}) failed or took longer than a minute", .{prog});
    const tsv = sys.readFile(alloc, tsv_path, 64 << 20) orelse return why.set("tesseract wrote no answer", .{});
    defer alloc.free(tsv);

    var lines: std.ArrayList(Line) = .empty;
    defer {
        for (lines.items) |l| alloc.free(l.text);
        lines.deinit(alloc);
    }
    try parseTsv(alloc, tsv, &lines);
    const s: i32 = @intCast(scale);
    for (lines.items) |l| {
        const z = try alloc.dupeSentinel(u8, l.text, 0);
        defer alloc.free(z);
        const x0 = @divFloor(l.x, s);
        const y0 = @divFloor(l.y, s);
        cb(ctx, z.ptr, l.conf, x + x0, y + y0, @divFloor(l.x + l.w + s - 1, s) - x0, @divFloor(l.y + l.h + s - 1, s) - y0);
    }
}

// ---- tests ----

const testing = std.testing;

test "tesseract_tsv_into_lines" {
    const tsv =
        "level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext\n" ++
        "1\t1\t0\t0\t0\t0\t0\t0\t900\t300\t-1\t\n" ++
        "4\t1\t1\t1\t1\t0\t30\t20\t400\t40\t-1\t\n" ++
        "5\t1\t1\t1\t1\t1\t30\t20\t180\t40\t95.5\tExport\n" ++
        "5\t1\t1\t1\t1\t2\t220\t22\t150\t38\t90.5\tDone:\n" ++
        "5\t1\t1\t1\t1\t3\t380\t20\t50\t40\t93\t42\n" ++
        "5\t1\t2\t1\t1\t1\t30\t200\t200\t40\t88\tCounter\n" ++
        "5\t1\t3\t1\t1\t1\t600\t250\t10\t10\t12\t|\n" ++
        "5\t1\t4\t1\t1\t1\t700\t250\t10\t10\t-1\t \n";
    var lines: std.ArrayList(Line) = .empty;
    defer {
        for (lines.items) |l| testing.allocator.free(l.text);
        lines.deinit(testing.allocator);
    }
    try parseTsv(testing.allocator, tsv, &lines);
    try testing.expectEqual(@as(usize, 2), lines.items.len); // the low-confidence "|" is left out
    try testing.expectEqualStrings("Export Done: 42", lines.items[0].text);
    try testing.expectEqual(@as(i32, 30), lines.items[0].x);
    try testing.expectEqual(@as(i32, 20), lines.items[0].y);
    try testing.expectEqual(@as(i32, 400), lines.items[0].w);
    try testing.expectEqual(@as(i32, 40), lines.items[0].h);
    try testing.expectApproxEqAbs(@as(f32, 0.93), lines.items[0].conf, 0.001);
    try testing.expectEqualStrings("Counter", lines.items[1].text);
}

test "pgm_scaled_and_dark_inverted" {
    // 2x1: white, grey 100 (BGRA)
    var px = [_]u8{ 255, 255, 255, 255, 100, 100, 100, 255 };
    const f = platform.HsFrame{ .px = &px, .w = 2, .h = 1, .stride = 8 };
    const img = try pgm(testing.allocator, &f, 0, 0, 2, 1, 2);
    defer testing.allocator.free(img);
    try testing.expect(std.mem.startsWith(u8, img, "P5\n4 2\n255\n"));
    const body = img["P5\n4 2\n255\n".len..];
    try testing.expectEqualSlices(u8, &.{ 255, 255, 100, 100, 255, 255, 100, 100 }, body);
    // mostly dark: inverted, so the text is dark on light
    var dark = [_]u8{ 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255 };
    const g = platform.HsFrame{ .px = &dark, .w = 3, .h = 1, .stride = 12 };
    const img2 = try pgm(testing.allocator, &g, 0, 0, 3, 1, 1);
    defer testing.allocator.free(img2);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 0 }, img2["P5\n3 1\n255\n".len..]);
}
