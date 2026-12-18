const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (for release binaries)") orelse false;
    const test_paths = b.option(bool, "test-paths", "Let the wallet commands take their rules, log and store from KEYGATE_RULES, KEYGATE_LOG and KEYGATE_STORE (the tests and smoke scripts only; never a release)") orelse false;
    const system_store_tests = b.option(bool, "system-store-tests", "Also test this machine's own store (Keychain, Credential Manager): stores and removes one test entry") orelse false;

    // The Solana decoder, the transaction checks and the RPC client, which
    // `keygate wallet sign` runs before it signs. Exported: yieldmcp
    // imports it (a path dependency on ../keygate) and runs the same checks
    // before it asks for a signature.
    const wallet_mod = b.addModule("wallet", .{
        .root_source_file = b.path("src/wallet/wallet.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
    if (target.result.os.tag == .windows) wallet_mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });

    // keygate as built for use, and as the tests run it: the wallet
    // commands take their paths from the environment only in the second
    const mod = mainModule(b, target, optimize, strip, wallet_mod, test_paths);
    const exe = b.addExecutable(.{ .name = "keygate", .root_module = mod });
    // On macOS the installed keygate is signed again, ad hoc, with the
    // hardened runtime and no entitlements: dyld then ignores
    // DYLD_INSERT_LIBRARIES and its kind, so no code can be put into the
    // program the Keychain trusts with the key. (An ad-hoc signature is not
    // a Developer ID one; that signing is the owner's.) A copy is signed and
    // installed in the compiler's output's place. A -Dtest-paths build (the
    // tests' own, and yieldmcp's dependency for its smoke) is installed as built.
    const hardened: ?std.Build.LazyPath = if (@import("builtin").os.tag == .macos and target.result.os.tag == .macos and !test_paths) blk: {
        const sign = b.addSystemCommand(&.{ "/bin/sh", "-c", "cp \"$1\" \"$2\" && out=$(codesign -s - -f -o runtime -i keygate \"$2\" 2>&1) || { echo \"$out\" >&2; exit 1; }", "sh" });
        sign.addArtifactArg(exe);
        break :blk sign.addOutputFileArg("keygate");
    } else null;
    if (hardened) |signed| {
        b.getInstallStep().dependOn(&b.addInstallBinFile(signed, "keygate").step);
    } else b.installArtifact(exe);
    const test_mod = if (test_paths) mod else mainModule(b, target, optimize, strip, wallet_mod, true);
    const test_exe = if (test_paths) exe else b.addExecutable(.{ .name = "keygate-test-paths", .root_module = test_mod });

    // The stand-in service the smoke tests put behind the gateway.
    const echo_mod = b.createModule(.{
        .root_source_file = b.path("src/echo_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .windows) echo_mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    const echo = b.addExecutable(.{ .name = "keygate-echo", .root_module = echo_mod });

    // A stand-in Solana RPC for the smoke tests' `keygate wallet sign`.
    const standin_mod = b.createModule(.{
        .root_source_file = b.path("src/standin_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    standin_mod.addImport("wallet", wallet_mod);
    const standin = b.addExecutable(.{ .name = "keygate-standin", .root_module = standin_mod });

    // The checkout test pages, for the smoke tests' `keygate checkout`.
    const testshop_mod = b.createModule(.{
        .root_source_file = b.path("src/testshop_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .windows) testshop_mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    const testshop = b.addExecutable(.{ .name = "keygate-testshop", .root_module = testshop_mod });

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run keygate").dependOn(&run.step);

    const unit = b.addTest(.{ .root_module = test_mod });
    const run_unit = b.addRunArtifact(unit);
    const wallet_unit = b.addTest(.{ .root_module = wallet_mod });
    const run_wallet_unit = b.addRunArtifact(wallet_unit);
    // Off unless asked for: the system's store is the user's own. The test
    // looks for this variable.
    if (system_store_tests) run_unit.setEnvironmentVariable("KEYGATE_SYSTEM_STORE_TESTS", "1");

    // The CLI end to end against a local stand-in upstream; no real keys.
    const sh = if (@import("builtin").os.tag == .windows) "sh" else "/bin/sh";
    const smoke = b.addSystemCommand(&.{ sh, "scripts/smoke.sh" });
    smoke.addArtifactArg(test_exe);
    smoke.addArtifactArg(echo);
    smoke.addArtifactArg(standin);
    // the installed, hardened keygate, for the DYLD_INSERT_LIBRARIES check
    if (hardened) |signed| smoke.addFileArg(signed) else smoke.addArg("-");
    smoke.addArtifactArg(testshop);
    smoke.has_side_effects = true;
    smoke.step.dependOn(&run_unit.step);
    smoke.step.dependOn(&run_wallet_unit.step);

    const unit_step = b.step("unit", "Run unit tests only");
    unit_step.dependOn(&run_unit.step);
    unit_step.dependOn(&run_wallet_unit.step);
    const test_step = b.step("test", "Run unit tests and the CLI smoke tests");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&run_wallet_unit.step);
    test_step.dependOn(&smoke.step);
}

fn mainModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool, wallet_mod: *std.Build.Module, test_paths: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "test_paths", test_paths);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = target.result.os.tag == .macos,
    });
    mod.addOptions("build_options", options);
    mod.addImport("wallet", wallet_mod);
    switch (target.result.os.tag) {
        .windows => {
            mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
            mod.linkSystemLibrary("advapi32", .{ .use_pkg_config = .no });
            mod.linkSystemLibrary("shell32", .{ .use_pkg_config = .no });
            mod.linkSystemLibrary("ole32", .{ .use_pkg_config = .no });
        },
        .macos => {
            mod.linkFramework("Security", .{});
            mod.linkFramework("CoreFoundation", .{});
            // the owner's check before export and remove (LocalAuthentication,
            // reached through the Objective-C runtime)
            mod.linkFramework("LocalAuthentication", .{});
            mod.linkFramework("Foundation", .{});
            mod.linkSystemLibrary("objc", .{ .use_pkg_config = .no });
        },
        else => {},
    }
    return mod;
}
