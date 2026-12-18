const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out debug info (for release binaries)") orelse false;

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    // spendmcp runs the keygate program; it has no build dependency on it.
    const mod = module(b, "src/main.zig", target, optimize, strip);
    mod.addOptions("build_options", options);
    const exe = b.addExecutable(.{ .name = "spendmcp", .root_module = mod });
    b.installArtifact(exe);

    // A stand-in for `keygate checkout`, for the tests only (not installed):
    // it records its standard input to a file and answers after a wait.
    const standin_mod = module(b, "src/standin_keygate.zig", target, optimize, strip);
    const standin = b.addExecutable(.{ .name = "spendmcp-standin-keygate", .root_module = standin_mod });

    // the unit tests know where the stand-in is
    const test_options = b.addOptions();
    test_options.addOptionPath("standin", standin.getEmittedBin());
    const test_mod = module(b, "src/main.zig", target, optimize, strip);
    test_mod.addOptions("build_options", options);
    test_mod.addOptions("test_options", test_options);
    const unit = b.addTest(.{ .root_module = test_mod });
    const run_unit = b.addRunArtifact(unit);

    const sh = if (@import("builtin").os.tag == .windows) "sh" else "/bin/sh";
    const smoke = b.addSystemCommand(&.{ sh, "scripts/smoke.sh" });
    smoke.addArtifactArg(exe);
    smoke.addArtifactArg(standin);
    smoke.has_side_effects = true;
    smoke.step.dependOn(&run_unit.step);

    b.step("unit", "Run the unit tests").dependOn(&run_unit.step);
    const test_step = b.step("test", "Run the unit tests, then scripts/smoke.sh");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&smoke.step);
}

fn module(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
}
