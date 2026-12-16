//! Every tool against a stand-in desktop that answers as headdesk (and
//! headsight, and limactl in front of headdesk) does.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const config = @import("config.zig");
const backend = @import("backend.zig");
const server = @import("server.zig");
const png = @import("png.zig");
const jv = @import("jv.zig");
const when = @import("when.zig");

const tree_text =
    \\app "demo"
    \\  application "Demo" at=0,0 size=640x400 window=1
    \\    push button "Pay now" at=10,10 size=100x30 window=1
    \\      label "Pay now" at=20,15 size=60x20 window=1
    \\    push button "Open" at=200,10 size=100x30 window=1
    \\    text box "Name" at=10,100 size=300x30 window=1 focused editable
    \\
;

/// A desktop that answers as headdesk does, and remembers what it was asked.
const Fake = struct {
    gpa: Allocator,
    state: u64 = 1,
    running: bool = false,
    names: bool = true,
    /// The next hash finds the desktop changed (something else drew).
    change_behind: bool = false,
    /// Inputs change nothing on screen.
    still: bool = false,
    /// The app did not start: no window.
    no_window: bool = false,
    /// What `headsight windows` says, front to back.
    mac_windows: []const u8 = "id=7 app=\"Demo\" title=\"Demo\" size=640x400 at=0,0\n",
    /// The guard: what it says at the next poll, why it can't start,
    /// and what was done with it.
    signal: backend.Signal = .none,
    guard_why: ?[]const u8 = null,
    guard_on: bool = false,
    guard_starts: u32 = 0,
    /// The Mac's screen is locked (`headsight check` says so).
    locked: bool = false,
    /// The command line the guard was started with.
    guard_words: [200]u8 = undefined,
    guard_words_len: usize = 0,
    calls: std.ArrayList([]u8) = .empty,

    fn runner(f: *Fake) backend.Runner {
        return .{ .ctx = f, .runFn = runFn };
    }

    fn guard(f: *Fake) backend.Guard {
        return .{ .ctx = f, .startFn = guardStart, .pollFn = guardPoll, .endFn = guardEnd };
    }

    fn guardStart(ctx: *anyopaque, a: Allocator, words: []const []const u8) Allocator.Error!?[]const u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const line = try std.mem.join(a, " ", words);
        f.guard_words_len = @min(line.len, f.guard_words.len);
        @memcpy(f.guard_words[0..f.guard_words_len], line[0..f.guard_words_len]);
        if (f.guard_why) |w| return w;
        f.guard_on = true;
        f.guard_starts += 1;
        return null;
    }

    /// What happened since the last poll, once.
    fn guardPoll(ctx: *anyopaque) backend.Signal {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const s = f.signal;
        f.signal = .none;
        return s;
    }

    fn guardEnd(ctx: *anyopaque) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.guard_on = false;
    }

    fn deinit(f: *Fake) void {
        for (f.calls.items) |c| f.gpa.free(c);
        f.calls.deinit(f.gpa);
    }

    fn note(f: *Fake, words: []const []const u8) !void {
        try f.calls.append(f.gpa, try std.mem.join(f.gpa, " ", words));
    }

    /// Whether some call so far starts with `prefix`.
    fn asked(f: *const Fake, prefix: []const u8) bool {
        for (f.calls.items) |c| if (std.mem.startsWith(u8, c, prefix)) return true;
        return false;
    }

    fn hash(f: *Fake, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{x:0>16}\n", .{f.state *% 0x9E3779B97F4A7C15});
    }

    fn runFn(ctx: *anyopaque, a: Allocator, words: []const []const u8, _: u32) Allocator.Error!backend.Ran {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        var i: usize = 0;
        if (std.mem.eql(u8, words[0], "limactl")) {
            while (!std.mem.eql(u8, words[i], "--")) i += 1;
            i += 1;
        }
        if (std.mem.eql(u8, words[i], "sh")) {
            // the VM's picture over standard output
            try f.note(&.{ "vm-shot", words[words.len - 2], words[words.len - 1] });
            return .{ .code = 0, .out = try png.testPng(a, 640, 400, @intCast(f.state % 200)) };
        }
        const mac = std.mem.eql(u8, std.fs.path.basename(words[i]), "headsight");
        var cmd = words[i + 1];
        var rest = words[i + 2 ..];
        if (mac and std.mem.eql(u8, cmd, "act")) {
            cmd = words[i + 2];
            rest = words[i + 3 ..];
        }
        try f.note(words[i..]);
        if (std.mem.eql(u8, cmd, "box")) return .{ .code = 0, .out = if (std.mem.eql(u8, rest[0], "diff")) "added   /root/note.txt\n1 changed in box demo\n" else "" };
        if (std.mem.eql(u8, cmd, "version")) return .{ .code = 0, .out = "headdesk 0.1.0\n" };
        if (std.mem.eql(u8, cmd, "check")) return .{ .code = 0, .out = if (!mac) "sandbox yes\n" else if (f.locked) "host app=\"Terminal\"\naccessibility yes\nscreen-recording yes\ninput-monitoring yes\nscreen locked: act sends no pointer or keyboard input until it is unlocked\n" else "host app=\"Terminal\"\naccessibility yes\nscreen-recording yes\ninput-monitoring yes\nscreen unlocked\n" };
        if (!mac) {
            if (std.mem.eql(u8, cmd, "start")) {
                f.running = true;
                return .{ .code = 0, .out = "started demo pid=1 size=640x400 box=demo\n" };
            }
            if (!f.running) return .{ .code = 4, .err = "headdesk: no desktop named demo (see `headdesk list`)\n" };
            rest = rest[1..]; // the desktop's name
        }
        if (std.mem.eql(u8, cmd, "status")) return .{ .code = 0, .out = if (f.no_window) "demo size=640x400 windows=0\napp pid=2 exited=127 dbus-run-session\n" else "demo size=640x400 windows=1\n" };
        if (std.mem.eql(u8, cmd, "windows") and f.no_window) return .{ .code = 0 };
        if (std.mem.eql(u8, cmd, "kill")) {
            f.running = false;
            return .{ .code = 0 };
        }
        if (std.mem.eql(u8, cmd, "windows")) return .{ .code = 0, .out = if (mac) f.mac_windows else "window 1 toplevel at=0,0 size=640x400 keyboard app=demo title=\"Demo\"\nwindow 2 popup at=20,60 size=120x80 parent=1\n" };
        if (std.mem.eql(u8, cmd, "hash")) {
            if (f.change_behind) {
                f.change_behind = false;
                f.state += 1;
            }
            return .{ .code = 0, .out = try f.hash(a) };
        }
        if (std.mem.eql(u8, cmd, "shot")) {
            const small = rest.len >= 3 and std.mem.eql(u8, rest[1], "--window") and std.mem.eql(u8, rest[2], "2");
            const bytes = try png.testPng(a, if (small) 120 else 640, if (small) 80 else 400, @intCast(f.state % 200));
            std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = rest[0], .data = bytes }) catch return .{ .code = 2, .err = "headdesk: can't write the file\n" };
            return .{ .code = 0, .out = "shot file=x size=640x400 bytes=1\n" };
        }
        if (std.mem.eql(u8, cmd, "step")) return .{ .code = 0, .out = "frames=1 quiet=yes\n" };
        if (std.mem.eql(u8, cmd, "wait") or std.mem.eql(u8, cmd, "record")) return .{ .code = 0, .out = "ok\n" };
        if (std.mem.eql(u8, cmd, "tree") or std.mem.eql(u8, cmd, "find")) {
            if (!f.names) return .{ .code = 2, .err = "headdesk: no app on demo has an accessibility bus\n" };
            if (std.mem.eql(u8, cmd, "tree")) return .{ .code = 0, .out = tree_text };
            var o: std.ArrayList(u8) = .empty;
            var it = std.mem.splitScalar(u8, tree_text, '\n');
            while (it.next()) |l| {
                const t = std.mem.trim(u8, l, " ");
                if (std.mem.startsWith(u8, t, "app ") or t.len == 0) continue;
                const q = std.mem.indexOfScalar(u8, t, '"').?;
                const name = t[q + 1 .. q + 1 + std.mem.indexOfScalar(u8, t[q + 1 ..], '"').?];
                if (std.ascii.findIgnoreCase(name, rest[0]) == null) continue;
                if (std.mem.startsWith(u8, t, "label") or std.mem.startsWith(u8, t, "application")) continue;
                try o.print(a, "click=50,25 {s}\n", .{t});
            }
            if (o.items.len == 0) return .{ .code = 1, .out = "nothing is called that\n" };
            return .{ .code = 0, .out = o.items };
        }
        // an input: the desktop changes
        if (!f.still) f.state += 1;
        if (std.mem.eql(u8, cmd, "click")) return .{ .code = 0, .out = "at=50,25 window=1\n" };
        if (std.mem.eql(u8, cmd, "press")) return .{ .code = 0, .out = "pressed push button \"Open\"\n" };
        return .{ .code = 0 };
    }
};

const Got = struct { text: []const u8, is_error: bool, image: ?[]const u8 = null };

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    cfg: config.Config,
    fake: Fake,
    server: server.Server,
    out: std.ArrayList(u8) = .empty,
    n: u32 = 0,

    const file =
        \\[desk demo]
        \\app = demo-app --flag
        \\size = 640x400
        \\may = act
        \\max_type = 20
        \\actions_per_minute = 30
        \\
        \\[desk wall]
        \\app = demo-app
        \\
        \\[desk far]
        \\backend = vm
        \\vm = testvm
        \\app = demo-app
        \\may = act
        \\
        \\[desk mine]
        \\backend = mac
        \\may = act
        \\
    ;

    fn make(r: *Rig, body: []const u8) !void {
        r.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const a = r.arena.allocator();
        r.tmp = testing.tmpDir(.{});
        var d: config.Diag = .{};
        r.cfg = try config.parse(a, body, &d);
        r.cfg.data = try r.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        r.cfg.limactl = "limactl";
        r.fake = .{ .gpa = testing.allocator };
        r.out = .empty;
        r.n = 0;
        try r.serve();
    }

    fn serve(r: *Rig) !void {
        r.server = try server.Server.init(testing.allocator, testing.io, &r.cfg, r.fake.runner());
        r.server.captured = &r.out;
        r.server.clock_ms = when.parseMs("2026-12-06T10:00:00Z").?;
        r.server.no_pause = true;
    }

    fn done(r: *Rig) void {
        r.server.deinit();
        r.out.deinit(testing.allocator);
        r.fake.deinit();
        r.tmp.cleanup();
        r.arena.deinit();
    }

    fn call(r: *Rig, name: []const u8, args_json: []const u8) !Got {
        const a = r.arena.allocator();
        r.n += 1;
        r.out.clearRetainingCapacity();
        try r.server.handleLine(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ r.n, name, args_json }));
        const v = jv.parse(a, try a.dupe(u8, r.out.items)).?;
        var got: Got = .{ .text = "", .is_error = jv.boolean(jv.at(v, &.{ "result", "isError" })).? };
        for (jv.arr(jv.at(v, &.{ "result", "content" })).?) |c| {
            const kind = jv.str(jv.get(c, "type")).?;
            if (std.mem.eql(u8, kind, "text")) got.text = jv.str(jv.get(c, "text")).?;
            if (std.mem.eql(u8, kind, "image")) got.image = jv.str(jv.get(c, "data")).?;
        }
        return got;
    }

    fn expect(r: *Rig, name: []const u8, args_json: []const u8, is_error: bool, needle: []const u8) !Got {
        const got = try r.call(name, args_json);
        if (got.is_error != is_error or std.mem.indexOf(u8, got.text, needle) == null) {
            std.debug.print("{s} {s}\n  wanted {s}\"{s}\"\n  got    {s}\"{s}\"\n", .{ name, args_json, if (is_error) "error " else "", needle, if (got.is_error) "error " else "", got.text });
            return error.TestUnexpectedResult;
        }
        return got;
    }

    /// A look, and its frame's hash.
    fn look(r: *Rig, desk: []const u8) ![]const u8 {
        const a = r.arena.allocator();
        const got = try r.expect("desk_look", try std.fmt.allocPrint(a, "{{\"desk\":\"{s}\"}}", .{desk}), false, ": frame ");
        const at = std.mem.indexOf(u8, got.text, ": frame ").? + 8;
        return a.dupe(u8, got.text[at .. at + 16]);
    }

    fn args(r: *Rig, comptime fmt: []const u8, values: anytype) ![]const u8 {
        return std.fmt.allocPrint(r.arena.allocator(), fmt, values);
    }

    fn log(r: *Rig) ![]const u8 {
        return r.tmp.dir.readFileAlloc(testing.io, "actions.log", r.arena.allocator(), .unlimited) catch "";
    }

    fn calls(r: *Rig, prefix: []const u8) usize {
        var n: usize = 0;
        for (r.fake.calls.items) |c| n += @intFromBool(std.mem.startsWith(u8, c, prefix));
        return n;
    }

    fn afterFrame(r: *Rig, got: Got) ![]const u8 {
        const at = std.mem.indexOf(u8, got.text, "The picture after is frame ").? + 27;
        return r.arena.allocator().dupe(u8, got.text[at .. at + 16]);
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "reading_tools_are_marked_read_only_and_acting_ones_ask_a_person" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const a = r.arena.allocator();
    r.out.clearRetainingCapacity();
    try r.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    const t = jv.arr(jv.at(jv.parse(a, try a.dupe(u8, r.out.items)).?, &.{ "result", "tools" })).?;
    const want = [_][]const u8{ "desk_list", "desk_look", "desk_tree", "desk_find", "desk_wait", "desk_changes", "desk_click", "desk_press", "desk_fill", "desk_type", "desk_key", "desk_scroll", "desk_live", "desk_stop" };
    try testing.expectEqual(want.len, t.len);
    for (t, want, 0..) |tool, name, i| {
        try testing.expectEqualStrings(name, jv.str(jv.get(tool, "name")).?);
        if (i < 6) {
            try testing.expect(jv.boolean(jv.at(tool, &.{ "annotations", "readOnlyHint" })).?);
            try testing.expect(jv.get(tool, "_meta") == null);
        } else {
            try testing.expect(jv.boolean(jv.at(tool, &.{ "annotations", "destructiveHint" })).?);
            try testing.expect(jv.boolean(jv.at(tool, &.{ "_meta", "anthropic/requiresUserInteraction" })).?);
            const names = jv.arr(jv.at(tool, &.{ "inputSchema", "properties", "desk", "enum" })).?;
            // not wall; a live session only where the screen is this Mac's
            try testing.expectEqual(@as(usize, if (i == 12) 1 else 3), names.len);
        }
        if (i >= 6 and i < 12) {
            const req = jv.arr(jv.at(tool, &.{ "inputSchema", "required" })).?;
            try testing.expectEqualStrings("frame", req[1].string);
            try testing.expectEqualStrings("intent", req[2].string);
        }
    }
    try testing.expect(has(jv.str(jv.get(t[6], "description")).?, "Prefer its name"));
    // ask = no: the second marking goes, the first stays
    r.cfg.ask = false;
    r.server.deinit();
    try r.serve();
    r.out.clearRetainingCapacity();
    try r.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    try testing.expect(!has(r.out.items, "requiresUserInteraction"));
    try testing.expect(has(r.out.items, "destructiveHint"));
}

test "a_look_starts_the_owner's_app_frozen_in_a_box_and_keeps_the_picture" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const got = try r.call("desk_look", "{\"desk\":\"demo\"}");
    try testing.expect(!got.is_error);
    try testing.expect(got.image != null);
    try testing.expect(r.fake.asked("headdesk start demo --size 640x400 --frozen --sandbox --box demo -- dbus-run-session -- demo-app --flag"));
    try testing.expect(r.fake.asked("headdesk step demo 60 --until-quiet"));
    try testing.expect(has(got.text, "640 x 400 pixels, the whole desktop"));
    try testing.expect(has(got.text, "window 1 toplevel"));
    try testing.expect(has(got.text, server.outside));
    const h = try r.look("demo");
    const kept = try r.tmp.dir.readFileAlloc(testing.io, try r.args("frames/demo/{s}.png", .{h}), r.arena.allocator(), .unlimited);
    try testing.expectEqual(@as(u32, 640), png.sniff(kept).?.width);
    try testing.expect(has(try r.log(), "\"tool\":\"start\""));
    // started once only
    try testing.expectEqual(@as(usize, 1), r.calls("headdesk start"));
    _ = try r.expect("desk_list", "{}", false, "demo: a headless desktop on this machine, started by deskmcp with the owner's app in a box");
    _ = try r.expect("desk_look", "{\"desk\":\"attic\"}", true, "no desktop called \"attic\"; there are: demo, wall, far, mine");
}

test "an_action_names_a_frame_that_is_current_and_says_the_frames_before_and_after" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    // no click before a look
    _ = try r.expect("desk_click", "{\"desk\":\"demo\",\"frame\":\"0000000000000000\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "is not one deskmcp returned for demo in this session: call desk_look first");
    const h = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"name\":\"Open\"}}", .{h}), true, "say in a short sentence what this does (intent)");
    _ = try r.expect("desk_click", "{\"desk\":\"demo\",\"intent\":\"x\",\"name\":\"Open\"}", true, "say which frame");
    const got = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open the file\",\"name\":\"Open\"}}", .{h}), false, "Done on demo: click on push button \"Open\". Intent: open the file");
    try testing.expect(std.mem.startsWith(u8, got.text, try r.args("frames: before {s} (png sha256 ", .{h})));
    try testing.expect(got.image != null);
    try testing.expect(r.fake.asked("headdesk click demo --name Open"));
    const log = try r.log();
    try testing.expect(has(log, try r.args("\"tool\":\"desk_click\",\"intent\":\"open the file\",\"target\":\"push button \\\"Open\\\"\",\"what\":\"click on push button \\\"Open\\\"\",\"before\":\"{s}\"", .{h})));
    try testing.expect(has(log, "\"after_file\":\"frames/demo/"));
    // the frame before is stale now: the desktop changed
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open again\",\"name\":\"Open\"}}", .{h}), true, try r.args("stale look: demo has changed since frame {s}", .{h}));
    try testing.expectEqual(@as(usize, 1), r.calls("headdesk click"));
    // the picture after may be named
    const after = try r.afterFrame(got);
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open again\",\"name\":\"Open\"}}", .{after}), false, "Done on demo");
    // something else drew in between
    const h2 = try r.look("demo");
    r.fake.change_behind = true;
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open\",\"name\":\"Open\"}}", .{h2}), true, "stale look");
    try testing.expect(has(try r.log(), "\"not_done\":\"stale look"));
}

test "an_irreversible_target_is_refused_until_the_call_says_so" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"settle the bill\",\"name\":\"Pay now\"}}", .{h}), true, "push button \"Pay now\" holds \"pay\", which the owner's list marks as irreversible: nothing was done. If this is meant, call again with irreversible: true");
    // by pixels too: what is under the point is read first
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"settle the bill\",\"x\":30,\"y\":20}}", .{h}), true, "push button \"Pay now\" holds \"pay\"");
    // the intent's words count
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"delete the draft\",\"name\":\"Open\"}}", .{h}), true, "the intent holds \"delete\"");
    try testing.expectEqual(@as(usize, 0), r.calls("headdesk click"));
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"settle the bill\",\"name\":\"Pay now\",\"irreversible\":true}}", .{h}), false, "Marked irreversible (\"pay\"), and the call said irreversible: true");
    try testing.expect(has(try r.log(), "\"irreversible\":\"pay\""));
    // a point on nothing irreversible goes, and says what was there
    const h2 = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open it\",\"x\":250,\"y\":20,\"button\":\"right\",\"double\":true}}", .{h2}), false, "right double click at 250,20 on push button \"Open\"");
    try testing.expect(r.fake.asked("headdesk click demo 250 20 --button right --double"));
    // with ask = no nobody is asked: refused outright
    r.cfg.ask = false;
    const h3 = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"pay\",\"name\":\"Pay now\",\"irreversible\":true}}", .{h3}), true, "set to ask nobody (ask = no): refused");
}

test "points_typing_and_keys_are_checked_before_anything_is_sent" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"x\",\"x\":640,\"y\":5}}", .{h}), true, "640,5 is outside frame");
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"name it\",\"text\":\"caf\\u00e9\"}}", .{h}), true, "byte 4 of the text (0xc3) has no key");
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"name it\",\"text\":\"123456789012345678901\"}}", .{h}), true, "at most 20 may be typed on demo");
    _ = try r.expect("desk_key", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"restart\",\"keys\":\"ctrl+alt+Delete\"}}", .{h}), true, "ctrl+alt+Delete was not pressed on demo: Ctrl+Alt with Delete or Backspace");
    _ = try r.expect("desk_key", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"x\",\"keys\":\"hyper+x\"}}", .{h}), true, "is not a chord");
    _ = try r.expect("desk_scroll", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"x\",\"steps\":0}}", .{h}), true, "steps is from -20 to 20");
    try testing.expectEqual(@as(usize, 0), r.calls("headdesk type") + r.calls("headdesk key") + r.calls("headdesk click"));
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"name it\",\"text\":\"Hello\"}}", .{h}), false, "type 5 characters into text box \"Name\"");
    try testing.expect(r.fake.asked("headdesk type demo Hello"));
    try testing.expect(!has(try r.log(), "Hello"));
    const h2 = try r.look("demo");
    _ = try r.expect("desk_key", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"save\",\"keys\":\"ctrl+s Return\",\"look_after\":false}}", .{h2}), false, "Call desk_look to see what came of it");
    try testing.expect(r.fake.asked("headdesk key demo ctrl+s Return"));
    const h3 = try r.look("demo");
    _ = try r.expect("desk_fill", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"name it\",\"field\":\"Name\",\"text\":\"h\\u00e9llo\"}}", .{h3}), false, "fill text box \"Name\" with 6 bytes");
    try testing.expect(r.fake.asked("headdesk fill demo Name h\xc3\xa9llo"));
    const h4 = try r.look("demo");
    _ = try r.expect("desk_scroll", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"see more\",\"steps\":3,\"x\":20,\"y\":110}}", .{h4}), false, "scroll 3 notches down over text box \"Name\"");
    try testing.expect(r.fake.asked("headdesk move demo 20 110"));
    try testing.expect(r.fake.asked("headdesk scroll demo 3"));
}

test "a_picture_after_that_was_not_shown_cannot_be_named" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("demo");
    const got = try r.expect("desk_press", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open\",\"name\":\"Open\",\"look_after\":false}}", .{h}), false, "Call desk_look");
    try testing.expect(got.image == null);
    const at = std.mem.indexOf(u8, got.text, " after ").? + 7;
    const after = got.text[at .. at + 16];
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open\",\"name\":\"Open\"}}", .{after}), true, "call desk_look first");
}

test "a_desktop_that_may_only_be_looked_at_gets_no_action" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("wall");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"wall\",\"frame\":\"{s}\",\"intent\":\"x\",\"name\":\"Open\"}}", .{h}), true, "wall may only be looked at");
    _ = try r.expect("desk_stop", "{\"desk\":\"wall\"}", true, "wall may only be looked at");
    try testing.expectEqual(@as(usize, 0), r.calls("headdesk click"));
}

test "a_wait_returns_when_a_name_appears_or_goes_or_says_it_did_not" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Open\"}", false, "\"Open\" is on demo (after 0 ms):\nclick=50,25 push button \"Open\"");
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Saved\",\"gone\":true}", false, "nothing on demo is called \"Saved\" any more");
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Saved\",\"timeout_s\":2}", true, "after 2 s \"Saved\" is not on demo");
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Open\",\"gone\":true,\"timeout_s\":1}", true, "is still on demo");
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Open\",\"timeout_s\":61}", true, "timeout_s is from 1 to 60");
    _ = try r.expect("desk_find", "{\"desk\":\"demo\",\"text\":\"pay\"}", false, "click=50,25 push button \"Pay now\"");
    _ = try r.expect("desk_find", "{\"desk\":\"demo\",\"text\":\"zzz\"}", false, "nothing on demo is called \"zzz\"");
    _ = try r.expect("desk_tree", "{\"desk\":\"demo\"}", false, "text box \"Name\" at=10,100");
    r.fake.names = false;
    _ = try r.expect("desk_wait", "{\"desk\":\"demo\",\"text\":\"Open\"}", true, "no app on demo has an accessibility bus");
}

test "an_app_that_names_nothing_is_acted_on_by_pixels" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.fake.names = false;
    const h = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"press the left button\",\"x\":30,\"y\":20}}", .{h}), false, "click at 30,20 on nothing the app names");
    const h2 = try r.look("demo");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"x\",\"name\":\"Open\"}}", .{h2}), true, "no app on demo has an accessibility bus; nothing was done");
}

test "stop_ends_the_desktop_and_discard_empties_its_box" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("demo");
    _ = try r.expect("desk_changes", "{\"desk\":\"demo\"}", false, "added   /root/note.txt");
    _ = try r.expect("desk_stop", "{\"desk\":\"demo\",\"discard\":true}", false, "demo was ended. Its box was emptied");
    try testing.expect(r.fake.asked("headdesk box reset demo"));
    // its frames went with it
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"x\",\"name\":\"Open\"}}", .{h}), true, "call desk_look first");
    _ = try r.look("demo");
    try testing.expectEqual(@as(usize, 2), r.calls("headdesk start"));
    // deskmcp ends what it started when it ends
    r.server.endStarted();
    try testing.expect(!r.fake.running);
}

test "a_vm_desktop_is_the_same_words_through_limactl_and_its_picture_comes_over_stdout" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    const h = try r.look("far");
    try testing.expect(r.fake.asked("vm-shot far "));
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"far\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), false, "press push button \"Open\"");
    try testing.expect(r.fake.asked("headdesk press far Open"));
}

test "the_mac_is_headsight_with_act_and_a_window's_own_hash" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    _ = try r.expect("desk_stop", "{\"desk\":\"mine\"}", true, "this Mac's own screen: deskmcp does not end it");
    const got = try r.expect("desk_look", "{\"desk\":\"mine\",\"window\":7}", false, "mine: frame ");
    try testing.expect(r.fake.asked("headsight hash --window 7"));
    try testing.expect(r.fake.asked("headsight shot "));
    try testing.expect(!r.fake.asked("headsight start"));
    try testing.expect(!r.fake.asked("headsight step"));
    const at = std.mem.indexOf(u8, got.text, ": frame ").? + 8;
    const h = got.text[at .. at + 16];
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"x\":250,\"y\":20}}", .{h}), false, "click at 250,20 on push button \"Open\"");
    try testing.expect(r.fake.asked("headsight act click 250 20 --window 7"));
    _ = try r.expect("desk_changes", "{\"desk\":\"mine\"}", true, "it has no box");
}

test "an_action_over_the_limit_of_a_minute_is_refused" {
    var r: Rig = undefined;
    try r.make(
        \\[desk demo]
        \\app = demo-app
        \\may = act
        \\actions_per_minute = 2
        \\
    );
    defer r.done();
    var h = try r.look("demo");
    for (0..2) |_| {
        const got = try r.expect("desk_press", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open\",\"name\":\"Open\"}}", .{h}), false, "Done");
        h = try r.afterFrame(got);
    }
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"open\",\"name\":\"Open\"}}", .{h}), true, "demo has had 2 actions in the last minute");
}

test "an_action_that_changes_nothing_on_screen_says_the_same_frame_twice" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.fake.still = true;
    const h = try r.look("demo");
    const got = try r.expect("desk_scroll", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"see more\",\"steps\":-2}}", .{h}), false, "The desktop looks the same as before.");
    try testing.expect(has(got.text, try r.args("as frames/demo/{s}.png and frames/demo/{s}.png", .{ h, h })));
    // and the frame may be named again
    _ = try r.expect("desk_scroll", try r.args("{{\"desk\":\"demo\",\"frame\":\"{s}\",\"intent\":\"see more\",\"steps\":1}}", .{h}), false, "scroll 1 notches down");
}

test "a_look_at_an_empty_desktop_says_what_became_of_its_app" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.fake.no_window = true;
    _ = try r.expect("desk_look", "{\"desk\":\"demo\"}", false, "No window is open on demo. Its app pid=2 exited=127 dbus-run-session.");
}

// ---- live sessions ----

const two_apps = "id=9 app=\"Mail\" title=\"Inbox\" size=300x200 at=700,0\nid=7 app=\"Demo\" title=\"Demo\" size=640x400 at=0,0\n";

/// A look at the Mac's window 7, and its frame's hash.
fn lookWindow(r: *Rig) ![]const u8 {
    const got = try r.expect("desk_look", "{\"desk\":\"mine\",\"window\":7}", false, "mine: frame ");
    const at = std.mem.indexOf(u8, got.text, ": frame ").? + 8;
    return r.arena.allocator().dupe(u8, got.text[at .. at + 16]);
}

test "a_live_session_is_one_app_on_the_mac_for_a_while_and_needs_a_guard" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    // listed with the acting tools, and marked as they are
    const a = r.arena.allocator();
    r.out.clearRetainingCapacity();
    try r.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    const listed = try a.dupe(u8, r.out.items);
    const at = std.mem.indexOf(u8, listed, "\"name\":\"desk_live\"").?;
    try testing.expect(has(listed[at..], "anthropic/requiresUserInteraction"));
    // not on a headless desktop, not with an app that has no window
    _ = try r.expect("desk_live", "{\"desk\":\"demo\",\"app\":\"Demo\"}", true, "a live session is on this Mac's own screen");
    _ = try r.expect("desk_live", "{\"desk\":\"wall\",\"app\":\"Demo\"}", true, "may only be looked at");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Notes\"}", true, "\"Notes\" has no window on mine; the apps with one: Demo");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"minutes\":0}", true, "minutes is from 1 to 60");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"minutes\":61}", true, "minutes is from 1 to 60");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "No live session on mine");
    // no guard, no session: nothing can tell the owner's Esc
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", true, "no live session without a guard");
    r.server.guard = r.fake.guard();
    r.fake.guard_why = "Input Monitoring is off for \"Terminal\"";
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", true, "the guard did not start: Input Monitoring is off for \"Terminal\"");
    r.fake.guard_why = null;
    // the app's name as the Mac writes it, whatever the call's capitals
    const got = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"demo\"}", false, "Live on mine with Demo for 10 minutes");
    try testing.expect(has(got.text, "until 10:10:00"));
    try testing.expect(has(got.text, "Esc twice"));
    try testing.expect(r.fake.guard_on);
    // the guard is the desktop's own headsight
    try testing.expectEqualStrings("headsight guard", r.fake.guard_words[0..r.fake.guard_words_len]);
    try testing.expect(has(try r.log(), "\"tool\":\"desk_live\",\"what\":\"started with Demo for 10 minutes\""));
    // one at a time
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", true, "a live session with Demo is running on mine");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "Live on mine with Demo, 10 minutes left");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"end\":true}", false, "The live session on mine ended: asked to");
    try testing.expect(!r.fake.guard_on);
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"end\":true}", false, "No live session on mine");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"minutes\":30}", false, "for 30 minutes");
}

test "in_a_live_session_every_action_stays_in_the_app" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.server.guard = r.fake.guard();
    r.fake.mac_windows = two_apps;
    // before the session a look is of the whole screen, and names every window
    const before = try r.expect("desk_look", "{\"desk\":\"mine\"}", false, "the whole desktop");
    try testing.expect(has(before.text, "Inbox"));
    const whole = try r.look("mine");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine with Demo");
    // a point: only in a frame of one of the app's windows
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"x\":250,\"y\":20}}", .{whole}), true, "in a live session a point is in a frame of one of Demo's windows (7): look at one with desk_look and its window");
    _ = try r.expect("desk_scroll", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"go down\",\"steps\":3,\"x\":250,\"y\":20}}", .{whole}), true, "in a live session a point is in a frame of one of Demo's windows");
    // in the session a look is of the app's window alone, and says nothing of the others
    const shots = r.calls("headsight shot");
    const inside = try r.expect("desk_look", "{\"desk\":\"mine\"}", false, "mine: frame ");
    try testing.expect(has(inside.text, "window 7, the front window of Demo"));
    try testing.expect(!has(inside.text, "Inbox") and !has(inside.text, "Mail"));
    try testing.expect(has(inside.text, "app=\"Demo\""));
    try testing.expectEqual(shots + 1, r.calls("headsight shot"));
    try testing.expect(r.fake.asked("headsight hash --window 7"));
    _ = try r.expect("desk_look", "{\"desk\":\"mine\",\"window\":9}", true, "in a live session a look is of one of Demo's windows (7): the rest of the screen is not shown");
    try testing.expectEqual(shots + 1, r.calls("headsight shot"));
    // a named thing is looked for in the app, and acted on there
    var h = try lookWindow(&r);
    var got = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), false, "Done on mine: press push button \"Open\"");
    try testing.expect(r.fake.asked("headsight find Open --app Demo"));
    try testing.expect(r.fake.asked("headsight act press Open --app Demo"));
    h = try r.afterFrame(got);
    got = try r.expect("desk_fill", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say who\",\"field\":\"Name\",\"text\":\"Ada\"}}", .{h}), false, "Done on mine: fill text box \"Name\"");
    try testing.expect(r.fake.asked("headsight act fill Name Ada --app Demo"));
    h = try r.afterFrame(got);
    got = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), false, "Done on mine: click on push button \"Open\"");
    try testing.expect(r.fake.asked("headsight act click --name Open --app Demo"));
    // a point: only in a frame of one of the app's windows
    h = try r.afterFrame(got);
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"x\":250,\"y\":20}}", .{h}), false, "click at 250,20");
    // keys, typing and a scroll where the pointer is go to whatever is in
    // front, and that is Mail
    const n = r.calls("headsight act");
    h = try lookWindow(&r);
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{h}), true, "Demo is not in front on mine (Mail is), and typing goes to whatever is in front: nothing was done. desk_press and desk_fill reach Demo without it");
    _ = try r.expect("desk_key", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"save\",\"keys\":\"cmd+s\"}}", .{h}), true, "Demo is not in front on mine (Mail is), and keys go to whatever is in front");
    _ = try r.expect("desk_scroll", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"go down\",\"steps\":3}}", .{h}), true, "Demo is not in front on mine (Mail is), and the wheel turns where the pointer is");
    try testing.expectEqual(n, r.calls("headsight act"));
    // with the app in front they go through
    r.fake.mac_windows = "id=7 app=\"Demo\" title=\"Demo\" size=640x400 at=0,0\nid=9 app=\"Mail\" title=\"Inbox\" size=300x200 at=700,0\n";
    got = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{h}), false, "Done on mine: type 5 characters");
    // what has the keyboard is asked of the app alone
    try testing.expect(r.fake.asked("headsight tree --app Demo --max 1500"));
    // outside a session nothing of this holds
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"end\":true}", false, "ended");
    r.fake.mac_windows = two_apps;
    h = try r.look("mine");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"x\":250,\"y\":20}}", .{h}), false, "click at 250,20");
}

test "frame_now_acts_on_a_named_thing_without_a_look_in_a_live_session_only" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.server.guard = r.fake.guard();
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "frame now is for a live session");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "frame \"now\"");
    // two in a row, with no look between: each is found in the app as it is then
    var got = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine: press push button \"Open\"");
    try testing.expect(std.mem.startsWith(u8, got.text, "frames: before "));
    got = try r.expect("desk_fill", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"say who\",\"field\":\"Name\",\"text\":\"Ada\"}", false, "Done on mine: fill text box \"Name\"");
    got = try r.expect("desk_click", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine: click on push button \"Open\"");
    // the picture before is of the app's window as it was then, and is in the log
    try testing.expect(has(try r.log(), "\"tool\":\"desk_fill\",\"intent\":\"say who\",\"target\":\"text box \\\"Name\\\"\",\"what\":\"fill text box \\\"Name\\\" with 3 bytes\",\"before\":\""));
    try testing.expect(r.fake.asked("headsight shot "));
    // a point, keys and typing are decided on a picture: they need its frame
    _ = try r.expect("desk_click", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"x\":250,\"y\":20}", true, "frame now is for a thing named by the app (desk_press, desk_fill, desk_click with a name): a point, keys and typing need the frame of a look");
    _ = try r.expect("desk_type", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"say hello\",\"text\":\"hello\"}", true, "frame now is for a thing named by the app");
    _ = try r.expect("desk_key", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"save\",\"keys\":\"cmd+s\"}", true, "frame now is for a thing named by the app");
    // the irreversible words hold as ever
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"settle it\",\"name\":\"Pay now\"}", true, "which the owner's list marks as irreversible");
}

test "a_dry_session_does_everything_but_the_action" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    // it posts nothing, so it needs no guard
    const got = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"dry\":true}", false, "Live on mine with Demo for 10 minutes, dry: every call is checked and answered, and nothing is clicked, typed or pressed");
    try testing.expect(!has(got.text, "guard"));
    const h = try lookWindow(&r);
    const said = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), false, "Dry session: nothing was done on mine. It would: press push button \"Open\". Intent: open it");
    try testing.expect(said.image == null);
    try testing.expect(r.fake.asked("headsight find Open --app Demo"));
    try testing.expect(!r.fake.asked("headsight act"));
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{h}), false, "It would: type 5 characters");
    // the checks are the real ones
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"settle it\",\"name\":\"Pay now\"}}", .{h}), true, "irreversible");
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"x\",\"name\":\"Nothing\"}}", .{h}), true, "nothing on mine is called");
    try testing.expect(!r.fake.asked("headsight act"));
    try testing.expect(has(try r.log(), "\"what\":\"press push button \\\"Open\\\"\",\"before\":\""));
    try testing.expect(has(try r.log(), "\"not_done\":\"dry session\""));
}

test "a_live_session_ends_by_its_time_by_quiet_and_when_the_app_is_gone" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.server.guard = r.fake.guard();
    // its time
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"minutes\":3}", false, "for 3 minutes");
    r.server.clock_ms.? += 100_000;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine");
    r.server.clock_ms.? += 100_000;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "The live session on mine ended: its 3 minutes are over. Nothing was done");
    try testing.expect(!r.fake.guard_on);
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "No live session on mine. The last one ended: its 3 minutes are over");
    try testing.expect(has(try r.log(), "\"tool\":\"desk_live\",\"what\":\"ended: its 3 minutes are over\""));
    // two minutes with nothing asked
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    r.server.clock_ms.? += 121_000;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "The live session on mine ended: nothing was asked of it for 2 minutes");
    // a look counts as asking
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    r.server.clock_ms.? += 100_000;
    _ = try lookWindow(&r);
    r.server.clock_ms.? += 100_000;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine");
    // the app quit
    r.fake.mac_windows = "id=9 app=\"Mail\" title=\"Inbox\" size=300x200 at=700,0\n";
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "The live session on mine ended: Demo has no window any more. Nothing was done");
    try testing.expect(!r.fake.guard_on);
    // the screen was locked: nobody is watching
    r.fake.mac_windows = "id=7 app=\"Demo\" title=\"Demo\" size=640x400 at=0,0\n";
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    r.fake.locked = true;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "The live session on mine ended: the screen is locked. Nothing was done");
    try testing.expect(!r.fake.guard_on);
    // and none starts while it is
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", true, "the screen of this Mac is locked: a live session is for a person at the screen");
    try testing.expectEqual(@as(u32, 4), r.fake.guard_starts);
    r.fake.locked = false;
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\",\"dry\":true}", false, "Live on mine");
}

test "esc_twice_stops_everything_and_the_owners_own_input_pauses_what_posts_input" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.server.guard = r.fake.guard();
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    const h = try lookWindow(&r);
    // the owner types: what posts input waits, what goes through the app's own actions goes on
    r.fake.signal = .touched;
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{h}), true, "paused: the owner is using the keyboard or the mouse, and typing would mix with it. Nothing was done");
    _ = try r.expect("desk_key", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"save\",\"keys\":\"cmd+s\"}}", .{h}), true, "paused: the owner is using the keyboard or the mouse");
    _ = try r.expect("desk_click", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), true, "paused");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "paused");
    var got = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{h}), false, "Done on mine: press");
    // the owner says go on
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"resume\":true}", false, "The live session on mine goes on");
    got = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{try r.afterFrame(got)}), false, "Done on mine: type");
    // Esc twice: the session ends, and nothing more is done on the desktop
    r.fake.signal = .stop;
    const n = r.calls("headsight act");
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "stopped by the owner (Esc twice): the live session on mine ended and nothing was done");
    try testing.expect(!r.fake.guard_on);
    const whole = try r.look("mine");
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{whole}), true, "stopped by the owner (Esc twice): nothing is done on mine until the owner starts a live session or says to go on");
    try testing.expectEqual(n, r.calls("headsight act"));
    try testing.expect(has(try r.log(), "\"what\":\"ended: the owner pressed Esc twice\""));
    // looking is not stopped
    _ = try r.look("mine");
    // go on, said by the owner, lets ordinary calls through again
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"resume\":true}", false, "mine is no longer stopped");
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{whole}), false, "Done on mine");
    // a new session ends a stop too
    r.fake.signal = .stop;
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "stopped by the owner (Esc twice)");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine");
}

test "while_a_password_field_keeps_esc_from_being_heard_nothing_is_done_and_a_guard_that_is_gone_ends_the_session" {
    var r: Rig = undefined;
    try r.make(Rig.file);
    defer r.done();
    r.server.guard = r.fake.guard();
    _ = try r.expect("desk_live", "{\"desk\":\"mine\",\"app\":\"Demo\"}", false, "Live on mine");
    // a password field has the keyboard: macOS passes no key to any listener
    const n = r.calls("headsight act");
    r.fake.signal = .deaf;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "a password field has the keyboard on this Mac, and while it does the owner's Esc is not heard: nothing is done on mine until the field is left");
    r.fake.signal = .deaf;
    const h = try lookWindow(&r); // a look goes on
    r.fake.signal = .deaf;
    _ = try r.expect("desk_type", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"say hello\",\"text\":\"hello\"}}", .{h}), true, "Nothing was done; the live session goes on");
    try testing.expectEqual(n, r.calls("headsight act"));
    // the session is still there, and goes on when keys are heard again
    r.fake.signal = .deaf;
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "Live on mine with Demo, 10 minutes left, not acting while a password field has the keyboard");
    _ = try r.expect("desk_live", "{\"desk\":\"mine\"}", false, "Live on mine with Demo, 10 minutes left.");
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", false, "Done on mine");
    // the guard ended (macOS turned the listening off, or its program died): no guard, no session
    r.fake.signal = .gone;
    _ = try r.expect("desk_press", "{\"desk\":\"mine\",\"frame\":\"now\",\"intent\":\"open it\",\"name\":\"Open\"}", true, "The live session on mine ended: the guard stopped listening");
    try testing.expect(!r.fake.guard_on);
    try testing.expect(has(try r.log(), "\"what\":\"ended: the guard stopped listening\""));
    // that is an end, not a stop: an ordinary call is taken
    const whole = try r.look("mine");
    _ = try r.expect("desk_press", try r.args("{{\"desk\":\"mine\",\"frame\":\"{s}\",\"intent\":\"open it\",\"name\":\"Open\"}}", .{whole}), false, "Done on mine");
}
