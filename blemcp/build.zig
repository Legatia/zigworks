const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out debug info (for release binaries)") orelse false;

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
    mod.addOptions("build_options", options);
    if (target.result.os.tag == .macos) {
        // The Mac's Bluetooth is reached through a little Objective-C.
        b.graph.poisonCache();
        if (std.zig.system.darwin.getSdk(b.graph.arena, b.graph.io, &target.result)) |sdk| {
            mod.addSystemFrameworkPath(b.graph.cwdRelativePath(b.pathJoin(&.{ sdk, "System/Library/Frameworks" })));
            mod.addSystemIncludePath(b.graph.cwdRelativePath(b.pathJoin(&.{ sdk, "usr/include" })));
            mod.addLibraryPath(b.graph.cwdRelativePath(b.pathJoin(&.{ sdk, "usr/lib" })));
        }
        mod.addCSourceFile(.{ .file = b.path("src/mac/ble.m"), .flags = &.{"-fobjc-arc"} });
        mod.linkFramework("Foundation", .{});
        mod.linkFramework("CoreBluetooth", .{});
        mod.linkSystemLibrary("objc", .{});
    }
    const exe = b.addExecutable(.{ .name = "blemcp", .root_module = mod });
    b.installArtifact(exe);

    const unit = b.addTest(.{ .root_module = mod });
    const run_unit = b.addRunArtifact(unit);

    const sh = if (@import("builtin").os.tag == .windows) "sh" else "/bin/sh";
    const smoke = b.addSystemCommand(&.{ sh, "scripts/smoke.sh" });
    smoke.addArtifactArg(exe);
    smoke.has_side_effects = true;
    smoke.step.dependOn(&run_unit.step);

    b.step("unit", "Run the unit tests").dependOn(&run_unit.step);
    const test_step = b.step("test", "Run the unit tests, then scripts/smoke.sh");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&smoke.step);
}
