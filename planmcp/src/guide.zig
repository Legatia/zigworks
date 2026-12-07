//! guide and about: Wikivoyage's travel guide sections, shortened, and
//! Wikipedia's summary of a sight or place (the spec's section 3.2).
//!
//! guide finds the article (for another language than en, en's page of
//! exactly that title and its langlink, else that language's own search),
//! splits the whole-page extract at its `== Heading ==` lines,
//! picks the asked sections by key or heading, drops listings' map-marker
//! numbers, shares `max_chars` between the sections and, for a big city,
//! lists its district articles. about reads Wikipedia's page summary by
//! title, by `xx:Title` or by a Wikidata id's sitelink. Both carry other
//! people's text as data, with the CC BY-SA credit in `source`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const env = @import("env.zig");
const fetch = @import("fetch.zig");
const jv = @import("jv.zig");
const out = @import("out.zig");
const Env = env.Env;
const Error = env.Error;
const Result = env.Result;

// ---- splitting an extract ----

pub const Section = struct { level: u8, heading: []const u8, text: []const u8 };

/// The sections of a whole-page extract (`exsectionformat=wiki`): a line
/// matching `^(={2,4}) (.+) \1$` starts a section of that level, which
/// runs to the next heading of its level or a higher one, so a level-2
/// section holds its subsections, their heading lines included. Headings
/// and texts are trimmed slices of `extract`; the lead before the first
/// heading is no section. Only the first 2000 headings start sections
/// (the last of them runs to the end), so that a page with very many
/// can't make picking slow. Pure.
pub fn split(a: Allocator, extract: []const u8) Error![]Section {
    const Head = struct { level: u8, heading: []const u8, line_start: usize, body_start: usize };
    var heads: std.ArrayList(Head) = .empty;
    var pos: usize = 0;
    while (pos < extract.len) {
        const end = std.mem.indexOfScalarPos(u8, extract, pos, '\n') orelse extract.len;
        if (headingOf(extract[pos..end])) |h| {
            if (heads.items.len == max_heads) break;
            try heads.append(a, .{ .level = h.level, .heading = h.text, .line_start = pos, .body_start = @min(end + 1, extract.len) });
        }
        pos = end + 1;
    }
    const sections = try a.alloc(Section, heads.items.len);
    for (heads.items, 0..) |h, i| {
        var stop = extract.len;
        for (heads.items[i + 1 ..]) |next| {
            if (next.level <= h.level) {
                stop = next.line_start;
                break;
            }
        }
        sections[i] = .{ .level = h.level, .heading = h.heading, .text = std.mem.trim(u8, extract[h.body_start..stop], " \t\r\n") };
    }
    return sections;
}

/// Headings split reads at most.
const max_heads = 2000;

/// `^(={2,4}) (.+) \1$`: the run of `=` at the start, a space, the
/// heading, a space and the same run at the end.
fn headingOf(raw: []const u8) ?struct { level: u8, text: []const u8 } {
    const line = std.mem.trimEnd(u8, raw, "\r");
    var n: usize = 0;
    while (n < line.len and line[n] == '=') n += 1;
    if (n < 2 or n > 4) return null;
    if (line.len < 2 * n + 3 or line[n] != ' ') return null;
    for (line[line.len - n ..]) |ch| if (ch != '=') return null;
    if (line[line.len - n - 1] != ' ') return null;
    const text = std.mem.trim(u8, line[n + 1 .. line.len - n - 1], " \t");
    if (text.len == 0) return null;
    return .{ .level = @intCast(n), .text = text };
}

// ---- picking sections ----

/// A section key and the headings it stands for on en and pl Wikivoyage
/// (other languages use the en column).
const Key = struct { name: []const u8, en: []const []const u8, pl: []const []const u8 };

const key_table = [_]Key{
    .{ .name = "understand", .en = &.{"Understand"}, .pl = &.{ "Charakterystyka", "Informacje" } },
    .{ .name = "get_in", .en = &.{"Get in"}, .pl = &.{"Dojazd"} },
    .{ .name = "get_around", .en = &.{"Get around"}, .pl = &.{ "Transport", "Komunikacja", "Komunikacja miejska", "Publiczny transport zbiorowy" } },
    .{ .name = "see", .en = &.{"See"}, .pl = &.{ "Atrakcje", "Warto zobaczyć" } },
    .{ .name = "do", .en = &.{"Do"}, .pl = &.{ "Rozrywka", "Warto zrobić", "Warto spróbować", "Aktywny wypoczynek" } },
    .{ .name = "buy", .en = &.{"Buy"}, .pl = &.{"Zakupy"} },
    .{ .name = "eat", .en = &.{"Eat"}, .pl = &.{"Gastronomia"} },
    .{ .name = "drink", .en = &.{"Drink"}, .pl = &.{ "Życie nocne", "Czego się napić" } },
    .{ .name = "sleep", .en = &.{"Sleep"}, .pl = &.{"Noclegi"} },
    .{ .name = "stay_safe", .en = &.{"Stay safe"}, .pl = &.{"Bezpieczeństwo"} },
    .{ .name = "go_next", .en = &.{"Go next"}, .pl = &.{ "Gdzie dalej", "W okolicy", "Najbliższe okolice", "Okolice", "Warto odwiedzić" } },
};

/// The keys asked when `sections` is empty.
const default_keys = [_][]const u8{ "see", "do" };

/// Bytes of a heading or district name in the answer (section 3's cap on
/// names).
const max_name = 120;
/// At most this many sections are found, and `available` lists at most
/// this many headings: a page may have thousands.
const max_found = 30;
const max_available = 30;

pub const Picked = struct { found: []const struct { key: []const u8, heading: []const u8, text: []const u8 }, missing: []const []const u8, available: []const []const u8 };
const Found = std.meta.Child(@FieldType(Picked, "found"));

/// The sections for `keys`, in the order asked: a key (see, get_in, ...;
/// case, spaces and `-` for `_` ignored) stands for its headings in
/// `lang`, any other string for a heading as the article has it. Headings
/// are compared trimmed, without case and accents. Every section that
/// matches is found, in article order, except one inside a section found
/// already (it came with it); one found earlier inside a section found
/// later goes (it comes with the later one). At most 30 are found.
/// `missing` lists what matched nothing, as asked; then `available` lists
/// the article's first 30 level-2 headings, each cut to 120 bytes (empty
/// when nothing is missing). Pure.
pub fn pick(a: Allocator, sections: []const Section, keys: []const []const u8, lang: []const u8) Error!Picked {
    const folded = try a.alloc([]const u8, sections.len);
    for (sections, folded) |s, *f| f.* = try out.fold(a, s.heading);
    const taken = try a.alloc(bool, sections.len);
    @memset(taken, false);
    var found: std.ArrayList(Found) = .empty;
    // each found section's index in `sections`
    var found_at: std.ArrayList(usize) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    for (keys) |raw| {
        const asked = std.mem.trim(u8, raw, " \t");
        if (asked.len == 0) continue;
        const key = keyNamed(asked);
        const names: []const []const u8 = if (key) |k| (if (eql(lang, "pl")) k.pl else k.en) else &.{};
        const wanted = try a.alloc([]const u8, if (key != null) names.len else 1);
        if (key != null) {
            for (names, wanted) |n, *w| w.* = try out.fold(a, n);
        } else wanted[0] = try out.fold(a, asked);
        var any = false;
        for (sections, 0..) |s, i| {
            if (!isAny(folded[i], wanted)) continue;
            any = true;
            if (taken[i] or found.items.len == max_found) continue;
            // its subsections come with it, those found already on their
            // own too
            taken[i] = true;
            var j = i + 1;
            while (j < sections.len and sections[j].level > s.level) : (j += 1) taken[j] = true;
            var f: usize = 0;
            while (f < found.items.len) {
                if (found_at.items[f] > i and found_at.items[f] < j) {
                    _ = found.orderedRemove(f);
                    _ = found_at.orderedRemove(f);
                } else f += 1;
            }
            try found.append(a, .{ .key = if (key) |k| k.name else asked, .heading = s.heading, .text = s.text });
            try found_at.append(a, i);
        }
        if (!any and !hasIgnoreCase(missing.items, asked)) try missing.append(a, asked);
    }
    var available: std.ArrayList([]const u8) = .empty;
    if (missing.items.len > 0) for (sections) |s| {
        if (available.items.len == max_available) break;
        const h = out.cut(s.heading, max_name);
        if (s.level == 2 and !hasExact(available.items, h)) try available.append(a, h);
    };
    return .{ .found = found.items, .missing = missing.items, .available = available.items };
}

/// The key `s` names: case ignored, a space or `-` read as `_`.
fn keyNamed(s: []const u8) ?*const Key {
    for (&key_table) |*k| {
        if (k.name.len != s.len) continue;
        const same = for (k.name, s) |x, y| {
            const c = if (y == ' ' or y == '-') '_' else std.ascii.toLower(y);
            if (c != x) break false;
        } else true;
        if (same) return k;
    }
    return null;
}

fn isAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (eql(s, x)) return true;
    return false;
}

fn hasExact(list: []const []const u8, s: []const u8) bool {
    return isAny(s, list);
}

fn hasIgnoreCase(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, s)) return true;
    return false;
}

// ---- cleaning and sharing ----

/// A section's text for the answer: lines trimmed, a listing's leading
/// map-marker number (`^\d{1,3} `) dropped, runs of blank lines as one,
/// none at the ends. Listings stand in any section (Get in has the
/// airport and the stations), and in the extracts lines that start with
/// a number and a space are markers. Pure.
pub fn clean(a: Allocator, text: []const u8) Error![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var blank = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) {
            blank = true;
            continue;
        }
        line = dropMarker(line);
        if (o.items.len > 0) try o.appendSlice(a, if (blank) "\n\n" else "\n");
        blank = false;
        try o.appendSlice(a, line);
    }
    return o.items;
}

/// `^\d{1,3} `: one to three digits and a space at the start, dropped.
fn dropMarker(line: []const u8) []const u8 {
    var n: usize = 0;
    while (n < line.len and std.ascii.isDigit(line[n])) n += 1;
    if (n == 0 or n > 3 or n >= line.len or line[n] != ' ') return line;
    return std.mem.trimStart(u8, line[n + 1 ..], " \t");
}

/// No section is cut below this many bytes (a shorter one stays whole),
/// unless `max_chars` is too small for that many sections.
const min_share = 500;

/// Shares `max_chars` (bytes) between `texts` when together they are
/// longer, so that together they are at most max_chars. The floor is 500
/// bytes, or max_chars / texts.len when that is less: a text no longer
/// than the floor stays whole; the others share what is left in
/// proportion to their length, none below the floor, each cut at its last
/// paragraph or sentence end within its share. Cuts in place; true when
/// anything was cut. Pure.
pub fn share(a: Allocator, texts: [][]const u8, max_chars: usize) Error!bool {
    var total: usize = 0;
    for (texts) |t| total += t.len;
    if (total <= max_chars) return false;
    const floor = @min(min_share, max_chars / texts.len);
    // the short texts take at most floor * their number: the floor fits
    // for every long one
    var budget = max_chars;
    var rest: usize = 0;
    for (texts) |t| {
        if (t.len <= floor) budget -|= t.len else rest += t.len;
    }
    // a text whose share would be below the floor gets the floor, and the
    // others share what is left, until no share is below it
    const at_floor = try a.alloc(bool, texts.len);
    @memset(at_floor, false);
    var again = true;
    while (again) {
        again = false;
        for (texts, at_floor) |t, *f| {
            if (t.len <= floor or f.* or budget * t.len / rest >= floor) continue;
            f.* = true;
            budget -|= floor;
            rest -= t.len;
            again = true;
        }
    }
    var cut = false;
    for (texts, at_floor) |*t, f| {
        if (t.len <= floor) continue;
        const mine = if (f) floor else budget * t.len / rest;
        const shorter = out.cutSentence(t.*, mine);
        if (shorter.len < t.len) {
            t.* = shorter;
            cut = true;
        }
    }
    return cut;
}

// ---- districts ----

const districts_line = "Individual listings can be found in";
const district_note = "Listings are in the district articles: ask again with district.";

/// Whether a big city keeps its listings in district articles: a line
/// that starts "Individual listings can be found in", or a level-2
/// heading Districts (pl: Dzielnice). Pure.
pub fn hasDistricts(extract: []const u8, sections: []const Section) bool {
    for (sections) |s| {
        if (s.level != 2) continue;
        if (std.ascii.eqlIgnoreCase(s.heading, "Districts") or std.ascii.eqlIgnoreCase(s.heading, "Dzielnice")) return true;
    }
    var lines = std.mem.splitScalar(u8, extract, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), districts_line)) return true;
    }
    return false;
}

// ---- about's topic ----

pub const Topic = struct { lang: []const u8, title: []const u8 = "", qid: []const u8 = "" };

/// What about's `topic` names: `Q` and digits, a Wikidata id (`lang` is
/// `default_lang`); `xx:Title` (2 or 3 lower-case letters and a colon),
/// that language and title; anything else, a title in `default_lang`.
/// Trimmed; null when nothing is left to look up. Pure.
pub fn parseTopic(topic: []const u8, default_lang: []const u8) ?Topic {
    const t = std.mem.trim(u8, topic, " \t");
    if (t.len == 0) return null;
    if (isQid(t)) return .{ .lang = default_lang, .qid = t };
    if (std.mem.indexOfScalar(u8, t, ':')) |colon| {
        if (isLang(t[0..colon])) {
            const title = std.mem.trim(u8, t[colon + 1 ..], " \t");
            if (title.len == 0) return null;
            return .{ .lang = t[0..colon], .title = title };
        }
    }
    return .{ .lang = default_lang, .title = t };
}

fn isQid(s: []const u8) bool {
    if (s.len < 2 or s.len > 12 or s[0] != 'Q') return false;
    for (s[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// 2 or 3 lower-case letters: a language code, safe in a host name.
fn isLang(s: []const u8) bool {
    if (s.len < 2 or s.len > 3) return false;
    for (s) |ch| if (ch < 'a' or ch > 'z') return false;
    return true;
}

// ---- guide ----

pub const GuideIn = struct { place: []const u8, sections: []const []const u8 = &.{}, district: []const u8 = "", lang: []const u8 = "en", max_chars: u32 = 6000 };

const GuideItem = struct { key: []const u8, heading: []const u8, text: []const u8 };

const GuideAnswer = struct {
    title: []const u8,
    lang: []const u8,
    url: []const u8,
    sections: ?[]const GuideItem = null,
    missing: ?[]const []const u8 = null,
    available: ?[]const []const u8 = null,
    districts: ?[]const []const u8 = null,
    note: ?[]const u8 = null,
    cut: ?bool = null,
    more: ?u32 = null,
    source: []const u8,
};

/// Characters a MediaWiki title can't have (`|` would also ask for
/// another page).
const not_in_titles = "#<>[]|{}";

/// The languages Wikivoyage has an open edition in (the sitematrix,
/// 2026-12-06): another code answers with a redirect to the incubator or
/// with no host at all.
const voyage_langs = [_][]const u8{ "bn", "cs", "de", "el", "en", "eo", "es", "fa", "fi", "fr", "he", "hi", "id", "it", "ja", "ml", "nl", "pl", "ps", "pt", "ro", "ru", "shn", "sv", "tr", "uk", "vi", "zh" };

const closest_note = "This is Wikivoyage's closest article to the place asked; check it is the one meant.";

pub fn runGuide(e: *Env, a: Allocator, in: GuideIn) Error!Result {
    if (!isLang(in.lang)) return e.fail(a, "guide: lang is a language code such as en or pl.", .{});
    if (!isAny(in.lang, &voyage_langs)) return e.fail(a, "guide: Wikivoyage has no edition in {s}; try en.", .{in.lang});
    if (in.max_chars < 1000 or in.max_chars > 10000) return e.fail(a, "guide: max_chars is a whole number from 1000 to 10000.", .{});
    const place = std.mem.trim(u8, in.place, " \t");
    if (place.len == 0) return e.fail(a, "guide needs place.", .{});
    const district = std.mem.trim(u8, in.district, " \t/");
    if (std.mem.indexOfAny(u8, district, not_in_titles) != null) return e.fail(a, "guide: district can't have any of # < > [ ] | {{ }}.", .{});
    const lang = in.lang;

    // 1. the article's title
    const found = try findTitle(e, a, place, lang) orelse return e.fail(a, "Wikivoyage ({s}) has no article for {s}.", .{ lang, place });
    const found_title = found.title;
    const asked_title = if (district.len == 0)
        found_title
    else if (std.mem.startsWith(u8, district, found_title) and district.len > found_title.len and district[found_title.len] == '/')
        district // the district already names its city
    else
        try std.fmt.allocPrint(a, "{s}/{s}", .{ found_title, district });

    // 2. its text
    const page = try readExtract(e, a, asked_title, lang);

    // 3, 4. its sections
    const sections = try split(a, page.extract);
    const keys: []const []const u8 = if (in.sections.len > 0) in.sections else &default_keys;
    const picked = try pick(a, sections, keys, lang);

    // 5. cleaned
    const texts = try a.alloc([]const u8, picked.found.len);
    for (picked.found, texts) |f, *t| t.* = try clean(a, f.text);

    const base = try e.base(a, .wikivoyage, lang);
    const url = try std.fmt.allocPrint(a, "{s}/wiki/{s}", .{ base, try out.encodePath(a, page.title) });
    const items = try a.alloc(GuideItem, texts.len);
    for (picked.found, items) |f, *it| it.* = .{ .key = f.key, .heading = out.cut(f.heading, max_name), .text = "" };
    var ans: GuideAnswer = .{
        .title = page.title,
        .lang = lang,
        .url = url,
        .sections = if (items.len > 0) items else null,
        .missing = if (picked.missing.len > 0) picked.missing else null,
        .available = if (picked.available.len > 0) picked.available else null,
        .source = try out.srcWiki(a, "Wikivoyage", page.title, url),
    };

    // 6. the district articles
    if (district.len == 0 and hasDistricts(page.extract, sections)) {
        if (listDistricts(e, a, page.title, lang)) |names| {
            if (names.len > 0) {
                ans.districts = names;
                ans.note = district_note;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // the list is an extra: the guide text still answers
            error.Failed => {
                e.why = "";
                ans.note = district_note;
            },
        }
    }
    // a search may find another place ("Rzym" on en is Rymättylä)
    if (found.searched and !try namesOverlap(a, found_title, place))
        ans.note = if (ans.note) |n| try std.fmt.allocPrint(a, "{s} {s}", .{ closest_note, n }) else closest_note;

    // 5. shared: max_chars, and no more than the answer has room for
    const max_out: usize = e.cfg.max_output;
    const bare = (try out.json(a, ans)).len;
    var budget: usize = @min(in.max_chars, max_out -| bare);
    var tries: u8 = 0;
    while (true) : (tries += 1) {
        const shared = try a.dupe([]const u8, texts);
        const cut = try share(a, shared, budget);
        for (items, shared) |*it, t| it.text = t;
        ans.cut = if (cut) true else null;
        const len = (try out.json(a, ans)).len;
        if (len <= max_out or tries == 2) break;
        // escapes (\n, \") made the texts longer in JSON: take that off too
        const over = len - max_out;
        if (budget <= over) break;
        budget -= over;
    }
    const text = out.fit(a, ans, "sections", max_out) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooBig => return e.fail(a, "The answer would be too long; ask for less.", .{}),
    };
    return .{ .text = text };
}

/// An article's title, and whether a search found it (it may be another
/// place than the one asked) rather than the exact title.
const Title = struct { title: []const u8, searched: bool };

/// The article for `place` on `lang`'s Wikivoyage. On en: the first title
/// of opensearch. On another language: en's page of exactly that title
/// through its langlink to `lang`, else `lang`'s own first title. en's
/// search is never asked for another language: it is fuzzy and finds
/// other places for names in that language ("Neapol", Naples in Polish,
/// gives Nepal). Null: none.
fn findTitle(e: *Env, a: Allocator, place: []const u8, lang: []const u8) Error!?Title {
    // an English name (Vienna, Krakow): en's page of exactly that title,
    // redirects followed, and its langlink
    if (!eql(lang, "en") and std.mem.indexOfAny(u8, place, not_in_titles) == null) {
        if (try langlink(e, a, place, lang)) |t| return .{ .title = t, .searched = false };
    }
    // a name in the language itself (Neapol, Wiedeń): its own search
    const t = try search(e, a, place, lang) orelse return null;
    return .{ .title = t, .searched = true };
}

/// Whether `title` or `place`, folded, holds the other.
fn namesOverlap(a: Allocator, title: []const u8, place: []const u8) Error!bool {
    const t = try out.fold(a, title);
    const p = try out.fold(a, place);
    return std.mem.indexOf(u8, t, p) != null or std.mem.indexOf(u8, p, t) != null;
}

fn search(e: *Env, a: Allocator, place: []const u8, lang: []const u8) Error!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "/w/api.php?action=opensearch&search={s}&limit=5&namespace=0&redirects=resolve&format=json", .{try out.encode(a, place)});
    const v = try actionJson(e, a, .{ .source = .wikivoyage, .op = "opensearch", .lang = lang, .path = path });
    const first = std.mem.trim(u8, jv.str(jv.at(v, &.{ "1", "0" })) orelse "", " \t");
    return if (first.len > 0) first else null;
}

fn langlink(e: *Env, a: Allocator, en_title: []const u8, lang: []const u8) Error!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "/w/api.php?action=query&prop=langlinks&titles={s}&lllang={s}&redirects=1&format=json&formatversion=2", .{ try out.encode(a, en_title), lang });
    const v = try actionJson(e, a, .{ .source = .wikivoyage, .op = "langlinks", .lang = "en", .path = path });
    const t = std.mem.trim(u8, jv.str(jv.at(v, &.{ "query", "pages", "0", "langlinks", "0", "title" })) orelse "", " \t");
    return if (t.len > 0) t else null;
}

const Page = struct { title: []const u8, extract: []const u8 };

/// The whole page as plain text, with its title after redirects.
fn readExtract(e: *Env, a: Allocator, title: []const u8, lang: []const u8) Error!Page {
    const path = try std.fmt.allocPrint(a, "/w/api.php?action=query&prop=extracts&titles={s}&explaintext=1&exsectionformat=wiki&redirects=1&format=json&formatversion=2", .{try out.encode(a, title)});
    const v = try actionJson(e, a, .{ .source = .wikivoyage, .op = "extract", .lang = lang, .path = path });
    const page = jv.at(v, &.{ "query", "pages", "0" }) orelse return e.fail(a, "No article {s}.", .{title});
    if (jv.get(page, "missing") != null or jv.get(page, "invalid") != null) return e.fail(a, "No article {s}.", .{title});
    const own = jv.str(jv.get(page, "title")) orelse "";
    return .{ .title = if (own.len > 0) own else title, .extract = jv.str(jv.get(page, "extract")) orelse "" };
}

/// The district articles TITLE/NAME: their NAMEs, at most 30, each cut to
/// 120 bytes.
fn listDistricts(e: *Env, a: Allocator, title: []const u8, lang: []const u8) Error![]const []const u8 {
    const prefix = try std.fmt.allocPrint(a, "{s}/", .{title});
    const path = try std.fmt.allocPrint(a, "/w/api.php?action=query&list=allpages&apprefix={s}&apnamespace=0&aplimit=50&apfilterredir=nonredirects&format=json&formatversion=2", .{try out.encode(a, prefix)});
    const v = try actionJson(e, a, .{ .source = .wikivoyage, .op = "allpages", .lang = lang, .path = path });
    var names: std.ArrayList([]const u8) = .empty;
    for (jv.arr(jv.at(v, &.{ "query", "allpages" })) orelse &.{}) |p| {
        if (names.items.len == max_districts) break;
        const t = jv.str(jv.get(p, "title")) orelse continue;
        if (!std.mem.startsWith(u8, t, prefix) or t.len == prefix.len) continue;
        const name = out.cut(t[prefix.len..], max_name);
        if (!hasExact(names.items, name)) try names.append(a, name);
    }
    return names.items;
}

/// District names the answer lists at most.
const max_districts = 30;

/// e.getJson, then the Action API's `error` object (sent with HTTP 200)
/// as a failure with its `info`.
fn actionJson(e: *Env, a: Allocator, req: fetch.Request) Error!jv.Value {
    const v = try e.getJson(a, req);
    if (jv.get(v, "error")) |err| {
        const info = jv.str(jv.get(err, "info")) orelse jv.str(jv.get(err, "code")) orelse "";
        return e.fail(a, "{s} answered with an error: {s}", .{ fetch.label(req.source), try reason(a, info) });
    }
    return v;
}

/// A service's own error text as the end of a sentence: one line, at
/// most 200 bytes, ending in a full stop.
fn reason(a: Allocator, info: []const u8) Error![]const u8 {
    const line = out.cut(try out.oneLine(a, info), 200);
    if (line.len == 0) return "no reason given.";
    return switch (line[line.len - 1]) {
        '.', '!', '?' => line,
        else => try std.fmt.allocPrint(a, "{s}.", .{line}),
    };
}

// ---- about ----

pub const AboutIn = struct { topic: []const u8, lang: []const u8 = "en" };

const AboutAnswer = struct {
    title: []const u8,
    description: ?[]const u8 = null,
    extract: ?[]const u8 = null,
    lat: ?f64 = null,
    lon: ?f64 = null,
    wikidata: ?[]const u8 = null,
    url: []const u8,
    note: ?[]const u8 = null,
    source: []const u8,
};

/// Bytes of a summary's lead paragraph in the answer.
const max_extract = 1200;
/// Bytes of a summary's description.
const max_description = 300;

pub fn runAbout(e: *Env, a: Allocator, in: AboutIn) Error!Result {
    if (!isLang(in.lang)) return e.fail(a, "about: lang is a language code such as en or pl.", .{});
    const topic = parseTopic(in.topic, in.lang) orelse return e.fail(a, "about needs topic.", .{});
    var lang = topic.lang;
    var title = topic.title;
    if (topic.qid.len > 0) {
        const link = try sitelink(e, a, topic.qid, lang) orelse {
            if (eql(lang, "en")) return e.fail(a, "Wikidata item {s} has no Wikipedia article in en.", .{topic.qid});
            return e.fail(a, "Wikidata item {s} has no Wikipedia article in {s} or en.", .{ topic.qid, lang });
        };
        lang = link.lang;
        title = link.title;
    }

    const path = try std.fmt.allocPrint(a, "/api/rest_v1/page/summary/{s}", .{try out.encodePath(a, title)});
    const got = try e.get(a, .{ .source = .wikipedia, .op = "summary", .lang = lang, .path = path });
    // summary follows redirects itself: a redirect is to the incubator
    if (got.status >= 300 and got.status < 400) return e.fail(a, "Wikipedia has no edition in {s}.", .{lang});
    if (got.status == 404) return e.fail(a, "No Wikipedia article called {s} in {s}.", .{ title, lang });
    if (got.status != 200) return e.fail(a, "Wikipedia answered HTTP {d}.", .{got.status});
    const v = jv.parse(a, got.body) orelse return e.fail(a, "Wikipedia's answer wasn't JSON.", .{});

    const shown = nonEmpty(jv.str(jv.at(v, &.{ "titles", "normalized" }))) orelse nonEmpty(jv.str(jv.get(v, "title"))) orelse title;
    const base = try e.base(a, .wikipedia, lang);
    const url = try std.fmt.allocPrint(a, "{s}/wiki/{s}", .{ base, try out.encodePath(a, shown) });
    var ans: AboutAnswer = .{
        .title = shown,
        .description = if (nonEmpty(jv.str(jv.get(v, "description")))) |d| out.cut(try out.oneLine(a, d), max_description) else null,
        .wikidata = nonEmpty(jv.str(jv.get(v, "wikibase_item"))),
        .url = url,
        .source = try out.srcWiki(a, "Wikipedia", shown, url),
    };
    if (jv.num(jv.at(v, &.{ "coordinates", "lat" }))) |lat| if (jv.num(jv.at(v, &.{ "coordinates", "lon" }))) |lon| {
        ans.lat = out.round(lat, 5);
        ans.lon = out.round(lon, 5);
    };
    if (eql(jv.str(jv.get(v, "type")) orelse "", "disambiguation")) {
        ans.note = "Several articles have this name; give a more exact title.";
    } else if (nonEmpty(jv.str(jv.get(v, "extract")))) |x| {
        ans.extract = nonEmpty(out.cutSentence(std.mem.trim(u8, x, " \t\r\n"), max_extract));
    }

    const max_out: usize = e.cfg.max_output;
    var text = try out.json(a, ans);
    if (text.len > max_out) if (ans.extract) |x| {
        ans.extract = nonEmpty(out.cutSentence(x, x.len -| (text.len - max_out)));
        text = try out.json(a, ans);
    };
    if (text.len > max_out) return e.fail(a, "The answer would be too long; ask for less.", .{});
    return .{ .text = text };
}

const Link = struct { lang: []const u8, title: []const u8 };

/// The Wikipedia article of a Wikidata item: on `lang`'s Wikipedia, else
/// on en's. Null: neither has one.
fn sitelink(e: *Env, a: Allocator, qid: []const u8, lang: []const u8) Error!?Link {
    const filter = if (eql(lang, "en")) "enwiki" else try std.fmt.allocPrint(a, "{s}wiki%7Cenwiki", .{lang});
    const path = try std.fmt.allocPrint(a, "/w/api.php?action=wbgetentities&ids={s}&props=sitelinks&sitefilter={s}&format=json&formatversion=2", .{ qid, filter });
    const v = try actionJson(e, a, .{ .source = .wikidata, .op = "sitelinks", .path = path });
    const entities = jv.get(v, "entities") orelse return null;
    // a merged item answers under the id asked, but take any one
    const entity = jv.get(entities, qid) orelse first: {
        if (entities != .object) return null;
        const values = entities.object.values();
        break :first if (values.len > 0) values[0] else return null;
    };
    const links = jv.get(entity, "sitelinks");
    const own = try std.fmt.allocPrint(a, "{s}wiki", .{lang});
    if (nonEmpty(jv.str(jv.at(links, &.{ own, "title" })))) |t| return .{ .lang = lang, .title = t };
    if (nonEmpty(jv.str(jv.at(links, &.{ "enwiki", "title" })))) |t| return .{ .lang = "en", .title = t };
    return null;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const x = s orelse return null;
    return if (x.len > 0) x else null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

// ---- tests ----

const tt = std.testing;
const Config = std.meta.Child(@FieldType(Env, "cfg"));

/// 2026-12-07T07:30:00+01:00
const test_now = 1796625000;

const fx_opensearch = @embedFile("testdata/wikivoyage.opensearch.json");
const fx_langlinks = @embedFile("testdata/wikivoyage.langlinks.json");
const fx_extract = @embedFile("testdata/wikivoyage.extract.json");
const fx_allpages = @embedFile("testdata/wikivoyage.allpages.json");
const fx_summary = @embedFile("testdata/wikipedia.summary.json");
const fx_summary_404 = @embedFile("testdata/wikipedia.summary.404.json");
const fx_disambiguation = @embedFile("testdata/wikipedia.summary.disambiguation.json");
const fx_sitelinks = @embedFile("testdata/wikidata.sitelinks.json");

/// pl Wikivoyage's Kraków in the real shape, with its real level-2
/// headings (2026-12) and made-up text. Its listings have no marker
/// numbers, and its districts are a section with its own listings, no
/// district articles.
const pl_extract =
    \\{"batchcomplete":true,"query":{"pages":[{"pageid":1117,"ns":0,"title":"Kraków","extract":"Przykładowe Miasto to zmyślone miejsce do testów planmcp.\n\n== Charakterystyka ==\nPrzykładowe zdanie o historii.\n\n== Dojazd ==\nPrzykładowe zdanie o lotnisku.\n\n== Transport ==\nPrzykładowe zdanie o dworcu.\n\n=== Komunikacja miejska ===\nPrzykładowe zdanie o tramwajach.\n\n== Atrakcje ==\nPrzykładowy Zamek na wzgórzu. Przykładowe zdanie o komnatach.\n\n== Dzielnice miasta ==\nPrzykładowe zdanie o dzielnicach.\n\n== Rozrywka ==\nPrzykładowe zdanie o spacerach.\n\n== Zakupy ==\nPrzykładowe zdanie o targu.\n\n== Gastronomia ==\nPrzykładowe zdanie o zupie.\n\n== Noclegi ==\nPrzykładowe zdanie o hotelu.\n\n== Konsulaty ==\nPrzykładowe zdanie o konsulacie.\n\n== W okolicy ==\nPrzykładowe zdanie o kopalni soli."}]}}
;

/// A Canned fetcher, an Env over it and the call's arena.
const Fx = struct {
    arena: std.heap.ArenaAllocator,
    canned: fetch.Canned,
    cfg: Config = .{},
    e: Env = undefined,

    fn init(fx: *Fx, rules: []const fetch.Canned.Rule) void {
        fx.* = .{ .arena = .init(tt.allocator), .canned = .{ .gpa = tt.allocator, .rules = rules } };
        fx.e = env.testEnv(fx.canned.fetcher(), &fx.cfg, test_now);
    }

    fn deinit(fx: *Fx) void {
        fx.canned.deinit();
        fx.arena.deinit();
    }

    fn alloc(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }

    /// The answer read back: one line, within max_output, no empty
    /// field, `source` last.
    fn answer(fx: *Fx, r: Error!Result) !jv.Value {
        const res = r catch |err| {
            std.debug.print("unexpected failure: {s}\n", .{fx.e.why});
            return err;
        };
        try tt.expect(!res.is_error);
        try tt.expect(std.mem.indexOfScalar(u8, res.text, '\n') == null);
        try tt.expect(res.text.len <= fx.cfg.max_output);
        const v = jv.parse(fx.alloc(), res.text) orelse return error.TestUnexpectedResult;
        try tt.expect(v == .object);
        const keys = v.object.keys();
        try tt.expectEqualStrings("source", keys[keys.len - 1]);
        try tt.expect(noEmptyField(v));
        return v;
    }

    /// The sentence of a failed call.
    fn failure(fx: *Fx, r: Error!Result) ![]const u8 {
        if (r) |res| {
            std.debug.print("expected a failure, got {s}\n", .{res.text});
            return error.TestUnexpectedResult;
        } else |err| {
            if (err != error.Failed) return err;
            return fx.e.why;
        }
    }

    fn call(fx: *Fx, i: usize) []const u8 {
        return fx.canned.calls.items[i];
    }
};

fn noEmptyField(v: jv.Value) bool {
    return switch (v) {
        .string => |s| s.len > 0,
        .array => |list| list.items.len > 0 and for (list.items) |x| {
            if (!noEmptyField(x)) break false;
        } else true,
        .object => |o| for (o.values()) |x| {
            if (!noEmptyField(x)) break false;
        } else true,
        else => true,
    };
}

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, s, part) != null;
}

/// The extract of a fixture: query.pages[0].extract.
fn extractOf(a: Allocator, body: []const u8) ![]const u8 {
    return jv.str(jv.at(jv.parse(a, body), &.{ "query", "pages", "0", "extract" })) orelse error.TestUnexpectedResult;
}

/// An extract answer in the real shape around `title` and `extract`.
fn extractBody(a: Allocator, title: []const u8, extract: []const u8) ![]const u8 {
    const P = struct { pageid: u32 = 1, ns: u8 = 0, title: []const u8, extract: []const u8 };
    const Q = struct { pages: []const P };
    const B = struct { batchcomplete: bool = true, query: Q };
    const pages = try a.dupe(P, &.{.{ .title = title, .extract = extract }});
    return out.json(a, B{ .query = .{ .pages = pages } });
}

/// `s` `n` times.
fn repeat(a: Allocator, s: []const u8, n: usize) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (0..n) |_| try o.appendSlice(a, s);
    return o.items;
}

/// `n` made-up sentences, each ending ". ".
fn sentences(a: Allocator, what: []const u8, n: usize) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (0..n) |i| try o.print(a, "Example sentence {d} about the {s}. ", .{ i, what });
    return std.mem.trimEnd(u8, o.items, " ");
}

test "every_declaration_compiles" {
    std.testing.refAllDecls(@This());
}

test "split_reads_the_levels_and_keeps_a_subsection_inside_its_section" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, try extractOf(a, fx_extract));
    const want = [_]struct { u8, []const u8 }{ .{ 2, "Understand" }, .{ 2, "Districts" }, .{ 2, "Get in" }, .{ 2, "See" }, .{ 2, "Do" }, .{ 3, "Events" }, .{ 2, "Eat" }, .{ 2, "Go next" } };
    try tt.expectEqual(want.len, s.len);
    for (want, s) |w, got| {
        try tt.expectEqual(w[0], got.level);
        try tt.expectEqualStrings(w[1], got.heading);
    }
    // Do holds Events, heading line and all; Events alone ends where Do ends
    try tt.expectEqualStrings("Example sentence about walking tours. Example sentence about the river boats.\n\n=== Events ===\nExample sentence about a festival in summer. Example sentence about a market in December.", s[4].text);
    try tt.expectEqualStrings("Example sentence about a festival in summer. Example sentence about a market in December.", s[5].text);
    // the blank line after See's heading is trimmed; the lead is no section
    try tt.expect(std.mem.startsWith(u8, s[3].text, "Individual listings can be found in"));
    try tt.expectEqualStrings("Example sentence about a salt mine nearby.", s[7].text);
    for (s) |x| try tt.expect(!has(x.text, "Example City is a made-up place"));
}

test "split_takes_only_lines_that_are_headings" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqual(@as(usize, 0), (try split(a, "")).len);
    try tt.expectEqual(@as(usize, 0), (try split(a, "Only a lead.\nNo headings here.")).len);
    const text = "Lead.\r\n== One ==\r\nText one.\r\n===== Five =====\r\n== Two ===\r\n==Tight==\r\nx == Mid ==\r\n= Single =\r\n==   ==\r\n=== Sub ===\r\nSub text.\r\n==== Deep ====\r\nDeep text.\r\n== A = B ==\r\nLast.";
    const s = try split(a, text);
    try tt.expectEqual(@as(usize, 4), s.len);
    try tt.expectEqualStrings("One", s[0].heading);
    try tt.expectEqual(@as(u8, 2), s[0].level);
    // the lines that are no headings stay in One's text, with Sub and Deep
    try tt.expect(has(s[0].text, "===== Five ====="));
    try tt.expect(has(s[0].text, "== Two ==="));
    try tt.expect(has(s[0].text, "==Tight=="));
    try tt.expect(has(s[0].text, "Deep text."));
    try tt.expect(!has(s[0].text, "Last."));
    try tt.expectEqualStrings("Sub", s[1].heading);
    try tt.expectEqual(@as(u8, 3), s[1].level);
    try tt.expectEqualStrings("Sub text.\r\n==== Deep ====\r\nDeep text.", s[1].text);
    try tt.expectEqual(@as(u8, 4), s[2].level);
    try tt.expectEqualStrings("Deep text.", s[2].text);
    try tt.expectEqualStrings("A = B", s[3].heading);
    try tt.expectEqualStrings("Last.", s[3].text);
    // a heading on the last line has an empty text
    const end = try split(a, "Text.\n== End ==");
    try tt.expectEqual(@as(usize, 1), end.len);
    try tt.expectEqualStrings("", end[0].text);
}

test "pick_finds_english_keys_and_literal_headings" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, try extractOf(a, fx_extract));
    const p = try pick(a, s, &.{ "see", " events ", "get in", "Go-Next" }, "en");
    try tt.expectEqual(@as(usize, 4), p.found.len);
    try tt.expectEqualStrings("see", p.found[0].key);
    try tt.expectEqualStrings("See", p.found[0].heading);
    // a heading as asked, case ignored, keeps the words asked as its key
    try tt.expectEqualStrings("events", p.found[1].key);
    try tt.expectEqualStrings("Events", p.found[1].heading);
    try tt.expectEqualStrings("Example sentence about a festival in summer. Example sentence about a market in December.", p.found[1].text);
    // "get in" is the key get_in
    try tt.expectEqualStrings("get_in", p.found[2].key);
    try tt.expectEqualStrings("Get in", p.found[2].heading);
    try tt.expectEqualStrings("go_next", p.found[3].key);
    try tt.expectEqual(@as(usize, 0), p.missing.len);
    try tt.expectEqual(@as(usize, 0), p.available.len);
    // a key, case ignored; Do holds Events
    const do = try pick(a, s, &.{"DO"}, "en");
    try tt.expectEqual(@as(usize, 1), do.found.len);
    try tt.expectEqualStrings("do", do.found[0].key);
    try tt.expectEqualStrings("Do", do.found[0].heading);
    try tt.expect(has(do.found[0].text, "=== Events ==="));
    // asked again: once
    const twice = try pick(a, s, &.{ "see", "see", "See" }, "en");
    try tt.expectEqual(@as(usize, 1), twice.found.len);
    // Events comes with Do, not again on its own
    const nested = try pick(a, s, &.{ "do", "Events" }, "en");
    try tt.expectEqual(@as(usize, 1), nested.found.len);
    try tt.expectEqual(@as(usize, 0), nested.missing.len);
    // asked before Do, Events goes when Do comes: its text once
    const parent_later = try pick(a, s, &.{ "Events", "do" }, "en");
    try tt.expectEqual(@as(usize, 1), parent_later.found.len);
    try tt.expectEqualStrings("Do", parent_later.found[0].heading);
    try tt.expectEqualStrings("do", parent_later.found[0].key);
    try tt.expect(has(parent_later.found[0].text, "=== Events ==="));
    try tt.expectEqual(@as(usize, 0), parent_later.missing.len);
    // sections found before and after the parent stay, in the order asked
    const around = try pick(a, s, &.{ "see", "Events", "eat", "do" }, "en");
    try tt.expectEqual(@as(usize, 3), around.found.len);
    try tt.expectEqualStrings("See", around.found[0].heading);
    try tt.expectEqualStrings("Eat", around.found[1].heading);
    try tt.expectEqualStrings("Do", around.found[2].heading);
    // en headings don't stand for the keys on pl
    const on_pl = try pick(a, s, &.{"see"}, "pl");
    try tt.expectEqual(@as(usize, 0), on_pl.found.len);
    try tt.expectEqualStrings("see", on_pl.missing[0]);
}

test "pick_finds_polish_headings_for_the_keys" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, try extractOf(a, pl_extract));
    const p = try pick(a, s, &.{ "see", "get_around", "do", "ROZRYWKA", "eat", "go_next", "understand", "get_in", "sleep", "buy", "drink" }, "pl");
    const want = [_]struct { []const u8, []const u8 }{ .{ "see", "Atrakcje" }, .{ "get_around", "Transport" }, .{ "do", "Rozrywka" }, .{ "eat", "Gastronomia" }, .{ "go_next", "W okolicy" }, .{ "understand", "Charakterystyka" }, .{ "get_in", "Dojazd" }, .{ "sleep", "Noclegi" }, .{ "buy", "Zakupy" } };
    try tt.expectEqual(want.len, p.found.len);
    for (want, p.found) |w, f| {
        try tt.expectEqualStrings(w[0], f.key);
        try tt.expectEqualStrings(w[1], f.heading);
    }
    // Transport holds Komunikacja miejska: found once, with it
    try tt.expect(has(p.found[1].text, "Przykładowe zdanie o tramwajach."));
    // Rozrywka as a heading came with do already; Kraków has no drink
    try tt.expectEqual(@as(usize, 1), p.missing.len);
    try tt.expectEqualStrings("drink", p.missing[0]);
    try tt.expectEqual(@as(usize, 11), p.available.len);
    try tt.expectEqualStrings("Dzielnice miasta", p.available[4]);
    // accents ignored too: Zycie nocne is Życie nocne
    const other = try split(a, "== Życie nocne ==\nPrzykładowe zdanie o klubach.\n\n== Czego się napić ==\nPrzykładowe zdanie o kawie.");
    const plain = try pick(a, other, &.{"zycie nocne"}, "pl");
    try tt.expectEqual(@as(usize, 1), plain.found.len);
    try tt.expectEqualStrings("Życie nocne", plain.found[0].heading);
    // drink stands for both headings, in article order
    const drink = try pick(a, other, &.{"drink"}, "pl");
    try tt.expectEqual(@as(usize, 2), drink.found.len);
    try tt.expectEqualStrings("Czego się napić", drink.found[1].heading);
}

test "pick_finds_go_next_under_the_headings_pl_articles_use" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Warszawa has Gdzie dalej and Najbliższe okolice, Kraków W okolicy
    const s = try split(a, "Przykładowe zdanie.\n\n== Noclegi ==\nPrzykładowe zdanie o hotelu.\n\n== Gdzie dalej ==\nPrzykładowe zdanie o górach.\n\n== W okolicy ==\nPrzykładowe zdanie o kopalni soli.\n\n== Najbliższe okolice ==\nPrzykładowe zdanie o lesie.");
    const p = try pick(a, s, &.{"go_next"}, "pl");
    try tt.expectEqual(@as(usize, 3), p.found.len);
    for (p.found) |f| try tt.expectEqualStrings("go_next", f.key);
    try tt.expectEqualStrings("Gdzie dalej", p.found[0].heading);
    try tt.expectEqualStrings("W okolicy", p.found[1].heading);
    try tt.expectEqualStrings("Najbliższe okolice", p.found[2].heading);
    try tt.expectEqual(@as(usize, 0), p.missing.len);
}

test "split_and_pick_stay_small_on_a_page_with_thousands_of_headings" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..2500) |i| try text.print(a, "== See ==\nExample sentence {d}.\n", .{i});
    const s = try split(a, text.items);
    // the first 2000 headings; the last section runs to the end
    try tt.expectEqual(@as(usize, max_heads), s.len);
    try tt.expect(std.mem.endsWith(u8, s[s.len - 1].text, "Example sentence 2499."));
    // every See matches, 30 are found
    const p = try pick(a, s, &.{ "see", "sleep" }, "en");
    try tt.expectEqual(@as(usize, max_found), p.found.len);
    try tt.expectEqualStrings("Example sentence 29.", p.found[29].text);
    // available lists See once
    try tt.expectEqual(@as(usize, 1), p.available.len);
}

test "pick_lists_what_is_missing_and_the_level_2_headings" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, try extractOf(a, fx_extract));
    const p = try pick(a, s, &.{ "eat", "sleep", "Nightlife", "SLEEP", "", "  " }, "en");
    try tt.expectEqual(@as(usize, 1), p.found.len);
    try tt.expectEqualStrings("Eat", p.found[0].heading);
    try tt.expectEqual(@as(usize, 2), p.missing.len);
    try tt.expectEqualStrings("sleep", p.missing[0]);
    try tt.expectEqualStrings("Nightlife", p.missing[1]);
    const want = [_][]const u8{ "Understand", "Districts", "Get in", "See", "Do", "Eat", "Go next" };
    try tt.expectEqual(want.len, p.available.len);
    for (want, p.available) |w, got| try tt.expectEqualStrings(w, got);
    // nothing in an article without sections
    const none = try pick(a, &.{}, &.{"see"}, "en");
    try tt.expectEqual(@as(usize, 0), none.found.len);
    try tt.expectEqual(@as(usize, 1), none.missing.len);
    try tt.expectEqual(@as(usize, 0), none.available.len);
}

test "clean_drops_marker_numbers_and_runs_of_blank_lines" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, try extractOf(a, fx_extract));
    const see = try clean(a, s[3].text);
    try tt.expectEqualStrings("Individual listings can be found in Kraków's district articles\nExample Castle on the hill. Example sentence about its halls and gardens.\nExample Market Square, the centre of the old town. Example sentence about its hall.\nExample Gate at the end of the old walls.", see);
    const text = "\n\n  12 Example Hall.  \n\n\n\n1234 steps up the tower.\n7\n999 Example Gate.\n- The 4 Example Museum.\n\n\n";
    try tt.expectEqualStrings("Example Hall.\n\n1234 steps up the tower.\n7\nExample Gate.\n- The 4 Example Museum.", try clean(a, text));
    // listings stand in any section: Get in has the airport and stations
    const get_in = "Example sentence about the trains.\n\n1 Example Airport (EXA IATA). Example sentence about the bus to town.\n2 Example Central railway station, Example Street 1.";
    try tt.expectEqualStrings("Example sentence about the trains.\n\nExample Airport (EXA IATA). Example sentence about the bus to town.\nExample Central railway station, Example Street 1.", try clean(a, get_in));
    try tt.expectEqualStrings("", try clean(a, "\n \n\t\n"));
}

test "share_cuts_at_sentence_ends_in_proportion_and_sets_cut" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try sentences(a, "old town", 80); // about 3000 bytes
    const mid = try sentences(a, "river", 30); // about 1000 bytes
    const short = try sentences(a, "hill", 8); // under 500 bytes
    try tt.expect(short.len <= min_share);
    // in proportion when no share is below the floor
    var two = [_][]const u8{ long, mid };
    try tt.expect(try share(a, &two, 3000));
    for (two, [_][]const u8{ long, mid }) |t, whole| {
        const mine = 3000 * whole.len / (long.len + mid.len);
        try tt.expect(mine > min_share);
        try tt.expect(t.len <= mine and t.len > mine - 60);
        try tt.expect(std.mem.endsWith(u8, t, "."));
        try tt.expect(std.mem.startsWith(u8, whole, t));
    }
    // mid's share in proportion is below 500: it gets 500, long the rest,
    // and short stays whole
    var texts = [_][]const u8{ long, mid, short };
    try tt.expect(try share(a, &texts, 2000));
    try tt.expect((2000 - short.len) * mid.len / (long.len + mid.len) < min_share);
    const long_share = 2000 - short.len - min_share;
    try tt.expect(texts[0].len <= long_share and texts[0].len > long_share - 60);
    try tt.expect(texts[1].len <= min_share and texts[1].len > min_share - 60);
    for (texts[0..2]) |t| try tt.expect(std.mem.endsWith(u8, t, "."));
    try tt.expect(std.mem.startsWith(u8, long, texts[0]));
    try tt.expectEqualStrings(short, texts[2]);
    try tt.expect(texts[0].len + texts[1].len + texts[2].len <= 2000);
    // together under max_chars: nothing cut
    var fits = [_][]const u8{ mid, short };
    try tt.expect(!try share(a, &fits, 6000));
    try tt.expectEqualStrings(mid, fits[0]);
    // a paragraph end is a place to cut too
    var paras = [_][]const u8{try std.fmt.allocPrint(a, "Example words with no full stop\n\n{s}", .{try repeat(a, "word ", 300)})};
    try tt.expect(try share(a, &paras, 1000));
    try tt.expectEqualStrings("Example words with no full stop", paras[0]);
    // many texts: the floor is max_chars / their number, and together
    // they stay within max_chars
    var smalls = [_][]const u8{ short, short, short, short };
    try tt.expect(try share(a, &smalls, 1000));
    for (smalls) |t| try tt.expect(t.len <= 250 and t.len > 200 and std.mem.endsWith(u8, t, "."));
    var eleven: [11][]const u8 = @splat(mid);
    try tt.expect(try share(a, &eleven, 1000));
    var sum: usize = 0;
    for (eleven) |t| sum += t.len;
    try tt.expect(sum <= 1000 and sum > 500);
    // a text no longer than the floor stays whole
    var tiny = [_][]const u8{ "Example sentence.", long };
    try tt.expect(try share(a, &tiny, 1000));
    try tt.expectEqualStrings("Example sentence.", tiny[0]);
    try tt.expect(tiny[1].len <= 1000 - tiny[0].len);
    // a text with no sentence end is cut on a UTF-8 boundary
    var words = [_][]const u8{try repeat(a, "żółw ", 300)};
    try tt.expect(try share(a, &words, 1000));
    try tt.expect(words[0].len <= 1000);
    try tt.expect(std.unicode.utf8ValidateSlice(words[0]));
}

test "has_districts_by_the_listings_line_or_a_districts_heading" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extract = try extractOf(a, fx_extract);
    try tt.expect(hasDistricts(extract, try split(a, extract)));
    const line_only = "== See ==\nIndividual listings can be found in Example City's district articles\n";
    try tt.expect(hasDistricts(line_only, try split(a, line_only)));
    const heading_only = "== Districts ==\nExample sentence.";
    try tt.expect(hasDistricts(heading_only, try split(a, heading_only)));
    const pl_heading = "== Dzielnice ==\nPrzykładowe zdanie.";
    try tt.expect(hasDistricts(pl_heading, try split(a, pl_heading)));
    // pl Kraków describes its districts with its own listings
    const pl = try extractOf(a, pl_extract);
    try tt.expect(!hasDistricts(pl, try split(a, pl)));
    // a subsection called Districts, or the words inside a line, are not it
    const sub = "== See ==\n=== Districts ===\nThe guide says Individual listings can be found in the districts.";
    try tt.expect(!hasDistricts(sub, try split(a, sub)));
    try tt.expect(!hasDistricts("", &.{}));
}

test "parse_topic_reads_ids_language_prefixes_and_titles" {
    const q = parseTopic("Q18820", "en").?;
    try tt.expectEqualStrings("Q18820", q.qid);
    try tt.expectEqualStrings("en", q.lang);
    try tt.expectEqualStrings("", q.title);
    const pl = parseTopic("pl:Sukiennice", "en").?;
    try tt.expectEqualStrings("pl", pl.lang);
    try tt.expectEqualStrings("Sukiennice", pl.title);
    try tt.expectEqualStrings("", pl.qid);
    const title = parseTopic("Wawel Castle", "de").?;
    try tt.expectEqualStrings("de", title.lang);
    try tt.expectEqualStrings("Wawel Castle", title.title);
    try tt.expectEqualStrings("Q18820", parseTopic("  Q18820 ", "en").?.qid);
    try tt.expectEqualStrings("fur", parseTopic("fur: Example ", "en").?.lang);
    try tt.expectEqualStrings("Example", parseTopic("fur: Example ", "en").?.title);
    // not an id, not a language prefix: a title
    try tt.expectEqualStrings("q18820", parseTopic("q18820", "en").?.title);
    try tt.expectEqualStrings("Q12a", parseTopic("Q12a", "en").?.title);
    try tt.expectEqualStrings("Q", parseTopic("Q", "en").?.title);
    try tt.expectEqualStrings("PL:Sukiennice", parseTopic("PL:Sukiennice", "en").?.title);
    try tt.expectEqualStrings("Wawel: the hill", parseTopic("Wawel: the hill", "en").?.title);
    try tt.expectEqualStrings("en", parseTopic("Wawel: the hill", "en").?.lang);
    try tt.expect(parseTopic("", "en") == null);
    try tt.expect(parseTopic("   ", "en") == null);
    try tt.expect(parseTopic("pl:  ", "en") == null);
}

test "guide_for_krakow_gives_see_and_do_the_districts_and_the_credit" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .body = fx_extract },
        .{ .op = "wikivoyage.allpages", .body = fx_allpages },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow" }));
    try tt.expectEqualStrings("Kraków", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("en", jv.str(jv.get(v, "lang")).?);
    try tt.expectEqualStrings("https://en.wikivoyage.org/wiki/Krak%C3%B3w", jv.str(jv.get(v, "url")).?);
    const secs = jv.arr(jv.get(v, "sections")).?;
    try tt.expectEqual(@as(usize, 2), secs.len);
    try tt.expectEqualStrings("see", jv.str(jv.get(secs[0], "key")).?);
    try tt.expectEqualStrings("See", jv.str(jv.get(secs[0], "heading")).?);
    const see = jv.str(jv.get(secs[0], "text")).?;
    try tt.expect(has(see, "\nExample Castle on the hill."));
    try tt.expect(!has(see, "\n1 "));
    try tt.expectEqualStrings("do", jv.str(jv.get(secs[1], "key")).?);
    try tt.expect(has(jv.str(jv.get(secs[1], "text")).?, "=== Events ===\nExample sentence about a festival"));
    const districts = jv.arr(jv.get(v, "districts")).?;
    try tt.expectEqual(@as(usize, 5), districts.len);
    try tt.expectEqualStrings("East", jv.str(districts[0]).?);
    try tt.expectEqualStrings("Old Town", jv.str(districts[2]).?);
    try tt.expectEqualStrings("Listings are in the district articles: ask again with district.", jv.str(jv.get(v, "note")).?);
    try tt.expect(jv.get(v, "cut") == null);
    try tt.expect(jv.get(v, "missing") == null);
    try tt.expect(jv.get(v, "available") == null);
    try tt.expectEqualStrings("Source: Wikivoyage, \"Kraków\" (https://en.wikivoyage.org/wiki/Krak%C3%B3w), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).", jv.str(jv.get(v, "source")).?);
    // the three requests, as section 3.2 gives them
    try tt.expectEqual(@as(usize, 3), fx.canned.calls.items.len);
    try tt.expectEqualStrings("GET wikivoyage.en /w/api.php?action=opensearch&search=Krakow&limit=5&namespace=0&redirects=resolve&format=json", fx.call(0));
    try tt.expectEqualStrings("GET wikivoyage.en /w/api.php?action=query&prop=extracts&titles=Krak%C3%B3w&explaintext=1&exsectionformat=wiki&redirects=1&format=json&formatversion=2", fx.call(1));
    try tt.expectEqualStrings("GET wikivoyage.en /w/api.php?action=query&list=allpages&apprefix=Krak%C3%B3w%2F&apnamespace=0&aplimit=50&apfilterredir=nonredirects&format=json&formatversion=2", fx.call(2));
}

test "guide_with_lang_pl_asks_en_langlinks_of_the_exact_title_then_reads_pl" {
    var fx: Fx = undefined;
    // no opensearch rule: a search would fail the test
    fx.init(&.{
        .{ .op = "wikivoyage.langlinks", .has = "wikivoyage.en ", .body = fx_langlinks },
        .{ .op = "wikivoyage.extract", .has = "wikivoyage.pl ", .body = pl_extract },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .lang = "pl" }));
    try tt.expectEqualStrings("Kraków", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("pl", jv.str(jv.get(v, "lang")).?);
    try tt.expectEqualStrings("https://pl.wikivoyage.org/wiki/Krak%C3%B3w", jv.str(jv.get(v, "url")).?);
    const secs = jv.arr(jv.get(v, "sections")).?;
    try tt.expectEqual(@as(usize, 2), secs.len);
    try tt.expectEqualStrings("Atrakcje", jv.str(jv.get(secs[0], "heading")).?);
    try tt.expectEqualStrings("Przykładowy Zamek na wzgórzu. Przykładowe zdanie o komnatach.", jv.str(jv.get(secs[0], "text")).?);
    try tt.expectEqualStrings("Rozrywka", jv.str(jv.get(secs[1], "heading")).?);
    // its districts are a section, not district articles: no list, no note
    try tt.expect(jv.get(v, "districts") == null);
    try tt.expect(jv.get(v, "note") == null);
    try tt.expect(has(jv.str(jv.get(v, "source")).?, "(https://pl.wikivoyage.org/wiki/Krak%C3%B3w)"));
    try tt.expectEqual(@as(usize, 2), fx.canned.calls.items.len);
    try tt.expectEqualStrings("GET wikivoyage.en /w/api.php?action=query&prop=langlinks&titles=Krakow&lllang=pl&redirects=1&format=json&formatversion=2", fx.call(0));
    try tt.expect(std.mem.startsWith(u8, fx.call(1), "GET wikivoyage.pl /w/api.php?action=query&prop=extracts&titles=Krak%C3%B3w&"));
    // the trip-planner's sections for day trips
    const trips = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .lang = "pl", .sections = &.{ "do", "go_next" } }));
    const two = jv.arr(jv.get(trips, "sections")).?;
    try tt.expectEqual(@as(usize, 2), two.len);
    try tt.expectEqualStrings("W okolicy", jv.str(jv.get(two[1], "heading")).?);
    try tt.expect(jv.get(trips, "missing") == null);
}

test "guide_with_lang_pl_finds_a_polish_name_on_pl_not_another_place_on_en" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const body = try extractBody(arena.allocator(), "Neapol", "Przykładowe zdanie.\n\n== Atrakcje ==\nPrzykładowe zdanie o zatoce.\n\n== Rozrywka ==\nPrzykładowe zdanie o pizzy.");
    var fx: Fx = undefined;
    fx.init(&.{
        // en's fuzzy search gives Nepal for Neapol, and Nepal has a pl langlink
        .{ .op = "wikivoyage.langlinks", .has = "titles=Nepal&", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"pageid\":9,\"ns\":0,\"title\":\"Nepal\",\"langlinks\":[{\"lang\":\"pl\",\"title\":\"Nepal\"}]}]}}" },
        .{ .op = "wikivoyage.langlinks", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"ns\":0,\"title\":\"Neapol\",\"missing\":true}]}}" },
        .{ .op = "wikivoyage.opensearch", .has = "wikivoyage.en ", .body = "[\"Neapol\",[\"Nepal\"],[\"\"],[\"https://en.wikivoyage.org/wiki/Nepal\"]]" },
        .{ .op = "wikivoyage.opensearch", .has = "wikivoyage.pl ", .body = "[\"Neapol\",[\"Neapol\"],[\"\"],[\"https://pl.wikivoyage.org/wiki/Neapol\"]]" },
        .{ .op = "wikivoyage.extract", .has = "wikivoyage.pl ", .body = body },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Neapol", .lang = "pl" }));
    try tt.expectEqualStrings("Neapol", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("Atrakcje", jv.str(jv.at(v, &.{ "sections", "0", "heading" })).?);
    try tt.expect(jv.get(v, "note") == null);
    try tt.expectEqual(@as(usize, 3), fx.canned.calls.items.len);
    try tt.expect(has(fx.call(0), "wikivoyage.en /w/api.php?action=query&prop=langlinks&titles=Neapol&"));
    try tt.expect(std.mem.startsWith(u8, fx.call(1), "GET wikivoyage.pl /w/api.php?action=opensearch&search=Neapol&"));
    try tt.expect(has(fx.call(2), "wikivoyage.pl /w/api.php?action=query&prop=extracts&titles=Neapol&"));
    for (fx.canned.calls.items) |c| {
        try tt.expect(!has(c, "titles=Nepal"));
        try tt.expect(!has(c, "wikivoyage.en /w/api.php?action=opensearch"));
    }
}

test "guide_searches_the_language_itself_when_en_has_no_langlink" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.langlinks", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"pageid\":7,\"ns\":0,\"title\":\"Example\"}]}}" },
        .{ .op = "wikivoyage.opensearch", .has = "wikivoyage.pl ", .body = "[\"Example\",[\"Przykładowo\"],[\"\"],[\"\"]]" },
        .{ .op = "wikivoyage.extract", .has = "wikivoyage.pl ", .body = pl_extract },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example", .lang = "pl", .sections = &.{"see"} }));
    try tt.expect(has(fx.call(0), "wikivoyage.en /w/api.php?action=query&prop=langlinks&titles=Example&lllang=pl&"));
    try tt.expect(std.mem.startsWith(u8, fx.call(1), "GET wikivoyage.pl /w/api.php?action=opensearch&search=Example&"));
    try tt.expect(has(fx.call(2), "&titles=Przyk%C5%82adowo&"));
    // the search found a title with nothing of the place asked in it
    try tt.expectEqualStrings(closest_note, jv.str(jv.get(v, "note")).?);
    // nothing on either: the failure names the language
    var none: Fx = undefined;
    none.init(&.{
        .{ .op = "wikivoyage.langlinks", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"ns\":0,\"title\":\"Example\",\"missing\":true}]}}" },
        .{ .op = "wikivoyage.opensearch", .has = "wikivoyage.pl ", .body = "[\"Example\",[],[],[]]" },
    });
    defer none.deinit();
    try tt.expectEqualStrings("Wikivoyage (pl) has no article for Example.", try none.failure(runGuide(&none.e, none.alloc(), .{ .place = " Example ", .lang = "pl" })));
    try tt.expectEqual(@as(usize, 2), none.canned.calls.items.len);
    // a place with a character titles can't have is only searched
    var odd: Fx = undefined;
    odd.init(&.{
        .{ .op = "wikivoyage.opensearch", .has = "wikivoyage.pl ", .body = "[\"Example\",[],[],[]]" },
    });
    defer odd.deinit();
    try tt.expectEqualStrings("Wikivoyage (pl) has no article for Example|Other.", try odd.failure(runGuide(&odd.e, odd.alloc(), .{ .place = "Example|Other", .lang = "pl" })));
    try tt.expectEqual(@as(usize, 1), odd.canned.calls.items.len);
}

test "guide_says_when_the_search_found_an_article_with_another_name" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const body = try extractBody(arena.allocator(), "Rymättylä", "Example lead.\n\n== See ==\nExample sentence about the islands.\n\n== Do ==\nExample sentence about the boats.");
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .has = "search=Rzym&", .body = "[\"Rzym\",[\"Rymättylä\"],[\"\"],[\"https://en.wikivoyage.org/wiki/Rym%C3%A4ttyl%C3%A4\"]]" },
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .has = "titles=Rym", .body = body },
        .{ .op = "wikivoyage.extract", .body = fx_extract },
        .{ .op = "wikivoyage.allpages", .body = fx_allpages },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Rzym" }));
    try tt.expectEqualStrings("Rymättylä", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings(closest_note, jv.str(jv.get(v, "note")).?);
    // with the districts note, both
    const both = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Cracow" }));
    try tt.expectEqualStrings(closest_note ++ " " ++ district_note, jv.str(jv.get(both, "note")).?);
    // a title that holds the place, accents and case aside, is no surprise
    const same = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "KRAKOW" }));
    try tt.expectEqualStrings(district_note, jv.str(jv.get(same, "note")).?);
}

test "guide_with_a_district_reads_that_article_and_lists_no_districts" {
    var fx: Fx = undefined;
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const body = try extractBody(arena.allocator(), "Kraków/Old Town", "Example lead.\n\n== See ==\nIndividual listings can be found in nothing here\n5 Example Hall. Example sentence about it.\n\n== Do ==\nExample sentence about a walk.");
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .body = body },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .district = "Old Town" }));
    try tt.expectEqualStrings("Kraków/Old Town", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("https://en.wikivoyage.org/wiki/Krak%C3%B3w%2FOld_Town", jv.str(jv.get(v, "url")).?);
    try tt.expectEqualStrings("Source: Wikivoyage, \"Kraków/Old Town\" (https://en.wikivoyage.org/wiki/Krak%C3%B3w%2FOld_Town), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).", jv.str(jv.get(v, "source")).?);
    try tt.expect(jv.get(v, "districts") == null);
    try tt.expect(jv.get(v, "note") == null);
    try tt.expect(has(jv.str(jv.at(v, &.{ "sections", "0", "text" })).?, "\nExample Hall."));
    try tt.expectEqual(@as(usize, 2), fx.canned.calls.items.len);
    try tt.expect(has(fx.call(1), "&titles=Krak%C3%B3w%2FOld%20Town&"));
    // the district may name its city already
    _ = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .district = "Kraków/Old Town" }));
    try tt.expect(has(fx.call(3), "&titles=Krak%C3%B3w%2FOld%20Town&"));
}

test "guide_lists_missing_sections_and_what_the_article_has" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .body = fx_extract },
        .{ .op = "wikivoyage.allpages", .body = fx_allpages },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .sections = &.{ "eat", "sleep", "Nightlife" } }));
    const secs = jv.arr(jv.get(v, "sections")).?;
    try tt.expectEqual(@as(usize, 1), secs.len);
    try tt.expectEqualStrings("Example Bistro, a made-up place to eat. Example sentence about its soup.", jv.str(jv.get(secs[0], "text")).?);
    const missing = jv.arr(jv.get(v, "missing")).?;
    try tt.expectEqual(@as(usize, 2), missing.len);
    try tt.expectEqualStrings("sleep", jv.str(missing[0]).?);
    try tt.expectEqualStrings("Nightlife", jv.str(missing[1]).?);
    const available = jv.arr(jv.get(v, "available")).?;
    try tt.expectEqual(@as(usize, 7), available.len);
    try tt.expectEqualStrings("Understand", jv.str(available[0]).?);
    try tt.expectEqualStrings("Go next", jv.str(available[6]).?);
    // nothing found at all is still an answer, not an error
    const none = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow", .sections = &.{"sleep"} }));
    try tt.expect(jv.get(none, "sections") == null);
    try tt.expectEqual(@as(usize, 1), jv.arr(jv.get(none, "missing")).?.len);
}

test "guide_shares_max_chars_and_cuts_at_sentence_ends" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const see = try sentences(a, "castle", 160); // about 6000 bytes
    const do = try sentences(a, "walks", 80); // about 3000 bytes
    const body = try extractBody(a, "Example City", try std.fmt.allocPrint(a, "== See ==\n{s}\n\n== Do ==\n{s}\n", .{ see, do }));
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = "[\"Example City\",[\"Example City\"],[\"\"],[\"\"]]" },
        .{ .op = "wikivoyage.extract", .body = body },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .max_chars = 1000 }));
    try tt.expectEqual(true, jv.boolean(jv.get(v, "cut")).?);
    const secs = jv.arr(jv.get(v, "sections")).?;
    try tt.expectEqual(@as(usize, 2), secs.len);
    const t0 = jv.str(jv.get(secs[0], "text")).?;
    const t1 = jv.str(jv.get(secs[1], "text")).?;
    // in proportion (6 to 3), do's share is below 500: it gets 500, and
    // see what is left, 500 too; together within max_chars
    try tt.expect(t0.len <= 500 and t0.len > 400);
    try tt.expect(t1.len <= 500 and t1.len > 400);
    try tt.expect(std.mem.endsWith(u8, t0, ".") and std.mem.endsWith(u8, t1, "."));
    try tt.expect(std.mem.startsWith(u8, see, t0));
    // the default 6000 holds it all but cuts it too
    const all = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City" }));
    var total: usize = 0;
    for (jv.arr(jv.get(all, "sections")).?) |s| total += jv.str(jv.get(s, "text")).?.len;
    try tt.expect(total <= 6000 and total > 5800);
    // 10000 holds both whole
    const whole = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .max_chars = 10000 }));
    try tt.expect(jv.get(whole, "cut") == null);
    try tt.expectEqualStrings(see, jv.str(jv.at(whole, &.{ "sections", "0", "text" })).?);
}

test "guide_answers_fit_a_small_max_output" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // short lines: every line break is two bytes in JSON
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "== See ==\n");
    for (0..300) |i| try text.print(a, "{d} Example sight {d}.\n", .{ i % 100, i });
    try text.appendSlice(a, "== Do ==\n");
    for (0..300) |i| try text.print(a, "Example walk {d}.\n\n", .{i});
    const body = try extractBody(a, "Example City", text.items);
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = "[\"Example City\",[\"Example City\"],[\"\"],[\"\"]]" },
        .{ .op = "wikivoyage.extract", .body = body },
    });
    defer fx.deinit();
    fx.cfg.max_output = 2000;
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .max_chars = 10000 }));
    try tt.expectEqual(true, jv.boolean(jv.get(v, "cut")).?);
    // the texts were cut again for their escapes: both stay, none dropped
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(v, "sections")).?.len);
    try tt.expect(jv.get(v, "more") == null);
    // with room for both, both stay
    fx.cfg.max_output = 4000;
    const both = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .max_chars = 10000 }));
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(both, "sections")).?.len);
    // the largest answer of the default config stays under it too
    fx.cfg.max_output = 12000;
    _ = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .max_chars = 10000, .sections = &.{ "see", "do", "eat", "drink", "sleep", "buy", "get_in", "get_around", "understand", "stay_safe", "go_next" } }));

    // texts that take twice their length in JSON: cutting them for the
    // escapes would leave nothing, so the last section is dropped and
    // counted in more
    const quotes = try repeat(a, "\"", 4000);
    const quoted = try extractBody(a, "Example City", try std.fmt.allocPrint(a, "== See ==\n{s}\n== Do ==\n{s}\n", .{ quotes, quotes }));
    var q: Fx = undefined;
    q.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = "[\"Example City\",[\"Example City\"],[\"\"],[\"\"]]" },
        .{ .op = "wikivoyage.extract", .body = quoted },
    });
    defer q.deinit();
    q.cfg.max_output = 2000;
    const dropped = try q.answer(runGuide(&q.e, q.alloc(), .{ .place = "Example City", .max_chars = 10000 }));
    const left = jv.arr(jv.get(dropped, "sections")).?;
    try tt.expectEqual(@as(usize, 1), left.len);
    try tt.expectEqualStrings("See", jv.str(jv.get(left[0], "heading")).?);
    try tt.expectEqual(@as(f64, 1), jv.num(jv.get(dropped, "more")).?);
    try tt.expectEqual(true, jv.boolean(jv.get(dropped, "cut")).?);
}

test "guide_answers_for_a_page_with_thousands_of_long_headings_and_districts" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "Individual listings can be found in Example City's district articles\n");
    // one heading of 100 KB, then 5000 of about 100 bytes
    try text.print(a, "== {s} ==\nExample sentence.\n", .{try repeat(a, "Long ", 20000)});
    for (0..5000) |i| try text.print(a, "== Example heading {d} {s} ==\nExample sentence {d}.\n", .{ i, try repeat(a, "word ", 16), i });
    const body = try extractBody(a, "Example City", text.items);
    var pages: std.ArrayList(u8) = .empty;
    try pages.appendSlice(a, "{\"batchcomplete\":true,\"query\":{\"allpages\":[");
    for (0..50) |i| try pages.print(a, "{s}{{\"ns\":0,\"title\":\"Example City/District {d} {s}\"}}", .{ if (i > 0) "," else "", i, try repeat(a, "x", 250) });
    try pages.appendSlice(a, "]}}");
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = "[\"Example City\",[\"Example City\"],[\"\"],[\"\"]]" },
        .{ .op = "wikivoyage.extract", .body = body },
        .{ .op = "wikivoyage.allpages", .body = pages.items },
    });
    defer fx.deinit();
    const words = std.mem.trimEnd(u8, try repeat(a, "word ", 16), " ");
    const seventh = try std.fmt.allocPrint(a, "Example heading 7 {s}", .{words});
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Example City", .sections = &.{ "see", seventh } }));
    const available = jv.arr(jv.get(v, "available")).?;
    try tt.expectEqual(@as(usize, max_available), available.len);
    for (available) |h| try tt.expect(jv.str(h).?.len <= max_name);
    try tt.expect(std.mem.startsWith(u8, jv.str(available[0]).?, "Long Long"));
    try tt.expectEqualStrings(try std.fmt.allocPrint(a, "Example heading 0 {s}", .{words}), jv.str(available[1]).?);
    const districts = jv.arr(jv.get(v, "districts")).?;
    try tt.expectEqual(@as(usize, max_districts), districts.len);
    for (districts) |d| try tt.expect(jv.str(d).?.len <= max_name);
    try tt.expectEqualStrings("Example sentence 7.", jv.str(jv.at(v, &.{ "sections", "0", "text" })).?);
    try tt.expectEqualStrings("see", jv.str(jv.at(v, &.{ "missing", "0" })).?);
}

test "guide_goes_on_without_districts_when_their_list_fails" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .body = fx_extract },
        .{ .op = "wikivoyage.allpages", .body = "<html>busy</html>", .status = 503, .content_type = "text/html" },
    });
    defer fx.deinit();
    const v = try fx.answer(runGuide(&fx.e, fx.alloc(), .{ .place = "Krakow" }));
    try tt.expect(jv.get(v, "districts") == null);
    try tt.expectEqualStrings(district_note, jv.str(jv.get(v, "note")).?);
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(v, "sections")).?.len);
    // no district articles at all: no note either
    var empty: Fx = undefined;
    empty.init(&.{
        .{ .op = "wikivoyage.opensearch", .body = fx_opensearch },
        .{ .op = "wikivoyage.extract", .body = fx_extract },
        .{ .op = "wikivoyage.allpages", .body = "{\"batchcomplete\":true,\"query\":{\"allpages\":[{\"title\":\"Krakówek\"}]}}" },
    });
    defer empty.deinit();
    const none = try empty.answer(runGuide(&empty.e, empty.alloc(), .{ .place = "Krakow" }));
    try tt.expect(jv.get(none, "districts") == null);
    try tt.expect(jv.get(none, "note") == null);
}

test "guide_refuses_bad_input_before_asking_anything" {
    var fx: Fx = undefined;
    fx.init(&.{});
    defer fx.deinit();
    const a = fx.alloc();
    try tt.expectEqualStrings("guide: lang is a language code such as en or pl.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .lang = "EN" })));
    try tt.expectEqualStrings("guide: lang is a language code such as en or pl.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .lang = "e" })));
    try tt.expectEqualStrings("guide: lang is a language code such as en or pl.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .lang = "x.y" })));
    // da.wikivoyage.org redirects to the incubator; xx has no host
    try tt.expectEqualStrings("guide: Wikivoyage has no edition in da; try en.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .lang = "da" })));
    try tt.expectEqualStrings("guide: Wikivoyage has no edition in xx; try en.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .lang = "xx" })));
    try tt.expectEqualStrings("guide: max_chars is a whole number from 1000 to 10000.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .max_chars = 999 })));
    try tt.expectEqualStrings("guide: max_chars is a whole number from 1000 to 10000.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .max_chars = 10001 })));
    try tt.expectEqualStrings("guide needs place.", try fx.failure(runGuide(&fx.e, a, .{ .place = "  " })));
    try tt.expectEqualStrings("guide: district can't have any of # < > [ ] | { }.", try fx.failure(runGuide(&fx.e, a, .{ .place = "Krakow", .district = "Old Town|Vienna" })));
    try tt.expectEqual(@as(usize, 0), fx.canned.calls.items.len);
}

test "guide_names_what_the_service_answered" {
    const cases = [_]struct { rules: []const fetch.Canned.Rule, why: []const u8 }{
        .{ .rules = &.{.{ .op = "wikivoyage.opensearch", .body = "[\"Nowhere\",[],[],[]]" }}, .why = "Wikivoyage (en) has no article for Nowhere." },
        .{ .rules = &.{ .{ .op = "wikivoyage.opensearch", .body = fx_opensearch }, .{ .op = "wikivoyage.extract", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"ns\":0,\"title\":\"Kraków\",\"missing\":true}]}}" } }, .why = "No article Kraków." },
        .{ .rules = &.{ .{ .op = "wikivoyage.opensearch", .body = fx_opensearch }, .{ .op = "wikivoyage.extract", .body = "{\"batchcomplete\":true,\"query\":{\"pages\":[{\"title\":\"Kraków\",\"invalidreason\":\"x\",\"invalid\":true}]}}" } }, .why = "No article Kraków." },
        .{ .rules = &.{ .{ .op = "wikivoyage.opensearch", .body = fx_opensearch }, .{ .op = "wikivoyage.extract", .body = "{\"batchcomplete\":true}" } }, .why = "No article Kraków." },
        .{ .rules = &.{.{ .op = "wikivoyage.opensearch", .body = "{\"error\":{\"code\":\"maxlag\",\"info\":\"Waiting for <db host>: 0.271276 seconds lagged.\",\"lag\":0.271276,\"type\":\"db\"},\"servedby\":\"mw-api\"}" }}, .why = "Wikivoyage answered with an error: Waiting for <db host>: 0.271276 seconds lagged." },
        .{ .rules = &.{ .{ .op = "wikivoyage.opensearch", .body = fx_opensearch }, .{ .op = "wikivoyage.extract", .body = "{\"error\":{\"code\":\"internal_api_error\",\"info\":\"Something\\nwent   wrong\"}}" } }, .why = "Wikivoyage answered with an error: Something went wrong." },
        .{ .rules = &.{.{ .op = "wikivoyage.opensearch", .body = "{\"error\":{\"code\":\"x\"}}" }}, .why = "Wikivoyage answered with an error: x." },
        .{ .rules = &.{.{ .op = "wikivoyage.opensearch", .body = "busy", .status = 503, .content_type = "text/plain" }}, .why = "Wikivoyage answered HTTP 503." },
        .{ .rules = &.{.{ .op = "wikivoyage.opensearch", .body = "<html>", .content_type = "text/html" }}, .why = "Wikivoyage's answer wasn't JSON." },
        .{ .rules = &.{}, .why = "no canned answer for GET wikivoyage.en /w/api.php?action=opensearch&search=Nowhere&limit=5&namespace=0&redirects=resolve&format=json" },
    };
    for (cases) |c| {
        var fx: Fx = undefined;
        fx.init(c.rules);
        defer fx.deinit();
        try tt.expectEqualStrings(c.why, try fx.failure(runGuide(&fx.e, fx.alloc(), .{ .place = if (c.rules.len == 2) "Krakow" else "Nowhere" })));
    }
}

test "about_a_wikidata_id_finds_the_article_by_its_sitelink" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikidata.sitelinks", .body = fx_sitelinks },
        .{ .op = "wikipedia.summary", .has = "wikipedia.en ", .body = fx_summary },
    });
    defer fx.deinit();
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q18820" }));
    try tt.expectEqualStrings("Wawel Castle", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("Castle in Kraków, Poland", jv.str(jv.get(v, "description")).?);
    try tt.expect(std.mem.startsWith(u8, jv.str(jv.get(v, "extract")).?, "Example Castle is a made-up building"));
    try tt.expectEqual(@as(f64, 50.05389), jv.num(jv.get(v, "lat")).?);
    try tt.expectEqual(@as(f64, 19.93472), jv.num(jv.get(v, "lon")).?);
    try tt.expectEqualStrings("Q18820", jv.str(jv.get(v, "wikidata")).?);
    try tt.expectEqualStrings("https://en.wikipedia.org/wiki/Wawel_Castle", jv.str(jv.get(v, "url")).?);
    try tt.expect(jv.get(v, "note") == null);
    try tt.expectEqualStrings("Source: Wikipedia, \"Wawel Castle\" (https://en.wikipedia.org/wiki/Wawel_Castle), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).", jv.str(jv.get(v, "source")).?);
    try tt.expectEqualStrings("GET wikidata /w/api.php?action=wbgetentities&ids=Q18820&props=sitelinks&sitefilter=enwiki&format=json&formatversion=2", fx.call(0));
    try tt.expectEqualStrings("GET wikipedia.en /api/rest_v1/page/summary/Wawel_Castle", fx.call(1));
    // the answer's keys in the order of section 3.2
    const want = [_][]const u8{ "title", "description", "extract", "lat", "lon", "wikidata", "url", "source" };
    const keys = v.object.keys();
    try tt.expectEqual(want.len, keys.len);
    for (want, keys) |w, k| try tt.expectEqualStrings(w, k);
}

test "about_a_wikidata_id_in_polish_reads_the_plwiki_title" {
    const pl_summary =
        \\{"type":"standard","title":"Zamek Królewski na Wawelu","wikibase_item":"Q18820","titles":{"canonical":"Zamek_Królewski_na_Wawelu","normalized":"Zamek Królewski na Wawelu"},"lang":"pl","description":"zamek w Krakowie","coordinates":{"lat":50.054583,"lon":19.937222},"extract":"Przykładowy Zamek to zmyślona budowla do testów planmcp. Przykładowe zdanie o dziedzińcu."}
    ;
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikidata.sitelinks", .body = fx_sitelinks },
        .{ .op = "wikipedia.summary", .has = "wikipedia.pl ", .body = pl_summary },
    });
    defer fx.deinit();
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q18820", .lang = "pl" }));
    try tt.expectEqualStrings("Zamek Królewski na Wawelu", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("https://pl.wikipedia.org/wiki/Zamek_Kr%C3%B3lewski_na_Wawelu", jv.str(jv.get(v, "url")).?);
    try tt.expectEqualStrings("Source: Wikipedia, \"Zamek Królewski na Wawelu\" (https://pl.wikipedia.org/wiki/Zamek_Kr%C3%B3lewski_na_Wawelu), shortened. Text under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).", jv.str(jv.get(v, "source")).?);
    try tt.expectEqual(@as(f64, 50.05458), jv.num(jv.get(v, "lat")).?);
    try tt.expectEqualStrings("GET wikidata /w/api.php?action=wbgetentities&ids=Q18820&props=sitelinks&sitefilter=plwiki%7Cenwiki&format=json&formatversion=2", fx.call(0));
    try tt.expectEqualStrings("GET wikipedia.pl /api/rest_v1/page/summary/Zamek_Kr%C3%B3lewski_na_Wawelu", fx.call(1));
}

test "about_falls_back_to_enwiki_and_says_when_there_is_none" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikidata.sitelinks", .has = "ids=Q18820", .body = fx_sitelinks },
        .{ .op = "wikidata.sitelinks", .has = "ids=Q1&", .body = "{\"entities\":{\"Q1\":{\"type\":\"item\",\"id\":\"Q1\",\"sitelinks\":{}}},\"success\":1}" },
        .{ .op = "wikidata.sitelinks", .has = "ids=Q2&", .body = "{\"entities\":{\"Q2\":{\"id\":\"Q2\",\"missing\":\"\"}},\"success\":1}" },
        .{ .op = "wikidata.sitelinks", .has = "ids=Q3&", .body = "{\"entities\":{\"Q30\":{\"id\":\"Q30\",\"sitelinks\":{\"enwiki\":{\"title\":\"Example Item\"}}}},\"success\":1}" },
        .{ .op = "wikidata.sitelinks", .has = "ids=Q4&", .body = "{\"error\":{\"code\":\"no-such-entity\",\"info\":\"Could not find an entity with the ID \\\"Q4\\\".\"}}" },
        .{ .op = "wikipedia.summary", .has = "wikipedia.en ", .body = fx_summary },
    });
    defer fx.deinit();
    // de has no article: en's, and the answer is about en's
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q18820", .lang = "de" }));
    try tt.expectEqualStrings("https://en.wikipedia.org/wiki/Wawel_Castle", jv.str(jv.get(v, "url")).?);
    try tt.expect(has(fx.call(0), "&sitefilter=dewiki%7Cenwiki&"));
    try tt.expectEqualStrings("GET wikipedia.en /api/rest_v1/page/summary/Wawel_Castle", fx.call(1));
    try tt.expectEqualStrings("Wikidata item Q1 has no Wikipedia article in pl or en.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q1", .lang = "pl" })));
    try tt.expectEqualStrings("Wikidata item Q2 has no Wikipedia article in en.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q2" })));
    // a merged item answers under another id
    _ = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q3" }));
    try tt.expectEqualStrings("GET wikipedia.en /api/rest_v1/page/summary/Example_Item", fx.call(fx.canned.calls.items.len - 1));
    try tt.expectEqualStrings("Wikidata answered with an error: Could not find an entity with the ID \"Q4\".", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Q4" })));
}

test "about_with_a_language_prefix_reads_that_wikipedia" {
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikipedia.summary", .body = "{\"type\":\"standard\",\"title\":\"Sukiennice\",\"extract\":\"Przykładowe Sukiennice to zmyślona hala.\"}" },
    });
    defer fx.deinit();
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "pl:Sukiennice" }));
    try tt.expectEqualStrings("https://pl.wikipedia.org/wiki/Sukiennice", jv.str(jv.get(v, "url")).?);
    try tt.expect(jv.get(v, "lat") == null);
    try tt.expect(jv.get(v, "wikidata") == null);
    try tt.expectEqualStrings("GET wikipedia.pl /api/rest_v1/page/summary/Sukiennice", fx.call(0));
    // a title: spaces as _, every other byte but unreserved encoded, / too
    _ = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "AC/DC (band) Kraków", .lang = "en" }));
    try tt.expectEqualStrings("GET wikipedia.en /api/rest_v1/page/summary/AC%2FDC_%28band%29_Krak%C3%B3w", fx.call(1));
}

test "about_answers_404_and_disambiguation_sentences" {
    const nf = fetch.parseFixture(fx_summary_404);
    var fx: Fx = undefined;
    fx.init(&.{
        .{ .op = "wikipedia.summary", .has = "/Nowhere_Castle", .body = nf.body, .status = nf.status },
        .{ .op = "wikipedia.summary", .has = "/Mercury", .body = fx_disambiguation },
        .{ .op = "wikipedia.summary", .has = "/Busy", .body = "busy", .status = 503, .content_type = "text/plain" },
        .{ .op = "wikipedia.summary", .has = "/Html", .body = "<html>", .content_type = "text/html" },
        .{ .op = "wikipedia.summary", .has = "wikipedia.xq ", .body = "<html><a href=\"https://incubator.wikimedia.org/\">The document has moved.</a></html>", .status = 302, .content_type = "text/html" },
    });
    defer fx.deinit();
    try tt.expectEqual(@as(u16, 404), nf.status);
    try tt.expectEqualStrings("No Wikipedia article called Nowhere Castle in en.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Nowhere Castle" })));
    try tt.expectEqualStrings("No Wikipedia article called Nowhere Castle in pl.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "pl:Nowhere Castle" })));
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Mercury" }));
    try tt.expectEqualStrings("Several articles have this name; give a more exact title.", jv.str(jv.get(v, "note")).?);
    try tt.expect(jv.get(v, "extract") == null);
    try tt.expectEqualStrings("Mercury", jv.str(jv.get(v, "title")).?);
    try tt.expectEqualStrings("https://en.wikipedia.org/wiki/Mercury", jv.str(jv.get(v, "url")).?);
    try tt.expectEqualStrings("Wikipedia answered HTTP 503.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Busy" })));
    try tt.expectEqualStrings("Wikipedia's answer wasn't JSON.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Html" })));
    // a language with no open edition answers with a redirect
    try tt.expectEqualStrings("Wikipedia has no edition in xq.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "xq:Example" })));
}

test "about_cuts_a_long_extract_at_a_sentence_end" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try sentences(a, "castle", 100);
    const S = struct { type: []const u8 = "standard", title: []const u8, description: []const u8, extract: []const u8 };
    const body = try out.json(a, S{ .title = "Example Castle", .description = try std.fmt.allocPrint(a, "A made-up castle\nwith a long description {s}", .{try repeat(a, "x", 400)}), .extract = long });
    var fx: Fx = undefined;
    fx.init(&.{.{ .op = "wikipedia.summary", .body = body }});
    defer fx.deinit();
    const v = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Example Castle" }));
    const x = jv.str(jv.get(v, "extract")).?;
    try tt.expect(x.len <= 1200 and x.len > 1100);
    try tt.expect(std.mem.endsWith(u8, x, "."));
    try tt.expect(std.mem.startsWith(u8, long, x));
    const d = jv.str(jv.get(v, "description")).?;
    try tt.expect(d.len <= 300);
    try tt.expect(std.mem.startsWith(u8, d, "A made-up castle with"));
    // a small max_output cuts the extract further
    fx.cfg.max_output = 900;
    const small = try fx.answer(runAbout(&fx.e, fx.alloc(), .{ .topic = "Example Castle" }));
    try tt.expect(std.mem.endsWith(u8, jv.str(jv.get(small, "extract")).?, "."));
}

test "about_refuses_bad_input_before_asking_anything" {
    var fx: Fx = undefined;
    fx.init(&.{});
    defer fx.deinit();
    try tt.expectEqualStrings("about: lang is a language code such as en or pl.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "Wawel Castle", .lang = "english" })));
    try tt.expectEqualStrings("about needs topic.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = " " })));
    try tt.expectEqualStrings("about needs topic.", try fx.failure(runAbout(&fx.e, fx.alloc(), .{ .topic = "pl:" })));
    try tt.expectEqual(@as(usize, 0), fx.canned.calls.items.len);
}
