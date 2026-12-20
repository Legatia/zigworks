//! headrun: runs computer-use tasks on a deskmcp desktop (and headterm),
//! planned and judged by models. See docs/superpowers/specs/2026-12-20-headrun-design.md.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");

pub const exit_ok: u8 = 0;
pub const exit_usage: u8 = 1;
pub const exit_refused: u8 = 2;
pub const exit_failed: u8 = 3;

const usage_text =
    "headrun run --target T [--id ID] [--approve-tools] [--max-steps N] [--max-turns N] [--max-requests N] -- REQUEST | " ++
    "status ID | result ID | list | events ID [--after SEQ] [--limit N] | " ++
    "respond ID --request R (--approve | --deny | --answer TEXT) | resume ID | pause ID | stop ID | " ++
    "replan ID -- TEXT | verify ID | version | help";

const commands = [_][]const u8{ "run", "status", "result", "list", "events", "respond", "resume", "pause", "stop", "replan", "verify" };

/// Writes `value` as one JSON object and a newline.
pub fn out(w: *Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
}

fn usageError(w: *Io.Writer, why: []const u8) !u8 {
    try out(w, .{ .@"error" = why, .usage = usage_text });
    return exit_usage;
}

/// Runs one command (`args` without the program name); returns the exit code.
pub fn dispatch(args: []const []const u8, w: *Io.Writer) !u8 {
    if (args.len == 0) return usageError(w, "no command");
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try out(w, .{ .version = build_options.version });
        return exit_ok;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out(w, .{ .usage = usage_text });
        return exit_ok;
    }
    for (commands) |c| if (std.mem.eql(u8, cmd, c)) {
        try out(w, .{ .@"error" = "not yet" });
        return exit_failed;
    };
    return usageError(w, "unknown command");
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writer(init.io, &buf);
    const code = try dispatch(args[1..], &fw.interface);
    try fw.interface.flush();
    return code;
}

fn runCapture(args: []const []const u8, code: *u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer aw.deinit();
    code.* = try dispatch(args, &aw.writer);
    return aw.toOwnedSlice();
}

test "version_prints_one_json_object" {
    var code: u8 = 99;
    const s = try runCapture(&.{"version"}, &code);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqual(exit_ok, code);
    try std.testing.expectEqualStrings("{\"version\":\"0.1.0-dev\"}\n", s);
}

test "a_missing_or_unknown_command_is_a_usage_error_in_json" {
    for ([_][]const []const u8{ &.{}, &.{"frobnicate"} }) |args| {
        var code: u8 = 99;
        const s = try runCapture(args, &code);
        defer std.testing.allocator.free(s);
        try std.testing.expectEqual(exit_usage, code);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, s, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("error") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\n"));
    }
}

test "commands_not_built_yet_say_so_and_exit_3" {
    for (commands) |c| {
        var code: u8 = 99;
        const s = try runCapture(&.{c}, &code);
        defer std.testing.allocator.free(s);
        try std.testing.expectEqual(exit_failed, code);
        try std.testing.expectEqualStrings("{\"error\":\"not yet\"}\n", s);
    }
}

test {
    _ = @import("jv.zig");
    _ = @import("ini.zig");
    _ = @import("config.zig");
}
