//! Windows on sway, through its IPC socket ($SWAYSOCK): the tree gives each
//! window's title, app and rectangle, which Wayland itself tells no client.
const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const common = @import("common.zig");

pub const Error = error{ Problem, Gone, OutOfMemory };

/// A shown window: its content rectangle in its output's coordinates
/// (logical pixels), and the output's name.
pub const Placed = struct {
    out: [64]u8 = undefined,
    out_len: usize = 0,
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn outputName(p: *const Placed) []const u8 {
        return p.out[0..p.out_len];
    }

    pub fn same(a: Placed, b: Placed) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h and std.mem.eql(u8, a.outputName(), b.outputName());
    }
};

/// A window in the tree.
pub const View = struct {
    id: u32,
    app: []const u8,
    title: []const u8,
    focused: bool,
    /// The content, in layout coordinates.
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    output: []const u8,
    out_x: i32,
    out_y: i32,
};

fn int(v: ?std.json.Value) i32 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| std.math.cast(i32, i) orelse 0,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn rect(o: std.json.ObjectMap, key: []const u8) [4]i32 {
    const r = o.get(key) orelse return .{ 0, 0, 0, 0 };
    if (r != .object) return .{ 0, 0, 0, 0 };
    return .{ int(r.object.get("x")), int(r.object.get("y")), int(r.object.get("width")), int(r.object.get("height")) };
}

/// The shown windows in sway's tree (from GET_TREE), focused first. The
/// strings point into `tree`.
pub fn views(alloc: std.mem.Allocator, tree: std.json.Value, out: *std.ArrayList(View)) !void {
    try walk(alloc, tree, "", 0, 0, out);
    // the focused window first, the others in tree order
    for (out.items, 0..) |v, i| if (v.focused and i > 0) {
        std.mem.rotate(View, out.items[0 .. i + 1], i);
        break;
    };
}

fn walk(alloc: std.mem.Allocator, node: std.json.Value, output: []const u8, ox: i32, oy: i32, out: *std.ArrayList(View)) !void {
    if (node != .object) return;
    const o = node.object;
    const typ = str(o.get("type")) orelse "";
    var out_name = output;
    var out_x = ox;
    var out_y = oy;
    if (std.mem.eql(u8, typ, "output")) {
        out_name = str(o.get("name")) orelse "";
        const r = rect(o, "rect");
        out_x = r[0];
        out_y = r[1];
    }
    // a view has a pid; only those shown now count
    if (o.get("pid") != null and (std.mem.eql(u8, typ, "con") or std.mem.eql(u8, typ, "floating_con"))) {
        const visible = if (o.get("visible")) |v| v == .bool and v.bool else false;
        if (visible) {
            const r = rect(o, "rect");
            const wr = rect(o, "window_rect");
            var app = str(o.get("app_id")) orelse "";
            if (app.len == 0) if (o.get("window_properties")) |wp| if (wp == .object) {
                app = str(wp.object.get("class")) orelse "";
            };
            const focused = if (o.get("focused")) |f| f == .bool and f.bool else false;
            try out.append(alloc, .{
                .id = @intCast(@max(0, int(o.get("id")))),
                .app = app,
                .title = str(o.get("name")) orelse "",
                .focused = focused,
                .x = r[0] + wr[0],
                .y = r[1] + wr[1],
                .w = wr[2],
                .h = wr[3],
                .output = out_name,
                .out_x = out_x,
                .out_y = out_y,
            });
        }
    }
    for ([_][]const u8{ "nodes", "floating_nodes" }) |k| {
        const kids = o.get(k) orelse continue;
        if (kids != .array) continue;
        for (kids.array.items) |kid| try walk(alloc, kid, out_name, out_x, out_y, out);
    }
}

/// Output scales from GET_OUTPUTS, by name; 1 when not found.
pub fn scaleOf(outputs: std.json.Value, name: []const u8) f64 {
    if (outputs != .array) return 1;
    for (outputs.array.items) |o| {
        if (o != .object) continue;
        const n = str(o.object.get("name")) orelse continue;
        if (!std.mem.eql(u8, n, name)) continue;
        const s = o.object.get("scale") orelse return 1;
        return switch (s) {
            .float => |f| if (f > 0) f else 1,
            .integer => |i| if (i > 0) @floatFromInt(i) else 1,
            else => 1,
        };
    }
    return 1;
}

const GET_TREE = 4;
const GET_OUTPUTS = 3;

/// One request on sway's IPC socket; the caller frees the answer.
fn ipc(alloc: std.mem.Allocator, kind: u32) Error![]u8 {
    const path = sys.getenv("SWAYSOCK") orelse return why.set("windows on this Wayland compositor need sway's IPC (SWAYSOCK is not set); other compositors give headsight the screen only", .{});
    const fd = sys.connectUnix(path, false) catch return why.set("can't connect to sway's IPC socket at {s}", .{path});
    defer sys.close(fd);
    var hdr: [14]u8 = undefined;
    @memcpy(hdr[0..6], "i3-ipc");
    std.mem.writeInt(u32, hdr[6..10], 0, .native);
    std.mem.writeInt(u32, hdr[10..14], kind, .native);
    sys.writeAll(fd, &hdr) catch return why.set("sway's IPC socket closed", .{});
    sys.readAll(fd, &hdr, 5000) catch return why.set("sway's IPC did not answer", .{});
    const n = std.mem.readInt(u32, hdr[6..10], .native);
    if (n > 64 << 20) return why.set("sway's IPC answer is too large", .{});
    const body = try alloc.alloc(u8, n);
    errdefer alloc.free(body);
    sys.readAll(fd, body, 5000) catch return why.set("sway's IPC did not answer", .{});
    return body;
}

fn parse(alloc: std.mem.Allocator, body: []const u8) Error!std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => why.set("sway's IPC sent something that is not JSON", .{}),
    };
}

/// The shown windows, focused first, in pixels.
pub fn windows(alloc: std.mem.Allocator) Error![]common.Window {
    const tree_body = try ipc(alloc, GET_TREE);
    defer alloc.free(tree_body);
    const outs_body = try ipc(alloc, GET_OUTPUTS);
    defer alloc.free(outs_body);
    var tree = try parse(alloc, tree_body);
    defer tree.deinit();
    var outs = try parse(alloc, outs_body);
    defer outs.deinit();
    var vs: std.ArrayList(View) = .empty;
    defer vs.deinit(alloc);
    try views(alloc, tree.value, &vs);
    var list: std.ArrayList(common.Window) = .empty;
    errdefer {
        for (list.items) |w| {
            alloc.free(w.app);
            alloc.free(w.title);
        }
        list.deinit(alloc);
    }
    for (vs.items) |v| {
        const s = scaleOf(outs.value, v.output);
        const px = struct {
            fn f(x: i32, k: f64) i32 {
                return @intFromFloat(@round(@as(f64, @floatFromInt(x)) * k));
            }
        }.f;
        const app = try alloc.dupe(u8, v.app);
        errdefer alloc.free(app);
        const title = try alloc.dupe(u8, v.title);
        try list.append(alloc, .{ .id = v.id, .app = app, .title = title, .x = px(v.x, s), .y = px(v.y, s), .w = @intCast(@max(0, px(v.w, s))), .h = @intCast(@max(0, px(v.h, s))) });
    }
    return list.toOwnedSlice(alloc);
}

/// Where window `id` is now, or null when it isn't shown.
pub fn place(alloc: std.mem.Allocator, id: u32) Error!?Placed {
    const body = try ipc(alloc, GET_TREE);
    defer alloc.free(body);
    var tree = try parse(alloc, body);
    defer tree.deinit();
    var vs: std.ArrayList(View) = .empty;
    defer vs.deinit(alloc);
    try views(alloc, tree.value, &vs);
    for (vs.items) |v| if (v.id == id) return placed(v);
    return null;
}

pub fn placed(v: View) ?Placed {
    if (v.w <= 0 or v.h <= 0) return null;
    var p = Placed{ .x = v.x - v.out_x, .y = v.y - v.out_y, .w = v.w, .h = v.h };
    p.out_len = @min(v.output.len, p.out.len);
    @memcpy(p.out[0..p.out_len], v.output[0..p.out_len]);
    return p;
}

// ---- tests ----

const testing = std.testing;

// Cut down from a real `swaymsg -t get_tree -r` on sway 1.9 (headless).
const sample_tree =
    \\{"id":1,"type":"root","name":"root","rect":{"x":0,"y":0,"width":2560,"height":720},"nodes":[
    \\ {"id":2147483647,"type":"output","name":"__i3","rect":{"x":0,"y":0,"width":0,"height":0},"nodes":[]},
    \\ {"id":3,"type":"output","name":"HEADLESS-1","rect":{"x":1280,"y":0,"width":1280,"height":720},"nodes":[
    \\  {"id":4,"type":"workspace","name":"1","rect":{"x":1280,"y":0,"width":1280,"height":720},"nodes":[
    \\   {"id":5,"type":"con","name":"foot one","app_id":"foot","pid":100,"visible":true,"focused":false,
    \\    "rect":{"x":1280,"y":0,"width":640,"height":720},"window_rect":{"x":2,"y":2,"width":636,"height":716}},
    \\   {"id":6,"type":"con","name":"XTerm two","app_id":null,"window_properties":{"class":"XTerm","title":"XTerm two"},"pid":101,"visible":true,"focused":true,
    \\    "rect":{"x":1920,"y":0,"width":640,"height":720},"window_rect":{"x":0,"y":0,"width":640,"height":720}}],
    \\   "floating_nodes":[]},
    \\  {"id":7,"type":"workspace","name":"2","nodes":[
    \\   {"id":8,"type":"con","name":"hidden","app_id":"foot","pid":102,"visible":false,"focused":false,
    \\    "rect":{"x":1280,"y":0,"width":1280,"height":720},"window_rect":{"x":0,"y":0,"width":1280,"height":720}}],
    \\   "floating_nodes":[]}]}]}
;

test "sway_tree_views" {
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, sample_tree, .{});
    defer p.deinit();
    var vs: std.ArrayList(View) = .empty;
    defer vs.deinit(testing.allocator);
    try views(testing.allocator, p.value, &vs);
    try testing.expectEqual(@as(usize, 2), vs.items.len); // the hidden one is left out
    // focused first; an X11 app is named by its class
    try testing.expectEqual(@as(u32, 6), vs.items[0].id);
    try testing.expectEqualStrings("XTerm", vs.items[0].app);
    try testing.expectEqualStrings("XTerm two", vs.items[0].title);
    try testing.expectEqualStrings("foot", vs.items[1].app);
    // content = rect + window_rect, then made relative to the output
    try testing.expectEqual(@as(i32, 1282), vs.items[1].x);
    const pl = placed(vs.items[1]).?;
    try testing.expectEqualStrings("HEADLESS-1", pl.outputName());
    try testing.expectEqual(@as(i32, 2), pl.x);
    try testing.expectEqual(@as(i32, 2), pl.y);
    try testing.expectEqual(@as(i32, 636), pl.w);
    try testing.expect(pl.same(placed(vs.items[1]).?));
    try testing.expect(!pl.same(placed(vs.items[0]).?));
}

test "sway_output_scale" {
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\[{"name":"HEADLESS-1","scale":2.0},{"name":"DP-1","scale":1}]
    , .{});
    defer p.deinit();
    try testing.expectEqual(@as(f64, 2), scaleOf(p.value, "HEADLESS-1"));
    try testing.expectEqual(@as(f64, 1), scaleOf(p.value, "DP-1"));
    try testing.expectEqual(@as(f64, 1), scaleOf(p.value, "nope"));
}
