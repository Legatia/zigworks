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
//! a sound player that makes no sound (see `player` below). `harness-fake
//! --phone PORT ...` is the try page's visitor or Twilio's side of a call
//! (see `phone` below).
//! Copied to `tesseract`, `headsight` or `pdftoppm`, it is that program's
//! stand-in for reading pictures (see `ocr` below); copied to `keygate`
//! or `spendmcp`, theirs for purchases (see `spend` below).
const std = @import("std");
const fake = @import("fake.zig");
const fake_mcp = @import("fake_mcp.zig");
const fake_acp = @import("fake_acp.zig");
const fake_cal = @import("fake_cal.zig");
const fake_shop = @import("fake_shop.zig");
const fake_trades = @import("fake_trades.zig");
const proc = @import("proc.zig");
const inject = @import("inject.zig");

/// `--phone PORT page [NUMBER CODE]`: the try page as a browser asks for
/// it, or its form sent; prints the status, then the page's note (or
/// "form" when the page has its two fields and no note).
/// `--phone PORT call KEY [key:DIGITS | say:WORDS]...`: Twilio's side of an
/// answered call with that key. Prints what the call says first, then
/// what it says after each step, a line each; "(closed)" or "(end)" when
/// the call is over.
fn phone(io: std.Io, a: std.mem.Allocator, args: []const []const u8) ![]const u8 {
    const Dial = @import("phone.zig").Dial;
    const jv = @import("jv.zig");
    const port = try std.fmt.parseInt(u16, args[0], 10);
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.eql(u8, args[1], "page")) {
        var body: std.ArrayList(u8) = .empty;
        if (args.len >= 4) try @import("twilio.zig").form(&body, a, &.{ .{ "number", args[2] }, .{ "code", args[3] } });
        const got = try Dial.ask(io, a, "127.0.0.1", port, "/phone/try", if (args.len >= 4) body.items else null, null);
        const mark = "<p class=\"note\" role=\"status\">";
        const note: []const u8 = if (std.mem.indexOf(u8, got.text, mark)) |i| blk: {
            const rest = got.text[i + mark.len ..];
            break :blk rest[0 .. std.mem.indexOf(u8, rest, "</p>") orelse rest.len];
        } else if (std.mem.indexOf(u8, got.text, "name=\"number\"") != null and std.mem.indexOf(u8, got.text, "name=\"code\"") != null) "form" else "";
        try out.print(a, "{d}\n{s}\n", .{ got.status, note });
        return out.items;
    }
    if (!std.mem.eql(u8, args[1], "call") or args.len < 3) return error.Usage;
    var d = try Dial.open(io, a, "127.0.0.1", port, .{});
    defer d.close();
    if (d.status != 101) {
        try out.print(a, "{d}\n", .{d.status});
        return out.items;
    }
    try d.send(try std.fmt.allocPrint(a, "{{\"type\":\"setup\",\"sessionId\":\"VX1\",\"callSid\":\"CAfake1\",\"from\":\"+15550100002\",\"to\":\"+15550100001\",\"direction\":\"outbound-api\",\"customParameters\":{{\"key\":\"{s}\"}}}}", .{args[2]}));
    var step: usize = 3;
    while (true) : (step += 1) {
        // what the call says next, its sentences joined
        var said: std.ArrayList(u8) = .empty;
        const over: ?[]const u8 = while (true) {
            switch (try d.next(15000)) {
                .text => |x| {
                    const v = jv.parse(a, x);
                    if (std.mem.eql(u8, jv.str(jv.get(v, "type")) orelse "", "end")) break "(end)";
                    try said.appendSlice(a, jv.str(jv.get(v, "token")) orelse "");
                    if (jv.boolean(jv.get(v, "last")) orelse false) break null;
                },
                .closed => break "(closed)",
                .nothing => break "(nothing)",
            }
        };
        if (said.items.len > 0) try out.print(a, "{s}\n", .{said.items});
        if (over) |why| {
            try out.print(a, "{s}\n", .{why});
            return out.items;
        }
        if (step >= args.len) return out.items;
        const s = args[step];
        if (std.mem.startsWith(u8, s, "key:")) {
            for (s[4..]) |k| try d.send(try std.fmt.allocPrint(a, "{{\"type\":\"dtmf\",\"digit\":\"{c}\"}}", .{k}));
        } else if (std.mem.startsWith(u8, s, "say:")) {
            try d.send(try std.fmt.allocPrint(a, "{{\"type\":\"prompt\",\"voicePrompt\":\"{s}\",\"lang\":\"en-US\",\"last\":true}}", .{s[4..]}));
        } else return error.Usage;
    }
}

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    var dir: ?[]const u8 = null;
    var port: u16 = 0;
    // by the name it was copied to: tesseract, headsight, pdftoppm (see `ocr` below)
    if (args.len >= 1) if (ocr(io, init.arena.allocator(), args, init.environ_map)) |code| return code;
    // by the name it was copied to: keygate, spendmcp (see `spend` below)
    if (args.len >= 1) if (spend(io, init.arena.allocator(), args)) |code| return code;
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
    // inside a Linux sandbox: the relay to its door (netproxy.zig)
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--" ++ @import("netproxy.zig").relay_arg)) return @import("netproxy.zig").relayMain(io, init.gpa, args[2..]);
    // Windows: a program that asks to leave the job it is in (proc.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--breakaway")) return proc.tryBreakaway(init.arena.allocator(), args[2]);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--home")) return fake_mcp.runHome(io, init.gpa, init.environ_map);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--car")) return fake_mcp.runCar(io, init.gpa, init.environ_map);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--tesla")) return fake_mcp.runTesla(io, init.gpa, init.environ_map);
    // a shop's server, for the money tests (fake_shop.zig)
    if (args.len == 3 and std.mem.eql(u8, args[1], "--mcp") and std.mem.eql(u8, args[2], "--shop")) return fake_shop.run(io, init.gpa);
    // calls, texts, mail and the calendar, for the money and guest-call tests (fake_trades.zig)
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
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--phone")) {
        const out = phone(io, init.arena.allocator(), args[2..]) catch |e| {
            std.debug.print("harness-fake: {s}\n", .{@errorName(e)});
            return 1;
        };
        std.Io.File.stdout().writeStreamingAll(io, out) catch return 1;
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
/// is given. Asked for subtitles (`--write-subs`, `--write-auto-subs`) it
/// is `subtitles` below.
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

/// The stand-ins for keygate and spendmcp, by the name this file was
/// copied to (null: neither). `keygate checkout status` prints `open 4242`
/// (exit 0) when a file `checkout-open` is beside it (`open` when that
/// file is empty), else `none` (exit 1). `spendmcp [--state DIR] [--rules FILE] status ID --json` prints
/// the file `status/ID.json` of DIR, else of the folder it runs in (exit
/// 0), or exits 1 when there is none; `spendmcp [...] checkout-status`
/// answers as the file `checkout-status` there says: none (no file: `none`,
/// exit 1), `open` (`open`, exit 0), anything else an error (exit 3, its
/// text on stderr). It notes its arguments in `spendmcp-args` there.
fn spend(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8) ?u8 {
    const base = std.fs.path.basename(args[0]);
    const out = std.Io.File.stdout();
    const eql = std.mem.eql;
    if (std.ascii.startsWithIgnoreCase(base, "keygate")) {
        if (!(args.len == 3 and eql(u8, args[1], "checkout") and eql(u8, args[2], "status"))) return 2;
        const beside = std.fs.path.join(a, &.{ std.fs.path.dirname(args[0]) orelse ".", "checkout-open" }) catch return 2;
        if (std.Io.Dir.cwd().statFile(io, beside, .{})) |st| {
            // an empty file: keygate's answer when it has no process id
            out.writeStreamingAll(io, if (st.size == 0) "open\n" else "open 4242\n") catch return 2;
            return 0;
        } else |_| {
            out.writeStreamingAll(io, "none\n") catch return 2;
            return 1;
        }
    }
    if (!std.ascii.startsWithIgnoreCase(base, "spendmcp")) return null;
    var state: []const u8 = ".";
    var i: usize = 1;
    while (i + 1 < args.len and (eql(u8, args[i], "--state") or eql(u8, args[i], "--rules"))) : (i += 2) {
        if (eql(u8, args[i], "--state")) state = args[i + 1];
    }
    var noted: std.ArrayList(u8) = .empty;
    for (args[1..]) |x| noted.print(a, "{s}\n", .{x}) catch return 2;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = std.fs.path.join(a, &.{ state, "spendmcp-args" }) catch return 2, .data = noted.items }) catch {};
    if (args.len == i + 1 and eql(u8, args[i], "checkout-status")) {
        const said = std.Io.Dir.cwd().readFileAlloc(io, std.fs.path.join(a, &.{ state, "checkout-status" }) catch return 2, a, .limited(1 << 10)) catch {
            out.writeStreamingAll(io, "none\n") catch return 2;
            return 1;
        };
        if (eql(u8, std.mem.trim(u8, said, " \r\n"), "open")) {
            out.writeStreamingAll(io, "open\n") catch return 2;
            return 0;
        }
        std.Io.File.stderr().writeStreamingAll(io, said) catch {};
        return 3;
    }
    if (!(args.len == i + 3 and eql(u8, args[i], "status") and eql(u8, args[i + 2], "--json"))) return 2;
    const name = std.fmt.allocPrint(a, "{s}.json", .{args[i + 1]}) catch return 2;
    const text = std.Io.Dir.cwd().readFileAlloc(io, std.fs.path.join(a, &.{ state, "status", name }) catch return 2, a, .limited(1 << 16)) catch {
        std.Io.File.stderr().writeStreamingAll(io, "spendmcp: no request with that id\n") catch {};
        return 1;
    };
    out.writeStreamingAll(io, text) catch return 2;
    return 0;
}

/// The stand-in for the programs that read pictures, by the name this
/// file was copied to (null: none of them).
///
/// `tesseract FILE stdout [-l LANG]` prints the text that stands between
/// `FAKE-OCR:` and `FAKE-END` in FILE, a written `\n` a line end, and a
/// form feed after it as tesseract does; a file with no such text gives
/// none, a file that is not there fails. The text `LANG` is answered with
/// the language it was given. It has the languages eng, osd and pol
/// (`tesseract --list-langs` lists them) and fails when asked for another.
/// `headsight help text` names `--file`; `headsight text --file FILE
/// --json` gives the same text as headsight's lines, and with
/// `--accurate` the text after `FAKE-2ND:` where the file has one.
/// `pdftoppm ... -f N ... FILE PREFIX` writes PREFIX.png, a picture whose
/// text is "rendered page N".
/// `powershell ... -EncodedCommand SCRIPT` is Windows PowerShell running
/// harness's script for Windows's own recognition (it must name
/// Windows.Media.Ocr): the file is in HARNESS_OCR_FILE, the language in
/// HARNESS_OCR_LANG, the text comes as lines; with no file it only exits.
/// A file `no-ocr-language` beside it makes it exit 3, as the script does
/// where Windows has no language to read with.
fn ocr(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8, env: *const std.process.Environ.Map) ?u8 {
    const base = std.fs.path.basename(args[0]);
    const out = std.Io.File.stdout();
    if (std.ascii.startsWithIgnoreCase(base, "pdftoppm")) {
        if (args.len < 4) return 2;
        var n: []const u8 = "1";
        for (args[1 .. args.len - 1], 1..) |arg, i| {
            if (std.mem.eql(u8, arg, "-f")) n = args[i + 1];
        }
        _ = std.Io.Dir.cwd().statFile(io, args[args.len - 2], .{}) catch return 1;
        const path = std.fmt.allocPrint(a, "{s}.png", .{args[args.len - 1]}) catch return 1;
        const data = std.fmt.allocPrint(a, "\x89PNG\r\n\x1a\nFAKE-OCR:rendered page {s}\\nFAKE-END", .{n}) catch return 1;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch return 1;
        return 0;
    }
    const tess = std.ascii.startsWithIgnoreCase(base, "tesseract");
    const hs = std.ascii.startsWithIgnoreCase(base, "headsight");
    const ps = std.ascii.startsWithIgnoreCase(base, "powershell");
    if (!tess and !hs and !ps) return null;
    var file: []const u8 = "";
    var lang: []const u8 = "none";
    var marker: []const u8 = "FAKE-OCR:";
    if (ps) {
        if (args.len != 7 or !std.mem.eql(u8, args[5], "-EncodedCommand")) return 2;
        const dec = std.base64.standard.Decoder;
        const wide = a.alloc(u8, dec.calcSizeForSlice(args[6]) catch return 2) catch return 1;
        dec.decode(wide, args[6]) catch return 2;
        var script: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i + 1 < wide.len) : (i += 2) script.append(a, if (wide[i + 1] == 0) wide[i] else '?') catch return 1;
        if (std.mem.indexOf(u8, script.items, "Windows.Media.Ocr") == null) return 2;
        const beside = std.fs.path.join(a, &.{ std.fs.path.dirname(args[0]) orelse ".", "no-ocr-language" }) catch return 1;
        if (std.Io.Dir.cwd().statFile(io, beside, .{})) |_| return 3 else |_| {}
        file = env.get("HARNESS_OCR_FILE") orelse "";
        if (file.len == 0) return 0;
        lang = env.get("HARNESS_OCR_LANG") orelse "none";
    } else if (tess) {
        if (args.len == 2 and std.mem.eql(u8, args[1], "--list-langs")) {
            out.writeStreamingAll(io, "List of available languages in \"/usr/share/tesseract-ocr/5/tessdata/\" (3):\neng\nosd\npol\n") catch return 1;
            return 0;
        }
        if (args.len < 3 or !std.mem.eql(u8, args[2], "stdout")) return 2;
        file = args[1];
        if (args.len >= 5 and std.mem.eql(u8, args[3], "-l")) lang = args[4];
        var it = std.mem.tokenizeScalar(u8, if (std.mem.eql(u8, lang, "none")) "eng" else lang, '+');
        while (it.next()) |l| {
            if (std.mem.eql(u8, l, "eng") or std.mem.eql(u8, l, "osd") or std.mem.eql(u8, l, "pol")) continue;
            std.Io.File.stderr().writeStreamingAll(io, std.fmt.allocPrint(a, "Failed loading language '{s}'\nTesseract couldn't load any languages!\nCould not initialize tesseract.\n", .{l}) catch return 1) catch return 1;
            return 1;
        }
    } else {
        if (args.len == 3 and std.mem.eql(u8, args[1], "help") and std.mem.eql(u8, args[2], "text")) {
            out.writeStreamingAll(io, "usage: headsight text [source | --file IMAGE] [--region X,Y,W,H] [--accurate] [--json]\n") catch return 1;
            return 0;
        }
        const accurate = args.len == 6 and std.mem.eql(u8, args[4], "--accurate");
        if ((args.len != 5 and !accurate) or !std.mem.eql(u8, args[1], "text") or !std.mem.eql(u8, args[2], "--file") or !std.mem.eql(u8, args[args.len - 1], "--json")) return 2;
        file = args[3];
        if (accurate) marker = "FAKE-2ND:";
    }
    const data = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(32 << 20)) catch return 1;
    var text: []const u8 = "";
    if (std.mem.indexOf(u8, data, marker) orelse std.mem.indexOf(u8, data, "FAKE-OCR:")) |at| {
        const rest = data[(std.mem.indexOfScalarPos(u8, data, at, ':') orelse at) + 1 ..];
        const written = rest[0 .. std.mem.indexOf(u8, rest, "FAKE-END") orelse rest.len];
        text = std.mem.replaceOwned(u8, a, written, "\\n", "\n") catch return 1;
        if (std.mem.eql(u8, std.mem.trim(u8, text, "\n"), "LANG")) text = std.fmt.allocPrint(a, "lang {s}\n", .{lang}) catch return 1;
    }
    if (tess) {
        out.writeStreamingAll(io, std.mem.concat(a, u8, &.{ text, "\x0c" }) catch return 1) catch return 1;
        return 0;
    }
    if (ps) {
        out.writeStreamingAll(io, text) catch return 1;
        return 0;
    }
    var js: std.ArrayList(u8) = .empty;
    js.appendSlice(a, "{\"lines\":[") catch return 1;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
    var first = true;
    while (it.next()) |ln| {
        if (text.len == 0) break;
        if (!first) js.append(a, ',') catch return 1;
        first = false;
        js.appendSlice(a, "{\"text\":\"") catch return 1;
        for (ln) |c| {
            if (c == '"' or c == '\\') js.append(a, '\\') catch return 1;
            js.append(a, c) catch return 1;
        }
        js.appendSlice(a, "\",\"box\":[0,0,10,10],\"confidence\":0.9}") catch return 1;
    }
    js.appendSlice(a, "]}\n") catch return 1;
    out.writeStreamingAll(io, js.items) catch return 1;
    return 0;
}

fn ytdlp(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8, env: *const std.process.Environ.Map) u8 {
    var dir: []const u8 = "";
    var url: []const u8 = "";
    var audio = false;
    var n: usize = 1;
    var from: usize = 1;
    var recorded = false;
    var i: usize = 1;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--write-subs") or std.mem.eql(u8, arg, "--write-auto-subs")) return subtitles(io, a, args);
    }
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

/// yt-dlp's stand-in where harness asks for subtitles: first which there
/// are (the address after `--`), then for one of them (`--load-info-json`,
/// the file the first call wrote, which holds the address here). What the
/// video has stands in the address: `?lang=de&subs=fr,live_chat&auto=de,en`.
/// By its path: `/args` keeps each call's arguments beside `-P`'s folder as
/// `args-1.txt` and `args-2.txt`; `/live` is live now; `/fail` ends with an
/// error; `/noinfo` writes no information; `/slow` and `/slow2` hang in the
/// first and the second call, `/late` takes 1.2 s for the first; `/none2`
/// saves nothing, `/link` a link instead of a file, `/nocue` a file without
/// a line of speech, `/other` a format harness doesn't read, `/long` 3000
/// lines of speech, `/huge` over 8 MB.
fn subtitles(io: std.Io, a: std.mem.Allocator, args: []const [:0]const u8) u8 {
    var dir: []const u8 = "";
    var url: []const u8 = "";
    var info: []const u8 = "";
    var langs: []const u8 = "";
    var persons = false;
    for (args[1..], 1..) |arg, i| {
        const next: []const u8 = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, arg, "--")) {
            url = next;
            break;
        }
        if (std.mem.eql(u8, arg, "-P")) dir = next;
        if (std.mem.eql(u8, arg, "--load-info-json")) info = next;
        if (std.mem.eql(u8, arg, "--sub-langs")) langs = next;
        if (std.mem.eql(u8, arg, "--write-subs")) persons = true;
    }
    if (dir.len == 0 or langs.len == 0 or (url.len == 0) == (info.len == 0)) return 2;
    const cwd = std.Io.Dir.cwd();
    const second = info.len > 0;
    if (second) url = cwd.readFileAlloc(io, info, a, .limited(1 << 16)) catch return 1;
    const has = struct {
        fn f(u: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, u, part) != null;
        }
    }.f;
    const given = struct {
        fn f(u: []const u8, name: []const u8) []const u8 {
            const q = std.mem.indexOfScalar(u8, u, '?') orelse return "";
            var it = std.mem.splitScalar(u8, u[q + 1 ..], '&');
            while (it.next()) |x| {
                const eq = std.mem.indexOfScalar(u8, x, '=') orelse continue;
                if (std.mem.eql(u8, x[0..eq], name)) return x[eq + 1 ..];
            }
            return "";
        }
    }.f;
    const write = struct {
        fn f(io_: std.Io, a_: std.mem.Allocator, folder: []const u8, name: []const u8, data: []const u8) bool {
            const path = std.fs.path.join(a_, &.{ folder, name }) catch return false;
            std.Io.Dir.cwd().writeFile(io_, .{ .sub_path = path, .data = data }) catch return false;
            return true;
        }
    }.f;
    if (has(url, "/args")) {
        var text: std.ArrayList(u8) = .empty;
        for (args[1..]) |arg| {
            text.appendSlice(a, arg) catch return 1;
            text.append(a, '\n') catch return 1;
        }
        if (!write(io, a, std.fs.path.dirname(dir) orelse dir, if (second) "args-2.txt" else "args-1.txt", text.items)) return 1;
    }
    const persons_list = given(url, "subs");
    const auto_list = given(url, "auto");
    if (!second) {
        if (has(url, "/fail")) {
            std.debug.print("ERROR: [stand-in] Private video. Sign in if you've been granted access\n", .{});
            return 1;
        }
        if (has(url, "/slow?")) io.sleep(.fromSeconds(60), .awake) catch {};
        if (has(url, "/late")) io.sleep(.fromMilliseconds(1200), .awake) catch {};
        const lang = given(url, "lang");
        const spaced = struct {
            fn f(a_: std.mem.Allocator, list: []const u8) []const u8 {
                return std.mem.replaceOwned(u8, a_, list, ",", ", ") catch "";
            }
        }.f;
        const line = std.fmt.allocPrint(a, "harness-transcript\t{s}\t{s}\t1264\t{f}\t{s}\t{s}\n", .{
            if (has(url, "/live")) "true" else "false",
            if (lang.len == 0) "null" else std.fmt.allocPrint(a, "\"{s}\"", .{lang}) catch return 1,
            std.json.fmt(@as([]const u8, "Ein\tTest"), .{}),
            spaced(a, persons_list),
            spaced(a, auto_list),
        }) catch return 1;
        std.Io.File.stdout().writeStreamingAll(io, line) catch return 1;
        if (has(url, "/noinfo")) return 0;
        return if (write(io, a, dir, "fake-abc.info.json", url)) 0 else 1;
    }
    if (has(url, "/slow2")) io.sleep(.fromSeconds(60), .awake) catch {};
    // `^CODE$`, a backslash before what a pattern would read otherwise
    if (langs.len < 3 or langs[0] != '^' or langs[langs.len - 1] != '$') return 2;
    const code = std.mem.replaceOwned(u8, a, langs[1 .. langs.len - 1], "\\", "") catch return 1;
    var there = false;
    var it = std.mem.splitScalar(u8, if (persons) persons_list else auto_list, ',');
    while (it.next()) |x| there = there or std.mem.eql(u8, x, code);
    if (!there or has(url, "/none2")) return 0;
    var text: std.ArrayList(u8) = .empty;
    text.appendSlice(a, "WEBVTT\n\n") catch return 1;
    if (has(url, "/nocue")) {
        text.appendSlice(a, "NOTE nothing is said\n") catch return 1;
    } else if (has(url, "/long")) {
        // half a minute apart, so each is a line of its own
        for (0..3000) |k| text.print(a, "{d:0>2}:{d:0>2}:{d:0>2}.000 --> {d:0>2}:{d:0>2}:{d:0>2}.500\nSentence number {d}.\n\n", .{ k / 120, k / 2 % 60, k % 2 * 30, k / 120, k / 2 % 60, k % 2 * 30, k }) catch return 1;
    } else {
        text.print(a, "00:00:00.000 --> 00:00:02.000\nGuten Tag, {s}.\n\n00:01:00.000 --> 00:01:02.000\nZweite Zeile\n", .{if (persons) "von Hand" else "automatisch"}) catch return 1;
        if (has(url, "/huge")) text.appendNTimes(a, '\n', 9 << 20) catch return 1;
    }
    const name = std.fmt.allocPrint(a, "fake-abc.{s}.{s}", .{ code, if (has(url, "/other")) "ttml" else "vtt" }) catch return 1;
    if (has(url, "/trap")) {
        // where harness might write next
        const path = std.fs.path.join(a, &.{ dir, "transcript" }) catch return 1;
        cwd.symLink(io, "../trapped.txt", path, .{}) catch return 1;
    }
    if (has(url, "/link")) {
        if (!write(io, a, std.fs.path.dirname(dir) orelse dir, "elsewhere.vtt", text.items)) return 1;
        const path = std.fs.path.join(a, &.{ dir, name }) catch return 1;
        cwd.symLink(io, "../elsewhere.vtt", path, .{}) catch return 1;
        return 0;
    }
    return if (write(io, a, dir, name, text.items)) 0 else 1;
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
