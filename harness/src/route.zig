//! The router: which place answers a model call, by plain rules.
//!
//! config.ini's `[route]` section lists places (`PROVIDER:MODEL`, each the
//! owner's `own` or `hosted`) and rules that pick among them from facts
//! harness already has about a run. Nothing here calls a model or reads a
//! file: `decide` is a function of the table and the facts. `Hide` replaces
//! listed values with placeholders before a hosted call and puts them back
//! in the reply. It is string matching, not understanding.
//!
//! Spec: docs/superpowers/specs/2026-12-03-harness-router-design.md
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The most places a list holds.
pub const max_places = 8;
/// The most `hide =` values.
pub const max_hide = 64;
/// Values shorter than this are not hidden: too likely to be ordinary text.
pub const min_hide = 3;

pub const Kind = enum { own, hosted };

pub const Place = struct {
    /// As written: `PROVIDER:MODEL`.
    value: []const u8,
    provider: []const u8,
    model: []const u8,
    kind: Kind,
    /// The most input tokens it takes; 0: not stated.
    context: u32 = 0,
};

/// A rule's value: the places in the order written, own places only, or
/// hosted places first.
pub const Pick = enum { listed, own, hosted };

pub const Table = struct {
    places: []const Place = &.{},
    outside: Pick = .listed,
    unattended: Pick = .listed,
    owner: Pick = .listed,
    member: Pick = .listed,
    room: Pick = .listed,
    /// Literal values replaced before a hosted call.
    hide: []const []const u8 = &.{},
    /// The people file's names, mail addresses and phone numbers too.
    hide_people: bool = false,

    /// Whether config.ini has places: without any, nothing is routed.
    pub fn on(t: *const Table) bool {
        return t.places.len > 0;
    }

    pub fn hasOwn(t: *const Table) bool {
        for (t.places) |p| if (p.kind == .own) return true;
        return false;
    }

    pub fn hasHosted(t: *const Table) bool {
        for (t.places) |p| if (p.kind == .hosted) return true;
        return false;
    }

    /// Whether provider `name` is one of the owner's: an own place names it.
    pub fn ownProvider(t: *const Table, name: []const u8) bool {
        for (t.places) |p| if (p.kind == .own and std.mem.eql(u8, p.provider, name)) return true;
        return false;
    }

    pub fn hides(t: *const Table) bool {
        return t.hide.len > 0 or t.hide_people;
    }

    /// The first own place's value; "" when there is none.
    pub fn firstOwn(t: *const Table) []const u8 {
        for (t.places) |p| if (p.kind == .own) return p.value;
        return "";
    }
};

pub const ParseError = error{ BadRoute, OutOfMemory };

pub const reason = "[route]: place = PROVIDER:MODEL own|hosted [context=N] (at most 8, in the order tried; PROVIDER is a preset or a [provider NAME] section with api = anthropic or openai; a provider is own or hosted, not both); outside, unattended, owner, member and room = listed, own or hosted; hide = values separated by commas (at most 64, each 3 bytes or more; needs a place); hide_people = on or off";

/// The `[route]` section's lines, as config.ini's reader hands them over.
pub const Lines = struct {
    table: Table = .{},
    places: std.ArrayList(Place) = .empty,
    hide: std.ArrayList([]const u8) = .empty,

    pub fn line(b: *Lines, arena: Allocator, key: []const u8, value: []const u8) ParseError!void {
        if (std.mem.eql(u8, key, "place")) {
            if (b.places.items.len == max_places) return error.BadRoute;
            const p = try parsePlace(value);
            for (b.places.items) |o| {
                if (std.mem.eql(u8, o.value, p.value)) return error.BadRoute;
                if (std.mem.eql(u8, o.provider, p.provider) and o.kind != p.kind) return error.BadRoute;
            }
            try b.places.append(arena, p);
            return;
        }
        if (std.mem.eql(u8, key, "hide")) {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |raw| {
                const v = std.mem.trim(u8, raw, " \t");
                if (v.len == 0) continue;
                if (v.len < min_hide or b.hide.items.len == max_hide) return error.BadRoute;
                try b.hide.append(arena, v);
            }
            return;
        }
        if (std.mem.eql(u8, key, "hide_people")) {
            b.table.hide_people = parseOnOff(value) orelse return error.BadRoute;
            return;
        }
        const pick = std.meta.stringToEnum(Pick, value) orelse return error.BadRoute;
        inline for (.{ "outside", "unattended", "owner", "member", "room" }) |name| {
            if (std.mem.eql(u8, key, name)) {
                @field(b.table, name) = pick;
                return;
            }
        }
        return error.BadRoute;
    }

    /// The table, once every line is in. Rules or hiding without a place
    /// are refused: they would do nothing, silently.
    pub fn finish(b: *Lines) ParseError!Table {
        var t = b.table;
        t.places = b.places.items;
        t.hide = b.hide.items;
        const rules_set = t.outside != .listed or t.unattended != .listed or t.owner != .listed or t.member != .listed or t.room != .listed;
        if (t.places.len == 0 and (t.hides() or rules_set)) return error.BadRoute;
        return t;
    }
};

fn parseOnOff(v: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(v, "on") or std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (std.ascii.eqlIgnoreCase(v, "off") or std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return null;
}

/// "local:llama3.1:8b own context=8000".
pub fn parsePlace(text: []const u8) ParseError!Place {
    var it = std.mem.tokenizeAny(u8, text, " \t");
    const value = it.next() orelse return error.BadRoute;
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadRoute;
    if (colon == 0 or colon + 1 == value.len) return error.BadRoute;
    const kind = std.meta.stringToEnum(Kind, it.next() orelse return error.BadRoute) orelse return error.BadRoute;
    var p: Place = .{ .value = value, .provider = value[0..colon], .model = value[colon + 1 ..], .kind = kind };
    if (it.next()) |more| {
        const pre = "context=";
        if (!std.mem.startsWith(u8, more, pre)) return error.BadRoute;
        p.context = std.fmt.parseInt(u32, more[pre.len..], 10) catch return error.BadRoute;
        if (p.context == 0) return error.BadRoute;
    }
    if (it.next() != null) return error.BadRoute;
    return p;
}

// ---- the decision ----

pub const Who = enum { owner, member, room, other };

/// What started a run (`owner`, `member:NAME`, `room:NAME`, …) as the
/// rules see it.
pub fn whoOf(by: []const u8) Who {
    const kind = by[0 .. std.mem.indexOfScalar(u8, by, ':') orelse by.len];
    if (std.mem.eql(u8, kind, "owner")) return .owner;
    if (std.mem.eql(u8, kind, "member")) return .member;
    if (std.mem.eql(u8, kind, "room")) return .room;
    return .other;
}

/// Whether the call's model was named for it.
pub const Named = enum {
    /// `[model] model`: the router picks.
    none,
    /// A definition's own `model`.
    definition,
    /// `worker_model`, `memory_model` or another setting.
    setting,
};

pub const Facts = struct {
    private: bool = false,
    outside: bool = false,
    unattended: bool = false,
    who: Who = .owner,
    named: Named = .none,
    /// The provider of the named model.
    named_provider: []const u8 = "",
    /// The request's estimated size.
    tokens: u64 = 0,
};

pub const Decision = struct {
    /// The places to try, as indexes into the table's list, in order.
    order: [max_places]u8 = undefined,
    n: u8 = 0,
    /// The rule that decided: `private`, `outside`, `unattended`, `owner`,
    /// `member`, `room`, `order`, `definition` or `setting`.
    rule: []const u8 = "order",
    /// No hosted place may answer.
    own_only: bool = false,
    /// The named model answers; no place is tried.
    keep: bool = false,
    /// Allowed places left out as too small for the request.
    small: [max_places]u8 = undefined,
    n_small: u8 = 0,
    /// No allowed place states a limit large enough: the largest is tried.
    none_fits: bool = false,

    pub fn list(d: *const Decision) []const u8 {
        return d.order[0..d.n];
    }

    pub fn tooSmall(d: *const Decision) []const u8 {
        return d.small[0..d.n_small];
    }
};

/// The request's estimated tokens: its bytes divided by 3, rounded up.
pub fn estimate(bytes: usize) u64 {
    return (bytes + 2) / 3;
}

/// Where a model call with these facts goes. See the spec for the order.
pub fn decide(t: *const Table, f: Facts) Decision {
    var d: Decision = .{};
    // the rule in force: private first (fixed), then the strictest of the
    // rules that apply, in the order outside, unattended, who
    const who_pick: ?Pick = switch (f.who) {
        .owner => t.owner,
        .member => t.member,
        .room => t.room,
        .other => null,
    };
    const applies = [_]struct { name: []const u8, pick: ?Pick }{
        .{ .name = "outside", .pick = if (f.outside) t.outside else null },
        .{ .name = "unattended", .pick = if (f.unattended) t.unattended else null },
        .{ .name = @tagName(f.who), .pick = who_pick },
    };
    var hosted_first = false;
    if (f.private and t.hasOwn()) {
        d.rule = "private";
        d.own_only = true;
    } else {
        for (applies) |r| if (r.pick == .own) {
            d.rule = r.name;
            d.own_only = true;
            break;
        };
        if (!d.own_only) for (applies) |r| if (r.pick == .hosted) {
            d.rule = r.name;
            hosted_first = true;
            break;
        };
    }
    // a model named for the call
    const named_own = t.ownProvider(f.named_provider);
    switch (f.named) {
        .none => {},
        .definition => if (!(std.mem.eql(u8, d.rule, "private") and !named_own)) {
            return .{ .rule = "definition", .keep = true, .own_only = d.own_only and named_own };
        },
        .setting => if (!d.own_only or named_own) {
            return .{ .rule = "setting", .keep = true, .own_only = d.own_only };
        },
    }
    // the allowed places, in order
    var allowed: [max_places]u8 = undefined;
    var n: u8 = 0;
    const passes_n: usize = if (hosted_first) 2 else 1;
    for (0..passes_n) |pass| {
        for (t.places, 0..) |p, i| {
            if (d.own_only and p.kind != .own) continue;
            if (hosted_first and (p.kind == .hosted) != (pass == 0)) continue;
            allowed[n] = @intCast(i);
            n += 1;
        }
    }
    // those large enough for the request
    var largest: ?u8 = null;
    for (allowed[0..n]) |pi| {
        const p = t.places[pi];
        if (p.context == 0 or f.tokens <= p.context) {
            d.order[d.n] = pi;
            d.n += 1;
        } else {
            d.small[d.n_small] = pi;
            d.n_small += 1;
            if (largest == null or p.context > t.places[largest.?].context) largest = pi;
        }
    }
    if (d.n == 0) if (largest) |pi| {
        d.order[0] = pi;
        d.n = 1;
        d.none_fits = true;
        // it is tried after all
        var kept: u8 = 0;
        for (d.small[0..d.n_small]) |x| if (x != pi) {
            d.small[kept] = x;
            kept += 1;
        };
        d.n_small = kept;
    };
    return d;
}

/// Whether a failed call is passed to the next place: no answer came (no
/// connection, a timeout, a cut connection, TLS), nothing could be sent
/// (no url, no stored key), or the place answered 5xx, 408 or 429 (still
/// after its own retry: with a place to pass to, a place is tried twice).
pub fn passes(e: anyerror, status: u16) bool {
    return switch (e) {
        error.Timeout, error.ConnectFailed, error.ConnectionClosed, error.TlsFailed, error.CertificateRejected, error.BadResponse, error.NoUrl, error.NoKey, error.RateLimited => true,
        error.Upstream => status >= 500 or status == 408,
        else => false,
    };
}

/// Whether `url`'s host is this computer or a private network address.
pub fn privateAddress(url: []const u8) bool {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return false;
    var rest = url[scheme + 3 ..];
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    if (rest.len == 0) return false;
    if (rest[0] == '[') {
        // IPv6: ::1, fc00::/7, fe80::/10
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return false;
        var buf: [64]u8 = undefined;
        if (end - 1 > buf.len) return false;
        const h = std.ascii.lowerString(&buf, rest[1..end]);
        if (std.mem.eql(u8, h, "::1")) return true;
        if (h.len < 4) return false;
        if (std.mem.startsWith(u8, h, "fc") or std.mem.startsWith(u8, h, "fd")) return std.mem.indexOfScalar(u8, h[0..5], ':') != null;
        return std.mem.startsWith(u8, h, "fe8") or std.mem.startsWith(u8, h, "fe9") or std.mem.startsWith(u8, h, "fea") or std.mem.startsWith(u8, h, "feb");
    }
    const host_raw = rest[0 .. std.mem.indexOfScalar(u8, rest, ':') orelse rest.len];
    var buf: [253]u8 = undefined;
    if (host_raw.len == 0 or host_raw.len > buf.len) return false;
    const h = std.ascii.lowerString(&buf, host_raw);
    // four numbers: an IPv4 address
    var parts: [4]u8 = undefined;
    var np: usize = 0;
    var numeric = true;
    var it = std.mem.splitScalar(u8, h, '.');
    while (it.next()) |part| {
        const v = std.fmt.parseInt(u8, part, 10) catch {
            numeric = false;
            break;
        };
        if (np == 4) {
            numeric = false;
            break;
        }
        parts[np] = v;
        np += 1;
    }
    if (numeric and np == 4) {
        if (parts[0] == 127 or parts[0] == 10) return true;
        if (parts[0] == 192 and parts[1] == 168) return true;
        if (parts[0] == 172 and parts[1] >= 16 and parts[1] <= 31) return true;
        return parts[0] == 100 and parts[1] >= 64 and parts[1] <= 127;
    }
    if (std.mem.eql(u8, h, "localhost")) return true;
    for ([_][]const u8{ ".local", ".lan", ".home.arpa", ".localhost" }) |suffix| if (h.len > suffix.len and std.mem.endsWith(u8, h, suffix)) return true;
    return false;
}

// ---- private details taken out ----

pub const Item = struct {
    value: []const u8,
    /// What stands in its place: `[hidden-1]`, `[name-3]`.
    label: []const u8,
};

/// The `hide =` values as items, `[hidden-N]` in the order written.
pub fn listedItems(arena: Allocator, t: *const Table) ![]Item {
    const out = try arena.alloc(Item, t.hide.len);
    for (t.hide, out, 1..) |v, *o, n| o.* = .{ .value = v, .label = try std.fmt.allocPrint(arena, "[hidden-{d}]", .{n}) };
    return out;
}

/// A phone number without its spaces, hyphens, dots and brackets; null
/// when that is the same text or too short to hide.
pub fn phoneBare(arena: Allocator, phone: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (phone) |ch| if (std.mem.indexOfScalar(u8, " -.()", ch) == null) try out.append(arena, ch);
    if (out.items.len == phone.len or out.items.len < min_hide) return null;
    return out.items;
}

/// A byte of a word: an ASCII letter or digit, or any byte of a
/// non-ASCII character (so "Jan" is not found inside "Janów").
fn wordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch >= 0x80;
}

fn key3(b: []const u8) u32 {
    return @as(u32, std.ascii.toLower(b[0])) << 16 | @as(u32, std.ascii.toLower(b[1])) << 8 | std.ascii.toLower(b[2]);
}

pub const Hide = struct {
    /// Longest value first.
    items: []const Item = &.{},
    /// A value's first three bytes (lower case) to the items that start
    /// with them, longest first.
    starts: std.AutoHashMapUnmanaged(u32, []const u32) = .empty,
    /// A label to the first item that has it.
    labels: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// `items` are copied; values under `min_hide` bytes are left out.
    pub fn init(arena: Allocator, items: []const Item) !Hide {
        var list: std.ArrayList(Item) = .empty;
        var labels: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (items) |it| {
            if (it.value.len < min_hide) continue;
            const own: Item = .{ .value = try arena.dupe(u8, it.value), .label = try arena.dupe(u8, it.label) };
            try list.append(arena, own);
            // the first value of a label is the one put back
            const got = try labels.getOrPut(arena, own.label);
            if (!got.found_existing) got.value_ptr.* = own.value;
        }
        // a stable sort: among equal lengths, the order given
        std.mem.sort(Item, list.items, {}, struct {
            fn lt(_: void, x: Item, y: Item) bool {
                return x.value.len > y.value.len;
            }
        }.lt);
        var buckets: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
        for (list.items, 0..) |it, i| {
            const got = try buckets.getOrPut(arena, key3(it.value));
            if (!got.found_existing) got.value_ptr.* = .empty;
            try got.value_ptr.append(arena, @intCast(i));
        }
        var starts: std.AutoHashMapUnmanaged(u32, []const u32) = .empty;
        var bi = buckets.iterator();
        while (bi.next()) |e| try starts.put(arena, e.key_ptr.*, e.value_ptr.items);
        return .{ .items = list.items, .starts = starts, .labels = labels };
    }

    /// `text` with each listed value replaced by its label; `text` itself
    /// when nothing matched. `hits` counts the replacements.
    pub fn hide(h: *const Hide, arena: Allocator, text: []const u8, hits: *usize) ![]const u8 {
        if (h.items.len == 0 or text.len < min_hide) return text;
        var out: std.ArrayList(u8) = .empty;
        var clean_from: usize = 0;
        var i: usize = 0;
        scan: while (i + min_hide <= text.len) {
            if (i == 0 or !wordByte(text[i - 1])) if (h.starts.get(key3(text[i..]))) |bucket| {
                for (bucket) |ix| {
                    const v = h.items[ix].value;
                    if (i + v.len > text.len) continue;
                    if (!std.ascii.eqlIgnoreCase(text[i..][0..v.len], v)) continue;
                    if (i + v.len < text.len and wordByte(text[i + v.len])) continue;
                    try out.appendSlice(arena, text[clean_from..i]);
                    try out.appendSlice(arena, h.items[ix].label);
                    hits.* += 1;
                    i += v.len;
                    clean_from = i;
                    continue :scan;
                }
            };
            i += 1;
        }
        if (clean_from == 0) return text;
        try out.appendSlice(arena, text[clean_from..]);
        return out.items;
    }

    /// `text` with each known label replaced by its value, JSON-escaped
    /// when `json` (tool arguments). A label not in the list stays.
    pub fn restore(h: *const Hide, arena: Allocator, text: []const u8, json: bool) ![]const u8 {
        if (h.items.len == 0) return text;
        var out: std.ArrayList(u8) = .empty;
        var clean_from: usize = 0;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, i, '[')) |open| {
            // a label is short: "[hidden-64]", "[phone-5000]"
            const window = text[open..@min(text.len, open + 24)];
            const close = std.mem.indexOfScalar(u8, window, ']') orelse {
                i = open + 1;
                continue;
            };
            const value = h.labels.get(window[0 .. close + 1]) orelse {
                i = open + 1;
                continue;
            };
            try out.appendSlice(arena, text[clean_from..open]);
            if (json) try jsonEscaped(&out, arena, value) else try out.appendSlice(arena, value);
            i = open + close + 1;
            clean_from = i;
        }
        if (clean_from == 0) return text;
        try out.appendSlice(arena, text[clean_from..]);
        return out.items;
    }
};

/// `s` as it stands inside a JSON string.
fn jsonEscaped(out: *std.ArrayList(u8), arena: Allocator, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        else => if (ch < 0x20) try out.print(arena, "\\u{x:0>4}", .{ch}) else try out.append(arena, ch),
    };
}

// ---- in words ----

/// What a rule's name means, for `harness route` and the audit.
pub fn ruleWords(rule: []const u8) []const u8 {
    const pairs = [_][2][]const u8{
        .{ "private", "the conversation is private: own places only, and no hosted place is tried if they fail" },
        .{ "outside", "the run has read outside text" },
        .{ "unattended", "nobody watches the run" },
        .{ "owner", "you asked" },
        .{ "member", "a household member asked" },
        .{ "room", "speech in a room" },
        .{ "order", "no rule applies: the places in the order listed" },
        .{ "definition", "the definition names its model" },
        .{ "setting", "the call has a model setting of its own" },
    };
    for (pairs) |p| if (std.mem.eql(u8, p[0], rule)) return p[1];
    return rule;
}

/// The decision for `f` as lines: the rule, then the places in order.
/// `named_value`: the named model, when `f.named` is not `none`.
pub fn explain(arena: Allocator, t: *const Table, f: Facts, named_value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const d = decide(t, f);
    try out.print(arena, "  rule: {s} ({s})\n", .{ d.rule, ruleWords(d.rule) });
    if (d.keep) {
        try out.print(arena, "  1. {s}  {s}  (no other place is tried)\n", .{ named_value, if (t.ownProvider(f.named_provider)) "own" else "hosted" });
        return out.items;
    }
    if (d.n == 0) {
        try out.appendSlice(arena, "  no place is allowed: the call is not made\n");
        return out.items;
    }
    for (d.list(), 1..) |pi, n| {
        const p = t.places[pi];
        try out.print(arena, "  {d}. {s}  {s}", .{ n, p.value, @tagName(p.kind) });
        if (p.context > 0) try out.print(arena, "  context {d}", .{p.context});
        if (n > 1) try out.appendSlice(arena, "  (when those before it can't be reached)");
        try out.append(arena, '\n');
    }
    for (d.tooSmall()) |pi| try out.print(arena, "  not tried: {s} (context {d} is under the request's {d})\n", .{ t.places[pi].value, t.places[pi].context, f.tokens });
    if (d.none_fits) try out.appendSlice(arena, "  no allowed place states a limit this large: the largest is tried alone\n");
    return out.items;
}

/// Whether a run with these facts can reach a hosted place.
pub fn reachesHosted(t: *const Table, f: Facts) bool {
    const d = decide(t, f);
    if (d.keep) return !t.ownProvider(f.named_provider);
    for (d.list()) |pi| if (t.places[pi].kind == .hosted) return true;
    return false;
}

// ---- what the owner is shown: `harness route`, `harness audit` ----

/// A model named outside the list, and what names it.
pub const NamedModel = struct {
    /// "definition coder", "worker_model, for helpers".
    what: []const u8,
    /// As written.
    value: []const u8,
    provider: []const u8,
};

/// The settings `harness route` and the audit describe. Filled by
/// `config.routeView`.
pub const View = struct {
    table: *const Table,
    /// `[model] model`, as PROVIDER:MODEL.
    main: []const u8,
    private_model: []const u8 = "",
    /// Definitions that name a model.
    defs: []const NamedModel = &.{},
    /// Model settings used inside runs: `worker_model`, `memory_model`.
    settings: []const NamedModel = &.{},
    /// Calls made outside a run, which the places do not cover.
    apart: []const NamedModel = &.{},
    /// Own places whose address is not this computer or a private
    /// network's: "attic:big (https://attic.example.com/v1)".
    not_private: []const []const u8 = &.{},
    /// `[memory] keeper`: the model that answers questions about memory;
    /// "": runs read memory themselves.
    keeper: []const u8 = "",
};

/// How memory reaches a run's model, in a line.
pub fn memoryLine(v: View) []const u8 {
    return if (v.keeper.len > 0)
        "asked, not read: runs put questions to the keeper and get its short answers; pinned items are still in every prompt"
    else
        "read: the pinned items, the strongest and those a message matches are in the prompt, whichever place answers ([memory] keeper is not set)";
}

/// The kinds of run the overview and the audit go through.
pub const kinds = [_]struct { label: []const u8, facts: Facts }{
    .{ .label = "your messages", .facts = .{} },
    .{ .label = "a private conversation", .facts = .{ .private = true } },
    .{ .label = "your run, after it has read outside text", .facts = .{ .outside = true } },
    .{ .label = "a run nobody watches (a schedule, a trigger, a workflow)", .facts = .{ .unattended = true, .who = .other } },
    .{ .label = "a run nobody watches, after it has read outside text", .facts = .{ .unattended = true, .outside = true, .who = .other } },
    .{ .label = "a household member's message", .facts = .{ .who = .member } },
    .{ .label = "speech in a room", .facts = .{ .who = .room } },
};

fn placesLine(arena: Allocator, t: *const Table, d: Decision) ![]const u8 {
    if (d.n == 0) return "no place (the call is not made)";
    var out: std.ArrayList(u8) = .empty;
    for (d.list(), 0..) |pi, i| try out.print(arena, "{s}{s} ({s})", .{ if (i > 0) ", then " else "", t.places[pi].value, @tagName(t.places[pi].kind) });
    return out.items;
}

fn hiddenLine(arena: Allocator, t: *const Table) ![]const u8 {
    if (!t.hides()) return "nothing (no hide line, hide_people off)";
    var out: std.ArrayList(u8) = .empty;
    if (t.hide.len > 0) try out.print(arena, "{d} listed value{s}", .{ t.hide.len, if (t.hide.len == 1) "" else "s" });
    if (t.hide_people) try out.print(arena, "{s}the people file's names, mail addresses and phone numbers", .{if (t.hide.len > 0) "; " else ""});
    try out.appendSlice(arena, ". Matched as written, not understood");
    return out.items;
}

fn kindWord(v: View, provider: []const u8) []const u8 {
    return if (v.table.ownProvider(provider)) "own" else "hosted";
}

/// `harness route` with no words: the places, each kind of run, the named
/// models, what is hidden and what the places do not cover.
pub fn overview(arena: Allocator, v: View) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const t = v.table;
    if (!t.on()) {
        try out.print(arena, "No [route] section in config.ini: nothing is routed.\nEvery run's model is [model] model ({s}), or its definition's.\n", .{v.main});
        if (v.private_model.len > 0)
            try out.print(arena, "Private conversations: {s} (private_model), and no other.\n", .{v.private_model})
        else
            try out.appendSlice(arena, "Private conversations: the same model as the rest.\n");
        try out.appendSlice(arena, "README: The router.\n");
        return out.items;
    }
    try out.appendSlice(arena, "Places, in the order listed ([route] in config.ini)\n");
    for (t.places, 1..) |p, n| {
        try out.print(arena, "  {d}. {s}  {s}", .{ n, p.value, @tagName(p.kind) });
        if (p.context > 0) try out.print(arena, "  context {d}", .{p.context});
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, "\nKinds of run (each place after the first is asked when those before it can't be reached)\n");
    for (kinds) |k| {
        if (k.facts.private and v.private_model.len > 0) {
            try out.print(arena, "  {s}: {s} (private_model), and no other\n", .{ k.label, v.private_model });
            continue;
        }
        const d = decide(t, k.facts);
        try out.print(arena, "  {s}: {s}  [rule: {s}]\n", .{ k.label, try placesLine(arena, t, d), d.rule });
    }
    if (!t.hasOwn() and v.private_model.len == 0) try out.appendSlice(arena, "  No place of your own is listed: a private conversation can reach a hosted place.\n");
    try out.appendSlice(arena, "\nNamed models\n");
    if (v.defs.len == 0) try out.appendSlice(arena, "  no definition names a model\n");
    for (v.defs) |d| try out.print(arena, "  {s}: {s} ({s}), used as written; in a private conversation {s}\n", .{ d.what, d.value, kindWord(v, d.provider), if (v.private_model.len > 0) "private_model answers" else if (t.ownProvider(d.provider) or !t.hasOwn()) "too" else "an own place answers instead" });
    for (v.settings) |d| try out.print(arena, "  {s}: {s} ({s}){s}\n", .{ d.what, d.value, kindWord(v, d.provider), if (t.ownProvider(d.provider)) "" else "; an own place answers instead where the rule says own only" });
    try out.print(arena, "\nHidden before a hosted call: {s}.\n", .{try hiddenLine(arena, t)});
    try out.print(arena, "\nMemory{s}{s}: {s}.\n", .{ if (v.keeper.len > 0) ", keeper " else "", v.keeper, memoryLine(v) });
    if (v.not_private.len > 0) {
        try out.appendSlice(arena, "\nMarked own, at an address that is not this computer or a private network:\n");
        for (v.not_private) |x| try out.print(arena, "  {s}\n", .{x});
    }
    if (v.apart.len > 0) {
        try out.appendSlice(arena, "\nNot routed (calls outside a run keep their own settings)\n");
        for (v.apart) |d| try out.print(arena, "  {s}: {s} ({s})\n", .{ d.what, d.value, kindWord(v, d.provider) });
    }
    try out.appendSlice(arena, "\nNothing was called: whether a place is up shows in the log's model lines (place, rule, passed).\n");
    return out.items;
}

/// Which kinds of run can reach a hosted place, and which are kept to the
/// owner's own. Empty lists without places.
pub const Reach = struct {
    hosted: []const []const u8 = &.{},
    own: []const []const u8 = &.{},
};

pub fn reach(arena: Allocator, v: View) !Reach {
    const t = v.table;
    if (!t.on()) return .{};
    var hosted: std.ArrayList([]const u8) = .empty;
    var own: std.ArrayList([]const u8) = .empty;
    for (kinds) |k| {
        const kept = k.facts.private and v.private_model.len > 0;
        const to_hosted = if (kept) !t.ownProvider(v.private_model[0 .. std.mem.indexOfScalar(u8, v.private_model, ':') orelse 0]) else reachesHosted(t, k.facts);
        try (if (to_hosted) &hosted else &own).append(arena, k.label);
    }
    for (v.defs) |d| {
        const line = try std.fmt.allocPrint(arena, "{s} ({s}), outside private conversations", .{ d.what, d.value });
        try (if (t.ownProvider(d.provider)) &own else &hosted).append(arena, line);
    }
    for (v.settings) |d| if (!t.ownProvider(d.provider)) {
        try hosted.append(arena, try std.fmt.allocPrint(arena, "{s} ({s}), where the rule in force is not own only", .{ d.what, d.value }));
    };
    for (v.apart) |d| if (!t.ownProvider(d.provider)) {
        try hosted.append(arena, try std.fmt.allocPrint(arena, "{s} ({s}): not routed", .{ d.what, d.value }));
    };
    return .{ .hosted = hosted.items, .own = own.items };
}

/// The audit's section "Where model calls go".
pub fn auditText(arena: Allocator, v: View) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const t = v.table;
    try out.appendSlice(arena, "Where model calls go\n");
    if (!t.on()) {
        try out.print(arena, "  no [route] section: no provider is marked as your own, so this report can't tell which calls leave your machines.\n  Every run's calls go to [model] model ({s}) or its definition's model", .{v.main});
        if (v.private_model.len > 0) try out.print(arena, "; private conversations to {s}, and no other", .{v.private_model});
        try out.appendSlice(arena, ".\n");
        return out.items;
    }
    const r = try reach(arena, v);
    if (r.hosted.len == 0) try out.appendSlice(arena, "  can reach a hosted place: nothing\n") else {
        try out.appendSlice(arena, "  can reach a hosted place\n");
        for (r.hosted) |x| try out.print(arena, "    {s}\n", .{x});
    }
    if (r.own.len > 0) {
        try out.appendSlice(arena, "  kept to your own places\n");
        for (r.own) |x| try out.print(arena, "    {s}\n", .{x});
    }
    try out.print(arena, "  hidden before a hosted call: {s}\n", .{try hiddenLine(arena, t)});
    for (v.not_private) |x| try out.print(arena, "  marked own, at an address that is not this computer or a private network: {s}\n", .{x});
    try out.print(arena, "  memory{s}{s}: {s}\n", .{ if (v.keeper.len > 0) ", keeper " else "", v.keeper, memoryLine(v) });
    try out.appendSlice(arena, "  harness route shows the places each kind of run tries, in order.\n");
    return out.items;
}

// ---- tests ----

const tt = std.testing;

fn tableOf(arena: Allocator, lines: []const [2][]const u8) !Table {
    var b: Lines = .{};
    for (lines) |l| try b.line(arena, l[0], l[1]);
    return b.finish();
}

const three = [_][2][]const u8{
    .{ "place", "local:small own context=8000" },
    .{ "place", "attic:big own context=32000" },
    .{ "place", "anthropic:claude hosted" },
};

fn values(arena: Allocator, t: *const Table, d: Decision) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (d.list(), 0..) |pi, i| try out.print(arena, "{s}{s}", .{ if (i > 0) " " else "", t.places[pi].value });
    return out.items;
}

test "a_place_line_reads_and_bad_ones_are_refused" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = try tableOf(a, &three);
    try tt.expectEqual(3, t.places.len);
    try tt.expectEqualStrings("local", t.places[0].provider);
    try tt.expectEqualStrings("small", t.places[0].model);
    try tt.expectEqual(Kind.own, t.places[0].kind);
    try tt.expectEqual(8000, t.places[0].context);
    try tt.expectEqual(Kind.hosted, t.places[2].kind);
    try tt.expectEqual(0, t.places[2].context);
    // a model with a colon stays whole
    try tt.expectEqualStrings("llama3.1:8b", (try parsePlace("local:llama3.1:8b own")).model);
    try tt.expect(t.ownProvider("attic"));
    try tt.expect(!t.ownProvider("anthropic"));
    try tt.expectEqualStrings("local:small", t.firstOwn());
    for ([_][]const u8{ "local:small", "small own", "local: own", ":x own", "local:small mine", "local:small own context=0", "local:small own ctx=5", "local:small own context=5 x" }) |bad|
        try tt.expectError(error.BadRoute, parsePlace(bad));
    // the same place twice; one provider marked both ways
    try tt.expectError(error.BadRoute, tableOf(a, &.{ .{ "place", "local:a own" }, .{ "place", "local:a own" } }));
    try tt.expectError(error.BadRoute, tableOf(a, &.{ .{ "place", "local:a own" }, .{ "place", "local:b hosted" } }));
    // a ninth place
    var b: Lines = .{};
    for (0..max_places) |i| try b.line(a, "place", try std.fmt.allocPrint(a, "p{d}:m own", .{i}));
    try tt.expectError(error.BadRoute, b.line(a, "place", "p9:m own"));
    // rules and hiding need a place; unknown keys and values are refused
    try tt.expectError(error.BadRoute, tableOf(a, &.{.{ "hide", "Jan Kowalski" }}));
    try tt.expectError(error.BadRoute, tableOf(a, &.{.{ "outside", "own" }}));
    try tt.expectError(error.BadRoute, tableOf(a, &.{ three[0], .{ "outside", "local" } }));
    try tt.expectError(error.BadRoute, tableOf(a, &.{ three[0], .{ "private", "hosted" } }));
    try tt.expectError(error.BadRoute, tableOf(a, &.{ three[0], .{ "hide", "ab" } }));
    const h = try tableOf(a, &.{ three[0], .{ "hide", "Jan Kowalski, +48 600 100 200" }, .{ "hide", "Lipowa 7" }, .{ "hide_people", "on" } });
    try tt.expectEqual(3, h.hide.len);
    try tt.expectEqualStrings("+48 600 100 200", h.hide[1]);
    try tt.expect(h.hide_people);
    // no lines: nothing is routed
    try tt.expect(!(try tableOf(a, &.{})).on());
}

test "each_rule_picks_its_places_and_the_strictest_wins" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try tableOf(a, &three);
    // no rule: the list's order
    var d = decide(&t, .{});
    try tt.expectEqualStrings("local:small attic:big anthropic:claude", try values(a, &t, d));
    try tt.expectEqualStrings("order", d.rule);
    try tt.expect(!d.own_only);
    // hosted first for the owner
    t.owner = .hosted;
    d = decide(&t, .{});
    try tt.expectEqualStrings("anthropic:claude local:small attic:big", try values(a, &t, d));
    try tt.expectEqualStrings("owner", d.rule);
    // own only when nobody watches, whoever started it
    t.unattended = .own;
    d = decide(&t, .{ .unattended = true, .who = .other });
    try tt.expectEqualStrings("local:small attic:big", try values(a, &t, d));
    try tt.expectEqualStrings("unattended", d.rule);
    try tt.expect(d.own_only);
    // strictest wins: a member's run (own) that read a page (hosted first)
    t.member = .own;
    t.outside = .hosted;
    d = decide(&t, .{ .who = .member, .outside = true });
    try tt.expectEqualStrings("local:small attic:big", try values(a, &t, d));
    try tt.expectEqualStrings("member", d.rule);
    // the owner's run that read a page: hosted first, by `outside`
    d = decide(&t, .{ .outside = true });
    try tt.expectEqualStrings("outside", d.rule);
    try tt.expectEqualStrings("anthropic:claude local:small attic:big", try values(a, &t, d));
    // a room has no rule here: the list's order
    d = decide(&t, .{ .who = .room });
    try tt.expectEqualStrings("order", d.rule);
    try tt.expectEqual(Who.member, whoOf("member:ann"));
    try tt.expectEqual(Who.room, whoOf("room:kitchen"));
    try tt.expectEqual(Who.owner, whoOf("owner"));
    try tt.expectEqual(Who.other, whoOf("schedule:nightly"));
}

test "private_is_own_only_where_an_own_place_exists" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try tableOf(a, &three);
    t.owner = .hosted;
    var d = decide(&t, .{ .private = true });
    try tt.expectEqualStrings("local:small attic:big", try values(a, &t, d));
    try tt.expectEqualStrings("private", d.rule);
    try tt.expect(d.own_only);
    try tt.expect(!reachesHosted(&t, .{ .private = true }));
    try tt.expect(reachesHosted(&t, .{}));
    // only hosted places: private is routed like any other
    const hosted_only = try tableOf(a, &.{ .{ "place", "anthropic:claude hosted" }, .{ "place", "openrouter:x/y hosted" } });
    d = decide(&hosted_only, .{ .private = true });
    try tt.expectEqualStrings("anthropic:claude openrouter:x/y", try values(a, &hosted_only, d));
    try tt.expectEqualStrings("order", d.rule);
    try tt.expect(reachesHosted(&hosted_only, .{ .private = true }));
}

test "a_named_model_is_kept_where_the_rules_let_it" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try tableOf(a, &three);
    t.unattended = .own;
    // a definition's model wins over unattended = own
    var d = decide(&t, .{ .named = .definition, .named_provider = "anthropic", .unattended = true });
    try tt.expect(d.keep);
    try tt.expectEqualStrings("definition", d.rule);
    try tt.expectEqual(0, d.n);
    try tt.expect(reachesHosted(&t, .{ .named = .definition, .named_provider = "anthropic", .unattended = true }));
    // not over private
    d = decide(&t, .{ .named = .definition, .named_provider = "anthropic", .private = true });
    try tt.expect(!d.keep);
    try tt.expectEqualStrings("private", d.rule);
    try tt.expectEqualStrings("local:small attic:big", try values(a, &t, d));
    // unless its provider is the owner's
    d = decide(&t, .{ .named = .definition, .named_provider = "attic", .private = true });
    try tt.expect(d.keep);
    // worker_model at a hosted provider: kept while hosted is allowed
    d = decide(&t, .{ .named = .setting, .named_provider = "openrouter" });
    try tt.expect(d.keep);
    try tt.expectEqualStrings("setting", d.rule);
    // moved to an own place when the rule says own only
    d = decide(&t, .{ .named = .setting, .named_provider = "openrouter", .unattended = true });
    try tt.expect(!d.keep);
    try tt.expectEqualStrings("unattended", d.rule);
    try tt.expectEqualStrings("local:small attic:big", try values(a, &t, d));
    // kept there too when its provider is own
    d = decide(&t, .{ .named = .setting, .named_provider = "local", .unattended = true });
    try tt.expect(d.keep);
}

test "a_place_too_small_for_the_request_is_skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = try tableOf(a, &three);
    try tt.expectEqual(4, estimate(10));
    try tt.expectEqual(0, estimate(0));
    var d = decide(&t, .{ .tokens = 8000 });
    try tt.expectEqual(3, d.n);
    d = decide(&t, .{ .tokens = 8001 });
    try tt.expectEqualStrings("attic:big anthropic:claude", try values(a, &t, d));
    try tt.expectEqual(1, d.n_small);
    try tt.expectEqual(0, d.small[0]);
    // past both own places: the hosted one states no limit
    d = decide(&t, .{ .tokens = 50000 });
    try tt.expectEqualStrings("anthropic:claude", try values(a, &t, d));
    // private and too large for every own place: the largest, alone
    d = decide(&t, .{ .tokens = 50000, .private = true });
    try tt.expectEqualStrings("attic:big", try values(a, &t, d));
    try tt.expect(d.none_fits);
    try tt.expect(d.own_only);
}

test "a_failed_call_passes_to_the_next_place_when_no_answer_came_or_the_place_is_busy" {
    try tt.expect(passes(error.ConnectFailed, 0));
    try tt.expect(passes(error.Timeout, 0));
    try tt.expect(passes(error.NoUrl, 0));
    try tt.expect(passes(error.NoKey, 0));
    try tt.expect(passes(error.Upstream, 503));
    try tt.expect(!passes(error.Upstream, 404));
    try tt.expect(!passes(error.BudgetSpent, 402));
    try tt.expect(!passes(error.KeyRefused, 401));
    try tt.expect(passes(error.RateLimited, 429));
    try tt.expect(passes(error.Upstream, 408));
    try tt.expect(!passes(error.Rejected, 400));
    try tt.expect(!passes(error.Stopped, 0));
    try tt.expect(!passes(error.TimeUp, 0));
}

test "an_address_is_private_or_not" {
    for ([_][]const u8{ "http://127.0.0.1:11434/v1", "http://localhost:8080/v1", "http://192.168.1.20:11434/v1", "http://10.0.0.5/v1", "http://172.16.4.1/v1", "http://172.31.255.1:80", "http://100.64.0.3:11434/v1", "http://attic.local:11434/v1", "http://nas.lan/v1", "http://box.home.arpa/v1", "http://[::1]:11434/v1", "http://[fd12:3456::1]/v1", "http://[fe80::1]/v1", "https://LOCALHOST/v1" }) |u|
        try tt.expect(privateAddress(u));
    for ([_][]const u8{ "https://api.anthropic.com/v1", "http://172.32.0.1/v1", "http://100.128.0.1/v1", "http://8.8.8.8/v1", "http://192.169.1.1/v1", "https://local.example.com/v1", "http://[2001:db8::1]/v1", "", "not a url", "http://10.example.com/v1" }) |u|
        try tt.expect(!privateAddress(u));
}

fn testHide(arena: Allocator) !Hide {
    return Hide.init(arena, &.{
        .{ .value = "Jan Kowalski", .label = "[hidden-1]" },
        .{ .value = "Jan", .label = "[name-1]" },
        .{ .value = "+48 600 100 200", .label = "[phone-1]" },
        .{ .value = "600100200", .label = "[phone-1]" },
        .{ .value = "ann@example.org", .label = "[mail-2]" },
        .{ .value = "say \"hi\"", .label = "[hidden-2]" },
        .{ .value = "ab", .label = "[hidden-3]" },
    });
}

test "listed_values_are_replaced_at_word_edges_and_put_back" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const h = try testHide(a);
    var hits: usize = 0;
    // the longest value wins; either case; a word's inside is left
    const text = "Write to Jan Kowalski (jan kowalski, JAN) at ann@example.org or +48 600 100 200. January and Janek stay; so does xJan and ab.";
    const hidden = try h.hide(a, text, &hits);
    try tt.expectEqualStrings("Write to [hidden-1] ([hidden-1], [name-1]) at [mail-2] or [phone-1]. January and Janek stay; so does xJan and ab.", hidden);
    try tt.expectEqual(5, hits);
    // a byte of a non-ASCII letter is a letter: "Janów" is another word
    try tt.expectEqualStrings("Janów, [name-1].", try h.hide(a, "Janów, Jan.", &hits));
    // the phone's bare form
    try tt.expectEqualStrings("call [phone-1]", try h.hide(a, "call 600100200", &hits));
    // nothing matched: the same slice
    const plain = "nothing of note";
    try tt.expect((try h.hide(a, plain, &hits)).ptr == plain.ptr);
    // back, with the list's spelling; an unknown label stays
    try tt.expectEqualStrings("Dear Jan Kowalski, call +48 600 100 200. [name-9] and [nonsense] stay, and so does [.", try h.restore(a, "Dear [hidden-1], call [phone-1]. [name-9] and [nonsense] stay, and so does [.", false));
    // into tool arguments: JSON-escaped
    try tt.expectEqualStrings("{\"text\":\"say \\\"hi\\\" to Jan\"}", try h.restore(a, "{\"text\":\"[hidden-2] to [name-1]\"}", true));
    try tt.expectEqualStrings("say \"hi\"", try h.restore(a, "[hidden-2]", false));
    // an empty list changes nothing
    const none = try Hide.init(a, &.{});
    try tt.expect((try none.hide(a, text, &hits)).ptr == text.ptr);
    try tt.expect((try none.restore(a, hidden, false)).ptr == hidden.ptr);
}

test "the_hide_list_becomes_numbered_items" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = try tableOf(a, &.{ three[0], .{ "hide", "Jan Kowalski, Lipowa 7" } });
    const items = try listedItems(a, &t);
    try tt.expectEqualStrings("[hidden-2]", items[1].label);
    try tt.expectEqualStrings("Lipowa 7", items[1].value);
    try tt.expectEqualStrings("+48600100200", (try phoneBare(a, "+48 600-100 200")).?);
    try tt.expect(try phoneBare(a, "600100200") == null);
}

test "the_decision_reads_in_words" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = try tableOf(a, &three);
    const text = try explain(a, &t, .{ .private = true, .tokens = 9000 }, "");
    try tt.expect(std.mem.indexOf(u8, text, "rule: private") != null);
    try tt.expect(std.mem.indexOf(u8, text, "1. attic:big  own  context 32000") != null);
    try tt.expect(std.mem.indexOf(u8, text, "anthropic") == null);
    try tt.expect(std.mem.indexOf(u8, text, "not tried: local:small (context 8000 is under the request's 9000)") != null);
    const kept = try explain(a, &t, .{ .named = .definition, .named_provider = "openrouter" }, "openrouter:x/y");
    try tt.expect(std.mem.indexOf(u8, kept, "1. openrouter:x/y  hosted  (no other place is tried)") != null);
}

test "the_overview_and_the_audit_say_which_runs_can_reach_a_hosted_place" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try tableOf(a, &three ++ [_][2][]const u8{ .{ "unattended", "own" }, .{ "hide", "Jan Kowalski" } });
    const v: View = .{
        .table = &t,
        .main = "omnigate:claude-sonnet",
        .defs = &.{.{ .what = "definition coder", .value = "openrouter:x/y", .provider = "openrouter" }},
        .settings = &.{.{ .what = "worker_model, for helpers", .value = "claude-haiku", .provider = "omnigate" }},
        .apart = &.{.{ .what = "the memory writer", .value = "claude-haiku", .provider = "omnigate" }},
        .not_private = &.{"attic:big (https://attic.example.com/v1)"},
    };
    const text = try overview(a, v);
    for ([_][]const u8{
        "  1. local:small  own  context 8000\n",
        "  your messages: local:small (own), then attic:big (own), then anthropic:claude (hosted)  [rule: order]\n",
        "  a private conversation: local:small (own), then attic:big (own)  [rule: private]\n",
        "  a run nobody watches (a schedule, a trigger, a workflow): local:small (own), then attic:big (own)  [rule: unattended]\n",
        "  definition coder: openrouter:x/y (hosted), used as written; in a private conversation an own place answers instead\n",
        "  worker_model, for helpers: claude-haiku (hosted); an own place answers instead where the rule says own only\n",
        "Hidden before a hosted call: 1 listed value. Matched as written, not understood.\n",
        "  attic:big (https://attic.example.com/v1)\n",
        "  the memory writer: claude-haiku (hosted)\n",
    }) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("no {s} in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
    const r = try reach(a, v);
    try tt.expect(std.mem.indexOf(u8, text, "\nMemory: read: the pinned items, the strongest") != null);
    var with_keeper = v;
    with_keeper.keeper = "local:phi";
    try tt.expect(std.mem.indexOf(u8, try overview(a, with_keeper), "\nMemory, keeper local:phi: asked, not read: runs put questions to the keeper") != null);
    try tt.expect(std.mem.indexOf(u8, try auditText(a, with_keeper), "  memory, keeper local:phi: asked, not read") != null);
    try tt.expectEqualStrings("your messages", r.hosted[0]);
    try tt.expectEqualStrings("a private conversation", r.own[0]);
    try tt.expectEqual(3, r.own.len);
    const audit_text = try auditText(a, v);
    for ([_][]const u8{
        "Where model calls go\n  can reach a hosted place\n    your messages\n",
        "    definition coder (openrouter:x/y), outside private conversations\n",
        "    the memory writer (claude-haiku): not routed\n",
        "  kept to your own places\n    a private conversation\n",
        "  marked own, at an address that is not this computer or a private network: attic:big",
    }) |part| if (std.mem.indexOf(u8, audit_text, part) == null) {
        std.debug.print("no {s} in:\n{s}\n", .{ part, audit_text });
        return error.TestUnexpectedResult;
    };
    // no places: said, with the model in use
    const none: Table = .{};
    try tt.expect(std.mem.startsWith(u8, try overview(a, .{ .table = &none, .main = "omnigate:claude-sonnet", .private_model = "local:x" }), "No [route] section in config.ini: nothing is routed.\nEvery run's model is [model] model (omnigate:claude-sonnet), or its definition's.\nPrivate conversations: local:x (private_model), and no other.\n"));
    try tt.expect(std.mem.indexOf(u8, try auditText(a, .{ .table = &none, .main = "omnigate:claude-sonnet" }), "no [route] section") != null);
    try tt.expectEqual(0, (try reach(a, .{ .table = &none, .main = "x" })).hosted.len);
    // only hosted places: a private conversation is among those that reach one
    const hosted_only = try tableOf(a, &.{.{ "place", "anthropic:claude hosted" }});
    const rh = try reach(a, .{ .table = &hosted_only, .main = "omnigate:claude-sonnet" });
    try tt.expectEqual(0, rh.own.len);
    try tt.expect(std.mem.indexOf(u8, try overview(a, .{ .table = &hosted_only, .main = "x" }), "a private conversation can reach a hosted place") != null);
}
