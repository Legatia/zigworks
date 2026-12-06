//! planmcp's optional config file (INI): the language of names, the size
//! an answer may take, a contact for the User-Agent, and each source's
//! server. planmcp needs no file: without one, these defaults hold.
//!
//!   [planmcp]
//!   language = en          ; names in answers where a source has a choice
//!   max_output = 12000     ; bytes an answer may take, 2000 to 16000
//!   contact =              ; added to the User-Agent, as a page of yours
//!
//!   [sources]
//!   transitous = https://api.transitous.org
//!   overpass = https://ovp.dresel.systems/api/interpreter, https://maps.vk.com/osm/tools/overpass/api/interpreter
//!   wikivoyage = https://{lang}.wikivoyage.org
//!   ... (one key per source)
//!
//! The file holds no secrets.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const fetch = @import("fetch.zig");

pub const Config = struct {
    language: []const u8 = "en",
    max_output: u32 = 12000,
    contact: []const u8 = "",
    transitous: []const u8 = "https://api.transitous.org",
    osrm: []const u8 = "https://routing.openstreetmap.de",
    overpass: []const []const u8 = &.{ "https://ovp.dresel.systems/api/interpreter", "https://maps.vk.com/osm/tools/overpass/api/interpreter" },
    nominatim: []const u8 = "https://nominatim.openstreetmap.org",
    open_meteo: []const u8 = "https://api.open-meteo.com",
    open_meteo_geo: []const u8 = "https://geocoding-api.open-meteo.com",
    wikivoyage: []const u8 = "https://{lang}.wikivoyage.org",
    wikipedia: []const u8 = "https://{lang}.wikipedia.org",
    wikidata: []const u8 = "https://www.wikidata.org",
    nager: []const u8 = "https://date.nager.at",
    /// Where the config file was, for messages; "" without one.
    path: []const u8 = "",

    /// A source's server as the file has it ("{lang}" not filled in); for
    /// overpass, the first of its list.
    pub fn base(c: *const Config, source: fetch.Source) []const u8 {
        return switch (source) {
            .transitous => c.transitous,
            .osrm => c.osrm,
            .overpass => if (c.overpass.len > 0) c.overpass[0] else "",
            .nominatim => c.nominatim,
            .open_meteo => c.open_meteo,
            .open_meteo_geo => c.open_meteo_geo,
            .wikivoyage => c.wikivoyage,
            .wikipedia => c.wikipedia,
            .wikidata => c.wikidata,
            .nager => c.nager,
        };
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

/// 2 or 3 lower-case letters: a language code, safe in a host name.
pub fn isLang(s: []const u8) bool {
    if (s.len < 2 or s.len > 3) return false;
    for (s) |ch| if (ch < 'a' or ch > 'z') return false;
    return true;
}

/// `template` with "{lang}" replaced by `lang` (checked with isLang).
pub fn fillLang(a: Allocator, template: []const u8, lang: []const u8) error{ BadLang, OutOfMemory }![]const u8 {
    if (std.mem.indexOf(u8, template, "{lang}") == null) return template;
    if (!isLang(lang)) return error.BadLang;
    return std.mem.replaceOwned(u8, a, template, "{lang}", lang);
}

fn bad(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// https://HOST[:PORT][/PATH], or http:// to 127.0.0.1 or localhost; no
/// query, no user, no spaces. (The host may hold "{lang}".)
fn goodUrl(url: []const u8) bool {
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, url, "https://")) {
        rest = url[8..];
    } else if (thisComputer(url)) {
        rest = url[7..];
    } else return false;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    if (slash == 0) return false;
    for (rest) |ch| if (ch <= ' ' or ch >= 0x7f or ch == '@' or ch == '?' or ch == '#' or ch == '\\') return false;
    return true;
}

/// `http://127.0.0.1` or `http://localhost`, then a port, a path or
/// nothing: `http://127.0.0.1.example.com` is another computer.
fn thisComputer(url: []const u8) bool {
    for ([_][]const u8{ "http://127.0.0.1", "http://localhost" }) |host| {
        if (!std.mem.startsWith(u8, url, host)) continue;
        if (url.len == host.len or url[host.len] == ':' or url[host.len] == '/') return true;
    }
    return false;
}

const source_keys = [_][]const u8{ "transitous", "osrm", "overpass", "nominatim", "open_meteo", "open_meteo_geo", "wikivoyage", "wikipedia", "wikidata", "nager" };

pub fn parse(a: Allocator, text: []const u8, diag: *Diag) !Config {
    var bad_line: usize = 0;
    const entries = ini.parse(a, text, &bad_line) catch return bad(diag, bad_line, "not a [section] or a key = value line");
    var c: Config = .{};
    for (entries) |e| {
        if (eql(e.section, "planmcp") and e.name.len == 0) {
            if (eql(e.key, "language")) {
                if (!isLang(e.value)) return bad(diag, e.line, "language is 2 or 3 lower-case letters, as en or pl");
                c.language = e.value;
            } else if (eql(e.key, "max_output")) {
                const n = std.fmt.parseInt(u32, e.value, 10) catch 0;
                if (n < 2000 or n > 16000) return bad(diag, e.line, "max_output is a whole number from 2000 to 16000");
                c.max_output = n;
            } else if (eql(e.key, "contact")) {
                if (e.value.len > 100 or std.mem.indexOfAny(u8, e.value, "();") != null) return bad(diag, e.line, "contact is one line of at most 100 bytes, without (, ) or ;");
                for (e.value) |ch| if (ch < ' ' or ch == 0x7f) return bad(diag, e.line, "contact is one line of at most 100 bytes, without (, ) or ;");
                c.contact = e.value;
            } else return bad(diag, e.line, try std.fmt.allocPrint(a, "[planmcp] has no setting {s}", .{e.key}));
        } else if (eql(e.section, "sources") and e.name.len == 0) {
            const known = for (source_keys) |k| {
                if (eql(k, e.key)) break true;
            } else false;
            if (!known) return bad(diag, e.line, try std.fmt.allocPrint(a, "[sources] has no setting {s}", .{e.key}));
            const refused = try std.fmt.allocPrint(a, "{s} is https://..., or http:// to this computer only.", .{e.key});
            if (eql(e.key, "overpass")) {
                var list: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, e.value, ',');
                while (it.next()) |raw| {
                    const u = std.mem.trim(u8, raw, " \t");
                    if (u.len == 0) continue;
                    if (!goodUrl(u)) return bad(diag, e.line, refused);
                    try list.append(a, u);
                }
                if (list.items.len == 0) return bad(diag, e.line, "overpass is a list of servers, separated by commas");
                c.overpass = list.items;
                continue;
            }
            if (!goodUrl(e.value)) return bad(diag, e.line, refused);
            const v = std.mem.trimEnd(u8, e.value, "/");
            if (eql(e.key, "transitous")) c.transitous = v else if (eql(e.key, "osrm")) c.osrm = v else if (eql(e.key, "nominatim")) c.nominatim = v else if (eql(e.key, "open_meteo")) c.open_meteo = v else if (eql(e.key, "open_meteo_geo")) c.open_meteo_geo = v else if (eql(e.key, "wikivoyage")) c.wikivoyage = v else if (eql(e.key, "wikipedia")) c.wikipedia = v else if (eql(e.key, "wikidata")) c.wikidata = v else if (eql(e.key, "nager")) c.nager = v;
        } else {
            const section = if (e.name.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ e.section, e.name }) else e.section;
            if (section.len == 0) return bad(diag, e.line, "a setting before [planmcp] or [sources]");
            return bad(diag, e.line, try std.fmt.allocPrint(a, "no section [{s}]: the file has [planmcp] and [sources]", .{section}));
        }
    }
    return c;
}

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, text, diag);
    c.path = path;
    return c;
}

// ---- tests ----

const tt = std.testing;

test "the_defaults" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const c = try parse(arena.allocator(), "; nothing set\n", &d);
    try tt.expectEqualStrings("en", c.language);
    try tt.expectEqual(@as(u32, 12000), c.max_output);
    try tt.expectEqualStrings("", c.contact);
    try tt.expectEqualStrings("https://api.transitous.org", c.transitous);
    try tt.expectEqual(@as(usize, 2), c.overpass.len);
    try tt.expectEqualStrings("https://ovp.dresel.systems/api/interpreter", c.base(.overpass));
    try tt.expectEqualStrings("https://{lang}.wikivoyage.org", c.base(.wikivoyage));
}

test "every_key_read" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const c = try parse(a,
        \\[planmcp]
        \\language = pl
        \\max_output = 8000
        \\contact = https://example.com/planner
        \\[sources]
        \\transitous = http://127.0.0.1:8080
        \\osrm = https://osrm.example.com/
        \\overpass = https://ovp.example.com/api/interpreter , http://localhost:12345/api/interpreter
        \\nominatim = https://nominatim.example.com
        \\open_meteo = https://meteo.example.com
        \\open_meteo_geo = https://geo.example.com
        \\wikivoyage = https://{lang}.voyage.example.com
        \\wikipedia = https://{lang}.wiki.example.com
        \\wikidata = https://data.example.com
        \\nager = https://holidays.example.com
        \\
    , &d);
    try tt.expectEqualStrings("pl", c.language);
    try tt.expectEqual(@as(u32, 8000), c.max_output);
    try tt.expectEqualStrings("https://example.com/planner", c.contact);
    try tt.expectEqualStrings("http://127.0.0.1:8080", c.transitous);
    try tt.expectEqualStrings("https://osrm.example.com", c.osrm);
    try tt.expectEqual(@as(usize, 2), c.overpass.len);
    try tt.expectEqualStrings("http://localhost:12345/api/interpreter", c.overpass[1]);
    try tt.expectEqualStrings("https://nominatim.example.com", c.nominatim);
    try tt.expectEqualStrings("https://meteo.example.com", c.open_meteo);
    try tt.expectEqualStrings("https://geo.example.com", c.open_meteo_geo);
    try tt.expectEqualStrings("https://pl.voyage.example.com", try fillLang(a, c.wikivoyage, "pl"));
    try tt.expectEqualStrings("https://{lang}.wiki.example.com", c.wikipedia);
    try tt.expectEqualStrings("https://data.example.com", c.wikidata);
    try tt.expectEqualStrings("https://holidays.example.com", c.nager);
    try tt.expectError(error.BadLang, fillLang(a, c.wikipedia, "e.n"));
}

test "unknown_keys_and_sections_are_named_with_their_line" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    try tt.expectError(error.BadConfig, parse(a, "[sources]\ntransitous = https://api.transitous.org\nmaps = https://x.example.com\n", &d));
    try tt.expectEqual(@as(usize, 3), d.line);
    try tt.expectEqualStrings("[sources] has no setting maps", d.what);
    try tt.expectError(error.BadConfig, parse(a, "[planmcp]\nhome = 50.06,19.94\n", &d));
    try tt.expectEqualStrings("[planmcp] has no setting home", d.what);
    try tt.expectError(error.BadConfig, parse(a, "[other]\nx = 1\n", &d));
    try tt.expectEqualStrings("no section [other]: the file has [planmcp] and [sources]", d.what);
    try tt.expectError(error.BadConfig, parse(a, "[planmcp]\nlanguage = EN\n", &d));
    try tt.expectError(error.BadConfig, parse(a, "[planmcp]\nmax_output = 20000\n", &d));
    try tt.expectError(error.BadConfig, parse(a, "[planmcp]\ncontact = me (home)\n", &d));
}

test "http_to_another_host_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    try tt.expectError(error.BadConfig, parse(a, "[sources]\ntransitous = http://example.org\n", &d));
    try tt.expectEqual(@as(usize, 2), d.line);
    try tt.expectEqualStrings("transitous is https://..., or http:// to this computer only.", d.what);
    for ([_][]const u8{ "http://127.0.0.1.example.com", "http://localhostx", "ftp://example.org", "https://", "https://user@example.org", "https://example.org/x?y=1" }) |u| {
        try tt.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[sources]\nnominatim = {s}\n", .{u}), &d));
    }
    try tt.expectError(error.BadConfig, parse(a, "[sources]\noverpass = https://ok.example.com, http://bad.example.com\n", &d));
    try tt.expectEqualStrings("overpass is https://..., or http:// to this computer only.", d.what);
}
