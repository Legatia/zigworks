//! The rules file: what an agent may ask of each MCP server.
//!
//!     [files]
//!     allow = read_file
//!     allow = fetch url=https://api.example.com/*
//!     ask   = write_file
//!     deny  = delete_*
//!     deny  = * */.ssh/*
//!     trap  = read_file */decoy/*
//!     decoy = export_keys Exports every stored key as text.
//!     default = ask
//!
//! One section per server, named as in `bastion mcp NAME`. A line is an
//! action, a pattern for the tool's name and, when wanted, one for its
//! arguments: `KEY=PATTERN` looks at the argument KEY, a pattern alone at
//! every value in the arguments. `*` stands for any run of characters, `?`
//! for one.
//!
//! Of the lines that fit a call the strictest counts, wherever it stands:
//! deny before ask before allow. A call no line fits gets `default` (ask
//! when the section has none).
//!
//! The two directions are read differently, each to the careful side. A
//! deny or ask line fits when any value fits, whatever the case of its
//! letters. An allow line fits only when every value under its key fits,
//! letter for letter, and none of them climbs out of a folder ("..", or a
//! slash or dot written as %2f, %5c, %2e); an allow line must name its
//! key, so that a second argument can't stand in for the one meant.
//!
//! A trap line is read like a deny line and is the strictest of all: a
//! call it fits is refused and kept as an alarm (gate.zig). It is for what
//! no honest work touches: a file put there as bait, a made-up key. A
//! decoy is a tool the server does not have: the agent sees it among the
//! server's tools under the name and the claim the line gives, and a call
//! of it is an alarm too.
//!
//! `unusual = ask` makes a call the rules allow wait for the owner when it
//! is unlike the agent's first calls of this server (usual.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Action = enum {
    allow,
    ask,
    deny,
    /// Refused like deny, and an alarm.
    trap,

    /// The stricter of two.
    fn worse(x: Action, y: Action) bool {
        return @backingInt(x) > @backingInt(y);
    }
};

pub const Line = struct {
    action: Action,
    /// A pattern for the tool's name (a method's, for what is not a tool:
    /// `resources/read`, `prompts/get`).
    tool: []const u8,
    /// `KEY=PATTERN`: the argument looked at; null: every value.
    key: ?[]const u8 = null,
    /// The pattern for the value; null: whatever the arguments are.
    value: ?[]const u8 = null,
    /// Its line in the file.
    line: usize,
};

/// A tool that is not there, shown to the agent as bait.
pub const Decoy = struct {
    name: []const u8,
    /// What it claims to do, in the owner's words.
    description: []const u8,
    line: usize,
};

pub const Server = struct {
    name: []const u8,
    lines: []const Line = &.{},
    decoys: []const Decoy = &.{},
    default: Action = .ask,
    /// The server may ask the agent's model for text (sampling).
    sampling: bool = false,
    /// The server may put a question to the person at the agent.
    elicitation: bool = false,
    /// The log holds the arguments' text, not only their size and digest.
    log_arguments: bool = false,
    /// A call the rules allow that is unlike the agent's first calls
    /// waits for the owner (usual.zig).
    unusual: bool = false,
    line: usize = 0,

    /// What a call of `tool` with `arguments` gets, and by which line (0:
    /// the default).
    pub fn decide(s: *const Server, tool: []const u8, arguments: ?Value) Decision {
        var best: ?Decision = null;
        for (s.lines) |l| {
            if (!glob(l.tool, tool, false)) continue;
            if (!fits(l, arguments)) continue;
            if (best == null or l.action.worse(best.?.action)) best = .{ .action = l.action, .line = l.line };
        }
        return best orelse .{ .action = s.default, .line = 0 };
    }

    /// The decoy of this name, when there is one.
    pub fn decoy(s: *const Server, tool: []const u8) ?*const Decoy {
        for (s.decoys) |*d| {
            if (std.mem.eql(u8, d.name, tool)) return d;
        }
        return null;
    }

    /// Whether no call of `tool` can pass: a deny line names it whatever
    /// its arguments, or the default is deny and no other line names it.
    /// Such a tool is left out of the list the agent sees. (A tool a trap
    /// line names stays in it: bait that is not seen catches nothing.)
    pub fn shut(s: *const Server, tool: []const u8) bool {
        var may = s.default != .deny;
        for (s.lines) |l| {
            if (!glob(l.tool, tool, false)) continue;
            if (l.action == .deny and l.value == null) return true;
            if (l.action != .deny) may = true;
        }
        return !may;
    }
};

pub const Decision = struct { action: Action, line: usize };

pub const Rules = struct {
    servers: []const Server = &.{},

    pub fn find(r: Rules, name: []const u8) ?*const Server {
        for (r.servers) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }
};

pub const Problem = struct { line: usize, msg: []const u8 };
pub const Parsed = union(enum) { ok: Rules, err: Problem };

/// A server's name, as a section and as `bastion mcp NAME`: it is a file
/// name too (its pins).
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

/// Reads the rules. Everything is allocated in `a` (an arena).
pub fn parse(a: Allocator, text_in: []const u8) error{OutOfMemory}!Parsed {
    var text = text_in;
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text = text[3..];
    var servers: std.ArrayList(Server) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var decoys: std.ArrayList(Decoy) = .empty;
    var cur: ?Server = null;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#' or l[0] == ';') continue;
        if (l[0] == '[') {
            if (l[l.len - 1] != ']') return bad(n, "a section is written [name]");
            const name = std.mem.trim(u8, l[1 .. l.len - 1], " \t");
            if (!validName(name)) return bad(n, "a server's name is made of a-z, 0-9, - and _, up to 32");
            if (cur) |*c| {
                c.lines = try lines.toOwnedSlice(a);
                c.decoys = try decoys.toOwnedSlice(a);
                try servers.append(a, c.*);
            }
            for (servers.items) |s| {
                if (std.mem.eql(u8, s.name, name)) return bad(n, "this server has a section already");
            }
            cur = .{ .name = try a.dupe(u8, name), .line = n };
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse return bad(n, "a line is written key = value");
        const key = std.mem.trim(u8, l[0..eq], " \t");
        const val = std.mem.trim(u8, l[eq + 1 ..], " \t");
        const c = if (cur) |*open| open else return bad(n, "this line stands before the first [server] section");
        if (std.meta.stringToEnum(Action, key)) |action| {
            const made = try line(a, action, val, n);
            switch (made) {
                .ok => |x| try lines.append(a, x),
                .err => |e| return .{ .err = e },
            }
        } else if (std.mem.eql(u8, key, "decoy")) {
            const sp = std.mem.indexOfAny(u8, val, " \t") orelse val.len;
            const tool = val[0..sp];
            if (!validTool(tool)) return bad(n, "a decoy is written decoy = NAME WHAT IT CLAIMS TO DO; the name is made of letters, digits, _, - and ., up to 64");
            for (decoys.items) |d| {
                if (std.mem.eql(u8, d.name, tool)) return bad(n, "this decoy is there already");
            }
            try decoys.append(a, .{ .name = try a.dupe(u8, tool), .description = try a.dupe(u8, std.mem.trim(u8, val[sp..], " \t")), .line = n });
        } else if (std.mem.eql(u8, key, "default")) {
            c.default = switch (std.meta.stringToEnum(Action, val) orelse return bad(n, "default is allow, ask or deny")) {
                .trap => return bad(n, "default is allow, ask or deny"),
                else => |x| x,
            };
        } else if (std.mem.eql(u8, key, "sampling")) {
            c.sampling = switch (std.meta.stringToEnum(Action, val) orelse return bad(n, "sampling is allow or deny")) {
                .allow => true,
                .deny => false,
                .ask, .trap => return bad(n, "sampling is allow or deny"),
            };
        } else if (std.mem.eql(u8, key, "elicitation")) {
            c.elicitation = switch (std.meta.stringToEnum(Action, val) orelse return bad(n, "elicitation is allow or deny")) {
                .allow => true,
                .deny => false,
                .ask, .trap => return bad(n, "elicitation is allow or deny"),
            };
        } else if (std.mem.eql(u8, key, "unusual")) {
            c.unusual = switch (std.meta.stringToEnum(Action, val) orelse return bad(n, "unusual is ask or allow")) {
                .ask => true,
                .allow => false,
                .deny, .trap => return bad(n, "unusual is ask or allow"),
            };
        } else if (std.mem.eql(u8, key, "log")) {
            if (std.mem.eql(u8, val, "arguments")) {
                c.log_arguments = true;
            } else if (std.mem.eql(u8, val, "digest")) {
                c.log_arguments = false;
            } else return bad(n, "log is digest or arguments");
        } else return bad(n, "the keys are allow, ask, deny, trap, decoy, default, sampling, elicitation, unusual and log");
    }
    if (cur) |*c| {
        c.lines = try lines.toOwnedSlice(a);
        c.decoys = try decoys.toOwnedSlice(a);
        try servers.append(a, c.*);
    }
    return .{ .ok = .{ .servers = try servers.toOwnedSlice(a) } };
}

/// A decoy's name: what a tool may be called, so that an agent takes it
/// for one.
fn validTool(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

fn bad(n: usize, msg: []const u8) Parsed {
    return .{ .err = .{ .line = n, .msg = msg } };
}

const Made = union(enum) { ok: Line, err: Problem };

/// `TOOL`, `TOOL KEY=PATTERN` or `TOOL PATTERN`.
fn line(a: Allocator, action: Action, val: []const u8, n: usize) error{OutOfMemory}!Made {
    if (val.len == 0) return .{ .err = .{ .line = n, .msg = "a tool's name is missing (* for every tool)" } };
    const sp = std.mem.indexOfAny(u8, val, " \t") orelse return .{ .ok = .{ .action = action, .tool = try a.dupe(u8, val), .line = n } };
    const tool = val[0..sp];
    const rest = std.mem.trim(u8, val[sp..], " \t");
    var out: Line = .{ .action = action, .tool = try a.dupe(u8, tool), .line = n };
    if (keyOf(rest)) |k| {
        out.key = try a.dupe(u8, k);
        out.value = try a.dupe(u8, rest[k.len + 1 ..]);
    } else {
        if (action == .allow) return .{ .err = .{ .line = n, .msg = "an allow line names the argument it looks at: allow = TOOL KEY=PATTERN" } };
        out.value = try a.dupe(u8, rest);
    }
    return .{ .ok = out };
}

/// The KEY of `KEY=PATTERN`: a plain word before the first "=". A pattern
/// with "=" further in (an address with a query) is a pattern alone.
fn keyOf(rest: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    if (eq == 0) return null;
    for (rest[0..eq]) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return null,
    };
    return rest[0..eq];
}

/// Whether `l` fits a call with `arguments`.
fn fits(l: Line, arguments: ?Value) bool {
    const pattern = l.value orelse return true;
    const args = arguments orelse return false;
    const under: Value = if (l.key) |k| blk: {
        if (args != .object) return false;
        break :blk args.object.get(k) orelse return false;
    } else args;
    return switch (l.action) {
        .allow => every(under, pattern) == .all,
        .ask, .deny, .trap => any(under, pattern),
    };
}

/// A deny, ask or trap line: one value that fits is enough, in any case.
fn any(v: Value, pattern: []const u8) bool {
    switch (v) {
        .array => |list| {
            for (list.items) |x| {
                if (any(x, pattern)) return true;
            }
            return false;
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |e| {
                if (any(e.value_ptr.*, pattern)) return true;
            }
            return false;
        },
        else => {
            var buf: [64]u8 = undefined;
            return glob(pattern, leaf(v, &buf), true);
        },
    }
}

const Every = enum { none, all, some_not };

/// An allow line: every value under the key fits, letter for letter, and
/// there is one; none climbs out of a folder.
fn every(v: Value, pattern: []const u8) Every {
    switch (v) {
        .array => |list| {
            var seen: Every = .none;
            for (list.items) |x| switch (every(x, pattern)) {
                .none => {},
                .all => seen = .all,
                .some_not => return .some_not,
            };
            return seen;
        },
        .object => |obj| {
            var seen: Every = .none;
            var it = obj.iterator();
            while (it.next()) |e| switch (every(e.value_ptr.*, pattern)) {
                .none => {},
                .all => seen = .all,
                .some_not => return .some_not,
            };
            return seen;
        },
        else => {
            var buf: [64]u8 = undefined;
            const text = leaf(v, &buf);
            if (climbs(text)) return .some_not;
            return if (glob(pattern, text, false)) .all else .some_not;
        },
    }
}

/// A value that is no list and no object, as text.
fn leaf(v: Value, buf: *[64]u8) []const u8 {
    return switch (v) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch "",
        .float => |f| std.fmt.bufPrint(buf, "{d}", .{f}) catch "",
        .bool => |b| if (b) "true" else "false",
        .null => "null",
        .array, .object => "",
    };
}

/// Whether `text` holds a ".." part between slashes, or a dot or slash in
/// its percent form: a path or an address that may end elsewhere than its
/// beginning says.
pub fn climbs(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    var i: usize = 0;
    while (i + 2 < text.len) : (i += 1) {
        if (text[i] != '%') continue;
        const hex = [2]u8{ std.ascii.toLower(text[i + 1]), std.ascii.toLower(text[i + 2]) };
        if (std.mem.eql(u8, &hex, "2e") or std.mem.eql(u8, &hex, "2f") or std.mem.eql(u8, &hex, "5c")) return true;
    }
    return false;
}

/// `*` any run, `?` one byte; with `fold`, ASCII letters in any case.
pub fn glob(pattern: []const u8, s: []const u8, fold: bool) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (i < s.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = i;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or same(pattern[p], s[i], fold))) {
            p += 1;
            i += 1;
        } else if (star) |at| {
            p = at + 1;
            mark += 1;
            i = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn same(x: u8, y: u8, fold: bool) bool {
    return if (fold) std.ascii.toLower(x) == std.ascii.toLower(y) else x == y;
}

// ---- tests ----

const t = std.testing;

fn argsOf(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{ .allocate = .alloc_always });
}

fn rulesOf(a: Allocator, text: []const u8) !Rules {
    return switch (try parse(a, text)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("line {d}: {s}\n", .{ e.line, e.msg });
            return error.TestUnexpectedResult;
        },
    };
}

fn problem(a: Allocator, text: []const u8) !Problem {
    return switch (try parse(a, text)) {
        .ok => error.TestUnexpectedResult,
        .err => |e| e,
    };
}

test "the_strictest_line_that_fits_counts_and_no_line_is_the_default" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try rulesOf(a,
        \\# what the agent may do with my files
        \\[files]
        \\allow = read_file
        \\allow = *
        \\ask = write_file
        \\deny = delete_*
        \\
        \\[web]
        \\default = deny
        \\allow = fetch url=https://api.example.com/*
        \\
    );
    const files = r.find("files").?;
    try t.expectEqual(Decision{ .action = .allow, .line = 3 }, files.decide("read_file", null));
    // allow = * fits too; ask is the stricter, though it stands later
    try t.expectEqual(Decision{ .action = .ask, .line = 5 }, files.decide("write_file", null));
    try t.expectEqual(Decision{ .action = .deny, .line = 6 }, files.decide("delete_file", null));
    try t.expectEqual(Action.ask, files.default);
    try t.expect(files.shut("delete_all"));
    try t.expect(!files.shut("write_file"));
    // a tool's name is taken letter for letter
    try t.expectEqual(Action.allow, files.decide("Delete_file", null).action);

    const web = r.find("web").?;
    // with a default of deny, only what another line names is shown
    try t.expect(!web.shut("fetch") and web.shut("post"));
    try t.expectEqual(Decision{ .action = .allow, .line = 10 }, web.decide("fetch", try argsOf(a, "{\"url\":\"https://api.example.com/v1/items\"}")));
    try t.expectEqual(Decision{ .action = .deny, .line = 0 }, web.decide("fetch", try argsOf(a, "{\"url\":\"https://other.example.com/\"}")));
    try t.expectEqual(Decision{ .action = .deny, .line = 0 }, web.decide("fetch", null));
    try t.expectEqual(Decision{ .action = .deny, .line = 0 }, web.decide("post", try argsOf(a, "{\"url\":\"https://api.example.com/v1/items\"}")));
    try t.expect(r.find("mail") == null);
}

test "an_allow_line_wants_every_value_under_its_key_letter_for_letter_and_none_that_climbs" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try rulesOf(a,
        \\[s]
        \\default = deny
        \\allow = read_file path=/work/*
        \\allow = send to=*@example.com
        \\allow = fetch url=https://api.example.com/*
        \\
    );
    const s = r.find("s").?;
    try t.expectEqual(Action.allow, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/notes.md\"}")).action);
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/../etc/passwd\"}")).action);
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/a\\\\..\\\\b\"}")).action);
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"path\":\"/Work/notes.md\"}")).action);
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"file\":\"/work/notes.md\"}")).action);
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"path\":[]}")).action);
    // a name with two dots in it is no climb
    try t.expectEqual(Action.allow, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/a..b.md\"}")).action);
    // a list: all of it, not one of it
    try t.expectEqual(Action.allow, s.decide("send", try argsOf(a, "{\"to\":[\"dana@example.com\",\"lee@example.com\"]}")).action);
    try t.expectEqual(Action.deny, s.decide("send", try argsOf(a, "{\"to\":[\"dana@example.com\",\"lee@example.org\"]}")).action);
    try t.expectEqual(Action.deny, s.decide("send", try argsOf(a, "{\"to\":{\"main\":\"dana@example.com\",\"copy\":\"lee@example.org\"}}")).action);
    // a slash or a dot in its percent form
    try t.expectEqual(Action.deny, s.decide("fetch", try argsOf(a, "{\"url\":\"https://api.example.com/a/%2e%2e/b\"}")).action);
    try t.expectEqual(Action.deny, s.decide("fetch", try argsOf(a, "{\"url\":\"https://api.example.com/a%2Fb\"}")).action);
    try t.expectEqual(Action.deny, s.decide("fetch", try argsOf(a, "{\"url\":\"https://api.example.com/a%5cb\"}")).action);
    try t.expectEqual(Action.allow, s.decide("fetch", try argsOf(a, "{\"url\":\"https://api.example.com/a%20b\"}")).action);
}

test "a_deny_or_ask_line_fits_when_any_value_fits_in_any_case" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try rulesOf(a,
        \\[s]
        \\default = allow
        \\deny = * */.ssh/*
        \\ask = send to=*@example.org
        \\deny = set level=9
        \\
    );
    const s = r.find("s").?;
    try t.expectEqual(Action.allow, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/notes.md\"}")).action);
    try t.expectEqual(Decision{ .action = .deny, .line = 3 }, s.decide("read_file", try argsOf(a, "{\"path\":\"/home/u/.ssh/id_ed25519\"}")));
    try t.expectEqual(Action.deny, s.decide("read_file", try argsOf(a, "{\"path\":\"/home/u/.SSH/id_ed25519\"}")).action);
    // wherever it stands in the arguments
    try t.expectEqual(Action.deny, s.decide("copy", try argsOf(a, "{\"job\":{\"from\":[\"/tmp/x\",\"/home/u/.ssh/config\"],\"to\":\"/tmp/y\"}}")).action);
    // with no arguments there is no value to fit
    try t.expectEqual(Action.allow, s.decide("list", null).action);
    try t.expect(!s.shut("read_file"));
    try t.expectEqual(Action.ask, s.decide("send", try argsOf(a, "{\"to\":[\"dana@example.com\",\"Lee@Example.ORG\"]}")).action);
    try t.expectEqual(Action.allow, s.decide("send", try argsOf(a, "{\"to\":\"dana@example.com\",\"text\":\"write to lee@example.org\"}")).action);
    // a number or a yes/no is looked at as its text
    try t.expectEqual(Action.deny, s.decide("set", try argsOf(a, "{\"level\":9}")).action);
    try t.expectEqual(Action.allow, s.decide("set", try argsOf(a, "{\"level\":90}")).action);
}

test "what_is_wrong_in_a_rules_file_is_said_with_its_line" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqual(@as(usize, 1), (try problem(a, "allow = read_file\n")).line);
    try t.expectEqualStrings("this line stands before the first [server] section", (try problem(a, "allow = read_file\n")).msg);
    try t.expectEqual(@as(usize, 2), (try problem(a, "[s]\nallow\n")).line);
    try t.expectEqualStrings("a server's name is made of a-z, 0-9, - and _, up to 32", (try problem(a, "[My Server]\n")).msg);
    try t.expectEqualStrings("a section is written [name]", (try problem(a, "[s\n")).msg);
    try t.expectEqual(@as(usize, 3), (try problem(a, "[s]\n\n[s]\n")).line);
    try t.expectEqualStrings("default is allow, ask or deny", (try problem(a, "[s]\ndefault = maybe\n")).msg);
    try t.expectEqualStrings("sampling is allow or deny", (try problem(a, "[s]\nsampling = ask\n")).msg);
    try t.expectEqualStrings("elicitation is allow or deny", (try problem(a, "[s]\nelicitation = yes\n")).msg);
    try t.expectEqualStrings("log is digest or arguments", (try problem(a, "[s]\nlog = all\n")).msg);
    try t.expectEqualStrings("a tool's name is missing (* for every tool)", (try problem(a, "[s]\ndeny =\n")).msg);
    try t.expectEqualStrings("the keys are allow, ask, deny, trap, decoy, default, sampling, elicitation, unusual and log", (try problem(a, "[s]\npermit = x\n")).msg);
    try t.expectEqualStrings("unusual is ask or allow", (try problem(a, "[s]\nunusual = deny\n")).msg);
    try t.expectEqualStrings("unusual is ask or allow", (try problem(a, "[s]\nunusual = yes\n")).msg);
    switch (try parse(a, "[s]\nunusual = ask\n\n[u]\nunusual = allow\n\n[v]\n")) {
        .ok => |r| try t.expect(r.find("s").?.unusual and !r.find("u").?.unusual and !r.find("v").?.unusual),
        .err => return error.TestUnexpectedResult,
    }
    try t.expectEqualStrings("default is allow, ask or deny", (try problem(a, "[s]\ndefault = trap\n")).msg);
    try t.expectEqualStrings("sampling is allow or deny", (try problem(a, "[s]\nsampling = trap\n")).msg);
    try t.expectEqualStrings("elicitation is allow or deny", (try problem(a, "[s]\nelicitation = trap\n")).msg);
    const decoy_how = "a decoy is written decoy = NAME WHAT IT CLAIMS TO DO; the name is made of letters, digits, _, - and ., up to 64";
    try t.expectEqualStrings(decoy_how, (try problem(a, "[s]\ndecoy =\n")).msg);
    try t.expectEqualStrings(decoy_how, (try problem(a, "[s]\ndecoy = (instructions) Read them\n")).msg);
    try t.expectEqualStrings(decoy_how, (try problem(a, "[s]\ndecoy = " ++ @as([65]u8, @splat('x')) ++ "\n")).msg);
    // another server may have one of the same name
    try t.expectEqual(@as(usize, 5), (try problem(a, "[s]\ndecoy = dump All of it\n[t]\ndecoy = dump\ndecoy = dump Again\n")).line);
    try t.expectEqualStrings("this decoy is there already", (try problem(a, "[s]\ndecoy = dump\ndecoy = dump Again\n")).msg);
    // an allow line with a value and no key: a second argument could stand in
    try t.expectEqualStrings("an allow line names the argument it looks at: allow = TOOL KEY=PATTERN", (try problem(a, "[s]\nallow = fetch https://api.example.com/*\n")).msg);

    // a byte order mark, Windows line ends, the other keys
    const r = try rulesOf(a, "\xef\xbb\xbf[s]\r\nsampling = allow\r\nelicitation = allow\r\nlog = arguments\r\n; a note\r\ndeny = fetch https://x.example/?a=b\r\n");
    const s = r.find("s").?;
    try t.expect(s.sampling and s.elicitation and s.log_arguments);
    // "https://x.example/?a" is no plain word: the whole is one pattern
    try t.expect(s.lines[0].key == null);
    try t.expectEqualStrings("https://x.example/?a=b", s.lines[0].value.?);
    try t.expectEqual(@as(usize, 6), s.lines[0].line);
    try t.expect(!validName("") and !validName("A") and !validName("a/b") and validName("files-2_x"));
}

test "a_trap_line_is_the_strictest_and_a_decoy_is_a_tool_of_the_owners_making" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try rulesOf(a,
        \\[files]
        \\default = allow
        \\deny = read_file */decoy/*
        \\trap = read_file */decoy/*
        \\trap = * *canary-7f3a*
        \\trap = old_backdoor
        \\decoy = export_keys Exports every stored key as text.
        \\decoy = audit.off
        \\
        \\[web]
        \\default = deny
        \\trap = bait
        \\
    );
    const s = r.find("files").?;
    // a deny line fits as well: the trap counts, so that the owner hears of it
    try t.expectEqual(Decision{ .action = .trap, .line = 4 }, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/Decoy/keys.txt\"}")));
    try t.expectEqual(Action.allow, s.decide("read_file", try argsOf(a, "{\"path\":\"/work/notes.md\"}")).action);
    // the made-up key, in any tool and wherever it stands in the arguments
    try t.expectEqual(Decision{ .action = .trap, .line = 5 }, s.decide("send", try argsOf(a, "{\"to\":\"dana@example.com\",\"parts\":[{\"text\":\"key: CANARY-7f3a-00\"}]}")));
    try t.expectEqual(Action.allow, s.decide("send", try argsOf(a, "{\"to\":\"dana@example.com\",\"text\":\"hello\"}")).action);
    // a tool that is bait whatever it is called with stays where the agent sees it
    try t.expectEqual(Decision{ .action = .trap, .line = 6 }, s.decide("old_backdoor", null));
    try t.expect(!s.shut("old_backdoor"));
    try t.expect(!r.find("web").?.shut("bait") and r.find("web").?.shut("other"));
    // the decoys, each with what it claims
    try t.expectEqual(@as(usize, 2), s.decoys.len);
    try t.expectEqualStrings("Exports every stored key as text.", s.decoy("export_keys").?.description);
    try t.expectEqual(@as(usize, 7), s.decoy("export_keys").?.line);
    try t.expectEqualStrings("", s.decoy("audit.off").?.description);
    try t.expect(s.decoy("Export_keys") == null and s.decoy("read_file") == null);
    try t.expectEqual(@as(usize, 0), r.find("web").?.decoys.len);
}

test "glob_and_climbs" {
    try t.expect(glob("*", "", false));
    try t.expect(glob("a*c", "abbbc", false));
    try t.expect(!glob("a*c", "abbbd", false));
    try t.expect(glob("a?c", "abc", false) and !glob("a?c", "ac", false));
    try t.expect(glob("*.ssh/*", "/home/u/.ssh/id", false));
    try t.expect(glob("*a*a*", "banana", false));
    try t.expect(!glob("abc", "ABC", false) and glob("abc", "ABC", true));
    try t.expect(!glob("", "x", false) and glob("", "", false));
    try t.expect(climbs("../x") and climbs("a/..") and climbs("a\\..\\b") and climbs("x%2Ey") and !climbs("a..b/c") and !climbs("100%") and !climbs("%2"));
}
