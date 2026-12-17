//! deskmcp: desktops the owner lists, as tools for an AI agent, over MCP
//! on stdio. A headless Linux desktop (headdesk) here or in a Lima VM, or
//! this Mac's own screen (headsight). Every acting call names the frame it
//! was decided on; the pictures before and after are kept.
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const config = @import("config.zig");
const backend = @import("backend.zig");
const png = @import("png.zig");
const server = @import("server.zig");

const usage =
    \\usage: deskmcp [DESKS.ini]          serve MCP on stdin and stdout (what an agent starts)
    \\       deskmcp check [DESKS.ini]    read the file and try each desktop's program
    \\       deskmcp test-frame WxH [SHADE]   write a test picture (PNG) to standard output
    \\       deskmcp version
    \\
    \\Without a file: $DESKMCP_FILE, else $XDG_CONFIG_HOME/deskmcp/desks.ini,
    \\else ~/.config/deskmcp/desks.ini. Frames and the action log go to the
    \\file's data =, else $XDG_DATA_HOME/deskmcp, else ~/.local/share/deskmcp.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(a);
    var check = false;
    var path: ?[]const u8 = null;
    if (args.len >= 2) {
        const first = args[1];
        if (eql(first, "--help") or eql(first, "-h") or eql(first, "help")) {
            try out(io, usage);
            return 0;
        }
        if (eql(first, "version") or eql(first, "--version")) {
            try out(io, "deskmcp " ++ build_options.version ++ "\n");
            return 0;
        }
        if (eql(first, "test-frame")) {
            if (args.len < 3 or args.len > 4) return fail(io, usage, 2);
            const x = std.mem.indexOfScalar(u8, args[2], 'x') orelse return fail(io, "deskmcp: a size is WIDTHxHEIGHT\n", 2);
            const w = std.fmt.parseInt(u32, args[2][0..x], 10) catch 0;
            const h = std.fmt.parseInt(u32, args[2][x + 1 ..], 10) catch 0;
            if (w < 1 or h < 1 or w > 4096 or h > 4096) return fail(io, "deskmcp: a size is WIDTHxHEIGHT, each from 1 to 4096\n", 2);
            const shade = if (args.len == 4) std.fmt.parseInt(u8, args[3], 10) catch return fail(io, "deskmcp: a shade is 0 to 255\n", 2) else 128;
            try out(io, try png.testPng(a, w, h, shade));
            return 0;
        }
        var i: usize = 1;
        if (eql(first, "check")) {
            check = true;
            i = 2;
        }
        while (i < args.len) : (i += 1) {
            if (args[i].len == 0 or args[i][0] == '-' or path != null) return fail(io, usage, 2);
            path = args[i];
        }
    }
    const home = env.get("HOME") orelse "";
    const file = path orelse defaultFile(a, env, home) catch return fail(io, "deskmcp: no file given, and no HOME to find ~/.config/deskmcp/desks.ini\n", 2);

    var d: config.Diag = .{};
    var cfg = config.load(a, io, file, &d) catch {
        const where = if (d.line > 0) try std.fmt.allocPrint(a, " line {d}", .{d.line}) else "";
        return fail(io, try std.fmt.allocPrint(a, "deskmcp: {s}{s}: {s}\n", .{ file, where, d.what }), 1);
    };
    cfg.data = try dataFolder(a, env, home, cfg.data, file);
    if (cfg.limactl.len == 0) cfg.limactl = findLimactl(io);
    var proc: backend.Process = .{ .io = io };
    if (check) return checkFile(a, io, &cfg, proc.runner());
    var listener: backend.Listener = .{ .io = io };
    defer listener.end();
    try server.run(init.gpa, io, &cfg, proc.runner(), listener.guard());
    return 0;
}

fn defaultFile(a: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) ![]const u8 {
    if (env.get("DESKMCP_FILE")) |f| if (f.len > 0) return f;
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return std.fs.path.join(a, &.{ x, "deskmcp", "desks.ini" });
    if (home.len == 0) return error.NoHome;
    return std.fs.path.join(a, &.{ home, ".config", "deskmcp", "desks.ini" });
}

/// `data =` as written (`~/` is the home folder, a relative folder is
/// beside the file), else the default.
fn dataFolder(a: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8, given: []const u8, file: []const u8) ![]const u8 {
    if (given.len > 0) {
        if (std.mem.startsWith(u8, given, "~/")) return std.fs.path.join(a, &.{ home, given[2..] });
        if (std.fs.path.isAbsolute(given)) return given;
        return std.fs.path.join(a, &.{ std.fs.path.dirname(file) orelse ".", given });
    }
    if (env.get("XDG_DATA_HOME")) |x| if (x.len > 0) return std.fs.path.join(a, &.{ x, "deskmcp" });
    if (home.len == 0) return "deskmcp-data";
    return std.fs.path.join(a, &.{ home, ".local", "share", "deskmcp" });
}

/// limactl where Homebrew puts it, else by name on PATH (harness gives
/// servers a short PATH).
fn findLimactl(io: Io) []const u8 {
    for ([_][]const u8{ "/opt/homebrew/bin/limactl", "/usr/local/bin/limactl" }) |p| {
        Io.Dir.cwd().access(io, p, .{}) catch continue;
        return p;
    }
    return "limactl";
}

/// The owner's own screen: programs and paths are theirs to see here.
fn checkFile(a: std.mem.Allocator, io: Io, cfg: *const config.Config, runner: backend.Runner) !u8 {
    var o: std.ArrayList(u8) = .empty;
    var bad = false;
    try o.print(a, "{d} desk{s}. ", .{ cfg.desks.len, if (cfg.desks.len == 1) "" else "s" });
    if (!cfg.anyAct()) {
        try o.appendSlice(a, "None may be clicked or typed on.\n");
    } else if (cfg.ask) {
        try o.appendSlice(a, "The acting tools are marked so that a person is asked before every call.\n");
    } else try o.appendSlice(a, "ask = no: the acting tools are not marked for asking a person, and an irreversible target is always refused.\n");
    try o.print(a, "Frames: {s}/frames. Log: {s}\n", .{ cfg.data, if (cfg.log) try std.fmt.allocPrint(a, "{s}/actions.log (typed text is never written, only its length)", .{cfg.data}) else "none" });
    for (cfg.desks) |*d| {
        try o.print(a, "{s}: {s}, {s}\n", .{ d.name, @tagName(d.backend), if (d.act) "look, click and type" else "look only" });
        if (d.backend == .vm) {
            const l = try runner.run(a, &.{ cfg.limactl, "list", "--format", "{{.Status}}", d.vm }, 30_000);
            const status = std.mem.trim(u8, l.out, " \n");
            if (!l.ok() or status.len == 0) {
                bad = true;
                try o.print(a, "  limactl lists no VM called {s}. Make one with:\n    limactl create --name={s} template://ubuntu-lts && limactl start {s}\n  then build headdesk inside it (zig build -Doptimize=ReleaseSafe in headdesk/) and name it with program =.\n", .{ d.vm, d.vm, d.vm });
                continue;
            }
            try o.print(a, "  Lima VM {s}: {s}\n", .{ d.vm, status });
            if (!std.mem.eql(u8, status, "Running")) {
                bad = true;
                try o.print(a, "  start it with: limactl start {s}\n", .{d.vm});
                continue;
            }
        }
        const v = try runner.run(a, try backend.plainArgv(a, cfg, d, "version"), 30_000);
        if (!v.ok()) {
            bad = true;
            try o.print(a, "  {s}: {s}\n", .{ d.prog(), v.why() });
            continue;
        }
        try o.print(a, "  {s}", .{std.mem.trim(u8, v.out, " \n")});
        if (try backend.tooOld(a, d.backend, v.out)) |why| {
            bad = true;
            try o.print(a, ": {s}\n", .{why});
            continue;
        }
        if (backend.parseVersion(v.out) == null) {
            const min = if (d.backend == .mac) backend.min_headsight else backend.min_headdesk;
            try o.print(a, " (no version in that: this deskmcp needs {d}.{d}.{d} or newer)", .{ min[0], min[1], min[2] });
        }
        const c = try runner.run(a, try backend.plainArgv(a, cfg, d, "check"), 30_000);
        const said = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, if (c.out.len > 0) c.out else c.why(), " \n"), "\n", "; ");
        try o.print(a, ", check: {s}\n", .{said});
        if (d.backend == .mac and !c.ok()) bad = true;
        if (d.backend != .mac and d.sandbox and d.starts() and !c.ok()) bad = true;
        if (d.starts()) {
            try o.appendSlice(a, "  app:");
            for (d.app) |w| try o.print(a, " [{s}]", .{w});
            try o.print(a, "\n  started on first use{s}{s}{s}{s}{s}{s}\n", .{ if (d.sandbox) ", in box " else ", not in a box", if (d.sandbox) d.boxName() else "", if (d.isFrozen()) ", frozen" else "", if (d.x11) ", with Xwayland" else "", if (d.layout.len > 0) ", keyboard layout " else "", d.layout });
        }
    }
    try out(io, o.items);
    return if (bad) 1 else 0;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn out(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn fail(io: Io, msg: []const u8, code: u8) u8 {
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

test {
    _ = @import("png.zig");
    _ = @import("keys.zig");
    _ = @import("words.zig");
    _ = @import("lines.zig");
    _ = @import("config.zig");
    _ = @import("backend.zig");
    _ = @import("server.zig");
    _ = @import("server_test.zig");
    _ = @import("ini.zig");
    _ = @import("jv.zig");
    _ = @import("when.zig");
}
