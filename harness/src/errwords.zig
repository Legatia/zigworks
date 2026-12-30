//! The program's errors in words for the owner. Many lines of the log have
//! an error by the name the program has for it ("ConnectFailed"); what is
//! shown of them, in the Log's page and by `harness log`, is said in words.
//! The page has the same table (ERRORS in apps/log/app.js; a test here
//! holds the two together).
const std = @import("std");

/// By name, in the order of the alphabet. Each goes behind "why: ",
/// "failed: " or in brackets.
pub const table = [_][2][]const u8{
    .{ "AccessDenied", "not allowed" },
    .{ "AddressInUse", "the port is in use" },
    .{ "AlreadyRunning", "harness runs already" },
    .{ "AuthRequired", "it asks for a sign-in" },
    .{ "BadReply", "its answer could not be read" },
    .{ "BadResponse", "its answer could not be read" },
    .{ "BadUrl", "its address is not valid" },
    .{ "BudgetSpent", "the budget is used up" },
    .{ "CantBeRead", "it can't be read" },
    .{ "CertificateRejected", "the server's certificate was not accepted" },
    .{ "ConnectFailed", "no connection could be opened" },
    .{ "ConnectionClosed", "the connection was closed" },
    .{ "ConnectionRefused", "connection refused" },
    .{ "ConnectionResetByPeer", "the connection was closed" },
    .{ "ConnectionTimedOut", "no answer in time" },
    .{ "DiskQuota", "the disk is full" },
    .{ "FileBusy", "the file is in use" },
    .{ "FileNotFound", "the file is not there" },
    .{ "FileTooBig", "too large" },
    .{ "HostUnreachable", "no connection could be opened" },
    .{ "IMessageNoEdits", "a sent message can't be changed there" },
    .{ "IMessageNoFiles", "no files can be sent there" },
    .{ "IMessageNoPins", "nothing can be pinned there" },
    .{ "InputOutput", "the disk answers with an error" },
    .{ "KeyRefused", "the key was refused" },
    .{ "LinkOnTheWay", "a symbolic link on the way" },
    .{ "MayNotControlMessages", "Messages doesn't let harness send" },
    .{ "MessageGone", "the message is gone" },
    .{ "MessagesRefused", "Messages didn't take it" },
    .{ "NameServerFailure", "the server's address was not found" },
    .{ "NetworkDown", "no connection could be opened" },
    .{ "NetworkUnreachable", "no connection could be opened" },
    .{ "NoChannel", "nothing to send it through" },
    .{ "NoFiles", "no files can be sent there" },
    .{ "NoKey", "no key is stored" },
    .{ "NoSpaceLeft", "the disk is full" },
    .{ "NoUrl", "no address is set" },
    .{ "NotPaired", "not paired yet" },
    .{ "OutOfMemory", "not enough memory" },
    .{ "OutsideWindow", "past WhatsApp's 24 hours" },
    .{ "PermissionDenied", "not allowed" },
    .{ "RateLimited", "asked to wait" },
    .{ "ReadOnlyFileSystem", "the disk is read-only" },
    .{ "Refused", "refused" },
    .{ "Rejected", "the request was refused" },
    .{ "SearchFailed", "the search failed" },
    .{ "SearchRateLimited", "the search asked to wait" },
    .{ "ServerExited", "the server ended" },
    .{ "ServerNotRunning", "the server isn't running" },
    .{ "SpeechOnly", "the provider is for speech only" },
    .{ "Stopped", "stopped" },
    .{ "StreamTooLong", "too large" },
    .{ "SystemResources", "not enough memory" },
    .{ "TelegramOff", "Telegram is off" },
    .{ "TelegramRefused", "Telegram answers with an error" },
    .{ "TimeUp", "its time was up" },
    .{ "TimedOut", "no answer in time" },
    .{ "Timeout", "no answer in time" },
    .{ "TlsFailed", "no secure connection could be opened" },
    .{ "TooBig", "too large" },
    .{ "TooLarge", "too large" },
    .{ "UnknownHostName", "the server's address was not found" },
    .{ "Upstream", "the provider answers with an error" },
    .{ "WhatsAppNoEdits", "a sent message can't be changed there" },
    .{ "WhatsAppNoFiles", "no files can be sent there" },
    .{ "WhatsAppNoPins", "nothing can be pinned there" },
    .{ "WhatsAppRefused", "WhatsApp answers with an error" },
    .{ "WorkerExited", "the worker ended" },
};

/// The words for the error called `name`; null: it has none.
pub fn of(name: []const u8) ?[]const u8 {
    for (table) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return null;
}

/// Whether `s`, a field of the log that says why, is an error's name and not
/// a sentence: one word of letters and digits with a capital at its front.
pub fn isName(s: []const u8) bool {
    if (s.len < 2 or !std.ascii.isUpper(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// `s` as it is shown: an error's name in words, or, for one that has none,
/// what is known, with the name marked as such. A model call's failure of
/// before 0.5.2 has the name in the middle ("Model call failed: Upstream no
/// route"). All else as it is.
pub fn say(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (isName(s)) return of(s) orelse std.fmt.allocPrint(a, "it failed (error name: {s})", .{s});
    if (!std.mem.startsWith(u8, s, model_failed)) return s;
    const colon = std.mem.indexOf(u8, s, ": ") orelse return s;
    const rest = s[colon + 2 ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    if (!isName(rest[0..end])) return s;
    return modelFailed(a, s[model_failed.len..colon], rest[0..end], std.mem.trim(u8, rest[end..], " "));
}

const model_failed = "Model call failed";

/// "Model call failed at local: the provider answers with an error (no
/// route)."; `at`: " at PROVIDER", or ""; `more`: what came with it.
pub fn modelFailed(a: std.mem.Allocator, at: []const u8, name: []const u8, more: []const u8) ![]const u8 {
    const in = if (more.len > 0) try std.fmt.allocPrint(a, " ({s})", .{more}) else "";
    if (of(name)) |w| return std.fmt.allocPrint(a, model_failed ++ "{s}: {s}{s}", .{ at, w, in });
    return std.fmt.allocPrint(a, model_failed ++ "{s}{s} (error name: {s})", .{ at, in, name });
}

/// "Something went wrong: the file is not there.", in `buf`: what the
/// owner is told of a turn that ended in the error called `name`.
pub fn wentWrong(buf: *[160]u8, name: []const u8) []const u8 {
    const plain = "Something went wrong.";
    if (of(name)) |w| return std.fmt.bufPrint(buf, "Something went wrong: {s}.", .{w}) catch plain;
    return std.fmt.bufPrint(buf, "Something went wrong (error name: {s}).", .{name}) catch plain;
}

const t = std.testing;

test "an_error_is_said_in_words_and_one_without_any_is_marked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "ConnectFailed", "no connection could be opened" },
        .{ "Timeout", "no answer in time" },
        .{ "IMessageNoFiles", "no files can be sent there" },
        .{ "Unexpected", "it failed (error name: Unexpected)" },
        .{ "NoSuchThing", "it failed (error name: NoSuchThing)" },
        .{ "Stopped.", "Stopped." },
        .{ "", "" },
        .{ "answered", "answered" },
        .{ "Time limit reached for this turn.", "Time limit reached for this turn." },
        .{ "Model call failed: Upstream no route", "Model call failed: the provider answers with an error (no route)" },
        .{ "Model call failed at local: Timeout ", "Model call failed at local: no answer in time" },
        .{ "Model call failed: NoSuchThing x y", "Model call failed (x y) (error name: NoSuchThing)" },
        .{ "Model call failed at local: local has no model named x (404).", "Model call failed at local: local has no model named x (404)." },
    }) |x| try t.expectEqualStrings(x[1], try say(a, x[0]));
    var buf: [160]u8 = undefined;
    try t.expectEqualStrings("Something went wrong: the file is not there.", wentWrong(&buf, "FileNotFound"));
    try t.expectEqualStrings("Something went wrong (error name: NoSuchThing).", wentWrong(&buf, "NoSuchThing"));
    for (table) |x| try t.expect(wentWrong(&buf, x[0]).len > "Something went wrong.".len);
}

test "the_log_s_page_has_the_same_words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const js = @embedFile("apps/log/app.js");
    const at = std.mem.indexOf(u8, js, "  var ERRORS = {\n") orelse return error.NoTable;
    const end = std.mem.indexOfPos(u8, js, at, "\n  };\n").?;
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, "  var ERRORS = {");
    for (table, 0..) |x, i| {
        // (in order, so that one is found and none is there twice)
        if (i > 0) try t.expect(std.mem.lessThan(u8, table[i - 1][0], x[0]));
        try t.expect(isName(x[0]) and std.mem.indexOfScalar(u8, x[1], '"') == null);
        try want.print(a, "\n    {s}: \"{s}\",", .{ x[0], x[1] });
    }
    try t.expectEqualStrings(want.items, js[at..end]);
}
