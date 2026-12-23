//! iMessage, beside Telegram and WhatsApp, through this Mac's own Messages
//! app (macOS only; docs/imessage.md). Nothing goes through a service:
//!
//! - `Poller`: Messages' database (`~/Library/Messages/chat.db`), read with
//!   `sqlite3 -readonly -json` every `[imessage] poll` seconds for the rows
//!   past the last one taken (`state/imessage-seen`). Newer systems keep a
//!   message's words in `attributedBody`: `bodyText` reads them.
//! - `Sender`: `osascript` with a fixed script that tells Messages to send;
//!   the handle and the text are its arguments, never inside the script.
//! - `Bridge`: the glue with the core, modelled on whatsapp.Bridge. One
//!   conversation per handle of the owner's, the same gate, log and queue;
//!   a member's handle goes the way a member's Telegram account does.
//!   iMessage has no buttons: a question ends with its choices numbered and
//!   a short code, and a reply that is only a choice's number answers it.
//!
//! Only iMessage (an SMS sender is easy to fake), only one-to-one chats,
//! only plain messages, only from the owner's and members' handles, never
//! from this Mac's own accounts, and only while new.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const jv = @import("jv.zig");
const util = @import("util.zig");
const config = @import("config.zig");
const proc = @import("proc.zig");
const conversations = @import("conversations.zig");
const telegram = @import("telegram.zig");
const core_mod = @import("core.zig");
const Core = core_mod.Core;
const Channel = core_mod.Channel;
const Place = core_mod.Place;
const Sent = core_mod.Sent;

/// A message's most bytes; a longer reply is split on a line or a word.
pub const max_text = 4000;
/// A message sent longer ago than this is not taken (after harness was
/// down, or a row Messages wrote late), nor one further ahead than
/// `max_ahead_s` of this clock.
pub const max_age_s: i64 = 3600;
pub const max_ahead_s: i64 = 300;
/// How long a message that is in no chat yet is waited for: Messages may
/// write its place in a chat after the message itself. How soon it is
/// looked at again meanwhile.
pub const place_wait_ms: i64 = 10_000;
pub const place_look_ms: u32 = 500;
/// How long a read of the database and a send may take.
pub const read_ms: u32 = 20_000;
pub const send_ms: u32 = 30_000;
/// Apple's time starts at 2001-01-01.
pub const apple_epoch: i64 = 978307200;
/// The most rows read at once.
pub const batch = 200;
/// The questions kept for an answer by number (the oldest go first).
pub const max_questions = 64;
/// The most messages waiting to go.
pub const max_queue = 256;

pub const default_sqlite = "/usr/bin/sqlite3";
pub const default_osascript = "/usr/bin/osascript";

/// The handle and the text arrive as arguments (after `--`), never inside
/// the script. iMessage only: never SMS.
pub const send_script =
    \\on run argv
    \\  tell application "Messages"
    \\    set svc to 1st account whose service type = iMessage
    \\    send (item 2 of argv) to participant (item 1 of argv) of svc
    \\  end tell
    \\end run
;

/// The rows past `mark` written by others, oldest first: who, on which
/// service, the words (or the attributedBody they are in), when, whether
/// it is a plain message, in how many chats and how many of them group
/// chats, whether something is attached, and the account it came to.
pub const rows_sql_head =
    \\SELECT m.ROWID AS id, h.id AS sender, m.service AS service, m.text AS text,
    \\  CASE WHEN m.text IS NULL OR m.text = '' THEN hex(substr(m.attributedBody, 1, 6000)) END AS body,
    \\  m.date AS date, m.item_type AS item_type, COALESCE(m.associated_message_type, 0) AS assoc,
    \\  (SELECT COUNT(*) FROM chat_message_join j WHERE j.message_id = m.ROWID) AS chats,
    \\  (SELECT COUNT(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE j.message_id = m.ROWID AND c.style != 45) AS groups,
    \\  EXISTS (SELECT 1 FROM message_attachment_join x WHERE x.message_id = m.ROWID) AS attached,
    \\  m.destination_caller_id AS dest, m.account AS account
    \\FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
    \\WHERE m.is_from_me = 0 AND m.ROWID >
;
pub const rows_sql_tail = " ORDER BY m.ROWID LIMIT 200";

/// The newest row: where a first start begins.
pub const newest_sql = "SELECT COALESCE(MAX(ROWID), 0) AS id FROM message";

/// This Mac's own accounts, as its recent messages name them.
pub const own_sql =
    \\SELECT DISTINCT destination_caller_id AS h FROM message
    \\  WHERE destination_caller_id IS NOT NULL AND destination_caller_id != '' AND ROWID > (SELECT COALESCE(MAX(ROWID), 0) - 5000 FROM message)
    \\UNION SELECT DISTINCT substr(account, 3) AS h FROM message
    \\  WHERE account LIKE '_:%' AND ROWID > (SELECT COALESCE(MAX(ROWID), 0) - 5000 FROM message)
;

// ---- the rows ----

pub const Row = struct {
    id: i64,
    /// The handle as Messages keeps it ("": none).
    sender: []const u8,
    service: []const u8,
    /// The words, with the place-holders of attachments taken out.
    text: []const u8,
    /// When it was sent (Unix seconds); 0: not said.
    at: i64,
    /// A plain message: not a tapback, an edit, an unsend or a sticker.
    plain: bool,
    /// In one chat, a one-to-one one.
    one_to_one: bool,
    /// In no chat (yet).
    unplaced: bool = false,
    attached: bool,
    /// The account of this Mac's it came to.
    dest: []const u8,
    account: []const u8,
};

/// Unix seconds of Messages' `date`: nanoseconds since 2001 (seconds on
/// older systems); 0 for 0.
pub fn appleSeconds(date: i64) i64 {
    if (date <= 0) return 0;
    if (date > 100_000_000_000) return @divFloor(date, 1_000_000_000) + apple_epoch;
    return date + apple_epoch;
}

/// The words inside an attributedBody: after the class name NSString comes
/// a '+', a length (one byte, or 0x81 and two bytes, or 0x82 and four)
/// and that many bytes of UTF-8. Null when the bytes aren't laid out so.
/// (smsmcp/src/messages.zig's.)
pub fn bodyText(blob: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, blob, "NSString") orelse return null;
    var i = at + "NSString".len;
    const end = @min(blob.len, i + 8);
    while (i < end and blob[i] != '+') i += 1;
    if (i >= end) return null;
    i += 1;
    if (i >= blob.len) return null;
    var len: usize = blob[i];
    i += 1;
    if (len == 0x81) {
        if (i + 2 > blob.len) return null;
        len = std.mem.readInt(u16, blob[i..][0..2], .little);
        i += 2;
    } else if (len == 0x82) {
        if (i + 4 > blob.len) return null;
        len = std.mem.readInt(u32, blob[i..][0..4], .little);
        i += 4;
    } else if (len >= 0x80) return null;
    // the blob was cut at 6000 bytes: a longer text is taken as far as it goes
    const stop = @min(blob.len, i + len);
    var text = blob[i..stop];
    while (text.len > 0 and !std.unicode.utf8ValidateSlice(text)) text = text[0 .. text.len - 1];
    return if (text.len == 0) null else text;
}

/// `text` without U+FFFC (where an attachment sits in it), trimmed.
fn wordsOf(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try std.mem.replaceOwned(u8, a, text, "\u{FFFC}", "");
    return std.mem.trim(u8, out, " \t\r\n");
}

/// sqlite3's JSON of `rows_sql_head`'s rows; null when it isn't that.
pub fn parseRows(a: std.mem.Allocator, out: []const u8) !?[]Row {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len == 0) return &.{}; // no rows: sqlite3 prints nothing
    const rows = jv.arr(jv.parse(a, trimmed)) orelse return null;
    var list: std.ArrayList(Row) = .empty;
    for (rows) |r| {
        const id = jv.int(jv.get(r, "id")) orelse continue;
        var text: []const u8 = jv.str(jv.get(r, "text")) orelse "";
        if (text.len == 0) if (jv.str(jv.get(r, "body"))) |hex| {
            const raw = try a.alloc(u8, hex.len / 2);
            if (std.fmt.hexToBytes(raw, hex[0 .. raw.len * 2])) |bytes| {
                if (bodyText(bytes)) |x| text = x;
            } else |_| {}
        };
        const chats = jv.int(jv.get(r, "chats")) orelse 0;
        const groups = jv.int(jv.get(r, "groups")) orelse 0;
        try list.append(a, .{
            .id = id,
            .sender = jv.str(jv.get(r, "sender")) orelse "",
            .service = jv.str(jv.get(r, "service")) orelse "",
            .text = try wordsOf(a, text),
            .at = appleSeconds(jv.int(jv.get(r, "date")) orelse 0),
            .plain = (jv.int(jv.get(r, "item_type")) orelse 0) == 0 and (jv.int(jv.get(r, "assoc")) orelse 0) == 0,
            .one_to_one = chats == 1 and groups == 0,
            .unplaced = chats == 0,
            .attached = (jv.int(jv.get(r, "attached")) orelse 0) != 0,
            .dest = jv.str(jv.get(r, "dest")) orelse "",
            .account = jv.str(jv.get(r, "account")) orelse "",
        });
    }
    return list.items;
}

/// Why a row is not taken, whoever sent it.
pub const Drop = enum {
    /// No handle, or not one (a short code).
    no_handle,
    /// Sent from one of this Mac's own accounts.
    own_account,
    /// SMS or RCS: a sender anyone can fake.
    not_imessage,
    /// A group chat is never a way in.
    group,
    /// In no chat, so nobody can say whether it is a group's.
    no_chat,
    /// A tapback, an edit, an unsend, a sticker.
    not_plain,
};

/// `account` without its kind (`E:` or `p:`).
fn accountHandle(account: []const u8) []const u8 {
    if (account.len > 2 and account[1] == ':') return account[2..];
    return account;
}

/// Why row `r` (from `handle`, as `config.parseHandle` writes it) is not
/// taken; null when it may be. `own`: this Mac's own accounts, as written.
pub fn judge(r: Row, handle: ?[]const u8, own: []const []const u8) ?Drop {
    const h = handle orelse return .no_handle;
    var b1: [config.max_handle]u8 = undefined;
    var b2: [config.max_handle]u8 = undefined;
    if (config.parseHandle(r.dest, &b1)) |d| if (std.mem.eql(u8, d, h)) return .own_account;
    if (config.parseHandle(accountHandle(r.account), &b2)) |d| if (std.mem.eql(u8, d, h)) return .own_account;
    for (own) |o| if (std.mem.eql(u8, o, h)) return .own_account;
    if (!std.mem.eql(u8, r.service, "iMessage")) return .not_imessage;
    if (r.unplaced) return .no_chat;
    if (!r.one_to_one) return .group;
    if (!r.plain) return .not_plain;
    return null;
}

/// Whether a message sent at `at` may be taken at `now`.
pub fn timely(at: i64, now: i64) bool {
    return at > 0 and at >= now - max_age_s and at <= now + max_ahead_s;
}

// ---- what goes out ----

/// `text` in parts of at most `max` bytes, each cut after its last line
/// break, else after its last space, else at a character's end.
pub fn split(a: std.mem.Allocator, text: []const u8, max: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (rest.len > max) {
        var cut: usize = 0;
        if (std.mem.lastIndexOfScalar(u8, rest[0..max], '\n')) |i| cut = i + 1;
        if (cut == 0) if (std.mem.lastIndexOfScalar(u8, rest[0..max], ' ')) |i| {
            cut = i + 1;
        };
        if (cut == 0) cut = util.cut(rest, max).len;
        try out.append(a, rest[0..cut]);
        rest = rest[cut..];
    }
    if (rest.len > 0) try out.append(a, rest);
    return out.items;
}

/// A question's short code's letters: none that reads as another.
const code_letters = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
pub const code_len = 3;

/// A question as sent: its text, then its choices numbered (on one line
/// up to four, else one a line), then how to answer, with its code.
pub fn questionText(a: std.mem.Allocator, text: []const u8, labels: []const []const u8, code: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, std.mem.trimEnd(u8, text, " \t\r\n"));
    try out.appendSlice(a, "\n\n");
    for (labels, 1..) |l, n| {
        if (n > 1) try out.appendSlice(a, if (labels.len <= 4) "  " else "\n");
        try out.print(a, "{d} {s}", .{ n, std.mem.trim(u8, l, " \t\r\n") });
    }
    try out.print(a, "\nReply with a number (code {s}).", .{code});
    return out.items;
}

/// A reply that answers a question: a choice's number, with the
/// question's code before or after it or not at all.
pub const Answer = struct {
    n: u32,
    code: ?[code_len]u8 = null,
};

fn isCode(w: []const u8) bool {
    if (w.len != code_len) return false;
    for (w) |ch| if (std.mem.indexOfScalar(u8, code_letters, std.ascii.toUpper(ch)) == null) return false;
    return true;
}

fn choiceNumber(w: []const u8) ?u32 {
    if (w.len == 0 or w.len > 2) return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n == 0) null else n;
}

/// `text` as an answer by number; null when it is a message.
pub fn parseAnswer(text: []const u8) ?Answer {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const first = it.next() orelse return null;
    const second = it.next();
    if (it.next() != null) return null;
    if (second == null) return .{ .n = choiceNumber(first) orelse return null };
    const num, const code = if (choiceNumber(first) != null) .{ first, second.? } else .{ second.?, first };
    const n = choiceNumber(num) orelse return null;
    if (!isCode(code)) return null;
    var c: [code_len]u8 = undefined;
    for (code, &c) |ch, *o| o.* = std.ascii.toUpper(ch);
    return .{ .n = n, .code = c };
}

// ---- the programs ----

const Ran = struct { ok: bool, out: []const u8, err: []const u8 };

/// Runs `argv` and gathers what it prints, for at most `limit_ms`; it is
/// ended when `stop` is set (error.Stopped) or the time is up
/// (error.Timeout).
fn runChild(a: std.mem.Allocator, io: Io, argv: []const []const u8, limit_ms: u32, stop: *const std.atomic.Value(bool), max_out: usize) !Ran {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .create_no_window = true });
    defer child.kill(io);
    var out: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    var open_out = true;
    var open_err = true;
    const start = util.nowMs(io);
    var chunk: [16 * 1024]u8 = undefined;
    while (open_out or open_err) {
        if (stop.load(.acquire)) return error.Stopped;
        if (util.nowMs(io) - start > limit_ms) return error.Timeout;
        if (open_out and proc.readableWithin(io, child.stdout.?, 50)) {
            const n = child.stdout.?.readStreaming(io, &.{&chunk}) catch 0;
            if (n == 0) open_out = false else {
                if (out.items.len + n > max_out) return error.TooMuchOutput;
                try out.appendSlice(a, chunk[0..n]);
            }
        }
        if (open_err and proc.readableWithin(io, child.stderr.?, if (open_out) 0 else 50)) {
            const n = child.stderr.?.readStreaming(io, &.{&chunk}) catch 0;
            if (n == 0) open_err = false else if (err.items.len < 64 * 1024) try err.appendSlice(a, chunk[0..n]);
        }
    }
    const term = try child.wait(io);
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .out = out.items, .err = err.items };
}

/// Messages' database, read only.
pub const Poller = struct {
    io: Io,
    sqlite: []const u8,
    db: []const u8,

    fn query(p: Poller, a: std.mem.Allocator, sql: []const u8, stop: *const std.atomic.Value(bool)) ![]const u8 {
        const r = runChild(a, p.io, &.{ p.sqlite, "-readonly", "-json", "-cmd", ".timeout 3000", p.db, sql }, read_ms, stop, 32 << 20) catch |e| return switch (e) {
            error.Stopped => error.Stopped,
            error.Timeout => error.Timeout,
            else => error.MessagesUnreachable,
        };
        if (!r.ok) {
            // the program running harness has no Full Disk Access
            for ([_][]const u8{ "authorization denied", "unable to open", "not permitted" }) |w| if (std.mem.indexOf(u8, r.err, w) != null) return error.MayNotReadMessages;
            return error.NotMessagesDatabase;
        }
        return r.out;
    }

    /// The newest row's id (0: none).
    pub fn newest(p: Poller, a: std.mem.Allocator, stop: *const std.atomic.Value(bool)) !i64 {
        const out = try p.query(a, newest_sql, stop);
        const rows = jv.arr(jv.parse(a, std.mem.trim(u8, out, " \t\r\n"))) orelse return error.NotMessagesDatabase;
        if (rows.len == 0) return 0;
        return jv.int(jv.get(rows[0], "id")) orelse error.NotMessagesDatabase;
    }

    /// The rows past `mark`, oldest first (at most `batch`).
    pub fn rowsAfter(p: Poller, a: std.mem.Allocator, mark: i64, stop: *const std.atomic.Value(bool)) ![]Row {
        const sql = try std.fmt.allocPrint(a, "{s} {d}{s}", .{ rows_sql_head, mark, rows_sql_tail });
        return (try parseRows(a, try p.query(a, sql, stop))) orelse error.NotMessagesDatabase;
    }

    /// This Mac's own accounts, as `config.parseHandle` writes them.
    pub fn ownAccounts(p: Poller, a: std.mem.Allocator, stop: *const std.atomic.Value(bool)) ![]const []const u8 {
        const out = std.mem.trim(u8, try p.query(a, own_sql, stop), " \t\r\n");
        var list: std.ArrayList([]const u8) = .empty;
        if (out.len == 0) return list.items;
        for (jv.arr(jv.parse(a, out)) orelse return error.NotMessagesDatabase) |r| {
            var buf: [config.max_handle]u8 = undefined;
            const h = config.parseHandle(jv.str(jv.get(r, "h")) orelse continue, &buf) orelse continue;
            try list.append(a, try a.dupe(u8, h));
        }
        return list.items;
    }
};

/// Messages, told to send by osascript.
pub const Sender = struct {
    io: Io,
    osascript: []const u8,

    /// Sends `text` to `handle` over iMessage. error.MayNotControlMessages:
    /// the program running harness has no Automation permission for
    /// Messages.
    pub fn send(s: Sender, a: std.mem.Allocator, handle: []const u8, text: []const u8, stop: *const std.atomic.Value(bool)) !void {
        // `--`: what follows is the script's, never osascript's options
        const r = runChild(a, s.io, &.{ s.osascript, "-e", send_script, "--", handle, text }, send_ms, stop, 1 << 16) catch |e| return switch (e) {
            error.Stopped => error.Stopped,
            error.Timeout => error.Timeout,
            else => error.MessagesUnreachable,
        };
        if (r.ok) return;
        // -1743: the system has not allowed this program to control Messages
        if (std.mem.indexOf(u8, r.err, "-1743") != null or std.mem.indexOf(u8, r.err, "Not authorized") != null) return error.MayNotControlMessages;
        return error.MessagesRefused;
    }
};

// ---- the bridge ----

/// Where the programs and the home folder are (`~/` in `[imessage] db`).
pub const Programs = struct {
    sqlite: []const u8 = default_sqlite,
    osascript: []const u8 = default_osascript,
    home: []const u8 = "",
};

/// `[imessage] db` with `~/` as `home`.
pub fn dbPath(a: std.mem.Allocator, db: []const u8, home: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, db, "~/")) {
        if (home.len == 0) return error.NoHomeFolder;
        // a Mac path, so "/" on every build (the tests run on Windows too)
        return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, home, "/"), "/", db[2..] });
    }
    return a.dupe(u8, db);
}

/// The chat id of a handle (see conversations.imessageChat).
pub const chatOf = conversations.imessageChat;

/// A handle's last four characters, for the log.
fn lastFour(h: []const u8) []const u8 {
    return h[h.len -| 4..];
}

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: Io,
    core: *Core,
    /// The settings as harness started, the handles as parseHandle writes
    /// them; in `arena`.
    arena: std.heap.ArenaAllocator,
    owners: []const []const u8,
    members: []const []const u8,
    /// This Mac's own accounts, as at start.
    own: []const []const u8,
    poller: Poller,
    sender: Sender,
    /// How often the database is read.
    poll_ms: u32,
    /// The last row taken (written to state/imessage-seen before the rows
    /// past it are taken).
    mark: i64 = 0,
    seen_path: []const u8,
    /// "ok" or "refused": what Messages said of the last send (for doctor).
    automation_path: []const u8,
    inner: Channel = undefined,
    poll_thread: ?std.Thread = null,
    send_thread: ?std.Thread = null,
    /// Set when harness stops: no send starts, one going ends soon.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Messages refused to send for harness: nothing more is read or sent
    /// until harness restarts.
    refused: std.atomic.Value(bool) = .init(false),
    /// Reading the database failed last time (said once, until it works).
    read_failing: bool = false,
    /// A message in no chat yet holds the mark: the newest row there was
    /// when it was first seen, and since when (null: none does).
    place_top: i64 = 0,
    place_since: ?i64 = null,
    place_wait: i64 = place_wait_ms,
    /// The messages waiting to go, oldest first.
    out_mutex: Io.Mutex = .init,
    out: std.ArrayList(Out) = .empty,
    /// The questions asked, for an answer by number; oldest first.
    q_mutex: Io.Mutex = .init,
    questions: std.ArrayList(Question) = .empty,
    /// The id the next message gets (ours: Messages gives none back).
    next_id: std.atomic.Value(i64),
    automation_ok: bool = false,

    const Out = struct { handle: []u8, text: []u8 };

    pub const Question = struct {
        chat: i64,
        msg: i64,
        code: [code_len]u8,
        title: []u8,
        labels: [][]u8,
        data: [][]u8,
        open: bool = true,

        fn free(q: *Question, gpa: std.mem.Allocator) void {
            for (q.labels) |l| gpa.free(l);
            for (q.data) |d| gpa.free(d);
            gpa.free(q.labels);
            gpa.free(q.data);
            gpa.free(q.title);
        }
    };

    /// Reads [imessage], checks that the database reads and that no owner's
    /// or member's handle is this Mac's own account, and sets the mark (at
    /// the newest row on a first start). Nothing is read on until `listen`.
    pub fn init(gpa: std.mem.Allocator, io: Io, c: *Core, progs: Programs) !*Bridge {
        const m = c.cfg.imessage;
        const b = try gpa.create(Bridge);
        errdefer gpa.destroy(b);
        b.* = .{
            .gpa = gpa,
            .io = io,
            .core = c,
            .arena = .init(gpa),
            .owners = &.{},
            .members = &.{},
            .own = &.{},
            .poller = undefined,
            .sender = undefined,
            .poll_ms = m.poll * 1000,
            .seen_path = "",
            .automation_path = "",
            .next_id = .init(@max(1, util.nowMs(io))),
        };
        errdefer b.arena.deinit();
        const a = b.arena.allocator();
        b.owners = config.parseHandles(a, m.owner) orelse return error.BadSettings;
        b.members = config.parseHandles(a, m.members) orelse return error.BadSettings;
        const db = try dbPath(a, m.db, progs.home);
        // the tests reach stand-ins only, never Messages
        if (builtin.is_test and (std.mem.indexOf(u8, db, "Library/Messages") != null or std.mem.eql(u8, progs.osascript, default_osascript))) return error.RealMessagesInTest;
        b.poller = .{ .io = io, .sqlite = try a.dupe(u8, progs.sqlite), .db = db };
        b.sender = .{ .io = io, .osascript = try a.dupe(u8, progs.osascript) };
        b.seen_path = try std.fs.path.join(a, &.{ c.paths.state, "imessage-seen" });
        b.automation_path = try std.fs.path.join(a, &.{ c.paths.state, "imessage-automation" });
        const newest = try b.poller.newest(a, &b.stopping);
        b.own = try b.poller.ownAccounts(a, &b.stopping);
        for (b.own) |o| for ([_][]const []const u8{ b.owners, b.members }) |list| for (list) |h| {
            if (std.mem.eql(u8, o, h)) return error.HandleIsThisMac;
        };
        b.loadMark(newest);
        b.retire();
        return b;
    }

    /// Starts reading the database and sending, once the core's channel is
    /// attached.
    pub fn listen(b: *Bridge) !void {
        b.send_thread = try std.Thread.spawn(.{}, sendLoop, .{b});
        b.poll_thread = try std.Thread.spawn(.{}, pollLoop, .{b});
        b.core.log.write(.chat, false, .{ .event = "imessage reading", .poll_s = b.poll_ms / 1000 }) catch {};
    }

    /// Stops reading and sending (before the core closes: it talks to the
    /// core). What is still waiting to go is dropped, and logged.
    pub fn stop(b: *Bridge) void {
        b.stopping.store(true, .release);
        if (b.poll_thread) |th| th.join();
        if (b.send_thread) |th| th.join();
        b.poll_thread = null;
        b.send_thread = null;
    }

    /// After the core closed (its threads send through the bridge until then).
    pub fn deinit(b: *Bridge) void {
        b.stop();
        for (b.out.items) |o| b.freeOut(o);
        b.out.deinit(b.gpa);
        for (b.questions.items) |*q| q.free(b.gpa);
        b.questions.deinit(b.gpa);
        b.arena.deinit();
        b.gpa.destroy(b);
    }

    /// For `Core.imessage`, set before the core attaches its channel.
    pub fn beside(b: *Bridge) core_mod.Beside {
        return .{ .ctx = b, .wrap = wrap, .open = always };
    }

    fn always(_: *anyopaque, _: i64) bool {
        return true;
    }

    fn of(ctx: *anyopaque) *Bridge {
        return @ptrCast(@alignCast(ctx));
    }

    fn isIn(list: []const []const u8, h: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, h)) return true;
        return false;
    }

    /// The owner's or a member's handle whose chat is `chat`.
    pub fn handleOf(b: *const Bridge, chat: i64) ?[]const u8 {
        if (!conversations.isImessage(chat)) return null;
        for ([_][]const []const u8{ b.owners, b.members }) |list| for (list) |h| {
            if (chatOf(h) == chat) return h;
        };
        return null;
    }

    // -- the mark --

    fn loadMark(b: *Bridge, newest: i64) void {
        var buf: [32]u8 = undefined;
        const got = Io.Dir.cwd().readFile(b.io, b.seen_path, &buf) catch "";
        const kept = std.fmt.parseInt(i64, std.mem.trim(u8, got, " \t\r\n"), 10) catch -1;
        // a first start reads no backlog; a database that began again
        // (another Mac, a reset) from its newest row
        b.mark = if (kept < 0 or kept > newest) newest else kept;
        if (kept != b.mark) b.writeMark(b.mark);
    }

    fn writeMark(b: *Bridge, mark: i64) void {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}\n", .{mark}) catch return;
        util.writeReplace(b.io, b.seen_path, text) catch |e|
            b.core.log.write(.chat, false, .{ .event = "imessage mark not written", .why = @errorName(e) }) catch {};
    }

    /// At start: a conversation of a handle that moved between `owner` and
    /// `members`, or left both, goes (whatsapp.Bridge.retire's reasons).
    fn retire(b: *Bridge) void {
        const c = b.core;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var gone: std.ArrayList([]const u8) = .empty;
        {
            c.convs.mutex.lockUncancelable(c.io);
            defer c.convs.mutex.unlock(c.io);
            var names: std.ArrayList([]const u8) = .empty;
            for (c.convs.items.items) |e| {
                if (e.channel != .imessage) continue;
                const h = b.handleOf(e.chat);
                const moved = if (h) |x| switch (e.audience) {
                    .own => !isIn(b.owners, x),
                    .shared => !isIn(b.members, x),
                } else true;
                if (moved) names.append(a, a.dupe(u8, e.name) catch continue) catch continue;
            }
            for (names.items) |name| {
                c.convs.remove(name) catch |e| {
                    c.log.write(.chat, false, .{ .event = "conversation not removed", .name = name, .channel = "imessage", .why = @errorName(e) }) catch {};
                    continue;
                };
                gone.append(a, name) catch {};
            }
        }
        for (gone.items) |name| c.log.write(.chat, false, .{ .event = "conversation removed", .name = name, .channel = "imessage", .why = "its handle is no longer in owner or members as before" }) catch {};
    }

    // -- what comes in --

    /// Waits `ms`, or less when harness stops; false then.
    fn nap(b: *Bridge, ms: u32) bool {
        var waited: u32 = 0;
        while (waited < ms) : (waited += 50) {
            if (b.stopping.load(.acquire)) return false;
            b.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return !b.stopping.load(.acquire);
    }

    fn pollLoop(b: *Bridge) void {
        while (b.nap(if (b.place_since != null) @min(b.poll_ms, place_look_ms) else b.poll_ms)) {
            if (b.refused.load(.acquire)) continue;
            b.pollOnce();
        }
    }

    /// How many of `rows` are taken now: those before the first one that is
    /// waited for, so they keep their order.
    fn ready(b: *Bridge, rows: []const Row) usize {
        const now = Io.Clock.awake.now(b.io).toMilliseconds();
        for (rows, 0..) |r, i| {
            if (!b.awaited(r)) continue;
            // the rows seen together are waited for together
            if (b.place_since == null or r.id > b.place_top) {
                b.place_since = now;
                b.place_top = rows[rows.len - 1].id;
            }
            if (now - b.place_since.? < b.place_wait) return i;
        }
        b.place_since = null;
        return rows.len;
    }

    /// A message that would be taken if it were in a chat: another one is
    /// dropped whatever its chat, and holds nobody up.
    fn awaited(b: *Bridge, r: Row) bool {
        var hb: [config.max_handle]u8 = undefined;
        const h = config.parseHandle(r.sender, &hb) orelse return false;
        return judge(r, h, b.own) == .no_chat and r.plain and
            (isIn(b.owners, h) or isIn(b.members, h)) and timely(r.at, util.nowSeconds(b.io));
    }

    /// Reads the rows past the mark; moves the mark past them (written
    /// first: after a crash a row is not taken twice); takes each. A
    /// message in no chat yet, and what came after it, stays for the next
    /// look.
    pub fn pollOnce(b: *Bridge) void {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const all = b.poller.rowsAfter(a, b.mark, &b.stopping) catch |e| {
            if (e == error.Stopped) return;
            if (!b.read_failing) b.core.log.write(.chat, false, .{ .event = "imessage not read", .why = @errorName(e) }) catch {};
            b.read_failing = true;
            return;
        };
        if (b.read_failing) b.core.log.write(.chat, false, .{ .event = "imessage read again" }) catch {};
        b.read_failing = false;
        const rows = all[0..b.ready(all)];
        if (rows.len == 0) return;
        var top = b.mark;
        for (rows) |r| top = @max(top, r.id);
        b.mark = top;
        b.writeMark(top);
        for (rows) |r| {
            if (b.stopping.load(.acquire)) return;
            b.take(a, r);
        }
    }

    fn take(b: *Bridge, a: std.mem.Allocator, r: Row) void {
        const c = b.core;
        var hb: [config.max_handle]u8 = undefined;
        const handle = config.parseHandle(r.sender, &hb);
        if (judge(r, handle, b.own)) |why| {
            switch (why) {
                // tapbacks and the like, and rows with no sender: nothing to say
                .not_plain, .no_handle => {},
                .not_imessage => c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .from = lastFour(handle.?), .service = util.cut(r.service, 16), .why = "not iMessage" }) catch {},
                .group => c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .from = lastFour(handle.?), .why = "a group chat" }) catch {},
                .no_chat => c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .from = lastFour(handle.?), .why = "in no chat" }) catch {},
                .own_account => c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .why = "this Mac's own account" }) catch {},
            }
            return;
        }
        const h = handle.?;
        const owner = isIn(b.owners, h);
        // nobody else is answered
        if (!owner and !isIn(b.members, h)) {
            c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .from = lastFour(h), .length = h.len, .why = "not an allowed handle" }) catch {};
            return;
        }
        if (!timely(r.at, util.nowSeconds(b.io))) {
            c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .from = lastFour(h), .why = "not sent within the last hour" }) catch {};
            return;
        }
        const chat = chatOf(h);
        if (r.attached) _ = b.queueText(h, "An attachment came with it: harness doesn't read iMessage attachments yet.") catch {};
        if (r.text.len == 0) return;
        if (parseAnswer(r.text)) |ans| if (b.answer(chat, owner, ans)) return;
        if (!owner) {
            c.imessageOthers(.{ .from = chat, .chat = chat, .text = r.text }) catch |e|
                c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .why = @errorName(e) }) catch {};
            return;
        }
        const conv = c.imessageConv(a, chat, b.convBase(a, h)) catch |e| {
            c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .why = "no conversation", .err = @errorName(e) }) catch {};
            _ = b.queueText(h, "That message was not taken: harness could not write state/conversations.") catch {};
            return;
        };
        c.imessageText(conv, r.text) catch |e|
            c.log.write(.chat, false, .{ .event = "dropped", .channel = "imessage", .why = @errorName(e) }) catch {};
    }

    /// The name of an owner's handle's conversation: `imessage` for the
    /// first one, `imessage-N` for the Nth.
    fn convBase(b: *const Bridge, a: std.mem.Allocator, h: []const u8) []const u8 {
        for (b.owners, 1..) |x, n| if (std.mem.eql(u8, x, h)) {
            if (n == 1) return "imessage";
            return std.fmt.allocPrint(a, "imessage-{d}", .{n}) catch "imessage-2";
        };
        return "imessage";
    }

    /// The question `ans` from chat `chat` answers: the open one there
    /// with its code, else the newest open one there; null when there is
    /// none, or it has no such choice (then it is a message).
    pub fn pick(qs: []const Question, chat: i64, ans: Answer) ?usize {
        var i = qs.len;
        while (i > 0) {
            i -= 1;
            const q = qs[i];
            if (q.chat != chat or !q.open) continue;
            if (ans.code) |code| if (!std.mem.eql(u8, &code, &q.code)) continue;
            return if (ans.n >= 1 and ans.n <= q.labels.len) i else null;
        }
        return null;
    }

    /// `ans` from chat `chat`: the choice of its question (`pick`), pressed
    /// as its button, and said; false when it answers none.
    fn answer(b: *Bridge, chat: i64, owner: bool, ans: Answer) bool {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const got = blk: {
            b.q_mutex.lockUncancelable(b.io);
            defer b.q_mutex.unlock(b.io);
            const q = &b.questions.items[pick(b.questions.items, chat, ans) orelse return false];
            q.open = false;
            break :blk .{
                .msg = q.msg,
                .code = q.code,
                .title = a.dupe(u8, q.title) catch return false,
                .label = a.dupe(u8, q.labels[ans.n - 1]) catch return false,
                .data = a.dupe(u8, q.data[ans.n - 1]) catch return false,
            };
        };
        if (b.handleOf(chat)) |h| {
            const said = std.fmt.allocPrint(a, "Answering \"{s}\" ({s}): {s}", .{ got.title, &got.code, got.label }) catch "";
            if (said.len > 0) _ = b.queueText(h, said) catch {};
        }
        if (owner) b.core.imessagePress(chat, got.msg, got.data) else b.core.handleCallbackText(chat, chat, 0, got.msg, got.data, "");
        return true;
    }

    // -- what goes out --

    fn freeOut(b: *Bridge, o: Out) void {
        b.gpa.free(o.handle);
        b.gpa.free(o.text);
    }

    /// `text` to `handle`, in messages of at most 4,000 bytes, queued to
    /// go in order (a send that hangs doesn't hold the caller).
    pub fn queueText(b: *Bridge, handle: []const u8, text_in: []const u8) !Sent {
        if (b.stopping.load(.acquire)) return b.notSent(error.Stopping);
        if (b.refused.load(.acquire)) return b.notSent(error.MayNotControlMessages);
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try util.validUtf8(a, if (std.mem.trim(u8, text_in, " \t\r\n").len > 0) text_in else "(empty)");
        const parts = try split(a, text, max_text);
        b.out_mutex.lockUncancelable(b.io);
        defer b.out_mutex.unlock(b.io);
        if (b.out.items.len + parts.len > max_queue) return b.notSent(error.TooManyWaiting);
        for (parts) |p| {
            const h = try b.gpa.dupe(u8, handle);
            errdefer b.gpa.free(h);
            const x = try b.gpa.dupe(u8, p);
            errdefer b.gpa.free(x);
            try b.out.append(b.gpa, .{ .handle = h, .text = x });
        }
        return .{ .first = b.next_id.fetchAdd(@intCast(parts.len), .acq_rel), .count = @intCast(parts.len) };
    }

    /// Logs why a message didn't go, and returns it.
    fn notSent(b: *Bridge, e: anyerror) anyerror {
        b.core.log.write(.chat, false, .{ .event = "imessage not sent", .why = @errorName(e) }) catch {};
        return e;
    }

    fn sendLoop(b: *Bridge) void {
        while (true) {
            const next: ?Out = blk: {
                b.out_mutex.lockUncancelable(b.io);
                defer b.out_mutex.unlock(b.io);
                if (b.stopping.load(.acquire)) {
                    if (b.out.items.len > 0) b.core.log.write(.chat, false, .{ .event = "imessage not sent", .why = "Stopping", .count = b.out.items.len }) catch {};
                    for (b.out.items) |o| b.freeOut(o);
                    b.out.clearRetainingCapacity();
                    return;
                }
                if (b.out.items.len == 0) break :blk null;
                break :blk b.out.orderedRemove(0);
            };
            const o = next orelse {
                b.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            defer b.freeOut(o);
            b.sendOne(o);
        }
    }

    /// One message: tried, and once more when it failed or timed out.
    fn sendOne(b: *Bridge, o: Out) void {
        if (b.refused.load(.acquire)) return;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        var tries: u32 = 0;
        while (tries < 2) : (tries += 1) {
            _ = arena.reset(.retain_capacity);
            b.sender.send(arena.allocator(), o.handle, o.text, &b.stopping) catch |e| {
                if (e == error.Stopped) return;
                b.core.log.write(.chat, false, .{ .event = "imessage not sent", .why = @errorName(e), .attempt = tries + 1 }) catch {};
                if (e == error.MayNotControlMessages) return b.refuse();
                continue;
            };
            if (!b.automation_ok) {
                b.automation_ok = true;
                util.writeReplace(b.io, b.automation_path, "ok\n") catch {};
            }
            return;
        }
    }

    /// Messages refused harness (no Automation permission): iMessage is off
    /// until harness restarts, said in main and kept for harness doctor.
    fn refuse(b: *Bridge) void {
        if (b.refused.swap(true, .acq_rel)) return;
        util.writeReplace(b.io, b.automation_path, "refused\n") catch {};
        b.core.say("iMessage is off: Messages did not let harness send (Automation). Allow it in System Settings, Privacy & Security, Automation, then restart harness. harness doctor says more.");
    }

    /// A question to `handle`: its text with its choices numbered and a
    /// code; noted for an answer by number. Its message's id; null when it
    /// didn't go.
    fn sendQuestion(b: *Bridge, chat: i64, handle: []const u8, text: []const u8, bs: []const [2][]const u8) ?i64 {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var code: [code_len]u8 = undefined;
        var labels = a.alloc([]const u8, bs.len) catch return null;
        for (bs, 0..) |x, i| labels[i] = x[0];
        var q: Question = .{ .chat = chat, .msg = 0, .code = undefined, .title = &.{}, .labels = &.{}, .data = &.{} };
        {
            b.q_mutex.lockUncancelable(b.io);
            defer b.q_mutex.unlock(b.io);
            // a code no open question of the chat has
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                var rnd: [code_len]u8 = undefined;
                b.io.random(&rnd);
                for (rnd, &code) |r, *o| o.* = code_letters[r % code_letters.len];
                const taken = for (b.questions.items) |x| {
                    if (x.chat == chat and x.open and std.mem.eql(u8, &x.code, &code)) break true;
                } else false;
                if (!taken or tries > 16) break;
            }
        }
        const sent = b.queueText(handle, questionText(a, text, labels, &code) catch return null) catch return null;
        q.msg = sent.first;
        q.code = code;
        const line = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t\r");
        q.title = b.gpa.dupe(u8, util.cut(line, 60)) catch return sent.first;
        q.labels = b.gpa.alloc([]u8, bs.len) catch {
            b.gpa.free(q.title);
            return sent.first;
        };
        q.data = b.gpa.alloc([]u8, bs.len) catch {
            b.gpa.free(q.title);
            b.gpa.free(q.labels);
            return sent.first;
        };
        var made: usize = 0;
        while (made < bs.len) : (made += 1) {
            q.labels[made] = b.gpa.dupe(u8, std.mem.trim(u8, bs[made][0], " \t\r\n")) catch break;
            q.data[made] = b.gpa.dupe(u8, bs[made][1]) catch {
                b.gpa.free(q.labels[made]);
                break;
            };
        }
        if (made < bs.len) {
            q.labels = q.labels[0..made];
            q.data = q.data[0..made];
            q.free(b.gpa);
            return sent.first;
        }
        b.q_mutex.lockUncancelable(b.io);
        defer b.q_mutex.unlock(b.io);
        if (b.questions.items.len >= max_questions) {
            var old = b.questions.orderedRemove(0);
            old.free(b.gpa);
        }
        b.questions.append(b.gpa, q) catch q.free(b.gpa);
        return sent.first;
    }

    /// The question in message `id` of `chat` is answered or gone.
    fn closeQuestion(b: *Bridge, chat: i64, id: i64) void {
        b.q_mutex.lockUncancelable(b.io);
        defer b.q_mutex.unlock(b.io);
        for (b.questions.items) |*q| if (q.chat == chat and q.msg == id) {
            q.open = false;
        };
    }

    /// The open questions of `chat` (for the tests).
    pub fn openQuestions(b: *Bridge, chat: i64) usize {
        b.q_mutex.lockUncancelable(b.io);
        defer b.q_mutex.unlock(b.io);
        var n: usize = 0;
        for (b.questions.items) |q| {
            if (q.chat == chat and q.open) n += 1;
        }
        return n;
    }

    // -- the channel in front of the core's (Telegram's, WhatsApp's or the desk's) --

    fn wrap(ctx: *anyopaque, inner: Channel) Channel {
        const b = of(ctx);
        b.inner = inner;
        return .{
            .ctx = b,
            .send = send,
            .buttons = buttons,
            .clear = clear,
            .edit = edit,
            .send_to = sendTo,
            .document = if (inner.document != null) document else null,
            .open_topic = if (inner.open_topic != null) openTopic else null,
            .file = if (inner.file != null) file else null,
            .rich = if (inner.rich != null) rich else null,
            .buttons_rich = if (inner.buttons_rich != null) buttonsRich else null,
            .replace = if (inner.replace != null) replace else null,
            .pin = if (inner.pin != null) pin else null,
            .topics = if (inner.topics != null) topics else null,
            .me = if (inner.me != null) me else null,
            .remove = if (inner.remove != null) remove else null,
            .typing = if (inner.typing != null) typing else null,
        };
    }

    fn send(ctx: *anyopaque, place: Place, text: []const u8) anyerror!Sent {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return b.queueText(b.handleOf(place.chat) orelse return error.NoSuchHandle, text);
        return b.inner.send(b.inner.ctx, place, text);
    }

    fn rich(ctx: *anyopaque, place: Place, text: []const u8, ents: []const telegram.Entity) anyerror!Sent {
        const b = of(ctx);
        // iMessage gets the words (a link's address is in them or lost)
        if (conversations.isImessage(place.chat)) return b.queueText(b.handleOf(place.chat) orelse return error.NoSuchHandle, text);
        return b.inner.rich.?(b.inner.ctx, place, text, ents);
    }

    fn buttons(ctx: *anyopaque, place: Place, text: []const u8, bs: []const [2][]const u8) ?i64 {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return b.sendQuestion(place.chat, b.handleOf(place.chat) orelse return null, text, bs);
        return b.inner.buttons(b.inner.ctx, place, text, bs);
    }

    fn buttonsRich(ctx: *anyopaque, place: Place, text: []const u8, ents: []const telegram.Entity, bs: []const [2][]const u8) ?i64 {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return b.sendQuestion(place.chat, b.handleOf(place.chat) orelse return null, text, bs);
        return b.inner.buttons_rich.?(b.inner.ctx, place, text, ents, bs);
    }

    /// A question's choices go: its number answers nothing any more.
    fn clear(ctx: *anyopaque, place: Place, id: i64) void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return b.closeQuestion(place.chat, id);
        b.inner.clear(b.inner.ctx, place, id);
    }

    /// A message can't be changed: the outcome (the new text's last line)
    /// is said in a message of its own, and its question is closed.
    fn edit(ctx: *anyopaque, place: Place, id: i64, text: []const u8) void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) {
            b.closeQuestion(place.chat, id);
            const h = b.handleOf(place.chat) orelse return;
            const all = std.mem.trimEnd(u8, text, " \t\r\n");
            const line = all[(std.mem.lastIndexOfScalar(u8, all, '\n') orelse return) + 1 ..];
            if (line.len > 0) _ = b.queueText(h, util.cut(line, max_text)) catch {};
            return;
        }
        if (b.inner.edit) |f| f(b.inner.ctx, place, id, text) else b.inner.clear(b.inner.ctx, place, id);
    }

    fn sendTo(ctx: *anyopaque, chat_id: i64, text: []const u8) anyerror!void {
        const b = of(ctx);
        if (conversations.isImessage(chat_id)) {
            _ = try b.queueText(b.handleOf(chat_id) orelse return error.NoSuchHandle, text);
            return;
        }
        const f = b.inner.send_to orelse return error.NoChannel;
        return f(b.inner.ctx, chat_id, text);
    }

    fn document(ctx: *anyopaque, place: Place, name: []const u8, data: []const u8) anyerror!i64 {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return error.IMessageNoFiles;
        return b.inner.document.?(b.inner.ctx, place, name, data);
    }

    fn openTopic(ctx: *anyopaque, chat: i64, name: []const u8) anyerror!i64 {
        const b = of(ctx);
        if (conversations.isImessage(chat)) return error.IMessageNoTopics;
        return b.inner.open_topic.?(b.inner.ctx, chat, name);
    }

    fn file(ctx: *anyopaque, a: std.mem.Allocator, file_id: []const u8, max: usize) anyerror![]u8 {
        const b = of(ctx);
        return b.inner.file.?(b.inner.ctx, a, file_id, max);
    }

    fn replace(ctx: *anyopaque, place: Place, id: i64, text: []const u8, ents: []const telegram.Entity) anyerror!void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return error.IMessageNoEdits;
        return b.inner.replace.?(b.inner.ctx, place, id, text, ents);
    }

    fn pin(ctx: *anyopaque, place: Place, id: i64) anyerror!void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return error.IMessageNoPins;
        return b.inner.pin.?(b.inner.ctx, place, id);
    }

    fn topics(ctx: *anyopaque, on: bool) anyerror!void {
        const b = of(ctx);
        return b.inner.topics.?(b.inner.ctx, on);
    }

    fn me(ctx: *anyopaque) anyerror!bool {
        const b = of(ctx);
        return b.inner.me.?(b.inner.ctx);
    }

    /// An iMessage can't be taken back.
    fn remove(ctx: *anyopaque, place: Place, id: i64) void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return;
        b.inner.remove.?(b.inner.ctx, place, id);
    }

    /// No "typing" is sent to iMessage.
    fn typing(ctx: *anyopaque, place: Place) void {
        const b = of(ctx);
        if (conversations.isImessage(place.chat)) return;
        b.inner.typing.?(b.inner.ctx, place);
    }
};

// ---- tests ----

const t = std.testing;
const model = @import("model.zig");

/// The owner's handles, a member's and a stranger's, in the reserved
/// 555-01xx range and example.com; and this Mac's own account.
pub const owner_phone = "+15550100101";
pub const owner_mail = "owner@example.com";
pub const member_phone = "+15550100103";
pub const stranger_phone = "+15550100199";
pub const own_account = "harness@example.com";

test "imessage_handles_and_the_section_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [config.max_handle]u8 = undefined;
    try t.expectEqualStrings("+15550100101", config.parseHandle("+1 555 0100101", &buf).?);
    try t.expectEqualStrings("+15550100101", config.parseHandle(" +1-555-0100101 ", &buf).?);
    try t.expectEqualStrings("owner@example.com", config.parseHandle("Owner@Example.com", &buf).?);
    // not E.164, too short, a name, two @, no domain's dot, a comma
    for ([_][]const u8{ "15550100101", "+1555", "owner", "a@b@example.com", "owner@example", "a,b@example.com", "", "+1555010010x" }) |x|
        try t.expectEqual(null, config.parseHandle(x, &buf));
    const hs = config.parseHandles(a, "+15550100101, owner@example.com").?;
    try t.expectEqual(2, hs.len);
    try t.expectEqual(null, config.parseHandles(a, "+15550100101, +1 555 0100101"));
    try t.expectEqual(0, config.parseHandles(a, "").?.len);
    // the chats: apart from Telegram's and WhatsApp's, and the same each time
    const chat = chatOf("+15550100101");
    try t.expect(conversations.isImessage(chat));
    try t.expectEqual(chat, chatOf("+15550100101"));
    try t.expect(chat != chatOf("owner@example.com"));
    try t.expectEqual(null, conversations.whatsappNumber(chat));
    try t.expect(!conversations.isImessage(conversations.whatsappChat(15550100101)));
    try t.expect(!conversations.isImessage(123456789));
    try t.expect(!conversations.isImessage(-1001234567890));
    // the section
    for ([_][]const u8{
        // no owner while on, a handle both yours and a member's, a poll out
        // of range, a db that would read as an option
        "[imessage]\non = yes\n",
        "[imessage]\nowner = +15550100101\nmembers = +15550100101\n",
        "[imessage]\nowner = +15550100101\npoll = 0\n",
        "[imessage]\nowner = +15550100101\npoll = 61s\n",
        "[imessage]\nowner = +15550100101\ndb = -init x\n",
        "[imessage]\nowner = 15550100101\n",
    }) |text| try t.expectError(error.BadIMessage, config.parse(a, text));
    const off = try config.parse(a, "[imessage]\nowner = +15550100101, owner@example.com\npoll = 5s\n");
    try t.expect(!off.imessage.on);
    try t.expectEqual(5, off.imessage.poll);
    try t.expectEqualStrings("~/Library/Messages/chat.db", off.imessage.db);
    if (builtin.os.tag == .macos) {
        try t.expect((try config.parse(a, "[imessage]\non = yes\nowner = +15550100101\n")).imessage.on);
    } else try t.expectError(error.IMessageNotMac, config.parse(a, "[imessage]\non = yes\nowner = +15550100101\n"));
    try t.expect(config.reason(error.IMessageNotMac) != null);
    try t.expectEqualStrings("/home/x/Library/Messages/chat.db", try dbPath(a, "~/Library/Messages/chat.db", "/home/x"));
}

test "imessage_rows_read_from_text_and_attributed_body" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "NSString" + "\x01+" + length 2 + "Hi"; a picture's U+FFFC taken out
    const rows =
        \\[{"id":7,"sender":"+15550100101","service":"iMessage","text":"See you at 5","body":null,"date":786000000000000000,"item_type":0,"assoc":0,"chats":1,"groups":0,"attached":0,"dest":"harness@example.com","account":"E:harness@example.com"},
        \\{"id":8,"sender":"owner@example.com","service":"iMessage","text":null,"body":"4E53537472696E67012B024869","date":786000000,"item_type":0,"assoc":0,"chats":1,"groups":0,"attached":0,"dest":null,"account":null},
        \\{"id":9,"sender":"+15550100101","service":"SMS","text":"\uFFFC look","body":null,"date":0,"item_type":0,"assoc":2000,"chats":1,"groups":1,"attached":1,"dest":"","account":""}]
    ;
    const got = (try parseRows(a, rows)).?;
    try t.expectEqual(3, got.len);
    try t.expectEqual(7, got[0].id);
    try t.expectEqualStrings("See you at 5", got[0].text);
    try t.expectEqual(786000000 + apple_epoch, got[0].at);
    try t.expect(got[0].plain and got[0].one_to_one and !got[0].attached);
    try t.expectEqualStrings("Hi", got[1].text);
    // seconds, on older systems
    try t.expectEqual(786000000 + apple_epoch, got[1].at);
    try t.expectEqualStrings("look", got[2].text);
    try t.expect(!got[2].plain and !got[2].one_to_one and got[2].attached);
    try t.expectEqual(0, got[2].at);
    try t.expectEqual(0, (try parseRows(a, "\n")).?.len);
    try t.expect((try parseRows(a, "Error: no such table: message")) == null);
}

test "imessage_sms_groups_own_accounts_tapbacks_and_old_messages_are_not_taken" {
    const base: Row = .{ .id = 1, .sender = owner_phone, .service = "iMessage", .text = "hi", .at = 1000, .plain = true, .one_to_one = true, .attached = false, .dest = own_account, .account = "E:" ++ own_account };
    var buf: [config.max_handle]u8 = undefined;
    const h = config.parseHandle(owner_phone, &buf);
    try t.expectEqual(null, judge(base, h, &.{own_account}));
    var r = base;
    r.service = "SMS";
    try t.expectEqual(Drop.not_imessage, judge(r, h, &.{}).?);
    r.service = "RCS";
    try t.expectEqual(Drop.not_imessage, judge(r, h, &.{}).?);
    r = base;
    r.one_to_one = false;
    try t.expectEqual(Drop.group, judge(r, h, &.{}).?);
    r.unplaced = true;
    try t.expectEqual(Drop.no_chat, judge(r, h, &.{}).?);
    r = base;
    r.plain = false;
    try t.expectEqual(Drop.not_plain, judge(r, h, &.{}).?);
    // sent from the account it came to, from an account in the list, or as
    // the account it came through: this Mac's own
    var b2: [config.max_handle]u8 = undefined;
    r = base;
    r.sender = own_account;
    try t.expectEqual(Drop.own_account, judge(r, config.parseHandle(own_account, &b2), &.{}).?);
    try t.expectEqual(Drop.own_account, judge(base, h, &.{owner_phone}).?);
    r = base;
    r.dest = "";
    r.account = "p:+15550100101";
    try t.expectEqual(Drop.own_account, judge(r, h, &.{}).?);
    try t.expectEqual(Drop.no_handle, judge(base, null, &.{}).?);
    // an hour old, five minutes ahead
    try t.expect(timely(1000, 1000 + 3000));
    try t.expect(!timely(1000, 1000 + 3601));
    try t.expect(timely(1000 + 299, 1000));
    try t.expect(!timely(1000 + 301, 1000));
    try t.expect(!timely(0, 1000));
    try t.expectEqual(apple_epoch + 1000, appleSeconds(1_000_000_000_000));
    try t.expectEqual(0, appleSeconds(0));
}

test "imessage_a_long_reply_splits_on_a_line_or_a_word" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(1, (try split(a, "short", max_text)).len);
    const lines = try split(a, "aaaa\nbbbb\ncccc", 10);
    try t.expectEqualStrings("aaaa\nbbbb\n", lines[0]);
    try t.expectEqualStrings("cccc", lines[1]);
    const ws = try split(a, "aaa bbb ccc ddd", 9);
    try t.expectEqualStrings("aaa bbb ", ws[0]);
    try t.expectEqualStrings("ccc ddd", ws[1]);
    // no break at all: at a character's end
    const ch = try split(a, "ąąąąą", 5);
    for (ch) |p| try t.expect(std.unicode.utf8ValidateSlice(p) and p.len <= 5);
    var whole: std.ArrayList(u8) = .empty;
    for (ch) |p| try whole.appendSlice(a, p);
    try t.expectEqualStrings("ąąąąą", whole.items);
    // 10,000 bytes of words: every part at most 4,000, nothing lost
    var long: std.ArrayList(u8) = .empty;
    for (0..1000) |i| try long.print(a, "word{d:0>4} ", .{i});
    const parts = try split(a, long.items, max_text);
    try t.expect(parts.len >= 3);
    var back: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        try t.expect(p.len <= max_text);
        try t.expect(std.mem.endsWith(u8, p, " "));
        try back.appendSlice(a, p);
    }
    try t.expectEqualStrings(long.items, back.items);
}

test "imessage_a_bare_number_or_a_number_with_a_code_is_an_answer" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(2, parseAnswer("2").?.n);
    try t.expectEqual(null, parseAnswer("2").?.code);
    try t.expectEqual(2, parseAnswer(" 2 \n").?.n);
    const x = parseAnswer("2 k7q").?;
    try t.expectEqualStrings("K7Q", &x.code.?);
    try t.expectEqualStrings("K7Q", &parseAnswer("K7Q 2").?.code.?);
    for ([_][]const u8{ "", "0", "two", "2 please", "2 K7", "2 K7Q now", "100", "2.", "K7Q" }) |m|
        try t.expectEqual(null, parseAnswer(m));
    const q = try questionText(a, "Run a command (shell): echo hi\n", &.{ "Allow once", "Allow 24 h", "Deny" }, "K7Q");
    try t.expectEqualStrings("Run a command (shell): echo hi\n\n1 Allow once  2 Allow 24 h  3 Deny\nReply with a number (code K7Q).", q);
    const many = try questionText(a, "Waiting:", &.{ "a", "b", "c", "d", "e" }, "ABC");
    try t.expect(std.mem.indexOf(u8, many, "1 a\n2 b\n3 c\n4 d\n5 e\n") != null);
}

// -- the stand-ins: a database made with sqlite3, and an osascript that
// writes down what it was given --

/// The subset of Messages' schema the queries read.
const schema =
    \\CREATE TABLE handle (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, service TEXT NOT NULL);
    \\CREATE TABLE message (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT, text TEXT, attributedBody BLOB,
    \\  handle_id INTEGER DEFAULT 0, service TEXT, date INTEGER DEFAULT 0, is_from_me INTEGER DEFAULT 0,
    \\  item_type INTEGER DEFAULT 0, associated_message_type INTEGER DEFAULT 0,
    \\  destination_caller_id TEXT, account TEXT);
    \\CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, chat_identifier TEXT, style INTEGER);
    \\CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
    \\CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT, mime_type TEXT);
    \\CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
;

const StandIn = struct {
    a: std.mem.Allocator,
    dir: []const u8,
    db: []const u8,
    n: u32 = 0,

    const Msg = struct {
        service: []const u8 = "iMessage",
        /// 45: one-to-one; 43: a group.
        style: u32 = 45,
        /// Seconds from now (negative: ago).
        ago_s: i64 = 0,
        attached: bool = false,
        from_me: bool = false,
        assoc: u32 = 0,
        /// The words in attributedBody instead of text.
        body: bool = false,
        /// Written before its place in a chat is (`link` writes that).
        unlinked: bool = false,
    };

    fn init(a: std.mem.Allocator, dir: []const u8) !StandIn {
        const s: StandIn = .{ .a = a, .dir = dir, .db = try std.fs.path.join(a, &.{ dir, "chat.db" }) };
        try s.sql(schema);
        return s;
    }

    fn sql(s: StandIn, text: []const u8) !void {
        const r = try std.process.run(s.a, t.io, .{ .argv = &.{ default_sqlite, "-cmd", ".timeout 5000", s.db, text } });
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("sqlite3: {s}\n", .{r.stderr});
            return error.StandInFailed;
        }
    }

    fn quote(s: StandIn, x: []const u8) ![]const u8 {
        return std.fmt.allocPrint(s.a, "'{s}'", .{try std.mem.replaceOwned(u8, s.a, x, "'", "''")});
    }

    fn joinSql(s: StandIn, chat_id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(s.a, "INSERT INTO chat_message_join VALUES ((SELECT ROWID FROM chat WHERE chat_identifier = {s}), (SELECT MAX(ROWID) FROM message));", .{chat_id});
    }

    /// Puts the newest message in its chat: `handle`'s own, or the group.
    fn link(s: *StandIn, handle: []const u8, m: Msg) !void {
        try s.sql(try s.joinSql(if (m.style == 45) try s.quote(handle) else "'chat-group-1'"));
    }

    /// A message from `handle` saying `text`.
    fn add(s: *StandIn, handle: []const u8, text: []const u8, m: Msg) !void {
        s.n += 1;
        const h = try s.quote(handle);
        const svc = try s.quote(m.service);
        const date = (util.nowSeconds(t.io) + m.ago_s - apple_epoch) * 1_000_000_000;
        const chat_id = if (m.style == 45) h else "'chat-group-1'";
        const words = if (m.body) "NULL" else try s.quote(text);
        const body = if (m.body) try std.fmt.allocPrint(s.a, "X'4E53537472696E67012B{X:0>2}{s}'", .{ text.len, try hexOf(s.a, text) }) else "NULL";
        const attach = if (m.attached) "INSERT INTO attachment(filename, mime_type) VALUES ('~/Library/Messages/Attachments/x.heic', 'image/heic'); INSERT INTO message_attachment_join VALUES ((SELECT MAX(ROWID) FROM message), last_insert_rowid());" else "";
        try s.sql(try std.fmt.allocPrint(s.a,
            \\INSERT INTO handle(id, service) SELECT {[h]s}, {[svc]s} WHERE NOT EXISTS (SELECT 1 FROM handle WHERE id = {[h]s} AND service = {[svc]s});
            \\INSERT INTO chat(chat_identifier, style) SELECT {[chat]s}, {[style]d} WHERE NOT EXISTS (SELECT 1 FROM chat WHERE chat_identifier = {[chat]s});
            \\INSERT INTO message(guid, text, attributedBody, handle_id, service, date, is_from_me, item_type, associated_message_type, destination_caller_id, account)
            \\  VALUES ('guid-{[n]d}', {[words]s}, {[body]s}, (SELECT ROWID FROM handle WHERE id = {[h]s} AND service = {[svc]s}), {[svc]s}, {[date]d}, {[me]d}, 0, {[assoc]d}, '{[own]s}', 'E:{[own]s}');
            \\{[join]s}
            \\{[attach]s}
        , .{ .join = if (m.unlinked) "" else try s.joinSql(chat_id), .h = h, .svc = svc, .chat = chat_id, .style = m.style, .n = s.n, .words = words, .body = body, .date = date, .me = @intFromBool(m.from_me), .assoc = m.assoc, .own = own_account, .attach = attach }));
    }
};

fn hexOf(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |x, i| _ = std.fmt.bufPrint(out[i * 2 ..][0..2], "{X:0>2}", .{x}) catch unreachable;
    return out;
}

/// Lets the script at `path` run (POSIX).
fn runnable(path: []const u8) !void {
    if (comptime builtin.os.tag != .windows) {
        const f = try Io.Dir.cwd().openFile(t.io, path, .{});
        defer f.close(t.io);
        try f.setPermissions(t.io, .fromMode(0o755));
    }
}

/// A stand-in osascript: each call's handle and text in out/N.to and
/// out/N.text; `fail`: it says Messages refused (-1743) instead.
fn osascriptStandIn(a: std.mem.Allocator, dir: []const u8, fail: bool) ![]const u8 {
    const path = try std.fs.path.join(a, &.{ dir, if (fail) "osascript-refused" else "osascript" });
    const script = if (fail)
        "#!/bin/sh\necho \"execution error: Not authorized to send Apple events to Messages. (-1743)\" >&2\necho x >>\"$(dirname \"$0\")/refused.count\"\nexit 1\n"
    else
        \\#!/bin/sh
        \\# osascript -e SCRIPT -- HANDLE TEXT
        \\[ "$1" = "-e" ] && [ "$3" = "--" ] || exit 2
        \\d="$(dirname "$0")/out"
        \\mkdir -p "$d"
        \\n=$(ls "$d" | grep -c '\.to$')
        \\printf '%s' "$5" >"$d/$n.text"
        \\printf '%s' "$4" >"$d/$n.to"
        \\
    ;
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = script });
    try runnable(path);
    return path;
}

test "imessage_the_stand_in_database_reads_past_the_mark" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    var s = try StandIn.init(a, e.dir);
    const p: Poller = .{ .io = t.io, .sqlite = default_sqlite, .db = s.db };
    var stop: std.atomic.Value(bool) = .init(false);
    try t.expectEqual(0, try p.newest(a, &stop));
    try s.add(owner_phone, "first", .{});
    try s.add(owner_mail, "in the body", .{ .body = true });
    try s.add(owner_phone, "an SMS", .{ .service = "SMS" });
    try s.add(owner_phone, "in a group", .{ .style = 43 });
    try s.add(owner_phone, "with a picture", .{ .attached = true });
    try s.add(owner_phone, "mine", .{ .from_me = true });
    try t.expectEqual(6, try p.newest(a, &stop));
    const rows = try p.rowsAfter(a, 1, &stop);
    // past the mark, not the Mac's own sends
    try t.expectEqual(4, rows.len);
    try t.expectEqual(2, rows[0].id);
    try t.expectEqualStrings("in the body", rows[0].text);
    try t.expectEqualStrings(owner_mail, rows[0].sender);
    try t.expect(timely(rows[0].at, util.nowSeconds(t.io)));
    try t.expectEqualStrings("SMS", rows[1].service);
    try t.expect(!rows[2].one_to_one);
    try t.expect(rows[3].attached and rows[3].one_to_one);
    const own = try p.ownAccounts(a, &stop);
    try t.expectEqual(1, own.len);
    try t.expectEqualStrings(own_account, own[0]);
    // not a database of Messages', and none at all
    const other: Poller = .{ .io = t.io, .sqlite = default_sqlite, .db = try std.fs.path.join(a, &.{ e.dir, "none", "chat.db" }) };
    try t.expectError(error.MayNotReadMessages, other.newest(a, &stop));
}

test "imessage_the_send_script_gets_the_handle_and_text_as_arguments" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const ok: Sender = .{ .io = t.io, .osascript = try osascriptStandIn(a, e.dir, false) };
    // words that would be options or script if they were read as such
    try ok.send(a, owner_phone, "-e do shell script \"x\"\nline two", &stop);
    try t.expectEqualStrings(owner_phone, try e.tmp.dir.readFileAlloc(t.io, "out/0.to", a, .unlimited));
    try t.expectEqualStrings("-e do shell script \"x\"\nline two", try e.tmp.dir.readFileAlloc(t.io, "out/0.text", a, .unlimited));
    const refused: Sender = .{ .io = t.io, .osascript = try osascriptStandIn(a, e.dir, true) };
    try t.expectError(error.MayNotControlMessages, refused.send(a, owner_phone, "hi", &stop));
    // one that hangs ends soon once harness stops
    const hang = try std.fs.path.join(a, &.{ e.dir, "osascript-hangs" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = hang, .data = "#!/bin/sh\nexec sleep 30\n" });
    try runnable(hang);
    const slow: Sender = .{ .io = t.io, .osascript = hang };
    const Stopper = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            t.io.sleep(.fromMilliseconds(300), .awake) catch {};
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.run, .{&stop});
    const t0 = util.nowMs(t.io);
    try t.expectError(error.Stopped, slow.send(a, owner_phone, "hi", &stop));
    th.join();
    try t.expect(util.nowMs(t.io) - t0 < 3000);
}

// -- end to end: a core, the bridge, the stand-ins --

const Fix = struct {
    e: model.TestEnv,
    core: *Core,
    bridge: *Bridge,
    a: std.mem.Allocator,
    home: []const u8 = "",
    s: StandIn = undefined,
    osascript: []const u8 = "",

    const Options = struct {
        /// The stand-in osascript says Messages refused.
        refuse: bool = false,
        /// state/conversations as it is before harness starts; "": none.
        convs: []const u8 = "",
        /// An owner's message a minute old in the database before harness starts.
        backlog: bool = false,
    };

    fn init(f: *Fix, o: Options) !void {
        try f.e.init();
        errdefer f.e.deinit();
        f.a = f.e.arena.allocator();
        f.home = try std.fs.path.join(f.a, &.{ f.e.dir, "home" });
        try core_mod.initHome(t.io, f.a, f.home);
        const p = try core_mod.Paths.init(f.a, f.home);
        const url = try f.e.url();
        f.s = try StandIn.init(f.a, f.e.dir);
        if (o.backlog) try f.s.add(owner_phone, "from before", .{ .ago_s = -60 });
        f.osascript = try osascriptStandIn(f.a, f.e.dir, o.refuse);
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.config, .data = try std.fmt.allocPrint(f.a, "[model]\nurl = {s}\n[search]\nurl = {s}\n[imessage]\non = yes\nowner = {s}, {s}\nmembers = {s}\ndb = {s}\n", .{ url, url, owner_phone, owner_mail, member_phone, f.s.db }) });
        if (o.convs.len > 0) try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.conversations, .data = o.convs });
        try f.open();
    }

    fn open(f: *Fix) !void {
        f.core = try Core.open(t.allocator, t.io, f.home, .{ .omnigate = "og-key-for-tests" });
        errdefer f.core.close();
        f.core.idle_wait_ms = 50;
        f.bridge = try Bridge.init(t.allocator, t.io, f.core, .{ .sqlite = default_sqlite, .osascript = f.osascript });
        f.bridge.poll_ms = 50;
        f.core.imessage = f.bridge.beside();
        // no Telegram: the desk beside iMessage
        f.core.attachAlone();
        try f.bridge.listen();
        try f.core.startWorker();
    }

    fn deinit(f: *Fix) void {
        f.bridge.stop();
        f.core.close();
        f.bridge.deinit();
        f.e.deinit();
    }

    fn restart(f: *Fix) !void {
        f.bridge.stop();
        f.core.close();
        f.bridge.deinit();
        try f.open();
    }

    /// What went to `handle`, a message each.
    fn sent(f: *Fix, handle: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (true) : (i += 1) {
            const to = f.e.tmp.dir.readFileAlloc(t.io, try std.fmt.allocPrint(f.a, "out/{d}.to", .{i}), f.a, .unlimited) catch break;
            if (!std.mem.eql(u8, to, handle)) continue;
            try out.append(f.a, try f.e.tmp.dir.readFileAlloc(t.io, try std.fmt.allocPrint(f.a, "out/{d}.text", .{i}), f.a, .unlimited));
        }
        return out.items;
    }

    fn all(f: *Fix) !usize {
        var i: usize = 0;
        while (true) : (i += 1) {
            _ = f.e.tmp.dir.statFile(t.io, try std.fmt.allocPrint(f.a, "out/{d}.to", .{i}), .{}) catch return i;
        }
    }

    /// Waits for a message to `handle` holding `needle`; returns it.
    fn waitSent(f: *Fix, handle: []const u8, needle: []const u8) ![]const u8 {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            for (try f.sent(handle)) |m| if (std.mem.indexOf(u8, m, needle) != null) return m;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        std.debug.print("not sent to {s}: {s}\n", .{ handle, needle });
        for (try f.sent(handle)) |m| std.debug.print("  sent: {s}\n", .{m});
        return error.TestTimedOut;
    }

    fn logText(f: *Fix) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(t.io, f.core.paths.log, f.a, .unlimited);
    }

    fn waitLog(f: *Fix, needle: []const u8) !void {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (std.mem.indexOf(u8, try f.logText(), needle) != null) return;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        std.debug.print("not in the log: {s}\n", .{needle});
        return error.TestTimedOut;
    }

    fn waitItems(f: *Fix, n: usize) !void {
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (f.core.itemsWaiting() == n) return;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        return error.TestTimedOut;
    }

    /// Waits until the bridge has read the database past its newest row.
    fn waitRead(f: *Fix) !void {
        var stop: std.atomic.Value(bool) = .init(false);
        const newest = try f.bridge.poller.newest(f.a, &stop);
        var waited: u32 = 0;
        while (waited < 10_000) : (waited += 20) {
            if (f.bridge.mark >= newest) {
                // and taken what it read
                t.io.sleep(.fromMilliseconds(150), .awake) catch {};
                return;
            }
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        return error.TestTimedOut;
    }
};

test "imessage_the_owners_message_runs_a_turn_and_the_reply_goes_back" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    // a message from before harness's first start: not read (no backlog)
    try f.init(.{ .backlog = true });
    defer f.deinit();
    try t.expectEqual(1, f.bridge.mark);
    try f.e.script(1, model.textReply("Two flats match."));
    try f.s.add(owner_phone, "find flats", .{});
    try t.expectEqualStrings("Two flats match.", try f.waitSent(owner_phone, "Two flats match."));
    try t.expect(std.mem.indexOf(u8, try f.e.request(1), "find flats") != null);
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        const e = f.core.convs.find("imessage").?;
        try t.expectEqual(conversations.Kind.imessage, e.channel);
        try t.expectEqual(chatOf(owner_phone), e.chat);
    }
    // the second of the owner's handles: a conversation of its own
    try f.e.script(2, model.textReply("Noted."));
    try f.s.add(owner_mail, "note this", .{ .body = true });
    _ = try f.waitSent(owner_mail, "Noted.");
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        try t.expectEqual(chatOf(owner_mail), f.core.convs.find("imessage-2").?.chat);
    }
    try t.expectEqual(2, f.e.server.modelRequests());
    for (1..3) |i| try t.expect(std.mem.indexOf(u8, try f.e.request(@intCast(i)), "from before") == null);
    // the words are where a Telegram message's are, not in the drop lines
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"imessage reading\"") != null);
}

test "imessage_sms_a_stranger_a_group_an_old_message_and_this_macs_own_get_no_reply" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.textReply("should not be asked"));
    try f.s.add(owner_phone, "an SMS", .{ .service = "SMS" });
    try f.s.add(stranger_phone, "hello, harness", .{});
    try f.s.add(stranger_phone, "/pair 12345678", .{});
    try f.s.add(owner_phone, "in a group", .{ .style = 43 });
    try f.s.add(owner_phone, "two hours old", .{ .ago_s = -2 * 3600 });
    try f.s.add(owner_phone, "an hour ahead", .{ .ago_s = 3600 });
    try f.s.add(own_account, "to myself", .{});
    try f.s.add(owner_phone, "a tapback", .{ .assoc = 2000 });
    // a member's handle that hasn't joined: dropped too, and not answered
    try f.s.add(member_phone, "add milk", .{});
    try f.waitRead();
    try f.waitLog("not a member who joined");
    try t.expectEqual(0, f.e.server.modelRequests());
    try t.expectEqual(0, try f.all());
    const log = try f.logText();
    try t.expect(std.mem.indexOf(u8, log, "\"why\":\"not iMessage\"") != null);
    try t.expectEqual(2, std.mem.count(u8, log, "\"from\":\"0199\",\"length\":12,\"why\":\"not an allowed handle\""));
    try t.expect(std.mem.indexOf(u8, log, "\"why\":\"a group chat\"") != null);
    try t.expectEqual(2, std.mem.count(u8, log, "\"why\":\"not sent within the last hour\""));
    try t.expect(std.mem.indexOf(u8, log, "\"why\":\"this Mac's own account\"") != null);
    for ([_][]const u8{ "an SMS", "hello, harness", "in a group", "two hours old", "to myself", "+15550100199" }) |w|
        try t.expect(std.mem.indexOf(u8, log, w) == null);
    // nobody was paired
    try t.expectEqual(null, f.core.owner);
}

test "imessage_a_number_answers_the_newest_open_question_or_the_one_with_its_code" {
    var labels = [_][]u8{ @constCast("Allow once"), @constCast("Deny") };
    var three = [_][]u8{ @constCast("Allow once"), @constCast("Allow 24 h"), @constCast("Deny") };
    const qs = [_]Bridge.Question{
        .{ .chat = 1, .msg = 10, .code = "AAA".*, .title = &.{}, .labels = &three, .data = &three },
        .{ .chat = 1, .msg = 11, .code = "BBB".*, .title = &.{}, .labels = &labels, .data = &labels },
        .{ .chat = 2, .msg = 12, .code = "CCC".*, .title = &.{}, .labels = &labels, .data = &labels },
        .{ .chat = 1, .msg = 13, .code = "DDD".*, .title = &.{}, .labels = &labels, .data = &labels, .open = false },
    };
    // two open in chat 1: a bare number answers the newest open one
    try t.expectEqual(1, Bridge.pick(&qs, 1, .{ .n = 2 }).?);
    // with a code: that one, also when it isn't the newest
    try t.expectEqual(0, Bridge.pick(&qs, 1, .{ .n = 3, .code = "AAA".* }).?);
    // a choice the newest hasn't: no answer (a message), not an older one's
    try t.expectEqual(null, Bridge.pick(&qs, 1, .{ .n = 3 }));
    // a code of another chat's, of a closed one, or of none
    try t.expectEqual(null, Bridge.pick(&qs, 1, .{ .n = 1, .code = "CCC".* }));
    try t.expectEqual(null, Bridge.pick(&qs, 1, .{ .n = 1, .code = "DDD".* }));
    try t.expectEqual(null, Bridge.pick(&qs, 1, .{ .n = 1, .code = "ZZZ".* }));
    // one open in chat 2; none in chat 3
    try t.expectEqual(2, Bridge.pick(&qs, 2, .{ .n = 1 }).?);
    try t.expectEqual(null, Bridge.pick(&qs, 3, .{ .n = 1 }));
}

test "imessage_a_question_is_answered_by_its_number" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.toolReply("tu_1", "shell", "{\"command\":\"echo im-one\"}"));
    try f.e.script(2, model.toolReply("tu_2", "shell", "{\"command\":\"echo im-two\"}"));
    try f.e.script(3, model.textReply("ran the first"));
    try f.e.script(4, model.textReply("did not run the second"));
    try f.e.script(5, model.textReply("a message, not an answer"));
    try f.e.script(6, model.textReply("seven is a message too"));
    // a question in each of the owner's two conversations
    try f.s.add(owner_phone, "run one", .{});
    const q1 = try f.waitSent(owner_phone, "echo im-one");
    try f.s.add(owner_mail, "run two", .{});
    const q2 = try f.waitSent(owner_mail, "echo im-two");
    try f.waitItems(2);
    try t.expectEqual(1, f.bridge.openQuestions(chatOf(owner_phone)));
    // numbered choices and a code
    try t.expect(std.mem.indexOf(u8, q1, "1 Allow once") != null);
    const deny = std.mem.indexOf(u8, q2, " Deny") orelse return error.TestUnexpectedResult;
    const deny_n = q2[deny - 1 .. deny];
    const at1 = std.mem.indexOf(u8, q1, "(code ").? + "(code ".len;
    const code1 = q1[at1..][0..code_len];
    const at2 = std.mem.indexOf(u8, q2, "(code ").? + "(code ".len;
    const code2 = q2[at2..][0..code_len];
    // "1" from the first handle: its own question's first choice, said
    try f.s.add(owner_phone, "1", .{});
    _ = try f.waitSent(owner_phone, "ran the first");
    try f.waitItems(1);
    try t.expect(std.mem.indexOf(u8, try f.e.request(3), "im-one") != null);
    _ = try f.waitSent(owner_phone, try std.fmt.allocPrint(f.a, "({s}): Allow once", .{code1}));
    // the second by its number and code: Deny
    try f.s.add(owner_mail, try std.fmt.allocPrint(f.a, "{s} {s}", .{ deny_n, code2 }), .{});
    _ = try f.waitSent(owner_mail, "did not run the second");
    try f.waitItems(0);
    try t.expect(std.mem.indexOf(u8, try f.e.request(4), "im-two") != null);
    try t.expectEqual(0, f.bridge.openQuestions(chatOf(owner_mail)));
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"via\":\"imessage\"") != null);
    // none open: a number, with the answered question's code or none, is a message
    try f.s.add(owner_phone, try std.fmt.allocPrint(f.a, "2 {s}", .{code1}), .{});
    _ = try f.waitSent(owner_phone, "a message, not an answer");
    try f.s.add(owner_phone, "7", .{});
    _ = try f.waitSent(owner_phone, "seven is a message too");
    try t.expectEqual(6, f.e.server.modelRequests());
}

test "imessage_a_number_answers_only_an_open_question_of_its_own_chat" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.toolReply("tu_1", "shell", "{\"command\":\"echo im-three\"}"));
    try f.e.script(2, model.textReply("a message in the other chat"));
    try f.e.script(3, model.textReply("did not run it"));
    try f.s.add(owner_phone, "run three", .{});
    _ = try f.waitSent(owner_phone, "echo im-three");
    try f.waitItems(1);
    // the other handle's "1": its own chat has no question
    try f.s.add(owner_mail, "1", .{});
    _ = try f.waitSent(owner_mail, "a message in the other chat");
    try t.expectEqual(1, f.core.itemsWaiting());
    try t.expectEqual(1, f.bridge.openQuestions(chatOf(owner_phone)));
    // a choice the question doesn't have: words, the approval's text
    // answer as in Telegram (the call is not made), not a choice
    try f.s.add(owner_phone, "9", .{});
    _ = try f.waitSent(owner_phone, "did not run it");
    try f.waitItems(0);
    try t.expectEqual(0, f.bridge.openQuestions(chatOf(owner_phone)));
    for (try f.sent(owner_phone)) |m| try t.expect(std.mem.indexOf(u8, m, "Answering") == null);
    try t.expect(std.mem.indexOf(u8, try f.e.request(3), "echo im-three") != null);
    // answered from iMessage, as the log says
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"via\":\"imessage\"") != null);
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"via\":\"telegram\"") == null);
}

test "imessage_a_message_not_yet_in_a_chat_waits_for_it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.textReply("Two flats match."));
    // read between the two writes: the message is there, its chat isn't yet
    try f.s.add(owner_phone, "find flats", .{ .unlinked = true });
    t.io.sleep(.fromMilliseconds(400), .awake) catch {};
    try t.expectEqual(0, f.e.server.modelRequests());
    try f.s.link(owner_phone, .{});
    _ = try f.waitSent(owner_phone, "Two flats match.");
    // one that turns out to be a group's is not taken
    try f.s.add(owner_phone, "in the group", .{ .style = 43, .unlinked = true });
    t.io.sleep(.fromMilliseconds(400), .awake) catch {};
    try t.expect(std.mem.indexOf(u8, try f.logText(), "a group chat") == null);
    try f.s.link(owner_phone, .{ .style = 43 });
    try f.waitLog("a group chat");
    try t.expectEqual(1, f.e.server.modelRequests());
}

test "imessage_a_message_in_no_chat_holds_the_next_ones_only_for_a_while" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.textReply("Two flats match."));
    try f.e.script(2, model.textReply("Still two."));
    // a stranger's, in no chat, holds nobody up
    try f.s.add("+15550100199", "hello", .{ .unlinked = true });
    try f.s.add(owner_phone, "find flats", .{});
    _ = try f.waitSent(owner_phone, "Two flats match.");
    try t.expect(std.mem.indexOf(u8, try f.logText(), "in no chat") != null);
    // the owner's holds what came after it, in order, until its time is up
    f.bridge.place_wait = 1500;
    try f.s.add(owner_phone, "never in a chat", .{ .unlinked = true });
    try f.s.add(owner_phone, "and now", .{});
    t.io.sleep(.fromMilliseconds(500), .awake) catch {};
    try t.expectEqual(1, f.e.server.modelRequests());
    _ = try f.waitSent(owner_phone, "Still two.");
    try t.expectEqual(2, f.e.server.modelRequests());
    try t.expectEqual(2, std.mem.count(u8, try f.logText(), "\"why\":\"in no chat\""));
}

test "imessage_a_message_taken_before_a_restart_is_not_taken_again" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.textReply("Two flats match."));
    try f.s.add(owner_phone, "find flats", .{});
    _ = try f.waitSent(owner_phone, "Two flats match.");
    const mark = f.bridge.mark;
    try f.restart();
    try t.expectEqual(mark, f.bridge.mark);
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(1, f.e.server.modelRequests());
    // and one written while harness was down is read
    try f.e.script(2, model.textReply("Back."));
    try f.s.add(owner_phone, "are you there", .{});
    _ = try f.waitSent(owner_phone, "Back.");
}

test "imessage_an_attachment_is_said_unread_and_the_words_are_taken" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.e.script(1, model.textReply("Nice view."));
    try f.s.add(owner_phone, "\u{FFFC}look at this", .{ .attached = true });
    _ = try f.waitSent(owner_phone, "harness doesn't read iMessage attachments yet");
    _ = try f.waitSent(owner_phone, "Nice view.");
    const req = try f.e.request(1);
    try t.expect(std.mem.indexOf(u8, req, "look at this") != null);
}

test "imessage_messages_refusing_harness_turns_it_off_and_is_said" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{ .refuse = true });
    defer f.deinit();
    try f.e.script(1, model.textReply("You will not see this."));
    try f.s.add(owner_phone, "hi", .{});
    try f.waitLog("\"event\":\"imessage not sent\",\"why\":\"MayNotControlMessages\"");
    // tried once (Automation is not given by trying again), kept for doctor;
    // the file is written just after the log line this waited for
    var st: []const u8 = "";
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 20) {
        st = Io.Dir.cwd().readFileAlloc(t.io, f.bridge.automation_path, f.a, .unlimited) catch "";
        if (st.len > 0) break;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try t.expectEqualStrings("refused\n", st);
    try t.expect(f.bridge.refused.load(.acquire));
    try t.expectEqual(1, std.mem.count(u8, try f.e.tmp.dir.readFileAlloc(t.io, "refused.count", f.a, .unlimited), "x"));
    // nothing more is read or sent
    try t.expectError(error.MayNotControlMessages, f.bridge.queueText(owner_phone, "anything"));
    const mark = f.bridge.mark;
    try f.s.add(owner_phone, "still there?", .{});
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(mark, f.bridge.mark);
}

test "imessage_a_failed_send_is_tried_once_more_and_the_next_turn_goes_on" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(.{});
    defer f.deinit();
    // an osascript that fails its first call, then works
    const flaky = try std.fs.path.join(f.a, &.{ f.e.dir, "osascript-flaky" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = flaky, .data = try std.fmt.allocPrint(f.a, "#!/bin/sh\nif [ ! -e \"{s}/failed-once\" ]; then : >\"{s}/failed-once\"; echo 'Messages got an error' >&2; exit 1; fi\nexec \"{s}\" \"$@\"\n", .{ f.e.dir, f.e.dir, f.osascript }) });
    try runnable(flaky);
    f.bridge.sender.osascript = flaky;
    try f.e.script(1, model.textReply("First reply."));
    try f.e.script(2, model.textReply("Second reply."));
    try f.s.add(owner_phone, "one", .{});
    _ = try f.waitSent(owner_phone, "First reply.");
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"imessage not sent\",\"why\":\"MessagesRefused\",\"attempt\":1") != null);
    try f.s.add(owner_phone, "two", .{});
    _ = try f.waitSent(owner_phone, "Second reply.");
    try t.expectEqual(2, (try f.sent(owner_phone)).len);
}

test "imessage_a_member_joins_with_a_code_and_a_moved_handle_keeps_no_old_conversation" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var f: Fix = undefined;
    var buf: [1024]u8 = undefined;
    // the stranger's handle had a member's conversation; the member's
    // handle an owner's
    const convs = try std.fmt.bufPrint(&buf,
        \\{{"name":"cleo","channel":"imessage","chat":{d},"thread":0,"audience":"shared","private":false,"created":"2026-12-01T09:00:00Z"}}
        \\{{"name":"imessage-old","channel":"imessage","chat":{d},"thread":0,"audience":"own","private":false,"created":"2026-12-01T09:00:00Z"}}
        \\
    , .{ chatOf(stranger_phone), chatOf(member_phone) });
    try f.init(.{ .convs = convs });
    defer f.deinit();
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        try t.expect(f.core.convs.find("cleo") == null);
        try t.expect(f.core.convs.find("imessage-old") == null);
    }
    try t.expect(std.mem.indexOf(u8, try f.logText(), "\"event\":\"conversation removed\",\"name\":\"cleo\"") != null);
    // the owner asks for a code over iMessage
    try f.s.add(owner_phone, "/member add anna", .{});
    const said = try f.waitSent(owner_phone, "Code for anna: ");
    const at = std.mem.indexOf(u8, said, "Code for anna: ").? + "Code for anna: ".len;
    const code = said[at..][0..8];
    try f.s.add(member_phone, try std.fmt.allocPrint(f.a, "/join {s}", .{code}), .{});
    _ = try f.waitSent(member_phone, "Hi Anna, you're in.");
    {
        f.core.convs.mutex.lockUncancelable(t.io);
        defer f.core.convs.mutex.unlock(t.io);
        const e = f.core.convs.find("anna") orelse return error.TestUnexpectedResult;
        try t.expectEqual(conversations.Kind.imessage, e.channel);
        try t.expectEqual(conversations.Audience.shared, e.audience);
        try t.expectEqual(chatOf(member_phone), e.chat);
    }
    try f.e.script(1, model.textReply("Milk is on the list."));
    try f.s.add(member_phone, "add milk", .{});
    _ = try f.waitSent(member_phone, "Milk is on the list.");
}

test "imessage_a_handle_that_is_this_macs_own_account_is_refused_at_start" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try std.fs.path.join(a, &.{ e.dir, "home" });
    try core_mod.initHome(t.io, a, home);
    const p = try core_mod.Paths.init(a, home);
    var s = try StandIn.init(a, e.dir);
    try s.add(owner_phone, "hi", .{});
    const url = try e.url();
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.config, .data = try std.fmt.allocPrint(a, "[model]\nurl = {s}\n[imessage]\non = yes\nowner = {s}, {s}\ndb = {s}\n", .{ url, owner_phone, own_account, s.db }) });
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests" });
    defer c.close();
    try t.expectError(error.HandleIsThisMac, Bridge.init(t.allocator, t.io, c, .{ .osascript = try osascriptStandIn(a, e.dir, false) }));
    // and the real programs and database are never what a test reaches
    try t.expectError(error.RealMessagesInTest, Bridge.init(t.allocator, t.io, c, .{}));
}

test "imessage_doctor_says_which_permission_is_missing" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const doctor = @import("doctor.zig");
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try std.fs.path.join(a, &.{ e.dir, "home" });
    try core_mod.initHome(t.io, a, home);
    const p = try core_mod.Paths.init(a, home);
    const s = try StandIn.init(a, e.dir);
    const env: doctor.Env = .{ .gpa = t.allocator, .io = t.io, .home = home, .store = .{ .dir = try std.fs.path.join(a, &.{ e.dir, "secrets" }) }, .now_s = util.nowSeconds(t.io), .home_var = e.dir };
    // off: no line
    try t.expectEqual(null, try doctor.imessageLine(a, env, try config.parse(a, "[imessage]\nowner = +15550100101\n"), p));
    const cfg = try config.parse(a, try std.fmt.allocPrint(a, "[imessage]\non = yes\nowner = +15550100101\ndb = {s}\n", .{s.db}));
    const fresh = (try doctor.imessageLine(a, env, cfg, p)).?;
    try t.expect(fresh.ok);
    try t.expect(std.mem.indexOf(u8, fresh.text, "known at the first reply") != null);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ p.state, "imessage-automation" }), .data = "refused\n" });
    const refused = (try doctor.imessageLine(a, env, cfg, p)).?;
    try t.expect(!refused.ok);
    try t.expect(std.mem.indexOf(u8, refused.text, "Privacy & Security, Automation") != null);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ p.state, "imessage-automation" }), .data = "ok\n" });
    try t.expect((try doctor.imessageLine(a, env, cfg, p)).?.ok);
    // no database there; `~/` is the home folder
    const none = (try doctor.imessageLine(a, env, try config.parse(a, "[imessage]\non = yes\nowner = +15550100101\ndb = ~/none/chat.db\n"), p)).?;
    try t.expect(!none.ok);
    try t.expect(std.mem.indexOf(u8, none.text, try std.fmt.allocPrint(a, "no Messages database at {s}/none/chat.db", .{e.dir})) != null);
}
