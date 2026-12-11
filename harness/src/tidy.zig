//! A written reply, tidied before it is posted: what is only filler
//! goes, and nothing else changes.
//!
//! Three things, each by a short fixed pattern, with no model:
//! - a first sentence that is nothing but praise of the question or the
//!   agent's own willingness ("Great question!", "Certainly!");
//! - a last sentence that is a stock sign-off ("Let me know if you need
//!   anything else.", "I hope this helps!");
//! - the marks of a heading (`## Summary` becomes `Summary`), which the
//!   prompt rules out and a chat shows badly.
//! It only deletes; it never rewrites a word. A sentence that carries
//! anything else stays whole, and so does a question about what to do
//! ("Would you like me to book it?"): that is the owner's to answer. A
//! reply that would be empty is left as it was, and so is everything in
//! a code block. The patterns are English.
const std = @import("std");

pub const Result = struct {
    text: []const u8,
    opener: bool = false,
    closer: bool = false,
    headings: u32 = 0,

    pub fn changed(r: Result) bool {
        return r.opener or r.closer or r.headings > 0;
    }
};

/// A whole first sentence that is one of these (case and its end mark
/// aside) is filler.
const openers = [_][]const u8{ "great question", "good question", "excellent question", "what a great question", "that's a great question", "that is a great question", "that's a good question", "that is a good question", "great point", "good point", "excellent point", "absolutely", "certainly", "of course", "sure", "sure thing", "i'd be happy to help", "i would be happy to help", "i'd be happy to help with that", "i'd be glad to help", "happy to help", "happy to help with that", "glad to help", "no problem", "thanks for asking", "thank you for asking", "thanks for your question", "thank you for your question" };

/// A last sentence that begins with one of these is a sign-off.
const closers = [_][]const u8{ "let me know if you need anything", "let me know if you have any", "let me know if there's anything", "let me know if there is anything", "let me know if i can help", "is there anything else", "i hope this helps", "i hope that helps", "hope this helps", "hope that helps", "feel free to ask", "feel free to reach out", "feel free to let me know", "don't hesitate to", "do not hesitate to", "if you have any other questions", "if you have any more questions", "if you have any further questions", "if you have any questions", "if you need anything else", "happy to help further", "i'm here if you need", "i am here if you need" };

fn isEnd(c: u8) bool {
    return c == '.' or c == '!' or c == '?';
}

/// Where the first sentence of `text` ends (after its end marks), if it
/// ends within the first line and something follows; null otherwise.
fn firstSentenceEnd(text: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len and i < 80) : (i += 1) {
        if (text[i] == '\n') return if (i > 0) i else null;
        if (isEnd(text[i])) {
            var j = i + 1;
            while (j < text.len and isEnd(text[j])) j += 1;
            if (j < text.len and (text[j] == ' ' or text[j] == '\n')) return j;
            if (j >= text.len) return null;
        }
    }
    return null;
}

fn isOpener(sentence_in: []const u8) bool {
    const sentence = std.mem.trim(u8, sentence_in, " \t\r\n.!,");
    for (openers) |o| {
        if (std.ascii.eqlIgnoreCase(sentence, o)) return true;
    }
    return false;
}

/// Where the last sentence of `text` starts: after the last sentence end
/// followed by a space, or line break, before its final sentence.
fn lastSentenceStart(text: []const u8) usize {
    if (text.len < 2) return 0;
    var i: usize = text.len - 1;
    // its own end marks are not a boundary
    while (i > 0 and isEnd(text[i])) i -= 1;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] == '\n') return i;
        if (isEnd(text[i - 1]) and text[i] == ' ') return i;
    }
    return 0;
}

fn isCloser(sentence_in: []const u8) bool {
    const sentence = std.mem.trim(u8, sentence_in, " \t\r\n");
    for (closers) |c| {
        if (sentence.len >= c.len and std.ascii.eqlIgnoreCase(sentence[0..c.len], c)) return true;
    }
    return false;
}

/// Whether `text` ends inside a code block, or its last line is one's end.
fn endsInCode(text: []const u8) bool {
    var open = false;
    var last_was_fence = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        last_was_fence = std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r"), "```");
        if (last_was_fence) open = !open;
    }
    return open or last_was_fence;
}

pub fn tidy(a: std.mem.Allocator, text_in: []const u8) !Result {
    var r: Result = .{ .text = text_in };
    var text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len == 0) return r;
    // the opener
    if (!std.mem.startsWith(u8, text, "```")) if (firstSentenceEnd(text)) |end| {
        const rest = std.mem.trim(u8, text[end..], " \t\r\n");
        if (rest.len > 0 and isOpener(text[0..end])) {
            text = rest;
            r.opener = true;
        }
    };
    // the sign-off
    if (!endsInCode(text)) {
        const start = lastSentenceStart(text);
        const before = std.mem.trimEnd(u8, text[0..start], " \t\r\n");
        if (before.len > 0 and isCloser(text[start..])) {
            text = before;
            r.closer = true;
        }
    }
    // heading marks, outside code
    var out: std.ArrayList(u8) = .empty;
    var in_code = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (!first) try out.append(a, '\n');
        first = false;
        const l = std.mem.trimStart(u8, raw, " \t");
        if (std.mem.startsWith(u8, l, "```")) in_code = !in_code;
        var n: usize = 0;
        while (n < l.len and n < 6 and l[n] == '#') n += 1;
        if (!in_code and n > 0 and n < l.len and l[n] == ' ' and std.mem.trim(u8, l[n..], " \t\r").len > 0) {
            try out.appendSlice(a, std.mem.trimStart(u8, l[n..], " "));
            r.headings += 1;
        } else try out.appendSlice(a, raw);
    }
    if (!r.changed()) return r;
    r.text = out.items;
    return r;
}

// ---- tests ----

const t = std.testing;

fn same(text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = try tidy(arena.allocator(), text);
    try t.expect(!r.changed());
    try t.expectEqualStrings(text, r.text);
}

test "a_reply_loses_a_stock_opener_a_stock_sign_off_and_heading_marks_and_nothing_else" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try tidy(a, "Great question! The refund arrived on Monday.\n\n## What is left\nThe hotel is not booked.\n\nLet me know if you need anything else!");
    try t.expectEqualStrings("The refund arrived on Monday.\n\nWhat is left\nThe hotel is not booked.", all.text);
    try t.expect(all.opener and all.closer);
    try t.expectEqual(1, all.headings);
    // each alone, whatever the case
    try t.expectEqualStrings("Done.", (try tidy(a, "CERTAINLY. Done.")).text);
    try t.expectEqualStrings("It is 412 EUR.", (try tidy(a, "Of course!\nIt is 412 EUR.")).text);
    try t.expectEqualStrings("It is 412 EUR.", (try tidy(a, "It is 412 EUR. I hope this helps.")).text);
    try t.expectEqualStrings("It is 412 EUR.", (try tidy(a, "It is 412 EUR.\n\nIs there anything else I can help with?")).text);
    try t.expectEqualStrings("Summary: all is paid.", (try tidy(a, "### Summary: all is paid.")).text);
}

test "a_sentence_that_carries_anything_stays_and_so_does_a_question_about_what_to_do" {
    // a first sentence that says something, though it starts alike
    try same("Sure, the bank is closed on Monday.");
    try same("Certainly not: the date is wrong.");
    try same("Great question for the lawyer, not for me. Ask her on Monday.");
    try same("You're right. The date was wrong.");
    // a question, or a request, that carries a decision or a fact
    try same("Two flights fit. Would you like me to book the morning one?");
    try same("The form is ready. Let me know if the address is wrong.");
    try same("The form is ready. Shall I send it?");
    // nothing would be left
    try same("Certainly!");
    try same("Sure.");
    try same("I hope this helps.");
    // code is not read: a comment is no heading, a fence's end no sign-off
    try same("Run this:\n```\n# a comment\necho hi\n```");
    try same("```\nSure. Done.\n```\nThat is the output.");
    try same("#hashtag and # alone are not headings\n#");
    try same("");
}

test "tidying_only_deletes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "Absolutely! Here is the plan.\n# Monday\n- call the bank\n# Tuesday\n- pay the invoice\nFeel free to ask if anything is unclear.";
    const r = try tidy(a, before);
    try t.expectEqualStrings("Here is the plan.\nMonday\n- call the bank\nTuesday\n- pay the invoice", r.text);
    // every byte left is a byte that was there, in order
    var i: usize = 0;
    for (r.text) |c| {
        while (i < before.len and before[i] != c) i += 1;
        try t.expect(i < before.len);
        i += 1;
    }
}
