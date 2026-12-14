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
