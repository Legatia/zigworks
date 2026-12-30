//! The app server (gap 8): apps (apps.zig) and harness's page around them,
//! on 127.0.0.1 alone, entered by links that hold a token made at each
//! start: the shell's (`/s/TOKEN/`) and each app's (`/a/TOKEN/`, an HMAC of
//! its name and version under the start's key). Nothing is served without
//! one (or the desk's session): a link this start never gave gets a 404
//! page that holds its own few rules and loads nothing. An app is shown in a
//! sandboxed frame of the shell with an opaque origin; it can't reach the
//! shell, another app, cookies or storage, and its responses carry a CSP
//! that keeps every load on this server. Requests whose Host isn't
//! 127.0.0.1:PORT (DNS rebinding) or whose Origin is another site are
//! refused; app HTML is served only into a frame. The API apps read and
//! act through (`api/`) comes after this; its paths answer 404 for now.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sock = @import("sock.zig");
const httpguard = @import("httpguard.zig");
const apps = @import("apps.zig");
const log_mod = @import("log.zig");
const deskwin = @import("deskwin.zig");
const askshow = @import("askshow.zig");
const config = @import("config.zig");

/// The desk loop's pause between two looks (tests make it long).
pub var desk_pause_ms: u32 = 200;

pub const Options = struct {
    /// DATA/apps.
    apps_dir: []const u8,
    /// DATA/state/apps.
    state_dir: []const u8,
    /// 0: a free one.
    port: u16 = 0,
    log: ?*log_mod.Log = null,
    /// harness's own: the built-in apps' version.
    version: []const u8,
    /// What answers the apps' API and the bar; null: both answer 404.
    host: ?Host = null,
    /// The desk (harness's own window); null: its paths answer 404.
    desk: ?DeskOptions = null,
};

/// Where the desk's files and entry are.
pub const DeskOptions = struct {
    /// DATA: `avatars/` and `desk-assets/` are served from it.
    home: []const u8,
    /// DATA/state: `open-request` and `desk-code`.
    state: []const u8,
    /// The folder harness's binary is in ("": unknown): the fit files are
    /// looked for beside it too, and in an app bundle's Resources.
    exe_dir: []const u8 = "",
};

/// One call of the desk's API (`/desk/api/PATH`), its session checked.
pub const DeskCall = struct {
    method: std.http.Method,
    /// After `/desk/api/`.
    path: []const u8,
    query: []const u8,
    body: []const u8,
    content_type: []const u8 = "",
    /// Set when the server stops: a long-poll ends.
    stop: *const std.atomic.Value(bool),
};

/// One call of an app's API (`/a/TOKEN/api/PATH`).
pub const Call = struct {
    app: []const u8,
    version: []const u8,
    builtin: bool,
    /// What it may read and do: a built-in's own, or from the very app.ini
    /// that was compared with what was approved, for this call. Null: no
    /// such app.
    manifest: ?apps.Manifest,
    method: std.http.Method,
    /// After `api/`.
    path: []const u8,
    query: []const u8,
    body: []const u8,
    /// Set when the server stops: a call that waits ends.
    stop: *const std.atomic.Value(bool),
};

/// One call of harness's own page (`/s/TOKEN/api/PATH`): the bar's.
pub const ShellCall = struct {
    method: std.http.Method,
    path: []const u8,
    query: []const u8,
    body: []const u8,
};

pub const Answer = struct {
    status: std.http.Status = .ok,
    body: []const u8,
    content_type: []const u8 = "application/json",
};

/// Who answers the calls: the core. Its answers are in `a`.
pub const Host = struct {
    ctx: *anyopaque,
    api: *const fn (ctx: *anyopaque, a: std.mem.Allocator, call: Call) Answer,
    shell: *const fn (ctx: *anyopaque, a: std.mem.Allocator, call: ShellCall) Answer,
    /// An app's page went into a frame.
    opened: *const fn (ctx: *anyopaque, m: apps.Manifest, version: []const u8) void,
    /// The desk's API; null: it answers 404.
    desk: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, call: DeskCall) Answer = null,
    /// The owner's theme and avatar size, written into harness's pages;
    /// null: the system's theme, the avatar large.
    look: ?*const fn (ctx: *anyopaque) Look = null,
};

/// How the desk looks from its first byte: `[desk] theme` and `avatar_size`.
pub const Look = struct { theme: Theme = .system, avatar_size: Size = .large };
pub const Size = @import("config.zig").Config.Desk.Size;

/// `[desk] theme`: the system's, bright or dark.
pub const Theme = @import("config.zig").Config.Desk.Theme;

/// The longest body a call may carry.
pub const max_body: usize = 1 << 20;
/// The desk's voice and upload paths take this much.
pub const max_desk_body: usize = 10 << 20;
/// The largest avatar or fit file served.
pub const max_desk_file: u64 = 20 << 20;

/// The desk's page and its files, in the binary (`/desk/static/F`).
pub const desk_files = [_][2][]const u8{
    .{ "index.html", @embedFile("desk/index.html") },
    .{ "desk.css", @embedFile("desk/desk.css") },
    .{ "desk.js", @embedFile("desk/desk.js") },
    .{ "avatar.js", @embedFile("desk/avatar.js") },
    .{ "fit.js", @embedFile("desk/fit.js") },
    .{ "float.html", @embedFile("desk/float.html") },
    .{ "float.css", @embedFile("desk/float.css") },
    .{ "float.js", @embedFile("desk/float.js") },
    .{ "bidi.js", @embedFile("apps/common/bidi.js") },
    .{ "vendor/three.module.min.js", @embedFile("desk/vendor/three.module.min.js") },
    .{ "fonts/chakra-petch-latin-400-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-400-normal.woff2") },
    .{ "fonts/chakra-petch-latin-500-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-500-normal.woff2") },
    .{ "fonts/chakra-petch-latin-600-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-600-normal.woff2") },
    .{ "fonts/chakra-petch-latin-700-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-700-normal.woff2") },
    .{ "fonts/chakra-petch-latin-ext-400-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-ext-400-normal.woff2") },
    .{ "fonts/chakra-petch-latin-ext-500-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-ext-500-normal.woff2") },
    .{ "fonts/chakra-petch-latin-ext-600-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-ext-600-normal.woff2") },
    .{ "fonts/chakra-petch-latin-ext-700-normal.woff2", @embedFile("desk/fonts/chakra-petch-latin-ext-700-normal.woff2") },
    .{ "fonts/jetbrains-mono-latin-400-normal.woff2", @embedFile("desk/fonts/jetbrains-mono-latin-400-normal.woff2") },
    .{ "fonts/jetbrains-mono-latin-500-normal.woff2", @embedFile("desk/fonts/jetbrains-mono-latin-500-normal.woff2") },
    .{ "fonts/jetbrains-mono-latin-ext-400-normal.woff2", @embedFile("desk/fonts/jetbrains-mono-latin-ext-400-normal.woff2") },
    .{ "fonts/jetbrains-mono-latin-ext-500-normal.woff2", @embedFile("desk/fonts/jetbrains-mono-latin-ext-500-normal.woff2") },
    .{ "fonts/OFL-chakra-petch.txt", @embedFile("desk/fonts/OFL-chakra-petch.txt") },
    .{ "fonts/OFL-jetbrains-mono.txt", @embedFile("desk/fonts/OFL-jetbrains-mono.txt") },
};

fn deskFile(rel: []const u8) ?[]const u8 {
    for (desk_files) |f| if (std.mem.eql(u8, f[0], rel)) return f[1];
    return null;
}

/// The apps in the binary, read-only; fork one to change it.
pub const builtins = [_]Builtin{
    .{ .name = "inbox", .title = "Inbox", .files = &.{
        .{ "index.html", @embedFile("apps/inbox/index.html") },
        .{ "app.js", @embedFile("apps/inbox/app.js") },
        .{ "bidi.js", @embedFile("apps/common/bidi.js") },
        .{ "style.css", @embedFile("apps/common/style.css") },
    } },
    .{ .name = "log", .title = "Log", .files = &.{
        .{ "index.html", @embedFile("apps/log/index.html") },
        .{ "app.js", @embedFile("apps/log/app.js") },
        .{ "bidi.js", @embedFile("apps/common/bidi.js") },
        .{ "style.css", @embedFile("apps/common/style.css") },
    } },
    .{ .name = "files", .title = "Files", .files = &.{
        .{ "index.html", @embedFile("apps/files/index.html") },
        .{ "app.js", @embedFile("apps/files/app.js") },
        .{ "bidi.js", @embedFile("apps/common/bidi.js") },
        .{ "style.css", @embedFile("apps/common/style.css") },
    } },
};

pub const Builtin = struct {
    name: []const u8,
    title: []const u8,
    files: []const [2][]const u8,

    fn file(b: Builtin, rel: []const u8) ?[]const u8 {
        for (b.files) |f| if (std.mem.eql(u8, f[0], rel)) return f[1];
        return null;
    }
};

const shell_css = @embedFile("apps/common/shell.css");
const shell_js = @embedFile("apps/common/shell.js");
const bidi_js = @embedFile("apps/common/bidi.js");

/// Which version of harness's own pages this binary holds: 16 hex digits
/// over the names and the bytes of all their files (two builds of one
/// release differ). A page has it from when it was served, every answer to
/// its script carries the one of now (`built_header`): an open page whose
/// files were replaced sees that the two differ. Not a secret; it goes only
/// where the pages go.
fn builtOf(sets: []const []const [2][]const u8) [16]u8 {
    var h: std.hash.Wyhash = .init(0);
    for (sets) |files| for (files) |f| for (f) |part| {
        // (the length first: bytes that move from one file to the next are another version)
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, part.len)));
        h.update(part);
    };
    return std.fmt.hex(std.mem.nativeToBig(u64, h.final()));
}

fn builtNow() [16]u8 {
    var sets: [builtins.len + 2][]const [2][]const u8 = undefined;
    sets[0] = &desk_files;
    sets[1] = &.{ .{ "shell.css", shell_css }, .{ "shell.js", shell_js }, .{ "bidi.js", bidi_js } };
    for (builtins, sets[2..]) |b, *set| set.* = b.files;
    return builtOf(&sets);
}

const built_header = "x-harness-built";

/// One of the desk's fonts by the path the stylesheets ask for it under
/// (`fonts/NAME.woff2`, relative to `/s/TOKEN/shell.css` and to an app's
/// `/a/TOKEN/style.css`, the owner's apps' too); null: not one. Looked up
/// by its whole name in what the binary holds, so no path leads anywhere
/// else.
fn fontFile(rel: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rel, "fonts/") or !std.mem.endsWith(u8, rel, ".woff2")) return null;
    return deskFile(rel);
}

/// The page that says one sentence (notePage): whole in itself. Its few
/// rules are harness's colours and sizes in the owner's theme (the
/// system's scheme where harness doesn't know who asks), in the system's
/// font; it asks this server for nothing.
/// (Its mark has the width the one in an app's header has in the desk's own
/// font, so the title after it stands in the same place.)
const note_style =
    \\:root { color-scheme: dark; --bg: #07070D; --panel: #0B0B15; --fg: #E8E9F3; --muted: #9A9CB8; --soft: #B9BBD3; --line: #24263A; --line-hi: #3A3D5C; --accent: #22E5FF; --link-hi: #9AF3FF; }
++ "\n:root[data-theme=\"bright\"] { " ++ note_bright ++ " }\n" ++
    "@media (prefers-color-scheme: light) { :root[data-theme=\"system\"] { " ++ note_bright ++ " } }\n" ++
    \\* { box-sizing: border-box; }
    \\html, body { margin: 0; }
    \\body { background: var(--bg); color: var(--fg); font: 14px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; -webkit-font-smoothing: antialiased; }
    \\header { display: flex; align-items: center; gap: 0 12px; min-height: 53px; padding: 4px 12px 4px 16px; border-bottom: 1px solid var(--line); background: var(--panel); }
    \\.mark { flex: none; width: 172px; margin: 0 4px 0 0; padding-right: 16px; border-right: 1px solid var(--line-hi); font-weight: 700; font-size: 15px; line-height: 1.3; letter-spacing: 0.13em; white-space: nowrap; }
    \\.mark span { font-weight: 500; color: var(--muted); }
    \\a { flex: none; align-self: flex-start; display: inline-flex; align-items: center; justify-content: center; min-width: 44px; min-height: 44px; margin: 0 -8px; padding: 0 8px; color: var(--accent); font-weight: 500; font-size: 13px; letter-spacing: 0.02em; text-underline-offset: 3px; }
    \\a:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px; }
    \\h1 { align-self: flex-start; min-width: 0; margin: 12.25px 0 4px; font-weight: 600; font-size: 15px; line-height: 1.3; letter-spacing: 0.06em; overflow-wrap: anywhere; }
    \\a + h1 { --hang: calc(0.36em + 12px); position: relative; padding-left: var(--hang); }
    \\a + h1::before { content: "/"; position: absolute; top: 0; left: 0; color: var(--muted); font-weight: 500; }
    \\main { padding: 16px; }
    \\main p { margin: 0; max-width: 1100px; color: var(--soft); overflow-wrap: anywhere; }
    \\@media (max-width: 720px) { .mark { display: none; } }
    \\@media (hover: hover) and (pointer: fine) { a:hover { color: var(--link-hi); } }
;

/// Its colours in the bright theme, for the owner's choice and the system's.
const note_bright = "color-scheme: light; --bg: #EEF0F6; --panel: #F7F8FC; --fg: #10122B; --muted: #5A5E7C; --soft: #3A3D58; --line: #CDD1DF; --line-hi: #A4A9C0; --accent: #006C8A; --link-hi: #004E66;";

/// What a draft's API answers: it is shown, and reads and does nothing.
const draft_api = "{\"error\":\"a draft being reviewed reads nothing and asks harness for nothing\"}";

/// What every refusal of a link says: an old start's token and an unknown
/// one alike.
const old_link = "This link is from an earlier start of harness. Ask for the app again.";

/// What the desk's address says where no session asks (the page itself says
/// the same once its session has ended).
const signed_out = "Open the desk from the Gweyn Harness app.";

/// What an app whose files aren't as approved answers, its API in JSON.
/// `name` is an app harness knows, so a-z, 0-9 and - only.
pub fn changedSays(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "This app's files changed outside harness; /app approve {s} serves it again.", .{name});
}

const Refusal = enum { host, origin, token, frame, desk };

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    apps_dir: []u8,
    state_dir: []u8,
    version: []u8,
    log: ?*log_mod.Log,
    host: ?Host,
    listener: sock.Listener,
    port: u16,
    /// This start's: the apps' tokens are HMACs under it.
    key: [32]u8,
    shell_token: [22]u8,
    /// The version of the pages' files (builtOf).
    built: [16]u8,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    mutex: Io.Mutex = .init,
    open: std.ArrayList(sock.Handle) = .empty,
    /// When a refusal of each kind was last logged (one a minute).
    last_refusal_ms: [5]i64 = @splat(-std.math.maxInt(i32)),
    /// When each app was last logged as changed outside harness (one a
    /// minute); `mutex` guards it.
    last_changed_ms: std.StringHashMapUnmanaged(i64) = .empty,
    /// The desk: DATA and DATA/state ("": off), its code and sessions, and
    /// the thread that answers `state/open-request`.
    desk_home: []u8 = &.{},
    desk_state: []u8 = &.{},
    /// Where `/desk/assets/` comes from, in order (assetDirs).
    asset_dirs: []const []const u8 = &.{},
    codes: deskwin.Codes = .{},
    sessions: deskwin.Sessions = .{},
    desk_thread: ?std.Thread = null,

    const max_connections = 32;
    const idle_ms = 30 * 1000;

    pub fn start(gpa: std.mem.Allocator, io: Io, o: Options) !*Server {
        const listener = try sock.Listener.openExclusive(o.port);
        errdefer listener.close();
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .apps_dir = try gpa.dupe(u8, o.apps_dir),
            .state_dir = try gpa.dupe(u8, o.state_dir),
            .version = try gpa.dupe(u8, o.version),
            .log = o.log,
            .host = o.host,
            .listener = listener,
            .port = listener.port,
            .key = undefined,
            .shell_token = undefined,
            .built = builtNow(),
        };
        try io.randomSecure(&s.key);
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        s.shell_token = startToken(&raw);
        if (o.desk) |d| {
            s.desk_home = try gpa.dupe(u8, d.home);
            errdefer gpa.free(s.desk_home);
            s.desk_state = try gpa.dupe(u8, d.state);
            errdefer gpa.free(s.desk_state);
            s.asset_dirs = try assetDirs(gpa, d.home, d.exe_dir);
            errdefer {
                for (s.asset_dirs) |x| gpa.free(x);
                gpa.free(s.asset_dirs);
            }
            // a request from before this start (the desk app quit or gave
            // up with it there) is nobody's now: it gets no code. Nothing
            // answers on the port yet, so the app has asked this start for
            // nothing.
            if (std.fs.path.join(gpa, &.{ d.state, "open-request" })) |left| {
                defer gpa.free(left);
                Io.Dir.cwd().deleteFile(io, left) catch {};
            } else |_| {}
            s.desk_thread = try std.Thread.spawn(.{}, deskLoop, .{s});
        }
        if (s.log) |l| l.write(.app, false, .{ .event = "server started", .port = s.port }) catch {};
        s.thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        return s;
    }

    /// Every 200 ms: a request for a code (`state/open-request`, written by
    /// the desk app) is taken and a code written to `state/desk-code`; a
    /// code past its 60 s goes.
    fn deskLoop(s: *Server) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const request = std.fs.path.join(a, &.{ s.desk_state, "open-request" }) catch return;
        const code = std.fs.path.join(a, &.{ s.desk_state, "desk-code" }) catch return;
        // a code an earlier start left (it ended without its cleanup) is no
        // code of this start's
        Io.Dir.cwd().deleteFile(s.io, code) catch {};
        while (!s.stopping.load(.acquire)) {
            const now = Io.Clock.awake.now(s.io).toMilliseconds();
            if (Io.Dir.cwd().statFile(s.io, request, .{})) |_| {
                Io.Dir.cwd().deleteFile(s.io, request) catch {};
                if (s.codes.issue(s.io, code, @intCast(now))) |_| {
                    if (s.log) |l| l.write(.app, false, .{ .event = "desk code written" }) catch {};
                } else |e| if (s.log) |l| l.write(.app, false, .{ .event = "desk code not written", .why = @errorName(e) }) catch {};
            } else |_| {}
            s.codes.expire(s.io, code, @intCast(now));
            // in steps, so a stop doesn't wait out the whole 200 ms
            var slept: u32 = 0;
            while (slept < desk_pause_ms and !s.stopping.load(.acquire)) : (slept += 10) s.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        // a code nobody took goes with this start
        s.codes.expire(s.io, code, std.math.maxInt(i64));
    }

    /// Ends within 2 s, connections kept open by browsers too.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        if (sock.connect(s.io, "127.0.0.1", s.port, 1000)) |c| sock.closeHandle(c) else |_| {}
        if (s.thread) |th| th.join();
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            for (s.open.items) |c| sock.shutdown(c);
        }
        if (s.desk_thread) |th| th.join();
        var waited: u32 = 0;
        while (s.active.load(.acquire) > 0 and waited < 2000) : (waited += 5) s.io.sleep(.fromMilliseconds(5), .awake) catch {};
        s.listener.close();
        // a thread still in a request owns its memory: let it go first
        if (s.active.load(.acquire) > 0) return;
        s.open.deinit(s.gpa);
        var said = s.last_changed_ms.keyIterator();
        while (said.next()) |name| s.gpa.free(name.*);
        s.last_changed_ms.deinit(s.gpa);
        s.gpa.free(s.apps_dir);
        s.gpa.free(s.state_dir);
        s.gpa.free(s.version);
        s.gpa.free(s.desk_home);
        s.gpa.free(s.desk_state);
        for (s.asset_dirs) |d| s.gpa.free(d);
        s.gpa.free(s.asset_dirs);
        s.gpa.destroy(s);
    }

    /// The link to harness's page of apps, for this start.
    pub fn shellUrl(s: *const Server, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/s/{s}/", .{ s.port, &s.shell_token });
    }

    /// The link to app `name` in harness's page, at `view` ("" for none).
    pub fn appUrl(s: *const Server, a: std.mem.Allocator, name: []const u8, view: []const u8) ![]const u8 {
        if (view.len == 0) return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/s/{s}/{s}", .{ s.port, &s.shell_token, name });
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/s/{s}/{s}?view={s}", .{ s.port, &s.shell_token, name, view });
    }

    /// The link to the review page of the save `id`.
    pub fn reviewUrl(s: *const Server, a: std.mem.Allocator, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/s/{s}/review/{s}", .{ s.port, &s.shell_token, id });
    }

    /// An app's token: HMAC-SHA256(key, NAME, version) cut to 16 bytes.
    pub fn appToken(s: *const Server, name: []const u8, version: []const u8) [22]u8 {
        var mac: [32]u8 = undefined;
        var h = std.crypto.auth.hmac.sha2.HmacSha256.init(&s.key);
        h.update(name);
        h.update("\x00");
        h.update(version);
        h.final(&mac);
        var out: [22]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&out, mac[0..16]);
        return out;
    }

    fn acceptLoop(s: *Server) void {
        while (true) {
            const conn = s.listener.accept() catch {
                if (s.stopping.load(.acquire)) return;
                continue;
            };
            if (s.stopping.load(.acquire)) {
                sock.closeHandle(conn);
                return;
            }
            if (s.active.load(.acquire) >= max_connections) {
                sock.closeHandle(conn);
                continue;
            }
            {
                s.mutex.lockUncancelable(s.io);
                defer s.mutex.unlock(s.io);
                s.open.append(s.gpa, conn) catch {};
            }
            _ = s.active.fetchAdd(1, .acq_rel);
            const th = std.Thread.spawn(.{}, serve, .{ s, conn }) catch {
                s.done(conn);
                continue;
            };
            th.detach();
        }
    }

    fn done(s: *Server, conn: sock.Handle) void {
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            for (s.open.items, 0..) |c, i| if (c == conn) {
                _ = s.open.swapRemove(i);
                break;
            };
        }
        sock.closeHandle(conn);
        _ = s.active.fetchSub(1, .acq_rel);
    }

    fn serve(s: *Server, conn: sock.Handle) void {
        defer s.done(conn);
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(s.io, conn, &rbuf, &wbuf, idle_ms);
        // a stop ends a connection's wait for its next request at once
        sk.stop = &s.stopping;
        var http_server = httpguard.Server.init(&sk.reader, &sk.writer);
        while (!s.stopping.load(.acquire)) {
            var req = http_server.receiveHead() catch return;
            var arena_state = std.heap.ArenaAllocator.init(s.gpa);
            defer arena_state.deinit();
            const keep = s.handle(arena_state.allocator(), &req) catch return;
            if (!keep) return;
        }
    }

    fn handle(s: *Server, a: std.mem.Allocator, req: *std.http.Server.Request) !bool {
        // copied: reading a body uses the buffer the head is in
        const target = try a.dupe(u8, req.head.target);
        const method = req.head.method;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";
        var host: ?[]const u8 = null;
        var origin: ?[]const u8 = null;
        var dest: ?[]const u8 = null;
        var cookie: []const u8 = "";
        var if_none: []const u8 = "";
        var ctype: []const u8 = "";
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) host = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) origin = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-dest")) dest = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "cookie")) cookie = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "if-none-match")) if_none = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) ctype = try a.dupe(u8, h.value);
        }
        const own = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{s.port});
        const own_origin = try std.fmt.allocPrint(a, "http://{s}", .{own});
        // another name for this machine (DNS rebinding) is not this server
        if (host == null or !std.mem.eql(u8, host.?, own)) return s.refuse(req, .host, .forbidden, "Open harness's apps from the link it printed.");
        const in_app = std.mem.startsWith(u8, path, "/a/");
        if (origin) |o| if (!std.mem.eql(u8, o, own_origin) and !(in_app and std.mem.eql(u8, o, "null")))
            return s.refuse(req, .origin, .forbidden, "Requests from other sites are refused.");
        // files are read; only a token's `api/` paths take calls
        const reads = method == .GET or method == .HEAD;
        const calls = method == .POST or method == .PUT or method == .DELETE or method == .OPTIONS;
        const desk_api = std.mem.startsWith(u8, path, "/desk/api/");
        if (!reads and !(calls and (isApi(path) or desk_api))) return s.plain(req, .method_not_allowed, "Only GET.", own_origin, null);
        // the desk's voice and upload take more
        const limit: usize = if (std.mem.eql(u8, path, "/desk/api/voice") or std.mem.eql(u8, path, "/desk/api/upload")) max_desk_body else max_body;
        var body: []const u8 = "";
        // a desk call from no session is refused before its body is taken:
        // nothing of it is kept, and a client that asked first ("Expect:
        // 100-continue") is told no instead of being told to go on
        if (desk_api and (method == .POST or method == .PUT)) {
            const signed_in = if (deskwin.cookieOf(cookie, deskwin.cookie_name)) |tok| s.sessions.valid(s.io, tok) else false;
            if (!signed_in) {
                httpguard.drain(req, max_desk_body + (1 << 20));
                return s.respond(req, .unauthorized, "{\"error\":\"signed out\"}", "application/json", own_origin, .plain, null);
            }
        }
        if (method == .POST or method == .PUT) {
            const too_big = if (limit == max_body) "A call carries at most 1 MiB." else "A call carries at most 10 MB.";
            if (req.head.content_length) |n| if (n > limit) {
                httpguard.drain(req, @max(4 << 20, limit + (1 << 20)));
                return s.plain(req, .payload_too_large, too_big, own_origin, null);
            };
            var body_buf: [8192]u8 = undefined;
            body = httpguard.readAll(req, a, &body_buf, limit) catch |e| switch (e) {
                error.StreamTooLong => return s.plain(req, .payload_too_large, too_big, own_origin, null),
                else => return false,
            };
        }
        const rq: Rq = .{ .req = req, .method = method, .query = query, .body = body, .origin = origin, .dest = dest, .own_origin = own_origin, .cookie = cookie, .if_none = if_none, .content_type = ctype };
        // (the word tells the desk app this is harness, not another program on the port)
        if (std.mem.eql(u8, path, "/alive")) return s.respondEx(req, .ok, "harness", "text/plain; charset=utf-8", own_origin, .plain, null, .{});
        if (s.desk_home.len > 0) {
            if (std.mem.eql(u8, path, "/enter")) return s.enter(a, rq);
            if (std.mem.eql(u8, path, "/desk") or std.mem.startsWith(u8, path, "/desk/")) return s.desk(a, rq, path);
            // the address alone is the desk's
            if (std.mem.eql(u8, path, "/")) {
                if (!s.deskSession(cookie)) return s.signedOut(a, rq, true);
                return s.respondEx(req, .see_other, "", "text/plain; charset=utf-8", own_origin, .plain, null, .{ .headers = &.{.{ .name = "location", .value = "/desk" }} });
            }
        }
        if (std.mem.startsWith(u8, path, "/s/")) return s.shell(a, rq, path["/s/".len..]);
        if (in_app) return s.app(a, rq, path["/a/".len..]);
        return s.oldLink(a, rq, false);
    }

    /// One request, its head read.
    const Rq = struct {
        req: *std.http.Server.Request,
        method: std.http.Method,
        query: []const u8,
        body: []const u8,
        origin: ?[]const u8,
        dest: ?[]const u8,
        own_origin: []const u8,
        cookie: []const u8 = "",
        if_none: []const u8 = "",
        content_type: []const u8 = "",
    };

    // ---- the desk ----

    /// `/enter?code=C`: the code the desk app read from `state/desk-code`,
    /// once, within its 60 s: a session, kept in memory only, as a cookie.
    fn enter(s: *Server, a: std.mem.Allocator, rq: Rq) !bool {
        const req = rq.req;
        const gone = "This code was used or has expired. Open the desk again.";
        const code = queryValue(rq.query, "code") orelse return s.refuse(req, .desk, .forbidden, gone);
        const path = try std.fs.path.join(a, &.{ s.desk_state, "desk-code" });
        if (!s.codes.take(s.io, path, code, @intCast(Io.Clock.awake.now(s.io).toMilliseconds()))) return s.refuse(req, .desk, .forbidden, gone);
        const tok = try s.sessions.create(s.io);
        var buf: [128]u8 = undefined;
        if (s.log) |l| l.write(.app, false, .{ .event = "desk entered" }) catch {};
        return s.respondEx(req, .see_other, "", "text/plain; charset=utf-8", rq.own_origin, .plain, null, .{ .headers = &.{
            .{ .name = "location", .value = "/desk" },
            .{ .name = "set-cookie", .value = deskwin.setCookie(&buf, &tok) },
        } });
    }

    /// `/desk…`: the page, its files, the avatars and fit files, an app in
    /// its frame, and the API; each only to a session.
    fn desk(s: *Server, a: std.mem.Allocator, rq: Rq, path: []const u8) !bool {
        const req = rq.req;
        const o = rq.own_origin;
        const signed_in = if (deskwin.cookieOf(rq.cookie, deskwin.cookie_name)) |tok| s.sessions.valid(s.io, tok) else false;
        if (std.mem.startsWith(u8, path, "/desk/api/")) {
            if (!signed_in) return s.respond(req, .unauthorized, "{\"error\":\"signed out\"}", "application/json", o, .plain, null);
            if (rq.method == .OPTIONS) return s.plain(req, .method_not_allowed, "Only GET and POST.", o, null);
            const h = s.host orelse return s.respond(req, .not_found, "{\"error\":\"not here\"}", "application/json", o, .plain, null);
            const f = h.desk orelse return s.respond(req, .not_found, "{\"error\":\"not here\"}", "application/json", o, .plain, null);
            const got = f(h.ctx, a, .{ .method = rq.method, .path = path["/desk/api/".len..], .query = rq.query, .body = rq.body, .content_type = rq.content_type, .stop = &s.stopping });
            return s.answered(req, got, o);
        }
        if (!signed_in) return s.signedOut(a, rq, std.mem.eql(u8, path, "/desk") or std.mem.eql(u8, path, "/desk/") or
            std.mem.eql(u8, path, "/desk/float") or std.mem.startsWith(u8, path, "/desk/apps/"));
        if (std.mem.eql(u8, path, "/desk") or std.mem.eql(u8, path, "/desk/")) {
            // the theme from the page's first byte: no flash of the other one
            const page = deskFile("index.html").?;
            const mark = "data-theme=\"system\" data-avatar=\"large\"";
            const at = std.mem.indexOf(u8, page, mark) orelse return s.respond(req, .ok, page, "text/html; charset=utf-8", o, .desk, null);
            const lk = s.look();
            const themed = try std.fmt.allocPrint(a, "{s}data-theme=\"{s}\" data-avatar=\"{s}\"{s}", .{ page[0..at], @tagName(lk.theme), @tagName(lk.avatar_size), page[at + mark.len ..] });
            return s.respond(req, .ok, try s.withBuilt(a, themed), "text/html; charset=utf-8", o, .desk, null);
        }
        // the floating window's page (the Windows desk app), in the theme too
        if (std.mem.eql(u8, path, "/desk/float")) {
            const page = deskFile("float.html").?;
            const mark = "data-theme=\"system\"";
            const at = std.mem.indexOf(u8, page, mark) orelse return s.respond(req, .ok, page, "text/html; charset=utf-8", o, .desk, null);
            const themed = try std.fmt.allocPrint(a, "{s}data-theme=\"{s}\"{s}", .{ page[0..at], @tagName(s.look().theme), page[at + mark.len ..] });
            return s.respond(req, .ok, try s.withBuilt(a, themed), "text/html; charset=utf-8", o, .desk, null);
        }
        if (std.mem.startsWith(u8, path, "/desk/static/")) {
            const rel = path["/desk/static/".len..];
            const body = deskFile(rel) orelse return s.plain(req, .not_found, "No such file.", o, null);
            return s.respond(req, .ok, body, contentType(rel), o, .desk, null);
        }
        if (std.mem.startsWith(u8, path, "/desk/apps/")) return s.deskApp(a, rq, path["/desk/apps/".len..]);
        // the owner's avatars, from the data folder; the fit's files from
        // the first place that has them (assetDirs)
        var dirs: []const []const u8 = &.{};
        var rel: []const u8 = "";
        if (std.mem.startsWith(u8, path, "/desk/avatars/")) {
            const rest = path["/desk/avatars/".len..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return s.plain(req, .not_found, "No such file.", o, null);
            const name = rest[0..slash];
            rel = rest[slash + 1 ..];
            if (!config.avatarName(name) or std.mem.indexOfScalar(u8, rel, '/') != null) return s.plain(req, .not_found, "No such file.", o, null);
            dirs = try a.dupe([]const u8, &.{try std.fs.path.join(a, &.{ s.desk_home, "avatars", name })});
        } else if (std.mem.startsWith(u8, path, "/desk/assets/")) {
            rel = path["/desk/assets/".len..];
            dirs = s.asset_dirs;
        } else return s.plain(req, .not_found, "No such file.", o, null);
        if (!deskName(rel)) return s.plain(req, .not_found, "No such file.", o, null);
        const body = for (dirs) |dir| {
            const got = readDeskFile(s.io, a, dir, rel) catch |e| switch (e) {
                error.TooBig => return s.plain(req, .payload_too_large, "Files here are at most 20 MB.", o, null),
                else => return e,
            };
            if (got) |b| break b;
        } else return s.plain(req, .not_found, "No such file.", o, null);
        const tag = deskwin.etag(body);
        const cache = "private, max-age=86400";
        if (std.mem.eql(u8, std.mem.trim(u8, rq.if_none, " "), &tag)) return s.respondEx(req, .not_modified, "", contentType(rel), o, .plain, null, .{ .cache = cache, .headers = &.{.{ .name = "etag", .value = &tag }} });
        return s.respondEx(req, .ok, body, contentType(rel), o, .plain, null, .{ .cache = cache, .headers = &.{.{ .name = "etag", .value = &tag }} });
    }

    /// `/desk/apps/NAME`: the app in its frame, as `/s/TOKEN/NAME` shows it;
    /// `/desk/apps/review/ID`: the review page of a save.
    fn deskApp(s: *Server, a: std.mem.Allocator, rq: Rq, name: []const u8) !bool {
        const req = rq.req;
        if (std.mem.startsWith(u8, name, "review/")) return s.reviewPage(a, rq, name["review/".len..], "<a href=\"/desk\">Desk</a>");
        const found = (try s.findApp(a, name)) orelse return s.notePage(a, rq, .not_found, s.look().theme, "No such app", "<a href=\"/desk\">Desk</a>", "No app by that name. The desk lists them under Apps.");
        if (found.changed) return s.changedPage(a, rq, found.name, "<a href=\"/desk\">Desk</a>");
        const token = s.appToken(found.name, found.version);
        var out: std.ArrayList(u8) = .empty;
        try s.pageHead(&out, a, found.title, try std.fmt.allocPrint(a, "<a href=\"/desk\">Desk</a><h1>{s}</h1>", .{found.heading}));
        try out.print(a, "<iframe sandbox=\"allow-scripts allow-forms\" referrerpolicy=\"no-referrer\" allow=\"\"{s} src=\"/a/{s}/?in=page&amp;view={s}\" title=\"{s}\"></iframe>", .{ try frameOf(a, found), &token, viewOf(rq.query), try escape(a, found.title) });
        try s.pageTail(&out, a);
        return s.shellPage(req, out.items, rq.own_origin);
    }

    /// `/s/TOKEN/api/...` or `/a/TOKEN/api/...`.
    fn isApi(path: []const u8) bool {
        if (!std.mem.startsWith(u8, path, "/s/") and !std.mem.startsWith(u8, path, "/a/")) return false;
        const rest = path[3..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
        return std.mem.startsWith(u8, rest[slash + 1 ..], "api/");
    }

    /// `/s/TOKEN/...`: harness's page of apps, one app in its frame, the
    /// review page of a save, and the bar's calls.
    fn shell(s: *Server, a: std.mem.Allocator, rq: Rq, rest: []const u8) !bool {
        const req = rq.req;
        const own_origin = rq.own_origin;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
            s.refused(.token);
            return s.oldLink(a, rq, false);
        };
        const sub = rest[slash + 1 ..];
        // nothing here answers without this start's token: not the
        // stylesheet, not a font
        if (!tokenEql(rest[0..slash], &s.shell_token)) {
            s.refused(.token);
            return s.oldLink(a, rq, std.mem.startsWith(u8, sub, "api/"));
        }
        if (std.mem.startsWith(u8, sub, "api/")) {
            const h = s.host orelse return s.respond(req, .not_found, "{\"error\":\"not here\"}", "application/json", own_origin, .plain, null);
            if (rq.method == .OPTIONS) return s.plain(req, .method_not_allowed, "Only GET and POST.", own_origin, null);
            if (std.mem.startsWith(u8, sub, "api/app/")) return s.versionNow(a, rq, sub["api/app/".len..]);
            const got = h.shell(h.ctx, a, .{ .method = rq.method, .path = sub["api/".len..], .query = rq.query, .body = rq.body });
            return s.answered(req, got, own_origin);
        }
        const apps_link = try std.fmt.allocPrint(a, "<a href=\"/s/{s}/\">Apps</a>", .{&s.shell_token});
        // (opened in the desk's own window, the page of apps has the way back to it)
        if (sub.len == 0) return s.shellPage(req, try s.homeHtml(a, s.deskSession(rq.cookie)), own_origin);
        if (std.mem.eql(u8, sub, "shell.css")) return s.respond(req, .ok, shell_css, "text/css; charset=utf-8", own_origin, .shell, null);
        if (std.mem.eql(u8, sub, "shell.js")) return s.respond(req, .ok, shell_js, "text/javascript; charset=utf-8", own_origin, .shell, null);
        if (std.mem.eql(u8, sub, "bidi.js")) return s.respond(req, .ok, bidi_js, "text/javascript; charset=utf-8", own_origin, .shell, null);
        // the desk's fonts, beside the stylesheet that asks for them
        if (fontFile(sub)) |font| return s.respond(req, .ok, font, contentType(sub), own_origin, .shell, null);
        if (std.mem.startsWith(u8, sub, "review/")) return s.reviewPage(a, rq, sub["review/".len..], apps_link);
        const found = try s.findApp(a, sub);
        const app_ = found orelse return s.notePage(a, rq, .not_found, s.look().theme, "No such app", apps_link, "No app by that name; the page of apps lists them.");
        if (app_.changed) return s.changedPage(a, rq, app_.name, apps_link);
        const view = viewOf(rq.query);
        const token = s.appToken(app_.name, app_.version);
        var out: std.ArrayList(u8) = .empty;
        try s.pageHead(&out, a, app_.title, try std.fmt.allocPrint(a, "<a href=\"/s/{s}/\">Apps</a><h1>{s}</h1>", .{ &s.shell_token, app_.heading }));
        try out.print(a, "<iframe sandbox=\"allow-scripts allow-forms\" referrerpolicy=\"no-referrer\" allow=\"\"{s} src=\"/a/{s}/?in=page&amp;view={s}\" title=\"{s}\"></iframe>", .{ try frameOf(a, app_), &token, view, try escape(a, app_.title) });
        try s.pageTail(&out, a);
        return s.shellPage(req, out.items, own_origin);
    }

    /// `api/app/NAME`: the version of app `name` that is approved now, by
    /// its record alone. The bar asks it about the app it shows, which stays
    /// the version it was opened as (shell.js: newVersion).
    fn versionNow(s: *Server, a: std.mem.Allocator, rq: Rq, name: []const u8) !bool {
        if (rq.method != .GET) return s.plain(rq.req, .method_not_allowed, "Only GET.", rq.own_origin, null);
        const ap = (if (apps.validName(name)) try apps.readApproved(s.io, a, s.state_dir, name) else null) orelse
            return s.respond(rq.req, .not_found, "{\"error\":\"no such app\"}", "application/json", rq.own_origin, .plain, null);
        return s.respond(rq.req, .ok, try std.fmt.allocPrint(a, "{{\"version\":{d}}}", .{ap.version}), "application/json", rq.own_origin, .plain, null);
    }

    /// What an app's frame says of itself to the page around it: whose it is
    /// and which version. Nothing for a built-in: its version is this start's.
    fn frameOf(a: std.mem.Allocator, app_: Found) ![]const u8 {
        if (app_.builtin != null) return "";
        return std.fmt.allocPrint(a, " data-app=\"{s}\" data-version=\"{s}\"", .{ app_.name, app_.version });
    }

    /// The start of one of harness's own pages: its header and, laid over
    /// what follows (pageTail closes that part), the list where every open
    /// inbox item is answered. The list is opened from the header
    /// (shell.js) and pushes nothing: the app keeps its place.
    fn pageHead(s: *Server, out: *std.ArrayList(u8), a: std.mem.Allocator, title: []const u8, header: []const u8) !void {
        try out.print(a,
            \\<!doctype html><html lang="en" data-theme="{s}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>{s} · Gweyn Harness</title>
            \\<link rel="stylesheet" href="/s/{s}/shell.css"></head><body data-api="/s/{s}/api/">
            \\<header><div class="mark">GWEYN <span>HARNESS</span></div>{s}</header>
            \\<div class="under"><div class="over"><section id="bar" aria-label="Needs you" hidden></section></div>
            \\
        , .{ @tagName(s.look().theme), try escape(a, title), &s.shell_token, &s.shell_token, header });
    }

    /// A page that says one sentence of harness's (a link from an earlier
    /// start, an app or a save that is not there, an app that isn't as
    /// approved), with the way back.
    /// It is whole in itself: its rules are in it, it loads nothing and
    /// runs nothing, and its own policy says so. `title` and `text` are
    /// harness's own words (or the name of an app it knows) and `back` its
    /// own link: nothing of the request is written into the page. `theme`:
    /// the owner's where harness knows who asks.
    fn notePage(s: *Server, a: std.mem.Allocator, rq: Rq, status: std.http.Status, theme: Theme, title: []const u8, back: []const u8, text: []const u8) !bool {
        const page = try std.mem.concat(a, u8, &.{
            "<!doctype html><html lang=\"en\" data-theme=\"",
            @tagName(theme),
            "\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>",
            title,
            " · Gweyn Harness</title>\n<style>\n",
            note_style,
            "\n</style></head><body>\n<header><div class=\"mark\">GWEYN <span>HARNESS</span></div>",
            back,
            "<h1>",
            title,
            "</h1></header>\n<main><p>",
            text,
            "</p></main></body></html>",
        });
        return s.respond(rq.req, status, page, "text/html; charset=utf-8", rq.own_origin, .note, null);
    }

    /// The page of an app whose files aren't as approved. It is said here
    /// because the app's frame can't say it: no refusal may be framed.
    fn changedPage(s: *Server, a: std.mem.Allocator, rq: Rq, name: []const u8, back: []const u8) !bool {
        s.changedOutside(name);
        return s.notePage(a, rq, .forbidden, s.look().theme, name, back, try changedSays(a, name));
    }

    /// A link this start never gave: one from an earlier start, or none
    /// of harness's; 404. To a page's script (`api`) in one line; to a
    /// person as the page above. The asker holds no token, so the page
    /// has none either, and the way back only where the desk's own
    /// session asks.
    fn oldLink(s: *Server, a: std.mem.Allocator, rq: Rq, api: bool) !bool {
        if (api) return s.respond(rq.req, .not_found, old_link, "text/plain; charset=utf-8", "", .plain, null);
        const known = s.deskSession(rq.cookie);
        return s.notePage(a, rq, .not_found, if (known) s.look().theme else .system, "Old link", if (known) "<a href=\"/desk\">Desk</a>" else "", old_link);
    }

    /// The desk's address, or one under it, asked for without a session;
    /// 401. To a person as a page like `oldLink`'s, with no way back: there
    /// is none without a session. To what a page loads or its script asks
    /// for in one line. The browser says which it is; where it doesn't,
    /// `page` does: whether this address is a page's.
    fn signedOut(s: *Server, a: std.mem.Allocator, rq: Rq, page: bool) !bool {
        if (!(if (rq.dest) |d| std.mem.eql(u8, d, "document") else page)) return s.refuse(rq.req, .desk, .unauthorized, signed_out);
        s.refused(.desk);
        return s.notePage(a, rq, .unauthorized, .system, "Signed out", "", signed_out);
    }

    /// Whether the request comes with the desk's session.
    fn deskSession(s: *Server, cookie: []const u8) bool {
        if (s.desk_home.len == 0) return false;
        const tok = deskwin.cookieOf(cookie, deskwin.cookie_name) orelse return false;
        return s.sessions.valid(s.io, tok);
    }

    /// The owner's theme and avatar size, as the core has them now.
    fn look(s: *Server) Look {
        const h = s.host orelse return .{};
        const f = h.look orelse return .{};
        return f(h.ctx);
    }

    fn pageTail(s: *Server, out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
        try out.print(a, "</div><script src=\"/s/{s}/bidi.js\"></script><script src=\"/s/{s}/shell.js\" data-built=\"{s}\"></script></body></html>", .{ &s.shell_token, &s.shell_token, &s.built });
    }

    /// `title` as text (a page's title, a frame's name); `heading` the same
    /// as HTML, a character that hides or reorders text marked in it.
    const Found = struct { name: []const u8, title: []const u8, heading: []const u8 = "", version: []const u8, builtin: ?Builtin = null, draft: bool = false, changed: bool = false };

    /// An app by name: a built-in, or one that was approved, asked about as
    /// its frame's own requests ask (apps.standing), which ask again. One
    /// that isn't as approved is `changed`, and has its name for a title:
    /// the title is part of what changed.
    fn findApp(s: *Server, a: std.mem.Allocator, name: []const u8) !?Found {
        for (builtins) |b| if (std.mem.eql(u8, b.name, name)) return .{ .name = b.name, .title = b.title, .heading = b.title, .version = s.version, .builtin = b };
        if (!apps.validName(name)) return null;
        const as = switch (try apps.standing(s.io, a, s.apps_dir, s.state_dir, name)) {
            .none => return null,
            .changed => |ap| return .{ .name = name, .title = name, .heading = name, .version = try std.fmt.allocPrint(a, "{d}", .{ap.version}), .changed = true },
            .approved => |x| x,
        };
        const m = as.folder.manifest;
        const title = if (m.title.len > 0) m.title else name;
        return .{ .name = name, .title = try askshow.visible(a, title), .heading = try spelled(a, title), .version = try std.fmt.allocPrint(a, "{d}", .{as.approved.version}) };
    }

    /// The approved apps, by name.
    fn approvedNames(s: *Server, a: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var d = Io.Dir.cwd().openDir(s.io, s.state_dir, .{ .iterate = true }) catch return out.items;
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .directory or !apps.validName(e.name)) continue;
            if ((try apps.readApproved(s.io, a, s.state_dir, e.name)) == null) continue;
            try out.append(a, try a.dupe(u8, e.name));
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        return out.items;
    }

    /// The saves being asked, by id.
    fn pendingIds(s: *Server, a: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var d = Io.Dir.cwd().openDir(s.io, try std.fs.path.join(a, &.{ s.state_dir, "pending" }), .{ .iterate = true }) catch return out.items;
        defer d.close(s.io);
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind == .directory and apps.validId(e.name)) try out.append(a, try a.dupe(u8, e.name));
        }
        return out.items;
    }

    /// The page of apps: the built-ins, then the others by title, each a
    /// row that opens it, or that says why it can't be opened (its files
    /// changed). `from_desk`: asked for
    /// with the desk's session, so its header has the way back to the desk.
    fn homeHtml(s: *Server, a: std.mem.Allocator, from_desk: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const header: []const u8 = if (from_desk) "<a href=\"/desk\">Desk</a><h1>Apps</h1>" else "<h1>Apps</h1>";
        try s.pageHead(&out, a, "Apps", header);
        try out.appendSlice(a, "<main><ul>");
        var rows: std.ArrayList(Found) = .empty;
        for (try s.approvedNames(a)) |name| if (try s.findApp(a, name)) |f| try rows.append(a, f);
        std.mem.sort(Found, rows.items, {}, struct {
            fn lt(_: void, x: Found, y: Found) bool {
                return apps.titleBefore(x.title, x.name, y.title, y.name);
            }
        }.lt);
        for (builtins) |b| try out.print(a, "<li><a href=\"{s}\"><span>{s}</span><small>Built in{s}</small></a></li>", .{ b.name, b.title, try twin(a, rows.items, b.name, b.title) });
        for (rows.items) |f| {
            const name = f.name;
            if (f.changed) {
                try out.print(a, "<li class=\"changed\"><span>{s}</span><small>changed</small><p>{s}</p></li>", .{ f.heading, try changedSays(a, name) });
                continue;
            }
            try out.print(a, "<li><a href=\"{s}\"><span>{s}</span><small>v{s}{s}</small></a></li>", .{ name, f.heading, f.version, try twin(a, rows.items, name, f.title) });
        }
        try out.appendSlice(a, "</ul></main>");
        try s.pageTail(&out, a);
        return out.items;
    }

    /// The name of app `name` for its row on the page of apps, where a
    /// built-in or another of `rows` has the same title (large and small
    /// letters alike), as a copy of an app has at first; else "".
    fn twin(a: std.mem.Allocator, rows: []const Found, name: []const u8, title: []const u8) ![]const u8 {
        const same = for (rows) |f| {
            if (std.ascii.eqlIgnoreCase(f.title, title) and !std.mem.eql(u8, f.name, name)) break true;
        } else for (builtins) |b| {
            if (std.ascii.eqlIgnoreCase(b.title, title) and !std.mem.eql(u8, b.name, name)) break true;
        } else false;
        return if (same) std.fmt.allocPrint(a, " · {s}", .{name}) else "";
    }

    /// The review page of the save `id`, or the word that it is over;
    /// `back`: the way back to where the page was opened.
    fn reviewPage(s: *Server, a: std.mem.Allocator, rq: Rq, id: []const u8, back: []const u8) !bool {
        const html = (try s.reviewHtml(a, id, back)) orelse
            return s.notePage(a, rq, .not_found, s.look().theme, "Review", back, "That save is not waiting any more: it was answered, or harness started again.");
        return s.shellPage(rq.req, html, rq.own_origin);
    }

    /// The review page of the save `id`: what it would install, every
    /// file in full, and the draft in a frame, where it reads nothing and
    /// asks harness for nothing. Null: no such save is waiting.
    fn reviewHtml(s: *Server, a: std.mem.Allocator, id: []const u8, back: []const u8) !?[]const u8 {
        if (!apps.validId(id)) return null;
        const dir = try std.fs.path.join(a, &.{ s.state_dir, "pending", id });
        const ini = Io.Dir.cwd().readFileAlloc(s.io, try std.fs.path.join(a, &.{ dir, "app.ini" }), a, .limited(64 << 10)) catch return null;
        // (its name is in its own app.ini; all that is shown is what was hashed)
        const f = apps.checkFolder(s.io, a, dir, (apps.parse(a, ini) catch return null).name) catch return null;
        const m = f.manifest;
        var out: std.ArrayList(u8) = .empty;
        const title = try std.fmt.allocPrint(a, "Review: {s} v{d}", .{ m.name, m.version });
        try s.pageHead(&out, a, title, try std.fmt.allocPrint(a, "{s}<h1>{s}</h1>", .{ back, try escape(a, title) }));
        try out.appendSlice(a, "<main class=\"review\"><p>What this save installs, as harness copied it when it was asked. Answer the question about it under Needs you, above, or where it was sent.</p>");
        // (each file's size as the Files app writes one; the hash on a row of its own, in the code font)
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(f.ini, &sha, .{});
        try out.print(a, "<h2>app.ini</h2><p class=\"fact\">{s} · SHA-256 <span class=\"hash\">{s}</span></p><pre>{s}</pre>", .{ try sizeText(a, f.ini.len), &std.fmt.bytesToHex(sha, .lower), try spelled(a, f.ini) });
        for (f.files) |file| {
            try out.print(a, "<h2>{s}</h2><p class=\"fact\">{s} · SHA-256 <span class=\"hash\">{s}</span></p>", .{ try spelled(a, file.rel), try sizeText(a, file.size), &file.sha });
            if (!isText(file.rel)) {
                try out.appendSlice(a, "<p>Not text (an image or a font); the draft below shows it.</p>");
                continue;
            }
            try out.print(a, "<pre>{s}</pre>", .{try spelled(a, file.content)});
        }
        try out.appendSlice(a, "<h2>The draft</h2><p>Shown as it would look. Here it reads nothing and asks harness for nothing.</p>");
        try out.print(a, "<iframe sandbox=\"allow-scripts allow-forms\" referrerpolicy=\"no-referrer\" allow=\"\" src=\"/a/{s}/?in=review\" title=\"The draft\"></iframe></main>", .{&s.appToken(id, "draft")});
        try s.pageTail(&out, a);
        return out.items;
    }

    /// `/a/TOKEN/...`: an app's own files, and its API under `api/`.
    fn app(s: *Server, a: std.mem.Allocator, rq: Rq, rest: []const u8) !bool {
        const req = rq.req;
        const own_origin = rq.own_origin;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return s.refuse(req, .token, .not_found, old_link);
        const token = rest[0..slash];
        const sub = rest[slash + 1 ..];
        const cors: ?[]const u8 = if (rq.origin) |o| (if (std.mem.eql(u8, o, "null")) "null" else null) else null;
        // the app whose token it is: built-ins, approved apps and the
        // drafts of saves being asked, each compared in full
        var hit: ?Found = null;
        for (builtins) |b| if (tokenEql(token, &s.appToken(b.name, s.version))) {
            hit = .{ .name = b.name, .title = b.title, .version = s.version, .builtin = b };
        };
        for (try s.approvedNames(a)) |name| {
            const ap = (try apps.readApproved(s.io, a, s.state_dir, name)) orelse continue;
            const v = try std.fmt.allocPrint(a, "{d}", .{ap.version});
            if (tokenEql(token, &s.appToken(name, v))) hit = .{ .name = name, .title = name, .version = v };
        }
        for (try s.pendingIds(a)) |id| if (tokenEql(token, &s.appToken(id, "draft"))) {
            hit = .{ .name = id, .title = "draft", .version = "draft", .draft = true };
        };
        const found = hit orelse return s.refuse(req, .token, .not_found, old_link);
        const api = std.mem.startsWith(u8, sub, "api/");
        const rel = if (sub.len == 0) "index.html" else sub;
        const is_html = !api and std.mem.endsWith(u8, rel, ".html");
        if (api) {
            if (rq.method == .OPTIONS) return s.preflight(req, cors);
            if (found.draft) return s.respond(req, .forbidden, draft_api, "application/json", own_origin, .plain, cors);
        } else {
            if (!apps.servableName(rel)) return s.plain(req, .not_found, "No such file.", own_origin, cors);
            // a page in a tab of its own could navigate itself anywhere; a browser
            // that doesn't say where a page goes (Safari before 16.4) may be opening one
            if (is_html and !(rq.dest != null and std.mem.eql(u8, rq.dest.?, "iframe"))) return s.refuse(req, .frame, .forbidden, if (rq.dest == null) "This browser is too old to open apps." else "Open the app from harness's page of apps.");
        }
        // an app of the owner's sends no file and answers no call unless its
        // folder is as approved at this very request; what is sent, and what
        // it may ask for, is what was compared
        var folder: ?apps.Folder = null;
        if (found.builtin == null and !found.draft) {
            const now = try apps.standing(s.io, a, s.apps_dir, s.state_dir, found.name);
            // (the version it was asked for under: a save ended meanwhile, or it was taken away)
            const v: ?u32 = switch (now) {
                .none => null,
                .changed => |ap| ap.version,
                .approved => |x| x.approved.version,
            };
            if (v == null or v.? != std.fmt.parseInt(u32, found.version, 10) catch 0) return s.refuse(req, .token, .not_found, old_link);
            if (now == .changed) {
                s.changedOutside(found.name);
                const why = try changedSays(a, found.name);
                return if (api) s.respond(req, .forbidden, try std.fmt.allocPrint(a, "{{\"error\":\"{s}\"}}", .{why}), "application/json", own_origin, .plain, cors) else s.plain(req, .forbidden, why, own_origin, cors);
            }
            folder = now.approved.folder;
        }
        const manifest = if (folder) |x| x.manifest else apps.builtinManifest(found.name);
        if (api) {
            const h = s.host orelse return s.respond(req, .not_found, "{\"error\":\"the apps' API is not on\"}", "application/json", own_origin, .plain, cors);
            const got = h.api(h.ctx, a, .{
                .app = found.name,
                .version = found.version,
                .builtin = found.builtin != null,
                .manifest = manifest,
                .method = rq.method,
                .path = sub["api/".len..],
                .query = rq.query,
                .body = rq.body,
                .stop = &s.stopping,
            });
            return s.respond(req, got.status, got.body, got.content_type, own_origin, .plain, cors);
        }
        if (found.builtin) |b| {
            // (its stylesheet asks for the desk's fonts beside it: `fonts/NAME.woff2`)
            const body = b.file(rel) orelse fontFile(rel) orelse return s.plain(req, .not_found, "No such file.", own_origin, cors);
            if (is_html) if (s.host) |h| h.opened(h.ctx, manifest.?, found.version);
            // a built-in app's page says the owner's theme from its first
            // byte, as harness's page around it does: not every web view
            // hands a frame the scheme of the page it is in
            return s.respond(req, .ok, if (is_html) try appThemed(a, body, s.look().theme) else body, contentType(rel), own_origin, .app, cors);
        }
        if (found.draft) {
            const dir = try std.fs.path.join(a, &.{ s.state_dir, "pending", found.name });
            const body = (try readFileIn(s.io, a, dir, rel)) orelse fontFile(rel) orelse return s.plain(req, .not_found, "No such file.", own_origin, cors);
            return s.respond(req, .ok, body, contentType(rel), own_origin, .app, cors);
        }
        // (harness's fonts for an app that asks for them by name and brings no
        // file of that name: a copy of a built-in one looks as the built-in does)
        const body = if (folder.?.file(rel)) |file| file.content else fontFile(rel) orelse return s.plain(req, .not_found, "No such file.", own_origin, cors);
        if (is_html) if (s.host) |h| h.opened(h.ctx, manifest.?, found.version);
        return s.respond(req, .ok, body, contentType(rel), own_origin, .app, cors);
    }

    /// The desk's page and the floating window's with their version in the
    /// head (a page without the mark is served as it is, and says nothing).
    fn withBuilt(s: *Server, a: std.mem.Allocator, page: []const u8) ![]const u8 {
        const mark = "<meta name=\"built\" content=\"";
        const at = (std.mem.indexOf(u8, page, mark ++ "\">") orelse return page) + mark.len;
        return std.mem.concat(a, u8, &.{ page[0..at], &s.built, page[at..] });
    }

    /// The host's answer to a script of harness's own pages.
    fn answered(s: *Server, req: *std.http.Server.Request, got: Answer, own_origin: []const u8) !bool {
        return s.respondEx(req, got.status, got.body, got.content_type, own_origin, .plain, null, .{ .headers = &.{.{ .name = built_header, .value = &s.built }} });
    }

    /// A built-in app's page with the owner's theme where it says
    /// `data-theme="system"` (a page without the mark is served as it is).
    fn appThemed(a: std.mem.Allocator, page: []const u8, theme: Theme) ![]const u8 {
        const mark = "data-theme=\"system\"";
        const at = std.mem.indexOf(u8, page, mark) orelse return page;
        return std.fmt.allocPrint(a, "{s}data-theme=\"{s}\"{s}", .{ page[0..at], @tagName(theme), page[at + mark.len ..] });
    }

    /// The answer to a browser asking whether an app's frame (its origin
    /// is `null`) may send a call with a JSON body, or PUT or DELETE.
    fn preflight(s: *Server, req: *std.http.Server.Request, cors: ?[]const u8) !bool {
        _ = s;
        const c = cors orelse "null";
        try req.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = &.{
            .{ .name = "access-control-allow-origin", .value = c },
            .{ .name = "access-control-allow-methods", .value = "GET, POST, PUT, DELETE" },
            .{ .name = "access-control-allow-headers", .value = "content-type" },
            .{ .name = "access-control-max-age", .value = "600" },
            .{ .name = "cache-control", .value = "no-store" },
        } });
        return false;
    }


    fn shellPage(s: *Server, req: *std.http.Server.Request, html: []const u8, own_origin: []const u8) !bool {
        return s.respond(req, .ok, html, "text/html; charset=utf-8", own_origin, .shell, null);
    }

    fn plain(s: *Server, req: *std.http.Server.Request, status: std.http.Status, text: []const u8, own_origin: []const u8, cors: ?[]const u8) !bool {
        return s.respond(req, status, text, "text/plain; charset=utf-8", own_origin, .plain, cors);
    }

    fn refuse(s: *Server, req: *std.http.Server.Request, why: Refusal, status: std.http.Status, text: []const u8) !bool {
        s.refused(why);
        return s.respond(req, status, text, "text/plain; charset=utf-8", "", .plain, null);
    }

    /// A refusal, in the log: one line a minute for each kind.
    fn refused(s: *Server, why: Refusal) void {
        const now = std.Io.Clock.awake.now(s.io).toMilliseconds();
        const i = @backingInt(why);
        if (now - s.last_refusal_ms[i] >= 60 * 1000) {
            s.last_refusal_ms[i] = @intCast(now);
            if (s.log) |l| l.write(.app, false, .{ .event = "refused", .why = @tagName(why) }) catch {};
        }
    }

    /// App `name` asked for while its files aren't as approved, in the log:
    /// one line a minute for each app (an open app asks again and again).
    fn changedOutside(s: *Server, name: []const u8) void {
        const now = std.Io.Clock.awake.now(s.io).toMilliseconds();
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.last_changed_ms.getPtr(name)) |last| {
                if (now - last.* < 60 * 1000) return;
                last.* = @intCast(now);
            } else if (s.gpa.dupe(u8, name)) |own| {
                s.last_changed_ms.put(s.gpa, own, @intCast(now)) catch s.gpa.free(own);
            } else |_| {}
        }
        if (s.log) |l| l.write(.app, false, .{ .event = "changed outside harness", .name = name }) catch {};
    }

    const Kind = enum { shell, app, plain, desk, note };

    /// What a response carries beyond the usual: its caching, and headers
    /// (a cookie, a redirect, an ETag).
    const Extra = struct { cache: []const u8 = "no-store", headers: []const std.http.Header = &.{} };

    fn respond(s: *Server, req: *std.http.Server.Request, status: std.http.Status, body: []const u8, ct: []const u8, own_origin: []const u8, kind: Kind, cors: ?[]const u8) !bool {
        return s.respondEx(req, status, body, ct, own_origin, kind, cors, .{});
    }

    /// Every response: no referrer, no sniffing, nothing kept (but the
    /// desk's avatar and fit files); the shell's, an app's and the desk's
    /// own CSP.
    fn respondEx(s: *Server, req: *std.http.Server.Request, status: std.http.Status, body: []const u8, ct: []const u8, own_origin: []const u8, kind: Kind, cors: ?[]const u8, extra: Extra) !bool {
        _ = s;
        var buf: [1024]u8 = undefined;
        var headers: [14]std.http.Header = undefined;
        var n: usize = 0;
        headers[n] = .{ .name = "content-type", .value = ct };
        n += 1;
        headers[n] = .{ .name = "referrer-policy", .value = "no-referrer" };
        n += 1;
        headers[n] = .{ .name = "x-content-type-options", .value = "nosniff" };
        n += 1;
        headers[n] = .{ .name = "cache-control", .value = extra.cache };
        n += 1;
        switch (kind) {
            .shell => {
                headers[n] = .{ .name = "cross-origin-opener-policy", .value = "same-origin" };
                n += 1;
                headers[n] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
                n += 1;
                headers[n] = .{ .name = "content-security-policy", .value = try std.fmt.bufPrint(&buf, "default-src {s}; frame-ancestors 'none'; base-uri 'none'", .{own_origin}) };
                n += 1;
            },
            .app => {
                headers[n] = .{ .name = "content-security-policy", .value = try std.fmt.bufPrint(&buf, "default-src 'none'; script-src {0s}; style-src {0s} 'unsafe-inline'; img-src {0s} data: blob:; font-src {0s}; media-src {0s} blob:; connect-src {0s}; form-action 'none'; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; frame-ancestors {0s}; sandbox allow-scripts allow-forms", .{own_origin}) };
                n += 1;
            },
            .plain => {
                headers[n] = .{ .name = "content-security-policy", .value = "default-src 'none'; frame-ancestors 'none'" };
                n += 1;
            },
            // a page that holds its own rules and nothing else (notePage)
            .note => {
                headers[n] = .{ .name = "content-security-policy", .value = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" };
                n += 1;
            },
            .desk => {
                headers[n] = .{ .name = "cross-origin-opener-policy", .value = "same-origin" };
                n += 1;
                headers[n] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
                n += 1;
                // MediaPipe's WebAssembly (the fit) needs wasm-unsafe-eval; a
                // photo picked for the fit and the voice's audio are blob URLs
                headers[n] = .{ .name = "content-security-policy", .value = try std.fmt.bufPrint(&buf, "default-src 'none'; script-src {0s} 'wasm-unsafe-eval'; style-src {0s}; img-src {0s} blob:; font-src {0s}; media-src {0s} blob:; connect-src {0s}; worker-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'", .{own_origin}) };
                n += 1;
            },
        }
        if (cors) |c| {
            headers[n] = .{ .name = "access-control-allow-origin", .value = c };
            n += 1;
        }
        for (extra.headers) |h| {
            headers[n] = h;
            n += 1;
        }
        // an error ends the connection; so does a client that asked to
        const keep = (status == .ok or status == .not_modified) and req.head.keep_alive;
        try req.respond(body, .{ .status = status, .extra_headers = headers[0..n], .keep_alive = keep });
        return keep;
    }
};

/// Equal in full, in time that doesn't depend on where they differ.
/// The url-safe alphabet with "~" for "_", for the start's token alone. That
/// token stands in links in the agent's messages, and those are read as
/// Markdown with the links in them: a "_" behind a "/" or a "-" and another
/// before one took both out of the link. "~" is a mark nowhere, and neither
/// a path nor a cookie escapes it. (An app's token is in no message, and the
/// apps' pages know it by its letters: it keeps "_".)
const start_alphabet = std.base64.url_safe_alphabet_chars[0..63].* ++ "~".*;

/// The token of this start, of 128 random bits.
fn startToken(raw: *const [16]u8) [22]u8 {
    var out: [22]u8 = undefined;
    _ = std.base64.Base64Encoder.init(start_alphabet, null).encode(&out, raw);
    return out;
}

fn tokenEql(given: []const u8, want: *const [22]u8) bool {
    if (given.len != want.len) return false;
    return std.crypto.timing_safe.eql([22]u8, given[0..22].*, want.*);
}

/// `key=V` from a query (as given); null: not there.
fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (kv.len > key.len and std.mem.startsWith(u8, kv, key) and kv[key.len] == '=') return kv[key.len + 1 ..];
    }
    return null;
}

/// A file of an avatar or of the fit: parts of letters, digits, `.`, `_`
/// and `-` (none starting or ending with a dot, no device names), with an
/// extension those files have.
fn deskName(rel: []const u8) bool {
    if (rel.len == 0 or rel.len > 512) return false;
    var parts = std.mem.splitScalar(u8, rel, '/');
    var last: []const u8 = "";
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or part[part.len - 1] == '.') return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
        const base = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul" }) |d| if (std.ascii.eqlIgnoreCase(base, d)) return false;
        if (base.len == 4 and (std.ascii.startsWithIgnoreCase(base, "com") or std.ascii.startsWithIgnoreCase(base, "lpt")) and base[3] >= '1' and base[3] <= '9') return false;
        last = part;
    }
    const dot = std.mem.lastIndexOfScalar(u8, last, '.') orelse return false;
    const ext = last[dot + 1 ..];
    for ([_][]const u8{ "jpg", "jpeg", "png", "webp", "bin", "ini", "wasm", "js", "mjs", "task", "json", "txt" }) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

/// Where the fit's files (`/desk/assets/`) are looked for, in order: when
/// harness's own folder is known, `desk-assets/` beside the binary and,
/// when that folder is an app bundle's `Contents/MacOS`,
/// `../Resources/desk-assets/`; then, last, the data folder's
/// `desk-assets/` (always there: the place `fetch-desk-assets.sh` fills).
/// What harness ships comes first because the fit's script runs in the
/// desk's origin: a file put in the data folder never stands in for it.
/// In `a`.
pub fn assetDirs(a: std.mem.Allocator, home: []const u8, exe_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |d| a.free(d);
        out.deinit(a);
    }
    if (exe_dir.len > 0) {
        try out.append(a, try std.fs.path.join(a, &.{ exe_dir, "desk-assets" }));
        if (std.mem.eql(u8, std.fs.path.basename(exe_dir), "MacOS")) if (std.fs.path.dirname(exe_dir)) |up| {
            if (std.mem.eql(u8, std.fs.path.basename(up), "Contents")) try out.append(a, try std.fs.path.join(a, &.{ up, "Resources", "desk-assets" }));
        };
    }
    try out.append(a, try std.fs.path.join(a, &.{ home, "desk-assets" }));
    return out.toOwnedSlice(a);
}

/// The files the fit needs (`tools/fetch-desk-assets.sh`'s and the base
/// head), relative to a place of assetDirs.
pub const fit_files = [_][]const u8{
    "mediapipe/vision_bundle.mjs",
    "mediapipe/wasm/vision_wasm_internal.js",
    "mediapipe/wasm/vision_wasm_internal.wasm",
    "mediapipe/wasm/vision_wasm_nosimd_internal.js",
    "mediapipe/wasm/vision_wasm_nosimd_internal.wasm",
    "mediapipe/face_landmarker.task",
    "base-head.bin",
};

/// Whether every one of fit_files would be served: the first place that
/// has each has it within 20 MB, as the desk serves it. Stats only.
pub fn fitFilesThere(io: Io, a: std.mem.Allocator, dirs: []const []const u8) bool {
    for (fit_files) |rel| {
        const found = for (dirs) |dir| {
            if (deskFileAt(io, a, dir, rel) catch null) |f| break f.size <= max_desk_file;
        } else false;
        if (!found) return false;
    }
    return true;
}

/// `rel` in `dir` reached part by part with no link followed: its path
/// and size when it is a file; null otherwise.
fn deskFileAt(io: Io, a: std.mem.Allocator, dir: []const u8, rel: []const u8) !?struct { path: []const u8, size: u64 } {
    var path = dir;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        path = try std.fs.path.join(a, &.{ path, part });
        const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        const last = parts.peek() == null;
        if (last and st.kind != .file) return null;
        if (!last and st.kind != .directory) return null;
        if (last) return .{ .path = path, .size = st.size };
    }
    return null;
}

/// `rel` in `dir` as `readFileIn` reads it, up to 20 MB (error.TooBig
/// past it); null: not there, or not a file.
fn readDeskFile(io: Io, a: std.mem.Allocator, dir: []const u8, rel: []const u8) !?[]const u8 {
    const f = (try deskFileAt(io, a, dir, rel)) orelse return null;
    if (f.size > max_desk_file) return error.TooBig;
    return Io.Dir.cwd().readFileAlloc(io, f.path, a, .limited(max_desk_file)) catch |e| switch (e) {
        error.StreamTooLong => error.TooBig,
        else => null,
    };
}

/// `view=V` from a query: letters, digits, - and _ (up to 64), else "".
fn viewOf(query: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv, "view=")) continue;
        const v = kv["view=".len..];
        if (v.len > 64) return "";
        for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return "";
        return v;
    }
    return "";
}

fn escape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '&' => try out.appendSlice(a, "&amp;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, c),
    };
    return out.items;
}

/// `s` as a page shows a file in full: HTML's own characters written out,
/// and each one that would hide or reorder the text as its code, in an
/// element of its own, so that it can be told from the same letters typed
/// in the file.
fn spelled(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const html = try escape(a, try askshow.visibleBetween(a, s, "\x01", "\x02"));
    const opened = try std.mem.replaceOwned(u8, a, html, "\x01", "<span class=\"spelled\">");
    return std.mem.replaceOwned(u8, a, opened, "\x02", "</span>");
}

/// `rel` in the folder `dir`: each part a folder or, the last, a file,
/// never a link.
fn readFileIn(io: Io, a: std.mem.Allocator, dir: []const u8, rel: []const u8) !?[]const u8 {
    var path = dir;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        path = try std.fs.path.join(a, &.{ path, part });
        const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        const last = parts.peek() == null;
        if (last and st.kind != .file) return null;
        if (!last and st.kind != .directory) return null;
    }
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(apps.max_file)) catch null;
}

/// A file's size as the Files app writes one: "0 B", "4.7 KB", "20 KB",
/// "1.5 MB" (one decimal, and no ".0").
fn sizeText(a: std.mem.Allocator, n: u64) ![]const u8 {
    if (n < 1024) return std.fmt.allocPrint(a, "{d} B", .{n});
    const mb = n >= 1024 * 1024;
    const unit: u64 = if (mb) 1024 * 1024 else 1024;
    const tenths = (n * 10 + unit / 2) / unit;
    const name: []const u8 = if (mb) "MB" else "KB";
    if (tenths % 10 == 0) return std.fmt.allocPrint(a, "{d} {s}", .{ tenths / 10, name });
    return std.fmt.allocPrint(a, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, name });
}

/// Whether a file of an app is text the review page shows in full.
fn isText(rel: []const u8) bool {
    const ext = rel[(std.mem.lastIndexOfScalar(u8, rel, '.') orelse return false) + 1 ..];
    for ([_][]const u8{ "html", "js", "mjs", "css", "json", "svg", "txt", "md" }) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

fn contentType(rel: []const u8) []const u8 {
    const ext = rel[(std.mem.lastIndexOfScalar(u8, rel, '.') orelse return "application/octet-stream") + 1 ..];
    const map = [_][2][]const u8{
        .{ "html", "text/html; charset=utf-8" }, .{ "js", "text/javascript; charset=utf-8" }, .{ "mjs", "text/javascript; charset=utf-8" },
        .{ "css", "text/css; charset=utf-8" },   .{ "json", "application/json" },             .{ "svg", "image/svg+xml" },
        .{ "png", "image/png" },                 .{ "jpg", "image/jpeg" },                    .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },               .{ "ico", "image/x-icon" },                  .{ "woff2", "font/woff2" },
        .{ "txt", "text/plain; charset=utf-8" }, .{ "md", "text/markdown; charset=utf-8" }, .{ "jpeg", "image/jpeg" },
        .{ "wasm", "application/wasm" },        .{ "ini", "text/plain; charset=utf-8" },
    };
    for (map) |m| if (std.ascii.eqlIgnoreCase(m[0], ext)) return m[1];
    return "application/octet-stream";
}

// ---- tests ----

const t = std.testing;

const Got = struct { status: u16, head: []const u8, body: []const u8 };

/// One request on a connection of its own, headers as given.
fn get(a: std.mem.Allocator, port: u16, path: []const u8, extra: []const u8) !Got {
    const h = try sock.connect(t.io, "127.0.0.1", port, 2000);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 5000);
    defer sk.close();
    try sk.writer.print("GET {s} HTTP/1.1\r\n{s}Connection: close\r\n\r\n", .{ path, extra });
    try sk.writer.flush();
    const all = try sk.reader.allocRemaining(a, .limited(4 << 20));
    const split = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.BadResponse;
    const status = try std.fmt.parseInt(u16, all[9..12], 10);
    return .{ .status = status, .head = all[0..split], .body = all[split + 4 ..] };
}

const Fix = struct {
    tmp: t.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    a: std.mem.Allocator,
    apps_dir: []const u8,
    state_dir: []const u8,
    s: *Server,
    host: []const u8,

    fn init(f: *Fix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena_state = .init(t.allocator);
        f.a = f.arena_state.allocator();
        try f.tmp.dir.createDirPath(t.io, "apps/notes/js");
        try f.tmp.dir.createDirPath(t.io, "state/apps");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = "[app]\nname = notes\ntitle = My <Notes>\n" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "<!doctype html><p>notes page</p><script src=\"js/app.js\"></script>" });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = "console.log('notes')" });
        const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
        f.apps_dir = try std.fs.path.join(f.a, &.{ root, "apps" });
        f.state_dir = try std.fs.path.join(f.a, &.{ root, "state", "apps" });
        _ = try apps.approve(t.io, f.a, f.apps_dir, f.state_dir, "notes", "owner", 1);
        f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0" });
        f.host = try std.fmt.allocPrint(f.a, "Host: 127.0.0.1:{d}\r\n", .{f.s.port});
    }

    fn deinit(f: *Fix) void {
        f.s.stop();
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    fn shellPath(f: *Fix, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(f.a, "/s/{s}/{s}", .{ &f.s.shell_token, sub });
    }

    fn appPath(f: *Fix, name: []const u8, version: []const u8, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(f.a, "/a/{s}/{s}", .{ &f.s.appToken(name, version), sub });
    }

    fn frame(f: *Fix) ![]const u8 {
        return std.fmt.allocPrint(f.a, "{s}Sec-Fetch-Dest: iframe\r\n", .{f.host});
    }
};

/// The policy of a page that says one sentence (notePage): it may style
/// itself, and nothing else.
const note_csp = "content-security-policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ part, text });
        return error.TestExpectedEqual;
    }
}

/// Whether the place `at` of `html` is inside an "i" bubble: the last
/// element opened before it with `class="bubble"` is still open there.
/// Its end is its own closing tag: elements of its kind opened inside it
/// are counted, whatever the kind is (a `<div>` now).
fn inBubble(html: []const u8, at: usize) bool {
    const mark = std.mem.lastIndexOf(u8, html[0..at], "class=\"bubble\"") orelse return false;
    const lt = std.mem.lastIndexOfScalar(u8, html[0..mark], '<') orelse return false;
    var end = lt + 1;
    while (end < mark and std.ascii.isAlphanumeric(html[end])) end += 1;
    const tag = html[lt + 1 .. end];
    var buf: [2][34]u8 = undefined;
    if (tag.len == 0 or tag.len > 30) return true;
    const open = std.fmt.bufPrint(&buf[0], "<{s}", .{tag}) catch return true;
    const close = std.fmt.bufPrint(&buf[1], "</{s}>", .{tag}) catch return true;
    var depth: usize = 1;
    var i = mark;
    while (true) {
        const o = std.mem.indexOfPos(u8, html, i, open) orelse html.len;
        const c = std.mem.indexOfPos(u8, html, i, close) orelse html.len;
        if (@min(o, c) >= at) return true;
        if (o < c) {
            // (`<div` and not, say, `<divider`)
            const after = if (o + open.len < html.len) html[o + open.len] else ' ';
            if (after == ' ' or after == '>' or after == '\n') depth += 1;
            i = o + open.len;
        } else {
            depth -= 1;
            if (depth == 0) return false;
            i = c + close.len;
        }
    }
}

test "a_place_is_inside_a_bubble_until_the_bubbles_own_closing_tag" {
    const html = "<p>before</p><div class=\"bubble\" hidden><ul><li>one <span class=\"mono\">x</span></li></ul><div>inner</div> tail</div><p>after</p>";
    try t.expect(!inBubble(html, std.mem.indexOf(u8, html, "before").?));
    try t.expect(inBubble(html, std.mem.indexOf(u8, html, "one").?));
    // past a </span> and an inner </div>, still inside
    try t.expect(inBubble(html, std.mem.indexOf(u8, html, "tail").?));
    try t.expect(!inBubble(html, std.mem.indexOf(u8, html, "after").?));
    const spans = "<span class=\"bubble\">in <span>x</span> it</span> out";
    try t.expect(inBubble(spans, std.mem.indexOf(u8, spans, " it").?));
    try t.expect(!inBubble(spans, std.mem.indexOf(u8, spans, " out").?));
}

test "a_link_with_the_start_s_token_comes_whole_out_of_a_message_with_marks" {
    // (an agent's message is read as the little Markdown it is written in
    // once the apps' links are in it: two of them in a line here)
    const markdown = @import("markdown.zig");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(12345);
    var broken: [2]usize = @splat(0);
    for (0..8000) |i| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var raw: [16]u8 = undefined;
        prng.random().bytes(&raw);
        // each second one has the alphabet's last character at its front,
        // and again before a "-": a mark that opens, and one that closes
        if (i % 2 == 1) {
            raw[0] |= 0xfc;
            raw[6] = 0xff;
            raw[7] = 0xe0 | (raw[7] & 0x0f);
        }
        const token = startToken(&raw);
        const said = try std.fmt.allocPrint(a, "See http://127.0.0.1:8080/s/{s}/notes and http://127.0.0.1:8080/s/{s}/list now.", .{ &token, &token });
        const got = try markdown.toEntities(a, try std.fmt.allocPrint(a, "**Ready**\n{s}", .{said}));
        broken[i % 2] += @intFromBool(!std.mem.endsWith(u8, got.text, said));
        // a path, a page and a shell line take it as it is, and it has all
        // of its 128 bits
        for (token) |ch| try t.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == start_alphabet[63]);
        var back: [16]u8 = undefined;
        try std.base64.Base64Decoder.init(start_alphabet, null).decode(&back, &token);
        try t.expectEqualSlices(u8, &raw, &back);
    }
    try t.expectEqualSlices(usize, &.{ 0, 0 }, &broken);
}

test "app_server_binds_loopback_alone" {
    const l = try sock.Listener.openExclusive(0);
    defer l.close();
    // a second listener on the port, even one asking to share it, fails
    // (Windows says access denied to one asking with SO_REUSEADDR)
    for ([_]bool{ false, true }) |exclusive| {
        if (if (exclusive) sock.Listener.openExclusive(l.port) else sock.Listener.open(l.port)) |other| {
            other.close();
            return error.TestUnexpectedResult;
        } else |e| try t.expect(e == error.AddressInUse or e == error.AccessDenied);
    }
}

test "app_requests_need_host_token_origin" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const home = try f.shellPath("");
    // the right Host: the page of apps, the built-ins and the approved app
    const ok = try get(a, f.s.port, home, f.host);
    try t.expectEqual(200, ok.status);
    try expectHas(ok.body, "<li><a href=\"inbox\"><span>Inbox</span><small>Built in</small></a></li>");
    try expectHas(ok.body, "My &lt;Notes&gt;");
    // another name for this machine: refused (DNS rebinding)
    try t.expectEqual(403, (try get(a, f.s.port, home, try std.fmt.allocPrint(a, "Host: localhost:{d}\r\n", .{f.s.port}))).status);
    try t.expectEqual(403, (try get(a, f.s.port, home, "")).status);
    // an old or unknown token: 404, one sentence; to a person on a page
    // that is whole in itself: its own rules, nothing loaded, nothing run
    // (its policy says so), and no token of this start
    const old = try get(a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/", f.host);
    try t.expectEqual(404, old.status);
    try expectHas(old.head, "content-type: text/html; charset=utf-8");
    try expectHas(old.body, try std.fmt.allocPrint(a, "<main><p>{s}</p></main>", .{old_link}));
    try expectHas(old.body, "<title>Old link · Gweyn Harness</title>");
    try expectHas(old.body, "<header><div class=\"mark\">GWEYN <span>HARNESS</span></div><h1>Old link</h1></header>");
    try expectHas(old.body, "@media (prefers-color-scheme: light)");
    for ([_][]const u8{ "<link", "<script", "<a ", "<img", "url(", "@import", "src=", &f.s.shell_token }) |no| try t.expect(std.mem.indexOf(u8, old.body, no) == null);
    try expectHas(old.head, note_csp);
    try t.expectEqual(1, std.mem.count(u8, old.head, "content-security-policy"));
    const app_old = try get(a, f.s.port, "/a/AAAAAAAAAAAAAAAAAAAAAA/index.html", try f.frame());
    try t.expectEqual(404, app_old.status);
    try t.expectEqualStrings(old_link, app_old.body);
    const elsewhere = try get(a, f.s.port, "/elsewhere", f.host);
    try t.expectEqual(404, elsewhere.status);
    try expectHas(elsewhere.body, old_link);
    // nothing of the request is written into it
    const odd = try get(a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/%3Cb%3Ex%22y", f.host);
    try t.expectEqual(404, odd.status);
    try t.expectEqualStrings(old.body, odd.body);
    // a page's script, asking with an old token, gets the one line
    try t.expectEqualStrings(old_link, (try get(a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/api/inbox", f.host)).body);
    // another site's Origin: refused; `null` only on an app's paths
    try t.expectEqual(403, (try get(a, f.s.port, home, try std.fmt.allocPrint(a, "{s}Origin: http://evil.test\r\n", .{f.host}))).status);
    try t.expectEqual(403, (try get(a, f.s.port, home, try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host}))).status);
    const js = try get(a, f.s.port, try f.appPath("notes", "1", "js/app.js"), try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host}));
    try t.expectEqual(200, js.status);
    try expectHas(js.head, "access-control-allow-origin: null");
    try t.expectEqual(200, (try get(a, f.s.port, home, try std.fmt.allocPrint(a, "{s}Origin: http://127.0.0.1:{d}\r\n", .{ f.host, f.s.port }))).status);
}

test "app_tokens_change_each_start_and_version" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const one = f.s.appToken("notes", "1");
    try t.expect(!std.mem.eql(u8, &one, &f.s.appToken("notes", "2")));
    try t.expect(!std.mem.eql(u8, &one, &f.s.appToken("other", "1")));
    const again = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0" });
    defer again.stop();
    try t.expect(!std.mem.eql(u8, &one, &again.appToken("notes", "1")));
    try t.expect(!std.mem.eql(u8, &f.s.shell_token, &again.shell_token));
    // an earlier start's link is an old one
    const got = try get(f.a, again.port, try f.appPath("notes", "1", "index.html"), try std.fmt.allocPrint(f.a, "Host: 127.0.0.1:{d}\r\nSec-Fetch-Dest: iframe\r\n", .{again.port}));
    try t.expectEqual(404, got.status);
}

test "app_html_only_into_a_frame" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const page = try f.appPath("notes", "1", "");
    // a browser that names no destination can't be told from a tab of its own
    const old = try get(f.a, f.s.port, page, f.host);
    try t.expectEqual(403, old.status);
    try t.expectEqualStrings("This browser is too old to open apps.", old.body);
    for ([_][]const u8{ "document", "empty", "" }) |dest| {
        const other = try get(f.a, f.s.port, page, try std.fmt.allocPrint(f.a, "{s}Sec-Fetch-Dest: {s}\r\n", .{ f.host, dest }));
        try t.expectEqual(403, other.status);
        try t.expectEqualStrings("Open the app from harness's page of apps.", other.body);
    }
    const framed = try get(f.a, f.s.port, page, try f.frame());
    try t.expectEqual(200, framed.status);
    try expectHas(framed.body, "notes page");
    // its script needs no frame
    try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", "1", "js/app.js"), f.host)).status);
}

test "app_responses_carry_csp_and_headers" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const o = try std.fmt.allocPrint(f.a, "http://127.0.0.1:{d}", .{f.s.port});
    const shell = try get(f.a, f.s.port, try f.shellPath("notes?view=week"), f.host);
    try t.expectEqual(200, shell.status);
    for ([_][]const u8{ "referrer-policy: no-referrer", "x-content-type-options: nosniff", "cache-control: no-store", "cross-origin-opener-policy: same-origin", "cross-origin-resource-policy: same-origin" }) |h| try expectHas(shell.head, h);
    try expectHas(shell.head, try std.fmt.allocPrint(f.a, "content-security-policy: default-src {s}; frame-ancestors 'none'; base-uri 'none'", .{o}));
    // the app in a sandboxed frame, its own token, the view passed on
    try expectHas(shell.body, "sandbox=\"allow-scripts allow-forms\"");
    try expectHas(shell.body, try std.fmt.allocPrint(f.a, "src=\"/a/{s}/?in=page&amp;view=week\"", .{&f.s.appToken("notes", "1")}));
    try t.expect(std.mem.indexOf(u8, shell.body, "<script>") == null);
    const app_page = try get(f.a, f.s.port, try f.appPath("notes", "1", ""), try f.frame());
    for ([_][]const u8{ "referrer-policy: no-referrer", "x-content-type-options: nosniff", "cache-control: no-store" }) |h| try expectHas(app_page.head, h);
    try expectHas(app_page.head, try std.fmt.allocPrint(f.a, "content-security-policy: default-src 'none'; script-src {0s}; style-src {0s} 'unsafe-inline'; img-src {0s} data: blob:; font-src {0s}; media-src {0s} blob:; connect-src {0s}; form-action 'none'; frame-src 'none'; worker-src 'none'; object-src 'none'; base-uri 'none'; frame-ancestors {0s}; sandbox allow-scripts allow-forms", .{o}));
    try expectHas(app_page.head, "content-type: text/html; charset=utf-8");
}

test "app_paths_refuse_tricks_over_http" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const tricks = [_][]const u8{ "../app.ini", "%2e%2e/app.ini", "js/../index.html", "data/x.json", "app.ini", "index.html::$DATA", "con.txt", "index.html.", ".hidden.html", "js%2fapp.js" };
    for (tricks) |tr| {
        const got = try get(f.a, f.s.port, try f.appPath("notes", "1", tr), try f.frame());
        if (got.status != 404) std.debug.print("{s}: {d}\n", .{ tr, got.status });
        try t.expectEqual(404, got.status);
    }
    // a link where a file was: never followed (where links can be made), and the app isn't as approved
    f.tmp.dir.symLink(t.io, "app.js", "apps/notes/js/link.js", .{}) catch return;
    for ([_][]const u8{ "js/link.js", "js/app.js" }) |path| {
        const got = try get(f.a, f.s.port, try f.appPath("notes", "1", path), f.host);
        try t.expectEqual(403, got.status);
        try t.expect(std.mem.indexOf(u8, got.body, "console") == null);
    }
}

test "the_bar_asks_which_version_of_its_app_is_approved_now" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    // the frame says whose it is and which version; harness's own app says neither
    try expectHas((try get(a, f.s.port, try f.shellPath("notes"), f.host)).body, " allow=\"\" data-app=\"notes\" data-version=\"1\" src=\"/a/");
    try expectHas((try get(a, f.s.port, try f.shellPath("inbox"), f.host)).body, " allow=\"\" src=\"/a/");
    const ask = try f.shellPath("api/app/notes");
    const first = try get(a, f.s.port, ask, f.host);
    try t.expectEqual(200, first.status);
    try expectHas(first.head, "content-type: application/json");
    try t.expectEqualStrings("{\"version\":1}", first.body);
    // changed outside is no new version; approved, it is the next
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = "console.log('changed by a command')" });
    try t.expectEqualStrings("{\"version\":1}", (try get(a, f.s.port, ask, f.host)).body);
    try t.expectEqual(2, try apps.approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 2));
    try t.expectEqualStrings("{\"version\":2}", (try get(a, f.s.port, ask, f.host)).body);
    // none by that name (a save being asked and harness's own app are none), nor by one that is no name
    for ([_][]const u8{ "", "nosuch", "inbox", "pending", "..", "notes/approved", "Notes" }) |name| {
        const none = try get(a, f.s.port, try f.shellPath(try std.mem.concat(a, u8, &.{ "api/app/", name })), f.host);
        try t.expectEqual(404, none.status);
    }
    // only this page's own script asks, and only asks
    try t.expectEqual(405, (try send(a, f.s.port, "POST", ask, f.host, "{}")).status);
    try t.expectEqual(404, (try get(a, f.s.port, try std.fmt.allocPrint(a, "/s/{s}/api/app/notes", .{&f.s.appToken("notes", "2")}), f.host)).status);
    try t.expectEqual(403, (try get(a, f.s.port, ask, try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host}))).status);
    try expectHas((try get(a, f.s.port, try f.appPath("notes", "2", "api/app/notes"), f.host)).body, "\"app\":\"notes\"");
    try t.expectEqual(0, fh.shell_calls);
    // the page goes to the new version by the owner's press alone, no sooner than half a second after the line came
    try expectHas(shell_js, "if (!tooSoon(newerAt, e)) loadAnew(Date.now() + 3000);");
    // (nor sooner than that after the line went from the header to the foot or back: it is for what lay there)
    try expectHas(shell_js, "var at = newer.lastChild.getBoundingClientRect();\n      if (!newerWas || shifted(at, newerWas)) newerNow();\n      newerWas = at;");
    // while that line is a strip at the foot, the app ends where it begins
    try expectHas(shell_js, "if (strip()) room = newer.getBoundingClientRect().height + \"px\";\n    }\n    if (ground.style.marginBottom === room) return;\n    ground.style.marginBottom = room;\n    cover();");
    // harness lost meanwhile: the app stays as high as it was, and the line that says so fills the room under it
    try expectHas(shell_js, "if (strip()) room = lost.style.minHeight = ground.style.marginBottom;");
    try t.expectEqual(1, std.mem.count(u8, shell_js, "location.reload"));
    // the page of apps reads its rows again after a save's question is closed
    try expectHas(shell_js, "newVersion();\n        rows(d.items);");
    try expectHas(shell_js, "if (tooSoon(rowsAt, e)) e.preventDefault();");
}

test "app_changed_outside_not_served_until_approved" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    // what Finder and Explorer leave in a folder is no change, and served to nobody
    for ([_][]const u8{ ".DS_Store", "Thumbs.db", "desktop.ini" }) |name| {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(f.a, "apps/notes/{s}", .{name}), .data = "of the system" });
        try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", "1", ""), try f.frame())).status);
        const it = try get(f.a, f.s.port, try f.appPath("notes", "1", name), try f.frame());
        try t.expectEqual(404, it.status);
        try t.expect(std.mem.indexOf(u8, it.body, "of the system") == null);
    }
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = "console.log('changed by a command')" });
    const got = try get(f.a, f.s.port, try f.appPath("notes", "1", ""), try f.frame());
    try t.expectEqual(403, got.status);
    try expectHas(got.body, "changed outside harness");
    // approved again: a new version, a new token
    try t.expectEqual(2, try apps.approve(t.io, f.a, f.apps_dir, f.state_dir, "notes", "owner", 2));
    try t.expectEqual(404, (try get(f.a, f.s.port, try f.appPath("notes", "1", ""), try f.frame())).status);
    try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", "2", ""), try f.frame())).status);
}

/// What a changed app's page, script and API answer: refused, in the same
/// words, with nothing of the change in it, and the host not asked.
fn expectChanged(f: *Fix, fh: *FakeHost, version: []const u8) !void {
    const a = f.a;
    const why = "This app's files changed outside harness; /app approve notes serves it again.";
    const calls = fh.api_calls;
    const opened = fh.opened;
    for ([_][]const u8{ "", "js/app.js", "js/new.js", "index.html" }) |rel| {
        const got = try get(a, f.s.port, try f.appPath("notes", version, rel), try f.frame());
        try t.expectEqual(403, got.status);
        try t.expectEqualStrings(why, got.body);
    }
    const null_origin = try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host});
    const asked = [_][3][]const u8{
        .{ "GET", "api/info", "" },          .{ "GET", "api/memory", "" },
        .{ "GET", "api/files?path=a", "" },  .{ "GET", "api/data/k", "" },
        .{ "PUT", "api/data/k", "1" },       .{ "DELETE", "api/data/k", "" },
        .{ "POST", "api/act", "{}" },        .{ "GET", "api/act/3", "" },
        .{ "POST", "api/run", "{}" },        .{ "GET", "api/run/3", "" },
    };
    for (asked) |q| {
        const got = try send(a, f.s.port, q[0], try f.appPath("notes", version, q[1]), null_origin, q[2]);
        try t.expectEqual(403, got.status);
        try t.expectEqualStrings("{\"error\":\"" ++ why ++ "\"}", got.body);
        // (its script can read why)
        try expectHas(got.head, "access-control-allow-origin: null");
        try expectHas(got.head, "content-type: application/json");
    }
    try t.expectEqual(calls, fh.api_calls);
    try t.expectEqual(opened, fh.opened);
}

/// The whole app is served, and its API asks the host.
fn expectServed(f: *Fix, fh: *FakeHost, version: []const u8) !void {
    const calls = fh.api_calls;
    try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", version, ""), try f.frame())).status);
    try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", version, "js/app.js"), f.host)).status);
    try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath("notes", version, "api/info"), f.host)).status);
    try t.expectEqual(calls + 1, fh.api_calls);
}

test "app_changed_outside_none_of_its_files_and_none_of_its_calls_answered" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const d = f.tmp.dir;
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    const ini = try d.readFileAlloc(t.io, "apps/notes/app.ini", a, .unlimited);
    const js = try d.readFileAlloc(t.io, "apps/notes/js/app.js", a, .unlimited);
    try expectServed(&f, &fh, "1");
    // a file that isn't in the list is not there, changed or not
    try t.expectEqual(404, (try get(a, f.s.port, try f.appPath("notes", "1", "js/none.js"), f.host)).status);
    try t.expectEqual(404, (try get(a, f.s.port, try f.appPath("notes", "1", "data/k.json"), f.host)).status);

    // a file changed: neither it nor another one, nor the API
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = "console.log('changed by a command')" });
    try expectChanged(&f, &fh, "1");
    // undone byte for byte: served again
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = js });
    try expectServed(&f, &fh, "1");

    // a file added
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/new.js", .data = "console.log('added by a command')" });
    try expectChanged(&f, &fh, "1");
    try d.deleteFile(t.io, "apps/notes/js/new.js");
    try expectServed(&f, &fh, "1");

    // a file removed
    try d.deleteFile(t.io, "apps/notes/js/app.js");
    try expectChanged(&f, &fh, "1");
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = js });
    try expectServed(&f, &fh, "1");

    // app.ini changed, to read or do more, or to be nothing
    for ([_][]const u8{
        "[app]\nname = notes\ntitle = My <Notes>\nreads = memory\n",
        "[app]\nname = notes\ntitle = My <Notes>\nreads = files\nfiles = *\n",
        "[app]\nname = notes\ntitle = My <Notes>\nacts = shell\n",
        "[app]\nname = notes\ntitle = My <Notes>\nto = other\n",
        "",
    }) |other| {
        try d.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = other });
        try expectChanged(&f, &fh, "1");
    }
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = ini });
    try expectServed(&f, &fh, "1");

    // its data is its own: no change of the app
    try d.createDirPath(t.io, "apps/notes/data");
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/data/k.json", .data = "1" });
    try expectServed(&f, &fh, "1");

    // changed and approved again: a new version under a new address; the
    // old one is an old link, for its files and its API
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = "console.log('changed by a command')" });
    try expectChanged(&f, &fh, "1");
    try t.expectEqual(2, try apps.approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 2));
    try expectServed(&f, &fh, "2");
    for ([_][]const u8{ "", "js/app.js", "api/info" }) |rel| {
        const got = try get(a, f.s.port, try f.appPath("notes", "1", rel), try f.frame());
        try t.expectEqual(404, got.status);
        try t.expectEqualStrings(old_link, got.body);
    }
    // the folder gone altogether
    try d.deleteTree(t.io, "apps/notes");
    try expectChanged(&f, &fh, "2");

    // a built-in app and its API are as before
    try t.expectEqual(200, (try get(a, f.s.port, try f.appPath("log", "0.3.0", ""), try f.frame())).status);
    try t.expectEqual(200, (try get(a, f.s.port, try f.appPath("log", "0.3.0", "api/info"), f.host)).status);
}

/// A page of harness's own that says `text` itself, under `heading`, and
/// holds no frame: an app's frame may show no refusal (its policy).
fn expectSaid(got: Got, status: u16, heading: []const u8, text: []const u8) !void {
    try t.expectEqual(status, got.status);
    try expectHas(got.body, heading);
    try expectHas(got.body, text);
    try expectHas(got.head, note_csp);
    try t.expect(std.mem.indexOf(u8, got.body, "<iframe") == null);
}

test "an_app_that_is_refused_is_said_on_harnesss_own_page_and_in_no_frame" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const d = f.tmp.dir;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const shell_page = try f.shellPath("notes");
    const apps_link = try std.fmt.allocPrint(a, "<a href=\"/s/{s}/\">Apps</a>", .{&f.s.shell_token});
    const why = "<main><p>This app's files changed outside harness; /app approve notes serves it again.</p></main>";
    // as approved: in its frame, by the name of its manifest
    try expectHas((try get(a, f.s.port, shell_page, f.host)).body, "/?in=page&amp;view=\" title=\"My &lt;Notes&gt;\"></iframe>");
    try expectHas((try get(a, f.s.port, try f.shellPath(""), f.host)).body, "<li><a href=\"notes\"><span>My &lt;Notes&gt;</span><small>v1</small></a></li>");
    // two rows of one title have the app's name beside it, a built-in's too
    for ([_][2][]const u8{ .{ "my-inbox", "inbox" }, .{ "other", "My <Notes>" } }) |x| {
        const at = try std.fmt.allocPrint(a, "apps/{s}", .{x[0]});
        try d.createDirPath(t.io, at);
        try d.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/app.ini", .{at}), .data = try std.fmt.allocPrint(a, "[app]\nname = {s}\ntitle = {s}\n", .{ x[0], x[1] }) });
        try d.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/index.html", .{at}), .data = "<!doctype html>" });
        _ = try apps.approve(t.io, a, f.apps_dir, f.state_dir, x[0], "owner", 1);
    }
    const twins = (try get(a, f.s.port, try f.shellPath(""), f.host)).body;
    for ([_][]const u8{
        "<span>Inbox</span><small>Built in · inbox</small>",
        "<span>inbox</span><small>v1 · my-inbox</small>",
        "<span>My &lt;Notes&gt;</span><small>v1 · notes</small>",
        "<span>My &lt;Notes&gt;</span><small>v1 · other</small>",
        "<span>Log</span><small>Built in</small>",
    }) |row| try expectHas(twins, row);
    for ([_][]const u8{ "my-inbox", "other" }) |x| try t.expect(try apps.remove(t.io, a, f.apps_dir, f.state_dir, x));
    // the built-ins first, then by the title each row shows, numbers by value; not by the names, which it doesn't show
    for ([_][2][]const u8{ .{ "alpha", "App 10" }, .{ "mike", "App 2" }, .{ "zulu", "app 1" }, .{ "aardvark", "Zebra" } }) |x| {
        const at = try std.fmt.allocPrint(a, "apps/{s}", .{x[0]});
        try d.createDirPath(t.io, at);
        try d.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/app.ini", .{at}), .data = try std.fmt.allocPrint(a, "[app]\nname = {s}\ntitle = {s}\n", .{ x[0], x[1] }) });
        try d.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/index.html", .{at}), .data = "<!doctype html>" });
        _ = try apps.approve(t.io, a, f.apps_dir, f.state_dir, x[0], "owner", 1);
    }
    var listed = (try get(a, f.s.port, try f.shellPath(""), f.host)).body;
    for ([_][]const u8{ "<span>Inbox</span>", "<span>Log</span>", "<span>Files</span>", "<span>app 1</span>", "<span>App 2</span>", "<span>App 10</span>", "<span>My &lt;Notes&gt;</span>", "<span>Zebra</span>" }) |x| {
        try expectHas(listed, x);
        listed = listed[std.mem.indexOf(u8, listed, x).?..];
    }
    for ([_][]const u8{ "alpha", "mike", "zulu", "aardvark" }) |x| try t.expect(try apps.remove(t.io, a, f.apps_dir, f.state_dir, x));

    // changed after its approval, its manifest too, or gone but for the
    // approval: said by its own name (its title is part of what changed),
    // and on the page of apps no link
    const ini = try d.readFileAlloc(t.io, "apps/notes/app.ini", a, .unlimited);
    const js = try d.readFileAlloc(t.io, "apps/notes/js/app.js", a, .unlimited);
    for ([_][2][]const u8{
        .{ "apps/notes/js/app.js", "console.log('changed by a command')" },
        .{ "apps/notes/app.ini", "[app]\nname = notes\ntitle = Bank\nreads = memory\n" },
        .{ "apps/notes/app.ini", "" },
        .{ "", "" },
    }) |change| {
        if (change[0].len > 0) try d.writeFile(t.io, .{ .sub_path = change[0], .data = change[1] }) else try d.rename("apps/notes", d, "away", t.io);
        const said = try get(a, f.s.port, shell_page, f.host);
        try expectSaid(said, 403, try std.fmt.allocPrint(a, "{s}<h1>notes</h1>", .{apps_link}), why);
        try expectHas(said.body, "<title>notes · Gweyn Harness</title>");
        try expectSaid(try get(a, f.s.port, "/desk/apps/notes", with), 403, "<a href=\"/desk\">Desk</a><h1>notes</h1>", why);
        const home = try get(a, f.s.port, try f.shellPath(""), f.host);
        try t.expectEqual(200, home.status);
        try expectHas(home.body, "<li class=\"changed\"><span>notes</span><small>changed</small><p>This app's files changed outside harness; /app approve notes serves it again.</p></li>");
        try t.expect(std.mem.indexOf(u8, home.body, "href=\"notes\"") == null);
        try t.expect(std.mem.indexOf(u8, home.body, "Bank") == null);
        // the frame's own request is asked again, and refused as before
        const framed = try get(a, f.s.port, try f.appPath("notes", "1", ""), try f.frame());
        try t.expectEqual(403, framed.status);
        try t.expectEqualStrings(try changedSays(a, "notes"), framed.body);
        try expectHas(framed.head, "content-security-policy: default-src 'none'; frame-ancestors 'none'");
        if (change[0].len == 0) try d.rename("away", d, "apps/notes", t.io);
        try d.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = ini });
        try d.writeFile(t.io, .{ .sub_path = "apps/notes/js/app.js", .data = js });
        try t.expectEqual(200, (try get(a, f.s.port, shell_page, f.host)).status);
        try t.expectEqual(200, (try get(a, f.s.port, "/desk/apps/notes", with)).status);
    }

    // never approved: a folder by hand is no app of harness's
    try d.createDirPath(t.io, "apps/hand/js");
    try d.writeFile(t.io, .{ .sub_path = "apps/hand/app.ini", .data = "[app]\nname = hand\n" });
    try d.writeFile(t.io, .{ .sub_path = "apps/hand/index.html", .data = "<!doctype html>by hand" });
    try expectSaid(try get(a, f.s.port, try f.shellPath("hand"), f.host), 404, "<h1>No such app</h1>", "<main><p>No app by that name; the page of apps lists them.</p></main>");
    try expectSaid(try get(a, f.s.port, "/desk/apps/hand", with), 404, "<h1>No such app</h1>", "No app by that name.");
    try t.expect(std.mem.indexOf(u8, (try get(a, f.s.port, try f.shellPath(""), f.host)).body, "hand") == null);

    // an address of an earlier start
    try expectSaid(try get(a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/notes", f.host), 404, "<h1>Old link</h1>", old_link);

    // taken away
    _ = try apps.remove(t.io, a, f.apps_dir, f.state_dir, "notes");
    try expectSaid(try get(a, f.s.port, shell_page, f.host), 404, "<h1>No such app</h1>", "No app by that name");
    try expectSaid(try get(a, f.s.port, "/desk/apps/notes", with), 404, "<h1>No such app</h1>", "No app by that name");
}

test "app_changed_outside_is_logged_once_a_minute_for_each_app" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const d = f.tmp.dir;
    try d.createDirPath(t.io, "apps/other");
    try d.writeFile(t.io, .{ .sub_path = "apps/other/app.ini", .data = "[app]\nname = other\n" });
    try d.writeFile(t.io, .{ .sub_path = "apps/other/index.html", .data = "<p>other</p>" });
    _ = try apps.approve(t.io, a, f.apps_dir, f.state_dir, "other", "owner", 1);
    const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(f.apps_dir).?, "log" });
    var log = try log_mod.Log.open(t.allocator, t.io, path);
    defer log.close();
    f.s.stop();
    var fh: FakeHost = .{};
    f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0", .host = fh.host(), .log = &log });
    f.host = try std.fmt.allocPrint(a, "Host: 127.0.0.1:{d}\r\n", .{f.s.port});
    try d.writeFile(t.io, .{ .sub_path = "apps/notes/index.html", .data = "<p>changed</p>" });
    try d.writeFile(t.io, .{ .sub_path = "apps/other/index.html", .data = "<p>changed</p>" });
    for (0..8) |_| {
        try t.expectEqual(403, (try get(a, f.s.port, try f.appPath("notes", "1", ""), try f.frame())).status);
        try t.expectEqual(403, (try get(a, f.s.port, try f.appPath("notes", "1", "api/info"), f.host)).status);
        try t.expectEqual(403, (try get(a, f.s.port, try f.appPath("other", "1", "index.html"), try f.frame())).status);
    }
    const lines = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    try t.expectEqual(2, std.mem.count(u8, lines, "changed outside harness"));
    try t.expectEqual(1, std.mem.count(u8, lines, "\"changed outside harness\",\"name\":\"notes\""));
    try t.expectEqual(1, std.mem.count(u8, lines, "\"changed outside harness\",\"name\":\"other\""));
}

test "builtin_apps_from_the_binary" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    for (builtins) |b| {
        const page = try get(f.a, f.s.port, try f.appPath(b.name, "0.3.0", ""), try f.frame());
        try t.expectEqual(200, page.status);
        try expectHas(page.body, "<script src=\"bidi.js\"></script>");
        try expectHas(page.body, "<script src=\"app.js\"></script>");
        try t.expect(std.mem.indexOf(u8, page.body, "<script>") == null);
        try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath(b.name, "0.3.0", "app.js"), f.host)).status);
        try t.expectEqual(200, (try get(f.a, f.s.port, try f.appPath(b.name, "0.3.0", "style.css"), f.host)).status);
        // with no host, their API is not on
        try t.expectEqual(404, (try get(f.a, f.s.port, try f.appPath(b.name, "0.3.0", "api/info"), f.host)).status);
    }
}

// What must not come undone in the built-in apps' pages. (How it comes out,
// which rule wins and what a page draws, is checked by tools/test-app-pages.mjs.)
test "the_built_in_apps_say_what_failed_in_its_colour_and_what_hides_text_as_its_code" {
    for (builtins) |b| {
        const css = b.file("style.css").?;
        // a changed log, or a check that was not made, is not in the grey of one that is as it was
        try expectHas(css, "#verified.bad { color: var(--bad); }");
        try expectHas(css, "ul.lines li.bad > .what { color: var(--bad); }");
        try expectHas(css, "ul.lines .whole { white-space: pre-line; }");
        // a character that hides or reorders text looks as on the review page; code has no ligatures
        try expectHas(css, ".spelled { color: var(--bad); box-shadow: inset 0 0 0 1px currentColor; padding: 0 3px; margin: 0 1px; }");
        try expectHas(css, "code, pre, pre.body, pre.draft, .text, .what { font-variant-ligatures: none; }");
        const js = b.file("app.js").?;
        if (std.mem.eql(u8, b.name, "files")) {
            // names, the trail and the text go through it; the path that is asked for does not
            try expectHas(js, "put(el(\"span\", \"name\"), e.name)");
            try expectHas(js, "put(el(\"span\", \"here\"), label)");
            try expectHas(js, "put(el(\"span\"), line)");
            try expectHas(js, "fetch(base + \"api/files?path=\" + encodeURIComponent(path), { signal: stop.signal })");
            try expectHas(js, "c.setAttribute(\"data-is\", hidden);");
            try expectHas(js, "(refusal.gone && !shut ? \" Trying again…\" : \"\")");
        } else if (std.mem.eql(u8, b.name, "log")) {
            try expectHas(js, "\"The newest \" + RUNS + \" runs\"");
            try expectHas(js, "\", no match\"");
            try expectHas(js, "because(\"The lines didn't load\", trouble.lines)");
            try expectHas(b.file("index.html").?, "id=\"going\" hidden>Running</span>");
        } else if (std.mem.eql(u8, b.name, "inbox")) {
            try expectHas(js, "\" isn't in the Inbox.\"");
            try expectHas(js, "because(\"The items didn't load\"");
            // a row that says the same is kept, with a selection in it
            try expectHas(js, "return was && was.said === said ? was : fresh(it, said);");
            // what waits says first what it asks
            try expectHas(js, "if (!waiting) li.append(m);");
        }
    }
}

test "a_text_from_right_to_left_is_laid_out_by_one_helper_on_every_page" {
    const js: []const u8 = bidi_js;
    // the desk's modules import it, the other pages load it before what uses it
    try t.expectEqualStrings(js, deskFile("bidi.js").?);
    try expectHas(deskFile("desk.js").?, "import \"/desk/static/bidi.js\";");
    try expectHas(deskFile("float.js").?, "import \"/desk/static/bidi.js\";");
    for (builtins) |b| {
        const page = b.file("index.html").?;
        try t.expect(std.mem.indexOf(u8, page, "<script src=\"bidi.js\"></script>").? < std.mem.indexOf(u8, page, "<script src=\"app.js\"></script>").?);
        try t.expectEqualStrings(js, b.file("bidi.js").?);
    }
    // what it takes for a tool's call is what `askshow` writes over one
    var buf: [200]u8 = undefined;
    try expectHas(js, try std.fmt.bufPrint(&buf, "(?:{s}|{s}|{s}|{s}) \\(/", .{ askshow.inWords(.shell), askshow.inWords(.mcp), askshow.inWords(.money), askshow.inWords(.own) }));
    // no markup is parsed, and no character is added to a text on the page
    for ([_][]const u8{ "innerHTML", "outerHTML", "insertAdjacentHTML", "createContextualFragment", "DOMParser", "document.write" }) |way|
        try t.expect(std.mem.indexOf(u8, js, way) == null);
    // the fields that take prose go by their own first letter
    for ([_][]const u8{ "msg", "whoName", "whoAddress", "whoWords" }) |id| {
        const at = std.mem.indexOf(u8, deskFile("index.html").?, try std.fmt.bufPrint(&buf, " id=\"{s}\"", .{id})).?;
        const end = std.mem.indexOfScalarPos(u8, deskFile("index.html").?, at, '>').?;
        try expectHas(deskFile("index.html").?[at..end], " dir=\"auto\"");
    }
}

test "what_comes_from_outside_is_spelled_out_in_the_log_the_inbox_and_needs_you" {
    // one set of characters: the Files app's line, as it stands there
    const files_js: []const u8 = @embedFile("apps/files/app.js");
    const from = std.mem.indexOf(u8, files_js, "  var HIDDEN = ").?;
    const hidden = files_js[from..std.mem.indexOfScalarPos(u8, files_js, from, '\n').?];
    const log_js = @embedFile("apps/log/app.js");
    const inbox_js = @embedFile("apps/inbox/app.js");
    for ([_][]const u8{ log_js, inbox_js, shell_js }) |js| try expectHas(js, hidden);
    // the Log: what a line says, its second row, a run's name in the list and over its lines
    try expectHas(log_js, "say(el(\"div\", \"what\"), d.what, l.arg == null && l.output == null ? \"\" : \"code\", d.of)");
    try expectHas(log_js, "say(el(\"div\", \"meta\"), d.meta, \"label\", d.names)");
    try expectHas(log_js, "put(el(\"span\", \"name\"), titled(r) || \"Run \" + r.rid)");
    // harness's own lines behind a message, `after`: said to be harness's, in a paragraph of their own once it is opened
    try expectHas(log_js, "      own = take(\"after\");\n      if (!of) {\n        of = own;\n        own = \"\";\n");
    try expectHas(log_js, "    if (own) add(\"added by harness: \" + own, true, BELOW);\n");
    try expectHas(log_js, "      m.what.classList.toggle(\"clamp\", !all);\n      m.what.classList.toggle(\"whole\", all);\n");
    try expectHas(log_js, "say(title, \"Run \" + rid + (label ? \": \" + label : \"\"), \"label\", [named(of.label, of.by)]);");
    // (in quotation marks where it is the words of the owner's own message)
    try expectHas(log_js, "    var name = named(r.label, r.by);\n    return name && r.said === true ? \"“\" + name + \"”\" : name;\n");
    // an item's words carry the codes already: every one of them is marked
    for ([_][]const u8{ inbox_js, shell_js }) |js| {
        try expectHas(js, ".split(/(\\\\[ux]\\{[0-9A-Fa-f]+\\})/)");
        try expectHas(js, "paths(mark(el(\"div\", \"title\"), words(both[0]) ||");
        try expectHas(js, "\n  var paths = bidi.paths;\n");
    }
    // one rule for all of harness's pages, in the file they share
    // (the room a title's path has to break is an empty element, no letter)
    try expectHas(bidi_js, "if (i) e.insertBefore(document.createElement(\"wbr\"), n);");
    // a link's site stays beside its link in a line from the right, and a line of links alone runs as its first link does
    try expectHas(bidi_js, "l = l.split(SITE).join(own === \"rtl\" ? \"\\u05d0\" : \"x\");");
    try expectHas(bidi_js, "if (n.tagName === \"A\") site = kind === \"x\" ? \"x\" : JOINS.test(s.slice(-80)) ? \"\\u05d0\" : SITE;");
    try expectHas(bidi_js, "if (way(got.plain.slice(from, to))) return;");
    // a done task's "[x]" is a mark, no letter of its line: it says nothing of the line's direction, and stays in one piece
    try expectHas(bidi_js, "var way = function (l) { return side(l.replace(DONE, \"\")); };");
    try expectHas(bidi_js, "if (n) out.push([at + n - 3, at + n, \"ltr\"]);");
    // of two marks at one place the outer opens first and closes last
    try expectHas(bidi_js, "|| (x[1] ? y[3] - x[3] : x[3] - y[3]); });");
    try expectHas(bidi_js, "list[i].node.style.unicodeBidi = \"normal\";");
    // a command reads as it will run: an option is never parted at its dashes, by elements
    // alone; the text before and after it is no part of its box
    try expectHas(bidi_js, "var OPTION = /(^|[^\\w-])([`\"'(\\[{<“‘«（「『【《]{0,3}(--?)(?:[\\ud800-\\udbff][\\udc00-\\udfff]|[^\\s-])(?:[\\w\\u00c0-\\u0dff-]|\\.(?=\\w))*(?:[=:][\"'`]?(?:[\\w.:%+@*~^$#-]|,(?=\\w)){1,16}[\"'`]?(?![\\w=&/.:%+@*~^$#-]))?[`\"')\\]}>”’».,:;!?…=/。，、；：？！）」』】》]{0,3}|--$)/g;");
    try expectHas(bidi_js, "e.insertBefore(document.createTextNode(s.slice(from, to - m[2].length)), n);");
    try expectHas(bidi_js, "var DASHES = /(\\B--?(?:[\\ud800-\\udbff][\\udc00-\\udfff]|[^\\s-])|\\B--$)/;");
    try expectHas(bidi_js, "if (t) option.append(j % 2 ? piece(\"dash\", t) : document.createTextNode(t));");
    for ([_]struct { []const u8, []const u8 }{ .{ shell_css, "\n#bar " }, .{ builtins[0].file("style.css").?, "\n" } }) |x| {
        var buf: [96]u8 = undefined;
        try expectHas(x[0], try std.fmt.bufPrint(&buf, "{s}.opt {{ display: inline-block; max-width: 100%; }}", .{x[1]}));
        try expectHas(x[0], try std.fmt.bufPrint(&buf, "{s}.dash {{ white-space: nowrap; }}", .{x[1]}));
    }
    try expectHas(inbox_js, "var pre = bidi.text(paths(mark(el(\"pre\", cls), value), true), under);");
    try expectHas(shell_js, "text.append(bidi.text(paths(mark(el(\"div\", x[0]), x[1]), true), x[2]));");
    try expectHas(shell_js, "JSON.stringify({ id: b.id, created: b.created, key: key, text: text })");
    try expectHas(shell_js, "var btn = bidi.apart(mark(el(\"button\"), c.label));");
    // no answer is filled, 12 px part them, and an input method's Enter sends nothing
    try t.expect(std.mem.indexOf(u8, shell_css, "button.first") == null);
    try t.expect(std.mem.indexOf(u8, shell_js, "\"first\"") == null);
    try expectHas(shell_css, "#bar .choices { display: flex; flex-wrap: wrap; gap: 12px;");
    try expectHas(shell_css, "#bar .choices > button + .answer { margin-top: -6px; }");
    try expectHas(shell_js, "if (e.key === \"Enter\" && !e.isComposing && e.keyCode !== 229) sendText(e);");
    try expectHas(shell_css, "\n.spelled { color: var(--bad); box-shadow: inset 0 0 0 1px currentColor; padding: 0 3px; margin: 0 1px; }");
    try expectHas(shell_css, "#bar .choices button .spelled { color: inherit; }");
    // the item a link asks for: one taller than the window from its start
    try expectHas(inbox_js, "li.scrollIntoView({ block: li.offsetHeight > win.innerHeight ? \"start\" : \"center\" });");
    for (builtins) |b| try expectHas(b.file("style.css").?, "scroll-margin: 12px 0; }");
}

test "the_log_and_the_inbox_part_no_fact_and_the_log_counts_only_lines_it_has_read" {
    const log_js: []const u8 = @embedFile("apps/log/app.js");
    const inbox_js: []const u8 = @embedFile("apps/inbox/app.js");
    for ([_][]const u8{ log_js, inbox_js }) |js| {
        // a date is one piece; its year stands where the day is of another one and more than 180 days away
        try expectHas(js, "var TIE = \"\\u00a0\";");
        try expectHas(js, "concat(away > 180 && year !== local(now).getUTCFullYear() ? year : [], clock");
        try expectHas(js, ".join(TIE);");
    }
    try expectHas(inbox_js, "\"asked \" + it.count + TIE + \"times\"");
    try expectHas(log_js, "l.steps + TIE + (l.steps === 1 ? \"step\" : \"steps\")");
    try expectHas(log_js, "r.steps + TIE + (r.steps === 1 ? \"step\" : \"steps\")");
    try expectHas(log_js, "[\"Run\" + TIE + r.rid, ");
    // while no line was ever read, the line over them says why, never a count
    try expectHas(log_js, "var none = !run && !loaded;");
    try expectHas(log_js, "none ? \"\" : counted);");
    try t.expectEqual(1, std.mem.count(u8, log_js, "say(state, "));
    try t.expect(std.mem.indexOf(u8, log_js, "put(state, ") == null);
    try t.expect(std.mem.indexOf(u8, log_js, "state.textContent = ") == null);
    // the filter is drawn once the runs have answered, and stays where it is
    try expectHas(@embedFile("apps/log/index.html"), "<div id=\"linesPart\" hidden>");
    try expectHas(log_js, "$(\"linesPart\").hidden = false;");
    const css = builtins[0].file("style.css").?;
    try expectHas(css, "\n.fold + #linesPart > .row { margin-top: 12px; }");
    try expectHas(css, "\n.meta { color: var(--muted); font-size: 13px; font-variant-numeric: tabular-nums;");
    // the mark of an item stands in the page's edge, its words in the column
    try expectHas(css, "ul.list li.urgent::before { content: \"\"; position: absolute; top: 0; bottom: 0; left: -12px; width: 2px;");
    // the first line stands as high on every page of an app
    try expectHas(css, "min-height: 44px; margin: -12px 0 4px -8px; }");
    // and every row of the trail begins in the column
    try expectHas(css, "max-width: calc(100% + 8px); margin-right: -8px; }\n#crumbs .sep { flex: none; padding: 13px 0 13px 8px; pointer-events: none;");
    try expectHas(shell_css, "\nmain ul { list-style: none; margin: -12px -6px 0;");
}

test "the_header_of_the_app_pages_has_its_words_on_one_line_and_a_link_is_drawn_as_one" {
    try expectHas(shell_css, "\nheader a { flex: none; display: inline-flex; align-items: center; justify-content: center; min-width: 44px; min-height: 44px; margin: 0 -8px; padding: 0 8px calc(1px + var(--under, 0px));");
    try expectHas(shell_css, "min-width: 132px; min-height: 44px; padding: 0 8px 1px;");
    try expectHas(shell_css, "\nheader .lost.in, header .newer.in .said { padding-bottom: 1px; }");
    try expectHas(shell_css, "\nheader .live:not(.two) { text-decoration: none; background: linear-gradient(currentColor, currentColor)");
    // the system's contrast theme draws no gradient and no shadow: there it is a text's own line, and an edge
    const contrast = std.mem.indexOf(u8, shell_css, "@media (forced-colors: active) {").?;
    try expectHas(shell_css[contrast..], "\n  header .live:not(.two) { text-decoration: underline; background: none; }");
    try expectHas(shell_css[contrast..], "\n  #bar .item.urgent { border-left: 4px solid Highlight; padding-left: 13px; }");
    try expectHas(shell_css[contrast..], "\n  #bar.more::after { box-sizing: border-box; border-bottom: 2px dashed; }");
    try expectHas(shell_css[contrast..], "header .needs .count { outline: 1px solid currentColor;");
    // a name in several rows: they begin under its first letter, and "Desk" stands on the first (the "/" beside them: in the first row, it had a long first word go under it)
    for ([_][]const u8{ shell_css, note_style }) |css| {
        try expectHas(css, "a + h1 { --hang: calc(");
        try expectHas(css, "position: relative; padding-left: var(--hang); }");
        try expectHas(css, "a + h1::before { content: \"/\"; position: absolute; top: 0; left: 0;");
    }
    try expectHas(shell_js, "header.style.setProperty(\"--under\", (under > 1 ? under : 0) + \"px\");");
    // as wide as the window, the list has no edge of its own
    try expectHas(shell_css, "@media (max-width: 460px) {\n  #bar, .over > .took { border-left: 0; }");
    try expectHas(shell_css, "main li a:hover { background: var(--hover); color: var(--link-hi); }");
    // signed out, the floating window's line opens the desk as in a live session
    try expectHas(deskFile("float.js").?, "sayLine(line, text, st === \"live\" || S.out);");
}

test "the_built_in_apps_say_an_error_ask_again_and_keep_their_marks_under_the_systems_contrast_theme" {
    const files_js: []const u8 = @embedFile("apps/files/app.js");
    const inbox_js: []const u8 = @embedFile("apps/inbox/app.js");
    // an error of harness's own is asked again, as no answer is; the first opening names the folder
    try expectHas(files_js, "e.gone = r.ok || r.status >= 500;");
    // an empty line is there in a copy too
    try expectHas(files_js, "if (!line) words.append(el(\"br\"));");
    // links aren't followed, and that they are there is said
    try expectHas(files_js, "if (data.links) facts.push(count(data.links, \"link\", \"links\") + \", not shown\");");
    // a picture's clear parts stand on two greys, in every theme
    try expectHas(@embedFile("apps/common/style.css"), "repeating-conic-gradient(#A6A6A6 0 25%, #616161 0 50%)");
    try expectHas(files_js, "what: from === null && !path ? \"The folder didn't load\" : \"Not shown\", why: e.message");
    // while nothing has been read yet the Inbox says what went wrong itself
    try expectHas(inbox_js, "if (e.gone && shown !== null) {");
    // and so does the Log, in one sentence for its two lists; no answer is said in harness's words, not the browser's
    try expectHas(@embedFile("apps/log/app.js"), "runsLine = because(\"The log didn't load\", trouble.away) + again;");
    for ([_][]const u8{ files_js, inbox_js, @embedFile("apps/log/app.js") }) |js| try expectHas(js, "\"harness isn't answering.\"");
    for (builtins) |b| {
        const css = b.file("style.css").?;
        const contrast = std.mem.indexOf(u8, css, "@media (forced-colors: active) {").?;
        const last = std.mem.lastIndexOf(u8, css, "@media").?;
        try t.expect(contrast < last);
        try t.expect(std.mem.startsWith(u8, css[last..], "@media (prefers-reduced-motion: reduce) {"));
        // the open run, an item the link asked for, an urgent one, the line between rows, a button's edge and ring
        try expectHas(css[contrast..last], "button.open[aria-current=\"true\"] { border-left: 4px solid Highlight;");
        try expectHas(css[contrast..last], "ul.list li.urgent::before { width: 4px; background: Highlight; }");
        try expectHas(css[contrast..last], "ul.list li.wanted::before { top: 4px; bottom: 4px; width: 10px; border: 4px solid Highlight; border-right: 0; background: none; }");
        try expectHas(css[contrast..last], "ul.rows li + li::before { height: 0; border-top: 1px solid; }");
        try expectHas(css[contrast..last], "button.btn { clip-path: none; border: 1px solid ButtonText; }");
        try expectHas(css[contrast..last], "button.btn:focus-visible { outline: 2px solid Highlight;");
    }
}

test "needs_you_keeps_the_box_under_the_pointer_and_the_header_says_a_live_session" {
    // an item that closes while the mouse or the pen rests on its answers
    // stays, its answers off, until the pointer has left it
    try expectHas(shell_js, "pointerAt = e.pointerType === \"mouse\" || e.pointerType === \"pen\" ? [e.clientX, e.clientY] : null;");
    // a closed item stays under the pointer, not only its buttons
    try expectHas(shell_js, "(hit.closest(\"button, input\") || hit.closest(\".item.gone\") || waiting(hit));");
    // (the item whose text is being read, too: any word of it is what the owner is on)
    try expectHas(shell_js, "if (!b.read && !b.gone && b.box.contains(e)) of = b.box;");
    try expectHas(shell_js, "var unseen = a && a.matches(\".item\") && !a.matches(\":focus-visible\");");
    try expectHas(shell_js, "if (!held && b.row.contains(under())) rested = b;");
    try expectHas(shell_js, "if (held || rested === b) return keep(");
    // the same item is the same number and the same time: another one under it is new, and held as any new one
    try expectHas(shell_js, "return \"i\" + it.id + (it.created ? \" \" + it.created : \"\");");
    // the fade adds nothing to the height "more below" is measured by: 10 px of gap and its own 40 taken back, no more
    try expectHas(shell_css, "position: sticky; bottom: -12px; height: 40px; margin: -50px -12px 0;");
    // it says how it closed as harness recorded it, for that very item, and
    // else only that it is closed; so also when an answer from here that had
    // no reply may have been the one
    try expectHas(shell_js, "return x.id === b.id && x.created === b.created;");
    try expectHas(shell_js, "if (!c) return \"It is closed.\";");
    try expectHas(shell_js, "c.said !== \"Answered elsewhere.\" ? c.said : b.unsure ? \"It is closed.\" : b.sent ? \"Answered.\" : c.said");
    // (an answer that was on its way as the page was left: kept with its words, never sent again)
    try expectHas(shell_js, "said: \"\", sent: b.busy || b.sent });");
    try expectHas(shell_js, "if (w.sent) b.sent = true;");
    // what takes its place is held for the half second, as after any box that goes
    try expectHas(shell_js, "if (boxes[b.key] !== b || b.box.contains(document.activeElement)) return;");
    try expectHas(shell_js, "    tally();\n    settle();\n    fade();");
    // the page moves the focus in one place alone: it scrolls only to a focus that shows its ring, and holds what that moved
    // (the second puts it back where it was when the app took it: in the event, and once more when it has moved)
    try t.expectEqual(2, std.mem.count(u8, shell_js, ".focus("));
    // with the list open the keyboard is the app's only by a press on it or by Tab: else it is hidden until the list closes
    try expectHas(shell_js, "if (bar.hidden || given || !app || document.activeElement !== app) return;\n    if (over || Date.now() - tabbed < 500) return give();\n    if (!wheeling) hide();");
    try expectHas(shell_js, "to.blur();\n      to.focus({ preventScroll: true });");
    try expectHas(shell_js, "back();\n    setTimeout(back, 0);");
    try expectHas(shell_js, "entered();\n      setTimeout(entered, 0);");
    try expectHas(shell_js, "watch = setInterval(entered, 250);");
    // the layer over the app opens for the mouse alone, and never while a field of the list has the focus
    try expectHas(shell_js, "if (over || inField() || e.pointerType === \"touch\") return;");
    try expectHas(shell_js, "if (inField()) over = false;");
    try expectHas(shell_js, "app.after(layer);");
    try expectHas(shell_css, ".layer { position: absolute; }\n.layer.open { pointer-events: none; }");
    try expectHas(shell_css, "main.review { position: relative;");
    // the pages' text starts where the header's does, 16 px from the edge, the built-in apps' too
    try expectHas(shell_css, "main { flex: 1; min-height: 0; overflow: auto; padding: 16px; }");
    try expectHas(@embedFile("apps/common/style.css"), "body { margin: 0; padding: 16px 16px 28px; max-width: 1132px;");
    try expectHas(shell_js, "e.focus({ preventScroll: true });");
    try expectHas(shell_js, "if (still || !list.contains(e) || !e.matches(\":focus-visible\")) return;");
    try expectHas(shell_js, "e.scrollIntoView({ block: \"nearest\" });");
    // the second press of a double click answers no item but the one the first was on, and puts no other away
    try expectHas(shell_js, "if (e.detail > 1 && first !== b.key) return true;");
    // a key held down presses once, the button that opens the list as well
    try expectHas(shell_js, "[bar, toggle].forEach(function (x) {");
    // a press counts from where it began, and is of the answer it began on
    try expectHas(shell_js, "if (!pressOf(e) || e.repeat || e.button || e.metaKey) return;");
    try expectHas(shell_js, "pressing[pressOf(e)] = begin(e);");
    try expectHas(shell_js, "var p = { at: Date.now(), on: \"\", from: e.target, hid: false, item: null };");
    try expectHas(shell_js, "if (pressing[k] === p) delete pressing[k];");
    try expectHas(shell_js, "return p.on !== b.key || p.at <= b.on || !e.currentTarget.contains(p.from);");
    try expectHas(shell_js, "if (b.busy || b.hold || tooSoon(Math.max(moved, own ? 0 : rolled.at, b.since), e)) return;");
    try expectHas(shell_js, "if (tooSoon(b.goneAt, e)) return;");
    // (let go over the app: the end isn't told; it holds up no key's press, and still counts for its own click)
    try expectHas(shell_js, "return e.detail > 0 || !p.over;");
    // one lost because the answers moved is told so, no other
    try expectHas(shell_js, "if (hit && !sent(b) && !away() && p.at - Math.max(moved, rolled.at, b.since) >= 500) p.item = b;");
    try expectHas(shell_js, "if (p.at < Math.max(moved, rolled.at) && b.said === was.said && !sent(b) && !away() && !bar.hidden) say(b, MOVED, false);");
    // what the browser scrolls by itself, to the caret or to what the Tab key comes to, is held as any other move; only
    // the field's own Enter isn't
    try expectHas(shell_js, "rolls(document.activeElement);\n    jumps += 1;\n    stood = places();");
    try expectHas(shell_js, "var it = rolled = { at: 0, to: to };\n    fromShown(function (at) {\n      it.at = at;\n    });\n    dim();");
    // every hold counts from the first frame that shows what it is for (a hidden window draws none), and anew where the
    // window was hidden before it was over
    try expectHas(shell_js, "set(Infinity);\n    unshown.push(set);\n    if (unshown.length === 1) requestAnimationFrame(function () {");
    try expectHas(shell_js, "if (!document.hidden) return;\n    if (young(moved)) settle(bar.hidden);\n    if (young(rolled.at)) rolls(rolled.to);");
    try expectHas(shell_js, "if (young(b.since)) pause(b);\n      if (young(b.goneAt)) goes(b);");
    try expectHas(shell_js, "if (young(old.since)) pause(b);\n        else b.since = old.since;");
    try t.expect(std.mem.indexOf(u8, shell_js, "moved = Date.now()") == null);
    try expectHas(shell_js, "if (!bar.hidden && (e.key === \"Tab\" || types)) shows();");
    try expectHas(shell_js, "document.addEventListener(\"beforeinput\", function () {\n    if (!bar.hidden) shows();");
    try expectHas(shell_js, "var own = e.currentTarget === b.input && rolled.to === b.input;");
    // (a place is the one on screen: zoomed into the page, a pan moves every row and none in the page; and what a script
    // gives the focus is gone to as well. The reader's own pan, pinch and scroll only change where the next step starts from)
    try expectHas(shell_js, "return { x: (q.left - v.offsetLeft) * v.scale, y: (q.top - v.offsetTop) * v.scale };");
    try expectHas(shell_js, "rows.push([b.row, seenAt(b.row)]);");
    try expectHas(shell_js, "return list.contains(x[0]) && shifted(seenAt(x[0]), x[1]);");
    try expectHas(shell_js, "document.addEventListener(\"focusin\", function () {\n    if (!bar.hidden && (!pressing.pointer || pressing.pointer.over)) twoFrames();\n  }, true);");
    try expectHas(shell_js, "if (!frames || !stood || !went(stood)) return;");
    // (what a new size of the window moved is held as well)
    try expectHas(shell_js, "if (stood && went(stood)) settle();\n      look();");
    try expectHas(shell_js, "if (!frames) stood = bar.hidden ? null : places();");
    try expectHas(shell_js, "function look() {\n    stands();");
    try expectHas(shell_js, "bar.addEventListener(\"animationend\", look);");
    try expectHas(shell_js, "b.on = Date.now();");
    try t.expectEqual(2, std.mem.count(u8, shell_js, "if (stray(e, b)) return;"));
    try expectHas(shell_js, "if (!stray(e, b)) putAway(b);");
    // the line that says harness isn't answering takes room at the list's foot, and moves nothing either
    try expectHas(shell_js, "setHidden(lost, !why);\n      fitLost();\n    });");
    // so do the other calls that can bring that room or take it: a session that begins or ends (by a read or by
    // its own time), the line of a new version, the page's fonts; only a new size of the window holds by its places
    try expectHas(shell_js, "settled(function () {\n          session(d.live, d.live ? offsetAt(d, d.live.until) : 0);\n          sync(");
    try expectHas(shell_js, "Array.isArray(d.closed) ? d.closed : []);\n          fitLost();\n        });");
    try expectHas(shell_js, "settled(function () {\n        session(null, 0);\n        fitLost();\n      });");
    try expectHas(shell_js, "settled(function () {\n        fitLive();\n        fitLost();\n      });");
    try expectHas(shell_js, "settled(fitLost);");
    // the header is fitted again when its height changes by itself: the reader's own spacing, a font that came late
    try expectHas(shell_js, "    fitName();\n    fitted = sized();");
    try expectHas(shell_js, "if (sized() !== fitted) fitLive();");
    // (where the height stays as it is, the way back's width tells it)
    try expectHas(shell_js, "if (way) sizes.observe(way);");
    try t.expectEqual(5, std.mem.count(u8, shell_js, "fitLost();"));
    // what is in view of the list ends at the strip that stands there, whichever of the two it is
    try expectHas(shell_js, "var line = strip();\n    if (line) foot = Math.min(foot, topOf(line));");
    try expectHas(shell_js, "return line && !line.hidden && !line.classList.contains(\"in\") ? line : null;");
    // whatever a read changes in the list holds the answers it moved: steady alone is for a box that goes, which holds them itself (drop)
    try t.expectEqual(2, std.mem.count(u8, shell_js, "steady(function () {"));
    // the words come with the shell's own inbox answer and lead to the desk
    try expectHas(shell_js, "session(d.live, d.live ? offsetAt(d, d.live.until) : 0);");
    try expectHas(shell_js, "live.setAttribute(\"href\", deskLink());");
    // the desk, or one of its conversations: the name the desk left in this tab, behind the "#" and escaped
    try expectHas(shell_js, "var CAME = \"desk.conv\";");
    try expectHas(shell_js, "if (conv && conv !== \"main\") return \"/desk#\" + encodeURIComponent(conv);");
    try expectHas(shell_js, "if (/^\\/desk(#|$)/.test(a.getAttribute(\"href\") || \"\")) a.setAttribute(\"href\", deskLink());");
    const desk_js = deskFile("desk.js").?;
    try expectHas(desk_js, "const CAME = \"desk.conv\";");
    try expectHas(desk_js, "function leaving() {\n  if (stale) return;\n  try { sessionStorage.setItem(CAME, S.conv); } catch (_) {}");
    try expectHas(shell_js, "var said = \"Live session: \" + app + until;");
    try expectHas(shell_js, "[\"live\", \"live brief\", \"live brief two\"]");
    // with the reader's own room between the letters it is "Live" before a short name is cut, never at ours
    try expectHas(shell_js, "if (parseFloat(set.letterSpacing) > 0.08 * parseFloat(set.fontSize)) ways.push(\"live brief short\");");
    try expectHas(shell_css, "\nheader h1 { flex: 0 1 auto; min-width: 0; margin: 0; font: 600 15px/1.3 var(--display); letter-spacing: 0.06em;");
    try expectHas(shell_css, "header .live.brief .more { display: none; }");
}

test "the_bar_allows_nothing_while_a_line_of_an_items_text_is_out_of_view" {
    // what allows nothing is the desk's list: every other answer waits for the text, a draft's Send too
    const refusing = "REFUSING = [\"deny\", \"drop\", \"later\", \"no\", \"never\", \"dismiss\", \"skip\", \"cancel\", \"stop\"];";
    try expectHas(shell_js, refusing);
    try expectHas(deskFile("desk.js").?, refusing);
    try expectHas(shell_js, "if (REFUSING.indexOf(c.key) < 0) b.allows.push(btn);");
    try expectHas(shell_js, "if (it.text !== \"reason\") b.allows.push(send);");
    // read: each of its texts from its first line to its last, drawn in view, on a page that is seen
    try expectHas(shell_js, "if (x.first < 0) return (x.read = !x.e.offsetHeight || inView(x.e.getBoundingClientRect(), 0.9));");
    try expectHas(shell_js, "x.head = x.head || inView(placeOf(x, x.first), 0.9);\n    x.foot = x.foot || inView(placeOf(x, x.last), 0.9);");
    try expectHas(shell_js, "x.read = x.head && x.foot && next(x) > x.last;");
    // what lies between two looks counts where the reader scrolled, not where the page or the browser did (the Tab key, a
    // script's focus, another width, the list opened again)
    try expectHas(shell_js, "if (was && was.jumps === jumps) now = [Math.min(was.from, now[0]), Math.max(was.to, now[1])];");
    try expectHas(shell_js, "looking = false;\n      // (what the browser has just scrolled isn't the reader's)\n      shown();");
    try expectHas(shell_js, "settle();\n      if (!own) jumps += 1;");
    try expectHas(shell_js, "// (its lines break elsewhere)\n      jumps += 1;");
    try expectHas(shell_js, "settle();\n    jumps += 1;\n    fade();\n    look();");
    // in view sideways too, in a page zoomed and moved; and the line of a word, not of a character that shows nothing
    try expectHas(shell_js, "right: Math.min(r.right, v.offsetLeft + v.width) };");
    try expectHas(shell_js, "return high * (broad > 0 ? wide / broad : 1) >= part;");
    try expectHas(shell_js, "var LAST = new RegExp(");
    try expectHas(shell_js, "u115f\\\\u1160\\\\u17b4\\\\u17b5\\\\u180b-\\\\u180f\\\\u200b-\\\\u200f\\\\u2028-\\\\u202e\\\\u2060-\\\\u206f");
    try expectHas(shell_js, "u2800\\\\u3164\\\\ufe00-\\\\ufe0f\\\\ufeff\\\\uffa0");
    try expectHas(shell_js, "if (!bar.hidden && !document.hidden) every(reads);");
    // (letters under the list's fade aren't read; an answer counts in its upper half)
    try expectHas(shell_js, "if (bar.classList.contains(\"more\")) foot = Math.min(foot, r.bottom - (off ? 72 : 40) + (answer ? 20 : 0));");
    try expectHas(shell_js, "if (old.said === b.said) {");
    // in sight: half of the answer itself; else it looks off, it is brought there, held, and nothing is sent
    try expectHas(shell_js, "return inView(x.getBoundingClientRect(), 0.5, true);");
    try expectHas(shell_js, "x.classList.toggle(\"far\", !sent(b) && !bar.hidden && !near(x));");
    try expectHas(shell_js, "if (x.contains(e.target)) p.hid = !near(x);");
    try expectHas(shell_js, "if (b.allows.indexOf(pressed) >= 0) {");
    try expectHas(shell_js, "var seen = near(pressed) && !atWork(e).some(function (p) {\n        return p.hid;");
    try expectHas(shell_js, "if (!seen || !b.read) return;");
    try expectHas(shell_js, "if (b.busy || b.hold || tooSoon(Math.max(moved, own ? 0 : rolled.at, b.since), e)) return;");
    // a key held down presses once: not again as the hold ends
    try expectHas(shell_js, "if (on ? !pressOf(e) || !(e.repeat || e.metaKey) : !e.repeat || e.key !== \"Enter\") return;");
    try expectHas(shell_js, "if (e.key === \" \" && !pressing[\" \"] && e.target.closest(\"button\")) e.preventDefault();");
    // a click counts from where the left button went down, whatever else was held or tapped meanwhile
    try expectHas(shell_js, "if (!mouse || !left || left.mouse) left = begin(e);");
    try expectHas(shell_js, "return e.detail > 0 && left ? all.concat(left) : all;");
    // it says why, and the way to the text stands beside the answers
    try expectHas(shell_js, "var UNSEEN = \"Its text isn't in view.\";");
    try expectHas(shell_js, "if (unread) setAttr(c, \"title\", \"Its text isn't in view\");");
    try expectHas(shell_css, "#bar .link.all.under { order: 1;");
    // an open item never folds: the list scrolls
    try expectHas(shell_css, "#bar .text { font-size: 14px; color: var(--soft); white-space: pre-wrap; overflow-wrap: anywhere; }");
    try t.expect(std.mem.indexOf(u8, shell_js, "Show less") == null);
}

test "needs_you_in_the_bar_says_an_urgent_alert_keeps_typed_words_and_does_not_move_the_live_link" {
    const inbox_js: []const u8 = @embedFile("apps/inbox/app.js");
    // an answer from the desk, wherever on it, in the Log's words for it
    try expectHas(inbox_js, " bar: \"from the desk\",");
    try expectHas(@embedFile("apps/log/app.js"), " bar: \"from the desk\",");
    // an urgent alert nobody is on: "Urgent" with no item too, and one sentence in the three places that say it
    try expectHas(shell_js, "var loud = urgent > 0 || alerts > 0;");
    try expectHas(shell_js, "typeof d.alerts === \"number\" ? d.alerts : 0, Array.isArray(d.closed) ? d.closed : []);");
    for ([_][]const u8{ deskFile("desk.js").?, shell_js, inbox_js }) |js| {
        try expectHas(js, "n === 1 ? \"1 urgent alert open\" : n + \" urgent alerts open\"");
        try expectHas(js, "n === 1 ? \"Answer it in Telegram, or under Needs you when it asks.\" : \"Answer them in Telegram, or under Needs you when they ask.\"");
    }
    try expectHas(inbox_js, "JSON.stringify([items, last.alerts, offset, changes, last.conversations, dayOf(Date.now())]);");
    try expectHas(@embedFile("apps/inbox/index.html"), "<p class=\"state\" id=\"alerts\" role=\"status\" hidden></p>");
    // words typed in an item's field: with the tab alone, as the page is left, under the desk's key
    try expectHas(deskFile("desk.js").?, "const LEFT = \"desk.unsent\";");
    try expectHas(shell_js, "var LEFT = \"desk.unsent\";");
    // the bar hands on every field the desk has there, also one it doesn't
    // know, and removes the key only when none holds anything
    try expectHas(shell_js, "      if (!Array.isArray(k[x])) k[x] = [];\n    });\n    return k;");
    try expectHas(shell_js, "return Array.isArray(k[x]) ? k[x].length : k[x] != null;");
    try t.expectEqual(1, std.mem.count(u8, shell_js, "Storage.setItem("));
    try t.expectEqual(1, std.mem.count(u8, shell_js, "sessionStorage.setItem(LEFT, "));
    try t.expectEqual(1, std.mem.count(u8, shell_js, " leaving("));
    try expectHas(shell_js, "window.addEventListener(\"pagehide\", leaving);");
    try expectHas(shell_js, "if (b.gone || b.hold || !typed(b)) return;");
    // back in the field of the same item: its number and the time it was made
    try expectHas(shell_js, "var b = w && w.it && w.words && !w.said ? boxes[keyOf(w.it)] : null;");
    // "Live session" keeps clear of the control's widest words from the start
    try expectHas(shell_js, "live.style.marginRight = most - now - 8 + \"px\";");
    try expectHas(shell_js, "if (!same) clear();");
}

test "the_built_in_apps_take_no_second_press_and_draw_the_day_and_the_theme_anew" {
    const log_js: []const u8 = @embedFile("apps/log/app.js");
    const files_js: []const u8 = @embedFile("apps/files/app.js");
    const inbox_js: []const u8 = @embedFile("apps/inbox/app.js");
    // the second press of a double click, and any in the half second after a list was drawn, opens nothing
    for ([_][]const u8{ log_js, files_js }) |js| {
        try expectHas(js, "var HOLD = 500;");
        try expectHas(js, "return e.detail > 1 || Date.now() - drawnAt < HOLD;");
        try expectHas(js, "if (e.key === \"Enter\" && e.repeat) e.preventDefault();");
    }
    // a list that comes late takes the keyboard from no other part of the window
    try expectHas(log_js, "if (document.hasFocus()) title.focus(");
    try expectHas(log_js, "if (!early(e)) press(r.rid);");
    // a run that opens by itself moves the buttons: they wait too
    try expectHas(log_js, "if (again) hold(true);");
    // the half second is of other rows than before; what is no row waits only where the page was moved
    try expectHas(log_js, "if (rows !== rowsWere) hold(false);");
    // it counts from the first frame that shows them (a hidden window draws none), and anew where the window was hidden
    // before it was over
    for ([_][]const u8{ log_js, files_js }) |js| {
        try expectHas(js, "function hold(page) {\n    drawnAt = Infinity;\n    if (page) movedAt = Infinity;\n    whenShown();\n  }");
        try expectHas(js, "    requestAnimationFrame(function () {\n      var now = Date.now();\n      toShow = false;\n      if (drawnAt === Infinity) drawnAt = now;\n      if (movedAt === Infinity) movedAt = now;\n    });");
        try expectHas(js, "if (!document.hidden) return;\n    if (Date.now() - drawnAt < HOLD) hold(Date.now() - movedAt < HOLD);");
        try t.expect(std.mem.indexOf(u8, js, "At = Date.now()") == null);
    }
    // (a press on the filter or the page's text is never the list's)
    try expectHas(log_js, "if ((on || began) && Date.now() - drawnAt < HOLD) e.preventDefault();");
    try expectHas(files_js, "var on = entries.contains(e.target);\n    if (e.detail < 2) began = !!e.target.closest(\"button\");\n    else on = on || began;\n    if (on && Date.now() - drawnAt < HOLD) e.preventDefault();");
    for ([_][]const u8{ log_js, files_js }) |js| try expectHas(js, "return e.detail > 1 || Date.now() - movedAt < HOLD;");
    try expectHas(files_js, "if (!stray(e)) open(path, \"press\");");
    try expectHas(files_js, "if (win.scrollY !== stood) hold(true);");
    // the focus they move themselves scrolls the page only where it shows its ring, and that holds the rows
    for ([_][]const u8{ log_js, files_js }) |js| {
        try expectHas(js, "    e.focus({ preventScroll: true });");
        try expectHas(js, "!e.matches(\":focus-visible\")) return;");
    }
    for ([_][]const u8{ log_js, files_js }) |js| try expectHas(js, "e.scrollIntoView({ block: \"nearest\" });\n    if (win.scrollY !== y) hold(true);");
    try expectHas(log_js, "    else go(b || filter);");
    try expectHas(files_js, "if (!document.hasFocus()) return;");
    // what is open is read again, but not a path that is refused: each such call is a line of the log
    try expectHas(files_js, "if (here === null || waits || barred || shut || rereads === asked || document.hidden) return;");
    try expectHas(files_js, "setInterval(reread, 20000);");
    // rows that moved because the line over them wraps wait as well
    try expectHas(files_js, "if (page || other || entries.getBoundingClientRect().top !== first) hold(page);");
    // runs that started since are offered, and the open run's row is among those shown
    try expectHas(log_js, "since.length === 1 ? \"1 new run\" : since.length + \" new runs\"");
    try expectHas(log_js, "return runsAll || i < 5 || (run && r.rid === run.rid) || r.rid === opening;");
    try expectHas(@embedFile("apps/log/index.html"), "<button type=\"button\" class=\"link\" id=\"runsFresh\" hidden></button>");
    // the times are written anew when harness's day changes, or its zone does
    try expectHas(log_js, "var now = JSON.stringify([dayOf(Date.now()), offset, changes]);");
    // so are the Inbox's while harness is gone, and the time of the Log's last check
    try expectHas(inbox_js, "if (shown !== null) show();");
    // "Show less" stays under the pointer, and the head of what it folds in view
    try expectHas(inbox_js, "win.scrollBy(0, topOf(more) - at);");
    try expectHas(log_js, "folded(b, top, m.li.firstElementChild);");
    // Back or Forward to what the page shows lets go of a run asked for meanwhile, and so does the reader who goes elsewhere
    try expectHas(log_js, "  function forget() {\n    asked += 1;\n    opening = 0;\n    trouble.run = \"\";\n    tell();\n    busy(false);\n  }");
    try t.expectEqual(3, std.mem.count(u8, log_js, "forget()"));
    try expectHas(log_js, "filter.addEventListener(\"input\", function () {\n    elsewhere(); // (words may come without a key: pasted from a menu, dictated)\n    letGo();");
    // (not by what scrolls nothing: Shift alone, a sideways wheel)
    try expectHas(log_js, "if (e && (e.type === \"keydown\" ? !SCROLLS[e.key] : e.type === \"wheel\" && !e.deltaY)) return;\n    owed = false;");
    try expectHas(log_js, "    if (!on) letGo();\n    openRun(rid, on ? \"back\" : \"press\");");
    // the page put back to where it was left holds what moved with it
    try expectHas(log_js, "    if (win.scrollY !== y) hold(true);\n    return true;");
    try expectHas(log_js, "folded(runsMore, top, runsTitle);");
    // only a row that was in view is held in its place; with none, the answered one is shown where it went
    try expectHas(inbox_js, "return a.seen && made[a.id] && made[a.id].li.parentNode === a.ul;");
    try expectHas(log_js, "var at = \"Checked at \" + when(found.at, false) + \": \";");
    try expectHas(deskFile("desk.js").?, "if (day === dayOf(Date.now() / 1000)) return;");
    // the owner's theme: from the answer the bar reads anyway, and to the app in its frame; an app takes it from the page it is in alone
    try expectHas(shell_js, "wear(d.theme);");
    try expectHas(shell_js, "frame.contentWindow.postMessage({ theme: theme }, \"*\");");
    for ([_][]const u8{ log_js, files_js, inbox_js }) |js| {
        try expectHas(js, "var said = (e.source === win.parent && e.data) || {};");
        try expectHas(js, "if (/^(system|bright|dark)$/.test(said.theme)) document.documentElement.setAttribute(\"data-theme\", said.theme);");
        // and where harness's calls are after a new start: an address of harness's own, no other
        try expectHas(js, "var to = /^\\/a\\/[\\w-]+\\/$/.test(");
    }
    // that page says where the app stands to the frame of harness's own apps alone, and takes that frame's word alone
    try expectHas(shell_js, "return !!frame && !frame.getAttribute(\"data-app\");");
    try expectHas(shell_js, "if (!ours() || e.source !== frame.contentWindow || ");
}

test "a_failure_in_the_desks_bar_is_whole_and_written_once" {
    const desk_js, const desk_css = .{ deskFile("desk.js").?, deskFile("desk.css").? };
    // the same words in the same room are not written again: a status would be read out at every try
    try expectHas(desk_js, "if (e.says === text && e.room === room) return;");
    try expectHas(desk_js, "barSays($(\"linkNote\"), text);");
    try t.expectEqual(0, std.mem.count(u8, desk_js, "note(\"linkNote\""));
    // where there isn't room it says less, in whole words; that a Stop was refused stays
    try expectHas(desk_js, "brief.replace(/^(Not stopped|Signed out)\\b.*$/s, \"$1.\")");
    try expectHas(desk_js, "if (liveSaid) barSays($(\"liveLast\"), liveSaid);");
    // (the whole of it is in the tip)
    try expectHas(desk_js, "$(\"linkNote\").title = bidi.line(text);");
    try expectHas(desk_css, ".top.lost .live-last.bad { white-space: normal;");
}

test "the_pages_name_a_workflow_without_its_step" {
    const pages = [_][]const u8{ deskFile("desk.js").?, deskFile("float.js").?, @embedFile("apps/common/shell.js"), @embedFile("apps/inbox/app.js"), @embedFile("apps/log/app.js") };
    for (pages) |js| try expectHas(js, "return colon < 0 ? by : \"the \" + by.slice(0, colon) + \" “\" + by.slice(colon + 1).split(\"/\")[0] + \"”\";");
}

test "the_pages_place_a_moment_by_the_offset_of_that_moment" {
    // one rule on every page that says a time: the last change of harness's clocks up to that moment, else today's offset
    const desk_js, const float_js = .{ deskFile("desk.js").?, deskFile("float.js").? };
    const inbox_js, const log_js = .{ @embedFile("apps/inbox/app.js"), @embedFile("apps/log/app.js") };
    for ([_][]const u8{ desk_js, float_js }) |js| {
        try expectHas(js, "let min = S.offset;\n  for (const c of S.clocks) if (Array.isArray(c) && typeof c[0] === \"number\" && typeof c[1] === \"number\" && c[0] <= at) min = c[1];\n  return min;");
        try expectHas(js, "S.offset = d.utc_offset || 0;\n  S.clocks = Array.isArray(d.utc_changes) ? d.utc_changes : [];");
        try expectHas(js, "const d = new Date((at + offsetAt(at) * 60) * 1000);");
        // today's offset is asked for in the rule alone
        try t.expectEqual(2, std.mem.count(u8, js, "S.offset"));
    }
    try expectHas(desk_js, "const dayOf = (at) => Math.floor((at + offsetAt(at) * 60) / 86400);");
    try expectHas(desk_js, "[at, now].map((s) => new Date((s + offsetAt(s) * 60) * 1000));");
    // a message's row is drawn anew when its time reads otherwise
    try expectHas(desk_js, "S.who.name, today, when(m.at), why])");
    for ([_][]const u8{ inbox_js, log_js }) |js| {
        try expectHas(js, "return Array.isArray(c) && typeof c[0] === \"number\" && typeof c[1] === \"number\" && c[0] * 1000 <= ms ? c[1] : min;\n    }, offset == null ? -new Date(ms).getTimezoneOffset() : offset);");
        try expectHas(js, "return new Date(ms + offsetAt(ms) * 60000);");
        try expectHas(js, "changes = Array.isArray(");
    }
    try expectHas(inbox_js, "JSON.stringify([it, offset, changes, titles[it.conversation], dayOf(Date.now())]);");
    try t.expectEqual(3, std.mem.count(u8, log_js, "        clocks(d);\n"));
    // the live session's end, in the header round the apps
    try expectHas(shell_js, "return Array.isArray(c) && typeof c[0] === \"number\" && typeof c[1] === \"number\" && c[0] <= at ? c[1] : min;\n    }, typeof d.utc_offset === \"number\" ? d.utc_offset : 0);");
}

test "the_desks_fonts_are_served_beside_harnesss_stylesheet_and_the_built_in_apps" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    const null_origin = try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host});
    const never: i64 = -std.math.maxInt(i32);
    const token_refusals = &f.s.last_refusal_ms[@backingInt(Refusal.token)];
    const font = "fonts/chakra-petch-latin-600-normal.woff2";
    const bytes = deskFile(font).?;
    // harness's stylesheet asks for them beside itself, never from the
    // desk's own paths (which only the desk's session may read)
    const css = try get(a, f.s.port, try f.shellPath("shell.css"), f.host);
    try expectHas(css.body, "url(fonts/chakra-petch-latin-600-normal.woff2)");
    try expectHas(css.body, "url(fonts/jetbrains-mono-latin-400-normal.woff2)");
    try t.expect(std.mem.indexOf(u8, css.body, "/desk/") == null);
    // served as the desk serves them: the same bytes, type and caching
    const sh = try get(a, f.s.port, try f.shellPath(font), f.host);
    try t.expectEqual(200, sh.status);
    try t.expectEqualStrings(bytes, sh.body);
    for ([_][]const u8{ "content-type: font/woff2", "cache-control: no-store", "x-content-type-options: nosniff" }) |h| try expectHas(sh.head, h);
    try t.expectEqual(200, (try get(a, f.s.port, try f.shellPath("fonts/jetbrains-mono-latin-ext-500-normal.woff2"), f.host)).status);
    // beside a built-in app's stylesheet too, to its frame (whose origin is `null`)
    for (builtins) |b| {
        const got = try get(a, f.s.port, try f.appPath(b.name, "0.3.0", font), null_origin);
        try t.expectEqual(200, got.status);
        try t.expectEqualStrings(bytes, got.body);
        for ([_][]const u8{ "content-type: font/woff2", "cache-control: no-store", "access-control-allow-origin: null" }) |h| try expectHas(got.head, h);
    }
    // and to an app of the owner's that has no such file, a copy of a
    // built-in one say, and to its draft; nothing else of the desk's
    const own = try get(a, f.s.port, try f.appPath("notes", "1", font), null_origin);
    try t.expectEqual(200, own.status);
    try t.expectEqualStrings(bytes, own.body);
    for ([_][]const u8{ "content-type: font/woff2", "cache-control: no-store", "access-control-allow-origin: null" }) |h| try expectHas(own.head, h);
    try f.tmp.dir.createDirPath(t.io, "draft/fonts");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "draft/app.ini", .data = "[app]\nname = notes\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "draft/index.html", .data = "<!doctype html>" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "draft/fonts/chakra-petch-latin-500-normal.woff2", .data = "its own" });
    const draft_dir = try f.tmp.dir.realPathFileAlloc(t.io, "draft", a);
    const id = "00000000000000d5";
    _ = try apps.stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = draft_dir }, id);
    const draft_token = f.s.appToken(id, "draft");
    try t.expectEqualStrings(bytes, (try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/{s}", .{ &draft_token, font }), null_origin)).body);
    // its own file of that name is the one it gets
    try t.expectEqualStrings("its own", (try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/fonts/chakra-petch-latin-500-normal.woff2", .{&draft_token}), null_origin)).body);
    try f.tmp.dir.createDirPath(t.io, "apps/notes/fonts");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/" ++ font, .data = "its own" });
    // (changed and not approved: no font either)
    try t.expectEqual(403, (try get(a, f.s.port, try f.appPath("notes", "1", "fonts/jetbrains-mono-latin-400-normal.woff2"), null_origin)).status);
    try t.expectEqual(2, try apps.approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 2));
    try t.expectEqualStrings("its own", (try get(a, f.s.port, try f.appPath("notes", "2", font), null_origin)).body);
    // a name that is no font of the desk's, and tricks: nothing
    for ([_][]const u8{
        "fonts/nothing.woff2",
        "fonts/OFL-chakra-petch.txt",
        "fonts/",
        "fonts/../shell.js",
        "fonts/../desk.js",
        "fonts/%2e%2e/index.html",
        "fonts/..%2fdesk.js",
        "fonts/chakra-petch-latin-600-normal.woff2/",
        "fonts/sub/chakra-petch-latin-600-normal.woff2",
        "fonts/chakra-petch-latin-600-normal.woff2%00",
        "FONTS/chakra-petch-latin-600-normal.woff2",
        "fonts\\chakra-petch-latin-600-normal.woff2",
    }) |tr| {
        for ([_][]const u8{ try f.shellPath(tr), try f.appPath("inbox", "0.3.0", tr), try f.appPath("notes", "2", tr) }) |p| {
            const got = try get(a, f.s.port, p, f.host);
            if (got.status != 404) std.debug.print("{s}: {d}\n", .{ p, got.status });
            try t.expectEqual(404, got.status);
            try t.expect(!std.mem.eql(u8, got.body, bytes));
        }
    }
    try t.expectEqual(never, token_refusals.*);
    // without this start's token, nothing: a font, the stylesheet and the
    // script are refused like every other path, with the same answer, and
    // the refusal is noted for the log
    const other = try get(a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/inbox", f.host);
    try t.expectEqual(404, other.status);
    try t.expect(token_refusals.* != never);
    for ([_][]const u8{ font, "shell.css", "shell.js", "bidi.js", "fonts/jetbrains-mono-latin-400-normal.woff2" }) |sub| {
        token_refusals.* = never;
        const got = try get(a, f.s.port, try std.fmt.allocPrint(a, "/s/AAAAAAAAAAAAAAAAAAAAAA/{s}", .{sub}), f.host);
        try t.expectEqual(other.status, got.status);
        try t.expectEqualStrings(other.body, got.body);
        try expectHas(got.head, note_csp);
        try t.expect(token_refusals.* != never);
    }
    try t.expectEqual(404, (try get(a, f.s.port, "/s/-/shell.css", f.host)).status);
    try t.expectEqual(404, (try get(a, f.s.port, "/shell.css", f.host)).status);
    try t.expectEqual(404, (try get(a, f.s.port, "/" ++ font, f.host)).status);
    // the same under an app's path: an old token gets no font and no file
    const app_other = try get(a, f.s.port, "/a/AAAAAAAAAAAAAAAAAAAAAA/style.css", null_origin);
    try t.expectEqual(404, app_other.status);
    token_refusals.* = never;
    const app_font = try get(a, f.s.port, "/a/AAAAAAAAAAAAAAAAAAAAAA/" ++ font, null_origin);
    try t.expectEqual(app_other.status, app_font.status);
    try t.expectEqualStrings(app_other.body, app_font.body);
    try t.expect(!std.mem.eql(u8, app_font.body, bytes));
    try t.expect(token_refusals.* != never);
    // and another site gets none of it
    try t.expectEqual(403, (try get(a, f.s.port, try f.shellPath(font), try std.fmt.allocPrint(a, "{s}Origin: http://evil.test\r\n", .{f.host}))).status);
    try t.expectEqual(405, (try send(a, f.s.port, "POST", try f.shellPath(font), f.host, "x")).status);
}

test "a_files_size_is_written_as_the_files_app_writes_it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { u64, []const u8 }{ .{ 0, "0 B" }, .{ 4, "4 B" }, .{ 1023, "1023 B" }, .{ 1024, "1 KB" }, .{ 4812, "4.7 KB" }, .{ 20480, "20 KB" }, .{ 1048576, "1 MB" }, .{ 1572864, "1.5 MB" } }) |x| try t.expectEqualStrings(x[1], try sizeText(a, x[0]));
}

test "app_server_stops_within_2s" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());
    const s = try Server.start(t.allocator, t.io, .{ .apps_dir = root, .state_dir = root, .version = "0.3.0" });
    // a browser's connection, kept open after its request
    const h = try sock.connect(t.io, "127.0.0.1", s.port, 2000);
    var rbuf: [8192]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 5000);
    defer sk.close();
    try sk.writer.print("GET /s/{s}/ HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ &s.shell_token, s.port });
    try sk.writer.flush();
    _ = try sk.reader.peekGreedy(12);
    const started = Io.Clock.awake.now(t.io);
    s.stop();
    try t.expect(started.durationTo(Io.Clock.awake.now(t.io)).toMilliseconds() < 2000);
}

/// One request with a method and a body, on a connection of its own.
fn send(a: std.mem.Allocator, port: u16, method: []const u8, path: []const u8, extra: []const u8, body: []const u8) !Got {
    const h = try sock.connect(t.io, "127.0.0.1", port, 2000);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 5000);
    defer sk.close();
    try sk.writer.print("{s} {s} HTTP/1.1\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ method, path, extra, body.len });
    try sk.writer.writeAll(body);
    try sk.writer.flush();
    const all = try sk.reader.allocRemaining(a, .limited(4 << 20));
    const split = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.BadResponse;
    const status = try std.fmt.parseInt(u16, all[9..12], 10);
    return .{ .status = status, .head = all[0..split], .body = all[split + 4 ..] };
}

/// A host that says what it was asked.
const FakeHost = struct {
    api_calls: u32 = 0,
    shell_calls: u32 = 0,
    opened: u32 = 0,
    desk_calls: u32 = 0,
    look_now: Look = .{},

    fn host(h: *FakeHost) Host {
        return .{ .ctx = h, .api = api, .shell = shell, .opened = wasOpened, .desk = deskCall, .look = lookOf };
    }

    fn lookOf(ctx: *anyopaque) Look {
        const h: *FakeHost = @ptrCast(@alignCast(ctx));
        return h.look_now;
    }

    fn deskCall(ctx: *anyopaque, a: std.mem.Allocator, call: DeskCall) Answer {
        const h: *FakeHost = @ptrCast(@alignCast(ctx));
        h.desk_calls += 1;
        return .{ .body = std.fmt.allocPrint(a, "{{\"desk\":\"{s}\",\"method\":\"{s}\",\"query\":\"{s}\",\"body\":{d},\"type\":\"{s}\"}}", .{ call.path, @tagName(call.method), call.query, call.body.len, call.content_type }) catch "{}" };
    }

    fn api(ctx: *anyopaque, a: std.mem.Allocator, call: Call) Answer {
        const h: *FakeHost = @ptrCast(@alignCast(ctx));
        h.api_calls += 1;
        if (std.mem.eql(u8, call.path, "missing")) return .{ .status = .not_found, .body = "{\"error\":\"no\"}" };
        return .{ .body = std.fmt.allocPrint(a, "{{\"app\":\"{s}\",\"version\":\"{s}\",\"builtin\":{},\"method\":\"{s}\",\"path\":\"{s}\",\"query\":\"{s}\",\"body\":{d}}}", .{ call.app, call.version, call.builtin, @tagName(call.method), call.path, call.query, call.body.len }) catch "{}" };
    }

    fn shell(ctx: *anyopaque, a: std.mem.Allocator, call: ShellCall) Answer {
        const h: *FakeHost = @ptrCast(@alignCast(ctx));
        h.shell_calls += 1;
        return .{ .body = std.fmt.allocPrint(a, "{{\"shell\":\"{s}\",\"method\":\"{s}\",\"body\":{d}}}", .{ call.path, @tagName(call.method), call.body.len }) catch "{}" };
    }

    fn wasOpened(ctx: *anyopaque, m: apps.Manifest, version: []const u8) void {
        const h: *FakeHost = @ptrCast(@alignCast(ctx));
        _ = m;
        _ = version;
        h.opened += 1;
    }
};

/// The fixture's server again, answered by `fh`.
fn withHost(f: *Fix, fh: *FakeHost) !void {
    f.s.stop();
    f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0", .host = fh.host() });
    f.host = try std.fmt.allocPrint(f.a, "Host: 127.0.0.1:{d}\r\n", .{f.s.port});
}

test "app_api_calls_reach_the_host_from_the_apps_own_paths" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    // no host: the API is not on
    try t.expectEqual(404, (try get(a, f.s.port, try f.appPath("notes", "1", "api/info"), f.host)).status);
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    const null_origin = try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host});
    const info = try get(a, f.s.port, try f.appPath("notes", "1", "api/log/runs?after=4"), null_origin);
    try t.expectEqual(200, info.status);
    try t.expectEqualStrings("{\"app\":\"notes\",\"version\":\"1\",\"builtin\":false,\"method\":\"GET\",\"path\":\"log/runs\",\"query\":\"after=4\",\"body\":0}", info.body);
    try expectHas(info.head, "access-control-allow-origin: null");
    try expectHas(info.head, "content-type: application/json");
    try expectHas(info.head, "cache-control: no-store");
    // a call with a body, and the host's own status
    const act = try send(a, f.s.port, "POST", try f.appPath("log", "0.3.0", "api/act"), try std.fmt.allocPrint(a, "{s}Content-Type: application/json\r\n", .{null_origin}), "{\"tool\":\"x\"}");
    try t.expectEqual(200, act.status);
    try expectHas(act.body, "\"app\":\"log\",\"version\":\"0.3.0\",\"builtin\":true,\"method\":\"POST\",\"path\":\"act\",\"query\":\"\",\"body\":12");
    try t.expectEqual(200, (try send(a, f.s.port, "PUT", try f.appPath("notes", "1", "api/data/k"), null_origin, "1")).status);
    try t.expectEqual(200, (try send(a, f.s.port, "DELETE", try f.appPath("notes", "1", "api/data/k"), null_origin, "")).status);
    try t.expectEqual(404, (try get(a, f.s.port, try f.appPath("notes", "1", "api/missing"), f.host)).status);
    // the browser's question before a call with a JSON body from a frame
    const pre = try send(a, f.s.port, "OPTIONS", try f.appPath("notes", "1", "api/act"), null_origin, "");
    try t.expectEqual(204, pre.status);
    for ([_][]const u8{ "access-control-allow-origin: null", "access-control-allow-methods: GET, POST, PUT, DELETE", "access-control-allow-headers: content-type" }) |h| try expectHas(pre.head, h);
    const calls = fh.api_calls;
    // only `api/` takes calls; a file is read
    try t.expectEqual(405, (try send(a, f.s.port, "POST", try f.appPath("notes", "1", "js/app.js"), f.host, "x")).status);
    try t.expectEqual(405, (try send(a, f.s.port, "POST", try f.shellPath(""), f.host, "x")).status);
    try t.expectEqual(405, (try send(a, f.s.port, "DELETE", try f.shellPath("notes"), f.host, "")).status);
    // an unknown token, another site, too large a body: not the host's
    try t.expectEqual(404, (try send(a, f.s.port, "POST", "/a/AAAAAAAAAAAAAAAAAAAAAA/api/act", f.host, "{}")).status);
    try t.expectEqual(403, (try send(a, f.s.port, "POST", try f.appPath("notes", "1", "api/act"), try std.fmt.allocPrint(a, "{s}Origin: http://evil.test\r\n", .{f.host}), "{}")).status);
    const big = try a.alloc(u8, max_body + 1);
    @memset(big, 'x');
    try t.expectEqual(413, (try send(a, f.s.port, "POST", try f.appPath("notes", "1", "api/act"), f.host, big)).status);
    try t.expectEqual(calls, fh.api_calls);
    // its page into a frame is told to the host, a script is not
    _ = try get(a, f.s.port, try f.appPath("notes", "1", ""), try f.frame());
    _ = try get(a, f.s.port, try f.appPath("notes", "1", "js/app.js"), f.host);
    try t.expectEqual(1, fh.opened);
}

test "every_page_with_the_question_about_a_save_leads_to_its_review" {
    const inbox_js: []const u8 = @embedFile("apps/inbox/app.js");
    const desk_js = deskFile("desk.js").?;
    const float_js = deskFile("float.js").?;
    // the bar: a link, by the address this page may use itself, and none on the review page
    try expectHas(shell_js, "if (!/^[0-9a-f]{16}$/.test(id)) return \"\";");
    try expectHas(shell_js, "return page === location.pathname ? \"\" : page;");
    try expectHas(shell_js, "b.review.href = reviewPage(it.review);");
    // an app's frame opens no page: harness's own Inbox alone may ask for this one, by the save's id
    try expectHas(shell_js, "if (app && /\\/inbox$/.test(location.pathname))");
    try expectHas(shell_js, "var page = e.source === app.contentWindow && e.data ? reviewPage(e.data.review) : \"\";");
    try expectHas(inbox_js, "win.parent.postMessage({ review: it.review }, location.origin);");
    // the desk (Needs you and the chat draw one box) and the floating page
    try expectHas(desk_js, "every.href = \"/desk/apps/review/\" + it.review;");
    try expectHas(float_js, "() => bridge({ open: true, review: it.review })");
    // no page reads the marker, and none is given it (inbox.zig)
    for ([_][]const u8{ shell_js, inbox_js, desk_js, float_js }) |js| try t.expect(std.mem.indexOf(u8, js, "app-review") == null);
}

test "the_bars_calls_need_the_shell_token_and_no_app_path_reaches_them" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    // harness's pages carry the bar and its script, nothing written into them
    for ([_][]const u8{ "", "notes" }) |page| {
        const got = try get(a, f.s.port, try f.shellPath(page), f.host);
        try t.expectEqual(200, got.status);
        try expectHas(got.body, "<section id=\"bar\"");
        try expectHas(got.body, try std.fmt.allocPrint(a, "data-api=\"/s/{s}/api/\"", .{&f.s.shell_token}));
        try expectHas(got.body, try std.fmt.allocPrint(a, "<script src=\"/s/{s}/bidi.js\"></script><script src=\"/s/{s}/shell.js\" data-built=\"{s}\"></script>", .{ &f.s.shell_token, &f.s.shell_token, &f.s.built }));
        try t.expect(std.mem.indexOf(u8, got.body, "<script>") == null);
        // the list is named as the desk names it, and is laid over the page
        // under the header (closed until the header's control opens it): it
        // pushes nothing, so the app's frame keeps its place
        try expectHas(got.body, "<div class=\"under\"><div class=\"over\"><section id=\"bar\" aria-label=\"Needs you\" hidden></section></div>");
        try expectHas(got.body, " · Gweyn Harness</title>");
    }
    // an app that is not there: said on a page that is whole in itself,
    // with the way back, and nothing of the name asked for
    const none = try get(a, f.s.port, try f.shellPath("no%3Cb%3Esuch"), f.host);
    try t.expectEqual(404, none.status);
    try expectHas(none.head, "content-type: text/html; charset=utf-8");
    try expectHas(none.head, note_csp);
    try expectHas(none.body, "<main><p>No app by that name; the page of apps lists them.</p></main>");
    try expectHas(none.body, try std.fmt.allocPrint(a, "<a href=\"/s/{s}/\">Apps</a><h1>No such app</h1>", .{&f.s.shell_token}));
    for ([_][]const u8{ "<link", "<script", "<section" }) |no| try t.expect(std.mem.indexOf(u8, none.body, no) == null);
    try t.expectEqual(std.mem.count(u8, none.body, "such app"), std.mem.count(u8, none.body, "such"));
    try t.expect(std.mem.indexOf(u8, none.body, "%3C") == null and std.mem.indexOf(u8, none.body, "<b>") == null);
    {
        const js = try get(a, f.s.port, try f.shellPath("shell.js"), f.host);
        // a refusal on an item that is closed stays until it is put away,
        // and its Dismiss takes no press in its first half second either
        try expectHas(js.body, "if (tooSoon(b.goneAt, e)) return;");
    }
    const js = try get(a, f.s.port, try f.shellPath("shell.js"), f.host);
    try t.expectEqual(200, js.status);
    try expectHas(js.head, "content-type: text/javascript");
    try expectHas(js.body, "api + \"answer\"");
    // no press is taken in the half second after a box is made or moved, nor
    // in the one after its text was read
    try expectHas(js.body, "if (b.busy || b.hold || tooSoon(Math.max(moved, own ? 0 : rolled.at, b.since), e)) return;");
    try expectHas(js.body, "if (made) settle(!drawn);");
    // nor after a change the list made by itself, when it moved an answer,
    // nor as harness comes back and the answers come on again
    try expectHas(js.body, "if (went(rows)) {\n      settle();");
    try expectHas(js.body, "if (was) settle();");
    // while a field holds text no answer but "Send" is taken, and a box with
    // typed words or the focus is not taken away when its item is closed
    try expectHas(js.body, "if (typed(b) && pressed !== b.send) return say(b, WORDED, false);");
    try expectHas(js.body, "var held = typed(b) || b.kept || b.box.contains(document.activeElement);");
    // what the owner is on keeps its place when the list changes by itself
    try expectHas(js.body, "steady(function () {");
    // the bar's calls, with the shell token
    const inbox = try get(a, f.s.port, try f.shellPath("api/inbox"), f.host);
    try t.expectEqualStrings("{\"shell\":\"inbox\",\"method\":\"GET\",\"body\":0}", inbox.body);
    const ans = try send(a, f.s.port, "POST", try f.shellPath("api/answer"), f.host, "{\"id\":3,\"key\":\"once\"}");
    try t.expectEqual(200, ans.status);
    try expectHas(ans.body, "\"shell\":\"answer\",\"method\":\"POST\",\"body\":21");
    try t.expectEqual(2, fh.shell_calls);
    // not with an app's token, an old one, or from a frame (Origin: null)
    try t.expectEqual(404, (try send(a, f.s.port, "POST", try std.fmt.allocPrint(a, "/s/{s}/api/answer", .{&f.s.appToken("notes", "1")}), f.host, "{}")).status);
    try t.expectEqual(404, (try send(a, f.s.port, "POST", "/s/AAAAAAAAAAAAAAAAAAAAAA/api/answer", f.host, "{}")).status);
    try t.expectEqual(403, (try send(a, f.s.port, "POST", try f.shellPath("api/answer"), try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{f.host}), "{}")).status);
    try t.expectEqual(2, fh.shell_calls);
    // an app's own `api/answer` is its API's, which has no such call
    const app_answer = try send(a, f.s.port, "POST", try f.appPath("notes", "1", "api/answer"), f.host, "{\"id\":3,\"key\":\"once\"}");
    try expectHas(app_answer.body, "\"app\":\"notes\"");
    try t.expectEqual(2, fh.shell_calls);
}

test "the_review_page_shows_a_save_in_full_and_its_draft_reads_nothing" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    try f.tmp.dir.createDirPath(t.io, "ws/draft");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/app.ini", .data = "[app]\nname = notes\ntitle = My <Notes>\nreads = log\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/index.html", .data = "<!doctype html><p>draft & page</p><script src=\"app.js\"></script>" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/app.js", .data = "fetch('api/log')" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/dot.png", .data = "\x89PNG" });
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
    const id = "00000000000000d1";
    _ = try apps.stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try std.fs.path.join(a, &.{ root, "ws", "draft" }) }, id);
    const page = try get(a, f.s.port, try f.shellPath("review/00000000000000d1"), f.host);
    try t.expectEqual(200, page.status);
    for ([_][]const u8{ "<title>Review: notes v2 · Gweyn Harness</title>", "reads = log", "&lt;p&gt;draft &amp; page&lt;/p&gt;", "fetch(&#39;api/log&#39;)", "<h2>dot.png</h2><p class=\"fact\">4 B · SHA-256 <span class=\"hash\">", "Not text", "<section id=\"bar\"", "under Needs you, above", "<h2>The draft</h2><p>Shown as it would look. Here it reads nothing and asks harness for nothing.</p>" }) |want| try expectHas(page.body, want);
    try t.expect(std.mem.indexOf(u8, page.body, "<p>draft") == null);
    // app.ini says its size and its hash as every other file does: of the bytes that were copied
    const ini = try Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(a, &.{ f.state_dir, "pending", id, "app.ini" }), a, .limited(4096));
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ini, &sha, .{});
    try expectHas(page.body, try std.fmt.allocPrint(a, "<h2>app.ini</h2><p class=\"fact\">{d} B · SHA-256 <span class=\"hash\">{s}</span></p><pre>", .{ ini.len, &std.fmt.bytesToHex(sha, .lower) }));
    const token = f.s.appToken(id, "draft");
    try expectHas(page.body, try std.fmt.allocPrint(a, "src=\"/a/{s}/?in=review\"", .{&token}));
    // the draft runs in its frame, from the copy; its API answers nothing
    const draft = try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/", .{&token}), try f.frame());
    try t.expectEqual(200, draft.status);
    try expectHas(draft.body, "draft & page");
    try expectHas(draft.head, "sandbox allow-scripts allow-forms");
    try t.expectEqual(403, (try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/", .{&token}), f.host)).status);
    const api = try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/api/log", .{&token}), f.host);
    try t.expectEqual(403, api.status);
    try t.expectEqual(403, (try send(a, f.s.port, "POST", try std.fmt.allocPrint(a, "/a/{s}/api/act", .{&token}), f.host, "{}")).status);
    try t.expectEqual(0, fh.api_calls);
    try t.expectEqual(0, fh.opened);
    // answered: the page and the draft are gone; said on a page of
    // harness's own, with the way back to the page of apps
    apps.dropPending(t.io, a, f.state_dir, id);
    const gone = try get(a, f.s.port, try f.shellPath("review/00000000000000d1"), f.host);
    try t.expectEqual(404, gone.status);
    try expectHas(gone.body, "<main><p>That save is not waiting any more: it was answered, or harness started again.</p></main>");
    try expectHas(gone.body, try std.fmt.allocPrint(a, "<a href=\"/s/{s}/\">Apps</a><h1>Review</h1>", .{&f.s.shell_token}));
    try expectHas(gone.head, note_csp);
    try t.expectEqual(404, (try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/", .{&token}), try f.frame())).status);
    for ([_][]const u8{ "review/../../x", "review/zz", "review/" }) |bad| try t.expectEqual(404, (try get(a, f.s.port, try f.shellPath(bad), f.host)).status);
}

test "the_review_page_spells_out_characters_that_hide_or_reorder_code" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withHost(&f, &fh);
    try f.tmp.dir.createDirPath(t.io, "ws/draft");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/app.ini", .data = "[app]\nname = notes\ntitle = No\u{202E}tes\ndescription = a\u{200B}b\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/index.html", .data = "<!doctype html><p>draft</p>" });
    // an override that turns the line round, a zero-width space in a name,
    // the same code typed out as text, an emoji with its selector, a tab, a
    // Windows line end, a control character and a byte that is no UTF-8
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/app.js", .data = "if (a) { /*\u{202E}*/ }\r\nlet a\u{200B}b = '\\u{202E}';\t// \u{2764}\u{FE0F}\x01\xff<b>" });
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
    _ = try apps.stage(t.io, a, f.apps_dir, f.state_dir, "notes", .{ .dir = try std.fs.path.join(a, &.{ root, "ws", "draft" }) }, "00000000000000d2");
    const page = try get(a, f.s.port, try f.shellPath("review/00000000000000d2"), f.host);
    try t.expectEqual(200, page.status);
    // each in an element of its own, so that it can be told from the same
    // letters typed in the file
    try expectHas(page.body, "if (a) { /*<span class=\"spelled\">\\u{202E}</span>*/ }\r\nlet a<span class=\"spelled\">\\u{200B}</span>b = &#39;\\u{202E}&#39;;\t// \u{2764}\u{FE0F}<span class=\"spelled\">\\u{0001}</span><span class=\"spelled\">\\x{FF}</span>&lt;b&gt;</pre>");
    try expectHas(page.body, "title = No<span class=\"spelled\">\\u{202E}</span>tes\ndescription = a<span class=\"spelled\">\\u{200B}</span>b\n");
    // the page holds none of them as they came
    for ([_][]const u8{ "\u{202E}", "\u{200B}", "\x01", "\x02", "\xff" }) |raw| try t.expect(std.mem.indexOf(u8, page.body, raw) == null);
    // an approved app's title in the page of apps and in its own page's
    // heading; as text in that page's title and the frame's name
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "apps/notes/app.ini", .data = "[app]\nname = notes\ntitle = No\u{202E}tes\n" });
    _ = try apps.approve(t.io, a, f.apps_dir, f.state_dir, "notes", "owner", 2);
    for ([_][]const u8{ "", "notes" }) |path| {
        const p = try get(a, f.s.port, try f.shellPath(path), f.host);
        try t.expectEqual(200, p.status);
        try expectHas(p.body, ">No<span class=\"spelled\">\\u{202E}</span>tes</");
        if (path.len > 0) try expectHas(p.body, "<title>No\\u{202E}tes · Gweyn Harness</title>");
        if (path.len > 0) try expectHas(p.body, " title=\"No\\u{202E}tes\"></iframe>");
        try t.expect(std.mem.indexOf(u8, p.body, "\u{202E}") == null);
    }
}

// ---- the desk ----

/// The fixture's server again, with the desk on (DATA is the fixture's
/// folder) and answered by `fh`.
fn withDesk(f: *Fix, fh: *FakeHost) !void {
    f.s.stop();
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
    try f.tmp.dir.createDirPath(t.io, "state");
    f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0", .host = fh.host(), .desk = .{ .home = root, .state = try std.fs.path.join(f.a, &.{ root, "state" }) } });
    f.host = try std.fmt.allocPrint(f.a, "Host: 127.0.0.1:{d}\r\n", .{f.s.port});
}

/// As `withDesk`, with harness's binary in `ROOT/app/Contents/MacOS`
/// (an app bundle): its `desk-assets/` beside it, and
/// `app/Contents/Resources/desk-assets/`.
fn withDeskBundle(f: *Fix, fh: *FakeHost) !void {
    f.s.stop();
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
    try f.tmp.dir.createDirPath(t.io, "state");
    try f.tmp.dir.createDirPath(t.io, "desk-assets");
    try f.tmp.dir.createDirPath(t.io, "app/Contents/MacOS/desk-assets");
    try f.tmp.dir.createDirPath(t.io, "app/Contents/Resources/desk-assets");
    f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0", .host = fh.host(), .desk = .{
        .home = root,
        .state = try std.fs.path.join(f.a, &.{ root, "state" }),
        .exe_dir = try std.fs.path.join(f.a, &.{ root, "app", "Contents", "MacOS" }),
    } });
    f.host = try std.fmt.allocPrint(f.a, "Host: 127.0.0.1:{d}\r\n", .{f.s.port});
}

/// What the desk app does: asks for a code, reads it, enters; returns the
/// code and the session's Cookie header line.
fn enterDesk(f: *Fix) !struct { code: []const u8, cookie: []const u8, entered: Got } {
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/open-request", .data = "" });
    // up to 10 s, as a slow runner may need (the app waits 30 s)
    var waited: u32 = 0;
    const code = while (waited < 10_000) : (waited += 20) {
        if (f.tmp.dir.readFileAlloc(t.io, "state/desk-code", f.a, .limited(64))) |x| {
            if (x.len > 0) break std.mem.trim(u8, x, " \r\n");
        } else |_| {}
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    } else return error.NoCode;
    const got = try get(f.a, f.s.port, try std.fmt.allocPrint(f.a, "/enter?code={s}", .{code}), f.host);
    const at = std.mem.indexOf(u8, got.head, "set-cookie: harness_desk=") orelse return .{ .code = code, .cookie = "", .entered = got };
    const v = got.head[at + "set-cookie: ".len ..];
    const tok = v[0..std.mem.indexOfScalar(u8, v, ';').?];
    return .{ .code = code, .cookie = try std.fmt.allocPrint(f.a, "Cookie: {s}\r\n", .{tok}), .entered = got };
}

test "alive_answers_and_nothing_else" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const got = try get(f.a, f.s.port, "/alive", f.host);
    try t.expectEqual(200, got.status);
    // the desk app tells harness from another program on the port by this
    try t.expectEqualStrings("harness", got.body);
    try expectHas(got.head, "cache-control: no-store");
    try t.expectEqual(403, (try get(f.a, f.s.port, "/alive", try std.fmt.allocPrint(f.a, "Host: localhost:{d}\r\n", .{f.s.port}))).status);
    try t.expectEqual(405, (try send(f.a, f.s.port, "POST", "/alive", f.host, "")).status);
}

test "a_stop_does_not_wait_out_the_desk_loops_pause" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var fh: FakeHost = .{};
    // a pause of 2 s here (200 ms as harness runs), so that a slow machine
    // can't be taken for the wait: waited out, a stop takes some 2 s
    desk_pause_ms = 2000;
    defer desk_pause_ms = 200;
    try withDesk(&f, &fh);
    // the desk loop is in its pause between two looks
    t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    const t0 = Io.Clock.awake.now(t.io).toMilliseconds();
    f.s.stop();
    const took = Io.Clock.awake.now(t.io).toMilliseconds() - t0;
    // (deinit stops the one it finds)
    f.s = try Server.start(t.allocator, t.io, .{ .apps_dir = f.apps_dir, .state_dir = f.state_dir, .version = "0.3.0" });
    // harness's every exit waited the pause out here
    try t.expect(took < 1000);
}

test "a_request_left_before_the_start_gets_no_code" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var fh: FakeHost = .{};
    // the desk app quit, or gave up, with its request still there
    try f.tmp.dir.createDirPath(t.io, "state");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/open-request", .data = "pid 1\n" });
    try withDesk(&f, &fh);
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/open-request", .{}));
    t.io.sleep(.fromMilliseconds(700), .awake) catch {};
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/desk-code", .{}));
    // one asked for now is answered
    _ = try enterDesk(&f);
}

test "enter_sets_a_session_cookie_once" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    // the request was taken
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/open-request", .{}));
    try t.expectEqual(303, e.entered.status);
    try expectHas(e.entered.head, "location: /desk");
    try expectHas(e.entered.head, "; Path=/; HttpOnly; SameSite=Strict");
    try t.expect(std.mem.indexOf(u8, e.entered.head, "Expires") == null);
    try t.expect(std.mem.indexOf(u8, e.entered.head, "Max-Age") == null);
    // used once: the file is gone, the code refused again
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/desk-code", .{}));
    const again = try get(f.a, f.s.port, try std.fmt.allocPrint(f.a, "/enter?code={s}", .{e.code}), f.host);
    try t.expectEqual(403, again.status);
    try t.expect(std.mem.indexOf(u8, again.head, "set-cookie") == null);
    try t.expectEqual(403, (try get(f.a, f.s.port, "/enter?code=AAAAAAAAAAAAAAAAAAAAAA", f.host)).status);
    try t.expectEqual(403, (try get(f.a, f.s.port, "/enter", f.host)).status);
    // the session opens the desk; nothing reusable was left in the data folder
    try t.expectEqual(200, (try get(f.a, f.s.port, "/desk", try std.fmt.allocPrint(f.a, "{s}{s}", .{ f.host, e.cookie }))).status);
    const tok = e.cookie["Cookie: harness_desk=".len .. e.cookie.len - 2];
    // walked through a handle opened to be read as a folder: the fixture's
    // isn't (Linux opens it O_PATH, where reading it fails with EBADF;
    // Windows refuses it)
    var root = try f.tmp.dir.openDir(t.io, ".", .{ .iterate = true });
    defer root.close(t.io);
    var it = try root.walk(f.a);
    defer it.deinit();
    while (try it.next(t.io)) |w| if (w.kind == .file) {
        const text = try root.readFileAlloc(t.io, w.path, f.a, .unlimited);
        try t.expect(std.mem.indexOf(u8, text, tok) == null);
    };
}

test "desk_paths_refuse_a_framed_app_and_need_the_cookie" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const ok = try get(a, f.s.port, "/desk/api/state?x=1", with);
    try t.expectEqual(200, ok.status);
    try t.expectEqualStrings("{\"desk\":\"state\",\"method\":\"GET\",\"query\":\"x=1\",\"body\":0,\"type\":\"\"}", ok.body);
    try expectHas(ok.head, "cache-control: no-store");
    const sent = try send(a, f.s.port, "POST", "/desk/api/send", try std.fmt.allocPrint(a, "{s}Content-Type: application/json\r\nOrigin: http://127.0.0.1:{d}\r\n", .{ with, f.s.port }), "{\"conv\":\"main\",\"text\":\"hi\"}");
    try t.expectEqual(200, sent.status);
    try expectHas(sent.body, "\"method\":\"POST\",\"query\":\"\",\"body\":27,\"type\":\"application/json\"");
    try t.expectEqual(2, fh.desk_calls);
    // no cookie, a made-up one: signed out
    const out = try get(a, f.s.port, "/desk/api/state", f.host);
    try t.expectEqual(401, out.status);
    try t.expectEqualStrings("{\"error\":\"signed out\"}", out.body);
    try t.expectEqual(401, (try get(a, f.s.port, "/desk/api/state", try std.fmt.allocPrint(a, "{s}Cookie: harness_desk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\n", .{f.host}))).status);
    try t.expectEqual(401, (try get(a, f.s.port, "/desk", f.host)).status);
    // a framed app (Origin: null), even with the cookie, and another site
    try t.expectEqual(403, (try send(a, f.s.port, "POST", "/desk/api/send", try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{with}), "{}")).status);
    try t.expectEqual(403, (try get(a, f.s.port, "/desk/api/state", try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{with}))).status);
    try t.expectEqual(403, (try send(a, f.s.port, "POST", "/desk/api/answer", try std.fmt.allocPrint(a, "{s}Origin: http://evil.test\r\n", .{with}), "{}")).status);
    try t.expectEqual(403, (try get(a, f.s.port, "/desk/avatars/butler/avatar.ini", try std.fmt.allocPrint(a, "{s}Origin: null\r\n", .{with}))).status);
    try t.expectEqual(2, fh.desk_calls);
    // an app's token reaches no desk path
    try t.expectEqual(404, (try get(a, f.s.port, try std.fmt.allocPrint(a, "/a/{s}/desk/api/state", .{&f.s.appToken("notes", "1")}), with)).status);
    try t.expectEqual(2, fh.desk_calls);
}

test "without_a_session_the_desks_pages_say_signed_out" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    // no desk here: its address is one of no page
    try expectSaid(try get(a, f.s.port, "/", f.host), 404, "<h1>Old link</h1>", old_link);
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const doc = try std.fmt.allocPrint(a, "{s}Sec-Fetch-Dest: document\r\n", .{f.host});
    const says = "Open the desk from the Gweyn Harness app.";
    // a page, asked for with and without the browser's word for one, and
    // the address alone: whole in itself, as an old link's page is
    for ([_][]const u8{ "/desk", "/desk/", "/desk?conv=main", "/desk/float", "/desk/apps/log", "/desk/apps/review/00000000000000d3", "/" }) |p| for ([_][]const u8{ f.host, doc }) |h| {
        const out = try get(a, f.s.port, p, h);
        try expectSaid(out, 401, "<div class=\"mark\">GWEYN <span>HARNESS</span></div><h1>Signed out</h1></header>", "<main><p>" ++ says ++ "</p></main>");
        try expectHas(out.head, "content-type: text/html; charset=utf-8");
        try expectHas(out.body, "<title>Signed out · Gweyn Harness</title>");
        for ([_][]const u8{ "<link", "<script", "<a ", "<img", "url(", "@import", "src=", &f.s.shell_token }) |no| try t.expect(std.mem.indexOf(u8, out.body, no) == null);
    };
    // what a page loads, or a script asks for, gets the sentence alone
    const script = try std.fmt.allocPrint(a, "{s}Sec-Fetch-Dest: script\r\n", .{f.host});
    const empty = try std.fmt.allocPrint(a, "{s}Sec-Fetch-Dest: empty\r\n", .{f.host});
    for ([_][2][]const u8{ .{ "/desk/static/desk.js", f.host }, .{ "/desk/static/desk.js", script }, .{ "/desk/avatars/butler/avatar.ini", f.host }, .{ "/desk", empty }, .{ "/desk/apps/log", empty } }) |x| {
        const out = try get(a, f.s.port, x[0], x[1]);
        try t.expectEqual(401, out.status);
        try expectHas(out.head, "content-type: text/plain; charset=utf-8");
        try t.expectEqualStrings(says, out.body);
    }
    // signed in, the address alone is the desk's
    const home = try get(a, f.s.port, "/", with);
    try t.expectEqual(303, home.status);
    try t.expect(std.mem.endsWith(u8, home.head, "\r\nlocation: /desk"));
    // any other address is an old link's still
    try expectSaid(try get(a, f.s.port, "/elsewhere", with), 404, "<h1>Old link</h1>", old_link);
}

test "desk_page_and_static_files_with_their_csp" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const o = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{f.s.port});
    const csp = try std.fmt.allocPrint(a, "content-security-policy: default-src 'none'; script-src {0s} 'wasm-unsafe-eval'; style-src {0s}; img-src {0s} blob:; font-src {0s}; media-src {0s} blob:; connect-src {0s}; worker-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'", .{o});
    for ([_][]const u8{ "/desk", "/desk/" }) |p| {
        const page = try get(a, f.s.port, p, with);
        try t.expectEqual(200, page.status);
        try expectHas(page.head, "content-type: text/html; charset=utf-8");
        try expectHas(page.head, csp);
        try expectHas(page.body, "<script type=\"module\" src=\"/desk/static/desk.js\"></script>");
        try t.expect(std.mem.indexOf(u8, page.body, "<script>") == null);
    }
    for ([_][2][]const u8{
        .{ "desk.js", "text/javascript" },
        .{ "avatar.js", "text/javascript" },
        .{ "fit.js", "text/javascript" },
        .{ "vendor/three.module.min.js", "text/javascript" },
        .{ "desk.css", "text/css" },
        .{ "fonts/chakra-petch-latin-400-normal.woff2", "font/woff2" },
        .{ "fonts/jetbrains-mono-latin-ext-500-normal.woff2", "font/woff2" },
        .{ "fonts/OFL-chakra-petch.txt", "text/plain" },
    }) |x| {
        const got = try get(a, f.s.port, try std.fmt.allocPrint(a, "/desk/static/{s}", .{x[0]}), with);
        try t.expectEqual(200, got.status);
        try expectHas(got.head, try std.fmt.allocPrint(a, "content-type: {s}", .{x[1]}));
        try expectHas(got.head, csp);
    }
    try t.expectEqual(404, (try get(a, f.s.port, "/desk/static/nothing.js", with)).status);
    try t.expectEqual(404, (try get(a, f.s.port, "/desk/static/../index.html", with)).status);
    // the stand-in's fit says it isn't there yet
    try expectHas((try get(a, f.s.port, "/desk/static/fit.js", with)).body, "export async function fit(");
    // three.js keeps its MIT notice where it's served
    try expectHas((try get(a, f.s.port, "/desk/static/vendor/three.module.min.js", with)).body, "Copyright 2010-2024 Three.js Authors");
    try expectHas((try get(a, f.s.port, "/desk/static/avatar.js", with)).body, "export async function createAvatar(");
}

/// What follows `mark` in `text`, up to `end`; "" where it isn't.
fn between(text: []const u8, mark: []const u8, end: []const u8) []const u8 {
    const at = (std.mem.indexOf(u8, text, mark) orelse return "") + mark.len;
    return text[at..std.mem.indexOfPos(u8, text, at, end) orelse text.len];
}

test "a_page_and_the_answers_it_asks_for_name_the_same_version_of_the_files" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const meta = "<meta name=\"built\" content=\"";
    const head = "\r\nx-harness-built: ";
    // the desk and the floating window have it in their head
    const v = between((try get(a, f.s.port, "/desk", with)).body, meta, "\"");
    try t.expectEqual(16, v.len);
    for (v) |c| try t.expect(std.ascii.isHex(c));
    try t.expectEqualStrings(v, between((try get(a, f.s.port, "/desk/float", with)).body, meta, "\""));
    // harness's page of apps and the page around an app, at the script that shows the bar
    for ([_][]const u8{ "/desk/apps/inbox", "/desk/apps/notes", try f.shellPath(""), try f.shellPath("log"), try f.shellPath("notes") }) |p| {
        const page = try get(a, f.s.port, p, with);
        try t.expectEqual(200, page.status);
        try t.expectEqualStrings(v, between(page.body, "/shell.js\" data-built=\"", "\"></script></body>"));
    }
    // and every answer to these pages' scripts: whatever they ask next tells it
    for ([_][]const u8{ "/desk/api/state", "/desk/api/history?conv=main", try f.shellPath("api/inbox") }) |p| {
        const got = try get(a, f.s.port, p, with);
        try t.expectEqual(200, got.status);
        try t.expectEqualStrings(v, between(got.head, head, "\r\n"));
    }
    try t.expectEqualStrings(v, between((try send(a, f.s.port, "POST", "/desk/api/send", with, "{}")).head, head, "\r\n"));
    // nobody else is told: no session, a link of another start, an app, the way in
    const old = "/s/AAAAAAAAAAAAAAAAAAAAAA/api/inbox";
    for ([_][2][]const u8{
        .{ "/desk/api/state", f.host },
        .{ "/desk", f.host },
        .{ "/desk/float", f.host },
        .{ old, f.host },
        .{ old, with },
        .{ "/elsewhere", f.host },
        .{ "/alive", f.host },
        .{ "/alive", with },
        .{ try f.appPath("notes", "1", ""), with },
        .{ try f.appPath("notes", "1", "api/info"), with },
    }) |x| {
        const got = try get(a, f.s.port, x[0], x[1]);
        try t.expect(std.mem.indexOf(u8, got.head, "x-harness-built") == null);
        try t.expect(std.mem.indexOf(u8, got.body, v) == null);
    }
    // the same files are the same version after another start
    try withHost(&f, &fh);
    try t.expectEqualStrings(v, between((try get(a, f.s.port, try f.shellPath("api/inbox"), f.host)).head, head, "\r\n"));
}

test "another_byte_in_any_file_is_another_version" {
    const one = builtOf(&.{ &.{ .{ "a.js", "let x = 1;" }, .{ "a.css", "p { }" } }, &.{.{ "b.js", "" }} });
    try t.expectEqualStrings(&one, &builtOf(&.{ &.{ .{ "a.js", "let x = 1;" }, .{ "a.css", "p { }" } }, &.{.{ "b.js", "" }} }));
    for ([_][16]u8{
        builtOf(&.{ &.{ .{ "a.js", "let x = 2;" }, .{ "a.css", "p { }" } }, &.{.{ "b.js", "" }} }),
        builtOf(&.{ &.{ .{ "a.js", "let x = 1;" }, .{ "a.css", "p { }" } }, &.{.{ "b.js", " " }} }),
        // another name; bytes that went from one file to the next; a file less
        builtOf(&.{ &.{ .{ "c.js", "let x = 1;" }, .{ "a.css", "p { }" } }, &.{.{ "b.js", "" }} }),
        builtOf(&.{ &.{ .{ "a.js", "let x = 1" }, .{ "a.css", ";p { }" } }, &.{.{ "b.js", "" }} }),
        // (the same bytes in all, one after the other)
        builtOf(&.{ &.{.{ "a.js", "let x = 1;a.cssp { }" }}, &.{.{ "b.js", "" }} }),
        builtOf(&.{ &.{ .{ "a.js", "let x = 1;" }, .{ "a.css", "p { }" } }, &.{} }),
    }) |other| try t.expect(!std.mem.eql(u8, &one, &other));
}

test "desk_files_are_served_with_caching_and_no_tricks" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    try f.tmp.dir.createDirPath(t.io, "avatars/butler");
    try f.tmp.dir.createDirPath(t.io, "desk-assets/mediapipe/wasm");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "avatars/butler/avatar.ini", .data = "[avatar]\nstill = still.jpg\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "avatars/butler/still.jpg", .data = "\xff\xd8\xffportrait" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "desk-assets/mediapipe/wasm/vision_wasm_internal.wasm", .data = "\x00asm\x01" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "desk-assets/base-head.bin", .data = "head" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "config.ini", .data = "[model]\n" });
    const still = try get(a, f.s.port, "/desk/avatars/butler/still.jpg", with);
    try t.expectEqual(200, still.status);
    try t.expectEqualStrings("\xff\xd8\xffportrait", still.body);
    try expectHas(still.head, "content-type: image/jpeg");
    try expectHas(still.head, "cache-control: private, max-age=86400");
    const tag = deskwin.etag("\xff\xd8\xffportrait");
    try expectHas(still.head, try std.fmt.allocPrint(a, "etag: {s}", .{&tag}));
    // asked again with its tag: not sent again
    const same = try get(a, f.s.port, "/desk/avatars/butler/still.jpg", try std.fmt.allocPrint(a, "{s}If-None-Match: {s}\r\n", .{ with, &tag }));
    try t.expectEqual(304, same.status);
    try t.expectEqualStrings("", same.body);
    try expectHas((try get(a, f.s.port, "/desk/avatars/butler/avatar.ini", with)).body, "still = still.jpg");
    const wasm = try get(a, f.s.port, "/desk/assets/mediapipe/wasm/vision_wasm_internal.wasm", with);
    try t.expectEqual(200, wasm.status);
    try expectHas(wasm.head, "content-type: application/wasm");
    try expectHas(wasm.head, "cache-control: private, max-age=86400");
    try t.expectEqual(200, (try get(a, f.s.port, "/desk/assets/base-head.bin", with)).status);
    // without the session, nothing
    try t.expectEqual(401, (try get(a, f.s.port, "/desk/avatars/butler/still.jpg", f.host)).status);
    // tricks
    for ([_][]const u8{
        "/desk/avatars/../config.ini",
        "/desk/avatars/butler/../../config.ini",
        "/desk/avatars/%2e%2e/config.ini",
        "/desk/avatars/Butler/still.jpg",
        "/desk/avatars/butler/",
        "/desk/avatars/butler",
        "/desk/avatars/butler/sub/still.jpg",
        "/desk/avatars/butler/.hidden.jpg",
        "/desk/avatars/butler/con.jpg",
        "/desk/assets/../config.ini",
        "/desk/assets/mediapipe/../../config.ini",
        "/desk/assets/",
        "/desk/assets/nothing.bin",
    }) |tr| {
        const got = try get(a, f.s.port, tr, with);
        if (got.status != 404) std.debug.print("{s}: {d}\n", .{ tr, got.status });
        try t.expectEqual(404, got.status);
    }
    // a link where a file was: never followed (where links can be made)
    if (f.tmp.dir.symLink(t.io, "../../config.ini", "avatars/butler/link.jpg", .{})) {
        try t.expectEqual(404, (try get(a, f.s.port, "/desk/avatars/butler/link.jpg", with)).status);
    } else |_| {}
    // past 20 MB: refused
    const big = try a.alloc(u8, max_desk_file + 1);
    @memset(big, 0);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "desk-assets/big.bin", .data = big });
    try t.expectEqual(413, (try get(a, f.s.port, "/desk/assets/big.bin", with)).status);
}

test "desk_bodies_may_be_10_mb_for_voice_and_upload_only" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const two = try a.alloc(u8, 2 << 20);
    @memset(two, 'x');
    for ([_][]const u8{ "voice?conv=main", "upload?avatar=mine&part=still&consent=yes" }) |p| {
        const got = try sendBig(a, f.s.port, "POST", try std.fmt.allocPrint(a, "/desk/api/{s}", .{p}), with, two);
        try t.expectEqual(200, got.status);
        try expectHas(got.body, "\"body\":2097152");
    }
    try t.expectEqual(413, (try sendBig(a, f.s.port, "POST", "/desk/api/send", with, two)).status);
    const over = try a.alloc(u8, max_desk_body + 1);
    @memset(over, 'x');
    try t.expectEqual(413, (try sendBig(a, f.s.port, "POST", "/desk/api/voice", with, over)).status);
    try t.expectEqual(2, fh.desk_calls);
}

test "a_signed_out_desk_call_is_refused_before_its_body_is_read" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    // asks before sending 10 MB: told no, and never told to go on
    const h = try sock.connect(t.io, "127.0.0.1", f.s.port, 2000);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 5000);
    defer sk.close();
    try sk.writer.print("POST /desk/api/upload?avatar=mine&part=still&consent=yes HTTP/1.1\r\n{s}Expect: 100-continue\r\nContent-Length: 10000000\r\n\r\n", .{f.host});
    try sk.writer.flush();
    const first = (try sk.reader.takeDelimiter('\n')) orelse return error.BadResponse;
    try expectHas(first, "HTTP/1.1 401");
    // and the connection ends there, with none of the body awaited
    const rest = try sk.reader.allocRemaining(a, .limited(1 << 20));
    try expectHas(rest, "signed out");
    try t.expect(std.mem.indexOf(u8, rest, "100 Continue") == null);
    // sent without asking: read off (not kept) and refused the same
    const two = try a.alloc(u8, 2 << 20);
    @memset(two, 'x');
    try t.expectEqual(401, (try sendBig(a, f.s.port, "POST", "/desk/api/upload?avatar=mine&part=still&consent=yes", f.host, two)).status);
    try t.expectEqual(0, fh.desk_calls);
}

/// Sends `bytes` on a connection of its own, ends the sending side, and
/// returns whatever comes back until the server closes it.
fn sendRaw(a: std.mem.Allocator, port: u16, bytes: []const u8) ![]const u8 {
    const h = try sock.connect(t.io, "127.0.0.1", port, 2000);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 5000);
    defer sk.close();
    sk.writer.writeAll(bytes) catch {};
    sk.writer.flush() catch {};
    sock.shutdownSend(h);
    // (closed with something of it unread: the answer may be lost)
    return sk.reader.allocRemaining(a, .limited(4 << 20)) catch "";
}

test "a_request_that_makes_no_sense_ends_only_its_connection" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const inbox = try std.fmt.allocPrint(a, "/s/{s}/api/inbox", .{&f.s.shell_token});
    const nobody = "/s/0000000000000000000000/api/inbox";
    for ([_][]const u8{ "", e.cookie }) |cookie| {
        const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, cookie });
        for ([_][]const u8{ "/desk", "/desk/api/send", "/enter", "/alive", "/", inbox, nobody }) |path| {
            // a HEAD that says it has a body, on a connection that is kept
            for ([_][]const u8{ "Content-Length: 0\r\n\r\n", "Content-Length: 9\r\n\r\n", "Content-Length: 9\r\n\r\n123456789", "Transfer-Encoding: chunked\r\n\r\n" }) |rest|
                _ = try sendRaw(a, f.s.port, try std.fmt.allocPrint(a, "HEAD {s} HTTP/1.1\r\n{s}{s}", .{ path, with, rest }));
            for ([_][]const u8{ "POST", "PUT", "GET", "DELETE" }) |method| {
                for ([_][]const u8{
                    // nothing at all behind the head
                    "\r\n",
                    // chunks as long as a number can say, and no chunk at all
                    "Transfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\nx",
                    "Transfer-Encoding: chunked\r\n\r\nfffffffffffffffe\r\nx",
                    "Transfer-Encoding: chunked\r\n\r\n\r\n",
                    // a body cut off
                    "Content-Length: 100\r\n\r\n{}",
                    "Transfer-Encoding: chunked\r\n\r\n64\r\n{}",
                    // a head that ends in bare line feeds
                    "A: b\n\n",
                }) |rest|
                    _ = try sendRaw(a, f.s.port, try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\n{s}{s}", .{ method, path, with, rest }));
            }
        }
        // each ended its own connection at most: harness still answers
        try t.expectEqual(200, (try get(a, f.s.port, "/alive", f.host)).status);
    }
    try t.expectEqual(200, (try get(a, f.s.port, "/desk", try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie }))).status);
}

test "a_body_left_unread_is_not_taken_for_a_request" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const inner = try std.fmt.allocPrint(a, "GET /alive HTTP/1.1\r\n{s}\r\n", .{f.host});
    for ([_][]const u8{ "HEAD", "GET" }) |method| {
        const all = try sendRaw(a, f.s.port, try std.fmt.allocPrint(a, "{s} /desk HTTP/1.1\r\n{s}{s}Content-Length: {d}\r\n\r\n{s}", .{ method, f.host, e.cookie, inner.len, inner }));
        try t.expect(std.mem.count(u8, all, "HTTP/1.1 ") <= 1);
    }
    // two requests on one connection, the first with a body, are both answered
    const both = try sendRaw(a, f.s.port, try std.fmt.allocPrint(a, "POST /desk/api/send HTTP/1.1\r\n{0s}{1s}Transfer-Encoding: chunked\r\n\r\n2\r\n{{}}\r\n0\r\n\r\n{2s}", .{ f.host, e.cookie, inner }));
    try t.expectEqual(2, std.mem.count(u8, both, "HTTP/1.1 200"));
}

/// `send` for bodies larger than the socket's buffers.
fn sendBig(a: std.mem.Allocator, port: u16, method: []const u8, path: []const u8, extra: []const u8, body: []const u8) !Got {
    const h = try sock.connect(t.io, "127.0.0.1", port, 2000);
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [64 * 1024]u8 = undefined;
    var sk: sock.Socket = undefined;
    sk.init(t.io, h, &rbuf, &wbuf, 10_000);
    defer sk.close();
    try sk.writer.print("{s} {s} HTTP/1.1\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ method, path, extra, body.len });
    sk.writer.writeAll(body) catch {};
    sk.writer.flush() catch {};
    const all = try sk.reader.allocRemaining(a, .limited(4 << 20));
    const split = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.BadResponse;
    const status = try std.fmt.parseInt(u16, all[9..12], 10);
    return .{ .status = status, .head = all[0..split], .body = all[split + 4 ..] };
}

test "the_settings_page_carries_the_photo_rules" {
    const page = deskFile("index.html").?;
    // inline beside the upload button: the file's limits, the consent line,
    // the privacy line
    for ([_][]const u8{
        "<p class=\"fine\">JPEG or PNG, up to 10 MB.</p>",
        "This is me, someone who agreed, or a made-up character.",
        "The photo stays on this computer",
        "Add an eyes-closed version",
        // behind the "i" bubbles
        "The photo is fitted onto a 3D head and becomes the whole scene: its background, hair, shoulders and lighting.",
        "These are refused, with the reason: a face turned more than about 8°, an open mouth or teeth showing, closed eyes, more than one face, a face too small to find.",
        "These fit but may look off: glasses (the eyes move behind frames drawn on the skin), hair over the eyes, cartoon or anime styles (which may not be found at all).",
        "Every portrait gets the same teeth and mouth, and turns its head a few degrees at most.",
        "Make one with an image tool: ask it to close the eyes and change nothing else. It's one image edit, not a video.",
        "It must line up with the first photo, and the desk checks this.",
        "Without it, closed eyes are drawn in the skin's tone.",
        "Play the reply",
        "Needs you",
        "Lately",
    }) |line| try expectHas(page, line);
    // what a photo should be is explained once, behind the photo's "i"; the
    // eyes-closed advice behind its own
    const photo_info = std.mem.indexOf(u8, page, "id=\"photoInfo\"").?;
    const up_controls = std.mem.indexOf(u8, page, "id=\"upControls\"").?;
    const closed_info = std.mem.indexOf(u8, page, "id=\"closedInfo\"").?;
    const closed_controls = std.mem.indexOf(u8, page, "id=\"closedControls\"").?;
    for ([_]struct { []const u8, usize, usize }{
        .{ "Facing the camera, eyes open, mouth closed.", photo_info, up_controls },
        .{ "One face, head and shoulders, wider than tall.", photo_info, up_controls },
        .{ "Recommended: the portrait rests with its eyes closed.", closed_info, closed_controls },
    }) |c| {
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, page, c[0]));
        const at = std.mem.indexOf(u8, page, c[0]).?;
        try t.expect(at > c[1] and at < c[2]);
        // in the bubble's list, not after it
        try t.expect(at < std.mem.indexOfPos(u8, page, c[1], "</ul>").?);
    }
    try t.expect(std.mem.indexOf(u8, page, "Works best without glasses.") == null);
    // the consent tick gates the upload: the button starts disabled
    try expectHas(page, "<button type=\"button\" id=\"upBtn\" class=\"btn cut-s\" disabled>Upload</button>");
    try expectHas(page, "<input type=\"checkbox\" id=\"upConsent\">");
    // no inline style or script: the CSP allows neither
    try t.expect(std.mem.indexOf(u8, page, "style=") == null);
    try t.expect(std.mem.indexOf(u8, page, "<script>") == null);
    try t.expect(std.mem.indexOf(u8, page, "http://") == null and std.mem.indexOf(u8, page, "https://") == null);
    // the script gates the upload on the tick too
    try expectHas(deskFile("desk.js").?, "upConsent");
}

test "a_code_left_by_an_earlier_start_is_gone" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "state");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "state/desk-code", .data = "AAAAAAAAAAAAAAAAAAAAAA\n" });
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 20) {
        _ = f.tmp.dir.statFile(t.io, "state/desk-code", .{}) catch break;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "state/desk-code", .{}));
    try t.expectEqual(403, (try get(f.a, f.s.port, "/enter?code=AAAAAAAAAAAAAAAAAAAAAA", f.host)).status);
}

test "an_app_opens_from_the_desk_in_its_frame" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(f.a, "{s}{s}", .{ f.host, e.cookie });
    const page = try get(f.a, f.s.port, "/desk/apps/notes", with);
    try t.expectEqual(200, page.status);
    try expectHas(page.body, try std.fmt.allocPrint(f.a, "src=\"/a/{s}/?in=page&amp;view=\"", .{&f.s.appToken("notes", "1")}));
    try expectHas(page.body, "<a href=\"/desk\">Desk</a>");
    try t.expectEqual(401, (try get(f.a, f.s.port, "/desk/apps/notes", f.host)).status);
    // an app that is not there: a page of harness's own, with the way back
    const none = try get(f.a, f.s.port, "/desk/apps/nothing", with);
    try t.expectEqual(404, none.status);
    try expectHas(none.body, "<a href=\"/desk\">Desk</a><h1>No such app</h1>");
    // the review page of a save, by the desk's own address: its session only, with the way back to it
    try f.tmp.dir.createDirPath(t.io, "ws/draft");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/app.ini", .data = "[app]\nname = notes\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/draft/index.html", .data = "<!doctype html><p>draft</p>" });
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a);
    _ = try apps.stage(t.io, f.a, f.apps_dir, f.state_dir, "notes", .{ .dir = try std.fs.path.join(f.a, &.{ root, "ws", "draft" }) }, "00000000000000d3");
    const review = try get(f.a, f.s.port, "/desk/apps/review/00000000000000d3", with);
    try t.expectEqual(200, review.status);
    try expectHas(review.body, "<a href=\"/desk\">Desk</a><h1>Review: notes v2</h1>");
    try expectHas(review.body, "&lt;p&gt;draft&lt;/p&gt;");
    try t.expectEqual(401, (try get(f.a, f.s.port, "/desk/apps/review/00000000000000d3", f.host)).status);
    const over = try get(f.a, f.s.port, "/desk/apps/review/00000000000000d4", with);
    try t.expectEqual(404, over.status);
    try expectHas(over.body, "<a href=\"/desk\">Desk</a><h1>Review</h1>");
    try expectHas(none.body, "<main><p>No app by that name. The desk lists them under Apps.</p></main>");
    try expectHas(none.head, note_csp);
    // the page of apps and an old link's page have the way back to the
    // desk only for the desk's own session
    try expectHas((try get(f.a, f.s.port, try f.shellPath(""), with)).body, "<a href=\"/desk\">Desk</a><h1>Apps</h1>");
    try t.expect(std.mem.indexOf(u8, (try get(f.a, f.s.port, try f.shellPath(""), f.host)).body, "href=\"/desk\"") == null);
    try expectHas((try get(f.a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/inbox", with)).body, "<a href=\"/desk\">Desk</a><h1>Old link</h1>");
    try t.expect(std.mem.indexOf(u8, (try get(f.a, f.s.port, "/s/AAAAAAAAAAAAAAAAAAAAAA/inbox", f.host)).body, "href=\"/desk\"") == null);
}

test "desk_assets_come_from_the_first_place_that_has_them" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDeskBundle(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    const data = "desk-assets/";
    const beside = "app/Contents/MacOS/desk-assets/";
    const bundle = "app/Contents/Resources/desk-assets/";
    // what harness ships comes first: a file put in the data folder never
    // stands in for it (the fit's script runs in the desk's origin)
    for ([_][]const u8{ data, beside, bundle }) |p| try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}a.txt", .{p}), .data = p });
    for ([_][]const u8{ data, bundle }) |p| try f.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}b.txt", .{p}), .data = p });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = data ++ "d.txt", .data = data });
    try f.tmp.dir.createDirPath(t.io, bundle ++ "mediapipe/wasm");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = bundle ++ "mediapipe/wasm/c.wasm", .data = "\x00asm bundle" });
    try t.expectEqualStrings(beside, (try get(a, f.s.port, "/desk/assets/a.txt", with)).body);
    try t.expectEqualStrings(bundle, (try get(a, f.s.port, "/desk/assets/b.txt", with)).body);
    // only the data folder has it (tools/fetch-desk-assets.sh's place)
    try t.expectEqualStrings(data, (try get(a, f.s.port, "/desk/assets/d.txt", with)).body);
    const c = try get(a, f.s.port, "/desk/assets/mediapipe/wasm/c.wasm", with);
    try t.expectEqual(200, c.status);
    try t.expectEqualStrings("\x00asm bundle", c.body);
    try expectHas(c.head, "content-type: application/wasm");
    try expectHas(c.head, "cache-control: private, max-age=86400");
    const tag = deskwin.etag("\x00asm bundle");
    try expectHas(c.head, try std.fmt.allocPrint(a, "etag: {s}", .{&tag}));
    try t.expectEqual(304, (try get(a, f.s.port, "/desk/assets/mediapipe/wasm/c.wasm", try std.fmt.allocPrint(a, "{s}If-None-Match: {s}\r\n", .{ with, &tag }))).status);
    // gone from the first place: the next one's
    try f.tmp.dir.deleteFile(t.io, beside ++ "a.txt");
    try t.expectEqualStrings(bundle, (try get(a, f.s.port, "/desk/assets/a.txt", with)).body);
    try f.tmp.dir.deleteFile(t.io, bundle ++ "a.txt");
    try t.expectEqualStrings(data, (try get(a, f.s.port, "/desk/assets/a.txt", with)).body);
    try t.expectEqual(404, (try get(a, f.s.port, "/desk/assets/none.txt", with)).status);
    // avatars stay the data folder's alone
    try f.tmp.dir.createDirPath(t.io, "app/Contents/MacOS/avatars/me");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "app/Contents/MacOS/avatars/me/avatar.ini", .data = "[avatar]\n" });
    try t.expectEqual(404, (try get(a, f.s.port, "/desk/avatars/me/avatar.ini", with)).status);
}

test "desk_assets_without_a_binary_folder_are_the_data_folders" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alone = try assetDirs(a, "/data", "");
    try t.expectEqual(1, alone.len);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/data", "desk-assets" }), alone[0]);
    // shipped places first, the data folder's last
    const dirs = try assetDirs(a, "/data", "/opt/x/Contents/MacOS");
    try t.expectEqual(3, dirs.len);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/opt/x/Contents/MacOS", "desk-assets" }), dirs[0]);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/opt/x/Contents", "Resources", "desk-assets" }), dirs[1]);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/data", "desk-assets" }), dirs[2]);
    // a binary outside an app bundle: no Resources beside its folder
    const plain = try assetDirs(a, "/data", "/usr/local/bin");
    try t.expectEqual(2, plain.len);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/usr/local/bin", "desk-assets" }), plain[0]);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ "/data", "desk-assets" }), plain[1]);
}

test "fit_files_are_judged_as_they_are_served" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const dirs = try assetDirs(a, try std.fs.path.join(a, &.{ root, "data" }), try std.fs.path.join(a, &.{ root, "bin" }));
    // in the data folder alone (the last place looked in)
    for (fit_files) |rel| {
        const p = try std.fs.path.join(a, &.{ dirs[1], rel });
        try Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(p).?);
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = "x" });
    }
    try t.expect(std.mem.endsWith(u8, std.fs.path.dirname(dirs[1]).?, "data"));
    try t.expect(fitFilesThere(t.io, a, dirs));
    // an oversized copy in the first place answers 413, so it isn't there
    const big = try a.alloc(u8, max_desk_file + 1);
    @memset(big, 0);
    try Io.Dir.cwd().createDirPath(t.io, dirs[0]);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ dirs[0], "base-head.bin" }), .data = big });
    try t.expect(!fitFilesThere(t.io, a, dirs));
}

// The parts of the desk page that hold a press or an Enter back until the
// owner can have seen what it does, one by one: none of them goes unnoticed.
test "desk_a_press_or_an_enter_does_only_what_stood_there_long_enough" {
    const js = deskFile("desk.js").?;
    // K18-3 and its approvals: what the line over the message field hasn't
    // named long enough takes no Enter, and the words stay where they are
    try expectHas(js, "  const to = namedBy(text);\n  if (lineDue(text, to)) return;\n  fieldHead = \"\";");
    try expectHas(js, "  if (!back && lineNow.hold && tooSoon(lineNow.at)) return true;\n");
    // (a question's line comes by a timer after its half second: until it stands there, for that item, and was drawn, the words answer nothing)
    try expectHas(js, "  if (to && !back && (lineNow.does !== to.key || !$(\"denyNote\").textContent)) return true;\n  if (to) return pressAt() < lineNow.at;");
    try expectHas(js, "  if (!meant.it || meant.it.secret || meant.it.conversation !== S.conv) return false;\n  if (meant.read) return true;");
    try expectHas(js, "  return openItems().some((box) => keyOf(box.it) === meant.key && (fresh ? inView(box).some((t) => t.first || t.line || t.end) : inView(box).every((t) => t.first && t.end)));");
    // its time counts from its first frame: of a new approval, and of the
    // change when what it named has closed
    try expectHas(js, "  Object.assign(line, { hold, at: Infinity });\n  requestAnimationFrame(() => {\n    line.at = Date.now();\n  });");
    try expectHas(js, "  const now = still ? again.key : n > 0 ? denied.key : meant.read ? meant.key : \"\";\n  const does = said || n > 0 || now === lineNow.does ? now : \"\";");
    try expectHas(js, "  if (same && (due || (!lineNow.back && does === lineNow.does && S.conv === lineNow.conv))) return;");
    try expectHas(js, "  const turns = S.conv === lineNow.conv && ((!!lineNow.does && does !== lineNow.does) || (lineNow.hold && !lineNow.back && tooSoon(lineNow.at)));");
    // L1: words that come back into the field bring along what their line said,
    // and go nowhere until it is known whether that still holds
    try expectHas(js, "  const due = lineNow.back && S.conv === lineNow.conv && (!S.data || (!said && meant.key === lineNow.does));");
    try expectHas(js, "  if (due) return;\n  lineNow = { does, conv: S.conv };");
    try expectHas(js, "  if (line.back) return;\n");
    try expectHas(js, "  const does = lineNow.conv !== conv ? \"\" : lineNow.does || (lineNow.hold && tooSoon(lineNow.at) ? \"closed\" : \"\");");
    try expectHas(js, "  if (d.does) lineNow = { does: d.does, conv: S.conv, hold: true, at: Infinity, back: true };\n  setField(d.text);");
    try expectHas(js, "    if (does) lineAnew(true);\n");
    try expectHas(js, "    drafts.set(conv, { ...putBack(text, had.text, had.head), why, does: does || had.does });");
    try expectHas(js, "for (const [conv, title, text, after, shown, does] of list(\"way\")) {");
    try expectHas(js, "does: to ? to.key : \"\", sent: false };");
    try expectHas(js, "  lineNow = { does, conv: S.conv };\n  lineAnew(turns || (n > 0 && Date.now() - denied.at < 500));");
    try expectHas(js, "    // (its line went with these words: the next ones are held by none)\n    lineNow = { does: \"\", conv: S.conv, hold: false, at: 0 };");
    try expectHas(js, "  if (all ? lineNow.does : lineNow.hold && Date.now() - lineNow.at < 500) lineAnew(true);");
    // D18-3: words that came back go where the line says, once it has said so
    // for half a second
    try expectHas(js, "const lineStood = () => !!turned.key && !tooSoon(turned.at);");
    try expectHas(js, "  if (again && !lineStood()) return again;");
    try expectHas(js, "    turned = { key, read: !!key, at: Infinity };\n    if (key) meantShown(turned);\n  } else if (lineStood()) resend = null;");
    // D18-1: every way the open questions can lie has its sentence
    try expectHas(js, "  else if (asks.length > 1) said = \"This answers none of the open questions. Answer each on its card.\";");
    try expectHas(js, "  else if (meant.it && meant.it.secret) said = \"This doesn't answer the open question. Answer it on its card.\";");
    try expectHas(js, "(asks.some((it) => it.secret) ? \" A password or code goes on its card.\" : \"\");");
    // R18-10: the browser keeps, corrects and capitalises nothing of a secret
    try expectHas(js, "    if (it.secret) for (const [k, v] of Object.entries({ autocomplete: \"off\", spellcheck: \"false\", autocapitalize: \"off\" })) input.setAttribute(k, v);");
    // the dots of an answer whose reply was lost go once facts asked for after
    // that say that harness hasn't got it
    try expectHas(js, "  for (const i of document.querySelectorAll(\".item:not(.sent):not(.gone) .answer input.withheld\")) if (asked >= i.known) i.classList.remove(\"withheld\");");
    try expectHas(js, "  answersOver(asked);\n  withheldOver(asked);");
    // N5: the number behind /answer is read as harness reads it
    try expectHas(js, "  const id = /^\\+?\\d[\\d_]*$/.test(first) ? Number(first.replace(/\\D/g, \"\")) : null;");
    // (digits are the number for what is withheld, whatever follows them)
    try expectHas(js, "  const slip = /^(\\+?\\d+)[^\\d \\t\\r\\n\\u00a0\\u2000-\\u200a\\u202f\\u3000]/.exec(behind)?.[1];");
    try expectHas(js, "  if (slip && asks !== false) return asks ? \"/answer \" + slip + \" (withheld)\" : \"/answer (withheld)\";");
    try expectHas(js, "[behind.split(/\\s+/)[0], /^\\+?\\d*/.exec(behind)[0]].includes(withheld[2])");
    // K18-2: an item that goes leaves the one being read where it is
    try expectHas(js, "  settled(() => keepRead(list, () => {");
    try expectHas(js, "  const were = (v.far > 0 && !gliding() ? [...list.querySelectorAll(\".item\")] : []).map((box) => {");
    try expectHas(js, "  change();\n  const boxes = [...list.querySelectorAll(\".item\")];");
    try expectHas(js, "  const read = were.filter((w) => w.now && w.seen > 0 && (w.on || w.whole || w.seen > most)).sort((a, b) => b.on - a.on || b.seen - a.seen)[0];");
    try expectHas(js, "  const to = stays || (most > 0 && next);\n  if (!to) return;");
    try expectHas(js, "  const by = stays ? top - stays.top : Math.min(0, top - v.from);");
    try expectHas(js, "    v.by ? (v.by.scrollTop += by) : window.scrollBy(0, by);");
    try expectHas(js, "    box.style.overflowAnchor = \"none\";");
    try expectHas(js, "  readKept = { box: to.now, read: !!stays };");
    // (one answered here and scrolled on from since moves nothing as it goes,
    // still partly in view or not: the larger part of the view stays)
    try expectHas(js, "  const end = { now: after, top: topOf(after) };\n  change();");
    try expectHas(js, "  const past = !read && rested.far && went.some((w) => goneOn(w.box.it));\n  if (past && v.to - went[went.length - 1].foot <= went[0].top - v.top) return;\n  const stays = read || (past && (next || end));");
    // S2: after an answer the pointer rests on what the page scrolls under it, or
    // has gone on, and then the next key brings the item into view first
    try expectHas(js, "  rested = { it: box && box.it, at: pointerAt, gone: false, far: false };\n  handAt = -Infinity;");
    // (a hand at rest trembles by a few pixels: as many are no going on)
    try expectHas(js, "  if (at && from ? Math.hypot(at[0] - from[0], at[1] - from[1]) > 6 : at || from) rested.gone = true;");
    // L2: nor does anything move under one who has scrolled on since; what the
    // page scrolls itself is no such scroll
    try expectHas(js, "for (const on of [\"wheel\", \"touchmove\", \"keydown\"]) addEventListener(on, (e) => {\n  if (on !== \"keydown\" || /^( |Page(Up|Down)|Home|End|Arrow(Up|Down))$/.test(e.key)) handAt = performance.now();\n}, { capture: true, passive: true });");
    try expectHas(js, "  if (!own && at !== farAt && !gliding() && performance.now() - handAt < 500) rested.far = true;\n  farAt = at;");
    try expectHas(js, "addEventListener(\"scroll\", () => theirs(), true);");
    try expectHas(js, "  moved();\n  theirs();\n  const was = new Map();");
    try expectHas(js, "  const by = scrolls().map((to, i) => to - from[i]);\n  theirs(!own);");
    try expectHas(js, "const goneOn = (it) => !!rested.it && keyOf(rested.it) === keyOf(it) && (rested.far || (rested.gone && !keyed));");
    try expectHas(js, "  const on = goneOn(box.it);");
    try expectHas(js, "  aside = \"\";\n  if (!its) return;\n  const top = box.getBoundingClientRect().top;\n  intoView(box);");
    // DR-1: an "Undo" that asks and was moved takes no press for half a second
    try expectHas(js, "    // on its way before the question was there, or was where it is now\n    shoved();\n    if (tooSoon(b.settledAt)) return;");
    try expectHas(js, "    if (!armed || !b.isConnected) return;\n    shoved();\n    requestAnimationFrame(watch);");
    // and a press on its way to answers that have gone does nothing to what
    // lies there now: for half a second, along with what the owner scrolls, and
    // until that press is over
    try expectHas(js, "  holdPlaces(stoodAt.filter(([r, x]) => x && (!r.isConnected || shifted(was.get(r), seenAt(r)))).map(([, x]) => x));");
    try expectHas(js, "  for (const x of places) x.far = x.far.map((far, i) => far + by[i]);");
    try expectHas(js, "  for (const x of more) places.push(Object.assign(x, { far, at: Infinity }));\n  requestAnimationFrame(() => {\n    for (const x of more) x.at = Date.now();\n  });");
    try expectHas(js, "function strays(e) {\n  const on = e.target.closest?.(CONTROLS);");
    try expectHas(js, "  if (!on || on.closest(\".choices, .actions, dialog\")) return false;");
    // (by when the press was made, also when a busy page gets to it late)
    try expectHas(js, "  const made = Date.now() - performance.now() + e.timeStamp;\n  return places.some((x) => {");
    try expectHas(js, "  places = places.filter((x) => Date.now() - x.at < 5000);");
    try expectHas(js, "    return made - x.at < 500 && e.clientX >= x.left && e.clientX <= x.right && e.clientY >= x.top - up && e.clientY <= x.foot - up;");
    try expectHas(js, "for (const on of [\"pointerdown\", \"pointerup\", \"pointercancel\", \"mousedown\", \"click\"]) addEventListener(on, (e) => {\n  if (on === \"pointerdown\" && !e.button) straying = strays(e) ? { id: e.pointerId, up: Infinity } : null;");
    try expectHas(js, "    if (e.pointerId === straying.id) straying.up = e.timeStamp;");
    try expectHas(js, "  if (e.timeStamp - straying.up > 500) return void (straying = null);\n  if (on !== \"pointerdown\") e.preventDefault();\n  e.stopPropagation();\n  if (on === \"click\" && e.pointerId === straying.id) straying = null;\n}, true);");
    // D18-2: a message's own button that gives way leaves the focus on the message
    try expectHas(js, "      const own = (old === active && old.matches(\".msg\")) || (at >= 0 && !!old.of && !made.of && !!active.closest(\".choices\"));\n      if (own) refocus = { made };");
    try expectHas(js, "    if (to === refocus.made) to.tabIndex = -1;");
    // R18-4: what came of a press comes into view
    try expectHas(js, "function outcomeShown(what) {\n  const log = $(\"log\");");
    try expectHas(js, "    log.scrollTop += off(l.top + 16, Math.min(l.top + logRoom(), l.bottom - 16));");
    try expectHas(js, "    window.scrollBy(0, off(v.top + 8, v.foot - 8));\n  }, true);");
    try expectHas(js, "      if (seen && msgRow(m.id)) outcomeShown(saidOf(msgRow(m.id)));");
    try expectHas(js, "  if (seen) outcomeShown(saidOf(row()));");
    try expectHas(js, "  for (const [m, was] of came) outcomeShown(wordsNew(msgRow(m.id), m, was));");
    // S18-1, S18-2: a list of Settings drawn anew stays under what the owner
    // is at over it
    try expectHas(js, "  const at = overList(list);\n  const stood = pane.scrollTop;");
    try expectHas(js, "    pane.scrollTop = stood;\n    pane.scrollTop += at.getBoundingClientRect().top - was;");
    try expectHas(js, "  if (its.contains(bubbleOf)) return bubbleOf;\n  return its.contains(at) && !list.contains(at) && at.getClientRects().length && !outOfView(at) ? at : null;");
    // b9: a layout told of a second time changes nothing
    try expectHas(js, "  if (e.matches === wasNarrow) return;");
    // the card under the edge keeps its place, and is brought into view when a
    // new size has put it out of view
    try expectHas(js, "&& midSeen(a) && !reading(a) && !(a.matches(\".item\") && topOf(a) < sideView().top);");
    try expectHas(js, "  const was = s.at !== null && s.size === windowSize();");
}

test "desk_assets_never_leave_their_places" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDeskBundle(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "app/Contents/MacOS/secret.txt", .data = "binary's folder" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "app/Contents/Resources/secret.txt", .data = "resources" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "config.ini", .data = "[model]\n" });
    for ([_][]const u8{
        "/desk/assets/../secret.txt",
        "/desk/assets/../../MacOS/secret.txt",
        "/desk/assets/%2e%2e/secret.txt",
        "/desk/assets/..%2fsecret.txt",
        "/desk/assets/mediapipe/../../secret.txt",
        "/desk/assets//secret.txt",
        "/desk/assets/\\..\\secret.txt",
    }) |tr| {
        const got = try get(a, f.s.port, tr, with);
        if (got.status != 404 and got.status != 400) std.debug.print("{s}: {d}\n", .{ tr, got.status });
        try t.expect(got.status == 404 or got.status == 400);
        try t.expect(std.mem.indexOf(u8, got.body, "resources") == null and std.mem.indexOf(u8, got.body, "binary's") == null);
    }
    // a link in a later place: never followed (where links can be made)
    if (f.tmp.dir.symLink(t.io, "../../../config.ini", "app/Contents/Resources/desk-assets/link.txt", .{})) {
        try t.expectEqual(404, (try get(a, f.s.port, "/desk/assets/link.txt", with)).status);
    } else |_| {}
    if (f.tmp.dir.symLink(t.io, "..", "app/Contents/MacOS/desk-assets/up", .{})) {
        try t.expectEqual(404, (try get(a, f.s.port, "/desk/assets/up/secret.txt", with)).status);
    } else |_| {}
    // past 20 MB in a later place: refused
    const big = try a.alloc(u8, max_desk_file + 1);
    @memset(big, 0);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "app/Contents/MacOS/desk-assets/big.bin", .data = big });
    try t.expectEqual(413, (try get(a, f.s.port, "/desk/assets/big.bin", with)).status);
}

test "the_desk_takes_no_press_on_answers_that_were_just_made_or_moved" {
    // A press already on its way (a second click, a key held down) must not
    // land on an answer that has just appeared or moved, whatever sent it:
    // each page holds such a row for half a second, and after an answer the
    // focus goes to the next item's box, never to one of its buttons.
    const js = deskFile("desk.js").?;
    try expectHas(js, "return !!r && tooSoon(heldAt(r, own));");
    // (counted from where the press began: one held down until the half
    // second is over answers nothing, and a key's repeats press nothing)
    try expectHas(js, "const pressAt = () => Math.min(Date.now(), ...pressing.values(), ...presses.map((x) => x.at));");
    try expectHas(js, "const tooSoon = (at) => pressAt() - at < 500;");
    try expectHas(js, "if (pressOf(e) && !e.repeat && !(e.button || e.metaKey)) pressing.set(pressOf(e), Date.now());");
    // (each press by its own beginning, also one that is no new press of the
    // pointer; it counts on the answer it began on, in view then, and one
    // whose beginning isn't known gives nothing. A screen reader's, or a
    // script's, has none)
    try expectHas(js, "if (!k || same || e.repeat || e.button || (e.metaKey && on === \"keydown\")) return;");
    try expectHas(js, "begun.set(k, { at: Date.now(), on: b, hid: !!box && !inSight(box, b), held: !!row && Date.now() - heldAt(row) < 500, over: false });");
    try expectHas(js, "addEventListener(\"click\", (e) => { presses = pressesOf(e, e.target.closest?.(\"button\")); byKey = !e.detail; }, true);");
    try expectHas(js, "if (!pressOf(e) || !(e.repeat || e.metaKey) || !e.target.closest?.(\"#needs, #log\")) return;");
    try expectHas(js, "if (!e.target.closest(\"button\") && !(e.repeat && e.key === \"Enter\")) return;");
    try expectHas(js, "if (e.key === \" \" && !pressing.has(\" \") && e.target.closest?.(\"#needs button, #log button\")) e.preventDefault();");
    try expectHas(js, "    const here = inSight(box, pressed) && !presses.some((x) => x.hid);");
    // (one the answers were moved under is told so at its end, and only that one)
    try expectHas(js, "const MOVED = \"The answers moved. Press again.\";");
    try expectHas(js, "if (!row || x.held || e.key === \"Enter\") return;");
    try expectHas(js, "if (x.at <= Math.max(row.movedAt || 0, row.rolledAt || 0) && link === \"ok\" && !box.matches(\".sent, .gone\")) say(box, MOVED);");
    try expectHas(js, "if (TOLD.includes(line)) say(box, line === UNSEEN && box.far ? UNSIGHTED : \"\");");
    try expectHas(js, "if (link !== \"ok\" || box.classList.contains(\"sent\") || answered.has(keyOf(it)) || unsettled(pressed)) return;");
    try expectHas(js, "if (link !== \"ok\" || pushed.has(of) || unsettled(pressed)) return;");
    // every row a change made or moved is held, one that comes on again with
    // the link and one an opened or folded text moved too
    try expectHas(js, "  steady(change, otherwise, true);\n}");
    try expectHas(js, "    stay(change, otherwise, first);\n    if (still) rest.far = sideView().far;\n  }, S.drawn);\n}");
    // (also one something else moved: looked for once a frame, and at the press itself)
    try expectHas(js, "  // (what has moved since the last drawing too)\n  moved();\n  if (presses.some((x) => x.on !== b)) return true;");
    // what the browser scrolls by itself, to the caret or to what the Tab key comes to, is held as any other move; only
    // the field's own Enter isn't
    try expectHas(js, "const heldAt = (r, own) => Math.max(r.settledAt || 0, own ? 0 : r.rolledAt || 0);");
    try expectHas(js, "const own = byKey && document.activeElement === rolledTo && b.closest(\".answer\")?.querySelector(\"input\") === rolledTo;");
    try expectHas(js, "else if (showing && gone) {\n      r.rolledAt = Infinity;");
    // (the half second counts from the first frame that shows the row: a hidden window draws none)
    try expectHas(js, "r.settledAt = Infinity;\n  if (shown) dim(r);\n  fromShown(r);");
    try expectHas(js, "if (unshown.size === 1) requestAnimationFrame(nowShown);");
    try expectHas(js, "if (r[at] === Infinity) r[at] = now;");
    try expectHas(js, "if (!document.hidden) return;\n  for (const r of document.querySelectorAll(\".choices, .actions, .away, #chgList li, #chgList .armed\")) {");
    // (what a new size of the window moved on the screen as well, sideways too and zoomed into; not the reader's pinch)
    try expectHas(js, "windowIs = [page.clientWidth, page.clientHeight].join();");
    try expectHas(js, "const shoved = Math.abs(was.get(r)[by] - now[by]) >= 2 || (gone && size !== windowIs) || glides;");
    try expectHas(js, "    if (shoved) holdMoved(r, S.drawn);");
    // (what the page scrolls itself as the window changes its size is held as well, and so are the answers the focus is handed to)
    try expectHas(js, "  heldRows(() => {\n    if (up) box ? (box.scrollTop = rest.home)");
    try expectHas(js, "midSeen(s.a))) spotBack(s);\n    if (free) rest.far = sideView().far;\n  }, S.drawn);");
    try expectHas(js, "  toSpot();\n  if (row) holdMoved(row, S.drawn);");
    // (words handed back to the chat are never written over the ones there)
    try expectHas(js, "if (!to || typed(card)) return;");
    // (nor is a list older than an Undo drawn after it)
    try expectHas(js, "listStale = listWaits.delete($(\"chgList\")) || listAsks > 0;");
    try expectHas(js, "addEventListener(\"beforeinput\", shows, true);");
    // (so is a script's focus; the pointer's own scrolls nothing)
    try expectHas(js, "if (!pressing.has(\"pointer\") || begun.get(\"pointer\")?.over) twoFrames(); }, true);");
    // a place is where it is seen: zoomed into the page, a pan moves every row on screen and none in the page
    try expectHas(js, "return { x: (q.left - v.offsetLeft) * v.scale, y: (q.top - v.offsetTop) * v.scale };");
    // (the lines over the log's foot take room from it, and give it back)
    try expectHas(js, "settled(...logDrawn(change, () => end));");
    try expectHas(js, "if (to === \"ok\") hold(r, true);");
    try expectHas(js, "    heldRows(change, true);");
    // ("Show less", on a closed item, is the owner's own press: the item is brought into view, the panel isn't set down for it)
    try expectHas(js, "      steady(flip);");
    try expectHas(js, "      if (sideOff) sideSet(0);");
    try expectHas(js, "d.closest(\".item\").firstElementChild.scrollIntoView({ block: \"nearest\" });");
    try expectHas(js, "if (next) next.tabIndex = -1;");
    // the focus the page moves itself scrolls nothing under a hand on the
    // pointer; from the keyboard its new place comes into view, and what that
    // moves is held. Every such move of the chat and the items goes this way
    try expectHas(js, "  e.focus({ preventScroll: true });");
    try expectHas(js, "  if (!on && (keyed || next)) intoView(e);");
    try expectHas(js, "const intoView = (e) => heldRows(() => frameOf(e).scrollIntoView({ block: \"nearest\" }), true);");
    // after an answer with the mouse: brought into view only for a pointer that hasn't moved since; else the next key does it, and nothing besides
    try expectHas(js, "  if (at && from ? Math.hypot(at[0] - from[0], at[1] - from[1]) > 6 : at || from) rested.gone = true;");
    try expectHas(js, "  if (e.key !== \"Tab\" && Math.abs(box.getBoundingClientRect().top - top) >= 2) e.preventDefault();");
    try expectHas(js, "    next = same || near.find((x) => !x.matches(\".gone\")) || near[0];");
    // a field that gets the focus or is typed into comes into view with its whole ring; one that is pressed, once the press is over; zoomed in, the view is the owner's
    try expectHas(js, "const frameOf = (e) => e.closest(\"#compose .field\") ? $(\"compose\") : e;");
    try expectHas(js, "(globalThis.visualViewport && visualViewport.scale > 1.01)) return;\n  const frame = frameOf(e);\n  if (frame.offsetHeight > innerHeight || ringInView(frame)) return;\n");
    // what that moves is held as the browser's own scroll is: the Enter of the field typed in isn't; and a field in view stays
    try expectHas(js, "  shows();\n  roomUnder(frame);\n  frame.scrollIntoView({ block: \"nearest\" });\n  moved();\n}");
    // in a pane too low for a long field with its buttons, the field itself comes first: its first lines don't go up behind the tabs
    try expectHas(js, "  roomUnder(e.target);\n  e.target.scrollIntoView({ block: \"nearest\" });");
    try expectHas(js, "if (room < under) e.style.scrollMarginBottom = `${Math.max(0, room)}px`;");
    // a bubble's least height is no more than what is left of the pane
    try expectHas(js, "Math.min(least, Math.max(56, view.bottom - 4 - box.top))");
    try expectHas(js, "return r.top - 4 >= clear.under && r.bottom + 4 <= clear.foot;");
    try expectHas(js, "  if (keyed && e.target !== fieldLeft) fieldShown();");
    try expectHas(js, "addEventListener(\"click\", (e) => { if (e.target === document.activeElement) fieldShown(); });\naddEventListener(\"input\", fieldShown);");
    try expectHas(js, "goTo(next || (list === $(\"needs\") ? $(\"needsH\") : $(\"msg\")), !!next, on);");
    try expectHas(js, "  aside = next && on ? keyOf(next.it) : \"\";");
    try expectHas(js, "      else goTo(input);");
    try t.expect(std.mem.indexOf(u8, js, "$(\"msg\").focus(") == null);
    try t.expect(std.mem.indexOf(u8, js, "querySelector(\".choices button, .choices input\")") == null);
    // "Dismiss" on a closed item's refusal takes no press in its first half
    // second either: a key held down on the answer must not put it away unread
    try expectHas(js, "hold(away);");
    try expectHas(js, "if (tooSoon(away.settledAt)) return;");
    const float = deskFile("float.js").?;
    try expectHas(float, "const fresh = () => Date.now() - drawnAt < 500;");
    try expectHas(float, "if (early(e, drawnAt) || answering || hold) return;");
    try expectHas(float, "if (early(e, endedAt)) return;");
    // (from the first frame that shows them: a hidden window draws none)
    try expectHas(float, "drawnAt = Infinity;\n  $(\"need\").classList.add(\"settling\");");
    try expectHas(float, "if (movedAt === Infinity) movedAt = now;\n  if (drawnAt !== Infinity) return;\n  drawnAt = now;");
    try expectHas(float, "if (fresh()) settle();\n});");
    // answers that moved on the screen or came on again are new ones; an
    // urgent item waits while the hand is on the answers of the one shown;
    // an answered item's box waits for a read made after the answer
    // (so is what the browser scrolls, or in a zoomed page pans, to where the
    // Tab key or a script's focus goes; the owner's own scroll or pan isn't)
    try expectHas(float, "return [$(\"need\").scrollTop, v.offsetLeft, innerHeight - v.offsetTop - v.height].map((n) => n * v.scale);");
    try expectHas(float, "if (!shifted(stoodAt, now)) return;\n  stoodAt = now;\n  settle();\n  movedAt = drawnAt;");
    // (Tab compares too, and never only takes the places anew: it may come
    // between the window's new size and its `resize`)
    try expectHas(float, "if (e.key !== \"Tab\") return;");
    try expectHas(float, "  rolled();\n  twoFrames();\n}, true);");
    try expectHas(float, "if (!pressing.has(\"pointer\") || begun.get(\"pointer\")?.on !== e.target) twoFrames(); }, true);");
    try expectHas(float, "function ownRoll() {\n  if (!showing) stoodAt = seenAt();\n}");
    try expectHas(float, "if (showing) rolled();\n  const b = e.target.closest?.(\".choices button\");\n  begun.set(k, ");
    try expectHas(float, "if (c && rowWas.id === shownId && Math.abs(up - rowWas.up) > 1) {\n    settle();\n    movedAt = drawnAt;");
    // (and those a new size of the window put elsewhere on the screen, zoomed into; not the reader's pinch)
    try expectHas(float, "if (zoomedTo().by === 1 || !shifted(stoodAt.slice(1), seenAt().slice(1))) return;\n  settle();\n  movedAt = drawnAt;");
    try expectHas(float, "  fitHeight();\n  sized();");
    // (and where the app puts the window lower, or higher again)
    try expectHas(float, "window.footMoved = (px) => {\n  if (point) point.up += px;\n  settle();\n  movedAt = drawnAt;\n  left();\n};");
    try expectHas(float, "if (offBefore && !off) settle();");
    try expectHas(float, "waits = at > 0 && handOn();");
    try expectHas(float, "if (hold && hold.over && asked > hold.at) {");
    // an item that closes under the hand keeps its box without its answers,
    // and says how it closed as harness recorded it, until the pointer has
    // left it or "Dismiss"; what is drawn after it is new, whatever its number
    try expectHas(float, "const c = S.closed.find((x) => sameItem(x, shownItem));");
    try expectHas(float, "const text = !c || (c.said === \"Answered elsewhere.\" && sameItem(unsure, shownItem)) ? \"It is closed.\" : c.said;");
    try expectHas(float, "if ((o && o.gone) || (!focus && !handOn())) return;");
    try expectHas(float, "if (o && o.hover && !focusIn() && !under($(\"need\"))) putAway(shownId);");
    try expectHas(float, "const same = it && shownId === it.id && sameWords(it, shownItem) && (!!closed || kept.get(it.id) === read);");
    // an answer names the item it was given to, not its number alone
    try expectHas(float, "post(\"answer\", { id: it.id, created: it.created, key: c.key, text: null })");
    try expectHas(float, "if (e.pointerType === \"touch\") setTimeout(away, 0);");
    // the drag area is no place: Windows doesn't say when the pointer leaves from there
    // (kept as a place on the screen: a pan or a pinch puts something else under it)
    try expectHas(float, "point = drag ? null : { x: (e.clientX - z.left) * z.by, up: (z.foot - e.clientY) * z.by };");
    try expectHas(float, "document.elementFromPoint(z.left + point.x / z.by, z.foot - point.up / z.by);");
    // a reply stands over the item, and the page on the window's lower edge,
    // the one the app holds still: its coming and going moves no answer
    const small = deskFile("float.html").?;
    try t.expect(std.mem.indexOf(u8, small, "id=\"said\"").? < std.mem.indexOf(u8, small, "id=\"need\"").?);
    try expectHas(deskFile("float.css").?, "justify-content: flex-end; height: 100%; }");
}

test "the_desk_allows_nothing_unread_and_by_no_answer_that_is_out_of_sight" {
    const js = deskFile("desk.js").?;
    const css = deskFile("desk.css").?;
    // An answer that allows something is taken when the first and the last
    // line of each of the item's texts have been in view since it came with
    // these words: read stays read, another text or another item under the
    // same number starts anew
    try expectHas(js, "const isRead = (box) => [false, true].some((other) => seenOf(box, other).every((m) => m.to && m.end));");
    try expectHas(js, "JSON.stringify([$(\"log\").contains(box) !== !!other, ...[\"id\", \"created\", \"kind\", \"title\", \"body\", \"draft\"].map((k) => box.it[k])]);");
    try expectHas(js, "const texts = (box) => [...box.children].filter((x) => x.matches(\".title, .body\"));");
    // (kept for as long as the item is open, and no longer)
    try expectHas(js, "  for (const key of read.keys()) if (!open.has(JSON.parse(key)[1])) read.delete(key);");
    // (in view: on a page that is shown, under the title, over the foot, with nothing over the line)
    try expectHas(js, "  if (looking || document.hidden) return;");
    try expectHas(js, "const shown = (y, q) => y >= from - 1.5 && y + line <= foot + 1.5 && e - l > 4 && (!q || (q.height > 0 && q.left >= left - 1 && q.right <= right + 1)) &&");
    // (in the part of the window that is seen, zoomed in too)
    try expectHas(js, "top: Math.max(r.top, v.top), foot: Math.min(rest, v.foot), left: Math.max(r.left, v.left), right: Math.min(r.right, v.right),");
    // (never in the middle of a drawing: with the frame, and again once it is on screen)
    try expectHas(js, "onScreen.port1.onmessage = () => { if (toJudge) judge(); };");
    // (a look whose message is late is judged with the next frame, before another is taken)
    try expectHas(js, "    onScreen.port2.postMessage(0);\n    requestAnimationFrame(() => { if (toJudge) judge(); });");
    try expectHas(js, "    looking = false;\n    if (toJudge) judge();\n    moved();\n    before = looked;");
    const over = std.mem.indexOf(u8, js, "function lookOver() {").?;
    try t.expect(std.mem.indexOfPos(u8, js, over, "  requestAnimationFrame(() => {").? < std.mem.indexOfPos(u8, js, over, "isRead(box) || gliding() || performance.now() < spotEnd ? [] : inView(box)").?);
    try expectHas(js, "if (had.end) [m.end, m.up] = [true, Math.max(from, had.from)];");
    // (lines the page itself moved past are none that were seen: by any change
    // of its own but the owner's step through the text, by the browser's scroll
    // to a field or to what Tab goes to, and while the page glides)
    try expectHas(js, "if (m.to && m.to < v.last && from > m.to) m.to = seen.rose || other ? 0 : m.to;");
    // (nor does an end seen first stand for the lines above it that the page
    // moved past: what is in view joins it only upward, line by line)
    try expectHas(js, "if (m.end && till < m.up) m.end = !seen.sank && !other;");
    try expectHas(js, "if (had.line && had.to >= m.up) m.up = Math.min(m.up, Math.max(from, had.from));");
    try expectHas(js, "  if (own) change();\n  else passing(change);\n");
    try t.expectEqual(1, std.mem.count(u8, js, "}, true, true);"));
    try expectHas(js, "if (box && (shoved || showing || gliding())) passed(seenOf(box), was.get(r).seen.y - now.seen.y);");
    try expectHas(js, "  if (up > 2) seen.rose = true;\n  if (up < -2) seen.sank = true;\n");
    try expectHas(js, "isRead(box) || gliding() || performance.now() < spotEnd ? [] : inView(box)");
    // wrapped otherwise, what was read is found again by its letters, and what
    // the browser moved past the eye by that isn't read
    try expectHas(js, "      if (other) wrapAnew(m, d);\n      m.size = v.size;");
    try expectHas(js, "if (other || noted !== [m.to, m.end, m.up].join()) noteLetters(m, d);");
    try expectHas(js, "if (looked.get(box).length) seen.rose = seen.sank = false;");
    try expectHas(js, "if (keyed || reducedMotion) passing(() => at.scrollIntoView({ block: \"center\" }));");
    // (the first and the last line are those with words: blank ones, and characters that show nothing, are none)
    try expectHas(js, "      if (!BLANK.test(c)) {");
    try expectHas(js, "    const [first, end] = linesOf(d);");
    // both conditions stand before anything is sent, measured at the press itself
    const press = std.mem.indexOf(u8, js, "async function answer(").?;
    const words = std.mem.indexOfPos(u8, js, press, "  if (key && hasWords(box)) return say(box, WORDED);").?;
    const allows = std.mem.indexOfPos(u8, js, words, "  if (pressed.classList.contains(\"allows\")) {").?;
    const here = std.mem.indexOfPos(u8, js, allows, "    const here = inSight(box, pressed) && ").?;
    const refused = std.mem.indexOfPos(u8, js, here, "    if (!here || !isRead(box)) return;").?;
    try t.expect(refused < std.mem.indexOfPos(u8, js, press, "post(\"answer\"").?);
    try expectHas(js, "return till - from >= Math.min(r.height, low - under) / 2 &&");
    // half of a list's fade counts for an answer, none of it for its text,
    // and one that takes no press there doesn't look as if it did
    try expectHas(js, "by, at: r.top, rest, low: Math.min(over(fade / 2), v.foot),");
    try expectHas(js, "b.classList.toggle(\"far\", !sent && !partOf(box, b));");
    try expectHas(css, "button:disabled, button[aria-disabled=\"true\"], button.far { cursor: default; opacity: 0.5; }");
    try expectHas(js, "if (all || unseen || (words && !b.closest(\".answer\"))) b.setAttribute(\"aria-disabled\", \"true\");");
    try expectHas(js, "if (unseen) b.title = \"Its text isn't in view\";");
    // every answer allows something but the ones known to refuse: a key the
    // page doesn't know is no way round it, and "Deny" is always on
    try expectHas(js, "const REFUSING = [\"deny\", \"drop\", \"later\", \"no\", \"never\", \"dismiss\", \"skip\", \"cancel\", \"stop\"];");
    try expectHas(js, "(REFUSING.includes(c.key) ? \"\" : \" allows\")");
    try expectHas(js, "\"cut-s\" + (it.text === \"reason\" ? \"\" : \" allows\"), it.text === \"answer\" ? \"Answer\" : \"Send\");");
    // the message field answers the one open question in words: read, half a
    // second there, and never one that asks for a secret
    try expectHas(js, "const it = !approvals && open.length === 1 ? open[0] : null;");
    try expectHas(js, "  if (!it || it.secret || meant.read) return;");
    try expectHas(js, "  meant.read = openItems().some((box) => keyOf(box.it) === key && isRead(box));");
    try expectHas(js, "  const by = (m) => !!m.it && m.read && m.it.conversation === S.conv && !tooSoon(m.at);");
    // and denies only the one call it names
    try expectHas(js, "  const it = calls.length === 1 ? calls[0] : null;");
    try expectHas(js, "  if (by(denied)) return { key: denied.key, names: { denies: denied.it.id, created: denied.it.created } };");
    // read: held for half a second as a new row is
    try expectHas(js, "  hold(box.querySelector(\".choices\"), S.drawn);");
    // an open item's text is there whole: only a closed one's folds
    try expectHas(js, "  if (!shut) return [d];");
    try expectHas(css, ".item .body { font-size: 14px; font-variant-ligatures: none; color: var(--soft); white-space: pre-wrap; overflow-wrap: anywhere; }");
    try expectHas(css, ".item .body.folds:not(.whole) { max-height: 12em; overflow: hidden; }");
    // looked at whenever a list is drawn, scrolled or resized
    const foot = std.mem.indexOf(u8, js, "function logFoot() {").?;
    try t.expect(std.mem.indexOfPos(u8, js, foot, "  itemTexts();").? < std.mem.indexOfPos(u8, js, foot, "logAtEnd = logNear();").?);
    try expectHas(js, "for (const at of [document.querySelector(\".side\"), window]) at.addEventListener(\"scroll\", itemTexts);");
    // "Show all" stands at the held title's foot, in both lists, where it
    // takes no room and is no part of the answers; what it moves is held,
    // and the focus goes to the item's box
    try expectHas(js, "  box.append(titleFoot(box));");
    try expectHas(js, "  all.hidden = !waits || !seenOf(box).drawn;");
    try expectHas(css, ".item:not(.gone) > .title { position: sticky; top: var(--stay, 0px);");
    try expectHas(css, "z-index: 3; height: 0; margin-top: -6px; }");
    try expectHas(css, ".item > .title::after { content: \"\\2060Show\\00a0all\"; visibility: hidden; padding-left: 17px; font: 500 13px/0 var(--display); white-space: nowrap; }");
    // (that room takes no word down alone, and a path in a title goes on to
    // the next line after a slash, so no line of a title is empty)
    try expectHas(css, "overflow-wrap: anywhere; text-wrap: balance; }");
    try expectHas(js, "  const head = bidi.text(paths(spell(el(\"div\", \"title\"), title || kind)), bidi.call(title));");
    // an option in the title or the text is never parted at its dashes ("npm install -" / "-save-dev" reads as another command)
    // (a box of its own takes no line under it from the link it is in: it asks for it)
    try expectHas(deskFile("desk.css").?, "\n.opt { display: inline-block; max-width: 100%; text-decoration: inherit; }\n.dash { white-space: nowrap; }");
    // (nor in a message: its words, its code in a line and its blocks)
    try expectHas(js, "  for (const e of [text, ...text.querySelectorAll(\"*\")]) paths(e, true);");
    try expectHas(js, "    li.append(bidi.text(optionsWhole(text)));");
    try expectHas(js, "bidi.text(optionsWhole(el(\"div\", \"text\", shownOf(p))))");
    const all = std.mem.indexOf(u8, js, "function titleFoot(box) {").?;
    const all_end = std.mem.indexOfPos(u8, js, all, "\n}").?;
    try expectHas(js[all..all_end], "box.focus({ preventScroll: true });");
    try expectHas(js[all..all_end], "    heldRows(() => {\n      (view.by || window).scrollBy(");
    try expectHas(js[all..all_end], "    }, true, true);\n");
    try expectHas(js[all..all_end], "    if (!m.to) seenOf(box).sank = true;\n    logFoot();");
    // (zoomed in, the part of the window that is seen goes to the line too)
    try expectHas(js[all..all_end], "visualViewport.scale > 1) panTo(d, ");
}

test "the_floating_window_allows_nothing_while_a_line_of_its_text_was_not_in_view" {
    const js = deskFile("float.js").?;
    const css = deskFile("float.css").?;
    // the title, the text and the draft must each have been in view from the
    // first line to the last, in every box that clips them and not under a
    // faded foot, before an answer that allows something takes a press
    try expectHas(js, "readings = [title, ...texts].map(textOf);");
    try expectHas(js, "unseen = !!row.querySelector(\".allows\") && readings.some((x) => !x.read);");
    try expectHas(js, "  for (const p of boxes) {");
    try expectHas(js, "const v = view(x.d, part, $(\"need\"));");
    try expectHas(js, "if (b.height > 0 && mid - half >= top - 1 && mid + half <= foot + 1) return 0;");
    try expectHas(js, "return x >= v[2] - 1 && x <= v[3] + 1;");
    try expectHas(js, "const inView = (b, v) => !sideOf(b, v) && across(b, v);");
    // as in the bar over an app: which letters were in view is kept, not how
    // far down; what lies between two looks was read only where the owner
    // scrolled over it, not where the page, the Tab key or another size of
    // the window did. The first and the last letter were each in view at a
    // look of their own, and a text carried wholly past was not read
    // (tools/test-app-pages.mjs runs these rules)
    try expectHas(js, "x.head ||= inView(placeOf(x, x.first), v);");
    try expectHas(js, "x.foot ||= inView(placeOf(x, x.last), v);");
    try expectHas(js, "if (now[0] > now[1]) return void (x.was = null);");
    try expectHas(js, "if (was && was.jumps === jumps) now = [Math.min(was.from, now[0]), Math.max(was.to, now[1])];");
    try expectHas(js, "x.read = x.head && x.foot && now[0] <= x.first && now[1] >= x.last;");
    try expectHas(js, "window.addEventListener(\"resize\", () => {\n  // (its lines break elsewhere, and the browser moves them)\n  jumps++;");
    try expectHas(js, "  if (showing) jumps++;\n  readings.forEach(readText);");
    try expectHas(js, "  if (rolls() !== from) jumps++;\n  look();");
    // (nothing goes by the eye in less room than a line needs)
    try expectHas(js, "if (foot - top < 18) return void (x.was = null);");
    // a line is judged once per frame, where it is drawn; what stood in view
    // between two steps of a drawing was seen by nobody
    const look = std.mem.indexOf(u8, js, "function look() {").?;
    const reads = std.mem.indexOfPos(u8, js, look, "function reads() {").?;
    try expectHas(js[look..reads], "requestAnimationFrame(() => {");
    try t.expectEqual(1, std.mem.count(u8, js, "  reads();"));
    // of a page zoomed with two fingers the part in view counts, down and across
    try expectHas(js, "const v = window.visualViewport || { offsetTop: 0, offsetLeft: 0, height: innerHeight, width: innerWidth };");
    try expectHas(js, "for (const on of [\"resize\", \"scroll\"]) visualViewport.addEventListener(on, () => { ownRoll(); look(); });");
    // a character that isn't drawn is no letter; a text without any is its box
    try expectHas(js, "const LETTER = /[^\\s\\u00ad\\u034f\\u061c\\u115f\\u1160\\u17b4\\u17b5\\u180b-\\u180f\\u200b-\\u200f\\u2028-\\u202e\\u2060-\\u206f\\u2800\\u3164\\ufe00-\\ufe0f\\ufeff\\uffa0\\u{e0000}-\\u{e007f}\\u{e0100}-\\u{e01ef}]/u;");
    try expectHas(js, "if (x.first < 0) return void (x.read = !x.d.offsetHeight || inView(x.d.getBoundingClientRect(), v));");
    // nothing is in view while the page isn't shown; shown again, it is asked
    try expectHas(js, "foot = document.visibilityState === \"visible\" ? Math.min(innerHeight, v.offsetTop + v.height) : -9;");
    try expectHas(js, "document.addEventListener(\"visibilitychange\", look);");
    try expectHas(js, "const hid = unseen && b.classList.contains(\"allows\");");
    try expectHas(js, "if (hid) b.title = \"Its text isn't in view\";");
    // the press itself gives nothing on a line not judged yet; the last line
    // seen, the row is held as a new one
    const press = std.mem.indexOf(u8, js, "async function answer(").?;
    const looked = std.mem.indexOfPos(u8, js, press, "  look();").?;
    const held = std.mem.indexOfPos(u8, js, looked, "if (early(e, drawnAt) || answering || hold) return;").?;
    const refused = std.mem.indexOfPos(u8, js, held, "if (unseen && pressed.classList.contains(\"allows\")) return tell(UNSEEN);").?;
    // and the answer itself: at least half of it in view, else it is
    // brought there and held
    const hid = std.mem.indexOfPos(u8, js, refused, "if (pressed.classList.contains(\"allows\") && (!inSight(pressed) || from.some((b) => b.hid))) {").?;
    try t.expect(hid < std.mem.indexOfPos(u8, js, press, "post(\"answer\"").?);
    try expectHas(js[hid..][0..260], "    settle();");
    try expectHas(js[hid..][0..260], "    return tell(UNSIGHTED);");
    try expectHas(js, "return high > 0 && wide > 0 && high * wide >= r.height * r.width / 2;");
    try expectHas(js, "  if (readings.some((x) => !x.read)) return;");
    try expectHas(js, "  unseen = false;");
    // one meaning in both windows: the desk's own list and its sentence
    for ([_][]const u8{
        "const REFUSING = [\"deny\", \"drop\", \"later\", \"no\", \"never\", \"dismiss\", \"skip\", \"cancel\", \"stop\"];",
        "const UNSEEN = \"Its text isn't in view.\";",
    }) |line| {
        try expectHas(js, line);
        try expectHas(deskFile("desk.js").?, line);
    }
    // another draft under the same number is read anew, and so is another
    // item with it
    try expectHas(js, "const sameWords = (a, b) => sameItem(a, b) && wordsOf(a) === wordsOf(b);");
    try expectHas(js, "const wordsOf = (it) => JSON.stringify([it.title, it.body, it.draft, it.choices]);");
    // what was read of an item is its own, and kept only while harness lists
    // it with these words
    try expectHas(js, "    if (!read || !sameWords(read.item, it)) kept.set(it.id, read = { item: it, notes: new Map(), tops: {} });");
    try expectHas(js, "read.notes.set(d.dataset.k, Object.assign(x, { seen, head, foot, read: all }));");
    try expectHas(js, "  for (const [id, k] of kept) if (!S.items.some((it) => sameWords(it, k.item))) kept.delete(id);");
    // "Show all" stands outside what scrolls, and lies over its foot; a
    // reply that leaves the item no room goes
    try expectHas(js, "  box.append(showAll);");
    try expectHas(css, ".need .link.all { position: relative; margin: -9px 0 -8px; }");
    try expectHas(js, "> 1 && dropSaid()) judge();");
    // the second press of a double click that began on another item answers
    // nothing
    try expectHas(js, "if (e.detail > 1 && !sameWords(pressedOn, it)) return;");
    // the focus the page moves scrolls nothing under the pointer: one way
    // for all of it, and with the keyboard's ring the row is held
    const focus = std.mem.indexOf(u8, js, "function focusOn(e) {").?;
    const focus_end = std.mem.indexOfPos(u8, js, focus, "\n}").?;
    try expectHas(js[focus..focus_end], "e.focus({ preventScroll: true });");
    try expectHas(js[focus..focus_end], "if (!e.matches(\":focus-visible\")) return;");
    try expectHas(js[focus..focus_end], "if (at() === was) return;\n  jumps++;\n  settle();");
    try t.expectEqual(1, std.mem.count(u8, js, ".focus("));
}

test "the_floating_window_judges_a_press_by_where_it_began_as_the_desk_does" {
    const js = deskFile("float.js").?;
    // one way in both: a press each for Enter, Space and the pointer; any
    // other key begins and ends nothing
    for ([_][]const u8{
        "const pressing = new Map();",
        "const pressOf = (e) => (e.type.startsWith(\"pointer\") ? \"pointer\" : [\"Enter\", \" \"].includes(e.key) ? e.key : \"\");",
        "  if (pressOf(e) && !e.repeat && !(e.button || e.metaKey)) pressing.set(pressOf(e), Date.now());",
        "  setTimeout(() => { if (pressing.get(k) === at) pressing.delete(k); }, 100);",
        "for (const on of [\"pointerdown\", \"keydown\"]) addEventListener(on, pressBegan, true);",
        "for (const on of [\"pointerup\", \"pointercancel\", \"keyup\"]) addEventListener(on, pressOver, true);",
        "addEventListener(\"blur\", () => { for (const k of [\"Enter\", \" \"]) pressing.delete(k); });",
        "addEventListener(\"contextmenu\", () => pressing.delete(\"pointer\"), true);",
    }) |line| {
        try expectHas(js, line);
        try expectHas(deskFile("desk.js").?, line);
    }
    // the desk's `tooSoon` counts a click's own press too (pinned with the
    // desk); here `early` does
    try expectHas(js, "const tooSoon = (at) => Math.min(Date.now(), ...pressing.values()) - at < 500;");
    // the float also knows a click by its own press: a left button that goes
    // down while another is held is no new press of the pointer, and the
    // menu key forgets one that is down
    try expectHas(js, "const early = (e, at) => tooSoon(at) || begins(e).some((b) => b.at - at < 500);");
    try expectHas(js, "if (!k || e.repeat || e.button || (on === \"mousedown\" && pressing.has(k))) return;");
    // what was off, or out of view, when the press began isn't given at its end
    try expectHas(js, "off: !!b && b.hasAttribute(\"aria-disabled\"), hid: !!b && !inSight(b) });");
    try expectHas(js, "  if (from.some((b) => b.off)) return;");
    // a key held down presses once, links too
    try expectHas(js, "  if (!(e.repeat || e.metaKey) || !pressOf(e) || !e.target.closest?.(\"button\")) return;\n  e.preventDefault();\n  e.stopPropagation();\n}, true);");
    // what stands round the item (how many more, the conversation's title, a
    // refusal) is written in place: a press under way on its answers stays
    try expectHas(js, "  if (same && ended() === !!closed) return around(it, rest, where, outcome);\n  let had");
    // what an answer came to is said of that item, by number, time and
    // words: another one under its number has no answer yet
    try expectHas(js, "  return o && sameWords(o.item, it) ? o : null;");
    try expectHas(js, "  const outcome = closed || outcomeOf(it);");
    try expectHas(js, "if (!o.gone && !S.items.some((it) => sameWords(it, o.item))) outcomes.delete(id);");
    // and a press the answers were moved under says why it gave nothing
    try expectHas(js, "if (k !== \"Enter\" && b.at < movedAt && b.on.isConnected && !(answering || hold || S.out || S.lost)) tell(MOVED);");
}

test "the_floating_window_shows_an_items_words_with_every_code_marked_and_parses_no_markup" {
    const float = deskFile("float.js").?;
    for ([_][]const u8{ "innerHTML", "outerHTML", "insertAdjacentHTML", "createContextualFragment", "DOMParser", "document.write" }) |way|
        try t.expect(std.mem.indexOf(u8, float, way) == null);
    // harness has written a character that hides or reorders text as its
    // code: marked in the title, the text, the draft, the answers and the
    // line that says which one was given
    try expectHas(float, ".split(/(\\\\[ux]\\{[0-9A-Fa-f]+\\})/)");
    try expectHas(float, "paths(put(el(\"div\", \"title\"), name || kindOf(it))), bidi.call(name));");
    try expectHas(float, "const d = bidi.text(paths(put(el(\"div\", cls), text), true), under);");
    try expectHas(float, "const b = bidi.apart(put(el(\"button\", REFUSING.includes(c.key) ? \"\" : \"allows\"), c.label));");
    try expectHas(float, "bidi.text(put(line, text), \"label\");");
    const css = deskFile("float.css").?;
    try expectHas(css, "\n.spelled { color: var(--bad); box-shadow: inset 0 0 0 1px currentColor; padding: 0 3px; margin: 0 1px; }");
    try expectHas(css, ".need .choices button .spelled { color: inherit; }");
    // a shadow is not drawn in forced colours
    try expectHas(css, ".spelled { outline: 1px solid currentColor; outline-offset: -1px; }");
}

test "an_items_text_stands_once_under_its_title_on_every_page" {
    // the desk, the floating window, the bar and the Inbox: one rule in the
    // same words, so an item reads the same wherever it is opened
    const pages = [_][]const u8{ deskFile("desk.js").?, deskFile("float.js").?, @embedFile("apps/common/shell.js"), @embedFile("apps/inbox/app.js") };
    for (pages) |js| {
        // under a title that is the text's own first line the text goes on, without the blank lines after it
        try expectHas(js, "if (!on || on[0] === \"\\n\") return [title, on.replace(/^\\n+/, \"\")];");
        // a title harness cut (`inbox.max_title`; up to 3 bytes less, never
        // inside a letter) ends at its last whole word, or where harness cut
        // it when a blank is far; no word is lost and none stands twice
        try expectHas(js, "if (new TextEncoder().encode(title).length < 197) return [title, body];");
        try expectHas(js, " word = (title + on[0]).search(/\\s+\\S*$/);");
        try expectHas(js, " at = word < title.length - 60 ? title.length : word;");
        try expectHas(js, "return [title.slice(0, at) + \"…\", \"…\" + body.slice(at)];");
        try expectHas(js, " = titled(it.title, ");
    }
    try t.expectEqual(200, @import("inbox.zig").max_title);
}

test "the_desk_keeps_an_answer_harness_took_and_the_words_typed_for_one" {
    const js = deskFile("desk.js").?;
    // answered here: it says so until a read of harness's facts that started
    // after the answer, so a link lost in between never offers it again
    try expectHas(js, "if (asked <= a.at || performance.now() < a.at + 1600) continue;");
    try expectHas(js, "      else tookIt(x, sent.said);");
    // (a box with other words in it than those sent stays, closed, with its words)
    try expectHas(js, "const other = typed(x) && x.querySelector(\".answer input\").value.trim() !== (text || \"\").trim();");
    try expectHas(js, "if (other) closeBox(x, sent.said);");
    // one answer of an item at a time: which are on their way is kept by the
    // item (its number and when it was made), a message's own buttons by the
    // message, and asked for whenever a box is drawn
    try expectHas(js, "const keyOf = (it) => it.id + \" \" + it.created;");
    try expectHas(js, "const sent = { at: Infinity, box, said: \"\" };");
    try expectHas(js, "const a = answered.get(keyOf(it));\n  if (a) tookIt(box, a.said);");
    try expectHas(js, "if (p && !p.back) still(li, true, row.children[p.n]);");
    // a refusal is said in every box of the item that stands
    try expectHas(js, "all(d ? d.said || \"It is still open.\" : why, true);");
    // a closed box that is still there is not one of them: its number may be
    // another item's by now, which its answers and words must not reach
    try expectHas(js, "box.dataset.item + '\"]:not(.gone)')].filter((x) => x !== box);");
    // no answer can be given while harness isn't answering
    try expectHas(js, "const all = link !== \"ok\" || box.classList.contains(\"sent\");");
    // words in the field: its own button answers, a press on another says why not (the bar's list says the same)
    try expectHas(js, "const WORDED = \"Send your words, or clear the field to use the other answers.\";");
    try expectHas(js, "if (key && hasWords(box)) return say(box, WORDED);");
    // (the words are the item's: its other drawing says the same)
    try expectHas(js, "const hasWords = (box) => [box, ...twins(box).filter((x) => sameItem(x.it, box.it))].some(typed);");
    // closed elsewhere while it was in use here: the box and its words stay,
    // and it says how as harness recorded it, for that very item
    try expectHas(js, "const c = S.closed.find((x) => x.id === it.id && x.created === it.created);");
    try expectHas(js, "return !c ? \"It is closed.\" : (c.said === \"Answered elsewhere.\" && own) || c.said;");
    // (the chat hears it from its message first, and takes the words when they
    // come; a second row of them moves nothing)
    try expectHas(js, "if (p && p.firstChild.data === \"It is closed.\") p.firstChild.data = closedSaid(box.it, box.unsure ? \"It is closed.\" : \"\");");
    try expectHas(@embedFile("desk/desk.css"), ".item.gone > .said:not(.bad) { flex-wrap: nowrap; align-items: center; height: 33px; margin: -6px 0;");
    try expectHas(@embedFile("apps/common/shell.css"), "#bar .item.gone > .note:not(.bad) { flex-wrap: nowrap; align-items: center; height: 33px; margin: -6px 0;");
    // ("Dismiss" stands on the middle of that line, not at its top)
    try expectHas(shell_css, "#bar .item.gone > .note .away { flex: none; align-self: center; position: relative; z-index: 1; }");
    // the pointer on its answers is the hand too, a mouse's or a pen's: the
    // box stays under it and goes once it has left, and what comes after it
    // is held as every new row is (renderNeeds draws through settled)
    try expectHas(js, "if (!between && !inUse(box)) continue;");
    try expectHas(js, "return box.contains(document.activeElement) || typed(box) || (!!row && under(row));");
    try expectHas(js, "if (box.isConnected && !stands(box)) letGo(box);");
    // one closed between two that are in use stays until neither is: gone, it
    // would move the one or the other. All that waited go in one drawing
    try expectHas(js, "const between = !used && sides(box).every(Boolean);");
    try expectHas(js, "|| (box.classList.contains(\"between\") && sides(box).some(Boolean));");
    try expectHas(js, "for (const box of list.querySelectorAll(\".item.between\")) {");
    try expectHas(js, "document.addEventListener(\"focusout\", () => setTimeout(pointerLeft));");
    try expectHas(js, "pointerTo(e.pointerType === \"touch\" ? null : [e.clientX, e.clientY]);");
    // an answer from here that got no reply may have been the one that closed it
    try expectHas(js, "closeBox(box, closedSaid(box.it, box.unsure ? \"It is closed.\" : \"\"));");
    // a press harness refused as the session had ended says so: it did get there
    try expectHas(js, "if (e instanceof SignedOut) why = refusal(e, \"Not answered. \");");
    try expectHas(js, "said = e instanceof SignedOut ? refusal(e, \"Not pressed. \") : e instanceof BrokeOff ? AWAY : e instanceof NoAnswer ? UNPRESSED");
    // an item without a title is titled by its kind
    try expectHas(js, "title || kind)), bidi.call(title));");
    // another item under the same number is a new row, and so is one drawn
    // again after its "Dismiss": both are made anew, and held for it
    try expectHas(js, "return JSON.stringify([it, conv ? conv.title : \"\"]);");
    try expectHas(js, "if (old && (old.dataset.hold || old.dataset.sig === r.sig)) {");
    try expectHas(js, "filter((x) => !x.dataset.hold)]) r.dataset.sig = \"\";");
    try expectHas(js, "    if (!was.has(r)) hold(r, shown);\n    else if (shifted(was.get(r), seenAt(r))) holdMoved(r, shown);");
    // a refused answer brings its box back on only while the item is the same
    // an answer names the item it was given to, not its number alone
    try expectHas(js, "post(\"answer\", { id: it.id, created: it.created, key, text })");
    try expectHas(js, "if (!S.items.some((x) => sameItem(x, it))) {");
    // the rows that move as the side panel's content goes back to its place are held too
    try expectHas(js, "sideTimer = setTimeout(() => steady(() => sideSet(0)), 400);");
    // words stay with their item: the number alone is not enough, it may be
    // another item's by now, and that one gets none of them
    try expectHas(js, "[\"id\", \"created\", \"title\", \"body\", \"draft\", \"text\", \"choices\", \"conversation\"].every(");
    try expectHas(js, "if (old && (!its(old) || !its(made) || sameItem(its(old), its(made)))) {");
    try expectHas(js, "keepUsed(list, (box) => S.items.some((it) => sameItem(it, box.it)));");
    // (a closed item, or answers that take no press now, keep their place under the pointer too)
    // (and an item whose answers wait for its text to be read, or whose text is under its title)
    try expectHas(js, "hit.closest(\".choices, .actions, .item.sent, .item.gone, .item.waits, .item.covers, .msg.sent\")");
    try expectHas(js, "!b.classList.contains(\"gone\") && sameItem(b.it, w.it));");
    // "Nothing needs you." comes and goes in the same change as the list
    try expectHas(js, "$(\"needsEmpty\").hidden = list.childElementCount > 0;");
    try expectHas(deskFile("desk.css").?, "body[data-link=\"lost\"] #needsEmpty, body[data-link=\"out\"] #needsEmpty { visibility: hidden; }");
}

test "a_live_session_on_the_desk_covers_nothing_and_moves_nothing" {
    const html = deskFile("index.html").?;
    const css = deskFile("desk.css").?;
    // its words and "Stop session" are in the top bar, which is as tall without them
    const top = std.mem.indexOf(u8, html, "<header class=\"top\"").?;
    const top_end = std.mem.indexOfPos(u8, html, top, "</header>").?;
    try expectHas(html[top..top_end], "id=\"liveStrip\"");
    try expectHas(html[top..top_end], "id=\"liveStop\"");
    try t.expect(std.mem.indexOf(u8, css, ".live.over") == null);
    // the count beside "Needs you" doesn't push the lists down
    try expectHas(css, "#needsH { min-height: 20px; }");
    // the portrait's frame can't be scrolled under its own button
    try expectHas(css, "border: 1px solid #24263A; overflow: hidden; overflow: clip;");
    // the card is read out by its state and first line, not by its minutes
    try expectHas(html, "<p class=\"sr\" id=\"cardSaid\" role=\"status\"></p>");
    // and it says a live session as the floating window does, after the items
    const js = deskFile("desk.js").?;
    const state = std.mem.indexOf(u8, js, "if (S.items.length > 0) return \"needs\";").?;
    const live = std.mem.indexOfPos(u8, js, state, "if (liveOn()) return \"live\";").?;
    try t.expect(live < std.mem.indexOfPos(u8, js, state, "if (S.runs.length > 0) return \"working\";").?);
    try expectHas(js, "live: \"Live session\"");
    // (the small portrait's card has one line: when it ends, never cut; the
    // name and the state have the bar to themselves where there is no line)
    try expectHas(js, "one = avatarSize() === \"small\" ? \"Until \" + clock(S.live.until) : S.live.app");
    try expectHas(js, "  if (S.data) renderCard();");
    try expectHas(css, ":root[data-avatar=\"small\"] .card .state:has(+ .line1[hidden]) { max-width: none; }");
    // nor is it in the top bar, in the narrowest window
    const narrow = std.mem.indexOf(u8, css, "@media (max-width: 360px) {").?;
    try expectHas(css[narrow..], "  .live { column-gap: 8px; }\n  .top.live-on { column-gap: 4px; }");
    // one order there and in the card: until, paused, dry run; a narrow window has the last two in a row of their own
    try expectHas(html, "<span class=\"live-until\" id=\"liveUntil\"></span></span><span class=\"live-how\" hidden>");
    try expectHas(js, "[l.paused ? \"paused\" : \"\", l.dry ? \"dry run\" : \"\"]");
    try expectHas(css, "  .live-what, .live-how { display: block; }");
    // the app's name is whole: the first words, the desktop and the mark give way to it, then the one line; measured with "paused" there, so that a pause moves nothing
    try expectHas(js, "const LIVE_GIVES = [\"no-lead\", \"no-desk\", \"no-mark\", \"rows\"];");
    try expectHas(js, "  how.textContent = liveHow({ ...l, paused: true });");
    try expectHas(js, "    if (words.getBoundingClientRect().width <= name.getBoundingClientRect().width + 0.1) break;");
    try expectHas(css, "\n.top.no-lead .live-lead, .top.no-desk .live-desk { display: none; }");
    try expectHas(css, "\n.top.no-mark .brand { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); }");
    try expectHas(css, "\n.top.rows .live-words { display: grid; grid-template: 18px 18px / minmax(0, 1fr); }");
    // a refused "Stop session" takes the place of none of it, and goes with its session or when that changes state (there was time to read it)
    try expectHas(js, "  if (liveOf(l) !== liveWas.of) return true;\n  liveWas.over = liveWas.over || liveHow(l) !== liveWas.how;\n  return liveWas.over && performance.now() >= liveWas.at + 4000;");
    try expectHas(js, "  if (!on || (liveSaid && liveStale(l))) liveSaid = \"\";");
    try expectHas(css, "\n.top:is(.rows, .slim):not(.lost) .live-last.bad { position: absolute; z-index: 5; left: 0; right: 0; top: 100%;");
    try t.expect(std.mem.indexOf(u8, css, ".top.refused .live-what") == null);
    try expectHas(css, "body[data-state=\"live\"] .sweep { display: block; }");
    try expectHas(html, "<div class=\"card\" id=\"card\" hidden>");
    // a contrast theme of the system's: buttons keep an edge, what is on is marked
    try expectHas(css, "@media (forced-colors: active) {");
    try expectHas(css, "button.cut-s, .send.cut-s, .icon.cut-s { clip-path: none; border: 1px solid ButtonText; }");
}

test "the_desk_page_draws_an_empty_stage_and_says_when_the_fit_files_are_missing" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    const css = deskFile("desk.css").?;
    // no avatar: a head and shoulders drawn in the page, and the way to add one
    const stage = std.mem.indexOf(u8, html, "id=\"emptyStage\"").?;
    const stage_end = std.mem.indexOfPos(u8, html, stage, "</svg>").?;
    try expectHas(html[stage..stage_end], "<svg class=\"bust\"");
    try t.expect(std.mem.indexOf(u8, html[stage..stage_end], "<img") == null);
    try expectHas(html, "id=\"addPortraitBtn\" class=\"btn cut-s\" hidden>Add a portrait</button>");
    try expectHas(js, "$(\"addPortraitBtn\").addEventListener(\"click\"");
    try expectHas(js, "(S.settings.avatars || []).includes(S.settings.avatar)");
    // still under reduced motion
    const reduced = std.mem.lastIndexOf(u8, css, "@media (prefers-reduced-motion: reduce)").?;
    try expectHas(css[reduced..], ".bust");
    // no fit files: said inline with the folder, the upload turned off
    const line = std.mem.indexOf(u8, html, "The fit files aren't installed.").?;
    try t.expect(!inBubble(html, line));
    try expectHas(html, "id=\"fitDir\"");
    try expectHas(html, "<fieldset class=\"bare\" id=\"upControls\">");
    try expectHas(js, "$(\"upControls\").disabled = !fit;");
}

test "the_desk_page_sends_nothing_before_its_script_runs_and_gives_the_conversation_room" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    const css = deskFile("desk.css").?;
    // Send is off in the page as served: a click or Enter before desk.js
    // runs would submit the form to the server and lose the text
    try expectHas(html, "<button type=\"submit\" id=\"sendBtn\" class=\"send cut-s\" disabled>Send</button>");
    // on from the moment its handler is there
    const handler = std.mem.indexOf(u8, js, "$(\"compose\").addEventListener(\"submit\"").?;
    const on = std.mem.indexOf(u8, js, "$(\"sendBtn\").disabled = false;").?;
    try t.expect(on > handler);
    try t.expectEqual(1, std.mem.count(u8, js, "$(\"sendBtn\").disabled"));
    // the conversation may take a third of the window before it scrolls;
    // the stage keeps its least height
    const log = std.mem.indexOf(u8, css, "\n.log {").?;
    const log_end = std.mem.indexOfScalarPos(u8, css, log, '}').?;
    try expectHas(css[log..log_end], "max-height: 26vh;");
    try expectHas(css, ".stage { position: relative; flex: 1 1 auto; min-height: 240px;");
    // while a conversation loads in one column the log keeps its height: at the first load the most it takes
    try expectHas(html, "<ol class=\"log first\" id=\"log\"");
    try expectHas(css, "  .log.first { height: 100vh; }");
    // (taken off in the change that steady() measures round, not before it: the page would scroll for a height nobody saw)
    try expectHas(js, "    if (!loads) log.classList.remove(\"first\");\n    change();\n");
    try t.expectEqual(1, std.mem.count(u8, js, "classList.remove(\"first\")"));
    try expectHas(js, "log.style.height = held || keeps || !lines.hidden ? h + \"px\" : \"\";");
    // in a short window the conversation gives way, never the stage or the field
    try expectHas(css, ".chat { flex: 0 1 auto; min-height: 0;");
    // what is said about the message field stands in one box over the log's
    // foot, which leaves three lines of the conversation free
    const lines = std.mem.indexOf(u8, html, "<div class=\"log-lines\" id=\"logLines\"").?;
    const lines_end = std.mem.indexOfPos(u8, html, lines, "</div>").?;
    try expectHas(html[lines..lines_end], "id=\"recNote\"");
    try expectHas(html[lines..lines_end], "id=\"composeNote\"");
    try expectHas(css[log..log_end], "min-height: var(--log-least);");
    // (in the lowest windows the message field comes first: it stays inside them)
    try expectHas(css, "  :root { --log-least: 96px; }");
    try expectHas(css, "min-height: 34px; max-height: calc(100% - 100px); overflow-y: auto;");
    try expectHas(css, "  .log-lines { max-height: max(min(79px, calc(100% - 64px)), calc(100% - 100px)); }");
    // an open item in the log never shows its answers without its title: the
    // log stands at the title of a newest item too tall for it, wherever it is
    // sent to, and the title stays as the rest scrolls beneath it
    try expectHas(js, "  if (!box) return end;");
    try expectHas(js, "const logFar = () => logPlace() - $(\"log\").scrollTop;");
    try expectHas(js, "if (stick() && logFar() > 0) log.scrollTop = logPlace();");
    try expectHas(js, "if (atEnd && logFar() > 0) $(\"log\").scrollTop = logPlace();");
    // a scroll the browser has not told of yet counts: a change right after it does not take the reader to the end
    try expectHas(js, "const logStood = () => ($(\"log\").scrollTop === logAt ? logAtEnd : logNear());");
    try expectHas(js, "const atEnd = logStood();");
    try expectHas(js, "const end = logStood();");
    try expectHas(js, "log.scrollTo({ top: logPlace(), behavior:");
    try t.expect(std.mem.indexOf(u8, js, "scrollTop = log.scrollHeight") == null);
    try expectHas(css, ".item:not(.gone) > .title { position: sticky; top: var(--stay, 0px); z-index: 2; background: var(--ground); }");
    // (one too long for a low window leaves room for an answer below it, and
    // over a text for the text's last line: not in the log, which opens at its end)
    try expectHas(js, "const room = box.parentElement === $(\"needs\") && texts(box)[1] ? 96 : 44;");
    try expectHas(js, "const stay = Math.min(edge, rest - at - high - room - (said && ![\"\", ...TOLD].includes(said.textContent) ? said.offsetHeight : 0)) - pad;");
    // (nor can one be pressed in the fade above it, where it isn't seen)
    try expectHas(css, ".item:not(.gone) > .title::before, .log.below .item > .said:not(:empty)::after { content: \"\"; position: absolute; left: 0; right: 0; height: 13px;");
    // and what came of an answer is in sight at the list's foot
    try expectHas(css, ".item > .said:not(:empty) { position: sticky; bottom: 0; z-index: 1; background: var(--ground); }");
    // a folded reply can't be scrolled in itself: the focus under its fold opens it
    try expectHas(css, "line-clamp: 12; overflow: hidden; overflow: clip; }");
    try expectHas(js, "text.addEventListener(\"focusin\", (e) => {");
    // (from where the page and the log stood when Tab was pressed, not from
    // where the browser went to look for what was still folded away)
    try expectHas(js, "  tabbed = { page: scrollY, log: $(\"log\").scrollTop };");
    try expectHas(js, "scrollTo({ top: was.page, behavior: \"instant\" });");
    try expectHas(css, ".msg .text a { unicode-bidi: isolate; scroll-margin: 10px 0; }");
    // the chat's heading names no conversation before the desk knows which one is open
    try expectHas(html, "<h2 id=\"chatTitle\" tabindex=\"-1\"></h2>");
    try expectHas(js, "const title = c ? c.title : S.convs.length ? S.conv : \"\";");
    try expectHas(css, ".chat-head h2 { flex: 0 1 auto; min-width: 0; min-height: 1.5em;");
    // the button for new messages stands beside the switch, never over the log: in
    // a low window it hid the only line where a text's end could be read, and the
    // answers that wait for that stayed off
    try expectHas(html, "<button type=\"button\" id=\"newBtn\" class=\"btn cut-s\" hidden><span id=\"newCount\"></span></button>\n");
    // it says less where the conversation's name has no room for its words, or
    // 96 px of them, and the whole to a screen reader; the owner's own are none
    try expectHas(js, "const name = Math.min(words.getBoundingClientRect().width, 96);");
    try expectHas(js, "$(\"newBtn\").setAttribute(\"aria-label\", all);");
    try expectHas(js, "m.id > newest && m.from !== \"you\"");
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"newBtn\"").? < std.mem.indexOf(u8, html, "id=\"deepBtn\"").?);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"deepBtn\"").? < std.mem.indexOf(u8, html, "id=\"log\"").?);
    try expectHas(css, "#newBtn { flex: none; margin: -6px 0 -6px auto;");
    // in a low window the row stands 2 px higher, so that its 44 px high buttons end where the log begins
    try expectHas(css, "  .chat-head { top: -2px; }\n");
    // the page keeps its main heading for a screen reader where the bar has no room for the mark
    try expectHas(css, "  .top:is(.lost, .live-on, .updated) .brand { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); }\n");
    // a narrow window's bar is one row, with harness there or lost
    try expectHas(css, "  .top { flex-wrap: nowrap; }");
    // (the rest of the chat, beside the log, is counted from its lowest row with
    // the room under it: scrollHeight leaves that room out once the chat is
    // longer than its box, and the message field then stood on the page's edge)
    try expectHas(js, "return Math.ceil(low - box.top + chat.scrollTop + parseFloat(getComputedStyle(chat).paddingBottom) - document.querySelector(\".log-box\").getBoundingClientRect().height);");
    try expectHas(js, "setProperty(\"--chat-rest\", rest() + \"px\");");
    try t.expect(std.mem.indexOf(u8, js, "chat.scrollHeight - document") == null);
    // Mute is shown once it is known that something is said aloud
    try expectHas(html, "id=\"muteBtn\" class=\"icon cut-s\" aria-pressed=\"false\" aria-label=\"Mute\" title=\"Mute\" hidden>");
}

test "the_desk_and_harnesss_pages_carry_the_theme_from_their_first_byte" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a;
    var fh: FakeHost = .{};
    try withDesk(&f, &fh);
    const e = try enterDesk(&f);
    const with = try std.fmt.allocPrint(a, "{s}{s}", .{ f.host, e.cookie });
    try expectHas((try get(a, f.s.port, "/desk", with)).body, "<html lang=\"en\" data-theme=\"system\" data-avatar=\"large\">");
    fh.look_now.theme = .bright;
    try expectHas((try get(a, f.s.port, "/desk", with)).body, "<html lang=\"en\" data-theme=\"bright\" data-avatar=\"large\">");
    try expectHas((try get(a, f.s.port, "/desk/apps/inbox", with)).body, "<html lang=\"en\" data-theme=\"bright\">");
    // a built-in app's own page, in its frame, says it too (its stylesheet
    // holds both themes by that name)
    for (builtins) |b| {
        try expectHas(b.file("index.html").?, "<html lang=\"en\" data-theme=\"system\">");
        try expectHas((try get(a, f.s.port, try f.appPath(b.name, "0.3.0", ""), try f.frame())).body, "<html lang=\"en\" data-theme=\"bright\">");
        try expectHas(b.file("style.css").?, ":root[data-theme=\"bright\"] {");
        try expectHas(b.file("style.css").?, ":root[data-theme=\"system\"], :root:not([data-theme]) {");
    }
    // so does a page of one sentence, where harness knows who asks: from
    // its own pages and the desk; an old link of nobody it knows follows
    // the system
    for ([_]Theme{ .bright, .dark, .system }) |theme| {
        fh.look_now.theme = theme;
        const mark = try std.fmt.allocPrint(a, "<html lang=\"en\" data-theme=\"{s}\">", .{@tagName(theme)});
        try expectHas((try get(a, f.s.port, try f.shellPath("none"), f.host)).body, mark);
        try expectHas((try get(a, f.s.port, try f.shellPath("review/0000000000000000"), f.host)).body, mark);
        try expectHas((try get(a, f.s.port, "/desk/apps/none", with)).body, mark);
        const old = "/s/AAAAAAAAAAAAAAAAAAAAAA/inbox";
        try expectHas((try get(a, f.s.port, old, with)).body, mark);
        try expectHas((try get(a, f.s.port, old, f.host)).body, "<html lang=\"en\" data-theme=\"system\">");
    }
    try expectHas(note_style, ":root[data-theme=\"bright\"] { " ++ note_bright ++ " }");
    try expectHas(note_style, "@media (prefers-color-scheme: light) { :root[data-theme=\"system\"] { " ++ note_bright ++ " } }");
    fh.look_now.theme = .dark;
    try expectHas((try get(a, f.s.port, "/desk", with)).body, "<html lang=\"en\" data-theme=\"dark\" data-avatar=\"large\">");
    // the floating window's page the same way, and only signed in
    const fl = try get(a, f.s.port, "/desk/float", with);
    try t.expectEqual(200, fl.status);
    try expectHas(fl.body, "<html lang=\"en\" data-theme=\"dark\">");
    try expectHas(fl.body, "/desk/static/float.js");
    try t.expectEqual(401, (try get(a, f.s.port, "/desk/float", f.host)).status);
    try expectHas((try get(a, f.s.port, "/desk/static/float.js", with)).body, "bridge({ open: true })");
    // both themes' colours under one set of names; the bright ones twice,
    // the same: the owner's choice, and the system's when it is left to it
    const css = deskFile("desk.css").?;
    const own = ":root[data-theme=\"bright\"] {";
    const sys = ":root[data-theme=\"system\"] {";
    const i = (std.mem.indexOf(u8, css, own) orelse return error.TestExpectedEqual) + own.len;
    const j = (std.mem.indexOf(u8, css, sys) orelse return error.TestExpectedEqual) + sys.len;
    try t.expect(std.mem.lastIndexOf(u8, css[0..j], "@media (prefers-color-scheme: light)") != null);
    try t.expectEqualStrings(css[i .. i + std.mem.indexOfScalar(u8, css[i..], '}').?], css[j .. j + std.mem.indexOfScalar(u8, css[j..], '}').?]);
    // the avatar's size too: no jump from large to small after the page is up
    try expectHas(deskFile("index.html").?, "<html lang=\"en\" data-theme=\"system\" data-avatar=\"large\">");
    fh.look_now = .{ .theme = .dark, .avatar_size = .small };
    try expectHas((try get(a, f.s.port, "/desk", with)).body, "<html lang=\"en\" data-theme=\"dark\" data-avatar=\"small\">");
    try expectHas(deskFile("index.html").?, "<button type=\"button\" id=\"stageBtn\" class=\"icon stage-btn cut-s\"");
    try expectHas(deskFile("desk.js").?, "post(\"settings\", { avatar_size: size })");
    try expectHas(deskFile("desk.css").?, ":root[data-avatar=\"small\"] .stage { position: fixed; right: 16px; bottom: 16px;");
    // what folds: the side's lists and the long part of Settings; never
    // what the owner is asked to approve
    for ([_][]const u8{ "foldTopics", "foldApps", "foldLately" }) |id| try expectHas(deskFile("index.html").?, try std.fmt.allocPrint(a, "<details class=\"fold\" id=\"{s}\" open>", .{id}));
    try expectHas(deskFile("index.html").?, "<details class=\"fold\" id=\"ownAvatar\">");
    try t.expect(std.mem.indexOf(u8, deskFile("index.html").?, "<details class=\"fold\" id=\"foldNeeds\"") == null);
    // the switch: a button of its own, 44 px, and still for those who ask
    try expectHas(deskFile("index.html").?, "<button type=\"button\" id=\"themeBtn\" class=\"icon cut-s\"");
    try expectHas(deskFile("desk.js").?, "post(\"settings\", { theme: choice })");
    const red = std.mem.lastIndexOf(u8, deskFile("desk.css").?, "@media (prefers-reduced-motion: reduce)").?;
    try expectHas(deskFile("desk.css").?[red..], ":root.theme-shift, :root.theme-shift * { transition: none !important; }");
    // no view transition: it lies over the page and takes the presses made meanwhile
    try t.expect(std.mem.indexOf(u8, deskFile("desk.js").?, "startViewTransition") == null);
    try t.expect(std.mem.indexOf(u8, deskFile("desk.css").?, "view-transition") == null);
    try expectHas(deskFile("desk.js").?, "root.classList.toggle(\"theme-shift\", eases);");
}

test "settings_have_a_connectors_tab_that_lists_the_directory_and_says_how_to_turn_one_on" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    try expectHas(html, "<button type=\"button\" role=\"tab\" id=\"tabConn\" aria-controls=\"paneConn\" aria-selected=\"false\" tabindex=\"-1\">Connectors</button>");
    try expectHas(html, "<section class=\"pane\" role=\"tabpanel\" id=\"paneConn\" aria-labelledby=\"tabConn\" hidden>");
    try expectHas(html, "None is used until you connect it.");
    // asked for when its tab opens; nothing on the page turns one on
    try expectHas(js, "if (tab.id === \"tabConn\") loadConnectors();");
    try expectHas(js, "const got = await api(\"connectors\");");
    // each row says how to change it, as a sentence with its command; where
    // the service takes no registration, that a client of one's own comes first
    try expectHas(js, "off: [\"Not connected\", (c) => [\"\", \"harness connect \" + c.name, c.needs_client ? \" says what it needs: a client of your own.\" : \" turns it on.\"]],");
    try t.expect(std.mem.indexOf(u8, js, "post(\"connectors\"") == null);
    // one not signed in or without a token is not counted as connected
    try expectHas(js, "const on = all.filter((c) => c.state !== \"off\").length - todo;");
    // with the session gone the pane says so, it is never an empty frame
    try expectHas(js, "loadFailed($(\"connFailed\"), failed && \"The connectors didn't load: \" + ended(failed));");
    try expectHas(js, "loadFailed($(\"chgFailed\"), failed && \"The changes didn't load: \" + ended(failed));");
    try t.expectEqual(2, std.mem.count(u8, js, "failed = refusal(e, \"\");"));
    // a note and no list is a list that didn't load, not an empty one
    try expectHas(js, "if (got.note && !(got.entries || []).length) failed = got.note;");
    try expectHas(js, "if (got.note && !(got.changes || []).length) failed = got.note;");
    // by title, the numbers in it by their value
    try expectHas(js, "x.title.localeCompare(y.title, \"en\", { sensitivity: \"base\", numeric: true })");
}

test "settings_have_a_changes_tab_that_asks_when_opened_and_undoes_on_a_second_click" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    const tab = "<button type=\"button\" role=\"tab\" id=\"tabChanges\" aria-controls=\"paneChanges\" aria-selected=\"false\" tabindex=\"-1\">Changes</button>";
    try expectHas(html, tab);
    try expectHas(html, "<section class=\"pane\" role=\"tabpanel\" id=\"paneChanges\" aria-labelledby=\"tabChanges\" hidden>");
    // after Connectors, before System
    const at = std.mem.indexOf(u8, html, tab).?;
    try t.expect(std.mem.indexOf(u8, html, "id=\"tabConn\"").? < at);
    try t.expect(at < std.mem.indexOf(u8, html, "id=\"tabSystem\"").?);
    // shown when its tab opens and nowhere else: an Undo changes only its own
    // row, so no other row moves and no other question is lost. Asked for once
    // more when the answer to an Undo broke off, for what became of that row
    try expectHas(js, "if (tab.id === \"tabChanges\") loadChanges();");
    try t.expectEqual(2, std.mem.count(u8, js, "api(\"changes\")"));
    try expectHas(js, "c = (await api(\"changes\")).changes.find((x) => x.n === n);");
    try t.expectEqual(2, std.mem.count(u8, js, "loadChanges();"));
    try expectHas(js, "undoSaid(c.n, outcome.said, outcome.ok);");
    // read again by itself, it is not drawn while a press is down on it, nor
    // under a question in a list too short to scroll; a row that moved all
    // the same, or is new, takes no press for half a second
    try expectHas(js, "const waits = listPressed || (asks && pane.scrollHeight <= pane.clientHeight);");
    try expectHas(js, "if (waits && list.getClientRects().length) return listWaits.set(list, ");
    try expectHas(js, "- were.get(li)) > 1) hold(li);");
    try expectHas(js, "if (!armed && e.detail && tooSoon(b.closest(\"li\").settledAt)) return;");
    try expectHas(js, "li.style.height = li.offsetHeight + \"px\";");
    // undone, the row says so and when at every width: its facts line breaks
    // between its parts, is not cut, and has the room of the button that went
    const css = deskFile("desk.css").?;
    try expectHas(css, ".chg-meta .part { display: inline-block; }");
    try expectHas(css, "#chgList li.undone button { position: absolute; visibility: hidden; }");
    try t.expect(std.mem.indexOf(u8, css, "#chgList li.undone .chg-meta") == null);
    try expectHas(js, "el(\"span\", \"came part\", \"· Undone \" + when(at))");
    // refused, the reason is in that line too, and the change's words stand
    try expectHas(js, "undoWhy(li, ok === null ? \"·\" : \"· Not undone:\", ended(said));");
    try expectHas(js, "facts.append(\" \", said);");
    try t.expect(std.mem.indexOf(u8, css, ".chg-what { display: none; }") == null);
    try expectHas(css, "#chgList .outcome.cut { display: block; padding-right: 66px; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }");
    // (refused with Settings closed it is said under the chat: until that same Undo is taken)
    try expectHas(js, "if (!li) return;\n  undoClear(li);");
    try expectHas(js, "// (taken after all: what the desk says of it no longer holds)\n  lookAgain();");
    // that harness was away for it is over: only "Not undone" stands, until it was read
    try expectHas(js, "untilRead(\"chgSaid\" + n, \"Change \" + n, \"Not undone: \", () => undoClear(chgRow(n)));");
    // (the dot belongs to the part after it: a second line begins with one, none ends on one)
    try expectHas(js, "const undone = el(\"span\", \"part\", \"· Undone \");");
    // the first click only asks (a tag on the row, the button's size and
    // place as they were); the second posts, and what harness said is shown
    try expectHas(js, "      return ask(true);\n    }");
    const ask = std.mem.indexOf(u8, js, "      return ask(true);\n    }").?;
    try t.expect(std.mem.indexOf(u8, js, "    if (!armed) {\n      if ($(\"chgSaid\" + c.n).textContent === NOT_UNDONE) {").? < ask);
    // a double click, or Enter held down, is no second press
    const held = std.mem.indexOfPos(u8, js, ask, "    shoved();\n    if (tooSoon(b.settledAt)) return;").?;
    try t.expect(held < std.mem.indexOfPos(u8, js, ask, "post(\"change-undo\"").?);
    try expectHas(js, "if (e.repeat && e.key === \"Enter\") e.preventDefault();");
    // the half second counts from the first frame with the question, and anew where anything but the owner's scroll has moved the button
    try expectHas(js, "    if (on) {\n      hold(b, true);\n      place = placed();\n      requestAnimationFrame(watch);");
    try expectHas(js, "    const by = place.sizes === was.sizes ? \"at\" : \"seen\";\n    if (shifted(place[by], was[by])) hold(b, true);");
    try expectHas(js, "put(tag, on ? \"Press again to undo.\" : going ? \"Undoing…\" : \"\");");
    try t.expect(std.mem.indexOf(u8, js, "Confirm undo") == null);
    // Escape lets an Undo that asked go before it closes Settings
    try expectHas(js, "if (armedUndo) return armedUndo();");
    try expectHas(js, "const d = await post(\"change-undo\", { n: c.n });");
    try expectHas(js, "outcome = { said: d.said, ok: d.ok };");
    try t.expectEqual(1, std.mem.count(u8, js, "post(\"change-undo\""));
    // an Undo on its way is known by its change: a row drawn anew says
    // "Undoing…" too and takes no press, and the answer is in the row there is
    try expectHas(js, "undoing.add(c.n);");
    try expectHas(js, "const b = undoing.has(c.n) && head.querySelector(\"button.btn\");");
    try expectHas(js, "undoing.delete(c.n);");
    try expectHas(js, "if (b) b.removeAttribute(\"aria-disabled\");");
    // what was written is not on the page: the list has no text to show
    try t.expect(std.mem.indexOf(u8, js, "c.text") == null);
}

test "settings_never_save_on_escape_and_never_close_over_words_not_saved" {
    const js = deskFile("desk.js").?;
    // Escape is taken at the key, before the web view does anything with
    // it, whether or not the key's default can be refused
    try expectHas(js, "if (e.key !== \"Escape\" || composing(e) || !(bubbleOf || $(\"settings\").open)) return;");
    const key = std.mem.indexOf(u8, js, "if ($(\"settings\").open) escapeSettings();").?;
    try t.expect(std.mem.lastIndexOf(u8, js[0..key], "e.preventDefault();") != null);
    try expectHas(js[key..], "}, true);");
    // the edit in the focused field is dropped before Settings closes
    const esc = std.mem.indexOf(u8, js, "function escapeSettings() {").?;
    const drop = std.mem.indexOfPos(u8, js, esc, "dropEdit(at);").?;
    try t.expect(drop < std.mem.indexOfPos(u8, js, esc, "closeSettings();").?);
    // a dropped field posts nothing, whatever fires as it loses the focus,
    // until it has the focus again or is typed in
    try expectHas(js, "if (dropped || (v === going && !lost)) return;");
    try expectHas(js, "dropOf.set(input, () => {\n    dropped = true;");
    try expectHas(js, "if (!edited(input) && input.getAttribute(\"aria-invalid\") === \"true\") return;\n    input.value = now();");
    try expectHas(js, "input.addEventListener(\"focus\", () => { dropped = false; input.title = \"\"; });");
    // (Settings open still, over words on their way: Enter there is an attempt)
    try expectHas(js, "if (e.key !== \"Enter\" || composing(e)) return;\n    dropped = false;\n    commit();");
    // a dialog's own cancel is refused and answered the same way, once
    try expectHas(js, "$(\"settings\").addEventListener(\"cancel\", (e) => {\n  e.preventDefault();\n  if (performance.now() - escapeAt > 250) escapeSettings();");
    // Close, Escape and a press beside the dialog all close through one
    // place, which stays open over words that are not saved
    try expectHas(js, "if (!wordsChanged() && !wordsGoing) {\n    $(\"settings\").close();");
    try expectHas(js, "$(\"settingsClose\").addEventListener(\"click\", closeSettings);");
    try t.expectEqual(1, std.mem.count(u8, js, "$(\"settings\").close()"));
    // the focus is never left nowhere, and a press on a bubble's words leaves it open
    try expectHas(js, "if (at === document.body || $(\"settings\").contains(at)) $(\"settingsBtn\").focus({ preventScroll: true });");
    try expectHas(js, "if (e.type === \"focusin\" && e.target.contains(bubble)) return;");
    try expectHas(js, "(wordsLost ? AWAY : \"Not saved.\") + \" Save or discard first.\"");
    // asked to close while the words are on their way: closed once they are taken
    try expectHas(js, "if (wordsLeave) closeSettings();");
    // what the owner typed last wins until harness has answered that value: a
    // state load leaves a field that has a save on its way, and only the
    // latest save's answer says or marks anything
    try expectHas(js, "if (!leftAlone(field) && (wordsPut === null || field.value === wordsPut)) {");
    try expectHas(js, "return () => turns.get(at) === mine;");
    // a one-line field nobody edited follows harness also with the focus in
    // it, and posts nothing; an edited one is left alone
    try expectHas(js, "if (!edited(input) && !lost && input.getAttribute(\"aria-invalid\") !== \"true\") return;");
    try expectHas(js, "const leftAlone = (input) => (document.activeElement === input && edited(input)) || underway.has(input) || input.getAttribute(\"aria-invalid\") === \"true\";");
    try expectHas(js, "dropped = false;\n    filled.delete(input);");
    // a list is compared with the choice asked for last, one thing's posts go
    // out in the order chosen (when the page is left, at once), and "Saved."
    // is said of the choice that stands
    try expectHas(js, "if (to === (on ? on.to : has())) return;");
    try expectHas(js, "const sent = before && !going ? after(before, send) : send();");
    try expectHas(js, "if (last() && stands() && waits !== true) tell(at, \"Saved.\");");
    // where replies are sent names every provider harness may be sending to:
    // the one it has, the ones asked for and not answered, the one in the list
    try expectHas(js, "say(v, [has, ...speakSent.map((x) => x.to), v])");
    // "the one it has" is what harness said last, also while a choice made here is on its way
    try expectHas(js, "const has = speakHas;");
    try expectHas(js, "if (d.settings && asked >= speakHasAt) {");
    // each field's posts reach harness in the order made, and no field waits for another
    try expectHas(js, "(v) => inTurn(id, async () => {");
    try expectHas(js, "    await post(\"personality\", { [key]: v });");
    try expectHas(js, "    await inTurn(\"whoWords\", () => post(\"personality\", { words }));");
    try expectHas(js, "(v) => inTurn(\"quiet\", async () => {");
    // a state asked for before one of them was answered puts no older value back
    inline for (.{ "whoName", "whoAddress", "whoLanguage", "whoWords" }) |id| try expectHas(js, "if (old(\"" ++ id ++ "\")) keep(d.personality, S.who, [");
    try expectHas(js, "if (old(\"quiet\")) keep(d.quiet, S.quiet, [\"hours\"]);");
    try expectHas(js, "inTurn(\"theme\", () => post(\"settings\", { theme: choice }))");
    try expectHas(js, "inTurn(\"size\", () => post(\"settings\", { avatar_size: size }))");
    try expectHas(js, "inTurn(\"float\", () => post(\"settings\", { float: on }))");
    try expectHas(js, "inTurn(\"float\", () => post(\"settings\", { float: !!on }))");
    // an option the arrow keys only pass is never sent: lists and groups wait in one function, and what waits goes out when Settings closes and when the page is left
    try expectHas(js, "for (const of of [$(\"sysProvider\"), $(\"speakSel\"), $(\"whoChoices\"), $(\"avatarChoices\"), themes]) {");
    try expectHas(js, "listChanged(box, \"whoPickOutcome\", () => pickWho(c))");
    try expectHas(js, "listChanged(box, \"avatarOutcome\", () => pickAvatar(name))");
    try expectHas(js, "if (listChanged(themes, \"themeOutcome\", () => pickTheme(r.value))) showTheme(r.value);");
    try expectHas(js, "addEventListener(\"pagehide\", goOut);");
    // a provider's field typed behind a choice of the provider that was then
    // refused is not sent: it stays, and says why
    try expectHas(js, "if (to === undefined || has() !== to) {");
    try expectHas(js, "throw new Error(\"Not saved: the provider wasn't changed.\", { cause: ");
    // (under the chat the provider's own reason is said, not this one)
    try expectHas(js, "alsoOnDesk(e.cause, first.firstChild.textContent);");
    try expectHas(js, "const to = on ? on.to : begunFor.has(id) ? begunFor.get(id) : has();");
    try expectHas(js, "(v) => ofProvider(\"system\", $(\"sysProvider\"), id, ");
    try expectHas(js, "(v) => ofProvider(\"speak\", $(\"speakSel\"), id, readsAloud, ");
    // a heading's name is its words: its "i" stands beside it, not in it
    try expectHas(deskFile("index.html").?, "<div class=\"headed\"><h3>Upload a photo</h3> <span class=\"info\">");
    try expectHas(deskFile("index.html").?, "<div class=\"headed\"><h3>Add an eyes-closed version</h3> <span class=\"info\">");
    // refused words are marked as a refused field is
    try expectHas(js, "if (changed && wordsRefused && !wordsLost) $(\"whoWords\").setAttribute(\"aria-invalid\", \"true\");");
    try expectHas(js, "else $(\"whoWords\").removeAttribute(\"aria-invalid\");");
    // a refusal's "Show all", and an open bubble, follow the size of the window, the dialog and its pane
    try expectHas(js, "if (fits === !more) return;");
    try expectHas(js, "for (const e of [$(\"settings\"), ...$(\"settings\").querySelectorAll(\".pane\")]) room.observe(e);");
    try expectHas(js, "if (!b || !$(\"settings\").contains(b) || bubbleRoom === roomNow()) return;");
    // with the focus on its "i" or in it, both come back into view; what keeps the focus in view then leaves it where it was placed
    try expectHas(js, "  if (read || b === document.activeElement) b.scrollIntoView({ block: \"nearest\" });\n  if (outOfView(b)) {");
    try expectHas(js, "if (s && !explained(s.a) && !(free");
    // the page behind the open dialog is held still
    try expectHas(js, "document.documentElement.classList.add(\"modal\");");
    try expectHas(deskFile("desk.css").?, "html.modal { overflow: hidden; }");
}

test "the_desks_settings_say_whose_a_model_is_what_waits_and_what_an_upload_replaces" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    const css = deskFile("desk.css").?;
    // a change that waits for the work under way is saved: one muted line,
    // never a refusal, and only when harness says so (an older one doesn't)
    try expectHas(html, "<p class=\"hint\" id=\"sysWaits\" role=\"status\" hidden></p>");
    // it stands once, under the field that was changed
    try t.expectEqual(1, std.mem.count(u8, html, "id=\"sysWaits\""));
    try expectHas(js, "if (waits) waitsUnder(id);");
    try expectHas(js, "const waits = sys.waits === true;");
    try expectHas(js, "\"Saved. It applies when the work under way ends.\"");
    try expectHas(html, "A change applies at once, or when the work under way ends.</p>");
    // a provider and its models go in one call; an empty model is never sent
    try expectHas(js, "const sent = withModels(to);");
    try expectHas(js, "if (m) sent[key] = m;");
    try expectHas(js, "if (key !== \"model\" && (!v || namesOwn(v))) continue;");
    try expectHas(js, "\"This model was set for \" + providerName(left.of) + \".\"");
    // the eyes-closed photo is no page-wide state: a new front photo is
    // fitted without one, and one is added only to a portrait that is there,
    // with that portrait's own photo
    try t.expect(std.mem.indexOf(u8, js, "lastClosed") == null);
    try expectHas(js, "return runFit(name, \"upOutcome\", photo, null, true);");
    try expectHas(js, "runFit(name, \"fitOutcome\", await frontOf(name), photo, false)");
    try expectHas(js, "[there ? \"\" : \"a portrait of your own\", photo(\"closedFile\")");
    // what an upload would replace is said before it, inline
    try expectHas(js, "typed + \" is there already: Upload replaces it.\"");
    // no field cuts what is typed or pasted: the limit is said, and harness answers
    const own = html[std.mem.indexOf(u8, html, "id=\"settings\"").?..];
    try t.expect(std.mem.indexOf(u8, own, "maxlength") == null);
    try expectHas(js, "const most = { whoName: 40, whoAddress: 40 };");
    // (counted as harness counts them: an emoji is one)
    try expectHas(js, "$(input.id + \"Hint\").hidden = v.length <= n || (v.length <= 2 * n && [...v].length <= n);");
    // a photo refused in the shut fold opens it, and a press on its way then does nothing
    try expectHas(js, "if (!own && fold && !fold.open) unfold(fold);");
    try expectHas(js, "if (!tooSoon(unfolded)) return;\n  e.preventDefault();");
    // the focus of a control that goes stays in its pane, and keys meant for that one do nothing
    try expectHas(js, "if (!had || !dlg.open || there(had.on)");
    try expectHas(js, "handedAt = performance.now();\n    to.focus({ preventScroll: true });\n  };\n  new MutationObserver(handOn).observe(dlg,");
    // (one taken out of the page too; one the owner left does not call the focus back)
    try expectHas(js, "if (had || left.on.isConnected || document.activeElement !== document.body) return;\n      had = left;\n      handOn();");
    try expectHas(js, "if (e.target !== handed || performance.now() - handedAt > 500");
    // a portrait refused once Settings is closed is said under the chat
    try expectHas(js, "alsoOnDesk(at, refusal(e, \"\"), unless(e, \"Portrait not saved: \"));");
    try expectHas(js, "if (!$(\"settings\").open) sayOnDesk(at, text, what, own);");
    // "Fit again" has its place always, and none of the three is disabled
    // while it works (a disabled button loses the focus)
    try expectHas(html, "<button type=\"button\" id=\"fitBtn\" class=\"btn cut-s\" aria-disabled=\"true\">Fit again</button>");
    try t.expect(std.mem.indexOf(u8, js, "$(\"fitBtn\").hidden") == null);
    try expectHas(js, "if ($(id).getAttribute(\"aria-disabled\") === \"true\") return;");
    // harness away while a photo is fitted is no missing file
    try expectHas(js, "if (x instanceof NoAnswer || x instanceof SignedOut) return x;");
    // no fact is shown before harness gave any
    try expectHas(html, "<p class=\"tally\" id=\"setLoading\" role=\"status\" hidden>Loading…</p>");
    try expectHas(js, "\"Settings didn't load: \" + factsWhy");
    try expectHas(css, ".no-facts > :is(#paneWho, #paneVoice, #paneSystem) { display: none; }");
    // one answer about the portrait stands at a time, and goes with it
    try expectHas(js, "for (const x of [\"upOutcome\", \"fitOutcome\"]) photoClear(x);");
    try expectHas(js, "if (photoTaken && !fitting && S.settings.avatar !== photoTaken.name) photoClear(photoTaken.at);");
    // a personality's portrait is compared with the one asked for last, and
    // is a change of its own under Portrait
    try expectHas(js, "const avatarNow = () => (avatarAsked ? avatarAsked.name : S.settings.avatar);");
    try expectHas(js, "if (avatar && avatar !== avatarNow() && (S.settings.avatars || []).includes(avatar)) pickAvatar(avatar);");
    // it is asked for in one place, once harness has taken the personality
    // and no other is on its way (harness would take a portrait for one it
    // refuses): of the one that stands, not when a portrait was chosen
    // meanwhile. The page left before that, the next desk in the tab asks
    try t.expectEqual(2, std.mem.count(u8, js, "bringPortrait()"));
    try expectHas(js, "if (queues.has(\"who\")) return;");
    try expectHas(js, "lastIndexOf(S.who.id);");
    try expectHas(js, "if (turn !== turns.get(\"avatarOutcome\") || waiting.has($(\"avatarChoices\"))) return;");
    try expectHas(js, "if (!(e instanceof NoAnswer)) bringing = bringing.filter((x) => x !== mine);");
    try expectHas(js, "sessionStorage.setItem(BRINGS, JSON.stringify(left));");
    try expectHas(js, "sessionStorage.removeItem(BRINGS);");
    // another voice drops the values refused for the one before
    try expectHas(js, "for (const [id, at] of speakFields) providerTaken(id, at, to);");
    // that no key is stored, or no address set, comes first, before what waits: a cut takes the wait
    try expectHas(js, "now.address !== false ? (now.key ? \"\" : \"key is stored\") : now.key ? \"address is set\" : \"key is stored and no address is set\";");
    try expectHas(js, ": model calls are refused.\" + (both ? \" Saved. It applies when the work under way ends.\" : \"\") : \"\";");
    try expectHas(html, "<div class=\"setting roomy\"><select id=\"sysProvider\"");
    // the workspace folder, where harness tells it
    try expectHas(html, "<dt hidden>Workspace folder</dt><dd class=\"mono\" id=\"sysWorkspace\" hidden></dd>");
    try expectHas(css, "@media (max-width: 680px) { .setting.roomy { --said: 40px; --lines: 2; } }");
    try expectHas(css, "@media (max-width: 360px) { .setting.roomy { --said: 58px; --lines: 3; } }");
}

test "a_refusal_in_settings_is_said_until_it_was_in_view_for_a_second" {
    const js = deskFile("desk.js").?;
    // the time it is in view starts anew once it isn't, or once something lies over it
    try expectHas(js, "const READ = 1000;");
    try expectHas(js, "r.top < view.bottom - 20)) && uncovered(p, view);");
    try expectHas(js, "if (!there) u.since = 0;");
    try expectHas(js, "else if (now - u.since >= READ) wasRead(id, u);");
    // (the lines that "Show all" leaves out are not waited for)
    try expectHas(js, "if (Math.min(r.bottom, box.bottom) - Math.max(r.top, box.top) < r.height / 2) continue;");
    // the desk says the latest and how many more there are, and what is left as one goes
    try expectHas(js, "ended(text) + (others ? \" \" + others + \" more in Settings.\" : \"\");");
    try expectHas(js, "if (deskSaid.own) sayOnDesk(deskSaid.at, deskSaid.raw, deskSaid.what, true);\n    else sayLeft();");
    // one of the top bar is none of Settings': it goes as harness is back, and leaves an older one there alone
    try expectHas(js, "const own = !here || $(at).hidden || !$(at).classList.contains(\"bad\");\n  if (!own) {\n    unseen.delete(at);");
    try t.expectEqual(2, std.mem.count(u8, js, "unless(e, \"Not saved: \"), here);"));
    try expectHas(js, "const others = unseen.size - (!own && unseen.has(at) ? 1 : 0);");
    try expectHas(js, "if (deskStands() && deskSaid.own && only(deskSaid.raw) && !deskSaid.text.endsWith(AWAY)) sayLeft();");
    // "Not saved." of a choice, harness back, stands until it was read from then on
    try expectHas(js, "if (choice) untilRead(id, name, \"Not saved: \", () => tell(id, \"\"));");
    // a choice's goes once harness has that value, and with another one than it had once it was seen
    try expectHas(js, "wanted.set(at, { to, has, had: has() });");
    try expectHas(js, "if (now !== to && u) {\n      u.over = goes;\n      continue;");
}

test "zoomed_into_the_desk_a_box_at_its_end_lets_the_view_move" {
    const css = deskFile("desk.css").?;
    const js = deskFile("desk.js").?;
    try expectHas(css, ":root { --ends: contain; }\n:root.zoomed { --ends: auto; }");
    // every such box goes by it: "contain" by itself stops the fingers that move the view
    try std.testing.expect(std.mem.find(u8, css, "overscroll-behavior: contain") == null);
    try expectHas(js, "classList.toggle(\"zoomed\", visualViewport.scale > 1.01);");
    try expectHas(js, "visualViewport.addEventListener(\"resize\", zoomed);");
    // a pane isn't at its end: it holds still under a bubble of its own, or it took the move before the view
    try expectHas(css, "#settings.held { --pane: hidden; }\n#settings.held.gutter { --bar: stable; }");
    try std.testing.expectEqual(2, std.mem.count(u8, css, "overflow-y: var(--pane, auto); overscroll-behavior: var(--ends); scrollbar-gutter: var(--bar, auto);"));
    try std.testing.expectEqual(4, std.mem.count(u8, js, "holdPane()")); // where it is, on a zoom, and as a bubble opens and shuts
    // a bubble that opens moves nothing under it, and "Close" by the keyboard is in view whole
    try expectHas(js, "\n  const stood = dlg.scrollTop;\n  bubble.hidden = false;\n");
    try expectHas(js, "\n  dlg.scrollTop = stood;\n");
    try expectHas(js, "  if (keyed && e.target !== fieldLeft) $(\"settings\").scrollTop = 0;\n");
}

test "in_a_low_window_the_texts_scroll_with_their_title" {
    const css = deskFile("float.css").?;
    const js = deskFile("float.js").?;
    // one box scrolls, not one in another: a line would go by with the inner one, unseen
    try expectHas(css, "\n.need .one .body, .need .one .draft { max-height: none; }\n.need .one { --fade: 16px; }\n");
    try expectHas(js, "      part.classList.toggle(\"one\", one);\n");
    // a title, a line and a step of 40 px have room in it over the fade, which hides as much as the page counts as hidden
    try expectHas(js, "      const keep = Math.min(76, part.offsetHeight);\n");
    try expectHas(css, ".need.more { -webkit-mask-image: linear-gradient(to bottom, #000 calc(100% - min(var(--fade, 28px), 100% / 3)), transparent);");
    try expectHas(js, "(faded ? Math.min(p.classList.contains(\"one\") ? 16 : 28, p.clientHeight / 3) : 0)");
}

test "the_desk_reads_an_answer_in_one_place" {
    const js = deskFile("desk.js").?;
    try expectHas(js, "  return readAnswer(r, ANSWERS[path.split(\"?\")[0]]);\n}");
    try expectHas(js, "const audio = await readAnswer(r, ANSWERS.speech);");
    // not JSON, or in another shape than the page needs: said in its own words
    try expectHas(js, "  if (r.ok && !file && fits(body, like)) return body;");
    try t.expect(std.mem.find(u8, js, ".json()") == null);
    // no body is read past the one place that knows an answer that broke off
    for ([_][]const u8{ ".text()", ".blob()" }) |read| try t.expect(std.mem.find(u8, js, read) == null);
    try expectHas(js, "    return await r[as]();\n  } catch (_) {\n    throw new BrokeOff(AWAY);");
}

test "the_other_pages_read_an_answer_in_one_place_too" {
    // whole, or it is no answer; of the shape the page needs, or that is
    // said: never "no items", nor a line of the log that was changed
    const js = [_]struct { []const u8, []const u8, []const u8 }{
        .{ @embedFile("apps/inbox/app.js"), "    if (r.ok && d && objects(d.items)) return d;", "        }, away);\n      }, away)" },
        .{ @embedFile("apps/files/app.js"), "    if (r.ok && shows(d)) return d;", "      }, away);\n    }, away);" },
        .{ @embedFile("apps/log/app.js"), "        if (r.ok && d && fits(d)) return d;", "      }, away);\n    }, away);" },
        .{ @embedFile("apps/common/shell.js"), "      if (r.ok && d && fits(d)) return d;", "    }, unanswered);" },
        .{ deskFile("float.js").?, "  if (r.ok && fits(body, ANSWERS[path.split(\"?\")[0]])) return body;", "    text = await r.text();\n  } catch (_) {\n    throw new BrokeOff(AWAY);" },
    };
    for (js) |x| {
        try expectHas(x[0], x[1]);
        try expectHas(x[0], x[2]);
    }
    // (the bar and the small window read two more quietly, a new version of
    // an app and a picture's file: nothing is said of those)
    for (js[0..3]) |x| {
        try t.expectEqual(1, std.mem.count(u8, x[0], ".text()"));
        try t.expect(std.mem.find(u8, x[0], ".json()") == null);
    }
    // an answer whose reply broke off did reach harness
    try expectHas(js[3][0], "(e && e.message === AWAY ? AWAY : UNREACHED)");
    try expectHas(js[4][0], "e instanceof BrokeOff ? AWAY : e instanceof NoAnswer ? \"The answer didn't reach harness.\"");
    try expectHas(deskFile("desk.js").?, "if (e instanceof BrokeOff) why = AWAY;");
    // and only harness's own words say that nothing came of it
    try expectHas(js[3][0], "b.unsure = !(e && e.own);");
    try expectHas(js[4][0], "if (!(e instanceof SignedOut) && !e.own) unsure = it;");
    try expectHas(deskFile("desk.js").?, "unsure = !(e instanceof SignedOut) && !e.own;");
    // a read of the state that failed is made again while the feed waits, by one of the two
    try expectHas(js[4][0], "if (!asking && (misses > 0 || S.out || (hold && hold.over))) againTimer = setTimeout(loadState, S.out ? 15000 : 4000);");
    // what came of an answer is harness's word, never a guess from an empty one
    for ([_][]const u8{ js[3][0], js[4][0], deskFile("desk.js").? }) |x| {
        try expectHas(x, "d.took === \"taken\"");
        try t.expect(std.mem.find(u8, x, "!d.said") == null);
    }
}

test "after_an_answer_that_broke_off_the_desk_claims_nothing_until_it_has_the_facts" {
    const js = deskFile("desk.js").?;
    try expectHas(js, "class BrokeOff extends NoAnswer {}");
    try expectHas(js, "const unless = (e, what) => (e instanceof BrokeOff ? \"\" : what);");
    // only facts asked for after it tell; a poll that was out already doesn't
    try expectHas(js, "if (asked < brokeAt) return askBack();");
    try expectHas(js, "outcome = { said: refusal(e, \"\"), ok: e instanceof BrokeOff ? null : false };");
}

test "the_desk_page_keeps_what_is_typed_with_its_own_conversation" {
    const html = deskFile("index.html").?;
    const js = deskFile("desk.js").?;
    // a draft for each conversation, in memory: it is private text
    try expectHas(js, "const drafts = new Map();");
    try expectHas(js, "if (was !== name) swapDraft(was);");
    // an item's words are the item's: those of a row that goes from the log
    // (another conversation is opened, a message is out of its last fifty)
    // are in the item's field under Needs you before anything else can run
    const drawn = std.mem.indexOf(u8, js, "wordsLeft.push(...wordsOf(going.flatMap((li) => [...li.querySelectorAll(\".item\")])));\n    sync(log, rows);").?;
    try t.expect(drawn < std.mem.indexOfPos(u8, js, drawn, "\n  if (wordsLeft.length && S.data) renderNeeds();\n").?);
    // (never the words for a question that asks for a secret: only that an answer was on its way)
    try expectHas(js, "items: [...wordsLeft, ...wordsOf(document.querySelectorAll(\"#needs .item, #log .item\"))].map((w) => (w.it.secret ? { ...w, words: \"\" } : w)).filter((w) => w.words || w.held),");
    try expectHas(js, "    if (input && w.held && !w.words) {\n      leftOnWay.push({ it: w.it, known: performance.now() + 5000 });");
    try expectHas(js, "    for (const box of copies(w.it)) if (!box.classList.contains(\"sent\")) say(box, UNREACHED, true);");
    // (in one column the chat's copy has no field: its words go there too,
    // and the focus with them)
    try expectHas(js, "function handWords() {\n  const boxes = [...$(\"log\").querySelectorAll(\".item\")].filter(typed);");
    try expectHas(js, "  handWords();\n  if (!card) return;\n  const to = there() && controls(there())[nth];");
    // (what the page stores is Mute, which lists are folded, and, as it is
    // left, what is typed and not sent: that goes with the tab alone, under
    // one key, which the next desk removes as it takes it; and so under
    // another the personalities whose portrait was not asked for yet, and the
    // name of the conversation it was on)
    try t.expectEqual(5, std.mem.count(u8, js, "Storage.setItem("));
    try t.expectEqual(3, std.mem.count(u8, js, "sessionStorage.setItem("));
    try t.expectEqual(1, std.mem.count(u8, js, "sessionStorage.setItem(CAME, S.conv);"));
    try expectHas(js, "sessionStorage.setItem(LEFT, text);");
    try t.expectEqual(1, std.mem.count(u8, js, "addEventListener(\"pagehide\", leaving);"));
    try t.expectEqual(1, std.mem.count(u8, js, " leaving("));
    const take = std.mem.indexOf(u8, js, "const text = sessionStorage.getItem(LEFT);").?;
    const gone = std.mem.indexOfPos(u8, js, take, "sessionStorage.removeItem(LEFT);").?;
    try t.expect(gone < std.mem.indexOfPos(u8, js, take, "JSON.parse(text)").?);
    // "Your own words" of Settings not saved are such a text
    // a message still on its way as the page is left goes with the tab too; the next desk looks for it in harness's
    // history by its number, never sends it again, and gives it back where harness doesn't have it
    try expectHas(js, "way: S.pending.filter((x) => !x.sent).map((x) => [x.conv, titleOf(x.conv), x.text, x.after, shownOf(x), x.does]),");
    try expectHas(js, "const i = has.findIndex((m) => isRow(x, m));");
    try expectHas(js, "(x.row ? m.id === x.row : m.id > (x.after || 0)) && sameWords(m.text, x.text);");
    // an answer to a question for a secret stands withheld from its first frame, and is back in the field only when harness hasn't got it
    try expectHas(js, "sig: shownOf(x), make: () => pendingEl(x)");
    // (and what no open item has as its number may be the secret itself)
    try expectHas(js, "waits = !S.data || S.items.some((it) => it.secret), behind = behindAnswer(text);");
    try expectHas(js, "if (waits && !S.items.some((it) => String(it.id) === (slip || first))) return \"/answer (withheld)\";");
    // (nor is what follows a slip in the command's name shown: core.zig's slipWord)
    try expectHas(js, "return waits && word !== text ? word + \" (withheld)\" : text;");
    try expectHas(js, "if (!out && !err.own && shownOf(mine) !== text) {");
    // nor do its words stand in the card's field once they are sent, in either copy of the card
    try expectHas(js, "  for (const x of copies(it)) {\n    still(x, true, pressed);\n    // (what is typed in the other one may be the same)\n    if (text && typed(x)) withhold(x);\n  }");
    try expectHas(js, "asked >= i.known) i.classList.remove(\"withheld\");");
    // and none are left in either once the question is closed, sent or not
    try expectHas(js, "  if (!it.secret) return;\n  for (const box of copies(it)) {\n    const i = box.querySelector(\".answer input\");\n    if (!i) continue;\n    i.value = \"\";");
    try t.expectEqual(2, std.mem.count(u8, js, "    if (stays(box)) continue;\n    forget(box.it);\n"));
    try expectHas(js, "    sent.at = performance.now();\n    forget(it);\n");
    try expectHas(js, "\"unknown\")) {\n    forget(it);\n");
    try expectHas(js, "    if (w.it.secret) continue;\n    const old = itemBox(w.it, false, true);");
    try expectHas(deskFile("desk.css").?, ".item .answer input.withheld { -webkit-text-security: disc; }");
    try expectHas(js, "      unsent(x.conv, x.text, x.why || \"the page was reloaded before harness had it\", x.does);");
    try t.expectEqual(1, std.mem.count(u8, js, "post(\"send\", { conv: mine.conv, text, ...(to && to.names) });"));
    // the address names the open conversation, and another one named there is opened
    try expectHas(js, "if (to && to !== S.conv && (!S.data || listed(to))) openConv(to);\n  else address();");
    // the card never stands over its frame's top
    try expectHas(js, "if (over()) $(\"card\").classList.add(\"cut\");\n  if (over()) frame.classList.add(\"short\");");
    // the outline stands beside the card, as a portrait does, and isn't drawn where the card has its face
    try expectHas(js, "stage.classList.toggle(\"bare\", large && (head.height < 40 || (!!card && near(head, card, 0) && card.top < head.bottom - head.height / 4)));");
    try expectHas(deskFile("desk.css").?, ".empty-stage.tight .btn, .empty-stage.bare .bust { visibility: hidden; }");
    // the skip link stays while it has the focus, though nothing waits any more
    try expectHas(js, "e.hidden = !S.items.length && document.activeElement !== e;");
    try expectHas(js, "$(\"skipNeeds\").addEventListener(\"blur\", () => setTimeout(skipWord, 0));");
    // the switch and its "i" share no place to press
    try expectHas(deskFile("desk.css").?, "@media (max-width: 380px) { .chat-head .info { margin-left: 1px; } }");
    try expectHas(js, "own: ownLeft(),");
    try expectHas(js, "if (typeof left.own === \"string\") ownBack = left.own;");
    // a refused message goes back to the conversation it was written in:
    // the field only while that one is open, else its draft, or under the
    // chat when it is gone
    try expectHas(js, "unsent(mine.conv, text, out ? \"\" : err.message, mine.does);");
    try expectHas(js, "if (conv === S.conv) {");
    try expectHas(js, "return showLost(conv, text);");
    try expectHas(html, "<div class=\"stray\" id=\"stray\" role=\"group\" aria-label=\"Not sent\"");
    // a key held down from a button that has just gone sends nothing
    try expectHas(js, "  if (e.repeat) return;\n  // (this key is the press, not the last click: that one may have been long before)\n  presses = [];\n  sendMessage();");
    // five whole lines, in the script as in the stylesheet
    try expectHas(js, "const FIELD_MAX = 130;");
    try expectHas(deskFile("desk.css").?, "height: 44px; max-height: 130px;");
    // rows left out at the top are said to be
    try expectHas(js, "\"Earlier messages aren't shown.\"");
    // opened with the mouse beside the chat, the next words are for it; from the
    // keyboard the focus stays in the list, and a finger brings no keyboard up
    try expectHas(js, "} else if (fromList && !keyed && window.matchMedia(\"(pointer: fine)\").matches) {");
    // "harness isn't answering." is said of a refused message only while it is
    // true: once harness is back it says "Not sent.", here and in the drafts.
    // The same for a window that was signed out
    try expectHas(js, "if (why === AWAY || why === GONE) awayNote(reasonOver);");
    try expectHas(js, "reasonNow([AWAY, GONE], OVER);");
    try expectHas(js, "reasonNow([AWAY], GONE);");
    // (Settings: a list's head with nothing in it to be seen takes no room)
    try expectHas(deskFile("desk.css").?, ".list-top:not(:has(> :not([hidden], .sr))) { padding-bottom: 0; }");
    try expectHas(js, "(why === OVER ? \".\" : \": \" + ended(why))");
}

test "the_desk_page_reads_a_replys_forms_into_elements_and_an_item_never" {
    const js = deskFile("desk.js").?;
    // a model writes these texts, maybe from a hostile page: elements are
    // made one by one and filled with text, no markup is ever parsed
    for ([_][]const u8{ "innerHTML", "outerHTML", "insertAdjacentHTML", "createContextualFragment", "DOMParser", "document.write" }) |way|
        try t.expect(std.mem.indexOf(u8, js, way) == null);
    // the owner approves exactly the characters shown: an item's text and
    // the owner's own words are never formatted
    try expectHas(js, "const formed = (m) => m.from === \"harness\" && !m.item && !m.plain;");
    // a hidden character's code stands in a marked box in an item's title,
    // text, draft and answers, made of text and spans; the letters stay
    try expectHas(js, "if (t) e.append(i % 2 ? el(\"span\", \"spelled\", t) : t); });");
    try expectHas(js, "const d = bidi.text(paths(spell(el(\"div\", draft ? \"body draft\" : \"body\"), text), true), under);");
    try expectHas(js, "bidi.text(paths(spell(el(\"div\", \"title\"), ");
    // (the room a title's path has to break is an empty element, no letter)
    // (an option is whole, what stands round it runs on: one rule on the desk and in the floating window)
    const float_js = deskFile("float.js").?;
    for ([_][]const u8{ js, float_js }) |page| try expectHas(page, "\nconst paths = bidi.paths;\n");
    // the title of a run stands in quotation marks where it is the owner's own words
    for ([_][]const u8{ js, float_js }) |page| try expectHas(page, "const label = r.said ? \"“\" + r.label + \"”\" : r.label;");
    try expectHas(deskFile("float.css").?, "\n.need .opt { display: inline-block; max-width: 100%; }\n.need .dash { white-space: nowrap; }");
    try expectHas(float_js, "const title = bidi.text(paths(put(el(\"div\", \"title\"), name || kindOf(it))), bidi.call(name));");
    try expectHas(deskFile("float.css").?, "white-space: pre-wrap; overflow-wrap: anywhere; text-wrap: balance; }");
    try expectHas(js, "const b = bidi.apart(spell(el(\"button\", \"cut-s\" + (REFUSING.includes(c.key) ? \"\" : \" allows\")), c.label || \"\"));");
    try expectHas(deskFile("desk.css").?, ".spelled { color: var(--bad); box-shadow: inset 0 0 0 1px currentColor;");
    // links: http and https only, no way back to this page, and the host
    // the address really has wherever the words don't show it
    try expectHas(js, "return /^https?:$/.test(u.protocol) && u.host ? u : null;");
    try expectHas(js, "a.target = \"_blank\";");
    try expectHas(js, "a.rel = \"noopener noreferrer\";");
    try expectHas(js, "[a, \" \", el(\"span\", \"host\", \"(\" + url.host + \")\")]");
    // the unseen marks that turn letters around do nothing in a link's words, its code included
    try expectHas(js, "s.split(/([\\u202a-\\u202e\\u2066-\\u2069]+)/).forEach((x, i) => {");
    try expectHas(js, "mark.style.display = \"inline-block\";");
    try expectHas(js, "return inLink ? linkWords(to, x) : drawText(");
    try expectHas(js, "else if (inLink) linkWords(e, formText(x.parts));");
    // no lookbehind: the whole script would not run in an older WebKit
    try t.expect(std.mem.indexOf(u8, js, "(?<!") == null);
    try t.expect(std.mem.indexOf(u8, js, "(?<=") == null);
}

test "the_desk_page_reads_nothing_aloud_into_an_open_microphone_and_keeps_a_refused_recording" {
    const js = deskFile("desk.js").?;
    try expectHas(js, "if (S.speaking || opening || recorder) return;");
    try expectHas(js, "if (S.speaking) stopReading();");
    // with "Off", chosen here or in another window, the reading ends and
    // what waits is dropped; while a choice is on its way no next one begins
    try expectHas(js, "if (speakHas === \"off\") readingOff();");
    try expectHas(js, "if (to === \"off\") readingOff();");
    try expectHas(js, "if (S.settings.speak === \"off\" || speakHas === \"off\") return false;");
    try expectHas(js, "if (speakSent.length > 0) return;");
    try expectHas(deskFile("index.html").?, "With Off, nothing is read, urgent alerts included.");
    // the recording's own line, which no other sentence clears
    try expectHas(deskFile("index.html").?, "<p class=\"compose-note\" id=\"recNote\" role=\"status\" hidden></p>");
    try expectHas(js, "recKept = { conv, blob, type, full, why: \"\" };");
    try expectHas(js, "[\"Try again\", () => sendRecording(r)]");
    // it is told from a text that wasn't sent
    try expectHas(js, "r.why ? \"Recording not sent\" + (other && \" to \" + other) + \": \"");
    // refused and small enough it goes with the tab; else the browser asks, and only then
    try expectHas(js, "const REC_MOST = 2 * 1024 * 1024;");
    try expectHas(js, "if (!recNow && !(recKept && recKept.why && !recKept.data)) return;");
}

test "the_desk_page_keeps_to_its_own_facts_and_says_where_speech_goes" {
    const js = deskFile("desk.js").?;
    // while speaking the card says so, never the reply's words
    try expectHas(js, "\"Reading a reply aloud\"");
    try t.expect(std.mem.indexOf(u8, js, "one = S.lastSpoken") == null);
    // a provider's voice: the replies go to it, said inline
    try expectHas(js, "\"Replies are sent to \"");
    try expectHas(deskFile("index.html").?, "id=\"speakWhere\"");
    // a provider's model and voice, labelled; Gemini's free tier said
    // inline, never inside an "i" bubble
    const html = deskFile("index.html").?;
    try expectHas(html, "<label for=\"speakModel\">Model</label>");
    try expectHas(html, "<label for=\"speakVoice\">Voice</label>");
    const free = std.mem.indexOf(u8, html, "id=\"speakFree\"").?;
    try expectHas(html[free..], "on Gemini's free tier, Google may use the spoken text to improve its products. A key on a paid plan keeps it out.");
    // it names the choice it is about
    try expectHas(html[free..], "With <span id=\"speakFreeWho\">");
    try expectHas(js, "put($(\"speakFreeWho\"), all.filter((x) => x.api === \"gemini\").map((x) => providerName(x.name)).join(\", \"));");
    const line_at = std.mem.indexOf(u8, html, "on Gemini's free tier").?;
    try t.expect(!inBubble(html, line_at));
    try expectHas(js, "\"Not read aloud: \"");
    // seen before choosing: shown whenever a Gemini-format voice is offered
    try expectHas(js, "$(\"speakFree\").hidden = !(S.settings.speakers || []).some((x) => x.api === \"gemini\");");
    // the floating window closed by its own button while harness can't save that: said, and no facts open it again
    try expectHas(js, "    floatShut = !on;\n    // (the button was pressed since: what comes of that counts)\n    if (!(err instanceof SignedOut) && !queues.has(\"float\")) note(\"composeNote\", notChanged(err), true);");
    // (what harness said before the last press of the button is no word on it)
    try expectHas(js, "if (d.settings && !d.settings.float && !old(\"float\")) floatShut = false;");
    try expectHas(js, "if (d.settings && (old(\"float\") || floatShut)) keep(d.settings, S.settings, [\"float\"]);");
    // the ring of any button that is off or held, and of an answer's field on its way, is at full strength: the words alone are dim
    try expectHas(deskFile("desk.css").?, "\n  :is(button[aria-disabled=\"true\"], button.far, .settling button, button.settling, .item:not(.gone) .answer input:read-only):focus-visible:not(.pressed, .send) { opacity: 1; -webkit-text-fill-color: color-mix(in srgb, currentColor var(--left, 50%), transparent); }\n");
    // "Send" while it is off is dull: its ring is an unfilled button's
    try expectHas(deskFile("desk.css").?, "\n.send[aria-disabled=\"true\"]:focus-visible { --focus-edge: var(--cyan); --focus-in: 0px; }");
    try expectHas(deskFile("desk.css").?, "\n  .send:not([aria-disabled=\"true\"]):focus-visible, ");
    // the bubble of the chat's "i" is clear of the ring round it, and a long name over a message breaks
    try expectHas(deskFile("desk.css").?, "width: min(380px, 100%); max-width: none; margin-top: 6px; }");
    try expectHas(deskFile("desk.css").?, ".msg .who { font-size: 13px; color: var(--muted); font-variant-numeric: tabular-nums; overflow-wrap: anywhere; }");
    // targets of 44 px, the "i" too
    try expectHas(deskFile("desk.css").?, ".info > button { width: 44px; height: 44px;");
    // a chat message's own buttons (a quick reply) are styled as an item's are
    try expectHas(deskFile("desk.css").?, ".item .choices button, .msg > .choices button { height: 44px;");
    // no answer is drawn stronger than another, and 12 px part them (8 in the small window, where harness's three share a row)
    for ([_][]const u8{ "desk.css", "float.css", "desk.js", "float.js" }) |name| {
        try t.expect(std.mem.indexOf(u8, deskFile(name).?, "button.first") == null);
        try t.expect(std.mem.indexOf(u8, deskFile(name).?, "first\" : \"\"") == null);
    }
    try expectHas(deskFile("desk.css").?, ".item .choices, .msg > .choices { position: relative; display: flex; gap: 12px;");
    try expectHas(deskFile("desk.css").?, ".item .choices > button + .answer { margin-top: -6px; }");
    try expectHas(deskFile("float.css").?, ".need .choices { display: flex; flex-wrap: wrap; gap: 8px;");
    // the key that ends an input method's word is no Enter, in a WebKit that says so by its code alone too
    try expectHas(deskFile("desk.js").?, "const composing = (e) => e.isComposing || e.keyCode === 229;");
    try expectHas(deskFile("desk.js").?, "if (e.key !== \"Enter\" || e.shiftKey || composing(e)) return;");
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, deskFile("desk.js").?, "isComposing || "));
    // the apps, from the side panel
    try expectHas(deskFile("index.html").?, "id=\"apps\"");
    try expectHas(js, "\"/desk/apps/\"");
    // (an app whose files changed outside harness is listed too, and marked)
    try expectHas(js, "if (app.changed) link.append(\" \", el(\"small\", null, \"changed\"));");
    // (and two of one title have their names beside them, as on the page of apps)
    try expectHas(js, "const twin = !app.changed && all.some((x) => x.name !== app.name && x.title.toLowerCase() === app.title.toLowerCase());");
    try expectHas(js, "else if (twin) link.append(\" \", el(\"small\", null, app.name));");
}
