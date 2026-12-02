//! The Mac's Messages app as the phone: texts go out through a script that
//! tells Messages to send, and come in by reading Messages' own database.
//! With an iPhone that forwards its text messages to this Mac, that is SMS.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jv = @import("jv.zig");
const backend = @import("backend.zig");
const text_mod = @import("text.zig");
/// Number and text arrive as arguments, never inside the script.
pub const send_script =
    \\on run argv
    \\  tell application "Messages"
    \\    if (item 3 of argv) is "imessage" then
    \\      set svc to 1st account whose service type = iMessage
    \\    else
    \\      set svc to 1st account whose service type = SMS
    \\    end if
    \\    send (item 2 of argv) to participant (item 1 of argv) of svc
    \\  end tell
    \\end run
;

/// One-to-one chats only (style 45): what a contact wrote in a group is
/// not a text to the owner alone. Newer systems keep the words in
/// attributedBody and leave text empty.
pub const inbox_sql =
    \\SELECT m.ROWID AS id, h.id AS sender, m.text AS text,
    \\  CASE WHEN m.text IS NULL THEN hex(substr(m.attributedBody, 1, 6000)) END AS body,
    \\  strftime('%Y-%m-%dT%H:%M:%S', m.date / 1000000000 + 978307200, 'unixepoch', 'localtime') AS at
    \\FROM message m
    \\JOIN handle h ON h.ROWID = m.handle_id
    \\JOIN chat_message_join j ON j.message_id = m.ROWID
    \\JOIN chat c ON c.ROWID = j.chat_id
    \\WHERE m.is_from_me = 0 AND m.item_type = 0 AND c.style = 45
    \\ORDER BY m.date DESC LIMIT 100
;

/// The owner's own latest texts and what Messages says became of each.
pub const sent_sql =
    \\SELECT m.ROWID AS id, h.id AS recipient, m.text AS text,
    \\  CASE WHEN m.text IS NULL THEN hex(substr(m.attributedBody, 1, 6000)) END AS body,
    \\  m.is_sent AS is_sent, m.is_delivered AS is_delivered, m.error AS error
    \\FROM message m
    \\JOIN handle h ON h.ROWID = m.handle_id
    \\WHERE m.is_from_me = 1 AND m.item_type = 0
    \\ORDER BY m.ROWID DESC LIMIT 200
;

pub const SentRow = struct { id: []const u8, recipient: []const u8, text: []const u8, status: backend.Status };

/// sqlite3's JSON for `sent_sql`; null when it isn't that. A text message
/// has no delivery receipt: Messages marks it sent and no more.
pub fn parseSent(a: Allocator, out: []const u8) !?[]SentRow {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len == 0) return &.{};
    const rows = jv.arr(jv.parse(a, trimmed)) orelse return null;
    var list: std.ArrayList(SentRow) = .empty;
    for (rows) |r| {
        const id = jv.int(jv.get(r, "id")) orelse continue;
        var text: []const u8 = jv.str(jv.get(r, "text")) orelse "";
        if (text.len == 0) if (jv.str(jv.get(r, "body"))) |hex| {
            const raw = try a.alloc(u8, hex.len / 2);
            if (std.fmt.hexToBytes(raw, hex[0 .. raw.len * 2])) |bytes| {
                if (bodyText(bytes)) |t| text = t;
            } else |_| {}
        };
        const failed = (jv.int(jv.get(r, "error")) orelse 0) != 0;
        const delivered = (jv.int(jv.get(r, "is_delivered")) orelse 0) != 0;
        const sent = (jv.int(jv.get(r, "is_sent")) orelse 0) != 0;
        try list.append(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{id}),
            .recipient = jv.str(jv.get(r, "recipient")) orelse "",
            .text = text,
            .status = if (failed) .failed else if (delivered) .delivered else if (sent) .sent else .pending,
        });
    }
    return list.items;
}

/// The words inside an attributedBody: after the class name NSString comes
/// a '+', a length (one byte, or 0x81 and two bytes, or 0x82 and four)
/// and that many bytes of UTF-8. Null when the bytes aren't laid out so.
pub fn bodyText(blob: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, blob, "NSString") orelse return null;
    var i = at + "NSString".len;
    const end = @min(blob.len, i + 8);
    while (i < end and blob[i] != '+') i += 1;
    if (i >= end) return null;
    i += 1;
    if (i >= blob.len) return null;
    var len: usize = blob[i];
    i += 1;
    if (len == 0x81) {
        if (i + 2 > blob.len) return null;
        len = std.mem.readInt(u16, blob[i..][0..2], .little);
        i += 2;
    } else if (len == 0x82) {
        if (i + 4 > blob.len) return null;
        len = std.mem.readInt(u32, blob[i..][0..4], .little);
        i += 4;
    } else if (len >= 0x80) return null;
    // the blob was cut at 6000 bytes: a longer text is shown as far as it goes
    const stop = @min(blob.len, i + len);
    var text = blob[i..stop];
    while (text.len > 0 and !std.unicode.utf8ValidateSlice(text)) text = text[0 .. text.len - 1];
    return if (text.len == 0) null else text;
}

/// sqlite3's JSON as messages; null when it isn't that.
pub fn parseRows(a: Allocator, out: []const u8) !?[]backend.Message {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len == 0) return &.{}; // no rows: sqlite3 prints nothing
    const rows = jv.arr(jv.parse(a, trimmed)) orelse return null;
    var list: std.ArrayList(backend.Message) = .empty;
    for (rows) |r| {
        const sender = jv.str(jv.get(r, "sender")) orelse continue;
        var text: []const u8 = jv.str(jv.get(r, "text")) orelse "";
        if (text.len == 0) if (jv.str(jv.get(r, "body"))) |hex| {
            const raw = try a.alloc(u8, hex.len / 2);
            if (std.fmt.hexToBytes(raw, hex[0 .. raw.len * 2])) |bytes| {
                if (bodyText(bytes)) |t| text = t;
            } else |_| {}
        };
        // a picture or a reaction has no words: nothing to show
        if (text.len == 0) continue;
        try list.append(a, .{
            .id = if (jv.int(jv.get(r, "id"))) |n| try std.fmt.allocPrint(a, "{d}", .{n}) else "",
            .sender = sender,
            .text = text,
            .at = jv.str(jv.get(r, "at")) orelse "",
        });
    }
    return list.items;
}

pub const Messages = struct {
    io: Io,
    db: []const u8,
    osascript: []const u8,
    sqlite: []const u8,

    pub fn backendOf(m: *Messages) backend.Backend {
        return .{ .ctx = m, .sendFn = sendFn, .inboxFn = inboxFn, .aboutFn = aboutFn, .statusFn = statusFn };
    }

    /// The owner's latest texts as Messages holds them; null when the
    /// database can't be read (sending works without that).
    fn sentRows(m: *Messages, a: Allocator) ?[]SentRow {
        const r = std.process.run(a, m.io, .{
            .argv = &.{ m.sqlite, "-readonly", "-json", m.db, sent_sql },
            .stdout_limit = .limited(8 << 20),
            .stderr_limit = .limited(1 << 16),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        }) catch return null;
        const ok = switch (r.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) return null;
        return (parseSent(a, r.stdout) catch null) orelse null;
    }

    fn statusFn(ctx: *anyopaque, a: Allocator, id: []const u8) anyerror!backend.Status {
        const m: *Messages = @ptrCast(@alignCast(ctx));
        const rows = m.sentRows(a) orelse return error.MayNotReadMessages;
        for (rows) |row| if (std.mem.eql(u8, row.id, id)) return row.status;
        return .unknown;
    }

    fn aboutFn(_: *anyopaque) []const u8 {
        return "this Mac's Messages app";
    }

    fn sendFn(ctx: *anyopaque, a: Allocator, number: []const u8, body: []const u8, imessage: bool) anyerror![]const u8 {
        const m: *Messages = @ptrCast(@alignCast(ctx));
        // what was there before, so that the new one can be told apart
        const before = m.sentRows(a);
        const r = std.process.run(a, m.io, .{
            .argv = &.{ m.osascript, "-e", send_script, number, body, if (imessage) "imessage" else "sms" },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 16),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        }) catch |e| return if (e == error.Timeout) error.Timeout else error.MessagesUnreachable;
        const ok = switch (r.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok) {
            const had = before orelse return "";
            // Messages writes the text down a moment after it is told
            var tries: usize = 0;
            while (tries < 4) : (tries += 1) {
                if (m.sentRows(a)) |rows| for (rows) |row| {
                    if (!text_mod.sameNumber(number, row.recipient) or !std.mem.eql(u8, row.text, body)) continue;
                    const old = for (had) |h| {
                        if (std.mem.eql(u8, h.id, row.id)) break true;
                    } else false;
                    if (!old) return row.id;
                };
                m.io.sleep(.fromMilliseconds(400), .awake) catch {};
            }
            return "";
        }
        // -1743: the system has not allowed this program to control Messages
        if (std.mem.indexOf(u8, r.stderr, "-1743") != null or std.mem.indexOf(u8, r.stderr, "Not authorized") != null) return error.MayNotControlMessages;
        return error.MessagesRefused;
    }

    fn inboxFn(ctx: *anyopaque, a: Allocator) anyerror![]backend.Message {
        const m: *Messages = @ptrCast(@alignCast(ctx));
        const r = std.process.run(a, m.io, .{
            .argv = &.{ m.sqlite, "-readonly", "-json", m.db, inbox_sql },
            .stdout_limit = .limited(8 << 20),
            .stderr_limit = .limited(1 << 16),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        }) catch |e| return if (e == error.Timeout) error.Timeout else error.MessagesUnreachable;
        const ok = switch (r.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) {
            if (std.mem.indexOf(u8, r.stderr, "authorization denied") != null or std.mem.indexOf(u8, r.stderr, "unable to open") != null or std.mem.indexOf(u8, r.stderr, "not permitted") != null) return error.MayNotReadMessages;
            return error.NotAnInbox;
        }
        return (try parseRows(a, r.stdout)) orelse error.NotAnInbox;
    }
};

const testing = std.testing;

test "the_words_are_found_inside_an_attributed_body" {
    const head = "\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x12NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x08NSString\x01\x94\x84\x01+";
    try testing.expectEqualStrings("See you at 5", bodyText(head ++ "\x0cSee you at 5\x86\x84\x02iI\x01\x0c").?);
    // a long text: 0x81 and a two-byte length
    var long: [head.len + 3 + 300]u8 = undefined;
    @memcpy(long[0..head.len], head);
    long[head.len] = 0x81;
    std.mem.writeInt(u16, long[head.len + 1 ..][0..2], 300, .little);
    @memset(long[head.len + 3 ..], 'x');
    try testing.expectEqual(@as(usize, 300), bodyText(&long).?.len);
    // cut short, as a blob longer than what was read: what is there is shown
    try testing.expectEqual(@as(usize, 100), bodyText(long[0 .. head.len + 3 + 100]).?.len);
    try testing.expect(bodyText("no string here") == null);
    try testing.expect(bodyText("NSString with no plus sign after it") == null);
}

test "sqlite_rows_become_messages_and_wordless_ones_are_left_out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // "NSString" + "\x01+" + length 2 + "Hi"
    const rows =
        \\[{"id":7,"sender":"+48600100200","text":"See you at 5","body":null,"at":"2026-12-01T10:02:00"},
        \\{"id":6,"sender":"+48601222333","text":null,"body":"4E53537472696E67012B024869","at":"2026-12-01T09:00:00"},
        \\{"id":5,"sender":"+48601222333","text":null,"body":null,"at":"2026-12-01T08:00:00"}]
    ;
    const got = (try parseRows(a, rows)).?;
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("7", got[0].id);
    try testing.expectEqualStrings("See you at 5", got[0].text);
    try testing.expectEqualStrings("Hi", got[1].text);
    try testing.expectEqual(@as(usize, 0), (try parseRows(a, "\n")).?.len);
    try testing.expect((try parseRows(a, "Error: no such table")) == null);
}

test "what_became_of_the_owners_own_texts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows =
        \\[{"id":12,"recipient":"+48601222333","text":"Is Thursday fine?","body":null,"is_sent":1,"is_delivered":0,"error":0},
        \\{"id":11,"recipient":"+48602333444","text":"Coffee?","body":null,"is_sent":1,"is_delivered":1,"error":0},
        \\{"id":10,"recipient":"+48601222333","text":null,"body":"4E53537472696E67012B024869","is_sent":0,"is_delivered":0,"error":22},
        \\{"id":9,"recipient":"+48601222333","text":"x","body":null,"is_sent":0,"is_delivered":0,"error":0}]
    ;
    const got = (try parseSent(a, rows)).?;
    try testing.expectEqual(@as(usize, 4), got.len);
    try testing.expectEqual(backend.Status.sent, got[0].status);
    try testing.expectEqualStrings("12", got[0].id);
    try testing.expectEqual(backend.Status.delivered, got[1].status);
    try testing.expectEqual(backend.Status.failed, got[2].status);
    try testing.expectEqualStrings("Hi", got[2].text);
    try testing.expectEqual(backend.Status.pending, got[3].status);
    try testing.expect((try parseSent(a, "Error: no such column")) == null);
}
