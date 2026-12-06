//! sights and services: Overpass queries around a point or in a town,
//! reading their elements into items (nearest first, one item for each
//! thing the map has twice), and whether each is open at a time (hours.zig
//! with the place's public holidays).
const std = @import("std");
const Allocator = std.mem.Allocator;
const env = @import("env.zig");
const fetch = @import("fetch.zig");
const jv = @import("jv.zig");
const out = @import("out.zig");
const geo = @import("geo.zig");
const when = @import("when.zig");
const tz = @import("tz.zig");
const geocode = @import("geocode.zig");
const hours = @import("hours.zig");
const holidays = @import("holidays.zig");
const Env = env.Env;
const Error = env.Error;
const Result = env.Result;

pub const SightKind = enum { attraction, museum, gallery, viewpoint, castle, monument, church, park, zoo, theatre, cinema, venue, nightlife, market, playground, swimming, food };
pub const ServiceKind = enum { pharmacy, townhall, government_office, registry_office, tax_office, post_office, police, courthouse, embassy, hospital, doctors, supermarket, marketplace, bank, atm };
pub const Area = union(enum) { around: struct { p: geo.Point, radius: u32 }, town: u64 }; // town: area id; around is asked as the box around it

/// What sights asks for when no kinds are given.
pub const default_sights = [_]SightKind{ .attraction, .museum, .gallery, .viewpoint, .castle, .monument, .park, .zoo };

/// An Overpass area id is this plus the relation's id.
pub const area_base: u64 = 3600000000;

/// OSM allows 255 characters in a value, about 1020 bytes of UTF-8; a
/// longer opening_hours is left out of the item (still evaluated), and so
/// is a longer website, phone, address part and the like (capped).
pub const max_hours = 1020;
/// Names and local names are cut to this many bytes.
pub const max_name = 120;

const long_hours_note = "The opening hours are too long to show here; see the map.";
const no_hours_why = "No opening hours are tagged.";
const unreadable_why = "planmcp couldn't read these hours: check them before going.";

// ---- queries ----

/// Each sight kind's filters (section 3.2): the lines without `nwr(A)`
/// and `;`.
fn sightFilters(k: SightKind) []const []const u8 {
    return switch (k) {
        .attraction => &.{"[tourism=attraction][name]"},
        .museum => &.{"[tourism=museum][name]"},
        .gallery => &.{"[tourism=gallery][name]"},
        .viewpoint => &.{"[tourism=viewpoint][name]"},
        .zoo => &.{"[tourism~\"^(zoo|aquarium|theme_park)$\"][name]"},
        .castle => &.{"[historic~\"^(castle|palace|fortification|city_gate|citywalls|tower|manor)$\"][name]"},
        .monument => &.{ "[historic~\"^(monument|ruins|archaeological_site|church|monastery)$\"][name]", "[historic][name][wikidata][historic!~\"^(tomb|wayside_shrine|wayside_cross|boundary_stone|milestone)$\"]" },
        .church => &.{"[amenity=place_of_worship][name][wikidata]"},
        .park => &.{"[leisure~\"^(park|garden)$\"][name]"},
        .theatre => &.{"[amenity=theatre][name]"},
        .cinema => &.{"[amenity=cinema][name]"},
        .venue => &.{"[amenity~\"^(arts_centre|concert_hall|music_venue|events_venue|exhibition_centre)$\"][name]"},
        .nightlife => &.{"[amenity=nightclub][name]"},
        .market => &.{"[amenity=marketplace][name]"},
        .playground => &.{"[leisure=playground]"},
        .swimming => &.{"[leisure~\"^(swimming_pool|water_park)$\"][name][access!~\"^(private|customers)$\"]"},
        .food => &.{"[amenity~\"^(restaurant|cafe)$\"][name]"},
    };
}

/// Each service kind's filters (section 3.2), as sightFilters.
fn serviceFilters(k: ServiceKind) []const []const u8 {
    return switch (k) {
        .pharmacy => &.{ "[amenity=pharmacy]", "[healthcare=pharmacy]" },
        .townhall => &.{"[amenity=townhall]"},
        .government_office => &.{"[office=government]"},
        .registry_office => &.{"[office=government][government=register_office]"},
        .tax_office => &.{"[office=government][government=tax]"},
        .post_office => &.{"[amenity=post_office]"},
        .police => &.{"[amenity=police]"},
        .courthouse => &.{"[amenity=courthouse]"},
        .embassy => &.{ "[office=diplomatic]", "[amenity=embassy]" },
        .hospital => &.{"[amenity=hospital][name]"},
        .doctors => &.{"[amenity~\"^(clinic|doctors)$\"][name]"},
        .supermarket => &.{"[shop=supermarket]"},
        .marketplace => &.{"[amenity=marketplace]"},
        .bank => &.{"[amenity=bank]"},
        .atm => &.{"[amenity=atm]"},
    };
}

/// The Overpass QL text (pure). `lines` are the kinds' lines of section 3.2.
/// No kinds: the default ones.
pub fn sightsQuery(a: Allocator, kinds: []const SightKind, area: Area) Error![]const u8 {
    var filters: std.ArrayList([]const u8) = .empty;
    for (if (kinds.len > 0) kinds else &default_sights) |k| try addFilters(a, &filters, sightFilters(k));
    return query(a, filters.items, area, "");
}

pub fn servicesQuery(a: Allocator, kinds: []const ServiceKind, area: Area, name: []const u8) Error![]const u8 {
    var filters: std.ArrayList([]const u8) = .empty;
    for (kinds) |k| try addFilters(a, &filters, serviceFilters(k));
    return query(a, filters.items, area, try nameRegex(a, name));
}

/// Each filter once, in the order the kinds gave them.
fn addFilters(a: Allocator, list: *std.ArrayList([]const u8), filters: []const []const u8) Error!void {
    for (filters) |f| {
        const seen = for (list.items) |g| {
            if (std.mem.eql(u8, f, g)) break true;
        } else false;
        if (!seen) try list.append(a, f);
    }
}

/// `[out:json][timeout:25];(` the lines `);out center tags;`; a circle is
/// asked as the box around it (boxAround), a town's area is named first
/// (`area(id:N)->.t;`) and the lines use `area.t`. A name regex goes on
/// every line, after its tag filters.
fn query(a: Allocator, filters: []const []const u8, area: Area, name_re: []const u8) Error![]const u8 {
    var q: std.ArrayList(u8) = .empty;
    try q.appendSlice(a, "[out:json][timeout:25];");
    const where = switch (area) {
        .around => |r| try boxAround(a, r.p, r.radius),
        .town => |id| blk: {
            try q.print(a, "area(id:{d})->.t;", .{id});
            break :blk "area.t";
        },
    };
    try q.append(a, '(');
    for (filters) |f| {
        try q.print(a, "nwr({s}){s}", .{ where, f });
        if (name_re.len > 0) try q.print(a, "[name~\"{s}\",i]", .{name_re});
        try q.append(a, ';');
    }
    try q.appendSlice(a, ");out center tags;");
    return q.items;
}

/// "S,W,N,E" of the square around the circle: on the mirrors `around` was
/// 7 to 30 times slower and timed out with a name regex or a wide radius
/// in a city; entries() drops what lies beyond 1.2 x radius.
fn boxAround(a: Allocator, p: geo.Point, radius: u32) Error![]const u8 {
    const dlat = @as(f64, @floatFromInt(radius)) / 111320.0;
    const dlon = @min(dlat / @max(@cos(p.lat * std.math.pi / 180.0), 0.01), 180.0);
    return std.fmt.allocPrint(a, "{d:.5},{d:.5},{d:.5},{d:.5}", .{
        geo.round5(@max(p.lat - dlat, -90.0)),
        geo.round5(@max(p.lon - dlon, -180.0)),
        geo.round5(@min(p.lat + dlat, 90.0)),
        geo.round5(@min(p.lon + dlon, 180.0)),
    });
}

/// The lower-case forms of an ASCII letter with accented forms, as an
/// alternation (section 3.2 services); null for the other letters.
fn accented(ch: u8) ?[]const u8 {
    return switch (ch) {
        'a' => "(a|ą|á|à|â|ä|ã|å|ā|ă)",
        'c' => "(c|ć|č|ç|ĉ|ċ)",
        'd' => "(d|ď|đ)",
        'e' => "(e|ę|é|è|ê|ë|ě|ē|ĕ|ė)",
        'g' => "(g|ğ|ĝ|ġ|ģ)",
        'h' => "(h|ĥ|ħ)",
        'i' => "(i|í|ì|î|ï|ĩ|ī|ĭ|į|ı)",
        'j' => "(j|ĵ)",
        'k' => "(k|ķ)",
        'l' => "(l|ł|ĺ|ļ|ľ|ŀ)",
        'n' => "(n|ń|ñ|ň|ņ)",
        'o' => "(o|ó|ò|ô|ö|õ|ø|ō|ŏ|ő)",
        'r' => "(r|ř|ŕ|ŗ)",
        's' => "(s|ś|š|ș|ß|ş|ŝ)",
        't' => "(t|ť|ț|ţ|ŧ)",
        'u' => "(u|ú|ù|û|ü|ů|ũ|ū|ŭ|ű|ų)",
        'w' => "(w|ŵ)",
        'y' => "(y|ý|ÿ|ŷ)",
        'z' => "(z|ź|ż|ž)",
        else => null,
    };
}

/// Never writes a backslash: ASCII bytes other than letters, digits,
/// space and `-` become `.` (section 3.2 services). Letters with accented
/// forms become alternations, so "urzad" finds "Urząd"; words (split at
/// spaces) are joined by `.*`. "" when the name has no words.
pub fn nameRegex(a: Allocator, name: []const u8) Error![]const u8 {
    var re: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    var first = true;
    while (words.next()) |w| {
        if (!first) try re.appendSlice(a, ".*");
        first = false;
        for (w) |ch| {
            if (ch >= 0x80) {
                // a byte of a UTF-8 letter: as it is (`,i` folds its case)
                try re.append(a, ch);
            } else if (std.ascii.isAlphabetic(ch)) {
                const lower = std.ascii.toLower(ch);
                if (accented(lower)) |alt| try re.appendSlice(a, alt) else try re.append(a, lower);
            } else if (std.ascii.isDigit(ch) or ch == '-') {
                try re.append(a, ch);
            } else try re.append(a, '.');
        }
    }
    return re.items;
}

// ---- items ----

/// Section 3.2 sights item (+ phone), ?T = null fields.
pub const Item = struct {
    name: ?[]const u8 = null,
    local_name: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    m: u32 = 0,
    lat: f64 = 0,
    lon: f64 = 0,
    address: ?[]const u8 = null,
    hours: ?[]const u8 = null,
    hours_checked: ?[]const u8 = null,
    open: ?[]const u8 = null,
    until: ?[]const u8 = null,
    why: ?[]const u8 = null,
    note: ?[]const u8 = null,
    website: ?[]const u8 = null,
    phone: ?[]const u8 = null,
    wikidata: ?[]const u8 = null,
    wikipedia: ?[]const u8 = null,
    fee: ?[]const u8 = null,
    wheelchair: ?[]const u8 = null,
    osm: []const u8 = "",
};

/// An item with what the steps after parsing need.
const Entry = struct {
    item: Item,
    point: geo.Point,
    dist: f64,
    /// The opening_hours value, also when it is too long to show.
    hours: []const u8 = "",
    /// `name` and `name:<language>`, folded (out.fold); "" when untagged.
    name_fold: []const u8 = "",
    lang_fold: []const u8 = "",
    /// How many tags the element has: of two copies, the richer is kept.
    tags: usize = 0,
    /// Merged into another entry.
    gone: bool = false,
};

/// Elements to items (pure): points, distances, the radius limit, merge, sort.
pub fn parseElements(a: Allocator, v: jv.Value, centre: geo.Point, max_m: f64, services: bool, language: []const u8) Error![]Item {
    const list = try entries(a, v, centre, max_m, services, language);
    const items = try a.alloc(Item, list.len);
    for (list, items) |en, *it| it.* = en.item;
    return items;
}

/// parseElements, keeping each item's raw hours and folded names.
fn entries(a: Allocator, v: jv.Value, centre: geo.Point, max_m: f64, services: bool, language: []const u8) Error![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    const elements = jv.arr(jv.get(v, "elements")) orelse return list.items;
    const lang_key = if (language.len > 0) try std.fmt.allocPrint(a, "name:{s}", .{language}) else "";
    for (elements) |el| {
        const en = try entryOf(a, el, centre, services, lang_key) orelse continue;
        if (en.dist <= max_m) try list.append(a, en);
    }
    merge(list.items);
    var kept: std.ArrayList(Entry) = .empty;
    for (list.items) |en| if (!en.gone) try kept.append(a, en);
    std.mem.sort(Entry, kept.items, {}, nearer);
    for (kept.items) |*en| {
        if (en.hours.len > max_hours) en.item.note = long_hours_note;
    }
    return kept.items;
}

fn nearer(_: void, x: Entry, y: Entry) bool {
    return x.dist < y.dist;
}

/// A tag's value; null when missing or "".
fn tag(tags: jv.Value, key: []const u8) ?[]const u8 {
    const s = jv.str(jv.get(tags, key)) orelse return null;
    return if (s.len > 0) s else null;
}

/// One element: its point (`lat`/`lon` for a node, `center` for a way or
/// relation), its distance from the centre and its tags as an item. Null
/// for an element without a point or tags.
fn entryOf(a: Allocator, el: jv.Value, centre: geo.Point, services: bool, lang_key: []const u8) Error!?Entry {
    const typ = jv.str(jv.get(el, "type")) orelse return null;
    if (!std.mem.eql(u8, typ, "node") and !std.mem.eql(u8, typ, "way") and !std.mem.eql(u8, typ, "relation")) return null;
    const id = jv.int(jv.get(el, "id")) orelse return null;
    if (id <= 0) return null;
    const where: ?jv.Value = if (std.mem.eql(u8, typ, "node")) el else jv.get(el, "center");
    const lat = jv.num(jv.get(where, "lat")) orelse return null;
    const lon = jv.num(jv.get(where, "lon")) orelse return null;
    if (!(lat >= -90 and lat <= 90 and lon >= -180 and lon <= 180)) return null;
    const tags = jv.get(el, "tags") orelse return null;
    if (tags != .object) return null;
    const p: geo.Point = .{ .lat = lat, .lon = lon };
    const d = geo.metres(centre, p);

    var en: Entry = .{ .item = .{}, .point = p, .dist = d, .tags = tags.object.count() };
    const it = &en.item;
    it.m = @intFromFloat(@round(@min(d, 4.0e9)));
    it.lat = geo.round5(lat);
    it.lon = geo.round5(lon);
    it.osm = try std.fmt.allocPrint(a, "{s}/{d}", .{ typ, id });

    // the name: `name:<language>` when it has one, with `name` as local_name
    const raw_name = tag(tags, "name");
    const lang_name = if (lang_key.len > 0) tag(tags, lang_key) else null;
    var shown = raw_name;
    var local: ?[]const u8 = null;
    if (lang_name) |ln| {
        if (raw_name) |rn| {
            if (!std.mem.eql(u8, ln, rn)) {
                shown = ln;
                local = rn;
            }
        } else shown = ln;
    }
    if (shown) |s| it.name = out.cut(s, max_name);
    if (local) |s| it.local_name = out.cut(s, max_name);
    if (raw_name) |s| en.name_fold = try out.fold(a, s);
    if (lang_name) |s| en.lang_fold = try out.fold(a, s);

    it.kind = try kindOf(a, tags);
    it.address = try addressOf(a, tags);
    if (tag(tags, "opening_hours")) |h| {
        en.hours = h;
        if (h.len <= max_hours) it.hours = h;
        it.hours_checked = capped(tag(tags, "check_date:opening_hours"));
    }
    it.website = capped(tag(tags, "website") orelse tag(tags, "contact:website"));
    if (services) it.phone = capped(tag(tags, "phone") orelse tag(tags, "contact:phone"));
    it.wikidata = capped(tag(tags, "wikidata"));
    it.wikipedia = capped(tag(tags, "wikipedia"));
    it.fee = capped(tag(tags, "fee"));
    it.wheelchair = capped(tag(tags, "wheelchair"));
    return en;
}

/// OSM values are at most 255 characters (about 1020 bytes); a longer one
/// (a broken mirror) is left out, not cut: a cut address or link is wrong.
fn capped(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len <= max_hours) v else null;
}

/// The first of tourism, historic, leisure and amenity; else an office as
/// "government_office tax" (`office` value, then `government` value);
/// else shop or healthcare. A value of `yes` (historic=yes on an old
/// building) says only the key: a later key's value is taken first, then
/// the key ("historic").
fn kindOf(a: Allocator, tags: jv.Value) Error!?[]const u8 {
    var bare: ?[]const u8 = null;
    for ([_][]const u8{ "tourism", "historic", "leisure", "amenity" }) |k| {
        const v = tag(tags, k) orelse continue;
        if (std.mem.eql(u8, v, "yes")) {
            if (bare == null) bare = k;
            continue;
        }
        return out.cut(v, max_name);
    }
    if (bare) |k| return k;
    if (tag(tags, "office")) |o| {
        const office = if (std.mem.eql(u8, o, "yes")) "office" else try std.fmt.allocPrint(a, "{s}_office", .{o});
        const kind = if (tag(tags, "government")) |g|
            (if (std.mem.eql(u8, g, "yes")) office else try std.fmt.allocPrint(a, "{s} {s}", .{ office, g }))
        else
            office;
        return out.cut(kind, max_name);
    }
    for ([_][]const u8{ "shop", "healthcare" }) |k| {
        const v = tag(tags, k) orelse continue;
        return out.cut(if (std.mem.eql(u8, v, "yes")) k else v, max_name);
    }
    return null;
}

/// `addr:street` (else `addr:place`, the name a house without a street
/// is numbered in) and `addr:housenumber`, then `addr:city`: the parts
/// present (and capped). A house number with neither street nor place
/// is left out: "1, Kraków" says nothing.
fn addressOf(a: Allocator, tags: jv.Value) Error!?[]const u8 {
    var s: std.ArrayList(u8) = .empty;
    if (capped(tag(tags, "addr:street") orelse tag(tags, "addr:place"))) |street| try s.appendSlice(a, street);
    if (capped(tag(tags, "addr:housenumber"))) |n| if (s.items.len > 0) {
        try s.append(a, ' ');
        try s.appendSlice(a, n);
    };
    if (capped(tag(tags, "addr:city"))) |city| {
        if (s.items.len > 0) try s.appendSlice(a, ", ");
        try s.appendSlice(a, city);
    }
    return if (s.items.len > 0) s.items else null;
}

/// Items with the same `wikidata` become one, then items with the same
/// folded name under 100 m apart (unless their wikidata or addresses
/// differ: two ATMs of one chain in a street are two): the one with more
/// tags is kept and its missing fields filled from the other.
fn merge(list: []Entry) void {
    for (list, 0..) |*e, i| {
        const qid = e.item.wikidata orelse continue;
        for (list[0..i]) |*k| {
            if (k.gone) continue;
            const kq = k.item.wikidata orelse continue;
            if (std.mem.eql(u8, kq, qid)) {
                absorb(k, e);
                break;
            }
        }
    }
    for (list, 0..) |*e, i| {
        if (e.gone or e.name_fold.len == 0) continue;
        for (list[0..i]) |*k| {
            if (k.gone or !std.mem.eql(u8, k.name_fold, e.name_fold)) continue;
            if (k.item.wikidata != null and e.item.wikidata != null and !std.mem.eql(u8, k.item.wikidata.?, e.item.wikidata.?)) continue;
            if (k.item.address != null and e.item.address != null and !std.mem.eql(u8, k.item.address.?, e.item.address.?)) continue;
            if (geo.metres(k.point, e.point) >= 100) continue;
            absorb(k, e);
            break;
        }
    }
}

/// `keep` (the earlier entry) takes in `other`: the richer of the two
/// ends in `keep`, the other is marked gone.
fn absorb(keep: *Entry, other: *Entry) void {
    if (other.tags > keep.tags) std.mem.swap(Entry, keep, other);
    other.gone = true;
    const it = &keep.item;
    const o = other.item;
    if (it.name == null) {
        it.name = o.name;
        it.local_name = o.local_name;
        keep.name_fold = other.name_fold;
        keep.lang_fold = other.lang_fold;
    }
    if (keep.hours.len == 0 and other.hours.len > 0) {
        // the hours and the date they were checked go together
        keep.hours = other.hours;
        it.hours = o.hours;
        it.hours_checked = o.hours_checked;
    }
    if (it.kind == null) it.kind = o.kind;
    if (it.address == null) it.address = o.address;
    if (it.website == null) it.website = o.website;
    if (it.phone == null) it.phone = o.phone;
    if (it.wikidata == null) it.wikidata = o.wikidata;
    if (it.wikipedia == null) it.wikipedia = o.wikipedia;
    if (it.fee == null) it.fee = o.fee;
    if (it.wheelchair == null) it.wheelchair = o.wheelchair;
}

/// Overpass answer checks: a runtime error remark is error.Failed. (The
/// live fetcher makes the same check to choose the next endpoint; this
/// one also covers replayed answers.) An answer without `elements` fails
/// too.
pub fn checkAnswer(e: *Env, a: Allocator, v: jv.Value) Error!void {
    if (jv.str(jv.get(v, "remark"))) |remark| {
        if (std.mem.indexOf(u8, remark, "runtime error") != null)
            return e.fail(a, "{s} couldn't finish the search. Try a smaller radius or fewer kinds.", .{fetch.label(.overpass)});
    }
    if (jv.arr(jv.get(v, "elements")) == null) return e.fail(a, "{s}'s answer had no list of places.", .{fetch.label(.overpass)});
}

// ---- names asked for ----

/// The words of `name`, folded; empty when it has none.
fn foldedWords(a: Allocator, name: []const u8) Error![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, name, ' ');
    while (it.next()) |w| try words.append(a, try out.fold(a, w));
    return words.items;
}

/// An ASCII byte other than a letter, digit or `-` in a word asked for
/// matches any one byte, as in the services name regex.
fn wild(ch: u8) bool {
    return ch < 0x80 and !std.ascii.isAlphanumeric(ch) and ch != '-';
}

fn containsLoose(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        const ok = for (needle, 0..) |ch, j| {
            if (!wild(ch) and hay[i + j] != ch) break false;
        } else true;
        if (ok) return true;
    }
    return false;
}

fn hasEvery(name_fold: []const u8, words: []const []const u8) bool {
    if (name_fold.len == 0) return false;
    for (words) |w| if (!containsLoose(name_fold, w)) return false;
    return true;
}

/// The entries whose name (or name:<lang>) has every word of `name`,
/// case (Latin, Cyrillic, Greek) and Latin accents ignored. All of them
/// when `name` has no words.
fn keepNamed(a: Allocator, list: []Entry, name: []const u8) Error![]Entry {
    const words = try foldedWords(a, name);
    if (words.len == 0) return list;
    var kept: std.ArrayList(Entry) = .empty;
    for (list) |en| {
        if (hasEvery(en.name_fold, words) or hasEvery(en.lang_fold, words)) try kept.append(a, en);
    }
    return kept.items;
}

// ---- open at a time ----

/// `at` read at a place.
const AtPlace = struct {
    /// Unix seconds.
    t: i64,
    /// The wall-clock time there (local seconds), to evaluate hours at.
    local: i64,
    /// The instant as answers write it ("2026-12-07T10:00+01:00").
    text: []const u8,
    zone: tz.Zone,
    /// When the zone is unknown (UTC stands for it).
    note: ?[]const u8 = null,
};

/// `spec` at a place whose zone is `tz_name` ("" when not known): an
/// unknown zone is UTC, with the note of section 6.
fn atPlace(a: Allocator, spec: when.Spec, tz_name: []const u8, now: i64) Error!AtPlace {
    const z = when.zoneOf(tz_name);
    const t = when.resolve(spec, z.zone, now);
    var r: AtPlace = .{ .t = t, .local = z.zone.toLocal(t), .text = try when.fmtLocal(a, z.zone, t), .zone = z.zone };
    if (!z.known) r.note = if (tz_name.len > 0)
        try std.fmt.allocPrint(a, "Times are in UTC: the place's time zone ({s}) is unknown to planmcp.", .{out.cut(tz_name, 64)})
    else
        "Times are in UTC: the place's time zone is unknown to planmcp.";
    return r;
}

/// The public holidays from the day before `at`'s day (a night that
/// passes midnight) to 14 days after it (hours.loadHolidays), with the
/// region when the table has regional days then; null when the country
/// is unknown or Nager.Date failed (holidays are then unknown).
fn holidayTable(e: *Env, a: Allocator, country: []const u8, centre: geo.Point, day0: i64, used: *Used) Error!?holidays.Table {
    if (country.len != 2) return null;
    var table = hours.loadHolidays(e, a, country, "", day0, day0 + 14) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => return null,
    };
    used.nager = true;
    if (holidays.regionalIn(table.list, table.first_day, day0 + 14)) {
        const region = geocode.regionAt(e, a, centre) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => null,
        };
        if (region) |r| {
            table.region = r;
            used.nominatim = true;
        }
    }
    return table;
}

/// Fills each entry's open, until, why and note at `w`.
fn judgeAll(a: Allocator, list: []Entry, w: AtPlace, base: hours.Ctx) Error!void {
    for (list) |*en| {
        const it = &en.item;
        if (en.hours.len == 0) {
            it.open = "unknown";
            it.why = no_hours_why;
            continue;
        }
        var ctx = base;
        ctx.point = en.point;
        const r: anyerror!hours.Judged = hours.judge(a, en.hours, w.local, w.zone, ctx);
        const j = r catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            it.open = "unknown";
            it.why = unreadable_why;
            continue;
        };
        it.open = j.open;
        it.until = j.until;
        it.why = j.why;
        // a state that holds past 7 days has no until (section 3.2)
        if (j.until) |u| {
            if (when.parseInstant(u)) |t| {
                if (t - w.t > 7 * 86400) it.until = null;
            }
        }
        if (j.note) |n| it.note = if (it.note) |old| try std.fmt.allocPrint(a, "{s} {s}", .{ old, n }) else n;
    }
}

fn keepOpen(a: Allocator, list: []Entry) Error![]Entry {
    var kept: std.ArrayList(Entry) = .empty;
    for (list) |en| {
        if (en.item.open) |o| if (std.mem.eql(u8, o, "open")) try kept.append(a, en);
    }
    return kept.items;
}

// ---- the tools ----

/// The sources an answer used besides Overpass.
const Used = struct { transitous: bool = false, nominatim: bool = false, nager: bool = false };

fn sourceOf(a: Allocator, used: Used) Error![]const u8 {
    return out.sources(a, &.{
        if (used.transitous) out.src_transitous else "",
        out.src_overpass,
        if (used.nominatim) out.src_nominatim else "",
        if (used.nager) out.src_nager else "",
    });
}

const Near = struct { name: ?[]const u8 = null, lat: f64, lon: f64 };
const Town = struct { name: []const u8, osm: []const u8 };

const Answer = struct {
    near: ?Near = null,
    town: ?Town = null,
    radius: ?u32 = null,
    at: ?[]const u8 = null,
    places: []const Item,
    more: ?u32 = null,
    note: ?[]const u8 = null,
    source: []const u8,
};

/// One search, after the place is resolved.
const Ask = struct {
    query: []const u8,
    centre: geo.Point,
    max_m: f64,
    services: bool,
    /// The resolved place's zone and country ("" when it didn't say).
    tz: []const u8 = "",
    country: []const u8 = "",
    name: []const u8 = "",
    at: ?when.Spec = null,
    open_only: bool = false,
    limit: u8,
    /// "within 1000 m" or "in Kraków", for the notes.
    where: []const u8,
};

const Found = struct {
    places: []const Item,
    more: ?u32 = null,
    at: ?[]const u8 = null,
    note: ?[]const u8 = null,
    /// Nothing at all in the area, before the name.
    none: bool = false,
};

/// Section 3.2 sights steps 2 to 5 (services the same): fetch, parse,
/// the name, the hours at `at`, open_only, the limit. Without open_only
/// only the items shown are evaluated.
fn find(e: *Env, a: Allocator, ask: Ask, used: *Used) Error!Found {
    const v = try e.getJson(a, .{
        .source = .overpass,
        .op = "interpreter",
        .method = .POST,
        .path = "",
        .body = try std.fmt.allocPrint(a, "data={s}", .{try out.encode(a, ask.query)}),
        .region_hint = .{ .lat = ask.centre.lat, .lon = ask.centre.lon },
    });
    try checkAnswer(e, a, v);
    var list = try entries(a, v, ask.centre, ask.max_m, ask.services, e.cfg.language);
    var notes: std.ArrayList([]const u8) = .empty;
    var r: Found = .{ .places = &.{} };

    if (list.len == 0) {
        r.none = true;
        try notes.append(a, try std.fmt.allocPrint(a, "Nothing found {s}.", .{ask.where}));
    } else {
        list = try keepNamed(a, list, ask.name);
        if (list.len == 0) try notes.append(a, try std.fmt.allocPrint(a, "Nothing named \"{s}\" found {s}.", .{ out.cut(std.mem.trim(u8, ask.name, " "), 100), ask.where }));
    }
    // a town-wide query can give thousands: evaluate only those shown
    if (!ask.open_only and list.len > ask.limit) {
        r.more = @intCast(list.len - ask.limit);
        list = list[0..ask.limit];
    }

    if (ask.at != null and list.len > 0) {
        const spec = ask.at.?;
        var zone_name = ask.tz;
        var country = ask.country;
        if (zone_name.len == 0 or country.len == 0) {
            const info = try geocode.pointInfo(e, a, ask.centre);
            used.transitous = true;
            if (zone_name.len == 0) zone_name = info.tz;
            if (country.len == 0) country = info.country;
        }
        const w = try atPlace(a, spec, zone_name, e.now());
        r.at = w.text;
        if (w.note) |n| try notes.append(a, n);
        var table = try holidayTable(e, a, country, ask.centre, @divFloor(w.local, 86400), used);
        const ctx: hours.Ctx = if (table) |*t| .{ .holiday = &holidays.ctxFn, .holiday_ctx = t, .zone = w.zone } else .{ .zone = w.zone };
        try judgeAll(a, list, w, ctx);
        if (ask.open_only) {
            list = try keepOpen(a, list);
            if (list.len == 0) try notes.append(a, "None of the places found is open then.");
        }
    }

    if (list.len > ask.limit) {
        r.more = @intCast(list.len - ask.limit);
        list = list[0..ask.limit];
    }
    const items = try a.alloc(Item, list.len);
    for (list, items) |en, *it| it.* = en.item;
    r.places = items;
    if (notes.items.len > 0) r.note = try std.mem.join(a, " ", notes.items);
    return r;
}

fn answer(e: *Env, a: Allocator, ans: Answer) Error!Result {
    const text = out.fit(a, ans, "places", e.cfg.max_output) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooBig => return e.fail(a, "The answer would be too long; ask for less.", .{}),
    };
    return .{ .text = text };
}

/// "attraction, museum, ..." for the sentence about an unknown kind.
fn kindList(comptime K: type) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (@typeInfo(K).@"enum".field_names, 0..) |n, i| s = s ++ (if (i == 0) "" else ", ") ++ n;
        return s;
    }
}

/// The kinds asked for, each once; error.Failed with the sentence for a
/// word that isn't one.
fn readKinds(comptime K: type, e: *Env, a: Allocator, tool: []const u8, words: []const []const u8) Error![]const K {
    var kinds: std.ArrayList(K) = .empty;
    for (words) |w| {
        const k = std.meta.stringToEnum(K, w) orelse return e.fail(a, "{s}: \"{s}\" is not a kind. Kinds: {s}.", .{ tool, out.cut(w, 60), comptime kindList(K) });
        if (std.mem.indexOfScalar(K, kinds.items, k) == null) try kinds.append(a, k);
    }
    return kinds.items;
}

/// `at` as given; null when not given. open_only needs it.
fn readAt(e: *Env, a: Allocator, tool: []const u8, text: []const u8, open_only: bool) Error!?when.Spec {
    if (std.mem.trim(u8, text, " ").len == 0) {
        if (open_only) return e.fail(a, "{s}: open_only needs at.", .{tool});
        return null;
    }
    return when.parseTime(text) orelse return e.fail(a, "{s}: at is a time such as 2026-12-07T10:00, 10:00 or now.", .{tool});
}

fn nearOf(p: geocode.Place) Near {
    return .{ .name = if (p.name.len > 0) out.cut(p.name, max_name) else null, .lat = geo.round5(p.lat), .lon = geo.round5(p.lon) };
}

/// radius and limit are i64 so that any whole number reaches the range
/// check and its sentence (a u8 would fail in env.input with "a value of
/// the wrong kind").
pub const SightsIn = struct { near: []const u8, radius: i64 = 1000, kinds: []const []const u8 = &.{}, name: []const u8 = "", at: []const u8 = "", open_only: bool = false, limit: i64 = 15 };

pub fn runSights(e: *Env, a: Allocator, in: SightsIn) Error!Result {
    if (in.radius < 100 or in.radius > 5000) return e.fail(a, "sights: radius is a whole number from 100 to 5000.", .{});
    if (in.limit < 1 or in.limit > 30) return e.fail(a, "sights: limit is a whole number from 1 to 30.", .{});
    const radius: u32 = @intCast(in.radius);
    const kinds = try readKinds(SightKind, e, a, "sights", in.kinds);
    const spec = try readAt(e, a, "sights", in.at, in.open_only);
    if (std.mem.trim(u8, in.near, " ").len == 0) return e.fail(a, "sights needs near.", .{});

    var used: Used = .{ .nominatim = geo.parsePoint(in.near) == null };
    const place = try geocode.resolve(e, a, in.near, .any, .{});
    const centre: geo.Point = .{ .lat = place.lat, .lon = place.lon };
    const found = try find(e, a, .{
        .query = try sightsQuery(a, kinds, .{ .around = .{ .p = centre, .radius = radius } }),
        .centre = centre,
        .max_m = 1.2 * @as(f64, @floatFromInt(radius)),
        .services = false,
        .tz = place.tz,
        .country = place.country,
        .name = in.name,
        .at = spec,
        .open_only = in.open_only,
        .limit = @intCast(in.limit),
        .where = try std.fmt.allocPrint(a, "within {d} m", .{radius}),
    }, &used);
    return answer(e, a, .{
        .near = nearOf(place),
        .radius = radius,
        .at = found.at,
        .places = found.places,
        .more = found.more,
        .note = found.note,
        .source = try sourceOf(a, used),
    });
}

/// radius and limit are i64 as in SightsIn.
pub const ServicesIn = struct { kinds: []const []const u8, near: []const u8 = "", town: []const u8 = "", radius: i64 = 2000, name: []const u8 = "", at: []const u8 = "", open_only: bool = false, limit: i64 = 10 };

pub fn runServices(e: *Env, a: Allocator, in: ServicesIn) Error!Result {
    if (in.kinds.len == 0) return e.fail(a, "services needs kinds.", .{});
    const kinds = try readKinds(ServiceKind, e, a, "services", in.kinds);
    const has_near = std.mem.trim(u8, in.near, " ").len > 0;
    const has_town = std.mem.trim(u8, in.town, " ").len > 0;
    if (!has_near and !has_town) return e.fail(a, "services needs near or town.", .{});
    if (has_near and has_town) return e.fail(a, "services takes near or town, not both.", .{});
    if (in.radius < 100 or in.radius > 10000) return e.fail(a, "services: radius is a whole number from 100 to 10000.", .{});
    if (in.limit < 1 or in.limit > 20) return e.fail(a, "services: limit is a whole number from 1 to 20.", .{});
    const spec = try readAt(e, a, "services", in.at, in.open_only);

    const radius: u32 = @intCast(in.radius);
    var used: Used = .{};
    var ans: Answer = .{ .places = &.{}, .source = "" };
    var ask: Ask = .{ .query = "", .centre = undefined, .max_m = 0, .services = true, .name = in.name, .at = spec, .open_only = in.open_only, .limit = @intCast(in.limit), .where = "" };
    var found: Found = undefined;
    if (has_near) {
        used.nominatim = geo.parsePoint(in.near) == null;
        const place = try geocode.resolve(e, a, in.near, .any, .{});
        ask.centre = .{ .lat = place.lat, .lon = place.lon };
        ask.query = try servicesQuery(a, kinds, .{ .around = .{ .p = ask.centre, .radius = radius } }, in.name);
        ask.max_m = 1.2 * @as(f64, @floatFromInt(radius));
        ask.tz = place.tz;
        ask.country = place.country;
        ask.where = try std.fmt.allocPrint(a, "within {d} m", .{radius});
        ans.near = nearOf(place);
        ans.radius = radius;
        found = try find(e, a, ask, &used);
    } else {
        const t = try townArea(e, a, std.mem.trim(u8, in.town, " "));
        used.nominatim = true;
        ask.centre = t.point;
        ask.query = try servicesQuery(a, kinds, t.area, in.name);
        ask.max_m = t.max_m;
        ask.country = t.country;
        ask.where = try std.fmt.allocPrint(a, "in {s}", .{t.name});
        ans.town = .{ .name = t.name, .osm = t.osm };
        const first: ?Found = find(e, a, ask, &used) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => if (t.area == .town) null else return error.Failed,
        };
        // a mirror without the town's area answers nothing or fails (VK's
        // area dispatcher timed out): once more over the box around its point
        if ((first == null or first.?.none) and t.area == .town and timeLeft(e, 10)) {
            ask.query = try servicesQuery(a, kinds, .{ .around = .{ .p = t.point, .radius = 5000 } }, in.name);
            ask.max_m = 6000;
            found = try find(e, a, ask, &used);
        } else found = first orelse return error.Failed;
    }
    ans.at = found.at;
    ans.places = found.places;
    ans.more = found.more;
    ans.note = found.note;
    ans.source = try sourceOf(a, used);
    return answer(e, a, ans);
}

/// Whether the call has `s` seconds left before its deadline (always, when
/// it has none).
fn timeLeft(e: *Env, s: i64) bool {
    const d = e.deadline_ns orelse return true;
    return d - std.Io.Clock.awake.now(e.io).nanoseconds >= @as(i128, s) * std.time.ns_per_s;
}

/// A town for services: its name, OSM id and point, and the area to ask
/// in (a relation's area, else 5000 m around its point).
const TownArea = struct { name: []const u8, osm: []const u8, point: geo.Point, area: Area, max_m: f64, country: []const u8 = "" };

/// Nominatim search with `featureType=city`, limit 1 (section 3.2 services).
fn townArea(e: *Env, a: Allocator, text: []const u8) Error!TownArea {
    if (geo.isStopId(text)) return e.fail(a, "{s} is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check).", .{text});
    if (geo.parsePoint(text) != null) return e.fail(a, "services: town is a town's name, as Kraków; give lat,lon as near.", .{});
    const path = try std.fmt.allocPrint(a, "/search?q={s}&format=jsonv2&addressdetails=1&namedetails=1&limit=1&accept-language={s}&featureType=city", .{ try out.encode(a, text), try out.encode(a, e.cfg.language) });
    const v = try e.getJson(a, .{ .source = .nominatim, .op = "search", .path = path });
    return try parseTown(a, v, text) orelse return e.fail(a, "No town found for \"{s}\".", .{text});
}

/// Nominatim's first result as a TownArea (pure); null when there is
/// none. Its lat and lon are JSON strings.
fn parseTown(a: Allocator, v: jv.Value, asked: []const u8) Error!?TownArea {
    const r = jv.at(v, &.{"0"}) orelse return null;
    const typ = jv.str(jv.get(r, "osm_type")) orelse return null;
    const id = jv.int(jv.get(r, "osm_id")) orelse return null;
    if (id <= 0) return null;
    const lat = numberIn(jv.get(r, "lat")) orelse return null;
    const lon = numberIn(jv.get(r, "lon")) orelse return null;
    if (!(lat >= -90 and lat <= 90 and lon >= -180 and lon <= 180)) return null;
    const p: geo.Point = .{ .lat = lat, .lon = lon };
    const name = jv.str(jv.get(r, "name")) orelse "";
    var t: TownArea = .{
        .name = out.cut(if (name.len > 0) name else asked, max_name),
        .osm = try std.fmt.allocPrint(a, "{s}/{d}", .{ typ, id }),
        .point = p,
        .area = .{ .around = .{ .p = p, .radius = 5000 } },
        .max_m = 6000,
    };
    if (std.mem.eql(u8, typ, "relation")) {
        t.area = .{ .town = area_base + @as(u64, @intCast(id)) };
        t.max_m = std.math.inf(f64);
    }
    if (jv.str(jv.at(r, &.{ "address", "country_code" }))) |cc| {
        if (cc.len == 2) t.country = try std.ascii.allocUpperString(a, cc);
    }
    return t;
}

/// A JSON number, or a number in a JSON string (Nominatim's lat and lon);
/// null for anything else, nan and inf included.
fn numberIn(v: ?jv.Value) ?f64 {
    const n = jv.num(v) orelse std.fmt.parseFloat(f64, jv.str(v) orelse return null) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

// ---- tests ----

const tt = std.testing;
const config = @import("config.zig");

const fx_sights = @embedFile("testdata/overpass.interpreter.json");
const fx_pharmacy = @embedFile("testdata/overpass.interpreter.pharmacy.json");
const fx_offices = @embedFile("testdata/overpass.interpreter.offices.json");
const fx_remark = @embedFile("testdata/overpass.interpreter.remark.json");
const fx_city = @embedFile("testdata/nominatim.search.city.json");
const fx_reverse = @embedFile("testdata/transitous.reverse.json");
const fx_nager = @embedFile("testdata/nager.holidays.json");
const fx_nager_2027 = @embedFile("testdata/nager.holidays.2027.json");

/// 2026-12-07T07:30:00+01:00, a Monday.
const test_now: i64 = 1796625000;
const wawel: geo.Point = .{ .lat = 50.0540, .lon = 19.9354 };

/// Whether geocode, hours and holidays are built: step 2 of the spec's
/// order of work builds them beside this module, and until then their
/// stubs fail. The tests of whole calls that need them skip till then.
fn othersBuilt(a: Allocator) bool {
    _ = geocode.sameName(a, "a", "a") catch return false;
    var bad: hours.Bad = undefined;
    _ = hours.parse(a, "24/7", &bad) catch return false;
    _ = holidays.parse(a, jv.parse(a, "[]").?) catch return false;
    return true;
}

/// No value in `v` is "" or [] (fields that would be empty are left out).
fn noEmpty(v: jv.Value) bool {
    return switch (v) {
        .string => |s| s.len > 0,
        .array => |l| l.items.len > 0 and for (l.items) |x| {
            if (!noEmpty(x)) break false;
        } else true,
        .object => |o| for (o.values()) |x| {
            if (!noEmpty(x)) break false;
        } else true,
        else => true,
    };
}

fn find1(items: []const Item, osm: []const u8) ?Item {
    for (items) |it| if (std.mem.eql(u8, it.osm, osm)) return it;
    return null;
}

fn countQid(items: []const Item, qid: []const u8) usize {
    var n: usize = 0;
    for (items) |it| {
        if (it.wikidata) |q| {
            if (std.mem.eql(u8, q, qid)) n += 1;
        }
    }
    return n;
}

test "the_sights_query_has_each_kinds_lines_in_the_box_around_the_point" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const area: Area = .{ .around = .{ .p = wawel, .radius = 1000 } };
    // 1000 m is 0.00898 degrees of latitude and, at 50.054 N, 0.01399 of longitude
    try tt.expectEqualStrings(
        "[out:json][timeout:25];(" ++
            "nwr(50.04502,19.92141,50.06298,19.94939)[historic~\"^(castle|palace|fortification|city_gate|citywalls|tower|manor)$\"][name];" ++
            "nwr(50.04502,19.92141,50.06298,19.94939)[leisure=playground];" ++
            "nwr(50.04502,19.92141,50.06298,19.94939)[leisure~\"^(swimming_pool|water_park)$\"][name][access!~\"^(private|customers)$\"];" ++
            "nwr(50.04502,19.92141,50.06298,19.94939)[amenity~\"^(restaurant|cafe)$\"][name];" ++
            ");out center tags;",
        try sightsQuery(a, &.{ .castle, .playground, .swimming, .food, .castle }, area),
    );
    // never `around`: on the mirrors it timed out at 2500 m in a city
    try tt.expect(std.mem.indexOf(u8, try sightsQuery(a, &.{}, .{ .around = .{ .p = wawel, .radius = 5000 } }), "around") == null);
    // no kinds: the eight default ones, monument with its two lines
    const q = try sightsQuery(a, &.{}, area);
    try tt.expect(std.mem.startsWith(u8, q, "[out:json][timeout:25];("));
    try tt.expect(std.mem.endsWith(u8, q, ");out center tags;"));
    try tt.expectEqual(@as(usize, 9), std.mem.count(u8, q, "nwr("));
    try tt.expect(std.mem.indexOf(u8, q, "[tourism=attraction][name];") != null);
    try tt.expect(std.mem.indexOf(u8, q, "[historic][name][wikidata][historic!~\"^(tomb|wayside_shrine|wayside_cross|boundary_stone|milestone)$\"];") != null);
    try tt.expect(std.mem.indexOf(u8, q, "[tourism~\"^(zoo|aquarium|theme_park)$\"][name];") != null);
    try tt.expect(std.mem.indexOf(u8, q, "place_of_worship") == null);
    try tt.expect(std.mem.indexOf(u8, q, "name~") == null);
    // a town's area; -0 is never written
    try tt.expectEqualStrings(
        "[out:json][timeout:25];area(id:3600449696)->.t;(nwr(area.t)[amenity=place_of_worship][name][wikidata];);out center tags;",
        try sightsQuery(a, &.{.church}, .{ .town = 3600449696 }),
    );
    // the south edge, -0.0000003, is written 0.00000
    try tt.expectEqualStrings(
        "[out:json][timeout:25];(nwr(0.00000,-0.10090,0.00180,-0.09910)[amenity=cinema][name];);out center tags;",
        try sightsQuery(a, &.{.cinema}, .{ .around = .{ .p = .{ .lat = 0.000898, .lon = -0.1 }, .radius = 100 } }),
    );
    // the box stops at the pole and at 180
    const edge = try sightsQuery(a, &.{.cinema}, .{ .around = .{ .p = .{ .lat = 89.999, .lon = 179.999 }, .radius = 5000 } });
    try tt.expect(std.mem.indexOf(u8, edge, "nwr(89.95408,") != null);
    try tt.expect(std.mem.indexOf(u8, edge, ",90.00000,180.00000)[amenity=cinema]") != null);
}

test "the_services_query_puts_the_name_regex_on_every_line" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings(
        "[out:json][timeout:25];area(id:3600449696)->.t;(" ++
            "nwr(area.t)[office=government][government=register_office][name~\"(s|ś|š|ș|ß|ş|ŝ)(t|ť|ț|ţ|ŧ)(a|ą|á|à|â|ä|ã|å|ā|ă)(n|ń|ñ|ň|ņ)(u|ú|ù|û|ü|ů|ũ|ū|ŭ|ű|ų)\",i];" ++
            ");out center tags;",
        try servicesQuery(a, &.{.registry_office}, .{ .town = area_base + 449696 }, "stanu"),
    );
    try tt.expectEqualStrings(
        "[out:json][timeout:25];(" ++
            "nwr(50.04973,19.91991,50.08567,19.97589)[amenity=pharmacy];" ++
            "nwr(50.04973,19.91991,50.08567,19.97589)[healthcare=pharmacy];" ++
            "nwr(50.04973,19.91991,50.08567,19.97589)[office=diplomatic];" ++
            "nwr(50.04973,19.91991,50.08567,19.97589)[amenity=embassy];" ++
            ");out center tags;",
        try servicesQuery(a, &.{ .pharmacy, .embassy, .pharmacy }, .{ .around = .{ .p = .{ .lat = 50.0677, .lon = 19.9479 }, .radius = 2000 } }, ""),
    );
    // near with a name: a box, never `around` (with a name regex the
    // mirrors timed out on around and answered the box in under a second)
    const q = try servicesQuery(a, &.{ .doctors, .hospital, .atm }, .{ .around = .{ .p = wawel, .radius = 500 } }, "św. Łukasza");
    try tt.expect(std.mem.indexOf(u8, q, "around") == null);
    try tt.expectEqual(@as(usize, 3), std.mem.count(u8, q, "nwr(50.04951,19.92840,50.05849,19.94240)["));
    try tt.expectEqual(@as(usize, 3), std.mem.count(u8, q, ",i];"));
    try tt.expect(std.mem.indexOf(u8, q, "[amenity~\"^(clinic|doctors)$\"][name][name~\"ś(w|ŵ).") != null);
    // a name of spaces only is no name
    try tt.expect(std.mem.indexOf(u8, try servicesQuery(a, &.{.bank}, .{ .town = 1 }, "   "), "name~") == null);
}

test "name_regexes_fold_accents_and_never_write_quotes_or_backslashes" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings(
        "(u|ú|ù|û|ü|ů|ũ|ū|ŭ|ű|ų)(r|ř|ŕ|ŗ)(z|ź|ż|ž)(a|ą|á|à|â|ä|ã|å|ā|ă)(d|ď|đ).*(s|ś|š|ș|ß|ş|ŝ)(t|ť|ț|ţ|ŧ)(a|ą|á|à|â|ä|ã|å|ā|ă)(n|ń|ñ|ň|ņ)(u|ú|ù|û|ü|ů|ũ|ū|ŭ|ű|ų)",
        try nameRegex(a, "urzad stanu"),
    );
    const re = try nameRegex(a, "pw. \"a\\b");
    try tt.expectEqualStrings("p(w|ŵ)..*.(a|ą|á|à|â|ä|ã|å|ā|ă).b", re);
    try tt.expect(std.mem.indexOfScalar(u8, re, '"') == null);
    try tt.expect(std.mem.indexOfScalar(u8, re, '\\') == null);
    // upper case is lowered (`,i` folds the rest); UTF-8 letters, digits and - pass
    try tt.expectEqualStrings("(u|ú|ù|û|ü|ů|ũ|ū|ŭ|ű|ų)(r|ř|ŕ|ŗ)(z|ź|ż|ž)ą(d|ď|đ)", try nameRegex(a, "URZąD"));
    try tt.expectEqualStrings("(k|ķ)-2", try nameRegex(a, "K-2"));
    // Hungarian ő: "fovaros" finds "Főváros"
    try tt.expect(std.mem.indexOf(u8, try nameRegex(a, "fovaros"), "(o|ó|ò|ô|ö|õ|ø|ō|ŏ|ő)") != null);
    try tt.expectEqualStrings("......", try nameRegex(a, "[]{}$^"));
    // several spaces are one; none at the ends
    try tt.expectEqualStrings("b.*b", try nameRegex(a, "  b   b "));
    try tt.expectEqualStrings("", try nameRegex(a, ""));
    try tt.expectEqualStrings("", try nameRegex(a, "   "));
    // never a quote or backslash, whatever the bytes
    var all: [128]u8 = undefined;
    for (&all, 0..) |*ch, i| ch.* = @intCast(i);
    const any = try nameRegex(a, &all);
    try tt.expect(std.mem.indexOfAny(u8, any, "\"\\") == null);
    // each accented form folds to its letter (out.fold), so the server's
    // regex and keepNamed agree; ß folds to ss
    var letter: u8 = 'a';
    while (letter <= 'z') : (letter += 1) {
        const alt = accented(letter) orelse continue;
        var forms = std.mem.splitScalar(u8, alt[1 .. alt.len - 1], '|');
        while (forms.next()) |f| {
            const folded = try out.fold(a, f);
            if (std.mem.eql(u8, f, "ß")) try tt.expectEqualStrings("ss", folded) else try tt.expectEqualStrings(&.{letter}, folded);
        }
    }
}

test "elements_become_items_nearest_first_with_duplicates_merged" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = jv.parse(a, fx_sights).?;
    const items = try parseElements(a, v, wawel, 1200, false, "en");
    // 12 elements: the castle twice, and three centres beyond 1200 m
    try tt.expectEqual(@as(usize, 8), items.len);
    var i: usize = 1;
    while (i < items.len) : (i += 1) try tt.expect(items[i - 1].m <= items[i].m);
    for (items) |it| try tt.expect(it.m <= 1200);
    try tt.expectEqualStrings("Mała Baszta", items[0].name.?);
    try tt.expectEqual(@as(u32, 84), items[0].m);
    try tt.expect(find1(items, "way/25113939") == null); // Park Jordana, centre 1.7 km away
    try tt.expect(find1(items, "relation/13562708") == null); // Barbakan, 1.35 km
    try tt.expect(find1(items, "way/39357538") == null); // Florian Gate, 1.28 km

    // the castle's way and relation (same wikidata) are one item: the
    // relation has more tags; the way's hours fill its gap
    try tt.expectEqual(@as(usize, 1), countQid(items, "Q18820"));
    try tt.expect(find1(items, "way/785550415") == null);
    const castle = find1(items, "relation/2270819").?;
    try tt.expectEqualStrings("Wawel Castle", castle.name.?);
    try tt.expectEqualStrings("Zamek Królewski na Wawelu", castle.local_name.?);
    try tt.expectEqualStrings("attraction", castle.kind.?);
    try tt.expectEqualStrings("Tu-Su 09:30-17:00", castle.hours.?);
    try tt.expectEqualStrings("yes", castle.fee.?);
    try tt.expectEqualStrings("https://wawel.krakow.pl/", castle.website.?);
    try tt.expectEqual(@as(u32, 95), castle.m);
    try tt.expectEqual(@as(f64, 50.05441), castle.lat);
    try tt.expectEqual(@as(f64, 19.93656), castle.lon);

    // a node with name:en, the layered hours, address, fee and wheelchair
    const under = find1(items, "node/1332080339").?;
    try tt.expectEqualStrings("Rynek Underground", under.name.?);
    try tt.expectEqualStrings("Rynek Podziemny", under.local_name.?);
    try tt.expectEqualStrings("museum", under.kind.?);
    try tt.expectEqualStrings("Rynek Główny 1, Kraków", under.address.?);
    try tt.expectEqualStrings("Mo-Su 10:00-20:00; Tu 10:00-16:00; Nov-Mar: Mo,We,Th 10:00-19:00; Nov-Mar: Tu 10:00-14:00; Nov-Mar: Fr-Su 10:00-20:00", under.hours.?);
    try tt.expectEqualStrings("yes", under.fee.?);
    try tt.expectEqualStrings("limited", under.wheelchair.?);
    try tt.expectEqualStrings("Q5420576", under.wikidata.?);
    try tt.expectEqualStrings("pl:Podziemia Rynku w Krakowie", under.wikipedia.?);
    try tt.expectEqual(@as(f64, 50.06201), under.lat);
    try tt.expectEqual(@as(f64, 19.93778), under.lon);
    try tt.expectApproxEqAbs(@as(f64, 906), @as(f64, @floatFromInt(under.m)), 3);
    try tt.expect(under.phone == null); // sights have no phone

    // wheelchair as tagged; address with only a city
    const ciolek = find1(items, "node/1516840253").?;
    try tt.expectEqualStrings("yes", ciolek.wheelchair.?);
    try tt.expectEqualStrings("Kraków", ciolek.address.?);
    try tt.expect(ciolek.local_name == null);
    // a way's centre; contact:website when there is no website
    const manggha = find1(items, "way/233371578").?;
    try tt.expectEqualStrings("https://manggha.pl", manggha.website.?);
    try tt.expectEqualStrings("Marii Konopnickiej 26, Kraków", manggha.address.?);
    try tt.expectEqual(@as(f64, 50.05087), manggha.lat);
    // no fee or wheelchair tagged: left out, not "no"
    const planty = find1(items, "way/1221128266").?;
    try tt.expectEqualStrings("Planty Park in Kraków", planty.name.?);
    try tt.expectEqualStrings("Planty", planty.local_name.?);
    try tt.expectEqualStrings("park", planty.kind.?);
    try tt.expect(planty.fee == null and planty.wheelchair == null and planty.hours == null);
    try tt.expectEqualStrings("memorial", find1(items, "node/273492033").?.kind.?);
    // a quoted note as hours is passed on as it is
    try tt.expect(std.mem.startsWith(u8, find1(items, "node/3587471633").?.hours.?, "\"W zależności"));

    // on the wire: no "" and no [] anywhere
    const json = try out.json(a, items);
    try tt.expect(noEmpty(jv.parse(a, json).?));
    try tt.expect(std.mem.indexOf(u8, json, "\"m\":84,") != null);

    // a wider limit lets Barbakan and Florian Gate in, not Park Jordana
    const wide = try parseElements(a, v, wawel, 1500, false, "en");
    try tt.expectEqual(@as(usize, 10), wide.len);
    try tt.expectEqualStrings("Barbican", find1(wide, "relation/13562708").?.name.?);
    try tt.expect(find1(wide, "way/25113939") == null);
    // in Polish, names are the map's own and there is no local_name
    const pl = try parseElements(a, v, wawel, 1200, false, "pl");
    try tt.expectEqualStrings("Rynek Podziemny", find1(pl, "node/1332080339").?.name.?);
    try tt.expect(find1(pl, "node/1332080339").?.local_name == null);
    try tt.expectEqualStrings("Planty", find1(pl, "way/1221128266").?.name.?);
}

test "an_opening_hours_value_over_1020_bytes_is_left_out_with_a_note" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [1021]u8 = @splat('x');
    const text = try std.fmt.allocPrint(a,
        \\{{"elements":[
        \\{{"type":"node","id":1,"lat":50.054,"lon":19.9354,"tags":{{"name":"Long","tourism":"museum","opening_hours":"{s}","check_date:opening_hours":"2026-01-01"}}}},
        \\{{"type":"node","id":2,"lat":50.055,"lon":19.9354,"tags":{{"name":"Just fits","tourism":"museum","opening_hours":"{s}"}}}}]}}
    , .{ &long, long[0..1020] });
    const items = try parseElements(a, jv.parse(a, text).?, wawel, 1200, false, "en");
    try tt.expectEqual(@as(usize, 2), items.len);
    try tt.expect(items[0].hours == null);
    try tt.expectEqualStrings(long_hours_note, items[0].note.?);
    try tt.expectEqualStrings("2026-01-01", items[0].hours_checked.?);
    try tt.expectEqual(@as(usize, 1020), items[1].hours.?.len);
    try tt.expect(items[1].note == null);
    // the long value is still there to evaluate
    const list = try entries(a, jv.parse(a, text).?, wawel, 1200, false, "en");
    try tt.expectEqual(@as(usize, 1021), list[0].hours.len);
}

test "a_value_longer_than_osm_allows_is_left_out_and_the_rest_kept" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [2000]u8 = @splat('x');
    const text = try std.fmt.allocPrint(a,
        \\{{"elements":[{{"type":"node","id":1,"lat":50.054,"lon":19.9354,"tags":{{"name":"Apteka","amenity":"pharmacy","website":"https://example.com/{s}","phone":"{s}","wikidata":"Q{s}","addr:street":"{s}","addr:housenumber":"3","addr:city":"Kraków","fee":"no","wheelchair":"{s}","opening_hours":"24/7","check_date:opening_hours":"{s}"}}}}]}}
    , .{ &long, &long, &long, &long, &long, &long });
    const items = try parseElements(a, jv.parse(a, text).?, wawel, 1200, true, "en");
    try tt.expectEqual(@as(usize, 1), items.len);
    const it = items[0];
    // left out, not cut
    try tt.expect(it.website == null and it.phone == null and it.wikidata == null and it.wheelchair == null and it.hours_checked == null);
    // the other fields are kept; the address without its long street, and
    // so without the house number, which says nothing alone
    try tt.expectEqualStrings("Apteka", it.name.?);
    try tt.expectEqualStrings("pharmacy", it.kind.?);
    try tt.expectEqualStrings("Kraków", it.address.?);
    try tt.expectEqualStrings("no", it.fee.?);
    try tt.expectEqualStrings("24/7", it.hours.?);
    try tt.expect(it.note == null);
    try tt.expect((try out.json(a, items)).len < 1000);
}

test "a_bare_yes_kind_and_an_address_by_place_read_as_mapped" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // as on the castle hill (2026-12): old buildings with historic=yes,
    // houses numbered in a place, not a street
    const text =
        \\{"elements":[
        \\{"type":"node","id":1,"lat":50.0541,"lon":19.9354,"tags":{"name":"Example Treasury","historic":"yes","building":"yes","addr:place":"Example Hill","addr:city":"Kraków"}},
        \\{"type":"node","id":2,"lat":50.0542,"lon":19.9354,"tags":{"name":"Example Cathedral","tourism":"attraction","historic":"yes","amenity":"place_of_worship","addr:place":"Example Castle","addr:housenumber":"1","addr:city":"Kraków"}},
        \\{"type":"node","id":3,"lat":50.0543,"lon":19.9354,"tags":{"name":"Example Chapel","historic":"yes","amenity":"place_of_worship","addr:housenumber":"1","addr:city":"Kraków"}},
        \\{"type":"node","id":4,"lat":50.0544,"lon":19.9354,"tags":{"name":"Example Shop","shop":"yes","addr:street":"Example Street","addr:place":"Example Hill","addr:housenumber":"2"}},
        \\{"type":"node","id":5,"lat":50.0545,"lon":19.9354,"tags":{"name":"Example Office","office":"yes"}},
        \\{"type":"node","id":6,"lat":50.0546,"lon":19.9354,"tags":{"name":"Example Agency","office":"government","government":"yes"}}]}
    ;
    const items = try parseElements(a, jv.parse(a, text).?, wawel, 1200, true, "en");
    try tt.expectEqual(@as(usize, 6), items.len);
    try tt.expectEqualStrings("historic", find1(items, "node/1").?.kind.?);
    try tt.expectEqualStrings("Example Hill, Kraków", find1(items, "node/1").?.address.?);
    try tt.expectEqualStrings("attraction", find1(items, "node/2").?.kind.?);
    try tt.expectEqualStrings("Example Castle 1, Kraków", find1(items, "node/2").?.address.?);
    // a later key's value before the bare key; a number alone is left out
    try tt.expectEqualStrings("place_of_worship", find1(items, "node/3").?.kind.?);
    try tt.expectEqualStrings("Kraków", find1(items, "node/3").?.address.?);
    // the street before the place
    try tt.expectEqualStrings("shop", find1(items, "node/4").?.kind.?);
    try tt.expectEqualStrings("Example Street 2", find1(items, "node/4").?.address.?);
    try tt.expectEqualStrings("office", find1(items, "node/5").?.kind.?);
    try tt.expectEqualStrings("government_office", find1(items, "node/6").?.kind.?);
}

test "one_name_under_100_m_merges_and_other_cases_stay_apart" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"elements":[
        \\{"type":"node","id":1,"lat":50.0540,"lon":19.9354,"tags":{"name":"Muzeum","tourism":"museum"}},
        \\{"type":"way","id":2,"center":{"lat":50.0545,"lon":19.9354},"tags":{"name":"MUZEUM","tourism":"museum","opening_hours":"Mo 10:00-12:00","website":"https://example.com/"}},
        \\{"type":"node","id":3,"lat":50.0560,"lon":19.9354,"tags":{"name":"Muzeum","tourism":"museum","fee":"no"}},
        \\{"type":"node","id":4,"lat":50.0541,"lon":19.9354,"tags":{"name":"Kościół","amenity":"place_of_worship","religion":"christian","denomination":"catholic","wikidata":"Q1"}},
        \\{"type":"node","id":5,"lat":50.0541,"lon":19.9355,"tags":{"name":"Kościół","amenity":"place_of_worship","wikidata":"Q2"}},
        \\{"type":"node","id":6,"lat":50.0541,"lon":19.9356,"tags":{"name":"Kosciol","amenity":"place_of_worship","wheelchair":"no","phone":"+00 0000"}},
        \\{"type":"way","id":7,"tags":{"name":"No point"}},
        \\{"type":"node","id":8,"lat":50.0542,"lon":19.9354},
        \\{"type":"area","id":9,"lat":50.0542,"lon":19.9354,"tags":{"name":"Not an element type"}},
        \\{"type":"node","id":10,"lat":95,"lon":19.9354,"tags":{"name":"Off the earth"}},
        \\{"type":"node","id":11,"lat":50.0625,"lon":19.9396,"tags":{"name":"Euronet","amenity":"atm","addr:street":"Floriańska","addr:housenumber":"3"}},
        \\{"type":"node","id":12,"lat":50.06301,"lon":19.9397,"tags":{"name":"Euronet","amenity":"atm","addr:street":"Floriańska","addr:housenumber":"14"}}]}
    ;
    const items = try parseElements(a, jv.parse(a, text).?, wawel, 1200, false, "en");
    // 1 and 2 are 56 m apart with one name (case aside): the way has more
    // tags and stays; 3 is 222 m away and stays apart
    try tt.expect(find1(items, "node/1") == null);
    const way = find1(items, "way/2").?;
    try tt.expectEqualStrings("Mo 10:00-12:00", way.hours.?);
    try tt.expect(find1(items, "node/3") != null);
    // two wikidata ids are two things, whatever their names; a folded name
    // ("Kosciol") joins the first: its own fields fill the gaps
    try tt.expect(find1(items, "node/5") != null);
    const church = find1(items, "node/4").?;
    try tt.expectEqualStrings("no", church.wheelchair.?);
    try tt.expect(church.phone == null);
    try tt.expect(find1(items, "node/6") == null);
    // two ATMs of one chain 57 m apart at different addresses are two
    try tt.expectApproxEqAbs(@as(f64, 57), geo.metres(.{ .lat = 50.0625, .lon = 19.9396 }, .{ .lat = 50.06301, .lon = 19.9397 }), 1);
    try tt.expectEqualStrings("Floriańska 3", find1(items, "node/11").?.address.?);
    try tt.expectEqualStrings("Floriańska 14", find1(items, "node/12").?.address.?);
    // elements without a point or tags, of other types, or off the earth
    try tt.expectEqual(@as(usize, 6), items.len);
    // services keep phones
    const svc = try parseElements(a, jv.parse(a, text).?, wawel, 1200, true, "en");
    try tt.expectEqualStrings("+00 0000", find1(svc, "node/4").?.phone.?);
    // no elements: nothing, not a failure
    try tt.expectEqual(@as(usize, 0), (try parseElements(a, jv.parse(a, "{}").?, wawel, 1200, false, "en")).len);
}

test "service_items_have_office_kinds_and_the_date_their_hours_were_checked" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const town: geo.Point = .{ .lat = 50.0619474, .lon = 19.9368564 };
    const items = try parseElements(a, jv.parse(a, fx_offices).?, town, std.math.inf(f64), true, "en");
    try tt.expectEqual(@as(usize, 6), items.len);
    try tt.expectEqualStrings("government_office register_office", find1(items, "node/5011975298").?.kind.?);
    try tt.expectEqualStrings("government_office", find1(items, "way/620532170").?.kind.?);
    try tt.expectEqualStrings("government_office tax", find1(items, "node/3116992872").?.kind.?);
    try tt.expectEqualStrings("townhall", find1(items, "node/968533021").?.kind.?);
    try tt.expectEqualStrings("2025-09-18", find1(items, "way/620532170").?.hours_checked.?);
    try tt.expect(find1(items, "node/3116992872").?.hours_checked == null);
    // the town hall and the registry office 5 m from it keep their own names
    try tt.expectEqualStrings("Urząd Miasta Krakowa", find1(items, "node/968533021").?.name.?);
    try tt.expectEqualStrings("way/620532170", items[0].osm);
    // pharmacies: healthcare and amenity alike, an unnamed one has no name
    const ph = try parseElements(a, jv.parse(a, fx_pharmacy).?, .{ .lat = 50.0677, .lon = 19.9479 }, 2400, true, "en");
    try tt.expectEqual(@as(usize, 6), ph.len);
    for (ph) |it| try tt.expectEqualStrings("pharmacy", it.kind.?);
    try tt.expectEqualStrings("24/7", find1(ph, "node/4306223250").?.hours.?);
    try tt.expectEqualStrings("Pawia 5a, Kraków", find1(ph, "node/4306223250").?.address.?);
    try tt.expectEqual(@as(f64, 50.06813), find1(ph, "way/766326105").?.lat);
}

test "a_runtime_error_remark_fails_the_answer" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{} };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    try tt.expectError(error.Failed, checkAnswer(&e, a, jv.parse(a, fx_remark).?));
    try tt.expectEqualStrings("The OpenStreetMap places service couldn't finish the search. Try a smaller radius or fewer kinds.", e.why);
    try checkAnswer(&e, a, jv.parse(a, fx_sights).?);
    try checkAnswer(&e, a, jv.parse(a, "{\"elements\":[],\"remark\":\"runtime remark: nothing wrong\"}").?);
    try tt.expectError(error.Failed, checkAnswer(&e, a, jv.parse(a, "{\"error\":\"x\"}").?));
    try tt.expectEqualStrings("The OpenStreetMap places service's answer had no list of places.", e.why);
}

test "names_asked_for_match_every_word_without_accents" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try entries(a, jv.parse(a, fx_sights).?, wawel, 1200, false, "en");
    const named = struct {
        fn osms(al: Allocator, l: []Entry, name: []const u8) ![]const u8 {
            var s: std.ArrayList(u8) = .empty;
            for (try keepNamed(al, l, name)) |en| try s.print(al, "{s} ", .{en.item.osm});
            return s.items;
        }
    }.osms;
    try tt.expectEqualStrings("node/1332080339 ", try named(a, list, "rynek"));
    try tt.expectEqualStrings("node/1332080339 ", try named(a, list, "PODZIEMNY rynek"));
    try tt.expectEqualStrings("node/1332080339 ", try named(a, list, "underground"));
    try tt.expectEqualStrings("relation/2270819 ", try named(a, list, "krolewski wawelu"));
    try tt.expectEqualStrings("relation/2270819 ", try named(a, list, "Wawel castle"));
    try tt.expectEqualStrings("node/1516840253 ", try named(a, list, "pałac ciolka"));
    try tt.expectEqualStrings("node/1516840253 ", try named(a, list, "erazma.ciolka"));
    // words from two names don't add up
    try tt.expectEqualStrings("", try named(a, list, "underground podziemny"));
    try tt.expectEqualStrings("", try named(a, list, "louvre"));
    try tt.expectEqual(list.len, (try keepNamed(a, list, "  ")).len);
    // case is ignored in Cyrillic and Greek too
    const kyiv = try entries(a, jv.parse(a,
        \\{"elements":[
        \\{"type":"node","id":1,"lat":50.4501,"lon":30.5234,"tags":{"name":"Музей історії","tourism":"museum"}},
        \\{"type":"node","id":2,"lat":50.4502,"lon":30.5234,"tags":{"name":"ΜΟΥΣΕΙΟ ΑΚΡΟΠΟΛΗΣ","tourism":"museum"}}]}
    ).?, .{ .lat = 50.4501, .lon = 30.5234 }, 1200, false, "en");
    try tt.expectEqualStrings("node/1 ", try named(a, kyiv, "музей"));
    try tt.expectEqualStrings("node/1 ", try named(a, kyiv, "МУЗЕЙ ІСТОРІЇ"));
    try tt.expectEqualStrings("node/2 ", try named(a, kyiv, "Ακροπολης"));
}

test "the_time_at_a_place_in_its_zone" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local_10 = tz.daysFromCivil(2026, 12, 7) * 86400 + 10 * 3600;
    var w = try atPlace(a, when.parseTime("2026-12-07T10:00").?, "Europe/Warsaw", test_now);
    try tt.expectEqual(local_10, w.local);
    try tt.expectEqualStrings("2026-12-07T10:00+01:00", w.text);
    try tt.expect(w.note == null);
    w = try atPlace(a, when.parseTime("10:00").?, "Europe/Warsaw", test_now);
    try tt.expectEqualStrings("2026-12-07T10:00+01:00", w.text);
    w = try atPlace(a, .now, "Europe/Warsaw", test_now);
    try tt.expectEqualStrings("2026-12-07T07:30+01:00", w.text);
    w = try atPlace(a, when.parseTime("2026-12-07T09:00Z").?, "Europe/Warsaw", test_now);
    try tt.expectEqual(local_10, w.local);
    w = try atPlace(a, when.parseTime("2026-07-01 10:00").?, "Europe/Warsaw", test_now);
    try tt.expectEqualStrings("2026-07-01T10:00+02:00", w.text);
    // Lisbon is an hour behind Kraków
    w = try atPlace(a, .now, "Europe/Lisbon", test_now);
    try tt.expectEqualStrings("2026-12-07T06:30+00:00", w.text);
    try tt.expect(w.note == null);
    // an unknown zone: UTC, said so
    w = try atPlace(a, when.parseTime("10:00").?, "Mars/Olympus", test_now);
    try tt.expectEqualStrings("2026-12-07T10:00+00:00", w.text);
    try tt.expectEqualStrings("Times are in UTC: the place's time zone (Mars/Olympus) is unknown to planmcp.", w.note.?);
    w = try atPlace(a, .now, "", test_now);
    try tt.expectEqualStrings("2026-12-07T06:30+00:00", w.text);
    try tt.expectEqualStrings("Times are in UTC: the place's time zone is unknown to planmcp.", w.note.?);
}

test "sights_checks_its_input_before_asking_anything" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{} };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const cases = [_]struct { in: SightsIn, why: []const u8 }{
        .{ .in = .{ .near = "Wawel", .radius = 99 }, .why = "sights: radius is a whole number from 100 to 5000." },
        .{ .in = .{ .near = "Wawel", .radius = 5001 }, .why = "sights: radius is a whole number from 100 to 5000." },
        .{ .in = .{ .near = "Wawel", .limit = 0 }, .why = "sights: limit is a whole number from 1 to 30." },
        .{ .in = .{ .near = "Wawel", .limit = 31 }, .why = "sights: limit is a whole number from 1 to 30." },
        .{ .in = .{ .near = "Wawel", .limit = 300 }, .why = "sights: limit is a whole number from 1 to 30." },
        .{ .in = .{ .near = "Wawel", .radius = -1 }, .why = "sights: radius is a whole number from 100 to 5000." },
        .{ .in = .{ .near = "Wawel", .radius = 5000000000 }, .why = "sights: radius is a whole number from 100 to 5000." },
        .{ .in = .{ .near = "Wawel", .kinds = &.{ "museum", "spa" } }, .why = "sights: \"spa\" is not a kind. Kinds: attraction, museum, gallery, viewpoint, castle, monument, church, park, zoo, theatre, cinema, venue, nightlife, market, playground, swimming, food." },
        .{ .in = .{ .near = "Wawel", .at = "tomorrow at ten" }, .why = "sights: at is a time such as 2026-12-07T10:00, 10:00 or now." },
        .{ .in = .{ .near = "Wawel", .at = "25:00" }, .why = "sights: at is a time such as 2026-12-07T10:00, 10:00 or now." },
        .{ .in = .{ .near = "Wawel", .open_only = true }, .why = "sights: open_only needs at." },
        .{ .in = .{ .near = "  " }, .why = "sights needs near." },
    };
    for (cases) |cs| {
        try tt.expectError(error.Failed, runSights(&e, a, cs.in));
        try tt.expectEqualStrings(cs.why, e.why);
    }
    // from JSON as tools.call reads it (env.input, then runSights): any
    // whole number reaches the range check
    const json = [_]struct { args: []const u8, why: []const u8 }{
        .{ .args = "{\"near\":\"Wawel\",\"limit\":300}", .why = "sights: limit is a whole number from 1 to 30." },
        .{ .args = "{\"near\":\"Wawel\",\"radius\":-1}", .why = "sights: radius is a whole number from 100 to 5000." },
        .{ .args = "{\"near\":\"Wawel\",\"radius\":5000000000}", .why = "sights: radius is a whole number from 100 to 5000." },
    };
    for (json) |cs| {
        const in = try env.input(SightsIn, &e, a, "sights", jv.parse(a, cs.args));
        try tt.expectError(error.Failed, runSights(&e, a, in));
        try tt.expectEqualStrings(cs.why, e.why);
    }
    try tt.expectEqual(@as(usize, 0), c.calls.items.len);
}

test "services_checks_its_input_before_asking_anything" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{} };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const cases = [_]struct { in: ServicesIn, why: []const u8 }{
        .{ .in = .{ .kinds = &.{}, .near = "Wawel" }, .why = "services needs kinds." },
        .{ .in = .{ .kinds = &.{"bakery"}, .near = "Wawel" }, .why = "services: \"bakery\" is not a kind. Kinds: pharmacy, townhall, government_office, registry_office, tax_office, post_office, police, courthouse, embassy, hospital, doctors, supermarket, marketplace, bank, atm." },
        .{ .in = .{ .kinds = &.{"pharmacy"} }, .why = "services needs near or town." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = " ", .town = "" }, .why = "services needs near or town." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .town = "Kraków" }, .why = "services takes near or town, not both." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .radius = 10001 }, .why = "services: radius is a whole number from 100 to 10000." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .limit = 21 }, .why = "services: limit is a whole number from 1 to 20." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .limit = 300 }, .why = "services: limit is a whole number from 1 to 20." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .limit = 0 }, .why = "services: limit is a whole number from 1 to 20." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .radius = -1 }, .why = "services: radius is a whole number from 100 to 10000." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .open_only = true }, .why = "services: open_only needs at." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .near = "Wawel", .at = "noon" }, .why = "services: at is a time such as 2026-12-07T10:00, 10:00 or now." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .town = "50.06,19.94" }, .why = "services: town is a town's name, as Kraków; give lat,lon as near." },
        .{ .in = .{ .kinds = &.{"pharmacy"}, .town = "pl-Polish-Trains_80416" }, .why = "pl-Polish-Trains_80416 is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check)." },
    };
    for (cases) |cs| {
        try tt.expectError(error.Failed, runServices(&e, a, cs.in));
        try tt.expectEqualStrings(cs.why, e.why);
    }
    const json = [_]struct { args: []const u8, why: []const u8 }{
        .{ .args = "{\"kinds\":[\"pharmacy\"],\"near\":\"Wawel\",\"limit\":300}", .why = "services: limit is a whole number from 1 to 20." },
        .{ .args = "{\"kinds\":[\"pharmacy\"],\"near\":\"Wawel\",\"radius\":-1}", .why = "services: radius is a whole number from 100 to 10000." },
    };
    for (json) |cs| {
        const in = try env.input(ServicesIn, &e, a, "services", jv.parse(a, cs.args));
        try tt.expectError(error.Failed, runServices(&e, a, in));
        try tt.expectEqualStrings(cs.why, e.why);
    }
    try tt.expectEqual(@as(usize, 0), c.calls.items.len);
}

test "services_in_a_town_asks_in_its_area_and_keeps_the_named_offices" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .has = "featureType=city", .body = fx_city },
        .{ .op = "overpass.interpreter", .has = "government", .body = fx_offices },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runServices(&e, a, .{ .kinds = &.{"government_office"}, .town = "Kraków", .name = "stanu cywilnego" });
    try tt.expect(!r.is_error);
    // the town's search, then the query in its area (3600000000 + 449696)
    try tt.expectEqual(@as(usize, 2), c.calls.items.len);
    try tt.expectEqualStrings("GET nominatim /search?q=Krak%C3%B3w&format=jsonv2&addressdetails=1&namedetails=1&limit=1&accept-language=en&featureType=city", c.calls.items[0]);
    const req = c.requests.items[1];
    try tt.expect(req.method == .POST);
    try tt.expectEqualStrings("", req.path);
    try tt.expectEqualStrings("application/x-www-form-urlencoded", req.content_type);
    try tt.expectEqual(@as(f64, 50.0619474), req.region_hint.?.lat);
    try tt.expect(std.mem.startsWith(u8, req.body.?, "data=%5Bout%3Ajson%5D%5Btimeout%3A25%5D%3Barea%28id%3A3600449696%29-%3E.t%3B%28nwr%28area.t%29%5Boffice%3Dgovernment%5D%5Bname~%22"));
    try tt.expect(std.mem.endsWith(u8, req.body.?, "%22%2Ci%5D%3B%29%3Bout%20center%20tags%3B"));

    const v = jv.parse(a, r.text).?;
    try tt.expectEqualStrings("Kraków", jv.str(jv.at(v, &.{ "town", "name" })).?);
    try tt.expectEqualStrings("relation/449696", jv.str(jv.at(v, &.{ "town", "osm" })).?);
    try tt.expect(jv.get(v, "near") == null and jv.get(v, "radius") == null and jv.get(v, "at") == null);
    // the fixture is the answer without a name (the town hall and two tax
    // offices too): the name keeps the three registry offices, nearest
    // the town's point first; the main one, a way, has no government tag
    const ps = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 3), ps.len);
    try tt.expectEqualStrings("way/620532170", jv.str(jv.get(ps[0], "osm")).?);
    try tt.expectEqualStrings("government_office", jv.str(jv.get(ps[0], "kind")).?);
    for (ps) |p| {
        try tt.expect(jv.str(jv.get(p, "hours_checked")) != null);
        try tt.expect(std.mem.indexOf(u8, jv.str(jv.get(p, "name")).?, "Stanu Cywilnego") != null);
    }
    try tt.expectEqualStrings("government_office register_office", jv.str(jv.get(ps[1], "kind")).?);
    try tt.expectEqual(@as(i64, 1385), jv.int(jv.get(ps[0], "m")).?);
    try tt.expectEqualStrings(out.src_overpass ++ " " ++ out.src_nominatim, jv.str(jv.get(v, "source")).?);
    try tt.expect(noEmpty(v));
    try tt.expect(std.mem.endsWith(u8, r.text, "\"}"));
}

test "registry_office_asks_for_the_government_subtag_and_misses_offices_without_it" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    // what Overpass gives for the subtag: the two register_office nodes
    // of the offices fixture, not the way without a government tag
    const registry =
        \\{"elements":[
        \\{"type":"node","id":5011975298,"lat":50.0769265,"lon":20.0319532,"tags":{"government":"register_office","name":"Urząd Stanu Cywilnego","office":"government","opening_hours":"Mo-Fr 07:40-18:00","check_date:opening_hours":"2025-09-18"}},
        \\{"type":"node","id":13184634267,"lat":50.0323005,"lon":19.9411333,"tags":{"government":"register_office","name":"Urząd Stanu Cywilnego w Krakowie","office":"government","opening_hours":"Mo-Fr 07:45-18:00","check_date:opening_hours":"2025-11-03"}}]}
    ;
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .body = fx_city },
        .{ .op = "overpass.interpreter", .has = "government%3Dregister_office", .body = registry },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runServices(&e, a, .{ .kinds = &.{"registry_office"}, .town = "Kraków", .name = "stanu cywilnego" });
    try tt.expectEqual(@as(usize, 2), c.calls.items.len);
    try tt.expect(std.mem.indexOf(u8, c.calls.items[1], "%5Boffice%3Dgovernment%5D%5Bgovernment%3Dregister_office%5D%5Bname~%22") != null);
    const ps = jv.arr(jv.get(jv.parse(a, r.text).?, "places")).?;
    try tt.expectEqual(@as(usize, 2), ps.len);
    try tt.expectEqualStrings("node/13184634267", jv.str(jv.get(ps[0], "osm")).?);
    for (ps) |p| try tt.expectEqualStrings("government_office register_office", jv.str(jv.get(p, "kind")).?);
}

test "a_town_area_that_answers_nothing_or_fails_is_asked_again_as_a_box" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    // a mirror without the area answers an empty list
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .body = fx_city },
        .{ .op = "overpass.interpreter", .has = "area%28id", .body = "{\"elements\":[]}" },
        .{ .op = "overpass.interpreter", .body = fx_offices },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runServices(&e, a, .{ .kinds = &.{"government_office"}, .town = "Kraków", .name = "stanu cywilnego" });
    try tt.expectEqual(@as(usize, 3), c.calls.items.len);
    try tt.expect(std.mem.indexOf(u8, c.calls.items[1], "area%28id%3A3600449696%29") != null);
    // the box 5000 m around the town's point, with the name
    const box = c.calls.items[2];
    try tt.expect(std.mem.indexOf(u8, box, "area") == null and std.mem.indexOf(u8, box, "around") == null);
    try tt.expect(std.mem.indexOf(u8, box, "nwr%2850.01703%2C19.86689%2C50.10686%2C20.00682%29%5Boffice%3Dgovernment%5D%5Bname~%22") != null);
    const v = jv.parse(a, r.text).?;
    try tt.expectEqualStrings("relation/449696", jv.str(jv.at(v, &.{ "town", "osm" })).?);
    // within 6000 m of the point: the way and the office 3.3 km south,
    // not the one 7 km east
    const ps = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 2), ps.len);
    try tt.expectEqualStrings("way/620532170", jv.str(jv.get(ps[0], "osm")).?);
    try tt.expectEqualStrings("node/13184634267", jv.str(jv.get(ps[1], "osm")).?);
    try tt.expect(jv.get(v, "note") == null);

    // VK's area dispatcher timing out (HTTP 504): the same
    var c2: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .body = fx_city },
        .{ .op = "overpass.interpreter", .has = "area%28id", .body = "<html>Dispatcher_Client::request_read_and_idx::timeout</html>", .status = 504, .content_type = "text/html" },
        .{ .op = "overpass.interpreter", .body = fx_offices },
    } };
    defer c2.deinit();
    var e2 = env.testEnv(c2.fetcher(), &cfg, test_now);
    const r2 = try runServices(&e2, a, .{ .kinds = &.{"government_office"}, .town = "Kraków", .name = "stanu cywilnego" });
    try tt.expectEqual(@as(usize, 3), c2.calls.items.len);
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(jv.parse(a, r2.text).?, "places")).?.len);

    // under 10 s left: no second query, the first one's sentence
    e2.deadline_ns = std.Io.Clock.awake.now(tt.io).nanoseconds + 5 * std.time.ns_per_s;
    const asked = c2.calls.items.len;
    try tt.expectError(error.Failed, runServices(&e2, a, .{ .kinds = &.{"government_office"}, .town = "Kraków" }));
    try tt.expectEqualStrings("The OpenStreetMap places service answered HTTP 504.", e2.why);
    try tt.expectEqual(asked + 2, c2.calls.items.len);
}

test "a_town_that_is_not_a_relation_is_searched_in_the_box_around_its_point" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{ .language = "pl" };
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .has = "q=Wieliczka", .body = "[{\"osm_type\":\"node\",\"osm_id\":31337,\"lat\":\"49.9871\",\"lon\":\"20.0647\",\"name\":\"Wieliczka\",\"address\":{\"country_code\":\"pl\"}}]" },
        .{ .op = "nominatim.search", .body = "[]" },
        .{ .op = "overpass.interpreter", .body = "{\"elements\":[]}" },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runServices(&e, a, .{ .kinds = &.{ "post_office", "bank" }, .town = "Wieliczka" });
    try tt.expect(std.mem.indexOf(u8, c.calls.items[0], "accept-language=pl&featureType=city") != null);
    try tt.expect(std.mem.indexOf(u8, c.calls.items[1], "nwr%2849.94218%2C19.99484%2C50.03202%2C20.13456%29") != null);
    try tt.expect(std.mem.indexOf(u8, c.calls.items[1], "area") == null);
    // nothing in a box is not asked again
    try tt.expectEqual(@as(usize, 2), c.calls.items.len);
    const v = jv.parse(a, r.text).?;
    try tt.expectEqualStrings("node/31337", jv.str(jv.at(v, &.{ "town", "osm" })).?);
    // nothing found is an empty list and a note, not an error
    try tt.expectEqual(@as(usize, 0), jv.arr(jv.get(v, "places")).?.len);
    try tt.expectEqualStrings("Nothing found in Wieliczka.", jv.str(jv.get(v, "note")).?);
    // no town at all is an error
    try tt.expectError(error.Failed, runServices(&e, a, .{ .kinds = &.{"bank"}, .town = "Atlantis" }));
    try tt.expectEqualStrings("No town found for \"Atlantis\".", e.why);
    const t = (try parseTown(a, jv.parse(a, fx_city).?, "x")).?;
    try tt.expectEqualStrings("PL", t.country);
    try tt.expectEqual(@as(u64, 3600449696), t.area.town);
    try tt.expect(try parseTown(a, jv.parse(a, "{}").?, "x") == null);
    try tt.expect(try parseTown(a, jv.parse(a, "[{\"osm_type\":\"way\",\"osm_id\":1,\"lat\":\"x\",\"lon\":\"1\"}]").?, "x") == null);
}

test "a_failing_places_service_is_said_in_one_sentence" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    const cases = [_]struct { rule: fetch.Canned.Rule, why: []const u8 }{
        .{ .rule = .{ .op = "overpass.interpreter", .body = "<html>busy</html>", .status = 429, .content_type = "text/html" }, .why = "The OpenStreetMap places service answered HTTP 429." },
        .{ .rule = .{ .op = "overpass.interpreter", .body = "<html>error</html>", .content_type = "text/html" }, .why = "The OpenStreetMap places service's answer wasn't JSON." },
        .{ .rule = .{ .op = "overpass.interpreter", .body = fx_remark }, .why = "The OpenStreetMap places service couldn't finish the search. Try a smaller radius or fewer kinds." },
    };
    for (cases) |cs| {
        var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{ .{ .op = "nominatim.search", .body = fx_city }, cs.rule } };
        defer c.deinit();
        var e = env.testEnv(c.fetcher(), &cfg, test_now);
        try tt.expectError(error.Failed, runServices(&e, a, .{ .kinds = &.{"townhall"}, .town = "Kraków" }));
        try tt.expectEqualStrings(cs.why, e.why);
    }
    // the fetcher's own sentence passes as it is
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{.{ .op = "nominatim.search", .body = fx_city }} };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    try tt.expectError(error.Failed, runServices(&e, a, .{ .kinds = &.{"townhall"}, .town = "Kraków" }));
    try tt.expect(std.mem.startsWith(u8, e.why, "no canned answer for POST overpass"));
}

test "answers_fit_max_output_and_count_what_was_left_out" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nominatim.search", .body = fx_city },
        .{ .op = "overpass.interpreter", .body = fx_offices },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    // the town hall and five offices (what Overpass gives for these two
    // kinds): the limit keeps two and counts four
    var r = try runServices(&e, a, .{ .kinds = &.{ "townhall", "government_office" }, .town = "Kraków", .limit = 2 });
    var v = jv.parse(a, r.text).?;
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(v, "places")).?.len);
    try tt.expectEqual(@as(i64, 4), jv.int(jv.get(v, "more")).?);
    // all six are about 1700 bytes: at 1000 some are dropped and counted too
    r = try runServices(&e, a, .{ .kinds = &.{ "townhall", "government_office" }, .town = "Kraków", .limit = 20 });
    const all_len = r.text.len;
    try tt.expect(all_len > 1200);
    cfg.max_output = 1000;
    r = try runServices(&e, a, .{ .kinds = &.{ "townhall", "government_office" }, .town = "Kraków", .limit = 20 });
    try tt.expect(r.text.len <= 1000);
    v = jv.parse(a, r.text).?;
    const shown = jv.arr(jv.get(v, "places")).?.len;
    try tt.expect(shown >= 1 and shown < 6);
    try tt.expectEqual(@as(i64, @intCast(6 - shown)), jv.int(jv.get(v, "more")).?);
    // one item alone too big: the call fails with the sentence
    cfg.max_output = 300;
    try tt.expectError(error.Failed, runServices(&e, a, .{ .kinds = &.{ "townhall", "government_office" }, .town = "Kraków" }));
    try tt.expectEqualStrings("The answer would be too long; ask for less.", e.why);
}

test "hours_at_a_time_are_read_in_the_places_zone_with_its_holidays" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = fx_nager },
        .{ .op = "nager.holidays", .has = "/XX/", .body = "", .status = 500 },
        .{ .op = "overpass.interpreter", .body = fx_sights },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const ask: Ask = .{ .query = "[out:json];", .centre = wawel, .max_m = 1200, .services = false, .tz = "Europe/Warsaw", .country = "PL", .at = when.parseTime("2026-12-07T10:00").?, .limit = 3, .where = "within 1000 m" };
    var used: Used = .{};
    const r = try find(&e, a, ask, &used);
    try tt.expectEqualStrings("2026-12-07T10:00+01:00", r.at.?);
    // the place said its zone and country: no reverse geocode; PL 2026 only
    try tt.expect(used.nager and !used.transitous and !used.nominatim);
    try tt.expectEqual(@as(usize, 2), c.calls.items.len);
    try tt.expectEqualStrings("GET nager /api/v4/Holidays/PL/2026", c.calls.items[1]);
    // cut to the limit, the rest counted; each has a state
    try tt.expectEqual(@as(usize, 3), r.places.len);
    try tt.expectEqual(@as(?u32, 5), r.more);
    for (r.places) |it| try tt.expect(it.open != null);
    try tt.expect(r.note == null);

    // Monday 10:00: the castle (Tu-Su) is closed until Tuesday 09:30, the
    // underground museum open until 19:00 (Nov-Mar: Mo 10:00-19:00)
    var all = ask;
    all.limit = 30;
    const r2 = try find(&e, a, all, &used);
    const castle = find1(r2.places, "relation/2270819").?;
    try tt.expectEqualStrings("closed", castle.open.?);
    try tt.expectEqualStrings("2026-12-08T09:30+01:00", castle.until.?);
    const under = find1(r2.places, "node/1332080339").?;
    try tt.expectEqualStrings("open", under.open.?);
    try tt.expectEqualStrings("2026-12-07T19:00+01:00", under.until.?);
    // a quoted note as hours: unknown, the note passed on
    const kino = find1(r2.places, "node/3587471633").?;
    try tt.expectEqualStrings("unknown", kino.open.?);
    try tt.expect(kino.until == null);
    try tt.expect(std.mem.indexOf(u8, kino.why.?, "W zależności") != null);
    // an item without hours is unknown, with the sentence
    const planty = find1(r2.places, "way/1221128266").?;
    try tt.expectEqualStrings("unknown", planty.open.?);
    try tt.expectEqualStrings(no_hours_why, planty.why.?);
    try tt.expect(planty.until == null);

    // Nager.Date failing leaves holidays unknown: not an error
    var xx = ask;
    xx.country = "XX";
    used = .{};
    const r3 = try find(&e, a, xx, &used);
    try tt.expect(!used.nager);
    try tt.expectEqual(@as(usize, 3), r3.places.len);
    // at given but nothing found: no at, no hours asked
    var c2: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{.{ .op = "overpass.interpreter", .body = "{\"elements\":[]}" }} };
    defer c2.deinit();
    var e2 = env.testEnv(c2.fetcher(), &cfg, test_now);
    used = .{};
    const r4 = try find(&e2, a, ask, &used);
    try tt.expect(r4.at == null);
    try tt.expectEqual(@as(usize, 1), c2.calls.items.len);
    try tt.expectEqualStrings("Nothing found within 1000 m.", r4.note.?);
}

test "a_night_that_passes_midnight_reads_the_day_before_from_the_holidays" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = fx_nager },
        .{ .op = "overpass.interpreter", .body = "{\"elements\":[{\"type\":\"node\",\"id\":1,\"lat\":50.054,\"lon\":19.9354,\"tags\":{\"name\":\"Klub\",\"amenity\":\"nightclub\",\"opening_hours\":\"Mo-Th 18:00-24:00; Fr,Sa,PH 18:00-03:00\"}}]}" },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    var used: Used = .{};
    const ask: Ask = .{ .query = "q", .centre = wawel, .max_m = 1200, .services = false, .tz = "Europe/Warsaw", .country = "PL", .at = when.parseTime("2026-12-08T01:00").?, .limit = 5, .where = "within 1000 m" };
    const r = try find(&e, a, ask, &used);
    // Monday 7 December is no holiday: the Fr,Sa,PH night isn't on
    try tt.expectEqualStrings("closed", r.places[0].open.?);
    try tt.expect(r.places[0].why == null);
}

test "only_the_items_shown_are_evaluated_without_open_only" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = fx_nager },
        .{ .op = "overpass.interpreter", .body = fx_sights },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    var used: Used = .{};
    var ask: Ask = .{ .query = "q", .centre = wawel, .max_m = 1200, .services = false, .tz = "Europe/Warsaw", .country = "PL", .at = when.parseTime("2026-12-07T10:00").?, .limit = 2, .where = "within 1000 m" };
    const r = try find(&e, a, ask, &used);
    try tt.expectEqual(@as(usize, 2), r.places.len);
    try tt.expectEqual(@as(?u32, 6), r.more);
    for (r.places) |it| try tt.expect(it.open != null);
    // open_only evaluates them all, then cuts: the castle (closed) is out
    ask.open_only = true;
    ask.limit = 30;
    const o = try find(&e, a, ask, &used);
    try tt.expect(o.places.len >= 1 and o.places.len < 8);
    for (o.places) |it| try tt.expectEqualStrings("open", it.open.?);
    try tt.expect(o.more == null);
}

test "the_region_is_looked_up_only_when_regional_holidays_fall_in_the_days" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .has = "/DE/2026", .body = @embedFile("testdata/nager.holidays.de.json") },
        .{ .op = "nominatim.reverse", .body = @embedFile("testdata/nominatim.reverse.json") },
        .{ .op = "overpass.interpreter", .body = "{\"elements\":[{\"type\":\"node\",\"id\":1,\"lat\":48.1372,\"lon\":11.5755,\"tags\":{\"name\":\"Rathaus\",\"amenity\":\"townhall\",\"opening_hours\":\"Mo-Fr 09:00-17:00\"}}]}" },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const munich: geo.Point = .{ .lat = 48.1372, .lon = 11.5755 };
    var ask: Ask = .{ .query = "q", .centre = munich, .max_m = 1200, .services = true, .tz = "Europe/Berlin", .country = "DE", .at = when.parseTime("2026-12-07T10:00").?, .limit = 10, .where = "within 1000 m" };
    // 7 to 21 December: only national days, no region needed
    var used: Used = .{};
    _ = try find(&e, a, ask, &used);
    try tt.expect(used.nager and !used.nominatim);
    for (c.calls.items) |k| try tt.expect(std.mem.indexOf(u8, k, "nominatim") == null);
    // 30 October: Reformation Day and All Saints' Day are regional
    if (!othersBuilt(a)) return error.SkipZigTest;
    ask.at = when.parseTime("2026-10-30T10:00").?;
    used = .{};
    _ = try find(&e, a, ask, &used);
    try tt.expect(used.nager and used.nominatim);
    try tt.expect(std.mem.startsWith(u8, c.calls.items[c.calls.items.len - 1], "GET nominatim /reverse?lat=48.13720&lon=11.57550&zoom=5"));
}

test "a_name_that_matches_nothing_and_open_only_that_keeps_nothing_say_so" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "nager.holidays", .body = fx_nager },
        .{ .op = "overpass.interpreter", .body = fx_sights },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    var used: Used = .{};
    const base: Ask = .{ .query = "q", .centre = wawel, .max_m = 1200, .services = false, .tz = "Europe/Warsaw", .country = "PL", .limit = 15, .where = "within 1000 m" };
    var ask = base;
    ask.name = "louvre";
    var r = try find(&e, a, ask, &used);
    try tt.expectEqual(@as(usize, 0), r.places.len);
    try tt.expectEqualStrings("Nothing named \"louvre\" found within 1000 m.", r.note.?);
    ask.name = "rynek";
    r = try find(&e, a, ask, &used);
    try tt.expectEqual(@as(usize, 1), r.places.len);
    try tt.expect(r.more == null);
    // open_only at a time no item can be open: the cinema's note, a
    // closed castle, unknowns
    ask = base;
    ask.name = "kino";
    ask.at = when.parseTime("2026-12-07T10:00").?;
    ask.open_only = true;
    r = try find(&e, a, ask, &used);
    try tt.expectEqual(@as(usize, 0), r.places.len);
    try tt.expectEqualStrings("None of the places found is open then.", r.note.?);
}

test "sights_at_ten_on_a_monday_marks_the_castle_closed_and_the_underground_open" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!othersBuilt(a)) return error.SkipZigTest;
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "transitous.reverse", .body = fx_reverse },
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = fx_nager },
        .{ .op = "nager.holidays", .has = "/PL/2027", .body = fx_nager_2027 },
        .{ .op = "overpass.interpreter", .body = fx_sights },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runSights(&e, a, .{ .near = "50.0540,19.9354", .at = "2026-12-07T10:00" });
    try tt.expect(!r.is_error);
    const v = jv.parse(a, r.text).?;
    try tt.expectEqualStrings("2026-12-07T10:00+01:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqual(@as(i64, 1000), jv.int(jv.get(v, "radius")).?);
    try tt.expectEqual(@as(f64, 50.054), jv.num(jv.at(v, &.{ "near", "lat" })).?);
    const ps = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 8), ps.len);
    var castles: usize = 0;
    for (ps) |p| {
        try tt.expect(jv.int(jv.get(p, "m")).? <= 1200);
        const open = jv.str(jv.get(p, "open")).?;
        const osm = jv.str(jv.get(p, "osm")).?;
        if (std.mem.eql(u8, jv.str(jv.get(p, "wikidata")) orelse "", "Q18820")) {
            castles += 1;
            // Tu-Su: closed on Mondays, until Tuesday 09:30
            try tt.expectEqualStrings("closed", open);
            try tt.expectEqualStrings("2026-12-08T09:30+01:00", jv.str(jv.get(p, "until")).?);
        } else if (std.mem.eql(u8, osm, "node/1332080339")) {
            // Nov-Mar: Mo 10:00-19:00
            try tt.expectEqualStrings("open", open);
            try tt.expectEqualStrings("2026-12-07T19:00+01:00", jv.str(jv.get(p, "until")).?);
        } else if (std.mem.eql(u8, osm, "way/1221128266")) {
            try tt.expectEqualStrings("unknown", open);
            try tt.expectEqualStrings(no_hours_why, jv.str(jv.get(p, "why")).?);
        }
    }
    try tt.expectEqual(@as(usize, 1), castles);
    try tt.expect(noEmpty(v));
    // the zone from Transitous, the holidays from Nager.Date; no name was searched
    try tt.expectEqualStrings(out.src_transitous ++ " " ++ out.src_overpass ++ " " ++ out.src_nager, jv.str(jv.get(v, "source")).?);
    var asked_overpass = false;
    for (c.calls.items) |k| {
        if (std.mem.startsWith(u8, k, "POST overpass")) {
            asked_overpass = true;
            try tt.expect(std.mem.indexOf(u8, k, "nwr%2850.04502%2C19.92141%2C50.06298%2C19.94939%29") != null);
        }
        try tt.expect(std.mem.indexOf(u8, k, "nominatim") == null);
    }
    try tt.expect(asked_overpass);

    // open_only keeps those open then
    const o = try runSights(&e, a, .{ .near = "50.0540,19.9354", .at = "2026-12-07T10:00", .open_only = true });
    for (jv.arr(jv.get(jv.parse(a, o.text).?, "places")).?) |p| try tt.expectEqualStrings("open", jv.str(jv.get(p, "open")).?);
}

test "services_open_only_at_three_at_night_keeps_the_all_night_pharmacy" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!othersBuilt(a)) return error.SkipZigTest;
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "transitous.reverse", .body = fx_reverse },
        .{ .op = "nager.holidays", .has = "/PL/2026", .body = fx_nager },
        .{ .op = "overpass.interpreter", .has = "pharmacy", .body = fx_pharmacy },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runServices(&e, a, .{ .kinds = &.{"pharmacy"}, .near = "50.0677,19.9479", .at = "2026-12-07T03:00", .open_only = true });
    const v = jv.parse(a, r.text).?;
    const ps = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 1), ps.len);
    try tt.expectEqualStrings("Super-Pharm", jv.str(jv.get(ps[0], "name")).?);
    try tt.expectEqualStrings("open", jv.str(jv.get(ps[0], "open")).?);
    try tt.expect(jv.get(ps[0], "until") == null);
    try tt.expectEqual(@as(i64, 2000), jv.int(jv.get(v, "radius")).?);
    // nothing open: an empty list and the note
    const n = try runServices(&e, a, .{ .kinds = &.{"pharmacy"}, .near = "50.0677,19.9479", .at = "2026-12-07T03:00", .open_only = true, .name = "słoneczna" });
    const nv = jv.parse(a, n.text).?;
    try tt.expectEqual(@as(usize, 0), jv.arr(jv.get(nv, "places")).?.len);
    try tt.expectEqualStrings("None of the places found is open then.", jv.str(jv.get(nv, "note")).?);
}

test "an_unknown_time_zone_is_read_as_utc_with_its_note" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!othersBuilt(a)) return error.SkipZigTest;
    const cfg: config.Config = .{};
    var c: fetch.Canned = .{ .gpa = tt.allocator, .rules = &.{
        .{ .op = "transitous.reverse", .body = "[{\"type\":\"PLACE\",\"name\":\"x\",\"lat\":50.05,\"lon\":19.94,\"country\":\"PL\",\"tz\":\"Mars/Olympus\"}]" },
        .{ .op = "nager.holidays", .body = fx_nager },
        .{ .op = "overpass.interpreter", .body = fx_sights },
    } };
    defer c.deinit();
    var e = env.testEnv(c.fetcher(), &cfg, test_now);
    const r = try runSights(&e, a, .{ .near = "50.0540,19.9354", .at = "10:00", .kinds = &.{"museum"} });
    const v = jv.parse(a, r.text).?;
    try tt.expectEqualStrings("2026-12-07T10:00+00:00", jv.str(jv.get(v, "at")).?);
    try tt.expectEqualStrings("Times are in UTC: the place's time zone (Mars/Olympus) is unknown to planmcp.", jv.str(jv.get(v, "note")).?);
}

test "every_declaration_compiles" {
    std.testing.refAllDecls(@This());
}
