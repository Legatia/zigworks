const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (for release binaries)") orelse false;
    const test_seams = b.option(bool, "test-seams", "Let `bastion yes` and `bastion pin` take the owner's answer from a pipe when BASTION_TEST_TERMINAL=1 (the tests and the smoke script only; never a release)") orelse false;

    // harness's code for a child process and everything it starts (a path
    // dependency on ../harness): bastion ends an MCP server the same way.
    const box = b.dependency("harness", .{ .target = target, .optimize = optimize }).module("box");

    // bastion as built for use, and as the tests run it: only the second
    // takes the owner's answer from anything but a terminal
    const mod = mainModule(b, target, optimize, strip, box, test_seams);
    const exe = b.addExecutable(.{ .name = "bastion", .root_module = mod });
    b.installArtifact(exe);
    const test_mod = if (test_seams) mod else mainModule(b, target, optimize, strip, box, true);
    const test_exe = if (test_seams) exe else b.addExecutable(.{ .name = "bastion-test", .root_module = test_mod });

    // The stand-in MCP server the smoke tests put behind the gate.
    const echo_mod = b.createModule(.{
        .root_source_file = b.path("src/echo_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const echo = b.addExecutable(.{ .name = "bastion-echo", .root_module = echo_mod });

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run bastion").dependOn(&run.step);

    const unit = b.addTest(.{ .root_module = test_mod });
    const run_unit = b.addRunArtifact(unit);

    // The program end to end, with the stand-in server behind it.
    const sh = if (@import("builtin").os.tag == .windows) "sh" else "/bin/sh";
    const smoke = b.addSystemCommand(&.{ sh, "scripts/smoke.sh" });
    smoke.addArtifactArg(test_exe);
    smoke.addArtifactArg(echo);
    // bastion as installed, for the check that it takes no answer from a pipe
    if (test_seams) smoke.addArg("-") else smoke.addArtifactArg(exe);
    smoke.has_side_effects = true;
    smoke.step.dependOn(&run_unit.step);

    b.step("unit", "Run unit tests only").dependOn(&run_unit.step);
    const test_step = b.step("test", "Run unit tests and the smoke tests");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&smoke.step);
}

fn mainModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool, box: *std.Build.Module, test_seams: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "test_seams", test_seams);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
    mod.addOptions("build_options", options);
    mod.addImport("box", box);
    return mod;
}
