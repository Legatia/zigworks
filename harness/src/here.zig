//! A voice on this computer (the local-speaker design): a spoken line
//! played on the system's current sound output, by a program the system
//! already has, started without a shell and under a time limit. One line
//! at a time; an urgent one goes first and cuts one that is not. The
//! audio comes from `fetch` (the provider `[desk] speak` names); the file
//! it is played from is the owner's alone and removed after.
//!
//! What may be said at all (nothing private, quiet hours, the gate) is
//! decided before this is called: it is reached as the MCP tool
//! `here/announce` (core.zig).
const std = @import("std");
const builtin = @import("builtin");
const aloud = @import("aloud.zig");
const mcp = @import("mcp.zig");
const page = @import("page.zig");
const proc = @import("proc.zig");
const util = @import("util.zig");
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;

/// The speaker's name wherever a speaker is named (`here/announce`,
/// `speakers = here`, `/say here`), and how it is shown.
pub const name = "here";
pub const shown = "this computer";

/// The tool as the model sees it.
pub const tool_description = "Says a short message aloud on this computer's current sound output (its own speakers, or a Bluetooth speaker the system has selected). One line of at most 300 bytes. Anyone in the room hears it: nothing private.";
pub const tool_schema = "{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"},\"room\":{\"type\":\"string\"}},\"required\":[\"message\"]}";

/// Variables a Linux player finds the session's sound server with.
pub const audio_var_names: []const []const u8 = &.{ "XDG_RUNTIME_DIR", "PULSE_SERVER", "PIPEWIRE_REMOTE", "DBUS_SESSION_BUS_ADDRESS" };

// ---- the audio ----

pub const Kind = enum { wav, mp3, other };

/// What `bytes` are, by their first bytes.
pub fn kindOf(bytes: []const u8) Kind {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) return .wav;
    if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "ID3")) return .mp3;
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] & 0xE0 == 0xE0) return .mp3;
    return .other;
}

/// A streamed WAV file's sizes (0 or 0xFFFFFFFF in the RIFF header or the
/// `data` chunk) set to the real lengths, in place. Anything else is left
/// as it is.
pub fn mendWav(bytes: []u8) void {
    if (kindOf(bytes) != .wav or bytes.len > std.math.maxInt(u32)) return;
    const riff = std.mem.readInt(u32, bytes[4..8], .little);
    if (riff == 0 or riff == 0xFFFFFFFF) std.mem.writeInt(u32, bytes[4..8], @intCast(bytes.len - 8), .little);
    var at: usize = 12;
    while (at + 8 <= bytes.len) {
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        if (std.mem.eql(u8, bytes[at..][0..4], "data")) {
            if (size == 0 or size == 0xFFFFFFFF) std.mem.writeInt(u32, bytes[at + 4 ..][0..4], @intCast(bytes.len - at - 8), .little);
            return;
        }
        if (size == 0xFFFFFFFF) return;
        at += 8 + @as(usize, size) + (size & 1);
    }
}

// ---- the player ----

pub const Player = struct {
    /// Its words, the file not among them.
    argv: []const []const u8,
    /// How it is named in answers and the log.
    label: []const u8,
    /// It plays WAV and nothing else.
    wav_only: bool,
    /// The file goes inside the last word (PowerShell's command), not after.
    powershell: bool = false,

    /// The words it is started with for `file`.
    pub fn argvFor(p: Player, a: std.mem.Allocator, file: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, p.argv);
        try out.append(a, if (p.powershell) try psCommand(a, file) else file);
        return out.items;
    }
};

/// PowerShell's command that plays the WAV file `file` and waits for its
/// end; a `'` in the path is doubled (a single-quoted string takes
/// nothing else specially).
pub fn psCommand(a: std.mem.Allocator, file: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "(New-Object System.Media.SoundPlayer '");
    for (file) |ch| {
        if (ch == '\'') try o.append(a, '\'');
        try o.append(a, ch);
    }
    try o.appendSlice(a, "').PlaySync()");
    return o.items;
}

pub const FindError = error{ NoPlayer, BadPlayer, OutOfMemory };

/// The player: `set` (`[voice] player`, its words split as mcp.ini's
/// `command`), else the system's own for `os`, looked for on `path_var`.
pub fn findPlayer(io: Io, a: std.mem.Allocator, os: std.Target.Os.Tag, set: []const u8, path_var: []const u8) FindError!Player {
    if (set.len > 0) {
        const words = mcp.splitCommand(a, set) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadCommand => error.BadPlayer,
        };
        if (words.len == 0) return error.BadPlayer;
        const argv = try a.dupe([]const u8, words);
        // a bare name is looked for on the path; a path is taken as it is
        if (std.mem.indexOfAny(u8, words[0], "/\\") == null) argv[0] = onPath(io, a, words[0], path_var) orelse return error.NoPlayer;
        return .{ .argv = argv, .label = try a.dupe(u8, std.fs.path.stem(words[0])), .wav_only = false };
    }
    switch (os) {
        .macos => {
            const p = onPath(io, a, "afplay", path_var) orelse return error.NoPlayer;
            return .{ .argv = try a.dupe([]const u8, &.{p}), .label = "afplay", .wav_only = false };
        },
        .linux => {
            for ([_][]const u8{ "pw-play", "paplay" }) |n| if (onPath(io, a, n, path_var)) |p| return .{ .argv = try a.dupe([]const u8, &.{p}), .label = n, .wav_only = true };
            const p = onPath(io, a, "aplay", path_var) orelse return error.NoPlayer;
            return .{ .argv = try a.dupe([]const u8, &.{ p, "-q" }), .label = "aplay", .wav_only = true };
        },
        .windows => {
            const p = onPath(io, a, "powershell", path_var) orelse return error.NoPlayer;
            return .{ .argv = try a.dupe([]const u8, &.{ p, "-NoProfile", "-NonInteractive", "-Command" }), .label = "powershell", .wav_only = true, .powershell = true };
        },
        else => return error.NoPlayer,
    }
}

fn onPath(io: Io, a: std.mem.Allocator, program: []const u8, path_var: []const u8) ?[]const u8 {
    return util.findProgram(io, a, program, "", "", path_var);
}

// ---- playing ----

/// How a player ended.
pub const Ended = union(enum) {
    ok,
    code: u32,
    /// Ended by something else than harness.
    killed,
    timeout,
    cut,
    stopped,
    not_started: anyerror,
};

/// Starts `argv` (no shell, no input, its output dropped) with `env` and
/// waits for its end: at most `limit_ms`, and until `cut` or `stop` is
/// set; then it and what it started are ended.
pub fn play(io: Io, argv: []const []const u8, env: *const std.process.Environ.Map, limit_ms: u32, cut: ?*const std.atomic.Value(bool), stop: ?*const std.atomic.Value(bool)) Ended {
    // Windows: in a job before it runs, so what it starts ends with it
    var job = proc.Job.create();
    defer job.close();
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = if (is_windows) null else 0,
        .start_suspended = is_windows,
        .create_no_window = true,
    }) catch |e| return .{ .not_started = e };
    job.adopt(&child);
    var watch: Watch = .{
        .io = io,
        .id = child.id.?,
        .job = &job,
        .cut = cut,
        .stop = stop,
        .deadline_ns = Io.Clock.awake.now(io).nanoseconds + @as(i128, limit_ms) * std.time.ns_per_ms,
    };
    const th = std.Thread.spawn(.{}, Watch.run, .{&watch}) catch |e| {
        watch.kill();
        _ = child.wait(io) catch {};
        return .{ .not_started = e };
    };
    var term: ?std.process.Child.Term = null;
    if (is_windows) {
        term = child.wait(io) catch null;
        watch.done.store(true, .release);
        th.join();
        job.kill(null);
    } else {
        // ended but not reaped: its group id is still its own, and the
        // watch signals nothing after this
        page.waitExited(watch.id);
        watch.done.store(true, .release);
        th.join();
        std.posix.kill(-watch.id, .KILL) catch {};
        term = child.wait(io) catch null;
    }
    if (watch.reason) |r| return switch (r) {
        .cut => .cut,
        .stopped => .stopped,
        .timeout => .timeout,
    };
    const tm = term orelse return .killed;
    return switch (tm) {
        .exited => |code| if (code == 0) .ok else .{ .code = code },
        else => .killed,
    };
}

/// Ends the player when its time is over, an urgent line wants its
/// place, or its caller stopped.
const Watch = struct {
    io: Io,
    id: std.process.Child.Id,
    job: *const proc.Job,
    cut: ?*const std.atomic.Value(bool),
    stop: ?*const std.atomic.Value(bool),
    deadline_ns: i128,
    done: std.atomic.Value(bool) = .init(false),
    reason: ?enum { cut, stopped, timeout } = null,

    fn run(w: *Watch) void {
        while (!w.done.load(.acquire)) {
            if (w.reason == null) {
                if (w.stop != null and w.stop.?.load(.acquire)) {
                    w.reason = .stopped;
                } else if (w.cut != null and w.cut.?.load(.acquire)) {
                    w.reason = .cut;
                } else if (Io.Clock.awake.now(w.io).nanoseconds >= w.deadline_ns) w.reason = .timeout;
                if (w.reason != null) w.kill();
            }
            w.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn kill(w: *Watch) void {
        if (is_windows) {
            w.job.kill(w.id);
        } else {
            std.posix.kill(-w.id, .KILL) catch {};
            std.posix.kill(w.id, .KILL) catch {};
        }
    }
};

// ---- whose turn it is ----

/// One line plays at a time; the others wait, urgent ones first.
pub const Queue = struct {
    mutex: Io.Mutex = .init,
    waiting: [max_urgent]Entry = undefined,
    n: usize = 0,
    next: u64 = 1,
    playing: bool = false,
    playing_urgent: bool = false,
    /// Set for the line playing now: an urgent one waits for its place.
    cut: std.atomic.Value(bool) = .init(false),

    /// How many lines may wait; an urgent one is taken up to `max_urgent`.
    pub const max_waiting = 4;
    pub const max_urgent = 8;

    const Entry = struct { id: u64, urgent: bool, ready: bool = false };
    pub const Ticket = struct { id: u64, urgent: bool };

    /// A place in the line; error.Full with `max_waiting` waiting.
    pub fn enter(q: *Queue, io: Io, urgent: bool) error{Full}!Ticket {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        const most: usize = if (urgent) max_urgent else max_waiting;
        if (q.n >= most) return error.Full;
        const id = q.next;
        q.next += 1;
        q.waiting[q.n] = .{ .id = id, .urgent = urgent };
        q.n += 1;
        return .{ .id = id, .urgent = urgent };
    }

    /// Takes `id` out of the line (the mutex held).
    fn remove(q: *Queue, id: u64) void {
        for (q.waiting[0..q.n], 0..) |e, i| if (e.id == id) {
            std.mem.copyForwards(Entry, q.waiting[i .. q.n - 1], q.waiting[i + 1 .. q.n]);
            q.n -= 1;
            return;
        };
    }

    /// Whose turn is next among those ready: the first urgent one, else
    /// the first (the mutex held).
    fn head(q: *Queue) ?Entry {
        var first: ?Entry = null;
        for (q.waiting[0..q.n]) |e| {
            if (!e.ready) continue;
            if (e.urgent) return e;
            if (first == null) first = e;
        }
        return first;
    }

    /// Gives the place back without playing.
    pub fn leave(q: *Queue, io: Io, tk: Ticket) void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        q.remove(tk.id);
    }

    /// Waits until it is `tk`'s turn (then it is the one playing, and
    /// `done` must follow); at most `limit_ms`, and until `stop` is set:
    /// then the place is given back.
    pub fn waitTurn(q: *Queue, io: Io, tk: Ticket, limit_ms: u32, stop: ?*const std.atomic.Value(bool)) error{ Stopped, Timeout }!void {
        const until = Io.Clock.awake.now(io).nanoseconds + @as(i128, limit_ms) * std.time.ns_per_ms;
        {
            q.mutex.lockUncancelable(io);
            defer q.mutex.unlock(io);
            for (q.waiting[0..q.n]) |*e| if (e.id == tk.id) {
                e.ready = true;
            };
        }
        while (true) {
            {
                q.mutex.lockUncancelable(io);
                defer q.mutex.unlock(io);
                const mine = if (q.head()) |h| h.id == tk.id else false;
                if (mine and !q.playing) {
                    q.remove(tk.id);
                    q.playing = true;
                    q.playing_urgent = tk.urgent;
                    q.cut.store(false, .release);
                    return;
                }
                // an urgent line next in turn ends one that is not urgent
                if (mine and tk.urgent and q.playing and !q.playing_urgent) q.cut.store(true, .release);
            }
            const stopped = if (stop) |s| s.load(.acquire) else false;
            if (stopped or Io.Clock.awake.now(io).nanoseconds >= until) {
                q.leave(io, tk);
                return if (stopped) error.Stopped else error.Timeout;
            }
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// The line that was playing ended.
    pub fn done(q: *Queue, io: Io) void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        q.playing = false;
        q.playing_urgent = false;
        q.cut.store(false, .release);
    }

    /// How many wait now.
    pub fn count(q: *Queue, io: Io) usize {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        return q.n;
    }
};

// ---- the voice ----

/// The audio of a line, or why there is none, in plain words.
pub const Fetched = union(enum) { audio: []u8, refused: []const u8 };
pub const Fetch = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, a: std.mem.Allocator, text: []const u8, stop: ?*const std.atomic.Value(bool)) Fetched,
};

/// What came of a line: what the caller and the log read.
pub const Said = struct { text: []const u8, ok: bool };

pub const Voice = struct {
    io: Io,
    /// Where the audio file is while it plays (`state/here`).
    dir: []const u8,
    fetch: Fetch,
    /// `[voice] player`; "": the system's own.
    player: []const u8 = "",
    path_var: []const u8 = "",
    home_var: []const u8 = "",
    /// The system's own variables and the sound server's.
    vars: []const util.Var = &.{},
    os: std.Target.Os.Tag = builtin.os.tag,
    /// Shared by every line said on this computer.
    queue: *Queue,
    wait_ms: u32 = 60_000,
    play_ms: u32 = 60_000,

    /// Says `text` on this computer and waits for its end.
    pub fn say(v: *Voice, a: std.mem.Allocator, text: []const u8, urgent: bool, stop: ?*const std.atomic.Value(bool)) Said {
        return v.sayOrFail(a, text, urgent, stop) catch |e| .{ .text = std.fmt.allocPrint(a, "not said on " ++ shown ++ ": {s}", .{@errorName(e)}) catch "not said on " ++ shown, .ok = false };
    }

    fn sayOrFail(v: *Voice, a: std.mem.Allocator, text_in: []const u8, urgent: bool, stop: ?*const std.atomic.Value(bool)) !Said {
        const io = v.io;
        const text = std.mem.trim(u8, text_in, " \t");
        // the cap again: whoever calls
        if (text.len > aloud.max_message or std.mem.indexOfAny(u8, text, "\r\n") != null) return .{ .text = aloud.why_long, .ok = false };
        if (text.len == 0) return .{ .text = "say what to announce: message", .ok = false };
        const player = findPlayer(io, a, v.os, v.player, v.path_var) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadPlayer => return no(a, "[voice] player in config.ini does not read: {s}", .{v.player}),
            error.NoPlayer => return if (v.player.len > 0) no(a, "no player found ({s}); set [voice] player in config.ini", .{v.player}) else if (ownPlayers(v.os).len > 0) no(a, "no player found ({s}); set [voice] player in config.ini", .{ownPlayers(v.os)}) else no(a, "no player is built in for this system; set [voice] player in config.ini", .{}),
        };
        const tk = v.queue.enter(io, urgent) catch return no(a, "it is still speaking ({d} lines wait)", .{v.queue.count(io)});
        var entered = true;
        defer if (entered) v.queue.leave(io, tk);
        if (stop) |s| if (s.load(.acquire)) return no(a, "stopped", .{});
        const audio = switch (v.fetch.f(v.fetch.ctx, a, text, stop)) {
            .refused => |why| return no(a, "{s}", .{why}),
            .audio => |b| b,
        };
        const ext: []const u8 = switch (kindOf(audio)) {
            .wav => "wav",
            .mp3 => if (player.wav_only) return no(a, "the provider sent MP3; {s} plays WAV only", .{player.label}) else "mp3",
            .other => return no(a, "the provider's audio is neither WAV nor MP3", .{}),
        };
        mendWav(audio);
        // the owner's alone, and gone when the player ends
        _ = try Io.Dir.cwd().createDirPathStatus(io, v.dir, private_dir);
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const file = try std.fmt.allocPrint(a, "{s}{c}{s}.{s}", .{ v.dir, std.fs.path.sep, &std.fmt.bytesToHex(rnd, .lower), ext });
        try util.writeReplaceOwnerOnly(io, file, audio);
        defer Io.Dir.cwd().deleteFile(io, file) catch {};
        v.queue.waitTurn(io, tk, v.wait_ms, stop) catch |e| {
            entered = false;
            return switch (e) {
                error.Stopped => no(a, "stopped", .{}),
                error.Timeout => no(a, "it was still speaking after {d} s", .{v.wait_ms / 1000}),
            };
        };
        entered = false;
        defer v.queue.done(io);
        var env = std.process.Environ.Map.init(a);
        for (v.vars) |x| try env.put(x.name, x.value);
        if (v.path_var.len > 0) try env.put("PATH", v.path_var);
        if (v.home_var.len > 0) try env.put(if (is_windows) "USERPROFILE" else "HOME", v.home_var);
        const ended = play(io, try player.argvFor(a, file), &env, v.play_ms, &v.queue.cut, stop);
        const l = player.label;
        return switch (ended) {
            .ok => .{ .text = try std.fmt.allocPrint(a, "played on " ++ shown ++ " ({s} ended well; harness can't tell whether anyone heard it)", .{l}), .ok = true },
            .code => |code| notPlayed(a, "{s} ended with code {d}", .{ l, code }),
            .killed => notPlayed(a, "{s} was ended", .{l}),
            .timeout => notPlayed(a, "{s} did not end in {d} s", .{ l, v.play_ms / 1000 }),
            .cut => notPlayed(a, "cut short by an urgent line", .{}),
            .stopped => notPlayed(a, "stopped", .{}),
            .not_started => |e| notPlayed(a, "{s} did not start ({s})", .{ l, @errorName(e) }),
        };
    }

    fn no(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Said {
        return .{ .text = try std.fmt.allocPrint(a, "not said on " ++ shown ++ ": " ++ fmt, args), .ok = false };
    }

    fn notPlayed(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Said {
        return .{ .text = try std.fmt.allocPrint(a, "not played on " ++ shown ++ ": " ++ fmt, args), .ok = false };
    }

};

/// Removes the audio files in `dir` left by a harness that ended while
/// playing.
pub fn cleanDir(io: Io, dir: []const u8) void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .file) d.deleteFile(io, e.name) catch {};
    }
}

/// Why there is no audio with `[desk] speak = off` or `browser`.
pub fn noVoice(a: std.mem.Allocator, speak: []const u8) ![]const u8 {
    if (std.mem.eql(u8, speak, "browser")) return "it has no voice: [desk] speak is browser, and the browser's voice plays only in the desk's window; set [desk] speak to a provider";
    return std.fmt.allocPrint(a, "it has no voice: [desk] speak is {s}; set [desk] speak to a provider", .{speak});
}

pub const off_why = "this computer's voice is off ([voice] here = on in config.ini)";
pub const taken_why = "mcp.ini has a server named here, so this computer says nothing";

/// What the status line is made of.
pub const Parts = struct {
    /// `[voice] here`.
    on: bool,
    /// mcp.ini has a server named `here`.
    taken: bool = false,
    /// `[desk] speak`.
    speak: []const u8,
    /// `speak` names a provider that can speak.
    speaks: bool,
    /// The stored secret its key would be, when it needs one and none is
    /// stored; null: stored, not needed, or not looked at.
    key_missing: ?[]const u8 = null,
    /// `[voice] player`.
    player_set: []const u8 = "",
    /// The player found; null: none.
    player: ?[]const u8,
    os: std.Target.Os.Tag = builtin.os.tag,
};

/// The line `/setup` and `harness doctor` say of this computer's voice,
/// and whether it works (off works).
pub const Status = struct { text: []const u8, ok: bool };

pub fn status(a: std.mem.Allocator, p: Parts) !Status {
    if (!p.on) return .{ .text = "off. To say lines on this computer: [voice] here = on in config.ini (README: A voice on this computer).", .ok = true };
    if (p.taken) return .{ .text = "on, but mcp.ini has a server named here, so this computer says nothing. Rename that server.", .ok = false };
    const to_provider = "Set [desk] speak to a provider (openai, gemini, or a [provider NAME]).";
    if (std.mem.eql(u8, p.speak, "browser")) return .{ .text = "on, but it has no voice: [desk] speak is browser, and the browser's voice plays only in the desk's window. " ++ to_provider, .ok = false };
    if (!p.speaks) return .{ .text = try std.fmt.allocPrint(a, "on, but it has no voice: [desk] speak is {s}. " ++ to_provider, .{p.speak}), .ok = false };
    if (p.key_missing) |key| return .{ .text = try std.fmt.allocPrint(a, "on, but no {s} key is stored. harness secret add {s}", .{ p.speak, key }), .ok = false };
    const player = p.player orelse {
        if (p.player_set.len > 0) {
            const first = p.player_set[0 .. std.mem.indexOfAny(u8, p.player_set, " \t") orelse p.player_set.len];
            return .{ .text = try std.fmt.allocPrint(a, "on, but no player was found ({s}). Set [voice] player in config.ini.", .{std.mem.trim(u8, first, "\"")}), .ok = false };
        }
        if (ownPlayers(p.os).len == 0) return .{ .text = "on, but no player is built in for this system. Set [voice] player in config.ini.", .ok = false };
        return .{ .text = try std.fmt.allocPrint(a, "on, but no player was found ({s}). Set [voice] player in config.ini.", .{ownPlayers(p.os)}), .ok = false };
    };
    return .{ .text = try std.fmt.allocPrint(a, "on: lines are said on this computer's current sound output, in {s}'s voice, played by {s}. Try it: /say here Hello", .{ p.speak, player }), .ok = true };
}

const private_dir: Io.File.Permissions = if (is_windows) .default_dir else .fromMode(0o700);

/// The players looked for on `os`, as words; "": none is built in.
pub fn ownPlayers(os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        .macos => "afplay",
        .linux => "pw-play, paplay, aplay",
        .windows => "powershell",
        else => "",
    };
}

// ---- tests ----

const t = std.testing;

/// The stand-in player's notes in `dir`, in the order made, a line each.
pub fn testPlayed(a: std.mem.Allocator, dir: []const u8) ![]const u8 {
    var d = Io.Dir.cwd().openDir(t.io, dir, .{ .iterate = true }) catch return "";
    defer d.close(t.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(t.io)) |e| try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| try out.appendSlice(a, try d.readFileAlloc(t.io, n, a, .limited(4096)));
    return out.items;
}

/// `[voice] player` for the stand-in that notes in `dir` and takes `ms`.
pub fn testPlayer(a: std.mem.Allocator, dir: []const u8, ms: u32, code: u8) ![]const u8 {
    const fake = try Io.Dir.cwd().realPathFileAlloc(t.io, @import("build_options").fake_path, a);
    return std.fmt.allocPrint(a, "\"{s}\" --player \"{s}\" --ms {d} --exit {d}", .{ fake, dir, ms, code });
}

/// A provider's stand-in: a WAV file whose samples are the text.
const TestFetch = struct {
    calls: std.atomic.Value(u32) = .init(0),
    refuse: ?[]const u8 = null,
    mp3: bool = false,

    fn f(ctx: *anyopaque, a: std.mem.Allocator, text: []const u8, stop: ?*const std.atomic.Value(bool)) Fetched {
        _ = stop;
        const x: *TestFetch = @ptrCast(@alignCast(ctx));
        _ = x.calls.fetchAdd(1, .acq_rel);
        if (x.refuse) |why| return .{ .refused = why };
        if (x.mp3) return .{ .audio = std.fmt.allocPrint(a, "ID3{s}", .{text}) catch return .{ .refused = "out of memory" } };
        // a whole sample each: an odd text gets a 0
        const pcm = std.fmt.allocPrint(a, "{s}{s}", .{ text, if (text.len % 2 == 1) "\x00" else "" }) catch return .{ .refused = "out of memory" };
        return .{ .audio = @import("voice.zig").wav(a, pcm, 24000) catch return .{ .refused = "out of memory" } };
    }
};

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    notes: []const u8,
    fetch: TestFetch = .{},
    queue: Queue = .{},
    voice: Voice,

    fn init(f: *Fx, ms: u32, code: u8) !void {
        f.arena = .init(t.allocator);
        f.tmp = t.tmpDir(.{});
        const a = f.arena.allocator();
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.notes = try std.fs.path.join(a, &.{ f.root, "played" });
        f.fetch = .{};
        f.queue = .{};
        f.voice = .{ .queue = &f.queue, .io = t.io, .dir = try std.fs.path.join(a, &.{ f.root, "state", "here" }), .fetch = .{ .ctx = &f.fetch, .f = TestFetch.f }, .player = try testPlayer(a, f.notes, ms, code) };
    }

    fn deinit(f: *Fx) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn played(f: *Fx) ![]const u8 {
        return testPlayed(f.arena.allocator(), f.notes);
    }

    /// The files in the voice's folder now.
    fn files(f: *Fx) !usize {
        var d = Io.Dir.cwd().openDir(t.io, f.voice.dir, .{ .iterate = true }) catch return 0;
        defer d.close(t.io);
        var n: usize = 0;
        var it = d.iterate();
        while (try it.next(t.io)) |_| n += 1;
        return n;
    }
};

test "audio_is_told_by_its_first_bytes_and_a_streamed_wav_is_mended" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(Kind.mp3, kindOf("ID3\x04rest"));
    try t.expectEqual(Kind.mp3, kindOf("\xff\xfb\x90\x00"));
    try t.expectEqual(Kind.other, kindOf("OggS"));
    try t.expectEqual(Kind.other, kindOf(""));
    const w = try @import("voice.zig").wav(a, "abcdef", 24000);
    try t.expectEqual(Kind.wav, kindOf(w));
    const whole = try a.dupe(u8, w);
    // a streamed file: both sizes unknown
    std.mem.writeInt(u32, w[4..8], 0xFFFFFFFF, .little);
    std.mem.writeInt(u32, w[40..44], 0xFFFFFFFF, .little);
    mendWav(w);
    try t.expectEqualSlices(u8, whole, w);
    std.mem.writeInt(u32, w[40..44], 0, .little);
    mendWav(w);
    try t.expectEqualSlices(u8, whole, w);
    // a whole file and what is no WAV stay as they are
    mendWav(w);
    try t.expectEqualSlices(u8, whole, w);
    var mp3 = "ID3abc".*;
    mendWav(&mp3);
    try t.expectEqualStrings("ID3abc", &mp3);
}

test "the_player_is_the_systems_own_or_the_one_set" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bin = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const exe = if (is_windows) ".exe" else "";
    // nothing on the path: none
    try t.expectError(error.NoPlayer, findPlayer(t.io, a, .macos, "", bin));
    try t.expectError(error.NoPlayer, findPlayer(t.io, a, .linux, "", bin));
    try t.expectError(error.NoPlayer, findPlayer(t.io, a, .freebsd, "", bin));
    // Linux: the first found of pw-play, paplay, aplay; aplay is told to be quiet
    try tmp.dir.writeFile(t.io, .{ .sub_path = "aplay" ++ exe, .data = "" });
    const al = try findPlayer(t.io, a, .linux, "", bin);
    try t.expectEqualStrings("aplay", al.label);
    try t.expect(al.wav_only);
    try t.expectEqual(2, al.argv.len);
    try t.expectEqualStrings("-q", al.argv[1]);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "paplay" ++ exe, .data = "" });
    try t.expectEqualStrings("paplay", (try findPlayer(t.io, a, .linux, "", bin)).label);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pw-play" ++ exe, .data = "" });
    const pw = try findPlayer(t.io, a, .linux, "", bin);
    try t.expectEqualStrings("pw-play", pw.label);
    try t.expect(pw.wav_only);
    const pw_argv = try pw.argvFor(a, "/x/line.wav");
    try t.expectEqual(2, pw_argv.len);
    try t.expectEqualStrings("/x/line.wav", pw_argv[1]);
    // macOS: afplay, which takes MP3 too
    try tmp.dir.writeFile(t.io, .{ .sub_path = "afplay" ++ exe, .data = "" });
    const af = try findPlayer(t.io, a, .macos, "", bin);
    try t.expectEqualStrings("afplay", af.label);
    try t.expect(!af.wav_only);
    try t.expect(std.mem.endsWith(u8, af.argv[0], "afplay" ++ exe));
    // Windows: PowerShell's SoundPlayer, the file inside its command
    try tmp.dir.writeFile(t.io, .{ .sub_path = "powershell" ++ exe, .data = "" });
    const ps = try findPlayer(t.io, a, .windows, "", bin);
    try t.expectEqualStrings("powershell", ps.label);
    try t.expect(ps.wav_only);
    const ps_argv = try ps.argvFor(a, "C:\\Users\\o'neil\\line.wav");
    try t.expectEqual(5, ps_argv.len);
    try t.expectEqualStrings("-NoProfile", ps_argv[1]);
    try t.expectEqualStrings("-NonInteractive", ps_argv[2]);
    try t.expectEqualStrings("-Command", ps_argv[3]);
    try t.expectEqualStrings("(New-Object System.Media.SoundPlayer 'C:\\Users\\o''neil\\line.wav').PlaySync()", ps_argv[4]);
    // the one set: its words, then the file; never a shell's line
    const own = try findPlayer(t.io, a, .linux, "\"/opt/my player/play\" --device \"USB DAC\" -q", bin);
    try t.expectEqualStrings("play", own.label);
    try t.expect(!own.wav_only);
    const own_argv = try own.argvFor(a, "/x/line.wav");
    try t.expectEqual(5, own_argv.len);
    try t.expectEqualStrings("/opt/my player/play", own_argv[0]);
    try t.expectEqualStrings("USB DAC", own_argv[2]);
    try t.expectEqualStrings("/x/line.wav", own_argv[4]);
    // a bare name is looked for on the path
    try t.expect(std.mem.startsWith(u8, (try findPlayer(t.io, a, .linux, "aplay -q", bin)).argv[0], bin));
    try t.expectError(error.NoPlayer, findPlayer(t.io, a, .linux, "no-such-player -q", bin));
    try t.expectError(error.BadPlayer, findPlayer(t.io, a, .linux, "\"unclosed", bin));
}

test "a_line_is_played_from_an_owner_only_file_that_is_removed" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init(300, 0);
    defer f.deinit();
    const a = f.arena.allocator();
    const Job = struct {
        fn run(fx: *Fx, out: *Said) void {
            out.* = fx.voice.say(fx.arena.allocator(), "Dinner is ready.", false, null);
        }
    };
    var said: Said = undefined;
    const th = try std.Thread.spawn(.{}, Job.run, .{ &f, &said });
    // while it plays: one file, the owner's alone, in a folder of theirs
    var seen = false;
    var waited: u32 = 0;
    while (waited < 5000 and !seen) : (waited += 5) {
        var d = Io.Dir.cwd().openDir(t.io, f.voice.dir, .{ .iterate = true }) catch {
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        };
        defer d.close(t.io);
        var it = d.iterate();
        while (try it.next(t.io)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".wav")) continue;
            const st = d.statFile(t.io, e.name, .{}) catch continue;
            try t.expectEqual(0, st.permissions.toMode() & 0o077);
            try t.expectEqual(0, (try d.stat(t.io)).permissions.toMode() & 0o077);
            seen = true;
        }
        if (!seen) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    th.join();
    try t.expect(seen);
    try t.expect(said.ok);
    try t.expectEqualStrings("played on this computer (harness-fake ended well; harness can't tell whether anyone heard it)", said.text);
    try t.expectEqualStrings("begin wav Dinner is ready.\nend wav Dinner is ready.\n", try f.played());
    try t.expectEqual(0, try f.files());
    try t.expectEqual(0, f.voice.queue.count(t.io));
    _ = a;
}

test "what_is_not_played_says_why_and_leaves_no_file" {
    var f: Fx = undefined;
    try f.init(0, 3);
    defer f.deinit();
    const a = f.arena.allocator();
    // the player ended badly: not "played"
    const bad = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!bad.ok);
    try t.expectEqualStrings("not played on this computer: harness-fake ended with code 3", bad.text);
    try t.expectEqual(0, try f.files());
    // the cap again, and an empty line: no provider asked
    const before = f.fetch.calls.load(.acquire);
    const long: [301]u8 = @splat('a');
    try t.expectEqualStrings(aloud.why_long, f.voice.say(a, &long, false, null).text);
    try t.expectEqualStrings(aloud.why_long, f.voice.say(a, "one\ntwo", false, null).text);
    try t.expectEqualStrings("say what to announce: message", f.voice.say(a, "  ", false, null).text);
    try t.expectEqual(before, f.fetch.calls.load(.acquire));
    // the provider's refusal, in its words
    f.fetch.refuse = "Speech is rate limited at tts; try again later.";
    const none = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!none.ok);
    try t.expectEqualStrings("not said on this computer: Speech is rate limited at tts; try again later.", none.text);
    f.fetch.refuse = null;
    // no player: said plainly, and no provider asked
    f.voice.player = "no-such-player-anywhere";
    const calls = f.fetch.calls.load(.acquire);
    const np = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!np.ok);
    try t.expectEqualStrings("not said on this computer: no player found (no-such-player-anywhere); set [voice] player in config.ini", np.text);
    try t.expectEqual(calls, f.fetch.calls.load(.acquire));
    try t.expectEqual(0, try f.files());
    try t.expectEqual(0, f.voice.queue.count(t.io));
    // a player that can't be started
    f.voice.player = try std.fmt.allocPrint(a, "\"{s}\"", .{f.root});
    const ns = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!ns.ok);
    try t.expect(std.mem.startsWith(u8, ns.text, "not played on this computer: "));
    try t.expectEqual(0, try f.files());
}

test "the_status_line_names_what_is_missing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const off = try status(a, .{ .on = false, .speak = "off", .speaks = false, .player = null });
    try t.expect(off.ok);
    try t.expect(std.mem.startsWith(u8, off.text, "off. "));
    const good = try status(a, .{ .on = true, .speak = "openai", .speaks = true, .player = "afplay" });
    try t.expect(good.ok);
    try t.expectEqualStrings("on: lines are said on this computer's current sound output, in openai's voice, played by afplay. Try it: /say here Hello", good.text);
    for ([_]struct { Parts, []const u8 }{
        .{ .{ .on = true, .taken = true, .speak = "openai", .speaks = true, .player = "afplay" }, "on, but mcp.ini has a server named here" },
        .{ .{ .on = true, .speak = "browser", .speaks = false, .player = "afplay" }, "on, but it has no voice: [desk] speak is browser, and the browser's voice plays only in the desk's window." },
        .{ .{ .on = true, .speak = "off", .speaks = false, .player = "afplay" }, "on, but it has no voice: [desk] speak is off." },
        .{ .{ .on = true, .speak = "openai", .speaks = true, .key_missing = "openai", .player = "afplay" }, "on, but no openai key is stored. harness secret add openai" },
        .{ .{ .on = true, .speak = "openai", .speaks = true, .player = null, .os = .linux }, "on, but no player was found (pw-play, paplay, aplay). Set [voice] player in config.ini." },
        .{ .{ .on = true, .speak = "openai", .speaks = true, .player = null, .player_set = "\"/opt/x/play\" -q" }, "on, but no player was found (/opt/x/play)." },
        .{ .{ .on = true, .speak = "openai", .speaks = true, .player = null, .os = .freebsd }, "on, but no player is built in for this system." },
    }) |c| {
        const st = try status(a, c[0]);
        try t.expect(!st.ok);
        if (std.mem.indexOf(u8, st.text, c[1]) == null) {
            std.debug.print("status: {s}\n", .{st.text});
            return error.TestUnexpectedResult;
        }
    }
    try t.expectEqualStrings("it has no voice: [desk] speak is off; set [desk] speak to a provider", try noVoice(a, "off"));
}

test "mp3_is_played_only_by_a_player_that_takes_it" {
    var f: Fx = undefined;
    try f.init(0, 0);
    defer f.deinit();
    const a = f.arena.allocator();
    f.fetch.mp3 = true;
    // the owner's own player: given the MP3 as it came
    try t.expect(f.voice.say(a, "Dinner is ready.", false, null).ok);
    try t.expectEqualStrings("begin mp3 Dinner is ready.\nend mp3 Dinner is ready.\n", try f.played());
    // a player that takes WAV only: refused, nothing started
    var bin = t.tmpDir(.{});
    defer bin.cleanup();
    try bin.dir.writeFile(t.io, .{ .sub_path = if (is_windows) "aplay.exe" else "aplay", .data = "" });
    f.voice.player = "";
    f.voice.os = .linux;
    f.voice.path_var = try bin.dir.realPathFileAlloc(t.io, ".", a);
    const no = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!no.ok);
    try t.expectEqualStrings("not said on this computer: the provider sent MP3; aplay plays WAV only", no.text);
    try t.expectEqual(0, try f.files());
}

test "a_player_past_its_time_is_ended" {
    var f: Fx = undefined;
    try f.init(20_000, 0);
    defer f.deinit();
    const a = f.arena.allocator();
    f.voice.play_ms = 300;
    const started = Io.Clock.awake.now(t.io).nanoseconds;
    const late = f.voice.say(a, "Dinner is ready.", false, null);
    try t.expect(!late.ok);
    try t.expectEqualStrings("not played on this computer: harness-fake did not end in 0 s", late.text);
    try t.expect(Io.Clock.awake.now(t.io).nanoseconds - started < 10 * std.time.ns_per_s);
    try t.expectEqualStrings("begin wav Dinner is ready.\n", try f.played());
    try t.expectEqual(0, try f.files());
    // a stop ends it too
    var stop: std.atomic.Value(bool) = .init(true);
    f.voice.play_ms = 60_000;
    const stopped = f.voice.say(a, "Dinner is ready.", false, &stop);
    try t.expect(!stopped.ok);
    try t.expectEqualStrings("not said on this computer: stopped", stopped.text);
}

const SayJob = struct {
    fx: *Fx,
    text: []const u8,
    urgent: bool,
    said: Said = .{ .text = "", .ok = false },
    th: ?std.Thread = null,

    fn run(j: *SayJob) void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const got = j.fx.voice.say(arena.allocator(), j.text, j.urgent, null);
        j.said = .{ .text = j.fx.arena.child_allocator.dupe(u8, got.text) catch "", .ok = got.ok };
    }

    fn start(j: *SayJob) !void {
        j.th = try std.Thread.spawn(.{}, run, .{j});
    }

    fn join(j: *SayJob) void {
        if (j.th) |th| th.join();
        j.th = null;
    }
};

/// Waits until the stand-in noted `want` lines.
fn waitPlayed(f: *Fx, want: usize) !void {
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 10) {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        if (std.mem.count(u8, try testPlayed(arena.allocator(), f.notes), "\n") >= want) return;
        t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.TestUnexpectedResult;
}

test "lines_never_overlap_and_an_urgent_one_goes_first" {
    var f: Fx = undefined;
    try f.init(1000, 0);
    defer f.deinit();
    var jobs = [_]SayJob{
        .{ .fx = &f, .text = "one", .urgent = false },
        .{ .fx = &f, .text = "two", .urgent = false },
        .{ .fx = &f, .text = "three", .urgent = false },
        .{ .fx = &f, .text = "URGENT", .urgent = true },
    };
    defer for (&jobs) |*j| if (j.said.text.len > 0) t.allocator.free(j.said.text);
    // "one" plays; "two" and "three" wait, in that order
    try jobs[0].start();
    try waitPlayed(&f, 1);
    try jobs[1].start();
    while (f.voice.queue.count(t.io) < 1) t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    try jobs[2].start();
    while (f.voice.queue.count(t.io) < 2) t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    // the urgent line: "one" is cut, and it goes before the two that wait
    try jobs[3].start();
    for (&jobs) |*j| j.join();
    try t.expectEqualStrings("begin wav one\nbegin wav URGENT\nend wav URGENT\nbegin wav two\nend wav two\nbegin wav three\nend wav three\n", try f.played());
    try t.expect(!jobs[0].said.ok);
    try t.expectEqualStrings("not played on this computer: cut short by an urgent line", jobs[0].said.text);
    for (jobs[1..]) |j| try t.expect(j.said.ok);
    try t.expectEqual(0, try f.files());
    try t.expectEqual(0, f.voice.queue.count(t.io));
}

test "an_urgent_line_is_not_cut_and_the_queue_is_capped" {
    var f: Fx = undefined;
    try f.init(400, 0);
    defer f.deinit();
    const a = f.arena.allocator();
    var first: SayJob = .{ .fx = &f, .text = "FIRST", .urgent = true };
    var second: SayJob = .{ .fx = &f, .text = "SECOND", .urgent = true };
    defer for ([_]*SayJob{ &first, &second }) |j| if (j.said.text.len > 0) t.allocator.free(j.said.text);
    try first.start();
    try waitPlayed(&f, 1);
    try second.start();
    first.join();
    second.join();
    try t.expect(first.said.ok and second.said.ok);
    try t.expectEqualStrings("begin wav FIRST\nend wav FIRST\nbegin wav SECOND\nend wav SECOND\n", try f.played());
    // four wait: the fifth is refused, an urgent one still taken; no provider asked for the refused
    var q: Queue = .{};
    var held: [Queue.max_waiting]Queue.Ticket = undefined;
    for (&held) |*h| h.* = try q.enter(t.io, false);
    try t.expectError(error.Full, q.enter(t.io, false));
    const u = try q.enter(t.io, true);
    try t.expectEqual(Queue.max_waiting + 1, q.count(t.io));
    q.leave(t.io, u);
    for (held) |h| q.leave(t.io, h);
    try t.expectEqual(0, q.count(t.io));
    // through say: a full line refuses in plain words
    for (&held) |*h| h.* = try f.voice.queue.enter(t.io, false);
    const calls = f.fetch.calls.load(.acquire);
    const full = f.voice.say(a, "late", false, null);
    try t.expect(!full.ok);
    try t.expectEqualStrings("not said on this computer: it is still speaking (4 lines wait)", full.text);
    try t.expectEqual(calls, f.fetch.calls.load(.acquire));
    for (held) |h| f.voice.queue.leave(t.io, h);
    // a line that waits past its time gives its place back
    const hold = try f.voice.queue.enter(t.io, false);
    try f.voice.queue.waitTurn(t.io, hold, 1000, null);
    f.voice.wait_ms = 100;
    const waited = f.voice.say(a, "waiting", false, null);
    try t.expectEqualStrings("not said on this computer: it was still speaking after 0 s", waited.text);
    f.voice.queue.done(t.io);
    try t.expectEqual(0, f.voice.queue.count(t.io));
    try t.expectEqual(0, try f.files());
}

test "files_left_by_a_crash_are_removed" {
    var f: Fx = undefined;
    try f.init(0, 0);
    defer f.deinit();
    try Io.Dir.cwd().createDirPath(t.io, f.voice.dir);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(f.arena.allocator(), &.{ f.voice.dir, "0123abcd.wav" }), .data = "RIFF" });
    try t.expectEqual(1, try f.files());
    cleanDir(t.io, f.voice.dir);
    try t.expectEqual(0, try f.files());
}
