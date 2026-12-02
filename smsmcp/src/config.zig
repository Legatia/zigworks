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
};

pub const Config = struct {
    gateway: []const u8 = "",
    /// The phone is this Mac's Messages app.
    messages: bool = false,
    log_path: []const u8 = "",
    max_per_day: u32 = 20,
    contacts: []Contact = &.{},
    /// The contact that is the owner's own phone ([owner]): what it texts
    /// and confirms is passed on as the owner's word.
    owner: ?usize = null,
    /// How many of the owner's texts are answered with a code an hour.
    owner_per_hour: u32 = 6,
    pub fn contact(c: *const Config, name: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    pub fn from(c: *const Config, sender: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (text.sameNumber(x.number, sender)) return x;
        return null;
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
    return c;
}

pub fn parse(a: Allocator, body: []const u8, diag: *Diag) !Config {
    var bad: usize = 0;
    const entries = ini.parse(a, body, &bad) catch return fail(diag, bad, "not a section or key = value");
    var cfg: Config = .{};
    var contacts: std.ArrayList(Contact) = .empty;
    var first_line: std.ArrayList(usize) = .empty;
    for (entries) |e| {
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
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[smsmcp] has no key called {s}", .{e.key}));
            continue;
        }
        const is_owner = eql(e.section, "owner") and e.name.len == 0;
        if (!is_owner and !eql(e.section, "contact")) return fail(diag, e.line, "sections are [smsmcp], [owner] and [contact NAME]");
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
            break :blk &contacts.items[contacts.items.len - 1];
        };
        if (eql(e.key, "number")) {
            c.number = (try text.number(a, e.value)) orelse return fail(diag, e.line, "a number is written with its country code: +48 600 100 200");
        } else if (eql(e.key, "ask")) {
            c.ask = yes(e.value) orelse return fail(diag, e.line, "ask is true or false");
        } else if (eql(e.key, "codes")) {
            c.show_codes = if (eql(e.value, "show")) true else if (eql(e.value, "hide")) false else return fail(diag, e.line, "codes is show or hide");
        } else if (eql(e.key, "via")) {
            c.imessage = if (eql(e.value, "imessage")) true else if (eql(e.value, "sms")) false else return fail(diag, e.line, "via is sms or imessage");
        } else if (eql(e.key, "max_per_hour")) {
            c.max_per_hour = count(e.value, 60) orelse return fail(diag, e.line, "max_per_hour is a number from 1 to 60");
        } else return fail(diag, e.line, try std.fmt.allocPrint(a, "a contact has no key called {s}", .{e.key}));
    }
    for (contacts.items, first_line.items, 0..) |c, line, i| {
        if (c.number.len == 0) return fail(diag, line, try std.fmt.allocPrint(a, "{s} has no number", .{c.name}));
        for (contacts.items[0..i]) |o| if (eql(o.number, c.number)) return fail(diag, line, try std.fmt.allocPrint(a, "{s} and {s} have the same number", .{ o.name, c.name }));
    }
    if (contacts.items.len == 0) return fail(diag, 0, "the file lists no contact");
    if (!cfg.messages) for (contacts.items, first_line.items) |c, line| {
        if (c.imessage) return fail(diag, line, try std.fmt.allocPrint(a, "{s} is via = imessage, which needs phone = messages", .{c.name}));
    };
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
    const c = try parse(arena_state.allocator(), "[contact mum]\nnumber = +48600100200\n[owner]\nnumber = +386 40 123 456\ncommands_per_hour = 3\n", &d);
    try testing.expectEqual(@as(?usize, 1), c.owner);
    try testing.expect(!c.contacts[1].ask);
    try testing.expectEqualStrings("owner", c.contacts[1].name);
    try testing.expectEqual(@as(u32, 3), c.owner_per_hour);
    try testing.expectEqual(@as(?usize, null), (try parse(arena_state.allocator(), example, &d)).owner);
}
