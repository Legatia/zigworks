//! keygate's cards: a payment card typed in at a terminal (`keygate card
//! add NAME`), kept in the store as "card-NAME", never shown again, and
//! used only for checkouts the card's section in the rules allows. Every
//! add and remove is a line in the log, by the card's name; what is on the
//! card never is. Answers name a card by its name and last four digits.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const rules = @import("rules.zig");
const gate = @import("gate.zig");
const wallets = @import("wallets.zig");

/// What is on the card. The store keeps it as JSON:
/// {"number","exp_month","exp_year","csc","name"}.
pub const Stored = struct {
    /// 13 to 19 digits, its check digit right.
    number: []u8,
    exp_month: u8,
    /// Four digits: 2030.
    exp_year: u16,
    /// The security code: 3 or 4 digits.
    csc: []u8,
    /// The name on the card.
    holder: []u8,

    /// Zeroes what is on the card.
    pub fn wipe(s: *Stored) void {
        std.crypto.secureZero(u8, s.number);
        std.crypto.secureZero(u8, s.csc);
        std.crypto.secureZero(u8, s.holder);
        s.exp_month = 0;
        s.exp_year = 0;
    }

    /// Wipes and frees what `load` handed back.
    pub fn free(s: *Stored, gpa: Allocator) void {
        s.wipe();
        gpa.free(s.number);
        gpa.free(s.csc);
        gpa.free(s.holder);
        s.* = undefined;
    }
};

pub const max_holder = 100;

/// A card number's check digit (Luhn), for 13 to 19 digits only.
pub fn luhnOk(digits: []const u8) bool {
    if (digits.len < 13 or digits.len > 19) return false;
    var sum: u32 = 0;
    for (0..digits.len) |i| {
        const c = digits[digits.len - 1 - i];
        if (!std.ascii.isDigit(c)) return false;
        var d: u32 = c - '0';
        if (i % 2 == 1) {
            d *= 2;
            if (d > 9) d -= 9;
        }
        sum += d;
    }
    return sum % 10 == 0;
}

/// Whether a card that runs through `month`/`year` has expired at `now`
/// (seconds since 1970, UTC).
pub fn expired(month: u8, year: u16, now: i64) bool {
    var tb: [20]u8 = undefined;
    const iso = gate.isoTime(&tb, now);
    const y = std.fmt.parseInt(u32, iso[0..4], 10) catch return true;
    const m = std.fmt.parseInt(u32, iso[5..7], 10) catch return true;
    return @as(u32, year) * 12 + month < y * 12 + m;
}

pub fn digitsOnly(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Whether `holder` can be a name on a card: 1 to 100 bytes of UTF-8,
/// no control characters.
pub fn holderOk(holder: []const u8) bool {
    if (holder.len == 0 or holder.len > max_holder) return false;
    for (holder) |c| if (c < ' ' or c == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(holder);
}

fn valid(s: Stored) bool {
    return luhnOk(s.number) and s.exp_month >= 1 and s.exp_month <= 12 and s.exp_year >= 2000 and s.exp_year <= 2099 and
        s.csc.len >= 3 and s.csc.len <= 4 and digitsOnly(s.csc) and holderOk(s.holder);
}

// ---- the log ----

/// `{"time":...,"card":NAME,"action":...}`: the order `list` reads.
fn logLine(ctx: wallets.Ctx, name: []const u8, action: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var tb: [20]u8 = undefined;
    try w.print("{{\"time\":\"{s}\",\"card\":", .{gate.isoTime(&tb, ctx.now)});
    try gate.jsonString(&w, name);
    try w.writeAll(",\"action\":");
    try gate.jsonString(&w, action);
    try w.writeAll("}\n");
    var lg = try gate.Log.open(ctx.io, ctx.log_path);
    defer lg.close(ctx.io);
    try lg.writeBytes(ctx.io, w.buffered());
}

// ---- the store ----

pub const Added = @import("store.zig").Added;

/// Stores the card as "card-NAME", never over one that is stored, under
/// the wallets' lock; logged. error.NotACard for what can't be a card.
/// `s` stays the caller's to wipe.
pub fn add(ctx: wallets.Ctx, name: []const u8, s: Stored) !Added {
    if (!rules.validCardName(name)) return error.NotACardName;
    if (!valid(s)) return error.NotACard;
    var held = try wallets.lockWallets(ctx);
    defer held.close(ctx.io);
    // a fixed buffer, so no copy is left behind by a growing one
    var buf: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var w: Io.Writer = .fixed(&buf);
    try w.writeAll("{\"number\":");
    try gate.jsonString(&w, s.number);
    try w.print(",\"exp_month\":{d},\"exp_year\":{d},\"csc\":", .{ s.exp_month, s.exp_year });
    try gate.jsonString(&w, s.csc);
    try w.writeAll(",\"name\":");
    try gate.jsonString(&w, s.holder);
    try w.writeAll("}");
    var nb: [64]u8 = undefined;
    const sn = rules.cardStoreName(&nb, name);
    if (try ctx.store.add(ctx.io, sn, w.buffered()) == .exists) return .exists;
    // the list is read from the log: no card is kept without its line
    logLine(ctx, name, "add") catch |e| {
        _ = ctx.store.remove(ctx.io, sn) catch {};
        return e;
    };
    return .added;
}

const Json = struct { number: []const u8, exp_month: u8, exp_year: u16, csc: []const u8, name: []const u8 };

/// The card, or null when none is stored as `name`. Free it with
/// `s.free(ctx.gpa)`, which wipes it first. Takes no lock: a caller that
/// uses the card holds the wallets' lock.
pub fn load(ctx: wallets.Ctx, name: []const u8) !?Stored {
    if (!rules.validCardName(name)) return error.NotACardName;
    var nb: [64]u8 = undefined;
    const v = (try ctx.store.get(ctx.io, ctx.gpa, rules.cardStoreName(&nb, name))) orelse return null;
    defer {
        std.crypto.secureZero(u8, v);
        ctx.gpa.free(v);
    }
    // the parser's copies land in this buffer, wiped after
    var pbuf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &pbuf);
    var fba: std.heap.FixedBufferAllocator = .init(&pbuf);
    const j = std.json.parseFromSliceLeaky(Json, fba.allocator(), v, .{}) catch return error.NotACard;
    const number = try ctx.gpa.dupe(u8, j.number);
    errdefer {
        std.crypto.secureZero(u8, number);
        ctx.gpa.free(number);
    }
    const csc = try ctx.gpa.dupe(u8, j.csc);
    errdefer {
        std.crypto.secureZero(u8, csc);
        ctx.gpa.free(csc);
    }
    const holder = try ctx.gpa.dupe(u8, j.name);
    errdefer {
        std.crypto.secureZero(u8, holder);
        ctx.gpa.free(holder);
    }
    const s: Stored = .{ .number = number, .exp_month = j.exp_month, .exp_year = j.exp_year, .csc = csc, .holder = holder };
    if (!valid(s)) return error.NotACard;
    return s;
}

/// The last four digits of the card's number, or null when none is stored.
pub fn lastFour(ctx: wallets.Ctx, name: []const u8) !?[4]u8 {
    var s = (try load(ctx, name)) orelse return null;
    defer s.free(ctx.gpa);
    return s.number[s.number.len - 4 ..][0..4].*;
}

/// Core dumps off for this process and the Chrome it starts: a dump
/// would hold the card. Linux: not dumpable (no core, no ptrace by other
/// processes of the user) and no core file; macOS: no core file. Windows
/// writes none unless the machine is set up to.
pub fn noCoreDumps() void {
    switch (builtin.os.tag) {
        .linux => {
            _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
            std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
        },
        .macos => std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {},
        else => {},
    }
}

pub const Listed = struct { name: []const u8, last_four: [4]u8 };

/// The stored cards, by name and last four digits: the names the log's
/// add lines have, in the order first added, that are stored now.
pub fn list(ctx: wallets.Ctx, a: Allocator) ![]Listed {
    var held = try wallets.lockWallets(ctx);
    defer held.close(ctx.io);
    var out: std.ArrayList(Listed) = .empty;
    var f = Io.Dir.cwd().openFile(ctx.io, ctx.log_path, .{ .lock = .shared }) catch |e| switch (e) {
        error.FileNotFound => return out.items,
        else => return e,
    };
    defer f.close(ctx.io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.reader(ctx.io, &buf);
    // {"time":"2026-12-14T01:00:00Z","card":"NAME","action":"add"}
    const head = "{\"time\":\"";
    const mid = "\",\"card\":\"";
    const tail = "\",\"action\":\"add\"}";
    const at = head.len + 20;
    while (try wallets.nextLogLine(&r.interface, tail)) |got| {
        // a line longer than the buffer is no card's add line
        const line = switch (got) {
            .line => |l| l,
            .long => continue,
        };
        if (!std.mem.startsWith(u8, line, head) or line.len < at + mid.len + tail.len) continue;
        if (!std.mem.eql(u8, line[at..][0..mid.len], mid) or !std.mem.endsWith(u8, line, tail)) continue;
        const name = line[at + mid.len .. line.len - tail.len];
        if (!rules.validCardName(name)) continue;
        for (out.items) |x| {
            if (std.mem.eql(u8, x.name, name)) break;
        } else {
            // one entry that doesn't read as a card doesn't hide the
            // others; a store that can't be read is the list's error
            const four = (lastFour(ctx, name) catch |e| switch (e) {
                error.NotACard => "????".*,
                else => return e,
            }) orelse continue;
            try out.append(a, .{ .name = try a.dupe(u8, name), .last_four = four });
        }
    }
    return out.items;
}

/// `keygate card remove`, once the terminal has been checked: the card's
/// name typed again, then the removal, under the wallets' lock; logged.
pub fn removeAsked(ctx: wallets.Ctx, a: Allocator, name: []const u8, typed: []const u8) !wallets.Asked {
    if (!rules.validCardName(name)) return error.NotACardName;
    var held = try wallets.lockWallets(ctx);
    defer held.close(ctx.io);
    var nb: [64]u8 = undefined;
    const sn = rules.cardStoreName(&nb, name);
    // there, even if it doesn't read as a card
    const v = (try ctx.store.get(ctx.io, ctx.gpa, sn)) orelse return .{ .refused = try std.fmt.allocPrint(a, "no card is stored as {s}", .{name}) };
    std.crypto.secureZero(u8, v);
    ctx.gpa.free(v);
    if (!std.mem.eql(u8, typed, name)) return .{ .refused = "that isn't the card's name; nothing removed" };
    if (!try ctx.store.remove(ctx.io, sn)) return .{ .refused = "the card is gone" };
    try logLine(ctx, name, "remove");
    return .{ .done = "" };
}

// ---- tests ----

const tt = std.testing;

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    dir: std.testing.TmpDir,
    ctx: wallets.Ctx,
    number: [16]u8 = "4242424242424242".*,
    csc: [3]u8 = "123".*,
    holder: [10]u8 = "A N OWNER ".*,

    fn init(fx: *Fx) !void {
        fx.* = .{ .arena = .init(tt.allocator), .dir = tt.tmpDir(.{}), .ctx = undefined };
        const a = fx.arena.allocator();
        const root = try fx.dir.dir.realPathFileAlloc(tt.io, ".", a);
        fx.ctx = .{
            .gpa = tt.allocator,
            .io = tt.io,
            .store = .{ .dir = try std.fs.path.join(a, &.{ root, "store" }) },
            .log_path = try std.fs.path.join(a, &.{ root, "log.jsonl" }),
            .now = 1_797_033_600 + 3600, // 2026-12-14T01:00:00Z
        };
    }

    fn deinit(fx: *Fx) void {
        fx.dir.cleanup();
        fx.arena.deinit();
    }

    fn card(fx: *Fx) Stored {
        return .{ .number = &fx.number, .exp_month = 6, .exp_year = 2030, .csc = &fx.csc, .holder = fx.holder[0..9] };
    }

    fn logText(fx: *Fx) ![]const u8 {
        return fx.dir.dir.readFileAlloc(tt.io, "log.jsonl", fx.arena.allocator(), .limited(1 << 20)) catch |e| if (e == error.FileNotFound) "" else return e;
    }
};

test "luhn" {
    try tt.expect(luhnOk("4242424242424242"));
    try tt.expect(!luhnOk("4242424242424241"));
    // 12 digits: too short for a card, though its digit checks out
    try tt.expect(!luhnOk("424242424242"));
    try tt.expect(!luhnOk("42424242424242424242"));
    try tt.expect(!luhnOk("4242 4242 4242 4242"));
    try tt.expect(!luhnOk(""));
}

test "a card is stored once and comes back whole" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try tt.expect(try load(fx.ctx, "shop") == null);
    try tt.expect(try lastFour(fx.ctx, "shop") == null);
    try tt.expectEqual(.added, try add(fx.ctx, "shop", fx.card()));
    var got = (try load(fx.ctx, "shop")).?;
    defer got.free(fx.ctx.gpa);
    try tt.expectEqualStrings("4242424242424242", got.number);
    try tt.expectEqual(6, got.exp_month);
    try tt.expectEqual(2030, got.exp_year);
    try tt.expectEqualStrings("123", got.csc);
    try tt.expectEqualStrings("A N OWNER", got.holder);
    try tt.expectEqualStrings("4242", &(try lastFour(fx.ctx, "shop")).?);
    // never over one that is stored
    var other = fx.card();
    other.csc = @constCast("999");
    try tt.expectEqual(.exists, try add(fx.ctx, "shop", other));
    var again = (try load(fx.ctx, "shop")).?;
    defer again.free(fx.ctx.gpa);
    try tt.expectEqualStrings("123", again.csc);
    // the store keeps it as JSON under card-NAME
    var d = try fx.dir.dir.openDir(tt.io, "store", .{});
    defer d.close(tt.io);
    const raw = try d.readFileAlloc(tt.io, "card-shop", fx.arena.allocator(), .limited(4096));
    try tt.expectEqualStrings("{\"number\":\"4242424242424242\",\"exp_month\":6,\"exp_year\":2030,\"csc\":\"123\",\"name\":\"A N OWNER\"}", raw);
    // the log names the card, never what is on it
    const log = try fx.logText();
    try tt.expectEqual(1, std.mem.count(u8, log, "\"card\":\"shop\",\"action\":\"add\"}"));
    for ([_][]const u8{ "4242", "123", "OWNER", "2030" }) |s| try tt.expect(std.mem.indexOf(u8, log, s) == null);
    // and the list finds it there
    const cards = try list(fx.ctx, fx.arena.allocator());
    try tt.expectEqual(1, cards.len);
    try tt.expectEqualStrings("shop", cards[0].name);
    try tt.expectEqualStrings("4242", &cards[0].last_four);
}

test "what isn't a card is not stored" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var c = fx.card();
    var bad_number = "4242424242424241".*;
    c.number = &bad_number;
    try tt.expectError(error.NotACard, add(fx.ctx, "shop", c));
    c = fx.card();
    c.exp_month = 13;
    try tt.expectError(error.NotACard, add(fx.ctx, "shop", c));
    c = fx.card();
    var short = "12".*;
    c.csc = &short;
    try tt.expectError(error.NotACard, add(fx.ctx, "shop", c));
    c = fx.card();
    c.holder = fx.holder[0..0];
    try tt.expectError(error.NotACard, add(fx.ctx, "shop", c));
    try tt.expect(try load(fx.ctx, "shop") == null);
}

test "remove needs the card's name typed back" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    try expectIn((try removeAsked(fx.ctx, a, "shop", "shop")).refused, "no card is stored as shop");
    _ = try add(fx.ctx, "shop", fx.card());
    try expectIn((try removeAsked(fx.ctx, a, "shop", "sohp")).refused, "isn't the card's name");
    try tt.expect(try lastFour(fx.ctx, "shop") != null);
    _ = (try removeAsked(fx.ctx, a, "shop", "shop")).done;
    try tt.expect(try load(fx.ctx, "shop") == null);
    try expectIn(try fx.logText(), "\"card\":\"shop\",\"action\":\"remove\"}");
    // a card removed is listed no more; one added again is listed once
    try tt.expectEqual(0, (try list(fx.ctx, a)).len);
    _ = try add(fx.ctx, "spare", fx.card());
    _ = try add(fx.ctx, "shop", fx.card());
    const cards = try list(fx.ctx, a);
    try tt.expectEqual(2, cards.len);
    try tt.expectEqualStrings("shop", cards[0].name);
    try tt.expectEqualStrings("spare", cards[1].name);
}

test "the list goes on past an entry that doesn't read as a card, shown with ????" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    _ = try add(fx.ctx, "shop", fx.card());
    _ = try add(fx.ctx, "spare", fx.card());
    // the shop's entry, overwritten with what isn't a card
    var nb: [64]u8 = undefined;
    const sn = rules.cardStoreName(&nb, "shop");
    try tt.expect(try fx.ctx.store.remove(tt.io, sn));
    try tt.expectEqual(.added, try fx.ctx.store.add(tt.io, sn, "not a card"));
    const cards = try list(fx.ctx, a);
    try tt.expectEqual(2, cards.len);
    try tt.expectEqualStrings("shop", cards[0].name);
    try tt.expectEqualStrings("????", &cards[0].last_four);
    try tt.expectEqualStrings("spare", cards[1].name);
    try tt.expectEqualStrings("4242", &cards[1].last_four);
}

test "a store that can't be read is the list's error, not every card shown with ????" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    _ = try add(fx.ctx, "shop", fx.card());
    _ = try add(fx.ctx, "spare", fx.card());
    // the store's folder is a file now: nothing in it can be read
    var ctx = fx.ctx;
    ctx.store = .{ .dir = ctx.log_path };
    try tt.expectError(error.StoreFailed, list(ctx, a));
}

test "core dumps are off once noCoreDumps has run" {
    noCoreDumps();
    switch (@import("builtin").os.tag) {
        .linux => {
            try tt.expectEqual(0, std.os.linux.prctl(@intFromEnum(std.os.linux.PR.GET_DUMPABLE), 0, 0, 0, 0));
            try tt.expectEqual(0, (try std.posix.getrlimit(.CORE)).max);
        },
        .macos => try tt.expectEqual(0, (try std.posix.getrlimit(.CORE)).max),
        else => return error.SkipZigTest,
    }
}

test "the expiry: through the end of its month" {
    const dec_2026 = 1_797_033_600; // 2026-12-14
    try tt.expect(!expired(12, 2026, dec_2026));
    try tt.expect(expired(11, 2026, dec_2026));
    try tt.expect(!expired(1, 2027, dec_2026));
    try tt.expect(expired(12, 2025, dec_2026));
}

fn expectIn(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("\n--- wanted ---\n{s}\n--- in ---\n{s}\n", .{ want, text });
        return error.TestExpectedIn;
    }
}

test "the list goes on past a log line longer than the reader's buffer" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    _ = try add(fx.ctx, "shop", fx.card());
    const pad = try a.alloc(u8, 70 * 1024);
    @memset(pad, 'x');
    const old = try Io.Dir.cwd().readFileAlloc(tt.io, fx.ctx.log_path, a, .limited(1 << 20));
    const long = try std.fmt.allocPrint(a, "{{\"time\":\"2026-12-01T00:00:00Z\",\"key\":\"svc\",\"reason\":\"{s}\"}}\n", .{pad});
    try Io.Dir.cwd().writeFile(tt.io, .{ .sub_path = fx.ctx.log_path, .data = try std.mem.concat(a, u8, &.{ long, old }) });
    _ = try add(fx.ctx, "spare", fx.card());
    const cards = try list(fx.ctx, a);
    try tt.expectEqual(2, cards.len);
    try tt.expectEqualStrings("shop", cards[0].name);
    try tt.expectEqualStrings("spare", cards[1].name);
}
