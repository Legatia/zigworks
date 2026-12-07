//! Answers: one line of JSON from a struct (null optionals left out), fitted
//! into the size an answer may take; percent-encoding for queries and wiki
//! titles; cutting text on UTF-8 boundaries and at sentence ends; folding
//! names for comparison; and the attribution strings of the spec's
//! section 2.3.
const std = @import("std");
const Allocator = std.mem.Allocator;
const jv = @import("jv.zig");

// ---- attribution (section 2.3, exactly) ----

pub const src_transitous = "Transit: Transitous (https://transitous.org/sources/), timetables and live data from the agencies listed there; map data © OpenStreetMap contributors (ODbL).";
pub const src_osrm = "Routes: OSRM on routing.openstreetmap.de (FOSSGIS); map data © OpenStreetMap contributors (ODbL); fix the map: https://www.openstreetmap.org/fixthemap";
pub const src_overpass = "Places: © OpenStreetMap contributors (ODbL), https://www.openstreetmap.org/copyright";
pub const src_nominatim = "Search: Nominatim, © OpenStreetMap contributors (ODbL).";
pub const src_open_meteo = "Weather data by Open-Meteo.com (https://open-meteo.com/), CC BY 4.0.";
pub const src_open_meteo_geo = "Places: Open-Meteo geocoding (https://open-meteo.com/), from GeoNames (CC BY 4.0).";
pub const src_nager = "Holidays: Nager.Date (https://date.nager.at).";
// built per answer:
// Source: Wikivoyage, "TITLE" (URL), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).
// Source: Wikipedia, "TITLE" (URL), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).

/// The attribution of a wiki article: `site` is "Wikivoyage" or "Wikipedia".
pub fn srcWiki(a: Allocator, site: []const u8, title: []const u8, url: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "Source: {s}, \"{s}\" ({s}), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).", .{ site, title, url });
}

// ---- JSON answers ----

/// One line of JSON (null optionals left out).
pub fn json(a: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

/// Serialises `value`; while longer than max, drops the last item of
/// `value.<list>` and sets `value.more` (an ?u32 field) to how many were
/// dropped in all (added to what `more` said already). error.TooBig when
/// one item alone is too long.
pub fn fit(a: Allocator, value: anytype, comptime list: []const u8, max: usize) error{ TooBig, OutOfMemory }![]const u8 {
    var v = value;
    var s = try json(a, v);
    const before: u32 = v.more orelse 0;
    var dropped: u32 = 0;
    while (s.len > max) {
        const items = itemsOf(@field(v, list));
        if (items.len <= 1) return error.TooBig;
        setItems(&@field(v, list), items[0 .. items.len - 1]);
        dropped += 1;
        v.more = before + dropped;
        s = try json(a, v);
    }
    return s;
}

fn ListType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn itemsOf(field: anytype) ListType(@TypeOf(field)) {
    if (@typeInfo(@TypeOf(field)) == .optional) return field orelse &.{};
    return field;
}

fn setItems(field: anytype, items: ListType(@TypeOf(field.*))) void {
    field.* = items;
}

// ---- percent-encoding ----

/// Percent-encodes a query value: A-Z a-z 0-9 - _ . ~ kept, the rest %XX
/// (UTF-8 bytes one by one).
pub fn encode(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try o.append(a, ch);
        } else try o.print(a, "%{X:0>2}", .{ch});
    }
    return o.items;
}

/// A wiki title for a URL path: spaces as _, then encode (so / is %2F).
pub fn encodePath(a: Allocator, s: []const u8) ![]const u8 {
    const under = try a.dupe(u8, s);
    std.mem.replaceScalar(u8, under, ' ', '_');
    return encode(a, under);
}

// ---- cutting text ----

/// At most max bytes, cut on a UTF-8 boundary.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var i = max;
    // back to the first byte of a sequence
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    return s[0..i];
}

/// Cut at the last ". ", "! ", "? " or paragraph end before max bytes
/// (else at a UTF-8 boundary).
pub fn cutSentence(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    if (max == 0) return s[0..0];
    var i: usize = @min(max, s.len - 1);
    while (i > 0) : (i -= 1) {
        const ch = s[i];
        if (ch == '\n' and s[i - 1] == '\n') return std.mem.trimEnd(u8, s[0 .. i - 1], " \t\r\n");
        if ((ch == ' ' or ch == '\n') and (s[i - 1] == '.' or s[i - 1] == '!' or s[i - 1] == '?')) return s[0..i];
    }
    return cut(s, max);
}

/// Runs of white space (line breaks too) as one space; none at the ends.
pub fn oneLine(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var space = false;
    for (std.mem.trim(u8, s, " \t\r\n")) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            space = true;
            continue;
        }
        if (space) try o.append(a, ' ');
        space = false;
        try o.append(a, ch);
    }
    return o.items;
}

/// The given parts joined with a space, each once, in the given order
/// (empty parts left out).
pub fn sources(a: Allocator, parts: []const []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (parts, 0..) |p, i| {
        if (p.len == 0) continue;
        const seen = for (parts[0..i]) |q| {
            if (std.mem.eql(u8, p, q)) break true;
        } else false;
        if (seen) continue;
        if (o.items.len > 0) try o.append(a, ' ');
        try o.appendSlice(a, p);
    }
    return o.items;
}

/// Contains "://" or starts with "www." (case ignored).
pub fn looksLikeUrl(s: []const u8) bool {
    if (std.mem.indexOf(u8, s, "://") != null) return true;
    return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, s, " \t"), "www.");
}

// ---- names ----

/// Lower-case ASCII with Latin accents folded (ł to l, ą to a, ß to ss,
/// ...), and Cyrillic and Greek capitals lower-cased (lowerOther), for
/// comparing names. Other characters are kept as they are.
pub fn fold(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch < 0x80) {
            try o.append(a, std.ascii.toLower(ch));
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch {
            try o.append(a, ch);
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try o.appendSlice(a, s[i..]);
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            try o.append(a, ch);
            i += 1;
            continue;
        };
        if (foldChar(cp)) |ascii| {
            try o.appendSlice(a, ascii);
        } else if (lowerOther(cp) != cp) {
            var b: [4]u8 = undefined;
            const m = std.unicode.utf8Encode(lowerOther(cp), &b) catch unreachable;
            try o.appendSlice(a, b[0..m]);
        } else try o.appendSlice(a, s[i .. i + n]);
        i += n;
    }
    return o.items;
}

/// A Cyrillic or Greek capital as its small letter, final sigma as sigma
/// (names in Ukraine, Bulgaria, Serbia, North Macedonia and Greece);
/// other code points as they are.
fn lowerOther(cp: u21) u21 {
    return switch (cp) {
        0x0400...0x040F => cp + 0x50, // Ѐ to Џ (Ѓ Є Ї Ј Љ Њ Ћ Ќ Ў Џ ...)
        0x0410...0x042F => cp + 0x20, // А to Я
        0x0490 => 0x0491, // Ґ
        0x0386 => 0x03AC, // Ά
        0x0388...0x038A => cp + 0x25, // Έ Ή Ί
        0x038C => 0x03CC, // Ό
        0x038E, 0x038F => cp + 0x3F, // Ύ Ώ
        0x0391...0x03A1, 0x03A3...0x03AB => cp + 0x20, // Α to Ρ, Σ to Ϋ
        0x03C2 => 0x03C3, // ς
        else => cp,
    };
}

/// Latin-1 letters U+00C0 to U+00FF, as lower-case ASCII; "" for × and ÷
/// (kept as they are).
const latin1 = [64][]const u8{
    "a", "a", "a", "a", "a", "a", "ae", "c", "e", "e", "e", "e", "i", "i", "i", "i", // C0..CF
    "d", "n", "o", "o", "o", "o", "o", "", "o", "u", "u", "u", "u", "y", "th", "ss", // D0..DF
    "a", "a", "a", "a", "a", "a", "ae", "c", "e", "e", "e", "e", "i", "i", "i", "i", // E0..EF
    "d", "n", "o", "o", "o", "o", "o", "", "o", "u", "u", "u", "u", "y", "th", "y", // F0..FF
};

/// Latin Extended-A, U+0100 to U+017F, as ranges of the same letter.
const extended_a = [_]struct { last: u21, ascii: []const u8 }{
    .{ .last = 0x0105, .ascii = "a" }, // Ā ā Ă ă Ą ą
    .{ .last = 0x010D, .ascii = "c" }, // Ć ć Ĉ ĉ Ċ ċ Č č
    .{ .last = 0x0111, .ascii = "d" }, // Ď ď Đ đ
    .{ .last = 0x011B, .ascii = "e" }, // Ē ē Ĕ ĕ Ė ė Ę ę Ě ě
    .{ .last = 0x0123, .ascii = "g" }, // Ĝ ĝ Ğ ğ Ġ ġ Ģ ģ
    .{ .last = 0x0127, .ascii = "h" }, // Ĥ ĥ Ħ ħ
    .{ .last = 0x0131, .ascii = "i" }, // Ĩ ĩ Ī ī Ĭ ĭ Į į İ ı
    .{ .last = 0x0133, .ascii = "ij" }, // Ĳ ĳ
    .{ .last = 0x0135, .ascii = "j" }, // Ĵ ĵ
    .{ .last = 0x0138, .ascii = "k" }, // Ķ ķ ĸ
    .{ .last = 0x0142, .ascii = "l" }, // Ĺ ĺ Ļ ļ Ľ ľ Ŀ ŀ Ł ł
    .{ .last = 0x014B, .ascii = "n" }, // Ń ń Ņ ņ Ň ň ŉ Ŋ ŋ
    .{ .last = 0x0151, .ascii = "o" }, // Ō ō Ŏ ŏ Ő ő
    .{ .last = 0x0153, .ascii = "oe" }, // Œ œ
    .{ .last = 0x0159, .ascii = "r" }, // Ŕ ŕ Ŗ ŗ Ř ř
    .{ .last = 0x0161, .ascii = "s" }, // Ś ś Ŝ ŝ Ş ş Š š
    .{ .last = 0x0167, .ascii = "t" }, // Ţ ţ Ť ť Ŧ ŧ
    .{ .last = 0x0173, .ascii = "u" }, // Ũ ũ Ū ū Ŭ ŭ Ů ů Ű ű Ų ų
    .{ .last = 0x0175, .ascii = "w" }, // Ŵ ŵ
    .{ .last = 0x0178, .ascii = "y" }, // Ŷ ŷ Ÿ
    .{ .last = 0x017E, .ascii = "z" }, // Ź ź Ż ż Ž ž
    .{ .last = 0x017F, .ascii = "s" }, // ſ
};

fn foldChar(cp: u21) ?[]const u8 {
    if (cp >= 0xC0 and cp <= 0xFF) {
        const s = latin1[cp - 0xC0];
        return if (s.len > 0) s else null;
    }
    if (cp >= 0x100 and cp <= 0x17F) {
        for (extended_a) |r| if (cp <= r.last) return r.ascii;
    }
    return switch (cp) {
        0x0218, 0x0219 => "s", // Ș ș
        0x021A, 0x021B => "t", // Ț ț
        else => null,
    };
}

// ---- numbers ----

/// x + 0.0 after rounding to `places` decimals (no -0 in answers).
pub fn round(x: f64, places: u8) f64 {
    const f = std.math.pow(f64, 10, @floatFromInt(places));
    return @round(x * f) / f + 0.0;
}

// ---- tests ----

const tt = std.testing;

const Item = struct { name: []const u8 };
const Answer = struct { near: []const u8, places: ?[]const Item = null, more: ?u32 = null, note: ?[]const u8 = null, source: []const u8 };

test "fit_drops_list_items_and_counts_more" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]Item{ .{ .name = "one" }, .{ .name = "two" }, .{ .name = "three" }, .{ .name = "four" } };
    const v: Answer = .{ .near = "Wawel", .places = &items, .source = "x" };
    const all = try fit(a, v, "places", 1000);
    try tt.expectEqualStrings("{\"near\":\"Wawel\",\"places\":[{\"name\":\"one\"},{\"name\":\"two\"},{\"name\":\"three\"},{\"name\":\"four\"}],\"source\":\"x\"}", all);
    const two = try fit(a, v, "places", 80);
    try tt.expectEqualStrings("{\"near\":\"Wawel\",\"places\":[{\"name\":\"one\"},{\"name\":\"two\"}],\"more\":2,\"source\":\"x\"}", two);
    var cut_before = v;
    cut_before.more = 3;
    try tt.expect(std.mem.indexOf(u8, try fit(a, cut_before, "places", 80), "\"more\":5") != null);
    try tt.expectError(error.TooBig, fit(a, v, "places", 20));
}

test "percent_encoding_of_values_and_wiki_titles" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("Krak%C3%B3w%20G%C5%82%C3%B3wny", try encode(a, "Kraków Główny"));
    try tt.expectEqualStrings("a-b_c.d~e%2Ff%3Fg%26h%3D", try encode(a, "a-b_c.d~e/f?g&h="));
    try tt.expectEqualStrings("Krak%C3%B3w%2FOld_Town", try encodePath(a, "Kraków/Old Town"));
}

test "cutting_never_splits_a_utf8_sequence" {
    const s = "Zażółć gęślą jaźń";
    var max: usize = 0;
    while (max <= s.len) : (max += 1) {
        const c = cut(s, max);
        try tt.expect(c.len <= max);
        try tt.expect(std.unicode.utf8ValidateSlice(c));
    }
    try tt.expectEqualStrings("Za", cut(s, 3));
    try tt.expectEqualStrings("One. Two!", cutSentence("One. Two! Three is long.", 18));
    try tt.expectEqualStrings("Para one.", cutSentence("Para one.\n\nPara two goes on", 20));
    try tt.expectEqualStrings("no stop he", cutSentence("no stop here at all", 10));
    try tt.expectEqualStrings("short", cutSentence("short", 10));
}

test "text_on_one_line_and_sources_once_each" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("a b c", try oneLine(a, "  a\n\n b\t\r\nc "));
    try tt.expectEqualStrings("A B", try sources(a, &.{ "A", "", "B", "A" }));
}

test "web_addresses_are_recognised" {
    try tt.expect(looksLikeUrl("https://example.org/x"));
    try tt.expect(looksLikeUrl("ftp://x"));
    try tt.expect(looksLikeUrl("WWW.example.org"));
    try tt.expect(!looksLikeUrl("Wawel, Kraków"));
    try tt.expect(!looksLikeUrl("50.06,19.94"));
}

test "names_fold_to_lower_case_ascii" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("lodz", try fold(a, "Łódź"));
    try tt.expectEqualStrings("krakow glowny", try fold(a, "Kraków Główny"));
    try tt.expectEqualStrings("strasse", try fold(a, "Straße"));
    try tt.expectEqualStrings("zazolc gesla jazn", try fold(a, "Zażółć gęślą jaźń"));
    try tt.expectEqualStrings("brasov timisoara", try fold(a, "Brașov Timișoara"));
    try tt.expectEqualStrings("krakow g?owny", try fold(a, "Kraków G?ówny"));
    try tt.expectEqualStrings("москва", try fold(a, "москва"));
    // Cyrillic and Greek capitals are lowered
    try tt.expectEqualStrings("москва", try fold(a, "МОСКВА"));
    try tt.expectEqualStrings("музей історії", try fold(a, "Музей ІСТОРІЇ"));
    try tt.expectEqualStrings("ґанок єлисеєва ђурђевак џамија ѓорче", try fold(a, "Ґанок Єлисеєва Ђурђевак Џамија Ѓорче"));
    try tt.expectEqualStrings("οδοσ αθηνασ", try fold(a, "ΟΔΟΣ Αθηνας"));
    try tt.expectEqualStrings("άέήίόύώ", try fold(a, "ΆΈΉΊΌΎΏ"));
    // small letters and other scripts stay
    try tt.expectEqualStrings("ѐџаяαωϋ東京", try fold(a, "ѐџаяαωϋ東京"));
}

test "rounded_numbers_have_no_minus_zero" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("0", try json(a, round(-0.04, 1)));
    try tt.expectEqualStrings("2.13", try json(a, round(2.128, 2)));
    try tt.expectEqualStrings("-0.4", try json(a, round(-0.44, 1)));
    try tt.expectEqual(@as(f64, 50.06862), round(50.068621, 5));
}

test "an_answer_with_null_fields_is_written_without_them" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("{\"near\":\"Wawel\",\"source\":\"x\"}", try json(a, Answer{ .near = "Wawel", .source = "x" }));
    // UTF-8 as it is, no \u escapes
    try tt.expectEqualStrings("{\"near\":\"Kraków\",\"source\":\"©\"}", try json(a, Answer{ .near = "Kraków", .source = "©" }));
}
