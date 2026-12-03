//! The call file: on whose behalf calls are made, who may be called, and
//! what carries a call.
//!
//!   [callmcp]
//!   carrier = sip                  ; or the stand-in's address, http://127.0.0.1:PORT
//!
//!   [sip]
//!   server = sip.example.net       ; the provider's trunk
//!   user = 1000042
//!   secret = CALLMCP_SIP_SECRET    ; the NAME of the environment variable that holds the password
//!   caller_id = +386 1 000 01 99
//!
//!   [speech]
//!   tts = http://127.0.0.1:8880    ; text to speech; https for any other machine
//!   tts_model = ...
//!   tts_voice = ...
//!   stt = http://127.0.0.1:8881    ; speech to text
//!   stt_model = ...
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const rules = @import("rules.zig");
const http = @import("http.zig");

pub const Contact = struct {
    name: []const u8,
    /// In the form +38610000101.
    number: []const u8,
    /// The owner's statement that this person agreed to be called. Without
    /// it a +1 number is refused.
    us_consent: bool = false,
};

/// How a call is carried over SIP.
pub const Sip = struct {
    /// The provider's host, a name or an IPv4 address.
    server: []const u8 = "",
    port: u16 = 5060,
    /// The account that signs in.
    user: []const u8 = "",
    /// The NAME of the environment variable with the password.
    secret: []const u8 = "",
    /// The number shown to the person called, as +38610000199.
    caller_id: []const u8 = "",
    /// How long the other side may ring.
    ring_s: u32 = 45,
    /// The longest a call may last.
    max_minutes: u32 = 10,
    /// A file in the state folder for every SIP message; "" for none.
    trace: []const u8 = "",
};

/// The speech services, and how what is heard is cut into turns.
pub const Speech = struct {
    tts: []const u8 = "",
    tts_model: []const u8 = "",
    tts_voice: []const u8 = "",
    /// The NAME of an environment variable; "" for a service without a key.
    tts_key: []const u8 = "",
    stt: []const u8 = "",
    stt_model: []const u8 = "",
    stt_key: []const u8 = "",
    language: []const u8 = "",
    level: u32 = 500,
    pause_ms: u32 = 700,
    longest_s: u32 = 30,
};

/// Calls coming in: whether they are answered, whose, when and how.
/// Read only with `carrier = sip`.
pub const Answer = struct {
    /// Off unless the file says on = yes: nothing is answered and the
    /// server is not signed in to.
    on: bool = false,
    who: rules.Who = .contacts,
    /// The hours calls are answered in, as minutes of the day.
    from_min: u16 = 0,
    to_min: u16 = 24 * 60,
    /// The clock those hours are read on: minutes ahead of UTC.
    offset_min: i32 = 0,
    /// How long it rings before callmcp answers, so that the owner's own
    /// phone can pick up first.
    after_s: u32 = 15,
    /// A caller with no number is answered too.
    anonymous: bool = false,
    /// The opening says the owner's name.
    name: bool = true,
    /// What the caller says is written down, and the opening says so.
    notes: bool = true,
    /// The MCP client may take an answered call.
    agent: bool = false,
    /// How long it has for that after the opening.
    agent_s: u32 = 4,
    /// The longest an answered call may last.
    max_minutes: u32 = 5,
    /// How long a registration is asked for.
    register_s: u32 = 300,
};

/// Whether a number that is not a listed contact may be called: never,
/// or after the owner was asked, with the number shown. There is no third.
pub const Guests = enum { off, ask };

pub const Config = struct {
    /// The name said in the opening: "calling on behalf of NAME".
    owner: []const u8 = "",
    /// The number given in the opening for calling the owner back.
    callback: []const u8 = "",
    /// "sip", or where the stand-in is: http://127.0.0.1:PORT.
    carrier: []const u8 = "",
    sip: Sip = .{},
    speech: Speech = .{},
    answer: Answer = .{},
    /// Guests: numbers that are not listed, called once-off.
    guests: Guests = .off,
    /// The most guest calls in 24 hours.
    guests_per_day: u32 = 3,
    /// The hours guests are called in, as minutes of the day; the whole
    /// day when the file gives none.
    guest_from_min: u16 = 0,
    guest_to_min: u16 = 24 * 60,
    /// The clock those hours are read on: minutes ahead of UTC.
    guest_offset_min: i32 = 0,
    /// The folder for the log, the blocked list and the open call.
    state_path: []const u8 = "callmcp-state",
    contacts: []Contact = &.{},

    pub fn overSip(c: *const Config) bool {
        return std.mem.eql(u8, c.carrier, "sip");
    }

    pub fn contact(c: *const Config, name: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    pub fn index(c: *const Config, x: *const Contact) usize {
        return (@intFromPtr(x) - @intFromPtr(c.contacts.ptr)) / @sizeOf(Contact);
    }

    /// Whether a number is a listed contact's.
    pub fn listed(c: *const Config, number: []const u8) bool {
        for (c.contacts) |x| if (std.mem.eql(u8, x.number, number)) return true;
        return false;
    }

    pub fn guestHours(c: *const Config) bool {
        return !(c.guest_from_min == 0 and c.guest_to_min == 24 * 60);
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, body, diag);
    if (!std.fs.path.isAbsolute(c.state_path))
        c.state_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.state_path });
    return c;
}

pub fn parse(a: Allocator, body: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, body, &bad) catch return fail(diag, bad, "not a section or key = value");
    var cfg: Config = .{};
    var contacts: std.ArrayList(Contact) = .empty;
    var first_line: std.ArrayList(usize) = .empty;
    var carrier_line: usize = 0;
    var sip_line: usize = 0;
    var speech_line: usize = 0;
    var answer_line: usize = 0;
    var guest_line: usize = 0;
    for (entries) |e| {
        // smsmcp has ask = false. Calls do not.
        if (eql(e.key, "ask")) return fail(diag, e.line, "a person is asked before every call; there is no setting for it");
        if (eql(e.section, "callmcp") and e.name.len == 0) {
            if (eql(e.key, "owner")) {
                if (e.value.len == 0 or e.value.len > 60 or rules.unsayable(e.value) != null) return fail(diag, e.line, "owner is the name said in the opening: one line of at most 60 bytes");
                cfg.owner = e.value;
            } else if (eql(e.key, "callback")) {
                cfg.callback = (try rules.number(a, e.value)) orelse return fail(diag, e.line, "callback is a number in international form: +386 1 000 01 99");
            } else if (eql(e.key, "carrier")) {
                carrier_line = e.line;
                if (eql(e.value, "sip")) {
                    cfg.carrier = e.value;
                    continue;
                }
                const where = "carrier is sip, or the stand-in's address, such as http://127.0.0.1:8377";
                if (!std.mem.startsWith(u8, e.value, "http://")) return fail(diag, e.line, where);
                const t = http.Target.parse(e.value) catch return fail(diag, e.line, where);
                // Over http the carrier is the stand-in, and its interface has no password and no encryption.
                if (!onThisMachine(t.host)) return fail(diag, e.line, "carrier has to be on this machine (127.0.0.1): over http the only carrier is the stand-in");
                cfg.carrier = e.value;
            } else if (eql(e.key, "state")) {
                if (e.value.len == 0) return fail(diag, e.line, "state is a folder");
                cfg.state_path = e.value;
            } else if (eql(e.key, "opening")) {
                return fail(diag, e.line, "the opening is fixed; there is no setting for it");
            } else if (eql(e.key, "guests")) {
                // no word here calls a number that is not listed without asking
                cfg.guests = std.meta.stringToEnum(Guests, e.value) orelse return fail(diag, e.line, "guests is ask or off: a guest is a number that is not listed, and the owner is asked every time; no setting calls one without asking");
            } else if (eql(e.key, "guests_per_day")) {
                if (guest_line == 0) guest_line = e.line;
                cfg.guests_per_day = count(e.value, 1, 10) orelse return fail(diag, e.line, "guests_per_day is the most guest calls in 24 hours: 1 to 10");
            } else if (eql(e.key, "guest_hours")) {
                if (guest_line == 0) guest_line = e.line;
                const what = "guest_hours is a time of day to a time of day, such as 08:00-20:00 (22:00-06:00 passes midnight)";
                const dash = std.mem.indexOfScalar(u8, e.value, '-') orelse return fail(diag, e.line, what);
                cfg.guest_from_min = rules.clockMinutes(std.mem.trim(u8, e.value[0..dash], " ")) orelse return fail(diag, e.line, what);
                cfg.guest_to_min = rules.clockMinutes(std.mem.trim(u8, e.value[dash + 1 ..], " ")) orelse return fail(diag, e.line, what);
                if (cfg.guest_from_min == cfg.guest_to_min or cfg.guest_from_min == 24 * 60) return fail(diag, e.line, what);
            } else if (eql(e.key, "guest_utc_offset")) {
                if (guest_line == 0) guest_line = e.line;
                const what = "guest_utc_offset is how far the clock for guest_hours is from UTC, such as +01:00 or -05:30 (at most 14 hours)";
                if (e.value.len != 6 or (e.value[0] != '+' and e.value[0] != '-')) return fail(diag, e.line, what);
                const m = rules.clockMinutes(e.value[1..]) orelse return fail(diag, e.line, what);
                if (m > 14 * 60) return fail(diag, e.line, what);
                cfg.guest_offset_min = if (e.value[0] == '-') -@as(i32, m) else m;
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[callmcp] has no key called {s}", .{e.key}));
            continue;
        }
        if (eql(e.section, "sip") and e.name.len == 0) {
            if (sip_line == 0) sip_line = e.line;
            const k = e.key;
            const v = e.value;
            if (eql(k, "server")) {
                if (!hostName(v)) return fail(diag, e.line, "server is the provider's host: a name such as sip.example.net, or an IPv4 address");
                cfg.sip.server = v;
            } else if (eql(k, "port")) {
                cfg.sip.port = @intCast(count(v, 1, 65535) orelse return fail(diag, e.line, "port is a number from 1 to 65535"));
            } else if (eql(k, "transport")) {
                if (!eql(v, "udp")) return fail(diag, e.line, "transport is udp: TCP and TLS are not built");
            } else if (eql(k, "user")) {
                if (!account(v)) return fail(diag, e.line, "user is the account's name at the provider: letters, digits and . _ - +");
                cfg.sip.user = v;
            } else if (eql(k, "secret")) {
                if (!envName(v)) return fail(diag, e.line, "secret: the name of an environment variable (A-Z, 0-9, _), never the password itself");
                cfg.sip.secret = v;
            } else if (eql(k, "caller_id")) {
                cfg.sip.caller_id = (try rules.number(a, v)) orelse return fail(diag, e.line, "caller_id is your number in international form: +386 1 000 01 99");
            } else if (eql(k, "ring_s")) {
                cfg.sip.ring_s = count(v, 5, 120) orelse return fail(diag, e.line, "ring_s is how long the other side may ring: 5 to 120 seconds");
            } else if (eql(k, "max_minutes")) {
                cfg.sip.max_minutes = count(v, 1, 60) orelse return fail(diag, e.line, "max_minutes is the longest a call may last: 1 to 60");
            } else if (eql(k, "trace")) {
                if (!fileName(v)) return fail(diag, e.line, "trace is the name of a file in the state folder, such as sip-trace.txt");
                cfg.sip.trace = v;
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[sip] has no key called {s}", .{k}));
            continue;
        }
        if (eql(e.section, "speech") and e.name.len == 0) {
            if (speech_line == 0) speech_line = e.line;
            const k = e.key;
            const v = e.value;
            if (eql(k, "tts") or eql(k, "stt")) {
                const where = "the address of a speech service: http://127.0.0.1:PORT on this machine, https:// anywhere else";
                if (!std.mem.startsWith(u8, v, "http://") and !std.mem.startsWith(u8, v, "https://")) return fail(diag, e.line, where);
                const t = http.Target.parse(v) catch return fail(diag, e.line, where);
                // it carries what is said in the call, and for a hosted service a key
                if (!t.https and !onThisMachine(t.host)) return fail(diag, e.line, "a speech service on another machine has to be reached over https: it is sent what is said in the call");
                if (eql(k, "tts")) cfg.speech.tts = v else cfg.speech.stt = v;
            } else if (eql(k, "tts_model") or eql(k, "tts_voice") or eql(k, "stt_model")) {
                if (!label(v)) return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} is the name the speech service has for it: one word of at most 100 bytes", .{k}));
                if (eql(k, "tts_model")) cfg.speech.tts_model = v else if (eql(k, "tts_voice")) cfg.speech.tts_voice = v else cfg.speech.stt_model = v;
            } else if (eql(k, "tts_key") or eql(k, "stt_key")) {
                if (!envName(v)) return fail(diag, e.line, try std.fmt.allocPrint(a, "{s}: the name of an environment variable (A-Z, 0-9, _), never the key itself", .{k}));
                if (eql(k, "tts_key")) cfg.speech.tts_key = v else cfg.speech.stt_key = v;
            } else if (eql(k, "language")) {
                if (v.len < 2 or v.len > 8 or !label(v)) return fail(diag, e.line, "language is a code such as en, given to speech-to-text");
                cfg.speech.language = v;
            } else if (eql(k, "level")) {
                cfg.speech.level = count(v, 50, 20000) orelse return fail(diag, e.line, "level is how loud counts as speech: 50 to 20000 (of 32767), 500 when not given");
            } else if (eql(k, "pause_ms")) {
                cfg.speech.pause_ms = count(v, 200, 5000) orelse return fail(diag, e.line, "pause_ms is how much quiet ends a turn: 200 to 5000");
            } else if (eql(k, "longest_s")) {
                cfg.speech.longest_s = count(v, 5, 120) orelse return fail(diag, e.line, "longest_s is the longest turn: 5 to 120 seconds");
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[speech] has no key called {s}", .{k}));
            continue;
        }
        if (eql(e.section, "answer") and e.name.len == 0) {
            if (answer_line == 0) answer_line = e.line;
            const k = e.key;
            const v = e.value;
            const x = &cfg.answer;
            if (eql(k, "on") or eql(k, "anonymous") or eql(k, "name") or eql(k, "notes") or eql(k, "agent")) {
                const yes = if (eql(v, "yes")) true else if (eql(v, "no")) false else return fail(diag, e.line, try std.fmt.allocPrint(a, "{s} is yes or no", .{k}));
                if (eql(k, "on")) x.on = yes else if (eql(k, "anonymous")) x.anonymous = yes else if (eql(k, "name")) x.name = yes else if (eql(k, "notes")) x.notes = yes else x.agent = yes;
            } else if (eql(k, "who")) {
                x.who = std.meta.stringToEnum(rules.Who, v) orelse return fail(diag, e.line, "who is everyone, contacts or not_blocked");
            } else if (eql(k, "hours")) {
                const what = "hours is a time of day to a time of day, such as 08:00-20:00 (22:00-06:00 passes midnight; 00:00-24:00 is the whole day)";
                const dash = std.mem.indexOfScalar(u8, v, '-') orelse return fail(diag, e.line, what);
                x.from_min = rules.clockMinutes(std.mem.trim(u8, v[0..dash], " ")) orelse return fail(diag, e.line, what);
                x.to_min = rules.clockMinutes(std.mem.trim(u8, v[dash + 1 ..], " ")) orelse return fail(diag, e.line, what);
                if (x.from_min == x.to_min or x.from_min == 24 * 60) return fail(diag, e.line, what);
            } else if (eql(k, "utc_offset")) {
                const what = "utc_offset is how far your clock is from UTC, such as +01:00 or -05:30 (at most 14 hours)";
                if (v.len != 6 or (v[0] != '+' and v[0] != '-')) return fail(diag, e.line, what);
                const m = rules.clockMinutes(v[1..]) orelse return fail(diag, e.line, what);
                if (m > 14 * 60) return fail(diag, e.line, what);
                x.offset_min = if (v[0] == '-') -@as(i32, m) else m;
            } else if (eql(k, "after_s")) {
                x.after_s = count(v, 0, 60) orelse return fail(diag, e.line, "after_s is how long it rings before callmcp answers: 0 to 60 seconds");
            } else if (eql(k, "agent_s")) {
                x.agent_s = count(v, 2, 30) orelse return fail(diag, e.line, "agent_s is how long the client has to take an answered call: 2 to 30 seconds");
            } else if (eql(k, "max_minutes")) {
                x.max_minutes = count(v, 1, 60) orelse return fail(diag, e.line, "max_minutes is the longest an answered call may last: 1 to 60");
            } else if (eql(k, "register_s")) {
                x.register_s = count(v, 60, 3600) orelse return fail(diag, e.line, "register_s is how long a registration is asked for: 60 to 3600 seconds");
            } else if (eql(k, "opening")) {
                return fail(diag, e.line, "the opening is fixed; there is no setting for it");
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[answer] has no key called {s}", .{k}));
            continue;
        }
        if (!eql(e.section, "contact")) return fail(diag, e.line, "sections are [callmcp], [sip], [speech], [answer] and [contact NAME]");
        if (!word(e.name)) return fail(diag, e.line, "a contact is named in lower-case letters, digits and _: [contact plumber]");
        const c = for (contacts.items) |*x| {
            if (eql(x.name, e.name)) break x;
        } else blk: {
            try contacts.append(a, .{ .name = e.name, .number = "" });
            try first_line.append(a, e.line);
            break :blk &contacts.items[contacts.items.len - 1];
        };
        if (eql(e.key, "number")) {
            c.number = (try rules.number(a, e.value)) orelse return fail(diag, e.line, "a number is written in international form: +386 1 000 01 01");
        } else if (eql(e.key, "us_consent")) {
            c.us_consent = if (eql(e.value, "yes")) true else if (eql(e.value, "no")) false else return fail(diag, e.line, "us_consent is yes or no");
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a contact has no key called {s}", .{e.key}));
    }
    for (contacts.items, first_line.items, 0..) |c, line, i| {
        if (c.number.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} has no number", .{c.name}));
        for (contacts.items[0..i]) |o| if (eql(o.number, c.number)) return fail(diag, line, try std.fmt.allocPrint(a, "{s} and {s} have the same number", .{ o.name, c.name }));
    }
    if (contacts.items.len == 0) return fail(diag, 0, "the file lists no contact");
    cfg.contacts = contacts.items;
    if (cfg.overSip()) {
        const x = cfg.sip;
        const missing: ?[]const u8 = if (x.server.len == 0) "server" else if (x.user.len == 0) "user" else if (x.secret.len == 0) "secret (the environment variable with the password)" else if (x.caller_id.len == 0) "caller_id (your number, shown to the person called)" else null;
        if (missing) |what| return fail(diag, if (sip_line > 0) sip_line else carrier_line, try std.fmt.allocPrint(a, "carrier = sip needs [sip] {s}", .{what}));
        const y = cfg.speech;
        const lacking: ?[]const u8 = if (y.tts.len == 0) "tts" else if (y.tts_model.len == 0) "tts_model" else if (y.tts_voice.len == 0) "tts_voice" else if (y.stt.len == 0) "stt" else if (y.stt_model.len == 0) "stt_model" else null;
        if (lacking) |what| return fail(diag, if (speech_line > 0) speech_line else carrier_line, try std.fmt.allocPrint(a, "carrier = sip needs [speech] {s}: a call is spoken and heard through two speech services", .{what}));
    } else if (sip_line > 0 or speech_line > 0) {
        return fail(diag, if (sip_line > 0) sip_line else speech_line, "[sip] and [speech] are read only with [callmcp] carrier = sip");
    } else if (answer_line > 0) {
        // the stand-in places no call and takes none
        return fail(diag, answer_line, "[answer] is read only with [callmcp] carrier = sip");
    }
    if (cfg.guests == .off and guest_line > 0) return fail(diag, guest_line, "guests_per_day, guest_hours and guest_utc_offset are read only with [callmcp] guests = ask");
    if (cfg.answer.on) {
        if (cfg.answer.anonymous and cfg.answer.who == .contacts) return fail(diag, answer_line, "anonymous = yes needs who = everyone or who = not_blocked: a caller with no number cannot be a contact");
        if (cfg.answer.name and cfg.owner.len == 0) return fail(diag, answer_line, "name = yes needs [callmcp] owner: the opening of an answered call says that name. Or write name = no");
    }
    return cfg;
}

pub fn onThisMachine(host: []const u8) bool {
    return eql(host, "127.0.0.1") or eql(host, "localhost") or eql(host, "::1");
}

/// A whole number from `least` to `most`.
fn count(v: []const u8, least: u32, most: u32) ?u32 {
    const n = std.fmt.parseInt(u32, v, 10) catch return null;
    return if (n >= least and n <= most) n else null;
}

/// The name of an environment variable, as mailmcp's `secret` is.
fn envName(v: []const u8) bool {
    if (v.len == 0 or v.len > 64 or std.ascii.isDigit(v[0])) return false;
    for (v) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn hostName(v: []const u8) bool {
    if (v.len == 0 or v.len > 253 or v[0] == '.' or v[0] == '-') return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    return true;
}

fn account(v: []const u8) bool {
    if (v.len == 0 or v.len > 64) return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '+')) return false;
    return true;
}

fn fileName(v: []const u8) bool {
    if (v.len == 0 or v.len > 64 or v[0] == '.') return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return !eql(v, "calls.log") and !eql(v, "blocked.txt") and !eql(v, "open.json") and !eql(v, "lock") and !eql(v, "sip.json");
}

/// A model, a voice, a language: what a service calls it.
fn label(v: []const u8) bool {
    if (v.len == 0 or v.len > 100) return false;
    for (v) |c| if (c <= ' ' or c >= 0x7f or c == '"' or c == '\\') return false;
    return true;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn fail(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

const testing = std.testing;

pub const example =
    \\[callmcp]
    \\owner = Example Owner
    \\callback = +386 1 000 01 99
    \\carrier = http://127.0.0.1:8377
    \\state = state
    \\
    \\[contact restaurant]
    \\number = +386 1 000 01 01
    \\
    \\[contact plumber]
    \\number = +44 7700 900123
    \\
    \\[contact cousin]
    \\number = +1 202 555 0143
    \\us_consent = yes
    \\
;

test "the_example_reads_as_three_contacts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), example, &d);
    try testing.expectEqualStrings("Example Owner", c.owner);
    try testing.expectEqualStrings("+38610000199", c.callback);
    try testing.expectEqualStrings("http://127.0.0.1:8377", c.carrier);
    try testing.expectEqualStrings("state", c.state_path);
    try testing.expectEqual(@as(usize, 3), c.contacts.len);
    try testing.expectEqualStrings("+38610000101", c.contact("restaurant").?.number);
    try testing.expect(!c.contact("plumber").?.us_consent);
    try testing.expect(c.contact("cousin").?.us_consent);
    try testing.expect(c.contact("+38610000101") == null);
}

test "a_file_may_leave_out_the_owner_and_still_be_read" {
    // the server then refuses to start any call (rule 1); `check` says so
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), "[contact restaurant]\nnumber = +38610000101\n", &d);
    try testing.expectEqualStrings("", c.owner);
    try testing.expectEqualStrings("", c.callback);
    try testing.expectEqualStrings("callmcp-state", c.state_path);
}

fn expectBad(body: []const u8, line: usize, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    try testing.expectError(error.BadConfig, parse(arena_state.allocator(), body, &d));
    if (line != d.line or std.mem.indexOf(u8, d.what, needle) == null) {
        std.debug.print("wanted line {d} \"{s}\", got line {d} \"{s}\"\n", .{ line, needle, d.line, d.what });
        return error.TestUnexpectedResult;
    }
}

test "rule_3_a_number_in_the_file_is_in_international_form" {
    try expectBad("[contact a]\nnumber = 010000101\n", 2, "international form");
    try expectBad("[contact a]\nnumber = 0038610000101\n", 2, "international form");
    try expectBad("[contact a]\nnumber = +386 1 000 01 01 ext 2\n", 2, "international form");
    try expectBad("[callmcp]\ncallback = 010000199\n", 2, "international form");
}

test "rule_10_no_setting_turns_the_asking_or_the_opening_off" {
    try expectBad("[contact a]\nnumber = +38610000101\nask = false\n", 3, "a person is asked before every call");
    try expectBad("[callmcp]\nask = false\n", 2, "a person is asked before every call");
    try expectBad("[callmcp]\nopening = Hi there\n", 2, "the opening is fixed");
    try expectBad("[callmcp]\nannounce = false\n", 2, "no key called announce");
    try expectBad("[contact a]\nnumber = +38610000101\nnotes = off\n", 3, "no key called notes");
}

test "a_wrong_file_says_where_and_why" {
    try expectBad("", 0, "lists no contact");
    try expectBad("[contact Mum]\nnumber = +38610000101\n", 2, "lower-case");
    try expectBad("[contact a]\nus_consent = yes\n", 2, "a has no number");
    try expectBad("[contact a]\nnumber = +38610000101\n[contact b]\nnumber = +386 1 000 01 01\n", 4, "same number");
    try expectBad("[contact a]\nnumber = +38610000101\nus_consent = perhaps\n", 3, "yes or no");
    try expectBad("[callmcp]\ncarrier = 127.0.0.1\n", 2, "http://127.0.0.1");
    try expectBad("[callmcp]\ncarrier = http://calls.example.com\n", 2, "this machine");
    try expectBad("[callmcp]\ncarrier = https://127.0.0.1:8377\n", 2, "http://127.0.0.1");
    try expectBad("[callmcp]\nowner = \n", 2, "owner is the name");
    try expectBad("[callmcp]\npassword = x\n", 2, "no key called password");
    try expectBad("[people]\nx = y\n", 2, "sections are");
    try expectBad("[callmcp]\nno equals\n", 2, "not a section or key = value");
}

pub const sip_example =
    \\[callmcp]
    \\owner = Example Owner
    \\callback = +386 1 000 01 99
    \\carrier = sip
    \\
    \\[sip]
    \\server = sip.example.net
    \\user = 1000042
    \\secret = CALLMCP_SIP_SECRET
    \\caller_id = +386 1 000 01 99
    \\
    \\[speech]
    \\tts = http://127.0.0.1:8880
    \\tts_model = model-a
    \\tts_voice = voice-b
    \\stt = https://speech.example.com/v1
    \\stt_model = model-c
    \\stt_key = STT_KEY
    \\
    \\[contact restaurant]
    \\number = +386 1 000 01 01
    \\
;

test "a_file_for_sip_names_the_trunk_and_the_two_speech_services" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), sip_example, &d);
    try testing.expect(c.overSip());
    try testing.expectEqualStrings("sip.example.net", c.sip.server);
    try testing.expectEqual(@as(u16, 5060), c.sip.port);
    try testing.expectEqualStrings("1000042", c.sip.user);
    try testing.expectEqualStrings("CALLMCP_SIP_SECRET", c.sip.secret);
    try testing.expectEqualStrings("+38610000199", c.sip.caller_id);
    try testing.expectEqual(@as(u32, 45), c.sip.ring_s);
    try testing.expectEqual(@as(u32, 10), c.sip.max_minutes);
    try testing.expectEqualStrings("", c.sip.trace);
    try testing.expectEqualStrings("http://127.0.0.1:8880", c.speech.tts);
    try testing.expectEqualStrings("https://speech.example.com/v1", c.speech.stt);
    try testing.expectEqualStrings("", c.speech.tts_key);
    try testing.expectEqualStrings("STT_KEY", c.speech.stt_key);
    try testing.expectEqual(@as(u32, 500), c.speech.level);
    try testing.expectEqual(@as(u32, 700), c.speech.pause_ms);
    try testing.expectEqual(@as(u32, 30), c.speech.longest_s);
    // the stand-in's file is not one for sip
    const plain = try parse(arena_state.allocator(), example, &d);
    try testing.expect(!plain.overSip());
}

fn withSip(comptime more: []const u8) []const u8 {
    return "[callmcp]\ncarrier = sip\n[contact a]\nnumber = +38610000101\n" ++ more;
}

test "a_secret_is_named_never_written" {
    try expectBad(withSip("[sip]\nsecret = hunter2\n"), 6, "never the password itself");
    try expectBad(withSip("[sip]\nsecret = s3cr3t-Pa55\n"), 6, "never the password itself");
    try expectBad(withSip("[sip]\npassword = x\n"), 6, "[sip] has no key called password");
    try expectBad(withSip("[speech]\ntts_key = sk-abc123\n"), 6, "never the key itself");
    try expectBad(withSip("[speech]\nstt_key = sk-abc123\n"), 6, "never the key itself");
}

test "speech_on_another_machine_goes_over_https" {
    try expectBad(withSip("[speech]\ntts = http://speech.example.com\n"), 6, "has to be reached over https");
    try expectBad(withSip("[speech]\nstt = http://192.0.2.7:9000\n"), 6, "has to be reached over https");
    try expectBad(withSip("[speech]\ntts = speech.example.com\n"), 6, "the address of a speech service");
    try expectBad(withSip("[speech]\ntts = ftp://127.0.0.1\n"), 6, "the address of a speech service");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const body = "[callmcp]\ncarrier = sip\n[sip]\nserver = 192.0.2.1\nuser = u\nsecret = S\ncaller_id = +38610000199\n[speech]\ntts = http://localhost:8880\ntts_model = m\ntts_voice = v\nstt = https://speech.example.com\nstt_model = m\n[contact a]\nnumber = +38610000101\n";
    _ = try parse(arena_state.allocator(), body, &d);
}

test "the_existing_carrier_stays_on_this_machine" {
    // sip is the one word that is not an address; nothing else gets past
    try expectBad("[callmcp]\ncarrier = sips\n", 2, "http://127.0.0.1");
    try expectBad("[callmcp]\ncarrier = sip:sip.example.net\n", 2, "http://127.0.0.1");
    try expectBad("[callmcp]\ncarrier = http://sip.example.net:5060\n", 2, "this machine");
    try expectBad("[callmcp]\ncarrier = http://127.0.0.1.example.com\n", 2, "this machine");
}

test "a_file_for_sip_that_lacks_something_says_what" {
    try expectBad(withSip(""), 2, "carrier = sip needs [sip] server");
    try expectBad(withSip("[sip]\nserver = sip.example.net\n"), 6, "needs [sip] user");
    try expectBad(withSip("[sip]\nserver = sip.example.net\nuser = u\n"), 6, "needs [sip] secret");
    try expectBad(withSip("[sip]\nserver = sip.example.net\nuser = u\nsecret = S\n"), 6, "needs [sip] caller_id");
    const sip = "[sip]\nserver = sip.example.net\nuser = u\nsecret = S\ncaller_id = +38610000199\n";
    try expectBad(withSip(sip), 2, "needs [speech] tts");
    try expectBad(withSip(sip ++ "[speech]\ntts = http://127.0.0.1:1\n"), 11, "needs [speech] tts_model");
    try expectBad(withSip(sip ++ "[speech]\ntts = http://127.0.0.1:1\ntts_model = m\ntts_voice = v\n"), 11, "needs [speech] stt");
    try expectBad(withSip("[sip]\nserver = sip.example.net:5060\n"), 6, "server is the provider's host");
    try expectBad(withSip("[sip]\nserver = sip example\n"), 6, "server is the provider's host");
    try expectBad(withSip("[sip]\ntransport = tls\n"), 6, "TCP and TLS are not built");
    try expectBad(withSip("[sip]\nport = 0\n"), 6, "1 to 65535");
    try expectBad(withSip("[sip]\nuser = a b\n"), 6, "user is the account");
    try expectBad(withSip("[sip]\nuser = a\"b\n"), 6, "user is the account");
    try expectBad(withSip("[sip]\ncaller_id = 010000199\n"), 6, "international form");
    try expectBad(withSip("[sip]\nring_s = 600\n"), 6, "5 to 120");
    try expectBad(withSip("[sip]\nmax_minutes = 0\n"), 6, "1 to 60");
    try expectBad(withSip("[sip]\ntrace = ../trace.txt\n"), 6, "a file in the state folder");
    try expectBad(withSip("[sip]\ntrace = calls.log\n"), 6, "a file in the state folder");
    try expectBad(withSip("[speech]\npause_ms = 10\n"), 6, "200 to 5000");
    try expectBad(withSip("[speech]\nlevel = loud\n"), 6, "50 to 20000");
    try expectBad(withSip("[speech]\nlongest_s = 1\n"), 6, "5 to 120");
    try expectBad(withSip("[speech]\ntts_voice = a voice\n"), 6, "one word");
    try expectBad(withSip("[speech]\nopening = Hi\n"), 6, "[speech] has no key called opening");
    // and without carrier = sip the two sections are a mistake, not ignored
    try expectBad("[contact a]\nnumber = +38610000101\n[sip]\nserver = sip.example.net\n", 4, "read only with [callmcp] carrier = sip");
    try expectBad("[callmcp]\ncarrier = http://127.0.0.1:1\n[contact a]\nnumber = +38610000101\n[speech]\ntts = http://127.0.0.1:2\n", 6, "read only with [callmcp] carrier = sip");
}

// ---- [answer]: calls coming in ----

fn withAnswer(comptime more: []const u8) []const u8 {
    return sip_example ++ "[answer]\n" ++ more;
}

test "answering_is_off_unless_the_file_turns_it_on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    try testing.expect(!(try parse(a, sip_example, &d)).answer.on);
    try testing.expect(!(try parse(a, example, &d)).answer.on);
    try testing.expect(!(try parse(a, withAnswer("on = no\nwho = everyone\n"), &d)).answer.on);
    // on, with nothing else said: the careful defaults
    const c = (try parse(a, withAnswer("on = yes\n"), &d)).answer;
    try testing.expect(c.on);
    try testing.expectEqual(rules.Who.contacts, c.who);
    try testing.expectEqual(@as(u16, 0), c.from_min);
    try testing.expectEqual(@as(u16, 1440), c.to_min);
    try testing.expectEqual(@as(i32, 0), c.offset_min);
    try testing.expectEqual(@as(u32, 15), c.after_s);
    try testing.expect(!c.anonymous);
    try testing.expect(c.name);
    try testing.expect(c.notes);
    try testing.expect(!c.agent);
    try testing.expectEqual(@as(u32, 4), c.agent_s);
    try testing.expectEqual(@as(u32, 5), c.max_minutes);
    try testing.expectEqual(@as(u32, 300), c.register_s);
    // every key
    const all = (try parse(a, withAnswer("on = yes\nwho = not_blocked\nhours = 22:00-06:30\nutc_offset = -05:30\nafter_s = 0\nanonymous = yes\nname = no\nnotes = no\nagent = yes\nagent_s = 8\nmax_minutes = 2\nregister_s = 120\n"), &d)).answer;
    try testing.expectEqual(rules.Who.not_blocked, all.who);
    try testing.expectEqual(@as(u16, 1320), all.from_min);
    try testing.expectEqual(@as(u16, 390), all.to_min);
    try testing.expectEqual(@as(i32, -330), all.offset_min);
    try testing.expectEqual(@as(u32, 0), all.after_s);
    try testing.expect(all.anonymous and !all.name and !all.notes and all.agent);
    try testing.expectEqual(@as(u32, 8), all.agent_s);
    try testing.expectEqual(@as(u32, 2), all.max_minutes);
    try testing.expectEqual(@as(u32, 120), all.register_s);
    try testing.expectEqual(@as(i32, 60), (try parse(a, withAnswer("on = yes\nutc_offset = +01:00\n"), &d)).answer.offset_min);
}

test "a_wrong_answer_section_says_where_and_why" {
    // sip_example has 21 lines; [answer] is line 22
    try expectBad(withAnswer("on = perhaps\n"), 23, "on is yes or no");
    try expectBad(withAnswer("on = yes\nwho = friends\n"), 24, "who is everyone, contacts or not_blocked");
    try expectBad(withAnswer("on = yes\nhours = 8-20\n"), 24, "hours is a time of day to a time of day");
    try expectBad(withAnswer("on = yes\nhours = 08:00-08:00\n"), 24, "hours is a time of day to a time of day");
    try expectBad(withAnswer("on = yes\nhours = 08:00-25:00\n"), 24, "hours is a time of day to a time of day");
    try expectBad(withAnswer("on = yes\nutc_offset = 1\n"), 24, "utc_offset is");
    try expectBad(withAnswer("on = yes\nutc_offset = +15:00\n"), 24, "utc_offset is");
    try expectBad(withAnswer("on = yes\nafter_s = 600\n"), 24, "0 to 60");
    try expectBad(withAnswer("on = yes\nagent_s = 0\n"), 24, "2 to 30");
    try expectBad(withAnswer("on = yes\nmax_minutes = 0\n"), 24, "1 to 60");
    try expectBad(withAnswer("on = yes\nregister_s = 5\n"), 24, "60 to 3600");
    try expectBad(withAnswer("on = yes\nanonymous = maybe\n"), 24, "anonymous is yes or no");
    try expectBad(withAnswer("on = yes\nopening = Hi\n"), 24, "the opening is fixed");
    try expectBad(withAnswer("on = yes\ngreeting = Hi\n"), 24, "[answer] has no key called greeting");
    // a caller with no number cannot be a contact
    try expectBad(withAnswer("on = yes\nanonymous = yes\n"), 23, "anonymous = yes needs who = everyone or who = not_blocked");
    // the opening needs a name to say, or name = no
    try expectBad("[callmcp]\ncarrier = sip\n[sip]\nserver = sip.example.net\nuser = u\nsecret = S\ncaller_id = +38610000199\n[speech]\ntts = http://127.0.0.1:1\ntts_model = m\ntts_voice = v\nstt = http://127.0.0.1:1\nstt_model = m\n[contact a]\nnumber = +38610000101\n[answer]\non = yes\n", 17, "name = yes needs [callmcp] owner");
    // only over SIP: the stand-in takes no calls
    try expectBad(example ++ "[answer]\non = yes\n", 17, "[answer] is read only with [callmcp] carrier = sip");
}

// ---- guests: numbers that are not listed ----

test "guests_are_off_unless_the_file_says_ask_and_no_word_calls_one_unasked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const plain = try parse(a, example, &d);
    try testing.expectEqual(Guests.off, plain.guests);
    try testing.expectEqual(Guests.off, (try parse(a, sip_example, &d)).guests);
    try testing.expectEqual(Guests.off, (try parse(a, "[callmcp]\nguests = off\n[contact a]\nnumber = +38610000101\n", &d)).guests);
    // on, with nothing else said
    const on = try parse(a, "[callmcp]\nguests = ask\n[contact a]\nnumber = +38610000101\n", &d);
    try testing.expectEqual(Guests.ask, on.guests);
    try testing.expectEqual(@as(u32, 3), on.guests_per_day);
    try testing.expect(!on.guestHours());
    try testing.expect(on.listed("+38610000101"));
    try testing.expect(!on.listed("+38610000777"));
    // every key
    const all = try parse(a, "[callmcp]\nguests = ask\nguests_per_day = 2\nguest_hours = 08:00-20:00\nguest_utc_offset = -05:30\n[contact a]\nnumber = +38610000101\n", &d);
    try testing.expectEqual(@as(u32, 2), all.guests_per_day);
    try testing.expect(all.guestHours());
    try testing.expectEqual(@as(u16, 480), all.guest_from_min);
    try testing.expectEqual(@as(u16, 1200), all.guest_to_min);
    try testing.expectEqual(@as(i32, -330), all.guest_offset_min);
    // asking cannot be turned off, by any word
    try expectBad("[callmcp]\nguests = yes\n", 2, "guests is ask or off");
    try expectBad("[callmcp]\nguests = allow\n", 2, "no setting calls one without asking");
    try expectBad("[callmcp]\nguests = auto\n", 2, "guests is ask or off");
    try expectBad("[callmcp]\nguests = \n", 2, "guests is ask or off");
    try expectBad("[callmcp]\nguests = ask\nask = false\n", 3, "a person is asked before every call");
    try expectBad("[callmcp]\nguests = ask\nguests_per_day = 0\n", 3, "1 to 10");
    try expectBad("[callmcp]\nguests = ask\nguests_per_day = 50\n", 3, "1 to 10");
    try expectBad("[callmcp]\nguests = ask\nguest_hours = 8-20\n", 3, "guest_hours is a time of day");
    try expectBad("[callmcp]\nguests = ask\nguest_hours = 08:00-08:00\n", 3, "guest_hours is a time of day");
    try expectBad("[callmcp]\nguests = ask\nguest_utc_offset = 1\n", 3, "guest_utc_offset is");
    // a guest setting without guests is a mistake, not ignored
    try expectBad("[callmcp]\nguests_per_day = 2\n[contact a]\nnumber = +38610000101\n", 2, "read only with [callmcp] guests = ask");
    try expectBad("[callmcp]\nguests = off\nguest_hours = 08:00-20:00\n[contact a]\nnumber = +38610000101\n", 3, "read only with [callmcp] guests = ask");
    // a guest is not a section
    try expectBad("[guest plumber]\nnumber = +38610000777\n", 2, "sections are");
}
