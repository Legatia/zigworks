//! PDF, as far as harness needs it: reading a file's objects (the xref
//! table or xref streams and their /Prev chain, object streams, Flate with
//! PNG predictors; a file whose xref doesn't read is scanned for its
//! objects), the text of its pages, the fields of its AcroForm, and a
//! filled copy written as an incremental update (the original bytes first,
//! unchanged). Pure Zig: the files are a stranger's, so every size and
//! depth is bounded, and anything unexpected is an error, never a crash.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No `%PDF-` at the start.
    NotPdf,
    /// The file does not read as a PDF.
    Malformed,
    /// `/Encrypt` in the trailer: its strings and streams can't be read.
    Encrypted,
    /// A filter harness does not decode.
    Unsupported,
    OutOfMemory,
};

/// Most a decoded stream may be.
pub const stream_max = 64 << 20;
/// Most a value may nest.
const depth_max = 64;
/// Most pages read.
pub const pages_max = 2000;

pub const Ref = struct { num: u32, gen: u16 = 0 };

pub const Pair = struct { key: []const u8, value: Value };

pub const Stream = struct {
    dict: []const Pair,
    /// As in the file: still encoded.
    raw: []const u8,
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i64,
    real: f64,
    /// Without its `/`, `#xx` decoded.
    name: []const u8,
    /// The bytes, escapes and hex decoded.
    string: []const u8,
    array: []const Value,
    dict: []const Pair,
    ref: Ref,
    stream: Stream,

    /// `key` of a dictionary or a stream's dictionary.
    pub fn get(v: Value, key: []const u8) ?Value {
        const d: []const Pair = switch (v) {
            .dict => |d| d,
            .stream => |s| s.dict,
            else => return null,
        };
        return lookup(d, key);
    }

    pub fn number(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .real => |r| r,
            else => null,
        };
    }

    pub fn isName(v: Value, n: []const u8) bool {
        return v == .name and std.mem.eql(u8, v.name, n);
    }
};

const nil: Value = .null;

pub fn lookup(d: []const Pair, key: []const u8) ?Value {
    for (d) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
    return null;
}

/// `d` with `key` set to `value` (replaced where it was, else added).
pub fn withKey(a: Allocator, d: []const Pair, key: []const u8, value: Value) ![]const Pair {
    var out: std.ArrayList(Pair) = .empty;
    var done = false;
    for (d) |p| {
        if (std.mem.eql(u8, p.key, key)) {
            if (!done) try out.append(a, .{ .key = key, .value = value });
            done = true;
        } else try out.append(a, p);
    }
    if (!done) try out.append(a, .{ .key = key, .value = value });
    return out.items;
}

/// `d` without `key`.
pub fn withoutKey(a: Allocator, d: []const Pair, key: []const u8) ![]const Pair {
    var out: std.ArrayList(Pair) = .empty;
    for (d) |p| if (!std.mem.eql(u8, p.key, key)) try out.append(a, p);
    return out.items;
}

// ---- lexing and parsing ----

fn isWs(c: u8) bool {
    return c == 0 or c == '\t' or c == '\n' or c == 0x0c or c == '\r' or c == ' ';
}

fn isDelim(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

fn isRegular(c: u8) bool {
    return !isWs(c) and !isDelim(c);
}

pub const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    /// Resolves a stream's `/Length` given by reference.
    doc: ?*Doc = null,

    pub fn skipWs(p: *Parser) void {
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (isWs(c)) {
                p.i += 1;
            } else if (c == '%') {
                while (p.i < p.s.len and p.s[p.i] != '\n' and p.s[p.i] != '\r') p.i += 1;
            } else break;
        }
    }

    fn startsWith(p: *const Parser, w: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], w);
    }

    /// The bare word at the cursor (letters and the like), consumed.
    pub fn keyword(p: *Parser) []const u8 {
        const start = p.i;
        while (p.i < p.s.len and isRegular(p.s[p.i])) p.i += 1;
        return p.s[start..p.i];
    }

    /// Whether the next token is the keyword `w` (consumed if so).
    fn eatKeyword(p: *Parser, w: []const u8) bool {
        p.skipWs();
        if (!p.startsWith(w)) return false;
        const end = p.i + w.len;
        if (end < p.s.len and isRegular(p.s[end])) return false;
        p.i = end;
        return true;
    }

    fn int(p: *Parser) ?i64 {
        p.skipWs();
        const start = p.i;
        if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i = start;
            return null;
        }
        return std.fmt.parseInt(i64, p.s[start..p.i], 10) catch {
            p.i = start;
            return null;
        };
    }

    pub fn value(p: *Parser) Error!Value {
        return p.valueAt(0);
    }

    fn valueAt(p: *Parser, depth: u32) Error!Value {
        if (depth > depth_max) return error.Malformed;
        p.skipWs();
        if (p.i >= p.s.len) return error.Malformed;
        const c = p.s[p.i];
        switch (c) {
            '/' => return .{ .name = try p.name() },
            '(' => return .{ .string = try p.literal() },
            '<' => {
                if (p.i + 1 < p.s.len and p.s[p.i + 1] == '<') return .{ .dict = try p.dict(depth) };
                return .{ .string = try p.hex() };
            },
            '[' => {
                p.i += 1;
                var items: std.ArrayList(Value) = .empty;
                while (true) {
                    p.skipWs();
                    if (p.i >= p.s.len) return error.Malformed;
                    if (p.s[p.i] == ']') {
                        p.i += 1;
                        break;
                    }
                    try items.append(p.a, try p.valueAt(depth + 1));
                }
                return .{ .array = items.items };
            },
            '+', '-', '.', '0'...'9' => return p.numberOrRef(),
            else => {
                const w = p.keyword();
                if (std.mem.eql(u8, w, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, w, "false")) return .{ .boolean = false };
                if (std.mem.eql(u8, w, "null")) return .null;
                return error.Malformed;
            },
        }
    }

    fn numberOrRef(p: *Parser) Error!Value {
        const start = p.i;
        if (p.s[p.i] == '+' or p.s[p.i] == '-') p.i += 1;
        var dot = false;
        while (p.i < p.s.len and (std.ascii.isDigit(p.s[p.i]) or p.s[p.i] == '.')) : (p.i += 1) {
            if (p.s[p.i] == '.') dot = true;
        }
        const tok = p.s[start..p.i];
        if (dot) return .{ .real = std.fmt.parseFloat(f64, tok) catch 0 };
        const n = std.fmt.parseInt(i64, tok, 10) catch return .{ .real = std.fmt.parseFloat(f64, tok) catch 0 };
        // `N G R`
        const save = p.i;
        if (n >= 0 and n <= std.math.maxInt(u32)) {
            if (p.int()) |g| {
                if (g >= 0 and g <= std.math.maxInt(u16) and p.eatKeyword("R")) return .{ .ref = .{ .num = @intCast(n), .gen = @intCast(g) } };
            }
        }
        p.i = save;
        return .{ .int = n };
    }

    fn name(p: *Parser) Error![]const u8 {
        p.i += 1;
        const start = p.i;
        while (p.i < p.s.len and isRegular(p.s[p.i])) p.i += 1;
        const raw = p.s[start..p.i];
        if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
        var out: std.ArrayList(u8) = .empty;
        var k: usize = 0;
        while (k < raw.len) : (k += 1) {
            if (raw[k] == '#' and k + 2 < raw.len + 0 and k + 2 <= raw.len - 1) {
                if (std.fmt.parseInt(u8, raw[k + 1 .. k + 3], 16)) |b| {
                    try out.append(p.a, b);
                    k += 2;
                    continue;
                } else |_| {}
            }
            try out.append(p.a, raw[k]);
        }
        return out.items;
    }

    fn literal(p: *Parser) Error![]const u8 {
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var nest: u32 = 0;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                '(' => {
                    nest += 1;
                    try out.append(p.a, c);
                },
                ')' => {
                    if (nest == 0) return out.items;
                    nest -= 1;
                    try out.append(p.a, c);
                },
                '\\' => {
                    if (p.i >= p.s.len) break;
                    const e = p.s[p.i];
                    p.i += 1;
                    switch (e) {
                        'n' => try out.append(p.a, '\n'),
                        'r' => try out.append(p.a, '\r'),
                        't' => try out.append(p.a, '\t'),
                        'b' => try out.append(p.a, 8),
                        'f' => try out.append(p.a, 12),
                        '\r' => {
                            if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
                        },
                        '\n' => {},
                        '0'...'7' => {
                            var v: u32 = e - '0';
                            var n: u32 = 1;
                            while (n < 3 and p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7') : (n += 1) {
                                v = v * 8 + (p.s[p.i] - '0');
                                p.i += 1;
                            }
                            try out.append(p.a, @truncate(v));
                        },
                        else => try out.append(p.a, e),
                    }
                },
                '\r' => {
                    // an end of line in a string reads as \n
                    if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
                    try out.append(p.a, '\n');
                },
                else => try out.append(p.a, c),
            }
        }
        return error.Malformed;
    }

    fn hex(p: *Parser) Error![]const u8 {
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var hi: ?u8 = null;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            if (c == '>') {
                if (hi) |h| try out.append(p.a, h << 4);
                return out.items;
            }
            if (isWs(c)) continue;
            const v = std.fmt.charToDigit(c, 16) catch return error.Malformed;
            if (hi) |h| {
                try out.append(p.a, (h << 4) | v);
                hi = null;
            } else hi = v;
        }
        return error.Malformed;
    }

    fn dict(p: *Parser, depth: u32) Error![]const Pair {
        p.i += 2;
        var out: std.ArrayList(Pair) = .empty;
        while (true) {
            p.skipWs();
            if (p.i + 1 >= p.s.len) return error.Malformed;
            if (p.s[p.i] == '>' and p.s[p.i + 1] == '>') {
                p.i += 2;
                break;
            }
            if (p.s[p.i] != '/') return error.Malformed;
            const k = try p.name();
            const v = try p.valueAt(depth + 1);
            try out.append(p.a, .{ .key = k, .value = v });
        }
        return out.items;
    }

    /// `N G obj VALUE [stream … endstream] endobj` at the cursor.
    pub fn indirect(p: *Parser) Error!struct { ref: Ref, value: Value } {
        const n = p.int() orelse return error.Malformed;
        const g = p.int() orelse return error.Malformed;
        if (n < 0 or n > std.math.maxInt(u32) or g < 0 or g > std.math.maxInt(u16)) return error.Malformed;
        if (!p.eatKeyword("obj")) return error.Malformed;
        var v = try p.value();
        p.skipWs();
        if (v == .dict and p.startsWith("stream")) {
            p.i += "stream".len;
            if (p.i < p.s.len and p.s[p.i] == '\r') p.i += 1;
            if (p.i < p.s.len and p.s[p.i] == '\n') p.i += 1;
            const start = p.i;
            var len: ?usize = null;
            if (lookup(v.dict, "Length")) |lv| {
                var l = lv;
                if (l == .ref) if (p.doc) |d| {
                    l = d.object(l.ref.num) catch .null;
                };
                if (l == .int and l.int >= 0 and l.int <= p.s.len - start) len = @intCast(l.int);
            }
            // the length is checked against `endstream`; a wrong one is searched for
            var end: usize = 0;
            if (len) |l| {
                var q: Parser = .{ .a = p.a, .s = p.s, .i = start + l };
                q.skipWs();
                if (q.startsWith("endstream")) end = start + l;
            }
            if (end == 0) {
                const at = std.mem.indexOfPos(u8, p.s, start, "endstream") orelse return error.Malformed;
                end = at;
                if (end > start and p.s[end - 1] == '\n') end -= 1;
                if (end > start and p.s[end - 1] == '\r') end -= 1;
            }
            const dd = v.dict;
            v = .{ .stream = .{ .dict = dd, .raw = p.s[start..end] } };
            p.i = end;
            p.skipWs();
            if (p.startsWith("endstream")) p.i += "endstream".len;
        }
        return .{ .ref = .{ .num = @intCast(n), .gen = @intCast(g) }, .value = v };
    }
};

// ---- filters ----

/// A stream's bytes with its filters undone (Flate with predictors,
/// ASCIIHex, ASCII85); error.Unsupported for another filter.
pub fn decode(a: Allocator, s: Stream, doc: ?*Doc) Error![]const u8 {
    var data = s.raw;
    var filters: []const Value = &.{};
    var parms: []const Value = &.{};
    if (lookup(s.dict, "Filter")) |f0| {
        const f = if (doc) |d| try d.resolve(f0) else f0;
        filters = switch (f) {
            .name => try a.dupe(Value, &.{f}),
            .array => |x| x,
            else => &.{},
        };
    }
    if (lookup(s.dict, "DecodeParms") orelse lookup(s.dict, "DP")) |p0| {
        const pv = if (doc) |d| try d.resolve(p0) else p0;
        parms = switch (pv) {
            .dict => try a.dupe(Value, &.{pv}),
            .array => |x| x,
            else => &.{},
        };
    }
    for (filters, 0..) |f, i| {
        if (f != .name) return error.Unsupported;
        const n = f.name;
        const parm: Value = if (i < parms.len) parms[i] else .null;
        if (std.mem.eql(u8, n, "FlateDecode") or std.mem.eql(u8, n, "Fl")) {
            data = try inflate(a, data);
            data = try predict(a, data, parm);
        } else if (std.mem.eql(u8, n, "ASCIIHexDecode") or std.mem.eql(u8, n, "AHx")) {
            var p: Parser = .{ .a = a, .s = try std.mem.concat(a, u8, &.{ "<", data }) };
            if (std.mem.indexOfScalar(u8, data, '>') == null) p.s = try std.mem.concat(a, u8, &.{ "<", data, ">" });
            data = try p.hex();
        } else if (std.mem.eql(u8, n, "ASCII85Decode") or std.mem.eql(u8, n, "A85")) {
            data = try ascii85(a, data);
        } else return error.Unsupported;
    }
    return data;
}

fn inflate(a: Allocator, data: []const u8) Error![]const u8 {
    var in: std.Io.Reader = .fixed(data);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var dec = std.compress.flate.Decompress.init(&in, .zlib, window);
    var out: std.Io.Writer.Allocating = .init(a);
    // what came before a broken end is kept (many writers leave the
    // checksum out)
    var got: usize = 0;
    while (got < stream_max) {
        const n = dec.reader.stream(&out.writer, .limited(stream_max - got)) catch |e| switch (e) {
            error.EndOfStream => break,
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => break,
        };
        got += n;
    }
    if (out.written().len == 0 and data.len > 0) return error.Malformed;
    return out.written();
}

/// PNG predictors (10 to 15); none below 10; TIFF's (2) not taken.
fn predict(a: Allocator, data: []const u8, parm: Value) Error![]const u8 {
    if (parm != .dict) return data;
    const pred = (if (lookup(parm.dict, "Predictor")) |v| v.number() else null) orelse 1;
    if (pred < 10) {
        if (pred == 2) return error.Unsupported;
        return data;
    }
    const colors: usize = @intFromFloat(@max(1, (if (lookup(parm.dict, "Colors")) |v| v.number() else null) orelse 1));
    const bpc: usize = @intFromFloat(@max(1, (if (lookup(parm.dict, "BitsPerComponent")) |v| v.number() else null) orelse 8));
    const cols: usize = @intFromFloat(@max(1, (if (lookup(parm.dict, "Columns")) |v| v.number() else null) orelse 1));
    if (colors > 64 or bpc > 16 or cols > 1 << 20) return error.Malformed;
    const bpp = @max(1, (colors * bpc + 7) / 8);
    const row = (cols * colors * bpc + 7) / 8;
    var out: std.ArrayList(u8) = .empty;
    var prev = try a.alloc(u8, row);
    @memset(prev, 0);
    var cur = try a.alloc(u8, row);
    var i: usize = 0;
    while (i + 1 + row <= data.len) : (i += 1 + row) {
        const ft = data[i];
        const src = data[i + 1 .. i + 1 + row];
        for (src, 0..) |b, k| {
            const left: u8 = if (k >= bpp) cur[k - bpp] else 0;
            const up: u8 = prev[k];
            const ul: u8 = if (k >= bpp) prev[k - bpp] else 0;
            cur[k] = switch (ft) {
                0 => b,
                1 => b +% left,
                2 => b +% up,
                3 => b +% @as(u8, @intCast((@as(u16, left) + up) / 2)),
                4 => b +% paeth(left, up, ul),
                else => return error.Malformed,
            };
        }
        try out.appendSlice(a, cur);
        const t = prev;
        prev = cur;
        cur = t;
    }
    return out.items;
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn ascii85(a: Allocator, data: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var group: [5]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    if (std.mem.startsWith(u8, data, "<~")) i = 2;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (isWs(c)) continue;
        if (c == '~') break;
        if (c == 'z' and n == 0) {
            try out.appendSlice(a, &.{ 0, 0, 0, 0 });
            continue;
        }
        if (c < '!' or c > 'u') return error.Malformed;
        group[n] = c - '!';
        n += 1;
        if (n == 5) {
            try out.appendSlice(a, &a85group(group));
            n = 0;
        }
    }
    if (n > 1) {
        var g = group;
        for (n..5) |k| g[k] = 84;
        const b = a85group(g);
        try out.appendSlice(a, b[0 .. n - 1]);
    }
    return out.items;
}

fn a85group(g: [5]u8) [4]u8 {
    var v: u64 = 0;
    for (g) |d| v = v * 85 + d;
    const x: u32 = @truncate(v);
    return .{ @truncate(x >> 24), @truncate(x >> 16), @truncate(x >> 8), @truncate(x) };
}

// ---- the document ----

pub const Entry = union(enum) {
    offset: struct { at: usize, gen: u16 },
    in_stream: struct { stream: u32, index: u32 },
};

pub const Doc = struct {
    a: Allocator,
    data: []const u8,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    cache: std.AutoHashMapUnmanaged(u32, Value) = .empty,
    trailer: []const Pair = &.{},
    /// Where the newest xref section starts (0: rebuilt by a scan).
    startxref: usize = 0,
    /// The newest section is an xref stream.
    xref_stream: bool = false,
    /// The xref didn't read: the objects were found by a scan.
    rebuilt: bool = false,
    /// Objects being read now (a loop guard).
    reading: u32 = 0,

    pub fn open(a: Allocator, data: []const u8) Error!Doc {
        const head = std.mem.indexOf(u8, data[0..@min(data.len, 1024)], "%PDF-") orelse return error.NotPdf;
        _ = head;
        var d: Doc = .{ .a = a, .data = data };
        const ok = blk: {
            const tail_from = data.len -| 2048;
            const sx = std.mem.lastIndexOf(u8, data[tail_from..], "startxref") orelse break :blk false;
            var p: Parser = .{ .a = a, .s = data, .i = tail_from + sx + "startxref".len };
            const off = p.int() orelse break :blk false;
            if (off <= 0 or off >= data.len) break :blk false;
            d.startxref = @intCast(off);
            var seen: std.ArrayList(usize) = .empty;
            d.readXref(d.startxref, &seen, true) catch |e| {
                if (e == error.OutOfMemory) return e;
                break :blk false;
            };
            break :blk lookup(d.trailer, "Root") != null;
        };
        if (!ok) try d.rebuild();
        if (lookup(d.trailer, "Root") == null) return error.Malformed;
        return d;
    }

    pub fn encrypted(d: *const Doc) bool {
        return lookup(d.trailer, "Encrypt") != null;
    }

    /// Entries are filled newest first: an older section never replaces one.
    fn readXref(d: *Doc, off: usize, seen: *std.ArrayList(usize), newest: bool) Error!void {
        for (seen.items) |s| if (s == off) return;
        if (seen.items.len > 64) return error.Malformed;
        try seen.append(d.a, off);
        var p: Parser = .{ .a = d.a, .s = d.data, .i = off, .doc = d };
        p.skipWs();
        var trailer: []const Pair = undefined;
        if (p.eatKeyword("xref")) {
            while (true) {
                p.skipWs();
                if (p.eatKeyword("trailer")) break;
                const start = p.int() orelse return error.Malformed;
                const count = p.int() orelse return error.Malformed;
                if (start < 0 or count < 0 or count > 10_000_000) return error.Malformed;
                var k: i64 = 0;
                while (k < count) : (k += 1) {
                    const o = p.int() orelse return error.Malformed;
                    const g = p.int() orelse return error.Malformed;
                    p.skipWs();
                    const kind = p.keyword();
                    const num = start + k;
                    if (num > std.math.maxInt(u32) or o < 0 or g < 0 or g > std.math.maxInt(u16)) continue;
                    if (std.mem.eql(u8, kind, "n") and o > 0) {
                        const r = try d.entries.getOrPut(d.a, @intCast(num));
                        if (!r.found_existing) r.value_ptr.* = .{ .offset = .{ .at = @intCast(o), .gen = @intCast(g) } };
                    }
                }
            }
            const t = try p.value();
            if (t != .dict) return error.Malformed;
            trailer = t.dict;
            if (newest) d.trailer = trailer;
            // a hybrid file: the compressed objects are in this stream
            if (lookup(trailer, "XRefStm")) |x| if (x == .int and x.int > 0) {
                _ = d.readXrefStream(@intCast(x.int), false) catch |e| if (e == error.OutOfMemory) return e else &.{};
            };
        } else {
            trailer = try d.readXrefStream(off, newest);
            if (newest) d.xref_stream = true;
        }
        if (lookup(trailer, "Prev")) |pv| if (pv == .int and pv.int > 0 and pv.int < d.data.len) try d.readXref(@intCast(pv.int), seen, false);
    }

    fn readXrefStream(d: *Doc, off: usize, newest: bool) Error![]const Pair {
        var p: Parser = .{ .a = d.a, .s = d.data, .i = off, .doc = d };
        const o = try p.indirect();
        if (o.value != .stream) return error.Malformed;
        const s = o.value.stream;
        if (!(lookup(s.dict, "Type") orelse nil).isName("XRef")) return error.Malformed;
        if (newest) d.trailer = s.dict;
        const w = (lookup(s.dict, "W") orelse return error.Malformed);
        if (w != .array or w.array.len != 3) return error.Malformed;
        var ws: [3]usize = undefined;
        for (w.array, 0..) |x, k| {
            if (x != .int or x.int < 0 or x.int > 8) return error.Malformed;
            ws[k] = @intCast(x.int);
        }
        const size: i64 = if (lookup(s.dict, "Size")) |v| (if (v == .int) v.int else 0) else 0;
        var index: []const Value = &.{ .{ .int = 0 }, .{ .int = size } };
        if (lookup(s.dict, "Index")) |iv| if (iv == .array) {
            index = iv.array;
        };
        const data = try decode(d.a, s, d);
        const row = ws[0] + ws[1] + ws[2];
        if (row == 0) return error.Malformed;
        var at: usize = 0;
        var k: usize = 0;
        while (k + 1 < index.len) : (k += 2) {
            if (index[k] != .int or index[k + 1] != .int) return error.Malformed;
            const first = index[k].int;
            const count = index[k + 1].int;
            if (first < 0 or count < 0) return error.Malformed;
            var j: i64 = 0;
            while (j < count) : (j += 1) {
                if (at + row > data.len) return s.dict;
                const t = if (ws[0] == 0) 1 else field(data[at .. at + ws[0]]);
                const f2 = field(data[at + ws[0] .. at + ws[0] + ws[1]]);
                const f3 = field(data[at + ws[0] + ws[1] .. at + row]);
                at += row;
                const num = first + j;
                if (num > std.math.maxInt(u32)) continue;
                const e: ?Entry = switch (t) {
                    1 => if (f2 > 0 and f2 < d.data.len) .{ .offset = .{ .at = @intCast(f2), .gen = @truncate(f3) } } else null,
                    2 => .{ .in_stream = .{ .stream = @truncate(f2), .index = @truncate(f3) } },
                    else => null,
                };
                if (e) |x| {
                    const r = try d.entries.getOrPut(d.a, @intCast(num));
                    if (!r.found_existing) r.value_ptr.* = x;
                }
            }
        }
        return s.dict;
    }

    fn field(b: []const u8) u64 {
        var v: u64 = 0;
        for (b) |x| v = (v << 8) | x;
        return v;
    }

    /// The objects found by looking for `N G obj` everywhere, the later one
    /// of a number winning, and the trailer from the last `trailer`, an xref
    /// stream, or the catalog.
    fn rebuild(d: *Doc) Error!void {
        d.rebuilt = true;
        d.entries = .empty;
        d.cache = .empty;
        d.trailer = &.{};
        d.startxref = 0;
        d.xref_stream = false;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, d.data, i, "obj")) |at| : (i = at + 3) {
            if (at + 3 < d.data.len and isRegular(d.data[at + 3])) continue;
            // back over "N G "
            var j = at;
            while (j > 0 and isWs(d.data[j - 1])) j -= 1;
            const g_end = j;
            while (j > 0 and std.ascii.isDigit(d.data[j - 1])) j -= 1;
            if (j == g_end) continue;
            const g_start = j;
            while (j > 0 and isWs(d.data[j - 1])) j -= 1;
            if (j == g_start) continue;
            const n_end = j;
            while (j > 0 and std.ascii.isDigit(d.data[j - 1])) j -= 1;
            if (j == n_end) continue;
            if (j > 0 and isRegular(d.data[j - 1])) continue;
            const num = std.fmt.parseInt(u32, d.data[j..n_end], 10) catch continue;
            const gen = std.fmt.parseInt(u16, d.data[g_start..g_end], 10) catch continue;
            try d.entries.put(d.a, num, .{ .offset = .{ .at = j, .gen = gen } });
        }
        if (std.mem.lastIndexOf(u8, d.data, "trailer")) |t| {
            var p: Parser = .{ .a = d.a, .s = d.data, .i = t + "trailer".len, .doc = d };
            if (p.value()) |v| {
                if (v == .dict) d.trailer = v.dict;
            } else |e| if (e == error.OutOfMemory) return e;
        }
        // object streams' members, and an xref stream's or the catalog's
        // place as the trailer
        var nums: std.ArrayList(u32) = .empty;
        var it = d.entries.keyIterator();
        while (it.next()) |k| try nums.append(d.a, k.*);
        std.mem.sort(u32, nums.items, {}, std.sort.asc(u32));
        for (nums.items) |n| {
            const v = d.object(n) catch |e| if (e == error.OutOfMemory) return e else continue;
            const ty = v.get("Type") orelse continue;
            if (ty.isName("ObjStm") and v == .stream) {
                const members = d.streamMembers(v.stream) catch |e| if (e == error.OutOfMemory) return e else continue;
                for (members, 0..) |m, idx| {
                    const r = try d.entries.getOrPut(d.a, m);
                    if (!r.found_existing) r.value_ptr.* = .{ .in_stream = .{ .stream = n, .index = @intCast(idx) } };
                }
            } else if (ty.isName("XRef") and v == .stream and lookup(d.trailer, "Root") == null) {
                d.trailer = v.stream.dict;
            }
        }
        if (lookup(d.trailer, "Root") == null) {
            for (nums.items) |n| {
                const v = d.object(n) catch continue;
                if ((v.get("Type") orelse nil).isName("Catalog")) {
                    d.trailer = try withKey(d.a, d.trailer, "Root", .{ .ref = .{ .num = n } });
                    break;
                }
            }
        }
    }

    fn streamMembers(d: *Doc, s: Stream) Error![]const u32 {
        const data = try decode(d.a, s, d);
        const n = (lookup(s.dict, "N") orelse return error.Malformed);
        if (n != .int or n.int < 0 or n.int > 1_000_000) return error.Malformed;
        var p: Parser = .{ .a = d.a, .s = data };
        var out: std.ArrayList(u32) = .empty;
        var k: i64 = 0;
        while (k < n.int) : (k += 1) {
            const num = p.int() orelse return error.Malformed;
            _ = p.int() orelse return error.Malformed;
            if (num < 0 or num > std.math.maxInt(u32)) return error.Malformed;
            try out.append(d.a, @intCast(num));
        }
        return out.items;
    }

    /// Object `num` (null when there is none).
    pub fn object(d: *Doc, num: u32) Error!Value {
        if (d.cache.get(num)) |v| return v;
        const e = d.entries.get(num) orelse return .null;
        if (d.reading > 16) return error.Malformed;
        d.reading += 1;
        defer d.reading -= 1;
        const v: Value = switch (e) {
            .offset => |o| blk: {
                var p: Parser = .{ .a = d.a, .s = d.data, .i = o.at, .doc = d };
                const got = p.indirect() catch |err| {
                    if (err == error.OutOfMemory) return err;
                    break :blk .null;
                };
                if (got.ref.num != num) break :blk .null;
                break :blk got.value;
            },
            .in_stream => |pk| blk: {
                if (pk.stream == num) break :blk .null;
                const sv = try d.object(pk.stream);
                if (sv != .stream) break :blk .null;
                const data = try decode(d.a, sv.stream, d);
                const n = (lookup(sv.stream.dict, "N") orelse break :blk .null);
                const first = (lookup(sv.stream.dict, "First") orelse break :blk .null);
                if (n != .int or first != .int or first.int < 0 or first.int > data.len) break :blk .null;
                if (pk.index >= n.int) break :blk .null;
                var p: Parser = .{ .a = d.a, .s = data };
                var k: u32 = 0;
                var off: i64 = -1;
                while (k <= pk.index) : (k += 1) {
                    const on = p.int() orelse break :blk .null;
                    const oo = p.int() orelse break :blk .null;
                    if (k == pk.index and on == num) off = oo;
                }
                if (off < 0 or first.int + off > data.len) break :blk .null;
                var q: Parser = .{ .a = d.a, .s = data, .i = @intCast(first.int + off), .doc = d };
                break :blk q.value() catch |err| {
                    if (err == error.OutOfMemory) return err;
                    break :blk .null;
                };
            },
        };
        try d.cache.put(d.a, num, v);
        return v;
    }

    /// `v`, or what it refers to (a chain of references followed).
    pub fn resolve(d: *Doc, v: Value) Error!Value {
        var x = v;
        var hops: u32 = 0;
        while (x == .ref) : (hops += 1) {
            if (hops > 32) return error.Malformed;
            x = try d.object(x.ref.num);
        }
        return x;
    }

    /// `key` of dictionary `v`, resolved.
    pub fn get(d: *Doc, v: Value, key: []const u8) Error!?Value {
        const x = v.get(key) orelse return null;
        const r = try d.resolve(x);
        return if (r == .null) null else r;
    }

    pub fn root(d: *Doc) Error!Value {
        return d.resolve(lookup(d.trailer, "Root") orelse return error.Malformed);
    }

    /// The pages in order, with their inherited resources.
    pub fn pages(d: *Doc) Error![]const Page {
        var out: std.ArrayList(Page) = .empty;
        const cat = try d.root();
        const top = cat.get("Pages") orelse return out.items;
        try d.walkPages(top, null, &out, 0);
        return out.items;
    }

    fn walkPages(d: *Doc, node_v: Value, res: ?Value, out: *std.ArrayList(Page), depth: u32) Error!void {
        if (depth > 32 or out.items.len >= pages_max) return;
        const node = try d.resolve(node_v);
        if (node != .dict) return;
        const own_res = try d.get(node, "Resources");
        const r = own_res orelse res;
        const kids = (try d.get(node, "Kids")) orelse {
            try out.append(d.a, .{ .dict = node, .ref = if (node_v == .ref) node_v.ref else null, .resources = r });
            return;
        };
        if (kids != .array) return;
        for (kids.array) |k| try d.walkPages(k, r, out, depth + 1);
    }
};

pub const Page = struct { dict: Value, ref: ?Ref, resources: ?Value };

// ---- a page's picture ----

/// What a page shows as a picture, for reading it as one (a scan).
pub const Picture = union(enum) {
    /// The page draws no image.
    none,
    /// A JPEG: the stream as it is in the file is the picture's file.
    jpeg: []const u8,
    /// An image in an encoding this reader does not turn into a file
    /// (JBIG2, CCITT, JPEG 2000, Flate).
    other,
};

/// The largest image a page draws from its resources (a stencil mask is
/// not one), looked for two forms deep.
pub fn pagePicture(d: *Doc, p: Page) Error!Picture {
    var best: Best = .{};
    if (p.resources) |r| try picturesIn(d, r, &best, 0);
    return best.pic;
}

const Best = struct { area: f64 = 0, pic: Picture = .none };

fn picturesIn(d: *Doc, res_v: Value, best: *Best, depth: u32) Error!void {
    if (depth > 2) return;
    const res = try d.resolve(res_v);
    const xo = (try d.get(res, "XObject")) orelse return;
    if (xo != .dict) return;
    for (xo.dict) |pair| {
        const v = d.resolve(pair.value) catch continue;
        if (v != .stream) continue;
        const sub = (try d.get(v, "Subtype")) orelse continue;
        if (sub.isName("Form")) {
            if (try d.get(v, "Resources")) |r| try picturesIn(d, r, best, depth + 1);
            continue;
        }
        if (!sub.isName("Image")) continue;
        if (try d.get(v, "ImageMask")) |m| if (m == .boolean and m.boolean) continue;
        const w = if (try d.get(v, "Width")) |x| x.number() orelse 0 else 0;
        const h = if (try d.get(v, "Height")) |x| x.number() orelse 0 else 0;
        if (w * h <= best.area) continue;
        best.area = w * h;
        best.pic = if (try onlyJpeg(d, v.stream)) .{ .jpeg = v.stream.raw } else .other;
    }
}

/// Whether a stream's one filter is DCTDecode and its bytes start as a
/// JPEG file does.
fn onlyJpeg(d: *Doc, s: Stream) Error!bool {
    const f0 = lookup(s.dict, "Filter") orelse return false;
    const f = try d.resolve(f0);
    const one: Value = switch (f) {
        .name => f,
        .array => |x| if (x.len == 1) try d.resolve(x[0]) else return false,
        else => return false,
    };
    if (!one.isName("DCTDecode") and !one.isName("DCT")) return false;
    return std.mem.startsWith(u8, s.raw, "\xff\xd8");
}

// ---- text strings ----

/// PDFDocEncoding's 0x80 to 0xA0, as code points (0 for none).
const pdfdoc_high = [33]u21{ 0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044, 0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018, 0x2019, 0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160, 0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0, 0x20AC };

/// A text string (UTF-16BE with its mark, UTF-8 with its mark, or
/// PDFDocEncoding) as UTF-8.
pub fn textString(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (s.len >= 2 and s[0] == 0xFE and s[1] == 0xFF) {
        var i: usize = 2;
        while (i + 1 < s.len) : (i += 2) {
            var cp: u21 = (@as(u21, s[i]) << 8) | s[i + 1];
            if (cp >= 0xD800 and cp < 0xDC00 and i + 3 < s.len) {
                const lo: u21 = (@as(u21, s[i + 2]) << 8) | s[i + 3];
                if (lo >= 0xDC00 and lo < 0xE000) {
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    i += 2;
                }
            }
            try appendCp(a, &out, cp);
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) return s[3..];
    for (s) |b| try appendCp(a, &out, if (b >= 0x80 and b <= 0xA0) pdfdoc_high[b - 0x80] else b);
    return out.items;
}

fn appendCp(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp == 0) return;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xFFFD, &buf) catch unreachable;
    try out.appendSlice(a, buf[0..n]);
}

/// UTF-8 as a text string: PDFDocEncoding when it fits (ASCII and
/// Latin-1 above 0xA0), else UTF-16BE with its mark.
pub fn encodeText(a: Allocator, s: []const u8) ![]const u8 {
    var simple: std.ArrayList(u8) = .empty;
    var ok = true;
    var view = std.unicode.Utf8View.init(s) catch return s;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if ((cp >= 0x20 and cp < 0x7F) or cp == '\n' or cp == '\r' or cp == '\t' or (cp > 0xA0 and cp <= 0xFF)) {
            try simple.append(a, @intCast(cp));
        } else {
            ok = false;
            break;
        }
    }
    if (ok) return simple.items;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 0xFE, 0xFF });
    it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            const hi: u16 = @intCast(0xD800 + (v >> 10));
            const lo: u16 = @intCast(0xDC00 + (v & 0x3FF));
            try out.appendSlice(a, &.{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) });
        } else {
            const u: u16 = @intCast(cp);
            try out.appendSlice(a, &.{ @truncate(u >> 8), @truncate(u) });
        }
    }
    return out.items;
}

// ---- writing values ----

pub fn write(a: Allocator, out: *std.ArrayList(u8), v: Value) error{OutOfMemory}!void {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .boolean => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .int => |i| try out.print(a, "{d}", .{i}),
        .real => |r| try writeReal(a, out, r),
        .name => |n| try writeName(a, out, n),
        .string => |s| try writeString(a, out, s),
        .array => |xs| {
            try out.append(a, '[');
            for (xs, 0..) |x, i| {
                if (i > 0) try out.append(a, ' ');
                try write(a, out, x);
            }
            try out.append(a, ']');
        },
        .dict => |d| try writeDict(a, out, d),
        .ref => |r| try out.print(a, "{d} {d} R", .{ r.num, r.gen }),
        .stream => |s| {
            try writeDict(a, out, try withKey(a, s.dict, "Length", .{ .int = @intCast(s.raw.len) }));
            try out.appendSlice(a, "\nstream\n");
            try out.appendSlice(a, s.raw);
            try out.appendSlice(a, "\nendstream");
        },
    }
}

fn writeDict(a: Allocator, out: *std.ArrayList(u8), d: []const Pair) !void {
    try out.appendSlice(a, "<<");
    for (d) |p| {
        try writeName(a, out, p.key);
        try out.append(a, ' ');
        try write(a, out, p.value);
    }
    try out.appendSlice(a, ">>");
}

pub fn writeReal(a: Allocator, out: *std.ArrayList(u8), r: f64) !void {
    if (!std.math.isFinite(r)) return out.append(a, '0');
    const rounded = @round(r * 1000) / 1000;
    if (@abs(rounded) < 1e15 and rounded == @trunc(rounded)) return out.print(a, "{d}", .{@as(i64, @intFromFloat(rounded))});
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d:.3}", .{rounded}) catch return out.append(a, '0');
    var t = s;
    while (t.len > 0 and t[t.len - 1] == '0') t = t[0 .. t.len - 1];
    if (t.len > 0 and t[t.len - 1] == '.') t = t[0 .. t.len - 1];
    try out.appendSlice(a, t);
}

fn writeName(a: Allocator, out: *std.ArrayList(u8), n: []const u8) !void {
    try out.append(a, '/');
    for (n) |c| {
        if (c < 0x21 or c > 0x7e or isDelim(c) or c == '#') {
            try out.print(a, "#{X:0>2}", .{c});
        } else try out.append(a, c);
    }
}

pub fn writeString(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var plain = true;
    for (s) |c| if (c < 0x20 or c > 0x7e) {
        plain = false;
        break;
    };
    if (!plain) {
        try out.append(a, '<');
        for (s) |c| try out.print(a, "{X:0>2}", .{c});
        try out.append(a, '>');
        return;
    }
    try out.append(a, '(');
    for (s) |c| {
        if (c == '(' or c == ')' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, ')');
}

/// An incremental update of `d`'s file: `objects` (new versions of old
/// numbers, or new numbers) after the original bytes, then an xref section
/// of the same kind as the newest one, with /Prev. `catalog` replaces the
/// trailer's /Root when set.
pub fn update(a: Allocator, d: *Doc, objects: []const Obj) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, d.data);
    if (d.data.len > 0 and d.data[d.data.len - 1] != '\n' and d.data[d.data.len - 1] != '\r') try out.append(a, '\n');
    const sorted = try a.dupe(Obj, objects);
    std.mem.sort(Obj, sorted, {}, struct {
        fn lt(_: void, x: Obj, y: Obj) bool {
            return x.ref.num < y.ref.num;
        }
    }.lt);
    const offsets = try a.alloc(usize, sorted.len);
    var size: u32 = @intCast(@max(0, (if (lookup(d.trailer, "Size")) |v| (if (v == .int) v.int else 0) else 0)));
    var it = d.entries.keyIterator();
    while (it.next()) |k| size = @max(size, k.* + 1);
    for (sorted, offsets) |o, *at| {
        at.* = out.items.len;
        try out.print(a, "{d} {d} obj\n", .{ o.ref.num, o.ref.gen });
        try write(a, &out, o.value);
        try out.appendSlice(a, "\nendobj\n");
        size = @max(size, o.ref.num + 1);
    }
    var tr: std.ArrayList(Pair) = .empty;
    for ([_][]const u8{ "Root", "Info", "ID" }) |k| if (lookup(d.trailer, k)) |v| try tr.append(a, .{ .key = k, .value = v });
    const prev: ?usize = if (d.startxref > 0) d.startxref else null;
    // after a scan there is no section to point back to: every object is
    // listed, in a stream (some may sit in object streams)
    if (d.xref_stream or d.rebuilt) {
        const self_num = size;
        size += 1;
        const xref_at = out.items.len;
        const Row = struct { num: u32, kind: u8, f2: u32, f3: u16 };
        var list: std.ArrayList(Row) = .empty;
        for (sorted, offsets) |o, at| try list.append(a, .{ .num = o.ref.num, .kind = 1, .f2 = @intCast(at), .f3 = o.ref.gen });
        if (d.rebuilt) {
            var eit = d.entries.iterator();
            while (eit.next()) |e| {
                const replaced = for (sorted) |o| {
                    if (o.ref.num == e.key_ptr.*) break true;
                } else false;
                if (replaced) continue;
                try list.append(a, switch (e.value_ptr.*) {
                    .offset => |o| .{ .num = e.key_ptr.*, .kind = 1, .f2 = @intCast(o.at), .f3 = o.gen },
                    .in_stream => |s| .{ .num = e.key_ptr.*, .kind = 2, .f2 = s.stream, .f3 = @truncate(s.index) },
                });
            }
        }
        try list.append(a, .{ .num = self_num, .kind = 1, .f2 = @intCast(xref_at), .f3 = 0 });
        std.mem.sort(Row, list.items, {}, struct {
            fn lt(_: void, x: Row, y: Row) bool {
                return x.num < y.num;
            }
        }.lt);
        var rows: std.ArrayList(u8) = .empty;
        var index: std.ArrayList(Value) = .empty;
        var i: usize = 0;
        while (i < list.items.len) {
            var j = i + 1;
            while (j < list.items.len and list.items[j].num == list.items[j - 1].num + 1) j += 1;
            try index.appendSlice(a, &.{ .{ .int = list.items[i].num }, .{ .int = @intCast(j - i) } });
            for (list.items[i..j]) |r| try rows.appendSlice(a, &.{ r.kind, @truncate(r.f2 >> 24), @truncate(r.f2 >> 16), @truncate(r.f2 >> 8), @truncate(r.f2), @truncate(r.f3 >> 8), @truncate(r.f3) });
            i = j;
        }
        var dict: std.ArrayList(Pair) = .empty;
        try dict.appendSlice(a, &.{
            .{ .key = "Type", .value = .{ .name = "XRef" } },
            .{ .key = "Size", .value = .{ .int = size } },
            .{ .key = "W", .value = .{ .array = &.{ .{ .int = 1 }, .{ .int = 4 }, .{ .int = 2 } } } },
            .{ .key = "Index", .value = .{ .array = index.items } },
        });
        try dict.appendSlice(a, tr.items);
        if (prev) |p| try dict.append(a, .{ .key = "Prev", .value = .{ .int = @intCast(p) } });
        try out.print(a, "{d} 0 obj\n", .{self_num});
        try write(a, &out, .{ .stream = .{ .dict = dict.items, .raw = rows.items } });
        try out.appendSlice(a, "\nendobj\n");
        try out.print(a, "startxref\n{d}\n%%EOF\n", .{xref_at});
        return out.items;
    }
    const xref_at = out.items.len;
    try out.appendSlice(a, "xref\n");
    var i: usize = 0;
    while (i < sorted.len) {
        var j = i + 1;
        while (j < sorted.len and sorted[j].ref.num == sorted[j - 1].ref.num + 1) j += 1;
        try out.print(a, "{d} {d}\n", .{ sorted[i].ref.num, j - i });
        for (i..j) |k| try out.print(a, "{d:0>10} {d:0>5} n\r\n", .{ offsets[k], sorted[k].ref.gen });
        i = j;
    }
    try out.appendSlice(a, "trailer\n");
    var dict: std.ArrayList(Pair) = .empty;
    try dict.append(a, .{ .key = "Size", .value = .{ .int = size } });
    try dict.appendSlice(a, tr.items);
    if (prev) |p| try dict.append(a, .{ .key = "Prev", .value = .{ .int = @intCast(p) } });
    try writeDict(a, &out, dict.items);
    try out.print(a, "\nstartxref\n{d}\n%%EOF\n", .{xref_at});
    return out.items;
}

pub const Obj = struct { ref: Ref, value: Value };

/// The next free object number of `d`.
pub fn nextNum(d: *const Doc) u32 {
    var size: u32 = @intCast(@max(0, @min(std.math.maxInt(u32) - 1, (if (lookup(d.trailer, "Size")) |v| (if (v == .int) v.int else 0) else 0))));
    var it = d.entries.keyIterator();
    while (it.next()) |k| size = @max(size, k.* + 1);
    return size;
}

// ---- text of pages ----

/// The text of the pages, each after a `--- page N ---` line, at most
/// `max` bytes. A font with no usable encoding gives nothing.
pub fn text(a: Allocator, d: *Doc, max: usize) Error![]const u8 {
    if (d.encrypted()) return error.Encrypted;
    var out: std.ArrayList(u8) = .empty;
    const ps = try d.pages();
    for (ps, 1..) |pg, n| {
        if (out.items.len >= max) break;
        try out.print(a, "--- page {d} ---\n", .{n});
        var tx: TextOut = .{ .a = a, .d = d, .out = &out, .max = max };
        const contents = (try d.get(pg.dict, "Contents")) orelse continue;
        var parts: std.ArrayList(u8) = .empty;
        const list: []const Value = if (contents == .array) contents.array else &.{contents};
        for (list) |c0| {
            const c = try d.resolve(c0);
            if (c != .stream) continue;
            const data = decode(a, c.stream, d) catch |e| if (e == error.OutOfMemory) return e else continue;
            try parts.appendSlice(a, data);
            try parts.append(a, '\n');
        }
        tx.run(parts.items, pg.resources, 0) catch |e| if (e == error.OutOfMemory) return e;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    }
    if (out.items.len > max) out.items.len = max;
    return out.items;
}

const Font = struct {
    /// code → text (a ToUnicode map); null: a simple font's encoding.
    map: ?std.AutoHashMapUnmanaged(u32, []const u8) = null,
    /// Bytes per code in `map`.
    code_len: u8 = 1,
    /// A simple font's code → code point (WinAnsi with differences).
    simple: [256]u21 = winansi,
    /// A composite font without ToUnicode: nothing can be read.
    unreadable: bool = false,
};

const TextOut = struct {
    a: Allocator,
    d: *Doc,
    out: *std.ArrayList(u8),
    max: usize,
    fonts: std.StringHashMapUnmanaged(Font) = .empty,
    font: ?Font = null,
    last_y: ?f64 = null,

    fn newline(t: *TextOut) !void {
        if (t.out.items.len > 0 and t.out.items[t.out.items.len - 1] != '\n') try t.out.append(t.a, '\n');
    }

    fn space(t: *TextOut) !void {
        if (t.out.items.len > 0) {
            const c = t.out.items[t.out.items.len - 1];
            if (c != ' ' and c != '\n') try t.out.append(t.a, ' ');
        }
    }

    fn show(t: *TextOut, s: []const u8) !void {
        const f = t.font orelse Font{};
        if (f.unreadable) return;
        if (f.map) |m| {
            var i: usize = 0;
            while (i < s.len) {
                const n = @min(f.code_len, s.len - i);
                var code: u32 = 0;
                for (s[i .. i + n]) |b| code = (code << 8) | b;
                if (m.get(code)) |u| try t.out.appendSlice(t.a, u);
                i += n;
            }
            return;
        }
        for (s) |b| try appendCp(t.a, t.out, f.simple[b]);
    }

    fn run(t: *TextOut, content: []const u8, res: ?Value, depth: u32) Error!void {
        if (depth > 3) return;
        var p: Parser = .{ .a = t.a, .s = content };
        var ops: std.ArrayList(Value) = .empty;
        while (true) {
            if (t.out.items.len >= t.max) return;
            p.skipWs();
            if (p.i >= p.s.len) break;
            const c = p.s[p.i];
            const is_operand = switch (c) {
                '/', '(', '<', '[', '+', '-', '.', '0'...'9' => true,
                else => false,
            };
            if (is_operand) {
                const v = p.value() catch {
                    p.i += 1;
                    ops.clearRetainingCapacity();
                    continue;
                };
                if (ops.items.len < 64) try ops.append(t.a, v);
                continue;
            }
            const op = p.keyword();
            if (op.len == 0) {
                p.i += 1;
                ops.clearRetainingCapacity();
                continue;
            }
            const o = ops.items;
            if (std.mem.eql(u8, op, "Tf")) {
                if (o.len >= 2 and o[0] == .name) t.font = try t.fontOf(o[0].name, res);
            } else if (std.mem.eql(u8, op, "Tj")) {
                if (o.len >= 1 and o[o.len - 1] == .string) try t.show(o[o.len - 1].string);
            } else if (std.mem.eql(u8, op, "'") or std.mem.eql(u8, op, "\"")) {
                try t.newline();
                if (o.len >= 1 and o[o.len - 1] == .string) try t.show(o[o.len - 1].string);
            } else if (std.mem.eql(u8, op, "TJ")) {
                if (o.len >= 1 and o[o.len - 1] == .array) for (o[o.len - 1].array) |x| switch (x) {
                    .string => |s| try t.show(s),
                    .int, .real => if ((x.number() orelse 0) < -200) try t.space(),
                    else => {},
                };
            } else if (std.mem.eql(u8, op, "Td") or std.mem.eql(u8, op, "TD")) {
                if (o.len >= 2) {
                    const ty = o[1].number() orelse 0;
                    const tx = o[0].number() orelse 0;
                    if (ty != 0) try t.newline() else if (tx > 1) try t.space();
                }
            } else if (std.mem.eql(u8, op, "T*")) {
                try t.newline();
            } else if (std.mem.eql(u8, op, "Tm")) {
                if (o.len >= 6) {
                    const y = o[5].number() orelse 0;
                    if (t.last_y) |ly| {
                        if (@abs(ly - y) > 1) try t.newline() else try t.space();
                    }
                    t.last_y = y;
                }
            } else if (std.mem.eql(u8, op, "ET")) {
                try t.space();
            } else if (std.mem.eql(u8, op, "BI")) {
                // an inline image: its bytes are not content
                const end = std.mem.indexOfPos(u8, p.s, p.i, "EI") orelse p.s.len;
                var e = end;
                while (e < p.s.len) {
                    const after = e + 2;
                    if ((e == 0 or isWs(p.s[e - 1])) and (after >= p.s.len or isWs(p.s[after]))) break;
                    e = std.mem.indexOfPos(u8, p.s, e + 2, "EI") orelse p.s.len;
                }
                p.i = @min(p.s.len, e + 2);
            } else if (std.mem.eql(u8, op, "Do")) {
                if (o.len >= 1 and o[0] == .name) try t.form(o[0].name, res, depth);
            }
            ops.clearRetainingCapacity();
        }
    }

    fn form(t: *TextOut, name: []const u8, res: ?Value, depth: u32) Error!void {
        const r = res orelse return;
        const xo = (try t.d.get(r, "XObject")) orelse return;
        const x = (try t.d.get(xo, name)) orelse return;
        if (x != .stream or !(x.get("Subtype") orelse nil).isName("Form")) return;
        const data = decode(t.a, x.stream, t.d) catch |e| if (e == error.OutOfMemory) return e else return;
        const own = try t.d.get(x, "Resources");
        const saved = t.font;
        defer t.font = saved;
        var inner: TextOut = .{ .a = t.a, .d = t.d, .out = t.out, .max = t.max };
        try inner.run(data, own orelse res, depth + 1);
    }

    fn fontOf(t: *TextOut, name: []const u8, res: ?Value) Error!?Font {
        if (t.fonts.get(name)) |f| return f;
        const r = res orelse return null;
        const fonts = (try t.d.get(r, "Font")) orelse return null;
        const fv = (try t.d.get(fonts, name)) orelse return null;
        var f: Font = .{};
        if (try t.d.get(fv, "ToUnicode")) |tu| if (tu == .stream) {
            if (decode(t.a, tu.stream, t.d)) |cmap| {
                try parseCMap(t.a, cmap, &f);
            } else |e| if (e == error.OutOfMemory) return e;
        };
        if (f.map == null) {
            if ((fv.get("Subtype") orelse nil).isName("Type0")) {
                f.unreadable = true;
            } else if (try t.d.get(fv, "Encoding")) |enc| {
                const base: Value = if (enc == .name) enc else (enc.get("BaseEncoding") orelse nil);
                if (base.isName("MacRomanEncoding")) {
                    for (0x80..0x100) |b| f.simple[b] = macroman_high[b - 0x80];
                }
                if (enc == .dict) if (try t.d.get(enc, "Differences")) |diffs| if (diffs == .array) {
                    var code: usize = 0;
                    for (diffs.array) |x| switch (x) {
                        .int => |i| code = @intCast(std.math.clamp(i, 0, 255)),
                        .name => |n| {
                            if (code < 256) {
                                if (glyphCp(n)) |cp| f.simple[code] = cp;
                            }
                            code += 1;
                        },
                        else => {},
                    };
                };
            }
        }
        try t.fonts.put(t.a, name, f);
        return f;
    }
};

fn parseCMap(a: Allocator, cmap: []const u8, f: *Font) Error!void {
    var map: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var p: Parser = .{ .a = a, .s = cmap };
    var code_len: u8 = 1;
    var mode: enum { none, char, range } = .none;
    var ops: std.ArrayList(Value) = .empty;
    while (true) {
        p.skipWs();
        if (p.i >= p.s.len) break;
        const c = p.s[p.i];
        if (c == '/' or c == '(' or c == '<' or c == '[' or std.ascii.isDigit(c)) {
            const v = p.value() catch {
                p.i += 1;
                continue;
            };
            try ops.append(a, v);
            if (mode == .char and ops.items.len == 2) {
                if (ops.items[0] == .string and ops.items[1] == .string) {
                    const src = ops.items[0].string;
                    if (src.len > 0 and src.len <= 4) {
                        code_len = @max(code_len, @as(u8, @intCast(src.len)));
                        try map.put(a, beInt(src), try utf16be(a, ops.items[1].string));
                    }
                }
                ops.clearRetainingCapacity();
            } else if (mode == .range and ops.items.len == 3) {
                const lo_s = ops.items[0];
                const hi_s = ops.items[1];
                if (lo_s == .string and hi_s == .string and lo_s.string.len > 0 and lo_s.string.len <= 4) {
                    code_len = @max(code_len, @as(u8, @intCast(lo_s.string.len)));
                    const lo = beInt(lo_s.string);
                    const hi = beInt(hi_s.string);
                    if (hi >= lo and hi - lo < 65536) {
                        switch (ops.items[2]) {
                            .string => |dst| {
                                var k: u32 = 0;
                                while (k <= hi - lo) : (k += 1) {
                                    const d2 = try a.dupe(u8, dst);
                                    if (d2.len >= 2) {
                                        var last: u16 = (@as(u16, d2[d2.len - 2]) << 8) | d2[d2.len - 1];
                                        last +%= @truncate(k);
                                        d2[d2.len - 2] = @truncate(last >> 8);
                                        d2[d2.len - 1] = @truncate(last);
                                    }
                                    try map.put(a, lo + k, try utf16be(a, d2));
                                }
                            },
                            .array => |xs| for (xs, 0..) |x, k| {
                                if (k > hi - lo) break;
                                if (x == .string) try map.put(a, lo + @as(u32, @intCast(k)), try utf16be(a, x.string));
                            },
                            else => {},
                        }
                    }
                }
                ops.clearRetainingCapacity();
            }
            continue;
        }
        const w = p.keyword();
        if (w.len == 0) {
            p.i += 1;
            continue;
        }
        if (std.mem.eql(u8, w, "beginbfchar")) mode = .char else if (std.mem.eql(u8, w, "beginbfrange")) mode = .range else if (std.mem.startsWith(u8, w, "end")) mode = .none;
        ops.clearRetainingCapacity();
    }
    if (map.count() > 0) {
        f.map = map;
        f.code_len = code_len;
    }
}

fn beInt(s: []const u8) u32 {
    var v: u32 = 0;
    for (s) |b| v = (v << 8) | b;
    return v;
}

fn utf16be(a: Allocator, s: []const u8) ![]const u8 {
    return textString(a, try std.mem.concat(a, u8, &.{ "\xFE\xFF", s }));
}

/// WinAnsiEncoding as code points (StandardEncoding's letters agree for
/// the text that matters here).
const winansi: [256]u21 = blk: {
    var t: [256]u21 = undefined;
    for (0..256) |i| t[i] = if (i < 0x20) 0 else i;
    const high = [32]u21{ 0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0, 0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178 };
    for (high, 0..) |cp, i| t[0x80 + i] = cp;
    t['\n'] = '\n';
    break :blk t;
};

/// MacRoman's upper half.
const macroman_high = [128]u21{
    0xC4,   0xC5,   0xC7,   0xC9,   0xD1,   0xD6,   0xDC,   0xE1,   0xE0,   0xE2,   0xE4,   0xE3,   0xE5,   0xE7,   0xE9,   0xE8,
    0xEA,   0xEB,   0xED,   0xEC,   0xEE,   0xEF,   0xF1,   0xF3,   0xF2,   0xF4,   0xF6,   0xF5,   0xFA,   0xF9,   0xFB,   0xFC,
    0x2020, 0xB0,   0xA2,   0xA3,   0xA7,   0x2022, 0xB6,   0xDF,   0xAE,   0xA9,   0x2122, 0xB4,   0xA8,   0x2260, 0xC6,   0xD8,
    0x221E, 0xB1,   0x2264, 0x2265, 0xA5,   0xB5,   0x2202, 0x2211, 0x220F, 0x3C0,  0x222B, 0xAA,   0xBA,   0x3A9,  0xE6,   0xF8,
    0xBF,   0xA1,   0xAC,   0x221A, 0x192,  0x2248, 0x2206, 0xAB,   0xBB,   0x2026, 0xA0,   0xC0,   0xC3,   0xD5,   0x152,  0x153,
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0xF7,   0x25CA, 0xFF,   0x178,  0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
    0x2021, 0xB7,   0x201A, 0x201E, 0x2030, 0xC2,   0xCA,   0xC1,   0xCB,   0xC8,   0xCD,   0xCE,   0xCF,   0xCC,   0xD3,   0xD4,
    0xF8FF, 0xD2,   0xDA,   0xDB,   0xD9,   0x131,  0x2C6,  0x2DC,  0xAF,   0x2D8,  0x2D9,  0x2DA,  0xB8,   0x2DD,  0x2DB,  0x2C7,
};

/// A glyph name's code point: one letter, `uniXXXX`, or a common name.
fn glyphCp(n: []const u8) ?u21 {
    if (n.len == 1) return n[0];
    if (n.len == 7 and std.mem.startsWith(u8, n, "uni")) return std.fmt.parseInt(u21, n[3..], 16) catch null;
    const names = [_]struct { []const u8, u21 }{
        .{ "space", ' ' },            .{ "exclam", '!' },       .{ "quotedbl", '"' },      .{ "numbersign", '#' },
        .{ "dollar", '$' },           .{ "percent", '%' },      .{ "ampersand", '&' },     .{ "quotesingle", '\'' },
        .{ "parenleft", '(' },        .{ "parenright", ')' },   .{ "asterisk", '*' },      .{ "plus", '+' },
        .{ "comma", ',' },            .{ "hyphen", '-' },       .{ "period", '.' },        .{ "slash", '/' },
        .{ "zero", '0' },             .{ "one", '1' },          .{ "two", '2' },           .{ "three", '3' },
        .{ "four", '4' },             .{ "five", '5' },         .{ "six", '6' },           .{ "seven", '7' },
        .{ "eight", '8' },            .{ "nine", '9' },         .{ "colon", ':' },         .{ "semicolon", ';' },
        .{ "less", '<' },             .{ "equal", '=' },        .{ "greater", '>' },       .{ "question", '?' },
        .{ "at", '@' },               .{ "bracketleft", '[' },  .{ "backslash", '\\' },    .{ "bracketright", ']' },
        .{ "underscore", '_' },       .{ "quoteleft", 0x2018 }, .{ "quoteright", 0x2019 }, .{ "quotedblleft", 0x201C },
        .{ "quotedblright", 0x201D }, .{ "endash", 0x2013 },    .{ "emdash", 0x2014 },     .{ "bullet", 0x2022 },
        .{ "Euro", 0x20AC },          .{ "fi", 0xFB01 },        .{ "fl", 0xFB02 },         .{ "ellipsis", 0x2026 },
    };
    for (names) |x| if (std.mem.eql(u8, x[0], n)) return x[1];
    return null;
}

// ---- forms ----

pub const Kind = enum { text, checkbox, radio, pushbutton, choice, signature };

pub const Widget = struct {
    /// Its own object; the field's when they are one object.
    ref: Ref,
    rect: [4]f64 = .{ 0, 0, 0, 0 },
    /// A button's state when on ("" for none).
    on: []const u8 = "",
    /// From 1; null: on no page found.
    page: ?u32 = null,
};

pub const Field = struct {
    /// The full name (`parent.child`), as UTF-8.
    name: []const u8,
    kind: Kind,
    /// UTF-8 text, or a button's state; "" for none.
    value: []const u8 = "",
    /// A choice's options as shown, a radio group's or checkbox's on
    /// states (with /Opt: its labels).
    options: []const []const u8 = &.{},
    /// A choice's export values (the same as `options` without pairs);
    /// a radio group's states in the order of `options`.
    exports: []const []const u8 = &.{},
    tooltip: []const u8 = "",
    required: bool = false,
    read_only: bool = false,
    multiline: bool = false,
    comb: bool = false,
    password: bool = false,
    combo: bool = false,
    editable: bool = false,
    multi: bool = false,
    max_len: ?u32 = null,
    /// The field's own object (where /V goes).
    ref: Ref,
    widgets: []const Widget = &.{},
    /// Default appearance (inherited, or the AcroForm's).
    da: []const u8 = "",
    /// 0 left, 1 centre, 2 right.
    q: i64 = 0,

    pub fn page(f: Field) ?u32 {
        for (f.widgets) |w| if (w.page) |p| return p;
        return null;
    }
};

pub const Form = struct {
    fields: []const Field,
    acro: []const Pair,
    /// The AcroForm's own object; null: it sits in the catalog.
    acro_ref: ?Ref,
    xfa: bool,

    pub fn find(f: Form, name: []const u8) ?*const Field {
        for (f.fields) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }
};

pub const FormError = Error || error{ NoForm, XfaOnly };

/// The fields of `d`'s AcroForm.
pub fn form(a: Allocator, d: *Doc) FormError!Form {
    if (d.encrypted()) return error.Encrypted;
    const cat = try d.root();
    if (cat != .dict) return error.Malformed;
    const acro_v = cat.get("AcroForm") orelse return error.NoForm;
    const acro = try d.resolve(acro_v);
    if (acro != .dict) return error.NoForm;
    const xfa = acro.get("XFA") != null;
    const fields_v = (try d.get(acro, "Fields")) orelse return if (xfa) error.XfaOnly else error.NoForm;
    if (fields_v != .array or fields_v.array.len == 0) return if (xfa) error.XfaOnly else error.NoForm;
    // which page each annotation is on
    var page_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (try d.pages(), 1..) |pg, n| {
        const annots = (try d.get(pg.dict, "Annots")) orelse continue;
        if (annots != .array) continue;
        for (annots.array) |an| if (an == .ref) try page_of.put(a, an.ref.num, @intCast(n));
    }
    var w: Walker = .{ .a = a, .d = d, .page_of = &page_of };
    const da: []const u8 = if (try d.get(acro, "DA")) |x| (if (x == .string) x.string else "") else "";
    for (fields_v.array) |fv| try w.walk(fv, "", .{ .da = da }, 0);
    if (w.out.items.len == 0) return if (xfa) error.XfaOnly else error.NoForm;
    return .{ .fields = w.out.items, .acro = acro.dict, .acro_ref = if (acro_v == .ref) acro_v.ref else null, .xfa = xfa };
}

const Inherit = struct {
    ft: []const u8 = "",
    ff: i64 = 0,
    da: []const u8 = "",
    q: i64 = 0,
    v: ?Value = null,
    opt: ?Value = null,
    maxlen: ?i64 = null,
};

const Walker = struct {
    a: Allocator,
    d: *Doc,
    page_of: *std.AutoHashMapUnmanaged(u32, u32),
    out: std.ArrayList(Field) = .empty,
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn walk(w: *Walker, node_v: Value, parent: []const u8, inh0: Inherit, depth: u32) FormError!void {
        if (depth > 32 or w.out.items.len > 5000) return;
        if (node_v != .ref) return;
        if (w.seen.contains(node_v.ref.num)) return;
        try w.seen.put(w.a, node_v.ref.num, {});
        const node = try w.d.resolve(node_v);
        if (node != .dict) return;
        var inh = inh0;
        if (try w.d.get(node, "FT")) |x| if (x == .name) {
            inh.ft = x.name;
        };
        if (try w.d.get(node, "Ff")) |x| if (x == .int) {
            inh.ff = x.int;
        };
        if (try w.d.get(node, "DA")) |x| if (x == .string) {
            inh.da = x.string;
        };
        if (try w.d.get(node, "Q")) |x| if (x == .int) {
            inh.q = x.int;
        };
        if (try w.d.get(node, "V")) |x| inh.v = x;
        if (try w.d.get(node, "Opt")) |x| inh.opt = x;
        if (try w.d.get(node, "MaxLen")) |x| if (x == .int) {
            inh.maxlen = x.int;
        };
        const t: ?[]const u8 = if (try w.d.get(node, "T")) |x| (if (x == .string) try textString(w.a, x.string) else null) else null;
        const name = if (t) |x| (if (parent.len > 0) try std.fmt.allocPrint(w.a, "{s}.{s}", .{ parent, x }) else x) else parent;
        // kids with a name are fields; those without are its widgets
        var widgets: std.ArrayList(Widget) = .empty;
        var subfields = false;
        if (try w.d.get(node, "Kids")) |kids| if (kids == .array) for (kids.array) |k| {
            const kd = try w.d.resolve(k);
            if (kd != .dict) continue;
            if (kd.get("T") != null) {
                subfields = true;
                try w.walk(k, name, inh, depth + 1);
            } else if (k == .ref) {
                try widgets.append(w.a, try w.widget(k.ref, kd));
            }
        };
        if (subfields and widgets.items.len == 0) return;
        if (t == null and parent.len == 0) return;
        if (widgets.items.len == 0) {
            if (node.get("Subtype") == null and node.get("Rect") == null) return;
            try widgets.append(w.a, try w.widget(node_v.ref, node));
        }
        try w.add(name, node_v.ref, node, inh, widgets.items);
    }

    fn widget(w: *Walker, ref: Ref, kd: Value) Error!Widget {
        var out: Widget = .{ .ref = ref, .page = w.page_of.get(ref.num) };
        if (try w.d.get(kd, "Rect")) |r| if (r == .array and r.array.len == 4) {
            for (r.array, 0..) |x, i| out.rect[i] = (try w.d.resolve(x)).number() orelse 0;
        };
        if (out.page == null) if (kd.get("P")) |p| if (p == .ref) {
            for (try w.d.pages(), 1..) |pg, n| if (pg.ref) |pr| if (pr.num == p.ref.num) {
                out.page = @intCast(n);
            };
        };
        if (try w.d.get(kd, "AP")) |ap| if (try w.d.get(ap, "N")) |n| if (n == .dict) for (n.dict) |p| {
            if (!std.mem.eql(u8, p.key, "Off")) {
                out.on = p.key;
                break;
            }
        };
        return out;
    }

    fn add(w: *Walker, name: []const u8, ref: Ref, node: Value, inh: Inherit, widgets: []const Widget) FormError!void {
        const ff = inh.ff;
        var f: Field = .{
            .name = name,
            .kind = .text,
            .ref = ref,
            .widgets = widgets,
            .da = inh.da,
            .q = inh.q,
            .read_only = ff & 1 != 0,
            .required = ff & 2 != 0,
        };
        if (try w.d.get(node, "TU")) |x| if (x == .string) {
            f.tooltip = try textString(w.a, x.string);
        };
        const ft = inh.ft;
        if (std.mem.eql(u8, ft, "Btn")) {
            f.kind = if (ff & (1 << 16) != 0) .pushbutton else if (ff & (1 << 15) != 0) .radio else .checkbox;
            var states: std.ArrayList([]const u8) = .empty;
            for (widgets) |wd| if (wd.on.len > 0) {
                for (states.items) |s| {
                    if (std.mem.eql(u8, s, wd.on)) break;
                } else try states.append(w.a, wd.on);
            };
            f.exports = states.items;
            f.options = states.items;
            // /Opt gives a label for each widget, in order
            if (inh.opt) |o| if (o == .array and o.array.len == widgets.len) {
                var labels: std.ArrayList([]const u8) = .empty;
                var ex: std.ArrayList([]const u8) = .empty;
                for (o.array, widgets) |x, wd| {
                    const xr = try w.d.resolve(x);
                    if (xr != .string or wd.on.len == 0) continue;
                    try labels.append(w.a, try textString(w.a, xr.string));
                    try ex.append(w.a, wd.on);
                }
                if (labels.items.len == widgets.len) {
                    f.options = labels.items;
                    f.exports = ex.items;
                }
            };
            if (inh.v) |v| if (v == .name and !std.mem.eql(u8, v.name, "Off")) {
                f.value = v.name;
            };
            if (f.value.len == 0) for (widgets) |wd| {
                const kd = try w.d.object(wd.ref.num);
                if (kd.get("AS")) |as| if (as == .name and !std.mem.eql(u8, as.name, "Off") and f.kind == .checkbox) {
                    f.value = as.name;
                };
            };
        } else if (std.mem.eql(u8, ft, "Ch")) {
            f.kind = .choice;
            f.combo = ff & (1 << 17) != 0;
            f.editable = ff & (1 << 18) != 0;
            f.multi = ff & (1 << 21) != 0;
            var shown: std.ArrayList([]const u8) = .empty;
            var ex: std.ArrayList([]const u8) = .empty;
            if (inh.opt) |o| if (o == .array) for (o.array) |x0| {
                const x = try w.d.resolve(x0);
                switch (x) {
                    .string => |s| {
                        const u = try textString(w.a, s);
                        try shown.append(w.a, u);
                        try ex.append(w.a, u);
                    },
                    .array => |pair| if (pair.len == 2) {
                        const e = try w.d.resolve(pair[0]);
                        const s = try w.d.resolve(pair[1]);
                        if (e == .string and s == .string) {
                            try ex.append(w.a, try textString(w.a, e.string));
                            try shown.append(w.a, try textString(w.a, s.string));
                        }
                    },
                    else => {},
                }
            };
            f.options = shown.items;
            f.exports = ex.items;
            if (inh.v) |v| switch (v) {
                .string => |s| f.value = try textString(w.a, s),
                .array => |xs| {
                    var parts: std.ArrayList(u8) = .empty;
                    for (xs) |x| if (x == .string) {
                        if (parts.items.len > 0) try parts.appendSlice(w.a, ", ");
                        try parts.appendSlice(w.a, try textString(w.a, x.string));
                    };
                    f.value = parts.items;
                },
                else => {},
            };
        } else if (std.mem.eql(u8, ft, "Sig")) {
            f.kind = .signature;
        } else if (std.mem.eql(u8, ft, "Tx") or ft.len == 0) {
            if (ft.len == 0) return;
            f.kind = .text;
            f.multiline = ff & (1 << 12) != 0;
            f.password = ff & (1 << 13) != 0;
            f.comb = ff & (1 << 24) != 0;
            if (inh.maxlen) |m| if (m > 0 and m < 1 << 20) {
                f.max_len = @intCast(m);
            };
            if (inh.v) |v| if (v == .string) {
                f.value = try textString(w.a, v.string);
            };
        } else return;
        try w.out.append(w.a, f);
    }
};

// ---- filling ----

pub const Input = union(enum) { text: []const u8, on: bool };

pub const Set = struct { name: []const u8, value: Input };

/// Why a fill was refused: the field and the reason, for the agent.
pub const Refusal = struct { field: []const u8 = "", why: []const u8 = "" };

/// Words in a field's name or tooltip that make it a place to sign.
const sign_words = [_][]const u8{ "signat", "sign here", "unterschrift", "firma", "podpis", "handtekening" };

/// Whether `f` is a place for the owner's signature.
pub fn isSignature(f: Field) bool {
    if (f.kind == .signature) return true;
    if (f.kind != .text) return false;
    for ([_][]const u8{ f.name, f.tooltip }) |s| for (sign_words) |w| if (std.ascii.findIgnoreCase(s, w) != null) return true;
    return false;
}

/// The filled copy of `d`'s file, as an incremental update; null with
/// `why` set when a value is refused (nothing is written then).
pub fn fill(a: Allocator, d: *Doc, f: Form, sets: []const Set, why: *Refusal) FormError!?[]u8 {
    var changed: std.AutoArrayHashMapUnmanaged(u32, Obj) = .empty;
    var next = nextNum(d);
    var added: std.ArrayList(Obj) = .empty;
    const dr: ?Value = if (lookup(f.acro, "DR")) |x| try d.resolve(x) else null;
    for (sets) |s| {
        const fld = f.find(s.name) orelse {
            why.* = .{ .field = s.name, .why = try std.fmt.allocPrint(a, "no field has this name{s}", .{try nearNames(a, f, s.name)}) };
            return null;
        };
        if (fld.read_only) {
            why.* = .{ .field = s.name, .why = "the field is read-only" };
            return null;
        }
        if (isSignature(fld.*)) {
            why.* = .{ .field = s.name, .why = "a place to sign: the owner signs by hand, nothing is written there" };
            return null;
        }
        switch (fld.kind) {
            .pushbutton => {
                why.* = .{ .field = s.name, .why = "a button, not a value" };
                return null;
            },
            .signature => unreachable,
            .text, .choice => {
                const txt = switch (s.value) {
                    .text => |x| x,
                    .on => {
                        why.* = .{ .field = s.name, .why = "takes text, not true or false" };
                        return null;
                    },
                };
                var stored = txt;
                var shown = txt;
                if (fld.kind == .text) {
                    if (fld.max_len) |m| if ((std.unicode.utf8CountCodepoints(txt) catch txt.len) > m) {
                        why.* = .{ .field = s.name, .why = try std.fmt.allocPrint(a, "at most {d} characters", .{m}) };
                        return null;
                    };
                    if (!fld.multiline and std.mem.indexOfAny(u8, txt, "\r\n") != null) {
                        why.* = .{ .field = s.name, .why = "one line only" };
                        return null;
                    }
                } else {
                    // an option by what it shows or what it exports
                    var found = false;
                    for (fld.options, fld.exports) |o, e| if (std.mem.eql(u8, o, txt) or std.mem.eql(u8, e, txt)) {
                        stored = e;
                        shown = o;
                        found = true;
                    };
                    if (!found and !(fld.combo and fld.editable)) {
                        why.* = .{ .field = s.name, .why = try std.fmt.allocPrint(a, "not one of its options: {s}", .{try std.mem.join(a, ", ", fld.options)}) };
                        return null;
                    }
                }
                const fobj = try objectFor(a, d, &changed, fld.ref);
                {
                    const nd = try withKey(a, fobj.value.dict, "V", .{ .string = try encodeText(a, stored) });
                    fobj.value = .{ .dict = nd };
                }
                for (fld.widgets) |wd| {
                    const ap = try appearance(a, d, dr, fld.*, wd, shown);
                    const wobj = try objectFor(a, d, &changed, wd.ref);
                    if (ap) |stream| {
                        const r: Ref = .{ .num = next };
                        next += 1;
                        try added.append(a, .{ .ref = r, .value = stream });
                        {
                            const nd = try withKey(a, wobj.value.dict, "AP", .{ .dict = try a.dupe(Pair, &.{.{ .key = "N", .value = .{ .ref = r } }}) });
                            wobj.value = .{ .dict = nd };
                        }
                    } else {
                        // the old look would show the old value: the viewer draws it
                        {
                            const nd = try withoutKey(a, wobj.value.dict, "AP");
                            wobj.value = .{ .dict = nd };
                        }
                    }
                }
            },
            .checkbox, .radio => {
                var state: []const u8 = "Off";
                switch (s.value) {
                    .on => |on| {
                        if (on) {
                            if (fld.kind == .radio) {
                                why.* = .{ .field = s.name, .why = try std.fmt.allocPrint(a, "a radio group: give one of {s}", .{try std.mem.join(a, ", ", fld.options)}) };
                                return null;
                            }
                            state = if (fld.exports.len > 0) fld.exports[0] else "Yes";
                        }
                    },
                    .text => |x| {
                        const off = std.ascii.eqlIgnoreCase(x, "off") or std.ascii.eqlIgnoreCase(x, "false") or std.ascii.eqlIgnoreCase(x, "no") or x.len == 0;
                        const yes = std.ascii.eqlIgnoreCase(x, "true") or std.ascii.eqlIgnoreCase(x, "yes") or std.ascii.eqlIgnoreCase(x, "on");
                        if (!off) {
                            var found = false;
                            for (fld.options, fld.exports) |o, e| if (std.mem.eql(u8, o, x) or std.mem.eql(u8, e, x)) {
                                state = e;
                                found = true;
                            };
                            if (!found and yes and fld.kind == .checkbox and fld.exports.len > 0) {
                                state = fld.exports[0];
                                found = true;
                            }
                            if (!found) {
                                why.* = .{ .field = s.name, .why = try std.fmt.allocPrint(a, "not one of its states: {s} (or Off)", .{try std.mem.join(a, ", ", fld.options)}) };
                                return null;
                            }
                        }
                    },
                }
                const fobj = try objectFor(a, d, &changed, fld.ref);
                {
                    const nd = try withKey(a, fobj.value.dict, "V", .{ .name = state });
                    fobj.value = .{ .dict = nd };
                }
                for (fld.widgets) |wd| {
                    const wobj = try objectFor(a, d, &changed, wd.ref);
                    const as = if (wd.on.len > 0 and std.mem.eql(u8, wd.on, state)) state else "Off";
                    {
                        const nd = try withKey(a, wobj.value.dict, "AS", .{ .name = as });
                        wobj.value = .{ .dict = nd };
                    }
                }
            },
        }
    }
    // the form asks viewers to draw what has no appearance, without XFA
    var acro = try withKey(a, f.acro, "NeedAppearances", .{ .boolean = true });
    acro = try withoutKey(a, acro, "XFA");
    if (f.acro_ref) |r| {
        const o = try objectFor(a, d, &changed, r);
        o.value = .{ .dict = acro };
    } else {
        const rr = lookup(d.trailer, "Root") orelse return error.Malformed;
        if (rr != .ref) return error.Malformed;
        const o = try objectFor(a, d, &changed, rr.ref);
        {
            const nd = try withKey(a, o.value.dict, "AcroForm", .{ .dict = acro });
            o.value = .{ .dict = nd };
        }
    }
    var all: std.ArrayList(Obj) = .empty;
    try all.appendSlice(a, changed.values());
    try all.appendSlice(a, added.items);
    return try update(a, d, all.items);
}

fn objectFor(a: Allocator, d: *Doc, changed: *std.AutoArrayHashMapUnmanaged(u32, Obj), r: Ref) Error!*Obj {
    const g = try changed.getOrPut(a, r.num);
    if (!g.found_existing) {
        const v = try d.object(r.num);
        if (v != .dict) return error.Malformed;
        const gen: u16 = if (d.entries.get(r.num)) |e| (if (e == .offset) e.offset.gen else 0) else r.gen;
        g.value_ptr.* = .{ .ref = .{ .num = r.num, .gen = gen }, .value = v };
    }
    return g.value_ptr;
}

/// Up to three names with `name`'s last part in them, said as a hint.
fn nearNames(a: Allocator, f: Form, name: []const u8) ![]const u8 {
    const last = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[i + 1 ..] else name;
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (f.fields) |x| {
        if (n == 3) break;
        if (last.len > 0 and std.ascii.findIgnoreCase(x.name, last) != null) {
            try out.appendSlice(a, if (n == 0) "; did you mean " else ", ");
            try out.appendSlice(a, x.name);
            n += 1;
        }
    }
    return out.items;
}

/// Helvetica's widths (1/1000 em) for 0x20 to 0x7E.
const helv_widths = [95]u16{ 278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278, 556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556, 1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778, 667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556, 333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556, 556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584 };

fn charWidth(c: u8, mono: bool) f64 {
    if (mono) return 0.6;
    if (c >= 0x20 and c <= 0x7e) return @as(f64, @floatFromInt(helv_widths[c - 0x20])) / 1000;
    return 0.556;
}

fn textWidth(s: []const u8, size: f64, mono: bool) f64 {
    var w: f64 = 0;
    for (s) |c| w += charWidth(c, mono);
    return w * size;
}

/// UTF-8 as WinAnsi bytes; null when a character has no place there.
pub fn winAnsi(a: Allocator, s: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var view = std.unicode.Utf8View.init(s) catch return null;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if ((cp >= 0x20 and cp < 0x7f) or (cp >= 0xA0 and cp <= 0xFF)) {
            try out.append(a, @intCast(cp));
            continue;
        }
        if (cp == '\n') {
            try out.append(a, '\n');
            continue;
        }
        for (winansi[0x80..0xA0], 0x80..) |w, b| {
            if (w != 0 and w == cp) {
                try out.append(a, @intCast(b));
                break;
            }
        } else return null;
    }
    return out.items;
}

/// A text or choice widget's look with `shown` in it, in its /DA font
/// from /DR; null when that can't be drawn (no font, or text outside
/// WinAnsi).
fn appearance(a: Allocator, d: *Doc, dr: ?Value, f: Field, wd: Widget, shown: []const u8) Error!?Value {
    const res = dr orelse return null;
    const fonts = (try d.get(res, "Font")) orelse return null;
    // "/Helv 0 Tf 0 g": the font, its size, and the rest (colour)
    var p: Parser = .{ .a = a, .s = f.da };
    var font: []const u8 = "";
    var size: f64 = 0;
    var rest: std.ArrayList(u8) = .empty;
    var ops: std.ArrayList(Value) = .empty;
    while (true) {
        p.skipWs();
        if (p.i >= p.s.len) break;
        const c = p.s[p.i];
        if (c == '/' or c == '(' or c == '[' or c == '<' or c == '-' or c == '.' or std.ascii.isDigit(c)) {
            try ops.append(a, p.value() catch return null);
            continue;
        }
        const op = p.keyword();
        if (op.len == 0) return null;
        if (std.mem.eql(u8, op, "Tf") and ops.items.len >= 2 and ops.items[0] == .name) {
            font = ops.items[0].name;
            size = ops.items[1].number() orelse 0;
        } else {
            for (ops.items) |v| {
                try write(a, &rest, v);
                try rest.append(a, ' ');
            }
            try rest.appendSlice(a, op);
            try rest.append(a, ' ');
        }
        ops.clearRetainingCapacity();
    }
    if (font.len == 0) return null;
    const font_v = fonts.get(font) orelse return null;
    const fd = try d.resolve(font_v);
    const base: []const u8 = if (fd.get("BaseFont")) |b| (if (b == .name) b.name else "") else "";
    const mono = std.mem.indexOf(u8, base, "Courier") != null;
    const bytes = (try winAnsi(a, shown)) orelse return null;
    const w = @abs(wd.rect[2] - wd.rect[0]);
    const h = @abs(wd.rect[3] - wd.rect[1]);
    if (w < 1 or h < 1) return null;
    if (size <= 0) {
        size = if (f.multiline) 10 else @min(12, @max(4, h * 0.66));
        if (!f.multiline and !f.comb) {
            const tw = textWidth(bytes, size, mono);
            if (tw > w - 4 and tw > 0) size = @max(4, size * (w - 4) / tw);
        }
    }
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "/Tx BMC\nq\n1 1 ");
    try writeReal(a, &body, w - 2);
    try body.append(a, ' ');
    try writeReal(a, &body, h - 2);
    try body.appendSlice(a, " re W n\nBT\n");
    try writeName(a, &body, font);
    try body.append(a, ' ');
    try writeReal(a, &body, size);
    try body.appendSlice(a, " Tf ");
    try body.appendSlice(a, rest.items);
    try body.append(a, '\n');
    if (f.comb and f.max_len != null and f.max_len.? > 0) {
        const cell = w / @as(f64, @floatFromInt(f.max_len.?));
        const y = (h - size) / 2 + size * 0.22;
        for (bytes, 0..) |c, i| {
            const x = cell * @as(f64, @floatFromInt(i)) + (cell - charWidth(c, mono) * size) / 2;
            try body.appendSlice(a, "1 0 0 1 ");
            try writeReal(a, &body, x);
            try body.append(a, ' ');
            try writeReal(a, &body, y);
            try body.appendSlice(a, " Tm ");
            try writeString(a, &body, &.{c});
            try body.appendSlice(a, " Tj\n");
        }
    } else {
        var lines: std.ArrayList([]const u8) = .empty;
        if (f.multiline) {
            var paras = std.mem.splitScalar(u8, bytes, '\n');
            while (paras.next()) |para| try wrap(a, &lines, para, size, w - 4, mono);
        } else try lines.append(a, bytes);
        const lead = size * 1.15;
        var y = if (f.multiline) h - 2 - size else (h - size) / 2 + size * 0.22;
        for (lines.items) |ln| {
            const tw = textWidth(ln, size, mono);
            const x: f64 = switch (f.q) {
                1 => (w - tw) / 2,
                2 => w - 2 - tw,
                else => 2,
            };
            try body.appendSlice(a, "1 0 0 1 ");
            try writeReal(a, &body, x);
            try body.append(a, ' ');
            try writeReal(a, &body, y);
            try body.appendSlice(a, " Tm ");
            try writeString(a, &body, ln);
            try body.appendSlice(a, " Tj\n");
            y -= lead;
        }
    }
    try body.appendSlice(a, "ET\nQ\nEMC");
    const bbox: []const Value = try a.dupe(Value, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .real = w }, .{ .real = h } });
    const font_res: []const Pair = try a.dupe(Pair, &.{.{ .key = font, .value = font_v }});
    const resources: []const Pair = try a.dupe(Pair, &.{.{ .key = "Font", .value = .{ .dict = font_res } }});
    const dict: []const Pair = try a.dupe(Pair, &.{
        .{ .key = "Type", .value = .{ .name = "XObject" } },
        .{ .key = "Subtype", .value = .{ .name = "Form" } },
        .{ .key = "BBox", .value = .{ .array = bbox } },
        .{ .key = "Resources", .value = .{ .dict = resources } },
    });
    return .{ .stream = .{ .dict = dict, .raw = body.items } };
}

fn wrap(a: Allocator, lines: *std.ArrayList([]const u8), para: []const u8, size: f64, width: f64, mono: bool) !void {
    var start: usize = 0;
    var last_space: ?usize = null;
    var i: usize = 0;
    while (i < para.len) : (i += 1) {
        if (para[i] == ' ') last_space = i;
        if (textWidth(para[start .. i + 1], size, mono) > width and i > start) {
            const cut = if (last_space) |sp| (if (sp > start) sp else i) else i;
            try lines.append(a, para[start..cut]);
            start = if (cut < para.len and para[cut] == ' ') cut + 1 else cut;
            last_space = null;
            i = start;
            if (i >= para.len) break;
        }
    }
    if (start <= para.len) try lines.append(a, para[start..]);
}

// ---- tests ----

const tt = std.testing;

/// A PDF made of `objs` (object N+1 is `objs[N]`), with a classic xref
/// table and `trailer_extra` in its trailer.
pub fn testPdf(a: Allocator, objs: []const []const u8, trailer_extra: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n");
    const offs = try a.alloc(usize, objs.len);
    for (objs, 0..) |o, i| {
        offs[i] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, o });
    }
    const x = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f\r\n", .{objs.len + 1});
    for (offs) |o| try out.print(a, "{d:0>10} 00000 n\r\n", .{o});
    try out.print(a, "trailer\n<</Size {d} /Root 1 0 R{s}>>\nstartxref\n{d}\n%%EOF\n", .{ objs.len + 1, trailer_extra, x });
    return out.items;
}

/// `data` as a zlib stream of stored blocks.
pub fn zlibStored(a: Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 0x78, 0x01 });
    var i: usize = 0;
    while (true) {
        const n = @min(data.len - i, 65535);
        const last = i + n == data.len;
        try out.append(a, if (last) 1 else 0);
        const len: u16 = @intCast(n);
        try out.appendSlice(a, &.{ @truncate(len), @truncate(len >> 8), @truncate(~len), @truncate(~len >> 8) });
        try out.appendSlice(a, data[i .. i + n]);
        i += n;
        if (last) break;
    }
    var ad: std.hash.Adler32 = .{};
    ad.update(data);
    const s = ad.adler;
    try out.appendSlice(a, &.{ @truncate(s >> 24), @truncate(s >> 16), @truncate(s >> 8), @truncate(s) });
    return out.items;
}

/// A form: a text field (merged with its widget), a checkbox, a radio
/// group of two, a combo box, a read-only field, a signature field, and a
/// text field called "Signature of holder".
pub fn testForm(a: Allocator, extra_acro: []const u8) ![]u8 {
    return testPdf(a, &.{
        "<</Type /Catalog /Pages 2 0 R /AcroForm 4 0 R>>",
        "<</Type /Pages /Kids [3 0 R] /Count 1>>",
        "<</Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R 7 0 R 9 0 R 10 0 R 11 0 R 12 0 R 13 0 R 14 0 R] /Contents 15 0 R /Resources <</Font <</F1 5 0 R>>>>>>",
        try std.fmt.allocPrint(a, "<</Fields [6 0 R 7 0 R 8 0 R 11 0 R 12 0 R 13 0 R 14 0 R] /DR <</Font <</Helv 5 0 R>>>> /DA (/Helv 0 Tf 0 g){s}>>", .{extra_acro}),
        "<</Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding>>",
        "<</FT /Tx /T (holder.name) /TU (Name of registered holder) /Type /Annot /Subtype /Widget /Rect [100 700 300 720] /P 3 0 R /F 4 /MaxLen 40 /Ff 2>>",
        "<</FT /Btn /T (lost) /Type /Annot /Subtype /Widget /Rect [100 650 112 662] /AS /Off /AP <</N <</Yes 16 0 R /Off 16 0 R>>>>>>",
        "<</FT /Btn /Ff 49152 /T (delivery) /Kids [9 0 R 10 0 R] /V /Off>>",
        "<</Parent 8 0 R /Type /Annot /Subtype /Widget /Rect [100 600 112 612] /AS /Off /AP <</N <</drs 16 0 R /Off 16 0 R>>>>>>",
        "<</Parent 8 0 R /Type /Annot /Subtype /Widget /Rect [150 600 162 612] /AS /Off /AP <</N <</cert 16 0 R /Off 16 0 R>>>>>>",
        "<</FT /Ch /Ff 131072 /T (state) /Opt [(Ohio) [(TX) (Texas)]] /Type /Annot /Subtype /Widget /Rect [100 550 200 570] /DA (/Helv 10 Tf 0 0 1 rg)>>",
        "<</FT /Tx /T (account) /V (C0001234) /Ff 1 /Type /Annot /Subtype /Widget /Rect [100 500 200 520]>>",
        "<</FT /Sig /T (sig1) /Type /Annot /Subtype /Widget /Rect [100 400 300 440]>>",
        "<</FT /Tx /T (Signature of holder) /Type /Annot /Subtype /Widget /Rect [100 350 300 380]>>",
        "<</Length 44>>\nstream\nBT /F1 12 Tf 72 740 Td (Transfer form) Tj ET\nendstream",
        "<</Type /XObject /Subtype /Form /BBox [0 0 12 12] /Length 0>>\nstream\n\nendstream",
    }, "");
}

test "a_form_lists_its_fields_with_types_values_options_and_pages" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try testForm(a, "");
    var d = try Doc.open(a, data);
    const f = try form(a, &d);
    try tt.expectEqual(7, f.fields.len);
    const name = f.find("holder.name").?;
    try tt.expectEqual(Kind.text, name.kind);
    try tt.expect(name.required);
    try tt.expectEqual(40, name.max_len.?);
    try tt.expectEqualStrings("Name of registered holder", name.tooltip);
    try tt.expectEqual(1, name.page().?);
    const lost = f.find("lost").?;
    try tt.expectEqual(Kind.checkbox, lost.kind);
    try tt.expectEqualStrings("Yes", lost.options[0]);
    const radio = f.find("delivery").?;
    try tt.expectEqual(Kind.radio, radio.kind);
    try tt.expectEqual(2, radio.options.len);
    try tt.expectEqualStrings("drs", radio.options[0]);
    try tt.expectEqualStrings("cert", radio.options[1]);
    try tt.expectEqual(1, radio.page().?);
    const st = f.find("state").?;
    try tt.expectEqual(Kind.choice, st.kind);
    try tt.expect(st.combo);
    try tt.expectEqualStrings("Texas", st.options[1]);
    try tt.expectEqualStrings("TX", st.exports[1]);
    try tt.expect(f.find("account").?.read_only);
    try tt.expectEqualStrings("C0001234", f.find("account").?.value);
    try tt.expectEqual(Kind.signature, f.find("sig1").?.kind);
    try tt.expect(isSignature(f.find("Signature of holder").?.*));
    try tt.expect(!isSignature(name.*));
}

test "a_filled_copy_keeps_the_original_bytes_and_reads_back_with_its_values" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try testForm(a, " /XFA 16 0 R");
    var d = try Doc.open(a, data);
    const f = try form(a, &d);
    try tt.expect(f.xfa);
    var why: Refusal = .{};
    const out = (try fill(a, &d, f, &.{
        .{ .name = "holder.name", .value = .{ .text = "Ann Müller (Jr.)" } },
        .{ .name = "lost", .value = .{ .on = true } },
        .{ .name = "delivery", .value = .{ .text = "cert" } },
        .{ .name = "state", .value = .{ .text = "Texas" } },
    }, &why)).?;
    try tt.expect(std.mem.startsWith(u8, out, data));
    try tt.expect(std.mem.endsWith(u8, out, "%%EOF\n"));
    var d2 = try Doc.open(a, out);
    try tt.expect(!d2.rebuilt);
    const f2 = try form(a, &d2);
    try tt.expect(!f2.xfa);
    try tt.expectEqualStrings("Ann Müller (Jr.)", f2.find("holder.name").?.value);
    try tt.expectEqualStrings("Yes", f2.find("lost").?.value);
    try tt.expectEqualStrings("cert", f2.find("delivery").?.value);
    try tt.expectEqualStrings("TX", f2.find("state").?.value);
    try tt.expect((lookup(f2.acro, "NeedAppearances") orelse nil).boolean);
    // the radio widgets: the chosen one on, the other off
    try tt.expect((try d2.object(10)).get("AS").?.isName("cert"));
    try tt.expect((try d2.object(9)).get("AS").?.isName("Off"));
    try tt.expect((try d2.object(7)).get("AS").?.isName("Yes"));
    // the text field has a look of its own with the value in it
    const ap = (try d2.get((try d2.object(6)), "AP")).?;
    const n = (try d2.get(ap, "N")).?;
    try tt.expect(n == .stream);
    try tt.expect(std.mem.indexOf(u8, n.stream.raw, "<416E6E204DFC6C6C657220284A722E29> Tj") != null);
    try tt.expect(std.mem.indexOf(u8, n.stream.raw, "/Helv 12 Tf 0 g") != null);
    // the combo's own DA colour
    const ap2 = (try d2.get((try d2.get((try d2.object(11)), "AP")).?, "N")).?;
    try tt.expect(std.mem.indexOf(u8, ap2.stream.raw, "/Helv 10 Tf 0 0 1 rg") != null);
    // and it fills again on top
    const out2 = (try fill(a, &d2, f2, &.{.{ .name = "lost", .value = .{ .on = false } }}, &why)).?;
    var d3 = try Doc.open(a, out2);
    const f3 = try form(a, &d3);
    try tt.expectEqualStrings("", f3.find("lost").?.value);
    try tt.expectEqualStrings("cert", f3.find("delivery").?.value);
}

test "a_fill_refuses_what_the_form_does_not_take_and_writes_nothing" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try Doc.open(a, try testForm(a, ""));
    const f = try form(a, &d);
    const cases = [_]struct { Set, []const u8 }{
        .{ .{ .name = "holder", .value = .{ .text = "x" } }, "no field has this name; did you mean holder.name" },
        .{ .{ .name = "account", .value = .{ .text = "x" } }, "read-only" },
        .{ .{ .name = "sig1", .value = .{ .text = "Ann" } }, "the owner signs by hand" },
        .{ .{ .name = "Signature of holder", .value = .{ .text = "Ann" } }, "the owner signs by hand" },
        .{ .{ .name = "holder.name", .value = .{ .text = "x0123456789012345678901234567890123456789" } }, "at most 40 characters" },
        .{ .{ .name = "holder.name", .value = .{ .text = "a\nb" } }, "one line only" },
        .{ .{ .name = "state", .value = .{ .text = "Utah" } }, "not one of its options: Ohio, Texas" },
        .{ .{ .name = "delivery", .value = .{ .text = "post" } }, "not one of its states: drs, cert" },
        .{ .{ .name = "delivery", .value = .{ .on = true } }, "a radio group" },
        .{ .{ .name = "lost", .value = .{ .text = "maybe" } }, "not one of its states" },
    };
    for (cases) |c| {
        var why: Refusal = .{};
        try tt.expectEqual(null, try fill(a, &d, f, &.{c[0]}, &why));
        try tt.expectEqualStrings(c[0].name, why.field);
        if (std.mem.indexOf(u8, why.why, c[1]) == null) {
            std.debug.print("{s}: {s}\n", .{ c[0].name, why.why });
            return error.TestUnexpectedResult;
        }
    }
}

test "forms_that_cannot_be_filled_say_why" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try testPdf(a, &.{ "<</Type /Catalog /Pages 2 0 R>>", "<</Type /Pages /Kids [] /Count 0>>" }, "");
    var d1 = try Doc.open(a, plain);
    try tt.expectError(error.NoForm, form(a, &d1));
    const xfa = try testPdf(a, &.{ "<</Type /Catalog /Pages 2 0 R /AcroForm <</Fields [] /XFA 3 0 R>>>>", "<</Type /Pages /Kids [] /Count 0>>", "<</Length 0>>\nstream\n\nendstream" }, "");
    var d2 = try Doc.open(a, xfa);
    try tt.expectError(error.XfaOnly, form(a, &d2));
    const enc = try testPdf(a, &.{ "<</Type /Catalog /Pages 2 0 R>>", "<</Type /Pages /Kids [] /Count 0>>", "<</Filter /Standard /V 2 /R 3>>" }, " /Encrypt 3 0 R");
    var d3 = try Doc.open(a, enc);
    try tt.expectError(error.Encrypted, form(a, &d3));
    try tt.expectError(error.Encrypted, text(a, &d3, 1000));
    try tt.expectError(error.NotPdf, Doc.open(a, "hello"));
}

test "xref_streams_object_streams_and_predictors_are_read_and_updated_in_kind" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // objects 2 to 5 live in object stream 6; 1 (the catalog) is plain
    const members = [_][]const u8{
        "<</Type /Pages /Kids [3 0 R] /Count 1>>",
        "<</Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R]>>",
        "<</FT /Tx /T (ref) /Type /Annot /Subtype /Widget /Rect [10 10 110 30] /P 3 0 R>>",
        "<</Fields [4 0 R] /DA (/Helv 9 Tf 0 g)>>",
    };
    var head: std.ArrayList(u8) = .empty;
    var body: std.ArrayList(u8) = .empty;
    for (members, 2..) |m, n| {
        try head.print(a, "{d} {d} ", .{ n, body.items.len });
        try body.appendSlice(a, m);
        try body.append(a, ' ');
    }
    const objstm = try std.mem.concat(a, u8, &.{ head.items, body.items });
    const packed_data = try zlibStored(a, objstm);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    const off1 = out.items.len;
    try out.appendSlice(a, "1 0 obj\n<</Type /Catalog /Pages 2 0 R /AcroForm 5 0 R>>\nendobj\n");
    const off6 = out.items.len;
    try out.print(a, "6 0 obj\n<</Type /ObjStm /N 4 /First {d} /Filter /FlateDecode /Length {d}>>\nstream\n", .{ head.items.len, packed_data.len });
    try out.appendSlice(a, packed_data);
    try out.appendSlice(a, "\nendstream\nendobj\n");
    // rows: W [1 2 1], PNG Up predicted (filter 2 on each row)
    const rows = [_][4]u8{
        .{ 0, 0, 0, 0 },
        .{ 1, @truncate(off1 >> 8), @truncate(off1), 0 },
        .{ 2, 0, 6, 0 },
        .{ 2, 0, 6, 1 },
        .{ 2, 0, 6, 2 },
        .{ 2, 0, 6, 3 },
        .{ 1, @truncate(off6 >> 8), @truncate(off6), 0 },
        .{ 1, 0, 0, 0 },
    };
    const off7 = out.items.len;
    var r7 = rows;
    r7[7] = .{ 1, @truncate(off7 >> 8), @truncate(off7), 0 };
    var pred: std.ArrayList(u8) = .empty;
    var prev: [4]u8 = .{ 0, 0, 0, 0 };
    for (r7) |r| {
        try pred.append(a, 2);
        for (r, prev) |x, p| try pred.append(a, x -% p);
        prev = r;
    }
    const xdata = try zlibStored(a, pred.items);
    try out.print(a, "7 0 obj\n<</Type /XRef /Size 8 /W [1 2 1] /Root 1 0 R /Filter /FlateDecode /DecodeParms <</Predictor 12 /Columns 4>> /Length {d}>>\nstream\n", .{xdata.len});
    try out.appendSlice(a, xdata);
    try out.print(a, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{off7});
    var d = try Doc.open(a, out.items);
    try tt.expect(!d.rebuilt);
    try tt.expect(d.xref_stream);
    const f = try form(a, &d);
    try tt.expectEqual(1, f.fields.len);
    try tt.expectEqual(1, f.fields[0].page().?);
    var why: Refusal = .{};
    const filled = (try fill(a, &d, f, &.{.{ .name = "ref", .value = .{ .text = "AB-12" } }}, &why)).?;
    // an xref stream after an xref stream
    try tt.expect(std.mem.indexOf(u8, filled[out.items.len..], "/Type /XRef") != null);
    try tt.expect(std.mem.indexOf(u8, filled[out.items.len..], "\nxref\n") == null);
    var d2 = try Doc.open(a, filled);
    try tt.expect(!d2.rebuilt);
    try tt.expectEqualStrings("AB-12", (try form(a, &d2)).fields[0].value);
}

test "a_file_whose_xref_does_not_read_is_scanned_for_its_objects" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try testForm(a, "");
    // startxref points nowhere useful
    const at = std.mem.lastIndexOf(u8, good, "startxref").?;
    const broken = try std.fmt.allocPrint(a, "{s}startxref\n12\n%%EOF\n", .{good[0..at]});
    var d = try Doc.open(a, broken);
    try tt.expect(d.rebuilt);
    const f = try form(a, &d);
    try tt.expectEqual(7, f.fields.len);
    var why: Refusal = .{};
    const out = (try fill(a, &d, f, &.{.{ .name = "holder.name", .value = .{ .text = "Bo" } }}, &why)).?;
    var d2 = try Doc.open(a, out);
    try tt.expectEqualStrings("Bo", (try form(a, &d2)).find("holder.name").?.value);
}

test "page_text_comes_from_strings_tj_arrays_tounicode_maps_and_form_xobjects" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "BT /F1 12 Tf 72 700 Td (Dear holder,) Tj 0 -14 Td [(Your) -300 (shares)] TJ ET\n" ++
        "BI /W 2 /H 1 /BPC 8 /CS /G ID \x00EI\xff EI\n" ++
        "BT /F2 10 Tf 1 0 0 1 72 650 Tm <00010002> Tj ET /X1 Do";
    const compressed = try zlibStored(a, content);
    const cmap = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange 1 beginbfchar <0001> <0141> endbfchar 1 beginbfrange <0002> <0003> <00F3> endbfrange endcmap end end";
    const xobj = "BT /F1 9 Tf 10 10 Td (Ref 42) Tj ET";
    const data = try testPdf(a, &.{
        "<</Type /Catalog /Pages 2 0 R>>",
        "<</Type /Pages /Kids [3 0 R] /Count 1 /Resources <</Font <</F1 5 0 R /F2 6 0 R>> /XObject <</X1 8 0 R>>>>>>",
        "<</Type /Page /Parent 2 0 R /Contents 4 0 R>>",
        try std.fmt.allocPrint(a, "<</Length {d} /Filter /FlateDecode>>\nstream\n{s}\nendstream", .{ compressed.len, compressed }),
        "<</Type /Font /Subtype /Type1 /BaseFont /Helvetica>>",
        "<</Type /Font /Subtype /Type0 /BaseFont /X /ToUnicode 7 0 R>>",
        try std.fmt.allocPrint(a, "<</Length {d}>>\nstream\n{s}\nendstream", .{ cmap.len, cmap }),
        try std.fmt.allocPrint(a, "<</Type /XObject /Subtype /Form /BBox [0 0 100 100] /Length {d}>>\nstream\n{s}\nendstream", .{ xobj.len, xobj }),
    }, "");
    var d = try Doc.open(a, data);
    const got = try text(a, &d, 10000);
    try tt.expect(std.mem.startsWith(u8, got, "--- page 1 ---\nDear holder,\nYour shares"));
    try tt.expect(std.mem.indexOf(u8, got, "Łó") != null);
    try tt.expect(std.mem.indexOf(u8, got, "Ref 42") != null);
    try tt.expect(std.mem.indexOf(u8, got, "EI") == null);
    // the cap holds
    try tt.expect((try text(a, &d, 20)).len <= 20);
}

test "text_strings_decode_and_encode_both_ways" {
    var arena: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tt.expectEqualStrings("Łódź", try textString(a, try encodeText(a, "Łódź")));
    try tt.expectEqualStrings("café", try textString(a, try encodeText(a, "café")));
    try tt.expectEqualStrings("caf\xE9", try encodeText(a, "café"));
    try tt.expectEqualStrings("•", try textString(a, "\x80"));
    try tt.expectEqualStrings("a€", try textString(a, "\xFE\xFF\x00a\x20\xAC"));
    try tt.expectEqual(null, try winAnsi(a, "Łódź"));
    try tt.expectEqualStrings("\x80 \x93x\x94", (try winAnsi(a, "€ “x”")).?);
    var buf: std.ArrayList(u8) = .empty;
    try write(a, &buf, .{ .dict = &.{ .{ .key = "A B", .value = .{ .real = 1.5 } }, .{ .key = "S", .value = .{ .string = "(x)\\" } } } });
    try tt.expectEqualStrings("<</A#20B 1.5/S (\\(x\\)\\\\)>>", buf.items);
}

/// A scan: `pages` pages with no text, each drawing one image. `jpeg[i]`
/// is page i's picture as a JPEG file's bytes; an empty one makes that
/// page's image a Flate one instead.
pub fn testScan(a: Allocator, jpegs: []const []const u8) ![]u8 {
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.append(a, "<</Type /Catalog /Pages 2 0 R>>");
    var kids: std.ArrayList(u8) = .empty;
    for (jpegs, 0..) |_, i| try kids.print(a, "{d} 0 R ", .{3 + i * 4});
    try objs.append(a, try std.fmt.allocPrint(a, "<</Type /Pages /Count {d} /Kids [{s}]>>", .{ jpegs.len, kids.items }));
    for (jpegs, 0..) |j, i| {
        const n = 3 + i * 4;
        try objs.append(a, try std.fmt.allocPrint(a, "<</Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources <</XObject <</Im0 {d} 0 R /Stamp {d} 0 R>>>> /Contents {d} 0 R>>", .{ n + 1, n + 2, n + 3 }));
        if (j.len > 0)
            try objs.append(a, try std.fmt.allocPrint(a, "<</Type /XObject /Subtype /Image /Width 1700 /Height 2200 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode /Length {d}>>\nstream\n{s}\nendstream", .{ j.len, j }))
        else
            try objs.append(a, "<</Type /XObject /Subtype /Image /Width 1700 /Height 2200 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /FlateDecode /Length 2>>\nstream\nxx\nendstream");
        // a small JPEG stamp beside it: not the page's picture
        try objs.append(a, "<</Type /XObject /Subtype /Image /Width 10 /Height 10 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter [/DCTDecode] /Length 4>>\nstream\n\xff\xd8\xff\xd9\nendstream");
        try objs.append(a, "<</Length 0>>\nstream\n\nendstream");
    }
    return testPdf(a, objs.items, "");
}

test "a_pages_picture_is_its_largest_image_a_jpeg_as_the_file_it_is" {
    var arena_state: std.heap.ArenaAllocator = .init(tt.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const jpeg = "\xff\xd8\xff\xe0 a scan FAKE-OCR:page one\\nFAKE-END \xff\xd9";
    const data = try testScan(a, &.{ jpeg, "" });
    var doc = try Doc.open(a, data);
    const ps = try doc.pages();
    try tt.expectEqual(2, ps.len);
    const first = try pagePicture(&doc, ps[0]);
    try tt.expectEqualStrings(jpeg, first.jpeg);
    try tt.expect((try pagePicture(&doc, ps[1])) == .other);
    // a page with text and no image has none
    const with_text = try testForm(a, "");
    var fdoc = try Doc.open(a, with_text);
    const fps = try fdoc.pages();
    try tt.expect((try pagePicture(&fdoc, fps[0])) == .none);
    // the scan has no text of its own
    const txt = try text(a, &doc, 4096);
    for ([_][]const u8{ "page one", "scan" }) |w| try tt.expect(std.mem.indexOf(u8, txt, w) == null);
}
