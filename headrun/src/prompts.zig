//! The words headrun says to the models. Plain instructions.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The planner's system prompt. `profiles_text` names the profiles a step may
/// use; `tools_text` lists what each can do.
pub fn planner(arena: Allocator, profiles_text: []const u8, tools_text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\You plan a computer-use task. Another model will carry out each step with tools, one step at a time, and a judge will later check each requirement against what was observed on the target.
        \\
        \\Answer with one JSON object and nothing else:
        \\{{"requirements":[{{"id":"r1","text":"..."}}],"steps":[{{"id":"s1","description":"...","profile":"desktop","depends_on":[]}}]}}
        \\
        \\Rules:
        \\- Requirements are what must be true when the task is done. Each must be checkable on the target by looking at it or reading it: name the window, file, text or value to look for. At least one.
        \\- Steps are ordered work. Each one is a single piece of work with a clear end. At most as many as the task needs.
        \\- Ids are 1 to 32 characters of a-z, 0-9, _ and -, unique within requirements and within steps.
        \\- "profile" is one of: {s}.
        \\- "depends_on" lists ids of steps that must finish first. No cycles.
        \\
        \\Tools each profile has:
        \\{s}
    , .{ profiles_text, tools_text });
}

/// The planner's user message: the request, and for a replan the new instructions.
pub fn plannerUser(arena: Allocator, request: []const u8, extra: ?[]const u8) ![]const u8 {
    if (extra) |e| return std.fmt.allocPrint(arena, "Request:\n{s}\n\nThe earlier plan is being replaced. Further instructions:\n{s}", .{ request, e });
    return std.fmt.allocPrint(arena, "Request:\n{s}", .{request});
}

/// The user message that follows a bad plan.
pub fn planCorrection(arena: Allocator, reasons: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "That plan was not accepted:\n");
    for (reasons) |r| {
        try out.appendSlice(arena, "- ");
        try out.appendSlice(arena, r);
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, "Answer again with the whole plan as one JSON object.");
    return out.items;
}
