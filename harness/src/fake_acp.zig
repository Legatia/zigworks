//! `harness-fake --acp`: a stand-in for an agent harness that speaks the
//! Agent Client Protocol on stdio, for the tests of acp.zig and of
//! workers. What it does with a prompt is read from the prompt's words:
//!
//!   WRITE name     writes "written by the worker\n" to `name` in its folder
//!   ASK            asks leave for a command before it goes on, and says
//!                  what it was told
//!   HANG           never answers
//!   CRASH          exits with 3
//!   REFUSE         answers the prompt with an error
//!   ENV name       says the value of that variable of its own
//!   OUTSIDE path   tries to write a file at that path (anywhere)
//!   LIST           lists the tools of the MCP server its session was given
//!   NOTE           leaves a note there ("halfway")
//!   QUESTION       asks there "which branch?" and says the answer
//!   CALL name      calls that tool there with {"text":"hi"}
//!   MEND name      writes `name` at any later prompt of the session (a
//!                  worker that gets it right when it is told what failed)
//!   DEAF           answers, then reads nothing more and stays
//!
//! It always says "did: " and the prompt, counts its prompts in the
//! session, and reports tokens and a cost. With `ACP_FAKE_AUTH` set, a new
//! session is refused as needing a sign-in; with `ACP_FAKE_VERSION`, it
//! claims that protocol version. Every request it gets is appended to
//! `acp-requests.jsonl` in the folder `ACP_FAKE_LOG` names, when set.
const std = @import("std");
const util = @import("util.zig");
const jv = @import("jv.zig");
const mcpserve = @import("mcpserve.zig");
const Io = std.Io;

/// `mode`: "", "auth" (`--acp auth`: as with `ACP_FAKE_AUTH` set: no
/// session before `authenticate` with the method `fake-login`) or
/// "quiet" (it opens a session and says beside it that it is signed out).
pub fn run(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, mode: []const u8) u8 {
    var buf: [1 << 20]u8 = undefined;
    var r = Io.File.stdin().reader(io, &buf);
    const out = Io.File.stdout();
    var prompts: u32 = 0;
    var mend: [64]u8 = undefined;
    var mend_len: usize = 0;
    var next_id: u32 = 100;
    var authed = false;
    var session_mode: [32]u8 = undefined;
    var session_mode_len: usize = 0;
    // the MCP server the session was opened with (its port and its header)
    var mcp_port: u16 = 0;
    var mcp_auth_buf: [200]u8 = undefined;
    var mcp_auth_len: usize = 0;
    while (true) {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const raw = (r.interface.takeDelimiter('\n') catch return 1) orelse return 0;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (env.get("ACP_FAKE_LOG")) |dir| log(io, a, dir, line);
        const v = jv.parse(a, line) orelse continue;
        const method = jv.str(jv.get(v, "method")) orelse continue;
        const id = jv.int(jv.get(v, "id")) orelse {
            // a notification: session/cancel ends nothing here (HANG keeps hanging)
            continue;
        };
        const params = jv.get(v, "params");
        if (std.mem.eql(u8, method, "initialize")) {
            const version = if (env.get("ACP_FAKE_VERSION")) |x| std.fmt.parseInt(u32, x, 10) catch 1 else 1;
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":{d},\"agentCapabilities\":{{\"loadSession\":true,\"mcpCapabilities\":{{\"http\":true,\"sse\":false}}}},\"agentInfo\":{{\"name\":\"fake\",\"version\":\"0\"}},\"authMethods\":[{{\"id\":\"fake-login\",\"name\":\"Fake\"}},{{\"id\":\"fake-terminal\",\"name\":\"In a terminal\",\"type\":\"terminal\",\"args\":[],\"env\":{{}}}},{{\"id\":\"fake-key\",\"name\":\"Key\"}}]}}}}", .{ id, version });
        } else if (std.mem.eql(u8, method, "authenticate")) {
            if (std.mem.eql(u8, jv.str(jv.get(params, "methodId")) orelse "", "fake-login")) {
                authed = true;
                say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{id});
            } else say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602,\"message\":\"no such sign-in method\"}}}}", .{id});
        } else if (std.mem.eql(u8, method, "session/set_mode")) {
            const m = jv.str(jv.get(params, "modeId")) orelse "";
            session_mode_len = @min(m.len, session_mode.len);
            @memcpy(session_mode[0..session_mode_len], m[0..session_mode_len]);
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{id});
        } else if (std.mem.eql(u8, method, "session/new")) {
            if (std.mem.eql(u8, mode, "quiet")) say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"method\":\"auth/status_update\",\"params\":{{\"state\":\"unauthenticated\"}}}}", .{});
            if ((env.get("ACP_FAKE_AUTH") != null or std.mem.eql(u8, mode, "auth")) and !authed) {
                say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Authentication required\"}}}}", .{id});
                continue;
            }
            for (jv.arr(jv.get(params, "mcpServers")) orelse &.{}) |srv| {
                const url = jv.str(jv.get(srv, "url")) orelse continue;
                // http://127.0.0.1:PORT/mcp
                const colon = std.mem.lastIndexOfScalar(u8, url, ':') orelse continue;
                const slash = std.mem.indexOfScalarPos(u8, url, colon, '/') orelse url.len;
                mcp_port = std.fmt.parseInt(u16, url[colon + 1 .. slash], 10) catch continue;
                for (jv.arr(jv.get(srv, "headers")) orelse &.{}) |h| {
                    if (!std.ascii.eqlIgnoreCase(jv.str(jv.get(h, "name")) orelse "", "authorization")) continue;
                    const val = jv.str(jv.get(h, "value")) orelse "";
                    mcp_auth_len = @min(val.len, mcp_auth_buf.len);
                    @memcpy(mcp_auth_buf[0..mcp_auth_len], val[0..mcp_auth_len]);
                }
            }
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"sess-1\"}}}}", .{id});
        } else if (std.mem.eql(u8, method, "session/load")) {
            // the earlier conversation, replayed before the answer
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"sess-1\",\"update\":{{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{{\"type\":\"text\",\"text\":\"(replayed)\"}}}}}}}}", .{});
            prompts = 1;
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{id});
        } else if (std.mem.eql(u8, method, "session/prompt")) {
            prompts += 1;
            var text: []const u8 = "";
            for (jv.arr(jv.get(params, "prompt")) orelse &.{}) |block| {
                if (jv.str(jv.get(block, "text"))) |t| text = t;
            }
            if (std.mem.indexOf(u8, text, "CRASH") != null) return 3;
            if (std.mem.indexOf(u8, text, "HANG") != null) continue;
            if (std.mem.indexOf(u8, text, "REFUSE") != null) {
                say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"the model is not there today\"}}}}", .{id});
                continue;
            }
            var words: std.ArrayList(u8) = .empty;
            words.print(a, "did: {s} (prompt {d})", .{ text, prompts }) catch return 1;
            if (word(text, "WRITE")) |name| {
                update(io, out, a, "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"title\":\"write a file\",\"kind\":\"edit\",\"status\":\"completed\"}");
                Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = "written by the worker\n" }) catch {
                    words.appendSlice(a, "; could not write") catch {};
                };
            }
            if (word(text, "MEND")) |name| {
                mend_len = @min(name.len, mend.len);
                @memcpy(mend[0..mend_len], name[0..mend_len]);
            } else if (mend_len > 0) {
                Io.Dir.cwd().writeFile(io, .{ .sub_path = mend[0..mend_len], .data = "written by the worker\n" }) catch {};
                words.appendSlice(a, "; mended") catch {};
            }
            if (session_mode_len > 0) words.print(a, "; mode: {s}", .{session_mode[0..session_mode_len]}) catch {};
            const mcp_auth = mcp_auth_buf[0..mcp_auth_len];
            if (std.mem.indexOf(u8, text, "LIST") != null) {
                words.appendSlice(a, "; tools:") catch {};
                if (rpc(io, a, mcp_port, mcp_auth, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{}}")) |v2| {
                    for (jv.arr(jv.at(v2, &.{ "result", "tools" })) orelse &.{}) |tl| words.print(a, " {s}", .{jv.str(jv.get(tl, "name")) orelse "?"}) catch {};
                } else words.appendSlice(a, " (no server)") catch {};
            }
            if (std.mem.indexOf(u8, text, "NOTE") != null) words.print(a, "; note: {s}", .{toolText(io, a, mcp_port, mcp_auth, "note", "{\"text\":\"halfway\"}")}) catch {};
            if (std.mem.indexOf(u8, text, "QUESTION") != null) words.print(a, "; asked: {s}", .{toolText(io, a, mcp_port, mcp_auth, "ask", "{\"question\":\"which branch?\"}")}) catch {};
            if (word(text, "CALL")) |name| words.print(a, "; called: {s}", .{toolText(io, a, mcp_port, mcp_auth, name, "{\"text\":\"hi\"}")}) catch {};
            if (word(text, "ENV")) |name| {
                words.print(a, "; {s}={s}", .{ name, env.get(name) orelse "(unset)" }) catch {};
            }
            if (word(text, "OUTSIDE")) |path| {
                if (Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "escaped\n" })) |_| {
                    words.appendSlice(a, "; outside: written") catch {};
                } else |_| words.appendSlice(a, "; outside: refused") catch {};
            }
            if (std.mem.indexOf(u8, text, "ASK") != null) {
                next_id += 1;
                say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"sess-1\",\"toolCall\":{{\"toolCallId\":\"c2\",\"title\":\"rm -rf build\",\"kind\":\"execute\",\"rawInput\":{{\"command\":\"rm -rf build\"}}}},\"options\":[{{\"optionId\":\"yes-always\",\"name\":\"Always\",\"kind\":\"allow_always\"}},{{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"}},{{\"optionId\":\"no\",\"name\":\"Reject\",\"kind\":\"reject_once\"}}]}}}}", .{next_id});
                // the client's answer comes next
                const back_raw = (r.interface.takeDelimiter('\n') catch return 1) orelse return 0;
                if (env.get("ACP_FAKE_LOG")) |dir| log(io, a, dir, std.mem.trim(u8, back_raw, " \t\r"));
                const back = jv.parse(a, back_raw);
                const chosen = jv.str(jv.at(back, &.{ "result", "outcome", "optionId" })) orelse "(none)";
                words.print(a, "; told: {s}", .{chosen}) catch {};
                if (std.mem.eql(u8, chosen, "yes")) update(io, out, a, "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c2\",\"title\":\"rm -rf build\",\"kind\":\"execute\",\"status\":\"completed\"}");
            }
            var chunk: std.ArrayList(u8) = .empty;
            chunk.appendSlice(a, "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":") catch return 1;
            // in two chunks, as a real worker streams
            const half = words.items.len / 2;
            util.jsonString(&chunk, a, words.items[0..half]) catch return 1;
            chunk.appendSlice(a, "}}") catch return 1;
            update(io, out, a, chunk.items);
            chunk.clearRetainingCapacity();
            chunk.appendSlice(a, "{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":") catch return 1;
            util.jsonString(&chunk, a, words.items[half..]) catch return 1;
            chunk.appendSlice(a, "}}") catch return 1;
            update(io, out, a, chunk.items);
            update(io, out, a, "{\"sessionUpdate\":\"usage_update\",\"used\":1234,\"size\":200000,\"cost\":{\"amount\":0.25,\"currency\":\"USD\"}}");
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}", .{id});
            if (std.mem.indexOf(u8, text, "DEAF") != null) while (true) io.sleep(.fromSeconds(1), .awake) catch {};
        } else {
            say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id});
        }
    }
}

/// One MCP request to the server the session was given; the answer parsed.
fn rpc(io: Io, a: std.mem.Allocator, port: u16, auth: []const u8, body: []const u8) ?jv.Value {
    if (port == 0) return null;
    const r = mcpserve.request(io, a, "127.0.0.1", port, .{ .auth = auth, .body = body }) catch return null;
    return jv.parse(a, r.body);
}

/// A tool's answer there, as text ("(no server)", "(error: ...)").
fn toolText(io: Io, a: std.mem.Allocator, port: u16, auth: []const u8, name: []const u8, args: []const u8) []const u8 {
    const body = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, args }) catch return "(out of memory)";
    const v = rpc(io, a, port, auth, body) orelse return "(no server)";
    if (jv.get(v, "error")) |e| return std.fmt.allocPrint(a, "(error: {s})", .{jv.str(jv.get(e, "message")) orelse "?"}) catch "(error)";
    for (jv.arr(jv.at(v, &.{ "result", "content" })) orelse &.{}) |block| {
        if (jv.str(jv.get(block, "text"))) |t| return t;
    }
    return "(no text)";
}

/// The word after `key` in `text` ("WRITE notes.txt" gives "notes.txt").
fn word(text: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    var it = std.mem.tokenizeAny(u8, text[at + key.len ..], " \t\r\n");
    return it.next();
}

fn say(io: Io, out: Io.File, a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrint(a, fmt ++ "\n", args) catch return;
    out.writeStreamingAll(io, line) catch {};
}

fn update(io: Io, out: Io.File, a: std.mem.Allocator, update_json: []const u8) void {
    say(io, out, a, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"sess-1\",\"update\":{s}}}}}", .{update_json});
}

fn log(io: Io, a: std.mem.Allocator, dir: []const u8, line: []const u8) void {
    const path = std.fs.path.join(a, &.{ dir, "acp-requests.jsonl" }) catch return;
    var f = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
    defer f.close(io);
    const text = std.mem.concat(a, u8, &.{ line, "\n" }) catch return;
    f.writePositionalAll(io, text, f.length(io) catch 0) catch {};
}
