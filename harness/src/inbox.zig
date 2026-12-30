//! The inbox: what waits for the owner — approvals, the agent's questions
//! and drafts, calls an unattended run skipped, posts that did not get
//! through, and the kinds other parts add. Kept in `state/inbox`: a first
//! line with the next id and the day of the last reminder, then one item a
//! line (format v1, then the fields kept in the file only), written whole
//! (a temporary file, then a rename) on every change, before anyone acts on
//! it; open items and those closed in the last 7 days, at most 500.
//! Transport-free: the core shows items and takes their answers; this
//! file says what an item is and how it reads.
const std = @import("std");
const apps_mod = @import("apps.zig");
const askshow = @import("askshow.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const zones = @import("zones.zig");
const Io = std.Io;

pub const max_title = 200;
/// Today's question limit: a longer call is refused before it is asked.
pub const max_body = 12 * 1024;
/// Messages an item's buttons are in at once (the first and Show's).
pub const max_shown = 4;
/// Closed items are kept this long.
pub const keep_s: i64 = 7 * 86400;
pub const max_kept = 500;
/// Open items other than runs' at once; past it the oldest skipped expire.
pub const max_open_other = 200;
/// Telegram's limit for one message, in bytes.
pub const message_max = 4096;
/// What a message keeps free for the outcome added when its item closes.
const outcome_room = 160;

pub const Status = enum { open, answered, expired, void, withdrawn, done };
/// What a text answer is (`text` in v1).
pub const TextKind = enum { none, answer, draft, reason };
/// `fallback`: an urgent routine's question nobody was on, answered by
/// harness with its yes (its safe call). `whatsapp`: a button of one of
/// the owner's WhatsApp numbers. `imessage`: a choice's number sent from
/// one of the owner's iMessage handles. `phone`: said or keyed by the
/// owner on a call harness placed to their own number.
pub const Via = enum { telegram, terminal, bar, harness, fallback, acp, whatsapp, imessage, phone };

pub const Choice = struct { key: []const u8, label: []const u8 };

/// How an item closed: the key chosen (null when harness closed it), the
/// owner's words or harness's reason, when, and from where.
pub const Answer = struct { key: ?[]const u8 = null, text: ?[]const u8 = null, at: i64, via: Via };

/// A message with the item's buttons.
pub const Shown = struct {
    chat: i64,
    thread: i64,
    message: i64,
    /// main's one-line pointer to an item shown in its topic: edited with
    /// that line and the outcome when it closes.
    short: bool = false,
};

/// When harness sends a post again by itself: at a time on the owner's
/// clock ("14:07"), or, that time being over, as soon as it looks.
pub const Again = union(enum) {
    at: [5]u8,
    now,

    /// "again at 14:07", "again now".
    pub fn words(x: Again, a: std.mem.Allocator) ![]const u8 {
        return switch (x) {
            .at => |c| std.fmt.allocPrint(a, "again at {s}", .{&c}),
            .now => "again now",
        };
    }
};

/// Why a post did not get through either when it was sent again.
pub const Still = union(enum) {
    /// Not sent again yet, or not at the owner's word.
    none,
    /// Its channel answers with an error.
    answers,
    unreached,
    /// For a reason harness has no words for.
    unsent,
    /// It asked to wait. (For how long isn't said: that is over by and by,
    /// and the words stay.)
    wait,
    off,
    unpaired,
    /// Nothing to send it through.
    no_channel,

    /// "Still not delivered to Telegram: it answers with an error; harness
    /// sends it again at 14:07."; `to`: its channel's name, "" for none;
    /// `part`: its first messages arrived; `again`: when harness tries again
    /// by itself, null when it doesn't. "": nothing to say.
    pub fn words(s: Still, a: std.mem.Allocator, to: []const u8, part: bool, again: ?Again) ![]const u8 {
        const head = if (part) "The rest is still not delivered" else "Still not delivered";
        const it = if (to.len > 0) to else "it";
        const at = if (to.len > 0) try std.fmt.allocPrint(a, " to {s}", .{to}) else "";
        const next = if (again) |x| try std.fmt.allocPrint(a, "; harness sends it {s}", .{try x.words(a)}) else "";
        return switch (s) {
            .none => "",
            .answers => std.fmt.allocPrint(a, "{s}{s}: it answers with an error{s}.", .{ head, at, next }),
            .unreached => std.fmt.allocPrint(a, "{s}{s}: it can't be reached{s}.", .{ head, at, next }),
            .unsent => std.fmt.allocPrint(a, "{s}{s}: it was not sent{s}.", .{ head, at, next }),
            .wait => std.fmt.allocPrint(a, "{s}{s}: it asked to wait{s}.", .{ head, at, next }),
            .off => std.fmt.allocPrint(a, "{s}: {s} is off{s}.", .{ head, it, next }),
            .unpaired => std.fmt.allocPrint(a, "{s}: {s} is not paired yet{s}.", .{ head, it, next }),
            .no_channel => std.fmt.allocPrint(a, "{s}: nothing to send it through{s}.", .{ head, next }),
        };
    }
};

/// A delivery's post, to be sent again as it was.
pub const Post = struct {
    conversation: []const u8,
    text: []const u8,
    /// How much of `text` (with what stands in front of it) the agent
    /// wrote: the rest is harness's own lines. 0: all of it.
    own: usize = 0,
    /// What of it did not arrive, when its channel has the messages before
    /// that: sent again alone. "": all of it.
    rest: []const u8 = "",
    /// A brief's links: seen once it is delivered.
    links: []const []const u8 = &.{},
    /// The brief or task whose message it is ("task:NAME"); "": none.
    of: []const u8 = "",
    /// What the scheduler's `ran` gets for `of` once it is delivered.
    ran: i64 = 0,
    tries: u32 = 0,
    /// When harness sends it again; 0: it does not (the owner decides).
    next: i64 = 0,
    /// Why it did not get through after "Send again" (in memory only).
    still: Still = .none,
};

/// The grant "Allow for this task" writes: the tool (`shell@host` for a
/// command), the key the gate matches, who it covers.
pub const Grant = struct { tool: []const u8, key: []const u8, who: []const u8 };

/// A text kept only as its size and keyed hash (a private run's, once its
/// item closed), as the log keeps private fields.
pub const Mark = struct { bytes: usize, hmac: ?[64]u8 = null };

/// The texts of an item that are gone: a private one's all, with its title;
/// of a question that asks for a secret the answer alone.
pub const Hidden = struct { title: ?Mark = null, body: ?Mark = null, draft: ?Mark = null, answer: ?Mark = null, post: ?Mark = null };

/// A press of an item's buttons that came before the channel said which
/// message they are in.
pub const Early = struct {
    message: i64,
    buf: [16]u8 = undefined,
    len: u8 = 0,

    pub fn key(e: *const Early) []const u8 {
        return e.buf[0..e.len];
    }
};

/// What a question that asks for a secret says (`Item.asksSecret`): whole
/// words, small or capital letters, with or without accents and an "s" at
/// the end (`bareAt` gives both sides' letters).
const secret_words = [_][]const u8{
    "password",      "passwd",      "passphrase",     "passcode",    "code",
    "pin",           "tan",         "puk",            "otp",         "2fa",
    "cvv",           "cvc",         "token",          "secret",      "credential",
    "authenticator", "api key",     "api-key",        "apikey",      "access key",
    "private key",   "secret key",  "licence key",    "license key", "recovery key",
    "wi-fi key",     "wifi key",    "network key",    "seed phrase", "recovery phrase",
    "login detail",  "card number", "account number", "iban",        "social security",
};

/// The same in German, French, Spanish, Slovene and Polish, without their
/// accents, a comma after each but the last.
const secret_words_abroad =
    "wlan-schlussel,wlan-schluessel,wlan-key,authentifikator,sozialversicherung,sozialversicherungsnummer," ++
    "mot de passe,cle wi-fi,cle wifi,cle du wi-fi,cle du wifi,authentificateur,securite sociale," ++
    "contrasena,codigo,clave,autenticador,seguridad social," ++
    "geslo,gesla,koda,kodo,kljuc wi-fi,kljuc za wi-fi,avtentikator,emso," ++
    "haslo,hasla,kod,kodu,klucz wi-fi,klucz do wi-fi,uwierzytelniajaca,pesel";

/// German puts words together: these count inside a longer one too
/// ("Routerpasswort", "Bankzugangsdaten").
const secret_parts =
    "passwort,passworter,passwoerter,kennwort,kennworter,kennwoerter,einmalcode,aktivierungscode," ++
    "freischaltcode,bestatigungscode,bestaetigungscode,sicherheitscode,zugangscode,zugangsdaten,geheimzahl";

/// Whether `text` asks for a secret, going by its words.
fn saysSecret(text: []const u8) bool {
    for (secret_words) |w| if (says(text, w)) return true;
    var abroad = std.mem.splitScalar(u8, secret_words_abroad, ',');
    while (abroad.next()) |w| if (says(text, w)) return true;
    var parts = std.mem.splitScalar(u8, secret_parts, ',');
    while (parts.next()) |w| {
        for (0..text.len) |i| if (wordAt(text, i, w) != null) return true;
    }
    return false;
}

/// One character of a text as the lists above write it: a small letter
/// without its accent, "-" and " " also for their kinds that don't break.
const Bare = struct {
    ch: u8,
    len: usize,
    /// Any other character that isn't ASCII.
    const other = 0x80;
    /// An accent that follows its letter as a character of its own.
    const mark = 0x81;
};

/// The letters from U+00C0 and from U+0100 on without their accents; "?":
/// none of a to z.
const latin_1 = "aaaaaa?ceeeeiiii?nooooo?ouuuuy??";
const latin_a = "aaaaaaccccccccddddeeeeeeeeeegggggggghhhhiiiiiiiiii??jjkkkllllllllllnnnnnnnnnoooooo??rrrrrrssssssssttttttuuuuuuuuuuuuwwyyyzzzzzzs";

fn bareAt(text: []const u8, i: usize) Bare {
    const c = text[i];
    if (c < 0x80) return .{ .ch = std.ascii.toLower(c), .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
    if (i + len > text.len) return .{ .ch = Bare.other, .len = 1 };
    const next = if (len > 1) text[i + 1] & 0x3f else 0;
    const ch: u8 = switch (c) {
        0xc3 => if (text[i + 1] == 0xbf) 'y' else latin_1[next & 0x1f],
        0xc4 => latin_a[next],
        0xc5 => latin_a[64 + @as(usize, next)],
        0xcc => Bare.mark,
        0xcd => if (next < 0x30) Bare.mark else Bare.other,
        0xc2 => if (next == 0x20) ' ' else Bare.other,
        0xe2 => switch (std.mem.readInt(u16, text[i + 1 ..][0..2], .big)) {
            0x8090...0x8093 => '-',
            0x80af => ' ',
            else => Bare.other,
        },
        else => Bare.other,
    };
    return .{ .ch = if (ch == '?') Bare.other else ch, .len = len };
}

/// Where `word` ends if it stands at `i` of `text`, accents after its last
/// letter included.
fn wordAt(text: []const u8, i: usize, word: []const u8) ?usize {
    var at = i;
    for (word, 0..) |w, n| {
        if (n > 0) at = pastMarks(text, at);
        if (at >= text.len) return null;
        const p = bareAt(text, at);
        if (p.ch != w) return null;
        at += p.len;
    }
    return pastMarks(text, at);
}

fn pastMarks(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len) {
        const p = bareAt(text, at);
        if (p.ch != Bare.mark) break;
        at += p.len;
    }
    return at;
}

/// Whether `text` has `word` standing by itself (see `secret_words`).
fn says(text: []const u8, word: []const u8) bool {
    for (0..text.len) |i| {
        var end = wordAt(text, i, word) orelse continue;
        if (i > 0) {
            // (back to where the letter before it begins)
            var b = i - 1;
            while (b > 0 and (text[b] & 0xc0 == 0x80 or bareAt(text, b).ch == Bare.mark)) b -= 1;
            if (letterAt(text, b)) continue;
            // (a QR code is a picture)
            if (i >= 3 and std.mem.eql(u8, word, "code") and std.ascii.eqlIgnoreCase(text[i - 3 .. i - 1], "qr") and (text[i - 1] == '-' or text[i - 1] == ' ')) continue;
        }
        if (end < text.len and std.ascii.toLower(text[end]) == 's') end += 1;
        if (end == text.len or !letterAt(text, end)) return true;
    }
    return false;
}

/// Whether the character that begins at `i` is a letter or a digit: no
/// punctuation of Unicode's is (quotes, dashes, "…", a no-break space,
/// guillemets, "¿"), nor a symbol or an emoji.
fn letterAt(text: []const u8, i: usize) bool {
    const next: u8 = if (i + 1 < text.len) text[i + 1] else 0;
    return switch (text[i]) {
        0...0x7f => |ch| std.ascii.isAlphanumeric(ch),
        // U+0080 to U+00BF
        0xc2 => false,
        // U+2000 to U+2BFF
        0xe2 => next >= 0xb0,
        // U+3000 to U+303F
        0xe3 => next != 0x80,
        0xf0 => next != 0x9f,
        else => true,
    };
}

pub const Item = struct {
    /// Holds its texts; an item is freed whole.
    arena: std.heap.ArenaAllocator,
    id: u64,
    kind: []const u8,
    status: Status = .open,
    created: i64,
    /// When it closes unanswered; 0: never.
    expires: i64 = 0,
    by: []const u8 = "owner",
    /// Its run was started by hand: a page says the owner started it.
    by_hand: bool = false,
    agent: ?[]const u8 = null,
    rid: ?u64 = null,
    run: ?[]const u8 = null,
    conversation: []const u8 = "main",
    /// `run` (void at a restart), `harness`, or a workflow step's label.
    waiter: []const u8 = "harness",
    app: ?[]const u8 = null,
    title: []const u8 = "",
    body: []const u8 = "",
    choices: []const Choice = &.{},
    text: TextKind = .none,
    draft: ?[]const u8 = null,
    /// How often the same thing came up.
    count: u32 = 1,
    answer: ?Answer = null,
    /// From an urgent post, trigger or workflow (`"urgent":true` only
    /// when set).
    urgent: bool = false,
    /// A save of an app: the id of the copy it is about, whose review
    /// page a page links to while the item is open (`"review"` only when
    /// set).
    review: ?[]const u8 = null,

    // kept in the file only

    /// The lines of the body on what "Allow 24 h" and "Always" would add
    /// (`"adds"` only when set): a closed item is shown without them.
    adds: ?[]const u8 = null,

    /// Random per item: a button answers only its own item.
    token: [16]u8,
    shown: std.ArrayList(Shown) = .empty,
    post: ?Post = null,
    grant: ?Grant = null,
    /// A skipped call's key: one item per task (trigger, workflow) and call.
    skip: ?[]const u8 = null,
    /// Its run or conversation was private.
    private: bool = false,
    /// Its texts as marks, once a private item closed; of a secret's
    /// question the answer, once who asked has read it.
    hidden: ?Hidden = null,

    // in memory only

    /// Its buttons are being sent: a press now is checked once they are.
    showing: bool = false,
    early: ?Early = null,
    /// An answer is being acted on (a grant written, a post sent).
    settling: bool = false,
    /// Its conversation's own turn waits on it, or a helper of that: the
    /// messages there wait too.
    turn: bool = false,

    /// Its post is on its way again, asked for on the desk: it needs nobody
    /// meanwhile (`settling` too).
    sending: bool = false,

    pub fn offers(it: *const Item, key: []const u8) bool {
        for (it.choices) |ch| if (std.mem.eql(u8, ch.key, key)) return true;
        return false;
    }

    /// The key a text answer takes: an approval's reason denies it, a
    /// question's words answer it, a draft's replace it.
    pub fn textKey(it: *const Item) ?[]const u8 {
        return switch (it.text) {
            .none => null,
            .reason => "deny",
            .answer => "text",
            .draft => "use",
        };
    }

    /// Whether it is answered in words alone (a question with no button).
    pub fn inWordsOnly(it: *const Item) bool {
        return it.text == .answer and it.choices.len == 0;
    }

    /// Whether it asks for a password, a token, a code or the like, going by
    /// its words: only its own field takes that, never the desk's message
    /// field (what is typed there stands in the conversation). One word too
    /// many here only sends the owner to the field. Harness's own setup
    /// question is known by its title: what is under it says that a token
    /// isn't asked for here.
    pub fn asksSecret(it: *const Item) bool {
        if (it.text != .answer) return false;
        const own = std.mem.eql(u8, it.kind, "setup");
        return saysSecret(it.title) or (!own and saysSecret(it.body));
    }

    /// The size of an answer in words to a question that asks for a secret,
    /// until who asked has read it (`Box.hide`): the words are in no file
    /// and on no page. Null: none.
    fn secretBytes(it: *const Item) ?usize {
        const an = it.answer orelse return null;
        const x = an.text orelse return null;
        // (harness's reason for closing one is no secret)
        return if (it.status == .answered and it.asksSecret()) x.len else null;
    }

    /// Whether its title is gone (a private item closed).
    pub fn titleGone(it: *const Item) bool {
        return if (it.hidden) |h| h.title != null else false;
    }

    /// A run waits on it (it is void at a restart).
    pub fn isRun(it: *const Item) bool {
        return std.mem.eql(u8, it.waiter, "run");
    }

    pub fn choiceLabel(it: *const Item, key: []const u8) ?[]const u8 {
        for (it.choices) |ch| if (std.mem.eql(u8, ch.key, key)) return ch.label;
        return null;
    }

    fn destroy(it: *Item, gpa: std.mem.Allocator) void {
        it.arena.deinit();
        gpa.destroy(it);
    }
};

/// An item to make (`Box.add` copies what it holds).
pub const New = struct {
    kind: []const u8,
    by: []const u8 = "owner",
    /// Its run was started by hand: a page says the owner started it.
    by_hand: bool = false,
    agent: ?[]const u8 = null,
    rid: ?u64 = null,
    run: ?[]const u8 = null,
    conversation: []const u8 = "main",
    waiter: []const u8 = "harness",
    /// The app that shows it (gap 8); null: none.
    app: ?[]const u8 = null,
    title: []const u8,
    body: []const u8,
    choices: []const Choice = &.{},
    text: TextKind = .none,
    draft: ?[]const u8 = null,
    expires: i64 = 0,
    post: ?Post = null,
    grant: ?Grant = null,
    skip: ?[]const u8 = null,
    private: bool = false,
    /// From an urgent post, trigger or workflow: the desk shows it first.
    urgent: bool = false,
    /// The copy of an app the question is about (`Item.review`).
    review: ?[]const u8 = null,
    /// The body's lines on what its buttons would add (`Item.adds`).
    adds: ?[]const u8 = null,
};

/// The items, and `state/inbox`. Callers hold `mutex` for every call but
/// `init`, `load` (before others can reach it) and `deinit`.
pub const Box = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    mutex: Io.Mutex = .init,
    items: std.ArrayList(*Item) = .empty,
    next: u64 = 1,
    /// The local day the reminder last went out.
    reminded: i64 = 0,
    /// A text went (`hide`) that the file may still have; `save` clears it.
    hid: bool = false,
    /// The instance's key for private texts' hashes (the log's).
    key: ?[32]u8 = null,
    /// `state/approvals`, deleted once `state/inbox` holds the numbers.
    retire: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator, io: Io, path: []const u8) Box {
        return .{ .gpa = gpa, .io = io, .path = path };
    }

    pub fn deinit(b: *Box) void {
        for (b.items.items) |it| it.destroy(b.gpa);
        b.items.deinit(b.gpa);
    }

    /// Reads `state/inbox`; a line that does not read is left out. With no
    /// such file, the first id follows the number in `approvals` ("" for
    /// none), which goes once `state/inbox` is written.
    pub fn load(b: *Box, approvals: []const u8) !void {
        const text = Io.Dir.cwd().readFileAlloc(b.io, b.path, b.gpa, .limited(64 << 20)) catch |e| switch (e) {
            error.FileNotFound => {
                if (approvals.len == 0) return;
                var buf: [32]u8 = undefined;
                const got = Io.Dir.cwd().readFile(b.io, approvals, &buf) catch return;
                const n = std.fmt.parseInt(u64, std.mem.trim(u8, got, " \r\n"), 10) catch return;
                b.next = @max(b.next, n + 1);
                b.retire = approvals;
                return;
            },
            else => return e,
        };
        defer b.gpa.free(text);
        var scratch: std.heap.ArenaAllocator = .init(b.gpa);
        defer scratch.deinit();
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            _ = scratch.reset(.retain_capacity);
            const v = jv.parse(scratch.allocator(), line) orelse continue;
            if (jv.get(v, "v") == null) {
                // the first line: the numbers
                if (jv.int(jv.get(v, "next"))) |n| if (n > 0) {
                    b.next = @max(b.next, @as(u64, @intCast(n)));
                };
                if (jv.int(jv.get(v, "reminded"))) |d| b.reminded = d;
                continue;
            }
            const it = parseItem(b.gpa, v) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            if (b.find(it.id) != null) {
                it.destroy(b.gpa);
                continue;
            }
            b.items.append(b.gpa, it) catch |e| {
                it.destroy(b.gpa);
                return e;
            };
            b.next = @max(b.next, it.id + 1);
            // closed before its texts could go (a crash): they go now
            b.hide(it);
        }
    }

    /// Writes every kept item to a new file that then replaces the old one,
    /// after dropping closed items past 7 days and, past 500, the oldest
    /// closed. A closed private item's texts never reach the file, though
    /// memory has them until its waiter read them; only a workflow's do,
    /// which it reads there after a crash.
    pub fn save(b: *Box, now_s: i64) !void {
        b.prune(now_s);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(b.gpa);
        try out.print(b.gpa, "{{\"next\":{d},\"reminded\":{d}}}\n", .{ b.next, b.reminded });
        for (b.items.items) |it| {
            var kept = it.*;
            if (!std.mem.startsWith(u8, it.waiter, "workflow ")) b.hide(&kept);
            try render(&out, b.gpa, &kept, .file);
            try out.append(b.gpa, '\n');
        }
        // whole or not at all, even while another program holds it open
        try util.writeReplace(b.io, b.path, out.items);
        b.hid = false;
        const cwd = Io.Dir.cwd();
        if (b.retire.len > 0) {
            cwd.deleteFile(b.io, b.retire) catch {};
            b.retire = "";
        }
    }

    fn prune(b: *Box, now_s: i64) void {
        var i: usize = 0;
        while (i < b.items.items.len) {
            const it = b.items.items[i];
            if (it.status != .open and closedAt(it) + keep_s <= now_s) {
                _ = b.items.orderedRemove(i);
                it.destroy(b.gpa);
            } else i += 1;
        }
        while (b.items.items.len > max_kept) {
            var oldest: ?usize = null;
            for (b.items.items, 0..) |it, j| {
                if (it.status == .open) continue;
                if (oldest == null or closedAt(it) < closedAt(b.items.items[oldest.?])) oldest = j;
            }
            const j = oldest orelse break;
            b.items.orderedRemove(j).destroy(b.gpa);
        }
    }

    /// A new item with the next id, its texts copied (title and body cut
    /// to their limits).
    pub fn add(b: *Box, n: New, now_s: i64, token: [16]u8) !*Item {
        const it = try b.gpa.create(Item);
        it.* = .{ .arena = .init(b.gpa), .id = b.next, .kind = "", .created = now_s, .token = token };
        errdefer it.destroy(b.gpa);
        const a = it.arena.allocator();
        it.kind = try a.dupe(u8, n.kind);
        it.expires = n.expires;
        it.by = try a.dupe(u8, n.by);
        it.by_hand = n.by_hand;
        it.agent = try dupeOpt(a, n.agent);
        it.rid = n.rid;
        it.run = try dupeOpt(a, n.run);
        it.conversation = try a.dupe(u8, n.conversation);
        it.waiter = try a.dupe(u8, n.waiter);
        it.app = try dupeOpt(a, n.app);
        it.title = try a.dupe(u8, util.cut(n.title, max_title));
        it.body = try a.dupe(u8, util.cut(n.body, max_body));
        const choices = try a.alloc(Choice, n.choices.len);
        for (n.choices, choices) |c, *d| d.* = .{ .key = try a.dupe(u8, c.key), .label = try a.dupe(u8, c.label) };
        it.choices = choices;
        it.text = n.text;
        it.draft = try dupeOpt(a, n.draft);
        if (n.post) |p| it.post = try copyPost(a, p);
        if (n.grant) |g| it.grant = .{ .tool = try a.dupe(u8, g.tool), .key = try a.dupe(u8, g.key), .who = try a.dupe(u8, g.who) };
        it.skip = try dupeOpt(a, n.skip);
        it.private = n.private;
        it.urgent = n.urgent;
        it.review = try dupeOpt(a, n.review);
        it.adds = try dupeOpt(a, n.adds);
        try b.items.append(b.gpa, it);
        b.next += 1;
        return it;
    }

    pub fn find(b: *const Box, id: u64) ?*Item {
        for (b.items.items) |it| if (it.id == id) return it;
        return null;
    }

    /// Open items a run waits on.
    pub fn runOpen(b: *const Box) usize {
        var n: usize = 0;
        for (b.items.items) |it| if (it.status == .open and it.isRun()) {
            n += 1;
        };
        return n;
    }

    /// Open items of other waiters.
    pub fn otherOpen(b: *const Box) usize {
        var n: usize = 0;
        for (b.items.items) |it| if (it.status == .open and !it.isRun()) {
            n += 1;
        };
        return n;
    }

    /// Closes `it`. A private item's texts go at once when harness waits on
    /// it; a run or workflow reads its answer first, then calls `hide`.
    pub fn close(b: *Box, it: *Item, status: Status, ans: Answer) void {
        const a = it.arena.allocator();
        it.status = status;
        it.answer = .{
            .key = dupeOpt(a, ans.key) catch null,
            .text = dupeOpt(a, ans.text) catch null,
            .at = ans.at,
            .via = ans.via,
        };
        it.settling = false;
        it.sending = false;
        it.showing = false;
        it.early = null;
        if (std.mem.eql(u8, it.waiter, "harness")) b.hide(it);
    }

    /// A closed private item keeps only the size and keyed hash of its
    /// texts; the answer to a question that asks for a secret goes in any,
    /// its hash too (a short code is found by trying).
    pub fn hide(b: *Box, it: *Item) void {
        if (it.status == .open) return;
        if (it.secretBytes()) |n| {
            var h = it.hidden orelse Hidden{};
            h.answer = .{ .bytes = n };
            it.hidden = h;
            it.answer.?.text = null;
            b.hid = true;
        }
        if (!it.private or it.titleGone()) return;
        b.hid = true;
        var h = it.hidden orelse Hidden{};
        h.title = mark(b.key, it.title);
        h.body = mark(b.key, it.body);
        if (it.draft) |d| h.draft = mark(b.key, d);
        if (it.answer) |*an| if (an.text) |x| {
            h.answer = mark(b.key, x);
            an.text = null;
        };
        if (it.post) |*p| {
            h.post = mark(b.key, p.text);
            p.text = "";
            p.own = 0;
            p.rest = "";
        }
        it.title = "";
        it.body = "";
        it.adds = null;
        it.draft = null;
        it.hidden = h;
    }

    /// The skipped item for this task and call: open, or kept after a
    /// dismiss (a repeat adds to its count, unposted).
    pub fn findSkip(b: *const Box, skip: []const u8) ?*Item {
        for (b.items.items) |it| {
            const key = it.skip orelse continue;
            if (!std.mem.eql(u8, key, skip)) continue;
            if (it.status == .open) return it;
            if (it.status == .answered) if (it.answer) |an| if (an.key) |k| if (std.mem.eql(u8, k, "dismiss")) return it;
        }
        return null;
    }
};

fn closedAt(it: *const Item) i64 {
    return if (it.answer) |an| an.at else it.created;
}

fn dupeOpt(a: std.mem.Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

fn copyPost(a: std.mem.Allocator, p: Post) !Post {
    const links = try a.alloc([]const u8, p.links.len);
    for (p.links, links) |l, *d| d.* = try a.dupe(u8, l);
    return .{ .conversation = try a.dupe(u8, p.conversation), .text = try a.dupe(u8, p.text), .own = p.own, .rest = try a.dupe(u8, p.rest), .links = links, .of = try a.dupe(u8, p.of), .ran = p.ran, .tries = p.tries, .next = p.next };
}

fn mark(key: ?[32]u8, s: []const u8) Mark {
    var m: Mark = .{ .bytes = s.len };
    if (key) |k| {
        var d: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&d, s, &k);
        m.hmac = std.fmt.bytesToHex(d, .lower);
    }
    return m;
}

/// An item's text as the owner reads it, on a page or in a chat: a
/// character that hides or reorders what is shown is written as its code.
/// What is kept, and sent once it is allowed, stays as it came.
pub fn readable(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return askshow.visibleProse(a, text);
}

// ---- the file and format v1 ----

/// Who reads an item's JSON: `state/inbox`, a page of harness's, or
/// `harness inbox --json` in the terminal.
pub const To = enum { file, page, terminal };

/// What stands for an answer that harness doesn't keep.
pub const withheld = "(withheld)";

/// Appends `it` as one JSON object: format v1, and in the file the fields
/// kept there only. Elsewhere it is for the owner to read: its title,
/// body, draft and labels as `readable` writes them. A page gets the
/// review of an app's save as `"review"` while the item is open, in place
/// of the body's line about it (`withoutReview`), a closed question without
/// what its buttons would have added (`withoutAdds`), a card of harness's
/// without its title in the body (`underTitle`), and a question's markers
/// for apps in words (`inWords`).
pub fn render(out: *std.ArrayList(u8), gpa: std.mem.Allocator, it: *const Item, to: To) !void {
    var tb: [20]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const h = it.hidden;
    const secret = if (it.secretBytes()) |n| Mark{ .bytes = n } else null;
    try out.print(gpa, "{{\"v\":1,\"id\":{d},\"kind\":", .{it.id});
    try util.jsonString(out, gpa, it.kind);
    try out.print(gpa, ",\"status\":\"{s}\",\"created\":\"{s}\",\"expires\":", .{ @tagName(it.status), util.isoTime(&tb, it.created) });
    if (it.expires > 0) try out.print(gpa, "\"{s}\"", .{util.isoTime(&tb, it.expires)}) else try out.appendSlice(gpa, "null");
    try field(out, gpa, "by", if (to == .page and it.by_hand) "owner" else it.by);
    try fieldOpt(out, gpa, "agent", it.agent);
    try out.appendSlice(gpa, ",\"rid\":");
    if (it.rid) |r| try out.print(gpa, "{d}", .{r}) else try out.appendSlice(gpa, "null");
    try fieldOpt(out, gpa, "run", it.run);
    try field(out, gpa, "conversation", it.conversation);
    try field(out, gpa, "waiter", it.waiter);
    try fieldOpt(out, gpa, "app", it.app);
    try out.appendSlice(gpa, ",\"title\":");
    try textOrMark(out, gpa, if (to == .file) it.title else try readable(a, if (to == .page) try inWords(a, it, it.title) else it.title), if (h) |x| x.title else null);
    try out.appendSlice(gpa, ",\"body\":");
    try textOrMark(out, gpa, if (to == .file) it.body else try readable(a, if (to == .page) try inWords(a, it, try pageBody(a, it)) else it.body), if (h) |x| x.body else null);
    try out.appendSlice(gpa, ",\"choices\":[");
    for (it.choices, 0..) |c, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"key\":");
        try util.jsonString(out, gpa, c.key);
        try out.appendSlice(gpa, ",\"label\":");
        try util.jsonString(out, gpa, if (to == .file) c.label else try readable(a, c.label));
        try out.append(gpa, '}');
    }
    try out.print(gpa, "],\"text\":\"{s}\",\"draft\":", .{@tagName(it.text)});
    if (h != null and h.?.draft != null) try writeMark(out, gpa, h.?.draft.?) else if (it.draft) |d| try util.jsonString(out, gpa, if (to == .file) d else try readable(a, d)) else try out.appendSlice(gpa, "null");
    try out.print(gpa, ",\"count\":{d},\"answer\":", .{it.count});
    if (it.answer) |an| {
        try out.appendSlice(gpa, "{\"key\":");
        if (an.key) |k| try util.jsonString(out, gpa, k) else try out.appendSlice(gpa, "null");
        try out.appendSlice(gpa, ",\"text\":");
        const gone = secret orelse if (h) |x| x.answer else null;
        // (a private item's own page says "Private" for all its texts)
        if (gone != null and to != .file and !it.private) try util.jsonString(out, gpa, withheld) else if (gone) |m| try writeMark(out, gpa, m) else if (an.text) |x| try util.jsonString(out, gpa, x) else try out.appendSlice(gpa, "null");
        try out.print(gpa, ",\"at\":\"{s}\",\"via\":\"{s}\"}}", .{ util.isoTime(&tb, an.at), @tagName(an.via) });
    } else try out.appendSlice(gpa, "null");
    if (it.urgent) try out.appendSlice(gpa, ",\"urgent\":true");
    if (to == .page and it.status == .open and it.asksSecret()) try out.appendSlice(gpa, ",\"secret\":true");
    if (it.review) |id| if (to == .file or (to == .page and it.status == .open)) try field(out, gpa, "review", id);
    if (to == .file) {
        if (it.by_hand) try out.appendSlice(gpa, ",\"by_hand\":true");
        if (it.adds) |x| try field(out, gpa, "adds", x);
        try out.print(gpa, ",\"token\":\"{s}\",\"shown\":[", .{&it.token});
        for (it.shown.items, 0..) |s, i| try out.print(gpa, "{s}{{\"chat\":{d},\"thread\":{d},\"message\":{d}{s}}}", .{ if (i > 0) "," else "", s.chat, s.thread, s.message, if (s.short) ",\"short\":true" else "" });
        try out.appendSlice(gpa, "],\"post\":");
        if (it.post) |p| {
            try out.appendSlice(gpa, "{\"conversation\":");
            try util.jsonString(out, gpa, p.conversation);
            try out.appendSlice(gpa, ",\"text\":");
            try textOrMark(out, gpa, p.text, if (h) |x| x.post else null);
            if (p.own > 0) try out.print(gpa, ",\"own\":{d}", .{p.own});
            if (p.rest.len > 0) try field(out, gpa, "rest", p.rest);
            try out.appendSlice(gpa, ",\"links\":[");
            for (p.links, 0..) |l, i| {
                if (i > 0) try out.append(gpa, ',');
                try util.jsonString(out, gpa, l);
            }
            try out.appendSlice(gpa, "],\"of\":");
            try util.jsonString(out, gpa, p.of);
            try out.print(gpa, ",\"ran\":{d},\"tries\":{d},\"next\":{d}}}", .{ p.ran, p.tries, p.next });
        } else try out.appendSlice(gpa, "null");
        try out.appendSlice(gpa, ",\"grant\":");
        if (it.grant) |g| {
            try out.appendSlice(gpa, "{\"tool\":");
            try util.jsonString(out, gpa, g.tool);
            try out.appendSlice(gpa, ",\"key\":");
            try util.jsonString(out, gpa, g.key);
            try out.appendSlice(gpa, ",\"who\":");
            try util.jsonString(out, gpa, g.who);
            try out.append(gpa, '}');
        } else try out.appendSlice(gpa, "null");
        try fieldOpt(out, gpa, "skip", it.skip);
        try out.print(gpa, ",\"private\":{s}", .{if (it.private) "true" else "false"});
    }
    try out.append(gpa, '}');
}

fn pageBody(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    const body = try withoutReview(a, it);
    return if (it.status == .open) underTitle(a, it, body) else withoutAdds(a, it, try underTitle(a, it, body));
}

/// `body` as it stands under the title on a page. A chat gets harness's own
/// cards by their body alone, so it begins with their name or question:
/// "Leaving: when everyone has gone out, ..." under "Leaving" would say it
/// twice. (A first line that is the title and no more, the page leaves out
/// itself.) What is run or sent, a question of a run's and the owner's
/// reminder stand to the letter.
fn underTitle(a: std.mem.Allocator, it: *const Item, body: []const u8) ![]const u8 {
    if (!plain(it.kind) or std.mem.eql(u8, it.kind, "reminder")) return body;
    if (it.title.len == 0 or !std.mem.startsWith(u8, body, it.title)) return body;
    const after = body[it.title.len..];
    const joint: []const u8 = switch (it.title[it.title.len - 1]) {
        '?', '!', '.' => " ",
        else => if (std.mem.startsWith(u8, after, ",")) ", " else ": ",
    };
    if (!std.mem.startsWith(u8, after, joint) or after.len == joint.len) return body;
    const rest = try a.dupe(u8, after[joint.len..]);
    rest[0] = std.ascii.toUpper(rest[0]);
    return rest;
}

/// `text`, the item's body or a message of it, without the lines on what
/// "Allow 24 h" and "Always" would add (`Item.adds`): a closed question has
/// no buttons. Only harness's own lines go, each whole and at its last
/// place: a command that has such a line in it keeps it.
pub fn withoutAdds(a: std.mem.Allocator, it: *const Item, text: []const u8) ![]const u8 {
    var out = text;
    var lines = std.mem.splitBackwardsScalar(u8, it.adds orelse return text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const own = try std.mem.concat(a, u8, &.{ "\n", line });
        var end = out.len;
        while (std.mem.lastIndexOf(u8, out[0..end], own)) |at| : (end = at + 1) {
            const rest = out[at + own.len ..];
            if (rest.len > 0 and rest[0] != '\n') continue;
            out = try std.mem.concat(a, u8, &.{ out[0..at], rest });
            break;
        }
    }
    return out;
}

/// The body without the line that leads to its review page
/// (apps.reviewLine): a page draws a link for `Item.review`, and an
/// answered item has none any more. Only the line with this very id goes,
/// and only its last one: nothing else of a question is ever kept back.
fn withoutReview(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    const line = try std.mem.concat(a, u8, &.{ "\n", try apps_mod.reviewLine(a, it.review orelse return it.body) });
    const at = std.mem.lastIndexOf(u8, it.body, line) orelse return it.body;
    const rest = it.body[at + line.len ..];
    if (rest.len > 0 and rest[0] != '\n') return it.body;
    return std.mem.concat(a, u8, &.{ it.body[0..at], rest });
}

/// `text` of `it` with `{app:NAME}` and `{app:NAME/VIEW}` said in words,
/// "the NAME app": a message to the owner has a link there
/// (`Core.fillLinks`), a page and a list have not. Only for what is asked
/// in words (a question, `plain`): what would be run or sent is shown to
/// the letter.
fn inWords(a: std.mem.Allocator, it: *const Item, text: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, it.kind, "question") and !plain(it.kind)) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "{app:")) |at| {
        const end = std.mem.indexOfScalarPos(u8, text, at, '}') orelse break;
        try out.appendSlice(a, text[i..at]);
        if (apps_mod.marked(text[at + 1 .. end])) |m| try out.print(a, "the {s} app", .{m.name}) else try out.appendSlice(a, text[at .. end + 1]);
        i = end + 1;
    }
    if (i == 0) return text;
    try out.appendSlice(a, text[i..]);
    return out.items;
}

fn field(out: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime name: []const u8, s: []const u8) !void {
    try out.appendSlice(gpa, ",\"" ++ name ++ "\":");
    try util.jsonString(out, gpa, s);
}

fn fieldOpt(out: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime name: []const u8, s: ?[]const u8) !void {
    try out.appendSlice(gpa, ",\"" ++ name ++ "\":");
    if (s) |x| try util.jsonString(out, gpa, x) else try out.appendSlice(gpa, "null");
}

fn textOrMark(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8, m: ?Mark) !void {
    if (m) |x| return writeMark(out, gpa, x);
    try util.jsonString(out, gpa, s);
}

fn writeMark(out: *std.ArrayList(u8), gpa: std.mem.Allocator, m: Mark) !void {
    if (m.hmac) |hx| return out.print(gpa, "{{\"bytes\":{d},\"hmac\":\"{s}\"}}", .{ m.bytes, &hx });
    try out.print(gpa, "{{\"bytes\":{d}}}", .{m.bytes});
}

fn parseMark(v: ?jv.Value) ?Mark {
    const x = v orelse return null;
    if (x != .object) return null;
    const n = jv.int(jv.get(x, "bytes")) orelse return null;
    var m: Mark = .{ .bytes = @intCast(@max(0, n)) };
    if (jv.str(jv.get(x, "hmac"))) |hx| if (hx.len == 64) {
        m.hmac = hx[0..64].*;
    };
    return m;
}

/// One item from its line, or an error when it does not read.
fn parseItem(gpa: std.mem.Allocator, v: jv.Value) !*Item {
    const id = jv.int(jv.get(v, "id")) orelse return error.BadItem;
    if (id <= 0) return error.BadItem;
    const kind = jv.str(jv.get(v, "kind")) orelse return error.BadItem;
    const status = std.meta.stringToEnum(Status, jv.str(jv.get(v, "status")) orelse "") orelse return error.BadItem;
    const created = util.parseIso(jv.str(jv.get(v, "created")) orelse "") orelse return error.BadItem;
    const token = jv.str(jv.get(v, "token")) orelse return error.BadItem;
    if (token.len != 16) return error.BadItem;
    const it = try gpa.create(Item);
    it.* = .{ .arena = .init(gpa), .id = @intCast(id), .kind = "", .status = status, .created = created, .token = token[0..16].* };
    errdefer it.destroy(gpa);
    const a = it.arena.allocator();
    it.kind = try a.dupe(u8, kind);
    it.expires = util.parseIso(jv.str(jv.get(v, "expires")) orelse "") orelse 0;
    it.by = try a.dupe(u8, jv.str(jv.get(v, "by")) orelse "owner");
    it.by_hand = jv.boolean(jv.get(v, "by_hand")) orelse false;
    it.agent = try dupeOpt(a, jv.str(jv.get(v, "agent")));
    if (jv.int(jv.get(v, "rid"))) |r| if (r > 0) {
        it.rid = @intCast(r);
    };
    it.run = try dupeOpt(a, jv.str(jv.get(v, "run")));
    it.conversation = try a.dupe(u8, jv.str(jv.get(v, "conversation")) orelse "main");
    it.waiter = try a.dupe(u8, jv.str(jv.get(v, "waiter")) orelse "harness");
    it.app = try dupeOpt(a, jv.str(jv.get(v, "app")));
    var hidden: Hidden = .{};
    var any_mark = false;
    if (parseMark(jv.get(v, "title"))) |m| {
        hidden.title = m;
        any_mark = true;
    } else it.title = try a.dupe(u8, jv.str(jv.get(v, "title")) orelse "");
    if (parseMark(jv.get(v, "body"))) |m| {
        hidden.body = m;
        any_mark = true;
    } else it.body = try a.dupe(u8, jv.str(jv.get(v, "body")) orelse "");
    var choices: std.ArrayList(Choice) = .empty;
    for (jv.arr(jv.get(v, "choices")) orelse &.{}) |c| {
        const key = jv.str(jv.get(c, "key")) orelse continue;
        try choices.append(a, .{ .key = try a.dupe(u8, key), .label = try a.dupe(u8, jv.str(jv.get(c, "label")) orelse key) });
    }
    it.choices = choices.items;
    it.text = std.meta.stringToEnum(TextKind, jv.str(jv.get(v, "text")) orelse "none") orelse .none;
    if (parseMark(jv.get(v, "draft"))) |m| {
        hidden.draft = m;
        any_mark = true;
    } else it.draft = try dupeOpt(a, jv.str(jv.get(v, "draft")));
    it.count = @intCast(std.math.clamp(jv.int(jv.get(v, "count")) orelse 1, 1, std.math.maxInt(u32)));
    if (jv.get(v, "answer")) |an| {
        const via = std.meta.stringToEnum(Via, jv.str(jv.get(an, "via")) orelse "") orelse .harness;
        var ans: Answer = .{ .key = try dupeOpt(a, jv.str(jv.get(an, "key"))), .at = util.parseIso(jv.str(jv.get(an, "at")) orelse "") orelse created, .via = via };
        if (parseMark(jv.get(an, "text"))) |m| {
            hidden.answer = m;
            any_mark = true;
        } else ans.text = try dupeOpt(a, jv.str(jv.get(an, "text")));
        it.answer = ans;
    }
    for (jv.arr(jv.get(v, "shown")) orelse &.{}) |s| {
        if (it.shown.items.len == max_shown) break;
        try it.shown.append(a, .{ .chat = jv.int(jv.get(s, "chat")) orelse 0, .thread = jv.int(jv.get(s, "thread")) orelse 0, .message = jv.int(jv.get(s, "message")) orelse continue, .short = jv.boolean(jv.get(s, "short")) orelse false });
    }
    if (jv.get(v, "post")) |p| {
        var links: std.ArrayList([]const u8) = .empty;
        for (jv.arr(jv.get(p, "links")) orelse &.{}) |l| if (jv.str(l)) |x| try links.append(a, try a.dupe(u8, x));
        var post: Post = .{
            .conversation = try a.dupe(u8, jv.str(jv.get(p, "conversation")) orelse "main"),
            .text = "",
            .rest = try a.dupe(u8, jv.str(jv.get(p, "rest")) orelse ""),
            .links = links.items,
            .of = try a.dupe(u8, jv.str(jv.get(p, "of")) orelse ""),
            .ran = jv.int(jv.get(p, "ran")) orelse 0,
            .tries = @intCast(std.math.clamp(jv.int(jv.get(p, "tries")) orelse 0, 0, std.math.maxInt(u32))),
            .next = jv.int(jv.get(p, "next")) orelse 0,
        };
        if (parseMark(jv.get(p, "text"))) |m| {
            hidden.post = m;
            any_mark = true;
        } else post.text = try a.dupe(u8, jv.str(jv.get(p, "text")) orelse "");
        post.own = @intCast(std.math.clamp(jv.int(jv.get(p, "own")) orelse 0, 0, @as(i64, @intCast(post.text.len))));
        it.post = post;
    }
    if (jv.get(v, "grant")) |g| {
        const tool = jv.str(jv.get(g, "tool"));
        const key = jv.str(jv.get(g, "key"));
        if (tool != null and key != null)
            it.grant = .{ .tool = try a.dupe(u8, tool.?), .key = try a.dupe(u8, key.?), .who = try a.dupe(u8, jv.str(jv.get(g, "who")) orelse "") };
    }
    it.skip = try dupeOpt(a, jv.str(jv.get(v, "skip")));
    it.private = jv.boolean(jv.get(v, "private")) orelse false;
    it.urgent = jv.boolean(jv.get(v, "urgent")) orelse false;
    it.review = try dupeOpt(a, jv.str(jv.get(v, "review")));
    it.adds = try dupeOpt(a, jv.str(jv.get(v, "adds")));
    if (any_mark) it.hidden = hidden;
    return it;
}

// ---- what the owner reads ----

/// Kinds whose message is their text alone, under no head: a routine's
/// one-tap question (`confirm`, an approve step with yes), a workflow's
/// reminder (`reminder`, a remind step: one button), setup's questions
/// (`setup`) and the routines offered (`routine`). Their buttons name what
/// they do.
pub fn plain(kind: []const u8) bool {
    for ([_][]const u8{ "confirm", "reminder", "setup", "routine" }) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

/// Whether a reply to a reminder says it is done: taken, took it, I took
/// it, done, did it, yes, ok or okay, in any case, a `.` or `!` after
/// allowed. Any other words are a message like any.
pub fn saysDone(text: []const u8) bool {
    const w = std.mem.trim(u8, std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), ".!"), " \t");
    for ([_][]const u8{ "taken", "took it", "i took it", "done", "did it", "yes", "ok", "okay" }) |x| if (std.ascii.eqlIgnoreCase(w, x)) return true;
    return false;
}

/// The head of an item's message: "Allow this? [41]", "Question [44]" …;
/// "" for a plain kind. `number`: " [41]", or "" where nothing is answered
/// by its number.
fn headOf(a: std.mem.Allocator, it: *const Item, number: []const u8) ![]const u8 {
    const eql = std.mem.eql;
    if (plain(it.kind)) return "";
    if (eql(u8, it.kind, "approval")) return std.fmt.allocPrint(a, "Allow this?{s}", .{number});
    if (eql(u8, it.kind, "question")) return std.fmt.allocPrint(a, "Question{s}", .{number});
    if (eql(u8, it.kind, "draft")) return std.fmt.allocPrint(a, "Draft to review{s}", .{number});
    if (eql(u8, it.kind, "skipped")) return std.fmt.allocPrint(a, "Skipped{s}: {s} could not make this call without you:", .{ number, it.run orelse "a run" });
    if (eql(u8, it.kind, "delivery")) {
        const to = if (it.post) |p| p.conversation else it.conversation;
        if (restOf(it) != null) return std.fmt.allocPrint(a, "Sent in part{s} to {s}. Not delivered:", .{ number, to });
        return std.fmt.allocPrint(a, "Not delivered{s} to {s}:", .{ number, to });
    }
    const k = try a.dupe(u8, it.kind);
    if (k.len > 0) k[0] = std.ascii.toUpper(k[0]);
    return std.fmt.allocPrint(a, "{s}{s}", .{ k, number });
}

/// What of the post `it` keeps did not arrive, when its first messages
/// did: its message shows that alone. Null: another item.
fn restOf(it: *const Item) ?[]const u8 {
    const p = it.post orelse return null;
    return if (p.rest.len > 0) p.rest else null;
}

/// A closed item's text as the desk's chat shows it, above how it closed:
/// whole, however many messages it took elsewhere, with no number to answer
/// by and no word on how. A question asks nothing any more, so it has no
/// head at all; what else is told keeps its own.
pub fn closedOnDesk(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    const asks = std.mem.eql(u8, it.kind, "approval") or std.mem.eql(u8, it.kind, "question");
    const head = if (asks) "" else try headOf(a, it, "");
    const body = restOf(it) orelse try withoutAdds(a, it, try withoutReview(a, it));
    const text = try readable(a, if (it.draft) |d| try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ body, d }) else body);
    return if (head.len > 0) std.fmt.allocPrint(a, "{s}\n{s}", .{ head, text }) else text;
}

/// The line under an item's message on a chat, saying a text reply answers
/// it: reason, answer, draft. (The desk has a field of its own and shows
/// none: deskwin.msgJson.)
pub const reply_hints = [3][]const u8{
    "(Reply with text to deny it and say why.)",
    "(Reply with text to answer.)",
    "(Reply with text to use your own version instead.)",
};

fn hintOf(it: *const Item) []const u8 {
    return switch (it.text) {
        .none => "",
        .reason => reply_hints[0],
        .answer => reply_hints[1],
        .draft => reply_hints[2],
    };
}

/// The item as its messages: each with its head ("(2/3)" when there are
/// several), the hint for a text answer on the last, which gets the
/// buttons. Each leaves room for the outcome added when the item closes.
pub fn messageParts(a: std.mem.Allocator, it: *const Item) ![]const []const u8 {
    return partsOf(a, it, message_max);
}

/// The item as one message, for the desk's chat.
pub fn inOne(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    return (try partsOf(a, it, std.math.maxInt(u32)))[0];
}

fn partsOf(a: std.mem.Allocator, it: *const Item, most: usize) ![]const []const u8 {
    const head = try headOf(a, it, try std.fmt.allocPrint(a, " [{d}]", .{it.id}));
    const hint = hintOf(it);
    const body = try readable(a, if (it.draft) |d| try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ it.body, d }) else restOf(it) orelse it.body);
    const room = most -| (head.len + 16 + hint.len + 1 + outcome_room);
    var pieces: std.ArrayList([]const u8) = .empty;
    var rest = body;
    while (rest.len > room) {
        var n = util.cut(rest, room).len;
        // after a line break near the end, where there is one
        const from = room - room / 5;
        if (n > from) if (std.mem.lastIndexOfScalar(u8, rest[from..n], '\n')) |k| {
            n = from + k + 1;
        };
        try pieces.append(a, rest[0..n]);
        rest = rest[n..];
    }
    try pieces.append(a, rest);
    const out = try a.alloc([]const u8, pieces.items.len);
    for (pieces.items, out, 1..) |p, *o, i| {
        const last = i == pieces.items.len;
        const tail: []const u8 = if (last and hint.len > 0) try std.fmt.allocPrint(a, "\n{s}", .{hint}) else "";
        if (head.len == 0) {
            // a plain kind: its text, counted when it takes several
            const counted = if (pieces.items.len > 1) try std.fmt.allocPrint(a, "({d}/{d})\n", .{ i, pieces.items.len }) else "";
            o.* = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ counted, p, tail });
            continue;
        }
        const counted = if (pieces.items.len > 1) try std.fmt.allocPrint(a, " ({d}/{d})", .{ i, pieces.items.len }) else "";
        o.* = try std.fmt.allocPrint(a, "{s}{s}\n{s}{s}", .{ head, counted, p, tail });
    }
    return out;
}

/// "14:03", the owner's time.
fn clock(buf: *[5]u8, at: i64, zone: zones.Zone) []const u8 {
    const m = zone.minute(at);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) catch "--:--";
}

/// What "this task" is for a skipped item's grant: task, trigger, workflow
/// or goal.
fn whatRan(it: *const Item) []const u8 {
    if (std.mem.startsWith(u8, it.by, "trigger:")) return "trigger";
    if (std.mem.startsWith(u8, it.by, "workflow:")) return "workflow";
    if (std.mem.startsWith(u8, it.by, "goal:")) return "goal";
    return "task";
}

/// Harness's reason for closing `it`: `unsaid` when it wrote none, null
/// when it isn't kept (a closed private item has no texts).
fn whyClosed(it: *const Item, unsaid: []const u8) ?[]const u8 {
    if (it.answer) |an| if (an.text) |x| return x;
    return if (it.hidden != null and it.hidden.?.answer != null) null else unsaid;
}

/// How an item closed, in words starting small ("allowed once, 14:03");
/// a message's outcome line starts it with a capital.
pub fn outcome(a: std.mem.Allocator, it: *const Item, zone: zones.Zone) ![]const u8 {
    const ans = it.answer orelse return "open";
    var cb: [5]u8 = undefined;
    const hm = clock(&cb, ans.at, zone);
    return switch (it.status) {
        .open => "open",
        .expired => if (std.mem.eql(u8, it.kind, "approval")) "no answer in time; not allowed." else "no answer in time.",
        .void => if (whyClosed(it, "it could not be shown")) |why| std.fmt.allocPrint(a, "cancelled: {s}.", .{why}) else "cancelled.",
        .withdrawn => if (whyClosed(it, "its run stopped")) |why| std.fmt.allocPrint(a, "withdrawn: {s}.", .{why}) else "withdrawn.",
        .done => std.fmt.allocPrint(a, "delivered, {s}", .{hm}),
        .answered => std.fmt.allocPrint(a, "{s}, {s}", .{ try answered(a, it), hm }),
    };
}

/// What an answered item's answer was, in words starting small ("allowed
/// once", "denied with your reason"): `outcome` without its time, and what
/// the log's line of it says.
pub fn answered(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    const eql = std.mem.eql;
    const ans = it.answer orelse return "";
    const key = ans.key orelse "";
    const has_text = if (ans.text) |x| x.len > 0 else (it.hidden != null and it.hidden.?.answer != null);
    if (eql(u8, it.kind, "approval")) {
        if (eql(u8, key, "once")) return "allowed once";
        if (eql(u8, key, "day")) return "allowed for 24 h";
        if (eql(u8, key, "always")) return "allowed always (a line in rules)";
        return if (has_text) "denied with your reason" else "denied";
    }
    if (eql(u8, key, "text")) return "answered in words";
    // nobody on it in time: harness tapped its yes itself
    if (ans.via == .fallback) if (it.choiceLabel(key)) |label| {
        const said = try a.dupe(u8, label);
        if (said.len > 0) said[0] = std.ascii.toLower(said[0]);
        return std.fmt.allocPrint(a, "{s} (no one answered: harness did it)", .{said});
    };
    // a plain kind's outcome is its button's own words
    if (plain(it.kind)) if (it.choiceLabel(key)) |label| {
        const said = try a.dupe(u8, label);
        if (said.len > 0) said[0] = std.ascii.toLower(said[0]);
        return said;
    };
    if (eql(u8, key, "use")) return if (has_text) "replaced with your version" else "used as it is";
    if (eql(u8, key, "drop")) return "dropped";
    if (eql(u8, key, "dismiss")) return "dismissed";
    if (eql(u8, key, "allow")) return std.fmt.allocPrint(a, "allowed for this {s} for 30 days", .{whatRan(it)});
    if (eql(u8, key, "again")) return "sent again";
    if (eql(u8, key, "resume")) return "resumed";
    if (eql(u8, key, "remove")) return "removed";
    return std.fmt.allocPrint(a, "answered: {s}", .{it.choiceLabel(key) orelse key});
}

/// What a press on a closed item is told, on a page and in a chat.
pub fn already(a: std.mem.Allocator, it: *const Item, zone: zones.Zone) ![]const u8 {
    // (another answer came first, and harness is still at what it asked for)
    if (it.settling) return "It is being answered already.";
    const ans = it.answer orelse return "It is still open.";
    var cb: [5]u8 = undefined;
    return switch (it.status) {
        .open => "It is still open.",
        .answered => blk: {
            // ("answered: Work, 14:03", "answered in words, 14:03": the word once)
            const how = try outcome(a, it, zone);
            break :blk if (std.mem.startsWith(u8, how, "answered")) std.fmt.allocPrint(a, "Already {s}.", .{how}) else std.fmt.allocPrint(a, "Already answered: {s}.", .{how});
        },
        .expired => "Already closed: no answer in time.",
        .void => if (whyClosed(it, "it could not be shown")) |why| std.fmt.allocPrint(a, "Already closed: cancelled, {s}.", .{why}) else "Already closed: cancelled.",
        .withdrawn => if (whyClosed(it, "its run stopped")) |why| std.fmt.allocPrint(a, "Already closed: withdrawn, {s}.", .{why}) else "Already closed: withdrawn.",
        .done => std.fmt.allocPrint(a, "Already closed: delivered, {s}.", .{clock(&cb, ans.at, zone)}),
    };
}

/// What a page says when the item in a box of its own has closed: the
/// sentence of `outcome`, but not the answer, which is the owner's.
pub fn closing(a: std.mem.Allocator, it: *const Item, zone: zones.Zone) ![]const u8 {
    const ans = it.answer orelse return "It is closed.";
    if (it.status == .answered) return if (ans.via == .fallback) "No one answered: harness did it." else "Answered elsewhere.";
    const said = try a.dupe(u8, try outcome(a, it, zone));
    said[0] = std.ascii.toUpper(said[0]);
    return if (std.mem.endsWith(u8, said, ".")) said else std.fmt.allocPrint(a, "{s}.", .{said});
}

/// For the desk, the floating window and the bar (never an app): the items
/// that closed last, at most twenty and none over an hour ago, each its
/// number, its `created` and `closing`. The inbox's lock is held.
pub fn renderClosed(out: *std.ArrayList(u8), a: std.mem.Allocator, b: *const Box, now_s: i64, zone: zones.Zone) !void {
    var closed: std.ArrayList(*const Item) = .empty;
    for (b.items.items) |it| if (it.status != .open and closedAt(it) >= now_s - 3600) try closed.append(a, it);
    std.mem.sort(*const Item, closed.items, {}, struct {
        fn lt(_: void, x: *const Item, y: *const Item) bool {
            if (closedAt(x) != closedAt(y)) return closedAt(x) > closedAt(y);
            return x.id > y.id;
        }
    }.lt);
    try out.append(a, '[');
    for (closed.items[0..@min(closed.items.len, 20)], 0..) |it, i| {
        var tb: [20]u8 = undefined;
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{{\"id\":{d},\"created\":\"{s}\",\"said\":", .{ it.id, util.isoTime(&tb, it.created) });
        try util.jsonString(out, a, try closing(a, it, zone));
        try out.append(a, '}');
    }
    try out.append(a, ']');
}

/// "[41] approval, research, 12 min: shell: git push origin main".
pub fn listLine(a: std.mem.Allocator, it: *const Item, now_s: i64) ![]const u8 {
    const age = @max(0, now_s - it.created);
    var ab: [24]u8 = undefined;
    const ago = if (age < 60)
        "just now"
    else if (age < 3600)
        std.fmt.bufPrint(&ab, "{d} min", .{@divFloor(age, 60)}) catch ""
    else if (age < 86400)
        std.fmt.bufPrint(&ab, "{d} h", .{@divFloor(age, 3600)}) catch ""
    else
        std.fmt.bufPrint(&ab, "{d} d", .{@divFloor(age, 86400)}) catch "";
    // one line: the title's breaks and control bytes shown as spaces
    const line = if (it.titleGone()) try a.dupe(u8, "(private)") else try a.dupe(u8, try inWords(a, it, it.title));
    for (line) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    const title = try readable(a, line);
    return std.fmt.allocPrint(a, "[{d}] {s}, {s}, {s}: {s}", .{ it.id, it.kind, it.conversation, ago, title });
}

/// What an item asks, short, for a sentence about it: its title's first
/// line, cut after 60 bytes.
pub fn question(a: std.mem.Allocator, it: *const Item) ![]const u8 {
    const title = std.mem.trim(u8, try inWords(a, it, it.title), " \t\r\n");
    const line = std.mem.trimEnd(u8, title[0 .. std.mem.indexOfAny(u8, title, "\r\n") orelse title.len], " \t");
    const short = std.mem.trimEnd(u8, util.cut(line, 60), " \t");
    return std.fmt.allocPrint(a, "{s}{s}", .{ try readable(a, short), if (short.len < line.len) "…" else "" });
}

/// A press of an item's button: `i<id>-<token>:<key>`.
pub const Press = struct {
    id: u64,
    token: []const u8,
    key: []const u8,

    pub fn parse(data: []const u8) ?Press {
        if (data.len < 4 or data[0] != 'i') return null;
        const dash = std.mem.indexOfScalar(u8, data, '-') orelse return null;
        const colon = std.mem.indexOfScalarPos(u8, data, dash, ':') orelse return null;
        const id = std.fmt.parseInt(u64, data[1..dash], 10) catch return null;
        const token = data[dash + 1 .. colon];
        const key = data[colon + 1 ..];
        if (token.len != 16 or key.len == 0) return null;
        return .{ .id = id, .token = token, .key = key };
    }
};

/// A button's data for `key` of `it` (at most 64 bytes, Telegram's limit).
pub fn buttonData(buf: *[64]u8, it: *const Item, key: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "i{d}-{s}:{s}", .{ it.id, &it.token, key }) catch "";
}

// ---- tests ----

const t = std.testing;

/// A box on `path`, loaded (no state/approvals).
fn testBox(path: []const u8) !Box {
    var b: Box = .init(t.allocator, t.io, path);
    errdefer b.deinit();
    try b.load("");
    return b;
}

const test_token: [16]u8 = "0123456789abcdef".*;
/// 2026-11-22T14:03:00Z
const test_now: i64 = 1795356180;

fn approval(body: []const u8) New {
    return .{
        .kind = "approval",
        .agent = "main",
        .rid = 18234,
        .run = "chat",
        .conversation = "research",
        .waiter = "run",
        .title = body,
        .body = body,
        .choices = &.{ .{ .key = "once", .label = "Allow once" }, .{ .key = "day", .label = "Allow 24 h" }, .{ .key = "deny", .label = "Deny" } },
        .text = .reason,
        .expires = test_now + 600,
    };
}

test "an_urgent_item_keeps_its_mark" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    {
        var b = try testBox(path);
        defer b.deinit();
        var n = approval("Close the water main now?");
        n.by = "trigger:leak";
        n.urgent = true;
        _ = try b.add(n, test_now, test_token);
        _ = try b.add(approval("shell: ls"), test_now, test_token);
        try b.save(test_now);
    }
    const text = try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited);
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    // the mark in the v1 part, only where it is set
    try t.expect(std.mem.indexOf(u8, lines.next().?, ",\"urgent\":true") != null);
    try t.expect(std.mem.indexOf(u8, lines.next().?, "\"urgent\"") == null);
    var b = try testBox(path);
    defer b.deinit();
    try t.expect(b.find(1).?.urgent);
    try t.expect(!b.find(2).?.urgent);
    var out: std.ArrayList(u8) = .empty;
    try render(&out, a, b.find(1).?, .page);
    try t.expect(std.mem.indexOf(u8, out.items, ",\"urgent\":true") != null);
}

test "a_question_that_asks_for_a_secret_says_so_to_a_page_while_it_is_open" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    const q = struct {
        fn of(box: *Box, title: []const u8, body: []const u8) !*const Item {
            return box.add(.{ .kind = "question", .title = title, .body = body, .text = .answer }, test_now, test_token);
        }
    };
    for ([_][]const u8{ "What is the password of the router?", "Your API key?", "Which PIN does the alarm take?", "Paste the two tokens here", "Wie ist das Passwort?" }) |x| {
        try t.expect((try q.of(&b, x, x)).asksSecret());
    }
    // a word ends where no letter follows, a quote, a dash or a no-break space among them
    for ([_][]const u8{
        "What is the “password”?",
        "Your PIN—the one for the alarm",
        "The password…",
        "«PIN»?",
        "The\u{a0}password\u{a0}?",
        "What's the 6-digit code they texted you?",
        "Which code did the bank send?",
        "What does the authenticator say?",
        "Which TAN?",
        "The SIM's PUK?",
        "What is the Wi-Fi key?",
        "Your social security number?",
        "Wie lautet der WLAN-Schlüssel?",
        "Der Bestätigungscode?",
        "Quelle est la clé Wi-Fi ?",
        "¿Cuál es el código?",
        "Kakšna je koda?",
        "Podaj kod z SMS-a",
        "Should I change the code?",
        // German puts words together
        "Wie lautet der Einmalcode?",
        "Ihr Aktivierungscode?",
        "Der Zugangscode der Garage?",
        "Das Benutzerpasswort?",
        "Masterpasswort bitte",
        "Welche Passwörter hat der Router?",
        "Das Routerkennwort?",
        "Die Bankzugangsdaten?",
        "Die Kartengeheimzahl?",
        "Der Freischaltcode?",
        "Wie lautet der Simfreischaltcode?",
        // capitals with accents, none where some belong, accents that are
        // characters of their own, a hyphen and a space that don't break
        "WLAN-SCHLÜSSEL?",
        "CÓDIGO DE VERIFICACIÓN",
        "Codigo de acceso?",
        "SU CONTRASEÑA, POR FAVOR",
        "SÉCURITÉ SOCIALE ?",
        "CLÉ WI-FI ?",
        "Cle\u{301} du Wi\u{2011}Fi\u{a0}?",
        "KLJUČ ZA WI-FI?",
        "TWOJE HASŁO?",
        "ALLE PASSWO\u{308}RTER?",
        "Alle Passwoerter?",
        // in capitals too, umlauts among them
        "ALLE PASSWÖRTER?",
        "DIE ROUTERKENNWÖRTER?",
        "IHR BESTÄTIGUNGSCODE?",
    }) |x| {
        t.expect((try q.of(&b, x, x)).asksSecret()) catch |e| {
            std.debug.print("no secret: {s}\n", .{x});
            return e;
        };
    }
    for ([_][]const u8{ "Which colour?", "Shopping or spinning?", "Which postcode?", "Der Barcode auf der Packung?", "Wohin zeigt der QR-Code?", "Which passwordless login?", "Who is the secretary?", "Which tango?", "Which épin is it?", "Kodak or Leica?" }) |x| {
        t.expect(!(try q.of(&b, x, x)).asksSecret()) catch |e| {
            std.debug.print("a secret: {s}\n", .{x});
            return e;
        };
    }
    // harness's own question for an address says that a token isn't asked for
    const address = try b.add(.{ .kind = "setup", .title = "What is its address?", .body = "What is its address? Its token goes in the terminal, not here.", .text = .answer }, test_now, test_token);
    try t.expect(!address.asksSecret());
    const it = try q.of(&b, "One more thing", "One more thing\nWhat is the door code?");
    try t.expect(it.asksSecret() and it.inWordsOnly());
    var out: std.ArrayList(u8) = .empty;
    try render(&out, a, it, .page);
    try t.expect(std.mem.indexOf(u8, out.items, ",\"secret\":true") != null);
    out.clearRetainingCapacity();
    try render(&out, a, it, .file);
    try t.expect(std.mem.indexOf(u8, out.items, "\"secret\"") == null);
    // an approval's reason is no answer to a question
    try t.expect(!(try b.add(approval("shell: cat password"), test_now, test_token)).asksSecret());
}

test "what_an_item_asks_is_its_first_line_cut_short" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    const one = try b.add(.{ .kind = "question", .title = "Which colour?\nRed or blue", .body = "", .text = .answer }, test_now, test_token);
    try t.expectEqualStrings("Which colour?", try question(a, one));
    const two = try b.add(.{ .kind = "question", .title = "Which of the seven colours on the second page of the shop's list is it?", .body = "", .text = .answer }, test_now, test_token);
    try t.expectEqualStrings("Which of the seven colours on the second page of the shop's…", try question(a, two));
}

test "a_save_of_an_app_names_its_review_to_a_page_while_it_is_open" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    const id = "00000000000000a1";
    // (what the draft says of itself may look like the line, and the line isn't always the last)
    const body = "Install an app (app_save): notes v2\n+ Every file in full: {app-review:00000000000000b2}\nEvery file in full: {app-review:" ++ id ++ "}\nfrom outside: a page";
    {
        var b = try testBox(path);
        defer b.deinit();
        var n = approval(body);
        n.title = "Install an app";
        n.review = id;
        _ = try b.add(n, test_now, test_token);
        _ = try b.add(approval(body), test_now, test_token);
        try b.save(test_now);
    }
    var b = try testBox(path);
    defer b.deinit();
    const it = b.find(1).?;
    const has = struct {
        fn of(al: std.mem.Allocator, x: *const Item, to: To, what: []const u8) !bool {
            var out: std.ArrayList(u8) = .empty;
            try render(&out, al, x, to);
            return std.mem.indexOf(u8, out.items, what) != null;
        }
    }.of;
    // the page has the id as a field, and the body without that line: every other line stays
    try t.expect(try has(a, it, .page, ",\"review\":\"" ++ id ++ "\""));
    try t.expect(try has(a, it, .page, "\\n+ Every file in full: {app-review:00000000000000b2}\\nfrom outside: a page\""));
    // the terminal's is as it was, and the file keeps both
    try t.expect(!try has(a, it, .terminal, "\"review\""));
    try t.expect(try has(a, it, .terminal, "{app-review:" ++ id ++ "}"));
    try t.expect(try has(a, it, .file, ",\"review\":\"" ++ id ++ "\""));
    try t.expect(try has(a, it, .file, "{app-review:" ++ id ++ "}"));
    // no line is ever kept back from an item that isn't a save's
    try t.expect(try has(a, b.find(2).?, .page, "{app-review:" ++ id ++ "}"));
    try t.expect(!try has(a, b.find(2).?, .page, "\"review\""));
    // closed: no review any more, and no line about one
    b.close(it, .answered, .{ .key = "deny", .at = test_now, .via = .bar });
    try t.expect(!try has(a, it, .page, "\"review\""));
    try t.expect(!try has(a, it, .page, id));
}

test "a_page_says_a_cards_title_once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    // KIND, TITLE, BODY, what a page has under the title
    for ([_][4][]const u8{
        .{ "routine", "Topics", "Topics: House and Travel each get a topic.", "House and Travel each get a topic." },
        .{ "routine", "Leaving", "Leaving: when everyone has gone out, I say so.", "When everyone has gone out, I say so." },
        .{ "confirm", "Boiler service", "Boiler service, once a year: I tell you.", "Once a year: I tell you." },
        .{ "setup", "What is the address?", "What is the address? For example http://x:1.\nNo token.", "For example http://x:1.\nNo token." },
        // the title alone in the first line: the page itself leaves it out
        .{ "setup", "A list", "A list\n- one", "A list\n- one" },
        .{ "setup", "The car answers", "The car answers", "The car answers" },
        // another sentence, or a longer word: whole
        .{ "routine", "Topic", "Topics: House", "Topics: House" },
        .{ "routine", "Leak", "Leak sensors: two", "Leak sensors: two" },
        // what is run or sent, and the owner's own words, to the letter
        .{ "approval", "Run a command (shell): ls", "Run a command (shell): ls, then rm", "Run a command (shell): ls, then rm" },
        .{ "question", "Milk?", "Milk? Two", "Milk? Two" },
        .{ "reminder", "Milk", "Milk, eggs", "Milk, eggs" },
    }) |x| {
        const it = try b.add(.{ .kind = x[0], .title = x[1], .body = x[2] }, test_now, test_token);
        var out: std.ArrayList(u8) = .empty;
        try render(&out, a, it, .page);
        const v = jv.parse(a, out.items).?;
        try t.expectEqualStrings(x[1], jv.str(jv.get(v, "title")).?);
        try t.expectEqualStrings(x[3], jv.str(jv.get(v, "body")).?);
        // a chat and the file have the body alone: whole
        out.clearRetainingCapacity();
        try render(&out, a, it, .file);
        try t.expectEqualStrings(x[2], jv.str(jv.get(jv.parse(a, out.items).?, "body")).?);
        try t.expect(std.mem.indexOf(u8, (try messageParts(a, it))[0], x[2]) != null);
    }
}

test "a_marker_for_an_app_is_words_on_a_page_and_in_the_list" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    const has = struct {
        fn of(al: std.mem.Allocator, x: *const Item, to: To, what: []const u8) !bool {
            var out: std.ArrayList(u8) = .empty;
            try render(&out, al, x, to);
            return std.mem.indexOf(u8, out.items, what) != null;
        }
    }.of;
    const long = &@as([65]u8, @splat('v'));
    const text = "See {app:notes}, {app:notes/week}. Not {app:No}, {app:notes/a b}, {app:notes/" ++ long ++ "}, {app:}, {apple} or {app:notes";
    const words = "See the notes app, the notes app. Not {app:No}, {app:notes/a b}, {app:notes/" ++ long ++ "}, {app:}, {apple} or {app:notes";
    // what harness or a run asks in words
    for ([_][]const u8{ "question", "confirm", "reminder", "setup", "routine" }) |kind| {
        const it = try b.add(.{ .kind = kind, .title = text, .body = text ++ "\nbody", .choices = &.{.{ .key = "ok", .label = "OK" }} }, test_now, test_token);
        try t.expect(try has(a, it, .page, "\"title\":\"" ++ words ++ "\""));
        try t.expect(try has(a, it, .page, "\"body\":\"" ++ words ++ "\\nbody\""));
        try t.expect(std.mem.endsWith(u8, try listLine(a, it, test_now), ": " ++ words));
        // the file and `harness inbox --json` keep what was asked
        for ([_]To{ .file, .terminal }) |to| {
            try t.expect(try has(a, it, to, "\"title\":\"" ++ text ++ "\""));
            try t.expect(try has(a, it, to, "\"body\":\"" ++ text ++ "\\nbody\""));
        }
    }
    // what would be run or sent is shown to the letter
    for ([_][]const u8{ "approval", "draft", "skipped", "delivery" }) |kind| {
        const it = try b.add(.{ .kind = kind, .title = text, .body = text, .choices = &.{.{ .key = "ok", .label = "OK" }} }, test_now, test_token);
        try t.expect(try has(a, it, .page, "\"title\":\"" ++ text ++ "\""));
        try t.expect(try has(a, it, .page, "\"body\":\"" ++ text ++ "\""));
        try t.expect(std.mem.endsWith(u8, try listLine(a, it, test_now), ": " ++ text));
    }
}

test "items_are_written_whole_and_read_back" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    {
        var b = try testBox(path);
        defer b.deinit();
        var n = approval("shell: git push origin main");
        n.post = .{ .conversation = "main", .text = "hello", .own = 3, .rest = "lo", .links = &.{"https://z.org/1"}, .of = "task:check", .ran = 5, .tries = 2, .next = test_now + 300 };
        n.grant = .{ .tool = "shell@host", .key = "df -h", .who = "schedule:disk" };
        n.skip = "schedule:disk\tshell@host\tdf -h";
        const it = try b.add(n, test_now, test_token);
        try it.shown.append(it.arena.allocator(), .{ .chat = 42, .thread = 5012, .message = 7 });
        try b.save(test_now);
    }
    const text = try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try t.expectEqualStrings("{\"next\":2,\"reminded\":0}", lines.next().?);
    try t.expect(std.mem.startsWith(u8, lines.next().?, "{\"v\":1,\"id\":1,\"kind\":\"approval\",\"status\":\"open\",\"created\":\"2026-11-22T14:03:00Z\",\"expires\":\"2026-11-22T14:13:00Z\",\"by\":\"owner\",\"agent\":\"main\",\"rid\":18234,\"run\":\"chat\",\"conversation\":\"research\",\"waiter\":\"run\",\"app\":null,\"title\":\"shell: git push origin main\""));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "inbox.tmp", .{}));
    var b = try testBox(path);
    defer b.deinit();
    const it = b.find(1).?;
    try t.expectEqualStrings("approval", it.kind);
    try t.expectEqual(.open, it.status);
    try t.expectEqual(test_now, it.created);
    try t.expectEqual(test_now + 600, it.expires);
    try t.expectEqualStrings("owner", it.by);
    try t.expectEqualStrings("main", it.agent.?);
    try t.expectEqual(18234, it.rid.?);
    try t.expectEqualStrings("chat", it.run.?);
    try t.expectEqualStrings("research", it.conversation);
    try t.expectEqualStrings("run", it.waiter);
    try t.expectEqual(null, it.app);
    try t.expectEqualStrings("shell: git push origin main", it.body);
    try t.expectEqual(3, it.choices.len);
    try t.expectEqualStrings("day", it.choices[1].key);
    try t.expectEqualStrings("Allow 24 h", it.choices[1].label);
    try t.expectEqual(.reason, it.text);
    try t.expectEqual(1, it.count);
    try t.expectEqualStrings(&test_token, &it.token);
    try t.expectEqual(1, it.shown.items.len);
    try t.expectEqual(5012, it.shown.items[0].thread);
    try t.expectEqual(7, it.shown.items[0].message);
    const p = it.post.?;
    try t.expectEqualStrings("hello", p.text);
    try t.expectEqual(3, p.own);
    try t.expectEqualStrings("lo", p.rest);
    try t.expectEqualStrings("https://z.org/1", p.links[0]);
    try t.expectEqualStrings("task:check", p.of);
    try t.expectEqual(5, p.ran);
    try t.expectEqual(2, p.tries);
    try t.expectEqual(test_now + 300, p.next);
    try t.expectEqualStrings("schedule:disk", it.grant.?.who);
    try t.expectEqualStrings("shell@host", it.grant.?.tool);
    try t.expectEqualStrings("schedule:disk\tshell@host\tdf -h", it.skip.?);
    try t.expectEqual(2, b.next);
    // format v1, as apps get it: without the fields kept in the file only
    var out: std.ArrayList(u8) = .empty;
    try render(&out, a, it, .page);
    try t.expect(std.mem.startsWith(u8, out.items, "{\"v\":1,\"id\":1,"));
    for ([_][]const u8{ "\"token\"", "\"shown\"", "\"post\"", "\"grant\"", "\"skip\"", "\"private\"" }) |k| try t.expect(std.mem.indexOf(u8, out.items, k) == null);
    try t.expect(std.mem.endsWith(u8, out.items, "\"text\":\"reason\",\"draft\":null,\"count\":1,\"answer\":null}"));
}

test "ids_start_after_state_approvals_and_are_never_reused" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "inbox" });
    const approvals = try std.fs.path.join(a, &.{ dir, "approvals" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "approvals", .data = "40\n" });
    {
        var b: Box = .init(t.allocator, t.io, path);
        defer b.deinit();
        try b.load(approvals);
        try t.expectEqual(41, (try b.add(approval("shell: ls"), test_now, test_token)).id);
        try b.save(test_now);
    }
    // retired once state/inbox holds the numbers
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "approvals", .{}));
    var b: Box = .init(t.allocator, t.io, path);
    defer b.deinit();
    try b.load(approvals);
    const second = try b.add(approval("shell: pwd"), test_now, test_token);
    try t.expectEqual(42, second.id);
    // the first closed 8 days ago: gone at the next save, its number not reused
    b.close(b.find(41).?, .answered, .{ .key = "once", .at = test_now - 8 * 86400, .via = .telegram });
    try b.save(test_now);
    try t.expectEqual(null, b.find(41));
    var c = try testBox(path);
    defer c.deinit();
    try t.expectEqual(43, (try c.add(approval("shell: id"), test_now, test_token)).id);
}

test "closed_items_are_kept_7_days_and_at_most_500" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    var b = try testBox(path);
    defer b.deinit();
    const open = try b.add(approval("shell: still waiting"), test_now - 100_000, test_token);
    for (0..501) |i| {
        const it = try b.add(approval("shell: ls"), test_now - 1000, test_token);
        // the first made closed longest ago
        b.close(it, .answered, .{ .key = "deny", .at = test_now - 1000 + @as(i64, @intCast(i)), .via = .telegram });
    }
    try b.save(test_now);
    try t.expectEqual(500, b.items.items.len);
    try t.expect(b.find(open.id) != null);
    try t.expectEqual(null, b.find(open.id + 1));
    try t.expectEqual(null, b.find(open.id + 2));
    try t.expect(b.find(open.id + 3) != null);
    var c = try testBox(path);
    defer c.deinit();
    try t.expectEqual(500, c.items.items.len);
}

test "a_closed_private_item_s_texts_are_never_in_the_file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    var b = try testBox(path);
    defer b.deinit();
    b.key = @splat(7);
    // the run reads its answer after it is written: memory has it till then
    var n: New = .{ .kind = "question", .title = "diary words", .body = "diary words", .waiter = "run", .text = .answer, .private = true };
    n.choices = &.{};
    const it = try b.add(n, test_now, test_token);
    b.close(it, .answered, .{ .key = "text", .text = "my secret answer", .at = test_now, .via = .bar });
    try b.save(test_now);
    const text = try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited);
    for ([_][]const u8{ "diary words", "my secret answer" }) |x| try t.expect(std.mem.indexOf(u8, text, x) == null);
    try t.expect(std.mem.indexOf(u8, text, "\"text\":{\"bytes\":16,\"hmac\":\"") != null);
    try t.expectEqualStrings("my secret answer", it.answer.?.text.?);
    try t.expectEqualStrings("diary words", it.title);
    // a workflow's stay until its instance has what came of them: it reads
    // them there after a crash
    n.waiter = "workflow w/s";
    b.close(try b.add(n, test_now, test_token), .answered, .{ .key = "text", .text = "for the step", .at = test_now, .via = .bar });
    try b.save(test_now);
    try t.expect(std.mem.indexOf(u8, try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited), "for the step") != null);
}

test "a_private_item_keeps_its_text_until_it_closes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_]bool{ true, false }) |keyed| {
        const path = try std.fs.path.join(a, &.{ dir, if (keyed) "keyed" else "plain" });
        var b = try testBox(path);
        defer b.deinit();
        if (keyed) b.key = @splat(7);
        var n: New = .{ .kind = "question", .title = "diary words", .body = "diary words", .waiter = "harness", .text = .answer, .private = true };
        n.choices = &.{};
        const it = try b.add(n, test_now, test_token);
        try b.save(test_now);
        try t.expect(std.mem.indexOf(u8, try tmp.dir.readFileAlloc(t.io, std.fs.path.basename(path), a, .unlimited), "diary words") != null);
        b.close(it, .answered, .{ .key = "text", .text = "my secret answer", .at = test_now, .via = .telegram });
        try b.save(test_now);
        const text = try tmp.dir.readFileAlloc(t.io, std.fs.path.basename(path), a, .unlimited);
        try t.expect(std.mem.indexOf(u8, text, "diary words") == null);
        try t.expect(std.mem.indexOf(u8, text, "my secret answer") == null);
        if (keyed) {
            try t.expect(std.mem.indexOf(u8, text, "\"title\":{\"bytes\":11,\"hmac\":\"") != null);
            try t.expect(std.mem.indexOf(u8, text, "\"text\":{\"bytes\":16,\"hmac\":\"") != null);
        } else try t.expect(std.mem.indexOf(u8, text, "\"title\":{\"bytes\":11}") != null);
        // read back, it stays so
        var c = try testBox(path);
        defer c.deinit();
        var out: std.ArrayList(u8) = .empty;
        try render(&out, a, c.find(1).?, .page);
        try t.expect(std.mem.indexOf(u8, out.items, "diary words") == null);
        try t.expect(std.mem.indexOf(u8, out.items, "\"title\":{\"bytes\":11") != null);
    }
}

test "the_answer_to_a_question_for_a_secret_is_withheld_once_it_is_given" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    var b = try testBox(path);
    defer b.deinit();
    b.key = @splat(7);
    const said: Answer = .{ .key = "text", .text = "hunter2x", .at = test_now, .via = .telegram };
    const it = try b.add(.{ .kind = "question", .title = "What is the router's password?", .body = "What is the router's password?", .waiter = "run", .text = .answer }, test_now, test_token);
    b.close(it, .answered, said);
    // the run reads it; no file and no page has it, also until then
    try t.expectEqualStrings("hunter2x", it.answer.?.text.?);
    for (0..2) |i| {
        if (i == 1) b.hide(it);
        try b.save(test_now);
        const text = try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited);
        try t.expect(std.mem.indexOf(u8, text, "hunter2x") == null);
        // (nor its hash: a short code is found by trying)
        try t.expect(std.mem.indexOf(u8, text, "\"title\":\"What is the router's password?\"") != null);
        try t.expect(std.mem.indexOf(u8, text, "\"text\":{\"bytes\":8},") != null);
        var c = try testBox(path);
        defer c.deinit();
        for ([_]*const Item{ it, c.find(1).? }) |x| for ([_]To{ .page, .terminal }) |to| {
            var out: std.ArrayList(u8) = .empty;
            try render(&out, a, x, to);
            try t.expect(std.mem.indexOf(u8, out.items, "\"text\":\"(withheld)\",\"at\"") != null);
            try t.expect(std.mem.indexOf(u8, out.items, "\"title\":\"What is the router's password?\"") != null);
            try t.expectEqualStrings("answered in words", try answered(a, x));
            try t.expect(std.mem.endsWith(u8, try listLine(a, x, test_now), ": What is the router's password?"));
        };
    }
    try t.expect(it.answer.?.text == null);
    // a choice keeps its name, harness's reason for closing one its words, any other question its answer
    const pick = [_]Choice{ .{ .key = "1", .label = "Skip the password" }, .{ .key = "2", .label = "Stop" } };
    const two = try b.add(.{ .kind = "question", .title = "Password?", .body = "Password?", .waiter = "run", .text = .answer, .choices = &pick }, test_now, test_token);
    b.close(two, .answered, .{ .key = "1", .at = test_now, .via = .bar });
    const three = try b.add(.{ .kind = "question", .title = "Password?", .body = "Password?", .waiter = "run", .text = .answer }, test_now, test_token);
    b.close(three, .withdrawn, .{ .text = "its run stopped", .at = test_now, .via = .harness });
    const four = try b.add(.{ .kind = "question", .title = "Which colour?", .body = "Which colour?", .waiter = "run", .text = .answer }, test_now, test_token);
    b.close(four, .answered, .{ .key = "text", .text = "green", .at = test_now, .via = .bar });
    for ([_]*Item{ two, three, four }) |x| b.hide(x);
    try t.expectEqualStrings("answered: Skip the password", try answered(a, two));
    try t.expectEqualStrings("its run stopped", three.answer.?.text.?);
    try t.expectEqualStrings("green", four.answer.?.text.?);
    // a private one: its other texts go as ever
    const five = try b.add(.{ .kind = "question", .title = "Password?", .body = "Password?", .waiter = "run", .text = .answer, .private = true }, test_now, test_token);
    b.close(five, .answered, said);
    try b.save(test_now);
    var c = try testBox(path);
    defer c.deinit();
    b.hide(five);
    for ([_]*const Item{ five, c.find(five.id).? }) |x| {
        var out: std.ArrayList(u8) = .empty;
        try render(&out, a, x, .file);
        try t.expect(std.mem.indexOf(u8, out.items, "Password") == null);
        try t.expect(std.mem.indexOf(u8, out.items, "\"text\":{\"bytes\":8},") != null);
    }
}

test "a_line_that_does_not_read_is_left_out" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    {
        var b = try testBox(path);
        defer b.deinit();
        _ = try b.add(approval("shell: one"), test_now, test_token);
        _ = try b.add(approval("shell: two"), test_now, test_token);
        try b.save(test_now);
    }
    // a damaged middle and a first line that says less than the items do
    const text = try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited);
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    const one = lines.next().?;
    const two = lines.next().?;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inbox", .data = try std.fmt.allocPrint(a, "{{\"next\":1,\"reminded\":0}}\n{s}\nnot json at all\n{{\"v\":1,\"id\":9}}\n{s}\n", .{ one, two }) });
    var b = try testBox(path);
    defer b.deinit();
    try t.expectEqualStrings("shell: one", b.find(1).?.body);
    try t.expectEqualStrings("shell: two", b.find(2).?.body);
    try t.expectEqual(null, b.find(9));
    try t.expectEqual(2, b.items.items.len);
    try t.expect(b.next >= 3);
}

test "texts_with_quotes_breaks_and_control_bytes_round_trip" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    const odd = "say \"hi\" \\ now\nnext\x01 end\ttab";
    {
        var b = try testBox(path);
        defer b.deinit();
        var n = approval(odd);
        n.choices = &.{ .{ .key = "1", .label = odd }, .{ .key = "2", .label = "plain" } };
        n.draft = odd;
        _ = try b.add(n, test_now, test_token);
        try b.save(test_now);
    }
    var b = try testBox(path);
    defer b.deinit();
    const it = b.find(1).?;
    try t.expectEqualStrings(odd, it.title);
    try t.expectEqualStrings(odd, it.body);
    try t.expectEqualStrings(odd, it.choices[0].label);
    try t.expectEqualStrings(odd, it.draft.?);
}

test "what_the_owner_reads_of_an_item_spells_out_characters_that_hide_or_reorder" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    var n = approval("Pay \u{202E}001 to Anna?");
    n.kind = "draft";
    n.text = .draft;
    n.choices = &.{.{ .key = "use", .label = "Use\u{200B} it" }};
    n.draft = "Hi Anna \u{1F469}\u{200D}\u{1F4BB}, see you at\u{200B} 7.";
    const it = try b.add(n, test_now, test_token);
    // as pages and apps get it, in a chat's message, in a list's line
    var out: std.ArrayList(u8) = .empty;
    try render(&out, a, it, .page);
    const said = try std.mem.concat(a, u8, try messageParts(a, it));
    const line = try listLine(a, it, test_now);
    for ([_][]const u8{ out.items, said, line }) |shown| {
        try t.expect(std.mem.indexOf(u8, shown, "\u{202E}") == null);
        try t.expect(std.mem.indexOf(u8, shown, "\u{200B}") == null);
        try t.expect(std.mem.indexOf(u8, shown, "u{202E}001 to Anna?") != null);
    }
    for ([_][]const u8{ out.items, said }) |shown| {
        try t.expect(std.mem.indexOf(u8, shown, "\u{1F469}\u{200D}\u{1F4BB}") != null);
        try t.expect(std.mem.indexOf(u8, shown, "u{200B} 7.") != null);
    }
    try t.expect(std.mem.indexOf(u8, out.items, "Use\\\\u{200B} it") != null);
    // what is kept, and what is sent once it is allowed, is as it came
    out.clearRetainingCapacity();
    try render(&out, a, it, .file);
    try t.expect(std.mem.indexOf(u8, out.items, "\u{202E}001") != null);
    try t.expectEqualStrings(n.draft.?, it.draft.?);
}

test "messages_outcomes_and_lines_read_as_the_spec_writes_them" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    var b = try testBox(path);
    defer b.deinit();
    b.next = 41;
    const it = try b.add(approval("shell: git push origin main"), test_now, test_token);
    const one = try messageParts(a, it);
    try t.expectEqual(1, one.len);
    try t.expectEqualStrings("Allow this? [41]\nshell: git push origin main\n(Reply with text to deny it and say why.)", one[0]);
    try t.expectEqualStrings("[41] approval, research, 12 min: shell: git push origin main", try listLine(a, it, test_now + 12 * 60));
    // a long one: in parts, each with its head, the hint on the last, room for the outcome
    var long: std.ArrayList(u8) = .empty;
    for (0..150) |i| try long.print(a, "line {d:0>3} {s}\n", .{ i, &@as([50]u8, @splat('y')) });
    const big = try b.add(approval(long.items), test_now, test_token);
    const parts = try messageParts(a, big);
    try t.expectEqual(3, parts.len);
    var whole: std.ArrayList(u8) = .empty;
    for (parts, 1..) |p, i| {
        const head = try std.fmt.allocPrint(a, "Allow this? [42] ({d}/3)\n", .{i});
        try t.expect(std.mem.startsWith(u8, p, head));
        try t.expect(p.len <= 4096);
        var rest = p[head.len..];
        if (i == 3) {
            const hint = "\n(Reply with text to deny it and say why.)";
            try t.expect(std.mem.endsWith(u8, rest, hint));
            rest = rest[0 .. rest.len - hint.len];
            try t.expect(p.len + 1 + 80 <= 4096);
        }
        try whole.appendSlice(a, rest);
    }
    try t.expectEqualStrings(long.items, whole.items);
    // the outcome, and what a later press is told
    b.close(it, .answered, .{ .key = "once", .at = test_now, .via = .telegram });
    try t.expectEqualStrings("allowed once, 14:03", try outcome(a, it, .{ .fixed = 0 }));
    try t.expectEqualStrings("allowed once, 15:03", try outcome(a, it, .{ .fixed = 60 }));
    try t.expectEqualStrings("Already answered: allowed once, 14:03.", try already(a, it, .{ .fixed = 0 }));
    b.close(big, .expired, .{ .at = test_now, .via = .harness });
    try t.expectEqualStrings("no answer in time; not allowed.", try outcome(a, big, .{ .fixed = 0 }));
    try t.expectEqualStrings("Already closed: no answer in time.", try already(a, big, .{ .fixed = 0 }));
    // (a question's: the word "answered" once)
    var one_of: New = .{ .kind = "question", .title = "Which account?", .body = "Which account?", .text = .answer };
    one_of.choices = &.{ .{ .key = "1", .label = "Personal" }, .{ .key = "2", .label = "Work" } };
    for ([_][2][]const u8{ .{ "2", "Already answered: Work, 14:03." }, .{ "text", "Already answered in words, 14:03." } }) |x| {
        const asked = try b.add(one_of, test_now, test_token);
        b.close(asked, .answered, .{ .key = x[0], .text = if (x[0].len > 1) "the old one" else null, .at = test_now, .via = .telegram });
        try t.expectEqualStrings(x[1], try already(a, asked, .{ .fixed = 0 }));
    }
    // the other kinds' heads
    var q: New = .{ .kind = "question", .title = "Which account?", .body = "Which account?", .text = .answer, .run = "task btc-watch" };
    q.choices = &.{ .{ .key = "1", .label = "Personal" }, .{ .key = "2", .label = "Work" } };
    try t.expect(std.mem.startsWith(u8, (try messageParts(a, try b.add(q, test_now, test_token)))[0], "Question [45]\nWhich account?\n(Reply with text to answer.)"));
    q.kind = "skipped";
    q.text = .none;
    try t.expect(std.mem.startsWith(u8, (try messageParts(a, try b.add(q, test_now, test_token)))[0], "Skipped [46]: task btc-watch could not make this call without you:\nWhich account?"));
    q.kind = "draft";
    q.text = .draft;
    q.draft = "Hi Anna, see you at 7.";
    try t.expectEqualStrings("Draft to review [47]\nWhich account?\n\nHi Anna, see you at 7.\n(Reply with text to use your own version instead.)", (try messageParts(a, try b.add(q, test_now, test_token)))[0]);
}

test "an_outcomes_time_goes_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var it: Item = .{ .arena = arena, .id = 1, .kind = "approval", .status = .answered, .created = 0, .token = @splat('0') };
    // the same time in UTC, in July and in December
    for ([_][2][]const u8{ .{ "2026-07-10T08:00:00Z", "10:00" }, .{ "2026-12-10T08:00:00Z", "09:00" }, .{ "2026-07-09T22:30:00Z", "00:30" } }) |x| {
        it.answer = .{ .key = "once", .at = util.parseIso(x[0]).?, .via = .harness };
        const said = try std.fmt.allocPrint(a, "allowed once, {s}", .{x[1]});
        try t.expectEqualStrings(said, try outcome(a, &it, zones.warsaw));
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "Already answered: {s}.", .{said}), try already(a, &it, zones.warsaw));
    }
}

test "press_data_carries_id_token_and_key" {
    const p = Press.parse("i41-0123456789abcdef:once").?;
    try t.expectEqual(41, p.id);
    try t.expectEqualStrings("0123456789abcdef", p.token);
    try t.expectEqualStrings("once", p.key);
    for ([_][]const u8{ "a41-0123456789abcdef:once", "i41:once", "i41-short:once", "i-0123456789abcdef:once", "i41-0123456789abcdef:" }) |bad|
        try t.expectEqual(null, Press.parse(bad));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    b.next = 1 << 63;
    const it = try b.add(approval("shell: ls"), test_now, test_token);
    var buf: [64]u8 = undefined;
    const data = buttonData(&buf, it, "dismiss");
    try t.expectEqualStrings("i9223372036854775808-0123456789abcdef:dismiss", data);
    try t.expect(data.len <= 64);
    try t.expectEqual(it.id, Press.parse(data).?.id);
}

test "plain_kinds_show_their_text_alone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    b.next = 50;
    // a routine's one-tap question: its text and its buttons, no head
    const c = try b.add(.{ .kind = "confirm", .title = "Water under the kitchen sink.", .body = "Water under the kitchen sink.", .choices = &.{ .{ .key = "approve", .label = "Close the water main" }, .{ .key = "deny", .label = "Ignore" } } }, test_now, test_token);
    try t.expectEqualStrings("Water under the kitchen sink.", (try messageParts(a, c))[0]);
    // its outcome is the button's own words
    b.close(c, .answered, .{ .key = "approve", .at = test_now, .via = .telegram });
    try t.expectEqualStrings("close the water main, 14:03", try outcome(a, c, .{ .fixed = 0 }));
    try t.expectEqualStrings("Already answered: close the water main, 14:03.", try already(a, c, .{ .fixed = 0 }));
    // setup's questions and the routines' offers too
    for ([_][]const u8{ "setup", "routine" }) |kind| {
        const s = try b.add(.{ .kind = kind, .title = "I found 15 devices in 5 rooms.", .body = "I found 15 devices in 5 rooms.\nI'll switch lights.", .choices = &.{ .{ .key = "yes", .label = "Looks right" }, .{ .key = "change", .label = "Change it" } } }, test_now, test_token);
        try t.expectEqualStrings("I found 15 devices in 5 rooms.\nI'll switch lights.", (try messageParts(a, s))[0]);
        // /inbox still lists it with its number
        try t.expect(std.mem.startsWith(u8, try listLine(a, s, test_now), try std.fmt.allocPrint(a, "[{d}] {s}, main, just now: I found 15 devices", .{ s.id, kind })));
    }
    // a long one: counted parts, still no head
    var long: std.ArrayList(u8) = .empty;
    for (0..150) |i| try long.print(a, "line {d:0>3} {s}\n", .{ i, &@as([50]u8, @splat('y')) });
    const big = try b.add(.{ .kind = "setup", .title = "long", .body = long.items }, test_now, test_token);
    const parts = try messageParts(a, big);
    try t.expectEqual(3, parts.len);
    try t.expect(std.mem.startsWith(u8, parts[0], "(1/3)\nline 000"));
    // a question keeps its head
    const q = try b.add(.{ .kind = "question", .title = "Which?", .body = "Which?" }, test_now, test_token);
    try t.expect(std.mem.startsWith(u8, (try messageParts(a, q))[0], "Question ["));
    // a workflow's reminder: its text, its one button; its outcome the button's words
    const r = try b.add(.{ .kind = "reminder", .title = "Time for your tablets.", .body = "Time for your tablets.", .choices = &.{.{ .key = "done", .label = "Taken" }} }, test_now, test_token);
    try t.expectEqualStrings("Time for your tablets.", (try messageParts(a, r))[0]);
    b.close(r, .answered, .{ .key = "done", .at = test_now + 9 * 60, .via = .telegram });
    try t.expectEqualStrings("taken, 14:12", try outcome(a, r, .{ .fixed = 0 }));
}

test "says_done_takes_the_plain_words_only" {
    for ([_][]const u8{ "done", "Done.", "DONE!", " taken ", "Taken.", "took it", "I took it!", "did it", "yes", "Yes!", "ok", "OK.", "okay", "Okay!!", "done ." }) |w| if (!saysDone(w)) {
        std.debug.print("not taken as done: {s}\n", .{w});
        return error.TestUnexpectedResult;
    };
    for ([_][]const u8{ "", "not yet", "done?", "later, after breakfast", "I'll take it later", "yes please remind me again", "ok but", "nope", "don", "!done", "taken it" }) |w| if (saysDone(w)) {
        std.debug.print("taken as done: {s}\n", .{w});
        return error.TestUnexpectedResult;
    };
}

test "closed_lately_says_how_each_closed_and_nothing_of_the_owner" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = try testBox(try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" }));
    defer b.deinit();
    // (one that harness waits on keeps no texts once closed, when private)
    const q: New = .{ .kind = "question", .title = "Which account?", .body = "Which account?", .text = .answer, .waiter = "harness" };
    const Case = struct { status: Status, by: New = q, ans: Answer, said: []const u8 };
    var private = q;
    private.private = true;
    for ([_]Case{
        .{ .status = .answered, .ans = .{ .key = "text", .text = "the old one", .at = test_now, .via = .telegram }, .said = "Answered elsewhere." },
        .{ .status = .answered, .ans = .{ .key = "text", .text = "the old one", .at = test_now, .via = .fallback }, .said = "No one answered: harness did it." },
        .{ .status = .expired, .ans = .{ .at = test_now, .via = .harness }, .said = "No answer in time." },
        .{ .status = .expired, .by = approval("shell: ls"), .ans = .{ .at = test_now, .via = .harness }, .said = "No answer in time; not allowed." },
        .{ .status = .withdrawn, .ans = .{ .text = "its run stopped", .at = test_now, .via = .harness }, .said = "Withdrawn: its run stopped." },
        .{ .status = .withdrawn, .by = private, .ans = .{ .text = "a newer line came", .at = test_now, .via = .harness }, .said = "Withdrawn." },
        .{ .status = .void, .ans = .{ .text = "harness restarted", .at = test_now, .via = .harness }, .said = "Cancelled: harness restarted." },
        .{ .status = .void, .by = private, .ans = .{ .text = "harness restarted", .at = test_now, .via = .harness }, .said = "Cancelled." },
        .{ .status = .done, .ans = .{ .at = test_now, .via = .harness }, .said = "Delivered, 14:03." },
    }) |x| {
        const it = try b.add(x.by, test_now, test_token);
        b.close(it, x.status, x.ans);
        try t.expectEqualStrings(x.said, try closing(a, it, .{ .fixed = 0 }));
        // the item's number and its time, that sentence, and nothing else
        var out: std.ArrayList(u8) = .empty;
        try renderClosed(&out, a, &b, test_now, .{ .fixed = 0 });
        var tb: [20]u8 = undefined;
        const first = try std.fmt.allocPrint(a, "[{{\"id\":{d},\"created\":\"{s}\",\"said\":\"{s}\"}}", .{ it.id, util.isoTime(&tb, test_now), x.said });
        try t.expect(std.mem.startsWith(u8, out.items, first));
        for ([_][]const u8{ "the old one", "Which account", "shell: ls", &test_token }) |no| try t.expect(std.mem.indexOf(u8, out.items, no) == null);
    }
    // the last twenty by when they closed, none that closed over an hour ago, no open one
    _ = try b.add(q, test_now, test_token);
    var ids: [25]u64 = undefined;
    for (&ids, 0..) |*id, i| {
        const it = try b.add(q, test_now - 5000, test_token);
        id.* = it.id;
        b.close(it, .expired, .{ .at = test_now + 60 * @as(i64, @intCast(25 - i)), .via = .harness });
    }
    var out: std.ArrayList(u8) = .empty;
    try renderClosed(&out, a, &b, test_now + 25 * 60, .{ .fixed = 0 });
    const Row = struct { id: u64, created: []const u8, said: []const u8 };
    const rows = try std.json.parseFromSliceLeaky([]const Row, a, out.items, .{});
    try t.expectEqual(20, rows.len);
    for (rows, ids[0..20]) |row, id| try t.expectEqual(id, row.id);
    out.clearRetainingCapacity();
    try renderClosed(&out, a, &b, test_now + 22 * 60 + 3600, .{ .fixed = 0 });
    try t.expectEqual(4, (try std.json.parseFromSliceLeaky([]const Row, a, out.items, .{})).len);
    out.clearRetainingCapacity();
    try renderClosed(&out, a, &b, test_now + 86400, .{ .fixed = 0 });
    try t.expectEqualStrings("[]", out.items);
}

test "a_closed_items_text_leaves_out_only_harness_own_lines" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var it: Item = .{ .id = 7, .kind = "approval", .title = "Run a command (shell): cat x", .by = "chat", .created = 1, .arena = .init(t.allocator), .token = @splat('0') };
    defer it.arena.deinit();
    it.body = "Run a command (shell): cat x\n\"Always\" allows it\nHere.\n\"Allow 24 h\" also allows: cat *\n\"Always\" allows it\nLast.";
    // a body without them (written before they were kept apart) stays whole
    try t.expectEqualStrings(it.body, try withoutAdds(a, &it, it.body));
    it.adds = "\n\"Allow 24 h\" also allows: cat *\n\"Always\" allows it";
    try t.expectEqualStrings("Run a command (shell): cat x\n\"Always\" allows it\nHere.\nLast.", try withoutAdds(a, &it, it.body));
    // a line that only starts so is another
    try t.expectEqualStrings("a\n\"Always\" allows it all", try withoutAdds(a, &it, "a\n\"Always\" allows it all"));
    // closed, the desk's chat has no head that asks, and no number
    try t.expectEqualStrings("Run a command (shell): cat x\n\"Always\" allows it\nHere.\nLast.", try closedOnDesk(a, &it));
    it.kind = "skipped";
    it.run = "task news";
    it.body = "Fetch a page.";
    it.adds = null;
    try t.expectEqualStrings("Skipped: task news could not make this call without you:\nFetch a page.", try closedOnDesk(a, &it));
    try t.expectEqualStrings("Skipped [7]: task news could not make this call without you:\nFetch a page.", (try messageParts(a, &it))[0]);
}
