//! The first step of a small model's turn (`[provider NAME] small = on`).
//!
//! A model on a home computer reads thirty tools slowly, chooses badly
//! among them, and says it did things it never called a tool for. So its
//! turn starts with a short list of the usual actions, and it answers
//! with one letter. It is asked twice, the second time with the list
//! turned round, and the shares it gives the letters are averaged: an
//! action's place in the list decides nothing. When one is clear, the
//! next request carries that action's few fields and must fill them in
//! (one with none is called at once). When none is clear, the model asks
//! the owner which they mean. What the list doesn't have goes on as any
//! other turn, with every tool.
//!
//! Only the asking is different. What comes of it is a call of harness's
//! own tool, and the gate decides on it as on any call.

const std = @import("std");
const config = @import("config.zig");
const jv = @import("jv.zig");
const model = @import("model.zig");
const reminders = @import("reminders.zig");
const triggers = @import("triggers.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;

/// An action is sure from this share (0 to 1) of the two answers' mean.
pub const sure = 0.55;

/// A longer message (a pasted text) is no short request: it goes on as
/// any other turn.
pub const max_message = 1500;

pub const Row = struct {
    /// Its name in the log.
    id: []const u8,
    /// What the model reads.
    line: []const u8,
    /// The same in a question to the owner: "shall I …, or …?"
    ask: []const u8 = "",
    /// The tool it calls; "": none.
    tool: []const u8 = "",
    /// The tool's `action`; "": it takes none.
    action: []const u8 = "",
    /// The fields the model fills in, as a JSON schema's properties; "":
    /// none, so the call is made without asking.
    fields: []const u8 = "",
    required: []const u8 = "",
    /// How the fields become the tool's input.
    form: Form = .same,
};

const Form = enum { same, medicine, upkeep, away, reminder };

const clock = "\"type\":\"string\",\"pattern\":\"^([01][0-9]|2[0-3]):[0-5][0-9]$\"";
const things = "\"items\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"string\"},\"description\":\"the things, one each, without words around them\"}";
const reminder_fields = "\"say\":{\"type\":\"string\",\"description\":\"what to remind the owner of, short, in the owner's language, without the time\"}," ++
    "\"at\":{" ++ clock ++ ",\"description\":\"the time as it was said, HH:MM: \\\"at 7\\\" is 07:00, \\\"seven in the evening\\\" is 19:00, \\\"wpół do siódmej\\\" and \\\"halb sieben\\\" are 06:30\"}," ++
    "\"minutes_before\":{\"type\":\"integer\",\"description\":\"only when they want to be told ahead of that time: \\\"an hour before\\\" is 60, \\\"ten minutes earlier\\\" is 10; else 0\"}," ++
    "\"when\":{\"type\":\"string\",\"enum\":[\"once\",\"regularly\"]}," ++
    "\"days\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"string\",\"enum\":[\"today\",\"tomorrow\",\"mon\",\"tue\",\"wed\",\"thu\",\"fri\",\"sat\",\"sun\"]},\"description\":\"the day, as it was said: tomorrow stays tomorrow, a weekday is that weekday; for something regular all its days (every weekday: mon, tue, wed, thu, fri)\"}," ++
    "\"date\":{\"type\":\"string\",\"description\":\"only when a date was said: YYYY-MM-DD\"}";
const reminder_line = "set a reminder, an alarm or something regular the owner asks to be told at a time";
const schedule_line = "say which reminders are set";

/// The list. Two rows with one id are the owner's tool and a household
/// member's: a run has one of them.
pub const rows = [_]Row{
    .{ .id = "list_show", .line = "say what is on the shopping list", .ask = "read out the shopping list", .tool = "household", .action = "list_show" },
    .{ .id = "list_add", .line = "put something on the shopping list (also when something has run out)", .ask = "put it on the shopping list", .tool = "household", .action = "list_add", .fields = things, .required = "\"items\"" },
    .{ .id = "list_remove", .line = "take something off the shopping list (bought, or not needed)", .ask = "take it off the shopping list", .tool = "household", .action = "list_remove", .fields = things, .required = "\"items\"" },
    .{ .id = "meds_show", .line = "say which medicines are due", .ask = "say which medicines are due", .tool = "household", .action = "meds_show" },
    .{ .id = "meds_add", .line = "keep a medicine and the times it is taken", .ask = "keep the medicine and its times", .tool = "household", .action = "meds_add", .form = .medicine, .fields = "\"medicine\":{\"type\":\"string\",\"description\":\"its name\"},\"times\":{\"type\":\"array\",\"minItems\":1,\"items\":{" ++ clock ++ "},\"description\":\"the times of day it is taken, HH:MM\"}", .required = "\"medicine\",\"times\"" },
    .{ .id = "parcels_show", .line = "say where the parcels are", .ask = "say where the parcels are", .tool = "household", .action = "parcels_show" },
    .{ .id = "parcel_track", .line = "start following a parcel, its number is given", .ask = "start following this parcel", .tool = "household", .action = "parcel_track", .fields = "\"text\":{\"type\":\"string\",\"description\":\"the carrier, then the number (for example: GLS 12345678901)\"}", .required = "\"text\"" },
    .{ .id = "upkeep_show", .line = "say when a service, an insurance or a filter is due", .ask = "say when it is due", .tool = "household", .action = "upkeep_show" },
    .{ .id = "upkeep_add", .line = "note that a service, an insurance or a filter comes round every year or every few months", .ask = "note how often it comes round", .tool = "household", .action = "upkeep_add", .form = .upkeep, .fields = "\"name\":{\"type\":\"string\",\"description\":\"what comes round, in the owner's language, without how often\"},\"every_months\":{\"type\":\"integer\",\"description\":\"how many months between: a year is 12, half a year 6; 0 when it only ends once\"},\"ends\":{\"type\":\"string\",\"description\":\"only when an end date was said: YYYY-MM-DD\"}", .required = "\"name\",\"every_months\"" },
    .{ .id = "away_on", .line = "the owner is leaving home for a while", .ask = "switch away mode on", .tool = "household", .action = "away_on", .form = .away, .fields = "\"back\":{\"type\":\"string\",\"enum\":[\"not said\",\"today\",\"tomorrow\",\"mon\",\"tue\",\"wed\",\"thu\",\"fri\",\"sat\",\"sun\"],\"description\":\"the day the owner is back; away for two days from Monday is back on Wednesday\"},\"date\":{\"type\":\"string\",\"description\":\"only when a date was said: YYYY-MM-DD\"},\"time\":{" ++ clock ++ ",\"description\":\"only when a time of day was said: an evening is 20:00, a morning 09:00\"}", .required = "\"back\"" },
    .{ .id = "away_off", .line = "the owner is back home", .ask = "switch away mode off", .tool = "household", .action = "away_off" },
    .{ .id = "people_show", .line = "look up a person: birthday, phone, email", .ask = "look the person up", .tool = "people", .action = "show", .fields = "\"name\":{\"type\":\"string\",\"description\":\"the name or the relation, as the owner calls the person\"}", .required = "\"name\"" },
    .{ .id = "people_note", .line = "write down a person's birthday, phone or email", .ask = "write it down with the person", .tool = "people", .action = "note", .fields = "\"name\":{\"type\":\"string\",\"description\":\"the person\"},\"field\":{\"type\":\"string\",\"enum\":[\"called\",\"relation\",\"birthday\",\"anniversary\",\"email\",\"phone\"]},\"value\":{\"type\":\"string\",\"description\":\"the fact; a birthday as MM-DD, or YYYY-MM-DD with its year\"}", .required = "\"name\",\"field\",\"value\"" },
    .{ .id = "remember", .line = "keep a fact, a wish or a rule the owner just told, about themselves or somebody else", .ask = "keep it in mind", .tool = "remember", .fields = "\"text\":{\"type\":\"string\",\"description\":\"the fact or wish as one short sentence, in the owner's language\"}", .required = "\"text\"" },
    .{ .id = "recall", .line = "look up what is known about the owner", .ask = "look in what is known about the owner", .tool = "recall", .fields = "\"query\":{\"type\":\"string\",\"description\":\"the words to look for\"}", .required = "\"query\"" },
    .{ .id = "history", .line = "find what was said in an earlier conversation", .ask = "look in earlier conversations", .tool = "history", .fields = "\"words\":{\"type\":\"string\",\"description\":\"one or two words the earlier message must have\"}", .required = "\"words\"" },
    .{ .id = "remind", .line = reminder_line, .ask = "set a reminder", .tool = "trigger", .action = "add", .form = .reminder, .fields = reminder_fields, .required = "\"say\",\"at\",\"minutes_before\",\"when\",\"days\"" },
    .{ .id = "remind", .line = reminder_line, .ask = "set a reminder", .tool = "reminder", .action = "add", .form = .reminder, .fields = reminder_fields, .required = "\"say\",\"at\",\"minutes_before\",\"when\",\"days\"" },
    .{ .id = "schedule_show", .line = schedule_line, .ask = "say which reminders are set", .tool = "trigger", .action = "list" },
    .{ .id = "schedule_show", .line = schedule_line, .ask = "say which reminders are set", .tool = "reminder", .action = "list" },
    .{ .id = "search", .line = "look something up on the web: news, weather, opening hours, prices, results", .ask = "search the web", .tool = "search", .fields = "\"query\":{\"type\":\"string\",\"description\":\"the words to search the web for\"}", .required = "\"query\"" },
    .{ .id = "fetch", .line = "read the web page at the address given (https://...)", .ask = "read that web page", .tool = "fetch", .fields = "\"url\":{\"type\":\"string\",\"description\":\"the address\"}", .required = "\"url\"" },
    .{ .id = "read_file", .line = "read a file", .ask = "read the file", .tool = "read_file", .fields = "\"path\":{\"type\":\"string\",\"description\":\"the file\"}", .required = "\"path\"" },
    .{ .id = "write_file", .line = "write a file", .ask = "write a file", .tool = "write_file", .fields = "\"path\":{\"type\":\"string\",\"description\":\"the file\"},\"content\":{\"type\":\"string\",\"description\":\"what to write in it\"}", .required = "\"path\",\"content\"" },
    .{ .id = chat, .line = "only answer: greetings, thanks, sums, translations, writing a text" },
    .{ .id = other, .line = "anything else: several steps, comparing, planning, or a tool that is not in this list" },
};
const chat = "chat";
const other = "other";

/// The rows a run with the tools `defs` has, in order; at most 26 (a
/// letter each).
pub fn offered(a: Allocator, defs: []const model.ToolDef) ![]const *const Row {
    var out: std.ArrayList(*const Row) = .empty;
    next: for (&rows) |*row| {
        for (out.items) |o| if (std.mem.eql(u8, o.id, row.id)) continue :next;
        const has = row.tool.len == 0 or for (defs) |d| {
            if (std.mem.eql(u8, d.name, row.tool)) break true;
        } else false;
        if (has) try out.append(a, row);
    }
    std.debug.assert(out.items.len <= 26);
    return out.items;
}

/// What the first step's two requests carry besides the usual: the shares
/// of the answer's letters, and no thinking before it (as llama.cpp and
/// vLLM are told, and as Ollama is; each passes the other's over).
pub const no_thinking = "\"chat_template_kwargs\":{\"enable_thinking\":false},\"reasoning_effort\":\"none\"";
pub const pick_members = "\"temperature\":0,\"logprobs\":true,\"top_logprobs\":20," ++ no_thinking;
/// The short requests that name a language and write an answer.
pub const tell_members = "\"temperature\":0," ++ no_thinking;
/// And the request that fills the fields in: the call must be made.
pub const call_members = "\"temperature\":0,\"tool_choice\":\"required\"," ++ no_thinking;

/// The instructions of a first step; `turned`: with the list turned round.
pub fn question(a: Allocator, list: []const *const Row, turned: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "You are the first step of a home assistant. The owner says something, in any language. Choose the one action that fits it best.\n\nActions:\n");
    for (0..list.len) |i| try out.print(a, "{c}: {s}\n", .{ letter(i), list[at(list.len, i, turned)].line });
    try out.appendSlice(a, "\nAnswer with the action's letter only.");
    return out.items;
}

fn letter(i: usize) u8 {
    return 'A' + @as(u8, @intCast(i));
}

/// The row letter `i` stands for.
fn at(n: usize, i: usize, turned: bool) usize {
    return if (turned) n - 1 - i else i;
}

/// The owner's message for a step that doesn't get the conversation: with
/// what was said just before it, when something was.
pub fn message(a: Allocator, text: []const u8, before: ?Before) ![]const u8 {
    const b = before orelse return text;
    return std.fmt.allocPrint(a, "Just before, the owner said: \"{s}\" and the assistant answered: \"{s}\"\n\nNow the owner says: {s}", .{ b.asked, b.answered, text });
}
pub const Before = struct {
    asked: []const u8,
    answered: []const u8,

    /// Whether the time `minute` (of a day) stands in either: "8:00".
    fn has(b: Before, minute: i64) bool {
        if (minute < 0 or minute >= 1440) return false;
        const m: u32 = @intCast(minute);
        var tb: [5]u8 = undefined;
        const time = std.fmt.bufPrint(&tb, "{d}:{d:0>2}", .{ m / 60, m % 60 }) catch unreachable;
        for ([_][]const u8{ b.asked, b.answered }) |text| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, text, from, time)) |i| : (from = i + 1) {
                // not the end of another hour, "18:00"; "08:00" is this one
                const d = i > 0 and std.ascii.isDigit(text[i - 1]) and text[i - 1] != '0';
                if (!d) return true;
            }
        }
        return false;
    }
};

/// What an answer could have begun with; from a server that doesn't say
/// (Ollama), the letter it gave: sure when both answers name one action.
pub fn begins(a: Allocator, reply: model.Reply) ![]const model.Likely {
    if (reply.first.len > 0) return reply.first;
    return a.dupe(model.Likely, &.{.{ .text = try reply.text(a), .logprob = 0 }});
}

/// Adds the shares an answer gave the rows' letters to `shares` (one per
/// row), half of the whole; false when it named none.
pub fn count(shares: []f64, turned: bool, first: []const model.Likely) bool {
    var got: [26]f64 = @splat(0);
    var sum: f64 = 0;
    for (first) |l| {
        const s = std.mem.trim(u8, l.text, " \n");
        if (s.len != 1 or s[0] < 'A' or s[0] - 'A' >= shares.len) continue;
        const i = s[0] - 'A';
        // the letter with and without a space before it: the likelier
        const p = @exp(l.logprob);
        if (p <= got[i]) continue;
        sum += p - got[i];
        got[i] = p;
    }
    if (sum <= 0) return false;
    for (0..shares.len) |i| shares[at(shares.len, i, turned)] += got[i] / sum / 2;
    return true;
}

pub const Picked = union(enum) {
    /// A tool's row.
    call: *const Row,
    /// An answer with no tool.
    say,
    /// Not clear: the two likeliest (the second none for "only answer").
    unsure: struct { *const Row, ?*const Row },
    /// Not in the list.
    other,
};

/// What the two answers' shares come to for `text`; `share`: the
/// likeliest row's.
pub fn decide(list: []const *const Row, shares: []f64, text: []const u8, share: *f64) Picked {
    // with an address in the message, reading it is meant, not a search
    if (std.mem.indexOf(u8, text, "://") != null) for (list) |row| if (std.mem.eql(u8, row.id, "fetch")) {
        for (list, shares) |x, *s| if (std.mem.eql(u8, x.id, "search")) {
            s.* = 0;
        };
    };
    var sum: f64 = 0;
    var best: usize = 0;
    var second: ?usize = null;
    for (shares, 0..) |s, i| {
        sum += s;
        if (i == 0) continue;
        if (s > shares[best]) {
            second = best;
            best = i;
        } else if (second == null or s > shares[second.?]) second = i;
    }
    share.* = if (sum > 0) shares[best] / sum else 0;
    const one = list[best];
    if (share.* >= sure) {
        if (std.mem.eql(u8, one.id, other)) return .other;
        return if (one.tool.len == 0) .say else .{ .call = one };
    }
    const two = list[second orelse return .other];
    if (std.mem.eql(u8, one.id, other) or std.mem.eql(u8, two.id, other)) return .other;
    if (one.tool.len == 0) return .{ .unsure = .{ two, null } };
    return .{ .unsure = .{ one, if (two.tool.len == 0) null else two } };
}

/// Said with an answer that has no tool: a small model tells the owner it
/// set a reminder when it only wrote so.
pub fn sayNote(a: Allocator, language: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "[note] Answer from what you know. Nothing was done, saved, set, sent or looked up for this answer: never say that it was. Speak to the owner in {s}.", .{language orelse "their language"});
}

/// The answer after a call, or a question back, is a short request of its
/// own: with the conversation before it a small model says that what it was
/// asked for is done, whatever the tool said. It is shown how instead of
/// told. The language is asked for first, by itself: beside an outcome in
/// English, or examples in Polish, a small model mistakes it.
pub const tell_system = "You write to the owner of a household for their assistant: one or two short sentences. Say only what the outcome says. What was not done or is not there is said so.";
pub const language_system = "You name the language a text is written in, with one English word: English, Polish, German, French or another.";

/// Asks which language the owner's words are in; an address in them says
/// nothing about it.
pub fn languageMessage(a: Allocator, said: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Text: \"");
    var words = std.mem.tokenizeAny(u8, util.cut(said, 400), " \t\r\n");
    var first = true;
    while (words.next()) |w| if (std.mem.indexOf(u8, w, "://") == null) {
        if (!first) try out.append(a, ' ');
        try out.appendSlice(a, w);
        first = false;
    };
    try out.appendSlice(a, "\"\n\nThe language this text is written in:");
    return out.items;
}

/// The language an answer names; null when it isn't one word.
pub fn languageOf(answer: []const u8) ?[]const u8 {
    const x = std.mem.trim(u8, answer, " .\r\n");
    if (x.len < 3 or x.len > 20) return null;
    for (x) |c| if (!std.ascii.isAlphabetic(c)) return null;
    return x;
}

/// How much of an outcome the answer is written from, in bytes.
pub const max_outcome = 6000;

/// `text`, harness's own, without the sentences that show a command
/// ("/upkeep add Boiler service every year adds one."): a small model
/// retells them as what happened.
fn withoutCommands(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const end = for (0..rest.len) |i| {
            if (rest[i] == '\n' or (rest[i] == ' ' and i > 0 and rest[i - 1] == '.')) break i + 1;
        } else rest.len;
        const one = rest[0..end];
        rest = rest[end..];
        const command = for (0..one.len) |i| {
            if (one[i] == '/' and (i == 0 or one[i - 1] == ' ') and i + 1 < one.len and std.ascii.isLower(one[i + 1])) break true;
        } else false;
        if (!command) try out.appendSlice(a, one);
    }
    const kept = std.mem.trimEnd(u8, out.items, " \n");
    return if (kept.len > 0) kept else text;
}

/// What came of `row`'s call, for the answer to it.
/// `local`: now, in the owner's time.
pub fn toldOf(a: Allocator, row: *const Row, said: []const u8, outcome: []const u8, failed: bool, language: ?[]const u8, local: i64) ![]const u8 {
    if (!failed and std.mem.eql(u8, row.id, "schedule_show")) {
        return told(a, said, try byDay(a, outcome, local), false, language);
    }
    if (!failed and row.form == .reminder) if (std.mem.indexOf(u8, outcome, applies)) |i|
        // without its name: a model read "20:00" out of the digits in one
        return told(a, said, try std.fmt.allocPrint(a, "the reminder is set. {s}", .{try std.mem.replaceOwned(u8, a, outcome[i + applies.len ..], ", no model call, says: ", ": ")}), false, language);
    const own = std.mem.eql(u8, row.tool, "household") or std.mem.eql(u8, row.tool, "people");
    return told(a, said, if (own) try withoutCommands(a, outcome) else outcome, failed, language);
}

const applies = "; it applies now. ";

/// What is set (`/triggers`' lines, or a member's reminders), a line for
/// each day of the week to come: a small model asked about tomorrow told of
/// today's and Friday's, and saw nothing on Friday in a list by name.
fn byDay(a: Allocator, list: []const u8, local: i64) ![]const u8 {
    if (std.mem.startsWith(u8, list, "No triggers.") or std.mem.startsWith(u8, list, "No reminders.")) return "Nothing is set.";
    const today = @divFloor(local, 86400);
    const now: i64 = @divFloor(@mod(local, 86400), 60);
    var timed: std.ArrayList(Timed) = .empty;
    // another day's, and what comes at no time of day
    var later: std.ArrayList(u8) = .empty;
    var loose: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |l| {
        const x = try timedOf(a, l, today) orelse {
            try loose.print(a, "\n- {s}", .{unmarked(l)});
            continue;
        };
        if (x.day != null and (x.day.? < today or x.day.? >= today + 7))
            try later.print(a, "\nLater: {s}", .{x.text})
        else
            try timed.append(a, x);
    }
    std.sort.insertion(Timed, timed.items, {}, Timed.sooner);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, set_by_day);
    for (0..7) |i| {
        const day = today + @as(i64, @intCast(i));
        var date: [20]u8 = undefined;
        try out.print(a, "\n{s}{s} {s}:", .{ switch (i) {
            0 => "Today, ",
            1 => "Tomorrow, ",
            else => "",
        }, day_names[util.weekday(day)], util.isoTime(&date, day * 86400)[0..10] });
        var n: usize = 0;
        for (timed.items) |x| {
            if (x.week & (@as(u7, 1) << util.weekday(day)) == 0 or (x.day != null and x.day.? != day) or (i == 0 and x.at <= now)) continue;
            try out.print(a, "{s} {d:0>2}:{d:0>2} {s}", .{ if (n > 0) ";" else "", x.at / 60, x.at % 60, x.what });
            n += 1;
        }
        if (n == 0) try out.appendSlice(a, " none");
    }
    try out.appendSlice(a, later.items);
    if (loose.items.len > 0) try out.print(a, "\nWith no time of day:{s}", .{loose.items});
    return out.items;
}

const set_by_day = "Reminders and alarms that are set:";

const Timed = struct {
    /// Minutes of the day.
    at: u16,
    /// Its one day, or null: every day of `week`.
    day: ?i64 = null,
    week: u7 = 0x7f,
    what: []const u8 = "",
    /// Its day, time and what, for a day further off.
    text: []const u8 = "",

    fn sooner(_: void, x: Timed, y: Timed) bool {
        return x.at < y.at;
    }
};

/// A trigger's line without who added it.
fn unmarked(line: []const u8) []const u8 {
    return line[0 .. std.mem.lastIndexOf(u8, line, "; added by ") orelse line.len];
}

/// A line of the list that comes at a time of day; null: another.
fn timedOf(a: Allocator, line: []const u8, today: i64) !?Timed {
    if (std.ascii.isDigit(line[0])) if (try memberTimed(a, line, today)) |x| return x;
    const from = (std.mem.indexOf(u8, line, "): ") orelse return null) + 3;
    const l = unmarked(line)[from..];
    if (!std.mem.startsWith(u8, l, "at ") or l.len < 8 or std.mem.endsWith(u8, l, "; paused")) return null;
    var x: Timed = .{ .at = config.parseClock(l[3..8]) catch return null };
    var rest = l[8..];
    if (std.mem.startsWith(u8, rest, " on ")) {
        rest = rest[4..];
        const once = "2026-12-24 (thu), once";
        if (rest.len >= once.len and std.mem.eql(u8, rest[16..once.len], ", once")) {
            const day = util.parseIso(try std.fmt.allocPrint(a, "{s}T00:00:00Z", .{rest[0..10]})) orelse return null;
            x.day = @divFloor(day, 86400);
            rest = rest[once.len..];
        } else {
            // "mon, fri, says: …": the days end at the first word that is none
            x.week = 0;
            while (dayAt(rest)) |i| {
                x.week |= @as(u7, 1) << i;
                rest = rest[@min(5, rest.len)..];
            }
            if (x.week == 0) return null;
        }
    }
    x.what = std.mem.trimStart(u8, rest, ", ");
    if (std.mem.startsWith(u8, x.what, "says: ")) x.what = x.what[6..];
    if (std.mem.startsWith(u8, x.what, "starts workflow med-")) x.what = "take medicine";
    x.text = try std.fmt.allocPrint(a, "{s}: {s}", .{ l[3 .. l.len - rest.len], x.what });
    return x;
}

/// The weekday `s` begins with, in a list of them.
fn dayAt(s: []const u8) ?u3 {
    if (s.len < 3 or !(s.len == 3 or std.mem.startsWith(u8, s[3..], ", "))) return null;
    return for (config.day_names, 0..) |d, i| {
        if (std.mem.eql(u8, s[0..3], d)) break @intCast(i);
    } else null;
}

/// "1. Thu 24 Dec 09:30: dentist"
fn memberTimed(a: Allocator, line: []const u8, today: i64) !?Timed {
    const dot = std.mem.indexOfNone(u8, line, "0123456789") orelse return null;
    if (!std.mem.startsWith(u8, line[dot..], ". ")) return null;
    const l = line[dot + 2 ..];
    for (0..7) |i| {
        const day = today + @as(i64, @intCast(i));
        const midnight = try reminders.whenText(a, day * 86400, .{ .fixed = 0 });
        const date = midnight[0 .. midnight.len - 5];
        if (!std.mem.startsWith(u8, l, date) or l.len < midnight.len + 2) continue;
        return .{ .at = config.parseClock(l[date.len..midnight.len]) catch return null, .day = day, .what = l[midnight.len + 2 ..] };
    }
    return .{ .at = 0, .day = today - 1, .text = l };
}

fn told(a: Allocator, said: []const u8, outcome: []const u8, failed: bool, language: ?[]const u8) ![]const u8 {
    const x = if (failed and std.mem.indexOf(u8, outcome, "denied by the owner") != null)
        said_no
    else if (!failed and std.mem.startsWith(u8, outcome, "saved as "))
        // `remember`'s: its number is nothing to the owner
        "kept in memory"
    else
        outcome;
    const y = util.cut(x, max_outcome);
    return std.fmt.allocPrint(a, "Owner: {s}\nOutcome: {s}{s}{s}\nWrite in {s}.", .{ said, if (failed) "NOT done: " else "", y, if (y.len < x.len) "\n(this is only its beginning)" else "", language orelse "the owner's language" });
}

const said_no = "the owner was asked, and said no";

/// Asks the owner which they mean, or whether they mean `one`.
pub fn which(a: Allocator, said: []const u8, one: *const Row, two: ?*const Row, language: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "Owner: {s}\nOutcome: nothing was done, it is not clear what they want. Ask: {s}{s}{s}?\nWrite in {s}.", .{ said, one.ask, if (two != null) ", or " else "", if (two) |x| x.ask else "", language orelse "the owner's language" });
}

/// The messages of that request: `last` after a few answers to go by, in
/// several languages so that none of them pulls the others to it.
pub fn tellMessages(a: Allocator, last: []const u8) ![]const model.Message {
    const buy = rowOf("list_add");
    const keep = rowOf("remember");
    const shown = [_][2][]const u8{
        .{ try told(a, "Put cheese on the list.", "Added cheese to shopping (4 items).", false, "English"), "Cheese is on the shopping list." },
        .{ try told(a, "Streich die Marmelade.", "Marmelade isn't on shopping.", false, "German"), "Marmelade steht nicht auf der Einkaufsliste." },
        .{ try told(a, "Save Eva's number: 500 600 700.", said_no, true, "English"), "I did not save Eva's number, because you said no." },
        .{ try which(a, "Kończy się chleb.", buy, keep, "Polish"), "Czy mam wpisać chleb na listę zakupów, czy tylko to zapamiętać?" },
        .{
            try told(a, "Quand est mon dentiste ?", set_by_day ++
                \\
                \\Today, Monday 2027-02-01: none
                \\Tomorrow, Tuesday 2027-02-02: 07:30 pain; 18:00 poubelles
                \\Wednesday 2027-02-03: none
                \\Thursday 2027-02-04: 10:15 dentiste
            , false, "French"),
            "Jeudi 4 février à 10h15.",
        },
        .{ try which(a, "The bread is running out.", buy, keep, "English"), "Shall I put bread on the shopping list, or just keep it in mind?" },
        .{ try told(a, "¿Cuánto hierven los huevos en sopa.md?", "Hervir la sopa 40 minutos. Hervir los huevos 9 minutos.", false, "Spanish"), "Nueve minutos." },
        .{ try told(a, "Take the salt and the jam off the list.", "Took salt off shopping (3 left). Jam isn't on shopping.", false, "English"), "Salt is off the shopping list. Jam was not on it." },
        .{
            try told(a, "Anything tomorrow?", set_by_day ++
                \\
                \\Today, Monday 2027-02-01: none
                \\Tomorrow, Tuesday 2027-02-02: 07:30 buy bread; 18:00 bins
                \\Wednesday 2027-02-03: none
                \\Thursday 2027-02-04: 10:15 dentist
            , false, "English"),
            "Yes, two: buy bread at 07:30 and the bins at 18:00.",
        },
    };
    const msgs = try a.alloc(model.Message, shown.len * 2 + 1);
    for (shown, 0..) |x, i| for (x, 0..) |text, k| {
        msgs[i * 2 + k] = .{ .role = if (k == 0) .user else .assistant, .blocks = try a.dupe(model.Block, &.{.{ .text = text }}) };
    };
    msgs[msgs.len - 1] = .{ .role = .user, .blocks = try a.dupe(model.Block, &.{.{ .text = last }}) };
    return msgs;
}

fn rowOf(id: []const u8) *const Row {
    for (&rows) |*r| if (std.mem.eql(u8, r.id, id)) return r;
    unreachable;
}

const corrected = " When the owner now corrects what was said just before, the new words count: a new time or day replaces the old one, and only what they leave out is taken from before. A correction such as \"an hour earlier\" is worked into the time itself, with minutes_before 0.";

/// The instructions of the request that fills in `row`'s fields; `local`:
/// now, in the owner's time.
pub fn callSystem(a: Allocator, row: *const Row, local: i64) ![]const u8 {
    var tb: [20]u8 = undefined;
    const now = util.isoTime(&tb, local);
    return std.fmt.allocPrint(a, "You are the assistant of a household. The owner said something, in any language. What is to be done: {s}. Do it with the one tool you have. Take names, things, days and times from what the owner said and keep them in the owner's own language; add nothing.{s}\nIt is {s} {s} {s}.", .{ row.line, if (row.form == .reminder) corrected else "", day_names[util.weekday(@divFloor(local, 86400))], now[0..10], now[11..16] });
}
const day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

/// `row`'s tool, with its own fields only.
pub fn toolDef(a: Allocator, row: *const Row) !model.ToolDef {
    return .{ .name = row.tool, .description = row.line, .schema_json = try std.fmt.allocPrint(a, "{{\"type\":\"object\",\"properties\":{{{s}}},\"required\":[{s}]}}", .{ row.fields, row.required }) };
}

/// The call of a row with no fields, which no model is asked for.
pub fn ownCall(a: Allocator, row: *const Row) ![]model.Block {
    const out = try a.alloc(model.Block, 1);
    out[0] = .{ .tool_use = .{ .id = "pick_1", .name = row.tool, .input_json = try std.fmt.allocPrint(a, "{{\"action\":\"{s}\"}}", .{row.action}) } };
    return out;
}

/// The answer's call in the form harness's tool takes; null when it made
/// none, or its fields don't make one.
pub fn native(a: Allocator, row: *const Row, blocks: []const model.Block, local: i64, before: ?Before) !?[]model.Block {
    const u = for (blocks) |b| {
        if (b == .tool_use and std.mem.eql(u8, b.tool_use.name, row.tool)) break b.tool_use;
    } else return null;
    const v = jv.parse(a, u.input_json) orelse return null;
    if (v != .object) return null;
    const input = (try inputOf(a, row, v, local, before)) orelse return null;
    const out = try a.alloc(model.Block, 1);
    out[0] = .{ .tool_use = .{ .id = u.id, .name = u.name, .input_json = input } };
    return out;
}

fn inputOf(a: Allocator, row: *const Row, v: jv.Value, local: i64, before: ?Before) !?[]const u8 {
    if (row.form == .same) {
        // the fields as they are, the action before them
        const body = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(v, .{})});
        if (row.action.len == 0) return body;
        return try std.fmt.allocPrint(a, "{{\"action\":\"{s}\"{s}{s}", .{ row.action, if (body.len > 2) "," else "", body[1..] });
    }
    if (row.form == .reminder) return reminder(a, row, v, local, before);
    const text = (switch (row.form) {
        .medicine => try medicine(a, v),
        .upkeep => try upkeep(a, v),
        .away => try away(a, v),
        .same, .reminder => unreachable,
    }) orelse return null;
    return try action(a, row.action, "text", text);
}

/// `{"action":ACTION,"KEY":VALUE}`.
fn action(a: Allocator, name: []const u8, key: []const u8, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"action\":\"{s}\",\"{s}\":", .{ name, key });
    try util.jsonString(&out, a, value);
    try out.append(a, '}');
    return out.items;
}

fn word(v: jv.Value, key: []const u8) []const u8 {
    return std.mem.trim(u8, jv.str(jv.get(v, key)) orelse "", " \t\r\n");
}

/// "7:00" and "07:00" as "07:00"; null when it is no time.
fn clockOf(a: Allocator, s: []const u8) !?[]const u8 {
    const x = std.mem.trim(u8, s, " ");
    const time = if (x.len == 4) try std.fmt.allocPrint(a, "0{s}", .{x}) else x;
    _ = config.parseClock(time) catch return null;
    return time;
}

/// "NAME at 08:00, 20:00".
fn medicine(a: Allocator, v: jv.Value) !?[]const u8 {
    const name = word(v, "medicine");
    const times = jv.arr(jv.get(v, "times")) orelse return null;
    if (name.len == 0 or times.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} at ", .{name});
    for (times, 0..) |x, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", (try clockOf(a, jv.str(x) orelse "")) orelse return null });
    return out.items;
}

/// "NAME every N months", "NAME ends DATE" and "NAME ends DATE renews
/// every N months".
fn upkeep(a: Allocator, v: jv.Value) !?[]const u8 {
    const name = word(v, "name");
    const n = jv.int(jv.get(v, "every_months")) orelse 0;
    const ends = word(v, "ends");
    if (name.len == 0 or n < 0 or n > 1200) return null;
    if (triggers.parseDate(ends) != null) {
        if (n == 0) return try std.fmt.allocPrint(a, "{s} ends {s}", .{ name, ends });
        return try std.fmt.allocPrint(a, "{s} ends {s} renews every {d} months", .{ name, ends, n });
    }
    if (n == 0) return null;
    return try std.fmt.allocPrint(a, "{s} every {d} months", .{ name, n });
}

/// "fri 20:00"; "" when the day wasn't said.
fn away(a: Allocator, v: jv.Value) !?[]const u8 {
    const date = word(v, "date");
    const day = if (triggers.parseDate(date) != null) date else word(v, "back");
    if (day.len == 0 or std.mem.eql(u8, day, "not said")) return "";
    const time = (try clockOf(a, word(v, "time"))) orelse return day;
    return try std.fmt.allocPrint(a, "{s} {s}", .{ day, time });
}

/// `text` as a setting's value is read whole: "room #4" would end before
/// its " #", a comment's beginning.
fn uncut(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (c == ';' or c == '#') while (out.items.len == 0 or out.items[out.items.len - 1] == ' ') {
            if (out.pop() == null) return "";
        };
        try out.append(a, c);
    }
    return out.items;
}

/// A schedule's section for the owner (`trigger`), a time and a text for a
/// household member (`reminder`, which is said once).
fn reminder(a: Allocator, row: *const Row, v: jv.Value, local: i64, before: ?Before) !?[]const u8 {
    // one line: a section's next line would be another setting
    const say = try uncut(a, word(v, "say"));
    if (say.len == 0 or std.mem.indexOfAny(u8, say, "\r\n") != null) return null;
    const time = (try clockOf(a, word(v, "at"))) orelse return null;
    // the model says how long before; the sum is done here
    var early = jv.int(jv.get(v, "minutes_before")) orelse 0;
    if (early < 0 or early > 7 * 1440) return null;
    const at_min: i64 = config.parseClock(time) catch return null;
    // "an hour earlier" than what was just said: the model has taken it off
    // already when that much later is the time said then
    if (before) |b| if (early > 0 and !b.has(at_min) and b.has(at_min + early)) {
        early = 0;
    };
    const minute = at_min - early;
    const today = @divFloor(local, 86400);
    const now_min = @divFloor(local, 60);
    var week: u7 = 0;
    var near: ?i64 = null;
    for (jv.arr(jv.get(v, "days")) orelse &.{}) |x| {
        const d = jv.str(x) orelse return null;
        const day = if (std.mem.eql(u8, d, "today"))
            // "wake me at half past six", said at noon
            today + @intFromBool(today * 1440 + minute <= now_min)
        else if (std.mem.eql(u8, d, "tomorrow"))
            today + 1
        else blk: {
            const set = config.parseDays(d) catch return null;
            week |= set;
            const next = today + @mod(@as(i64, @ctz(set)) - util.weekday(today), 7);
            // its time has gone by today: that day next week
            break :blk if (next * 1440 + minute <= now_min) next + 7 else next;
        };
        near = @min(near orelse day, day);
    }
    const again = std.mem.eql(u8, word(v, "when"), "regularly");
    // a date said wins, unless it has gone by, or the day said is another
    // weekday (a small model makes up dates); today and tomorrow are one day
    if (triggers.parseDate(word(v, "date"))) |d| {
        const said = week == 0 or week & (@as(u7, 1) << util.weekday(d)) != 0;
        if (said and !(again and week != 0) and d * 1440 + minute > now_min) {
            near = d;
            week = 0;
        }
    }
    const once = week == 0 or !again;
    const told_at = (near orelse return null) * 1440 + minute;
    // said the day before: so are the days it comes round on
    if (!once and minute < 0) {
        if (minute < -1440) return null;
        week = std.math.rotr(u7, week, 1);
    }
    var tb: [5]u8 = undefined;
    const of_day: u32 = @intCast(@mod(told_at, 1440));
    const said_at = std.fmt.bufPrint(&tb, "{d:0>2}:{d:0>2}", .{ of_day / 60, of_day % 60 }) catch unreachable;
    var db: [20]u8 = undefined;
    const on = util.isoTime(&db, @divFloor(told_at, 1440) * 86400)[0..10];
    if (std.mem.eql(u8, row.tool, "reminder")) {
        if (!once) return null;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{{\"action\":\"add\",\"when\":\"{s} {s}\",\"text\":", .{ on, said_at });
        try util.jsonString(&out, a, say);
        try out.append(a, '}');
        return out.items;
    }
    var nb: [20]u8 = undefined;
    const n = util.isoTime(&nb, local);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "[reminder-{s}{s}{s}-{s}{s}{s}]\nat = {s}\n", .{ n[0..4], n[5..7], n[8..10], n[11..13], n[14..16], n[17..19], said_at });
    if (once) {
        try out.print(a, "on = {s}\n", .{on});
    } else if (week != std.math.maxInt(u7)) {
        try out.appendSlice(a, "days = ");
        var first = true;
        for (day_names, 0..) |d, i| if (week & (@as(u7, 1) << @intCast(i)) != 0) {
            try out.print(a, "{s}{c}{s}", .{ if (first) "" else ", ", std.ascii.toLower(d[0]), d[1..3] });
            first = false;
        };
        try out.append(a, '\n');
    }
    try out.print(a, "say = {s}\n", .{say});
    return try action(a, row.action, "text", out.items);
}

const t = std.testing;

fn testList(a: Allocator, comptime names: []const []const u8) ![]const *const Row {
    var defs: [names.len]model.ToolDef = undefined;
    for (names, 0..) |n, i| defs[i] = .{ .name = n, .description = "", .schema_json = "{}" };
    return offered(a, &defs);
}

test "a_run_is_offered_the_actions_of_its_own_tools" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the owner's run: every action once, reminders by `trigger`
    const all = try testList(a, &.{ "household", "people", "remember", "recall", "history", "trigger", "reminder", "search", "fetch", "read_file", "write_file" });
    try t.expectEqual(rows.len - 2, all.len);
    for (all) |r| if (std.mem.eql(u8, r.id, "remind")) try t.expectEqualStrings("trigger", r.tool);
    // a member's: their own reminders; nothing it has no tool for
    const few = try testList(a, &.{"reminder"});
    try t.expectEqual(@as(usize, 4), few.len);
    try t.expectEqualStrings("reminder", few[0].tool);
    try t.expectEqualStrings(chat, few[2].id);
    // turned round, the first letter is the last action's
    const one = try question(a, few, false);
    const two = try question(a, few, true);
    try t.expect(std.mem.indexOf(u8, one, "A: set a reminder") != null and std.mem.indexOf(u8, one, "D: anything else") != null);
    try t.expect(std.mem.indexOf(u8, two, "D: set a reminder") != null and std.mem.indexOf(u8, two, "A: anything else") != null);
}

test "an_action_is_sure_when_both_orders_of_the_list_say_so" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // list_show, list_add, …, search, fetch, chat, other
    const list = try testList(a, &.{ "household", "search", "fetch" });
    const n = list.len;
    const lett = struct {
        fn of(l: []const *const Row, id: []const u8, turned: bool) []const u8 {
            for (0..l.len) |i| if (std.mem.eql(u8, l[at(l.len, i, turned)].id, id)) return "ABCDEFGHIJKLMNOPQRSTUVWXYZ"[i..][0..1];
            unreachable;
        }
        fn run(l: []const *const Row, shares: []f64, one: []const model.Likely, two: []const model.Likely, text: []const u8, share: *f64) Picked {
            @memset(shares, 0);
            std.debug.assert(count(shares, false, one) and count(shares, true, two));
            return decide(l, shares, text, share);
        }
    };
    const shares = try a.alloc(f64, n);
    var share: f64 = 0;
    const add = struct {
        fn f(l: []const *const Row, id: []const u8, turned: bool, p: f64) model.Likely {
            return .{ .text = lett.of(l, id, turned), .logprob = @log(p) };
        }
    }.f;
    // clear both times; tokens that are no letter of the list don't count
    var got = lett.run(list, shares, &.{ add(list, "list_add", false, 0.9), .{ .text = "The", .logprob = 0 }, .{ .text = "z", .logprob = 0 } }, &.{add(list, "list_add", true, 0.8)}, "milk", &share);
    try t.expectEqualStrings("list_add", got.call.id);
    try t.expectApproxEqAbs(@as(f64, 1), share, 0.001);
    // each order says another: asked about
    got = lett.run(list, shares, &.{add(list, "list_add", false, 0.9)}, &.{add(list, "list_remove", true, 0.9)}, "eggs", &share);
    try t.expect(got == .unsure);
    try t.expectApproxEqAbs(@as(f64, 0.5), share, 0.001);
    try t.expect(got.unsure[1] != null);
    // an answer or an action: only the action is asked about
    got = lett.run(list, shares, &.{add(list, chat, false, 0.9)}, &.{add(list, "list_add", true, 0.9)}, "out of coffee", &share);
    try t.expectEqualStrings("list_add", got.unsure[0].id);
    try t.expect(got.unsure[1] == null);
    // half of it is what the list doesn't have: every tool
    got = lett.run(list, shares, &.{add(list, other, false, 0.9)}, &.{add(list, "search", true, 0.9)}, "compare plans", &share);
    try t.expect(got == .other);
    got = lett.run(list, shares, &.{add(list, chat, false, 1)}, &.{add(list, chat, true, 1)}, "thanks", &share);
    try t.expect(got == .say);
    // an address in the message: the page is read, not searched for
    got = lett.run(list, shares, &.{ add(list, "fetch", false, 0.4), add(list, "search", false, 0.6) }, &.{ add(list, "fetch", true, 0.4), add(list, "search", true, 0.6) }, "what is on https://example.com/a", &share);
    try t.expectEqualStrings("fetch", got.call.id);
    // no letter at all, and shares of nothing
    @memset(shares, 0);
    try t.expect(!count(shares, false, &.{.{ .text = "I", .logprob = -std.math.inf(f64) }}));
    try t.expect(!count(shares, false, &.{}));
}

/// `row`'s call from the fields `json`, as the tool gets it; "" for none.
fn nativeOf(a: Allocator, row: *const Row, json: []const u8, local: i64) ![]const u8 {
    const got = try native(a, row, &.{ .{ .text = "Let me." }, .{ .tool_use = .{ .id = "c1", .name = row.tool, .input_json = json } } }, local, null);
    return if (got) |b| b[0].tool_use.input_json else "";
}

test "what_is_set_is_told_by_day" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a Wednesday, 13:05
    const now = util.parseIso("2026-12-23T13:05:00Z").?;
    try t.expectEqualStrings(
        \\Reminders and alarms that are set:
        \\Today, Wednesday 2026-12-23: 20:00 call my brother; 21:00 take medicine
        \\Tomorrow, Thursday 2026-12-24: 07:00 take my lunch; added by hand; 08:00 take medicine; 21:00 take medicine
        \\Friday 2026-12-25: 07:00 take my lunch; added by hand; 08:00 take medicine; 13:30 dentist; 21:00 take medicine
        \\Saturday 2026-12-26: 08:00 take medicine; 21:00 take medicine
        \\Sunday 2026-12-27: 08:00 take medicine; 21:00 take medicine
        \\Monday 2026-12-28: 07:00 take my lunch; added by hand; 08:00 take medicine; 21:00 take medicine
        \\Tuesday 2026-12-29: 07:00 take my lunch; added by hand; 08:00 take medicine; 21:00 take medicine
        \\Later: 09:00 on 2026-12-30 (wed), once: starts workflow bins
        \\With no time of day:
        \\- zig (search, triggers.ini): every 6 h, says: 1. (x): at 07:00; 0 queued
        \\- off (schedule, triggers.ini): at 10:00, says: x; paused
    , try byDay(a,
        \\med-1-2100 (schedule, triggers.ini): at 21:00, starts workflow med-1; added by /med 2026-12-23: med-1 at 21:00
        \\med-1-0800 (schedule, triggers.ini): at 08:00, starts workflow med-1; added by /med 2026-12-23: med-1 at 08:00
        \\r1 (schedule, triggers.ini): at 20:00 on 2026-12-23 (wed), once, says: call my brother; added by agent:main 2026-12-23 (item 12)
        \\r2 (schedule, triggers.ini): at 13:30 on 2026-12-25 (fri), once, says: dentist; added by agent:main 2026-12-23 (item 13)
        \\r3 (schedule, triggers.ini): at 07:00 on mon, tue, thu, fri, says: take my lunch; added by hand; added by agent:main 2026-12-23 (item 14)
        \\r4 (schedule, triggers.ini): at 09:00 on 2026-12-30 (wed), once, starts workflow bins
        \\zig (search, triggers.ini): every 6 h, says: 1. (x): at 07:00; 0 queued
        \\off (schedule, triggers.ini): at 10:00, says: x; paused; added by agent:main 2026-12-23 (item 15)
        \\
    , now));
    // a member's own reminders, as reminders.zig writes them
    const of = struct {
        fn at(iso: []const u8, text: []const u8) reminders.Reminder {
            return .{ .at = util.parseIso(iso).?, .text = text, .conv = "" };
        }
    }.at;
    try t.expectEqualStrings(
        \\Reminders and alarms that are set:
        \\Today, Wednesday 2026-12-23: none
        \\Tomorrow, Thursday 2026-12-24: 08:15 bus; 09:30 dentist
        \\Friday 2026-12-25: none
        \\Saturday 2026-12-26: none
        \\Sunday 2026-12-27: none
        \\Monday 2026-12-28: none
        \\Tuesday 2026-12-29: none
        \\Later: Fri 15 Jan 09:30: car
    , try byDay(a, try reminders.listText(a, &.{ of("2026-12-24T09:30:00Z", "dentist"), of("2026-12-24T08:15:00Z", "bus"), of("2027-01-15T09:30:00Z", "car") }, .{ .fixed = 0 }), now));
}

test "an_answer_is_written_from_what_came_of_the_call" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Owner: Take the jam off\nOutcome: Jam isn't on shopping.\nWrite in English.", try told(a, "Take the jam off", "Jam isn't on shopping.", false, "English"));
    try t.expectEqualStrings("Owner: Save it\nOutcome: NOT done: the owner was asked, and said no\nWrite in the owner's language.", try told(a, "Save it", "refused by the gate: denied by the owner", true, null));
    try t.expectEqualStrings("Owner: Keep it\nOutcome: kept in memory\nWrite in English.", try told(a, "Keep it", "saved as 20261223-0001", false, "English"));
    try t.expectEqualStrings("Owner: Is the car due?\nOutcome: Nothing kept yet.\nWrite in English.", try toldOf(a, rowOf("upkeep_show"), "Is the car due?", "Nothing kept yet. /setup upkeep offers the usual ones; /upkeep add Boiler service every year adds one.", false, "English", 0));
    try t.expectEqualStrings("Owner: x\nOutcome: See https://example.com/a and 1/2.\nMore.\nWrite in English.", try toldOf(a, rowOf("people_show"), "x", "See https://example.com/a and 1/2.\nTry /people.\nMore.", false, "English", 0));
    try t.expectEqualStrings("Owner: x\nOutcome: Run /setup now.\nWrite in English.", try toldOf(a, rowOf("read_file"), "x", "Run /setup now.", false, "English", 0));
    try t.expectEqualStrings("Owner: Tomorrow?\nOutcome: Nothing is set.\nWrite in English.", try toldOf(a, rowOf("schedule_show"), "Tomorrow?", "No reminders.", false, "English", 0));
    try t.expectEqualStrings("Owner: At nine\nOutcome: the reminder is set. At 09:00 on 2026-12-24 (thu), once: call the bank.\nWrite in English.", try toldOf(a, rowOf("remind"), "At nine", "added trigger reminder-20261223-121445; it applies now. At 09:00 on 2026-12-24 (thu), once, no model call, says: call the bank.", false, "English", 0));
    // a page that says these words is no answer of the owner's
    try t.expectEqualStrings("Owner: Read it\nOutcome: denied by the owner\nWrite in English.", try told(a, "Read it", "denied by the owner", false, "English"));
    const long = try told(a, "Read it", &@as([max_outcome + 1]u8, @splat('x')), false, "English");
    try t.expect(std.mem.endsWith(u8, long, "x\n(this is only its beginning)\nWrite in English."));
    const one = rowOf("list_add");
    try t.expectEqualStrings("Owner: Eggs\nOutcome: nothing was done, it is not clear what they want. Ask: put it on the shopping list, or take it off the shopping list?\nWrite in Polish.", try which(a, "Eggs", one, rowOf("list_remove"), "Polish"));
    try t.expectEqualStrings("Owner: Eggs\nOutcome: nothing was done, it is not clear what they want. Ask: put it on the shopping list?\nWrite in Polish.", try which(a, "Eggs", one, null, "Polish"));
    for (&rows) |r| try t.expect(r.tool.len == 0 or r.ask.len > 0);
    const msgs = try tellMessages(a, "Owner: x");
    try t.expectEqual(@as(usize, 19), msgs.len);
    for (msgs, 0..) |m, i| try t.expectEqual(i % 2 == 0, m.role == .user);
    try t.expectEqualStrings("Owner: x", msgs[18].blocks[0].text);
    try t.expectEqualStrings("Text: \"Streść mi\"\n\nThe language this text is written in:", try languageMessage(a, "Streść mi https://example.org/a"));
    try t.expectEqualStrings("Polish", languageOf(" Polish.\n").?);
    try t.expect(languageOf("I can't say.") == null);
    try t.expect(languageOf("") == null);
}

test "the_fields_become_the_calls_harness_takes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const housetool = @import("housetool.zig");
    const people = @import("people.zig");
    // Tuesday 2026-12-22 15:05
    const now = util.daysFromCivil(2026, 12, 22) * 86400 + 15 * 3600 + 5 * 60;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "list_add", "{\"items\":[\"mleko\",\"chleb\"]}", "{\"action\":\"list_add\",\"items\":[\"mleko\",\"chleb\"]}" },
        .{ "meds_add", "{\"medicine\":\"Aspirin\",\"times\":[\"8:00\",\"20:00\"]}", "{\"action\":\"meds_add\",\"text\":\"Aspirin at 08:00, 20:00\"}" },
        .{ "meds_add", "{\"medicine\":\"Aspirin\",\"times\":[\"morning\"]}", "" },
        .{ "upkeep_add", "{\"name\":\"piec\",\"every_months\":12}", "{\"action\":\"upkeep_add\",\"text\":\"piec every 12 months\"}" },
        .{ "upkeep_add", "{\"name\":\"OC\",\"every_months\":12,\"ends\":\"2027-03-01\"}", "{\"action\":\"upkeep_add\",\"text\":\"OC ends 2027-03-01 renews every 12 months\"}" },
        .{ "upkeep_add", "{\"name\":\"OC\",\"every_months\":0}", "" },
        .{ "away_on", "{\"back\":\"sun\",\"time\":\"20:00\"}", "{\"action\":\"away_on\",\"text\":\"sun 20:00\"}" },
        .{ "away_on", "{\"back\":\"not said\"}", "{\"action\":\"away_on\",\"text\":\"\"}" },
        .{ "people_show", "{\"name\":\"Ola\"}", "{\"action\":\"show\",\"name\":\"Ola\"}" },
        .{ "remember", "{\"text\":\"Piotr nie je orzechów\"}", "{\"text\":\"Piotr nie je orzechów\"}" },
        // told ahead: the hour, the day and the days it comes round on
        .{ "remind", "{\"say\":\"x\",\"at\":\"14:30\",\"minutes_before\":60,\"when\":\"once\",\"days\":[\"fri\"],\"date\":\"2026-12-24\"}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 13:30\\non = 2026-12-25\\nsay = x\\n\"}" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"00:15\",\"minutes_before\":30,\"when\":\"once\",\"days\":[],\"date\":\"2027-01-01\"}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 23:45\\non = 2026-12-31\\nsay = x\\n\"}" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"00:15\",\"minutes_before\":30,\"when\":\"regularly\",\"days\":[\"mon\",\"thu\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 23:45\\ndays = wed, sun\\nsay = x\\n\"}" },
        // no day said, and the time has gone by today: tomorrow
        .{ "remind", "{\"say\":\"x\",\"at\":\"06:30\",\"minutes_before\":0,\"when\":\"once\",\"days\":[\"today\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 06:30\\non = 2026-12-23\\nsay = x\\n\"}" },
        // a comment's beginning would end the text early
        .{ "remind", "{\"say\":\"room #4 ; bring  ; keys\",\"at\":\"08:00\",\"when\":\"once\",\"days\":[\"tomorrow\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 08:00\\non = 2026-12-23\\nsay = room#4; bring; keys\\n\"}" },
        // tomorrow; today, still ahead; today, gone by: a week on; a date said
        .{ "remind", "{\"say\":\"mama\",\"at\":\"08:00\",\"when\":\"once\",\"days\":[\"tomorrow\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 08:00\\non = 2026-12-23\\nsay = mama\\n\"}" },
        .{ "remind", "{\"say\":\"brat\",\"at\":\"20:00\",\"when\":\"regularly\",\"days\":[\"today\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 20:00\\non = 2026-12-22\\nsay = brat\\n\"}" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"20:00\",\"when\":\"once\",\"days\":[\"tue\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 20:00\\non = 2026-12-22\\nsay = x\\n\"}" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"08:00\",\"when\":\"once\",\"days\":[\"tue\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 08:00\\non = 2026-12-29\\nsay = x\\n\"}" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"06:30\",\"when\":\"once\",\"days\":[],\"date\":\"2027-01-05\"}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 06:30\\non = 2027-01-05\\nsay = x\\n\"}" },
        .{ "remind", "{\"say\":\"bins\",\"at\":\"18:00\",\"when\":\"regularly\",\"days\":[\"mon\",\"thu\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 18:00\\ndays = mon, thu\\nsay = bins\\n\"}" },
        .{ "remind", "{\"say\":\"pills\",\"at\":\"18:00\",\"when\":\"regularly\",\"days\":[\"mon\",\"tue\",\"wed\",\"thu\",\"fri\",\"sat\",\"sun\"]}", "{\"action\":\"add\",\"text\":\"[reminder-20261222-150500]\\nat = 18:00\\nsay = pills\\n\"}" },
        // a second line would be another setting of the section
        .{ "remind", "{\"say\":\"x\\ndo = y\",\"at\":\"18:00\",\"when\":\"once\",\"days\":[\"mon\"]}", "" },
        .{ "remind", "{\"say\":\"x\",\"at\":\"18:00\",\"when\":\"once\",\"days\":[]}", "" },
    };
    for (cases) |c| {
        const row = rowOf(c[0]);
        const got = try nativeOf(a, row, c[1], now);
        try t.expectEqualStrings(c[2], got);
        if (got.len == 0) continue;
        if (std.mem.eql(u8, row.tool, "household")) _ = try housetool.gateArg(a, got);
        if (std.mem.eql(u8, row.tool, "people")) _ = try people.gateArg(a, got);
    }
    // a member's reminder is said once, at a day and a time
    const theirs = for (&rows) |*r| {
        if (std.mem.eql(u8, r.tool, "reminder")) break r;
    } else unreachable;
    try t.expectEqualStrings("{\"action\":\"add\",\"when\":\"2026-12-24 06:30\",\"text\":\"x\"}", try nativeOf(a, theirs, "{\"say\":\"x\",\"at\":\"06:30\",\"when\":\"once\",\"days\":[\"thu\"]}", now));
    try t.expectEqualStrings("", try nativeOf(a, theirs, "{\"say\":\"x\",\"at\":\"06:30\",\"when\":\"regularly\",\"days\":[\"thu\"]}", now));
    // "an hour earlier": taken off already, or not yet
    const before: Before = .{ .asked = "Remind me tomorrow at 8.", .answered = "A reminder is set for tomorrow at 8:00." };
    for ([_][]const u8{ "07:00", "08:00", "17:00" }, [_][]const u8{ "07:00", "07:00", "16:00" }) |at_time, want| {
        const fields = try std.fmt.allocPrint(a, "{{\"say\":\"x\",\"at\":\"{s}\",\"minutes_before\":60,\"when\":\"once\",\"days\":[\"thu\"]}}", .{at_time});
        const got = (try native(a, theirs, &.{.{ .tool_use = .{ .id = "c", .name = "reminder", .input_json = fields } }}, now, before)).?;
        try t.expect(std.mem.indexOf(u8, got[0].tool_use.input_json, want) != null);
    }
    // no call, or another tool's: none
    try t.expect(try native(a, rowOf("list_add"), &.{.{ .text = "Done!" }}, now, null) == null);
    try t.expect(try native(a, rowOf("list_add"), &.{.{ .tool_use = .{ .id = "c", .name = "shell", .input_json = "{}" } }}, now, null) == null);
}

test "every_row_calls_a_tool_harness_has_with_fields_it_reads" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = @import("tools.zig");
    const defs = [_]model.ToolDef{ @import("housetool.zig").tool_def, @import("people.zig").tool_def, @import("history.zig").tool_def, @import("reminders.zig").tool_def };
    for (&rows) |*row| {
        if (row.tool.len == 0) continue;
        const own = (try toolDef(a, row)).schema_json;
        const mine = jv.parse(a, own) orelse return error.TestUnexpectedResult;
        for (jv.arr(jv.get(mine, "required")).?) |x| try t.expect(jv.get(jv.get(mine, "properties"), jv.str(x).?) != null);
        // a row with nothing to fill in is called with its action alone
        try t.expect(row.fields.len > 0 or row.action.len > 0);
        const theirs = for (defs) |d| {
            if (std.mem.eql(u8, d.name, row.tool)) break d.schema_json;
        } else for (tools.defs()) |d| {
            if (std.mem.eql(u8, d.name, row.tool)) break d.schema_json;
        } else {
            try t.expectEqualStrings("trigger", row.tool);
            continue;
        };
        const real = jv.parse(a, theirs).?;
        if (row.action.len > 0) {
            for (jv.arr(jv.at(real, &.{ "properties", "action", "enum" })).?) |x| {
                if (std.mem.eql(u8, jv.str(x).?, row.action)) break;
            } else return error.TestUnexpectedResult;
        }
        if (row.form != .same) continue;
        for (jv.get(mine, "properties").?.object.keys()) |k| try t.expect(jv.get(jv.get(real, "properties"), k) != null);
    }
}
