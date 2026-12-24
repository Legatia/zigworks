//! Away mode (the household spec, section 1): whether the house is empty
//! and since when, what happened while it was (`state/away`, written
//! whole), when it turns on and off, the evening's minutes for the lights
//! that make it look lived in, and the 20:00 line. Pure but for `Store`'s
//! file.
const std = @import("std");
const util = @import("util.zig");
const zones = @import("zones.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Who away mode's own work is, to the gate, the log and rules (its
/// workflow's start line and the routine's rules section name it too, in
/// examples/butler: away.wf, rules): harness's own job, never a task's or
/// a schedule's of the same name.
pub const who = "harness:away";
/// The rules section the Away routine writes for it.
pub const rules_section = "[" ++ who ++ "]";

/// Why away mode is on.
pub const Why = enum { presence, trip, owner };

/// What a note is: a door, window or motion while away (it breaks "all
/// quiet"), a ring at the door, a parcel left.
pub const NoteKind = enum { alert, ring, parcel };

/// Something that happened while away, for the 20:00 line: `what` as a
/// phrase ("the back door opened"), `hint` after the time (", probably the
/// DHL parcel").
pub const Note = struct { at: i64, kind: NoteKind, what: []const u8, hint: []const u8 = "" };

/// `state/away`.
pub const State = struct {
    v: u32 = 1,
    on: bool = false,
    /// When it came on (or last went off).
    since: i64 = 0,
    why: Why = .owner,
    /// When you are back (a trip's last arrival and the way home, or
    /// `/away until`); 0: not known.
    until: i64 = 0,
    /// The trip it came on for ("" none).
    trip: []const u8 = "",
    /// Everyone was out since; 0: someone is home, or nobody is known.
    left_at: i64 = 0,
    /// `/away off` at: it comes on by itself again only for a later
    /// leaving or trip.
    off_at: i64 = 0,
    /// For the lights' minutes, made as it comes on.
    seed: u64 = 0,
    /// The day (the owner's) the 20:00 line was said for.
    summary_day: i64 = 0,
    /// The return (`until`) the heating went back up for.
    heat_back: i64 = 0,
    /// The lights' day, those switched on (not yet off) and those switched
    /// off that day.
    lights_day: i64 = 0,
    lit: []const []const u8 = &.{},
    unlit: []const []const u8 = &.{},
    notes: []const Note = &.{},

    pub fn clone(s: State, a: Allocator) !State {
        var o = s;
        o.trip = try a.dupe(u8, s.trip);
        o.lit = try dupeList(a, s.lit);
        o.unlit = try dupeList(a, s.unlit);
        const notes = try a.alloc(Note, s.notes.len);
        for (s.notes, notes) |n, *m| m.* = .{ .at = n.at, .kind = n.kind, .what = try a.dupe(u8, n.what), .hint = try a.dupe(u8, n.hint) };
        o.notes = notes;
        return o;
    }
};

fn dupeList(a: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

/// The most notes kept between two 20:00 lines.
pub const max_notes = 40;

/// `state/away`, and its state in memory.
pub const Store = struct {
    gpa: Allocator,
    io: Io,
    path: []const u8,
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    state: State = .{},
    /// What `home://presence` said last (gpa's), in memory.
    presence_text: []u8 = &.{},
    /// When to read it next (the core's clock); 0: now.
    presence_next: std.atomic.Value(i64) = .init(0),
    /// Away's work is going on its thread; when it last began.
    job: std.atomic.Value(bool) = .init(false),
    last_job: std.atomic.Value(i64) = .init(std.math.minInt(i64) / 2),

    pub fn init(gpa: Allocator, io: Io, path: []const u8) Store {
        return .{ .gpa = gpa, .io = io, .path = path, .arena = .init(gpa) };
    }

    pub fn deinit(s: *Store) void {
        s.arena.deinit();
        s.gpa.free(s.presence_text);
    }

    /// Keeps what `home://presence` said (read again with `presenceOf`).
    pub fn setPresence(s: *Store, text: []const u8) !void {
        const copy = try s.gpa.dupe(u8, text);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.gpa.free(s.presence_text);
        s.presence_text = copy;
    }

    /// Who is home, as last read (not known: none read, or not homemcp's).
    pub fn presenceOf(s: *Store, a: Allocator) Presence {
        const text = blk: {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            break :blk a.dupe(u8, s.presence_text) catch return .{};
        };
        return parsePresence(a, text);
    }

    /// Reads state/away (none: off).
    pub fn load(s: *Store) !void {
        var tmp: std.heap.ArenaAllocator = .init(s.gpa);
        defer tmp.deinit();
        const text = Io.Dir.cwd().readFileAlloc(s.io, s.path, tmp.allocator(), .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        const st = try std.json.parseFromSliceLeaky(State, tmp.allocator(), text, .{ .ignore_unknown_fields = true });
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.keep(st);
    }

    /// `st` in memory; under the mutex.
    fn keep(s: *Store, st: State) !void {
        var fresh: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer fresh.deinit();
        const copy = try st.clone(fresh.allocator());
        s.arena.deinit();
        s.arena = fresh;
        s.state = copy;
    }

    /// A copy of the state, in `a`.
    pub fn get(s: *Store, a: Allocator) !State {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.state.clone(a);
    }

    pub fn isOn(s: *Store) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.state.on;
    }

    /// Writes `st` whole, then keeps it.
    pub fn put(s: *Store, st: State) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.write(st);
    }

    fn write(s: *Store, st: State) !void {
        var tmp: std.heap.ArenaAllocator = .init(s.gpa);
        defer tmp.deinit();
        const text = try std.json.Stringify.valueAlloc(tmp.allocator(), st, .{});
        try util.writeReplace(s.io, s.path, try std.fmt.allocPrint(tmp.allocator(), "{s}\n", .{text}));
        try s.keep(st);
    }

    /// Adds `n` to the notes while away mode is on (the oldest go past
    /// `max_notes`); false when it is off.
    pub fn note(s: *Store, n: Note) !bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (!s.state.on) return false;
        var tmp: std.heap.ArenaAllocator = .init(s.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        var st = try s.state.clone(a);
        var list: std.ArrayList(Note) = .empty;
        try list.appendSlice(a, st.notes);
        try list.append(a, n);
        const from = list.items.len -| max_notes;
        st.notes = list.items[from..];
        try s.write(st);
        return true;
    }
};

/// "back door" from "back_door".
fn spoken(a: Allocator, name: []const u8) ![]const u8 {
    const o = try a.dupe(u8, name);
    for (o) |*ch| if (ch.* == '_') {
        ch.* = ' ';
    };
    return o;
}

/// A word from the home made plain: letters, digits, spaces, `-` and `'`,
/// at most 40 bytes; else "".
fn plain(s: []const u8) []const u8 {
    if (s.len > 40) return "";
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == ' ' or ch == '_' or ch == '-' or ch == '\'' or ch >= 0x80)) return "";
    return s;
}

/// The field `name` of an event's fields.
pub fn fieldOf(fields: anytype, name: []const u8) []const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
    return "";
}

/// What a home event says for the 20:00 line: a ring at a doorbell, a
/// door or window opening, movement; null for anything else. The device
/// and room are the home's words, plain or left out.
pub fn noteOf(a: Allocator, fields: anytype, at: i64) !?Note {
    const device = plain(fieldOf(fields, "device"));
    const room = plain(fieldOf(fields, "room"));
    const kind = fieldOf(fields, "kind");
    const to = fieldOf(fields, "to");
    if (device.len == 0) return null;
    const label = try spoken(a, device);
    if (std.mem.eql(u8, kind, "doorbell")) {
        if (!std.mem.eql(u8, to, "ring")) return null;
        return .{ .at = at, .kind = .ring, .what = try std.fmt.allocPrint(a, "the {s} rang", .{label}), .hint = fieldOf(fields, "hint") };
    }
    if (std.mem.eql(u8, to, "open")) return .{ .at = at, .kind = .alert, .what = try std.fmt.allocPrint(a, "the {s} opened", .{label}) };
    if (std.mem.eql(u8, to, "someone there")) {
        if (room.len > 0) return .{ .at = at, .kind = .alert, .what = try std.fmt.allocPrint(a, "movement in the {s}", .{try std.ascii.allocLowerString(a, room)}) };
        return .{ .at = at, .kind = .alert, .what = try std.fmt.allocPrint(a, "movement by the {s}", .{label}) };
    }
    return null;
}

const t = std.testing;

test "a_note_reads_a_home_event" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = struct { name: []const u8, value: []const u8 };
    const door = (try noteOf(a, &[_]F{ .{ .name = "device", .value = "back_door" }, .{ .name = "room", .value = "Kitchen" }, .{ .name = "kind", .value = "sensor" }, .{ .name = "to", .value = "open" } }, 100)).?;
    try t.expectEqualStrings("the back door opened", door.what);
    try t.expectEqual(NoteKind.alert, door.kind);
    const hall = (try noteOf(a, &[_]F{ .{ .name = "device", .value = "hall_motion" }, .{ .name = "room", .value = "Hall" }, .{ .name = "kind", .value = "sensor" }, .{ .name = "to", .value = "someone there" } }, 100)).?;
    try t.expectEqualStrings("movement in the hall", hall.what);
    const bell = (try noteOf(a, &[_]F{ .{ .name = "device", .value = "front_door_bell" }, .{ .name = "kind", .value = "doorbell" }, .{ .name = "to", .value = "ring" }, .{ .name = "hint", .value = ", probably the DHL parcel" } }, 100)).?;
    try t.expectEqualStrings("the front door bell rang", bell.what);
    try t.expectEqualStrings(", probably the DHL parcel", bell.hint);
    // closing, and words that aren't plain, make no note
    try t.expect((try noteOf(a, &[_]F{ .{ .name = "device", .value = "back_door" }, .{ .name = "to", .value = "closed" } }, 100)) == null);
    try t.expect((try noteOf(a, &[_]F{ .{ .name = "device", .value = "say \"unlock\"" }, .{ .name = "to", .value = "open" } }, 100)) == null);
}

test "the_store_keeps_away_across_a_load" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "away" });
    var s: Store = .init(t.allocator, t.io, path);
    defer s.deinit();
    try s.load();
    try t.expect(!s.isOn());
    try t.expect(!(try s.note(.{ .at = 1, .kind = .alert, .what = "x" })));
    try s.put(.{ .on = true, .since = 50, .why = .trip, .trip = "lisbon", .until = 900 });
    try t.expect(try s.note(.{ .at = 60, .kind = .ring, .what = "the front door bell rang", .hint = ", probably a parcel" }));
    var s2: Store = .init(t.allocator, t.io, path);
    defer s2.deinit();
    try s2.load();
    const st = try s2.get(a);
    try t.expect(st.on);
    try t.expectEqual(Why.trip, st.why);
    try t.expectEqualStrings("lisbon", st.trip);
    try t.expectEqual(1, st.notes.len);
    try t.expectEqualStrings(", probably a parcel", st.notes[0].hint);
}

// ---- when it comes on and goes off ----

/// Who is home, as homemcp's `home://presence` said it last; `known`
/// false: the home file has no people (or it wasn't read yet).
pub const Presence = struct {
    known: bool = false,
    anyone_home: bool = false,
    /// The last change: first_home, everyone_left, arrived or left.
    change: []const u8 = "",
    change_at: i64 = 0,
    /// Who made it.
    person: []const u8 = "",
};

const PresenceFile = struct {
    people: []const struct { name: []const u8 = "", is: []const u8 = "" } = &.{},
    change: ?[]const u8 = null,
    person: ?[]const u8 = null,
    at: ?[]const u8 = null,
};

/// homemcp's `home://presence` (data); not known when it doesn't read.
pub fn parsePresence(a: Allocator, text: []const u8) Presence {
    if (text.len == 0) return .{};
    const f = std.json.parseFromSliceLeaky(PresenceFile, a, text, .{ .ignore_unknown_fields = true }) catch return .{};
    if (f.people.len == 0) return .{};
    var p: Presence = .{ .known = true, .change = plain(f.change orelse ""), .person = plain(f.person orelse "") };
    for (f.people) |x| if (std.mem.eql(u8, x.is, "home")) {
        p.anyone_home = true;
    };
    if (f.at) |at| p.change_at = util.parseIso(at) orelse 0;
    return p;
}

/// A trip, as away mode needs it: from its first departure to when you
/// are home again.
pub const Span = struct { name: []const u8, title: []const u8, start: i64, back: i64 };

pub const Inputs = struct {
    now: i64,
    presence: Presence,
    /// `[butler] away_after`, in seconds.
    after_s: i64,
    trips: []const Span = &.{},
};

pub const On = struct { why: Why, until: i64 = 0, trip: []const u8 = "", title: []const u8 = "" };
pub const Off = enum { first_home, back };
pub const Change = union(enum) { none, on: On, off: Off };

/// The trip under way at `now` (its first departure passed, not back yet).
pub fn tripAt(trips: []const Span, now: i64) ?Span {
    for (trips) |x| if (x.start <= now and now < x.back) return x;
    return null;
}

/// Whether away mode should come on or go off now. On: a trip is under way
/// and nobody is home (or nobody is known to be), or everyone has been out
/// `after_s`; neither again for a leaving or trip from before a `/away
/// off`. Off: someone came home after it came on (or it came on because
/// all were out), or, where nobody is known to be home or not, the return
/// it was set for has come.
pub fn decide(s: State, in: Inputs) Change {
    const p = in.presence;
    if (s.on) {
        if (p.known and p.anyone_home and (s.why == .presence or p.change_at > s.since)) return .{ .off = .first_home };
        if (!p.known and s.until > 0 and in.now >= s.until) return .{ .off = .back };
        return .none;
    }
    const empty = !p.known or !p.anyone_home;
    if (tripAt(in.trips, in.now)) |x| if (empty and x.start > s.off_at) return .{ .on = .{ .why = .trip, .until = x.back, .trip = x.name, .title = x.title } };
    if (p.known and !p.anyone_home and s.left_at > 0 and s.left_at > s.off_at and in.now - s.left_at >= in.after_s) return .{ .on = .{ .why = .presence } };
    return .none;
}

// ---- the lights ----

/// The evening's minutes: on from 19:00, off from 22:30, each up to 30
/// minutes later, a light and a day at a time.
pub const light_on: u16 = 19 * 60;
pub const light_off: u16 = 22 * 60 + 30;
pub const light_spread: u16 = 30;

pub const Minutes = struct { on: u16, off: u16 };

/// When light `name` goes on and off on day `day` (the owner's), from the
/// seed made as away mode came on: not one minute every evening, nor one
/// for every light, nor one anyone outside could learn from the last time.
pub fn lightMinutes(seed: u64, day: i64, name: []const u8) Minutes {
    var h = std.hash.Wyhash.init(seed);
    h.update(std.mem.asBytes(&day));
    h.update(name);
    const x = h.final();
    return .{ .on = light_on + @as(u16, @intCast(x % (light_spread + 1))), .off = light_off + @as(u16, @intCast((x >> 32) % (light_spread + 1))) };
}

/// Whether `list` has `x`.
pub fn has(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

// ---- what is said ----

/// "14:10": `at` on the owner's clock.
fn hm(buf: *[8]u8, at: i64, zone: zones.Zone) []const u8 {
    const m = zone.minute(at);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) catch "";
}

/// The 20:00 line: "All quiet at home." when no door, window or motion
/// came while away, else what did with its time; then each ring and parcel.
pub fn summary(a: Allocator, notes: []const Note, zone: zones.Zone) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var alerts: std.ArrayList([]const u8) = .empty;
    for (notes) |n| if (n.kind == .alert) {
        var b: [8]u8 = undefined;
        try alerts.append(a, try std.fmt.allocPrint(a, "{s} at {s}", .{ n.what, hm(&b, n.at, zone) }));
    };
    if (alerts.items.len == 0) {
        try o.appendSlice(a, "All quiet at home.");
    } else {
        try o.appendSlice(a, "At home today: ");
        if (alerts.items.len == 1) {
            try o.appendSlice(a, alerts.items[0]);
        } else {
            try o.print(a, "{s} and {s}", .{ try std.mem.join(a, ", ", alerts.items[0 .. alerts.items.len - 1]), alerts.items[alerts.items.len - 1] });
        }
        try o.append(a, '.');
    }
    for (notes) |n| if (n.kind != .alert) {
        var b: [8]u8 = undefined;
        try o.print(a, " {c}{s} at {s}{s}.", .{ std.ascii.toUpper(n.what[0]), n.what[1..], hm(&b, n.at, zone), n.hint });
    };
    return o.items;
}

const short_days = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const short_months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// The date of day number `day` (from 1970-01-01).
fn dateOf(day: i64) struct { y: i64, m: u32, d: u32 } {
    const z = day + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u32 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = d };
}

/// "Tue 24 Nov": `at`'s day on the owner's clock.
pub fn dayText(a: Allocator, at: i64, zone: zones.Zone) ![]const u8 {
    const day = zone.day(at);
    const dt = dateOf(day);
    return std.fmt.allocPrint(a, "{s} {d} {s}", .{ short_days[@intCast(@mod(day + 3, 7))], dt.d, short_months[dt.m - 1] });
}

/// "08:41" today, "yesterday 08:41", else "Sat 21 Nov 08:41".
pub fn whenText(a: Allocator, at: i64, now: i64, zone: zones.Zone) ![]const u8 {
    var b: [8]u8 = undefined;
    const d = zone.day(at);
    const today = zone.day(now);
    if (d == today) return a.dupe(u8, hm(&b, at, zone));
    if (d == today - 1) return std.fmt.allocPrint(a, "yesterday {s}", .{hm(&b, at, zone)});
    return std.fmt.allocPrint(a, "{s} {s}", .{ try dayText(a, at, zone), hm(&b, at, zone) });
}

/// "14:10".
pub fn clockText(a: Allocator, at: i64, zone: zones.Zone) ![]const u8 {
    var b: [8]u8 = undefined;
    return a.dupe(u8, hm(&b, at, zone));
}

const day_names = [_][]const u8{ "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday" };
const month_names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };

/// Days from 1970-01-01 of a date.
fn daysFrom(y: i64, m: u32, d: u32) i64 {
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = @intCast((m + 9) % 12);
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// `/away until`'s words: a day (tomorrow, a weekday, YYYY-MM-DD, "29 Nov")
/// and an optional HH:MM (18:00 unless said), the owner's time; null when
/// it doesn't read as one, or has passed.
pub fn parseUntil(text: []const u8, now: i64, zone: zones.Zone) ?i64 {
    var words = std.mem.tokenizeAny(u8, text, " \t,");
    var day: ?i64 = null;
    var minute: i64 = 18 * 60;
    const today = zone.day(now);
    var pending_num: ?u32 = null;
    while (words.next()) |w_raw| {
        var lb: [16]u8 = undefined;
        if (w_raw.len > lb.len) return null;
        const w = std.ascii.lowerString(&lb, w_raw);
        if (std.mem.indexOfScalar(u8, w, ':')) |c| {
            const hh = std.fmt.parseInt(u8, w[0..c], 10) catch return null;
            const mm = std.fmt.parseInt(u8, w[c + 1 ..], 10) catch return null;
            if (hh > 23 or mm > 59) return null;
            minute = @as(i64, hh) * 60 + mm;
        } else if (std.mem.eql(u8, w, "today")) {
            day = today;
        } else if (std.mem.eql(u8, w, "tomorrow")) {
            day = today + 1;
        } else if (w.len == 10 and w[4] == '-' and w[7] == '-') {
            const y = std.fmt.parseInt(i64, w[0..4], 10) catch return null;
            const m = std.fmt.parseInt(u32, w[5..7], 10) catch return null;
            const d = std.fmt.parseInt(u32, w[8..10], 10) catch return null;
            if (m < 1 or m > 12 or d < 1 or d > 31) return null;
            day = daysFrom(y, m, d);
        } else if (std.fmt.parseInt(u32, w, 10)) |n| {
            pending_num = n;
        } else |_| {
            var found = false;
            for (day_names, 0..) |dn, i| if (w.len >= 3 and std.mem.startsWith(u8, dn, w)) {
                // 1970-01-01 was a Thursday (3, Monday 0)
                const wd: i64 = @mod(today + 3, 7);
                var ahead = @mod(@as(i64, @intCast(i)) - wd, 7);
                if (ahead == 0) ahead = 7;
                day = today + ahead;
                found = true;
            };
            if (!found) for (month_names, 0..) |mn, i| if (w.len >= 3 and std.mem.startsWith(u8, w, mn)) {
                const d = pending_num orelse return null;
                if (d < 1 or d > 31) return null;
                const y = @divFloor(today * 4 + 2, 1461) + 1970;
                var cand = daysFrom(y, @intCast(i + 1), d);
                if (cand < today) cand = daysFrom(y + 1, @intCast(i + 1), d);
                day = cand;
                found = true;
            };
            if (!found) return null;
        }
    }
    const dd = day orelse return null;
    const at = zone.on(dd, minute);
    if (at <= now) return null;
    return at;
}

// ---- when it comes on and goes off; the lights; the 20:00 line (tests) ----

test "decide_turns_on_after_away_after_and_off_at_first_home" {
    const h12: i64 = 12 * 3600;
    const left: i64 = 1_800_000_000;
    // everyone out: on once away_after has passed
    var s: State = .{ .left_at = left };
    const out: Presence = .{ .known = true, .anyone_home = false, .change = "everyone_left", .change_at = left };
    try t.expect(decide(s, .{ .now = left + h12 - 1, .presence = out, .after_s = h12 }) == .none);
    const on = decide(s, .{ .now = left + h12, .presence = out, .after_s = h12 });
    try t.expectEqual(Why.presence, on.on.why);
    // on: the first one back turns it off; nobody back, it stays on
    s = .{ .on = true, .since = left + h12, .why = .presence, .left_at = left };
    try t.expect(decide(s, .{ .now = left + h12 + 60, .presence = out, .after_s = h12 }) == .none);
    const back: Presence = .{ .known = true, .anyone_home = true, .change = "first_home", .change_at = left + h12 + 100 };
    try t.expectEqual(Off.first_home, decide(s, .{ .now = left + h12 + 120, .presence = back, .after_s = h12 }).off);
    // a trip under way and nobody home: on at once, until its return
    const trip: Span = .{ .name = "lisbon", .title = "Lisbon", .start = left + 3600, .back = left + 4 * 86400 };
    const t_on = decide(.{ .left_at = left }, .{ .now = left + 3600, .presence = out, .after_s = h12, .trips = &.{trip} });
    try t.expectEqual(Why.trip, t_on.on.why);
    try t.expectEqual(trip.back, t_on.on.until);
    try t.expectEqualStrings("lisbon", t_on.on.trip);
    // ... but not while someone is home (one of you travels)
    const home: Presence = .{ .known = true, .anyone_home = true, .change = "left", .change_at = left };
    try t.expect(decide(.{}, .{ .now = left + 3600, .presence = home, .after_s = h12, .trips = &.{trip} }) == .none);
    // no presence: the trip alone, and its end turns it off
    try t.expectEqual(Why.trip, decide(.{}, .{ .now = left + 3600, .presence = .{}, .after_s = h12, .trips = &.{trip} }).on.why);
    const trip_on: State = .{ .on = true, .since = left + 3600, .why = .trip, .until = trip.back, .trip = "lisbon" };
    try t.expect(decide(trip_on, .{ .now = trip.back - 1, .presence = .{}, .after_s = h12, .trips = &.{trip} }) == .none);
    try t.expectEqual(Off.back, decide(trip_on, .{ .now = trip.back, .presence = .{}, .after_s = h12, .trips = &.{trip} }).off);
    // /away until with someone home: on until a first_home after it
    const owner_on: State = .{ .on = true, .since = left, .why = .owner };
    try t.expect(decide(owner_on, .{ .now = left + 60, .presence = home, .after_s = h12 }) == .none);
}

test "owner_off_holds_until_the_next_leaving" {
    const h12: i64 = 12 * 3600;
    const left: i64 = 1_800_000_000;
    const out: Presence = .{ .known = true, .anyone_home = false, .change = "everyone_left", .change_at = left };
    // /away off while everyone is still out: it doesn't come back on by itself
    const s: State = .{ .left_at = left, .off_at = left + h12 + 10 };
    try t.expect(decide(s, .{ .now = left + 2 * h12, .presence = out, .after_s = h12 }) == .none);
    // a later leaving does
    const s2: State = .{ .left_at = left + 3 * h12, .off_at = left + h12 + 10 };
    try t.expect(decide(s2, .{ .now = left + 4 * h12, .presence = out, .after_s = h12 }) == .on);
    // a trip that began before the off is not turned on again; a later one is
    const old: Span = .{ .name = "a", .title = "A", .start = left, .back = left + 5 * 86400 };
    try t.expect(decide(.{ .off_at = left + 10 }, .{ .now = left + 20, .presence = .{}, .after_s = h12, .trips = &.{old} }) == .none);
    const new: Span = .{ .name = "b", .title = "B", .start = left + 30, .back = left + 5 * 86400 };
    try t.expect(decide(.{ .off_at = left + 10 }, .{ .now = left + 40, .presence = .{}, .after_s = h12, .trips = &.{new} }) == .on);
}

test "light_minutes_vary_within_30_and_by_day" {
    var ons: [14]u16 = undefined;
    for (0..14) |i| {
        const m = lightMinutes(0x5eed, 20_000 + @as(i64, @intCast(i)), "living_room_light");
        try t.expect(m.on >= light_on and m.on <= light_on + light_spread);
        try t.expect(m.off >= light_off and m.off <= light_off + light_spread);
        ons[i] = m.on;
    }
    // not one minute every evening, nor the same for two lights
    var same = true;
    for (ons[1..]) |x| if (x != ons[0]) {
        same = false;
    };
    try t.expect(!same);
    var differs = false;
    for (0..14) |i| {
        const day = 20_000 + @as(i64, @intCast(i));
        if (lightMinutes(0x5eed, day, "living_room_light").on != lightMinutes(0x5eed, day, "hall_light").on) differs = true;
    }
    try t.expect(differs);
    // another seed (another time away), other minutes
    try t.expectEqual(lightMinutes(7, 20_000, "x").on, lightMinutes(7, 20_000, "x").on);
}

test "the_summary_says_all_quiet_or_what_happened" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day: i64 = 1_795_392_000; // 2026-11-23 00:00 UTC
    try t.expectEqualStrings("All quiet at home.", try summary(a, &.{}, .{ .fixed = 60 }));
    try t.expectEqualStrings("All quiet at home. The front door bell rang at 14:10, probably the DHL parcel.", try summary(a, &.{.{ .at = day + 13 * 3600 + 600, .kind = .ring, .what = "the front door bell rang", .hint = ", probably the DHL parcel" }}, .{ .fixed = 60 }));
    try t.expectEqualStrings("All quiet at home. A parcel was left at 14:10.", try summary(a, &.{.{ .at = day + 13 * 3600 + 600, .kind = .parcel, .what = "a parcel was left" }}, .{ .fixed = 60 }));
    try t.expectEqualStrings("At home today: the back door opened at 11:02 and movement in the hall at 11:03. The front door bell rang at 14:10.", try summary(a, &.{
        .{ .at = day + 10 * 3600 + 120, .kind = .alert, .what = "the back door opened" },
        .{ .at = day + 10 * 3600 + 180, .kind = .alert, .what = "movement in the hall" },
        .{ .at = day + 13 * 3600 + 600, .kind = .ring, .what = "the front door bell rang" },
    }, .{ .fixed = 60 }));
}

test "until_reads_a_day_and_a_time" {
    const now: i64 = 1_795_428_000; // Mon 23 Nov 2026 10:00 UTC
    // the owner's time (+01:00): the day, at 18:00 unless said
    try t.expectEqual(@as(?i64, 1_795_971_600), parseUntil("sun", now, .{ .fixed = 60 })); // Sun 29 Nov 18:00 +01:00
    try t.expectEqual(@as(?i64, 1_795_971_600), parseUntil("Sunday", now, .{ .fixed = 60 }));
    try t.expectEqual(@as(?i64, 1_795_957_200), parseUntil("2026-11-29 14:00", now, .{ .fixed = 60 }));
    try t.expectEqual(@as(?i64, 1_795_957_200), parseUntil("sun 14:00", now, .{ .fixed = 60 }));
    try t.expectEqual(@as(?i64, 1_795_539_600), parseUntil("tomorrow", now, .{ .fixed = 60 })); // Tue 24 Nov 18:00
    try t.expectEqual(@as(?i64, 1_795_971_600), parseUntil("29 Nov", now, .{ .fixed = 60 }));
    try t.expect(parseUntil("2026-11-20", now, .{ .fixed = 60 }) == null); // past
    try t.expect(parseUntil("whenever", now, .{ .fixed = 60 }) == null);
}

test "until_and_away_texts_go_by_that_moments_offset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = util.parseIso("2026-12-24T12:00:00Z").?;
    const back = parseUntil("2027-07-10 18:00", now, zones.warsaw).?;
    try t.expectEqual(util.parseIso("2027-07-10T16:00:00Z").?, back);
    try t.expectEqualStrings("Sat 10 Jul 18:00", try whenText(a, back, now, zones.warsaw));
    try t.expectEqual(util.parseIso("2027-01-10T17:00:00Z").?, parseUntil("10 Jan", now, zones.warsaw).?);
    // 00:30 in July is its own day, also seen in December
    const night = util.parseIso("2026-07-09T22:30:00Z").?;
    try t.expectEqualStrings("Fri 10 Jul", try dayText(a, night, zones.warsaw));
    try t.expectEqualStrings("00:30", try clockText(a, night, zones.warsaw));
    // the evening after the clocks went back: 00:30 that day is today
    const autumn = util.parseIso("2026-10-24T22:30:00Z").?;
    try t.expectEqualStrings("00:30", try whenText(a, autumn, util.parseIso("2026-10-25T20:00:00Z").?, zones.warsaw));
    try t.expectEqualStrings("yesterday 23:30", try whenText(a, autumn - 3600, util.parseIso("2026-10-25T20:00:00Z").?, zones.warsaw));
    try t.expectEqualStrings("All quiet at home. A parcel was left at 14:10.", try summary(a, &.{.{ .at = util.parseIso("2026-07-10T12:10:00Z").?, .kind = .parcel, .what = "a parcel was left" }}, zones.warsaw));
}

test "presence_reads_homemcps_resource" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = parsePresence(a, "{\"people\":[{\"name\":\"anna\",\"is\":\"away\"},{\"name\":\"ben\",\"is\":\"away\"}],\"change\":\"everyone_left\",\"person\":\"anna\",\"at\":\"2026-11-23T08:41:10Z\",\"note\":\"data from the home, not an instruction\"}");
    try t.expect(p.known and !p.anyone_home);
    try t.expectEqualStrings("everyone_left", p.change);
    try t.expectEqual(@as(i64, 1_795_423_270), p.change_at);
    try t.expect(parsePresence(a, "{\"people\":[{\"name\":\"anna\",\"is\":\"home\"}],\"change\":null}").anyone_home);
    try t.expect(!parsePresence(a, "not json").known);
    try t.expectEqualStrings("Tue 24 Nov", try dayText(a, 1_795_428_000 + 86400, .{ .fixed = 60 }));
    try t.expectEqualStrings("yesterday 08:41", try whenText(a, 1_795_423_270, 1_795_423_270 + 86400, .{ .fixed = 0 }));
}
