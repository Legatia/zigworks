//! Finding the Chrome that `keygate checkout` opens: harness's search
//! order (harness/src/page.zig), copied, since keygate does not depend on
//! harness. `KEYGATE_CHROME` is looked at only in a -Dtest-paths build.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

const standard_paths: []const []const u8 = switch (builtin.os.tag) {
    .macos => &.{
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
    },
    .windows => &.{
        "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
        "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
        "C:\\Program Files\\Chromium\\Application\\chrome.exe",
        "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
        "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
    },
    else => &.{},
};

/// Looked for on PATH (not on Windows) when no install path has one.
pub const path_names = [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser" };

/// Chrome (or Chromium, or Edge on Windows): `KEYGATE_CHROME` from `env`
/// in a test build (when set, that one or none), else the standard install paths, else (not on
/// Windows) `path_names` in `env`'s PATH's absolute folders. Null if none.
pub fn find(a: Allocator, io: Io, env: *const std.process.Environ.Map) !?[]const u8 {
    return findIn(a, io, env, build_options.test_paths, standard_paths);
}

fn findIn(a: Allocator, io: Io, env: *const std.process.Environ.Map, honour_env: bool, std_paths: []const []const u8) !?[]const u8 {
    // set in a test build: that one or none, so a test can say "no Chrome"
    // on a machine that has one
    if (honour_env) if (env.get("KEYGATE_CHROME")) |p| if (p.len > 0) {
        return if (isFile(io, p)) try a.dupe(u8, p) else null;
    };
    for (std_paths) |p| if (isFile(io, p)) return try a.dupe(u8, p);
    if (is_windows) return null;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (dirs.next()) |d| {
        // a relative entry would find a program in whatever folder keygate
        // was started from
        if (!std.fs.path.isAbsolute(d)) continue;
        for (path_names) |n| {
            const p = try std.fs.path.join(a, &.{ d, n });
            if (isFile(io, p)) return p;
        }
    }
    return null;
}

fn isFile(io: Io, p: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return st.kind != .directory;
}

const t = std.testing;

test "find takes KEYGATE_CHROME only in a test build, then the install paths, then PATH" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.createDirPath(t.io, "bin");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bin/chromium", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mine", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "installed", .data = "" });
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const mine = try std.fs.path.join(a, &.{ root, "mine" });
    const installed = try std.fs.path.join(a, &.{ root, "installed" });
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", bin);
    try env.put("KEYGATE_CHROME", mine);
    // a test build: the variable first
    try t.expectEqualStrings(mine, (try findIn(a, t.io, &env, true, &.{installed})).?);
    // a normal build ignores it
    try t.expectEqualStrings(installed, (try findIn(a, t.io, &env, false, &.{installed})).?);
    if (!is_windows) {
        // no install path: the names on PATH
        try t.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "chromium" }), (try findIn(a, t.io, &env, false, &.{"/no/such/chrome"})).?);
    }
    // a test build with the variable set takes it or nothing (a test can
    // say "no Chrome" on a machine that has one)
    try env.put("KEYGATE_CHROME", try std.fs.path.join(a, &.{ root, "no-such-chrome" }));
    try t.expectEqual(null, try findIn(a, t.io, &env, true, &.{installed}));
    try t.expectEqualStrings(installed, (try findIn(a, t.io, &env, false, &.{installed})).?);
    // nothing anywhere
    var empty: std.process.Environ.Map = .init(a);
    try t.expectEqual(null, try findIn(a, t.io, &empty, true, &.{"/no/such/chrome"}));
}

test "find skips PATH entries that are not absolute" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "bin");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bin/chromium", .data = "" });
    // the folder as the working directory reaches it (std's tmpDir is under ./.zig-cache/tmp)
    const rel = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "bin" });
    try t.expect(isFile(t.io, try std.fs.path.join(a, &.{ rel, "chromium" })));
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}::.", .{rel}));
    try t.expectEqual(null, try findIn(a, t.io, &env, false, &.{"/no/such/chrome"}));
}
