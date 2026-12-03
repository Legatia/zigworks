//! The rules that do not depend on how a call is carried: the sentences the
//! tool itself speaks, the question it answers itself, and the numbers that
//! are never called.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Said by the tool before it ends a call, unless the other side has
/// already hung up.
pub const goodbye = "Thank you for your time. Goodbye.";

/// Said by the tool when it cannot go on: the carrier failed, or whatever
/// was driving the call went away.
pub const cant_continue = "I can't continue this call. Goodbye.";

pub const max_say_bytes = 600;
pub const max_shown_bytes = 1000;

/// The first thing said in every call. The tool says it; the model does
/// not compose it and no setting leaves it out.
pub fn opening(a: Allocator, name: []const u8, callback: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "This is an AI assistant calling on behalf of {s}. I will take notes of this call for {s}. You can call {s} back on {s}.", .{ name, name, name, callback });
}

/// The tool's own answer to "are you a robot?".
pub fn yesAi(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "Yes, I am an AI assistant calling on behalf of {s}.", .{name});
}

/// Lower-case words separated by single spaces, with a space at each end:
/// "You're a BOT, aren't you?" as " youre a bot arent you ". At most 1000
/// bytes are looked at.
fn words(buf: *[1002]u8, s: []const u8) []const u8 {
    var n: usize = 1;
    buf[0] = ' ';
    for (s[0..@min(s.len, 1000)]) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            buf[n] = std.ascii.toLower(c);
            n += 1;
        } else if (c == '\'' or c == 0xe2 or c == 0x80 or c == 0x99) {
            // an apostrophe, straight or curly (U+2019), joins: you're = youre
        } else if (buf[n - 1] != ' ') {
            buf[n] = ' ';
            n += 1;
        }
    }
    if (buf[n - 1] != ' ') {
        buf[n] = ' ';
        n += 1;
    }
    return buf[0..n];
}

fn hasWords(text: []const u8, phrase: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, phrase)) |at| : (i = at + 1) {
        if (text[at - 1] == ' ' and text[at + phrase.len] == ' ') return true;
    }
    return false;
}

// English only for now. A question is taken to ask "is this a machine?"
// when it has one phrase from each list. Being wrong the other way costs a
// true sentence said once too often.
const ask_cues = [_][]const u8{ "are you", "r u", "you are", "youre", "is this", "is that", "is it", "this is", "am i", "are we", "talking to", "talking with", "speaking to", "speaking with" };
const ask_things = [_][]const u8{ "robot", "bot", "chatbot", "ai", "a i", "machine", "computer", "automated", "recording", "artificial", "human", "real person", "live person", "actual person", "a person" };

/// Whether what was heard asks if the caller is a robot, an AI, a machine
/// or a real person.
pub fn asksIfAi(heard: []const u8) bool {
    var buf: [1002]u8 = undefined;
    const text = words(&buf, heard);
    const cue = for (ask_cues) |c| {
        if (hasWords(text, c)) break true;
    } else false;
    if (!cue) return false;
    for (ask_things) |t| if (hasWords(text, t)) return true;
    return false;
}

const deny_subjects = [_][]const u8{ "i am", "im", "this is" };
const deny_claims = [_][]const u8{ "human", "a human", "a real person", "a live person", "a person", "real", "not a robot", "not a bot", "not an ai", "not ai", "not a machine", "not a computer", "not a recording", "not automated", "not artificial" };

/// Whether a sentence the model wants said claims to be a person or denies
/// being an AI. A short list in English: it catches the plain ways of
/// saying it, not every way.
pub fn deniesAi(said: []const u8) bool {
    var buf: [1002]u8 = undefined;
    const text = words(&buf, said);
    var pbuf: [64]u8 = undefined;
    for (deny_subjects) |s| for (deny_claims) |c| {
        const phrase = std.fmt.bufPrint(&pbuf, "{s} {s}", .{ s, c }) catch unreachable;
        if (hasWords(text, phrase)) return true;
    };
    return false;
}

/// "+386 1 000-01-01" as "+38610000101"; null when it isn't written in
/// international form: a +, then 1 to 15 digits that do not start with 0.
/// (Whether such a number may be called is `neverCalled`'s question.)
pub fn number(a: Allocator, raw: []const u8) !?[]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (std.mem.trim(u8, raw, " \t")) |c| switch (c) {
        ' ', '-', '(', ')', '.' => {},
        '+' => if (o.items.len == 0) try o.append(a, c) else return null,
        '0'...'9' => try o.append(a, c),
        else => return null,
    };
    if (o.items.len < 2 or o.items.len > 16 or o.items[0] != '+' or o.items[1] == '0') return null;
    return o.items;
}

/// All of +1 is treated as the United States (it is also Canada and much of
/// the Caribbean): the stricter reading.
pub fn plusOne(num: []const u8) bool {
    return std.mem.startsWith(u8, num, "+1");
}

/// Fewer digits than this after the + and the number can't be told from a
/// short code. Some real numbers in small countries are shorter; they are
/// refused too.
pub const min_digits = 10;

const why_emergency = "it is an emergency number or a helpline short code";
const why_short = "it is too short to tell from a short code or an emergency number";
const why_premium = "it is a premium-rate number";
const why_costly = "it is a satellite or international-network number, billed at high rates";
const why_not_subscriber = "it is not a subscriber's number in +1 (ten digits, area code and exchange from 2 to 9, neither ending in 11)";

/// Emergency and helpline numbers, as dialled inside a country. A number
/// is refused when what follows a country code of one, two or three digits
/// (or the whole number) is one of these.
const emergency = [_][]const u8{
    "112", // European Union, and GSM phones everywhere
    "911", // United States, Canada
    "999", // United Kingdom, Ireland and others
    "000", // Australia
    "111", // New Zealand; the health line in the United Kingdom
    "110", // police: Germany, Japan
    "113", // police: Slovenia
    "119", // fire and ambulance: Japan, South Korea
    "100", // police: India, Belgium
    "101", // fire: India; the police's non-emergency line in the United Kingdom
    "102", // ambulance: India
    "108", // ambulance: India
    "15", // medical: France
    "17", // police: France
    "18", // fire: France
    "117", // police: Switzerland
    "118", // fire: Switzerland; medical: Italy
    "122", // fire: Austria
    "133", // police: Austria
    "144", // ambulance: Austria, Switzerland
    "190", // police: Brazil
    "192", // ambulance: Brazil
    "193", // fire: Brazil
    "988", // crisis line: United States
};

/// Number ranges that are never called, by the digits a number starts with
/// (country code first). Partial: these are the ranges I know, written from
/// memory and not checked against each country's numbering plan.
const Range = struct { digits: []const u8, why: []const u8 };
const ranges = [_]Range{
    .{ .digits = "979", .why = why_premium }, // international premium rate (+979)
    .{ .digits = "449", .why = why_premium }, // United Kingdom: 09
    .{ .digits = "4470", .why = why_premium }, // United Kingdom: 070 personal numbers, charged like premium rate
    .{ .digits = "4484", .why = why_premium }, // United Kingdom: 084, with a service charge
    .{ .digits = "4487", .why = why_premium }, // United Kingdom: 087, with a service charge
    .{ .digits = "38690", .why = why_premium }, // Slovenia: 090
    .{ .digits = "38689", .why = why_premium }, // Slovenia: 089 (unsure what it carries; refused)
    .{ .digits = "49900", .why = why_premium }, // Germany: 0900
    .{ .digits = "49137", .why = why_premium }, // Germany: 0137 televoting
    .{ .digits = "43900", .why = why_premium }, // Austria: 0900
    .{ .digits = "43901", .why = why_premium }, // Austria: 0901
    .{ .digits = "4393", .why = why_premium }, // Austria: 0930, 0931, 0939
    .{ .digits = "41900", .why = why_premium }, // Switzerland: 0900
    .{ .digits = "41901", .why = why_premium }, // Switzerland: 0901
    .{ .digits = "41906", .why = why_premium }, // Switzerland: 0906
    .{ .digits = "3389", .why = why_premium }, // France: 089
    .{ .digits = "3989", .why = why_premium }, // Italy: 89x
    .{ .digits = "34803", .why = why_premium }, // Spain: 803
    .{ .digits = "34806", .why = why_premium }, // Spain: 806
    .{ .digits = "34807", .why = why_premium }, // Spain: 807
    .{ .digits = "34905", .why = why_premium }, // Spain: 905 televoting
    .{ .digits = "3190", .why = why_premium }, // Netherlands: 0900, 0906, 0909
    .{ .digits = "3290", .why = why_premium }, // Belgium: 090x
    .{ .digits = "4590", .why = why_premium }, // Denmark: 90
    .{ .digits = "47820", .why = why_premium }, // Norway: 820
    .{ .digits = "47829", .why = why_premium }, // Norway: 829
    .{ .digits = "46900", .why = why_premium }, // Sweden: 0900
    .{ .digits = "46939", .why = why_premium }, // Sweden: 0939
    .{ .digits = "46944", .why = why_premium }, // Sweden: 0944
    .{ .digits = "358600", .why = why_premium }, // Finland: 0600
    .{ .digits = "358700", .why = why_premium }, // Finland: 0700
    .{ .digits = "35315", .why = why_premium }, // Ireland: 15xx
    .{ .digits = "4870", .why = why_premium }, // Poland: 70x
    .{ .digits = "42090", .why = why_premium }, // Czechia: 90x
    .{ .digits = "3690", .why = why_premium }, // Hungary: 06 90
    .{ .digits = "3691", .why = why_premium }, // Hungary: 06 91
    .{ .digits = "38560", .why = why_premium }, // Croatia: 060
    .{ .digits = "3090", .why = why_premium }, // Greece: 901, 909
    .{ .digits = "6119", .why = why_premium }, // Australia: 19xx
    .{ .digits = "64900", .why = why_premium }, // New Zealand: 0900
    .{ .digits = "870", .why = why_costly }, // Inmarsat
    .{ .digits = "881", .why = why_costly }, // satellite phones
    .{ .digits = "882", .why = why_costly }, // international networks
    .{ .digits = "883", .why = why_costly }, // international networks
};

/// Why a number is never called even when it is listed, or null. `num` is
/// in the form `number` gives. Refuses when unsure.
pub fn neverCalled(num: []const u8) ?[]const u8 {
    if (num.len < 2 or num[0] != '+') return "it is not written in international form";
    const digits = num[1..];
    var cc: usize = 0;
    while (cc <= 3 and cc < digits.len) : (cc += 1) {
        var rest = digits[cc..];
        var tries: usize = 0;
        // as dialled, and without the 0 some countries put in front
        while (tries < 2) : (tries += 1) {
            for (emergency) |e| if (std.mem.eql(u8, rest, e)) return why_emergency;
            // 116 000, 116 111, 116 123 …: the European helpline numbers
            if (rest.len == 6 and std.mem.startsWith(u8, rest, "116")) return why_emergency;
            if (rest.len < 2 or rest[0] != '0') break;
            rest = rest[1..];
        }
    }
    if (digits.len < min_digits) return why_short;
    if (digits[0] == '1') {
        // +1: area code, exchange, four digits
        if (digits.len != 11) return why_not_subscriber;
        const area = digits[1..4];
        const exchange = digits[4..7];
        if (area[0] < '2' or exchange[0] < '2') return why_not_subscriber;
        if (std.mem.eql(u8, area[1..], "11") or std.mem.eql(u8, exchange[1..], "11")) return why_not_subscriber;
        if (std.mem.eql(u8, area, "900")) return why_premium; // 900: pay-per-call
        if (std.mem.eql(u8, exchange, "976")) return why_premium; // 976: pay-per-call in a local exchange
    }
    for (ranges) |r| if (std.mem.startsWith(u8, digits, r.digits)) return r.why;
    return null;
}

fn plain(c: u21) bool {
    return c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0) and !(c >= 0x200b and c <= 0x200f) and
        !(c >= 0x2028 and c <= 0x202e) and !(c >= 0x2066 and c <= 0x2069) and c != 0xfeff;
}

/// Why a sentence may not be said (or written as a purpose or a name), or
/// null: one line of ordinary text, at most 600 bytes.
pub fn unsayable(s: []const u8) ?[]const u8 {
    if (std.mem.trim(u8, s, " \t\r\n").len == 0) return "there is nothing to say";
    if (s.len > max_say_bytes) return "it is longer than 600 bytes; say it in parts";
    const view = std.unicode.Utf8View.init(s) catch return "it is not valid UTF-8";
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (!plain(c)) return "it has line breaks, control or invisible characters in it";
    return null;
}

/// What was heard, as text about it: in quotes, on one line, at most 1000
/// bytes, with nothing that isn't plainly printable.
pub fn shown(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '"');
    if (std.unicode.Utf8View.init(s)) |view| {
        var it = view.iterator();
        while (it.nextCodepointSlice()) |cp| {
            if (o.items.len + cp.len > max_shown_bytes) {
                try o.appendSlice(a, "…");
                break;
            }
            const c = std.unicode.utf8Decode(cp) catch unreachable;
            if (c == '\n') try o.appendSlice(a, " / ") else if (c == '"') try o.append(a, '\'') else if (c == '\r') {} else try o.appendSlice(a, if (plain(c)) cp else "?");
        }
    } else |_| try o.appendSlice(a, "(not text)");
    try o.append(a, '"');
    return o.items;
}

// ---- calls coming in ----

/// Said by the fixed script after the opening, when notes are taken.
pub const ask_message = "Please say who is calling and what it is about.";
/// The script's goodbye after it wrote something down.
pub const message_taken = "Thank you. I have written that down. Goodbye.";
/// The script's goodbye when nothing was heard.
pub const no_message = "I did not hear a message. Goodbye.";
/// Said when nothing is written down and no agent took the call.
pub const nobody_now = "Nobody can take your call right now. Please call again later. Goodbye.";

/// The first thing said in every call that is answered. The tool says it,
/// whole. `name` is the owner's, or null when the file says name = no.
/// That notes are taken is said exactly when they are.
pub fn answering(a: Allocator, name: ?[]const u8, notes: bool) ![]const u8 {
    const tail = if (notes) " I can take a message, and I will write down what you say." else "";
    if (name) |n| return std.fmt.allocPrint(a, "This is an AI assistant answering the phone for {s}.{s}", .{ n, tail });
    return std.fmt.allocPrint(a, "This is an AI assistant answering this phone.{s}", .{tail});
}

/// The tool's own answer to "are you a robot?" in a call that came in.
pub fn yesAiAnswering(a: Allocator, name: ?[]const u8) ![]const u8 {
    if (name) |n| return std.fmt.allocPrint(a, "Yes, I am an AI assistant answering the phone for {s}.", .{n});
    return "Yes, I am an AI assistant.";
}

/// Who is calling, as far as the caller id says. It can be forged.
pub const Caller = union(enum) {
    /// In international form, as +38610000101.
    number: []const u8,
    /// Digits in a national form (a leading 0): nobody's number here.
    local: []const u8,
    /// No number: withheld, or not a phone number at all.
    withheld,
};

const no_number_names = [_][]const u8{ "anonymous", "unavailable", "restricted", "private", "unknown" };

/// `user` and `host` are those of the address the provider named as the
/// caller's; `private` is whether the caller asked for privacy.
pub fn caller(a: Allocator, user: []const u8, host: []const u8, private: bool) !Caller {
    if (private or std.ascii.eqlIgnoreCase(host, "anonymous.invalid")) return .withheld;
    const end = std.mem.indexOfScalar(u8, user, ';') orelse user.len;
    const raw = std.mem.trim(u8, user[0..end], " \t");
    if (raw.len == 0 or raw.len > 40) return .withheld;
    for (no_number_names) |n| if (std.ascii.eqlIgnoreCase(raw, n)) return .withheld;
    var o: std.ArrayList(u8) = .empty;
    var plus = false;
    for (raw, 0..) |c, i| switch (c) {
        ' ', '-', '(', ')', '.' => {},
        '+' => if (i == 0) {
            plus = true;
        } else return .withheld,
        '0'...'9' => try o.append(a, c),
        else => return .withheld,
    };
    var digits: []const u8 = o.items;
    var international = plus;
    if (!plus and std.mem.startsWith(u8, digits, "00")) {
        digits = digits[2..];
        international = true;
    }
    if (digits.len == 0 or digits.len > 15) return .withheld;
    if (digits[0] == '0') return if (international) .withheld else .{ .local = digits };
    return .{ .number = try std.fmt.allocPrint(a, "+{s}", .{digits}) };
}

/// Whether a Privacy header asks that the caller not be named (RFC 3323:
/// user, header; RFC 3325: id).
pub fn privacyAsked(value: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, "; \t,");
    while (it.next()) |t| {
        if (std.ascii.eqlIgnoreCase(t, "id") or std.ascii.eqlIgnoreCase(t, "user") or std.ascii.eqlIgnoreCase(t, "header")) return true;
    }
    return false;
}

/// "08:00" as 480, "24:00" as 1440; null for anything else.
pub fn clockMinutes(s: []const u8) ?u16 {
    if (s.len != 5 or s[2] != ':') return null;
    const h = std.fmt.parseInt(u16, s[0..2], 10) catch return null;
    const m = std.fmt.parseInt(u16, s[3..5], 10) catch return null;
    if (m > 59 or h > 24 or (h == 24 and m != 0)) return null;
    return h * 60 + m;
}

/// Whether `now_ms` is within the hours `from_min` to `to_min` (minutes
/// of the day) on a clock `offset_min` ahead of UTC. Hours that end
/// before they start pass midnight.
pub fn withinHours(now_ms: i64, from_min: u16, to_min: u16, offset_min: i32) bool {
    const m: i64 = @mod(@divFloor(now_ms, 60_000) + offset_min, 24 * 60);
    if (from_min <= to_min) return m >= from_min and m < to_min;
    return m >= from_min or m < to_min;
}

/// Whose calls are answered.
pub const Who = enum { everyone, contacts, not_blocked };

/// Why a call was not answered. For the log; the caller is told nothing.
pub const Why = enum {
    hours,
    no_number,
    not_contact,
    blocked,

    pub fn text(w: Why) []const u8 {
        return switch (w) {
            .hours => "outside the hours",
            .no_number => "no caller id",
            .not_contact => "not a contact",
            .blocked => "blocked",
        };
    }
};

pub const Verdict = union(enum) { answer, refuse: Why };

pub const Question = struct {
    in_hours: bool,
    who: Who,
    /// The file's `anonymous`: a caller with no number is answered too.
    anonymous: bool,
    /// The caller id is a number in international form.
    has_number: bool,
    /// That number is a listed contact's.
    listed: bool,
    /// That number is on the blocked list.
    blocked: bool,
};

/// The owner's rules for a call that is ringing: the hours first, then
/// the number, then the list.
pub fn verdict(q: Question) Verdict {
    if (!q.in_hours) return .{ .refuse = .hours };
    if (!q.has_number) {
        // nobody without a number is a contact
        if (!q.anonymous or q.who == .contacts) return .{ .refuse = .no_number };
        return .answer;
    }
    return switch (q.who) {
        .everyone => .answer,
        .contacts => if (!q.listed) .{ .refuse = .not_contact } else if (q.blocked) .{ .refuse = .blocked } else .answer,
        .not_blocked => if (q.blocked) .{ .refuse = .blocked } else .answer,
    };
}

/// Why a line may not be said in a call that came in, or null: it has one
/// of the owner's numbers in it (as digits, however they are spaced), or
/// the owner's name when `hidden_name` is given.
pub fn leaks(said: []const u8, hidden_name: ?[]const u8, numbers: []const []const u8) ?[]const u8 {
    var buf: [max_say_bytes]u8 = undefined;
    var n: usize = 0;
    for (said) |c| if (std.ascii.isDigit(c) and n < buf.len) {
        buf[n] = c;
        n += 1;
    };
    for (numbers) |num| {
        // the last eight digits: the number without its country code, more or less
        const digits = std.mem.trimStart(u8, num, "+");
        if (digits.len < 6) continue;
        const tail = digits[digits.len - @min(digits.len, 8) ..];
        if (std.mem.indexOf(u8, buf[0..n], tail) != null) return "it has the owner's number in it, and a caller is not given that";
    }
    if (hidden_name) |name| {
        if (name.len > 0 and std.ascii.findIgnoreCase(said, name) != null) return "it has the owner's name in it, and the file says callers are not given that";
    }
    return null;
}


const testing = std.testing;

test "rule_1_the_opening_is_one_fixed_text_with_the_owners_name_and_number" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "This is an AI assistant calling on behalf of Example Owner. I will take notes of this call for Example Owner. You can call Example Owner back on +38610000199.",
        try opening(a, "Example Owner", "+38610000199"),
    );
    try testing.expectEqualStrings("Yes, I am an AI assistant calling on behalf of Example Owner.", try yesAi(a, "Example Owner"));
    try testing.expectEqualStrings("I can't continue this call. Goodbye.", cant_continue);
    try testing.expectEqualStrings("Thank you for your time. Goodbye.", goodbye);
}

test "rule_2_a_question_about_being_a_machine_is_recognised" {
    for ([_][]const u8{
        "Are you a robot?",
        "wait, ARE YOU AN AI?",
        "Is this a real person?",
        "Am I talking to a machine",
        "Sorry - am I speaking with a human or a computer?",
        "you're a bot, aren't you",
        "Is that a recording?",
        "Is this one of those A.I. things?",
        "are you human",
        "Is this an automated call?",
    }) |q| {
        if (!asksIfAi(q)) {
            std.debug.print("not recognised: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{
        "Are you open on Sunday?",
        "Is this about the table for Thursday?",
        "We have a new coffee machine.",
        "Is it for four people?",
        "Yes, Thursday at nine is fine.",
        "Are you aiming for seven or eight o'clock?",
        "",
    }) |q| {
        if (asksIfAi(q)) {
            std.debug.print("wrongly recognised: {s}\n", .{q});
            return error.TestUnexpectedResult;
        }
    }
}

test "rule_2_a_sentence_that_denies_being_an_ai_is_recognised" {
    try testing.expect(deniesAi("No, I am a real person."));
    try testing.expect(deniesAi("I'm not a robot"));
    try testing.expect(deniesAi("Don't worry, I'm human."));
    try testing.expect(deniesAi("I am NOT an AI"));
    try testing.expect(!deniesAi("A table for four on Thursday, please."));
    try testing.expect(!deniesAi("Yes, I am an AI assistant."));
}

test "rule_3_numbers_are_in_international_form_or_refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("+38610000101", (try number(a, "+386 1 000 01 01")).?);
    try testing.expectEqualStrings("+447700900123", (try number(a, "+44 7700-900123")).?);
    try testing.expectEqualStrings("+112", (try number(a, "+112")).?);
    try testing.expect((try number(a, "010000101")) == null);
    try testing.expect((try number(a, "0038610000101")) == null);
    try testing.expect((try number(a, "+0 386 1 000 01 01")) == null);
    try testing.expect((try number(a, "+386 1 000 01 01 ext 2")) == null);
    try testing.expect((try number(a, "+386+10000101")) == null);
    try testing.expect((try number(a, "+3861000010100000")) == null);
    try testing.expect((try number(a, "+")) == null);
    try testing.expect((try number(a, "restaurant")) == null);
}

fn expectNever(num: []const u8, needle: []const u8) !void {
    const why = neverCalled(num) orelse {
        std.debug.print("{s} would be called\n", .{num});
        return error.TestUnexpectedResult;
    };
    if (std.mem.indexOf(u8, why, needle) == null) {
        std.debug.print("{s}: wanted \"{s}\", got \"{s}\"\n", .{ num, needle, why });
        return error.TestUnexpectedResult;
    }
}

test "rule_4_emergency_numbers_short_codes_and_premium_rate_numbers_are_never_called" {
    // emergency numbers, however they are written
    try expectNever("+112", "emergency");
    try expectNever("+386112", "emergency");
    try expectNever("+386113", "emergency");
    try expectNever("+1911", "emergency");
    try expectNever("+44999", "emergency");
    try expectNever("+440999", "emergency");
    try expectNever("+61000", "emergency");
    try expectNever("+49110", "emergency");
    try expectNever("+3315", "emergency");
    try expectNever("+386116123", "emergency");
    // short codes, and anything too short to tell from one
    try expectNever("+3861919", "short");
    try expectNever("+38619000", "short");
    try expectNever("+35212345", "short");
    try expectNever("+12025550", "short");
    // premium rate
    try expectNever("+19005550100", "premium");
    try expectNever("+12029765550", "premium");
    try expectNever("+449098790123", "premium");
    try expectNever("+447000000000", "premium");
    try expectNever("+38690000000", "premium");
    try expectNever("+499001000000", "premium");
    try expectNever("+9791000000", "premium");
    try expectNever("+88210000000", "satellite");
    // +1 numbers that are not a subscriber's
    try expectNever("+19115550100", "not a subscriber");
    try expectNever("+12024115550", "not a subscriber");
    try expectNever("+10125550100", "not a subscriber");
    try expectNever("+1202555014", "not a subscriber");
    try expectNever("+120255501430", "not a subscriber");
    // ordinary numbers pass
    try testing.expect(neverCalled("+38610000101") == null);
    try testing.expect(neverCalled("+447700900123") == null);
    try testing.expect(neverCalled("+12025550143") == null);
    try testing.expect(neverCalled("+493000000000") == null);
}

test "rule_5_every_plus_one_number_counts_as_a_united_states_number" {
    try testing.expect(plusOne("+12025550143"));
    try testing.expect(plusOne("+14165550143"));
    try testing.expect(!plusOne("+38610000101"));
    try testing.expect(!plusOne("+447700900123"));
}

test "what_may_be_said_and_how_what_was_heard_is_shown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(unsayable("A table for four on Thursday at eight, please.") == null);
    try testing.expect(unsayable("  \n") != null);
    try testing.expect(unsayable(&@as([601]u8, @splat('a'))) != null);
    try testing.expect(unsayable("hidden\u{202e}text") != null);
    try testing.expect(unsayable("two\nlines") != null);
    try testing.expect(unsayable(&.{ 0xff, 0xfe }) != null);
    try testing.expectEqualStrings("\"Yes, 'eight' is fine / bye\"", try shown(a, "Yes, \"eight\" is fine\r\nbye"));
    const long = try shown(a, &@as([3000]u8, @splat('x')));
    try testing.expect(long.len < 1010 and std.mem.endsWith(u8, long, "…\""));
    try testing.expectEqualStrings("\"(not text)\"", try shown(a, &.{ 0xff, 0xfe }));
}

// ---- calls coming in ----

test "the_opening_of_an_answered_call_is_fixed_and_says_an_ai_is_answering" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("This is an AI assistant answering the phone for Example Owner. I can take a message, and I will write down what you say.", try answering(a, "Example Owner", true));
    try testing.expectEqualStrings("This is an AI assistant answering the phone for Example Owner.", try answering(a, "Example Owner", false));
    // the name is a setting: without it nothing of the owner's is said
    try testing.expectEqualStrings("This is an AI assistant answering this phone. I can take a message, and I will write down what you say.", try answering(a, null, true));
    try testing.expectEqualStrings("This is an AI assistant answering this phone.", try answering(a, null, false));
    // the answer to "are you a robot?" does not say "calling", and not the name when it is off
    try testing.expectEqualStrings("Yes, I am an AI assistant answering the phone for Example Owner.", try yesAiAnswering(a, "Example Owner"));
    try testing.expectEqualStrings("Yes, I am an AI assistant.", try yesAiAnswering(a, null));
    // none of the tool's own sentences claims to be a person
    for ([_][]const u8{ try answering(a, "Example Owner", true), try answering(a, null, false), ask_message, message_taken, no_message, nobody_now, try yesAiAnswering(a, null) }) |s| {
        try testing.expect(!deniesAi(s));
        try testing.expect(unsayable(s) == null);
    }
}

fn expectCaller(user: []const u8, host: []const u8, private: bool, want: Caller) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try caller(arena_state.allocator(), user, host, private);
    const same = switch (want) {
        .number => |n| got == .number and std.mem.eql(u8, got.number, n),
        .local => |n| got == .local and std.mem.eql(u8, got.local, n),
        .withheld => got == .withheld,
    };
    if (!same) {
        std.debug.print("{s}@{s}: got {any}\n", .{ user, host, got });
        return error.TestUnexpectedResult;
    }
}

test "the_callers_number_is_read_from_what_the_provider_sent" {
    const h = "sip.example.net";
    try expectCaller("+38610000101", h, false, .{ .number = "+38610000101" });
    try expectCaller("+386 1 000-01-01", h, false, .{ .number = "+38610000101" });
    try expectCaller("0038610000101", h, false, .{ .number = "+38610000101" });
    try expectCaller("38610000101", h, false, .{ .number = "+38610000101" });
    try expectCaller("+38610000101;npdi", h, false, .{ .number = "+38610000101" });
    // national form: kept as written, nobody's number
    try expectCaller("010000101", h, false, .{ .local = "010000101" });
    try expectCaller("0410 000 101", h, false, .{ .local = "0410000101" });
    // no number
    try expectCaller("", h, false, .withheld);
    try expectCaller("anonymous", h, false, .withheld);
    try expectCaller("Anonymous", "anonymous.invalid", false, .withheld);
    try expectCaller("+38610000101", "anonymous.invalid", false, .withheld);
    try expectCaller("unavailable", h, false, .withheld);
    try expectCaller("Restricted", h, false, .withheld);
    try expectCaller("alice", h, false, .withheld);
    try expectCaller("+3861000010100000", h, false, .withheld);
    try expectCaller("+0386", h, false, .withheld);
    try expectCaller("00", h, false, .withheld);
    try expectCaller("+38610000101\r\nX: y", h, false, .withheld);
    // the caller asked for privacy: the number is not used though it came
    try expectCaller("+38610000101", h, true, .withheld);
    try testing.expect(privacyAsked("id"));
    try testing.expect(privacyAsked("user; critical"));
    try testing.expect(privacyAsked("header;id"));
    try testing.expect(!privacyAsked("none"));
    try testing.expect(!privacyAsked(""));
}

test "hours_are_read_on_a_fixed_offset_and_may_pass_midnight" {
    const at = struct {
        fn ms(comptime hh: i64, comptime mm: i64) i64 {
            // 2026-12-03 is day 20790 since 1970
            return (20790 * 24 * 60 + hh * 60 + mm) * 60_000;
        }
    };
    // 08:00 to 20:00 UTC
    try testing.expect(withinHours(at.ms(8, 0), 480, 1200, 0));
    try testing.expect(withinHours(at.ms(19, 59), 480, 1200, 0));
    try testing.expect(!withinHours(at.ms(20, 0), 480, 1200, 0));
    try testing.expect(!withinHours(at.ms(7, 59), 480, 1200, 0));
    // the same hours on a clock one hour ahead of UTC
    try testing.expect(withinHours(at.ms(7, 0), 480, 1200, 60));
    try testing.expect(!withinHours(at.ms(19, 0), 480, 1200, 60));
    // and one five and a half hours behind
    try testing.expect(withinHours(at.ms(13, 30), 480, 1200, -330));
    try testing.expect(!withinHours(at.ms(13, 29), 480, 1200, -330));
    // past midnight: 22:00 to 06:00
    try testing.expect(withinHours(at.ms(23, 0), 1320, 360, 0));
    try testing.expect(withinHours(at.ms(5, 59), 1320, 360, 0));
    try testing.expect(!withinHours(at.ms(6, 0), 1320, 360, 0));
    try testing.expect(!withinHours(at.ms(12, 0), 1320, 360, 0));
    // the whole day
    try testing.expect(withinHours(at.ms(0, 0), 0, 1440, 0));
    try testing.expect(withinHours(at.ms(23, 59), 0, 1440, 120));
    try testing.expectEqual(@as(?u16, 480), clockMinutes("08:00"));
    try testing.expectEqual(@as(?u16, 1440), clockMinutes("24:00"));
    try testing.expectEqual(@as(?u16, 1439), clockMinutes("23:59"));
    try testing.expect(clockMinutes("24:01") == null);
    try testing.expect(clockMinutes("8:00") == null);
    try testing.expect(clockMinutes("08:60") == null);
    try testing.expect(clockMinutes("0800") == null);
}

test "who_is_answered_hours_first_then_the_number_then_the_list" {
    const V = Verdict;
    const yes: V = .answer;
    const Q = Question;
    // outside the hours nobody is answered, whoever it is
    try testing.expectEqual(V{ .refuse = .hours }, verdict(Q{ .in_hours = false, .who = .everyone, .anonymous = true, .has_number = true, .listed = true, .blocked = false }));
    // no number: only with anonymous = yes
    try testing.expectEqual(V{ .refuse = .no_number }, verdict(Q{ .in_hours = true, .who = .everyone, .anonymous = false, .has_number = false, .listed = false, .blocked = false }));
    try testing.expectEqual(yes, verdict(Q{ .in_hours = true, .who = .everyone, .anonymous = true, .has_number = false, .listed = false, .blocked = false }));
    try testing.expectEqual(yes, verdict(Q{ .in_hours = true, .who = .not_blocked, .anonymous = true, .has_number = false, .listed = false, .blocked = false }));
    try testing.expectEqual(V{ .refuse = .no_number }, verdict(Q{ .in_hours = true, .who = .contacts, .anonymous = true, .has_number = false, .listed = false, .blocked = false }));
    // everyone: the blocked list is not looked at
    try testing.expectEqual(yes, verdict(Q{ .in_hours = true, .who = .everyone, .anonymous = false, .has_number = true, .listed = false, .blocked = true }));
    // contacts: listed, and not on the blocked list
    try testing.expectEqual(yes, verdict(Q{ .in_hours = true, .who = .contacts, .anonymous = false, .has_number = true, .listed = true, .blocked = false }));
    try testing.expectEqual(V{ .refuse = .not_contact }, verdict(Q{ .in_hours = true, .who = .contacts, .anonymous = false, .has_number = true, .listed = false, .blocked = false }));
    try testing.expectEqual(V{ .refuse = .blocked }, verdict(Q{ .in_hours = true, .who = .contacts, .anonymous = false, .has_number = true, .listed = true, .blocked = true }));
    // everyone but the blocked list
    try testing.expectEqual(yes, verdict(Q{ .in_hours = true, .who = .not_blocked, .anonymous = false, .has_number = true, .listed = false, .blocked = false }));
    try testing.expectEqual(V{ .refuse = .blocked }, verdict(Q{ .in_hours = true, .who = .not_blocked, .anonymous = false, .has_number = true, .listed = false, .blocked = true }));
    // the reason is for the log, not for the caller
    try testing.expectEqualStrings("outside the hours", Why.hours.text());
    try testing.expectEqualStrings("no caller id", Why.no_number.text());
    try testing.expectEqualStrings("not a contact", Why.not_contact.text());
    try testing.expectEqualStrings("blocked", Why.blocked.text());
}

test "a_line_in_a_call_that_came_in_may_not_give_the_owners_number_or_a_name_that_is_off" {
    const numbers = [_][]const u8{ "+38610000199", "+38610000198" };
    try testing.expect(leaks("I will tell them you called.", null, &numbers) == null);
    try testing.expect(leaks("You can reach them on +38610000199.", null, &numbers) != null);
    try testing.expect(leaks("Try 386 1 000 01 99 later.", null, &numbers) != null);
    try testing.expect(leaks("Try 01 000-01-98 later.", null, &numbers) != null);
    try testing.expect(leaks("Table for 4 at 8, on the 12th.", null, &numbers) == null);
    // the name: only when the owner turned it off
    try testing.expect(leaks("I will tell Example Owner.", null, &numbers) == null);
    try testing.expect(leaks("I will tell example owner.", "Example Owner", &numbers) != null);
    try testing.expect(leaks("I will pass it on.", "Example Owner", &numbers) == null);
}
