//! The call file: on whose behalf calls are made, and who may be called.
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

pub const Config = struct {
    /// The name said in the opening: "calling on behalf of NAME".
    owner: []const u8 = "",
    /// The number given in the opening for calling the owner back.
    callback: []const u8 = "",
    /// Where the carrier is: http://127.0.0.1:PORT.
    carrier: []const u8 = "",
    /// The folder for the log, the blocked list and the open call.
    state_path: []const u8 = "callmcp-state",
    contacts: []Contact = &.{},

    pub fn contact(c: *const Config, name: []const u8) ?*const Contact {
        for (c.contacts) |*x| if (std.mem.eql(u8, x.name, name)) return x;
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
                const where = "carrier is the stand-in's address, such as http://127.0.0.1:8377";
                if (!std.mem.startsWith(u8, e.value, "http://")) return fail(diag, e.line, where);
                const t = http.Target.parse(e.value) catch return fail(diag, e.line, where);
                // The only carrier is the stand-in, and its interface has no password and no encryption.
                if (!eql(t.host, "127.0.0.1") and !eql(t.host, "localhost") and !eql(t.host, "::1")) return fail(diag, e.line, "carrier has to be on this machine (127.0.0.1): the only carrier in this version is the stand-in");
                cfg.carrier = e.value;
            } else if (eql(e.key, "state")) {
                if (e.value.len == 0) return fail(diag, e.line, "state is a folder");
                cfg.state_path = e.value;
            } else if (eql(e.key, "opening")) {
                return fail(diag, e.line, "the opening is fixed; there is no setting for it");
            } else return fail(diag, e.line, try std.fmt.allocPrint(a, "[callmcp] has no key called {s}", .{e.key}));
            continue;
        }
        if (!eql(e.section, "contact")) return fail(diag, e.line, "sections are [callmcp] and [contact NAME]");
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
    return cfg;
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
