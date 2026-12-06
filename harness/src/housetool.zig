//! The `household` tool: the model's way to the household's lists,
//! upkeep, medication reminders, parcels and away mode. Each is kept by
//! its own module and changed the way its slash command changes it
//! (core.zig); here: the tool's definition, its input read, and what the
//! gate decides on.
const std = @import("std");
const jv = @import("jv.zig");
const model = @import("model.zig");

pub const name = "household";

/// The tool's actions. `*_show` only read.
pub const actions = [_][]const u8{
    "list_show",    "list_add",      "list_remove", "list_clear",
    "upkeep_show",  "upkeep_add",    "upkeep_done", "upkeep_remove",
    "meds_show",    "meds_add",      "meds_remove", "parcels_show",
    "parcel_track", "parcel_remove", "away_show",   "away_on",
    "away_off",
};

pub const tool_def: model.ToolDef = .{
    .name = name,
    .description = "The household's shared lists (shopping by default), upkeep (services, filters, insurance), medication reminders, tracked parcels and away mode. \"We're out of coffee\" is list_add, \"got the milk\" list_remove. upkeep_add text: \"Boiler service every year\", \"Car insurance ends 2027-01-15\"; upkeep_done text: the item's name, then \"on DATE\" if not today, \"at 59100 km\" for the car. meds_add text: \"NAME at 08:00, 20:00\". parcel_track text: the carrier and the number (InPost, DPD and GLS parcels are followed and said; other carriers' are only noted, for the door). away_on text: when you're back (\"tomorrow 14:00\"), or nothing. The *_show actions read.",
    .schema_json =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["list_show","list_add","list_remove","list_clear","upkeep_show","upkeep_add","upkeep_done","upkeep_remove","meds_show","meds_add","meds_remove","parcels_show","parcel_track","parcel_remove","away_show","away_on","away_off"]},"list":{"type":"string","description":"list_*: the list's name (a-z, 0-9, - and _); default shopping"},"items":{"type":"array","items":{"type":"string"},"description":"list_add, list_remove: the things, one each"},"text":{"type":"string","description":"what the action takes (see above)"}},"required":["action"]}
    ,
};

/// Most items one call adds or takes off.
pub const max_items = 20;
/// The longest `text`.
pub const max_text = 200;

pub const Input = struct {
    action: []const u8,
    list: []const u8 = "",
    items: []const []const u8 = &.{},
    text: []const u8 = "",
};

pub fn known(action: []const u8) bool {
    for (actions) |x| if (std.mem.eql(u8, x, action)) return true;
    return false;
}

/// Whether `action` only reads.
pub fn isRead(action: []const u8) bool {
    return std.mem.endsWith(u8, action, "_show");
}

/// What a household member's run may do: read the lists, add to them and
/// take things off (clearing and the rest are the owner's).
pub fn memberAction(action: []const u8) bool {
    for ([_][]const u8{ "list_show", "list_add", "list_remove" }) |x| if (std.mem.eql(u8, x, action)) return true;
    return false;
}

/// One line, no control characters.
fn oneLine(s: []const u8) bool {
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

/// The call's input, read and checked; error.BadInput when it isn't one.
pub fn parse(a: std.mem.Allocator, input_json: []const u8) !Input {
    const v = jv.parse(a, input_json) orelse return error.BadInput;
    const action = jv.str(jv.get(v, "action")) orelse return error.BadInput;
    if (!known(action)) return error.BadInput;
    const list = std.mem.trim(u8, jv.str(jv.get(v, "list")) orelse "", " \t");
    const text = std.mem.trim(u8, jv.str(jv.get(v, "text")) orelse "", " \t");
    if (text.len > max_text or !oneLine(text) or !oneLine(list)) return error.BadInput;
    var items: std.ArrayList([]const u8) = .empty;
    for (jv.arr(jv.get(v, "items")) orelse &.{}) |x| {
        const s = std.mem.trim(u8, jv.str(x) orelse return error.BadInput, " \t");
        if (!oneLine(s)) return error.BadInput;
        if (s.len > 0) try items.append(a, s);
    }
    if (items.items.len > max_items) return error.BadInput;
    return .{ .action = action, .list = list, .items = items.items, .text = text };
}

/// What the gate decides on and the log keeps: the action, then the list
/// or what it names. A medicine is never named there.
pub fn gateArg(a: std.mem.Allocator, input_json: []const u8) ![]const u8 {
    const in = try parse(a, input_json);
    if (std.mem.startsWith(u8, in.action, "meds_")) return in.action;
    if (std.mem.startsWith(u8, in.action, "list_")) return std.fmt.allocPrint(a, "{s} {s}", .{ in.action, if (in.list.len > 0) in.list else "shopping" });
    if (in.text.len == 0) return in.action;
    return std.fmt.allocPrint(a, "{s} {s}", .{ in.action, in.text });
}

const t = std.testing;

test "the_household_tools_input_is_read_and_named_for_the_gate" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const in = try parse(a, "{\"action\":\"list_add\",\"items\":[\"milk\",\" eggs \",\"\"]}");
    try t.expectEqual(2, in.items.len);
    try t.expectEqualStrings("eggs", in.items[1]);
    try t.expectEqualStrings("list_add shopping", try gateArg(a, "{\"action\":\"list_add\",\"items\":[\"milk\"]}"));
    try t.expectEqualStrings("list_clear hardware", try gateArg(a, "{\"action\":\"list_clear\",\"list\":\"hardware\"}"));
    try t.expectEqualStrings("upkeep_done Boiler service", try gateArg(a, "{\"action\":\"upkeep_done\",\"text\":\"Boiler service\"}"));
    // a medicine's name stays out of the gate's line and the log
    try t.expectEqualStrings("meds_add", try gateArg(a, "{\"action\":\"meds_add\",\"text\":\"Metformin at 08:00\"}"));
    // refused: an action it doesn't have, a second line, too many items
    for ([_][]const u8{ "{\"action\":\"list_burn\"}", "{\"action\":\"upkeep_add\",\"text\":\"a\\nb\"}", "{\"items\":[\"x\"]}", "{\"action\":\"list_add\",\"items\":[\"milk\\n/x\"]}", "not json" }) |x| try t.expectError(error.BadInput, gateArg(a, x));
    try t.expect(isRead("away_show") and !isRead("away_on"));
    try t.expect(memberAction("list_add") and !memberAction("list_clear") and !memberAction("away_on"));
    // the schema's list is the tool's
    for (actions) |x| try t.expect(std.mem.indexOf(u8, tool_def.schema_json, try std.fmt.allocPrint(a, "\"{s}\"", .{x})) != null);
}
