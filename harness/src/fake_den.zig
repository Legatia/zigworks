//! `harness-fake --mcp --den`: a stand-in for `epeaky-mcp` (Epeaky's MCP
//! server for an agent that is a member of a den), for the tests of
//! workers reached through a den. It has the tools harness uses there,
//! with the records `epeaky-agent --json` prints, and plays the member a
//! task is given to. What that member does is read from the task's words:
//!
//!   (nothing)   working, then completed with "done: " and the task, and
//!               one message of its own named as the result
//!   QUESTION    asks "which room?" first and waits for a reply to the task
//!   FAILS       ends as failed, "could not"
//!   DECLINE     ends as rejected
//!   SLOW        stays working for good
//!
//! A task for the member `nobody` is refused as the den's client refuses it.
const std = @import("std");
const jv = @import("jv.zig");
const Io = std.Io;

const tools_json =
    \\{"tools":[{"name":"epeaky_task_new","description":"Give a task to another member of the room.","inputSchema":{"type":"object","properties":{"room":{"type":"string"},"to":{"type":"string"},"text":{"type":"string"}},"required":["room","to","text"]}},{"name":"epeaky_next","description":"The next messages not yet handed to this agent.","inputSchema":{"type":"object","properties":{"tasks":{"type":"boolean"},"wait_seconds":{"type":"integer"},"limit":{"type":"integer"}}},"annotations":{"readOnlyHint":true}},{"name":"epeaky_read","description":"Read a room.","inputSchema":{"type":"object","properties":{"room":{"type":"string"},"since":{"type":"integer"},"limit":{"type":"integer"}},"required":["room"]},"annotations":{"readOnlyHint":true}},{"name":"epeaky_send","description":"Post words to a room.","inputSchema":{"type":"object","properties":{"room":{"type":"string"},"text":{"type":"string"},"reply_to":{"type":"integer"}},"required":["room","text"]}},{"name":"epeaky_task_update","description":"Report the state of a task.","inputSchema":{"type":"object","properties":{"task":{"type":"string"},"state":{"type":"string"},"text":{"type":"string"}},"required":["task","state"]}}]}
;

const member_key = "abababababababababababababababababababababababababababababababab";

const Task = struct {
    n: u32,
    room: []u8,
    text: []u8,
    /// 0: given; 1: said working; 2: asked; 3: over.
    step: u8 = 0,
    answer: ?[]u8 = null,
    canceled: bool = false,

    fn seq(t: *const Task) u32 {
        return t.n * 10;
    }
};

pub fn run(io: Io, gpa: std.mem.Allocator) u8 {
    var buf: [1 << 16]u8 = undefined;
    var r = Io.File.stdin().reader(io, &buf);
    const out = Io.File.stdout();
    var tasks: std.ArrayList(Task) = .empty;
    while (true) {
        const line = (r.interface.takeDelimiter('\n') catch return 1) orelse return 0;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const v = jv.parse(a, line) orelse continue;
        const method = jv.str(jv.get(v, "method")) orelse continue;
        const id_v = jv.get(v, "id") orelse continue;
        const id = std.json.Stringify.valueAlloc(a, id_v, .{}) catch return 1;
        var result: []const u8 = "{}";
        if (std.mem.eql(u8, method, "initialize")) {
            result = "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"epeaky\",\"version\":\"0\"}}";
        } else if (std.mem.eql(u8, method, "tools/list")) {
            result = tools_json;
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const params = jv.get(v, "params");
            result = call(gpa, a, &tasks, jv.str(jv.get(params, "name")) orelse "", jv.get(params, "arguments")) catch return 1;
        }
        const reply = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n", .{ id, result }) catch return 1;
        out.writeStreamingAll(io, reply) catch return 1;
    }
}

fn text(a: std.mem.Allocator, words: []const u8, is_error: bool) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{}}}", .{ try std.json.Stringify.valueAlloc(a, words, .{}), is_error });
}

/// A task's record, as `epeaky-agent --json` prints one.
fn record(a: std.mem.Allocator, t: *const Task, state: []const u8, words: []const u8, artifact: bool, change: bool) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"room\":{s},\"seq\":{d},\"id\":\"t{d}\",\"kind\":\"self\",\"authority\":\"none\",\"text\":{s},\"task\":{{\"id\":\"t{d}\",\"to\":\"{s}\",\"state\":\"{s}\",\"text\":{s},\"artifacts\":[{s}]}}{s}}}", .{
        try std.json.Stringify.valueAlloc(a, t.room, .{}),
        t.seq(),
        t.n,
        try std.json.Stringify.valueAlloc(a, t.text, .{}),
        t.n,
        member_key,
        state,
        try std.json.Stringify.valueAlloc(a, words, .{}),
        if (artifact) try std.fmt.allocPrint(a, "\"a{d}\"", .{t.n}) else "",
        if (change) ",\"change\":\"state\"" else "",
    });
}

fn call(gpa: std.mem.Allocator, a: std.mem.Allocator, tasks: *std.ArrayList(Task), name: []const u8, args: ?jv.Value) ![]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, name, "epeaky_task_new")) {
        const to = jv.str(jv.get(args, "to")) orelse "";
        const room = jv.str(jv.get(args, "room")) orelse "";
        if (eql(u8, to, "nobody")) return text(a, try std.fmt.allocPrint(a, "It failed: No member nobody in #{s}.", .{room}), true);
        try tasks.append(gpa, .{ .n = @intCast(tasks.items.len + 1), .room = try gpa.dupe(u8, room), .text = try gpa.dupe(u8, jv.str(jv.get(args, "text")) orelse "") });
        return text(a, try record(a, &tasks.items[tasks.items.len - 1], "submitted", "", false, false), false);
    }
    if (eql(u8, name, "epeaky_next")) {
        for (tasks.items) |*t| {
            if (t.step == 3) continue;
            if (t.canceled) {
                t.step = 3;
                continue;
            }
            const has = struct {
                fn f(hay: []const u8, needle: []const u8) bool {
                    return std.mem.indexOf(u8, hay, needle) != null;
                }
            }.f;
            if (t.step == 0) {
                t.step = 1;
                return text(a, try record(a, t, "working", "", false, true), false);
            }
            if (has(t.text, "SLOW")) continue;
            if (has(t.text, "QUESTION") and t.answer == null) {
                if (t.step == 2) continue; // asked: it waits for the reply
                t.step = 2;
                return text(a, try record(a, t, "input-required", "which room?", false, true), false);
            }
            t.step = 3;
            if (has(t.text, "FAILS")) return text(a, try record(a, t, "failed", "could not", false, true), false);
            if (has(t.text, "DECLINE")) return text(a, try record(a, t, "rejected", "not mine to do", false, true), false);
            const words = if (t.answer) |ans| try std.fmt.allocPrint(a, "done: {s}; answered: {s}", .{ t.text, ans }) else try std.fmt.allocPrint(a, "done: {s}", .{t.text});
            return text(a, try record(a, t, "completed", words, true, true), false);
        }
        return text(a, "nothing new", false);
    }
    if (eql(u8, name, "epeaky_send")) {
        const reply_to = jv.int(jv.get(args, "reply_to")) orelse 0;
        for (tasks.items) |*t| if (t.seq() == reply_to) {
            if (t.answer) |old| gpa.free(old);
            t.answer = try gpa.dupe(u8, jv.str(jv.get(args, "text")) orelse "");
        };
        return text(a, "{\"room\":\"work\",\"seq\":99,\"id\":\"m99\",\"kind\":\"self\",\"authority\":\"none\",\"text\":\"sent\"}", false);
    }
    if (eql(u8, name, "epeaky_read")) {
        // the member's own messages after the task: its result
        const since = jv.int(jv.get(args, "since")) orelse 0;
        var out: std.ArrayList(u8) = .empty;
        for (tasks.items) |*t| if (t.seq() >= since) {
            try out.print(a, "{{\"room\":\"work\",\"seq\":{d},\"id\":\"a{d}\",\"kind\":\"agent\",\"authority\":\"none\",\"text\":\"the whole result of task {d}\"}}\n{{\"room\":\"work\",\"seq\":{d},\"id\":\"x{d}\",\"kind\":\"member\",\"authority\":\"none\",\"text\":\"someone else's words\"}}\n", .{ t.seq() + 1, t.n, t.n, t.seq() + 2, t.n });
        };
        return text(a, if (out.items.len > 0) out.items else "nothing new", false);
    }
    if (eql(u8, name, "epeaky_task_update")) {
        const which = jv.str(jv.get(args, "task")) orelse "";
        for (tasks.items) |*t| {
            var nb: [16]u8 = undefined;
            if (eql(u8, which, std.fmt.bufPrint(&nb, "t{d}", .{t.n}) catch "")) {
                if (eql(u8, jv.str(jv.get(args, "state")) orelse "", "canceled")) t.canceled = true;
                return text(a, try record(a, t, "canceled", "", false, false), false);
            }
        }
        return text(a, "It failed: No task with that id on this agent.", true);
    }
    return text(a, try std.fmt.allocPrint(a, "no tool named {s}", .{name}), true);
}
