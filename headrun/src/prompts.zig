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

// ---- the executor ----

/// The executor's system prompt.
pub const executor_system =
    \\You carry out one step of a computer-use task on a target computer, with tools. Work only on your step; later steps are done by others.
    \\
    \\Every tool result starts with its observation id, like [obs-7]. A fact you report must cite the observations that show it.
    \\
    \\Reads (looking, finding, waiting, reading the screen) change nothing. Every other call acts on the target; a person may have to allow it before it runs. A call that cannot be undone must say "irreversible": true.
    \\
    \\When the step is done, or cannot be done, call finish_step with:
    \\- outcome: "done" or "failed"
    \\- state: the state the step left the target in, in one or two sentences
    \\- facts: what the observations show, each {"text": "...", "evidence": ["obs-7"]}
    \\
    \\Call ask_person only when you cannot go on without an answer from a person. step_details shows the observations of an earlier step, a page at a time; what it shows cannot be cited.
;

/// The executor's first message for a step.
pub fn executorUser(arena: Allocator, request: []const u8, requirements_json: []const u8, ledger: []const u8, step_id: []const u8, description: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\Request:
        \\{s}
        \\
        \\Requirements of the whole task:
        \\{s}
        \\
        \\Earlier steps:
        \\{s}
        \\
        \\Your step: {s}: {s}
    , .{ request, requirements_json, ledger, step_id, description });
}

/// The message after a turn with no tool call.
pub const finish_reminder = "No tool was called. Go on with the step, or end it with finish_step.";

/// The tool result of an act the person denied.
pub const not_allowed = "the person did not allow this";

pub const finish_step_description = "End this step: whether it is done or failed, the state it left the target in, and the facts that show it, each citing observation ids.";
pub const finish_step_schema =
    \\{"type":"object","properties":{"outcome":{"type":"string","enum":["done","failed"]},"state":{"type":"string"},"facts":{"type":"array","items":{"type":"object","properties":{"text":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"}}},"required":["text","evidence"]}}},"required":["outcome","state","facts"]}
;

pub const ask_person_description = "Ask the person running the task a question. The task waits for the answer.";
pub const ask_person_schema =
    \\{"type":"object","properties":{"question":{"type":"string"}},"required":["question"]}
;

pub const step_details_description = "The observations of an earlier step, 6000 characters a page (page 1 first). What it shows cannot be cited.";
pub const step_details_schema =
    \\{"type":"object","properties":{"step_id":{"type":"string"},"page":{"type":"integer","minimum":1}},"required":["step_id"]}
;

// ---- the assessor ----

/// The assessor's system prompt.
pub const assessor_system =
    \\You judge whether a computer-use task is done. You get the request, the requirements, the steps' outcomes and facts, and the observations made on the target: their text, and some of their pictures, the latest first.
    \\
    \\Answer with one JSON object and nothing else:
    \\{"conclusion":"...","requirements":[{"id":"r1","status":"satisfied","reason":"...","evidence":[{"step_id":"s1","observation_id":"obs-7"}]}]}
    \\
    \\Rules:
    \\- Every requirement appears exactly once, by its id.
    \\- "satisfied" only when an observation shows it. Cite each observation that shows it, with its step. Only observations marked citable can be cited.
    \\- "unmet" when an observation shows it is not true; "unknown" when nothing shows either way. Say why in "reason".
;

/// The assessor's message. `note`: what the person said after earlier
/// answers were refused.
pub fn assessorUser(arena: Allocator, request: []const u8, requirements_json: []const u8, steps: []const u8, observations: []const u8, note: ?[]const u8) ![]const u8 {
    const n = if (note) |x| try std.fmt.allocPrint(arena, "\n\nA note from the person running the task:\n{s}", .{x}) else "";
    return std.fmt.allocPrint(arena,
        \\Request:
        \\{s}
        \\
        \\Requirements:
        \\{s}
        \\
        \\Steps:
        \\{s}
        \\
        \\Observations:
        \\{s}{s}
    , .{ request, requirements_json, steps, observations, n });
}

/// What the assessor is told when its answer is not one JSON verdict.
pub const assessment_shape = "the answer is not one JSON object {\"conclusion\":...,\"requirements\":[{\"id\",\"status\":\"satisfied\"|\"unmet\"|\"unknown\",\"reason\",\"evidence\":[{\"step_id\",\"observation_id\"}]}]}";

/// The user message that follows a refused verdict.
pub fn assessCorrection(arena: Allocator, problems: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "That answer was not accepted:\n");
    for (problems) |p| try out.print(arena, "- {s}\n", .{p});
    try out.appendSlice(arena, "Answer again with the whole verdict as one JSON object.");
    return out.items;
}

/// Appended to a replan that follows calls that may or may not have taken effect.
pub const verify_first = "Verify the target first: look at it before acting again, and do not repeat an act that already took effect.";

test "the_executor_tool_schemas_are_json" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ finish_step_schema, ask_person_schema, step_details_schema }) |s| {
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), s, .{});
    }
}
