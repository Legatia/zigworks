//! find_place; place resolution for the other tools (Transitous for
//! stops, Nominatim for addresses and sights, Open-Meteo for towns); the
//! time zone and country of a point (Transitous's reverse geocode) and its
//! region code (Nominatim's reverse).
const std = @import("std");
const Allocator = std.mem.Allocator;
const env = @import("env.zig");
const fetch = @import("fetch.zig");
const jv = @import("jv.zig");
const out = @import("out.zig");
const geo = @import("geo.zig");
const Env = env.Env;
const Error = env.Error;
const Result = env.Result;

pub const Place = struct {
    name: []const u8,
    /// namedetails.name when it differs from name; "" otherwise
    local_name: []const u8 = "",
    kind: []const u8 = "",
    /// stop id, "way/123", "geonames/3080866", or "" for lat,lon
    id: []const u8 = "",
    lat: f64,
    lon: f64,
    town: []const u8 = "",
    region: []const u8 = "",
    region_code: []const u8 = "",
    /// two letters, upper case
    country: []const u8 = "",
    /// IANA name; "" when not known
    tz: []const u8 = "",
    address: []const u8 = "",
    population: ?u64 = null,
    modes: []const []const u8 = &.{},
    /// Transitous's importance, for mergeStops; 0 for other sources
    importance: f64 = 0,
};
pub const Opts = struct { near: ?geo.Point = null, country: []const u8 = "", limit: u8 = 5 };

/// Names in answers are cut to this many bytes (section 3.1).
const name_max = 120;
/// Place strings are at most this long (section 3.1).
const place_max = 200;
/// Two STOP results this close with the same name are one stop.
const same_stop_m = 1000.0;

const stop_id_why = "{s} is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check).";

/// Transitous geocode (stops_only: type=STOP); stops merged.
/// `/api/v1/geocode?text=Q&type=STOP&numResults=2*limit&language=L`
/// (+ `&place=LAT,LON&placeBias=5` with `near`); with `country`, other
/// countries are dropped; at most `limit` places.
pub fn transitous(e: *Env, a: Allocator, text: []const u8, stops_only: bool, o: Opts) Error![]Place {
    var path: std.ArrayList(u8) = .empty;
    try path.print(a, "/api/v1/geocode?text={s}", .{try out.encode(a, text)});
    if (stops_only) try path.appendSlice(a, "&type=STOP");
    try path.print(a, "&numResults={d}&language={s}", .{ 2 * @as(u32, o.limit), try out.encode(a, e.cfg.language) });
    if (o.near) |p| try path.print(a, "&place={s}&placeBias=5", .{try geo.fmtPoint(a, p)});
    const v = try e.getJson(a, .{ .source = .transitous, .op = "geocode", .path = path.items });
    const parsed = parseTransitous(a, v) catch |err| return unreadable(e, a, err, .transitous);
    const merged = try mergeStops(a, parsed);
    var kept: std.ArrayList(Place) = .empty;
    for (merged) |p| {
        if (o.country.len == 2 and !std.ascii.eqlIgnoreCase(p.country, o.country)) continue;
        if (stops_only and !std.mem.eql(u8, p.kind, "stop")) continue;
        try kept.append(a, p);
        if (kept.items.len >= o.limit) break;
    }
    return kept.items;
}

/// Nominatim search (section 3.2 find_place, kind any):
/// `/search?q=Q&format=jsonv2&addressdetails=1&namedetails=1&limit=N&accept-language=L`
/// (+ `&countrycodes=cc`; with `near` a viewbox 0.3 degrees of longitude
/// and 0.2 of latitude each way, not bounded). Nominatim's order is kept.
pub fn nominatim(e: *Env, a: Allocator, text: []const u8, o: Opts) Error![]Place {
    var path: std.ArrayList(u8) = .empty;
    try path.print(a, "/search?q={s}&format=jsonv2&addressdetails=1&namedetails=1&limit={d}&accept-language={s}", .{ try out.encode(a, text), o.limit, try out.encode(a, e.cfg.language) });
    if (o.country.len == 2) try path.print(a, "&countrycodes={s}", .{try std.ascii.allocLowerString(a, o.country)});
    if (o.near) |p| {
        const west = std.math.clamp(p.lon - 0.3, -180.0, 180.0);
        const east = std.math.clamp(p.lon + 0.3, -180.0, 180.0);
        const north = std.math.clamp(p.lat + 0.2, -90.0, 90.0);
        const south = std.math.clamp(p.lat - 0.2, -90.0, 90.0);
        try path.print(a, "&viewbox={d:.5},{d:.5},{d:.5},{d:.5}", .{ geo.round5(west), geo.round5(north), geo.round5(east), geo.round5(south) });
    }
    const v = try e.getJson(a, .{ .source = .nominatim, .op = "search", .path = path.items });
    return parseNominatim(a, v) catch |err| unreadable(e, a, err, .nominatim);
}

/// Nominatim lookup of an OSM id ("way/123"):
/// `/lookup?osm_ids=W785550415&format=jsonv2&addressdetails=1&namedetails=1&accept-language=L`;
/// null when the answer is an empty list.
pub fn lookup(e: *Env, a: Allocator, osm: []const u8) Error!?Place {
    const short = try a.dupe(u8, geo.osmId(osm) orelse return e.fail(a, "{s} isn't an OpenStreetMap id (node/N, way/N or relation/N).", .{osm}));
    const path = try std.fmt.allocPrint(a, "/lookup?osm_ids={s}&format=jsonv2&addressdetails=1&namedetails=1&accept-language={s}", .{ short, try out.encode(a, e.cfg.language) });
    const v = try e.getJson(a, .{ .source = .nominatim, .op = "lookup", .path = path });
    const places = parseNominatim(a, v) catch |err| return unreadable(e, a, err, .nominatim);
    return if (places.len > 0) places[0] else null;
}

/// Open-Meteo's place search:
/// `/v1/search?name=Q&count=N&language=L&format=json` (+ `&countryCode=CC`).
/// With `near`, the nearest first (Open-Meteo has no bias of its own).
pub fn towns(e: *Env, a: Allocator, text: []const u8, o: Opts) Error![]Place {
    var path: std.ArrayList(u8) = .empty;
    try path.print(a, "/v1/search?name={s}&count={d}&language={s}&format=json", .{ try out.encode(a, text), o.limit, try out.encode(a, e.cfg.language) });
    if (o.country.len == 2) try path.print(a, "&countryCode={s}", .{try std.ascii.allocUpperString(a, o.country)});
    const v = try e.getJson(a, .{ .source = .open_meteo_geo, .op = "search", .path = path.items });
    const places = parseTowns(a, v) catch |err| return unreadable(e, a, err, .open_meteo_geo);
    if (o.near) |p| std.sort.insertion(Place, places, p, nearerFirst);
    return places;
}

fn nearerFirst(p: geo.Point, x: Place, y: Place) bool {
    return geo.metres(p, .{ .lat = x.lat, .lon = x.lon }) < geo.metres(p, .{ .lat = y.lat, .lon = y.lon });
}

pub const Want = enum { any, town };
/// Section 3.1's rules for the non-transit tools (a stop id is refused;
/// nothing found is error.Failed "No place found for \"X\"."): lat,lon
/// stays a point named by itself; an OSM id is looked up with Nominatim;
/// a name goes to Nominatim (any) or Open-Meteo (town), the first match.
pub fn resolve(e: *Env, a: Allocator, text_in: []const u8, want: Want, o: Opts) Error!Place {
    const text = std.mem.trim(u8, text_in, " \t");
    if (text.len == 0) return e.fail(a, "A place is empty: give a name, an address or lat,lon.", .{});
    if (text.len > place_max) return e.fail(a, "A place is at most {d} bytes: give a shorter name, or lat,lon.", .{place_max});
    if (geo.parsePoint(text)) |p| return .{ .name = text, .lat = p.lat, .lon = p.lon };
    if (geo.osmId(text) != null) return try lookup(e, a, text) orelse e.fail(a, "No place found for \"{s}\".", .{text});
    if (geo.isStopId(text)) return e.fail(a, stop_id_why, .{text});
    const found = switch (want) {
        .any => try nominatim(e, a, text, o),
        .town => try towns(e, a, text, o),
    };
    if (found.len == 0) return e.fail(a, "No place found for \"{s}\".", .{text});
    return found[0];
}

pub const PointInfo = struct { tz: []const u8, country: []const u8 };
/// Transitous reverse geocode at the point rounded to 2 decimals
/// (`/api/v1/reverse-geocode?place=LAT,LON&numResults=1`); "" fields
/// when it has nothing.
pub fn pointInfo(e: *Env, a: Allocator, p: geo.Point) Error!PointInfo {
    const path = try std.fmt.allocPrint(a, "/api/v1/reverse-geocode?place={d:.2},{d:.2}&numResults=1", .{ round2(p.lat), round2(p.lon) });
    const v = try e.getJson(a, .{ .source = .transitous, .op = "reverse", .path = path });
    const first = jv.at(v, &.{"0"});
    const country = jv.str(jv.get(first, "country")) orelse "";
    return .{
        .tz = jv.str(jv.get(first, "tz")) orelse "",
        .country = if (isLetters(country, 2)) try std.ascii.allocUpperString(a, country) else "",
    };
}

fn round2(x: f64) f64 {
    return @round(x * 100.0) / 100.0 + 0.0;
}

/// Nominatim reverse at zoom 5:
/// `/reverse?lat=LAT&lon=LON&zoom=5&format=jsonv2&addressdetails=1`
/// (5 decimals): address["ISO3166-2-lvl4"] ("DE-BY" for Munich); null
/// when none.
pub fn regionAt(e: *Env, a: Allocator, p: geo.Point) Error!?[]const u8 {
    const path = try std.fmt.allocPrint(a, "/reverse?lat={d:.5}&lon={d:.5}&zoom=5&format=jsonv2&addressdetails=1", .{ geo.round5(p.lat), geo.round5(p.lon) });
    const v = try e.getJson(a, .{ .source = .nominatim, .op = "reverse", .path = path });
    const code = jv.str(jv.at(v, &.{ "address", "ISO3166-2-lvl4" })) orelse return null;
    return if (isRegionCode(code)) code else null;
}

/// "PL-12", "DE-BY": two letters, `-`, one to three letters or digits.
fn isRegionCode(s: []const u8) bool {
    if (s.len < 4 or s.len > 6 or s[2] != '-') return false;
    if (!isLetters(s[0..2], 2)) return false;
    for (s[3..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

fn isLetters(s: []const u8, n: usize) bool {
    if (s.len != n) return false;
    for (s) |ch| if (!std.ascii.isAlphabetic(ch)) return false;
    return true;
}

fn unreadable(e: *Env, a: Allocator, err: Error, source: fetch.Source) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Failed => e.fail(a, "{s}'s answer couldn't be read.", .{fetch.label(source)}),
    };
}

// ---- find_place ----

pub const FindIn = struct { query: []const u8, kind: []const u8 = "any", near: []const u8 = "", country: []const u8 = "", limit: u8 = 5 };

const Kind = enum { any, stop, town };

/// A place in find_place's answer: fields with nothing to say are left out.
const Item = struct {
    name: []const u8,
    local_name: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    id: ?[]const u8 = null,
    lat: f64,
    lon: f64,
    address: ?[]const u8 = null,
    town: ?[]const u8 = null,
    region: ?[]const u8 = null,
    region_code: ?[]const u8 = null,
    country: ?[]const u8 = null,
    tz: ?[]const u8 = null,
    population: ?u64 = null,
    modes: ?[]const []const u8 = null,
};

const FindOut = struct {
    query: []const u8,
    kind: []const u8,
    places: []const Item,
    more: ?u32 = null,
    note: ?[]const u8 = null,
    source: []const u8,
};

pub fn runFind(e: *Env, a: Allocator, in: FindIn) Error!Result {
    const query = std.mem.trim(u8, in.query, " \t");
    if (query.len == 0) return e.fail(a, "find_place needs query.", .{});
    if (query.len > place_max) return e.fail(a, "find_place: query is too long.", .{});
    const kind = std.meta.stringToEnum(Kind, std.mem.trim(u8, in.kind, " ")) orelse return e.fail(a, "find_place: kind is any, stop or town.", .{});
    if (in.limit < 1 or in.limit > 8) return e.fail(a, "find_place: limit is a whole number from 1 to 8.", .{});
    const cc_in = std.mem.trim(u8, in.country, " ");
    if (cc_in.len > 0 and !isLetters(cc_in, 2)) return e.fail(a, "find_place: country is a two-letter code, as PL.", .{});
    const country = try std.ascii.allocUpperString(a, cc_in);
    if (geo.isStopId(query)) return e.fail(a, stop_id_why, .{query});

    var by_nominatim = kind == .any;
    var near: ?geo.Point = null;
    const near_text = std.mem.trim(u8, in.near, " \t");
    if (near_text.len > 0) {
        const p = try resolve(e, a, near_text, .any, .{});
        near = .{ .lat = p.lat, .lon = p.lon };
        if (geo.parsePoint(near_text) == null) by_nominatim = true;
    }

    const o: Opts = .{ .near = near, .country = country, .limit = in.limit };
    var found: []const Place = &.{};
    if (geo.osmId(query) != null) {
        by_nominatim = true;
        if (try lookup(e, a, query)) |p| found = try a.dupe(Place, &.{p});
    } else found = switch (kind) {
        .stop => try transitous(e, a, query, true, o),
        .town => try towns(e, a, query, o),
        .any => try nominatim(e, a, query, o),
    };
    if (found.len > in.limit) found = found[0..in.limit];

    const items = try a.alloc(Item, found.len);
    for (found, items) |p, *it| it.* = try itemOf(a, p);
    const by_osm = geo.osmId(query) != null;
    const ans: FindOut = .{
        .query = query,
        .kind = @tagName(kind),
        .places = items,
        .note = if (items.len == 0) try std.fmt.allocPrint(a, "Nothing found for \"{s}\". Try another spelling, or add the town.", .{query}) else null,
        .source = try out.sources(a, &.{
            if (kind == .stop and !by_osm) out.src_transitous else "",
            if (by_nominatim) out.src_nominatim else "",
            if (kind == .town and !by_osm) out.src_open_meteo_geo else "",
        }),
    };
    const text = out.fit(a, ans, "places", e.cfg.max_output) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooBig => return e.fail(a, "The answer would be too long; ask for less.", .{}),
    };
    return .{ .text = text };
}

fn itemOf(a: Allocator, p: Place) Error!Item {
    return .{
        .name = try shown(a, p.name) orelse "",
        .local_name = try shown(a, p.local_name),
        .kind = try shown(a, p.kind),
        .id = if (p.id.len > 0) p.id else null,
        .lat = geo.round5(p.lat),
        .lon = geo.round5(p.lon),
        .address = try shown(a, p.address),
        .town = try shown(a, p.town),
        .region = try shown(a, p.region),
        .region_code = if (p.region_code.len > 0) p.region_code else null,
        .country = if (p.country.len > 0) p.country else null,
        .tz = if (p.tz.len > 0) p.tz else null,
        .population = p.population,
        .modes = if (p.modes.len > 0) p.modes else null,
    };
}

/// A name for an answer: on one line, cut to name_max; null when empty.
fn shown(a: Allocator, s: []const u8) Error!?[]const u8 {
    if (s.len == 0) return null;
    const line = try out.oneLine(a, s);
    if (line.len == 0) return null;
    return out.cut(line, name_max);
}

// ---- reading the answers (pure) ----

/// Transitous's geocode (and reverse geocode) answer: a list of matches.
/// STOP matches are kind "stop" with their modes as words; others are
/// kind "address" or their category ("place" when it has none). The
/// town is the area marked default (else the one marked unique).
pub fn parseTransitous(a: Allocator, v: jv.Value) Error![]Place {
    const list = jv.arr(v) orelse return error.Failed;
    var places: std.ArrayList(Place) = .empty;
    for (list) |m| {
        const name = jv.str(jv.get(m, "name")) orelse continue;
        const lat = jv.num(jv.get(m, "lat")) orelse continue;
        const lon = jv.num(jv.get(m, "lon")) orelse continue;
        if (!inRange(lat, lon) or name.len == 0) continue;
        const typ = jv.str(jv.get(m, "type")) orelse "";
        const country = jv.str(jv.get(m, "country")) orelse "";
        try places.append(a, .{
            .name = name,
            .kind = if (std.mem.eql(u8, typ, "STOP")) "stop" else if (std.mem.eql(u8, typ, "ADDRESS")) "address" else categoryOf(jv.str(jv.get(m, "category")) orelse ""),
            .id = jv.str(jv.get(m, "id")) orelse "",
            .lat = lat,
            .lon = lon,
            .town = townOf(jv.arr(jv.get(m, "areas")) orelse &.{}),
            .country = if (isLetters(country, 2)) try std.ascii.allocUpperString(a, country) else "",
            .tz = jv.str(jv.get(m, "tz")) orelse "",
            .modes = try modeWords(a, jv.arr(jv.get(m, "modes")) orelse &.{}),
            .importance = jv.num(jv.get(m, "importance")) orelse 0,
        });
    }
    return places.items;
}

/// "castle_14" -> "castle"; "none" or nothing -> "place".
fn categoryOf(c: []const u8) []const u8 {
    if (c.len == 0 or std.mem.eql(u8, c, "none")) return "place";
    var end = c.len;
    while (end > 0 and std.ascii.isDigit(c[end - 1])) end -= 1;
    if (end < c.len and end > 0 and c[end - 1] == '_') return c[0 .. end - 1];
    return c;
}

fn townOf(areas: []const jv.Value) []const u8 {
    for (areas) |ar| if (jv.boolean(jv.get(ar, "default")) orelse false) return jv.str(jv.get(ar, "name")) orelse "";
    for (areas) |ar| if (jv.boolean(jv.get(ar, "unique")) orelse false) return jv.str(jv.get(ar, "name")) orelse "";
    return "";
}

/// Section 3.1 Modes: Transitous's modes as words, each once.
fn modeWords(a: Allocator, modes: []const jv.Value) Error![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    for (modes) |m| {
        const w = modeWord(jv.str(m) orelse continue);
        const seen = for (words.items) |x| {
            if (std.mem.eql(u8, x, w)) break true;
        } else false;
        if (!seen) try words.append(a, w);
    }
    return words.items;
}

const mode_words = [_]struct { mode: []const u8, word: []const u8 }{
    .{ .mode = "TRAM", .word = "tram" },
    .{ .mode = "SUBWAY", .word = "metro" },
    .{ .mode = "METRO", .word = "metro" },
    .{ .mode = "BUS", .word = "bus" },
    .{ .mode = "COACH", .word = "coach" },
    .{ .mode = "FERRY", .word = "ferry" },
    .{ .mode = "RAIL", .word = "train" },
    .{ .mode = "REGIONAL_RAIL", .word = "train" },
    .{ .mode = "REGIONAL_FAST_RAIL", .word = "train" },
    .{ .mode = "LONG_DISTANCE", .word = "train" },
    .{ .mode = "HIGHSPEED_RAIL", .word = "train" },
    .{ .mode = "NIGHT_RAIL", .word = "train" },
    .{ .mode = "SUBURBAN", .word = "train" },
    .{ .mode = "FUNICULAR", .word = "funicular" },
    .{ .mode = "AERIAL_LIFT", .word = "cable car" },
    .{ .mode = "AIRPLANE", .word = "plane" },
    .{ .mode = "WALK", .word = "walk" },
    .{ .mode = "BIKE", .word = "bike" },
    .{ .mode = "CAR", .word = "car" },
};

/// A mode not in the table in lower case, when it is a short word of
/// letters, digits and `_`; else "other".
fn modeWord(mode: []const u8) []const u8 {
    for (mode_words) |m| if (std.mem.eql(u8, m.mode, mode)) return m.word;
    if (mode.len == 0 or mode.len > 30) return "other";
    for (mode) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return "other";
    // the table covers Transitous's own names; the rest keep their
    // spelling in lower case
    return lowerWords.get(mode) orelse "other";
}

/// Transitous's other mode names, in lower case (a static table, so the
/// answer needs no allocation).
const lowerWords = std.StaticStringMap([]const u8).initComptime(.{
    .{ "RENTAL", "rental" },
    .{ "HGV", "hgv" },
    .{ "CAR_PARKING", "car_parking" },
    .{ "CAR_DROPOFF", "car_dropoff" },
    .{ "ODM", "odm" },
    .{ "RIDE_SHARING", "ride_sharing" },
    .{ "FLEX", "flex" },
    .{ "TRANSIT", "transit" },
    .{ "OTHER", "other" },
    .{ "CABLE_CAR", "cable_car" },
});

/// Nominatim's search and lookup answers: a list of places. Its lat and
/// lon are JSON strings: parsed as numbers. `kind` is its `type`, `id`
/// `osm_type/osm_id`, `town` the first of city, town and village,
/// `address` the road and house number, postcode and town (the parts
/// present), `local_name` namedetails.name when it differs from `name`.
pub fn parseNominatim(a: Allocator, v: jv.Value) Error![]Place {
    const list = jv.arr(v) orelse return error.Failed;
    var places: std.ArrayList(Place) = .empty;
    for (list) |r| {
        const lat = numberIn(jv.get(r, "lat")) orelse continue;
        const lon = numberIn(jv.get(r, "lon")) orelse continue;
        if (!inRange(lat, lon)) continue;
        const addr = jv.get(r, "address");
        const town = firstOf(addr, &.{ "city", "town", "village" });
        const road = jv.str(jv.get(addr, "road")) orelse "";
        const house = jv.str(jv.get(addr, "house_number")) orelse "";
        const postcode = jv.str(jv.get(addr, "postcode")) orelse "";
        var name = jv.str(jv.get(r, "name")) orelse "";
        if (name.len == 0) name = if (road.len > 0)
            (if (house.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ road, house }) else road)
        else
            firstPart(jv.str(jv.get(r, "display_name")) orelse "");
        if (name.len == 0) continue;
        const local = jv.str(jv.at(r, &.{ "namedetails", "name" })) orelse "";
        const cc = jv.str(jv.get(addr, "country_code")) orelse "";
        const code = jv.str(jv.get(addr, "ISO3166-2-lvl4")) orelse "";
        try places.append(a, .{
            .name = name,
            .local_name = if (local.len > 0 and !std.mem.eql(u8, local, name)) local else "",
            .kind = jv.str(jv.get(r, "type")) orelse "",
            .id = try osmIdOf(a, r),
            .lat = lat,
            .lon = lon,
            .town = town,
            .region = jv.str(jv.get(addr, "state")) orelse "",
            .region_code = if (isRegionCode(code)) code else "",
            .country = if (isLetters(cc, 2)) try std.ascii.allocUpperString(a, cc) else "",
            .address = try addressOf(a, road, house, postcode, town),
        });
    }
    return places.items;
}

/// A number given as a JSON string (Nominatim) or as a number.
fn numberIn(v: ?jv.Value) ?f64 {
    if (jv.str(v)) |s| {
        const x = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " ")) catch return null;
        return if (std.math.isFinite(x)) x else null;
    }
    return jv.num(v);
}

fn osmIdOf(a: Allocator, r: jv.Value) Error![]const u8 {
    const typ = jv.str(jv.get(r, "osm_type")) orelse return "";
    const id = jv.int(jv.get(r, "osm_id")) orelse return "";
    if (id <= 0) return "";
    if (!std.mem.eql(u8, typ, "node") and !std.mem.eql(u8, typ, "way") and !std.mem.eql(u8, typ, "relation")) return "";
    return std.fmt.allocPrint(a, "{s}/{d}", .{ typ, id });
}

fn firstOf(v: ?jv.Value, keys: []const []const u8) []const u8 {
    for (keys) |k| if (jv.str(jv.get(v, k))) |s| if (s.len > 0) return s;
    return "";
}

fn firstPart(s: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, s, ',') orelse s.len;
    return std.mem.trim(u8, s[0..end], " ");
}

/// "Podzamcze, 31-101 Kraków": road and house number, then postcode and
/// town, the parts present.
fn addressOf(a: Allocator, road: []const u8, house: []const u8, postcode: []const u8, town: []const u8) Error![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (road.len > 0) {
        try o.appendSlice(a, road);
        if (house.len > 0) try o.print(a, " {s}", .{house});
    }
    if (postcode.len > 0 or town.len > 0) {
        if (o.items.len > 0) try o.appendSlice(a, ", ");
        try o.appendSlice(a, postcode);
        if (postcode.len > 0 and town.len > 0) try o.append(a, ' ');
        try o.appendSlice(a, town);
    }
    return o.items;
}

/// Open-Meteo's place search: `results`, each a town with its GeoNames
/// id, admin1 as the region, country code, time zone and population. No
/// `results` key means none.
pub fn parseTowns(a: Allocator, v: jv.Value) Error![]Place {
    if (v != .object) return error.Failed;
    const list = jv.arr(jv.get(v, "results")) orelse return &.{};
    var places: std.ArrayList(Place) = .empty;
    for (list) |r| {
        const name = jv.str(jv.get(r, "name")) orelse continue;
        const lat = jv.num(jv.get(r, "latitude")) orelse continue;
        const lon = jv.num(jv.get(r, "longitude")) orelse continue;
        if (!inRange(lat, lon) or name.len == 0) continue;
        const cc = jv.str(jv.get(r, "country_code")) orelse "";
        const pop = jv.int(jv.get(r, "population"));
        try places.append(a, .{
            .name = name,
            .kind = "town",
            .id = if (jv.int(jv.get(r, "id"))) |id| try std.fmt.allocPrint(a, "geonames/{d}", .{id}) else "",
            .lat = lat,
            .lon = lon,
            .region = jv.str(jv.get(r, "admin1")) orelse "",
            .country = if (isLetters(cc, 2)) try std.ascii.allocUpperString(a, cc) else "",
            .tz = jv.str(jv.get(r, "timezone")) orelse "",
            .population = if (pop != null and pop.? > 0) @intCast(pop.?) else null,
        });
    }
    return places.items;
}

fn inRange(lat: f64, lon: f64) bool {
    return lat >= -90 and lat <= 90 and lon >= -180 and lon <= 180;
}

/// Folded names (out.fold) equal, a `?` on either side matching any one
/// character: "Krakow Glowny" and "Kraków G?ówny" are the same name.
/// Runs of white space count as one space.
pub fn sameName(a: Allocator, x: []const u8, y: []const u8) Error!bool {
    const fx = try out.fold(a, try out.oneLine(a, x));
    const fy = try out.fold(a, try out.oneLine(a, y));
    var ix = (std.unicode.Utf8View.init(fx) catch return std.mem.eql(u8, fx, fy)).iterator();
    var iy = (std.unicode.Utf8View.init(fy) catch return std.mem.eql(u8, fx, fy)).iterator();
    while (true) {
        const cx = ix.nextCodepoint();
        const cy = iy.nextCodepoint();
        if (cx == null or cy == null) return cx == null and cy == null;
        if (cx.? == cy.? or cx.? == '?' or cy.? == '?') continue;
        return false;
    }
}

/// Section 3.2 find_place kind stop: STOP results with the same name
/// (sameName) within 1 km are one stop; keeps the highest importance,
/// then most modes, and a name without `?` from its group. Other
/// results pass as they are; order is kept (a group sits where its
/// first member was).
pub fn mergeStops(a: Allocator, places: []const Place) Error![]Place {
    const taken = try a.alloc(bool, places.len);
    @memset(taken, false);
    var kept: std.ArrayList(Place) = .empty;
    for (places, 0..) |p, i| {
        if (taken[i]) continue;
        taken[i] = true;
        if (!isStop(p)) {
            try kept.append(a, p);
            continue;
        }
        var best = p;
        var plain_name: ?[]const u8 = if (std.mem.indexOfScalar(u8, p.name, '?') == null) p.name else null;
        for (places[i + 1 ..], i + 1..) |q, j| {
            if (taken[j] or !isStop(q)) continue;
            if (geo.metres(.{ .lat = p.lat, .lon = p.lon }, .{ .lat = q.lat, .lon = q.lon }) > same_stop_m) continue;
            if (!try sameName(a, p.name, q.name)) continue;
            taken[j] = true;
            if (plain_name == null and std.mem.indexOfScalar(u8, q.name, '?') == null) plain_name = q.name;
            if (q.importance > best.importance or (q.importance == best.importance and q.modes.len > best.modes.len)) best = q;
        }
        if (std.mem.indexOfScalar(u8, best.name, '?') != null) if (plain_name) |n| {
            best.name = n;
        };
        try kept.append(a, best);
    }
    return kept.items;
}

fn isStop(p: Place) bool {
    return std.mem.eql(u8, p.kind, "stop");
}

// ---- tests ----

const tt = std.testing;
const config = @import("config.zig");

const t_now: i64 = 1796625000;
const fx_geocode = @embedFile("testdata/transitous.geocode.json");
const fx_ascii = @embedFile("testdata/transitous.geocode.ascii.json");
const fx_reverse = @embedFile("testdata/transitous.reverse.json");
const fx_search = @embedFile("testdata/nominatim.search.json");
const fx_lookup = @embedFile("testdata/nominatim.lookup.json");
const fx_nom_reverse = @embedFile("testdata/nominatim.reverse.json");
const fx_towns = @embedFile("testdata/open_meteo_geo.search.json");
const fx_zakopane = @embedFile("testdata/open_meteo_geo.search.zakopane.json");
const fx_none = @embedFile("testdata/open_meteo_geo.search.none.json");

const Run = struct {
    arena: std.heap.ArenaAllocator,
    canned: fetch.Canned,
    cfg: config.Config = .{},
    e: Env = undefined,

    fn init(r: *Run, rules: []const fetch.Canned.Rule) void {
        r.* = .{ .arena = .init(tt.allocator), .canned = .{ .gpa = tt.allocator, .rules = rules } };
        r.e = env.testEnv(r.canned.fetcher(), &r.cfg, t_now);
    }

    fn deinit(r: *Run) void {
        r.canned.deinit();
        r.arena.deinit();
    }

    fn alloc(r: *Run) Allocator {
        return r.arena.allocator();
    }

    fn find(r: *Run, in: FindIn) !jv.Value {
        const res = runFind(&r.e, r.alloc(), in) catch |err| {
            std.debug.print("find_place failed: {s}\n", .{r.e.why});
            return err;
        };
        try tt.expect(!res.is_error);
        return jv.parse(r.alloc(), res.text) orelse error.NotJson;
    }

    fn lastCall(r: *Run) []const u8 {
        return r.canned.calls.items[r.canned.calls.items.len - 1];
    }
};

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, s, part) != null;
}

test "same_names_fold_accents_and_a_question_mark_matches_one_letter" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expect(try sameName(a, "Krakow Glowny", "Kraków G?ówny"));
    try tt.expect(try sameName(a, "Kraków Główny", "KRAKOW  GLOWNY"));
    try tt.expect(try sameName(a, "x", "x"));
    try tt.expect(!try sameName(a, "Krakow Glowny", "Krakow Plaszow"));
    try tt.expect(!try sameName(a, "Krakow", "Krakow Glowny"));
    try tt.expect(!try sameName(a, "Kraków G?ówny", "Kraków Gł"));
}

test "merge_stops_keeps_the_polish_stop_under_a_plain_name" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseTransitous(a, jv.parse(a, fx_ascii).?);
    try tt.expectEqualStrings("de-DELFI_000005100028", parsed[0].id);
    const merged = try mergeStops(a, parsed);
    try tt.expectEqual(parsed.len - 2, merged.len);
    // the group sits where its first member was
    try tt.expectEqualStrings("pl-Polish-Trains_80416", merged[0].id);
    try tt.expectEqualStrings("Krakow Glowny", merged[0].name);
    try tt.expectEqualStrings("Europe/Warsaw", merged[0].tz);
    for (merged) |p| {
        try tt.expect(!std.mem.startsWith(u8, p.id, "de-DELFI_000005100028"));
        try tt.expect(!std.mem.startsWith(u8, p.id, "hu-"));
    }
    // a place that isn't a stop passes as it is
    try tt.expectEqualStrings("Krakow am See", merged[1].name);
    try tt.expectEqualStrings("place", merged[1].kind);
}

test "two_stops_of_one_name_far_apart_stay_two" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = [_]Place{
        .{ .name = "Rondo", .kind = "stop", .id = "pl-a_1", .lat = 50.0, .lon = 19.9 },
        .{ .name = "Rondo", .kind = "stop", .id = "pl-a_2", .lat = 50.0135, .lon = 19.9 },
    };
    try tt.expect(geo.metres(.{ .lat = two[0].lat, .lon = two[0].lon }, .{ .lat = two[1].lat, .lon = two[1].lon }) > 1400);
    try tt.expectEqual(@as(usize, 2), (try mergeStops(a, &two)).len);
    // close together they are one, the one with more modes kept
    const near = [_]Place{
        .{ .name = "Rondo", .kind = "stop", .id = "pl-a_1", .lat = 50.0, .lon = 19.9, .modes = &.{"bus"} },
        .{ .name = "Rondo", .kind = "stop", .id = "pl-a_2", .lat = 50.001, .lon = 19.9, .modes = &.{ "bus", "tram" } },
    };
    const one = try mergeStops(a, &near);
    try tt.expectEqual(@as(usize, 1), one.len);
    try tt.expectEqualStrings("pl-a_2", one[0].id);
}

test "transitous_matches_are_read_with_town_modes_and_kind" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ps = try parseTransitous(a, jv.parse(a, fx_geocode).?);
    try tt.expectEqual(@as(usize, 2), ps.len);
    try tt.expectEqualStrings("Kraków Główny", ps[0].name);
    try tt.expectEqualStrings("stop", ps[0].kind);
    try tt.expectEqualStrings("Kraków", ps[0].town);
    try tt.expectEqualStrings("PL", ps[0].country);
    try tt.expectEqual(@as(usize, 1), ps[0].modes.len);
    try tt.expectEqualStrings("train", ps[0].modes[0]);
    try tt.expectEqualStrings("tram", ps[1].modes[0]);
    try tt.expectEqualStrings("bus", ps[1].modes[1]);
    const rev = try parseTransitous(a, jv.parse(a, fx_reverse).?);
    try tt.expectEqualStrings("place", rev[0].kind);
    try tt.expectEqualStrings("castle", categoryOf("castle_14"));
    try tt.expectEqualStrings("cable car", modeWord("AERIAL_LIFT"));
    try tt.expectEqualStrings("rental", modeWord("RENTAL"));
    try tt.expectEqualStrings("other", modeWord("NEW MODE"));
    try tt.expectError(error.Failed, parseTransitous(a, jv.parse(a, "{}").?));
}

test "nominatim_answers_are_read_in_their_order_with_string_coordinates" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ps = try parseNominatim(a, jv.parse(a, fx_search).?);
    try tt.expectEqual(@as(usize, 2), ps.len);
    // the hill before the castle, as Nominatim sends them
    try tt.expectEqualStrings("node/7834497364", ps[0].id);
    try tt.expectEqualStrings("peak", ps[0].kind);
    try tt.expectEqual(@as(f64, 50.0547467), ps[0].lat);
    try tt.expectEqualStrings("31-003 Kraków", ps[0].address);
    const castle = ps[1];
    try tt.expectEqualStrings("way/785550415", castle.id);
    try tt.expectEqualStrings("Zamek Wawel", castle.name);
    try tt.expectEqualStrings("castle", castle.kind);
    try tt.expectEqual(@as(f64, 19.9351513), castle.lon);
    try tt.expectEqualStrings("PL-12", castle.region_code);
    try tt.expectEqualStrings("Lesser Poland Voivodeship", castle.region);
    try tt.expectEqualStrings("Kraków", castle.town);
    try tt.expectEqualStrings("PL", castle.country);
    try tt.expectEqualStrings("Podzamcze, 31-101 Kraków", castle.address);
    try tt.expectEqualStrings("", castle.local_name);
    // a translated name keeps the local one beside it
    const en = try parseNominatim(a, jv.parse(a, "[{\"osm_type\":\"node\",\"osm_id\":5,\"lat\":\"50.06\",\"lon\":\"19.94\",\"name\":\"Main Square\",\"namedetails\":{\"name\":\"Rynek Główny\"},\"address\":{\"road\":\"Rynek Główny\",\"house_number\":\"1\"}}]").?);
    try tt.expectEqualStrings("Rynek Główny", en[0].local_name);
    try tt.expectEqualStrings("Rynek Główny 1", en[0].address);
    // an address without a name is named by its road
    const addr = try parseNominatim(a, jv.parse(a, "[{\"osm_type\":\"way\",\"osm_id\":6,\"lat\":\"50.06\",\"lon\":\"19.94\",\"name\":\"\",\"address\":{\"road\":\"Floriańska\",\"house_number\":\"12\",\"city\":\"Kraków\"}}]").?);
    try tt.expectEqualStrings("Floriańska 12", addr[0].name);
    try tt.expectError(error.Failed, parseNominatim(a, jv.parse(a, "{\"error\":\"x\"}").?));
}

test "towns_with_no_results_are_none" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqual(@as(usize, 0), (try parseTowns(a, jv.parse(a, fx_none).?)).len);
    const ps = try parseTowns(a, jv.parse(a, fx_zakopane).?);
    try tt.expectEqualStrings("geonames/3080866", ps[0].id);
    try tt.expectEqualStrings("Lesser Poland", ps[0].region);
    try tt.expectEqualStrings("Europe/Warsaw", ps[0].tz);
    try tt.expectEqual(@as(?u64, 27266), ps[0].population);
}

test "resolve_keeps_a_point_and_refuses_a_stop_id" {
    var r: Run = undefined;
    r.init(&.{});
    defer r.deinit();
    const a = r.alloc();
    const p = try resolve(&r.e, a, " 50.0547,19.9353 ", .any, .{});
    try tt.expectEqualStrings("50.0547,19.9353", p.name);
    try tt.expectEqual(@as(f64, 50.0547), p.lat);
    try tt.expectError(error.Failed, resolve(&r.e, a, "pl-Polish-Trains_80416", .any, .{}));
    try tt.expectEqualStrings("pl-Polish-Trains_80416 is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check).", r.e.why);
    try tt.expectError(error.Failed, resolve(&r.e, a, "  ", .town, .{}));
    // nothing was asked
    try tt.expectEqual(@as(usize, 0), r.canned.calls.items.len);
}

test "resolve_takes_the_first_match_of_its_geocoder" {
    var r: Run = undefined;
    r.init(&.{
        .{ .op = "nominatim.search", .has = "Wawel", .body = fx_search },
        .{ .op = "nominatim.search", .body = "[]" },
        .{ .op = "nominatim.lookup", .body = fx_lookup },
        .{ .op = "open_meteo_geo.search", .has = "Zakopane", .body = fx_zakopane },
        .{ .op = "open_meteo_geo.search", .body = fx_none },
    });
    defer r.deinit();
    const a = r.alloc();
    const hill = try resolve(&r.e, a, "Wawel, Kraków", .any, .{});
    try tt.expectEqualStrings("Wawel", hill.name);
    try tt.expectEqualStrings("GET nominatim /search?q=Wawel%2C%20Krak%C3%B3w&format=jsonv2&addressdetails=1&namedetails=1&limit=5&accept-language=en", r.lastCall());
    const castle = try resolve(&r.e, a, "way/785550415", .town, .{});
    try tt.expectEqualStrings("Zamek Wawel", castle.name);
    try tt.expectEqualStrings("GET nominatim /lookup?osm_ids=W785550415&format=jsonv2&addressdetails=1&namedetails=1&accept-language=en", r.lastCall());
    const town = try resolve(&r.e, a, "Zakopane", .town, .{ .country = "pl", .limit = 5 });
    try tt.expectEqualStrings("Europe/Warsaw", town.tz);
    try tt.expectEqualStrings("GET open_meteo_geo /v1/search?name=Zakopane&count=5&language=en&format=json&countryCode=PL", r.lastCall());
    try tt.expectError(error.Failed, resolve(&r.e, a, "Atlantis", .town, .{}));
    try tt.expectEqualStrings("No place found for \"Atlantis\".", r.e.why);
    try tt.expectError(error.Failed, resolve(&r.e, a, "Nowhere", .any, .{}));
    try tt.expectEqualStrings("No place found for \"Nowhere\".", r.e.why);
}

test "point_info_asks_at_two_decimals_and_region_at_five" {
    var r: Run = undefined;
    r.init(&.{
        .{ .op = "transitous.reverse", .has = "place=50.05,19.94&", .body = fx_reverse },
        .{ .op = "transitous.reverse", .body = "[]" },
        .{ .op = "nominatim.reverse", .has = "lat=48.13720", .body = fx_nom_reverse },
        .{ .op = "nominatim.reverse", .body = "{\"error\":\"Unable to geocode\"}" },
    });
    defer r.deinit();
    const a = r.alloc();
    const info = try pointInfo(&r.e, a, .{ .lat = 50.0547, .lon = 19.9353 });
    try tt.expectEqualStrings("GET transitous /api/v1/reverse-geocode?place=50.05,19.94&numResults=1", r.lastCall());
    try tt.expectEqualStrings("Europe/Warsaw", info.tz);
    try tt.expectEqualStrings("PL", info.country);
    const sea = try pointInfo(&r.e, a, .{ .lat = 0.5, .lon = -30.5 });
    try tt.expectEqualStrings("", sea.tz);
    try tt.expectEqualStrings("", sea.country);
    const by = try regionAt(&r.e, a, .{ .lat = 48.1372, .lon = 11.5755 });
    try tt.expectEqualStrings("DE-BY", by.?);
    try tt.expectEqualStrings("GET nominatim /reverse?lat=48.13720&lon=11.57550&zoom=5&format=jsonv2&addressdetails=1", r.lastCall());
    try tt.expect(try regionAt(&r.e, a, .{ .lat = 0.5, .lon = -30.5 }) == null);
}

test "a_failing_geocoder_is_said_in_one_sentence" {
    var r: Run = undefined;
    r.init(&.{
        .{ .op = "transitous.reverse", .body = "", .status = 503, .content_type = "text/html" },
        .{ .op = "nominatim.search", .body = "{\"error\":\"x\"}" },
    });
    defer r.deinit();
    const a = r.alloc();
    try tt.expectError(error.Failed, pointInfo(&r.e, a, .{ .lat = 50, .lon = 20 }));
    try tt.expectEqualStrings("Transitous answered HTTP 503.", r.e.why);
    try tt.expectError(error.Failed, resolve(&r.e, a, "Wawel", .any, .{}));
    try tt.expectEqualStrings("Nominatim's answer couldn't be read.", r.e.why);
}

test "find_place_stops_merged_and_cut_to_the_limit" {
    var r: Run = undefined;
    r.init(&.{.{ .op = "transitous.geocode", .body = fx_geocode }});
    defer r.deinit();
    const v = try r.find(.{ .query = "Kraków Główny", .kind = "stop", .limit = 1 });
    try tt.expectEqualStrings("GET transitous /api/v1/geocode?text=Krak%C3%B3w%20G%C5%82%C3%B3wny&type=STOP&numResults=2&language=en", r.lastCall());
    try tt.expectEqualStrings("stop", jv.str(jv.get(v, "kind")).?);
    const places = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 1), places.len);
    try tt.expectEqualStrings("pl-Polish-Trains_80416", jv.str(jv.get(places[0], "id")).?);
    try tt.expectEqualStrings("Europe/Warsaw", jv.str(jv.get(places[0], "tz")).?);
    try tt.expectEqualStrings("Kraków", jv.str(jv.get(places[0], "town")).?);
    try tt.expectEqual(@as(f64, 50.06862), jv.num(jv.get(places[0], "lat")).?);
    try tt.expectEqualStrings("[\"train\"]", try out.json(r.alloc(), jv.get(places[0], "modes").?));
    try tt.expectEqualStrings(out.src_transitous, jv.str(jv.get(v, "source")).?);
    // the exact shape of the spec's example
    const all = try r.find(.{ .query = "Kraków Główny", .kind = "stop" });
    try tt.expectEqual(@as(usize, 2), jv.arr(jv.get(all, "places")).?.len);
    try tt.expect(has(try out.json(r.alloc(), all), "{\"name\":\"Kraków Główny\",\"kind\":\"stop\",\"id\":\"pl-Polish-Trains_80416\",\"lat\":50.06862,\"lon\":19.9478,\"town\":\"Kraków\",\"country\":\"PL\",\"tz\":\"Europe/Warsaw\",\"modes\":[\"train\"]}"));
    // another country's stops are dropped
    const de = try r.find(.{ .query = "Kraków Główny", .kind = "stop", .country = "de" });
    try tt.expectEqual(@as(usize, 0), jv.arr(jv.get(de, "places")).?.len);
    try tt.expectEqualStrings("Nothing found for \"Kraków Główny\". Try another spelling, or add the town.", jv.str(jv.get(de, "note")).?);
}

test "find_place_any_near_a_name_asks_nominatim_twice" {
    var r: Run = undefined;
    r.init(&.{
        .{ .op = "nominatim.search", .has = "q=Wawel", .body = fx_search },
        .{ .op = "nominatim.search", .has = "q=Krak", .body = @embedFile("testdata/nominatim.search.city.json") },
    });
    defer r.deinit();
    const v = try r.find(.{ .query = "Wawel", .near = "Kraków", .country = "pl", .limit = 2 });
    try tt.expectEqual(@as(usize, 2), r.canned.calls.items.len);
    try tt.expectEqualStrings("GET nominatim /search?q=Wawel&format=jsonv2&addressdetails=1&namedetails=1&limit=2&accept-language=en&countrycodes=pl&viewbox=19.63686,50.26195,20.23686,49.86195", r.lastCall());
    const places = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqualStrings("way/785550415", jv.str(jv.get(places[1], "id")).?);
    try tt.expectEqualStrings("PL-12", jv.str(jv.get(places[1], "region_code")).?);
    try tt.expectEqualStrings("Podzamcze, 31-101 Kraków", jv.str(jv.get(places[1], "address")).?);
    try tt.expect(jv.get(places[1], "tz") == null);
    try tt.expect(jv.get(places[1], "local_name") == null);
    try tt.expectEqualStrings(out.src_nominatim, jv.str(jv.get(v, "source")).?);
}

test "find_place_towns_with_the_stop_bias_and_osm_ids" {
    var r: Run = undefined;
    r.init(&.{
        .{ .op = "open_meteo_geo.search", .body = fx_towns },
        .{ .op = "transitous.geocode", .body = fx_geocode },
        .{ .op = "nominatim.lookup", .body = fx_lookup },
    });
    defer r.deinit();
    const v = try r.find(.{ .query = "Krakow", .kind = "town" });
    const places = jv.arr(jv.get(v, "places")).?;
    try tt.expectEqual(@as(usize, 3), places.len);
    try tt.expectEqualStrings("geonames/3094802", jv.str(jv.get(places[0], "id")).?);
    try tt.expectEqual(@as(i64, 816614), jv.int(jv.get(places[0], "population")).?);
    try tt.expectEqualStrings(out.src_open_meteo_geo, jv.str(jv.get(v, "source")).?);
    // near a point: the nearest town first, and nothing asked for the point
    const near = try r.find(.{ .query = "Krakow", .kind = "town", .near = "53.6,12.3" });
    try tt.expectEqualStrings("Krakow am See", jv.str(jv.at(near, &.{ "places", "0", "name" })).?);
    // stops near a point are biased to it
    _ = try r.find(.{ .query = "Kraków Główny", .kind = "stop", .near = "50.06,19.94" });
    try tt.expect(has(r.lastCall(), "&numResults=10&language=en&place=50.06000,19.94000&placeBias=5"));
    // an OSM id is looked up
    const id = try r.find(.{ .query = "way/785550415" });
    try tt.expectEqualStrings("Zamek Wawel", jv.str(jv.at(id, &.{ "places", "0", "name" })).?);
    try tt.expectEqualStrings(out.src_nominatim, jv.str(jv.get(id, "source")).?);
}

test "find_place_refuses_what_it_cant_use" {
    var r: Run = undefined;
    r.init(&.{});
    defer r.deinit();
    const a = r.alloc();
    const cases = [_]struct { in: FindIn, why: []const u8 }{
        .{ .in = .{ .query = " " }, .why = "find_place needs query." },
        .{ .in = .{ .query = "Wawel", .kind = "sight" }, .why = "find_place: kind is any, stop or town." },
        .{ .in = .{ .query = "Wawel", .limit = 9 }, .why = "find_place: limit is a whole number from 1 to 8." },
        .{ .in = .{ .query = "Wawel", .limit = 0 }, .why = "find_place: limit is a whole number from 1 to 8." },
        .{ .in = .{ .query = "Wawel", .country = "Poland" }, .why = "find_place: country is a two-letter code, as PL." },
        .{ .in = .{ .query = "pl-Polish-Trains_80416", .kind = "stop" }, .why = "pl-Polish-Trains_80416 is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check)." },
    };
    for (cases) |c| {
        try tt.expectError(error.Failed, runFind(&r.e, a, c.in));
        try tt.expectEqualStrings(c.why, r.e.why);
    }
    try tt.expectEqual(@as(usize, 0), r.canned.calls.items.len);
}

test "find_place_fits_its_answer" {
    var r: Run = undefined;
    r.init(&.{.{ .op = "open_meteo_geo.search", .body = fx_towns }});
    defer r.deinit();
    r.cfg.max_output = 400;
    const v = try r.find(.{ .query = "Krakow", .kind = "town" });
    const shown_n = jv.arr(jv.get(v, "places")).?.len;
    try tt.expect(shown_n >= 1 and shown_n < 3);
    try tt.expectEqual(@as(i64, @intCast(3 - shown_n)), jv.int(jv.get(v, "more")).?);
}
