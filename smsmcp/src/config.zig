//! The contact file: who the agent may text and read, and how much.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ini = @import("ini.zig");
const text = @import("text.zig");

pub const Contact = struct {
    name: []const u8,
    number: []const u8,
    /// A person is asked before every text to this contact.
    ask: bool = true,
    /// Login codes this contact sends are shown, not hidden.
    show_codes: bool = false,
    max_per_hour: u32 = 6,
    /// Sent as an iMessage, not a text message (Messages on a Mac only).
    imessage: bool = false,
    /// Reached on Signal, through signal-cli, and read there only.
    signal: bool = false,
    /// Messages from a chat with a disappearing-message timer are shown.
    show_disappearing: bool = false,
};

/// Where signal-cli's daemon is, on this machine: a port on 127.0.0.1 or
/// a socket file.
pub const SignalAt = struct {
    port: u16 = 0,
    socket: []const u8 = "",
    /// The account, for a daemon that serves several; empty otherwise.
    account: []const u8 = "",
};

/// Whether a number that is not a listed contact may be texted: never,
/// or after the owner was asked, with the number and the text shown.
pub const Guests = enum { off, ask };

pub const Config = struct {
    gateway: []const u8 = "",
    /// The phone is this Mac's Messages app.
    messages: bool = false,
    /// Never empty in a file that was read: the limits are counted from it.
    log_path: []const u8 = "",
    max_per_day: u32 = 20,
    contacts: []Contact = &.{},
    /// The contact that is the owner's own phone ([owner]): what it texts
    /// and confirms is passed on as the owner's word.
    owner: ?usize = null,
    /// How many of the owner's texts are answered with a code an hour.
    owner_per_hour: u32 = 6,
    /// signal-cli's daemon, when the file has [signal].
    signal: ?SignalAt = null,
    /// Guests: numbers that are not listed, texted once-off.
    guests: Guests = .off,
    /// The most guest texts in 24 hours.
    guests_per_day: u32 = 3,
    /// For how long after a guest text that number's replies are read.
    guest_reply_hours: u32 = 48,
    /// A file of numbers that are never texted as guests; "" for none.
    /// smsmcp only reads it.
    blocked_path: []const u8 = "",
    pub fn contact(c: *const Config, name: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    /// Whose text message this is. A contact on Signal is not read here:
    /// a text message's sender can be faked.
    pub fn from(c: *const Config, sender: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (!x.signal and text.sameNumber(x.number, sender)) return x;
        return null;
    }

    /// Whose Signal message this is: the whole number as signal-cli
    /// reports it, or nobody's.
    pub fn fromSignal(c: *const Config, sender: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (x.signal and std.mem.eql(u8, x.number, sender)) return x;
        return null;
    }

    /// Whether any contact is reached by text message. A guest always is.
    pub fn needsPhone(c: *const Config) bool {
        if (c.guests == .ask) return true;
        for (c.contacts) |x| if (!x.signal) return true;
        return false;
    }

    /// Whether a number is a listed contact's, on either line.
    pub fn listed(c: *const Config, number: []const u8) bool {
        for (c.contacts) |x| if (std.mem.eql(u8, x.number, number)) return true;
        return false;
    }

    pub fn index(c: *const Config, x: *const Contact) usize {
        return (@intFromPtr(x) - @intFromPtr(c.contacts.ptr)) / @sizeOf(Contact);
    }
};

pub const Diag = struct { line: usize = 0, what: []const u8 = "" };

pub fn load(a: Allocator, io: Io, path: []const u8, diag: *Diag) !Config {
    const body = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |e| {
        diag.* = .{ .what = try std.fmt.allocPrint(a, "can't read {s}: {s}", .{ path, @errorName(e) }) };
        return error.BadConfig;
    };
    var c = try parse(a, body, diag);
    if (c.log_path.len > 0 and !std.fs.path.isAbsolute(c.log_path))
        c.log_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.log_path });
    if (c.blocked_path.len > 0 and !std.fs.path.isAbsolute(c.blocked_path))
        c.blocked_path = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", c.blocked_path });
    return c;
}

pub fn parse(a: Allocator, body: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, body, &bad) catch return fail(diag, bad, "not a section or key = value");
    var cfg: Config = .{};
    var contacts: std.ArrayList(Contact) = .empty;
    var first_line: std.ArrayList(usize) = .empty;
    var disappearing_line: std.ArrayList(usize) = .empty;
    var signal_line: usize = 0;
    var guests_line: usize = 0;
    var guest_key_line: usize = 0;
    for (entries) |e| {
        if (eql(e.section, "signal") and e.name.len == 0) {
            if (signal_line == 0) signal_line = e.line;
            if (cfg.signal == null) cfg.signal = .{};
            const sg = &cfg.signal.?;
            if (eql(e.key, "daemon")) {
                sg.port = thisMachine(e.value) orelse return fail(diag, e.line, "daemon is signal-cli's daemon on this machine, written 127.0.0.1:PORT; no other host is taken");
            } else if (eql(e.key, "socket")) {
                if (e.value.len < 2 or e.value[0] != '/' or e.value.len > 100) return fail(diag, e.line, "socket is the daemon's socket file, by its whole path: /run/user/1000/signal-cli/socket");
                sg.socket = e.value;
            } else if (eql(e.key, "account")) {
                sg.account = (try text.number(a, e.value)) orelse return fail(diag, e.line, "account is your Signal number with its country code: +48 600 100 200");
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[signal] has no key called {s}", .{e.key}));
            if (sg.port != 0 and sg.socket.len > 0) return fail(diag, e.line, "[signal] has daemon and socket: one of the two");
            continue;
        }
        if (eql(e.section, "smsmcp") and e.name.len == 0) {
            if (eql(e.key, "gateway")) {
                if (!std.mem.startsWith(u8, e.value, "http://") and !std.mem.startsWith(u8, e.value, "https://")) return fail(diag, e.line, "gateway is the phone's address, such as http://192.168.1.50:8080");
                cfg.gateway = e.value;
            } else if (eql(e.key, "phone")) {
                cfg.messages = if (eql(e.value, "messages")) true else if (eql(e.value, "gateway")) false else return fail(diag, e.line, "phone is gateway (an Android phone's app) or messages (this Mac's Messages app)");
            } else if (eql(e.key, "log")) {
                cfg.log_path = e.value;
            } else if (eql(e.key, "max_per_day")) {
                cfg.max_per_day = count(e.value, 1000) orelse return fail(diag, e.line, "max_per_day is a number from 1 to 1000");
            } else if (eql(e.key, "guests")) {
                // no word here texts a number that is not listed without asking
                cfg.guests = std.meta.stringToEnum(Guests, e.value) orelse return fail(diag, e.line, "guests is ask or off: a guest is a number that is not listed, and the owner is asked every time; no setting texts one without asking");
                guests_line = e.line;
            } else if (eql(e.key, "guests_per_day")) {
                if (guest_key_line == 0) guest_key_line = e.line;
                cfg.guests_per_day = count(e.value, 10) orelse return fail(diag, e.line, "guests_per_day is the most guest texts in 24 hours: 1 to 10");
            } else if (eql(e.key, "guest_reply_hours")) {
                if (guest_key_line == 0) guest_key_line = e.line;
                cfg.guest_reply_hours = count(e.value, 168) orelse return fail(diag, e.line, "guest_reply_hours is how long a guest's replies are read after a text to them: 1 to 168");
            } else if (eql(e.key, "blocked")) {
                if (guest_key_line == 0) guest_key_line = e.line;
                if (e.value.len == 0) return fail(diag, e.line, "blocked is a file of numbers that are never texted as guests, one a line");
                cfg.blocked_path = e.value;
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[smsmcp] has no key called {s}", .{e.key}));
            continue;
        }
        const is_owner = eql(e.section, "owner") and e.name.len == 0;
        if (!is_owner and !eql(e.section, "contact")) return fail(diag, e.line, "sections are [smsmcp], [signal], [owner] and [contact NAME]");
        if (!is_owner and eql(e.name, "owner")) return fail(diag, e.line, "the owner's own phone is the section [owner], not a contact");
        if (!is_owner and !word(e.name)) return fail(diag, e.line, "a contact is named in lower-case letters, digits and _: [contact mum]");
        const cname: []const u8 = if (is_owner) "owner" else e.name;
        if (is_owner and eql(e.key, "commands_per_hour")) {
            cfg.owner_per_hour = count(e.value, 60) orelse return fail(diag, e.line, "commands_per_hour is a number from 1 to 60");
            continue;
        }
        if (is_owner and !eql(e.key, "number") and !eql(e.key, "max_per_hour")) return fail(diag, e.line, try std.fmt.allocPrint(a, "[owner] has number, max_per_hour and commands_per_hour, not {s}", .{e.key}));
        const c = for (contacts.items) |*x| {
            if (eql(x.name, cname)) break x;
        } else blk: {
            // the owner's own phone is texted without asking: it is them
            try contacts.append(a, .{ .name = cname, .number = "", .ask = !is_owner });
            try first_line.append(a, e.line);
            try disappearing_line.append(a, 0);
            break :blk &contacts.items[contacts.items.len - 1];
        };
        if (eql(e.key, "number")) {
            c.number = (try text.number(a, e.value)) orelse return fail(diag, e.line, "a number is written with its country code: +48 600 100 200");
        } else if (eql(e.key, "ask")) {
            c.ask = yes(e.value) orelse return fail(diag, e.line, "ask is true or false");
        } else if (eql(e.key, "codes")) {
            c.show_codes = if (eql(e.value, "show")) true else if (eql(e.value, "hide")) false else return fail(diag, e.line, "codes is show or hide");
        } else if (eql(e.key, "via")) {
            if (!eql(e.value, "imessage") and !eql(e.value, "sms") and !eql(e.value, "signal")) return fail(diag, e.line, "via is sms or imessage, or signal");
            c.imessage = eql(e.value, "imessage");
            c.signal = eql(e.value, "signal");
        } else if (eql(e.key, "disappearing")) {
            c.show_disappearing = if (eql(e.value, "show")) true else if (eql(e.value, "hide")) false else return fail(diag, e.line, "disappearing is show or hide");
            disappearing_line.items[@divExact(@intFromPtr(c) - @intFromPtr(contacts.items.ptr), @sizeOf(Contact))] = e.line;
        } else if (eql(e.key, "max_per_hour")) {
            c.max_per_hour = count(e.value, 60) orelse return fail(diag, e.line, "max_per_hour is a number from 1 to 60");
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a contact has no key called {s}", .{e.key}));
    }
    for (contacts.items, first_line.items, 0..) |c, line, i| {
        if (c.number.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} has no number", .{c.name}));
        // the same person may be listed once for each channel
        for (contacts.items[0..i]) |o| if (eql(o.number, c.number) and o.signal == c.signal) return fail(diag, line, try std.fmt.allocPrint(a, "{s} and {s} have the same number", .{ o.name, c.name }));
    }
    if (contacts.items.len == 0) return fail(diag, 0, "the file lists no contact");
    if (cfg.guests == .off and guest_key_line > 0) return fail(diag, guest_key_line, "guests_per_day, guest_reply_hours and blocked are read only with [smsmcp] guests = ask");
    // the caps and the time replies are read for are counted from the log
    if (cfg.guests == .ask and cfg.log_path.len == 0) return fail(diag, guests_line, "guests = ask needs [smsmcp] log: how many guests were texted, and when, is read from it after a restart");
    if (cfg.signal) |sg| {
        if (sg.port == 0 and sg.socket.len == 0) return fail(diag, signal_line, "[signal] needs daemon = 127.0.0.1:PORT or socket = PATH: where signal-cli's daemon is, on this machine");
    }
    for (contacts.items, first_line.items, disappearing_line.items) |c, line, dline| {
        if (c.signal and cfg.signal == null) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is via = signal, which needs a [signal] section", .{c.name}));
        if (dline != 0 and !c.signal) return fail(diag, line, "disappearing is for a contact with via = signal");
    }
    if (!cfg.messages) for (contacts.items, first_line.items) |c, line| {
        if (c.imessage) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is via = imessage, which needs phone = messages", .{c.name}));
    };
    // through Messages the phone's number is the owner's own: a text from it would be the owner texting themselves
    if (cfg.messages) for (contacts.items, first_line.items) |c, line| {
        if (eql(c.name, "owner")) return fail(diag, line, "[owner] is not offered with phone = messages: this Mac's Messages app sends from your own number, so you would be texting yourself. It is for an Android phone you keep as the agent's");
    };
    // what was sent is read back from the log at every start
    if (cfg.log_path.len == 0) return fail(diag, 0, "the file needs [smsmcp] log = FILE: the limits are counted from it, so that a restart does not reset them");
    cfg.contacts = contacts.items;
    for (contacts.items, 0..) |c, i| {
        if (eql(c.name, "owner")) cfg.owner = i;
    }
    return cfg;
}

fn fail(diag: *Diag, line: usize, what: []const u8) error{BadConfig} {
    diag.* = .{ .line = line, .what = what };
    return error.BadConfig;
}

/// The port of "127.0.0.1:PORT"; null for anything else, another
/// spelling of this machine included.
fn thisMachine(s: []const u8) ?u16 {
    const host = "127.0.0.1:";
    if (!std.mem.startsWith(u8, s, host)) return null;
    const digits = s[host.len..];
    if (digits.len == 0 or digits.len > 5) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    const port = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (port == 0) null else port;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn yes(s: []const u8) ?bool {
    if (eql(s, "true") or eql(s, "yes")) return true;
    if (eql(s, "false") or eql(s, "no")) return false;
    return null;
}

fn count(s: []const u8, max: u32) ?u32 {
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v >= 1 and v <= max) v else null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const testing = std.testing;

pub const example =
    \\[contact mum]
    \\number = +48 600 100 200
    \\
    \\[contact plumber]
    \\number = +48 601 222 333
    \\ask = false
    \\max_per_hour = 2
    \\
    \\[contact bank]
    \\number = +48 22 555 00 11
    \\codes = show
    \\
    \\[smsmcp]
    \\gateway = http://192.168.1.50:8080
    \\log = sms.log
    \\max_per_day = 4
    \\
;

test "the_example_reads_as_three_contacts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), example, &d);
    try testing.expectEqual(@as(usize, 3), c.contacts.len);
    try testing.expectEqualStrings("+48600100200", c.contact("mum").?.number);
    try testing.expect(c.contact("mum").?.ask);
    try testing.expect(!c.contact("plumber").?.ask);
    try testing.expectEqual(@as(u32, 2), c.contact("plumber").?.max_per_hour);
    try testing.expect(c.contact("bank").?.show_codes);
    try testing.expectEqual(@as(u32, 4), c.max_per_day);
    try testing.expectEqualStrings("plumber", c.from("601 222 333").?.name);
    try testing.expect(c.from("+48999000111") == null);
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

test "a_wrong_file_says_where_and_why" {
    try expectBad("", 0, "lists no contact");
    try expectBad("[contact mum]\nnumber = 600100200\n", 2, "country code");
    try expectBad("[contact Mum]\nnumber = +48600100200\n", 2, "lower-case");
    try expectBad("[contact mum]\nask = false\n", 2, "mum has no number");
    try expectBad("[contact a]\nnumber = +48600100200\n[contact b]\nnumber = +48 600 100 200\n", 4, "same number");
    try expectBad("[contact a]\nnumber = +48600100200\nask = perhaps\n", 3, "true or false");
    try expectBad("[contact a]\nnumber = +48600100200\ncodes = yes\n", 3, "show or hide");
    try expectBad("[contact a]\nnumber = +48600100200\nmax_per_hour = 100\n", 3, "1 to 60");
    try expectBad("[smsmcp]\ngateway = 192.168.1.50\n", 2, "the phone's address");
    try expectBad("[smsmcp]\npassword = x\n", 2, "no key called password");
    try expectBad("[people]\nx = y\n", 2, "sections are");
    try expectBad("[contact owner]\nnumber = +48600100200\n", 2, "the section [owner]");
    try expectBad("[owner]\nnumber = +48600100200\nask = true\n", 3, "[owner] has number");
    try expectBad("[owner]\ncommands_per_hour = 0\n", 2, "1 to 60");
    try expectBad("[owner]\nnumber = +48600100200\n[contact a]\nnumber = +48600100200\n", 4, "same number");
    try expectBad("[smsmcp]\nphone = iphone\n", 2, "gateway (an Android");
    try expectBad("[contact a]\nnumber = +48600100200\nvia = imessage\n", 2, "needs phone = messages");
    try expectBad("[contact a]\nnumber = +48600100200\nvia = mms\n", 3, "sms or imessage");
}

test "the_owners_own_phone_is_a_contact_that_is_not_asked_about" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), "[smsmcp]\nlog = sms.log\n[contact mum]\nnumber = +48600100200\n[owner]\nnumber = +386 40 123 456\ncommands_per_hour = 3\n", &d);
    try testing.expectEqual(@as(?usize, 1), c.owner);
    try testing.expect(!c.contacts[1].ask);
    try testing.expectEqualStrings("owner", c.contacts[1].name);
    try testing.expectEqual(@as(u32, 3), c.owner_per_hour);
    try testing.expectEqual(@as(?usize, null), (try parse(arena_state.allocator(), example, &d)).owner);
}

test "the_owners_own_phone_is_refused_when_the_phone_is_this_macs_messages" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const people = "[contact mum]\nnumber = +48600100200\n[owner]\nnumber = +386 40 123 456\n";
    try expectBad("[smsmcp]\nphone = messages\nlog = sms.log\n" ++ people, 7, "[owner] is not offered with phone = messages");
    // the order in the file does not matter
    try expectBad("[owner]\nnumber = +386 40 123 456\n[contact mum]\nnumber = +48600100200\n[smsmcp]\nlog = sms.log\nphone = messages\n", 2, "you would be texting yourself");
    // with an Android phone it is read
    const c = try parse(arena_state.allocator(), "[smsmcp]\ngateway = http://192.168.1.50:8080\nlog = sms.log\n" ++ people, &d);
    try testing.expectEqual(@as(?usize, 1), c.owner);
    // and Messages without [owner] is read
    try testing.expect((try parse(arena_state.allocator(), "[smsmcp]\nphone = messages\nlog = sms.log\n[contact mum]\nnumber = +48600100200\n", &d)).messages);
}

test "a_file_without_a_log_is_refused_the_limits_are_counted_from_it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const mum = "[contact mum]\nnumber = +48600100200\n";
    try expectBad(mum, 0, "the file needs [smsmcp] log = FILE");
    try expectBad("[smsmcp]\ngateway = http://192.168.1.50:8080\nmax_per_day = 4\n" ++ mum, 0, "a restart does not reset them");
    try expectBad("[smsmcp]\nlog =\n" ++ mum, 0, "the file needs [smsmcp] log = FILE");
    try testing.expectEqualStrings("sms.log", (try parse(arena_state.allocator(), "[smsmcp]\nlog = sms.log\n" ++ mum, &d)).log_path);
}

const signal_example =
    \\[smsmcp]
    \\log = sms.log
    \\
    \\[signal]
    \\daemon = 127.0.0.1:7583
    \\account = +48 603 444 555
    \\
    \\[contact anna]
    \\number = +48 604 555 666
    \\via = signal
    \\disappearing = show
    \\
    \\[contact anna_sms]
    \\number = +48 604 555 666
    \\
    \\[contact piotr]
    \\number = +48 605 666 777
    \\via = signal
    \\ask = false
    \\
;

test "a_contact_is_on_one_channel_and_is_matched_on_that_channel_only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diag = .{};
    const c = try parse(arena_state.allocator(), signal_example, &d);
    try testing.expectEqual(@as(u16, 7583), c.signal.?.port);
    try testing.expectEqualStrings("", c.signal.?.socket);
    try testing.expectEqualStrings("+48603444555", c.signal.?.account);
    try testing.expect(c.contact("anna").?.signal);
    try testing.expect(c.contact("anna").?.show_disappearing);
    try testing.expect(!c.contact("piotr").?.show_disappearing);
    try testing.expect(!c.contact("anna_sms").?.signal);
    try testing.expect(c.needsPhone());
    // the same number, once per channel: each is read on its own
    try testing.expectEqualStrings("anna_sms", c.from("+48604555666").?.name);
    try testing.expectEqualStrings("anna", c.fromSignal("+48604555666").?.name);
    try testing.expect(c.from("+48605666777") == null);
    // on Signal the whole number or nothing
    try testing.expect(c.fromSignal("605 666 777") == null);
    try testing.expect(c.fromSignal("") == null);
    // a file without [signal] has no Signal line
    const plain = try parse(arena_state.allocator(), example, &d);
    try testing.expect(plain.signal == null);
    try testing.expect(!plain.contact("mum").?.signal);
    // every contact on Signal: no phone is needed
    const only = try parse(arena_state.allocator(), "[smsmcp]\nlog = sms.log\n[signal]\nsocket = /run/user/1000/signal-cli/socket\n[contact anna]\nnumber = +48604555666\nvia = signal\n", &d);
    try testing.expect(!only.needsPhone());
    try testing.expectEqualStrings("/run/user/1000/signal-cli/socket", only.signal.?.socket);
}

test "signal_cli_is_on_this_machine_or_the_file_is_refused" {
    const anna = "[contact anna]\nnumber = +48604555666\nvia = signal\n";
    try expectBad("[signal]\ndaemon = 192.168.1.50:7583\n" ++ anna, 2, "no other host");
    try expectBad("[signal]\ndaemon = localhost:7583\n" ++ anna, 2, "127.0.0.1:PORT");
    try expectBad("[signal]\ndaemon = 0.0.0.0:7583\n" ++ anna, 2, "no other host");
    try expectBad("[signal]\ndaemon = 127.0.0.1\n" ++ anna, 2, "127.0.0.1:PORT");
    try expectBad("[signal]\ndaemon = 127.0.0.1:0\n" ++ anna, 2, "127.0.0.1:PORT");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583@example\n" ++ anna, 2, "127.0.0.1:PORT");
    try expectBad("[signal]\nsocket = signal-cli/socket\n" ++ anna, 2, "whole path");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\nsocket = /tmp/s\n" ++ anna, 3, "one of the two");
    try expectBad("[signal]\naccount = +48603444555\n" ++ anna, 2, "[signal] needs daemon");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\naccount = me\n" ++ anna, 3, "country code");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\nhost = x\n" ++ anna, 3, "[signal] has no key called host");
    try expectBad(anna, 2, "anna is via = signal, which needs a [signal] section");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\n" ++ anna ++ "[contact b]\nnumber = +48 604 555 666\nvia = signal\n", 7, "same number");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\n[contact a]\nnumber = +48604555666\ndisappearing = show\n", 4, "disappearing is for a contact with via = signal");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\n" ++ anna ++ "disappearing = keep\n", 6, "show or hide");
    try expectBad("[signal]\ndaemon = 127.0.0.1:7583\n" ++ anna ++ "[owner]\nnumber = +48603444555\nvia = signal\n", 8, "[owner] has number");
}

// ---- guests: numbers that are not listed ----

test "guests_are_off_unless_the_file_says_ask_and_no_word_texts_one_unasked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diag = .{};
    const mum = "[contact mum]\nnumber = +48600100200\n";
    try testing.expectEqual(Guests.off, (try parse(a, example, &d)).guests);
    try testing.expectEqual(Guests.off, (try parse(a, "[smsmcp]\nlog = sms.log\nguests = off\n" ++ mum, &d)).guests);
    const on = try parse(a, "[smsmcp]\nlog = sms.log\nguests = ask\n" ++ mum, &d);
    try testing.expectEqual(Guests.ask, on.guests);
    try testing.expectEqual(@as(u32, 3), on.guests_per_day);
    try testing.expectEqual(@as(u32, 48), on.guest_reply_hours);
    try testing.expectEqualStrings("", on.blocked_path);
    try testing.expect(on.listed("+48600100200"));
    try testing.expect(!on.listed("+48999000222"));
    const all = try parse(a, "[smsmcp]\nlog = sms.log\nguests = ask\nguests_per_day = 2\nguest_reply_hours = 24\nblocked = blocked.txt\n" ++ mum, &d);
    try testing.expectEqual(@as(u32, 2), all.guests_per_day);
    try testing.expectEqual(@as(u32, 24), all.guest_reply_hours);
    try testing.expectEqualStrings("blocked.txt", all.blocked_path);
    // a guest is texted by text message: a file with Signal contacts only still needs the phone
    const sig = "[signal]\ndaemon = 127.0.0.1:7583\n[contact anna]\nnumber = +48604555666\nvia = signal\n";
    try testing.expect(!(try parse(a, "[smsmcp]\nlog = sms.log\n" ++ sig, &d)).needsPhone());
    try testing.expect((try parse(a, "[smsmcp]\nlog = sms.log\nguests = ask\n" ++ sig, &d)).needsPhone());
    // asking cannot be turned off, by any word
    try expectBad("[smsmcp]\nlog = sms.log\nguests = yes\n" ++ mum, 3, "guests is ask or off");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = send\n" ++ mum, 3, "no setting texts one without asking");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = false\n" ++ mum, 3, "guests is ask or off");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = ask\nguests_per_day = 0\n" ++ mum, 4, "1 to 10");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = ask\nguests_per_day = 11\n" ++ mum, 4, "1 to 10");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = ask\nguest_reply_hours = 0\n" ++ mum, 4, "1 to 168");
    try expectBad("[smsmcp]\nlog = sms.log\nguests = ask\nguest_reply_hours = 1000\n" ++ mum, 4, "1 to 168");
    // the caps are counted from the log: no guests without one
    try expectBad("[smsmcp]\nguests = ask\n" ++ mum, 2, "guests = ask needs [smsmcp] log");
    // a guest setting without guests is a mistake, not ignored
    try expectBad("[smsmcp]\nguests_per_day = 2\n" ++ mum, 2, "read only with [smsmcp] guests = ask");
    try expectBad("[smsmcp]\nblocked = blocked.txt\n" ++ mum, 2, "read only with [smsmcp] guests = ask");
    // a guest is not a section and not a contact's setting
    try expectBad("[guest plumber]\nnumber = +48999000222\n", 2, "sections are");
    try expectBad(mum ++ "guest = yes\n", 3, "a contact has no key called guest");
}
