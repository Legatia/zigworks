//! Points on the earth: `lat,lon` read and written, distances, and the
//! forms of OpenStreetMap ids and transit stop ids.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Point = struct { lat: f64, lon: f64 };

/// "50.0614,19.9366" (spaces allowed); null when not that, or out of range.
pub fn parsePoint(text: []const u8) ?Point {
    const comma = std.mem.indexOfScalar(u8, text, ',') orelse return null;
    const lat = decimal(std.mem.trim(u8, text[0..comma], " \t")) orelse return null;
    const lon = decimal(std.mem.trim(u8, text[comma + 1 ..], " \t")) orelse return null;
    if (lat < -90 or lat > 90 or lon < -180 or lon > 180) return null;
    return .{ .lat = lat, .lon = lon };
}

/// A decimal number: an optional sign, digits, an optional point and
/// digits. No exponent, no inf or nan.
fn decimal(s: []const u8) ?f64 {
    if (s.len == 0 or s.len > 24) return null;
    var i: usize = 0;
    if (s[0] == '-' or s[0] == '+') i = 1;
    var digits: usize = 0;
    var point = false;
    while (i < s.len) : (i += 1) {
        if (std.ascii.isDigit(s[i])) {
            digits += 1;
        } else if (s[i] == '.' and !point) {
            point = true;
        } else return null;
    }
    if (digits == 0) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Metres between two points (haversine, R = 6371008.8).
pub fn metres(p: Point, q: Point) f64 {
    const r = 6371008.8;
    const rad = std.math.pi / 180.0;
    const dlat = (q.lat - p.lat) * rad;
    const dlon = (q.lon - p.lon) * rad;
    const h = std.math.pow(f64, @sin(dlat / 2), 2) + @cos(p.lat * rad) * @cos(q.lat * rad) * std.math.pow(f64, @sin(dlon / 2), 2);
    return 2 * r * std.math.asin(@min(1.0, @sqrt(h)));
}

/// "50.06140,19.93660"
pub fn fmtPoint(a: Allocator, p: Point) ![]const u8 {
    return std.fmt.allocPrint(a, "{d:.5},{d:.5}", .{ round5(p.lat), round5(p.lon) });
}

/// Rounded for output: 5 decimals, then + 0.0 (no -0).
pub fn round5(x: f64) f64 {
    return @round(x * 100000.0) / 100000.0 + 0.0;
}

threadlocal var osm_buf: [24]u8 = undefined;

/// "node/123", "way/123", "relation/123" -> the Nominatim lookup form
/// ("N123", "W123", "R123"); null when not an OSM id. The answer is valid
/// until the next call on this thread: copy it to keep it.
pub fn osmId(text: []const u8) ?[]const u8 {
    const forms = [_]struct { prefix: []const u8, letter: u8 }{
        .{ .prefix = "node/", .letter = 'N' },
        .{ .prefix = "way/", .letter = 'W' },
        .{ .prefix = "relation/", .letter = 'R' },
    };
    for (forms) |f| {
        if (!std.mem.startsWith(u8, text, f.prefix)) continue;
        const n = text[f.prefix.len..];
        if (n.len == 0 or n.len > 20) return null;
        for (n) |ch| if (!std.ascii.isDigit(ch)) return null;
        osm_buf[0] = f.letter;
        @memcpy(osm_buf[1 .. 1 + n.len], n);
        return osm_buf[0 .. 1 + n.len];
    }
    return null;
}

/// Section 3.1's stop id form: no spaces, contains `_`, starts with two
/// lower-case letters and `-` ("pl-Polish-Trains_80416").
pub fn isStopId(text: []const u8) bool {
    if (text.len < 4 or text.len > 200) return false;
    if (!std.ascii.isLower(text[0]) or !std.ascii.isLower(text[1]) or text[2] != '-') return false;
    if (std.mem.indexOfScalar(u8, text, '_') == null) return false;
    for (text) |ch| if (ch <= ' ' or ch == 0x7f) return false;
    return true;
}

/// Latitude 34..72 and longitude -25..45.
pub fn inEurope(p: Point) bool {
    return p.lat >= 34 and p.lat <= 72 and p.lon >= -25 and p.lon <= 45;
}

// ---- tests ----

const tt = std.testing;

test "points_in_their_forms_and_ranges" {
    const p = parsePoint("50.0547,19.9353").?;
    try tt.expectEqual(@as(f64, 50.0547), p.lat);
    try tt.expectEqual(@as(f64, 19.9353), p.lon);
    const q = parsePoint(" -33.9 , 151 ").?;
    try tt.expectEqual(@as(f64, -33.9), q.lat);
    try tt.expectEqual(@as(f64, 151), q.lon);
    try tt.expect(parsePoint("91,0") == null);
    try tt.expect(parsePoint("0,181") == null);
    try tt.expect(parsePoint("Kraków, Poland") == null);
    try tt.expect(parsePoint("50.1") == null);
    try tt.expect(parsePoint("1e1,2") == null);
    try tt.expect(parsePoint("nan,2") == null);
    try tt.expect(parsePoint(",") == null);
}

test "wawel_castle_to_krakow_glowny_in_a_straight_line" {
    // (the spec says about 1600 m; these two points are 1.63 km apart
    // north to south and 0.9 km east to west: about 1860 m)
    const m = metres(.{ .lat = 50.05394, .lon = 19.93515 }, .{ .lat = 50.06862, .lon = 19.9478 });
    try tt.expectApproxEqRel(@as(f64, 1860), m, 0.02);
    try tt.expectEqual(@as(f64, 0), metres(.{ .lat = 1, .lon = 2 }, .{ .lat = 1, .lon = 2 }));
}

test "points_are_written_with_five_decimals_and_no_minus_zero" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    try tt.expectEqualStrings("50.06140,19.93660", try fmtPoint(arena.allocator(), .{ .lat = 50.0614, .lon = 19.9366 }));
    try tt.expectEqual(@as(f64, 50.06862), round5(50.068621));
    try tt.expect(!std.math.signbit(round5(-0.000001)));
}

test "osm_ids_and_stop_ids_by_form" {
    try tt.expectEqualStrings("W785550415", osmId("way/785550415").?);
    try tt.expectEqualStrings("N7834497364", osmId("node/7834497364").?);
    try tt.expectEqualStrings("R449696", osmId("relation/449696").?);
    try tt.expect(osmId("way/") == null);
    try tt.expect(osmId("way/12a") == null);
    try tt.expect(osmId("Wawel") == null);
    try tt.expect(isStopId("pl-Polish-Trains_80416"));
    try tt.expect(isStopId("pl-ZTP-Kraków-A_9171"));
    try tt.expect(isStopId("pl-ZTP-Kraków-T_stop_222_35719"));
    try tt.expect(!isStopId("Kraków Główny"));
    try tt.expect(!isStopId("PL-Polish_1"));
    try tt.expect(!isStopId("pl-nounderscore"));
    try tt.expect(inEurope(.{ .lat = 50.06, .lon = 19.94 }));
    try tt.expect(!inEurope(.{ .lat = 40.7, .lon = -74 }));
}
