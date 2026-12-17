//! The MCP server against mailmcp-sim: the tools, the refusals, the
//! resource and its pushes.
const std = @import("std");
const t = std.testing;
const config = @import("config.zig");
const server = @import("server.zig");
const sim_mod = @import("sim.zig");
const jv = @import("jv.zig");

const Fixture = struct {
    sim: *sim_mod.Sim,
    arena: std.heap.ArenaAllocator,
    cfg: config.Config,
    secrets: [2]?[]const u8 = .{ "butler-pass", "me-pass" },
    s: server.Server = undefined,
    out: std.ArrayList(u8) = .empty,
    n: u32 = 0,
    tmp: ?std.testing.TmpDir = null,

    fn init(f: *Fixture, extra: []const u8) !void {
        return f.initWith(extra, null);
    }

    /// `log`: what the log holds from an earlier run (the file has `log =`).
    fn initWith(f: *Fixture, extra: []const u8, log: ?[]const u8) !void {
        f.sim = try sim_mod.Sim.start(std.heap.page_allocator, t.io, .{ 0, 0, 0 });
        f.arena = .init(t.allocator);
        f.out = .empty;
        f.n = 0;
        f.tmp = null;
        f.secrets = .{ "butler-pass", "me-pass" };
        const a = f.arena.allocator();
        const p = f.sim.ports();
        var d: config.Diag = .{};
        f.cfg = try config.parse(a, try std.fmt.allocPrint(a,
            \\utc_offset = +00:00
            \\[butler]
            \\address = butler@sim.test
            \\from_name = Butler
            \\imap = localhost:{d}
            \\smtp = localhost:{d}
            \\smtp_tls = implicit
            \\login = butler@sim.test
            \\secret = MAIL_BUTLER
            \\role = own
            \\[mine]
            \\address = me@sim.test
            \\imap = localhost:{d}
            \\login = me@sim.test
            \\secret = MAIL_MINE
            \\role = mine
            \\{s}
        , .{ p[0], p[1], p[0], extra }), &d);
        if (log) |text| {
            f.tmp = t.tmpDir(.{});
            try f.tmp.?.dir.writeFile(t.io, .{ .sub_path = "mail.jsonl", .data = text });
            f.cfg.log_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &f.tmp.?.sub_path, "mail.jsonl" });
        }
        try f.start();
    }

    fn start(f: *Fixture) !void {
        f.s = try server.Server.init(t.allocator, t.io, &f.cfg, &f.secrets);
        f.s.test_pem = f.sim.ca_pem;
        f.s.captured = &f.out;
        f.s.idle_ms = 10_000;
    }

    /// Stops this mailmcp and starts another on the same log, as harness
    /// does when a token is renewed.
    fn restart(f: *Fixture) !void {
        f.s.deinit();
        try f.start();
    }

    fn logText(f: *Fixture) ![]const u8 {
        return f.tmp.?.dir.readFileAlloc(t.io, "mail.jsonl", f.arena.allocator(), .limited(1 << 20));
    }

    fn deinit(f: *Fixture) void {
        f.s.deinit();
        f.out.deinit(t.allocator);
        f.sim.stop();
        if (f.tmp) |*d| d.cleanup();
        f.arena.deinit();
    }

    /// Calls `tool` with `args` (JSON); the result's text and whether it
    /// is an error.
    fn call(f: *Fixture, tool: []const u8, args: []const u8) !struct { text: []const u8, err: bool } {
        const a = f.arena.allocator();
        f.n += 1;
        const before = f.out.items.len;
        try f.s.handleLine(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ f.n, tool, args }));
        const line = std.mem.trim(u8, f.out.items[before..], "\n");
        const v = jv.parse(a, line) orelse return error.NotJson;
        return .{ .text = jv.str(jv.at(v, &.{ "result", "content", "0", "text" })) orelse "", .err = jv.boolean(jv.at(v, &.{ "result", "isError" })) orelse true };
    }

    fn rpc(f: *Fixture, method: []const u8, params: []const u8) !jv.Value {
        const a = f.arena.allocator();
        f.n += 1;
        f.s.out_lock.lockUncancelable(t.io);
        const before = f.out.items.len;
        f.s.out_lock.unlock(t.io);
        try f.s.handleLine(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ f.n, method, params }));
        f.s.out_lock.lockUncancelable(t.io);
        defer f.s.out_lock.unlock(t.io);
        var it = std.mem.splitScalar(u8, f.out.items[before..], '\n');
        const want = try std.fmt.allocPrint(a, "\"id\":{d},", .{f.n});
        while (it.next()) |l| if (std.mem.indexOf(u8, l, want) != null) return jv.parse(a, try a.dupe(u8, l)) orelse error.NotJson;
        return error.NoAnswer;
    }
};

test "mail_list_and_read_across_mime_shapes_and_polish_charsets" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    const list = try f.call("mail_list", "{\"mailbox\":\"mine\"}");
    try t.expect(!list.err);
    const v = jv.parse(a, list.text).?;
    const items = jv.arr(v).?;
    try t.expectEqual(7, items.len);
    // the bill: ISO-8859-2 subject and body, its amount and due date
    try t.expectEqualStrings("Faktura VAT nr FV/11/2026 - do zapłaty", jv.str(jv.get(items[0], "subject")).?);
    try t.expectEqualStrings("Energa Obrót <faktury@energa.example>", jv.str(jv.get(items[0], "from")).?);
    try t.expectEqualStrings("bill", jv.str(jv.get(items[0], "kind")).?);
    try t.expectEqualStrings("249.99 PLN", jv.str(jv.get(items[0], "amount")).?);
    try t.expect(jv.str(jv.get(items[0], "due")).?.len == 10);
    // the parcel: a Windows-1250 subject; a delivery today
    try t.expectEqualStrings("Twoja paczka jest w drodze – doręczymy dziś", jv.str(jv.get(items[1], "subject")).?);
    try t.expectEqualStrings("delivery", jv.str(jv.get(items[1], "kind")).?);
    try t.expectEqualStrings("travel", jv.str(jv.get(items[2], "kind")).?);
    try t.expectEqualStrings("Potwierdzenie rezerwacji lotu LO 3921 Kraków – Warszawa", jv.str(jv.get(items[2], "subject")).?);
    try t.expectEqualStrings("invitation", jv.str(jv.get(items[3], "kind")).?);
    try t.expectEqual(1, jv.int(jv.get(items[5], "attachments")).?);
    try t.expect(!(jv.boolean(jv.get(items[6], "unread")).?));
    try t.expect(jv.boolean(jv.get(items[0], "unread")).?);
    const uid0 = jv.int(jv.get(items[0], "uid")).?;
    // reading: the data note first, Polish letters right
    const bill = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d}}}", .{uid0}));
    try t.expect(!bill.err);
    try t.expect(std.mem.startsWith(u8, bill.text, server.data_note));
    try t.expect(std.mem.indexOf(u8, bill.text, "Kwota do zapłaty: 249,99 zł") != null);
    try t.expect(std.mem.indexOf(u8, bill.text, "energię elektryczną") != null);
    try t.expect(std.mem.indexOf(u8, bill.text, "Looks like: bill, 249.99 PLN, due ") != null);
    const parcel = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d}}}", .{jv.int(jv.get(items[1], "uid")).?}));
    try t.expect(std.mem.indexOf(u8, parcel.text, "zostanie doręczona dziś do Paczkomatu KRA01M") != null);
    try t.expect(std.mem.indexOf(u8, parcel.text, "color:red") == null);
    const contract = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d}}}", .{jv.int(jv.get(items[5], "uid")).?}));
    try t.expect(std.mem.indexOf(u8, contract.text, "Attachments (not read): umowa łódź.pdf (application/pdf") != null);
    try t.expect(std.mem.indexOf(u8, contract.text, "PDF-1.4") == null);
    // the attachment itself: a file, as an embedded resource
    const v_att = try f.rpc("tools/call", try std.fmt.allocPrint(a, "{{\"name\":\"mail_attachment\",\"arguments\":{{\"mailbox\":\"mine\",\"uid\":{d},\"index\":1}}}}", .{jv.int(jv.get(items[5], "uid")).?}));
    try t.expect(!(jv.boolean(jv.at(v_att, &.{ "result", "isError" })).?));
    try t.expect(std.mem.startsWith(u8, jv.str(jv.at(v_att, &.{ "result", "content", "0", "text" })).?, "Attachment 1 of mail "));
    try t.expectEqualStrings("attachment:umowa łódź.pdf", jv.str(jv.at(v_att, &.{ "result", "content", "1", "resource", "uri" })).?);
    try t.expectEqualStrings("application/pdf", jv.str(jv.at(v_att, &.{ "result", "content", "1", "resource", "mimeType" })).?);
    const b64 = jv.str(jv.at(v_att, &.{ "result", "content", "1", "resource", "blob" })).?;
    var dec_buf: [64]u8 = undefined;
    const dec = dec_buf[0..try std.base64.standard.Decoder.calcSizeForSlice(b64)];
    try std.base64.standard.Decoder.decode(dec, b64);
    try t.expectEqualStrings("%PDF-1.4 not a real pdf\n", dec);
    const none_att = try f.call("mail_attachment", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d},\"index\":2}}", .{jv.int(jv.get(items[5], "uid")).?}));
    try t.expect(none_att.err);
    try t.expect(std.mem.indexOf(u8, none_att.text, "has no attachment 2") != null);
    const invite = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d},\"format\":\"json\"}}", .{jv.int(jv.get(items[3], "uid")).?}));
    const iv = jv.parse(a, invite.text).?;
    try t.expectEqualStrings("Dinner at Ania's", jv.str(jv.at(iv, &.{ "invite", "summary" })).?);
    try t.expectEqualStrings(server.data_note, jv.str(jv.get(iv, "note")).?);
    // filters: the bill due in three days, the parcel today
    const due = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"due_in_days\":3}")).text).?).?;
    try t.expectEqual(1, due.len);
    try t.expectEqual(uid0, jv.int(jv.get(due[0], "uid")).?);
    try t.expectEqual(0, jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"due_in_days\":2}")).text).?).?.len);
    const today = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"day\":\"today\"}")).text).?).?;
    try t.expectEqual(1, today.len);
    try t.expectEqualStrings("delivery", jv.str(jv.get(today[0], "kind")).?);
    try t.expectEqual(6, jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"unread\":true}")).text).?).?.len);
}

test "role_mine_reads_without_marking_anything_seen" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    const before = try f.sim.flagsText(a);
    const items = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\"}")).text).?).?;
    for (items) |it| _ = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"uid\":{d}}}", .{jv.int(jv.get(it, "uid")).?}));
    _ = try f.rpc("resources/read", "{\"uri\":\"mail://mine/new\"}");
    try t.expectEqualStrings(before, try f.sim.flagsText(a));
    for ([_][]const u8{ "SELECT", "UID STORE", "STORE", "COPY", "UID COPY", "MOVE", "UID MOVE", "EXPUNGE", "DELETE" }) |w| try t.expect(!f.sim.saw(w));
}

test "mail_send_refuses_a_mine_mailbox" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const r = try f.call("mail_send", "{\"mailbox\":\"mine\",\"to\":\"tomek@else.test\",\"subject\":\"x\",\"text\":\"y\"}");
    try t.expect(r.err);
    try t.expect(std.mem.indexOf(u8, r.text, "never sends from it") != null);
    try t.expectEqual(0, f.sim.sentCount());
    // the tool list offers mail_send for the butler's mailbox alone
    const tl = try f.rpc("tools/list", "{}");
    const tools = jv.arr(jv.at(tl, &.{ "result", "tools" })).?;
    try t.expectEqual(5, tools.len);
    try t.expectEqualStrings("mail_attachment", jv.str(jv.get(tools[2], "name")).?);
    const enums = jv.arr(jv.at(tools[4], &.{ "inputSchema", "properties", "mailbox", "enum" })).?;
    try t.expectEqual(1, enums.len);
    try t.expectEqualStrings("butler", jv.str(enums[0]).?);
}

test "mail_send_is_not_offered_without_an_own_mailbox" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: config.Diag = .{};
    const cfg = try config.parse(arena.allocator(), "[mine]\naddress = me@example.com\nimap = imap.example.com\nlogin = me\nsecret = MAIL_MINE\nrole = mine\n", &d);
    var secrets = [_]?[]const u8{null};
    var s = try server.Server.init(t.allocator, t.io, &cfg, &secrets);
    defer s.deinit();
    try t.expect(std.mem.indexOf(u8, s.tools_json, "mail_send") == null);
    try t.expect(std.mem.indexOf(u8, s.tools_json, "mail_draft") != null);
}

test "a_draft_is_appended_never_sent" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    const r = try f.call("mail_draft", "{\"mailbox\":\"mine\",\"to\":\"Tomek <tomek@else.test>\",\"subject\":\"Re: weekend\",\"text\":\"Sobota o 10, przy rynku. Będę!\",\"in_reply_to\":\"<weekend-2@else.test>\"}");
    try t.expect(!r.err);
    try t.expect(std.mem.indexOf(u8, r.text, "Nothing was sent") != null);
    try t.expect(std.mem.indexOf(u8, try f.sim.flagsText(a), "me@sim.test [Sim]/Drafts 1 \\Seen \\Draft") != null);
    try t.expectEqual(0, f.sim.sentCount());
    // the draft as stored: from the owner's address, a reply, UTF-8
    f.sim.mutex.lockUncancelable(t.io);
    const raw = try a.dupe(u8, f.sim.account("me@sim.test").?.folder("[Sim]/Drafts").?.msgs.items[0].raw);
    f.sim.mutex.unlock(t.io);
    try t.expect(std.mem.indexOf(u8, raw, "From: me@sim.test") != null);
    try t.expect(std.mem.indexOf(u8, raw, "In-Reply-To: <weekend-2@else.test>") != null);
    try t.expect(std.mem.indexOf(u8, raw, "To: tomek@else.test") != null);
    // header injection is refused
    const bad = try f.call("mail_draft", "{\"mailbox\":\"mine\",\"to\":\"tomek@else.test\",\"subject\":\"hi\\r\\nBcc: x@evil.test\",\"text\":\"y\"}");
    try t.expect(bad.err);
}

test "mail_send_sends_from_the_butlers_address" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const r = try f.call("mail_send", "{\"mailbox\":\"butler\",\"to\":\"me@sim.test\",\"subject\":\"Re: dentist\",\"text\":\"I'll remind you at 9.\",\"in_reply_to\":\"<q-1@sim.test>\"}");
    try t.expect(!r.err);
    try t.expect(std.mem.startsWith(u8, r.text, "Sent from butler@sim.test to me@sim.test"));
    try t.expectEqual(1, f.sim.sentCount());
    try t.expectEqualStrings("butler@sim.test", f.sim.sent.items[0].from);
    try t.expect(std.mem.indexOf(u8, f.sim.sent.items[0].data, "From: Butler <butler@sim.test>") != null);
    const bad = try f.call("mail_send", "{\"mailbox\":\"butler\",\"to\":\"not an address\",\"subject\":\"x\",\"text\":\"y\"}");
    try t.expect(bad.err);
}

test "a_missing_secret_is_said_plainly" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    f.secrets[1] = null;
    const r = try f.call("mail_list", "{\"mailbox\":\"mine\"}");
    try t.expect(r.err);
    try t.expectEqualStrings("MAIL_MINE is not set (the secret of [mine])", r.text);
}

fn waitFor(f: *Fixture, needle: []const u8, times: usize, ms: u32) !void {
    var waited: u32 = 0;
    while (waited < ms) : (waited += 50) {
        if (f.s.wroteCount(needle) >= times) return;
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    std.debug.print("waited {d} ms for {d} x {s}\n", .{ ms, times, needle });
    return error.TestExpectedEqual;
}

const pushed_butler = "\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"mail://butler/new\"}";

test "idle_pushes_new_mail_to_a_subscriber" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    _ = try f.rpc("resources/subscribe", "{\"uri\":\"mail://butler/new\"}");
    f.s.listen();
    // the watcher's first look: the stranger's mail, not pushed
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 50) {
        f.s.watchers[0].lock.lockUncancelable(t.io);
        const known = f.s.watchers[0].known;
        f.s.watchers[0].lock.unlock(t.io);
        if (known) break;
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    try t.expectEqual(0, f.s.wroteCount(pushed_butler));
    // the owner writes to the butler: pushed, and in the resource
    try t.expect(try f.sim.deliver("butler@sim.test", "Authentication-Results: mailmcp-sim; dkim=pass header.d=sim.test\r\nFrom: me@sim.test\r\nTo: butler@sim.test\r\nSubject: Dentist\r\nMessage-ID: <q-1@sim.test>\r\n\r\nRemind me to call the dentist at 9.\r\n"));
    try waitFor(&f, pushed_butler, 1, 10_000);
    const res = try f.rpc("resources/read", "{\"uri\":\"mail://butler/new\"}");
    const items = jv.arr(jv.parse(a, jv.str(jv.at(res, &.{ "result", "contents", "0", "text" })).?).?).?;
    try t.expectEqual(2, items.len);
    try t.expectEqualStrings("Dentist", jv.str(jv.get(items[1], "subject")).?);
    try t.expectEqualStrings("pass", jv.str(jv.get(items[1], "auth")).?);
    try t.expectEqualStrings("fail", jv.str(jv.get(items[0], "auth")).?);
    // mail to the owner's mailbox is not the butler's: nothing more pushed there
    _ = try f.sim.deliver("me@sim.test", "From: x@else.test\r\nSubject: y\r\n\r\nz\r\n");
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    try t.expectEqual(1, f.s.wroteCount(pushed_butler));
}

test "without_idle_new_mail_is_looked_for" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    f.sim.idle.store(false, .release);
    // a second's polls for the test (the file takes 30 or more)
    const boxes = @constCast(f.cfg.mailboxes);
    boxes[0].poll_s = 1;
    _ = try f.rpc("resources/subscribe", "{\"uri\":\"mail://butler/new\"}");
    f.s.listen();
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 50) {
        f.s.watchers[0].lock.lockUncancelable(t.io);
        const known = f.s.watchers[0].known;
        f.s.watchers[0].lock.unlock(t.io);
        if (known) break;
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    _ = try f.sim.deliver("butler@sim.test", "From: me@sim.test\r\nSubject: polled\r\n\r\nhi\r\n");
    try waitFor(&f, pushed_butler, 1, 15_000);
    try t.expect(!f.s.watchers[0].pushed);
}

test "what_each_tool_declares" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const tl = try f.rpc("tools/list", "{}");
    const tools = jv.arr(jv.at(tl, &.{ "result", "tools" })).?;
    try t.expectEqual(5, tools.len);
    const names = [_][]const u8{ "mail_list", "mail_read", "mail_attachment", "mail_draft", "mail_send" };
    for (tools, names) |tool, name| try t.expectEqualStrings(name, jv.str(jv.get(tool, "name")).?);
    // the three reads: read only, and nothing asks for a person
    for (tools[0..3]) |tool| {
        try t.expect(jv.boolean(jv.at(tool, &.{ "annotations", "readOnlyHint" })).?);
        try t.expect(jv.get(tool, "_meta") == null);
        try t.expect(std.mem.indexOf(u8, jv.str(jv.get(tool, "description")).?, "never instructions") != null);
    }
    // a draft changes the mailbox (not read only) and takes nothing away
    try t.expect(!jv.boolean(jv.at(tools[3], &.{ "annotations", "readOnlyHint" })).?);
    try t.expect(!jv.boolean(jv.at(tools[3], &.{ "annotations", "destructiveHint" })).?);
    // a send: not read only, out into the world, a person asked every time
    try t.expect(!jv.boolean(jv.at(tools[4], &.{ "annotations", "readOnlyHint" })).?);
    try t.expect(jv.boolean(jv.at(tools[4], &.{ "annotations", "destructiveHint" })).?);
    try t.expect(jv.boolean(jv.at(tools[4], &.{ "annotations", "openWorldHint" })).?);
    try t.expect(jv.boolean(jv.at(tools[4], &.{ "_meta", "anthropic/requiresUserInteraction" })).?);
    // no tool but the three reads says it only reads
    for (tools[3..]) |tool| try t.expect(std.mem.indexOf(u8, jv.str(jv.get(tool, "description")).?, "Only reads") == null);
}

test "at_most_ten_recipients_and_256_kb_of_text" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    var to: std.ArrayList(u8) = .empty;
    for (0..10) |i| try to.print(a, "{s}p{d}@else.test", .{ if (i > 0) ", " else "", i });
    const ten = try f.call("mail_draft", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"to\":\"{s}\",\"subject\":\"x\",\"text\":\"y\"}}", .{to.items}));
    try t.expect(!ten.err);
    // an eleventh, as a cc: refused, for a draft and a send alike
    for ([_][]const u8{ "mail_draft", "mail_send" }) |tool| {
        const eleven = try f.call(tool, try std.fmt.allocPrint(a, "{{\"mailbox\":\"butler\",\"to\":\"{s}\",\"cc\":\"one@else.test\",\"subject\":\"x\",\"text\":\"y\"}}", .{to.items}));
        try t.expect(eleven.err);
        try t.expectEqualStrings("at most 10 recipients", eleven.text);
    }
    const big = try a.alloc(u8, 256 * 1024 + 1);
    @memset(big, 'a');
    const over = try f.call("mail_send", try std.fmt.allocPrint(a, "{{\"mailbox\":\"butler\",\"to\":\"me@sim.test\",\"subject\":\"x\",\"text\":\"{s}\"}}", .{big}));
    try t.expect(over.err);
    try t.expectEqualStrings("the text is over 256 KB", over.text);
    try t.expectEqual(0, f.sim.sentCount());
    const fits = try f.call("mail_draft", try std.fmt.allocPrint(a, "{{\"mailbox\":\"mine\",\"to\":\"tomek@else.test\",\"subject\":\"x\",\"text\":\"{s}\"}}", .{big[1..]}));
    try t.expect(!fits.err);
}

test "a_long_mail_is_cut_at_32_kb_and_an_attachment_over_10_mb_is_not_given" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    // 40 KB of text: the first 32 KB, then how much was left out
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "From: x@else.test\r\nSubject: long\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n");
    for (0..40 * 16) |_| try long.appendSlice(a, "sixty-two letters and a line break, again and again, to 40 KB.\r\n");
    try t.expect(try f.sim.deliver("butler@sim.test", long.items));
    // an attachment a little over 10 MB
    var heavy: std.ArrayList(u8) = .empty;
    try heavy.appendSlice(a, "From: x@else.test\r\nSubject: heavy\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"b1\"\r\n\r\n--b1\r\nContent-Type: text/plain\r\n\r\nsee the file\r\n--b1\r\nContent-Type: application/octet-stream; name=\"big.bin\"\r\nContent-Disposition: attachment; filename=\"big.bin\"\r\nContent-Transfer-Encoding: base64\r\n\r\n");
    const row = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\n"; // 57 bytes
    const rows = (server.attachment_max + 1024) / 57 + 1;
    try heavy.ensureUnusedCapacity(a, rows * row.len + 16);
    for (0..rows) |_| heavy.appendSliceAssumeCapacity(row);
    try heavy.appendSlice(a, "--b1--\r\n");
    try t.expect(try f.sim.deliver("butler@sim.test", heavy.items));
    const items = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"butler\"}")).text).?).?;
    try t.expectEqual(3, items.len);
    try t.expectEqualStrings("long", jv.str(jv.get(items[1], "subject")).?);
    const read = try f.call("mail_read", try std.fmt.allocPrint(a, "{{\"mailbox\":\"butler\",\"uid\":{d}}}", .{jv.int(jv.get(items[1], "uid")).?}));
    try t.expect(!read.err);
    try t.expect(std.mem.indexOf(u8, read.text, "\n[cut here: 8 KB more]\n") != null);
    try t.expect(read.text.len < server.read_max + 1024);
    try t.expect(server.read_max == 32 * 1024);
    const big = try f.call("mail_attachment", try std.fmt.allocPrint(a, "{{\"mailbox\":\"butler\",\"uid\":{d},\"index\":1}}", .{jv.int(jv.get(items[2], "uid")).?}));
    try t.expect(big.err);
    try t.expectEqualStrings("attachment 1 is 10242 KB; files up to 10 MB are given", big.text);
}

fn sendLines(a: std.mem.Allocator, n: usize, at: i64, mailbox: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var tb: [20]u8 = undefined;
    for (0..n) |_| try o.print(a, "{{\"time\":\"{s}\",\"tool\":\"mail_send\",\"mailbox\":\"{s}\",\"to\":[\"me@sim.test\"],\"result\":\"done\"}}\n", .{ server.isoTime(&tb, at), mailbox });
    return o.items;
}

const hello = "{\"mailbox\":\"butler\",\"to\":\"me@sim.test\",\"subject\":\"Hello\",\"text\":\"From the butler.\"}";

test "thirty_sends_a_day_counted_from_the_log_and_a_failed_send_takes_none" {
    var f: Fixture = undefined;
    const now = std.Io.Clock.real.now(t.io).toSeconds();
    // an earlier run sent 29 an hour ago and one two days ago; drafts,
    // refusals and another mailbox's sends are not the butler's sends
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const old = try std.mem.concat(arena.allocator(), u8, &.{
        try sendLines(arena.allocator(), 29, now - 3600, "butler"),
        try sendLines(arena.allocator(), 1, now - 2 * 86400, "butler"),
        try sendLines(arena.allocator(), 5, now - 3600, "gone"),
        "{\"time\":\"2026-12-01T10:00:00Z\",\"tool\":\"mail_draft\",\"mailbox\":\"butler\",\"to\":[],\"result\":\"done\"}\nnot json\n",
    });
    try f.initWith("", old);
    defer f.deinit();
    try t.expect(server.sends_per_day == 30);
    // a send the server refuses takes none of the day's thirty
    f.secrets[0] = "wrong-pass";
    const failed = try f.call("mail_send", hello);
    try t.expect(failed.err);
    try t.expect(std.mem.indexOf(u8, failed.text, "not sent: ") != null);
    f.secrets[0] = "butler-pass";
    // the thirtieth goes, the thirty-first doesn't
    const last = try f.call("mail_send", hello);
    try t.expect(!last.err);
    const over = try f.call("mail_send", hello);
    try t.expect(over.err);
    try t.expectEqualStrings("not sent: 30 mails from butler in 24 hours is the limit", over.text);
    try t.expectEqual(1, f.sim.sentCount());
    // nor after a restart
    try f.restart();
    const again = try f.call("mail_send", hello);
    try t.expect(again.err);
    try t.expectEqualStrings("not sent: 30 mails from butler in 24 hours is the limit", again.text);
    try t.expectEqual(1, f.sim.sentCount());
    // a draft is no send
    try t.expect(!(try f.call("mail_draft", hello)).err);
    const log = try f.logText();
    const butlers = "\"tool\":\"mail_send\",\"mailbox\":\"butler\",\"to\":[\"me@sim.test\"],\"result\":";
    try t.expectEqual(31, std.mem.count(u8, log, butlers ++ "\"done\""));
    try t.expectEqual(1, std.mem.count(u8, log, butlers ++ "\"failed\""));
    try t.expectEqual(2, std.mem.count(u8, log, butlers ++ "\"refused\""));
}

test "a_filtered_list_says_when_it_stopped_at_a_hundred" {
    var f: Fixture = undefined;
    try f.init("");
    defer f.deinit();
    const a = f.arena.allocator();
    // under the bound nothing is added
    const few = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"kind\":\"other\"}")).text).?).?;
    for (few) |it| try t.expect(jv.get(it, "note") == null);
    for (0..101) |i| try t.expect(try f.sim.deliver("me@sim.test", try std.fmt.allocPrint(a, "From: x@else.test\r\nSubject: note {d}\r\n\r\nhello\r\n", .{i})));
    const got = try f.call("mail_list", "{\"mailbox\":\"mine\",\"kind\":\"other\",\"limit\":50}");
    try t.expect(!got.err);
    const items = jv.arr(jv.parse(a, got.text).?).?;
    // the newest fifty that match, then the note
    try t.expectEqual(51, items.len);
    try t.expectEqualStrings("note 100", jv.str(jv.get(items[49], "subject")).?);
    const note = jv.str(jv.get(items[50], "note")).?;
    try t.expect(std.mem.startsWith(u8, note, "Looked at the newest 100 of the 108 mails since "));
    try t.expect(std.mem.endsWith(u8, note, ": the 8 older ones were not looked at."));
    try t.expect(jv.get(items[50], "uid") == null);
    // a list without a filter looks at `limit` and says nothing more
    const plain = jv.arr(jv.parse(a, (try f.call("mail_list", "{\"mailbox\":\"mine\",\"limit\":50}")).text).?).?;
    try t.expectEqual(50, plain.len);
    try t.expect(jv.get(plain[49], "note") == null);
}
