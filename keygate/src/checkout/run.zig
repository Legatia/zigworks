//! `keygate checkout`: one payment, one shop, one Chrome window of
//! keygate's own. The request (one JSON object on standard input) names
//! the card, the shop's domain, the amount and currency, the checkout
//! page's address and the shop's cookies. keygate checks it against the
//! card's `[card:NAME]` rules (payees, limits per payment and per month,
//! expiry), starts Chrome with a fresh profile over a pipe, logs `opened`
//! once it has started (a Chrome that doesn't start is a refusal, not
//! counted), shows a first page that says what was approved, and after "Continue to
//! the shop" opens the checkout page. It follows every address the
//! window's top page has (check.Chain) and fills the card once, into
//! fields found by their `autocomplete` names, only on the shop's page or
//! a payment provider's the shop led to, and only in the page itself or a
//! provider's frame. The owner presses the shop's Pay button. The answer
//! comes when the window closes: `paid` when the page left the address it
//! had when the card was filled, else `closed`.
//!
//! While the window is open keygate holds an exclusive lock on
//! `checkout-open` beside the log, which names its process id (harness
//! refuses desktop control meanwhile, and a second checkout is refused);
//! the lock goes with keygate however it ends. The wallets' lock is held
//! only to check, count and log, never for the window's whole time. The
//! window's profile is a new folder in the temporary folder, and the
//! shop's pages run in an in-memory browser context of its own: nothing
//! the shop's pages hold is kept in the profile.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const rules = @import("../rules.zig");
const gate = @import("../gate.zig");
const wallets = @import("../wallets.zig");
const cards = @import("../cards.zig");
const check = @import("check.zig");
const cdp = @import("cdp.zig");
const browser = @import("browser.zig");

const is_windows = builtin.os.tag == .windows;

// ---- the request ----

/// A cookie as DevTools gives it (Network.Cookie). The fields the request
/// names, then DevTools' others, which are taken (sameSite is used) so
/// that a hand-over of `Network.getAllCookies` reads as it is.
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8,
    path: []const u8,
    secure: bool,
    httpOnly: bool,
    /// Seconds since 1970; -1 or none: a session cookie.
    expires: ?f64 = null,
    session: ?bool = null,
    size: ?u64 = null,
    sameSite: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    sameParty: ?bool = null,
    sourceScheme: ?[]const u8 = null,
    sourcePort: ?i64 = null,
    partitionKey: ?std.json.Value = null,
    partitionKeyOpaque: ?bool = null,
};

pub const Request = struct {
    card: []const u8,
    payee_domain: []const u8,
    /// "42", "42.5", "42.50": a decimal in the currency's places.
    amount: []const u8,
    currency: []const u8,
    url: []const u8,
    cookies: []const Cookie = &.{},
};

/// The longest request (its cookies make it long).
pub const max_request = 1 << 20;

/// One object with these fields only: an unknown field, a repeated one or
/// one of another type is an error.
pub fn parseRequest(a: Allocator, bytes: []const u8) !Request {
    return std.json.parseFromSliceLeaky(Request, a, bytes, .{ .allocate = .alloc_always });
}

// ---- what drives a checkout ----

pub const Chrome = union(enum) {
    /// browser.find, with the rules' `[checkout] chrome` (null: none)
    find: ?[]const u8,
    path: []const u8,
    /// none (a test's)
    missing,
};

/// The rules' card sections, or what is wrong with the rules file.
pub const Rules = union(enum) { ok: []const rules.Card, err: []const u8 };

/// When a test's hook is called: the first page shown; every turn of the
/// window's loop (about every 100 ms); after the fill; when the page left
/// the checkout.
pub const Stage = enum { first_page, tick, filled, paid };

/// For the tests only: something done in the window at each stage, as the
/// owner would (press Continue, close the window). `target` is the page's.
pub const Hook = struct {
    ptr: *anyopaque,
    on: *const fn (ptr: *anyopaque, s: *cdp.Session, stage: Stage, target: []const u8) void,
};

pub const Config = struct {
    ctx: wallets.Ctx,
    cards: Rules,
    /// keygate's environment (Chrome gets a few of its variables).
    env: *const std.process.Environ.Map,
    chrome: Chrome = .{ .find = null },
    /// A test build: localhost, 127.0.0.1 and .test names, over http.
    allow_local: bool,
    headless: bool,
    /// Go on to the shop without waiting for "Continue to the shop" (a
    /// headless test build only).
    continue_at_once: bool,
    extra_args: []const []const u8 = &.{},
    /// The window's time, from its opening.
    window_ms: i64 = 30 * std.time.ms_per_min,
    /// How long the card fields are looked for, from the shop's page.
    fill_ms: i64 = 10 * std.time.ms_per_min,
    poll_ms: i64 = 500,
    hook: ?Hook = null,
    /// The folder the window's profile is made in (null: the system's
    /// temporary folder, from `env`).
    temp: ?[]const u8 = null,
    /// Leave the profile's folder after the window (a test looks in it).
    keep_profile: bool = false,
};

/// The answer's JSON (one line, without its newline); `ok` false: exit 1.
pub const Answer = struct { ok: bool, json: []const u8 };

/// The signal keygate was told to end by while a checkout window was open
/// or being opened (POSIX), if any: once `checkout` has returned (the
/// window closed, its profile removed, its outcome logged) keygate ends by
/// it with `endBySignal`, giving no answer.
pub fn endedBySignal() ?std.posix.SIG {
    return cdp.ending.signal();
}
pub const endBySignal = cdp.ending.endBySignal;

// ---- addresses ----

fn localName(host: []const u8) bool {
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
        (host.len > 5 and std.ascii.endsWithIgnoreCase(host, ".test"));
}

/// Whether a page may hold the card: https; in a test build also http on
/// localhost, 127.0.0.1 and .test names.
pub fn secureEnough(url: []const u8, allow_local: bool) bool {
    var hb: [253]u8 = undefined;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return check.hostOf(url, &hb) != null;
    if (allow_local and std.ascii.startsWithIgnoreCase(url, "http://")) return localName(check.hostOf(url, &hb) orelse return false);
    return false;
}

/// Why the checkout may not start at `url` for `payee`, or null if it may:
/// an https page on the payee's domain, and the payee not a payment
/// provider (a provider's hosted checkout handed in directly could be
/// anyone's).
pub fn urlRefusal(url: []const u8, payee: []const u8, providers: []const []const u8, allow_local: bool) ?[]const u8 {
    for (providers) |p| if (check.hostMatches(p, payee) or check.hostMatches(payee, p))
        return "the payee's domain is a payment provider's; a checkout starts on the shop's own page";
    if (!secureEnough(url, allow_local)) return "the checkout address is not an https page";
    var hb: [253]u8 = undefined;
    const host = check.hostOf(url, &hb) orelse return "the checkout address has no host";
    if (!check.hostMatches(host, payee)) return "the checkout address is not on the payee's domain";
    return null;
}

fn noFragment(url: []const u8) []const u8 {
    return url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
}

// ---- the log ----

const Line = struct {
    result: []const u8,
    payee: ?[]const u8 = null,
    amount: ?[]const u8 = null,
    currency: ?[]const u8 = null,
    reason: ?[]const u8 = null,
};

/// `{"time","card","action":"checkout","result","payee","amount","currency","reason"?}`
fn logLine(ctx: wallets.Ctx, now: i64, card: []const u8, l: Line) !void {
    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var tb: [20]u8 = undefined;
    try w.print("{{\"time\":\"{s}\",\"card\":", .{gate.isoTime(&tb, now)});
    try gate.jsonString(&w, card);
    try w.writeAll(",\"action\":\"checkout\",\"result\":");
    try gate.jsonString(&w, l.result);
    inline for (.{ "payee", "amount", "currency" }) |k| if (@field(l, k)) |v| {
        try w.writeAll(",\"" ++ k ++ "\":");
        try gate.jsonString(&w, v);
    };
    if (l.reason) |r| {
        try w.writeAll(",\"reason\":");
        try gate.jsonString(&w, gate.cut(r, 240));
    }
    try w.writeAll("}\n");
    var lg = try gate.Log.open(ctx.io, ctx.log_path);
    defer lg.close(ctx.io);
    try lg.writeBytes(ctx.io, w.buffered());
}

/// What is known of a request, for its log lines: only what has been
/// checked (a name, a domain, a formatted amount, a currency).
const Known = struct {
    card: []const u8 = "",
    payee: ?[]const u8 = null,
    amount: ?[]const u8 = null,
    currency: ?[]const u8 = null,

    fn line(k: Known, result: []const u8, reason: ?[]const u8) Line {
        return .{ .result = result, .payee = k.payee, .amount = k.amount, .currency = k.currency, .reason = reason };
    }
};

fn answerWhy(a: Allocator, why: []const u8) ![]const u8 {
    var w: Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("{\"ok\":false,\"why\":");
    try gate.jsonString(&w.writer, why);
    try w.writer.writeAll("}");
    return w.written();
}

/// The answer when `keygate checkout` itself failed (an error, not a
/// refusal): still the one JSON line its caller reads.
pub fn errorAnswer(a: Allocator, err: anyerror) []const u8 {
    const why = std.fmt.allocPrint(a, "keygate could not run the checkout ({s})", .{@errorName(err)}) catch
        return "{\"ok\":false,\"why\":\"keygate could not run the checkout\"}";
    return answerWhy(a, why) catch "{\"ok\":false,\"why\":\"keygate could not run the checkout\"}";
}

/// The refusal for an opened checkout at line `n` of the log that can't be
/// read and may be this card's this month.
fn unreadableWhy(a: Allocator, n: usize, log_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "line {d} of the log ({s}) is an opened checkout that can't be read and may be this card's this month, " ++
        "so this month's total isn't known: mend that line by hand, or remove it if that checkout's window never opened, then try again", .{ n, log_path });
}

/// Logged as refused, and answered.
fn refuse(a: Allocator, ctx: wallets.Ctx, k: Known, why: []const u8) !Answer {
    logLine(ctx, ctx.now, k.card, k.line("refused", why)) catch {};
    return .{ .ok = false, .json = try answerWhy(a, why) };
}

/// `minor` with `places` decimals: "42.00", "4200" (JPY).
pub fn fmtAmount(buf: *[32]u8, minor: u64, places: u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    const p = std.math.powi(u64, 10, places) catch unreachable;
    w.print("{d}", .{minor / p}) catch unreachable;
    if (places > 0) {
        var digits: [19]u8 = undefined;
        var frac = minor % p;
        var i: usize = places;
        while (i > 0) : (i -= 1) {
            digits[i - 1] = '0' + @as(u8, @intCast(frac % 10));
            frac /= 10;
        }
        w.writeByte('.') catch unreachable;
        w.writeAll(digits[0..places]) catch unreachable;
    }
    return w.buffered();
}

/// The amounts of the card's `opened` checkouts in `currency` this UTC
/// month (`ctx.now`'s), from the log; null: none. Read under a shared lock
/// on the log, as `countSigned` reads it.
pub fn monthTotal(ctx: wallets.Ctx, card: []const u8, currency: [3]u8) !?u64 {
    var bad: usize = 0;
    return monthTotalAt(ctx, card, currency, &bad);
}

/// `monthTotal`; on error.LogUnreadable, `bad_line` is the number (from 1)
/// of the log's line that can't be read.
pub fn monthTotalAt(ctx: wallets.Ctx, card: []const u8, currency: [3]u8, bad_line: *usize) !?u64 {
    var tb: [20]u8 = undefined;
    const month = gate.isoTime(&tb, ctx.now)[0..7];
    var f = Io.Dir.cwd().openFile(ctx.io, ctx.log_path, .{ .lock = .shared }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer f.close(ctx.io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.reader(ctx.io, &buf);
    const L = struct {
        time: []const u8,
        card: []const u8,
        action: []const u8,
        result: []const u8,
        payee: ?[]const u8 = null,
        amount: ?[]const u8 = null,
        currency: ?[]const u8 = null,
        reason: ?[]const u8 = null,
    };
    const opened = "\"action\":\"checkout\",\"result\":\"opened\"";
    var total: ?u64 = null;
    var n: usize = 0;
    while (try wallets.nextLogLine(&r.interface, opened)) |got| {
        n += 1;
        const line = switch (got) {
            .line => |l| l,
            // too long to read whole: if it holds an opened checkout, the
            // month's total isn't known
            .long => |has| {
                if (!has) continue;
                bad_line.* = n;
                return error.LogUnreadable;
            },
        };
        if (std.mem.indexOf(u8, line, opened) == null) continue;
        // a line holds one entry, or a killed writer's cut one glued to the
        // next: each starts at {"time": (in the lines' strings a quote is
        // escaped, so nothing else does)
        var rest = line;
        while (rest.len > 0) {
            const next = std.mem.indexOfPos(u8, rest, 1, "{\"time\":") orelse rest.len;
            const part = rest[0..next];
            rest = rest[next..];
            if (std.mem.indexOf(u8, part, opened) == null) continue;
            var pbuf: [8192]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&pbuf);
            const l = std.json.parseFromSliceLeaky(L, fba.allocator(), part, .{ .ignore_unknown_fields = true }) catch {
                // an opened entry that doesn't read: the month's total is
                // unknown, unless it is plainly another month's or card's
                if (!mayBeOf(part, month, card)) continue;
                bad_line.* = n;
                return error.LogUnreadable;
            };
            if (l.time.len < 7 or !std.mem.eql(u8, l.time[0..7], month)) continue;
            if (!std.mem.eql(u8, l.card, card) or !std.mem.eql(u8, l.action, "checkout") or !std.mem.eql(u8, l.result, "opened")) continue;
            if (!std.mem.eql(u8, l.currency orelse continue, &currency)) continue;
            const minor = rules.parseAmount(l.amount orelse continue, currency) orelse continue;
            total = std.math.add(u64, total orelse 0, minor) catch std.math.maxInt(u64);
        }
    }
    return total;
}

/// Whether a log entry that doesn't read could be `card`'s in `month`
/// ("2026-12"): yes unless its time and card can be read and one differs.
fn mayBeOf(part: []const u8, month: []const u8, card: []const u8) bool {
    const tp = "{\"time\":\"";
    if (!std.mem.startsWith(u8, part, tp) or part.len < tp.len + 7) return true;
    const m = part[tp.len..][0..7];
    for (m, 0..) |c, i| if (if (i == 4) c != '-' else !std.ascii.isDigit(c)) return true;
    if (!std.mem.eql(u8, m, month)) return false;
    const cp = "\"card\":\"";
    const ci = std.mem.indexOf(u8, part, cp) orelse return true;
    const v = part[ci + cp.len ..];
    const end = std.mem.indexOfScalar(u8, v, '"') orelse return true;
    if (std.mem.indexOfScalar(u8, v[0..end], '\\') != null) return true;
    return std.mem.eql(u8, v[0..end], card);
}

// ---- checkout-open ----

pub fn ownPid() u32 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

fn stateFile(a: Allocator, log_path: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ std.fs.path.dirname(log_path) orelse ".", name });
}

/// Whether a checkout window is open: a keygate holds the lock on
/// `checkout-open` beside the log (a file nobody holds is left from a
/// keygate that ended, whatever process id it names). The id of that
/// keygate, or 0 when it can't be read.
pub fn openPid(io: Io, a: Allocator, log_path: []const u8) !?u32 {
    const path = try stateFile(a, log_path, "checkout-open");
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer f.close(io);
    // a shared lock, let go at once: a claim that meets it tries again
    if (try f.tryLock(io, .shared)) {
        f.unlock(io);
        return null;
    }
    // after the first byte (the one Windows locks)
    var b: [24]u8 = undefined;
    const n = f.readPositionalAll(io, &b, 1) catch 0;
    return std.fmt.parseInt(u32, std.mem.trim(u8, b[0..n], " \r\n"), 10) catch 0;
}

/// `checkout-open` at `path`, made or taken over, with this process's id
/// in it and its exclusive lock held: kept until `releaseOpen`, or until
/// keygate ends. Null: another keygate holds it (a window is open). Called
/// under the wallets' lock, as `releaseOpen` is.
pub fn claimOpen(io: Io, path: []const u8) !?Io.File {
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .permissions = if (is_windows) .default_file else .fromMode(0o600) });
    var tries: u32 = 0;
    while (!(f.tryLock(io, .exclusive) catch |e| {
        f.close(io);
        return e;
    })) : (tries += 1) {
        // a `checkout status` looks with a shared lock, for a moment
        if (tries >= 10) {
            f.close(io);
            return null;
        }
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    errdefer f.close(io);
    var b: [16]u8 = undefined;
    try f.setLength(io, 0);
    try f.writePositionalAll(io, std.fmt.bufPrint(&b, "\n{d}\n", .{ownPid()}) catch unreachable, 0);
    return f;
}

/// Removes `checkout-open`, then lets go of its lock.
pub fn releaseOpen(io: Io, f: *Io.File, path: []const u8) void {
    Io.Dir.cwd().deleteFile(io, path) catch {};
    f.close(io);
}

/// `releaseOpen` under the wallets' lock (taken if it can be), once.
fn letGo(ctx: wallets.Ctx, held: *?Io.File, path: []const u8) void {
    var f = held.* orelse return;
    held.* = null;
    const lock: ?Io.File = wallets.lockWallets(ctx) catch null;
    defer if (lock) |l| l.close(ctx.io);
    releaseOpen(ctx.io, &f, path);
}

// ---- the window's profile, cookies and first page ----

/// Chrome's own card saving, address autofill and password manager off.
const preferences =
    \\{"autofill":{"enabled":false,"credit_card_enabled":false,"profile_enabled":false},
    \\"credentials_enable_service":false,"profile":{"password_manager_enabled":false},
    \\"payments":{"can_make_payment_enabled":false},"download_restrictions":3}
;

/// The system's temporary folder, from keygate's environment: TMPDIR (else
/// /tmp); on Windows TEMP, else TMP.
fn tempRoot(env: *const std.process.Environ.Map) ?[]const u8 {
    const names: []const []const u8 = if (is_windows) &.{ "TEMP", "TMP" } else &.{"TMPDIR"};
    for (names) |n| if (env.get(n)) |v| if (v.len > 0 and std.fs.path.isAbsolute(v)) return v;
    return if (is_windows) null else "/tmp";
}

/// A new profile folder for one window, under `cfg.temp` or the system's
/// temporary folder, with a name of its own.
fn newProfile(a: Allocator, io: Io, cfg: *const Config) ![]const u8 {
    const root = cfg.temp orelse tempRoot(cfg.env) orelse return error.NoTemporaryFolder;
    var r: [8]u8 = undefined;
    io.random(&r);
    const dir = try std.fmt.allocPrint(a, "{s}{c}keygate-checkout-{x}", .{ std.mem.trimEnd(u8, root, "/\\"), std.fs.path.sep, &r });
    try prepareProfile(io, a, dir);
    return dir;
}

/// Where the open window's profile folder is noted, beside the log:
/// a keygate killed with its window open leaves its profile (the shop's
/// cookies among it), and the next checkout removes it from this note.
const profile_note = "checkout-profile-path";

/// Notes `profile` as the open window's, owner-only. A note that can't be
/// written leaves only what a killed keygate would have left before.
fn noteProfile(io: Io, a: Allocator, log_path: []const u8, profile: []const u8) void {
    const path = stateFile(a, log_path, profile_note) catch return;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = profile, .flags = .{ .permissions = if (is_windows) .default_file else .fromMode(0o600) } }) catch {};
}

fn forgetProfile(io: Io, a: Allocator, log_path: []const u8) void {
    const path = stateFile(a, log_path, profile_note) catch return;
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// Removes the window's profile folder, then its note; a folder that
/// could not be removed stays noted, for the next checkout to remove.
/// Windows: a file in it can stay held for a moment after the browser's
/// job is ended (a process of it still ending on a busy machine, or a
/// virus scanner reading what it wrote), so a held file is waited for, up
/// to `drop_wait_ms`; a browser still running holds its files longer, and
/// its profile stays noted.
fn dropProfile(io: Io, a: Allocator, log_path: []const u8, profile: []const u8) void {
    dropSingleton(io, a, profile);
    var waited: u32 = 0;
    while (true) {
        Io.Dir.cwd().deleteTree(io, profile) catch |e| switch (e) {
            error.FileBusy, error.AccessDenied => if (is_windows and waited < drop_wait_ms) {
                io.sleep(.fromMilliseconds(50), .awake) catch return;
                waited += 50;
                continue;
            } else return,
            else => return,
        };
        break;
    }
    forgetProfile(io, a, log_path);
}

const drop_wait_ms = 5000;

/// POSIX: the folder Chrome makes beside the profile, in the temporary
/// folder (com.google.Chrome.XXXXXX: its SingletonSocket, and a
/// SingletonCookie link), and links from the profile's SingletonSocket.
/// Chrome removes it when it ends by itself; a Chrome that was killed
/// (keygate told to end, or a Chrome that didn't close when asked) leaves
/// it. Removed only when the link leads to a folder right beside the
/// profile, and only those two entries in it, then the folder if it is
/// empty: nothing else is followed or removed.
fn dropSingleton(io: Io, a: Allocator, profile: []const u8) void {
    if (is_windows) return;
    const link = std.fs.path.join(a, &.{ profile, "SingletonSocket" }) catch return;
    var b: [4096]u8 = undefined;
    const n = Io.Dir.cwd().readLink(io, link, &b) catch return;
    const target = b[0..n];
    if (!std.mem.eql(u8, std.fs.path.basename(target), "SingletonSocket")) return;
    const folder = std.fs.path.dirname(target) orelse return;
    const name = std.fs.path.basename(folder);
    if (name.len == 0 or eq(name, ".") or eq(name, "..") or eq(name, std.fs.path.basename(profile))) return;
    const beside = std.fs.path.dirname(profile) orelse return;
    if (!eq(std.fs.path.dirname(folder) orelse return, beside)) return;
    var d = Io.Dir.cwd().openDir(io, folder, .{ .follow_symlinks = false }) catch return;
    defer d.close(io);
    for ([_][]const u8{ "SingletonSocket", "SingletonCookie" }) |entry| d.deleteFile(io, entry) catch {};
    // only when empty
    Io.Dir.cwd().deleteDir(io, folder) catch {};
}

/// Whether `name` is one `newProfile` gives: keygate-checkout- and 16
/// lowercase hex digits.
fn profileName(name: []const u8) bool {
    const prefix = "keygate-checkout-";
    if (name.len != prefix.len + 16 or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Removes the profile folder a killed keygate's note names, when the
/// note names one of keygate's (an absolute path to a folder named as
/// `newProfile` names them), then the note. Called with checkout-open
/// held, so no window of this wallet is open. null: none is left; else
/// why the checkout is refused: a folder that can't be removed stays
/// noted, and no new window opens while it is there (it may hold a
/// shop's cookies, and a second note would take the first one's place).
fn removeLeftProfile(io: Io, a: Allocator, log_path: []const u8) ?[]const u8 {
    const path = stateFile(a, log_path, profile_note) catch return "keygate ran out of memory";
    var b: [4096]u8 = undefined;
    const left = Io.Dir.cwd().readFile(io, path, &b) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return std.fmt.allocPrint(a, "{s}, which names the profile folder a checkout window left, can't be read ({s}): remove that folder and this note, then try again", .{ path, @errorName(e) }) catch "keygate ran out of memory",
    };
    if (std.fs.path.isAbsolute(left) and profileName(std.fs.path.basename(left))) {
        dropSingleton(io, a, left);
        Io.Dir.cwd().deleteTree(io, left) catch |e|
            return std.fmt.allocPrint(a, "the profile folder an earlier checkout window left, {s}, could not be removed ({s}); it may hold a shop's cookies: remove it (close any Chrome still using it), then try again", .{ left, @errorName(e) }) catch "keygate ran out of memory";
    }
    Io.Dir.cwd().deleteFile(io, path) catch {};
    return null;
}

/// A new, empty profile at `dir` (whatever was there is removed) with
/// keygate's preferences.
pub fn prepareProfile(io: Io, a: Allocator, dir: []const u8) !void {
    try Io.Dir.cwd().deleteTree(io, dir);
    const default = try std.fs.path.join(a, &.{ dir, "Default" });
    try Io.Dir.cwd().createDirPath(io, default);
    if (!is_windows) {
        // .iterate: on Linux a folder opened without it is an O_PATH
        // handle, and fchmod on one fails with EBADF (a panic in Debug)
        var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
    }
    const p = try std.fs.path.join(a, &.{ default, "Preferences" });
    var f = try Io.Dir.cwd().createFile(io, p, .{ .permissions = if (is_windows) .default_file else .fromMode(0o600) });
    defer f.close(io);
    try f.writeStreamingAll(io, preferences);
}

/// A cookie for the payee's domain, one under it, or a parent of it that
/// a shop can have (`.shop.example` for `www.shop.example`; never a
/// public suffix, a single label or an address).
fn keepCookie(c: Cookie, payee: []const u8) bool {
    const d = if (c.domain.len > 0 and c.domain[0] == '.') c.domain[1..] else c.domain;
    if (d.len == 0) return false;
    if (check.hostMatches(d, payee)) return true;
    return check.hostMatches(payee, d) and check.validRequestDomain(d, false);
}

fn writeCookies(w: *Io.Writer, cookies: []const Cookie, payee: []const u8) !usize {
    var n: usize = 0;
    try w.writeAll("{\"cookies\":[");
    for (cookies) |c| {
        if (!keepCookie(c, payee)) continue;
        if (n > 0) try w.writeByte(',');
        n += 1;
        try w.print("{{\"name\":{f},\"value\":{f},\"domain\":{f},\"path\":{f},\"secure\":{s},\"httpOnly\":{s}", .{
            std.json.fmt(c.name, .{}),         std.json.fmt(c.value, .{}),          std.json.fmt(c.domain, .{}), std.json.fmt(c.path, .{}),
            if (c.secure) "true" else "false", if (c.httpOnly) "true" else "false",
        });
        if (c.expires) |e| if (!(c.session orelse false) and e > 0 and std.math.isFinite(e)) try w.print(",\"expires\":{d}", .{e});
        if (c.sameSite) |s| for ([_][]const u8{ "Strict", "Lax", "None" }) |ok| if (std.mem.eql(u8, s, ok)) try w.print(",\"sameSite\":\"{s}\"", .{ok});
        try w.writeByte('}');
    }
    try w.writeAll("]}");
    return n;
}

/// Storage.setCookies's params for the cookies whose domain is the
/// payee's or under it; null when none is. In one buffer of its exact
/// size, which the caller wipes and frees.
pub fn cookieParams(gpa: Allocator, cookies: []const Cookie, payee: []const u8) !?[]u8 {
    var dbuf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &dbuf);
    var d: Io.Writer.Discarding = .init(&dbuf);
    if (try writeCookies(&d.writer, cookies, payee) == 0) return null;
    const out = try gpa.alloc(u8, @intCast(d.fullCount()));
    var w: Io.Writer = .fixed(out);
    _ = writeCookies(&w, cookies, payee) catch unreachable;
    return out;
}

/// `params` (`{"cookies":[...]}`) with the browser context's id added, in
/// one buffer of its exact size that the caller wipes and frees.
fn inContext(gpa: Allocator, params: []const u8, context: []const u8) ![]u8 {
    if (params.len < 2 or params[0] != '{') return error.BadParams;
    const fmt = "{{\"browserContextId\":{f},{s}";
    const args = .{ std.json.fmt(context, .{}), params[1..] };
    const out = try gpa.alloc(u8, @intCast(std.fmt.count(fmt, args)));
    _ = std.fmt.bufPrint(out, fmt, args) catch unreachable;
    return out;
}

/// The name of the function the first page's button calls.
const binding = "keygateContinue";

/// The window's first page: what was approved, and one button.
pub fn firstPage(a: Allocator, amount: []const u8, currency: []const u8, domain: []const u8, last4: [4]u8) ![]u8 {
    return std.fmt.allocPrint(a, "<!doctype html><meta charset=utf-8><title>Checkout</title>" ++
        "<style>body{{font:16px/1.5 system-ui,sans-serif;max-width:36em;margin:3em auto;padding:0 16px}}button{{font:inherit;padding:.5em 1em}}</style>" ++
        "<p>Approved: {s} {s} to {s}. Card ****{s}. keygate fills the card on the shop's checkout page; you press the shop's Pay button.</p>" ++
        "<button id=go onclick=\"this.disabled=true;" ++ binding ++ "('go')\">Continue to the shop</button>", .{ amount, currency, domain, &last4 });
}

pub fn dataUrl(a: Allocator, html: []const u8) ![]u8 {
    const prefix = "data:text/html;charset=utf-8;base64,";
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, prefix.len + enc.calcSize(html.len));
    @memcpy(out[0..prefix.len], prefix);
    _ = enc.encode(out[prefix.len..], html);
    return out;
}

// ---- the checkout ----

/// Checks `bytes` (the request), and if every check passes opens the
/// window and answers when it closes. Every refusal and outcome is a log
/// line; the answer never holds a card's or a cookie's value.
pub fn checkout(a: Allocator, cfg: Config, bytes: []const u8) !Answer {
    const ctx = cfg.ctx;
    var k: Known = .{};
    if (bytes.len > max_request) return refuse(a, ctx, k, "the request is longer than a checkout request can be");
    // the parser's copies (the cookies' values among them) in one buffer, wiped after
    const pbuf = try ctx.gpa.alloc(u8, 4 * max_request);
    defer {
        std.crypto.secureZero(u8, pbuf);
        ctx.gpa.free(pbuf);
    }
    var fba: std.heap.FixedBufferAllocator = .init(pbuf);
    const r = parseRequest(fba.allocator(), bytes) catch |e|
        return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the request is not a checkout request ({s})", .{@errorName(e)}));
    if (!rules.validCardName(r.card)) return refuse(a, ctx, k, "the card's name uses a-z, 0-9, - and _, at most 59 characters");
    k.card = try a.dupe(u8, r.card);
    if (!check.validRequestDomain(r.payee_domain, cfg.allow_local))
        return refuse(a, ctx, k, "the payee's domain is not one a shop can have (an IP address, a local name, a single label or a public suffix)");
    const payee = try std.ascii.allocLowerString(a, r.payee_domain);
    k.payee = payee;
    const places = (if (r.currency.len == 3) rules.decimals(r.currency[0..3].*) else null) orelse
        return refuse(a, ctx, k, try std.fmt.allocPrint(a, "keygate doesn't take the currency {s}", .{gate.cut(r.currency, 16)}));
    const currency: [3]u8 = r.currency[0..3].*;
    const minor = rules.parseAmount(r.amount, currency) orelse
        return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the amount is not a positive decimal with at most {d} decimals in {s}", .{ places, &currency }));
    var ab: [32]u8 = undefined;
    k.amount = try a.dupe(u8, fmtAmount(&ab, minor, places));
    k.currency = try a.dupe(u8, &currency);
    const money: rules.Money = .{ .currency = currency, .minor = minor };
    // a machine without Chrome says so whatever the rules are
    const chrome: []const u8 = switch (cfg.chrome) {
        .path => |p| p,
        .missing => return refuse(a, ctx, k, "no Chrome or Chromium was found"),
        .find => |configured| blk: {
            var snap = false;
            break :blk (browser.find(a, ctx.io, cfg.env, configured, &snap) catch null) orelse
                return refuse(a, ctx, k, if (snap) browser.snap_refusal else "no Chrome or Chromium was found");
        },
    };

    // the card's rules
    const sections = switch (cfg.cards) {
        .ok => |c| c,
        .err => |e| return refuse(a, ctx, k, try std.fmt.allocPrint(a, "keygate's rules: {s}", .{e})),
    };
    const card = for (sections) |c| {
        if (std.mem.eql(u8, c.name, r.card)) break c;
    } else return refuse(a, ctx, k, try std.fmt.allocPrint(a, "no [card:{s}] section in keygate's rules", .{r.card}));
    if (card.payees) |ps| for (ps) |p| {
        if (check.hostMatches(payee, p)) break;
    } else return refuse(a, ctx, k, "the payee is not on the card's payees list");
    if (card.expires) |e| if (ctx.now >= e) return refuse(a, ctx, k, "the card's rule expired");
    const providers = card.providers orelse &check.default_providers;
    if (urlRefusal(r.url, payee, providers, cfg.allow_local)) |why| return refuse(a, ctx, k, why);
    var ob: [64]u8 = undefined;
    if (check.overLimits(&ob, card, money, null)) |why| return refuse(a, ctx, k, try a.dupe(u8, why));

    const cookies = try cookieParams(ctx.gpa, r.cookies, payee);
    defer if (cookies) |c| {
        std.crypto.secureZero(u8, c);
        ctx.gpa.free(c);
    };

    // under the wallets' lock: no other window, the stored card, the
    // month's checkouts, checkout-open claimed
    const open_path = try stateFile(a, ctx.log_path, "checkout-open");
    var last4: [4]u8 = undefined;
    var open_held: ?Io.File = null;
    // whatever happens from here: checkout-open let go
    defer letGo(ctx, &open_held, open_path);
    {
        var held = wallets.lockWallets(ctx) catch |e|
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the log's lock can't be taken ({s}): no window is opened without it", .{@errorName(e)}));
        defer held.close(ctx.io);
        if (try openPid(ctx.io, a, ctx.log_path) != null) return refuse(a, ctx, k, "a checkout window is already open");
        var s = (cards.load(ctx, r.card) catch |e|
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "card {s} could not be read from the store ({s})", .{ r.card, @errorName(e) }))) orelse
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "no card is stored as {s}", .{r.card}));
        defer s.free(ctx.gpa);
        if (cards.expired(s.exp_month, s.exp_year, ctx.now)) return refuse(a, ctx, k, "the card has expired");
        last4 = s.number[s.number.len - 4 ..][0..4].*;
        var bad_line: usize = 0;
        const month = monthTotalAt(ctx, r.card, currency, &bad_line) catch |e| return refuse(a, ctx, k, switch (e) {
            error.LogUnreadable => try unreadableWhy(a, bad_line, ctx.log_path),
            else => try std.fmt.allocPrint(a, "the log could not be read ({s})", .{@errorName(e)}),
        });
        if (check.overLimits(&ob, card, money, month)) |why| return refuse(a, ctx, k, try a.dupe(u8, why));
        open_held = (claimOpen(ctx.io, open_path) catch |e|
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "checkout-open could not be written ({s})", .{@errorName(e)}))) orelse
            return refuse(a, ctx, k, "a checkout window is already open");
        // no window of this wallet is open: one a killed keygate left goes
        if (removeLeftProfile(ctx.io, a, ctx.log_path)) |why| return refuse(a, ctx, k, why);
    }
    const plan: Plan = .{
        .card = k.card,
        .payee = payee,
        .url = try a.dupe(u8, r.url),
        .providers = providers,
        .first_page = try dataUrl(a, try firstPage(a, k.amount.?, k.currency.?, payee, last4)),
        .cookies = cookies,
    };

    // from here to the outcome's line, a signal ends the window, not keygate
    // (`end`, deferred first, runs last: after the profile is dropped and
    // the outcome logged)
    cdp.ending.begin();
    defer cdp.ending.end();
    // Chrome, with a profile of its own: a Chrome that doesn't start is a
    // refusal (no window, nothing toward per_month)
    const profile = newProfile(a, ctx.io, &cfg) catch |e|
        return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the checkout window could not be opened: its profile folder could not be made ({s})", .{@errorName(e)}));
    var profile_left = true;
    if (!cfg.keep_profile) noteProfile(ctx.io, a, ctx.log_path, profile);
    defer if (profile_left and !cfg.keep_profile) dropProfile(ctx.io, a, ctx.log_path, profile);
    const s = cdp.Session.open(ctx.gpa, ctx.io, chrome, profile, .{ .headless = cfg.headless, .env = cfg.env, .extra_args = cfg.extra_args }) catch |e|
        return refuse(a, ctx, k, if (cdp.ending.wasAsked())
            "keygate was told to end (a signal) while the checkout window was being opened; no window was opened"
        else
            try std.fmt.allocPrint(a, "the checkout window could not be opened: Chrome did not start, or ended at once ({s})", .{@errorName(e)}));
    var session_open = true;
    defer if (session_open) s.close();
    // it started: from here the window counts, whatever its outcome
    {
        var held = wallets.lockWallets(ctx) catch |e|
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the log's lock can't be taken ({s}); the window was closed", .{@errorName(e)}));
        defer held.close(ctx.io);
        logLine(ctx, ctx.now, k.card, k.line("opened", null)) catch |e|
            return refuse(a, ctx, k, try std.fmt.allocPrint(a, "the log could not be written ({s}); the window was closed", .{@errorName(e)}));
    }
    const t0 = nowMs(ctx.io);
    const out = runWindow(a, &cfg, &plan, s);
    // closed, and its profile removed, before the window counts as over
    session_open = false;
    s.close();
    profile_left = false;
    if (!cfg.keep_profile) dropProfile(ctx.io, a, ctx.log_path, profile);
    finish(ctx, k, open_path, &open_held, &out, t0);
    return .{ .ok = true, .json = if (out.paid)
        "{\"ok\":true,\"outcome\":\"paid\"}"
    else if (out.unknown)
        "{\"ok\":true,\"outcome\":\"unknown\"}"
    else
        "{\"ok\":true,\"outcome\":\"closed\"}" };
}

const Outcome = struct {
    paid: bool = false,
    /// Ended by a signal before the page showed it paid: whether the owner
    /// pressed Pay isn't known (logged `unknown`, not `closed`).
    unknown: bool = false,
    reason: ?[]const u8 = null,
};

/// The outcome's log line and checkout-open's removal, under the lock.
fn finish(ctx: wallets.Ctx, k: Known, open_path: []const u8, held_open: *?Io.File, out: *const Outcome, t0: i64) void {
    const now = ctx.now + @divFloor(nowMs(ctx.io) - t0, std.time.ms_per_s);
    const held: ?Io.File = wallets.lockWallets(ctx) catch null;
    defer if (held) |h| h.close(ctx.io);
    logLine(ctx, now, k.card, k.line(if (out.paid) "paid" else if (out.unknown) "unknown" else "closed", out.reason)) catch {};
    if (held_open.*) |*f| releaseOpen(ctx.io, f, open_path);
    held_open.* = null;
}

const Plan = struct {
    card: []const u8,
    payee: []const u8,
    url: []const u8,
    providers: []const []const u8,
    first_page: []const u8,
    cookies: ?[]const u8,
};

fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn runWindow(a: Allocator, cfg: *const Config, plan: *const Plan, s: *cdp.Session) Outcome {
    const ctx = cfg.ctx;
    var w: Window = .{ .gpa = ctx.gpa, .io = ctx.io, .cfg = cfg, .plan = plan, .s = s };
    defer w.deinit();
    // what Chrome sends is parsed here: the card can be in it (a form the
    // shop submits), so every byte is zeroed before it is let go
    var wiping: Wiping = .{ .child = ctx.gpa };
    var arena_state: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena_state.deinit();
    w.run(&arena_state) catch |e| switch (e) {
        error.BrowserGone => w.closed = true,
        else => w.broken = @errorName(e),
    };
    return w.outcome(a);
}

// ---- the window ----

pub const Wiping = cdp.Wiping;

const get_document = "{\"depth\":-1,\"pierce\":true}";
/// The top page's requests are watched for their addresses only: no
/// bodies kept, and a script's posted data not sent with its event. (A
/// form's post that navigates the page is sent whatever the limit: it is
/// wiped with everything else Chrome sends, see Wiping.)
pub const network_enable = "{\"maxTotalBufferSize\":1,\"maxResourceBufferSize\":1,\"maxPostDataSize\":1}";
const auto_attach = "{\"autoAttach\":true,\"waitForDebuggerOnStart\":false,\"flatten\":true}";
const empty_fn = "function(){return this.value===''}";
/// Types `v` into the field, in one task of the field's own document: the
/// focus is put on it and checked there, and the text goes into that
/// document's selection, so nothing can take the focus in between and a
/// frame of another site never gets it (Input.insertText goes to whatever
/// frame has the focus when it arrives). A field in a shadow root: the
/// document's activeElement is its host, so the check goes up from the
/// field: each root's activeElement is the field or the host below, to
/// the document (a closed shadow root too, which the host doesn't show).
/// false: not typed.
const type_fn = "function(v){this.focus();var n=this,r=n.getRootNode();" ++
    "while(r!==document){if(!r.host||r.activeElement!==n)return false;n=r.host;r=n.getRootNode()}" ++
    "if(document.activeElement!==n||!document.hasFocus())return false;" ++
    "return document.execCommand('insertText',false,v)===true}";
/// Chooses the option whose value (or text, when it has no value) is `v`
/// as a number: "07" or "7" for July, "2030" or "30" for 2030.
const select_fn = "function(v){var n=parseInt(v,10);function m(s){s=s.trim();if(s===v)return true;if(!/^\\d+$/.test(s))return false;" ++
    "var k=parseInt(s,10);return k===n||(k<100&&n>=100&&k===n%100)}for(var i=0;i<this.options.length;i++){var o=this.options[i];" ++
    "if(m(o.value)||(o.value===''&&m(o.text))){this.selectedIndex=i;this.dispatchEvent(new Event('input',{bubbles:true}));" ++
    "this.dispatchEvent(new Event('change',{bubbles:true}));return true}}return false}";

/// A card field found in a document: where, which, and how to fill it.
const Found = struct {
    session: []const u8,
    node: i64,
    field: check.Field,
    maxlen: ?u32,
    select: bool,
    object: []const u8 = "",
};

const Window = struct {
    gpa: Allocator,
    io: Io,
    cfg: *const Config,
    plan: *const Plan,
    s: *cdp.Session,
    /// The page's main frame (and target) id.
    main_frame: []u8 = &.{},
    /// The frames on other sites (each a target of its own).
    children: std.ArrayList(Child) = .empty,
    chain: check.Chain = .{},
    /// The shop's address was opened: top-page addresses go into `chain`.
    tracking: bool = false,
    loaded: bool = false,
    continued: bool = false,
    closed: bool = false,
    timed_out: bool = false,
    /// Events were lost: nothing more is filled.
    lost: bool = false,
    filled: bool = false,
    /// Nothing more is filled (the card is gone from the store).
    gave_up: bool = false,
    paid: bool = false,
    /// Top-page navigations since tracking began (a fill under way stops
    /// when it changes).
    nav_count: u32 = 0,
    /// The top page's address when the card was filled (no fragment).
    fill_url: ?[]u8 = null,
    number_since: ?i64 = null,
    frame_refused: bool = false,
    /// A page of the shop has been shown (committed) in the window: only
    /// then does a provider's page count as one the shop led to, not one
    /// reached by redirects from `url` alone (an open redirect on the shop).
    shop_shown: bool = false,
    /// Why nothing was filled (yet).
    why: []const u8 = "no card number field was found",
    broken: ?[]const u8 = null,

    fn deinit(w: *Window) void {
        for (w.children.items) |c| c.free(w.gpa);
        w.children.deinit(w.gpa);
        if (w.main_frame.len > 0) w.gpa.free(w.main_frame);
        if (w.fill_url) |u| w.gpa.free(u);
    }

    fn outcome(w: *const Window, a: Allocator) Outcome {
        if (w.paid) return .{ .paid = true };
        // told to end: the window closed before the page could show
        // whether Pay was pressed
        const told = cdp.ending.wasAsked();
        const end: []const u8 = if (told)
            "keygate was told to end (a signal) and closed the window; whether it was paid is not known; "
        else if (w.broken) |b|
            std.fmt.allocPrint(a, "keygate could not drive the window ({s}); ", .{b}) catch ""
        else if (w.timed_out) "the window's time ran out; " else "";
        if (w.filled) return .{ .unknown = told, .reason = std.fmt.allocPrint(a, "{s}the card was filled; the page did not leave the checkout", .{end}) catch "the card was filled" };
        return .{ .unknown = told, .reason = std.fmt.allocPrint(a, "{s}nothing was filled: {s}", .{ end, w.why }) catch "nothing was filled" };
    }

    fn callHook(w: *Window, stage: Stage) void {
        if (w.cfg.hook) |h| h.on(h.ptr, w.s, stage, w.main_frame);
    }

    fn lose(w: *Window) void {
        w.lost = true;
        w.why = "keygate lost track of the window's pages";
    }

    /// Takes in what Chrome sent; fail-closed when any of it was lost.
    fn drain(w: *Window, a: Allocator) void {
        if (w.s.gone()) w.closed = true;
        if (w.lost) return;
        const evs = w.s.events(a) catch return w.lose();
        for (evs) |e| w.handle(a, e);
    }

    /// A fresh arena, and the events so far.
    fn step(w: *Window, arena_state: *std.heap.ArenaAllocator) Allocator {
        // given back (and so wiped), not kept for reuse with its bytes in it
        _ = arena_state.reset(.free_all);
        const a = arena_state.allocator();
        w.drain(a);
        return a;
    }

    fn handle(w: *Window, a: Allocator, e: cdp.Event) void {
        const page = w.s.page_session;
        const m = e.method;
        const on_page = if (e.session_id) |sid| std.mem.eql(u8, sid, page) else false;
        if (eq(m, "Target.attachedToTarget")) {
            const sid = str(field(e.params, "sessionId")) orelse return;
            const info = field(e.params, "targetInfo");
            if (!eq(str(field(info, "type")) orelse "", "iframe")) return;
            const c = Child.make(w.gpa, sid, str(field(info, "targetId")) orelse "", e.session_id orelse "") catch return w.lose();
            w.children.append(w.gpa, c) catch {
                c.free(w.gpa);
                return w.lose();
            };
            // its own frames (a 3-D Secure check's among them) are attached too
            _ = w.s.call(a, "Target.setAutoAttach", auto_attach, sid) catch {};
        } else if (eq(m, "Target.detachedFromTarget")) {
            const sid = str(field(e.params, "sessionId")) orelse return;
            if (eq(sid, page)) {
                w.closed = true;
                return;
            }
            for (w.children.items, 0..) |c, i| if (eq(c.session, sid)) {
                w.children.orderedRemove(i).free(w.gpa);
                break;
            };
        } else if (eq(m, "Target.targetDestroyed") or eq(m, "Target.targetCrashed")) {
            if (eq(str(field(e.params, "targetId")) orelse "", w.main_frame)) w.closed = true;
        } else if (!on_page) {
            return;
        } else if (eq(m, "Inspector.detached")) {
            w.closed = true;
        } else if (eq(m, "Runtime.bindingCalled")) {
            if (eq(str(field(e.params, "name")) orelse "", binding)) w.continued = true;
        } else if (eq(m, "Page.loadEventFired")) {
            w.loaded = true;
        } else if (!w.tracking) {
            return;
        } else if (eq(m, "Network.requestWillBeSent")) {
            // every address the top page goes to, redirects included
            if (!eq(str(field(e.params, "type")) orelse "", "Document")) return;
            if (!eq(str(field(e.params, "frameId")) orelse "", w.main_frame)) return;
            w.push(str(field(field(e.params, "request"), "url")) orelse "");
        } else if (eq(m, "Page.frameNavigated")) {
            const fr = field(e.params, "frame");
            if (field(fr, "parentId") != null or !eq(str(field(fr, "id")) orelse "", w.main_frame)) return;
            const url = str(field(fr, "url")) orelse "";
            w.push(url);
            var hb: [253]u8 = undefined;
            if (check.hostMatches(check.hostOf(url, &hb) orelse "", w.plan.payee)) w.shop_shown = true;
            w.topChanged(url);
        } else if (eq(m, "Page.navigatedWithinDocument")) {
            if (!eq(str(field(e.params, "frameId")) orelse "", w.main_frame)) return;
            w.topChanged(str(field(e.params, "url")) orelse "");
        }
    }

    /// One more top-page address (the same host again is not repeated).
    fn push(w: *Window, url: []const u8) void {
        w.nav_count +%= 1;
        var hb: [253]u8 = undefined;
        const h = check.hostOf(url, &hb) orelse "";
        if (w.chain.n > 0 and !w.chain.overflow and eq(w.chain.host(w.chain.n - 1), h)) return;
        w.chain.push(url);
    }

    fn topChanged(w: *Window, url: []const u8) void {
        if (!w.filled or w.paid) return;
        const at_fill = w.fill_url orelse return;
        if (!eq(noFragment(url), at_fill)) {
            w.paid = true;
            w.callHook(.paid);
        }
    }

    fn pageAlive(w: *Window, a: Allocator) bool {
        const r = w.s.call(a, "Target.getTargets", "{}", null) catch return false;
        const infos = field(r, "targetInfos") orelse return false;
        if (infos != .array) return false;
        for (infos.array.items) |info| if (eq(str(field(info, "targetId")) orelse "", w.main_frame)) return true;
        return false;
    }

    fn run(w: *Window, arena_state: *std.heap.ArenaAllocator) !void {
        const s = w.s;
        const page = s.page_session;
        var a = arena_state.allocator();
        const end = nowMs(w.io) + w.cfg.window_ms;
        // the shop's cookies (the payee's domain's, and its parents'), in
        // the window's own context; a cookie Chrome won't take costs only a
        // login
        if (w.plan.cookies) |c| {
            const params = try inContext(w.gpa, c, s.context);
            defer {
                std.crypto.secureZero(u8, params);
                w.gpa.free(params);
            }
            _ = s.call(a, "Storage.setCookies", params, null) catch |e| switch (e) {
                error.BrowserGone => return e,
                else => {},
            };
        }
        const tree = try s.call(a, "Page.getFrameTree", "{}", page);
        w.main_frame = try w.gpa.dupe(u8, str(field(field(field(tree, "frameTree"), "frame"), "id")) orelse return error.NoPage);

        // the first page, keygate's own, with its one button
        _ = try s.call(a, "Runtime.enable", "{}", page);
        _ = try s.call(a, "Runtime.addBinding", "{\"name\":\"" ++ binding ++ "\"}", page);
        a = w.step(arena_state);
        w.loaded = false;
        _ = try s.call(a, "Page.navigate", try navParams(a, w.plan.first_page), page);
        const shown_by = @min(end, nowMs(w.io) + 10_000);
        while (!w.loaded and !w.closed and nowMs(w.io) < shown_by) {
            w.io.sleep(.fromMilliseconds(50), .awake) catch {};
            a = w.step(arena_state);
        }
        w.callHook(.first_page);
        if (!w.cfg.continue_at_once) {
            while (!w.continued and !w.closed and nowMs(w.io) < end) {
                w.io.sleep(.fromMilliseconds(100), .awake) catch {};
                a = w.step(arena_state);
            }
            if (!w.continued) {
                w.why = if (w.closed) "the window was closed before Continue to the shop was pressed" else "Continue to the shop was not pressed";
                if (!w.closed) w.timed_out = true;
                return;
            }
        }
        if (w.closed) return;
        // the shop can't call it
        _ = s.call(a, "Runtime.removeBinding", "{\"name\":\"" ++ binding ++ "\"}", page) catch {};
        _ = s.call(a, "Runtime.disable", "{}", page) catch {};

        // the shop's page: every top-page address from here on is watched
        _ = try s.call(a, "Network.enable", network_enable, page);
        a = w.step(arena_state);
        w.tracking = true;
        w.push(w.plan.url);
        _ = try s.call(a, "Page.navigate", try navParams(a, w.plan.url), page);
        const fill_end = @min(end, nowMs(w.io) + w.cfg.fill_ms);
        var next_poll: i64 = 0;
        var next_look: i64 = 0;
        while (true) {
            a = w.step(arena_state);
            if (w.closed) return;
            const now = nowMs(w.io);
            if (now >= end) {
                w.timed_out = true;
                return;
            }
            if (w.lost and now >= next_look) {
                // no events: the page's target is looked for instead
                next_look = now + 1000;
                if (!w.pageAlive(a)) {
                    w.closed = true;
                    return;
                }
            }
            if (!w.filled and !w.lost and !w.gave_up and now < fill_end and now >= next_poll) {
                next_poll = now + w.cfg.poll_ms;
                w.tryFill(a) catch |e| switch (e) {
                    error.BrowserGone => {
                        w.closed = true;
                        return;
                    },
                    else => {},
                };
            }
            w.callHook(.tick);
            w.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
    }

    /// Looks for the card fields, and fills them when the top page may
    /// have the card and they are where they may be.
    fn tryFill(w: *Window, a: Allocator) !void {
        switch (w.chain.topAllowed(w.plan.payee, w.plan.providers)) {
            .refused => |why| {
                w.why = why;
                return;
            },
            .shop => {},
            .provider_from_shop => if (!w.shop_shown) {
                w.why = "the payment provider's page was reached by a redirect before any page of the shop was shown";
                return;
            },
        }
        const navs = w.nav_count;
        const page = try a.dupe(u8, w.s.page_session);
        const doc = try w.s.call(a, "DOM.getDocument", get_document, page);
        const root = field(doc, "root") orelse return;
        const top_url = str(field(root, "documentURL")) orelse return;
        var hb: [253]u8 = undefined;
        const top_host = check.hostOf(top_url, &hb) orelse return;
        // the page shown is the one the chain ends with (not one still loading)
        if (!eq(top_host, w.chain.host(w.chain.n - 1))) return;
        if (!secureEnough(top_url, w.cfg.allow_local)) {
            w.why = "the page is not an https page";
            return;
        }
        w.frame_refused = false;
        var found: std.ArrayList(Found) = .empty;
        // a frame's fields count only if every document above it is the top
        // page's or a provider's: what each frame element's document chain
        // was, by its frame (target) id
        var owners: std.StringHashMapUnmanaged(bool) = .empty;
        var walk: Walk = .{ .a = a, .top_host = top_host, .out = &found, .owners = &owners };
        try w.collect(&walk, page, root, top_url, true);
        // the other sites' frames, each after the session it is attached
        // under; one whose frame element wasn't seen is taken as refused
        const n = w.children.items.len;
        const done = try a.alloc(bool, n);
        @memset(done, false);
        const walked = try a.alloc([]const u8, n + 1);
        walked[0] = page;
        var n_walked: usize = 1;
        var progress = true;
        while (progress) {
            progress = false;
            for (w.children.items, 0..) |child, i| {
                if (done[i]) continue;
                const parent_walked = for (walked[0..n_walked]) |x| {
                    if (eq(x, child.parent)) break true;
                } else false;
                if (!parent_walked) continue;
                done[i] = true;
                progress = true;
                const sid = try a.dupe(u8, child.session);
                walked[n_walked] = sid;
                n_walked += 1;
                const d = w.s.call(a, "DOM.getDocument", get_document, sid) catch |e| switch (e) {
                    error.BrowserGone => return e,
                    else => continue,
                };
                const r = field(d, "root") orelse continue;
                try w.collect(&walk, sid, r, str(field(r, "documentURL")) orelse "", owners.get(child.target) orelse false);
            }
        }
        var picks: [6]?Found = @splat(null);
        for (found.items) |f| {
            const i = @backingInt(f.field);
            if (picks[i] == null) picks[i] = f;
        }
        if (picks[@backingInt(check.Field.number)] == null) {
            w.number_since = null;
            w.why = if (w.frame_refused) "the card fields are in a frame that is neither the page's own nor a payment provider's" else "no card number field was found";
            return;
        }
        // a provider's fields may come one frame at a time: all of them, or 2 s
        const now = nowMs(w.io);
        const since = w.number_since orelse now;
        w.number_since = since;
        const has = struct {
            fn f(p: [6]?Found, x: check.Field) bool {
                return p[@backingInt(x)] != null;
            }
        }.f;
        const complete = has(picks, .csc) and (has(picks, .exp) or (has(picks, .exp_month) and has(picks, .exp_year)));
        if (!complete and now - since < 2000) return;
        // what is in a field already (the owner's typing) is left as it is
        var left: usize = 0;
        for (&picks) |*p| if (p.*) |*f| {
            f.object = w.objectOf(a, f.session, f.node) catch |e| switch (e) {
                error.BrowserGone => return e,
                else => {
                    p.* = null;
                    continue;
                },
            };
            if (!f.select and !try w.isEmpty(a, f.session, f.object)) {
                p.* = null;
                continue;
            }
            left += 1;
        };
        if (left == 0) {
            w.why = "the card fields had something in them already";
            return;
        }
        try w.fill(a, &picks, navs, top_url);
    }

    /// Whether a document at `url` may hold the card's fields: https, on
    /// the top page's host or a provider's.
    fn docAllowed(w: *const Window, url: []const u8, top_host: []const u8) bool {
        var hb: [253]u8 = undefined;
        const host = check.hostOf(url, &hb) orelse return false;
        return secureEnough(url, w.cfg.allow_local) and check.fieldFrameAllowed(host, top_host, w.plan.providers);
    }

    /// The card fields in `node`'s tree, where the card may go: in a
    /// document allowed (`docAllowed`) whose every ancestor document is
    /// allowed too (`ok`: those above `node` were). Frame elements whose
    /// document is another target's are noted in `walk.owners`.
    fn collect(w: *Window, walk: *Walk, session: []const u8, node: std.json.Value, doc_url: []const u8, ok_above: bool) error{OutOfMemory}!void {
        if (node != .object) return;
        var url = doc_url;
        var ok = ok_above;
        if (str(field(node, "documentURL"))) |d| {
            url = d;
            ok = ok and w.docAllowed(d, walk.top_host);
        }
        const name = str(field(node, "nodeName")) orelse "";
        const select = std.ascii.eqlIgnoreCase(name, "SELECT");
        if (select or std.ascii.eqlIgnoreCase(name, "INPUT")) if (cardField(node)) |cf| {
            const id = field(node, "nodeId");
            if (ok and id != null and id.? == .integer) {
                try walk.out.append(walk.a, .{ .session = session, .node = id.?.integer, .field = cf.field, .maxlen = cf.maxlen, .select = select });
            } else w.frame_refused = true;
        };
        if (str(field(node, "frameId"))) |fid| try walk.owners.put(walk.a, fid, ok);
        inline for (.{ "children", "shadowRoots" }) |k| if (field(node, k)) |list| if (list == .array) {
            for (list.array.items) |c| try w.collect(walk, session, c, url, ok);
        };
        if (field(node, "contentDocument")) |d| try w.collect(walk, session, d, url, ok);
    }

    fn objectOf(w: *Window, a: Allocator, session: []const u8, node: i64) ![]const u8 {
        const r = try w.s.call(a, "DOM.resolveNode", try std.fmt.allocPrint(a, "{{\"nodeId\":{d}}}", .{node}), session);
        return str(field(field(r, "object"), "objectId")) orelse error.NoObject;
    }

    fn isEmpty(w: *Window, a: Allocator, session: []const u8, object: []const u8) !bool {
        const r = try w.s.call(a, "Runtime.callFunctionOn", try std.fmt.allocPrint(a, "{{\"objectId\":{f},\"functionDeclaration\":{f},\"returnByValue\":true}}", .{
            std.json.fmt(object, .{}), std.json.fmt(empty_fn, .{}),
        }), session);
        const v = field(field(r, "result"), "value") orelse return false;
        return v == .bool and v.bool;
    }

    /// The card, from the store (under the lock for the moment it is
    /// read), typed into the fields picked; once per window.
    fn fill(w: *Window, a: Allocator, picks: *const [6]?Found, navs: u32, top_url: []const u8) !void {
        const ctx = w.cfg.ctx;
        const loaded = blk: {
            var held = try wallets.lockWallets(ctx);
            defer held.close(w.io);
            break :blk try cards.load(ctx, w.plan.card);
        };
        var card = loaded orelse {
            w.why = "the card is no longer in the store";
            w.gave_up = true;
            return;
        };
        defer card.free(ctx.gpa);
        if (w.fill_url) |u| w.gpa.free(u);
        w.fill_url = try w.gpa.dupe(u8, noFragment(top_url));
        for (picks) |maybe| {
            const f = maybe orelse continue;
            w.drain(a);
            if (w.closed or w.lost or w.nav_count != navs or !w.attached(f.session)) {
                w.why = "the page changed while the card was being filled";
                break;
            }
            var eb: [7]u8 = undefined;
            defer std.crypto.secureZero(u8, &eb);
            const text: []const u8 = switch (f.field) {
                .number => card.number,
                .csc => card.csc,
                .holder => card.holder,
                .exp, .exp_month, .exp_year => check.expText(&eb, f.field, card.exp_month, card.exp_year, f.maxlen),
            };
            if (text.len == 0) continue;
            (if (f.select) w.choose(a, f, text) else w.typeInto(a, f, text)) catch |e| switch (e) {
                error.BrowserGone => return e,
                else => {
                    w.why = "a card field could not be filled";
                    break;
                },
            };
        }
        if (w.filled) w.callHook(.filled);
    }

    fn attached(w: *const Window, session: []const u8) bool {
        if (eq(session, w.s.page_session)) return true;
        for (w.children.items) |c| if (eq(c.session, session)) return true;
        return false;
    }

    fn typeInto(w: *Window, a: Allocator, f: Found, text: []const u8) !void {
        // The window may be behind another one, or headless: its documents
        // are told they have the focus, so hasFocus() means the field has it
        // within its page. A frame of another site that takes the focus
        // becomes the page's activeElement, and the check below refuses.
        // Sent to the page's session too: a frame's own target may not take
        // it, and its document's hasFocus() follows the page's.
        for ([_][]const u8{ w.s.page_session, f.session }, 0..) |session, i| {
            if (i == 1 and eq(session, w.s.page_session)) break;
            _ = w.s.call(a, "Emulation.setFocusEmulationEnabled", "{\"enabled\":true}", session) catch |e| switch (e) {
                error.BrowserGone => return e,
                else => {},
            };
        }
        // a call that got no answer may have typed: counted as filled; a
        // field that answered false, or a call Chrome refused, was not
        const r = w.sendResult(a, "Runtime.callFunctionOn", "{{\"objectId\":{f},\"functionDeclaration\":{f},\"arguments\":[{{\"value\":{f}}}],\"returnByValue\":true}}", .{
            std.json.fmt(f.object, .{}), std.json.fmt(type_fn, .{}), std.json.fmt(text, .{}),
        }, f.session) catch |e| {
            if (e == error.Timeout or e == error.BrowserGone) w.filled = true;
            return e;
        };
        const v = field(field(r, "result"), "value") orelse return error.NotTyped;
        if (!(v == .bool and v.bool)) return error.NotTyped;
        w.filled = true;
    }

    fn choose(w: *Window, a: Allocator, f: Found, text: []const u8) !void {
        w.send(a, "Runtime.callFunctionOn", "{{\"objectId\":{f},\"functionDeclaration\":{f},\"arguments\":[{{\"value\":{f}}}],\"returnByValue\":true}}", .{
            std.json.fmt(f.object, .{}), std.json.fmt(select_fn, .{}), std.json.fmt(text, .{}),
        }, f.session) catch |e| {
            if (e == error.Timeout or e == error.BrowserGone) w.filled = true;
            return e;
        };
        w.filled = true;
    }

    /// A call whose params hold the card: made in one buffer of its exact
    /// size, wiped after.
    fn send(w: *Window, a: Allocator, method: []const u8, comptime fmt: []const u8, args: anytype, session: []const u8) !void {
        const buf = try w.gpa.alloc(u8, @intCast(std.fmt.count(fmt, args)));
        defer {
            std.crypto.secureZero(u8, buf);
            w.gpa.free(buf);
        }
        _ = std.fmt.bufPrint(buf, fmt, args) catch unreachable;
        _ = try w.s.call(a, method, buf, session);
    }

    /// As `send`, and the call's result.
    fn sendResult(w: *Window, a: Allocator, method: []const u8, comptime fmt: []const u8, args: anytype, session: []const u8) !std.json.Value {
        const buf = try w.gpa.alloc(u8, @intCast(std.fmt.count(fmt, args)));
        defer {
            std.crypto.secureZero(u8, buf);
            w.gpa.free(buf);
        }
        _ = std.fmt.bufPrint(buf, fmt, args) catch unreachable;
        return try w.s.call(a, method, buf, session);
    }
};

const CardField = struct { field: check.Field, maxlen: ?u32 };

/// A frame on another site: its session, its target (= frame) id, and the
/// session it was attached under.
const Child = struct {
    session: []u8,
    target: []u8,
    parent: []u8,

    fn make(gpa: Allocator, session: []const u8, target: []const u8, parent: []const u8) !Child {
        const s = try gpa.dupe(u8, session);
        errdefer gpa.free(s);
        const t = try gpa.dupe(u8, target);
        errdefer gpa.free(t);
        return .{ .session = s, .target = t, .parent = try gpa.dupe(u8, parent) };
    }

    fn free(c: Child, gpa: Allocator) void {
        gpa.free(c.session);
        gpa.free(c.target);
        gpa.free(c.parent);
    }
};

/// One look for card fields: where they go, and the frame elements seen.
const Walk = struct {
    a: Allocator,
    top_host: []const u8,
    out: *std.ArrayList(Found),
    owners: *std.StringHashMapUnmanaged(bool),
};

/// The card field an input or select is, by its `autocomplete`; hidden
/// inputs are none.
fn cardField(node: std.json.Value) ?CardField {
    const attrs = field(node, "attributes") orelse return null;
    if (attrs != .array) return null;
    const items = attrs.array.items;
    var ac: ?[]const u8 = null;
    var hidden = false;
    var maxlen: ?u32 = null;
    var i: usize = 0;
    while (i + 1 < items.len) : (i += 2) {
        const n = if (items[i] == .string) items[i].string else continue;
        const v = if (items[i + 1] == .string) items[i + 1].string else continue;
        if (std.ascii.eqlIgnoreCase(n, "autocomplete")) ac = v;
        if (std.ascii.eqlIgnoreCase(n, "type") and std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " "), "hidden")) hidden = true;
        if (std.ascii.eqlIgnoreCase(n, "maxlength")) maxlen = std.fmt.parseInt(u32, std.mem.trim(u8, v, " "), 10) catch null;
    }
    if (hidden) return null;
    return .{ .field = check.fieldOf(ac orelse return null) orelse return null, .maxlen = maxlen };
}

fn navParams(a: Allocator, url: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"url\":{f}}}", .{std.json.fmt(url, .{})});
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn field(v: ?std.json.Value, name: []const u8) ?std.json.Value {
    const x = v orelse return null;
    return if (x == .object) x.object.get(name) else null;
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

// ---- tests ----

const testpage = @import("testpage.zig");
const tt = std.testing;

const eur: [3]u8 = "EUR".*;
const usd: [3]u8 = "USD".*;
const good_card = "{\"number\":\"4242424242424242\",\"exp_month\":12,\"exp_year\":2030,\"csc\":\"123\",\"name\":\"A N OWNER\"}";
const old_card = "{\"number\":\"4242424242424242\",\"exp_month\":1,\"exp_year\":2024,\"csc\":\"123\",\"name\":\"A N OWNER\"}";

fn shopCard(a: Allocator, per_payment: u64, per_month: u64) !rules.Card {
    return .{
        .name = "shop",
        .payees = &.{ "shop.test", "shop.example" },
        .max_per_payment = try a.dupe(rules.Money, &.{.{ .currency = eur, .minor = per_payment }}),
        .per_month = try a.dupe(rules.Money, &.{.{ .currency = eur, .minor = per_month }}),
        .providers = &.{"pay.test"},
    };
}

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    dir: std.testing.TmpDir,
    root: []const u8,
    ctx: wallets.Ctx,
    env: std.process.Environ.Map,

    fn init(fx: *Fx) !void {
        fx.* = .{ .arena = .init(tt.allocator), .dir = tt.tmpDir(.{}), .root = undefined, .ctx = undefined, .env = undefined };
        const al = fx.arena.allocator();
        fx.root = try fx.dir.dir.realPathFileAlloc(tt.io, ".", al);
        fx.ctx = .{
            .gpa = tt.allocator,
            .io = tt.io,
            .store = .{ .dir = try std.fs.path.join(al, &.{ fx.root, "store" }) },
            .log_path = try std.fs.path.join(al, &.{ fx.root, "state", "log.jsonl" }),
            .now = @intCast(@divFloor(Io.Clock.real.now(tt.io).nanoseconds, std.time.ns_per_s)),
        };
        try fx.dir.dir.createDirPath(tt.io, "store");
        try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "store/card-shop", .data = good_card });
        try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "store/card-old", .data = old_card });
        try fx.dir.dir.createDirPath(tt.io, "tmp");
        fx.env = try tt.environ.createMap(al);
    }

    /// The temporary folder the window's profile goes in (`Config.temp`).
    fn tmp(fx: *Fx) []const u8 {
        return std.fs.path.join(fx.a(), &.{ fx.root, "tmp" }) catch unreachable;
    }

    /// Whether nothing is left in the temporary folder.
    fn tmpEmpty(fx: *Fx) !bool {
        var d = try fx.dir.dir.openDir(tt.io, "tmp", .{ .iterate = true });
        defer d.close(tt.io);
        var it = d.iterate();
        return (try it.next(tt.io)) == null;
    }

    fn deinit(fx: *Fx) void {
        fx.dir.cleanup();
        fx.arena.deinit();
    }

    fn a(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }

    fn log(fx: *Fx) ![]const u8 {
        return fx.dir.dir.readFileAlloc(tt.io, "state/log.jsonl", fx.a(), .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => "",
            else => e,
        };
    }

    fn has(fx: *Fx, sub: []const u8) bool {
        _ = fx.dir.dir.statFile(tt.io, sub, .{}) catch return false;
        return true;
    }

    /// A stand-in Chrome that notes it was started (a file `started`) and
    /// ends at once.
    fn standIn(fx: *Fx) ![]const u8 {
        try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "fake-chrome", .data = "#!/bin/sh\n: > \"$(dirname \"$0\")/started\"\n" });
        var f = try fx.dir.dir.openFile(tt.io, "fake-chrome", .{});
        defer f.close(tt.io);
        try f.setPermissions(tt.io, .fromMode(0o755));
        return std.fs.path.join(fx.a(), &.{ fx.root, "fake-chrome" });
    }

    fn cfg(fx: *Fx, card_list: []const rules.Card, chrome: Chrome, allow_local: bool) Config {
        return .{ .ctx = fx.ctx, .cards = .{ .ok = card_list }, .env = &fx.env, .chrome = chrome, .allow_local = allow_local, .headless = true, .continue_at_once = true, .temp = fx.tmp() };
    }
};

fn req(a: Allocator, card: []const u8, payee: []const u8, amount: []const u8, currency: []const u8, url: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"card\":{f},\"payee_domain\":{f},\"amount\":{f},\"currency\":{f},\"url\":{f},\"cookies\":[]}}", .{
        std.json.fmt(card, .{}), std.json.fmt(payee, .{}), std.json.fmt(amount, .{}), std.json.fmt(currency, .{}), std.json.fmt(url, .{}),
    });
}

/// The answer's `why`, or "" for an answer that is ok.
fn whyOf(a: Allocator, ans: Answer) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, ans.json, .{});
    try tt.expectEqual(ans.ok, v.object.get("ok").?.bool);
    if (ans.ok) return "";
    return v.object.get("why").?.string;
}

fn expectIn(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("\nwanted \"{s}\" in: {s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    }
}

fn expectNoCard(text: []const u8) !void {
    try tt.expect(std.mem.indexOf(u8, text, "4242424242424242") == null);
    try tt.expect(std.mem.indexOf(u8, text, "424242") == null);
}

test "a request is one object with the fields it names; DevTools' cookie fields are taken" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parseRequest(a, "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"https://shop.example/c\"," ++
        "\"cookies\":[{\"name\":\"sid\",\"value\":\"v\",\"domain\":\".shop.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":true,\"expires\":-1,\"session\":true,\"size\":4,\"sameSite\":\"Lax\",\"priority\":\"Medium\",\"sourceScheme\":\"Secure\",\"sourcePort\":443}]}");
    try tt.expectEqualStrings("shop", r.card);
    try tt.expectEqual(1, r.cookies.len);
    // cookies may be left out
    _ = try parseRequest(a, "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"https://shop.example/c\"}");
    for ([_][]const u8{
        "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"https://shop.example/c\",\"submit\":true}",
        "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\"}",
        "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":42,\"currency\":\"EUR\",\"url\":\"https://shop.example/c\"}",
        "{\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"https://shop.example/c\",\"cookies\":[{\"name\":\"a\",\"value\":\"b\",\"domain\":\"shop.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":false,\"script\":1}]}",
        "{\"card\":\"shop\",\"card\":\"x\",\"payee_domain\":\"shop.example\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"https://shop.example/c\"}",
        "[]",
        "",
    }) |bad| try tt.expect(std.meta.isError(parseRequest(a, bad)));
}

test "the address: https, on the payee's domain; a provider's page handed in directly is refused" {
    const p: []const []const u8 = &check.default_providers;
    try tt.expectEqual(null, urlRefusal("https://shop.example/checkout", "shop.example", p, false));
    try tt.expectEqual(null, urlRefusal("https://www.shop.example/checkout", "shop.example", p, false));
    for ([_][]const u8{
        "http://shop.example/checkout",       "https://checkout.stripe.com/c/pay/cs_1", "https://shop.example.evil.example/",
        "https://shop.example@evil.example/", "javascript:alert(1)",                    "data:text/html,x",
        "https://evil.example/?shop.example", "ftp://shop.example/",
    }) |u| try tt.expect(urlRefusal(u, "shop.example", p, false) != null);
    // a payee that is a provider: its hosted page is anyone's
    try tt.expect(urlRefusal("https://checkout.stripe.com/c/pay", "checkout.stripe.com", p, false) != null);
    try tt.expect(urlRefusal("https://checkout.stripe.com/c/pay", "stripe.com", p, false) != null);
    // a test build takes http for its own names only
    try tt.expectEqual(null, urlRefusal("http://shop.test:8080/checkout", "shop.test", p, true));
    try tt.expectEqual(null, urlRefusal("http://localhost:8080/checkout", "localhost", p, true));
    try tt.expect(urlRefusal("http://shop.test:8080/checkout", "shop.test", p, false) != null);
    try tt.expect(urlRefusal("http://shop.example/checkout", "shop.example", p, true) != null);
    // the pages filled later: the same rule
    try tt.expect(secureEnough("https://js.stripe.com/v3/", false));
    try tt.expect(!secureEnough("http://js.stripe.com/v3/", false));
    try tt.expect(!secureEnough("http://pay.test:1/card", false));
    try tt.expect(secureEnough("http://pay.test:1/card", true));
    try tt.expect(!secureEnough("about:blank", true));
}

test "request domains that are IPs, local, single labels or public suffixes are refused before any window opens" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const any_payee: rules.Card = .{ .name = "shop", .payees = null, .max_per_payment = &.{.{ .currency = eur, .minor = 10000 }}, .per_month = &.{.{ .currency = eur, .minor = 100000 }} };
    for ([_][]const u8{ "10.0.0.1", "127.0.0.1", "localhost", "shop", "com", "co.uk", "com.pl", "shop.test", "0x7f000001.example.0x1", "[::1]", "a.local" }) |d| {
        const url = try std.fmt.allocPrint(fx.a(), "https://{s}/checkout", .{d});
        const ans = try checkout(fx.a(), fx.cfg(&.{any_payee}, .{ .path = chrome }, false), try req(fx.a(), "shop", d, "42", "EUR", url));
        try expectIn(try whyOf(fx.a(), ans), "domain");
    }
    try tt.expect(!fx.has("started"));
    try tt.expect(std.mem.indexOf(u8, try fx.log(), "\"opened\"") == null);
    try expectIn(try fx.log(), "\"action\":\"checkout\",\"result\":\"refused\"");
}

test "amounts: only positive decimals in the currency's places, compared exactly in minor units" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    // up to 42.50 a payment
    const c = try shopCard(fx.a(), 4250, 1_000_000);
    for ([_][]const u8{ "0", "-5", "1e3", "12.345", "99999999999999999999", " 5", "5,00", "", ".5", "5.", "+5", "0.00" }) |amt| {
        const ans = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", amt, "EUR", "https://shop.example/c"));
        try expectIn(try whyOf(fx.a(), ans), "amount");
    }
    try tt.expect(!fx.has("started"));
    // JPY has no decimals
    const jpy: rules.Card = .{ .name = "shop", .payees = null, .max_per_payment = &.{.{ .currency = "JPY".*, .minor = 100000 }}, .per_month = &.{.{ .currency = "JPY".*, .minor = 1000000 }} };
    try expectIn(try whyOf(fx.a(), try checkout(fx.a(), fx.cfg(&.{jpy}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "12.5", "JPY", "https://shop.example/c"))), "amount");
    // over the limit by one cent
    try expectIn(try whyOf(fx.a(), try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42.51", "EUR", "https://shop.example/c"))), "per payment");
    try tt.expect(!fx.has("started"));
    // accepted: on to the window (the stand-in ends at once, so each is
    // refused after all, with the amount as checked)
    for ([_][]const u8{ "42", "42.5", "42.50" }) |amt| {
        const ans = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", amt, "EUR", "https://shop.example/c"));
        try expectIn(try whyOf(fx.a(), ans), "could not be opened");
    }
    try tt.expect(fx.has("started"));
    const log = try fx.log();
    try expectIn(log, "\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"refused\",\"payee\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"the checkout window could not be opened");
    try expectIn(log, "\"result\":\"refused\",\"payee\":\"shop.example\",\"amount\":\"42.50\",\"currency\":\"EUR\",\"reason\":\"the checkout window could not be opened");
    try tt.expectEqual(0, std.mem.count(u8, log, "\"opened\""));
    try expectNoCard(log);
}

test "the card's rules: its section, payees, expiry, the stored card, the currency" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const c = try shopCard(fx.a(), 10000, 100000);
    var lapsed = c;
    lapsed.expires = fx.ctx.now - 10;
    var ghost = c;
    ghost.name = "ghost";
    var old = c;
    old.name = "old";
    const just_c = [_]rules.Card{c};
    const just_lapsed = [_]rules.Card{lapsed};
    const just_ghost = [_]rules.Card{ghost};
    const just_old = [_]rules.Card{old};
    const R = struct { cards: Rules, card: []const u8, payee: []const u8, currency: []const u8, want: []const u8 };
    for ([_]R{
        .{ .cards = .{ .ok = &.{} }, .card = "shop", .payee = "shop.example", .currency = "EUR", .want = "no [card:shop] section" },
        .{ .cards = .{ .err = "rules:3: bad line" }, .card = "shop", .payee = "shop.example", .currency = "EUR", .want = "keygate's rules: rules:3: bad line" },
        .{ .cards = .{ .ok = &just_c }, .card = "shop", .payee = "other.example", .currency = "EUR", .want = "not on the card's payees" },
        .{ .cards = .{ .ok = &just_lapsed }, .card = "shop", .payee = "shop.example", .currency = "EUR", .want = "the card's rule expired" },
        .{ .cards = .{ .ok = &just_ghost }, .card = "ghost", .payee = "shop.example", .currency = "EUR", .want = "no card is stored as ghost" },
        .{ .cards = .{ .ok = &just_old }, .card = "old", .payee = "shop.example", .currency = "EUR", .want = "the card has expired" },
        .{ .cards = .{ .ok = &just_c }, .card = "shop", .payee = "shop.example", .currency = "USD", .want = "no limit in USD" },
        .{ .cards = .{ .ok = &just_c }, .card = "shop", .payee = "shop.example", .currency = "XXX", .want = "doesn't take the currency" },
        .{ .cards = .{ .ok = &just_c }, .card = "shop", .payee = "shop.example", .currency = "eur", .want = "doesn't take the currency" },
        .{ .cards = .{ .ok = &just_c }, .card = "Bad Name", .payee = "shop.example", .currency = "EUR", .want = "card's name" },
    }) |r| {
        const url = try std.fmt.allocPrint(fx.a(), "https://{s}/c", .{r.payee});
        var conf = fx.cfg(&.{}, .{ .path = chrome }, false);
        conf.cards = r.cards;
        const ans = try checkout(fx.a(), conf, try req(fx.a(), r.card, r.payee, "42", r.currency, url));
        try expectIn(try whyOf(fx.a(), ans), r.want);
    }
    try tt.expect(!fx.has("started"));
    try tt.expect(std.mem.indexOf(u8, try fx.log(), "\"opened\"") == null);
}

test "per_month counts the amounts of the card's opened checkouts this UTC month, in that currency" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var tb: [20]u8 = undefined;
    const now = @import("../gate.zig").isoTime(&tb, fx.ctx.now);
    var pb: [20]u8 = undefined;
    const last_month = @import("../gate.zig").isoTime(&pb, fx.ctx.now - 32 * 86400);
    const lines = try std.fmt.allocPrint(fx.a(),
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"42.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"paid","payee":"shop.example","amount":"42.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"0.50","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"10.00","currency":"USD"}}
        \\{{"time":"{s}","card":"other","action":"checkout","result":"opened","payee":"shop.example","amount":"10.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"99.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"refused","payee":"shop.example","amount":"99.00","currency":"EUR","reason":"x"}}
        \\not json
        \\
    , .{ now, now, now, now, now, last_month, now });
    try fx.dir.dir.createDirPath(tt.io, "state");
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = lines });
    try tt.expectEqual(4250, (try monthTotal(fx.ctx, "shop", eur)).?);
    try tt.expectEqual(1000, (try monthTotal(fx.ctx, "shop", usd)).?);
    try tt.expectEqual(null, try monthTotal(fx.ctx, "shop", "JPY".*));
    try tt.expectEqual(null, try monthTotal(fx.ctx, "nobody", eur));
}

test "per_month: an opened line glued to one cut short still counts; one that can't be read refuses" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var tb: [20]u8 = undefined;
    const now = @import("../gate.zig").isoTime(&tb, fx.ctx.now);
    try fx.dir.dir.createDirPath(tt.io, "state");
    // a line a killed writer cut short, then an opened one on the same line
    const glued = try std.fmt.allocPrint(fx.a(), "{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"res" ++
        "{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"opened\",\"payee\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\"}}\n", .{ now, now });
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = glued });
    try tt.expectEqual(@as(?u64, 4200), try monthTotal(fx.ctx, "shop", eur));
    // an opened line that doesn't read at all: the total isn't known
    const bad = try std.fmt.allocPrint(fx.a(), "{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"opened\",\"payee\":\"shop.example\",\"amount\":42}}\n", .{now});
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = bad });
    try tt.expectError(error.LogUnreadable, monthTotal(fx.ctx, "shop", eur));
}

test "per_month: an opened entry that can't be read refuses only when it may be this card's this month, and the refusal names its line" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var tb: [20]u8 = undefined;
    const now = @import("../gate.zig").isoTime(&tb, fx.ctx.now);
    var pb: [20]u8 = undefined;
    const last_month = @import("../gate.zig").isoTime(&pb, fx.ctx.now - 32 * 86400);
    try fx.dir.dir.createDirPath(tt.io, "state");
    const ok_lines = try std.fmt.allocPrint(fx.a(),
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"42.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":42}}
        \\{{"time":"{s}","card":"other","action":"checkout","result":"opened","payee":"shop.example","amount":42}}
        \\{{"time":"{s}","card":"other","action":"checkout","result":"opened","payee":"sh{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"1.00","currency":"EUR"}}
        \\
    , .{ now, last_month, now, now, now });
    // last month's, and another card's: this card's total is still known
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = ok_lines });
    try tt.expectEqual(@as(?u64, 4300), try monthTotal(fx.ctx, "shop", eur));
    // a cut opened entry of this card this month, glued before a complete
    // line: not skipped
    const cut = try std.fmt.allocPrint(fx.a(), "{s}{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"opened\",\"payee\":\"sh" ++
        "{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"refused\",\"reason\":\"x\"}}\n", .{ ok_lines, now, now });
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = cut });
    var bad: usize = 0;
    try tt.expectError(error.LogUnreadable, monthTotalAt(fx.ctx, "shop", eur, &bad));
    try tt.expectEqual(5, bad);
    // one whose time can't be read may be anyone's, any month's
    const no_time = "{\"time\":12,\"card\":\"other\",\"action\":\"checkout\",\"result\":\"opened\"}\n";
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = no_time });
    try tt.expectError(error.LogUnreadable, monthTotalAt(fx.ctx, "shop", eur, &bad));
    try tt.expectEqual(1, bad);
    // the refusal says which line, and what to do
    const why = try unreadableWhy(fx.a(), 5, fx.ctx.log_path);
    try tt.expect(std.mem.startsWith(u8, why, "line 5 of the log ("));
    try expectIn(why, "mend that line by hand, or remove it");
}

test "a profile that could not be removed stays noted, and no checkout opens a window until it is gone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    // a folder whose files can't be removed: one inside it is read-only
    // (not to root, who can remove it anyway)
    if (is_windows) return error.SkipZigTest;
    const root = try fx.dir.dir.realPathFileAlloc(tt.io, ".", a);
    try fx.dir.dir.createDirPath(tt.io, "state");
    try fx.dir.dir.createDirPath(tt.io, "keygate-checkout-0123456789abcdef/Default");
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "keygate-checkout-0123456789abcdef/Default/Cookies", .data = "x" });
    const ro = struct {
        fn set(dir: Io.Dir, mode: std.posix.mode_t) !void {
            var d = try dir.openDir(tt.io, "keygate-checkout-0123456789abcdef/Default", .{ .iterate = true });
            defer d.close(tt.io);
            try d.setPermissions(tt.io, .fromMode(mode));
        }
    };
    try ro.set(fx.dir.dir, 0o500);
    defer ro.set(fx.dir.dir, 0o700) catch {};
    const profile = try std.fs.path.join(a, &.{ root, "keygate-checkout-0123456789abcdef" });
    noteProfile(tt.io, a, fx.ctx.log_path, profile);
    try tt.expect(fx.has("state/" ++ profile_note));
    dropProfile(tt.io, a, fx.ctx.log_path, profile);
    if (!fx.has("keygate-checkout-0123456789abcdef/Default/Cookies")) return error.SkipZigTest;
    try tt.expect(fx.has("state/" ++ profile_note));
    const why = removeLeftProfile(tt.io, a, fx.ctx.log_path) orelse return error.TestUnexpectedResult;
    try expectIn(why, "could not be removed");
    try expectIn(why, profile);
    try tt.expect(fx.has("state/" ++ profile_note));
    // a checkout is refused with that reason, before any Chrome
    const chrome = try fx.standIn();
    const ans = try checkout(a, fx.cfg(&.{try shopCard(a, 10000, 100000)}, .{ .path = chrome }, false), try req(a, "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try expectIn(try whyOf(a, ans), "could not be removed");
    try tt.expect(!fx.has("started"));
    try tt.expect(std.mem.indexOf(u8, try fx.log(), "\"opened\"") == null);
    // the note still names it
    var nb: [4096]u8 = undefined;
    try tt.expectEqualStrings(profile, try fx.dir.dir.readFile(tt.io, "state/" ++ profile_note, &nb));
    // once it can be removed, it is, and the note goes
    try ro.set(fx.dir.dir, 0o700);
    try tt.expectEqual(null, removeLeftProfile(tt.io, a, fx.ctx.log_path));
    try tt.expect(!fx.has("keygate-checkout-0123456789abcdef"));
    try tt.expect(!fx.has("state/" ++ profile_note));
    // and dropProfile forgets one it removed
    try fx.dir.dir.createDirPath(tt.io, "keygate-checkout-0123456789abcdef/Default");
    const gone = profile;
    noteProfile(tt.io, a, fx.ctx.log_path, gone);
    dropProfile(tt.io, a, fx.ctx.log_path, gone);
    try tt.expect(!fx.has("keygate-checkout-0123456789abcdef"));
    try tt.expect(!fx.has("state/" ++ profile_note));
}

test "the month's limit: two checkouts opened, a third over it is refused" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const c = try shopCard(fx.a(), 10000, 15000);
    // two windows opened this month (a Chrome that started)
    var tb: [20]u8 = undefined;
    const now = gate.isoTime(&tb, fx.ctx.now);
    try fx.dir.dir.createDirPath(tt.io, "state");
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = try std.fmt.allocPrint(fx.a(),
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"42.00","currency":"EUR"}}
        \\{{"time":"{s}","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"42.00","currency":"EUR"}}
        \\
    , .{ now, now }) });
    try expectIn(try whyOf(fx.a(), try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "70", "EUR", "https://shop.example/c"))), "month");
    try tt.expect(!fx.has("started"));
    // the limit itself is allowed (on to the window)
    try expectIn(try whyOf(fx.a(), try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "66", "EUR", "https://shop.example/c"))), "could not be opened");
    try tt.expect(fx.has("started"));
    try tt.expectEqual(2, std.mem.count(u8, try fx.log(), "\"opened\""));
}

test "no Chrome: the answer says so, and nothing is opened" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const ans = try checkout(fx.a(), fx.cfg(&.{try shopCard(fx.a(), 10000, 100000)}, .missing, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try tt.expect(!ans.ok);
    try tt.expectEqualStrings("{\"ok\":false,\"why\":\"no Chrome or Chromium was found\"}", ans.json);
    try tt.expect(std.mem.indexOf(u8, try fx.log(), "\"opened\"") == null);
    try expectIn(try fx.log(), "\"result\":\"refused\",\"payee\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"no Chrome or Chromium was found\"}");
    try tt.expect(!fx.has("state/checkout-open"));
    // whatever the rules are
    var conf = fx.cfg(&.{}, .missing, false);
    conf.cards = .{ .err = "no rules file at x" };
    try tt.expectEqualStrings("{\"ok\":false,\"why\":\"no Chrome or Chromium was found\"}", (try checkout(fx.a(), conf, try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"))).json);
}

test "Chrome that ends at once: refused with a reason, not logged opened nor counted, its profile deleted, checkout-open removed" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const ans = try checkout(fx.a(), fx.cfg(&.{try shopCard(fx.a(), 10000, 100000)}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try expectIn(try whyOf(fx.a(), ans), "the checkout window could not be opened");
    try tt.expect(fx.has("started"));
    try tt.expect(!fx.has("state/checkout-profile"));
    try tt.expect(try fx.tmpEmpty());
    try tt.expect(!fx.has("state/checkout-open"));
    const log = try fx.log();
    // no window was opened: nothing toward per_month
    try tt.expect(std.mem.indexOf(u8, log, "\"opened\"") == null);
    try expectIn(log, "\"result\":\"refused\",\"payee\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"the checkout window could not be opened");
    try tt.expectEqual(null, try monthTotal(fx.ctx, "shop", eur));
}

test "checkout-open: a window is open only while a keygate holds its lock, whatever process id the file names" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const c = try shopCard(fx.a(), 10000, 100000);
    try fx.dir.dir.createDirPath(tt.io, "state");
    // a file left behind that names a running process (this one: a pid
    // reused since): no lock is held on it, so no window is open
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/checkout-open", .data = try std.fmt.allocPrint(fx.a(), "\n{d}\n", .{ownPid()}) });
    try tt.expectEqual(null, try openPid(tt.io, fx.a(), fx.ctx.log_path));
    const ans = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try expectIn(try whyOf(fx.a(), ans), "could not be opened");
    try tt.expect(fx.has("started"));
    try fx.dir.dir.deleteFile(tt.io, "started");
    try tt.expectEqual(null, try openPid(tt.io, fx.a(), fx.ctx.log_path));
    // a keygate holding the lock (here the test, as another keygate would):
    // a window is open, and a second checkout is refused
    var held = try fx.dir.dir.createFile(tt.io, "state/checkout-open", .{ .truncate = false, .read = true });
    try tt.expect(try held.tryLock(tt.io, .exclusive));
    try tt.expect(try openPid(tt.io, fx.a(), fx.ctx.log_path) != null);
    const busy = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try tt.expectEqualStrings("a checkout window is already open", try whyOf(fx.a(), busy));
    try tt.expect(!fx.has("started"));
    // let go (its keygate ended): no window
    held.close(tt.io);
    try tt.expectEqual(null, try openPid(tt.io, fx.a(), fx.ctx.log_path));
    try expectIn(try whyOf(fx.a(), try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"))), "could not be opened");
    try tt.expect(fx.has("started"));
    try tt.expectEqual(null, try openPid(tt.io, fx.a(), fx.ctx.log_path));
}

test "a profile left by a keygate killed with its window open is removed by the next checkout, nothing else" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const chrome = try fx.standIn();
    const c = try shopCard(fx.a(), 10000, 100000);
    // the killed keygate's profile, with the shop's cookies in it, and its note
    try fx.dir.dir.createDirPath(tt.io, "tmp/keygate-checkout-0123456789abcdef/Default");
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "tmp/keygate-checkout-0123456789abcdef/Default/Cookies", .data = "a shop session" });
    try fx.dir.dir.createDirPath(tt.io, "tmp/photos");
    try fx.dir.dir.createDirPath(tt.io, "state");
    const note = "state/checkout-profile-path";
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = note, .data = try std.fs.path.join(fx.a(), &.{ fx.tmp(), "keygate-checkout-0123456789abcdef" }) });
    const ans = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
    try expectIn(try whyOf(fx.a(), ans), "could not be opened");
    try tt.expect(!fx.has("tmp/keygate-checkout-0123456789abcdef"));
    try tt.expect(!fx.has(note));
    try tt.expect(fx.has("tmp/photos"));
    // a note naming a folder that isn't a window's profile: the folder is kept
    for ([_][]const u8{ "photos", "keygate-checkout-0123", "keygate-checkout-0123456789ABCDEF", "keygate-checkout-0123456789abcdef/.." }) |name| {
        try fx.dir.dir.writeFile(tt.io, .{ .sub_path = note, .data = try std.fs.path.join(fx.a(), &.{ fx.tmp(), name }) });
        _ = try checkout(fx.a(), fx.cfg(&.{c}, .{ .path = chrome }, false), try req(fx.a(), "shop", "shop.example", "42", "EUR", "https://shop.example/c"));
        try tt.expect(fx.has("tmp/photos"));
        try tt.expect(!fx.has(note));
    }
    try tt.expect(fx.has("tmp"));
}

test "checkout-open: keygate holds its lock while the window is open, with its process id in the file" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.dir.dir.createDirPath(tt.io, "state");
    const path = try std.fs.path.join(fx.a(), &.{ fx.root, "state", "checkout-open" });
    var held = (try claimOpen(tt.io, path)).?;
    try tt.expectEqual(ownPid(), (try openPid(tt.io, fx.a(), fx.ctx.log_path)).?);
    // a second keygate's claim fails while it is held
    try tt.expectEqual(null, try claimOpen(tt.io, path));
    releaseOpen(tt.io, &held, path);
    try tt.expect(!fx.has("state/checkout-open"));
    try tt.expectEqual(null, try openPid(tt.io, fx.a(), fx.ctx.log_path));
}

test "cookies: only the payee's domain's go to the window" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = [_]Cookie{
        .{ .name = "sid", .value = "kept-1", .domain = "shop.example", .path = "/", .secure = true, .httpOnly = true, .expires = 1900000000 },
        .{ .name = "cart", .value = "kept-2", .domain = ".shop.example", .path = "/", .secure = true, .httpOnly = false, .session = true, .expires = -1, .sameSite = "Lax" },
        .{ .name = "w", .value = "kept-3", .domain = "www.shop.example", .path = "/x", .secure = false, .httpOnly = false },
        .{ .name = "t", .value = "dropped-1", .domain = ".evil.example", .path = "/", .secure = true, .httpOnly = false },
        .{ .name = "t", .value = "dropped-2", .domain = "shop.example.evil.example", .path = "/", .secure = true, .httpOnly = false },
        .{ .name = "t", .value = "dropped-3", .domain = ".example", .path = "/", .secure = true, .httpOnly = false },
    };
    const params = (try cookieParams(tt.allocator, &cs, "shop.example")).?;
    defer tt.allocator.free(params);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, params, .{});
    const list = v.object.get("cookies").?.array.items;
    try tt.expectEqual(3, list.len);
    try tt.expectEqualStrings("kept-1", list[0].object.get("value").?.string);
    try tt.expectEqual(@as(f64, 1900000000), switch (list[0].object.get("expires").?) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        else => return error.TestUnexpectedResult,
    });
    try tt.expectEqualStrings(".shop.example", list[1].object.get("domain").?.string);
    try tt.expectEqual(null, list[1].object.get("expires"));
    try tt.expectEqualStrings("Lax", list[1].object.get("sameSite").?.string);
    try tt.expectEqualStrings("/x", list[2].object.get("path").?.string);
    try tt.expect(std.mem.indexOf(u8, params, "dropped") == null);
    // none kept: nothing to set
    try tt.expectEqual(null, try cookieParams(tt.allocator, cs[3..], "shop.example"));
}

test "cookies: a parent domain of the request's is kept, never a public suffix" {
    const C = struct {
        fn of(domain: []const u8) Cookie {
            return .{ .name = "n", .value = "v", .domain = domain, .path = "/", .secure = true, .httpOnly = false };
        }
    };
    // a shop at www.shop.example sets its login on .shop.example
    try tt.expect(keepCookie(C.of(".shop.example"), "www.shop.example"));
    try tt.expect(keepCookie(C.of("shop.example"), "www.shop.example"));
    try tt.expect(keepCookie(C.of("b.shop.example"), "a.b.shop.example"));
    try tt.expect(keepCookie(C.of("www.shop.example"), "www.shop.example"));
    try tt.expect(keepCookie(C.of(".shop.co.uk"), "www.shop.co.uk"));
    // a sibling, a suffix anyone registers under, a single label, an address
    try tt.expect(!keepCookie(C.of("other.shop.example"), "www.shop.example"));
    try tt.expect(!keepCookie(C.of(".example"), "www.shop.example"));
    try tt.expect(!keepCookie(C.of(".co.uk"), "shop.co.uk"));
    try tt.expect(!keepCookie(C.of("co.uk"), "www.shop.co.uk"));
    try tt.expect(!keepCookie(C.of(".myshopify.com"), "shop.myshopify.com"));
    try tt.expect(!keepCookie(C.of(".com"), "shop.com"));
    try tt.expect(!keepCookie(C.of("0.1"), "10.0.0.1"));
}

test "the first page says what was approved, with one button" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const html = try firstPage(a, "42.00", "EUR", "shop.example", "4242".*);
    try expectIn(html, "<title>Checkout</title>");
    try expectIn(html, "Approved: 42.00 EUR to shop.example. Card ****4242. keygate fills the card on the shop's checkout page; you press the shop's Pay button.");
    try expectIn(html, ">Continue to the shop</button>");
    try tt.expectEqual(1, std.mem.count(u8, html, "<button"));
    const url = try dataUrl(a, html);
    const prefix = "data:text/html;charset=utf-8;base64,";
    try tt.expect(std.mem.startsWith(u8, url, prefix));
    const b64 = url[prefix.len..];
    const back = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64));
    try std.base64.standard.Decoder.decode(back, b64);
    try tt.expectEqualStrings(html, back);
    // amounts as the log and the page write them
    var b: [32]u8 = undefined;
    try tt.expectEqualStrings("42.00", fmtAmount(&b, 4200, 2));
    try tt.expectEqualStrings("0.05", fmtAmount(&b, 5, 2));
    try tt.expectEqualStrings("4200", fmtAmount(&b, 4200, 0));
}

test "the profile's preferences turn card saving, autofill and passwords off" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const dir = try std.fs.path.join(fx.a(), &.{ fx.root, "profile" });
    try fx.dir.dir.createDirPath(tt.io, "profile/Default/old");
    try prepareProfile(tt.io, fx.a(), dir);
    try tt.expect(!fx.has("profile/Default/old"));
    const text = try fx.dir.dir.readFileAlloc(tt.io, "profile/Default/Preferences", fx.a(), .limited(1 << 16));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, fx.a(), text, .{});
    const af = v.object.get("autofill").?.object;
    try tt.expect(!af.get("credit_card_enabled").?.bool);
    try tt.expect(!af.get("profile_enabled").?.bool);
    try tt.expect(!v.object.get("credentials_enable_service").?.bool);
    try tt.expect(!v.object.get("profile").?.object.get("password_manager_enabled").?.bool);
}

test "the window's allocator zeroes what it gives back, and an arena on it too" {
    var backing: [64 * 1024]u8 = undefined;
    @memset(&backing, 0);
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    var wiping: Wiping = .{ .child = fba.allocator() };
    const wa = wiping.allocator();
    // freed
    const x = try wa.alloc(u8, 16);
    @memcpy(x, "4242424242424242");
    wa.free(x);
    // shrunk
    var y = try wa.alloc(u8, 32);
    @memcpy(y[0..16], "4242424242424242");
    @memcpy(y[16..32], "4242424242424242");
    y = wa.realloc(y, 8) catch unreachable;
    wa.free(y);
    // an arena's buffers: reset with free_all, and deinit
    var arena: std.heap.ArenaAllocator = .init(wa);
    for (0..3) |_| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"request\":{\"url\":\"https://shop.example/pay?number=4242424242424242\",\"postData\":\"cc=4242424242424242\"}}", .{});
        try tt.expect(v == .object);
        _ = arena.reset(.free_all);
    }
    _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"x\":\"4242424242424242\"}", .{});
    arena.deinit();
    try expectNoCard(&backing);
}

test "an error inside checkout is still answered as JSON" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const j = errorAnswer(arena.allocator(), error.AccessDenied);
    try tt.expectEqualStrings("{\"ok\":false,\"why\":\"keygate could not run the checkout (AccessDenied)\"}", j);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), j, .{});
}

// ---- with a real Chrome (headless); skipped where there is none ----

/// The test's stand-in for the owner: clicks Continue, and closes the
/// window when told (after the page left the checkout, or after a number
/// of ticks), or ends Chrome.
const Owner = struct {
    click: bool = false,
    close_on_paid: bool = false,
    /// close (or kill) after this many ticks once tracking; 0: never
    close_after: u32 = 0,
    /// counted from the paid stage instead of tracking
    after_paid: bool = false,
    kill: bool = false,
    /// POSIX: at close_after, SIGTERM to this process (keygate) instead,
    /// with the browser's pid kept in `browser` and the time in `termed_at`
    term_self: bool = false,
    browser: i32 = 0,
    termed_at: i64 = 0,
    /// click the shop's #go link at this tick (once the page is up); 0: never
    click_link_at: u32 = 0,
    ticks: u32 = 0,
    clicked: bool = false,
    paid_seen: bool = false,
    filled_seen: u32 = 0,
    /// At the first page: whether the page is in a browser context made
    /// with Target.createBrowserContext (in memory), not Chrome's default.
    own_context: ?bool = null,

    fn hook(o: *Owner) Hook {
        return .{ .ptr = o, .on = on };
    }

    fn on(ptr: *anyopaque, s: *cdp.Session, stage: Stage, target: []const u8) void {
        const o: *Owner = @ptrCast(@alignCast(ptr));
        var arena: std.heap.ArenaAllocator = .init(tt.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        switch (stage) {
            .first_page => {
                o.own_context = inOwnContext(s, a, target);
                if (o.click) {
                    _ = s.call(a, "Runtime.evaluate", "{\"expression\":\"document.getElementById('go').click()\"}", s.page_session) catch {};
                    o.clicked = true;
                }
            },
            .filled => o.filled_seen += 1,
            .paid => {
                o.paid_seen = true;
                if (o.close_on_paid) o.end(s, a, target);
            },
            .tick => {
                if (o.after_paid and !o.paid_seen) return;
                o.ticks += 1;
                if (o.click_link_at > 0 and o.ticks == o.click_link_at)
                    _ = s.call(a, "Runtime.evaluate", "{\"expression\":\"document.getElementById('go').click()\"}", s.page_session) catch {};
                if (o.close_after > 0 and o.ticks == o.close_after) o.end(s, a, target);
            },
        }
    }

    fn inOwnContext(s: *cdp.Session, a: Allocator, target: []const u8) bool {
        const made = s.call(a, "Target.getBrowserContexts", "{}", null) catch return false;
        const targets = s.call(a, "Target.getTargets", "{}", null) catch return false;
        const infos = field(targets, "targetInfos") orelse return false;
        if (infos != .array) return false;
        const ctx_id = for (infos.array.items) |info| {
            if (eq(str(field(info, "targetId")) orelse "", target)) break str(field(info, "browserContextId")) orelse return false;
        } else return false;
        const ids = field(made, "browserContextIds") orelse return false;
        if (ids != .array) return false;
        for (ids.array.items) |id| if (eq(str(id) orelse "", ctx_id)) return true;
        return false;
    }

    fn end(o: *Owner, s: *cdp.Session, a: Allocator, target: []const u8) void {
        if (o.term_self) {
            if (!is_windows) {
                o.browser = s.pid;
                o.termed_at = nowMs(tt.io);
                std.posix.kill(@intCast(ownPid()), .TERM) catch {};
            }
            return;
        }
        if (o.kill) {
            if (!is_windows) std.posix.kill(-s.pid, .KILL) catch {};
            return;
        }
        const p = std.fmt.allocPrint(a, "{{\"targetId\":{f}}}", .{std.json.fmt(target, .{})}) catch return;
        _ = s.call(a, "Target.closeTarget", p, null) catch {};
    }
};

const Live = struct {
    fx: Fx,
    shop: *testpage.Server,
    chrome: []const u8,
    /// The profile's folder is left after the window, for a look in it.
    keep_profile: bool = false,

    fn init(l: *Live) !void {
        l.keep_profile = false;
        try l.fx.init();
        errdefer l.fx.deinit();
        var snap = false;
        l.chrome = (try browser.find(l.fx.a(), tt.io, &l.fx.env, null, &snap)) orelse return error.SkipZigTest;
        l.shop = try testpage.Server.start(tt.allocator, tt.io);
    }

    fn deinit(l: *Live) void {
        l.shop.stop();
        l.fx.deinit();
    }

    fn run(l: *Live, owner: *Owner, path: []const u8, cookies: []const u8) !Answer {
        var c = l.fx.cfg(&.{try shopCard(l.fx.a(), 10000, 1_000_000)}, .{ .path = l.chrome }, true);
        c.extra_args = &.{testpage.resolver_rules};
        c.continue_at_once = !owner.click;
        c.hook = owner.hook();
        c.window_ms = 30_000;
        c.keep_profile = l.keep_profile;
        // KEYGATE_TEST_VISIBLE=1: the windows are shown, for a run by hand
        // (with the window behind another one, focus is only emulated)
        c.headless = !eq(l.fx.env.get("KEYGATE_TEST_VISIBLE") orelse "", "1");
        const body = try std.fmt.allocPrint(l.fx.a(), "{{\"card\":\"shop\",\"payee_domain\":\"shop.test\",\"amount\":\"42\",\"currency\":\"EUR\",\"url\":\"http://shop.test:{d}{s}\",\"cookies\":{s}}}", .{ l.shop.shop, path, cookies });
        const ans = try checkout(l.fx.a(), c, body);
        // whatever happened: no profile, no checkout-open, no card in the log
        try tt.expect(l.keep_profile or try l.fx.tmpEmpty());
        try tt.expect(!l.fx.has("state/checkout-open"));
        try expectNoCard(try l.fx.log());
        try expectNoCard(ans.json);
        return ans;
    }
};

test "a window: Continue pressed, the shop's cookies, a provider's frame filled once, then paid" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .click = true, .close_after = 15, .after_paid = true };
    const cookies = "[{\"name\":\"kept\",\"value\":\"1\",\"domain\":\"shop.test\",\"path\":\"/\",\"secure\":false,\"httpOnly\":true}," ++
        "{\"name\":\"other\",\"value\":\"2\",\"domain\":\"evil.test\",\"path\":\"/\",\"secure\":false,\"httpOnly\":false}]";
    const ans = try l.run(&owner, "/checkout", cookies);
    try tt.expect(owner.clicked);
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    // the frame's form was filled (it told the shop), and the second
    // form on /done was not
    try tt.expect(l.shop.hits(.provider, "/card") >= 1);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
    try tt.expectEqual(0, l.shop.hits(.shop, "/twice"));
    var cb: [256]u8 = undefined;
    try expectIn(l.shop.lastCookie(.shop, &cb), "kept=1");
    try tt.expect(std.mem.indexOf(u8, l.shop.lastCookie(.shop, &cb), "other") == null);
    const log = try l.fx.log();
    try expectIn(log, "\"result\":\"opened\",\"payee\":\"shop.test\",\"amount\":\"42.00\",\"currency\":\"EUR\"}");
    try expectIn(log, "\"result\":\"paid\",\"payee\":\"shop.test\",\"amount\":\"42.00\",\"currency\":\"EUR\"}");
}

/// Every file under `dir` (none is followed through a link), each read
/// whole: the first that holds `needle`, or null.
fn fileHolding(a: Allocator, dir: []const u8, needle: []const u8) !?[]const u8 {
    var d = try Io.Dir.cwd().openDir(tt.io, dir, .{ .iterate = true });
    defer d.close(tt.io);
    var walker = try d.walk(a);
    defer walker.deinit();
    while (try walker.next(tt.io)) |e| {
        if (e.kind != .file) continue;
        const data = d.readFileAlloc(tt.io, e.path, a, .limited(256 << 20)) catch continue;
        if (std.mem.indexOf(u8, data, needle) != null) return try a.dupe(u8, e.path);
    }
    return null;
}

test "a window's profile is in the temporary folder, and after a fill no file in it holds the card's number" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .click = true, .close_after = 15, .after_paid = true };
    l.keep_profile = true;
    const ans = try l.run(&owner, "/checkout-own", "[]");
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    // the shop's pages ran in an in-memory browser context of keygate's
    try tt.expectEqual(true, owner.own_context.?);
    // the profile was made in the temporary folder, not beside the log
    try tt.expect(!l.fx.has("state/checkout-profile"));
    try tt.expect(!try l.fx.tmpEmpty());
    if (try fileHolding(l.fx.a(), l.fx.tmp(), "4242424242424242")) |path| {
        std.debug.print("\nthe card's number is in the profile's file {s}\n", .{path});
        return error.TestUnexpectedResult;
    }
}

test "a window: a provider's hosted page reached from a shown shop page is filled; one reached by redirect alone is not; an expiry in two selects" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    // the shop's address redirects straight to a provider (an open redirect
    // could send it to anyone's hosted checkout): nothing filled
    var redirected: Owner = .{ .close_after = 25 };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", (try l.run(&redirected, "/redirect-provider", "[]")).json);
    try tt.expectEqual(0, redirected.filled_seen);
    try tt.expect(l.shop.hits(.provider, "/hosted") >= 1);
    try tt.expectEqual(0, l.shop.hits(.shop, "/done"));
    try expectIn(try l.fx.log(), "nothing was filled: the payment provider's page was reached by a redirect before any page of the shop was shown");
    // the shop's page shown, then its link to the provider: filled, paid
    var owner: Owner = .{ .close_on_paid = true, .click_link_at = 10 };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", (try l.run(&owner, "/to-provider", "[]")).json);
    try tt.expectEqual(1, owner.filled_seen);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
    var owner2: Owner = .{ .close_on_paid = true };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", (try l.run(&owner2, "/checkout-select", "[]")).json);
    try tt.expectEqual(1, owner2.filled_seen);
}

test "a window: a stranger's frame on the shop's page that takes the focus back gets none of the card" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .click = true, .close_after = 30, .after_paid = true };
    const ans = try l.run(&owner, "/checkout-steal", "[]");
    // the stranger's frame was there, taking the focus
    try tt.expect(l.shop.hits(.attacker, "/grab") >= 1);
    // and nothing typed went into it
    try tt.expectEqual(0, l.shop.hits(.attacker, "/got"));
    // the shop's own form was filled (its page went on to /done)
    if (!std.mem.eql(u8, ans.json, "{\"ok\":true,\"outcome\":\"paid\"}")) std.debug.print("\nanswer: {s}\nlog: {s}\n", .{ ans.json, try l.fx.log() });
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
}

test "a window: card fields inside a shadow root are typed; paid" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_on_paid = true };
    const ans = try l.run(&owner, "/checkout-shadow", "[]");
    if (!std.mem.eql(u8, ans.json, "{\"ok\":true,\"outcome\":\"paid\"}")) std.debug.print("\nanswer: {s}\nlog: {s}\n", .{ ans.json, try l.fx.log() });
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
}

test "a window: card fields inside a closed shadow root are typed; paid" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_on_paid = true };
    const ans = try l.run(&owner, "/checkout-shadow-closed", "[]");
    if (!std.mem.eql(u8, ans.json, "{\"ok\":true,\"outcome\":\"paid\"}")) std.debug.print("\nanswer: {s}\nlog: {s}\n", .{ ans.json, try l.fx.log() });
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
}

test "a window: a card field that will not keep the focus is not typed, and the card is not called filled" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_after = 30 };
    const ans = try l.run(&owner, "/checkout-refuse", "[]");
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", ans.json);
    try tt.expectEqual(0, owner.filled_seen);
    try tt.expectEqual(0, l.shop.hits(.shop, "/done"));
    const log = try l.fx.log();
    try expectIn(log, "nothing was filled: a card field could not be filled");
    try tt.expect(std.mem.indexOf(u8, log, "the card was filled") == null);
}

test "a window: an attacker's page framing the provider, or a shop framing a stranger's form, gets nothing; closed" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_after = 30 };
    const ans = try l.run(&owner, "/redirect-evil", "[]");
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", ans.json);
    try tt.expectEqual(0, owner.filled_seen);
    // the fields were there to fill
    try tt.expect(l.shop.hits(.provider, "/card") >= 1);
    try tt.expectEqual(0, l.shop.hits(.attacker, "/stolen"));
    try expectIn(try l.fx.log(), "\"result\":\"closed\",\"payee\":\"shop.test\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"nothing was filled: ");
    // the shop's own page, with the card form in a frame of a site that is
    // not a provider's
    var owner2: Owner = .{ .close_after = 30 };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", (try l.run(&owner2, "/frames-evil", "[]")).json);
    try tt.expectEqual(0, owner2.filled_seen);
    try tt.expect(l.shop.hits(.attacker, "/card") >= 1);
    try tt.expectEqual(0, l.shop.hits(.shop, "/done"));
    try expectIn(try l.fx.log(), "nothing was filled: the card fields are in a frame that is neither the page's own nor a payment provider's");
    // the provider's own frame, but inside a stranger's frame on the shop's
    // page (an embed that mounts its own card field): nothing filled
    var owner3: Owner = .{ .close_after = 30 };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", (try l.run(&owner3, "/frames-evil-provider", "[]")).json);
    try tt.expectEqual(0, owner3.filled_seen);
    try tt.expect(l.shop.hits(.attacker, "/frames-provider") >= 1);
    try tt.expect(l.shop.hits(.provider, "/card") >= 1);
    try tt.expectEqual(0, l.shop.hits(.shop, "/done"));
}

test "a window: after the fill the page goes to a third domain, which gets nothing" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_after = 25, .after_paid = true };
    const ans = try l.run(&owner, "/to-evil-after", "[]");
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"paid\"}", ans.json);
    try tt.expectEqual(1, owner.filled_seen);
    try tt.expect(l.shop.hits(.attacker, "/") >= 1);
    try tt.expect(l.shop.hits(.provider, "/card") >= 1);
    try tt.expectEqual(0, l.shop.hits(.attacker, "/stolen"));
}

test "the window's Network.enable: a script's posted data is not in the events" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const a = l.fx.a();
    const profile = try std.fs.path.join(a, &.{ l.fx.root, "profile" });
    try prepareProfile(tt.io, a, profile);
    const s = try cdp.Session.open(tt.allocator, tt.io, l.chrome, profile, .{ .headless = true, .env = &l.fx.env, .extra_args = &.{testpage.resolver_rules} });
    defer s.close();
    _ = try s.call(a, "Network.enable", network_enable, s.page_session);
    _ = try s.call(a, "Page.navigate", try std.fmt.allocPrint(a, "{{\"url\":\"http://shop.test:{d}/post-form\"}}", .{l.shop.shop}), s.page_session);
    var seen_xhr = false;
    var waited: u32 = 0;
    while (waited < 15_000 and !(seen_xhr and l.shop.hits(.shop, "/done") >= 1)) : (waited += 50) {
        for (try s.events(a)) |e| {
            if (!eq(e.method, "Network.requestWillBeSent")) continue;
            const r = field(e.params, "request");
            if (!std.mem.endsWith(u8, str(field(r, "url")) orelse "", "/xhr")) continue;
            seen_xhr = true;
            try tt.expectEqual(null, field(r, "postData"));
            try tt.expectEqual(null, field(r, "postDataEntries"));
        }
        tt.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    try tt.expect(seen_xhr);
    try tt.expect(l.shop.hits(.shop, "/done") >= 1);
}

test "a window the owner closes before any fill, or whose Chrome ends: closed, with why" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var owner: Owner = .{ .close_after = 10 };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", (try l.run(&owner, "/nofields", "[]")).json);
    try expectIn(try l.fx.log(), "\"reason\":\"nothing was filled: no card number field was found\"");
    if (is_windows) return;
    var killer: Owner = .{ .close_after = 10, .kill = true };
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"closed\"}", (try l.run(&killer, "/nofields", "[]")).json);
    try tt.expectEqual(2, std.mem.count(u8, try l.fx.log(), "\"result\":\"closed\""));
}

test "per_month: a log line longer than the reader's buffer is skipped, or refuses naming its line when it holds an opened checkout" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var tb: [20]u8 = undefined;
    const now = @import("../gate.zig").isoTime(&tb, fx.ctx.now);
    try fx.dir.dir.createDirPath(tt.io, "state");
    const pad = try fx.a().alloc(u8, 70 * 1024);
    @memset(pad, 'x');
    const good = try std.fmt.allocPrint(fx.a(), "{{\"time\":\"{s}\",\"card\":\"shop\",\"action\":\"checkout\",\"result\":\"opened\",\"payee\":\"shop.example\",\"amount\":\"42.00\",\"currency\":\"EUR\"}}\n", .{now});
    // a long line of something else: skipped, the lines around it count
    const other = try std.fmt.allocPrint(fx.a(), "{s}{{\"time\":\"{s}\",\"key\":\"svc\",\"reason\":\"{s}\"}}\n{s}", .{ good, now, pad, good });
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = other });
    try tt.expectEqual(@as(?u64, 8400), try monthTotal(fx.ctx, "shop", eur));
    // a long line holding an opened checkout (the marker past the buffer's
    // first 64 KiB): the total isn't known; the refusal names line 2
    const opened = try std.fmt.allocPrint(fx.a(), "{s}{{\"time\":\"{s}\",\"card\":\"shop\",\"reason\":\"{s}\",\"action\":\"checkout\",\"result\":\"opened\"}}\n{s}", .{ good, now, pad, good });
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = "state/log.jsonl", .data = opened });
    var bad: usize = 0;
    try tt.expectError(error.LogUnreadable, monthTotalAt(fx.ctx, "shop", eur, &bad));
    try tt.expectEqual(2, bad);
}

test "a window: SIGTERM to keygate ends the browser's group and closes the window at once: profile removed, unknown logged with the reason, still counted" {
    // Windows: the browser is in a job that ends with keygate
    if (is_windows) return error.SkipZigTest;
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    // a page whose card field won't keep the focus: nothing is paid on it
    var owner: Owner = .{ .close_after = 10, .term_self = true };
    const ans = try l.run(&owner, "/checkout-refuse", "[]");
    // ended soon after the signal, not at the window's time limit (30 s)
    try tt.expect(owner.termed_at > 0);
    try tt.expect(nowMs(tt.io) - owner.termed_at < 5000);
    // the window is over: its profile gone (Live.run checks), the browser
    // and its helpers ended; whether Pay was pressed isn't known: unknown,
    // not a settled closed
    try tt.expectEqualStrings("{\"ok\":true,\"outcome\":\"unknown\"}", ans.json);
    // keygate then ends by the signal (main), with no answer
    try tt.expectEqual(std.posix.SIG.TERM, endedBySignal().?);
    try tt.expect(owner.browser > 0);
    // (its helpers, orphaned, are reaped by init: a moment)
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 20) {
        std.posix.kill(-owner.browser, @enumFromInt(0)) catch |e| {
            try tt.expectEqual(error.ProcessNotFound, e);
            break;
        };
        tt.io.sleep(.fromMilliseconds(20), .awake) catch {};
    } else return error.TestBrowserGroupLeft;
    try expectIn(try l.fx.log(), "\"result\":\"unknown\",\"payee\":\"shop.test\",\"amount\":\"42.00\",\"currency\":\"EUR\",\"reason\":\"keygate was told to end (a signal) and closed the window; whether it was paid is not known; nothing was filled: ");
    // the window counts toward per_month: it was opened
    try tt.expectEqual(@as(?u64, 4200), try monthTotal(l.fx.ctx, "shop", eur));
    // after the window a signal ends keygate as usual again: the handler is gone
    var act: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, null, &act);
    try tt.expect(act.handler.handler == std.posix.SIG.DFL);
}

test "a killed Chrome's singleton folder beside the profile is removed with the profile; nothing else is" {
    if (is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.a();
    const base = try fx.dir.dir.realPathFileAlloc(tt.io, ".", a);
    const Mk = struct {
        /// A profile whose SingletonSocket links to `to`, and a Chrome
        /// folder `folder` (beside it or not) with its two entries.
        fn make(d: Io.Dir, b: []const u8, al: Allocator, profile: []const u8, folder: []const u8, extra: bool) ![]const u8 {
            try d.createDirPath(tt.io, profile);
            try d.createDirPath(tt.io, folder);
            try d.writeFile(tt.io, .{ .sub_path = try std.fs.path.join(al, &.{ folder, "SingletonSocket" }), .data = "" });
            try d.symLink(tt.io, "1234", try std.fs.path.join(al, &.{ folder, "SingletonCookie" }), .{});
            if (extra) try d.writeFile(tt.io, .{ .sub_path = try std.fs.path.join(al, &.{ folder, "other" }), .data = "x" });
            try d.symLink(tt.io, try std.fs.path.join(al, &.{ b, folder, "SingletonSocket" }), try std.fs.path.join(al, &.{ profile, "SingletonSocket" }), .{});
            return std.fs.path.join(al, &.{ b, profile });
        }
    };
    const log_path = try std.fs.path.join(a, &.{ base, "state", "log.jsonl" });
    try fx.dir.dir.createDirPath(tt.io, "state");

    // beside the profile: removed, with the profile
    const p1 = try Mk.make(fx.dir.dir, base, a, "t/keygate-checkout-0000000000000001", "t/com.google.Chrome.AbCdEf", false);
    dropProfile(tt.io, a, log_path, p1);
    try tt.expect(!fx.has("t/keygate-checkout-0000000000000001"));
    try tt.expect(!fx.has("t/com.google.Chrome.AbCdEf"));

    // with something else in it: its two entries go, the folder and the rest stay
    const p2 = try Mk.make(fx.dir.dir, base, a, "t/keygate-checkout-0000000000000002", "t/com.google.Chrome.GhIjKl", true);
    dropProfile(tt.io, a, log_path, p2);
    try tt.expect(!fx.has("t/keygate-checkout-0000000000000002"));
    try tt.expect(fx.has("t/com.google.Chrome.GhIjKl/other"));
    try tt.expect(!fx.has("t/com.google.Chrome.GhIjKl/SingletonSocket"));

    // somewhere else (not beside the profile): left alone
    const p3 = try Mk.make(fx.dir.dir, base, a, "t/keygate-checkout-0000000000000003", "elsewhere/com.google.Chrome.MnOpQr", false);
    dropProfile(tt.io, a, log_path, p3);
    try tt.expect(!fx.has("t/keygate-checkout-0000000000000003"));
    try tt.expect(fx.has("elsewhere/com.google.Chrome.MnOpQr/SingletonSocket"));

    // a killed keygate's profile, removed by the next checkout: its folder too
    const p4 = try Mk.make(fx.dir.dir, base, a, "t/keygate-checkout-0000000000000004", "t/com.google.Chrome.StUvWx", false);
    noteProfile(tt.io, a, log_path, p4);
    try tt.expect(removeLeftProfile(tt.io, a, log_path) == null);
    try tt.expect(!fx.has("t/keygate-checkout-0000000000000004"));
    try tt.expect(!fx.has("t/com.google.Chrome.StUvWx"));
}

test "a profile file held for a moment after the window (Windows) is waited for: the folder and its note are removed" {
    if (!is_windows) return error.SkipZigTest;
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const name = "tmp/keygate-checkout-0123456789abcdef";
    try fx.dir.dir.createDirPath(tt.io, name ++ "/Default");
    try fx.dir.dir.writeFile(tt.io, .{ .sub_path = name ++ "/Default/Cookies", .data = "a shop's cookie" });
    try fx.dir.dir.createDirPath(tt.io, "state");
    const profile = try std.fs.path.join(fx.a(), &.{ fx.root, name });
    noteProfile(tt.io, fx.a(), fx.ctx.log_path, profile);
    try tt.expect(fx.has("state/" ++ profile_note));
    // held with no sharing (as a scanner, or a browser process still
    // ending, can), let go of 600 ms later
    const W = struct {
        extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;
        fn letGo(h: std.os.windows.HANDLE) void {
            std.Io.sleep(tt.io, .fromMilliseconds(600), .awake) catch {};
            std.os.windows.CloseHandle(h);
        }
    };
    const path_w = try std.unicode.wtf8ToWtf16LeAllocZ(fx.a(), try std.fs.path.join(fx.a(), &.{ profile, "Default", "Cookies" }));
    const h = W.CreateFileW(path_w, 0x80000000, 0, null, 3, 0, null);
    try tt.expect(h != std.os.windows.INVALID_HANDLE_VALUE);
    const th = try std.Thread.spawn(.{}, W.letGo, .{h});
    defer th.join();
    dropProfile(tt.io, fx.a(), fx.ctx.log_path, profile);
    try tt.expect(try fx.tmpEmpty());
    try tt.expect(!fx.has("state/" ++ profile_note));
}
