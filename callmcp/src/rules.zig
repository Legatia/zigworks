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
