//! harness-fake: stand-ins for omnigate, the Telegram Bot API, feeds and
//! search, for the end-to-end tests. `harness-fake --dir DIR [--port N]`
//! prints `port N` and serves until killed. `harness-fake --mcp` is an MCP
//! server on stdio instead (see fake_mcp.zig; `--mcp --home` is homemcp's
//! stand-in, `--mcp --car` carcloud's (`--tesla` with a Tesla), `--mcp --slack|--jira|--github`
//! the work morning's). `harness-fake discover URL`, `check FILE` and
//! `FILE.ini` answer as homemcp and carcloud do, for /setup (and as calmcp
//! does for a calendar file: fake_cal.zig). `harness-fake --desk HOME TEXT` is the desk app and
//! its page, over HTTP. `harness-fake --browse URL` is the owner's browser for a
//! sign-in: it opens URL, follows its redirect to 127.0.0.1, and prints the
//! page's status and text. `harness-fake --ha URL TOKEN BODY` is Home
//! Assistant's llama.cpp integration: it POSTs BODY to URL with TOKEN as
//! its API key and prints the answer's status and body. `harness-fake
//! inject DIR ORIGIN STORE` writes the prompt-injection demo's pages and
//! calls into DIR from the catalog (inject.zig). `harness-fake
//! --ignore-config ... -P DIR ... -- URL` is yt-dlp's stand-in for the
//! `download` tool (see `ytdlp` below). `harness-fake --player DIR FILE` is
//! a sound player that makes no sound (see `player` below).
const std = @import("std");
const fake = @import("fake.zig");
const fake_mcp = @import("fake_mcp.zig");
const fake_acp = @import("fake_acp.zig");
const fake_den = @import("fake_den.zig");
const fake_cal = @import("fake_cal.zig");
const fake_shop = @import("fake_shop.zig");
const fake_trades = @import("fake_trades.zig");
const proc = @import("proc.zig");
const inject = @import("inject.zig");

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    var dir: ?[]const u8 = null;
    var port: u16 = 0;
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--ignore-config")) return ytdlp(io, init.arena.allocator(), args, init.environ_map);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--config-ignore")) return gallerydl(io, init.arena.allocator(), args);
    // a sound player's stand-in: it makes no sound (see `player` below)
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--player")) return player(io, init.arena.allocator(), args);
    // ffmpeg's stand-in: harness asks only whether it runs
    if (args.len == 2 and std.mem.eql(u8, args[1], "-version")) {
        std.Io.File.stdout().writeStreamingAll(io, "ffmpeg version stand-in\n") catch return 1;
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--mcp")) return fake_mcp.run(io, init.gpa, init.environ_map);
    // an agent harness that speaks the Agent Client Protocol (fake_acp.zig)
    if ((args.len == 2 or args.len == 3) and std.mem.eql(u8, args[1], "--acp")) return fake_acp.run(io, init.gpa, init.environ_map, if (args.len == 3) args[2] else "");
    // the unit tests' sandboxes: harness's own launcher (proc.zig)
    if (args.len == 2 and std.mem.eql(u8, args[1], "--" ++ proc.launch_arg)) return proc.sandboxLaunch(init.arena.allocator(), init.environ_map);
    // the unit tests' workers: the minder of a process group (proc.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--" ++ proc.mind_arg)) return proc.mindGroup(io, args[2]);
    // inside a Linux sandbox: the relay to its door (netproxy.zig)
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--" ++ @import("netproxy.zig").relay_arg)) return @import("netproxy.zig").relayMain(io, init.gpa, args[2..]);
    // on Linux: the parent of a worker's program (proc.zig)
    if (args.len >= 3 and std.mem.eql(u8, args[1], "--" ++ proc.mind_run_arg)) return proc.mindRun(io, init.gpa, args[2..]);
    // Windows: a program that asks to leave the job it is in (proc.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--breakaway")) return proc.tryBreakaway(init.arena.allocator(), args[2]);
    // epeaky-mcp's stand-in: a den with one member that takes tasks (fake_den.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--den")) return fake_den.run(io, init.gpa);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--home")) return fake_mcp.runHome(io, init.gpa, init.environ_map);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--car")) return fake_mcp.runCar(io, init.gpa, init.environ_map);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--tesla")) return fake_mcp.runTesla(io, init.gpa, init.environ_map);
    // a shop's server, for the reorders (fake_shop.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--shop")) return fake_shop.run(io, init.gpa);
    // calls, texts, mail and the calendar, for a whole errand (fake_trades.zig)
    if (args.len >= 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--trades")) return fake_trades.run(io, init.gpa, if (args.len == 4 and std.mem.eql(u8, args[3], "mail")) .mail else if (args.len == 4 and std.mem.eql(u8, args[3], "guests")) .guests else .trades);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp")) return fake_mcp.runWork(io, init.gpa, init.environ_map, args[2]);
    // calmcp's, for /setup calendar: discover URL USER, check FILE (a calendar file)
    if (args.len == 4 and std.mem.eql(u8, args[1], "discover")) return fake_cal.discover(io, init.environ_map);
    if (args.len == 3 and std.mem.eql(u8, args[1], "check")) {
        const text = std.Io.Dir.cwd().readFileAlloc(io, args[2], init.arena.allocator(), .limited(1 << 20)) catch "";
        if (fake_cal.isCalendarFile(text)) return fake_cal.check(io, init.arena.allocator(), init.environ_map, text);
    }
    // homemcp's and carcloud's commands, for /setup: discover URL, check FILE
    if (args.len == 3 and (std.mem.eql(u8, args[1], "discover") or std.mem.eql(u8, args[1], "check"))) return fake_mcp.programStandIn(io, init.arena.allocator(), init.environ_map, args[1..]);
    // as mcp.ini starts them: homemcp HOME.ini or carcloud CAR.ini
    if (args.len == 2 and std.mem.endsWith(u8, args[1], ".ini")) {
        const text = std.Io.Dir.cwd().readFileAlloc(io, args[1], init.arena.allocator(), .limited(1 << 20)) catch "";
        if (std.mem.indexOf(u8, text, "[car]") != null) return fake_mcp.runCar(io, init.gpa, init.environ_map);
        if (std.mem.indexOf(u8, text, "imap =") != null) return fake_mcp.runWork(io, init.gpa, init.environ_map, "--mail");
        if (fake_cal.isCalendarFile(text)) return fake_cal.run(io, init.gpa, init.environ_map, text);
        return fake_mcp.runHome(io, init.gpa, init.environ_map);
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--browse")) {
        const page = fake.browse(io, init.arena.allocator(), args[2], .{}) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        const out = std.fmt.allocPrint(init.arena.allocator(), "{d}\n{s}\n", .{ page.status, page.body }) catch return 1;
        std.Io.File.stdout().writeStreamingAll(io, out) catch return 1;
        return if (page.status == 200) 0 else 1;
    }
    // the desk app and its page, over HTTP: harness-fake --desk HOME TEXT
    if (args.len == 4 and std.mem.eql(u8, args[1], "--desk")) {
        fake.deskClient(io, init.arena.allocator(), args[2], args[3]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    // the desk's files with a session: harness-fake --desk-get HOME PATH...
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--desk-get")) {
        fake.deskGet(io, init.arena.allocator(), args[2], args[3..]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    // the desk entered, then its API one call at a time:
    // harness-fake --desk-enter HOME; --desk-api HOME COOKIE METHOD PATH [BODY]
    if (args.len == 3 and std.mem.eql(u8, args[1], "--desk-enter")) {
        fake.deskEnterCookie(io, init.arena.allocator(), args[2]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    if ((args.len == 6 or args.len == 7) and std.mem.eql(u8, args[1], "--desk-api")) {
        const status = fake.deskApiCall(io, init.arena.allocator(), args[2], args[3], args[4], args[5], if (args.len == 7) args[6] else "") catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        return if (status == 200) 0 else 1;
    }
    // the injection demo's pages and calls, from the catalog
    if (args.len == 5 and std.mem.eql(u8, args[1], "inject")) {
        inject.writeDemo(io, init.arena.allocator(), args[2], args[3], args[4]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    if (args.len == 5 and std.mem.eql(u8, args[1], "--ha")) {
        const page = fake.sayAsHomeAssistant(io, init.arena.allocator(), args[2], args[3], args[4]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        const out = std.fmt.allocPrint(init.arena.allocator(), "{d}\n{s}\n", .{ page.status, page.body }) catch return 1;
        std.Io.File.stdout().writeStreamingAll(io, out) catch return 1;
        return 0;
    }
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--dir") and i + 1 < args.len) {
            i += 1;
            dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return 2;
        } else return 2;
    }
    const s = fake.Server.start(io, dir orelse return 2, port) catch |e| {
        std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
        return 1;
    };
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "port {d}\n", .{s.port}) catch return 1;
    std.Io.File.stdout().writeStreamingAll(io, line) catch return 1;
    while (true) io.sleep(.fromSeconds(3600), .awake) catch return 0;
}

/// yt-dlp's stand-in, started with the arguments harness gives yt-dlp. It
/// writes `fake-ID.mp4` (`.m4a` for sound alone) into `-P`'s folder, ID
/// being the address's last part, the file's content its own arguments one
/// per line, and prints the `harness-media` line `--print` asks for. With
/// `--playlist-items A:B` it writes the list's files A to B, `fake-ID-A.mp4`
/// and so on, a line for each. By the address's path: `/fail` ends with an error,
/// `/nothing` saves nothing, `/big` saves 5000 bytes, `/slow` hangs,
/// `/outside` saves next to the folder, `/nolength` knows no length;
/// `/short` is a list of two, `/partfail` fails after its first file,
/// `/hanglist` hangs after its first file, `/mixbig`'s second file is
/// 5000 bytes more; `/livenow` is live: it says so in a `harness-live`
/// line and saves nothing, or saves (no length known) when `--downloader`
/// is given.
/// `harness-fake --player DIR [--ms N] [--exit N] FILE`: a sound player
/// that makes no sound. It notes in DIR, a file an event named by the
/// time, `begin EXT TEXT` (the file's extension; the text the stand-in
/// provider put in the audio: a WAV file's samples, or what follows
/// "ID3"), waits N ms, notes `end EXT TEXT` and ends with code N. Ended
/// from outside meanwhile, it notes no end.
fn player(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8) u8 {
    const dir: []const u8 = args[2];
    var ms: u64 = 0;
    var code: u8 = 0;
    var i: usize = 3;
    while (i + 1 < args.len) : (i += 2) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--ms")) {
            ms = std.fmt.parseInt(u64, args[i + 1], 10) catch return 2;
        } else if (std.mem.eql(u8, arg, "--exit")) {
            code = std.fmt.parseInt(u8, args[i + 1], 10) catch return 2;
        } else break;
    }
    if (i + 1 != args.len) return 2;
    const file: []const u8 = args[i];
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(32 << 20)) catch return 3;
    const ext = std.fs.path.extension(file);
    const is_wav = bytes.len >= 44 and std.mem.eql(u8, bytes[0..4], "RIFF");
    const said = std.mem.trimEnd(u8, if (is_wav) bytes[44..] else if (bytes.len >= 3) bytes[3..] else bytes, "\x00");
    const what = std.fmt.allocPrint(a, "{s} {s}", .{ if (ext.len > 0) ext[1..] else "", said[0..@min(said.len, 300)] }) catch return 3;
    playerNote(io, a, dir, "begin", what) catch return 3;
    if (ms > 0) io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    playerNote(io, a, dir, "end", what) catch return 3;
    return code;
}

fn playerNote(io: std.Io, a: std.mem.Allocator, dir: []const u8, event: []const u8, what: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const ns: u128 = @intCast(std.Io.Clock.real.now(io).nanoseconds);
    const path = try std.fmt.allocPrint(a, "{s}{c}{d:0>24}-{s}", .{ dir, std.fs.path.sep, ns, event });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{s} {s}\n", .{ event, what }) });
}

fn ytdlp(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8, env: *const std.process.Environ.Map) u8 {
    var dir: []const u8 = "";
    var url: []const u8 = "";
    var audio = false;
    var n: usize = 1;
    var from: usize = 1;
    var recorded = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 < args.len) url = args[i + 1];
            break;
        }
        if (std.mem.eql(u8, arg, "-P") and i + 1 < args.len) {
            i += 1;
            dir = args[i];
        } else if (std.mem.eql(u8, arg, "-f") and i + 1 < args.len) {
            i += 1;
            if (std.mem.startsWith(u8, args[i], "ba")) audio = true;
        } else if (std.mem.eql(u8, arg, "--playlist-items") and i + 1 < args.len) {
            i += 1;
            const items: []const u8 = args[i];
            if (std.mem.indexOfScalar(u8, items, ':')) |c| {
                from = std.fmt.parseInt(usize, items[0..c], 10) catch return 2;
                const last = std.fmt.parseInt(usize, items[c + 1 ..], 10) catch return 2;
                if (last < from) return 2;
                n = last - from + 1;
            }
        } else if (std.mem.eql(u8, arg, "--downloader")) {
            recorded = true;
        }
    }
    if (dir.len == 0 or url.len == 0) return 2;
    const has = struct {
        fn f(u: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, u, part) != null;
        }
    }.f;
    const out = std.Io.File.stdout();
    if (has(url, "/fail")) {
        std.debug.print("ERROR: Unsupported URL: {s}\n", .{url});
        return 1;
    }
    if (has(url, "/nothing")) return 0;
    // what it was given to reach the network with, and its home (the sandbox's tests)
    if (has(url, "/env")) {
        std.debug.print("HOME={s} HTTPS_PROXY={s}\n", .{ env.get("HOME") orelse "(unset)", env.get("HTTPS_PROXY") orelse "(unset)" });
        return 1;
    }
    if (has(url, "/livenow")) {
        // what `--print pre_process:…%(is_live)j` gives, before the filter
        out.writeStreamingAll(io, "harness-live\ttrue\n") catch {};
        if (!recorded) return 0;
    }
    if (has(url, "/slow")) {
        out.writeStreamingAll(io, "[stand-in] waiting\n") catch {};
        io.sleep(.fromSeconds(60), .awake) catch {};
        return 0;
    }
    var id: []const u8 = url;
    if (std.mem.indexOfAny(u8, id, "?#")) |q| id = id[0..q];
    if (std.mem.lastIndexOfScalar(u8, id, '/')) |sl| id = id[sl + 1 ..];
    const listed = n > 1 or from > 1;
    if (has(url, "/short")) n = @min(n, 2);
    const where = if (has(url, "/outside")) (std.fs.path.dirname(dir) orelse dir) else dir;
    out.writeStreamingAll(io, "[stand-in] Downloading 1 format\n") catch return 1;
    var k: usize = 1;
    while (k <= n) : (k += 1) {
        const ext = if (audio) "m4a" else "mp4";
        const name = (if (listed)
            std.fmt.allocPrint(a, "fake-{s}-{d}.{s}", .{ id, from + k - 1, ext })
        else
            std.fmt.allocPrint(a, "fake-{s}.{s}", .{ id, ext })) catch return 1;
        const path = std.fs.path.join(a, &.{ where, name }) catch return 1;
        var text: std.ArrayList(u8) = .empty;
        for (args[1..]) |arg| {
            text.appendSlice(a, arg) catch return 1;
            text.append(a, '\n') catch return 1;
        }
        if (has(url, "/big") or (has(url, "/mixbig") and k == 2)) text.appendNTimes(a, 'x', 5000) catch return 1;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch |e| {
            std.debug.print("ERROR: {s}\n", .{@errorName(e)});
            return 1;
        };
        const line = std.fmt.allocPrint(a, "harness-media\t{f}\t{s}\t{f}\n", .{
            std.json.fmt(path, .{}),
            if (has(url, "/nolength") or has(url, "/livenow")) "NA" else "213",
            std.json.fmt(@as([]const u8, "A stand-in video"), .{}),
        }) catch return 1;
        out.writeStreamingAll(io, line) catch return 1;
        if (has(url, "/partfail")) {
            std.debug.print("ERROR: [stand-in] Private video. Sign in if you've been granted access\n", .{});
            return 1;
        }
        if (has(url, "/hanglist")) {
            io.sleep(.fromSeconds(60), .awake) catch {};
            return 0;
        }
    }
    return 0;
}

/// gallery-dl's stand-in, started with the arguments harness gives
/// gallery-dl. It writes `gallery-ID-1.jpg` and so on into `-D`'s folder,
/// files A to B of `--range A-B`, each file's content its own arguments
/// one per line. By the address's path: `/fail` ends with an error,
/// `/nothing` saves nothing, `/many` saves two more than asked, `/short`
/// two at most, `/mixbig`'s second file is 5000 bytes more, `/odd`'s
/// first has a name with spaces and brackets, `/hang` hangs after its
/// first file with a second half written, `/nested` saves into folders
/// of its own below `-D`.
fn gallerydl(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8) u8 {
    var dir: []const u8 = "";
    var url: []const u8 = "";
    var n: usize = 0;
    var from: usize = 1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 < args.len) url = args[i + 1];
            break;
        }
        if (std.mem.eql(u8, arg, "-D") and i + 1 < args.len) {
            i += 1;
            dir = args[i];
        } else if (std.mem.eql(u8, arg, "--range") and i + 1 < args.len) {
            i += 1;
            const range: []const u8 = args[i];
            const c = std.mem.indexOfScalar(u8, range, '-') orelse return 2;
            from = std.fmt.parseInt(usize, range[0..c], 10) catch return 2;
            const last = std.fmt.parseInt(usize, range[c + 1 ..], 10) catch return 2;
            if (from < 1 or last < from) return 2;
            n = last - from + 1;
        }
    }
    if (dir.len == 0 or url.len == 0 or n == 0) return 2;
    const has = struct {
        fn f(u: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, u, part) != null;
        }
    }.f;
    if (has(url, "/fail")) {
        std.debug.print("[gallery-dl][error] Unsupported URL '{s}'\n", .{url});
        return 64;
    }
    if (has(url, "/nothing")) return 0;
    var id: []const u8 = url;
    if (std.mem.indexOfAny(u8, id, "?#")) |q| id = id[0..q];
    if (std.mem.lastIndexOfScalar(u8, id, '/')) |sl| id = id[sl + 1 ..];
    if (has(url, "/many")) n += 2;
    if (has(url, "/short")) n = @min(n, 2);
    var k: usize = 1;
    while (k <= n) : (k += 1) {
        const name = (if (has(url, "/odd") and k == 1)
            std.fmt.allocPrint(a, "My Photo ({d}).jpg", .{k})
        else
            std.fmt.allocPrint(a, "gallery-{s}-{d}.jpg", .{ id, from + k - 1 })) catch return 1;
        // `/nested` saves a folder or two down, as some extractors do
        const into = if (has(url, "/nested")) (std.fs.path.join(a, &.{ dir, "someone", "post 7" }) catch return 1) else dir;
        if (has(url, "/nested")) std.Io.Dir.cwd().createDirPath(io, into) catch return 1;
        const path = std.fs.path.join(a, &.{ into, name }) catch return 1;
        var text: std.ArrayList(u8) = .empty;
        for (args[1..]) |arg| {
            text.appendSlice(a, arg) catch return 1;
            text.append(a, '\n') catch return 1;
        }
        if (has(url, "/mixbig") and k == 2) text.appendNTimes(a, 'x', 5000) catch return 1;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch |e| {
            std.debug.print("[gallery-dl][error] {s}\n", .{@errorName(e)});
            return 1;
        };
        std.Io.File.stdout().writeStreamingAll(io, std.fmt.allocPrint(a, "{s}\n", .{path}) catch return 1) catch return 1;
        if (has(url, "/hang")) {
            const half = std.fs.path.join(a, &.{ dir, "gallery-half-2.jpg.part" }) catch return 1;
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = half, .data = "half" }) catch return 1;
            io.sleep(.fromSeconds(60), .awake) catch {};
            return 0;
        }
    }
    return 0;
}
