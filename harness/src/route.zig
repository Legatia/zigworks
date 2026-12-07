//! Where model calls go, in words, for `harness audit`. There is one
//! switch: a conversation marked private (`/private on`) goes to
//! `[model] private_model` and to no other model; every other call goes
//! to the model its settings name. harness does not know which providers
//! run on machines of yours, so it lists the models, not who runs them.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A model named for some calls, and what names it.
pub const NamedModel = struct {
    /// "definition coder".
    what: []const u8,
    /// As written.
    value: []const u8,
    provider: []const u8,
};

/// The settings the audit describes. Filled by `config.routeView`.
pub const View = struct {
    /// `[model] model`, as PROVIDER:MODEL.
    main: []const u8,
    private_model: []const u8 = "",
    /// `[model] private_for` past `private`: "unattended, members"; "": none.
    also: []const u8 = "",
    /// How many `[model] hide` values, and `hide_people`.
    hidden: usize = 0,
    hide_people: bool = false,
    /// Definitions that name a model.
    defs: []const NamedModel = &.{},
};

/// The audit's lists of runs by where they go: no provider is marked as
/// the owner's own, so both stay empty.
pub const Reach = struct {
    hosted: []const []const u8 = &.{},
    own: []const []const u8 = &.{},
};

pub fn reach(_: Allocator, _: View) !Reach {
    return .{};
}

/// The audit's section "Where model calls go".
pub fn auditText(arena: Allocator, v: View) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "Where model calls go\n  every run's calls go to [model] model ({s}) or its definition's model", .{v.main});
    for (v.defs) |d| try out.print(arena, "; {s}: {s}", .{ d.what, d.value });
    if (v.private_model.len > 0)
        try out.print(arena, "\n  private conversations{s}{s}: {s} (private_model), and no other\n", .{ if (v.also.len > 0) "; private_for: " else "", v.also, v.private_model })
    else
        try out.appendSlice(arena, "\n  private conversations: the same models (no private_model set)\n");
    if (v.hidden > 0 or v.hide_people) try out.print(arena, "  kept from every other model: {d} [model] hide value{s}{s}\n", .{ v.hidden, if (v.hidden == 1) "" else "s", if (v.hide_people) ", and the people file's names, addresses and numbers" else "" });
    return out.items;
}

test "the_audit_names_the_models_and_the_private_one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try auditText(a, .{ .main = "omnigate:claude-sonnet", .private_model = "local:x", .defs = &.{.{ .what = "definition coder", .value = "openrouter:x/y", .provider = "openrouter" }} });
    try std.testing.expectEqualStrings("Where model calls go\n  every run's calls go to [model] model (omnigate:claude-sonnet) or its definition's model; definition coder: openrouter:x/y\n  private conversations: local:x (private_model), and no other\n", text);
    try std.testing.expect(std.mem.indexOf(u8, try auditText(a, .{ .main = "x" }), "no private_model set") != null);
    try std.testing.expectEqualStrings("Where model calls go\n  every run's calls go to [model] model (x) or its definition's model\n  private conversations; private_for: unattended, members: local:x (private_model), and no other\n  kept from every other model: 2 [model] hide values\n", try auditText(a, .{ .main = "x", .private_model = "local:x", .also = "unattended, members", .hidden = 2 }));
}
