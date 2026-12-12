//! The shape of the agent's replies, counted: how long, how they open
//! and end, and what formatting they carry (`state/replies.json`).
//!
//! Numbers only, by pattern, with no model: nothing of a reply's text is
//! kept. It is there so that a change to how the agent is told to write
//! can be seen in what it then writes (`/record`). The patterns for
//! openers and offers are English.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const Io = std.Io;

/// What one reply looks like.
pub const Shape = struct {
    words: u32 = 0,
    /// Opens by praising the question or announcing its own willingness.
    opener: bool = false,
    /// Ends by offering a further step.
    ends_offer: bool = false,
    /// Ends on a question (an offer put as a question is both).
    ends_question: bool = false,
    list: bool = false,
    bold: bool = false,
    heading: bool = false,
    emoji: bool = false,
    exclaim: bool = false,
    /// Harness took filler off it before it was posted (tidy.zig).
    tidied: bool = false,
};

const openers = [_][]const u8{ "great question", "good question", "excellent question", "great point", "good point", "excellent", "great,", "great!", "absolutely", "certainly", "of course", "sure,", "sure!", "sure thing", "you're right", "you are right", "you're absolutely", "you are absolutely", "i'd be happy", "i would be happy", "happy to", "i'm happy to", "thanks for", "thank you for", "what a ", "that's a great", "that's a good", "that is a great", "i understand", "i apologize", "i'm sorry", "sorry for", "no problem", "got it" };

const offers = [_][]const u8{ "would you like", "do you want me to", "want me to", "shall i", "should i also", "let me know if", "let me know when", "let me know how", "if you'd like", "if you would like", "if you want, i", "i can also", "feel free to", "happy to help", "just say the word", "i hope this helps", "hope that helps" };

fn lowerStarts(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn lowerHas(text: []const u8, needle: []const u8) bool {
    if (needle.len > text.len) return false;
    var i: usize = 0;
    while (i + needle.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// The last sentence of `text`: from after the last sentence end or line
/// break before its final character.
fn lastSentence(text: []const u8) []const u8 {
    if (text.len < 2) return text;
    var i: usize = text.len - 1;
    while (i > 0) : (i -= 1) {
        const c = text[i - 1];
        if (c == '\n') return text[i..];
        if ((c == '.' or c == '!' or c == '?') and text[i] == ' ') return text[i..];
    }
    return text;
}

pub fn measure(text_in: []const u8) Shape {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    var s: Shape = .{};
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |_| s.words +|= 1;
    if (text.len == 0) return s;
    for (openers) |o| {
        if (lowerStarts(text, o)) s.opener = true;
    }
    const last = lastSentence(text);
    for (offers) |o| {
        if (lowerHas(last, o)) s.ends_offer = true;
    }
    s.ends_question = text[text.len - 1] == '?';
    s.bold = std.mem.indexOf(u8, text, "**") != null;
    s.exclaim = std.mem.indexOfScalar(u8, text, '!') != null;
    var items: u32 = 0;
    var in_code = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, l, "```")) {
            in_code = !in_code;
            continue;
        }
        if (in_code or l.len < 2) continue;
        if (l[0] == '#' and (l[1] == ' ' or l[1] == '#')) s.heading = true;
        if ((l[0] == '-' or l[0] == '*') and l[1] == ' ') items += 1;
        if (std.mem.startsWith(u8, l, "\u{2022} ")) items += 1;
        var d: usize = 0;
        while (d < l.len and std.ascii.isDigit(l[d])) d += 1;
        if (d > 0 and d + 1 < l.len and (l[d] == '.' or l[d] == ')') and l[d + 1] == ' ') items += 1;
    }
    s.list = items >= 2;
    // pictographs: U+1F000 and up, and the older symbols U+2600 to U+27BF
    var i: usize = 0;
    while (i + 2 < text.len) : (i += 1) {
        if (text[i] == 0xF0 and text[i + 1] == 0x9F) s.emoji = true;
        if (text[i] == 0xE2 and text[i + 1] >= 0x98 and text[i + 1] <= 0x9E) s.emoji = true;
    }
    return s;
}

/// The counts over every reply measured.
pub const Tally = struct {
    /// The owner's day the count began; 0: nothing counted yet.
    since: i64 = 0,
    replies: u64 = 0,
    words: u64 = 0,
    opener: u64 = 0,
    ends_offer: u64 = 0,
    ends_question: u64 = 0,
    list: u64 = 0,
    bold: u64 = 0,
    heading: u64 = 0,
    emoji: u64 = 0,
    exclaim: u64 = 0,
    tidied: u64 = 0,
};

const counted = [_][]const u8{ "replies", "words", "opener", "ends_offer", "ends_question", "list", "bold", "heading", "emoji", "exclaim", "tidied" };

pub const Store = struct {
    io: Io,
    path: []const u8,
    tally: Tally = .{},
    mutex: Io.Mutex = .init,

    /// Reads the counts (`path` is kept, not copied). None yet, or a file
    /// that does not read: nothing counted.
    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) Store {
        var s: Store = .{ .io = io, .path = path };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096)) catch return s;
        const v = jv.parse(a, std.mem.trim(u8, file, " \t\r\n")) orelse return s;
        s.tally.since = jv.int(jv.get(v, "since")) orelse return s;
        inline for (counted) |name| @field(s.tally, name) = @intCast(@max(0, jv.int(jv.get(v, name)) orelse 0));
        return s;
    }

    fn save(s: *Store) !void {
        var buf: [512]u8 = undefined;
        const t = s.tally;
        const text = try std.fmt.bufPrint(&buf, "{{\"since\":{d},\"replies\":{d},\"words\":{d},\"opener\":{d},\"ends_offer\":{d},\"ends_question\":{d},\"list\":{d},\"bold\":{d},\"heading\":{d},\"emoji\":{d},\"exclaim\":{d},\"tidied\":{d}}}\n", .{ t.since, t.replies, t.words, t.opener, t.ends_offer, t.ends_question, t.list, t.bold, t.heading, t.emoji, t.exclaim, t.tidied });
        if (std.fs.path.dirname(s.path)) |dir| try Io.Dir.cwd().createDirPath(s.io, dir);
        try util.writeReplaceOwnerOnly(s.io, s.path, text);
    }

    /// One more reply, on the owner's day `day`.
    pub fn add(s: *Store, sh: Shape, day: i64) !void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.tally.since == 0) s.tally.since = day;
        s.tally.replies += 1;
        s.tally.words += sh.words;
        inline for (.{ "opener", "ends_offer", "ends_question", "list", "bold", "heading", "emoji", "exclaim", "tidied" }) |name| {
            if (@field(sh, name)) @field(s.tally, name) += 1;
        }
        try s.save();
    }

    pub fn now(s: *Store) Tally {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.tally;
    }
};

/// The counts for `/record`.
pub fn line(a: std.mem.Allocator, t: Tally) ![]const u8 {
    if (t.replies == 0) return "Its replies: none counted yet.\n";
    var tb: [20]u8 = undefined;
    return std.fmt.allocPrint(a, "Its replies since {s}: {d}, {d} words on average. Opening with praise or an acknowledgement: {d}. Ending on an offer: {d}; on a question: {d}. With a list: {d}; bold: {d}; a heading: {d}; an emoji: {d}; an exclamation mark: {d}. Tidied by harness before posting: {d}. (Counted as the model wrote them, by pattern; openers and offers in English only.)\n", .{ util.isoTime(&tb, t.since * 86400)[0..10], t.replies, (t.words + t.replies / 2) / t.replies, t.opener, t.ends_offer, t.ends_question, t.list, t.bold, t.heading, t.emoji, t.exclaim, t.tidied });
}

// ---- tests ----

const testing = std.testing;

test "a_replys_shape_is_its_length_how_it_opens_and_ends_and_its_formatting" {
    const plain = measure("The refund arrived on Monday: 412 EUR. Nothing else is open.");
    try testing.expectEqual(Shape{ .words = 11 }, plain);
    const slop = measure("Great question! Here is what I found:\n\n## Summary\n- **Refund**: arrived\n- Hotel: booked \u{1F389}\n\nWould you like me to check the dates as well?");
    try testing.expectEqual(Shape{ .words = 26, .opener = true, .ends_offer = true, .ends_question = true, .list = true, .bold = true, .heading = true, .emoji = true, .exclaim = true }, slop);
    // an offer that is no question, and a question that is no offer
    try testing.expect(measure("Done. Let me know if you need anything else.").ends_offer);
    try testing.expect(!measure("Done. Let me know if you need anything else.").ends_question);
    const q = measure("Two flights fit. Morning or evening?");
    try testing.expect(q.ends_question and !q.ends_offer);
    // an offer in the middle is not how it ends
    try testing.expect(!measure("You asked: would you like tea. I said yes.").ends_offer);
    // openers, whatever the case; a word that only starts alike is none
    try testing.expect(measure("You're absolutely right, the date was wrong.").opener);
    try testing.expect(measure("CERTAINLY. It is done.").opener);
    try testing.expect(!measure("Surely not: the bank is closed.").opener);
    try testing.expect(!measure("Greater Poland is a region.").opener);
    // one dash line is no list; numbered lines are; code is not read
    try testing.expect(!measure("- one thing").list);
    try testing.expect(measure("1. first\n2. second").list);
    const code = measure("Run this:\n```\n# a comment\n- a\n- b\n```");
    try testing.expect(!code.list and !code.heading);
    try testing.expect(measure("Sunny \u{2600} today.").emoji);
    try testing.expectEqual(Shape{}, measure("  \n"));
}

test "the_counts_of_replies_add_up_are_kept_in_the_file_and_read_as_a_line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "state", "replies.json" });
    {
        var s = Store.load(testing.allocator, testing.io, path);
        try testing.expectEqualStrings("Its replies: none counted yet.\n", try line(a, s.now()));
        try s.add(measure("Great question! Would you like more?"), 20798);
        try s.add(measure("The refund arrived on Monday."), 20799);
        try s.add(measure("- a\n- b"), 20799);
    }
    var s = Store.load(testing.allocator, testing.io, path);
    try testing.expectEqual(Tally{ .since = 20798, .replies = 3, .words = 15, .opener = 1, .ends_offer = 1, .ends_question = 1, .list = 1, .exclaim = 1 }, s.now());
    try testing.expectEqualStrings("Its replies since 2026-12-11: 3, 5 words on average. Opening with praise or an acknowledgement: 1. Ending on an offer: 1; on a question: 1. With a list: 1; bold: 0; a heading: 0; an emoji: 0; an exclamation mark: 1. Tidied by harness before posting: 0. (Counted as the model wrote them, by pattern; openers and offers in English only.)\n", try line(a, s.now()));
    // a file that is not the counts reads as none
    try util.writeReplace(testing.io, path, "not json");
    var none = Store.load(testing.allocator, testing.io, path);
    try testing.expectEqual(Tally{}, none.now());
}

test "any_bytes_can_be_measured" {
    var prng: std.Random.DefaultPrng = .init(0x5a9e);
    const rnd = prng.random();
    var raw: [300]u8 = undefined;
    for (0..20000) |_| {
        const n = rnd.uintLessThan(usize, raw.len);
        rnd.bytes(raw[0..n]);
        // more of what the patterns look at
        for (raw[0..n]) |*c| {
            if (rnd.uintLessThan(u8, 4) == 0) c.* = "\n#-*`.!? 1)\xf0\x9f\xe2\x98"[rnd.uintLessThan(usize, 16)];
        }
        const s = measure(raw[0..n]);
        try testing.expect(s.words <= n);
    }
    // a very long reply
    const long = try testing.allocator.alloc(u8, 2 << 20);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    for (0..long.len / 7) |i| long[i * 7] = ' ';
    try testing.expect(measure(long).words > 100000);
}
