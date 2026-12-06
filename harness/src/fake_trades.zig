//! `harness-fake --mcp --trades`: the stand-in for callmcp, smsmcp,
//! mailmcp and calmcp in the tests of contact tools as money tools and of
//! a guest's call (core.zig). Its
//! tools take the fields the real ones take and reach nobody:
//! `call_start`, `call_say`, `call_end`, `sms_send`, `sms_guarded` and
//! `cal_create`; started as `--mcp --trades mail` it has `mail_send`
//! alone (a server with a mail tool is a mail server to harness, whose
//! other results would not count as outside text); started as
//! `--mcp --trades guests` it has `call_guest` and `sms_guest` too, with
//! the marks callmcp and smsmcp put on them. Each call writes `{"tool", "args"}` as a line
//! of `calls.jsonl` in its folder (state/mcp/NAME) and answer the file
//! `say-TOOL` of that folder when there is one, else a fixed line.
const std = @import("std");
const Io = std.Io;

const tools_json =
    \\{"tools":[{"name":"call_start","description":"Opens a call to a contact, for a stated purpose.","inputSchema":{"type":"object","properties":{"contact":{"type":"string"},"purpose":{"type":"string"}},"required":["contact","purpose"]}},{"name":"call_say","description":"Says one line in the open call.","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}},{"name":"call_end","description":"Ends the call.","inputSchema":{"type":"object","properties":{}}},{"name":"sms_send","description":"Texts a contact.","inputSchema":{"type":"object","properties":{"contact":{"type":"string"},"text":{"type":"string"}},"required":["contact","text"]}},{"name":"sms_guarded","description":"Texts any other contact.","inputSchema":{"type":"object","properties":{"contact":{"type":"string"},"text":{"type":"string"}},"required":["contact","text"]}},{"name":"cal_create","description":"Creates an event.","inputSchema":{"type":"object","properties":{"title":{"type":"string"},"start":{"type":"string"},"minutes":{"type":"integer"}},"required":["title","start"]}}]}
;

/// With the guest tools, as callmcp and smsmcp list them with guests = ask.
const guest_tools_json = tools_json[0 .. tools_json.len - 2] ++
    \\,{"name":"call_guest","description":"Phones a number that is not a listed contact.","inputSchema":{"type":"object","properties":{"number":{"type":"string"},"said_to_be":{"type":"string"},"purpose":{"type":"string"}},"required":["number","said_to_be","purpose"]},"annotations":{"destructiveHint":true},"_meta":{"anthropic/requiresUserInteraction":true}},{"name":"sms_guest","description":"Texts a number that is not a listed contact.","inputSchema":{"type":"object","properties":{"number":{"type":"string"},"said_to_be":{"type":"string"},"text":{"type":"string"}},"required":["number","said_to_be","text"]},"annotations":{"destructiveHint":true},"_meta":{"anthropic/requiresUserInteraction":true}}]}
;

const mail_tools_json =
    \\{"tools":[{"name":"mail_send","description":"Sends a mail.","inputSchema":{"type":"object","properties":{"mailbox":{"type":"string"},"to":{"type":"string"},"subject":{"type":"string"},"text":{"type":"string"}},"required":["to","subject","text"]}}]}
;

const names = [_][]const u8{ "call_start", "call_say", "call_end", "sms_send", "sms_guarded", "mail_send", "cal_create", "call_guest", "sms_guest" };

pub const Kind = enum { trades, mail, guests };

fn textResult(a: std.mem.Allocator, text: []const u8, is_error: bool) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"isError\":{}}}", .{ std.json.fmt(text, .{}), is_error });
}

fn fileOf(io: Io, a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, name, a, .limited(1 << 20)) catch null;
}

fn call(io: Io, a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    const params = v.object.get("params") orelse return textResult(a, "no params", true);
    if (params != .object) return textResult(a, "bad params", true);
    const name_v = params.object.get("name") orelse return textResult(a, "no name", true);
    const name = if (name_v == .string) name_v.string else "";
    const known = for (names) |n| {
        if (std.mem.eql(u8, n, name)) break true;
    } else false;
    if (!known) return textResult(a, "unknown tool", true);
    const args: std.json.Value = params.object.get("arguments") orelse .null;
    const old = fileOf(io, a, "calls.jsonl") orelse "";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "calls.jsonl", .data = try std.fmt.allocPrint(a, "{s}{{\"tool\":\"{s}\",\"args\":{s}}}\n", .{ old, name, try std.json.Stringify.valueAlloc(a, args, .{}) }) });
    if (fileOf(io, a, try std.fmt.allocPrint(a, "say-{s}", .{name}))) |said| return textResult(a, said, false);
    return textResult(a, try std.fmt.allocPrint(a, "{s}: done (a stand-in; nobody was reached).", .{name}), false);
}

fn send(io: Io, line: []const u8) void {
    const out = Io.File.stdout();
    out.writeStreamingAll(io, line) catch {};
    out.writeStreamingAll(io, "\n") catch {};
}

/// The server on stdio, until stdin ends.
pub fn run(io: Io, gpa: std.mem.Allocator, kind: Kind) u8 {
    var buf: [1 << 16]u8 = undefined;
    var r = Io.File.stdin().reader(io, &buf);
    while (true) {
        const line = (r.interface.takeDelimiter('\n') catch return 1) orelse return 0;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
        if (v != .object) continue;
        const idv = v.object.get("id") orelse continue;
        const method = if (v.object.get("method")) |m| (if (m == .string) m.string else "") else continue;
        const id_json = std.json.Stringify.valueAlloc(a, idv, .{}) catch return 1;
        const result: []const u8 = if (std.mem.eql(u8, method, "initialize"))
            "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"trades\",\"version\":\"1\"}}"
        else if (std.mem.eql(u8, method, "tools/list"))
            switch (kind) {
                .trades => tools_json,
                .mail => mail_tools_json,
                .guests => guest_tools_json,
            }
        else if (std.mem.eql(u8, method, "tools/call"))
            call(io, a, v) catch return 1
        else
            "{}";
        send(io, std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result }) catch return 1);
    }
}
