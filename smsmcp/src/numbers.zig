//! The numbers a guest text never goes to. A guest is a number that is not
//! a listed contact: the agent brings it, so the rules that callmcp has for
//! a number are kept here too. This file is a copy of the number rules in
//! callmcp/src/rules.zig (the two projects share no code); a change there
//! is made here by hand.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// "+386 1 000-01-01" as "+38610000101"; null when it isn't written in
/// full international form: a +, then 1 to 15 digits that do not start
/// with 0. (Whether such a number may be texted is `never`'s question.)
pub fn full(a: Allocator, raw: []const u8) !?[]const u8 {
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

pub const max_label_bytes = 80;

/// Why who-a-number-is-said-to-be can't be used, or null: one line of
/// ordinary text, at most 80 bytes.
pub fn badLabel(s: []const u8) ?[]const u8 {
    if (std.mem.trim(u8, s, " \t\r\n").len == 0) return "say who the number is said to be (said_to_be): the owner is shown it beside the number";
    if (s.len > max_label_bytes) return "said_to_be is one line of at most 80 bytes";
    const view = std.unicode.Utf8View.init(s) catch return "said_to_be is not valid UTF-8";
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        const plain = c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0) and !(c >= 0x200b and c <= 0x200f) and
            !(c >= 0x2028 and c <= 0x202e) and !(c >= 0x2066 and c <= 0x2069) and c != 0xfeff;
        if (!plain) return "said_to_be has line breaks, control or invisible characters in it";
    }
    return null;
}

/// Whether a file of numbers that are not contacted (one a line, `#` for
/// a comment, anything after the number ignored) names this one.
pub fn inList(list: []const u8, number: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        if (std.mem.eql(u8, line[0..end], number)) return true;
    }
    return false;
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

/// Number ranges that are never texted, by the digits a number starts with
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

/// Why a number is never texted as a guest, or null. `num` is
/// in the form `number` gives. Refuses when unsure.
pub fn never(num: []const u8) ?[]const u8 {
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

const testing = std.testing;

test "a_guests_number_is_in_full_international_form_or_refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("+48999000222", (try full(a, "+48 999 000 222")).?);
    try testing.expectEqualStrings("+447700900123", (try full(a, "+44 7700-900123")).?);
    try testing.expect((try full(a, "999000222")) == null);
    try testing.expect((try full(a, "0048999000222")) == null);
    try testing.expect((try full(a, "+0 48 999 000 222")) == null);
    try testing.expect((try full(a, "+48 999 000 222 ext 2")) == null);
    try testing.expect((try full(a, "+48+999000222")) == null);
    try testing.expect((try full(a, "mum")) == null);
    try testing.expect(badLabel("Novak plumbing, from a search") == null);
    try testing.expect(badLabel("  ") != null);
    try testing.expect(badLabel("two\nlines") != null);
    try testing.expect(badLabel("hidden\u{202e}text") != null);
    try testing.expect(badLabel(&@as([81]u8, @splat('x'))) != null);
    try testing.expect(inList("# a list\n+48999000333 guest 2026-12-03T10:00:00Z\n\n+48999000444\n", "+48999000333"));
    try testing.expect(inList("+48999000444\r\n", "+48999000444"));
    try testing.expect(!inList("# +48999000555\n+4899900055\n", "+48999000555"));
    try testing.expect(!inList("", "+48999000555"));
}

fn expectNever(num: []const u8, needle: []const u8) !void {
    const why = never(num) orelse {
        std.debug.print("{s} would be texted\n", .{num});
        return error.TestUnexpectedResult;
    };
    if (std.mem.indexOf(u8, why, needle) == null) {
        std.debug.print("{s}: wanted \"{s}\", got \"{s}\"\n", .{ num, needle, why });
        return error.TestUnexpectedResult;
    }
}

test "emergency_numbers_short_codes_and_premium_rate_numbers_are_never_texted" {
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
    try testing.expect(never("+38610000101") == null);
    try testing.expect(never("+447700900123") == null);
    try testing.expect(never("+12025550143") == null);
    try testing.expect(never("+493000000000") == null);
}

test "every_plus_one_number_counts_as_a_united_states_number" {
    try testing.expect(plusOne("+12025550143"));
    try testing.expect(plusOne("+14165550143"));
    try testing.expect(!plusOne("+38610000101"));
    try testing.expect(!plusOne("+447700900123"));
}

