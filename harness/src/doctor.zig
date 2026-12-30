//! `harness doctor` and `harness report`, for testers: a plain line per
//! piece (harness run, the settings, the bot, the model, the home, the car,
//! the triggers, voice notes, quiet hours), each that doesn't work with
//! what to do; and one masked file for a bug report. Both read the data
//! folder without taking its lock, so they work while `harness run` does.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const computer = @import("computer.zig");
const awake = @import("awake.zig");
const core = @import("core.zig");
const model = @import("model.zig");
const mcp = @import("mcp.zig");
const oauth = @import("oauth.zig");
const scrub = @import("scrub.zig");
const store_mod = @import("store.zig");
const telegram = @import("telegram.zig");
const triggers = @import("triggers.zig");
const tstate = @import("tstate.zig");
const quiet_mod = @import("quiet.zig");
const folders = @import("folders.zig");
const logins = @import("logins.zig");
const environments = @import("environments.zig");
const sandbox = @import("sandbox.zig");
const audit = @import("audit.zig");
const snapshots = @import("snapshots.zig");
const util = @import("util.zig");
const ocr = @import("ocr.zig");
const imessage = @import("imessage.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Env = struct {
    gpa: Allocator,
    io: Io,
    /// The data folder.
    home: []const u8,
    store: store_mod.Store,
    path_var: []const u8 = "/usr/local/bin:/usr/bin:/bin",
    home_var: []const u8 = "",
    system_vars: []const util.Var = &.{},
    /// Where harness's own program is: what comes with it is looked for
    /// there first.
    exe_dir: []const u8 = "",
    now_s: i64,
    /// Providers' keys from the environment (ANTHROPIC_API_KEY,
    /// OPENAI_API_KEY), used when none is stored.
    env_keys: EnvKeys = .{},
    /// The sqlite3 that reads Messages' database (HARNESS_IMESSAGE_SQLITE
    /// names a stand-in).
    imessage_sqlite: []const u8 = imessage.default_sqlite,
};

pub const EnvKeys = struct {
    anthropic: ?[]const u8 = null,
    openai: ?[]const u8 = null,
    venice: ?[]const u8 = null,

    fn of(k: EnvKeys, provider: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, provider, "anthropic")) return k.anthropic;
        if (std.mem.eql(u8, provider, "openai")) return k.openai;
        if (std.mem.eql(u8, provider, "venice")) return k.venice;
        return null;
    }
};

/// config.ini read as harness reads it: with no provider set up, a key
/// stored or in the environment picks one (config.autoProvider).
fn settings(a: Allocator, env: Env, cfg_text: []const u8) !config.Config {
    var cfg = try config.parse(a, cfg_text);
    var at: config.KeysAt = .{};
    for ([_][]const u8{ "anthropic", "openai" }, [_]*bool{ &at.anthropic, &at.openai }) |name, flag| {
        flag.* = env.env_keys.of(name) != null or (env.store.get(env.io, a, name) catch null) != null;
    }
    _ = config.autoProvider(&cfg, at);
    return cfg;
}

/// One piece: its name, what doctor says of it, whether it works (a piece
/// not set up, and optional, works).
pub const Line = struct { name: []const u8, text: []const u8, ok: bool };

/// Doctor's lines, as it prints them.
pub fn text(a: Allocator, lines: []const Line) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (lines) |l| try o.print(a, "{s}: {s}\n", .{ l.name, l.text });
    return o.items;
}

pub fn allOk(lines: []const Line) bool {
    for (lines) |l| if (!l.ok) return false;
    return true;
}

fn read(env: Env, a: Allocator, path: []const u8) []const u8 {
    return Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(1 << 20)) catch "";
}

fn stored(env: Env, a: Allocator, name: []const u8) ?[]const u8 {
    return env.store.get(env.io, a, name) catch null;
}

/// Every piece, checked now. A check that reaches out (Telegram's getMe,
/// one short model request, homemcp's and carcloud's own checks) takes at
/// most its own time.
pub fn check(a: Allocator, env: Env) ![]const Line {
    var out: std.ArrayList(Line) = .empty;
    const p = try core.Paths.init(a, env.home);
    const cfg_text = Io.Dir.cwd().readFileAlloc(env.io, p.config, a, .limited(1 << 20)) catch {
        try out.append(a, .{ .name = "Settings", .text = try std.fmt.allocPrint(a, "no data folder at {s}. Make one: harness init", .{env.home}), .ok = false });
        return out.items;
    };
    // harness run
    var hb: [256]u8 = undefined;
    const h = core.health(env.io, p, env.now_s, &hb);
    try out.append(a, .{ .name = "harness run", .text = if (h.ok) try a.dupe(u8, h.text) else try std.fmt.allocPrint(a, "{s}. Start it: harness run (and keep it running)", .{h.text}), .ok = h.ok });
    // the settings files
    const cfg = settings(a, env, cfg_text) catch {
        const why = (core.parseProblem(a, "config.ini", cfg_text, config.parse) catch null) orelse "config.ini has an error";
        try out.append(a, .{ .name = "Settings", .text = try std.fmt.allocPrint(a, "{s}. Fix that line; harness doctor again", .{why}), .ok = false });
        return out.items;
    };
    if (try core.settingsProblem(env.io, a, p)) |why| {
        try out.append(a, .{ .name = "Settings", .text = try std.fmt.allocPrint(a, "{s}", .{why}), .ok = false });
    } else try out.append(a, .{ .name = "Settings", .text = "every file reads", .ok = true });
    try out.append(a, try bot(a, env, cfg, p));
    try out.append(a, try modelLine(a, env, cfg));
    // the home and the car: where either is connected, or the folder is a
    // home butler's; an install with neither has nothing to connect
    if (butlerFolder(a, env, cfg, p)) {
        try out.append(a, try program(a, env, p, "home"));
        try out.append(a, try program(a, env, p, "car"));
    }
    try out.append(a, try sandboxLine(a, env, p));
    if (try snapshotsLine(a, env, p)) |l| try out.append(a, l);
    try out.append(a, try auditLine(a, env, p));
    try out.appendSlice(a, try triggerLines(a, env, p));
    try out.append(a, try voiceLine(a, env, cfg));
    try out.append(a, try hereLine(a, env, cfg, p));
    try out.append(a, try mcpLine(a, env, p));
    try out.append(a, try computerLine(a, env, p));
    if (try sleepLine(a, env, cfg)) |l| try out.append(a, l);
    try out.append(a, try quietLine(a, env, cfg, p));
    try out.append(a, try mediaLine(a, env, cfg));
    try out.append(a, try picturesLine(a, env, cfg));
    try out.append(a, try photoLine(a, env, cfg));
    try out.append(a, try mediaBoxLine(a, env, cfg));
    if (try imessageLine(a, env, cfg, p)) |l| try out.append(a, l);
    return out.items;
}

/// This computer: its disks, memory and Wi-Fi signal, a nearly full disk
/// marked, and what else needs attention (computer.zig). Never a failed
/// line: what it says is the owner's to act on, and harness works either
/// way.
fn computerLine(a: Allocator, env: Env, p: core.Paths) !Line {
    const cenv: computer.Env = .{ .io = env.io, .data = env.home, .workspace = p.workspace, .now_s = env.now_s };
    return .{ .name = "Computer", .text = try computer.doctorText(a, computer.read(a, cenv), env.now_s), .ok = true };
}

/// When this computer goes to sleep by itself and what `[computer]` does
/// about it (awake.zig); null where there is nothing to say.
fn sleepLine(a: Allocator, env: Env, cfg: config.Config) !?Line {
    const l = (try awake.doctorLine(a, awake.sleeps(a, env.io), cfg.computer.awake, cfg.computer.wake)) orelse return null;
    return .{ .name = "Sleep", .text = l.text, .ok = l.ok };
}

/// iMessage, when `[imessage]` is on: whether Messages' database reads
/// (Full Disk Access), and what Messages said of harness's last send
/// (Automation). Nothing is sent, and no permission is asked for.
pub fn imessageLine(a: Allocator, env: Env, cfg: config.Config, p: core.Paths) !?Line {
    if (!cfg.imessage.on) return null;
    const name = "iMessage";
    const db = imessage.dbPath(a, cfg.imessage.db, env.home_var) catch return .{ .name = name, .text = "[imessage] db starts with ~/ and no home folder is set (HOME)", .ok = false };
    var stop: std.atomic.Value(bool) = .init(false);
    const poller: imessage.Poller = .{ .io = env.io, .sqlite = env.imessage_sqlite, .db = db };
    _ = poller.newest(a, &stop) catch |e| {
        const missing = if (Io.Dir.cwd().statFile(env.io, db, .{})) |_| false else |se| se == error.FileNotFound;
        if (missing) return .{ .name = name, .text = try std.fmt.allocPrint(a, "no Messages database at {s}. Sign Messages in on this Mac with harness's own Apple ID (docs/imessage.md)", .{db}), .ok = false };
        if (e == error.MayNotReadMessages) return .{ .name = name, .text = "harness can't read Messages' database. Give Full Disk Access to the program that runs harness: System Settings, Privacy & Security, Full Disk Access; then restart harness", .ok = false };
        return .{ .name = name, .text = try std.fmt.allocPrint(a, "Messages' database at {s} doesn't read ({s})", .{ db, @errorName(e) }), .ok = false };
    };
    const st = std.mem.trim(u8, read(env, a, try std.fs.path.join(a, &.{ p.state, "imessage-automation" })), " \t\r\n");
    if (std.mem.eql(u8, st, "refused")) return .{ .name = name, .text = "reads Messages' database; Messages refused to send for harness. Allow the program that runs harness to control Messages: System Settings, Privacy & Security, Automation; then restart harness", .ok = false };
    if (std.mem.eql(u8, st, "ok")) return .{ .name = name, .text = "reads Messages' database and sends through Messages", .ok = true };
    return .{ .name = name, .text = "reads Messages' database; whether Messages lets harness send is known at the first reply (Automation, docs/imessage.md)", .ok = true };
}

/// What the `download` tool has to work with: yt-dlp (for pages with a
/// video on them) and ffmpeg (to join picture and sound). Neither is
/// needed for the rest of harness, so their absence is said and is fine;
/// a path set in config.ini with nothing there is a mistake.
/// gallery-dl, which saves the pictures of a post or a gallery.
fn photoLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    const name = "Photo posts";
    const set = cfg.media.gallerydl;
    if (util.findProgram(env.io, a, "gallery-dl", set, env.exe_dir, env.path_var)) |g| return .{ .name = name, .text = try std.fmt.allocPrint(a, "gallery-dl at {s}", .{g}), .ok = true };
    if (set.len > 0) return .{ .name = name, .text = try std.fmt.allocPrint(a, "[media] gallerydl = {s} in config.ini is not there. Set where gallery-dl is, or take the line out", .{set}), .ok = false };
    return .{ .name = name, .text = "no gallery-dl: a photo post or a gallery is not saved. Install gallery-dl, or set [media] gallerydl in config.ini", .ok = true };
}

/// Whether yt-dlp and gallery-dl run in their sandbox, and why not.
/// Either way is fine: outside it they run as the owner, as before.
fn mediaBoxLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    const name = "Media sandbox";
    const m = cfg.media;
    const as_you = "yt-dlp and gallery-dl run as you, outside a sandbox";
    if (!m.sandbox) return .{ .name = name, .text = as_you ++ " ([media] sandbox = off)", .ok = true };
    // on Windows there is no such sandbox, cookies or not
    if (builtin.os.tag == .windows) return .{ .name = name, .text = as_you ++ ": their sandbox is not built on Windows yet", .ok = true };
    if (m.cookies_from_browser.len > 0) return .{ .name = name, .text = as_you ++ ": cookies_from_browser has them read the browser's cookie store (and on macOS the Keychain), which a sandbox refuses", .ok = true };
    if (try sandbox.unavailable(env.io, a)) |why| return .{ .name = name, .text = try std.fmt.allocPrint(a, as_you ++ ": no sandbox can be made here ({s})", .{why}), .ok = true };
    return .{ .name = name, .text = "yt-dlp and gallery-dl run in a sandbox: the media folder, a home of their own, outside hosts through harness (each connection logged); [media] sandbox = off runs them as you", .ok = true };
}

/// What reads the text in pictures on this computer (ocr.zig), and what
/// is not read without it: a stored secret in a photo is seen only where
/// a program reads the photo first.
fn picturesLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    const name = "Text in pictures";
    const d = cfg.documents;
    const without = "a photo or a scan is not read on this computer: a stored secret in one is not seen, and a scanned PDF gives no text";
    if (std.mem.eql(u8, d.ocr, ocr.off)) return .{ .name = name, .text = "off ([documents] ocr = off in config.ini): " ++ without, .ok = true };
    if (d.pdftoppm.len > 0) {
        _ = Io.Dir.cwd().statFile(env.io, d.pdftoppm, .{}) catch return .{ .name = name, .text = try std.fmt.allocPrint(a, "[documents] pdftoppm = {s} in config.ini is not there. Set where pdftoppm is, or take the line out", .{d.pdftoppm}), .ok = false };
    }
    const e = ocr.find(env.io, a, d.ocr, env.exe_dir, env.path_var) orelse {
        if (d.ocr.len > 0) return .{ .name = name, .text = try std.fmt.allocPrint(a, "[documents] ocr = {s} in config.ini is not there. Set where the program is, or take the line out", .{d.ocr}), .ok = false };
        // macOS: a headsight from before it read files
        if (builtin.os.tag == .macos) if (util.findProgram(env.io, a, "headsight", "", env.exe_dir, env.path_var)) |hs|
            return .{ .name = name, .text = try std.fmt.allocPrint(a, "no program for it: headsight at {s} does not read files yet (a newer one does: headsight help text names --file). Until then " ++ without ++ ". Or install tesseract", .{hs}), .ok = true };
        return .{ .name = name, .text = "no program for it: " ++ without ++ ". Install tesseract" ++ (if (builtin.os.tag == .macos) ", or headsight (Apple's text recognition)" else "") ++ ", or set [documents] ocr in config.ini", .ok = true };
    };
    // Windows's own: whether it has a language to read with
    if (e.kind == .windows) {
        if (try ocr.windowsGap(a, .{ .io = env.io, .engine = e, .lang = d.ocr_lang, .path_var = env.path_var, .system_vars = env.system_vars })) |why|
            return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s}: until then " ++ without ++ ". In Windows's settings add text recognition (OCR) for one of your languages, under the language's features; or install tesseract", .{why}), .ok = true };
    }
    // tesseract: whether it has the data of the language it is to read
    // with (the one set, else English). A language set that is not there
    // is a fault of the settings.
    if (e.kind == .tesseract) {
        if (try ocr.tesseractGap(a, .{ .io = env.io, .engine = e, .lang = d.ocr_lang, .path_var = env.path_var, .system_vars = env.system_vars })) |why|
            return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s}: until then " ++ without ++ ". Install tesseract's data for it, or change [documents] ocr_lang in config.ini", .{why}), .ok = d.ocr_lang.len == 0 };
    }
    const rest = if (d.pdftoppm.len > 0) try std.fmt.allocPrint(a, "; pdftoppm at {s}", .{d.pdftoppm}) else "; a scanned page whose picture is not a JPEG is not read (set [documents] pdftoppm in config.ini)";
    return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s} at {s}, on this computer only{s}", .{ e.label(), e.path, rest }), .ok = true };
}

fn mediaLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    const name = "Media";
    const m = cfg.media;
    const ytdlp = util.findProgram(env.io, a, "yt-dlp", m.ytdlp, env.exe_dir, env.path_var);
    const ffmpeg = util.findProgram(env.io, a, "ffmpeg", m.ffmpeg, "", env.path_var);
    if (m.ytdlp.len > 0 and ytdlp == null) return .{ .name = name, .text = try std.fmt.allocPrint(a, "[media] ytdlp = {s} in config.ini is not there. Set where yt-dlp is, or take the line out", .{m.ytdlp}), .ok = false };
    if (m.ffmpeg.len > 0 and ffmpeg == null) return .{ .name = name, .text = try std.fmt.allocPrint(a, "[media] ffmpeg = {s} in config.ini is not there. Set where ffmpeg is, or take the line out", .{m.ffmpeg}), .ok = false };
    const y = ytdlp orelse return .{ .name = name, .text = "no yt-dlp: a media file's own address is saved, a page with a video on it is not. Install yt-dlp, or set [media] ytdlp in config.ini", .ok = true };
    if (ffmpeg) |f| {
        if (try util.programFails(env.io, a, f)) |why| return .{ .name = name, .text = try std.fmt.allocPrint(a, "yt-dlp at {s}; ffmpeg at {s} does not run ({s}): a video is the best single file with picture and sound, and live does not work. Reinstall ffmpeg, or set [media] ffmpeg in config.ini", .{ y, f, why }), .ok = false };
        return .{ .name = name, .text = try std.fmt.allocPrint(a, "yt-dlp at {s}, ffmpeg at {s}", .{ y, f }), .ok = true };
    }
    return .{ .name = name, .text = try std.fmt.allocPrint(a, "yt-dlp at {s}; no ffmpeg: a video is the best single file with picture and sound, often a smaller one. Install ffmpeg, or set [media] ffmpeg in config.ini", .{y}), .ok = true };
}

/// Where the commands of runs nobody watches run (`[default] unattended`,
/// the built-in sandbox unless environments.ini says otherwise), and
/// whether that can be made here: where it can't they are refused.
/// What the owner's own rules, grants and services let through
/// (audit.zig). Wide lines are the owner's to write, so this never counts
/// as a piece that doesn't work: it says the number and where to look.
fn auditLine(a: Allocator, env: Env, p: core.Paths) !Line {
    const name = "Your rules";
    return switch (try audit.ofHome(env.gpa, a, env.io, p, env.now_s)) {
        // (a file that doesn't read is the Settings line's)
        .problem => .{ .name = name, .text = "not tried: see Settings", .ok = true },
        .report => |r| .{ .name = name, .text = try audit.line(a, r), .ok = true },
    };
}

/// What of the kept snapshots harness can't read; null: nothing.
fn snapshotsLine(a: Allocator, env: Env, p: core.Paths) !?Line {
    var store: snapshots.Store = .{ .gpa = env.gpa, .io = env.io, .dir = p.snapshots };
    defer store.deinit();
    const bad = try store.unreadable(a);
    if (bad.len == 0) return null;
    return .{ .name = "Snapshots", .text = try std.fmt.allocPrint(a, "harness can't read {s}; no kept copy is deleted until it can", .{try std.mem.join(a, ", ", bad)}), .ok = false };
}

fn sandboxLine(a: Allocator, env: Env, p: core.Paths) !Line {
    const name = "Routines' commands";
    // (a file that doesn't read is the Settings line's)
    const list = environments.parse(a, read(env, a, p.environments)) catch return .{ .name = name, .text = "environments.ini doesn't read: see Settings", .ok = false };
    const e = list.find(list.unattended) orelse return .{ .name = name, .text = "run on this machine (environments.ini: unattended = host)", .ok = true };
    if (e.kind != .sandbox) return .{ .name = name, .text = try std.fmt.allocPrint(a, "run in {s} ({s})", .{ e.name, try environments.describe(a, e.*) }), .ok = true };
    if (try core.Core.sandboxMissing(env.io, a, list)) |why| return .{ .name = name, .text = std.mem.trimEnd(u8, why, "."), .ok = false };
    return .{ .name = name, .text = try std.fmt.allocPrint(a, "run in {s} ({s}), by {s}", .{ e.name, try environments.describe(a, e.*), sandbox.backend }), .ok = true };
}

fn bot(a: Allocator, env: Env, cfg: config.Config, p: core.Paths) !Line {
    if (!cfg.chat.telegram) return .{ .name = "Bot", .text = "Telegram is off in config.ini; the desk is the way in (harness open)", .ok = true };
    // no token: the desk alone, which is fine
    const token = stored(env, a, cfg.chat.token) orelse return .{ .name = "Bot", .text = try std.fmt.allocPrint(a, "no bot token stored, so Telegram is off; the desk is the way in (harness open). For your phone: harness secret add {s}", .{cfg.chat.token}), .ok = true };
    var b = telegram.Bot.init(env.gpa, env.io, cfg.chat.api, token) catch return .{ .name = "Bot", .text = "[chat] api in config.ini is not a valid address", .ok = false };
    defer b.deinit();
    const me = b.getMe(a) catch |e| return .{ .name = "Bot", .text = if (e == error.TelegramRefused) try std.fmt.allocPrint(a, "Telegram refused the token stored as {s}. Store the right one: harness secret add {s}", .{ cfg.chat.token, cfg.chat.token }) else try std.fmt.allocPrint(a, "Telegram didn't answer ({s}). Check the network, then harness doctor again", .{@errorName(e)}), .ok = false };
    const paired = if (Io.Dir.cwd().statFile(env.io, p.owner, .{})) |_| true else |_| false;
    if (!paired) return .{ .name = "Bot", .text = try std.fmt.allocPrint(a, "@{s} answers, but nobody is paired. With harness run going: harness pair, then send /pair CODE to @{s}", .{ me.username, me.username }), .ok = false };
    return .{ .name = "Bot", .text = try std.fmt.allocPrint(a, "@{s} answers; you are paired", .{me.username}), .ok = true };
}

/// The key `secret` of provider `provider`, from the store (doctor's own
/// lookup: it holds no Core).
fn storeKey(ctx: ?*anyopaque, a: Allocator, provider: []const u8, secret: []const u8) ?[]const u8 {
    const env: *const Env = @ptrCast(@alignCast(ctx.?));
    return (env.store.get(env.io, a, secret) catch null) orelse env.env_keys.of(provider);
}

fn modelLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    var e = env;
    const set = try model.Providers.resolve(a, config.providerSettings(cfg), .{ .ctx = @ptrCast(&e), .get = storeKey });
    const choice = set.pick(cfg.model.model);
    var client = set.client(env.gpa, env.io, cfg.model.model, 8) catch return .{ .name = "Model", .text = try std.fmt.allocPrint(a, "the address for {s} in config.ini is not valid", .{choice.provider.name}), .ok = false };
    defer client.deinit();
    // one short request: whether the address and the key work
    const started = util.nowMs(env.io);
    _ = client.send(a, "Answer with the word ok.", &.{.{ .role = .user, .blocks = &.{.{ .text = "ok?" }} }}, &.{}) catch |err| {
        return .{ .name = "Model", .text = std.mem.trimEnd(u8, try client.failure(a, err), "."), .ok = false };
    };
    const ms = util.nowMs(env.io) - started;
    return .{ .name = "Model", .text = try std.fmt.allocPrint(a, "{s} at {s} answers ({d}.{d} s; doctor's one short request)", .{ choice.model, choice.provider.name, @divFloor(ms, 1000), @divFloor(@mod(ms, 1000), 100) }), .ok = true };
}

/// Whether the folder is a home butler's: `harness init --butler` was run
/// (quiet hours on in config.ini, or the errands skill it writes), the
/// home or the car is in mcp.ini, `/setup` wrote a file for one, or a
/// token for one is stored.
fn butlerFolder(a: Allocator, env: Env, cfg: config.Config, p: core.Paths) bool {
    if (cfg.butler.quiet != null) return true;
    for (mcp.parseConfig(a, read(env, a, p.mcp)) catch &.{}) |sc| {
        if (std.mem.eql(u8, sc.name, "home") or std.mem.eql(u8, sc.name, "car")) return true;
    }
    for ([_][]const []const u8{ &.{ env.home, "home.ini" }, &.{ env.home, "car.ini" }, &.{ p.skills, "errands", "SKILL.md" } }) |parts| {
        const path = std.fs.path.join(a, parts) catch continue;
        if (Io.Dir.cwd().statFile(env.io, path, .{})) |_| return true else |_| {}
    }
    return stored(env, a, "ha") != null or stored(env, a, "smartcar") != null;
}

/// The home (`home`, homemcp) or the car (`car`, carcloud): mcp.ini's
/// section, its program's own check of its file.
fn program(a: Allocator, env: Env, p: core.Paths, which: []const u8) !Line {
    const home = std.mem.eql(u8, which, "home");
    const name: []const u8 = if (home) "Home" else "Car";
    const cfgs = mcp.parseConfig(a, read(env, a, p.mcp)) catch &.{};
    const sc = for (cfgs) |x| {
        if (std.mem.eql(u8, x.name, which)) break x;
    } else return .{ .name = name, .text = if (home) "not connected. In the chat: /setup home" else "not connected. In the chat: /setup car, if your car is on Smartcar", .ok = true };
    const argv = mcp.splitCommand(a, sc.command) catch return .{ .name = name, .text = try std.fmt.allocPrint(a, "mcp.ini's [{s}] command doesn't read", .{which}), .ok = false };
    if (argv.len != 2) return .{ .name = name, .text = try std.fmt.allocPrint(a, "mcp.ini's [{s}] is not as /setup writes it (PROGRAM FILE); harness can't check it", .{which}), .ok = true };
    var vars = std.process.Environ.Map.init(a);
    for (env.system_vars) |v| try vars.put(v.name, v.value);
    try vars.put("PATH", env.path_var);
    if (env.home_var.len > 0) try vars.put("HOME", env.home_var);
    var secrets: std.ArrayList(scrub.Secret) = .empty;
    for (sc.secrets) |es| {
        const v = stored(env, a, es.secret) orelse return .{ .name = name, .text = try std.fmt.allocPrint(a, "its secret {s} is not stored: harness secret add {s}", .{ es.secret, es.secret }), .ok = false };
        try vars.put(es.env, v);
        try secrets.append(a, .{ .name = es.secret, .value = v });
    }
    const r = std.process.run(a, env.io, .{
        .argv = &.{ argv[0], "check", argv[1] },
        .environ_map = &vars,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    }) catch |e| return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s} didn't run ({s}). Is it still at {s}?", .{ std.fs.path.basename(argv[0]), @errorName(e), argv[0] }), .ok = false };
    var mask = try scrub.Scrubber.init(a, secrets.items);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        const err = try mask.scrubAlloc(a, std.mem.trim(u8, r.stderr, " \t\r\n"));
        var first: []const u8 = err[0 .. std.mem.indexOfScalar(u8, err, '\n') orelse err.len];
        // its own name in front goes ("homemcp: …")
        const prog: []const u8 = if (home) "homemcp" else "carcloud";
        for ([_][]const u8{ "homemcp: discover: ", "homemcp: ", "carcloud: " }) |own| if (std.mem.startsWith(u8, first, own)) {
            first = first[own.len..];
            break;
        };
        first = std.mem.trimEnd(u8, first, ".");
        const what_to_do: []const u8 = if (home) "Fix it, or /setup home again" else "Fix it, or /setup car again";
        return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s} check says: {s}. {s}", .{ prog, first, what_to_do }), .ok = false };
    }
    const outp = try mask.scrubAlloc(a, r.stdout);
    if (home) {
        // its first two lines: the home, and whether changes come in
        var it = std.mem.splitScalar(u8, outp, '\n');
        const first = std.mem.trim(u8, it.next() orelse "", " \r");
        const second = std.mem.trim(u8, it.next() orelse "", " \r");
        return .{ .name = name, .text = try std.fmt.allocPrint(a, "{s} {s}", .{ first, second }), .ok = true };
    }
    var battery: []const u8 = "?";
    var age: []const u8 = "";
    var it = std.mem.splitScalar(u8, outp, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "battery: ")) battery = std.mem.trimEnd(u8, l["battery: ".len..], "% \r");
        if (std.mem.startsWith(u8, l, "data: ")) age = std.mem.trimEnd(u8, l["data: ".len..], " \r");
    }
    return .{ .name = name, .text = try std.fmt.allocPrint(a, "answers: battery {s} %{s}{s}", .{ battery, if (age.len > 0) ", data " else "", age }), .ok = true };
}

fn triggerLines(a: Allocator, env: Env, p: core.Paths) ![]const Line {
    var out: std.ArrayList(Line) = .empty;
    var d: triggers.Diag = .{};
    const list = triggers.parse(a, read(env, a, p.triggers), .triggers, &d) catch {
        try out.append(a, .{ .name = "Triggers", .text = try std.fmt.allocPrint(a, "triggers.ini line {d} doesn't read: {s}", .{ d.line, d.why }), .ok = false });
        return out.items;
    };
    var bad: usize = 0;
    for (list) |tr| {
        if (!tr.isEvent()) continue;
        const st = (tstate.Dir{ .io = env.io, .path = try std.fs.path.join(a, &.{ p.triggers_state, tr.name }) }).loadState(a);
        if (st.paused.len > 0) {
            bad += 1;
            try out.append(a, .{ .name = "Triggers", .text = try std.fmt.allocPrint(a, "{s} is paused: {s}. In the chat: /trigger resume {s}", .{ tr.name, st.paused, tr.name }), .ok = false });
        } else if (st.failures >= 5) {
            bad += 1;
            try out.append(a, .{ .name = "Triggers", .text = try std.fmt.allocPrint(a, "{s} failed its last {d} polls. In the chat: /trigger test {s} says why", .{ tr.name, st.failures, tr.name }), .ok = false });
        }
    }
    if (bad == 0) try out.append(a, .{ .name = "Triggers", .text = if (list.len == 0) "none in triggers.ini" else try std.fmt.allocPrint(a, "{d} in triggers.ini, none paused or failing", .{list.len}), .ok = true });
    // briefs.ini and tasks.ini of before (0.4.1): doctor reads, the next
    // start moves them, so the count above is not all there is
    const briefs = if (Io.Dir.cwd().access(env.io, p.briefs, .{})) |_| true else |_| false;
    const tasks = if (Io.Dir.cwd().access(env.io, p.tasks, .{})) |_| true else |_| false;
    if (briefs or tasks) {
        const which = if (briefs and tasks) "briefs.ini and tasks.ini of before move" else if (briefs) "briefs.ini of before moves" else "tasks.ini of before moves";
        try out.append(a, .{ .name = "Triggers", .text = try std.fmt.allocPrint(a, "{s} into triggers.ini at harness's next start, and {s} not looked at here", .{ which, if (briefs and tasks) "are" else "is" }), .ok = true });
    }
    return out.items;
}

fn voiceLine(a: Allocator, env: Env, cfg: config.Config) !Line {
    if (cfg.voice.provider.len == 0) return .{ .name = "Voice notes", .text = "off. To have them: [voice] in config.ini (README: Voice notes)", .ok = true };
    const set = try model.Providers.resolve(a, config.providerSettings(cfg), model.no_keys);
    const prov = set.find(cfg.voice.provider) orelse return .{ .name = "Voice notes", .text = try std.fmt.allocPrint(a, "no provider called {s}", .{cfg.voice.provider}), .ok = false };
    if (prov.auth == .none) return .{ .name = "Voice notes", .text = try std.fmt.allocPrint(a, "{s} ({s}), no key needed", .{ prov.name, cfg.voice.model }), .ok = true };
    if (stored(env, a, prov.key_name) == null) return .{ .name = "Voice notes", .text = try std.fmt.allocPrint(a, "no {s} key stored. harness secret add {s}", .{ prov.name, prov.key_name }), .ok = false };
    return .{ .name = "Voice notes", .text = try std.fmt.allocPrint(a, "{s} ({s}), its key stored", .{ prov.name, cfg.voice.model }), .ok = true };
}

/// This computer as a speaker (`[voice] here`): its voice (`[desk]
/// speak`'s provider and its key), its player, its name. Nothing is
/// played and no provider is asked.
fn hereLine(a: Allocator, env: Env, cfg: config.Config, p: core.Paths) !Line {
    const here = @import("here.zig");
    const sp = cfg.desk.speak;
    const speaks = config.speakApi(cfg, sp) != null;
    var key_missing: ?[]const u8 = null;
    if (speaks) {
        const set = try model.Providers.resolve(a, config.providerSettings(cfg), model.no_keys);
        if (set.find(sp)) |prov| {
            if (prov.auth != .none and stored(env, a, prov.key_name) == null) key_missing = prov.key_name;
        }
    }
    var taken = false;
    for (mcp.parseConfig(a, read(env, a, p.mcp)) catch &.{}) |sc| {
        if (std.mem.eql(u8, sc.name, here.name)) taken = true;
    }
    const player: ?[]const u8 = if (here.findPlayer(env.io, a, @import("builtin").os.tag, cfg.voice.player, env.path_var)) |pl| pl.label else |_| null;
    const st = try here.status(a, .{ .on = cfg.voice.here, .taken = taken, .speak = sp, .speaks = speaks, .key_missing = key_missing, .player_set = cfg.voice.player, .player = player });
    return .{ .name = "Voice here", .text = st.text, .ok = st.ok };
}

/// mcp.ini: how many servers, a section that doesn't read (it is not
/// started), and an `env =` whose name looks like a secret's (read, but
/// worth a look: a secret belongs in the store).
fn mcpLine(a: Allocator, env: Env, p: core.Paths) !Line {
    const name = "MCP";
    const got = try core.mcpSections(a, read(env, a, p.mcp));
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{d} server{s} in mcp.ini", .{ got.cfgs.len, if (got.cfgs.len == 1) "" else "s" });
    var notes: std.ArrayList(u8) = .empty;
    try notes.appendSlice(a, got.bad);
    for (got.cfgs) |sc| try notes.appendSlice(a, try mcp.envWarnings(a, sc));
    var lines = std.mem.tokenizeScalar(u8, notes.items, '\n');
    while (lines.next()) |l| try o.print(a, "; {s}", .{l});
    return .{ .name = name, .text = o.items, .ok = got.bad.len == 0 };
}

fn quietLine(a: Allocator, env: Env, cfg: config.Config, p: core.Paths) !Line {
    var q = quiet_mod.Store.init(env.gpa, env.io, try std.fs.path.join(a, &.{ p.state, "quiet" }));
    defer q.deinit();
    q.load() catch {};
    const hours = q.effective(cfg.butler.quiet) orelse return .{ .name = "Quiet hours", .text = "off. In the chat: /quiet on (22:00-07:00)", .ok = true };
    var hb: [24]u8 = undefined;
    return .{ .name = "Quiet hours", .text = try std.fmt.allocPrint(a, "{s}; posts come without a sound then, urgent ones ring", .{quiet_mod.hoursText(&hb, hours)}), .ok = true };
}

// ---- the report ----

/// Every stored secret the folder names (its config's keys, the providers',
/// MCP servers' secrets, tokens and sign-ins, folders.ini's variables, the
/// logins', Home Assistant's and Smartcar's) and, with the file store,
/// every file in it: what the report is masked with. (The Keychain and the
/// Credential Manager are asked by name: they aren't listed.)
pub fn storedSecrets(a: Allocator, env: Env) ![]const scrub.Secret {
    const p = try core.Paths.init(a, env.home);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, &.{ "ha", "smartcar", "omnigate", "telegram", "search" });
    if (config.parse(a, read(env, a, p.config))) |cfg| {
        try names.appendSlice(a, &.{ cfg.model.key, cfg.chat.token, cfg.search.key });
        const set = try model.Providers.resolve(a, config.providerSettings(cfg), model.no_keys);
        for (set.list) |pr| try names.append(a, pr.key_name);
    } else |_| {}
    const cfgs = mcp.parseConfig(a, read(env, a, p.mcp)) catch &.{};
    var out: std.ArrayList(scrub.Secret) = .empty;
    // the environment's keys too, under their variables' names
    if (env.env_keys.anthropic) |v| try out.append(a, .{ .name = "ANTHROPIC_API_KEY", .value = v });
    if (env.env_keys.openai) |v| try out.append(a, .{ .name = "OPENAI_API_KEY", .value = v });
    if (env.env_keys.venice) |v| try out.append(a, .{ .name = "VENICE_API_KEY", .value = v });
    for (cfgs) |sc| {
        for (sc.secrets) |es| try names.append(a, es.secret);
        if (sc.token.len > 0) try names.append(a, sc.token);
        if (sc.login) {
            var nb: [40]u8 = undefined;
            const name = try a.dupe(u8, mcp.signinSecret(&nb, sc.name));
            if (oauth.load(env.io, a, env.store, name) catch null) |tk| try out.appendSlice(a, try tk.secrets(a, name));
        }
    }
    if (folders.parse(a, read(env, a, p.folders))) |f| {
        for (f.sections) |sec| for (sec.vars) |v| try names.append(a, v.secret);
    } else |_| {}
    for (logins.parse(a, read(env, a, p.logins)) catch &.{}) |l| for ([_]logins.Kind{ .password, .totp }) |k| {
        var nb: [96]u8 = undefined;
        try names.append(a, try a.dupe(u8, logins.secretName(&nb, l.name, k)));
    };
    switch (env.store) {
        .dir => |d| if (Io.Dir.cwd().openDir(env.io, d, .{ .iterate = true })) |dir_c| {
            var dir = dir_c;
            defer dir.close(env.io);
            var it = dir.iterate();
            while (it.next(env.io) catch null) |e| if (e.kind == .file) try names.append(a, try a.dupe(u8, e.name));
        } else |_| {},
        else => {},
    }
    for (names.items, 0..) |n, i| {
        if (n.len == 0) continue;
        const seen = for (names.items[0..i]) |m| {
            if (std.mem.eql(u8, m, n)) break true;
        } else false;
        if (seen) continue;
        const v = stored(env, a, n) orelse continue;
        try out.append(a, .{ .name = n, .value = v });
    }
    return out.items;
}

/// The report: version, where, doctor's lines, the settings files, the
/// last 200 log lines; every stored secret's value masked, and what looks
/// like a bot token or a password in an address taken out.
pub fn report(a: Allocator, env: Env, version: []const u8, doctor_text: []const u8) ![]const u8 {
    const p = try core.Paths.init(a, env.home);
    var o: std.ArrayList(u8) = .empty;
    var tb: [20]u8 = undefined;
    try o.print(a, "harness report, {s} UTC\nVersion: harness {s} ({s} {s})\nData folder: {s}\n", .{ util.isoTime(&tb, env.now_s)[0..16], version, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), env.home });
    try o.appendSlice(a, "It holds the settings files (stored secrets masked), the log's last 200 lines (masked: what you and harness said in conversations that are not private is in them) and harness doctor's lines. Read it before you send it.\n");
    try o.print(a, "\n== harness doctor ==\n{s}", .{doctor_text});
    const files = [_][2][]const u8{
        .{ "config.ini", p.config },         .{ "rules", p.rules },               .{ "mcp.ini", p.mcp },
        .{ "triggers.ini", p.triggers },     .{ "tasks.ini", p.tasks },           .{ "briefs.ini", p.briefs },
        .{ "folders.ini", p.folders },       .{ "environments.ini", p.environments }, .{ "logins.ini", p.logins },
        .{ "home.ini", try std.fs.path.join(a, &.{ env.home, "home.ini" }) }, .{ "car.ini", try std.fs.path.join(a, &.{ env.home, "car.ini" }) },
        .{ "standing.ini", p.standing },                                   .{ "goals.ini", p.goals },
    };
    for (files) |f| {
        const t0 = read(env, a, f[1]);
        if (t0.len == 0) continue;
        try o.print(a, "\n== {s} ==\n{s}{s}", .{ f[0], t0, if (std.mem.endsWith(u8, t0, "\n")) "" else "\n" });
    }
    // the workflows, whole (the butler's routines among them)
    if (Io.Dir.cwd().openDir(env.io, p.workflows, .{ .iterate = true })) |dir_c| {
        var dir = dir_c;
        defer dir.close(env.io);
        var it = dir.iterate();
        while (it.next(env.io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".wf")) continue;
            const t0 = dir.readFileAlloc(env.io, e.name, a, .limited(1 << 20)) catch continue;
            try o.print(a, "\n== workflows/{s} ==\n{s}{s}", .{ e.name, t0, if (std.mem.endsWith(u8, t0, "\n")) "" else "\n" });
        }
    } else |_| {}
    try o.print(a, "\n== state/status ==\n{s}", .{read(env, a, p.status)});
    // the log's last 200 lines
    const log_text = Io.Dir.cwd().readFileAlloc(env.io, p.log, a, .limited(256 << 20)) catch "";
    var lines: std.ArrayList([]const u8) = .empty;
    var li = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log_text, "\n"), '\n');
    while (li.next()) |l| if (l.len > 0) try lines.append(a, l);
    try o.print(a, "\n== the log's last {d} lines ==\n", .{@min(lines.items.len, 200)});
    for (lines.items[lines.items.len -| 200 ..]) |l| try o.print(a, "{s}\n", .{l});
    var mask = try scrub.Scrubber.init(a, try storedSecrets(a, env));
    return redact(a, try mask.scrubAlloc(a, o.items));
}

/// What `harness report` prints: where the file is, what it holds, and
/// where sending it is described (a home butler's folder: TESTERS.md).
pub fn reportNote(a: Allocator, env: Env, path: []const u8, kb: usize) ![]const u8 {
    const p = try core.Paths.init(a, env.home);
    // a config.ini that does not read is told by what else the folder holds
    const butler = butlerFolder(a, env, config.parse(a, read(env, a, p.config)) catch .{}, p);
    return std.fmt.allocPrint(a, "Wrote {s} ({d} KB): the version, the settings files and the log's last 200 lines, every stored secret masked, and harness doctor's lines.\nRead it before you send it: the log has what you and harness said in conversations that are not private. How to send it: {s} (Sending a report) or CONTRIBUTING.md, at https://github.com/Legatia/zigworks.\n", .{ path, kb, if (butler) "harness/TESTERS.md" else "harness/docs/trying-it.md" });
}

/// What looks like a secret no store names: a Telegram bot token
/// (digits:35 more), a password in an address (`://user:pass@`).
fn redact(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        // ://user:pass@host
        if (std.mem.startsWith(u8, s[i..], "://")) {
            const rest = s[i + 3 ..];
            const end = std.mem.indexOfAny(u8, rest, " \t\r\n\"'/") orelse rest.len;
            if (std.mem.indexOfScalar(u8, rest[0..end], '@')) |at| {
                try o.appendSlice(a, "://[removed]@");
                i += 3 + at + 1;
                continue;
            }
        }
        // a bot token: 6 to 12 digits, a colon, 30 or more of [A-Za-z0-9_-]
        if (std.ascii.isDigit(s[i]) and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1]))) {
            var j = i;
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            if (j - i >= 6 and j - i <= 12 and j < s.len and s[j] == ':') {
                var k = j + 1;
                while (k < s.len and (std.ascii.isAlphanumeric(s[k]) or s[k] == '_' or s[k] == '-')) k += 1;
                if (k - j - 1 >= 30) {
                    try o.appendSlice(a, "[a bot token, removed]");
                    i = k;
                    continue;
                }
            }
        }
        try o.append(a, s[i]);
        i += 1;
    }
    return o.items;
}

// ---- tests ----

const t = std.testing;
const fake_mcp = @import("fake_mcp.zig");

/// A data folder at the fake server, its store in `e`.
const Fold = struct {
    e: model.TestEnv,
    env: Env,
    p: core.Paths,

    fn init(f: *Fold, cfg_extra: []const u8) !void {
        try f.e.init();
        const a = f.e.arena.allocator();
        const home = try std.fs.path.join(a, &.{ f.e.dir, "home" });
        try core.initHome(t.io, a, home);
        f.p = try core.Paths.init(a, home);
        const url = try f.e.url();
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "[model]\nurl = {s}\n[search]\nurl = {s}\n[chat]\napi = {s}\n{s}", .{ url, url, url, cfg_extra }) });
        f.env = .{ .gpa = t.allocator, .io = t.io, .home = home, .store = .{ .dir = try std.fs.path.join(a, &.{ f.e.dir, "secrets" }) }, .now_s = util.nowSeconds(t.io) };
    }

    fn deinit(f: *Fold) void {
        f.e.deinit();
    }

    fn lineOf(f: *Fold, lines: []const Line, name: []const u8) !Line {
        _ = f;
        for (lines) |l| if (std.mem.eql(u8, l.name, name)) return l;
        return error.NoSuchLine;
    }
};

fn expectLine(lines: []const Line, name: []const u8, ok: bool, has: []const u8) !void {
    for (lines) |l| if (std.mem.eql(u8, l.name, name) and std.mem.indexOf(u8, l.text, has) != null) {
        if (l.ok != ok) {
            std.debug.print("{s}: {s} is {s}\n", .{ name, l.text, if (l.ok) "ok" else "not ok" });
            return error.TestUnexpectedResult;
        }
        return;
    };
    std.debug.print("no line {s} with {s} in:\n", .{ name, has });
    for (lines) |l| std.debug.print("  {s}: {s}\n", .{ l.name, l.text });
    return error.TestUnexpectedResult;
}

test "doctor_names_a_snapshot_that_can_t_be_read" {
    if (@import("builtin").os.tag == .windows) return;
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    for (try check(a, f.env)) |l| try t.expect(!std.mem.eql(u8, l.name, "Snapshots"));
    var store: snapshots.Store = .{ .gpa = t.allocator, .io = t.io, .dir = f.p.snapshots };
    defer store.deinit();
    const notes = try std.fs.path.join(a, &.{ f.e.dir, "notes" });
    try Io.Dir.cwd().createDirPath(t.io, notes);
    const one = try store.take(a, .{ .name = "notes", .path = notes }, .{ .when = .hand });
    for (try check(a, f.env)) |l| try t.expect(!std.mem.eql(u8, l.name, "Snapshots"));
    const at = try std.fmt.allocPrint(a, "folders/{s}/{d}", .{ &snapshots.folderKey("notes"), one.id });
    const file = try std.fs.path.join(a, &.{ f.p.snapshots, at });
    try Io.Dir.cwd().setFilePermissions(t.io, file, .fromMode(0), .{});
    try expectLine(try check(a, f.env), "Snapshots", false, try std.fmt.allocPrint(a, "harness can't read snapshots/{s}; no kept copy is deleted until it can", .{at}));
}

test "doctor_has_no_line_for_a_home_or_a_car_where_no_butler_is_set_up" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    // a folder as harness init leaves it: neither is anyone's to connect
    for (try check(a, f.env)) |l| try t.expect(!std.mem.eql(u8, l.name, "Home") and !std.mem.eql(u8, l.name, "Car"));
    // a home butler's (init --butler turns the quiet hours on): both, with what to do
    var b: Fold = undefined;
    try b.init("[butler]\nquiet = 22:00-07:00\n");
    defer b.deinit();
    const lines = try check(b.e.arena.allocator(), b.env);
    try expectLine(lines, "Home", true, "not connected. In the chat: /setup home");
    try expectLine(lines, "Car", true, "not connected. In the chat: /setup car, if your car is on Smartcar");
    // one connected, and nothing else of a butler: the other is said too
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = "[car]\ncommand = carcloud car.ini extra\n" });
    const one = try check(a, f.env);
    try expectLine(one, "Car", true, "is not as /setup writes it");
    try expectLine(one, "Home", true, "not connected. In the chat: /setup home");
}

test "doctor_names_each_broken_piece" {
    var f: Fold = undefined;
    try f.init("[voice]\nprovider = groq\nmodel = whisper-large-v3-turbo\n[provider groq]\napi = openai\nurl = https://api.groq.com/openai/v1\n");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const fake = try Io.Dir.cwd().realPathFileAlloc(t.io, @import("build_options").fake_path, a);
    // the home: its token is a wrong one; the car: its secret not stored
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = try std.fmt.allocPrint(a, "[home]\ncommand = \"{s}\" \"{s}/home.ini\"\nsecret = HA_TOKEN:ha\nmoney = home_guarded\namount = home_guarded:none\n[car]\ncommand = \"{s}\" \"{s}/car.ini\"\nsecret = SMARTCAR_CLIENT_SECRET:smartcar\n", .{ fake, f.env.home, fake, f.env.home }) });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.env.home, "home.ini" }), .data = fake_mcp.discovered_home });
    try f.env.store.put(t.io, "ha", "a-wrong-token-12345");
    // a trigger paused
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.triggers, .data = "[news]\nfeed = https://z.org/f\nsay = {title}\n" });
    try Io.Dir.cwd().createDirPath(t.io, try std.fs.path.join(a, &.{ f.p.triggers_state, "news" }));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.p.triggers_state, "news", "state" }), .data = "{\"polled\":true,\"paused\":\"its source answered 401\"}" });
    const lines = try check(a, f.env);
    try expectLine(lines, "harness run", false, "not running. Start it: harness run");
    try expectLine(lines, "Settings", true, "every file reads");
    try expectLine(lines, "Bot", true, "no bot token stored, so Telegram is off; the desk is the way in (harness open). For your phone: harness secret add telegram");
    try expectLine(lines, "Model", false, "no omnigate key is stored (harness secret add omnigate)");
    try expectLine(lines, "Home", false, "check says: Home Assistant at http://127.0.0.1:8123 refused the token (HA_TOKEN). Fix it, or /setup home again");
    try expectLine(lines, "Car", false, "its secret smartcar is not stored: harness secret add smartcar");
    try expectLine(lines, "Triggers", false, "news is paused: its source answered 401. In the chat: /trigger resume news");
    try expectLine(lines, "Voice notes", false, "no groq key stored. harness secret add groq");
    try expectLine(lines, "Quiet hours", true, "off. In the chat: /quiet on");
    try t.expect(!allOk(lines));
    // a stored secret never in what it says
    try t.expect(std.mem.indexOf(u8, try text(a, lines), "a-wrong-token-12345") == null);
}

test "doctor_says_what_this_computers_voice_has_and_lacks" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    // off: fine, and how to turn it on
    try expectLine(try check(a, f.env), "Voice here", true, "off. To say lines on this computer: [voice] here = on in config.ini");
    const base = try Io.Dir.cwd().readFileAlloc(t.io, f.p.config, a, .unlimited);
    const fake = try Io.Dir.cwd().realPathFileAlloc(t.io, @import("build_options").fake_path, a);
    const player = try std.fmt.allocPrint(a, "player = \"{s}\" --player \"{s}\"\n", .{ fake, try std.fs.path.join(a, &.{ f.e.dir, "played" }) });
    // on, the desk's voice the browser's: no audio for harness
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}\n[voice]\nhere = on\n{s}[desk]\nspeak = browser\n", .{ base, player }) });
    try expectLine(try check(a, f.env), "Voice here", false, "on, but it has no voice: [desk] speak is browser");
    // a provider, its key not stored
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}\n[voice]\nhere = on\n{s}[desk]\nspeak = openai\n", .{ base, player }) });
    try expectLine(try check(a, f.env), "Voice here", false, "on, but no openai key is stored. harness secret add openai");
    // stored: whole, and nothing was played to find out
    try f.env.store.put(t.io, "openai", "sk-voice-here-12345");
    const lines = try check(a, f.env);
    try expectLine(lines, "Voice here", true, "on: lines are said on this computer's current sound output, in openai's voice, played by harness-fake. Try it: /say here Hello");
    try t.expect(std.mem.indexOf(u8, try text(a, lines), "sk-voice-here") == null);
    try t.expectError(error.FileNotFound, Io.Dir.cwd().statFile(t.io, try std.fs.path.join(a, &.{ f.e.dir, "played" }), .{}));
    // no player
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}\n[voice]\nhere = on\nplayer = no-such-player-anywhere\n[desk]\nspeak = openai\n", .{base}) });
    try expectLine(try check(a, f.env), "Voice here", false, "on, but no player was found (no-such-player-anywhere). Set [voice] player in config.ini.");
    // mcp.ini has a server of its name
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}\n[voice]\nhere = on\n{s}[desk]\nspeak = openai\n", .{ base, player }) });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = "[here]\ncommand = some-server\n" });
    try expectLine(try check(a, f.env), "Voice here", false, "on, but mcp.ini has a server named here");
}

test "doctor_says_where_routines_commands_run_and_when_they_cannot" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const name = "Routines' commands";
    // the built-in sandbox, where one can be made
    if (try sandbox.unavailable(t.io, a) == null)
        try expectLine(try check(a, f.env), name, true, "run in sandbox (sandbox; workspace rw, no network), by " ++ sandbox.backend);
    // none can: said, with both ways out
    sandbox.unavailable_override = "install bubblewrap (the bwrap command) to use sandboxes";
    defer sandbox.unavailable_override = null;
    try expectLine(try check(a, f.env), name, false, "are refused on this machine: they run in sandbox, a sandbox, and install bubblewrap (the bwrap command) to use sandboxes. Fix that; or keep them on this machine with unattended = host under [default] in environments.ini, then /reload");
    // on the host by the owner's own line: nothing wrong
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.environments, .data = "[default]\nunattended = host\n" });
    try expectLine(try check(a, f.env), name, true, "run on this machine (environments.ini: unattended = host)");
    // a remote
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.environments, .data = "[default]\nunattended = far\n[far]\nkind = remote\nhost = a@192.0.2.1\n" });
    try expectLine(try check(a, f.env), name, true, "run in far (remote a@192.0.2.1)");
}

test "doctor_names_briefs_and_tasks_of_before_waiting_to_move" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.triggers, .data = "[news]\nfeed = https://z.org/f\nsay = {title}\n" });
    // as 0.4.1 left them: doctor reads, the next start moves them
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.briefs, .data = "[morning]\nat = 07:30\ntopic = Zig | https://z.org/f\n" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.tasks, .data = "[watch]\nevery = 1h\ndo = Look.\n" });
    const lines = try check(a, f.env);
    try expectLine(lines, "Triggers", true, "briefs.ini and tasks.ini of before move into triggers.ini at harness's next start, and are not looked at here");
    try expectLine(lines, "Triggers", true, "1 in triggers.ini, none paused or failing");
    try Io.Dir.cwd().deleteFile(t.io, f.p.briefs);
    try expectLine(try check(a, f.env), "Triggers", true, "tasks.ini of before moves into triggers.ini at harness's next start, and is not looked at here");
}

test "doctor_says_all_is_well_when_it_is" {
    var f: Fold = undefined;
    try f.init("[butler]\nquiet = 22:00-07:00\n");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const fake = try Io.Dir.cwd().realPathFileAlloc(t.io, @import("build_options").fake_path, a);
    try f.env.store.put(t.io, "omnigate", "og-doctor-key-1");
    try f.env.store.put(t.io, "telegram", "123:doctor-telegram-token");
    try f.env.store.put(t.io, "ha", fake_mcp.ha_test_token);
    try f.env.store.put(t.io, "smartcar", fake_mcp.smartcar_test_secret);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.owner, .data = "42" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = try std.fmt.allocPrint(a, "[home]\ncommand = \"{s}\" \"{s}/home.ini\"\nsecret = HA_TOKEN:ha\n[car]\ncommand = \"{s}\" \"{s}/car.ini\"\nsecret = SMARTCAR_CLIENT_SECRET:smartcar\n", .{ fake, f.env.home, fake, f.env.home }) });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.env.home, "home.ini" }), .data = fake_mcp.discovered_home });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.env.home, "car.ini" }), .data = "[car]\nname = The car\n" });
    try f.e.script(1, model.textReply("ok"));
    const lines = try check(a, f.env);
    try expectLine(lines, "Bot", true, "answers; you are paired");
    try expectLine(lines, "Model", true, "claude-sonnet at omnigate answers");
    try expectLine(lines, "Home", true, "Test flat: 7 devices in 4 rooms. Home Assistant at http://127.0.0.1:8123. Changes come in as they happen");
    try expectLine(lines, "Car", true, "answers: battery 34 %, data from 5 minutes ago");
    try expectLine(lines, "Triggers", true, "none in triggers.ini");
    try expectLine(lines, "Voice notes", true, "off");
    try expectLine(lines, "Quiet hours", true, "22:00–07:00; posts come without a sound then, urgent ones ring");
    // the one short request carried the key, as harness's own would
    try t.expect(std.mem.indexOf(u8, try f.e.request(1), "og-doctor-key-1") != null);
}

test "doctor_names_an_mcp_section_that_doesnt_read_and_an_env_named_like_a_secret" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    try expectLine(try check(a, f.env), "MCP", true, "0 servers in mcp.ini");
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = "[notes]\ncommand = notes-mcp\nenv = API_KEY=see-docs\n\n[bad]\ncommand = x\nstart_seconds = 0\n" });
    const lines = try check(a, f.env);
    try expectLine(lines, "MCP", false, "1 server in mcp.ini; mcp.ini line 7 has an error: start_seconds = 0 (");
    try expectLine(lines, "MCP", false, "; [bad] is not started; notes: env API_KEY looks like it holds a secret; if it does, store it (harness secret add NAME) and give it with secret = API_KEY:NAME");
}

test "doctor_says_what_the_download_tool_has_to_work_with" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const exe = if (builtin.os.tag == .windows) ".exe" else "";
    const bin = try std.fs.path.join(a, &.{ f.e.dir, "bin" });
    const beside = try std.fs.path.join(a, &.{ f.e.dir, "beside" });
    try Io.Dir.cwd().createDirPath(t.io, bin);
    try Io.Dir.cwd().createDirPath(t.io, beside);
    f.env.path_var = bin;
    f.env.exe_dir = beside;
    // neither program: the tool still saves a file's own address
    try expectLine(try check(a, f.env), "Media", true, "no yt-dlp: a media file's own address is saved, a page with a video on it is not. Install yt-dlp, or set [media] ytdlp in config.ini");
    // ffmpeg alone changes nothing about that (the stand-in answers -version)
    const ffmpeg = try std.fmt.allocPrint(a, "{s}{c}ffmpeg{s}", .{ bin, std.fs.path.sep, exe });
    try Io.Dir.cwd().copyFile(@import("build_options").fake_path, Io.Dir.cwd(), ffmpeg, t.io, .{});
    try expectLine(try check(a, f.env), "Media", true, "no yt-dlp: ");
    // yt-dlp beside harness, ffmpeg on PATH
    const ytdlp = try std.fmt.allocPrint(a, "{s}{c}yt-dlp{s}", .{ beside, std.fs.path.sep, exe });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = ytdlp, .data = "" });
    try expectLine(try check(a, f.env), "Media", true, try std.fmt.allocPrint(a, "yt-dlp at {s}, ffmpeg at {s}", .{ ytdlp, ffmpeg }));
    // an ffmpeg that is there but does not run is a fault to fix
    try Io.Dir.cwd().deleteFile(t.io, ffmpeg);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = ffmpeg, .data = "" });
    try expectLine(try check(a, f.env), "Media", false, try std.fmt.allocPrint(a, "yt-dlp at {s}; ffmpeg at {s} does not run (", .{ ytdlp, ffmpeg }));
    const broken = try check(a, f.env);
    for (broken) |l| if (std.mem.eql(u8, l.name, "Media")) try t.expect(std.mem.endsWith(u8, l.text, "): a video is the best single file with picture and sound, and live does not work. Reinstall ffmpeg, or set [media] ffmpeg in config.ini"));
    // yt-dlp without ffmpeg
    try Io.Dir.cwd().deleteFile(t.io, ffmpeg);
    try expectLine(try check(a, f.env), "Media", true, try std.fmt.allocPrint(a, "yt-dlp at {s}; no ffmpeg: a video is the best single file with picture and sound, often a smaller one. Install ffmpeg, or set [media] ffmpeg in config.ini", .{ytdlp}));
    // a program set in config.ini that is not there is a mistake to fix
    const cfg_text = try Io.Dir.cwd().readFileAlloc(t.io, f.p.config, a, .limited(1 << 20));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}[media]\nytdlp = {s}/gone/yt-dlp\n", .{ cfg_text, f.e.dir }) });
    try expectLine(try check(a, f.env), "Media", false, try std.fmt.allocPrint(a, "[media] ytdlp = {s}/gone/yt-dlp in config.ini is not there", .{f.e.dir}));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}[media]\nffmpeg = {s}/gone/ffmpeg\n", .{ cfg_text, f.e.dir }) });
    try expectLine(try check(a, f.env), "Media", false, try std.fmt.allocPrint(a, "[media] ffmpeg = {s}/gone/ffmpeg in config.ini is not there", .{f.e.dir}));
}

test "photo_posts_line_says_whether_gallery_dl_is_there" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const exe = if (builtin.os.tag == .windows) ".exe" else "";
    const bin = try std.fs.path.join(a, &.{ f.e.dir, "bin" });
    const beside = try std.fs.path.join(a, &.{ f.e.dir, "beside" });
    try Io.Dir.cwd().createDirPath(t.io, bin);
    try Io.Dir.cwd().createDirPath(t.io, beside);
    f.env.path_var = bin;
    f.env.exe_dir = beside;
    // not there: said, and nothing to fix
    try expectLine(try check(a, f.env), "Photo posts", true, "no gallery-dl: a photo post or a gallery is not saved. Install gallery-dl, or set [media] gallerydl in config.ini");
    // on PATH
    const on_path = try std.fmt.allocPrint(a, "{s}{c}gallery-dl{s}", .{ bin, std.fs.path.sep, exe });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = on_path, .data = "" });
    try expectLine(try check(a, f.env), "Photo posts", true, try std.fmt.allocPrint(a, "gallery-dl at {s}", .{on_path}));
    // beside harness comes first
    const near = try std.fmt.allocPrint(a, "{s}{c}gallery-dl{s}", .{ beside, std.fs.path.sep, exe });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = near, .data = "" });
    try expectLine(try check(a, f.env), "Photo posts", true, try std.fmt.allocPrint(a, "gallery-dl at {s}", .{near}));
    // set in config.ini with nothing there: a mistake to fix
    const cfg_text = try Io.Dir.cwd().readFileAlloc(t.io, f.p.config, a, .limited(1 << 20));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}[media]\ngallerydl = {s}/gone/gallery-dl\n", .{ cfg_text, f.e.dir }) });
    try expectLine(try check(a, f.env), "Photo posts", false, try std.fmt.allocPrint(a, "[media] gallerydl = {s}/gone/gallery-dl in config.ini is not there. Set where gallery-dl is, or take the line out", .{f.e.dir}));
}

test "doctor_says_what_reads_the_text_in_pictures" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const bin = try std.fs.path.join(a, &.{ f.e.dir, "bin" });
    try Io.Dir.cwd().createDirPath(t.io, bin);
    f.env.path_var = bin;
    f.env.exe_dir = "";
    const base = try Io.Dir.cwd().readFileAlloc(t.io, f.p.config, a, .limited(1 << 20));
    const set = struct {
        fn docs(fold: *Fold, al: Allocator, before: []const u8, lines: []const u8) !void {
            try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = fold.p.config, .data = try std.fmt.allocPrint(al, "{s}\n[documents]\n{s}", .{ before, lines }) });
        }
    }.docs;
    // no program: said, with what is not read then (Windows always has its own)
    if (builtin.os.tag != .windows) try expectLine(try check(a, f.env), "Text in pictures", true, "no program for it: a photo or a scan is not read on this computer: a stored secret in one is not seen, and a scanned PDF gives no text. Install tesseract");
    // tesseract on PATH
    const tess = try ocr.testEngine(a, t.io, bin, "tesseract");
    try expectLine(try check(a, f.env), "Text in pictures", true, try std.fmt.allocPrint(a, "tesseract at {s}, on this computer only; a scanned page whose picture is not a JPEG is not read (set [documents] pdftoppm in config.ini)", .{tess.path}));
    // a language tesseract has no data for: said, and counted as a fault
    // of the settings
    try set(&f, a, base, "ocr_lang = pol+deu\n");
    try expectLine(try check(a, f.env), "Text in pictures", false, "tesseract has no data for the language deu (it has eng, osd, pol): until then a photo or a scan is not read on this computer: a stored secret in one is not seen, and a scanned PDF gives no text. Install tesseract's data for it, or change [documents] ocr_lang in config.ini");
    try set(&f, a, base, "ocr_lang = pol\n");
    try expectLine(try check(a, f.env), "Text in pictures", true, try std.fmt.allocPrint(a, "tesseract at {s}, on this computer only", .{tess.path}));
    // turned off, a program set that is not there, and pdftoppm likewise
    try set(&f, a, base, "ocr = off\n");
    try expectLine(try check(a, f.env), "Text in pictures", true, "off ([documents] ocr = off in config.ini): a photo or a scan is not read");
    try set(&f, a, base, "ocr = /nowhere/tesseract\n");
    try expectLine(try check(a, f.env), "Text in pictures", false, "[documents] ocr = /nowhere/tesseract in config.ini is not there.");
    try set(&f, a, base, "pdftoppm = /nowhere/pdftoppm\n");
    try expectLine(try check(a, f.env), "Text in pictures", false, "[documents] pdftoppm = /nowhere/pdftoppm in config.ini is not there.");
    // headsight set by its path: named as what it is
    const hs = try ocr.testEngine(a, t.io, try std.fs.path.join(a, &.{f.e.dir}), "headsight");
    try set(&f, a, base, try std.fmt.allocPrint(a, "ocr = {s}\npdftoppm = {s}\n", .{ hs.path, tess.path }));
    try expectLine(try check(a, f.env), "Text in pictures", true, try std.fmt.allocPrint(a, "headsight (Apple's text recognition) at {s}, on this computer only; pdftoppm at {s}", .{ hs.path, tess.path }));
    // Windows's own, by Windows PowerShell: used when it has a language to read with
    const ps = try ocr.testEngine(a, t.io, try std.fs.path.join(a, &.{f.e.dir}), "powershell");
    try set(&f, a, base, try std.fmt.allocPrint(a, "ocr = {s}\n", .{ps.path}));
    try expectLine(try check(a, f.env), "Text in pictures", true, try std.fmt.allocPrint(a, "Windows's own text recognition (through Windows PowerShell) at {s}, on this computer only", .{ps.path}));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.e.dir, "no-ocr-language" }), .data = "" });
    try expectLine(try check(a, f.env), "Text in pictures", true, "Windows has no language installed for text recognition: until then a photo or a scan is not read on this computer");
}

test "media_sandbox_line_says_where_yt_dlp_runs" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    if (builtin.os.tag != .windows) {
        if (try sandbox.unavailable(t.io, a) == null) {
            try expectLine(try check(a, f.env), "Media sandbox", true, "yt-dlp and gallery-dl run in a sandbox: the media folder");
        } else try expectLine(try check(a, f.env), "Media sandbox", true, "no sandbox can be made here");
    }
    const cfg_text = try Io.Dir.cwd().readFileAlloc(t.io, f.p.config, a, .limited(1 << 20));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}[media]\ncookies_from_browser = firefox\n", .{cfg_text}) });
    // on Windows the sandbox isn't built yet: said before the cookies
    try expectLine(try check(a, f.env), "Media sandbox", true, if (builtin.os.tag == .windows) "their sandbox is not built on Windows yet" else "cookies_from_browser has them read the browser's cookie store");
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}[media]\nsandbox = off\n", .{cfg_text}) });
    try expectLine(try check(a, f.env), "Media sandbox", true, "([media] sandbox = off)");
}

test "report_says_where_sending_it_is_described" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    // no home set up: the page for testers, and the repository's own
    const plain = try reportNote(a, f.env, "/tmp/harness-report-1.txt", 46);
    try t.expect(std.mem.startsWith(u8, plain, "Wrote /tmp/harness-report-1.txt (46 KB): "));
    try t.expect(std.mem.indexOf(u8, plain, "Read it before you send it") != null);
    try t.expect(std.mem.indexOf(u8, plain, "docs/trying-it.md") != null);
    try t.expect(std.mem.indexOf(u8, plain, "CONTRIBUTING.md") != null);
    try t.expect(std.mem.indexOf(u8, plain, "TESTERS.md") == null);
    try t.expect(std.mem.endsWith(u8, plain, "\n"));
    // a home butler's folder (here home.ini, which /setup home writes): its own page
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.env.home, "home.ini" }), .data = "[home]\nurl = http://192.168.1.5:8123\n" });
    const butler = try reportNote(a, f.env, "/tmp/harness-report-1.txt", 46);
    try t.expect(std.mem.indexOf(u8, butler, "TESTERS.md") != null);
    try t.expect(std.mem.indexOf(u8, butler, "CONTRIBUTING.md") != null);
    try t.expect(std.mem.indexOf(u8, butler, "docs/trying-it.md") == null);
    // and one harness init --butler made, before any home is connected
    var b: Fold = undefined;
    try b.init("[butler]\nquiet = 22:00-07:00\n");
    defer b.deinit();
    try t.expect(std.mem.indexOf(u8, try reportNote(b.e.arena.allocator(), b.env, "r.txt", 1), "harness/TESTERS.md (Sending a report)") != null);
}

test "report_holds_no_secret" {
    var f: Fold = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.e.arena.allocator();
    const values = [_][2][]const u8{
        .{ "omnigate", "og-report-key-1234" },          .{ "telegram", "7654321:report-telegram-token-abcdefghijklmnop" },
        .{ "search", "brave-report-key-1" },            .{ "ha", "ha-report-token-123456" },
        .{ "smartcar", "smartcar-report-secret-1" },    .{ "github", "ghp_reportgithubtoken1234" },
        .{ "shop-db", "postgres-report-password-1" },   .{ "login-bot-password", "bot-report-password-1" },
        // stored, and no setting names it
        .{ "spare", "spare-report-value-1" },
    };
    for (values) |v| try f.env.store.put(t.io, v[0], v[1]);
    // the settings name them (as they should) and, by mistake, hold them
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.mcp, .data = "[github]\nurl = https://api.githubcopilot.com/mcp/\ntoken = github\n; pasted here by mistake: ghp_reportgithubtoken1234 and spare-report-value-1\n" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.folders, .data = "[shop]\nvars = DATABASE_URL:shop-db\n" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.logins, .data = "[bot]\nsite = example.com\nusername = bot\n" });
    const cfg = read(f.env, a, f.p.config);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.config, .data = try std.fmt.allocPrint(a, "{s}; my key, pasted: og-report-key-1234 and the bot's 7654321:report-telegram-token-abcdefghijklmnop\n", .{cfg}) });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.env.home, "home.ini" }), .data = "[home]\nurl = http://user:hunter2-report@192.168.1.5:8123\n" });
    // a log whose lines hold them (as an older harness might have written)
    try Io.Dir.cwd().createDirPath(t.io, f.p.log_dir);
    var log: std.ArrayList(u8) = .empty;
    for (0..250) |i| try log.print(a, "{{\"n\":{d},\"text\":\"line {d}\"}}\n", .{ i, i });
    for (values) |v| try log.print(a, "{{\"text\":\"leaked {s}\"}}\n", .{v[1]});
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.p.log, .data = log.items });
    const r = try report(a, f.env, "0.3.0", "Bot: no bot token stored.\n");
    for (values) |v| if (std.mem.indexOf(u8, r, v[1]) != null) {
        std.debug.print("{s}'s value is in the report\n", .{v[0]});
        return error.TestUnexpectedResult;
    };
    try t.expect(std.mem.indexOf(u8, r, "hunter2-report") == null);
    // what it holds: the version, doctor's lines, the settings, the log's last 200
    for ([_][]const u8{ "Version: harness 0.3.0", "== harness doctor ==\nBot: no bot token stored.", "== config.ini ==", "[secret:omnigate]", "== mcp.ini ==\n[github]", "token = github", "== the log's last 200 lines ==", "[secret:ha]", "://[removed]@192.168.1.5:8123" }) |w| if (std.mem.indexOf(u8, r, w) == null) {
        std.debug.print("no {s} in the report:\n{s}\n", .{ w, r });
        return error.TestUnexpectedResult;
    };
    // the last 200 of 250 numbered lines and the leaked ones after them
    const first = 250 + values.len - 200;
    try t.expect(std.mem.indexOf(u8, r, try std.fmt.allocPrint(a, "{{\"n\":{d},", .{first - 1})) == null);
    try t.expect(std.mem.indexOf(u8, r, try std.fmt.allocPrint(a, "{{\"n\":{d},", .{first})) != null);
}
