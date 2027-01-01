const std = @import("std");

const core = [_][]const u8{
    "json.c",        "caps.c",        "threads.c", "probe.c",   "accel_windows.c", "accel_vulkan.c",
    "accel_linux.c", "accel_macos.c", "plan.c",    "cost.c",    "sched.c",         "exec.c",
    "files.c",       "tools.c",       "approve.c", "sandbox.c", "rpc.c",           "giveway.c",
    "tune.c",        "pairs.c",       "bench.c",   "gguf.c",    "train.c",         "sort.c",    "pictures.c",
    "voice.c",       "pick.c",        "pth.c",     "safetensors.c",
    "wan.c",         "wanlearn.c",
};
const unit_tests = [_][]const u8{
    "json",    "caps", "plan", "cost",  "sched",   "exec",    "backend", "tools",
    "approve", "fuzz", "tune", "pairs", "sandbox", "giveway", "tkernel", "train",
    "sort",    "voice", "pick",  "pth",   "sound",   "dac",     "safetensors",
    "wan",
};
const flags = [_][]const u8{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Wshadow", "-Wstrict-prototypes", "-Werror" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (for release binaries)") orelse false;

    // A C module: the program or a test, on top of the library.
    const Maker = struct {
        b: *std.Build,
        options: std.Build.Module.CreateOptions,
        libs: []const *std.Build.Step.Compile = &.{},

        fn module(m: @This(), file: []const u8, more: []const []const u8) *std.Build.Module {
            const mod = m.b.createModule(m.options);
            mod.addIncludePath(m.b.path("include"));
            mod.addCSourceFile(.{ .file = m.b.path(file), .flags = std.mem.concat(m.b.allocator, []const u8, &.{ &flags, more }) catch @panic("OOM") });
            for (m.libs) |l| mod.linkLibrary(l);
            return mod;
        }
    };
    var make: Maker = .{ .b = b, .options = .{ .target = target, .optimize = optimize, .strip = strip, .link_libc = true } };

    const core_mod = b.createModule(make.options);
    core_mod.addIncludePath(b.path("include"));
    core_mod.addCSourceFiles(.{ .root = b.path("src"), .files = &core, .flags = &flags });
    // It calls a library that it loads at run time, through types written by
    // hand: `void *` where the library has a struct of its own. That is the same
    // call, but Zig 0.17.0 stops the program there.
    const by_hand = "-fno-sanitize=function";
    core_mod.addCSourceFile(.{ .file = b.path("src/backend_llama.c"), .flags = &(flags ++ .{by_hand}) });
    const lib = b.addLibrary(.{ .name = "mediatoroscore", .root_module = core_mod });

    // The reference model computes. Without optimization the check of
    // `mediatoros run` would take minutes, and three times as long with the checks
    // for undefined behaviour. test_backend is built with those.
    const fast = [_][]const u8{ "-O2", "-fno-sanitize=undefined", "-Wno-unused-command-line-argument" };
    const ref = b.addLibrary(.{ .name = "mediatorosref", .root_module = make.module("src/backend_ref.c", &fast) });
    const ref_checked = b.addLibrary(.{ .name = "mediatorosref_checked", .root_module = make.module("src/backend_ref.c", &.{"-O2"}) });

    // The arithmetic of training, the same: fast in the program, checked in its
    // own tests. A step on a real model is a few seconds only when optimized.
    const tk = b.addLibrary(.{ .name = "mediatorostk", .root_module = make.module("src/tkernel.c", &fast) });
    const tk_checked = b.addLibrary(.{ .name = "mediatorostk_checked", .root_module = make.module("src/tkernel.c", &.{"-O2"}) });

    // The sound codec and what is measured of sound, the same: a second of
    // speech is a few thousand million multiplications.
    var sound_libs: [2]*std.Build.Step.Compile = undefined;
    for ([_][]const []const u8{ &fast, &.{"-O2"} }, [_][]const u8{ "mediatorossound", "mediatorossound_checked" }, &sound_libs) |how, name, *l| {
        const m = make.module("src/dac.c", how);
        m.addCSourceFile(.{ .file = b.path("src/sound.c"), .flags = std.mem.concat(b.allocator, []const u8, &.{ &flags, how }) catch @panic("OOM") });
        l.* = b.addLibrary(.{ .name = name, .root_module = m });
    }
    const sound = sound_libs[0];
    const sound_checked = sound_libs[1];

    // stand-ins for the llama.cpp library, which is only ever loaded at run time
    var fakes: [4]*std.Build.Step.Compile = undefined;
    for ([_][]const u8{ "OK", "OLDER", "MISSING", "TRAIN" }, &fakes) |kind, *fake| {
        fake.* = b.addLibrary(.{
            .name = b.fmt("fake_llama_{s}", .{kind}),
            .linkage = .dynamic,
            .root_module = make.module("tests/fake_llama.c", &.{ b.fmt("-DFAKE_{s}", .{kind}), by_hand }),
        });
    }

    make.libs = &.{};
    const tiny = b.addExecutable(.{ .name = "make_model", .root_module = make.module("tests/make_model.c", &.{}) });
    make.libs = &.{ lib, ref, tk, sound };
    const exe = b.addExecutable(.{ .name = "mediatoros", .root_module = make.module("src/main.c", &.{}) });
    b.installArtifact(exe);
    // Times a step of training a video model on a made-up one of a real one's
    // sizes: `zig build wan-time -Doptimize=ReleaseFast` puts it beside the program.
    const wan_time = b.addExecutable(.{ .name = "wan_time", .root_module = make.module("tests/wan_time.c", &.{}) });
    b.step("wan-time", "Build wan_time, which times a step of training a video model").dependOn(&b.addInstallArtifact(wan_time, .{}).step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run mediatoros").dependOn(&run.step);

    // The tests write files where they run, so each gets a folder of its own.
    const folders = b.addWriteFiles();
    const unit_step = b.step("unit", "Run unit tests only");
    // -Donly=voice,cli-voice runs only those: a unit test by its name, a check of the command as cli-NAME.
    const only = b.option([]const u8, "only", "Run only these tests, separated by commas (a check of the command is cli-NAME)");
    for (unit_tests ++ [_][]const u8{ "llama", "pictures" }) |name| {
        if (!wanted(only, name)) continue;
        make.libs = if (std.mem.eql(u8, name, "backend")) &.{ lib, ref_checked, tk, sound } else if (std.mem.eql(u8, name, "tkernel") or std.mem.eql(u8, name, "train") or std.mem.eql(u8, name, "wan")) &.{ lib, ref, tk_checked, sound } else if (std.mem.eql(u8, name, "dac") or std.mem.eql(u8, name, "sound")) &.{ lib, ref, tk, sound_checked } else &.{ lib, ref, tk, sound };
        const t = b.addExecutable(.{ .name = b.fmt("test_{s}", .{name}), .root_module = make.module(b.fmt("tests/test_{s}.c", .{name}), &.{}) });
        const r = b.addRunArtifact(t);
        if (std.mem.eql(u8, name, "llama")) for (fakes) |f| r.addArtifactArg(f);
        if (std.mem.eql(u8, name, "pictures")) r.addArtifactArg(fakes[0]);
        // a tiny sound codec, written by scripts/voice/make-test-codec.py
        if (std.mem.eql(u8, name, "pth") or std.mem.eql(u8, name, "dac")) r.addFileArg(b.path("tests/tiny_codec.pth"));
        if (std.mem.eql(u8, name, "pth")) r.addFileArg(b.path("tests/loop.pth")); // settings that hold themselves
        if (std.mem.eql(u8, name, "dac")) r.addFileArg(b.path("tests/tiny_codec1.pth")); // the same with one book alone
        if (std.mem.eql(u8, name, "dac")) r.addFileArg(b.path("tests/far_codec.pth")); // more samples to a step than any codec has
        if (std.mem.eql(u8, name, "dac")) r.addFileArg(b.path("tests/wide_codec.pth")); // and one whose sound depends on too much around it
        r.setCwd(folders.add(b.fmt("{s}/x", .{name}), "").dirname());
        r.has_side_effects = true;
        r.expectExitCode(0);
        unit_step.dependOn(&r.step);
    }

    // The program that times a video model, on a small one: that it still goes.
    if (wanted(only, "wan-time")) {
        const r = b.addRunArtifact(wan_time);
        r.addArgs(&.{ "try", "small.safetensors" });
        r.setCwd(folders.add("wan-time/x", "").dirname());
        r.has_side_effects = true;
        r.expectExitCode(0);
        unit_step.dependOn(&r.step);
    }

    // The command from outside. The checks are CMake scripts, which run
    // without a build: one program for all systems.
    const test_step = b.step("test", "Run unit tests and the checks of the command");
    test_step.dependOn(unit_step);
    // A full disk, which only Linux has ready-made: a call that cannot be
    // written to the audit log is not answered, and neither is the next.
    if (target.result.os.tag == .linux) {
        const refused = "\"error\":{\"code\":-32000,\"message\":\"the audit log cannot be written, so no call is answered\"}}\n";
        const r = b.addRunArtifact(exe);
        r.addArgs(&.{ "serve", "--profile", "laptop-unified", "--agent", "assistant", "--no-model", "--sandbox", "off", "--audit", "/dev/full", "--policy" });
        r.addFileArg(b.path("examples/policy.json"));
        r.setStdIn(.{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"caps.list\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"caps.list\"}}\n" });
        r.expectStdOutEqual("{\"jsonrpc\":\"2.0\",\"id\":1," ++ refused ++ "{\"jsonrpc\":\"2.0\",\"id\":2," ++ refused);
        r.expectStdErrMatch("the audit log cannot be written (");
        r.expectExitCode(1);
        r.setName("check a full audit log");
        test_step.dependOn(&r.step);
    }

    const cmake = b.option([]const u8, "cmake", "The cmake that runs the checks of the command (default: the one on PATH)") orelse
        b.findProgram(.{ .names = &.{"cmake"} }) orelse {
        std.debug.print("mediatoros: there is no cmake on PATH, so `zig build test` leaves out the checks of the command\n", .{});
        return;
    };
    for ([_][]const u8{ "args", "daemon", "finetune", "pictures", "run", "voice", "speak", "wan" }) |name| {
        if (!wanted(only, b.fmt("cli-{s}", .{name}))) continue;
        const r = b.addSystemCommand(&.{cmake});
        r.addPrefixedArtifactArg("-DMEDIATOROS=", exe);
        r.addPrefixedDirectoryArg("-DSRC=", b.path("."));
        r.addPrefixedArtifactArg("-DPLAIN=", fakes[0]);
        r.addPrefixedArtifactArg("-DTRAIN=", fakes[3]);
        r.addPrefixedArtifactArg("-DTINY=", tiny);
        r.addPrefixedArtifactArg("-DWANTOOL=", wan_time);
        r.addArg("-P");
        r.addFileArg(b.path(b.fmt("tests/{s}.cmake", .{name})));
        r.setCwd(folders.add(b.fmt("cli-{s}/x", .{name}), "").dirname());
        r.has_side_effects = true;
        r.expectExitCode(0);
        // they use a model, and should not pause a training that is running here
        r.setEnvironmentVariable("MEDIATOROS_BUSY_NAME", b.fmt("mediatoros-test-{s}", .{name}));
        r.setName(b.fmt("check {s}", .{name}));
        test_step.dependOn(&r.step);
    }
}

fn wanted(only: ?[]const u8, name: []const u8) bool {
    const list = only orelse return true;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}
