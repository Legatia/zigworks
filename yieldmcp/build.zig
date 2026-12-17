const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out debug info (for release binaries)") orelse false;

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    // keygate holds the wallet's key and signs; its wallet module is the
    // Solana decoder, the transaction checks and the RPC client both
    // programs run (a path dependency on ../keygate). Its program is used
    // by the smoke only, so it is built with test-paths: it takes its
    // rules, log and store from the smoke's temporary ones. yieldmcp's
    // release doesn't carry it.
    const keygate = b.dependency("keygate", .{ .target = target, .optimize = optimize, .strip = strip, .@"test-paths" = true });
    const wallet = keygate.module("wallet");

    const mod = module(b, "src/main.zig", target, optimize, strip, wallet);
    mod.addOptions("build_options", options);
    const exe = b.addExecutable(.{ .name = "yieldmcp", .root_module = mod });
    b.installArtifact(exe);

    // A stand-in for Kamino's API and a Solana RPC, to try it without money.
    const sim_mod = module(b, "src/sim_main.zig", target, optimize, strip, wallet);
    sim_mod.addOptions("build_options", options);
    const sim = b.addExecutable(.{ .name = "yieldmcp-sim", .root_module = sim_mod });
    b.installArtifact(sim);

    // The one check against the real thing: reads Kamino's API and a public
    // RPC, asks for unsigned transactions, signs and sends nothing. Not part
    // of `test`: it needs the network.
    const live_mod = module(b, "src/live_main.zig", target, optimize, strip, wallet);
    const live = b.addExecutable(.{ .name = "yieldmcp-live", .root_module = live_mod });
    b.installArtifact(live);
    const run_live = b.addRunArtifact(live);
    run_live.has_side_effects = true;
    b.step("live", "Ask Kamino's real API for unsigned transactions and check them (network; signs and sends nothing)").dependOn(&run_live.step);

    const unit = b.addTest(.{ .root_module = mod });
    const run_unit = b.addRunArtifact(unit);

    const sh = if (@import("builtin").os.tag == .windows) "sh" else "/bin/sh";
    const smoke = b.addSystemCommand(&.{ sh, "scripts/smoke.sh" });
    smoke.addArtifactArg(exe);
    smoke.addArtifactArg(sim);
    // keygate, built from ../keygate: it holds the test wallets' keys (in a
    // temporary store) and signs
    smoke.addArtifactArg(keygate.artifact("keygate"));
    smoke.has_side_effects = true;
    smoke.step.dependOn(&run_unit.step);

    b.step("unit", "Run the unit tests").dependOn(&run_unit.step);
    const test_step = b.step("test", "Run the unit tests, then scripts/smoke.sh");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&smoke.step);
}

fn module(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool, wallet: *std.Build.Module) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
    if (target.result.os.tag == .windows) m.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    m.addImport("wallet", wallet);
    return m;
}
