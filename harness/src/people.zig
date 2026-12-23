//! People the owner deals with, for their birthdays: a small file each in
//! `state/people/` (`ID.txt`, `key = value` lines, written whole: the name,
//! what the owner calls them, the relation, a birthday, an anniversary,
//! an email, a phone), filled by the `people` tool. Everything else about
//! a person is memory (`remember`); the notes of before move there once
//! (`Book.moveNotes`). What is due on a day (a birthday or an anniversary
//! a week ahead and on the day) is worked out here; harness posts it
//! (core.zig). Who may see any of it is harness's to decide: this file
//! never posts, logs or calls a model.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const model = @import("model.zig");
const who_mod = @import("who.zig");
const memory = @import("memory.zig");
const hide_mod = @import("hide.zig");
const Io = std.Io;

/// A person's file, at most.
pub const max_file = 16 * 1024;
/// One value, at most (bytes).
pub const max_value = 200;
/// Values of one kind a person keeps (called, emails, phones).
pub const max_values = 16;
/// People a book holds.
pub const max_people = 5000;
/// The minute of the day (the owner's) from which the day's lines go.
pub const day_minute = 9 * 60;
/// Who the day's pass is, to the log and quiet hours: harness's own job,
/// never a task's or a schedule's of the same name.
pub const by = "harness:people";
/// A file's id, at most (bytes).
const max_id = 48;

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

fn leap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

fn daysIn(m: u8, y: i64) u8 {
    return switch (m) {
        2 => if (leap(y)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn digits2(s: []const u8) ?u8 {
    if (s.len != 2 or !allDigits(s)) return null;
    return std.fmt.parseInt(u8, s, 10) catch null;
}

/// A date of the calendar, with or without its year.
pub const Date = struct {
    /// 0: no year.
    y: u16 = 0,
    m: u8,
    d: u8,

    /// `YYYY-MM-DD`, `YYYYMMDD`, `MM-DD`, `--MM-DD`, `--MMDD` (vCard's
    /// without a year), a time after a `T` left out. A year before 1900 is
    /// read as none (Apple's contacts write 1604 for "no year").
    pub fn parse(s_in: []const u8) ?Date {
        var s = std.mem.trim(u8, s_in, " \t");
        if (std.mem.indexOfScalar(u8, s, 'T')) |i| s = s[0..i];
        var y: u16 = 0;
        var m: u8 = 0;
        var d: u8 = 0;
        if (std.mem.startsWith(u8, s, "--")) {
            const r = s[2..];
            if (r.len == 4 and allDigits(r)) {
                m = digits2(r[0..2]).?;
                d = digits2(r[2..4]).?;
            } else if (r.len == 5 and r[2] == '-') {
                m = digits2(r[0..2]) orelse return null;
                d = digits2(r[3..5]) orelse return null;
            } else return null;
        } else if (s.len == 10 and s[4] == '-' and s[7] == '-') {
            if (!allDigits(s[0..4])) return null;
            y = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
            m = digits2(s[5..7]) orelse return null;
            d = digits2(s[8..10]) orelse return null;
        } else if (s.len == 8 and allDigits(s)) {
            y = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
            m = digits2(s[4..6]).?;
            d = digits2(s[6..8]).?;
        } else if (s.len == 5 and s[2] == '-') {
            m = digits2(s[0..2]) orelse return null;
            d = digits2(s[3..5]) orelse return null;
        } else return null;
        if (m < 1 or m > 12 or d < 1) return null;
        if (y != 0 and y < 1900) y = 0;
        // no year: a leap year's days
        if (d > daysIn(m, if (y == 0) 2000 else y)) return null;
        return .{ .y = y, .m = m, .d = d };
    }

    /// As a file holds it: `1989-11-28`, or `11-28`.
    pub fn text(dt: Date, buf: *[10]u8) []const u8 {
        if (dt.y == 0) return std.fmt.bufPrint(buf, "{d:0>2}-{d:0>2}", .{ dt.m, dt.d }) catch unreachable;
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ dt.y, dt.m, dt.d }) catch unreachable;
    }

    /// "28 November 1989", or "28 November".
    pub fn words(dt: Date, a: std.mem.Allocator) ![]const u8 {
        if (dt.y == 0) return std.fmt.allocPrint(a, "{d} {s}", .{ dt.d, month_names[dt.m - 1] });
        return std.fmt.allocPrint(a, "{d} {s} {d}", .{ dt.d, month_names[dt.m - 1], dt.y });
    }

    /// Its day in year `y` (28 February for 29 February in other years).
    pub fn inYear(dt: Date, y: i64) i64 {
        const d = @min(dt.d, daysIn(dt.m, y));
        return util.daysFromCivil(y, dt.m, d);
    }
};

fn dateOfDay(day: i64) Date {
    const c = util.civil(day);
    return .{ .y = @intCast(std.math.clamp(c.y, 0, 9999)), .m = c.m, .d = c.d };
}

/// "Saturday 28 November".
fn weekdayWords(a: std.mem.Allocator, day: i64) ![]const u8 {
    const c = util.civil(day);
    return std.fmt.allocPrint(a, "{s} {d} {s}", .{ day_names[util.weekday(day)], c.d, month_names[c.m - 1] });
}

/// What a file says of a person. Its strings and lists live in the
/// arena it was made in.
pub const Person = struct {
    /// Its file's name without `.txt`.
    id: []const u8,
    name: []const u8 = "",
    called: std.ArrayList([]const u8) = .empty,
    relation: []const u8 = "",
    birthday: ?Date = null,
    anniversary: ?Date = null,
    emails: std.ArrayList([]const u8) = .empty,
    phones: std.ArrayList([]const u8) = .empty,
    /// Lines harness doesn't read, kept as they are (the notes of before
    /// among them until they move into memory: `Book.moveNotes`).
    other: std.ArrayList([]const u8) = .empty,

    /// A file's text (`\r\n` or `\n`); a line it can't read is kept.
    pub fn parse(a: std.mem.Allocator, id: []const u8, text_in: []const u8) !Person {
        var p: Person = .{ .id = try a.dupe(u8, id) };
        var lines = std.mem.splitScalar(u8, text_in, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                try p.other.append(a, try a.dupe(u8, line));
                continue;
            };
            var kb: [32]u8 = undefined;
            const key = keyOf(&kb, line[0..eq]);
            const v = try a.dupe(u8, util.cut(std.mem.trim(u8, line[eq + 1 ..], " \t"), max_value));
            const took = took: {
                if (std.mem.eql(u8, key, "name")) {
                    if (v.len == 0) break :took false;
                    p.name = v;
                } else if (std.mem.eql(u8, key, "relation")) {
                    p.relation = v;
                } else if (std.mem.eql(u8, key, "birthday")) {
                    p.birthday = Date.parse(v) orelse break :took false;
                } else if (std.mem.eql(u8, key, "anniversary")) {
                    p.anniversary = Date.parse(v) orelse break :took false;
                } else if (p.listOf(key)) |list| {
                    if (v.len == 0 or list.items.len >= max_values) break :took false;
                    try list.append(a, v);
                } else break :took false;
                break :took true;
            };
            if (!took) try p.other.append(a, try a.dupe(u8, line));
        }
        if (p.name.len == 0) p.name = p.id;
        return p;
    }

    fn listOf(p: *Person, key: []const u8) ?*std.ArrayList([]const u8) {
        if (std.mem.eql(u8, key, "called")) return &p.called;
        if (std.mem.eql(u8, key, "email")) return &p.emails;
        if (std.mem.eql(u8, key, "phone")) return &p.phones;
        return null;
    }

    /// The file's text, a fact a line, in a fixed order.
    pub fn render(p: *const Person, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var db: [10]u8 = undefined;
        try out.print(a, "name = {s}\n", .{p.name});
        for (p.called.items) |x| try out.print(a, "called = {s}\n", .{x});
        if (p.relation.len > 0) try out.print(a, "relation = {s}\n", .{p.relation});
        if (p.birthday) |d| try out.print(a, "birthday = {s}\n", .{d.text(&db)});
        if (p.anniversary) |d| try out.print(a, "anniversary = {s}\n", .{d.text(&db)});
        for (p.emails.items) |x| try out.print(a, "email = {s}\n", .{x});
        for (p.phones.items) |x| try out.print(a, "phone = {s}\n", .{x});
        for (p.other.items) |x| try out.print(a, "{s}\n", .{x});
        return out.items;
    }

    /// What the owner calls them in a line: a name they are called by
    /// ("Ola", "Mum"), else the whole name.
    pub fn short(p: *const Person) []const u8 {
        for (p.called.items) |c| {
            if (std.ascii.startsWithIgnoreCase(c, "my ")) continue;
            return c;
        }
        return p.name;
    }

    /// "Ola Kowalska (sister)".
    fn title(p: *const Person, a: std.mem.Allocator) ![]const u8 {
        if (p.relation.len == 0) return p.name;
        return std.fmt.allocPrint(a, "{s} ({s})", .{ p.name, p.relation });
    }

    /// How their memory text names them: the name, then what the owner
    /// calls them that the name doesn't say (not "my …"), then the
    /// relation, so a search for any of them finds it: "Maria Nowak (Mum,
    /// mother)", "Ola Kowalska (sister)" (called Ola and my sister).
    fn memoryHead(p: *const Person, a: std.mem.Allocator) ![]const u8 {
        const name_n = try norm(a, p.name);
        const name_words = try wordsOf(a, name_n);
        const rel_n = try norm(a, p.relation);
        var said: std.ArrayList([]const u8) = .empty;
        var extra: std.ArrayList([]const u8) = .empty;
        var size: usize = 0;
        each: for (p.called.items) |c| {
            if (std.ascii.startsWithIgnoreCase(c, "my ")) continue;
            const cn = try norm(a, c);
            if (cn.len == 0 or std.mem.eql(u8, cn, name_n) or std.mem.eql(u8, cn, rel_n)) continue;
            for (name_words) |w| if (std.mem.eql(u8, cn, w)) continue :each;
            for (said.items) |x| if (std.mem.eql(u8, cn, x)) continue :each;
            // a head that leaves the notes room in a part
            if (size + c.len + 2 > 2 * max_value) continue;
            size += c.len + 2;
            try said.append(a, cn);
            try extra.append(a, c);
        }
        if (p.relation.len > 0) try extra.append(a, p.relation);
        if (extra.items.len == 0) return p.name;
        return std.fmt.allocPrint(a, "{s} ({s})", .{ p.name, try std.mem.join(a, ", ", extra.items) });
    }

    /// How to reach them, in a few words ("Phone +48 600 100 200"); "".
    fn reach(p: *const Person, a: std.mem.Allocator) ![]const u8 {
        if (p.phones.items.len > 0) return std.fmt.allocPrint(a, "Phone {s}", .{p.phones.items[0]});
        if (p.emails.items.len > 0) return std.fmt.allocPrint(a, "Email {s}", .{p.emails.items[0]});
        return "";
    }

    /// A deep copy, in `a`.
    fn clone(p: *const Person, a: std.mem.Allocator) !Person {
        var c: Person = .{ .id = try a.dupe(u8, p.id), .name = try a.dupe(u8, p.name), .relation = try a.dupe(u8, p.relation), .birthday = p.birthday, .anniversary = p.anniversary };
        for ([_]struct { *const std.ArrayList([]const u8), *std.ArrayList([]const u8) }{
            .{ &p.called, &c.called }, .{ &p.emails, &c.emails }, .{ &p.phones, &c.phones }, .{ &p.other, &c.other },
        }) |x| for (x[0].items) |s| try x[1].append(a, try a.dupe(u8, s));
        return c;
    }
};

/// A key as `parse` compares it: lower case, one space between words.
fn keyOf(buf: *[32]u8, raw: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, raw, " \t");
    while (it.next()) |w| {
        if (n > 0 and n < buf.len) {
            buf[n] = ' ';
            n += 1;
        }
        for (w) |c| {
            if (n == buf.len) break;
            buf[n] = std.ascii.toLower(c);
            n += 1;
        }
    }
    return buf[0..n];
}

/// The ASCII letter a Latin letter is written as in a file's name; null
/// for anything else.
fn asciiOf(cp: u21) ?u8 {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        return if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else null;
    }
    const latin1 = "aaaaaaaceeeeiiiidnooooo\x00ouuuuyts";
    if (cp >= 0xC0 and cp <= 0xDF) return if (latin1[cp - 0xC0] == 0) null else latin1[cp - 0xC0];
    if (cp >= 0xE0 and cp <= 0xFF) {
        if (cp == 0xF7) return null;
        if (cp == 0xFF) return 'y';
        return latin1[cp - 0xE0];
    }
    const ranges = [_]struct { u21, u21, u8 }{
        .{ 0x100, 0x105, 'a' }, .{ 0x106, 0x10D, 'c' }, .{ 0x10E, 0x111, 'd' }, .{ 0x112, 0x11B, 'e' },
        .{ 0x11C, 0x123, 'g' }, .{ 0x124, 0x127, 'h' }, .{ 0x128, 0x133, 'i' }, .{ 0x134, 0x135, 'j' },
        .{ 0x136, 0x138, 'k' }, .{ 0x139, 0x142, 'l' }, .{ 0x143, 0x14B, 'n' }, .{ 0x14C, 0x153, 'o' },
        .{ 0x154, 0x159, 'r' }, .{ 0x15A, 0x161, 's' }, .{ 0x162, 0x167, 't' }, .{ 0x168, 0x173, 'u' },
        .{ 0x174, 0x175, 'w' }, .{ 0x176, 0x178, 'y' }, .{ 0x179, 0x17E, 'z' }, .{ 0x17F, 0x17F, 's' },
    };
    for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return r[2];
    return null;
}

/// A file's id from a name: lower-case letters and digits, `-` between
/// words, Latin letters without their marks ("Łukasz Żółć" →
/// `lukasz-zolc`); `person` when none is left.
pub fn slug(buf: []u8, name: []const u8) []const u8 {
    const max = @min(buf.len, max_id);
    var n: usize = 0;
    var gap = false;
    var i: usize = 0;
    while (i < name.len and n < max) {
        const len: usize = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        const cp: u21 = if (i + len <= name.len) std.unicode.utf8Decode(name[i .. i + len]) catch 0xFFFD else 0xFFFD;
        i += if (i + len <= name.len) len else 1;
        const c = asciiOf(cp) orelse {
            gap = true;
            continue;
        };
        if (gap and n > 0) {
            if (n + 1 >= max) break;
            buf[n] = '-';
            n += 1;
        }
        gap = false;
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return "person";
    return buf[0..n];
}

/// An id that names a file in the folder and nothing else.
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64 or std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |c| if (c == '/' or c == '\\' or c == ':' or c < ' ' or c == 0x7f) return false;
    return true;
}

/// `text` in lower case (letters beyond ASCII too), trimmed, one space
/// between words, without a leading "my ".
fn norm(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |w| {
        if (out.items.len > 0) try out.append(a, ' ');
        var i: usize = 0;
        while (i < w.len) {
            const len: usize = std.unicode.utf8ByteSequenceLength(w[i]) catch 1;
            if (i + len > w.len) {
                try out.append(a, w[i]);
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(w[i .. i + len]) catch {
                try out.append(a, w[i]);
                i += 1;
                continue;
            };
            var eb: [4]u8 = undefined;
            const el = std.unicode.utf8Encode(who_mod.lowerLetter(cp), &eb) catch 0;
            try out.appendSlice(a, eb[0..el]);
            i += len;
        }
    }
    const s2 = out.items;
    if (std.mem.startsWith(u8, s2, "my ")) return s2[3..];
    return s2;
}

/// The words of `s` (letters and digits, bytes beyond ASCII among them).
fn wordsOf(a: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and !wordByte(s[i])) i += 1;
        const start = i;
        while (i < s.len and wordByte(s[i])) i += 1;
        if (i > start) try out.append(a, s[start..i]);
    }
    return out.items;
}

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '@' or c == '.' or c == '+';
}

/// A value as a file can hold it: one line, trimmed, cut.
fn clean(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    const one = try a.dupe(u8, v);
    for (one) |*c| if (c.* == '\r' or c.* == '\n' or c.* == '\t') {
        c.* = ' ';
    };
    return util.cut(std.mem.trim(u8, one, " "), max_value);
}

/// The facts the tool notes; anything else about a person is memory.
pub const Field = enum {
    called,
    relation,
    birthday,
    anniversary,
    email,
    phone,

    pub fn of(s: []const u8) ?Field {
        var kb: [32]u8 = undefined;
        const k = keyOf(&kb, s);
        for (std.enums.values(Field)) |f| if (std.mem.eql(u8, k, @tagName(f))) return f;
        if (std.mem.eql(u8, k, "nickname")) return .called;
        return null;
    }
};

const fields_text = "called, relation, birthday, anniversary, email, phone";

/// What a change to a person came to.
const Change = union(enum) {
    /// Its words ("birthday 28 November 1989").
    added: []const u8,
    same,
    bad: []const u8,
};

fn hasText(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, v)) return true;
    return false;
}

fn digitsOf(buf: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    for (s) |c| if (std.ascii.isDigit(c) and n < buf.len) {
        buf[n] = c;
        n += 1;
    };
    return buf[0..n];
}

fn hasPhone(list: []const []const u8, v: []const u8) bool {
    var vb: [40]u8 = undefined;
    const vd = digitsOf(&vb, v);
    for (list) |x| {
        var xb: [40]u8 = undefined;
        if (std.mem.eql(u8, digitsOf(&xb, x), vd)) return true;
    }
    return false;
}

fn validEmail(v: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, v, '@') orelse return false;
    return at > 0 and at + 1 < v.len and std.mem.indexOfAny(u8, v, " \t<>,;") == null;
}

fn validPhone(v: []const u8) bool {
    var nd: usize = 0;
    for (v) |c| {
        if (std.ascii.isDigit(c)) {
            nd += 1;
        } else if (std.mem.indexOfScalar(u8, "+-() ./", c) == null) return false;
    }
    return nd >= 3;
}

/// Sets `field` to `v` (cleaned) on `p` (its strings in `pa`).
fn apply(p: *Person, pa: std.mem.Allocator, a: std.mem.Allocator, field: Field, v: []const u8) !Change {
    switch (field) {
        .called, .email, .phone => {
            const list: *std.ArrayList([]const u8) = switch (field) {
                .called => &p.called,
                .email => &p.emails,
                else => &p.phones,
            };
            if (field == .email and !validEmail(v)) return .{ .bad = "That is not an email address." };
            if (field == .phone and !validPhone(v)) return .{ .bad = "That is not a phone number." };
            if (field == .phone) {
                if (hasPhone(list.items, v)) return .same;
            } else if (hasText(list.items, v)) return .same;
            if (field == .called and std.ascii.eqlIgnoreCase(v, p.name)) return .same;
            if (list.items.len >= max_values) return .{ .bad = try std.fmt.allocPrint(a, "{s} has {d} of those already; edit state/people/{s}.txt.", .{ p.name, max_values, p.id }) };
            try list.append(pa, try pa.dupe(u8, v));
            return .{ .added = if (field == .called) try std.fmt.allocPrint(a, "called {s}", .{v}) else v };
        },
        .relation => {
            if (std.ascii.eqlIgnoreCase(p.relation, v)) return .same;
            p.relation = try pa.dupe(u8, v);
            return .{ .added = try std.fmt.allocPrint(a, "relation {s}", .{v}) };
        },
        .birthday, .anniversary => {
            const d = Date.parse(v) orelse return .{ .bad = if (field == .birthday) "A birthday is a date: YYYY-MM-DD, or MM-DD without the year." else "An anniversary is a date: YYYY-MM-DD, or MM-DD without the year." };
            const slot = if (field == .birthday) &p.birthday else &p.anniversary;
            if (slot.*) |old| if (std.meta.eql(old, d)) return .same;
            slot.* = d;
            return .{ .added = try std.fmt.allocPrint(a, "{s} {s}", .{ @tagName(field), try d.words(a) }) };
        },
    }
}

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    p: Person,
};

/// Who a name, an email or a relation finds.
const Found = union(enum) {
    one: *Entry,
    none,
    several: []*Entry,
};

/// The people of one data folder, and what of them was said on which
/// day. Every public call takes the lock and answers in its own arena.
pub const Book = struct {
    gpa: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    told_path: []const u8,
    mutex: Io.Mutex = .init,
    entries: std.ArrayList(*Entry) = .empty,
    /// The last day planned (`planDay`), and each line said: its key and
    /// the day (`state/people-told`).
    told_day: i64 = 0,
    told: std.StringArrayHashMapUnmanaged(i64) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io, dir: []const u8, told_path: []const u8) Book {
        return .{ .gpa = gpa, .io = io, .dir = dir, .told_path = told_path };
    }

    pub fn deinit(b: *Book) void {
        for (b.entries.items) |e| b.freeEntry(e);
        b.entries.deinit(b.gpa);
        b.entries = .empty;
        for (b.told.keys()) |k| b.gpa.free(k);
        b.told.deinit(b.gpa);
        b.told = .empty;
    }

    fn freeEntry(b: *Book, e: *Entry) void {
        e.arena.deinit();
        b.gpa.destroy(e);
    }

    /// Reads the folder (made, only the owner's, when missing): every
    /// `ID.txt` file; others (a write's temp file among them) are left.
    pub fn load(b: *Book) !void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        try Io.Dir.cwd().createDirPath(b.io, b.dir);
        var d = try Io.Dir.cwd().openDir(b.io, b.dir, .{ .iterate = true });
        defer d.close(b.io);
        if (@import("builtin").os.tag != .windows) d.setPermissions(b.io, .fromMode(0o700)) catch {};
        var it = d.iterate();
        while (try it.next(b.io)) |f| {
            if (f.kind != .file or !std.mem.endsWith(u8, f.name, ".txt")) continue;
            const id = f.name[0 .. f.name.len - 4];
            if (!validId(id)) continue;
            const e = try b.gpa.create(Entry);
            e.* = .{ .arena = .init(b.gpa), .p = undefined };
            const ea = e.arena.allocator();
            const text = d.readFileAlloc(b.io, f.name, ea, .limited(max_file)) catch {
                b.freeEntry(e);
                continue;
            };
            e.p = Person.parse(ea, id, text) catch {
                b.freeEntry(e);
                continue;
            };
            b.entries.append(b.gpa, e) catch |err| {
                b.freeEntry(e);
                return err;
            };
        }
        b.sort();
        try b.loadTold();
    }

    /// `state/people-told`: `day N`, then `DAY KEY` a line.
    fn loadTold(b: *Book) !void {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const text = Io.Dir.cwd().readFileAlloc(b.io, b.told_path, arena.allocator(), .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const rest = std.mem.trim(u8, line[sp + 1 ..], " ");
            if (std.mem.eql(u8, line[0..sp], "day")) {
                b.told_day = std.fmt.parseInt(i64, rest, 10) catch 0;
                continue;
            }
            const day = std.fmt.parseInt(i64, line[0..sp], 10) catch continue;
            if (rest.len == 0) continue;
            const gop = try b.told.getOrPut(b.gpa, rest);
            if (!gop.found_existing) gop.key_ptr.* = try b.gpa.dupe(u8, rest);
            gop.value_ptr.* = day;
        }
    }

    fn sort(b: *Book) void {
        std.mem.sort(*Entry, b.entries.items, {}, struct {
            fn lt(_: void, x: *Entry, y: *Entry) bool {
                return std.ascii.lessThanIgnoreCase(x.p.name, y.p.name) or (std.ascii.eqlIgnoreCase(x.p.name, y.p.name) and std.mem.order(u8, x.p.id, y.p.id) == .lt);
            }
        }.lt);
    }

    /// The last day planned.
    pub fn plannedThrough(b: *Book) i64 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        return b.told_day;
    }

    pub fn count(b: *Book) usize {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        return b.entries.items.len;
    }

    /// How well `q` (normed) names `e`: 3 the whole name, what the owner
    /// calls them, the relation, an email or the file's id; 2 the first
    /// name; 1 every word of it among theirs; 0 not.
    fn score(a: std.mem.Allocator, e: *const Entry, q: []const u8) !u8 {
        if (q.len == 0) return 0;
        const p = &e.p;
        if (std.mem.eql(u8, try norm(a, p.name), q) or std.mem.eql(u8, try norm(a, p.relation), q) or std.mem.eql(u8, p.id, q)) return 3;
        for (p.called.items) |c| if (std.mem.eql(u8, try norm(a, c), q)) return 3;
        for (p.emails.items) |m| if (std.ascii.eqlIgnoreCase(m, q)) return 3;
        const name_n = try norm(a, p.name);
        if (std.mem.indexOfScalar(u8, q, ' ') == null and std.mem.eql(u8, name_n[0 .. std.mem.indexOfScalar(u8, name_n, ' ') orelse name_n.len], q)) return 2;
        const theirs = try wordsOf(a, try norm(a, try std.mem.join(a, " ", &.{ p.name, try std.mem.join(a, " ", p.called.items), p.relation })));
        const ours = try wordsOf(a, q);
        if (ours.len == 0) return 0;
        for (ours) |w| {
            for (theirs) |x| {
                if (std.mem.eql(u8, w, x)) break;
            } else return 0;
        }
        return 1;
    }

    const Hit = struct { e: *Entry, score: u8 };

    /// Everyone `query` names, best first (the book's order within a score).
    fn hits(b: *Book, a: std.mem.Allocator, query: []const u8) ![]Hit {
        const q = try norm(a, query);
        var out: std.ArrayList(Hit) = .empty;
        for (b.entries.items) |e| {
            const s = try score(a, e, q);
            if (s > 0) try out.append(a, .{ .e = e, .score = s });
        }
        std.mem.sort(Hit, out.items, {}, struct {
            fn lt(_: void, x: Hit, y: Hit) bool {
                return x.score > y.score;
            }
        }.lt);
        return out.items;
    }

    fn resolve(b: *Book, a: std.mem.Allocator, query: []const u8) !Found {
        const hs = try b.hits(a, query);
        if (hs.len == 0) return .none;
        var n: usize = 1;
        while (n < hs.len and hs[n].score == hs[0].score) n += 1;
        if (n == 1) return .{ .one = hs[0].e };
        const list = try a.alloc(*Entry, n);
        for (hs[0..n], 0..) |h, i| list[i] = h.e;
        return .{ .several = list };
    }

    /// A copy of the person `query` names alone, in `a`; null: none or several.
    pub fn get(b: *Book, a: std.mem.Allocator, query: []const u8) !?Person {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        return switch (try b.resolve(a, query)) {
            .one => |e| try e.p.clone(a),
            else => null,
        };
    }

    /// The tool's find: a line each, best first; empty words list everyone.
    pub fn findText(b: *Book, a: std.mem.Allocator, query: []const u8) ![]const u8 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        if (b.entries.items.len == 0) return "No people yet.";
        var out: std.ArrayList(u8) = .empty;
        const max = 30;
        if (std.mem.trim(u8, query, " \t").len == 0) {
            for (b.entries.items[0..@min(max, b.entries.items.len)]) |e| try out.print(a, "{s}\n", .{try e.p.title(a)});
            if (b.entries.items.len > max) try out.print(a, "…and {d} more; give a name.\n", .{b.entries.items.len - max});
            return out.items;
        }
        const hs = try b.hits(a, query);
        if (hs.len == 0) return std.fmt.allocPrint(a, "No one matches {s}.", .{query});
        for (hs[0..@min(max, hs.len)]) |h| try out.print(a, "{s}\n", .{try h.e.p.title(a)});
        return out.items;
    }

    fn several(a: std.mem.Allocator, query: []const u8, list: []*Entry) ![]const u8 {
        var names: std.ArrayList(u8) = .empty;
        for (list, 0..) |e, i| try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", e.p.name });
        return std.fmt.allocPrint(a, "Several people match {s}: {s}. The whole name says which.", .{ query, names.items });
    }

    /// `/person NAME`, the tool's show: all that is known of one person.
    pub fn cardText(b: *Book, a: std.mem.Allocator, query: []const u8) ![]const u8 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        return switch (try b.resolve(a, query)) {
            .none => std.fmt.allocPrint(a, "I know nobody by the name {s} yet. /people lists everyone.", .{query}),
            .several => |list| several(a, query, list),
            .one => |e| card(a, &e.p),
        };
    }

    /// `/people`: a line each, at most `max`.
    pub fn listing(b: *Book, a: std.mem.Allocator, max: usize) ![]const u8 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const all = b.entries.items;
        if (all.len == 0) return "No people yet. Tell me someone's birthday in your own conversation, and I'll remind you of it.";
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{d} {s}:\n", .{ all.len, if (all.len == 1) "person" else "people" });
        for (all[0..@min(max, all.len)]) |e| {
            const p = &e.p;
            try out.appendSlice(a, try p.title(a));
            var sep: []const u8 = ": ";
            if (p.birthday) |d| {
                try out.print(a, "{s}birthday {s}", .{ sep, try (Date{ .m = d.m, .d = d.d }).words(a) });
                sep = "; ";
            }
            if (p.anniversary) |d| try out.print(a, "{s}anniversary {s}", .{ sep, try (Date{ .m = d.m, .d = d.d }).words(a) });
            try out.append(a, '\n');
        }
        if (all.len > max) try out.print(a, "…and {d} more (harness people list shows all).\n", .{all.len - max});
        return out.items;
    }

    pub const Noted = struct { text: []const u8, ok: bool, saved: bool = false };

    /// A fact noted about `name_in` (someone new when no one has that
    /// name); its file written whole.
    pub fn note(b: *Book, a: std.mem.Allocator, name_in: []const u8, field_s: []const u8, value: []const u8) !Noted {
        const field = Field.of(field_s) orelse return .{ .ok = false, .text = try std.fmt.allocPrint(a, "No such fact: {s}. One of: {s}. Anything else about a person: remember it.", .{ field_s, fields_text }) };
        const v = try clean(a, value);
        const name = try clean(a, name_in);
        if (name.len == 0) return .{ .ok = false, .text = "Say who." };
        if (v.len == 0) return .{ .ok = false, .text = "Say what to note." };
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const e = switch (try b.resolve(a, name)) {
            .one => |e| e,
            .several => |list| return .{ .ok = false, .text = try several(a, name, list) },
            .none => null,
        };
        if (e) |x| return b.change(a, x, field, v);
        if (b.entries.items.len >= max_people) return .{ .ok = false, .text = "The book is full (5,000 people)." };
        const x = try b.newEntry(name);
        const res = try b.change(a, x, field, v);
        if (!res.saved) b.dropEntry(x);
        return res;
    }

    fn change(b: *Book, a: std.mem.Allocator, e: *Entry, field: Field, v: []const u8) !Noted {
        const ch = try apply(&e.p, e.arena.allocator(), a, field, v);
        switch (ch) {
            .bad => |why| return .{ .ok = false, .text = why },
            .same => return .{ .ok = true, .text = try std.fmt.allocPrint(a, "Already known of {s}: {s}.", .{ e.p.name, v }) },
            .added => |words| {
                try b.save(a, &e.p);
                return .{ .ok = true, .saved = true, .text = try std.fmt.allocPrint(a, "Noted for {s}: {s}.", .{ e.p.name, words }) };
            },
        }
    }

    /// Someone new, in the book (not written yet): an id of their own.
    fn newEntry(b: *Book, name: []const u8) !*Entry {
        const e = try b.gpa.create(Entry);
        e.* = .{ .arena = .init(b.gpa), .p = undefined };
        errdefer b.freeEntry(e);
        const ea = e.arena.allocator();
        var sb: [64]u8 = undefined;
        const base = slug(&sb, name);
        var id = try ea.dupe(u8, base);
        var n: u32 = 2;
        while (b.hasId(id)) : (n += 1) id = try std.fmt.allocPrint(ea, "{s}-{d}", .{ base, n });
        e.p = .{ .id = id, .name = try ea.dupe(u8, name) };
        try b.entries.append(b.gpa, e);
        b.sort();
        return e;
    }

    fn hasId(b: *Book, id: []const u8) bool {
        for (b.entries.items) |e| if (std.ascii.eqlIgnoreCase(e.p.id, id)) return true;
        return false;
    }

    fn dropEntry(b: *Book, e: *Entry) void {
        for (b.entries.items, 0..) |x, i| if (x == e) {
            _ = b.entries.orderedRemove(i);
            break;
        };
        b.freeEntry(e);
    }

    /// Writes a person's file whole.
    fn save(b: *Book, a: std.mem.Allocator, p: *const Person) !void {
        if (!validId(p.id)) return error.BadId;
        try Io.Dir.cwd().createDirPath(b.io, b.dir);
        const path = try std.fs.path.join(a, &.{ b.dir, try std.fmt.allocPrint(a, "{s}.txt", .{p.id}) });
        try util.writeReplace(b.io, path, try p.render(a));
    }

    /// What day `day` brings (see `Plan`); null when it was planned
    /// already. A week line not said by the day before is not said: the
    /// day's own line follows.
    pub fn planDay(b: *Book, a: std.mem.Allocator, day: i64) !?Plan {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        if (b.told_day >= day) return null;
        var days: std.ArrayList(Line) = .empty;
        var weeks: std.ArrayList(Line) = .empty;
        for (b.entries.items) |e| {
            const p = &e.p;
            const who = try a.dupe(u8, p.short());
            const reach_s = try p.reach(a);
            for ([_]struct { ?Date, Occasion }{ .{ p.birthday, .birthday }, .{ p.anniversary, .anniversary } }) |o| {
                const date = o[0] orelse continue;
                const occ = nextOn(date, day);
                const in_days = occ - day;
                if (in_days > 7) continue;
                const y = util.civil(occ).y;
                const kind: Kind = if (in_days == 0) .day else .week;
                const key = try std.fmt.allocPrint(a, "{s} {s} {s} {d}", .{ @tagName(kind), @tagName(o[1]), p.id, y });
                if (b.told.contains(key)) continue;
                var l: Line = .{ .kind = kind, .key = key, .id = try a.dupe(u8, p.id), .who = who, .occasion = o[1], .on = occ, .in_days = in_days, .reach = reach_s };
                if (date.y != 0 and y > date.y) l.years = y - date.y;
                if (kind == .week) try weeks.append(a, l) else try days.append(a, l);
            }
        }
        if (days.items.len > 0) return .{ .day = day, .lines = days.items };
        if (weeks.items.len > 0) {
            var best = weeks.items[0];
            for (weeks.items[1..]) |l| if (l.in_days < best.in_days) {
                best = l;
            };
            return .{ .day = day, .lines = try a.dupe(Line, &.{best}) };
        }
        return .{ .day = day, .lines = &.{} };
    }

    /// Plan `plan` was said: kept in `state/people-told`, written whole
    /// (what was said over two years before it is let go).
    pub fn markTold(b: *Book, plan: Plan) !void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.told_day = @max(b.told_day, plan.day);
        for (plan.lines) |l| {
            const gop = try b.told.getOrPut(b.gpa, l.key);
            if (!gop.found_existing) gop.key_ptr.* = try b.gpa.dupe(u8, l.key);
            gop.value_ptr.* = plan.day;
        }
        var i: usize = 0;
        while (i < b.told.count()) {
            if (b.told.values()[i] < plan.day - 800) {
                const k = b.told.keys()[i];
                b.told.swapRemoveAt(i);
                b.gpa.free(k);
            } else i += 1;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(b.gpa);
        try out.print(b.gpa, "day {d}\n", .{b.told_day});
        for (b.told.keys(), b.told.values()) |k, v| try out.print(b.gpa, "{d} {s}\n", .{ v, k });
        try util.writeReplace(b.io, b.told_path, out.items);
    }

    /// The one person `name` names whole (score 3), or the one with `email`.
    fn exact(b: *Book, a: std.mem.Allocator, at: Attendee) !?*Entry {
        if (at.email.len > 0) for (b.entries.items) |e| for (e.p.emails.items) |m| if (std.ascii.eqlIgnoreCase(m, at.email)) return e;
        if (at.name.len == 0) return null;
        const q = try norm(a, at.name);
        var found: ?*Entry = null;
        for (b.entries.items) |e| if (try score(a, e, q) == 3) {
            if (found != null) return null;
            found = e;
        };
        return found;
    }

    fn entryOf(b: *Book, id: []const u8) ?*Entry {
        for (b.entries.items) |e| if (std.mem.eql(u8, e.p.id, id)) return e;
        return null;
    }

    /// For meeting preparation (the diary): a line for each attendee
    /// known (by email, or their whole name), with their relation and a
    /// birthday within two weeks of `today`; "" when none is known. Only
    /// for posts to the owner's own conversations.
    /// The people's names, mail addresses and phone numbers, as `[model]
    /// hide_people = on` keeps them from every model but private_model:
    /// `[name-N]`, `[mail-N]`, `[phone-N]`, N by id order.
    pub fn hideItems(b: *Book, a: std.mem.Allocator) ![]const hide_mod.Item {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const sorted = try a.dupe(*Entry, b.entries.items);
        std.mem.sort(*Entry, sorted, {}, struct {
            fn lt(_: void, x: *Entry, y: *Entry) bool {
                return std.mem.order(u8, x.p.id, y.p.id) == .lt;
            }
        }.lt);
        var out: std.ArrayList(hide_mod.Item) = .empty;
        for (sorted, 1..) |e, n| {
            const name = try std.fmt.allocPrint(a, "[name-{d}]", .{n});
            const mail = try std.fmt.allocPrint(a, "[mail-{d}]", .{n});
            const phone = try std.fmt.allocPrint(a, "[phone-{d}]", .{n});
            try out.append(a, .{ .value = try a.dupe(u8, e.p.name), .label = name });
            for (e.p.called.items) |v| try out.append(a, .{ .value = try a.dupe(u8, v), .label = name });
            for (e.p.emails.items) |v| try out.append(a, .{ .value = try a.dupe(u8, v), .label = mail });
            for (e.p.phones.items) |v| {
                try out.append(a, .{ .value = try a.dupe(u8, v), .label = phone });
                if (try hide_mod.phoneBare(a, v)) |bare| try out.append(a, .{ .value = bare, .label = phone });
            }
        }
        return out.items;
    }

    pub fn meetingNote(b: *Book, a: std.mem.Allocator, attendees: []const Attendee, today: i64) ![]const u8 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        var out: std.ArrayList(u8) = .empty;
        for (attendees) |at| {
            const e = (try b.exact(a, at)) orelse continue;
            const p = &e.p;
            var soon: []const u8 = "";
            if (p.birthday) |d| {
                const in_days = nextOn(d, today) - today;
                const md = try (Date{ .m = d.m, .d = d.d }).words(a);
                if (in_days == 0) {
                    soon = "birthday today";
                } else if (in_days == 1) {
                    soon = try std.fmt.allocPrint(a, "birthday tomorrow, {s}", .{md});
                } else if (in_days <= 14) soon = try std.fmt.allocPrint(a, "birthday {s}, in {d} days", .{ md, in_days });
            }
            if (soon.len == 0 and p.relation.len == 0) continue;
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, try p.title(a));
            if (soon.len > 0) try out.print(a, ": {s}", .{soon});
            try out.append(a, '.');
        }
        return out.items;
    }

    /// What `moveNotes` did.
    pub const Moved = struct {
        /// The people whose notes went into memory.
        people: usize = 0,
        /// The memory items written (one a person, several past ~1,900 bytes).
        items: usize = 0,
        /// The copy of the one person's file, when one moved
        /// ("ola-kowalska.txt.migrated").
        one: []const u8 = "",
        /// What the owner calls those whose keep-in-touch lines stopped.
        stopped: []const []const u8 = &.{},
        /// Done before (the marker was there): nothing was read.
        before: bool = false,

        /// What the owner is told; "" when nothing moved.
        pub fn text(m: Moved, a: std.mem.Allocator) ![]const u8 {
            if (m.people == 0) return "";
            var out: std.ArrayList(u8) = .empty;
            if (m.people == 1)
                try out.print(a, "Notes on 1 person are in memory now (/memory). The old file is kept as state/people/{s}.", .{m.one})
            else
                try out.print(a, "Notes on {d} people are in memory now (/memory). The old files are kept as state/people/NAME.txt.migrated.", .{m.people});
            if (m.stopped.len > 0) try out.print(a, " Keep-in-touch reminders stopped for {s}.", .{try std.mem.join(a, ", ", m.stopped)});
            return out.items;
        }
    };

    /// The notes of before into memory, once (`marker`, state/people-moved,
    /// says it was done; then a line written into a file by hand stays
    /// there). A person's lines that are not facts of theirs any more
    /// (preferences, notes, dates, in touch, keep in touch) become one
    /// memory text, "About Ola Kowalska (sister): likes Polish poetry; …",
    /// in parts past ~1,900 bytes, dated when the file last changed but
    /// before every item memory holds (they take only the prompt's room
    /// left over, never an item that was in it); the
    /// file's bytes are kept as `ID.txt.migrated`, then it is written again
    /// with its facts and the lines harness never read (those stay where
    /// no model sees them; an `added` line goes: it only counted keeping
    /// in touch). Nothing is lost: what memory masks (stored secrets) is
    /// whole in the copy. An error stops it before the marker: the file it
    /// was at as it was, and `at` its name (in `a`); those moved before
    /// stay moved. The next start tries again and doubles nothing (an
    /// equal text is the item there, an equal copy that copy).
    pub fn moveNotes(b: *Book, a: std.mem.Allocator, mem: *memory.Store, marker: []const u8, now_s: i64, at: *[]const u8) !Moved {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        at.* = "";
        if (Io.Dir.cwd().access(b.io, marker, .{})) |_| return .{ .before = true } else |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        }
        var d = try Io.Dir.cwd().openDir(b.io, b.dir, .{ .iterate = true });
        defer d.close(b.io);
        // a file the book did not read at start stops it (the next start,
        // which reads it, moves it), unless it is too big to be anyone's
        var it = d.iterate();
        while (try it.next(b.io)) |f| {
            if (f.kind != .file or !std.mem.endsWith(u8, f.name, ".txt")) continue;
            const id = f.name[0 .. f.name.len - 4];
            if (!validId(id) or b.entryOf(id) != null) continue;
            at.* = try a.dupe(u8, f.name);
            _ = d.readFileAlloc(b.io, f.name, a, .limited(max_file)) catch |e| switch (e) {
                error.StreamTooLong => continue,
                else => return e,
            };
            return error.NotReadAtStart;
        }
        at.* = "";
        var got: Moved = .{};
        var stopped: std.ArrayList([]const u8) = .empty;
        for (b.entries.items) |e| {
            const p = &e.p;
            var phrases: std.ArrayList([]const u8) = .empty;
            var stay: std.ArrayList([]const u8) = .empty;
            var kept_in_touch = false;
            for (p.other.items) |line| switch (try movedPhrase(a, line)) {
                .move => |ph| {
                    try phrases.append(a, ph.text);
                    if (ph.keep) kept_in_touch = true;
                },
                .drop => {},
                .stay => try stay.append(a, line),
            };
            // nothing but its facts (perhaps `added`, lines never read):
            // left as it is
            if (phrases.items.len == 0) continue;
            const name = try std.fmt.allocPrint(a, "{s}.txt", .{p.id});
            at.* = name;
            const raw = try d.readFileAlloc(b.io, name, a, .limited(max_file));
            const st = try d.statFile(b.io, name, .{ .follow_symlinks = false });
            const mtime_s: i64 = @intCast(std.math.clamp(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s), 0, @max(now_s, 0)));
            // dated when the person's file last changed, never before it
            // (an item of memory with a date that never read can't pull it
            // back to 1970); a file with no time of its own: now
            const when_s: i64 = if (mtime_s > 0) mtime_s else now_s;
            const parts = try notesText(a, try p.memoryHead(a), phrases.items);
            // in memory before the file loses it, the copy before the rewrite
            for (parts) |part| {
                const kept = try mem.keep(part, when_s);
                if (!kept.merged) mem.stamp(kept.id, .{ .by = .import }) catch {};
            }
            const kept = try keepCopy(b.io, a, b.dir, name, raw);
            var slim = p.*;
            slim.other = stay;
            try b.save(a, &slim);
            // the lines that stay, in the book's own list (no more than were)
            p.other.clearRetainingCapacity();
            p.other.appendSliceAssumeCapacity(stay.items);
            got.people += 1;
            got.items += parts.len;
            got.one = kept;
            if (kept_in_touch) try stopped.append(a, try a.dupe(u8, p.short()));
        }
        at.* = "";
        got.stopped = stopped.items;
        var db: [10]u8 = undefined;
        try util.writeReplace(b.io, marker, try std.fmt.allocPrint(a, "moved {s}: {d} people, {d} items\n", .{ dateOfDay(@divFloor(now_s, 86400)).text(&db), got.people, got.items }));
        return got;
    }
};

/// The most bytes of one memory text the move writes (memory keeps 2,000:
/// room for a stored secret's mask to be longer than the secret).
const part_bytes: usize = 1900;

const Phrase = struct { text: []const u8, keep: bool = false };

/// What becomes of a line the file no longer reads.
const Moving = union(enum) {
    /// A note of before: it says this in the person's memory text.
    move: Phrase,
    /// It says nothing (no value, `added`): it goes.
    drop,
    /// Harness never read it (no `=`, a key of its own): it stays in the
    /// file, where no model sees it, as before.
    stay,
};

/// What becomes of `line`, one the file no longer reads.
fn movedPhrase(a: std.mem.Allocator, line: []const u8) !Moving {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .stay;
    var kb: [32]u8 = undefined;
    const key = keyOf(&kb, line[0..eq]);
    const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
    if (std.mem.eql(u8, key, "added")) return .drop;
    const note = std.mem.eql(u8, key, "preference") or std.mem.eql(u8, key, "note") or std.mem.eql(u8, key, "date");
    const keep = std.mem.eql(u8, key, "keep in touch");
    if (!note and !keep and !std.mem.eql(u8, key, "in touch")) return .stay;
    if (v.len == 0) return .drop;
    if (note) return .{ .move = .{ .text = v } };
    if (!keep) return .{ .move = .{ .text = try std.fmt.allocPrint(a, "last in touch {s}", .{v}) } };
    var every = v;
    for ([_][]const u8{ "every ", "an ", "a ", "1 " }) |w| if (std.ascii.startsWithIgnoreCase(every, w)) {
        every = every[w.len..];
        break;
    };
    return .{ .move = .{ .text = try std.fmt.allocPrint(a, "wanted to keep in touch every {s}", .{every}), .keep = true } };
}

/// A person's memory text, "About TITLE: a; b; c.", in parts of at most
/// `part_bytes` when it is longer ("About TITLE (2 of 3): …"); a phrase
/// longer than a part is broken at a space.
fn notesText(a: std.mem.Allocator, title: []const u8, phrases: []const []const u8) ![]const []const u8 {
    // "About " TITLE " (99 of 99)" ": "
    const head = 6 + title.len + 11 + 2;
    const room = part_bytes - @min(head, part_bytes / 2);
    var bodies: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    for (phrases) |ph| {
        var rest = ph;
        while (rest.len > 0) {
            const sep: []const u8 = if (cur.items.len > 0) "; " else "";
            if (cur.items.len + sep.len + rest.len <= room) {
                try cur.appendSlice(a, sep);
                try cur.appendSlice(a, rest);
                break;
            }
            if (cur.items.len > 0) {
                try bodies.append(a, cur.items);
                cur = .empty;
                continue;
            }
            // longer than a part alone: as much as fits, then the rest
            const n = breakAt(rest, room);
            try bodies.append(a, rest[0..n]);
            rest = std.mem.trimStart(u8, rest[n..], " ");
        }
    }
    if (cur.items.len > 0) try bodies.append(a, cur.items);
    const out = try a.alloc([]const u8, bodies.items.len);
    for (bodies.items, 0..) |body, i| {
        const stop: []const u8 = if (body.len > 0 and std.mem.indexOfScalar(u8, ".!?", body[body.len - 1]) != null) "" else ".";
        out[i] = if (bodies.items.len == 1)
            try std.fmt.allocPrint(a, "About {s}: {s}{s}", .{ title, body, stop })
        else
            try std.fmt.allocPrint(a, "About {s} ({d} of {d}): {s}{s}", .{ title, i + 1, bodies.items.len, body, stop });
    }
    return out;
}

/// Where `s` (longer than `max`) is broken: at its last space past half
/// of `max`, else at a letter's edge.
fn breakAt(s: []const u8, max: usize) usize {
    if (std.mem.lastIndexOfScalar(u8, s[0..max], ' ')) |i| if (i > max / 2) return i;
    const n = util.cut(s, max).len;
    return if (n > 0) n else max;
}

/// The bytes `raw` of `name` in folder `dir` kept beside it as
/// NAME.migrated (else the first free of .migrated-2 …); nothing written
/// when one of them holds them already. The copy's name.
fn keepCopy(io: Io, a: std.mem.Allocator, dir: []const u8, name: []const u8, raw: []const u8) ![]const u8 {
    var n: u32 = 1;
    while (true) : (n += 1) {
        const kept = if (n == 1) try std.fmt.allocPrint(a, "{s}.migrated", .{name}) else try std.fmt.allocPrint(a, "{s}.migrated-{d}", .{ name, n });
        const path = try std.fs.path.join(a, &.{ dir, kept });
        const old = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file + 1)) catch |e| switch (e) {
            error.FileNotFound => {
                try util.writeReplace(io, path, raw);
                return kept;
            },
            error.StreamTooLong => continue,
            else => return e,
        };
        if (std.mem.eql(u8, old, raw)) return kept;
    }
}

/// What the file keeps of one person, a fact a line (the rest is memory).
fn card(a: std.mem.Allocator, p: *const Person) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\n", .{try p.title(a)});
    if (p.called.items.len > 0) try out.print(a, "Called: {s}\n", .{try std.mem.join(a, ", ", p.called.items)});
    if (p.birthday) |d| try out.print(a, "Birthday: {s}\n", .{try d.words(a)});
    if (p.anniversary) |d| try out.print(a, "Anniversary: {s}\n", .{try d.words(a)});
    if (p.emails.items.len > 0) try out.print(a, "Email: {s}\n", .{try std.mem.join(a, ", ", p.emails.items)});
    if (p.phones.items.len > 0) try out.print(a, "Phone: {s}\n", .{try std.mem.join(a, ", ", p.phones.items)});
    try out.print(a, "File: state/people/{s}.txt", .{p.id});
    return out.items;
}

// ---- occasions ----

pub const Kind = enum { day, week };
pub const Occasion = enum { birthday, anniversary };

/// One line due on a day, with what its words need.
pub const Line = struct {
    kind: Kind,
    /// What `Told` keeps of it once it is said.
    key: []const u8,
    id: []const u8,
    /// What the owner calls them.
    who: []const u8,
    occasion: Occasion = .birthday,
    /// The occasion's day.
    on: i64 = 0,
    in_days: i64 = 0,
    /// Their age, or the years since the anniversary.
    years: ?i64 = null,
    /// "Phone +48 600 100 200"; "".
    reach: []const u8 = "",
};

/// What a day brings: every birthday and anniversary of the day, else the
/// nearest a week ahead.
pub const Plan = struct { day: i64, lines: []const Line };

/// The day of `date` on or after `day`.
fn nextOn(date: Date, day: i64) i64 {
    const y = util.civil(day).y;
    const o = date.inYear(y);
    return if (o >= day) o else date.inYear(y + 1);
}

/// The line the owner reads.
pub fn lineText(a: std.mem.Allocator, l: Line) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const occ = @tagName(l.occasion);
    switch (l.kind) {
        .week => {
            const when = if (l.in_days == 1) try a.dupe(u8, "tomorrow") else if (l.in_days == 7) try a.dupe(u8, "in a week") else try std.fmt.allocPrint(a, "in {d} days", .{l.in_days});
            try out.print(a, "{s}'s {s} is {s}, on {s}", .{ l.who, occ, when, try weekdayWords(a, l.on) });
            if (l.years) |y| {
                if (l.occasion == .birthday) try out.print(a, " (turns {d})", .{y}) else try out.print(a, " ({d} year{s})", .{ y, if (y == 1) "" else "s" });
            }
            try out.append(a, '.');
            return out.items;
        },
        .day => {
            try out.print(a, "Today is {s}'s {s}", .{ l.who, occ });
            if (l.years) |y| {
                if (l.occasion == .birthday) try out.print(a, " ({d})", .{y}) else try out.print(a, " ({d} year{s})", .{ y, if (y == 1) "" else "s" });
            }
            try out.append(a, '.');
        },
    }
    if (l.reach.len > 0) try out.print(a, " {s}.", .{l.reach});
    return out.items;
}

// ---- the tool ----

pub const tool_def: model.ToolDef = .{
    .name = "people",
    .description = "The people the owner deals with (family, friends, colleagues), for their birthdays and how to reach them. find: who matches a name, what the owner calls them (\"my sister\") or a relation; empty name lists everyone. show: what is kept of one person: what they are called, relation, birthday, anniversary, email, phone. note: one of those facts the owner told you about a person (someone new when no one has the name). Other facts about a person: remember them; recall their name finds what else is known (their notes of before too).",
    .schema_json =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["find","show","note"]},"name":{"type":"string","description":"the person (find: words to look for)"},"field":{"type":"string","enum":["called","relation","birthday","anniversary","email","phone"],"description":"note: which fact"},"value":{"type":"string","description":"note: the fact. Dates YYYY-MM-DD, or MM-DD without the year"}},"required":["action"]}
    ,
};

/// What the gate decides on: `find WORDS`, `show NAME`, `note NAME FIELD`.
pub fn gateArg(a: std.mem.Allocator, input_json: []const u8) ![]const u8 {
    const v = jv.parse(a, input_json) orelse return error.BadInput;
    const action = jv.str(jv.get(v, "action")) orelse return error.BadInput;
    const name = std.mem.trim(u8, jv.str(jv.get(v, "name")) orelse "", " \t\r\n");
    if (std.mem.eql(u8, action, "find")) return if (name.len == 0) "find" else std.fmt.allocPrint(a, "find {s}", .{name});
    if (name.len == 0) return error.BadInput;
    if (std.mem.eql(u8, action, "show")) return std.fmt.allocPrint(a, "show {s}", .{name});
    if (std.mem.eql(u8, action, "note")) {
        const field = jv.str(jv.get(v, "field")) orelse return error.BadInput;
        return std.fmt.allocPrint(a, "note {s} {s}", .{ name, field });
    }
    return error.BadInput;
}

pub const Called = struct {
    text: []const u8,
    is_error: bool = false,
    /// What the owner is told beside the answer (a fact noted).
    notice: ?[]const u8 = null,
};

/// A `people` call; `private`: the run's conversation is private (nothing
/// is noted).
pub fn call(b: *Book, a: std.mem.Allocator, input_json: []const u8, private: bool) !Called {
    const v = jv.parse(a, input_json) orelse return .{ .text = "the input must be JSON", .is_error = true };
    const action = jv.str(jv.get(v, "action")) orelse "";
    const name = jv.str(jv.get(v, "name")) orelse "";
    if (std.mem.eql(u8, action, "find")) return .{ .text = try b.findText(a, name) };
    if (std.mem.eql(u8, action, "show")) return .{ .text = try b.cardText(a, name) };
    if (!std.mem.eql(u8, action, "note")) return .{ .text = "action is one of find, show, note", .is_error = true };
    if (private) return .{ .text = "not saved: this conversation is private" };
    const n = try b.note(a, name, jv.str(jv.get(v, "field")) orelse "", jv.str(jv.get(v, "value")) orelse "");
    if (!n.ok) return .{ .text = n.text, .is_error = true };
    const got = (try b.get(a, name)) orelse return .{ .text = n.text };
    return .{ .text = n.text, .notice = if (n.saved) try std.fmt.allocPrint(a, "{s} (/person {s})", .{ n.text, got.name }) else null };
}

/// A meeting's attendee, as the diary gives them.
pub const Attendee = struct { name: []const u8 = "", email: []const u8 = "" };

const t = std.testing;

/// A day number from a date.
fn dayOf(y: i64, m: u8, d: u8) i64 {
    return util.daysFromCivil(y, m, d);
}

const BookFix = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    book: Book,
    dir: []const u8,

    fn init(f: *BookFix) !void {
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.dir = try std.fs.path.join(a, &.{ root, "people" });
        f.book = .init(t.allocator, t.io, f.dir, try std.fs.path.join(a, &.{ root, "people-told" }));
        try f.book.load();
    }

    fn deinit(f: *BookFix) void {
        f.book.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn file(f: *BookFix, id: []const u8) ![]const u8 {
        const a = f.arena.allocator();
        return Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(a, &.{ f.dir, try std.fmt.allocPrint(a, "{s}.txt", .{id}) }), a, .limited(max_file));
    }

    fn reload(f: *BookFix) !void {
        f.book.deinit();
        f.book = .init(t.allocator, t.io, f.book.dir, f.book.told_path);
        try f.book.load();
    }
};

const ola_file =
    \\name = Ola Kowalska
    \\called = Ola
    \\called = my sister
    \\relation = sister
    \\birthday = 1989-11-28
    \\anniversary = 2015-06-20
    \\date = name day 06-24
    \\preference = likes Polish poetry
    \\preference = allergic to nuts
    \\note = works nights at the hospital
    \\email = ola@example.com
    \\phone = +48 600 100 200
    \\in touch = 2026-08-02
    \\keep in touch = 3 months
    \\added = 2026-01-10
    \\colour = green
    \\
;

/// Her file as harness writes it now: the facts it keeps.
const ola_slim =
    \\name = Ola Kowalska
    \\called = Ola
    \\called = my sister
    \\relation = sister
    \\birthday = 1989-11-28
    \\anniversary = 2015-06-20
    \\email = ola@example.com
    \\phone = +48 600 100 200
    \\
;

test "a_person_file_round_trips" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try Person.parse(a, "ola-kowalska", ola_slim);
    try t.expectEqualStrings("Ola Kowalska", p.name);
    try t.expectEqual(2, p.called.items.len);
    try t.expectEqualStrings("my sister", p.called.items[1]);
    try t.expectEqualStrings("sister", p.relation);
    try t.expectEqual(Date{ .y = 1989, .m = 11, .d = 28 }, p.birthday.?);
    try t.expectEqual(Date{ .y = 2015, .m = 6, .d = 20 }, p.anniversary.?);
    try t.expectEqualStrings("ola@example.com", p.emails.items[0]);
    try t.expectEqualStrings("+48 600 100 200", p.phones.items[0]);
    try t.expectEqual(0, p.other.items.len);
    try t.expectEqualStrings(ola_slim, try p.render(a));
    // Windows line ends, as Notepad writes them: the same person
    const crlf = try std.mem.replaceOwned(u8, a, ola_slim, "\n", "\r\n");
    try t.expectEqualStrings(ola_slim, try (try Person.parse(a, "ola-kowalska", crlf)).render(a));
    // lines harness doesn't read are kept as they are, in their order,
    // after the facts (a file of before, read and not yet moved, loses none)
    const old = try Person.parse(a, "ola-kowalska", ola_file);
    try t.expectEqual(8, old.other.items.len);
    try t.expectEqualStrings(ola_slim ++
        \\date = name day 06-24
        \\preference = likes Polish poetry
        \\preference = allergic to nuts
        \\note = works nights at the hospital
        \\in touch = 2026-08-02
        \\keep in touch = 3 months
        \\added = 2026-01-10
        \\colour = green
        \\
    , try old.render(a));
    // no name line: the file's id is its name
    try t.expectEqualStrings("anna", (try Person.parse(a, "anna", "relation = neighbour\n")).name);
}

test "dates_read" {
    try t.expectEqual(Date{ .y = 1989, .m = 11, .d = 28 }, Date.parse("1989-11-28").?);
    try t.expectEqual(Date{ .y = 1989, .m = 11, .d = 28 }, Date.parse("19891128").?);
    try t.expectEqual(Date{ .y = 1989, .m = 11, .d = 28 }, Date.parse("1989-11-28T00:00:00Z").?);
    try t.expectEqual(Date{ .m = 4, .d = 12 }, Date.parse("04-12").?);
    try t.expectEqual(Date{ .m = 4, .d = 12 }, Date.parse("--04-12").?);
    try t.expectEqual(Date{ .m = 4, .d = 12 }, Date.parse("--0412").?);
    try t.expectEqual(Date{ .m = 2, .d = 29 }, Date.parse("02-29").?);
    // a year before 1900 is none (Apple's contacts write 1604)
    try t.expectEqual(Date{ .m = 4, .d = 12 }, Date.parse("1604-04-12").?);
    for ([_][]const u8{ "", "1989-13-01", "1989-02-30", "2026-02-29", "12", "tomorrow", "1989-11-28x" }) |bad| try t.expect(Date.parse(bad) == null);
}

test "find_by_name_what_the_owner_calls_them_and_relation" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    _ = try f.book.note(a, "Ola Kowalska", "called", "my sister");
    _ = try f.book.note(a, "Ola Kowalska", "relation", "sister");
    _ = try f.book.note(a, "Ola Nowak", "relation", "colleague");
    _ = try f.book.note(a, "Łukasz Żółć", "email", "lukasz@example.com");
    // by the whole name, any case
    try t.expectEqualStrings("Ola Kowalska", (try f.book.get(a, "ola kowalska")).?.name);
    // by what the owner calls her, with or without "my"
    try t.expectEqualStrings("Ola Kowalska", (try f.book.get(a, "my sister")).?.name);
    try t.expectEqualStrings("Ola Kowalska", (try f.book.get(a, "sister")).?.name);
    // a letter's case beyond ASCII
    try t.expectEqualStrings("Łukasz Żółć", (try f.book.get(a, "łukasz")).?.name);
    try t.expectEqualStrings("Łukasz Żółć", (try f.book.get(a, "lukasz@example.com")).?.name);
    // a first name two people share names no one alone
    try t.expect((try f.book.get(a, "Ola")) == null);
    const found = try f.book.findText(a, "ola");
    try t.expect(std.mem.indexOf(u8, found, "Ola Kowalska (sister)") != null);
    try t.expect(std.mem.indexOf(u8, found, "Ola Nowak (colleague)") != null);
    try t.expect(std.mem.indexOf(u8, try f.book.cardText(a, "ola"), "Several people match ola: Ola Kowalska, Ola Nowak.") != null);
    try t.expectEqualStrings("I know nobody by the name Basia yet. /people lists everyone.", try f.book.cardText(a, "Basia"));
    try t.expectEqualStrings("No one matches basia.", try f.book.findText(a, "basia"));
}

test "note_adds_and_replaces_facts" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var n = try f.book.note(a, "Ola", "birthday", "1989-11-28");
    try t.expect(n.ok);
    try t.expectEqualStrings("Noted for Ola: birthday 28 November 1989.", n.text);
    n = try f.book.note(a, "Ola", "called", "Olka");
    try t.expectEqualStrings("Noted for Ola: called Olka.", n.text);
    // the same again: nothing new
    n = try f.book.note(a, "ola", "nickname", "olka");
    try t.expectEqualStrings("Already known of Ola: olka.", n.text);
    // one-valued facts are replaced; a date needs a date
    _ = try f.book.note(a, "Ola", "relation", "friend");
    _ = try f.book.note(a, "Ola", "relation", "sister");
    n = try f.book.note(a, "Ola", "birthday", "soon");
    try t.expect(!n.ok);
    try t.expectEqualStrings("A birthday is a date: YYYY-MM-DD, or MM-DD without the year.", n.text);
    n = try f.book.note(a, "Ola", "email", "ola at home");
    try t.expectEqualStrings("That is not an email address.", n.text);
    // what she likes, how often to be in touch: no fact of the file's,
    // and the answer says where it goes
    for ([_][]const u8{ "preference", "note", "keep in touch", "in touch", "date", "shoe size" }) |field| {
        n = try f.book.note(a, "Ola", field, "likes Polish poetry");
        try t.expect(!n.ok);
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "No such fact: {s}. One of: called, relation, birthday, anniversary, email, phone. Anything else about a person: remember it.", .{field}), n.text);
    }
    // written whole, and read back
    try f.reload();
    try t.expectEqualStrings("sister", (try f.book.get(a, "Ola")).?.relation);
    try t.expectEqualStrings("name = Ola\ncalled = Olka\nrelation = sister\nbirthday = 1989-11-28\n", try f.file("ola"));
    // a value's line ends are spaces: one value never makes two lines
    _ = try f.book.note(a, "Ola", "called", "line one\r\nrelation = enemy");
    try f.reload();
    try t.expectEqualStrings("sister", (try f.book.get(a, "Ola")).?.relation);
}

test "file_names_stay_in_the_folder" {
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("ola-kowalska", slug(&buf, "Ola Kowalska"));
    try t.expectEqualStrings("lukasz-zolc", slug(&buf, "Łukasz Żółć"));
    try t.expectEqualStrings("etc-passwd", slug(&buf, "../../etc/passwd"));
    try t.expectEqualStrings("person", slug(&buf, "李"));
    try t.expectEqualStrings("person", slug(&buf, ".."));
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    _ = try f.book.note(a, "Zoe Smith", "relation", "friend");
    _ = try f.book.note(a, "Zoë Smith", "relation", "cousin");
    try t.expectEqualStrings("cousin", (try f.book.get(a, "Zoë Smith")).?.relation);
    try t.expectEqualStrings("zoe-smith-2", (try f.book.get(a, "Zoë Smith")).?.id);
    try t.expectEqualStrings("friend", (try f.book.get(a, "Zoe Smith")).?.relation);
    _ = try f.book.note(a, "../../x", "relation", "none");
    // a temp file left by a write, a file by another name, a planted name
    var d = try Io.Dir.cwd().openDir(t.io, f.dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = "zoe-smith.txt.tmp-0a1b2c", .data = "name = Half Written\n" });
    try d.writeFile(t.io, .{ .sub_path = "notes.md", .data = "name = Not A Person\n" });
    try d.writeFile(t.io, .{ .sub_path = "zosia.txt", .data = "name = Zosia\r\nrelation = niece\r\n" });
    try d.writeFile(t.io, .{ .sub_path = "zosia.txt.migrated", .data = "name = Old Zosia\n" });
    try f.reload();
    try t.expectEqual(4, f.book.count());
    try t.expect((try f.book.get(a, "Half Written")) == null);
    try t.expect((try f.book.get(a, "Old Zosia")) == null);
    try t.expectEqualStrings("niece", (try f.book.get(a, "Zosia")).?.relation);
    // nothing outside the folder
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, try std.fs.path.join(a, &.{ f.dir, "..", "x.txt" }), .{}));
}

fn note3(f: *BookFix, name: []const u8, facts: []const [2][]const u8) !void {
    for (facts) |x| {
        const n = try f.book.note(f.arena.allocator(), name, x[0], x[1]);
        if (!n.ok) {
            std.debug.print("note {s} {s}: {s}\n", .{ name, x[0], n.text });
            return error.NotNoted;
        }
    }
}

fn planOf(f: *BookFix, day: i64) !Plan {
    const p = (try f.book.planDay(f.arena.allocator(), day)) orelse return error.PlannedAlready;
    try f.book.markTold(p);
    return p;
}

test "a_birthday_a_week_before_and_on_the_day" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try note3(&f, "Ola Kowalska", &.{ .{ "called", "Ola" }, .{ "called", "my sister" }, .{ "birthday", "1989-11-28" }, .{ "phone", "+48 600 100 200" } });
    // an ordinary day brings nothing, once
    try t.expectEqual(0, (try planOf(&f, dayOf(2026, 11, 20))).lines.len);
    try t.expect((try f.book.planDay(a, dayOf(2026, 11, 20))) == null);
    // a week before: one line
    const wk = try planOf(&f, dayOf(2026, 11, 21));
    try t.expectEqual(1, wk.lines.len);
    const w = wk.lines[0];
    try t.expectEqual(Kind.week, w.kind);
    try t.expectEqual(7, w.in_days);
    try t.expectEqual(37, w.years.?);
    try t.expectEqualStrings("Ola's birthday is in a week, on Saturday 28 November (turns 37).", try lineText(a, w));
    // said: not again the next days
    try t.expectEqual(0, (try planOf(&f, dayOf(2026, 11, 22))).lines.len);
    try t.expectEqual(0, (try planOf(&f, dayOf(2026, 11, 27))).lines.len);
    // on the day, with how to reach her
    const on = try planOf(&f, dayOf(2026, 11, 28));
    try t.expectEqual(1, on.lines.len);
    try t.expectEqualStrings("Today is Ola's birthday (37). Phone +48 600 100 200.", try lineText(a, on.lines[0]));
    // what was said is kept across a restart
    try f.reload();
    try t.expect((try f.book.planDay(a, dayOf(2026, 11, 28))) == null);
    try t.expectEqual(0, (try planOf(&f, dayOf(2026, 11, 29))).lines.len);
}

test "one_line_a_day_the_rest_the_next_day" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try note3(&f, "Adam", &.{.{ "birthday", "12-05" }});
    try note3(&f, "Dora", &.{.{ "birthday", "1990-12-05" }});
    try note3(&f, "Beata", &.{.{ "birthday", "12-07" }});
    // what was said, as harness of before kept it (a keep-in-touch line
    // among it): read as it is
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = f.book.told_path, .data = "day 19000\n19000 touch celina\n" });
    try f.reload();
    var said: std.ArrayList(u8) = .empty;
    var day = dayOf(2026, 12, 1);
    while (day <= dayOf(2026, 12, 7)) : (day += 1) {
        const p = try planOf(&f, day);
        for (p.lines) |l| try said.print(a, "{d}: {s}\n", .{ util.civil(day).d, try lineText(a, l) });
    }
    try t.expectEqualStrings(
        \\1: Adam's birthday is in 4 days, on Saturday 5 December.
        \\2: Dora's birthday is in 3 days, on Saturday 5 December (turns 36).
        \\3: Beata's birthday is in 4 days, on Monday 7 December.
        \\5: Today is Adam's birthday.
        \\5: Today is Dora's birthday (36).
        \\7: Today is Beata's birthday.
        \\
    , said.items);
    // its old key let go after 800 days, as any
    try t.expect(std.mem.indexOf(u8, try Io.Dir.cwd().readFileAlloc(t.io, f.book.told_path, a, .unlimited), "touch celina") == null);
}

test "feb_29_and_the_years_turn" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try note3(&f, "Ewa", &.{.{ "birthday", "2000-02-29" }});
    try note3(&f, "Filip", &.{.{ "birthday", "01-03" }});
    try note3(&f, "Gosia", &.{ .{ "anniversary", "2015-06-20" }, .{ "email", "gosia@example.com" } });
    const ny = try planOf(&f, dayOf(2026, 12, 27));
    try t.expectEqualStrings("Filip's birthday is in a week, on Sunday 3 January.", try lineText(a, ny.lines[0]));
    try t.expectEqualStrings("Filip's birthday is tomorrow, on Sunday 3 January.", try lineText(a, .{ .kind = .week, .key = "", .id = "filip", .who = "Filip", .on = dayOf(2027, 1, 3), .in_days = 1 }));
    // not a leap year: the day before 1 March
    const leapless = try planOf(&f, dayOf(2027, 2, 28));
    try t.expectEqualStrings("Today is Ewa's birthday (27).", try lineText(a, leapless.lines[0]));
    const ann = try planOf(&f, dayOf(2027, 6, 20));
    try t.expectEqualStrings("Today is Gosia's anniversary (12 years). Email gosia@example.com.", try lineText(a, ann.lines[0]));
}

test "a_meeting_note_says_the_relation_and_a_near_birthday" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try note3(&f, "Ola Kowalska", &.{ .{ "email", "ola@example.com" }, .{ "relation", "sister" }, .{ "birthday", "1989-11-28" } });
    try note3(&f, "Marek", &.{.{ "relation", "colleague" }});
    try note3(&f, "Basia", &.{.{ "phone", "601 200 300" }});
    const who: []const Attendee = &.{ .{ .name = "O. K.", .email = "ola@example.com" }, .{ .name = "Marek" }, .{ .name = "Basia" }, .{ .name = "Someone Else", .email = "someone@example.com" } };
    // by email or the whole name; one with nothing to say left out
    try t.expectEqualStrings("Ola Kowalska (sister): birthday 28 November, in 8 days.\nMarek (colleague).", try f.book.meetingNote(a, who, dayOf(2026, 11, 20)));
    try t.expectEqualStrings("Ola Kowalska (sister): birthday tomorrow, 28 November.", try f.book.meetingNote(a, who[0..1], dayOf(2026, 11, 27)));
    try t.expectEqualStrings("Ola Kowalska (sister): birthday today.", try f.book.meetingNote(a, who[0..1], dayOf(2026, 11, 28)));
    // a birthday further off: the relation alone
    try t.expectEqualStrings("Ola Kowalska (sister).", try f.book.meetingNote(a, who[0..1], dayOf(2026, 10, 1)));
    try t.expectEqualStrings("", try f.book.meetingNote(a, who[2..], dayOf(2026, 11, 20)));
}

test "notes_move_to_memory_once_and_nothing_is_lost" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const root = std.fs.path.dirname(f.dir).?;
    const marker = try std.fs.path.join(a, &.{ root, "people-moved" });
    var mem = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "memory" }));
    defer mem.deinit();
    mem.secrets = &.{.{ .name = "wifi", .value = "wifi-pass-8812-secret" }};
    var d = try Io.Dir.cwd().openDir(t.io, f.dir, .{});
    defer d.close(t.io);
    // Ola's file of before, as Notepad saves it, with a stored secret in a
    // note and a line harness never read
    const ola_old = try std.mem.replaceOwned(u8, a, ola_file ++ "note = the wifi password is wifi-pass-8812-secret\nan unknown line without an equals sign\n", "\n", "\r\n");
    try d.writeFile(t.io, .{ .sub_path = "ola-kowalska.txt", .data = ola_old });
    // Marek's: moved before a crash (its item and its copy are there)
    const marek_old = "name = Marek\nkeep in touch = every month\nin touch = 2026-10-01\n";
    try d.writeFile(t.io, .{ .sub_path = "marek.txt", .data = marek_old });
    try d.writeFile(t.io, .{ .sub_path = "marek.txt.migrated", .data = marek_old });
    _ = try mem.keep("About Marek: wanted to keep in touch every month; last in touch 2026-10-01.", 1000);
    // Basia's has nothing to move (an `added` line alone)
    const basia_old = "name = Basia\nrelation = neighbour\nadded = 2026-01-10\n";
    try d.writeFile(t.io, .{ .sub_path = "basia.txt", .data = basia_old });
    // Zofia's is long: 150 notes and one line of 3,000 bytes; a copy of
    // something else holds the first free name
    var zofia: std.ArrayList(u8) = .empty;
    try zofia.appendSlice(a, "name = Zofia Wójcik\n");
    for (0..150) |i| try zofia.print(a, "note = fact number {d} about her garden, the roses and the long walks by the river\n", .{i});
    try zofia.appendSlice(a, "note =");
    for (0..500) |_| try zofia.appendSlice(a, " tulip");
    try zofia.appendSlice(a, " end-of-the-long-line\n");
    try t.expect(zofia.items.len > 14 * 1024 and zofia.items.len < max_file);
    try d.writeFile(t.io, .{ .sub_path = "zofia-wojcik.txt", .data = zofia.items });
    try d.writeFile(t.io, .{ .sub_path = "zofia-wojcik.txt.migrated", .data = "something else\n" });
    // Maria's: what the owner calls her is in her text, so a search for
    // it finds her (her first name is in her name already)
    try d.writeFile(t.io, .{ .sub_path = "maria-nowak.txt", .data = "name = Maria Nowak\ncalled = Mum\ncalled = maria\ncalled = my mum\nrelation = mother\npreference = likes her garden quiet in the morning\n" });
    try f.reload();
    const ola_mtime: i64 = @intCast(@divFloor((try d.statFile(t.io, "ola-kowalska.txt", .{})).mtime.nanoseconds, std.time.ns_per_s));
    const now_s = util.nowSeconds(t.io) + 86400;

    var at: []const u8 = "";
    const moved = try f.book.moveNotes(a, &mem, marker, now_s, &at);
    try t.expect(!moved.before);
    try t.expectEqualStrings("", at);
    try t.expectEqual(4, moved.people);
    try t.expectEqualStrings("Notes on 4 people are in memory now (/memory). The old files are kept as state/people/NAME.txt.migrated. Keep-in-touch reminders stopped for Marek, Ola.", try moved.text(a));
    // Ola: every note in one memory text, the secret masked there, dated
    // when her file last changed, not before (memory held an item of 1970,
    // Marek's, at 1000)
    const ola_text = "About Ola Kowalska (sister): name day 06-24; likes Polish poetry; allergic to nuts; works nights at the hospital; last in touch 2026-08-02; wanted to keep in touch every 3 months; the wifi password is [secret:wifi].";
    var ola_item: ?*memory.Item = null;
    for (mem.items.items) |it| if (std.mem.eql(u8, it.body, ola_text)) {
        ola_item = it;
    };
    try t.expect(ola_mtime > 1000);
    try t.expectEqual(ola_mtime, ola_item.?.created_s);
    try t.expectEqual(ola_mtime, ola_item.?.touched_s);
    // her file keeps its facts and the lines harness never read (no model
    // saw them before, none does now); the copy is every byte of before
    try t.expectEqualStrings(ola_slim ++ "colour = green\nan unknown line without an equals sign\n", try f.file("ola-kowalska"));
    try t.expectEqualStrings(ola_old, try d.readFileAlloc(t.io, "ola-kowalska.txt.migrated", a, .unlimited));
    try t.expectEqual(2, (try f.book.get(a, "Ola")).?.other.items.len);
    for (mem.items.items) |it| try t.expect(std.mem.indexOf(u8, it.body, "colour") == null and std.mem.indexOf(u8, it.body, "unknown line") == null);
    // Maria: found by what the owner calls her
    const mums = try mem.search(a, "Mum");
    try t.expectEqual(1, mums.len);
    try t.expectEqualStrings("About Maria Nowak (Mum, mother): likes her garden quiet in the morning.", mums[0].body);
    try t.expectEqualStrings("name = Maria Nowak\ncalled = Mum\ncalled = maria\ncalled = my mum\nrelation = mother\n", try f.file("maria-nowak"));
    // the secret is nowhere in memory's files
    var md = try Io.Dir.cwd().openDir(t.io, mem.dir, .{ .iterate = true });
    defer md.close(t.io);
    var mit = md.iterate();
    while (try mit.next(t.io)) |e| try t.expect(std.mem.indexOf(u8, try md.readFileAlloc(t.io, e.name, a, .unlimited), "wifi-pass-8812-secret") == null);
    // Marek: the item of before is not doubled, nor its copy
    var mareks: usize = 0;
    for (mem.items.items) |it| if (std.mem.startsWith(u8, it.body, "About Marek")) {
        mareks += 1;
    };
    try t.expectEqual(1, mareks);
    try t.expectError(error.FileNotFound, d.access(t.io, "marek.txt.migrated-2", .{}));
    try t.expectEqualStrings("name = Marek\n", try f.file("marek"));
    // Basia: left as she was, no copy
    try t.expectEqualStrings(basia_old, try f.file("basia"));
    try t.expectError(error.FileNotFound, d.access(t.io, "basia.txt.migrated", .{}));
    // Zofia: in parts under memory's 2,000 bytes, each saying which, and
    // every note in one of them; her copy under the next free name
    var parts: std.ArrayList(u8) = .empty;
    var n_parts: usize = 0;
    for (mem.items.items) |it| if (std.mem.startsWith(u8, it.body, "About Zofia Wójcik (")) {
        n_parts += 1;
        try t.expect(it.body.len <= part_bytes);
        try parts.appendSlice(a, it.body);
    };
    try t.expect(n_parts >= 7);
    try t.expect(std.mem.indexOf(u8, parts.items, try std.fmt.allocPrint(a, "About Zofia Wójcik (1 of {d}): fact number 0 about", .{n_parts})) != null);
    for (0..150) |i| try t.expect(std.mem.indexOf(u8, parts.items, try std.fmt.allocPrint(a, "fact number {d} about her garden, the roses and the long walks by the river", .{i})) != null);
    try t.expectEqual(500, std.mem.count(u8, parts.items, "tulip"));
    try t.expect(std.mem.indexOf(u8, parts.items, "end-of-the-long-line") != null);
    try t.expectEqualStrings(zofia.items, try d.readFileAlloc(t.io, "zofia-wojcik.txt.migrated-2", a, .unlimited));
    try t.expectEqualStrings("something else\n", try d.readFileAlloc(t.io, "zofia-wojcik.txt.migrated", a, .unlimited));
    try t.expectEqualStrings("name = Zofia Wójcik\n", try f.file("zofia-wojcik"));
    try t.expectEqual(1 + 1 + 1 + n_parts, mem.items.items.len);
    // the marker; once: the next start reads nothing and writes nothing
    try t.expect(std.mem.startsWith(u8, try Io.Dir.cwd().readFileAlloc(t.io, marker, a, .unlimited), "moved "));
    try f.reload();
    const again = try f.book.moveNotes(a, &mem, marker, now_s, &at);
    try t.expect(again.before);
    try t.expectEqualStrings("", try again.text(a));
    try t.expectEqual(1 + 1 + 1 + n_parts, mem.items.items.len);
    // after it, a line written by hand stays in the file
    try d.writeFile(t.io, .{ .sub_path = "basia.txt", .data = "name = Basia\npreference = likes tea\n" });
    try f.reload();
    _ = try f.book.note(a, "Basia", "relation", "neighbour");
    try t.expectEqualStrings("name = Basia\nrelation = neighbour\npreference = likes tea\n", try f.file("basia"));
}

test "moved_notes_are_dated_when_their_file_changed_never_1970" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const root = std.fs.path.dirname(f.dir).?;
    const marker = try std.fs.path.join(a, &.{ root, "people-moved" });
    var mem = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "memory" }));
    defer mem.deinit();
    const now_s = util.nowSeconds(t.io) + 60;
    // the owner's items, older than the person's file; one whose date
    // never read (0: 1970)
    var owners: [3]*memory.Item = undefined;
    for (&owners, 0..) |*o, i| {
        const kept = try mem.keep(try std.fmt.allocPrint(a, "The owner's long-held fact number {d}: the household is vegetarian.", .{i}), if (i == 2) 0 else now_s - @as(i64, @intCast(i + 1)) * 30 * 86400);
        o.* = mem.find(kept.id).?;
    }
    // a person's file written just now (in touch today)
    var d = try Io.Dir.cwd().openDir(t.io, f.dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = "ola-kowalska.txt", .data = ola_file });
    const mtime: i64 = @intCast(@divFloor((try d.statFile(t.io, "ola-kowalska.txt", .{})).mtime.nanoseconds, std.time.ns_per_s));
    try f.reload();
    var at: []const u8 = "";
    const moved = try f.book.moveNotes(a, &mem, marker, now_s, &at);
    try t.expectEqual(1, moved.people);
    var ola: ?*memory.Item = null;
    for (mem.items.items) |it| if (std.mem.startsWith(u8, it.body, "About Ola Kowalska")) {
        ola = it;
    };
    // when her file last changed: not before it, and never 1970
    try t.expectEqual(mtime, ola.?.created_s);
    try t.expectEqual(mtime, ola.?.touched_s);
    try t.expect(ola.?.touched_s > owners[0].touched_s);
    // newer than the owner's items, so in the prompt before them
    // (past the cap, three quarters of it are for the items touched last)
    const shown = try mem.inPrompt(a, (ola.?.body.len + 3) * 4 / 3 + 2);
    try t.expectEqual(1, shown.items.len);
    try t.expect(shown.items[0] == ola.?);
}

test "a_move_that_fails_stops_before_the_marker_and_the_next_start_moves" {
    var f: BookFix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const root = std.fs.path.dirname(f.dir).?;
    const marker = try std.fs.path.join(a, &.{ root, "people-moved" });
    var mem = try memory.Store.load(t.allocator, t.io, try std.fs.path.join(a, &.{ root, "memory" }));
    defer mem.deinit();
    var d = try Io.Dir.cwd().openDir(t.io, f.dir, .{});
    defer d.close(t.io);
    try d.writeFile(t.io, .{ .sub_path = "ola-kowalska.txt", .data = ola_file });
    try f.reload();
    const now_s = util.nowSeconds(t.io);
    var at: []const u8 = "";
    // a file the book did not read (written after it read the folder):
    // nothing moves now; the next start reads it and moves it
    const zenon = "name = Zenon\nnote = plays chess on Sundays\n";
    try d.writeFile(t.io, .{ .sub_path = "zenon.txt", .data = zenon });
    try t.expectError(error.NotReadAtStart, f.book.moveNotes(a, &mem, marker, now_s, &at));
    try t.expectEqualStrings("zenon.txt", at);
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, marker, .{}));
    try t.expectEqualStrings(ola_file, try f.file("ola-kowalska"));
    try t.expectEqualStrings(zenon, try f.file("zenon"));
    try t.expectEqual(0, mem.items.items.len);
    // memory can't be written: it stops at Ola, her file as it was and no
    // copy of it, memory as it was, no marker
    try f.reload();
    try Io.Dir.cwd().deleteTree(t.io, mem.dir);
    try t.expectError(error.FileNotFound, f.book.moveNotes(a, &mem, marker, now_s, &at));
    try t.expectEqualStrings("ola-kowalska.txt", at);
    try t.expectError(error.FileNotFound, Io.Dir.cwd().access(t.io, marker, .{}));
    try t.expectEqualStrings(ola_file, try f.file("ola-kowalska"));
    try t.expectError(error.FileNotFound, d.access(t.io, "ola-kowalska.txt.migrated", .{}));
    try t.expectEqualStrings(zenon, try f.file("zenon"));
    try t.expectEqual(0, mem.items.items.len);
    // the folder back: the next try moves both, and marks it done
    try Io.Dir.cwd().createDirPath(t.io, mem.dir);
    const moved = try f.book.moveNotes(a, &mem, marker, now_s, &at);
    try t.expectEqual(2, moved.people);
    try t.expectEqual(2, mem.items.items.len);
    try t.expectEqualStrings(ola_slim ++ "colour = green\n", try f.file("ola-kowalska"));
    try t.expectEqualStrings("name = Zenon\n", try f.file("zenon"));
    try t.expectEqualStrings(ola_file, try d.readFileAlloc(t.io, "ola-kowalska.txt.migrated", a, .unlimited));
    try Io.Dir.cwd().access(t.io, marker, .{});
}
