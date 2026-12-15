//! The call harness places to the owner's own phone when an urgent alert
//! comes to its `call` step: what is said, and what the owner's words or
//! keys mean. Nothing here acts; the core does (`Core.Ring`).
//!
//! An answer is taken from a short, plain yes or no only. Anything else
//! is asked again: a call is a poor place to guess an approval.
const std = @import("std");
const inbox = @import("inbox.zig");

pub const Lang = enum {
    en,
    pl,

    /// From Twilio's tag (`pl-PL`); anything else is English.
    pub fn of(tag: []const u8) Lang {
        return if (std.ascii.startsWithIgnoreCase(tag, "pl")) .pl else .en;
    }
};

/// Spoken by Twilio as the call is answered, before anything else: an AI
/// is on the line, and why it rings.
pub fn greeting(lang: Lang) []const u8 {
    return switch (lang) {
        .en => "Hello, this is your assistant, an AI. I'm calling because something urgent has had no answer.",
        .pl => "Dzień dobry, tu twój asystent, sztuczna inteligencja. Dzwonię, bo pilna sprawa czeka bez odpowiedzi.",
    };
}

/// One answer a call offers: its key on the phone, the item's choice it
/// is, and that choice's label.
pub const Option = struct { digit: u8, key: []const u8, label: []const u8 };

/// What a call can take as its answer.
pub const Ask = union(enum) {
    /// A post: saying one is on it.
    on_it,
    /// A question with a yes and a no: 1 and 2. Their labels say what
    /// each does ("Close the water main", "Leave it").
    yes_no: struct { yes: []const u8, no: []const u8, yes_label: []const u8 = "", no_label: []const u8 = "" },
    /// A question with its own choices: 1 to 4.
    choices: []const Option,
    /// A question a call can't answer (it takes words, or has choices of
    /// another kind): read out only.
    read_only,
};

const numbered = [_][]const u8{ "1", "2", "3", "4" };

/// What a call offers for an item's choices; a post (no item) is `.on_it`.
/// An approval is its once and its deny: never "always" by phone.
pub fn askOf(a: std.mem.Allocator, choices: []const inbox.Choice) !Ask {
    const has = struct {
        fn f(list: []const inbox.Choice, key: []const u8) bool {
            for (list) |ch| if (std.mem.eql(u8, ch.key, key)) return true;
            return false;
        }
    }.f;
    for ([_][2][]const u8{ .{ "approve", "deny" }, .{ "once", "deny" }, .{ "use", "drop" } }) |pair| {
        if (!has(choices, pair[0]) or !has(choices, pair[1])) continue;
        var yn: Ask = .{ .yes_no = .{ .yes = pair[0], .no = pair[1] } };
        for (choices) |ch| {
            if (std.mem.eql(u8, ch.key, pair[0])) yn.yes_no.yes_label = ch.label;
            if (std.mem.eql(u8, ch.key, pair[1])) yn.yes_no.no_label = ch.label;
        }
        return yn;
    }
    var out: std.ArrayList(Option) = .empty;
    for (choices, 0..) |ch, i| {
        if (i >= numbered.len or !std.mem.eql(u8, ch.key, numbered[i]) or ch.label.len == 0) return .read_only;
        try out.append(a, .{ .digit = '1' + @as(u8, @intCast(i)), .key = ch.key, .label = ch.label });
    }
    if (out.items.len < 2) return .read_only;
    return .{ .choices = out.items };
}

/// How to answer, said after the question and again when an answer was
/// not understood.
pub fn how(a: std.mem.Allocator, lang: Lang, ask: Ask) ![]const u8 {
    switch (ask) {
        .on_it => return switch (lang) {
            .en => "Say you're on it, or press 1, and I'll stop passing it on.",
            .pl => "Powiedz, że się tym zajmiesz, albo naciśnij 1, a przestanę to przekazywać dalej.",
        },
        .yes_no => |yn| {
            const yes = std.mem.trimEnd(u8, yn.yes_label, " .");
            const no = std.mem.trimEnd(u8, yn.no_label, " .");
            if (yes.len == 0 or no.len == 0) return switch (lang) {
                .en => "Say yes or no, or press 1 for yes, 2 for no.",
                .pl => "Powiedz tak albo nie, albo naciśnij 1 na tak, 2 na nie.",
            };
            return switch (lang) {
                .en => std.fmt.allocPrint(a, "Say yes, or press 1, for: {s}. Say no, or press 2, for: {s}.", .{ yes, no }),
                .pl => std.fmt.allocPrint(a, "Powiedz tak albo naciśnij 1: {s}. Powiedz nie albo naciśnij 2: {s}.", .{ yes, no }),
            };
        },
        .choices => |list| {
            var out: std.ArrayList(u8) = .empty;
            for (list) |o| {
                const label = std.mem.trimEnd(u8, o.label, " .");
                switch (lang) {
                    .en => try out.print(a, "Press {c} for {s}. ", .{ o.digit, label }),
                    .pl => try out.print(a, "Naciśnij {c}: {s}. ", .{ o.digit, label }),
                }
            }
            try out.appendSlice(a, switch (lang) {
                .en => "Or say the one you want.",
                .pl => "Albo powiedz, którą wybierasz.",
            });
            return out.items;
        },
        .read_only => return switch (lang) {
            .en => "It needs an answer in your own words, so it waits in your chat. Goodbye.",
            .pl => "Potrzebuje odpowiedzi własnymi słowami, więc czeka na czacie. Do usłyszenia.",
        },
    }
}

/// The first words after the greeting: the alert's text (already made for
/// the ear) and how to answer. A private one is not read out on a phone.
pub fn opening(a: std.mem.Allocator, lang: Lang, text: []const u8, private: bool, ask: Ask) ![]const u8 {
    if (private) return a.dupe(u8, switch (lang) {
        .en => "It is marked private, so I won't read it on the phone. It waits in your chat. Goodbye.",
        .pl => "Jest oznaczona jako prywatna, więc nie przeczytam jej przez telefon. Czeka na czacie. Do usłyszenia.",
    });
    const body = std.mem.trim(u8, text, " \t\r\n");
    const stop: []const u8 = if (body.len == 0 or std.mem.indexOfScalar(u8, ".?!", body[body.len - 1]) != null) "" else ".";
    return std.fmt.allocPrint(a, "{s}{s} {s}", .{ body, stop, try how(a, lang, ask) });
}

/// Whether the opening is all the call has to say.
pub fn opensAndEnds(private: bool, ask: Ask) bool {
    return private or ask == .read_only;
}

pub const Heard = union(enum) {
    /// The item's choice (its key), or for a post: on it.
    pick: []const u8,
    /// A plain no to a post: nothing changes.
    not_now,
    /// "Say that again".
    again,
    unclear,
};

/// The key a post's "I'm on it" is told as.
pub const on_it_key = "onit";

/// A key pressed. 9 and * say it again.
pub fn pressed(ask: Ask, digit: u8) Heard {
    if (digit == '9' or digit == '*') return .again;
    switch (ask) {
        .on_it => return if (digit == '1') .{ .pick = on_it_key } else .unclear,
        .yes_no => |yn| return switch (digit) {
            '1' => .{ .pick = yn.yes },
            '2' => .{ .pick = yn.no },
            else => .unclear,
        },
        .choices => |list| {
            for (list) |o| if (o.digit == digit) return .{ .pick = o.key };
            return .unclear;
        },
        .read_only => return .unclear,
    }
}

/// The longest sentence an answer is taken from, in words.
const max_words = 6;

const yes_words = [_][]const u8{ "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "tak", "jasne", "dobrze", "zgoda" };
const yes_phrases = [_][]const u8{ "go ahead", "do it", "please do", "zrób to" };
const no_words = [_][]const u8{ "no", "nope", "not", "don't", "dont", "never", "stop", "nie", "wait", "cancel" };
const on_it_phrases = [_][]const u8{ "on it", "got it", "i have it", "i've got it", "zajmę się", "zajme sie", "już idę", "mam to" };
const again_phrases = [_][]const u8{ "again", "repeat", "say that", "pardon", "jeszcze raz", "powtórz" };
const asking_words = [_][]const u8{ "what", "why", "who", "which", "when", "where", "how", "co", "dlaczego", "kto", "kiedy", "jak", "czy" };

/// Lower case, with everything that is not a letter, a digit or an
/// apostrophe made a space (bytes past ASCII are letters).
fn plain(a: std.mem.Allocator, said: []const u8) ![]u8 {
    const out = try a.alloc(u8, said.len);
    for (said, out) |c, *o| o.* = if (c >= 0x80 or std.ascii.isAlphanumeric(c) or c == '\'') std.ascii.toLower(c) else ' ';
    return out;
}

fn hasWord(text: []const u8, list: []const []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |w| for (list) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

/// `phrase` in `text`, at word edges.
fn hasPhrase(text: []const u8, phrase: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, phrase)) |i| : (from = i + 1) {
        const before = i == 0 or text[i - 1] == ' ';
        const after = i + phrase.len == text.len or text[i + phrase.len] == ' ';
        if (before and after) return true;
    }
    return false;
}

fn hasAny(text: []const u8, list: []const []const u8) bool {
    for (list) |p| if (hasPhrase(text, p)) return true;
    return false;
}

/// What the owner said. A yes is a short sentence with a yes in it, no
/// no in it, and no question; a no is a short one with a no in it. A
/// sentence with a yes word and a no word, a long one, or a question is
/// unclear.
pub fn heard(a: std.mem.Allocator, ask: Ask, said: []const u8) !Heard {
    const text = try plain(a, said);
    var words: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |_| words += 1;
    if (words == 0) return .unclear;
    if (hasAny(text, &again_phrases)) return .again;
    const asking = hasWord(text, &asking_words) or std.mem.indexOfScalar(u8, said, '?') != null;
    const no = hasWord(text, &no_words);
    const yes_word = hasWord(text, &yes_words);
    // "do not do it": a yes phrase with a no in it is a no
    const yes = yes_word or hasAny(text, &yes_phrases);
    const short = words <= max_words and !asking;
    switch (ask) {
        .on_it => {
            if (!short) return .unclear;
            if (no) return .not_now;
            if (yes or hasAny(text, &on_it_phrases)) return .{ .pick = on_it_key };
            return .unclear;
        },
        .yes_no => |yn| {
            if (!short or (yes_word and no)) return .unclear;
            if (no) return .{ .pick = yn.no };
            if (yes) return .{ .pick = yn.yes };
            return .unclear;
        },
        .choices => |list| {
            if (asking) return .unclear;
            // "one", "the second": not guessed. Its label's own words, and one label only.
            var found: ?[]const u8 = null;
            for (list) |o| {
                const label = std.mem.trim(u8, try plain(a, o.label), " ");
                if (label.len == 0 or !hasPhrase(text, label)) continue;
                if (found != null) return .unclear;
                found = o.key;
            }
            return if (found) |k| .{ .pick = k } else .unclear;
        },
        .read_only => return .unclear,
    }
}

pub const Line = enum { again_lead, unclear_lead, gave_up, there, left_open, on_it_noted, not_now, yes_done, no_done, chosen, closed_already, failed, answered_meanwhile };

/// The call's fixed lines.
pub fn line(lang: Lang, l: Line) []const u8 {
    return switch (lang) {
        .en => switch (l) {
            .again_lead => "Again:",
            .unclear_lead => "Sorry, I didn't catch that.",
            .gave_up => "I didn't catch an answer, so it stays open in your chat. Goodbye.",
            .there => "Are you there?",
            .left_open => "I'll leave it open in your chat. Goodbye.",
            .on_it_noted => "Thank you. I've noted that you're on it. Goodbye.",
            .not_now => "All right. It stays open, and I'll keep passing it on. Goodbye.",
            .yes_done => "All right, I'm going ahead. Goodbye.",
            .no_done => "All right, I won't. Goodbye.",
            .chosen => "Noted. Goodbye.",
            .closed_already => "That one has been answered already. Goodbye.",
            .failed => "I couldn't take that answer here. It stays open in your chat. Goodbye.",
            .answered_meanwhile => "It has been answered in the meantime, so there is nothing left to ask. Goodbye.",
        },
        .pl => switch (l) {
            .again_lead => "Jeszcze raz:",
            .unclear_lead => "Przepraszam, nie zrozumiałem.",
            .gave_up => "Nie usłyszałem odpowiedzi, więc sprawa czeka na czacie. Do usłyszenia.",
            .there => "Czy mnie słychać?",
            .left_open => "Zostawiam to otwarte na czacie. Do usłyszenia.",
            .on_it_noted => "Dziękuję. Zapisałem, że się tym zajmujesz. Do usłyszenia.",
            .not_now => "Dobrze. Sprawa zostaje otwarta i będę ją przekazywać dalej. Do usłyszenia.",
            .yes_done => "Dobrze, robię to. Do usłyszenia.",
            .no_done => "Dobrze, nie zrobię tego. Do usłyszenia.",
            .chosen => "Zapisane. Do usłyszenia.",
            .closed_already => "Na to już odpowiedziano. Do usłyszenia.",
            .failed => "Nie mogłem tu przyjąć tej odpowiedzi. Sprawa czeka na czacie. Do usłyszenia.",
            .answered_meanwhile => "W międzyczasie już na to odpowiedziano, więc nie ma o co pytać. Do usłyszenia.",
        },
    };
}

// ---- a call to harness (dial-in) ----

/// The longest message a caller leaves, in bytes: what was heard past it
/// is not kept.
pub const max_message = 1500;
/// A PIN is 6 to 8 digits.
pub const pin_min = 6;
pub const pin_max = 8;
/// Wrong PINs in one call before it ends, and in a row over calls before
/// the PIN is refused for `pin_lock_s`.
pub const pin_tries = 3;
pub const pin_fails = 5;
pub const pin_lock_s = 3600;

pub fn validPin(pin: []const u8) bool {
    if (pin.len < pin_min or pin.len > pin_max) return false;
    for (pin) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub const InLine = enum { hello, noted_first, noted, too_much, pin_ok, pin_wrong, pin_out, pin_locked, no_pin, there, bye, failed };

/// The fixed lines of a call to harness. The first says an AI answers.
pub fn inLine(lang: Lang, l: InLine) []const u8 {
    return switch (lang) {
        .en => switch (l) {
            .hello => "Hello, this is an assistant, an AI. You can leave a message now, and I'll pass it on.",
            .noted_first => "I have that. Say more if you like, or hang up when you're done.",
            .noted => "Noted.",
            .too_much => "That is as much as I can take in one message. I'll pass it on. Goodbye.",
            .pin_ok => "Thank you. What can I do for you?",
            .pin_wrong => "That is not it. Enter it again, then the hash key.",
            .pin_out => "That is not it. Goodbye.",
            .pin_locked => "The PIN is not taken for now. You can still leave a message.",
            .no_pin => "No PIN is set here. You can leave a message.",
            .there => "Are you still there?",
            .bye => "Goodbye.",
            .failed => "I couldn't do that just now.",
        },
        .pl => switch (l) {
            .hello => "Dzień dobry, tu asystent, sztuczna inteligencja. Możesz teraz zostawić wiadomość, przekażę ją.",
            .noted_first => "Mam to. Powiedz więcej, jeśli chcesz, albo rozłącz się, gdy skończysz.",
            .noted => "Zapisane.",
            .too_much => "Więcej w jednej wiadomości nie zmieszczę. Przekażę ją. Do usłyszenia.",
            .pin_ok => "Dziękuję. W czym mogę pomóc?",
            .pin_wrong => "To nie ten. Wpisz jeszcze raz i naciśnij krzyżyk.",
            .pin_out => "To nie ten. Do usłyszenia.",
            .pin_locked => "PIN nie jest teraz przyjmowany. Możesz zostawić wiadomość.",
            .no_pin => "Nie ustawiono tu PIN-u. Możesz zostawić wiadomość.",
            .there => "Jesteś tam jeszcze?",
            .bye => "Do usłyszenia.",
            .failed => "Nie udało mi się tego teraz zrobić.",
        },
    };
}

/// What is said once the PIN was right: how many questions wait for the
/// owner's answer (a number tells nothing private), then the floor.
pub fn afterPin(a: std.mem.Allocator, lang: Lang, open: usize) ![]const u8 {
    return switch (lang) {
        .en => switch (open) {
            0 => a.dupe(u8, "Thank you. Nothing waits for your answer. What can I do for you?"),
            1 => a.dupe(u8, "Thank you. One question waits for your answer in the chat. What can I do for you?"),
            else => std.fmt.allocPrint(a, "Thank you. {d} questions wait for your answer in the chat. What can I do for you?", .{open}),
        },
        .pl => switch (open) {
            0 => a.dupe(u8, "Dziękuję. Nic nie czeka na twoją odpowiedź. W czym mogę pomóc?"),
            1 => a.dupe(u8, "Dziękuję. Jedno pytanie czeka na twoją odpowiedź na czacie. W czym mogę pomóc?"),
            else => std.fmt.allocPrint(a, "Dziękuję. Pytań czekających na twoją odpowiedź na czacie: {d}. W czym mogę pomóc?", .{open}),
        },
    };
}

const bye_phrases = [_][]const u8{ "goodbye", "good bye", "bye", "that's all", "that is all", "thats all", "hang up", "do widzenia", "do usłyszenia", "to wszystko", "pa" };

/// "Goodbye", "That's all, thanks": a short sentence that ends the call.
pub fn saysGoodbye(a: std.mem.Allocator, said: []const u8) !bool {
    const text = try plain(a, said);
    var words: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |_| words += 1;
    return words > 0 and words <= 5 and hasAny(text, &bye_phrases);
}

/// A try call (`[phone] try_calls`): a call someone asked for on the try
/// page, to the number typed there. It opens with a practice alert, takes
/// its answer as a real one is taken, and then the person may talk to the
/// agent as a guest.
pub fn tryGreeting(lang: Lang) []const u8 {
    return switch (lang) {
        .en => "Hello, this is a demonstration call from a home assistant, an AI. Someone asked for it on the web for this number. This is how I ring when something urgent has had no answer.",
        .pl => "Dzień dobry, to pokazowe połączenie od asystenta domowego, sztucznej inteligencji. Ktoś poprosił o nie w sieci, podając ten numer. Tak dzwonię, gdy pilna sprawa czeka bez odpowiedzi.",
    };
}

pub const TryLine = enum { on_it, not_now, gave_up };

/// What a try call says once its practice alert had its answer.
pub fn tryLine(lang: Lang, l: TryLine) []const u8 {
    return switch (lang) {
        .en => switch (l) {
            .on_it => "Thank you. With a real alert I'd now note that you're on it and stop passing it on. This home is made up. Ask me about it if you like, or say goodbye.",
            .not_now => "All right. A real alert would stay open and go to the next person. This home is made up. Ask me about it if you like, or say goodbye.",
            .gave_up => "I didn't catch an answer, so a real alert would stay open. This home is made up. Ask me about it if you like, or say goodbye.",
        },
        .pl => switch (l) {
            .on_it => "Dziękuję. Przy prawdziwym alarmie zostałoby teraz zapisane, że się tym zajmujesz, i nikt więcej nie byłby powiadamiany. Ten dom jest zmyślony. Zapytaj mnie o niego, jeśli chcesz, albo powiedz do widzenia.",
            .not_now => "Dobrze. Prawdziwy alarm pozostałby otwarty i trafiłby do następnej osoby. Ten dom jest zmyślony. Zapytaj mnie o niego, jeśli chcesz, albo powiedz do widzenia.",
            .gave_up => "Nie udało się usłyszeć odpowiedzi, więc prawdziwy alarm pozostałby otwarty. Ten dom jest zmyślony. Zapytaj mnie o niego, jeśli chcesz, albo powiedz do widzenia.",
        },
    };
}

/// A number typed on the try page as Twilio takes it: `+` and 8 to 15
/// digits, written into `buf`. Spaces, dashes, dots and brackets between
/// the digits are dropped; anything else, or no `+`, is no number.
pub fn tryNumber(buf: *[16]u8, typed: []const u8) ?[]const u8 {
    const v = std.mem.trim(u8, typed, " \t\r\n");
    if (v.len < 2 or v[0] != '+') return null;
    buf[0] = '+';
    var n: usize = 1;
    for (v[1..]) |ch| switch (ch) {
        '0'...'9' => {
            if (n >= buf.len) return null;
            buf[n] = ch;
            n += 1;
        },
        ' ', '-', '.', '(', ')' => {},
        else => return null,
    };
    if (n - 1 < 8 or buf[1] == '0') return null;
    return buf[0..n];
}

/// Whether `number` begins with one of `prefixes` (`+1, +48`). Numbers
/// that cost the called or the caller more than a call (+1 900, +1 976)
/// are never rung.
pub fn tryAllowed(number: []const u8, prefixes: []const u8) bool {
    for ([_][]const u8{ "+1900", "+1976" }) |no| if (std.mem.startsWith(u8, number, no)) return false;
    var it = std.mem.tokenizeAny(u8, prefixes, ", ");
    while (it.next()) |p| if (std.mem.startsWith(u8, number, p)) return true;
    return false;
}

/// `[phone] try_prefixes` as it must be written: one to eight entries,
/// each `+` and one to eight digits.
pub fn validPrefixes(prefixes: []const u8) bool {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, prefixes, ", ");
    while (it.next()) |p| : (n += 1) {
        if (p.len < 2 or p.len > 9 or p[0] != '+') return false;
        for (p[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    return n >= 1 and n <= 8;
}

/// The value of `name` in a form's body (`application/x-www-form-urlencoded`),
/// decoded; null when it is not there or not well formed.
pub fn formValue(a: std.mem.Allocator, body: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const raw = pair[eq + 1 ..];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) switch (raw[i]) {
            '+' => try out.append(a, ' '),
            '%' => {
                if (i + 2 >= raw.len) return null;
                const b = std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch return null;
                try out.append(a, b);
                i += 2;
            },
            else => |ch| try out.append(a, ch),
        };
        return out.items;
    }
    return null;
}

/// The try page: what the call is, the number and the code asked for,
/// and `note` (what came of the last request) above them. `note` is
/// harness's own words; it is escaped all the same.
pub fn tryPage(out: *std.ArrayList(u8), a: std.mem.Allocator, note: ?[]const u8) !void {
    try out.appendSlice(a,
        \\<!doctype html>
        \\<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        \\<meta name="robots" content="noindex"><title>Try a call from the butler</title>
        \\<style>body{font:16px/1.5 system-ui,sans-serif;max-width:34rem;margin:2rem auto;padding:0 1rem;color:#1b1b1b;background:#fff}
        \\label{display:block;margin-top:1rem;font-weight:600}input{font:inherit;padding:.5rem;width:100%;box-sizing:border-box}
        \\button{font:inherit;margin-top:1.25rem;padding:.6rem 1.2rem}.note{padding:.75rem 1rem;border-left:4px solid #555;background:#f2f2f2}
        \\small{color:#444}</style></head><body>
        \\<h1>Try a call from the butler</h1>
        \\
    );
    if (note) |n| {
        try out.appendSlice(a, "<p class=\"note\" role=\"status\">");
        for (n) |ch| switch (ch) {
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '&' => try out.appendSlice(a, "&amp;"),
            '"' => try out.appendSlice(a, "&quot;"),
            else => try out.append(a, ch),
        };
        try out.appendSlice(a, "</p>\n");
    }
    try out.appendSlice(a,
        \\<p>An AI assistant rings the number you give, once, about a practice alert in a made-up home.
        \\Say you're on it, or press 1. After that you can ask it about the home, and say goodbye to end.
        \\Nothing here is a real home or a real alarm.</p>
        \\<form method="post" autocomplete="off">
        \\<label for="number">Your own phone number</label>
        \\<input id="number" name="number" type="tel" inputmode="tel" required maxlength="24" placeholder="+1 555 010 0123">
        \\<small>With the country code. Give only a number that is yours: it is rung right away. It is kept for the call and for today's count, and logged by its last four digits.</small>
        \\<label for="code">Code</label>
        \\<input id="code" name="code" type="password" required maxlength="64">
        \\<small>You got it with the link to this page.</small>
        \\<button type="submit">Ring me</button>
        \\</form></body></html>
        \\
    );
}

/// A number's last four digits, for the log and the chat.
pub fn lastFour(number: []const u8) []const u8 {
    return number[number.len -| 4..];
}

const t = std.testing;

test "an_approval_is_yes_or_no_by_phone_and_a_question_its_own_choices" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const approval = try askOf(a, &.{ .{ .key = "once", .label = "Allow once" }, .{ .key = "day", .label = "Allow 24 h" }, .{ .key = "always", .label = "Always" }, .{ .key = "deny", .label = "Deny" } });
    try t.expectEqualStrings("once", approval.yes_no.yes);
    try t.expectEqualStrings("deny", approval.yes_no.no);
    const confirm = try askOf(a, &.{ .{ .key = "approve", .label = "Lock it" }, .{ .key = "deny", .label = "Leave it" } });
    try t.expectEqualStrings("approve", confirm.yes_no.yes);
    try t.expectEqualStrings("Say yes, or press 1, for: Lock it. Say no, or press 2, for: Leave it.", try how(a, .en, confirm));
    const q = try askOf(a, &.{ .{ .key = "1", .label = "Lock the car" }, .{ .key = "2", .label = "Leave it open" } });
    try t.expectEqual(2, q.choices.len);
    try t.expectEqual('2', q.choices[1].digit);
    // words wanted, one choice, or keys of another kind: read out only
    try t.expect(try askOf(a, &.{}) == .read_only);
    try t.expect(try askOf(a, &.{.{ .key = "done", .label = "Done" }}) == .read_only);
    try t.expect(try askOf(a, &.{ .{ .key = "on", .label = "Turn on" }, .{ .key = "later", .label = "Later" } }) == .read_only);
    try t.expectEqualStrings("Press 1 for Lock the car. Press 2 for Leave it open. Or say the one you want.", try how(a, .en, q));
}

test "the_opening_reads_the_alert_and_says_how_to_answer_and_keeps_a_private_one_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const yn: Ask = .{ .yes_no = .{ .yes = "approve", .no = "deny" } };
    try t.expectEqualStrings("The car is unlocked. Shall I lock it? Say yes or no, or press 1 for yes, 2 for no.", try opening(a, .en, "The car is unlocked. Shall I lock it?", false, yn));
    try t.expectEqualStrings("Water under the kitchen sink. Say you're on it, or press 1, and I'll stop passing it on.", try opening(a, .en, "Water under the kitchen sink", false, .on_it));
    const kept = try opening(a, .en, "Your test result is in.", true, yn);
    try t.expect(std.mem.indexOf(u8, kept, "test result") == null);
    try t.expect(opensAndEnds(true, yn) and opensAndEnds(false, .read_only) and !opensAndEnds(false, yn));
    try t.expect(std.mem.indexOf(u8, greeting(.en), "an AI") != null);
    try t.expect(std.mem.indexOf(u8, greeting(.pl), "sztuczna inteligencja") != null);
    try t.expectEqual(Lang.pl, Lang.of("pl-PL"));
    try t.expectEqual(Lang.en, Lang.of("de-DE"));
}

test "only_a_short_plain_yes_or_no_answers_a_question" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const yn: Ask = .{ .yes_no = .{ .yes = "approve", .no = "deny" } };
    for ([_][]const u8{ "Yes.", "yes please", "Yeah, go ahead.", "OK", "Sure, do it", "Tak.", "tak, proszę" }) |said| {
        const got = try heard(a, yn, said);
        if (got != .pick or !std.mem.eql(u8, got.pick, "approve")) {
            std.debug.print("not a yes: {s}\n", .{said});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "No.", "no thanks", "Don't.", "Nope", "do not do it", "Nie.", "Wait", "please don't" }) |said| {
        const got = try heard(a, yn, said);
        if (got != .pick or !std.mem.eql(u8, got.pick, "deny")) {
            std.debug.print("not a no: {s}\n", .{said});
            return error.TestUnexpectedResult;
        }
    }
    // a question, a long sentence, both at once, something else: asked again
    for ([_][]const u8{ "What do you mean?", "why", "yes or no", "yes no wait", "", "...", "I am in a meeting right now so please just handle it yes", "the weather is nice", "Is anyone home", "know", "yesterday" }) |said| {
        if (try heard(a, yn, said) != .unclear) {
            std.debug.print("taken as an answer: {s}\n", .{said});
            return error.TestUnexpectedResult;
        }
    }
    try t.expect(try heard(a, yn, "Say that again") == .again);
    try t.expect(try heard(a, yn, "repeat please") == .again);
    try t.expect(try heard(a, yn, "Jeszcze raz") == .again);
}

test "a_post_takes_on_it_and_a_question_with_choices_its_labels_own_words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "I'm on it", "On it.", "Got it", "yes", "ok" }) |said| {
        const got = try heard(a, .on_it, said);
        try t.expect(got == .pick and std.mem.eql(u8, got.pick, on_it_key));
    }
    try t.expect(try heard(a, .on_it, "no") == .not_now);
    try t.expect(try heard(a, .on_it, "what is on it?") == .unclear);
    const q = try askOf(a, &.{ .{ .key = "1", .label = "Lock the car" }, .{ .key = "2", .label = "Leave it open." } });
    try t.expectEqualStrings("1", (try heard(a, q, "Lock the car, please.")).pick);
    try t.expectEqualStrings("2", (try heard(a, q, "leave it open")).pick);
    try t.expect(try heard(a, q, "yes") == .unclear);
    try t.expect(try heard(a, q, "lock the car or leave it open") == .unclear);
    try t.expect(try heard(a, q, "unlock the car") == .unclear);
}

test "a_try_number_is_plus_and_digits_from_an_allowed_country_and_never_a_premium_one" {
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("+15550100123", tryNumber(&buf, " +1 (555) 010-0123 ").?);
    try t.expectEqualStrings("+48600100200", tryNumber(&buf, "+48 600.100.200").?);
    for ([_][]const u8{ "", "+", "15550100123", "+1555", "+1 555 010 0123 4567 89", "+1555010x123", "+05550100123", "+1555;0100123" }) |bad|
        try t.expect(tryNumber(&buf, bad) == null);
    try t.expect(tryAllowed("+15550100123", "+1"));
    try t.expect(tryAllowed("+48600100200", "+1, +48"));
    try t.expect(!tryAllowed("+48600100200", "+1"));
    try t.expect(!tryAllowed("+19005550100", "+1"));
    try t.expect(!tryAllowed("+19765550100", "+1, +48"));
    try t.expect(validPrefixes("+1") and validPrefixes("+1, +48,+44"));
    for ([_][]const u8{ "", "1", "+", "+1x", "+123456789", "+1,+2,+3,+4,+5,+6,+7,+8,+9" }) |bad| try t.expect(!validPrefixes(bad));
}

test "a_forms_values_are_decoded_and_the_try_page_escapes_its_note" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "number=%2B1+555+010+0123&code=a%26b%3Dc";
    try t.expectEqualStrings("+1 555 010 0123", (try formValue(a, body, "number")).?);
    try t.expectEqualStrings("a&b=c", (try formValue(a, body, "code")).?);
    try t.expect((try formValue(a, body, "cod")) == null);
    try t.expect((try formValue(a, "code=%2", "code")) == null);
    try t.expect((try formValue(a, "code=%zz", "code")) == null);
    var out: std.ArrayList(u8) = .empty;
    try tryPage(&out, a, "a <b> & \"c\"");
    try t.expect(std.mem.indexOf(u8, out.items, "a &lt;b&gt; &amp; &quot;c&quot;") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "<form method=\"post\"") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "an AI") == null and std.mem.indexOf(u8, out.items, "An AI assistant") != null);
    // every try line says the home is made up, in both languages
    for ([_]Lang{ .en, .pl }) |l| {
        try t.expect(std.mem.indexOf(u8, tryGreeting(l), if (l == .en) "an AI" else "sztucznej inteligencji") != null);
        for ([_]TryLine{ .on_it, .not_now, .gave_up }) |x|
            try t.expect(std.mem.indexOf(u8, tryLine(l, x), if (l == .en) "made up" else "zmyślony") != null);
    }
}

test "a_pin_is_six_to_eight_digits_and_a_short_goodbye_ends_a_call" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(validPin("123456") and validPin("12345678"));
    for ([_][]const u8{ "", "12345", "123456789", "12345a", "12 456" }) |bad| try t.expect(!validPin(bad));
    for ([_][]const u8{ "Goodbye.", "Bye!", "That's all, thanks.", "OK, bye", "Do widzenia" }) |said| try t.expect(try saysGoodbye(a, said));
    for ([_][]const u8{ "", "Tell Anna goodbye from me when she comes home tonight", "Is the bypass open?", "pay the bill" }) |said| try t.expect(!try saysGoodbye(a, said));
    try t.expectEqualStrings("Thank you. 3 questions wait for your answer in the chat. What can I do for you?", try afterPin(a, .en, 3));
    try t.expect(std.mem.indexOf(u8, try afterPin(a, .en, 0), "Nothing waits") != null);
    try t.expect(std.mem.indexOf(u8, try afterPin(a, .pl, 1), "Jedno pytanie") != null);
    try t.expect(std.mem.indexOf(u8, inLine(.en, .hello), "an AI") != null);
    try t.expect(std.mem.indexOf(u8, inLine(.pl, .hello), "sztuczna inteligencja") != null);
}

test "keys_answer_too_and_nine_says_it_again" {
    const yn: Ask = .{ .yes_no = .{ .yes = "once", .no = "deny" } };
    try t.expectEqualStrings("once", pressed(yn, '1').pick);
    try t.expectEqualStrings("deny", pressed(yn, '2').pick);
    try t.expect(pressed(yn, '3') == .unclear);
    try t.expect(pressed(yn, '9') == .again and pressed(yn, '*') == .again);
    try t.expectEqualStrings(on_it_key, pressed(.on_it, '1').pick);
    try t.expect(pressed(.on_it, '2') == .unclear);
    const opts = [_]Option{ .{ .digit = '1', .key = "1", .label = "A" }, .{ .digit = '2', .key = "2", .label = "B" } };
    try t.expectEqualStrings("2", pressed(.{ .choices = &opts }, '2').pick);
    try t.expect(pressed(.{ .choices = &opts }, '3') == .unclear);
    try t.expect(pressed(.read_only, '1') == .unclear);
    try t.expectEqualStrings("0001", lastFour("+15550100001"));
}
